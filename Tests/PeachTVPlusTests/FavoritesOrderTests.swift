import XCTest
import GRDB
@testable import PeachTVPlus

/// Lot E3 — ordre manuel des favoris Direct : migration `v3-favorites-sortorder`, tri composé,
/// réécriture dense, isolation par `playlistId`, ré-ajout en tête. Bases en mémoire.
final class FavoritesOrderTests: XCTestCase {

    private func makeStore() throws -> CatalogStore { try AppDatabase.inMemoryStore() }

    private func addLive(_ store: CatalogStore, _ pid: String, _ id: String, at t: Double) throws {
        try store.addFavorite(playlistId: pid, contentType: .live, itemId: id,
                              name: "Chaîne \(id)", posterURL: nil,
                              at: Date(timeIntervalSince1970: t))
    }

    private func liveIds(_ store: CatalogStore, _ pid: String) throws -> [String] {
        try store.favorites(playlistId: pid, contentType: .live).map(\.itemId)
    }

    // MARK: - Migration v2 -> v3 sans perte

    func testMigrationV2ToV3KeepsFavoritesPositionsAndDownloads() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v2-downloads")

        // Données écrites AVANT la colonne sortOrder (schéma v2).
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO favorites (playlistId, contentType, itemId, name, addedAt)
                VALUES ('A','live','1','Un',100), ('A','live','2','Deux',200), ('A','vod','9','Film',150)
                """)
            try db.execute(sql: """
                INSERT INTO playback_positions (contentKey, contentType, positionSeconds, updatedAt)
                VALUES ('movie:9','vod',42,1000)
                """)
            try db.execute(sql: """
                INSERT INTO downloads (contentKey, contentType, playlistId, title, maskedURL, ext, status, updatedAt)
                VALUES ('movie:9','vod','A','Film','http://h/__cred__','mp4','done',1000)
                """)
        }

        try AppDatabase.migrator.migrate(queue)   // jusqu'au bout (v3 incluse)
        let store = CatalogStore(writer: queue)

        // Favoris conservés, ordre historique (addedAt DESC) inchangé, rang 0 partout.
        let live = try store.favorites(playlistId: "A", contentType: .live)
        XCTAssertEqual(live.map(\.itemId), ["2", "1"])
        XCTAssertEqual(live.map(\.sortOrder), [0, 0])
        XCTAssertEqual(try store.favorites(playlistId: "A", contentType: .vod).map(\.itemId), ["9"])
        // Positions et téléchargements conservés.
        XCTAssertEqual(try store.position(contentKey: "movie:9")?.positionSeconds, 42)
        let dlCount = try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM downloads") }
        XCTAssertEqual(dlCount, 1)
    }

    // MARK: - Tri composé

    func testCompoundOrderSortOrderThenAddedAtDesc() throws {
        let store = try makeStore()
        try addLive(store, "A", "1", at: 100)
        try addLive(store, "A", "2", at: 200)
        try addLive(store, "A", "3", at: 300)
        XCTAssertEqual(try liveIds(store, "A"), ["3", "2", "1"])          // tous à 0 → addedAt DESC

        try store.reorderFavorites(playlistId: "A", contentType: .live, orderedItemIds: ["1", "3"])
        // 1 → rang 1, 3 → rang 2, 2 (non placé, 0) passe en tête.
        XCTAssertEqual(try liveIds(store, "A"), ["2", "1", "3"])
    }

    // MARK: - Réécriture dense

    func testReorderWritesDenseRanksOneToN() throws {
        let store = try makeStore()
        for (i, id) in ["a", "b", "c", "d"].enumerated() { try addLive(store, "A", id, at: Double(i)) }
        try store.reorderFavorites(playlistId: "A", contentType: .live,
                                   orderedItemIds: ["c", "a", "d", "b"])
        let recs = try store.favorites(playlistId: "A", contentType: .live)
        XCTAssertEqual(recs.map(\.itemId), ["c", "a", "d", "b"])
        XCTAssertEqual(recs.map(\.sortOrder), [1, 2, 3, 4])
    }

    // MARK: - Isolation par playlistId et par type

    func testReorderIsScopedToPlaylistAndContentType() throws {
        let store = try makeStore()
        for id in ["1", "2", "3"] {
            try addLive(store, "A", id, at: Double(id)!)
            try addLive(store, "B", id, at: Double(id)!)
        }
        try store.addFavorite(playlistId: "A", contentType: .vod, itemId: "1", name: "F", posterURL: nil,
                              at: Date(timeIntervalSince1970: 5))
        let beforeB = try store.favorites(playlistId: "B", contentType: .live)

        try store.reorderFavorites(playlistId: "A", contentType: .live, orderedItemIds: ["1", "2", "3"])

        XCTAssertEqual(try liveIds(store, "A"), ["1", "2", "3"])
        XCTAssertEqual(try store.favorites(playlistId: "B", contentType: .live), beforeB)   // B intacte
        XCTAssertEqual(try store.favorites(playlistId: "B", contentType: .live).map(\.sortOrder), [0, 0, 0])
        XCTAssertEqual(try store.favorites(playlistId: "A", contentType: .vod).map(\.sortOrder), [0])
    }

    // MARK: - Ré-ajout en tête

    func testReAddedFavoriteReturnsToTop() throws {
        let store = try makeStore()
        for (i, id) in ["1", "2", "3"].enumerated() { try addLive(store, "A", id, at: Double(100 + i)) }
        try store.reorderFavorites(playlistId: "A", contentType: .live, orderedItemIds: ["1", "2", "3"])
        XCTAssertEqual(try liveIds(store, "A"), ["1", "2", "3"])

        try store.removeFavorite(playlistId: "A", contentType: .live, itemId: "3")
        try addLive(store, "A", "3", at: 500)                                   // ré-ajout
        XCTAssertEqual(try liveIds(store, "A"), ["3", "1", "2"])                // rang 0 → en tête
        XCTAssertEqual(try store.favorites(playlistId: "A", contentType: .live).first?.sortOrder, 0)

        // Ajouter par-dessus un favori déjà placé (INSERT OR REPLACE) le remet aussi en tête.
        try addLive(store, "A", "2", at: 600)
        XCTAssertEqual(try liveIds(store, "A").first, "2")
    }

    // MARK: - Le cache catalogue vidé garde l'ordre

    func testClearCatalogKeepsFavoriteOrder() throws {
        let store = try makeStore()
        for (i, id) in ["1", "2", "3"].enumerated() { try addLive(store, "A", id, at: Double(i)) }
        try store.reorderFavorites(playlistId: "A", contentType: .live, orderedItemIds: ["2", "3", "1"])
        try store.clearCatalog()
        XCTAssertEqual(try liveIds(store, "A"), ["2", "3", "1"])
    }
}
