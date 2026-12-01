# M2 · 首次进入编译器：24 条错误的定位与修复

> 记录时间：2026-09-20
> 触发条件：本机装好 DevEco Studio，第一次对 13733 行 ArkTS 跑真编译器
> 结论：**这套代码在纯静态校验下"全绿"了很久，但真编译器一上来就抓出 23 条硬错误。**

## 1. 这件事本身是最重要的结论

本工程在此之前有一整套离线自检，长期保持全绿：

- `verify.js` 6 项（含 149 条纯逻辑断言）
  —— 首轮编译时只有 5 项，NAPI 桥校验是事后补的（见本文第 7 节）
- `check-contracts.js` 56 文件 / 70 接口 / 23 实现类 / 327 成员
- `check-imports.js` 分层约束（SL-1 / SL-2）
- `check-csv-arity.js` CSV 列数
- `scan-secrets.js` 90 文件敏感信息

**这 5 项在首轮编译出 23 个 error 的同时，依然全部通过。**

原因不复杂：它们检查的是"结构、约束、字面量、正则"，而编译器检查的是
"类型、签名、API 是否存在"。前者能防住退化，**防不住对 SDK 的错误假设**。

所以 `scripts/check-toolchain.js` 结尾那句提醒不是客套话：
> 本套检查**不能**替代 ArkTS 编译与真机验证。

## 2. 环境（与上一版计划的偏差）

| 项 | 计划（M2 文档原值） | 实际装上 |
|---|---|---|
| DevEco Studio | 6.1.1.300 | **26.0.0.821**（`build.txt` = DS-261.23567.138.36.2600821） |
| SDK | 6.1.1.125 / API 24 | **HarmonyOS 26.0.0 / API 26** |
| hvigor | 6.24.2 | **6.26.4** |
| ohpm | 6.1.2.268 | 随 Studio 分发 |
| 安装路径 | 建议 `E:\DevEcoStudio` | `E:\DevEcoStudio\DevEcoStudio` |

### 2.1 SDK 里就带了 NDK

`sdk/default/openharmony/native/` 下有 `llvm/`、`sysroot/`、`build-tools/`。

这解掉了 M0 报告里卡住 Rust 交叉编译的两个点：
- `ring` 报 `cc not found` → 现在有 `aarch64-unknown-linux-ohos-clang`
- `openssl-sys` 缺 sysroot → 现在有 `sysroot/`

（本次尚未真正跑交叉编译，M3 验证。）

## 3. 版本三件套的校准：靠实测，不靠猜

`modelVersion` 必须是**所装 SDK 的平台版本**（26.0.0），不是 hvigor 版本（6.26.4），
两者容易混。三处必须一致：

- `oh-package.json5` → `modelVersion`
- `hvigor/hvigor-config.json5` → `modelVersion`
- `build-profile.json5` → `compileSdkVersion` / `targetSdkVersion` / `compatibleSdkVersion`

**权威取值怎么拿**（不要靠记忆）：

```
devecocli create --project-path <临时目录> --app-name TplProbe
```

它生成的是官方脚手架工程，直接抄 `oh-package.json5` 与 `hvigor-config.json5` 即可。
实测结果：`modelVersion = 26.0.0`，且**新版模板已不再显式写 `compileSdkVersion`**。

本工程在此基础上做两处有意收窄，原因是真机 ALT-AL10 是 API 23：

```
compileSdkVersion   : "26.0.0"      // 本机只装了 API 26，编译只能用这个
targetSdkVersion    : "6.1.0(23)"   // 行为语义按真机版本走
compatibleSdkVersion: "6.0.0(20)"   // 必须 ≤ 真机 API 23，否则 HAP 装不上
```

校验：`node scripts/check-toolchain.js` → 阻塞项 0。

### 3.1 官方模板已不再生成 hvigorw wrapper

`devecocli create` 产出的工程里**没有** `hvigorw` / `hvigorw.bat` /
`hvigor/hvigor-wrapper.js`。构建入口由工具链自带：

```
<Studio>/tools/hvigor/bin/hvigorw.js
```

所以 `check-toolchain.js` 里"工程内缺 wrapper"这一条已从 warn 改为
"找到工具链侧入口即算通过"——旧版 DevEco 的验收标准在本版本上不适用。

## 4. 24 条错误：分类与修法

首轮 `devecocli check arkts` 结果：**24 error / 303 warning**，覆盖 8 个文件。
其中第 24 条是配置残留（`hvigor-config.json5` 还写着 6.1.1），改完即消失。

### A 类 · API 名称与归属（4 条）

| 位置 | 错误 | 根因 | 修法 |
|---|---|---|---|
| SystemServiceImpl:27 | `@kit.AbilityKit` 无 `backgroundTaskManager` | Kit 归属错 | 改从 `@kit.BackgroundTasksKit` 导入 |
| SystemServiceImpl:90 | `wantAgent` 无 `WantAgent` 成员 | 类型是 Kit 顶层导出 | `import { WantAgent }`，写 `WantAgent` 而非 `wantAgent.WantAgent` |
| SystemServiceImpl:134 | `abilityAccessCtrl` 无 `PermissionRequestResult` | 同上 | `import { PermissionRequestResult }` |
| EnvImpl:297 / 338 | `huks.encryptData` / `decryptData` 不存在 | **用了已不导出的旧接口** | 改三段式 `initSession` → `finishSession` |

关于 HUKS：现行 SDK 只导出 `generateKeyItem` / `isKeyItemExist` /
`initSession` / `updateSession` / `finishSession`。单段短数据不需要
`updateSession`，`initSession` 拿到 handle 后直接 `finishSession` 送数据即可：

```ts
const session: huks.HuksSessionHandle = await huks.initSession(ALIAS, initOpts);
const finOpts: huks.HuksOptions = { properties: [], inData: utf8Encode(plain) };
const res: huks.HuksReturnResult = await huks.finishSession(session.handle, finOpts);
```

### B 类 · 类型与字段（8 条）

**① DTO 字段名张冠李戴（6 条，AccountServiceImpl:284-286）**

`ConsoleLoginResponse` 的真实结构是（`model/Dto.ets:127`）：

```ts
{ token, expires_at, token_type, account: { id, username, display_name?, role } }
```

而代码里写的是 `parsed.accountId` / `parsed.accountName` / `parsed.expiresAt` —— 三个字段都不存在。
服务端用 snake_case，且账号信息嵌在 `account` 对象里。

**② Buffer 不是 Uint8Array（3 条，EnvImpl）**

```ts
buffer.from(s, 'utf-8')   // 静态类型是 Buffer
```

而 HUKS 的 `HuksParam.value` / `HuksOptions.inData`、`cryptoFramework.DataBlob.data`
都要 `Uint8Array`。**ArkTS 不接受 Buffer 顶替 Uint8Array**，且这不是 `as` 能解决的
（`as` 只做同族收窄）。改用 `util.TextEncoder().encodeInto()` /
`util.TextDecoder().decodeToString()`，出入参天然是 `Uint8Array`。

**③ 结构类型标注（1 条，SessionServiceImpl:132）**

```ts
const err: Error = toAppError(e, ErrCode.CORE);   // ✗ arkts-no-structural-typing
const err: AppError = toAppError(e, ErrCode.CORE); // ✓
```

ArkTS 禁止结构类型：把 `AppError`（自己定义的类）标注成内置 `Error` 会被判为结构赋值。

**④ 一个成员无法同时满足两个不兼容基类型（1 条，PreferencesPrefBackend:49）**

原写法 `implements IPrefBackend, IKv`：
- `IKv.getString(key)` 单参
- `IPrefBackend.getString(key, def)` 双参

两者同名不同签名，ArkTS 直接拒绝。而 `IKv` 全工程没有任何使用点，属历史遗留，
故去掉该 implements。

### C 类 · ArkUI 属性（6 条）

| 位置 | 错误 | 修法 |
|---|---|---|
| AuditPage:421/444/504、ControlBar:103、SettingsPage:171 | `SelectAttribute` 无 `fontSize` | 改通用属性 `.font({ size: 12 })` |
| SessionPage:137 | 自定义 `@State scale` 与 `CustomComponent` 内置属性同名 | 改名 `zoomScale`（对应 `.scale()` 修饰器是内置的） |

注意 C 类里 `.fontSize()` 在 `Text` / `Button` 上是合法的，**只有 `Select` 不支持**，
所以不能全局替换。

### D 类 · 装配点（1 条）

`Bootstrap:103` 调 `cfg.setCoreBridge(core)`，但 `cfg` 声明为 `IConfigService`，
而该方法只存在于 `ConfigServiceImpl`。

修法选择值得记一笔：**不把 `setCoreBridge` 加进 contract**，而是把 `cfg` 的声明类型
改成具体类 `ConfigServiceImpl`。理由是 `setCoreBridge` 是装配期专有的延迟注入方法，
写进 contract 会强迫每个实现类都去实现它。这也与同文件下方
`audit.setTokenSource()` / `audit.setAccountService()` 的既有写法一致
（那两个的接收者本来就是以具体类型持有的）。

### 最终结果

```
ArkTS check → No errors found in 45 file(s).   (306 warnings)
```

306 条 warning 全是两类，均不阻塞构建：
- `'showToast' / 'pushUrl' / 'back' has been deprecated`（改用 UIContext 版 API）
- `Function may throw exceptions. Special handling is required.`（需 try/catch）

## 5. 向 SDK 取证的方法（比记 API 更可靠）

本次每条修复都先在 SDK 的 `.d.ts` 里找到证据才动手，套路固定：

```
SDK = E:/DevEcoStudio/DevEcoStudio/sdk/default/openharmony/ets/api

# 1) 某命名空间到底导出了什么
grep -n "^export\|^declare namespace" $SDK/@ohos.app.ability.wantAgent.d.ts

# 2) 函数有哪些重载（参数个数、类型）
grep -n "function updateBackgroundRunning" $SDK/@ohos.resourceschedule.backgroundTaskManager.d.ts

# 3) Kit 里到底有哪些成员（避免 Kit 归属错误）
grep -o "export {[^}]*}" $SDK/../kits/@kit.BackgroundTasksKit.d.ts
```

**字符串枚举值**（如长时任务的 `bgModes: string[]`）在 `.d.ts` 里查不到，
要去 module.json5 的校验 schema：

```
sdk/default/openharmony/toolchains/configcheck/configSchema_rich.json
  → abilities[].backgroundModes.items.enum
  = dataTransfer / audioPlayback / audioRecording / location /
    bluetoothInteraction / multiDeviceConnection / wifiInteraction / voip / taskKeeping
```

顺带确认了 `module.json5` 里声明的 `backgroundModes: ["dataTransfer"]`
与代码里 `updateBackgroundRunning(ctx, [BACKGROUND_MODE_DATA_TRANSFER])` 一致。

> 另一条被排除的写法：`updateBackgroundRunning` 的重载是 `(context, bgModes: string[])`，
> **不是** `(context, BackgroundMode, WantAgent)`。后者是 `startBackgroundRunning` 的形状，
> 照抄会得到 "Expected 2 arguments, but got 3"。

## 6. 构建阶段：第 25 个缺陷，藏在 CMake 的相对路径里

`devecocli check arkts` 过了不代表能出包。第一次 `devecocli build --build-mode debug`
照样失败，卡在 native 构建：

```
Execution failed for task 'default@BuildNativeWithNinja'.
.../entry/src/main/cpp/napi_init.cpp:34:10: fatal error: 'rustdesk_core.h' file not found
```

### 根因：`../../../` 少了一级

`entry/src/main/cpp/CMakeLists.txt` 原本写的是：

```cmake
include_directories(... ${CMAKE_CURRENT_SOURCE_DIR}/../../../core/include)
set(RDLINK_CORE_LIB "${CMAKE_CURRENT_SOURCE_DIR}/../../../core/librustdesk_core.a")
```

本文件在 `entry/src/main/cpp/`，到工程根要上**四级**
（cpp → main → src → entry → 工程根），三级实际落到 `entry/core/`。

这一个错带来**两层后果**，且都不报"路径写错"：

| 后果 | 表象 |
|---|---|
| `core/include/rustdesk_core.h` 找不到 | native 构建 fatal error，整个 build 失败 |
| `core/librustdesk_core.a` 永远探测不到 | `RDLINK_CORE_ABSENT` 恒为真——CMakeLists 头部承诺的"放入 .a 即自动启用真实核心"**从未生效** |

第二层更值得记：它不让任何东西报错，只是让桩模式永久生效。
若没发现，到 M3 放好交叉编译产物后仍会走桩，然后花大量时间怀疑 Rust 侧。

**教训**：CMake 的相对路径写错不会报错，只会静默指向别处。
凡是靠相对路径定位的东西，都要在构建日志里确认它**实际解析到了哪**
（构建日志里那段 `-I` 参数就是答案）。

修法是收进一个变量并写明深度：

```cmake
# 本文件在 entry/src/main/cpp/，到工程根上四级
set(RDLINK_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../core")
include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include
                    ${RDLINK_CORE_DIR}/include)
set(RDLINK_CORE_LIB "${RDLINK_CORE_DIR}/librustdesk_core.a")
```

### 结果：HAP 产出成功

```
> hvigor Finished :entry:default@CompileArkTS... after 1 min 2 s 206 ms
> hvigor Finished :entry:default@PackageHap... after 6 s 443 ms
> hvigor WARN: No signingConfig found for product default
> hvigor BUILD SUCCESSFUL in 2 min 24 s 325 ms
```

产物 `entry/build/default/outputs/default/entry-default-unsigned.hap`（2.4 MB）：

```
libs/arm64-v8a/libentry.so         88688    ← NAPI 桥真的编进去了
libs/arm64-v8a/libc++_shared.so  1262504
ets/modules.abc                   774164    ← 编译后的 ArkTS
module.json / resources.index / resources/base/...
```

`No signingConfig found` 属预期：debug 未配签名，故产出 `-unsigned.hap`。
要装真机需先登录华为账号生成调试签名
（`devecocli auth login` → `devecocli signature generate`）。

### 一处假设被实测否掉

`import core from 'libentry.so'`（CoreBridgeImpl.ets:24）按常见文档需要在
`entry/oh-package.json5` 的 dependencies 里声明
`"libentry.so": "file:./src/main/cpp/types/libentry"`。
本工程没有那一行，而 ArkTS 编译与 HAP 打包都**正常通过** ——
说明 hvigor 对 `src/main/cpp/types/<name>/` 有约定式识别，不需要显式声明。
（仅记"实测如此"，换版本需重测。）

## 7. 新增第 6 项校验：NAPI 桥一致性

`index.d.ts`（ArkTS 侧契约）与 `napi_init.cpp` 的
`napi_property_descriptor desc[]`（真正的导出表）必须逐名对应，
而**编译器两边都不提示**：

- d.ts 多声明 → 编译通过，运行期拿到 `undefined`，调用即抛 `is not a function`
- cpp 多导出 → 纯冗余，ArkTS 侧永远看不到

`scripts/check-napi-bridge.js` 对两侧名字集合做双向差集，已接入 `verify.js`
（现为 6 项，点击即知）。策略与其它校验器一致：找不到导出表、或解析出 0 项时
**直接报错退出**，绝不静默判成"两侧都空"——那会把不一致伪装成通过。

实测：两侧各 27 项，一致。

## 8. 剩下的事

- ~~用 `devecocli check compat` 查真机低版本兼容~~ —— **此路不通**，别再花时间：
  该命令要求 `--target-version` **晚于** `--source-version`（实为跨版本**升级**检查），
  传 `26.0.0(26) → 6.1.0(23)` 被直接拒绝。
  反向跑 `6.1.0(23) → 26.0.0(26)` 得到 **876 条**"26 相对 23 的接口变更"
  （大量是 `CommonMethod<T>` 的「ArkUI 接口新增仅支持 Stage 模型」约束），
  与"本工程是否用了高于真机 API 的接口"**不是一回事**；且 C++ 扫描还会超时
  （`error[20004] C++ JAR scan timed out, marking as failed`）。
  要查真机兼容性，只能装对应低版本 SDK 编译，或真机实测。
- `devecocli auth login` + `signature generate`：出可装真机的 HAP（**当前唯一人工前置**）
- 真机跑 ohosTest 的 87 条用例
- Rust 核心交叉编译（NDK 已随 SDK 到位：`sdk/default/openharmony/native/`），
  放好 `.a` 后要确认 CMake 那条 WARNING 消失 —— 即"自动切换真实核心"真的生效
