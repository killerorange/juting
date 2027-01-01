import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import UIKit

struct LibraryArchive: Codable {
    // 仅用于过滤旧备份，不将同号书籍合并到公开订阅。
    private static func retired(_ sourceOrKey: String) -> Bool {
        let source = sourceOrKey.prefix { $0 != ":" }
        return source == "ximalaya" || source == "tingyou_ximalaya"
    }

    struct Favorite: Codable {
        let source: String
        let albumId: Int64
        let title: String
        let author, teller, coverUrl: String?
        let chapterCount: Int?
        let detailPath: String?
        let createdAt: Int64
        var key: String { "\(source):\(albumId)" }
    }
    struct History: Codable {
        let source: String
        let albumId: Int64
        let albumTitle: String
        let coverUrl: String?
        let chapterIdx: Int
        let chapterTitle: String
        let positionMs, durationMs: Int64
        let detailPath: String?
        let updatedAt: Int64
        let hiddenFromHistory: Bool?
        var key: String { "\(source):\(albumId)" }
    }
    struct Book: Codable {
        let key, group: String
        let pinned: Bool
        let rate: Float
        let done: [String]
        let marks: [ListeningMark]
        var introSeconds: Int? = nil
        var outroSeconds: Int? = nil
    }
    /// v2 新增：收听统计（各字典逐键取较大值合并，不重复累加）。
    struct Stats: Codable {
        var totalMs: Int64
        var dailyMs: [String: Int64]
        var hourlyMs: [String: Int64]
        var bookMs: [String: Int64]
        var bookDailyMs: [String: Int64]
        var bookHourlyMs: [String: Int64]? // v1.0.9 新增，旧备份缺失为 nil
        var bookTitles: [String: String]
        var streakDays: Int
        var lastListenDay: String?
        var hiddenBookKeys: [String]? = nil
    }
    /// v2 新增：资料卡（名字/签名/头像 JPEG base64，无自定义头像为 nil）。
    struct Profile: Codable {
        var name: String?
        var signature: String?
        var avatarBase64: String?
    }
    /// v2 新增：设置偏好（缺失项导入时不覆盖现值）。
    struct Preferences: Codable {
        var themeMode: Int?
        var shelfGrid: Bool?
        var shelfByName: Bool?
        var autoRewind: Bool?
        var rewindSeconds: Int?
        var seekStep: Int?
        var autoDownloadNext: Bool?
        var autoDownloadCount: Int?
        var searchHistory: [String]? = nil
        var discoverGrid: Bool? = nil
        var globalSpeed: Float? = nil
    }
    var version: Int
    let favorites: [Favorite]
    let histories: [History]
    let books: [Book]
    var stats: Stats?
    var profile: Profile?
    var preferences: Preferences?

    @MainActor static func snapshot(_ context: ModelContext) throws -> Self {
        let favorites = try context.fetch(FetchDescriptor<FavoriteModel>()).filter { $0.src != "import" && !Self.retired($0.src) }.map {
            Favorite(source: $0.src, albumId: $0.albumId, title: $0.title, author: $0.author, teller: $0.teller, coverUrl: $0.coverUrl, chapterCount: $0.chapterCount, detailPath: $0.detailPath, createdAt: $0.createdAt)
        }
        let histories = try context.fetch(FetchDescriptor<HistoryModel>()).filter { $0.src != "import" && !Self.retired($0.src) }.map {
            History(source: $0.src, albumId: $0.albumId, albumTitle: $0.albumTitle, coverUrl: $0.coverUrl, chapterIdx: $0.chapterIdx, chapterTitle: $0.chapterTitle, positionMs: $0.positionMs, durationMs: $0.durationMs, detailPath: $0.detailPath, updatedAt: $0.updatedAt, hiddenFromHistory: $0.hiddenFromHistory)
        }
        let defaults = UserDefaults.standard
        let library = ListeningLibrary.shared
        let keys = Set(favorites.map(\.key)).union(histories.map(\.key)).union(library.keys)
        let books = keys.filter { !$0.hasPrefix("import:") && !Self.retired($0) }.map { key in
            let rate = defaults.float(forKey: "speed_"+key)
            return Book(key: key, group: defaults.string(forKey: "group_"+key) ?? "", pinned: defaults.bool(forKey: "pin_"+key),
                        rate: PlaybackManager.clampedSpeed(rate), done: library.completed(key).map { String($0) }, marks: library.bookmarks(key),
                        introSeconds: defaults.integer(forKey: "skip_intro_" + key.replacingOccurrences(of: ":", with: "_")),
                        outroSeconds: defaults.integer(forKey: "skip_outro_" + key.replacingOccurrences(of: ":", with: "_")))
        }
        func intDict(_ key: String) -> [String: Int64] {
            (defaults.dictionary(forKey: key) as? [String: NSNumber] ?? [:]).mapValues { $0.int64Value }
        }
        let stats = Stats(
            totalMs: Int64(defaults.integer(forKey: "listening_total_ms")),
            dailyMs: intDict("listening_daily_ms"),
            hourlyMs: intDict("listening_hourly_ms"),
            bookMs: intDict("listening_book_ms"),
            bookDailyMs: intDict("listening_book_daily_ms"),
            bookHourlyMs: intDict("listening_book_hourly_ms"),
            bookTitles: defaults.dictionary(forKey: "listening_book_title") as? [String: String] ?? [:],
            streakDays: defaults.integer(forKey: "listening_streak_days"),
            lastListenDay: defaults.string(forKey: "listening_last_day"),
            hiddenBookKeys: defaults.stringArray(forKey: "listening_book_hidden"))
        let profile = Profile(
            name: defaults.string(forKey: "profile_name"),
            signature: defaults.string(forKey: ProfileSignature.storageKey),
            avatarBase64: ProfileAvatarStore.shared.exportData()?.base64EncodedString())
        func boolOrNil(_ key: String) -> Bool? {
            defaults.object(forKey: key) == nil ? nil : defaults.bool(forKey: key)
        }
        func intOrNil(_ key: String) -> Int? {
            defaults.object(forKey: key) == nil ? nil : defaults.integer(forKey: key)
        }
        let preferences = Preferences(
            themeMode: intOrNil(ThemeStore.storageKey),
            shelfGrid: boolOrNil("shelf_grid"),
            shelfByName: boolOrNil("shelf_by_name"),
            autoRewind: boolOrNil("auto_rewind"),
            rewindSeconds: intOrNil("rewind_seconds"),
            seekStep: intOrNil("seek_step"),
            autoDownloadNext: boolOrNil(AutoDownloadSettings.enabledKey),
            autoDownloadCount: intOrNil(AutoDownloadSettings.countKey),
            searchHistory: SearchHistoryStore().all,
            discoverGrid: boolOrNil("discover_grid"),
            globalSpeed: PlaybackManager.clampedSpeed(defaults.float(forKey: "playback_speed")))
        return Self(version: 2, favorites: favorites, histories: histories, books: books,
                    stats: stats, profile: profile, preferences: preferences)
    }

    /// 导入前完整校验：任何一项不合法整包拒绝，现有数据不动。
    func validate() throws {
        func valid(_ key: String) -> Bool {
            !key.hasPrefix("import:") && key.range(of: #"^[\w.-]+:-?\d+$"#,options: .regularExpression) != nil
        }
        guard (1...2).contains(version),
              favorites.allSatisfy({ valid($0.key) && !$0.title.isEmpty }),
              histories.allSatisfy({ valid($0.key) && !$0.albumTitle.isEmpty && $0.positionMs >= 0 && $0.positionMs <= 31536000000 && $0.durationMs >= 0 && $0.updatedAt >= 0 }),
              books.allSatisfy({ valid($0.key) && (0.5...4).contains($0.rate) && $0.done.allSatisfy { Int64($0) != nil } && $0.marks.allSatisfy { (0...31536000000).contains($0.position) } })
        else { throw CocoaError(.fileReadCorruptFile) }
        guard favorites.count <= 100_000, histories.count <= 100_000, books.count <= 100_000,
              Set(favorites.map(\.key)).count == favorites.count,
              Set(histories.map(\.key)).count == histories.count,
              Set(books.map(\.key)).count == books.count,
              favorites.allSatisfy({ $0.createdAt >= 0 && $0.title.count <= 10_000 }),
              histories.allSatisfy({ $0.chapterIdx >= 0 && $0.durationMs <= 31_536_000_000 }),
              books.allSatisfy({ ($0.introSeconds.map { (0...600).contains($0) } ?? true)
                  && ($0.outroSeconds.map { (0...600).contains($0) } ?? true) })
        else { throw CocoaError(.fileReadCorruptFile) }
        if let stats {
            let dicts = [stats.dailyMs, stats.hourlyMs, stats.bookMs, stats.bookDailyMs, stats.bookHourlyMs ?? [:]]
            func bounded(_ values: [String: Int64]) -> Bool {
                guard values.count <= 500_000 else { return false }
                var total: Int64 = 0
                for (key, value) in values {
                    guard key.count <= 300, value >= 0 else { return false }
                    let sum = total.addingReportingOverflow(value)
                    guard !sum.overflow, sum.partialValue <= 31_536_000_000_000 else { return false }
                    total = sum.partialValue
                }
                return true
            }
            guard stats.totalMs >= 0, stats.streakDays >= 0,
                  stats.totalMs <= 31_536_000_000_000,
                  dicts.allSatisfy(bounded),
                  (stats.hiddenBookKeys ?? []).allSatisfy({ $0.count <= 300 })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let avatar = profile?.avatarBase64 {
            guard avatar.count <= 2_000_000, let data = Data(base64Encoded: avatar), UIImage(data: data) != nil
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let preferences {
            guard preferences.themeMode.map({ (0...2).contains($0) }) ?? true,
                  preferences.rewindSeconds.map({ (0...300).contains($0) }) ?? true,
                  preferences.seekStep.map({ (1...300).contains($0) }) ?? true,
                  preferences.globalSpeed.map({ $0.isFinite && (0.5...4).contains($0) }) ?? true,
                  preferences.searchHistory.map({ $0.count <= 20 && $0.allSatisfy { $0.count <= 500 } }) ?? true
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let count = preferences?.autoDownloadCount {
            guard AutoDownloadSettings.allowedCounts.contains(count)
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    @discardableResult
    @MainActor func merge(_ context: ModelContext) throws -> String? {
        try validate()
        // Commit pre-existing edits first, so rollback only concerns this import.
        // Keep the live context: @Query and already-fetched history objects must
        // see imported values immediately rather than stale cached instances.
        try context.save()
        let previousAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        var committed = false
        defer {
            if !committed { context.rollback() }
            context.autosaveEnabled = previousAutosave
        }
        var seen = Set(try context.fetch(FetchDescriptor<FavoriteModel>()).map { $0.toAlbum().listeningKey })
        for f in favorites where !Self.retired(f.source) && seen.insert(f.key).inserted {
            context.insert(FavoriteModel(src: f.source, albumId: f.albumId, title: f.title, author: f.author, teller: f.teller, coverUrl: f.coverUrl, chapterCount: f.chapterCount, detailPath: f.detailPath, createdAt: f.createdAt))
        }
        var local = [String: HistoryModel]()
        for h in try context.fetch(FetchDescriptor<HistoryModel>()) { local[h.toAlbum().listeningKey] = h }
        for h in histories where !Self.retired(h.source) {
            if let item = local[h.key] {
                if item.updatedAt == h.updatedAt && h.hiddenFromHistory == true {
                    item.hiddenFromHistory = true
                }
                if item.updatedAt >= h.updatedAt { continue }
                item.hiddenFromHistory = h.hiddenFromHistory
                item.chapterIdx = h.chapterIdx
                item.chapterTitle = h.chapterTitle
                item.positionMs = h.positionMs
                item.durationMs = h.durationMs
                item.updatedAt = h.updatedAt
                item.detailPath = h.detailPath
                item.coverUrl = h.coverUrl
                item.albumTitle = h.albumTitle
            } else {
                let row = HistoryModel(src: h.source, albumId: h.albumId, albumTitle: h.albumTitle, coverUrl: h.coverUrl, chapterIdx: h.chapterIdx, chapterTitle: h.chapterTitle, positionMs: h.positionMs, durationMs: h.durationMs, detailPath: h.detailPath, updatedAt: h.updatedAt)
                row.hiddenFromHistory = h.hiddenFromHistory
                context.insert(row)
                local[h.key] = row
            }
        }
        do { try context.save() }
        catch { context.rollback(); throw error }
        committed = true
        var warning: String?
        let library = ListeningLibrary.shared
        let defaults = UserDefaults.standard
        for b in books where !Self.retired(b.key) {
            defaults.set(b.group, forKey: "group_"+b.key)
            defaults.set(b.pinned, forKey: "pin_"+b.key)
            let skipKey = b.key.replacingOccurrences(of: ":", with: "_")
            if let value = b.introSeconds { defaults.set(value, forKey: "skip_intro_" + skipKey) }
            if let value = b.outroSeconds { defaults.set(value, forKey: "skip_outro_" + skipKey) }
            // 旧备份倍速可达 0.5–4：校验仍接受旧区间（不整包拒绝），
            // 落库时钳制到现行 0.75–2.0。
            defaults.set(PlaybackManager.clampedSpeed(b.rate), forKey: "speed_"+b.key)
            library.setFinished(b.done.compactMap { Int64($0) }, key: b.key, value: true)
            var ids = Set(library.bookmarks(b.key).map(\.id))
            for mark in b.marks where ids.insert(mark.id).inserted { library.toggle(mark, in: b.key) }
        }
        // v2：统计逐键取较大值（重复导入同一备份不翻倍）；资料与偏好以备份为准。
        if let stats {
            func mergeDict(_ key: String, _ incoming: [String: Int64]) {
                var current = defaults.dictionary(forKey: key) as? [String: NSNumber] ?? [:]
                for (k, v) in incoming {
                    current[k] = NSNumber(value: max(current[k]?.int64Value ?? 0, v))
                }
                defaults.set(current, forKey: key)
            }
            defaults.set(max(defaults.integer(forKey: "listening_total_ms"), Int(stats.totalMs)),
                         forKey: "listening_total_ms")
            mergeDict("listening_daily_ms", stats.dailyMs)
            mergeDict("listening_hourly_ms", stats.hourlyMs)
            mergeDict("listening_book_ms", stats.bookMs)
            mergeDict("listening_book_daily_ms", stats.bookDailyMs)
            mergeDict("listening_book_hourly_ms", stats.bookHourlyMs ?? [:])
            if let hidden = stats.hiddenBookKeys {
                defaults.set(Array(Set(defaults.stringArray(forKey: "listening_book_hidden") ?? []).union(hidden)),
                             forKey: "listening_book_hidden")
            }
            var titles = defaults.dictionary(forKey: "listening_book_title") as? [String: String] ?? [:]
            for (k, v) in stats.bookTitles where titles[k] == nil { titles[k] = v }
            defaults.set(titles, forKey: "listening_book_title")
            if stats.streakDays > defaults.integer(forKey: "listening_streak_days") {
                defaults.set(stats.streakDays, forKey: "listening_streak_days")
                if let day = stats.lastListenDay { defaults.set(day, forKey: "listening_last_day") }
            }
        }
        if let profile {
            if let name = profile.name, !name.isEmpty { defaults.set(name, forKey: "profile_name") }
            if let signature = profile.signature, !signature.isEmpty {
                defaults.set(signature, forKey: ProfileSignature.storageKey)
            }
            if let avatar = profile.avatarBase64, let data = Data(base64Encoded: avatar) {
                if !ProfileAvatarStore.shared.save(imageData: data) {
                    warning = "书架、进度和设置已导入；头像保存失败，原头像保留，请释放存储空间后重试导入。"
                }
            }
        }
        if let preferences {
            if let v = preferences.searchHistory {
                for keyword in v.reversed() { SearchHistoryStore().add(keyword) }
            }
            if let v = preferences.discoverGrid { defaults.set(v, forKey: "discover_grid") }
            if let v = preferences.globalSpeed { defaults.set(PlaybackManager.clampedSpeed(v), forKey: "playback_speed") }
            if let v = preferences.themeMode { defaults.set(min(max(v, 0), 2), forKey: ThemeStore.storageKey) }
            if let v = preferences.shelfGrid { defaults.set(v, forKey: "shelf_grid") }
            if let v = preferences.shelfByName { defaults.set(v, forKey: "shelf_by_name") }
            if let v = preferences.autoRewind { defaults.set(v, forKey: "auto_rewind") }
            if let v = preferences.rewindSeconds { defaults.set(v, forKey: "rewind_seconds") }
            if let v = preferences.seekStep { defaults.set(v, forKey: "seek_step") }
            if let v = preferences.autoDownloadNext { defaults.set(v, forKey: AutoDownloadSettings.enabledKey) }
            if let v = preferences.autoDownloadCount { defaults.set(v, forKey: AutoDownloadSettings.countKey) }
        }
        library.revision += 1
        return warning
    }
}


/// 设置「数据备份」：导出单文件经系统分享保存，导入选文件校验后确认合并。
/// 备份含书架/进度/已听/书签/统计/头像签名/偏好，不含下载的音频文件。
struct DataBackupScreen: View {
    @Environment(\.modelContext) private var context
    @Environment(\.appContainer) private var container
    @State private var showingExport = false
    @State private var exportURL: URL?
    @State private var importing = false
    @State private var pending: LibraryArchive?
    @State private var message = ""
    private let limit = 8 * 1024 * 1024

    var body: some View {
        List {
            Section {
                Button {
                    prepareExport()
                    if exportURL != nil { showingExport = true }
                } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }
                Button {
                    importing = true
                } label: {
                    Label("导入备份", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("备份包含书架、收听进度、已听章节、书签、收听统计、头像签名与设置偏好，不包含已下载的音频文件。导入时保留较新的进度并合并书架与统计，重复导入不会翻倍。")
            }
            if !message.isEmpty {
                Section { Text(message).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .contentMargins(.bottom, 96, for: .scrollContent)
        .navigationTitle("数据备份")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingExport) {
            if let exportURL { IPAShareSheet(fileURL: exportURL) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: limit + 1) ?? Data()
                guard bytes.count <= limit else { throw CocoaError(.fileReadTooLarge) }
                let archive = try JSONDecoder().decode(LibraryArchive.self, from: bytes)
                try archive.validate()
                pending = archive
            } catch {
                message = "备份文件无法读取或格式不正确，现有数据未改动。"
            }
        }
        .alert("导入备份？", isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        )) {
            Button("取消", role: .cancel) { pending = nil }
            Button("导入") {
                guard let archive = pending else { return }
                pending = nil
                do {
                    let warning = try archive.merge(context)
                    container?.themeStore.setMode(UserDefaults.standard.integer(forKey: ThemeStore.storageKey))
                    message = warning ?? "导入完成，书架、进度与统计已合并。"
                    prepareExport()
                } catch {
                    message = "导入失败，现有数据未改动。"
                }
            }
        } message: {
            if let archive = pending {
                Text("备份含 \(archive.favorites.count) 本书架书籍、\(archive.histories.count) 条收听进度。导入将与现有数据合并（进度保留较新、统计取较大值），头像签名与设置偏好以备份为准。")
            }
        }
    }

    private func prepareExport() {
        do {
            container?.playbackManager.saveProgress()
            try PlaybackCheckpoint.restore(into: context)
            let archive = try LibraryArchive.snapshot(context)
            try archive.validate()
            let data = try JSONEncoder().encode(archive)
            guard data.count <= limit else {
                exportURL = nil
                message = "备份超过 8MB，尚未导出，原数据保留。"
                return
            }
            try JSONDecoder().decode(LibraryArchive.self, from: data).validate()
            let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("橘听备份-\(fmt.string(from: Date())).json")
            try data.write(to: url, options: .atomic)
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
            exportURL = url
        } catch {
            exportURL = nil
            message = "备份生成失败，请稍后重试。"
        }
    }
}
