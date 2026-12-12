"""Simula mic do iPhone ao lado da caixa Bluetooth (atraso ~200 ms) e mede a microfonia."""
import sys
import numpy as np
from scipy.signal import lfilter, fftconvolve
from suppressor import Suppressor, FS, peaking

rng = np.random.default_rng(1)
DUR = float(__import__("os").environ.get("DUR", "24"))
N = int(DUR * FS)
BT_DELAY = int(0.20 * FS)
BLOCK = 256


def make_voice():
    t = np.arange(N) / FS
    f0 = np.interp(t, [0, 4, 8, 12, 16, 20, 24], [220, 262, 330, 294, 247, 220, 196])
    f0 = f0 * (1 + 0.012 * np.sin(2 * np.pi * 5.5 * t))  # vibrato
    ph = 2 * np.pi * np.cumsum(f0) / FS
    v = sum((0.5 / h) * np.sin(h * ph) for h in range(1, 12))
    # frases de 3 s com 1 s de silêncio
    env = ((t % 4.0) < 3.0).astype(float)
    env = lfilter([0.002], [1, -0.998], env)
    v = v * env * 0.12 + rng.normal(0, 0.0005, N)
    return v


def make_path(loop_gain_db):
    # resposta caixa->mic: reflexões decaindo + ressonâncias da caixa
    L = int(float(__import__("os").environ.get("IRLEN", "0.12")) * FS)
    h = rng.normal(0, 1, L) * np.exp(-np.arange(L) / (0.025 * FS))
    h[0:40] += np.hanning(80)[:40] * 6  # som direto forte (mic colado)
    for f, g in [(820, 9), (1650, 7), (2900, 8), (430, 5)]:
        b, a = peaking(f, g, 8)
        h = lfilter(b, a, h)
    H = np.abs(np.fft.rfft(h, 1 << 16))
    h = h / H.max() * 10 ** (loop_gain_db / 20)   # pico do loop = loop_gain_db
    return h


def run(sup, h, voice):
    out = np.zeros(N)
    mic = np.zeros(N)
    for s in range(0, N, BLOCK):
        e = s + BLOCK
        # retorno acústico: saída atrasada pelo BT convoluída com o caminho
        fb = np.zeros(BLOCK)
        src_end = s - BT_DELAY + BLOCK
        if src_end > 0:
            lo = max(0, s - BT_DELAY - len(h))
            seg = out[lo:src_end]
            c = fftconvolve(seg, h)[: len(seg)]
            fb = c[-BLOCK:] if len(c) >= BLOCK else np.pad(c, (BLOCK - len(c), 0))
        mic[s:e] = voice[s:e] + fb
        out[s:e] = sup.process(mic[s:e]) if sup else np.tanh(mic[s:e] * 1.2) / 1.2
    return out


def report(name, out, voice):
    seg = slice(int(8 * FS), N)
    gap = (np.arange(N) / FS % 4.0) > 3.3  # nos silêncios só sobra microfonia
    gap[: int(8 * FS)] = False
    howl = 20 * np.log10(np.sqrt(np.mean(out[gap] ** 2)) + 1e-9)
    tot = 20 * np.log10(np.sqrt(np.mean(out[seg] ** 2)) + 1e-9)
    v = 20 * np.log10(np.sqrt(np.mean(voice[seg] ** 2)) + 1e-9)
    print(f"{name:34s} saída {tot:6.1f} dB | voz {v:6.1f} dB | nos silêncios {howl:6.1f} dB")
    return howl


if __name__ == "__main__":
    voice = make_voice()
    if "--nofb" in sys.argv:
        s = Suppressor()
        report("SEM CAIXA (falso positivo?)", run(s, np.zeros(10), voice), voice)
        print(f"    notches: {[round(n['f']) for n in s.notches]} ganho auto {s.auto_db} dB")
        sys.exit()
    for lg in [float(x) for x in sys.argv[1:]] or [-3, 0, 3, 6]:
        h = make_path(lg)
        print(f"--- ganho do loop no pior ponto: {lg:+.0f} dB ---")
        report("sem supressão", run(None, h, voice), voice)
        report("só frequency shift", run(Suppressor(enable_notch=False, enable_gate=False, enable_autogain=False), h, voice), voice)
        s = Suppressor()
        report("completo", run(s, h, voice), voice)
        print(f"    notches: {[round(n['f']) for n in s.notches]} ganho auto {s.auto_db} dB, detecções {s.detections}")
