[![License](https://img.shields.io/github/license/wanjia9527/DockerTarBuilder.svg?label=LICENSE&logo=github)](https://github.com/wanjia9527/DockerTarBuilder/blob/master/LICENSE)
![GitHub Stars](https://img.shields.io/github/stars/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
![GitHub Forks](https://img.shields.io/github/forks/wanjia9527/DockerTarBuilder.svg?style=flat&logo=github)
[![CI](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml/badge.svg)](https://github.com/wanjia9527/DockerTarBuilder/actions/workflows/ci.yml)
[![Releases](https://img.shields.io/badge/RELEASE-DockerTarBuilder-green?logo=github&style=flat)](https://github.com/wanjia9527/DockerTarBuilder/releases)

# DockerTarBuilder v2 使用说明

中文说明 | [English (README.md)](README.md)

基于 GitHub Actions（`ubuntu-24.04` + Node 24）的一站式工具集：支持**跨架构离线镜像打包**、**`skopeo` 无损转存到 GHCR / 私有仓库**、**从 Dockerfile / Git 仓库跨架构构建**以及 **Release 历史资产自动清理**。

## v2 核心升级与新功能

1. **全面升级至 `ubuntu-24.04` 与 Node 24 Actions**
   - 替换旧版 6 个重复工作流为模块化脚本 + 统一工作流，使用 `actions/checkout@v7`、`actions/upload-artifact@v7`、`softprops/action-gh-release@v3`、`docker/*-action@v4`。
   - 显式配置最小 `permissions`，所有用户输入一律通过 `env:` 传参并做严格白名单校验，杜绝命令注入风险。
2. **流式多核压缩 + 自动清理 Runner 磁盘**
   - `docker save` 直接通过管道传给多核 `pigz`（`.tar.gz`）或 `zstd`（`.tar.zst`），不再产生未压缩 `.tar` 中间文件，显著减少磁盘峰值和耗时。
   - 自动清理 Runner 上未使用的预装工具链（约释放 25–30 GiB 空间），每个镜像打包完立即清理本地缓存。
3. **>2GB 大镜像自动分卷（Release 模式）**
   - 超过 `split_size_mb`（默认 `1900` MiB）时自动拆分为 `.part00`、`.part01`...，突破 GitHub Release 单文件 2GB 限制，并生成可直接复制的流式导入与校验命令。
4. **Artifact 单文件直下（免二次解压 `.zip`）**
   - 升级到 `actions/upload-artifact@v7` 后，单文件模式自动启用 `archive: false`，下载即 `.tar.gz` / `.tar.zst`；多文件 zip 自动设置 `compression-level: 0` 避免重复压缩。
5. **更强大的输入与 Compose 解析**
   - 支持英文/中文逗号 `，`、空格、换行自动清洗去重，以及 `file:examples/images.txt` 或 `file:examples/docker-compose.yml` 批量提取（严格限制在仓库工作目录内）。
6. **多镜像合并打包（共享基础层）**
   - 开启 `merge_images` 后将多个镜像合并保存为单个压缩包，共享相同基础层以显著减小体积。
7. **详尽的构建报告与平台诊断**
   - 拉取失败时自动调用 `docker manifest inspect` 提示该镜像实际支持的架构列表；每次构建自动生成包含体积、Digest、完整 SHA256 与准确 `docker load` 命令的摘要和 Release 说明。

## 工作流一览

| 工作流 | 用途 |
| --- | --- |
| **🐳 Build Docker Image Tar (Release / Artifact)** | 统一打包工作流：支持 `amd64` / `arm64` / `arm32 (v7)` / `armv6` / `386` / `riscv64` / 多架构 / 自定义平台，支持 `gzip`/`zstd`/`none`、合并打包、自动分卷、Release 或 Artifact 输出 |
| **🚀 Sync Docker Images to Registry (GHCR / Custom)** | 通过 `skopeo` 将镜像直接转存到 **GHCR**（免配置，使用 `GITHUB_TOKEN`）或阿里云 ACR / Harbor 等自定义仓库，支持 `--all` 多架构原样复制 |
| **🛠️ Build Offline Image from Dockerfile / Git Repo** | 使用 QEMU + Buildx v4 从外部 Git 仓库或当前仓库内的 Dockerfile 跨架构构建并导出离线镜像包 |
| **🧹 Cleanup Old Release Assets** | 自动清理 `DockerTarBuilder-*` Release 中超过 N 天的旧资产，并保留每个 Tag 最新的 N 个资产（默认开启 `dry_run` 仅预览） |
| **✅ CI Lint & Test** | 自动执行 `bash -n`、`shellcheck`、`actionlint` 以及单元测试与真实 Docker 端到端集成测试 |

## 快速使用步骤

### 1. 运行打包工作流
1. 点击仓库顶部的 **Actions**（如果是 Fork 的仓库，请先启用 Actions）。
2. 选择 **🐳 Build Docker Image Tar (Release / Artifact)** → **Run workflow**。
3. 输入镜像名（默认使用 `latest`，多个可用英文/中文逗号、换行分隔，或填写 `file:examples/docker-compose.yml`），选择目标平台、压缩格式与输出方式（`release` 或 `artifact`）。
4. 运行完成后，在 Release 页面或 Actions Summary 中复制对应命令导入离线镜像。

### 2. 导入离线镜像

```bash
# 常规导入（.tar.gz / .tar / 新版 Docker .tar.zst）
docker load -i alpine_latest-amd64.tar.gz

# 旧版 Docker 导入 .tar.zst
zstd -dc alpine_latest-amd64.tar.zst | docker load

# 分卷镜像（超过 1900 MiB 自动分卷）一步流式导入
cat xxx-amd64.tar.gz.part* | docker load

# 如需校验后再导入：
cat xxx-amd64.tar.gz.part* > xxx-amd64.tar.gz
echo "<SHA256>  xxx-amd64.tar.gz" | sha256sum -c -
docker load -i xxx-amd64.tar.gz
```

### 3. 可选 Secrets 配置

在 **Settings → Secrets and variables → Actions** 中按需添加（不配置也可直接拉取公开镜像或同步到 GHCR）：

| Secret 名称 | 适用工作流 | 说明 |
| --- | --- | --- |
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | Build / Sync / Dockerfile | 拉取私有镜像或避免 Docker Hub 匿名限流 |
| `DOCKER_REGISTRY` | Build / Sync / Dockerfile | 源仓库地址（默认 `docker.io`，也支持配置为 Repository Variable） |
| `TARGET_REGISTRY` | Sync（`custom` 模式） | 目标仓库域名（如 `registry.cn-hangzhou.aliyuncs.com`） |
| `TARGET_NAMESPACE` | Sync（`custom` 模式） | 目标命名空间（可被工作流输入覆盖） |
| `TARGET_USERNAME` / `TARGET_PASSWORD` | Sync（`custom` 模式） | 目标仓库登录凭据 |

## 致谢与协议

本项目基于 [wukongdaily/DockerTarBuilder](https://github.com/wukongdaily/DockerTarBuilder) Fork 并在 v2 中进行了全面现代化重构与功能扩展。遵循 [GNU General Public License v3.0](LICENSE) 协议开源。
