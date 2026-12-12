# goertzel.py WAV FREQ...: level of each tone (dBFS) in a 96 kHz stereo f32 WAV, skipping the edges.
import sys, struct, math
d = open(sys.argv[1], 'rb').read(); i = d.find(b'data'); raw = d[i+8:]
n = len(raw) // 8; x = struct.unpack('<%df' % (n*2), raw[:n*8])
L, R = x[0::2], x[1::2]
# skip first/last 0.3 s
rate = 96000; L = L[int(.4*rate):-int(.3*rate)]; R = R[int(.4*rate):-int(.3*rate)]
def lvl(s, f):
    w = 2*math.pi*f/rate; c = 2*math.cos(w); s1 = s2 = 0.0
    for v in s: s0 = v + c*s1 - s2; s2 = s1; s1 = s0
    p = s1*s1 + s2*s2 - c*s1*s2; a = 2*math.sqrt(max(p, 0))/len(s)
    return 20*math.log10(a) if a > 0 else -200
for f in map(float, sys.argv[2:]):
    print(f"{f:7.0f} Hz  L {lvl(L,f):7.1f} dB  R {lvl(R,f):7.1f} dB")
