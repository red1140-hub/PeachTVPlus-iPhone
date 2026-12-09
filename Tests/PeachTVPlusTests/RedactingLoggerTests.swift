import XCTest
@testable import PeachTVPlus

final class RedactingLoggerTests: XCTestCase {

    func testRedactsQueryCredentials() {
        let input = "http://s.com/player_api.php?username=bob&password=pw123&action=get_live_streams"
        let out = RedactingLogger.redact(input)
        XCTAssertFalse(out.contains("bob"))
        XCTAssertFalse(out.contains("pw123"))
        XCTAssertTrue(out.contains("username=***"))
        XCTAssertTrue(out.contains("password=***"))
        XCTAssertTrue(out.contains("action=get_live_streams"))
    }

    func testRedactsLivePathCredentials() {
        let out = RedactingLogger.redact("http://s.com/live/bob/pw123/1.ts")
        XCTAssertEqual(out, "http://s.com/live/***/***/1.ts")
    }

    func testRedactsTimeshiftPathCredentials() {
        // Cas qui régressait côté Android (regex timeshift manquante) — couvert ici d'emblée.
        let out = RedactingLogger.redact("http://s.com/timeshift/bob/pw123/60/1970-01-01:00-00/5.ts")
        XCTAssertFalse(out.contains("bob"))
        XCTAssertFalse(out.contains("pw123"))
        XCTAssertTrue(out.contains("/timeshift/***/***/"))
    }

    func testRedactsPlexToken() {
        let input = "https://h.plex.direct:32400/library/sections/1/all?sort=year%3Adesc&X-Plex-Token=SECRET&actor=12"
        let out = RedactingLogger.redact(input)
        XCTAssertFalse(out.contains("SECRET"))
        XCTAssertTrue(out.contains("X-Plex-Token=***"))
        XCTAssertTrue(out.contains("actor=12"))
        XCTAssertFalse(RedactingLogger.redact("http://h/x?x-plex-token=SECRET").contains("SECRET"))
    }

    func testRedactsPlexTokenHeaderForm() {
        let out = RedactingLogger.redact("headers: X-Plex-Token: SECRET123 Accept: json")
        XCTAssertFalse(out.contains("SECRET123"))
        XCTAssertTrue(out.contains("X-Plex-Token: ***"))
        XCTAssertFalse(RedactingLogger.redact("x-plex-token : SECRET123").contains("SECRET123"))
    }

    func testLeavesCleanStringUntouched() {
        let clean = "http://s.com/player_api.php?action=get_vod_categories"
        XCTAssertEqual(RedactingLogger.redact(clean), clean)
    }

    // MARK: Filet M3U (URL arbitraire non couverte par `redact`)

    func testRedactDoesNotCoverArbitraryM3uUrlButRedactUrlsDoes() {
        let line = "échec https://ex.com/get.php?token=SECRET123 puis http://cdn.com/playlist/AbCdEf.m3u"
        let out = RedactingLogger.redactURLs(line)
        XCTAssertFalse(out.contains("SECRET123"))
        XCTAssertFalse(out.contains("AbCdEf"))
        XCTAssertFalse(out.contains("ex.com"))
        XCTAssertTrue(out.contains("échec ***"))
    }

    func testRedactUrlsStillAppliesXtreamRedactionAndLeavesPlainTextAlone() {
        XCTAssertEqual(RedactingLogger.redactURLs("M3U : http(404)"), "M3U : http(404)")
        XCTAssertFalse(RedactingLogger.redactURLs("x password=abc").contains("abc"))
    }
}
