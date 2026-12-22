#!/bin/bash
set -u -o pipefail
export TAR_OPTIONS=--no-same-owner
T3_LOG="$HOME/.t3vm/install-t3.log"
mkdir -p "$HOME/.t3vm"

say() { printf '[vm] %s\n' "$*"; }

install_t3() {
  local want="${T3_VERSION:-latest}" script
  script="$(mktemp)" || return 1
  curl -fsSL --retry 3 --max-time 60 -o "$script" https://t3.codes/install.sh 2>"$T3_LOG" || return 1
  case "$want" in
    latest|stable) sh "$script" ;;
    nightly) T3CODE_CHANNEL=nightly sh "$script" ;;
    *) T3CODE_VERSION="$want" sh "$script" ;;
  esac 2>&1 | tee "$T3_LOG" | { grep -E 'Installing|Installed' || true; }
}

show_t3_error() {
  say "The T3 Code installer failed. Its last output:"
  grep -v '^[[:space:]]*$' "$T3_LOG" | tail -n 8
}

prune_t3() {
  local versions="$HOME/.t3/runtime/versions" current dir
  current="$(t3 --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -n 1)"
  [ -n "$current" ] && [ -d "$versions/$current" ] || return 0
  for dir in "$versions"/*/; do
    dir="${dir%/}"
    [ "${dir##*/}" = "$current" ] || rm -rf -- "${dir:?}"
  done
}

npm_install() { npm install -g --no-fund --no-audit "$@"; }
script_install() { curl -fsSL --retry 3 "$1" | bash -s -- "${@:2}"; }

install_agent() {
  local command="$1"
  case "$1" in antigravity) command=agy ;; kiro) command=kiro-cli ;; esac
  command -v "$command" >/dev/null 2>&1 && return 0
  say "Installing $1..."
  case "$1" in
    claude) script_install https://claude.ai/install.sh ;;
    codex) npm_install @openai/codex ;;
    opencode) npm_install @opencode/cli ;;
    antigravity) script_install https://antigravity.google/cli/install.sh ;;
    kiro) script_install https://cli.kiro.dev/install --force --no-modify-path ;;
    pi) npm_install --ignore-scripts @earendil-works/pi-coding-agent ;;
    muse) script_install https://dev.meta.ai/install.sh ;;
    fx) script_install https://fx.sh/setup.sh ;;
  esac </dev/null >/tmp/agent-install.log 2>&1
  command -v "$command" >/dev/null 2>&1 && return 0
  say "Could not install $1. You can still install it from T3 Code. Last output:"
  tail -n 5 /tmp/agent-install.log
}

say "Checking T3 Code (${T3_VERSION:-latest})..."
if install_t3; then
  prune_t3
elif show_t3_error; command -v t3 >/dev/null 2>&1; then
  say "T3 Code update failed. Starting the installed version."
else
  say "T3 Code could not be installed. The reason is above. If it is unclear, check the disk limit, internet access and T3_VERSION."
  exit 1
fi

for agent in $AGENTS; do install_agent "$agent"; done

note="${0%/*}/agent-note.md"
for file in .claude/CLAUDE.md .codex/AGENTS.md .config/opencode/AGENTS.md .pi/agent/AGENTS.md .gemini/GEMINI.md .kiro/steering/vm.md; do
  grep -qsxF "$file" "$HOME/.t3vm/noted" && continue
  mkdir -p "$HOME/${file%/*}"
  [ ! -s "$HOME/$file" ] || echo >> "$HOME/$file"
  cat "$note" >> "$HOME/$file" && echo "$file" >> "$HOME/.t3vm/noted"
done
exit 0
