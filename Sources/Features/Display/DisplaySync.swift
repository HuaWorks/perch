import Foundation
import Combine
import CoreBluetooth
import CryptoKit
import Security
import LocalAuthentication
import SwiftUI
import AppKit
import ImageIO
import SystemConfiguration

/// Mirrors quotas, today's tokens and the shortcut tools' state to an ESP32 desk display over Bluetooth LE.
///
/// The display advertises one GATT service. Messages are single-line JSON written to RX
/// (split by MTU) and answered on TX notifications:
///   {"cmd":"pair","code":"123456","name":"<computer>","device":"<id>"} -> {"pair":"ok","key":"<hex>"}
///     | {"pair":"fail","reason":"code"|"not_pairing"|"full"}
/// The display keeps a key for each of up to 4 computers; pairing again with the same device id
/// replaces this computer's key instead of taking another place.
///   {"cmd":"snap","seq":N,"body":"<snapshot>","sig":"<hex>"} -> {"ok":N} | {"ok":N,"need":["vscode"]} | {"err":"auth"}
/// sig = HMAC-SHA256(key, "\(seq)\n\(body)"), seq is a millisecond timestamp and must increase.
/// Over Bluetooth, answers also carry "host":"qitai-xxxxxx" and "ip":"a.b.c.d" while the display is on Wi-Fi.
/// We then connect to ip:7788 over TCP (or <host>.local:7788 when the IP does not answer), send the same lines there and let go of Bluetooth for other computers;
/// if the network fails we go back to Bluetooth and try the network again a minute later.
/// "need" lists tool icons the display does not have yet. Each is sent as a few messages to its 栖台 app:
///   {"cmd":"msg","app":"qitai","seq":N,"body":"<part>","sig":"<hex>"}, sig = HMAC-SHA256(key, "\(seq)\nqitai\n\(body)")
///   part = {"icon":"vscode","part":0,"parts":3,"data":"<base64>"}; the parts together are 48x48 straight RGBA.
/// Tapping a tool on the display sends an unsolicited TX line:
///   {"open":"Codex","nonce":N,"n":K,"sig":"<hex>"}, sig = HMAC-SHA256(key, "open\nN\nK\nCodex")
/// where N is one of our recent snap seqs and K a counter, so a recorded tap cannot be replayed.
/// The same protocol is implemented in windows/display_sync.py.
enum DisplayLink {
    static let service = CBUUID(string: "6E1F0001-5A8C-4D3A-9B1E-3C7A2F9D4B10")
    static let rx = CBUUID(string: "6E1F0002-5A8C-4D3A-9B1E-3C7A2F9D4B10")
    static let tx = CBUUID(string: "6E1F0003-5A8C-4D3A-9B1E-3C7A2F9D4B10")

    /// The display only has Latin fonts, so window labels are mapped to short English names.
    static func asciiLabel(_ label: String) -> String {
        var text = label
        for (zh, en) in [("5 小时", "5h"), ("每周", "Week"), ("每天", "Day"), ("每月", "Month"),
                         ("主额度", "Main"), ("次额度", "2nd")] {
            text = text.replacingOccurrences(of: zh, with: en)
        }
        text = String(text.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 ? Character($0) : " " })
        text = text.split(separator: " ").joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        if text.isEmpty { return "Quota" }
        return text.count > 6 ? String(text.split(separator: " ").last ?? "Quota") : text
    }

    static func balanceNote(_ total: String) -> String {
        "Balance " + total.replacingOccurrences(of: "US$", with: "USD ").replacingOccurrences(of: "¥", with: "CNY ")
    }

    static func signature(key: Data, seq: Int64, body: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data("\(seq)\n\(body)".utf8), using: SymmetricKey(data: key))
        return code.map { String(format: "%02x", $0) }.joined()
    }

    /// A message for one app on the display: the app id is signed too, so it cannot be redirected.
    static func appMessage(key: Data, seq: Int64, app: String, body: String) -> [String: Any] {
        ["cmd": "msg", "app": app, "seq": seq, "body": body, "sig": signature(key: key, seq: seq, body: "\(app)\n\(body)")]
    }

    /// Shown in the display's list of paired computers.
    static var computerName: String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac" }

    /// A random id kept for this computer, so pairing again replaces its key on the display.
    static func deviceID(_ defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: "displayDeviceID") { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: "displayDeviceID")
        return id
    }

    static let iconSize = 48
    static let iconPartBytes = 3072  // 3 parts per icon; each message stays well under the display's 8 KB line limit

    /// A tool icon as the display wants it: 48x48 straight (not premultiplied) RGBA, rows top to bottom.
    static func iconPixels(_ url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let size = iconSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard drawn else { return nil }
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[i + 3])
            guard alpha > 0, alpha < 255 else { continue }
            for c in 0..<3 { pixels[i + c] = UInt8(min(255, (Int(pixels[i + c]) * 255 + alpha / 2) / alpha)) }
        }
        return Data(pixels)
    }

    /// The parts of one icon, ready to sign: {"icon":..,"part":..,"parts":..,"data":..}.
    static func iconParts(name: String, pixels: Data) -> [String] {
        let parts = (pixels.count + iconPartBytes - 1) / iconPartBytes
        return (0..<parts).compactMap { index in
            let chunk = pixels.subdata(in: index * iconPartBytes..<min(pixels.count, (index + 1) * iconPartBytes))
            let part: [String: Any] = ["icon": name, "part": index, "parts": parts, "data": chunk.base64EncodedString()]
            // Base64 is full of "/": escaped twice (body, then message) one icon grew past the 8 KB line limit.
            guard let data = try? JSONSerialization.data(withJSONObject: part, options: .withoutEscapingSlashes) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    /// Checks the signature of an "open" request from the display.
    static func openIsSigned(key: Data, nonce: Int64, counter: Int64, name: String, sig: String) -> Bool {
        guard let mac = Data(hex: sig) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("open\n\(nonce)\n\(counter)\n\(name)".utf8),
                                                      using: SymmetricKey(data: key))
    }

    static func line(_ object: Any) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes) else { return nil }
        data.append(0x0A)
        return data
    }
}

extension ToolActivity {
    /// State names in the display's snapshot (see main/snapshot.hpp in the firmware).
    var wireName: String {
        switch self {
        case .closed: return "closed"
        case .running: return "running"
        case .processing: return "processing"
        case .waiting: return "waiting"
        }
    }
}

/// Pairing key storage in the login keychain, next to the provider API keys.
enum DisplayKey {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.dailytools.quotaboard.display",
        kSecAttrAccount as String: "pairing-key",
    ]

    enum ReadResult { case found(Data), missing, unavailable }

    // Existing pairing items live in the file-based login keychain. Its ACL
    // dialogs use the legacy interaction setting; restore it after this read.
    @MainActor static func load(interactive: Bool) -> ReadResult {
        var restoreInteraction = false
        if !interactive {
            var allowed = DarwinBoolean(false)
            guard SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess else { return .unavailable }
            if allowed.boolValue {
                guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return .unavailable }
                restoreInteraction = true
            }
        }
        defer { if restoreInteraction { SecKeychainSetUserInteractionAllowed(true) } }
        var query = item
        query[kSecReturnData as String] = true
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable }
        guard let data = result as? Data, let hex = String(data: data, encoding: .utf8),
              let key = Data(hex: hex), key.count == 32 else { return .missing }
        return .found(key)
    }

    // Keep writes in the same file-based keychain as existing pairing items.
    // kSecAttrAccessible is an attribute of the data protection keychain.
    static func save(_ hex: String) -> OSStatus {
        let value = [kSecValueData as String: Data(hex.utf8)]
        let updated = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        let entry = item.merging(value) { _, new in new }
        let added = SecItemAdd(entry as CFDictionary, nil)
        if added == errSecDuplicateItem {
            return SecItemUpdate(item as CFDictionary, value as CFDictionary)
        }
        return added
    }

    static func saveError(_ code: OSStatus) -> String {
        let reason: String
        switch code {
        case errSecUserCanceled: reason = "已取消钥匙串授权"
        case errSecAuthFailed, errSecInteractionNotAllowed:
            reason = "请先解锁登录钥匙串，并允许栖台 Perch 更新配对密钥"
        default: reason = SecCopyErrorMessageString(code, nil) as String? ?? "钥匙串写入失败"
        }
        return "屏幕已配对，密钥尚未保存。\(reason)（\(code)）。请在退出应用前点「恢复同步」重试。"
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

@MainActor final class DisplaySync: NSObject, ObservableObject {
    enum Status: Equatable {
        case off, bluetoothOff, unauthorized, needsPermission, keyUnavailable, unpaired, searching, connected, rejected
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var lastSync: Date?
    @Published private(set) var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "displaySyncEnabled") }
    }
    private var pairingKey: Data?
    private var pendingSave: (hex: String, error: OSStatus)?
    var paired: Bool { pairingKey != nil }
    var needsResume: Bool {
        pendingSave != nil || (enabled && [.needsPermission, .unauthorized, .unpaired, .keyUnavailable].contains(status))
    }

    private let board: Board
    private let defaults: UserDefaults
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var inbox = Data()
    private var reply: CheckedContinuation<[String: Any]?, Never>?
    private var busy = false
    private var pairing: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var timer: Timer?
    private var appTimer: Timer?
    private let activity = LocalSessionActivity()
    private var appStates: [Tool: ToolActivity] = [:]
    private var pendingPush = false
    private var recentSeqs: [Int64] = []          // nonces the display may use for "open" requests
    private var sendingIcons = false
    private var iconsSent: Set<String> = []       // icons the display took on this connection
    private var usedOpens: Set<String> = []       // "nonce:counter" already acted on
    private lazy var lan = DisplayLan { [weak self] event in self?.lanEvent(event) }
    private var lanRetry = Date.distantPast
    private var requestOnLan = false
    private var displayHost: String? { defaults.string(forKey: "displayHost") }
    private var displayIP: String? { defaults.string(forKey: "displayIP") }

    init(board: Board, defaults: UserDefaults = .standard) {
        self.board = board
        self.defaults = defaults
        enabled = defaults.bool(forKey: "displaySyncEnabled")
        super.init()
        // Push whenever the panel's data changes; coalesce bursts from several cards refreshing at once.
        board.$cards.map { _ in () }.merge(with: board.$usageReport.map { _ in () }, board.$shortcuts.map { _ in () })
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] in self?.push() }
            .store(in: &subscriptions)
        // While syncing, keep today's tokens fresh and send a heartbeat so the display does not show Offline.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.enabled else { return }
                self.board.refreshDailyUsage()
                self.push()
                self.tryLan()
            }
        }
        // The tools' state (running / working / waiting for a reply) changes quickly: check every 3 s
        // and push right away when it changes, so the display can alert when a tool needs a reply.
        appTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAppStates() }
        }
        if enabled { startSync(interactive: false) }
    }

    @discardableResult func startSync(interactive: Bool) -> Status {
        guard canUseBluetooth(interactive: interactive) else { return status }
        if let pendingSave {
            guard interactive else { return .keyUnavailable }
            guard persistPairingKey(pendingSave.hex) else { return .keyUnavailable }
        }
        if pairingKey == nil {
            switch DisplayKey.load(interactive: interactive) {
            case .found(let key): pairingKey = key
            case .missing: status = .unpaired; return status
            case .unavailable: status = .keyUnavailable; return status
            }
        }
        enabled = true
        updateConnection(interactive: interactive)
        if interactive { lanRetry = .distantPast }
        tryLan()
        if interactive { board.refreshDailyUsage() }
        return status
    }

    func stopSync() {
        enabled = false
        pairing = nil
        pairingKey = nil
        pendingSave = nil
        lastSync = nil
        pendingPush = false
        recentSeqs.removeAll()
        usedOpens.removeAll()
        lan.close()
        updateConnection()
    }

    private var checkingApps = false

    private func refreshAppStates() {
        guard enabled, status == .connected, !checkingApps else { return }
        checkingApps = true
        var launched: [Tool: Date] = [:]
        for tool in board.shortcuts {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: tool.bundleID)
                .first(where: { !$0.isTerminated }) {
                launched[tool] = app.launchDate ?? .distantPast
            }
        }
        Task {
            let states = await activity.snapshot(launched: launched)
            checkingApps = false
            let shown = states.filter { board.shortcuts.contains($0.key) }
            if shown != appStates {
                appStates = shown
                push()
            }
        }
    }

    var statusText: String {
        if let pendingSave { return DisplayKey.saveError(pendingSave.error) }
        switch status {
        case .off: return "未开启"
        case .needsPermission: return "同步已暂停，点「恢复同步」授权蓝牙"
        case .keyUnavailable: return enabled ? "配对密钥暂不可读，点「恢复同步」授权" : "配对密钥暂不可读，请解锁钥匙串后开启同步"
        case .unpaired: return "尚未配对屏幕"
        case .bluetoothOff: return "蓝牙已关闭"
        case .unauthorized: return "没有蓝牙权限，请在系统设置 › 隐私与安全性 › 蓝牙中允许"
        case .searching: return "正在寻找屏幕…"
        case .rejected: return "配对已失效，请重新配对屏幕"
        case .connected:
            guard paired else { return "已连接，尚未配对" }
            return (lan.ready ? "已通过 Wi-Fi 连接" : "已通过蓝牙连接") + (lastSync.map { " · " + $0.formatted(date: .omitted, time: .shortened) + " 已同步" } ?? "")
        }
    }

    // MARK: Pairing

    // Pairing rotates the key on the board. Keep the new key in memory if the
    // login keychain refuses the write so an explicit retry uses that same key.
    private func persistPairingKey(_ hex: String) -> Bool {
        let result = DisplayKey.save(hex)
        guard result == errSecSuccess else {
            pairingKey = nil
            pendingSave = (hex, result)
            status = .keyUnavailable
            return false
        }
        pendingSave = nil
        pairingKey = Data(hex: hex)
        return true
    }

    /// Pairs with the display showing `code`. Returns nil on success, otherwise a message for the user.
    func pair(code: String) async -> String? {
        let code = code.filter(\.isNumber)
        guard code.count == 6 else { return "请输入屏幕上的 6 位数字配对码" }
        guard pairing == nil else { return "已有配对正在进行" }
        let attempt = UUID()
        pairing = attempt
        defer {
            if pairing == attempt {
                pairing = nil
                updateConnection()
                push()
            }
        }
        updateConnection(interactive: true)
        // Wait up to 15 s for the display to be found and connected.
        var waited = 0
        while rx == nil || !(status == .connected || status == .rejected), waited < 30 {
            guard pairing == attempt else { return "配对已取消" }
            if status == .bluetoothOff { return "蓝牙已关闭，请先打开蓝牙" }
            if status == .unauthorized { return "没有蓝牙权限，请在系统设置 › 隐私与安全性 › 蓝牙中允许" }
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 1
        }
        guard pairing == attempt else { return "配对已取消" }
        guard rx != nil else { return "没有找到屏幕。请确认屏幕通电、在电脑旁边，并且正显示配对码" }
        guard let answer = await request(["cmd": "pair", "code": code, "name": DisplayLink.computerName,
                                           "device": DisplayLink.deviceID(defaults)]) else { return "屏幕没有响应，请重试" }
        guard pairing == attempt else { return "配对已取消" }
        if answer["pair"] as? String == "ok", let key = answer["key"] as? String, let data = Data(hex: key), data.count == 32 {
            recentSeqs.removeAll()
            usedOpens.removeAll()
            guard persistPairingKey(key) else { return statusText }
            status = .connected
            enabled = true
            board.refreshDailyUsage()
            return nil
        }
        if answer["reason"] as? String == "full" { return "屏幕已经配对了 4 台电脑。请先在屏幕的设置页删掉一台，再重试" }
        if answer["reason"] as? String == "not_pairing" { return "屏幕不在配对模式。请在屏幕的设置页点「配对」，出现配对码后重试" }
        return "配对码不正确，请核对屏幕上的数字"
    }

    // MARK: Sending

    func push() {
        guard enabled, pairing == nil, status == .connected else { return }
        guard !busy, !sendingIcons else { pendingPush = true; return }  // Sent once the current request finishes.
        guard let key = pairingKey,
              let body = try? JSONSerialization.data(withJSONObject: snapshot()),
              let text = String(data: body, encoding: .utf8) else { return }
        let seq = Int64(Date().timeIntervalSince1970 * 1000)
        let message: [String: Any] = ["cmd": "snap", "seq": seq, "body": text,
                                      "sig": DisplayLink.signature(key: key, seq: seq, body: text)]
        rememberSeq(seq)
        Task {
            guard enabled, pairingKey == key else { return }
            let answer = await request(message)
            guard enabled, pairingKey == key else { return }
            if answer?["err"] as? String == "auth" { status = .rejected }
            else if answer?["ok"] != nil { lastSync = Date() }
            if let host = answer?["host"] as? String, DisplayLan.validHost(host) {
                let ip = (answer?["ip"] as? String).flatMap { DisplayLan.validIP($0) ? $0 : nil }
                if host != displayHost || ip != displayIP {
                    defaults.set(host, forKey: "displayHost")
                    defaults.set(ip, forKey: "displayIP")
                    lanRetry = .distantPast
                }
                tryLan()
            }
            if let need = answer?["need"] as? [String] { await sendIcons(need, key: key) }
            if pendingPush {
                pendingPush = false
                push()
            }
        }
    }

    /// Sends the tool icons the display asked for, one signed message per part.
    private func sendIcons(_ names: [String], key: Data) async {
        let known = Set(Tool.allCases.map(\.iconName))
        let wanted = names.filter { known.contains($0) && !iconsSent.contains($0) }
        guard !wanted.isEmpty else { return }
        sendingIcons = true
        defer { sendingIcons = false }
        for name in wanted {
            guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "ToolIcons"),
                  let pixels = DisplayLink.iconPixels(url) else { continue }
            for body in DisplayLink.iconParts(name: name, pixels: pixels) {
                guard enabled, pairingKey == key else { return }
                // seq must keep increasing even if two messages go out within one millisecond
                let seq = max(Int64(Date().timeIntervalSince1970 * 1000), (recentSeqs.last ?? 0) + 1)
                rememberSeq(seq)
                let answer = await request(DisplayLink.appMessage(key: key, seq: seq, app: "qitai", body: body))
                guard answer?["ok"] != nil else { return }  // Old firmware or a failure: the display asks again later.
            }
            iconsSent.insert(name)
        }
    }

    private func rememberSeq(_ seq: Int64) {
        recentSeqs.append(seq)
        if recentSeqs.count > 10 {
            let dropped = recentSeqs.removeFirst()
            usedOpens = usedOpens.filter { !$0.hasPrefix("\(dropped):") }
        }
    }

    /// The display asks to open or switch to one of the shortcut tools.
    private func handleOpen(_ request: [String: Any]) {
        guard let name = request["open"] as? String, let tool = Tool(rawValue: name),
              let nonce = (request["nonce"] as? NSNumber)?.int64Value,
              let counter = (request["n"] as? NSNumber)?.int64Value,
              let sig = request["sig"] as? String, let key = pairingKey,
              recentSeqs.contains(nonce), !usedOpens.contains("\(nonce):\(counter)"),
              DisplayLink.openIsSigned(key: key, nonce: nonce, counter: counter, name: name, sig: sig) else { return }
        usedOpens.insert("\(nonce):\(counter)")
        Task { try? await tool.bringForward() }
    }

    /// The display's data model: see main/snapshot.hpp in the firmware.
    func snapshot() -> [String: Any] {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        var result: [String: Any] = ["v": 1, "updated": clock.string(from: Date())]
        if let report = board.usageReport {
            let today = report.todayUsage(for: nil)
            let services = (report.days[report.today] ?? [:])
                .filter { $0.key != "all" && $0.value.total > 0 }
                .sorted { $0.value.total > $1.value.total }
                .map { ["name": $0.key, "total": $0.value.total] as [String: Any] }
            result["tokens"] = ["total": today.total, "cache": today.cacheRead, "services": services]
        }
        let quotas: [[String: Any]] = board.layout.compactMap { service in
            guard let card = board.cards[service], card.quota != nil || card.error != nil else { return nil }
            let windows = (card.quota?.windows ?? []).map {
                ["label": DisplayLink.asciiLabel($0.label), "remain": ($0.remaining * 10).rounded() / 10] as [String: Any]
            }
            let note = card.quota?.balances.first.map { DisplayLink.balanceNote($0.total) } ?? ""
            return ["name": service.rawValue, "ok": !windows.isEmpty || !note.isEmpty, "windows": windows, "note": note]
        }
        if !quotas.isEmpty { result["quotas"] = quotas }
        result["apps"] = board.shortcuts.map {
            ["name": $0.rawValue, "icon": $0.iconName, "state": (appStates[$0] ?? .closed).wireName]
        }
        return result
    }

    private func request(_ message: [String: Any]) async -> [String: Any]? {
        guard !busy, var data = DisplayLink.line(message) else { return nil }
        // Pairing always goes over Bluetooth: the display only pairs there.
        if lan.ready, message["cmd"] as? String != "pair" {
            busy = true
            requestOnLan = true
            lan.send(data)
        } else {
            guard let peripheral, let rx else { return nil }
            busy = true
            requestOnLan = false
            inbox.removeAll()
            let chunk = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
            while !data.isEmpty {
                peripheral.writeValue(data.prefix(chunk), for: rx, type: .withResponse)
                data.removeFirst(min(chunk, data.count))
            }
        }
        defer { busy = false }
        // The display answers over the network within a fraction of a second. Silence there means the network
        // is gone (the display may be off Wi-Fi without a chance to say so): drop it and go back to Bluetooth.
        let onLan = requestOnLan
        let timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: onLan ? 4_000_000_000 : 10_000_000_000) } catch { return }
            guard let self else { return }
            if onLan { self.lan.close() }
            self.answer(nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { reply = $0 }
    }

    private func answer(_ value: [String: Any]?) {
        reply?.resume(returning: value)
        reply = nil
    }

    // MARK: Connection

    /// Bluetooth is needed for pairing, and to reach the display while the local network does not.
    private var wantsConnection: Bool { pairing != nil || (enabled && paired && !lan.ready) }

    private func tryLan() {
        guard enabled, paired, pairing == nil, !lan.ready, !lan.connecting,
              let host = displayHost, Date() >= lanRetry else { return }
        lanRetry = Date().addingTimeInterval(60)
        lan.connect(ip: displayIP, host: host)
    }

    private func lanEvent(_ event: DisplayLan.Event) {
        switch event {
        case .ready:
            iconsSent.removeAll()
            status = .connected
            updateConnection()  // lets go of Bluetooth
            push()
            refreshAppStates()
        case .closed:
            if requestOnLan { answer(nil) }
            if status == .connected, peripheral == nil { status = .searching }
            updateConnection()  // back to Bluetooth
        case .line(let line):
            handleLine(line)
        }
    }

    private func canUseBluetooth(interactive: Bool) -> Bool {
        switch CBManager.authorization {
        case .allowedAlways: return true
        case .notDetermined where interactive: return true
        case .notDetermined: status = .needsPermission
        default: status = .unauthorized
        }
        return false
    }

    private func updateConnection(interactive: Bool = false) {
        guard wantsConnection else {
            if let central, let peripheral { central.cancelPeripheralConnection(peripheral) }
            if central?.isScanning == true { central?.stopScan() }
            central?.delegate = nil
            central = nil
            peripheral?.delegate = nil
            peripheral = nil
            rx = nil
            inbox.removeAll()
            answer(nil)
            status = lan.ready ? .connected : pendingSave == nil ? .off : .keyUnavailable
            return
        }
        guard canUseBluetooth(interactive: interactive) else { return }
        guard let central else {
            status = .searching
            central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            return
        }
        guard central.state == .poweredOn else {
            if central.state == .poweredOff { status = .bluetoothOff }
            return
        }
        if peripheral == nil, !central.isScanning {
            status = .searching
            central.scanForPeripherals(withServices: [DisplayLink.service])
        }
    }

    private func reset() {
        iconsSent.removeAll()
        peripheral = nil
        rx = nil
        inbox.removeAll()
        answer(nil)
        if lan.ready { if status != .rejected { status = .connected } }
        else if status != .rejected || !wantsConnection { status = wantsConnection ? .searching : .off }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.wantsConnection else { return }
            self.updateConnection()
        }
    }

    private func received(_ data: Data) {
        inbox.append(data)
        while let end = inbox.firstIndex(of: 0x0A) {
            let line = inbox[inbox.startIndex..<end]
            inbox.removeSubrange(inbox.startIndex...end)
            handleLine(Data(line))
        }
    }

    private func handleLine(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        // Taps on the display arrive unsolicited; everything else answers our last request.
        if object["open"] != nil { handleOpen(object) } else { answer(object) }
    }
}

extension DisplaySync: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            guard central === self.central, wantsConnection else { return }
            switch central.state {
            case .poweredOn: updateConnection()
            case .unknown, .resetting: status = .searching
            case .unauthorized: status = .unauthorized
            default:
                if wantsConnection { status = .bluetoothOff }
                peripheral = nil
                rx = nil
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            guard central === self.central, wantsConnection, self.peripheral == nil else { return }
            central.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard central === self.central, peripheral === self.peripheral, wantsConnection else { return }
            peripheral.discoverServices([DisplayLink.service])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { if peripheral === self.peripheral { reset() } }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated { if peripheral === self.peripheral { reset() } }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, wantsConnection,
                  let service = peripheral.services?.first(where: { $0.uuid == DisplayLink.service }) else { return }
            peripheral.discoverCharacteristics([DisplayLink.rx, DisplayLink.tx], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, wantsConnection else { return }
            let characteristics = service.characteristics ?? []
            guard let rx = characteristics.first(where: { $0.uuid == DisplayLink.rx }),
                  let tx = characteristics.first(where: { $0.uuid == DisplayLink.tx }) else { return }
            self.rx = rx
            peripheral.setNotifyValue(true, for: tx)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, wantsConnection, error == nil, characteristic.isNotifying else { return }
            status = .connected
            push()
            refreshAppStates()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        MainActor.assumeIsolated { if peripheral === self.peripheral, wantsConnection { received(value) } }
    }
}

/// Panel header button: sync status, on/off switch and pairing.
struct DisplayMenu: View {
    @ObservedObject var display: DisplaySync
    let pair: () -> Void

    var body: some View {
        Menu {
            Text(display.statusText)
            Divider()
            Toggle("同步到屏幕", isOn: Binding(
                get: { display.enabled },
                set: { on in
                    if on { resume() } else { display.stopSync() }
                }))
            if display.needsResume { Button("恢复同步…", action: resume) }
            Button("配对屏幕…", action: pair)
        } label: {
            Image(systemName: "display").frame(width: 24, height: 24).foregroundStyle(tint)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("屏幕同步：" + display.statusText)
        .accessibilityLabel("屏幕同步")
    }

    private func resume() {
        if display.startSync(interactive: true) == .unpaired { pair() }
    }

    private var tint: Color {
        switch display.status {
        case .connected where display.paired: return .green
        case .rejected, .unauthorized, .needsPermission, .keyUnavailable: return .orange
        default: return .primary
        }
    }
}
