import Foundation
import CoreBluetooth
import Observation

/// 转台蓝牙指令的十六进制解析（"A5 01 5A" / "0x01,0x02" / "a5015a" 均可）。纯逻辑，单测覆盖。
enum HexCommand {
    static func parse(_ text: String) -> Data? {
        // 逐 token 校验（不能全局拼接：否则 "0x1 0x2" 两个半字节会被误拼成 0x12）
        let tokens = text
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
        guard !tokens.isEmpty else { return nil }
        var data = Data()
        for token in tokens {
            var hex = String(token)
            if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
            guard !hex.isEmpty, hex.count % 2 == 0 else { return nil }
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
                data.append(byte)
                index = next
            }
        }
        return data.isEmpty ? nil : data
    }
}

/// 常见转台主板的协议预设（UUID 组合）。指令字节因品牌而异，在设置页可改。
enum TurntablePreset: String, CaseIterable, Identifiable {
    /// 用户实机：「360 Controller_xxxx」底座（KT6368A / 新老 MWE 主板）——FFF0 服务，自动兼容 FFF1 与 FFF3
    case controller360
    /// 新版 360 Controller（仅写 FFF3）
    case controller360FFF3
    /// HM-10/BT05 系透传模块（大量国产转台用这个）
    case uartFFE0
    /// FFF0 系透传模块（写在 FFF2 的那一类）
    case uartFFF0
    /// Nordic UART Service
    case nordicUART
    /// 完全自定义 UUID
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .controller360: return "360 Controller（FFF0 / 自动 FFF1+FFF3）"
        case .controller360FFF3: return "360 Controller（FFF0 / 仅 FFF3）"
        case .uartFFE0: return "通用 FFE0（HM-10 系）"
        case .uartFFF0: return "通用 FFF0（写 FFF2）"
        case .nordicUART: return "Nordic UART"
        case .custom: return "自定义 UUID"
        }
    }

    var defaultServiceUUID: String {
        switch self {
        case .controller360, .controller360FFF3: return "FFF0"
        case .uartFFE0: return "FFE0"
        case .uartFFF0: return "FFF0"
        case .nordicUART: return "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
        case .custom: return ""
        }
    }

    var defaultWriteUUID: String {
        switch self {
        case .controller360: return "FFF1"
        case .controller360FFF3: return "FFF3"
        case .uartFFE0: return "FFE1"
        case .uartFFF0: return "FFF2"
        case .nordicUART: return "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
        case .custom: return ""
        }
    }
}

/// 转台配置（UserDefaults 持久化）。
struct TurntableConfig: Equatable {
    var preset: TurntablePreset = .controller360
    var customServiceUUID: String = ""
    var customWriteUUID: String = ""
    /// 启动/停止指令（十六进制文本）。仅「自定义/通用」预设用；360 Controller 走 MWE 12 字节帧。
    var startHex: String = "01"
    var stopHex: String = "00"
    /// 360 Controller（MWE 主板）参数：速度档位 1–8（越大越快）、方向（顺/逆时针）。
    var speedLevel: Int = 5
    var clockwise: Bool = true
    /// 倒数一开始就起转：录制开始时转台已匀速，成片第一帧就是稳定环绕（ChackTok 同款做法）。
    var spinAtCountdown: Bool = true
    var rememberedDeviceID: String?

    var serviceUUID: String {
        preset == .custom ? customServiceUUID : preset.defaultServiceUUID
    }
    var writeUUID: String {
        preset == .custom ? customWriteUUID : preset.defaultWriteUUID
    }
    /// 该预设是否用 MWE 12 字节帧协议（否则用 startHex/stopHex 原始字节）。
    var usesMWEFrame: Bool { preset == .controller360 || preset == .controller360FFF3 }

    private enum Key {
        static let preset = "booth360.turntable.preset"
        static let service = "booth360.turntable.serviceUUID"
        static let write = "booth360.turntable.writeUUID"
        static let start = "booth360.turntable.startHex"
        static let stop = "booth360.turntable.stopHex"
        static let speed = "booth360.turntable.speedLevel"
        static let clockwise = "booth360.turntable.clockwise"
        static let spinAtCountdown = "booth360.turntable.spinAtCountdown"
        static let device = "booth360.turntable.deviceID"
    }

    static func load() -> TurntableConfig {
        let defaults = UserDefaults.standard
        var config = TurntableConfig()
        if let raw = defaults.string(forKey: Key.preset),
           let preset = TurntablePreset(rawValue: raw) {
            config.preset = preset
        }
        config.customServiceUUID = defaults.string(forKey: Key.service) ?? ""
        config.customWriteUUID = defaults.string(forKey: Key.write) ?? ""
        config.startHex = defaults.string(forKey: Key.start) ?? "01"
        config.stopHex = defaults.string(forKey: Key.stop) ?? "00"
        if defaults.object(forKey: Key.speed) != nil {
            config.speedLevel = min(max(defaults.integer(forKey: Key.speed), 1), 8)
        }
        if defaults.object(forKey: Key.clockwise) != nil {
            config.clockwise = defaults.bool(forKey: Key.clockwise)
        }
        if defaults.object(forKey: Key.spinAtCountdown) != nil {
            config.spinAtCountdown = defaults.bool(forKey: Key.spinAtCountdown)
        }
        config.rememberedDeviceID = defaults.string(forKey: Key.device)
        return config
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(preset.rawValue, forKey: Key.preset)
        defaults.set(customServiceUUID, forKey: Key.service)
        defaults.set(customWriteUUID, forKey: Key.write)
        defaults.set(startHex, forKey: Key.start)
        defaults.set(stopHex, forKey: Key.stop)
        defaults.set(speedLevel, forKey: Key.speed)
        defaults.set(clockwise, forKey: Key.clockwise)
        defaults.set(spinAtCountdown, forKey: Key.spinAtCountdown)
        defaults.set(rememberedDeviceID, forKey: Key.device)
    }

    /// 硬件自停时长必须向上取整，避免在带小数的倒数或录制结束前停止。
    static func recordingTimeoutSeconds(recordingSeconds: Double, leadSeconds: Double) -> Int {
        Int((leadSeconds + recordingSeconds + 3).rounded(.up))
    }

    /// MWE 360 Controller 12 字节帧：AA CC [方向] [速度] 22 00 [时长s] 11 00 [校验] CC AA
    /// 校验 = 第 2…8 字节之和的低 8 位。方向 0x11 顺 / 0x22 逆 / 0x33 停；速度 0x11…0x88。
    static func mweFrame(switchByte: UInt8, speedLevel: Int, seconds: Int) -> Data {
        let speeds: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        let sp = speeds[min(max(speedLevel, 1), 8) - 1]
        let t = UInt8(min(max(seconds, 0), 60))
        var b: [UInt8] = [0xAA, 0xCC, switchByte, sp, 0x22, 0x00, t, 0x11, 0x00, 0, 0xCC, 0xAA]
        var sum = 0
        for i in 2...8 { sum += Int(b[i]) }
        b[9] = UInt8(sum & 0xFF)
        return Data(b)
    }
}

/// 360 转台蓝牙控制：扫描/连接/记住设备、发送启动停止指令、设备诊断。
/// 指令写入目标：优先按配置的 服务/特征 UUID 匹配；找不到就退而选第一个可写特征
/// （未知品牌也能先连上试指令）。
@Observable
@MainActor
final class TurntableService: NSObject {

    enum ConnectionState: Equatable {
        case bluetoothOff
        case unauthorized
        case idle
        case scanning
        case connecting
        case connected(String)

        var displayText: String {
            switch self {
            case .bluetoothOff: return "蓝牙未开启"
            case .unauthorized: return "无蓝牙权限（请到系统设置允许）"
            case .idle: return "未连接"
            case .scanning: return "扫描中…"
            case .connecting: return "连接中…"
            case .connected(let name): return "已连接：\(name)"
            }
        }
    }

    struct DiscoveredDevice: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    private(set) var state: ConnectionState = .idle
    private(set) var discovered: [DiscoveredDevice] = []
    /// 连接后设备的服务/特征清单（对未知品牌做协议侦察用）。
    private(set) var diagnostics: [String] = []
    private(set) var lastError: String?
    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var config = TurntableConfig.load()

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var writeCharacteristic: CBCharacteristic?
    /// 新款 360 Controller 同时暴露 FFF1 + FFF3 时，默认预设同时写入 FFF3 兼容新老主板。
    @ObservationIgnored private var secondaryWriteCharacteristic: CBCharacteristic?

    /// 首次使用（进入转台设置页/嘉宾模式需要时）才初始化蓝牙，避免一启动就弹权限框。
    func activate() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 扫描与连接

    func startScan() {
        activate()
        guard let central, central.state == .poweredOn else { return }
        discovered = []
        state = .scanning
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func stopScan() {
        central?.stopScan()
        if case .scanning = state { state = .idle }
    }

    func connect(deviceID: UUID) {
        guard let central else { return }
        central.stopScan()
        guard let target = central.retrievePeripherals(withIdentifiers: [deviceID]).first else {
            lastError = "找不到该设备，请重新扫描"
            return
        }
        state = .connecting
        peripheral = target
        target.delegate = self
        central.connect(target, options: nil)
    }

    func disconnectAndForget() {
        if let peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        writeCharacteristic = nil
        secondaryWriteCharacteristic = nil
        config.rememberedDeviceID = nil
        config.save()
        state = .idle
        diagnostics = []
    }

    /// 启动时/进嘉宾模式时尝试重连记住的设备。
    func reconnectRememberedIfNeeded() {
        activate()
        guard !isConnected,
              let idText = config.rememberedDeviceID,
              let id = UUID(uuidString: idText),
              let central, central.state == .poweredOn else { return }
        connect(deviceID: id)
    }

    // MARK: - 指令

    /// 开始旋转（测试/通用入口，用手动档位）。seconds 为帧内自动停止时长（兜底）。
    func sendStart(seconds: Int = 60) {
        startSpin(level: config.speedLevel, seconds: seconds)
    }

    /// 拍摄起转：leadSeconds 是提前量（倒数秒数），recordingSeconds 是录制时长。
    /// 帧内自停只支持整秒：提前量 + 录制 + 3 秒兜底后向上取整，录完仍显式发停止。
    func startSpin(recordingSeconds: Double, leadSeconds: Double) {
        let timeout = TurntableConfig.recordingTimeoutSeconds(recordingSeconds: recordingSeconds,
                                                             leadSeconds: leadSeconds)
        startSpin(level: config.speedLevel, seconds: timeout)
    }

    private func startSpin(level: Int, seconds: Int) {
        if config.usesMWEFrame {
            let sw: UInt8 = config.clockwise ? 0x11 : 0x22
            sendData(TurntableConfig.mweFrame(switchByte: sw, speedLevel: level, seconds: seconds),
                     label: "启动(\(level)档)")
        } else {
            sendHex(config.startHex, label: "启动")
        }
    }


    func sendStop() {
        if config.usesMWEFrame {
            sendData(TurntableConfig.mweFrame(switchByte: 0x33, speedLevel: config.speedLevel,
                                              seconds: 0), label: "停止")
        } else {
            sendHex(config.stopHex, label: "停止")
        }
    }

    /// 测试：转 seconds 秒后自动停。
    func testSpin(seconds: Double = 3) {
        sendStart(seconds: Int(seconds))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.sendStop()
        }
    }

    private func sendHex(_ hex: String, label: String) {
        guard let data = HexCommand.parse(hex) else {
            lastError = "\(label)指令不是有效的十六进制：\(hex)"
            return
        }
        sendData(data, label: label)
    }

    private func sendData(_ data: Data, label: String) {
        guard let peripheral, let characteristic = writeCharacteristic else {
            lastError = "未连接转台或未找到可写特征"
            return
        }
        // 360 Controller 的 FFF1/FFF3 只支持无响应写；有 write 属性时才用带响应写
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: type)
        if let secondary = secondaryWriteCharacteristic, secondary.uuid != characteristic.uuid {
            let secType: CBCharacteristicWriteType =
                secondary.properties.contains(.write) ? .withResponse : .withoutResponse
            peripheral.writeValue(data, for: secondary, type: secType)
        }
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        AppLogger.ui.info("转台\(label, privacy: .public)指令已发送: \(hex, privacy: .public)")
    }

    /// 配置变化后重新在已发现的特征里挑写入目标。
    func reresolveCharacteristic() {
        guard let peripheral else { return }
        pickWriteCharacteristic(for: peripheral)
    }

    private func pickWriteCharacteristic(for peripheral: CBPeripheral) {
        let wantedService = config.serviceUUID.uppercased()
        let wantedChar = config.writeUUID.uppercased()
        var fallback: CBCharacteristic?
        var exact: CBCharacteristic?
        var fff3Char: CBCharacteristic?

        for service in peripheral.services ?? [] {
            for characteristic in service.characteristics ?? [] {
                let writable = characteristic.properties.contains(.write)
                    || characteristic.properties.contains(.writeWithoutResponse)
                guard writable else { continue }
                if fallback == nil { fallback = characteristic }
                if service.uuid.uuidString.uppercased() == wantedService,
                   characteristic.uuid.uuidString.uppercased() == wantedChar {
                    exact = characteristic
                }
                if service.uuid.uuidString.uppercased() == "FFF0",
                   characteristic.uuid.uuidString.uppercased() == "FFF3" {
                    fff3Char = characteristic
                }
            }
        }
        writeCharacteristic = exact ?? fallback
        secondaryWriteCharacteristic = (config.preset == .controller360 && fff3Char?.uuid != writeCharacteristic?.uuid)
            ? fff3Char : nil
        if let chosen = writeCharacteristic {
            let extra = secondaryWriteCharacteristic != nil ? " + FFF3" : ""
            diagnostics.append("→ 写入目标: \(chosen.service?.uuid.uuidString ?? "?")/\(chosen.uuid.uuidString)\(extra)\(exact == nil ? "（按第一个可写特征回退）" : "（精确匹配）")")
            // 之前某个无可写特征的服务可能已把错误挂上，找到目标后清掉
            if lastError == Self.noWritableMessage { lastError = nil }
        } else if pendingCharacteristicDiscoveries == 0 {
            // 只有所有服务的特征都侦察完仍没找到，才算真的没有（避免先到的服务误报）
            diagnostics.append("→ 未找到任何可写特征！")
            lastError = Self.noWritableMessage
        }
    }

    private static let noWritableMessage = "该设备没有可写特征，可能不是转台的控制模块"
    /// 还没返回特征列表的服务数；归零后才能断言“没有可写特征”。
    @ObservationIgnored private var pendingCharacteristicDiscoveries = 0
}

// MARK: - CoreBluetooth 代理（回调都在 main queue，assumeIsolated 转回 MainActor）

extension TurntableService: CBCentralManagerDelegate, CBPeripheralDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn:
                if case .connected = state { return }
                state = .idle
                reconnectRememberedIfNeeded()
            case .poweredOff:
                state = .bluetoothOff
            case .unauthorized:
                state = .unauthorized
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
        MainActor.assumeIsolated {
            let name = peripheral.name
                ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
                ?? "未知设备"
            let device = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
            if let index = discovered.firstIndex(where: { $0.id == device.id }) {
                discovered[index] = device
            } else {
                discovered.append(device)
                discovered.sort { $0.rssi > $1.rssi }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            state = .connected(peripheral.name ?? "转台")
            config.rememberedDeviceID = peripheral.identifier.uuidString
            config.save()
            diagnostics = ["已连接 \(peripheral.name ?? peripheral.identifier.uuidString)，正在侦察服务…"]
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            state = .idle
            lastError = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            writeCharacteristic = nil
            secondaryWriteCharacteristic = nil
            state = .idle
            if error != nil {
                lastError = "转台连接断开，将在下次进入嘉宾模式时自动重连"
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            let services = peripheral.services ?? []
            pendingCharacteristicDiscoveries = services.count
            for service in services {
                diagnostics.append("服务 \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            for characteristic in service.characteristics ?? [] {
                var props: [String] = []
                if characteristic.properties.contains(.write) { props.append("write") }
                if characteristic.properties.contains(.writeWithoutResponse) { props.append("writeNR") }
                if characteristic.properties.contains(.notify) {
                    props.append("notify")
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if characteristic.properties.contains(.read) { props.append("read") }
                diagnostics.append("  特征 \(characteristic.uuid.uuidString) [\(props.joined(separator: ","))]")
            }
            pendingCharacteristicDiscoveries = max(0, pendingCharacteristicDiscoveries - 1)
            pickWriteCharacteristic(for: peripheral)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let data = characteristic.value
        let uuid = characteristic.uuid.uuidString
        MainActor.assumeIsolated {
            guard let data, !data.isEmpty else { return }
            let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
            diagnostics.append("← 收到 \(uuid): \(hex)")
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let error {
                lastError = "指令写入失败：\(error.localizedDescription)"
            }
        }
    }
}
