<img src="shared/brand/perch.png" alt="" width="72" height="72">

# 栖台 Perch

**在 macOS 和 Windows 桌面上，切换 AI 编程工具、查看账号额度和今日 Token 用量。**

如果你每天在多个 AI 编程工具间切换，可以把常用工具和使用情况放在同一个悬浮面板里。需要时一键切换，看一眼哪个账号快到额度上限，也能随时了解今天用了多少 Token。

[English](README.md) · [服务配置](#服务配置) · [贡献指南](CONTRIBUTING.md) · [反馈问题](https://github.com/HuaWorks/agent-daily-tools/issues/new/choose)

## 下载安装

从 [GitHub Releases](https://github.com/HuaWorks/agent-daily-tools/releases/latest) 下载适用于你电脑的安装包。

栖台 Perch 原名 Agent Daily Tools。macOS 更新后首次启动时，会把系统或用户「应用程序」目录里的 `Agent Daily Tools.app` 自动改为 `Perch.app`，并从新位置重新打开、刷新图标。如果目标名称已被占用，或系统禁止更名，应用会继续从原位置启动。

| 平台 | 下载与安装 |
| --- | --- |
| macOS 13+（Apple Silicon 和 Intel） | 打开通用 `.dmg`，将应用拖到「应用程序」，再打开。 |
| Windows 10/11 x64（预览版） | 运行 `-Setup.exe`，为当前用户安装。也可完整解压便携 `.zip`，双击 `Perch.exe`。 |

首次打开后，可用菜单栏或系统托盘重新打开面板。点击工具图标启动或切换应用，点击「统计」查看 Token 历史。两端均可独立运行。

macOS 和 Windows 安装版默认自动检查、下载并安装新版本。macOS 会在退出时完成已准备好的更新；Windows 发现新版后会显示安装进度并重新打开面板。你可以在菜单栏或托盘关闭「自动下载并安装」，也可以随时点「检查更新…」。如需从 Windows 便携版切到安装版，请先从托盘退出，原有设置和用量历史可继续使用。

## 主要功能

- **一键切换工具。** 打开或切换到 Claude Code、Codex、DeepSeek Harness、Cursor、Antigravity、ZCode 和 VS Code。展开面板后，拖动图标时，竖线表示松手后的插入位置，右键可移除，点快捷栏末尾的「＋」可加回。折叠和展开共用同一顺序。快捷栏显示哪些应用正在运行，并在支持的工具上显示活动状态。
- **查看额度和余额。** 集中查看 Codex 和 Claude 使用额度、Grok 用量、Antigravity 模型额度、DeepSeek 余额以及小米 MiMo Token Plan 积分。服务卡片可以添加、移除和排序。
- **查看本机今日 Token。** 按模型汇总 Token 用量，记录中有缓存读取数据时会一并显示。支持读取 Codex、Claude Code、DeepSeek Harness、Grok CLI、MiMo Code 和 OpenCode 的本机记录。
- **查看用量趋势。** 打开统计窗口，按近 7 天、近 30 天或全部历史查看每日 Token，用服务筛选或点击某一天查看模型明细。用量保存在本机 SQLite 数据库，首次会补录近 30 天内仍可读取的记录。
- **同步到桌面屏幕。** 在菜单栏或托盘菜单的「屏幕同步」中，配对 ESP32 桌面屏幕。通过局域网同步，屏幕和电脑要在同一个 Wi-Fi；默认关闭，打开后才开始寻找屏幕。屏幕分两页：一页是快捷栏里的工具及其状态，点一下即可在电脑上打开或切换到该工具；另一页按面板中的卡片顺序显示额度和今日 Token。额度每分钟更新，工具状态一变化就推送，工具等待你回复时屏幕会亮起提醒。配对时输入屏幕上的 6 位配对码；配对码和密钥都不在网络上传，双方只接受用这次配对的密钥签名的消息。屏幕不在局域网里广播自己，只回答已配对电脑的询问。
- **把面板放在顺手的位置。** 可拖动悬浮面板，也可以从 macOS 菜单栏或 Windows 系统托盘重新打开。

## 服务配置

展开面板后，单击服务卡片即可刷新该服务的额度并同步本机今日 Token 用量。拖到另一张卡片的上半部或下半部，沿横线松手即可排在它前面或后面，右键选择「隐藏卡片」，点「＋」可加回。面板的刷新按钮会更新所有可见服务。

| 服务 | 配置方式 |
| --- | --- |
| Codex、Claude Code | 在对应工具中登录，再刷新面板。 |
| Grok | 安装官方 Grok CLI，运行 `grok login`。 |
| Antigravity | 安装官方 CLI，运行 `agy` 登录。 |
| DeepSeek、小米 MiMo Token Plan | 右键卡片选择「设置 API Key…」。Windows 也可分别使用 `DEEPSEEK_API_KEY`、`MIMO_API_KEY` 环境变量。 |
| 智谱 GLM Coding Plan | 添加卡片，可复用指向智谱国内官方接口的 Claude Code 配置，或设置 `ZHIPU_API_KEY`。也可右键卡片输入密钥。 |

## 常见问题

- **卡片显示登录过期或缺少密钥。** 在原工具重新登录，或更新卡片对应的 API Key，再刷新。Windows 修改环境变量后，从托盘退出应用并重新打开。
- **Mac 每次打开都询问屏幕同步权限。** 在「屏幕同步」里查看状态，选择「恢复同步…」可授权已有配对。如果找不到屏幕，确认在「系统设置 → 隐私与安全性 → 本地网络」里允许了 栖台 Perch。用同一签名身份构建并从固定位置打开应用，有助于 macOS 在更新后识别它。
- **Windows 屏幕同步已暂停。** 在托盘的「屏幕同步」中查看原因。恢复凭据访问后，点「恢复同步…」继续使用原配对。找不到屏幕时，确认屏幕和电脑在同一个 Wi-Fi，并在防火墙里允许 栖台 Perch 访问专用网络。如果配对缺失或失效，点「配对屏幕…」重新输入屏幕上的配对码。
- **Windows 点击工具图标没有反应。** 右键点击图标并选择已安装的 `.exe`。
- **统计里缺少某些会话。** 统计依赖本机可读取的使用记录。首次导入覆盖近 30 天的可用记录。Windows 版读取原生 Windows 客户端数据，WSL 内的会话需单独处理。

## 数据与隐私

今日 Token 用量基于受支持工具的本机会话文件和数据库在当前电脑上计算。查询额度或余额时，应用使用现有登录凭据或 API Key 请求对应服务。面板中输入的 API Key 保存在当前用户的 macOS 钥匙串或 Windows 凭据管理器中。

## 参与贡献

欢迎反馈问题、建议功能或提交 PR。源码构建和测试步骤见[贡献指南](CONTRIBUTING.md)，签名与发布流程见[维护者发布指南](docs/releasing.md)。[提交 Issue](https://github.com/HuaWorks/agent-daily-tools/issues/new/choose)

## 许可证

应用源码采用 MIT 许可证。两端安装包均包含统计核心的第三方许可证。Windows ZIP 另附 Python 运行时、wxPython、NumPy 和 distlib 启动器的许可证。[MIT 许可证](LICENSE)
