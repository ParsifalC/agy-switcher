<div align="center">

# agy-switcher

**Pure-local CLI account switcher for Google Antigravity Desktop (macOS & Windows)**

Zero network calls · No proxy or account pool · Non-revoking onboarding · Transactional rollback

[![Release](https://img.shields.io/github/v/release/ParsifalC/agy-switcher?style=flat-square)](https://github.com/ParsifalC/agy-switcher/releases/latest)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows-blue?style=flat-square)](#install)
[![License](https://img.shields.io/github/license/ParsifalC/agy-switcher?style=flat-square)](LICENSE)

English · [简体中文](README.zh-CN.md)

<br />

<img src="docs/demo.svg" alt="agy-switcher terminal workflow demo" width="760" />

</div>

---

> [!NOTE]
> **Local-only security boundary**: `agy-switcher` makes **zero network requests**, runs **no proxy or account pool**, and **never extracts or redistributes tokens** to third-party services. It only saves and restores your own official Google Antigravity Desktop credentials locally using native OS encryption (macOS Keychain / Windows DPAPI).

## Why agy-switcher?

- **One-command switching**: Save multiple personal/work Google Antigravity Desktop accounts and switch by name, index, or UUID without repeating the OAuth sign-in dance.
- **Non-revoking account onboarding**: `agy-switcher add` clears only local credentials so Antigravity does **not** revoke your previous account's refresh token on the server.
- **No macOS Keychain prompt spam**: Reads and writes Antigravity's shared Keychain item via `/usr/bin/security` so ACLs stay aligned with Antigravity Desktop.
- **Transactional safety**: Detects blocking processes, waits cleanly for Antigravity and `language_server` to exit, writes a recovery journal before mutating credentials, verifies readback and relaunch, and rolls back automatically on failure.
- **Cross-device encrypted migration**: Export and import accounts between macOS and Windows with PBKDF2-HMAC-SHA256 (600,000 iterations) + AES-256-GCM passphrase encryption.
- **Native single binary**: Built in Swift 6 with zero runtime dependencies for Apple Silicon, Intel Mac, and Windows x64.

---

## Install

Requires **Antigravity Desktop 2.x** (macOS 13+ or Windows 10/11 x64).

### macOS (Apple Silicon & Intel)

**Homebrew (recommended):**

```sh
brew install ParsifalC/tap/agy-switcher
```

**Or install the latest binary directly:**

```sh
arch=$(uname -m)
curl -fsSL "https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-macos-${arch}.tar.gz" | tar -xz -C /tmp
mkdir -p ~/.local/bin && install -m 755 "/tmp/agy-switcher-macos-${arch}/agy-switcher" ~/.local/bin/agy-switcher
```

> Add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` if `~/.local/bin` is not in your `PATH`.

### Windows

**Scoop (recommended):**

```powershell
scoop bucket add parsifalc https://github.com/ParsifalC/scoop-bucket
scoop install parsifalc/agy-switcher
```

**Or download the zip archive directly:**

1. Download **[agy-switcher-windows-x86_64.zip](https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-windows-x86_64.zip)** (or browse [Releases](https://github.com/ParsifalC/agy-switcher/releases/latest) for archives and checksums).
2. Extract the full folder (keep bundled DLLs next to `agy-switcher.exe`), run `.\agy-switcher.exe` in PowerShell, or add the folder to your user `Path`.

---

## Quick Start (30 seconds)

```sh
# 1. Sign in to your first account in Antigravity, then save it
agy-switcher save "Personal"

# 2. Add a second account (saves current -> clears local login -> opens sign-in -> auto-saves)
agy-switcher add "Work"

# 3. Switch anytime
agy-switcher list              # Show saved accounts, active identity, and index numbers
agy-switcher switch "Personal" # Switch by name, index (switch 1), or UUID
agy-switcher back              # Switch back to the previous account
```

> [!IMPORTANT]
> Use `agy-switcher add` instead of clicking **Sign out** in Antigravity, so the client does not instruct the server to revoke your first account's refresh token.

---

## Commands

| Command | Description |
| --- | --- |
| `agy-switcher` / `list` | List saved accounts, active account, and recovery status |
| `agy-switcher save [name]` | Save or refresh the currently signed-in account |
| `agy-switcher add [name]` | Non-revoking flow to sign in and auto-save another account |
| `agy-switcher switch <name\|index\|uuid>` | Stop Antigravity, restore target credentials, and relaunch |
| `agy-switcher rename <name\|index\|uuid> <new-name>` | Rename a saved account |
| `agy-switcher remove <name\|index\|uuid>` | Remove a saved account from the vault without signing out (alias: `rm`) |
| `agy-switcher export [--force] <file> [account...]` | Export all or selected accounts to a passphrase-encrypted file |
| `agy-switcher import [--replace] <file>` | Import accounts from an encrypted export file (skips existing identities by default) |
| `agy-switcher back` | Restore the previous account before the last switch (alias: `undo`) |
| `agy-switcher recover` | Recover from an interrupted switch transaction |

---

## Technical & Platform Details

<details>
<summary>Storage, security, cross-device migration & building from source</summary>

- **Vault storage**: macOS stores the account vault in Keychain (`com.parsifalc.agy-switcher` / `vault-v1`); Windows stores a per-user DPAPI-encrypted vault at `%LOCALAPPDATA%\Agy Switcher\vault-v1.dpapi`.
- **Multi-store sync (Legacy & Unified Session)**: Each snapshot captures both Antigravity's legacy stores (macOS Keychain `gemini` / `antigravity`, Windows Credential Manager `gemini:antigravity`, fallback `~/.gemini/jetski-standalone-oauth-token`) and Unified Session stores (Desktop 2.43+: `gemini` / `antigravity-unified`, `gemini:antigravity-unified`, fallback `~/.gemini/jetski-standalone-oauth-token-unified`, and marker `~/.gemini/antigravity-unified-session`).
- **Recovery journal**: Before modifying credentials, `agy-switcher` waits for Antigravity and its background `language_server` to exit, persists a recovery journal, writes and reads back the target credentials, and verifies relaunch before committing. If anything fails, it automatically rolls back (or can be restored manually via `agy-switcher recover`).
- **Cross-device migration (`export` / `import`)**: Encrypted with PBKDF2-HMAC-SHA256 (600,000 iterations) + AES-256-GCM (written with mode `0600` on macOS) and interoperable between macOS and Windows. Importing skips already-saved identities by default (`--replace` overwrites credentials) and disambiguates colliding names. Avoid clicking **Sign out** in Antigravity on any machine sharing a refresh token, as that revokes it server-side.
- **Windows background mode & custom path**: If `Run in background` is enabled in Antigravity, quit from the tray menu before switching. Custom install locations can be set via `AGY_DESKTOP_PATH`.
- **macOS signing note**: Release binaries are ad-hoc signed (not Apple notarized). Shared `gemini` / `antigravity` and `gemini` / `antigravity-unified` Keychain items are accessed via `/usr/bin/security` to avoid ACL conflicts with Antigravity Desktop.
- **Build from source** (Swift 6; on Windows, Visual Studio 2022 C++ Build Tools + Windows SDK):
  ```sh
  git clone https://github.com/ParsifalC/agy-switcher.git
  cd agy-switcher
  swift test
  swift build -c release
  ```

</details>

---

## License & Acknowledgments

- **Community Support**: Thanks to [LinuxDo](https://linux.do) for the support.
- **License**: MIT License — see [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES). Storage and recovery design inspired by `shengyy/orbitswitch` and `ismaelsoilet/antigravity-account-switcher`.
