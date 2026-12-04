#!/usr/bin/env bash
# fetch-sources.sh — download only the sources needed for the requested
# architecture/variants, plus the upstream LICENSE/README and the repository's
# NOTICE, variant-manifest license files, and service unit. Existing non-empty
# files are kept (cache), so re-runs and offline builds are cheap.
# Works standalone on any machine with curl + jq + zstd.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
usage: fetch-sources.sh VERSION [SOURCEDIR] [ARCHMODE] [VARIANTS]
  VERSION    upstream Ollama version
  SOURCEDIR  destination directory (default: ~/ollama-deb/SOURCES)
  ARCHMODE   amd64 | arm64 | all   (default: all)
  VARIANTS   comma-separated supplements, "none", or empty/"all" (default: all)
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
  local srcdir="${2:-$HOME/ollama-deb/SOURCES}"
  local archmode="${3:-all}"
  # Interface globals consumed by lib.sh (variant_allowed).
  export VARIANT_FILTER="${4:-}"

  valid_version "$version" || die "bad version: $version"
  need_cmd curl
  need_cmd jq
  is_archmode "$archmode" || die "bad ARCHMODE: $archmode"
  mkdir -p "$srcdir"

  # Version-aware cache: invalidate stale upstream files on a version change so
  # a new version never silently reuses an old tarball. Use build.sh --no-fetch
  # to deliberately reuse sources you know are correct.
  invalidate_stale_sources "$srcdir" "$version"

  local tag="v$version"
  local base_url="https://github.com/$UPSTREAM_REPO/releases/download/$tag"
  local raw_url="https://raw.githubusercontent.com/$UPSTREAM_REPO/$tag"

  info "Discovering official Linux assets for $tag"
  local assets
  assets="$(list_linux_assets "$version")" ||
    die "failed to list Linux assets for $tag (network error, API rate limit, or unknown version)"
  [ -n "$assets" ] || die "no ollama-linux-* assets found for $tag"

  local selected="" name asset_variants=","
  while IFS= read -r name; do
    parse_asset "$name"
    case "$archmode" in
      amd64) [ "$ASSET_ARCH" = amd64 ] || continue ;;
      arm64) [ "$ASSET_ARCH" = arm64 ] || continue ;;
    esac
    if [ -n "$ASSET_VARIANT" ]; then
      asset_variants+="$ASSET_VARIANT,"
    fi
    if [ -n "$ASSET_VARIANT" ] && ! variant_allowed "$ASSET_VARIANT"; then
      continue
    fi
    selected+="$name"$'\n'
  done <<<"$assets"
  [ -n "$selected" ] || die "nothing selected for archmode=$archmode variants=$VARIANT_FILTER"

  # Validate explicitly requested variants before downloading anything. Without
  # this, a standalone fetch-sources.sh call would silently fetch only the base
  # package for a typo'd variant; build.sh catches it later only when used.
  case "$VARIANT_FILTER" in
    "" | all | none) ;;
    *)
      local -a requested
      local v available
      IFS=',' read -ra requested <<<"$VARIANT_FILTER"
      available="${asset_variants#,}"
      available="${available%,}"
      available="${available//,/ }"
      for v in "${requested[@]}"; do
        [ -n "$v" ] || continue
        valid_variant "$v" || die "invalid variant '$v'"
        case "$asset_variants" in
          *",$v,"*) ;;
          *) die "variant '$v' is not available for archmode=$archmode (available: ${available:-none})" ;;
        esac
      done
      ;;
  esac

  info "Fetching checksums"
  if ! fetch_file "$base_url/sha256sum.txt" "$srcdir/sha256sum.txt"; then
    warn "sha256sum.txt unavailable; skipping checksum verification"
    rm -f "$srcdir/sha256sum.txt" "$srcdir/sha256sum.txt.part"
  fi

  info "Fetching tarballs into $srcdir"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    fetch_file "$base_url/$name" "$srcdir/$name"
    if ! verify_checksum "$srcdir" "$name"; then
      warn "checksum mismatch for $name; removing and re-downloading"
      rm -f "$srcdir/$name" "$srcdir/$name.part"
      fetch_file "$base_url/$name" "$srcdir/$name"
      verify_checksum "$srcdir" "$name" || die "checksum verification failed for $name"
    fi
  done <<<"$selected"

  info "Fetching license / docs"
  fetch_file "$raw_url/LICENSE" "$srcdir/LICENSE"
  fetch_file "$raw_url/README.md" "$srcdir/README.md"
  # Vendored locally for reproducibility (no dependency on NVIDIA's site or
  # on a stable GCC documentation URL at build time).
  cp -f "$(repo_root)/licenses/NOTICE" "$srcdir/NOTICE"
  local manifest pattern _license files f
  manifest="$(repo_root)/variants.conf"
  [ -f "$manifest" ] || die "missing variant manifest: $manifest"
  while IFS=$'\t' read -r pattern _license files; do
    case "$pattern" in "" | "#"*) continue ;; esac
    for f in $files; do
      # The Ollama LICENSE is fetched from the upstream release tag.
      if [ "$f" = "LICENSE" ]; then continue; fi
      [ -f "$(repo_root)/licenses/$f" ] ||
        die "missing vendored license file for variant '$pattern': licenses/$f"
      cp -f "$(repo_root)/licenses/$f" "$srcdir/$f"
    done
  done <"$manifest"
  cp -f "$(repo_root)/ollama.service" "$srcdir/ollama.service"

  info "Sources ready in $srcdir"
}

main "$@"
