import Foundation

protocol BoardTransport: Sendable {
    var isBluetooth: Bool { get }
    func writePacket(_ data: Data) async throws
    func readReply(until deadline: ContinuousClock.Instant) async throws -> String?
}

struct BoardReplyBuffer {
    private var pending = Data()

    mutating func append(_ data: Data) {
        pending.append(data)
        if pending.count > 8192 { pending.removeFirst(pending.count - 8192) }
    }

    mutating func popLine() -> String? {
        guard let newline = pending.firstIndex(of: 10) else { return nil }
        let line = String(decoding: pending[..<newline], as: UTF8.self)
        pending.removeSubrange(...newline)
        return line.trimmingCharacters(in: .newlines)
    }
}

struct BoardSession {
    let transport: any BoardTransport
    let version: String

    func handshake() async throws -> String {
        let deadline = ContinuousClock.now + (transport.isBluetooth ? .seconds(8) : .seconds(5))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            try await request("PING")
            let end = min(deadline, ContinuousClock.now + .milliseconds(450))
            while let line = try await transport.readReply(until: end) {
                try Task.checkCancellation()
                if line.hasPrefix("\(version) READY 64 64 ") { return line }
                if version == "LED64/4", line == "LED64/1 ERROR COMMAND" || line == "\(version) ERROR COMMAND" {
                    throw LinkError.presetReceiver
                }
                for code in ["PANEL", "STORAGE", "BUSY", "LIVE"] where line == "\(version) ERROR \(code)" {
                    throw LinkError.controller(line)
                }
            }
        }
        try Task.checkCancellation()
        switch version {
        case "LED64/2": throw LinkError.animationReceiver
        case "LED64/3": throw LinkError.mirrorReceiver
        case "LED64/4": throw LinkError.presetReceiver
        default: throw transport.isBluetooth ? LinkError.noBluetoothReceiver : LinkError.noReceiver
        }
    }

    func request(_ command: String, payload: Data = Data()) async throws {
        var packet = Data("\(version) \(command)\n".utf8)
        packet.append(payload)
        try await transport.writePacket(packet)
    }

    func receive(matching accepts: (String) -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + (transport.isBluetooth ? .seconds(20) : .seconds(5))
        while let line = try await transport.readReply(until: deadline) {
            if accepts(line) { return line }
            if line.hasPrefix("\(version) ERROR ") { throw LinkError.controller(line) }
        }
        throw LinkError.noAcknowledgment
    }

    func exchange(_ command: String, payload: Data = Data(), expecting reply: String) async throws {
        try await request(command, payload: payload)
        _ = try await receive { $0 == "\(version) \(reply)" }
    }
}

struct BoardWriteProgress: Sendable {
    var update: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    var willCommit: @MainActor @Sendable () -> Void = {}

    @MainActor func beginSaving() throws {
        try Task.checkCancellation()
        willCommit()
    }
}

enum BoardLink {
    static let width = 64
    static let height = 64

    static func send(
        _ project: AnimationProject, over transport: any BoardTransport, brightness: Int,
        preset: (slot: Int, name: String)? = nil, progress: BoardWriteProgress = .init()
    ) async throws {
        try Task.checkCancellation()
        guard project.frames[0].grid.width == width, project.frames[0].grid.height == height else {
            throw LinkError.dimensions
        }
        guard (8...128).contains(brightness) else { throw LinkError.brightness }

        let animated = project.frames.count > 1
        let version = preset == nil ? (animated ? "LED64/2" : "LED64/1") : "LED64/4"
        let session = BoardSession(transport: transport, version: version)
        let encodedName = try preset.map { try BoardPresets.encodeName($0.name) }
        if let preset { try BoardPresets.validate(slot: preset.slot) }
        _ = try await session.handshake()

        if !animated {
            let bytes = packPixels(project.frames[0].grid, animated: false)
            let crc = checksum(bytes)
            // A still is saved as soon as the board receives the complete packet.
            try await progress.beginSaving()
            if let preset, let encodedName {
                try await session.exchange("STILL \(preset.slot) \(crc) \(brightness) 0 \(encodedName)",
                                           payload: bytes, expecting: "OK \(preset.slot) \(crc)")
            } else {
                try await session.exchange("FRAME \(crc) \(brightness) 0", payload: bytes, expecting: "OK \(crc)")
            }
            return
        }

        if preset == nil, project.frames.contains(where: { $0.milliseconds < 50 }) {
            try Task.checkCancellation()
            do {
                try await session.exchange("TIMING", expecting: "TIMING 1 60000")
            } catch LinkError.controller(let reply) where reply == "LED64/2 ERROR COMMAND" {
                throw LinkError.fastAnimationReceiver
            }
        }
        try Task.checkCancellation()
        if let preset, let encodedName {
            try await session.exchange("BEGIN \(preset.slot) \(project.frames.count) \(brightness) 0 \(encodedName)",
                                       expecting: "OPEN")
        } else {
            try await session.exchange("BEGIN \(project.frames.count) \(brightness) 0", expecting: "OPEN")
        }
        for (index, frame) in project.frames.enumerated() {
            try Task.checkCancellation()
            let bytes = packPixels(frame.grid, animated: true)
            let crc = checksum(bytes)
            try Task.checkCancellation()
            // Finish the submitted packet before stopping, so the next command starts on a packet boundary.
            try await session.exchange("FRAME \(frame.milliseconds) \(crc)", payload: bytes, expecting: "STORED \(index + 1)")
            await progress.update(index + 1, project.frames.count)
        }
        try await progress.beginSaving()
        let saved = preset.map { "\($0.slot) \(project.frames.count)" } ?? String(project.frames.count)
        try await session.exchange("COMMIT", expecting: "OK \(saved)")
    }

    private static func packPixels(_ grid: DotGrid, animated: Bool) -> Data {
        var bytes = Data(capacity: grid.pixels.count * (animated ? 2 : 3))
        for pixel in grid.pixels {
            if animated {
                let rgb565 = (pixel >> 8 & 0xF800) | (pixel >> 5 & 0x07E0) | (pixel >> 3 & 0x001F)
                bytes.append(UInt8(truncatingIfNeeded: rgb565))
                bytes.append(UInt8(truncatingIfNeeded: rgb565 >> 8))
            } else {
                bytes.append(UInt8(truncatingIfNeeded: pixel >> 16))
                bytes.append(UInt8(truncatingIfNeeded: pixel >> 8))
                bytes.append(UInt8(truncatingIfNeeded: pixel))
            }
        }
        return bytes
    }

    static func checksum(_ bytes: Data) -> String {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320)
            }
        }
        return String(format: "%08X", crc ^ 0xFFFFFFFF)
    }
}
