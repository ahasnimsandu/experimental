#!/usr/bin/env python3
"""
serial_enum.py — differential explorer for the realme Buds Air 5 vendor serial port.

Frame observed so far: 0xAA | LEN | PAYLOAD[LEN] | (possible CKSUM)
Strategy:
  1. passive listen (unsolicited events / heartbeat)
  2. determinism test (same command twice -> same response?)
  3. AT-style command sweep
  4. binary frame sweep
  5. byte-influence diff analysis (which input bytes steer which response bytes)
"""
import os, sys, time, termios, select, itertools

PORT = "/dev/cu.realmeBudsAir5"
BAUD = 115200

def open_port():
    fd = os.open(PORT, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = attrs
    iflag = 0; oflag = 0; lflag = 0
    cflag |= termios.CLOCAL | termios.CREAD
    cflag &= ~termios.CSIZE; cflag |= termios.CS8
    cflag &= ~(termios.PARENB | termios.CSTOPB)
    cc[termios.VMIN] = 0; cc[termios.VTIME] = 1
    termios.tcsetattr(fd, termios.TCSANOW, [iflag, oflag, cflag, lflag,
                                            termios.B115200, termios.B115200, cc])
    time.sleep(0.15)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd

def drain(fd, quiet=0.25, maxwait=1.0):
    """Read until `quiet` seconds pass with no data (or maxwait)."""
    buf = b""
    deadline = time.time() + maxwait
    last = time.time()
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if chunk:
                buf += chunk; last = time.time()
        elif buf and time.time() - last >= quiet:
            break
    return buf

def send(fd, data: bytes, wait=0.6):
    try:
        termios.tcflush(fd, termios.TCIOFLUSH)
    except OSError:
        pass
    time.sleep(0.05)
    os.write(fd, data)
    return drain(fd, quiet=0.2, maxwait=wait)

def hx(b, n=160):
    return b[:n].hex(" ") + ("…" if len(b) > n else "")

def analyze_frames(b: bytes):
    """Split 0xAA-framed responses."""
    out, i = [], 0
    while i < len(b):
        if b[i] == 0xAA and i + 1 < len(b):
            ln = b[i+1]
            if i + 2 + ln <= len(b):
                payload = b[i+2:i+2+ln]
                tail = b[i+2+ln:i+2+ln+2]
                out.append((ln, payload, tail, b[i:i+2+ln+len(tail)]))
                i += 2 + ln + len(tail)
                continue
        i += 1
    return out

def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "all"
    fd = open_port()

    if mode in ("all", "listen"):
        print("=== 1. passive listen 3s ===")
        time.sleep(0.2)
        p = drain(fd, quiet=0.4, maxwait=3.0)
        print(f"unsolicited: {len(p)}B {hx(p) if p else '(none)'}")

    if mode in ("all", "at"):
        print("\n=== 2. determinism: AT x2 ===")
        r1 = send(fd, b"AT\r\n")
        r2 = send(fd, b"AT\r\n")
        print(f"R1: {hx(r1)}")
        print(f"R2: {hx(r2)}  -> {'DETERMINISTIC' if r1 == r2 else 'VARIABLE (async or seq++)'}")

        print("\n=== 3. AT command sweep ===")
        cmds = [
            b"AT\r\n", b"AT?\r\n", b"AT+\r\n", b"ATI\r\n", b"AT+GMR\r\n",
            b"AT+VERSION?\r\n", b"AT+VERSION\r\n", b"AT+HELP\r\n", b"AT+LIST?\r\n",
            b"AT+MAC?\r\n", b"AT+SN?\r\n", b"AT+BUILD?\r\n", b"AT+VER?\r\n",
            b"AT+CFG?\r\n", b"AT+DBG?\r\n", b"AT+DFU?\r\n", b"AT+FLASH?\r\n",
            b"AT+ANC?\r\n", b"AT+EQ?\r\n", b"AT+CODEC?\r\n",
            b"version\r\n", b"help\r\n", b"info\r\n", b"?\r\n", b"\r\n",
        ]
        for c in cmds:
            r = send(fd, c, wait=0.45)
            if r:
                frames = analyze_frames(r)
                desc = " | ".join(f"len={ln} pay={hx(pl,48)} tail={tl.hex(' ')}" for ln, pl, tl, _ in frames) \
                       if frames else f"raw: {hx(r, 80)}"
                print(f"  {c!r:24} -> {len(r):3}B  {desc}")
            else:
                print(f"  {c!r:24} -> silence")

    if mode in ("all", "bin"):
        print("\n=== 4. binary frame sweep ===")
        # AA | LEN | PAYLOAD | 00  — guess cmd bytes
        bin_probes = []
        for cmd in (0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0E, 0x10, 0x20, 0x3D, 0x46, 0xFF):
            bin_probes.append((f"AA 01 {cmd:02X} 00", bytes([0xAA, 0x01, cmd, 0x00])))
        # zero-payload ping
        bin_probes.append(("AA 00", bytes([0xAA, 0x00])))
        bin_probes.append(("AA 00 00", bytes([0xAA, 0x00, 0x00])))
        # length-correct echoes of the observed AT-response shape
        bin_probes.append(("AA 04 00 00 04 02 00", bytes([0xAA, 0x04, 0x00, 0x00, 0x04, 0x02, 0x00])))
        for label, payload in bin_probes:
            r = send(fd, payload, wait=0.4)
            if r:
                frames = analyze_frames(r)
                desc = " | ".join(f"len={ln} pay={hx(pl,56)}" for ln, pl, _, _ in frames) \
                       if frames else f"raw: {hx(r, 80)}"
                print(f"  {label:24} -> {len(r):3}B  {desc}")
            else:
                print(f"  {label:24} -> silence")

    if mode in ("all", "influence"):
        print("\n=== 5. byte-influence: vary one byte of a working frame ===")
        # Base: the response to AT was 0x0D-framed. Try: AA | len | payload...
        # Use "AT+VERSION?" response shape as base command guess:
        # send AA <len> <00 00 0e 05 ...> variants is speculative; instead vary AT suffix.
        base = b"AT"
        variants = [b"AT\r\n", b"AT\r", b"AT\n", b"AT", b"BT\r\n", b"AT+X\r\n",
                    b"AT1\r\n", b"AT0\r\n", b"AT+\xff\r\n"]
        for v in variants:
            r = send(fd, v, wait=0.4)
            frames = analyze_frames(r)
            if frames:
                ln, pl, tl, _ = frames[0]
                print(f"  {v!r:20} -> len={ln:3} pay={hx(pl,60)}")
            else:
                print(f"  {v!r:20} -> {hx(r, 60) if r else 'silence'}")

    try:
        os.close(fd)
    except OSError:
        pass
    print("\nserial_enum done")

if __name__ == "__main__":
    main()
