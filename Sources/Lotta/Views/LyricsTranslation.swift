import NaturalLanguage
import SwiftUI
import Translation

/// Line translations shown under the lyrics (Apple's on-device translator, iOS 18+).
struct LyricsTranslation: Equatable {
    /// Which lyrics + target language these translations belong to.
    var key: String = ""
    /// Translated text by line id.
    var lines: [Int: String] = [:]
    /// Small caption under the lyrics ("Traducido del inglés", errors…).
    var note: String?
    var busy = false

    static let settingKey = "lotta.lyrics.translate"
    static let targetKey = "lotta.lyrics.translateTarget"

    /// Languages offered as translation target (Apple Translation supports them all).
    static let targets: [(id: String, name: String)] = [
        ("es", "Español"), ("en", "Inglés"), ("pt", "Portugués"), ("fr", "Francés"),
        ("it", "Italiano"), ("de", "Alemán"), ("ja", "Japonés"), ("ko", "Coreano"),
        ("zh-Hans", "Chino"),
    ]
    static var isAvailable: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// Chosen in Ajustes (default Spanish, whatever language the iPhone uses).
    static var targetLanguage: Locale.Language {
        Locale.Language(identifier: UserDefaults.standard.string(forKey: targetKey) ?? "es")
    }

    static func key(for lyrics: Lyrics) -> String {
        let text = lyrics.lines.map(\.text).joined(separator: "\n")
        return "\(targetLanguage.minimalIdentifier)|\(text.hashValue)|\(text.count)"
    }

    /// Translations already done this session, so reopening a song is instant.
    @MainActor static var cache: [String: LyricsTranslation] = [:]
}

extension View {
    /// Fills `state` with translations of `lyrics` while `enabled` (no-op before iOS 18).
    @ViewBuilder
    func translatingLyrics(_ lyrics: Lyrics, enabled: Bool, into state: Binding<LyricsTranslation>) -> some View {
        if #available(iOS 18.0, *) {
            modifier(LyricsTranslationTask(lyrics: lyrics, enabled: enabled, state: state))
        } else {
            self
        }
    }
}

@available(iOS 18.0, *)
private struct LyricsTranslationTask: ViewModifier {
    let lyrics: Lyrics
    let enabled: Bool
    @Binding var state: LyricsTranslation
    @State private var config: TranslationSession.Configuration?
    @AppStorage(LyricsTranslation.targetKey) private var targetId = "es"

    private struct Trigger: Equatable { var key: String; var enabled: Bool; var target: String }

    func body(content: Content) -> some View {
        content
            .translationTask(config) { session in await translate(with: session) }
            .task(id: Trigger(key: LyricsTranslation.key(for: lyrics), enabled: enabled, target: targetId)) { await prepare() }
    }

    @MainActor private func prepare() async {
        let key = LyricsTranslation.key(for: lyrics)
        guard enabled else { state = LyricsTranslation(); return }
        if let cached = LyricsTranslation.cache[key] { state = cached; return }

        let text = lyrics.lines.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let detected = recognizer.dominantLanguage, detected != .undetermined else {
            finish(LyricsTranslation(key: key, note: "No se pudo detectar el idioma de la letra"))
            return
        }
        let source = Locale.Language(identifier: detected.rawValue)
        let target = LyricsTranslation.targetLanguage
        let name = Locale.current.localizedString(forLanguageCode: detected.rawValue) ?? detected.rawValue
        if source.languageCode == target.languageCode {
            finish(LyricsTranslation(key: key, note: "La letra ya está en el idioma de traducción (cámbialo en Ajustes › Letras)"))
            return
        }
        if await LanguageAvailability().status(from: source, to: target) == .unsupported {
            finish(LyricsTranslation(key: key, note: "No se puede traducir del \(name)"))
            return
        }
        state = LyricsTranslation(key: key, busy: true)
        if config?.source == source, config?.target == target {
            config?.invalidate() // same languages, new song → run again
        } else {
            config = TranslationSession.Configuration(source: source, target: target)
        }
    }

    @MainActor private func translate(with session: TranslationSession) async {
        // The closure may outlive a song change: tag results with their lyrics.
        let lyrics = lyrics
        let key = LyricsTranslation.key(for: lyrics)
        let requests = lyrics.lines.filter { !$0.text.isEmpty }.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id))
        }
        do {
            let responses = try await session.translations(from: requests)
            var lines: [Int: String] = [:]
            for r in responses {
                guard let id = r.clientIdentifier.flatMap(Int.init) else { continue }
                // Skip lines left unchanged (names, "oh oh", other-language bits).
                if r.targetText.caseInsensitiveCompare(r.sourceText) != .orderedSame { lines[id] = r.targetText }
            }
            let code = config?.source?.languageCode?.identifier ?? ""
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            finish(LyricsTranslation(key: key, lines: lines, note: "Traducido del \(name)"))
        } catch {
            if state.key == key { state = LyricsTranslation(key: key, note: "No se pudo traducir la letra") }
        }
    }

    @MainActor private func finish(_ result: LyricsTranslation) {
        LyricsTranslation.cache[result.key] = result
        if state.key == result.key || !state.busy { state = result }
    }
}

// MARK: - Any texts (Genius annotations, "Acerca de")

/// Translations of a list of texts, in the same order (nil = left as is).
struct TextTranslation: Equatable {
    var key: String = ""
    var texts: [String?] = []
    /// "Traducido del inglés", errors…
    var note: String?
    var busy = false

    static let settingKey = "lotta.genius.translate"

    static func key(for texts: [String]) -> String {
        let joined = texts.joined(separator: "\u{1}")
        return "\(LyricsTranslation.targetLanguage.minimalIdentifier)|\(joined.hashValue)|\(joined.count)"
    }

    @MainActor static var cache: [String: TextTranslation] = [:]
}

extension View {
    /// Fills `state` with translations of `texts` while `enabled` (no-op before iOS 18).
    @ViewBuilder
    func translatingTexts(_ texts: [String], enabled: Bool, into state: Binding<TextTranslation>) -> some View {
        if #available(iOS 18.0, *) {
            modifier(TextsTranslationTask(texts: texts, enabled: enabled, state: state))
        } else {
            self
        }
    }
}

@available(iOS 18.0, *)
private struct TextsTranslationTask: ViewModifier {
    let texts: [String]
    let enabled: Bool
    @Binding var state: TextTranslation
    @State private var config: TranslationSession.Configuration?
    @AppStorage(LyricsTranslation.targetKey) private var targetId = "es"

    private struct Trigger: Equatable { var key: String; var enabled: Bool; var target: String }

    func body(content: Content) -> some View {
        content
            .translationTask(config) { session in await translate(with: session) }
            .task(id: Trigger(key: TextTranslation.key(for: texts), enabled: enabled, target: targetId)) { await prepare() }
    }

    @MainActor private func prepare() async {
        let key = TextTranslation.key(for: texts)
        guard enabled, !texts.isEmpty else { state = TextTranslation(); return }
        if let cached = TextTranslation.cache[key] { state = cached; return }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(texts.joined(separator: "\n"))
        guard let detected = recognizer.dominantLanguage, detected != .undetermined else {
            finish(TextTranslation(key: key)); return
        }
        let source = Locale.Language(identifier: detected.rawValue)
        let target = LyricsTranslation.targetLanguage
        // Already in your language: nothing to do (and no note).
        guard source.languageCode != target.languageCode else { finish(TextTranslation(key: key)); return }
        let name = Locale.current.localizedString(forLanguageCode: detected.rawValue) ?? detected.rawValue
        if await LanguageAvailability().status(from: source, to: target) == .unsupported {
            finish(TextTranslation(key: key, note: "No se puede traducir del \(name)"))
            return
        }
        state = TextTranslation(key: key, busy: true)
        if config?.source == source, config?.target == target {
            config?.invalidate()
        } else {
            config = TranslationSession.Configuration(source: source, target: target)
        }
    }

    @MainActor private func translate(with session: TranslationSession) async {
        let texts = texts
        let key = TextTranslation.key(for: texts)
        let requests = texts.enumerated().map {
            TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
        }
        do {
            let responses = try await session.translations(from: requests)
            var out = [String?](repeating: nil, count: texts.count)
            for r in responses {
                guard let i = r.clientIdentifier.flatMap(Int.init), out.indices.contains(i) else { continue }
                if r.targetText.caseInsensitiveCompare(r.sourceText) != .orderedSame { out[i] = r.targetText }
            }
            let code = config?.source?.languageCode?.identifier ?? ""
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            finish(TextTranslation(key: key, texts: out, note: "Traducido del \(name)"))
        } catch {
            if state.key == key { state = TextTranslation(key: key, note: "No se pudo traducir") }
        }
    }

    @MainActor private func finish(_ result: TextTranslation) {
        TextTranslation.cache[result.key] = result
        if state.key == result.key || !state.busy { state = result }
    }
}
