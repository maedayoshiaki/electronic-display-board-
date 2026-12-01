import Darwin
import Foundation

enum SerialLink {
    static func ports() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        let prefixes = ["cu.usbserial", "cu.wchusbserial", "cu.usbmodem", "cu.SLAB_USBtoUART"]
        return names.filter { name in
            prefixes.contains { name.hasPrefix($0) }
        }.sorted().map { "/dev/" + $0 }
    }

    static func open(port: String) throws -> any BoardTransport {
        guard ports().contains(port) else { throw LinkError.disconnected }
        return try SerialPort(path: port)
    }

    static func mirror(
        port: String, brightness: Int, frame: @Sendable () throws -> DotGrid?,
        didStart: @Sendable () -> Void
    ) async throws {
        guard (8...128).contains(brightness) else { throw LinkError.brightness }
        let session = BoardSession(transport: try open(port: port), version: "LED64/3")
        _ = try await session.handshake()
        let frameDeadline = ContinuousClock.now + .seconds(5)
        while try frame() == nil {
            guard ContinuousClock.now < frameDeadline else { throw LinkError.noScreenFrames }
            try await Task.sleep(for: .milliseconds(90))
        }
        try Task.checkCancellation()
        do {
            try await session.exchange("START \(brightness) 0", expecting: "OPEN")
            didStart()
            while !Task.isCancelled {
                if let grid = try frame() {
                    let pixels = mirrorPixels(grid)
                    let crc = BoardLink.checksum(pixels)
                    try await session.exchange("FRAME \(pixels.count) \(crc)", payload: pixels, expecting: "SHOWN \(crc)")
                }
                try await Task.sleep(for: .milliseconds(90))
            }
        } catch {
            try? await session.exchange("STOP", expecting: "STOPPED")
            throw error
        }
        try? await session.exchange("STOP", expecting: "STOPPED")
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
}

private actor SerialPort: BoardTransport {
    nonisolated let isBluetooth = false
    private let fd: Int32
    private var replies = BoardReplyBuffer()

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

    func writePacket(_ data: Data) throws {
        let deadline = ContinuousClock.now + .seconds(5)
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

    func readReply(until deadline: ContinuousClock.Instant) throws -> String? {
        while true {
            if let line = replies.popLine() { return line }
            guard try wait(for: POLLIN, until: deadline) else { return nil }
            var buffer = [UInt8](repeating: 0, count: 256)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                replies.append(Data(buffer.prefix(count)))
            } else if count < 0 && errno != EINTR && errno != EAGAIN {
                throw LinkError.system("応答を読む", errno)
            }
        }
    }

    private func wait(for events: Int32, until deadline: ContinuousClock.Instant) throws -> Bool {
        while ContinuousClock.now < deadline {
            var item = pollfd(fd: fd, events: Int16(events), revents: 0)
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = Int32(max(1, remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
            let result = poll(&item, 1, milliseconds)
            if result < 0 {
                if errno == EINTR { continue }
                throw LinkError.system("USBポートを待つ", errno)
            }
            if result == 0 { continue }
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
    case noAcknowledgment, writeTimeout, noScreenFrames, fastAnimationReceiver
    case noBluetoothReceiver, presetReceiver, presetList, presetSlot, presetName
    case controller(String)
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .dimensions: "実機への書き込みには64 × 64ドットのグリッドを使用してください。"
        case .brightness: "明るさを設定範囲内にしてください。"
        case .disconnected: "USBポートが見つかりません。ケーブルを接続して一覧を更新してください。"
        case .noReceiver: "掲示板の受信用プログラムから応答がありません。USBポートと初回セットアップを確認してください。"
        case .noBluetoothReceiver: "掲示板から応答がありません。Bluetooth接続と受信用プログラムを確認してください。"
        case .presetReceiver: "基板のプリセットを使うには、ESP32-LEDPROの受信用プログラムを更新してください。"
        case .presetList: "基板のプリセット一覧を正しく読み取れませんでした。"
        case .presetSlot: "プリセットの番号が正しくありません。"
        case .presetName: "プリセットの名前は48バイト以内にしてください。"
        case .animationReceiver: "動画と点滅の書き込みには、ESP32-LEDPROの受信用プログラムを更新してください。"
        case .fastAnimationReceiver: "50 ms未満のフレームを送るには、ESP32-LEDPROの受信用プログラムを更新してください。"
        case .mirrorReceiver: "画面ミラーリングには、対応版のESP32ファームウェアが必要です。"
        case .noScreenFrames: "共有した画面の映像を取得できませんでした。"
        case .noAcknowledgment: "書き込みの完了応答が届きませんでした。表示を確認してから再試行してください。"
        case .writeTimeout: "データの送信が時間内に完了しませんでした。"
        case .controller(let reply):
            switch reply.split(separator: " ").last {
            case "PANEL": "制御基板がLEDパネルを初期化できませんでした。"
            case "STORAGE": "制御基板で表示を保存できませんでした。"
            case "SLOT": "プリセットの番号が正しくありません。"
            case "EMPTY": "そのプリセットは空です。"
            case "BUSY": "別の接続から基板に転送中です。"
            case "LIVE": "画面ミラーリング中です。停止してから操作してください。"
            case "TIMEOUT": "制御基板への送信が時間内に完了しませんでした。"
            case "CHECKSUM": "受信内容にずれがありました。もう一度書き込んでください。"
            default: "制御基板が書き込みを受け付けませんでした。（\(reply)）"
            }
        case .system(let action, let code): "\(action)操作に失敗しました。（\(String(cString: strerror(code)))）"
        }
    }
}
