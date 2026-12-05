import Foundation
import ScreenCaptureKit
import os

/// Keeps only the latest JPEG when the phone or relay falls behind capture.
nonisolated final class ScreenShareCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Frame {
        let jpeg: Data
        let width: Int
        let height: Int
    }

    private struct State {
        var frame: Frame?
        var fresh = false
        var error: (any Error)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "app.rxlab.flowcy.code.screen-share-capture")
    private let quality: Double

    init(quality: Double) {
        self.quality = quality
    }

    func start(displayID: UInt32, maxDimension: Int, fps: Int) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ComputerControl.ControlError.displayUnavailable
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let size = filter.contentRect.size
        let scale = min(CGFloat(filter.pointPixelScale), CGFloat(maxDimension) / max(size.width, size.height, 1))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((size.width * scale).rounded()))
        configuration.height = max(1, Int((size.height * scale).rounded()))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        configuration.queueDepth = 3
        configuration.showsCursor = true
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    func latest(resend: Bool) throws -> Frame? {
        try state.withLock {
            if let error = $0.error { throw error }
            guard resend || $0.fresh else { return nil }
            $0.fresh = false
            return $0.frame
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        state.withLock { $0.error = error }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let image = ComputerUseWindowCapture.image(from: sampleBuffer),
              let jpeg = ComputerControl.encodeJPEG(image, quality: quality) else { return }
        state.withLock {
            $0.frame = Frame(jpeg: jpeg, width: image.width, height: image.height)
            $0.fresh = true
        }
    }
}
