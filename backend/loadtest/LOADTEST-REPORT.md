# 共享充电宝平台 · 计费规则引擎压测报告

> 测试日期：2026-10-26
> 被测服务：`share-rule`（Drools 计费引擎 + 规则缓存）
> 原始数据：`loadtest/results/`（12 个目录，646 MB，未入库）
> 相关文档：[README.md](README.md)（使用方法） · [RESULTS.md](RESULTS.md)（逐轮原始记录）

---

## 0. 摘要

| 指标 | 优化前 | 优化后 | 变化 |
|---|---:|---:|---:|
| 吞吐（50 线程） | 156.4 req/s | **2,588.5 req/s** | **16.6×** |
| P95 延迟（50 线程） | 413 ms | **24 ms** | 1/17 |
| 服务端 CPU（50 线程） | 10.8 核 / 24 核 | **2.3 核 / 24 核** | 1/4.7 |
| 单请求 CPU 开销 | 69 ms | **0.89 ms** | 1/78 |
| 规则编译次数 | 每请求 1 次 | **183 万次请求 1 次** | — |

**三条结论：**

1. **瓶颈不是 CPU，是"每请求重新编译规则"**——CPU 只用 45%，但线程从 10 加到 100，吞吐只涨 12%，延迟涨 7 倍。
2. **修复方式是把 `KieContainer` 按规则内容摘要缓存**，单请求 CPU 从 69 ms 降到 0.89 ms。
3. **缓存三防在 20~50 线程下验证有效**：73.8 万次穿透请求只回源 5 次，12 个并发过期窗口共回源 12 次。

**⚠️ 读这份报告前请先看第 7 节「局限与未测项」**——这组数字是开发机上的**相对基线**，不是容量结论。

---

## 1. 测试目标与非目标

### 目标

| # | 要回答的问题 | 对应场景 |
|---|---|---|
| G1 | 计费接口的吞吐上限卡在哪？是 CPU 还是别的东西？ | S1 |
| G2 | 修改 `DroolsHelper` 后，吞吐能提升多少？ | S1 前后对照 |
| G3 | 缓存穿透/击穿/雪崩的三重防护在并发下是否真的生效？ | S2 |

### 非目标（本次没做，见第 7 节）

- 不测系统容量上限（压测机与服务同机，测不准）
- 不测集群/网关链路（直连单实例）
- 不测长时间稳定性（单轮 60~180 秒，覆盖不到 GC 长周期）
- 不测规则热更新期间的编译行为

---

## 2. 环境与工具

| 项 | 值 |
|---|---|
| 机器 | 同一台：i7-14650HX（16 物理核 / 24 逻辑核，8P+8E），Windows 11 |
| 服务 | `share-rule` 单实例，`127.0.0.1:9208`，直连，**不走网关** |
| 启动方式 | IntelliJ IDEA 启动，`-XX:TieredStopAtLevel=1`（仅 C1），未设 `-Xmx` |
| 运行时 | JDK 17（`ms-17.0.17`），Spring Boot 3.0.5，Drools 8.41.0 |
| 压测工具 | Apache JMeter 5.6.3，非 GUI（`-n`），CSV JTL |
| MySQL | 本机，`share-rule` 库 |
| Redis | `192.168.116.130:6379` db=3（**独立 VM**，不是本机） |
| 数据 | `fee_rule` id 1~5，每条 DRL 约 2.1 KB，3 条规则 |
| 日志 | **未关闭**：`calculateOrderFee` 两处 `log.info(JSON)`，DRL 内 `System.out.println` |

> **为什么用 IDE 启动**：优化前后必须用**完全相同的 classpath 和 JVM 参数**，否则数字不可比。IDE 启动的 C1-only 模式虽然性能不如 `java -jar`，但对前后对照是公平的。

---

## 3. 实验设计

### 3.1 两个被测接口

| 场景 | 接口 | 路径 | 说明 |
|---|---|---|---|
| S1 | 计费引擎 | `POST /feeRule/calculateOrderFee` | 加载规则 → Drools 执行 → 返回金额 |
| S2 | 规则查询 | `GET /feeRule/getFeeRule/{id}` | 缓存三防路径（穿透/击穿/雪崩） |

### 3.2 场景与参数

| 场景 | 线程 | ramp-up | 时长 | 请求特征 |
|---|---:|---:|---:|---|
| S1 基线（优化前） | 10 / 50 / 100 | 10 / 20 / 30 s | 60 s | `{"feeRuleId":1,"duration":1~1440 随机}` |
| S1 复测（优化后） | 10 | 10 s | 120 s | 同上 |
| | 50 | 30 s | 180 s | 同上 |
| | 100 | 30 s | 180 s | 同上 |
| | 200 | 60 s | 180 s | 同上 |
| S2 穿透 | 20 | **0** | 60 s | `/getFeeRule/999999`（不存在的 id） |
| S2 击穿 | 50 | **0** | 60 s | `/getFeeRule/1`（热点 key，每 5 s 被 DEL） |
| S2 雪崩 | 50 | **0** | 60 s | `/getFeeRule/{1..5 随机}`（5 个 key 同时 DEL） |

**ramp-up 的选择是有理由的：**

- **S1 要稳态**：ramp 10~60 秒，让线程逐步上量，测的是"持续负载下的吞吐"，而不是"瞬间踩踏"。
- **S2 要并发**：`ramp-up = 0`，所有线程同时起跑。三防要测的正是"同一瞬间 50 个请求同时未命中"，有 ramp 就不是并发了。

### 3.3 数据准备

`data/fixture.sql`，设计原则是**不覆盖已有数据、可重复执行**：

- `id=1` 只在不存在时插入（内联完整 DRL）；
- `id=2~5` 从 `id=1` 复制（供雪崩场景凑多个 key）；
- 全部 `ON DUPLICATE KEY UPDATE`，重复执行幂等。

### 3.4 过期注入（S2 的关键设计）

**错误做法**：`EXPIRE share:feeRule:1 5`。
**原因**：回填缓存时 `setCacheObject` 会把 TTL 重置回 30 分钟，改一次 TTL 只能产生**一个**过期窗口，测不出"反复击穿"。

**实际做法**：压测期间后台循环持续删除：

```bash
while [ now < deadline ]; do
  redis DEL "share:feeRule:${HOT_ID}"
  sleep 5
done
```

60 秒 ÷ 5 秒 = **12 个过期窗口**，每个窗口 50 个线程同时未命中。

### 3.5 指标口径（关键，决定了数字是否可比）

| 指标 | 来源 | 口径 |
|---|---|---|
| 吞吐 | `bin/summarize.py` 重算 | `样本数 ÷ (末样本结束时刻 − 首样本开始时刻)` |
| 延迟分位 | JTL `elapsed` 列 | 排序后 nearest-rank |
| 错误率 | JTL `success` 列 | 由 JSONPath 断言 `$.code == 200` 决定 |
| DB 回源 | MySQL `performance_schema` | 按语句摘要指纹前后差分 |
| 编译次数 | 服务日志 | `grep "Drools 规则编译完成"` |
| 服务端 CPU | PowerShell | 进程累计 CPU 秒差分 ÷ 窗口秒数 |

**为什么吞吐不用 JMeter 报告里的数**：JMeter HTML 报告的分母是**整个测试时长**（含 ramp-up 爬坡期），会系统性低估。自定义口径对所有轮次一致，前后可比。

**为什么统计 DB 回源不用 `SHOW GLOBAL STATUS LIKE 'Questions'`**：该计数器会被任何会话的 `FLUSH STATUS` 重置，**实测出现过差值为负**。改用 `performance_schema.events_statements_summary_by_digest`：

```sql
SELECT SUM(COUNT_STAR)
FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST_TEXT LIKE 'SELECT `id` , NAME , `rule`%';
```

### 3.6 断言（防止"快但错"）

每条请求都带 **JSONPath 断言 `$.code == 200`**。没有业务断言的压测，500 响应只要够快也会被算成"高性能"。

---

## 4. 测试结果

### 4.1 S1 优化前基线（15:15–15:18）

| 线程 | 样本 | 吞吐 | 平均 | P95 | P99 | 最大 | 错误率 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 10 | 8,414 | 140.2 | 66 ms | 96 ms | 133 ms | 331 ms | 0% |
| 50 | 9,411 | 156.4 | 267 ms | 413 ms | 553 ms | 777 ms | 0% |
| 100 | 9,526 | 157.5 | 477 ms | 809 ms | 980 ms | 1,464 ms | 0% |

**解读：**

```
吞吐：140 → 156 → 157     线程翻 10 倍，吞吐只涨 12%
延迟： 66 → 267 → 477 ms  延迟涨 7 倍
```

这是典型的**饱和信号**：加的不是处理能力，是排队的人。

**资源侧：**

| 指标 | 值 | 结论 |
|---|---|---|
| CPU | 10.8 核 / 24 核（45%） | **没打满** → 不是 CPU 总量瓶颈 |
| YGC | +100 次/分钟 | 分配速率高 |
| 强制 Full GC 后存活集 | 稳定在 ~72 MB，多次 GC 不增长 | **不是内存泄漏** |

### 4.2 瓶颈定位

排除法：

| 怀疑对象 | 判断方式 | 结果 |
|---|---|---|
| CPU 不够 | 看占用率 | 45%，排除 |
| 内存泄漏/GC | 强制 Full GC 看存活集 | 72 MB 稳定，排除 |
| 下游 DB/Redis | 该接口不查库，Redis 为单 key GET | 排除 |
| **串行化临界区** | CPU 没满 + 吞吐不涨 + 延迟线性涨 | **命中** |

**定位到代码**：`DroolsHelper.loadForRule()` 每个请求都执行

```
KieFileSystem.write(DRL) → KieBuilder.buildAll() → newKieContainer(defaultReleaseId)
```

即**每个请求重新编译一次 DRL**（ANTLR 解析 → 生成 Java 源码 → ECJ 内存编译 → 建 Rete 网络 → 新的 ClassLoader）。

**定量验证：**

```
单次编译实测        = 54 ms
优化前单请求 CPU     = 69 ms（= 10.8 核 ÷ 156 req/s）
→ 约 78% 的 CPU 花在编译上

10.8 核 ÷ 0.069 s/req = 156 req/s   ← 与实测吞吐完全吻合
```

**为什么加线程也没用**：`buildAll()` 生成的 module 使用**默认 ReleaseId**（`org.default:artifact:1.0`），`KieRepository` 是全局单例，所有请求共用这一个槽位并竞争构建锁——CPU 卡在 10.8 核上不去，增量线程全部排队。

### 4.3 优化内容

只改一个文件：[DroolsHelper.java](../share-modules/share-rule/src/main/java/com/share/rules/config/DroolsHelper.java)

```java
// 优化前：每请求编译，且用默认 ReleaseId
kfs.write("rules/" + drlStr.hashCode() + ".drl", drlStr);
kb.buildAll();
return ks.newKieContainer(ks.getRepository().getDefaultReleaseId()).newKieSession();

// 优化后：按规则内容摘要缓存容器，每条规则独立 ReleaseId
String key = DigestUtils.md5DigestAsHex(drlStr.getBytes(UTF_8));
KieContainer container = CACHE.computeIfAbsent(key, k -> build(drlStr, k));
return container.newKieSession();
```

```java
private static KieContainer build(String drlStr, String key) {
    KieFileSystem kfs = kieServices.newKieFileSystem();
    kfs.write("src/main/resources/rules/" + key + ".drl", drlStr);
    // 用内容摘要做 version —— 不同规则 → 不同 GAV，互不覆盖
    kfs.generateAndWritePomXML(kieServices.newReleaseId("com.share.rules", "fee-rule", key));
    KieBuilder kb = kieServices.newKieBuilder(kfs);
    kb.buildAll();
    if (kb.getResults().hasMessages(Message.Level.ERROR)) throw new RuntimeException(...);
    // 反查本次自己产出的 ReleaseId，而不是问仓库"默认是哪个"
    ReleaseId id = kb.getKieModule().getReleaseId();
    return kieServices.newKieContainer(id);
}
```

**四个设计要点：**

| 要点 | 原因 |
|---|---|
| 用 **MD5** 而非 `hashCode` 做 key | 32 位哈希有碰撞风险，碰撞 = 用 A 的规则算 B 的账，资损级 |
| 每条规则**独立 ReleaseId** | 默认 GAV 全局共享，并发下 A 可能取到 B 的编译产物 |
| 编译后**反查自己的 module id** | 而不是 `getDefaultReleaseId()`，避免取到别人的 |
| `computeIfAbsent` + 复用 `KieContainer` | 容器/KieBase 无状态可共享；`KieSession` 有状态，仍每请求新建 |

### 4.4 S1 优化后（15:43–15:58）

| 线程 | 样本 | 吞吐 | 平均 | P95 | P99 | 最大 | 窗口 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 10 | 201,025 | 1,676.1 | 6 ms | 9 ms | 11 ms | 124 ms | 119.9 s |
| 50（冷启动轮） | 268,276 | 1,491.3 | 31 ms | 48 ms | 99 ms | 625 ms | 179.9 s |
| 100 | 438,756 | 2,439.5 | 38 ms | 50 ms | 70 ms | 327 ms | 179.8 s |
| 50（稳定轮） | 465,836 | **2,588.5** | 18 ms | **24 ms** | 32 ms | 339 ms | 179.9 s |
| 200 | 457,008 | 2,539.1 | 66 ms | 94 ms | 128 ms | 502 ms | 180.0 s |

**五轮合计：839.4 秒负载时间，1,830,901 次请求，错误率 0%，编译日志 1 条。**

**资源侧：**

| 指标 | 优化前 | 优化后 |
|---|---:|---:|
| CPU（50 线程） | 10.8 核 | **2.3 核**（415 CPU-秒 / 180 秒） |
| 单请求 CPU | 69 ms | **0.89 ms** |
| 编译次数 | 每请求 1 次 | **183 万次 1 次**（单次 54 ms） |

### 4.5 前后对照

| 线程 | 吞吐（前 → 后） | 倍数 | P95（前 → 后） |
|---:|---|---:|---|
| 10 | 140.2 → 1,676.1 | **12.0×** | 96 → 9 ms |
| 50 | 156.4 → 2,588.5 | **16.6×** | 413 → 24 ms |
| 100 | 157.5 → 2,439.5 | **15.5×** | 809 → 50 ms |

**比数字更有价值的是曲线形状的变化：**

```
优化前：吞吐 10 线程就饱和（140→156→157），延迟随线程线性爆炸
优化后：饱和点右移到 200 线程，10→50 线程吞吐还能涨 1.5 倍（并发第一次真正有用）
优化后 50→100 线程反降（2439 < 2588）：瓶颈已转移到同机 JMeter 与 Windows TCP
```

### 4.6 S2 缓存三防

| 场景 | 线程 | 样本 | 窗口 | 吞吐 | P95 | 最大 | 错误率 | **DB 回源** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 穿透（id=999999） | 20 | 738,066 | 59.91 s | 12,318 | 3 ms | 123 ms | 0% | **5 次** |
| 击穿（热点 key ×12 窗口） | 50 | 1,051,176 | 59.90 s | 17,547 | 4 ms | 219 ms | 0% | **12 次** |
| 雪崩（5 key ×12 窗口） | 50 | 983,230 | 59.92 s | 16,408 | 4 ms | 249 ms | 0.43% | **46 次** |

**穿透**：73.8 万次无效请求只打了 5 次库 → 空值标记（空字符串，TTL 3 分钟）生效。

**击穿**：12 个窗口 × 50 并发 = 理论 600 次回源，实际 **12 次**，即每窗口恰好 1 次，`SETNX` 互斥 + 双检挡住 599/600。

**雪崩**：5 key × 12 窗口 = 理论 60 次，实际 46 次（部分窗口在删除后被提前回填），TTL 抖动生效。

**关于雪崩场景 0.43%（4,244 条）错误**：全部是压测机侧的 `BindException: Address already in use: connect`（Windows 临时端口耗尽），**服务端零失败**。

> **P95 4 ms 的局限**：受锁影响的请求仅约 600 个，占 0.06%，进不了 P95/P99 分位点。落败线程的真实代价体现在 `max`（219 ms）。这是实验设计的已知盲区，见 7.3。

---

## 5. 指标采集方法

| 指标 | 命令 / 位置 | 注意事项 |
|---|---|---|
| 吞吐、分位 | `bin/summarize.py result.jtl` | 自定义口径，不用 JMeter 报告数 |
| 错误率 | JTL `success` 列 | 由 JSONPath 断言驱动 |
| DB 回源 | `performance_schema.events_statements_summary_by_digest` | **不要用 `Questions`**，会被 `FLUSH STATUS` 重置 |
| 编译次数 | `grep -c "Drools 规则编译完成" logs/share-rule/*.log` | 跨轮次同一进程，才有"1 条"的说服力 |
| 进程 CPU | `(Get-Process -Id <pid>).CPU` 前后差分 | 累计量，不受瞬时采样抖动影响 |
| GC / 存活集 | `jstat -gcutil <pid> 1000 60`、`jcmd <pid> GC.heap_info` | 判断泄漏看 Full GC 后存活集，不看 used |
| 每个请求耗时 | JTL `elapsed` | 含完整请求响应周期 |

---

## 6. 数据可信度：五条自证

如果有人怀疑这组数字，按顺序出示：

1. **原始样本**：每轮 `result.jtl`（最多 126 MB），任何指标都能从中重算，包括后来才想到的并发度和每秒分布。
2. **三方互锁**：`样本数 ÷ 窗口 = 吞吐`，三个数改一个另外两个就露馅。例：738,066 ÷ 59.91 = 12,319 req/s。
3. **两份报告交叉**：JMeter 的 `report/index.html` 与自研 `summary.txt` 来源相同、结论一致。
4. **日志证据**：183 万次请求期间 `Drools 规则编译完成` 只出现 1 条——若按线程或请求维度缓存，应出现成千上万条。
5. **CPU 与吞吐互相印证**：`10.8 核 ÷ 69 ms = 156 req/s`，与实测吞吐吻合，说明"工作全花在编译上"这个结论有算术支撑。

---

## 7. 局限与未测项

### 7.1 环境局限

| 局限 | 影响 |
|---|---|
| **压测机与服务同机** | 服务端只用了 2.3/24 核就说"上不去"，因为另一半被 JMeter 吃掉 |
| **IDE 启动、C1-only、未设 -Xmx** | 绝对值低于线上，只能做相对对比 |
| **单实例、直连、绕网关** | 测不到网关、负载均衡、集群效应 |
| **日志未关闭** | 每请求 3~5 次日志序列化，是优化后 P95 的主要残留开销 |

### 7.2 实验设计局限

| 局限 | 影响 | 建议 |
|---|---|---|
| **前后时长不对等**：优化前 60 s，优化后 180 s（10t 为 120 s） | 优化后经过更长稳定期，数字可能略占优 | 补一次 60 s 的优化后复测 |
| **优化前样本量小**（8k~9.5k） | P95 分位点稳定性弱于优化后（20 万~46 万） | 同上 |
| **同参数两轮差异大**：50t 冷启动 1,491 vs 稳定 2,588（差 70%） | JIT/连接池预热影响显著 | 对比只用稳定轮；每个配置至少跑两轮 |
| **60~180 s 太短** | 覆盖不到 GC 老年代周期、30 分钟 TTL 的自然过期 | 稳定性测试需 30 分钟以上 |
| **无火焰图** | "瓶颈是编译"是代码推断 + CPU 数据佐证，不是 profiler 直接给出 | 用 async-profiler 补一次 |

### 7.3 已知的指标盲区

- **P95 掩盖尾部**：击穿场景受影响请求仅占 0.06%，P95 完全看不见。应给"走自旋分支"的请求打标记、单独统计一组分位。
- **失败样本计入分位**：雪崩场景 4,244 条客户端侧错误也进入 P95 计算，轻微拉高。
- **ramp-up 稀释 P95**：S1 存在 10~60 秒爬坡期，低延迟样本会拉低 P95，故 S1 的 P95 偏乐观。

### 7.4 未测项

- 规则热更新期间的编译行为与容器淘汰（`MAX_CACHED_RULES = 256`，当前是随机踢，非 LRU）
- 大量规则（数百条）下的内存占用与编译耗时
- 网关链路的完整端到端延迟
- 集群多实例下的缓存一致性

---

## 8. 复现

```bash
export JMETER_HOME="D:/apache-jmeter-5.6.3"; export PATH="$JMETER_HOME/bin:$PATH"
export REDIS_HOST=192.168.116.130 REDIS_PORT=6379 REDIS_DB=3

# 1. 数据（幂等，可重复执行）
mysql -h127.0.0.1 -uroot -p share-rule < loadtest/data/fixture.sql

# 2. 自检（5 项，任一 FAIL 不要开跑）
./loadtest/bin/preflight.sh

# 3. S1 计费引擎
./loadtest/bin/run-s1.sh 10  10 180
./loadtest/bin/run-s1.sh 50  30 180
./loadtest/bin/run-s1.sh 100 30 180

# 4. S2 缓存三防（ramp-up 必须为 0）
./loadtest/bin/run-s2.sh penetration 20 0 60
./loadtest/bin/run-s2.sh breakdown   50 0 60
./loadtest/bin/run-s2.sh avalanche   50 0 60
```

每轮产出：`results/<时间戳>-<场景>-<线程>t/{result.jtl, report/index.html, summary.txt, jmeter.log}`

---

## 9. 附录：产物索引

| 时间 | 目录 | 场景 | 说明 |
|---|---|---|---|
| 15:15:46 | `20261026-151546-s1-10t` | S1 优化前 | 140.2 req/s |
| 15:17:11 | `20261026-151711-s1-50t` | S1 优化前 | **156.4 req/s（对比基准）** |
| 15:18:30 | `20261026-151830-s1-100t` | S1 优化前 | 157.5 req/s |
| 15:19:44 | `20261026-151944-s2-penetration-20t` | 穿透 | 738,066 样本 |
| 15:29:34 | `20261026-152934-s2-breakdown-50t` | 击穿 | 1,051,176 样本 |
| 15:30:58 | `20261026-153058-s2-avalanche-50t` | 雪崩 | 983,230 样本 |
| 15:43:08 | `20261026-154308-s1-10t` | — | **启动失败，无产物** |
| 15:43:29 | `20261026-154329-s1-10t` | S1 优化后 | 1,676.1 req/s |
| 15:45:42 | `20261026-154542-s1-50t` | S1 优化后 | 1,491.3 req/s（冷启动） |
| 15:49:00 | `20261026-154900-s1-100t` | S1 优化后 | 2,439.5 req/s |
| 15:52:18 | `20261026-155218-s1-50t` | S1 优化后 | **2,588.5 req/s（对比基准）** |
| 15:55:35 | `20261026-155535-s1-200t` | S1 优化后 | 2,539.1 req/s |

**面试现场建议打开的两张图**（各截 `Response Time Over Time`）：

- `20261026-151711-s1-50t/report/index.html` — 优化前，曲线在 400 ms 附近几乎一条直线（全在排队）
- `20261026-155218-s1-50t/report/index.html` — 优化后，同一脚本同一机器，曲线降到 20 ms

同横轴、同纵轴、同 JMX，只改了一个文件——视觉对比比数字更有说服力。

> `results/` 被 `.gitignore` 排除（646 MB），这些报告只在本地，无法通过仓库链接分享。
