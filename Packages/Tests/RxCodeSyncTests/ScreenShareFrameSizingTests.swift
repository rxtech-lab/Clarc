import Foundation
import RxCodeSync
import Testing

struct ScreenShareFrameSizingTests {
    @Test func adaptsAfterSustainedFastDeliveryAndBacksOffOnSlowDelivery() {
        var sizing = ScreenShareFrameSizing(request: .init(action: .start, adaptiveResolution: true))
        for _ in 0..<7 { sizing.recordDelivery(.milliseconds(90)) }
        sizing.recordDelivery(.milliseconds(250))
        sizing.recordDelivery(.milliseconds(90))
        #expect(sizing.maxDimension == 1280)
        for _ in 0..<7 { sizing.recordDelivery(.milliseconds(90)) }
        #expect(sizing.maxDimension == 1920)
        for _ in 0..<8 { sizing.recordDelivery(.milliseconds(90)) }
        #expect(sizing.maxDimension == 2560)
        for _ in 0..<16 { sizing.recordDelivery(.milliseconds(90)) }
        #expect(sizing.maxDimension == 3840)
        sizing.recordDelivery(.milliseconds(500))
        #expect(sizing.maxDimension == 2560)
        for _ in 0..<4 { sizing.recordDelivery(.seconds(2)) }
        #expect(sizing.maxDimension == 1280)
    }

    @Test func motionPresetsBoundAutomaticResolution() {
        for mode in ScreenShareMotion.allCases {
            var sizing = ScreenShareFrameSizing(request: .init(action: .setResolution,
                adaptiveResolution: true, framesPerSecond: Double(mode.rawValue)))
            #expect(sizing.framesPerSecond == mode.rawValue)
            let expected = mode == .smooth ? 1920 : 1280
            #expect(sizing.maxDimension == expected)
            sizing.recordDelivery(.seconds(1))
            #expect(sizing.maxDimension == 1280)
            for _ in 0..<24 { sizing.recordDelivery(.milliseconds(50)) }
            #expect(sizing.maxDimension == expected)
        }
    }

    @Test func fixedAndLegacyRequestsKeepTheirLimits() throws {
        for tier in ScreenShareResolution.allCases {
            var sizing = ScreenShareFrameSizing(request: .init(action: .setResolution, maxDimension: tier.rawValue))
            for _ in 0..<8 { sizing.recordDelivery(.milliseconds(80)) }
            sizing.recordDelivery(.seconds(2))
            #expect(sizing.maxDimension == tier.rawValue)
        }
        let legacy = try JSONDecoder().decode(ScreenShareRequestPayload.self, from: Data(#"{"action":"start"}"#.utf8))
        #expect(ScreenShareFrameSizing(request: legacy).maxDimension == 1024)
        #expect(ScreenShareFrameSizing(request: .init(action: .start, maxDimension: .max)).maxDimension == 3840)
    }
}
