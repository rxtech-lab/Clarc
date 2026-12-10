import XCTest
@testable import RxCodeCore

final class VideoGenerationSettingsTests: XCTestCase {
    func testPresetSelectionAndCustomRoundTrip() {
        var settings = VideoGenerationSettings()
        for (quality, width, height, steps) in [
            (VideoGenerationSettings.Quality.low, 640, 384, 4),
            (.medium, 896, 512, 12), (.high, 1280, 768, 24), (.ultra, 1536, 864, 40)
        ] {
            settings.select(quality)
            XCTAssertEqual(settings.width, width)
            XCTAssertEqual(settings.height, height)
            XCTAssertEqual(settings.steps, steps)
        }
        settings.select(.custom)
        settings.seed = 123
        XCTAssertEqual(settings.width, 1536)
        XCTAssertEqual(VideoGenerationSettings.decode(settings.encoded), settings)
    }

    func testInvalidStorageAndBounds() {
        XCTAssertEqual(VideoGenerationSettings.decode("invalid"), .init())
        var settings = VideoGenerationSettings()
        settings.width = 99999
        settings.height = 511
        settings.frames = 30
        settings.steps = 0
        settings.fps = -1
        settings.seed = -9
        let result = settings.validated
        XCTAssertEqual(result.width, 1920)
        XCTAssertEqual(result.height, 480)
        XCTAssertEqual(result.frames, 25)
        XCTAssertEqual(result.steps, 1)
        XCTAssertEqual(result.fps, 1)
        XCTAssertEqual(result.seed, -1)
    }

    func testWanFramesSurviveStorageAndResolveWithoutAFrameRateOverride() throws {
        let rules = VideoModelRules.builtIn(.wan)
        for frames in [5, 21] {
            var settings = VideoGenerationSettings()
            settings.frames = frames
            settings.fps = 143
            settings.steps = 19
            let restored = VideoGenerationSettings.decode(settings.encoded)
            XCTAssertEqual(restored.frames, frames)
            let resolved = try rules.resolve(restored, automatic: [.frames: .number(241), .fps: .number(54)], hasStartImage: false)
            XCTAssertEqual(resolved.frames, frames)
            XCTAssertNil(resolved.fps)
            XCTAssertEqual(resolved.steps, 19)
        }
    }

    func testLTXClampsFramesRejectsInvalidFPSAndOnlyDevAcceptsSteps() throws {
        var settings = VideoGenerationSettings()
        settings.frames = 21
        settings.fps = 30
        settings.steps = 12
        settings.width = 672
        settings.height = 416
        let dev = try VideoModelRules.builtIn(.ltxDev).resolve(settings, hasStartImage: false)
        let distilled = try VideoModelRules.builtIn(.ltxDistilled).resolve(
            settings, automatic: [.steps: .number(42)], hasStartImage: false
        )
        XCTAssertEqual(dev.frames, 17)
        XCTAssertEqual(dev.fps, 30)
        XCTAssertEqual(dev.steps, 12)
        XCTAssertEqual(dev.width, 672)
        XCTAssertEqual(dev.height, 416)
        XCTAssertEqual(distilled.fps, 30)
        XCTAssertNil(distilled.steps)
        XCTAssertEqual(distilled.width, 640)
        XCTAssertEqual(distilled.height, 384)
        settings.fps = 61
        XCTAssertThrowsError(try VideoModelRules.builtIn(.ltxDev).resolve(settings, hasStartImage: false))
        XCTAssertThrowsError(try VideoModelRules.builtIn(.ltxDistilled).resolve(settings, hasStartImage: false))
    }
}
