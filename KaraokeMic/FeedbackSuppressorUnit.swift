import AVFoundation
import AudioToolbox

/// Audio Unit (no próprio app) que roda o `FeedbackSuppressor` dentro do AVAudioEngine.
/// Processa o canal 0 e copia para os demais (a voz é mono).
final class FeedbackSuppressorUnit: AUAudioUnit {

    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: fourCC("kfbs"),
        componentManufacturer: fourCC("KMic"),
        componentFlags: 0,
        componentFlagsMask: 0)

    private static var registered = false

    /// Registra a classe (uma vez) e cria o nó para o AVAudioEngine.
    static func makeNode() -> AVAudioUnitEffect {
        if !registered {
            AUAudioUnit.registerSubclass(FeedbackSuppressorUnit.self,
                                         as: componentDescription,
                                         name: "KaraokeMic: Anti-microfonia",
                                         version: 1)
            registered = true
        }
        return AVAudioUnitEffect(audioComponentDescription: componentDescription)
    }

    let dsp = FeedbackSuppressor()

    private var inBus: AUAudioUnitBus!
    private var outBus: AUAudioUnitBus!
    private var inArray: AUAudioUnitBusArray!
    private var outArray: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        inBus = try AUAudioUnitBus(format: fmt)
        outBus = try AUAudioUnitBus(format: fmt)
        inArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        outArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])
        maximumFramesToRender = 4096
    }

    override var inputBusses: AUAudioUnitBusArray { inArray }
    override var outputBusses: AUAudioUnitBusArray { outArray }
    override var canProcessInPlace: Bool { true }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        dsp.configure(sampleRate: outBus.format.sampleRate)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let dsp = self.dsp
        return { _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pull = pullInputBlock else { return kAudioUnitErr_NoConnection }
            var flags = AudioUnitRenderActionFlags()
            let err = pull(&flags, timestamp, frameCount, 0, outputData)
            if err != noErr { return err }
            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count > 0, let ch0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            dsp.process(ch0, count: Int(frameCount))
            if abl.count > 1 {
                for i in 1..<abl.count {
                    if let d = abl[i].mData, d != UnsafeMutableRawPointer(ch0) {
                        memcpy(d, ch0, Int(frameCount) * MemoryLayout<Float>.size)
                    }
                }
            }
            return noErr
        }
    }
}

private func fourCC(_ s: String) -> FourCharCode {
    s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
}
