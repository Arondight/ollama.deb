#!/usr/bin/env bash
# list-assets.sh — print the official ollama-linux-* release asset names for a
# version, one per line. The set varies between releases (e.g. jetpack5 was
# dropped after a while), so callers discover it rather than hard-coding it.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
usage: list-assets.sh VERSION
Print the official ollama-linux-* asset names for VERSION.
EOF
}

main() {
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    return 0
  fi
  [ "$#" -ge 1 ] || {
    usage >&2
    return 1
  }
  need_cmd curl
  need_cmd jq
  local version="${1#v}"
  valid_version "$version" || die "bad version: $version"
  list_linux_assets "$version"
}

main "$@"
