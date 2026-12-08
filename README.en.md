<div align="center">

# agy-switcher

**Fast CLI account switcher for Google Antigravity Desktop (macOS & Windows)**

Switch multiple Antigravity accounts without signing out, revoking refresh tokens, or fighting repeated macOS Keychain prompts.

[![Release](https://img.shields.io/github/v/release/ParsifalC/agy-switcher?style=flat-square)](https://github.com/ParsifalC/agy-switcher/releases/latest)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows-blue?style=flat-square)](#install)
[![License](https://img.shields.io/github/license/ParsifalC/agy-switcher?style=flat-square)](LICENSE)

[简体中文](README.md) · English

</div>

---

## Highlights

- **Multi-account switching in one command**: Save multiple Google Antigravity Desktop accounts and switch by name, index, or UUID.
- **Non-revoking account onboarding**: `agy-switcher add` clears only local credentials so your previous account's refresh token stays valid.
- **No repeated macOS Keychain prompts**: Reads and writes Antigravity's shared Keychain entry through `/usr/bin/security` so ACLs stay aligned with Antigravity Desktop.
- **Transactional safety**: Journals state before mutating credentials, verifies readback and restart, and rolls back automatically on failure.

---

## Install

Requires **Antigravity Desktop 2.x** (macOS 13+ or Windows 10/11 x64).

### macOS (Apple Silicon & Intel)

```sh
arch=$(uname -m)
curl -fsSL "https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-macos-${arch}.tar.gz" | tar -xz -C /tmp
mkdir -p ~/.local/bin && install -m 755 "/tmp/agy-switcher-macos-${arch}/agy-switcher" ~/.local/bin/agy-switcher
```

> Add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` if `~/.local/bin` is not in your `PATH`.

### Windows

1. Download **[agy-switcher-windows-x86_64.zip](https://github.com/ParsifalC/agy-switcher/releases/latest/download/agy-switcher-windows-x86_64.zip)** (or browse [Releases](https://github.com/ParsifalC/agy-switcher/releases/latest)).
2. Extract the full folder (keep the bundled DLLs next to `agy-switcher.exe`), run `.\agy-switcher.exe` in PowerShell, or add the folder to your user `Path`.

---

## Quick Start

```sh
# 1. Sign in to your first account in Antigravity, then save it
agy-switcher save "Personal"

# 2. Add a second account (saves current → clears local login → opens sign-in → auto-saves)
agy-switcher add "Work"

# 3. Switch anytime
agy-switcher list              # Show saved accounts and index numbers
agy-switcher switch "Personal" # Switch by name, index (switch 1), or UUID
agy-switcher back              # Switch back to the previous account
```

> [!IMPORTANT]
> Use `agy-switcher add` instead of clicking **Sign out** in Antigravity, so Antigravity does not revoke your first account's refresh token on the server.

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
| `agy-switcher export [--force] <file> [account...]` | Export all or selected accounts to a passphrase-encrypted file (cross-device) |
| `agy-switcher import [--replace] <file>` | Import accounts from an encrypted export file (skips existing identities by default) |
| `agy-switcher back` | Restore the previous account before the last switch (alias: `undo`) |
| `agy-switcher recover` | Recover from an interrupted switch transaction |

---

## More Details

<details>
<summary>Platform notes & building from source</summary>

- **Windows background mode**: If `Run in background` is enabled in Antigravity, quit it from the tray menu before switching. Custom install paths can be configured with `AGY_DESKTOP_PATH`.
- **Cross-device migration (`export` / `import`)**: Export files are encrypted with PBKDF2-HMAC-SHA256 (600,000 iterations) + AES-256-GCM (mode `0600` on macOS) and work across macOS and Windows. Importing skips already-saved identities by default (pass `--replace` to overwrite credentials), auto-disambiguates colliding names, and lets you switch immediately with `agy-switcher switch <name>`. Avoid clicking **Sign out** in Antigravity on any device sharing a refresh token, as that revokes it on the server.
- **Storage**: macOS stores the vault in Keychain (`com.parsifalc.agy-switcher` / `vault-v1`); Windows stores a DPAPI-encrypted vault in `%LOCALAPPDATA%\Agy Switcher\vault-v1.dpapi`.
- **Build from source** (Swift 6):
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
- **License**: MIT License — see [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES).
