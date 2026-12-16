import SwiftUI
import AVFoundation

struct PiPHostView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = uiView.bounds
        CATransaction.commit()
    }
}

struct ContentView: View {
    @StateObject private var lyricManager = LyricManager()
    @StateObject private var pipRenderer = PiPRenderer()

    var body: some View {
        VStack(spacing: 20) {
            Text("MiniLyric")
                .font(.largeTitle.bold())
                .padding(.top, 16)

            // 画中画实时预览与宿主视图
            PiPHostView(layer: pipRenderer.displayLayer)
                .frame(maxWidth: .infinity)
                .frame(height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                }
            }
            .padding(.bottom, 16)
        }
        .onChange(of: lyricManager.currentLyric) { _ in
            pipRenderer.renderText(
                current: lyricManager.currentLyric,
                next: lyricManager.nextLyric
            )
        }
        .onChange(of: lyricManager.nextLyric) { _ in
            pipRenderer.renderText(
                current: lyricManager.currentLyric,
                next: lyricManager.nextLyric
            )
        }
    }
}
