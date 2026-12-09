import XCTest
@testable import PeachTVPlus

final class M3uParserTests: XCTestCase {

    func testBasicEntryWithAttributes() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="a" tvg-logo="http://l.com/a.png" group-title="Québec",TVA
        http://s.com/live/1.ts
        """
        let e = M3uParser.parse(text: text)
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].name, "TVA")
        XCTAssertEqual(e[0].logo, "http://l.com/a.png")
        XCTAssertEqual(e[0].group, "Québec")
        XCTAssertEqual(e[0].url, "http://s.com/live/1.ts")
    }

    func testCommaInsideGroupTitleIsNotTheSeparator() {
        let text = "#EXTINF:-1 group-title=\"Sports, Hockey\" tvg-name=\"RDS\",Libellé ignoré\nhttps://s.com/1\n"
        let e = M3uParser.parse(text: text)
        XCTAssertEqual(e.first?.group, "Sports, Hockey")
        XCTAssertEqual(e.first?.name, "RDS")        // tvg-name l'emporte sur le libellé
    }

    func testLabelUsedWhenNoTvgName() {
        let e = M3uParser.parse(text: "#EXTINF:-1,  Ma Chaîne  \nhttp://s.com/1\n")
        XCTAssertEqual(e.first?.name, "Ma Chaîne")
    }

    func testSingleQuotesAndCaseInsensitiveDirectives() {
        let e = M3uParser.parse(text: "#extinf:-1 group-title='Docs',D\nhttp://s.com/1\n")
        XCTAssertEqual(e.first?.group, "Docs")
    }

    func testFirstAttributeOccurrenceWins() {
        let e = M3uParser.parse(text: "#EXTINF:-1 group-title=\"A\" group-title=\"B\",X\nhttp://s.com/1\n")
        XCTAssertEqual(e.first?.group, "A")
    }

    func testExtGrpAppliesToNextUrlOnly() {
        let text = """
        #EXTGRP:Films
        #EXTINF:-1,Un
        http://s.com/1
        #EXTINF:-1,Deux
        http://s.com/2
        """
        let e = M3uParser.parse(text: text)
        XCTAssertEqual(e.map(\.group), ["Films", nil])
    }

    func testGroupTitleBeatsExtGrp() {
        let e = M3uParser.parse(text: "#EXTGRP:Repli\n#EXTINF:-1 group-title=\"Titre\",X\nhttp://s.com/1\n")
        XCTAssertEqual(e.first?.group, "Titre")
    }

    func testDuplicatesByUrlKeepFirst() {
        let text = "#EXTINF:-1,A\nhttp://s.com/1\n#EXTINF:-1,B\nhttp://s.com/1\n"
        let e = M3uParser.parse(text: text)
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].name, "A")
    }

    func testNonHttpSchemesAreIgnored() {
        let text = """
        #EXTINF:-1,R
        rtmp://s.com/1
        #EXTINF:-1,F
        file:///etc/passwd
        #EXTINF:-1,J
        javascript:alert(1)
        #EXTINF:-1,OK
        HTTPS://s.com/ok
        """
        let e = M3uParser.parse(text: text)
        XCTAssertEqual(e.map(\.name), ["OK"])
    }

    func testLogoOnlyKeptIfHttp() {
        let e = M3uParser.parse(text: "#EXTINF:-1 tvg-logo=\"file:///x.png\",A\nhttp://s.com/1\n")
        XCTAssertNil(e.first?.logo)
    }

    func testUrlWithSpaceOrControlIsIgnored() {
        XCTAssertTrue(M3uParser.parse(text: "#EXTINF:-1,A\nhttp://s.com/a b\n").isEmpty)
        XCTAssertTrue(M3uParser.parse(text: "#EXTINF:-1,A\nhttp://s.com/a\u{0007}b\n").isEmpty)
    }

    func testPendingResetAfterInvalidUrl() {
        // Le nom « A » ne doit pas « fuiter » sur l'URL suivante.
        let e = M3uParser.parse(text: "#EXTINF:-1,A\nrtmp://x\nhttp://s.com/2\n")
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].name, "")
    }

    func testBomAndCrlfAreTolerated() {
        let e = M3uParser.parse(text: "\u{FEFF}#EXTM3U\r\n#EXTINF:-1,A\r\nhttp://s.com/1\r\n")
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].name, "A")
    }

    func testInvalidUtf8IsReplacedNotFatal() {
        var data = Data("#EXTINF:-1,A".utf8)
        data.append(contentsOf: [0xFF, 0xFE])
        data.append(Data("\nhttp://s.com/1\n".utf8))
        XCTAssertEqual(M3uParser.parse(data).count, 1)
    }

    func testNameAndGroupTruncatedTo200Characters() {
        let long = String(repeating: "é", count: 300)
        let e = M3uParser.parse(text: "#EXTINF:-1 group-title=\"\(long)\",\(long)\nhttp://s.com/1\n")
        XCTAssertEqual(e.first?.name.count, 200)
        XCTAssertEqual(e.first?.group?.count, 200)
    }

    func testCleanDoesNotCutAnEmoji() {
        let s = String(repeating: "😀", count: 250)
        XCTAssertEqual(M3uParser.clean(s).count, 200)
    }

    func testHugeLineIsIgnoredAndParsingContinues() {
        let giant = "#EXTINF:-1," + String(repeating: "x", count: 200_000)
        let text = giant + "\nhttp://s.com/giant\n#EXTINF:-1,OK\nhttp://s.com/ok\n"
        let e = M3uParser.parse(text: text)
        // La ligne géante est ignorée (son libellé ne « fuit » pas) ; l'URL qui la suit reste lue.
        XCTAssertEqual(e.map(\.url), ["http://s.com/giant", "http://s.com/ok"])
        XCTAssertEqual(e.map(\.name), ["", "OK"])
    }

    func testOverlongUrlLineIsIgnored() {
        let url = "http://s.com/" + String(repeating: "a", count: 9_000)
        XCTAssertTrue(M3uParser.parse(text: "#EXTINF:-1,A\n\(url)\n").isEmpty)
    }

    func testEntryCapAt60000() {
        var text = ""
        text.reserveCapacity(60_100 * 24)
        for i in 0..<(M3uParser.maxEntries + 1) { text += "http://s.com/\(i)\n" }
        XCTAssertEqual(M3uParser.parse(text: text).count, M3uParser.maxEntries)
    }

    func testEmptyAndHeaderOnly() {
        XCTAssertTrue(M3uParser.parse(Data()).isEmpty)
        XCTAssertTrue(M3uParser.parse(text: "#EXTM3U\n").isEmpty)
        XCTAssertTrue(M3uParser.parse(text: "<html><body>404</body></html>").isEmpty)
    }

    func testEntryDescriptionHidesUrl() {
        let e = M3uEntry(name: "A", logo: nil, group: nil, url: "http://s.com/get.php?token=SECRET")
        XCTAssertFalse(e.description.contains("SECRET"))
        XCTAssertFalse("\(e)".contains("SECRET"))
        XCTAssertFalse(e.debugDescription.contains("SECRET"))
    }

    // MARK: Identifiants (vecteur SHA-256 connu : "abc")

    func testChannelIdVector() {
        XCTAssertEqual(M3uParser.channelId("abc"), "m3u_ba7816bf8f01cfea4141")
        XCTAssertEqual(M3uParser.channelId("abc").count, 4 + 20)
    }

    func testCategoryIdVectors() {
        XCTAssertEqual(M3uParser.categoryId(nil), "m3u_g_none")
        XCTAssertEqual(M3uParser.categoryId("abc"), "m3u_g_ba7816bf8f01")
    }

    // MARK: Mappage

    func testMappingCategoriesChannelsAndFallbackNames() {
        let entries = [
            M3uEntry(name: "A", logo: "http://l/a.png", group: "G1", url: "http://s/1"),
            M3uEntry(name: "", logo: nil, group: nil, url: "http://s/2"),
            M3uEntry(name: "C", logo: nil, group: "G1", url: "http://s/3"),
        ]
        let m = M3uMapping.map(entries)
        XCTAssertEqual(m.categories.map(\.name), ["G1", "Sans catégorie"])   // ordre d'apparition, dédupliquées
        XCTAssertTrue(m.categories.allSatisfy { $0.contentType == .live })
        XCTAssertEqual(m.channels.map(\.name), ["A", "Chaîne 2", "C"])
        XCTAssertEqual(m.channels[0].iconURL, "http://l/a.png")
        XCTAssertFalse(m.channels[0].hasArchive)
        XCTAssertNil(m.channels[0].epgChannelId)
        XCTAssertEqual(m.urls[M3uParser.channelId("http://s/2")], "http://s/2")
        XCTAssertEqual(m.channels[1].categoryId, "m3u_g_none")
    }
}
