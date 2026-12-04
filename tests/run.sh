#!/usr/bin/env bash
# tests/run.sh — offline end-to-end test of the Debian packaging logic using fake
# sources. Verifies: base + supplement packages, file partitioning, nvfatbin
# exclusion, NVIDIA byte-identity, RUNPATH patch, service + license packaging,
# the glibc floor dependency, base-only, the --no-fetch cache stamp, variant
# validation, release notes, and changelog helpers.
# Requires a Debian/Ubuntu host: dpkg-dev, debhelper, build-essential, binutils,
# gcc, zstd, tar (no network).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
repo_root="$(cd "$SCRIPT_DIR/.." && pwd)"
case "$(uname -m)" in
  x86_64) hostarch=amd64 ;;
  aarch64) hostarch=arm64 ;;
  *)
    echo "unsupported host arch: $(uname -m)" >&2
    exit 1
    ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
ok() { echo "  ok: $*"; }

has() { dpkg-deb -c "$1" | grep -q "$2"; } # deb, pattern

echo "== preparing fake sources =="
bash "$SCRIPT_DIR/mkfake.sh" "$WORK/src"
if tar --zstd -tf "$WORK/src/ollama-linux-arm64.tar.zst" | grep -q '/vulkan/'; then
  fail "arm64 fixture must not contain Vulkan (upstream ships it on amd64 only)"
fi

echo "== build base + supplements (host arch) =="
mkdir -p "$WORK/full/SOURCES"
cp "$WORK/src/"* "$WORK/full/SOURCES/"
bash "$repo_root/scripts/build.sh" --no-fetch --topdir "$WORK/full" 0.0.0 >/dev/null 2>&1 ||
  fail "full build failed"
base_deb=$(find "$WORK/full/DEBS" -name "ollama_0.0.0-1_${hostarch}.deb" -print -quit)
[ -n "$base_deb" ] || fail "base deb missing"
ok "base package built"

echo "== package metadata =="
[ "$(dpkg-deb -f "$base_deb" Version)" = "0.0.0-1" ] || fail "version is not 0.0.0-1"
[ "$(dpkg-deb -f "$base_deb" Architecture)" = "$hostarch" ] || fail "wrong architecture"
deps="$(dpkg-deb -f "$base_deb" Depends)"
grep -q 'libc6 (>= ' <<<"$deps" || fail "missing libc6 floor dependency"
grep -q 'libstdc++6' <<<"$deps" || fail "missing libstdc++6 dependency"
grep -q 'libgcc-s1' <<<"$deps" || fail "missing libgcc-s1 dependency"
grep -q 'systemd' <<<"$deps" || fail "missing systemd dependency"
if [ "$hostarch" = amd64 ]; then
  grep -q 'libvulkan1' <<<"$deps" || fail "amd64 must depend on libvulkan1"
  rocm_deb=$(find "$WORK/full/DEBS" -name "ollama-rocm_0.0.0-1_amd64.deb" -print -quit)
  mlx_deb=$(find "$WORK/full/DEBS" -name "ollama-mlx_0.0.0-1_amd64.deb" -print -quit)
  [ -n "$rocm_deb" ] || fail "rocm package missing"
  [ -n "$mlx_deb" ] || fail "mlx package missing"
else
  grep -q 'libvulkan1' <<<"$deps" && fail "arm64 must not depend on libvulkan1"
fi
ok "metadata and dependencies correct"

echo "== supplement partitioning + nvfatbin exclusion =="
if has "$base_deb" 'nvfatbin'; then fail "nvfatbin should be excluded"; fi
ok "nvfatbin excluded"
if [ "$hostarch" = amd64 ]; then
  if has "$base_deb" 'rocm_v7'; then fail "base must not own supplement files"; fi
  has "$rocm_deb" 'rocm_v7_1/libggml-rocm.so' || fail "rocm files missing"
  dpkg-deb -f "$rocm_deb" Depends | grep -q 'ollama (= 0.0.0-1)' || fail "rocm must depend on base"
  overlap=$(comm -12 \
    <(dpkg-deb -c "$base_deb" | awk '{print $6}' | grep -v '/$' | sort) \
    <(dpkg-deb -c "$rocm_deb" | awk '{print $6}' | grep -v '/$' | sort))
  [ -z "$overlap" ] || fail "base/rocm file overlap: $overlap"
  ok "supplement partitioning correct, no file overlap"
fi

echo "== RUNPATH patch + NVIDIA byte-identity + service =="
mkdir -p "$WORK/x"
dpkg-deb -x "$base_deb" "$WORK/x"
if readelf -d "$WORK/x/usr/lib/ollama/cuda_v13/libggml-cuda.so" | grep -E 'RPATH|RUNPATH' | grep -q 'llama-server-cpu'; then
  fail "RUNPATH still contains the upstream build path"
fi
ok "RUNPATH build path removed"
tar_hash=$(tar --zstd -xOf "$WORK/src/ollama-linux-$hostarch.tar.zst" lib/ollama/cuda_v12/libcudart.so.12 |
  sha256sum | cut -d' ' -f1)
rpm_hash=$(sha256sum "$WORK/x/usr/lib/ollama/cuda_v12/libcudart.so.12" | cut -d' ' -f1)
[ "$tar_hash" = "$rpm_hash" ] || fail "post-processing modified an NVIDIA library"
ok "NVIDIA library content preserved"
[ -f "$WORK/x/usr/lib/systemd/system/ollama.service" ] || fail "service not packaged"
grep -qx 'StateDirectory=ollama' "$WORK/x/usr/lib/systemd/system/ollama.service" ||
  fail "unit does not declare StateDirectory=ollama"
ok "service packaged with StateDirectory"
has "$base_deb" 'usr/share/doc/ollama/NOTICE' || fail "NOTICE not packaged"
has "$base_deb" 'usr/share/doc/ollama/LICENSE' || fail "LICENSE not packaged"
has "$base_deb" 'usr/share/doc/ollama/copyright' || fail "copyright not packaged"
ok "license/doc files packaged"

echo "== service is not auto-enabled =="
mkdir -p "$WORK/ctrl"
dpkg-deb -e "$base_deb" "$WORK/ctrl"
if grep -qE 'systemctl start|deb-systemd-helper start' "$WORK/ctrl/postinst"; then
  fail "postinst must not start the service"
fi
# dh_installsystemd --no-enable may still re-enable a service that the admin had
# already enabled (guarded by was-enabled); a fresh install stays disabled.
if grep -q 'deb-systemd-helper enable' "$WORK/ctrl/postinst"; then
  grep -q 'was-enabled' "$WORK/ctrl/postinst" ||
    fail "service enable must be guarded by was-enabled (no unconditional enable)"
fi
ok "service not auto-enabled/started (enable only preserves prior state)"

echo "== base-only build =="
mkdir -p "$WORK/bo/SOURCES"
cp "$WORK/src/"* "$WORK/bo/SOURCES/"
bash "$repo_root/scripts/build.sh" --base-only --no-fetch --topdir "$WORK/bo" 0.0.0 >/dev/null 2>&1 ||
  fail "base-only build failed"
n=$(find "$WORK/bo/DEBS" -name '*.deb' | wc -l)
[ "$n" -eq 1 ] || fail "base-only should produce exactly 1 deb (got $n)"
ok "base-only produces a single package"

echo "== --no-fetch without VERSION uses the cache stamp =="
mkdir -p "$WORK/nf/SOURCES"
cp "$WORK/src/"* "$WORK/nf/SOURCES/"
printf '0.0.0\n' >"$WORK/nf/SOURCES/.ollama-source-version"
bash "$repo_root/scripts/build.sh" --no-fetch --base-only --topdir "$WORK/nf" >/dev/null 2>&1 ||
  fail "--no-fetch without VERSION failed despite a cache stamp"
[ -n "$(find "$WORK/nf/DEBS" -name "ollama_0.0.0-1_${hostarch}.deb" -print -quit)" ] ||
  fail "no deb built from the cached version"
ok "--no-fetch used the cached version"

echo "== invalid --variants filter is rejected =="
mkdir -p "$WORK/badvar/SOURCES"
cp "$WORK/src/"* "$WORK/badvar/SOURCES/"
if bash "$repo_root/scripts/build.sh" --no-fetch --variants nonexistent --topdir "$WORK/badvar" 0.0.0 >"$WORK/badvar.out" 2>"$WORK/badvar.err"; then
  fail "unknown --variants value should be rejected"
fi
grep -q "unknown variant 'nonexistent'" "$WORK/badvar.err" ||
  fail "unknown --variants value was not rejected with a clear message"
ok "invalid --variants rejected with a clear message"

echo "== unknown supplement variant is rejected via manifest =="
mkdir -p "$WORK/unk/SOURCES" "$WORK/unk-src/lib/ollama/xxy"
cp "$WORK/src/"* "$WORK/unk/SOURCES/"
printf 'future backend\n' >"$WORK/unk-src/lib/ollama/xxy/libfuture.so"
tar --zstd -cf "$WORK/unk/SOURCES/ollama-linux-$hostarch-xxy.tar.zst" -C "$WORK/unk-src" lib
if bash "$repo_root/scripts/build.sh" --no-fetch --topdir "$WORK/unk" 0.0.0 >"$WORK/unk.out" 2>"$WORK/unk.err"; then
  fail "unknown variant xxy should be rejected"
fi
grep -q "unknown supplement variant 'xxy'" "$WORK/unk.err" ||
  fail "unknown variant was not rejected with a clear manifest message"
ok "unknown variants fail with a manifest error"

# Source the library to unit-test the helpers offline.
# shellcheck source=../scripts/lib.sh disable=SC1091
source "$repo_root/scripts/lib.sh"

echo "== release notes content =="
notes="$(bash "$repo_root/scripts/release-notes.sh" 0.0.0)"
grep -qF 'ollama_0.0.0-1_amd64.deb' <<<"$notes" ||
  fail "release notes do not name the generic amd64 deb"
if grep -qE 'Enterprise Linux|\.el9|\.el10|validated against' <<<"$notes"; then
  fail "release notes contain stale RPM/per-distro claims"
fi
ok "release notes use generic deb names"

echo "== persistent changelog =="
cl="$WORK/changelog-test"
bash "$repo_root/scripts/record-changelog.sh" 9.9.9 "$cl" >/dev/null 2>&1 ||
  fail "record-changelog failed"
grep -qF -- 'ollama (9.9.9-1)' "$cl" || fail "changelog entry missing version"
grep -qF -- 'github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>' "$cl" || fail "changelog bot identity is wrong"
before="$(sha256sum "$cl")"
bash "$repo_root/scripts/record-changelog.sh" 9.9.9 "$cl" >/dev/null 2>&1 ||
  fail "record-changelog retry failed"
[ "$before" = "$(sha256sum "$cl")" ] || fail "changelog rewrite is not idempotent"
bash "$repo_root/scripts/record-changelog.sh" 9.9.10 "$cl" >/dev/null 2>&1 ||
  fail "record-changelog prepend failed"
[ "$(head -1 "$cl")" = "$(grep -F -- 'ollama (9.9.10-1)' "$cl")" ] ||
  fail "newest changelog entry is not first"
ok "changelog keeps history, prepends newest, and is idempotent"

echo
echo "ALL TESTS PASSED"
