import Foundation

enum DisplayPreset: Int, CaseIterable, Identifiable {
    case ready = 1
    case running = 2
    case done = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .ready: "準備中"
        case .running: "実験中"
        case .done: "完了"
        }
    }

    private var color: UInt32 {
        switch self {
        case .ready: 0x5ABFFF
        case .running: DotGrid.amber
        case .done: 0x5BDE89
        }
    }

    func load() throws -> AnimationProject {
        do {
            return try AnimationProject.decodeProject(Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AnimationProject(grid: .centeredMessage(title, width: 64, height: 64, color: color))
        }
    }

    func save(_ project: AnimationProject) throws {
        let destination = fileURL
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode(project).write(to: destination, options: .atomic)
    }

    private var fileURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "LEDBoardEditor/Presets", directoryHint: .isDirectory)
            .appending(path: "\(rawValue).json")
    }
}
