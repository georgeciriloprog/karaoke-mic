import AVFoundation
import Combine

/// Contador usado só pela thread de áudio (um único tap), por isso não precisa de trava.
private final class TapCounter: @unchecked Sendable {
    private var value = 0
    func next() -> Int { value &+= 1; return value }
    /// Leitura aproximada (só para exibir na tela).
    var current: Int { value }
}

/// Motor de áudio: microfone do iPhone -> efeitos (EQ, eco, reverb) -> caixa Bluetooth (A2DP).
/// Também pode tocar uma música (arquivo) na mesma saída, mixada com a voz.
///
/// Observação: a classe NÃO é @MainActor de propósito, porque o tap de áudio roda na
/// thread de áudio. Tudo que altera @Published é despachado para a main queue.
final class KaraokeAudio: ObservableObject {

    // MARK: - Estado publicado (UI)
    @Published private(set) var isRunning = false
    @Published private(set) var level: Float = 0          // 0...1 nível da voz
    /// 0...1 nível do que sai para a caixa (voz já processada + música)
    @Published private(set) var outLevel: Float = 0
    @Published private(set) var debugInfo = ""
    /// Últimos eventos do áudio, mostrados no painel "Diagnóstico".
    @Published private(set) var events: [String] = []
    /// Quantos blocos de áudio o microfone já entregou (se fica em 0, o mic não está chegando).
    @Published private(set) var micCallbacks = 0
    private var micCounter: TapCounter?
    private var lastInputFormat: (Double, UInt32) = (0, 0)

    func log(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) \(msg)"
        if Thread.isMainThread { append(line) } else { DispatchQueue.main.async { self.append(line) } }
    }
    private func append(_ line: String) {
        events.append(line)
        if events.count > 25 { events.removeFirst(events.count - 25) }
    }
    @Published private(set) var outputName = "—"
    @Published private(set) var outputIsBluetooth = false
    @Published private(set) var inputName = "—"
    @Published private(set) var latencyMs: Int = 0
    @Published var errorMessage: String?

    @Published private(set) var songName: String?
    @Published private(set) var isPlayingSong = false

    // MARK: - Anti-microfonia
    enum MicChoice: String, CaseIterable, Identifiable {
        case front = "Frente (direcional)"
        case bottom = "Inferior"
        case back = "Traseira (direcional)"
        var id: String { rawValue }
        var orientation: AVAudioSession.Orientation {
            switch self { case .front: return .front; case .bottom: return .bottom; case .back: return .back }
        }
    }
    @Published var micChoice: MicChoice = .bottom { didSet { if oldValue != micChoice { restartIfRunning() } } }
    @Published private(set) var micDescription = "—"
    @Published var antiFeedback = true { didSet { if oldValue != antiFeedback { restartIfRunning() } } }
    @Published private(set) var feedbackCuts = 0
    @Published private(set) var feedbackAutoGainDb: Float = 0

    // MARK: - Controles
    /// Ganho da voz em dB (-20 ... +18)
    @Published var voiceGainDb: Float = 0 { didSet { eq?.globalGain = voiceGainDb } }
    /// Reverb 0 ... 70 (% wet)
    @Published var reverbMix: Float = 12 { didSet { reverb?.wetDryMix = reverbMix } }
    /// Eco 0 ... 60 (% wet)
    @Published var echoMix: Float = 0 { didSet { delay?.wetDryMix = echoMix } }
    /// Tempo do eco em segundos
    @Published var echoTime: Double = 0.22 { didSet { delay?.delayTime = echoTime } }
    @Published var musicVolume: Float = 0.7 { didSet { player?.volume = musicVolume } }
    /// Corte de sensibilidade em dBFS: som do mic abaixo disso (música da caixa, ruído) é cortado.
    /// -60 = capta tudo; -20 = só voz bem perto e forte.
    @Published var sensitivityDb: Float = -30 { didSet { if !autoCut { cutThresholdDb = sensitivityDb; applySensitivity() } } }
    /// Corte automático: a "régua base" é o som ambiente (música da caixa); o mic só abre acima dela.
    @Published var autoCut = true { didSet { cutThresholdDb = autoCut ? tracker.thresholdDb : sensitivityDb; applySensitivity() } }
    /// Quantos dB a voz precisa ficar acima do ambiente para passar.
    @Published var cutMarginDb: Float = 12 { didSet { tracker.marginDb = cutMarginDb } }
    /// Corte em uso agora (dBFS) — é a linha branca do medidor.
    @Published private(set) var cutThresholdDb: Float = -30
    private var tracker = BaselineTracker(marginDb: 12)
    private var lastLevelTime = Date()
    /// Modo de microfone do iOS (Padrão / Isolamento de Voz / Amplo).
    @Published private(set) var appleMicMode = "—"
    @Published var micMuted = false { didSet { applyMicVolume() } }
    /// true quando a saída é o próprio iPhone: a voz é silenciada para evitar microfonia.
    @Published private(set) var autoMutedOnPhoneSpeaker = false
    /// Liga o processamento de voz da Apple (cancelamento de eco), ajuda contra microfonia.
    @Published var feedbackReduction = false { didSet { if oldValue != feedbackReduction { restartIfRunning() } } }

    // MARK: - Nós de áudio
    private var engine: AVAudioEngine?
    private var micMixer: AVAudioMixerNode?
    private var eq: AVAudioUnitEQ?
    private var expander: AVAudioUnitEffect?
    private var delay: AVAudioUnitDelay?
    private var reverb: AVAudioUnitReverb?
    private var player: AVAudioPlayerNode?
    private var suppressorNode: AVAudioUnitEffect?
    private var suppressor: FeedbackSuppressor?
    private var statsTimer: Timer?
    private var songFile: AVAudioFile?

    private var observers: [NSObjectProtocol] = []
    private var engineConfigObserver: NSObjectProtocol?
    private var wantsRunning = false
    private var pendingRestart: DispatchWorkItem?
    /// Incrementa a cada play/stop para ignorar callbacks de reproduções antigas.
    private var songGeneration = 0

    init() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                        object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshRouteInfo()
            self.log("rota: \(self.debugInfo)")
            // Se a troca de rota parou o motor, volta sozinho.
            if self.wantsRunning && self.engine?.isRunning != true {
                self.scheduleRestartAfterConfigChange()
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: session, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                        object: session, queue: .main) { [weak self] _ in
            self?.restartIfRunning()
        })
        refreshRouteInfo()
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        if let o = engineConfigObserver { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: - Liga / desliga

    func toggle() { isRunning ? stop() : start() }

    func start() {
        errorMessage = nil
        let session = AVAudioSession.sharedInstance()
        log("LIGAR: permissão do mic = \(session.recordPermission.rawValue == AVAudioSession.RecordPermission.granted.rawValue ? "ok" : String(describing: session.recordPermission))")
        switch session.recordPermission {
        case .granted:
            startEngine()
        case .undetermined:
            session.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    self?.log("permissão respondida: \(granted)")
                    if granted { self?.startEngine() }
                    else { self?.errorMessage = "Permissão de microfone negada. Ative em Ajustes > Karaoke Mic > Microfone." }
                }
            }
        case .denied:
            errorMessage = "Permissão de microfone negada. Ative em Ajustes > Karaoke Mic > Microfone."
        @unknown default:
            startEngine()
        }
    }

    func stop() {
        wantsRunning = false
        teardownEngine()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isRunning = false
        isPlayingSong = false
        level = 0
        refreshRouteInfo()
    }

    private func startEngine() {
        wantsRunning = true
        tracker.reset()
        lastLevelTime = Date()
        do {
            try configureSession()
            log("sessão ok: \(Int(AVAudioSession.sharedInstance().sampleRate)) Hz, entrada disponível: \(AVAudioSession.sharedInstance().isInputAvailable)")
            try buildAndStartEngine()
            isRunning = true
            refreshAppleMicMode()
            log("motor LIGADO (rodando: \(engine?.isRunning == true))")
        } catch {
            teardownEngine()
            isRunning = false
            errorMessage = "Não foi possível iniciar o áudio: \(error.localizedDescription)"
            log("ERRO ao ligar: \(error.localizedDescription)")
        }
        refreshRouteInfo()
    }

    private func restartIfRunning() {
        guard wantsRunning else { return }
        teardownEngine()
        startEngine()
    }

    // MARK: - Sessão de áudio

    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        // .allowBluetoothA2DP: saída em alta qualidade (A2DP) para a caixa.
        // NÃO usamos .allowBluetooth (HFP), senão o iOS passa a usar o "modo telefone".
        // .mixWithOthers: permite tocar a música em outro app (YouTube, Spotify) junto com a voz.
        // .defaultToSpeaker: sem Bluetooth, sai pelo alto-falante (não pelo auricular).
        try s.setCategory(.playAndRecord,
                          mode: .default,
                          options: [.allowBluetoothA2DP, .mixWithOthers, .defaultToSpeaker])
        try? s.setPreferredSampleRate(48_000)
        try? s.setPreferredIOBufferDuration(0.005)   // buffer pequeno = menos atraso
        try s.setActive(true)

        // Garante que a entrada é o microfone do próprio iPhone e escolhe qual dos mics usar.
        // Frente/traseira com padrão CARDIOIDE captam pouco o som que vem do lado oposto:
        // cante virado para a tela com a traseira do iPhone apontada para a caixa.
        var desc = "Microfone do iPhone"
        if let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            // Só troca se precisar: cada troca gera uma mudança de rota no iOS.
            if s.currentRoute.inputs.first?.portType != .builtInMic {
                try? s.setPreferredInput(builtIn)
            }
            let sources = builtIn.dataSources ?? []
            if let ds = sources.first(where: { $0.orientation == micChoice.orientation })
                ?? sources.first(where: { $0.orientation == .bottom }) {
                var pattern = "omni"
                if let patterns = ds.supportedPolarPatterns, patterns.contains(.cardioid) {
                    try? ds.setPreferredPolarPattern(.cardioid)
                    pattern = "cardioide"
                }
                if builtIn.selectedDataSource?.dataSourceID != ds.dataSourceID {
                    try? builtIn.setPreferredDataSource(ds)
                }
                desc = "\(ds.dataSourceName) · \(pattern)"
            }
        }
        micDescription = desc
    }

    private func applySuppressorSettings() {
        guard let dsp = suppressor else { return }
        var st = dsp.settings
        st.enabled = antiFeedback
        dsp.settings = st
    }

    func resetFeedback() {
        suppressor?.requestReset()
        feedbackCuts = 0
        feedbackAutoGainDb = 0
    }

    // MARK: - Grafo de áudio

    private func buildAndStartEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode

        if feedbackReduction {
            try input.setVoiceProcessingEnabled(true)
            if #available(iOS 17.0, *) {
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
            }
            input.isVoiceProcessingAGCEnabled = false
        }

        var inFormat = input.outputFormat(forBus: 0)
        lastInputFormat = (inFormat.sampleRate, inFormat.channelCount)
        log("formato do mic: \(Int(inFormat.sampleRate)) Hz, \(inFormat.channelCount) canal(is)")
        guard inFormat.channelCount > 0, inFormat.sampleRate > 0 else {
            throw NSError(domain: "KaraokeMic", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Microfone indisponível."])
        }
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: inFormat.sampleRate, channels: 2) else {
            throw NSError(domain: "KaraokeMic", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Formato de áudio inválido."])
        }
        // Com o cancelamento de eco ligado o iOS pode entregar 3-5 canais; usamos só a voz (mono).
        if inFormat.channelCount > 2,
           let mono = AVAudioFormat(standardFormatWithSampleRate: inFormat.sampleRate, channels: 1) {
            inFormat = mono
        }

        let micMixer = AVAudioMixerNode()
        // Anti-microfonia desligado = o filtro fica FORA do caminho (teste de volume zero).
        let suppressorNode: AVAudioUnitEffect? = antiFeedback ? FeedbackSuppressorUnit.makeNode() : nil
        if let suppressorNode { engine.attach(suppressorNode) }
        let suppressor = (suppressorNode?.auAudioUnit as? FeedbackSuppressorUnit)?.dsp
        // Expansor (gate) da Apple: separa a voz (forte, perto do mic) da música que volta da caixa (fraca).
        let expander = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0))
        engine.attach(expander)
        let eq = AVAudioUnitEQ(numberOfBands: 3)
        let delay = AVAudioUnitDelay()
        let reverb = AVAudioUnitReverb()
        let player = AVAudioPlayerNode()
        [micMixer, eq, delay, reverb, player].forEach { engine.attach($0) }

        // EQ de voz: corta graves (tira "embolado" e ruído de manuseio),
        // realça presença e dá um pouco de brilho.
        let low = eq.bands[0]
        low.filterType = .highPass; low.frequency = 110; low.bypass = false
        let presence = eq.bands[1]
        presence.filterType = .parametric; presence.frequency = 3_000
        presence.bandwidth = 1.0; presence.gain = 3; presence.bypass = false
        let air = eq.bands[2]
        air.filterType = .highShelf; air.frequency = 9_000; air.gain = 2; air.bypass = false
        eq.globalGain = voiceGainDb

        delay.delayTime = echoTime
        delay.feedback = 35
        delay.lowPassCutoff = 6_000
        delay.wetDryMix = echoMix

        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = reverbMix

        player.volume = musicVolume

        // mic -> mixer (mono->estéreo) -> EQ -> ANTI-MICROFONIA -> eco -> reverb -> saída
        engine.connect(input, to: micMixer, format: inFormat)
        engine.connect(micMixer, to: expander, format: stereo)
        engine.connect(expander, to: eq, format: stereo)
        if let suppressorNode {
            engine.connect(eq, to: suppressorNode, format: stereo)
            engine.connect(suppressorNode, to: delay, format: stereo)
        } else {
            engine.connect(eq, to: delay, format: stereo)
        }
        engine.connect(delay, to: reverb, format: stereo)
        engine.connect(reverb, to: engine.mainMixerNode, format: stereo)
        engine.connect(player, to: engine.mainMixerNode, format: songFile?.processingFormat ?? stereo)

        // Medidor de nível: lido direto do microfone (funciona mesmo com a voz silenciada).
        // Atualiza a tela ~15x por segundo para não pesar.
        let counter = TapCounter()
        micCounter = counter
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard counter.next() % 3 == 0 else { return }
            let lvl = KaraokeAudio.rmsLevel(buffer)
            DispatchQueue.main.async { self?.level = lvl; self?.updateAutoCut(levelDb: lvl * 60 - 60) }
        }

        // Medidor do que realmente sai para a caixa.
        let outCounter = TapCounter()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard outCounter.next() % 3 == 0 else { return }
            let lvl = KaraokeAudio.rmsLevel(buffer)
            DispatchQueue.main.async { self?.outLevel = lvl }
        }

        self.engine = engine
        self.micMixer = micMixer
        self.eq = eq
        self.expander = expander
        applySensitivity()
        self.delay = delay
        self.reverb = reverb
        self.player = player
        self.suppressorNode = suppressorNode
        self.suppressor = suppressor
        applyMicVolume()
        applySuppressorSettings()

        // Atualiza na tela quantos cortes o anti-microfonia fez.
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let dsp = self.suppressor else { return }
            if self.feedbackCuts != dsp.activeNotches { self.feedbackCuts = dsp.activeNotches }
            if self.feedbackAutoGainDb != dsp.autoGainDb { self.feedbackAutoGainDb = dsp.autoGainDb }
        }
        RunLoop.main.add(Timer(timeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self, let c = self.micCounter else { t.invalidate(); return }
            self.micCallbacks = c.current
            self.refreshAppleMicMode()
        }, forMode: .common)

        // Quando a rota muda (caixa conectou/desconectou), o iOS PARA o motor.
        // Agrupamos avisos seguidos e só reconstruímos se o motor realmente parou,
        // o que também evita loops de reinício.
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.log("aviso: configuração do áudio mudou")
            self?.scheduleRestartAfterConfigChange()
        }

        engine.prepare()
        try engine.start()
    }

    private var lastRestart = Date.distantPast
    private var recentRestarts: [Date] = []

    /// Depois de uma mudança de configuração (troca de microfone, caixa conectou etc.) o grafo
    /// pode ficar mudo mesmo com o motor "rodando". Por isso SEMPRE reconstrói, agrupando
    /// avisos seguidos e no máximo 1 vez por segundo (evita loop de reinício).
    private func scheduleRestartAfterConfigChange() {
        pendingRestart?.cancel()
        let wait = max(0.3, 1.0 - Date().timeIntervalSince(lastRestart))
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantsRunning else { return }
            if let engine = self.engine, engine.isRunning {
                let f = engine.inputNode.outputFormat(forBus: 0)
                if f.sampleRate == self.lastInputFormat.0 && f.channelCount == self.lastInputFormat.1 {
                    self.log("mudança de config, motor segue rodando: sem reinício")
                    self.refreshRouteInfo(); return
                }
                self.log("formato do mic mudou: reconstruindo")
            } else {
                self.log("motor parou após mudança: reiniciando")
            }
            let now = Date()
            self.recentRestarts = self.recentRestarts.filter { now.timeIntervalSince($0) < 10 } + [now]
            // Mais de 5 em 10 s = o próprio reinício está gerando avisos: só reinicia se parou.
            if self.recentRestarts.count > 5 && self.engine?.isRunning == true {
                self.refreshRouteInfo(); return
            }
            self.lastRestart = now
            self.restartIfRunning()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// Volume da voz: silenciada se o usuário pediu ou se a saída é o alto-falante do iPhone.
    private func applyMicVolume() {
        micMixer?.outputVolume = (micMuted || autoMutedOnPhoneSpeaker) ? 0 : 1
    }

    private func updateAutoCut(levelDb: Float) {
        let now = Date()
        let dt = Float(min(now.timeIntervalSince(lastLevelTime), 0.5))
        lastLevelTime = now
        tracker.update(levelDb: levelDb, dt: dt)
        guard autoCut else { return }
        let thr = tracker.thresholdDb
        if abs(thr - cutThresholdDb) >= 0.5 { cutThresholdDb = thr; applySensitivity() }
    }

    /// Abre o seletor de modo do microfone da Apple (Isolamento de Voz). Só aparece com o
    /// processamento de voz da Apple ligado, por isso liga ele antes.
    func openAppleMicModes() {
        if !feedbackReduction { feedbackReduction = true }
        if !isRunning { start() }
        log("abrindo modos de microfone da Apple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            AVCaptureDevice.showSystemUserInterface(.microphoneModes)
        }
    }

    func refreshAppleMicMode() {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .standard: appleMicMode = "Padrão"
        case .voiceIsolation: appleMicMode = "Isolamento de Voz"
        case .wideSpectrum: appleMicMode = "Amplo"
        @unknown default: appleMicMode = "—"
        }
    }

    private func applySensitivity() {
        guard let au = expander?.audioUnit else { return }
        func set<I: BinaryInteger>(_ id: I, _ v: Float) {
            AudioUnitSetParameter(au, AudioUnitParameterID(id), kAudioUnitScope_Global, 0, v, 0)
        }
        set(kDynamicsProcessorParam_Threshold, 20)          // sem compressão
        set(kDynamicsProcessorParam_HeadRoom, 40)
        set(kDynamicsProcessorParam_ExpansionThreshold, cutThresholdDb)
        set(kDynamicsProcessorParam_ExpansionRatio, 12)     // abaixo do corte: praticamente mudo
        set(kDynamicsProcessorParam_AttackTime, 0.002)      // abre rápido quando você canta
        set(kDynamicsProcessorParam_ReleaseTime, 0.25)      // fecha suave no fim da frase
    }

    private func teardownEngine() {
        pendingRestart?.cancel()
        pendingRestart = nil
        if let o = engineConfigObserver {
            NotificationCenter.default.removeObserver(o)
            engineConfigObserver = nil
        }
        micCounter = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.mainMixerNode.removeTap(onBus: 0)
        outLevel = 0
        songGeneration += 1
        player?.stop()
        engine?.stop()
        statsTimer?.invalidate()
        statsTimer = nil
        engine = nil; micMixer = nil; eq = nil; expander = nil; delay = nil; reverb = nil; player = nil
        suppressorNode = nil; suppressor = nil
        isPlayingSong = false
    }

    static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        let ch = data[0]
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        let rms = sqrtf(sum / Float(n))
        // converte para escala 0...1 a partir de -60 dB
        let db = 20 * log10f(max(rms, 1e-7))
        return max(0, min(1, (db + 60) / 60))
    }

    // MARK: - Música (opcional, tocada dentro do app)

    /// Carrega um arquivo de música escolhido no app Arquivos.
    func loadSong(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            // Copia para a pasta temporária para não depender do acesso ao arquivo original.
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
            let file = try AVAudioFile(forReading: dest)
            stopSong()
            songFile = file
            songName = url.deletingPathExtension().lastPathComponent
            if let engine, let player {
                engine.disconnectNodeOutput(player)
                engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            }
        } catch {
            errorMessage = "Não consegui abrir a música: \(error.localizedDescription)"
        }
    }

    func toggleSong() { isPlayingSong ? stopSong() : playSong() }

    func playSong() {
        guard let file = songFile else { return }
        if !isRunning { start() }
        guard let player, engine?.isRunning == true else { return }
        songGeneration += 1
        player.stop()
        let generation = songGeneration
        player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                // Ignora o aviso de "terminou" de uma reprodução anterior.
                guard let self, self.songGeneration == generation else { return }
                self.isPlayingSong = false
            }
        }
        player.play()
        isPlayingSong = true
    }

    func stopSong() {
        songGeneration += 1
        player?.stop()
        isPlayingSong = false
    }

    // MARK: - Rota / interrupções

    func refreshRouteInfo() {
        let s = AVAudioSession.sharedInstance()
        let route = s.currentRoute
        let out = route.outputs.first
        outputName = out?.portName ?? "—"
        let btTypes: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        outputIsBluetooth = out.map { btTypes.contains($0.portType) } ?? false
        let phonePorts: [AVAudioSession.Port] = [.builtInSpeaker, .builtInReceiver]
        autoMutedOnPhoneSpeaker = out.map { phonePorts.contains($0.portType) } ?? false
        applyMicVolume()
        inputName = route.inputs.first?.portName ?? "—"
        let total = s.inputLatency + s.outputLatency + 2 * s.ioBufferDuration
        latencyMs = Int((total * 1000).rounded())
        let outType = out?.portType.rawValue ?? "-"
        let inType = route.inputs.first?.portType.rawValue ?? "-"
        debugInfo = "saída \(outType) · entrada \(inType) · \(Int(s.sampleRate)) Hz · filtro \(antiFeedback ? "ligado" : "fora")"
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        log("interrupção: \(type == .began ? "começou" : "terminou")")
        switch type {
        case .began:
            isRunning = false
            isPlayingSong = false
            level = 0
        case .ended:
            if wantsRunning { restartIfRunning() }
        @unknown default:
            break
        }
    }
}
