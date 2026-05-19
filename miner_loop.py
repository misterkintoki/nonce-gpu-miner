#!/usr/bin/env python3
"""
NONCE GPU Miner - Continuous Loop
Contract: 0xE7bADd12bdf070e925A55A98c981f3aBAB4f20cc (Base)
"""
import ctypes, os, time, random, sys
import requests
from web3 import Web3
from eth_account import Account

# Config
RPC_URL = os.environ.get("RPC_URL", "")
PRIVATE_KEY = os.environ.get("PRIVATE_KEY", "")
TELEGRAM_BOT_TOKEN = os.environ.get("TELEGRAM_BOT_TOKEN", "")
TELEGRAM_CHAT_ID = os.environ.get("TELEGRAM_CHAT_ID", "")
BATCH_SIZE = 512 * 1024 * 1024  # 512M per kernel launch

def tg_alert(msg):
    """Send Telegram notification."""
    if not TELEGRAM_BOT_TOKEN or not TELEGRAM_CHAT_ID:
        return
    try:
        requests.post(
            f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}/sendMessage",
            json={"chat_id": TELEGRAM_CHAT_ID, "text": msg, "parse_mode": "HTML"},
            timeout=5
        )
    except:
        pass

# Init
w3 = Web3(Web3.HTTPProvider(RPC_URL))
account = Account.from_key(PRIVATE_KEY)
CONTRACT = Web3.to_checksum_address("0xE7bADd12bdf070e925A55A98c981f3aBAB4f20cc")

ABI = [
    {"inputs":[{"name":"miner","type":"address"}],"name":"getChallenge","outputs":[{"type":"bytes32"}],"stateMutability":"view","type":"function"},
    {"inputs":[],"name":"currentDifficulty","outputs":[{"type":"uint256"}],"stateMutability":"view","type":"function"},
    {"inputs":[],"name":"miningState","outputs":[
        {"name":"era","type":"uint256"},{"name":"reward","type":"uint256"},
        {"name":"difficulty","type":"uint256"},{"name":"minted","type":"uint256"},
        {"name":"remaining","type":"uint256"},{"name":"epoch","type":"uint256"},
        {"name":"epochBlocksLeft","type":"uint256"}
    ],"stateMutability":"view","type":"function"},
    {"inputs":[{"name":"nonce","type":"uint256"}],"name":"mine","outputs":[],"stateMutability":"nonpayable","type":"function"},
]
contract = w3.eth.contract(address=CONTRACT, abi=ABI)

# Load CUDA
lib = ctypes.CDLL("./keccak_miner.so")
lib.mine_nonces.argtypes = [
    ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8),
    ctypes.c_uint64, ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint64),
]
lib.mine_nonces.restype = ctypes.c_int

def get_mining_params():
    """Fetch fresh challenge + difficulty from chain."""
    state = contract.functions.miningState().call()
    era, reward, difficulty, minted, remaining, epoch, epoch_left = state
    challenge = contract.functions.getChallenge(account.address).call()
    return challenge, difficulty, epoch, epoch_left, reward

def submit_solution(nonce_val):
    """Submit mine() tx and return success bool."""
    try:
        # Re-check difficulty before submitting (it may have changed)
        current_diff = contract.functions.currentDifficulty().call()
        challenge_now = contract.functions.getChallenge(account.address).call()
        
        # Verify solution still valid
        from eth_abi import encode as abi_encode
        preimage = challenge_now + abi_encode(["uint256"], [nonce_val])
        result_hash = Web3.keccak(preimage)
        hash_int = int.from_bytes(result_hash, "big")
        
        if hash_int >= current_diff:
            print(f"  ⚠️ Solution no longer valid (difficulty changed). Discarding.")
            tg_alert("⚠️ NONCE Miner: Solution discarded (difficulty changed before submit)")
            return False
        
        latest = w3.eth.get_block('latest')
        base_fee = latest.get('baseFeePerGas', 1000000)
        tx_nonce = w3.eth.get_transaction_count(account.address)
        
        tx = contract.functions.mine(nonce_val).build_transaction({
            'nonce': tx_nonce,
            'gas': 200000,
            'maxFeePerGas': base_fee * 2 + 1000000,
            'maxPriorityFeePerGas': 1000000,
            'chainId': 8453,
            'type': 2,
        })
        
        signed = account.sign_transaction(tx)
        tx_hash = w3.eth.send_raw_transaction(signed.raw_transaction)
        print(f"  TX: {tx_hash.hex()}")
        
        receipt = w3.eth.wait_for_transaction_receipt(tx_hash, timeout=30)
        if receipt['status'] == 1:
            print(f"  ✅ MINED! Block {receipt['blockNumber']} | Gas {receipt['gasUsed']}")
            bal = Web3.from_wei(w3.eth.get_balance(account.address), 'ether')
            tg_alert(f"✅ <b>NONCE Mined!</b>\n⛏️ Block: {receipt['blockNumber']}\n💰 Reward: 100 NONCE\n⛽ Gas: {receipt['gasUsed']}\n💳 Balance: {bal:.6f} ETH\n🔗 <a href='https://basescan.org/tx/{tx_hash.hex()}'>TX</a>")
            return True
        else:
            print(f"  ❌ REVERTED (block cap / replay / epoch changed)")
            tg_alert(f"❌ NONCE Mine TX reverted!\n🔗 <a href='https://basescan.org/tx/{tx_hash.hex()}'>TX</a>")
            return False
    except Exception as e:
        print(f"  ❌ TX Error: {e}")
        tg_alert(f"❌ NONCE Miner TX Error: {str(e)[:200]}")
        return False

def main():
    print("=" * 60)
    print("  NONCE GPU Miner v1.0 (RTX 4060 CUDA)")
    print(f"  Miner: {account.address}")
    print(f"  Balance: {Web3.from_wei(w3.eth.get_balance(account.address), 'ether')} ETH")
    print(f"  Batch: {BATCH_SIZE/1e6:.0f}M nonces/round")
    print("=" * 60)
    
    tg_alert(f"🚀 <b>NONCE Miner Started</b>\n⛏️ GPU: RTX 4060 CUDA\n👛 {account.address[:10]}...{account.address[-6:]}\n🌐 RPC: Ankr Premium")
    
    total_mined = 0
    total_hashes = 0
    total_submitted = 0
    start_time = time.time()
    current_epoch = None
    challenge = None
    difficulty = None
    last_refresh = 0
    REFRESH_INTERVAL = 30  # Refresh params every 30 seconds, not every batch
    
    while True:
        try:
            # Refresh params periodically (not every batch - RPC calls slow down mining)
            now = time.time()
            if now - last_refresh >= REFRESH_INTERVAL or challenge is None:
                new_challenge, new_diff, epoch, epoch_left, reward = get_mining_params()
                last_refresh = now
                
                if epoch != current_epoch or new_diff != difficulty:
                    current_epoch = epoch
                    challenge = new_challenge
                    difficulty = new_diff
                    print(f"\n[Epoch {epoch} | Reward {reward/10**18} NONCE | Diff {difficulty.bit_length()}bit | EpochLeft {epoch_left}]")
            
            # Prepare GPU arrays
            target_bytes = difficulty.to_bytes(32, 'big')
            challenge_arr = (ctypes.c_uint8 * 32)(*challenge)
            target_arr = (ctypes.c_uint8 * 32)(*target_bytes)
            result_nonce = ctypes.c_uint64(0)
            
            # Random start nonce
            start = random.randint(0, 2**56)
            
            t0 = time.time()
            found = lib.mine_nonces(challenge_arr, target_arr, start, BATCH_SIZE, ctypes.byref(result_nonce))
            elapsed = time.time() - t0
            
            total_hashes += BATCH_SIZE
            hashrate = BATCH_SIZE / elapsed if elapsed > 0 else 0
            runtime = time.time() - start_time
            
            if found:
                print(f"  🔥 FOUND nonce={result_nonce.value} | {hashrate/1e9:.2f} GH/s | {elapsed:.1f}s")
                success = submit_solution(result_nonce.value)
                total_submitted += 1
                if success:
                    total_mined += 1
                    bal = w3.eth.get_balance(account.address)
                    print(f"  📊 Mined: {total_mined}/{total_submitted} | Runtime: {runtime/60:.1f}min | Rate: {total_mined/(runtime/3600):.1f}/hr | Bal: {Web3.from_wei(bal, 'ether'):.6f} ETH")
                # Refresh challenge after successful mine (epoch might change)
                current_epoch = None
            else:
                # Print progress every batch
                sys.stdout.write(f"\r  ⛏️  {total_hashes/1e9:.1f}B hashes | {hashrate/1e9:.2f} GH/s | {runtime/60:.1f}min | Mined: {total_mined}")
                sys.stdout.flush()
                
        except KeyboardInterrupt:
            print(f"\n\n{'='*60}")
            print(f"  SHUTDOWN")
            print(f"  Runtime: {(time.time()-start_time)/60:.1f} min")
            print(f"  Total hashes: {total_hashes/1e9:.1f}B")
            print(f"  Solutions found: {total_mined}")
            print(f"{'='*60}")
            break
        except Exception as e:
            print(f"\n  ERROR: {e}")
            time.sleep(3)
            current_epoch = None  # Force refresh

if __name__ == "__main__":
    main()
