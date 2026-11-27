#!/usr/bin/env bash
#
# Claude Code Termux 安装脚本（musl 原生方案）
#
# 在官方安装脚本基础上增加 Termux (Android) 环境支持。
#
# 旧方案（glibc-repo + patchelf 改 glibc 解释器）已废弃，原因：
#   - 依赖第三方 glibc 软件源，包经常损坏、随 Termux 版本漂移
#   - LD_PRELOAD 与 bionic 冲突，需要各种修补
#   - Claude Code 新版的 install/更新流程会重新下载并重置二进制，
#     解释器补丁反复失效
#
# 新方案直接使用官方 linux-*-musl 构建（与 Alpine 同源）：
#   - musl 二进制只动态依赖 musl libc 一个库（musl 的加载器本身就是 libc）
#   - 从 Alpine 官方源取约 700KB 的 musl 加载器放进 $PREFIX/lib
#   - patchelf 把 ELF 解释器指过去即可原生运行，无需 glibc / proot
#   - DNS 问题（musl 只读 /etc/resolv.conf，Android 上不存在）由
#     本地 HTTP CONNECT 代理解决：代理用 bionic 的 getaddrinfo 走
#     Android 系统 DNS，claude 进程通过 HTTPS_PROXY 隧道出去
#
# 用法: bash install.sh [stable|latest|版本号]
#       Termux 用户建议通过一键脚本运行（见 README.md）
#
# 致谢: Anthropic 官方构建与发布渠道、Alpine musl、以及社区里
#       最先验证 "musl 构建 + 独立加载器" 原生方案的先行者们。

set -e

# 解析命令行参数
TARGET="$1"  # 可选的目标参数

# 如果提供了目标参数则进行验证
if [[ -n "$TARGET" ]] && [[ ! "$TARGET" =~ ^(stable|latest|[0-9]+\.[0-9]+\.[0-9]+(-[^[:space:]]+)?)$ ]]; then
    echo "❌ 用法: $0 [stable|latest|版本号]" >&2
    exit 1
fi

DOWNLOAD_BASE_URL="https://downloads.claude.ai/claude-code-releases"
DOWNLOAD_DIR="$HOME/.claude/downloads"

echo ""
echo "🚀 开始安装 Claude Code..."
echo ""

# 检查必需的依赖
echo "🛠  检查依赖项..."
DOWNLOADER=""
if command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
    echo "   ✅ 找到下载工具: curl"
elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
    echo "   ✅ 找到下载工具: wget"
else
    echo "   ❌ 需要安装 curl 或 wget，但两者均未安装" >&2
    exit 1
fi

# 检查 jq 是否可用（可选）
HAS_JQ=false
if command -v jq >/dev/null 2>&1; then
    HAS_JQ=true
    echo "   ✅ 找到 JSON 解析工具: jq"
else
    echo "   ⚠️ 未找到 jq，将使用 bash 正则解析（建议安装 jq）"
fi

# 下载函数，兼容 curl 和 wget
# $1: url
# $2: output (可选)
# $3: show_progress (可选, 传入 "true" 显示清爽进度条)
download_file() {
    local url="$1"
    local output="$2"
    local show_progress="${3:-false}"

    if [ "$DOWNLOADER" = "curl" ]; then
        local opts="-fsSL"
        if [ "$show_progress" = "true" ]; then
            opts="-fL -#" # -# 显示简单的 # 号进度条
        fi
        if [ -n "$output" ]; then
            curl $opts -o "$output" "$url"
        else
            curl $opts "$url"
        fi
    elif [ "$DOWNLOADER" = "wget" ]; then
        local opts="-q"
        if [ "$show_progress" = "true" ]; then
            opts="-q --show-progress" # 只显示进度条，不显示冗余头部
        fi
        if [ -n "$output" ]; then
            wget $opts -O "$output" "$url"
        else
            wget $opts -O - "$url"
        fi
    else
        return 1
    fi
}

# 简单的 JSON 解析器，用于在 jq 不可用时提取校验和
get_checksum_from_manifest() {
    local json="$1"
    local platform="$2"

    # 将 JSON 规范化为单行并提取校验和
    json=$(echo "$json" | tr -d '\n\r\t' | sed 's/ \+/ /g')

    # 使用 bash 正则表达式提取平台的校验和
    if [[ $json =~ \"$platform\"[^}]*\"checksum\"[[:space:]]*:[[:space:]]*\"([a-f0-9]{64})\" ]]; then
        echo "${BASH_REMATCH[1]}"
        return 0
    fi

    return 1
}

# 检测平台
echo ""
echo "🔍 检测系统环境..."
case "$(uname -s)" in
    Darwin) os="darwin" ;;
    Linux) os="linux" ;;
    MINGW*|MSYS*|CYGWIN*) echo "   ❌ 此脚本不支持 Windows。请参阅 https://code.claude.com/docs 了解安装选项。" >&2; exit 1 ;;
    *) echo "   ❌ 不支持的操作系统：$(uname -s)。请参阅 https://code.claude.com/docs 了解支持的平台。" >&2; exit 1 ;;
esac

case "$(uname -m)" in
    x86_64|amd64) arch="x64" ;;
    arm64|aarch64) arch="arm64" ;;
    *) echo "   ❌ 不支持的架构：$(uname -m)" >&2; exit 1 ;;
esac

echo "   - 操作系统: $os"
echo "   - 系统架构: $arch"

# 检测 macOS 上的 Rosetta 2
if [ "$os" = "darwin" ] && [ "$arch" = "x64" ]; then
    if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = "1" ]; then
        arch="arm64"
        echo "   🔄 检测到 Rosetta 2 环境，已切换为原生 arm64 架构"
    fi
fi

# ===== Termux (Android) 环境检测 =====
IS_TERMUX=0
MUSL_ARCH=""
MUSL_LOADER=""
TERMUX_LIBEXEC=""

if [ -n "$TERMUX_VERSION" ] && [ "$os" = "linux" ]; then
    IS_TERMUX=1
    echo "   📱 检测到 Termux (Android) 环境"
    if [ -z "$PREFIX" ] || [ ! -d "$PREFIX" ]; then
        echo "   ❌ 未检测到有效的 \$PREFIX，请确认在 Termux 中运行" >&2
        exit 1
    fi
    case "$(uname -m)" in
        aarch64) MUSL_ARCH="aarch64" ;;
        x86_64)  MUSL_ARCH="x86_64"  ;;
        *)
            echo "   ❌ Termux 架构 $(uname -m) 暂不支持（官方仅提供 aarch64 / x86_64 的 musl 构建）" >&2
            exit 1
            ;;
    esac
    MUSL_LOADER="$PREFIX/lib/ld-musl-$MUSL_ARCH.so.1"
    TERMUX_LIBEXEC="$PREFIX/libexec/claude-code-termux"
fi

# 平台标识
if [ "$IS_TERMUX" = "1" ]; then
    # Termux 是 bionic libc，但安装后用 musl 加载器原生运行 musl 构建，
    # 所以这里强制选择 musl 平台
    platform="linux-${arch}-musl"
elif [ "$os" = "linux" ]; then
    if [ -f /lib/libc.musl-x86_64.so.1 ] || [ -f /lib/libc.musl-aarch64.so.1 ] || ldd /bin/ls 2>&1 | grep -q musl; then
        platform="linux-${arch}-musl"
    else
        platform="linux-${arch}"
    fi
else
    platform="${os}-${arch}"
fi

echo "   - 平台标识: $platform"

# ===== Termux 专属准备: patchelf + musl 加载器 + DNS 代理 =====

# 从 Alpine 官方源下载 musl 加载器（加载器即 libc，一个文件就够）
fetch_musl_loader() {
    local tmp
    tmp="$(mktemp -d)"

    # 镜像列表：官方源 + 国内镜像（可用 ALPINE_MIRROR 环境变量覆盖）
    local mirrors="${ALPINE_MIRROR:-}"
    if [ -z "$mirrors" ]; then
        mirrors="https://dl-cdn.alpinelinux.org https://mirrors.tuna.tsinghua.edu.cn https://mirrors.ustc.edu.cn"
    fi
    # v3.22 已验证包含 musl-1.2.5；latest-stable 作为后续兜底
    local branches="v3.22 latest-stable"

    local m b url apk_name
    for b in $branches; do
        for m in $mirrors; do
            url="$m/alpine/$b/main/$MUSL_ARCH/"
            echo "   ⬇️  尝试从 $url 获取 musl 加载器..."
            # .apk 是拼接的 gzip 流，tar 能读出其中的文件段
            apk_name="$(download_file "$url" 2>/dev/null | sed -n 's/.*href="\(musl-[0-9][^"]*\.apk\)".*/\1/p' | head -n1)"
            if [ -z "$apk_name" ] && [ "$b" = "v3.22" ]; then
                apk_name="musl-1.2.5-r13.apk" # 目录抓取失败时的已知兜底
            fi
            if [ -z "$apk_name" ]; then
                continue
            fi
            if download_file "$url$apk_name" "$tmp/musl.apk"; then
                tar -xzf "$tmp/musl.apk" -C "$tmp" 2>/dev/null || true
                if [ -f "$tmp/lib/ld-musl-$MUSL_ARCH.so.1" ]; then
                    mkdir -p "$PREFIX/lib"
                    install -m 755 "$tmp/lib/ld-musl-$MUSL_ARCH.so.1" "$MUSL_LOADER"
                    rm -rf "$tmp"
                    return 0
                fi
            fi
        done
    done
    rm -rf "$tmp"
    return 1
}

if [ "$IS_TERMUX" = "1" ]; then
    echo ""
    echo "🔧 准备 Termux 运行环境（musl 方案，无需 glibc）..."

    # 1. patchelf（Termux 官方源，体积很小）
    if ! command -v patchelf >/dev/null 2>&1; then
        echo "   📦 安装 patchelf..."
        if ! pkg install -y patchelf >/dev/null 2>&1; then
            echo "   ❌ patchelf 安装失败，请手动执行: pkg install patchelf" >&2
            exit 1
        fi
    fi
    echo "   ✅ patchelf 就绪: $(command -v patchelf)"

    # 2. musl 加载器
    if [ -x "$MUSL_LOADER" ]; then
        echo "   ✅ musl 加载器已存在: $MUSL_LOADER"
    else
        if ! fetch_musl_loader; then
            echo "   ❌ 无法从 Alpine 镜像获取 musl 加载器" >&2
            echo "      可尝试: ALPINE_MIRROR=https://mirrors.tuna.tsinghua.edu.cn bash install.sh" >&2
            exit 1
        fi
        echo "   ✅ 已安装 musl 加载器: $MUSL_LOADER ($(du -k "$MUSL_LOADER" | cut -f1)KB)"
    fi

    # 3. 加载器完整性检查：必须是 ELF，且能实际运行
    if [ "$(head -c 4 "$MUSL_LOADER" | od -An -tx1 | tr -d ' \n')" != "7f454c46" ]; then
        echo "   ❌ $MUSL_LOADER 不是有效的 ELF 文件，请删除后重跑安装脚本" >&2
        exit 1
    fi
    if ! "$MUSL_LOADER" --version 2>&1 | head -n1 | grep -q "musl libc"; then
        echo "   ❌ musl 加载器自检失败（$MUSL_LOADER --version 无输出）" >&2
        exit 1
    fi
    echo "   ✅ 加载器自检通过: $($MUSL_LOADER --version 2>&1 | sed -n '2p')"

    # 4. DNS 代理
    #    musl 只读 /etc/resolv.conf，Android 没有该文件（无法无 root 创建），
    #    musl 会退回查询 127.0.0.1:53 导致解析超时。代理用 bionic 的
    #    getaddrinfo（Android 系统 DNS）代为解析，claude 经 HTTPS_PROXY 隧道出网。
    #    已导出 HTTPS_PROXY 的用户（如本机 clash）不需要代理，会自动跳过。
    echo "   🌐 配置 DNS 代理（解决 Android 无 /etc/resolv.conf 的问题）..."
    mkdir -p "$TERMUX_LIBEXEC"

    cat > "$TERMUX_LIBEXEC/dns-proxy.c" <<'EOF_DNS_PROXY_C'
/*
 * claude-dns-proxy.c — Termux 上为 musl 版 Claude Code 修复 DNS 的
 * 极简 HTTP CONNECT 代理。
 *
 * 背景：Claude Code 的 musl 构建用 musl libc 解析域名，而 musl 只读
 * /etc/resolv.conf。Android 没有这个文件（无 root 无法创建），musl 会
 * 退回查询 127.0.0.1:53，域名解析因此超时。本程序用 bionic 的
 * getaddrinfo（走 Android 系统 DNS）代为解析，claude 进程把流量经
 * HTTPS_PROXY 从本代理转发出去。
 *
 * 用法: dns-proxy [端口]
 *   端口缺省 0 = 内核分配随机端口；实际端口号打印到 stdout 第一行。
 *   仅监听 127.0.0.1，只支持 CONNECT 隧道（claude 的流量全是 https）。
 *   每个连接 fork 一个子进程，阻塞式转发；子进程随父进程退出而终止
 *   (prctl PDEATHSIG)，父进程随启动它的 shell 退出而终止。
 *
 * 编译: cc -O2 -o dns-proxy dns-proxy.c
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#define HEADER_MAX        16384
#define BUF_SIZE          65536
#define CONNECT_TIMEOUT_MS 10000
#define LISTEN_BACKLOG     64

static int write_all(int fd, const char *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) { off += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

/* 读取请求头，直到出现 \r\n\r\n。返回字节数，失败返回 -1。 */
static int read_headers(int fd, char *buf, int cap)
{
    int len = 0;
    while (len < cap - 1) {
        ssize_t n = recv(fd, buf + len, (size_t)(cap - 1 - len), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        len += (int)n;
        buf[len] = 0;
        if (strstr(buf, "\r\n\r\n")) return len;
    }
    return -1;
}

/* 解析 CONNECT 的目标 "host:port"（兼容 [IPv6]:port）。0 成功。 */
static int split_host_port(const char *s, char *host, size_t hostcap,
                           char *port, size_t portcap)
{
    const char *colon = strrchr(s, ':');
    if (!colon) return -1;

    if (s[0] == '[') {
        const char *close = strchr(s, ']');
        if (!close || close + 1 != colon) return -1;
        size_t hlen = (size_t)(close - s - 1);
        if (hlen == 0 || hlen >= hostcap) return -1;
        memcpy(host, s + 1, hlen);
        host[hlen] = 0;
    } else {
        if (strchr(s, ':') != colon) return -1; /* 裸 IPv6 地址没有端口 */
        size_t hlen = (size_t)(colon - s);
        if (hlen == 0 || hlen >= hostcap) return -1;
        memcpy(host, s, hlen);
        host[hlen] = 0;
    }

    size_t plen = strlen(colon + 1);
    if (plen == 0 || plen >= portcap) return -1;
    strcpy(port, colon + 1);
    for (const char *p = port; *p; p++)
        if (*p < '0' || *p > '9') return -1;
    return 0;
}

/* 用 bionic 的 getaddrinfo 解析并连接上游。成功返回 fd。 */
static int connect_upstream(const char *host, const char *port)
{
    struct addrinfo hints, *res = NULL, *ai;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &hints, &res) != 0 || !res) return -1;

    int fd = -1;
    for (ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, SOCK_STREAM | SOCK_NONBLOCK, 0);
        if (fd < 0) continue;
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) break;
        if (errno != EINPROGRESS) { close(fd); fd = -1; continue; }
        struct pollfd pf = { .fd = fd, .events = POLLOUT };
        int rc = poll(&pf, 1, CONNECT_TIMEOUT_MS);
        if (rc > 0) {
            int err = 0;
            socklen_t el = sizeof err;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0)
                break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);

    if (fd >= 0) {
        /* 恢复阻塞模式 + 关闭 Nagle，降低流式输出的延迟 */
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    }
    return fd;
}

/* 双向转发，直到任一方向出错或双方都收到 EOF。 */
static void relay(int a, int b)
{
    static char buf[BUF_SIZE];
    int eof_a = 0, eof_b = 0;

    for (;;) {
        if (eof_a && eof_b) return;
        struct pollfd pf[2];
        pf[0].fd = a; pf[0].events = eof_a ? 0 : POLLIN;
        pf[1].fd = b; pf[1].events = eof_b ? 0 : POLLIN;
        int rc = poll(pf, 2, -1);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return;
        }

        if (!eof_a && (pf[0].revents & (POLLIN | POLLHUP))) {
            ssize_t n = recv(a, buf, sizeof buf, 0);
            if (n == 0) { eof_a = 1; shutdown(b, SHUT_WR); continue; }
            if (n < 0) {
                if (errno == EINTR) continue;
                return;
            }
            if (write_all(b, buf, (size_t)n) < 0) return;
        }
        if (!eof_b && (pf[1].revents & (POLLIN | POLLHUP))) {
            ssize_t n = recv(b, buf, sizeof buf, 0);
            if (n == 0) { eof_b = 1; shutdown(a, SHUT_WR); continue; }
            if (n < 0) {
                if (errno == EINTR) continue;
                return;
            }
            if (write_all(a, buf, (size_t)n) < 0) return;
        }
    }
}

static void refuse(int fd, const char *status)
{
    char msg[160];
    int n = snprintf(msg, sizeof msg,
                     "HTTP/1.1 %s\r\nConnection: close\r\n\r\n", status);
    if (n > 0) (void)!write_all(fd, msg, (size_t)n);
}

int main(int argc, char **argv)
{
    int want_port = 0;
    if (argc > 1) {
        want_port = atoi(argv[1]);
        if (want_port < 0 || want_port > 65535) {
            fprintf(stderr, "dns-proxy: invalid port %s\n", argv[1]);
            return 2;
        }
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);
    /* 父进程随启动它的 shell 退出而终止，避免孤儿进程 */
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    if (getppid() == 1) return 0;

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) { perror("socket"); return 1; }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)want_port);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof addr) < 0) {
        perror("bind");
        return 1;
    }
    if (listen(lfd, LISTEN_BACKLOG) < 0) { perror("listen"); return 1; }

    socklen_t alen = sizeof addr;
    if (getsockname(lfd, (struct sockaddr *)&addr, &alen) < 0) {
        perror("getsockname");
        return 1;
    }
    printf("%u\n", (unsigned)ntohs(addr.sin_port));
    fflush(stdout);

    for (;;) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        pid_t pid = fork();
        if (pid < 0) {
            close(cfd);
            continue;
        }
        if (pid > 0) {       /* 父进程：继续接受连接 */
            close(cfd);
            continue;
        }

        /* 子进程：处理一条 CONNECT 隧道，父进程退出时一并终止 */
        close(lfd);
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() == 1) _exit(0);

        char hdr[HEADER_MAX];
        if (read_headers(cfd, hdr, sizeof hdr) < 0) {
            refuse(cfd, "400 Bad Request");
            _exit(0);
        }

        char method[16], target[512], version[16];
        if (sscanf(hdr, "%15s %511s %15s", method, target, version) != 3) {
            refuse(cfd, "400 Bad Request");
            _exit(0);
        }
        if (strcmp(method, "CONNECT") != 0) {
            /* 本代理只做 CONNECT 隧道（claude 的流量全部是 https） */
            refuse(cfd, "405 Method Not Allowed");
            _exit(0);
        }

        char host[256], port[8];
        if (split_host_port(target, host, sizeof host, port, sizeof port) != 0) {
            refuse(cfd, "400 Bad Request");
            _exit(0);
        }

        int ufd = connect_upstream(host, port);
        if (ufd < 0) {
            refuse(cfd, "502 Bad Gateway");
            _exit(0);
        }

        static const char established[] =
            "HTTP/1.1 200 Connection established\r\n\r\n";
        if (write_all(cfd, established, sizeof established - 1) < 0) {
            close(ufd);
            _exit(0);
        }

        int cone = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &cone, sizeof cone);
        relay(cfd, ufd);
        _exit(0);
    }
    return 0;
}
EOF_DNS_PROXY_C

    cat > "$TERMUX_LIBEXEC/dns-proxy.js" <<'EOF_DNS_PROXY_JS'
#!/usr/bin/env node
/*
 * claude-dns-proxy.js — dns-proxy.c 的 node 后备实现。
 *
 * 没有编译器（clang）时，wrapper 会用 node 运行本文件。功能与 C 版一致：
 * 监听 127.0.0.1 的随机端口，端口打印到 stdout 第一行，只支持 CONNECT。
 * node 的 net.connect 用 getaddrinfo 解析域名 —— 在 Termux 上即走
 * Android 系统 DNS，正好绕开 musl 读不到 /etc/resolv.conf 的问题。
 *
 * 用法: node dns-proxy.js [端口]
 */
'use strict';
const http = require('http');
const net = require('net');

const port = parseInt(process.argv[2] || '0', 10);
const server = http.createServer((req, res) => {
    res.writeHead(405, { Connection: 'close' });
    res.end('CONNECT only\n');
});

server.on('connect', (req, sock, head) => {
    let host = req.url;
    let port = 443;
    const m = /^(\[[^\]]+\]|[^:]+):(\d+)$/.exec(req.url || '');
    if (!m) {
        sock.end('HTTP/1.1 400 Bad Gateway\r\nConnection: close\r\n\r\n');
        return;
    }
    host = m[1].replace(/^\[|\]$/g, '');
    port = parseInt(m[2], 10);

    const up = net.connect({ host, port }, () => {
        sock.write('HTTP/1.1 200 Connection established\r\n\r\n');
        if (head && head.length) up.write(head);
        sock.pipe(up);
        up.pipe(sock);
    });
    up.on('error', () => {
        sock.end('HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n');
    });
    sock.on('error', () => up.destroy());
});

server.on('error', (err) => {
    console.error('dns-proxy: ' + err.message);
    process.exit(1);
});

server.listen(port, '127.0.0.1', () => {
    console.log(server.address().port);
});

/* shell 退出后本进程会被 reparent 到 init，发现后自行退出，避免孤儿 */
setInterval(() => {
    if (process.ppid === 1) process.exit(0);
}, 2000).unref();
EOF_DNS_PROXY_JS

    # 优先编译 C 版（内存占用 ~3MB）；失败则运行时回退到 node 版
    rm -f "$TERMUX_LIBEXEC/dns-proxy"
    if command -v cc >/dev/null 2>&1; then
        if cc -O2 -o "$TERMUX_LIBEXEC/dns-proxy" "$TERMUX_LIBEXEC/dns-proxy.c" 2>/dev/null; then
            echo "   ✅ 已编译 DNS 代理（C 版，内存占用约 3MB）"
        else
            echo "   ⚠️ C 版 DNS 代理编译失败，运行时将回退到 node 版"
        fi
    fi
    if [ ! -x "$TERMUX_LIBEXEC/dns-proxy" ] && ! command -v node >/dev/null 2>&1; then
        echo "   ⚠️ 当前既无编译器也无 node，域名解析可能失败。任选其一解决："
        echo "      1) 已有本机代理（如 clash）：使用前 export HTTPS_PROXY=... 即可"
        echo "      2) pkg install clang 后重跑本脚本（编译 C 版代理，约 190MB）"
        echo "      3) pkg install node（约 90MB，运行 JS 版代理）"
    fi
fi

mkdir -p "$DOWNLOAD_DIR"

# 获取版本号 (静默下载小文件)
echo ""
echo "🌐 获取版本信息..."
if [[ "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    version="$TARGET"   # Termux 手动安装模式下直接安装指定版本
else
    version=$(download_file "$DOWNLOAD_BASE_URL/latest")
fi
echo "   ✅ 目标版本: $version"

# 下载清单并提取校验和 (静默下载小文件)
echo "   📄 正在下载清单文件..."
manifest_json=$(download_file "$DOWNLOAD_BASE_URL/$version/manifest.json")

# 如果 jq 可用，则使用 jq；否则退回到纯 bash 解析
if [ "$HAS_JQ" = true ]; then
    checksum=$(echo "$manifest_json" | jq -r ".platforms[\"$platform\"].checksum // empty")
else
    checksum=$(get_checksum_from_manifest "$manifest_json" "$platform")
fi

# 验证校验和格式（SHA256 = 64个十六进制字符）
if [ -z "$checksum" ] || [[ ! "$checksum" =~ ^[a-f0-9]{64}$ ]]; then
    echo "   ❌ 清单中未找到平台 $platform 的校验和" >&2
    exit 1
fi

# 下载主二进制文件 (开启进度条)
binary_path="$DOWNLOAD_DIR/claude-$version-$platform"
echo ""
echo "📦 正在下载 Claude Code 二进制文件 (musl 构建)..."
if ! download_file "$DOWNLOAD_BASE_URL/$version/$platform/claude" "$binary_path" "true"; then
    echo ""
    echo "   ❌ 下载失败" >&2
    rm -f "$binary_path"
    exit 1
fi
echo "   ✅ 下载完成"

# 选择合适的校验和工具
echo "🔐 正在验证文件校验和 (SHA256)..."
if [ "$os" = "darwin" ]; then
    actual=$(shasum -a 256 "$binary_path" | cut -d' ' -f1)
else
    actual=$(sha256sum "$binary_path" | cut -d' ' -f1)
fi

if [ "$actual" != "$checksum" ]; then
    echo "   ❌ 校验和验证失败！" >&2
    echo "   期望值: $checksum" >&2
    echo "   实际值: $actual" >&2
    rm -f "$binary_path"
    exit 1
fi
echo "   ✅ 校验和验证通过"

chmod +x "$binary_path"

echo ""
echo "⚙️  正在设置 Claude Code..."

# ===== Termux 专属执行逻辑（musl 原生方案） =====
if [ "$IS_TERMUX" = "1" ]; then
    echo "   🩹 应用 Termux 补丁..."
    echo "      🔧 修改二进制解释器 → $MUSL_LOADER"
    patchelf --set-interpreter "$MUSL_LOADER" "$binary_path"

    # 冒烟测试：跑不通就立刻报错，不留半成品安装
    echo "      🚀 冒烟测试..."
    smoke="$(LD_PRELOAD= "$binary_path" --version 2>&1)" || {
        echo "   ❌ 修补后的二进制无法运行：" >&2
        echo "$smoke" >&2
        echo "      请把以上输出发到 GitHub issue" >&2
        rm -f "$binary_path"
        exit 1
    }
    echo "      ✅ $smoke"

    # 手动安装到 ~/.local/bin/claude。
    # 不使用 `claude install`：它会在设备上重新下载一遍二进制并重置解释器
    # （~/.local/bin/claude 变成指向 versions/ 的符号链接），流量和修补都会翻倍。
    echo "      📥 安装到 ~/.local/bin/claude ..."
    mkdir -p "$HOME/.local/bin"
    rm -f "$HOME/.local/bin/claude"
    install -m 755 "$binary_path" "$HOME/.local/bin/claude"
    # 双保险：再确认一次安装后的解释器
    patchelf --set-interpreter "$MUSL_LOADER" "$HOME/.local/bin/claude"

    # PATH
    touch "$HOME/.bashrc"
    if ! grep -q '\.local/bin' "$HOME/.bashrc"; then
        echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
        echo "      ✅ 已将 ~/.local/bin 加入 PATH（~/.bashrc）"
    fi

    # 禁用 Claude 自带自动更新：
    # claude 内置更新器的 musl 检测在 Termux 上会失败，从而误拉 glibc 构建
    # 并重置解释器。更新请直接重跑本脚本。wrapper 里也设置了同名环境变量，
    # 这里写进 settings.json 是为了让不经 wrapper 的直接调用也被覆盖。
    settings="$HOME/.claude/settings.json"
    if [ ! -f "$settings" ]; then
        mkdir -p "$HOME/.claude"
        printf '{\n  "env": {\n    "DISABLE_AUTOUPDATER": "1"\n  }\n}\n' > "$settings"
        echo "      ✅ 已禁用自动更新（更新方式：重跑安装脚本）"
    elif grep -q 'DISABLE_AUTOUPDATER' "$settings" || grep -q '"autoUpdates"' "$settings"; then
        echo "      ⏭️ 自动更新配置已存在，跳过"
    elif command -v jq >/dev/null 2>&1; then
        if jq '. + {env: ((.env // {}) + {DISABLE_AUTOUPDATER: "1"})}' \
            "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"; then
            echo "      ✅ 已禁用自动更新"
        fi
    elif command -v node >/dev/null 2>&1; then
        node -e '
const fs = require("fs");
const p = process.argv[1];
let d = {};
try { d = JSON.parse(fs.readFileSync(p, "utf8")); } catch (e) {}
d.env = Object.assign({}, d.env, { DISABLE_AUTOUPDATER: "1" });
fs.writeFileSync(p, JSON.stringify(d, null, 2) + "\n");
' "$settings" && echo "      ✅ 已禁用自动更新"
    else
        echo "      ⚠️ 无法自动合并 $settings（无 jq/node）"
        echo "         建议手动加入: {\"env\": {\"DISABLE_AUTOUPDATER\": \"1\"}}"
    fi

    # ===== 启动自修复 wrapper =====
    # 清理旧版（glibc 时代）的函数块与本版标记块，保证重复安装幂等
    sed -i '/^claude() {$/,/^}$/d' "$HOME/.bashrc"
    sed -i '/^# >>> claude-code-termux/,/^# <<< claude-code-termux/d' "$HOME/.bashrc"

    cat >> "$HOME/.bashrc" <<'EOF_BASHRC'

# >>> claude-code-termux (musl) >>>
# Termux 原生运行 musl 版 Claude Code：
#   1. 每次启动检查 ELF 解释器，被官方更新重置后自动重新修补
#   2. 检测到 glibc 构建时拒绝启动并提示重装（musl 加载器带不动 glibc）
#   3. 无 HTTPS_PROXY 时自动启动本地 DNS 代理，随本次会话退出
claude() {
    local bin="$HOME/.local/bin/claude"
    local loader="$PREFIX/lib/ld-musl-$(uname -m).so.1"

    if [ ! -e "$bin" ]; then
        echo "❌ 未找到 $bin，请先运行安装脚本" >&2
        return 1
    fi

    # --- 解释器自修复 ---
    if command -v patchelf >/dev/null 2>&1; then
        local interp
        interp="$(patchelf --print-interpreter "$bin" 2>/dev/null || true)"
        if [ "$interp" != "$loader" ]; then
            case "$interp" in
                *ld-linux*)
                    echo "⚠️  检测到 claude 被更新为 glibc 构建，无法在 Termux 原生运行。" >&2
                    echo "    请重新运行安装脚本恢复 musl 版本：" >&2
                    echo "    bash <(curl -fsSL https://raw.githubusercontent.com/masgzy/claude-code-termux/main/install.sh)" >&2
                    return 1
                    ;;
                *)
                    if patchelf --set-interpreter "$loader" "$bin" >/dev/null 2>&1; then
                        echo "🩹 检测到 Claude 更新或解释器重置，已自动重新修补"
                    else
                        echo "⚠️  解释器修补失败，请重新运行安装脚本" >&2
                    fi
                    ;;
            esac
        fi
    fi

    # --- DNS：无代理时启动本地 CONNECT 代理 ---
    if [ -z "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
        local libexec="$PREFIX/libexec/claude-code-termux"
        local pid="" port="" tmpf
        local exe="$libexec/dns-proxy"

        # 清理上次会话可能残留的代理（Ctrl+C 中断等场景）
        if [ -f "$libexec/dns-proxy.pid" ]; then
            local oldpid
            oldpid="$(cat "$libexec/dns-proxy.pid" 2>/dev/null)"
            if [ -n "$oldpid" ] && [ -e "/proc/$oldpid" ] \
               && grep -q "dns-proxy" "/proc/$oldpid/cmdline" 2>/dev/null; then
                kill "$oldpid" 2>/dev/null || true
            fi
            rm -f "$libexec/dns-proxy.pid"
        fi

        tmpf="$(mktemp "${TMPDIR:-/tmp}/claude-dns.XXXXXX")"
        if [ -x "$exe" ]; then
            "$exe" 0 >"$tmpf" 2>/dev/null & pid=$!
        elif command -v node >/dev/null 2>&1 && [ -f "$libexec/dns-proxy.js" ]; then
            node "$libexec/dns-proxy.js" 0 >"$tmpf" 2>/dev/null & pid=$!
        fi

        if [ -n "$pid" ]; then
            echo "$pid" > "$libexec/dns-proxy.pid"
            local i
            for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                port="$(head -n1 "$tmpf" 2>/dev/null)"
                [ -n "$port" ] && break
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
        fi

        if [ -n "$port" ]; then
            LD_PRELOAD= DISABLE_AUTOUPDATER=1 \
                HTTPS_PROXY="http://127.0.0.1:$port" \
                https_proxy="http://127.0.0.1:$port" \
                "$bin" "$@"
            local rc=$?
            kill "$pid" 2>/dev/null || true
            rm -f "$tmpf" "$libexec/dns-proxy.pid"
            return $rc
        fi
        kill "$pid" 2>/dev/null || true
        rm -f "$tmpf" "$libexec/dns-proxy.pid"
        # 没有可用代理（也可能设备本身能解析）：直接运行
    fi

    LD_PRELOAD= DISABLE_AUTOUPDATER=1 "$bin" "$@"
}
# <<< claude-code-termux <<<
EOF_BASHRC

    echo "   ✅ 启动自修复函数已配置（~/.bashrc）"

    echo ""
    echo "✨ 安装完成！"
    echo ""
    echo "⚠️  重要提示：执行 source ~/.bashrc 或重启终端后，运行 claude 即可。"
    echo ""
    exit 0
fi

# ===== 非 Termux 环境的正常执行逻辑（与官方一致） =====
"$binary_path" install ${TARGET:+"$TARGET"}

# 清理下载的临时文件
rm -f "$binary_path"

echo ""
echo "✨ 安装完成！"
echo ""
