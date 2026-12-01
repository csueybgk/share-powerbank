#!/usr/bin/env bash
# S1 计费引擎压测
#
#   ./run-s1.sh [threads] [rampup] [duration]
#   ./run-s1.sh 1 1 10       # 冒烟
#   ./run-s1.sh 10 10 120    # 基线
#   ./run-s1.sh 50 30 180    # 阶梯
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

THREADS="${1:-10}"
RAMPUP="${2:-10}"
DURATION="${3:-120}"
FEE_RULE_ID="${FEE_RULE_ID:-1}"

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$LOADTEST_DIR/results/${TS}-s1-${THREADS}t"
mkdir -p "$OUT"

echo "S1 计费引擎: threads=$THREADS rampup=${RAMPUP}s duration=${DURATION}s host=$HOST:$PORT ruleId=$FEE_RULE_ID"
echo "输出目录: $OUT"

"$JMETER_BIN" -n \
  -t "$LOADTEST_DIR/jmeter/s1-calculate-fee.jmx" \
  -Jhost="$HOST" \
  -Jport="$PORT" \
  -JfeeRuleId="$FEE_RULE_ID" \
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
