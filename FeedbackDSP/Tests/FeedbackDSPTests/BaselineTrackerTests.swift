import XCTest
@testable import FeedbackDSP

final class BaselineTrackerTests: XCTestCase {
    private let dt: Float = 0.064

    private func feed(_ t: inout BaselineTracker, _ level: Float, seconds: Float, jitter: Float = 3) {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<Int(seconds / dt) {
            t.update(levelDb: level + Float.random(in: -jitter...jitter, using: &rng), dt: dt)
        }
    }

    /// Música da caixa chegando no mic a -35 dB: o corte deve ficar acima da música e abaixo da voz.
    func testMusicBelowCutVoiceAbove() {
        var t = BaselineTracker(marginDb: 12)
        feed(&t, -35, seconds: 10)
        XCTAssertGreaterThan(t.thresholdDb, -35 + 3 + 3, "música passaria pelo corte")
        XCTAssertLessThan(t.thresholdDb, -15, "voz perto do mic (-15 dB) seria cortada")
    }

    /// Cantando por 8 s, a régua não pode subir a ponto de cortar a voz.
    func testSingingDoesNotRaiseBaseline() {
        var t = BaselineTracker(marginDb: 12)
        feed(&t, -35, seconds: 10)
        let before = t.thresholdDb
        // frases de 1,5 s com respiros de 0,4 s (onde só a música chega no mic)
        for _ in 0..<5 {
            feed(&t, -14, seconds: 1.5, jitter: 4)
            feed(&t, -35, seconds: 0.4)
        }
        XCTAssertLessThan(t.thresholdDb - before, 5)
        XCTAssertLessThan(t.thresholdDb, -18)
    }

    /// Caixa mais alta: a régua acompanha em poucos segundos.
    func testFollowsLouderMusic() {
        var t = BaselineTracker(marginDb: 12)
        feed(&t, -40, seconds: 8)
        feed(&t, -30, seconds: 5)
        XCTAssertGreaterThan(t.thresholdDb, -30 + 6)
    }

    /// Ambiente silencioso: a régua desce e o corte vai para o mínimo.
    func testQuietRoomFallsToMinimum() {
        var t = BaselineTracker(marginDb: 12)
        feed(&t, -30, seconds: 8)
        feed(&t, -75, seconds: 5, jitter: 1)
        XCTAssertEqual(t.thresholdDb, t.minThresholdDb, accuracy: 0.5)
    }
}
