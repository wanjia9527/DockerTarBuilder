[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v3

[中文说明 (README_CN.md)](README_CN.md) | English

A modernized GitHub Actions toolkit to **package offline Docker/OCI image archives & full-stack Compose/Helm bundles**, **cross-build Dockerfiles natively on AMD64/ARM64**, **mutate images daemonlessly with `crane`**, **inspect manifests/layers/CVEs with SBOM & OIDC provenance**, **mirror images via GitOps, Issue Ops, or smart-digest schedules**, and **publish a searchable GitHub Pages catalog** — running on `ubuntu-24.04` with Node 24 actions.

## Key Features (v3)

- **Modern & Least-Privilege Workflows**: `ubuntu-24.04`, Node 24 actions (`actions/checkout@v7`, `actions/upload-artifact@v7`, `softprops/action-gh-release@v3`, `docker/*-action@v4`), explicit `permissions:`, strict `env:` binding, SSRF-safe HTTPS URL validation, and shell-injection allowlists.
- **Dual Export Engines, OCI & Streaming Compression**: Choose `docker` (supports multi-image layer-sharing merge), `skopeo-docker-archive` (bypasses Docker daemon for lower disk usage), or `skopeo-oci-archive` (for Podman / nerdctl / containerd). Streams directly through multi-core `pigz` (`.tar.gz`), `zstd` (`.tar.zst`), or uncompressed `.tar`, with >2 GiB auto-splitting (`split_size_mb`, default `1900` MiB) and single-file Artifact direct downloads (`archive: false`).
- **Universal Input Parsing (`file:` / `url:` / `k8s:` / `helm:` / `src=>dst`)**: Accepts English/Chinese commas, spaces, newlines, deduplication, workspace-confined `file:...`, public `url:https://...`, Kubernetes manifests (`k8s:file:` / `k8s:url:`), Helm charts (`helm:file:` / `helm:oci://` / `helm:https://...#<chart>[@<version>]`), and `src=>dst` retagging.
- **Multi-Runtime `load-images.sh` & Full-Stack `deploy-stack.sh`**: Generated archives include `SHA256SUMS.txt` and `load-images.sh` with `--runtime <auto|docker|podman|nerdctl|ctr|k3s>` and `--dry-run`. Full-stack bundles (`compose-bundle.yml`) additionally package rewritten Compose manifests or Helm `.tgz` charts with an offline `deploy-stack.sh`.
- **Native Parallel Matrix Dockerfile Builds & Daemonless `crane` Mutation**: `build-dockerfile.yml` builds `git_repo`, `repo_path`, or `inline` Dockerfiles (including `base64:...`) with native parallel AMD64/ARM64 matrix jobs. `mutate-image.yml` modifies env vars, labels, entrypoint, cmd, workdir, user, or appends a tar layer via `crane` without rebuilding.
- **Supply Chain Security (`security_mode`) & Dive Layer Analysis**: `build-docker-tar.yml` supports `security_mode` (`none`, `sbom`, `sbom+attest`, `cve-gate`, `cve-gate+sbom+attest`) for SPDX SBOM generation, OIDC provenance attestation, and Trivy `CRITICAL` CVE gating. `inspect-image.yml` adds Dive layer efficiency analysis and `--fail-on-critical-cve` gating.
- **Automation Interfaces (Issue Ops, Composite Action, Dispatch & GitOps PR)**: Trigger builds/syncs from GitHub Issues (`.github/ISSUE_TEMPLATE/build-image.yml` or `/dtb pack ...` / `/dtb sync ...` comments), embed `uses: wanjia9527/DockerTarBuilder@master` in any workflow, call via `workflow_call` / `repository_dispatch`, and validate manifest PRs automatically with `pr-precheck.yml`.
- **Smart Watchlist Sync, Notifications, Cleanup & Pages Catalog**: [`watchlist.yml`](watchlist.yml) supports smart-digest checks, SemVer/regex `tag_pattern` + `max_tags` auto-discovery, and `export_release`. Sends webhook notifications (`feishu`, `dingtalk`, `wecom`, `telegram`, `slack`, `bark`, `generic`), prunes old Releases and GHCR package versions, and publishes a static GitHub Pages catalog (`pages-catalog.yml`).

## Workflows (13)

| Workflow | File | Triggers | Purpose |
| --- | --- | --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** | `build-docker-tar.yml` | `workflow_dispatch`, `repository_dispatch` (`build-docker-tar`), `workflow_call` | Unified packager: multi-arch/custom platform, `docker`/`skopeo-docker-archive`/`skopeo-oci-archive`, `gzip`/`zstd`/`none`, `src=>dst`, `file:`/`url:`/`k8s:`/`helm:`, merge, auto-split, `security_mode` (SBOM / attestation / CVE gate), `load-images.sh` + `SHA256SUMS.txt`, and `GH_PROXY_PREFIX` hints. |
| **📦 Build Full-Stack Offline Bundle (Compose / Helm)** | `compose-bundle.yml` | `workflow_dispatch`, `workflow_call` | Packages Compose stacks or Helm charts (`file:`, `url:`, `inline:`, `helm:`) with optional `image_rewrite_prefix`, offline image archives, `SHA256SUMS.txt`, `load-images.sh`, and `deploy-stack.sh`. |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** | `build-dockerfile.yml` | `workflow_dispatch`, `workflow_call` | Builds `git_repo`, `repo_path`, or `inline` (supports `\n` or `base64:...`) Dockerfiles with native parallel AMD64/ARM64 matrix jobs; outputs to `release`, `artifact`, `registry`, or `release+registry`. |
| **🧬 Mutate Container Image (Daemonless crane)** | `mutate-image.yml` | `workflow_dispatch`, `workflow_call` | Daemonlessly edits env vars, labels, entrypoint, cmd, workdir, user, or appends a tar layer using `crane`; outputs to `registry` (zero tarball), `release`, or `artifact`. |
| **🔍 Inspect Docker Image (Platforms / Size / Tags / CVE)** | `inspect-image.yml` | `workflow_dispatch` | Reports multi-arch platforms, compressed sizes, >1900 MiB split warnings, latest tags (up to 30), Trivy `HIGH`/`CRITICAL` CVE scan (with `fail_on_critical_cve`), and Dive layer analysis (`analyze_layers`). |
| **🚀 Sync Docker Images to Registry (GHCR / Custom)** | `sync-to-registry.yml` | `workflow_dispatch`, `repository_dispatch` (`sync-to-registry`), `workflow_call` | Mirrors images via `skopeo` to GHCR or custom registries with `--all` multi-arch copy, `preserve_path`, and `src=>dst` retagging. |
| **🤖 Issue Ops (DTB Pack / Sync)** | `issue-ops.yml` | `issues` (`opened`, `labeled`), `issue_comment` (`created`) | Executes pack/sync requests from authorized maintainers (`OWNER`, `MEMBER`, `COLLABORATOR`) via the `build-image.yml` Issue template or `/dtb pack ...` / `/dtb sync ...` comments. |
| **🔍 GitOps PR Precheck & Auto-Sync** | `pr-precheck.yml` | `pull_request`, `push`, `workflow_dispatch` | Validates changed manifests (`watchlist.yml`, `examples/`, `manifests/`) with optional `live_inspect`, and optionally triggers auto-sync on push (`AUTO_SYNC_ON_PUSH=true`). |
| **⏰ Scheduled Watchlist Sync (Smart Digest Check)** | `scheduled-sync.yml` | `schedule` (`0 2 * * *`), `workflow_dispatch` | Daily smart-digest sync driven by [`watchlist.yml`](watchlist.yml) (supports `tag_pattern`, `max_tags`, `export_release`, webhook alerts). Requires `AUTO_SYNC_ENABLED=true` for scheduled runs. |
| **🧹 Cleanup Old Release Assets** | `cleanup-releases.yml` | `schedule` (`0 3 * * 0`), `workflow_dispatch` | Manual (`dry_run: true` default) or weekly cleanup of `DockerTarBuilder-*` Release assets keeping `keep_latest_n`. Requires `AUTO_CLEANUP_ENABLED=true` for scheduled runs. |
| **🧼 Cleanup Old GHCR Package Versions** | `cleanup-ghcr.yml` | `schedule` (`30 3 * * 0`), `workflow_dispatch` | Manual (`dry_run: true` default) or weekly pruning of old/untagged GHCR package versions. Requires `AUTO_GHCR_CLEANUP_ENABLED=true` for scheduled runs. |
| **📚 Publish GitHub Pages Catalog** | `pages-catalog.yml` | `workflow_dispatch`, `release` | Generates and deploys a static offline image catalog to GitHub Pages. Requires `PAGES_CATALOG_ENABLED=true`. |
| **✅ CI Lint & Test** | `ci.yml` | `push`, `pull_request` | Runs `bash -n`, `shellcheck -S warning`, `actionlint`, `./tests/test_scripts.sh`, and all executable `./tests/test_*.sh` feature suites. |

## Quick Examples

### Image Input Syntax

```text
# Multiple images with Chinese/English commas and retagging
alpine:latest，nginx:alpine=>my-nginx:v1

# From repository file or remote HTTPS URL
file:examples/docker-compose.yml
url:https://raw.githubusercontent.com/owner/repo/main/docker-compose.yml

# Kubernetes manifests (local file or remote HTTPS URL)
k8s:file:manifests/deployment.yaml
k8s:url:https://raw.githubusercontent.com/owner/repo/main/deploy.yaml

# Helm charts (local directory/tgz, OCI registry, or HTTPS repo#chart@version)
helm:file:charts/my-app
helm:oci://registry-1.docker.io/bitnamicharts/nginx
helm:https://charts.example.com/repo#my-chart@1.2.3
```

### Offline Loading & Full-Stack Deployment

```bash
# Verify SHA256SUMS.txt and load standalone or split archives
bash load-images.sh --runtime auto      # auto | docker | podman | nerdctl | ctr | k3s
bash load-images.sh --runtime podman --dry-run

# Deploy a full-stack Compose/Helm bundle created by compose-bundle.yml
bash deploy-stack.sh --runtime docker
bash deploy-stack.sh --runtime k3s --dry-run
```

### Issue Ops (`.github/ISSUE_TEMPLATE/build-image.yml` or Comments)

Open an issue using the **DockerTarBuilder Build / Sync Request** template (`dtb-build` label), or comment on an existing issue as an authorized maintainer:

```text
/dtb pack alpine:latest nginx:alpine=>my-nginx:v1 --platform linux/amd64 --compression zstd --export-mode skopeo-oci-archive --merge
/dtb sync alpine:latest --platform all --registry ghcr.io --namespace my-org
```

### Composite Action (`action.yml`)

```yaml
- name: Package offline image archives
  id: dtb
  uses: wanjia9527/DockerTarBuilder@master
  with:
    mode: package                # package | sync
    docker_images: |
      alpine:latest
      nginx:alpine=>my-nginx:v1
    platform: linux/amd64
    compression: gzip            # gzip | zstd | none
    export_mode: docker          # docker | skopeo-docker-archive | skopeo-oci-archive
    merge_images: 'false'
    split_size_mb: '1900'
    output_dir: ./dist
```

Outputs: `file_count`, `single_file_path`, `release_tag`, `output_dir`. In `sync` mode, also configure `target_registry` (default `ghcr.io`) and `target_namespace`.

### Reusable Workflow (`workflow_call`) & `repository_dispatch`

```yaml
# Call build-docker-tar.yml from another workflow
jobs:
  pack:
    uses: wanjia9527/DockerTarBuilder/.github/workflows/build-docker-tar.yml@master
    with:
      docker_images: 'alpine:latest'
      platform: 'linux/amd64'
      output_mode: 'artifact'
      security_mode: 'sbom+attest'
    secrets: inherit
```

```bash
# Trigger build-docker-tar.yml via repository_dispatch
gh api repos/OWNER/REPO/dispatches \
  -f event_type=build-docker-tar \
  -f 'client_payload[docker_images]=alpine:latest' \
  -f 'client_payload[platform]=linux/amd64'

# Trigger sync-to-registry.yml via repository_dispatch
gh api repos/OWNER/REPO/dispatches \
  -f event_type=sync-to-registry \
  -f 'client_payload[docker_images]=alpine:latest' \
  -f 'client_payload[target_registry]=ghcr.io'
```

### Watchlist (`watchlist.yml`)

```yaml
defaults:
  platform: all
  preserve_path: false
  export_release: false

images:
  - source: alpine:latest
    enabled: true
  - source: nginx
    tag_pattern: '^1\.2[0-9]+\.[0-9]+-alpine$'
    max_tags: 3
    platform: linux/amd64
    target_name: my-nginx
    export_release: true
    enabled: true
```

## Optional Secrets & Repository Variables

Configure under **Settings → Secrets and variables → Actions**:

| Name | Type | Used In | Purpose |
| --- | --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Secret | Pack, Compose, Dockerfile, Mutate, Inspect, Issue Ops, PR Precheck, Sync, Watchlist | Pull private images or avoid Docker Hub anonymous rate limits |
| `DOCKER_REGISTRY` | Secret / Var | Pack, Compose, Dockerfile, Mutate, Inspect, Issue Ops, PR Precheck, Sync, Watchlist | Source registry host (defaults to `docker.io`) |
| `TARGET_REGISTRY` / `TARGET_NAMESPACE` | Secret / Var | Dockerfile, Mutate, Issue Ops, PR Precheck, Sync, Watchlist | Destination registry host and namespace/owner (`TARGET_REGISTRY` / `TARGET_NAMESPACE` vars supported in Dockerfile & Mutate) |
| `TARGET_USERNAME` / `TARGET_PASSWORD` | Secret | Dockerfile, Mutate, Issue Ops, PR Precheck, Sync, Watchlist | Destination credentials for custom registry pushes/syncs |
| `NOTIFY_WEBHOOK_URL` | Secret | `scheduled-sync.yml` | Webhook endpoint for sync result alerts |
| `TELEGRAM_CHAT_ID` | Secret | `scheduled-sync.yml` | Required chat ID when `NOTIFY_PROVIDER` resolves to `telegram` |
| `NOTIFY_PROVIDER` | Variable | `scheduled-sync.yml` | Auto-detected from URL or set explicitly: `feishu`, `dingtalk`, `wecom`, `telegram`, `slack`, `bark`, `generic` |
| `GH_PROXY_PREFIX` | Variable | Pack, Compose, Dockerfile, Mutate, Watchlist, Pages Catalog | Download proxy prefix prepended to `curl -LO` commands (e.g. `https://gh-proxy.com/`) |
| `SKIP_FREE_DISK_SPACE` | Variable | Pack, Watchlist | Set `true` to skip runner toolchain cleanup |
| `ARTIFACT_RETENTION_DAYS` | Variable | `build-docker-tar.yml` | Default Artifact retention days (`1`–`90`) |
| `ENABLE_SBOM` | Variable | `build-docker-tar.yml` | Set `true` to always generate SPDX SBOMs |
| `ENABLE_ATTESTATION` | Variable | `build-docker-tar.yml` | Set `true` to always attach OIDC provenance attestations |
| `FAIL_ON_CRITICAL_CVE` | Variable | `build-docker-tar.yml` | Set `true` to always enable the Trivy `CRITICAL` CVE gate |
| `AUTO_SYNC_ENABLED` | Variable | `scheduled-sync.yml` | Set `true` to enable daily scheduled watchlist runs |
| `AUTO_SYNC_ON_PUSH` | Variable | `pr-precheck.yml` | Set `true` to auto-sync updated manifests on push |
| `WATCHLIST_PATH` | Variable | `scheduled-sync.yml` | Override default `watchlist.yml` path |
| `WATCHLIST_TARGET_REGISTRY` | Variable | `scheduled-sync.yml` | Override default `ghcr.io` target registry |
| `WATCHLIST_EXPORT_RELEASE` | Variable | `scheduled-sync.yml` | Set `true` to export updated watchlist images as a Release |
| `WATCHLIST_RELEASE_PLATFORM` | Variable | `scheduled-sync.yml` | Override platform(s) used for watchlist Release exports |
| `AUTO_CLEANUP_ENABLED` | Variable | `cleanup-releases.yml` | Set `true` to enable weekly scheduled Release cleanup |
| `CLEANUP_TAG_NAME` / `CLEANUP_OLDER_THAN_DAYS` / `CLEANUP_KEEP_LATEST_N` | Variable | `cleanup-releases.yml` | Override defaults (`all` / `30` / `5`) for weekly Release cleanup |
| `AUTO_GHCR_CLEANUP_ENABLED` | Variable | `cleanup-ghcr.yml` | Set `true` to enable weekly scheduled GHCR package cleanup |
| `GHCR_CLEANUP_PACKAGES` / `GHCR_CLEANUP_OLDER_THAN_DAYS` / `GHCR_CLEANUP_KEEP_LATEST_N` / `GHCR_CLEANUP_UNTAGGED_ONLY` | Variable | `cleanup-ghcr.yml` | Override defaults (`all` / `30` / `5` / `true`) for weekly GHCR cleanup |
| `PAGES_CATALOG_ENABLED` | Variable | `pages-catalog.yml` | Set `true` to enable automatic GitHub Pages catalog publishing |

## Local Testing

```bash
bash -n scripts/*.sh tests/*.sh
shellcheck -S warning scripts/*.sh tests/*.sh
actionlint

# Core script & Docker/skopeo integration tests
./tests/test_scripts.sh

# Modular v3 feature test suites
for suite in ./tests/test_*.sh; do
  [[ "$suite" == "./tests/test_scripts.sh" ]] && continue
  "$suite"
done
```

## Credits & License

Originally forked from [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) and thoroughly modernized through v3. Licensed under the [GNU General Public License v3.0](LICENSE).
