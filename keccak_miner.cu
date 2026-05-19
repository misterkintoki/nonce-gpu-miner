#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <cuda_runtime.h>

// Keccak-256 constants
__device__ __constant__ uint64_t RC[24] = {
    0x0000000000000001ULL, 0x0000000000008082ULL, 0x800000000000808aULL,
    0x8000000080008000ULL, 0x000000000000808bULL, 0x0000000080000001ULL,
    0x8000000080008081ULL, 0x8000000000008009ULL, 0x000000000000008aULL,
    0x0000000000000088ULL, 0x0000000080008009ULL, 0x000000008000000aULL,
    0x000000008000808bULL, 0x800000000000008bULL, 0x8000000000008089ULL,
    0x8000000000008003ULL, 0x8000000000008002ULL, 0x8000000000000080ULL,
    0x000000000000800aULL, 0x800000008000000aULL, 0x8000000080008081ULL,
    0x8000000000008080ULL, 0x0000000080000001ULL, 0x8000000080008008ULL
};

#define ROTL64(x, y) (((x) << (y)) | ((x) >> (64 - (y))))

// Keccak-256 for exactly 64 bytes input
// Output: 32 bytes in standard byte order (same as Solidity keccak256)
__device__ void keccak256_64bytes(const uint8_t *input, uint8_t *output) {
    uint64_t state[25] = {0};
    
    // Absorb 64 bytes into state (rate = 136 for keccak256)
    // Input bytes are loaded as little-endian uint64 lanes
    for (int i = 0; i < 8; i++) {
        uint64_t val = 0;
        for (int j = 0; j < 8; j++) {
            val |= ((uint64_t)input[i*8 + j]) << (j*8);
        }
        state[i] ^= val;
    }
    
    // Padding: keccak256 uses 0x01 at position 64, 0x80 at position 135
    // Position 64 is in lane 8 (64/8=8), byte offset 0
    state[8] ^= 0x01ULL;
    // Position 135 is in lane 16 (136/8-1=16), byte offset 7
    state[16] ^= 0x8000000000000000ULL;
    
    // 24 rounds of Keccak-f[1600]
    for (int round = 0; round < 24; round++) {
        // Theta
        uint64_t C[5], D[5];
        for (int x = 0; x < 5; x++)
            C[x] = state[x] ^ state[x+5] ^ state[x+10] ^ state[x+15] ^ state[x+20];
        for (int x = 0; x < 5; x++) {
            D[x] = C[(x+4)%5] ^ ROTL64(C[(x+1)%5], 1);
            for (int y = 0; y < 25; y += 5)
                state[y+x] ^= D[x];
        }
        
        // Rho and Pi combined
        uint64_t B[25];
        B[0]  = state[0];
        B[10] = ROTL64(state[1], 1);
        B[20] = ROTL64(state[2], 62);
        B[5]  = ROTL64(state[3], 28);
        B[15] = ROTL64(state[4], 27);
        B[16] = ROTL64(state[5], 36);
        B[1]  = ROTL64(state[6], 44);
        B[11] = ROTL64(state[7], 6);
        B[21] = ROTL64(state[8], 55);
        B[6]  = ROTL64(state[9], 20);
        B[7]  = ROTL64(state[10], 3);
        B[17] = ROTL64(state[11], 10);
        B[2]  = ROTL64(state[12], 43);
        B[12] = ROTL64(state[13], 25);
        B[22] = ROTL64(state[14], 39);
        B[23] = ROTL64(state[15], 41);
        B[8]  = ROTL64(state[16], 45);
        B[18] = ROTL64(state[17], 15);
        B[3]  = ROTL64(state[18], 21);
        B[13] = ROTL64(state[19], 8);
        B[14] = ROTL64(state[20], 18);
        B[24] = ROTL64(state[21], 2);
        B[9]  = ROTL64(state[22], 61);
        B[19] = ROTL64(state[23], 56);
        B[4]  = ROTL64(state[24], 14);
        
        // Chi
        for (int y = 0; y < 25; y += 5) {
            uint64_t t0 = B[y+0], t1 = B[y+1], t2 = B[y+2], t3 = B[y+3], t4 = B[y+4];
            state[y+0] = t0 ^ ((~t1) & t2);
            state[y+1] = t1 ^ ((~t2) & t3);
            state[y+2] = t2 ^ ((~t3) & t4);
            state[y+3] = t3 ^ ((~t4) & t0);
            state[y+4] = t4 ^ ((~t0) & t1);
        }
        
        // Iota
        state[0] ^= RC[round];
    }
    
    // Squeeze: output 32 bytes (4 lanes) in little-endian byte order per lane
    // This matches how Solidity/EVM keccak256 outputs bytes
    for (int i = 0; i < 4; i++) {
        for (int j = 0; j < 8; j++) {
            output[i*8 + j] = (uint8_t)(state[i] >> (j*8));
        }
    }
}

// Compare hash < target (big-endian uint256 comparison)
__device__ bool lt_be(const uint8_t *hash, const uint8_t *target) {
    for (int i = 0; i < 32; i++) {
        if (hash[i] != target[i])
            return hash[i] < target[i];
    }
    return false;
}

__global__ void mine_kernel(
    const uint8_t *challenge,   // 32 bytes
    const uint8_t *target,      // 32 bytes (difficulty, big-endian)
    uint64_t start_nonce,
    uint64_t count,
    uint64_t *result_nonce,     // output: winning nonce
    int *found                  // output: 1 if found
) {
    uint64_t idx = blockIdx.x * (uint64_t)blockDim.x + threadIdx.x;
    if (idx >= count) return;
    
    uint64_t nonce = start_nonce + idx;
    
    if (*found) return;  // Early exit if another thread found it
    
    // Build 64-byte preimage: challenge (32) || abi.encode(uint256(nonce)) (32)
    uint8_t preimage[64];
    
    // Copy challenge
    for (int i = 0; i < 32; i++)
        preimage[i] = challenge[i];
    
    // abi.encode(uint256(nonce)) = 24 zero bytes + 8 nonce bytes (big-endian)
    for (int i = 32; i < 56; i++)
        preimage[i] = 0;
    preimage[56] = (uint8_t)(nonce >> 56);
    preimage[57] = (uint8_t)(nonce >> 48);
    preimage[58] = (uint8_t)(nonce >> 40);
    preimage[59] = (uint8_t)(nonce >> 32);
    preimage[60] = (uint8_t)(nonce >> 24);
    preimage[61] = (uint8_t)(nonce >> 16);
    preimage[62] = (uint8_t)(nonce >> 8);
    preimage[63] = (uint8_t)(nonce);
    
    uint8_t hash[32];
    keccak256_64bytes(preimage, hash);
    
    if (lt_be(hash, target)) {
        if (atomicCAS(found, 0, 1) == 0) {
            *result_nonce = nonce;
        }
    }
}

// Debug kernel: compute hash for a single nonce and return it
__global__ void hash_single(
    const uint8_t *challenge,
    uint64_t nonce,
    uint8_t *output_hash
) {
    uint8_t preimage[64];
    for (int i = 0; i < 32; i++)
        preimage[i] = challenge[i];
    for (int i = 32; i < 56; i++)
        preimage[i] = 0;
    preimage[56] = (uint8_t)(nonce >> 56);
    preimage[57] = (uint8_t)(nonce >> 48);
    preimage[58] = (uint8_t)(nonce >> 40);
    preimage[59] = (uint8_t)(nonce >> 32);
    preimage[60] = (uint8_t)(nonce >> 24);
    preimage[61] = (uint8_t)(nonce >> 16);
    preimage[62] = (uint8_t)(nonce >> 8);
    preimage[63] = (uint8_t)(nonce);
    
    keccak256_64bytes(preimage, output_hash);
}

// Host wrapper
extern "C" {

int mine_nonces(
    const uint8_t *h_challenge,
    const uint8_t *h_target,
    uint64_t start_nonce,
    uint64_t total_nonces,
    uint64_t *out_nonce
) {
    uint8_t *d_challenge, *d_target;
    uint64_t *d_result_nonce;
    int *d_found;
    int h_found = 0;
    
    cudaMalloc(&d_challenge, 32);
    cudaMalloc(&d_target, 32);
    cudaMalloc(&d_result_nonce, sizeof(uint64_t));
    cudaMalloc(&d_found, sizeof(int));
    
    cudaMemcpy(d_challenge, h_challenge, 32, cudaMemcpyHostToDevice);
    cudaMemcpy(d_target, h_target, 32, cudaMemcpyHostToDevice);
    cudaMemcpy(d_found, &h_found, sizeof(int), cudaMemcpyHostToDevice);
    
    int threads_per_block = 256;
    uint64_t batch_size = 1024 * 1024 * 16;  // 16M nonces per kernel launch
    
    for (uint64_t offset = 0; offset < total_nonces; offset += batch_size) {
        uint64_t remaining = total_nonces - offset;
        uint64_t this_batch = remaining < batch_size ? remaining : batch_size;
        int blocks = (this_batch + threads_per_block - 1) / threads_per_block;
        
        mine_kernel<<<blocks, threads_per_block>>>(
            d_challenge, d_target, start_nonce + offset, this_batch, d_result_nonce, d_found
        );
        cudaDeviceSynchronize();
        
        cudaMemcpy(&h_found, d_found, sizeof(int), cudaMemcpyDeviceToHost);
        if (h_found) {
            cudaMemcpy(out_nonce, d_result_nonce, sizeof(uint64_t), cudaMemcpyDeviceToHost);
            break;
        }
    }
    
    cudaFree(d_challenge);
    cudaFree(d_target);
    cudaFree(d_result_nonce);
    cudaFree(d_found);
    
    return h_found;
}

// Debug: compute single hash
void compute_hash(
    const uint8_t *h_challenge,
    uint64_t nonce,
    uint8_t *h_output
) {
    uint8_t *d_challenge, *d_output;
    cudaMalloc(&d_challenge, 32);
    cudaMalloc(&d_output, 32);
    
    cudaMemcpy(d_challenge, h_challenge, 32, cudaMemcpyHostToDevice);
    
    hash_single<<<1, 1>>>(d_challenge, nonce, d_output);
    cudaDeviceSynchronize();
    
    cudaMemcpy(h_output, d_output, 32, cudaMemcpyDeviceToHost);
    
    cudaFree(d_challenge);
    cudaFree(d_output);
}

}  // extern "C"
