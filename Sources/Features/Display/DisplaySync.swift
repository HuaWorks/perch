import Foundation
import Combine
import CryptoKit
import Security
import LocalAuthentication
import SwiftUI
import AppKit
import ImageIO
import SystemConfiguration

/// Mirrors quotas, today's tokens and the shortcut tools' state to an ESP32 desk display over the local network.
/// (The display also speaks Bluetooth LE for Windows; the Mac uses only Wi-Fi and never asks for Bluetooth.)
///
/// Messages are single-line JSON over a TCP connection to the display's port 7788. Pairing exchanges X25519 keys
/// and proves the 6-digit code on both sides, so neither the code nor the key ever goes over the network:
///   {"cmd":"pair","pub":"<our public key>","name":"<computer>","device":"<id>"} -> {"pair":"pub","pub":"<display's>"}
///   K = HMAC-SHA256(SHA256("qitai-pair\n<code>"), X25519 secret || our public key || display's public key)
///   {"cmd":"pair2","proof":HMAC(K,"computer")} -> {"pair":"ok","proof":HMAC(K,"display")}; the key is HMAC(K,"key")
///   failures: {"pair":"fail","reason":"code"|"not_pairing"|"full"|"bad"}
/// The display keeps a key for each of up to 4 computers; pairing again with the same device id
/// replaces this computer's key instead of taking another place.
///   {"cmd":"snap","seq":N,"body":"<snapshot>","sig":"<hex>"} -> {"ok":N} | {"ok":N,"need":["vscode"]} | {"err":"auth"}
/// sig = HMAC-SHA256(key, "\(seq)\n\(body)"), seq is a millisecond timestamp and must increase.
/// The display does not announce itself on the network: DisplayFinder broadcasts a question signed with our key
/// and only the display that knows it answers. We then connect over TCP; when the connection drops we ask again.
/// "need" lists tool icons the display does not have yet. Each is sent as a few messages to its 栖台 app:
///   {"cmd":"msg","app":"qitai","seq":N,"body":"<part>","sig":"<hex>"}, sig = HMAC-SHA256(key, "\(seq)\nqitai\n\(body)")
///   part = {"icon":"vscode","part":0,"parts":3,"data":"<base64>"}; the parts together are 48x48 straight RGBA.
/// Tapping a tool on the display sends an unsolicited TX line:
///   {"open":"Codex","nonce":N,"n":K,"sig":"<hex>"}, sig = HMAC-SHA256(key, "open\nN\nK\nCodex")
/// where N is one of our recent snap seqs and K a counter, so a recorded tap cannot be replayed.
/// The same protocol is implemented in windows/display_sync.py.
enum DisplayLink {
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
        hexMAC(key: key, text: "\(seq)\n\(body)")
    }

    static func hexMAC(key: Data, text: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)).hex
    }

    /// Compares two MACs without stopping at the first difference.
    static func sameText(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// K: the same on both sides only when both used the same code.
    static func pairingSecret(code: String, shared: Data, ourPublic: Data, theirPublic: Data) -> Data {
        let codeKey = Data(SHA256.hash(data: Data("qitai-pair\n\(code)".utf8)))
        return Data(HMAC<SHA256>.authenticationCode(for: shared + ourPublic + theirPublic, using: SymmetricKey(data: codeKey)))
    }

    /// The code and an optional IP from the pairing field: "123456" or "123 456 192.168.0.20".
    static func pairInput(_ text: String) -> (code: String?, ip: String?) {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }).map(String.init)
        let ips = words.filter(DisplayLan.validIP)
        let digits = words.filter { !ips.contains($0) }.joined().filter(\.isNumber)
        return (digits.count == 6 ? digits : nil, ips.first)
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

private extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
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

@MainActor final class DisplaySync: ObservableObject {
    enum Status: Equatable {
        case off, keyUnavailable, unpaired, searching, connected, rejected
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var lastSync: Date?
    @Published private(set) var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "displaySyncEnabled") }
    }
    private var pairingKey: Data?
    private var pendingSave: (hex: String, error: OSStatus)?
    var paired: Bool { pairingKey != nil }
    var needsResume: Bool { pendingSave != nil || (enabled && [.unpaired, .keyUnavailable].contains(status)) }

    private let board: Board
    private let defaults: UserDefaults
    private var reply: CheckedContinuation<[String: Any]?, Never>?
    private var busy = false
    private var pairing: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var timer: Timer?
    private var appTimer: Timer?
    private var searchTimer: Timer?
    private let activity = LocalSessionActivity()
    private var appStates: [Tool: ToolActivity] = [:]
    private var pendingPush = false
    private var recentSeqs: [Int64] = []          // nonces the display may use for "open" requests
    private var sendingIcons = false
    private var iconsSent: Set<String> = []       // icons the display took on this connection
    private var usedOpens: Set<String> = []       // "nonce:counter" already acted on
    private lazy var lan = DisplayLan { [weak self] event in self?.lanEvent(event) }
    private var finding = false
    private var displayIP: String? { defaults.string(forKey: "displayIP") }  // where the display answered last time

    init(board: Board, defaults: UserDefaults = .standard) {
        self.board = board
        self.defaults = defaults
        enabled = defaults.bool(forKey: "displaySyncEnabled")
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
            }
        }
        // While not connected, ask the network for the display every 10 s.
        searchTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.findDisplay() }
        }
        // The tools' state (running / working / waiting for a reply) changes quickly: check every 3 s
        // and push right away when it changes, so the display can alert when a tool needs a reply.
        appTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAppStates() }
        }
        if enabled { startSync(interactive: false) }
    }

    @discardableResult func startSync(interactive: Bool) -> Status {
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
        if !lan.ready { status = .searching }
        findDisplay()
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
        status = .off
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
        case .keyUnavailable: return enabled ? "配对密钥暂不可读，点「恢复同步」授权" : "配对密钥暂不可读，请解锁钥匙串后开启同步"
        case .unpaired: return "尚未配对屏幕"
        case .searching: return "正在寻找屏幕…（屏幕和电脑要在同一个 Wi-Fi）"
        case .rejected: return "配对已失效，请重新配对屏幕"
        case .connected:
            guard paired else { return "已连接，尚未配对" }
            return "已通过 Wi-Fi 连接" + (lastSync.map { " · " + $0.formatted(date: .omitted, time: .shortened) + " 已同步" } ?? "")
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

    /// Pairs with the display showing a code on the local network. `input` is the code, optionally followed by
    /// the IP the display shows (for networks where the broadcast does not get through).
    /// Returns nil on success, otherwise a message for the user.
    func pair(code input: String) async -> String? {
        let (code, typedIP) = DisplayLink.pairInput(input)
        guard let code else { return "请输入屏幕上的 6 位数字配对码" }
        guard pairing == nil else { return "已有配对正在进行" }
        let attempt = UUID()
        pairing = attempt
        defer {
            if pairing == attempt {
                pairing = nil
                if !lan.ready, enabled { status = .searching }
                push()
                findDisplay()
            }
        }
        if !lan.ready, let ip = await DisplayFinder.find(DisplayFinder.pairingQuestion, knownIP: typedIP) ?? typedIP {
            guard pairing == attempt else { return "配对已取消" }
            lan.connect(ip: ip)
            for _ in 0..<40 where lan.connecting { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        guard pairing == attempt else { return "配对已取消" }
        guard lan.ready else { return Self.notFound }

        let secret = Curve25519.KeyAgreement.PrivateKey()
        let ourPublic = secret.publicKey.rawRepresentation
        guard let first = await request(["cmd": "pair", "pub": ourPublic.hex, "name": DisplayLink.computerName,
                                         "device": DisplayLink.deviceID(defaults)]) else { return "屏幕没有响应，请重试" }
        guard pairing == attempt else { return "配对已取消" }
        guard first["pair"] as? String == "pub" else { return Self.pairFailure(first) }
        guard let theirHex = first["pub"] as? String, let theirPublic = Data(hex: theirHex),
              let display = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirPublic),
              let shared = try? secret.sharedSecretFromKeyAgreement(with: display) else { return "屏幕的应答不对，请重试" }
        let sharedBytes = shared.withUnsafeBytes { Data($0) }
        guard sharedBytes != Data(count: 32) else { return "屏幕的应答不对，请重试" }
        let k = DisplayLink.pairingSecret(code: code, shared: sharedBytes, ourPublic: ourPublic, theirPublic: theirPublic)
        guard let second = await request(["cmd": "pair2", "proof": DisplayLink.hexMAC(key: k, text: "computer")]) else {
            return "屏幕没有响应，请重试"
        }
        guard pairing == attempt else { return "配对已取消" }
        guard second["pair"] as? String == "ok" else { return Self.pairFailure(second) }
        // The code was right for the display we talked to, but its answer is not: someone in between.
        guard DisplayLink.sameText(second["proof"] as? String ?? "", DisplayLink.hexMAC(key: k, text: "display")) else {
            return "屏幕的应答不对，可能有别的设备在干扰，请重试"
        }
        recentSeqs.removeAll()
        usedOpens.removeAll()
        iconsSent.removeAll()
        guard persistPairingKey(DisplayLink.hexMAC(key: k, text: "key")) else { return statusText }
        status = .connected
        enabled = true
        board.refreshDailyUsage()
        return nil
    }

    private static let notFound = "没有找到屏幕。请确认屏幕正显示配对码，并且和电脑在同一个 Wi-Fi。"
        + "还是找不到时，在配对码后面空一格，加上屏幕上显示的 IP。"

    private static func pairFailure(_ answer: [String: Any]) -> String {
        switch answer["reason"] as? String {
        case "full": return "屏幕已经配对了 4 台电脑。请先在屏幕的设置页删掉一台，再重试"
        case "not_pairing": return "屏幕不在配对模式。请在屏幕的设置页点「配对」，出现配对码后重试"
        case "code": return "配对码不正确，请核对屏幕上的数字"
        default: return "屏幕的应答不对，请重试"
        }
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
        guard !busy, lan.ready, let data = DisplayLink.line(message) else { return nil }
        busy = true
        lan.send(data)
        defer { busy = false }
        // The display answers within a fraction of a second. Silence means it is gone (it may have left Wi-Fi
        // without a chance to say so): drop the connection and look for it again.
        let timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            self?.lan.close()
            self?.answer(nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { reply = $0 }
    }

    private func answer(_ value: [String: Any]?) {
        reply?.resume(returning: value)
        reply = nil
    }

    // MARK: Connection

    /// Asks the network for the display (every 10 s while not connected, and on "恢复同步").
    private func findDisplay() {
        guard enabled, let key = pairingKey, pairing == nil, !lan.ready, !lan.connecting, !finding else { return }
        finding = true
        Task {
            let ip = await DisplayFinder.find(DisplayFinder.question(key: key), knownIP: displayIP)
            finding = false
            guard let ip, enabled, pairingKey == key, pairing == nil, !lan.ready, !lan.connecting else { return }
            defaults.set(ip, forKey: "displayIP")
            lan.connect(ip: ip)
        }
    }

    private func lanEvent(_ event: DisplayLan.Event) {
        switch event {
        case .ready:
            iconsSent.removeAll()
            if status != .rejected { status = .connected }
            push()
            refreshAppStates()
        case .closed:
            answer(nil)
            if enabled, status == .connected { status = .searching }
            findDisplay()
        case .line(let line):
            handleLine(line)
        }
    }

    private func handleLine(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        // Taps on the display arrive unsolicited; everything else answers our last request.
        if object["open"] != nil { handleOpen(object) } else { answer(object) }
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
        case .rejected, .keyUnavailable: return .orange
        default: return .primary
        }
    }
}
