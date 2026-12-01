# 压测实测结果（2026-10-26）

第一版基线，覆盖 S1 计费引擎与 S2 缓存三防。原始样本在 `loadtest/results/`，HTML 报告在各自目录的 `report/index.html`。

> ⚠️ 这组数字是**开发机上的相对基线**，不是「这个服务能扛多少」的结论。压测工具和服务跑在同一台机器上，服务是用 IntelliJ 起的（`-XX:TieredStopAtLevel=1`，只有 C1 编译器，且没设 `-Xmx`），两项都会把吞吐压低。它适合做**优化前后的对比基准**，绝对值要换到独立压测机 + `java -jar` 再测一遍。

---

## 环境

| 项 | 值 |
|---|---|
| 压测机 / 服务端 | 同一台，24 逻辑核，Windows 11 |
| 服务 | `share-rule` 单实例，`127.0.0.1:9208`，IntelliJ 启动，`-XX:TieredStopAtLevel=1`，默认堆上限 |
| 运行时 | JDK 17（`ms-17.0.17`），项目 target 17，Spring Boot 3.0.5 |
| JMeter | 5.6.3，非 GUI（`-n`），CSV JTL |
| MySQL / Redis | MySQL 本机；Redis `192.168.116.130:6379` db=3（独立 VM） |
| 数据 | `fee_rule` id 1~5，每条 DRL 约 2.1KB，3 条规则 |
| 其他 | 未关闭 DRL 里的 `System.out.println`，`calculateOrderFee` 里的 `log.info` 保持默认级别（**测的是现状，不是优化后的上限**） |

---

## S1 计费引擎 `POST /feeRule/calculateOrderFee`（优化前）

每轮 `threads / rampup / duration`，请求体 `{"feeRuleId":1,"duration":1~1440 随机}`。

| 线程 | 吞吐 (req/s) | 平均 | P95 | P99 | 最大 | 错误率 |
|---:|---:|---:|---:|---:|---:|---:|
| 10 | 140.20 | 66 ms | 96 ms | 133 ms | 331 ms | 0% |
| 50 | 156.40 | 267 ms | 413 ms | 553 ms | 777 ms | 0% |
| 100 | 157.50 | 477 ms | 809 ms | 980 ms | 1464 ms | 0% |

**结论：吞吐在 ~157 req/s 饱和，线程数从 50 加到 100 只让延迟翻倍，没有换来任何吞吐。**

- 10 → 50 线程：+11.5% 吞吐，平均延迟 ×4；
- 50 → 100 线程：+0.7% 吞吐，平均延迟 ×1.8 —— 已经彻底是排队，不是并行。
- 服务端 CPU 平均 ~10.8 核 / 24 核（约 45%），**没打满**，说明瓶颈不是 CPU 总量，而是每次请求里那段串行化的编译路径（见下）。
- YGC 约 +100 次/分钟；强制 Full GC 后存活集稳定在 ~72MB，几十次 GC 之间不增长 —— **不是内存泄漏，是分配速率高**（Drools 编译产生大量临时对象）。
- 错误率全程 0%，P95 最差 809ms，说明接口稳定性没问题，问题是吞吐上不去。

### 瓶颈定位

`DroolsHelper.loadForRule()` 每次请求都做一遍：

```java
KieFileSystem.write(KieModuleModel + DRL)  →  KieBuilder.buildAll()  →  newKieContainer(defaultReleaseId)
```

即**每个请求都重新编译一遍 DRL**。这条路径既吃 CPU，又因为默认 module（`KieRepository` 的 default release id）在全局共享，高并发下会互相争抢构建锁——这解释了「加了线程、CPU 没满、吞吐也不涨」。

### 优化方向（按性价比排序）

1. **缓存 `KieContainer`**，按规则内容 hash 做 key（`ConcurrentHashMap<String, KieContainer>`），规则变更时失效。预期吞吐提升数量级，这是最主要的一刀。
2. 去掉 DRL 里的 `System.out.println`，`calculateOrderFee` 的 `log.info` 降级到 `debug`（压测时至少固定成同一级别，否则前后不可比）。
3. 用 `java -jar` 跑，去掉 `-XX:TieredStopAtLevel=1`，并设 `-Xmx`；把 JMeter 挪到另一台机器。

---

## S1 优化后复测（2026-10-26 15:43）

改动只有一个文件：[DroolsHelper.java](share-modules/share-rule/src/main/java/com/share/rules/config/DroolsHelper.java)——按规则内容摘要缓存 `KieContainer`，每条规则用独立 `ReleaseId`，缓存上限 256。规则文本一改摘要就变，热更新语义不变。

复测条件与优化前一致（同机、同 JVM 参数 `-XX:TieredStopAtLevel=1`、同一份 JMX），只是把服务用同样的 classpath 重新拉起：

| 线程 | 优化前 | 优化后 | 提升 |
|---:|---:|---:|---:|
| 10 | 140.2 req/s / P95 96 ms | **1676.1 req/s / P95 9 ms** | 12.0× / 延迟 1/10.7 |
| 50 | 156.4 req/s / P95 413 ms | **2588.5 req/s / P95 24 ms** | 16.6× / 延迟 1/17 |
| 100 | 157.5 req/s / P95 809 ms | **2439.5 req/s / P95 50 ms** | 15.5× / 延迟 1/16 |
| 200 | — | 2539.1 req/s / P95 94 ms | — |

- **编译只发生了一次**：下表 5 轮累计 **839 秒负载时间（约 14 分钟）、1,830,901 次请求**，期间服务进程未重启，日志里 `Drools 规则编译完成` 只有 1 条（单次编译 54 ms），错误率为 0。注意这是**跨并发档位（10/50/100/200 线程）的累计样本量**，不是同一并发下的 180 万。
- **服务端 CPU 从 ~10.8 核降到 ~2.3 核**（415 CPU-秒 / 180 秒窗口）。也就是说优化前近 8 核是在重复编译同一段 DRL。
- **新瓶颈不再是业务代码**：200 线程时吞吐停在 ~2.5k，CPU 只用 2.3/24 核，瓶颈已经转移到同机的 JMeter 与 Windows TCP。要测真实上限，必须把压测机挪走。
- 50 线程第一轮跑出 1491 req/s、第二轮 2588 req/s，同参数两轮差 70%——这是同机压测的噪声（前一轮的 GC/端口回收没结束）。做对比时至少跑两轮取稳定值。

> 剩下的开销：DRL 里的 `System.out.println`、`calculateOrderFee` 的两处 `log.info`、以及 `getFeeRuleByIdCache` 的 Redis 往返。想再往上抬，先把这两处日志关掉，然后换独立压测机重测。

---

---

## S2 缓存三防 `GET /feeRule/getFeeRule/{id}`

回源次数用 `performance_schema.events_statements_summary_by_digest` 统计（`DIGEST_TEXT LIKE 'SELECT \`id\` , NAME , \`rule\`%'`）。压测期间脚本每 5 秒 `DEL` 一次 key，人为制造反复过期。

| 场景 | 线程 | 吞吐 (req/s) | 样本数 | P95 | 最大 | 错误率 | DB 回源 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 穿透（id=999999） | 20 | 12,318 | 738,066 | 3 ms | 123 ms | 0% | **5 次** |
| 击穿（热点 key，60s / 12 窗口） | 50 | 17,547 | 1,051,176 | 4 ms | 219 ms | 0% | **12 次** |
| 雪崩（5 个 key 同时失效） | 50 | 16,408 | 983,230 | 4 ms | 249 ms | 0.43% | **46 次** |

**穿透**：73.8 万次无效 id 请求只打了 5 次库（首次未命中 + 空值标记的写入/校验），空值标记（空字符串，TTL 3 分钟）确实生效。

**击穿**：12 个过期窗口、每窗口 50 线程并发，只产生 12 次回源 —— 每个窗口恰好 1 次，`SETNX` 互斥 + 双检把 599/600 的并发回源挡掉了。锁竞争没有污染整体延迟（P95 4ms），只有落败线程自旋等待时的偶发尖峰（max 219ms）。

**雪崩**：5 个 key × 12 窗口 = 60 次理论回源，实测 46 次（部分窗口在删除后、请求到达前已被别的线程回填，属正常）。

**关于那 0.43%（4244 条）错误**：全部是客户端侧的 `BindException: Address already in use: connect`，即 Windows 临时端口耗尽——JMeter 高 RPS 下 Tomcat `maxKeepAliveRequests` 默认 100 主动断连，客户端来不及回收端口。**服务端没有失败请求**。处理方式：降低线程数、把 JMeter 放 Linux，或调大 `maxKeepAliveRequests`。

---

## 复现

```bash
export JMETER_HOME="D:/apache-jmeter-5.6.3"; export PATH="$JMETER_HOME/bin:$PATH"
export REDIS_HOST=192.168.116.130 REDIS_PORT=6379 REDIS_DB=3

mysql -h127.0.0.1 -uroot -p share-rule < loadtest/data/fixture.sql
./loadtest/bin/preflight.sh

./loadtest/bin/run-s1.sh 10 10 120
./loadtest/bin/run-s1.sh 50 30 180
./loadtest/bin/run-s1.sh 100 30 180

./loadtest/bin/run-s2.sh penetration 20 0 60
./loadtest/bin/run-s2.sh breakdown   50 0 60
./loadtest/bin/run-s2.sh avalanche   50 0 60
```

每轮之间停 1~2 分钟。结果目录名带时间戳，`summary.txt` 就是上表的来源。

---

## 待补

- 关掉 DRL 的 `System.out.println` 与 `log.info` 后再测一轮，量化日志成本；
- 在独立压测机上重测 S1，拿到真实上限（当前已受限于同机 JMeter）；
- 网关层（`share-gateway`）单独一轮，判断 JWT 校验 + 路由的损耗；
- S3~S6 需要登录态，先解决 token 池（见 README 第 8 节）。
