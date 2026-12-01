#!/usr/bin/env bash
# 压测前自检：JMeter / share-rule / 计费规则数据 / Redis
# 任何一项 [FAIL] 都不要开始压，否则数据没意义
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

FAIL=0
ok()  { echo "  [OK]   $*"; }
bad() { echo "  [FAIL] $*"; FAIL=1; }

echo "1) JMeter"
if command -v "$JMETER_BIN" >/dev/null 2>&1; then
  # jmeter -v 的版本号藏在 ASCII art 最后一行，先过滤掉 WARN 日志
  ver="$("$JMETER_BIN" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | tail -1)"
  ok "JMeter ${ver:-unknown} ($JMETER_BIN)"
else
  bad "找不到 $JMETER_BIN，请设置 JMETER_HOME 并加入 PATH"
fi

echo "2) share-rule 服务 http://$HOST:$PORT"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
  "http://$HOST:$PORT/feeRule/getFeeRule/1" || true)"
if [ "$code" = "200" ]; then
  ok "可访问 (HTTP $code)"
else
  bad "不可访问 (HTTP ${code:-无响应})，先启动 share-rule"
fi

echo "3) 计费规则数据"
resp="$(curl -s --max-time 5 "http://$HOST:$PORT/feeRule/getFeeRule/1" || true)"
if echo "$resp" | grep -q '"code":200' && echo "$resp" | grep -q '"data":{'; then
  ok "id=1 的规则已导入"
else
  bad "id=1 的规则不存在，先执行 loadtest/data/fixture.sql"
  echo "         返回: $resp"
fi

echo "4) 计费接口冒烟"
resp="$(curl -s --max-time 10 -X POST "http://$HOST:$PORT/feeRule/calculateOrderFee" \
  -H 'Content-Type: application/json' -d '{"feeRuleId":1,"duration":120}' || true)"
if echo "$resp" | grep -q '"code":200'; then
  ok "$resp"
else
  bad "calculateOrderFee 失败: $resp"
fi

echo "5) Redis $REDIS_HOST:$REDIS_PORT"
if redis ping 2>/dev/null | grep -q PONG; then
  ok "PING -> PONG"
  echo "         现有规则缓存: $(redis_scan 'share:feeRule:*' 2>/dev/null | head -5 | tr '\n' ' ')"
else
  bad "Redis 不可达，S2 无法验证缓存行为"
fi

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "自检通过，可以开始压测。"
else
  echo "自检未通过，请先处理上面 [FAIL] 项。"
fi
exit "$FAIL"
