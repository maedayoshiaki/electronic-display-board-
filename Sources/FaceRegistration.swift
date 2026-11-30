import Foundation

enum FaceRegistration {
    static func align(_ images: [URL], zoomPercent: Int = 100, script: URL? = Bundle.main.url(
        forResource: "align_faces", withExtension: "py"
    )) async throws -> AnimationProject {
        guard let script else { throw Failure("顔の位置合わせ用スクリプトが見つかりません。") }
        return try await Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let work = files.temporaryDirectory.appending(path: "led-board-faces-\(UUID())", directoryHint: .isDirectory)
            try files.createDirectory(at: work, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: work) }
            let result = work.appending(path: "faces.json")
            let inputs = work.appending(path: "inputs.json")
            let log = work.appending(path: "worker.log")
            try JSONEncoder().encode(images.map(\.path)).write(to: inputs)
            let pythonCandidates = [
                "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
                "/opt/homebrew/bin/python3.12", "/usr/local/bin/python3.12"
            ]
            let python = pythonCandidates.first { path in
                files.isExecutableFile(atPath: path)
                    && (try? run(path, [script.path, "--check-runtime"], log: log)) == 0
            }
            let executable: String
            var arguments: [String]
            if let python {
                executable = python
                arguments = []
            } else {
                let uvCandidates = [
                    script.deletingLastPathComponent().appending(path: "uv").path,
                    "/opt/homebrew/bin/uv", "/usr/local/bin/uv"
                ]
                guard let uv = uvCandidates.first(where: files.isExecutableFile(atPath:)) else {
                    throw Failure("顔の位置合わせにはPython 3.12の実行環境が必要です。uvが入った配布版を使用してください。")
                }
                executable = uv
                arguments = ["run", "--python", "3.12", "--script"]
            }
            arguments += [
                script.path, "-o", result.path, "--inputs-file", inputs.path,
                "--sort-by-name", "--zoom-percent", String(zoomPercent)
            ]
            guard try run(executable, arguments, log: log) == 0 else {
                let details = (try? String(contentsOf: log, encoding: .utf8))?.split(whereSeparator: \.isNewline).last
                throw Failure(details.map(String.init) ?? "顔の位置合わせを完了できませんでした。")
            }
            return try AnimationProject.decodeProject(Data(contentsOf: result))
        }.value
    }

    private static func run(_ executable: String, _ arguments: [String], log: URL) throws -> Int32 {
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
