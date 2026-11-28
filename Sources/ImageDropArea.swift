import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum DroppedImage {
    case data(Data)
    case file(URL)
    case promise(NSFilePromiseReceiver)
    case webImage(URL)

    private static let imageTypes = NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }
    static let pasteboardTypes = imageTypes
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        + [.fileURL, .URL]

    private static let imageFiles: [NSPasteboard.ReadingOptionKey: Any] = [
        .urlReadingFileURLsOnly: true,
        .urlReadingContentsConformToTypes: [UTType.image.identifier]
    ]

    private static let promiseQueue = OperationQueue()

    static func canRead(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: imageTypes) != nil
            || pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
            || pasteboard.canReadObject(forClasses: [NSURL.self], options: imageFiles)
            || imageURL(in: pasteboard) != nil
    }

    static func read(_ pasteboard: NSPasteboard) -> Self? {
        if let type = pasteboard.availableType(from: imageTypes),
           let data = pasteboard.data(forType: type) {
            return .data(data)
        }
        if let url = pasteboard.readObjects(forClasses: [NSURL.self], options: imageFiles)?.first as? URL {
            return .file(url)
        }
        if let promise = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)?
            .first as? NSFilePromiseReceiver, promise.fileTypes.count == 1 {
            return .promise(promise)
        }
        return imageURL(in: pasteboard).map(Self.webImage)
    }

    @MainActor
    func load(completion: @escaping @MainActor (Result<DotGrid, Error>) -> Void) {
        switch self {
        case .data(let data):
            decode({ try DotGrid.imageAsset(from: data) }, completion: completion)
        case .file(let url):
            decode({ try DotGrid.imageAsset(from: url) }, completion: completion)
        case .promise(let receiver):
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "LEDImage-" + UUID().uuidString, isDirectory: true
            )
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                completion(.failure(error))
                return
            }
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.promiseQueue) {
                url, error in
                defer { try? FileManager.default.removeItem(at: folder) }
                let result = Result {
                    if let error { throw error }
                    return try DotGrid.imageAsset(from: url)
                }
                Task { @MainActor in completion(result) }
            }
        case .webImage(let url):
            Task {
                do {
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.timeoutIntervalForRequest = 15
                    configuration.httpShouldSetCookies = false
                    let session = URLSession(configuration: configuration)
                    defer { session.finishTasksAndInvalidate() }
                    let (data, response) = try await session.data(from: url)
                    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode)
                    else { throw BoardError.invalidImage }
                    decode({ try DotGrid.imageAsset(from: data) }, completion: completion)
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    private static func imageURL(in pasteboard: NSPasteboard) -> URL? {
        guard let url = NSURL(from: pasteboard) as URL?,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        else { return nil }
        return url
    }

    @MainActor
    private func decode(
        _ work: @escaping @Sendable () throws -> DotGrid,
        completion: @escaping @MainActor (Result<DotGrid, Error>) -> Void
    ) {
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result(catching: work) }.value
            completion(result)
        }
    }
}

struct ImageDropArea<Content: View>: NSViewRepresentable {
    var targeted: Binding<Bool>
    var onDrop: (DroppedImage) -> Void
    var content: Content

    func makeNSView(context: Context) -> DropHostingView<Content> {
        let view = DropHostingView(rootView: content)
        view.registerForDraggedTypes(DroppedImage.pasteboardTypes)
        view.targeted = targeted
        view.onDrop = onDrop
        return view
    }

    func updateNSView(_ view: DropHostingView<Content>, context: Context) {
        view.rootView = content
        view.targeted = targeted
        view.onDrop = onDrop
    }
}

final class DropHostingView<Content: View>: NSHostingView<Content> {
    var targeted: Binding<Bool>?
    var onDrop: ((DroppedImage) -> Void)?
    private var hasImage = false

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        hasImage = DroppedImage.canRead(sender.draggingPasteboard)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let allowed = hasImage && sender.draggingSourceOperationMask.contains(.copy)
        if targeted?.wrappedValue != allowed { targeted?.wrappedValue = allowed }
        return allowed ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hasImage = false
        targeted?.wrappedValue = false
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hasImage && sender.draggingSourceOperationMask.contains(.copy)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hasImage = false
        targeted?.wrappedValue = false
        guard let onDrop, let image = DroppedImage.read(sender.draggingPasteboard) else { return false }
        onDrop(image)
        return true
    }
}
