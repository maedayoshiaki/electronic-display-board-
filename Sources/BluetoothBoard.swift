import CoreBluetooth
import Foundation
import Observation

@MainActor @Observable
final class BluetoothBoard: NSObject, BoardTransport,
                            @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    struct Device: Identifiable {
        let id: UUID
        let name: String
    }

    nonisolated let isBluetooth = true
    private static let serviceID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let receiveID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let notifyID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    private(set) var devices: [Device] = []
    private(set) var scanMessage: String?
    private(set) var connectedID: UUID?

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var scanRequested = false
    @ObservationIgnored private var scanTimer: Task<Void, Never>?
    @ObservationIgnored private var discovered: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var receive: CBCharacteristic?
    @ObservationIgnored private var notify: CBCharacteristic?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var failure: (any Error)?
    @ObservationIgnored private var awaitingWrite = false
    @ObservationIgnored private var replies = BoardReplyBuffer()
    @ObservationIgnored private var waiter: CheckedContinuation<Void, Never>?

    func startScanning() {
        stopScanning()
        devices = devices.filter { $0.id == connectedID }
        discovered = discovered.filter { $0.key == connectedID }
        scanRequested = true
        scanMessage = "Bluetoothを準備しています…"
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            // CoreBluetooth delegate callbacks on the main queue also update the picker.
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func stopScanning() {
        scanRequested = false
        scanTimer?.cancel()
        scanTimer = nil
        if central?.isScanning == true { central?.stopScan() }
    }

    func open(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await connect(id)
        } onCancel: {
            Task { @MainActor in self.signalUpdate() }
        }
    }

    private func connect(_ id: UUID) async throws {
        stopScanning()
        guard let central, central.state == .poweredOn, let device = discovered[id] else {
            throw BluetoothBoardError.unavailable
        }
        try Task.checkCancellation()

        if connectedID == id, !closing, failure == nil {
            replies = BoardReplyBuffer()
            return
        }

        disconnect()
        let disconnectDeadline = ContinuousClock.now + .seconds(12)
        while peripheral != nil, ContinuousClock.now < disconnectDeadline, !Task.isCancelled {
            await waitForUpdate(until: disconnectDeadline)
        }
        try Task.checkCancellation()
        guard peripheral == nil, central.state == .poweredOn else { throw BluetoothBoardError.connection }

        failure = nil
        replies = BoardReplyBuffer()
        peripheral = device
        device.delegate = self
        central.connect(device)
        let deadline = ContinuousClock.now + .seconds(12)
        do {
            while connectedID != id {
                try Task.checkCancellation()
                if let failure { throw failure }
                guard ContinuousClock.now < deadline else { throw BluetoothBoardError.connection }
                await waitForUpdate(until: deadline)
            }
            try Task.checkCancellation()
        } catch {
            disconnect()
            throw error
        }
    }

    func disconnect() {
        guard let peripheral, !closing else { return }
        connectedID = nil
        closing = true
        if central?.state == .poweredOn, peripheral.state != .disconnected {
            central?.cancelPeripheralConnection(peripheral)
        } else {
            endConnection(BluetoothBoardError.disconnected)
        }
    }

    func writePacket(_ data: Data) async throws {
        guard let peripheral, let receive, connectedID != nil else {
            throw failure ?? BluetoothBoardError.disconnected
        }
        let type: CBCharacteristicWriteType = receive.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        // Bound each write to both the negotiated ATT size and the firmware's streaming chunk size.
        let chunkSize = min(type == .withoutResponse ? 180 : 20, peripheral.maximumWriteValueLength(for: type))
        guard chunkSize > 0 else { throw BluetoothBoardError.service }
        let deadline = ContinuousClock.now + .seconds(20)
        for offset in stride(from: data.startIndex, to: data.endIndex, by: chunkSize) {
            while type == .withoutResponse && !peripheral.canSendWriteWithoutResponse {
                try checkTransfer(until: deadline)
                await waitForUpdate(until: deadline)
            }
            try checkTransfer(until: deadline)
            let chunk = data[offset..<min(offset + chunkSize, data.endIndex)]
            awaitingWrite = type == .withResponse
            peripheral.writeValue(chunk, for: receive, type: type)
            while awaitingWrite {
                try checkTransfer(until: deadline)
                await waitForUpdate(until: deadline)
            }
            try checkTransfer(until: deadline)
        }
    }

    func readReply(until deadline: ContinuousClock.Instant) async throws -> String? {
        while true {
            if let line = replies.popLine() { return line }
            if let failure { throw failure }
            guard connectedID != nil else { throw BluetoothBoardError.disconnected }
            guard ContinuousClock.now < deadline else { return nil }
            await waitForUpdate(until: deadline)
        }
    }

    private func checkTransfer(until deadline: ContinuousClock.Instant) throws {
        if let failure { throw failure }
        guard connectedID != nil else { throw BluetoothBoardError.disconnected }
        guard ContinuousClock.now < deadline else { throw LinkError.writeTimeout }
    }

    private func waitForUpdate(until deadline: ContinuousClock.Instant) async {
        guard ContinuousClock.now < deadline else { return }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            signalUpdate()
        }
        await withCheckedContinuation { waiter = $0 }
        timer.cancel()
    }

    private func signalUpdate() {
        let pending = waiter
        waiter = nil
        pending?.resume()
    }

    private func endConnection(_ error: any Error) {
        failure = error
        peripheral = nil
        receive = nil
        notify = nil
        connectedID = nil
        awaitingWrite = false
        closing = false
        signalUpdate()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            scanTimer?.cancel()
            scanTimer = nil
            if peripheral != nil { endConnection(BluetoothBoardError.disconnected) }
        }
        guard scanRequested else { return }
        switch central.state {
        case .poweredOn:
            guard !central.isScanning else { return }
            scanMessage = "掲示板を探しています…"
            central.scanForPeripherals(withServices: [Self.serviceID])
            scanTimer = Task {
                guard (try? await Task.sleep(for: .seconds(8))) != nil else { return }
                scanMessage = devices.isEmpty ? "掲示板が見つかりません。基板の電源とファームウェアを確認してください。" : nil
                stopScanning()
            }
        case .poweredOff:
            scanMessage = "MacのBluetoothをオンにしてください。"
        case .unauthorized:
            scanMessage = "システム設定の「プライバシーとセキュリティ」→「Bluetooth」で、このアプリを許可してください。"
        case .unsupported:
            scanMessage = "このMacではBluetooth Low Energyを使用できません。"
        case .unknown, .resetting:
            scanMessage = "Bluetoothを準備しています…"
        @unknown default:
            scanMessage = "Bluetoothを使用できません。"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanRequested, discovered[device.identifier] == nil else { return }
        discovered[device.identifier] = device
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? device.name
        devices.append(Device(id: device.identifier, name: name ?? "LED64-\(device.identifier.uuidString.prefix(8))"))
        devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        scanMessage = nil
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        guard device === peripheral, !closing else { return }
        device.discoverServices([Self.serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: (any Error)?) {
        guard device === peripheral else { return }
        endConnection(BluetoothBoardError.connection)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: (any Error)?) {
        guard device === peripheral else { return }
        endConnection(BluetoothBoardError.disconnected)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard device === peripheral, !closing else { return }
        guard error == nil, let service = device.services?.first(where: { $0.uuid == Self.serviceID }) else {
            failure = BluetoothBoardError.service
            signalUpdate()
            return
        }
        device.discoverCharacteristics([Self.receiveID, Self.notifyID], for: service)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard device === peripheral, !closing else { return }
        guard error == nil,
              let rx = service.characteristics?.first(where: { $0.uuid == Self.receiveID }),
              !rx.properties.intersection([.write, .writeWithoutResponse]).isEmpty,
              let tx = service.characteristics?.first(where: { $0.uuid == Self.notifyID }),
              tx.properties.contains(.notify) else {
            failure = BluetoothBoardError.service
            signalUpdate()
            return
        }
        receive = rx
        notify = tx
        device.setNotifyValue(true, for: tx)
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard device === peripheral, !closing, characteristic === notify else { return }
        if error == nil, characteristic.isNotifying {
            connectedID = device.identifier
        } else {
            failure = BluetoothBoardError.service
        }
        signalUpdate()
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard device === peripheral, !closing, characteristic === notify else { return }
        if error != nil {
            failure = BluetoothBoardError.disconnected
        } else if let bytes = characteristic.value {
            replies.append(bytes)
        }
        signalUpdate()
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard device === peripheral, !closing, characteristic === receive else { return }
        awaitingWrite = false
        if error != nil { failure = BluetoothBoardError.write }
        signalUpdate()
    }

    func peripheralIsReady(toSendWriteWithoutResponse device: CBPeripheral) {
        if device === peripheral, !closing { signalUpdate() }
    }
}

private enum BluetoothBoardError: LocalizedError {
    case unavailable, connection, disconnected, service, write

    var errorDescription: String? {
        switch self {
        case .unavailable: "Bluetoothの状態を確認し、掲示板を探し直してください。"
        case .connection: "Bluetoothで掲示板に接続できませんでした。基板の電源と距離を確認してください。"
        case .disconnected: "掲示板とのBluetooth接続が切れました。もう一度操作してください。"
        case .service: "この機器で掲示板のBluetooth受信機能を利用できませんでした。"
        case .write: "掲示板へのBluetooth送信に失敗しました。"
        }
    }
}
