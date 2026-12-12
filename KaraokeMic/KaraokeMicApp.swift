import SwiftUI

@main
struct KaraokeMicApp: App {
    @StateObject private var audio = KaraokeAudio()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(audio)
                .preferredColorScheme(.dark)
        }
    }
}
