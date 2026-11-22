# E6: how fast can LLM decoding run on the Nano's GPU?

The question: llama.cpp generates MiniCPM5-1B at 6 to 7 tokens/s on the Nano. Is that the hardware,
or the software path?

## Measured (2026-11-22, Jetson Nano 4 GB, GPU capped at 614.4 MHz by the 10 W supply profile)

| What | Result |
|---|---|
| Read-only stream of 6.5 MB (`read_sum`) | 22.0 GB/s: the ceiling for any weight-streaming kernel |
| Copy kernel | 9.9 GB/s read (19.7 GB/s read and write) |
| llama.cpp MiniCPM5-1B Q4_K_M | 6.0 tok/s generation; 5.5 tok/s for a 16-token prompt, 36 tok/s at 256 |
| llama.cpp MiniCPM5-1B Q4_0 (requantized from the official F16) | 7.1 tok/s generation, about 4.5 GB/s of weights |
| llama.cpp MiniCPM5-1B Q8_0 | 4.6 tok/s |
| `q4_gemv.cu` v1: ggml's 18-byte block, per-element int to half | 1.0 GB/s |
| `q4_gemv.cu` v2: repacked 16-byte nibble chunks, magic-number unpack to half2, `__hfma2` | 4.7 GB/s, correct (error 0.2 % of output RMS) |
| v3: activations in shared memory, 2 or 4 blocks in flight per lane | no gain (4.6 and 3.9 GB/s) |

## What it means

- llama.cpp's decode path on sm_53 is a fallback: its quantized kernels need `__dp4a` (sm_61+), the
  old half-precision DMMV kernels were removed, and MMQ is off below sm_61. It runs at about 20 % of
  the memory ceiling.
- More loads in flight did not help, so the kernel is not latency-bound. It is instruction-bound:
  about two instructions per weight on one 128-core SM at 537 to 614 MHz.
- The ceiling is real headroom: 22 GB/s over MiniCPM's 0.63 GB of Q4_0 weights is about 35 tokens/s,
  five times today. A tuned kernel reaching half the ceiling would be about 3x faster (estimate).

## Next levers (not yet tried)

1. Two or four rows per warp, so each activation load serves several rows.
2. Fold the Q4_0 offset of 8 out of the inner loop (subtract 8 x the block's activation sum once).
3. Hold the GPU at its cap while decoding (devfreq sits at the 537.6 MHz floor between short kernels).
4. Then the same treatment for the small-batch prompt path (16 to 64 tokens), which llama.cpp sends
   through dequantize-then-GEMM on this GPU.

Build on the Nano: `nvcc -O3 -arch=sm_53 -ccbin g++-13 q4_gemv.cu -o q4_gemv && ./q4_gemv`
