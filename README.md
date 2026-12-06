# ollama.deb

Unofficial Ollama DEB packages for **amd64** and **arm64**, built from the official upstream release binaries. Install the published DEB packages from the GitHub Releases page, or build locally with the scripts.

The packages require **glibc 2.28+** and **systemd**, and target Debian/Ubuntu-based distributions (Debian 12+ / Ubuntu 22.04+). They install with `apt` or `dpkg`.

For RPM-based distributions, see [ollama.rpm](https://github.com/Arondight/ollama.rpm).

## Install a released package

Download the packages and the matching `SHA256SUMS-<arch>.txt` from the latest GitHub Release, verify the checksums, then install the base package:

```sh
sha256sum -c SHA256SUMS-<arch>.txt
sudo apt install ./ollama_<version>-1_<arch>.deb
```

`<arch>` is `amd64` or `arm64`. Optional GPU-backend supplements depend on the base package:

```sh
sudo apt install ./ollama-rocm_<version>-1_amd64.deb
sudo apt install ./ollama-mlx_<version>-1_amd64.deb
sudo apt install ./ollama-jetpack6_<version>-1_arm64.deb
```

### Which package should I install?

- **`ollama`** — required base package: CPU plus the upstream GPU runtime (CUDA 12/13, and Vulkan on amd64). There is no CPU-only build.
- **`ollama-rocm`** — AMD GPUs with the ROCm v7 driver (amd64). Bundles the ROCm runtime, not the driver.
- **`ollama-mlx`** — optional MLX engine for safetensor models (amd64, CUDA 13), detected automatically by `ollama`.
- **`ollama-jetpack6`** — NVIDIA Jetson on JetPack 6 / L4T R36 (arm64).
- **`ollama-jetpack5`** — older Jetson, only when upstream still publishes a JetPack5 asset.

Install the NVIDIA driver separately; the packages bundle the CUDA runtime but not the driver. Vulkan on amd64 also needs the system Vulkan loader and a Vulkan-capable driver.

## Build locally

Requirements: `build-essential`, `dpkg-dev`, `debhelper`, `fakeroot`, `binutils`, `zstd`, `tar`, `curl`, `jq`, `gawk`, `coreutils`, `findutils`, `grep`, `sed`. On Debian/Ubuntu:

```sh
apt-get install build-essential dpkg-dev debhelper fakeroot binutils zstd tar curl jq gawk coreutils findutils grep sed
```

```sh
scripts/build.sh                        # latest version, host architecture, all variants
scripts/build.sh <version>              # a specific version
scripts/build.sh --base-only            # base tarball only (still includes the GPU runtime)
scripts/build.sh --variants rocm,mlx    # selected supplements
scripts/build.sh --arch arm64           # cross-build arm64 (or run on an arm64 host)
scripts/build.sh --no-fetch <version>   # reuse sources already downloaded
scripts/build.sh --help                 # full option reference
```

Packages are written under `~/ollama-deb/DEBS/` (or the directory passed with `--topdir`). Only the sources for the selected architecture and variants are downloaded. `--no-fetch` never touches the network; with no `<version>` it reads the cached version stamp.

The package version is `<upstream>-1` with no distribution suffix, so the same .deb is not tied to the distribution that built it. The glibc floor is derived from the upstream binary's ELF symbols, so cross-builds keep an accurate dependency.

### Source package workflow

```sh
# Build a source package (.dsc) for the selected architecture:
scripts/build.sh --source-only <version>
```

The `.dsc` is written under `~/ollama-deb/DEBS/`.

## Packages

- **`ollama`** ships `/usr/bin/ollama`, the CPU/GPU runtime under `/usr/lib/ollama`, the systemd unit, and the license and documentation files.
- **`ollama-rocm`**, **`ollama-mlx`**, **`ollama-jetpack5`**, and **`ollama-jetpack6`** are optional supplements that add files under `/usr/lib/ollama` and depend on the base package.
- `libnvfatbin` is excluded from every package (not redistributable under the NVIDIA CUDA EULA).
- Upstream binaries are shipped unchanged apart from RUNPATH normalization; the build verifies the upstream `sha256sum.txt` when it is available.

## systemd service

The package installs `/usr/lib/systemd/system/ollama.service`, **not enabled or started by default**:

```sh
sudo systemctl enable --now ollama.service
```

It runs as **root** and keeps its state under `/var/lib/ollama` (`HOME` and `OLLAMA_MODELS` point there). On upgrade a running service is restarted onto the new binary; your enablement choice and drop-ins under `/etc/systemd/system/ollama.service.d/` are preserved. On removal the service is stopped and disabled, while `/var/lib/ollama` and the drop-ins are kept.

## Testing

The offline test suite builds fake-source packages and checks the packaging invariants. Run it on a host with the build tools above:

```sh
bash tests/run.sh
```

## Licensing

This is an **unofficial** community package, not affiliated with or endorsed by Ollama, Inc., NVIDIA Corporation, or Advanced Micro Devices, Inc.

Ollama itself is MIT-licensed. The packages also bundle proprietary NVIDIA CUDA/cuDNN libraries and third-party ROCm/MLX/Go components under their own licenses. See `licenses/NOTICE` and the other files under `licenses/`; after installation, license texts are under `/usr/share/doc/ollama*/`.

If any license identification or notice is incomplete or inconsistent, the applicable upstream terms control; please report the discrepancy so the package metadata can be corrected. This is not legal advice.

The packages are not GPG-signed; the attached `SHA256SUMS-*.txt` files provide integrity checking only.
