#!/usr/bin/env bash
# 探针共享库：从本机 RustDesk 配置里取服务器公钥（base64）。**只被 source，不单独执行。**
#
# 为什么要抽成独立文件：probe-signaling.sh（M4-A）与 probe-punch.sh（M4-B）都要用它。
# 这份逻辑里有一处**静默返回错值**的坑（RustDesk2.toml 的 key 写的是单引号，正则不匹配时
# sed 会原样输出整行，于是取到的 Key 变成 key = ... 这一整行），所以它必须只有一份实现 ——
# 复制一份的结果，就是两边对同一个坑的防御迟早会不一致。

# shellcheck shell=bash
read_key() {
    if [ -n "${RDLINK_PROBE_KEY:-}" ]; then
        printf '%s' "$RDLINK_PROBE_KEY"
        return 0
    fi
    local toml="${APPDATA:-$HOME/AppData/Roaming}/RustDesk/config/RustDesk2.toml"
    if [ ! -e "$toml" ]; then
        echo "  ✗ 找不到 $toml，且未设置 RDLINK_PROBE_KEY" >&2
        return 1
    fi
    # 只取第一处 `key = "..."` 或 `key = '...'`。
    #
    # ⚠️ 这里踩过一个"静默返回错值"的坑，所以写法刻意保守：
    #    RustDesk2.toml 的实际写法是**单引号**（`key = '5T+…='`），
    #    而早先的 sed 只认双引号 `"([^"]*)"` —— 正则不匹配时 sed **原样输出整行**，
    #    于是"取到的 Key"变成 `key = '5T+…='`（52 字符）。
    #    它非空、也不像报错，一路传到核心才变成 `signaling_key_missing`，
    #    排查时看起来像"Key 配错了"。所以：
    #      ① 先无条件切掉 `键名 =`，再剥两侧引号（单双都认）；
    #      ② 最后用 base64 形状做闸门（见下方校验），让失败发生在本地。
    local k
    k="$(grep -m1 -E '^[[:space:]]*key[[:space:]]*=' "$toml" | tr -d '\r\n')"
    if [ -z "$k" ]; then
        echo "  ✗ 已读取 $toml，但里面没有 key 配置（客户端可能还没连过自建服务器）" >&2
        return 1
    fi
    k="${k#*=}"                                                    # 去掉 `key =`（# 是最短匹配，不会误吃 base64 尾部的 =）
    k="$(printf '%s' "$k" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    case "$k" in
        \"*\") k="${k#\"}"; k="${k%\"}" ;;
        \'*\') k="${k#\'}"; k="${k%\'}" ;;
    esac

    # 闸门：32 字节公钥的 base64 必然是 43 个 base64 字符 + 1 个 '=' 填充。
    # 不满足就报错退出，绝不把可疑值交给核心 —— 否则错误会以
    # "signaling_key_missing" 的形式出现在很远的地方。
    if ! printf '%s' "$k" | grep -qE '^[A-Za-z0-9+/]{43}=$'; then
        echo "  ✗ 从 $toml 读到的 Key 不是「32 字节公钥的 base64」：" >&2
        echo "    长度 ${#k}，前 4 位 '${k:0:4}'" >&2
        echo "    多半是提取规则与 toml 的写法不一致。可用 RDLINK_PROBE_KEY 显式传入。" >&2
        return 1
    fi
    printf '%s' "$k"
}
