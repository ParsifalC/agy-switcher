# agy-switcher

macOS 和 Windows 上的极简 Antigravity Desktop 账号切换命令行工具。保存登录过的账号，之后通过名称或序号切换，支持回退和失败恢复。采用 MIT 许可证。

## 安装

需要 Antigravity Desktop 2.x。macOS 支持 13 或更新版本，Windows 支持 Windows 10/11 x64。开发时核对的 macOS Desktop 版本为 2.37.0。

### 下载构建产物

从仓库的 Releases 下载对应架构的压缩包，也可以在 Actions 的成功构建中下载 Artifacts。每个包附带 SHA-256 校验文件。

| 平台 | 文件 |
| --- | --- |
| macOS Apple Silicon | `agy-switcher-macos-arm64.tar.gz` |
| macOS Intel | `agy-switcher-macos-x86_64.tar.gz` |
| Windows x64 | `agy-switcher-windows-x86_64.zip` |

macOS 解压后，将 `agy-switcher` 安装到 `~/.local/bin`

```sh
tar -xzf agy-switcher-macos-arm64.tar.gz
mkdir -p "$HOME/.local/bin"
install -m 755 agy-switcher-macos-arm64/agy-switcher "$HOME/.local/bin/agy-switcher"
```

Intel Mac 将上述文件名中的 `arm64` 替换为 `x86_64`。将 `~/.local/bin` 加入 shell 的 `PATH` 后即可直接使用 `agy-switcher`。macOS 包使用 ad-hoc 签名，尚未经过 Apple 公证。

Windows 解压整个目录，保留 `agy-switcher.exe` 旁的运行库 DLL，在 PowerShell 中运行

```powershell
.\agy-switcher.exe --help
.\agy-switcher.exe save "个人"
```

也可以将解压目录加入用户 `Path`，之后使用 `agy-switcher`。Windows 包附带所需 Swift 运行库。

macOS 会从 `/Applications` 和 `~/Applications` 查找 Antigravity。Windows 会检查当前用户和系统的常见安装目录，自定义安装可设置 `AGY_DESKTOP_PATH` 为安装目录或 `Antigravity.exe` 路径。

Windows 若在 Antigravity 中开启了 `Run in background`，请先通过托盘菜单的 `Quit` 退出，再执行切换。后台模式下关闭窗口会继续保留进程，工具等待退出 25 秒后会停止本次切换。

### 从源码构建

需要 Swift 6 工具链。Windows CI 使用 Swift 6.2.3，并需要 Visual Studio 2022 C++ 构建工具和 Windows SDK。

```sh
git clone https://github.com/ParsifalC/agy-switcher.git
cd agy-switcher
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/agy-switcher "$HOME/.local/bin/agy-switcher"
```

Windows 使用相同的 `git clone` 和 `swift build -c release` 命令，并在 `swift build -c release --show-bin-path` 返回的目录中运行 `agy-switcher.exe`。首次读取或保存账号时，macOS 可能要求允许访问对应的钥匙串条目。

## 保存两个账号

在 Antigravity 中登录第一个账号后运行

```sh
agy-switcher save "个人"
```

准备添加第二个账号时，**不要在 Antigravity 界面中点击 Sign out**（避免客户端向服务端吊销第一个账号的 refresh token），直接运行

```sh
agy-switcher add "工作"
```

工具会自动保留/更新当前账号，关闭 Antigravity，仅清空本机登录凭据并重新启动 Antigravity 进入登录页，随后等待你在 Antigravity 中登录新账号并**自动保存**（省略名称时会自动命名；中途按 `Ctrl+C` 取消或关闭 App 后，可随时运行 `agy-switcher back` 切回原账号）。

之后使用已保存的登录凭据切换

```sh
agy-switcher list
agy-switcher switch "个人"
agy-switcher switch 2
agy-switcher back
```

每个账号首次添加时登录一次。日常切换复用已保存的 refresh token，由 Antigravity 刷新 access token。若服务端撤销或使 refresh token 失效，需要重新登录该账号并再次 `save`。

## 命令

| 命令 | 用途 |
| --- | --- |
| `save [名称]` | 保存当前账号。同一身份再次保存会更新凭据，省略名称会保留已有名称 |
| `add [名称]` | 自动保存/更新当前账号，静默清空本机凭据并启动 Antigravity，等待登录新账号后自动保存 |
| `list` | 列出账号、当前身份、保存时间、UUID、回退和中断状态，也是默认命令 |
| `switch <名称或序号或UUID>` | 退出 Antigravity，恢复目标账号并启动 App |
| `back` | 恢复上一次切换前的登录状态，再次执行可切回。也支持 `undo` |
| `recover` | 恢复意外中断的切换 |
| `help` | 查看帮助，也支持 `--help` 和 `-h` |

切换依次匹配完整名称、UUID、从 1 开始的列表序号。存在名为 `2` 的账号时，`switch 2` 会选择该账号。名称包含空格时加引号，以连字符开头时使用 `save -- "-工作"`。

## 恢复机制

工具等待 Antigravity 和后台服务退出，再读取最终登录状态并保存恢复日志。目标凭据写入后进行读回校验，App 启动后再次核对登录身份，随后提交本次切换并更新回退点。使用期间刷新的凭据会在切出账号时同步保存。

切换或启动失败会自动恢复原凭据，并恢复切换前的 App 运行状态。若自动恢复失败，恢复日志会保留，可以运行

```sh
agy-switcher recover
```

存在中断日志时，`list` 会显示恢复提示，其他修改操作需等待恢复完成。进程间文件锁防止两个工具实例同时修改账号。

macOS 账号库及恢复日志存储在本机钥匙串的 `com.parsifalc.agy-switcher` 服务、`vault-v1` 条目中。Windows 使用当前用户的 DPAPI 加密，保存在 `%LOCALAPPDATA%\Agy Switcher\vault-v1.dpapi`。工具输出包括账号名称和状态。

每份登录快照包含 Antigravity 的系统凭据条目和 `~/.gemini/jetski-standalone-oauth-token` 文件的原始内容及存在状态。macOS 使用 `gemini` / `antigravity` 钥匙串条目，Windows 使用凭据管理器中的 `gemini:antigravity` 条目。文件写入使用原子替换，macOS 文件权限为 `0600`，Windows 使用当前用户的访问控制。恢复流程同时还原两处存储。

## 开发验证

```sh
swift test
```

测试使用合成账号和故障注入，覆盖保存、切换、回退、日志持久化、启动失败、回滚失败、并发互斥以及命令参数处理。

本地打包可运行

```sh
bash scripts/package-macos.sh arm64
# Intel Mac
bash scripts/package-macos.sh x86_64
```

```powershell
.\scripts\package-windows.ps1
```

产物生成到 `dist/`。Windows 打包脚本收集动态链接依赖，并在仅保留系统 `Path` 的环境下运行 `--help` 验证运行库完整性。

## CI 与发布

向 `main` 推送、提交 Pull Request 或手动运行 Actions，都会在 macOS ARM64、macOS Intel 和 Windows x64 上执行测试并上传打包产物。推送 `v*` 标签后，三个平台全部成功才会自动创建 GitHub Release 并上传压缩包和校验文件。

```sh
git tag v0.1.0
git push origin v0.1.0
```

CI 覆盖构建、模拟账号事务、平台存储测试和命令行启动。真实 Antigravity 登录、退出和重启仍需在相应平台的桌面环境中验证。

## 实现参考

存储与进程处理参考了 shengyy/orbitswitch 的 `832ae20c5f515d35890788d9267e24d4a1ce2608` 提交，逐存储恢复方案参考了 ismaelsoilet/antigravity-account-switcher 的 `f71a30bf3aa3a05a92d05f6eeb3aceae0f058209` 提交，并与本机 Desktop 2.37.0 的安装结构核对。Swift 实现和本项目的事务测试位于 `Sources` 与 `Tests`。上游 MIT 许可及版权声明见 `THIRD-PARTY-NOTICES`。

## 许可证

本项目使用 MIT 许可证，完整条款见仓库根目录的 `LICENSE`。Windows 构建产物附带运行库的第三方许可说明。
