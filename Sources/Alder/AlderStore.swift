import AppKit
import CryptoKit
import SwiftUI

enum Tab: String, CaseIterable, Identifiable {
    case search = "Search", home = "Home", discover = "Discover", shows = "Shows", movies = "Movies", live = "Live", anime = "Anime", library = "My Alder"
    var id: String { rawValue }
}

enum SourceChoice: String, CaseIterable, Identifiable {
    case best = "Best picture", balanced = "Balanced", fast = "Fast start"
    var id: String { rawValue }
}

enum PlayerChoice: String, CaseIterable, Identifiable {
    case alder = "Alder", iina = "IINA", vlc = "VLC"
    var id: String { rawValue }
}

struct Preferences: Codable {
    var sourceChoice: SourceChoice = .best
    var playerChoice: PlayerChoice = .alder
    var askForSource = false
    var rawSources = false
    var maxHeight = 0
    var maxGB = 0
    var peerToPeer = false
    var speed = 1.0
    var audioLanguage = ""
    var subtitleLanguage = ""
    var metadataLanguage: String? = nil
    var autoSubtitles = false
    var autoNext = true
    var showFeatured = true
    var posterSize = "Standard"
    var picture = "Fit"
    var subtitlesSize = 100
    var subtitlesColor = "White"
    var defaultTab: Tab = .home
    var hiddenTabs: [Tab] = []
    var tabOrder: [Tab] = [.search, .home, .discover, .shows, .movies, .live, .anime, .library]
    var hiddenRows: [String] = []
    var blurUnwatched = false
    var showEpisodeBadges = true
}

extension SourceChoice: Codable {}
extension PlayerChoice: Codable {}
extension Tab: Codable {}

struct Profile: Codable, Identifiable {
    var id = UUID()
    var name: String
    var locked = false
    var linked = false
    var preferences = Preferences()
    var initials: String { String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() }
}

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let media: Media
    let episode: Episode?
    let sources: [Source]
    let offset: Double
    var video: String { episode?.id ?? media.id }
}

enum Sheet: String, Identifiable {
    case profiles, settings, addons, sources, information, whatsNew
    var id: String { rawValue }
}

@MainActor
final class AlderStore: ObservableObject {
    @Published private(set) var profiles: [Profile]
    @Published private(set) var selected: UUID
    @Published var tab: Tab = .home
    @Published var sheet: Sheet?
    @Published var detail: Media?
    @Published var playback: PlaybackRequest?
    @Published private(set) var addons: [Addon] = [] {
        didSet { catalogs = addons.flatMap(\.catalogList) }
    }
    @Published private(set) var rows: [CatalogRow] = []
    @Published private(set) var liveRows: [CatalogRow] = []
    @Published private(set) var loadingLive = true
    @Published private(set) var library: [String: JSON] = [:] {
        didSet { indexLibrary() }
    }
    @Published private(set) var detailsLoading = false
    @Published private(set) var loading = true
    @Published private(set) var finding = false
    @Published private(set) var sourceList: [Source] = []
    @Published private(set) var sourceNotes: [String] = []
    @Published private(set) var deviceLink: DeviceLink?
    @Published private(set) var signingIn = false
    @Published private(set) var metadataRevision = UUID()
    @Published private var accountsNeedingKeychainAccess: Set<UUID> = []
    @Published var message: String?

    private(set) var catalogs: [Catalog] = []
    private(set) var saved: [Media] = []
    private(set) var continueWatching: [Media] = []

    private let folder: URL
    private let defaults: UserDefaults
    private var pending: [String: JSON] = [:]
    private var loadTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var sourceTask: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    private var syncTasks: [UUID: Task<Void, Never>] = [:]
    private var accountKeyReads: [UUID: Task<String?, Never>] = [:]
    private var started = false
    private var sourceMedia: Media?
    private var sourceEpisode: Episode?
    private var sourceOffset: Double?
    private var lockedAtLaunch: Bool

    init(folder: URL? = nil, defaults: UserDefaults = .standard, initialProfile: Profile? = nil) {
        self.defaults = defaults
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Alder", isDirectory: true)
        let prior = defaults.data(forKey: "profiles").flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        let profiles = initialProfile.map { [$0] } ?? (prior.isEmpty ? [Profile(name: "Guest")] : prior)
        let selected = defaults.string(forKey: "selectedProfile").flatMap(UUID.init(uuidString:))
            .flatMap { id in profiles.first { $0.id == id } } ?? profiles[0]
        self.profiles = profiles
        self.selected = selected.id
        self.tab = selected.preferences.defaultTab
        lockedAtLaunch = selected.locked
        if selected.locked { sheet = .profiles }
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    var profile: Profile { profiles.first { $0.id == selected } ?? profiles[0] }
    var preferences: Preferences { profile.preferences }
    var canDismissProfiles: Bool { !lockedAtLaunch }
    var needsStremioKeychainAccess: Bool { accountsNeedingKeychainAccess.contains(selected) }
    var tmdb: TMDB? {
        get async {
            let id = selected
            guard let token = await Keychain.readInBackground("tmdb-\(id)"), selected == id else { return nil }
            return TMDB(token: token, language: preferences.metadataLanguage ?? "", region: Locale.current.region?.identifier ?? "US")
        }
    }
    var tabs: [Tab] {
        let order = unique(preferences.tabOrder + Tab.allCases, by: \.id)
        return order.filter { option in
            guard option == .home || option == .live || !preferences.hiddenTabs.contains(option) else { return false }
            if option == .anime { return catalogs.contains { $0.isAnime && $0.browsable } }
            return true
        }
    }
    private func indexLibrary() {
        var watchList: [(media: Media, date: String)] = []
        var inProgress: [(media: Media, date: String)] = []
        for item in library.values {
            let isSaved = !item.flag("removed")
            let canResume = (isSaved || item.flag("temp")) && item.text("type") != "other"
            let watchDate = canResume ? WatchHistory.continueDate(item) : nil
            guard isSaved || watchDate != nil, let media = Media(item) else { continue }
            if isSaved { watchList.append((media, item.text("_mtime") ?? "")) }
            if let watchDate { inProgress.append((media, watchDate)) }
        }
        saved = watchList.sorted { $0.date > $1.date }.map(\.media)
        continueWatching = inProgress.sorted { $0.date > $1.date }.map(\.media)
    }

    func start() {
        guard !lockedAtLaunch, !started else { return }
        started = true
        persistProfiles()
        readLibrary()
        refresh()
    }

    func refresh() {
        guard !lockedAtLaunch else { return }
        if !started { start(); return }
        loadTask?.cancel()
        let id = selected
        let linked = profile.linked
        let manual = (readJSON("addons", profile: id)["items"] as? [JSON] ?? []).compactMap(Addon.init)
        let cached = (readJSON("synced-addons", profile: id)["items"] as? [JSON] ?? []).compactMap(Addon.init)
        loading = rows.isEmpty
        loadTask = Task {
            async let account = loadLinkedAccount(for: id, linked: linked)
            let defaultAddon = try? await Service.manifest(Service.cinemeta)
            guard selected == id, !Task.isCancelled else { return }

            func combined(_ accountAddons: [Addon]) -> [Addon] {
                var installed = unique(accountAddons + manual, by: \.key)
                if let defaultAddon, !installed.contains(where: { $0.id == defaultAddon.id }) { installed.append(defaultAddon) }
                return installed
            }

            // Keychain authorization can stay open while the user browses cached catalogs.
            let offline = combined(cached)
            await loadCatalogs(offline, for: id)
            guard let snapshot = await account, selected == id, profile.linked, !Task.isCancelled else { return }

            if let entries = snapshot.library {
                let items = entries.compactMap { item in item.text("_id").map { ($0, item) } }
                var cloud = Dictionary(items, uniquingKeysWith: { _, latest in latest })
                for (key, item) in pending {
                    if isNewer(item, than: cloud[key]) { cloud[key] = item }
                }
                library = cloud
                persistLibrary()
            }
            scheduleSync(using: snapshot.key)
            if let fresh = snapshot.addons {
                writeJSON(["items": fresh.map(\.descriptor)], "synced-addons", profile: id)
                let online = combined(fresh)
                let same = online.count == offline.count && zip(online, offline).allSatisfy { pair in
                    NSDictionary(dictionary: pair.0.descriptor).isEqual(to: pair.1.descriptor)
                }
                if !same { await loadCatalogs(online, for: id) }
            }
        }
    }

    private func loadCatalogs(_ installed: [Addon], for id: UUID) async {
        guard selected == id, !Task.isCancelled else { return }
        addons = installed
        if !tabs.contains(tab) { tab = .home }
        let preferred = catalogs.filter { $0.browsable && $0.catalogID != "year" }
        loadingLive = true
        let liveCatalogs = preferred.filter(\.isLive)
        async let live = Service.rows(liveCatalogs, limit: liveCatalogs.count) { partial in
            await MainActor.run {
                guard self.selected == id, !Task.isCancelled else { return }
                self.liveRows = partial
            }
        }
        let featured = await Service.rows(preferred.filter { !$0.isLive })
        guard selected == id, !Task.isCancelled else { return }
        rows = featured
        loading = false
        let completed = await live
        guard selected == id, !Task.isCancelled else { return }
        liveRows = completed
        loadingLive = false
        rows += completed
    }

    private func accountKey(for id: UUID) async -> String? {
        guard profiles.contains(where: { $0.id == id && $0.linked }) else { return nil }
        let read: Task<String?, Never>
        if let existing = accountKeyReads[id] {
            read = existing
        } else {
            // Keep the result for this app session, including when access was declined.
            read = Task { await Keychain.readInBackground("auth-\(id)") }
            accountKeyReads[id] = read
        }
        let key = await read.value
        guard accountKeyReads[id] == read else { return nil }
        if key == nil, !accountsNeedingKeychainAccess.contains(id) {
            accountsNeedingKeychainAccess.insert(id)
        }
        return key
    }

    func retryStremioKeychainAccess() {
        guard profile.linked, needsStremioKeychainAccess else { return }
        accountKeyReads[selected] = nil
        accountsNeedingKeychainAccess.remove(selected)
        refresh()
    }

    private func loadLinkedAccount(for id: UUID, linked: Bool) async -> (key: String, addons: [Addon]?, library: [JSON]?)? {
        guard linked, let key = await accountKey(for: id), !Task.isCancelled else { return nil }
        async let addons = Self.loadAccountAddons(key: key)
        async let library = Self.loadAccountLibrary(key: key)
        return await (key, addons, library)
    }

    nonisolated private static func loadAccountAddons(key: String?) async -> [Addon]? {
        guard let key else { return nil }
        return try? await Service.addons(key)
    }

    nonisolated private static func loadAccountLibrary(key: String?) async -> [JSON]? {
        guard let key else { return nil }
        return try? await Service.library(key)
    }

    func addAddon(_ address: String) async throws {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = webURL(input.hasPrefix("stremio://") ? "https://" + input.dropFirst("stremio://".count) : input)
        else { throw ServiceError("Enter an HTTPS add-on manifest URL. HTTP is available for add-ons on this Mac.") }
        let id = selected
        let addon = try await Service.manifest(url)
        guard selected == id else { return }
        var manual = readJSON("addons", profile: id).objects("items")
        manual.removeAll { $0.object("manifest").text("id") == addon.id }
        manual.append(addon.descriptor)
        writeJSON(["items": manual], "addons", profile: id)
        refresh()
    }

    func isManual(_ addon: Addon) -> Bool {
        readJSON("addons", profile: selected).objects("items").contains { $0.object("manifest").text("id") == addon.id }
    }

    func removeAddon(_ addon: Addon) {
        let manual = readJSON("addons", profile: selected).objects("items")
            .filter { $0.object("manifest").text("id") != addon.id }
        writeJSON(["items": manual], "addons", profile: selected)
        refresh()
    }

    func set<T>(_ keyPath: WritableKeyPath<Preferences, T>, _ value: T) {
        updateProfile { $0.preferences[keyPath: keyPath] = value }
    }

    func setMetadataToken(_ token: String) throws {
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { try Keychain.delete("tmdb-\(selected)") }
        else { try Keychain.write("tmdb-\(selected)", cleaned) }
        metadataRevision = UUID()
    }

    func resolvedDetails(_ media: Media) async -> Media {
        let resolved = await Service.details(media, addons: addons)
        if let language = preferences.metadataLanguage, !language.isEmpty, !language.hasPrefix("en"), let tmdb = await tmdb {
            return await tmdb.localized(resolved)
        }
        return resolved
    }

    func updateProfile(_ update: (inout Profile) -> Void) {
        guard let index = profiles.firstIndex(where: { $0.id == selected }) else { return }
        update(&profiles[index])
        persistProfiles()
    }

    func addProfile(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, profiles.count < 5 else { return }
        let profile = Profile(name: String(clean.prefix(30)))
        profiles.append(profile)
        try? switchProfile(profile, pin: "")
    }

    func switchProfile(_ profile: Profile, pin: String) throws {
        if profile.locked {
            guard let hash = Keychain.read("pin-\(profile.id)"), hash == pinHash(pin, id: profile.id) else {
                throw ServiceError("That PIN is incorrect.")
            }
        }
        lockedAtLaunch = false
        loadTask?.cancel()
        detailTask?.cancel()
        cancelSources()
        cancelSignIn()
        selected = profile.id
        tab = profile.preferences.defaultTab
        rows = []
        liveRows = []
        loadingLive = true
        addons = []
        detail = nil
        sheet = nil
        persistProfiles()
        readLibrary()
        refresh()
    }

    func setPIN(_ pin: String, oldPIN: String) throws {
        let key = "pin-\(selected)"
        if profile.locked, Keychain.read(key) != pinHash(oldPIN, id: selected) { throw ServiceError("The current PIN is incorrect.") }
        if pin.isEmpty {
            try Keychain.delete(key)
            updateProfile { $0.locked = false }
            return
        }
        guard (4...8).contains(pin.count), pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw ServiceError("Use four to eight digits for your PIN.")
        }
        try Keychain.write(key, pinHash(pin, id: selected))
        updateProfile { $0.locked = true }
    }

    private func pinHash(_ pin: String, id: UUID) -> String {
        SHA256.hash(data: Data("\(id):\(pin)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func signIn() {
        cancelSignIn()
        let id = selected
        signingIn = true
        linkTask = Task {
            defer {
                if selected == id && !Task.isCancelled { signingIn = false; deviceLink = nil }
            }
            do {
                let link = try await Service.startSignIn()
                try Task.checkCancellation()
                deviceLink = link
                for _ in 0..<90 {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    if let key = try await Service.checkSignIn(link.code) {
                        try Task.checkCancellation()
                        guard id == selected else { return }
                        try Keychain.write("auth-\(id)", key)
                        accountKeyReads[id] = Task { key }
                        accountsNeedingKeychainAccess.remove(id)
                        updateProfile { $0.linked = true }
                        refresh()
                        return
                    }
                }
                message = "The Stremio sign-in code expired. Request a new one to try again."
            } catch where !Task.isCancelled { message = error.localizedDescription }
            catch {}
        }
    }

    func cancelSignIn() {
        linkTask?.cancel()
        linkTask = nil
        deviceLink = nil
        signingIn = false
    }

    func signOut() {
        do { try Keychain.delete("auth-\(selected)") }
        catch { message = error.localizedDescription; return }
        accountKeyReads[selected] = nil
        accountsNeedingKeychainAccess.remove(selected)
        syncTasks[selected]?.cancel()
        pending = [:]
        persistLibrary()
        updateProfile { $0.linked = false }
        writeJSON([:], "synced-addons", profile: selected)
        refresh()
    }

    func show(_ media: Media) {
        detailTask?.cancel()
        detail = media
        detailsLoading = true
        detailTask = Task {
            let full = await resolvedDetails(media)
            guard !Task.isCancelled, detail?.key == media.key else { return }
            detail = full
            detailsLoading = false
        }
    }

    func closeDetail() {
        detailTask?.cancel()
        detail = nil
    }

    func preferredEpisode(for media: Media) -> Episode? {
        guard !media.isLive else { return nil }
        let state = WatchHistory.state(library[media.id])
        let episodes = media.episodeOrder
        if let saved = state.text("video_id"), let match = episodes.first(where: { $0.id == saved && $0.available }) { return match }
        return episodes.first(where: \.available)
    }

    func nextEpisode(after episode: Episode?, in media: Media) -> Episode? {
        guard let episode, let index = media.episodeOrder.firstIndex(where: { $0.id == episode.id }),
              index + 1 < media.episodeOrder.count else { return nil }
        let next = media.episodeOrder[index + 1]
        return next.available ? next : nil
    }

    func play(_ media: Media, episode: Episode?, choose: Bool = false, startOver: Bool = false) {
        guard episode?.available ?? true else { return }
        cancelSources()
        sourceMedia = media
        sourceEpisode = episode
        sourceOffset = startOver ? 0 : nil
        finding = true
        sourceNotes = []
        sourceList = []
        let asks = choose || preferences.askForSource
        if asks { sheet = .sources }
        let providers = addons
        sourceTask = Task {
            var hasTorrents = false
            await Service.streams(media, video: episode?.id ?? media.id, addons: providers) { sources, errors in
                guard !Task.isCancelled else { return }
                self.sourceList = self.ranked(sources)
                self.sourceNotes = errors
                hasTorrents = sources.contains(where: \.isTorrent)
            }
            guard !Task.isCancelled else { return }
            if providers.allSatisfy({ !$0.serves("stream", media.type, episode?.id ?? media.id) }) {
                sourceNotes.append("Connect a Stremio account with stream add-ons, or add a manifest in Settings → Add-ons.")
            } else if !preferences.peerToPeer && hasTorrents {
                sourceNotes.append("P2P sources are available. Enable them in Settings → Streams to use them.")
            }
            finding = false
            if !asks, sheet != .sources, let best = sourceList.first(where: { !$0.isExternal && !$0.isTorrent }) ?? sourceList.first(where: { !$0.isExternal }) {
                useSource(best)
            } else { sheet = .sources }
        }
    }

    func useSource(_ source: Source) {
        guard let media = sourceMedia else { return }
        if source.isExternal, let url = source.external {
            NSWorkspace.shared.open(url)
            return
        }
        cancelSources()
        let candidates = [source] + sourceList.filter { $0.id != source.id && !$0.isExternal }
        playback = PlaybackRequest(media: media, episode: sourceEpisode, sources: candidates,
                                   offset: sourceOffset ?? WatchHistory.resume(library[media.id], video: sourceEpisode?.id ?? media.id))
        sheet = nil
    }

    func openFile(_ url: URL) {
        guard !lockedAtLaunch, url.isFileURL else { return }
        guard let media = Media(["id": "local:" + url.path, "type": "other", "name": url.deletingPathExtension().lastPathComponent]),
              let source = Source(["name": url.lastPathComponent], addon: "Local file", localFile: url) else { return }
        playback = PlaybackRequest(media: media, episode: nil, sources: [source],
                                   offset: WatchHistory.resume(library[media.id], video: media.id))
        sheet = nil
    }

    func cancelSources() {
        sourceTask?.cancel()
        sourceTask = nil
        finding = false
        if sheet == .sources { sheet = nil }
    }

    private func ranked(_ all: [Source]) -> [Source] {
        let settings = preferences
        let screenHeight = NSScreen.main.map { Int($0.frame.height * $0.backingScaleFactor) } ?? 1080
        let limit = settings.maxHeight > 0 ? settings.maxHeight : (screenHeight >= 1900 ? 2160 : screenHeight >= 950 ? 1080 : 720)
        return all.enumerated().filter { _, source in
            (settings.peerToPeer || !source.isTorrent)
                && (settings.maxHeight == 0 || source.height <= settings.maxHeight)
                && (settings.maxGB == 0 || source.size <= settings.maxGB * 1_000_000_000)
        }.sorted { left, right in
            func rank(_ pair: (offset: Int, element: Source)) -> (Int, Int, Int, Int, Int, Int) {
                let source = pair.element
                let priority = source.isExternal ? 3 : source.isTorrent ? 2 : source.cam ? 1 : 0
                let fits = source.height == 0 || source.height <= limit ? 0 : 1
                let audio = settings.audioLanguage.isEmpty ? 0 :
                    (source.description.localizedCaseInsensitiveContains(settings.audioLanguage) ? 0 : 1)
                let quality = settings.sourceChoice == .fast ? (source.height == 0 ? 720 : source.height)
                    : settings.sourceChoice == .balanced ? abs(1080 - (source.height == 0 ? 720 : source.height)) : -source.height
                let weight = settings.sourceChoice == .fast ? source.size : -source.seeders
                return (priority, fits, audio, quality, weight, pair.offset)
            }
            return rank(left) < rank(right)
        }.map(\.element)
    }

    func isSaved(_ media: Media) -> Bool { library[media.id].map { !$0.flag("removed") } ?? false }

    func toggleSaved(_ media: Media) {
        var item = library[media.id] ?? WatchHistory.newItem(media)
        item["removed"] = isSaved(media)
        item["temp"] = false
        updateItem(item, id: media.id)
    }

    func hideContinue(_ media: Media) {
        guard var item = library[media.id] else { return }
        var state = WatchHistory.state(item)
        state["timeOffset"] = 0
        item["state"] = state
        updateItem(item, id: media.id)
    }

    func markWatched(_ media: Media, episodes: [Episode], watched: Bool) {
        var item = library[media.id] ?? WatchHistory.newItem(media)
        var state = WatchHistory.state(item)
        if episodes.isEmpty {
            state["flaggedWatched"] = watched ? 1 : 0
            state["timesWatched"] = watched ? max(1, state.int("timesWatched")) : 0
            if watched { state["timeOffset"] = 0 }
        } else {
            let previous = WatchHistory.watched(item, videos: media.episodeOrder)
            let marked = Set(episodes.map(\.id))
            let result = watched ? previous.union(marked) : previous.subtracting(marked)
            state["watched"] = WatchHistory.watchedField(result, videos: media.episodeOrder)
            state["timesWatched"] = result.count
            if watched, let id = state.text("video_id"), marked.contains(id) { state["timeOffset"] = 0 }
        }
        item["state"] = state
        updateItem(item, id: media.id)
    }

    func recordProgress(_ request: PlaybackRequest, time: Double, duration: Double, finished: Bool = false) {
        guard time.isFinite, duration.isFinite, time >= 1, time < Double(Int.max / 2000),
              duration >= 0, duration < Double(Int.max / 2000), !request.media.isLive else { return }
        let id = request.media.id
        var item = library[id] ?? WatchHistory.newItem(request.media)
        if item.flag("removed"), !request.media.isLive { item["temp"] = true }
        var state = WatchHistory.state(item)
        let oldTime = state.text("video_id") == request.video ? state.int("timeOffset") : 0
        let milliseconds = Int(time * 1000)
        let played = max(0, milliseconds - oldTime)
        let alreadyWatched = WatchHistory.watched(item, videos: request.media.episodeOrder)
        state["lastWatched"] = timestamp()
        state["video_id"] = request.video
        state["duration"] = Int(duration * 1000)
        state["timeOffset"] = milliseconds
        state["timeWatched"] = max(milliseconds, state.int("timeWatched"))
        state["overallTimeWatched"] = state.int("overallTimeWatched") + min(played, 60_000)
        if duration > 0, time / duration >= 0.7 || finished {
            if request.episode != nil {
                let updated = alreadyWatched.union([request.video])
                state["watched"] = WatchHistory.watchedField(updated, videos: request.media.episodeOrder)
                state["timesWatched"] = updated.count
            } else if state.int("flaggedWatched") == 0 {
                state["flaggedWatched"] = 1
                state["timesWatched"] = state.int("timesWatched") + 1
            }
        }
        if finished || (duration > 0 && time / duration >= 0.9) {
            if let next = nextEpisode(after: request.episode, in: request.media) {
                state["video_id"] = next.id
                state["timeOffset"] = 1
                state["duration"] = 0
                state["timeWatched"] = 0
            } else { state["timeOffset"] = 0 }
        }
        item["state"] = state
        updateItem(item, id: id, synchronize: request.media.type != "other")
    }

    private func updateItem(_ item: JSON, id: String, synchronize: Bool = true) {
        var item = item
        item["_mtime"] = timestamp()
        library[id] = item
        if synchronize, profile.linked { pending[id] = item }
        persistLibrary()
        if synchronize { scheduleSync() }
    }

    private func isNewer(_ item: JSON, than other: JSON?) -> Bool {
        guard let other, let otherDate = parseDate(other.text("_mtime")) else { return true }
        return (parseDate(item.text("_mtime")) ?? .distantPast) >= otherDate
    }

    private func scheduleSync(using knownKey: String? = nil) {
        let id = selected
        guard syncTasks[id] == nil, !pending.isEmpty, profile.linked else { return }
        syncTasks[id] = Task {
            defer { syncTasks[id] = nil }
            let key: String?
            if let knownKey { key = knownKey } else { key = await accountKey(for: id) }
            guard let key else { return }
            while selected == id, !pending.isEmpty, !Task.isCancelled {
                let batch = pending
                do {
                    let existing = try await Service.library(key, ids: Array(batch.keys))
                    let remote = Dictionary(existing.compactMap { item in item.text("_id").map { ($0, item) } },
                                            uniquingKeysWith: { _, latest in latest })
                    let changes = batch.values.filter { isNewer($0, than: remote[$0.text("_id") ?? ""]) }
                    try Task.checkCancellation()
                    if !changes.isEmpty { try await Service.saveLibrary(changes, key: key) }
                    guard !Task.isCancelled else { return }
                    if selected == id {
                        var mergedLibrary: [String: JSON]?
                        for (id, row) in batch where pending[id]?.text("_mtime") == row.text("_mtime") {
                            pending.removeValue(forKey: id)
                            if let newer = remote[id], !isNewer(row, than: newer) {
                                if mergedLibrary == nil { mergedLibrary = library }
                                mergedLibrary?[id] = newer
                            }
                        }
                        if let mergedLibrary { library = mergedLibrary }
                        persistLibrary()
                    } else {
                        var disk = readJSON("pending", profile: id)
                        for (title, row) in batch where (disk[title] as? JSON)?.text("_mtime") == row.text("_mtime") {
                            disk.removeValue(forKey: title)
                        }
                        writeJSON(disk, "pending", profile: id)
                    }
                } catch { return }
            }
        }
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: "profiles") }
        defaults.set(selected.uuidString, forKey: "selectedProfile")
    }

    private func persistLibrary() {
        writeJSON(library, "library", profile: selected)
        writeJSON(pending, "pending", profile: selected)
    }

    private func readLibrary() {
        library = readJSON("library", profile: selected).compactMapValues { $0 as? JSON }
        pending = readJSON("pending", profile: selected).compactMapValues { $0 as? JSON }
    }

    private func location(_ name: String, profile: UUID) -> URL {
        folder.appendingPathComponent("\(profile.uuidString)-\(name).json")
    }

    private func readJSON(_ name: String, profile: UUID) -> JSON {
        guard let data = try? Data(contentsOf: location(name, profile: profile)) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:]
    }

    private func writeJSON(_ object: JSON, _ name: String, profile: UUID) {
        let url = location(name, profile: profile)
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            message = "Alder could not save \(name) on this Mac."
        }
    }
}
