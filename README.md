# image-sync

将 Docker 镜像从任意源 registry 同步到阿里云 ACR，并在本地一键拉取还原为原镜像名。解决"本地无法直连 Docker Hub（拉取失败/极慢）"的场景：**GitHub Actions 负责海外拉取，阿里云 ACR 负责国内存储，本地以国内速度取用**。

```
Docker Hub / GHCR / Quay / 任意 registry
        │  GitHub Actions（海外网络，skopeo 流式复制，多架构保真）
        ▼
阿里云 ACR（国内访问快）
        │  ./tool.sh pull（本地，自动还原原 tag）
        ▼
docker pull / docker run <原镜像名>
```

## 功能特性

- **多源多架构**：任意 registry、`skopeo copy -a` 完整保留 manifest list（amd64 + arm64）
- **清单即代码**：镜像清单集中在 [images.txt](images.txt)，每行一个源镜像标识，目标地址自动推导
- **应急快路径**：`--arch` 单架构同步推**影子 tag**，主 tag 永远全架构保真（详见 [ANALYSIS.md §5.5](docs/ANALYSIS.md)）
- **自动还原**：本地拉取后自动打回原镜像 tag（`docker tag` 还原，内容 digest 一致）
- **幂等增量**：已同步的层自动跳过，重复同步近乎零成本
- **配置单一来源**：非敏感配置集中 [config.env](config.env)，工具与 CI 共读

## 目录结构

```
├── .github/workflows/sync-image.yaml   # 同步引擎（GitHub Actions + skopeo）
├── images.txt                          # 镜像清单（唯一数据源，单列源标识）
├── config.env                          # 非敏感配置（严禁放密码）
├── tool.sh                             # 本地工具：sync / pull
└── docs/
    ├── ANALYSIS.md                     # 方案分析（含定稿决策记录）
    └── PRD.md                          # 需求文档
```

## 快速上手

### 前置条件

**本机准备**（下述命令与 `tool.sh` 的前提，与 tool.sh 头部依赖声明一致）：

- **[gh](https://cli.github.com/)（GitHub CLI）**：第 2 步的 `gh secret set`、`sync`、以及 `pull` 遇到 ACR 缺货时的"先同步再拉取"，都靠它调用 GitHub。安装后执行 `gh auth login`（需能访问本仓库，私有仓库需 `repo` 权限）。仅当 ACR 已含全部所需标签时，纯 `pull` 才用不到 gh
- **docker**：`pull` 拉取与 `docker tag` 还原必需；并对你的 ACR 实例执行 `docker login`（凭证严禁写入仓库文件，见[配置说明](#配置说明)）

**仓库与远端准备**：

1. 本仓库推到 GitHub（公开/私有均可）
2. 配置 GitHub Secrets（4 个）：

   | Secret | 说明 |
   |---|---|
   | `ACR_USERNAME` | 阿里云账号全名 或 RAM 子账号名（推荐 RAM，最小权限 `AliyunContainerRegistryFullAccess`） |
   | `ACR_PASSWORD` | **ACR Registry 登录密码**（容器镜像服务 → 访问凭证，不是阿里云登录密码） |
   | `DH_USER` / `DH_PASSWORD` | 可选，Docker Hub 账号（匿名拉取有限流，登录额度更高） |

   ```bash
   gh secret set ACR_USERNAME -R sun-crest/image-sync   # 交互式输入（需已装 gh；或改用网页 Settings → Secrets 手动添加）
   gh secret set ACR_PASSWORD -R sun-crest/image-sync
   ```

3. 修改 [config.env](config.env)：`ACR_REGISTRY`（你的 ACR 实例域名）、`ACR_NAMESPACE`（命名空间）
4. **在 ACR 控制台预创建目标仓库**（个人版不支持 push 自动创建；仓库名 = 源 repo 名，如 `mysql`）

### 使用

```bash
# 同步：默认全架构 → 主 tag
./tool.sh sync mysql:9.7.4.1             # 单个
./tool.sh sync                           # 全部（以本地 images.txt 为准，编辑即生效：注释、增删镜像后直接同步）

# 应急：只同步 amd64 → 影子 tag（<主tag>-amd64），不碰主 tag
./tool.sh sync --arch amd64 mysql:9.7.4.1

# 拉取 + 还原（ACR 缺货时自动先同步再拉取）
./tool.sh pull mysql:9.7.4.1
./tool.sh pull -p mysql:9.7.4.1          # -p: 还原后移除 ACR 标签（仅去标签不删层）
./tool.sh pull --arch amd64 mysql:9.7.4.1 # 应急：拉影子 tag，还原名不变
./tool.sh pull                           # 全部清单
```

也可在 Actions 页面手动触发：`custom_src` 填镜像标识或完整清单（多行），留空则同步所选分支（默认默认分支）的 images.txt；`custom_arch` 填架构走应急影子 tag。

**CLI 触发随当前分支**：`./tool.sh sync`/`pull` 在哪个 git 分支执行，就 dispatch 到该分支——GitHub 加载该分支上的 workflow 定义（含未合入默认分支的改动），同步逻辑与 `images.txt` 也取该分支的代码。分支需先 `git push` 到远程（dispatch 按远程 ref 解析，未推送的本地分支会报错提示）。

### 清单格式

`images.txt` 每行一个源镜像标识，支持 docker 引用省略写法：

```
mysql:9.7.4.1                # = docker.io/library/mysql:9.7.4.1（官方）
elestio/mysql:9.7.4.1        # = docker.io 用户镜像
ghco.io/xxx/mysql:9.7.4      # 显式 registry
```

## 命名规范（定稿）

目标 tag 全息前缀、零例外：**目标 tag = `<registry>-<namespace>-<原tag>`**

| 源 | ACR 目标（仓库 `mysql` 内） |
|---|---|
| `mysql:9.7.4.1` | `docker.io-library-9.7.4.1` |
| `elestio/mysql:9.7.4.1` | `docker.io-elestio-9.7.4.1` |
| `ghco.io/xxx/mysql:9.7.4` | `ghco.io-xxx-9.7.4` |

不同源的同名 repo 互不冲突（前缀隔离）；`docker.io/library` 无裸名特权。推导规则内建于 tool.sh 与 workflow（两处独立实现，注释互指）。

## 配置说明

| 配置 | 位置 | 敏感 |
|---|---|---|
| `ACR_REGISTRY` / `ACR_NAMESPACE` | config.env（工具与 CI 共读） | 否 |
| `PULL_PRUNE_ACR` | config.env（`-p` 参数优先） | 否 |
| ACR / Docker Hub 凭证 | GitHub Secrets + 本地 `docker login` | **是**（严禁入仓库文件） |

## 常见问题

- **`invalid username/password`**：`ACR_PASSWORD` 应为「访问凭证」页的 Registry 登录密码，不是阿里云登录密码；用户名填账号全名或 RAM 名，不是命名空间名
- **`repository not found` / `denied`**：ACR 目标仓库还没在控制台创建
- **Docker Hub 匿名限流**（`429`/`toomanyrequests`）：配置 `DH_USER`/`DH_PASSWORD` 并重跑
- **`gh: 未找到命令`**：本机未装 GitHub CLI。`sync` 与 `pull` 的缺货分支会先触发同步，需要安装 `gh` 并 `gh auth login`（见[前置条件·本机准备](#前置条件)）
- **定时同步**：评审结论不实施（无自动消费者、升级是人的决策、手动成本极低），保持手动触发；详见 [docs/ANALYSIS.md §5.4](docs/ANALYSIS.md)

## 文档索引

- [ANALYSIS.md](docs/ANALYSIS.md) — 方案设计与定稿决策（命名规范 §4.4、架构策略 §5.5、增量方案 §5.4 评审结论）
- [PRD.md](docs/PRD.md) — 需求规格与验收标准