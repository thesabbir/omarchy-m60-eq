"""m60-ble: follow the Edifier M60's own volume (knob / remote) over Bluetooth LE.

The M60's knob is invisible over USB; the ConneX control channel (BLE GATT
service 4809f601-...) reports it instead, and pushes a frame on every click.
This keeps that channel open and:

  - writes "LEVEL MAX CONNECTED" (e.g. "13 16 1") to $STATE/m60-eq/knob
    and runs `m60-eq _knob` on every change, so loudness and headroom follow it;
  - takes "set N" / "up" / "down" lines on $XDG_RUNTIME_DIR/m60-ble.cmd to set
    the speaker's volume (0-MAX).

Protocol (community reverse-engineering, checked on firmware 2.4.1):
host -> speaker  AA EC <op> <len16> <payload> <sum8>
speaker -> host  BB EC <op> <len16> <payload> <sum8>
op 0x66 volume query/notify, payload <max> <current>; op 0x67 set volume <v>.

The speaker takes one BLE connection at a time: while this runs, the ConneX
phone app can't connect. No pairing is needed.
"""
import asyncio
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from bleak import BleakClient, BleakScanner

SVC = "4809f601-1a48-11e9-ab14-d663bd873d93"
NOTIFY = "48090001-1a48-11e9-ab14-d663bd873d93"
WRITE = "48090002-1a48-11e9-ab14-d663bd873d93"
ADV = "0000f600-0000-1000-8000-00805f9b34fb"
OP_VOL, OP_SET_VOL = 0x66, 0x67

STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "m60-eq"
KNOB = STATE / "knob"
ADDR = STATE / "ble-addr"
CMD = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")) / "m60-ble.cmd"
EQ = os.environ.get("M60_EQ", str(Path(__file__).resolve().parent / "m60-eq"))


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def frame(op, payload=b""):
    b = bytes([0xAA, 0xEC, op, len(payload) >> 8, len(payload) & 0xFF]) + bytes(payload)
    return b + bytes([sum(b) & 0xFF])


def parse(data):
    """(op, payload) for a well-formed speaker frame, else None."""
    if len(data) < 6 or data[0] not in (0xBB, 0xCC) or data[1] != 0xEC:
        return None
    n = (data[3] << 8) | data[4]
    if len(data) != 6 + n or sum(data[:-1]) & 0xFF != data[-1]:
        return None
    return data[2], bytes(data[5:5 + n])


class Follower:
    def __init__(self):
        self.level = self.max = None
        self.connected = False
        self.client = None
        self.notify_proc = None
        self.pending = False
        self.load()

    def load(self):
        try:
            lv, mx, _ = KNOB.read_text().split()
            self.level, self.max = int(lv), int(mx)
        except (OSError, ValueError):
            pass

    def save(self):
        if self.level is None:
            return
        STATE.mkdir(parents=True, exist_ok=True)
        tmp = KNOB.with_suffix(".tmp")
        tmp.write_text(f"{self.level} {self.max} {int(self.connected)}\n")
        tmp.replace(KNOB)

    def notify_eq(self):
        # One `m60-eq _knob` at a time; a click during a run triggers one more.
        if self.notify_proc and self.notify_proc.poll() is None:
            self.pending = True
            return
        self.pending = False
        self.notify_proc = subprocess.Popen([EQ, "_knob"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def on_frame(self, _, data: bytearray):
        p = parse(data)
        if not p:
            return
        op, payload = p
        if op == OP_VOL and len(payload) == 2:
            mx, lv = payload[0], payload[1]
            if 0 < mx <= 100 and 0 <= lv <= mx and (lv, mx) != (self.level, self.max):
                self.level, self.max = lv, mx
                log(f"volume {lv}/{mx}")
                self.save()
                self.notify_eq()

    async def send(self, op, payload=b""):
        if self.client and self.client.is_connected:
            await self.client.write_gatt_char(WRITE, frame(op, payload), response=True)

    async def command(self, line):
        words = line.split()
        if not words or self.max is None:
            return
        cur = self.level or 0
        if words[0] == "set" and len(words) == 2 and words[1].isdigit():
            want = int(words[1])
        elif words[0] == "up":
            want = cur + 1
        elif words[0] == "down":
            want = cur - 1
        else:
            return
        want = max(0, min(self.max, want))
        await self.send(OP_SET_VOL, bytes([want]))
        await asyncio.sleep(0.3)
        await self.send(OP_VOL)  # the ACK alone doesn't prove it took

    async def find(self):
        if ADDR.exists():
            addr = ADDR.read_text().strip()
            dev = await BleakScanner.find_device_by_address(addr, timeout=20)
            if dev:
                return dev
        dev = await BleakScanner.find_device_by_filter(
            lambda d, a: ADV in [u.lower() for u in a.service_uuids], timeout=20)
        if dev:
            STATE.mkdir(parents=True, exist_ok=True)
            ADDR.write_text(dev.address + "\n")
        return dev

    async def session(self):
        dev = await self.find()
        if not dev:
            return False
        gone = asyncio.Event()
        async with BleakClient(dev, timeout=40, disconnected_callback=lambda _: gone.set()) as c:
            if SVC not in {s.uuid for s in c.services}:
                log("control service not exposed yet (speaker idle?)")
                return False
            self.client = c
            await c.start_notify(NOTIFY, self.on_frame)
            self.connected = True
            log(f"connected to {dev.address}")
            await self.send(OP_VOL)
            self.save()
            try:
                while not gone.is_set():
                    try:
                        await asyncio.wait_for(gone.wait(), timeout=60)
                    except asyncio.TimeoutError:
                        await self.send(OP_VOL)  # keepalive; also catches a missed push
                        if self.pending:
                            self.notify_eq()
            finally:
                self.client = None
                self.connected = False
                self.save()
                log("disconnected")
        return True

    async def run(self):
        delay = 5
        while True:
            try:
                ok = await self.session()
                if not ok:
                    log(f"speaker not advertising; retrying in {min(delay * 2, 60)} s")
                delay = 5 if ok else min(delay * 2, 60)
            except Exception as e:  # BlueZ errors, adapter off, speaker off
                log(f"ble: {type(e).__name__}: {e}")
                delay = min(delay * 2, 60)
            await asyncio.sleep(delay)


async def commands(f: Follower):
    if CMD.exists() and not CMD.is_fifo():
        CMD.unlink()
    if not CMD.exists():
        os.mkfifo(CMD, 0o600)
    fd = os.open(CMD, os.O_RDWR | os.O_NONBLOCK)  # RDWR: never sees EOF
    loop = asyncio.get_running_loop()
    q = asyncio.Queue()
    buf = b""

    def readable():
        nonlocal buf
        try:
            buf += os.read(fd, 4096)
        except BlockingIOError:
            return
        buf = buf[-4096:]
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            q.put_nowait(line.decode("ascii", "replace")[:64])

    loop.add_reader(fd, readable)
    while True:
        line = await q.get()
        try:
            await f.command(line)
        except Exception as e:
            log(f"command {line!r}: {e}")


async def main():
    f = Follower()
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    for s in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(s, stop.set)
    tasks = [asyncio.create_task(f.run()), asyncio.create_task(commands(f))]
    await stop.wait()
    for t in tasks:
        t.cancel()
    f.connected = False
    f.save()


if __name__ == "__main__":
    asyncio.run(main())
