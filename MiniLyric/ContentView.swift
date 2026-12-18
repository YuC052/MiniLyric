import SwiftUI
import AVFoundation

final class SampleBufferDisplayView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

struct PiPHostView: UIViewRepresentable {
    let onLayerReady: (AVSampleBufferDisplayLayer) -> Void

    func makeUIView(context: Context) -> SampleBufferDisplayView {
        let view = SampleBufferDisplayView()
        view.backgroundColor = .clear
        view.displayLayer.videoGravity = .resizeAspect
        DispatchQueue.main.async {
            onLayerReady(view.displayLayer)
        }
        return view
    }

    func updateUIView(_ uiView: SampleBufferDisplayView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var lyricManager = LyricManager()
    @StateObject private var pipRenderer = PiPRenderer()

    var body: some View {
        VStack(spacing: 20) {
            Text("MiniLyric")
                .font(.largeTitle.bold())
                .padding(.top, 16)

            VStack(spacing: 6) {
                Text(lyricManager.trackTitle)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                Text(lyricManager.artistName)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal)

            VStack(spacing: 6) {
                Text(lyricManager.currentLyric)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                if let translation = lyricManager.currentTranslation, !translation.isEmpty {
                    Text(translation)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !lyricManager.nextLyric.isEmpty {
                    Text(lyricManager.nextLyric)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(12)
            .padding(.horizontal)

            Button(action: {
                pipRenderer.togglePiP()
            }) {
                Label(
                    pipRenderer.isPiPActive ? "关闭桌面悬浮歌词" : "开启桌面悬浮歌词",
                    systemImage: pipRenderer.isPiPActive ? "pip.exit" : "pip.enter"
                )
                .font(.headline)
                .padding()
                .frame(maxWidth: .infinity)
                .background(pipRenderer.isPiPActive ? Color.gray : Color.pink)
                .foregroundColor(.white)
                .cornerRadius(14)
            }
            .padding(.horizontal)

            if lyricManager.lines.contains(where: { ($0.words?.count ?? 0) > 1 }) {
                HStack {
                    Stepper("句首延后 \(pipRenderer.onsetDelayMS) 毫秒",
                            value: Binding(get: { pipRenderer.onsetDelayMS },
                                           set: { pipRenderer.setOnsetDelay($0) }),
                            in: 0...500, step: 25)
                    Button("重置") { pipRenderer.setOnsetDelay(0) }
                }
                .font(.subheadline)
                .padding(.horizontal)
            }

            Button("重新匹配当前歌曲歌词") {
                lyricManager.refreshCurrentSong()
            }
            .font(.subheadline)
            .foregroundColor(.pink)

            Spacer()

            VStack(spacing: 4) {
                Text(lyricManager.statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                if !pipRenderer.errorMessage.isEmpty {
                    Text(pipRenderer.errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .padding(.bottom, 16)
        }
        .background(
            PiPHostView { layer in
                pipRenderer.attach(displayLayer: layer)
                pipRenderer.setLyrics(
                    lyricManager.lines,
                    songKey: lyricManager.currentSongKey,
                    placeholderText: lyricManager.lines.isEmpty ? lyricManager.currentLyric : nil
                )
                pipRenderer.updateArtwork(
                    lyricManager.artworkImage,
                    songKey: lyricManager.currentSongKey
                )
            }
            .frame(width: 300, height: 75)
            .opacity(0.01)
            .allowsHitTesting(false)
        )
        .onChange(of: lyricManager.lyricsRevision) { _ in
            pipRenderer.setLyrics(
                lyricManager.lines,
                songKey: lyricManager.currentSongKey,
                placeholderText: lyricManager.lines.isEmpty ? lyricManager.currentLyric : nil
            )
        }
        .onChange(of: lyricManager.currentSongKey) { newKey in
            pipRenderer.updateArtwork(
                lyricManager.artworkImage,
                songKey: newKey
            )
        }
        .onChange(of: lyricManager.playbackStateRaw) { _ in
            pipRenderer.ensureRenderTimerSynced()
        }
    }
}
