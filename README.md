# Claude Code Termux 安装脚本（musl 原生方案）

让 Claude Code **原生运行在 Termux (Android)** 上：不装 glibc、不开 proot、不需要 root。
直接使用 Anthropic 官方的 `linux-arm64-musl` 构建，配上一个约 700KB 的 musl 加载器即可。

> 2026-11 重写：旧版基于 Termux 第三方 glibc 源（glibc-repo + patchelf 改 glibc 解释器），
> 依赖链脆弱、Claude 官方更新后反复失效，已整体切换为 musl 原生方案。

## 为什么需要这个脚本？

Claude Code 官方二进制面向 glibc / musl 的常规 Linux 发行版编译，而 Termux 使用
Android 的 Bionic libc，并且没有 `/lib`、`/etc` 等标准 Linux 目录，直接运行必然报错。

官方的 `linux-arm64-musl` 构建**并不是静态链接**（`file` 显示 dynamically linked，
`NEEDED: libc.musl-aarch64.so.1`）——但它只依赖 musl libc 这一个库，而 musl 的
动态加载器本身就是 libc。所以只需：

1. 从 Alpine 官方源取一份 `ld-musl-aarch64.so.1`（约 700KB）放进 `$PREFIX/lib`
2. `patchelf --set-interpreter` 把二进制的 ELF 解释器指过去
3. 完成。二进制在 Termux 里原生运行，加载器会自己满足 `libc.musl-aarch64.so.1` 依赖

相比旧方案的优势：

| | 旧方案（glibc） | 新方案（musl） |
| --- | --- | --- |
| 依赖 | 第三方 glibc-repo（约 400MB，易损坏） | Termux 官方源 patchelf + Alpine 700KB 加载器 |
| LD_PRELOAD 冲突 | 常见崩溃来源 | 运行前清空即可 |
| 启动 | glibc 运行时开销 | 原生，~150ms 级 |
| 更新被重置 | 补丁失效 | wrapper 自动重新修补 |

## DNS：唯一真正的坑（已内置解决）

musl 的域名解析只读 `/etc/resolv.conf`，Android 没有这个文件（无 root 无法创建），
musl 会退回查询 `127.0.0.1:53`，表现为卡在联网检查。只有 Bionic 进程才能使用
Android 的系统 DNS。本脚本按以下优先级处理：

1. **你已有代理**（clash / v2ray 等）：保持 `HTTPS_PROXY` 环境变量导出状态即可，
   安装脚本和 wrapper 都会自动跳过本地代理，DNS 由你的代理解析
2. **本地 DNS 代理（默认）**：脚本安装一个约 200 行的 HTTP CONNECT 代理
   （C 源码内嵌在 install.sh 里，安装时用 `cc` 编译；无编译器时运行时回退 node 版）。
   它用 Bionic 的 `getaddrinfo` 走 Android 系统 DNS，`claude` 命令的 wrapper
   会在每次会话自动拉起它并设置 `HTTPS_PROXY`，会话结束自动退出
3. **什么都没有**：安装时会明确提示三种解决办法（`pkg install clang` /
   `pkg install node` / 导出自己的 `HTTPS_PROXY`）

## 使用方法

在 Termux 中一键安装：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/masgzy/claude-code-termux/main/install.sh)
```

国内网络可以走镜像加速（前缀按自己常用的 gh-proxy 改）：

```bash
bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/masgzy/claude-code-termux/main/install.sh)
```

安装完成后执行：

```bash
source ~/.bashrc
claude
```

指定版本安装：`bash install.sh 2.1.332`。升级同理——**直接重跑安装脚本**
（claude 自带的自动更新已禁用，原因见下方 FAQ）。

## 系统要求

- Termux（建议 F-Droid / GitHub 版），`uname -m` 为 `aarch64` 或 `x86_64`
- 约 1GB 可用空间（下载 + 安装各约 380MB）
- `curl`、`tar`、`patchelf`（缺失时自动经 `pkg` 安装，patchelf 只有几百 KB）
- Claude 账号
- 可选：`clang`（约 190MB，编译 C 版 DNS 代理）或 `node`（约 90MB，运行 JS 版代理），
  或导出自己的 `HTTPS_PROXY`

## 非 Termux 环境

与官方脚本行为一致，支持 macOS / Linux（含真正的 musl 发行版如 Alpine，
会自动选择 musl 平台，无需任何修补）。

## 安装了什么、怎么卸载

| 路径 | 内容 |
| --- | --- |
| `~/.local/bin/claude` | 修补后的官方 musl 二进制（真实文件，非符号链接） |
| `$PREFIX/lib/ld-musl-<arch>.so.1` | Alpine 的 musl 加载器 |
| `$PREFIX/libexec/claude-code-termux/` | DNS 代理（源码 + 编译产物） |
| `~/.claude/settings.json` | `env.DISABLE_AUTOUPDATER=1` |
| `~/.bashrc` | PATH 一行 + `claude()` 自修复 wrapper（有标记块） |

卸载：删除上述文件，并去掉 `~/.bashrc` 中 `# >>> claude-code-termux` 到
`# <<< claude-code-termux` 的整块（以及 PATH 那一行）。

## 自修复机制（核心）

`~/.bashrc` 里的 `claude()` wrapper 每次启动时：

1. 用 patchelf 检查 `~/.local/bin/claude` 的 ELF 解释器
2. 若被官方更新重置回 `/lib/ld-musl-*`（更新会重新下载二进制并抹掉补丁）→ 自动重新修补
3. 若发现解释器是 `ld-linux-*`（glibc 构建）→ 拒绝启动并提示重跑安装脚本
   （musl 加载器带不动 glibc 二进制，硬跑只会段错误）
4. 无 `HTTPS_PROXY` 时拉起本地 DNS 代理，本次 claude 退出后代理一并退出
   （Ctrl+C 中断留下的孤儿代理会在下次启动时被清理）

## FAQ

**为什么禁用了 claude 的自动更新？**
claude 内置更新器判断平台时检测不到 Termux 上的 musl 环境，会误下载 glibc 构建并
替换掉修补好的二进制。所以脚本写入了 `DISABLE_AUTOUPDATER=1`（settings.json +
wrapper 环境变量双保险），更新统一走"重跑安装脚本"，版本可控、补丁不丢。

**claude 更新/重装后跑不动了？**
wrapper 检测到 glibc 构建会给出提示，重跑一遍安装脚本即可恢复 musl 版本。

**和 proot-distro 方案比呢？**
proot 里跑 Ubuntu + Claude Code 完整可用，但要 2GB+ 空间、启动和 IO 都有 ptrace
翻译开销。本方案原生执行、秒级启动、无翻译层；代价是 DNS 需要上面那套本地代理。
两者可以共存（`~/.local/bin/claude` 备份后可随时切回）。

**为什么不用 `claude install` 命令安装？**
新版 `claude install` 会在设备上**重新下载一遍** 386MB 二进制、把
`~/.local/bin/claude` 变成指向 `versions/` 的符号链接、并重置 ELF 解释器——
流量翻倍且补丁必丢。脚本改为直接安装已校验的修补产物，一步到位。

**安全方面？**
- 二进制经官方 manifest 的 SHA256 校验后才会执行
- musl 加载器来自 Alpine 官方 CDN（HTTPS，多镜像回退），安装后做 ELF 魔数与运行自检
- DNS 代理只监听 127.0.0.1。注意 Android 的 loopback 为全机共享，介意的话可
  自行在代理层加 token（参考社区同类项目），或直接用自己的 `HTTPS_PROXY`

## 展示

![自修复图片](https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/masgzy/claude-code-termux/main/repair.jpg)

wrapper 启动时自动检测并修补解释器（图为旧版 glibc 方案输出，机制相同）。

## 致谢

- [Anthropic](https://www.anthropic.com/) — 官方构建与发布渠道
- [Alpine Linux](https://alpinelinux.org/) — musl 加载器来源
- 社区里最先验证“官方 musl 构建 + 独立 musl 加载器”原生方案的先行者
  （如 claude-code-termux-musl 等项目），本脚本的 DNS 代理思路亦受其启发

## License

同仓库 LICENSE。
