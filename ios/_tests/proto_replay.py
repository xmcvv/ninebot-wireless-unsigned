# -*- coding: utf-8 -*-
"""proto_replay.py —— 用 Python 复刻本轮 Swift 改法的解析逻辑，跑真实帧样本。

对应实现：
  BleClient.feed()        —— BLE 通知重组 + 切帧 + 校验和
  BleClient.dispatch()    —— cmd/idx/data 解释（读应答 idx 在 frame[6]）
  BleClient.identify()    —— 0x5B 应答 data[0:16]=authParam, data[16:30]=SN
  OtaClient.readResponse()+send() 的 BEGIN/VERIFY 解释 —— 16868
样本来源（项目内实测记录，不是本轮生成）：
  _out/01_分析报告/BLE认证通道实测_NUS_20261206.md  RX 0x5B 帧
  _backup/整理前_20261204_235846/.../01_分析报告_阶段汇总报告.md  BEGIN 响应
"""
import sys

def cks(body: bytes) -> int:
    return (~sum(body[2:]) & 0xFFFF)

def build(cmd, idx, data, src=0x3E, dst=0x23):
    body = bytes([0x5A, 0xA5, len(data) & 0xFF, src, dst, cmd, idx]) + data
    c = cks(body)
    return body + bytes([c & 0xFF, (c >> 8) & 0xFF])

def feed(buf: bytearray, chunk: bytes, on_frame):
    """等价 BleClient.feed：返回处理后的缓冲"""
    buf.extend(chunk)
    guard = 0
    while len(buf) >= 3:
        guard += 1
        if guard > 4096:
            buf.clear(); return buf
        if buf[0] != 0x5A or buf[1] != 0xA5:
            del buf[0]; continue
        ln = buf[2]; total = 9 + ln
        if len(buf) < total:
            return buf                      # 半帧，等后续通知
        frame = bytes(buf[:total])
        expect = cks(frame[:7 + ln])
        got = frame[7 + ln] | (frame[8 + ln] << 8)
        if expect != got:
            del buf[0]; continue           # 坏校验只丢 1 字节
        del buf[:total]
        on_frame(frame)
    return buf

def dispatch(frame: bytes):
    ln = frame[2]
    return {"dst": frame[3], "src": frame[4], "cmd": frame[5], "idx": frame[6],
            "data": frame[7:7 + ln], "wire_len": len(frame)}

# ---- 真实样本 ----
RX_5B = bytes.fromhex(
    "5a a5 1e 04 3e 5b 01 "
    "b2 d1 19 01 b4 7e 6d 7c 46 ab 4b 13 a4 5b 40 57 "
    "32 4c 44 41 47 32 35 33 39 4a 31 38 34 36 "
    "6c f5 00 00 00 00")
BEGIN_16868 = bytes.fromhex("5a a5 07 23 3e 0b 00 03 80 00 ff ff ff ff 0d fb")
E3_REPLY = build(0x04, 0xE3, b"DIRECT-XI4JhbFA6")
WRITE_ACK = build(0x05, 0x7D, bytes([0x28, 0x1A]))

results = []
frames = []
buf = bytearray()
# A. 单帧一次通知
for _ in feed(buf, RX_5B, frames.append):
    pass
a = dispatch(frames[-1])
sn = a["data"][16:30].decode()
results.append(("A 单帧", a["cmd"] == 0x5B and a["idx"] == 1 and sn == "2LDAG2539J1846", sn))

# B. 同一帧按 20 字节 MTU 分片
frames.clear(); buf = bytearray()
for off in range(0, len(RX_5B), 20):
    feed(buf, RX_5B[off:off + 20], frames.append)
results.append(("B 20B 分片重组", len(frames) == 1 and dispatch(frames[0])["data"][16:30].decode() == "2LDAG2539J1846", len(frames)))

# C. 三帧粘连（0x5B + E3 读应答 + 写 ACK），前面再垫 4 个零字节
frames.clear(); buf = bytearray()
feed(buf, b"\x00\x00\x00\x00" + RX_5B + E3_REPLY + WRITE_ACK, frames.append)
cmd_idx = [(dispatch(f)["cmd"], dispatch(f)["idx"]) for f in frames]
ok = (len(frames) == 3 and cmd_idx[0][0] == 0x5B
      and dispatch(frames[1])["cmd"] == 0x04 and dispatch(frames[1])["data"].decode() == "DIRECT-XI4JhbFA6"
      and dispatch(frames[2])["cmd"] == 0x05)
results.append(("C 粘连三帧 + 前置空字节", ok, cmd_idx))

# D. 校验被破坏的帧后面还有好帧
frames.clear(); buf = bytearray()
bad = bytearray(RX_5B); bad[10] ^= 0xFF          # 破坏 authParam 一个字节 → 校验必失败
feed(buf, bytes(bad) + E3_REPLY, frames.append)
cmds = [dispatch(f)["cmd"] for f in frames]
results.append(("D 坏帧丢弃后恢复", cmds == [0x04] and dispatch(frames[0])["data"].decode() == "DIRECT-XI4JhbFA6", cmds))

# E. 16868 BEGIN：status/window/resume
ln = BEGIN_16868[2]
status = BEGIN_16868[6]
data = BEGIN_16868[7:7 + ln]
window = (data[1] | (data[2] << 8)) if len(data) >= 3 else 0
resume = int.from_bytes(data[3:7], "little", signed=True) if len(data) >= 7 else -1
results.append(("E BEGIN 解释", status == 0 and window == 128 and resume == -1,
                {"status": status, "window": window, "resume": resume}))

# F. 16868 应答分两次 TCP read（先 5 字节，再剩余）
def read_response(chunks):
    buf = bytearray()
    for ch in chunks:
        buf.extend(ch)
        while True:
            if len(buf) < 3: break
            if buf[0] != 0x5A or buf[1] != 0xA5: del buf[0]; continue
            ln = buf[2]; total = 9 + ln
            if len(buf) < total: break
            f = bytes(buf[:total])
            if cks(f[:7 + ln]) != (f[7 + ln] | (f[8 + ln] << 8)):
                del buf[0]; continue
            del buf[:total]
            if f[5] == 0x0B: return f
    return None
r = read_response([BEGIN_16868[:5], BEGIN_16868[5:]])
results.append(("F 16868 跨 read 拼接", r is not None and r == BEGIN_16868, r is not None))

# G. 16868 status=5（要求重传）帧：应被识别为 retransmit
RETRANS = build(0x0B, 0x05, (0x00000020).to_bytes(4, "little"), src=0x23, dst=0x3E)  # frame[6]=status=5
r2 = read_response([RETRANS])
acked = int.from_bytes(r2[7:11], "little", signed=True) if r2[2] >= 4 else None
results.append(("G 重传应答", r2[6] == 5 and acked == 32, {"status": r2[6], "acked": acked}))

# H. BLE IAP 0x09 CRC = 完整 32 位 ~Σ(bytes)（旧 Swift 版误按 0xFFFF 截断；nbfw.py iap_crc 同口径）
IAP_SAMPLE = bytes([0xFF] * 300 + [0x01])

def iap_crc_bytes(d: bytes) -> int:
    s = 0
    for b in d:
        s = (s + b) & 0xFFFFFFFF
    return (~s) & 0xFFFFFFFF

def iap_crc_u16_bug(d: bytes) -> int:
    s = 0
    for b in d:
        s = (s + b) & 0xFFFF
    return (~s) & 0xFFFFFFFF

results.append(("H IAP CRC 32bit", iap_crc_bytes(IAP_SAMPLE) == 0xFFFED52A
                and iap_crc_bytes(IAP_SAMPLE) != iap_crc_u16_bug(IAP_SAMPLE),
                hex(iap_crc_bytes(IAP_SAMPLE))))

bad_count = 0
for name, ok, detail in results:
    print(("OK   " if ok else "FAIL ") + f"{name}  {detail}")
    bad_count += 0 if ok else 1
print("RESULT:", "PASS" if bad_count == 0 else f"FAIL({bad_count})")
sys.exit(0 if bad_count == 0 else 1)
