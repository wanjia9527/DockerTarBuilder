[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v2

[中文说明 (README_CN.md)](README_CN.md) | English

A modernized GitHub Actions toolkit to **package offline Docker image archives**, **mirror images to GHCR or custom registries**, **cross-build Dockerfiles**, and **maintain GitHub Release assets** — running on `ubuntu-24.04` with Node 24 actions.

## Key Upgrades in v2

- **Modern & Secure Workflows**: Upgraded from `ubuntu-22.04` / Node 20 actions to `ubuntu-24.04`, `actions/checkout@v7`, `actions/upload-artifact@v7`, `softprops/action-gh-release@v3`, and `docker/*-action@v4`. Explicit least-privilege `permissions:` and strict `env:` input binding (no shell injection).
- **Streaming Multi-Core Compression**: Pipes `docker save` directly into multi-core `pigz` (`.tar.gz`), `zstd` (`.tar.zst`), or uncompressed `.tar` — eliminating the intermediate `.tar` file and cutting peak disk usage and build time dramatically.
- **Runner Disk Cleanup**: Frees ~25–30 GiB of unused preinstalled toolchains on GitHub runners and removes pulled images after archiving.
- **>2 GiB Auto-Split for Releases**: Automatically splits oversized archives at `split_size_mb` (default `1900` MiB) so large images fit GitHub Release's 2 GiB per-asset limit, with ready-to-paste `cat *.part* | docker load` commands.
- **Direct Single-File Artifact Download**: Uses `actions/upload-artifact@v7` with `archive: false` for single-file runs so you download `.tar.gz`/`.tar.zst` directly without a `.zip` wrapper; multi-file zips use `compression-level: 0`.
- **Smart Input & Compose Support**: Accepts English/Chinese commas, spaces, newlines, whitespace trimming, deduplication, and workspace-confined `file:examples/images.txt` or `file:examples/docker-compose.yml` inputs.
- **Merged Shared-Layer Archives**: Optionally save multiple images into one archive so shared base layers are stored only once.
- **Diagnostics & Reports**: Pre-failure manifest platform inspection on pull errors, plus rich `$GITHUB_STEP_SUMMARY` and Release notes with sizes, SHA256 checksums, and tailored load commands.

## Workflows

| Workflow | Purpose |
| --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** (`build-docker-tar.yml`) | Unified workflow replacing the old 6 per-arch YAML files. Supports `linux/amd64`, `linux/arm64`, `linux/arm/v7`, `linux/arm/v6`, `linux/386`, `linux/riscv64`, multi-platform, or custom platforms; `gzip`/`zstd`/`none`; merge mode; auto-split; Release or Artifact output. |
| **🚀 Sync Docker Images to Registry (GHCR / Custom)** (`sync-to-registry.yml`) | Uses `skopeo` to mirror images directly to **GHCR** (zero-config via `GITHUB_TOKEN`) or any private/cloud registry (ACR, Harbor, etc.) with optional `--all` multi-arch manifest copy and lowercase OCI normalization. |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** (`build-dockerfile.yml`) | Cross-builds a Dockerfile from an external Git repository or a path in this repo via QEMU + Buildx v4, then packages it as a Release or Artifact. |
| **🧹 Cleanup Old Release Assets** (`cleanup-releases.yml`) | Cleans old `DockerTarBuilder-*` Release assets older than N days while preserving the newest `keep_latest_n` assets per tag. Defaults to `dry_run: true`. |
| **✅ CI Lint & Test** (`ci.yml`) | Runs `bash -n`, `shellcheck`, `actionlint`, and unit + real Docker end-to-end integration tests on pushes and PRs. |

## Quick Usage

### 1. Package images to Release or Artifact
Open **Actions → 🐳 Build Docker Image Tar (Release / Artifact) → Run workflow**:
- **Single or multiple images**: `alpine:latest, nginx:alpine` (also accepts `，`, spaces, or newlines)
- **From a file in your repo**: `file:examples/images.txt` or `file:examples/docker-compose.yml`
- **Load offline image**:
  ```bash
  # Standard (.tar.gz / .tar / modern Docker .tar.zst)
  docker load -i alpine_latest-amd64.tar.gz

  # Older Docker without native zstd support
  zstd -dc alpine_latest-amd64.tar.zst | docker load

  # Split archive (>1900 MiB)
  cat model_latest-amd64.tar.gz.part* | docker load
  ```

### 2. Optional Repository Secrets

Configure these under **Settings → Secrets and variables → Actions** only if you need private registries or custom mirror targets:

| Secret | Used By | Purpose |
| --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Build & Sync & Dockerfile | Pull private images or avoid Docker Hub anonymous rate limits |
| `DOCKER_REGISTRY` | Build & Sync & Dockerfile | Optional source registry host (defaults to `docker.io`; also supports repo variable) |
| `TARGET_REGISTRY` | Sync (`custom` mode) | Destination registry host (e.g. `registry.cn-hangzhou.aliyuncs.com`) |
| `TARGET_NAMESPACE` | Sync (`custom` mode) | Default destination namespace/org (can be overridden by workflow input) |
| `TARGET_USERNAME` / `TARGET_PASSWORD` | Sync (`custom` mode) | Destination registry login credentials |

## Local Testing

```bash
bash -n scripts/*.sh tests/*.sh
shellcheck -S warning scripts/*.sh tests/*.sh
actionlint
./tests/test_scripts.sh
```

## Credits & License

Originally forked from [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) and completely modernized in v2. Licensed under the [GNU General Public License v3.0](LICENSE).
