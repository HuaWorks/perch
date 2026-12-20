import AppKit

enum Tool: String, CaseIterable {
    case claude = "Claude Code"
    case codex = "Codex"
    case deepSeek = "DeepSeek Harness"
    case cursor = "Cursor"
    case antigravity = "Antigravity"
    case zcode = "ZCode"
    case vscode = "VS Code"

    var iconName: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .deepSeek: return "deepseek"
        case .cursor: return "cursor"
        case .antigravity: return "antigravity"
        case .zcode: return "zcode"
        case .vscode: return "vscode"
        }
    }

    var bundleID: String {
        switch self {
        case .claude: return "com.anthropic.claudefordesktop"
        case .codex: return "com.openai.codex"
        case .deepSeek: return "com.deepseek.dsh"
        case .zcode: return "dev.zcode.app"
        case .vscode: return "com.microsoft.VSCode"
        case .antigravity: return "com.google.antigravity"
        case .cursor: return "com.todesktop.230313mzl4w4u92"
        }
    }

    var appURL: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    @MainActor func bringForward() async throws {
        guard let url = appURL else {
            throw NSError(domain: "ToolSwitcher", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "未找到 \(rawValue) 的桌面应用。"
            ])
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        // Launch Services also sends reopen to an existing app when its window is hidden or closed.
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
}
