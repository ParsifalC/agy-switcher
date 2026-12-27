<div align="center">

# agy-switcher

**Google Antigravity Desktop 纯本地多账号一键切换工具（macOS / Windows）**

零网络请求 · 无号池不分发 · 切号不掉登录 · 不吊销旧 Token · 告别钥匙串弹窗 · 失败自动回滚

[![Release](https://img.shields.io/github/v/release/ParsifalC/agy-switcher?style=flat-square)](https://github.com/ParsifalC/agy-switcher/releases/latest)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows-blue?style=flat-square)](#安装)
[![License](https://img.shields.io/github/license/ParsifalC/agy-switcher?style=flat-square)](LICENSE)

[English](README.md) · 简体中文

<br />

<img src="docs/demo.svg" alt="agy-switcher 终端切换演示" width="760" />

</div>

---

> [!NOTE]
> **纯本地安全边界**：`agy-switcher` **零网络请求**，**不搭建号池、不做反代、不提取或分发 Token**，仅通过操作系统原生加密库（macOS 系统钥匙串 / Windows DPAPI）在本地安全保存与切换你自己的官方 Antigravity Desktop 登录凭据。

## 为什么用 agy-switcher？

- **切号不断登**：直接保存并切换本机登录凭据，不需要在客户端里反复退出再扫码/输密码。
- **安全添新号**：`agy-switcher add` 只清空本机凭据，**不会触发服务端吊销**上一个账号的 Refresh Token。
- **告别钥匙串弹窗**：macOS 通过系统 `/usr/bin/security` 读写共享凭据，保持与 Antigravity 的 ACL 对齐，不再连环弹密码框。
- **事务级可靠**：切换前自动检测占用进程并等待 `language_server` 退出，写入恢复日志，读回校验与启动核对全部通过才提交，中断或异常自动回滚。
- **跨设备加密迁移**：支持 PBKDF2-HMAC-SHA256（600,000 次迭代）+ AES-256-GCM 口令加密导出/导入，macOS 与 Windows 互通。
- **开箱即用**：Swift 6 编写的单文件原生命令行工具，支持 Apple Silicon、Intel Mac 和 Windows x64。

---

## 安装

需要 **Antigravity Desktop 2.x**（macOS 13+ / Windows 10 & 11 x64）。

### macOS（自动适配 Apple Silicon / Intel）

**Homebrew（推荐）：**

```sh
brew install ParsifalC/tap/agy-switcher
```

**或直接下载最新二进制包：**

```sh
arch=$(uname -m)
curl -fsSL "https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-macos-${arch}.tar.gz" | tar -xz -C /tmp
mkdir -p ~/.local/bin && install -m 755 "/tmp/agy-switcher-macos-${arch}/agy-switcher" ~/.local/bin/agy-switcher
```

> 若终端提示 `command not found`，将 `export PATH="$HOME/.local/bin:$PATH"` 加入 `~/.zshrc` 后重开终端即可。

### Windows

**Scoop（推荐）：**

```powershell
scoop bucket add parsifalc https://github.com/ParsifalC/scoop-bucket
scoop install parsifalc/agy-switcher
```

**或直接下载压缩包：**

1. 下载最新版 **[agy-switcher-windows-x86_64.zip](https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-windows-x86_64.zip)**（或前往 [Releases](https://github.com/ParsifalC/agy-switcher/releases/latest) 查看全部包与校验文件）。
2. 解压整个文件夹（保留同目录 DLL），在 PowerShell 中直接运行 `.\agy-switcher.exe`，或将该目录加入系统 `Path`。

---

## 30 秒上手

```sh
# 1. 在 Antigravity 登录第一个账号后，保存它
agy-switcher save "个人"

# 2. 添加第二个账号（自动保存当前账号 → 清空本机登录 → 打开登录页 → 登完自动保存）
agy-switcher add "工作"

# 3. 之后随时一键切换
agy-switcher list            # 查看已保存账号与序号
agy-switcher switch "个人"   # 按名称、序号（switch 1）或 UUID 切换
agy-switcher back            # 一键切回上一个账号
```

> [!IMPORTANT]
> 添加新账号时请**直接运行 `agy-switcher add`**，**不要在 Antigravity 里点击 Sign out**，否则客户端会通知服务端吊销第一个账号的 Refresh Token。

---

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `agy-switcher` / `list` | 列出已保存账号、当前登录账号及序号 |
| `agy-switcher save [名称]` | 保存或更新当前已登录账号（省略名称会自动沿用或生成） |
| `agy-switcher add [名称]` | 无损添加新账号并在登录完成后自动保存（支持 `Ctrl+C` 取消） |
| `agy-switcher switch <名称\|序号\|UUID>` | 退出 Antigravity、切换到目标账号并重新启动 |
| `agy-switcher rename <名称\|序号\|UUID> <新名称>` | 重命名已保存的账号 |
| `agy-switcher remove <名称\|序号\|UUID>` | 从账号库移除已保存的账号（不影响当前登录；别名 `rm`） |
| `agy-switcher export [--force] <文件> [账号...]` | 使用口令加密导出全部或指定账号到文件（支持跨设备迁移） |
| `agy-switcher import [--replace] <文件>` | 从加密导出文件导入账号到本机账号库（默认跳过已有账号） |
| `agy-switcher back` | 切回上一次切换前的账号（别名 `undo`） |
| `agy-switcher recover` | 恢复意外中断的切换事务 |

---

## 进阶说明

<details>
<summary>使用细节与平台注意事项（Windows 后台模式 / 自定义路径 / 特殊名称）</summary>

- **名称匹配优先级**：`switch`、`rename`、`remove`、`export` 依次匹配完整名称 → UUID → 从 1 开始的列表序号；名称含空格请加引号，以 `-` 开头请使用 `--`（如 `agy-switcher save -- "-工作"`）。
- **跨设备迁移（`export` / `import`）**：导出文件采用 PBKDF2-HMAC-SHA256（600,000 次迭代）+ AES-256-GCM 口令加密（macOS 写入权限 `0600`），仅包含账号凭据不含本机回退状态，支持 macOS 与 Windows 互通。导入时默认跳过本机已存在的同身份账号（传 `--replace` 可覆盖凭据），新账号若与本机重名会自动附加序号；导入后运行 `agy-switcher switch <名称>` 即可直接使用。注意：多台设备共用同一 Refresh Token 时，切勿在任意一台的客户端里点击 `Sign out`，否则会导致服务端吊销该凭据。
- **自定义安装路径（Windows）**：如 Antigravity 安装在非默认位置，可设置环境变量 `AGY_DESKTOP_PATH` 指向安装目录或 `Antigravity.exe`。
- **Windows 后台运行**：若在 Antigravity 中开启了 `Run in background`，请先通过系统托盘菜单的 `Quit` 退出，再执行切换。
- **macOS 签名说明**：Release 产物使用 ad-hoc 签名，未经过 Apple 公证；共享的 `gemini` / `antigravity` 与 `gemini` / `antigravity-unified` 凭据通过系统 `/usr/bin/security` 读写，避免与 Antigravity 争夺钥匙串权限导致重复弹窗。

</details>

<details>
<summary>从源码构建、测试与打包</summary>

需要 Swift 6 工具链（Windows 还需 Visual Studio 2022 C++ 构建工具和 Windows SDK）：

```sh
git clone https://github.com/ParsifalC/agy-switcher.git
cd agy-switcher
swift test
swift build -c release
```

本地打包：

```sh
# macOS (arm64 / x86_64)
bash scripts/package-macos.sh arm64

# Windows (PowerShell)
.\scripts\package-windows.ps1
```

</details>

<details>
<summary>存储位置、安全与中断恢复机制</summary>

- **账号库位置**：macOS 保存在系统钥匙串 `com.parsifalc.agy-switcher` / `vault-v1`；Windows 使用当前用户 DPAPI 加密保存在 `%LOCALAPPDATA%\Agy Switcher\vault-v1.dpapi`。
- **多存储同步（兼容旧版与 Unified Session）**：每份快照完整记录 Antigravity 旧版凭据（macOS 钥匙串 `gemini` / `antigravity`、Windows 凭据管理器 `gemini:antigravity`、回退文件 `~/.gemini/jetski-standalone-oauth-token`）以及 Desktop 2.43+ Unified Session 凭据（`gemini` / `antigravity-unified`、`gemini:antigravity-unified`、回退文件 `~/.gemini/jetski-standalone-oauth-token-unified` 与会话标记 `~/.gemini/antigravity-unified-session`）。
- **事务与回滚**：切换前会等待 Antigravity 及后台 `language_server` 完全退出，写入持久化恢复日志后再修改凭据；写入读回校验及启动核对均通过后才提交。任一步失败会自动回滚，极端中断可运行 `agy-switcher recover` 恢复。

</details>

---

## 许可证与致谢

- **社区支持**：感谢 [LinuxDo](https://linux.do) 提供支持。
- **开源协议**：基于 [MIT 许可证](LICENSE) 开源。
- **参考与声明**：存储与恢复设计参考了 `shengyy/orbitswitch` 与 `ismaelsoilet/antigravity-account-switcher`，第三方许可与版权声明见 [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES)。
