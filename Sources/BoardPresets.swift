import Foundation

enum BoardPresetAction: Sendable {
    case list, show(Int), save(Int, String), rename(Int, String), delete(Int)
}

struct BoardPresets: Sendable {
    struct Entry: Sendable {
        let frameCount: Int
        let name: String
    }

    static let maxSlots = 8
    static let nameLimit = 48

    let slotCount: Int
    let active: Int
    let entries: [Int: Entry]

    static func read(over transport: any BoardTransport) async throws -> Self {
        let session = BoardSession(transport: transport, version: "LED64/4")
        let ready = try await session.handshake().split(separator: " ")
        guard ready.count == 6, let slots = Int(ready[4]), (1...maxSlots).contains(slots),
              let active = Int(ready[5]), (0...slots).contains(active) else {
            throw LinkError.presetList
        }
        try Task.checkCancellation()
        try await session.request("LIST")
        var entries: [Int: Entry] = [:]
        while true {
            let line = try await session.receive { $0.hasPrefix("LED64/4 SLOT ") || $0.hasPrefix("LED64/4 END ") }
            try Task.checkCancellation()
            let fields = line.split(separator: " ")
            if fields[1] == "END" {
                guard fields.count == 3, Int(fields[2]) == entries.count else { throw LinkError.presetList }
                return Self(slotCount: slots, active: active, entries: entries)
            }
            guard fields.count == 6, let slot = Int(fields[2]), (1...slots).contains(slot), entries[slot] == nil,
                  let count = Int(fields[4]),
                  fields[3] == "STILL" && count == 1 || fields[3] == "ANIM" && (2...AnimationProject.maxFrames).contains(count)
            else { throw LinkError.presetList }
            entries[slot] = Entry(frameCount: count, name: try decodeName(fields[5]))
        }
    }

    static func change(
        _ action: BoardPresetAction, project: AnimationProject, brightness: Int, over transport: any BoardTransport,
        progress: BoardWriteProgress
    ) async throws -> String {
        let command: String
        let reply: String
        let message: String
        switch action {
        case .list:
            preconditionFailure("Use read(over:) for the preset list.")
        case .show(let slot):
            if slot != 0 { try validate(slot: slot) }
            command = "SHOW \(slot)"
            reply = "SHOWING \(slot)"
            message = slot == 0 ? "通常の表示に戻しました" : "プリセット \(slot) を表示しました"
        case .save(let slot, let name):
            try await BoardLink.send(project, over: transport, brightness: brightness,
                                     preset: (slot, name), progress: progress)
            return "プリセット \(slot) に保存しました"
        case .rename(let slot, let name):
            try validate(slot: slot)
            command = "NAME \(slot) \(try encodeName(name))"
            reply = "NAMED \(slot)"
            message = "プリセット \(slot) の名前を変更しました"
        case .delete(let slot):
            try validate(slot: slot)
            command = "DELETE \(slot)"
            reply = "DELETED \(slot)"
            message = "プリセット \(slot) を削除しました"
        }
        let session = BoardSession(transport: transport, version: "LED64/4")
        _ = try await session.handshake()
        try await progress.beginSaving()
        try await session.exchange(command, expecting: reply)
        return message
    }

    static func validate(slot: Int) throws {
        guard (1...maxSlots).contains(slot) else { throw LinkError.presetSlot }
    }

    static func encodeName(_ name: String) throws -> String {
        guard name.utf8.count <= nameLimit else { throw LinkError.presetName }
        if name.isEmpty { return "-" }
        return name.utf8.map { String(format: "%02X", $0) }.joined()
    }

    private static func decodeName(_ hex: Substring) throws -> String {
        if hex == "-" { return "" }
        let digits = Array(hex.utf8)
        guard digits.count <= nameLimit * 2, digits.count.isMultiple(of: 2) else { throw LinkError.presetList }
        var bytes = [UInt8]()
        for index in stride(from: 0, to: digits.count, by: 2) {
            let pair = String(decoding: digits[index..<(index + 2)], as: UTF8.self)
            guard let byte = UInt8(pair, radix: 16) else { throw LinkError.presetList }
            bytes.append(byte)
        }
        guard let name = String(bytes: bytes, encoding: .utf8) else { throw LinkError.presetList }
        return name
    }
}
