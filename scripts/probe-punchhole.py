#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
M4-B 探针：PunchHoleRequest → PunchHoleResponse（**TCP 通道**）。

# 为什么必须是 TCP

`rustdesk-server/src/rendezvous_server.rs::handle_udp` 里 PunchHoleRequest 的分支是空的：

    Some(rendezvous_message::Union::PunchHoleRequest(ph)) => {
        // UDP PunchHoleRequest is intentionally unsupported.
        // The supported client path sends PunchHoleRequest over TCP/WS.
    }

（UDP 上 `PunchHoleSent` / `LocalAddr` 同样被故意忽略 —— 防 UDP 反射放大。）
实测吻合：同样的报文，TCP 5ms 有响应，UDP 6s 无响应（含"先注册再发"）。

# 成功路径是**非对称**的（这条是 M4-B 的结构性约束）

`handle_tcp_punch_hole_request`：

    let (msg, to_addr) = self.handle_punch_hole_request(addr, ph, key, ws).await?;
    if let Some(addr) = to_addr { self.tx.send(Data::Msg(msg.into(), addr))?; }   // → UDP 转发给 B
    else { self.send_to_tcp_sync(msg, addr).await?; }                             // → 本 TCP 连接回给 A

| 情形 | 服务端行为 | A 何时收到响应 |
|---|---|---|
| 目标不存在 / 离线 / key 不符 | 立刻在 A 的 TCP 连接上回 `PunchHoleResponse{failure}` | 毫秒级 |
| 目标在线 | 把 `PunchHole`（或同内网的 `FetchLocalAddr`）**经 UDP** 发给 B；**对 A 不回包** | 要等 B 回连 hbbs 发 `PunchHoleSent`，hbbs 才从 `tcp_punch` 取回 A 的 sink 发响应 |

所以 A 必须**把这条 TCP 连接保持打开**等响应。桌面端因此重试 3 次、超时 3s/6s/9s。
本探针用单次长超时（默认 12s）—— 够覆盖一次 B 的往返。

# 分帧：不是 varint、也不是 4 字节定长

`hbb_common/src/bytes_codec.rs`：首字节**低 2 位 = 标头字节数-1**，长度 = 拼出的 n >> 2。
70 字节载荷 → 2 字节标头 `19 01`。

用法：
    python probe-punchhole.py <peer_id> [--key K] [--force-relay] [--timeout 12]
    python probe-punchhole.py 999999999 --key WRONG     # 预期 LICENSE_MISMATCH
"""
import socket
import sys
import time

SERVER = ("39.170.25.165", 21116)
DEFAULT_KEY = "5T+6kNJ8W/xD5WaXIs7Df7Py4ONctsthoBc4sm1L1w0="
VERSION = "1.4.9"


# ── protobuf 编码 ────────────────────────────────────────────
def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def tag(field: int, wire: int) -> bytes:
    return varint((field << 3) | wire)


def ld(field: int, data: bytes) -> bytes:
    return tag(field, 2) + varint(len(data)) + data


def st(field: int, text: str) -> bytes:
    return ld(field, text.encode("utf-8"))


def vi(field: int, n: int) -> bytes:
    return tag(field, 0) + varint(n)


def punch_hole_request(peer_id: str, key: str, force_relay: bool) -> bytes:
    body = st(1, peer_id) + vi(2, 0) + st(3, key) + vi(4, 0) + st(6, VERSION)
    if force_relay:
        body += vi(8, 1)
    return ld(8, body)


# ── hbbs 分帧（bytes_codec.rs 逐字节复刻）─────────────────────
def frame_encode(data: bytes) -> bytes:
    n = len(data)
    if n <= 0x3F:
        return bytes([(n << 2) & 0xFF])
    if n <= 0x3FFF:
        return ((n << 2) | 0x1).to_bytes(2, "little")
    if n <= 0x3FFFFF:
        h = (n << 2) | 0x2
        return (h & 0xFFFF).to_bytes(2, "little") + bytes([(h >> 16) & 0xFF])
    return ((n << 2) | 0x3).to_bytes(4, "little")


def frame_decode_head(first: bytes):
    head_len = (first[0] & 0x3) + 1
    n = first[0]
    if head_len > 1:
        n |= first[1] << 8
    if head_len > 2:
        n |= first[2] << 16
    if head_len > 3:
        n |= first[3] << 24
    return n >> 2, head_len


def tcp_recv_frame(s: socket.socket, timeout: float):
    s.settimeout(timeout)
    head = b""
    while True:
        try:
            chunk = s.recv(1)
        except socket.timeout:
            return None
        if not chunk:
            return None
        head += chunk
        if len(head) >= ((head[0] & 0x3) + 1):
            break
    ln, hl = frame_decode_head(head)
    body = head[hl:]
    while len(body) < ln:
        try:
            chunk = s.recv(ln - len(body))
        except socket.timeout:
            return None
        if not chunk:
            break
        body += chunk
    return body


# ── protobuf 解码 ────────────────────────────────────────────
def read_varint(buf: bytes, i: int):
    shift, val = 0, 0
    while i < len(buf):
        b = buf[i]
        i += 1
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            return val, i
        shift += 7
    raise ValueError("varint 越界")


def iter_fields(buf: bytes):
    i = 0
    while i < len(buf):
        key, i = read_varint(buf, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            val, i = read_varint(buf, i)
            yield field, wire, val
        elif wire == 2:
            ln, i = read_varint(buf, i)
            yield field, wire, buf[i:i + ln]
            i += ln
        elif wire == 5:
            yield field, wire, buf[i:i + 4]
            i += 4
        elif wire == 1:
            yield field, wire, buf[i:i + 8]
            i += 8
        else:
            raise ValueError(f"wire type {wire}")


FAILURE = {0: "ID_NOT_EXIST", 2: "OFFLINE", 3: "LICENSE_MISMATCH", 4: "LICENSE_OVERUSE"}

# AddrMangle::decode（hbb_common/src/lib.rs），用于把 socket_addr 字节还原成 IP:端口。
# 逐字节复刻：V4 是 16 字节内的小端 u128 打包，做时间混淆反解。
def addrmangle_decode(b: bytes) -> str:
    if len(b) > 16:
        if len(b) != 18:
            return "<无效长度>"
        port = int.from_bytes(b[16:18], "little")
        ip = ":".join(f"{b[i]:02x}{b[i+1]:02x}" for i in range(0, 16, 2))
        return f"[{ip}]:{port}"
    padded = b + bytes(16 - len(b))
    number = int.from_bytes(padded, "little")
    tm = (number >> 17) & 0xFFFFFFFF
    ip_int = (number >> 49) - tm
    ip = (ip_int & 0xFFFFFFFF).to_bytes(4, "little")
    port = (number & 0xFFFFFF) - (tm & 0xFFFF)
    return f"{ip[0]}.{ip[1]}.{ip[2]}.{ip[3]}:{port}"


def describe(msg: bytes) -> str:
    if not msg:
        return "空报文"
    tops = list(iter_fields(msg))
    if not tops:
        return "字段为空的报文"
    field, _, payload = tops[0]
    if field != 11:
        return f"非 PunchHoleResponse（union#{field}）"
    parts, sock, relay, pk_len, failure, other, is_udp = [], None, None, 0, None, "", None
    for f, w, v in iter_fields(payload):
        if f == 1:
            sock = addrmangle_decode(v)
            parts.append(f"socket_addr={len(v)}B→{sock}")
        elif f == 2:
            pk_len = len(v)
            parts.append(f"pk={pk_len}B")
        elif f == 3:
            failure = FAILURE.get(v, v)
            parts.append(f"failure={failure}")
        elif f == 4:
            relay = v.decode(errors="replace")
            parts.append(f"relay_server={relay}")
        elif f == 6:
            parts.append(f"is_local={bool(v)}")
        elif f == 7:
            other = v.decode(errors="replace")
            parts.append(f"other_failure='{other}'")
        elif f == 9:
            is_udp = bool(v)
            parts.append(f"is_udp={is_udp}")
        else:
            parts.append(f"#{f}={v if w == 0 else v.hex()}")
    return f"PunchHoleResponse {{ {', '.join(parts)} }}"


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 1
    target = args[0]
    key = DEFAULT_KEY
    force_relay = False
    wait = 12.0
    i = 1
    while i < len(args):
        if args[i] == "--key" and i + 1 < len(args):
            key = args[i + 1]; i += 2
        elif args[i] == "--force-relay":
            force_relay = True; i += 1
        elif args[i] == "--timeout" and i + 1 < len(args):
            wait = float(args[i + 1]); i += 2
        else:
            print(f"未知参数 {args[i]}"); return 1

    print(f"目标 ID = {target}   force_relay = {force_relay}")
    print(f"服务器  = {SERVER[0]}:{SERVER[1]} (TCP, bytes_codec 分帧)")
    print(f"licence_key = {key[:12]}…{key[-4:]}（{'正确' if key == DEFAULT_KEY else '错误（探负路径）'}）")
    payload = punch_hole_request(target, key, force_relay)
    print(f"PunchHoleRequest = {len(payload)}B，帧头 {frame_encode(payload).hex()}\n")

    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.connect(SERVER)
    except OSError as e:
        print(f"❌ TCP 连接失败: {e}")
        return 1
    t0 = time.time()
    try:
        s.sendall(frame_encode(payload) + payload)
        body = tcp_recv_frame(s, wait)
        dt = (time.time() - t0) * 1000
        if body is None:
            print(f"⏱ {dt:.0f}ms 内无响应。")
            print("   · 若目标是**在线**设备，这是正常的：服务端把 PunchHole 经 UDP 转给了对端，")
            print("     等对端回连发 PunchHoleSent 才会有响应。对端不认这条协议就会一直静默。")
            print("   · 若目标是离线/不存在的设备，则应立刻收到 failure 响应 —— 那就说明有别的错。")
            return 2
        print(f"✅ {dt:.0f}ms 收到：{describe(body)}")
        fields = dict()
        for f, w, v in iter_fields(list(iter_fields(body))[0][2]):
            fields[f] = v
        if fields.get(3, 0) != 0:
            print(f"\n→ 负路径判定：failure={FAILURE.get(fields[3])}（服务端在 A 的 TCP 连接上直接回包）")
        else:
            print(f"\n→ 正路径判定：拿到对端地址 {fields.get(1) and addrmangle_decode(fields[1])}")
            print(f"   relay_server={fields.get(4, b'').decode(errors='replace')}  "
                  f"is_udp={bool(fields.get(9, 0))}")
        return 0
    finally:
        s.close()


if __name__ == "__main__":
    sys.exit(main())
