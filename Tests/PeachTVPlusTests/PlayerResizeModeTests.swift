import XCTest
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif
@testable import PeachTVPlus

/// Format d'image du lecteur : cycle, libellés FR, mapping AVFoundation, et persistance
/// à travers les bascules de moteur (moteur factice).
final class PlayerResizeModeTests: XCTestCase {

    func testCycleFitZoomFillFit() {
        XCTAssertEqual(PlayerResizeMode.fit.next, .zoom)
        XCTAssertEqual(PlayerResizeMode.zoom.next, .fill)
        XCTAssertEqual(PlayerResizeMode.fill.next, .fit)
    }

    func testAVGravityMapping() {
        XCTAssertEqual(PlayerResizeMode.fit.avGravity, .resizeAspect)
        XCTAssertEqual(PlayerResizeMode.zoom.avGravity, .resizeAspectFill)
        XCTAssertEqual(PlayerResizeMode.fill.avGravity, .resize)
    }

    func testLabelsAreFrenchAndIconsNonEmpty() {
        XCTAssertEqual(PlayerResizeMode.fit.label, "Ajusté")
        XCTAssertEqual(PlayerResizeMode.zoom.label, "Zoom")
        XCTAssertEqual(PlayerResizeMode.fill.label, "Rempli")
        for mode in PlayerResizeMode.allCases { XCTAssertFalse(mode.systemImage.isEmpty) }
    }

    // MARK: - Persistance à travers les moteurs

    private final class RecordingEngine: VideoEngine {
        let kind: PlaybackEngineKind
        var state: PlaybackState = .idle
        var onStateChange: ((PlaybackState) -> Void)?
        private(set) var modes: [PlayerResizeMode] = []
        init(kind: PlaybackEngineKind) { self.kind = kind }
        func prepare(url: URL, profile: BufferProfile, isLive: Bool) {}
        func play() {}
        func pause() {}
        func stop() {}
        func seek(to seconds: Double) {}
        var currentTimeSeconds: Double? { nil }
        var durationSeconds: Double? { nil }
        #if canImport(UIKit)
        func attach(to view: UIView) {}
        #endif
        func setResizeMode(_ mode: PlayerResizeMode) { modes.append(mode) }
    }

    private final class RecordingFactory: VideoEngineFactory {
        private(set) var created: [RecordingEngine] = []
        func makeEngine(for kind: PlaybackEngineKind) -> VideoEngine {
            let e = RecordingEngine(kind: kind)
            created.append(e)
            return e
        }
    }

    func testModeIsReappliedToEveryNewEngine() {
        let factory = RecordingFactory()
        let sut = PlaybackCoordinator(factory: factory, scheduleAfter: { _, _ in })
        let url = URL(string: "http://s/movie/u/p/1.mp4")!

        sut.play(url: url, isLive: false)
        XCTAssertEqual(factory.created.last?.modes, [.fit])      // défaut

        sut.setResizeMode(.zoom)
        XCTAssertEqual(factory.created.last?.modes, [.fit, .zoom])

        sut.play(url: url, isLive: false)                        // nouveau moteur
        XCTAssertEqual(factory.created.last?.modes, [.zoom])     // mode conservé
    }
}
