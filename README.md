# agy-switcher

macOS 上的极简 Antigravity Desktop 账号切换命令行工具。保存登录过的账号，之后通过名称或序号切换，支持回退和失败恢复。

## 安装

需要 macOS 13 或更新版本、Swift 6 工具链，以及安装在 `/Applications` 或 `~/Applications` 的 Antigravity Desktop 2.x。开发时核对的本机版本为 2.37.0。

```sh
git clone git@github.com:ParsifalC/agy-switcher.git
cd agy-switcher
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/agy-switcher "$HOME/.local/bin/agy-switcher"
```

将 `~/.local/bin` 加入 shell 的 `PATH` 后即可直接使用 `agy-switcher`。也可以直接运行项目中的 `.build/release/agy-switcher`。首次读取或保存账号时，macOS 可能要求允许访问对应的钥匙串条目。

## 保存两个账号

在 Antigravity 中登录第一个账号后运行

```sh
agy-switcher save "个人"
```

在 Antigravity 中登录第二个账号后运行

```sh
agy-switcher save "工作"
```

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

账号库及恢复日志存储在本机钥匙串的 `com.parsifalc.agy-switcher` 服务、`vault-v1` 条目中。工具输出包括账号名称和状态。

每份登录快照包含 Antigravity 的 `gemini` / `antigravity` 钥匙串条目和 `~/.gemini/jetski-standalone-oauth-token` 文件的原始内容及存在状态。文件写入使用原子替换及 `0600` 权限。恢复流程同时还原两处存储。

## 开发验证

```sh
swift test
```

测试使用合成账号和故障注入，覆盖保存、切换、回退、日志持久化、启动失败、回滚失败、并发互斥以及命令参数处理。

## 实现参考

存储与进程处理参考了 OrbitSwitch 的 `832ae20c5f515d35890788d9267e24d4a1ce2608` 提交，逐存储恢复方案参考了 ismaelsoilet/antigravity-account-switcher 的 `f71a30bf3aa3a05a92d05f6eeb3aceae0f058209` 提交，并与本机 Desktop 2.37.0 的安装结构核对。Swift 实现和本项目的事务测试位于 `Sources` 与 `Tests`。
