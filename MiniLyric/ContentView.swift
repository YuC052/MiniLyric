import SwiftUI
import AVFoundation

// 关键修复：直接将 AVSampleBufferDisplayLayer 作为视图根图层，自动跟随 SwiftUI 布局尺寸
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

    private var lyricSnapshot: String {
        "\(lyricManager.currentLyric)\u{1F}\(lyricManager.nextLyric)"
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("MiniLyric")
                .font(.largeTitle.bold())
                .padding(.top, 16)

            // 画中画实时预览与宿主视图
            PiPHostView { layer in
                pipRenderer.attach(
                    displayLayer: layer,
                    initialCurrent: lyricManager.currentLyric,
                    initialNext: lyricManager.nextLyric
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
            .padding(.horizontal)

            VStack(spacing: 6) {
                Text(lyricManager.trackTitle)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                Text(lyricManager.artistName)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal)

            VStack(spacing: 8) {
                Text(lyricManager.currentLyric)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if !lyricManager.nextLyric.isEmpty {
                    Text(lyricManager.nextLyric)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(12)
            .padding(.horizontal)

            Button(action: {
                pipRenderer.togglePiP(
                    currentText: lyricManager.currentLyric,
                    nextText: lyricManager.nextLyric
                )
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
        .onChange(of: lyricSnapshot) { _ in
            pipRenderer.renderText(
                current: lyricManager.currentLyric,
                next: lyricManager.nextLyric
            )
        }
    }
}
