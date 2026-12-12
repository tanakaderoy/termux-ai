#!/data/data/com.termux/files/usr/bin/bash
# termux-ai: install Claude Code and OpenAI Codex CLI natively in Termux (aarch64).
#
#   Claude Code  -> official linux-arm64 (glibc) binary from npm, run through
#                   Termux's glibc-runner (interpreter patched with patchelf).
#                   Optional fallback: the last pure-JS release (2.1.112) on Node.
#   Codex CLI    -> Termux's own `codex` package, which Termux builds from the
#                   upstream Rust source with Android patches.
#
# Usage: ./install.sh [options]      (run ./install.sh --help)

# Re-exec under bash if started with `sh install.sh` (Android's sh is mksh).
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

set -euo pipefail

# ---------------------------------------------------------------- settings --
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
TERMUX_AI_HOME="${TERMUX_AI_HOME:-$HOME/.local/share/termux-ai}"
CLAUDE_DIR="$TERMUX_AI_HOME/claude"
GLIBC_PREFIX="$PREFIX/glibc"
GLIBC_LD="$GLIBC_PREFIX/lib/ld-linux-aarch64.so.1"
NPM_REGISTRY="${NPM_REGISTRY:-https://registry.npmjs.org}"
CLAUDE_LEGACY_VERSION="2.1.112"   # last release that shipped cli.js

DO_CLAUDE=1
DO_CODEX=1
CLAUDE_VERSION="${CLAUDE_VERSION:-stable}"   # stable | latest | x.y.z
CLAUDE_MODE="native"                          # native | legacy
ASSUME_YES=0
SKIP_PKG_UPGRADE=0
UNINSTALL=0

# ------------------------------------------------------------------ output --
if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '%s  ok%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%swarn%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%serror%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
termux-ai installer

  ./install.sh                     install/update Claude Code and Codex
  ./install.sh --claude-only       only Claude Code
  ./install.sh --codex-only        only Codex
  ./install.sh --claude-version V  Claude Code version: stable (default), latest, or e.g. 2.1.346
  ./install.sh --claude-legacy     install Claude Code $CLAUDE_LEGACY_VERSION (pure JS on Node) instead of the native binary
  ./install.sh --skip-upgrade      don't run 'pkg upgrade' first
  ./install.sh -y                  answer yes to prompts
  ./install.sh --uninstall         remove what this script installed (keeps ~/.claude and ~/.codex)

Re-run the script any time to update.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --claude-only)    DO_CODEX=0 ;;
    --codex-only)     DO_CLAUDE=0 ;;
    --claude-version) shift; CLAUDE_VERSION="${1:?missing version}" ;;
    --claude-version=*) CLAUDE_VERSION="${1#*=}" ;;
    --claude-legacy)  CLAUDE_MODE="legacy" ;;
    --skip-upgrade)   SKIP_PKG_UPGRADE=1 ;;
    -y|--yes)         ASSUME_YES=1 ;;
    --uninstall)      UNINSTALL=1 ;;
    -h|--help)        usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || return 1
  local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]
}

# ----------------------------------------------------------- preconditions --
preflight() {
  step "Checking environment"
  [ -d "$PREFIX" ] && [[ "$PREFIX" == *com.termux* ]] || die "this script must run inside Termux (PREFIX=$PREFIX)"
  local arch; arch="$(uname -m)"
  [ "$arch" = "aarch64" ] || die "unsupported CPU arch '$arch' (need aarch64 / arm64-v8a)"
  [ "$(id -u)" != 0 ] || die "don't run this as root/su; run it as the normal Termux user"
  command -v pkg >/dev/null || die "'pkg' not found; is this the F-Droid/GitHub build of Termux?"
  ok "Termux on $arch, Android $(getprop ro.build.version.release 2>/dev/null || echo '?'), $(getprop ro.product.model 2>/dev/null || echo 'unknown device')"
  # Android's toybox df has no -m; -k works on toybox, busybox and coreutils.
  local free_kb free_mb
  free_kb=$(df -k "$HOME" 2>/dev/null | awk 'NR>1 && $4 ~ /^[0-9]+$/ {v=$4} END{print v}') || true
  if [ -n "${free_kb:-}" ]; then
    free_mb=$((free_kb / 1024))
    [ "$free_mb" -ge 1500 ] || warn "only ${free_mb} MB free in \$HOME; Claude Code alone needs ~700 MB during install"
  else
    warn "could not determine free space; make sure ~1.5 GB is free"
  fi
}

# --force-confnew stops dpkg from pausing on config-file prompts.
pkg_install() { DEBIAN_FRONTEND=noninteractive pkg install -y -o Dpkg::Options::=--force-confnew "$@"; }
pkg_refresh() { pkg update; }

base_packages() {
  step "Installing base packages"
  if [ "$SKIP_PKG_UPGRADE" = 0 ]; then
    DEBIAN_FRONTEND=noninteractive pkg upgrade -y -o Dpkg::Options::=--force-confnew
  else
    pkg_refresh
  fi
  pkg_install curl jq tar gzip coreutils openssl-tool git ripgrep
  ok "base packages"
}

# ------------------------------------------------------------- Claude Code --
npm_meta() {  # $1 package, $2 version-or-tag -> JSON on stdout
  curl -fsSL "$NPM_REGISTRY/${1/\//%2f}/$2"
}

resolve_claude_version() {
  case "$CLAUDE_VERSION" in
    stable|latest|next)
      curl -fsSL "$NPM_REGISTRY/-/package/@anthropic-ai%2fclaude-code/dist-tags" | jq -r --arg t "$CLAUDE_VERSION" '.[$t] // empty' ;;
    *) echo "$CLAUDE_VERSION" ;;
  esac
}

setup_glibc() {
  step "Installing glibc-runner (glibc userland for Termux)"
  if [ ! -x "$GLIBC_LD" ]; then
    pkg_install glibc-repo
    pkg_refresh
    pkg_install glibc-runner
  fi
  pkg_install patchelf
  [ -x "$GLIBC_LD" ] || die "glibc loader not found at $GLIBC_LD after installing glibc-runner"

  # glibc reads its config from $PREFIX/glibc/etc, which Android doesn't populate.
  # Without these, DNS fails and Claude hangs on "Checking connectivity".
  mkdir -p "$GLIBC_PREFIX/etc"
  if [ ! -s "$GLIBC_PREFIX/etc/resolv.conf" ]; then
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$GLIBC_PREFIX/etc/resolv.conf"
    ok "wrote $GLIBC_PREFIX/etc/resolv.conf"
  fi
  if [ ! -s "$GLIBC_PREFIX/etc/nsswitch.conf" ]; then
    cat > "$GLIBC_PREFIX/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
shadow: files
hosts: files dns
networks: files
protocols: files
services: files
EOF
    ok "wrote $GLIBC_PREFIX/etc/nsswitch.conf"
  fi
  if [ ! -s "$GLIBC_PREFIX/etc/hosts" ]; then
    printf '127.0.0.1 localhost\n::1 localhost ip6-localhost\n' > "$GLIBC_PREFIX/etc/hosts"
  fi
  ok "glibc ready: $GLIBC_LD"
}

# Small helpers the wrapper uses at runtime.
write_runtime_helpers() {
  mkdir -p "$TERMUX_AI_HOME"

  # Bun (which Claude Code is built with) can use c-ares, which reads the
  # hard-coded /etc/resolv.conf. Point Node's dns module at public resolvers.
  cat > "$TERMUX_AI_HOME/setdns.js" <<'EOF'
try { require("dns").setServers(["1.1.1.1", "8.8.8.8", "8.8.4.4"]); } catch (_) {}
EOF

  # The wrapper must unset LD_PRELOAD (Termux's bionic libtermux-exec would
  # crash a glibc process). Child shells that Claude spawns are bionic again,
  # so restore it there via BASH_ENV, which non-interactive bash sources.
  cat > "$TERMUX_AI_HOME/bash_env.sh" <<'EOF'
# sourced by non-interactive bash started from Claude Code (termux-ai)
if [ -n "${TERMUX_AI_LD_PRELOAD:-}" ] && [ -z "${LD_PRELOAD:-}" ]; then
  export LD_PRELOAD="$TERMUX_AI_LD_PRELOAD"
fi
if [ -n "${TERMUX_AI_ORIG_BASH_ENV:-}" ] && [ -f "$TERMUX_AI_ORIG_BASH_ENV" ]; then
  . "$TERMUX_AI_ORIG_BASH_ENV"
fi
EOF
}

# $1 = mode (patched|ldso|legacy), $2 = target path
write_claude_wrapper() {
  local mode="$1" target="$2" exec_line
  case "$mode" in
    patched) exec_line="exec \"$target\" \"\$@\"" ;;
    ldso)    exec_line="exec \"$GLIBC_LD\" \"$target\" \"\$@\"" ;;
    legacy)  exec_line="exec \"$PREFIX/bin/node\" \"$target\" \"\$@\"" ;;
  esac
  rm -f "$PREFIX/bin/claude"
  cat > "$PREFIX/bin/claude" <<EOF
#!$PREFIX/bin/bash
# Generated by termux-ai install.sh (mode: $mode). Re-run install.sh to update.
export DISABLE_AUTOUPDATER=1
export TMPDIR="\${TMPDIR:-$PREFIX/tmp}"
export CLAUDE_CODE_TMPDIR="\$TMPDIR"
case "\${SHELL:-}" in ""|/system/bin/sh|/bin/sh) export SHELL="$PREFIX/bin/bash" ;; esac
EOF
  if [ "$mode" != legacy ]; then
    cat >> "$PREFIX/bin/claude" <<EOF
if [ -n "\${LD_PRELOAD:-}" ]; then export TERMUX_AI_LD_PRELOAD="\$LD_PRELOAD"; fi
unset LD_PRELOAD
if [ -n "\${BASH_ENV:-}" ] && [ "\$BASH_ENV" != "$TERMUX_AI_HOME/bash_env.sh" ]; then
  export TERMUX_AI_ORIG_BASH_ENV="\$BASH_ENV"
fi
export BASH_ENV="$TERMUX_AI_HOME/bash_env.sh"
export BUN_OPTIONS="\${BUN_OPTIONS:+\$BUN_OPTIONS }--preload=$TERMUX_AI_HOME/setdns.js"
export PATH="\$PATH:$GLIBC_PREFIX/bin"
EOF
  fi
  echo "$exec_line" >> "$PREFIX/bin/claude"
  chmod 755 "$PREFIX/bin/claude"
}

smoke_test_claude() {
  local out
  if out="$(timeout 120 "$PREFIX/bin/claude" --version 2>&1)"; then
    ok "claude --version -> $out"
    return 0
  fi
  warn "claude --version failed:"; printf '%s\n' "$out" | tail -n 15 >&2
  return 1
}

install_claude_native() {
  setup_glibc
  write_runtime_helpers

  step "Resolving Claude Code version ($CLAUDE_VERSION)"
  local ver; ver="$(resolve_claude_version)"
  [ -n "$ver" ] || die "could not resolve Claude Code version '$CLAUDE_VERSION' from npm"
  ok "version $ver"

  local dest="$CLAUDE_DIR/$ver"
  if [ -x "$dest/claude" ] && [ -f "$dest/.verified" ]; then
    ok "already downloaded: $dest"
  else
    step "Downloading @anthropic-ai/claude-code-linux-arm64@$ver (~175 MB download, ~330 MB on disk)"
    local meta tarball integrity
    meta="$(npm_meta @anthropic-ai/claude-code-linux-arm64 "$ver")" || die "no linux-arm64 build published for $ver"
    tarball="$(jq -r '.dist.tarball' <<<"$meta")"
    integrity="$(jq -r '.dist.integrity' <<<"$meta")"
    local work; work="$(mktemp -d "${TMPDIR:-$PREFIX/tmp}/termux-ai.XXXXXX")"
    curl -fL --retry 3 -o "$work/pkg.tgz" "$tarball" || { rm -rf "$work"; die "download failed"; }

    # npm integrity is "sha512-<base64>"
    local want="${integrity#sha512-}" have
    have="$(openssl dgst -sha512 -binary "$work/pkg.tgz" | openssl base64 -A)"
    [ "$want" = "$have" ] || { rm -rf "$work"; die "checksum mismatch for $tarball"; }
    ok "sha512 verified against npm registry"

    tar -xzf "$work/pkg.tgz" -C "$work" package/claude
    mkdir -p "$dest"
    mv "$work/package/claude" "$dest/claude.orig"
    chmod 755 "$dest/claude.orig"
    rm -rf "$work"

    step "Patching ELF interpreter -> $GLIBC_LD"
    cp "$dest/claude.orig" "$dest/claude"
    patchelf --set-interpreter "$GLIBC_LD" "$dest/claude"
    ok "patched"
  fi

  step "Testing Claude Code"
  write_claude_wrapper patched "$dest/claude"
  if ! smoke_test_claude; then
    warn "patched binary failed; trying to launch through ld.so directly"
    write_claude_wrapper ldso "$dest/claude.orig"
    if ! smoke_test_claude; then
      rm -f "$PREFIX/bin/claude"
      warn "The native Claude Code binary does not run on this device/glibc-runner build."
      if confirm "Install the legacy pure-JS Claude Code $CLAUDE_LEGACY_VERSION instead?"; then
        install_claude_legacy; return
      fi
      die "Claude Code not installed. Try: ./install.sh --claude-legacy, or see README 'Troubleshooting'."
    fi
  fi
  touch "$dest/.verified"
  ln -sfn "$dest" "$CLAUDE_DIR/current"

  # keep the two newest versions
  ls -1dt "$CLAUDE_DIR"/[0-9]* 2>/dev/null | tail -n +3 | while read -r old; do
    [ "$old" = "$dest" ] || { rm -rf "$old"; ok "removed old $(basename "$old")"; }
  done
}

install_claude_legacy() {
  step "Installing legacy Claude Code $CLAUDE_LEGACY_VERSION (JavaScript on Node)"
  # nodejs and nodejs-lts conflict; keep whichever is already installed.
  command -v node >/dev/null || pkg_install nodejs-lts
  DISABLE_AUTOUPDATER=1 npm install -g --force "@anthropic-ai/claude-code@$CLAUDE_LEGACY_VERSION"
  local cli="$PREFIX/lib/node_modules/@anthropic-ai/claude-code/cli.js"
  [ -f "$cli" ] || die "cli.js not found at $cli"
  write_claude_wrapper legacy "$cli"
  smoke_test_claude || die "legacy Claude Code failed to start"
  warn "Legacy $CLAUDE_LEGACY_VERSION is old: no newer features, models or fixes. Auto-update is disabled on purpose."
}

configure_claude_settings() {
  # Belt and braces: also disable the in-app updater in settings.json, since
  # 'claude update' would replace our patched binary with one that can't run.
  mkdir -p "$HOME/.claude"
  local f="$HOME/.claude/settings.json" tmp
  [ -s "$f" ] || echo '{}' > "$f"
  tmp="$(mktemp)"
  if jq '.env = ((.env // {}) + {"DISABLE_AUTOUPDATER":"1"}) | del(.env.LD_PRELOAD)' "$f" > "$tmp"; then
    mv "$tmp" "$f"; ok "updated $f"
  else
    rm -f "$tmp"; warn "could not parse $f; leaving it alone"
  fi
}

# ------------------------------------------------------------------- Codex --
install_codex() {
  step "Installing Codex CLI (Termux package, built from upstream Rust source)"
  if ! pkg show codex >/dev/null 2>&1; then
    pkg_refresh
  fi
  pkg show codex >/dev/null 2>&1 || die "Termux repo has no 'codex' package; run 'termux-change-repo' to pick a current mirror and retry"
  pkg_install codex ripgrep
  local out
  out="$(timeout 60 codex --version 2>&1)" || { printf '%s\n' "$out" >&2; die "codex failed to start"; }
  ok "codex --version -> $out"
  local up
  up="$(curl -fsSL "$NPM_REGISTRY/-/package/@openai%2fcodex/dist-tags" 2>/dev/null | jq -r '.latest // empty' || true)"
  if [ -n "$up" ]; then ok "upstream latest is $up (Termux usually trails by a few days)"; fi
}

# --------------------------------------------------------------- uninstall --
uninstall() {
  step "Uninstalling termux-ai components"
  if [ -f "$PREFIX/bin/claude" ] && grep -q 'termux-ai' "$PREFIX/bin/claude"; then
    rm -f "$PREFIX/bin/claude"; ok "removed claude wrapper"
  fi
  rm -rf "$TERMUX_AI_HOME"; ok "removed $TERMUX_AI_HOME"
  npm ls -g @anthropic-ai/claude-code >/dev/null 2>&1 && npm uninstall -g @anthropic-ai/claude-code || true
  if confirm "Also uninstall the 'codex' package?"; then pkg uninstall -y codex || true; fi
  ok "done (left ~/.claude, ~/.codex and glibc-runner in place)"
}

# -------------------------------------------------------------------- main --
main() {
  preflight
  if [ "$UNINSTALL" = 1 ]; then uninstall; exit 0; fi
  base_packages

  if [ "$DO_CLAUDE" = 1 ]; then
    if [ "$CLAUDE_MODE" = legacy ]; then install_claude_legacy; else install_claude_native; fi
    configure_claude_settings
  fi
  if [ "$DO_CODEX" = 1 ]; then install_codex; fi

  step "Done"
  [ "$DO_CLAUDE" = 0 ] || echo "  claude   -> run 'claude' and follow the login link (see README for headless login)"
  [ "$DO_CODEX" = 0 ]  || echo "  codex    -> run 'codex login --device-auth', then 'codex'"
  echo "  update   -> re-run ./install.sh"
}

main
