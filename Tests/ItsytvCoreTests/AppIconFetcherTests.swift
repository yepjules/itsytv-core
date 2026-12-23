import XCTest
@testable import ItsytvCore

final class AppIconFetcherTests: XCTestCase {

    /// The Apple TV calls it com.apple.TVWatchList, the App Store com.apple.tv.
    func testApplesTVAppIsLookedUpUnderItsAppStoreID() {
        XCTAssertEqual(AppIconFetcher.appStoreID(for: "com.apple.TVWatchList"), "com.apple.tv")
    }

    func testApplesTVAppKeepsItsSymbolForWhenTheIconCannotBeLoaded() {
        XCTAssertNotNil(AppIconFetcher.builtInSymbols["com.apple.TVWatchList"])
    }

    func testABuiltInAppWithoutAnAppStorePageIsNotLookedUp() {
        XCTAssertNil(AppIconFetcher.appStoreID(for: "com.apple.TVSettings"))
    }

    func testAnyOtherAppIsLookedUpUnderItsOwnID() {
        XCTAssertEqual(AppIconFetcher.appStoreID(for: "com.netflix.Netflix"), "com.netflix.Netflix")
    }

    func testSearchURLEncodesPlusAndAmpersand() throws {
        let disneyURL = try XCTUnwrap(AppIconFetcher.searchURL(term: "Disney+", country: "us"))
        XCTAssertTrue(disneyURL.absoluteString.contains("term=Disney%2B"))
        let disneyItems = URLComponents(url: disneyURL, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(disneyItems?.first(where: { $0.name == "term" })?.value, "Disney+")

        let paramountURL = try XCTUnwrap(AppIconFetcher.searchURL(term: "Paramount+", country: "us"))
        XCTAssertTrue(paramountURL.absoluteString.contains("term=Paramount%2B"))

        let aeURL = try XCTUnwrap(AppIconFetcher.searchURL(term: "A&E", country: "us"))
        XCTAssertTrue(aeURL.absoluteString.contains("term=A%26E"))
        let aeItems = URLComponents(url: aeURL, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(aeItems?.first(where: { $0.name == "term" })?.value, "A&E")
        XCTAssertEqual(aeItems?.first(where: { $0.name == "entity" })?.value, "software")
        XCTAssertEqual(aeItems?.first(where: { $0.name == "country" })?.value, "us")
        XCTAssertEqual(aeItems?.first(where: { $0.name == "limit" })?.value, "1")
    }

    func testLookupURLBuildsExpectedQueryItems() throws {
        let url = try XCTUnwrap(AppIconFetcher.lookupURL(bundleID: "com.disney.disneyplus", entity: "tvSoftware", country: "gb"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "itunes.apple.com")
        XCTAssertEqual(components.path, "/lookup")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "bundleId" })?.value, "com.disney.disneyplus")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "entity" })?.value, "tvSoftware")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "country" })?.value, "gb")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "limit" })?.value, "1")
    }

    func testBuiltInAppsMatchesBuiltInSymbolsKeys() {
        XCTAssertEqual(BuiltInApps.bundleIDs, Set(AppIconFetcher.builtInSymbols.keys))
    }
}
