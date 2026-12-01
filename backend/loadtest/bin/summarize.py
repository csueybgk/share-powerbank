#!/usr/bin/env python3
"""汇总 JMeter CSV 格式的 JTL：吞吐、错误率、延迟分位，并做阈值判定。

用法:
  python summarize.py result.jtl [--p95 2000] [--err 1]

退出码: 0 = 通过阈值, 1 = 未通过 / 无数据
"""

import argparse
import csv
import math
import sys


def percentile(sorted_values, p):
    """nearest-rank 法，避免引入额外依赖。"""
    if not sorted_values:
        return 0.0
    k = max(0, math.ceil(p / 100.0 * len(sorted_values)) - 1)
    return sorted_values[k]


def main():
    # Windows 下 Python 默认按 cp936 输出，Git Bash 按 UTF-8 解析会乱码
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    parser = argparse.ArgumentParser()
    parser.add_argument("jtl")
    parser.add_argument("--p95", type=float, default=2000.0, help="P95 上限(ms)，默认 2000")
    parser.add_argument("--err", type=float, default=1.0, help="错误率上限(%%)，默认 1")
    args = parser.parse_args()

    rows = []
    try:
        with open(args.jtl, newline="", encoding="utf-8-sig") as f:
            for row in csv.DictReader(f):
                try:
                    rows.append((
                        int(float(row["elapsed"])),
                        int(float(row["timeStamp"])),
                        row["success"].strip().lower() == "true",
                    ))
                except (KeyError, ValueError, TypeError):
                    continue
    except FileNotFoundError:
        print("找不到 JTL 文件: %s" % args.jtl)
        return 1

    if not rows:
        print("JTL 中没有可用样本（是否用了 -Jjmeter.save.saveservice.output_format=csv？）")
        return 1

    elapsed = sorted(r[0] for r in rows)
    n = len(elapsed)
    errors = sum(1 for r in rows if not r[2])
    err_pct = errors * 100.0 / n
    avg = sum(elapsed) / n

    # 压测窗口 = 最后一个样本结束时间 - 第一个样本开始时间
    end_ts = max(r[1] + r[0] for r in rows)
    start_ts = min(r[1] for r in rows)
    span = (end_ts - start_ts) / 1000.0
    tps = n / span if span > 0 else 0.0
    p95 = percentile(elapsed, 95)

    print("=" * 52)
    print("样本数      : %d" % n)
    print("吞吐        : %.2f req/s" % tps)
    print("错误率      : %.2f%%  (%d/%d)" % (err_pct, errors, n))
    print("平均响应    : %.0f ms" % avg)
    print("P50 / P90   : %.0f / %.0f ms" % (percentile(elapsed, 50), percentile(elapsed, 90)))
    print("P95 / P99   : %.0f / %.0f ms" % (p95, percentile(elapsed, 99)))
    print("最大响应    : %d ms" % elapsed[-1])
    print("-" * 52)

    ok = True
    if err_pct > args.err:
        print("[未通过] 错误率 %.2f%% > 阈值 %.2f%%" % (err_pct, args.err))
        ok = False
    if p95 > args.p95:
        print("[未通过] P95 %.0fms > 阈值 %.0fms" % (p95, args.p95))
        ok = False
    if ok:
        print("[通过] P95=%.0fms, 错误率=%.2f%%，均在阈值内" % (p95, err_pct))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
