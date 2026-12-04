#!/usr/bin/env bash
# 本地拉取 + 还原原镜像 tag
#
# 用法:
#   ./pull.sh <ACR仓库名> <ACR tag>
#   例: ./pull.sh mysql docker.io-elestio-9.7.4.1
#      → docker pull  <ACR>/<ns>/mysql:docker.io-elestio-9.7.4.1
#      → docker tag  .../mysql:docker.io-elestio-9.7.4.1 docker.io/elestio/mysql:9.7.4.1
#
# 判定规则: tag 以 namespaces.conf 中某前缀开头 → 剥前缀还原为完整源引用；
#          无任一前缀命中 → 本就无前缀（如 9.7.4.1），只拉取不重打 tag。
# 前提: 已 docker login 阿里云 ACR；ACR 仓库名 == 源 repo 名（当前约定）。
set -euo pipefail

CONF="$(cd "$(dirname "$0")" && pwd)/namespaces.conf"
ACR_REGISTRY="registry.cn-hangzhou.aliyuncs.com" # ← 改成你的地域
ACR_NAMESPACE="my-namespace"                      # ← 改成你的命名空间

if [ $# -ne 2 ]; then
  echo "用法: $0 <ACR仓库名> <ACR tag>"
  echo "示例: $0 mysql docker.io-elestio-9.7.4.1"
  exit 1
fi
repo="$1"
atag="$2"

# 最长前缀匹配（防 namespace 含 - 时误剥）
matched=""
src_prefix=""
while read -r pfx src; do
  [[ -z "$pfx" || "$pfx" == \#* ]] && continue
  if [[ "$atag" == "$pfx-"* && ${#pfx} -gt ${#matched} ]]; then
    matched="$pfx"
    src_prefix="$src"
  fi
done < "$CONF"

full_acr="$ACR_REGISTRY/$ACR_NAMESPACE/$repo:$atag"
echo "==> docker pull $full_acr"
docker pull "$full_acr"

if [ -n "$matched" ]; then
  tag="${atag#"$matched"-}"
  retag="$src_prefix/$repo:$tag"
  echo "==> 命中前缀 [$matched] → 还原为 $retag"
  docker tag "$full_acr" "$retag"
  echo "完成: $retag"
else
  echo "==> tag 无已注册前缀，按原 tag 使用: $repo:$atag"
fi