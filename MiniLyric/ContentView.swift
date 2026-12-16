import SwiftUI
import AVFoundation

// 画中画源视图：仅作为系统 PiP 动画的起点，真正内容由 LyricsPiPViewController 渲染
final class PiPSourceView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
    }
}

struct PiPHostView: UIViewRepresentable {
    let onViewReady: (UIView) -> Void

    func makeUIView(context: Context) -> PiPSourceView {
        let view = PiPSourceView()
        DispatchQueue.main.async {
            onViewReady(view)
        }
        return view
    }

    func updateUIView(_ uiView: PiPSourceView, context: Context) {}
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
            ZStack {
                PiPHostView { view in
                    pipRenderer.attach(
                        sourceView: view,
                        initialCurrent: lyricManager.currentLyric,
                        initialNext: lyricManager.nextLyric
                    )
                }
                VStack(spacing: 2) {
                    Text(lyricManager.currentLyric)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    if !lyricManager.nextLyric.isEmpty {
                        Text(lyricManager.nextLyric)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Color(white: 0.68))
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                }
                .padding(.horizontal, 16)
                .allowsHitTesting(false)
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
