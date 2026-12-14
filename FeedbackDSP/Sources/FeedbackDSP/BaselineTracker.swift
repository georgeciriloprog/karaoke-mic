import Foundation

/// "Régua base" do corte automático do microfone.
///
/// Acompanha o nível do som ambiente que chega no mic (música da caixa, conversa, ruído).
/// O corte fica `marginDb` acima dessa régua: só a voz forte, cantada perto do mic, passa.
/// - Abaixo do corte (ambiente): a régua segue o nível, descendo rápido e subindo até 6 dB/s.
/// - Acima do corte (voz): a régua quase não se mexe (0,5 dB/s), para a voz não virar "ambiente".
/// - No primeiro segundo calibra direto; mais de 4 s acima sem pausa = ambiente mais alto, acompanha.
public struct BaselineTracker {
    public var marginDb: Float = 12
    public var minThresholdDb: Float = -55
    public var maxThresholdDb: Float = -10
    public private(set) var baselineDb: Float = -60
    private var elapsed: Float = 0
    private var aboveTime: Float = 0

    public init(marginDb: Float = 12) { self.marginDb = marginDb }

    public var thresholdDb: Float {
        min(max(baselineDb + marginDb, minThresholdDb), maxThresholdDb)
    }

    /// `levelDb`: nível RMS do mic em dBFS; `dt`: segundos desde a última medida.
    public mutating func update(levelDb: Float, dt: Float) {
        let lvl = max(levelDb, -90)
        let t = max(dt, 0)
        elapsed += t
        if elapsed < 1 {
            // primeiro segundo ao ligar o mic: calibra direto no ambiente
            baselineDb += (lvl - baselineDb) * min(1, t * 8)
            aboveTime = 0
        } else if lvl < thresholdDb {
            aboveTime = 0
            if lvl < baselineDb {
                baselineDb += (lvl - baselineDb) * min(1, t * 2)
            } else {
                baselineDb = min(lvl, baselineDb + 6 * t)
            }
        } else {
            // acima do corte por mais de 4 s sem pausa nenhuma = o ambiente ficou mais alto
            aboveTime += t
            baselineDb += (aboveTime > 4 ? 6 : 0.5) * t
        }
        baselineDb = min(max(baselineDb, -90), maxThresholdDb - marginDb)
    }

    public mutating func reset() { baselineDb = -60; elapsed = 0; aboveTime = 0 }
}
