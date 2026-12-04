#!/usr/bin/env bash
# record-changelog.sh — prepend the current release entry to the repository
# changelog (newest first, debian/changelog format). Idempotent: running it again
# for the same version leaves the file unchanged. The release prepare job commits
# the result with the GitHub Actions bot before building, so the tag and package
# changelog stay aligned.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
usage: record-changelog.sh VERSION [FILE]
  VERSION  upstream Ollama version
  FILE     changelog path (default: <repo>/changelog)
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
  local version="${1#v}"
  local file="${2:-$(repo_root)/changelog}"
  valid_version "$version" || die "bad version: $version"

  if changelog_has_version "$file" "$version"; then
    info "changelog already contains Ollama v$version"
    return 0
  fi

  local tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" EXIT
  {
    changelog_entry "$version"
    echo
    if [ -f "$file" ]; then cat "$file"; fi
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$file"
  trap - EXIT
  info "recorded Ollama v$version in $file"
}

main "$@"
