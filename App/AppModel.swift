import Foundation
import SwiftUI
import CoreBluetooth
import Combine
import MiOSFlasherCore

/// Simple thread-safe cancellation flag shared with the worker thread.
final class CancelToken {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }
    func cancel() {
        lock.lock(); flag = true; lock.unlock()
    }
    func reset() {
        lock.lock(); flag = false; lock.unlock()
    }
}

enum FirmwareChoice: String, CaseIterable, Identifiable {
    case mios
    case stock
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mios: return "mios-tft \(AppModel.upstreamTag)（米系主题）"
        case .stock: return "原厂 2.5.15 回滚包"
        case .custom: return "本地自定义固件"
        }
    }

    var shortTitle: String {
        switch self {
        case .mios: return "米系 \(AppModel.upstreamTag)"
        case .stock: return "原厂回滚"
        case .custom: return "自定义"
        }
    }
}

struct FirmwareAsset {
    let resourceName: String
    let expectedSize: Int
    let expectedSha256: String
}

enum BuiltinTheme: String, CaseIterable, Identifiable {
    case xiaomi = "xiaomi_os"
    case eva = "eva_system01"
    case bmw = "bmw_id8"
    case ktm = "ktm_track_big"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .xiaomi: return "小米 HyperOS"
        case .eva: return "EVA 战术"
        case .bmw: return "BMW iDrive 8"
        case .ktm: return "KTM 赛道·大数字"
        }
    }

    var fileLabel: String { "\(title) (\(rawValue).ntm)" }
}

/// App 沙盒 Documents（含 Inbox）里可直接导入的文件。
struct LocalFile: Identifiable, Equatable {
    let path: String
    let url: URL
    let name: String
    let size: Int

    var id: String { path }
    var ext: String { url.pathExtension.lowercased() }
}

final class AppModel: ObservableObject {
    // MARK: BLE
    @Published var devices: [DiscoveredDevice] = []
    @Published var scanning = false
    @Published var showAllDevices = false
    @Published var bluetoothReady = false
    @Published var statusText = "未连接车辆"
    @Published var statusColor = Palette.muted
    @Published var identity: VehicleIdentity?
    @Published var tftVersionRaw: Int?
    @Published var disVersionRaw: Int?
    @Published var authenticated = false
    @Published var mtus = "-"
    @Published var busy = false
    @Published var savedKeyCount = 0

    // MARK: Wi-Fi
    @Published var wifiInfo: TftWifiInfo?
    @Published var tftIP = ""
    @Published var tftPort = "16868"
    @Published var wifiStatus = "Wi-Fi 通道状态: 待建立"
    @Published var wifiBusy = false

    // MARK: Firmware
    @Published var firmwareChoice: FirmwareChoice = AppModel.hasBundledMios ? .mios : .custom
    @Published var importedFirmwareName: String?
    @Published var importedFirmwareData: [UInt8]?
    @Published var flashStage = "状态: 待命"
    @Published var flashProgress: Double = 0
    @Published var flashStats = "进度: 0% | 速率: - | 剩余: -"
    @Published var flashing = false

    // MARK: Themes
    @Published var catalog: MthClient.Catalog?
    @Published var fsStat: MthClient.FsStat?
    @Published var fsDirPath = "/data"
    @Published var fsEntries: [MthClient.FsEntry] = []
    @Published var smartRange: MthClient.SmartRange?
    @Published var smartRangeBusy = false
    @Published var smartRangeAhInput = UserDefaults.standard.string(forKey: "last_smart_range_ah") ?? ""
    @Published var smartRangeStage = "智能续航状态: 未查询（点「刷新目录」读取当前配置与学习诊断）"
    @Published var themeStage = "主题传输状态: 待命"
    @Published var themeProgress: Double = 0
    @Published var themeBusy = false
    @Published var importedThemeName: String?
    @Published var importedThemeData: [UInt8]?

    // MARK: Log
    @Published var logs: [String] = []

    // MARK: Local import
    /// App 沙盒 Documents 里的 .bin / .ntm（免选择器直接导入用）。
    @Published var localFiles: [LocalFile] = []
    /// 导入结果提示：非 nil 时界面上弹窗，避免「点了没反应」看不出失败原因。
    @Published var notice: String?

    // MARK: internals
    private let session = VehicleSession()
    private let keyStore = PairingKeyStore()
    private var flashToken: CancelToken?

    static let miosAsset = FirmwareAsset(resourceName: "mios-tft",
                                         expectedSize: 4_165_157,
                                         expectedSha256: "d150fbf27ffccf94c002f0da34424456d1d4e997369b519f3092e631f6bf8eef")
    static let stockAsset = FirmwareAsset(resourceName: "Stock_TFT_2.5.15_FullAB_Rollback",
                                          expectedSize: 3_995_664,
                                          expectedSha256: "5e1ad2ce64c94f03183f2679c8ab5abc6c83dca2040d34332291b1be55db0a6a")
    static func bundledURL(_ name: String, _ ext: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }
    static var hasBundledMios: Bool { AppModel.bundledURL(miosAsset.resourceName, "bin") != nil }
    static var hasBundledStock: Bool { AppModel.bundledURL(stockAsset.resourceName, "bin") != nil }
    static func hasBundledTheme(_ theme: BuiltinTheme) -> Bool {
        AppModel.bundledURL(theme.rawValue, "ntm") != nil
    }
    static var availableBuiltinThemes: [BuiltinTheme] {
        BuiltinTheme.allCases.filter { AppModel.hasBundledTheme($0) }
    }
    static var hasBundledTheme: Bool { !availableBuiltinThemes.isEmpty }
    var availableFirmwareChoices: [FirmwareChoice] {
        FirmwareChoice.allCases.filter { choice in
            switch choice {
            case .mios: return AppModel.hasBundledMios
            case .stock: return AppModel.hasBundledStock
            case .custom: return true
            }
        }
    }
    /// 本地导入上限：TFT 整包 4 MB 量级，留足余量；主题受 MTH1 单包 1 MB 限制。
    static let maxFirmwareImportBytes = 16 * 1024 * 1024
    static let maxThemeImportBytes = 1_048_576

    init() {
        session.onLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        session.onStatus = { [weak self] message in
            Task { @MainActor in self?.statusText = message }
        }
        session.onDevices = { [weak self] list in
            Task { @MainActor in self?.devices = list }
        }
        session.onIdentity = { [weak self] identity in
            Task { @MainActor in self?.handleIdentity(identity) }
        }
        session.onAuthenticated = { [weak self] in
            Task { @MainActor in self?.handleAuthenticated() }
        }
        session.onDisconnected = { [weak self] reason in
            Task { @MainActor in self?.handleDisconnected(reason) }
        }
        session.onBluetoothState = { [weak self] state in
            Task { @MainActor in
                self?.bluetoothReady = (state == .poweredOn)
                self?.log("蓝牙状态: \(AppModel.describe(state))")
            }
        }
        session.start()
        savedKeyCount = keyStore.count()
        log("miosflasher iOS v\(AppModel.appVersion) 初始化完成（上游 \(AppModel.upstreamTag)）")
        log(AppModel.hasBundledMios
            ? "内置固件 #1: mios-tft.bin (\(AppModel.miosAsset.expectedSize) B)"
            : "未内置 mios-tft.bin，请从本地导入固件")
        log(AppModel.hasBundledStock
            ? "内置固件 #2: Stock_TFT_2.5.15_FullAB_Rollback.bin (\(AppModel.stockAsset.expectedSize) B)"
            : "未内置原厂回滚包，请从本地导入固件")
        if AppModel.availableBuiltinThemes.isEmpty {
            log("未内置主题包，请在「导入 .ntm」或 Documents 目录导入主题")
        } else {
            for theme in AppModel.availableBuiltinThemes {
                log("内置主题: \(theme.rawValue).ntm (\(theme.title))")
            }
        }
    }

    // MARK: - Logging

    func log(_ message: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logs.append("[\(stamp)] \(message)")
        if logs.count > 600 {
            logs.removeFirst(logs.count - 600)
        }
    }

    func clearLog() { logs.removeAll() }

    // MARK: - Local files

    /// 界面上显示的构建号，用来确认手机上装的是哪一版。
    var buildLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "build \(version)"
    }

    /// 界面上的 iOS 版本：直接读 Info.plist（project.yml 的 MARKETING_VERSION），避免再出现写死的旧版本号。
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// 同步的上游固件版本标记，界面与固件包文案统一引用这里。
    static let upstreamTag = "v1.7.1"

    /// 扫描 App 自己的 Documents（含 Inbox）目录，列出可直接导入的 .bin / .ntm。
    /// Info.plist 里 UIFileSharingEnabled = true，所以用户可以在
    /// 「文件 → 我的 iPhone → MIOS Flasher」里放文件，这条路不依赖系统选择器。
    func refreshLocalFiles() {
        let fm = FileManager.default
        var roots: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            roots.append(docs)
            let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
            if fm.fileExists(atPath: inbox.path) { roots.append(inbox) }
        }
        var found: [LocalFile] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items {
                let ext = url.pathExtension.lowercased()
                guard ext == "bin" || ext == "ntm" else { continue }
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                found.append(LocalFile(path: url.path,
                                       url: url,
                                       name: url.lastPathComponent,
                                       size: values.fileSize ?? 0))
            }
        }
        found.sort { $0.name.lowercased() < $1.name.lowercased() }
        localFiles = found
        log("本机文件目录已刷新: \(found.count) 个可用文件 (.bin/.ntm)")
    }

    func importLocalFile(_ file: LocalFile, asTheme: Bool) {
        if asTheme {
            pickThemeFile(url: file.url)
        } else {
            pickFirmwareFile(url: file.url)
        }
    }

    // MARK: - BLE actions

    func toggleScan() {
        if scanning {
            session.stopScan()
            scanning = false
            return
        }
        devices = []
        session.startScan()
        scanning = true
        statusText = "正在扫描附近九号车辆..."
        statusColor = Palette.blue
    }

    func connect(_ device: DiscoveredDevice) {
        guard !busy else { return }
        busy = true
        scanStop()
        statusText = "正在连接 \(device.name)..."
        statusColor = Palette.blue
        Task {
            do {
                try await session.connect(device)
            } catch {
                self.busy = false
                self.statusText = error.localizedDescription
                self.statusColor = Palette.red
                self.log("[ERR] \(error.localizedDescription)")
            }
        }
    }

    private func scanStop() {
        session.stopScan()
        scanning = false
    }

    func disconnect() {
        session.disconnect()
        authenticated = false
        identity = nil
        tftVersionRaw = nil
        busy = false
    }

    private func handleIdentity(_ identity: VehicleIdentity) {
        self.identity = identity
        busy = false
        if let saved = keyStore.load(identifier: identity.serial), identity.savedKeyOnVehicle {
            log("检测到本机已保存密钥，尝试自动认证...")
            Task {
                do {
                    try await session.login(identity: identity, key: saved)
                } catch {
                    keyStore.remove(identifier: identity.serial)
                    self.statusText = "已清除过期密钥，请直接点击「临时配对」并按车把键确认"
                    self.statusColor = Palette.amber
                    self.log("[ERR] 自动认证未通过: \(error.localizedDescription)")
                }
            }
        } else {
            statusText = "已识别车辆，请点击「临时配对」并按车把键确认"
            statusColor = Palette.amber
        }
    }

    func pair() {
        guard let identity = identity, !busy else { return }
        busy = true
        statusText = "正在临时配对，请准备按车把键..."
        statusColor = Palette.amber
        Task {
            do {
                let key = try await session.pair(identity: identity)
                self.keyStore.save(identifier: identity.serial, key: key)
                self.savedKeyCount = self.keyStore.count()
                self.log("临时配对成功，密钥已保存到钥匙串")
            } catch {
                self.busy = false
                self.statusText = "临时配对失败: \(error.localizedDescription)"
                self.statusColor = Palette.red
                self.log("[ERR] \(error.localizedDescription)")
            }
        }
    }

    private func handleAuthenticated() {
        authenticated = true
        busy = false
        statusText = "已认证连接 (Encryption2 就绪)"
        statusColor = Palette.green
        log("Encryption2 认证成功！正在探测 DIS 0x01 与 TFT 0x23 版本...")
        Task {
            let versions = await session.probeVersions()
            self.tftVersionRaw = versions.tft
            self.disVersionRaw = versions.dis
            if let tft = versions.tft {
                self.log("TFT (0x23) reg 0x01 = 0x\(AppModel.hex4(tft)) (\(NinebotVersion.format(tft)))")
            }
            if let dis = versions.dis {
                self.log("DIS (0x01) reg 0x1A = 0x\(AppModel.hex4(dis)) (\(NinebotVersion.format(dis)))")
            }
        }
    }

    private func handleDisconnected(_ reason: String) {
        authenticated = false
        identity = nil
        busy = false
        statusText = reason
        statusColor = Palette.muted
    }

    // MARK: - Wi-Fi

    func readWifiInfo() {
        guard authenticated, !wifiBusy else {
            log("[ERR] 请先完成蓝牙连接与认证")
            return
        }
        wifiBusy = true
        wifiStatus = "Wi-Fi 通道状态: 正在读取车机 Wi-Fi 参数..."
        Task {
            do {
                let info = try await session.readTftWifiInfo()
                self.wifiInfo = info
                self.tftIP = info.ip
                self.tftPort = String(info.otaPort)
                self.wifiStatus = "Wi-Fi 通道状态: 参数已读取，点「加入热点」连上车机 Wi-Fi，再点「测试连通」"
                self.log("[Wi-Fi 信息] SSID: \(info.ssid.isEmpty ? "(空)" : info.ssid) | 密码: \(info.password.isEmpty ? "(空)" : info.password) | IP: \(info.ip) | 端口: \(info.otaPort)")
            } catch {
                self.wifiStatus = "读取车机 Wi-Fi 信息失败: \(error.localizedDescription)"
                self.log("[ERR] \(error.localizedDescription)")
            }
            self.wifiBusy = false
        }
    }

    /// 一键加入车机热点并实测是否真的连上（系统 API 需要签名带 HotspotConfiguration entitlement，
    /// 失败时自动降级为「复制密码 + 打开无线局域网设置」）。
    func joinHotspot() {
        guard !wifiBusy else { return }
        guard let info = wifiInfo, !info.ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            wifiStatus = "Wi-Fi 通道状态: 还没有车机 SSID，请先点「通过蓝牙读取车机 Wi-Fi 参数」"
            log("[ERR] 未读到车机 SSID，无法加入热点")
            return
        }
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        let port = Int(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        wifiBusy = true
        wifiStatus = "Wi-Fi 通道状态: 正在请求加入车机热点 \(info.ssid) ..."
        log("[热点] 请求加入 SSID=\(info.ssid)，随后等待 Wi-Fi 关联并实测 \(host):\(port)")
        HotspotJoiner.onProgress = { [weak self] msg in
            self?.log("[热点] \(msg)")
            self?.wifiStatus = "Wi-Fi 通道状态: \(msg)"
        }
        HotspotJoiner.join(ssid: info.ssid, password: info.password, host: host, port: port) { [weak self] outcome in
            guard let self = self else { return }
            self.wifiBusy = false
            self.wifiStatus = "Wi-Fi 通道状态: \(outcome.message)"
            self.log(outcome.joined ? "[热点] \(outcome.message)" : "[WARN] [热点] \(outcome.message)")
        }
    }

    /// 打开本 App 的系统设置页，「本地网络」权限开关在那里。
    func openAppSettings() {
        HotspotJoiner.openAppSettings()
    }

    /// 直接跳到系统「无线局域网」设置页。
    func openWifiSettings() {
        HotspotJoiner.openWifiSettings()
    }

    func testWifiChannel() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        let port = UInt16(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        guard !host.isEmpty, !wifiBusy else { return }
        wifiBusy = true
        wifiStatus = "Wi-Fi 通道状态: 正在测试 TCP \(host):\(port) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            let started = Date()
            let link = TcpOtaLink(host: host, port: port)
            do {
                try link.open(timeout: 4.5)
                let rtt = Int(Date().timeIntervalSince(started) * 1000)
                link.close()
                DispatchQueue.main.async {
                    self.wifiBusy = false
                    self.wifiStatus = "Wi-Fi 通道已就绪: \(host):\(port) (延迟 \(rtt) ms) [可直接刷机]"
                    self.log("TCP \(host):\(port) 已连通，延迟 \(rtt) ms")
                }
            } catch {
                link.close()
                DispatchQueue.main.async {
                    self.wifiBusy = false
                    self.wifiStatus = "TCP 未连通 (\(error.localizedDescription))"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Firmware

    func pickFirmwareFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard !url.hasDirectoryPath else {
            let message = "选到的是文件夹，请选择 .bin 固件文件"
            log("[ERR] \(message)")
            notice = message
            return
        }
        do {
            let data = [UInt8](try Data(contentsOf: url))
            guard data.count <= AppModel.maxFirmwareImportBytes else {
                let message = "固件过大 (\(data.count) B)，上限 \(AppModel.maxFirmwareImportBytes) B"
                log("[ERR] \(message)")
                notice = message
                return
            }
            importedFirmwareData = data
            importedFirmwareName = url.lastPathComponent
            firmwareChoice = .custom
            if data.count >= 4, Array(data[0..<4]) == Array("D2X5".utf8) {
                let message = "已载入本地固件 \(url.lastPathComponent) (\(data.count) B)"
                log(message)
                notice = message
            } else {
                let message = "已载入 \(url.lastPathComponent) (\(data.count) B)，但不是明文 D2X5 包，刷写前请先点「校验固件包」"
                log(message)
                notice = message
            }
        } catch {
            let message = "读取固件失败: \(error.localizedDescription)"
            log("[ERR] \(message)")
            notice = message
        }
    }

    private func loadFirmware(_ choice: FirmwareChoice) throws -> (data: [UInt8], label: String) {
        switch choice {
        case .mios:
            let data = try loadBundled(AppModel.miosAsset)
            return (data, "米系 mios-tft \(AppModel.upstreamTag)")
        case .stock:
            let data = try loadBundled(AppModel.stockAsset)
            return (data, "原厂 2.5.15 回滚包")
        case .custom:
            guard let data = importedFirmwareData, let name = importedFirmwareName else {
                throw NinebotError.validation("请先选择本地固件文件")
            }
            return (data, name)
        }
    }

    private func loadBundled(_ asset: FirmwareAsset) throws -> [UInt8] {
        guard let url = AppModel.bundledURL(asset.resourceName, "bin") else {
            throw NinebotError.validation("内置固件 \(asset.resourceName).bin 缺失，请改用本地导入")
        }
        let data = [UInt8](try Data(contentsOf: url))
        guard data.count == asset.expectedSize else {
            throw NinebotError.validation("文件大小不匹配: \(data.count) != \(asset.expectedSize)")
        }
        let sha = Hex.encode(SHA256Hash.hash(data))
        guard sha.caseInsensitiveCompare(asset.expectedSha256) == .orderedSame else {
            throw NinebotError.validation("SHA-256 校验失败: \(sha)")
        }
        return data
    }

    /// Parses + fully validates the selected firmware package and dumps the
    /// partition table into the log, exactly like the Android 固件包生态链 check.
    func inspectFirmware() {
        let choice = firmwareChoice
        flashStage = "状态: 正在解析并校验固件包..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (data, label) = try self.loadFirmware(choice)
                let info = try FirmwareValidator.validate(data)
                let partitionLines = info.partitions.map { "\($0.name): \($0.size) B, md5=\(Hex.encode($0.md5))" }
                self.ui {
                    self.flashStage = "包信息: \(label) | 版本 \(info.versionLabel) | \(info.totalBytes) B"
                    self.log("固件包校验通过: \(label), fwVer=\(info.firmwareVersion), 总长 \(info.totalBytes) B")
                    for line in partitionLines { self.log("  · \(line)") }
                }
            } catch {
                self.ui {
                    self.flashStage = "固件包校验失败: \(error.localizedDescription)"
                    self.log("[ERR] 固件包校验失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func startFlash() {
        guard !busy, !flashing else {
            log("[ERR] 当前有任务正在进行中，请稍候")
            return
        }
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            flashStage = "状态: 请先读取车机 Wi-Fi 参数并填入 IP"
            return
        }
        let port = UInt16(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        let choice = firmwareChoice
        flashing = true
        flashProgress = 0
        flashStage = "状态: 正在校验固件包..."
        let token = CancelToken()
        flashToken = token
        log("开始刷机: \(choice.shortTitle) -> \(host):\(port)")

        DispatchQueue.global(qos: .userInitiated).async {
            let link = TcpOtaLink(host: host, port: port)
            do {
                let (data, label) = try self.loadFirmware(choice)
                let info = try FirmwareValidator.validate(data)
                self.ui {
                    self.log("固件校验通过: \(label) | \(info.versionLabel) | \(info.totalBytes) B | MD5 \(Hex.encode(Array(info.md5[0..<6])))")
                    self.flashStage = "状态: 正在连接车机 \(host):\(port) ..."
                }
                try link.open(timeout: 4.5)
                let session = TftOtaSession(link: link, firmware: data, packageInfo: info)
                try session.run(stage: { message in
                    self.ui {
                        self.flashStage = "状态: \(message)"
                        self.log(message)
                    }
                }, progress: { progress in
                    self.ui {
                        self.flashProgress = Double(progress.percent) / 100.0
                        let speed = Int(progress.bytesPerSecond / 1024.0)
                        let remaining = progress.totalPackets - progress.packetIndex
                        let rate = progress.bytesPerSecond > 0 ? Double(remaining) * 128.0 / progress.bytesPerSecond : 0
                        self.flashStats = "进度: \(progress.percent)% (\(progress.packetIndex)/\(progress.totalPackets)) | 速率: \(speed) KB/s | 剩余: \(String(format: "%.1f", rate)) s"
                    }
                }, isCancelled: { token.isCancelled })
                link.close()
                self.ui {
                    self.flashing = false
                    self.flashProgress = 1
                    self.flashStage = "状态: 刷机指令完成，等待仪表写入并重启（30-60 秒）"
                    self.log("刷机完成: \(label)")
                }
            } catch {
                link.close()
                self.ui {
                    self.flashing = false
                    self.flashStage = "状态: 刷机失败 - \(error.localizedDescription)"
                    self.log("[ERR] 刷机失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func cancelFlash() {
        flashToken?.cancel()
        log("已请求取消刷机（当前包发送完成后停止）")
    }

    // MARK: - Themes

    /// 打开主题通道：与 Android `ThemeUploadClient.openSession(ctx, host, false)` 一致 ——
    /// UDP 16869 优先、TCP 16869 兜底。旧版只走 TCP 且严格单帧校验，
    /// 目录/切换/上传中途只要车机插入一个非常规包就整体失败。
    private func openThemeChannel(host: String, probeTimeout: TimeInterval = 0.6) throws -> RpcChannel {
        let udp = UdpRpcChannel(host: host, attempts: 2)
        do {
            try udp.open(timeout: 2.0)
            _ = try MthClient(channel: udp).hello(timeout: probeTimeout)
            log("主题通道: UDP 16869 已连通")
            return udp
        } catch {
            udp.close()
            log("UDP 16869 不可用（\(error.localizedDescription)），改用 TCP 16869...")
        }
        let tcp = TcpRpcChannel(host: host)
        do {
            try tcp.open(timeout: 2.5)
            _ = try MthClient(channel: tcp).hello(timeout: 3.0)
            log("主题通道: TCP 16869 已连通")
            return tcp
        } catch {
            tcp.close()
            throw NinebotError.transport("连接车机 \(host):16869 失败（UDP/TCP 均无响应）。若刚刷完固件，请先在卡片 2 重新读取 Wi-Fi 参数并测试连通。")
        }
    }

    /// 每个会话都带 `channelFactory`：上传中途断链时重开通道并从已确认偏移续传，
    /// 而不是像旧版那样在 52.1% 处直接失败。
    private func makeThemeClient(host: String) throws -> MthClient {
        let client = MthClient(channel: try openThemeChannel(host: host))
        client.channelFactory = { [weak self] in
            guard let self else { throw NinebotError.transport("会话已结束，无法重连") }
            return try self.openThemeChannel(host: host)
        }
        return client
    }

    func refreshCatalog() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy else { return }
        themeBusy = true
        themeStage = "主题传输状态: 正在查询 /data/mios 目录..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let snapshot = try client.catalogWithFsStat()
                client.close()
                let catalog = snapshot.catalog
                self.ui {
                    self.themeBusy = false
                    self.catalog = catalog
                    self.fsStat = snapshot.fsStat
                    if let rng = snapshot.smartRange {
                        self.smartRange = rng
                        self.smartRangeStage = AppModel.smartRangeSummary(rng)
                    } else {
                        self.smartRange = nil
                        self.smartRangeStage = "智能续航状态: 当前车机固件暂不支持智能续航 v2 (0x40/0x41)，请先在卡片 ③ 刷入本版最新 mios-tft 固件"
                    }
                    let pending = catalog.slots.filter { $0.used && !$0.verified && $0.slot != MthClient.builtinSlot }
                    let pendingNote = pending.isEmpty ? "" : "，\(pending.count) 个槽位试跑未转正"
                    self.themeStage = "主题传输状态: 目录刷新完成 (seq=\(catalog.seq), 激活槽位 #\(catalog.activeSlot == MthClient.builtinSlot ? "内置" : String(catalog.activeSlot))\(pendingNote))"
                    self.log("目录刷新: 激活=\(catalog.activeSlot) seq=\(catalog.seq) 上限=\(catalog.maxThemeBytes) B")
                    if let stat = snapshot.fsStat {
                        self.log(String(format: "/data 容量: 已用 %.1f KB / 共 %.1f KB（MiOS %.1f KB、残留 %.1f KB）",
                                        Double(stat.usedBytes) / 1024, Double(stat.totalBytes) / 1024,
                                        Double(stat.miosBytes) / 1024, Double(stat.orphanBytes) / 1024))
                    }
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "主题查询失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - /data 容量与文件管理（v1.6.5 固件起新增 FS_STAT / FS_LIST / FS_DELETE）

    /// 一键回收 `/data` 里未被引用的旧主题文件与 `stage.tmp` 残留。
    func cleanOrphans() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy else { return }
        themeBusy = true
        themeStage = "正在回收 /data 残留文件..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let stat = try client.fsStat(cleanOrphans: true)
                let snapshot = try client.catalogWithFsStat()
                client.close()
                self.ui {
                    self.themeBusy = false
                    self.fsStat = snapshot.fsStat
                    if let stat {
                        self.themeStage = String(format: "残留清理完成: 回收 %.1f KB / ", Double(stat.reclaimedBytes) / 1024) + "\(stat.reclaimedFiles) 个文件"
                        self.log(String(format: "残留清理: 回收 %.1f KB", Double(stat.reclaimedBytes) / 1024) + "（\(stat.reclaimedFiles) 个文件）")
                    } else {
                        self.themeStage = "残留清理完成"
                    }
                    self.refreshFsDirIfVisible()
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "残留清理失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - 智能续航 v2（v1.7.1 固件新增 RANGE_GET(64) / RANGE_SET(65)）

    /// 单独查询智能续航状态（不重取整份目录）。
    func refreshSmartRange() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !smartRangeBusy else { return }
        smartRangeBusy = true
        smartRangeStage = "智能续航状态: 正在查询…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let rng = try client.smartRange()
                client.close()
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRange = rng
                    self.smartRangeStage = rng.map(AppModel.smartRangeSummary)
                        ?? "智能续航状态: 当前车机固件暂不支持智能续航 v2 (0x40/0x41)，请先在卡片 ③ 刷入本版最新 mios-tft 固件"
                    if let rng { self.log("智能续航: seq=\(rng.seq) 容量=\(AppModel.ahText(rng.capacityDah)) 状态=\(rng.state)") }
                }
            } catch {
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRangeStage = "智能续航查询失败: \(error.localizedDescription)"
                    self.log("[ERR] 智能续航查询失败: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 写入标称容量并启用；`capacityDah == 0` 表示关闭并恢复原厂续航。
    func applySmartRange(capacityDah: Int, resetLearning: Bool) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !smartRangeBusy else { return }
        guard capacityDah == 0 || (capacityDah >= MthClient.rangeCapacityMinDah && capacityDah <= MthClient.rangeCapacityMaxDah) else {
            notice = "电池容量需在 10.0 ~ 250.0 Ah 之间"
            return
        }
        smartRangeBusy = true
        let actionDesc: String = capacityDah == 0
            ? "关闭智能续航并恢复原厂续航"
            : String(format: "%@智能续航 (%@)", resetLearning ? "重置并启用" : "保存并启用", AppModel.ahText(capacityDah))
        smartRangeStage = "正在向车机写入智能续航配置: \(actionDesc) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let rng = try client.configureSmartRange(capacityDah: capacityDah, resetLearning: resetLearning)
                client.close()
                let savedAh = AppModel.ahText(capacityDah)
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRange = rng
                    self.smartRangeStage = AppModel.smartRangeSummary(rng)
                    if capacityDah == 0 {
                        self.notice = "已关闭智能续航，车机已恢复原厂续航显示"
                        self.log("[16869] 已关闭智能续航 (seq=\(rng.seq))")
                    } else {
                        self.smartRangeAhInput = savedAh
                        UserDefaults.standard.set(savedAh, forKey: "last_smart_range_ah")
                        self.notice = String(format: "智能续航已生效: %@ | 当前表显 %.1f km（预计满电 %.1f km）",
                                             savedAh, Double(rng.displayRangeDkm) / 10, Double(rng.fullRangeDkm) / 10)
                        self.log("[16869] 智能续航已生效: \(savedAh) seq=\(rng.seq)")
                    }
                }
            } catch {
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRangeStage = "智能续航配置失败: \(error.localizedDescription)"
                    self.notice = "配置失败: \(error.localizedDescription)"
                    self.log("[ERR] 智能续航配置失败: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 保存并启用（可选同时重置学习曲线），校验提示走 `notice`。
    func saveSmartRangeFromInput(resetLearning: Bool) {
        let text = smartRangeAhInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            notice = "请先输入电池额定容量 (单位 Ah，如 57 或 140)"
            return
        }
        guard let dah = parseSmartRangeAh(text) else {
            notice = "容量格式无效，请输入数字 (如 57 或 57.5)"
            return
        }
        guard dah >= MthClient.rangeCapacityMinDah && dah <= MthClient.rangeCapacityMaxDah else {
            notice = "电池容量范围需在 10.0 ~ 250.0 Ah 之间"
            return
        }
        applySmartRange(capacityDah: dah, resetLearning: resetLearning)
    }

    /// 只重置学习曲线：优先用车机回读的容量，其次用输入框里的值。
    func resetSmartRangeLearning() {
        let capDah: Int
        if let rng = smartRange, rng.isEnabled {
            capDah = rng.capacityDah
        } else if let parsed = parseSmartRangeAh(smartRangeAhInput) {
            capDah = parsed
        } else {
            notice = "请先点「查询状态」读取当前容量，或在输入框填入电池容量再重置学习数据"
            return
        }
        applySmartRange(capacityDah: capDah, resetLearning: true)
    }

    /// 关闭智能续航并恢复原厂续航显示。
    func disableSmartRange() {
        applySmartRange(capacityDah: 0, resetLearning: false)
    }

    /// 把「Ah 输入框」里的文本解析成 0.1 Ah 整数；失败返回 nil（界面提示由视图处理）。
    func parseSmartRangeAh(_ text: String) -> Int? {
        let trimmed = text.replacingOccurrences(of: "Ah", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return Int((value * 10).rounded())
    }

    static func ahText(_ deciAh: Int) -> String {
        String(format: "%.1f Ah", Double(deciAh) / 10)
    }

    static func smartRangeSummary(_ st: MthClient.SmartRange) -> String {
        let sensor: String
        if st.isLiveCurrOk {
            sensor = "BMS 实测总电流 (0x3E)"
        } else if st.isProxyPV {
            sensor = "功率÷实时总压 (P/V)"
        } else if st.isLiveVoltOk {
            sensor = "DIS 实时总压在线 (待骑行锁定电流源)"
        } else {
            sensor = "等待 DIS 实时电流/总压握手"
        }
        let temp = st.isTempValid
            ? String(format: "%d°C (低温权重 %d%%)", st.ambientTempC, st.coldWeightPct)
            : "未同步蓝牙天气 (ALL 综合通道)"
        guard st.isEnabled else {
            return String(format: "当前状态: 未启用 (使用原厂续航 %.1f km)\n采样通道: %@ | 环境温度: %@",
                          Double(st.stockRangeDkm) / 10, sensor, temp)
        }
        var stage = st.stateLabel
        if st.isCharging { stage += " · 充电中" }
        var lines = [String]()
        lines.append(String(format: "状态: 已启用 [%@] | 标称 %@ → 当前温区净可用 %@ (截止底线 %.2f%%)",
                            stage, ahText(st.capacityDah), ahText(st.cEffDah), Double(st.reservePctX4) * 0.25))
        lines.append(String(format: "预计满电: %.1f km | 当前智能续航: %.1f km (物理目标 %.1f km | 原厂 %.1f km)",
                            Double(st.fullRangeDkm) / 10, Double(st.displayRangeDkm) / 10,
                            Double(st.targetRangeDkm) / 10, Double(st.stockRangeDkm) / 10))
        lines.append(String(format: "采样源: %@ | 温度: %@", sensor, temp))
        lines.append(String(format: "学习成熟度: %.1f / 120.0 km | 累计智能续航里程: %u km (seq=%u)",
                            Double(st.learnedMaturityDkm) / 10, st.lifetimeKm, st.seq))
        return lines.joined(separator: "\n")
    }

    /// 只读浏览 `/data`（或子目录），同时刷新容量统计。
    func refreshFsDir(_ path: String = "/data") {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy else { return }
        themeBusy = true
        themeStage = "正在读取 \(path) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let entries = try client.listDirectory(path)
                let stat = try client.fsStat()
                client.close()
                self.ui {
                    self.themeBusy = false
                    self.fsDirPath = path
                    self.fsEntries = entries
                    self.fsStat = stat
                    self.themeStage = "\(path): \(entries.count) 项"
                    self.log("目录 \(path): \(entries.count) 项")
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "读取 \(path) 失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    /// 删除 `/data` 下的单个文件或空目录（使用中/系统文件由车机侧防呆拒绝）。
    func deleteFsEntry(_ entry: MthClient.FsEntry) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy else { return }
        themeBusy = true
        themeStage = "正在删除 \(entry.fullPath) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let freed = try client.deleteEntry(entry.fullPath)
                let entries = try client.listDirectory(self.fsDirPath)
                let stat = try client.fsStat()
                client.close()
                self.ui {
                    self.themeBusy = false
                    self.fsEntries = entries
                    self.fsStat = stat
                    self.themeStage = "已删除 \(entry.fullPath)，" + String(format: "回收 %.1f KB", Double(freed) / 1024)
                    self.log("删除 \(entry.fullPath): " + String(format: "回收 %.1f KB", Double(freed) / 1024))
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "删除 \(entry.fullPath) 失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    private func refreshFsDirIfVisible() {
        if !fsEntries.isEmpty || fsDirPath != "/data" {
            refreshFsDir(fsDirPath)
        }
    }

    func pickThemeFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard !url.hasDirectoryPath else {
            let message = "选到的是文件夹，请选择 .ntm 主题文件"
            log("[ERR] \(message)")
            notice = message
            return
        }
        do {
            let data = [UInt8](try Data(contentsOf: url))
            guard data.count <= AppModel.maxThemeImportBytes else {
                let message = "主题包过大 (\(data.count) B)，上限 \(AppModel.maxThemeImportBytes) B"
                log("[ERR] \(message)")
                notice = message
                return
            }
            importedThemeData = data
            importedThemeName = url.lastPathComponent
            if data.count >= 4, Array(data[0..<4]) == Array("NTM1".utf8) {
                let message = "已载入本地主题 \(url.lastPathComponent) (\(data.count) B)"
                log(message)
                notice = message
            } else {
                let message = "已载入 \(url.lastPathComponent) (\(data.count) B)，但不是 NTM1 主题包，无法上传"
                log(message)
                notice = message
            }
        } catch {
            let message = "读取主题失败: \(error.localizedDescription)"
            log("[ERR] \(message)")
            notice = message
        }
    }

    func uploadTheme(builtinTheme: BuiltinTheme? = nil) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy else { return }
        themeBusy = true
        themeProgress = 0
        themeStage = "正在准备主题包..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let data: [UInt8]
                let label: String
                if let theme = builtinTheme {
                    guard let url = AppModel.bundledURL(theme.rawValue, "ntm") else {
                        throw NinebotError.validation("内置 \(theme.title) 主题缺失，请改用本地主题导入")
                    }
                    data = [UInt8](try Data(contentsOf: url))
                    label = theme.fileLabel
                } else {
                    guard let data0 = self.importedThemeData, let name = self.importedThemeName else {
                        throw NinebotError.validation("请先选择本地 .ntm 主题包")
                    }
                    data = data0
                    label = name
                }
                let package = try NtmPackage.validate(data)
                self.ui { self.log("主题包校验通过: \(package.displayLabel) | \(package.totalBytes) B | CRC 0x\(String(format: "%08X", package.fullCrc32))") }
                let client = try self.makeThemeClient(host: host)
                let slot = try client.upload(package, data: data, autoActivate: true) { offset, total, message in
                    self.ui {
                        self.themeProgress = total > 0 ? Double(offset) / Double(total) : 0
                        self.themeStage = "\(message)"
                    }
                }
                let catalog = try client.catalog()
                let stat = try client.fsStat()
                client.close()
                let matched = catalog.slots.contains { $0.used && $0.slot == slot && $0.crc32 == package.fullCrc32 }
                self.ui {
                    self.themeBusy = false
                    self.themeProgress = 1
                    self.fsStat = stat
                    if catalog.activeSlot != slot || !matched {
                        self.themeStage = "上传后目录核验不一致 (激活 #\(catalog.activeSlot), 期望 #\(slot))"
                    } else {
                        self.themeStage = "主题切换成功: \(label) -> 槽位 #\(slot)"
                    }
                    self.catalog = catalog
                    self.log("主题上传完成: \(label) -> 槽位 #\(slot)")
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "主题上传失败: \(error.localizedDescription)"
                    self.log("[ERR] 主题上传失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func selectSlot(_ slot: Int) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy, let catalog = catalog else { return }
        let target = catalog.slots.first { $0.slot == slot }
        themeBusy = true
        themeStage = "正在切换主题 -> 槽位 #\(slot) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                let result = try client.select(slot: slot,
                                               expectedSeq: catalog.seq,
                                               expectedCrc: target?.crc32 ?? 0,
                                               enforceIdentity: true)
                client.close()
                self.ui {
                    self.themeBusy = false
                    if result.reconciled {
                        self.themeStage = "切换应答丢失，目录对账确认已生效: 槽位 #\(result.activeSlot)"
                    } else {
                        self.themeStage = result.activeSlot == slot
                            ? "主题切换成功: 槽位 #\(slot)"
                            : "切换未生效: 当前激活 #\(result.activeSlot)"
                    }
                    self.log("切换槽位 #\(slot) -> 激活 #\(result.activeSlot)\(result.reconciled ? "（目录对账）" : "")")
                    self.refreshCatalog()
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "切换失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    func deleteSlot(_ slot: Int) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !themeBusy, let catalog = catalog else { return }
        let target = catalog.slots.first { $0.slot == slot }
        themeBusy = true
        themeStage = "正在删除槽位 #\(slot) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                try client.delete(slot: slot,
                                  expectedSeq: catalog.seq,
                                  expectedCrc: target?.crc32 ?? 0,
                                  enforceIdentity: true)
                client.close()
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "已删除外部主题: 槽位 #\(slot)"
                    self.log("删除槽位 #\(slot)")
                    self.refreshCatalog()
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "删除失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    func clearSavedKeys() {
        keyStore.clearAll()
        savedKeyCount = keyStore.count()
        log("已清除本机保存的配对密钥")
    }

    // MARK: - helpers

    private func ui(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }

    var versionBanner: (text: String, color: Color) {
        guard let raw = tftVersionRaw else {
            return ("TFT 版本核验: 未读到版本寄存器（请在车机「关于本车」确认 TFT 为 2.5.15）", Palette.amber)
        }
        if raw == NinebotVersion.tft215Raw {
            return ("TFT 版本核验: \(NinebotVersion.format(raw)) (0x025F) [已匹配 2.5.15，可安全刷入完整 4 分区 A/B 包]", Palette.green)
        }
        return ("警告: 检测到 TFT 版本 \(NinebotVersion.format(raw))，非 2.5.15！请先在官方 App 升级后再刷入！", Palette.red)
    }

    var isNinebotTarget: Bool {
        identity != nil || authenticated
    }

    static func hex4(_ value: Int) -> String {
        let text = String(value & 0xFFFF, radix: 16, uppercase: true)
        return String(repeating: "0", count: Swift.max(0, 4 - text.count)) + text
    }

    static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "已开启"
        case .poweredOff: return "未开启"
        case .unauthorized: return "未授权"
        case .unsupported: return "不支持"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

struct Palette {
    static let background = Color(red: 0.05, green: 0.06, blue: 0.08)
    static let card = Color(red: 0.10, green: 0.11, blue: 0.14)
    static let stroke = Color(red: 0.18, green: 0.20, blue: 0.24)
    static let text = Color(white: 0.93)
    static let muted = Color(white: 0.55)
    static let blue = Color(red: 0.28, green: 0.60, blue: 1.0)
    static let green = Color(red: 0.30, green: 0.85, blue: 0.55)
    static let amber = Color(red: 1.0, green: 0.72, blue: 0.25)
    static let red = Color(red: 1.0, green: 0.36, blue: 0.36)
}
