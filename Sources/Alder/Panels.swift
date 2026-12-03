import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PanelHeader: View {
    let title: String
    var subtitle: String?
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(Theme.serif(34)).foregroundColor(Theme.ink)
            if let subtitle { Text(subtitle).font(Theme.body(12)).foregroundColor(Theme.quiet) }
            Spacer()
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .frame(width: 29, height: 29)
                        .background(Theme.glass, in: Circle()).overlay(Circle().strokeBorder(Theme.rim))
                }.buttonStyle(.plain).accessibilityLabel("Close")
            }
        }
    }
}

@MainActor
struct ProfilesScreen: View {
    @EnvironmentObject private var store: AlderStore
    @State private var pending: Profile?
    @State private var pin = ""
    @State private var name = ""
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 22) {
            PanelHeader(title: "Profiles", dismiss: store.canDismissProfiles ? { close() } : nil)
            ScrollView {
                VStack(spacing: 21) {
                    if let url = Bundle.main.url(forResource: "alder_logo_transparent_128", withExtension: "png"),
                       let logo = NSImage(contentsOf: url) {
                        Image(nsImage: logo).resizable().scaledToFit().frame(width: 53, height: 53).accessibilityHidden(true)
                    }
                    Text("Who’s watching?").font(Theme.serif(39))
                    profileChoices
                    editor
                    if store.canDismissProfiles && !adding && pending == nil {
                        Divider().overlay(Theme.rim)
                        connection
                    }
                    if let error { Text(error).font(Theme.body(12)).foregroundColor(Theme.gold) }
                }.padding(6).frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden)
        }
        .padding(26).frame(width: 635, height: 505)
        .background(Theme.base).foregroundColor(Theme.ink)
        .interactiveDismissDisabled(!store.canDismissProfiles)
        .onDisappear { store.cancelSignIn() }
    }

    private var profileChoices: some View {
        HStack(spacing: 18) {
            ForEach(store.profiles) { profile in
                Button { choose(profile) } label: { profileOption(profile) }.buttonStyle(.plain)
            }
            if store.profiles.count < 5 {
                Button {
                    adding = true
                    pending = nil
                    error = nil
                } label: {
                    VStack(spacing: 7) {
                        Image(systemName: "plus").font(.system(size: 20, weight: .light)).foregroundColor(Theme.gold)
                            .frame(width: 57, height: 57)
                            .background(Theme.glass, in: Circle()).overlay(Circle().strokeBorder(Theme.rim))
                        Text("New profile").font(Theme.body(12))
                    }.frame(width: 76)
                }.buttonStyle(.plain)
            }
        }
    }

    private func profileOption(_ profile: Profile) -> some View {
        VStack(spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Text(profile.initials).font(Theme.serif(32)).foregroundColor(Theme.gold)
                    .frame(width: 57, height: 57)
                    .background(Theme.glass, in: Circle())
                    .overlay(Circle().strokeBorder(profile.id == store.selected ? Theme.gold : Theme.rim))
                if profile.locked {
                    Image(systemName: "lock.fill").font(.system(size: 9)).padding(5)
                        .background(Theme.base, in: Circle()).foregroundColor(Theme.gold)
                }
            }
            Text(profile.name).font(Theme.body(12, weight: .medium)).lineLimit(1)
        }.frame(width: 76)
    }

    @ViewBuilder private var editor: some View {
        if let pending {
            HStack {
                SecureField("PIN for \(pending.name)", text: $pin).textFieldStyle(.roundedBorder).frame(width: 185)
                    .onSubmit { unlock() }
                Button("Unlock") { unlock() }.buttonStyle(GlassButtonStyle(primary: true))
                Button("Cancel") { self.pending = nil; error = nil }.buttonStyle(GlassButtonStyle())
            }
        }
        if adding {
            HStack {
                TextField("Profile name", text: $name).textFieldStyle(.roundedBorder).frame(width: 190)
                    .onSubmit { create() }
                Button("Create") { create() }.buttonStyle(GlassButtonStyle(primary: true))
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { adding = false; error = nil }.buttonStyle(GlassButtonStyle())
            }
        }
    }

    @ViewBuilder private var connection: some View {
        if let link = store.deviceLink {
            HStack(spacing: 20) {
                QRCode(url: link.url).frame(width: 96, height: 96)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Link your Stremio account").font(Theme.serif(25))
                    Text(link.code).font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.gold).textSelection(.enabled)
                    HStack {
                        Button("Open Sign-in Page") { NSWorkspace.shared.open(link.url) }.buttonStyle(GlassButtonStyle(primary: true))
                        Button("Cancel") { store.cancelSignIn() }.buttonStyle(GlassButtonStyle())
                    }
                }
            }
        } else if store.signingIn {
            ProgressView().controlSize(.small)
        } else if store.profile.linked {
            if store.needsStremioKeychainAccess {
                Text("Stremio sync needs Keychain access.").font(Theme.body(12)).foregroundColor(Theme.quiet)
                Button("Retry Keychain Access", action: { store.retryStremioKeychainAccess() })
                    .buttonStyle(GlassButtonStyle(primary: true))
            } else {
                Label("Stremio connected", systemImage: "checkmark.circle.fill").foregroundColor(Theme.gold).font(Theme.body(13))
            }
        } else {
            Button("Connect Stremio") { store.signIn() }.buttonStyle(GlassButtonStyle(primary: true))
            Text("Sync your add-ons, list, and watch progress.").font(Theme.body(12)).foregroundColor(Theme.quiet)
        }
    }

    private func choose(_ profile: Profile) {
        adding = false
        error = nil
        if profile.locked {
            pending = profile
            pin = ""
        } else { try? store.switchProfile(profile, pin: "") }
    }

    private func unlock() {
        guard let pending else { return }
        do { try store.switchProfile(pending, pin: pin); pin = "" }
        catch { self.error = error.localizedDescription; pin = "" }
    }

    private func create() { store.addProfile(name) }
    private func close() { store.cancelSignIn(); store.sheet = nil }
}

private struct QRCode: View {
    let url: URL
    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let enlarged = filter.outputImage?.transformed(by: .init(scaleX: 4, y: 4)) else { return nil }
        return CIContext().createCGImage(enlarged, from: enlarged.extent)
    }

    var body: some View {
        Group {
            if let result = image {
                Image(decorative: result, scale: 1).interpolation(.none).resizable().scaledToFit()
                    .padding(5).background(.white, in: RoundedRectangle(cornerRadius: 6))
            }
        }.accessibilityHidden(true)
    }
}

@MainActor
struct SettingsScreen: View {
    enum Section: String, CaseIterable, Identifiable {
        case streams = "Streams", picture = "Picture & Sound", subtitles = "Subtitles", addons = "Add-ons", profile = "Profile"
        case language = "Language", storage = "Storage", about = "About"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .streams: return "play.fill"
            case .picture: return "display"
            case .subtitles: return "captions.bubble"
            case .addons: return "square.stack.3d.up"
            case .profile: return "person"
            case .language: return "globe"
            case .storage: return "internaldrive"
            case .about: return "info.circle"
            }
        }
    }

    @EnvironmentObject private var store: AlderStore
    @State private var section: Section
    @State private var address = ""
    @State private var installing = false
    @State private var tmdbToken = ""
    @State private var hasTMDBToken = false
    @State private var nickname = ""
    @State private var oldPIN = ""
    @State private var newPIN = ""
    @State private var signOut = false
    @State private var feedback: String?
    @State private var editingTabs = false

    init(initialSection: Section = .streams) {
        _section = State(initialValue: initialSection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            PanelHeader(title: "Settings", subtitle: "Profile \(store.profile.name)") { store.sheet = nil }
            HStack(alignment: .top, spacing: 29) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Section.allCases) { item in
                        if item == .storage { Divider().padding(.vertical, 6) }
                        Button {
                            section = item
                            feedback = nil
                        } label: {
                            HStack {
                                Image(systemName: item.icon).frame(width: 15).foregroundColor(Theme.gold)
                                Text(item.rawValue).font(Theme.body(13, weight: .semibold))
                                Spacer()
                            }.padding(.horizontal, 9).padding(.vertical, 8).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .background(section == item ? Theme.chip : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .foregroundColor(section == item ? Theme.ink : Theme.quiet)
                    }
                    Spacer()
                }
                .padding(6).frame(width: 157)
                .background(Theme.glass.opacity(0.39), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.rim))
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(section.rawValue).font(Theme.body(16, weight: .semibold)).padding(.bottom, 10)
                        switch section {
                        case .streams: streams
                        case .picture: picture
                        case .subtitles: subtitles
                        case .addons: addons
                        case .profile: profile
                        case .language: language
                        case .storage: storage
                        case .about: about
                        }
                        if let feedback { Text(feedback).font(Theme.body(12)).foregroundColor(Theme.gold).padding(.top, 8) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 12)
                }.scrollIndicators(.hidden).id(section)
            }
        }
        .padding(26).frame(width: 735, height: 505)
        .background(Theme.base).foregroundColor(Theme.ink)
        .onAppear { nickname = store.profile.name }
        .alert("Disconnect Stremio?", isPresented: $signOut) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive, action: { store.signOut() })
        } message: { Text("This Mac will stop syncing this profile with Stremio.") }
    }

    private var streams: some View {
        Group {
            picker("Source choice", key: \.sourceChoice, values: SourceChoice.allCases, title: \.rawValue)
            toggle("Choose a source when I press Play", key: \.askForSource)
            toggle("Show original add-on source names", key: \.rawSources)
            picker("Video player", key: \.playerChoice, values: PlayerChoice.allCases, title: \.rawValue)
            picker("Highest quality", key: \.maxHeight, values: [0, 2160, 1080, 720, 480]) { $0 == 0 ? "No limit" : $0 == 2160 ? "4K" : "\($0)p" }
            picker("Largest file", key: \.maxGB, values: [0, 5, 10, 15, 20, 30, 50, 100]) { $0 == 0 ? "No limit" : "\($0) GB" }
            toggle("P2P sources", key: \.peerToPeer)
            if store.preferences.peerToPeer {
                note("P2P uses the running local Stremio desktop service.")
            }
        }
    }

    private var picture: some View {
        Group {
            picker("Text and poster size", key: \.posterSize, values: ["Small", "Standard", "Large"]) { $0 }
            picker("Picture", key: \.picture, values: ["Fit", "Zoom", "Stretch"]) { $0 }
            picker("Playback speed", key: \.speed, values: [0.75, 1, 1.25, 1.5, 1.75, 2]) { "\($0.formatted())×" }
            toggle("Play the next episode automatically", key: \.autoNext)
        }
    }

    private var subtitles: some View {
        Group {
            toggle("Enable subtitles when playback starts", key: \.autoSubtitles)
            picker("Preferred language", key: \.subtitleLanguage, values: languages, title: { languageName($0) })
            picker("Text size", key: \.subtitlesSize, values: [75, 100, 125]) { "\($0)%" }
            picker("Text color", key: \.subtitlesColor, values: ["White", "Gray", "Gold"]) { $0 }
            note("Installed VLC enables add-on subtitles, live subtitle delay and additional media formats.")
        }
    }

    private var addons: some View {
        Group {
            ForEach(store.addons, id: \.key) { addon in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(addon.name).font(Theme.body(13, weight: .medium))
                        Text(addon.manifest.text("description") ?? addon.transport.host ?? "")
                            .font(Theme.body(11)).foregroundColor(Theme.quiet).lineLimit(2)
                    }
                    Spacer()
                    if store.isManual(addon) {
                        Button("Remove") { store.removeAddon(addon) }.buttonStyle(GlassButtonStyle())
                    }
                }.padding(.vertical, 6)
                Divider().overlay(Theme.rim)
            }
            HStack {
                TextField("Manifest URL", text: $address).textFieldStyle(.roundedBorder).onSubmit { install() }
                Button(installing ? "Adding…" : "Add") { install() }.buttonStyle(GlassButtonStyle(primary: true))
                    .disabled(installing || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(.top, 10)
            note("Manifests added here are stored in this Mac profile.")
            Button("Refresh Add-ons", action: { store.refresh() }).buttonStyle(GlassButtonStyle()).padding(.top, 5)
        }
    }

    private var profile: some View {
        Group {
            HStack {
                TextField("Profile name", text: $nickname).textFieldStyle(.roundedBorder).frame(maxWidth: 190)
                Button("Rename") {
                    let value = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { store.updateProfile { $0.name = String(value.prefix(30)) }; feedback = "Profile renamed." }
                }.buttonStyle(GlassButtonStyle())
            }.padding(.bottom, 8)
            HStack {
                Text("Stremio account").font(Theme.body(13, weight: .medium))
                Spacer()
                if store.profile.linked {
                    if store.needsStremioKeychainAccess {
                        Button("Retry Keychain Access", action: { store.retryStremioKeychainAccess() }).buttonStyle(GlassButtonStyle())
                    }
                    Button("Disconnect…") { signOut = true }.buttonStyle(GlassButtonStyle())
                } else {
                    Button("Connect…") {
                        store.sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { store.sheet = .profiles; store.signIn() }
                    }.buttonStyle(GlassButtonStyle())
                }
            }.padding(.vertical, 5)
            picker("Default tab", key: \.defaultTab, values: store.tabs, title: \.rawValue)
            toggle("Featured titles on Home", key: \.showFeatured)
            toggle("New episode badges", key: \.showEpisodeBadges)
            toggle("Blur unwatched episode thumbnails", key: \.blurUnwatched)
            DisclosureGroup("Tabs", isExpanded: $editingTabs) {
                VStack(alignment: .leading, spacing: 4) {
                    let order = unique(store.preferences.tabOrder + Tab.allCases, by: \.id)
                    ForEach(Array(order.enumerated()), id: \.element.id) { index, item in
                        HStack {
                            Toggle(item.rawValue, isOn: Binding(get: { !store.preferences.hiddenTabs.contains(item) }, set: { visible in
                                var hidden = store.preferences.hiddenTabs
                                hidden.removeAll { $0 == item }
                                if !visible { hidden.append(item) }
                                store.set(\.hiddenTabs, hidden)
                                if !visible && store.tab == item { store.tab = .home }
                            })).disabled(item == .home || item == .live)
                            Spacer()
                            Button { moveTab(order, index: index, by: -1) } label: { Image(systemName: "chevron.up") }.disabled(index == 0)
                            Button { moveTab(order, index: index, by: 1) } label: { Image(systemName: "chevron.down") }.disabled(index == order.count - 1)
                        }.padding(.leading, 8)
                    }
                }.padding(.vertical, 6)
            }.font(Theme.body(13))
            if !store.preferences.hiddenRows.isEmpty {
                Button("Restore Hidden Rows") { store.set(\.hiddenRows, []) }.buttonStyle(GlassButtonStyle())
            }
            pinSettings
        }
    }

    private var pinSettings: some View {
        Group {
            Divider().padding(.vertical, 8)
            Text("Profile PIN").font(Theme.body(13, weight: .semibold))
            if store.profile.locked {
                SecureField("Current PIN", text: $oldPIN).textFieldStyle(.roundedBorder).frame(width: 175)
            }
            HStack {
                SecureField("New PIN", text: $newPIN).textFieldStyle(.roundedBorder).frame(width: 175)
                Button("Save PIN") { apply(pin: newPIN) }.buttonStyle(GlassButtonStyle()).disabled(newPIN.isEmpty)
                if store.profile.locked { Button("Remove PIN") { apply(pin: "") }.buttonStyle(GlassButtonStyle()) }
            }
        }
    }

    private func moveTab(_ order: [Tab], index: Int, by delta: Int) {
        guard order.indices.contains(index + delta) else { return }
        var reordered = order
        reordered.swapAt(index, index + delta)
        store.set(\.tabOrder, reordered)
    }

    private var language: some View {
        Group {
            picker("Preferred audio language", key: \.audioLanguage, values: languages, title: { languageName($0) })
            picker("Preferred subtitle language", key: \.subtitleLanguage, values: languages, title: { languageName($0) })
            picker("Title metadata language", key: \.metadataLanguage, values: [nil] + languages.dropFirst().map { Optional($0) }, title: { languageName($0 ?? "") })
            Divider().padding(.vertical, 8)
            Text("The Movie Database").font(Theme.body(13, weight: .semibold))
            HStack {
                SecureField("TMDB API read access token", text: $tmdbToken).textFieldStyle(.roundedBorder)
                Button("Save") { saveTMDB(tmdbToken) }.buttonStyle(GlassButtonStyle()).disabled(tmdbToken.isEmpty)
                if hasTMDBToken { Button("Remove") { saveTMDB("") }.buttonStyle(GlassButtonStyle()) }
            }
            .task(id: store.metadataRevision) {
                let provider = await store.tmdb
                if !Task.isCancelled { hasTMDBToken = provider != nil }
            }
            note("A TMDB token enables localized title details and Discover’s regional service filters. Streaming availability data from JustWatch.")
        }
    }

    private func saveTMDB(_ token: String) {
        do {
            try store.setMetadataToken(token)
            tmdbToken = ""
            feedback = token.isEmpty ? "TMDB disconnected." : "TMDB token saved."
        } catch { feedback = error.localizedDescription }
    }

    private var storage: some View {
        Group {
            Text("Catalog and artwork cache").font(Theme.body(13, weight: .medium))
            Button("Clear Network Cache") {
                Service.network.configuration.urlCache?.removeAllCachedResponses()
                URLCache.shared.removeAllCachedResponses()
                feedback = "Network cache cleared."
            }.buttonStyle(GlassButtonStyle())
            note("Your profiles, saved titles and watch progress are stored separately.")
        }
    }

    private var about: some View {
        Group {
            Text("Alder 1.4.1 for macOS").font(Theme.serif(27))
            Text("Based on Alder by aradhyas8. GNU GPL v3.").font(Theme.body(13)).foregroundColor(Theme.quiet)
            HStack {
                Button("What’s New") {
                    store.sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { store.sheet = .whatsNew }
                }.buttonStyle(GlassButtonStyle())
                Link("Upstream Project", destination: URL(string: "https://github.com/aradhyas8/Alder/tree/v1.4")!)
            }.padding(.top, 5)
        }
    }

    private var languages: [String] {
        ["", "ar", "de", "en", "es", "fr", "hi", "it", "ja", "ko", "nl", "pl", "pt", "ru", "tr", "uk", "zh"]
    }
    private func languageName(_ code: String) -> String {
        code.isEmpty ? "Automatic" : Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
    }

    private func picker<T: Hashable>(_ label: String, key: WritableKeyPath<Preferences, T>, values: [T], title: @escaping (T) -> String) -> some View {
        HStack {
            Text(label).font(Theme.body(13, weight: .medium))
            Spacer()
            Picker(label, selection: Binding(get: { store.preferences[keyPath: key] }, set: { store.set(key, $0) })) {
                ForEach(values, id: \.self) { value in Text(title(value)).tag(value) }
            }.labelsHidden().frame(maxWidth: 175)
        }.padding(.vertical, 5)
    }

    private func toggle(_ label: String, key: WritableKeyPath<Preferences, Bool>) -> some View {
        Toggle(isOn: Binding(get: { store.preferences[keyPath: key] }, set: { store.set(key, $0) })) {
            Text(label).font(Theme.body(13, weight: .medium))
        }.toggleStyle(.switch).tint(Theme.chip).padding(.vertical, 4)
    }

    private func note(_ value: String) -> some View {
        Text(value).font(Theme.body(12)).foregroundColor(Theme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func install() {
        guard !installing else { return }
        installing = true
        feedback = nil
        Task {
            defer { installing = false }
            do { try await store.addAddon(address); address = "" }
            catch { feedback = error.localizedDescription }
        }
    }

    private func apply(pin: String) {
        do {
            try store.setPIN(pin, oldPIN: oldPIN)
            oldPIN = ""
            newPIN = ""
            feedback = pin.isEmpty ? "PIN removed." : "PIN saved."
        } catch { feedback = error.localizedDescription }
    }
}

@MainActor
struct SourceScreen: View {
    @EnvironmentObject private var store: AlderStore
    @State private var quality = "All qualities"
    @State private var mode = "All sources"
    @State private var providers = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeader(title: "Sources", subtitle: store.detail?.name) { store.cancelSources() }
            if store.finding && store.sourceList.isEmpty {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.gold)
                    Text("Checking your add-ons…").font(Theme.body(13)).foregroundColor(Theme.quiet)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.sourceList.isEmpty {
                EmptyState(icon: "play.slash", title: "No playable sources", detail: store.sourceNotes.first ?? "Your add-ons didn’t return any sources for this title.")
            } else {
                HStack {
                    Picker("Quality", selection: $quality) {
                        ForEach(["All qualities"] + Set(store.sourceList.map(\.quality)).filter { $0 != "—" }.sorted(by: >), id: \.self) {
                            Text($0).tag($0)
                        }
                    }.labelsHidden().frame(maxWidth: 140)
                    Picker("Type", selection: $mode) {
                        ForEach(["All sources", "Direct", "P2P", "External"], id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(maxWidth: 135)
                    Spacer()
                    if store.finding { ProgressView().controlSize(.small).accessibilityLabel("Checking more add-ons") }
                    if !store.sourceNotes.isEmpty { Button("Add-on Results") { providers.toggle() }.buttonStyle(GlassButtonStyle()) }
                }
                ScrollView {
                    if providers {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(store.sourceNotes, id: \.self) { Text($0).font(Theme.body(12)).foregroundColor(Theme.quiet) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    LazyVStack(spacing: 5) {
                        ForEach(store.sourceList.filter { matches($0) }) { source in
                            Button { store.useSource(source) } label: { row(source) }
                                .buttonStyle(.plain)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .padding(26).frame(width: 730, height: 505)
        .background(Theme.base).foregroundColor(Theme.ink)
        .onDisappear { if store.finding { store.cancelSources() } }
    }

    private func matches(_ source: Source) -> Bool {
        guard quality == "All qualities" || quality == source.quality else { return false }
        if mode == "P2P" { return source.isTorrent }
        if mode == "External" { return source.isExternal }
        if mode == "Direct" { return !source.isTorrent && !source.isExternal }
        return true
    }

    private func row(_ source: Source) -> some View {
        HStack(spacing: 13) {
            Text(source.quality).font(Theme.body(13, weight: .semibold)).foregroundColor(Theme.gold).frame(width: 47)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.title).font(Theme.body(13, weight: .semibold)).lineLimit(1)
                Text(store.preferences.rawSources ? source.description : (source.filename ?? source.description))
                    .font(Theme.body(11)).foregroundColor(Theme.quiet).lineLimit(store.preferences.rawSources ? 3 : 1)
                let tags = source.tags + (source.isTorrent ? ["P2P", source.seeders > 0 ? "\(source.seeders) seeders" : ""] : [])
                if !tags.isEmpty {
                    Text(tags.filter { !$0.isEmpty }.joined(separator: "  ·  ")).font(Theme.body(10)).foregroundColor(Theme.gold).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if source.id == store.sourceList.first?.id && !source.isExternal {
                Text("Best match").font(Theme.body(10, weight: .semibold)).padding(5).background(Theme.chip, in: Capsule())
            }
            Text(source.sizeLabel).font(Theme.body(11)).foregroundColor(Theme.quiet).frame(width: 61, alignment: .trailing)
            Image(systemName: source.isExternal ? "arrow.up.right.square" : "play.fill").font(.system(size: 10)).foregroundColor(Theme.gold)
        }
        .padding(11).contentShape(Rectangle())
        .background(Theme.glass, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.rim))
    }
}

@MainActor
struct InformationScreen: View {
    let media: Media
    @EnvironmentObject private var store: AlderStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHeader(title: media.name) { store.sheet = nil }
            MediaInfo(media: media)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let description = media.description { Text(description).font(Theme.body(14)).textSelection(.enabled) }
                    if !media.cast.isEmpty {
                        Caps("Cast")
                        Text(media.cast.joined(separator: "  ·  ")).font(Theme.body(13)).foregroundColor(Theme.quiet)
                    }
                    if !media.isSeries, !media.isLive {
                        let watched = WatchHistory.state(store.library[media.id]).int("flaggedWatched") > 0
                        Button(watched ? "Mark Unwatched" : "Mark Watched") { store.markWatched(media, episodes: [], watched: !watched) }
                            .buttonStyle(GlassButtonStyle())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(26).frame(width: 610, height: 400).background(Theme.base)
    }
}

@MainActor
struct ChangesScreen: View {
    @EnvironmentObject private var store: AlderStore
    private let features = [
        ("Discover", "Browse movies, shows and anime by genre, decade and catalog.", "discover"),
        ("Anime", "Open the Anime tab when your add-ons supply an anime catalog.", "anime"),
        ("Playback speed", "Choose a speed from 0.75× to 2× and keep it for your next episode.", "speed"),
        ("P2P sources", "Play torrent sources with the local Stremio streaming service.", "p2p")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            PanelHeader(title: "What’s New", subtitle: "Alder 1.4.1") { store.sheet = nil }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(features, id: \.0) { feature in
                        HStack(spacing: 15) {
                            if let url = Bundle.main.url(forResource: feature.2, withExtension: "webp", subdirectory: "whats-new"),
                               let image = NSImage(contentsOf: url) {
                                Image(nsImage: image).resizable().scaledToFit().frame(width: 145)
                                    .clipShape(RoundedRectangle(cornerRadius: 7)).accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(feature.0).font(Theme.serif(24))
                                Text(feature.1).font(Theme.body(12)).foregroundColor(Theme.quiet)
                            }
                            Spacer()
                        }
                    }
                }
            }.scrollIndicators(.hidden)
        }.padding(26).frame(width: 625, height: 475).background(Theme.base).foregroundColor(Theme.ink)
    }
}
