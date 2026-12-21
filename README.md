# termux-ai

Run **Claude Code** and **OpenAI Codex CLI** natively in [Termux](https://termux.dev) on Android, no proot or Linux container. Optionally, run **local models on the phone's NPU** with no internet, and point Claude Code or Codex at them ([below](#local-models-on-the-npu-offline)).

Target: Samsung Galaxy S25 / S25+ / S25 Ultra and newer (Snapdragon 8 Elite for Galaxy, 64-bit only). In Termux terms that's **`aarch64`** (Android ABI `arm64-v8a`, npm `arm64`). Any aarch64 Android phone on Android 10+ should work the same way.

## Quick start

On the phone, in Termux (install Termux from F-Droid or GitHub, not the old Play Store build):

```sh
pkg install -y git
git clone <this repo> ~/termux-ai     # or copy the folder over
cd ~/termux-ai
bash install.sh
```

Then:

```sh
claude                       # log in with the link it prints
codex login --device-auth    # then run: codex
```

The script first checks which Termux packages it needs (`curl`, `jq`, `glibc-runner`, `patchelf`, `codex`, ...). It lists any that are missing and asks before running `pkg install`. Pass `-y` to install them without asking.

Before installing Claude Code, the script looks for leftovers from earlier installs:
- npm global `@anthropic-ai/claude-code` packages
- other `claude` or `claude-fast` executables on your PATH, or in `~/.local/bin` and `~/.bun/bin`
- `~/.claude/local` and `~/.local/share/claude`
- `claude` aliases and functions in `.bashrc`, `.zshrc`, `.profile` and the like

It lists what it finds and asks before cleaning up. Files and folders are moved to `~/.local/share/termux-ai/backup/<date>/`, not deleted, and each rc file is copied there before its lines are commented out.

Re-run `bash install.sh` to update both. Other options: `--claude-only`, `--codex-only`, `--claude-version latest|stable|2.1.xxx`, `--claude-legacy`, `--upgrade` (runs `pkg upgrade` first), `--doctor`, `--uninstall`.

## Which Claude Code version you get

By default you get the newest **stable** release from npm (`npm view @anthropic-ai/claude-code dist-tags`). Use `--claude-version latest` for the newest release. That's the current native build, with the current model list.

The old **2.1.112** (April 2026) is installed only if you pass `--claude-legacy`, or if the native build fails on your phone and you answer yes to the prompt. With `-y`, the script never falls back to it. 2.1.112 shows an older model list and an npm deprecation notice.

To check what's actually running:

```sh
claude --version          # e.g. 2.1.332 (Claude Code)
which -a claude           # first entry must be /data/data/com.termux/files/usr/bin/claude
bash install.sh --doctor  # wrapper mode (patched / ldso / legacy), leftovers, last native error
```

If the native build fails, the error output is saved to `~/.local/share/termux-ai/claude-native-error.log`.

## Local models on the NPU (offline)

`npu` runs [llama.cpp](https://github.com/ggml-org/llama.cpp) on the Snapdragon's Hexagon NPU and serves it at `http://127.0.0.1:8080`. That address works with Claude Code, Codex, the browser, and any OpenAI-compatible tool. Nothing leaves the phone, and it works in airplane mode.

Tested on a Galaxy Z Fold 8 (Snapdragon 8 Elite Gen 5, SM8850, Hexagon v81, 12 GB RAM). The llama.cpp Hexagon backend also supports v73/v75/v79 (8 Gen 3 / 8 Elite).

### How it works, and why it needs Wireless debugging

- **Termux can't open the NPU.** Android's SELinux policy blocks the `untrusted_app` domain from `/dev/fastrpc-cdsp`. Android's debug shell (`adb shell`, uid 2000) can open it read-only, which is all Qualcomm's FastRPC needs. So `npu` uses Wireless debugging to talk to the phone's own adb. The server runs as the shell user from `/data/local/tmp`, and Termux talks to it over localhost.
- **The NPU code can't be built on the phone.** Qualcomm's Hexagon SDK only runs on x86-64 Linux. `.github/workflows/llama-npu.yml` builds llama.cpp with the Hexagon, OpenCL and CPU backends in GitHub Actions, using llama.cpp's own `snapdragon-toolchain` image. A run takes about 11 minutes and is free for public repos. `npu install-build` downloads the result and copies it over.

### Setup

```sh
bash install.sh --npu-only            # links npu into $PREFIX/bin; installs android-tools and gh
gh workflow run llama-npu.yml         # once: build llama.cpp for the NPU (needs `gh auth refresh -s workflow`)
```

Then turn on **Settings > Developer options > Wireless debugging**. Unfold the Fold, or use split screen, so the pairing code stays visible:

```sh
npu pair 37115 482913                 # once: port + code from "Pair device with pairing code"
npu connect 45635                     # port from the main Wireless debugging screen (changes on reboot)
npu install-build                     # fetch the latest successful build and copy it to the phone
npu pull unsloth/Qwen3.5-4B-GGUF Qwen3.5-4B-Q4_0.gguf
npu start qwen                        # or: npu start  (last-used model)
```

### Using it

| | |
|---|---|
| `npu chat` | open llama.cpp's chat page in the browser |
| `npu codex [args]` | Codex with the local model (Responses API, custom provider, only for that run) |
| `npu claude [args]` | Claude Code with the local model (`ANTHROPIC_BASE_URL` set only for that run; your normal `claude` is unchanged) |
| `eval "$(npu env)"` | `OPENAI_BASE_URL`/`OPENAI_API_KEY` for pi, aider, opencode and other tools |
| `npu status` / `npu log` / `npu stop` | check, follow the log, stop |
| `npu models` / `npu bench [model]` | list models, NPU vs CPU benchmark |

After a reboot, Wireless debugging is off and the server is gone. Turn it back on and run `npu connect NEWPORT && npu start`.

Next steps toward a faster, single-model NPU engine (and 35B-A3B MoE models in about 4 GB of RAM) are planned in [docs/custom-engine-plan.md](docs/custom-engine-plan.md).

### Offline / airplane mode

Android only allows Wireless debugging while the phone is on a Wi-Fi network (no internet needed). To keep using the NPU after you leave Wi-Fi, run this once while connected:

```sh
npu offline        # runs `adb tcpip 5555` and saves 127.0.0.1:5555 as the address
```

adbd then also listens on port 5555 on every interface, loopback included, so `npu start`, `npu codex` and the rest keep working with Wi-Fi off or in airplane mode. **This lasts until the next reboot.** Android may also close it if you turn Wireless debugging off by hand. `npu offline off` undoes it. Not yet confirmed on the Fold 8; check with `npu status` after turning Wi-Fi off.

### Measured speeds (Galaxy Z Fold 8)

| Model (Q4_0) | Where | Prompt reading | Writing |
|---|---|---|---|
| Llama 3.2 1B | NPU | 13,111 tok/s | 74.8 tok/s |
| Llama 3.2 1B | CPU, 8 threads | 480 tok/s | 22.9 tok/s (±15, throttles) |
| Granite 4.2 8B | NPU, 1 session | 1,623 tok/s | 10.3 tok/s |
| Granite 4.2 8B | NPU, 2 sessions | 1,596 tok/s | 11.9 tok/s |
| **Qwen3.5 4B** | NPU, 16K context | 230 tok/s (short prompt) | **22 tok/s** |

With Qwen3.5 4B on the NPU, fully offline, a small task ("create sum.py that prints the sum of 1 to 100, run it, report the output") worked end to end in both agents: `npu codex` in 24 s (7.1K tokens) and `npu claude` in 36 s. The server used about 2.3 GB of RAM, leaving about 1-1.5 GB free.

Prompt reading is about 27× faster on the NPU, which matters most for coding agents because they resend big prompts every turn. Writing speed is limited by memory bandwidth, so the gain there is smaller, but the NPU holds its speed while the CPU throttles.

### Limits and safety

- **RAM.** The phone can hard-reboot, or overheat and kill Termux, if it runs out. On a 12 GB Fold 8, only about 4 GB is free even with every app closed, because Android and One UI keep the rest. Before starting, `npu start` reads the model's layer layout from the GGUF file and adds up the model, its context memory (KV cache), about 400 MB of working memory, and 768 MB of headroom (the estimate runs about 300 MB high). If you didn't pass `--ctx`, it halves the context until it fits, down to 16K (`NPU_MIN_CTX`). Otherwise it refuses. `--ctx N`, `--kv f16`, `--force` and `NPU_MIN_FREE_MB` in `~/.config/termux-ai/npu.env` change this.
- **Context memory depends on the model, not just its size.** Only layers with full attention keep a KV cache. Hybrid models like Qwen3.5 have full attention in 1 layer out of 4, so they need far less:

  | Model | Attention layers | KV per token (f16) | 32K context, q8_0 |
  |---|---|---|---|
  | Llama 3.2 1B | 16 / 16 | 32 KB | 0.5 GB |
  | Qwen3.5 4B | 8 / 32 | 32 KB | 0.5 GB |
  | Granite 4.2 8B | 40 / 40 | 160 KB | 2.7 GB (5 GB at f16) |

  `npu` stores the context as q8_0 (`-ctk q8_0 -ctv q8_0 -fa on`), about half the size of f16.
- **What fits on a 12 GB phone:** 3-4B models in Q4_0 (about 2-2.6 GB), such as `unsloth/Qwen3.5-4B-GGUF` `Qwen3.5-4B-Q4_0.gguf`. Granite 4.2 8B runs (11.5 tok/s) but leaves about 0.8 GB free and overheated the phone. The 32K-context attempt rebooted it.
- **Context.** Claude Code's and Codex's built-in prompts are 9-13K tokens, so `npu` defaults to `--ctx 32768`. Use 16384 if memory is short.
- **Model size per NPU session is about 3.5 GB.** `npu` splits bigger models across sessions automatically (`GGML_HEXAGON_DEVICES`, `--device HTP0,HTP1`).
- **Chat templates.** Qwen-family templates refuse a system message anywhere but first ("System message must be at the beginning"), but Codex and Claude Code send several, so the server returns 500 and Codex shows "Reconnecting... / high demand". `npu start` detects this rule in the model's template and serves a patched copy (`--chat-template-file`) that keeps the later system messages in place.
- **Thinking.** Qwen3.5 thinks before answering by default. For quick API calls, send `"chat_template_kwargs": {"enable_thinking": false}`, or a short `max_tokens` can run out before any answer appears.
- **Quant types.** Use **Q4_0** (or Q8_0 / MXFP4). Other types may fall back to the CPU.
- **Quality.** Local models are much weaker than cloud Claude/GPT. 1B models can't drive Claude Code or Codex; they loop. The 3-4B models that fit a 12 GB phone are good for chat, explaining code, short scripts and small edits, but unreliable as agents for multi-step tasks. For those, use the cloud models.
- **Battery optimization.** Turn it off for Termux, or Android may kill adb during long runs.

## Why a script is needed

| | How it ships upstream (Dec 2026) | Problem on Termux | What this script does |
|---|---|---|---|
| **Claude Code** | Since 2.1.113 the npm package is only a launcher for a closed-source native binary (`@anthropic-ai/claude-code-linux-arm64`, a Bun-compiled glibc ELF; a `-musl` variant also exists). The last pure-JS release is 2.1.112. | Android uses bionic libc, not glibc or musl, so the binary can't start, and npm skips it because the OS reports `android`. There's no source to compile. | Downloads the official linux-arm64 binary from npm, checks its sha512, installs Termux's `glibc-runner`, patches the binary's ELF interpreter with `patchelf`, and puts a wrapper at `$PREFIX/bin/claude`. |
| **Codex CLI** | Open-source Rust (`openai/codex`, `codex-rs`). npm ships prebuilt Linux musl binaries only. | The musl build can't resolve DNS on Android (no `/etc/resolv.conf`). Building from source needs V8 (`rusty_v8`), which has no Android prebuilt and is impractical to compile on a phone. | Installs Termux's official `codex` package, which Termux's CI builds from the upstream Rust source (including V8) with Android patches. It's a bionic-native binary. |

**Nothing is compiled on your phone.** The script only downloads and configures binaries, so it finishes in minutes rather than hours:

- **Codex** is compiled from OpenAI's Rust source by Termux's build servers and installed as a normal package.
- **Claude Code** can't be built from source because Anthropic doesn't publish it. The [anthropics/claude-code](https://github.com/anthropics/claude-code) repo holds only docs, plugins and the changelog. The script adapts the official binary instead.

## What the Claude Code wrapper does

`$PREFIX/bin/claude` is a short bash script that:

- **Unsets `LD_PRELOAD`.** Termux's `libtermux-exec` is a bionic library and crashes a glibc process. The wrapper saves the value and restores it through `BASH_ENV` in the shells Claude spawns, so `git`, `npm` and scripts with `#!/usr/bin/env` shebangs keep working inside Claude.
- **Sets `DISABLE_INSTALLATION_CHECKS=1`** so Claude doesn't tell you to switch from npm to the native installer. That advice doesn't apply here.
- **Disables the auto-updater** (`DISABLE_AUTOUPDATER=1`, also written to `~/.claude/settings.json`). `claude update` would replace the patched binary with one that can't run. Update by re-running `install.sh`.
- **Fixes DNS.** It writes `resolv.conf`, `nsswitch.conf` and `hosts` into `$PREFIX/glibc/etc` and preloads a small JS file that points Bun's resolver at 1.1.1.1 and 8.8.8.8. Without this, Claude hangs at "Checking connectivity".
- **Sets `SHELL`, `TMPDIR` and `CLAUDE_CODE_TMPDIR`** to Termux paths.

If the patched binary won't start, the installer retries by running it through `ld.so` directly. If that fails too, it offers the legacy pure-JS 2.1.112 on Node (`--claude-legacy`).

Binaries are stored in `~/.local/share/termux-ai/claude/<version>/`, and the two newest versions are kept.

## Logging in

- **Claude Code:** run `claude` and open the printed URL in your phone's browser, then paste the code back. If the login hangs or says the service isn't available in your region, run `claude setup-token` on a desktop where you're logged in and set `export CLAUDE_CODE_OAUTH_TOKEN=...` in `~/.bashrc` on the phone. An API key also works: `export ANTHROPIC_API_KEY=...`.
- **Codex:** `codex login --device-auth` gives a code to enter at the URL it prints. You can also copy `~/.codex/auth.json` from a desktop that's already logged in.

## Troubleshooting

- **`claude --version` segfaults or fails right after install.** Some glibc-runner builds crash on syscalls that newer Bun versions use. Run `pkg upgrade` (to get a newer glibc-runner) and re-run the script. Try an older version with `--claude-version 2.1.3xx`, or use `--claude-legacy` as a last resort.
- **Hangs at "Checking connectivity".** Check `cat $PREFIX/glibc/etc/resolv.conf`. If you use a VPN or Private DNS that blocks public resolvers, put your own nameserver there.
- **Hook or statusline scripts fail with exit 127.** Use Termux shebangs such as `#!/data/data/com.termux/files/usr/bin/bash` or `#!/usr/bin/env bash`. Plain `#!/bin/bash` doesn't exist on Android.
- **`pkg` can't find `codex` or `glibc-runner`.** Run `termux-change-repo`, pick a current mirror, then `pkg update`.
- **Android kills long sessions.** Run `termux-wake-lock`. On Android 12+, also turn off "phantom process" killing in Developer options (Samsung: Settings > Developer options > "Disable child process restrictions").

## Fallback: full Linux in proot

If the native route ever breaks after an upstream release, `pkg install proot-distro && proot-distro install ubuntu && proot-distro login ubuntu`, then use the official installers inside Ubuntu. It's slower, but it uses unmodified upstream builds.

## References

- [anthropics/claude-code#50270](https://github.com/anthropics/claude-code/issues/50270): native binary breaks Termux (2.1.113+)
- [termux-packages: packages/codex](https://github.com/termux/termux-packages/tree/master/packages/codex): how Termux builds Codex
- [openai/codex#11809](https://github.com/openai/codex/issues/11809): musl Codex build fails on Termux
- [llama.cpp Snapdragon/Hexagon backend docs](https://github.com/ggml-org/llama.cpp/tree/master/docs/backend/snapdragon): build toolchain and `GGML_HEXAGON_*` settings
- [ferrumclaudepilgrim/claude-code-android](https://github.com/ferrumclaudepilgrim/claude-code-android): glibc-runner + patchelf approach this script follows
