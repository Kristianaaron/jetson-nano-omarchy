// How fast can a Q4_0 matrix-vector product run on the Jetson Nano's GM20B (sm_53)?
//
// llama.cpp's decode kernels need __dp4a (sm_61+) and emulate it here. sm_53 instead has fast FP16x2
// arithmetic (2x its FP32 rate), so this kernel unpacks 4-bit weights straight to half2 pairs and
// multiplies with __hfma2, accumulating each 32-weight block in half2 and the row in float.
//
// The weights are repacked once from ggml's block_q4_0 (an 18-byte block whose nibbles sit at a
// 2-byte offset, so no wide loads) into 16-byte aligned nibble chunks plus a separate scale array.
// Nibble pairs become half2 with the magic-number trick: OR a nibble into the mantissa of half
// 1024.0, then subtract 1032.0 (1024 plus the Q4_0 offset of 8), two instructions per weight pair.
//
// Reports the effective weight bandwidth against a plain copy kernel (the memory ceiling) and checks
// the result against a CPU reference.
//
// Build on the Nano: nvcc -O3 -arch=sm_53 -ccbin g++-13 q4_gemv.cu -o q4_gemv && ./q4_gemv

#include <cuda_fp16.h>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#define CHECK(x) do { cudaError_t e = (x); if (e != cudaSuccess) { printf("CUDA %s at %s:%d\n", cudaGetErrorString(e), __FILE__, __LINE__); exit(1); } } while (0)

constexpr int QK = 32;  // weights per Q4_0 block
struct BlockQ4 {        // ggml's block_q4_0: scale, then 16 bytes holding 32 nibbles
    __half d;
    uint8_t qs[QK / 2];
};

// Packed word layout (bytes b0 b1 b2 b3, little endian), 8 weights w0..w7 of one 8-weight group:
// mask 0x000F000F picks (low b0, low b2) = (w0, w1); >>4 (high b0, high b2) = (w2, w3);
// >>8 (low b1, low b3) = (w4, w5); >>12 (high b1, high b3) = (w6, w7).
static uint32_t pack8(const int *w) {
    const uint8_t b0 = w[0] | w[2] << 4, b2 = w[1] | w[3] << 4, b1 = w[4] | w[6] << 4, b3 = w[5] | w[7] << 4;
    return b0 | b1 << 8 | b2 << 16 | (uint32_t)b3 << 24;
}

__device__ __forceinline__ __half2 nib2(uint32_t word, int shift) {
    const uint32_t m = ((word >> shift) & 0x000F000Fu) | 0x64006400u;  // (1024 + n_a, 1024 + n_b)
    return __hsub2(*reinterpret_cast<const __half2 *>(&m), __float2half2_rn(1032.f));
}

// One warp per row; lane l takes blocks l, l+32, ...: one aligned 16-byte load of 32 weights.
__global__ void q4_gemv(const uint4 *__restrict__ q, const __half *__restrict__ d, const uint4 *__restrict__ x,
                        float *__restrict__ y, int rows, int bpr) {
    const int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    const int lane = threadIdx.x % 32;
    if (row >= rows) return;
    float acc = 0.f;
    for (int b = lane; b < bpr; b += 32) {
        const uint4 qw = __ldg(&q[(size_t)row * bpr + b]);
        const uint4 *xb = x + b * 4;  // 32 halves of x as 4 uint4 (8 halves = 4 half2 each)
        const uint32_t words[4] = {qw.x, qw.y, qw.z, qw.w};
        __half2 s = __float2half2_rn(0.f);
        #pragma unroll
        for (int k = 0; k < 4; k++) {
            const uint4 xv = __ldg(&xb[k]);
            const __half2 *xh = reinterpret_cast<const __half2 *>(&xv);
            s = __hfma2(nib2(words[k], 0), xh[0], s);
            s = __hfma2(nib2(words[k], 4), xh[1], s);
            s = __hfma2(nib2(words[k], 8), xh[2], s);
            s = __hfma2(nib2(words[k], 12), xh[3], s);
        }
        acc += __half2float(__ldg(&d[(size_t)row * bpr + b])) * (__low2float(s) + __high2float(s));
    }
    for (int o = 16; o > 0; o >>= 1) acc += __shfl_down_sync(0xffffffff, acc, o);
    if (lane == 0) y[row] = acc;
}

// v3: x staged in shared memory once per thread block; each lane loads U blocks before computing,
// so U 16-byte loads are in flight instead of one.
template <int U>
__global__ void q4_gemv_v3(const uint4 *__restrict__ q, const __half *__restrict__ d, const uint4 *__restrict__ x,
                           float *__restrict__ y, int rows, int bpr) {
    extern __shared__ uint4 xs[];
    for (int i = threadIdx.x; i < bpr * 4; i += blockDim.x) xs[i] = __ldg(&x[i]);
    __syncthreads();
    const int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32;
    const int lane = threadIdx.x % 32;
    if (row >= rows) return;
    const uint4 *qr = q + (size_t)row * bpr;
    const __half *dr = d + (size_t)row * bpr;
    float acc = 0.f;
    for (int b0 = lane; b0 < bpr; b0 += 32 * U) {
        uint4 qw[U];
        __half dv[U];
        #pragma unroll
        for (int u = 0; u < U; u++) {
            const int b = b0 + 32 * u;
            qw[u] = b < bpr ? __ldg(&qr[b]) : make_uint4(0x88888888u, 0x88888888u, 0x88888888u, 0x88888888u);
            dv[u] = b < bpr ? __ldg(&dr[b]) : __float2half(0.f);
        }
        #pragma unroll
        for (int u = 0; u < U; u++) {
            const int b = b0 + 32 * u;
            const uint32_t words[4] = {qw[u].x, qw[u].y, qw[u].z, qw[u].w};
            __half2 s = __float2half2_rn(0.f);
            #pragma unroll
            for (int k = 0; k < 4; k++) {
                const uint4 xv = xs[(b < bpr ? b : 0) * 4 + k];
                const __half2 *xh = reinterpret_cast<const __half2 *>(&xv);
                s = __hfma2(nib2(words[k], 0), xh[0], s);
                s = __hfma2(nib2(words[k], 4), xh[1], s);
                s = __hfma2(nib2(words[k], 8), xh[2], s);
                s = __hfma2(nib2(words[k], 12), xh[3], s);
            }
            acc += __half2float(dv[u]) * (__low2float(s) + __high2float(s));
        }
    }
    for (int o = 16; o > 0; o >>= 1) acc += __shfl_down_sync(0xffffffff, acc, o);
    if (lane == 0) y[row] = acc;
}

__global__ void read_sum(const uint4 *__restrict__ a, size_t n, uint32_t *out) {
    uint32_t s = 0;
    for (size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x; i < n; i += (size_t)gridDim.x * blockDim.x) {
        const uint4 v = __ldg(&a[i]);
        s ^= v.x ^ v.y ^ v.z ^ v.w;
    }
    if (s == 0x12345678u) *out = s;  // keeps the loads alive
}

__global__ void copy(const uint4 *__restrict__ a, uint4 *__restrict__ b, size_t n) {
    for (size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x; i < n; i += (size_t)gridDim.x * blockDim.x) b[i] = a[i];
}

static float ms(cudaEvent_t a, cudaEvent_t b) { float t; cudaEventElapsedTime(&t, a, b); return t; }

int main() {
    // A MiniCPM-1B-sized FFN projection; the whole model reads roughly 25 of these per token.
    const int rows = 5632, cols = 2048, bpr = cols / QK;
    std::vector<BlockQ4> w((size_t)rows * bpr);
    std::vector<__half> x(cols);
    srand(1);
    for (auto &blk : w) {
        blk.d = __float2half(0.01f + (rand() % 100) / 5000.f);
        for (auto &qb : blk.qs) qb = rand() & 0xFF;
    }
    for (auto &v : x) v = __float2half((rand() % 2000 - 1000) / 1000.f);

    // Repack: weight j of a block is ggml's low nibble of qs[j] (j < 16) or high nibble of qs[j-16].
    std::vector<uint4> qp(w.size());
    std::vector<__half> dp(w.size());
    for (size_t i = 0; i < w.size(); i++) {
        int v[QK];
        for (int j = 0; j < 16; j++) { v[j] = w[i].qs[j] & 0xF; v[j + 16] = w[i].qs[j] >> 4; }
        qp[i] = make_uint4(pack8(v), pack8(v + 8), pack8(v + 16), pack8(v + 24));
        dp[i] = w[i].d;
    }

    uint4 *dq, *dx; __half *dd; float *dy;
    CHECK(cudaMalloc(&dq, qp.size() * sizeof(uint4)));
    CHECK(cudaMalloc(&dd, dp.size() * sizeof(__half)));
    CHECK(cudaMalloc(&dx, cols * sizeof(__half)));
    CHECK(cudaMalloc(&dy, rows * sizeof(float)));
    CHECK(cudaMemcpy(dq, qp.data(), qp.size() * sizeof(uint4), cudaMemcpyHostToDevice));
    CHECK(cudaMemcpy(dd, dp.data(), dp.size() * sizeof(__half), cudaMemcpyHostToDevice));
    CHECK(cudaMemcpy(dx, x.data(), cols * sizeof(__half), cudaMemcpyHostToDevice));

    cudaEvent_t e0, e1; cudaEventCreate(&e0); cudaEventCreate(&e1);
    const int iters = 300;
    const double bytes = qp.size() * sizeof(uint4) + dp.size() * sizeof(__half);
    for (int warps : {2, 4, 8}) {
        dim3 grid((rows + warps - 1) / warps), block(32 * warps);
        q4_gemv<<<grid, block>>>(dq, dd, dx, dy, rows, bpr);
        CHECK(cudaDeviceSynchronize());
        cudaEventRecord(e0);
        for (int i = 0; i < iters; i++) q4_gemv<<<grid, block>>>(dq, dd, dx, dy, rows, bpr);
        cudaEventRecord(e1); CHECK(cudaEventSynchronize(e1));
        const double t = ms(e0, e1) / iters;
        printf("q4_gemv %dx%d, %d warps/block: %.3f ms, %.1f GB/s of weights\n", rows, cols, warps, t, bytes / t / 1e6);
    }

    for (int warps : {4, 8}) {
        dim3 grid((rows + warps - 1) / warps), block(32 * warps);
        const size_t smem = bpr * 4 * sizeof(uint4);
        auto run = [&](auto kernel, const char *name) {
            kernel<<<grid, block, smem>>>(dq, dd, dx, dy, rows, bpr);
            CHECK(cudaDeviceSynchronize());
            cudaEventRecord(e0);
            for (int i = 0; i < iters; i++) kernel<<<grid, block, smem>>>(dq, dd, dx, dy, rows, bpr);
            cudaEventRecord(e1); CHECK(cudaEventSynchronize(e1));
            const double t = ms(e0, e1) / iters;
            printf("%s, %d warps/block: %.3f ms, %.1f GB/s of weights\n", name, warps, t, bytes / t / 1e6);
        };
        run(q4_gemv_v3<2>, "v3 U=2");
        run(q4_gemv_v3<4>, "v3 U=4");
    }

    const size_t n = (size_t)bytes / sizeof(uint4);
    {
        uint32_t *o; CHECK(cudaMalloc(&o, 4));
        read_sum<<<256, 256>>>(dq, n, o); CHECK(cudaDeviceSynchronize());
        cudaEventRecord(e0);
        for (int i = 0; i < iters; i++) read_sum<<<256, 256>>>(dq, n, o);
        cudaEventRecord(e1); CHECK(cudaEventSynchronize(e1));
        printf("read-only stream: %.1f GB/s (the ceiling for a weight-streaming kernel)\n", bytes / (ms(e0, e1) / iters) / 1e6);
    }
    uint4 *ca, *cb; CHECK(cudaMalloc(&ca, n * sizeof(uint4))); CHECK(cudaMalloc(&cb, n * sizeof(uint4)));
    copy<<<128, 256>>>(ca, cb, n); CHECK(cudaDeviceSynchronize());
    cudaEventRecord(e0);
    for (int i = 0; i < iters; i++) copy<<<128, 256>>>(ca, cb, n);
    cudaEventRecord(e1); CHECK(cudaEventSynchronize(e1));
    const double tc = ms(e0, e1) / iters;
    printf("copy: read %.1f GB/s (read + write %.1f GB/s)\n", bytes / tc / 1e6, 2 * bytes / tc / 1e6);

    // CPU reference for 256 rows; error relative to the output's RMS (single rows can sum to ~0).
    std::vector<float> y(rows);
    CHECK(cudaMemcpy(y.data(), dy, rows * sizeof(float), cudaMemcpyDeviceToHost));
    double err = 0, rms = 0;
    for (int rw = 0; rw < 256; rw++) {
        double ref = 0;
        for (int b = 0; b < bpr; b++) {
            const BlockQ4 &blk = w[(size_t)rw * bpr + b];
            for (int j = 0; j < 16; j++) {
                ref += __half2float(blk.d) * ((blk.qs[j] & 0xF) - 8) * __half2float(x[b * QK + j]);
                ref += __half2float(blk.d) * ((blk.qs[j] >> 4) - 8) * __half2float(x[b * QK + j + 16]);
            }
        }
        err = fmax(err, fabs(ref - y[rw]));
        rms += ref * ref;
    }
    rms = sqrt(rms / 256);
    printf("max abs error %.2e, output rms %.2e (relative %.2e): %s\n", err, rms, err / rms, err / rms < 1e-2 ? "CORRECT" : "WRONG");
    return err / rms < 1e-2 ? 0 : 1;
}
