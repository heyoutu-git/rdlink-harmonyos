#!/usr/bin/env bash
# 抓 0.4.30 的帧级诊断日志（[diag-frame] / [diag-seg]）。
#
# 用法：
#   ① 先运行本脚本（它会在后台开始记录 45 秒）
#   ② 立刻在手机上操作：展开/折叠折叠屏，或旋转屏幕，或杀掉 App 重开后重连 188
#   ③ 45 秒内保持画面可见
#   ④ 脚本自动结束并输出摘要，日志同时存到 ./diag-0430-live.log
#
# ⚠️ 为什么必须「制造几何变化 / 重启进程」：
#    [diag-frame] 的计数器与 surface 几何绑定，几何不变就不重新计数；
#    而 static 变量在**进程内**持久 —— 所以紧盯着的这个进程，从第 9 帧起就再也不打日志。
#    想拿到那 8 行，只能让「几何变化」或「进程重启」二者之一发生。
set -u

HDC="${HDC:-E:/DevEcoStudio/DevEcoStudio/sdk/default/openharmony/toolchains/hdc.exe}"
OUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# ⚠️ hdc 的本地目标路径必须是**Windows 风格**（D:/...）。用 `pwd`（MSYS 风格 /d/...）时
#    hdc 会把它再当成相对路径拼到 CWD 上，拼出 D:\...\d\WorkBuddy\... 这种鬼东西，
#    表现为 `error:no such file or directory, dir:0` 且本地文件根本没生成。
#    `pwd -W` 才给 Windows 路径。
OUT_DIR_WIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -W)"
REMOTE="/data/local/tmp/rd0430-live.log"
# ⚠️ 又一层：本地目标**必须用相对路径**。hdc 不认 `D:/...` 这种盘符开头的绝对路径 ——
#    它会把 `D:` 当成相对目录段拼到 CWD 后面，拼出
#    `D:\...\scripts\D:/WorkBuddy\...` 然后 `operation not permitted`。
#    实测 `./xxx` 才稳。
LOCAL="./diag-0430-live.log"
WINDOW="${WINDOW:-45}"
cd "$OUT_DIR" || exit 1

echo "── 清屏 ──"
MSYS_NO_PATHCONV=1 "$HDC" shell "hilog -x" >/dev/null 2>&1

echo "── 开始记录 ${WINDOW}s（现在就去操作手机！）──"
echo "   推荐动作（任选）：
     · 展开/折叠折叠屏
     · 旋转屏幕
     · 或从多任务里划掉 App 后重开、重连 188"
MSYS_NO_PATHCONV=1 timeout "$WINDOW" "$HDC" shell "hilog > $REMOTE" >/dev/null 2>&1

echo "── 拉回日志 ──"
MSYS_NO_PATHCONV=1 "$HDC" file recv "$REMOTE" "$LOCAL" 2>&1 | tail -1

echo "── 摘要 ──"
echo "总行数: $(wc -l < "$LOCAL")"
for p in "diag-frame" "diag-seg" "surface 缓冲" "软解就绪" "已清零" "软解首个输出帧"; do
  printf "  %-14s %s\n" "$p" "$(grep -a -c "$p" "$LOCAL")"
done

echo
echo "── [diag-frame] ──"
grep -a "diag-frame" "$LOCAL" | cut -c1-220

echo
echo "── [diag-seg] ──"
grep -a "diag-seg" "$LOCAL" | cut -c1-220

echo
echo "── surface 几何 ──"
grep -a "surface 缓冲\|软解就绪" "$LOCAL" | cut -c1-200
