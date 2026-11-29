#!/usr/bin/env python3
# ttsd 的极简客户端：python3 ttscli.py <sock> <text> <speed> <out.wav>
# 成功返回 0 并把 wav 落到 out；失败返回非 0（tts.lua 据此回退到原二进制）。
import socket, sys, shutil, json, os

def main():
    if len(sys.argv) < 5:
        print("usage: ttscli.py <sock> <text> <speed> <out>", file=sys.stderr); return 2
    sock, text, speed, out = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
    try:
        sp = float(speed)
    except ValueError:
        sp = 1.0
    line = (f"SPD={sp:.3f}\t" if abs(sp - 1.0) > 1e-3 else "") + text
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(120)
        s.connect(sock)
        s.sendall((line.replace("\n", " ") + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            d = s.recv(65536)
            if not d: break
            buf += d
        s.close()
        r = json.loads(buf.decode().strip())
    except Exception as e:
        print(f"ttscli: {e}", file=sys.stderr); return 3
    if not r.get("ok") or not r.get("wav"):
        print(f"ttscli: ttsd error {r}", file=sys.stderr); return 4
    try:
        shutil.move(r["wav"], out)
    except Exception as e:
        print(f"ttscli: move {e}", file=sys.stderr); return 5
    print(json.dumps({k: r[k] for k in ("ms", "gen_ms", "sec", "sr") if k in r}))
    return 0

if __name__ == "__main__":
    sys.exit(main())
