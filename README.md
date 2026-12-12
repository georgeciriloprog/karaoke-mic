# Karaoke Mic (iPhone → caixa de som Bluetooth)

App para iOS 16+ (testado para iPhone 14) que transforma o iPhone em microfone de karaokê:
a voz captada pelo microfone do iPhone recebe EQ, eco e reverb e sai **ao vivo** na caixa Bluetooth.

## Como funciona (e limitações reais)
- A caixa recebe o áudio pelo **Bluetooth A2DP**, o mesmo canal da música. Não existe protocolo
  Bluetooth padrão para entrar na entrada "MIC" da caixa. Por isso o app mistura a voz no próprio iPhone.
- A voz pode ser mixada com música tocando em outro app (YouTube, Spotify), ou com um arquivo de música aberto no app.
- O **Bluetooth tem atraso de ~150–250 ms** (limitação do Bluetooth, não do app). Para atraso quase zero,
  ligue o iPhone na entrada MIC/AUX da caixa com um adaptador Lightning→P2/P10. O app funciona igual nesse caso.
- Microfonia (apito): mantenha o iPhone longe da caixa ou ligue "Reduzir microfonia".

## Gerar o app (sem Mac) — GitHub Actions
1. Crie um repositório no GitHub e envie esta pasta (`git push`).
2. Na aba **Actions**, o workflow "Build iOS IPA" roda sozinho num Mac na nuvem.
3. Quando terminar, baixe o artefato **KaraokeMic-ipa** (vem como .zip; dentro está `KaraokeMic.ipa`).

## Instalar no iPhone pelo Windows — Sideloadly
1. Instale o **iTunes** e o **iCloud** pelo site da Apple (versões que não são da Microsoft Store) e o **Sideloadly** (sideloadly.io).
2. Ligue o iPhone no cabo USB e toque em "Confiar".
3. Abra o Sideloadly, arraste o `KaraokeMic.ipa`, informe seu Apple ID e clique em **Start**.
4. No iPhone: **Ajustes > Privacidade e Segurança > Modo de Desenvolvedor** → ativar (o iPhone reinicia).
5. **Ajustes > Geral > VPN e Gerenciamento de Dispositivos** → confie no seu Apple ID.
6. Com Apple ID gratuito o app vale **7 dias**. Depois é só repetir o passo 3. Com conta de desenvolvedor paga, vale 1 ano.

## Usar
1. Pareie a caixa no Bluetooth do iPhone (Ajustes > Bluetooth).
2. Abra o Karaoke Mic. O cartão do topo deve mostrar o nome da caixa em verde.
3. Toque em **LIGAR MIC** e permita o microfone.
4. Ajuste volume da voz, reverb e eco. Coloque a música no YouTube/Spotify ou escolha um arquivo no app.

## Estrutura
- `project.yml`: projeto XcodeGen (gera o `.xcodeproj`)
- `KaraokeMic/KaraokeAudio.swift`: motor de áudio (AVAudioSession + AVAudioEngine)
- `KaraokeMic/ContentView.swift`: interface SwiftUI
- `.github/workflows/build-ios.yml`: compilação na nuvem
