# M2 前置：鸿蒙工具链安装指引

> 本文记录**装什么版本、为什么是它、装完怎么验收**。
> 写完时状态：本机无任何鸿蒙工具链，`scripts/check-toolchain.js` 报 1 个阻塞项。

## 0. 先说结论

| 项 | 值 |
|---|---|
| 装什么 | **DevEco Studio 6.1.1 Release，版本号 `6.1.1.300`** |
| 从哪下 | https://developer.huawei.com/consumer/cn/download/ （**必须登录华为账号**） |
| 装到哪 | 建议 `E:\DevEcoStudio`（**路径不能有中文或空格**） |
| 自带什么 | 配套 SDK `6.1.1.125 (API 24)`、Hvigor `6.24.2`、ohpm `6.1.2.268` |
| 验收 | `node scripts/check-toolchain.js` 显示「阻塞项 0 个」 |

## 1. 为什么是 6.1.1，而不是最新的 26.0.0

不是"保守"，是三个具体约束的交集：

**① 与工程现有配置精确匹配。** 工程 `build-profile.json5` 写的是
`compileSdkVersion "6.1.1(24)"`。SDK 是从 6.0.0(20) 起**内置**在 DevEco Studio 里的
（`Help > About HarmonyOS SDK` 可查），装 26.0.0 拿到的内置 SDK 是 API 26，
要编译 `compileSdkVersion 6.1.1(24)` 就还得额外补装 API 24 的 SDK。
装 6.1.1 则开箱即用。

**② 与真机同代。** 真机是 `ALT-AL10 / HarmonyOS 6.1.0.135`（**API 23**），
来自 `/e/dev-tools/phoneLog/` 里的实机日志。6.1.1(24) 与它同代，
`compatibleSdkVersion 6.0.0(20)` 覆盖 API 23，没有跨大版本的行为差异风险。

**③ 恰好是 `deveco-cli` 高级功能的门槛。** 官方对 `devecocli` 的版本要求是阶梯式的：

| 功能 | 最低要求 | 6.1.1 是否满足 |
|---|---|---|
| 基础 build / run / check arkts | Studio ≥6.0.0 | ✅ |
| `check lint --format/--output-path` | Studio ≥6.1.0 | ✅ |
| `emulator` 全套 | Studio ≥6.1.0 | ✅ |
| **`run --apply`（增量部署）** | Studio ≥6.1.1 | ✅ **刚好** |
| **`run --hotreload`（热重载）** | Studio ≥6.1.1 | ✅ **刚好** |

选 6.1.0 会丢掉热重载与增量部署——那是日常迭代最省时间的两条命令。

**代价**：6.1.1 官方标注是"按需使用"，26.0.0 才是"推荐使用"。
如果下载中心只给最新版，告诉我，我把工程三处 `modelVersion` /
`compileSdkVersion` 改为 26.0.0（约 5 分钟），改完同样能跑。

## 2. 下载时的三个坑

1. **必须登录华为账号，且需实名认证**（官方论坛原话："请前往下载中心，登录华为账号后下载"）。
   这一步无法由 AI 代劳。
2. **认准版本号 `6.1.1.300`**。6.1.1 有三个构建：
   `.280`（2026-05-26 首发）、`.290`（06-30 Patch）、`.300`（07-29 Patch）。
   取最新的 `.300`；只要版本号是 `6.1.1.x` 都可以，工程配置不用改。
3. **页面若只显示 26.0.0**，说明它在推最新版，去"历史版本"找 6.1.1。

## 3. 安装时的硬要求

- **安装路径必须纯英文、无空格、无特殊符号**。官方明确警告：否则会导致编译报错或模拟器闪退。
  默认路径 `C:\Program Files\Huawei\DevEco Studio` 是**带空格**的。
  建议改成 `E:\DevEcoStudio`（E 盘剩余 212G；官方要求预留 100G）。
- 磁盘空间：官方要求 **100GB 以上**可用。C 盘剩 286G、E 盘剩 212G，都够。
- 勾选 `Add "bin" folder to PATH`（可选，方便命令行调用）。
- 首次启动时会自动下载配套 SDK，**这一步要联网**，且需要再登录一次华为账号。

## 4. 装完后的验收顺序

```bash
# ① 工具链自检（本机脚本，装前报 1 个阻塞项，装后应报 0 个）
node scripts/check-toolchain.js

# ② 用 DevEco Studio 打开本工程，让它 Sync 一次
#    目的：自动生成工程缺的 hvigor wrapper（hvigorw / hvigorw.bat /
#    hvigor/hvigor-wrapper.js）与 local.properties。
#    自检脚本里这两项目前是"待办"，Sync 后应变成 ✓。

# ③ 第一次真正的 ArkTS 编译检查
#    这是 M1 那 13733 行 ArkTS 第一次进编译器 —— 此前它只过了自写的静态检查
devecocli check arkts

# ④ 编译打包
devecocli build

# ⑤ 真机部署（需先认证 + 生成签名）
devecocli device list          # 确认真机已连（需打开开发者模式与 USB 调试）
devecocli auth login           # 登录华为账号
devecocli signature generate   # 生成调试签名
devecocli run                  # 安装 + 启动 + 自带 smoke check
```

`devecocli` 的调用方式（本机装在隔离目录，不在 PATH）：

```bash
NODE="C:/Users/ABC/.workbuddy/binaries/node/versions/22.22.2-3/node.exe"
CLI="C:/Users/ABC/.workbuddy/binaries/node/workspace/node_modules/@deveco/deveco-cli/dist/cli.js"
"$NODE" "$CLI" <命令>
# 例如： "$NODE" "$CLI" check arkts
```

> ⚠️ 用 Windows 风格路径（`C:/...`）。在 Git Bash 里传 `/c/Users/...` 会被 Node
> 当成相对当前盘符的路径（解析成 `D:\c\Users\...`）而报 MODULE_NOT_FOUND —— 已实测踩到。

## 5. 已经准备好、装完即可用的东西

| 东西 | 说明 |
|---|---|
| `@deveco/deveco-cli` 1.3.3 | 已装在隔离目录（`C:\Users\ABC\.workbuddy\binaries\node\workspace`），250 个依赖，无需重装 |
| `scripts/check-toolchain.js` | 工具链自检。**新增**，会比对三处 `modelVersion` 是否一致 |
| `hvigor/hvigor-config.json5` | **新增**。此前完全缺失，hvigor 无法定位构建引擎版本 |
| `code-linter.json5` | **新增**。含 `@security/no-unsafe-aes`、`no-unsafe-hash` 等规则，正好管住本工程的 HUKS 加密用法 |
| `modelVersion` 统一为 `6.1.1` | `oh-package.json5` 原为 `6.0.0`（与 `hvigor-config` 不一致，会报 mismatch） |
| `@ohos/hypium` 升到 `1.0.25` | 原 `1.0.21`，对齐官方模板 |

## 6. 装完后预期会遇到的第一批问题（提前备案）

按可能性排序，都是**首次编译必然要处理**的：

1. **`modelVersion mismatch`** —— 若装的确非 6.1.1。修法：用 DevEco 新建空工程，
   抄它的 `modelVersion` 与三个 `*SdkVersion`，覆盖到本工程同名位置。
2. **NAPI / CMake 报错** —— `entry/src/main/cpp/CMakeLists.txt` 会尝试编译 `libentry.so`。
   当前 `core/` 下没有 `librustdesk_core.a`，走的是 `RDLINK_CORE_ABSENT` 桩构建。
   若桩构建都不通过，先在这里解决，别急着碰 Rust 交叉编译。
3. **`cc not found` / sysroot 缺失（Rust 侧）** —— 这是 M0 报告里 `ring` 与 `openssl-sys`
   的失败根因，需要 SDK 的 native 目录提供 clang 与 sysroot。
   工具链装好后这一项**可能自动解决**，届时重跑 M0 的交叉编译验证。
4. **真机装不上 / 签名不一致** —— `devecocli run --uninstall` 或
   `devecocli signature generate --force`。

## 7. 本机侧未被工具链覆盖的部分

装 DevEco **不会**改变的事实（避免误判为"装完就万事俱备"）：

- `scripts/verify.js` 的离线校验**不是"编译期替代品"**（实锤见 `docs/M2-first-compile.md`：
  全绿状态下首次进编译器仍报 24 个 error）。装完 DevEco 后它们照样有用，
  但定位是「防退化 + 结构约束」，**不能**用来证明"能编译通过"。
  （跑得快、无需设备），不会被替代。
- `ohosTest` 里那 **87 个 Hypium 用例**需要 `hdc` + 真机才能真正执行。
  装完工具链后它们是**第一个该跑的东西**。
- 33 个页面/view 的真实 UI 渲染、与自托管控制台的真实 HTTP、与 Windows 被控端的协议互通，
  都必须上真机才知道。
