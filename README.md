<img src="shared/brand/perch.png" alt="" width="72" height="72">

# 栖台 Perch

**A desktop panel for macOS and Windows for switching AI coding tools, checking account limits, and seeing today's token usage.**

If you use more than one coding agent, keep your tools and usage in a single floating panel. Open the agent you need, see which account is close to its limit, and check how many tokens you used today.

[简体中文](README.zh-CN.md) · [Service setup](#service-setup) · [Contributing](CONTRIBUTING.md) · [Report an issue](https://github.com/HuaWorks/agent-daily-tools/issues/new/choose)

## Download and install

Choose your platform on [GitHub Releases](https://github.com/HuaWorks/agent-daily-tools/releases/latest).

Perch was previously called Agent Daily Tools. On the first launch after updating, Perch renames `Agent Daily Tools.app` to `Perch.app` in the system or user Applications folder, then reopens at the new path and refreshes its icon. If the name is taken or macOS prevents the rename, the app continues at its existing location.

| Platform | Package and installation |
| --- | --- |
| macOS 13+ (Apple Silicon and Intel) | Open the universal `.dmg`, drag the app to Applications, and launch it. |
| Windows 10/11 x64 (preview) | Run `-Setup.exe` for a per-user install, or extract the entire portable `.zip` and open `Perch.exe`. |

Reopen the panel from the menu bar or system tray. Select a tool icon to open or focus the app, or choose **统计** to explore token history. The interface is in Simplified Chinese.

The macOS and installed Windows editions check for, download, and install updates automatically by default. macOS can finish installing a prepared update when you quit. Windows shows installation progress and reopens the panel. Turn off **自动下载并安装** in the menu bar or tray to opt out, or choose **检查更新…** for a manual check. To switch from the Windows portable edition, quit it from the tray before installing. Your settings and usage history carry over.

## What it does

- **Switch tools in one click.** Open or focus Claude Code, Codex, DeepSeek Harness, Cursor, Antigravity, ZCode, and VS Code. In the expanded panel, drag shortcuts to the vertical insertion line to reorder, right-click to remove, and use **＋** at the end of the row to add hidden tools back. Both layouts use the same order. The shortcut row shows which apps are running, with activity indicators where supported.
- **Check quotas and balances.** See Codex and Claude usage limits, Grok usage, Antigravity model quotas, DeepSeek balances, and Xiaomi MiMo Token Plan credits. Add, remove, and reorder service cards.
- **See today's local token usage.** View totals by model, including cached reads where the logs provide them. Supported local sources include Codex, Claude Code, DeepSeek Harness, Grok CLI, MiMo Code, and OpenCode.
- **Explore usage history.** Open the statistics window to see daily tokens over the last 7 days, 30 days, or all time. Filter by service or click a day for model totals. History is stored locally in SQLite, starting with available records from the past 30 days.
- **Mirror to a desk display.** Pair an ESP32 desk display from **屏幕同步** in the menu bar or tray menu. Sync goes over the local network, so the display and the computer must share a Wi-Fi; it is off until you turn it on, and only then looks for the display. The display has two pages: your shortcut tools with their state (tap one to open or switch to it on the computer), and the quota cards in your panel order with today's tokens. Quotas refresh every minute; tool state is pushed as soon as it changes, and the display lights up when a tool needs your reply. Pairing uses the 6-digit code on the display; neither the code nor the key is sent over the network, and both sides accept only messages signed with the key from that pairing. The display does not announce itself on the network; it answers only computers it has paired with.
- **Keep the panel where you need it.** Drag the floating panel into place. Reopen it from the macOS menu bar or the Windows system tray.

## Service setup

In the expanded panel, click a card to refresh its quota and sync today’s local token usage. Drag it over the upper or lower half of another card and release at the highlighted edge to place it before or after that card. Right-click to hide a card and use **＋** to add it back. The panel refresh control updates all visible services.

| Service | Setup |
| --- | --- |
| Codex and Claude Code | Sign in to the relevant tool, then refresh the panel. |
| Grok | Install the official Grok CLI and run `grok login`. |
| Antigravity | Install the official CLI and sign in with `agy`. |
| DeepSeek and Xiaomi MiMo Token Plan | Right-click the card to set an API key. On Windows you can also set `DEEPSEEK_API_KEY` or `MIMO_API_KEY` respectively. |
| Zhipu GLM Coding Plan | Add the card and use Claude Code settings that point to the official mainland China endpoint, or set `ZHIPU_API_KEY`. You can also enter the key by right-clicking the card. |

## Troubleshooting

- **A card reports an expired login or missing key.** Sign in again in the original tool or update the service key, then refresh. On Windows, quit the app from the tray and reopen it after changing environment variables.
- **macOS asks for display-sync access again.** Open **屏幕同步** and choose **恢复同步…** to authorize an existing pairing. If the display is not found, make sure 栖台 Perch is allowed in System Settings → Privacy & Security → Local Network. Use a consistent signing identity and app location across builds so macOS can recognize the app after updates.
- **Windows display sync is paused.** Open **屏幕同步** in the tray. If credential access was blocked, restore it and choose **恢复同步…**. If the display is not found, make sure both are on the same Wi-Fi and the firewall lets 栖台 Perch use private networks. Choose **配对屏幕…** if the pairing is missing or expired.
- **A Windows shortcut does not open the tool.** Right-click the shortcut and select the installed `.exe`.
- **Some sessions are missing from statistics.** Totals depend on readable local records. The initial import covers available records from the last 30 days. Windows reads native Windows client data. WSL sessions require separate handling.

## Data and privacy

The app calculates daily token usage on your computer from supported clients' local session files and databases. For quota and balance checks, it uses your existing sign-in credentials or API key to query the relevant provider. Keys entered in the panel are stored in the current user’s macOS Keychain or Windows Credential Manager.

## Contribute

Bug reports, feature ideas, and pull requests are welcome. See the [contribution guide](CONTRIBUTING.md) for source builds and tests and the [release guide](docs/releasing.md) for maintainer instructions. [Open an issue](https://github.com/HuaWorks/agent-daily-tools/issues/new/choose)

## License

The application source uses the MIT license. Both packages include third-party notices for the usage helper. The Windows ZIP also includes notices for its Python runtime, wxPython, NumPy, and distlib launcher. [MIT license](LICENSE)
