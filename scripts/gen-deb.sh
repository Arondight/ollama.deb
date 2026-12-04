#!/usr/bin/env bash
# gen-deb.sh — stage the upstream binaries and render a Debian source package
# (debian/ + stage/) from the tarballs present in SRCDIR. Builds a base package
# plus one binary package per GPU-backend supplement (rocm / mlx / jetpack*).
# File ownership is partitioned by diffing each supplement's file list against
# the base, so it works without hard-coding backend directory names. Variant
# licenses come from variants.conf; unknown variants are rejected.
#
# ARCH selects the architecture's sources: amd64 or arm64.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh disable=SC1091
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
usage: gen-deb.sh VERSION SRCDIR SOURCETREE ARCH [VARIANTS]
  VERSION    upstream Ollama version
  SRCDIR     tarballs + LICENSE/README/EULA/NOTICE + license/service files
  SOURCETREE directory in which to create debian/ and stage/
  ARCH       amd64 | arm64
  VARIANTS   comma-separated supplements, "none", or empty/"all" (default: all)
EOF
}

# Normalize the upstream build-host RUNPATH entries in place, exactly as the RPM
# packaging does: terminate the dynamic-string entry after "$ORIGIN" so only the
# valid sibling-library lookup path remains. NVIDIA's proprietary libraries do
# not contain these strings and stay byte-for-byte unmodified.
normalize_runpath() { # dir
  find "$1" -type f \( -name '*.so*' -o -perm -u+x \) -exec sh -c '
    for file; do
      offsets="$(LC_ALL=C grep -aobF ":/build/llama-server-cpu/bin:" "$file" 2>/dev/null | cut -d: -f1 || true)"
      for offset in $offsets; do
        printf "\000" | dd of="$file" bs=1 seek="$offset" count=1 conv=notrunc status=none
      done
      offsets="$(LC_ALL=C grep -aobF "\$ORIGIN:/opt/rocm-" "$file" 2>/dev/null | cut -d: -f1 || true)"
      for offset in $offsets; do
        printf "\000" | dd of="$file" bs=1 seek="$((offset + 7))" count=1 conv=notrunc status=none
      done
    done
  ' sh {} +
}

generate() { # version srcdir sourcetree arch
  local version="$1" srcdir="$2" tree="$3" arch="$4"
  local b s variant f license_files manifest_line
  MANIFEST="$(repo_root)/variants.conf"
  [ -f "$MANIFEST" ] || die "missing variant manifest: $MANIFEST"
  # Interface global consumed by lib.sh (list_supps).
  # shellcheck disable=SC2034
  SRCDIR="$srcdir"

  local work
  work="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  b="$(base_name "$arch")"
  [ -f "$srcdir/$b" ] || die "missing base tarball for $arch in $srcdir"

  # --- base + supplement file lists (tarball-relative) ---------------------
  list_tar "$srcdir/$b" | grep -E '^(bin/|lib/ollama)' | grep -v '/$' | sort -u >"$work/base.paths"
  local -a supps=()
  : >"$work/supp.list"
  while IFS= read -r s; do
    variant="${s#ollama-linux-"$arch"-}"
    variant="${variant%.tar.zst}"
    variant="${variant%.tgz}"
    valid_variant "$variant" || die "unsafe supplement name: $variant"
    if ! manifest_line="$(variant_manifest "$variant")"; then
      die "unknown supplement variant '$variant': add it to variants.conf"
    fi
    list_tar "$srcdir/$s" | grep '^lib/ollama' | grep -v '/$' | sort -u >"$work/supp.paths"
    comm -23 "$work/supp.paths" "$work/base.paths" |
      grep '^lib/ollama/' | grep -v '/libnvfatbin\.so' >"$work/added-$variant.paths" || true
    if [ ! -s "$work/added-$variant.paths" ]; then
      warn "supplement '$variant' adds no new files; skipping its package"
      continue
    fi
    supps+=("$variant")
    printf '%s\t%s\n' "$s" "$variant" >>"$work/supp.list"
  done < <(list_supps "$arch")

  # --- stage the installed layout -----------------------------------------
  local stage="$tree/stage"
  rm -rf "$stage"
  mkdir -p "$stage/usr/bin" "$stage/usr/lib" "$stage/usr/lib/systemd/system" \
    "$stage/usr/share/doc/ollama"
  tar --zstd -xf "$srcdir/$b" -C "$work" bin lib 2>/dev/null ||
    tar -xzf "$srcdir/$b" -C "$work" bin lib
  cp -a "$work/bin/ollama" "$stage/usr/bin/ollama"
  cp -a "$work/lib/ollama" "$stage/usr/lib/ollama"
  rm -rf "${work:?}/bin" "${work:?}/lib"
  local supp_variant supp_tar
  while IFS=$'\t' read -r supp_tar supp_variant; do
    [ -n "$supp_variant" ] || continue
    mkdir -p "$work/supp"
    tar --zstd -xf "$srcdir/$supp_tar" -C "$work/supp" lib 2>/dev/null ||
      tar -xzf "$srcdir/$supp_tar" -C "$work/supp" lib
    # Copy only this supplement's NEW files; shared paths stay base-owned.
    local p
    while IFS= read -r p; do
      mkdir -p "$stage/usr/$(dirname "$p")"
      cp -a "$work/supp/$p" "$stage/usr/$p"
    done <"$work/added-$supp_variant.paths"
    rm -rf "${work:?}/supp"
  done <"$work/supp.list"
  # Compliance: libnvfatbin is not redistributable under the NVIDIA CUDA EULA.
  find "$stage/usr/lib/ollama" -name 'libnvfatbin.so*' -delete
  normalize_runpath "$stage/usr/lib/ollama"
  install -Dpm0644 "$srcdir/ollama.service" "$stage/usr/lib/systemd/system/ollama.service"
  install -Dpm0644 "$srcdir/README.md" "$stage/usr/share/doc/ollama/README.md"
  install -Dpm0644 "$srcdir/NOTICE" "$stage/usr/share/doc/ollama/NOTICE"

  # Derive the true glibc floor from the CLI's dynamic symbols (works for any
  # architecture, including cross-builds, unlike dpkg-shlibdeps which inflates
  # the floor to the build host's glibc).
  need_cmd objdump
  local glibc_floor
  glibc_floor="$(objdump -T "$stage/usr/bin/ollama" 2>/dev/null |
    grep -oE 'GLIBC_[0-9.]+' | sort -Vu | tail -1 | sed 's/^GLIBC_//')"
  [ -n "$glibc_floor" ] || die "could not determine glibc floor from bin/ollama"

  # --- debian/ -------------------------------------------------------------
  local deb="$tree/debian"
  rm -rf "$deb"
  mkdir -p "$deb/source"
  printf '3.0 (native)\n' >"$deb/source/format"

  # base license files shipped under /usr/share/doc/ollama
  local -a base_lic=(LICENSE NVIDIA-CUDA-EULA.pdf GPL-3.0.txt GCC-RUNTIME-LIBRARY-EXCEPTION.txt)
  for f in "${base_lic[@]}"; do
    install -Dpm0644 "$srcdir/$f" "$stage/usr/share/doc/ollama/$f"
  done

  # control ---------------------------------------------------------------
  # Supported baseline: Debian 12+ / Ubuntu 22.04+, all of which provide
  # libgcc-s1 and (on amd64) libvulkan1.
  local base_dep="libc6 (>= $glibc_floor), libstdc++6, libgcc-s1, systemd"
  if [ "$arch" = amd64 ]; then base_dep+=", libvulkan1"; fi
  {
    echo "Source: ollama"
    echo "Section: misc"
    echo "Priority: optional"
    echo "Maintainer: 秦凡东 <shell_way@foxmail.com>"
    echo "Build-Depends: debhelper-compat (= 13), binutils, fakeroot, zstd, tar"
    echo "Standards-Version: 4.6.2"
    echo "Rules-Requires-Root: no"
    echo "Homepage: https://github.com/ollama/ollama"
    echo
    echo "Package: ollama"
    echo "Architecture: $arch"
    echo "Depends: \${misc:Depends}, $base_dep"
    echo "Description: Local LLM runner and API server"
    echo " Ollama runs large language models locally and exposes a command-line"
    echo " interface and local API server. This unofficial package bundles the"
    echo " upstream GPU runtime (CUDA, and Vulkan on amd64) under its own terms."
    local v
    for v in "${supps[@]}"; do
      echo
      echo "Package: ollama-$v"
      echo "Architecture: $arch"
      echo "Depends: ollama (= \${binary:Version}), \${misc:Depends}"
      echo "Description: $v GPU backend supplement for Ollama"
      echo " Adds the $v runtime libraries under /usr/lib/ollama. Requires the"
      echo " base ollama package."
    done
  } >"$deb/control"

  # install lists ---------------------------------------------------------
  {
    echo "usr/bin/ollama"
    grep '^lib/ollama/' "$work/base.paths" | grep -v '/libnvfatbin\.so' |
      sed 's|^lib/ollama/|usr/lib/ollama/|'
    echo "usr/lib/systemd/system/ollama.service"
    echo "usr/share/doc/ollama"
  } >"$deb/ollama.install"
  for v in "${supps[@]}"; do
    # supplement license files under /usr/share/doc/ollama-<v>
    manifest_line="$(variant_manifest "$v")"
    license_files="${manifest_line#*$'\t'}"
    mkdir -p "$stage/usr/share/doc/ollama-$v"
    for f in $license_files; do
      install -Dpm0644 "$srcdir/$f" "$stage/usr/share/doc/ollama-$v/$f"
    done
    {
      sed 's|^lib/ollama/|usr/lib/ollama/|' "$work/added-$v.paths"
      echo "usr/share/doc/ollama-$v"
    } >"$deb/ollama-$v.install"
    cat >"$deb/ollama-$v.lintian-overrides" <<OVR
# Vendor GPU code objects (GPU kernels/fatbins) are not CPU ELF binaries.
ollama-$v: binary-from-other-architecture *
ollama-$v: shared-library-lacks-prerequisites *
# Upstream binaries are shipped unstripped and byte-for-byte unchanged.
ollama-$v: unstripped-binary-or-object *
ollama-$v: hardening-no-pie *
# libc is pulled in transitively via the base ollama package.
ollama-$v: missing-dependency-on-libc *
ollama-$v: initial-upload-closes-no-bugs *
OVR
  done

  # rules -----------------------------------------------------------------
  cat >"$deb/rules" <<'RULES'
#!/usr/bin/make -f
%:
	dh $@

override_dh_auto_build:
	# Prebuilt upstream binaries; nothing to compile.

override_dh_auto_test:
ifeq ($(DEB_BUILD_ARCH),$(DEB_HOST_ARCH))
	stage/usr/bin/ollama --version >/dev/null
endif

override_dh_auto_install:
	cp -a stage/. debian/tmp/

override_dh_strip:
	# Keep upstream (including NVIDIA proprietary) binaries byte-for-byte
	# unchanged; do not strip or rewrite them.

override_dh_dwz:
	# Prebuilt binaries carry no debug info; do not run dwz on them.

override_dh_makeshlibs:
	# Bundled libraries are private (loaded via RUNPATH); no public shlibs.

override_dh_shlibdeps:
	# Dependencies are declared explicitly in debian/control (the glibc floor
	# is derived from the CLI's ELF symbols); the bundled libraries are private.
	# Skipping dpkg-shlibdeps keeps the floor accurate and cross-buildable.

override_dh_installsystemd:
	dh_installsystemd --no-enable --no-start
RULES
  chmod 0755 "$deb/rules"

  # changelog -------------------------------------------------------------
  local cl_src
  cl_src="$(repo_root)/changelog"
  if changelog_has_version "$cl_src" "$version"; then
    cp "$cl_src" "$deb/changelog"
  else
    {
      changelog_entry "$version"
      echo
      if [ -f "$cl_src" ]; then cat "$cl_src"; fi
    } >"$deb/changelog"
  fi

  # copyright -------------------------------------------------------------
  write_copyright "$deb/copyright" "$arch" "${supps[@]}"

  # lintian overrides for inherent properties of prebuilt upstream binaries
  cat >"$deb/ollama.lintian-overrides" <<'OVR'
# Upstream prebuilt binaries cannot be rebuilt with Debian hardening flags.
ollama: hardening-no-pie *
ollama: no-manual-page
ollama: initial-upload-closes-no-bugs *
OVR

  info "generated Debian source package in $tree (arch=$arch, ${#supps[@]} supplements)"
}

write_copyright() { # dest arch supps...
  local dest="$1" arch="$2"
  shift 2
  cat >"$dest" <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: ollama
Source: https://github.com/ollama/ollama

Files: *
Copyright: 2023-2026 Ollama, Inc. and contributors
License: MIT

Files: usr/bin/ollama
Copyright: 2023-2026 Ollama, Inc. and contributors
License: MIT

Files: usr/lib/ollama/*
Copyright: 2023-2026 Ollama, Inc. and contributors; NVIDIA Corporation;
 Advanced Micro Devices, Inc.; Apple Inc.; and other third-party authors
License: custom
Comment: The bundled GPU runtime is an aggregate that also includes proprietary
 NVIDIA CUDA/cuDNN components and third-party code under Apache-2.0, BSD, ISC,
 GPL-3.0-or-later with GCC-exception-3.1, ROCm/MLX and other terms. The
 authoritative license texts and notices are shipped in usr/share/doc/ollama/
 (NOTICE, NVIDIA-CUDA-EULA.pdf, GPL-3.0.txt, GCC-RUNTIME-LIBRARY-EXCEPTION.txt)
 and in the upstream archives under usr/lib/ollama/*_LICENSE. libnvfatbin is
 excluded as non-redistributable. See NOTICE for the component-level breakdown
 and license precedence; the applicable upstream terms control.

Files: usr/share/doc/ollama/*
Copyright: 2023-2026 Ollama, Inc. and contributors; NVIDIA Corporation;
 Advanced Micro Devices, Inc.; and other third-party authors
License: custom
Comment: These files include the MIT LICENSE, the NVIDIA CUDA EULA, the GPL and
 GCC exception texts, and the NOTICE that describes the bundled third-party
 terms. See the individual files for the authoritative texts.

Files: usr/share/doc/ollama-*/*
Copyright: 2023-2026 Ollama, Inc. and contributors; NVIDIA Corporation;
 Advanced Micro Devices, Inc.; Apple Inc.; and other third-party authors
License: custom
Comment: Supplement packages ship their own MIT LICENSE plus the aggregated
 ROCm/MLX/cuDNN/CUDA license texts. See the individual files for the
 authoritative terms.

License: custom
 The bundled GPU runtime libraries and third-party components are proprietary
 or under their own terms. See usr/share/doc/ollama/NOTICE and the license
 texts shipped in usr/share/doc/ollama/ for the authoritative terms.

License: MIT
 Permission is hereby granted, free of charge, to any person obtaining a
 copy of this software and associated documentation files (the "Software"),
 to deal in the Software without restriction, including without limitation
 the rights to use, copy, modify, merge, publish, distribute, sublicense,
 and/or sell copies of the Software, and to permit persons to whom the
 Software is furnished to do so, subject to the following conditions:
 .
 The above copyright notice and this permission notice shall be included in
 all copies or substantial portions of the Software.
 .
 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 DEALINGS IN THE SOFTWARE.
EOF
}

main() {
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    return 0
  fi
  [ "$#" -ge 4 ] || {
    usage >&2
    return 1
  }
  local version="$1" srcdir="$2" tree="$3" arch="$4"
  export VARIANT_FILTER="${5:-}"
  valid_version "$version" || die "bad version: $version"
  [ -d "$srcdir" ] || die "no such SRCDIR: $srcdir"
  case "$arch" in amd64 | arm64) ;; *) die "bad ARCH: $arch (amd64|arm64)" ;; esac
  need_cmd tar
  need_cmd zstd
  mkdir -p "$tree"
  generate "$version" "$srcdir" "$tree" "$arch"
}

main "$@"
