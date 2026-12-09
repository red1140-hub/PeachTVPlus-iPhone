import XCTest
@testable import PeachTVPlus

final class M3uLinkTests: XCTestCase {

    func testNormalizeAcceptsHttpAndHttps() {
        XCTAssertEqual(M3uLink.normalize("https://ex.com/list.m3u"), "https://ex.com/list.m3u")
        XCTAssertEqual(M3uLink.normalize("  http://ex.com:8080/get.php?token=A1  "),
                       "http://ex.com:8080/get.php?token=A1")
        XCTAssertEqual(M3uLink.normalize("HTTPS://EX.com/x.m3u"), "https://EX.com/x.m3u")   // schéma en minuscules
    }

    func testNormalizePrefixesHttpWhenNoScheme() {
        XCTAssertEqual(M3uLink.normalize("serveur.com:8080/liste.m3u"), "http://serveur.com:8080/liste.m3u")
        XCTAssertEqual(M3uLink.normalize("serveur.com/liste.m3u"), "http://serveur.com/liste.m3u")
        XCTAssertEqual(M3uLink.normalize("localhost:8080"), "http://localhost:8080")
    }

    func testNormalizeRefusesHostileInputs() {
        let hostile = [
            "", "   ", "javascript:alert(1)", "file:///etc/passwd", "content://x/y", "data:text/plain,hi",
            "ftp://ex.com/list.m3u", "rtmp://ex.com/live", "mailto:a@b.c", "http://", "https:///x",
            "http://ex.com/a\u{0007}b", "http://ex.com/a\nb", "http://ex.com/\u{0000}",
        ]
        for input in hostile {
            XCTAssertNil(M3uLink.normalize(input), "devrait être refusé : \(input.debugDescription)")
        }
    }

    func testHttpsVariant() {
        XCTAssertEqual(M3uLink.httpsVariant("http://ex.com:8080/a.m3u?t=1"), "https://ex.com:8080/a.m3u?t=1")
        XCTAssertNil(M3uLink.httpsVariant("https://ex.com/a.m3u"))
    }

    func testIsSecureAndHost() {
        XCTAssertTrue(M3uLink.isSecure("https://ex.com/a"))
        XCTAssertFalse(M3uLink.isSecure("http://ex.com/a"))
        XCTAssertEqual(M3uLink.host("http://user:pw@ex.com:81/a"), "ex.com")
    }

    func testOriginNeverLeaksPathQueryOrUserinfo() {
        XCTAssertEqual(M3uLink.origin("http://user:pw@ex.com:8080/a/b.m3u?token=SECRET"), "http://ex.com:8080")
        XCTAssertEqual(M3uLink.origin("https://ex.com:443/x"), "https://ex.com")
        XCTAssertEqual(M3uLink.origin("http://ex.com:80/x"), "http://ex.com")
        XCTAssertEqual(M3uLink.origin("https://ex.com/x?t=SECRET"), "https://ex.com")
    }
}
