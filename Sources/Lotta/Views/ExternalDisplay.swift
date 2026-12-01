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

/// TV layout: a big cover centered over its own blurred copy, with the
/// synced lyrics inside it, bottom-left (like the "Álbum" lyric card).
struct TVLyricsView: View {
    @EnvironmentObject private var player: Player
    @State private var lyrics: Lyrics?
    @State private var artwork: UIImage?
    @AppStorage(EstimatedWords.settingKey) private var estimateWords = true
    @AppStorage(LyricsTranslation.settingKey) private var translate = false
    @State private var translation = LyricsTranslation()

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let side = min(h * 0.88, w * 0.9)
            ZStack {
                Color.black
                if let artwork {
                    Color.clear
                        .overlay { Image(uiImage: artwork).resizable().scaledToFill().blur(radius: h * 0.06, opaque: true) }
                        .clipped()
                        .transition(.opacity)
                        .id(artwork)
                    Color.black.opacity(0.35)
                }
                if let item = player.current {
                    cover(item, side: side)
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
            .frame(width: w, height: h)
            .foregroundStyle(.white)
        }
        .ignoresSafeArea()
        .task(id: player.current?.id) {
            lyrics = nil
            guard let item = player.current else {
                artwork = nil
                return
            }
            let img = await ArtworkCache.shared.image(for: item.artworkItemId, size: ArtworkSize.large)
            withAnimation(.easeInOut(duration: 0.8)) { artwork = img }
            let loaded = await LyricsStore.shared.lyrics(for: item)
            withAnimation(.easeInOut(duration: 0.5)) { lyrics = loaded }
        }
    }

    private func cover(_ item: BaseItem, side: CGFloat) -> some View {
        let u = side / 100 // layout unit inside the cover
        return VStack(alignment: .leading, spacing: 3.5 * u) {
            if let lyrics, !lyrics.lines.isEmpty {
                lyricsView(lyrics, u: u)
            }
            VStack(alignment: .leading, spacing: 0.4 * u) {
                Text(item.name ?? "")
                    .font(.system(size: 3.4 * u, weight: .bold))
                    .lineLimit(1)
                Text(item.artistLine)
                    .font(.system(size: 2.9 * u, weight: .semibold))
                    .opacity(0.75)
                    .lineLimit(1)
                Capsule().fill(.white.opacity(0.25))
                    .overlay(alignment: .leading) {
                        GeometryReader { g in
                            Capsule().fill(.white)
                                .frame(width: g.size.width * (player.duration > 0 ? min(player.currentTime / player.duration, 1) : 0))
                        }
                    }
                    .frame(height: 0.6 * u)
                    .padding(.top, 1.2 * u)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 0.8 * u, y: 0.2 * u)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5.5 * u)
        .frame(width: side, height: side, alignment: .bottomLeading)
        .background {
            ZStack {
                if let artwork {
                    Image(uiImage: artwork).resizable().scaledToFill()
                        .frame(width: side, height: side).clipped()
                } else {
                    ArtworkView(itemId: item.artworkItemId, size: ArtworkSize.large, cornerRadius: 0)
                }
                LinearGradient(stops: [.init(color: .clear, location: 0.3),
                                       .init(color: .black.opacity(0.8), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 2.5 * u, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 4 * u, y: 1.5 * u)
    }

    /// Current line (karaoke) and the next one, sliding up as the song goes.
    private func lyricsView(_ lyrics: Lyrics, u: CGFloat) -> some View {
        let synced = lyrics.isSynced
        let current = synced ? lyrics.currentIndex(at: player.currentTime) : nil
        // Unsynced lyrics: move through them along with the song.
        let follow = current ?? (synced ? -1 : (player.duration > 0
            ? min(Int(Double(lyrics.lines.count) * min(player.currentTime / player.duration, 1)), lyrics.lines.count - 1)
            : 0))
        let translated = translate && translation.key == LyricsTranslation.key(for: lyrics)
            ? translation.lines : [:]
        let shown = [follow, follow + 1].filter { lyrics.lines.indices.contains($0) }
        return VStack(alignment: .leading, spacing: 2.2 * u) {
            ForEach(shown, id: \.self) { i in
                let line = lyrics.lines[i]
                lineView(line, isCurrent: i == current || (!synced && i == follow), synced: true,
                         nextStart: lyrics.lines.indices.contains(i + 1) ? lyrics.lines[i + 1].start : nil,
                         translation: translated[line.id], u: u)
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                            removal: .move(edge: .top).combined(with: .opacity)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .animation(.easeInOut(duration: 0.5), value: follow)
        .translatingLyrics(lyrics, enabled: translate, into: $translation)
    }

    private func lineView(_ line: Lyrics.Line, isCurrent: Bool, synced: Bool, nextStart: TimeInterval?,
                          translation: String?, u: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0.6 * u) {
            Group {
                if isCurrent,
                   let words = line.words ?? (estimateWords ? EstimatedWords.make(for: line, nextStart: nextStart) : nil) {
                    KaraokeLine(words: words, lineEnd: nextStart)
                } else {
                    Text(line.text.isEmpty ? "♪" : line.text)
                }
            }
            .font(.system(size: 6 * u, weight: .heavy))
            if let translation {
                Text(translation)
                    .font(.system(size: 3.6 * u, weight: .semibold))
                    .opacity(0.65)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(synced ? (isCurrent ? 1 : 0.45) : 0.9)
        .scaleEffect(isCurrent ? 1.0 : 0.96, anchor: .leading)
        .animation(.easeOut(duration: 0.3), value: isCurrent)
    }
}
