#!/usr/bin/env bash
# =============================================================================
# DDNSTO 统一安装入口（Linux / 群晖 / 绿联等）
#
# 一条命令进入菜单，自行选择安装「服务端（网关）」或「客户端（Agent）」：
#   curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash
#
# 也可跳过菜单：第一个参数给角色，其余参数原样透传给对应安装脚本。
#   curl -fsSL .../install.sh | sudo bash -s -- server --domain example.com
#   curl -fsSL .../install.sh | sudo bash -s -- agent  --server https://你的域名 --token <令牌>
#
# 入口只负责选角色、下载并校验子脚本；域名 / API / 令牌等仍由各子脚本在
# 安装过程中交互询问或通过参数传入，不在分发链接里写死任何实例地址。
# =============================================================================
set -euo pipefail

DOWNLOAD_BASE="${DDNSTO_DOWNLOAD_BASE:-https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6}"
ROLE="${DDNSTO_ROLE:-}"

c_blue='\033[1;34m'; c_green='\033[1;32m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_off='\033[0m'
log()  { printf "${c_blue}[ddnsto]${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}[成功]${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}[提示]${c_off} %s\n" "$*"; }
die()  { printf "${c_red}[错误]${c_off} %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: install.sh [server|agent] [传给子安装脚本的参数...]

不带角色直接运行会显示选择菜单（需可交互终端）。

角色：
  server   安装公网网关服务端（等价 server-install.sh）
  agent    安装内网客户端 Agent（等价 agent-install.sh）

常用透传参数（完整说明见 install/README.md 或对应子脚本 --help）：
  server: --domain <主域名> [--external-url <url>] [--method binary|docker]
  agent : --server <url> --token <设备令牌> [--name <名称>] [--method binary|docker]

通用：
  --base <url>   覆盖脚本/二进制下载源（默认 Gitee Release v1.2.6）
  -h, --help     显示本帮助

示例：
  curl -fsSL <base>/install.sh | sudo bash
  curl -fsSL <base>/install.sh | sudo bash -s -- server --domain example.com
  curl -fsSL <base>/install.sh | sudo bash -s -- agent --server https://你的域名 --token <令牌>
EOF
}

# 解析角色与下载源；除角色词外，其余参数原样保留给子脚本。
PASSTHRU=()
while [ $# -gt 0 ]; do
  case "$1" in
    server|gateway|s)
      if [ -z "$ROLE" ]; then ROLE="server"; else PASSTHRU+=("$1"); fi
      shift ;;
    agent|client|a)
      if [ -z "$ROLE" ]; then ROLE="agent"; else PASSTHRU+=("$1"); fi
      shift ;;
    --role)
      ROLE="$2"; shift 2 ;;
    --role=*)
      ROLE="${1#*=}"; shift ;;
    --base)
      DOWNLOAD_BASE="$2"; PASSTHRU+=("$1" "$2"); shift 2 ;;
    --base=*)
      DOWNLOAD_BASE="${1#*=}"; PASSTHRU+=("$1"); shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      PASSTHRU+=("$1"); shift ;;
  esac
done

case "$ROLE" in
  "" ) ;;
  server|gateway) ROLE="server" ;;
  agent|client)   ROLE="agent" ;;
  *) die "未知角色: $ROLE（仅支持 server / agent）" ;;
esac

choose_role_interactive() {
  if [ ! -r /dev/tty ]; then
    die "当前不是可交互终端，无法显示选择菜单。请显式指定角色，例如：
  curl -fsSL ${DOWNLOAD_BASE}/install.sh | sudo bash -s -- server --domain example.com
  curl -fsSL ${DOWNLOAD_BASE}/install.sh | sudo bash -s -- agent --server https://你的域名 --token <令牌>"
  fi

  local choice=""
  while [ -z "$choice" ]; do
    echo
    echo "================================================================"
    echo " DDNSTO 一键安装"
    echo "----------------------------------------------------------------"
    echo "   1) 服务端  网关 + Web 控制台（通常装在公网 Linux VPS）"
    echo "   2) 客户端  Agent（装在要被远程访问的 NAS / Linux 主机）"
    echo "================================================================"
    printf "请选择 [1/2]（也可输入 server / agent）: " > /dev/tty
    read -r choice < /dev/tty || true
    case "$choice" in
      1|s|S|server|服务端)        ROLE="server" ;;
      2|a|A|agent|client|客户端) ROLE="agent" ;;
      *) echo "无效选择，请重新输入。" > /dev/tty; choice="" ;;
    esac
  done
}

[ -n "$ROLE" ] || choose_role_interactive

# 安装系统服务需要 root；仅查看子脚本帮助时不强制。
want_help=0
for a in ${PASSTHRU[@]+"${PASSTHRU[@]}"}; do
  case "$a" in -h|--help) want_help=1 ;; esac
done
if [ "$want_help" -ne 1 ] && [ "$(id -u)" -ne 0 ]; then
  die "安装需要 root 权限，请用：curl -fsSL <脚本地址> | sudo bash -s -- $ROLE ..."
fi

case "$ROLE" in
  server) SCRIPT="server-install.sh" ;;
  agent)  SCRIPT="agent-install.sh" ;;
esac

download() {
  local url="$1" dest="$2"
  log "下载安装组件: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 15 -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=3 -O "$dest" "$url"
  else
    die "未找到 curl/wget，请先安装其一。"
  fi
}

verify_checksum() {
  local file="$1" url="$2" tmp expected actual base name
  tmp="$(mktemp)"
  if download "${url}.sha256" "$tmp" 2>/dev/null; then
    expected="$(awk '{print $1}' "$tmp" | tr -dc 'a-fA-F0-9')"
  else
    base="${url%/*}"; name="${url##*/}"
    if download "${base}/SHA256SUMS.txt" "$tmp" 2>/dev/null; then
      expected="$(awk -v f="$name" '$2==f {print $1; exit}' "$tmp" | tr -dc 'a-fA-F0-9')"
    else
      expected=""
    fi
  fi
  rm -f "$tmp"
  if [ -z "$expected" ]; then
    warn "未提供 ${SCRIPT}.sha256 / SHA256SUMS.txt，跳过校验。"
    return 0
  fi
  actual="$(sha256sum "$file" | awk '{print $1}')"
  if [ "$expected" != "$actual" ]; then
    die "SHA256 校验失败：期望 $expected，实际 $actual。"
  fi
  ok "校验通过: $SCRIPT"
}

TMP_SCRIPT="$(mktemp)"
trap 'rm -f "$TMP_SCRIPT"' EXIT
SCRIPT_URL="${DOWNLOAD_BASE}/${SCRIPT}"
download "$SCRIPT_URL" "$TMP_SCRIPT"
verify_checksum "$TMP_SCRIPT" "$SCRIPT_URL"

if [ "$ROLE" = "server" ]; then
  log "启动服务端安装程序……"
else
  log "启动客户端安装程序……"
fi
bash "$TMP_SCRIPT" ${PASSTHRU[@]+"${PASSTHRU[@]}"}
