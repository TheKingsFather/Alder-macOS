import AppKit
import AVFoundation
import AVKit
import Security
import SwiftUI

struct VideoTrack: Identifiable {
    let id: Int32
    let name: String
}

struct VideoState {
    var time = 0.0
    var duration = 0.0
    var playing = false
    var ready = false
    var failed = false
    var ended = false
}

@MainActor
protocol VideoEngine: AnyObject {
    var view: NSView { get }
    var state: VideoState { get }
    var seekable: Bool { get }
    var audioTracks: [VideoTrack] { get }
    var subtitleTracks: [VideoTrack] { get }
    var audioID: Int32 { get }
    var subtitleID: Int32 { get }
    var supportsExternalSubtitles: Bool { get }
    func start(url: URL, headers: [String: String], settings: Preferences)
    func stop()
    func seek(_ time: Double)
    func pause(_ paused: Bool)
    func rate(_ speed: Double)
    func volume(_ value: Double)
    func picture(_ mode: String, size: CGSize)
    func audio(_ id: Int32)
    func subtitle(_ id: Int32)
    func subtitleFile(_ url: URL)
    func subtitleDelay(_ delay: Double)
}

@MainActor
final class AppleVideo: VideoEngine {
    private let player = AVPlayer()
    private let surface = AVPlayerView()
    private var speed = 1.0
    private var expectedToPlay = true
    private var selectionTask: Task<Void, Never>?
    private var audioGroup: AVMediaSelectionGroup?
    private var subtitlesGroup: AVMediaSelectionGroup?
    var view: NSView { surface }

    init() {
        surface.controlsStyle = .none
        surface.player = player
        surface.videoGravity = .resizeAspect
        player.automaticallyWaitsToMinimizeStalling = true
    }

    var state: VideoState {
        guard let item = player.currentItem else { return VideoState() }
        let duration = item.duration.seconds.isFinite ? item.duration.seconds : 0
        let time = item.currentTime().seconds.isFinite ? item.currentTime().seconds : 0
        let error = item.status == .failed || player.error != nil
        return VideoState(time: time, duration: duration, playing: player.timeControlStatus == .playing,
                          ready: item.status == .readyToPlay, failed: error, ended: duration > 0 && time >= duration - 0.25)
    }

    var seekable: Bool { !(player.currentItem?.seekableTimeRanges.isEmpty ?? true) }
    var audioTracks: [VideoTrack] { options(audioGroup) }
    var subtitleTracks: [VideoTrack] { options(subtitlesGroup) }
    var audioID: Int32 { selected(audioGroup) }
    var subtitleID: Int32 { selected(subtitlesGroup) }
    var supportsExternalSubtitles: Bool { false }

    private func options(_ group: AVMediaSelectionGroup?) -> [VideoTrack] {
        (group?.options ?? []).enumerated().map { VideoTrack(id: Int32($0.offset), name: $0.element.displayName) }
    }

    private func selected(_ group: AVMediaSelectionGroup?) -> Int32 {
        guard let group, let option = player.currentItem?.currentMediaSelection.selectedMediaOption(in: group),
              let index = group.options.firstIndex(of: option) else { return -1 }
        return Int32(index)
    }

    private func select(_ id: Int32, _ group: AVMediaSelectionGroup?) {
        guard let group else { return }
        let options = group.options
        player.currentItem?.select(options.indices.contains(Int(id)) ? options[Int(id)] : nil, in: group)
    }

    func start(url: URL, headers: [String: String], settings: Preferences) {
        let options: [String: Any]? = headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        speed = settings.speed
        expectedToPlay = true
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            async let audio = try? asset.loadMediaSelectionGroup(for: .audible)
            async let subtitles = try? asset.loadMediaSelectionGroup(for: .legible)
            let groups = await (audio, subtitles)
            guard !Task.isCancelled, let self else { return }
            self.audioGroup = groups.0
            self.subtitlesGroup = groups.1
            if !settings.autoSubtitles { self.subtitle(-1) }
        }
        player.playImmediately(atRate: Float(speed))
    }

    func stop() {
        expectedToPlay = false
        selectionTask?.cancel()
        audioGroup = nil
        subtitlesGroup = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
    func seek(_ time: Double) { player.seek(to: CMTime(seconds: max(0, time), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
    func pause(_ paused: Bool) {
        expectedToPlay = !paused
        if paused { player.pause() } else { player.playImmediately(atRate: Float(speed)) }
    }
    func rate(_ speed: Double) {
        self.speed = speed
        if expectedToPlay { player.rate = Float(speed) }
    }
    func volume(_ value: Double) { player.volume = Float(value) }
    func picture(_ mode: String, size: CGSize) {
        surface.videoGravity = mode == "Zoom" ? .resizeAspectFill : mode == "Stretch" ? .resize : .resizeAspect
    }
    func audio(_ id: Int32) { select(id, audioGroup) }
    func subtitle(_ id: Int32) { select(id, subtitlesGroup) }
    func subtitleFile(_ url: URL) {}
    func subtitleDelay(_ delay: Double) {}
}

@MainActor
final class VLCVideo: VideoEngine {
    private let library: VLCLibrary
    private let instance: OpaquePointer
    private let player: OpaquePointer
    private let surface: NSView
    private var running = false
    private var trackReadAllowed = false
    var view: NSView { surface }

    static func make() async -> VLCVideo? {
        guard let library = await VLCLibrary.shared.value, !Task.isCancelled else { return nil }
        return VLCVideo(library: library)
    }

    private init?(library: VLCLibrary) {
        guard let create = library.load("libvlc_new", Create.self),
              let makePlayer = library.load("libvlc_media_player_new", MakePlayer.self),
              let setView = library.load("libvlc_media_player_set_nsobject", SetView.self) else { return nil }
        let arguments = ["--ignore-config", "--quiet", "--no-video-title-show", "--no-osd", "--no-keyboard-events", "--no-mouse-events", "--vout=macosx"]
        let strings = arguments.map { strdup($0).map { UnsafePointer($0) } }
        defer { strings.forEach { if let pointer = $0 { free(UnsafeMutablePointer(mutating: pointer)) } } }
        guard let instance = strings.withUnsafeBufferPointer({ create(Int32($0.count), $0.baseAddress) }) else { return nil }
        guard let player = makePlayer(instance) else {
            library.load("libvlc_release", Release.self)?(instance)
            return nil
        }
        self.library = library
        self.instance = instance
        self.player = player
        self.surface = VideoSurface()
        setView(player, Unmanaged.passUnretained(surface).toOpaque())
    }

    deinit {
        let library = library, player = player, instance = instance, surface = surface
        DispatchQueue.global(qos: .utility).async {
            withExtendedLifetime(surface) {
                library.load("libvlc_media_player_stop", Release.self)?(player)
                library.load("libvlc_media_player_set_nsobject", SetView.self)?(player, nil)
                library.load("libvlc_media_player_release", Release.self)?(player)
                library.load("libvlc_release", Release.self)?(instance)
            }
        }
    }

    var state: VideoState {
        let value = library.load("libvlc_media_player_get_state", GetInt.self)?(player) ?? 0
        let duration = library.load("libvlc_media_player_get_length", GetLong.self)?(player) ?? 0
        let time = library.load("libvlc_media_player_get_time", GetLong.self)?(player) ?? 0
        trackReadAllowed = value == 3 || value == 4
        return VideoState(time: Double(max(0, time)) / 1000, duration: Double(max(0, duration)) / 1000,
                          playing: value == 3, ready: trackReadAllowed, failed: value == 7, ended: value == 6)
    }

    var seekable: Bool { (library.load("libvlc_media_player_is_seekable", GetInt.self)?(player) ?? 0) != 0 }
    var audioTracks: [VideoTrack] { tracks("libvlc_audio_get_track_description") }
    var subtitleTracks: [VideoTrack] { tracks("libvlc_video_get_spu_description") }
    var audioID: Int32 { library.load("libvlc_audio_get_track", GetInt.self)?(player) ?? -1 }
    var subtitleID: Int32 { library.load("libvlc_video_get_spu", GetInt.self)?(player) ?? -1 }
    var supportsExternalSubtitles: Bool { true }

    private func tracks(_ symbol: String) -> [VideoTrack] {
        guard trackReadAllowed,
              let list = library.load(symbol, GetTracks.self)?(player) else { return [] }
        defer { library.load("libvlc_track_description_list_release", FreeTracks.self)?(list) }

        // VLC 3's public track description is { int, char *, next * }.
        let pointerAlignment = MemoryLayout<UnsafeRawPointer>.alignment
        var node: UnsafeRawPointer? = list
        var values: [VideoTrack] = []
        while let entry = node, values.count < 128 {
            let id = entry.load(as: Int32.self)
            let name = entry.load(fromByteOffset: pointerAlignment, as: UnsafePointer<CChar>?.self)
            node = entry.load(fromByteOffset: pointerAlignment * 2, as: UnsafeRawPointer?.self)
            values.append(VideoTrack(id: id, name: name.flatMap { String(validatingUTF8: $0) } ?? "Track \(id)"))
        }
        return values.filter { $0.id >= 0 }
    }

    func start(url: URL, headers: [String: String], settings: Preferences) {
        guard !running, let create = library.load("libvlc_media_new_location", NewMedia.self),
              let media = url.absoluteString.withCString({ create(instance, $0) }) else { return }
        let option = library.load("libvlc_media_add_option", SetString.self)
        func mediaOption(_ value: String) { value.withCString { option?(media, $0) } }
        mediaOption(":network-caching=1800")
        if !settings.audioLanguage.isEmpty { mediaOption(":audio-language=\(settings.audioLanguage)") }
        if settings.autoSubtitles && !settings.subtitleLanguage.isEmpty { mediaOption(":sub-language=\(settings.subtitleLanguage)") }
        for (header, value) in headers {
            guard !value.contains("\n"), !value.contains("\r") else { continue }
            switch header.lowercased() {
            case "user-agent": mediaOption(":http-user-agent=\(value)")
            case "referer": mediaOption(":http-referrer=\(value)")
            default: break
            }
        }
        let size = settings.subtitlesSize == 125 ? 14 : settings.subtitlesSize == 75 ? 22 : 17
        mediaOption(":freetype-rel-fontsize=\(size)")
        let color = settings.subtitlesColor == "Gray" ? 0xC7C7C7 : settings.subtitlesColor == "Gold" ? 0xF3D9B1 : 0xFFFFFF
        mediaOption(":freetype-color=\(color)")
        library.load("libvlc_media_player_set_media", SetMedia.self)?(player, media)
        library.load("libvlc_media_release", Release.self)?(media)
        running = library.load("libvlc_media_player_play", GetInt.self)?(player) == 0
    }

    func stop() { if running { pause(true) } }
    func seek(_ time: Double) { library.load("libvlc_media_player_set_time", SetLong.self)?(player, Int64(max(0, time) * 1000)) }
    func pause(_ paused: Bool) { library.load("libvlc_media_player_set_pause", SetInt.self)?(player, paused ? 1 : 0) }
    func rate(_ speed: Double) { _ = library.load("libvlc_media_player_set_rate", SetFloatResult.self)?(player, Float(speed)) }
    func volume(_ value: Double) { _ = library.load("libvlc_audio_set_volume", SetIntResult.self)?(player, Int32(value * 100)) }
    func picture(_ mode: String, size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }
        let aspect = library.load("libvlc_video_set_aspect_ratio", SetString.self)
        let crop = library.load("libvlc_video_set_crop_geometry", SetString.self)
        let ratio = "\(Int(size.width)):\(Int(size.height))"
        aspect?(player, nil)
        crop?(player, nil)
        if mode == "Zoom" { ratio.withCString { crop?(player, $0) } }
        if mode == "Stretch" { ratio.withCString { aspect?(player, $0) } }
    }
    func audio(_ id: Int32) { _ = library.load("libvlc_audio_set_track", SetIntResult.self)?(player, id) }
    func subtitle(_ id: Int32) { _ = library.load("libvlc_video_set_spu", SetIntResult.self)?(player, id) }
    func subtitleFile(_ url: URL) {
        _ = url.absoluteString.withCString { library.load("libvlc_media_player_add_slave", AddSlave.self)?(player, 0, $0, true) }
    }
    func subtitleDelay(_ delay: Double) {
        _ = library.load("libvlc_video_set_spu_delay", SetLongResult.self)?(player, Int64(delay * 1_000_000))
    }

    private typealias Create = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> OpaquePointer?
    private typealias MakePlayer = @convention(c) (OpaquePointer?) -> OpaquePointer?
    private typealias Release = @convention(c) (OpaquePointer?) -> Void
    private typealias SetView = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Void
    private typealias NewMedia = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> OpaquePointer?
    private typealias SetMedia = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void
    private typealias GetInt = @convention(c) (OpaquePointer?) -> Int32
    private typealias GetLong = @convention(c) (OpaquePointer?) -> Int64
    private typealias GetTracks = @convention(c) (OpaquePointer?) -> UnsafeRawPointer?
    private typealias FreeTracks = @convention(c) (UnsafeRawPointer?) -> Void
    private typealias SetLong = @convention(c) (OpaquePointer?, Int64) -> Void
    private typealias SetLongResult = @convention(c) (OpaquePointer?, Int64) -> Int32
    private typealias SetInt = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias SetIntResult = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias SetFloatResult = @convention(c) (OpaquePointer?, Float) -> Int32
    private typealias SetString = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void
    private typealias AddSlave = @convention(c) (OpaquePointer?, Int32, UnsafePointer<CChar>?, Bool) -> Int32
}

enum TrustedPlayer {
    static func verifiedBundle(for choice: PlayerChoice) -> URL? {
        let identifier: String
        let team: String
        switch choice {
        case .vlc: (identifier, team) = ("org.videolan.vlc", "75GAHG3SZQ")
        case .iina: (identifier, team) = ("com.colliderli.iina", "67CQ77V27R")
        case .alder: return nil
        }
        let bundle = (NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
            ?? URL(fileURLWithPath: "/Applications/\(choice.rawValue).app")).resolvingSymlinksInPath()
        let rule = """
            anchor apple generic and identifier "\(identifier)" and certificate leaf[subject.OU] = "\(team)" \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
            """
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
        return bundle
    }
}

private final class VLCLibrary: @unchecked Sendable {
    static let shared = Task.detached(priority: .userInitiated) { VLCLibrary() }
    private let handle: UnsafeMutableRawPointer

    private init?() {
        guard let bundle = TrustedPlayer.verifiedBundle(for: .vlc) else { return nil }
        let root = bundle.appendingPathComponent("Contents/MacOS").path
        guard let core = dlopen(root + "/lib/libvlccore.9.dylib", RTLD_NOW | RTLD_GLOBAL) else { return nil }
        guard let handle = dlopen(root + "/lib/libvlc.5.dylib", RTLD_NOW | RTLD_LOCAL) else {
            dlclose(core)
            return nil
        }
        self.handle = handle
        setenv("VLC_PLUGIN_PATH", root + "/plugins", 1)
    }

    func load<T>(_ name: String, _ type: T.Type) -> T? {
        guard let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
}

private final class VideoSurface: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
struct VideoContainer: NSViewRepresentable {
    let surface: NSView
    func makeNSView(context: Context) -> NSView { surface }
    func updateNSView(_ view: NSView, context: Context) {}
}
