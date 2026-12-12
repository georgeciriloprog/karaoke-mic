"""Protótipo do supressor de microfonia (espelha o que vai para Swift).

Cadeia por amostra: gate -> ganho automático -> notches (biquads) -> frequency shift -> limitador.
Detector: FFT 4096 com hop 1024, procura picos estreitos, persistentes e que não diminuem.
"""
import numpy as np
from scipy.signal import lfilter

FS = 48000
N_FFT = 4096
HOP = 1024

HILBERT_A1 = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737]
HILBERT_A2 = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278]


def peaking(f0, gain_db, q, fs=FS):
    A = 10 ** (gain_db / 40)
    w = 2 * np.pi * f0 / fs
    al = np.sin(w) / (2 * q)
    b = np.array([1 + al * A, -2 * np.cos(w), 1 - al * A])
    a = np.array([1 + al / A, -2 * np.cos(w), 1 - al / A])
    return b / a[0], a / a[0]


class Suppressor:
    def __init__(self, shift_hz=5.0, enable_notch=True, enable_shift=True,
                 enable_gate=True, enable_autogain=True, max_notches=12, half_test=False):
        self.half_test = half_test
        self.shift_hz = shift_hz
        self.en_notch, self.en_shift = enable_notch, enable_shift
        self.en_gate, self.en_ag = enable_gate, enable_autogain
        self.max_notches = max_notches
        self.notches = []          # dicts: f, gain, b, a, zi, age
        self.hist = np.zeros(N_FFT)
        self.pending = 0
        self.cands = []            # lista por hop de (bin, db)
        self.win = np.hanning(N_FFT)
        # hilbert states
        self.h1 = [np.zeros(2) for _ in HILBERT_A1]
        self.h2 = [np.zeros(2) for _ in HILBERT_A2]
        self.h1_last = 0.0
        self.phase = 0.0
        # gate / ganho automático
        self.env = 0.0
        self.gate_gain = 1.0
        self.auto_db = 0.0
        self.since_detect = 0
        self.detections = 0
        self.clock = 0
        self.recent = []
        self.last_ag = -FS

    # ---------- detector ----------
    def _analyze(self):
        spec = np.abs(np.fft.rfft(self.hist * self.win)) / (N_FFT / 4)
        db = 20 * np.log10(spec + 1e-9)
        lo, hi = int(150 * N_FFT / FS), int(10000 * N_FFT / FS)
        peaks = {}
        for k in range(lo, min(hi * 2, len(db) - 14)):
            v = db[k]
            if v < -60 or v < db[k - 1] or v < db[k + 1]:
                continue
            neigh = np.concatenate([db[k - 12:k - 3], db[k + 4:k + 13]])
            peaks[k] = (v, v - np.mean(neigh))

        def has_peak(f_bin, ref):
            kk = int(round(f_bin))
            return any(kk + d in peaks and peaks[kk + d][0] > ref - 25 and peaks[kk + d][1] > 6
                       for d in (-2, -1, 0, 1, 2))

        found = []
        for k, (v, pnpr) in peaks.items():
            if k >= hi or v < -45 or pnpr < 12:
                continue
            # voz tem harmônicos (2f ou f/2); microfonia é quase senoide pura
            if has_peak(2 * k, v) or (self.half_test and has_peak(k / 2, v)):
                continue
            found.append((k, v))
        found.sort(key=lambda t: -t[1])
        found = found[:4]
        self.cands.append(found)
        self.cands = self.cands[-8:]
        if len(self.cands) < 8:
            return
        for k, v in found:
            # persistente em todos os 8 últimos hops (~170 ms) e crescendo >= 2 dB,
            # ou já muito forte e estável
            hits = [next((vv for kk, vv in h if abs(kk - k) <= 1), None) for h in self.cands]
            if any(x is None for x in hits):
                continue
            growing = hits[-1] - hits[0] >= 2.0
            loud = min(hits) > -20
            if growing or loud:
                # interpolação parabólica
                a_, b_, c_ = db[k - 1], db[k], db[k + 1]
                p = 0.5 * (a_ - c_) / (a_ - 2 * b_ + c_ + 1e-12)
                self._add_notch((k + p) * FS / N_FFT)
                self.cands = [[(kk, vv) for kk, vv in h if abs(kk - k) > 1] for h in self.cands]

    def _add_notch(self, f):
        self.detections += 1
        # apitos repetidos em pouco tempo = retorno forte em banda larga: baixa o ganho
        self.recent = [t for t in getattr(self, 'recent', []) if self.clock - t < 3 * FS] + [self.clock]
        if self.en_ag and len(self.recent) >= 3 and self.clock - getattr(self, 'last_ag', -FS) > FS // 2:
            self.auto_db = max(self.auto_db - 3, -18)
            self.last_ag = self.clock
        self.since_detect = 0
        for n in self.notches:
            if abs(np.log2(f / n['f'])) < 1 / 24:
                if n['gain'] <= -30 and self.en_ag:
                    # já cortou o máximo nessa frequência e continua apitando: baixa o ganho geral
                    self.auto_db = max(self.auto_db - 3, -18)
                n['gain'] = max(n['gain'] - 6, -30)
                n['b'], n['a'] = peaking(n['f'], n['gain'], 12)
                break
        else:
            if len(self.notches) >= self.max_notches:
                self.notches.pop(0)
                if self.en_ag:
                    self.auto_db = max(self.auto_db - 3, -18)
            b, a = peaking(f, -12, 12)
            self.notches.append(dict(f=f, gain=-12, b=b, a=a, zi=np.zeros(2)))

    # ---------- processamento ----------
    def process(self, x):
        x = np.asarray(x, dtype=float)
        n = len(x)
        # gate (expansor): envelope rápido
        if self.en_gate:
            out = np.empty(n)
            for i, s in enumerate(x):
                a = abs(s)
                self.env += (0.01 if a > self.env else 0.0003) * (a - self.env)
                target = 1.0 if self.env > 10 ** (-48 / 20) else 10 ** (-18 / 20)
                self.gate_gain += (0.02 if target > self.gate_gain else 0.0005) * (target - self.gate_gain)
                out[i] = s * self.gate_gain
            x = out
        x = x * 10 ** (self.auto_db / 20)
        if self.en_notch:
            for nt in self.notches:
                x, nt['zi'] = lfilter(nt['b'], nt['a'], x, zi=nt['zi'])
        if self.en_shift:
            p1 = x.copy()
            for st, a in zip(self.h1, HILBERT_A1):
                a2 = a * a
                p1, st[:] = lfilter([a2, 0, -1], [1, 0, -a2], p1, zi=st)
            p2 = x.copy()
            for st, a in zip(self.h2, HILBERT_A2):
                a2 = a * a
                p2, st[:] = lfilter([a2, 0, -1], [1, 0, -a2], p2, zi=st)
            re = np.concatenate([[self.h1_last], p1[:-1]])
            self.h1_last = p1[-1]
            ph = self.phase + 2 * np.pi * self.shift_hz / FS * np.arange(n)
            self.phase = (ph[-1] + 2 * np.pi * self.shift_hz / FS) % (2 * np.pi)
            x = re * np.cos(ph) - p2 * np.sin(ph)
        # limitador suave
        x = np.tanh(x * 1.2) / 1.2
        # análise na saída (o que vai pra caixa)
        self.hist = np.concatenate([self.hist[n:], x])
        self.pending += n
        while self.pending >= HOP:
            self.pending -= HOP
            self.clock = getattr(self, 'clock', 0) + HOP
            if self.en_notch:
                self._analyze()
            self.since_detect += HOP
        if self.en_ag and self.since_detect > 5 * FS and self.auto_db < 0:
            self.auto_db = min(self.auto_db + 1, 0)
            self.since_detect = 4 * FS
        return x
