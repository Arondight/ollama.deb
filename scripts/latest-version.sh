#!/usr/bin/env bash
# latest-version.sh — print the latest upstream Ollama version (no leading "v").
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
usage: latest-version.sh
Print the latest upstream Ollama release version.
EOF
}

main() {
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    return 0
  fi
  need_cmd curl
  need_cmd jq
  latest_version
}

main "$@"
