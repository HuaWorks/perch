# 发布和在线更新

面向用户的通用功能在同一版本中同步到 macOS 和 Windows；发版前在两端验证对应交互，包括折叠、展开与工具切换。

每个 PR 和推送到 `main` 的提交会分别构建 macOS 通用 DMG 和 Windows x64 便携 ZIP。Windows 工作流先测试用量统计，再从解压后的 exe 打开面板和统计窗口。Windows CI 还会生成临时密钥，通过本机测试更新源检查 WinSparkle 拒绝错误签名，并用 Inno Setup 从 0.0.1 覆盖升级至 0.0.2，校验历史和偏好设置。可从各工作流的运行页面下载测试产物。

推送稳定标签时，两端采用同一版本。Windows 发布作业将经过测试的 ZIP 封装为当前用户安装的 Setup.exe，并将标签版本和 EdDSA 公钥写入安装版。官方 WinSparkle 工具为最终安装器签名，再用对应公钥验签。安装器、便携 ZIP、macOS 公证 DMG、校验文件和两份更新清单一起上传；工作流成功后，该版本自动成为 GitHub 上公开的最新稳定版。

发布后，Windows 安装版从 `releases/latest/download/windows-appcast.xml` 检查更新，macOS 从 `releases/latest/download/appcast.xml` 检查。便携 ZIP 支持手动换装。更新签名使用现有 Sparkle 密钥，Windows 使用相同的受保护环境 `macos-release`。该 EdDSA 签名供客户端验证更新包，首次下载时 Windows 的发布者身份由独立的 Authenticode 签名决定。

首次发版前，在 GitHub 仓库的 `macos-release` 环境配置以下内容，并将该环境限制为受信任的发布标签。

| 类型 | 名称 | 内容 |
| --- | --- | --- |
| Secret | `MACOS_CERTIFICATE_BASE64` | Developer ID Application 身份的密码保护 PKCS#12 文件，经 Base64 编码 |
| Secret | `MACOS_CERTIFICATE_PASSWORD` | PKCS#12 导出密码 |
| Secret | `APPLE_ID` | 提交公证的 Apple 账户 |
| Secret | `APPLE_TEAM_ID` | Developer ID 所属 Team ID |
| Secret | `APPLE_APP_SPECIFIC_PASSWORD` | Apple 账户的 App 专用密码 |
| Secret | `SPARKLE_PRIVATE_KEY` | 本项目专用的 Sparkle EdDSA 私钥 |
| Variable | `SPARKLE_PUBLIC_KEY` | 与私钥配对的 Sparkle 公钥 |

使用 Sparkle 的 `generate_keys` 生成本项目专用的密钥对，并安全备份私钥。给已经通过 CI 并实际安装验证的 `main` 提交打递增版本标签，例如 `v1.0.0`。推送标签后，发布流程会签名、公证、附加公证票据，并发布双端安装包及签名更新清单。发布后可在已安装的旧版 macOS 应用中选择「检查更新…」，或在 Windows 安装版的托盘菜单中检查更新。

## 旧版升级兼容性

旧版客户端仍从 `HuaWorks/agent-daily-tools` 下载更新。请保留 GitHub 的仓库重定向，避免用旧名称新建仓库。每次正式发布后，确认新旧地址的两份清单内容一致，并从旧版安装测试升级。

```bash
set -e
for feed in appcast.xml windows-appcast.xml; do
  for repo in agent-daily-tools perch; do
    curl -fsSL "https://github.com/HuaWorks/$repo/releases/latest/download/$feed" -o "build/$repo-$feed"
  done
  cmp "build/agent-daily-tools-$feed" "build/perch-$feed"
done
```

保留 macOS 的 Bundle ID、钥匙串服务名、窗口位置键和历史数据库路径。Windows 保留 Inno Setup AppId、安装及数据目录、凭据名称、单实例标识和 WinSparkle 注册表路径。两端沿用原更新签名密钥。升级时检查历史用量、偏好设置、API 密钥和屏幕配对是否仍可用。

构建和签名脚本优先读取 `PERCH_*` 变量，未设置时兼容原来的 `DAILYTOOLS_*` 变量。根目录的 `./build.sh` 转发到 `macos/build.sh`，产物仍在根目录的 `build/` 下。
