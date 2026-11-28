import CoreImage
import Foundation
import ScreenCaptureKit

enum ScreenMirror {
    @MainActor
    static func run(port: String, brightness: Int, didStart: @escaping @Sendable () -> Void) async throws {
        let picker = ScreenSourcePicker()
        defer { picker.close() }
        let filter = try await picker.choose()
        try Task.checkCancellation()
        let output = ScreenFrameBuffer()
        let configuration = SCStreamConfiguration()
        let size = filter.contentRect.size
        let scale = 128 / max(1, size.width, size.height)
        configuration.width = max(2, Int((size.width * scale).rounded()))
        configuration.height = max(2, Int((size.height * scale).rounded()))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 8)
        configuration.queueDepth = 3
        configuration.showsCursor = true
        configuration.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        try await stream.startCapture()
        let transfer = Task.detached(priority: .userInitiated) {
            try await SerialLink.mirror(port: port, brightness: brightness, frame: output.latest, didStart: didStart)
        }
        let result = await withTaskCancellationHandler {
            await transfer.result
        } onCancel: {
            transfer.cancel()
        }
        try? await stream.stopCapture()
        try result.get()
    }
}

@MainActor
private final class ScreenSourcePicker: NSObject, SCContentSharingPickerObserver {
    private var continuation: CheckedContinuation<SCContentFilter, Error>?
    private let picker = SCContentSharingPicker.shared

    func choose() async throws -> SCContentFilter {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                var configuration = SCContentSharingPickerConfiguration()
                configuration.allowedPickerModes = [.singleDisplay, .singleWindow]
                configuration.allowsChangingSelectedContent = false
                picker.defaultConfiguration = configuration
                picker.add(self)
                picker.isActive = true
                picker.present()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<SCContentFilter, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        picker.remove(self)
        continuation.resume(with: result)
    }

    func close() {
        picker.isActive = false
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
    ) {
        Task { @MainActor in finish(.success(filter)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in finish(.failure(CancellationError())) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}

private final class ScreenFrameBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "local.led-board.screen-frames")
    private let renderer = CIContext()
    private let lock = NSLock()
    private var grid: DotGrid?
    private var failure: Error?

    @Sendable func latest() throws -> DotGrid? {
        try lock.withLock {
            if let failure { throw failure }
            return grid
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let buffer = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cgImage = renderer.createCGImage(image, from: image.extent),
              let frame = try? DotGrid.image(cgImage, width: SerialLink.width, height: SerialLink.height)
        else { return }
        lock.withLock { grid = frame }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failure = error }
    }
}
