// SPDX-FileCopyrightText: 2026 starsalwaysineyes
// SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception

import CoreBluetooth
import Foundation
import Network

private let psmID = CBUUID(string: "975D1973-6702-4102-8F56-37B6088CD3FC")
private let loopback: NWEndpoint.Host = "127.0.0.1"
private let chunkSize = 4096

private func discoveryName(_ service: CBUUID) -> String {
    String(service.uuidString.prefix(8))
}

private func log(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
}

private var onFailure: (@convention(c) (UnsafePointer<CChar>) -> Void)?

private func failTransport(_ reason: String) {
    if let onFailure {
        reason.withCString(onFailure)
    } else {
        log(reason)
        exit(EXIT_FAILURE)
    }
}

private func tcpParameters() -> NWParameters {
    let options = NWProtocolTCP.Options()
    options.noDelay = true
    let parameters = NWParameters(tls: nil, tcp: options)
    parameters.serviceClass = .interactiveVideo
    return parameters
}

// Bluetooth callbacks, network callbacks, and stream delegates all run on the main thread.
private final class Tunnel: NSObject, StreamDelegate {
    private let channel: CBL2CAPChannel
    private let inputStream: InputStream
    private let outputStream: OutputStream
    private let connection: NWConnection
    private let onClose: () -> Void
    private let batchSmallWrites: Bool
    private var pendingBluetoothWrite = Data()
    private var bluetoothWriteOffset = 0
    private var readBuffer = [UInt8](repeating: 0, count: chunkSize)
    private var receivingTCP = false
    private var sendingTCP = false
    private var tcpEnded = false
    private var bluetoothEnded = false
    private var tcpReady = false
    private var closed = false

    init?(channel: CBL2CAPChannel, connection: NWConnection, batchSmallWrites: Bool = false, onClose: @escaping () -> Void) {
        guard let input = channel.inputStream, let output = channel.outputStream else { return nil }
        self.channel = channel
        self.inputStream = input
        self.outputStream = output
        self.connection = connection
        self.batchSmallWrites = batchSmallWrites
        self.onClose = onClose
        super.init()
    }

    func start() {
        for stream: Stream in [inputStream, outputStream] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .default)
            stream.open()
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.tcpReady = true
                self.pumpToBluetooth()
                self.pumpToTCP()
            case .failed(let error), .waiting(let error):
                self.stop("Loopback TCP: \(error)")
            case .cancelled:
                self.stop("Loopback TCP cancelled")
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    func stop(_ reason: String) {
        guard !closed else { return }
        closed = true
        log(reason)
        connection.stateUpdateHandler = nil
        connection.cancel()
        for stream: Stream in [inputStream, outputStream] {
            stream.delegate = nil
            stream.remove(from: .main, forMode: .default)
            stream.close()
        }
        onClose()
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard !closed else { return }
        switch event {
        case .hasSpaceAvailable:
            pumpToBluetooth()
        case .hasBytesAvailable:
            pumpToTCP()
        case .errorOccurred:
            stop("Bluetooth stream error: \(String(describing: stream.streamError))")
        case .endEncountered where stream === inputStream:
            bluetoothEnded = true
            pumpToTCP()
        case .endEncountered:
            stop("Bluetooth output closed")
        default:
            break
        }
    }

    private func pumpToBluetooth() {
        guard !closed, tcpReady else { return }
        let output = outputStream
        while bluetoothWriteOffset < pendingBluetoothWrite.count {
            guard output.hasSpaceAvailable else { return }
            let count = pendingBluetoothWrite.withUnsafeBytes { bytes in
                let start = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return output.write(start + bluetoothWriteOffset, maxLength: bytes.count - bluetoothWriteOffset)
            }
            guard count >= 0 else {
                stop("Bluetooth write failed: \(String(describing: output.streamError))")
                return
            }
            guard count > 0 else { return }
            bluetoothWriteOffset += count
        }
        let shouldBatch = batchSmallWrites && (1..<256).contains(pendingBluetoothWrite.count)
        pendingBluetoothWrite.removeAll(keepingCapacity: true)
        bluetoothWriteOffset = 0
        if tcpEnded {
            stop("Loopback TCP reached EOF")
            return
        }
        guard !receivingTCP else { return }
        receivingTCP = true
        // Read the first event immediately. During a burst, let TCP combine the next
        // few small TLS records into a single L2CAP write. Never discard stream bytes.
        if shouldBatch {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(12)) { [weak self] in
                self?.receiveTCP()
            }
        } else {
            receiveTCP()
        }
    }

    private func receiveTCP() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: chunkSize) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            self.receivingTCP = false
            if let error {
                self.stop("Loopback TCP read failed: \(error)")
                return
            }
            if let data {
                self.pendingBluetoothWrite.removeAll(keepingCapacity: true)
                self.pendingBluetoothWrite.append(data)
            } else {
                self.pendingBluetoothWrite.removeAll(keepingCapacity: true)
            }
            self.tcpEnded = complete
            self.pumpToBluetooth()
        }
    }

    private func pumpToTCP() {
        guard !closed, tcpReady, !sendingTCP else { return }
        let input = inputStream
        guard input.hasBytesAvailable else {
            if bluetoothEnded { stop("Bluetooth input reached EOF") }
            return
        }
        let count = input.read(&readBuffer, maxLength: chunkSize)
        guard count > 0 else {
            stop(count == 0 ? "Bluetooth input reached EOF" : "Bluetooth read failed: \(String(describing: input.streamError))")
            return
        }
        sendingTCP = true
        connection.send(content: Data(readBuffer.prefix(count)), completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.sendingTCP = false
            if let error {
                self.stop("Loopback TCP write failed: \(error)")
            } else {
                self.pumpToTCP()
            }
        })
    }
}

private final class Server: NSObject, CBPeripheralManagerDelegate {
    private let serviceID: CBUUID
    private let targetPort: NWEndpoint.Port
    private let deskflowMode: Bool
    private let batchSmallWrites: Bool
    private var manager: CBPeripheralManager!
    private var tunnel: Tunnel?

    init(serviceID: CBUUID, targetPort: NWEndpoint.Port, deskflowMode: Bool, batchSmallWrites: Bool) {
        self.serviceID = serviceID
        self.targetPort = targetPort
        self.deskflowMode = deskflowMode
        self.batchSmallWrites = batchSmallWrites
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("Bluetooth peripheral state: \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn {
            peripheral.removeAllServices()
            peripheral.publishL2CAPChannel(withEncryption: true)
        } else {
            tunnel?.stop("Bluetooth unavailable")
            if peripheral.state == .unauthorized {
                log("Allow Bluetooth access in System Settings > Privacy & Security > Bluetooth.")
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        if let error {
            failTransport("Cannot publish an encrypted L2CAP channel: \(error)")
            return
        }
        let service = CBMutableService(type: serviceID, primary: true)
        let psmValue = Data([UInt8(psm >> 8), UInt8(truncatingIfNeeded: psm)])
        service.characteristics = [
            CBMutableCharacteristic(type: psmID, properties: .read, value: psmValue,
                                    permissions: [.readable, .readEncryptionRequired])
        ]
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            failTransport("Cannot publish the Bluetooth discovery service: \(error)")
            return
        }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceID],
            CBAdvertisementDataLocalNameKey: discoveryName(serviceID),
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            failTransport("Cannot advertise the Bluetooth discovery service: \(error)")
        } else {
            log("Advertising \(serviceID) for loopback TCP port \(targetPort.rawValue)")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel, error == nil else {
            log("Incoming L2CAP open failed: \(String(describing: error))")
            return
        }
        guard tunnel == nil else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        if deskflowMode, let central = channel.peer as? CBCentral {
            peripheral.setDesiredConnectionLatency(.low, for: central)
        }
        log("Accepted encrypted L2CAP channel (lowLatency=\(deskflowMode), batchSmallWrites=\(batchSmallWrites))")
        let connection = NWConnection(host: loopback, port: targetPort, using: tcpParameters())
        guard let created = Tunnel(channel: channel, connection: connection, batchSmallWrites: batchSmallWrites, onClose: { [weak self] in
            self?.tunnel = nil
        }) else {
            connection.cancel()
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        tunnel = created
        created.start()
    }
}

private final class Client: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let serviceID: CBUUID
    private let listener: NWListener
    private let deskflowMode: Bool
    private var listenerStarted = false
    private var manager: CBCentralManager!
    private var peer: CBPeripheral?
    private var psm: CBL2CAPPSM?
    private var pending: NWConnection?
    private var deadline: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var tunnel: Tunnel?

    init(serviceID: CBUUID, listenPort: NWEndpoint.Port, deskflowMode: Bool) throws {
        self.serviceID = serviceID
        self.deskflowMode = deskflowMode
        let parameters = tcpParameters()
        parameters.requiredLocalEndpoint = .hostPort(host: loopback, port: listenPort)
        listener = try NWListener(using: parameters)
        super.init()
        manager = CBCentralManager(delegate: self, queue: .main)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                log("Listening on 127.0.0.1:\(listenPort.rawValue)")
            case .failed(let error):
                failTransport("Cannot listen on loopback: \(error)")
            default:
                break
            }
        }
        if !deskflowMode { startListener() }
    }

    private func startListener() {
        guard !listenerStarted else { return }
        listenerStarted = true
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        guard pending == nil, tunnel == nil, !deskflowMode || psm != nil else {
            connection.cancel()
            return
        }
        if !deskflowMode && [.poweredOff, .unauthorized, .unsupported].contains(manager.state) {
            connection.cancel()
            return
        }
        pending = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.pending === connection else { return }
            switch state {
            case .cancelled, .failed:
                self.pending = nil
                connection.stateUpdateHandler = nil
                if !self.deskflowMode {
                    self.deadline?.cancel()
                    self.deadline = nil
                    if self.manager.state == .poweredOn && self.manager.isScanning {
                        self.manager.stopScan()
                    }
                }
            default:
                break
            }
        }
        if psm != nil {
            openChannel()
        } else {
            scanWhenReady()
        }
    }

    private func armDeadline(seconds: Int) {
        deadline?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.reset("Bluetooth connection or pairing timed out") }
        deadline = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
    }

    private func scanWhenReady() {
        guard deskflowMode || pending != nil, peer == nil, manager.state == .poweredOn, !manager.isScanning else { return }
        retry?.cancel()
        retry = nil
        armDeadline(seconds: 35)
        log("Scanning for Bluetooth service \(serviceID)")
        manager.scanForPeripherals(withServices: nil)
    }

    private func reset(_ reason: String) {
        log(reason)
        retry?.cancel()
        retry = nil
        psm = nil
        if manager.state == .poweredOn && manager.isScanning { manager.stopScan() }
        deadline?.cancel()
        deadline = nil
        pending?.cancel()
        pending = nil
        if let peer {
            self.peer = nil
            peer.delegate = nil
            if manager.state == .poweredOn { manager.cancelPeripheralConnection(peer) }
        }
        if deskflowMode && manager.state == .poweredOn {
            let task = DispatchWorkItem { [weak self] in self?.scanWhenReady() }
            retry = task
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: task)
        }
    }

    private func dropPeer(_ reason: String) {
        psm = nil
        if let tunnel { tunnel.stop(reason) } else { reset(reason) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("Bluetooth central state: \(central.state.rawValue)")
        if central.state == .poweredOn {
            scanWhenReady()
        } else {
            dropPeer("Bluetooth unavailable")
            if central.state == .unauthorized {
                log("Allow Bluetooth access in System Settings > Privacy & Security > Bluetooth.")
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard deskflowMode || pending != nil, peer == nil, central.isScanning else { return }
        let advertisedServices = [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey]
            .flatMap { advertisementData[$0] as? [CBUUID] ?? [] }
        let exactService = advertisedServices.contains(serviceID)
        let matchingName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) == discoveryName(serviceID)
        guard exactService || matchingName else { return }
        log("Found Bluetooth advertisement (RSSI \(rssi) dBm)")
        central.stopScan()
        peer = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peer === peripheral else { return }
        log("Connected over Bluetooth, discovering service")
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peer === peripheral else { return }
        reset("Bluetooth connect failed: \(String(describing: error))")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peer === peripheral else { return }
        dropPeer("Bluetooth disconnected: \(String(describing: error))")
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peer === peripheral, invalidatedServices.contains(where: { $0.uuid == serviceID }) else { return }
        dropPeer("Bluetooth service changed")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peer === peripheral else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            reset("Bluetooth service discovery failed: \(String(describing: error))")
            return
        }
        peripheral.discoverCharacteristics([psmID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peer === peripheral else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == psmID }) else {
            reset("Bluetooth PSM characteristic missing: \(String(describing: error))")
            return
        }
        peripheral.readValue(for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer === peripheral, characteristic.uuid == psmID else { return }
        guard error == nil, let value = characteristic.value, value.count == 2 else {
            reset("Invalid Bluetooth PSM: \(String(describing: error))")
            return
        }
        let channelNumber = value.reduce(CBL2CAPPSM(0)) { ($0 << 8) | CBL2CAPPSM($1) }
        guard channelNumber != 0 else {
            reset("Bluetooth peer returned an invalid channel number")
            return
        }
        psm = channelNumber
        deadline?.cancel()
        deadline = nil
        // Deskflow allows two seconds for TCP and TLS. Finish Bluetooth discovery
        // before making the loopback listener available to a managed client.
        if deskflowMode {
            log("Bluetooth peer ready")
            startListener()
        }
        if pending != nil { openChannel() }
    }

    private func openChannel() {
        guard let peer, let psm else { return }
        armDeadline(seconds: 8)
        log("Opening L2CAP channel on PSM \(psm)")
        peer.openL2CAPChannel(psm)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard peer === peripheral, let connection = pending else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            return
        }
        guard error == nil, let channel else {
            reset("L2CAP open failed: \(String(describing: error))")
            return
        }
        log("Opened L2CAP channel")
        deadline?.cancel()
        deadline = nil
        pending = nil
        connection.stateUpdateHandler = nil
        guard let created = Tunnel(channel: channel, connection: connection, onClose: { [weak self] in
            guard let self else { return }
            self.tunnel = nil
            if self.deskflowMode, self.psm != nil, self.peer?.state == .connected {
                log("Bluetooth peer ready for reconnect")
            } else {
                self.reset("Bluetooth channel closed")
            }
        }) else {
            connection.cancel()
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        tunnel = created
        created.start()
    }
}

// The Qt core owns the main run loop for its entire lifetime. The standalone
// bridge uses the same transport with a Foundation run loop.
private var activeBridge: AnyObject?

private func startBluetoothInternal(_ server: Bool, _ service: String, _ portNumber: UInt16,
                                    _ deskflowMode: Bool, batchSmallWrites: Bool,
                                    _ failure: (@convention(c) (UnsafePointer<CChar>) -> Void)?) -> Bool {
    guard let uuid = UUID(uuidString: service),
          portNumber > 0, let port = NWEndpoint.Port(rawValue: portNumber), activeBridge == nil else {
        return false
    }
    onFailure = failure
    let id = CBUUID(string: uuid.uuidString)
    do {
        if server {
            activeBridge = Server(serviceID: id, targetPort: port, deskflowMode: deskflowMode,
                                  batchSmallWrites: batchSmallWrites)
        } else {
            activeBridge = try Client(serviceID: id, listenPort: port, deskflowMode: deskflowMode)
        }
        return true
    } catch {
        log("Cannot start Bluetooth transport: \(error)")
        return false
    }
}

public func startBluetoothBridge(_ server: Bool, _ service: String, _ portNumber: UInt16,
                                 _ deskflowMode: Bool, batchSmallWrites: Bool) -> Bool {
    startBluetoothInternal(server, service, portNumber, deskflowMode, batchSmallWrites: batchSmallWrites, nil)
}

@_cdecl("deskflowStartBluetooth")
public func startBluetooth(_ server: Bool, _ service: UnsafePointer<CChar>, _ portNumber: UInt16,
                           _ deskflowMode: Bool,
                           _ failure: (@convention(c) (UnsafePointer<CChar>) -> Void)? = nil) -> Bool {
    startBluetoothInternal(server, String(cString: service), portNumber, deskflowMode,
                           batchSmallWrites: deskflowMode, failure)
}
