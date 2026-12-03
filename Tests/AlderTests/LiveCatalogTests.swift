import XCTest
@testable import Alder

final class LiveCatalogTests: XCTestCase {
    private func catalog(paged: Bool) throws -> Catalog {
        let addon = try XCTUnwrap(Addon(["transportUrl": "https://example.org/manifest.json",
                                         "manifest": ["id": "sports"]]))
        return try XCTUnwrap(Catalog(["type": "sport", "id": "now",
                                     "extra": paged ? [["name": "skip"]] : []], addon: addon))
    }

    private func page(_ catalog: Catalog, ids: Range<Int>, rawCount: Int) -> CatalogRow {
        let media = ids.compactMap { Media(["id": String($0), "name": "Channel " + String($0)], defaultType: catalog.type) }
        return CatalogRow(catalog: catalog, media: media, entryCount: rawCount)
    }

    func testSportCatalogPreservesProviderTypeAndContinuesAfterChannel200() throws {
        let catalog = try catalog(paged: true)
        XCTAssertTrue(catalog.isLive)
        XCTAssertEqual(catalog.addon.endpoint("catalog", catalog.type, catalog.catalogID)?.path, "/catalog/sport/now.json")
        var listing = LiveCatalogListing(page(catalog, ids: 1..<201, rawCount: 200))
        XCTAssertEqual(listing.media[30].id, "31")
        XCTAssertTrue(listing.media[30].isLive)
        XCTAssertEqual(listing.nextOffset, 200)
        // The provider repeats one channel and includes a malformed entry. Both consume a server offset.
        listing.append(page(catalog, ids: 200..<401, rawCount: 202))
        XCTAssertEqual(listing.media[200].id, "201")
        XCTAssertEqual(listing.media.count, 400)
        XCTAssertEqual(listing.nextOffset, 402)
        listing.append(page(catalog, ids: 200..<401, rawCount: 201))
        XCTAssertNil(listing.nextOffset)
    }

    func testUnpagedCatalogExposesEntireFirstPage() throws {
        let catalog = try catalog(paged: false)
        let listing = LiveCatalogListing(page(catalog, ids: 1..<91, rawCount: 90))
        XCTAssertEqual(listing.media.count, 90)
        XCTAssertNil(listing.nextOffset)
    }

    func testEpisodeReleaseFormatsAndAvailability() throws {
        let inputs = ["2020-05-02", "2020-05-02T00:00:00Z", "2020-05-02T00:00:00.000Z", "2020-05-02T02:00:00+02:00"]
        for input in inputs {
            let episode = try XCTUnwrap(Episode(["id": "e1", "released": input]))
            XCTAssertEqual(try XCTUnwrap(episode.releaseDate).timeIntervalSince1970, 1_588_377_600)
            XCTAssertTrue(episode.available)
        }
        XCTAssertEqual(Episode(["id": "future", "released": "2100-01-01"])?.available, false)
        XCTAssertEqual(Episode(["id": "unknown"])?.available, true)
    }
}
