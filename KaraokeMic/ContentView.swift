import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var audio: KaraokeAudio
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    routeCard
                    micButton
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Microfone (entrada)").font(.caption2).foregroundStyle(.secondary)
                        LevelMeter(level: audio.level, marker: (audio.cutThresholdDb + 60) / 60).frame(height: 12)
                        Text("Saindo para a caixa").font(.caption2).foregroundStyle(.secondary)
                        LevelMeter(level: audio.outLevel).frame(height: 12)
                        if audio.isRunning && audio.level > 0.3 && audio.outLevel < 0.05 {
                            Text("O mic capta mas nada sai: desligue o Anti-microfonia para testar.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Text(audio.debugInfo).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                    if let err = audio.errorMessage {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    feedbackCard
                    effectsCard
                    songCard
                    diagnosticsCard
                    tipsCard
                }
                .padding(.vertical)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Karaoke Mic v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { audio.loadSong(from: url) }
        }
    }

    // MARK: - Seções

    private var routeCard: some View {
        Card {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(audio.outputName, systemImage: audio.outputIsBluetooth ? "hifispeaker.fill" : "iphone")
                        .font(.headline)
                        .foregroundStyle(audio.outputIsBluetooth ? .green : .orange)
                    Text(audio.outputIsBluetooth
                         ? "Saída: caixa Bluetooth"
                         : "Conecte a caixa no Bluetooth do iPhone e toque no ícone ao lado")
                        .font(.caption).foregroundStyle(.secondary)
                    if audio.isRunning && audio.autoMutedOnPhoneSpeaker {
                        Text("Voz silenciada no alto-falante do iPhone (evita apito). Conecte a caixa.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("Microfone: \(audio.inputName)")
                        .font(.caption).foregroundStyle(.secondary)
                    if audio.isRunning {
                        Text("Atraso estimado: ~\(audio.latencyMs) ms")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                RoutePicker()
                    .frame(width: 44, height: 44)
            }
        }
    }

    private var micButton: some View {
        Button {
            audio.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(audio.isRunning ? Color.red : Color.gray.opacity(0.35))
                    .frame(width: 170, height: 170)
                    .shadow(color: audio.isRunning ? .red.opacity(0.6) : .clear,
                            radius: 10 + CGFloat(audio.level) * 30)
                VStack(spacing: 8) {
                    Image(systemName: audio.isRunning ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 56))
                    Text(audio.isRunning ? "AO VIVO" : "LIGAR MIC")
                        .font(.headline)
                }
                .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
    }

    private var effectsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Text("Voz").font(.headline)
                Toggle("Corte automático (régua = som ambiente)", isOn: $audio.autoCut)
                if audio.autoCut {
                    SliderRow(title: "Voz acima do ambiente", value: $audio.cutMarginDb, range: 6...25,
                              display: String(format: "+%.0f dB", audio.cutMarginDb))
                    Text("A linha branca segue sozinha o som da caixa/ambiente. Só passa o que ficar acima dela: sua voz a ~5 cm do mic. Se a música ainda entrar, aumente; se cortar sua voz, diminua.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    SliderRow(title: "Corte manual", value: $audio.sensitivityDb, range: -60...(-15),
                              display: String(format: "%.0f dB", audio.sensitivityDb))
                }
                Text(String(format: "Corte agora: %.0f dB", audio.cutThresholdDb))
                    .font(.caption).foregroundStyle(.secondary)
                SliderRow(title: "Volume da voz", value: $audio.voiceGainDb, range: -20...18,
                          display: String(format: "%+.0f dB", audio.voiceGainDb))
                SliderRow(title: "Reverb", value: $audio.reverbMix, range: 0...70,
                          display: "\(Int(audio.reverbMix))%")
                SliderRow(title: "Eco", value: $audio.echoMix, range: 0...60,
                          display: "\(Int(audio.echoMix))%")
                SliderRow(title: "Tempo do eco",
                          value: Binding(get: { Float(audio.echoTime) }, set: { audio.echoTime = Double($0) }),
                          range: 0.08...0.6,
                          display: "\(Int(audio.echoTime * 1000)) ms")
                Toggle("Silenciar microfone", isOn: $audio.micMuted)
            }
        }
    }

    private var feedbackCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $audio.antiFeedback) {
                    Label("Anti-microfonia", systemImage: "waveform.badge.minus")
                        .font(.headline)
                }
                if audio.antiFeedback {
                    HStack {
                        Text(audio.feedbackCuts == 0
                             ? "Nenhum apito detectado"
                             : "Apitos cortados: \(audio.feedbackCuts)")
                        if audio.feedbackAutoGainDb < 0 {
                            Text(String(format: "· volume auto %.0f dB", audio.feedbackAutoGainDb))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button("Zerar") { audio.resetFeedback() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Picker("Microfone", selection: $audio.micChoice) {
                    ForEach(KaraokeAudio.MicChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
                Text("Em uso: \(audio.micDescription)")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Para menos apito: cante virado para a TELA, com a TRASEIRA do iPhone apontada para a caixa. Comece com o volume da caixa baixo e vá subindo.")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    audio.openAppleMicModes()
                } label: {
                    Label("Isolamento de Voz da Apple", systemImage: "person.wave.2")
                }
                .buttonStyle(.borderedProminent)
                Text("Abre o controle de microfone do iPhone: escolha \"Isolamento de Voz\" para a Apple tirar música e ruído e deixar só a sua voz. Modo atual: \(audio.appleMicMode)")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(isOn: $audio.feedbackReduction) {
                    VStack(alignment: .leading) {
                        Text("Cancelamento de eco da Apple (extra)")
                        Text("Use se ainda apitar. Pode deixar a voz menos natural.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var songCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text("Música (opcional)").font(.headline)
                Text("Você pode tocar a música no YouTube/Spotify com o mic ligado, ou escolher um arquivo aqui.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Escolher arquivo", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    if audio.songName != nil {
                        Button {
                            audio.toggleSong()
                        } label: {
                            Image(systemName: audio.isPlayingSong ? "stop.fill" : "play.fill")
                                .font(.title2)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                if let name = audio.songName {
                    Text(name).font(.subheadline).lineLimit(1)
                }
                SliderRow(title: "Volume da música", value: $audio.musicVolume, range: 0...1,
                          display: "\(Int(audio.musicVolume * 100))%")
            }
        }
    }

    private var diagnosticsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Diagnóstico").font(.headline)
                    Spacer()
                    Button("Copiar") {
                        UIPasteboard.general.string = (["mic: \(audio.micCallbacks) blocos", audio.debugInfo] + audio.events).joined(separator: "\n")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                Text("Blocos recebidos do mic: \(audio.micCallbacks)\(audio.isRunning && audio.micCallbacks == 0 ? "  ← o mic não está chegando" : "")")
                    .font(.caption).foregroundStyle(audio.isRunning && audio.micCallbacks == 0 ? .orange : .secondary)
                ForEach(Array(audio.events.reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var tipsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("Dicas").font(.headline)
                Group {
                    Text("• Cante a uns 5 cm do microfone de BAIXO do iPhone (ao lado do conector). O corte de sensibilidade deixa passar só a voz forte e perto: música da caixa e som ambiente ficam de fora.")
                    Text("• Deixe o Anti-microfonia ligado. Se apitar, ele corta o apito sozinho em menos de 1 segundo.")
                    Text("• O Bluetooth tem um atraso natural (~0,15–0,25 s). Quanto mais perto da caixa, mais estável.")
                    Text("• O app continua funcionando com a tela bloqueada ou em outro app.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Componentes

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.08)))
            .padding(.horizontal)
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let display: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(display).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Slider(value: $value, in: range)
        }
    }
}

struct LevelMeter: View {
    let level: Float
    var marker: Float? = nil
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .yellow, .red],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width * CGFloat(level))
                    .animation(.linear(duration: 0.05), value: level)
                if let m = marker {
                    Rectangle().fill(Color.white)
                        .frame(width: 3)
                        .offset(x: geo.size.width * CGFloat(max(0, min(1, m))) - 1.5)
                }
            }
        }
    }
}

/// Botão do sistema para escolher a saída de áudio (caixa Bluetooth / AirPlay).
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .systemGreen
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
