#!/usr/bin/env bash
# build.sh — single entry point for building Ollama .deb packages locally (any
# Debian/Ubuntu host with dpkg-dev + debhelper) or from CI. It discovers/fetches
# only the sources needed for the chosen architecture and variants, stages the
# upstream binaries, renders a Debian source package, and runs dpkg-buildpackage.
#
# The package version is "<upstream>-1" with no distro suffix, so the resulting
# .deb is not tied to the distribution that built it.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
build.sh — build Ollama .deb packages (base + optional GPU-backend supplements).

USAGE
  build.sh [OPTIONS] [VERSION]

  VERSION is the upstream Ollama version, with or without a leading "v".
  If omitted, the latest upstream release is used.

OPTIONS
  -a, --arch ARCH      Architecture to build: amd64, arm64, or auto (default,
                       detected from the host: x86_64 -> amd64, aarch64 -> arm64).
  -V, --variants LIST  Which GPU supplements to include: a comma-separated list
                       (e.g. rocm,mlx), "none" for base only, or "all" (default).
      --base-only      Shorthand for --variants none (base tarball only; it still
                       includes the upstream GPU runtime).
  -t, --topdir DIR     Working directory (default: ~/ollama-deb).
      --deb-only       Only build binary .deb packages (default).
      --source-only    Only build the source package (.dsc).
      --no-fetch       Do not download anything; use sources already present.
  -h, --help           Show this help.

REQUIREMENTS
  build-essential, dpkg-dev, debhelper, binutils, zstd, tar, curl, jq, gawk,
  coreutils, findutils, grep, sed
  (Debian/Ubuntu: apt-get install build-essential dpkg-dev debhelper binutils
   zstd tar curl jq gawk coreutils findutils grep sed)

EXAMPLES
  build.sh                                   # latest version, host arch, all variants
  build.sh <version>                         # a specific version
  build.sh --base-only <version>             # base tarball only
  build.sh --variants rocm <version>         # base + ROCm supplement
  build.sh --no-fetch <version>              # reuse sources already downloaded

NOTES
  * --base-only selects the upstream base tarball only, which still contains the
    CPU and GPU runtime (CUDA; Vulkan on amd64); there is no CPU-only tarball.
  * Only the tarballs for the selected arch/variants are downloaded.
  * Supplement packages (ollama-rocm, ollama-mlx, ollama-jetpack6, ...) add
    optional vendor backends and Depend on the base ollama package.
  * The package is unofficial and bundles proprietary GPU runtime libraries;
    see the NOTICE and NVIDIA EULA shipped with it.
EOF
}

# Fail fast when an explicitly requested supplement does not exist for the
# selected architecture, instead of silently building base only.
validate_requested_variants() { # srcdir arch variants
  local srcdir="$1" arch="$2" variants="$3"
  case "$variants" in "" | all | none) return 0 ;; esac
  local bn v avail="," available=""
  while IFS= read -r bn; do
    v="${bn#ollama-linux-"$arch"-}"
    v="${v%.tar.zst}"
    v="${v%.tgz}"
    case "$avail" in
      *",$v,"*) ;;
      *)
        avail+="$v,"
        available+=" $v"
        ;;
    esac
  done < <(SRCDIR="$srcdir" VARIANT_FILTER=all list_supps "$arch")
  local -a req
  IFS=',' read -ra req <<<"$variants"
  for v in "${req[@]}"; do
    [ -n "$v" ] || continue
    case "$avail" in
      *",$v,"*) ;;
      *) die "unknown variant '$v' for arch=$arch (available:${available:- none})" ;;
    esac
  done
}

main() {
  local arch=auto variants=all topdir="$HOME/ollama-deb" mode=deb
  local no_fetch=0 version=""

  local a args=()
  for a in "$@"; do
    case "$a" in
      --*=*) args+=("${a%%=*}" "${a#*=}") ;;
      *) args+=("$a") ;;
    esac
  done
  set -- "${args[@]}"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -a | --arch)
        arch="${2:?missing value for $1}"
        shift 2
        ;;
      -V | --variants)
        variants="${2:?missing value for $1}"
        shift 2
        ;;
      --base-only)
        variants=none
        shift
        ;;
      -t | --topdir)
        topdir="${2:?missing value for $1}"
        shift 2
        ;;
      --deb-only)
        mode=deb
        shift
        ;;
      --source-only)
        mode=source
        shift
        ;;
      --no-fetch)
        no_fetch=1
        shift
        ;;
      -h | --help)
        usage
        return 0
        ;;
      -*) die "unknown option: $1 (see --help)" ;;
      *)
        version="$1"
        shift
        ;;
    esac
  done

  need_cmd dpkg-buildpackage

  if [ -z "$version" ] && [ "$no_fetch" = 1 ]; then
    local stamp="$topdir/SOURCES/.ollama-source-version"
    if [ -f "$stamp" ]; then
      version="$(cat "$stamp")"
      info "--no-fetch: using cached source version $version"
    else
      die "--no-fetch requires VERSION (no cache stamp in $topdir/SOURCES)"
    fi
  fi
  if [ -z "$version" ]; then
    need_cmd curl
    need_cmd jq
    version="$(latest_version)"
  fi
  version="${version#v}"
  valid_version "$version" || die "bad version: '$version' (expected digits and dots)"

  if [ "$arch" = auto ]; then
    arch="$(host_srcarch)" || die "unsupported host arch $(uname -m); specify --arch"
  fi
  case "$arch" in amd64 | arm64) ;; *) die "bad --arch: $arch (amd64|arm64|auto)" ;; esac

  local srcdir="$topdir/SOURCES" tree="$topdir/BUILD/ollama-$version"
  mkdir -p "$srcdir" "$topdir/BUILD" "$topdir/DEBS"

  info "version=$version arch=$arch variants=$variants mode=$mode topdir=$topdir"

  if [ "$no_fetch" = 0 ]; then
    "$SCRIPT_DIR/fetch-sources.sh" "$version" "$srcdir" "$arch" "$variants"
  else
    info "--no-fetch: using existing sources in $srcdir"
  fi

  validate_requested_variants "$srcdir" "$arch" "$variants"

  rm -rf "$tree"
  "$SCRIPT_DIR/gen-deb.sh" "$version" "$srcdir" "$tree" "$arch" "$variants"

  info "Running dpkg-buildpackage"
  local dpkg_args=(-us -uc -a "$arch")
  # Native builds verify Build-Depends. Cross-builds cannot install the target
  # architecture's binutils as a native Build-Depends on the host; the build
  # tooling is installed by the caller, so skip the dependency check there.
  if [ "$(dpkg --print-architecture)" != "$arch" ]; then
    info "cross-build: skipping dpkg-buildpackage dependency checks (-d)"
    dpkg_args+=(-d)
  fi
  if [ "$mode" = source ]; then
    dpkg_args+=(-S)
  else
    dpkg_args+=(-b)
  fi
  (cd "$tree" && dpkg-buildpackage "${dpkg_args[@]}")

  info "Collecting packages into $topdir/DEBS"
  find "$topdir/BUILD" -maxdepth 1 \( -name '*.deb' -o -name '*.dsc' -o -name '*.changes' -o -name '*.buildinfo' \) \
    -exec cp -v {} "$topdir/DEBS/" \;
  info "Done"
  find "$topdir/DEBS" -name '*.deb' -print
}

main "$@"
