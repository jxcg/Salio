import CoreLocation
import MapKit
import SwiftData
import SwiftUI

@main
struct SalioApp: App {
    private let profileContainer = Result {
        try ModelContainer(for: Preferences.self, configurations: Self.profileStore)
    }

    /// App state survives backgrounding, so the opening plays on cold launches only.
    @State private var showsOpening = true
    @State private var feedReady = false
    @State private var feedFound = false
    /// Bumped to play the opening again, such as when onboarding hands over to the feed.
    @State private var openingRun = 0
    @AppStorage(OnboardingView.finishedKey) private var finishedOnboarding = false
    /// False after someone skips the location step, so the feed waits for them to ask instead.
    @State private var requestsLocation = true

    var body: some Scene {
        WindowGroup {
            FeedView(
                profileContainer: profileContainer,
                setUp: finishedOnboarding,
                requestsLocation: requestsLocation
            ) { found in
                feedFound = found
                feedReady = true
            }
            .overlay {
                if !finishedOnboarding {
                    OnboardingView(container: try? profileContainer.get()) { allowsLocation in
                        requestsLocation = allowsLocation
                        if allowsLocation {
                            // Burst open onto the feed once it has loaded with the new choices.
                            feedReady = false
                            feedFound = false
                            openingRun += 1
                            showsOpening = true
                            finishedOnboarding = true
                        } else {
                            withAnimation(.easeOut(duration: 0.25)) { finishedOnboarding = true }
                        }
                    }
                    .transition(.opacity)
                }
            }
            .overlay {
                if showsOpening {
                    SalioOpening(ready: feedReady, found: feedFound) { showsOpening = false }
                        .id(openingRun)
                    #if DEBUG
                    // The opening hides itself from accessibility, so UI tests see it through this marker.
                    if ProcessInfo.processInfo.arguments.contains("-SALIOShowOpening") {
                        Color.clear.frame(width: 1, height: 1)
                            .accessibilityElement()
                            .accessibilityIdentifier("salio-opening")
                            .allowsHitTesting(false)
                    }
                    #endif
                }
            }
        }
    }

    private static var profileStore: ModelConfiguration {
        if let name = SalioTestStore.name {
            return ModelConfiguration(name, cloudKitDatabase: .none)
        }
        return ModelConfiguration(cloudKitDatabase: .none)
    }
}

struct FeedEntry: Identifiable {
    let id: String
    let name: String
    let category: String
    let walkMinutes: Int
    let closesAt: Date
    let leaveBy: Date
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    static let samples: [FeedEntry] = {
        let demoStart = Date(timeIntervalSince1970: 1_893_520_800) // 2030-01-01 18:00 UTC
        return [
            FeedEntry(
                id: "cinema", name: "The Picture House", category: "Cinema", walkMinutes: 8,
                closesAt: demoStart.addingTimeInterval(79 * 60), leaveBy: demoStart.addingTimeInterval(11 * 60),
                latitude: 51.5136, longitude: -0.1365
            ),
            FeedEntry(
                id: "gallery", name: "North Street Gallery", category: "Art", walkMinutes: 14,
                closesAt: demoStart.addingTimeInterval(154 * 60), leaveBy: demoStart.addingTimeInterval(80 * 60),
                latitude: 51.5150, longitude: -0.1318
            ),
        ]
    }()
}

struct LivePlace: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let category: MKPointOfInterestCategory?
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// Category and street, such as "Café · 22 Frith Street", instead of the full postal address.
    var summary: String {
        let street = address.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) }
        return [category?.displayName, street].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Straight-line distance, worked out on the device.
    func distance(from center: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude))
    }
}

extension MKPointOfInterestCategory {
    var displayName: String? {
        switch self {
        case .cafe: "Café"
        case .bakery: "Bakery"
        case .restaurant: "Restaurant"
        case .brewery: "Brewery"
        case .nightlife: "Nightlife"
        case .foodMarket: "Food market"
        case .museum: "Museum"
        case .movieTheater: "Cinema"
        case .theater: "Theatre"
        case .musicVenue: "Music venue"
        case .landmark: "Landmark"
        case .park: "Park"
        case .beach: "Beach"
        case .zoo: "Zoo"
        case .aquarium: "Aquarium"
        case .amusementPark: "Theme park"
        default: nil
        }
    }
}

enum PlaceRequest: Sendable {
    /// Places within walking distance of the centre, of these categories only, or of every kind when empty.
    case nearby(CLLocationCoordinate2D, categories: [MKPointOfInterestCategory])
    case text(String, near: CLLocationCoordinate2D?)
}

protocol PlaceSearching: Sendable {
    func search(_ request: PlaceRequest) async throws -> [LivePlace]
}

struct MapKitPlaceSearcher: PlaceSearching {
    private static let nearbyRadiusMeters: CLLocationDistance = 1_000

    func search(_ request: PlaceRequest) async throws -> [LivePlace] {
        let search: MKLocalSearch
        switch request {
        case .nearby(let center, let categories):
            let request = MKLocalPointsOfInterestRequest(center: center, radius: Self.nearbyRadiusMeters)
            let wanted = categories.isEmpty ? Preferences.categories(for: Preferences.kindNames) : categories
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: wanted)
            search = MKLocalSearch(request: request)
        case .text(let query, let center):
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            if let center {
                let span = Self.nearbyRadiusMeters * 2
                request.region = MKCoordinateRegion(center: center, latitudinalMeters: span, longitudinalMeters: span)
            }
            search = MKLocalSearch(request: request)
        }
        let response = try await search.start()
        var seen = Set<LivePlace.ID>()
        return response.mapItems.compactMap { item in
            guard let name = item.name else { return nil }
            let coordinate: CLLocationCoordinate2D
            let address: String
            if #available(iOS 26, *) {
                coordinate = item.location.coordinate
                address = item.address?.fullAddress ?? ""
            } else {
                coordinate = item.placemark.coordinate
                address = item.placemark.title ?? ""
            }
            let id = item.identifier?.rawValue ?? "\(name)@\(coordinate.latitude),\(coordinate.longitude)"
            guard seen.insert(id).inserted else { return nil }
            return LivePlace(
                id: id,
                name: name,
                address: address,
                category: item.pointOfInterestCategory,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            )
        }
    }
}

struct StubPlaceSearcher: PlaceSearching {
    static let fixedPlaces = [
        LivePlace(id: "stub-cafe", name: "Stub Café", address: "1 Stub Street", category: .cafe,
                  latitude: 51.5128, longitude: -0.1300),
        LivePlace(id: "stub-cinema", name: "Stub Cinema", address: "2 Stub Street", category: .movieTheater,
                  latitude: 51.5160, longitude: -0.1238),
        LivePlace(id: "stub-restaurant", name: "Stub Kitchen", address: "3 Stub Street", category: .restaurant,
                  latitude: 51.5175, longitude: -0.1200),
    ]

    var results: [LivePlace]
    var error: (any Error)?
    /// How long a search takes, so tests can hold the launch screen on a slow first load.
    var delay: TimeInterval = 0

    func search(_ request: PlaceRequest) async throws -> [LivePlace] {
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if let error { throw error }
        guard case .nearby(_, let categories) = request, !categories.isEmpty else { return results }
        return results.filter { $0.category.map(categories.contains) ?? false }
    }
}

@MainActor
@Observable
final class SearchModel {
    enum Status {
        case idle
        case searching
        case results
        case empty
        case failed
    }

    var query = ""
    private(set) var status: Status = .idle
    // A Nearby reload can be in flight while the previous results are still on screen.
    enum Refresh: String {
        case idle = "Results"
        case updating = "Updating · Previous results"
        case failed = "Couldn’t update · Previous results"
    }
    private(set) var refresh: Refresh = .idle
    private(set) var results: [LivePlace] = []
    private(set) var rankingReasons: [LivePlace.ID: String] = [:]
    private(set) var isNearbyResults = false
    private(set) var searchCount = 0
    private(set) var displayedRequest = 0

    private let searcher: any PlaceSearching

    init(searcher: any PlaceSearching) {
        self.searcher = searcher
    }

    func submit(near center: CLLocationCoordinate2D? = nil) async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        await load(.text(text, near: center))
    }

    func loadNearby(near center: CLLocationCoordinate2D, kinds: [String], during period: Preferences.Period = .current,
                    preferences: () -> Preferences? = { nil }) async {
        await load(.nearby(center, categories: Preferences.categories(for: kinds)), during: period, preferences: preferences)
    }

    private func load(_ request: PlaceRequest, during period: Preferences.Period = .current,
                      preferences: () -> Preferences? = { nil }) async {
        searchCount += 1
        let requestNumber = searchCount
        if case .nearby = request, status == .results {
            refresh = .updating
        } else {
            refresh = .idle
            status = .searching
        }
        do {
            let places = try await searcher.search(request)
            guard requestNumber == searchCount else { return }
            refresh = .idle
            displayedRequest = requestNumber
            rankingReasons = [:]
            if case .nearby(let center, _) = request {
                isNearbyResults = true
                let nearest = places.map { ($0, $0.distance(from: center)) }.sorted { $0.1 < $1.1 }.map(\.0)
                results = nearest
                if let preferences = preferences(), preferences.nearbyScores != nil {
                    // Stable sort preserves distance for tied scores. Don't move rows again until the next load.
                    let ranked = nearest.enumerated().map { index, place in
                        let points = Preferences.kind(of: place).map { preferences.points(for: $0, during: period) } ?? 0
                        return (place: place, original: index, points: points)
                    }.sorted { $0.points > $1.points }
                    results = ranked.map(\.place)
                    for (index, row) in ranked.enumerated() where index < row.original {
                        rankingReasons[row.place.id] = row.points > 0 ? "You’ve chosen this kind \(period.phrase)" : "Ahead of kinds you pass over"
                    }
                }
            } else {
                isNearbyResults = false
                results = places
            }
            status = results.isEmpty ? .empty : .results
        } catch {
            guard requestNumber == searchCount else { return }
            if refresh == .updating {
                refresh = .failed
                return
            }
            isNearbyResults = false
            rankingReasons = [:]
            results = []
            status = .failed
        }
    }

    static func liveSearcher() -> any PlaceSearching {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-SALIOStubSearchEmpty") {
            return StubPlaceSearcher(results: [], error: nil)
        }
        if arguments.contains("-SALIOStubSearchError") {
            return StubPlaceSearcher(results: [], error: URLError(.badURL))
        }
        if arguments.contains("-SALIOStubSearch") {
            // `-SALIOStubSearchDelay <seconds>` slows the stub down.
            let delay = arguments.firstIndex(of: "-SALIOStubSearchDelay")
                .flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 0
            return StubPlaceSearcher(results: StubPlaceSearcher.fixedPlaces, error: nil, delay: delay)
        }
        return MapKitPlaceSearcher()
    }
}

private enum Selection: Hashable {
    case sample(FeedEntry.ID)
    case live(LivePlace.ID)
}

private struct FeedView: View {
    let profileContainer: Result<ModelContainer, any Error>
    /// False while onboarding covers the feed, so nothing loads or asks for location underneath it.
    var setUp = true
    /// Whether Nearby may ask iOS for location as soon as the feed is set up.
    var requestsLocation = true
    /// Called once the first Nearby load has finished, with whether it found places. It is also called
    /// when the load failed, found nothing, or had no location.
    var onFirstLoad: (_ found: Bool) -> Void = { _ in }
    private let entries = FeedEntry.samples
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    @AppStorage(SalioAppearance.storageKey) private var appearance: SalioAppearance = .mistGlass
    @State private var selection: Selection?
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var search = SearchModel(searcher: SearchModel.liveSearcher())
    @State private var showsProfile = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var seenKinds: [String: Preferences.Period] = [:]
    @State private var openedKinds: Set<String> = []
    /// The kinds of place saved in Profile; empty means every kind.
    @State private var savedKinds: [String] = []
    /// Kinds chosen on the feed for this session only, or nil to follow `savedKinds`.
    @State private var sessionKinds: [String]?
    @State private var center: CLLocationCoordinate2D?
    @State private var locating = false
    @State private var didLocate = false
    @State private var showMap = false
    @State private var camera: MapCameraPosition = .automatic
    @State private var railCamera: MapCameraPosition = .automatic
    @State private var featuredCardRipple = 0
    @State private var mapCardRipple = 0
    @State private var compactFeedWidth: CGFloat?
    @State private var hasRoomForPair = false
    /// Width from the window's leading edge to the Duo fold, so the inner display splits like an open book.
    @State private var foldOffset: CGFloat?

    private var palette: SalioPalette {
        appearance.palette(for: colorScheme)
    }

    private var activeKinds: [String] {
        sessionKinds ?? savedKinds
    }

    private var pairsResults: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact && foldOffset == nil
            && hasRoomForPair && !dynamicTypeSize.isAccessibilitySize
    }

    private var selectedSample: FeedEntry? {
        if let selection, case .sample(let id) = selection, let entry = entries.first(where: { $0.id == id }) {
            return entry
        }
        return selection == nil ? entries.first : nil
    }

    private var selectedLive: LivePlace? {
        guard case .live(let id) = selection else { return nil }
        return search.results.first { $0.id == id }
    }

    var body: some View {
        Group {
            if let foldOffset {
                // Open Duo: two pages meet at the fold, and the right page keeps the cover's feed.
                HStack(spacing: 0) {
                    NavigationStack {
                        placeContext.navigationBarTitleDisplayMode(.inline)
                    }
                    .frame(width: foldOffset)
                    // Nothing on the left page may draw past the fold while folding.
                    // The mask runs full height so the page can still reach under the status bar.
                    .mask { Rectangle().ignoresSafeArea(edges: .vertical) }
                    NavigationStack { feedPage }
                }
                .overlay(alignment: .topLeading) {
                    BookSpine(palette: palette)
                        .frame(width: 12)
                        .offset(x: foldOffset - 6)
                        .ignoresSafeArea()
                }
            } else {
                NavigationSplitView(preferredCompactColumn: $compactColumn) {
                    placeContext
                        .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 340)
                } detail: {
                    feedPage
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .background { foldReader }
        .tint(palette.signal)
        .sheet(isPresented: $showsProfile) {
            switch profileContainer {
            case .success(let container):
                ProfileView(
                    onSave: { kinds in
                        savedKinds = kinds
                        sessionKinds = nil
                        Task { await reloadNearby() }
                    },
                    onReset: {
                        savedKinds = []
                        sessionKinds = nil
                        seenKinds.removeAll()
                        openedKinds.removeAll()
                        if search.isNearbyResults { Task { await reloadNearby() } }
                    },
                    onSetUpAgain: { showsProfile = false }
                )
                .modelContainer(container)
            case .failure: ContentUnavailableView("Profile unavailable", systemImage: "person.crop.circle")
            }
        }
        .task(id: setUp) {
            // While onboarding covers the feed, let the opening fade onto it straight away.
            guard setUp else { return onFirstLoad(false) }
            savedKinds = Preferences.kinds(from: (try? profileContainer.get().mainContext
                .fetch(FetchDescriptor<Preferences>()).first?.interests) ?? [])
            sessionKinds = nil
            syncRailCamera()
            if requestsLocation { await locate(initial: !didLocate) }
            onFirstLoad(search.status == .results)
        }
        .onChange(of: search.results) {
            camera = .automatic
            syncRailCamera()
        }
        .onChange(of: selection) {
            syncRailCamera()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            finishNearbyVisit()
        }
    }

    private var showsResultsMap: Bool { showMap && search.status == .results }

    private var feedPage: some View {
        Group {
            if showsResultsMap {
                placesMap
                    .safeAreaInset(edge: .bottom) {
                        if let place = selectedLive {
                            FrostedGlassCard(
                                palette: palette,
                                seedKey: place.id,
                                salt: 17,
                                rippleTrigger: mapCardRipple,
                                tapToRipple: true
                            ) {
                                livePlaceContent(place, featured: true)
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                        }
                    }
            } else {
                placeList
            }
        }
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !showMap, center != nil {
                    Button("Refresh nearby", systemImage: "arrow.clockwise") {
                        Task { await locate(initial: false) }
                    }
                    .disabled(locating || search.status == .searching || search.refresh == .updating)
                    .accessibilityIdentifier("refresh-nearby")
                }
                if search.status == .results {
                    Button(showMap ? "Show list" : "Show map", systemImage: showMap ? "list.bullet" : "map") {
                        showMap.toggle()
                    }
                    .accessibilityIdentifier(showMap ? "show-list" : "show-map")
                }
                Button("Profile", systemImage: "person.crop.circle") { showsProfile = true }
            }
        }
    }

    @ViewBuilder
    private var foldReader: some View {
        #if compiler(>=6.4.2)
        if #available(iOS 27.1, *) {
            GeometryReader { proxy in
                // A flat inner display still reports the fold as an inactive division region.
                let fold = proxy.reservedRegions(kind: .division, options: [.includeInactive]).first?.frame.midX
                // Ignore a fold outside the middle of this window, such as when Salio shares the screen.
                let offset = fold.flatMap { (proxy.size.width * 0.3...proxy.size.width * 0.7).contains($0) ? $0 : nil }
                Color.clear.onChange(of: offset, initial: true) { _, offset in foldOffset = offset }
            }
        }
        #endif
    }

    private var placeList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.muted)
                        .accessibilityHidden(true)
                    TextField(
                        "Search places",
                        text: $search.query,
                        prompt: Text("Search places").foregroundStyle(palette.muted)
                    )
                    .foregroundStyle(palette.ink)
                    .submitLabel(.search)
                    .onSubmit {
                        Task {
                            if !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                finishNearbyVisit()
                            }
                            await search.submit(near: center)
                        }
                    }
                    .disabled(search.status == .searching)
                    .accessibilityIdentifier("search-field")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(palette.card, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))

                if showSearchCountInstrument {
                    Text("Searches: \(search.searchCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.muted)
                        .accessibilityIdentifier("search-count")
                }

                if center != nil {
                    kindFilter
                }

                searchSections

                VStack(alignment: .leading, spacing: 8) {
                    Text("Sample places")
                        .font(.caption.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(palette.muted)
                        .padding(.horizontal, 4)

                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 {
                                Divider().overlay(palette.border)
                                    .padding(.leading, 16)
                            }
                            sampleRow(entry)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 6)
                        }
                    }
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
            .frame(maxWidth: horizontalSizeClass == .regular && !pairsResults ? (compactFeedWidth ?? 382) : .infinity)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            hasRoomForPair = width >= 600
            if horizontalSizeClass == .compact, width > 0 {
                compactFeedWidth = width
            }
        }
        .background(palette.ground.ignoresSafeArea())
    }

    private var placesMap: some View {
        Map(position: $camera) {
            ForEach(Array(search.results.enumerated()), id: \.element.id) { index, place in
                let selected = selection == .live(place.id)
                Annotation(place.name, coordinate: place.coordinate) {
                    Button {
                        select(place)
                        mapCardRipple += 1
                    } label: {
                        mapPin(number: index + 1, selected: selected, size: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(place.name)
                    .accessibilityIdentifier("pin-\(place.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
    }

    @ViewBuilder
    private var searchSections: some View {
        switch search.status {
        case .idle:
            statusCard {
                if locating {
                    AsciiLoader(
                        palette: palette,
                        label: "Finding your location",
                        words: ["Getting our bearings…", "Consulting the compass…", "Squinting at maps…", "Sniffing the wind…"]
                    )
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Search places or turn on location to see what’s nearby.")
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                        if !requestsLocation, !didLocate {
                            Button("Use my location") { Task { await locate(initial: true) } }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.onCTA)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(palette.ink, in: Capsule())
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("use-location")
                        }
                        // By now Salio has already asked for location, so only Settings can turn it on.
                        if didLocate, center == nil, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Button("Turn on location") { openURL(settings) }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.onCTA)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(palette.ink, in: Capsule())
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("turn-on-location")
                        }
                    }
                }
            }
        case .searching:
            statusCard {
                AsciiLoader(
                    palette: palette,
                    label: "Finding places",
                    words: ["Sniffing around…", "Rummaging…", "Moseying…", "Scouting…", "Meandering…", "Foraging…", "Pondering…", "Gallivanting…"]
                )
            }
        case .results:
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    if search.refresh == .updating {
                        // The old rows stay put; the loader says new ones are on the way.
                        AsciiLoader(
                            palette: palette,
                            label: search.refresh.rawValue,
                            words: ["Sniffing around…", "Reshuffling…", "Rummaging…", "Tidying up…", "Rethinking…"]
                        )
                    } else {
                        Text(search.refresh.rawValue)
                            .font(.caption.weight(.semibold))
                            .textCase(.uppercase)
                            .foregroundStyle(palette.muted)
                    }
                }
                .padding(.horizontal, 4)

                if let featured = search.results.first {
                    liveRow(featured, featured: true)
                }

                let remaining = Array(search.results.dropFirst())
                if pairsResults, !remaining.isEmpty {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        ForEach(remaining) { place in
                            liveRow(place)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .background(palette.card, in: RoundedRectangle(cornerRadius: 16))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16).strokeBorder(palette.border, lineWidth: 1)
                                        .allowsHitTesting(false)
                                }
                        }
                    }
                } else if !remaining.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(remaining.enumerated()), id: \.element.id) { index, place in
                            if index > 0 {
                                Divider().overlay(palette.border)
                                    .padding(.leading, 16)
                            }
                            liveRow(place)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 6)
                        }
                    }
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1)
                    )
                }
            }
            .id(search.displayedRequest)
            .id(scenePhase == .background)
        case .empty:
            statusCard {
                if search.isNearbyResults, !activeKinds.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Nothing like that within walking distance.")
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                        Button("Show everything") { showKinds([]) }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.onCTA)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(palette.ink, in: Capsule())
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("show-everything")
                    }
                } else {
                    Text("No matches. Try a different search.")
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                }
            }
        case .failed:
            statusCard {
                Text("Can’t search right now. Try again.")
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
            }
        }
    }

    private func statusCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
    }

    private var showSearchCountInstrument: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-SALIOShowSearchCount")
        #else
        false
        #endif
    }

    private func sampleRow(_ entry: FeedEntry) -> some View {
        let selected = selectedSample?.id == entry.id
        let leaveBy = entry.leaveBy.formatted(date: .omitted, time: .shortened)
        return Button {
            selection = .sample(entry.id)
        } label: {
            HStack(spacing: 12) {
                IndexMarker(symbol: "clock", selected: selected, palette: palette)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.name)
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                    Text("\(entry.category) · \(entry.walkMinutes) min walk")
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(leaveBy)
                        .font(.body.weight(.semibold).monospacedDigit())
                        .foregroundStyle(palette.leaveBy)
                    Text("Leave by")
                        .font(.caption2.weight(.semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(palette.muted)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Leave by \(leaveBy)")
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func liveRow(_ place: LivePlace, featured: Bool = false) -> some View {
        let selected = selection == .live(place.id)
        return Button {
            select(place)
            if featured { featuredCardRipple += 1 }
        } label: {
            if featured {
                FrostedGlassCard(palette: palette, seedKey: place.id, salt: 7, rippleTrigger: featuredCardRipple) {
                    livePlaceContent(place, featured: true)
                }
            } else {
                livePlaceContent(place, featured: false)
                    .padding(.vertical, 6)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(place.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onScrollVisibilityChange { [request = search.displayedRequest] visible in
            if visible { saw(place, in: request) }
        }
    }

    /// The feed number is the map pin number, so a row and its pin share one label.
    private func indexNumber(of place: LivePlace) -> Int {
        (search.results.firstIndex { $0.id == place.id } ?? 0) + 1
    }

    /// A marker, then the name joined by dots to its distance, like an atlas index entry.
    private func livePlaceContent(_ place: LivePlace, featured: Bool) -> some View {
        let summary = place.summary
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            IndexMarker(number: indexNumber(of: place), selected: selection == .live(place.id), palette: palette)
            VStack(alignment: .leading, spacing: featured ? 5 : 4) {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(place.name)
                        .font(featured ? .title3.weight(.bold) : .headline)
                        .foregroundStyle(palette.ink)
                        .layoutPriority(1)
                    if let center {
                        DotLeader(color: palette.border)
                        distanceText(place.distance(from: center))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(palette.ink)
                            .layoutPriority(1)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                if !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
                if let reason = search.rankingReasons[place.id] {
                    Text(reason).font(.caption).foregroundStyle(palette.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func distanceText(_ meters: CLLocationDistance) -> Text {
        Text(Measurement(value: meters, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road)))
    }

    private var placeContext: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if foldOffset == nil || !showsResultsMap {
                    railMap
                        .frame(height: foldOffset == nil ? 180 : 240)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1)
                        )
                }

                if selectedSample != nil || selectedLive != nil {
                    Group {
                        if let sample = selectedSample {
                            FrostedGlassCard(
                                palette: palette,
                                seedKey: sample.id,
                                salt: 29,
                                tapToRipple: true
                            ) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(sample.name)
                                        .font(.headline)
                                        .foregroundStyle(palette.ink)
                                    Text("\(sample.category) · \(sample.walkMinutes) min walk")
                                        .font(.subheadline)
                                        .foregroundStyle(palette.muted)

                                    VStack(spacing: 8) {
                                        contextMetricRow("Walk", value: "\(sample.walkMinutes) min")
                                        Divider().overlay(palette.border)
                                        contextMetricRow(
                                            "Closes",
                                            value: sample.closesAt.formatted(date: .omitted, time: .shortened)
                                        )
                                        Divider().overlay(palette.border)
                                        contextMetricRow(
                                            "Leave by",
                                            value: sample.leaveBy.formatted(date: .omitted, time: .shortened),
                                            valueColor: palette.leaveBy
                                        )
                                    }
                                    .padding(.top, 2)

                                    Text("Your leave-by time includes the walk and an hour at the venue before it closes.")
                                        .font(.caption)
                                        .foregroundStyle(palette.muted)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else if let live = selectedLive {
                            FrostedGlassCard(
                                palette: palette,
                                seedKey: live.id,
                                salt: 37,
                                tapToRipple: true
                            ) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(live.name)
                                        .font(.headline)
                                        .foregroundStyle(palette.ink)
                                    if !live.address.isEmpty {
                                        Text(live.address)
                                            .font(.subheadline)
                                            .foregroundStyle(palette.muted)
                                    }
                                    Button("Open in Maps") {
                                        recordInterest(in: live)
                                        openInMaps(name: live.name, coordinate: live.coordinate)
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.onCTA)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(palette.ink, in: Capsule())
                                    .buttonStyle(.plain)
                                    .padding(.top, 2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }

                alsoNearby
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(palette.ground.ignoresSafeArea())
        .navigationTitle(selectedSample == nil ? "Place details" : "Timing")
    }

    /// Up to three other places closest to the selected one, so the left page answers "what else is near?".
    @ViewBuilder
    private var alsoNearby: some View {
        let anchor = selectedLive?.coordinate ?? selectedSample?.coordinate
        let others = search.results.filter { $0.id != selectedLive?.id }
        if let anchor, !others.isEmpty {
            let from = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude)
            let nearest = others
                .map { ($0, from.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))) }
                .sorted { $0.1 < $1.1 }
                .prefix(3)
            VStack(alignment: .leading, spacing: 8) {
                Text("Also nearby")
                    .font(.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 4)
                VStack(spacing: 0) {
                    ForEach(Array(nearest), id: \.0.id) { place, meters in
                        Button {
                            select(place)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(place.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(palette.ink)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                DotLeader(color: palette.border)
                                distanceText(meters)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(palette.muted)
                                    .layoutPriority(1)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("nearby-\(place.id)")
                    }
                }
                .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
            }
        }
    }

    @ViewBuilder
    private var railMap: some View {
        // Compact width never shows this column unless the Duo's book layout is up, so don't make MapKit load and draw a map offscreen.
        if horizontalSizeClass == .compact, foldOffset == nil {
            Color.clear
        } else {
            Map(position: $railCamera) {
                if let live = selectedLive {
                    ForEach(Array(search.results.enumerated()), id: \.element.id) { index, place in
                        let isSelected = place.id == live.id
                        Annotation(place.name, coordinate: place.coordinate) {
                            Button {
                                select(place)
                            } label: {
                                mapPin(number: index + 1, selected: isSelected, size: isSelected ? 30 : 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(place.name)
                            .accessibilityIdentifier("rail-pin-\(place.id)")
                        }
                        .annotationTitles(.hidden)
                    }
                } else if let sample = selectedSample {
                    Annotation(sample.name, coordinate: sample.coordinate) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, palette.signal)
                            .accessibilityHidden(true)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
        }
    }

    /// The same numbered marker as the feed row, lifted off the map, with a 44pt hit area.
    private func mapPin(number: Int, selected: Bool, size: CGFloat) -> some View {
        IndexMarker(number: number, selected: selected, palette: palette, size: size)
            .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
            .frame(width: 44, height: 44)
    }

    private func contextMetricRow(_ label: String, value: String, valueColor: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(palette.muted)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor ?? palette.ink)
        }
    }

    private func syncRailCamera() {
        let target: CLLocationCoordinate2D?
        if let live = selectedLive {
            target = live.coordinate
        } else if let sample = selectedSample {
            target = sample.coordinate
        } else {
            target = search.results.first?.coordinate
        }
        guard let target else {
            railCamera = .automatic
            return
        }
        railCamera = .region(
            MKCoordinateRegion(center: target, latitudinalMeters: 750, longitudinalMeters: 750)
        )
    }

    private func saw(_ place: LivePlace, in request: Int) {
        guard scenePhase != .background, request == search.displayedRequest, search.status == .results, search.isNearbyResults,
              let kind = Preferences.kind(of: place), seenKinds[kind] == nil else { return }
        seenKinds[kind] = .current
    }

    private func select(_ place: LivePlace) {
        guard selection != .live(place.id) else { return }
        selection = .live(place.id)
        recordInterest(in: place)
    }

    private func recordInterest(in place: LivePlace) {
        guard let kind = Preferences.kind(of: place) else { return }
        openedKinds.insert(kind)
        updatePreferences { $0.record(.opened, for: kind, during: .current) }
    }

    private func updatePreferences(_ update: (Preferences) -> Void) {
        guard let context = try? profileContainer.get().mainContext else { return }
        do {
            let existing = try context.fetch(FetchDescriptor<Preferences>()).first
            let preferences = existing ?? Preferences()
            if existing == nil { context.insert(preferences) }
            update(preferences)
            try context.save()
        } catch {
            context.rollback() // Learning is optional; a storage failure must not block opening a place.
        }
    }

    private func finishNearbyVisit() {
        let passed = seenKinds.filter { !openedKinds.contains($0.key) }
        if !passed.isEmpty {
            updatePreferences { preferences in
                for (kind, period) in passed {
                    preferences.record(.passed, for: kind, during: period)
                }
            }
        }
        seenKinds.removeAll()
        openedKinds.removeAll()
    }

    private func openInMaps(name: String, coordinate: CLLocationCoordinate2D) {
        let item: MKMapItem
        if #available(iOS 26, *) {
            item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        } else {
            item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }
        item.name = name
        item.openInMaps()
    }

    private func locate(initial: Bool) async {
        guard !locating, !initial || !didLocate else { return }
        let searchCount = search.searchCount
        locating = true
        defer { locating = false }
        // A location that never arrives (an unanswered prompt, no fix) counts as none after
        // `locationTimeout`, so neither the opening nor the feed's loader waits forever.
        center = await withTaskGroup(of: CLLocationCoordinate2D?.self) { group in
            group.addTask { await currentLocation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(Self.locationTimeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard !Task.isCancelled else { return }
        didLocate = true
        guard let center, search.searchCount == searchCount, !initial || searchCount == 0 else { return }
        if !initial { search.query = "" }
        await loadNearby(near: center)
    }

    /// Loads Nearby again with the active kinds, clearing any text search.
    private func reloadNearby() async {
        guard let center else { return }
        search.query = ""
        await loadNearby(near: center)
    }

    private func loadNearby(near center: CLLocationCoordinate2D) async {
        await search.loadNearby(near: center, kinds: activeKinds) {
            // Only the winning response ends the previous visit and ranks its replacement.
            finishNearbyVisit()
            return try? profileContainer.get().mainContext.fetch(FetchDescriptor<Preferences>()).first
        }
    }

    /// Shows these kinds for this session only; the saved choice in Profile stays as it is.
    private func showKinds(_ kinds: [String]) {
        sessionKinds = kinds == savedKinds ? nil : kinds
        Task { await reloadNearby() }
    }

    /// Chips that narrow Nearby for this session, with a way back to the saved choice.
    private var kindFilter: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if sessionKinds != nil {
                    KindChip(title: "Reset", symbol: "arrow.uturn.backward", selected: false, palette: palette) {
                        showKinds(savedKinds)
                    }
                    .accessibilityIdentifier("kind-reset")
                }
                KindChip(title: "Everything", symbol: nil, selected: activeKinds.isEmpty, palette: palette) {
                    showKinds([])
                }
                .accessibilityIdentifier("kind-everything")
                ForEach(Preferences.kinds, id: \.name) { kind in
                    let selected = activeKinds.contains(kind.name)
                    KindChip(title: kind.name, symbol: kind.symbol, selected: selected, palette: palette) {
                        let next = selected ? activeKinds.filter { $0 != kind.name } : activeKinds + [kind.name]
                        showKinds(Preferences.kindNames.filter(next.contains))
                    }
                    .accessibilityIdentifier("kind-\(kind.name)")
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .disabled(search.status == .searching || locating)
    }

    private static let locationTimeout: TimeInterval = 12

    private func currentLocation() async -> CLLocationCoordinate2D? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-SALIOStubLocationNever") {
            try? await Task.sleep(for: .seconds(3600))
            return nil
        }
        if arguments.contains("-SALIOStubLocation") {
            return StubPlaceSearcher.fixedPlaces[0].coordinate
        }
        if arguments.contains(where: { $0.hasPrefix("-SALIOStubSearch") }) { return nil }
        #endif
        do {
            for try await update in CLLocationUpdate.liveUpdates() {
                if let location = update.location { return location.coordinate }
                if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
                    break
                }
            }
        } catch {
            return nil
        }
        return nil
    }
}
