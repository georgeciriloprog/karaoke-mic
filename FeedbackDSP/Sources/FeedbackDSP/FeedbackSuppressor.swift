import Foundation
import Accelerate

/// Supressor de microfonia em tempo real (mono).
///
/// Cadeia por amostra: gate -> ganho automático -> filtros notch -> frequency shift -> limitador.
/// Detector (na saída, a cada 1024 amostras): FFT 4096, procura picos estreitos, sem harmônico
/// em 2f (voz tem harmônicos, microfonia é quase senoide pura), presentes nos últimos 8 blocos
/// (~170 ms) e crescendo (ou já muito fortes). Para cada apito detectado, coloca/aprofunda um
/// notch estreito. Apitos repetidos baixam o ganho geral, que se recupera sozinho depois.
///
/// Protótipo e simulação em tools/feedback-sim (Python). Todo o processamento roda na thread
/// de áudio, sem alocação de memória depois de `configure`.
public final class FeedbackSuppressor {

    public struct Settings {
        public var enabled = true
        public var shiftHz: Float = 5
        public var notchEnabled = true
        public var shiftEnabled = true
        public var gateEnabled = true
        public var autoGainEnabled = true
        public init() {}
    }

    /// Lido pela thread de áudio a cada bloco; escrito pela interface.
    public var settings = Settings()

    // Estatísticas para a interface (leitura aproximada, apenas exibição).
    public private(set) var activeNotches = 0
    public private(set) var autoGainDb: Float = 0
    public private(set) var detections = 0
    public var notchFrequencies: [Float] { notches.filter { $0.active }.map { $0.freq } }

    private var resetRequested = false
    public func requestReset() { resetRequested = true }

    // MARK: Constantes
    public static let fftSize = 4096
    public static let hop = 1024
    static let maxNotches = 12
    static let historyHops = 8

    private var sampleRate: Float = 48_000

    // MARK: FFT / análise
    private let log2n = vDSP_Length(12)
    private var fftSetup: FFTSetup?
    private var ring = [Float](repeating: 0, count: FeedbackSuppressor.fftSize)
    private var ringPos = 0
    private var pending = 0
    private var window = [Float](repeating: 0, count: FeedbackSuppressor.fftSize)
    private var frame = [Float](repeating: 0, count: FeedbackSuppressor.fftSize)
    private var re = [Float](repeating: 0, count: FeedbackSuppressor.fftSize / 2)
    private var im = [Float](repeating: 0, count: FeedbackSuppressor.fftSize / 2)
    private var db = [Float](repeating: -200, count: FeedbackSuppressor.fftSize / 2)
    private var prefix = [Float](repeating: 0, count: FeedbackSuppressor.fftSize / 2 + 1)
    private var peakLevel = [Float](repeating: -200, count: FeedbackSuppressor.fftSize / 2)
    private var peakPnpr = [Float](repeating: 0, count: FeedbackSuppressor.fftSize / 2)

    // candidatos dos últimos 8 blocos (até 4 por bloco)
    private var candBin = [Int](repeating: -100, count: FeedbackSuppressor.historyHops * 4)
    private var candDb = [Float](repeating: -200, count: FeedbackSuppressor.historyHops * 4)
    private var fb = [Int](repeating: -100, count: 4)      // candidatos do bloco atual
    private var fv = [Float](repeating: -200, count: 4)
    private var candHops = 0
    private var candHead = 0          // índice do bloco mais antigo

    private var clock = 0
    private var sinceDetect = 0
    private var recent = [Int](repeating: Int.min / 2, count: 3)
    private var lastAutoGain = Int.min / 2

    // MARK: Notches
    private struct Notch {
        var active = false
        var freq: Float = 0
        var gainDb: Float = 0
        var order = 0
        var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
        var z1: Float = 0, z2: Float = 0
    }
    private var notches = [Notch](repeating: Notch(), count: FeedbackSuppressor.maxNotches)
    private var notchOrder = 0

    // MARK: Hilbert (frequency shift)
    private static let hA1: [Float] = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737].map { $0 * $0 }
    private static let hA2: [Float] = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278].map { $0 * $0 }
    private var h1 = [Float](repeating: 0, count: 16)   // por seção: x1, x2, y1, y2
    private var h2 = [Float](repeating: 0, count: 16)
    private var h1Last: Float = 0
    private var oscC: Float = 1, oscS: Float = 0

    // MARK: Gate
    private var env: Float = 0
    private var gateGain: Float = 1

    public init(sampleRate: Double = 48_000) {
        configure(sampleRate: sampleRate)
    }

    deinit { if let s = fftSetup { vDSP_destroy_fftsetup(s) } }

    /// Chamar fora da thread de áudio (ex.: allocateRenderResources).
    public func configure(sampleRate: Double) {
        self.sampleRate = Float(sampleRate)
        if fftSetup == nil { fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) }
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_DENORM))
        resetState()
    }

    private func resetState() {
        for i in ring.indices { ring[i] = 0 }
        ringPos = 0; pending = 0
        for i in notches.indices { notches[i] = Notch() }
        for i in h1.indices { h1[i] = 0; h2[i] = 0 }
        h1Last = 0; oscC = 1; oscS = 0
        candHops = 0; candHead = 0
        clock = 0; sinceDetect = 0
        recent = [Int](repeating: Int.min / 2, count: 3)
        lastAutoGain = Int.min / 2
        env = 0; gateGain = 1
        activeNotches = 0; autoGainDb = 0; detections = 0
        resetRequested = false
    }

    // MARK: - Processamento

    /// Processa `count` amostras no lugar.
    public func process(_ x: UnsafeMutablePointer<Float>, count: Int) {
        if resetRequested { resetState() }
        let s = settings
        guard s.enabled else { return }

        let attack: Float = 0.01, release: Float = 0.0003
        let gateThr: Float = 0.003981          // -48 dBFS
        let gateFloor: Float = 0.125893        // -18 dB
        let autoLin = powf(10, autoGainDb / 20)
        let dw = 2 * Float.pi * s.shiftHz / sampleRate
        let rc = cosf(dw), rs = sinf(dw)

        for n in 0..<count {
            var v = x[n]

            if s.gateEnabled {
                let a = abs(v)
                env += (a > env ? attack : release) * (a - env)
                let target: Float = env > gateThr ? 1 : gateFloor
                gateGain += (target > gateGain ? 0.02 : 0.0005) * (target - gateGain)
                v *= gateGain
            }
            v *= autoLin

            if s.notchEnabled {
                for i in 0..<Self.maxNotches where notches[i].active {
                    // Transposed Direct Form II
                    let y = notches[i].b0 * v + notches[i].z1
                    notches[i].z1 = notches[i].b1 * v - notches[i].a1 * y + notches[i].z2
                    notches[i].z2 = notches[i].b2 * v - notches[i].a2 * y
                    v = y
                }
            }

            if s.shiftEnabled {
                // dois caminhos allpass defasados 90° (Hilbert IIR, Niemitalo)
                var p1 = v
                for k in 0..<4 {
                    let b = k * 4, a2 = Self.hA1[k]
                    let y = a2 * (p1 + h1[b + 3]) - h1[b + 1]
                    h1[b + 1] = h1[b]; h1[b] = p1
                    h1[b + 3] = h1[b + 2]; h1[b + 2] = y
                    p1 = y
                }
                var p2 = v
                for k in 0..<4 {
                    let b = k * 4, a2 = Self.hA2[k]
                    let y = a2 * (p2 + h2[b + 3]) - h2[b + 1]
                    h2[b + 1] = h2[b]; h2[b] = p2
                    h2[b + 3] = h2[b + 2]; h2[b + 2] = y
                    p2 = y
                }
                let real = h1Last
                h1Last = p1
                v = real * oscC - p2 * oscS
                let c = oscC * rc - oscS * rs
                oscS = oscC * rs + oscS * rc
                oscC = c
            }

            // limitador suave
            v = tanhf(v * 1.2) / 1.2
            x[n] = v

            ring[ringPos] = v
            ringPos = (ringPos + 1) & (Self.fftSize - 1)
            pending += 1
            if pending >= Self.hop {
                pending -= Self.hop
                clock += Self.hop
                sinceDetect += Self.hop
                if s.notchEnabled { analyze(autoGain: s.autoGainEnabled) }
            }
        }

        // renormaliza o oscilador (evita deriva numérica)
        let mag = sqrtf(oscC * oscC + oscS * oscS)
        if mag > 0 { oscC /= mag; oscS /= mag }

        // recuperação lenta do ganho automático: +1 dB a cada 5 s sem apito
        let sr = Int(sampleRate)
        if s.autoGainEnabled, sinceDetect > 5 * sr, autoGainDb < 0 {
            autoGainDb = min(autoGainDb + 1, 0)
            sinceDetect = 4 * sr
        }
    }

    // MARK: - Detector

    private func analyze(autoGain: Bool) {
        guard let setup = fftSetup else { return }
        let n = Self.fftSize, half = n / 2

        // copia o anel em ordem cronológica com janela
        for i in 0..<n { frame[i] = ring[(ringPos + i) & (n - 1)] * window[i] }

        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }
        // |zrip| = 2|X|; amplitude de senoide com Hann: |X| = A*N/4 -> A = |zrip|/(N/2)
        let offset = 20 * log10f(Float(n) / 2)
        prefix[0] = 0
        for k in 0..<half {
            let m2 = k == 0 ? 0 : re[k] * re[k] + im[k] * im[k]
            db[k] = 10 * log10f(m2 + 1e-18) - offset
            prefix[k + 1] = prefix[k] + db[k]
        }

        // começa no bin 12 no mínimo (a média dos vizinhos usa k-12)
        let lo = max(12, Int(150 * Float(n) / sampleRate))
        let hi = Int(10_000 * Float(n) / sampleRate)
        let scanEnd = min(hi * 2, half - 14)
        for k in 0..<half { peakLevel[k] = -200 }
        if scanEnd > lo {
            for k in lo..<scanEnd {
                let v = db[k]
                if v < -60 || v < db[k - 1] || v < db[k + 1] { continue }
                let sum = (prefix[k - 3] - prefix[k - 12]) + (prefix[k + 13] - prefix[k + 4])
                peakLevel[k] = v
                peakPnpr[k] = v - sum / 18
            }
        }

        // candidatos deste bloco (top 4 por nível)
        for j in 0..<4 { fb[j] = -100; fv[j] = -200 }
        if lo < hi {
            for k in lo..<min(hi, scanEnd) {
                let v = peakLevel[k]
                if v < -45 || peakPnpr[k] < 12 { continue }
                if hasPeak(2 * k, ref: v) { continue }   // harmônico -> voz
                // insere ordenado
                var j = 3
                if v <= fv[j] { continue }
                while j > 0 && v > fv[j - 1] { fv[j] = fv[j - 1]; fb[j] = fb[j - 1]; j -= 1 }
                fv[j] = v; fb[j] = k
            }
        }

        // grava no histórico circular
        let slot: Int
        if candHops < Self.historyHops {
            slot = (candHead + candHops) % Self.historyHops
            candHops += 1
        } else {
            slot = candHead
            candHead = (candHead + 1) % Self.historyHops
        }
        for j in 0..<4 { candBin[slot * 4 + j] = fb[j]; candDb[slot * 4 + j] = fv[j] }
        guard candHops == Self.historyHops else { return }

        for j in 0..<4 where fb[j] >= 0 {
            let k = fb[j]
            var first: Float = 0, last: Float = 0, minV: Float = 100
            var ok = true
            for h in 0..<Self.historyHops {
                let s = (candHead + h) % Self.historyHops
                var found: Float? = nil
                for c in 0..<4 {
                    let b = candBin[s * 4 + c]
                    if b >= 0 && abs(b - k) <= 1 { found = candDb[s * 4 + c]; break }
                }
                guard let f = found else { ok = false; break }
                if h == 0 { first = f }
                last = f
                minV = min(minV, f)
            }
            guard ok else { continue }
            if last - first >= 2 || minV > -20 {
                let a = db[k - 1], b = db[k], c = db[k + 1]
                let den = a - 2 * b + c
                let p: Float = abs(den) > 1e-12 ? 0.5 * (a - c) / den : 0
                addNotch(freq: (Float(k) + p) * sampleRate / Float(n), autoGain: autoGain)
                // remove este bin do histórico para não disparar de novo em seguida
                for i in 0..<(Self.historyHops * 4) where candBin[i] >= 0 && abs(candBin[i] - k) <= 1 {
                    candBin[i] = -100
                }
            }
        }
    }

    private func hasPeak(_ bin: Int, ref: Float) -> Bool {
        for d in -2...2 {
            let k = bin + d
            if k < 0 || k >= peakLevel.count { continue }
            if peakLevel[k] > ref - 25 && peakLevel[k] > -199 && peakPnpr[k] > 6 { return true }
        }
        return false
    }

    private func lowerAutoGain() {
        autoGainDb = max(autoGainDb - 3, -18)
    }

    private func addNotch(freq f: Float, autoGain: Bool) {
        detections += 1
        // apitos repetidos (3 em 3 s) = retorno forte em banda larga: baixa o ganho geral
        recent[0] = recent[1]; recent[1] = recent[2]; recent[2] = clock
        let sr = Int(sampleRate)
        if autoGain && clock - recent[0] < 3 * sr && clock - lastAutoGain > sr / 2 {
            lowerAutoGain()
            lastAutoGain = clock
        }
        sinceDetect = 0

        for i in 0..<Self.maxNotches where notches[i].active {
            if abs(log2f(f / notches[i].freq)) < 1.0 / 24 {
                if notches[i].gainDb <= -30 && autoGain { lowerAutoGain() }
                notches[i].gainDb = max(notches[i].gainDb - 6, -30)
                setPeaking(&notches[i])
                return
            }
        }
        // novo notch: usa um livre ou substitui o mais antigo
        var idx = notches.firstIndex(where: { !$0.active }) ?? -1
        if idx < 0 {
            idx = 0
            for i in 1..<Self.maxNotches where notches[i].order < notches[idx].order { idx = i }
            if autoGain { lowerAutoGain() }
        }
        notchOrder += 1
        notches[idx] = Notch(active: true, freq: f, gainDb: -12, order: notchOrder)
        setPeaking(&notches[idx])
        activeNotches = notches.reduce(0) { $0 + ($1.active ? 1 : 0) }
    }

    /// Biquad "peaking" (RBJ) com ganho negativo, Q = 12 (~1/8 de oitava).
    private func setPeaking(_ nt: inout Notch) {
        let A = powf(10, nt.gainDb / 40)
        let w = 2 * Float.pi * nt.freq / sampleRate
        let al = sinf(w) / (2 * 12)
        let cw = cosf(w)
        let a0 = 1 + al / A
        nt.b0 = (1 + al * A) / a0
        nt.b1 = (-2 * cw) / a0
        nt.b2 = (1 - al * A) / a0
        nt.a1 = (-2 * cw) / a0
        nt.a2 = (1 - al / A) / a0
    }
}
