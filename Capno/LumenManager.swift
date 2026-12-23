import Foundation
@preconcurrency import CoreBluetooth
import Observation
import os

enum WandConnectionState: Equatable {
    case idle
    case listening
    case scanning
    case connecting
    case connected
    case streaming
    case bluetoothOff
    case unauthorized
    case failed(String)

    var isReady: Bool { self == .connected || self == .streaming }

    var label: String {
        switch self {
        case .idle: return "Wand disconnected"
        case .listening: return "Listening for wand…"
        case .scanning: return "Scanning for Lumen…"
        case .connecting: return "Connecting to Lumen…"
        case .connected: return "Wand ready"
        case .streaming: return "Connected"
        case .bluetoothOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission needed"
        case .failed(let msg): return msg
        }
    }
}

/// Manages CoreBluetooth discovery, Wake-to-Connect auto-connection, command sequencing,
/// and 10 Hz telemetry streaming for the Lumen wand (`6E400001-521D-4CC7-9E02-998F7C95E710`).
@MainActor
@Observable
final class LumenManager: NSObject {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.capno", category: "LumenBLE")

    private(set) var state: WandConnectionState = .idle
    private(set) var wandName: String?
    private(set) var serialNumber: String?
    private(set) var firmwareVersion: String?
    private(set) var factoryConfig: String?
    private(set) var rssi: Int?

    var onFrame: ((LumenProtocol.Frame) -> Void)?
    var onMetadataUpdated: ((String?, String?, String?) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rxWriteChar: CBCharacteristic?
    private var txNotifyChar: CBCharacteristic?
    private var wantsStreamOnConnect = false
    private var passiveListen = false
    private var cueTasks: [Task<Void, Never>] = []
    private var sentReadyCue = false

    /// Silently listens for the wand ONLY if Bluetooth permission was already granted previously.
    /// Never pops a permission dialog on first launch.
    func startWakeToConnectIfAuthorized() {
        guard CBCentralManager.authorization == .allowedAlways else { return }
        guard state == .idle || state == .listening else { return }
        passiveListen = true
        wantsStreamOnConnect = false
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
            state = .listening
            return
        }
        if let c = central, c.state == .poweredOn {
            beginScan(c, passive: true)
        }
    }

    func stopWakeToConnect() {
        passiveListen = false
        if state == .listening {
            central?.stopScan()
            state = .idle
        }
    }

    func ensureScanning(autoStartStream: Bool = false) {
        passiveListen = false
        wantsStreamOnConnect = autoStartStream
        if state == .connected || state == .streaming {
            if autoStartStream && state != .streaming { startStream() }
            return
        }
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
            state = .scanning
            return
        }
        guard let central else { return }
        switch central.state {
        case .poweredOn:
            beginScan(central, passive: false)
        case .poweredOff:
            state = .bluetoothOff
        case .unauthorized:
            state = .unauthorized
        default:
            state = .scanning
        }
    }

    func disconnect() {
        passiveListen = false
        stopStream()
        central?.stopScan()
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        peripheral = nil
        rxWriteChar = nil
        txNotifyChar = nil
        state = .idle
    }

    func startStream() {
        guard let p = peripheral, let rx = rxWriteChar else {
            ensureScanning(autoStartStream: true)
            return
        }
        cancelCueTasks()
        sentReadyCue = false
        state = .streaming
        logger.info("Starting Lumen 10 Hz stream")

        write(.startStream, to: rx, on: p)
        cueTasks.append(Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self, let p = self.peripheral, let rx = self.rxWriteChar else { return }
            self.write(.factoryInfo, to: rx, on: p)

            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            self.write(.serial, to: rx, on: p)

            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            self.write(.firmware, to: rx, on: p)

            try? await Task.sleep(for: .milliseconds(2900))
            guard !Task.isCancelled else { return }
            self.write(.cueWarm, to: rx, on: p)
        })
    }

    func sendReadyCueIfNeeded() {
        guard !sentReadyCue, let p = peripheral, let rx = rxWriteChar else { return }
        sentReadyCue = true
        write(.cueReady, to: rx, on: p)
    }

    func stopStream() {
        cancelCueTasks()
        wantsStreamOnConnect = false
        guard let p = peripheral, let rx = rxWriteChar else {
            if state == .streaming { state = .connected }
            return
        }
        logger.info("Stopping Lumen stream")
        write(.stop, to: rx, on: p)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard let self, let p = self.peripheral, let rx = self.rxWriteChar else { return }
            self.write(.stop, to: rx, on: p)
        }
        if state == .streaming { state = .connected }
    }

    private func cancelCueTasks() {
        cueTasks.forEach { $0.cancel() }
        cueTasks.removeAll()
    }

    private func beginScan(_ central: CBCentralManager, passive: Bool) {
        cancelCueTasks()
        state = passive ? .listening : .scanning
        logger.info("BLE scan started (passive=\(passive))")
        central.scanForPeripherals(
            withServices: [LumenProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        if !passive {
            cueTasks.append(Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, self.state == .scanning else { return }
                self.central?.stopScan()
                self.state = .failed("Wand not found. Hold button 2 s.")
            })
        }
    }

    private func write(_ cmd: LumenProtocol.Command, to char: CBCharacteristic, on p: CBPeripheral) {
        let type: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(cmd.data, for: char, type: type)
    }
}

extension LumenManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let btState = central.state
        MainActor.assumeIsolated {
            switch btState {
            case .poweredOn:
                if let c = self.central {
                    if self.state == .scanning || self.wantsStreamOnConnect {
                        self.beginScan(c, passive: false)
                    } else if self.passiveListen {
                        self.beginScan(c, passive: true)
                    }
                }
            case .poweredOff:
                self.state = .bluetoothOff
            case .unauthorized:
                self.state = .unauthorized
            default:
                break
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Lumen"
        let rssiVal = RSSI.intValue
        nonisolated(unsafe) let discovered = peripheral
        MainActor.assumeIsolated {
            self.logger.info("Discovered \(name) RSSI=\(rssiVal)")
            self.cancelCueTasks()
            self.central?.stopScan()
            self.wandName = name
            self.rssi = rssiVal
            self.peripheral = discovered
            discovered.delegate = self
            self.state = .connecting
            self.central?.connect(discovered, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let pName = peripheral.name ?? "Lumen"
        MainActor.assumeIsolated {
            self.logger.info("Connected to \(pName)")
            self.peripheral?.discoverServices([LumenProtocol.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let rawErr = error?.localizedDescription ?? "unknown"
        MainActor.assumeIsolated {
            self.logger.error("BLE connect failed: \(rawErr)")
            self.state = .failed("Couldn't connect to wand. Hold button 2 s and try again.")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            self.cancelCueTasks()
            self.rxWriteChar = nil
            self.txNotifyChar = nil
            if self.passiveListen, let c = self.central, c.state == .poweredOn {
                self.beginScan(c, passive: true)
            } else {
                self.state = .idle
            }
        }
    }
}

extension LumenManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let errMsg = error?.localizedDescription
        MainActor.assumeIsolated {
            if let errMsg {
                self.logger.error("BLE service discovery failed: \(errMsg)")
                self.state = .failed("Wand connection interrupted. Try again.")
                return
            }
            for svc in self.peripheral?.services ?? [] where svc.uuid == LumenProtocol.serviceUUID {
                self.peripheral?.discoverCharacteristics([LumenProtocol.rxWriteUUID, LumenProtocol.txNotifyUUID], for: svc)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let errMsg = error?.localizedDescription
        nonisolated(unsafe) let svc = service
        MainActor.assumeIsolated {
            if let errMsg {
                self.logger.error("BLE characteristic discovery failed: \(errMsg)")
                self.state = .failed("Wand connection interrupted. Try again.")
                return
            }
            for char in svc.characteristics ?? [] {
                if char.uuid == LumenProtocol.rxWriteUUID {
                    self.rxWriteChar = char
                } else if char.uuid == LumenProtocol.txNotifyUUID {
                    self.txNotifyChar = char
                    self.peripheral?.setNotifyValue(true, for: char)
                }
            }
            if self.rxWriteChar != nil && self.txNotifyChar != nil {
                self.state = .connected
                if self.wantsStreamOnConnect {
                    self.startStream()
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let packet = LumenProtocol.parse(data)
        MainActor.assumeIsolated {
            switch packet {
            case .telemetry(let frame):
                self.onFrame?(frame)
            case .firmware(let fw):
                self.firmwareVersion = fw
                self.onMetadataUpdated?(self.wandName, self.serialNumber, self.firmwareVersion)
            case .serial(let sn):
                self.serialNumber = sn
                self.onMetadataUpdated?(self.wandName, self.serialNumber, self.firmwareVersion)
            case .factoryConfig(let cfg):
                self.factoryConfig = cfg
            case .unknown:
                break
            }
        }
    }
}
