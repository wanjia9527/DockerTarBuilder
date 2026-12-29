[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v2 使用说明

中文说明 | [English (README.md)](README.md)

基于 GitHub Actions（`ubuntu-24.04` + Node 24）的一站式容器镜像工具集：支持**离线镜像打包（Docker / `skopeo` / OCI）**、**镜像体检与 CVE 漏洞扫描**、**按需与定时智能 Digest 同步到 GHCR / 私有仓库**、**Dockerfile（含内联）跨架构构建**以及 **Release 自动清理**。

## 核心特性

1. **全面升级至 `ubuntu-24.04` 与 Node 24 Actions**：使用 `actions/checkout@v7`、`actions/upload-artifact@v7`、`softprops/action-gh-release@v3`、`docker/*-action@v4`，最小权限 `permissions`，所有输入经 `env:` 传递并做严格白名单/防 SSRF 校验。
2. **双导出引擎 & OCI 格式支持**：支持 `docker`（默认，可多镜像合并共享层）、`skopeo-docker-archive`（完全绕过 Docker Daemon，磁盘占用更低）与 `skopeo-oci-archive`（兼容 Podman / nerdctl / containerd）。
3. **流式多核压缩 + 自动清理 Runner 磁盘**：直连多核 `pigz`（`.tar.gz`）或 `zstd`（`.tar.zst`），无未压缩 `.tar` 中间文件，默认自动释放 ~25–30 GiB Runner 空间。
4. **>2GB 自动分卷 + 一键导入脚本 `load-images.sh`**：Release 模式超 `split_size_mb`（默认 `1900` MiB）自动分卷；Release 与多文件 Artifact 自动附带 `SHA256SUMS.txt` 与可执行 `load-images.sh`（自动校验并导入单包或分卷包）。
5. **Artifact 单文件直下**：单文件模式启用 `actions/upload-artifact@v7` 的 `archive: false`，免二次解压 `.zip`；多文件 zip 使用 `compression-level: 0`。
6. **灵活输入、远程 URL 与重命名**：支持中英文逗号、空格、换行、去重、`file:examples/images.txt`、`file:examples/docker-compose.yml`、公网 `url:https://...` 远程列表/Compose 以及 `src=>dst` 导出重命名（如 `nginx:alpine=>my-nginx:v1`）。
7. **镜像体检与安全扫描**：拉取前查看多架构平台、精确压缩体积、>1900 MiB 分卷提醒、最新 30 个 Tag 以及可选 Trivy `HIGH`/`CRITICAL` CVE 报告。
8. **定时订阅同步与自动清理**：通过 [`watchlist.yml`](watchlist.yml) 实现每日智能 Digest 对比同步（未变化自动跳过），以及每周定时清理旧 Release 资产，均默认关闭并可通过仓库变量一键启用。

## 工作流一览（共 7 个）

| 工作流 | 用途 |
| --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** | 统一打包工作流：多平台/自定义架构、`docker`/`skopeo-docker-archive`/`skopeo-oci-archive`、`gzip`/`zstd`/`none`、`src=>dst` 重命名、`file:`/`url:`、合并打包、自动分卷、`load-images.sh`、`GH_PROXY_PREFIX` 加速下载命令 |
| **🔍 Inspect Docker Image** | 查询多架构平台、压缩体积、分卷预警、最新 Tag 列表（最多 30 个）与可选 Trivy CVE 扫描报告 |
| **🚀 Sync Docker Images to Registry** | 通过 `skopeo` 将镜像无损转存到 **GHCR** 或自定义仓库，支持 `--all` 多架构原样复制与 `src=>dst` 目标重命名 |
| **⏰ Scheduled Watchlist Sync** | 根据 `watchlist.yml` 每日定时同步并做 Digest 对比（未更新则跳过）。需设置变量 `AUTO_SYNC_ENABLED=true` 才会自动定时执行 |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** | 支持 `git_repo`、`repo_path` 以及 `inline`（支持 `\n` 换行或 `base64:...`）三种来源跨架构构建并导出 |
| **🧹 Cleanup Old Release Assets** | 支持手动预览/清理（默认 `dry_run: true`）以及每周定时清理（需设置变量 `AUTO_CLEANUP_ENABLED=true`），保留最新 N 个资产 |
| **✅ CI Lint & Test** | 自动执行 `bash -n`、`shellcheck`、`actionlint` 以及完整单元测试与真实 Docker/`skopeo` 集成测试 |

## 快速示例

```text
# 多镜像 + 中文逗号 + 导出重命名
alpine:latest，nginx:alpine=>my-nginx:v1

# 从仓库文件或远程 HTTPS Compose 拉取
file:examples/docker-compose.yml
url:https://raw.githubusercontent.com/owner/repo/main/docker-compose.yml
```

使用自动生成的导入脚本：
```bash
bash load-images.sh               # 自动校验 SHA256SUMS.txt 并导入单文件/分卷镜像
bash load-images.sh --dry-run     # 仅预览将执行的 docker load 命令
```

## 可选 Secrets 与 Repository Variables

在 **Settings → Secrets and variables → Actions** 中按需配置：

| 名称 | 类型 | 说明 |
| --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Secret | 拉取私有镜像或避免 Docker Hub 匿名限流 |
| `DOCKER_REGISTRY` | Secret / Variable | 源仓库地址（默认 `docker.io`） |
| `TARGET_REGISTRY` / `TARGET_NAMESPACE` / `TARGET_USERNAME` / `TARGET_PASSWORD` | Secret | `custom` 模式镜像同步与定时同步的目标仓库凭据 |
| `GH_PROXY_PREFIX` | Variable | 可选下载加速前缀（如 `https://gh-proxy.com/`），自动拼入 Release 下载命令 |
| `SKIP_FREE_DISK_SPACE` | Variable | 设为 `true` 时跳过 Runner 工具链清理 |
| `AUTO_SYNC_ENABLED` | Variable | 设为 `true` 开启每日定时 Watchlist 同步 |
| `WATCHLIST_PATH` / `WATCHLIST_TARGET_REGISTRY` | Variable | 自定义定时同步的清单路径与目标仓库 |
| `AUTO_CLEANUP_ENABLED` | Variable | 设为 `true` 开启每周定时 Release 清理 |
| `CLEANUP_TAG_NAME` / `CLEANUP_OLDER_THAN_DAYS` / `CLEANUP_KEEP_LATEST_N` | Variable | 自定义每周清理的 Tag（`all`）、天数（`30`）和保留数量（`5`） |

## 致谢与协议

本项目基于 [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) Fork 并在 v2 中进行了全面现代化重构与功能扩展。遵循 [GNU General Public License v3.0](LICENSE) 协议开源。
