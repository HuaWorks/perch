# Contributing to 栖台 Perch

Bug reports, feature suggestions, documentation fixes, and pull requests are welcome. 可以用中文或英文提 Issue 和 PR。

## Report a problem or propose a feature

Search [existing issues](https://github.com/HuaWorks/perch/issues) first. If there is no match, [open an issue](https://github.com/HuaWorks/perch/issues/new/choose). For a bug, include the app version, OS and architecture, the affected tool or service, and steps to reproduce it. Remove API keys, account identifiers, and private session content from any logs or screenshots.

## Build from source

Clone the repository and install the Go toolchain specified in [go.mod](shared/usage/go.mod) and Python 3.9 or later. macOS also requires Xcode Command Line Tools.

```sh
git clone https://github.com/HuaWorks/perch.git
cd perch
```

On macOS, run:

```sh
./build.sh
open "build/Perch.app"
```

On Windows x64, run:

```powershell
python windows/package.py
```

Extract `build/Perch-Windows-x64.zip` and open `Perch.exe` to test the packaged app.

## Verify a change

| Area | Location | Check |
| --- | --- | --- |
| macOS panel and service cards | [macos/Sources](macos/Sources/) | Run `./build.sh` and exercise the affected behavior in the panel. |
| Windows app and packaging | [windows](windows/) | Run `python -m unittest discover -s windows -p "test_*.py"` on Windows and check the portable package for UI or packaging changes. |
| Shared log parsing, storage, and reporting | [shared/usage](shared/usage/) | Run `go test ./...` from `shared/usage/`. |

Keep each PR focused. Describe the user-visible change, link related issues, and list the platforms and checks you ran. For UI changes, include a screenshot with account and usage details redacted. Update both README languages when a change affects public setup instructions.

Maintainers can find distribution steps in the [release guide](docs/releasing.md).
