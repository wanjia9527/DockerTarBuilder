[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v2

[中文说明 (README_CN.md)](README_CN.md) | English

A modernized GitHub Actions toolkit to **package offline Docker/OCI image archives**, **inspect manifests & CVEs**, **mirror images on demand or on a smart-digest schedule**, **cross-build Dockerfiles (including inline)**, and **maintain GitHub Release assets** — running on `ubuntu-24.04` with Node 24 actions.

## Key Features

- **Modern & Secure Workflows**: `ubuntu-24.04`, Node 24 actions (`actions/checkout@v7`, `actions/upload-artifact@v7`, `softprops/action-gh-release@v3`, `docker/*-action@v4`), explicit least-privilege `permissions:`, strict `env:` input binding, SSRF-safe HTTPS URL checks, and shell-injection allowlists.
- **Dual Export Engines & OCI Format**: Choose `docker` (default, supports multi-image merge), `skopeo-docker-archive` (bypasses Docker daemon completely for lower disk footprint), or `skopeo-oci-archive` (for Podman / nerdctl / containerd).
- **Streaming Multi-Core Compression**: Pipes directly into multi-core `pigz` (`.tar.gz`), `zstd` (`.tar.zst`), or uncompressed `.tar`, removing intermediate `.tar` files.
- **>2 GiB Auto-Split & Universal `load-images.sh`**: Oversized Release archives split automatically at `split_size_mb` (default `1900` MiB). Release and multi-file Artifact outputs include `SHA256SUMS.txt` and an executable `load-images.sh` that verifies checksums and loads standalone or split archives automatically.
- **Direct Single-File Artifact Download**: Single-file Artifact runs use `actions/upload-artifact@v7` with `archive: false` (no `.zip` wrapper); multi-file zips use `compression-level: 0`.
- **Smart Input, Remote URLs & Retagging**: Accepts English/Chinese commas, spaces, newlines, deduplication, workspace-confined `file:examples/images.txt` / `file:examples/docker-compose.yml`, public `url:https://...` Compose/list URLs, and `src=>dst` retagging (e.g. `nginx:alpine=>my-nginx:v1`).
- **Pre-Flight Inspection & Trivy CVE Scan**: Inspect supported platforms, exact compressed download sizes, >1900 MiB split warnings, available tags, and optional `CRITICAL`/`HIGH` vulnerability summaries before downloading.
- **Scheduled Watchlist Mirroring & Cleanup**: Maintain `watchlist.yml` for daily smart-digest syncing (skips unchanged digests) and weekly Release asset pruning, both safely opt-in via repository variables.

## Workflows (7)

| Workflow | Purpose |
| --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** (`build-docker-tar.yml`) | Unified packager supporting multi-platform/custom architectures, `docker`/`skopeo-docker-archive`/`skopeo-oci-archive`, `gzip`/`zstd`/`none`, `src=>dst` retag, `file:`/`url:`, merge mode, auto-split, `load-images.sh` + `SHA256SUMS.txt`, and optional `GH_PROXY_PREFIX` download commands. |
| **🔍 Inspect Docker Image** (`inspect-image.yml`) | Shows multi-arch platforms, compressed sizes, >1900 MiB split warnings, optional latest tags (up to 30), and optional Trivy HIGH/CRITICAL CVE scan report. |
| **🚀 Sync Docker Images to Registry** (`sync-to-registry.yml`) | Uses `skopeo` (with canonical global `--override-*` flags) to mirror images to **GHCR** or custom registries, supporting `--all` multi-arch and `src=>dst` custom destinations. |
| **⏰ Scheduled Watchlist Sync** (`scheduled-sync.yml`) | Daily smart-digest sync driven by [`watchlist.yml`](watchlist.yml). Skips unchanged images unless `force_sync=true`. Automatic schedule requires `AUTO_SYNC_ENABLED=true`. |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** (`build-dockerfile.yml`) | Cross-builds via QEMU + Buildx v4 from `git_repo`, `repo_path`, or `inline` Dockerfile text (supports `\n` escapes or `base64:...`). |
| **🧹 Cleanup Old Release Assets** (`cleanup-releases.yml`) | Manual (`dry_run: true` default) or weekly scheduled cleanup of `DockerTarBuilder-*` Release assets, preserving `keep_latest_n`. Automatic schedule requires `AUTO_CLEANUP_ENABLED=true`. |
| **✅ CI Lint & Test** (`ci.yml`) | Runs `bash -n`, `shellcheck -S warning`, `actionlint`, and full unit + real Docker/skopeo offline integration tests on pushes and PRs. |

## Quick Examples

```text
# Multiple images with Chinese/English commas and retagging
alpine:latest，nginx:alpine=>my-nginx:v1

# From repository file or remote HTTPS URL
file:examples/docker-compose.yml
url:https://raw.githubusercontent.com/owner/repo/main/docker-compose.yml
```

Load offline images using the generated helper script:
```bash
bash load-images.sh               # verifies SHA256SUMS.txt & loads standalone/split archives
bash load-images.sh --dry-run     # preview commands without executing docker load
```

## Optional Secrets & Repository Variables

Configure under **Settings → Secrets and variables → Actions**:

| Name | Type | Purpose |
| --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Secret | Pull private images or avoid Docker Hub anonymous rate limits |
| `DOCKER_REGISTRY` | Secret / Var | Source registry host (defaults to `docker.io`) |
| `TARGET_REGISTRY` / `TARGET_NAMESPACE` / `TARGET_USERNAME` / `TARGET_PASSWORD` | Secret | Destination credentials for `custom` registry mirroring & watchlist sync |
| `GH_PROXY_PREFIX` | Variable | Optional download proxy prefix added to `curl -LO` commands in Release notes (e.g. `https://gh-proxy.com/`) |
| `SKIP_FREE_DISK_SPACE` | Variable | Set `true` to skip runner toolchain cleanup |
| `AUTO_SYNC_ENABLED` | Variable | Set `true` to enable daily scheduled `scheduled-sync.yml` runs |
| `WATCHLIST_PATH` / `WATCHLIST_TARGET_REGISTRY` | Variable | Override default `watchlist.yml` path or `ghcr.io` target for scheduled sync |
| `AUTO_CLEANUP_ENABLED` | Variable | Set `true` to enable weekly scheduled `cleanup-releases.yml` runs |
| `CLEANUP_TAG_NAME` / `CLEANUP_OLDER_THAN_DAYS` / `CLEANUP_KEEP_LATEST_N` | Variable | Override defaults (`all` / `30` / `5`) for weekly scheduled cleanup |

## Local Testing

```bash
bash -n scripts/*.sh tests/*.sh
shellcheck -S warning scripts/*.sh tests/*.sh
actionlint
./tests/test_scripts.sh
```

## Credits & License

Originally forked from [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) and thoroughly modernized in v2. Licensed under the [GNU General Public License v3.0](LICENSE).
