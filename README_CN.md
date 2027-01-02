[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v3 使用说明

中文说明 | [English (README.md)](README.md)

基于 GitHub Actions（`ubuntu-24.04` + Node 24）的一站式容器镜像与离线交付工具集：支持**离线镜像归档与 Compose/Helm 全栈离线包**、**原生 AMD64/ARM64 并行矩阵 Dockerfile 构建**、**无守护进程 `crane` 镜像变异**、**镜像体检/层效率分析/SBOM/OIDC 溯源证明/CVE 门禁**、**GitOps PR 预检 / Issue Ops / 定时智能 Digest 同步与 Webhook 通知**、**GHCR 与 Release 自动清理**以及 **GitHub Pages 离线镜像目录**。

## 核心特性（v3）

1. **全面升级至 `ubuntu-24.04` 与最小权限安全基线**：使用 `actions/checkout@v7`、`actions/upload-artifact@v7`、`softprops/action-gh-release@v3`、`docker/*-action@v4`，显式最小权限 `permissions:`，所有输入经 `env:` 传递并执行防 SSRF 与白名单校验。
2. **双导出引擎、OCI 格式与流式多核压缩**：支持 `docker`（默认，可多镜像合并共享层）、`skopeo-docker-archive`（完全绕过 Docker Daemon，磁盘占用更低）与 `skopeo-oci-archive`（兼容 Podman / nerdctl / containerd）；直连多核 `pigz`（`.tar.gz`）、`zstd`（`.tar.zst`）或未压缩 `.tar`；Release 模式超 `split_size_mb`（默认 `1900` MiB）自动分卷；Artifact 单文件启用 `archive: false` 免二次解压。
3. **统一输入解析（`file:` / `url:` / `k8s:` / `helm:` / `src=>dst`）**：支持中英文逗号、空格、换行、去重、仓库内 `file:...`、公网 `url:https://...`、Kubernetes 清单（`k8s:file:` / `k8s:url:`）、Helm Chart（`helm:file:` / `helm:oci://` / `helm:https://...#<chart>[@<version>]`）及 `src=>dst` 导出重命名。
4. **多运行时 `load-images.sh` 与全栈 `deploy-stack.sh`**：自动生成 `SHA256SUMS.txt` 与支持 `--runtime <auto|docker|podman|nerdctl|ctr|k3s>` 及 `--dry-run` 的 `load-images.sh`；`compose-bundle.yml` 额外输出重写后的 Compose 清单或 Helm `.tgz` Chart 与离线部署脚本 `deploy-stack.sh`。
5. **原生 ARM64+AMD64 矩阵 Dockerfile 构建与 `crane` 无守护进程变异**：`build-dockerfile.yml` 支持 `git_repo`、`repo_path` 与 `inline`（含 `base64:...`），多架构自动并行原生构建；`mutate-image.yml` 通过 `crane` 直接修改环境变量、标签、入口点、命令、工作目录、用户或追加文件层，无需重构建。
6. **供应链安全（`security_mode`）与 Dive 层分析**：`build-docker-tar.yml` 支持 `security_mode`（`none`、`sbom`、`sbom+attest`、`cve-gate`、`cve-gate+sbom+attest`）实现 SPDX SBOM 生成、OIDC Provenance 溯源证明与 Trivy `CRITICAL` CVE 门禁；`inspect-image.yml` 新增 Dive 镜像层效率分析（`analyze_layers`）与 `fail_on_critical_cve`。
7. **自动化集成入口（Issue Ops / Composite Action / Dispatch / GitOps PR）**：支持通过 Issue 表单（`.github/ISSUE_TEMPLATE/build-image.yml`）或评论 `/dtb pack ...` / `/dtb sync ...` 触发；支持 `uses: wanjia9527/DockerTarBuilder@master` 复用；支持 `workflow_call` 与 `repository_dispatch`；`pr-precheck.yml` 自动预检清单 PR 并支持推送自动同步。
8. **定时订阅同步、Webhook 通知、自动清理与 Pages 目录**：[`watchlist.yml`](watchlist.yml) 支持 Digest 增量检测、正则 `tag_pattern` + `max_tags` 自动发现新版本及 `export_release`；支持多平台 Webhook 通知（`feishu`、`dingtalk`、`wecom`、`telegram`、`slack`、`bark`、`generic`）；支持定时清理旧 Release 与 GHCR 包版本；支持发布 GitHub Pages 静态离线镜像目录。

## 工作流一览（共 13 个）

| 工作流 | 文件 | 触发方式 | 用途 |
| --- | --- | --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** | `build-docker-tar.yml` | `workflow_dispatch`, `repository_dispatch` (`build-docker-tar`), `workflow_call` | 统一打包工作流：多平台/自定义架构、`docker`/`skopeo-docker-archive`/`skopeo-oci-archive`、`gzip`/`zstd`/`none`、`src=>dst`、`file:`/`url:`/`k8s:`/`helm:`、合并打包、自动分卷、`security_mode`（SBOM / 溯源证明 / CVE 门禁）、`load-images.sh` + `SHA256SUMS.txt` 与 `GH_PROXY_PREFIX` 加速命令。 |
| **📦 Build Full-Stack Offline Bundle (Compose / Helm)** | `compose-bundle.yml` | `workflow_dispatch`, `workflow_call` | 将 Compose 或 Helm（`file:`、`url:`、`inline:`、`helm:`）打包为全栈离线包，支持 `image_rewrite_prefix`，附带镜像归档、`SHA256SUMS.txt`、`load-images.sh` 与 `deploy-stack.sh`。 |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** | `build-dockerfile.yml` | `workflow_dispatch`, `workflow_call` | 支持 `git_repo`、`repo_path` 与 `inline`（支持 `\n` 或 `base64:...`），`linux/amd64,linux/arm64` 自动启用原生并行矩阵构建，可输出至 `release`、`artifact`、`registry` 或 `release+registry`。 |
| **🧬 Mutate Container Image (Daemonless crane)** | `mutate-image.yml` | `workflow_dispatch`, `workflow_call` | 使用 `crane` 无守护进程修改 env、labels、entrypoint、cmd、workdir、user 或追加文件层，可输出至 `registry`（零 tar）、`release` 或 `artifact`。 |
| **🔍 Inspect Docker Image (Platforms / Size / Tags / CVE)** | `inspect-image.yml` | `workflow_dispatch` | 查询多架构平台、压缩体积、>1900 MiB 分卷预警、最新 30 个 Tag、Trivy `HIGH`/`CRITICAL` CVE 扫描（支持 `fail_on_critical_cve`）以及 Dive 层效率分析（`analyze_layers`）。 |
| **🚀 Sync Docker Images to Registry (GHCR / Custom)** | `sync-to-registry.yml` | `workflow_dispatch`, `repository_dispatch` (`sync-to-registry`), `workflow_call` | 通过 `skopeo` 无损转存至 GHCR 或自定义仓库，支持 `--all` 多架构原样复制、`preserve_path` 与 `src=>dst` 重命名。 |
| **🤖 Issue Ops (DTB Pack / Sync)** | `issue-ops.yml` | `issues` (`opened`, `labeled`), `issue_comment` (`created`) | 授权维护者（`OWNER`/`MEMBER`/`COLLABORATOR`）通过 `build-image.yml` Issue 表单或评论 `/dtb pack ...` / `/dtb sync ...` 自动触发打包或同步。 |
| **🔍 GitOps PR Precheck & Auto-Sync** | `pr-precheck.yml` | `pull_request`, `push`, `workflow_dispatch` | 校验变更的清单文件（`watchlist.yml`、`examples/`、`manifests/`），支持 `live_inspect` 实时探测；设置 `AUTO_SYNC_ON_PUSH=true` 可在推送时自动同步。 |
| **⏰ Scheduled Watchlist Sync (Smart Digest Check)** | `scheduled-sync.yml` | `schedule` (`0 2 * * *`), `workflow_dispatch` | 基于 [`watchlist.yml`](watchlist.yml) 每日定时 Digest 增量同步（支持 `tag_pattern`、`max_tags`、`export_release` 与 Webhook 通知）。需设置 `AUTO_SYNC_ENABLED=true` 启用定时运行。 |
| **🧹 Cleanup Old Release Assets** | `cleanup-releases.yml` | `schedule` (`0 3 * * 0`), `workflow_dispatch` | 手动预览/清理（默认 `dry_run: true`）或每周定时清理 `DockerTarBuilder-*` 旧 Release 资产，保留 `keep_latest_n`。需设置 `AUTO_CLEANUP_ENABLED=true`。 |
| **🧼 Cleanup Old GHCR Package Versions** | `cleanup-ghcr.yml` | `schedule` (`30 3 * * 0`), `workflow_dispatch` | 手动预览/清理（默认 `dry_run: true`）或每周定时清理旧的/无标签 GHCR 包版本。需设置 `AUTO_GHCR_CLEANUP_ENABLED=true`。 |
| **📚 Publish GitHub Pages Catalog** | `pages-catalog.yml` | `workflow_dispatch`, `release` | 生成并发布静态离线镜像目录到 GitHub Pages。需设置 `PAGES_CATALOG_ENABLED=true`。 |
| **✅ CI Lint & Test** | `ci.yml` | `push`, `pull_request` | 自动执行 `bash -n`、`shellcheck -S warning`、`actionlint`、`./tests/test_scripts.sh` 以及全部可执行的 `./tests/test_*.sh` 功能测试套件。 |

## 快速示例

### 镜像输入语法

```text
# 多镜像 + 中文/英文逗号 + 导出重命名
alpine:latest，nginx:alpine=>my-nginx:v1

# 从仓库文件或远程 HTTPS URL 拉取
file:examples/docker-compose.yml
url:https://raw.githubusercontent.com/owner/repo/main/docker-compose.yml

# Kubernetes 清单（本地文件或远程 HTTPS URL）
k8s:file:manifests/deployment.yaml
k8s:url:https://raw.githubusercontent.com/owner/repo/main/deploy.yaml

# Helm Chart（本地目录/tgz、OCI 仓库或 HTTPS repo#chart@version）
helm:file:charts/my-app
helm:oci://registry-1.docker.io/bitnamicharts/nginx
helm:https://charts.example.com/repo#my-chart@1.2.3
```

### 离线导入与全栈部署

```bash
# 自动校验 SHA256SUMS.txt 并导入单文件或分卷归档
bash load-images.sh --runtime auto      # auto | docker | podman | nerdctl | ctr | k3s
bash load-images.sh --runtime podman --dry-run

# 部署由 compose-bundle.yml 生成的 Compose / Helm 全栈离线包
bash deploy-stack.sh --runtime docker
bash deploy-stack.sh --runtime k3s --dry-run
```

### Issue Ops（`.github/ISSUE_TEMPLATE/build-image.yml` 或评论指令）

使用 **DockerTarBuilder Build / Sync Request** 模板创建 Issue（带 `dtb-build` 标签），或由授权维护者在 Issue 中评论：

```text
/dtb pack alpine:latest nginx:alpine=>my-nginx:v1 --platform linux/amd64 --compression zstd --export-mode skopeo-oci-archive --merge
/dtb sync alpine:latest --platform all --registry ghcr.io --namespace my-org
```

### Composite Action（`action.yml`）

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

输出字段：`file_count`、`single_file_path`、`release_tag`、`output_dir`。在 `sync` 模式下可额外传入 `target_registry`（默认 `ghcr.io`）与 `target_namespace`。

### Reusable Workflow（`workflow_call`）与 `repository_dispatch`

```yaml
# 在其他工作流中复用 build-docker-tar.yml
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
# 通过 repository_dispatch 触发离线打包
gh api repos/OWNER/REPO/dispatches \
  -f event_type=build-docker-tar \
  -f 'client_payload[docker_images]=alpine:latest' \
  -f 'client_payload[platform]=linux/amd64'

# 通过 repository_dispatch 触发镜像同步
gh api repos/OWNER/REPO/dispatches \
  -f event_type=sync-to-registry \
  -f 'client_payload[docker_images]=alpine:latest' \
  -f 'client_payload[target_registry]=ghcr.io'
```

### Watchlist 清单（`watchlist.yml`）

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

## 可选 Secrets 与 Repository Variables

在 **Settings → Secrets and variables → Actions** 中按需配置：

| 名称 | 类型 | 适用工作流 | 说明 |
| --- | --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Secret | 打包、Compose、Dockerfile、Mutate、Inspect、Issue Ops、PR 预检、Sync、Watchlist | 拉取私有镜像或避免 Docker Hub 匿名限流 |
| `DOCKER_REGISTRY` | Secret / Variable | 打包、Compose、Dockerfile、Mutate、Inspect、Issue Ops、PR 预检、Sync、Watchlist | 源仓库地址（默认 `docker.io`） |
| `TARGET_REGISTRY` / `TARGET_NAMESPACE` | Secret / Variable | Dockerfile、Mutate、Issue Ops、PR 预检、Sync、Watchlist | 目标仓库地址与命名空间（Dockerfile 与 Mutate 支持以 Variable 配置） |
| `TARGET_USERNAME` / `TARGET_PASSWORD` | Secret | Dockerfile、Mutate、Issue Ops、PR 预检、Sync、Watchlist | 自定义目标仓库推送/同步凭据 |
| `NOTIFY_WEBHOOK_URL` | Secret | `scheduled-sync.yml` | 定时同步结果 Webhook 通知地址 |
| `TELEGRAM_CHAT_ID` | Secret | `scheduled-sync.yml` | 当通知通道为 `telegram` 时必填的 Chat ID |
| `NOTIFY_PROVIDER` | Variable | `scheduled-sync.yml` | 可按 URL 自动识别，或显式指定：`feishu`、`dingtalk`、`wecom`、`telegram`、`slack`、`bark`、`generic` |
| `GH_PROXY_PREFIX` | Variable | 打包、Compose、Dockerfile、Mutate、Watchlist、Pages 目录 | 可选下载加速前缀（如 `https://gh-proxy.com/`），自动拼入 `curl -LO` 命令 |
| `SKIP_FREE_DISK_SPACE` | Variable | 打包、Watchlist | 设为 `true` 时跳过 Runner 工具链清理 |
| `ARTIFACT_RETENTION_DAYS` | Variable | `build-docker-tar.yml` | 默认 Artifact 保留天数（`1`–`90`） |
| `ENABLE_SBOM` | Variable | `build-docker-tar.yml` | 设为 `true` 时默认生成 SPDX SBOM |
| `ENABLE_ATTESTATION` | Variable | `build-docker-tar.yml` | 设为 `true` 时默认附加 OIDC Provenance 溯源证明 |
| `FAIL_ON_CRITICAL_CVE` | Variable | `build-docker-tar.yml` | 设为 `true` 时默认开启 Trivy `CRITICAL` CVE 门禁 |
| `AUTO_SYNC_ENABLED` | Variable | `scheduled-sync.yml` | 设为 `true` 开启每日定时 Watchlist 同步 |
| `AUTO_SYNC_ON_PUSH` | Variable | `pr-precheck.yml` | 设为 `true` 在清单推送后自动触发同步 |
| `WATCHLIST_PATH` | Variable | `scheduled-sync.yml` | 自定义定时同步清单路径（默认 `watchlist.yml`） |
| `WATCHLIST_TARGET_REGISTRY` | Variable | `scheduled-sync.yml` | 自定义定时同步目标仓库（默认 `ghcr.io`） |
| `WATCHLIST_EXPORT_RELEASE` | Variable | `scheduled-sync.yml` | 设为 `true` 将本次更新的 Watchlist 镜像导出为 Release 离线包 |
| `WATCHLIST_RELEASE_PLATFORM` | Variable | `scheduled-sync.yml` | 自定义 Watchlist Release 导出的目标平台 |
| `AUTO_CLEANUP_ENABLED` | Variable | `cleanup-releases.yml` | 设为 `true` 开启每周定时 Release 清理 |
| `CLEANUP_TAG_NAME` / `CLEANUP_OLDER_THAN_DAYS` / `CLEANUP_KEEP_LATEST_N` | Variable | `cleanup-releases.yml` | 自定义每周 Release 清理参数（默认 `all` / `30` / `5`） |
| `AUTO_GHCR_CLEANUP_ENABLED` | Variable | `cleanup-ghcr.yml` | 设为 `true` 开启每周定时 GHCR 包清理 |
| `GHCR_CLEANUP_PACKAGES` / `GHCR_CLEANUP_OLDER_THAN_DAYS` / `GHCR_CLEANUP_KEEP_LATEST_N` / `GHCR_CLEANUP_UNTAGGED_ONLY` | Variable | `cleanup-ghcr.yml` | 自定义每周 GHCR 清理参数（默认 `all` / `30` / `5` / `true`） |
| `PAGES_CATALOG_ENABLED` | Variable | `pages-catalog.yml` | 设为 `true` 开启 GitHub Pages 离线镜像目录自动发布 |

## 本地测试

```bash
bash -n scripts/*.sh tests/*.sh
shellcheck -S warning scripts/*.sh tests/*.sh
actionlint

# 核心脚本与 Docker/skopeo 集成测试
./tests/test_scripts.sh

# v3 模块化功能测试套件
for suite in ./tests/test_*.sh; do
  [[ "$suite" == "./tests/test_scripts.sh" ]] && continue
  "$suite"
done
```

## 致谢与协议

本项目基于 [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) Fork 并在 v3 中进行了全面现代化重构与功能扩展。遵循 [GNU General Public License v3.0](LICENSE) 协议开源。
