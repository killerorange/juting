import SwiftUI
import UIKit
import SwiftData

/// 发现页（build 22 · 对齐安卓 v1.3.3；v1.4.1 音源整合改造）：
/// 浏览区支持音源选择（听友FM 主源 + B站 + 59听书网，后两者受「我的→音源管理」开关控制），
/// 选中音源后分类 chips 与书籍列表切换为该源数据；点书经 NavigationLink 直达
/// AlbumScreen（章节即载、点章即播），无任何导入/预览中间页。
/// 「哪些源参与搜索」仍由「我的→音源管理」开关控制（AggregateSearcher）。
/// build 48 · 需求 2：分类折叠面板已删——横向分类标签栏常驻（音源切换联动）。
/// 橘听：浏览态与搜索态分开。浏览态 = 一级分段（榜单/评书/小说）+ 二级分类条 + 网格；
/// 点搜索框进入搜索态（历史/热门/结果 + 取消），浏览层隐藏但保留状态。
/// 搜索框：聚合全部启用音源（AggregateSearcher，与搜索页同一套逻辑）。
struct DiscoverScreen: View {
    /// 橘听底栏结构：发现栏只浏览（分段+分类+网格，无搜索框）；
    /// 右侧搜索圆圈进独立搜索页（历史/大家都在听/结果），两态彻底分开。
    enum Mode { case discover, search }
    var mode: Mode = .discover
    /// v1.3.0 听书页分段内嵌（仅发现模式）：标题/导航由听书页统一提供。
    var embedded = false
    @Environment(\.appContainer) private var appContainer
    @State private var viewModel = DiscoverViewModel()
    /// v2.5.6：默认音源改 B站，分类落其「热门推荐」（hot）。
    @State private var selectedCategoryId = "recommend"
    /// v2.4.7 · 三段式：一级分段 id（榜单/评书/小说…），切换时二级 chip 与列表同步刷新。
    @State private var selectedGroupId = "rank"
    /// 橘听：每个一级分段记住上次选中的二级分类（key = 段 id），来回切换不丢。
    @State private var lastCategoryByGroup: [String: String] = [:]
    /// 原生搜索框聚焦态（.searchFocused 绑定）。只写不读，
    /// 焦点翻转不驱动页面结构变化，点结果行时结构不变。
    @FocusState private var searchFieldFocused: Bool
    /// 首次进搜索 Tab 自动聚焦一次；之后点圆圈/取消的形变与聚焦全交系统，
    /// 从详情返回不重复弹键盘。
    @State private var didAutoFocusSearch = false
    @State private var keyword = ""
    @Query private var favorites: [FavoriteModel]
    @Query private var listened: [HistoryModel]
    @State private var searchRevision = UUID()
    @State private var submitted = ""
    @State private var lastOpenedGroup: String?
    @State private var lastOpenedEdition: String?
    @State private var openedOrder: [String: Int] = [:]
    private func retrySources() {
        guard let container = appContainer, !isSearching else { return }
        let revision = searchRevision
        let searcher = AggregateSearcher(searcher: container.sourceRouter, enabledStore: container.sourceEnabledStore)
        let targets = searcher.enabledSources.filter { failedSources.contains(SourceRegistry.displayName(src: $0)) }
        let text = submitted
        isSearching = true
        Task { @MainActor in
            let outcome = await searcher.search(keyword: text, limitingTo: Set(targets),
                                                timeout: Self.searchTimeout)
            guard revision == searchRevision else { return }
            appendSearchResults(outcome.albums)
            searchHasMore = searchHasMore || outcome.hasMore
            failedSources = outcome.failedSourceNames
            isSearching = false
        }
    }
    @State private var searchResults: [Album] = []
    /// 橘听搜索分页：听友接口每页 10 条，滑到底自动加载下一页。
    @State private var searchPage = 1
    @State private var searchHasMore = false
    @State private var isLoadingMoreSearch = false
    @State private var searchLoadMoreFailed = false
    @State private var isSearching = false
    @State private var searchError: String?
    /// build 21 · 反馈 5（Bug C）：逐源容错搜索——失败源收集并如实提示，不拖垮整体
    @State private var failedSources: [String] = []
    /// 橘听单源搜索的超时。3 秒护栏是多源时代为了不让慢源拖住其他源；
    /// 现在只有听友，按接口层「10 秒超时 + 换线重试一次」放宽。
    private static let searchTimeout: Duration = .seconds(22)
    /// 搜索页底部留白：迷你播放条在搜索 Tab 隐藏，只需避开底部原生
    /// 搜索框（约 50 高 + 间距），末行不被搜索框挡即可。
    private static let searchBottomInset: CGFloat = 72

    /// build 21 · 反馈 7：发现页搜索框同步写入搜索历史
    private let historyStore = SearchHistoryStore()
    /// v1.4.3 · 需求 2：搜索历史展示（build 41 · 反馈 ① 收焦方式重构）：
    /// 此前由 FocusState 驱动——但 FocusState 状态翻转收焦会触发全 body 重渲染，
    /// 键盘弹起时点书行，「移除条件视图 + List 布局同帧扰动」会丢弃进行中的
    /// NavigationLink 行激活（四轮手势挂点修复无效的真根因，搜索页用 UIKit
    /// resignFirstResponder 零重渲染所以从未出问题）。build 41 删除 FocusState，
    /// 显隐改为 keyword 驱动：keyword 为空且非搜索结果态显示历史，输入中或
    /// 提交搜索（searchResultsContent 占位）即隐藏。
    /// build 27：发现页搜索历史展示（页内变更即时刷新；形态参考 SearchScreen.historySection）
    @State private var history: [String] = []
    /// build 41 · 反馈 ①：删除 FocusState——收焦统一走 UIKit resignFirstResponder
    ///（零重渲染，不打断进行中的 NavigationLink 行激活）。历史区块显隐改由
    /// keyword 驱动（见 history 声明处注释）。
    /// 浏览区当前音源（听友FM / B站 / 悦听），v2.5.6 默认 B站（站点数据实时变化）
    @State private var browseSource = SourceRegistry.TINGYOU // 橘听：锁定听友

    let onOpenAlbum: (Int64) -> Void
    let onOpenPlayer: () -> Void

    /// 浏览区可选音源——听友FM（主源，始终在列）+
    /// B站 / 悦听（「我的→音源管理」开关关闭时不出现在选择器中，默认开）。
    /// v2.0.4：补入悦听——v2.0.2 已接通其分类/搜索/播放链路，但本下拉列表
    /// 长期遗漏该源，导致发现页无法切换到悦听分类。
    private var browseSources: [(id: String, name: String)] {
        // v2.1.3：从 SourceRegistry.discoverSources 统一派生——新增音源只需
        // 在注册表登记一次，发现页下拉自动可选，杜绝逐源手写遗漏（蜻蜓FM 教训）。
        // 主源听友FM 始终在列；其余受「我的→音源管理」开关控制。
        // v2.2.6：派生后经 visibleDiscoverSources 按启动授权快照过滤（旧守卫保留字面串）。
        // SourceRegistry.discoverSources.compactMap → visibleDiscoverSources.compactMap
        SourceRegistry.visibleDiscoverSources.compactMap { src in
            let enabled = src == SourceRegistry.TINGYOU ||
                (appContainer?.sourceEnabledStore.isEnabled(src) ?? true)
            guard enabled else { return nil }
            return (src, SourceRegistry.displayName(src: src))
        }
    }

    /// 当前浏览音源显示名（源被开关下线后仍能显示原名，回落由 onAppear 处理）
    private var browseSourceName: String {
        browseSources.first(where: { $0.id == browseSource })?.name
            ?? SourceRegistry.displayName(src: browseSource)
    }

    /// v2.4.7 · 三段式：当前音源的分段清单，默认取第一段。
    private var groups: [DiscoverGroup] {
        DiscoverCatalog.groups(for: browseSource)
    }

    private var selectedGroup: DiscoverGroup? {
        groups.first(where: { $0.id == selectedGroupId }) ?? groups.first
    }

    /// 当前段的二级分类清单（原始分类结构）
    private var categories: [DiscoverCategory] {
        selectedGroup?.categories ?? []
    }

    private var selectedCategory: DiscoverCategory? {
        categories.first(where: { $0.id == selectedCategoryId })
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
            VStack(spacing: 0) {
                if mode == .search {
                    searchContent
                } else {
                    libraryContent
                }
            }
            // 橘听：搜索 Tab 用原生 .searchable（照橘读 ShelfSearchView），
            // iOS 26 点底栏搜索圆圈时圆圈形变成底部搜索框、取消缩回圆圈，
            // 都是系统动画；placement 不写死，默认在搜索 Tab 落底栏才有形变。
            .modifier(NativeSearchModifier(
                enabled: mode == .search,
                keyword: $keyword,
                focused: $searchFieldFocused,
                onSubmit: { performSearch() }
            ))
            // 原生清除钮（或删空关键词）→ 清结果回历史/大家都在听，
            // 与旧自绘搜索框的 × 行为一致。
            .onChange(of: keyword) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespaces).isEmpty,
                   !submitted.isEmpty {
                    resetSearch()
                }
            }
            .navigationDestination(for: EditionGroup.self) { group in
                Group {
                    if group.books.count > 1 {
                        editionList(group.books)
                    } else {
                        AlbumScreen(album: group.first)
                    }
                }
                .onAppear {
                    // 原始搜索列表保留在导航栈中。后到的书追加到列表末尾。
                    lastOpenedGroup = group.id
                    let visible = EditionGroup.results(searchResults, matching: submitted, preserving: openedOrder)
                    openedOrder = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element.id, $0.offset) })
                }
            }
            // 搜索页保留原生顶栏小标题（照橘读），.searchable 才有完整挂载环境；
            // 发现页左上角大标题（照橘读书架），下方接 segmented/分类胶囊。
            .modifier(EmbeddedTitleModifier(
                embedded: embedded,
                title: mode == .search ? "搜索" : "发现",
                large: mode != .search))
            .onAppear {
                history = historyStore.all
                if mode == .search {
                    if !didAutoFocusSearch {
                        didAutoFocusSearch = true
                        searchFieldFocused = true
                    }
                } else {
                    syncSources()
                }
            }
        // v1.4.2 · 悦听安全验证迁移 → build 45 · 反馈 3：悦听（ytysxs）全链摘除——
        // verifyHint / verify sheet / AntibotException 闭环整体删除
        //（不再有反爬验证源，存量悦听书播放走 describePlaybackError 提示）。
    }

    // MARK: - 搜索栏与搜索态

    /// 清掉关键词与结果；不改变是否处于搜索态。
    private func resetSearch() {
        searchRevision = UUID()
        keyword = ""
        submitted = ""
        searchResults = []
        searchPage = 1
        searchHasMore = false
        isLoadingMoreSearch = false
        searchLoadMoreFailed = false
        searchError = nil
        failedSources = []
        isSearching = false
        lastOpenedGroup = nil
        lastOpenedEdition = nil
        openedOrder = [:]
    }

    /// 搜索态三种内容：未输入 → 历史 + 热门；与已提交词一致 → 结果；
    /// 正在改词 → 匹配的历史建议。
    @ViewBuilder
    private var searchContent: some View {
        let typed = keyword.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty && typed == submitted {
            VStack(spacing: 0) {
                searchResultsContent
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if typed.isEmpty {
                        historySection
                        hotSection
                    } else {
                        suggestionSection(typed)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
                .padding(.bottom, Self.searchBottomInset)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("大家都在听")
                .font(.subheadline.bold())
            FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(RecommendationService.defaultDiscoveryKeywords, id: \.self) { kw in
                    Button {
                        keyword = kw
                        performSearch()
                    } label: {
                        Text(kw)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color(.systemGray5)))
                    }
                    .buttonStyle(.pressable)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal)
    }

    private func suggestionSection(_ typed: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach([typed] + historyStore.matching(typed).filter { $0 != typed }, id: \.self) { kw in
                Button {
                    keyword = kw
                    performSearch()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        Text(kw == typed ? "搜索「\(kw)」" : kw)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
            }
        }
        .padding(.horizontal)
    }

    /// 「最近搜索」区块（build 36 · 反馈 3 返修）：条目改为不滚动的自适应换行
    /// 胶囊 chip 流式排布（LazyVGrid adaptive，一行放不下自动折到下一行）——
    /// 点 chip 主体直接填入并搜索、尾部 xmark 单条删除、一键清空保留；
    /// 交互不变，仅纵向列表 → 多行自适应排布。
    @ViewBuilder
    private var historySection: some View {
        if !history.isEmpty {
            // build 44 · 反馈 4（历史搜索「依旧被截断」）→ build 45 · 反馈 2 返修：
            // b44 把 chip 文字改成 fixedSize(horizontal: false, vertical: true)
            //（允许宽度任意压缩）+ 去 lineLimit——LazyVGrid adaptive(minimum: 44)
            // 顺势把 chip 压到 44pt 单字宽，逐字竖排、模糊不可读（真机 b44 截图，
            // b44 自引入回归）。
            // build 45 修复：对齐 SearchScreen.historySection 的既有线上形态
            //（build 36 以来无截断/无竖排投诉）：Text lineLimit(1) + chip 整体
            // .fixedSize()——chip 报告完整固有宽度（长词单行完整显示不截断，
            // b44 反馈 4 的诉求保留），grid 列宽自适应、一行放不下整颗 chip
            // 折到下一行（多行流式排布，b44 反馈 4 的另一半诉求保留）。
            // build 48 · 需求 1（历史搜索全面显示）：删除 b47 的「≤8 条自然高度
            // / >8 条 ScrollView 160pt 限高」截断分支——历史条目无论多少一律
            // 全量换行显示（chip 流式排布自增高，不截断、不出现内嵌滚动）。
            historyList
        }
    }

    /// 历史区内容（标题行 + chip 流式网格）——build 47 从 ScrollView 拆出、
    /// build 48 起为全量渲染的唯一实现（截断分支已删）。
    private var historyList: some View {
        // build 44 · 反馈 4（历史搜索「依旧被截断」）→ build 45 · 反馈 2 返修：
        // b44 把 chip 文字改成 fixedSize(horizontal: false, vertical: true)
        //（允许宽度任意压缩）+ 去 lineLimit——LazyVGrid adaptive(minimum: 44)
        // 顺势把 chip 压到 44pt 单字宽，逐字竖排、模糊不可读（真机 b44 截图，
        // b44 自引入回归）。
        // build 45 修复：对齐 SearchScreen.historySection 的既有线上形态
        //（build 36 以来无截断/无竖排投诉）：Text lineLimit(1) + chip 整体
        // .fixedSize()——chip 报告完整固有宽度（长词单行完整显示不截断，
        // b44 反馈 4 的诉求保留），grid 列宽自适应、一行放不下整颗 chip
        // 折到下一行（多行流式排布，b44 反馈 4 的另一半诉求保留）。
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近搜索")
                    .font(.subheadline.bold())
                Spacer()
                Button("清空") {
                    historyStore.clear()
                    history = []
                }
                .font(.caption)
            }
            // build 49 · 问题 2（历史搜索词条重叠）：LazyVGrid adaptive 等宽列
            // → FlowLayout 流式布局。根因：adaptive 列宽按「可用宽 ÷ (44+8)」
            // 等宽切列（~53pt/列），chip 带 .fixedSize() 报告完整固有宽度
            //（「凡人修仙传」~130pt），超出列宽即以列锚点溢出渲染——相邻列
            // chip 横向叠压（真机取证：两颗词条叠进同一胶囊、只露一个删除钮）。
            // FlowLayout 逐 chip 按固有宽度累进放置，折行由累进坐标唯一决定，
            // 数学上不可能重叠；水平 8 / 垂直 6 对齐原 LazyVGrid 的列距行距。
            // chip 自身形态（lineLimit(1) + 整体 .fixedSize() 横排）不变——
            // b44 竖排回归防线（Build45FeedbackTests 守卫）继续生效。
            FlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(history, id: \.self) { kw in
                    // chip 主体点选 = 填入并直接搜索；尾部 xmark 独立按钮 = 单条删除
                    HStack(spacing: 4) {
                        Button {
                            keyword = kw
                            performSearch()
                        } label: {
                            Text(kw)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.pressable)
                        Button {
                            historyStore.remove(kw)
                            history = historyStore.all
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color(.systemGray3))
                                .font(.caption)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color(.systemGray5)))
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal)
        // build 47：纵向 padding 4——历史区与搜索栏之间、历史区与书库分类栏
        // 之间各 4pt，合计 8pt ≤16pt（标准列表分区级间距）。
        .padding(.vertical, 4)
    }

    /// v1.4.1：按所选音源加载——听友FM 走 rank 榜单（沿用 DiscoverViewModel.tingyouRank）；
    /// B站 / 59听书网走分类路由（LoadTarget.category → SourceRouter.discoverCategory），
    /// 两源共用现有的翻页 / 加载更多 / 失败重试机制。
    private func loadCurrent() async {
        // v2.5.5：悦听「推荐」为 hot 伪分类（热度索引），不属于任何 DiscoverGroup，
        // 直通 category 路由；其余源沿用 selectedCategory。
        if browseSource == SourceRegistry.YTYSXS && selectedCategoryId == "hot" {
            await viewModel.load(target: .category(src: browseSource, categoryId: "hot"))
            return
        }
        guard let cat = selectedCategory else { return }
        // v2.4.7：统一走 category 路由——SourceRouter 对听友 c 编码走 category 真分类、
        // 榜单 section 走 rank；其余源按各自路由。段切换与主按钮共用此入口。
        await viewModel.load(target: .category(src: browseSource, categoryId: cat.id))
    }

    /// v1.4.1：切换浏览音源——分类重置为该源第一个，列表重新加载；
    /// build 48 · 需求 2：折叠面板删除后无需收起动作，categories 计算
    /// 属性随 browseSource 变化自动刷新标签栏。
    private func syncSources(reload: Bool = false) {
        let sources = browseSources
        guard let first = sources.first else { return }
        switchBrowseSource(sources.contains { $0.id == browseSource } ? browseSource : first.id, reload: reload)
    }

    private func switchBrowseSource(_ src: String, reload: Bool = false) {
        guard reload || src != browseSource else { return }
        // v2.5.8：每次切到 B站音源换一组热门大IP混排
        if src == SourceRegistry.BILI { BiliHotIPs.rotate() }
        browseSource = src
        lastCategoryByGroup = [:]
        selectedCategoryId = DiscoverCatalog.categories(for: src).first?.id ?? ""
        // v2.4.7：切源重置到第一段的第一项（categories 展平首项即第一段首项）。
        selectedGroupId = DiscoverCatalog.groups(for: src).first?.id ?? ""
        // v2.5.5：悦听默认落「推荐」热度榜（hot 伪分类）。
        if src == SourceRegistry.YTYSXS {
            selectedCategoryId = "hot"
            selectedGroupId = "hot"
        }
        Task { await loadCurrent() }
    }

    /// v2.5.4：首屏加载完成后预热其余已启用音源的首个分类首页，
    /// 用户切换音源时命中内存缓存，避免「点一下转半天」。
    private func prewarmBrowseSources() async {
        let targets = browseSources.compactMap { src -> DiscoverViewModel.LoadTarget? in
            guard src.id != browseSource else { return nil }
            if src.id == SourceRegistry.YTYSXS {
                return .category(src: src.id, categoryId: "hot")
            }
            guard let cat = DiscoverCatalog.categories(for: src.id).first else { return nil }
            return .category(src: src.id, categoryId: cat.id)
        }
        guard !targets.isEmpty else { return }
        await viewModel.prewarm(targets: targets)
    }

    @ViewBuilder
    private var failedSourceFooter: some View {
        if isSearching {
            ProgressView().frame(maxWidth: .infinity)
        } else if !failedSources.isEmpty {
            HStack {
                Text("\(failedSources.joined(separator: "、"))暂不可用")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("重试") { retrySources() }.buttonStyle(.borderless)
            }
            .frame(minHeight: 44)
        }
    }

    /// 搜索结果尾部：有下一页时出现即自动加载；失败给重试；到底给一句轻提示。
    @ViewBuilder
    private var searchLoadMoreFooter: some View {
        if searchLoadMoreFailed {
            HStack(spacing: 8) {
                Text("加载更多失败").font(.caption).foregroundStyle(.secondary)
                Button("重试") { loadMoreSearch() }.font(.caption)
            }
            .frame(maxWidth: .infinity)
            .listRowSeparator(.hidden)
        } else if searchHasMore {
            ProgressView()
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
                // task(id:) 而非 onAppear：首搜未结束时 footer 先出现，
                // onAppear 会被 guard 吞掉且不再触发；状态变化时重跑。
                .task(id: "\(searchPage)-\(searchHasMore)-\(isSearching)") { loadMoreSearch() }
        } else if searchPage > 1 {
            Text("没有更多了")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
        }
    }

    /// 追加一页结果并按源+专辑 id 去重（接口翻页偶有重叠）。
    private func appendSearchResults(_ albums: [Album]) {
        var existing = Set(searchResults.map { "\($0.source)|\($0.albumId)" })
        searchResults.append(contentsOf: albums.filter {
            existing.insert("\($0.source)|\($0.albumId)").inserted
        })
    }

    /// 加载搜索下一页：换词/取消时 searchRevision 变化，旧页结果直接丢弃；
    /// 失败不推进页码，尾部重试仍请求同一页。
    private func loadMoreSearch() {
        guard searchHasMore, !isSearching, !isLoadingMoreSearch,
              let container = appContainer else { return }
        let revision = searchRevision
        let kw = submitted
        let nextPage = searchPage + 1
        isLoadingMoreSearch = true
        searchLoadMoreFailed = false
        Task { @MainActor in
            let searcher = AggregateSearcher(
                searcher: container.sourceRouter,
                enabledStore: container.sourceEnabledStore)
            let outcome = await searcher.search(keyword: kw, page: nextPage,
                                                timeout: Self.searchTimeout)
            guard revision == searchRevision else { return }
            isLoadingMoreSearch = false
            appendSearchResults(outcome.albums)
            // 任一源失败都不推进页码：重试同一页，去重保证不重复上屏。
            if !outcome.failedSourceNames.isEmpty {
                searchLoadMoreFailed = true
                failedSources = outcome.failedSourceNames
                return
            }
            searchPage = nextPage
            searchHasMore = outcome.hasMore
            failedSources = outcome.failedSourceNames
        }
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        if isSearching && searchResults.isEmpty {
            Spacer()
            ProgressView()
            Spacer()
        } else if let error = searchError, searchResults.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Text("暂时无法搜索").font(.headline)
                Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("重新搜索") { performSearch() }.buttonStyle(.bordered)
            }
            .padding(.horizontal)
            Spacer()
        } else if searchResults.isEmpty {
            Spacer()
            Text("没有找到「\(submitted)」相关的有声书").foregroundStyle(.secondary)
            Spacer()
            failedSourceFooter.padding(.horizontal).padding(.bottom, Self.searchBottomInset)
        } else {
            let groups = EditionGroup.results(searchResults, matching: submitted, preserving: openedOrder)
            List {
                ForEach(Array(groups.enumerated()), id: \.element.id) { idx, group in
                    NavigationLink(value: group) {
                        resultLabel(group.first, versions: group.books.count)
                    }
                    .accessibilityIdentifier("discover_search_row_\(idx)")
                    .listRowBackground(selectionBackground(lastOpenedGroup == group.id))
                }
                failedSourceFooter
                searchLoadMoreFooter
            }
            .id(searchRevision)
            .listStyle(.plain)
            .contentMargins(.bottom, Self.searchBottomInset, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private func selectionBackground(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(selected ? Color.accentColor.opacity(0.08) : Color.clear)
            .padding(.horizontal, 8)
    }

    private func editionList(_ books: [Album]) -> some View {
        List(books, id: \.listeningKey) { book in
            NavigationLink {
                AlbumScreen(album: book)
                    .onAppear { lastOpenedEdition = book.listeningKey }
            } label: {
                resultLabel(book)
            }
            .accessibilityIdentifier("discover_edition_\(book.listeningKey)")
            .listRowBackground(selectionBackground(lastOpenedEdition == book.listeningKey))
        }
        .listStyle(.plain)
        .contentMargins(.bottom, Self.searchBottomInset, for: .scrollContent)
        .navigationTitle("选择版本")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func resultLabel(_ book: Album, versions: Int = 1) -> some View {
        DiscoverResultLabel(
            book: book,
            versions: versions,
            favorite: favorites.contains { $0.src == book.source && $0.albumId == book.albumId },
            listened: listened.contains { $0.src == book.source && $0.albumId == book.albumId }
        )
    }

    /// 一级分段（榜单 / 评书 / 小说）与二级分类的选择入口。
    /// 两层是「先选类、再选项」，任意时刻只有一个分类生效。
    private var categoryBar: some View {
        VStack(spacing: 10) {
            Picker("分类", selection: Binding(
                get: { selectedGroup?.id ?? "" },
                set: { selectGroup($0) }
            )) {
                ForEach(groups) { group in
                    Text(group.name).tag(group.id)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(categories) { cat in
                        categoryChip(cat)
                    }
                }
                .padding(.horizontal)
            }
            // 换分段时二级条回到最左
            .id(selectedGroupId)
        }
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    private func categoryChip(_ cat: DiscoverCategory) -> some View {
        let selected = cat.id == selectedCategoryId
        return Button {
            guard !selected else { return }
            selectedCategoryId = cat.id
            lastCategoryByGroup[selectedGroupId] = cat.id
            Task { await loadCurrent() }
        } label: {
            Text(cat.name)
                .font(.subheadline)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(selected ? Color.accentColor : Color(.systemGray6)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectGroup(_ id: String) {
        guard id != selectedGroupId, let group = groups.first(where: { $0.id == id }) else { return }
        selectedGroupId = id
        selectedCategoryId = lastCategoryByGroup[id] ?? group.categories.first?.id ?? ""
        Task { await loadCurrent() }
    }

    @ViewBuilder
    private var libraryContent: some View {
        VStack(spacing: 0) {
            categoryBar

            if let error = viewModel.loadError, viewModel.albums.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { Task { await loadCurrent() } }
                    Spacer()
                }
                // build 45 · 反馈 4：b43 的加载错误占位区收焦挂载已删除——
                // 全局 window 级 recognizer 兜底（sim 删除后「重试」Button 照常）。
            } else if viewModel.albums.isEmpty
                        && (viewModel.isLoading || !viewModel.hasLoadedOnce) {
                // 首屏骨架：数据/缓存还没到时先占位网格，
                // 点进发现立刻有版式，不卡白屏等网络。
                ScrollView {
                    BookGrid {
                        ForEach(0..<12, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 5) {
                                Color(.systemGray5)
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(.systemGray5))
                                    .frame(height: 14)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(.systemGray6))
                                    .frame(width: 64, height: 11)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 96)
                }
                .scrollDisabled(true)
            } else {
                ScrollView {
                    BookGrid {
                    // build 42 · 任务一：行 identifier 供 DiscoverNavigationUITests
                    // 真实点击复现「点书不导航」——冷启动场景（用例 A）即点击
                    // discover_album_row_0，断言 AlbumScreen 推入。
                    ForEach(Array(viewModel.albums.enumerated()), id: \.element.id) { idx, album in
                        NavigationLink {
                            AlbumScreen(album: album)
                        } label: {
                            BookTile(book: album).equatable()
                        }.buttonStyle(.plain)
                        .accessibilityIdentifier("discover_album_row_\(idx)")
                        // 橘听分页修复：靠 LazyVGrid 末尾条目出现触发加载更多。
                        // 原 footer ProgressView.onAppear 在 ScrollView 里时机不可靠
                        // （首屏即触发被 isLoading guard 吞掉、滑到底不再触发），
                        // 表现为第 1 页到底就停。提前 6 本预加载，滚动不断档。
                        .onAppear {
                            if idx >= viewModel.albums.count - 6 {
                                Task { await viewModel.loadMore() }
                            }
                        }
                    }
                    }.padding(.horizontal).padding(.bottom, 96)
                    if viewModel.loadMoreFailed {
                        // build 24（存量 P2）：加载更多失败的轻量反馈——不弹窗打断，
                        // 列表尾部一行提示 + 重试入口（成功后回到自动加载态）
                        HStack(spacing: 8) {
                            Text("加载更多失败").font(.caption).foregroundStyle(.secondary)
                            Button("重试") { Task { await viewModel.loadMore() } }
                                .font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    } else if viewModel.hasMore {
                        // 仅作加载指示，触发靠网格末尾条目 onAppear（见上）。
                        ProgressView()
                            .padding(.vertical, 8)
                    } else if !viewModel.albums.isEmpty {
                        Text("没有更多了")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                }
                // 换分类时网格回到顶部
                .id(selectedCategoryId)
                // v2.4.2：下拉刷新——用户可主动更新榜单，不必等启动静默刷新。
                .refreshable { await loadCurrent() }
                .scrollDismissesKeyboard(.immediately)
                // build 41：List 本体不挂手势——收焦统一由内容区外层容器级
                // simultaneousGesture 处理（同 searchResultsContent）。
            }
        }
        .task {
            if let container = appContainer {
                viewModel.attach(apiClient: container.apiClient,
                                 sourceRouter: container.sourceRouter)
            }
            // v2.1.3：改用非结构化 Task 发起首屏加载——SwiftUI `.task` 在冷启动
            // 视图重渲染/切 Tab 时会取消其结构化 Task，连带 URLSession 请求抛
            // URLError.cancelled(-999)，UI 显示「加载失败：cancelled」须手动重试。
            // 非结构化 Task 不继承父取消，配合 ViewModel 的 cancelled 重试兜底。
            Task {
                if viewModel.albums.isEmpty || viewModel.loadError != nil {
                    await loadCurrent()
                }
                await prewarmBrowseSources()
            }
        }
    }

    /// build 41 · 收焦实现（build 43 沿用）：UIKit resignFirstResponder 零重渲染。
    /// build 45 · 反馈 4：五处局部挂载全删后已无调用点，方法一并移除——
    /// 全局收焦走 GlobalKeyboardDismiss（window 级 endEditing）。

    /// build 22 · 对齐安卓：聚合搜索读 SourceEnabledStore 启用集（与搜索页同一套 AggregateSearcher）。
    private func performSearch() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        guard let container = appContainer else { return }

        submitted = kw
        lastOpenedGroup = nil
        lastOpenedEdition = nil
        openedOrder = [:]
        keyword = kw
        searchFieldFocused = false
        isSearching = true
        searchError = nil
        failedSources = []
        searchResults = []
        searchPage = 1
        searchHasMore = false
        isLoadingMoreSearch = false
        searchLoadMoreFailed = false
        historyStore.add(kw)
        history = historyStore.all

        let revision = UUID()
        searchRevision = revision
        // build 27（闪退修复）：Task 闭包内直接改 @State 属非主线程改状态（未定义行为，
        // 录屏中验证流程触发崩溃疑似此因）——显式 @MainActor 隔离整块搜索状态更新。
        Task { @MainActor in
            guard revision == searchRevision else { return }
            let searcher = AggregateSearcher(
                searcher: container.sourceRouter,
                enabledStore: container.sourceEnabledStore)
            if searcher.enabledSources.isEmpty {
                searchResults = []
                failedSources = []
                isSearching = false
                searchError = "搜索暂时不可用，请稍后重试"
                return
            }
            // build 51 · P1-1（质检必修）：增量回填——先到的源先上屏
            let outcome = await searcher.search(keyword: kw, timeout: Self.searchTimeout) { partial in
                guard revision == searchRevision else { return }
                searchResults = partial.albums
                searchHasMore = partial.hasMore
                failedSources = partial.failedSourceNames
            }
            guard revision == searchRevision else { return }
            searchResults = outcome.albums
            searchHasMore = outcome.hasMore
            failedSources = outcome.failedSourceNames
            isSearching = false
            if outcome.allFailed {
                searchError = "暂时连接不上，请稍后重试"
            }
        }
    }

    // MARK: - 原生搜索框

    /// 搜索 Tab 的原生 .searchable 挂载点。发现栏不挂，避免浏览页出现搜索框。
    /// 提交走 onSubmit(of: .search)；取消/形变动画由系统处理，
    /// 取消后关键词与结果保留，再点圆圈展开仍在原地（原生搜索框自带清除钮）。
    private struct NativeSearchModifier: ViewModifier {
        let enabled: Bool
        @Binding var keyword: String
        @FocusState.Binding var focused: Bool
        let onSubmit: () -> Void

        func body(content: Content) -> some View {
            if enabled {
                content
                    .searchable(text: $keyword, prompt: "搜索书名 / 作者 / 主播")
                    .searchFocused($focused)
                    .onSubmit(of: .search) { onSubmit() }
            } else {
                content
            }
        }
    }
}

struct EditionGroup: Identifiable, Hashable {
    let id: String
    let first: Album
    var books: [Album]

    static func results(_ albums: [Album], matching keyword: String,
                        preserving order: [String: Int] = [:]) -> [EditionGroup] {
        func score(_ book: Album) -> Int {
            if book.title == keyword { return 4 }
            if book.title.contains(keyword) { return 3 }
            if book.author == keyword { return 2 }
            if book.teller == keyword { return 1 }
            return 0
        }
        let ranked = make(albums.sorted { score($0) > score($1) })
        guard !order.isEmpty else { return ranked }
        return ranked.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
    }

    static func make(_ albums: [Album]) -> [EditionGroup] {
        var result: [EditionGroup] = []
        var indices: [String: Int] = [:]
        var seen: Set<String> = []
        for book in albums where seen.insert(book.listeningKey).inserted {
            let title = book.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let author = (book.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let unknown = title.isEmpty || ["", "未知", "未知作者", "佚名", "无"].contains(author)
            let key = unknown ? "id:" + book.listeningKey : "work:\(title.count):\(title):\(author)"
            if let n = indices[key] {
                result[n].books.append(book)
            } else {
                indices[key] = result.count
                result.append(EditionGroup(id: key, first: book, books: [book]))
            }
        }
        return result
    }
}

private struct DiscoverResultLabel: View {
    let book: Album
    let versions: Int
    let favorite: Bool
    let listened: Bool

    private var narrator: String? {
        [book.teller, book.author]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var details: String {
        var parts = [SourceRegistry.displayName(src: book.source)].filter { !$0.isEmpty }
        if let count = book.chapterCount { parts.append("\(count) 集") }
        if book.status == 0 { parts.append("已完结") }
        if book.source == SourceRegistry.YTYSXS, let views = book.playCount, views > 0 {
            parts.append("\(views) 次浏览")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            CoverImage(url: book.coverUrl, size: 70, source: book.source)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.body.weight(.semibold)).lineLimit(2)
                if let narrator {
                    Text(narrator).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if versions > 1 {
                badge("\(versions) 个版本", color: .accentColor)
            } else if favorite || listened {
                VStack(spacing: 4) {
                    if favorite { badge("已收藏", color: .secondary) }
                    if listened { badge("听过", color: .secondary) }
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
            .lineLimit(2)
            .layoutPriority(1)
    }
}

#if DEBUG
#Preview("搜索结果") {
    List {
        DiscoverResultLabel(
            book: FavoriteModel(src: "tingyou", albumId: 1, title: "长安夜行录",
                                teller: "林间有声", chapterCount: 167).toAlbum(),
            versions: 1, favorite: true, listened: true
        )
        DiscoverResultLabel(
            book: FavoriteModel(src: "qingting", albumId: 2, title: "长安旧梦",
                                author: "星河", chapterCount: 96).toAlbum(),
            versions: 3, favorite: false, listened: false
        )
    }
    .listStyle(.plain)
}
#endif

struct AlbumRow: View, Equatable {
    let album: Album
    var body: some View {
        HStack(spacing: 12) {
            CoverImage(url: album.coverUrl, size: 70, source: album.source)
            VStack(alignment: .leading, spacing: 4) {
                Text(album.title).lineLimit(2).font(.subheadline)
                if let author = album.author {
                    Text(author).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                }
                Text([SourceRegistry.displayName(src: album.source), album.teller ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                if let count = album.chapterCount {
                    Text("\(count)集").font(.caption2).foregroundStyle(.secondary)
                }
                // v2.5.5：悦听热度榜显示站点浏览量。
                if album.source == SourceRegistry.YTYSXS, let views = album.playCount, views > 0 {
                    Text("\(views)次浏览").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }
}
