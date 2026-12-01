# 压测基线（Load Test）

第一版覆盖两个场景，都是**免登录**、且最能暴露这个项目瓶颈的接口：

| 场景 | 接口 | 压测目的 |
|---|---|---|
| **S1 计费引擎** | `POST /feeRule/calculateOrderFee` | 每次请求都会触发 Drools **动态编译**，找吞吐上限与 CPU 拐点 |
| **S2 缓存三防** | `GET /feeRule/getFeeRule/{id}` | 验证穿透 / 击穿 / 雪崩防护在并发下是否真的生效 |

> 选它们的原因是：`FeeRuleApiController` 没有 `@RequiresLogin`，不用处理 JWT + Redis 的 token 池；同时它们正好覆盖项目里两个技术亮点，报告里好写。

实测数据与结论见两份文档：

- **[LOADTEST-REPORT.md](LOADTEST-REPORT.md)** —— 完整压测报告（可直接给人看）：实验设计、前后对照、指标采集方法、数据可信度、局限声明
- **[RESULTS.md](RESULTS.md)** —— 逐轮原始记录（跑完一轮就追加）

---

## 目录

```
loadtest/
├── jmeter/
│   ├── s1-calculate-fee.jmx      # S1 计划，线程数/时长用 -J 参数传入
│   └── s2-cache-protection.jmx   # S2 计划，-Jscenario 切换穿透/击穿/雪崩
├── data/
│   └── fixture.sql               # fee_rule 基线数据（含 5 条 DRL 规则）
├── bin/
│   ├── common.sh                 # 公共变量（HOST/PORT/Redis）
│   ├── preflight.sh              # 压测前自检
│   ├── run-s1.sh                 # 跑 S1 + 生成 HTML 报告 + 汇总
│   ├── run-s2.sh                 # 跑 S2，自动处理缓存预热/TTL
│   ├── cache.sh                  # list / warm / clear / expire
│   └── summarize.py              # 解析 JTL，输出吞吐/P95/错误率并判定
├── results/                      # 输出目录（已 gitignore）
├── LOADTEST-REPORT.md            # 完整压测报告（实验设计 / 前后对照 / 局限）
└── RESULTS.md                    # 逐轮原始记录
```

---

## 0. 前置条件

**JMeter 5.6.3**（当前机器未安装）：

1. 下载 `apache-jmeter-5.6.3.zip` 解压，例如 `D:/apache-jmeter-5.6.3`
2. Git Bash 里设置：

```bash
export JMETER_HOME="D:/apache-jmeter-5.6.3"
export PATH="$JMETER_HOME/bin:$PATH"
jmeter -v
```

**被测服务**：`share-rule`（默认 `9208`）先跑起来，且 Nacos / MySQL / Redis 正常。

> 这里**直连服务端口**，不走 `share-gateway`。理由是网关路由配置在 Nacos 里、仓库中没有，而且先测清楚服务本身才能判断网关是不是瓶颈。网关可以之后单独压一轮。

**脚本权限**（Git Bash）：

```bash
chmod +x loadtest/bin/*.sh
```

---

## 1. 准备数据

`share-rule` 用哪个库是在 Nacos 的 `share-rule-dev.yml` 里配的，先确认库名：

```bash
# Nacos 里查 spring.datasource.druid.master.url，或用客户端连上后执行
mysql -h127.0.0.1 -u<user> -p -e "SELECT DATABASE();"
```

导入基线（**不覆盖已有数据**：id=1 不存在时才插入，id=2~5 从 id=1 复制，用于雪崩场景；可重复执行）：

```bash
mysql -h127.0.0.1 -u<user> -p share-rule < loadtest/data/fixture.sql
```

自检：最后一条 `SELECT` 应返回 5 行，`rule_len` 在 2000 以上。

> `fixture.sql` 里的 DRL 必须包含 `package / import / global / rule` 全量文本——`DroolsHelper` 是把该字段原样写进 `KieFileSystem` 再编译的，只存规则片段会构建失败。

本项目 Nacos 里 Redis 是**独立 VM**（`192.168.116.130:6379`，`database=3`），跑 S2 前务必覆盖默认值：

```bash
export REDIS_HOST=192.168.116.130 REDIS_PORT=6379 REDIS_DB=3
```

没装 `redis-cli` 也没关系，`bin/redis.py` 会在找不到时自动兜底（RESP 协议，支持 `scan / DEL / EXPIRE / TTL / INFO`）。

---

## 2. 自检与冒烟（每次改配置后先跑这个）

```bash
./loadtest/bin/preflight.sh
```

依次检查：JMeter 是否可用、`share-rule` 是否可访问、规则数据是否导入、计费接口是否正常、Redis 是否可达。全部 `[OK]` 再往下走。

然后跑 1 个线程的冒烟：

```bash
./loadtest/bin/run-s1.sh 1 1 10
```

期望：错误率 0%，响应里 `$.code == 200`。失败先看 `results/*/jmeter.log` 和服务的 `logs/share-rule`。

> 也可以直接用 `curl` 确认：
> ```bash
> curl -s -X POST http://127.0.0.1:9208/feeRule/calculateOrderFee \
>   -H 'Content-Type: application/json' \
>   -d '{"feeRuleId":1,"duration":120}'
> ```

---

## 3. S1 计费引擎

```bash
# 基线
./loadtest/bin/run-s1.sh 10 10 120

# 阶梯（每轮之间间隔 1~2 分钟，让 GC 和连接池恢复）
./loadtest/bin/run-s1.sh 50 30 180
./loadtest/bin/run-s1.sh 100 30 180
./loadtest/bin/run-s1.sh 200 60 180
```

参数含义：`线程数 / ramp-up 秒数 / 持续秒数`。

**这轮要回答的问题**：QPS 随线程数怎么变？P95 从哪个线程数开始陡增？此时服务端 CPU、GC、Tomcat 活跃线程是什么状态？

**先排除干扰项**（否则数据不可比）：

- DRL 里有 `System.out.println(...)`，每次规则命中都写一次 stdout，是实打实的开销；
- `FeeRuleServiceImpl.calculateOrderFee` 里有两处 `log.info`，每次打印完整 JSON；
- 建议为「优化前」和「优化后」固定同一套日志级别（比如都调成 `warn`），否则测的是日志不是业务。

---

## 4. S2 缓存三防

三个场景共用一份 JMX，用 `-Jscenario` 切换。`run-s2.sh` 会自动做预热、清负缓存，并在压测期间**持续删除**缓存 key 来制造反复过期。

> 为什么不是「改一次 TTL」：回填缓存时 `setCacheObject` 会把 TTL 重置成 `30min + 0~5min`，只改一次只能得到一个过期窗口。脚本改成每 `EXPIRED_TTL`（默认 5s）`DEL` 一次 key，60 秒里大约产生 12 个窗口，样本量才够。

### 4.1 穿透（不存在的 id）

```bash
./loadtest/bin/run-s2.sh penetration 20 0 60
```

脚本会先 `DEL share:feeRule:999999`，让本轮从「未命中」开始。

**验证点**：跑前跑后各取一次 MySQL 的查询计数，差值应该只有个位数——说明 3 分钟空值标记生效，无效 id 没有反复打库。

```sql
SELECT COALESCE(SUM(COUNT_STAR),0) AS q
FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST_TEXT LIKE 'SELECT `id` , NAME , `rule`%';
```

> 别用 `SHOW GLOBAL STATUS LIKE 'Questions'`：全局计数器会被别的会话 `FLUSH STATUS` 重置，实测出现过差值为负的情况。`performance_schema` 的 digest 统计只增不减，且能精确筛出「查 fee_rule」这一条语句。

### 4.2 击穿（热点 key 反复过期）

```bash
./loadtest/bin/run-s2.sh breakdown 50 0 60
```

脚本先预热，然后**每 5 秒 `DEL` 一次 `share:feeRule:1`**，60 秒里大约 12 个「刚过期、并发同时回源」的窗口。`rampup=0` 是必须的——线程要同时起跑才叫并发打同一个点。

**验证点**：

- fee_rule 的查询次数应 ≈ 过期窗口数（而不是线程数 × 窗口数），说明 `SETNX` 互斥 + 双检生效；
- 每个窗口内最多 1 次回源。实测 60s / 12 个窗口只产生 12 次 DB 查询，按 50 线程算等于挡住了 599/600 的并发回源；
- P95 整体不会明显变差（实测 4ms），因为丢锁的线程自旋等待（最多 10×50ms）但窗口很短；偶尔的尖峰（max 200ms 左右）就来自这段自旋，别当成故障。

### 4.3 雪崩（多个 key 同时过期）

```bash
./loadtest/bin/run-s2.sh avalanche 50 0 60
```

脚本把 5 个 key **每 5 秒一起 `DEL`**，人为制造「同时失效」，验证回源是否被限制在每 key 一次：

```bash
redis-cli --scan --pattern 'share:feeRule:*'   # 或 bin/redis.py
```

> 注意：代码里 TTL 是 `30min + 0~5min 随机`，正常跑几十分钟看不出雪崩。所以这里人为制造同时过期，测的是**回源行为**而不是真实 TTL。期望 DB 查询数 ≈ 窗口数 × 5（实测 60s / 12 窗口 → 46 次，符合预期）。

---

## 5. 服务端要采集的指标

压测机和服务端分开，否则压测工具自己就抢 CPU。每轮记录：

| 维度 | 采集方式 |
|---|---|
| CPU / 负载 | `top`（Windows 用任务管理器或 `wmic cpu get loadpercentage`） |
| JVM 堆与 GC | `jstat -gcutil <pid> 1000`，重点看 Full GC 次数与老年代增长 |
| 线程 | `jstack <pid>` 看 Tomcat 活跃线程、是否有锁等待 |
| MySQL | `performance_schema.events_statements_summary_by_digest`（按 SQL 精确计数）、`SHOW PROCESSLIST`、慢查询日志 |
| Redis | `redis-cli info stats`、`info commandstats`（`GET`/`SET` 的 calls 与 usec） |
| 服务日志 | `logs/share-rule` 里的异常与超时 |

> 项目自带 `share-visual/share-monitor`（Spring Boot Admin），也可以用它的指标页面看堆、线程、HTTP 统计。

---

## 6. 结果怎么看

`run-s*.sh` 会输出：

- 终端汇总：吞吐、错误率、P50/P90/P95/P99、最大响应；
- `results/<时间>-s1-<线程数>t/report/index.html`：JMeter 官方 HTML 报告（含随时间变化的响应时间曲线）；
- `result.jtl`：原始样本，可二次分析。

`summarize.py` 默认阈值是 **错误率 ≤ 1%、P95 ≤ 2000ms**（超了退出码为 1，方便以后接 CI）：

```bash
python loadtest/bin/summarize.py results/xxx/result.jtl --p95 1500 --err 0.5
```

报告建议按这个结构写：

1. 环境（机器配置、单实例、JVM 参数、连接池大小、日志级别）
2. 方法（直连服务、阶梯加压、每轮时长、数据量）
3. 数据（QPS / P95 / 错误率表 + 拐点）
4. 定位（CPU、GC、DB、Redis 的对应曲线）
5. 优化前后对比（同一脚本、同一机器）

> 只报「支持多少 QPS」意义不大，**拐点 + 瓶颈定位 + 优化前后对比**才是有效结论。

---

## 7. 已知瓶颈与优化方向（压之前就能预判）

1. **每次计费都重新编译 DRL**（已优化，见 [RESULTS.md](RESULTS.md)）
   原实现 `DroolsHelper.loadForRule()` 每次请求都 `KieFileSystem.write → KieBuilder.buildAll() → newKieContainer(默认 releaseId)`，既有 CPU 成本，也有默认 module 的构建竞争。
   现改为按**规则内容摘要**缓存 `KieContainer`、每条规则独立 `ReleaseId`、上限 256 条；规则一改摘要就变，热更新语义不变。**实测 S1 吞吐 156 → 2588 req/s**。

2. **空值标记与真实值共用同一 key**
   穿透防护与正常缓存共用一个 Redis key，语义靠「空字符串」区分。压测时注意 `EXPIRE`/`DEL` 的影响范围，别在压测窗口里误删真实值。

3. **锁释放没有校验持有者**
   `finally { deleteObject(lockKey) }` 不判断当前线程是否还是锁的持有者。如果重建耗时超过 5 秒，锁可能已被别人拿走，此时删除会把别人的锁删掉，放大回源。压测时观察到 DB 并发回源数 > 1，就要怀疑这里。

4. **自旋等待 500ms**
   没抢到锁的线程逐次 `sleep(50)` 重试，高并发下会直接抬高 P95，同时占用 Tomcat 线程。

5. **DRL 里的 `System.out.println`**
   规则每命中一次就写一次标准输出，高并发下会显著影响吞吐，建议先去掉再对比。

---

## 8. 后续可以补的场景

| 场景 | 接口 | 需要的额外准备 |
|---|---|---|
| S3 订单列表 | `GET /orderInfo/userOrderInfoList/{page}/{size}` | 用户 token 池 + 预置订单；会暴露**每个充电中订单一次 Feign 调用**的 N+1 问题 |
| S4 附近站点 | `GET /device/nearbyStation/{lat}/{lng}` | MongoDB 地理数据；注意空结果会触发 `stationData.updateData()` 全量重建 |
| S5 支付幂等 | `POST /orderInfo/simulatePaySuccess/{orderNo}` | 多用户 token；**用 JUnit + CountDownLatch 验证只入账一次**，比压测工具更合适 |
| S6 扫码并发 | `GET /device/scanCharge/{cabinetNo}` | 多用户 + 柜机槽位数据；验证 Redisson `tryLock(0)` 直接失败、不重复占槽 |

S3 之后都需要 `@RequiresLogin`，token 是 **JWT + Redis（`login_tokens:`）双存储**，而且 h5 登录走微信 code，无法批量造号。届时要么用后台账号登录取少量 token 轮询，要么写个一次性工具往 Redis 塞 `LoginUser` 并签 JWT，产出一份 `tokens.csv` 给 JMeter 的 `CSV Data Set Config` 用。

---

## 9. 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| `$.code` 断言失败、服务端 500 | `fee_rule` 里没有对应 id，`feeRule.getRule()` 为 null 触发 NPE → 重新导入 `fixture.sql` |
| 首批请求特别慢（几百 ms 到数秒） | Drools 首次编译 + JIT 预热，正常现象；对比「优化前/后」时取稳定段的数值，或丢弃前 10% 样本 |
| `BindException: Address already in use: connect` | **客户端** Windows 临时端口耗尽（服务端主动关连接时高发），不是被压服务的问题；降线程/加 ramp-up，或把 JMeter 放到 Linux 上跑 |
| 错误率突然 100% | 服务挂了或 Nacos 配置没拉到；先跑 `preflight.sh` |
| S2 看不到回源 | `cache.sh warm` 之后 key 已是热的；击穿/雪崩必须先 `expire` 制造过期窗口，`run-s2.sh` 已自动处理 |
| 报告里吞吐远低于预期 | 压测工具和服务在同一台机器上抢 CPU；条件允许就把 JMeter 放另一台机器 |

### 小提示

- JMeter 自己的告警 `WARN StatusConsoleListener ... package scanning deprecated` 可以忽略；
- 压测期间不要用 GUI 模式，`run-*.sh` 走的 `-n` 就是无界面模式；
- 每轮之间停 1~2 分钟，等连接池、GC、TCP 状态恢复，否则后一轮的数据会被前一轮污染。
