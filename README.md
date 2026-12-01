# RDLink for HarmonyOS

> 纯血鸿蒙（HarmonyOS NEXT）远程控制客户端 · ArkTS + NAPI + Rust 核心
>
> RDLink is a self-hosted remote desktop client for HarmonyOS NEXT. It connects only to
> rendezvous / relay servers you run yourself — your servers, your key, no vendor cloud.

上架信息：**RDLink远程控制软件**（APPID `6917619387047185838` / 包名 `com.rdlink.remote` / 当前上架版本 `0.5.00`）

---

## 能力概览

| 模块 | 说明 |
|---|---|
| 远程会话 | 设备码/密码登录、P2P 打洞、强制中继、自建 hbbs/hbbr |
| 视频 | H.264/H.265 硬解（OH_AVCodec），VP9 软解（SwDec） |
| 输入注入 | 键盘、鼠标（含双轴滚轮）、剪贴板、拖选 |
| 触控板 | 虚拟指针（蓝点 + 橙圈）、精度模式、独立滚动锁（白图标 + 上下箭头触点） |
| 放大镜 | 拖选放大镜取景、放大镜查看工具（只看不点）、双指放大拉扁 |
| 界面 | 悬浮窗控制工具条（13 键）、全屏窗控条、收藏设备、隐私合规 |

## 目录结构

```
rdlink-harmonyos/
├─ AppScope/                 应用级配置（app.json5：包名/版本/图标/权限）
├─ entry/src/main/ets/       ArkTS 业务代码
│  ├─ pages/                 页面（SessionPage 为会话与手势核心）
│  ├─ view/                  控制条等 UI 组件
│  ├─ service/               会话服务契约 + 实现
│  └─ common/                napi 桥、模型与工具
├─ entry/src/main/cpp/       NAPI 桥（C++ → Rust）
├─ core/include/             Rust 核心导出头
├─ scripts/                  构建 / 校验 / 部署脚本（见下）
├─ docs/                     需求、验证证据、用户手册
└─ build-profile.json5       构建配置（**仓库内为骨架版，不含签名材料**）
```

## 构建

工具链：DevEco Studio + OpenHarmony SDK 26（含 NDK）、Rust（`aarch64-unknown-linux-ohos`）、Zig（libsodium 交叉编译）。

```bash
# 1) 交叉编译 libsodium（一次性）
python scripts/build-libsodium.py

# 2) 编译 Rust 核心（静态库 + 符号核验）
bash scripts/build-core.sh

# 3) 构建 HAP
bash scripts/build-hap.sh --mode debug            # 调试签名，可 hdc 装机
bash scripts/build-hap.sh --mode release --verify  # release 产品 + 反查 so 符号
```

### AGC 上架包（.app）

```bash
bash scripts/build-hap.sh --mode release --app
```

产物：`entry/build/release/outputs/default/RDLink-<versionName>.app`

> **上架链路要点**（踩坑记录，勿走回头路）
> - AGC 只收 `.app`（App Pack），HAP 直传会被拒。
> - `.app` 必须由 **hvigor 项目级 `assembleApp`** 产出，含 `pac.json` / `pack.info` / HAP 三件套；
>   用 `app_packing_tool` 从零打包**缺 pac.json**，AGC 报「软件包解析失败」。
> - `assembleApp` 必须 `--mode project`（`--mode module` 报任务不存在 00306054）。
> - 签名按 **product.signingConfig** 选，不按 buildMode：release 包必须 `-p product=release`。
> - 上架前复检：`hap-sign-tool verify-app`（Digest true）+ profile `type=release` / `app-distribution-type=app_gallery`。

## 签名配置（重要）

仓库中的 `build-profile.json5` 是**骨架版**：`signingConfigs` 为空、products 不绑定签名。

原因：`storePassword` / `keyPassword` 是 DevEco 生成的**机器绑定密文**（`0000001B…` 前缀），
只在创作者本机可解密，且证书/私钥/profile 属敏感材料，一律不入库。

克隆后请在 DevEco Studio → **Project Structure → Signing Configs** 自行配置：
- `default`（debug）：IDE 自动生成的调试证书
- `release`：上架发布证书 + 发布 Profile

## 自建服务端

信令/中继服务见同组织仓库 `rustdesk-selfhost`（hbbs / hbbr 部署脚本与文档）。

## 校验脚本

`scripts/` 下提供多层校验，`build-hap.sh --verify` 会从交付的 HAP 里反查 native 符号
（**构建日志没报错 ≠ 符号真进了包**）：

```
check-contracts.js / check-imports.js / check-napi-bridge.js / check-svc-tokens.js
check-toolchain.js / check-csv-arity.js / logic-test/
```

## 许可

沿用 RustDesk 上游的 AGPL-3.0（见上游 LICENCE）。
