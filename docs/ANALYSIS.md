# 镜像同步方案分析：GitHub Actions → 阿里云 ACR

> 更新日期：2026-12-04
> 仓库：https://github.com/sun-crest/image-sync

---

## 1. 背景与整体目标

**背景**：本地环境无法直连 Docker Hub（拉取失败或极慢），导致常规 `docker pull` 工作流不可用。

**整体目标**：搭建一条"海外拉取、国内取用"的镜像中转链路：

```
Docker Hub / 任意源 registry
        │  GitHub Actions（海外网络，拉取快）
        ▼
阿里云 ACR（registry.cn-*.aliyuncs.com，国内访问快）
        │  本地 docker pull
        ▼
本地直接用（国内带宽，速度快）
```

**核心价值**：把"慢的那一跳"（源 → 本地）替换为"GitHub 海外拉取 + 国内访问阿里云"两段快速链路。

---

## 2. 现有功能盘点

### 2.1 当前架构（sync-image.yaml）

| 层 | 内容 | 说明 |
|---|---|---|
| 触发 | `workflow_dispatch` 手动 + `schedule` 每日定时 | 三种手动模式：内置清单 / 单仓库全 tag / 单 tag 复制 |
| 引擎 | `ikrong/docker-sync-action`（skopeo 流式复制） | 多架构保留（`-a`）、镜像不落盘、`sync` 模式支持整仓全 tag |
| 防抖 | `concurrency` | 定时任务与手动任务不会重叠运行 |
| 凭证 | 4 个 Secrets | `ACR_USERNAME` / `ACR_PASSWORD`（必须）+ `DH_USER` / `DH_PASSWORD`（可选，提升 Docker Hub 限流额度） |
| 清单 | `images.txt` | **仅为草稿参考；实际生效的清单写死在 workflow 的 `sync:` 块里** |

### 2.2 三种使用模式

| 模式 | 触发方式 | 行为 |
|---|---|---|
| 内置清单 | 定时任务，或手动留空输入 | 同步清单中的仓库（全部 tag，多架构保留），源固定为 docker.io |
| 单仓库同步 | 手动填 `source_repo` + `destination_namespace` | 同步单个仓库全部 tag，源固定为 docker.io |
| 单 tag 复制 | 手动填 `copy_src` + `copy_dst` | 复制单个镜像，可重命名目标 |

### 2.3 现有设计的局限

1. **清单维护繁琐**：GitHub Actions 的 `with:` 参数无法读取仓库文件/环境变量，清单被迫硬编码在 workflow 里。每新增一个镜像 = 改 yaml + push，`images.txt` 形同虚设。
2. **单一源限制**：`docker-sync-action` 的 `source` 是固定输入，一次运行只能从一个 registry 拉取，无法做多源同步。
3. **无重试机制**：失败即退出（`::error::` 后 exit 1），受 Docker Hub 限流影响时需手动重跑。

---

## 3. 约束条件（方案设计的边界）

| # | 约束 | 影响 |
|---|---|---|
| 1 | ACR **个人版**：免费，但仓库路径只能一层命名空间 `registry.cn-x/<namespace>/<repo>` | 无法用路径层级区分镜像来源 |
| 2 | **repo 名不能带斜杠** | `ghcr.io/myorg/nginx` 这类源 repo 必须变形 |
| 3 | **不支持 push 自动创建仓库** | 目标仓库必须先在阿里云控制台手动创建 |
| 4 | 镜像多为多架构（官方镜像均为 manifest list） | 必须用 skopeo `-a`（docker pull 方案只同步单平台） |
| 5 | 可能存在超大镜像（>14GB） | 不能落盘（private 版 runner 磁盘 14GB） |
| 6 | 需要定时 + 手动双触发 | schedule 只在默认分支生效 |
| 7 | Docker Hub 匿名限流（100 次/6h/IP，GitHub 出口 IP 为共享池） | 需支持携带源 registry 凭证 |

---

## 4. 核心问题：同名镜像、不同镜像源

### 4.1 问题的本质

镜像身份是三元组 **`(registry, repo, tag)`**，而同步到 ACR 后落点只有两元组 **`(namespace, repo) + tag`**——三元到二元的映射必然碰撞：

```
docker.io/nginx          → myns/nginx    ← 冲突！
ghcr.io/myorg/nginx      → myns/nginx    ← 冲突！后 push 的覆盖先 push 的
```

**后果**：
- 相同 tag 的 manifest 被后同步的源覆盖
- 不同 tag 在同一个 ACR 仓库里混杂，无法区分来源
- 拉取后分不清镜像来自哪个源

**隐藏坑**：源 repo 自带 `/`（如 `ghcr.io/myorg/nginx`）无法直接作为 ACR repo 名，必须做字符变换。

### 4.2 方案对比

| 方案 | 做法 | 评价 |
|---|---|---|
| **A. 目标名加源前缀映射** ✅ | 目标仓库名 = `<源简称>_<repo>`，如 `dh-nginx`、`gh-myorg-nginx` | **个人版唯一现实解**：映射显式、人可读、来源可溯。代价是命名规则需要自己维护 |
| B. 每源一个 action step | workflow 里为每个源写死一段 `uses:` 步骤 | 源固定 1~2 个时可行；每加一个源改一次 yaml，不可扩展 |
| C. 升级 ACR 企业版 | 每个源一个命名空间，天然隔离 | 企业版付费，但**从根上解决**，最省心 |
| D. digest/哈希命名 | 目标 repo 用内容摘要命名 | 机器可判重、人不可读，拉取不便，不推荐 |

### 4.3 必须知道的组合坑

skopeo 的 **`sync`（整仓全 tag）模式不能改名目标仓库**（目标 repo 名强制沿用源）；只有 **`copy` 模式可以改名**。

> 因此"同名不同源 + 改名映射"必须用 `copy` 逐 tag 同步；整仓全 tag 需求与改名互斥，二者只能选其一。

### 4.4 命名规范（定稿 v1）

经多轮评审定稿，**全局无例外**：

> **目标 tag = `<registry>-<namespace>-<原tag>`；`docker.io/library` 同样带前缀，无裸名特权。**

- registry 中 `.` 保留、`:` 换 `-`（tag 合法字符 `[A-Za-z0-9._-]`）
- 目标 ACR 仓库名 = 源 repo 名（当前场景无斜杠，1:1）
- 示例（全部进 ACR 仓库 `mysql`）：

| 源 | 目标 tag |
|---|---|
| `docker.io/library/mysql:9.7.4.1` | `docker.io-library-9.7.4.1` |
| `docker.io/library/mysql:9.7.4.1-oraclelinux9` | `docker.io-library-9.7.4.1-oraclelinux9` |
| `docker.io/elestio/mysql:9.7.4.1` | `docker.io-elestio-9.7.4.1` |
| `docker.io/cimg/mysql:9.7.4` | `docker.io-cimg-9.7.4` |
| `ghco.io/xxx/mysql:9.7.4` | `ghco.io-xxx-9.7.4` |

- 前缀白名单维护在 `namespaces.conf`（两列：tag 前缀 / 源完整引用前缀），同步侧校验 + 本地还原共用
- 还原规则：tag 命中某前缀（最长匹配）→ 剥前缀 + 拼回完整源引用；无命中 → 不还原（保持原样）
- 演进记录：曾考虑"library 裸名特权"（docker 语法默认）与"docker.io 省 registry"，最终为机制免检、零例外选择全息统一
- **演进（2026-12-04）**：images.txt 简化为**单列源镜像标识**，目标（ACR 仓库名 + 全息 tag 前缀）由解析逻辑**自动推导**（`tool.sh` 与 workflow 内置同一规则，docker 引用语义解析）；原人工维护的 `namespaces.conf` 白名单取消（校验职责被推导逻辑吸收）；还原 = `docker tag <ACR镜像> <源标识>` 直接完成，无需剥前缀

---

## 5. 推荐方案：自写 skopeo 循环 + 双文件清单

采用方案 A（源前缀映射），并顺带解决 §2.3 的三个历史局限——`with:` 限制天然不存在于 shell 步骤中。

### 5.1 清单格式（images.txt 单列，唯一数据源）

```
# 每行: <源镜像标识 xxx:tag>（支持 docker 省略写法）
mysql:9.7.4.1
mysql:9.7.4.1-oraclelinux9
elestio/mysql:9.7.4.1
cimg/mysql:9.7.4
ghco.io/xxx/mysql:9.7.4
```

目标由解析逻辑自动推导（人工零字段）：ACR 仓库名 = 源 repo 名；目标 tag = `<registry>-<namespace>-<原tag>`。

- `sync`（`./tool.sh sync` 或 Actions 手动触发）：源 → ACR（GitHub Actions 上执行，海外网络；本地无法直连源不受影响）
- `pull`（`./tool.sh pull`）：本地从 ACR 拉取并还原为源标识（`docker tag`）；**ACR 缺货时自动先 sync 再拉取**

### 5.2 实现

- 配置：[config.env](../config.env) — **非敏感配置单一来源**（ACR_REGISTRY / ACR_NAMESPACE），tool.sh 与 workflow 共同 `source`；敏感凭证只在 GitHub Secrets 与本地 docker login，仓库内零凭证
- 同步引擎：[.github/workflows/sync-image.yaml](../.github/workflows/sync-image.yaml) — `skopeo copy -a --retry-times 3` 逐条执行，内联解析函数（与 tool.sh 规则一致，两处独立实现、注释互相指向）；多源登录、手动触发（custom_src 留空 = 全量清单）
- 本地工具：[tool.sh](../tool.sh) — `sync` / `pull` 双命令；`pull` 缺货时自动 `gh workflow run` 触发同步并 `gh run watch` 等待，再拉取还原；`docker manifest inspect` 做 ACR 存在性检查

### 5.3 相对现有方案的增益

| 能力 | 现有方案（docker-sync-action） | 新方案（自写 skopeo 循环） |
|---|---|---|
| 多源 registry | ❌ 单源 | ✅ 任意多个，每个源独立凭证 |
| 清单文件直接生效 | ❌ 需改 yaml | ✅ 改 images.txt 即生效 |
| 重试机制 | ❌ 无 | ✅ `--retry-times 3` |
| 同名镜像区分 | ❌ 冲突覆盖 | ✅ 全息 tag 前缀（§4.4） |
| 定时 / 手动 / 防并发 | ✅ 保留 | 手动 / 防并发 ✅；定时 ⏸ 待定（见 §5.4） |

### 5.5 架构同步策略（定稿）

**规则：主 tag 永远全架构；应急单架构走影子 tag，任何路径不污染主 tag。**

| 模式 | 命令 | 落点 | 语义 |
|---|---|---|---|
| 默认 | `./tool.sh sync <镜像>` | **主 tag**（`skopeo copy -a`） | 全架构保真、digest 稳定 |
| 应急 | `./tool.sh sync --arch amd64 <镜像>` | **影子 tag**（`<主tag>-<arch>`，`--override-arch`） | 单架构快速可用，主 tag 不动 |

**关键性质**：
- 影子 tag 与主 tag **层共享**（内容寻址）→ 影子 tag 存储占用≈0，常驻无害、无需清理机制
- 应急拉取的 amd64 内容与主 tag 恢复后**逐字节一致**（同一上游 digest）→ 恢复后无需重拉
- 架构参数不用 `-a` 短名（docker/skopeo 语义是 `--all` 全架构，避免混淆）

**生命周期**：应急同步（`--arch`）→ 应急拉取（`pull --arch`，还原名不变）→ 全架构恢复（无参 sync 一次，层幂等几乎零传输）→ 影子 tag 可留可删。

**边界**：影子 tag 命名 `<全息tag>-<arch>` 与上游真实 tag 撞车概率极低（上游不会发布带架构后缀的版本 tag），记为已知约定。

### 5.4 增量同步方案（讨论中 · 暂缓实施）

**需求**：以清单中某个精确 tag（如 `9.7.4.1`）为基准，自动增量同步"该 tag 发布之后"的所有新版本 tag（如 9.8、9.9、10.0.1、10.2…），避免人工逐 tag 登记。

**关键决策：采用「版本号比较」而非「发布时间比较」**

| 路径 | 做法 | 结论 |
|---|---|---|
| 时间路径 | 调 registry API 的 tag 发布时间（Docker Hub 的 `tag_last_pushed` 字段） | ❌ Docker Hub 专有字段，ghco.io / quay 等跨源 API 无此能力；实现脆 |
| 版本路径 ✅ | `skopeo list-tags`（所有标准 registry 通用）→ 提取数字版本段 → `sort -V` 版本比较 > 基准 | ✅ 规则确定、跨源通用、可测试 |

用户例子（9.8、9.9、10、10.0.1、10.2）本质是「版本号 > 9.7.4.1」，`sort -V` 下 `10.0.1 > 9.9 > 9.7.4.1` 均正确。

**草案设计（未实施）**：images.txt 增加 `after` 模式行

```
docker.io/library/mysql   mysql   9.7.4.1   after
```

脚本流程：`skopeo list-tags` → 提取每个 tag 的数字段 `^[0-9]+(\.[0-9]+)*`（`v` 前缀可剥）→ `sort -V` 过滤版本 > 基准 → 逐 tag 套全息前缀 → `skopeo copy -a`；本轮新发现的 tag 打印到日志（所见即所得）。已同步 tag 由 registry 幂等跳过。

**边界规则**：

| tag 形态 | 例子 | 处理 |
|---|---|---|
| floating（无数字段） | `latest`、`innovation`、`release` | 排除（需要则单独立精确行） |
| 版本 ≤ 基准（含同版本变体） | `9.7`、`9.7.4.1-oraclelinux9` | 排除 |
| 版本 > 基准 | `9.7.4.2`、`9.8`、`10.0.1` | ✅ 同步 |

**已知局限**：
- 版本比较 ≠ 发布时间：上游"回退式发布"（先发 9.8、后补 9.7.5）会漏；mysql 增量发布模型无影响
- 版本线若写宽（基准选老），同步容量随之增长，需人工圈定版本线粒度（不可用作全版本）

**状态**：**待定**。定时任务已暂停（仅手动触发），待本方案定稿后恢复 schedule。

---

## 6. 落地清单

- [x] 改造 `sync-image.yaml`：自写 skopeo 循环 + 推导式解析（多源 / 多架构 / 重试 / 手动触发 + concurrency）
- [x] `images.txt` 单列源标识 + `tool.sh`（sync / pull 双命令，ACR 缺货自动先同步）；`namespaces.conf`、`pull.sh` 已并入删除
- [x] `config.env` 非敏感配置单一来源（tool.sh 与 workflow 共同 source，仓库内零凭证）
- [x] 命名规范定稿（§4.4）写入 PRD FR-4
- [ ] 为每个源补充 Secrets（如 `GHCR_TOKEN`）
- [ ] 在阿里云控制台预创建目标仓库（个人版不支持自动创建）
- [ ] 用 `./tool.sh pull mysql:9.7.4.1` 全链路验证（缺货 → 自动同步 → 拉取 → 还原）
- [ ] （待定）增量同步方案（§5.4）定稿后恢复定时任务 schedule

## 7. 演进方向

- 若迁移 **ACR 企业版**：切方案 C（每源一个命名空间），清单格式无需变化，隔离性更好
- 若未来有"整仓全 tag + 改名"需求：需在脚本中实现 tag 列表枚举（调用源 registry 的 tags API）后逐 tag copy，或用 skopeo sync 接受目标同名