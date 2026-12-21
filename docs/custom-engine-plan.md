# Plan: a custom NPU inference engine for the Galaxy Z Fold 8

Goal: an engine written for **one chip** (Snapdragon 8 Elite Gen 5, Hexagon v81) and **one model family** (Qwen3.5/Qwen4 hybrids), faster and cooler than llama.cpp's general-purpose Hexagon backend, and eventually able to run a 35B-A3B mixture-of-experts model on a 12 GB phone.

Inspiration: [@redp314](https://x.com/redp314/status/2130027338125721705) reports Qwen4-35B-A3B plus a 20B Engram table on the same phone (12 GB) in about 6 GB of RAM: about 520 tok/s reading and 22 tok/s writing, in bare-metal Hexagon C with no llama.cpp or QNN. **These numbers aren't independently verified, and the code isn't public.**

## Where we are now (measured, llama.cpp `18e1bd7`, Hexagon backend)

| Model (Q4_0) | Reading | Writing | RAM in use | Notes |
|---|---|---|---|---|
| Llama 3.2 1B | 13,111 tok/s (pp512) | 74.8 tok/s | ~1 GB | |
| Granite 4.2 8B | 1,623 tok/s (pp512) | 10-12 tok/s | ~5 GB | overheated the phone |
| Qwen3.5 4B | 230 tok/s (short prompt) | 22 tok/s | ~2.3-2.8 GB | Codex/Claude tasks work |

Constraints found so far:
- **Only the adb shell user (uid 2000) can open `/dev/fastrpc-*`.** Termux can't. Everything runs through Wireless debugging (`npu`).
- **About 4 GB of RAM is free** with all apps closed. The OS keeps about 7 GB.
- **NPU-side model buffers are pinned**, so they can't swap. An out-of-memory condition can reboot the phone.
- **Heat is a real limit.** Sustained 8B runs overheated the phone and Termux was killed.
- **About 3.5 GB of mapped memory per NPU session.** VTCM (on-chip memory) is 8 MB. The NPU has 10 hardware threads, 8 HVX vector units and 1 HMX matrix unit.

## Why a single-model engine can be faster

1. **One call per token instead of many.** llama.cpp splits the model into graph ops and calls between the CPU and NPU repeatedly. A dedicated engine runs the whole forward pass on the NPU in one FastRPC call.
2. **Fused layers in VTCM.** Keep a layer's activations (norm, projections, router, experts, residual) in the 8 MB VTCM and only go to DRAM for weights. Writing speed is limited by memory bandwidth, so cutting DRAM traffic is what raises tok/s.
3. **Weights pre-packed for HMX/HVX.** Repack once, offline, into the tile layout the matrix unit consumes, instead of converting at runtime.
4. **Dedicated kernels for the hybrid layers.** Qwen3.5 4B has 24 Gated DeltaNet (linear-attention) layers and 8 full-attention layers out of 32. The DeltaNet recurrent-state update deserves its own HMX kernel.
5. **Streaming from storage.** For MoE models, keep hot experts in a RAM cache and read cold ones directly from UFS. For Engram-style lookup tables, read only the needed rows from storage. This is how 35B-class models can fit a 4 GB budget.

## What needs a real computer

| Task | Phone only? | Notes |
|---|---|---|
| Building NPU code | yes | GitHub Actions with `ghcr.io/snapdragon-toolchain/arm64-android:v0.8` (Hexagon SDK + NDK r28b), like `.github/workflows/llama-npu.yml` |
| Running and benchmarking | yes | `adb shell` from `/data/local/tmp`, as `npu` does |
| Hexagon simulator and profiler | **no** | Hexagon SDK runs only on x86-64 Linux (or WSL2). Needed for fast unit tests and cycle-level profiling |
| Debugging DSP crashes | **mostly no** | On the phone a DSP fault just kills the session, with little information |
| Writing the code | either | Claude Code works on the phone. A keyboard and big screen help for weeks of C |

PC setup: Ubuntu 22.04/24.04 (or WSL2), Docker, the toolchain image above, a Qualcomm account to download the Hexagon SDK for the simulator and docs, and `adb` (wireless or USB) to the phone.

## Phases

Each phase ends with numbers in a results table, measured with the same prompts. Don't move on until the current phase is correct.

### Phase 0: tune what exists (days, phone only)
- Sweep llama.cpp's `GGML_HEXAGON_*` settings on Qwen3.5 4B: `MM_SELECT` (HVX, FP16 HMX, W8A8 HMX), `OPFUSION`, `POWER_MODE`, `NHVX`, `VTCM_SIZE`, `HOSTBUF`, `OPBATCH`/`OPQUEUE`, and the KV-cache type.
- Add `npu bench --sweep` to record tok/s for reading and writing, plus temperature and battery current if readable from `adb shell` (`/sys/class/power_supply/battery/current_now`, real thermal zones).
- **Output:** best settings become `npu` defaults, and this is the baseline the custom engine must beat.

### Phase 1: "hello NPU" (1-2 weeks, PC recommended)
- Minimal FastRPC project: IDL interface, ARM host program, DSP skeleton (`libengine_skel.so`), unsigned protection domain. Built in Actions, run from `adb shell`.
- Kernels: a Q4_0 x f32 matrix-vector product on HVX, then on HMX. Compare against a CPU reference (max abs error) and measure GB/s against the phone's memory bandwidth.
- Learn from llama.cpp's open source Hexagon code (`ggml/src/ggml-hexagon/`, its HTP ops and HMX matmul paths), which already handles VTCM allocation, DMA and HMX on v81.
- **Output:** the matvec runs at a measured fraction of peak bandwidth, with error below 1e-3 relative.

### Phase 2: dense engine for Qwen3.5 4B (3-6 weeks)
- **Loader:** read the GGUF we already use (`Qwen3.5-4B-Q4_0.gguf`). An offline tool repacks the weights into the engine's layout, done once per model.
- **Kernels on the NPU:** RMSNorm, Q4_0 matmul (HMX), RoPE, full attention for the 8 attention layers (q8_0 KV cache), Gated DeltaNet for the 24 linear layers (conv1d, gating, state update), SwiGLU MLP, output head.
- **CPU side:** tokenizer, chat template (reuse the patched template logic from `npu`), sampling.
- **One FastRPC call per token** for generation, and a batched prefill path for prompts.
- **Correctness:** compare per-layer hidden states and final logits with llama.cpp CPU on fixed prompts (cosine similarity > 0.999), then perplexity on a small text set.
- **Targets:** writing > 22 tok/s (beat llama.cpp), lower joules per token, stable for 10+ minutes without throttling.

### Phase 3: OpenAI- and Anthropic-compatible server (1 week)
- A small HTTP server with `/v1/chat/completions`, `/v1/responses`, `/v1/messages` and `/health`, the endpoints `npu codex`/`npu claude` already use. Alternatively, link the engine behind llama-server's HTTP layer.
- `npu start --engine custom` launches it the same way as llama-server today.
- **Output:** `npu codex` completes the to-do-app benchmark task on the custom engine.

### Phase 4: MoE, Qwen4-35B-A3B (1-3 months)
- **Fused MoE layer in VTCM:** router, top-k experts, weighted sum, residual. Activations never leave VTCM.
- **Memory budget about 3.5 GB:** keep attention/DeltaNet weights, shared expert, embeddings and an LRU expert cache in RAM. Read cache misses from UFS with direct I/O (`O_DIRECT`, aligned reads), prefetching the next layer's likely experts while the current one computes.
- **Measure** the expert cache hit rate and UFS read throughput. These decide whether 20 tok/s is reachable. With no caching, reading about 1.7 GB of active weights per token from storage would cap it near 2 tok/s, so the cache hit rate is everything.
- Fall back to lower-bit experts (for example Q3/Q2 for cold experts) if needed.
- **Targets:** first run at any speed with RAM under 4 GB, then optimize toward 15-20 tok/s.

### Phase 5: Engram-style storage tables (optional)
- Only if the model we target ships an Engram/lookup-table module. Stream the needed rows from UFS per token, and never map the whole table into RAM.

## Measuring

- **Speed:** tok/s for reading (512 and 4K prompts) and writing (128 tokens), median of 3 runs, phone cooled to a start temperature first.
- **Quality:** logits match against llama.cpp, then perplexity, then the Codex tasks (`sum.py`, the to-do app with tests).
- **Heat and power:** temperature and battery current over a 10-minute run.
- **Memory:** `MemAvailable` before, during and after, plus the engine's own pinned-buffer total.

## Risks

- **Thin documentation** for HMX and v81 specifics. llama.cpp's source is the best public reference.
- **DSP debugging is slow** without the simulator, so do Phase 1+ with a PC.
- **Heat:** faster kernels concentrate power. Watch thermals and add a power-mode setting.
- **Android changes:** an update could tighten SELinux for the shell user's FastRPC access.
- **The inspiration is unverified.** Treat 22 tok/s for 35B-A3B as a hypothesis, not a promise.

## Suggested repo layout

```
engine/
  host/        ARM side: loader, tokenizer, sampler, HTTP server
  dsp/         Hexagon side: kernels, layer fusion, VTCM/DMA management
  idl/         FastRPC interface
  tools/       weight repacker, logit comparer, bench scripts
.github/workflows/engine.yml   build with the snapdragon-toolchain image
```
