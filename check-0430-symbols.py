"""临时校验：确认 0.4.30 新增的诊断字符串真的进了 HAP 内的 libentry.so。

为什么必须做这一步：离线校验（verify.js / cargo test）不等于进包。
「代码里写了」和「用户手机上跑的是它」之间隔着 HAP 打包与安装两步。
"""
import zipfile
import sys

HAP = 'entry/build/default/outputs/default/entry-default-signed.hap'

# 每一条都对应本次改动里**必须出现在真机日志里**的字符串
EXPECT = [
    b'diag-frame',          # 前 8 帧全字段（计数器已改为随几何归零）
    b'diag-seg',            # 清零后四段非零统计
    b'surface buffer',      # 几何变化留痕（现在与计数归零同源）
    b'nonzero=',            # [diag-seg] 的输出片段
]

z = zipfile.ZipFile(HAP)
libs = [n for n in z.namelist() if n.endswith('libentry.so')]
if not libs:
    print('✗ HAP 内找不到 libentry.so')
    sys.exit(1)

data = z.read(libs[0])
print(f'lib  : {libs[0]}')
print(f'size : {len(data)} bytes')
print(f'HAP  : {len(open(HAP, "rb").read())} bytes')

bad = []
for pat in EXPECT:
    n = data.count(pat)
    mark = 'OK ' if n > 0 else 'MISS'
    if n == 0:
        bad.append(pat.decode('utf-8', 'replace'))
    print(f'  {mark} {pat.decode("utf-8", "replace"):<28} x{n}')

if bad:
    print('✗ 以下符号未进包：' + ', '.join(bad))
    sys.exit(1)
print('✅ 0.4.30 诊断符号已进包')
