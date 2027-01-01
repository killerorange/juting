import Foundation

/// 榜单 / 搜索发现数据（纯本地，无音源接口依赖）。
enum RecommendationService {

    /// 候选书（统一收藏与历史的展示载体）
    struct Candidate: Equatable, Sendable {
        let src: String
        let albumId: Int64
        let title: String
        let author: String?
        let teller: String?
        let category: String?
        let coverUrl: String?
        let playCount: Int?

        var id: String { "\(src)_\(albumId)" }

        func toAlbum() -> Album {
            Album(albumId: albumId, title: title, author: author, teller: teller,
                  coverUrl: coverUrl, intro: nil, category: category, categoryId: nil,
                  type: nil, typeId: nil, status: nil, chapterCount: nil,
                  updatedAt: nil, playCount: playCount.map { Int64($0) },
                  available: nil, source: src, detailPath: nil)
        }
    }

    /// 热播榜：按 playCount 降序取前 limit；playCount 缺失视为 0。
    static func hotRank(_ candidates: [Candidate], limit: Int = 10) -> [Candidate] {
        Array(candidates
            .sorted { ($0.playCount ?? 0) > ($1.playCount ?? 0) }
            .prefix(limit))
    }

    /// 搜索空态热搜词：从候选标题里取出现频次最高的 category 作为引导词。
    static func hotKeywords(_ candidates: [Candidate], limit: Int = 6) -> [String] {
        var freq: [String: Int] = [:]
        for c in candidates {
            guard let cat = c.category, !cat.isEmpty else { continue }
            freq[cat, default: 0] += 1
        }
        return freq.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(limit).map { $0.key }
    }

    /// 搜索空态默认发现词（无数据时兜底，双端同清单）。
    static let defaultDiscoveryKeywords: [String] = [
        "有声小说", "评书", "广播剧", "悬疑推理", "玄幻仙侠", "名著悦读"
    ]

    // MARK: - v2.0.12 热播 Tab 四榜单

    /// 榜单分类（本地枚举，顺序 = UI 顺序，双端必须一致）。
    enum RankTab: String, CaseIterable, Identifiable, Sendable {
        case hot = "hot"        // 热播榜：听友FM hot（服务端按播放量排序）
        case rising = "new"     // 上升榜：听友FM new（服务端按最新上架排序）
        case finished = "finished" // 完本榜：hot + 本地 status==0 过滤
        case serial = "serial"  // 追更榜：听友FM serial（服务端连载榜）

        var id: String { rawValue }

        var title: String {
            switch self {
            case .hot: return "热播榜"
            case .rising: return "上升榜"
            case .finished: return "完本榜"
            case .serial: return "追更榜"
            }
        }

        /// 实际请求的听友FM section。完本榜复用 hot 后本地过滤（实测 hot 前 90 条约 64 本完本，样本充足）。
        var section: String {
            switch self {
            case .finished: return "hot"
            default: return rawValue
            }
        }

        /// 是否需要在本地过滤「已完结」（status==0，filters 接口实测 0=已完结 / 1=连载中）。
        var filtersFinished: Bool { self == .finished }
    }

    /// 完本榜过滤：保留 status==0（已完结），status 缺失视为非完本不展示。
    static func finishedOnly(_ albums: [Album]) -> [Album] {
        albums.filter { $0.status == 0 }
    }
}
