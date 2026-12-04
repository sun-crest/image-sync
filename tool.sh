#!/usr/bin/env bash
# 镜像工具：同步 / 拉取（含还原原名称）
#
# 用法:
#   ./tool.sh sync [--arch <架构>] [镜像...]   # 默认全架构 → 主 tag；--arch 应急单架构 → 影子 tag
#   ./tool.sh pull [-p|--prune-acr] [--arch <架构>] [镜像...]
#                                 # -p: 还原成功后移除 ACR 标签（仅去标签不删层，无损）
#                                 #     优先级: -p 参数 > 环境变量 PULL_PRUNE_ACR > config.env
#                                 # --arch: 应急模式，拉影子 tag（<主tag>-<架构>），还原名不变
#                                 # sync 无参: 以本地 images.txt 为准（编辑即生效）——
#                                 #   过滤注释后作为显式清单传入 workflow 逐行同步
#                                 # 注意: 不用 -a（docker/skopeo 语义是 --all 全架构，避免混淆）
#
# sync: 触发 GitHub Actions (gh workflow run) 执行 源 registry → 阿里云 ACR
# pull: 先检查 ACR 是否有该镜像:
#        有  → docker pull + docker tag 还原为源标识
#        无  → 先自动 sync（触发 workflow 并等待完成），再 pull + 还原
#
# 依赖: docker、gh（已 gh auth login）、已在仓库目录内、已 docker login 阿里云 ACR
# 配置: 非敏感配置在 config.env（严禁放密码）；敏感凭证走 docker login / gh auth
set -euo pipefail

# 加载非敏感配置（registry / namespace 等）
CONF="$(cd "$(dirname "$0")" && pwd)/config.env"
if [ ! -f "$CONF" ]; then
  echo "缺少配置文件: $CONF（仓库中应包含 config.env 模板）" >&2
  exit 1
fi
# 命令行环境变量优先于 config.env（支持临时开关，如 PULL_PRUNE_ACR=1）
# 注意: 必须先记录再 source（source 会用 config.env 的值覆盖同名变量）
_PULL_PRUNE_ACR_CLI="${PULL_PRUNE_ACR:-}"
set -a; source "$CONF"; set +a
: "${ACR_REGISTRY:?config.env 中缺少 ACR_REGISTRY}"
: "${ACR_NAMESPACE:?config.env 中缺少 ACR_NAMESPACE}"
if [ -n "$_PULL_PRUNE_ACR_CLI" ]; then
  PULL_PRUNE_ACR="$_PULL_PRUNE_ACR_CLI"
  export PULL_PRUNE_ACR
fi

LIST="$(cd "$(dirname "$0")" && pwd)/images.txt"

# 解析镜像标识 → 全局: SRC_REPO ACR_IMAGE（规则与 workflow 内置实现保持一致）
#  * 无 /          → docker.io/library/<repo>
#  * 首段无 . :    → docker.io/<其余>
#  * 首段含 . :    → <首段>/<其余>（registry 显式）
# 目标: 仓库名 = 源 repo；tag = <registry(冒号换-)>-<namespace>-<原tag>
parse_ref() {
  local ref="$1" first rest
  if [[ "$ref" == *":"* ]]; then TAG="${ref##*:}"; ref="${ref%:*}"; else TAG="latest"; fi
  first="${ref%%/*}"
  if [[ "$ref" != *"/"* ]]; then
    SRC_REPO="$ref"; local pfx="docker.io-library"
  elif [[ "$first" == *"."* || "$first" == *":"* || "$first" == "localhost" ]]; then
    rest="${ref#*/}"; SRC_REPO="${rest##*/}"
    pfx="${first//:/-}-${rest%/*}"
  else
    SRC_REPO="${ref##*/}"
    pfx="docker.io-${ref%/*}"
  fi
  if [[ "$SRC_REPO" == *"/"* ]]; then
    echo "跳过: repo 含斜杠（$SRC_REPO），ACR 个人版无法映射" >&2; return 1
  fi
  ACR_IMAGE="$ACR_REGISTRY/$ACR_NAMESPACE/$SRC_REPO:$pfx-$TAG"
}

resolve_refs() { # 参数优先，否则读清单
  if [ $# -gt 0 ]; then printf '%s\n' "$@"; else cat "$LIST"; fi
}

# 注释过滤（与 workflow 内置规则一致）: trim 行首尾空白（同 bash read 的 IFS 行为），
# 再跳过空行与 # 开头行；不支持行内注释（workflow 亦不支持，勿用）
filter_list() {
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -vE '^(#|$)' || true
}

# 触发一次 workflow run，返回新 run 的 ID
# 传非空（单行镜像 或 多行显式清单）= 经 custom_src 传入（workflow 逐行循环同步）
# 传空串 = 不带 custom_src（workflow 读所选分支的 images.txt，留给页面手动触发）
# arch 非空 = 应急单架构（workflow 推影子 tag）
# 随当前分支触发: 带 --ref <当前分支>——GitHub 按事件关联 ref 加载 workflow 定义，
#   且 checkout 该分支代码/清单（"在哪个分支执行 ./tool.sh 就同步哪个分支的逻辑"，
#   含分支上未合入默认分支的 workflow 改动，如失败跳过逻辑的开发验证）
# 前提: 分支已 push 到远程（dispatch 按远程 ref 解析）；未推送或 detached HEAD → 友好报错
# 注: local_txt 传多行时是单个参数（值内换行），gh 原样上传，无需逐行触发
# 注意: gh 2.45+ 的 workflow run 成功后静默（不再输出 ✓/run URL，旧版会输出），
#       run ID 改由触发后查询 run 列表取得（见实现；触发前先记录最新 ID 用于辨认新 run）
trigger_run() {
  local ref="$1" arch="$2" out id before i branch
  # 定位当前分支 + 预检远程存在（gh dispatch 按远程 ref 解析，分支必须已 push）
  branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [ -z "$branch" ] || [ "$branch" = "HEAD" ]; then
    echo "无法确定当前分支（可能处于 detached HEAD）: 请先切换回 git 分支（git checkout <branch>）" >&2
    return 1
  fi
  if ! git ls-remote --heads origin "$branch" 2>/dev/null | grep -q "refs/heads/$branch$"; then
    echo "分支 $branch 尚未推送到远程 origin/$branch（或远程不可达）: 请先 git push -u origin $branch" >&2
    return 1
  fi
  # 触发前记录当前最新 run ID，用于事后辨认"本次新创建"的那一次
  #（flow: 触发 → 轮询 run 列表直到出现比 before 更新的 workflow_dispatch run）
  before="$(gh run list --workflow sync-image.yaml --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)"
  if [ -n "$ref" ]; then
    if [ -n "$arch" ]; then
      out="$(gh workflow run sync-image.yaml --ref "$branch" -f custom_src="$ref" -f custom_arch="$arch" 2>&1)" || { echo "$out" >&2; return 1; }
    else
      out="$(gh workflow run sync-image.yaml --ref "$branch" -f custom_src="$ref" 2>&1)" || { echo "$out" >&2; return 1; }
    fi
  else
    out="$(gh workflow run sync-image.yaml --ref "$branch" 2>&1)" || { echo "$out" >&2; return 1; }
  fi
  # gh 2.45+ 触发后无任何输出，轮询定位新 run（一般 1~2 秒内出现在列表）
  for i in $(seq 1 10); do
    id="$(gh run list --workflow sync-image.yaml --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)"
    if [ -n "$id" ] && [ "$id" != "$before" ]; then
      echo "$id"
      return 0
    fi
    sleep 1
  done
  echo "未能定位新 run: 触发后 10 秒内未见新的 workflow_dispatch（触发前最新: ${before:-无}）" >&2
  return 1
}

# 通用参数预扫描: --arch <架构> | 位置参数入 refs
scan_args() {
  arch=""
  refs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --arch) [ $# -ge 2 ] || { echo "--arch 需要值" >&2; return 1; }; arch="$2"; shift 2 ;;
      --arch=*) arch="${1#*=}"; shift ;;
      -p|--prune-acr) prune=1; shift ;;
      -*) echo "未知参数: $1（支持 --arch <架构>）" >&2; return 1 ;;
      *) refs+=("$1"); shift ;;
    esac
  done
}

cmd_sync() {
  local ref="" id="" arch="" prune=""
  local -a refs ids
  scan_args "$@" || return 1
  if [ -n "$arch" ]; then
    echo "==> 应急模式: 单架构 [$arch] → 影子 tag（不碰主 tag；确认可用后请全架构同步恢复）"
  else
    echo "==> 全架构同步 → 主 tag（保真）"
  fi
  if [ ${#refs[@]} -eq 0 ]; then
    # 无参: 以本地 images.txt 为准（编辑即生效）——过滤注释后拼接为显式清单传入
    # workflow 逐行同步，不依赖云端默认分支清单（本地所见即 CI 所同步）
    local -a full_list
    mapfile -t full_list < <(filter_list < "$LIST")
    if [ ${#full_list[@]} -eq 0 ]; then
      echo "==> 本地清单为空（images.txt 无有效行，可能全部被注释）: 未触发" >&2
      return 1
    fi
    echo "==> 以本地清单为准（${#full_list[@]} 个镜像）:"
    printf '    %s\n' "${full_list[@]}"
    local_txt="$(printf '%s\n' "${full_list[@]}")"
    id="$(trigger_run "$local_txt" "$arch")" && ids+=("$id") || true
  else
    while read -r ref; do
      [[ -z "$ref" || "$ref" == \#* ]] && continue
      if parse_ref "$ref"; then
        echo "==> 触发同步: $ref → $ACR_IMAGE${arch:+-$arch}"
        id="$(trigger_run "$ref" "$arch")" && ids+=("$id") || echo "跳过 $ref" >&2
      fi
    done < <(resolve_refs "${refs[@]}")
  fi
  for id in "${ids[@]}"; do
    echo "==> 等待 run $id 完成..."
    gh run watch "$id" --exit-status || return 1
  done
  if [ -n "$arch" ]; then
    echo "==> 提示: 影子 tag 仅为应急（主 tag 未完整），请尽快无参执行全架构同步恢复主 tag"
  fi
}

cmd_pull() {
  local ref="" id="" arch="" prune=""
  local -a refs
  scan_args "$@" || return 1
  [ "$prune" = "1" ] && PULL_PRUNE_ACR=1
  while read -r ref; do
    [[ -z "$ref" || "$ref" == \#* ]] && continue
    if ! parse_ref "$ref"; then continue; fi
    if [ -n "$arch" ]; then
      ACR_IMAGE="$ACR_IMAGE-$arch" # 影子 tag: <主tag>-<arch>
      echo "==> 应急模式: 目标为影子 tag $ACR_IMAGE"
    fi
    if docker manifest inspect "$ACR_IMAGE" >/dev/null 2>&1; then
      echo "==> ACR 已有: $ACR_IMAGE，直接拉取"
    else
      echo "==> ACR 缺少 $ref，先触发同步..."
      id="$(trigger_run "$ref" "$arch")" || { echo "同步触发失败，跳过 $ref" >&2; continue; }
      gh run watch "$id" --exit-status || { echo "同步失败，跳过 $ref" >&2; continue; }
    fi
    docker pull "$ACR_IMAGE"
    docker tag "$ACR_IMAGE" "$ref"
    echo "==> 已还原: $ref"
    if [ "${PULL_PRUNE_ACR:-0}" = "1" ]; then
      docker rmi "$ACR_IMAGE" >/dev/null
      echo "==> PULL_PRUNE_ACR=1: 已移除 ACR 标签（层被 $ref 引用，无损）"
    fi
  done < <(resolve_refs "${refs[@]}")
}

case "${1:-}" in
  sync) shift; cmd_sync "$@" ;;
  pull) shift; cmd_pull "$@" ;;
  *) echo "用法: $0 sync|pull [镜像...]"; exit 1 ;;
esac