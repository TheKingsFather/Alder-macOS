import AppKit
import CoreText
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct AlderApp: App {
    @NSApplicationDelegateAdaptor(FileOpenDelegate.self) private var fileOpen
    @StateObject private var store: AlderStore
    @State private var showsFiles = false

    init() {
        for filename in ["inter", "instrument_serif"] {
            if let url = Bundle.main.url(forResource: filename, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        _store = StateObject(wrappedValue: AlderStore())
    }

    var body: some Scene {
        Window("Alder", id: "main") {
            AlderRoot()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .frame(minWidth: 740, minHeight: 460)
                .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.movie, .video, .audiovisualContent, .data]) {
                    if case let .success(url) = $0 { store.openFile(url) }
                }
                .task { fileOpen.connect(store) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if store.canDismissProfiles { store.refresh() }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 675)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Video…") { showsFiles = true }.keyboardShortcut("o")
                Button("Refresh Catalogs") { store.refresh() }.keyboardShortcut("r")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { if store.canDismissProfiles { store.sheet = .settings } }
                    .keyboardShortcut(",")
            }
            CommandMenu("Browse") {
                ForEach(Array(Tab.allCases.enumerated()), id: \.element.id) { index, tab in
                    Button(tab.rawValue) {
                        store.closeDetail()
                        store.sheet = nil
                        store.tab = tab
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .disabled(!store.tabs.contains(tab) || !store.canDismissProfiles)
                }
            }
        }
    }
}

@MainActor
final class FileOpenDelegate: NSObject, NSApplicationDelegate {
    private weak var store: AlderStore?
    private var prelaunch: URL?

    func connect(_ store: AlderStore) {
        self.store = store
        if let prelaunch { store.openFile(prelaunch); self.prelaunch = nil }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: \.isFileURL) else { return }
        if let store { store.openFile(url) } else { prelaunch = url }
    }
}

@MainActor
struct AlderRoot: View {
    @EnvironmentObject private var store: AlderStore

    var body: some View {
        GeometryReader { area in
            ZStack {
                Theme.base.ignoresSafeArea()
                if store.canDismissProfiles {
                    BrowseScreen()
                        .opacity(store.detail == nil ? 1 : 0)
                        .accessibilityHidden(store.detail != nil)
                        .allowsHitTesting(store.detail == nil)
                    if let media = store.detail {
                        DetailScreen(media: media).id(media.key).transition(.opacity)
                    }
                    if let request = store.playback {
                        PlayerScreen(request: request, size: area.size).id(request.id).transition(.opacity)
                    }
                }
                if store.finding && store.sheet == nil && store.playback == nil {
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            ProgressView().controlSize(.small).tint(Theme.gold)
                            Text("Finding the best source…")
                            if !store.sourceList.isEmpty {
                                Button("Show Sources") { store.sheet = .sources }.buttonStyle(.plain).foregroundColor(Theme.gold)
                            }
                            Button("Cancel") { store.cancelSources() }.buttonStyle(.plain).foregroundColor(Theme.gold)
                        }
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(Theme.glass, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.rim))
                    }.padding(.bottom, 25)
                }
            }
            .environment(\.alderScale, min(1.40, max(0.7, area.size.width / 990)))
            .foregroundColor(Theme.ink)
            .ignoresSafeArea(.container, edges: .top)
        }
        .task { store.start() }
        .sheet(item: $store.sheet) { screen in
            switch screen {
            case .profiles: ProfilesScreen()
            case .settings: SettingsScreen()
            case .addons: SettingsScreen(initialSection: .addons)
            case .sources: SourceScreen()
            case .information:
                if let media = store.detail { InformationScreen(media: media) }
            case .whatsNew: ChangesScreen()
            }
        }
        .alert("Alder", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
            Button("OK") { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
        .onExitCommand {
            if store.playback == nil {
                if store.finding { store.cancelSources() }
                else if store.detail != nil { store.closeDetail() }
                else if store.tab != .home { store.tab = .home }
            }
        }
    }
}

private struct AlderScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}
extension EnvironmentValues {
    var alderScale: CGFloat {
        get { self[AlderScaleKey.self] }
        set { self[AlderScaleKey.self] = newValue }
    }
}

enum Theme {
    static let base = Color(red: 14/255, green: 12/255, blue: 10/255)
    static let glass = Color(red: 35/255, green: 30/255, blue: 25/255).opacity(0.85)
    static let gold = Color(red: 243/255, green: 217/255, blue: 177/255)
    static let ink = Color(red: 243/255, green: 238/255, blue: 230/255)
    static let quiet = ink.opacity(0.7)
    static let faint = ink.opacity(0.43)
    static let rim = gold.opacity(0.22)
    static let chip = Color(red: 76/255, green: 65/255, blue: 54/255)
    static let placeholder = Color(red: 40/255, green: 34/255, blue: 30/255)

    static func serif(_ size: CGFloat) -> Font { .custom("InstrumentSerif-Regular", size: size) }
    static func body(_ size: CGFloat, weight: Font.Weight = .regular) -> Font { .custom("Inter-Regular", size: size).weight(weight) }
}

struct ClockLabel: View {
    var body: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { time in
            Text(time.date, style: .time).monospacedDigit()
        }
        .font(Theme.body(12, weight: .medium)).foregroundColor(Theme.quiet)
        .accessibilityHidden(true)
    }
}

struct GlassButtonStyle: ButtonStyle {
    var primary = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.body(13, weight: .semibold))
            .foregroundColor(primary ? Theme.base : Theme.ink)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(primary ? Theme.ink : selected ? Theme.chip : Theme.glass, in: Capsule())
            .overlay(Capsule().strokeBorder(primary ? Theme.gold : Theme.rim))
            .opacity(configuration.isPressed ? 0.76 : 1)
    }
}

struct Caps: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(Theme.body(12, weight: .semibold)).tracking(2)
            .foregroundColor(Theme.quiet)
    }
}

struct EmptyState: View {
    let icon, title, detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 27, weight: .light)).foregroundColor(Theme.gold)
            Text(title).font(Theme.serif(30))
            Text(detail).font(Theme.body(13)).foregroundColor(Theme.quiet)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 460)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Artwork: View {
    let url: URL?
    var fit = false
    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url, transaction: Transaction(animation: .easeIn(duration: 0.18))) { phase in
                    if let picture = phase.image {
                        picture.resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                    } else { Color.clear }
                }
            } else { Color.clear }
        }
        .accessibilityHidden(true)
    }
}

struct ArtBackdrop: View {
    var url: URL?
    var subtle = false

    var body: some View {
        GeometryReader { area in
            ZStack {
                Theme.base
                Artwork(url: url).frame(width: area.size.width, height: area.size.height).clipped()
                    .opacity(subtle ? 0.36 : 0.97)
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.86), location: 0),
                    .init(color: Theme.base.opacity(0.55), location: 0.27),
                    .init(color: Theme.base.opacity(0.02), location: 0.78)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.78), location: 0),
                    .init(color: .clear, location: 0.29),
                    .init(color: Theme.base.opacity(0.14), location: 0.45),
                    .init(color: Theme.base, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                if subtle { Theme.base.opacity(0.53) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct Poster: View {
    let media: Media
    let width: CGFloat
    var focused = false
    var progress: Double = 0
    var badge: String?
    var previewWidth: CGFloat?
    var previewDetails: Media?

    static func height(for media: Media, width: CGFloat) -> CGFloat {
        width * (media.isLive ? 0.75 : 1.5)
    }

    var body: some View {
        let height = Self.height(for: media, width: width)
        let showsLiveArtwork = media.isLive && previewWidth != nil
        ZStack(alignment: .bottomLeading) {
            Theme.placeholder
            restingArt
                .frame(width: showsLiveArtwork ? previewWidth : width, height: showsLiveArtwork ? height * 0.62 : height)
                .frame(height: height, alignment: .top)
                .clipped()
                .opacity(previewWidth == nil || showsLiveArtwork ? 1 : 0)
            if previewWidth != nil {
                previewArtwork
                    .transition(.opacity)
            }
            Color.black.opacity(previewWidth == nil && !focused ? 0.22 : 0)
            if progress > 0 {
                GeometryReader { area in
                    ZStack(alignment: .leading) {
                        Theme.ink.opacity(0.32)
                        Theme.gold.frame(width: area.size.width * min(1, max(0, progress)))
                    }.clipShape(Capsule())
                }.frame(height: 3).padding(10)
            }
            if let badge {
                Text(badge).font(Theme.body(10, weight: .semibold)).foregroundColor(Theme.base)
                    .padding(.horizontal, 6).padding(.vertical, 3).background(Theme.gold, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(6)
            }
        }
        .frame(width: previewWidth ?? width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? Theme.gold.opacity(0.88) : Theme.ink.opacity(0.04)))
        .shadow(color: focused ? Theme.gold.opacity(0.25) : .clear, radius: 9, y: 4)
        .scaleEffect(focused && !media.canExpandPoster ? 1.05 : 1)
        .animation(.easeOut(duration: 0.16), value: focused)
        .accessibilityLabel(media.name)
    }

    private var restingArt: some View {
        let image = media.poster ?? (media.isLive ? media.logo : nil) ?? media.background
        return AsyncImage(url: image, transaction: Transaction(animation: .easeIn(duration: 0.18))) { phase in
            if let artwork = phase.image {
                artwork.resizable().aspectRatio(contentMode: media.isLive ? .fit : .fill)
            } else if previewWidth == nil {
                Text(media.name).font(Theme.serif(min(32, width * 0.19))).multilineTextAlignment(.center)
                    .lineLimit(4).padding(9).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityHidden(true)
    }

    private var previewArtwork: some View {
        let details = previewDetails ?? media
        let backdrop = details.previewArtwork ?? media.previewArtwork
        let logo = media.isLive ? nil : details.logo ?? media.logo
        return GeometryReader { area in
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: backdrop, transaction: Transaction(animation: .easeOut(duration: 0.18))) { phase in
                    if let artwork = phase.image {
                        artwork.resizable().scaledToFill()
                            .frame(width: area.size.width, height: area.size.height).clipped()
                    } else if !media.isLive {
                        Artwork(url: media.poster ?? details.poster, fit: true)
                            .frame(width: area.size.width, height: area.size.height)
                    }
                }
                LinearGradient(stops: [.init(color: .clear, location: 0.24), .init(color: .black.opacity(0.9), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 5) {
                    AsyncImage(url: logo) { phase in
                        if let picture = phase.image {
                            picture.resizable().scaledToFit()
                                .frame(maxWidth: area.size.width * 0.62, maxHeight: area.size.height * 0.26, alignment: .bottomLeading)
                        } else {
                            Text(details.name).font(Theme.serif(24)).lineLimit(1)
                        }
                    }
                    MediaInfo(media: details)
                }
                .padding(.horizontal, 13)
                .padding(.bottom, progress > 0 ? 20 : 13)
            }
            .frame(width: area.size.width, height: area.size.height)
        }.accessibilityHidden(true)
    }
}

struct MediaInfo: View {
    let media: Media

    var body: some View {
        HStack(spacing: 8) {
            if media.isLive {
                Label("Live", systemImage: "dot.radiowaves.left.and.right").foregroundColor(Theme.gold)
            }
            let values = [media.certification, media.year, media.genres.first, media.runtime].compactMap { $0 }
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                if index > 0 { Text("·").foregroundColor(Theme.faint) }
                Text(value)
            }
            if let rating = media.rating {
                Text("IMDb").font(.system(size: 10, weight: .heavy)).foregroundColor(Theme.base)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Theme.gold, in: RoundedRectangle(cornerRadius: 2))
                Text(rating)
            }
        }
        .font(Theme.body(13, weight: .medium))
        .foregroundColor(Theme.quiet)
        .lineLimit(1)
    }
}

struct TitleArtwork: View {
    let media: Media
    var height: CGFloat = 75

    var body: some View {
        Group {
            if let logo = media.logo {
                AsyncImage(url: logo) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                            .frame(maxWidth: 330, maxHeight: height, alignment: .bottomLeading)
                    } else { title }
                }
            } else { title }
        }
        .accessibilityLabel(media.name)
    }

    private var title: some View {
        Text(media.name).font(Theme.serif(height * 0.66)).lineLimit(2).minimumScaleFactor(0.55)
            .frame(maxHeight: height * 1.2, alignment: .bottomLeading)
    }
}
