import AppKit
import SwiftUI

@MainActor
struct BrowseScreen: View {
    private enum PosterSection: Hashable {
        case continuing, catalog(String), grid(Tab)
    }

    private struct PosterLocation: Hashable {
        let section: PosterSection
        let key: String
    }

    @EnvironmentObject private var store: AlderStore
    @Environment(\.alderScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hero: Media?
    @State private var expandedHero: Media?
    @State private var hoveredPoster: PosterLocation?
    @State private var keyboardPoster: PosterLocation?
    @State private var expandedPoster: PosterLocation?
    @State private var preferPointer = false
    @State private var query = ""
    @State private var results: [Media] = []
    @State private var searching = false
    @State private var kind = "Movies"
    @State private var genre = "All genres"
    @State private var decade = "All decades"
    @State private var service = "All services"
    @State private var sort = "Popular"
    @State private var grid: [Media] = []
    @State private var liveListing: LiveCatalogListing?
    @State private var livePageTask: Task<Void, Never>?
    @State private var page = 0
    @State private var hasMore = false
    @State private var gridLoading = false
    @State private var tmdbGenres: [LookupOption] = []
    @State private var tmdbProviders: [LookupOption] = []
    @State private var tmdbAvailable = false
    @State private var pendingRemove: Media?
    @FocusState private var searchFocused: Bool
    @FocusState private var nativePosterFocus: PosterLocation?

    private var margin: CGFloat { 48 * scale }
    private var browseRows: [CatalogRow] {
        (store.tab == .live ? store.liveRows : store.rows).filter { row in
            let catalog = row.catalog
            if store.preferences.hiddenRows.contains(row.id) { return false }
            switch store.tab {
            case .home: return store.preferences.showFeatured && (catalog.type == "movie" || catalog.type == "series") && !catalog.isAnime
            case .shows: return catalog.type == "series" && !catalog.isAnime
            case .movies: return catalog.type == "movie" && !catalog.isAnime
            case .anime: return catalog.isAnime
            case .live: return catalog.isLive
            default: return false
            }
        }
    }
    private var visibleRows: ArraySlice<CatalogRow> {
        let rows = browseRows
        return store.tab == .live ? rows[...] : rows.prefix(18)
    }
    private var defaultHero: Media? {
        switch store.tab {
        case .home: return store.continueWatching.first ?? browseRows.first?.media.first
        case .live where liveListing != nil: return liveListing?.media.first
        case .library: return filteredLibrary.first
        case .discover: return grid.first
        case .search: return results.first
        default: return browseRows.first?.media.first
        }
    }
    private var currentHero: Media? { expandedHero ?? hero ?? defaultHero }
    private var noRows: Bool { browseRows.isEmpty && (store.tab != .home || store.continueWatching.isEmpty) }
    private var isGrid: Bool { [.discover, .library, .search].contains(store.tab) || (store.tab == .live && liveListing != nil) }
    private var highlightedPoster: PosterLocation? {
        guard store.detail == nil, store.playback == nil, store.sheet == nil else { return nil }
        return preferPointer ? hoveredPoster ?? keyboardPoster : keyboardPoster ?? hoveredPoster
    }
    private var heroNeedsDetails: Bool {
        !isGrid || (expandedPoster?.key != nil && expandedPoster?.key == (hero ?? defaultHero)?.key)
    }
    private var heroDetailsTaskID: String {
        [store.selected.uuidString, store.tab.id, (hero ?? defaultHero)?.key ?? "", heroNeedsDetails ? "details" : "summary"].joined(separator: "|")
    }
    private var previewAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.22) }

    var body: some View {
        GeometryReader { area in
            ZStack(alignment: .top) {
                ArtBackdrop(url: currentHero?.background, subtle: isGrid)
                    .animation(.easeInOut(duration: 0.24), value: currentHero?.key)
                VStack(spacing: 0) {
                    navigation
                        .padding(.horizontal, margin)
                        .padding(.top, max(30, 23 * scale))
                        .padding(.bottom, 15 * scale)
                    switch store.tab {
                    case .live where liveListing != nil: liveGrid(width: area.size.width)
                    case .discover: discover(width: area.size.width)
                    case .library: library(width: area.size.width)
                    case .search: search(width: area.size.width)
                    default: shelves(size: area.size)
                    }
                }
            }
        }
        .onChange(of: store.tab) { next in
            closeLiveCatalog()
            resetPosterSelection()
            hero = nil
            expandedHero = nil
            genre = "All genres"
            decade = "All decades"
            if next == .search {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
        .onChange(of: store.selected) { _ in
            closeLiveCatalog()
            resetPosterSelection()
            hero = nil
            expandedHero = nil
            query = ""
            results = []
            grid = []
        }
        .onDisappear { closeLiveCatalog() }
        .onChange(of: store.detail?.key) { if $0 != nil { resetPosterSelection() } }
        .onChange(of: store.playback?.id) { if $0 != nil { resetPosterSelection() } }
        .onChange(of: nativePosterFocus) { if let location = $0 { selectWithKeyboard(location) } }
        .onChange(of: highlightedPoster) { location in
            guard let location, let media = media(at: location), hero?.key != media.key else { return }
            expandedHero = nil
            hero = media
        }
        .task(id: highlightedPoster) {
            let location = highlightedPoster
            if expandedPoster != location { withAnimation(previewAnimation) { expandedPoster = nil } }
            guard let location, media(at: location)?.canExpandPoster == true else { return }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, highlightedPoster == location else { return }
            withAnimation(previewAnimation) { expandedPoster = location }
        }
        .task(id: heroDetailsTaskID) {
            guard let item = hero ?? defaultHero else { expandedHero = nil; return }
            expandedHero = nil
            guard heroNeedsDetails else { return }
            if !isGrid { try? await Task.sleep(nanoseconds: 170_000_000) }
            guard !Task.isCancelled else { return }
            let enriched = await store.resolvedDetails(item)
            guard !Task.isCancelled else { return }
            expandedHero = enriched
        }
        .alert("Remove from My Alder?", isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } })) {
            Button("Cancel", role: .cancel) { pendingRemove = nil }
            Button("Remove", role: .destructive) {
                if let pendingRemove, store.isSaved(pendingRemove) { store.toggleSaved(pendingRemove) }
                pendingRemove = nil
            }
        } message: { Text(pendingRemove?.name ?? "") }
    }

    private func resetPosterSelection() {
        hoveredPoster = nil
        keyboardPoster = nil
        nativePosterFocus = nil
        expandedPoster = nil
        preferPointer = false
    }

    private func media(at location: PosterLocation) -> Media? {
        posterItems(in: location.section).first { $0.key == location.key }
    }

    private func posterItems(in section: PosterSection) -> [Media] {
        switch section {
        case .continuing: return store.continueWatching
        case .catalog(let id): return browseRows.first { $0.id == id }.map { Array($0.media.prefix(30)) } ?? []
        case .grid(.live): return liveListing?.media ?? []
        case .grid(.discover): return grid
        case .grid(.library): return filteredLibrary
        case .grid(.search): return results
        case .grid: return []
        }
    }

    private var navigation: some View {
        ZStack {
            HStack {
                Menu {
                    Button("Profiles…") { store.sheet = .profiles }
                    Button("Settings…") { store.sheet = .settings }
                    if !store.profile.linked { Button("Connect Stremio…") { store.sheet = .profiles; store.signIn() } }
                    Divider()
                    Button("What’s New") { store.sheet = .whatsNew }
                } label: {
                    Text(store.profile.initials).font(Theme.body(13, weight: .semibold)).foregroundColor(Theme.gold)
                        .frame(width: 32, height: 32)
                        .background(Theme.glass, in: Circle()).overlay(Circle().strokeBorder(Theme.rim))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Profile and settings")
                Spacer()
                ClockLabel()
            }
            HStack(spacing: 0) {
                ForEach(store.tabs) { tab in
                    Button {
                        store.tab = tab
                    } label: {
                        ZStack(alignment: .bottom) {
                            if tab == .search {
                                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium))
                            } else {
                                Text(tab.rawValue).font(Theme.body(14 * min(scale, 1.12), weight: .medium))
                            }
                            if tab == store.tab {
                                Circle().fill(Theme.gold).frame(width: 3.5, height: 3.5).offset(y: 7)
                            }
                        }
                        .foregroundColor(tab == store.tab ? Theme.ink : Theme.quiet)
                        .padding(.horizontal, 13 * min(scale, 1.22)).frame(height: 41 * min(scale, 1.23))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.rawValue)
                    .accessibilityAddTraits(tab == store.tab ? .isSelected : [])
                }
            }
            .padding(.horizontal, 7)
            .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.rim))
        }
    }

    private func shelves(size: CGSize) -> some View {
        ScrollViewReader { vertical in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 19 * scale) {
                    if let media = currentHero {
                        VStack(alignment: .leading, spacing: 8 * scale) {
                            Button { store.show(media) } label: {
                                TitleArtwork(media: media, height: 65 * scale)
                            }.buttonStyle(.plain)
                            MediaInfo(media: media)
                            if let description = media.description {
                                Text(description).font(Theme.body(14 * scale, weight: .medium))
                                    .lineSpacing(2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: 550 * scale, alignment: .bottomLeading)
                        .frame(height: max(115, size.height * 0.31 - 30 * scale), alignment: .bottomLeading)
                        .padding(.horizontal, margin)
                        .padding(.bottom, 3 * scale)
                    }

                    if store.tab == .home, !store.continueWatching.isEmpty {
                        shelf("Continue", items: store.continueWatching, section: .continuing, viewport: size.width, watching: true)
                            .id(PosterSection.continuing)
                    }
                    ForEach(visibleRows) { row in
                        shelf(row.catalog.name, items: Array(row.media.prefix(30)), section: .catalog(row.id), viewport: size.width, row: row)
                            .id(PosterSection.catalog(row.id))
                    }

                    if noRows {
                        if store.tab == .live ? store.loadingLive : store.loading {
                            ProgressView().tint(Theme.gold).frame(maxWidth: .infinity).padding(.top, 70)
                        } else if store.tab == .live {
                            EmptyState(icon: "dot.radiowaves.left.and.right", title: "No live channels",
                                       detail: "Connect a Stremio account with a live TV add-on or add its manifest here.")
                            Button("Open Add-ons") { store.sheet = .addons }.buttonStyle(GlassButtonStyle(primary: true))
                                .frame(maxWidth: .infinity)
                        } else {
                            EmptyState(icon: "rectangle.stack", title: "No catalogs yet",
                                       detail: "Connect Stremio or add a catalog in Settings → Add-ons.")
                            Button("Refresh") { store.refresh() }.buttonStyle(GlassButtonStyle())
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(.bottom, 26)
            }
            .scrollIndicators(.hidden)
            .background(PosterKeyboardInput { key in handleShelfKeyboard(key, using: vertical) })
            .id(store.tab)
        }
    }

    private func shelf(_ name: String, items: [Media], section: PosterSection, viewport: CGFloat,
                       watching: Bool = false, row: CatalogRow? = nil) -> some View {
        let widths: (poster: CGFloat, channel: CGFloat)
        switch store.preferences.posterSize {
        case "Large": widths = (110, 192)
        case "Small": widths = (78, 144)
        default: widths = (93, 168)
        }
        return VStack(alignment: .leading, spacing: 7 * scale) {
            HStack {
                Caps(name)
                if let row, row.catalog.isLive {
                    Text(row.catalog.addon.name).font(Theme.body(11)).foregroundColor(Theme.quiet)
                    Spacer()
                    Button("See All") { openLiveCatalog(row) }.buttonStyle(GlassButtonStyle())
                }
            }.padding(.horizontal, margin)
            ScrollViewReader { horizontal in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12 * scale) {
                        ForEach(items, id: \.key) { media in
                            let location = PosterLocation(section: section, key: media.key)
                            let width = (media.isLive ? widths.channel : widths.poster) * scale
                            let limit = max(width, viewport - margin * 2)
                            posterButton(media, at: location, width: width, previewLimit: limit, watching: watching, row: row)
                                .id(location)
                        }
                    }
                    .padding(.horizontal, margin)
                    .padding(.vertical, 8 * scale)
                }
                .scrollIndicators(.hidden)
                .focusSection()
                .task(id: expandedPoster) {
                    guard let expandedPoster, expandedPoster.section == section else { return }
                    if !reduceMotion { try? await Task.sleep(nanoseconds: 220_000_000) }
                    guard !Task.isCancelled else { return }
                    withAnimation(previewAnimation) { horizontal.scrollTo(expandedPoster) }
                }
                .task(id: keyboardPoster) {
                    if let keyboardPoster, keyboardPoster.section == section { horizontal.scrollTo(keyboardPoster) }
                }
            }
            if watching, let media = currentHero, let entry = store.library[media.id] {
                let state = WatchHistory.state(entry)
                let offset = Double(state.int("timeOffset")) / 1000
                let duration = Double(state.int("duration")) / 1000
                if offset > 1 {
                    Text(duration > offset ? "\(clockText(duration - offset)) left  ·  Stopped at \(clockText(offset))" : "Stopped at \(clockText(offset))")
                        .font(Theme.body(12)).padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Theme.glass, in: Capsule()).overlay(Capsule().strokeBorder(Theme.rim))
                        .padding(.leading, margin)
                }
            }
        }
    }

    private func openLiveCatalog(_ row: CatalogRow) {
        closeLiveCatalog()
        liveListing = LiveCatalogListing(row)
    }

    private func closeLiveCatalog() {
        livePageTask?.cancel()
        livePageTask = nil
        liveListing = nil
        resetPosterSelection()
        hero = nil
        expandedHero = nil
    }

    private func liveGrid(width: CGFloat) -> some View {
        let more: (() -> Void)? = liveListing?.nextOffset == nil ? nil : { loadLivePage() }
        return VStack(alignment: .leading) {
            HStack {
                Button("Back to Live") { closeLiveCatalog() }.buttonStyle(GlassButtonStyle())
                Text(liveListing?.catalog.name ?? "").font(Theme.serif(23 * scale))
            }.padding(.horizontal, margin)
            posterGrid(liveListing?.media ?? [], width: width, more: more, busy: livePageTask != nil)
        }
    }

    private func loadLivePage() {
        guard let catalog = liveListing?.catalog, let offset = liveListing?.nextOffset, livePageTask == nil else { return }
        livePageTask = Task {
            defer { if !Task.isCancelled { livePageTask = nil } }
            do {
                let page = try await Service.catalogPage(catalog, extras: ["skip": String(offset)])
                guard !Task.isCancelled else { return }
                liveListing?.append(page)
            } catch {
                if !Task.isCancelled { store.message = "Couldn’t load more channels. " + error.localizedDescription }
            }
        }
    }

    private func handleShelfKeyboard(_ key: PosterKey, using vertical: ScrollViewProxy) -> Bool {
        var sections: [PosterSection] = visibleRows.map { .catalog($0.id) }
        if store.tab == .home && !store.continueWatching.isEmpty { sections.insert(.continuing, at: 0) }
        guard let first = sections.first, let item = posterItems(in: first).first else { return false }
        return handlePosterKeyboard(key, first: PosterLocation(section: first, key: item.key)) { current, direction in
            guard let row = sections.firstIndex(of: current.section) else { return nil }
            if direction == .left || direction == .right {
                return adjacentPoster(to: current, by: direction == .left ? -1 : 1)
            }
            let nextRow = row + (direction == .up ? -1 : 1)
            guard sections.indices.contains(nextRow) else { return nil }
            let oldItems = posterItems(in: current.section)
            let column = oldItems.firstIndex { $0.key == current.key } ?? 0
            let section = sections[nextRow]
            let items = posterItems(in: section)
            guard let item = items.indices.contains(column) ? items[column] : items.last else { return nil }
            return PosterLocation(section: section, key: item.key)
        } reveal: { location in
            if keyboardPoster?.section != location.section { vertical.scrollTo(location.section) }
        }
    }

    private func handlePosterKeyboard(_ key: PosterKey, first: PosterLocation,
                                      move: (PosterLocation, PosterKey) -> PosterLocation?,
                                      reveal: (PosterLocation) -> Void) -> Bool {
        guard store.detail == nil, store.playback == nil, store.sheet == nil, !searchFocused else { return false }
        switch key {
        case .tab:
            keyboardPoster = nil
            return false
        case .activate:
            guard let keyboardPoster, let media = media(at: keyboardPoster) else { return false }
            store.show(media)
        default:
            let current = highlightedPoster.flatMap { media(at: $0) != nil ? $0 : nil }
            let target = current.map { move($0, key) ?? $0 } ?? first
            reveal(target)
            selectWithKeyboard(target)
            if nativePosterFocus != nil { nativePosterFocus = target }
        }
        return true
    }

    private func selectWithKeyboard(_ location: PosterLocation) {
        preferPointer = false
        keyboardPoster = location
    }

    private func adjacentPoster(to current: PosterLocation, by step: Int) -> PosterLocation? {
        let items = posterItems(in: current.section)
        guard let index = items.firstIndex(where: { $0.key == current.key }), items.indices.contains(index + step) else { return nil }
        return PosterLocation(section: current.section, key: items[index + step].key)
    }

    private func posterButton(_ media: Media, at location: PosterLocation, width: CGFloat, previewLimit: CGFloat,
                              gridX: CGFloat? = nil, watching: Bool = false, row: CatalogRow? = nil) -> some View {
        let state = WatchHistory.state(store.library[media.id])
        let duration = state.int("duration")
        let progress = watching && duration > 0 ? Double(state.int("timeOffset")) / Double(duration) : 0
        let badge: String? = watching && store.preferences.showEpisodeBadges && state.int("timeOffset") == 1 ? "+1" : nil
        let isExpanded = expandedPoster == location && media.canExpandPoster
        let height = Poster.height(for: media, width: width)
        let previewWidth = isExpanded ? min(height * 16 / 9, previewLimit) : nil
        let shift = -max(0, (gridX ?? 0) + (previewWidth ?? width) - previewLimit)
        let focused = highlightedPoster.map { $0 == location } ?? ((hero ?? defaultHero)?.key == media.key)
        return Button {
            store.show(media)
        } label: {
            Poster(media: media, width: width, focused: focused, progress: progress, badge: badge,
                   previewWidth: previewWidth, previewDetails: expandedHero?.key == media.key ? expandedHero : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: previewWidth ?? width, height: height)
        .contentShape(Rectangle())
        .focusable()
        .focused($nativePosterFocus, equals: location)
        .onHover { hovering in
            if hovering {
                hoveredPoster = location
                preferPointer = true
            } else if hoveredPoster == location {
                hoveredPoster = nil
            }
        }
        .onDisappear { if hoveredPoster == location { hoveredPoster = nil } }
        .contextMenu {
            Button("Open Title") { store.show(media) }
            Button(store.isSaved(media) ? "Remove from My Alder…" : "Add to My Alder") {
                if store.isSaved(media) { pendingRemove = media } else { store.toggleSaved(media) }
            }
            if watching { Button("Remove from Continue Watching") { store.hideContinue(media) } }
            if let row {
                Button("Hide \(row.catalog.name) Row") {
                    store.set(\.hiddenRows, store.preferences.hiddenRows + [row.id])
                }
            }
        }
        .offset(x: shift)
        .frame(width: gridX == nil ? nil : width, alignment: .leading)
        .zIndex(isExpanded ? 1 : 0)
    }

    private var discoverCatalogs: [Catalog] {
        store.catalogs.filter {
            guard $0.browsable, service == "All services" || $0.addon.name == service else { return false }
            if kind == "Anime" { return $0.isAnime || ($0.type == "series" && $0.catalogID == "top") }
            return !$0.isAnime && $0.type == (kind == "Movies" ? "movie" : "series")
        }
    }
    private var genres: [String] {
        if tmdbAvailable { return tmdbGenres.map(\.name) }
        return Set(discoverCatalogs.filter { $0.catalogID != "year" }.flatMap { $0.options["genre"] ?? [] })
            .filter { $0 != "None" && Int($0) == nil }.sorted()
    }
    private var discoverID: String {
        ([kind, genre, decade, service, sort, store.selected.uuidString, store.metadataRevision.uuidString, store.preferences.metadataLanguage ?? ""] + store.addons.map(\.id)).joined(separator: "|")
    }

    private func discover(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            HStack(spacing: 8 * scale) {
                ForEach(["Movies", "Shows", "Anime"], id: \.self) { type in
                    Button(type) {
                        kind = type
                        hero = nil
                        genre = "All genres"
                        service = "All services"
                    }.buttonStyle(GlassButtonStyle(selected: kind == type))
                }
                Spacer(minLength: 5)
                filter(genre, options: ["All genres"] + genres, selection: $genre)
                filter(decade, options: decades, selection: $decade)
                filter(service, options: ["All services"] + discoverServices, selection: $service)
                filter("Sort: " + sort, options: ["Popular", "Top rated", "Newest"], selection: $sort)
            }.padding(.horizontal, margin)
            if let media = currentHero { gridTitle(media) }
            if grid.isEmpty {
                if gridLoading || store.loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { EmptyState(icon: "sparkle.magnifyingglass", title: "No matching titles", detail: "Try a different genre, decade or service.") }
            } else {
                posterGrid(grid, width: width, more: hasMore ? {
                    Task { await loadDiscover(next: true) }
                } : nil, busy: gridLoading)
            }
        }
        .task(id: discoverID) { await loadDiscover(next: false) }
    }

    private var discoverServices: [String] {
        if tmdbAvailable { return unique(tmdbProviders.map(\.name), by: { $0 }) }
        return Set(store.catalogs.filter(\.browsable).map(\.addon.name)).sorted()
    }

    private func loadDiscover(next: Bool) async {
        let request = discoverID
        if next && gridLoading { return }
        let targetPage = next ? page + 1 : 0
        if !next { grid = []; hero = nil }
        gridLoading = true
        defer { if discoverID == request && !Task.isCancelled { gridLoading = false } }
        if let tmdb = await store.tmdb {
            do {
                let options = try await tmdb.options(kind: kind)
                guard discoverID == request, !Task.isCancelled else { return }
                let categories = Dictionary(options.genres.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                let result = try await tmdb.discover(kind: kind, genre: options.genres.first { $0.name == genre }?.id,
                    decade: Int(decade.prefix(4)), provider: options.providers.first { $0.name == service }?.id,
                    sort: sort, page: targetPage + 1, genreNames: categories)
                guard discoverID == request, !Task.isCancelled else { return }
                tmdbGenres = options.genres
                tmdbProviders = options.providers
                tmdbAvailable = true
                grid = unique((next ? grid : []) + result.titles, by: \.key)
                page = targetPage
                hasMore = result.hasMore
                return
            } catch {
                guard discoverID == request, !Task.isCancelled else { return }
            }
        }
        tmdbAvailable = false
        let candidates = discoverCatalogs
        let selected: [Catalog]
        if decade != "All decades", genre == "All genres", let range = Int(decade.prefix(4)),
           let yearly = candidates.first(where: { $0.catalogID == "year" }) {
            let current = Calendar.current.component(.year, from: Date())
            let years = Array(range..<(range + 10)).filter { $0 <= current }.reversed()
            let preferredYears = Array(years)
            let all = await withTaskGroup(of: [Media].self) { group in
                for year in preferredYears {
                    group.addTask { (try? await Service.catalog(yearly, extras: ["genre": String(year), "skip": String(targetPage * 100)])) ?? [] }
                }
                var found: [Media] = []
                for await result in group { found += result }
                return found
            }
            guard discoverID == request, !Task.isCancelled else { return }
            acceptDiscover(all, page: targetPage, potentialMore: !all.isEmpty && targetPage < 4)
            return
        } else if genre == "All genres" {
            selected = candidates.filter { $0.catalogID != "year" && (targetPage == 0 || $0.supported.contains("skip")) }
        } else {
            selected = candidates.filter { $0.catalogID != "year" && $0.options["genre"]?.contains(genre) == true && (targetPage == 0 || $0.supported.contains("skip")) }
        }
        var extras: [String: String] = genre == "All genres" ? [:] : ["genre": genre]
        if targetPage > 0 { extras["skip"] = String(targetPage * 100) }
        let rows = await Service.rows(selected, extras: extras, limit: 10)
        guard discoverID == request, !Task.isCancelled else { return }
        let all = unique(rows.flatMap(\.media), by: \.key)
        acceptDiscover(all, page: targetPage, potentialMore: rows.contains { $0.catalog.supported.contains("skip") } && targetPage < 10)
    }

    private func acceptDiscover(_ all: [Media], page targetPage: Int, potentialMore: Bool) {
        var items = all.filter { media in
            let sameDecade = decade == "All decades" || Int(media.year?.prefix(4) ?? "").map { "\($0 / 10 * 10)s" == decade } == true
            let sameKind = kind != "Anime" || discoverCatalogs.contains(where: \.isAnime) || media.genres.contains("Animation")
            return sameDecade && sameKind
        }
        if sort == "Top rated" { items.sort { (Double($0.rating ?? "0") ?? 0) > (Double($1.rating ?? "0") ?? 0) } }
        if sort == "Newest" { items.sort { ($0.year ?? "") > ($1.year ?? "") } }
        let existing = targetPage == 0 ? [] : grid
        grid = unique(existing + items, by: \.key)
        page = targetPage
        hasMore = potentialMore && (!all.isEmpty || targetPage == 0)
    }

    private var decades: [String] {
        let latest = Calendar.current.component(.year, from: Date()) / 10 * 10
        return ["All decades"] + stride(from: latest, through: 1920, by: -10).map { "\($0)s" }
    }
    private var filteredLibrary: [Media] {
        store.saved.map { item in store.rows.lazy.flatMap(\.media).first(where: { $0.key == item.key }) ?? item }
            .filter { item in
                (genre == "All genres" || item.genres.contains(genre)) &&
                (decade == "All decades" || Int(item.year?.prefix(4) ?? "").map { "\($0 / 10 * 10)s" == decade } == true)
            }
    }

    private func library(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            HStack {
                Text("My Alder").font(Theme.serif(35 * scale))
                Spacer()
                let options = Set(store.saved.flatMap { item in store.rows.lazy.flatMap(\.media).first { $0.key == item.key }?.genres ?? item.genres }).sorted()
                filter(genre, options: ["All genres"] + options, selection: $genre)
                filter(decade, options: decades, selection: $decade)
            }.padding(.horizontal, margin)
            if let media = currentHero { gridTitle(media) }
            if filteredLibrary.isEmpty {
                EmptyState(icon: "bookmark", title: store.saved.isEmpty ? "Your list is empty" : "No matching titles",
                           detail: store.saved.isEmpty ? "Open a title and select + to save it here." : "Try a different genre or decade.")
            } else { posterGrid(filteredLibrary, width: width) }
        }
    }

    private func search(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 13 * scale) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundColor(Theme.gold)
                TextField("Search movies, shows and anime", text: $query)
                    .textFieldStyle(.plain).font(Theme.body(16 * scale)).focused($searchFocused)
                    .onSubmit { searchFocused = false }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(Theme.quiet) }.buttonStyle(.plain)
                }
            }
            .padding(13).background(Theme.glass, in: Capsule()).overlay(Capsule().strokeBorder(Theme.rim))
            .padding(.horizontal, margin)
            if results.isEmpty {
                if searching { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else {
                    EmptyState(icon: "magnifyingglass", title: query.isEmpty ? "Search Alder" : "No matches",
                               detail: query.isEmpty ? "Search across your installed add-ons." : "Try a shorter title or another spelling.")
                }
            } else {
                if let media = currentHero { gridTitle(media) }
                posterGrid(results, width: width)
            }
        }
        .task(id: query + "|" + store.addons.map(\.id).joined(separator: "|")) {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { results = []; searching = false; hero = nil; return }
            searching = true
            try? await Task.sleep(nanoseconds: 260_000_000)
            guard !Task.isCancelled else { return }
            let rows = await Service.rows(store.catalogs.filter(\.searchable), extras: ["search": text], limit: 18)
            guard !Task.isCancelled else { return }
            func score(_ media: Media) -> Int {
                let name = media.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                let needle = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                let normalized = name.hasPrefix("the ") ? String(name.dropFirst(4)) : name
                if name == needle || normalized == needle { return 0 }
                if name.hasPrefix(needle) || normalized.hasPrefix(needle) { return 1 }
                return name.contains(needle) ? 2 : 3
            }
            results = unique(rows.flatMap(\.media), by: \.key).enumerated().sorted {
                (score($0.element), $0.offset) < (score($1.element), $1.offset)
            }.map(\.element)
            hero = nil
            searching = false
        }
    }

    private func filter(_ label: String, options: [String], selection: Binding<String>) -> some View {
        Menu {
            ForEach(options, id: \.self) { value in Button(value) { selection.wrappedValue = value } }
        } label: {
            HStack(spacing: 6) {
                Text(label).lineLimit(1).font(Theme.body(12 * min(scale, 1.15), weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .padding(.horizontal, 9 * min(scale, 1.12)).padding(.vertical, 7)
            .background(Theme.glass, in: Capsule())
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize(horizontal: true, vertical: false)
    }

    private func gridTitle(_ media: Media) -> some View {
        HStack(spacing: 8) {
            Text(media.name).font(Theme.serif(23 * scale)).lineLimit(1)
            MediaInfo(media: media)
        }.frame(height: 27 * scale).padding(.horizontal, margin)
    }

    private func posterGrid(_ items: [Media], width: CGFloat, more: (() -> Void)? = nil, busy: Bool = false) -> some View {
        let count = width > 1300 ? 7 : width > 920 ? 6 : 5
        let gap = 13 * scale
        let posterWidth = max(56, (width - margin * 2 - CGFloat(count - 1) * gap) / CGFloat(count))
        let contentWidth = CGFloat(count) * posterWidth + CGFloat(count - 1) * gap
        let section = PosterSection.grid(store.tab)
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(posterWidth), spacing: gap), count: count), spacing: gap * 1.6) {
                    ForEach(Array(items.enumerated()), id: \.element.key) { index, media in
                        let location = PosterLocation(section: section, key: media.key)
                        let columnX = CGFloat(index % count) * (posterWidth + gap)
                        posterButton(media, at: location, width: posterWidth, previewLimit: contentWidth, gridX: columnX)
                            .id(location)
                    }
                }
                .padding(.horizontal, margin)
                .padding(.top, 9)
                .padding(.bottom, 25)
                if let more { Button(busy ? "Loading…" : "Load More", action: more).buttonStyle(GlassButtonStyle()).disabled(busy).padding(.bottom, 24) }
            }
            .scrollIndicators(.hidden)
            .focusSection()
            .background(PosterKeyboardInput { key in
                guard let first = items.first else { return false }
                return handlePosterKeyboard(key, first: PosterLocation(section: section, key: first.key)) { current, direction in
                    let steps: [PosterKey: Int] = [.left: -1, .right: 1, .up: -count, .down: count]
                    guard let step = steps[direction] else { return nil }
                    return adjacentPoster(to: current, by: step)
                } reveal: { location in scroll.scrollTo(location) }
            })
        }
    }
}

private enum PosterKey {
    case left, right, up, down, activate, tab

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 48 where modifiers.isEmpty || modifiers == .shift: self = .tab
        case 123 where modifiers.isEmpty: self = .left
        case 124 where modifiers.isEmpty: self = .right
        case 125 where modifiers.isEmpty: self = .down
        case 126 where modifiers.isEmpty: self = .up
        case 36, 49, 76:
            guard modifiers.isEmpty else { return nil }
            self = .activate
        default: return nil
        }
    }
}

private struct PosterKeyboardInput: NSViewRepresentable {
    let handle: (PosterKey) -> Bool

    final class Coordinator {
        var handle: ((PosterKey) -> Bool)?
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard let window = view?.window, window === event.window, !(window.firstResponder is NSTextView),
                  let key = PosterKey(event), coordinator?.handle?(key) == true else { return event }
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.handle = handle }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

@MainActor
struct DetailScreen: View {
    @EnvironmentObject private var store: AlderStore
    @Environment(\.alderScale) private var scale
    let media: Media
    @State private var season: Int?
    @State private var confirmsRemoval = false
    @State private var similar: [Media] = []

    private var hasEpisodes: Bool { !media.isLive && !media.episodes.isEmpty }

    var body: some View {
        let episode = store.preferredEpisode(for: media)
        return GeometryReader { area in
            ZStack(alignment: .topLeading) {
                ArtBackdrop(url: media.background)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24 * scale) {
                        HStack {
                            Button { store.closeDetail() } label: { Label("Back", systemImage: "chevron.left") }
                                .buttonStyle(GlassButtonStyle())
                            Spacer()
                            ClockLabel()
                        }
                        Spacer(minLength: max(22, area.size.height * 0.12))
                        title(episode: episode)
                        if hasEpisodes { episodesSection(episode: episode) }
                        if !similar.isEmpty { similarSection }
                    }
                    .padding(.horizontal, 48 * scale)
                    .padding(.top, 32 * scale)
                    .padding(.bottom, 35 * scale)
                }.scrollIndicators(.hidden)
            }
        }
        .accessibilityLabel(media.name)
        .alert("Remove from My Alder?", isPresented: $confirmsRemoval) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { store.toggleSaved(media) }
        } message: { Text(media.name) }
        .task(id: media.key) {
            let candidates = store.catalogs.filter { $0.type == media.type && $0.supported.contains("similar") }
            let rows = await Service.rows(candidates, extras: ["similar": media.id], limit: 5)
            guard !Task.isCancelled else { return }
            similar = unique(rows.flatMap(\.media).filter { $0.key != media.key }, by: \.key)
        }
    }

    private func title(episode: Episode?) -> some View {
        let resumePoint = WatchHistory.resume(store.library[media.id], video: episode?.id ?? media.id)
        return VStack(alignment: .leading, spacing: 11 * scale) {
            TitleArtwork(media: media, height: 98 * scale)
            MediaInfo(media: media)
            if let description = media.description {
                Text(description).font(Theme.body(15 * scale, weight: .medium))
                    .lineSpacing(2.5).lineLimit(3).frame(maxWidth: 560 * scale, alignment: .leading)
            }
            if !media.cast.isEmpty {
                HStack(spacing: 7) {
                    ForEach(Array(media.cast.prefix(3).enumerated()), id: \.offset) { _, name in
                        Button(name) { store.sheet = .information }.buttonStyle(GlassButtonStyle()).lineLimit(1)
                    }
                    if media.cast.count > 3 {
                        Button("+\(media.cast.count - 3) more") { store.sheet = .information }.buttonStyle(GlassButtonStyle())
                    }
                }
            }
            if resumePoint > 0 {
                let duration = Double(WatchHistory.state(store.library[media.id]).int("duration")) / 1000
                Text(duration > resumePoint ? "\(clockText(duration - resumePoint)) left  ·  Stopped at \(clockText(resumePoint))" : "Stopped at \(clockText(resumePoint))")
                    .font(Theme.body(12, weight: .medium)).foregroundColor(Theme.quiet)
                if duration > 0 {
                    ProgressView(value: min(1, resumePoint / duration)).tint(Theme.gold).frame(width: 220 * scale)
                }
            }
            HStack(spacing: 8 * scale) {
                Button { store.play(media, episode: episode) } label: {
                    Label(resumePoint > 0 ? "Resume" : "Play", systemImage: "play.fill")
                }.buttonStyle(GlassButtonStyle(primary: true))
                    .disabled(media.isSeries && episode == nil && store.detailsLoading)
                    .contextMenu {
                        Button("Choose Source") { store.play(media, episode: episode, choose: true) }
                        if resumePoint > 0 { Button("Play from Beginning") { store.play(media, episode: episode, startOver: true) } }
                    }
                icon("list.bullet.rectangle", label: "Sources") { store.play(media, episode: episode, choose: true) }
                if resumePoint > 0 { icon("arrow.counterclockwise", label: "Play from Beginning") { store.play(media, episode: episode, startOver: true) } }
                icon(store.isSaved(media) ? "checkmark" : "plus", label: store.isSaved(media) ? "Remove from My Alder" : "Add to My Alder") {
                    if store.isSaved(media) { confirmsRemoval = true } else { store.toggleSaved(media) }
                }
                icon("info.circle", label: "Information") { store.sheet = .information }
                if let trailer = media.trailer { icon("film", label: "Trailer") { NSWorkspace.shared.open(trailer) } }
                if let episode { Text(episode.label).font(Theme.body(12)).foregroundColor(Theme.quiet) }
                if store.detailsLoading { ProgressView().controlSize(.small) }
            }
        }
    }

    private func episodesSection(episode: Episode?) -> some View {
        let ordered = media.episodeOrder
        let seasons = unique(ordered.map(\.season), by: { $0 })
        let active = season ?? episode?.season ?? seasons.first
        let watched = WatchHistory.watched(store.library[media.id], videos: ordered)
        return VStack(alignment: .leading, spacing: 13 * scale) {
            Caps("Episodes")
            ScrollView(.horizontal) {
                HStack {
                    ForEach(seasons, id: \.self) { item in
                        Button(item == 0 ? "Specials" : "Season \(item)") { season = item }
                            .buttonStyle(GlassButtonStyle(selected: active == item))
                            .contextMenu {
                                Button("Mark Season Watched") { store.markWatched(media, episodes: media.episodes.filter { $0.season == item && $0.available }, watched: true) }
                                Button("Mark Season Unwatched") { store.markWatched(media, episodes: media.episodes.filter { $0.season == item }, watched: false) }
                            }
                    }
                }
            }.scrollIndicators(.hidden)
            let items = media.episodes.filter { $0.season == active }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 13 * scale) {
                    ForEach(items) { item in
                        Button {
                            store.play(media, episode: item)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack(alignment: .bottomLeading) {
                                    Theme.placeholder
                                    Artwork(url: item.image ?? media.background)
                                        .blur(radius: store.preferences.blurUnwatched && !watched.contains(item.id) ? 14 : 0)
                                    LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .center, endPoint: .bottom)
                                    Text(item.label).font(Theme.body(11, weight: .semibold)).padding(8)
                                    if watched.contains(item.id) {
                                        Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.gold)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
                                    }
                                }
                                .frame(width: 162 * scale, height: 91 * scale).clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(item.title).font(Theme.body(12 * scale, weight: .medium)).lineLimit(2)
                                if !item.available, let date = item.releaseDate {
                                    Text(date.formatted(date: .abbreviated, time: .omitted)).font(Theme.body(11)).foregroundColor(Theme.gold)
                                }
                            }.frame(width: 162 * scale, alignment: .leading).opacity(item.available ? 1 : 0.5)
                        }
                        .buttonStyle(.plain)
                        .disabled(!item.available)
                        .contextMenu {
                            Button("Choose Source") { store.play(media, episode: item, choose: true) }
                            Button(watched.contains(item.id) ? "Mark Unwatched" : "Mark Watched") {
                                store.markWatched(media, episodes: [item], watched: !watched.contains(item.id))
                            }
                            Button("Mark Previous Episodes Watched") {
                                if let position = media.episodeOrder.firstIndex(where: { $0.id == item.id }), position > 0 {
                                    store.markWatched(media, episodes: Array(media.episodeOrder.prefix(position)), watched: true)
                                }
                            }
                        }
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    private var similarSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Caps("More Like This")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(similar.prefix(25), id: \.key) { item in
                        Button { store.show(item) } label: { Poster(media: item, width: 88 * scale) }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    private func icon(_ name: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 15, weight: .medium))
                .frame(width: 34 * scale, height: 34 * scale)
                .background(Theme.glass, in: Circle()).overlay(Circle().strokeBorder(Theme.rim))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}
