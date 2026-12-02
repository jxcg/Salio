import XCTest

@testable import Salio

@MainActor
final class SearchModelTests: XCTestCase {
    func testReloadRetainsResultsUntilLatestNearbyResponse() async {
        struct ControlledSearch: PlaceSearching {
            typealias Reply = CheckedContinuation<[LivePlace], any Error>
            let requests: AsyncStream<Reply>.Continuation

            func search(_ request: PlaceRequest) async throws -> [LivePlace] {
                try await withCheckedThrowingContinuation { requests.yield($0) }
            }
        }
        let (requests, sender) = AsyncStream<ControlledSearch.Reply>.makeStream()
        var replies = requests.makeAsyncIterator()
        let model = SearchModel(searcher: ControlledSearch(requests: sender))
        let cafe = StubPlaceSearcher.fixedPlaces[0]
        let cinema = StubPlaceSearcher.fixedPlaces[1]
        let history = Preferences()
        history.record(.opened, for: "Film", during: .morning)
        func load(_ kinds: [String]) -> Task<Void, Never> {
            Task { await model.loadNearby(near: cafe.coordinate, kinds: kinds, during: .morning) { history } }
        }

        let initial = load([])
        await replies.next()?.resume(returning: [cafe, cinema])
        await initial.value

        let film = load(["Film"])
        let lateReply = await replies.next()
        XCTAssertEqual(model.status, .results)
        XCTAssertEqual(model.refresh, .updating)
        XCTAssertEqual(model.results, [cinema, cafe])
        XCTAssertNotNil(model.rankingReasons[cinema.id])

        let restaurants = load(["Restaurants"])
        await replies.next()?.resume(throwing: URLError(.notConnectedToInternet))
        await restaurants.value
        lateReply?.resume(returning: [StubPlaceSearcher.fixedPlaces[1]])
        await film.value
        XCTAssertEqual(model.refresh, .failed)
        XCTAssertEqual(model.status, .results)
        XCTAssertEqual(model.results, [cinema, cafe])
        XCTAssertNotNil(model.rankingReasons[cinema.id])

        let retry = load(["Restaurants"])
        await replies.next()?.resume(returning: [])
        await retry.value
        XCTAssertEqual(model.refresh, .idle)
        XCTAssertEqual(model.status, .empty)
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertTrue(model.rankingReasons.isEmpty)
    }

    func testSubmitNonEmptyQueryRunsOneSearchAndShowsFixedResults() async throws {
        let model = SearchModel(searcher: StubPlaceSearcher(results: StubPlaceSearcher.fixedPlaces))
        model.query = "coffee"

        await model.submit()

        XCTAssertEqual(model.searchCount, 1)
        XCTAssertEqual(model.status, .results)
        XCTAssertEqual(model.results, StubPlaceSearcher.fixedPlaces)
    }

    func testEmptyQueryDoesNotRunSearch() async {
        let model = SearchModel(searcher: StubPlaceSearcher(results: StubPlaceSearcher.fixedPlaces))
        model.query = "   "

        await model.submit()

        XCTAssertEqual(model.searchCount, 0)
        XCTAssertEqual(model.status, .idle)
        XCTAssertTrue(model.results.isEmpty)
    }

    func testNearbyShowsOnlyChosenKindsNearestFirstAndTextSearchIsUnfiltered() async {
        let cafe = StubPlaceSearcher.fixedPlaces[0]
        let cinema = StubPlaceSearcher.fixedPlaces[1]
        let unknown = LivePlace(id: "unknown", name: "Unknown", address: "", category: nil,
                                latitude: 51.518, longitude: -0.11)
        let far = LivePlace(id: "far", name: "Far Kitchen", address: "", category: .restaurant,
                            latitude: 51.530, longitude: -0.13)
        let near = LivePlace(id: "near", name: "Near Market", address: "", category: .foodMarket,
                             latitude: 51.513, longitude: -0.13)
        let original = [far, cinema, unknown, near, cafe]
        let model = SearchModel(searcher: StubPlaceSearcher(results: original))

        await model.loadNearby(near: cafe.coordinate, kinds: ["Restaurants"])
        XCTAssertEqual(model.results.map(\.id), ["near", "far"])
        XCTAssertTrue(model.isNearbyResults)

        await model.loadNearby(near: cafe.coordinate, kinds: ["Film", "Cafés and bakeries"])
        XCTAssertEqual(model.results.map(\.id), ["stub-cafe", "stub-cinema"])

        await model.loadNearby(near: cafe.coordinate, kinds: [])
        XCTAssertEqual(model.results.first?.id, "stub-cafe")
        XCTAssertEqual(model.results.count, original.count)

        await model.loadNearby(near: cafe.coordinate, kinds: ["Bars and nightlife"])
        XCTAssertEqual(model.status, .empty)
        XCTAssertTrue(model.isNearbyResults)

        model.query = "coffee"
        await model.submit()
        XCTAssertEqual(model.results, original)
        XCTAssertFalse(model.isNearbyResults)
        XCTAssertEqual(model.searchCount, 5)
    }

    func testNearbyLearnsByTimeWithoutChangingTheFilter() async {
        let places = Array(StubPlaceSearcher.fixedPlaces.prefix(2))
        let model = SearchModel(searcher: StubPlaceSearcher(results: places))
        let history = Preferences()
        let center = places[0].coordinate
        history.record(.opened, for: "Film", during: .evening)
        await model.loadNearby(near: center, kinds: [], during: .evening) { history }
        XCTAssertEqual(model.results, places.reversed())
        XCTAssertNotNil(model.rankingReasons[places[1].id])
        await model.loadNearby(near: center, kinds: ["Cafés and bakeries"], during: .evening) { history }
        XCTAssertEqual(model.results, [places[0]])

        for _ in 0..<2 { history.record(.passed, for: "Cafés and bakeries", during: .morning) }
        await model.loadNearby(near: center, kinds: [], during: .morning) { history }
        XCTAssertEqual(model.results, places)
        XCTAssertTrue(model.rankingReasons.isEmpty)
        history.record(.passed, for: "Cafés and bakeries", during: .morning)
        await model.loadNearby(near: center, kinds: [], during: .morning) { history }
        XCTAssertEqual(model.results, places.reversed())
    }

    func testSavedInterestsFromBeforeKindsStillWork() {
        XCTAssertEqual(Preferences.kinds(from: ["Food", "Art"]), ["Restaurants", "Cafés and bakeries", "Culture"])
        XCTAssertEqual(Preferences.kinds(from: ["Film", "Outdoors", "Gone"]), ["Film", "Outdoors"])
        XCTAssertTrue(Preferences.categories(for: []).isEmpty)
        XCTAssertEqual(Set(Preferences.categories(for: ["Film"])), [.movieTheater])
    }

    func testSummaryShowsCategoryAndStreetInsteadOfFullAddress() {
        let place = LivePlace(id: "bar", name: "Bar Italia", address: "22 Frith Street, London, W1D 4RF, England",
                              category: .cafe, latitude: 51.5136, longitude: -0.1318)
        XCTAssertEqual(place.summary, "Café · 22 Frith Street")
        let bare = LivePlace(id: "bare", name: "Bare", address: "", category: nil, latitude: 0, longitude: 0)
        XCTAssertEqual(bare.summary, "")
    }

    func testEmptyResultShowsEmptyStatusAfterOneSearch() async {
        let model = SearchModel(searcher: StubPlaceSearcher(results: []))
        model.query = "coffee"

        await model.submit()

        XCTAssertEqual(model.searchCount, 1)
        XCTAssertEqual(model.status, .empty)
    }

    func testSearchErrorShowsFailedStatusAfterOneSearch() async {
        let model = SearchModel(searcher: StubPlaceSearcher(results: [], error: URLError(.badURL)))
        model.query = "coffee"

        await model.submit()

        XCTAssertEqual(model.searchCount, 1)
        XCTAssertEqual(model.status, .failed)
    }

    func testOpeningVariesEveryFiveSecondsAndMorphsWithoutJumping() {
        XCTAssertEqual(SalioOpening.variation(after: 0).epoch, 0)
        XCTAssertEqual(SalioOpening.variation(after: 4.99).epoch, 0)
        XCTAssertEqual(SalioOpening.variation(after: 4.99).morph, 1)
        // A new variation starts fully at the old one and morphs in over 0.8s.
        XCTAssertEqual(SalioOpening.variation(after: 5).epoch, 1)
        XCTAssertEqual(SalioOpening.variation(after: 5).morph, 0, accuracy: 1e-9)
        XCTAssertEqual(SalioOpening.variation(after: 5.4).morph, 0.5, accuracy: 1e-9)
        XCTAssertEqual(SalioOpening.variation(after: 6).morph, 1)
        XCTAssertEqual(SalioOpening.variation(after: 12.6).epoch, 2)

        for seed in [UInt64(0), 1, 42, .max] {
            for count in [3, 5] {
                for epoch in 1...12 {
                    XCTAssertNotEqual(SalioOpening.pick(epoch, of: count, seed: seed),
                                      SalioOpening.pick(epoch - 1, of: count, seed: seed))
                    XCTAssertTrue((0..<count).contains(SalioOpening.pick(epoch, of: count, seed: seed)))
                }
            }
        }
    }
}
