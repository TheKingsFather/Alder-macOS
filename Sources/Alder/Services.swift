import Foundation
import Security

struct ServiceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct APIError: LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { message }
}

struct CatalogRow: Identifiable {
    let catalog: Catalog
    let media: [Media]
    let entryCount: Int
    var id: String { catalog.id }
}

struct LiveCatalogListing {
    let catalog: Catalog
    private(set) var media: [Media]
    private(set) var nextOffset: Int?

    init(_ first: CatalogRow) {
        catalog = first.catalog
        media = unique(first.media, by: \.key)
        nextOffset = catalog.supported.contains("skip") && first.entryCount > 0 ? first.entryCount : nil
    }

    mutating func append(_ page: CatalogRow) {
        guard let offset = nextOffset, page.id == catalog.id else { return }
        let combined = unique(media + page.media, by: \.key)
        nextOffset = combined.count > media.count ? offset + page.entryCount : nil
        media = combined
    }
}

struct DeviceLink {
    let code: String
    let url: URL
}

struct IntroSegment {
    let start, end: Double
}

private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    let followsRedirects: Bool

    init(followsRedirects: Bool) { self.followsRedirects = followsRedirects }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard followsRedirects, let original = task.originalRequest?.url,
              let destination = webURL(request.url?.absoluteString) else { completionHandler(nil); return }
        if isLoopback(original) {
            guard original.scheme == destination.scheme, original.host == destination.host, original.port == destination.port
            else { completionHandler(nil); return }
        } else if isLoopback(destination) {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum Service {
    static let cinemeta = URL(string: "https://v3-cinemeta.strem.io/manifest.json")!
    static let api = URL(string: "https://api.strem.io/api/")!
    static let localServer = URL(string: "http://127.0.0.1:11470")!
    static let network = session(cache: URLCache(memoryCapacity: 32_000_000, diskCapacity: 0), followsRedirects: true)
    private static let accountNetwork = session(cache: nil, followsRedirects: false)
    private static let accountHosts: Set<String> = ["api.strem.io", "link.stremio.com", "api.themoviedb.org"]

    private static func session(cache: URLCache?, followsRedirects: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = cache
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = ["User-Agent": "Alder/1.4.1 (macOS)"]
        return URLSession(configuration: config, delegate: RedirectPolicy(followsRedirects: followsRedirects), delegateQueue: nil)
    }

    static func json(_ url: URL, body: JSON? = nil, timeout: Double = 15, cache: Bool = true) async throws -> JSON {
        guard webURL(url.absoluteString) != nil else { throw ServiceError("This address requires a secure connection.") }
        return try await fetchJSON(url, body: body, timeout: timeout, cache: cache, session: network)
    }

    static func accountJSON(_ url: URL, body: JSON? = nil, timeout: Double = 15, headers: [String: String] = [:]) async throws -> JSON {
        guard webURL(url.absoluteString) != nil, url.scheme == "https", url.port == nil || url.port == 443,
              let host = url.host, accountHosts.contains(host) else {
            throw ServiceError("The account service address could not be verified.")
        }
        return try await fetchJSON(url, body: body, timeout: timeout, cache: false, headers: headers, session: accountNetwork)
    }

    private static func fetchJSON(_ url: URL, body: JSON?, timeout: Double, cache: Bool,
                                  headers: [String: String] = [:], session: URLSession) async throws -> JSON {
        var request = URLRequest(url: url, cachePolicy: cache && body == nil ? .useProtocolCachePolicy : .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? JSON
        if let failure = object?["error"] as? JSON {
            throw APIError(code: failure.int("code"), message: failure.text("message") ?? "The service returned an error.")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError(code: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "The service returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        guard let object else { throw ServiceError("The service returned an unreadable response.") }
        return object
    }

    static func manifest(_ url: URL) async throws -> Addon {
        let information = try await json(url, cache: false)
        guard let addon = Addon(["transportUrl": url.absoluteString, "manifest": information]) else {
            throw ServiceError("This URL did not return a Stremio add-on manifest.")
        }
        return addon
    }

    static func addons(_ key: String) async throws -> [Addon] {
        let answer = try await accountJSON(api.appendingPathComponent("addonCollectionGet"),
                                           body: ["type": "AddonCollectionGet", "authKey": key, "update": true])
        return answer.object("result").objects("addons").compactMap(Addon.init)
    }

    static func library(_ key: String, ids: [String] = []) async throws -> [JSON] {
        let answer = try await accountJSON(api.appendingPathComponent("datastoreGet"),
                                           body: ["authKey": key, "collection": "libraryItem", "ids": ids, "all": ids.isEmpty])
        guard let rows = answer["result"] as? [JSON] else { throw ServiceError("Stremio did not return a library.") }
        return rows
    }

    static func saveLibrary(_ rows: [JSON], key: String) async throws {
        _ = try await accountJSON(api.appendingPathComponent("datastorePut"),
                                  body: ["authKey": key, "collection": "libraryItem", "changes": rows])
    }

    static func startSignIn() async throws -> DeviceLink {
        let answer = try await accountJSON(URL(string: "https://link.stremio.com/api/v2/create?type=Create")!)
        let result = answer.object("result")
        guard let code = result.text("code"), let url = result.web("link"), url.scheme == "https",
              url.host == "link.stremio.com", url.port == nil || url.port == 443 else {
            throw ServiceError("Stremio did not return a valid sign-in link.")
        }
        return DeviceLink(code: code, url: url)
    }

    static func checkSignIn(_ code: String) async throws -> String? {
        var url = URLComponents(string: "https://link.stremio.com/api/v2/read")!
        url.queryItems = [URLQueryItem(name: "type", value: "Read"), URLQueryItem(name: "code", value: code)]
        do { return try await accountJSON(url.url!).object("result").text("authKey") }
        catch let error as APIError where error.code == 101 { return nil }
    }

    static func catalog(_ catalog: Catalog, extras: [String: String] = [:], timeout: Double = 12) async throws -> [Media] {
        try await catalogPage(catalog, extras: extras, timeout: timeout).media
    }

    static func catalogPage(_ catalog: Catalog, extras: [String: String] = [:], timeout: Double = 12) async throws -> CatalogRow {
        var parameters = catalog.defaults.merging(extras) { _, selected in selected }
        if catalog.isLive, catalog.required.contains("date"), parameters["date"] == nil {
            parameters["date"] = String(timestamp().prefix(10))
        }
        guard let url = catalog.addon.endpoint("catalog", catalog.type, catalog.catalogID, extras: parameters) else { throw ServiceError("Invalid catalog address.") }
        let response = try await json(url, timeout: timeout)
        let previews = response.objects("metas")
        let entries = previews.isEmpty ? response.objects("metasDetailed") : previews
        return CatalogRow(catalog: catalog, media: entries.compactMap { Media($0, defaultType: catalog.type) }, entryCount: entries.count)
    }

    static func rows(_ catalogs: [Catalog], extras: [String: String] = [:], limit: Int = 22,
                     onRows: (([CatalogRow]) async -> Void)? = nil) async -> [CatalogRow] {
        await withTaskGroup(of: (Int, CatalogRow?).self) { group in
            let count = min(catalogs.count, limit)
            var next = 0
            var result = [CatalogRow?](repeating: nil, count: count)
            func enqueue(_ index: Int) {
                group.addTask {
                    let row = try? await catalogPage(catalogs[index], extras: extras)
                    return (index, row)
                }
            }
            while next < min(count, 6) {
                enqueue(next)
                next += 1
            }
            for await (index, row) in group {
                guard !Task.isCancelled else { break }
                if let row, !row.media.isEmpty {
                    result[index] = row
                    await onRows?(result.compactMap { $0 })
                }
                if next < count {
                    enqueue(next)
                    next += 1
                }
            }
            return result.compactMap { $0 }
        }
    }

    static func details(_ item: Media, addons: [Addon]) async -> Media {
        let candidates = addons.filter { $0.serves("meta", item.type, item.id) }
        return await withTaskGroup(of: (Int, Media?).self) { group in
            for (index, addon) in candidates.prefix(8).enumerated() {
                group.addTask {
                    guard let url = addon.endpoint("meta", item.type, item.id),
                          let data = try? await json(url, timeout: 7) else { return (index, nil) }
                    return (index, Media(data.object("meta"), defaultType: item.type, defaultID: item.id))
                }
            }
            var answers: [Int: Media] = [:]
            for await (index, result) in group {
                if let result { answers[index] = result }
                if let first = answers[0], !item.isSeries || !first.episodes.isEmpty {
                    group.cancelAll()
                    return first
                }
            }
            let sorted = answers.sorted { $0.key < $1.key }.map(\.value)
            return (item.isSeries ? sorted.first { !$0.episodes.isEmpty } : sorted.first) ?? sorted.first ?? item
        }
    }

    static func streams(_ item: Media, video: String, addons: [Addon],
                        onSources: @escaping ([Source], [String]) async -> Void) async {
        let candidates = addons.filter { $0.serves("stream", item.type, video) }
        await withTaskGroup(of: (Int, [Source], String?).self) { group in
            for (index, addon) in candidates.prefix(24).enumerated() {
                group.addTask {
                    guard let url = addon.endpoint("stream", item.type, video) else { return (index, [], nil) }
                    do {
                        let rows = try await json(url, timeout: 45, cache: false).objects("streams")
                        let sources = rows.compactMap { Source($0, addon: addon.name) }.filter { $0.size == 0 || $0.size >= 5 * 1_024 * 1_024 }
                        return (index, sources, sources.isEmpty ? "\(addon.name) returned no playable sources." : nil)
                    } catch let error as APIError where error.code == 404 {
                        return (index, [], "\(addon.name) returned no sources.")
                    } catch { return (index, [], "\(addon.name) did not respond.") }
                }
            }
            var answers: [(Int, [Source], String?)] = []
            for await response in group {
                guard !Task.isCancelled else { break }
                answers.append(response)
                answers.sort { $0.0 < $1.0 }
                let sources = unique(answers.flatMap(\.1), by: {
                    ($0.url?.absoluteString ?? $0.external?.absoluteString ?? ($0.hash ?? "") + "/\($0.fileIndex ?? -1)")
                        + $0.headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
                })
                await onSources(sources, answers.compactMap(\.2))
            }
        }
    }

    static func subtitles(_ item: Media, video: String, source: Source, addons: [Addon]) async -> [Subtitle] {
        guard source.url?.isFileURL != true else { return [] }
        var extras: [String: String] = [:]
        extras["filename"] = source.filename
        if source.size > 0 { extras["videoSize"] = String(source.size) }
        let requests: [(Addon, URL)] = addons.filter { $0.serves("subtitles", item.type, video) }.prefix(12).compactMap { addon in
            addon.endpoint("subtitles", item.type, video, extras: extras).map { (addon, $0) }
        }
        return await withTaskGroup(of: [Subtitle].self) { group in
            for (addon, url) in requests {
                group.addTask {
                    let answer = try? await json(url, timeout: 12)
                    return answer?.objects("subtitles").compactMap { Subtitle($0, addon: addon.name) } ?? []
                }
            }
            var tracks = source.subtitles
            for await response in group { tracks.append(contentsOf: response) }
            return unique(tracks, by: \.id)
        }
    }

    static func subtitleData(_ url: URL) async throws -> Data {
        guard webURL(url.absoluteString) != nil else { throw ServiceError("The subtitle address requires a secure connection.") }
        let (bytes, response) = try await network.bytes(from: url)
        let limit = 8_000_000
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.expectedContentLength < Int64(limit) else { throw ServiceError("The subtitle file could not be opened.") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit - 1 else { throw ServiceError("The subtitle file is too large.") }
            data.append(byte)
        }
        guard !data.isEmpty else { throw ServiceError("The subtitle file could not be opened.") }
        return data
    }

    static func torrent(_ source: Source) async throws -> URL {
        guard let hash = source.hash else { throw ServiceError("This torrent is missing its info hash.") }
        do { _ = try await json(localServer.appendingPathComponent("settings"), timeout: 2, cache: false) }
        catch { throw ServiceError("Open the Stremio desktop app to start its local streaming service, then try this P2P source again.") }
        let torrent = localServer.appendingPathComponent(hash)
        let trackers = source.sources.filter { $0.hasPrefix("tracker:") || $0.hasPrefix("dht:") }
        let payload: JSON = ["torrent": ["infoHash": hash], "peerSearch": trackers, "guessFileIdx": source.fileIndex == nil]
        let answer = try await json(torrent.appendingPathComponent("create"), body: payload, timeout: 30, cache: false)
        let index = source.fileIndex ?? (answer["guessFileIdx"] as? Int) ?? (answer["fileIdx"] as? Int)
        if let index, index >= 0 { return torrent.appendingPathComponent(String(index)) }
        // The original Stremio service resolves -1 to its preferred file when the add-on omitted fileIdx.
        return torrent.appendingPathComponent("-1")
    }

    static func intro(_ item: Media, episode: Episode?) async -> IntroSegment? {
        guard let episode, item.id.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil,
              episode.season >= 0, episode.number > 0 else { return nil }
        var url = URLComponents(string: "https://api.introdb.app/segments")!
        url.queryItems = [.init(name: "imdb_id", value: item.id), .init(name: "season", value: String(episode.season)),
                          .init(name: "episode", value: String(episode.number))]
        guard let object = try? await json(url.url!, timeout: 5) else { return nil }
        let intro = object.object("intro")
        guard let start = intro["start_sec"] as? Double, let end = intro["end_sec"] as? Double,
              start >= 0, end > start, (intro["confidence"] as? Double ?? 1) >= 0.8 else { return nil }
        return IntroSegment(start: start, end: end)
    }
}

enum Keychain {
    private static let service = "local.alder.macos"
    private static let readQueue = DispatchQueue(label: "local.alder.keychain-reads", qos: .userInitiated, attributes: .concurrent)

    static func readInBackground(_ key: String) async -> String? {
        await withCheckedContinuation { continuation in
            readQueue.async { continuation.resume(returning: read(key)) }
        }
    }

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var options = query(key)
        options[kSecReturnData as String] = true
        options[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(options as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ key: String, _ value: String) throws {
        let search = query(key)
        let data = Data(value.utf8)
        let update = SecItemUpdate(search as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw ServiceError("macOS Keychain could not save this profile’s credentials.") }
        var item = search
        item[kSecValueData as String] = data
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw ServiceError("macOS Keychain could not save this profile’s credentials.")
        }
    }

    static func delete(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ServiceError("macOS Keychain could not remove this profile’s credential.")
        }
    }
}
