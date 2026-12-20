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
DO_PKG_UPGRADE=0
UNINSTALL=0
DOCTOR=0
DO_NPU=0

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
  ./install.sh --upgrade           run 'pkg upgrade' (all Termux packages) first
  ./install.sh -y                  install missing dependencies without asking
  ./install.sh --npu              also set up 'npu': local models on the Hexagon NPU (see README)
  ./install.sh --npu-only         only set up 'npu'
  ./install.sh --doctor            show which claude/codex will run, their versions, and why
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
    --upgrade)        DO_PKG_UPGRADE=1 ;;
    --skip-upgrade)   ;;  # old flag; upgrading is opt-in now
    -y|--yes)         ASSUME_YES=1 ;;
    --uninstall)      UNINSTALL=1 ;;
    --doctor)         DOCTOR=1 ;;
    --npu)            DO_NPU=1 ;;
    --npu-only)       DO_NPU=1; DO_CLAUDE=0; DO_CODEX=0 ;;
    -h|--help)        usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

confirm() {     # default No
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || return 1
  local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]
}
confirm_yes() { # default Yes
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || return 1
  local a; read -r -p "$1 [Y/n] " a; [[ -z "$a" || "$a" =~ ^[Yy] ]]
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
pkg_installed() { dpkg -s "$1" 2>/dev/null | grep -q '^Status: install ok installed'; }

# Work out which Termux packages this run needs, show what's missing, and
# install only after the user says yes (or -y was given).
required_packages() {
  echo curl jq tar gzip coreutils openssl-tool
  if [ "$DO_CLAUDE" = 1 ]; then
    if [ "$CLAUDE_MODE" = legacy ]; then
      command -v node >/dev/null || echo nodejs-lts   # nodejs and nodejs-lts conflict
    else
      echo glibc-repo glibc-runner patchelf
    fi
    echo git ripgrep
  fi
  if [ "$DO_CODEX" = 1 ]; then echo codex git ripgrep; fi
  if [ "$DO_NPU" = 1 ]; then echo android-tools gh; fi
}

ensure_deps() {  # $@ = packages; empty = required_packages
  step "Checking dependencies"
  local pkgs=() missing=() p
  if [ $# -gt 0 ]; then pkgs=("$@"); else read -r -a pkgs <<<"$(required_packages | tr '\n' ' ')"; fi
  for p in "${pkgs[@]}"; do
    [[ " ${missing[*]} " == *" $p "* ]] && continue
    if pkg_installed "$p"; then ok "$p"; else missing+=("$p"); printf '%s  missing%s %s\n' "$Y" "$N" "$p"; fi
  done

  if [ "$DO_PKG_UPGRADE" = 1 ]; then
    step "Upgrading all Termux packages (--upgrade)"
    DEBIAN_FRONTEND=noninteractive pkg upgrade -y -o Dpkg::Options::=--force-confnew
    DO_PKG_UPGRADE=0
  fi
  [ ${#missing[@]} -gt 0 ] || { ok "all dependencies installed"; return 0; }

  echo
  echo "These Termux packages are needed but not installed:"
  printf '    %s\n' "${missing[@]}"
  confirm_yes "Install them now with 'pkg install'?" \
    || die "missing dependencies. Install them with: pkg install ${missing[*]}  (or re-run with -y)"

  pkg_refresh
  # glibc-runner lives in the glibc repo, which glibc-repo enables.
  if [[ " ${missing[*]} " == *" glibc-repo "* ]]; then
    pkg_install glibc-repo
    pkg_refresh
    missing=("${missing[@]/glibc-repo}")
  fi
  # shellcheck disable=SC2206 # drop the empty slot left above
  missing=(${missing[@]})
  if [[ " ${missing[*]} " == *" codex "* ]] && ! pkg show codex >/dev/null 2>&1; then
    die "Termux repo has no 'codex' package; run 'termux-change-repo' to pick a current mirror and retry"
  fi
  [ ${#missing[@]} -eq 0 ] || pkg_install "${missing[@]}"
  for p in "${pkgs[@]}"; do pkg_installed "$p" || die "failed to install $p"; done
  ok "dependencies installed"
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
  step "Configuring glibc-runner (glibc userland for Termux)"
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
# Hide "switch from npm to the native installer" style notices; they don't apply here.
export DISABLE_INSTALLATION_CHECKS=1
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

NATIVE_LOG="$TERMUX_AI_HOME/claude-native-error.log"
smoke_test_claude() {  # $1 = label for the log
  local out rc=0
  out="$(timeout 120 "$PREFIX/bin/claude" --version 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then
    ok "claude --version -> $out"
    return 0
  fi
  mkdir -p "$TERMUX_AI_HOME"
  { echo "== ${1:-test} (exit $rc) $(date)"; printf '%s\n' "$out"; } >> "$NATIVE_LOG"
  warn "claude --version failed (exit $rc):"; printf '%s\n' "$out" | tail -n 15 >&2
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
  rm -f "$NATIVE_LOG"
  if ! smoke_test_claude patched; then
    warn "patched binary failed; trying to launch through ld.so directly"
    write_claude_wrapper ldso "$dest/claude.orig"
    if ! smoke_test_claude ldso; then
      rm -f "$PREFIX/bin/claude"
      warn "The native Claude Code binary does not run on this device/glibc-runner build."
      warn "Error output saved to $NATIVE_LOG (please share it so the script can be fixed)."
      # Never fall back silently (not even with -y): the legacy build is a big downgrade.
      if [ "$ASSUME_YES" = 0 ] && confirm "Install the OLD pure-JS Claude Code $CLAUDE_LEGACY_VERSION instead (April 2026, older model list)?"; then
        install_claude_legacy; return
      fi
      die "Claude Code not installed. See $NATIVE_LOG; to accept the old version run: ./install.sh --claude-legacy"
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
  command -v node >/dev/null || ensure_deps nodejs-lts
  DISABLE_AUTOUPDATER=1 npm install -g --force "@anthropic-ai/claude-code@$CLAUDE_LEGACY_VERSION"
  local cli="$PREFIX/lib/node_modules/@anthropic-ai/claude-code/cli.js"
  [ -f "$cli" ] || die "cli.js not found at $cli"
  write_claude_wrapper legacy "$cli"
  smoke_test_claude legacy || die "legacy Claude Code failed to start"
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
  step "Checking Codex CLI (Termux package, built from upstream Rust source)"
  local newer
  pkg_refresh >/dev/null 2>&1 || true
  newer="$(apt list --upgradable 2>/dev/null | awk -F'[/ ]' '$1=="codex"{print $3}')" || true
  if [ -n "$newer" ]; then
    if confirm_yes "A newer codex ($newer) is available. Upgrade it?"; then pkg_install codex; fi
  fi
  local out
  out="$(timeout 60 codex --version 2>&1)" || { printf '%s\n' "$out" >&2; die "codex failed to start"; }
  ok "codex --version -> $out"
  local up
  up="$(curl -fsSL "$NPM_REGISTRY/-/package/@openai%2fcodex/dist-tags" 2>/dev/null | jq -r '.latest // empty' || true)"
  if [ -n "$up" ]; then ok "upstream latest is $up (Termux usually trails by a few days)"; fi
}

# ---------------------------------------------------- old-install cleanup --
# Earlier ways of installing Claude Code (npm, the native installer, community
# scripts, hand-made aliases) leave things behind that can shadow our wrapper.
RC_FILES=(.bashrc .bash_profile .profile .zshrc .zprofile .zshenv .config/fish/config.fish)
OLD_NPM=() OLD_BINS=() OLD_DIRS=() RC_HITS=()

find_old_installs() {
  OLD_NPM=() OLD_BINS=() OLD_DIRS=() RC_HITS=()
  local p f
  # npm globals (legacy mode uses the npm package on purpose, so keep it then)
  if [ "$CLAUDE_MODE" != legacy ] && command -v npm >/dev/null; then
    for p in @anthropic-ai/claude-code @anthropic-ai/claude-code-linux-arm64 @anthropic-ai/claude-code-linux-arm64-musl; do
      [ -d "$PREFIX/lib/node_modules/$p" ] && OLD_NPM+=("$p")
    done
  fi
  # other claude executables (anything that isn't our wrapper)
  while IFS= read -r f; do
    [ -n "$f" ] && [ "$f" != "$PREFIX/bin/claude" ] && OLD_BINS+=("$f")
  done < <(which -a claude claude-fast 2>/dev/null | awk '!seen[$0]++')
  for f in "$HOME/.local/bin/claude" "$HOME/.local/bin/claude-fast" "$HOME/bin/claude" "$HOME/.bun/bin/claude"; do
    if [ -e "$f" ] || [ -L "$f" ]; then [[ " ${OLD_BINS[*]} " == *" $f "* ]] || OLD_BINS+=("$f"); fi
  done
  # leftover install dirs (old "local" install, native installer, community scripts)
  for f in "$HOME/.claude/local" "$HOME/.local/share/claude"; do
    [ -d "$f" ] && OLD_DIRS+=("$f")
  done
  # aliases / functions / PATH tweaks for claude in shell rc files
  for f in "${RC_FILES[@]}"; do
    [ -f "$HOME/$f" ] || continue
    while IFS= read -r p; do RC_HITS+=("$f:$p"); done < <(
      grep -nE '^[[:space:]]*(alias[[:space:]]+claude[a-z-]*=|(function[[:space:]]+)?claude[a-z-]*[[:space:]]*\(\)|function[[:space:]]+claude)|\.claude/local|claude-fast|claude-code-linux-arm64|ld-linux-aarch64.*claude' "$HOME/$f" \
        | grep -v 'termux-ai' || true)
  done
}

report_old_installs() {
  local x
  for x in "${OLD_NPM[@]}";  do echo "    npm global package:  $x"; done
  for x in "${OLD_BINS[@]}"; do echo "    other executable:    $x"; done
  for x in "${OLD_DIRS[@]}"; do echo "    old install dir:     $x ($(du -sh "$x" 2>/dev/null | cut -f1))"; done
  local r
  # shellcheck disable=SC2088 # "~/" is only for display
  for x in "${RC_HITS[@]}";  do r="${x#*:}"; echo "    shell config:        ~/${x%%:*} line ${r%%:*}: ${r#*:}"; done
}

cleanup_old_installs() {
  step "Looking for previous Claude Code installs"
  find_old_installs
  local n=$(( ${#OLD_NPM[@]} + ${#OLD_BINS[@]} + ${#OLD_DIRS[@]} + ${#RC_HITS[@]} ))
  if [ "$n" = 0 ]; then ok "nothing to clean up"; return 0; fi

  echo "Found leftovers that can override or conflict with the new install:"
  report_old_installs
  echo
  echo "Cleanup removes the npm packages, MOVES files and dirs to a backup folder,"
  echo "and comments out the shell-config lines (each rc file is backed up first)."
  if ! confirm_yes "Clean these up?"; then
    warn "skipped cleanup; the items above may still override 'claude' (see ./install.sh --doctor)"
    return 0
  fi

  local bk; bk="$TERMUX_AI_HOME/backup/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$bk"
  local x f line
  for x in "${OLD_NPM[@]}"; do npm uninstall -g "$x" >/dev/null 2>&1 && ok "npm uninstalled $x" || warn "could not npm uninstall $x"; done
  for x in "${OLD_BINS[@]}"; do
    [ -e "$x" ] || [ -L "$x" ] || continue
    mkdir -p "$bk/bin$(dirname "$x")"
    mv "$x" "$bk/bin$x" && ok "moved $x -> backup"
  done
  for x in "${OLD_DIRS[@]}"; do
    mkdir -p "$bk/dirs$(dirname "$x")"
    mv "$x" "$bk/dirs$x" && ok "moved $x -> backup"
  done
  local done_files=""
  # shellcheck disable=SC2088 # "~/" is only for display
  for x in "${RC_HITS[@]}"; do
    f="$HOME/${x%%:*}"; line="${x#*:}"; line="${line%%:*}"
    if [[ "$done_files" != *"|$f|"* ]]; then
      mkdir -p "$bk/rc"; cp -p "$f" "$bk/rc/$(basename "$f")"; done_files+="|$f|"
    fi
    local end="$line"
    # a multi-line function: comment out through its closing "}" line
    if sed -n "${line}p" "$f" | grep -qE '\(\)[[:space:]]*\{?[[:space:]]*$|^[[:space:]]*function[[:space:]]+claude[a-z-]*[[:space:]]*\{?[[:space:]]*$'; then
      end="$(awk -v s="$line" 'NR>s && /^[[:space:]]*}[[:space:]]*;?[[:space:]]*$/ {print NR; exit}' "$f")"
      if [ -z "$end" ]; then warn "~/${x%%:*} line $line: couldn't find the end of this function; please remove it by hand"; continue; fi
    fi
    sed -i "${line},${end}{/^# disabled by termux-ai: /!s/^/# disabled by termux-ai: /}" "$f" \
      && ok "commented out ~/${x%%:*} lines $line-$end"
  done
  ok "backup saved in $bk"
  [ -z "$done_files" ] || warn "open a new Termux session (or 'exec \$SHELL') so the shell-config changes take effect"
  hash -r 2>/dev/null || true
}

# ------------------------------------------------------------------ doctor --
claude_mode() {
  local w="$PREFIX/bin/claude"
  if [ -f "$w" ] && grep -q 'termux-ai' "$w"; then sed -n 's/.*(mode: \([a-z]*\)).*/\1/p' "$w" | head -n1
  elif [ -e "$w" ]; then echo "not-termux-ai ($(readlink -f "$w"))"
  else echo "none"; fi
}

check_path_shadowing() {  # warn if another `claude` comes first on PATH
  local first; first="$(command -v claude 2>/dev/null || true)"
  if [ -n "$first" ] && [ "$first" != "$PREFIX/bin/claude" ]; then
    warn "'$first' comes before $PREFIX/bin/claude on your PATH and will run instead."
    warn "Remove it (e.g. 'rm $first') or fix PATH in ~/.bashrc. All copies: $(which -a claude 2>/dev/null | tr '\n' ' ')"
  fi
}

doctor() {
  step "termux-ai doctor"
  echo "  claude wrapper mode: $(claude_mode)"
  echo "  claude on PATH:      $(which -a claude 2>/dev/null | tr '\n' ' ')"
  echo "  claude --version:    $(timeout 60 claude --version 2>&1 | head -n1)"
  echo "  native binary:       $(readlink -f "$CLAUDE_DIR/current" 2>/dev/null || echo none)"
  npm ls -g @anthropic-ai/claude-code 2>/dev/null | grep claude-code | sed 's/^/  npm global:          /' || true
  echo "  codex on PATH:       $(which -a codex 2>/dev/null | tr '\n' ' ')"
  echo "  codex --version:     $(timeout 60 codex --version 2>&1 | head -n1)"
  echo "  glibc loader:        $([ -x "$GLIBC_LD" ] && echo "$GLIBC_LD" || echo missing)"
  if [ -f "$NATIVE_LOG" ]; then echo "  last native failure ($NATIVE_LOG):"; tail -n 20 "$NATIVE_LOG" | sed 's/^/    /'; fi
  echo "  npu:                 $(command -v npu >/dev/null && npu status 2>&1 | tr -s ' ' | paste -sd ';' - || echo "not set up (./install.sh --npu-only)")"
  check_path_shadowing
  find_old_installs
  if [ $(( ${#OLD_NPM[@]} + ${#OLD_BINS[@]} + ${#OLD_DIRS[@]} + ${#RC_HITS[@]} )) -gt 0 ]; then
    echo "  leftovers from earlier installs (run ./install.sh --claude-only to clean up):"
    report_old_installs
  fi
  if [ "$(claude_mode)" = legacy ]; then
    warn "You're on the legacy $CLAUDE_LEGACY_VERSION build. Run './install.sh --claude-only' to try the current native build."
  fi
}

# --------------------------------------------------------------------- NPU --
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

install_npu() {
  step "Setting up npu (local models on the Hexagon NPU)"
  [ -f "$SCRIPT_DIR/bin/npu" ] || die "missing $SCRIPT_DIR/bin/npu"
  chmod 755 "$SCRIPT_DIR/bin/npu"
  if [ -e "$PREFIX/bin/npu" ] && [ ! -L "$PREFIX/bin/npu" ]; then
    die "$PREFIX/bin/npu exists and isn't ours; move it away and re-run"
  fi
  ln -sfn "$SCRIPT_DIR/bin/npu" "$PREFIX/bin/npu"
  ok "linked $PREFIX/bin/npu -> $SCRIPT_DIR/bin/npu (works from any folder)"
  case "$(getprop ro.soc.model 2>/dev/null)" in
    SM8850*|SM8750*|SM8650*|SM8550*) ok "Snapdragon $(getprop ro.soc.model) has a supported Hexagon NPU" ;;
    *) warn "this phone's chip ($(getprop ro.soc.model 2>/dev/null || echo unknown)) may not have an NPU llama.cpp supports" ;;
  esac
}

# --------------------------------------------------------------- uninstall --
uninstall() {
  step "Uninstalling termux-ai components"
  if [ -f "$PREFIX/bin/claude" ] && grep -q 'termux-ai' "$PREFIX/bin/claude"; then
    rm -f "$PREFIX/bin/claude"; ok "removed claude wrapper"
  fi
  if [ -L "$PREFIX/bin/npu" ]; then rm -f "$PREFIX/bin/npu"; ok "removed npu link"; fi
  rm -rf "$TERMUX_AI_HOME"; ok "removed $TERMUX_AI_HOME"
  npm ls -g @anthropic-ai/claude-code >/dev/null 2>&1 && npm uninstall -g @anthropic-ai/claude-code || true
  if confirm "Also uninstall the 'codex' package?"; then pkg uninstall -y codex || true; fi
  ok "done (left ~/.claude, ~/.codex and glibc-runner in place)"
}

# -------------------------------------------------------------------- main --
main() {
  preflight
  if [ "$UNINSTALL" = 1 ]; then uninstall; exit 0; fi
  if [ "$DOCTOR" = 1 ]; then doctor; exit 0; fi
  ensure_deps

  if [ "$DO_CLAUDE" = 1 ]; then
    cleanup_old_installs
    if [ "$CLAUDE_MODE" = legacy ]; then install_claude_legacy; else install_claude_native; fi
    configure_claude_settings
    check_path_shadowing
  fi
  if [ "$DO_CODEX" = 1 ]; then install_codex; fi
  if [ "$DO_NPU" = 1 ]; then install_npu; fi

  step "Done"
  [ "$DO_CLAUDE" = 0 ] || echo "  claude   -> run 'claude' and follow the login link (see README for headless login)"
  [ "$DO_CODEX" = 0 ]  || echo "  codex    -> run 'codex login --device-auth', then 'codex'"
  [ "$DO_NPU" = 0 ]    || echo "  npu      -> turn on Wireless debugging, 'npu pair PORT CODE' once, then 'npu connect PORT', 'npu install-build', 'npu start'"
  echo "  update   -> re-run ./install.sh"
}

main
