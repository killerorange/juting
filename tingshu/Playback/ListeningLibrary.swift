import Foundation
import Observation

struct ListeningMark: Codable, Identifiable {
    let chapter: Int64
    let title: String
    let position: Int64
    var id: String { "\(chapter):\(position / 1000)" }
}

extension Album {
    var listeningKey: String { "\(source):\(albumId)" }
}

@Observable final class ListeningLibrary {
    static let shared = ListeningLibrary()
    private let defaults: UserDefaults
    private var heard: [String: Set<Int64>]
    var queue: [Album] = [] {
        didSet { defaults.set(try? JSONEncoder().encode(queue), forKey: "listening_queue") }
    }
    var revision = 0
    var keys: Set<String> { Set(heard.keys).union(marks.keys) }
    func enqueue(_ album: Album) {
        queue.removeAll { $0.listeningKey == album.listeningKey }
        queue.append(album)
    }
    func setFinished(_ ids: [Int64], key: String, value: Bool) {
        let before = heard[key] ?? []
        if value { heard[key, default: []].formUnion(ids) }
        else { heard[key, default: []].subtract(ids) }
        guard (heard[key] ?? []) != before else { return }
        defaults.set(try? JSONEncoder().encode(heard), forKey: "finished_chapters")
        revision += 1 // 书架/目录靠 revision 刷新已听数，标记变更必须发信号
    }
    static func resume(_ position: Int64, since: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), defaults: UserDefaults = .standard) -> Int64 {
        guard (defaults.object(forKey: "auto_rewind") as? Bool) != false, since > 0, now >= since else { return position }
        let elapsed = (now - since) / 1000
        guard elapsed >= 30 else { return position }
        let seconds = defaults.integer(forKey: "rewind_seconds")
        let amount = seconds > 0 ? seconds : elapsed < 300 ? 3 : elapsed < 1800 ? 10 : elapsed < 86400 ? 20 : 30
        return max(0, position - Int64(amount * 1000))
    }
    private var marks: [String: [ListeningMark]]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decoder = JSONDecoder()
        queue = (try? decoder.decode([Album].self, from: defaults.data(forKey: "listening_queue") ?? Data())) ?? []
        heard = (try? decoder.decode([String: Set<Int64>].self, from: defaults.data(forKey: "finished_chapters") ?? Data())) ?? [:]
        marks = (try? decoder.decode([String: [ListeningMark]].self, from: defaults.data(forKey: "listening_marks") ?? Data())) ?? [:]
    }

    func completed(_ key: String) -> Set<Int64> { heard[key] ?? [] }

    /// 橘听资料卡：全部书籍已听完集数合计。
    var totalFinishedCount: Int { heard.values.reduce(0) { $0 + $1.count } }

    /// 橘听收听统计：单书已听完集数与有记录的书 key。
    func finishedCount(for key: String) -> Int { heard[key]?.count ?? 0 }
    var heardKeys: Set<String> { Set(heard.keys.filter { !(heard[$0]?.isEmpty ?? true) }) }
    func bookmarks(_ key: String) -> [ListeningMark] { marks[key] ?? [] }

    func finish(_ chapter: Int64, in key: String) {
        guard heard[key, default: []].insert(chapter).inserted else { return }
        defaults.set(try? JSONEncoder().encode(heard), forKey: "finished_chapters")
        revision += 1 // 同 setFinished：自然播完后书架/目录即时更新，不等重启
    }

    func clear(_ key: String) {
        guard heard.removeValue(forKey: key) != nil else { return }
        defaults.set(try? JSONEncoder().encode(heard), forKey: "finished_chapters")
        revision += 1
    }

    /// 只用于当前进程，区分清空前的播放回调与之后的新收听。
    @ObservationIgnored private(set) var historyClearedAt: ContinuousClock.Instant?

    func clearHistory(keeping shelf: Set<String>) {
        historyClearedAt = .now
        let kept = heard.filter { shelf.contains($0.key) }
        guard kept != heard else { return }
        heard = kept
        defaults.set(try? JSONEncoder().encode(heard), forKey: "finished_chapters")
        revision += 1
    }

    func toggle(_ mark: ListeningMark, in key: String) {
        if let index = marks[key]?.firstIndex(where: { $0.id == mark.id }) {
            marks[key]?.remove(at: index)
        } else {
            marks[key, default: []].insert(mark, at: 0)
        }
        defaults.set(try? JSONEncoder().encode(marks), forKey: "listening_marks")
    }

    static func rate(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    /// 优先核对原生章号与标题。跨端章号基数不同时仅接受唯一标题。
    static func verifiedPosition(in list: [Chapter], index: Int, title: String) -> Int? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let matches = list.indices.filter { list[$0].title.trimmingCharacters(in: .whitespacesAndNewlines) == name }
        if matches.count == 1 { return matches[0] }
        let exact = matches.filter { list[$0].index == index }
        return exact.count == 1 ? exact[0] : nil
    }

    static func matches(_ chapters: [Chapter], query: String) -> [Int] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return Array(chapters.indices) }
        if let n = Int(text) { return n > 0 && n <= chapters.count ? [n - 1] : [] }
        return chapters.indices.filter { chapters[$0].title.localizedCaseInsensitiveContains(text) }
    }
}
