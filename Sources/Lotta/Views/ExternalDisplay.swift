import SwiftUI
import UIKit

/// Second screen (AirPlay "Duplicar pantalla" to a TV, or a cable): instead
/// of mirroring the phone, the TV shows the song and its synced lyrics.
@objc(LottaExternalDisplaySceneDelegate)
final class ExternalDisplaySceneDelegate: NSObject, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let model = AppModel.shared
        let root = TVLyricsView()
            .environmentObject(model.player)
            .environment(\.colorScheme, .dark)
        let controller = UIHostingController(rootView: root)
        controller.view.backgroundColor = .black
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
        // Locking the phone would stop the mirroring.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

/// TV layout: cover, title and artist on the left; lyrics on the right,
/// following the song like on the phone (karaoke line included).
struct TVLyricsView: View {
    @EnvironmentObject private var player: Player
    @State private var lyrics: Lyrics?
    @State private var background = Color(white: 0.2)
    @AppStorage(EstimatedWords.settingKey) private var estimateWords = true
    @AppStorage(LyricsTranslation.settingKey) private var translate = false
    @State private var translation = LyricsTranslation()

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let hasLyrics = !(lyrics?.lines.isEmpty ?? true)
            ZStack {
                Color.black
                LinearGradient(colors: [background, background.opacity(0.55), .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if let item = player.current {
                    HStack(spacing: w * 0.06) {
                        info(item, h: h)
                            .frame(width: w * (hasLyrics ? 0.3 : 0.45))
                        if let lyrics, hasLyrics {
                            lyricsView(lyrics, h: h)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(.horizontal, w * 0.06)
                    .padding(.vertical, h * 0.07)
                    .frame(width: w, height: h)
                } else {
                    VStack(spacing: h * 0.03) {
                        Image(systemName: "music.note")
                            .font(.system(size: h * 0.15, weight: .semibold))
                        Text("Lotta")
                            .font(.system(size: h * 0.06, weight: .bold))
                    }
                    .opacity(0.5)
                }
            }
            .foregroundStyle(.white)
        }
        .ignoresSafeArea()
        .task(id: player.current?.id) {
            lyrics = nil
            guard let item = player.current else { return }
            if let img = await ArtworkCache.shared.image(for: item.artworkItemId, size: ArtworkSize.large),
               let avg = img.averageColor {
                let c = Color(uiColor: avg.adjusted(brightness: 0.28...0.55, minSaturation: 0.35))
                withAnimation(.easeInOut(duration: 0.8)) { background = c }
            }
            let loaded = await LyricsStore.shared.lyrics(for: item)
            withAnimation(.easeInOut(duration: 0.5)) { lyrics = loaded }
        }
    }

    private func info(_ item: BaseItem, h: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: h * 0.025) {
            ArtworkView(itemId: item.artworkItemId, size: ArtworkSize.large, cornerRadius: h * 0.02)
                .aspectRatio(1, contentMode: .fit)
                .shadow(color: .black.opacity(0.4), radius: h * 0.03, y: h * 0.01)
            VStack(alignment: .leading, spacing: h * 0.008) {
                Text(item.name ?? "")
                    .font(.system(size: h * 0.045, weight: .bold))
                    .lineLimit(2)
                Text(item.artistLine)
                    .font(.system(size: h * 0.032, weight: .medium))
                    .opacity(0.7)
                    .lineLimit(1)
            }
            ProgressView(value: player.duration > 0 ? min(player.currentTime / player.duration, 1) : 0)
                .tint(.white)
                .padding(.top, h * 0.01)
        }
    }

    private func lyricsView(_ lyrics: Lyrics, h: CGFloat) -> some View {
        let synced = lyrics.isSynced
        let current = synced ? lyrics.currentIndex(at: player.currentTime) : nil
        // Unsynced lyrics: scroll through them along with the song.
        let follow = current ?? (player.duration > 0
            ? Int(Double(lyrics.lines.count) * min(player.currentTime / player.duration, 1))
            : 0)
        let translated = translate && translation.key == LyricsTranslation.key(for: lyrics)
            ? translation.lines : [:]
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: h * 0.035) {
                    ForEach(lyrics.lines) { line in
                        lineView(line, isCurrent: line.id == current, synced: synced,
                                 nextStart: lyrics.lines.indices.contains(line.id + 1)
                                     ? lyrics.lines[line.id + 1].start : nil,
                                 translation: translated[line.id], h: h)
                            .id(line.id)
                    }
                }
                .padding(.vertical, h * 0.4)
            }
            .scrollDisabled(true)
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: 0.12),
                                       .init(color: .black, location: 0.85),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: follow) { _, new in
                withAnimation(.easeInOut(duration: 0.6)) {
                    proxy.scrollTo(min(new, lyrics.lines.count - 1), anchor: UnitPoint(x: 0.5, y: 0.35))
                }
            }
            .onAppear {
                proxy.scrollTo(min(follow, lyrics.lines.count - 1), anchor: UnitPoint(x: 0.5, y: 0.35))
            }
            .translatingLyrics(lyrics, enabled: translate, into: $translation)
        }
    }

    private func lineView(_ line: Lyrics.Line, isCurrent: Bool, synced: Bool, nextStart: TimeInterval?,
                          translation: String?, h: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: h * 0.008) {
            Group {
                if isCurrent,
                   let words = line.words ?? (estimateWords ? EstimatedWords.make(for: line, nextStart: nextStart) : nil) {
                    KaraokeLine(words: words, lineEnd: nextStart)
                } else {
                    Text(line.text.isEmpty ? "♪" : line.text)
                }
            }
            .font(.system(size: h * 0.06, weight: .bold))
            if let translation {
                Text(translation)
                    .font(.system(size: h * 0.038, weight: .semibold))
                    .opacity(0.65)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(synced ? (isCurrent ? 1 : 0.35) : 0.9)
        .scaleEffect(isCurrent ? 1.0 : 0.96, anchor: .leading)
        .animation(.easeOut(duration: 0.3), value: isCurrent)
    }
}
