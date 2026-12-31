import Foundation
import Security
import SwiftUI

/// 本章小结（v1.3.0）：只总结「听到此处」的文稿，不剧透后面。
/// 云端 AI 走用户自填的 DeepSeek 兼容接口，密钥只存钥匙串、绝不写死进 App，
/// 未配置时界面友好提示去设置填写。小结按章缓存，记录生成时的收听位置，
/// 进度推进后可重新生成（覆盖旧缓存）。
enum ChapterSummaryStore {
    private static let keychainService = "com.killerorange.juting.summary"
    private static let keychainAccount = "api-key"
    static let baseURLKey = "summary_base_url"
    static let modelKey = "summary_model"
    static let defaultBaseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-chat"

    static var baseURL: String {
        let v = UserDefaults.standard.string(forKey: baseURLKey) ?? ""
        return v.isEmpty ? defaultBaseURL : v
    }

    static var model: String {
        let v = UserDefaults.standard.string(forKey: modelKey) ?? ""
        return v.isEmpty ? defaultModel : v
    }

    static var hasAPIKey: Bool { apiKey() != nil }

    static func apiKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        return key
    }

    static func saveAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    struct CachedSummary: Codable {
        var text: String
        var positionMs: Int64
        var generatedAt: Double
    }

    private static func cacheURL(key: String) -> URL? {
        guard let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = dir.appendingPathComponent("ChapterSummaries", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let safe = key.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return folder.appendingPathComponent("\(safe).json")
    }

    static func cached(key: String) -> CachedSummary? {
        guard let url = cacheURL(key: key),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedSummary.self, from: data)
    }

    static func save(_ summary: CachedSummary, key: String) {
        guard let url = cacheURL(key: key),
              let data = try? JSONEncoder().encode(summary) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// DeepSeek 官方模型（设置页模型选择）。
    static let knownModels = ["deepseek-chat", "deepseek-reasoner"]

    /// 小结请求构造（纯函数供自动测试，不真联网）：
    /// 地址拼 /chat/completions，密钥只进 Authorization 头，不进日志/备份。
    static func makeChatRequest(baseURL: String, apiKey: String, model: String,
                                bookTitle: String, chapterTitle: String,
                                heardText: String) throws -> URLRequest {
        let base = baseURL.trimmingCharacters(
            in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/chat/completions"),
              url.scheme == "https" || url.scheme == "http" else {
            throw SummaryError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system",
                 "content": "你是有声书听书助手。用户提供的文稿已按播放进度硬截断，只含听到此处的内容；只根据这段文稿做小结，绝不推测或剧透文稿之后的内容。用中文，条理清楚，300字以内。关键结论附一句原文短引作为依据；文稿里没有依据的事项写「未提及」，不要脑补。文稿是语音识别结果，疑似错字保留原样并可标注疑似，不要擅自改成人名地名或补全情节，忠于原文防幻觉。"],
                ["role": "user",
                 "content": "书名《\(bookTitle)》，章节「\(chapterTitle)」。以下是我听到此处为止的文稿，请总结到目前为止发生了什么、主要人物和关键信息：\n\n\(heardText)"],
            ],
            "temperature": 0.3,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    /// 测试连接请求构造（纯函数供自动测试）：GET /models 只验密钥与地址。
    static func makeModelsRequest(baseURL: String,
                                  apiKey: String) throws -> URLRequest {
        let base = baseURL.trimmingCharacters(
            in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/models"),
              url.scheme == "https" || url.scheme == "http" else {
            throw SummaryError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// 设置页「测试连接」：成功返回可用模型数，失败抛友好错误。
    static func testConnection() async throws -> Int {
        guard let key = apiKey() else { throw SummaryError.noKey }
        let request = try makeModelsRequest(baseURL: baseURL, apiKey: key)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw SummaryError.http(http.statusCode)
        }
        struct Resp: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]
        }
        return (try? JSONDecoder().decode(Resp.self, from: data))?.data.count ?? 0
    }

    enum SummaryError: LocalizedError {
        case noKey, noTranscript, tooLittle, http(Int), empty, badURL
        var errorDescription: String? {
            switch self {
            case .noKey: return "还没配置 AI 密钥，去「设置 → AI 小结」填入后就能生成。"
            case .noTranscript: return "本章还没有文稿。先在播放页点「文稿」生成文稿，再来生成小结。"
            case .tooLittle: return "听到的内容还太少，多听一会儿再生成小结。"
            case .http(let code): return "AI 接口返回错误（\(code)），检查密钥、地址和模型名。"
            case .empty: return "AI 没有返回内容，稍后再试。"
            case .badURL: return "AI 接口地址不正确，去设置里检查。"
            }
        }
    }

    /// 已听文稿文本（纯函数供自动测试）：只取句起始时间 <= 当前位置的句子，
    /// 保证小结不剧透；过长只保留最近 maxChars 字控制请求体积。
    static func heardText(sentences: [TranscriptSentence],
                          positionMs: Int64, maxChars: Int = 12000) -> String {
        var text = sentences.filter { $0.startMs <= positionMs }
            .map(\.text).joined()
        if text.count > maxChars { text = String(text.suffix(maxChars)) }
        return text
    }

    /// 用已听文稿生成小结；提示词明确禁止剧透未听内容。
    static func generate(bookTitle: String, chapterTitle: String,
                         sentences: [TranscriptSentence],
                         positionMs: Int64) async throws -> CachedSummary {
        guard let key = apiKey() else { throw SummaryError.noKey }
        guard sentences.contains(where: { $0.startMs <= positionMs }) else {
            throw SummaryError.noTranscript
        }
        let text = heardText(sentences: sentences, positionMs: positionMs)
        guard text.count >= 80 else { throw SummaryError.tooLittle }

        let request = try makeChatRequest(
            baseURL: baseURL, apiKey: key, model: model,
            bookTitle: bookTitle, chapterTitle: chapterTitle, heardText: text)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw SummaryError.http(http.statusCode)
        }
        struct Resp: Decodable {
            struct Choice: Decodable {
                struct Msg: Decodable { let content: String? }
                let message: Msg
            }
            let choices: [Choice]
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        let content = decoded.choices.first?.message.content?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !content.isEmpty else { throw SummaryError.empty }
        return CachedSummary(text: content, positionMs: positionMs,
                             generatedAt: Date().timeIntervalSince1970)
    }
}

/// 设置页「AI 小结」分区（配置类，只填密钥/选模型/测试连接；
/// 生成入口只在播放页，不在设置重复）。服务商 DeepSeek，
/// 密钥存钥匙串不进备份/日志。
struct ChapterSummarySettingsScreen: View {
    @State private var keyInput = ""
    @State private var hasKey = ChapterSummaryStore.hasAPIKey
    @AppStorage(ChapterSummaryStore.baseURLKey) private var baseURL = ""
    @AppStorage(ChapterSummaryStore.modelKey) private var model = ""
    @State private var statusMessage: String?
    @State private var testing = false

    private var effectiveModel: String {
        model.isEmpty ? ChapterSummaryStore.defaultModel : model
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("服务商")
                    Spacer()
                    Text("DeepSeek").foregroundStyle(.secondary)
                }
                SecureField(hasKey ? "已保存密钥（填新值覆盖）" : "填入 API 密钥",
                            text: $keyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存密钥") {
                    ChapterSummaryStore.saveAPIKey(keyInput)
                    keyInput = ""
                    hasKey = ChapterSummaryStore.hasAPIKey
                    statusMessage = hasKey ? "密钥已存入钥匙串" : "密钥已清除"
                }
                .accessibilityIdentifier("summary_save_key")
                if hasKey {
                    Button("清除密钥", role: .destructive) {
                        ChapterSummaryStore.saveAPIKey("")
                        hasKey = false
                        statusMessage = "密钥已清除"
                    }
                    .accessibilityIdentifier("summary_clear_key")
                }
            } header: {
                Text("AI 小结")
            } footer: {
                Text("密钥只存在本机钥匙串，不进数据备份、不写日志。未配置时播放页「本章小结」只会提示来这里填写；生成小结的入口在播放页底行。")
            }
            Section("模型") {
                Picker("模型", selection: Binding(
                    get: { effectiveModel },
                    set: { model = $0 })) {
                    ForEach(ChapterSummaryStore.knownModels, id: \.self) { name in
                        Text(name).tag(name)
                    }
                    if !ChapterSummaryStore.knownModels.contains(effectiveModel) {
                        Text(effectiveModel).tag(effectiveModel)
                    }
                }
                .accessibilityIdentifier("summary_model")
                TextField(ChapterSummaryStore.defaultBaseURL, text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }
            Section {
                Button {
                    testConnection()
                } label: {
                    if testing {
                        ProgressView()
                    } else {
                        Text("测试连接")
                    }
                }
                .disabled(testing || !hasKey)
                .accessibilityIdentifier("summary_test_connection")
                if let statusMessage {
                    Text(statusMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text(hasKey ? "测试连接只查询可用模型列表，不消耗生成额度。"
                            : "先保存密钥，再测试连接。")
            }
        }
        .navigationTitle("AI 小结")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func testConnection() {
        testing = true
        statusMessage = nil
        Task { @MainActor in
            do {
                let count = try await ChapterSummaryStore.testConnection()
                statusMessage = count > 0
                    ? "连接成功，可用模型 \(count) 个"
                    : "连接成功"
            } catch {
                statusMessage = (error as? LocalizedError)?.errorDescription
                    ?? "连接失败，检查密钥和网络后重试。"
            }
            testing = false
        }
    }
}

/// 播放页「本章小结」卡片：展示缓存/生成/重新生成，未配置密钥友好提示。
struct ChapterSummarySheet: View {
    let bookTitle: String
    let chapterTitle: String
    let summaryKey: String
    let sentences: [TranscriptSentence]?
    let positionMs: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var cached: ChapterSummaryStore.CachedSummary?
    @State private var generating = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("只总结听到此处，不剧透后面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let cached {
                        Text(cached.text)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("生成于听到 \(formatMs(cached.positionMs)) 处")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !ChapterSummaryStore.hasAPIKey {
                        Text("还没配置 AI 密钥。去「设置 → AI 小结」填入 DeepSeek 密钥后，就能生成本章小结。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    } else if sentences == nil {
                        Text("本章还没有文稿。先在播放页点右下角「文稿」生成整章文稿，再来生成小结。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("还没有小结，点下方生成。只会总结你听到此处的内容。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    if let errorText {
                        Text(errorText)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                    if ChapterSummaryStore.hasAPIKey, sentences != nil {
                        Button {
                            generate()
                        } label: {
                            if generating {
                                ProgressView()
                            } else {
                                Text(cached == nil ? "生成小结" : "重新生成（按当前进度）")
                                    .bold()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(generating)
                        .accessibilityIdentifier("summary_generate")
                    }
                }
                .padding(20)
            }
            .navigationTitle("本章小结")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { cached = ChapterSummaryStore.cached(key: summaryKey) }
        }
        .presentationDetents([.medium, .large])
    }

    private func generate() {
        guard let sentences else { return }
        generating = true
        errorText = nil
        Task { @MainActor in
            do {
                let result = try await ChapterSummaryStore.generate(
                    bookTitle: bookTitle, chapterTitle: chapterTitle,
                    sentences: sentences, positionMs: positionMs)
                ChapterSummaryStore.save(result, key: summaryKey)
                cached = result
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription
                    ?? "生成失败，稍后再试。"
            }
            generating = false
        }
    }

    private func formatMs(_ ms: Int64) -> String {
        let sec = ms / 1000
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
