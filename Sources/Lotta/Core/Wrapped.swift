import Foundation

/// A week, a month or a year of listening.
struct WrappedPeriod: Hashable, Identifiable, Sendable {
    enum Kind: Hashable, Sendable { case week, month, year }
    var kind: Kind
    var year: Int
    var month: Int = 1
    /// Weeks: the Monday they start on.
    var day: Int = 1

    var id: String {
        switch kind {
        case .year: "\(year)"
        case .month: String(format: "%d-%02d", year, month)
        case .week: String(format: "w%d-%02d-%02d", year, month, day)
        }
    }

    private static var calendar: Calendar { Calendar.current }

    /// Weeks run Monday to Sunday.
    private static var weekCalendar: Calendar {
        var c = Calendar(identifier: .iso8601)
        c.timeZone = .current
        return c
    }

    private static let es = Locale(identifier: "es_MX")

    var interval: DateInterval {
        switch kind {
        case .week:
            let start = Self.calendar.date(from: DateComponents(year: year, month: month, day: day))!
            return DateInterval(start: start, end: Self.calendar.date(byAdding: .day, value: 7, to: start)!)
        case .month, .year:
            let start = Self.calendar.date(from: DateComponents(year: year, month: kind == .year ? 1 : month, day: 1))!
            let end = Self.calendar.date(byAdding: kind == .year ? .year : .month, value: 1, to: start)!
            return DateInterval(start: start, end: end)
        }
    }

    var isComplete: Bool { Date() >= interval.end }

    /// "diciembre" / "2026" / "semana"
    var name: String {
        switch kind {
        case .year: "\(year)"
        case .month: Self.monthName(month)
        case .week: "semana"
        }
    }

    /// "Diciembre 2026" / "2026" / "7 – 13 dic"
    var title: String {
        switch kind {
        case .year: "\(year)"
        case .month: "\(Self.monthName(month).capitalized) \(year)"
        case .week: rangeText(short: true)
        }
    }

    /// "Tu diciembre" / "Tu 2026" / "Tu semana"
    var heading: String { "Tu \(name)" }

    /// Weeks: "7 – 13 de diciembre", "29 dic – 4 ene".
    func rangeText(short: Bool = false) -> String {
        let i = interval
        let last = i.end.addingTimeInterval(-1)
        let cal = Self.calendar
        let d1 = cal.component(.day, from: i.start), d2 = cal.component(.day, from: last)
        let m1 = cal.component(.month, from: i.start), m2 = cal.component(.month, from: last)
        func mon(_ m: Int) -> String {
            short ? String(Self.monthName(m).prefix(3)) : Self.monthName(m)
        }
        if m1 == m2 { return short ? "\(d1) – \(d2) \(mon(m1))" : "\(d1) – \(d2) de \(mon(m1))" }
        return "\(d1) \(mon(m1)) – \(d2) \(mon(m2))"
    }

    /// "en noviembre" / "en 2025" / "la semana pasada"
    var previousPhrase: String {
        kind == .week ? "la semana pasada" : "en \(previous.name)"
    }

    var previous: WrappedPeriod {
        switch kind {
        case .year: return WrappedPeriod(kind: .year, year: year - 1)
        case .month:
            return month == 1 ? WrappedPeriod(kind: .month, year: year - 1, month: 12)
                              : WrappedPeriod(kind: .month, year: year, month: month - 1)
        case .week:
            return Self.week(of: interval.start.addingTimeInterval(-3 * 86400))
        }
    }

    static func monthName(_ m: Int) -> String {
        let f = DateFormatter()
        f.locale = es
        return f.standaloneMonthSymbols[max(0, min(11, m - 1))]
    }

    static func month(of date: Date) -> WrappedPeriod {
        let c = calendar.dateComponents([.year, .month], from: date)
        return WrappedPeriod(kind: .month, year: c.year!, month: c.month!)
    }

    static func year(of date: Date) -> WrappedPeriod {
        WrappedPeriod(kind: .year, year: calendar.component(.year, from: date))
    }

    static func week(of date: Date) -> WrappedPeriod {
        let start = weekCalendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        let c = calendar.dateComponents([.year, .month, .day], from: start)
        return WrappedPeriod(kind: .week, year: c.year!, month: c.month!, day: c.day!)
    }
}

struct WrappedStats {
    struct TrackStat: Identifiable {
        var item: BaseItem
        var plays: Int
        var seconds: Double
        var id: String { item.id }
    }

    struct ArtistStat: Identifiable {
        var name: String
        var plays: Int
        var seconds: Double
        /// Cover of their most played album, when there's no artist photo.
        var artworkItemId: String?
        var id: String { name }
    }

    struct AlbumStat: Identifiable {
        var id: String
        var name: String
        var artist: String
        var plays: Int
        var seconds: Double
    }

    var period: WrappedPeriod
    var minutes: Int
    var plays: Int
    var distinctTracks: Int
    var distinctArtists: Int
    var topTracks: [TrackStat]
    var topArtists: [ArtistStat]
    var topAlbums: [AlbumStat]
    /// Minutes in the period before, for "x % more than…".
    var previousMinutes: Int?
    /// Day with the most listening.
    var topDay: (date: Date, minutes: Int)?
    /// Hour of day (0–23) you listen the most.
    var peakHour: Int
    /// 1 = Sunday … 7 = Saturday.
    var peakWeekday: Int
    /// Most days in a row with music.
    var longestStreak: Int
    /// Artists heard for the first time in this period.
    var newArtists: [String]
    /// Year Wrapped: minutes per month (12 values).
    var minutesByMonth: [Int]
    /// The song played most times in a single day.
    var obsession: (item: BaseItem, plays: Int, date: Date)?

    var topTrack: TrackStat? { topTracks.first }
    var topArtist: ArtistStat? { topArtists.first }
    var topAlbum: AlbumStat? { topAlbums.first }

    /// Not enough listening to say anything.
    static let minimumPlays = 5

    @MainActor
    static func compute(_ period: WrappedPeriod, history: PlayHistory) -> WrappedStats? {
        let events = history.events(in: period.interval)
        guard events.count >= minimumPlays else { return nil }
        let cal = Calendar.current

        var trackPlays: [String: (plays: Int, seconds: Double)] = [:]
        var artistPlays: [String: (plays: Int, seconds: Double, albums: [String: Int])] = [:]
        var albumPlays: [String: (plays: Int, seconds: Double, name: String, artist: String)] = [:]
        var byDay: [Date: Double] = [:]
        var byHour = [Double](repeating: 0, count: 24)
        var byWeekday = [Double](repeating: 0, count: 8)
        var byMonth = [Double](repeating: 0, count: 12)
        var dayTrack: [String: Int] = [:] // "day|trackId" → plays
        var total = 0.0

        for e in events {
            total += e.seconds
            trackPlays[e.id, default: (0, 0)].plays += 1
            trackPlays[e.id]!.seconds += e.seconds
            let day = cal.startOfDay(for: e.at)
            byDay[day, default: 0] += e.seconds
            byHour[cal.component(.hour, from: e.at)] += e.seconds
            byWeekday[cal.component(.weekday, from: e.at)] += e.seconds
            byMonth[cal.component(.month, from: e.at) - 1] += e.seconds
            dayTrack["\(day.timeIntervalSince1970)|\(e.id)", default: 0] += 1

            guard let item = history.item(e.id) else { continue }
            let artist = primaryArtist(item)
            artistPlays[artist, default: (0, 0, [:])].plays += 1
            artistPlays[artist]!.seconds += e.seconds
            if let albumId = item.albumId {
                artistPlays[artist]!.albums[albumId, default: 0] += 1
                albumPlays[albumId, default: (0, 0, item.album ?? "Sin álbum", item.albumArtist ?? artist)].plays += 1
                albumPlays[albumId]!.seconds += e.seconds
            }
        }

        let topTracks = trackPlays
            .compactMap { id, v in history.item(id).map { TrackStat(item: $0, plays: v.plays, seconds: v.seconds) } }
            .sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }
        let topArtists = artistPlays
            .map { name, v in
                ArtistStat(name: name, plays: v.plays, seconds: v.seconds,
                           artworkItemId: v.albums.max { $0.value < $1.value }?.key)
            }
            .sorted { ($0.seconds, $0.plays) > ($1.seconds, $1.plays) }
        let topAlbums = albumPlays
            .map { AlbumStat(id: $0.key, name: $0.value.name, artist: $0.value.artist, plays: $0.value.plays, seconds: $0.value.seconds) }
            .sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }

        // Days in a row.
        let days = byDay.keys.sorted()
        var streak = 0, best = 0
        var prev: Date?
        for d in days {
            if let p = prev, let next = cal.date(byAdding: .day, value: 1, to: p), cal.isDate(next, inSameDayAs: d) {
                streak += 1
            } else {
                streak = 1
            }
            best = max(best, streak)
            prev = d
        }

        // Artists never heard before this period.
        let before = history.events(in: DateInterval(start: .distantPast, end: period.interval.start))
        let known = Set(before.compactMap { history.item($0.id).map(primaryArtist) })
        let newArtists = topArtists.map(\.name).filter { !known.contains($0) }

        let obsession = dayTrack.max { $0.value < $1.value }.flatMap { key, n -> (BaseItem, Int, Date)? in
            let parts = key.split(separator: "|")
            guard n >= 3, parts.count == 2, let t = Double(parts[0]), let item = history.item(String(parts[1])) else { return nil }
            return (item, n, Date(timeIntervalSince1970: t))
        }

        let previousEvents = history.events(in: period.previous.interval)
        let previousMinutes = previousEvents.count >= minimumPlays
            ? Int(previousEvents.reduce(0) { $0 + $1.seconds } / 60) : nil

        return WrappedStats(
            period: period,
            minutes: Int(total / 60),
            plays: events.count,
            distinctTracks: trackPlays.count,
            distinctArtists: artistPlays.count,
            topTracks: Array(topTracks.prefix(50)),
            topArtists: Array(topArtists.prefix(10)),
            topAlbums: Array(topAlbums.prefix(10)),
            previousMinutes: previousMinutes,
            topDay: byDay.max { $0.value < $1.value }.map { ($0.key, Int($0.value / 60)) },
            peakHour: byHour.indices.max { byHour[$0] < byHour[$1] } ?? 20,
            peakWeekday: (1...7).max { byWeekday[$0] < byWeekday[$1] } ?? 1,
            longestStreak: best,
            newArtists: newArtists,
            minutesByMonth: byMonth.map { Int($0 / 60) },
            obsession: obsession
        )
    }

    /// The first credited artist ("Bad Bunny, Drake" → "Bad Bunny").
    static func primaryArtist(_ item: BaseItem) -> String {
        if let a = item.artists?.first, !a.isEmpty { return a }
        if let a = item.albumArtist, !a.isEmpty { return a }
        return "Artista desconocido"
    }

    /// Periods with enough listening, newest first: years, months and the
    /// last 12 weeks.
    @MainActor
    static func available(history: PlayHistory) -> (years: [WrappedPeriod], months: [WrappedPeriod], weeks: [WrappedPeriod]) {
        var monthCounts: [WrappedPeriod: Int] = [:]
        var weekCounts: [WrappedPeriod: Int] = [:]
        let weeksFrom = Date().addingTimeInterval(-12 * 7 * 86400)
        for e in history.events {
            monthCounts[WrappedPeriod.month(of: e.at), default: 0] += 1
            if e.at >= weeksFrom { weekCounts[WrappedPeriod.week(of: e.at), default: 0] += 1 }
        }
        let weeks = weekCounts.filter { $0.value >= minimumPlays }.keys
            .sorted { $0.interval.start > $1.interval.start }
        let months = monthCounts.filter { $0.value >= minimumPlays }.keys
            .sorted { ($0.year, $0.month) > ($1.year, $1.month) }
        var yearCounts: [Int: Int] = [:]
        for (m, n) in monthCounts { yearCounts[m.year, default: 0] += n }
        let years = yearCounts.filter { $0.value >= minimumPlays }.keys.sorted(by: >)
            .map { WrappedPeriod(kind: .year, year: $0) }
        return (years, months, weeks)
    }

    // MARK: - Words

    var personality: (title: String, detail: String) {
        switch peakHour {
        case 5..<12: return ("Madrugador", "Tu música suena más en las mañanas, sobre todo a las \(Self.hourText(peakHour)).")
        case 12..<18: return ("De media tarde", "Le das play sobre todo en la tarde, alrededor de las \(Self.hourText(peakHour)).")
        case 18..<23: return ("De noche", "Tu hora favorita para escuchar son las \(Self.hourText(peakHour)).")
        default: return ("Búho nocturno", "Mientras todos duermen, tú escuchas: tu hora pico son las \(Self.hourText(peakHour)).")
        }
    }

    static func hourText(_ h: Int) -> String {
        let h12 = h % 12 == 0 ? 12 : h % 12
        return "\(h12) \(h < 12 ? "a. m." : "p. m.")"
    }

    static func weekdayName(_ d: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        return f.weekdaySymbols[max(0, min(6, d - 1))]
    }

    /// "+23 % que en noviembre" / "−10 % que en 2025"
    var comparison: String? {
        guard let prev = previousMinutes, prev > 0 else { return nil }
        let change = Int(((Double(minutes) / Double(prev)) - 1) * 100)
        guard abs(change) >= 1 else { return "Lo mismo que \(period.previousPhrase)" }
        return "\(change > 0 ? "+" : "−")\(abs(change)) % que \(period.previousPhrase)"
    }
}
