# termux-ai

Run **Claude Code** and **OpenAI Codex CLI** natively in [Termux](https://termux.dev) on Android, no proot or Linux container.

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
- [ferrumclaudepilgrim/claude-code-android](https://github.com/ferrumclaudepilgrim/claude-code-android): glibc-runner + patchelf approach this script follows
