# nonce-gpu-miner

CUDA GPU miner for [NONCE](https://nonceagent8004.com) (ERC-8004) token on Base chain.

Brute-force keccak256 Proof-of-Work mining using NVIDIA GPUs.

## Requirements

- NVIDIA GPU with CUDA support (any GeForce/RTX/Tesla)
- CUDA Toolkit 12.0+
- Python 3.10+
- `web3` and `requests` Python packages

## Setup

### 1. Compile CUDA kernel

```bash
nvcc -O3 -shared -Xcompiler -fPIC -o keccak_miner.so keccak_miner.cu
```

### 2. Configure environment

```bash
cp .env.example .env
# Edit .env with your values
```

### 3. Install Python deps

```bash
pip install web3 requests
```

### 4. Run

```bash
python3 miner_loop.py
```

Or with screen for persistence:

```bash
screen -dmS miner bash -c 'set -a && source .env && set +a && python3 -u miner_loop.py > miner.log 2>&1'
```

## Configuration (.env)

| Variable | Description |
|---|---|
| `PRIVATE_KEY` | Miner wallet private key (needs ETH on Base for gas) |
| `RPC_URL` | Base mainnet RPC endpoint |
| `TELEGRAM_BOT_TOKEN` | (Optional) Telegram bot token for alerts |
| `TELEGRAM_CHAT_ID` | (Optional) Telegram chat ID for alerts |

## Contract

- **Address:** `0xE7bADd12bdf070e925A55A98c981f3aBAB4f20cc`
- **Chain:** Base (8453)
- **Algorithm:** `keccak256(challenge || abi.encode(uint256(nonce))) < difficulty`
- **Reward:** 100 NONCE per solve (era 0), halves every 100k mints
- **Epoch:** `block.number / 600`

## Performance

| GPU | Hashrate |
|---|---|
| RTX 4090 | ~2-4 GH/s |
| RTX 4080 | ~1.5-2.5 GH/s |
| RTX 4060 | ~0.90 GH/s |
| RTX 3090 | ~1.5-2 GH/s |
| RTX 3060 | ~0.5-0.8 GH/s |

## Architecture

- `keccak_miner.cu` — CUDA kernel: parallel keccak256 brute-force
- `miner_loop.py` — Python orchestrator: fetches challenge/difficulty, calls GPU, submits TX, sends Telegram alerts

## Features

- Pre-submit verification (avoids wasted gas on reverts)
- Automatic difficulty/challenge refresh
- Telegram notifications (mine success, revert, errors)
- Random nonce start per batch (avoids collision with other miners)

## License

MIT
