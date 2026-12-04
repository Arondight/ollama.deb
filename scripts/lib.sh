# shellcheck shell=bash
# SRCDIR / VARIANT_FILTER are documented context globals set by the sourcing
# script (not misspellings of local srcdir/variants).
# shellcheck disable=SC2153
# lib.sh — shared library for the ollama.deb scripts.
#
# This file is meant to be SOURCED, not executed. Each script sets SCRIPT_DIR
# and then sources this file. Pure helpers take arguments; a few helpers read
# documented context globals that the sourcing script must set first:
#
#   SRCDIR          directory holding the source tarballs / aux files
#   VARIANT_FILTER  "" or "all" (every supplement), "none" (base only), or a
#                   comma-separated list of supplement names (e.g. "rocm,mlx")
#
# Conventions: log messages go to stderr so stdout stays clean for data.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "lib.sh: must be sourced, not executed" >&2
  exit 1
fi

# --- constants -------------------------------------------------------------
UPSTREAM_REPO="ollama/ollama"
BOT_NAME="github-actions[bot]"
BOT_EMAIL="41898282+github-actions[bot]@users.noreply.github.com"

# --- logging ---------------------------------------------------------------
info() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

# --- dependencies ----------------------------------------------------------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# --- paths -----------------------------------------------------------------
# Repo root, derived from the sourcing script's SCRIPT_DIR.
repo_root() { (cd "$SCRIPT_DIR/.." && pwd); }

# --- architecture ----------------------------------------------------------
# Debian uses the same architecture names as the upstream tarballs.
host_srcarch() {
  case "$(uname -m)" in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    *) return 1 ;;
  esac
}

is_archmode() {
  case "$1" in amd64 | arm64 | all) return 0 ;; *) return 1 ;; esac
}

# --- variant filter --------------------------------------------------------
variant_allowed() { # variant-name
  case "${VARIANT_FILTER:-}" in
    "" | all) return 0 ;;
    none) return 1 ;;
    *)
      case ",${VARIANT_FILTER}," in
        *",$1,"*) return 0 ;;
        *) return 1 ;;
      esac
      ;;
  esac
}

# --- version helpers -------------------------------------------------------
valid_version() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }

# Supplement names originate in upstream asset filenames and are embedded in
# generated packaging metadata; keep them to a safe, boring character set.
valid_variant() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; }

# --- Debian changelog ------------------------------------------------------
# The repository changelog is newest-first debian/changelog entries; it is
# copied verbatim into the generated source package. A build for a version that
# is not recorded yet prepends the current entry; the release prepare job
# commits it before building.
changelog_header() { # version
  printf 'ollama (%s-1) unstable; urgency=medium\n' "$1"
}

changelog_entry() { # version
  changelog_header "$1"
  printf '\n  * Build with Ollama v%s.\n\n' "$1"
  printf ' -- %s <%s>  %s\n' "$BOT_NAME" "$BOT_EMAIL" \
    "$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
}

changelog_has_version() { # file version
  [ -f "$1" ] && grep -qF -- "ollama ($2-1)" "$1"
}

# --- GitHub API ------------------------------------------------------------
# Use an authenticated request when a token is available (CI), which avoids the
# unauthenticated 60-requests/hour limit on shared runner IPs. Always bound the
# request so a stalled API call cannot hang a whole job.
github_curl() {
  local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  local auth=()
  if [ -n "$token" ]; then
    auth=(-H "Authorization: Bearer $token")
  fi
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
    -H 'Accept: application/vnd.github+json' "${auth[@]}" "$@"
}

# --- upstream release discovery -------------------------------------------
latest_version() {
  local v
  v="$(github_curl "https://api.github.com/repos/$UPSTREAM_REPO/releases/latest" |
    jq -r '.tag_name' | sed 's/^v//')"
  valid_version "$v" || die "could not determine a valid latest version (got: '${v:-empty}')"
  printf '%s\n' "$v"
}

list_linux_assets() { # version -> ollama-linux-* asset names, one per line
  local version="${1#v}"
  github_curl \
    "https://api.github.com/repos/$UPSTREAM_REPO/releases/tags/v$version" |
    jq -r '.assets[].name' | grep '^ollama-linux-' | sort
}

# Parse an asset name into ASSET_ARCH and ASSET_VARIANT ("" for the base).
parse_asset() { # asset-name
  local core="${1#ollama-linux-}"
  core="${core%.tar.zst}"
  core="${core%.tgz}"
  ASSET_ARCH="${core%%-*}"
  ASSET_VARIANT="${core#"$ASSET_ARCH"}"
  ASSET_VARIANT="${ASSET_VARIANT#-}"
}

# --- source tarball helpers (read SRCDIR) ---------------------------------
base_name() { # arch -> present base tarball filename
  local b="ollama-linux-$1.tar.zst"
  if [ ! -f "$SRCDIR/$b" ]; then b="ollama-linux-$1.tgz"; fi
  printf '%s\n' "$b"
}

list_supps() { # arch -> filtered supplement basenames, one per line
  local f bn v
  for f in "$SRCDIR"/ollama-linux-"$1"-*.tar.zst "$SRCDIR"/ollama-linux-"$1"-*.tgz; do
    [ -f "$f" ] || continue
    bn="$(basename "$f")"
    v="${bn#ollama-linux-"$1"-}"
    v="${v%.tar.zst}"
    v="${v%.tgz}"
    if variant_allowed "$v"; then printf '%s\n' "$bn"; fi
  done
  return 0
}

list_tar() { # tarball -> member paths
  case "$1" in
    *.tgz | *.tar.gz) tar -tzf "$1" ;;
    *) tar --zstd -tf "$1" ;;
  esac
}

# --- downloading -----------------------------------------------------------
# Tarball filenames carry no version, so a stamp records which version the cached
# upstream files belong to. On a version change (or a first run with no stamp)
# the stale upstream files are invalidated so a new version never silently reuses
# an old tarball. Version-independent files (EULA/NOTICE/service) are kept.
invalidate_stale_sources() { # srcdir version
  local srcdir="$1" version="$2"
  local stamp="$srcdir/.ollama-source-version"
  if [ ! -f "$stamp" ] || [ "$(cat "$stamp" 2>/dev/null)" != "$version" ]; then
    rm -f "$srcdir"/ollama-linux-*.tar.zst "$srcdir"/ollama-linux-*.tgz \
      "$srcdir"/ollama-linux-*.part "$srcdir/LICENSE" "$srcdir/LICENSE.part" \
      "$srcdir/README.md" "$srcdir/README.md.part" \
      "$srcdir/sha256sum.txt" "$srcdir/sha256sum.txt.part"
    printf '%s\n' "$version" >"$stamp"
  fi
}

# Download to a .part file and atomically rename on success, so an interrupted
# transfer never leaves a non-empty (but corrupt) file that a later run would
# mistake for a valid cache. `-C -` resumes a partial .part; the .part is kept on
# failure so a later run can resume. A complete .part makes a range request fail
# with HTTP 416, so fall back to one fresh download before giving up.
fetch_file() { # url dest  (skip if dest already non-empty)
  if [ -s "$2" ]; then
    info "    (cached) $(basename "$2")"
    return 0
  fi
  info "    download $(basename "$2")"
  local tmp="${2}.part"
  local opts=(-fsSL --retry 5 --retry-delay 2 --connect-timeout 30
    --speed-limit 1024 --speed-time 60)
  local resume=()
  [ -s "$tmp" ] && resume=(-C -)
  if curl "${opts[@]}" "${resume[@]}" -o "$tmp" "$1"; then
    mv -f "$tmp" "$2"
    return 0
  fi
  if [ "${#resume[@]}" -gt 0 ]; then
    warn "resume failed for $(basename "$2"); retrying from scratch"
    rm -f "$tmp"
    if curl "${opts[@]}" -o "$tmp" "$1"; then
      mv -f "$tmp" "$2"
      return 0
    fi
  fi
  return 1
}

# Verify a downloaded release asset against the upstream sha256sum.txt. Returns 0
# when the file matches, when no checksum file is present, or when the asset is
# not listed (verification is best-effort but strict when data is available).
verify_checksum() { # srcdir filename
  local srcdir="$1" fn="$2"
  local sumfile="$srcdir/sha256sum.txt"
  [ -f "$sumfile" ] || return 0
  local expected actual
  expected="$(awk -v f="$fn" '{gsub(/^\.\/|^\*/, "", $2); if ($2 == f) print $1}' "$sumfile")"
  [ -n "$expected" ] || return 0
  actual="$(sha256sum "$srcdir/$fn" | awk '{print $1}')"
  [ "$actual" = "$expected" ]
}

# --- variant license manifest ---------------------------------------------
variant_manifest() { # variant -> License<TAB>license files
  local variant="$1" pattern license files
  [ -n "${MANIFEST:-}" ] || die "variant manifest path is not set"
  while IFS=$'\t' read -r pattern license files; do
    case "$pattern" in "" | "#"*) continue ;; esac
    # Intentional glob from the manifest.
    # shellcheck disable=SC2254
    case "$variant" in
      $pattern)
        [ -n "$license" ] || die "empty License for variant pattern '$pattern'"
        [ -n "$files" ] || die "empty license file list for variant pattern '$pattern'"
        printf '%s\t%s\n' "$license" "$files"
        return 0
        ;;
    esac
  done <"$MANIFEST"
  return 1
}

manifest_license_files() {
  local pattern license files f
  while IFS=$'\t' read -r pattern license files; do
    case "$pattern" in "" | "#"*) continue ;; esac
    for f in $files; do printf '%s\n' "$f"; done
  done <"$MANIFEST" | sort -u
}

# Turn a file list (stdin) into the sorted directories containing those files,
# stopping at the package's top-level lib/ollama directory.
parent_dirs() {
  awk -F/ '
    {
      p = $0
      sub(/\/[^\/]+$/, "", p)
      while (p != "lib/ollama" && p != "lib" && p != "") {
        print p
        sub(/\/[^\/]+$/, "", p)
      }
    }
  '
}
