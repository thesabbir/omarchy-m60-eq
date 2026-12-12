"""Live spectrum of what the M60 EQ sends to the speaker, for the bar panel.

Taps the EQ's output stream (post-EQ, post-limiter) with a passive pw-record,
and prints one line per frame: BANDS space-separated levels in dBFS (integers,
-100..0) on log-spaced bands from FMIN to FMAX, matching the panel's 20 Hz-20 kHz
log axis. Levels rise instantly and fall at DECAY dB/s, like a meter.

usage: m60-spectrum.py OUTPUT_NODE [BANDS] [FPS]
"""
import os
import signal
import subprocess
import sys
import time

import ctypes

import numpy as np


def die_with_parent():
    """Exit when the parent goes away (the panel closing, or uv being killed)."""
    ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG


die_with_parent()

node = sys.argv[1]
BANDS = int(sys.argv[2]) if len(sys.argv) > 2 else 64
FPS = int(sys.argv[3]) if len(sys.argv) > 3 else 30
RATE, N, FMIN, FMAX, DECAY, FLOOR = 48000, 4096, 20.0, 20000.0, 30.0, -100.0
HOP = RATE // FPS
TAP = "omarchy_speaker_tuning_m60_eq_spectrum"  # prefix keeps it out of Omarchy's app list

rec = subprocess.Popen(
    ["pw-record", "--raw", "--rate", str(RATE), "--channels", "2", "--format", "f32", "--latency", "20ms",
     "-P", "{ node.name = %s node.autoconnect = false node.passive = true media.role = DSP }" % TAP, "-"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)


def stop(*_):
    rec.terminate()
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGPIPE, stop)

# Wire the tap to the EQ output (WirePlumber leaves passive, non-autoconnect
# streams alone). Retry while either side is still appearing.
for _ in range(50):
    ok = all(subprocess.run(["pw-link", f"{node}:output_{ch}", f"{TAP}:input_{ch}"],
                            stderr=subprocess.DEVNULL, stdout=subprocess.DEVNULL).returncode in (0, 1)
             for ch in ("FL", "FR"))
    links = subprocess.run(["pw-link", "-l"], capture_output=True, text=True).stdout
    if f"{TAP}:input_FR" in links and "|<- " + f"{node}:output_FR" in links:
        break
    time.sleep(0.1)

# Band edges, log-spaced; each band takes the strongest FFT bin it covers, and
# a band narrower than one bin reads the nearest bin (so the bass isn't empty).
freqs = np.fft.rfftfreq(N, 1 / RATE)
edges = FMIN * (FMAX / FMIN) ** (np.arange(BANDS + 1) / BANDS)
lo = np.searchsorted(freqs, edges[:-1])
hi = np.maximum(np.searchsorted(freqs, edges[1:]), lo + 1)
win = np.hanning(N).astype(np.float32)
norm = 2.0 / win.sum()  # full-scale sine reads 0 dBFS
buf = np.zeros(N, np.float32)
level = np.full(BANDS, FLOOR)
last = time.monotonic()
need = HOP * 8  # bytes per hop: 2 channels x 4 bytes
out = sys.stdout

while True:
    chunk = rec.stdout.read(need)
    if not chunk or len(chunk) < need:
        break
    x = np.frombuffer(chunk, np.float32).reshape(-1, 2).mean(axis=1)
    buf = np.concatenate((buf, x))[-N:]
    mag = np.abs(np.fft.rfft(buf * win)) * norm
    peak = np.array([mag[a:b].max() for a, b in zip(lo, hi)])
    db = 20 * np.log10(np.maximum(peak, 1e-6))
    now = time.monotonic()
    level = np.maximum(db, level - DECAY * (now - last))
    level = np.clip(level, FLOOR, 0)
    last = now
    try:
        out.write(" ".join(str(int(round(v))) for v in level) + "\n")
        out.flush()
    except BrokenPipeError:
        stop()
stop()
