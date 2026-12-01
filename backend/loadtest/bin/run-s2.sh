#!/usr/bin/env bash
# S2 缓存三防压测
#
#   ./run-s2.sh penetration [threads] [rampup] [duration]   # 穿透：不存在的 id
#   ./run-s2.sh breakdown    [threads] [rampup] [duration]  # 击穿：热点 key 反复过期
#   ./run-s2.sh avalanche    [threads] [rampup] [duration]  # 雪崩：多个 key 同时过期
#
# 默认 rampup=0，保证线程同时起跑，才叫"并发打同一个过期点"。
#
# 击穿/雪崩场景会在压测期间每 EXPIRED_TTL 秒删除一次缓存 key（默认 5s），
# 持续制造"缓存刚过期"的并发窗口——注意：回填会把 TTL 重置成 30 分钟，
# 所以只设一次 TTL 是测不出反复过期的。
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

SCENARIO="${1:-penetration}"
THREADS="${2:-20}"
RAMPUP="${3:-0}"
DURATION="${4:-60}"
HOT_ID="${HOT_ID:-1}"
EXPIRED_TTL="${EXPIRED_TTL:-5}"

INJECT_KEYS=()
case "$SCENARIO" in
  penetration)
    # 负缓存 TTL 是 3 分钟，先清掉旧标记，保证本次从"未命中"开始
    redis DEL "share:feeRule:999999" >/dev/null || true
    ;;
  breakdown)
    bash "$LOADTEST_DIR/bin/cache.sh" warm
    INJECT_KEYS=("share:feeRule:${HOT_ID}")
    ;;
  avalanche)
    bash "$LOADTEST_DIR/bin/cache.sh" warm
    for id in 1 2 3 4 5; do
      INJECT_KEYS+=("share:feeRule:${id}")
    done
    ;;
  *)
    echo "用法: $0 <penetration|breakdown|avalanche> [threads] [rampup] [duration]"
    exit 1
    ;;
esac

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$LOADTEST_DIR/results/${TS}-s2-${SCENARIO}-${THREADS}t"
mkdir -p "$OUT"

echo "S2 $SCENARIO: threads=$THREADS rampup=${RAMPUP}s duration=${DURATION}s host=$HOST:$PORT"
[ ${#INJECT_KEYS[@]} -gt 0 ] && echo "过期注入: 每 ${EXPIRED_TTL}s 删除 ${INJECT_KEYS[*]}"
echo "输出目录: $OUT"

# 压测期间持续删除缓存 key，制造反复过期
INJECTOR_PID=""
if [ ${#INJECT_KEYS[@]} -gt 0 ]; then
  (
    deadline=$(( $(date +%s) + DURATION + 3 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      for key in "${INJECT_KEYS[@]}"; do
        redis DEL "$key" >/dev/null 2>&1 || true
      done
      sleep "$EXPIRED_TTL"
    done
  ) &
  INJECTOR_PID=$!
fi

cleanup() {
  if [ -n "$INJECTOR_PID" ]; then
    kill "$INJECTOR_PID" 2>/dev/null || true
    wait "$INJECTOR_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

"$JMETER_BIN" -n \
  -t "$LOADTEST_DIR/jmeter/s2-cache-protection.jmx" \
  -Jhost="$HOST" \
  -Jport="$PORT" \
  -Jscenario="$SCENARIO" \
  -JhotId="$HOT_ID" \
  -Jthreads="$THREADS" \
  -Jrampup="$RAMPUP" \
  -Jduration="$DURATION" \
  -Jjmeter.save.saveservice.output_format=csv \
  -l "$OUT/result.jtl" \
  -e -o "$OUT/report" \
  -j "$OUT/jmeter.log"

set +e
"$PYTHON_BIN" "$LOADTEST_DIR/bin/summarize.py" "$OUT/result.jtl" | tee "$OUT/summary.txt"
RC=${PIPESTATUS[0]}
set -e

echo ""
echo "HTML 报告: $OUT/report/index.html"
exit "$RC"
