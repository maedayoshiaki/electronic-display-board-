import CoreImage
import Foundation
import ScreenCaptureKit

enum ScreenMirror {
    @MainActor
    static func run(
        port: String, brightness: Int,
        chooseRegion: (CGImage) async throws -> CGRect?, didStart: @escaping @Sendable () -> Void
    ) async throws {
        let picker = ScreenSourcePicker()
        defer { picker.close() }
        let filter = try await picker.choose()
        try Task.checkCancellation()
        let output = ScreenFrameBuffer()
        let configuration = SCStreamConfiguration()
        let size = filter.contentRect.size
        let scale = min(CGFloat(filter.pointPixelScale), 1920 / max(1, size.width, size.height))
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
        let result: Result<Void, Error>
        do {
            let preview = try await output.preview()
            let region = try await chooseRegion(preview)
            try Task.checkCancellation()
            try output.startStreaming(region: region)
            let transfer = Task.detached(priority: .userInitiated) {
                try await SerialLink.mirror(port: port, brightness: brightness, frame: output.latest, didStart: didStart)
            }
            result = await withTaskCancellationHandler {
                await transfer.result
            } onCancel: {
                transfer.cancel()
            }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try? await stream.stopCapture()
        try result.get()
    }

    static func pixelRegion(_ region: CGRect, in extent: CGRect) -> CGRect {
        let side = max(1, min(
            extent.width, extent.height,
            min(region.width * extent.width, region.height * extent.height).rounded()
        ))
        let x = (region.midX * extent.width - side / 2).rounded()
        let y = ((1 - region.midY) * extent.height - side / 2).rounded()
        return CGRect(
            x: extent.minX + min(max(0, x), extent.width - side),
            y: extent.minY + min(max(0, y), extent.height - side),
            width: side, height: side
        )
    }

    static func panelFrame(_ source: CIImage, region: CGRect?, renderer: CIContext) throws -> DotGrid {
        var image = region.map { source.cropped(to: pixelRegion($0, in: source.extent)) } ?? source
        let scale = min(1, 128 / max(1, image.extent.width, image.extent.height))
        image = image.transformed(by: CGAffineTransform(
            translationX: -image.extent.minX, y: -image.extent.minY
        )).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = renderer.createCGImage(image, from: image.extent.integral) else {
            throw BoardError.invalidImage
        }
        return try DotGrid.image(image, width: SerialLink.width, height: SerialLink.height)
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
    private var snapshot: CGImage?
    private var previewBuffer: CVPixelBuffer?
    private var isStreaming = false
    private var region: CGRect?
    private var grid: DotGrid?
    private var failure: Error?

    func preview() async throws -> CGImage {
        for _ in 0..<80 {
            if let image = try lock.withLock({
                if let failure { throw failure }
                return snapshot
            }) { return image }
            try await Task.sleep(for: .milliseconds(125))
        }
        throw MirrorError.noPreview
    }

    func startStreaming(region: CGRect?) throws {
        try queue.sync {
            let buffer = try lock.withLock {
                if let failure { throw failure }
                snapshot = nil
                defer { previewBuffer = nil }
                return previewBuffer
            }
            if let buffer {
                updateGrid(CIImage(cvPixelBuffer: buffer), region: region)
            }
            self.region = region
            isStreaming = true
        }
    }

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
        if isStreaming {
            updateGrid(image, region: region)
        } else {
            let needsPreview = lock.withLock { snapshot == nil }
            let preview = needsPreview ? renderer.createCGImage(image, from: image.extent) : nil
            lock.withLock {
                previewBuffer = buffer
                if let preview { snapshot = preview }
            }
        }
    }

    private func updateGrid(_ image: CIImage, region: CGRect?) {
        guard let frame = try? ScreenMirror.panelFrame(image, region: region, renderer: renderer) else { return }
        lock.withLock { grid = frame }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failure = error }
    }
}

private enum MirrorError: LocalizedError {
    case noPreview

    var errorDescription: String? { "共有した画面のプレビューを取得できませんでした。" }
}
