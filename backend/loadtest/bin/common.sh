#!/usr/bin/env bash
# 压测脚本公共变量，被 preflight.sh / run-s1.sh / run-s2.sh / cache.sh 引用

LOADTEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# JMeter 可执行文件；未加入 PATH 时显式指定：
#   export JMETER_BIN="D:/apache-jmeter-5.6.3/bin/jmeter"
JMETER_BIN="${JMETER_BIN:-jmeter}"

# 被测服务：直连 share-rule，绕开网关
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-9208}"

# Redis：默认本地 6379/0；本项目 Nacos 里配的是 192.168.116.130:6379 db=3，
# 跑 S2 前请按实际环境覆盖：
#   export REDIS_HOST=192.168.116.130 REDIS_PORT=6379 REDIS_DB=3
REDIS_CLI="${REDIS_CLI:-redis-cli}"
REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
REDIS_PORT="${REDIS_PORT:-6379}"
REDIS_DB="${REDIS_DB:-0}"
REDIS_PY="$LOADTEST_DIR/bin/redis.py"

# 汇总 JTL 用的 Python
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="${PYTHON_BIN:-python}"
else
  PYTHON_BIN="${PYTHON_BIN:-python3}"
fi

# 有 redis-cli 就用它；没有就走 bin/redis.py 兜底（RESP 协议，支持 scan/del/expire/info）
if command -v "$REDIS_CLI" >/dev/null 2>&1; then
  redis() {
    "$REDIS_CLI" -h "$REDIS_HOST" -p "$REDIS_PORT" -n "$REDIS_DB" "$@"
  }
  redis_scan() {
    "$REDIS_CLI" -h "$REDIS_HOST" -p "$REDIS_PORT" -n "$REDIS_DB" --scan --pattern "$1"
  }
else
  redis() {
    "$PYTHON_BIN" "$REDIS_PY" --host "$REDIS_HOST" --port "$REDIS_PORT" --db "$REDIS_DB" "$@"
  }
  redis_scan() {
    "$PYTHON_BIN" "$REDIS_PY" --host "$REDIS_HOST" --port "$REDIS_PORT" --db "$REDIS_DB" scan "$1"
  }
fi
