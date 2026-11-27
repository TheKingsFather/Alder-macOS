import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PlayerController: ObservableObject {
    @Published var engine: (any VideoEngine)?
    @Published private(set) var state = VideoState()
    @Published private(set) var index = 0
    @Published private(set) var status = "Starting playback…"
    @Published private(set) var failure: String?
    @Published private(set) var subtitles: [Subtitle] = []
    @Published private(set) var intro: IntroSegment?
    @Published var controls = true
    @Published var drawer: String?
    @Published var subtitleDelay = 0.0
    @Published var volume = 1.0
    @Published var sleepAfterEpisode = false
    @Published var pickedSubtitle: String?
    @Published var pickedAudio: Int32?
    @Published var pickedEmbeddedSubtitle: Int32?
    @Published var speed = 1.0

    let request: PlaybackRequest
    private var opened: Date?
    private var lastGoodTime = 0.0
    private var lastGoodDuration = 0.0
    private var resume = 0.0
    private var started = false
    private var appliedSettings = false
    private var subtitlePreferenceApplied = false
    private var progressSaved = Date()
    private var lastFrameTime = Date()
    private var lastObservedTime = -1.0
    private var lastInteraction = Date()
    private var attempts = 0
    private var sleepDeadline: Date?
    private var manuallyPaused = false
    private var run: Task<Void, Never>?
    private var tracksTask: Task<Void, Never>?
    private var introTask: Task<Void, Never>?
    private var temporarySubtitles: [URL] = []
    private weak var store: AlderStore?
    private var attemptedAVFallback = false
    private var closed = false
    private var displaySize = CGSize.zero

    init(request: PlaybackRequest) { self.request = request }
    var source: Source { request.sources[index] }
    var canSeek: Bool { state.duration > 0 && engine?.seekable == true }
    var next: Episode? { store?.nextEpisode(after: request.episode, in: request.media) }

    func start(store: AlderStore, size: CGSize) {
        guard !started, !request.sources.isEmpty else { return }
        started = true
        self.store = store
        displaySize = size
        speed = store.preferences.speed
        resume = request.offset
        lastGoodTime = resume
        introTask = Task {
            let segment = await Service.intro(request.media, episode: request.episode)
            if !Task.isCancelled { intro = segment }
        }
        load(index: 0, at: resume)
    }

    func setSize(_ size: CGSize) {
        displaySize = size
        if let store, state.ready { engine?.picture(store.preferences.picture, size: size) }
    }

    func load(index newIndex: Int, at offset: Double, useApple: Bool = false) {
        guard request.sources.indices.contains(newIndex), let store, !closed else { return }
        run?.cancel()
        tracksTask?.cancel()
        engine?.stop()
        engine = nil
        if !useApple { attemptedAVFallback = false }
        index = newIndex
        resume = offset
        lastObservedTime = -1
        lastFrameTime = Date()
        opened = nil
        appliedSettings = false
        subtitlePreferenceApplied = false
        manuallyPaused = false
        failure = nil
        state = VideoState(time: offset, duration: lastGoodDuration)
        status = source.isTorrent ? "Connecting to peers…" : "Starting playback…"
        subtitles = source.subtitles
        progressSaved = Date()
        let selected = source
        let settings = store.preferences
        let available = store.addons
        run = Task {
            do {
                let url: URL
                if let direct = selected.url { url = direct }
                else { url = try await Service.torrent(selected) }
                try Task.checkCancellation()
                if settings.playerChoice != .alder {
                    let subtitle = await Service.subtitles(request.media, video: request.video, source: selected, addons: available).first
                    try Task.checkCancellation()
                    try openExternally(url, choice: settings.playerChoice, subtitle: subtitle?.url, offset: offset)
                    closed = true
                    store.playback = nil
                    return
                }
                let transport: any VideoEngine
                let preferredApple = useApple || selected.headers.keys.contains { !["referer", "user-agent"].contains($0.lowercased()) }
                if !preferredApple, let vlc = VLCVideo() { transport = vlc } else { transport = AppleVideo() }
                engine = transport
                transport.start(url: url, headers: selected.headers, settings: settings)
                opened = Date()
                tracksTask = Task {
                    let tracks = await Service.subtitles(request.media, video: request.video, source: selected, addons: available)
                    guard !Task.isCancelled else { return }
                    subtitles = tracks
                }
            } catch where !Task.isCancelled {
                if store.preferences.playerChoice != .alder {
                    failure = error.localizedDescription
                    controls = true
                } else { failed(error.localizedDescription) }
            } catch {}
        }
    }

    private func openExternally(_ url: URL, choice: PlayerChoice, subtitle: URL?, offset: Double) throws {
        let identifier = choice == .iina ? "com.colliderli.iina" : "org.videolan.vlc"
        guard let bundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
            throw ServiceError("\(choice.rawValue) is not installed on this Mac. Choose Alder in Settings → Streams to use the built-in player.")
        }
        let process = Process()
        process.executableURL = bundle.appendingPathComponent(choice == .iina ? "Contents/MacOS/iina-cli" : "Contents/MacOS/VLC")
        if choice == .iina {
            process.arguments = ["--mpv-start=\(Int(offset))"] + (subtitle.map { ["--mpv-sub-file=\($0.absoluteString)"] } ?? []) + [url.absoluteString]
        } else {
            process.arguments = ["--no-one-instance", "--play-and-exit", "--start-time=\(Int(offset))", url.absoluteString]
                + (subtitle.map { [":sub-file=\($0.absoluteString)"] } ?? [])
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func tick() {
        guard !closed, let store, let engine else { return }
        let sample = engine.state
        let now = Date()
        if sample.time != lastObservedTime {
            lastObservedTime = sample.time
            lastFrameTime = now
        }
        if let sleepDeadline, now >= sleepDeadline { close(); return }
        if sample.failed {
            if engine is VLCVideo, !attemptedAVFallback, !source.isTorrent {
                attemptedAVFallback = true
                load(index: index, at: lastGoodTime, useApple: true)
            } else { failed("The player could not open \(source.title).") }
            return
        }
        if sample.ended, appliedSettings {
            let end = max(sample.time, lastGoodTime, sample.duration, lastGoodDuration)
            store.recordProgress(request, time: end, duration: max(sample.duration, lastGoodDuration), finished: true)
            let upcoming = next
            close(save: false)
            if let upcoming, store.preferences.autoNext, !sleepAfterEpisode { store.play(request.media, episode: upcoming) }
            return
        }
        if sample.ready {
            if !appliedSettings {
                if resume > 0, !engine.seekable, now.timeIntervalSince(opened ?? now) < 5 { return }
                appliedSettings = true
                if resume > 0, engine.seekable {
                    engine.seek(sample.duration > 0 ? min(resume, max(0, sample.duration - 1)) : resume)
                }
                engine.rate(speed)
                engine.volume(volume)
                engine.picture(store.preferences.picture, size: displaySize)
                if !store.preferences.autoSubtitles { engine.subtitle(-1) }
                if let language = engine.audioTracks.first(where: { $0.name.localizedCaseInsensitiveContains(store.preferences.audioLanguage) }),
                   !store.preferences.audioLanguage.isEmpty { engine.audio(language.id) }
                status = ""
            } else {
                if sample.time > 0 {
                    lastGoodTime = sample.time
                    if sample.duration > 0 { lastGoodDuration = sample.duration }
                }
                if !subtitlePreferenceApplied, store.preferences.autoSubtitles, !store.preferences.subtitleLanguage.isEmpty {
                    let language = store.preferences.subtitleLanguage
                    let option = engine.subtitleTracks.first { matches(language, $0.name) }
                    let remote = subtitles.first { matches(language, $0.language) || matches(language, $0.label) }
                    if let option {
                        engine.subtitle(option.id)
                        subtitlePreferenceApplied = true
                    } else if let remote, engine.supportsExternalSubtitles {
                        selectSubtitle(remote)
                        subtitlePreferenceApplied = true
                    }
                }
                if sample.playing && now.timeIntervalSince(progressSaved) > 16 && !request.media.isLive {
                    store.recordProgress(request, time: lastGoodTime, duration: lastGoodDuration)
                    progressSaved = now
                }
            }
        }
        var visible = sample
        if visible.time == 0 && resume > 0, now.timeIntervalSince(opened ?? now) < 6 { visible.time = resume }
        state = visible
        if !sample.ready, now.timeIntervalSince(opened ?? now) > (source.isTorrent ? 30 : 13) {
            failed("This source did not start.")
            return
        }
        if appliedSettings, !manuallyPaused, now.timeIntervalSince(lastFrameTime) > 28 {
            failed("This source stopped responding.")
            return
        }
        if sample.playing, drawer == nil, now.timeIntervalSince(lastInteraction) > 5 { controls = false }
    }

    private func matches(_ code: String, _ value: String) -> Bool {
        let translated = Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
        return value.compare(code, options: .caseInsensitive) == .orderedSame || value.localizedCaseInsensitiveContains(translated)
    }

    private func failed(_ message: String) {
        if attempts < 2, index + 1 < request.sources.count {
            attempts += 1
            load(index: index + 1, at: lastGoodTime)
            status = "Trying another source…"
            return
        }
        engine?.stop()
        engine = nil
        controls = true
        status = ""
        failure = message
    }

    func userChangedSource(_ index: Int) {
        attempts = 0
        drawer = nil
        interact()
        load(index: index, at: lastGoodTime)
    }

    func close(save: Bool = true) {
        guard !closed else { return }
        closed = true
        if save { store?.recordProgress(request, time: lastGoodTime, duration: lastGoodDuration) }
        run?.cancel()
        tracksTask?.cancel()
        introTask?.cancel()
        engine?.stop()
        engine = nil
        let files = temporarySubtitles
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        if store?.playback?.id == request.id { store?.playback = nil }
    }

    func toggle() {
        guard let engine, state.ready else { return }
        manuallyPaused.toggle()
        engine.pause(manuallyPaused)
        lastFrameTime = Date()
        interact()
    }

    func seek(_ position: Double) {
        guard canSeek, position.isFinite else { return }
        let time = max(0, min(position, state.duration))
        engine?.seek(time)
        lastGoodTime = time
        state.time = time
        lastFrameTime = Date()
        interact()
    }

    func selectSpeed(_ speed: Double) {
        self.speed = speed
        engine?.rate(speed)
        store?.set(\.speed, speed)
        interact()
    }

    func setVolume(_ volume: Double) {
        self.volume = volume
        engine?.volume(volume)
        interact()
    }

    func setPicture(_ mode: String) {
        store?.set(\.picture, mode)
        engine?.picture(mode, size: displaySize)
        interact()
    }

    func selectAudio(_ id: Int32) {
        pickedAudio = id
        engine?.audio(id)
        interact()
    }

    func selectEmbeddedSubtitle(_ id: Int32) {
        pickedSubtitle = nil
        pickedEmbeddedSubtitle = id
        engine?.subtitle(id)
        interact()
    }

    func selectSubtitle(_ subtitle: Subtitle) {
        guard let engine, engine.supportsExternalSubtitles else { return }
        pickedSubtitle = subtitle.id
        pickedEmbeddedSubtitle = nil
        loadSubtitle(subtitle.url)
    }

    func loadSubtitle(_ url: URL) {
        guard let engine, engine.supportsExternalSubtitles else { return }
        if url.isFileURL { engine.subtitleFile(url); return }
        let selected = index
        let expected = ObjectIdentifier(engine)
        Task {
            do {
                let (data, response) = try await Service.network.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      !data.isEmpty, data.count < 8_000_000 else { throw ServiceError("The subtitle file could not be opened.") }
                let format = url.pathExtension.lowercased()
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("AlderSub-\(UUID().uuidString)")
                    .appendingPathExtension(["srt", "vtt", "ass", "ssa", "sub"].contains(format) ? format : "srt")
                guard index == selected, !closed, self.engine.map(ObjectIdentifier.init) == expected else { return }
                try data.write(to: file, options: .atomic)
                temporarySubtitles.append(file)
                engine.subtitleFile(file)
                engine.subtitleDelay(subtitleDelay)
            } catch {
                if !closed { store?.message = error.localizedDescription }
            }
        }
        interact()
    }

    func setSubtitleDelay(_ value: Double) {
        subtitleDelay = max(-30, min(30, value))
        engine?.subtitleDelay(subtitleDelay)
        interact()
    }

    func setSleep(_ minutes: Int?) {
        sleepDeadline = minutes.map { .now + Double($0 * 60) }
        sleepAfterEpisode = false
        interact()
    }

    func interact() {
        controls = true
        lastInteraction = Date()
    }
}

@MainActor
struct PlayerScreen: View {
    let request: PlaybackRequest
    let size: CGSize
    @EnvironmentObject private var store: AlderStore
    @StateObject private var player: PlayerController
    @State private var choosingFile = false
    @State private var seeking = false
    @State private var scrubTime = 0.0
    @State private var lastPointer: CGPoint?
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    init(request: PlaybackRequest, size: CGSize) {
        self.request = request
        self.size = size
        _player = StateObject(wrappedValue: PlayerController(request: request))
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            if let engine = player.engine {
                VideoContainer(surface: engine.view)
                    .id(ObjectIdentifier(engine))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !player.state.ready { ArtBackdrop(url: request.media.background).opacity(0.84) }
            Color.clear.contentShape(Rectangle())
                .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
                .onTapGesture { player.interact() }
            if player.controls || player.failure != nil || !player.status.isEmpty {
                controls
                    .transition(.opacity)
            }
            if let intro = player.intro, player.state.time >= intro.start, player.state.time < intro.end {
                Button("Skip Intro") { player.seek(intro.end) }.buttonStyle(GlassButtonStyle(primary: true))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 35).padding(.bottom, player.controls ? 185 : 29)
            }
            if let drawer = player.drawer {
                if drawer == "Sources" { sourceDrawer } else { tracksDrawer }
            }
            if let message = player.failure {
                VStack(spacing: 14) {
                    Text("Playback interrupted").font(Theme.serif(32))
                    Text(message).font(Theme.body(13)).foregroundColor(Theme.quiet).multilineTextAlignment(.center)
                    HStack {
                        Button("Choose Source") { player.drawer = "Sources"; player.interact() }.buttonStyle(GlassButtonStyle(primary: true))
                        Button("Go Back") { player.close() }.buttonStyle(GlassButtonStyle())
                    }
                }
                .padding(25).frame(maxWidth: 460)
                .background(Theme.glass, in: RoundedRectangle(cornerRadius: 17))
                .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(Theme.rim))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(player.drawer == nil ? 1 : 0).allowsHitTesting(player.drawer == nil)
            }
        }
        .background(.black)
        .animation(.easeInOut(duration: 0.2), value: player.controls)
        .onAppear { player.start(store: store, size: size) }
        .onDisappear { player.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in player.close() }
        .background {
            if !player.controls {
                Button("Play or Pause") { player.toggle() }.keyboardShortcut(.space, modifiers: [])
                    .opacity(0).accessibilityHidden(true)
            }
        }
        .onChange(of: size) { player.setSize($0) }
        .onReceive(tick) { _ in player.tick() }
        .onContinuousHover { phase in
            if case let .active(location) = phase {
                if let lastPointer, hypot(location.x - lastPointer.x, location.y - lastPointer.y) < 4 { return }
                lastPointer = location
                player.interact()
            }
        }
        .onExitCommand {
            if player.drawer != nil { player.drawer = nil }
            else if player.controls && player.state.playing { player.controls = false }
            else { player.close() }
        }
        .onMoveCommand { direction in
            if direction == .left { player.seek(player.state.time - 10) }
            if direction == .right { player.seek(player.state.time + 10) }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result { player.loadSubtitle(url) }
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            playbackHeader
            Spacer()
            VStack(alignment: .leading, spacing: 10) {
                playbackTitle
                if player.state.duration > 0 { playbackTimeline }
                playbackButtons
            }
        }
        .padding(.horizontal, 38).padding(.top, 30).padding(.bottom, 29)
        .background(
            LinearGradient(stops: [.init(color: .black.opacity(0.70), location: 0), .init(color: .clear, location: 0.25),
                                   .init(color: .clear, location: 0.54), .init(color: .black.opacity(0.94), location: 1)],
                           startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
        )
    }

    private var playbackHeader: some View {
        HStack {
            Button { player.close() } label: { Label("Back", systemImage: "chevron.left") }
                .buttonStyle(GlassButtonStyle())
            Spacer()
            ClockLabel()
        }
    }

    @ViewBuilder private var playbackTitle: some View {
        if !player.status.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Theme.gold)
                Text(player.status).font(Theme.body(12)).foregroundColor(Theme.gold)
            }
        }
        Text(request.media.name).font(Theme.serif(36)).lineLimit(1)
        if let episode = request.episode {
            Text("\(episode.label)  ·  \(episode.title)").font(Theme.body(13, weight: .medium)).foregroundColor(Theme.quiet)
        }
        let badges = ([player.source.quality] + player.source.tags + (player.source.isTorrent ? ["P2P"] : [])).filter { $0 != "—" }
        if !badges.isEmpty {
            HStack(spacing: 6) {
                ForEach(badges, id: \.self) { badge in
                    Text(badge).font(Theme.body(10, weight: .semibold)).padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Theme.glass, in: Capsule()).overlay(Capsule().strokeBorder(Theme.rim))
                }
            }
        }
    }

    private var timelinePosition: Binding<Double> {
        Binding(get: { seeking ? scrubTime : min(player.state.time, player.state.duration) }, set: { value in
            scrubTime = value
            if !seeking { player.seek(value) }
        })
    }

    @ViewBuilder private var playbackTimeline: some View {
        Slider(value: timelinePosition, in: 0...max(player.state.duration, 0.1), onEditingChanged: { editing in
            if editing { scrubTime = player.state.time; seeking = true; player.interact() }
            else { seeking = false; player.seek(scrubTime) }
        }).tint(Theme.gold).disabled(!player.canSeek).accessibilityLabel("Playback position")
        HStack {
            Text(clockText(seeking ? scrubTime : player.state.time))
            Spacer()
            if player.state.playing {
                let left = max(0, (player.state.duration - player.state.time) / player.speed)
                Text("Ends \(Date().addingTimeInterval(left).formatted(date: .omitted, time: .shortened))")
            }
            Text("−" + clockText(max(0, player.state.duration - player.state.time)))
        }.font(Theme.body(11)).foregroundColor(Theme.quiet)
    }

    private var playbackButtons: some View {
        HStack(spacing: 10) {
            control(player.state.playing ? "pause.fill" : "play.fill", player.state.playing ? "Pause" : "Play", prominent: true) { player.toggle() }
                .keyboardShortcut(.space, modifiers: [])
            control("gobackward.10", "Back 10 Seconds") { player.seek(player.state.time - 10) }
            control("goforward.10", "Forward 10 Seconds") { player.seek(player.state.time + 10) }
            control("captions.bubble", "Audio & Subtitles") { player.drawer = "Subtitles"; player.interact() }
            control("list.bullet.rectangle", "Change Stream") { player.drawer = "Sources"; player.interact() }.disabled(request.sources.count < 2)
            speedMenu
            Spacer()
            nextButton
            volumeControls
            control("arrow.up.left.and.arrow.down.right", "Toggle Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }
        }
    }

    private var speedMenu: some View {
        Menu {
            ForEach([0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { speed in
                Button("\(speed.formatted())×") { player.selectSpeed(speed) }
            }
        } label: { Text("\(player.speed.formatted())×").font(Theme.body(12, weight: .semibold)) }
        .menuStyle(.borderlessButton).fixedSize().help("Playback speed")
    }

    @ViewBuilder private var nextButton: some View {
        if let upcoming = player.next, player.state.duration > 0,
           player.state.duration - player.state.time < min(55, player.state.duration * 0.13) {
            Button("Next Episode") {
                player.close()
                store.play(request.media, episode: upcoming)
            }.buttonStyle(GlassButtonStyle(primary: true))
        }
    }

    private var volumeControls: some View {
        HStack(spacing: 7) {
            Image(systemName: player.volume == 0 ? "speaker.slash" : "speaker.wave.2").font(.system(size: 13))
            Slider(value: Binding<Double>(get: { player.volume }, set: { player.setVolume($0) }), in: 0...1)
                .tint(Theme.gold).frame(width: 72).accessibilityLabel("Volume")
        }
    }

    private func control(_ symbol: String, _ label: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(GlassButtonStyle(primary: prominent)).help(label).accessibilityLabel(label)
    }

    private var sourceDrawer: some View {
        drawer(title: "Change Stream") {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(request.sources.enumerated()), id: \.element.id) { index, source in
                        Button {
                            player.userChangedSource(index)
                        } label: {
                            HStack {
                                if index == player.index { Image(systemName: "checkmark").foregroundColor(Theme.gold) }
                                VStack(alignment: .leading) {
                                    Text(source.title).font(Theme.body(13, weight: .semibold)).lineLimit(1)
                                    Text(source.filename ?? source.description).font(Theme.body(11)).foregroundColor(Theme.quiet).lineLimit(1)
                                }
                                Spacer()
                                Text(source.quality).font(Theme.body(11)).foregroundColor(Theme.gold)
                            }.padding(10).contentShape(Rectangle())
                        }.buttonStyle(.plain).background(index == player.index ? Theme.chip : Theme.glass, in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
        }
    }

    private var tracksDrawer: some View {
        drawer(title: "Audio & Subtitles") {
            HStack {
                ForEach(["Subtitles", "Audio", "Sync & Style"], id: \.self) { tab in
                    Button(tab) { player.drawer = tab }.buttonStyle(GlassButtonStyle(selected: player.drawer == tab))
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if player.drawer == "Audio" {
                        ForEach(player.engine?.audioTracks ?? []) { track in
                            trackButton(track.name, selected: (player.pickedAudio ?? player.engine?.audioID) == track.id) { player.selectAudio(track.id) }
                        }
                        if player.engine?.audioTracks.isEmpty != false {
                            Text("No alternate audio tracks are available.").font(Theme.body(12)).foregroundColor(Theme.quiet)
                        }
                    } else if player.drawer == "Sync & Style" {
                        settingHeading("Picture")
                        HStack {
                            ForEach(["Fit", "Zoom", "Stretch"], id: \.self) { mode in
                                Button(mode) { player.setPicture(mode) }.buttonStyle(GlassButtonStyle(selected: store.preferences.picture == mode))
                            }
                        }
                        if player.engine?.supportsExternalSubtitles == true {
                            settingHeading("Subtitle delay")
                            HStack {
                                Button("−0.25 s") { player.setSubtitleDelay(player.subtitleDelay - 0.25) }.buttonStyle(GlassButtonStyle())
                                Text(String(format: "%+.2f s", player.subtitleDelay)).font(Theme.body(12))
                                Button("+0.25 s") { player.setSubtitleDelay(player.subtitleDelay + 0.25) }.buttonStyle(GlassButtonStyle())
                            }
                        }
                        settingHeading("Sleep")
                        HStack {
                            Button("Off") { player.setSleep(nil) }.buttonStyle(GlassButtonStyle())
                            Button("After This Episode") { player.setSleep(nil); player.sleepAfterEpisode = true }
                                .buttonStyle(GlassButtonStyle(selected: player.sleepAfterEpisode))
                            Button("In 60 Min") { player.setSleep(60) }.buttonStyle(GlassButtonStyle())
                        }
                    } else {
                        trackButton("Off", selected: player.pickedSubtitle == nil && (player.pickedEmbeddedSubtitle ?? player.engine?.subtitleID ?? -1) < 0) {
                            player.selectEmbeddedSubtitle(-1)
                        }
                        ForEach(player.engine?.subtitleTracks ?? []) { track in
                            trackButton(track.name, selected: player.pickedSubtitle == nil && (player.pickedEmbeddedSubtitle ?? player.engine?.subtitleID) == track.id) {
                                player.selectEmbeddedSubtitle(track.id)
                            }
                        }
                        if player.engine?.supportsExternalSubtitles == true {
                            ForEach(player.subtitles) { subtitle in
                                trackButton("\(subtitle.label) · \(subtitle.addon)", selected: player.pickedSubtitle == subtitle.id) { player.selectSubtitle(subtitle) }
                            }
                            Button("Open Subtitle File…") { choosingFile = true }.buttonStyle(GlassButtonStyle())
                        } else if !player.subtitles.isEmpty {
                            Text("Add-on subtitles use the VLC playback engine.").font(Theme.body(12)).foregroundColor(Theme.quiet)
                        }
                    }
                }.padding(.vertical, 5)
            }
        }
    }

    private func settingHeading(_ title: String) -> some View {
        Text(title).font(Theme.body(13, weight: .semibold)).padding(.top, 7)
    }

    private func trackButton(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(text).font(Theme.body(12, weight: .medium)).lineLimit(1)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundColor(Theme.gold) }
            }.padding(9).contentShape(Rectangle())
        }.buttonStyle(.plain).background(selected ? Theme.chip : Theme.glass, in: RoundedRectangle(cornerRadius: 6))
    }

    private func drawer<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(title).font(Theme.serif(29))
                Spacer()
                Button {
                    player.drawer = nil
                    player.interact()
                } label: { Image(systemName: "xmark.circle.fill").foregroundColor(Theme.quiet) }.buttonStyle(.plain).accessibilityLabel("Close panel")
            }
            content()
        }
        .padding(20).frame(width: min(470, size.width * 0.48), height: min(410, size.height - 100))
        .background(Theme.base.opacity(0.95), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Theme.rim))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .padding(.trailing, 30)
    }
}
