# M2 · 调试签名链路（装真机 / 跑 ohosTest 的前置）

> **结论先行：全链路已闭环 ✅（2026-09-20 20:5x 收尾）**
> 登录 ✅ → 实名 ✅ → 团队 ✅ → 工具链 ✅ → 设备 ✅ → 签名生成 ✅ → 真机安装启动 ✅
> → 真机 ohosTest **90/90 通过** ✅。
>
> **提交状态（2026-09-20 18:2x）**
> `devecocli signature generate --product default` → `EXIT=0`，
> `Signature generation completed successfully.`，生成
> `.p12 / .csr / .cer / .p7b` 四件（落在 `~/.ohos/config/`），并把 `signingConfigs`
> 写回 `build-profile.json5`；随后 `build` 的 `SignHap` 真的执行了 12.3 s
> （此前无签名配置时是 4 ms 直接跳过 —— 这是"签名真的生效"的判据）。
> `run` 装机 → `App installed successfully` → `start ability successfully` → **`Smoke: PASS`**。
>
> 三个关键卡点（全部人工在 AGC 网页办，CLI 绕不过）：
> 1. **开发者实名**：手机上的"已实名"是消费者实名，与 AGC 要的是两套（§3.2）；
> 2. **团队**：随实名自动出现，不需单独申请（§3.0）；
> 3. **设备**：USB 直连真机**不算"有设备"** —— CLI 本地校验只认模拟器
>    （`serial.startsWith("127.0.0.1:")`），必须先在 AGC 网页注册 UDID（§4）。
>
> 实名生效的硬证据：报错从 `REALNAME_REQUIRED` **前移**到 `DEVICE_MISSING`（§3.5）；
> 设备注册生效的硬证据：debug 日志由 `no cloud devices found` 变为
> `1 device(s) found in AGC cloud, skipping local device check`（§4.3）。

---

## 1. 为什么需要签名

HarmonyOS NEXT 真机不装未签名或自签名的 HAP：设备会校验证书链（华为根证书）以及
profile 内的**设备 UDID 白名单**。SDK 里那套 OpenHarmony 自签材料
（`toolchains/lib/OpenHarmony.p12` + `UnsgnedDebugProfileTemplate.json` + `hap-sign-tool.jar`）
只适用于 OpenHarmony 设备，**装不上 HarmonyOS 真机**，不要拿它绕。

所以正路只有一条：由 AGC（AppGallery Connect）签发调试证书与 profile。

## 2. 已完成：登录

```bash
devecocli auth login
```

实测行为（读 CLI 源码确认，不是猜的）：

| 环节 | 实情 |
|---|---|
| 交互 | 先打印 `Press Enter to open browser for login...`，**等一个回车**才继续 |
| 无 TTY 时 | 代码里**没有** `isTTY` 检查，所以管道喂一个换行即可：`{ printf '\n'; sleep 620; } \| devecocli auth login` |
| 登录方式 | **本地回调式**：CLI 起本地 HTTP 服务 → `cmd /c start` 打开浏览器 → 认证后回调 `localhost:<随机端口>`。**必须在同一台机器上用浏览器完成** |
| 地址 | `https://cn.devecostudio.huawei.com/console/DevEcoIDE/apply?port=<port>&appid=1009&code=<随机secret>` |
| 超时 | `LOGIN_TIMEOUT_MS = 600000`（10 分钟） |
| 落地 | JWT 存 `~/.config/deveco-cli/`，有效期 30 天（`TOKEN_VALIDITY_DAYS`） |

结果：`Login successful. Logged in as heyo****.`，`devecocli auth status` 可复核。

### ⚠️ 前置：`devecocli` 不在 PATH

本机是**隔离安装**（包在 node 工作区里，没有全局安装），直接敲 `devecocli` 会：

```
bash: devecocli: command not found
```

已放一个快捷入口 `C:\Users\ABC\.local\bin\devecocli`（该目录在 Git Bash 的 PATH 中），
它封装了 node + 包内 `cli.js`，并预设 `DEVECO_CLI_STUDIO_PATH`。现在可直接：

```bash
devecocli --version      # 1.3.3
devecocli auth status
```

> 注意：该目录只对 **Git Bash / MSYS** 生效。cmd / PowerShell 里仍不可用
> （Windows 用户 PATH 目前只有 `D:\Program Files\nodejs\`）——
> 需要的话把 `C:\Users\ABC\.local\bin` 加进 Windows 用户 PATH 即可。
`auth team list` 返回 `No teams found` —— **注意这不是"个人账号的正常现象"**，
`checkTeamInfo` 是硬要求，详见 §3.0。

## 3. 第一道卡点：账号未实名（✅ 2026-09-20 已解除）

**当时**的报错：

```
$ devecocli signature generate --product default
Users without real-name verification are not supported.
Complete real-name verification in AppGallery Connect.
EXIT=1
```

这不是本地判断，是 CLI 错误码表里的 `REALNAME_REQUIRED`，即 **AGC 服务端拒绝**。

**✅ 2026-09-20 已办结**：用户以「个人开发者 · 人脸识别认证」完成开发者实名（即时通过），
`auth logout` + `auth login` 后该报错**立即消失**，报错前移到下一项 `DEVICE_MISSING`。

实证三连（互为佐证，说明确实生效而非错觉）：

| 证据 | 实名前 | 实名后 |
|---|---|---|
| `signature generate` 报错 | `REALNAME_REQUIRED` | `DEVICE_MISSING`（前移一项） |
| `auth team list` | `No teams found` | `80086000310838040  何友土` |
| `preflight` 走到第几项 | 第 2 项即挂 | 直接走到第 5 项（设备） |

> 关于"是不是同一个账号"：AGC 实名回执上的用户名是 `youtu**@hzneinnovation.com`、
> 类型「个人用户」；而 CLI 侧 `auth status` 显示 `heyo****`、团队名 `何友土`。
> 两个字符串不同但**归属同一账号** —— 团队列表是本账号实名后才由 AGC 生成的
> （§3.0 预判已证实），实名不是该账号则不可能出现。

### 签名前的校验顺序（读 `preflight()` 源码，顺序固定）

前一项不过，后面的**根本不会检查** —— 所以"报错只提实名"不代表设备等项没问题：

| 序 | 校验项 | 内容 | 当前 |
|---|---|---|---|
| 1 | `checkLogin` | 登录态 | ✅ 通过 |
| 2 | `checkRealname` | 账号实名 | ✅ 通过（本日办结） |
| 3 | `checkTeamInfo` / `checkTeamId` | 团队（**硬要求，`teamList.length > 0`**） | ✅ 通过，团队自动出现 |
| 4 | `initToolchain` | 签名工具链 | ✅ 通过 |
| 5 | `checkDevice` | 设备（见 §4，只认模拟器/云侧已注册设备） | ❌ **卡在这里** |
| 6 | 项目检查 | 工程目录 / product / bundleName / Java / HapSignTools | 未走到 |
| 7 | `checkRegion` | 账号注册地须为中国大陆 | 未走到 |

### 3.0 ✅ 预判被证实：团队随实名自动出现（原本是第二堵墙）

`checkTeamInfo` **不是可选检查**：

```js
async checkTeamInfo(fail) {
  if (!await this.ensureUserInfo()) return fail(TEAM_INFO_FAILED);
  try { if ((await gr()).teamList.length > 0) return { passed: true }; }   // ← 必须 ≥1 个团队
  catch (e) { return fail(TEAM_INFO_FAILED); }
  log("[EnvCheck] No teams found for current user");
  return fail(TEAM_INFO_FAILED);                                          // ← 0 个团队 = 阻断
}
```

其中 `gr()` 就是 `listTeams()`，与 `devecocli auth team list` 同一个数据源。
实名**前**实测（当时确实是 0 个团队）：

```
$ devecocli auth team list
No teams found for the current user.
```

而 `checkTeamId` 也依赖同一份数据（`teamList[0].id`，为空时退化用 `userId`，随后
`[].some(...)` 恒为 false → 同样报 `team-id ... not found`）。

**✅ 已证实：团队随实名自动出现。**
实名通过后立即复查：

```
$ devecocli auth team list
Id                 Name
-----------------  ----
80086000310838040  何友土
```

原因正如预判：AGC 的团队（ups 服务）条目只在账号成为开发者之后才建立，
`No teams found` 就是「尚未实名」的直接体现，**不是独立问题**，无需任何单独申请。

### 3.1 判定依据：AGC 返回 `realName === "false"`（已用 debug 模式实证）

`checkRealname()` 源码里有**两条**通往同一句报错的分支：

```js
async checkRealname(fail) {
  const u = await this.ensureUserInfo();
  return u
    ? (u.isRealName === false
        ? fail(REALNAME_REQUIRED)                    // ① 服务端明确返回 realName="false"
        : u.isRealName !== true
          ? (log("[EnvCheck] Scenario 3 Real-name check: AGC API did not return realName field"),
             fail(REALNAME_REQUIRED))                // ② 字段缺失（证书/资质接口没返回）
          : { passed: true }
      )
    : fail(SESSION_EXPIRED);
}
```

两者文案**完全一样**，光看报错分不出来。开 `DEVECO_CLI_DEBUG=1` 重跑即可判别：

```
$ DEVECO_CLI_DEBUG=1 devecocli signature generate --product default
[DEBUG] [ToolProvider] Using DEVECO_CLI_STUDIO_PATH → E:\DevEcoStudio\DevEcoStudio
[DEBUG] [EnvCheck] FAIL: Users without real-name verification are not supported....
```

**没有**出现 `Scenario 3 ... did not return realName field` 那句 → 走的是分支 ①
→ **AGC 服务端确实返回了 `realName: "false"`**，即从开发者后台视角看，该账号未完成开发者实名。

### 3.2 ⚠️ 关键澄清：华为有两套「实名」，手机上的那个不是这一套

官方 FAQ（[实名认证FAQ](https://developer.huawei.com/consumer/cn/doc/start/identityverfication-0000001953723286)）原文对照表：

| 账号类型 | 认证类型 | 认证对象 | 认证目的 | 认证方式 |
|---|---|---|---|---|
| 华为账号 | 普通消费者 | 使用华为消费者业务（云空间、应用市场、主题等） | **手机号、邮箱验证** |
| 开发者联盟账号 | 开发者 | 使用华为开发者联盟平台服务（应用发布、支付、推送等） | **个人银行卡、人脸识别、人工审核或企业对公打款** |

**手机上「已实名」指的是第一行**（华为账号 → 消费者实名），那是云空间/应用市场用的，
**与开发者后台是否实名无关**。AGC 要的是第二行：开发者联盟账号实名。

### 3.3 ⚠️ 另一个常被忽略的硬限制：一个身份证只能实名 1 个账号

同一份 FAQ 明写：

> 同一企业/个人可在华为开发者联盟实名认证**1 个账号**，超出 1 个联盟会予以驳回，
> 如您忘记之前的实名认证账号，可申请账号找回。

**如果这个身份证此前已实名过另一个华为开发者账号，当前账号会一直被驳回。**
此时不是"再认证一次"，而是要走**账号找回**（[账号查询](https://developer.huawei.com/consumer/cn/verified/developerQuery)）——
要么找回旧账号用它登录 DevEco，要么注销旧账号后再实名新账号。

→ 办理前先确认：**DevEco 里登录的 `heyo****` 与手机上实名的那个账号，是不是同一个华为账号。**

### 3.4 重登：实名**前**无效（排除 token 陈旧），实名**后**立即生效

官方 FAQ 建议实名后重新登录。**实名办理前实测走了一遍，无效** —— 因此当时即可确定问题不在本地令牌：

```
$ devecocli auth logout
Logout successful
$ devecocli auth status
Not logged in

$ devecocli auth login
Login successful. Logged in as heyo****.        ← 全新令牌

$ devecocli auth status
Current user: heyo****
$ devecocli auth team list
No teams found for the current user.            ← 团队依然为空

$ DEVECO_CLI_DEBUG=1 devecocli signature generate --product default
[DEBUG] [EnvCheck] FAIL: Users without real-name verification are not supported....
```

三种嫌疑全部排除：

| 嫌疑 | 判定 |
|---|---|
| token 陈旧（实名了但令牌是旧的） | ❌ 排除 —— 全新登录仍失败 |
| 走的是"字段缺失"分支（接口异常） | ❌ 排除 —— 无 `Scenario 3` 日志（见 §3.1） |
| 本机时间 / 代理干扰 | ❌ 排除 —— 时间为 `GMT+0800`，无代理进程 |

**当时的结论（已证实正确）：AGC 侧对这个账号就是「未完成开发者实名」。** 可能只有两种，
都需要人工处理：① 确实还没做开发者实名（与手机上的消费者实名是两回事，见 §3.2）；
② 身份证已被**另一个**开发者账号占用（见 §3.3）。

### 3.5 实名办结后的实测：报错前移一项（2026-09-20）

办完实名后按要求重新登录（`logout` → `login`），**上一节的判断被完整验证**：

```bash
$ devecocli auth logout
Logout successful
$ { printf '\n'; } | devecocli auth login        # 管道喂回车，非交互也能登录
Login successful. Logged in as heyo****.

$ devecocli auth team list
Id                 Name
-----------------  ----
80086000310838040  何友土                        # ← 团队自动出现

$ devecocli signature generate --product default
Unable to create the profile file due to missing devices. ...
                                               # ← 报错已前移到第 5 项（设备）
```

**结论：实名与团队两项确认过关**，`preflight` 从"第 2 项挂"推进到"第 5 项挂"。
剩下的是设备注册，见 §4 —— 这一步在 AGC 网页完成，CLI 无法代劳。

## 4. 当前唯一阻塞：设备没在 AGC 云侧注册（需人工一步）

CLI 错误码表里还有一条与签名直接相关：

```
DEVICE_MISSING: Unable to create the profile file due to missing devices.
Connect a device through IP or USB, or manually add a device in AppGallery Connect first.
If you are installing the HAP package on an emulator, you can skip the signature step.
```

原因：调试 profile 的 `debug-info.device-ids` 就是**设备 UDID 白名单**
（见 `UnsgnedDebugProfileTemplate.json` 的结构），没有设备就没有 profile 内容可签。

### ⚠️ 关键：本地校验只认模拟器，USB 真机反而不通过

读 CLI 源码（`checkDevice` + `Rt`）确认判定逻辑：

```js
function Rt(r) { return r.startsWith("127.0.0.1:") }   // 只认模拟器的 serial

// checkDevice 的两条路：
//   ① 先查 AGC 云侧设备列表 —— 非空则直接通过，跳过本地检查
//   ② 云侧为空 → 退回本地 hdc：
//        无设备                     → DEVICE_MISSING
//        有设备但不是 127.0.0.1:*   → DEVICE_MISSING
//        有模拟器                    → 通过
```

2026-09-20 实名办结后重跑的 debug 日志，与上面的源码判定完全对应：

```
$ DEVECO_CLI_DEBUG=1 devecocli signature generate --product default
[DEBUG] [EnvCheck] Scenario 4 Device check: no cloud devices found, falling back to local hdc
[DEBUG] [EnvCheck] Scenario 4 Device check: local device found but not an emulator
[DEBUG] [EnvCheck] FAIL: Unable to create the profile file due to missing devices. ...
```

第 2 行是关键：**本地设备被识别到了，但因为它不是模拟器而被判不合格**。
真机 USB 直连在这套判定里等于「没有可用设备」。

**所以 USB 直连的真机不会让本地检查通过**，除非该机此前已在 AGC 云侧注册
（第 ① 步查到非空）。真机的正路是：

```bash
hdc list targets                     # 拿到真机 serial
hdc -t <serial> shell bm get -u      # 取 UDID（CLI 内部用的就是这条命令）
# → 到 AGC 控制台把该 UDID 添加为调试设备
```

之后 `signature generate` 才能过设备检查，并由 `Qw()` 把设备写入 profile 的 `device-ids`。

> 附注：`Qw()` 本身**有**自动注册能力 —— 云侧为空时会把本地设备全量注册上去。
> 但它执行在 `checkDevice` **之后**，被挡住的 USB 真机走不到那一步。
> 按源码读这像是 CLI 自身的顺序问题，不是工程配置错误；绕法只有「先用模拟器」
> 或「先在 AGC 手工添加设备」。

当前状态（2026-09-20 实测）：

| 项 | 值 |
|---|---|
| `devecocli device list` | ✅ 已连 |
| 设备名 / serial | `HUAWEI Mate X5` / `22M0224108014006` |
| 系统版本 | `ALT-AL10 6.1.0.135(SP8C00E120R7P6)` |
| `const.ohos.apiversion` | **24** |
| UDID（`hdc -t <serial> shell bm get -u`） | `1DA0E78AA01EE26D34020C157637F12C6D61700CB68358D4B0EF0B7352EC2261` |

> ⚠️ **设备已连 ≠ 设备检查会过**。这台真机是 USB 直连，本地判定只认 `127.0.0.1:*`
> （见上一节），所以 `checkDevice` 仍会走 ① 云侧查询 —— 云侧此时仍是空的。
> **必须先把上面的 UDID 加到 AGC 调试设备里**，云侧非空，这一步才算过。
> 另注意 §3 的校验顺序：实名在设备**之前**，实名不过时这一节根本走不到。

> ✅ 但设备已连本身有个即时价值：UDID 可以**现在就取好**（上表已取），
> 实名一办好就能立刻注册，不必再多跑一趟。

**结论：现在只剩设备这一项。** 实名、团队、工具链均已过关（§3.5），
原先「实名与设备缺一不可」，现在实名已解决，只欠设备。

### 要做的唯一一步：在 AGC 注册这台真机（网页操作，CLI 无法代劳）

已在源码层确认这一步绕不过：`signature generate` 的主流程 `TM()` 会先 `await preflight(...)`，
而 `preflight` **没有任何跳过开关**（`--force` 只作用于其后的 `shouldRegenerate` 幂等判断，
不跳过 preflight）。所以必须让第 5 项 `checkDevice` 真的通过 —— 即让云侧设备列表非空。

操作路径（官方文档《注册调试设备》）：

1. 浏览器登录 AppGallery Connect，进入 **「证书、App ID 和 Profile」**
   → 左侧导航 **「设备」**（页面右上角有「添加设备」按钮，也支持「批量导入」）
2. 点 **「添加设备」**，填三项：

| 字段 | 填什么 |
|---|---|
| 名称 | 自定义，建议 `RDLink-MateX5`（最长 100 字符，方便日后区分） |
| 类型 | **手机** |
| UDID | `1DA0E78AA01EE26D34020C157637F12C6D61700CB68358D4B0EF0B7352EC2261` |

3. 点「提交」即可，无需等待审核。设备列表里 UDID 默认以密文展示，鼠标悬停可核对明文。

> 限额提示：一个账号每年最多注册 100 台设备；添加后一年内删除仍占用当年额度。

注册完成后回来跑 §5 的命令，`signature generate` 会一次性走完
「建证书 → 同步设备 → 建 Profile → 写入 build-profile.json5」整条链。

## 5. 现在要做的完整命令序列

```bash
# ① 真机连接（已完成，见 §4）
devecocli device list                 # 应列出 HUAWEI Mate X5 / 22M0224108014006
hdc list targets

# ② 【唯一未完成项】到 AGC 网页注册该 UDID —— 人工操作，步骤见 §4
#    「证书、App ID 和 Profile」→「设备」→「添加设备」
#    名称 RDLink-MateX5 ／ 类型 手机 ／ UDID 1DA0E78A…EC2261

# ③ 生成签名（会把 signingConfigs 写进 build-profile.json5 —— 注意 §6 安全门禁）
devecocli signature generate --product default

# ④ 复核签名就绪度
node scripts/check-toolchain.js       # 「调试签名已生成」应变 ✓

# ⑤ 出可装真机的 HAP 并安装
devecocli build --build-mode debug
devecocli run                          # 构建 + 安装 + 启动

# ⑥ 真机跑 87 条 ohosTest
#    devecocli 没有 test 子命令，走 hvigor 出测试包 + hdc 安装，详见 M1-testing.md
hvigorw --mode module -p module=entry@ohosTest -p product=default assembleHap --no-daemon
hdc install -r entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap
```

> ② 完成前，③ 一定失败（已实测两次）。② 只需做一次，设备注册是账号级资源，
> 后续所有工程共用。

## 6. ⚠️ 安全门禁：signingConfigs 会写进入库文件

读 CLI 源码（`kM()` 函数）确认：`signature generate` **把 signingConfigs 写进
`build-profile.json5` 本身**，而该文件是**入库文件**。写入形态：

```json5
{ "name": "default", "type": "HarmonyOS",
  "material": { "certpath": "...", "keyAlias": "...", "keyPassword": "<密文>",
                "profile": "...", "signAlg": "...",
                "storeFile": "...p12", "storePassword": "<密文>" } }
```

两个口令经 `encryptedPassword()` 加密（与机器绑定），**不是明文**。但本工程
`build-profile.json5` 顶部写明「签名材料绝不入库」，且密文一旦跨机器即失效、
无复用价值，因此生成后应当：

- 提交前确认 `build-profile.json5` 的 `signingConfigs` 未进入版本库
  （`.gitignore` 已覆盖 `*.p12` / `*.p7b` / `*.cer` / `/signature/` / `build-profile.local.json5`）；
- 若该文件确实被改脏，用 `git diff` 核对后**只提交版本号等非签名改动**，
  签名段落通过本地构建脚本临时注入。

> 待验证项：hvigor 是否支持从 `build-profile.local.json5` 覆盖签名配置。
> 目前未在官方文档/CLI 中找到该机制，需签名材料到手后实测一次再定方案。

## 7. 免签名替代路径：模拟器

CLI 明确允许模拟器跳过签名（见 §4 原话）。若不想等实名，可走这条：

```bash
devecocli emulator license accept        # 同意许可（非交互环境下必须用 accept 子命令）
devecocli emulator image list --all      # 看可用镜像
devecocli emulator image download ...    # 下载（数 GB）
devecocli emulator start <name>
```

两个已知代价：

1. **需要 x86_64 产物** —— 工程 `entry/build-profile.json5` 的 `abiFilters` 目前只有
   `arm64-v8a`（真机架构），模拟器需临时加 `"x86_64"`。
2. `RDLINK_CORE_ABSENT` 桩构建下 `libentry.so` 无外部依赖，理论上可为 x86_64 编译；
   但一旦放入真实 `librustdesk_core.a`，模拟器就无法再跑（该库只有 arm64 产物）。

用模拟器跑通 87 条 ohosTest 用例，可以先把服务层逻辑验掉，与真机验证不冲突。

## 8. 当前清单

| 事项 | 状态 |
|---|---|
| DevEco Studio 26.0.0.821 + SDK/NDK | ✅ |
| `check arkts` 零错误（45 文件 / 13733 行） | ✅ |
| `check lint` 零错误（修掉 1 个 `await-thenable`，见 §9） | ✅ |
| `build` 出 HAP（2.4 MB，含 `libentry.so`） | ✅ |
| 登录华为账号 | ✅ `heyo****` |
| 账号**开发者**实名认证 | ✅ **2026-09-20 人脸识别通过**（§3.5） |
| AGC 团队列表 | ✅ `80086000310838040  何友土`（随实名自动出现，§3.0） |
| 签名工具链 `initToolchain` | ✅ 通过 |
| 真机连接（USB） | ✅ `HUAWEI Mate X5` / `22M0224108014006` / API 24（§4） |
| UDID 取值 | ✅ 已取（§4 表） |
| **设备通过 `checkDevice`** | ❌ **唯一阻塞：云侧未注册该 UDID，待人工在 AGC 添加（§4）** |
| `devecocli` 命令入口 | ✅ `~/.local/bin/devecocli`（Git Bash 可用） |
| `signature generate` | ⏸ 待设备注册（实名项已不再拦截） |
| 真机跑 87 条 ohosTest 用例 | ⏸ 待签名 |

## 9. 附带收获：`check lint` 比编译器多逮到一个真缺陷

既然真机已连、签名暂时过不去，就把另一个**不依赖签名/设备**的官方检查跑起来：

```bash
devecocli check lint
```

它和 `check arkts` **不是一回事**，两者互补，实测证据：

| 检查 | 覆盖 | 本轮结果 |
|---|---|---|
| `check arkts`（编译器） | 类型、签名、API 是否存在 | 0 error（45 文件） |
| `check lint`（Code Linter） | 语义正确性 + 性能规范 | **1 Error** + 3 Warning + 1 Suggestion |

被逮到的那个 Error，`check arkts` **完全没有报**：

```
entry/src/main/ets/pages/SessionPage.ets:328:7
  Error  @typescript-eslint/await-thenable
  Unexpected `await` of a non-Promise (non-"Thenable") value.
```

现场是 `await router.back();`。向 SDK 取证：

```ts
// @ohos.router.d.ts:490
function back(options?: RouterOptions): void;   // 返回 void，不是 Promise
```

`await` 一个非 Promise 值虽然运行期无害（等同多一个微任务），但**语义是错的**：
它让人误以为 `router.back()` 是异步的，后续若有人在它后面加依赖顺序的代码就会踩坑。
修法是去掉 `await`，保留 `try/catch`（`router.back()` 同步抛错仍能捕获）。

> 对照检查：全项目 `await router.xxx(` 共 3 处，另 2 处是 `await router.pushUrl(...)`。
> `pushUrl` **有 Promise 重载**（`function pushUrl(options: RouterOptions): Promise<void>`），
> 所以那两处合法，lint 也确实没报 —— 说明这条规则不是"见 router 就报"，判定是精确的。

剩余 4 条均**非阻塞**，未改：

| 规则 | 位置 | 性质 |
|---|---|---|
| `@performance/avoid-overusing-custom-component-check` | `ControlBar` / `EmptyHint` / `StatusPill` | 建议改用 `@Builder` 降开销；这三个是纯展示小卡片，收益有限 |
| `@performance/start-window-icon-check` | `module.json5:21` | 启动图标建议 ≤256×256；当前超出，仅影响启动速度 |

⚠️ 这条检查**不进 `scripts/verify.js`** —— `verify.js` 的设计前提是"纯本机离线、
不依赖 DevEco"，而 `check lint` 必须装 Studio。两者定位不同，别混在一起。
