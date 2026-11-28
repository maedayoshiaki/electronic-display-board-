import Darwin
import Foundation

enum SerialLink {
    static let width = 64
    static let height = 64

    static func ports() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        let prefixes = ["cu.usbserial", "cu.wchusbserial", "cu.usbmodem", "cu.SLAB_USBtoUART"]
        return names.filter { name in
            prefixes.contains { name.hasPrefix($0) }
        }.sorted().map { "/dev/" + $0 }
    }

    static func send(_ project: AnimationProject, port: String, brightness: Int) throws {
        let grid = project.frames[0].grid
        guard grid.width == width, grid.height == height else { throw LinkError.dimensions }
        guard (8...128).contains(brightness) else { throw LinkError.brightness }
        guard ports().contains(port) else { throw LinkError.disconnected }
        let serial = try SerialPort(path: port)

        if project.frames.count == 1 {
            try serial.handshake(version: "LED64/1")
            try sendStill(grid, over: serial, brightness: brightness)
        } else {
            try serial.handshake(version: "LED64/2")
            try sendAnimation(project, over: serial, brightness: brightness)
        }
    }

    static func mirror(
        port: String, brightness: Int, frame: @Sendable () throws -> DotGrid?,
        didStart: @Sendable () -> Void
    ) async throws {
        guard (8...128).contains(brightness) else { throw LinkError.brightness }
        guard ports().contains(port) else { throw LinkError.disconnected }
        let serial = try SerialPort(path: port)
        try serial.handshake(version: "LED64/3")
        let frameDeadline = Date().addingTimeInterval(5)
        while try frame() == nil {
            guard Date() < frameDeadline else { throw LinkError.noScreenFrames }
            try await Task.sleep(for: .milliseconds(90))
        }
        try Task.checkCancellation()
        defer { try? serial.exchange("LED64/3 STOP", expecting: "LED64/3 STOPPED") }
        try serial.exchange("LED64/3 START \(brightness) 0", expecting: "LED64/3 OPEN")
        didStart()
        while !Task.isCancelled {
            if let grid = try frame() {
                let pixels = mirrorPixels(grid)
                let checksum = String(format: "%08X", crc32(pixels))
                try serial.exchange(
                    "LED64/3 FRAME \(pixels.count) \(checksum)", payload: pixels,
                    expecting: "LED64/3 SHOWN \(checksum)"
                )
            }
            try await Task.sleep(for: .milliseconds(90))
        }
    }

    static func mirrorPixels(_ grid: DotGrid) -> Data {
        let pixels = grid.pixels.map {
            UInt8(truncatingIfNeeded: ($0 >> 16 & 0xE0) | ($0 >> 11 & 0x1C) | ($0 >> 6 & 3))
        }
        var encoded = Data()
        var index = 0
        while index < pixels.count {
            let value = pixels[index]
            var count = 1
            while count < 255, index + count < pixels.count, pixels[index + count] == value { count += 1 }
            encoded.append(UInt8(count))
            encoded.append(value)
            index += count
        }
        return encoded.count < pixels.count ? encoded : Data(pixels)
    }

    private static func sendStill(_ grid: DotGrid, over serial: SerialPort, brightness: Int) throws {
        var frame = Data(capacity: grid.pixels.count * 3)
        for pixel in grid.pixels {
            frame.append(UInt8(truncatingIfNeeded: pixel >> 16))
            frame.append(UInt8(truncatingIfNeeded: pixel >> 8))
            frame.append(UInt8(truncatingIfNeeded: pixel))
        }
        let check = String(format: "%08X", crc32(frame))
        try serial.exchange("LED64/1 FRAME \(check) \(brightness) 0",
                            payload: frame, expecting: "LED64/1 OK \(check)")
    }

    private static func sendAnimation(
        _ project: AnimationProject, over serial: SerialPort, brightness: Int
    ) throws {
        let version = "LED64/2"
        try serial.exchange("\(version) BEGIN \(project.frames.count) \(brightness) 0",
                            expecting: "\(version) OPEN")
        for (index, frame) in project.frames.enumerated() {
            var pixels = Data(capacity: frame.grid.pixels.count * 2)
            for rgb in frame.grid.pixels {
                let rgb565 = (rgb >> 8 & 0xF800) | (rgb >> 5 & 0x07E0) | (rgb >> 3 & 0x001F)
                pixels.append(UInt8(truncatingIfNeeded: rgb565))
                pixels.append(UInt8(truncatingIfNeeded: rgb565 >> 8))
            }
            let crc = String(format: "%08X", crc32(pixels))
            try serial.exchange("\(version) FRAME \(frame.milliseconds) \(crc)", payload: pixels,
                                expecting: "\(version) STORED \(index + 1)")
        }
        try serial.exchange("\(version) COMMIT", expecting: "\(version) OK \(project.frames.count)")
    }

    private static func crc32(_ frame: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in frame {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

private final class SerialPort {
    private let fd: Int32
    private var pending = Data()

    init(path: String) throws {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LinkError.system("ポートを開く", errno) }
        do {
            guard ioctl(fd, TIOCEXCL) == 0 else { throw LinkError.system("ポートを確保する", errno) }
            var options = termios()
            guard tcgetattr(fd, &options) == 0 else { throw LinkError.system("通信設定を読む", errno) }
            cfmakeraw(&options)
            options.c_cflag |= tcflag_t(CLOCAL | CREAD)
            options.c_cflag &= ~tcflag_t(HUPCL | CRTSCTS)
            guard cfsetspeed(&options, speed_t(B115200)) == 0,
                  tcsetattr(fd, TCSANOW, &options) == 0 else {
                throw LinkError.system("通信設定を適用する", errno)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.fd = fd
    }

    deinit { Darwin.close(fd) }

    func handshake(version: String) throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try write(Data("\(version) PING\n".utf8), until: deadline)
            let replyDeadline = min(deadline, Date().addingTimeInterval(0.45))
            while let line = try readLine(until: replyDeadline) {
                if line.hasPrefix("\(version) READY 64 64 ") { return }
                if line == "\(version) ERROR PANEL" || line == "\(version) ERROR STORAGE" {
                    throw LinkError.controller(line)
                }
            }
        }
        switch version {
        case "LED64/2": throw LinkError.animationReceiver
        case "LED64/3": throw LinkError.mirrorReceiver
        default: throw LinkError.noReceiver
        }
    }

    func exchange(_ command: String, payload: Data = Data(), expecting reply: String) throws {
        var request = Data((command + "\n").utf8)
        request.append(payload)
        try write(request, until: Date().addingTimeInterval(5))
        let deadline = Date().addingTimeInterval(5)
        let version = command.prefix(7)
        while let line = try readLine(until: deadline) {
            if line == reply { return }
            if line.hasPrefix("\(version) ERROR ") { throw LinkError.controller(line) }
        }
        throw LinkError.noAcknowledgment
    }

    func write(_ data: Data, until deadline: Date) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let start = bytes.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                guard try wait(for: POLLOUT, until: deadline) else { throw LinkError.writeTimeout }
                let count = Darwin.write(fd, start.advanced(by: written), bytes.count - written)
                if count > 0 {
                    written += count
                } else if count < 0 && errno != EINTR && errno != EAGAIN {
                    throw LinkError.system("フレームを書き込む", errno)
                }
            }
        }
    }

    func readLine(until deadline: Date) throws -> String? {
        while true {
            if let newline = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                pending.removeSubrange(...newline)
                return line.trimmingCharacters(in: .newlines)
            }
            if pending.count > 1024 { pending.removeAll(keepingCapacity: true) }
            guard try wait(for: POLLIN, until: deadline) else { return nil }
            var buffer = [UInt8](repeating: 0, count: 256)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.append(contentsOf: buffer.prefix(count))
            } else if count < 0 && errno != EINTR && errno != EAGAIN {
                throw LinkError.system("応答を読む", errno)
            }
        }
    }

    private func wait(for events: Int32, until deadline: Date) throws -> Bool {
        while deadline.timeIntervalSinceNow > 0 {
            var item = pollfd(fd: fd, events: Int16(events), revents: 0)
            let milliseconds = Int32(max(1, ceil(deadline.timeIntervalSinceNow * 1000)))
            let result = poll(&item, 1, milliseconds)
            if result < 0 {
                if errno == EINTR { continue }
                throw LinkError.system("USBポートを待つ", errno)
            }
            if result == 0 { return false }
            if Int32(item.revents) & (POLLHUP | POLLERR | POLLNVAL) != 0 {
                throw LinkError.disconnected
            }
            if Int32(item.revents) & events != 0 { return true }
        }
        return false
    }
}

enum LinkError: LocalizedError {
    case dimensions, brightness, disconnected, noReceiver, animationReceiver, mirrorReceiver
    case noAcknowledgment, writeTimeout, noScreenFrames
    case controller(String)
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .dimensions: "実機への書き込みには64 × 64ドットのグリッドを使用してください。"
        case .brightness: "明るさを設定範囲内にしてください。"
        case .disconnected: "USBポートが見つかりません。ケーブルを接続して一覧を更新してください。"
        case .noReceiver: "掲示板の受信用プログラムから応答がありません。USBポートと初回セットアップを確認してください。"
        case .animationReceiver: "動画と点滅の書き込みには、ESP32-LEDPROの受信用プログラムを更新してください。"
        case .mirrorReceiver: "画面ミラーリングには、対応版のESP32ファームウェアが必要です。"
        case .noScreenFrames: "共有した画面の映像を取得できませんでした。"
        case .noAcknowledgment: "書き込みの完了応答が届きませんでした。表示を確認してから再試行してください。"
        case .writeTimeout: "データの送信が時間内に完了しませんでした。"
        case .controller(let reply):
            switch reply.split(separator: " ").last {
            case "PANEL": "制御基板がLEDパネルを初期化できませんでした。"
            case "STORAGE": "制御基板で表示を保存できませんでした。"
            case "CHECKSUM": "受信内容にずれがありました。もう一度書き込んでください。"
            default: "制御基板が書き込みを受け付けませんでした。（\(reply)）"
            }
        case .system(let action, let code): "\(action)操作に失敗しました。（\(String(cString: strerror(code)))）"
        }
    }
}
