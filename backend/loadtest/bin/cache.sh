#!/usr/bin/env bash
# 计费规则缓存操作：查看 / 预热 / 清空 / 改 TTL
#
#   ./cache.sh list           # 列出 share:feeRule:* 的 key
#   ./cache.sh warm           # 请求 id 1..RULE_COUNT，把缓存填好
#   ./cache.sh clear          # 删除全部规则缓存（含穿透空值标记）
#   ./cache.sh expire 5       # 把现有缓存 TTL 改成 5 秒（制造击穿/雪崩窗口）
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

PATTERN='share:feeRule:*'
RULE_COUNT="${RULE_COUNT:-5}"

# 排除 :lock 互斥锁 key，只保留规则缓存 key
keys() {
  redis_scan "$PATTERN" | grep -v ':lock$' || true
}

case "${1:-list}" in
  list)
    keys
    ;;
  warm)
    for id in $(seq 1 "$RULE_COUNT"); do
      curl -fsS "http://$HOST:$PORT/feeRule/getFeeRule/$id" >/dev/null
    done
    echo "已预热 $RULE_COUNT 条规则缓存"
    ;;
  clear)
    n=0
    while IFS= read -r key; do
      [ -n "$key" ] && redis DEL "$key" >/dev/null && n=$((n + 1))
    done < <(keys)
    echo "已清空计费规则缓存（$n 个 key）"
    ;;
  expire)
    ttl="${2:-5}"
    n=0
    while IFS= read -r key; do
      [ -n "$key" ] && redis EXPIRE "$key" "$ttl" >/dev/null && n=$((n + 1))
    done < <(keys)
    echo "已把 $n 个缓存 key 的 TTL 改为 ${ttl}s"
    ;;
  *)
    echo "用法: $0 <list|warm|clear|expire [ttl]>"
    exit 1
    ;;
esac
