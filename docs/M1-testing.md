# RDLink HarmonyOS · M1 测试与验证说明

> 适用范围：M1（环境与骨架 + service/impl 层）完成后的**可执行验证资产**。
> 本文只描述"怎么跑、测了什么、没测什么"，不重复 PRD 的业务规则。

本机**没有** DevEco Studio / HarmonyOS SDK / hvigor / ohpm / hdc，因此验证被拆成两层：
**能在本机跑的**（离线自检 + 纯逻辑断言）与**必须在真机跑的**（ohosTest）。
两层互补，缺一不可 —— 只做前者会漏掉整条服务层的异步与注入逻辑。

---

## 一、离线自检（本机可跑，无需任何鸿蒙工具链）

```bash
node scripts/verify.js
```

一条命令跑完 4 项，全部通过时退出码 0：

| 步骤 | 脚本 | 管什么 |
|---|---|---|
| 静态 import 与跨层约束（主工程） | `check-imports.js` | import 路径可解析、导入符号确实被 export、**SL-1/SL-2** 跨层约束、未使用导入 |
| 静态 import 可解析性（ohosTest） | `check-imports.js` | 同上，但**不做**跨层判断（测试必须 import impl，拿 SL 约束测试目录是方向性错误） |
| 接口实现完整性（主工程 + ohosTest） | `check-contracts.js` | 所有 `export class X implements IA` 是否实现了 IA 的每个成员；**包含测试替身** |
| CSV 表头/数据行列数对齐 | `check-csv-arity.js` | 手工拼接的 CSV 里「表头列数 == 数据行列数」；列漂移不报任何错，只会让导出的 Excel 整行错位 |
| 纯逻辑行为断言 | `logic-test/run.js` | 149 项断言：脱敏 / 字段校验 / DTO 转换 / 地址解析 / 日志脱敏 / CSV 转义 |

单独跑某一项：

```bash
node scripts/check-imports.js entry/src/main/ets
node scripts/check-contracts.js entry/src/main/ets entry/src/ohosTest/ets
node scripts/check-csv-arity.js entry/src/main/ets
node scripts/logic-test/run.js
node scripts/scan-secrets.js            # 敏感信息闸门，见第四节
```

### 为什么 `check-contracts.js` 必须同时扫两侧

接口声明在 `entry/src/main/ets/service/contract/`，而测试替身
（`MemoryStore implements IStoreService`、`StubCoreBridge implements ICoreBridge`、
`FakeClock implements IClock` …）在 `entry/src/ohosTest/ets/mock/`。
只扫一侧的话，**替身的完整性无人校验** —— 而替身漏实现一个成员的症状，恰恰是
"单元测试全绿、真机行为不同"，属于最危险的一类**假绿**。

当前规模：56 个文件 / 70 个接口 / 23 个实现类 / 327 项契约成员，全部比对通过。

该检查器的有效性已用**注入缺陷**验证过（把 `MemoryStore.countOutbox` 改名后
重新运行，报错并精确指出缺失成员名）—— 不是空转的绿灯。

### 这套自检的诚实边界

- **不比对签名**，只比对成员名。名字对而参数/返回值类型错的，必须靠编译器或人工 review。
- 依赖"每个成员独占一行且以成员名开头"的工程约定（本仓库统一遵守）。
- **不能替代 ArkTS 编译**。打包 HAP、资源引用、装饰器语法、`@kit.*` 导入是否可用，
  一律必须真机/DevEco 验证。

---

## 二、单元测试（ohosTest，需真机或模拟器）

```bash
# 1) 构建测试包（产物落在 entry/build/default/outputs/ohosTest/）
devecocli build --modules entry@ohosTest --build-mode debug

# 2) 安装后驱动
hdc install -r entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap
hdc shell aa test -b com.rdlink.remote -m entry_test -s unittest OpenHarmonyTestRunner -s timeout 150000

# 或在 DevEco Studio 中：右键 entry/src/ohosTest → Run
```

> ⚠️ `devecocli` **没有** `test` 子命令，只能走上面「构建 → `aa test`」两步。
> `hvigorw --mode module -p module=entry@ohosTest -p product=default assembleHap --no-daemon` 等价可用。

### 三个文件的职责划分（⚠️ 写反了会「编译通过但一条用例都不跑」）

| 文件 | 职责 |
|---|---|
| `testability/TestAbility.ets` | **用例的起跑点**：`onCreate` 里调 `Hypium.hypiumTest(...)`；同时提供带 UI 上下文的宿主进程 |
| `testrunner/OpenHarmonyTestRunner.ets` | **只负责拉起 TestAbility**（挂 `AbilityMonitor` + `startAbility`），**不 import Hypium** |
| `test/List.test.ets` | 登记用例集（Hypium **不会**自动发现目录，新增测试文件必须在此登记） |

依据：本版 DevEco Studio（26.0.0.821 / hvigor 6.26.4）自带官方工程模板
`<Studio>/plugins/codegenie-plugin/previewProject/entry/src/ohosTest/` ——
`hypiumTest` **只出现在 `TestAbility.ets` 里**，runner 里一次也没有；
不存在"在新版 DevEco 里于 runner 中跑 Hypium"的模板。

两个必须记住的坑（本项目两个都踩过，详见 §三.3）：

- **runner 必须是 `.ets`，不能是 `.ts`。** ohosTest 编译单元里 `.ts` 归 JS/TS 侧，
  一旦 import `@kit.*` / `@ohos.*` 或相对 `.ets`，就报
  `10605999 Importing ArkTS files in JS and TS files is forbidden`。
  该报错**只指向那两行 import、不提示"应改名为 .ets"**，极难定位。
  旧版 DevEco 模板正是 `.ts`，照抄到新版必挂。现已加离线闸门：`check-imports.js` 第 5 条规则。
- **驱动放错文件不报错。** 若 runner 自己 import `List.test` 并调 `hypiumTest`，
  编译能过，但 TestAbility 被拉起后无人驱动用例 → 命令行只看到"没有输出"，
  分不清是"全过"还是"根本没跑"。

### 规模

| 文件 | 用例数 | 覆盖内容 |
|---|---:|---|
| `test/ConfigService.test.ets` | 20 | 保留期硬下限 180 天、设置往返、配置串导入导出、身份稳定性（含"未接核心时的降级"） |
| `test/AuditService.test.ets` | 33 | **先写后连**、离线降级、4xx 终态 / 5xx 重试、入队幂等、清理保护、CSV 导出 |
| `test/SessionService.test.ets` | 20 | 调用时序（先写后连）、迟到回调隔离、输入门禁、核心改派 sessionId、收尾幂等 |
| `test/MockSanity.test.ets` | 17 | **测替身自身**：幂等闸、清理保护、AAD 绑定、共享 trace 是否真的有效 |
| 合计 | **90** | |

测试替身：`mock/EnvFakes.ets`（时钟 / 随机 / 加密 / 日志 / HTTP / Preferences / 令牌源）、
`mock/MemoryStore.ets`（内存版 `IStoreService`）、`mock/StubCoreBridge.ets`（核心层替身），
共 3 个文件约 1400 行。

### 为什么测试替身要单独写一套自检

`AuditService` 的一批关键断言（"重复入队只留一条"、"未上报记录不被清理"）**建立在
"替身复刻了真实 schema 的约束"这个前提上**。若 `MemoryStore` 的幂等闸其实没生效，
那些断言会全部以错误的方式通过 —— 测试全绿，真机上照样重复上报 / 丢记录。

因此 `MockSanity.test.ets` 反向验证替身本身：

- `audit_outbox` 幂等键唯一且**冲突忽略**（且保留的是第一条，不是被覆盖）；
- `session_record` 以 `session_id` 为主键，冲突 REPLACE；
- `updateSession` 命中已有行时**原地更新**（行数不变），行不存在时**回退插入**；
- `cleanup` 的未上报保护与 180 天硬下限确实生效；
- `FakeCrypto` 换了 AAD 就解不开（AAD 绑定 API URL 这条设计真的起作用）；
- `MemoryStore` 与 `StubCoreBridge` 共享 trace 后，**时序断言能力真实存在**。

### 替身的等价性边界（必须知道，否则会产生虚假信心）

`MemoryStore` **会**复刻：唯一键冲突语义（含 `updateSession` 的"更新未命中则补写"）、
清理规则、字段可空性、失败注入开关（`failInsertSession` / `failAppendAudit` / `failEnqueueOutbox`）。
`MemoryStore` **不会**复刻：SQL 事务/并发语义、列长度截断、类型亲和性转换、索引排序细节。

> ⚠️ **等价性缺陷的两个方向都要防**（M2 真机首跑一整轮 7 个失败的复盘，详见 §三.3）：
> 替身比真实实现**松** → 假绿（测试过了，真机上坏）；
> 替身比真实实现**严** → 假红（测试挂了，生产代码其实是对的，白查一轮）。
> 本项目的 `updateSession` 曾经犯的是后者：替身坚持"不隐式插入"，
> 而真实实现会补写，于是「补收尾」用例在真机上假失败。
> 结论：**替身的每个"更严格"都要先在真实实现里找到依据**，否则就是自己发明语义。

因此下列内容**必须真机验证**，不要拿单元测试背书：

- 真实 RDB 的建表与迁移是否幂等、索引是否按预期命中；
- `@ohos.data.preferences` / `relationalStore` 的实际行为；
- HUKS 加解密（`EnvImpl.HuksCrypto`）、`PasteButton` 安全控件、
  长时任务 `backgroundTaskManager`、NAPI 桥 `libentry.so` 的真实调用；
- 视频解码输出到 `XComponent` surface 是否正常。

---

## 三、验证过程中发现并修复的缺陷

写测试的价值有时不在"证明它对"，而在"发现它不对"。本次记录如下：

### 1. `csvSafe` 缺 RFC 4180 转义 → CSV 破列（**仅客户端**，已修复）

**现象**：鸿蒙客户端的 `csvSafe` 只做公式注入防护（前置 `'`）与换行折叠，**不处理字段内的逗号与双引号**。
而 `AuditServiceImpl.buildSessionsCsv` 是 `rows.join(',')` 的**手工拼接**（第 627 行），
转义责任全在 `csvSafe` 身上。`session_record.fail_reason` 是自由文本，只要出现一个英文逗号，
该行就会在 Excel 里**整列错位**；若出现裸双引号，严格解析器会**直接报错拒收**
（实测报错：`parse error on line 1, column 28: bare " in non-quoted-field`）。

**根因**：缺少 RFC 4180 转义。

**修复**：`entry/src/main/ets/common/Mask.ets` 的 `csvSafe` 增加
"含 `,` 或 `"` 时整体加双引号并把内部引号翻倍"。这是**纯增补**：
不含逗号/引号的字段输出与原来逐字节相同，因此无兼容性风险。

**⚠️ 更正：服务端不存在此问题。**
曾据 `query.go:247` 的 `csvSafe` 只有公式注入防护，推断"服务端也会破列"并准备同步修。
核查后确认该判断错误：服务端用的是 **`csv.NewWriter`**（`query.go:97` / `:175`），
RFC 4180 转义由 Go 标准库完成；所谓"手工逗号拼接"是把 `[]string{...}` 多行字面量
（`query.go:111-132`）误读成了字符串拼接。**服务端不需要修改**，
`Mask.ets` 里那条错误的对照注释也已改正。两端转义责任不同：
客户端手工拼 → 自己转义；服务端标准库拼 → 标准库转义。

**服务端的回归防护（本次新增）**：`rdlink-console` 补了 3 个测试
（`internal/service/csv_export_test.go` + `csvsafe_internal_test.go`），
把"服务端不会破列"从**声称**变成**可证**：
- 含逗号/引号/换行的字段，用 `csv.NewReader` 反解必须**往返一致**且**字段数 == 表头数**
- 显式遍历**每一个**经 `csvSafe` 的列（共 9 个），防止"函数是对的但新加的一列漏接"。
  表格外既有的 `TestExportSessions_GuardsCSVInjection` 只覆盖 `fail_reason` 一列。
  `session_id` 因 `isSafeToken` 无法承载载荷、时间/枚举列不由外部输入生成，二者被刻意排除并写明理由

**客户端的静态守护（本次新增）**：`scripts/check-csv-arity.js`。
客户端表头是**手工维护的字符串数组**，往数据行加一列却忘加表头同样不会报任何错。
该脚本解析 `*_CSV_HEADER` 与对应数据行数组并比对列数（当前 19==19、11==11），
已接入 `verify.js` 作为第 4 项。找不到任何 CSV 构造时它会**报错退出**而非静默通过
（"检查器失明"比"检查器报错"危险得多）。

上述两个检查器都用**注入缺陷**验证过不是空转绿灯：服务端注入「漏接 csvSafe」「表头列漂移」，
客户端注入「数据行多加一列」「表头常量改名」——四种全部被拦住。

回归断言已加入 `scripts/logic-test/cases.ts`（6 条）与
`entry/src/ohosTest/ets/test/AuditService.test.ets`（含"数据行列数必须等于表头列数"的直接判据）。

### 2. 测试夹具中的真实生产地址（已修复）

敏感信息扫描在 `scripts/logic-test/cases.ts` 中命中一条**真实内网地址**，
已被替换为 RFC 5737 文档地址（`192.0.2.10` / `198.51.100.5` / `203.0.113.9` / `2001:db8::*`）。
扫描器同时改造为**注释感知 + RFC 5737/2606 豁免**，避免把"文档里举例的地址"
和"真在用的地址"同等对待（后者会让告警失去意义，进而被人习惯性忽略）。

### 3. ohosTest 首次过编译器：7 条错误（编译器计 8）（已修复）

**背景：M1 的离线自检根本没扫过 ohosTest 的编译可行性。**
`check arkts` 默认只扫 main 模块，`check-imports.js` 只证明"import 路径可解析、
符号存在"，而**匿名对象字面量、扩展名合规、泛型推断**这类问题它一律看不见。
M2 真机跑测试时第一次执行 `hvigor ohosTest`，一次性暴露：

| 位置 | 错误码 / 信息 | 根因 | 修法 |
|---|---|---|---|
| `test/AuditService.test.ets:99` | `10605038` `arkts-no-untyped-obj-literals` | `JSON.stringify({ results: [{…}] })` 用了匿名对象字面量 | 补 `BatchResultItem` / `BatchResponse` 接口 |
| `test/AuditService.test.ets:99` | `10605043` `arkts-no-noninferrable-arr-literals` | 数组元素类型不可推断（同上，同源） | 同上 |
| `mock/EnvFakes.ets:300,301`<br>`test/MockSanity.test.ets:154` | `10505001` `Property 'lastThrownMessage' does not exist` | 字段**声明**成 `private throwMessage`，但使用处与测试断言都写 `lastThrownMessage` | 声明改名为 `lastThrownMessage` 并去掉 `private`（测试要读） |
| `testrunner/OpenHarmonyTestRunner.ts:16,17` | `10605999` `Importing ArkTS files in JS and TS files is forbidden` | runner 用了 `.ts` 后缀（旧版模板如此） | **改名为 `.ets`** |

编译器最终计数 `ERROR:8`，其中 `10605999` 两条同源、`99:36/99:37` 两码同源。

三条必须记下来的教训：

1. **`check arkts` 不扫 ohosTest。** 「改完 main 后全绿」不等于「测试代码能编译」。
   以后 ohosTest 的改动必须单独跑 `devecocli build --modules entry@ohosTest`。
2. **`10605999` 的报错信息有误导性。** 它只说"禁止在 JS/TS 里 import ArkTS 文件"，
   **完全不提示"本文件应改名为 `.ets`"**，报错行也只指向那两行 import。
   已加离线闸门：`check-imports.js` 第 5 条规则（`.ts` 不得 import `@kit.*`/`@ohos.*`/相对 `.ets`）。
3. **测试驱动的分工写反了不会报错。** 原设计把 `Hypium.hypiumTest(...)` 与
   `import testsuite from '../test/List.test'` 放在 runner 里，与本版官方模板相反
   （官方在 `TestAbility.onCreate` 里驱动）。即使编译通过，TestAbility 被拉起后
   也**没有人驱动用例**，命令行只会看到一次"没有输出" —— 分不清"全过"还是"根本没跑"。
   已按官方模板改正，分工见 §二。

### 4. 真机首跑 87 条：7 个失败的全部根因（已修复）

**7 个失败里没有一个是产品逻辑缺陷** —— 4 个是测试自身的问题、1 个是替身等价性
缺陷、1 个是断言写错、1 个是替身注入开关空转。这张表本身就是"离线自检能覆盖什么、
不能覆盖什么"的实证：**这 7 条离线全绿**（149 断言 + 6 项检查），因为它们要么
依赖真机上的异步时序，要么要求替身与真实实现逐条对齐。

| # | 用例 | 报错 | 真实根因 | 归属 |
|---|---|---|---|---|
| 1 | `ConfigService：myId / deviceUuid 应稳定` | `expect true, actualValue is false` | 夹具 `makeCfg()` **刻意不接核心**（为了测降级），而 `myId()` 无核心时按设计返回空串 | 夹具漏接依赖 |
| 2 | `ConfigService：regenerateId 必须与旧值不同` | 抛 `核心服务尚未就绪…` | 同上 | 同上 |
| 3 | `AuditService：IP 打码：默认开启` | `expect 192.0.*.* equals 192.0.2.*` | 断言按"只遮末段"写；实现是"**保留前两段**"（`maskIp('203.0.113.9') → '203.0.*.*'`，已有 149 断言背书） | **断言写错** |
| 4 | `AuditService：补收尾` | `expect false, actualValue is true` | `MemoryStore.updateSession` 只 UPDATE 不插入；真实实现 UPDATE 未命中会 **insert 补写** | **替身等价性缺陷（假红）** |
| 5 | `SessionService：留痕写入失败也要继续连接` | `expect true, actualValue is false` | `MemoryStore.failInsertSession` **声明了但从未被读取** —— 空转旋钮，注入根本没生效 | 替身注入未接线 |
| 6 | `SessionService：重复收尾不覆盖第一次结果` | `expect 2 equals 0` | `onCoreSessionEnd` **刻意不 await** `finishCurrent`，断言抢跑读到了 `newSessionRecord` 预置的 `INTERRUPTED(2)` | 测试竞态 |
| 7 | `SessionService：init 后核心回调已注册齐全` | `expect 10 equals 7` | `want` 清单漏了 `videoFrame / cursor / clipboard`，实际注册 10 个 | 测试清单不全 |

两点值得单独拎出来：

**① 失败 6 的读法。** `expect 2 equals 0` 看起来像"幂等守卫失效"，实际是
`result = INTERRUPTED` 这个**有意预置的初值**在作祟（`newSessionRecord` 注释：
进程被杀时该记录应以"中断"留在库里，而不是伪装成成功）。断言必须等回调链跑完 ——
测试里新增的 `drainMicrotasks()` / `waitSessionResult()` 就是为此写的，注释已说明
"这一步为什么必须存在"。

**② 失败 4 的方向性。** 本文档原先把"`updateSession` 不隐式插入"写成替身的**优点**
（理由："否则会掩盖收尾更新写错键"），但它与真实实现相反 —— 属**替身比真实实现更严**，
制造的是**假红**。修正后，错键的检测改成断言"行数不得变多"（`MockSanity` 已覆盖）。
教训：**替身任何"更严格"的行为都必须先在真实实现里找到依据**，否则就是自己发明语义。

修复后用例总数 87 → **90**：`ConfigService` +2（把"未接核心时的降级"从隐含依赖
升级为显式断言），`MockSanity` 的 1 条拆成 2 条（补写语义 + 原地更新语义）。

---

## 四、敏感信息闸门

```bash
node scripts/scan-secrets.js              # 全工程
node scripts/scan-secrets.js --quiet      # 只输出 CRITICAL/HIGH
```

退出码 0 = 无 CRITICAL/HIGH；1 = 存在需要处理的内容（可直接用于提交门禁）。

设计要点：

- **分级**：CRITICAL / HIGH / MEDIUM / INFO，不是一刀切；
- **注释感知**：IP / 凭据字面量只在"代码部分"生效；但私钥、云厂商 Key、JWT
  例外 —— 它们出现在注释里同样是真泄漏；
- **文档地址豁免**：RFC 5737（`192.0.2.0/24`、`198.51.100.0/24`、`203.0.113.0/24`）
  与 RFC 2606（`example.com` 等）按定义不是真实地址；
- **行内豁免**：同一行出现 `scan-allow` 即跳过，理由留在代码里可评审。

两处**在 M2 真机阶段才暴露、已修**的噪声源（噪声会让真命中被顺手忽略，必须治）：

- **IPv4 规则收紧到"八位组必须 0–255"。** 原先用 `\d{1,3}`，把 DevEco 版本号
  `26.0.0.821` 之类的串当成公网 IP，一次跑出 7 条 INFO 全是误报。
  改动后用**正负样本注入实测**过：`10.1.2.3` / `192.168.1.100` / `172.20.5.5` /
  `172.31.255.254` → HIGH，`8.8.8.8` → MEDIUM，而 `26.0.0.821`、`1.2.3.999`、
  `999.1.1.1`、RFC 5737 的 `192.0.2.10` / `198.51.100.5` 全部正确放行。
- **排除 `.cache/`**（TypeScript 增量编译缓存 `.tsbuildinfo`）。它是一堆哈希与数字的
  拼接，会被"手机号"规则整片命中，实测一次跑出 10 条 MEDIUM 全是缓存内容。
  同时把 `/.cache/` 加进 `.gitignore`。

当前状态：92 个文件，**CRITICAL=0 HIGH=0 MEDIUM=0 INFO=0**。

---

## 五、M1 结束时仍未验证的部分（不要误认为已完成）

> **M2 进展回填（2026-09-20）**：下表前三行已在 M2 真机阶段闭环 ——
> HAP 打包 ✅（`entry-default-signed.hap` 2.6 MB）、`libentry.so` NAPI 符号 ✅
> （随包产出，桥接表 27/27 一致）、真机 UI ✅（Mate X5 上装机启动，`Smoke: PASS`，
> 截图存档 `docs/evidence/m2-device-run.jpg`）。**ohosTest 也已真机跑通：90/90 通过**
> （`docs/evidence/m2-ohosTest-90pass.log`）。
> 后三行仍为未验证 —— 它们要等 Rust 交叉编译与真实控制台/被控端接入。

| 项 | M1 结束时 | 说明 |
|---|---|---|
| HAP 能否成功打包 | ⚠️ → ✅ M2 已闭环 | M1 时本机无 hvigor / SDK |
| `libentry.so` 的 NAPI 符号是否齐全 | ⚠️ → ✅ M2 已闭环 | 桩实现在 `RDLINK_CORE_ABSENT` 下已实际编译过 |
| 真机 UI 渲染与交互 | ⚠️ → ✅ M2 已闭环 | 83 个 ArkTS 文件全部过了编译器（`check arkts` 0 error） |
| Rust 核心静态库链接 | ❌ 未验证 | 见 `docs/M0-verification.md`：`ring` / `openssl-sys` 仍是阻塞项 |
| 与自托管控制台的真实 HTTP 交互 | ❌ 未验证 | 单元测试用的是脚本化响应，未跑过真实 `rdlink-console` |
| 与 Windows 被控端的协议互通 | ❌ 未验证 | R-02 仍未闭环 |

`README` / `NOTICE`（非官方分支声明）/ 发布流程文档仍待补。
