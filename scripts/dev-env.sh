#!/usr/bin/env bash
# Resolves Node.js and pnpm via fnm (or existing PATH) and executes the given command.
# Usage:
#   scripts/dev-env.sh pnpm install
#   scripts/dev-env.sh node -v
set -euo pipefail

resolve_fnm() {
  if command -v fnm >/dev/null 2>&1; then
    command -v fnm
    return 0
  fi
  for candidate in \
    "${FNM_DIR:-}/fnm" \
    "$HOME/.local/share/fnm/fnm" \
    "$HOME/.fnm/fnm" \
    "/opt/homebrew/bin/fnm" \
    "/usr/local/bin/fnm"
  do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

if FNM_BIN="$(resolve_fnm)"; then
  eval "$("$FNM_BIN" env --shell bash)"
fi

if [[ $# -eq 0 ]]; then
  printf 'node: %s (%s)\n' "$(command -v node || echo missing)" "$(node -v 2>/dev/null || echo n/a)"
  printf 'pnpm: %s (%s)\n' "$(command -v pnpm || echo missing)" "$(pnpm -v 2>/dev/null || echo n/a)"
  exit 0
fi

exec "$@"
