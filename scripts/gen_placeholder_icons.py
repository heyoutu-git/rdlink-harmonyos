#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
生成 RDLink 鸿蒙工程所需的占位图标 PNG（纯标准库，无需 Pillow）。

为什么需要它：HarmonyOS 构建链会在同步阶段校验 $media:app_icon / startIcon 是否存在，
缺失会导致 hvigor 同步失败。这里用纯 stdlib 生成确定性的品牌占位图，
真实图标请在 DevEco Studio 中用设计稿替换（保持同名同尺寸即可）。

用法：
    python scripts/gen_placeholder_icons.py
"""
import os
import struct
import sys
import zlib

# RDLink 品牌色（与 Android 侧视觉一致）
BG = (0x0B, 0x1F, 0x3A)      # 深海军蓝底
FG = (0x1B, 0x6B, 0xFF)      # 品牌蓝主块
INK = (0xFF, 0xFF, 0xFF)     # 白色标记


def _rounded_rect(x, y, x0, y0, x1, y1, r):
    """判断 (x, y) 是否落在圆角矩形内。"""
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = x0 + r if x < x0 + r else (x1 - r if x > x1 - r else x)
    cy = y0 + r if y < y0 + r else (y1 - r if y > y1 - r else y)
    dx = x - cx
    dy = y - cy
    return dx * dx + dy * dy <= r * r


def _glyph_r(x, y, gx, gy, gw, gh):
    """
    在 (gx, gy, gw, gh) 框内用几何块拼出字母 R。
    返回 (是否命中, 是否属于"笔画")。纯像素运算，避免引入字体依赖。
    """
    if x < gx or x > gx + gw or y < gy or y > gy + gh:
        return False
    lx = x - gx
    ly = y - gy
    stroke = max(2, gw // 6)

    # 左侧竖笔
    if lx <= stroke:
        return True
    # 上方横笔
    if ly <= stroke and lx <= gw * 0.72:
        return True
    # 中间横笔
    mid = gh * 0.46
    if abs(ly - mid) <= stroke / 2 and lx <= gw * 0.72:
        return True
    # 右上竖笔（碗的右壁）
    if lx >= gw * 0.72 - stroke and ly <= mid:
        return True
    # 右下斜腿：从 (0.42gw, mid) 到 (gw, gh)
    if mid <= ly <= gh:
        t = (ly - mid) / max(1.0, gh - mid)
        leg_x = gw * 0.42 + t * gw * 0.58
        if abs(lx - leg_x) <= stroke:
            return True
    return False


def render(size):
    """渲染一张 size×size 的 RGBA 像素缓冲。"""
    px = bytearray()
    margin = size * 0.14
    x0, y0 = margin, margin
    x1, y1 = size - margin, size - margin
    radius = size * 0.22

    gw = (x1 - x0) * 0.44
    gh = (y1 - y0) * 0.46
    gx = x0 + (x1 - x0 - gw) / 2
    gy = y0 + (y1 - y0 - gh) / 2

    for y in range(size):
        px.append(0)  # PNG 每行前置 filter byte = 0
        for x in range(size):
            if _rounded_rect(x, y, x0, y0, x1, y1, radius):
                r, g, b = FG
                if _glyph_r(x, y, gx, gy, gw, gh):
                    r, g, b = INK
            else:
                r, g, b = BG
            px += bytes((r, g, b, 255))
    return bytes(px)


def write_png(path, width, height, raw):
    """把 RGBA 原始数据写成 PNG（8bit/color type 6）。"""
    def chunk(tag, data):
        out = struct.pack('>I', len(data)) + tag + data
        return out + struct.pack('>I', zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
    png = (b'\x89PNG\r\n\x1a\n'
           + chunk(b'IHDR', ihdr)
           + chunk(b'IDAT', zlib.compress(raw, 9))
           + chunk(b'IEND', b''))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as f:
        f.write(png)
    return len(png)


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    targets = [
        ('AppScope/resources/base/media/app_icon.png', 512),
        ('entry/src/main/resources/base/media/app_icon.png', 512),
        ('entry/src/main/resources/base/media/startIcon.png', 512),
    ]
    for rel, size in targets:
        path = os.path.join(root, rel.replace('/', os.sep))
        raw = render(size)
        n = write_png(path, size, size, raw)
        print('  [OK] %-58s %6d bytes' % (rel, n))
    print('占位图标生成完成。真实图标请用设计稿替换（保持同名同尺寸）。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
