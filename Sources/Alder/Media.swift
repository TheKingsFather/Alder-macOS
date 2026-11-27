import Foundation
import CZlib

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func text(_ key: String) -> String? {
        let value = (self[key] as? String ?? (self[key] as? NSNumber)?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false && value != "null" ? value : nil
    }
    func object(_ key: String) -> JSON { self[key] as? JSON ?? [:] }
    func objects(_ key: String) -> [JSON] { (self[key] as? [Any] ?? []).compactMap { $0 as? JSON } }
    func strings(_ key: String) -> [String] { (self[key] as? [Any] ?? []).compactMap { $0 as? String } }
    func int(_ key: String) -> Int { Int(text(key) ?? "") ?? 0 }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
    func web(_ key: String) -> URL? { webURL(text(key)) }
}

func webURL(_ text: String?) -> URL? {
    guard let text, let url = URL(string: text), let host = url.host, !host.isEmpty,
          url.user == nil, url.password == nil else { return nil }
    let scheme = url.scheme?.lowercased()
    guard scheme == "https" || (scheme == "http" && isLoopback(url)) else { return nil }
    return url
}

func isLoopback(_ url: URL) -> Bool {
    ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
}

func timestamp() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}

func parseDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: value) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value) ?? formatter.date(from: value + "T00:00:00Z")
}

func clockText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
    let time = Int(seconds)
    return time >= 3600
        ? String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60)
        : String(format: "%d:%02d", time / 60, time % 60)
}

func isLiveMediaType(_ type: String) -> Bool {
    ["tv", "live", "channel", "iptv", "livetv", "live_tv"].contains(type.lowercased())
}

struct Media: Identifiable {
    let record: JSON
    let id, type, name: String
    let poster, background, logo: URL?
    let description, year, runtime, rating, certification, shape: String?
    let genres, cast: [String]
    let episodes: [Episode]
    let trailer: URL?
    let preview: URL?
    var key: String { type + "/" + id }
    var isSeries: Bool { !isLive && (type == "series" || type == "anime" || !episodes.isEmpty) }
    var isLive: Bool { isLiveMediaType(type) || record.object("behaviorHints").flag("isLive") }
    var previewArtwork: URL? { record.web("landscapePoster") ?? background ?? record.web("backdrop") }
    var canExpandPoster: Bool { isLive || (shape != "landscape" && (type == "movie" || isSeries)) }
    var episodeOrder: [Episode] { episodes.filter { $0.season != 0 } + episodes.filter { $0.season == 0 } }

    init?(_ json: JSON, defaultType: String? = nil, defaultID: String? = nil) {
        guard let id = json.text("id") ?? json.text("_id") ?? defaultID,
              let type = json.text("type") ?? defaultType,
              let name = json.text("name") ?? json.text("title") else { return nil }
        record = json
        self.id = id
        self.type = type
        self.name = name
        poster = json.web("poster")
        background = json.web("background")
        logo = json.web("logo")
        description = json.text("description")
        year = (json.text("releaseInfo") ?? json.text("year"))?.trimmingCharacters(in: CharacterSet(charactersIn: " –-"))
        runtime = json.text("runtime")
        rating = json.text("imdbRating")
        certification = json.text("certification") ?? json.text("contentRating")
        shape = json.text("posterShape")
        genres = json.strings("genres").isEmpty ? (json.text("genre")?.components(separatedBy: ", ") ?? []) : json.strings("genres")
        cast = (json["cast"] as? [Any] ?? json["actors"] as? [Any] ?? []).compactMap {
            $0 as? String ?? ($0 as? JSON)?.text("name")
        }
        episodes = json.objects("videos").compactMap(Episode.init).sorted {
            ($0.season, $0.number, $0.id) < ($1.season, $1.number, $1.id)
        }
        let trailerStream = json.objects("trailerStreams").first
        let youtube = trailerStream?.text("ytId") ?? json.objects("trailers").first?.text("source")
        trailer = trailerStream?.web("url") ?? youtube.flatMap {
            var url = URLComponents(string: "https://www.youtube.com/watch")
            url?.queryItems = [URLQueryItem(name: "v", value: $0)]
            return url?.url
        }
        preview = json.web("preview")
    }
}

struct Episode: Identifiable {
    let id, title: String
    let season, number: Int
    let image: URL?
    let overview, release: String?

    init?(_ json: JSON) {
        guard let id = json.text("id") else { return nil }
        self.id = id
        title = json.text("title") ?? json.text("name") ?? "Episode \(json.int("episode"))"
        season = json.int("season")
        number = json.int("episode")
        image = json.web("thumbnail")
        overview = json.text("overview") ?? json.text("description")
        release = json.text("released") ?? json.text("available")
    }
    var label: String { number > 0 ? "S\(season) E\(number)" : title }
    var available: Bool { parseDate(release).map { $0 <= Date() } ?? true }
}

struct Subtitle: Identifiable {
    let url: URL
    let language, addon: String
    var id: String { url.absoluteString }
    var label: String { Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language }

    init?(_ json: JSON, addon: String) {
        guard let url = json.web("url") else { return nil }
        self.url = url
        language = json.text("lang") ?? "und"
        self.addon = addon
    }
}

struct Source: Identifiable {
    let id = UUID()
    let addon, name, description: String
    let url, external: URL?
    let hash: String?
    let fileIndex: Int?
    let sources, tags: [String]
    let headers: [String: String]
    let size, height, seeders: Int
    let filename, group: String?
    let subtitles: [Subtitle]
    let cam: Bool

    init?(_ json: JSON, addon: String, localFile: URL? = nil) {
        let rawURL = json.text("url")
        let components = rawURL.flatMap(URLComponents.init(string:))
        let magnet = components?.scheme?.lowercased() == "magnet" ? components : nil
        let candidate = json.text("infoHash") ?? magnet?.queryItems?
            .first { $0.name == "xt" && $0.value?.hasPrefix("urn:btih:") == true }?.value?
            .replacingOccurrences(of: "urn:btih:", with: "")
        hash = candidate?.range(of: "^[0-9a-fA-F]{40}$", options: .regularExpression) != nil ? candidate?.lowercased() : nil
        url = webURL(rawURL) ?? localFile.flatMap { $0.isFileURL ? $0 : nil }
        external = json.web("externalUrl") ?? json.text("ytId").flatMap {
            var link = URLComponents(string: "https://www.youtube.com/watch")
            link?.queryItems = [URLQueryItem(name: "v", value: $0)]
            return link?.url
        }
        guard url != nil || hash != nil || external != nil else { return nil }
        if let value = json.text("fileIdx").flatMap(Int.init), value >= 0 { fileIndex = value } else { fileIndex = nil }
        sources = json.strings("sources") + (magnet?.queryItems ?? []).filter { $0.name == "tr" }.compactMap { $0.value.map { "tracker:" + $0 } }
        self.addon = addon
        name = json.text("name") ?? addon
        description = json.text("description") ?? json.text("title") ?? ""
        let hints = json.object("behaviorHints")
        filename = hints.text("filename")
        group = hints.text("bingeGroup")
        let reserved = ["connection", "content-length", "expect", "host", "proxy-authorization", "proxy-connection",
                        "te", "trailer", "transfer-encoding", "upgrade"]
        headers = hints.object("proxyHeaders").object("request").reduce(into: [:]) { headers, entry in
            let (name, rawValue) = entry
            guard name.range(of: #"\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z"#, options: .regularExpression) != nil,
                  !reserved.contains(name.lowercased()), let value = rawValue as? String,
                  value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { return }
            headers[name] = value
        }
        subtitles = json.objects("subtitles").compactMap { Subtitle($0, addon: addon) }
        let label = "\(name) \(description) \(filename ?? "")"
        height = [(2160, #"\b(2160p?|4k|uhd)\b"#), (1080, #"1080"#), (720, #"720"#), (576, #"576"#), (480, #"480"#)]
            .first { label.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil }?.0 ?? 0
        cam = label.range(of: #"\b(cam|camrip|hdcam|hdts|telesync|telecine|screener|dvdscr)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        size = max(hints.int("videoSize"), Self.parseSize(label))
        if let range = label.range(of: #"(?:👤|seeders?:?\s*)\s*\d+"#, options: [.regularExpression, .caseInsensitive]) {
            seeders = Int(label[range].filter(\.isNumber)) ?? 0
        } else { seeders = 0 }
        tags = [("REMUX", #"\bremux\b"#), ("BluRay", #"blu.?ray"#), ("WEB", #"\bweb"#), ("DV", #"\b(dv|dovi|dolby.?vision)\b"#),
                ("HDR", #"\bhdr"#), ("Atmos", "atmos"), ("TrueHD", "truehd"), ("DTS-HD", "dts.?hd"), ("HEVC", #"hevc|[xh].?265"#),
                ("AV1", #"\bav1\b"#), ("Multi audio", #"\b(multi|dual)\b"#), ("Real-Debrid", #"\[rd[+✓]?\]|real.?debrid"#),
                ("AllDebrid", #"\[ad[+✓]?\]|all.?debrid"#), ("Premiumize", #"\[pm[+✓]?\]|premiumize"#),
                ("TorBox", #"\[tb[+✓]?\]|torbox"#)]
            .compactMap { label.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil ? $0.0 : nil }
    }

    var isTorrent: Bool { hash != nil && url == nil }
    var isExternal: Bool { url == nil && hash == nil && external != nil }
    var title: String { name.split(whereSeparator: \.isNewline).joined(separator: " ") }
    var quality: String { height == 2160 ? "4K" : height > 0 ? "\(height)p" : "—" }
    var sizeLabel: String { size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) : "—" }

    private static func parseSize(_ label: String) -> Int {
        let regex = try! NSRegularExpression(pattern: #"(\d+(?:[.,]\d+)?)\s*(TB|GB|MB|GiB|MiB)\b"#, options: .caseInsensitive)
        guard let match = regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
              let number = Range(match.range(at: 1), in: label), let unit = Range(match.range(at: 2), in: label),
              let amount = Double(label[number].replacingOccurrences(of: ",", with: ".")) else { return 0 }
        let factor = ["tb": 1e12, "gb": 1e9, "mb": 1e6, "gib": 1_073_741_824, "mib": 1_048_576]
        let bytes = amount * (factor[label[unit].lowercased()] ?? 0)
        return bytes < Double(Int.max) ? Int(bytes) : 0
    }
}

struct Addon: Identifiable {
    let descriptor: JSON
    let manifest: JSON
    let transport: URL
    let id, name: String
    var key: String { transport.absoluteString }
    var catalogList: [Catalog] {
        manifest.objects("catalogs").compactMap { Catalog($0, addon: self) }
    }

    init?(_ descriptor: JSON) {
        let manifest = descriptor.object("manifest")
        guard let transport = descriptor.web("transportUrl"), let id = manifest.text("id") else { return nil }
        self.descriptor = descriptor
        self.manifest = manifest
        self.transport = transport
        self.id = id
        self.name = manifest.text("name") ?? id
    }

    func serves(_ resource: String, _ type: String, _ id: String) -> Bool {
        for entry in manifest["resources"] as? [Any] ?? [] {
            let spec = entry as? JSON
            guard (entry as? String ?? spec?.text("name")) == resource else { continue }
            let types = spec?["types"] as? [String] ?? manifest.strings("types")
            let prefixes = spec.map { $0.strings("idPrefixes") } ?? manifest.strings("idPrefixes")
            if (types.isEmpty || types.contains(type)) && (prefixes.isEmpty || prefixes.contains(where: id.hasPrefix)) { return true }
        }
        return false
    }

    func endpoint(_ resource: String, _ type: String, _ id: String, extras: [String: String] = [:]) -> URL? {
        guard var url = URLComponents(url: transport, resolvingAgainstBaseURL: false) else { return nil }
        let path = url.percentEncodedPath
        let base = path.hasSuffix("/manifest.json") ? String(path.dropLast("/manifest.json".count)) : path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let pathCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~:"))
        let extraCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let parts = [resource, type, id].compactMap { $0.addingPercentEncoding(withAllowedCharacters: pathCharacters) }
        let extra = extras.sorted { $0.key < $1.key }.compactMap { key, value -> String? in
            guard let key = key.addingPercentEncoding(withAllowedCharacters: extraCharacters),
                  let value = value.addingPercentEncoding(withAllowedCharacters: extraCharacters) else { return nil }
            return key + "=" + value
        }
        guard parts.count == 3, extra.count == extras.count else { return nil }
        let prefix = base.isEmpty || base.hasPrefix("/") ? base : "/" + base
        url.percentEncodedPath = prefix + "/" + parts.joined(separator: "/") + (extra.isEmpty ? "" : "/" + extra.joined(separator: "&")) + ".json"
        return url.url
    }
}

struct Catalog: Identifiable {
    let addon: Addon
    let type, catalogID, name: String
    let options: [String: [String]]
    let defaults: [String: String]
    let required: Set<String>
    let supported: Set<String>
    let isAnime: Bool
    var id: String { addon.key + "/" + type + "/" + catalogID }
    var isLive: Bool { isLiveMediaType(type) }
    var browsable: Bool { required.subtracting(isLive ? ["date"] : []).isSubset(of: defaults.keys) && !required.contains("search") && !required.contains("similar") }
    var searchable: Bool { supported.contains("search") && required.subtracting(defaults.keys).isSubset(of: ["search"]) }

    init?(_ json: JSON, addon: Addon) {
        guard let type = json.text("type"), let id = json.text("id") else { return nil }
        self.addon = addon
        self.type = type
        catalogID = id
        let name = json.text("name") ?? id
        self.name = name
        isAnime = type == "anime" || "\(name) \(id)".range(of: #"(^|[^a-z])(anime|kitsu|anilist)([^a-z]|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
        let extras = json.objects("extra").filter { $0.text("name") != nil }
        required = Set(json.strings("extraRequired") + extras.filter { $0.flag("isRequired") }.compactMap { $0.text("name") })
        supported = Set(json.strings("extraSupported") + extras.compactMap { $0.text("name") }).union(required)
        var options: [String: [String]] = ["genre": json.strings("genres")]
        for extra in extras where !extra.strings("options").isEmpty {
            if let name = extra.text("name") { options[name] = extra.strings("options") }
        }
        self.options = options
        let specs = extras
        defaults = required.reduce(into: [:]) { result, name in
            result[name] = specs.first { $0.text("name") == name }?.text("default") ?? options[name]?.first
        }
    }
}

enum WatchHistory {
    static func state(_ item: JSON?) -> JSON { item?.object("state") ?? [:] }

    static func newItem(_ media: Media) -> JSON {
        let date = timestamp()
        return ["_id": media.id, "type": media.type, "name": media.name, "poster": media.poster?.absoluteString ?? "",
                "posterShape": media.shape ?? "poster", "removed": true, "temp": true, "_ctime": date, "_mtime": date,
                "behaviorHints": JSON(), "state": ["lastWatched": date, "timeWatched": 0, "timeOffset": 0,
                "overallTimeWatched": 0, "timesWatched": 0, "flaggedWatched": 0, "duration": 0,
                "video_id": NSNull(), "watched": NSNull(), "noNotif": false] as JSON]
    }

    static func resume(_ item: JSON?, video: String) -> Double {
        let state = state(item)
        guard (state.text("video_id") ?? item?.text("_id")) == video else { return 0 }
        return resume(in: state, offset: state.int("timeOffset"))
    }

    static func continueDate(_ item: JSON) -> String? {
        let state = state(item)
        let offset = state.int("timeOffset")
        guard offset == 1 || ((state.text("video_id") ?? item.text("_id")) != nil && resume(in: state, offset: offset) > 0) else { return nil }
        return state.text("lastWatched") ?? ""
    }

    private static func resume(in state: JSON, offset: Int) -> Double {
        let length = state.int("duration")
        guard offset > 1, length == 0 || Double(offset) < Double(length) * 0.9 else { return 0 }
        return Double(offset) / 1000
    }

    static func watched(_ item: JSON?, videos: [Episode]) -> Set<String> {
        guard let field = state(item).text("watched") else { return [] }
        let parts = field.split(separator: ":")
        guard parts.count >= 3, let length = Int(parts[parts.count - 2]), length > 0,
              let bytes = Data(base64Encoded: String(parts.last ?? "")),
              let anchor = videos.firstIndex(where: { $0.id == parts.dropLast(2).joined(separator: ":") }),
              let bits = transform(bytes, compress: false) else { return [] }
        return Set(videos.enumerated().compactMap { index, episode in
            let bit = index - anchor + length - 1
            guard bit >= 0, bit / 8 < bits.count, bits[bit / 8] & (1 << (bit % 8)) != 0 else { return nil }
            return episode.id
        })
    }

    static func watchedField(_ watched: Set<String>, videos: [Episode]) -> Any {
        guard let end = videos.lastIndex(where: { watched.contains($0.id) }) else { return NSNull() }
        var bits = Data(repeating: 0, count: end / 8 + 1)
        for (index, episode) in videos.prefix(end + 1).enumerated() where watched.contains(episode.id) {
            bits[index / 8] |= 1 << (index % 8)
        }
        guard let compressed = transform(bits, compress: true) else { return NSNull() }
        return "\(videos[end].id):\(end + 1):\(compressed.base64EncodedString())"
    }

    private static func transform(_ data: Data, compress: Bool) -> Data? {
        let limit = compress ? Int(compressBound(uLong(data.count))) : 65_536
        var output = Data(count: limit)
        var count = uLongf(limit)
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                let destination = out.bindMemory(to: Bytef.self).baseAddress
                let source = input.bindMemory(to: Bytef.self).baseAddress
                if compress { return compress2(destination, &count, source, uLong(data.count), 6) }
                return uncompress(destination, &count, source, uLong(data.count))
            }
        }
        return status == Z_OK ? output.prefix(Int(count)) : nil
    }
}

func unique<T, Key: Hashable>(_ items: [T], by key: (T) -> Key) -> [T] {
    var keys = Set<Key>()
    return items.filter { keys.insert(key($0)).inserted }
}
