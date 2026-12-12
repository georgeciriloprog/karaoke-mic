import XCTest
import Accelerate
@testable import FeedbackDSP

/// Simula o iPhone ao lado da caixa Bluetooth: a saída volta para o microfone depois de
/// ~200 ms (atraso do Bluetooth) passando por um caminho acústico com ressonâncias.
/// Mesmo cenário do protótipo em tools/feedback-sim/simulate.py (DUR=16, IRLEN=0.06).
final class FeedbackSuppressorTests: XCTestCase {

    static let fs = 48_000
    static let dur = 16.0
    static var n: Int { Int(dur * Double(fs)) }
    static let btDelay = Int(0.20 * Double(fs))
    static let block = 256

    // MARK: Geradores determinísticos

    struct RNG {
        var s: UInt64
        mutating func uniform() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(1 << 53)
        }
        mutating func normal() -> Double {
            let u1 = max(uniform(), 1e-12), u2 = uniform()
            return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
        }
    }

    static func voice() -> [Float] {
        var rng = RNG(s: 7)
        let keys: [(Double, Double)] = [(0, 220), (4, 262), (8, 330), (12, 294), (16, 247)]
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0, envState = 0.0
        for i in 0..<n {
            let t = Double(i) / Double(fs)
            var f0 = keys.last!.1
            for k in 0..<(keys.count - 1) where t >= keys[k].0 && t < keys[k + 1].0 {
                let a = (t - keys[k].0) / (keys[k + 1].0 - keys[k].0)
                f0 = keys[k].1 + a * (keys[k + 1].1 - keys[k].1)
            }
            f0 *= 1 + 0.012 * sin(2 * .pi * 5.5 * t)
            phase += 2 * .pi * f0 / Double(fs)
            var v = 0.0
            for h in 1...11 { v += (0.5 / Double(h)) * sin(Double(h) * phase) }
            let gate = t.truncatingRemainder(dividingBy: 4) < 3 ? 1.0 : 0.0
            envState = 0.002 * gate + 0.998 * envState
            out[i] = Float(v * envState * 0.12 + rng.normal() * 0.0005)
        }
        return out
    }

    static func biquadPeaking(_ x: inout [Double], f0: Double, gainDb: Double, q: Double) {
        let A = pow(10, gainDb / 40), w = 2 * .pi * f0 / Double(fs), al = sin(w) / (2 * q)
        let a0 = 1 + al / A
        let b0 = (1 + al * A) / a0, b1 = -2 * cos(w) / a0, b2 = (1 - al * A) / a0
        let a1 = -2 * cos(w) / a0, a2 = (1 - al / A) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let y = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x[i]; y2 = y1; y1 = y; x[i] = y
        }
    }

    /// Caminho caixa -> microfone, normalizado para que o pico do loop seja `loopGainDb`.
    static func path(loopGainDb: Double) -> [Float] {
        var rng = RNG(s: 99)
        let L = Int(0.06 * Double(fs))
        var h = (0..<L).map { rng.normal() * exp(-Double($0) / (0.025 * Double(fs))) }
        for i in 0..<40 { h[i] += 6 * (0.5 - 0.5 * cos(2 * .pi * Double(i) / 79)) }
        for (f, g) in [(820.0, 9.0), (1650, 7), (2900, 8), (430, 5)] { biquadPeaking(&h, f0: f, gainDb: g, q: 8) }
        var peak = 0.0
        var f = 60.0
        while f < 12_000 {
            var r = 0.0, im = 0.0
            let w = 2 * .pi * f / Double(fs)
            for (i, v) in h.enumerated() { r += v * cos(w * Double(i)); im -= v * sin(w * Double(i)) }
            peak = max(peak, sqrt(r * r + im * im))
            f *= 1.002
        }
        let scale = pow(10, loopGainDb / 20) / peak
        return h.map { Float($0 * scale) }
    }

    /// Roda o loop fechado. `sup == nil` = sem supressão (só limitador).
    static func run(_ sup: FeedbackSuppressor?, path h: [Float], voice: [Float]) -> [Float] {
        let hRev = Array(h.reversed())
        let L = hRev.count
        var out = [Float](repeating: 0, count: n)
        var blockBuf = [Float](repeating: 0, count: block)
        var s = 0
        while s < n {
            let e = min(s + block, n)
            for i in s..<e {
                var fb: Float = 0
                let end = i - btDelay           // última amostra de saída que já chegou ao mic
                if end >= 0 {
                    let start = max(0, end - L + 1)
                    let cnt = end - start + 1
                    out.withUnsafeBufferPointer { op in
                        hRev.withUnsafeBufferPointer { hp in
                            vDSP_dotpr(op.baseAddress! + start, 1, hp.baseAddress! + (L - cnt), 1,
                                       &fb, vDSP_Length(cnt))
                        }
                    }
                }
                blockBuf[i - s] = voice[i] + fb
            }
            let cnt = e - s
            if let sup {
                blockBuf.withUnsafeMutableBufferPointer { sup.process($0.baseAddress!, count: cnt) }
            } else {
                for i in 0..<cnt { blockBuf[i] = tanhf(blockBuf[i] * 1.2) / 1.2 }
            }
            for i in 0..<cnt { out[s + i] = blockBuf[i] }
            s = e
        }
        return out
    }

    static func rmsDb(_ x: [Float], where pred: (Int) -> Bool) -> Double {
        var sum = 0.0, c = 0
        for i in x.indices where pred(i) { sum += Double(x[i] * x[i]); c += 1 }
        return 10 * log10(sum / Double(max(c, 1)) + 1e-18)
    }

    /// Nível nos silêncios entre frases (depois de 8 s): ali só existe microfonia.
    static func gapDb(_ x: [Float]) -> Double {
        rmsDb(x) { i in
            let t = Double(i) / Double(fs)
            return t > 8 && t.truncatingRemainder(dividingBy: 4) > 3.3
        }
    }

    static func totalDb(_ x: [Float]) -> Double { rmsDb(x) { Double($0) / Double(fs) > 8 } }

    // MARK: Testes

    let voice = FeedbackSuppressorTests.voice()

    func testNoFeedbackLeavesVoiceAlone() {
        let sup = FeedbackSuppressor(sampleRate: Double(Self.fs))
        let out = Self.run(sup, path: [0], voice: voice)
        let diff = Self.totalDb(out) - Self.totalDb(voice)
        print("sem caixa: diferença \(diff) dB, notches \(sup.activeNotches), auto \(sup.autoGainDb)")
        XCTAssertLessThan(abs(diff), 1.5, "a voz não pode mudar de volume sem microfonia")
        XCTAssertLessThanOrEqual(sup.activeNotches, 2, "falsos positivos demais")
        XCTAssertEqual(sup.autoGainDb, 0)
    }

    func testSuppressesFeedback() {
        for gain in [4.0, 8.0, 12.0] {
            let h = Self.path(loopGainDb: gain)
            let base = Self.gapDb(Self.run(nil, path: h, voice: voice))
            let sup = FeedbackSuppressor(sampleRate: Double(Self.fs))
            let out = Self.run(sup, path: h, voice: voice)
            let gap = Self.gapDb(out), tot = Self.totalDb(out)
            print(String(format: "loop %+.0f dB: sem supressão %.1f dB | com %.1f dB (voz+saída %.1f) | notches %d auto %.0f dB",
                         gain, base, gap, tot, sup.activeNotches, sup.autoGainDb))
            XCTAssertGreaterThan(base, -12, "o cenário deveria apitar sem supressão")
            XCTAssertLessThan(gap, -28, "microfonia não foi controlada com loop \(gain) dB")
            // Com o mic colado (+12 dB) o loop só fica estável se o volume geral cair:
            // aceitamos até ~15 dB de redução nesse caso extremo; nos outros, até ~9 dB.
            XCTAssertGreaterThan(tot, gain >= 12 ? -42 : -36, "a voz foi cortada demais")
        }
    }

    func testDisabledIsPassthrough() {
        let sup = FeedbackSuppressor()
        sup.settings.enabled = false
        var x: [Float] = (0..<4096).map { sinf(Float($0) * 0.05) * 0.5 }
        let ref = x
        x.withUnsafeMutableBufferPointer { sup.process($0.baseAddress!, count: $0.count) }
        XCTAssertEqual(x, ref)
    }

    func testRealtimeSpeed() {
        let sup = FeedbackSuppressor()
        var x = [Float](repeating: 0, count: 256)
        let start = Date()
        for b in 0..<(48_000 * 10 / 256) {
            for i in 0..<256 { x[i] = 0.1 * sinf(Float(b * 256 + i) * 0.057) }
            x.withUnsafeMutableBufferPointer { sup.process($0.baseAddress!, count: 256) }
        }
        let secs = Date().timeIntervalSince(start)
        print("10 s de áudio processados em \(secs) s")
        XCTAssertLessThan(secs, 2.0, "processamento lento demais para tempo real")
    }
}
