"""Measure the M60 knob's real volume curve with the webcam mic.

Plays quiet pink noise into the EQ sink and records the room with the default
mic while stepping the speaker's own volume (over Bluetooth LE, via m60-ble)
from the top down, then restores it. The level drop per step, from the
250 Hz-4 kHz band, becomes $STATE/m60-eq/knob-curve ("LEVEL DB" lines,
0 dB at the top), which `m60-eq` then uses for loudness and headroom instead
of its 3 dB/step guess.

Usage: m60-knob-calibrate.py [LEVEL_DB=-30] [STEPS=10]
"""
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

import numpy as np

RATE = 48000
STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "m60-eq"
FIFO = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")) / "m60-ble.cmd"
SINK = "omarchy_speaker_tuning_m60_eq"
LEVEL_DB = float(sys.argv[1]) if len(sys.argv) > 1 else -30
STEPS = int(sys.argv[2]) if len(sys.argv) > 2 else 10
SETTLE, MEASURE = 0.5, 0.9  # seconds per step: let the knob ramp, then listen
BAND = (250, 4000)


def knob():
    try:
        lv, mx, conn = (STATE / "knob").read_text().split()
        return int(lv), int(mx), conn == "1"
    except (OSError, ValueError):
        return None


def set_knob(level, timeout=3.0):
    with open(FIFO, "w") as f:
        f.write(f"set {level}\n")
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        k = knob()
        if k and k[0] == level:
            return True
        time.sleep(0.05)
    return False


def pink(n, rng):
    """Pink noise (1/f power) by shaping white noise in the frequency domain."""
    spec = np.fft.rfft(rng.standard_normal(n))
    f = np.fft.rfftfreq(n, 1 / RATE)
    spec[1:] /= np.sqrt(f[1:])
    spec[0] = 0
    x = np.fft.irfft(spec, n)
    return x / np.sqrt(np.mean(x ** 2))


class Recorder(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.proc = subprocess.Popen(
            ["pw-record", "--raw", "--rate", str(RATE), "--channels", "1", "--format", "f32",
             "-P", "{ node.name = m60_knob_calibrate_mic }", "-"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.chunks, self.t0 = [], None

    def run(self):
        while True:
            b = self.proc.stdout.read(4800 * 4)
            if not b:
                return
            if self.t0 is None:
                self.t0 = time.monotonic() - len(b) / 4 / RATE
            self.chunks.append(np.frombuffer(b, dtype=np.float32))

    def window(self, t_start, t_end):
        x = np.concatenate(self.chunks) if self.chunks else np.zeros(0, np.float32)
        a, b = int((t_start - self.t0) * RATE), int((t_end - self.t0) * RATE)
        return x[max(a, 0):max(b, 0)]

    def stop(self):
        self.proc.terminate()


def band_power(x):
    if len(x) < RATE // 4:
        return None
    w = np.hanning(len(x))
    p = np.abs(np.fft.rfft(x * w)) ** 2
    f = np.fft.rfftfreq(len(x), 1 / RATE)
    return float(np.sum(p[(f >= BAND[0]) & (f <= BAND[1])]))


def main():
    k = knob()
    if not k or not k[2] or not FIFO.is_fifo():
        sys.exit("The speaker isn't connected over Bluetooth LE (m60-ble), so its volume can't be stepped.")
    start, top, _ = k
    levels = list(range(top, max(top - STEPS, 1) - 1, -1))
    rng = np.random.default_rng(1)

    hold = subprocess.Popen(["webcam-mic", "120"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    rec = Recorder()
    rec.start()
    play = None
    marks = []
    try:
        time.sleep(1.5)  # camera and mic start
        if not set_knob(top):
            sys.exit("The speaker didn't take the volume change.")
        t = time.monotonic()
        time.sleep(1.0)
        bg = (t + 0.1, time.monotonic())
        total = 1.0 + len(levels) * (SETTLE + MEASURE + 0.15) + 1.0
        noise = (pink(int(RATE * total), rng) * 10 ** (LEVEL_DB / 20)).astype(np.float32)
        fade = int(RATE * 0.2)
        noise[:fade] *= np.linspace(0, 1, fade, dtype=np.float32)
        noise[-fade:] *= np.linspace(1, 0, fade, dtype=np.float32)
        play = subprocess.Popen(
            ["pw-play", "--raw", "--rate", str(RATE), "--channels", "2", "--format", "f32",
             "--target", SINK, "-P", "{ node.name = m60_knob_calibrate_noise media.role = Test }", "-"],
            stdin=subprocess.PIPE, stderr=subprocess.DEVNULL)
        threading.Thread(target=lambda: (play.stdin.write(np.repeat(noise, 2).tobytes()), play.stdin.close()),
                         daemon=True).start()
        time.sleep(1.0)
        for lv in levels:
            if not set_knob(lv):
                print(f"level {lv}: the speaker didn't confirm; stopping", file=sys.stderr)
                break
            time.sleep(SETTLE)
            a = time.monotonic()
            time.sleep(MEASURE)
            marks.append((lv, a, time.monotonic()))
            print(f"  level {lv}/{top} recorded", file=sys.stderr, flush=True)
    finally:
        if play:
            play.terminate()
        set_knob(start)
        time.sleep(0.3)
        rec.stop()
        hold.terminate()

    p_bg = band_power(rec.window(*bg)) or 0.0
    ref, curve = None, []
    for lv, a, b in marks:
        p = band_power(rec.window(a, b))
        if p is None:
            continue
        net = p - p_bg
        if net < 3 * p_bg:  # under ~6 dB above the room: no longer trustworthy
            print(f"  level {lv}: too close to the room's noise; stopping there", file=sys.stderr)
            break
        db = 10 * np.log10(net)
        ref = db if ref is None else ref
        curve.append((lv, db - ref))
    if len(curve) < 3:
        sys.exit("Not enough clean steps (is the mic working? is something else playing?).")
    lv, db = np.array([c[0] for c in curve]), np.array([c[1] for c in curve])
    slope = float(np.polyfit(lv, db, 1)[0])
    out = "".join(f"{l} {d:.2f}\n" for l, d in curve)
    (STATE / "knob-curve").write_text(out)
    print(out, end="")
    print(f"about {slope:.2f} dB per step; saved to {STATE / 'knob-curve'}")


if __name__ == "__main__":
    main()
