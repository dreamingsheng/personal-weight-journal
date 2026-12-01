import Foundation
import Security

struct SharedEntry: Codable, Identifiable, Equatable {
    let id: String
    let kind: String
    let time: String
    let kg: Double?

    var weight: Double? { kg }
    var date: Date? { Self.formatter(timeZone: .current).date(from: time) }

    init(id: String, time: Date, weight: Double?) {
        self.id = id.lowercased()
        kind = weight == nil ? "dose" : "weight"
        self.time = Self.formatter(timeZone: .current).string(from: time)
        kg = weight
    }

    private enum CodingKeys: String, CodingKey { case id, kind, time, kg }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id).lowercased()
        kind = try fields.decode(String.self, forKey: .kind)
        time = try fields.decode(String.self, forKey: .time)
        let format = Self.formatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let pattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}$"#
        guard JournalState.validID(id), time.range(of: pattern, options: .regularExpression) != nil,
              let parsed = format.date(from: time), format.string(from: parsed) == time else {
            throw CloudError.invalidRecords
        }
        switch kind {
        case "weight":
            let weight = try fields.decode(Double.self, forKey: .kg)
            guard weight.isFinite, (0.1...999.0).contains(weight) else { throw CloudError.invalidRecords }
            kg = weight
        case "dose":
            guard !fields.contains(.kg) else { throw CloudError.invalidRecords }
            kg = nil
        default:
            throw CloudError.invalidRecords
        }
    }

    private static func formatter(timeZone: TimeZone) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = timeZone
        format.dateFormat = "yyyy-MM-dd'T'HH:mm"
        format.isLenient = false
        return format
    }
}

struct JournalState: Codable, Equatable {
    let version: Int
    var entries: [SharedEntry]
    var deleted: [String]

    init(entries: [SharedEntry] = [], deleted: [String] = []) {
        version = 1
        let tombstones = Set(deleted.map { $0.lowercased() })
        self.deleted = tombstones.sorted()
        var byID: [String: SharedEntry] = [:]
        for entry in entries where !tombstones.contains(entry.id) { byID[entry.id] = entry }
        self.entries = byID.values.sorted {
            $0.time == $1.time ? $0.id < $1.id : $0.time > $1.time
        }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .version)
        let entries = try fields.decode([SharedEntry].self, forKey: .entries)
        let deleted = try fields.decode([String].self, forKey: .deleted).map { $0.lowercased() }
        guard version == 1, deleted.allSatisfy(Self.validID) else { throw CloudError.invalidRecords }
        let tombstones = Set(deleted)
        var seen: [String: SharedEntry] = [:]
        for entry in entries where !tombstones.contains(entry.id) {
            if let previous = seen[entry.id], previous != entry { throw CloudError.invalidRecords }
            seen[entry.id] = entry
        }
        self.init(entries: entries, deleted: deleted)
    }

    static func migrateLegacy(_ data: Data) throws -> Self {
        struct LegacyEntry: Decodable {
            let id: UUID
            let time: Date
            let weight: Double?
        }
        if data.isEmpty { return Self() }
        let old = try JSONDecoder().decode([LegacyEntry].self, from: data)
        guard old.allSatisfy({ entry in
            entry.weight.map { $0.isFinite && (0.1...999.0).contains($0) } ?? true
        }) else { throw CloudError.invalidRecords }
        return Self(entries: old.map { SharedEntry(id: $0.id.uuidString, time: $0.time, weight: $0.weight) })
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9][a-z0-9._:-]{0,127}$"#, options: .regularExpression) != nil
    }

    func merging(remote: Self) -> Self {
        Self(entries: entries + remote.entries, deleted: deleted + remote.deleted)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

enum CloudError: LocalizedError {
    case unusableRepository, invalidRecords, authentication, transport, conflict, credentials

    var errorDescription: String? {
        switch self {
        case .unusableRepository: "无法核验私有仓库，已停止同步。"
        case .invalidRecords: "记录格式异常，已停止同步以保护数据。"
        case .authentication: "GitHub 拒绝访问，请检查令牌和仓库权限。"
        case .transport: "GitHub 暂时不可用，本机记录已保留。"
        case .conflict: "另一台设备正在修改记录，请稍后重试。"
        case .credentials: "无法访问 iPhone 钥匙串。"
        }
    }
}

enum CloudCredential {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "personal-weight-journal.github",
        kSecAttrAccount as String: "contents-access"
    ]

    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let result = SecItemCopyMatching(request as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = value as? Data,
              let token = String(data: data, encoding: .utf8) else { throw CloudError.credentials }
        return token
    }

    static func save(_ token: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw CloudError.credentials }
        var item = query.merging(attributes) { _, new in new }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CloudError.credentials }
    }

    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw CloudError.credentials }
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct JournalCloud {
    private static let repository = "dreamingsheng/personal-weight-journal-data"
    private static let root = URL(string: "https://api.github.com/repos/" + repository)!
    private static let path = root.appendingPathComponent("contents/journal/entries.json")
    private static let branch = "main"
    private static let maxBytes = 750_000
    private static let redirects = RejectRedirects()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
    }()

    let token: String

    private struct Repository: Decodable {
        let full_name: String
        let privateFlag: Bool
        enum CodingKeys: String, CodingKey { case full_name; case privateFlag = "private" }
    }

    private struct File: Decodable {
        let type: String
        let encoding: String
        let content: String
        let sha: String
    }

    private struct Update: Encodable {
        let message = "Sync journal"
        let content: String
        let branch = JournalCloud.branch
        let sha: String?
    }

    private func checkRepository() async throws {
        let (data, code) = try await request(Self.root)
        if code == 401 || code == 403 { throw CloudError.authentication }
        guard code == 200, let repo = try? JSONDecoder().decode(Repository.self, from: data),
              repo.full_name.lowercased() == Self.repository, repo.privateFlag else {
            throw CloudError.unusableRepository
        }
    }

    func read() async throws -> (state: JournalState, sha: String?) {
        try await checkRepository()
        let url = URL(string: Self.path.absoluteString + "?ref=" + Self.branch)!
        let (data, code) = try await request(url)
        if code == 401 || code == 403 || code == 404 { throw CloudError.authentication }
        guard code == 200 else { throw CloudError.transport }
        guard data.count < Self.maxBytes * 2,
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.type == "file", file.encoding == "base64",
              file.sha.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil,
              let bytes = Data(base64Encoded: file.content.filter { !$0.isWhitespace }),
              bytes.count <= Self.maxBytes,
              let records = try? JSONDecoder().decode(JournalState.self, from: bytes) else {
            throw CloudError.invalidRecords
        }
        return (records, file.sha)
    }

    func write(_ state: JournalState, sha: String?) async throws {
        let data = try state.encoded()
        guard data.count <= Self.maxBytes else { throw CloudError.invalidRecords }
        let body = try JSONEncoder().encode(Update(content: data.base64EncodedString(), sha: sha))
        try await checkRepository()
        let (_, code) = try await request(Self.path, body: body)
        switch code {
        case 200, 201: return
        case 401, 403: throw CloudError.authentication
        case 409, 422: throw CloudError.conflict
        default: throw CloudError.transport
        }
    }

    private func request(_ url: URL, body: Data? = nil) async throws -> (Data, Int) {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpMethod = "PUT"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url == url, !(300..<400).contains(response.statusCode) else {
            throw CloudError.transport
        }
        return (data, response.statusCode)
    }
}
