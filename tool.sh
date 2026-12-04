#!/usr/bin/env bash
# 镜像工具：同步 / 拉取（含还原原名称）
#
# 用法:
#   ./tool.sh sync [镜像...]      # 无参 = images.txt 全部；有参 = 临时指定（与清单同格式）
#   ./tool.sh pull [镜像...]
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
set -a; source "$CONF"; set +a
: "${ACR_REGISTRY:?config.env 中缺少 ACR_REGISTRY}"
: "${ACR_NAMESPACE:?config.env 中缺少 ACR_NAMESPACE}"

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

cmd_sync() {
  local ref
  while read -r ref; do
    [[ -z "$ref" || "$ref" == \#* ]] && continue
    if parse_ref "$ref"; then
      echo "==> 触发同步: $ref → $ACR_IMAGE"
      gh workflow run sync-image.yaml -f custom_src="$ref"
    fi
  done < <(resolve_refs "$@")
  echo "==> 等待 GitHub Actions 完成..."
  gh run watch --exit-status
}

cmd_pull() {
  local ref
  while read -r ref; do
    [[ -z "$ref" || "$ref" == \#* ]] && continue
    if ! parse_ref "$ref"; then continue; fi
    if docker manifest inspect "$ACR_IMAGE" >/dev/null 2>&1; then
      echo "==> ACR 已有: $ACR_IMAGE，直接拉取"
    else
      echo "==> ACR 缺少 $ref，先触发同步..."
      gh workflow run sync-image.yaml -f custom_src="$ref"
      gh run watch --exit-status || { echo "同步失败，跳过 $ref" >&2; continue; }
    fi
    docker pull "$ACR_IMAGE"
    docker tag "$ACR_IMAGE" "$ref"
    echo "==> 已还原: $ref"
  done < <(resolve_refs "$@")
}

case "${1:-}" in
  sync) shift; cmd_sync "$@" ;;
  pull) shift; cmd_pull "$@" ;;
  *) echo "用法: $0 sync|pull [镜像...]"; exit 1 ;;
esac