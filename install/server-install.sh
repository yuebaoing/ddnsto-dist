#!/usr/bin/env bash
# =============================================================================
# DDNSTO 网关服务端一键安装（Linux x86_64，二进制 + systemd；可选 Docker）
#
# 全新 VPS 最简用法（域名泛解析 *.example.com 已指向本机，或域名接入前置 LB/CDN）：
#   curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
#       --domain example.com
#
# 脚本会：
#   - 安装网关到 /opt/ddnsto，控制台到 /opt/ddnsto/console
#   - 首次安装随机生成管理员密码并在结尾只显示一次（bcrypt 落库，非明文存储）
#   - 写入 600 权限的 /opt/ddnsto/.env，注册 systemd 开机自启并做健康检查
#   - 低内存机器自动创建 swap，避免安装 nginx / 解压二进制时被 OOM 杀掉
#   - 按 --ingress 配置外网入口：
#       nginx（默认首装）: 自动安装 nginx；域名模式默认自动申请证书并监听 80/443
#                         （主域 HTTP-01；提供 Cloudflare Token 或阿里云 AccessKey 时走 DNS-01 泛域证书）
#       lb              : 前置负载均衡/CDN（火山 ALB、Cloudflare、宝塔等），只输出回源清单
#       acme            : 网关内置 Let's Encrypt 自动 HTTPS（域名直连、无前置代理）
#       none            : 不改动接入层，仅运行网关端口
#   - 证书/nginx/健康检查等关键步骤失败时以非零码退出，并打印可复制的幂等重跑命令；
#     显式 --tls off 可只配置 HTTP（不自动申请证书，失败也不按 HTTPS 缺失处理）。
#
# Docker 模式（镜像需可从目标机拉取；默认内网仓库，公网请用 --image 覆盖）：
#   curl ... | sudo bash -s -- --method docker --domain example.com \
#       --image 192.168.10.17:15000/ddnsto-gateway:latest
#
# 升级：重复执行即可，自动备份旧二进制/控制台，data 与 .env 保留。
#       升级时默认不改动既有接入层（--ingress auto => none）；需要收敛 nginx 请显式
#       加 --ingress nginx（或 lb/acme）。
# =============================================================================
set -euo pipefail

DOMAIN="${MAIN_DOMAIN:-}"
EXTERNAL_URL="${EXTERNAL_URL:-}"   # 对外 API / Agent 接入基址（http(s)）；首装可交互填写
CONSOLE_USER="${CONSOLE_USER:-admin}"
PASSWORD="${CONSOLE_PASSWORD:-}"
LISTEN="${LISTEN_ADDR:-0.0.0.0:8080}"
METHOD="${DDNSTO_SERVER_METHOD:-binary}"     # binary | docker
DEFAULT_RELEASE_VERSION="v1.2.6"
VERSION="${DDNSTO_VERSION:-$DEFAULT_RELEASE_VERSION}"
DOWNLOAD_BASE="${DDNSTO_DOWNLOAD_BASE:-https://gitee.com/yeubao/ddnsto-dist/releases/download/${DEFAULT_RELEASE_VERSION}}"
DOWNLOAD_BASE_CUSTOM=0
[ -n "${DDNSTO_DOWNLOAD_BASE:-}" ] && DOWNLOAD_BASE_CUSTOM=1
GATEWAY_IMAGE="${GATEWAY_IMAGE:-192.168.10.17:15000/ddnsto-gateway:latest}"
ACME_EMAIL="${ACME_EMAIL:-}"
GITEE_REPO="${DDNSTO_GITEE_REPO:-}"

# DNS 服务商 API 凭据（可选，仅用于 DNS-01 泛域证书与 A/泛解析自动同步；不会写入
# 安装目录/.env/发布包，ddnsto-dns 与 acme.sh 会保存在本机 root-only 文件用于续期）。
# 支持 Cloudflare（Token / Global Key）与阿里云云解析 DNS（AccessKey ID/Secret）。
CF_Token="${CF_Token:-${CLOUDFLARE_API_TOKEN:-${CF_API_TOKEN:-}}}"
CF_Account_ID="${CF_Account_ID:-${CF_ACCOUNT_ID:-}}"
CF_Key="${CF_Key:-${CF_API_KEY:-${CLOUDFLARE_API_KEY:-}}}"
CF_Email="${CF_Email:-${CF_EMAIL:-${CLOUDFLARE_EMAIL:-}}}"
Ali_Key="${Ali_Key:-${ALIYUN_ACCESS_KEY_ID:-${ALIBABA_CLOUD_ACCESS_KEY_ID:-${ALI_ACCESS_KEY_ID:-}}}}"
Ali_Secret="${Ali_Secret:-${ALIYUN_ACCESS_KEY_SECRET:-${ALIBABA_CLOUD_ACCESS_KEY_SECRET:-${ALI_ACCESS_KEY_SECRET:-}}}}"
DNS_PROVIDER="${DDNSTO_DNS_PROVIDER:-auto}"
CF_CREDS_INVALID=0
ALI_CREDS_INVALID=0

# DNS A/泛解析自动同步：PUBLIC_IP 显式指定源站公网 IP（默认经外部服务探测）；
# DDNSTO_SKIP_DNS=1 或 --no-dns 完全跳过自动 DNS 写入与结尾提示。
PUBLIC_IP="${PUBLIC_IP:-}"
DDNSTO_SKIP_DNS="${DDNSTO_SKIP_DNS:-0}"

# 外网接入模式：auto | nginx | lb | acme | none
INGRESS="${DDNSTO_INGRESS:-auto}"
TLS_CERT="${TLS_CERT:-}"           # nginx 已有证书 fullchain 路径（可选）
TLS_KEY="${TLS_KEY:-}"             # nginx 已有证书私钥路径（可选）
# 自动证书策略：auto(域名+nginx 首装/修复时尝试) | on(强制尝试) | off(仅 HTTP) | manual(仅用 --tls-cert)
TLS_MODE="${DDNSTO_TLS:-auto}"
SWAP_MB="${DDNSTO_SWAP_MB:-1024}"  # 低内存机自动创建的 swap 大小（MB）
NO_SWAP="${DDNSTO_NO_SWAP:-0}"
ACME_WEBROOT="${DDNSTO_ACME_WEBROOT:-/var/www/acme}"
ACME_HOME="${ACME_HOME:-/root/.acme.sh}"

OPT_DIR="/opt/ddnsto"
DATA_DIR="${OPT_DIR}/data"
CONSOLE_DIR="${OPT_DIR}/console"
ENV_FILE="${OPT_DIR}/.env"
UNIT_FILE="/etc/systemd/system/ddnsto-gateway.service"
DOCKER_COMPOSE="${OPT_DIR}/docker-compose.yaml"
NGINX_CONF="/etc/nginx/conf.d/ddnsto.conf"
NGINX_APP_CACHE_DIR="/var/cache/nginx/ddnsto_assets"
NGINX_APP_STATIC_DIR="/var/lib/nginx/ddnsto-static"
BIN_DIR="${OPT_DIR}/bin"
ACCOUNT_BIN="${BIN_DIR}/ddnsto-account"
RESET_PASSWORD_BIN="${BIN_DIR}/ddnsto-reset-password"
DNS_BIN="${BIN_DIR}/ddnsto-dns"

# 对外地址是否由安装器按证书状态自动推导（区别于用户显式输入/命令行指定）。
URL_AUTO=0
# 网关本机健康检查是否通过（结尾据此决定退出码）。
GATEWAY_RC=0

c_blue='\033[1;34m'; c_green='\033[1;32m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_off='\033[0m'
log()  { printf "${c_blue}[gateway]${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}[成功]${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}[提示]${c_off} %s\n" "$*"; }
die()  { printf "${c_red}[错误]${c_off} %s\n" "$*" >&2; exit 1; }

# 仅用 -r /dev/tty 判断会在 root 且无控制终端（curl 管道/云面板）时误判为真，
# 实际打开会报 ENXIO 并在 set -e 下中断；这里真实打开一次确认可交互。
tty_available() {
  [ -e /dev/tty ] || return 1
  ( : < /dev/tty ) 2>/dev/null
}

usage() {
  cat <<'EOF'
用法: server-install.sh [选项]

  -d, --domain <域名>       主域名，如 example.com（首次必填，或用 MAIN_DOMAIN；未传且可交互时询问）
      --external-url <url>  对外 API / Agent 接入地址，如 https://example.com 或 http://IP:8080
      --api <url>           同 --external-url
  -u, --user <管理员>       控制台初始管理员，默认 admin
  -p, --password <密码>     初始管理员密码；不传则随机生成（仅首次生效）
  -l, --listen <地址>       网关监听地址，默认 0.0.0.0:8080；仅本机 nginx 反代时可用 127.0.0.1:8080
  -m, --method <mode>       binary(默认) | docker
      --image <ref>         Docker 模式镜像
      --base <url>          二进制/控制台下载根地址
      --version <ver>       Gitee Release 标签，默认 v1.2.6
      --gitee <o/r>         从 Gitee Release 下载（替代 --base）
      --ingress <mode>      外网接入：nginx(默认首装) | lb(前置负载均衡/CDN) | acme(内置HTTPS) | none
                            选择会记录到 .env(DDNSTO_INGRESS)，后续升级/覆盖安装默认沿用
      --acme                等价 --ingress acme
      --acme-email <mail>   证书到期通知邮箱（nginx 自动签发与内置 ACME 均使用；默认 admin@主域）
      --tls <mode>          nginx 证书策略：auto(默认) | on(强制自动签发) | off(仅HTTP) | manual
      --https               等价 --tls on
      --no-tls              等价 --tls off：不自动申请证书，仅配置 HTTP(80)
      --cf-token <token>    Cloudflare API Token（DNS-01 签发泛域 *.主域，并自动添加 @/* A 解析；可选；也可用 CF_Token）
      --cf-account-id <id>  Cloudflare Account ID（Token 方式可选；也可用 CF_Account_ID）
      --cf-key <key>        Cloudflare Global API Key（与 --cf-email 配对；也可用 CF_Key）
      --cf-email <mail>     Cloudflare 账户邮箱（Global Key 方式；也可用 CF_Email）
      --ali-key-id <id>     阿里云 AccessKey ID（DNS-01 签发泛域 *.主域，并自动添加 @/* A 解析；也可用 Ali_Key）
      --ali-key-secret <sec> 阿里云 AccessKey Secret（与 --ali-key-id 配对；也可用 Ali_Secret）
      --dns-provider <name> DNS 服务商：auto(默认，优先沿用本机已选) | cloudflare | aliyun
      --public-ip <ip>      DNS A 记录指向的公网 IP（默认自动探测；前置 LB/CDN 时应指向其接入地址）
      --no-dns              不自动配置/提示 DNS（也可用 DDNSTO_SKIP_DNS=1）
      --tls-cert <path>     nginx HTTPS 证书 fullchain.pem（可选，需与 --tls-key 同时提供）
      --tls-key <path>      nginx HTTPS 证书私钥 key.pem
      --swap-mb <MB>        低内存机自动 swap 大小，默认 1024；--no-swap 可关闭
  -h, --help                显示帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--domain) DOMAIN="$2"; shift 2 ;;
    --external-url|--api) EXTERNAL_URL="$2"; shift 2 ;;
    -u|--user) CONSOLE_USER="$2"; shift 2 ;;
    -p|--password) PASSWORD="$2"; shift 2 ;;
    -l|--listen) LISTEN="$2"; shift 2 ;;
    -m|--method) METHOD="$2"; shift 2 ;;
    --image) GATEWAY_IMAGE="$2"; shift 2 ;;
    --base) DOWNLOAD_BASE="$2"; DOWNLOAD_BASE_CUSTOM=1; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --gitee) GITEE_REPO="$2"; shift 2 ;;
    --ingress) INGRESS="$2"; shift 2 ;;
    --acme) INGRESS="acme"; shift ;;
    --acme-email) ACME_EMAIL="$2"; shift 2 ;;
    --tls) TLS_MODE="$2"; shift 2 ;;
    --https) TLS_MODE="on"; shift ;;
    --no-tls) TLS_MODE="off"; shift ;;
    --cf-token) CF_Token="$2"; shift 2 ;;
    --cf-account-id) CF_Account_ID="$2"; shift 2 ;;
    --cf-key) CF_Key="$2"; shift 2 ;;
    --cf-email) CF_Email="$2"; shift 2 ;;
    --ali-key-id|--aliyun-key-id) Ali_Key="$2"; shift 2 ;;
    --ali-key-secret|--aliyun-key-secret) Ali_Secret="$2"; shift 2 ;;
    --dns-provider) DNS_PROVIDER="$2"; shift 2 ;;
    --public-ip) PUBLIC_IP="$2"; shift 2 ;;
    --no-dns) DDNSTO_SKIP_DNS=1; shift ;;
    --tls-cert) TLS_CERT="$2"; shift 2 ;;
    --tls-key) TLS_KEY="$2"; shift 2 ;;
    --swap-mb) SWAP_MB="$2"; shift 2 ;;
    --no-swap) NO_SWAP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --domain=*) DOMAIN="${1#*=}"; shift ;;
    --external-url=*|--api=*) EXTERNAL_URL="${1#*=}"; shift ;;
    --password=*) PASSWORD="${1#*=}"; shift ;;
    --listen=*) LISTEN="${1#*=}"; shift ;;
    --method=*) METHOD="${1#*=}"; shift ;;
    --image=*) GATEWAY_IMAGE="${1#*=}"; shift ;;
    --base=*) DOWNLOAD_BASE="${1#*=}"; DOWNLOAD_BASE_CUSTOM=1; shift ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --gitee=*) GITEE_REPO="${1#*=}"; shift ;;
    --ingress=*) INGRESS="${1#*=}"; shift ;;
    --acme-email=*) ACME_EMAIL="${1#*=}"; shift ;;
    --tls=*) TLS_MODE="${1#*=}"; shift ;;
    --cf-token=*) CF_Token="${1#*=}"; shift ;;
    --cf-account-id=*) CF_Account_ID="${1#*=}"; shift ;;
    --cf-key=*) CF_Key="${1#*=}"; shift ;;
    --cf-email=*) CF_Email="${1#*=}"; shift ;;
    --ali-key-id=*|--aliyun-key-id=*) Ali_Key="${1#*=}"; shift ;;
    --ali-key-secret=*|--aliyun-key-secret=*) Ali_Secret="${1#*=}"; shift ;;
    --dns-provider=*) DNS_PROVIDER="${1#*=}"; shift ;;
    --public-ip=*) PUBLIC_IP="${1#*=}"; shift ;;
    --tls-cert=*) TLS_CERT="${1#*=}"; shift ;;
    --tls-key=*) TLS_KEY="${1#*=}"; shift ;;
    --swap-mb=*) SWAP_MB="${1#*=}"; shift ;;
    *) die "未知参数: $1（用 -h 查看帮助）" ;;
  esac
done

[ "$VERSION" = "latest" ] && VERSION="$DEFAULT_RELEASE_VERSION"
if [ -n "$GITEE_REPO" ]; then
  DOWNLOAD_BASE="https://gitee.com/${GITEE_REPO}/releases/download/${VERSION}"
elif [ "$DOWNLOAD_BASE_CUSTOM" = "0" ]; then
  DOWNLOAD_BASE="https://gitee.com/yeubao/ddnsto-dist/releases/download/${VERSION}"
fi

[ "$(id -u)" -eq 0 ] || die "需要 root 权限：请用 sudo bash -s -- ... 运行。"

# 保存命令行/环境显式传入值，避免 source .env 时被旧配置覆盖
CLI_EXTERNAL_URL="$EXTERNAL_URL"
CLI_INGRESS="$INGRESS"

# 已存在配置时沿用域名/监听/管理员，避免升级时被默认值覆盖
UPGRADE=0
if [ -f "$ENV_FILE" ]; then
  UPGRADE=1
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  DOMAIN="${DOMAIN:-${MAIN_DOMAIN:-}}"
  LISTEN="${LISTEN:-${LISTEN_ADDR:-0.0.0.0:8080}}"
  CONSOLE_USER="${CONSOLE_USER:-admin}"
  EXTERNAL_URL="${CLI_EXTERNAL_URL:-${EXTERNAL_URL:-}}"
  # 继承“地址是否由安装器自动管理”；命令行显式传入 --external-url 时视为手动，
  # 后续证书状态变化不得自动改写它。
  URL_AUTO="${DDNSTO_URL_AUTO:-0}"
  [ -n "$CLI_EXTERNAL_URL" ] && URL_AUTO=0
fi

# 未通过命令行/环境显式指定 --ingress 时，沿用上次安装持久化的接入模式，
# 避免覆盖安装/升级时静默回落到 none，导致已配置的 80/443 入口不再被维护。
if [ "$CLI_INGRESS" = "auto" ] && [ -n "${DDNSTO_INGRESS:-}" ]; then
  case "$DDNSTO_INGRESS" in
    nginx|lb|acme|none) INGRESS="$DDNSTO_INGRESS" ;;
    *) ;;
  esac
fi

normalize_http_base() {
  local u
  u="$(printf '%s' "$1" | tr -d '[:space:]')"
  u="${u%/}"
  case "$u" in
    http://*|https://*) printf '%s' "$u" ;;
    *) printf 'https://%s' "$u" ;;
  esac
}

# 仅做字符级校验，防止把域名写进 nginx server_name 时注入额外指令；允许 IP 字面量。
valid_host_label() {
  local d="$1"
  [ -n "$d" ] || return 1
  case "$d" in
    *[!A-Za-z0-9._-]*) return 1 ;;
    .*|*..*|*.) return 1 ;;
  esac
  return 0
}

choose_ingress() {
  # 首装且未显式指定接入模式时调用。
  if [ "$INGRESS" != "auto" ]; then return 0; fi

  # 升级重跑默认不改动既有接入层，避免在生产机突然安装/抢占 80/443。
  if [ "$UPGRADE" = "1" ]; then
    INGRESS="none"
    return 0
  fi

  if ! tty_available; then
    # 非交互首装：默认本机 nginx 反代（对“域名直连”和“前置 LB 回源 80”都兼容）。
    INGRESS="nginx"
    return 0
  fi

  local sel
  cat > /dev/tty <<'MENU'

请选择外网接入方式：
  1) 本机 nginx 反向代理（推荐；自动配置 80，提供证书则同时配置 443）
  2) 前置负载均衡 / CDN（火山 ALB、Cloudflare、宝塔等；网关端口供其回源）
  3) 网关内置自动 HTTPS（域名直接解析本机、无前置代理；Let's Encrypt）
  4) 暂不配置，我自己处理（仅运行网关端口）
MENU
  printf "输入序号 [1]: " > /dev/tty
  read -r sel < /dev/tty || true
  case "${sel:-1}" in
    1|nginx) INGRESS="nginx" ;;
    2|lb|alb|slb|cdn|proxy) INGRESS="lb" ;;
    3|acme|tls|https) INGRESS="acme" ;;
    4|none|manual) INGRESS="none" ;;
    *) INGRESS="nginx" ;;
  esac
}

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# 从 http(s) URL 中取出主机名（去掉 scheme、路径、端口、userinfo）。
url_host() {
  local rest h
  rest="${1#*://}"
  h="${rest%%[/?#]*}"
  h="${h##*@}"
  case "$h" in *:*) h="${h%:*}" ;; esac
  printf '%s' "$h"
}

# 仅做 URL 语法级校验：scheme、非空 host、合法端口与主机名字符。
# 宽容下划线（部分内网 DNS 记录会使用），不在这里判断“语义上是否像域名”。
valid_http_base() {
  local u="$1" host port
  case "$u" in http://*|https://*) ;; *) return 1 ;; esac
  [[ "$u" =~ [[:space:]] ]] && return 1
  host="$(url_host "$u")"
  [ -n "$host" ] || return 1
  if is_ipv4 "$host"; then return 0; fi
  [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  case "$host" in .*|*..*|*.) return 1 ;; esac
  if [[ "$u" == *://*:*/* ]] || [[ "$u" == *://*:* ]]; then
    # 仅在确实带端口段时校验端口（url_host 已剥离，这里从原始串取）。
    local authority="${u#*://}"; authority="${authority%%[/?#]*}"; authority="${authority##*@}"
    if [[ "$authority" == *:* ]]; then
      port="${authority##*:}"
      [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
      { [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; } || return 1
    fi
  fi
  return 0
}

# 证书是否已就位：命令行显式路径，或约定目录 /etc/nginx/certs/<domain>/。
tls_material_ready() {
  if [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] && [ -f "$TLS_CERT" ] && [ -f "$TLS_KEY" ]; then
    return 0
  fi
  [ -f "/etc/nginx/certs/${DOMAIN}/fullchain.pem" ] && \
    [ -f "/etc/nginx/certs/${DOMAIN}/key.pem" ]
}

is_fqdn_domain() {
  ! is_ipv4 "$DOMAIN" && [[ "$DOMAIN" == *.* ]]
}

# nginx 模式下是否由安装器自动申请证书（证书已存在/手动指定/显式关闭时不自动签发）。
tls_auto_enabled() {
  is_fqdn_domain || return 1
  [ "$INGRESS" = "nginx" ] || return 1
  case "$TLS_MODE" in
    on) ;;
    auto)
      # 首装默认自动签发；覆盖升级不主动发起新的外部签发，需要时显式 --tls on。
      [ "$UPGRADE" = "1" ] && return 1
      ;;
    *) return 1 ;;
  esac
  if [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ]; then return 1; fi
  return 0
}

# 最终入口是否按 HTTPS 规划：已有证书 / 将自动签发 / 网关内置 ACME / 边缘 TLS。
planned_tls() {
  tls_material_ready && return 0
  [ "$INGRESS" = "acme" ] && return 0
  [ "$INGRESS" = "nginx" ] && tls_auto_enabled && return 0
  return 1
}

# 按“接入模式 + 证书是否就绪/是否计划签发”推导默认对外基址。
default_external_url() {
  if is_ipv4 "$DOMAIN"; then
    if [ "$INGRESS" = "nginx" ]; then
      if tls_material_ready; then printf 'https://%s' "$DOMAIN"; else printf 'http://%s' "$DOMAIN"; fi
    else
      printf 'http://%s:%s' "$DOMAIN" "${LISTEN##*:}"
    fi
    return 0
  fi
  case "$INGRESS" in
    nginx)
      if tls_material_ready || tls_auto_enabled; then
        printf 'https://%s' "$DOMAIN"
      else
        printf 'http://%s' "$DOMAIN"
      fi
      ;;
    acme|lb|none)
      # acme 本机终止 TLS；lb 在边缘终止 TLS；none 由用户自行配置入口与证书。
      printf 'https://%s' "$DOMAIN"
      ;;
    *)
      printf 'http://%s' "$DOMAIN"
      ;;
  esac
}

# 语义可达性：语法合法，且当主域是公网 FQDN 时，主机不能是无法公网解析的无点短标签
# （典型为误粘贴的穿透令牌，如 cfut_xxxxxxxx）。合法 CDN/LB/穿透域名本身含点，不受影响。
external_url_acceptable() {
  local u="$1" h
  valid_http_base "$u" || return 1
  if ! is_ipv4 "$DOMAIN" && [[ "$DOMAIN" == *.* ]]; then
    h="$(url_host "$u")"
    if ! is_ipv4 "$h" && [ "$h" != "localhost" ] && [[ "$h" != *.* ]]; then
      return 1
    fi
  fi
  return 0
}

# 首次安装询问主域名；升级/重跑不阻塞。
prompt_domain() {
  [ "$UPGRADE" = "1" ] && return 0
  if [ -z "$DOMAIN" ]; then
    if ! tty_available; then
      die "首次安装必须提供 --domain <主域名>（泛解析需先指向本机，或在前置 LB 配置域名）；或在可交互终端运行按提示填写。"
    fi
    while [ -z "$DOMAIN" ]; do
      printf "主域名（如 example.com；纯内网可填服务器 IP）: " > /dev/tty
      read -r DOMAIN < /dev/tty || true
    done
  fi
}

# 首次安装询问对外 API/Agent 地址；默认值在接入模式/TLS 计划确定后按实际协议推导。
prompt_external_url() {
  [ "$UPGRADE" = "1" ] && return 0

  local def input candidate
  def="$(default_external_url)"

  if [ -n "$EXTERNAL_URL" ]; then
    EXTERNAL_URL="$(normalize_http_base "$EXTERNAL_URL")"
    if external_url_acceptable "$EXTERNAL_URL"; then
      URL_AUTO=0
      return 0
    fi
    warn "对外地址格式无效，或与公网主域不匹配（疑似误粘贴的令牌/短主机名）：${EXTERNAL_URL}"
    if ! tty_available; then
      warn "非交互安装回退为自动地址：${def}"
      EXTERNAL_URL="$def"
      URL_AUTO=1
      return 0
    fi
    EXTERNAL_URL=""
  fi

  if tty_available; then
    while [ -z "$EXTERNAL_URL" ]; do
      printf "对外 API / Agent 接入地址（回车用 %s；前置 CDN/LB 或内网直连可改成对应地址）: " "$def" > /dev/tty
      read -r input < /dev/tty || true
      if [ -z "${input//[[:space:]]/}" ]; then
        candidate="$def"; URL_AUTO=1
      else
        candidate="$(normalize_http_base "$input")"; URL_AUTO=0
      fi
      if external_url_acceptable "$candidate"; then
        EXTERNAL_URL="$candidate"
      else
        warn "该地址不能作为公网入口（需 http(s)://完整域名或 IP[:端口]）：${candidate}"
        EXTERNAL_URL=""
      fi
    done
  else
    EXTERNAL_URL="$def"
    URL_AUTO=1
  fi
}

has_cf_creds() { [ -n "$CF_Token" ] || [ -n "$CF_Key" ]; }
has_ali_creds() { [ -n "$Ali_Key" ] && [ -n "$Ali_Secret" ]; }

saved_dns_provider() {
  local f="/root/.config/ddnsto/dns_provider" p=""
  [ -r "$f" ] || return 0
  p="$(tr -d '[:space:]' < "$f" 2>/dev/null | tr 'A-Z' 'a-z' || true)"
  case "$p" in cloudflare|aliyun) echo "$p" ;; esac
}

dns_provider_effective() {
  case "$DNS_PROVIDER" in
    cloudflare)
      has_cf_creds && echo cloudflare
      return 0 ;;
    aliyun)
      has_ali_creds && echo aliyun
      return 0 ;;
  esac
  local sp=""
  sp="$(saved_dns_provider)"
  if [ "$sp" = "cloudflare" ] && has_cf_creds; then echo cloudflare; return 0; fi
  if [ "$sp" = "aliyun" ] && has_ali_creds; then echo aliyun; return 0; fi
  if has_cf_creds; then echo cloudflare; return 0; fi
  if has_ali_creds; then echo aliyun; return 0; fi
  return 0
}

# 预校验 Cloudflare 凭据；返回 0=凭据有效且能看到目标 Zone，6=凭据无效/过期，5=未校验（网络/权限/缺 python3）。
cf_creds_probe() {
  command -v python3 >/dev/null 2>&1 || return 5
  CF_PROBE_TOKEN="${CF_Token:-}" CF_PROBE_KEY="${CF_Key:-}" CF_PROBE_EMAIL="${CF_Email:-}" \
    python3 - "$DOMAIN" <<'CF_PROBE_PY' >/dev/null 2>&1
import json, os, sys, urllib.error, urllib.parse, urllib.request
domain = sys.argv[1].strip().lower().rstrip(".")
token = os.environ.get("CF_PROBE_TOKEN", "").strip()
key = os.environ.get("CF_PROBE_KEY", "").strip()
email = os.environ.get("CF_PROBE_EMAIL", "").strip()
headers = {"User-Agent": "ddnsto-install-probe/1.0", "Accept": "application/json"}
if token:
    headers["Authorization"] = "Bearer " + token
elif key and email:
    headers["X-Auth-Key"] = key
    headers["X-Auth-Email"] = email
else:
    sys.exit(5)
labels = domain.split(".")
for i in range(0, max(1, len(labels) - 1)):
    cand = ".".join(labels[i:])
    url = "https://api.cloudflare.com/client/v4/zones?name=" + urllib.parse.quote(cand) + "&status=active&per_page=50"
    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=12) as r:
            body = json.loads(r.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        try:
            body = json.loads(e.read().decode("utf-8", "replace"))
        except Exception:
            sys.exit(5)
        errs = body.get("errors") or []
        code = errs[0].get("code") if errs and isinstance(errs[0], dict) else None
        msg = str(errs[0].get("message", "") if errs and isinstance(errs[0], dict) else "")
        low = msg.lower()
        if e.code == 401 or code in (1000, 9109) or "invalid api token" in low or "invalid access token" in low:
            sys.exit(6)
        sys.exit(5)
    except Exception:
        sys.exit(5)
    if body.get("success") and isinstance(body.get("result"), list) and body["result"]:
        sys.exit(0)
sys.exit(5)
CF_PROBE_PY
}

# 预校验阿里云云解析凭据；返回 0=凭据有效且能看到目标域名，6=凭据无效，5=未校验（网络/权限/缺 python3）。
ali_creds_probe() {
  command -v python3 >/dev/null 2>&1 || return 5
  ALI_PROBE_KEY="${Ali_Key:-}" ALI_PROBE_SECRET="${Ali_Secret:-}" \
    python3 - "$DOMAIN" <<'ALI_PROBE_PY' >/dev/null 2>&1
import base64, hashlib, hmac, json, os, sys, time, urllib.error, urllib.parse, urllib.request, uuid
domain = sys.argv[1].strip().lower().rstrip(".")
key_id = os.environ.get("ALI_PROBE_KEY", "").strip()
key_secret = os.environ.get("ALI_PROBE_SECRET", "").strip()
if not key_id or not key_secret:
    sys.exit(5)
def enc(v):
    return urllib.parse.quote(str(v), safe="-_.~")
def call(action, extra):
    params = {
        "Action": action, "Format": "JSON", "Version": "2015-01-09",
        "AccessKeyId": key_id, "SignatureMethod": "HMAC-SHA1",
        "Timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "SignatureVersion": "1.0", "SignatureNonce": uuid.uuid4().hex,
    }
    for k, v in extra.items():
        if v:
            params[k] = str(v)
    canonical = "&".join("%s=%s" % (enc(k), enc(v)) for k, v in sorted(params.items()))
    sts = "GET&%2F&" + enc(canonical)
    digest = hmac.new((key_secret + "&").encode(), sts.encode(), hashlib.sha1).digest()
    params["Signature"] = base64.b64encode(digest).decode()
    url = "https://alidns.aliyuncs.com/?" + "&".join(
        "%s=%s" % (enc(k), enc(v)) for k, v in sorted(params.items()))
    req = urllib.request.Request(url, headers={"User-Agent": "ddnsto-install-probe/1.0", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=12) as r:
            return r.status, json.loads(r.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8", "replace"))
        except Exception:
            return e.code, {}
    except Exception:
        return 0, {}
invalid_codes = {
    "InvalidAccessKeyId.NotFound", "InvalidAccessKeyId", "InvalidAccessKeyId.Inactive",
    "InvalidAccessKeyId.Status", "MissingAccessKeyId", "SignatureDoesNotMatch",
}
not_found_codes = {
    "DomainNotExist", "DomainNotExistInAccount", "InvalidDomainName.NoExist", "InvalidDomainName.NotFound",
}
labels = domain.split(".")
for i in range(0, max(1, len(labels) - 1)):
    cand = ".".join(labels[i:])
    st, body = call("DescribeDomainInfo", {"DomainName": cand})
    code = str(body.get("Code", "") or "")
    msg = str(body.get("Message", "") or "")
    if st == 401 or code in invalid_codes:
        sys.exit(6)
    if st == 200 and not code and body.get("DomainName"):
        sys.exit(0)
    if code in not_found_codes or "NotExist" in code or "InvalidDomainName" in code:
        continue
    if st == 0 or code:
        sys.exit(5)
sys.exit(5)
ALI_PROBE_PY
}

# nginx + 公网域名首装时，询问是否自动 HTTPS，以及可选的 DNS 服务商 API 凭据
# （Cloudflare API Token / 阿里云云解析 AccessKey，用于 DNS-01 泛域证书与 A 解析同步）。
prompt_tls_options() {
  [ "$INGRESS" = "nginx" ] || return 0
  is_fqdn_domain || return 0
  [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] && return 0
  case "$TLS_MODE" in auto|on) ;; *) return 0 ;; esac
  # 升级时已有约定目录证书则跳过；若上次证书未就绪（如 DNS/API 失败），
  # 仍允许在终端补录凭据，避免反复重跑时永远复用失效凭据。
  if [ "$UPGRADE" = "1" ] && \
     [ -f "/etc/nginx/certs/${DOMAIN}/fullchain.pem" ] && \
     [ -f "/etc/nginx/certs/${DOMAIN}/key.pem" ]; then
    return 0
  fi

  ACME_EMAIL="${ACME_EMAIL:-admin@${DOMAIN}}"

  # 非交互：auto 直接尝试 HTTP-01；DNS API 凭据只来自环境变量/参数，不阻塞安装。
  if ! tty_available; then
    return 0
  fi

  local ans mail token provider attempt probe_rc
  printf "\n是否由安装器自动申请并配置 HTTPS 证书？Y/n [Y]: " > /dev/tty
  read -r ans < /dev/tty || true
  case "${ans:-Y}" in
    n|N|no|NO) TLS_MODE="off"; return 0 ;;
    *) TLS_MODE="on" ;;
  esac

  printf "证书到期/异常通知邮箱（回车用 %s）: " "$ACME_EMAIL" > /dev/tty
  read -r mail < /dev/tty || true
  if [ -n "${mail//[[:space:]]/}" ]; then
    ACME_EMAIL="$(printf '%s' "$mail" | tr -d '[:space:]')"
  fi

  if has_cf_creds || has_ali_creds; then
    return 0
  fi

  cat > /dev/tty <<'EOF'

DNS 服务商 API 用途（同一组凭据做两件事）：
  1) DNS-01 签发泛域证书 *.主域（HTTP-01 不能签发通配符证书）；
  2) 本机直连模式下自动添加「主域」和「*.主域」两条 A 解析。
  - 可选 Cloudflare API Token（Zone:DNS Edit）或阿里云云解析 AccessKey ID/Secret
    （建议创建专用 RAM 用户并授予 AliyunDNSFullAccess，或解析记录的查询/新增/修改权限）；
  - 不提供：不会自动配置 DNS，也不能签发泛域证书，需自行添加 @ 与 * 两条 A 记录；
  - 凭据仅保存在本机 /root/.config/ddnsto 与 /root/.acme.sh 供续期/换域名复用，
    不会写入安装目录、.env 或发布包。
EOF

  provider="$DNS_PROVIDER"
  if [ "$provider" = "auto" ]; then
    printf "\n请选择 DNS 服务商 API（回车默认 1）：\n  1) Cloudflare API Token\n  2) 阿里云云解析 DNS（AccessKey ID + Secret）\n  0) 不提供（仅手动配置 DNS）\n选择 [1]: " > /dev/tty
    read -r ans < /dev/tty || true
    case "${ans:-1}" in
      0|n|N|no|NO) provider="none" ;;
      2|aliyun|ali|阿里云|阿里) provider="aliyun" ;;
      *) provider="cloudflare" ;;
    esac
    [ "$provider" = "none" ] || DNS_PROVIDER="$provider"
  fi

  if [ "$provider" = "none" ]; then
    printf '%s\n' "  已跳过 DNS API 自动配置：请准备为 ${DOMAIN:-你的域名} 手动添加 @ 与 * 的 A 记录（安装结尾给出清单）。" > /dev/tty
    return 0
  fi

  if [ "$provider" = "aliyun" ]; then
    attempt=0
    Ali_Key=""
    Ali_Secret=""
    while [ "$attempt" -lt 3 ]; do
      printf "\n阿里云 AccessKey ID（必填；直接回车跳过自动配置）: " > /dev/tty
      read -r Ali_Key < /dev/tty || true
      Ali_Key="$(printf '%s' "$Ali_Key" | tr -d '[:space:]')"
      if [ -z "$Ali_Key" ]; then
        break
      fi
      printf "\n阿里云 AccessKey Secret（必填，输入时不回显）: " > /dev/tty
      read -rs Ali_Secret < /dev/tty || true
      printf '\n' > /dev/tty
      Ali_Secret="$(printf '%s' "$Ali_Secret" | tr -d '[:space:]')"
      if [ -z "$Ali_Secret" ]; then
        attempt=$((attempt + 1))
        Ali_Key=""
        printf '%s\n' "  AccessKey Secret 不能为空，请重新输入 AccessKey ID 与 AccessKey Secret（ID 直接回车可跳过自动配置，剩余重试 $((3 - attempt)) 次）。" > /dev/tty
        continue
      fi
      probe_rc=0
      ali_creds_probe || probe_rc=$?
      if [ "$probe_rc" = "0" ]; then
        printf '%s\n' "  阿里云 AccessKey 校验通过（能看到目标域名云解析 Zone）。" > /dev/tty
        break
      fi
      if [ "$probe_rc" = "6" ]; then
        attempt=$((attempt + 1))
        Ali_Key=""
        Ali_Secret=""
        printf '%s\n' "  阿里云判定 AccessKey ID/Secret 无效或签名不匹配。常见原因：复制不完整、AccessKey 已禁用/删除、RAM 用户无云解析权限，或本机时间不准确。请修正后重新输入（剩余重试 $((3 - attempt)) 次）。" > /dev/tty
        continue
      fi
      printf '%s\n' "  暂时无法预先校验阿里云 AccessKey（网络不通、权限不足或当前账号下找不到该域名）；将保留并在 DNS 同步阶段复查。" > /dev/tty
      break
    done
    if [ -z "$Ali_Key" ] || [ -z "$Ali_Secret" ]; then
      Ali_Key=""
      Ali_Secret=""
      printf '%s\n' "  已跳过阿里云云解析自动配置：请准备为 ${DOMAIN:-你的域名} 手动添加 @ 与 * 的 A 记录（安装结尾给出清单）。" > /dev/tty
    fi
    return 0
  fi

  attempt=0
  probe_rc=0
  while [ "$attempt" -lt 3 ]; do
    printf "Cloudflare API Token（可留空，留空则需自行配置 DNS，输入不回显）: " > /dev/tty
    read -rs token < /dev/tty || true
    printf '\n' > /dev/tty
    CF_Token="$(printf '%s' "$token" | tr -d '[:space:]')"
    [ -n "$CF_Token" ] || break
    probe_rc=0
    cf_creds_probe || probe_rc=$?
    if [ "$probe_rc" = "0" ]; then
      printf '%s\n' "  Cloudflare Token 校验通过。" > /dev/tty
      break
    fi
    if [ "$probe_rc" = "6" ]; then
      attempt=$((attempt + 1))
      CF_Token=""
      printf '%s\n' "  Cloudflare 判定该 Token 无效或已过期（Invalid API Token）。常见原因：复制不完整/已回滚、Token 过期、权限不含当前域名 Zone，或开启了 Client IP 过滤。请重新生成后再输入（剩余重试 $((3 - attempt)) 次）。" > /dev/tty
      continue
    fi
    printf '%s\n' "  暂时无法预先校验 Token（网络不通或当前账号下找不到该域名 Zone）；将保留并在 DNS 同步阶段复查。" > /dev/tty
    break
  done
  if [ -z "$CF_Token" ] && [ -z "$CF_Key" ]; then
    printf '%s\n' "  已跳过 Cloudflare 自动配置：请准备为 ${DOMAIN:-你的域名} 手动添加 @ 与 * 的 A 记录（安装结尾给出清单）。" > /dev/tty
  fi
}

# 低内存机自动补 swap，避免 dnf 安装 nginx / 解压二进制时被 OOM 杀掉；任何失败只告警。
ensure_swap() {
  [ "${NO_SWAP:-0}" = "1" ] && return 0
  [ "$(id -u)" = "0" ] || return 0

  local mem_mb swap_mb avail_mb swapfile="/var/swap.ddnsto"
  mem_mb="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
  swap_mb="$(free -m 2>/dev/null | awk '/^Swap:/{print $2}')"
  swap_mb="${swap_mb:-0}"

  if [ "$swap_mb" -ge 512 ] || [ "$mem_mb" -ge 1500 ]; then
    return 0
  fi

  avail_mb="$(df -Pm /var 2>/dev/null | awk 'NR==2{print $4}')"
  avail_mb="${avail_mb:-0}"
  if [ "$avail_mb" -lt $((SWAP_MB + 512)) ]; then
    warn "磁盘剩余 ${avail_mb}MB，不足以安全创建 ${SWAP_MB}MB swap，跳过。"
    return 0
  fi

  if swapon --show 2>/dev/null | grep -q "$swapfile"; then
    return 0
  fi

  if [ ! -f "$swapfile" ]; then
    log "内存较小（${mem_mb}MB，swap ${swap_mb}MB），创建 ${SWAP_MB}MB swap ..."
    if ! dd if=/dev/zero of="$swapfile" bs=1M count="$SWAP_MB" status=none; then
      rm -f "$swapfile" 2>/dev/null || true
      warn "swap 文件创建失败，继续安装；若 nginx 安装被 Killed，请手动加 swap 后重跑。"
      return 0
    fi
    chmod 600 "$swapfile"
    if ! mkswap "$swapfile" >/dev/null 2>&1; then
      rm -f "$swapfile" 2>/dev/null || true
      warn "mkswap 失败，跳过 swap。"
      return 0
    fi
  fi

  if swapon "$swapfile" 2>/dev/null; then
    if ! grep -qE "^${swapfile}[[:space:]]" /etc/fstab 2>/dev/null; then
      echo "${swapfile} none swap sw 0 0" >> /etc/fstab
    fi
    ok "已启用 ${SWAP_MB}MB swap（${swapfile}，并写入 /etc/fstab）。"
  else
    warn "swapon 失败，继续安装；若 nginx 安装被 Killed，请手动加 swap 后重跑。"
  fi
  return 0
}

# 证书状态最终确定后，把自动推导的 EXTERNAL_URL 同步回 .env（网关实际以 /api/settings 为准）。
persist_external_url() {
  [ -f "$ENV_FILE" ] || return 0
  local auto="${URL_AUTO:-0}"
  if grep -q '^EXTERNAL_URL=' "$ENV_FILE"; then
    sed -i "s|^EXTERNAL_URL=.*|EXTERNAL_URL=${EXTERNAL_URL}|" "$ENV_FILE"
  else
    echo "EXTERNAL_URL=${EXTERNAL_URL}" >> "$ENV_FILE"
  fi
  if grep -q '^DDNSTO_URL_AUTO=' "$ENV_FILE"; then
    sed -i "s|^DDNSTO_URL_AUTO=.*|DDNSTO_URL_AUTO=${auto}|" "$ENV_FILE"
  else
    echo "DDNSTO_URL_AUTO=${auto}" >> "$ENV_FILE"
  fi
}

# 网关对外地址的权威存储是 data/app.json 的 settings.external_url；EXTERNAL_URL
# 环境变量仅在首装模板里留档，网关运行时并不读取（见 .env 模板注释）。升级时
# /api/settings 不会重放、控制台密码也可能已被修改，因此证书后补导致 http->https
# 收敛后，需要在停服状态直接对齐 app.json，再启动，避免控制台/Agent 命令停留在 ws://。
app_json_path() {
  local p="${DB_PATH:-}"
  if [ -z "$p" ] && [ -f "$ENV_FILE" ]; then
    p="$(awk -F= '/^DB_PATH=/{v=$2} END{print v}' "$ENV_FILE" 2>/dev/null)"
  fi
  printf '%s' "${p:-${DATA_DIR:-/opt/ddnsto/data}/app.json}"
}

read_app_external_url() {
  local f="$1"
  [ -f "$f" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    jq -r '.settings.external_url // empty' "$f" 2>/dev/null || true
  else
    sed -n 's/.*"external_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | tail -1
  fi
}

app_json_valid() {
  local f="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -e . "$f" >/dev/null 2>&1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "$f" >/dev/null 2>&1
  else
    return 0  # 无校验器时不阻断：下面的 sed 只替换已有字符串值，不改动结构
  fi
}

gateway_stop_service() {
  if [ "${METHOD:-binary}" = "docker" ] && command -v docker >/dev/null 2>&1; then
    docker stop ddnsto-gateway >/dev/null 2>&1 || true
  else
    systemctl stop ddnsto-gateway >/dev/null 2>&1 || true
  fi
}

gateway_start_service() {
  if [ "${METHOD:-binary}" = "docker" ] && command -v docker >/dev/null 2>&1; then
    docker start ddnsto-gateway >/dev/null 2>&1 || true
  else
    systemctl start ddnsto-gateway >/dev/null 2>&1 \
      || systemctl restart ddnsto-gateway >/dev/null 2>&1 || true
  fi
}

# 仅替换 settings 中已存在的 external_url 字符串值（该 key 在文件中唯一）。
write_app_external_url() {
  local f="$1" url="$2" esc
  [ -f "$f" ] || return 1
  grep -q '"external_url"' "$f" || return 2
  esc="$(printf '%s' "$url" | sed -e 's/[\\&|]/\\&/g')"
  sed -i -E "s|(\"external_url\"[[:space:]]*:[[:space:]]*\")[^\"]*(\")|\1${esc}\2|" "$f"
}

reconcile_app_external_url() {
  [ -n "${EXTERNAL_URL:-}" ] || return 0
  # 仅在“安装器自动管理地址”或“本次命令行显式指定”时覆盖持久化设置；
  # 其余升级（用户可能在控制台手动维护）只提示，不改写。
  [ "${URL_AUTO:-0}" = "1" ] || [ -n "${CLI_EXTERNAL_URL:-}" ] || return 0

  local f cur bak port i
  f="$(app_json_path)"
  [ -f "$f" ] || return 0  # 首装尚未落盘时由 provision_settings 经 API 写入

  cur="$(read_app_external_url "$f")"
  if [ "${cur%/}" = "${EXTERNAL_URL%/}" ]; then
    return 0
  fi

  log "同步控制台对外地址：${cur:-<空>} -> ${EXTERNAL_URL}（需短暂重启网关）"
  bak="${f}.bak-$(date +%Y%m%d-%H%M%S)"
  cp -a "$f" "$bak"

  gateway_stop_service
  if ! write_app_external_url "$f" "$EXTERNAL_URL" || ! app_json_valid "$f"; then
    warn "控制台地址文件更新失败，已回滚：$f（备份 $bak）"
    cp -a "$bak" "$f" 2>/dev/null || true
    gateway_start_service
    return 1
  fi
  gateway_start_service

  port="$(port_of_listen)"
  for i in 1 2 3 4 5 6; do
    sleep 2
    curl -fsS --max-time 6 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1 && break
  done
  if curl -fsS --max-time 6 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
    ok "控制台系统设置已对齐为 ${EXTERNAL_URL}，设备接入命令将使用 wss/https。"
  else
    warn "地址已写入 ${f}，但网关健康检查未通过；备份 ${bak}，请查 journalctl -u ddnsto-gateway。"
  fi
}

# 手动维护地址（非自动、本次也未显式传参）且与安装器推导值不一致时，只提示不覆盖。
warn_manual_url_mismatch() {
  [ "${UPGRADE:-0}" = "1" ] || return 0
  [ -n "${EXTERNAL_URL:-}" ] || return 0
  [ "${URL_AUTO:-0}" = "1" ] && return 0
  [ -n "${CLI_EXTERNAL_URL:-}" ] && return 0

  local f cur
  f="$(app_json_path)"
  [ -f "$f" ] || return 0
  cur="$(read_app_external_url "$f")"
  if [ -n "$cur" ] && [ "${cur%/}" != "${EXTERNAL_URL%/}" ]; then
    warn "安装器记录地址为 ${EXTERNAL_URL}，控制台系统设置仍为 ${cur}；升级不会覆盖你在控制台保存的值。"
    warn "请在控制台「系统设置」改为 ${EXTERNAL_URL}，或用 --external-url 显式指定后重跑。"
  fi
}

# 顺序：主域 -> 接入层 -> 证书策略 -> 对外地址（默认协议依赖证书计划）。
prompt_domain
choose_ingress
prompt_tls_options
prompt_external_url

case "$INGRESS" in
  nginx|lb|acme|none) ;;
  *) die "无效 --ingress: $INGRESS（可选 nginx|lb|acme|none）" ;;
esac

case "$TLS_MODE" in
  auto|on|off|manual) ;;
  *) die "无效 --tls: $TLS_MODE（可选 auto|on|off|manual）" ;;
esac

if [ -n "$CF_Key" ] && [ -z "$CF_Email" ]; then
  die "使用 Cloudflare Global API Key（--cf-key/CF_Key）时必须同时提供 --cf-email/CF_Email。"
fi
case "$DNS_PROVIDER" in
  auto|cloudflare|aliyun) ;;
  *) die "无效 --dns-provider: $DNS_PROVIDER（可选 auto|cloudflare|aliyun）" ;;
esac
if [ -n "$Ali_Key" ] || [ -n "$Ali_Secret" ]; then
  if [ -z "$Ali_Key" ] || [ -z "$Ali_Secret" ]; then
    die "使用阿里云云解析时必须同时提供 AccessKey ID 与 Secret（--ali-key-id/--ali-key-secret，或 Ali_Key/Ali_Secret）。"
  fi
fi
case "$SWAP_MB" in
  ''|*[!0-9]*) SWAP_MB=1024 ;;
esac

# 内置 ACME 仅在 acme 模式开启；nginx 终止 TLS 或前置 LB 终止时网关自身保持 HTTP。
WANT_ACME_TLS=false
[ "$INGRESS" = "acme" ] && WANT_ACME_TLS=true

[ -n "$DOMAIN" ] || die "首次安装必须提供 --domain <主域名>（或服务器 IP）。"
valid_host_label "$DOMAIN" || die "域名/IP 含非法字符: $DOMAIN"

# 低内存机在任何包安装/解压前先补 swap。
ensure_swap

gen_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-22
  else
    head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-22
  fi
}

download() {
  local url="$1" dest="$2"
  log "下载: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 15 -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=3 -O "$dest" "$url"
  else
    die "未找到 curl/wget。"
  fi
}

verify() {
  local file="$1" url="$2" sum tmp base name
  tmp="$(mktemp)"
  if download "${url}.sha256" "$tmp" 2>/dev/null; then
    sum="$(awk '{print $1}' "$tmp" | tr -dc 'a-fA-F0-9')"
  else
    base="${url%/*}"; name="${url##*/}"
    if download "${base}/SHA256SUMS.txt" "$tmp" 2>/dev/null; then
      sum="$(awk -v f="$name" '$2==f {print $1; exit}' "$tmp" | tr -dc 'a-fA-F0-9')"
    else
      sum=""
    fi
  fi
  rm -f "$tmp"
  if [ -z "$sum" ]; then
    warn "缺少 ${url}.sha256 / SHA256SUMS.txt，跳过校验。"
    return 0
  fi
  if [ "$sum" != "$(sha256sum "$file" | awk '{print $1}')" ]; then
    die "SHA256 校验失败: $file"
  fi
  ok "校验通过: $(basename "$file")"
}

port_of_listen() { echo "$LISTEN" | awk -F: '{print $NF}'; }

write_env_binary() {
  mkdir -p "$DATA_DIR" "$CONSOLE_DIR"
  local first=0
  if [ ! -f "$ENV_FILE" ]; then
    first=1
    [ -n "$PASSWORD" ] || PASSWORD="$(gen_password)"
    umask 077
    cat > "$ENV_FILE" <<EOF
LISTEN_ADDR=${LISTEN}
DB_PATH=${DATA_DIR}/app.json
MAIN_DOMAIN=${DOMAIN}
CONSOLE_DIR=${CONSOLE_DIR}
CONSOLE_USER=${CONSOLE_USER}
CONSOLE_PASSWORD=${PASSWORD}
SESSION_TTL_HOURS=168
TCP_PORT_MIN=20000
TCP_PORT_MAX=20050
ACME_TLS=${WANT_ACME_TLS}
ACME_EMAIL=${ACME_EMAIL}
# 仅安装器记录的对外地址；网关本身不读取此变量，首装后会通过 /api/settings 写入系统设置
EXTERNAL_URL=${EXTERNAL_URL}
EOF
    chmod 600 "$ENV_FILE"
    ok "已生成 $ENV_FILE（权限 600）"
  else
    # 升级：仅同步可能缺失的键，保留密码与数据路径
    grep -q '^MAIN_DOMAIN=' "$ENV_FILE" || echo "MAIN_DOMAIN=${DOMAIN}" >> "$ENV_FILE"
    grep -q '^LISTEN_ADDR=' "$ENV_FILE" || echo "LISTEN_ADDR=${LISTEN}" >> "$ENV_FILE"
    ok "沿用已有 $ENV_FILE（未覆盖管理员密码）"
  fi
  FIRST_INSTALL="$first"
}

install_binary() {
  [ "$(uname -m)" = "x86_64" ] || die "二进制一键包目前仅提供 linux/amd64；ARM 请用 Docker 多阶段构建或自行编译。"
  mkdir -p "$OPT_DIR" "$DATA_DIR" "$CONSOLE_DIR"

  local gw_url ui_url gw_tmp ui_tmp ts
  gw_url="${DOWNLOAD_BASE}/ddnsto-gateway-linux-amd64"
  ui_url="${DOWNLOAD_BASE}/console-index.html"

  gw_tmp="$(mktemp)"; ui_tmp="$(mktemp)"
  download "$gw_url" "$gw_tmp"; verify "$gw_tmp" "$gw_url"
  download "$ui_url" "$ui_tmp"

  # 升级前备份
  if [ -x "${OPT_DIR}/gateway" ] || [ -f "${CONSOLE_DIR}/index.html" ]; then
    ts="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "${OPT_DIR}/backup-${ts}"
    [ -x "${OPT_DIR}/gateway" ] && cp -a "${OPT_DIR}/gateway" "${OPT_DIR}/backup-${ts}/gateway.bak"
    [ -f "${CONSOLE_DIR}/index.html" ] && cp -a "${CONSOLE_DIR}/index.html" "${OPT_DIR}/backup-${ts}/index.html.bak"
    log "旧版本已备份到 ${OPT_DIR}/backup-${ts}"
  fi

  install -m 0755 "$gw_tmp" "${OPT_DIR}/gateway"
  install -m 0644 "$ui_tmp" "${CONSOLE_DIR}/index.html"
  rm -f "$gw_tmp" "$ui_tmp"
  ok "网关与控制台已就位"

  # 可选：下载 nginx 反代模板供参考（失败不影响安装；nginx 模式由脚本直接渲染生效配置）
  if [ ! -f "${OPT_DIR}/nginx-ddnsto.conf.example" ]; then
    curl -fsSL "${DOWNLOAD_BASE}/nginx-ddnsto.conf.example" \
      -o "${OPT_DIR}/nginx-ddnsto.conf.example" 2>/dev/null || true
  fi

  write_env_binary

  cat > "$UNIT_FILE" <<'EOF'
[Unit]
Description=DDNSTO Self-Hosted Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/ddnsto
EnvironmentFile=/opt/ddnsto/.env
ExecStart=/opt/ddnsto/gateway
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable ddnsto-gateway >/dev/null 2>&1 || true
  systemctl restart ddnsto-gateway

  local port; port="$(port_of_listen)"
  sleep 2
  if curl -fsS "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
    ok "健康检查通过（127.0.0.1:${port}/api/health）。"
  else
    GATEWAY_RC=1
    warn "健康检查未通过，请看日志：journalctl -u ddnsto-gateway -n 80 --no-pager"
    systemctl status ddnsto-gateway --no-pager -l || true
  fi
}

install_docker() {
  command -v docker >/dev/null 2>&1 || die "未安装 Docker。"
  docker info >/dev/null 2>&1 || die "Docker 守护进程不可用（请用 root / sudo）。"
  mkdir -p "$DATA_DIR"

  local first=0
  if [ ! -f "$ENV_FILE" ]; then
    first=1
    [ -n "$PASSWORD" ] || PASSWORD="$(gen_password)"
    umask 077
    # 容器内路径：数据挂载到 /data，控制台在镜像内 /app/console
    cat > "$ENV_FILE" <<EOF
LISTEN_ADDR=${LISTEN}
DB_PATH=/data/app.json
CONSOLE_DIR=/app/console
MAIN_DOMAIN=${DOMAIN}
CONSOLE_USER=${CONSOLE_USER}
CONSOLE_PASSWORD=${PASSWORD}
SESSION_TTL_HOURS=168
TCP_PORT_MIN=20000
TCP_PORT_MAX=20050
ACME_TLS=${WANT_ACME_TLS}
ACME_EMAIL=${ACME_EMAIL}
# 仅安装器记录的对外地址；网关本身不读取此变量，首装后会通过 /api/settings 写入系统设置
EXTERNAL_URL=${EXTERNAL_URL}
EOF
    chmod 600 "$ENV_FILE"
  fi
  FIRST_INSTALL="$first"

  cat > "$DOCKER_COMPOSE" <<EOF
services:
  ddnsto-gateway:
    image: ${GATEWAY_IMAGE}
    container_name: ddnsto-gateway
    network_mode: host
    restart: unless-stopped
    env_file: .env
    volumes:
      - ./data:/data
      - /etc/localtime:/etc/localtime:ro
      - /usr/share/zoneinfo:/usr/share/zoneinfo:ro
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF

  if docker compose version >/dev/null 2>&1; then
    ( cd "$OPT_DIR" && docker compose up -d )
  else
    ( cd "$OPT_DIR" && docker-compose up -d )
  fi
  sleep 3
  local port; port="$(port_of_listen)"
  if curl -fsS "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
    ok "容器已启动且健康检查通过。"
  else
    GATEWAY_RC=1
    warn "健康检查未通过：cd $OPT_DIR && docker compose logs --tail=80"
  fi
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

external_to_ws() {
  case "$1" in
    https://*) printf 'wss://%s' "${1#https://}" ;;
    http://*)  printf 'ws://%s'  "${1#http://}" ;;
    *)         printf 'wss://%s' "$1" ;;
  esac
}

# 首装服务就绪后，用初始管理员登录并把域名/对外 API 写入系统设置。
# 只尝试一次登录，避免认证尚未就绪时反复失败触发登录锁定；任何失败都不阻断安装。
provision_settings() {
  [ "${FIRST_INSTALL:-0}" = "1" ] || return 0
  [ -n "$EXTERNAL_URL" ] || return 0
  [ -n "$PASSWORD" ] || return 0

  local port base login token payload
  port="$(port_of_listen)"
  base="http://127.0.0.1:${port}"
  sleep 2

  login="$(curl -fsS --max-time 8 -X POST "${base}/api/auth/login" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"$(json_escape "$CONSOLE_USER")\",\"password\":\"$(json_escape "$PASSWORD")\"}" 2>/dev/null || true)"
  token="$(printf '%s' "$login" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  if [ -z "$token" ]; then
    warn "未能自动登录写入对外 API（认证初始化中或初始密码已变更）。"
    warn "请登录控制台「系统设置」确认主域名与对外 API：${EXTERNAL_URL}"
    return 0
  fi

  payload="$(printf '{"main_domain":"%s","external_url":"%s","acme_email":"%s","acme_tls":%s}' \
    "$(json_escape "$DOMAIN")" "$(json_escape "$EXTERNAL_URL")" "$(json_escape "$ACME_EMAIL")" "$WANT_ACME_TLS")"
  if curl -fsS --max-time 8 -X PUT "${base}/api/settings" \
      -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
      -d "$payload" >/dev/null 2>&1; then
    ok "已将主域名与对外 API 写入控制台设置：${EXTERNAL_URL}"
  else
    warn "对外 API 自动写入失败，请在控制台「系统设置」手动确认：${EXTERNAL_URL}"
  fi
}

# ---------------------------------------------------------------------------
# 接入层：本机 nginx 全量反代（控制台/API/WS/隧道均由网关按 Host 分流，
# 因此不再分离 /var/www 静态目录，避免文件缺失导致 404）。
# ---------------------------------------------------------------------------
nginx_server_names() {
  local d="$DOMAIN"
  if [[ "$d" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s' "$d"
  else
    printf '%s www.%s *.%s' "$d" "$d" "$d"
  fi
}

cert_dir() { printf '/etc/nginx/certs/%s' "$DOMAIN"; }

ensure_nginx_cert() {
  # 命令行显式证书优先；否则使用约定目录 /etc/nginx/certs/<domain>/。
  if [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] && [ -f "$TLS_CERT" ] && [ -f "$TLS_KEY" ]; then
    return 0
  fi
  local dir
  dir="$(cert_dir)"
  if [ -f "${dir}/fullchain.pem" ] && [ -f "${dir}/key.pem" ]; then
    TLS_CERT="${dir}/fullchain.pem"
    TLS_KEY="${dir}/key.pem"
    return 0
  fi
  TLS_CERT=""; TLS_KEY=""
  return 1
}

# 证书 SAN 是否覆盖泛域 *.domain（决定能否给设备子域开 443）。
cert_covers_wildcard() {
  local crt="$1"
  command -v openssl >/dev/null 2>&1 || return 1
  openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null \
    | grep -qi "\*\.\(${DOMAIN}\)\([^A-Za-z0-9._-]\|$\)"
}

# acme 可执行路径通过全局变量返回，而不是 stdout：本函数的安装过程日志若走
# stdout，会被 `acme="$(ensure_acme_sh)"` 一并捕获，把日志行混进命令路径，
# 导致首次安装后执行 acme 时报“没有那个文件或目录”。
ACME_BIN=""
ensure_acme_sh() {
  ACME_BIN="${ACME_HOME}/acme.sh"
  if [ -x "$ACME_BIN" ]; then
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    warn "未找到 curl，无法安装 acme.sh。" >&2
    ACME_BIN=""
    return 1
  fi
  log "安装 acme.sh（Let's Encrypt 客户端）..." >&2
  ACME_EMAIL="${ACME_EMAIL:-admin@${DOMAIN}}"
  if curl -fsSL https://get.acme.sh | sh -s email="$ACME_EMAIL" >/tmp/ddnsto-acme-install.log 2>&1; then
    [ -x "$ACME_BIN" ] && return 0
  fi
  cat /tmp/ddnsto-acme-install.log >&2 2>/dev/null || true
  ACME_BIN=""
  return 1
}

# 申请并安装证书到约定目录。成功返回 0 并设置 TLS_CERT/TLS_KEY；失败返回 1。
# 有 Cloudflare / 阿里云云解析 API 凭据：DNS-01，一张证书覆盖 主域/泛域；
# 否则 HTTP-01 仅主域(+www)。
issue_and_install_cert() {
  is_fqdn_domain || return 1
  local cdir logf rc=0 acme provider=""
  ensure_acme_sh || return 1
  acme="$ACME_BIN"
  [ -x "$acme" ] || return 1
  cdir="$(cert_dir)"
  mkdir -p "$cdir"
  ACME_EMAIL="${ACME_EMAIL:-admin@${DOMAIN}}"
  logf="/tmp/ddnsto-acme-issue-${DOMAIN}.log"

  provider="$(dns_provider_effective)"

  # 目标目录已有证书：默认直接复用；仅当显式提供 DNS API 凭据且现有证书不含泛域时升级。
  if [ -f "$cdir/fullchain.pem" ] && [ -f "$cdir/key.pem" ]; then
    if [ -z "$provider" ] || cert_covers_wildcard "$cdir/fullchain.pem"; then
      TLS_CERT="$cdir/fullchain.pem"; TLS_KEY="$cdir/key.pem"
      return 0
    fi
  fi

  "$acme" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
  "$acme" --register-account -m "$ACME_EMAIL" >/dev/null 2>&1 || true

  if [ "$provider" = "cloudflare" ]; then
    # 注意：*.主域 已覆盖 www 等所有一级子域，不能再把 www 作为独立 SAN 一起请求，
    # 否则 Let's Encrypt 返回 400 “redundant with a wildcard domain”。根域不在泛域内，需单独包含。
    log "通过 Cloudflare DNS-01 申请证书（${DOMAIN} 与 *.${DOMAIN}，泛域已含 www）..."
    (
      if [ -n "$CF_Token" ]; then
        export CF_Token
        [ -n "$CF_Account_ID" ] && export CF_Account_ID
      else
        export CF_Key="$CF_Key"
        export CF_Email="$CF_Email"
      fi
      "$acme" --issue --dns dns_cf --ecc \
        -d "$DOMAIN" -d "*.${DOMAIN}"
    ) >"$logf" 2>&1 || rc=$?
  elif [ "$provider" = "aliyun" ]; then
    log "通过阿里云云解析 DNS-01 申请证书（${DOMAIN} 与 *.${DOMAIN}，泛域已含 www）..."
    (
      export Ali_Key="$Ali_Key"
      export Ali_Secret="$Ali_Secret"
      "$acme" --issue --dns dns_ali --ecc \
        -d "$DOMAIN" -d "*.${DOMAIN}"
    ) >"$logf" 2>&1 || rc=$?
  else
    log "通过 HTTP-01 申请主域证书（${DOMAIN}、www.${DOMAIN}）..."
    "$acme" --issue --ecc --webroot "$ACME_WEBROOT" \
      -d "$DOMAIN" -d "www.${DOMAIN}" >"$logf" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
      warn "包含 www.${DOMAIN} 的签发未成功，回退仅签主域 ${DOMAIN}（详见 $logf）..."
      rc=0
      "$acme" --issue --ecc --webroot "$ACME_WEBROOT" \
        -d "$DOMAIN" >>"$logf" 2>&1 || rc=$?
    fi
  fi

  if [ "$rc" -ne 0 ]; then
    warn "证书签发失败（acme.sh 退出码 $rc），日志末尾："
    tail -n 25 "$logf" >&2 2>/dev/null || true
    return 1
  fi

  log "安装证书到 $cdir ..."
  if ! "$acme" --install-cert --ecc -d "$DOMAIN" \
      --key-file "$cdir/key.pem" \
      --fullchain-file "$cdir/fullchain.pem" \
      --reloadcmd "nginx -t >/dev/null 2>&1 && systemctl reload nginx" >>"$logf" 2>&1; then
    warn "证书安装失败，日志末尾："
    tail -n 25 "$logf" >&2 2>/dev/null || true
    return 1
  fi

  [ -f "$cdir/fullchain.pem" ] && [ -f "$cdir/key.pem" ] || return 1
  chmod 600 "$cdir/key.pem" 2>/dev/null || true
  TLS_CERT="$cdir/fullchain.pem"
  TLS_KEY="$cdir/key.pem"
  if cert_covers_wildcard "$TLS_CERT"; then
    ok "泛域证书就绪：${DOMAIN} 与 *.${DOMAIN}（泛域已覆盖 www 等一级子域）"
  else
    ok "主域证书就绪：${DOMAIN}（含 www，若其解析有效）"
  fi
  return 0
}

# 公共反代指令（含 location /）。nginx 的 $变量在引号 heredoc 中原样保留，
# __PORT__ 由 render_nginx_conf 末尾统一 sed 替换。
emit_nginx_proxy_location() {
  cat <<'NGINX_PROXY'
    client_max_body_size 100m;

    proxy_http_version 1.1;
    proxy_set_header Host              $host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $ddnsto_xfp;
    proxy_set_header Upgrade           $http_upgrade;
    proxy_set_header Connection        $ddnsto_upgrade_conn;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_buffering off;

    location / {
        proxy_pass http://ddnsto_gateway;
    }
NGINX_PROXY
}

# ACME HTTP-01 校验目录（webroot 方式）。
emit_nginx_acme_location() {
  cat <<'NGINX_ACME'
    location ^~ /.well-known/acme-challenge/ {
        root __WEBROOT__;
        default_type "text/plain";
    }
NGINX_ACME
}

# 弱网业务子域启动看护脚本。只操作兼容应用已有的 .startup-screen；
# 对没有该节点的其他映射无副作用，Vue 挂载替换 #stepin-app 后节点会自然消失。
write_nginx_app_watch_js() {
  install -d -m 0755 "$NGINX_APP_STATIC_DIR"
  cat > "$NGINX_APP_STATIC_DIR/ddnsto-app-watch.js" <<'NGINX_APP_WATCH_JS'
(function () {
  'use strict';
  var started = Date.now();
  var retryShown = false;

  function byId(id) { return document.getElementById(id); }
  function setText(msg) {
    var el = byId('startup-status-text');
    if (el) { el.textContent = msg; }
  }
  function showRetry() {
    if (retryShown) { return; }
    retryShown = true;
    var box = document.querySelector('.startup-progress');
    if (!box) { return; }
    var btn = document.createElement('button');
    btn.type = 'button';
    btn.textContent = '重新加载';
    btn.style.cssText = 'display:block;margin:16px auto 0;padding:10px 22px;border:0;border-radius:999px;color:#07111f;background:linear-gradient(90deg,#6cb7ff,#f2b35e);font-weight:700;font-size:14px;';
    btn.addEventListener('click', function () { window.location.reload(); });
    box.appendChild(btn);
  }

  try { document.documentElement.classList.add('login-startup-active'); } catch (e) {}

  var timer = window.setInterval(function () {
    var app = byId('stepin-app');
    if (app && (app.hasAttribute('data-v-app') || app.querySelector('form,input,.ant-layout,.stepin-view'))) {
      window.clearInterval(timer);
      return;
    }
    var sec = Math.floor((Date.now() - started) / 1000);
    if (sec === 8) { setText('弱网正在加载系统资源，请稍候'); }
    if (sec === 25) { setText('移动网络较慢，仍在下载必要文件'); }
    if (sec >= 60) {
      setText('加载时间过长，可检查信号后重新加载');
      showRetry();
    }
  }, 1000);

  window.addEventListener('error', function (event) {
    var target = event && event.target;
    if (target && target.tagName && /^(SCRIPT|LINK|IMG)$/.test(target.tagName)) {
      setText('资源加载中断，请重新加载');
      showRetry();
    }
  }, true);
})();
NGINX_APP_WATCH_JS
  chmod 644 "$NGINX_APP_STATIC_DIR/ddnsto-app-watch.js"
}

# 泛域业务映射的弱网优化入口：静态资源边缘缓存、HTML 启动看护和分阶段耗时日志。
emit_nginx_wildcard_proxy_location() {
  cat <<'NGINX_WILDCARD_PROXY'
    access_log /var/log/nginx/ddnsto-app-timed.log ddnsto_timed;

    client_max_body_size 100m;

    proxy_http_version 1.1;
    proxy_set_header Host              $host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $ddnsto_xfp;
    proxy_set_header Upgrade           $http_upgrade;
    proxy_set_header Connection        $ddnsto_upgrade_conn;
    proxy_set_header Accept-Encoding   $ddnsto_upstream_accept_encoding;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_buffering off;

    location = /ddnsto-app-watch.js {
        root __APP_STATIC_DIR__;
        default_type application/javascript;
        add_header Cache-Control "no-cache, must-revalidate" always;
    }

    add_header Cache-Control $ddnsto_wild_cache always;

    location ^~ /assets/ {
        proxy_pass http://ddnsto_gateway;
        proxy_buffering on;
        proxy_buffer_size 32k;
        proxy_buffers 32 256k;
        proxy_busy_buffers_size 512k;
        proxy_max_temp_file_size 200m;

        proxy_cache ddnsto_app_assets;
        proxy_cache_key $scheme$request_method$host$request_uri;
        proxy_cache_valid 200 1d;
        proxy_cache_lock on;
        proxy_cache_use_stale error timeout updating http_502 http_503 http_504;
        proxy_cache_background_update on;

        add_header Cache-Control "no-cache, must-revalidate" always;
        add_header X-DDNSTO-Cache $upstream_cache_status always;
    }

    location / {
        proxy_pass http://ddnsto_gateway;

        sub_filter_once on;
        sub_filter '</head>' '<style id="ddnsto-boot-style">html.app-preload-light .startup-screen,html.app-preload-dark .startup-screen{display:grid!important}</style></head>';
        sub_filter '</body>' '<script src="/ddnsto-app-watch.js"></script></body>';
    }
NGINX_WILDCARD_PROXY
}

render_nginx_conf() {
  local port domain webroot cert key wildcard=0
  port="$(port_of_listen)"
  domain="$DOMAIN"
  webroot="$ACME_WEBROOT"
  ensure_nginx_cert || true
  write_nginx_app_watch_js
  cert="$TLS_CERT"; key="$TLS_KEY"
  if [ -n "$cert" ] && cert_covers_wildcard "$cert"; then wildcard=1; fi

  {
    cat <<'NGINX_HEADER'
# 由 ddnsto server-install.sh 自动生成，可按需修改后 nginx -t && systemctl reload nginx。
# 链路: 客户端/前置LB -> 本机 nginx(:80/:443) -> 网关 127.0.0.1:__PORT__
# 网关统一托管控制台静态页、/api、/ws 与泛域隧道，这里全量透传，不单独 root 静态目录。

map $http_upgrade $ddnsto_upgrade_conn {
    default upgrade;
    ''      close;
}

# 前置 LB/CDN 可能已写入 X-Forwarded-Proto；存在则保留，否则回退为本层协议。
map $http_x_forwarded_proto $ddnsto_xfp {
    default $http_x_forwarded_proto;
    ''      $scheme;
}

# 业务子域缓存策略：API 禁缓存，带哈希静态资源允许协商缓存，HTML/前端路由每次校验。
map $uri $ddnsto_wild_cache {
    default "";
    "~*^/api/" "no-store";
    "~*^/assets/" "no-cache, must-revalidate";
    "~*\.html?$" "no-cache, must-revalidate";
    "~^[^.]*$" "no-cache, must-revalidate";
}

# HTML 需要做 sub_filter 注入，回源时要求不压缩；/assets/ 固定 gzip，
# 避免部分源站低压缩级 br 包反而更大，也提高弱网缓存命中率。
map $uri $ddnsto_upstream_accept_encoding {
    default $http_accept_encoding;
    "~*^/api/" $http_accept_encoding;
    "~*^/assets/" "gzip";
    "~*\.html?$" "identity";
    "~^/[^.]*$" "identity";
}

proxy_cache_path __APP_CACHE_DIR__ levels=1:2 keys_zone=ddnsto_app_assets:20m max_size=500m inactive=30d use_temp_path=off;

log_format ddnsto_timed '$remote_addr - $remote_user [$time_local] "$request" $status $body_bytes_sent "$http_referer" "$http_user_agent" '
                         'rt=$request_time uct=$upstream_connect_time uht=$upstream_header_time urt=$upstream_response_time cache=$upstream_cache_status';

upstream ddnsto_gateway {
    server 127.0.0.1:__PORT__;
    keepalive 32;
}
NGINX_HEADER

    if is_ipv4 "$domain"; then
      echo
      cat <<'NGINX_IP80'
server {
    listen 80;
    server_name __DOMAIN__;
NGINX_IP80
      emit_nginx_proxy_location
      echo "}"
      if [ -n "$cert" ] && [ -n "$key" ]; then
        echo
        cat <<'NGINX_IP443'
server {
    listen 443 ssl http2;
    server_name __DOMAIN__;

    ssl_certificate     __CERT__;
    ssl_certificate_key __KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:DDNSTOSSL:10m;
NGINX_IP443
        emit_nginx_proxy_location
        echo "}"
      fi
    else
      # ---------- 主域 / www ----------
      echo
      if [ -n "$cert" ] && [ -n "$key" ]; then
        cat <<'NGINX_ROOT80_REDIR'
server {
    listen 80;
    server_name __DOMAIN__ www.__DOMAIN__;

NGINX_ROOT80_REDIR
        emit_nginx_acme_location
        cat <<'NGINX_REDIR_LOC'

    location / {
        return 301 https://$host$request_uri;
    }
}
NGINX_REDIR_LOC

        echo
        cat <<'NGINX_ROOT443'
server {
    listen 443 ssl http2;
    server_name __DOMAIN__ www.__DOMAIN__;

    ssl_certificate     __CERT__;
    ssl_certificate_key __KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:DDNSTOSSL:10m;
NGINX_ROOT443
        emit_nginx_proxy_location
        echo "}"
      else
        # 证书未就绪：80 直接反代并保留 ACME 目录，保证签发期与安装期健康检查可用。
        cat <<'NGINX_ROOT80_PROXY'
server {
    listen 80;
    server_name __DOMAIN__ www.__DOMAIN__;

NGINX_ROOT80_PROXY
        emit_nginx_acme_location
        emit_nginx_proxy_location
        echo "}"
      fi

      # ---------- 设备泛域 *.domain ----------
      if [ "$wildcard" = "1" ]; then
        echo
        cat <<'NGINX_WC80_REDIR'
server {
    listen 80;
    server_name *.__DOMAIN__;

NGINX_WC80_REDIR
        emit_nginx_acme_location
        cat <<'NGINX_REDIR_LOC2'

    location / {
        return 301 https://$host$request_uri;
    }
}
NGINX_REDIR_LOC2

        echo
        cat <<'NGINX_WC443'
server {
    listen 443 ssl http2;
    server_name *.__DOMAIN__;

    ssl_certificate     __CERT__;
    ssl_certificate_key __KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:DDNSTOSSL:10m;
NGINX_WC443
        emit_nginx_wildcard_proxy_location
        echo "}"
      else
        # 无泛域证书：设备子域继续 HTTP 全量反代，不强制跳转到名称不匹配的 443。
        echo
        cat <<'NGINX_WC80_PROXY'
server {
    listen 80;
    server_name *.__DOMAIN__;

NGINX_WC80_PROXY
        emit_nginx_acme_location
        emit_nginx_wildcard_proxy_location
        echo "}"
      fi
    fi
  } | sed \
      -e "s@__PORT__@${port}@g" \
      -e "s@__DOMAIN__@${domain}@g" \
      -e "s@__WEBROOT__@${webroot}@g" \
      -e "s@__CERT__@${cert}@g" \
      -e "s@__KEY__@${key}@g" \
      -e "s@__APP_CACHE_DIR__@${NGINX_APP_CACHE_DIR}@g" \
      -e "s@__APP_STATIC_DIR__@${NGINX_APP_STATIC_DIR}@g" \
    > "$NGINX_CONF"
}

# 返回码：0=nginx 可用（TLS 就绪或显式仅 HTTP）；2=HTTP 可用但自动证书失败；1=nginx 安装/配置/健康失败。
configure_nginx() {
  local port tls_rc=0 scheme="http" hc=0 i
  port="$(port_of_listen)"

  if ! command -v nginx >/dev/null 2>&1; then
    log "未检测到 nginx，通过系统包管理器安装（低内存机已先启用 swap）..."
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y nginx || { sleep 3; dnf install -y nginx; } \
        || { warn "nginx 安装失败（dnf）。可手动安装后幂等重跑：--ingress nginx"; return 1; }
    elif command -v yum >/dev/null 2>&1; then
      yum install -y nginx || { warn "nginx 安装失败（yum）。可手动安装后重跑：--ingress nginx"; return 1; }
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y nginx \
        || { warn "nginx 安装失败（apt）。可手动安装后重跑：--ingress nginx"; return 1; }
    else
      warn "未找到 dnf/yum/apt-get，请手动安装 nginx 后参考 ${OPT_DIR}/nginx-ddnsto.conf.example。"
      return 1
    fi
  fi

  if ss -ltn 2>/dev/null | grep -qE ":80\b" && ! ss -ltnp 2>/dev/null | grep -q 'nginx'; then
    warn "80 端口已被非 nginx 进程占用，未写入/重启 nginx 以免冲突。请释放 80 后重跑 --ingress nginx。"
    ss -ltnp 2>/dev/null | grep -E ':80\b' || true
    return 1
  fi

  mkdir -p /etc/nginx/conf.d "${ACME_WEBROOT}/.well-known/acme-challenge"
  install -d -m 0755 "$NGINX_APP_CACHE_DIR"
  if id nginx >/dev/null 2>&1; then
    chown nginx:nginx "$NGINX_APP_CACHE_DIR" 2>/dev/null || true
  elif id www-data >/dev/null 2>&1; then
    chown www-data:www-data "$NGINX_APP_CACHE_DIR" 2>/dev/null || true
  fi

  # 严格 umask(077) 下首次创建的 /var/www 可能是 700，nginx worker 无法穿越
  # 目录读取 ACME challenge，Let's Encrypt 回连会得到 403。仅放开目录遍历/读。
  chmod 755 "$ACME_WEBROOT" \
    "$ACME_WEBROOT/.well-known" \
    "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true
  case "$ACME_WEBROOT" in
    /var/www/*) chmod 755 /var/www 2>/dev/null || true ;;
  esac

  # RHEL 系 SELinux：允许 nginx 读 ACME webroot、回源本机端口，否则会 403/502。
  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    chcon -R -t httpd_sys_content_t "$ACME_WEBROOT" 2>/dev/null || true
    if command -v setsebool >/dev/null 2>&1; then
      setsebool -P httpd_can_network_connect 1 2>/dev/null \
        || warn "setsebool httpd_can_network_connect 未成功，若 nginx 502 请手动执行：setsebool -P httpd_can_network_connect 1"
    fi
  fi

  if [ -f "$NGINX_CONF" ]; then
    cp -a "$NGINX_CONF" "${NGINX_CONF}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
  fi

  # 第一次渲染：无证书时为 80 反代 + ACME 校验目录，先让 80 可用以完成 HTTP-01。
  render_nginx_conf || { warn "nginx 配置渲染失败：$NGINX_CONF"; return 1; }
  if ! nginx -t; then
    warn "nginx -t 校验失败，未重载。请检查 ${NGINX_CONF} 与证书路径。"
    return 1
  fi
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx || systemctl reload nginx || true
  sleep 1

  # 自动签发证书（已有证书则复用；显式给 Cloudflare/阿里云凭据且现证书非泛域时升级为 DNS-01）。
  if ! ensure_nginx_cert; then
    if tls_auto_enabled; then
      if issue_and_install_cert; then
        render_nginx_conf || return 1
        if nginx -t; then
          systemctl reload nginx || systemctl restart nginx || true
          sleep 1
        else
          tls_rc=1
          warn "证书已签发，但最终 nginx 配置校验未通过；80 兜底服务仍在运行，请检查 $NGINX_CONF。"
        fi
      else
        tls_rc=1
        warn "HTTPS 自动签发未完成，nginx 暂以 HTTP(80) 反代兜底；DNS/安全组修好后可幂等重跑。"
      fi
    fi
  elif [ "$(dns_provider_effective)" != "" ]; then
    if issue_and_install_cert; then
      render_nginx_conf || return 1
      if nginx -t; then
        systemctl reload nginx || systemctl restart nginx || true
        sleep 1
      else
        tls_rc=1
      fi
    else
      tls_rc=1
    fi
  fi

  # 本机健康检查（证书就绪走 https 回环 -k；否则走 http），带少量重试等待网关启动。
  ensure_nginx_cert && scheme="https"
  for i in 1 2 3 4 5; do
    if [ "$scheme" = "https" ]; then
      curl -kfsS --max-time 8 -H "Host: ${DOMAIN}" "https://127.0.0.1/api/health" >/dev/null 2>&1 && { hc=1; break; }
    else
      curl -fsS --max-time 8 -H "Host: ${DOMAIN}" "http://127.0.0.1/api/health" >/dev/null 2>&1 && { hc=1; break; }
    fi
    sleep 2
  done

  if [ "$hc" != "1" ]; then
    warn "nginx 本机健康检查未通过（${scheme}）。排查：nginx -t、systemctl status nginx、tail -n 50 /var/log/nginx/error.log"
    return 1
  fi

  if [ "$scheme" = "https" ]; then
    ok "nginx 已监听 80/443 并反代到 127.0.0.1:${port}，HTTPS 健康检查通过（Host=${DOMAIN}）。"
  else
    ok "nginx 已监听 80 并反代到 127.0.0.1:${port}，HTTP 健康检查通过（Host=${DOMAIN}）。"
  fi

  if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-service=http >/dev/null 2>&1 || true
    if ensure_nginx_cert; then
      firewall-cmd --permanent --add-service=https >/dev/null 2>&1 || true
    fi
    firewall-cmd --reload >/dev/null 2>&1 || true
    ok "firewalld 已放行 http(s)。云安全组仍需在云控制台放行入方向 TCP 80/443。"
  fi

  if [ "$tls_rc" -ne 0 ]; then
    return 2
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 前缀子域证书自动对齐（HTTP-01）。
# nginx 模式且未使用 DNS-01 泛域证书时，控制台后续新增的“外网域名”前缀不会
# 出现在首装证书 SAN 中。这里生成一个独立脚本，由 systemd timer 周期执行：
# 从 data/app.json 读取已启用的域名型前缀，缺哪个就用 webroot HTTP-01 重签
# （根域 + www + 全部前缀），安装到约定证书目录并 reload nginx。
# 已覆盖 *.主域 的 DNS-01 证书、或用户通过 --tls-cert 提供的外部证书不接管。
# ---------------------------------------------------------------------------
CERT_RECONCILE_BIN="${OPT_DIR}/bin/ddnsto-cert-reconcile.sh"

install_cert_reconciler() {
  [ "$INGRESS" = "nginx" ] || return 0
  command -v systemctl >/dev/null 2>&1 || {
    warn "无 systemd，跳过证书自动对齐定时器；需要时可手动运行 ${CERT_RECONCILE_BIN}。"
    return 0
  }

  mkdir -p "${OPT_DIR}/bin"
  cat > "$CERT_RECONCILE_BIN" <<'DDNSTO_RECONCILE_EOF'
#!/usr/bin/env bash
# 由 ddnsto server-install.sh 生成：按控制台映射前缀自动补齐 HTTP-01 证书。
# 无新增前缀时静默退出；日志：journalctl -u ddnsto-cert-reconcile。
set -uo pipefail

ENV_FILE="/opt/ddnsto/.env"
[ -f "$ENV_FILE" ] || exit 0

env_val() {
  awk -F= -v k="$1" '$1==k { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE" 2>/dev/null
}

DOMAIN="$(env_val MAIN_DOMAIN)"
INGRESS_MODE="$(env_val DDNSTO_INGRESS)"
WEBROOT="$(env_val DDNSTO_ACME_WEBROOT)"; WEBROOT="${WEBROOT:-/var/www/acme}"
ACME_HOME_DIR="$(env_val ACME_HOME)"; ACME_HOME_DIR="${ACME_HOME_DIR:-/root/.acme.sh}"
ACME="$ACME_HOME_DIR/acme.sh"
ACME_EMAIL="$(env_val ACME_EMAIL)"
APP_JSON="/opt/ddnsto/data/app.json"
# systemd 服务不继承登录 shell 的 HOME；不固定工作目录时 acme.sh 会落到 /.acme.sh 并误用 ZeroSSL。
export HOME="${HOME:-/root}"
export LE_WORKING_DIR="$ACME_HOME_DIR"
export LE_CONFIG_HOME="$ACME_HOME_DIR"
export CERT_HOME="$ACME_HOME_DIR"

[ "$INGRESS_MODE" = "nginx" ] || exit 0
[ -n "$DOMAIN" ] || exit 0
case "$DOMAIN" in *.*) ;; *) exit 0 ;; esac
[ -x "$ACME" ] || exit 0
[ -f "$APP_JSON" ] || exit 0

CERT_DIR="/etc/nginx/certs/$DOMAIN"
CERT="$CERT_DIR/fullchain.pem"
KEY="$CERT_DIR/key.pem"

# 若 nginx 已指向约定目录之外的证书（--tls-cert 外部证书），不接管。
if grep -q 'ssl_certificate' /etc/nginx/conf.d/ddnsto.conf 2>/dev/null && \
   ! grep -Fq "$CERT" /etc/nginx/conf.d/ddnsto.conf 2>/dev/null; then
  exit 0
fi
# 证书文件缺失时也继续（首装签发失败后由定时器自动重试），不再直接退出。

# DNS-01 泛域证书已覆盖所有一级子域，无需再按前缀做 HTTP-01。
SAN_RAW="$(openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null || true)"
if printf '%s' "$SAN_RAW" | tr ',' '\n' | sed -E 's/^[[:space:]]*DNS://; s/[[:space:]]*$//' \
    | grep -Fqx "*.$DOMAIN"; then
  exit 0
fi

# 读取启用中的域名型映射前缀（排除 TCP/RDP/SSH/VNC 等四层映射），仅保留合法 DNS 标签。
SUBS=()
while IFS= read -r p; do
  [ -n "$p" ] && SUBS+=("$p")
done < <(python3 - "$APP_JSON" <<'PY'
import json, sys, re
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    sys.exit(0)
tcp = {"tcp", "rdp", "ssh", "vnc"}
seen = set()
for m in d.get("mappings", []) or []:
    if not m.get("enabled", True):
        continue
    if str(m.get("protocol", "")).lower() in tcp:
        continue
    p = str(m.get("prefix", "") or "").strip().lower()
    if p == "www" or p in seen:
        continue
    if re.fullmatch(r"[a-z0-9](?:[a-z0-9_-]{0,61}[a-z0-9])?", p):
        seen.add(p)
        print(p)
PY
)

# 期望 SAN：根域 + www（安装器默认包含）+ 全部业务前缀。
WANT=("$DOMAIN" "www.$DOMAIN")
for p in ${SUBS[@]+"${SUBS[@]}"}; do
  WANT+=("$p.$DOMAIN")
done

SAN_LIST="$(printf '%s' "$SAN_RAW" | tr ',' '\n' \
  | sed -E 's/^[[:space:]]*DNS://; s/[[:space:]]*$//')"

missing=0
for d in "${WANT[@]}"; do
  if ! printf '%s\n' "$SAN_LIST" | grep -Fqx "$d"; then
    missing=1
    break
  fi
done
[ "$missing" = "0" ] && exit 0

# DNS 尚未解析时不去请求 CA，避免定时器反复触发 Let's Encrypt 失败验证导致限流。
if ! getent ahosts "$DOMAIN" >/dev/null 2>&1; then
  echo "[ddnsto-cert] $DOMAIN 尚未解析到 A/AAAA，跳过本轮签发；请先配置 DNS。" >&2
  exit 0
fi
FAIL_MARK="/run/ddnsto-cert-reconcile.failed"
if [ -f "$FAIL_MARK" ] && [ $(( $(date +%s) - $(stat -c %Y "$FAIL_MARK" 2>/dev/null || echo 0) )) -lt 1800 ]; then
  echo "[ddnsto-cert] 上次签发失败不足 30 分钟，跳过本轮以避开 CA 限流；可删除 $FAIL_MARK 后立即重试。" >&2
  exit 0
fi

echo "[ddnsto-cert] 证书缺失或前缀集合变化，签发 $DOMAIN 证书：${WANT[*]}"
mkdir -p "$CERT_DIR"
if [ -z "$ACME_EMAIL" ] && [ -r "$ACME_HOME_DIR/account.conf" ]; then
  ACME_EMAIL="$(sed -nE "s/^ACCOUNT_EMAIL=['\"]?([^'\"]+).*/\1/p" "$ACME_HOME_DIR/account.conf" 2>/dev/null | head -n1)"
fi
ACME_EMAIL="${ACME_EMAIL:-admin@$DOMAIN}"
"$ACME" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
"$ACME" --register-account -m "$ACME_EMAIL" >/dev/null 2>&1 || true

issue_cert() { # $1=是否包含 www
  local with_www="$1"
  local args=(--issue --server letsencrypt --ecc --webroot "$WEBROOT" -d "$DOMAIN")
  [ "$with_www" = "1" ] && args+=(-d "www.$DOMAIN")
  local p
  for p in ${SUBS[@]+"${SUBS[@]}"}; do
    args+=(-d "$p.$DOMAIN")
  done
  "$ACME" "${args[@]}"
}

# www 可能未单独解析/校验失败；去掉 www 重试，优先保证业务前缀与根域。
if ! issue_cert 1; then
  echo "[ddnsto-cert] 含 www 的签发未成功，去掉 www 重试..." >&2
  if ! issue_cert 0; then
    echo "[ddnsto-cert] 签发失败，30 分钟后或删除 $FAIL_MARK 后再重试。" >&2
    touch "$FAIL_MARK" 2>/dev/null || true
    exit 1
  fi
fi

"$ACME" --install-cert --ecc -d "$DOMAIN" \
  --key-file "$KEY" \
  --fullchain-file "$CERT" \
  --reloadcmd "nginx -t >/dev/null 2>&1 && systemctl reload nginx" || {
    touch "$FAIL_MARK" 2>/dev/null || true
    exit 1
  }
rm -f "$FAIL_MARK" 2>/dev/null || true
chmod 600 "$KEY" 2>/dev/null || true
echo "[ddnsto-cert] 证书已更新并 reload nginx：${WANT[*]}"
exit 0
DDNSTO_RECONCILE_EOF
  chmod 0755 "$CERT_RECONCILE_BIN"

  cat > /etc/systemd/system/ddnsto-cert-reconcile.service <<'DDNSTO_SVC_EOF'
[Unit]
Description=DDNSTO prefix certificate reconcile (HTTP-01)
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/ddnsto/bin/ddnsto-cert-reconcile.sh
DDNSTO_SVC_EOF

  cat > /etc/systemd/system/ddnsto-cert-reconcile.timer <<'DDNSTO_TIMER_EOF'
[Unit]
Description=Run DDNSTO prefix certificate reconcile periodically

[Timer]
OnBootSec=90s
OnUnitActiveSec=2min
Persistent=false

[Install]
WantedBy=timers.target
DDNSTO_TIMER_EOF

  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now ddnsto-cert-reconcile.timer >/dev/null 2>&1 || true
}

run_cert_reconcile_once() {
  [ "$INGRESS" = "nginx" ] || return 0
  [ -x "$CERT_RECONCILE_BIN" ] || return 0
  ensure_nginx_cert >/dev/null 2>&1 || return 0
  log "对齐控制台前缀子域证书（HTTP-01，已覆盖则跳过）..."
  if "$CERT_RECONCILE_BIN"; then
    ok "前缀子域证书对齐完成。"
  else
    warn "部分前缀证书暂未签发，定时器会继续重试；请确认该前缀已泛解析到本机且 80 可访问。"
  fi
}

# ---------------------------------------------------------------------------
# DNS 解析自检 / Cloudflare 与阿里云云解析 A·泛解析自动同步（ddnsto-dns）
# ---------------------------------------------------------------------------
dns_asset_url() {
  echo "${DOWNLOAD_BASE}/ddnsto-dns"
}

ensure_dns_tool() {
  [ -x "$DNS_BIN" ] && return 0
  command -v curl >/dev/null 2>&1 || return 1
  mkdir -p "$BIN_DIR" 2>/dev/null || return 1
  local url tmp
  url="$(dns_asset_url)"
  tmp="$(mktemp 2>/dev/null || echo /tmp/ddnsto-dns.$$)"
  if download "$url" "$tmp" >/dev/null 2>&1 && head -c 2 "$tmp" 2>/dev/null | grep -q '#!'; then
    # 转 LF，避免打包带入 CRLF 使 shebang 失效；调用时也显式走 python3 双保险。
    sed -i 's/\r$//' "$tmp" 2>/dev/null || true
    install -m 0755 "$tmp" "$DNS_BIN" 2>/dev/null || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

dns_python() { command -v python3 >/dev/null 2>&1 && echo python3 || echo ""; }

load_saved_dns_credentials() {
  local conf="${ACME_HOME}/account.conf" k="" s=""
  # Cloudflare
  if [ -z "$CF_Token" ] && [ -z "$CF_Key" ]; then
    if [ -r /root/.config/ddnsto/cf_token ]; then
      CF_Token="$(tr -d '[:space:]' < /root/.config/ddnsto/cf_token 2>/dev/null || true)"
    fi
    if [ -z "$CF_Token" ] && [ -r "$conf" ]; then
      CF_Token="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?SAVED_CF_Token=['\"]?([^'\"[:space:]]+).*/\2/p" "$conf" 2>/dev/null | head -n1)"
    fi
    if [ -z "$CF_Token" ] && [ -r "$conf" ]; then
      CF_Key="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?SAVED_CF_Key=['\"]?([^'\"[:space:]]+).*/\2/p" "$conf" 2>/dev/null | head -n1)"
      CF_Email="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?(SAVED_)?CF_Email=['\"]?([^'\"[:space:]]+).*/\3/p" "$conf" 2>/dev/null | head -n1)"
    fi
  fi
  # 阿里云云解析
  if [ -z "$Ali_Key" ] && [ -z "$Ali_Secret" ]; then
    if [ -r /root/.config/ddnsto/ali_key_id ] && [ -r /root/.config/ddnsto/ali_key_secret ]; then
      k="$(tr -d '[:space:]' < /root/.config/ddnsto/ali_key_id 2>/dev/null || true)"
      s="$(tr -d '[:space:]' < /root/.config/ddnsto/ali_key_secret 2>/dev/null || true)"
      if [ -n "$k" ] && [ -n "$s" ]; then
        Ali_Key="$k"
        Ali_Secret="$s"
      fi
    fi
    if [ -z "$Ali_Key" ] && [ -r "$conf" ]; then
      k="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?SAVED_Ali_Key=['\"]?([^'\"[:space:]]+).*/\2/p" "$conf" 2>/dev/null | head -n1)"
      s="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?SAVED_Ali_Secret=['\"]?([^'\"[:space:]]+).*/\2/p" "$conf" 2>/dev/null | head -n1)"
      if [ -n "$k" ] && [ -n "$s" ]; then
        Ali_Key="$k"
        Ali_Secret="$s"
      fi
    fi
  fi
  return 0
}

maybe_auto_dns() {
  [ "${DDNSTO_SKIP_DNS:-0}" = "1" ] && return 0
  is_fqdn_domain || return 0
  # LB/CDN 模式的解析目标是接入层而非本机公网 IP，不自动写源站 A 记录。
  [ "$INGRESS" = "lb" ] && return 0
  local py provider=""
  py="$(dns_python)"
  if [ -z "$py" ]; then
    warn "未找到 python3，跳过自动 DNS；可参考 install/README.md 手动配置解析。"
    return 0
  fi

  provider="$(dns_provider_effective)"
  if [ -z "$provider" ]; then
    return 0
  fi
  if [ "$provider" = "cloudflare" ]; then
    if [ -z "$CF_Token" ] && [ -z "$CF_Key" ]; then
      return 0
    fi
    if [ -n "$CF_Key" ] && [ -z "$CF_Email" ]; then
      warn "Cloudflare Global Key 缺少邮箱，跳过自动 DNS 同步。"
      return 0
    fi
  elif [ "$provider" = "aliyun" ]; then
    if [ -z "$Ali_Key" ] || [ -z "$Ali_Secret" ]; then
      return 0
    fi
  else
    return 0
  fi
  if ! ensure_dns_tool; then
    warn "DNS 工具下载失败，本次无法自动写入 DNS 解析（不影响安装）；请按结尾清单手动添加 A 记录，或网络恢复后重跑安装器。"
    return 0
  fi

  local iparg=() rc=0
  [ -n "$PUBLIC_IP" ] && iparg=(--ip "$PUBLIC_IP")
  if [ "$provider" = "cloudflare" ]; then
    log "自动配置 ${DOMAIN} 的 A/泛解析（Cloudflare DNS only）..."
    CF_Token="${CF_Token:-}" CF_Account_ID="${CF_Account_ID:-}" \
    CF_Key="${CF_Key:-}" CF_Email="${CF_Email:-}" \
      "$py" "$DNS_BIN" sync --provider cloudflare --domain "$DOMAIN" ${iparg[@]+"${iparg[@]}"} || rc=$?
    if [ "$rc" = "6" ]; then
      CF_CREDS_INVALID=1
      warn "Cloudflare Token 无效或已过期（Invalid API Token）。已清除本机保存的失效凭据；本次跳过泛域 DNS 与 DNS-01 证书自动配置。请重新创建 Token（Zone:Read + DNS:Edit；如开启 Client IP 过滤请放行本机）后重跑安装器。"
      return 0
    fi
  else
    log "自动配置 ${DOMAIN} 的 A/泛解析（阿里云云解析）..."
    Ali_Key="${Ali_Key:-}" Ali_Secret="${Ali_Secret:-}" \
      "$py" "$DNS_BIN" sync --provider aliyun --domain "$DOMAIN" ${iparg[@]+"${iparg[@]}"} || rc=$?
    if [ "$rc" = "6" ]; then
      ALI_CREDS_INVALID=1
      warn "阿里云 AccessKey 凭据无效或签名不匹配。已清除本机保存的失效凭据；本次跳过泛域 DNS 与 DNS-01 证书自动配置。请检查 AccessKey ID/Secret、RAM 云解析权限及系统时间后重跑安装器。"
      return 0
    fi
  fi
  if [ "$rc" = "0" ]; then
    return 0
  fi
  warn "${provider} DNS 自动同步未完成（退出码 ${rc}）；可按结尾清单手动添加，或稍后运行 $DNS_BIN sync。"
  return 0
}

print_dns_hint() {
  [ "${DDNSTO_SKIP_DNS:-0}" = "1" ] && return 0
  is_fqdn_domain || return 0
  [ "$INGRESS" = "lb" ] && return 0

  local iparg=()
  [ -n "$PUBLIC_IP" ] && iparg=(--ip "$PUBLIC_IP")
  local py="" tool_ok=0
  py="$(dns_python)"
  if [ -n "$py" ] && ensure_dns_tool; then
    tool_ok=1
  fi

  # 工具可用且公共 DNS 已正确解析时不打扰；否则（含工具缺失）都打印手动清单。
  if [ "$tool_ok" = "1" ] && \
     "$py" "$DNS_BIN" check --domain "$DOMAIN" ${iparg[@]+"${iparg[@]}"} >/dev/null 2>&1; then
    return 0
  fi

  echo "----------------------------------------------------------------"
  warn "域名 ${DOMAIN} 当前未解析到记录（或公共 DNS 尚未生效）。请添加以下两条 A 记录："
  if [ "$tool_ok" = "1" ]; then
    "$py" "$DNS_BIN" plan --domain "$DOMAIN" ${iparg[@]+"${iparg[@]}"} || true
  else
    local ip="${PUBLIC_IP:-}"
    if [ -z "$ip" ]; then
      ip="$(curl -fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)"
    fi
    ip="${ip:-<服务器公网IPv4>}"
    echo "  A    ${DOMAIN}        -> ${ip}"
    echo "  A    *.${DOMAIN}      -> ${ip}"
    echo "  （Cloudflare 请选择 DNS only 灰云；RDP/SSH 等 TCP 端口不支持橙云代理）"
  fi
  echo "  有 Cloudflare Token 时可一键自动配置（需 Zone 的 DNS Edit 权限）："
  if [ "$tool_ok" = "1" ]; then
    echo "    sudo $py $DNS_BIN sync --provider cloudflare -d ${DOMAIN} --token '<CF_API_Token>'"
  fi
  echo "  有阿里云 AccessKey 时可一键自动配置（RAM 用户需云解析 DNS 权限）："
  if [ "$tool_ok" = "1" ]; then
    echo "    sudo $py $DNS_BIN sync --provider aliyun -d ${DOMAIN} --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'"
  fi
  echo "  或重跑安装器并传入 --cf-token，或 --ali-key-id / --ali-key-secret，安装时自动写入解析与泛域证书。"
  echo "  换域名后：用 --domain <新域名> 重跑安装器，或执行 $DNS_BIN sync -d <新域名>。"
}

print_tcp_port_hint() {
  [ "${FIRST_INSTALL:-0}" = "1" ] || return 0
  [ "$INGRESS" = "lb" ] && return 0
  echo "----------------------------------------------------------------"
  echo "TCP/RDP/SSH 映射端口：请在云安全组与本机防火墙放行自动端口段"
  echo "  ${TCP_PORT_MIN:-20000}-${TCP_PORT_MAX:-20050}/tcp，以及创建映射时手动指定的端口（如 3389）。"
  echo "  自定义子域名不改变端口，连接形式为 子域:公网端口（例如 office.${DOMAIN}:3389）。"
}

# ---------------------------------------------------------------------------
# 账号运维命令：
#   ddnsto-account         查看控制台地址/用户，并离线核对 .env 引导密码是否仍可登录
#   ddnsto-reset-password  直接重写 auth.json 哈希并重启（binary/docker 通用）
# 网关仅在 auth.json 不存在时用 CONSOLE_PASSWORD 引导；用户改密后 .env 不会同步，
# 因此不能简单 cat .env 就声称那是当前密码。
# ---------------------------------------------------------------------------
install_account_tools() {
  mkdir -p "$BIN_DIR"

  cat > "$ACCOUNT_BIN" <<'DDNSTO_ACCOUNT_EOF'
#!/usr/bin/env bash
# 由 ddnsto server-install.sh 生成：查看控制台账号，并判断 .env 引导密码是否仍是当前密码。
# 只读校验 PBKDF2 哈希，不调用登录接口，因此不会触发登录失败计数/锁定。
set -uo pipefail

ENV_FILE="/opt/ddnsto/.env"
AUTH_JSON="/opt/ddnsto/data/auth.json"

if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
  echo "请使用 sudo 运行： sudo $0"
  exit 1
fi
[ -f "$ENV_FILE" ] || { echo "未找到 $ENV_FILE，似乎还没有安装服务端。"; exit 1; }

env_val() {
  awk -F= -v k="$1" '$1==k { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE" 2>/dev/null
}

USER_NAME="$(env_val CONSOLE_USER)"; USER_NAME="${USER_NAME:-admin}"
ENV_PASS="$(env_val CONSOLE_PASSWORD)"
DOMAIN="$(env_val MAIN_DOMAIN)"
EXT_URL="$(env_val EXTERNAL_URL)"
LISTEN_ADDR="$(env_val LISTEN_ADDR)"; LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0:8080}"
URL="${EXT_URL:-}"
if [ -z "$URL" ] && [ -n "$DOMAIN" ]; then URL="https://${DOMAIN}"; fi

echo "DDNSTO 控制台账号"
echo "  地址   : ${URL:-http://<服务器IP>:${LISTEN_ADDR##*:}}"
echo "  用户名 : ${USER_NAME}"

if [ ! -f "$AUTH_JSON" ]; then
  echo "  状态   : 认证数据尚未生成；网关首次启动后使用 .env 中的初始密码。"
  [ -n "$ENV_PASS" ] && echo "  初始密码: ${ENV_PASS}"
  echo "  重置   : sudo /opt/ddnsto/bin/ddnsto-reset-password [新密码]"
  exit 0
fi

MATCH="$(ENV_PASS="$ENV_PASS" AUTH_JSON="$AUTH_JSON" python3 - <<'PY'
import base64, hashlib, hmac, json, os
try:
    with open(os.environ["AUTH_JSON"], encoding="utf-8") as f:
        data = json.load(f)
    encoded = data.get("password_hash", "") or ""
    password = os.environ.get("ENV_PASS", "") or ""
    parts = encoded.split("$")
    if len(parts) != 4 or parts[0] != "pbkdf2_sha256" or not password:
        print("unknown")
    else:
        iters = int(parts[1])
        salt = base64.b64decode(parts[2])
        want = base64.b64decode(parts[3])
        got = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iters, len(want))
        print("match" if hmac.compare_digest(got, want) else "changed")
except Exception:
    print("error")
PY
)"

case "$MATCH" in
  match)
    echo "  密码   : ${ENV_PASS}"
    echo "  说明   : .env 中的初始密码当前仍可登录（尚未在控制台修改）。"
    ;;
  changed)
    echo "  密码   : 已在控制台修改；.env 里的初始密码不再用于登录，且无法从哈希反查。"
    echo "  忘记密码: sudo /opt/ddnsto/bin/ddnsto-reset-password"
    ;;
  *)
    echo "  密码   : 以实际设置的登录密码为准（无法离线核对）。"
    echo "  忘记密码: sudo /opt/ddnsto/bin/ddnsto-reset-password [新密码]"
    ;;
esac
DDNSTO_ACCOUNT_EOF
  chmod 0755 "$ACCOUNT_BIN"

  cat > "$RESET_PASSWORD_BIN" <<'DDNSTO_RESET_EOF'
#!/usr/bin/env bash
# 由 ddnsto server-install.sh 生成：重置控制台管理员密码。
# 按网关相同的 PBKDF2 格式原子重写 data/auth.json（备份原文件并清空旧会话），
# 再重启网关加载；二进制(systemd) 与 Docker(compose) 部署均适用。
set -euo pipefail

OPT_DIR="/opt/ddnsto"
ENV_FILE="${OPT_DIR}/.env"
DATA_DIR="${OPT_DIR}/data"
AUTH_JSON="${DATA_DIR}/auth.json"
COMPOSE_FILE="${OPT_DIR}/docker-compose.yaml"

if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
  echo "请使用 sudo 运行： sudo $0 [新密码]"
  exit 1
fi

env_val() {
  awk -F= -v k="$1" '$1==k { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE" 2>/dev/null
}

NEW_PASS="${1:-}"
GENERATED=0
if [ -z "$NEW_PASS" ] && [ -r /dev/tty ]; then
  read -r -s -p "请输入新密码（至少 8 位，直接回车随机生成）: " NEW_PASS || true
  echo
fi
if [ -z "$NEW_PASS" ]; then
  if command -v openssl >/dev/null 2>&1; then
    NEW_PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-22)"
  else
    NEW_PASS="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-22)"
  fi
  GENERATED=1
fi
[ "${#NEW_PASS}" -ge 8 ] || { echo "新密码至少 8 位。"; exit 1; }

mkdir -p "$DATA_DIR"

# 用户名优先沿用现有 auth.json，其次 .env，最后 admin。
USER_NAME="$(AUTH_JSON="$AUTH_JSON" ENV_FILE="$ENV_FILE" python3 - <<'PY'
import json, os
user = ""
try:
    with open(os.environ["AUTH_JSON"], encoding="utf-8") as f:
        user = (json.load(f) or {}).get("username", "") or ""
except Exception:
    user = ""
if not user and os.path.exists(os.environ["ENV_FILE"]):
    with open(os.environ["ENV_FILE"], encoding="utf-8") as f:
        for line in f:
            if line.startswith("CONSOLE_USER="):
                user = line.split("=", 1)[1].strip()
                break
print(user or "admin")
PY
)"

TS="$(date +%Y%m%d-%H%M%S)"
if [ -f "$AUTH_JSON" ]; then
  cp -a "$AUTH_JSON" "${AUTH_JSON}.bak-${TS}"
  echo "已备份旧认证数据: ${AUTH_JSON}.bak-${TS}"
fi

# 生成与 server/internal/auth 一致的 PBKDF2 哈希并原子写入；sessions 置空，旧登录全部失效。
NEW_PASS="$NEW_PASS" USER_NAME="$USER_NAME" AUTH_JSON="$AUTH_JSON" python3 - <<'PY'
import base64, hashlib, json, os, tempfile
password = os.environ["NEW_PASS"]
user = os.environ["USER_NAME"] or "admin"
path = os.environ["AUTH_JSON"]
salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, 200000, 32)
encoded = "pbkdf2_sha256$200000$%s$%s" % (
    base64.b64encode(salt).decode("ascii"),
    base64.b64encode(dk).decode("ascii"),
)
data = {"username": user, "password_hash": encoded, "sessions": {}}
directory = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(dir=directory, prefix=".auth.", suffix=".tmp")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
chmod 600 "$AUTH_JSON"

# 同步 .env 引导密码作为记录（真正生效的是 auth.json；二进制首装/容器重建时也保持一致）。
if [ -f "$ENV_FILE" ]; then
  NEW_PASS="$NEW_PASS" ENV_FILE="$ENV_FILE" python3 - <<'PY'
import os
path = os.environ["ENV_FILE"]
pw = os.environ["NEW_PASS"]
with open(path, encoding="utf-8") as f:
    lines = f.read().splitlines()
out, found = [], False
for line in lines:
    if line.startswith("CONSOLE_PASSWORD="):
        out.append("CONSOLE_PASSWORD=" + pw)
        found = True
    else:
        out.append(line)
if not found:
    out.append("CONSOLE_PASSWORD=" + pw)
with open(path, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
os.chmod(path, 0o600)
PY
fi

echo "重启网关以加载新密码..."
if systemctl list-unit-files ddnsto-gateway.service 2>/dev/null | grep -q '^ddnsto-gateway\.service'; then
  systemctl restart ddnsto-gateway
elif [ -f "$COMPOSE_FILE" ]; then
  ( cd "$OPT_DIR" && { docker compose restart ddnsto-gateway 2>/dev/null || docker-compose restart ddnsto-gateway; } )
else
  echo "未识别 systemd/compose 服务，请手动重启网关进程。"
fi

LISTEN_ADDR="$(env_val LISTEN_ADDR)"; LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0:8080}"
PORT="${LISTEN_ADDR##*:}"
for _ in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${PORT}/api/health" || true)"
  [ "$code" = "200" ] && break
  sleep 1
done

LOGIN="$(NEW_PASS="$NEW_PASS" USER_NAME="$USER_NAME" PORT="$PORT" python3 - <<'PY'
import json, os, urllib.request
body = json.dumps({"username": os.environ["USER_NAME"], "password": os.environ["NEW_PASS"]}).encode("utf-8")
req = urllib.request.Request(
    "http://127.0.0.1:%s/api/auth/login" % os.environ["PORT"],
    data=body, headers={"Content-Type": "application/json"}, method="POST")
try:
    with urllib.request.urlopen(req, timeout=8) as resp:
        payload = resp.read()
        print("OK" if resp.status == 200 and b"token" in payload else "BAD")
except Exception:
    print("BAD")
PY
)"

if [ "$LOGIN" = "OK" ]; then
  echo "重置成功：用户名 ${USER_NAME}"
  if [ "$GENERATED" = "1" ]; then
    echo "新密码: ${NEW_PASS}"
  else
    echo "新密码为你传入的值，可直接登录。"
  fi
  echo "所有旧登录会话已失效，请使用新密码重新登录。"
else
  echo "密码已写入，但本机登录校验未通过；请查看日志： journalctl -u ddnsto-gateway -n 50"
  exit 1
fi
DDNSTO_RESET_EOF
  chmod 0755 "$RESET_PASSWORD_BIN"
}

print_lb_guide() {
  local port
  port="$(port_of_listen)"
  cat <<EOF

----------------------------------------------------------------
前置负载均衡 / CDN（ALB/SLB/Cloudflare/宝塔等）回源清单：
  - 源站地址：本机内网/公网 IP，回源协议 HTTP，回源端口 ${port}
    （若本机已用 --ingress nginx 起了 80，也可回源 80）
  - 健康检查：GET /api/health，期望 200
  - 回源 Host：${DOMAIN}（或与控制台「系统设置」主域名一致）
  - 透传头：X-Forwarded-Proto=https、X-Forwarded-For；开启 WebSocket 支持，
    读超时建议 >=3600s（Agent 长连接/隧道）
  - 边缘证书在 LB/CDN 配置；控制台对外地址保持 ${EXTERNAL_URL}
  - 云安全组仅对 LB 回源网段放行 ${port}（或 80），无需对全网开放 ${port}
  - 若 LB 回源 80 而本机未装 nginx，可重跑：--ingress nginx
----------------------------------------------------------------
EOF
}

print_acme_guide() {
  cat <<EOF

----------------------------------------------------------------
内置自动 HTTPS（Let's Encrypt）：
  - 网关将监听 80/443（与 nginx 互斥，请勿同时启用）；需确保域名 A 记录直连本机、
    云安全组放行 80/443，且 443 未被其他进程占用。
  - 通配符 *.${DOMAIN} 无法用 HTTP-01 签发；泛域证书请改用 nginx + DNS-01。
  - 证书状态可在控制台「系统设置」查看；若启动失败会显示具体端口/签发错误。
----------------------------------------------------------------
EOF
}

print_manual_guide() {
  local port
  port="$(port_of_listen)"
  cat <<EOF

----------------------------------------------------------------
后续公网入口（当前 --ingress none，未改动系统反代/防火墙）：
  1) DNS：${DOMAIN} 与 *.${DOMAIN} 解析到本机，或在前置 LB/CDN 配置回源；
  2) 云安全组/防火墙放行 80/443，以及 TCP 映射端口段 ${TCP_PORT_MIN:-20000}-${TCP_PORT_MAX:-20050} 和自定义端口；
  3) 本机 nginx 反代可重跑：
       curl -fsSL ${DOWNLOAD_BASE}/server-install.sh | sudo bash -s -- \\
         --domain ${DOMAIN} --external-url ${EXTERNAL_URL} --ingress nginx --tls on
     参考模板：${OPT_DIR}/nginx-ddnsto.conf.example
  4) 泛域名证书需 DNS-01（HTTP-01 不能签发通配符），或使用前置 LB 证书。
----------------------------------------------------------------
EOF
}

FIRST_INSTALL=0
case "$METHOD" in
  binary) install_binary ;;
  docker) install_docker ;;
  *) die "未知 --method: $METHOD" ;;
esac

# 持久化本次接入模式，供后续升级/覆盖安装沿用（首装 heredoc 未含此键时在此补写）。
if [ -f "$ENV_FILE" ]; then
  grep -q '^DDNSTO_INGRESS=' "$ENV_FILE" 2>/dev/null \
    || echo "DDNSTO_INGRESS=${INGRESS}" >> "$ENV_FILE"
fi

# 提供 Cloudflare / 阿里云DNS API 凭据（或本机已保存凭据）时，先创建/对齐 A 与泛解析，
# 让后续 nginx HTTP-01 签发与外网访问更容易成功；失败不阻断安装。
load_saved_dns_credentials || true
_dns_provider="$(dns_provider_effective)"
if [ "$_dns_provider" = "cloudflare" ] && [ -z "$CF_Token" ] && [ -z "$CF_Key" ]; then
  warn "已选择 Cloudflare DNS API，但未找到可用 Token；跳过自动 DNS 与 DNS-01 泛域证书。"
  DNS_PROVIDER="auto"
elif [ "$_dns_provider" = "aliyun" ] && { [ -z "$Ali_Key" ] || [ -z "$Ali_Secret" ]; }; then
  warn "已选择阿里云云解析 DNS API，但未找到可用 AccessKey ID/Secret；跳过自动 DNS 与 DNS-01 泛域证书。"
  DNS_PROVIDER="auto"
fi
maybe_auto_dns || true
if [ "${CF_CREDS_INVALID:-0}" = "1" ]; then
  CF_Token=""
  CF_Key=""
  CF_Email=""
  CF_Account_ID=""
fi
if [ "${ALI_CREDS_INVALID:-0}" = "1" ]; then
  Ali_Key=""
  Ali_Secret=""
fi

# 接入层收敛（nginx 为本机幂等配置；lb/acme/none 输出对应指引）。
INGRESS_RC=0
case "$INGRESS" in
  nginx) configure_nginx || INGRESS_RC=$? ;;
  lb)    print_lb_guide ;;
  acme)  print_acme_guide ;;
  none)  print_manual_guide ;;
esac

# nginx 模式安装“按映射前缀自动补 HTTP-01 证书”的定时器，并立即对齐一次。
if [ "$INGRESS" = "nginx" ]; then
  install_cert_reconciler || true
  run_cert_reconcile_once || true
fi

# 账号查询/重置运维命令（binary 与 docker 均安装）。
install_account_tools || true

# 证书结果确定后，再收敛“自动推导”的对外地址并回写 .env，避免把 https/wss
# 写到一个 443 尚未就绪的实例。
if [ "$INGRESS" = "nginx" ] && [ "$URL_AUTO" = "1" ]; then
  if ensure_nginx_cert; then
    EXTERNAL_URL="https://${DOMAIN}"
  else
    EXTERNAL_URL="http://${DOMAIN}"
  fi
  persist_external_url
fi

# 命令行显式 --external-url 重跑（URL_AUTO 已在参数解析时置 0）：持久化该手动地址。
if [ -n "${CLI_EXTERNAL_URL:-}" ] && [ "${UPGRADE:-0}" = "1" ]; then
  persist_external_url
fi

# 首装通过登录 API 把主域/对外地址写入系统设置；升级因不重放初始化且密码可能已改而跳过。
provision_settings

# 升级或证书后补签时，把最终地址对齐到网关权威存储 app.json（仅自动模式/本次显式参数），
# 必要时短暂停启网关；手动在控制台维护的地址不覆盖，仅在不一致时提示。
reconcile_app_external_url
warn_manual_url_mismatch

echo
echo "================================================================"
INSTALL_FAILED=0
[ "$GATEWAY_RC" = "0" ] || INSTALL_FAILED=1
if [ "$INGRESS" = "nginx" ] && [ "$INGRESS_RC" != "0" ]; then INSTALL_FAILED=1; fi

if [ "$INSTALL_FAILED" = "0" ]; then
  ok "DDNSTO 网关安装完成，主域名: ${DOMAIN}，监听: ${LISTEN}，接入模式: ${INGRESS}"
else
  warn "网关主体已安装，但存在未通过的检查（见下方说明与幂等重跑命令）。主域名: ${DOMAIN}"
fi

# 首装结束按 auth.json 实际状态打印账号；统一走 ddnsto-account，避免 .env 旧引导密码误导。
if [ "$FIRST_INSTALL" = "1" ] && [ -x "$ACCOUNT_BIN" ]; then
  echo "----------------------------------------------------------------"
  "$ACCOUNT_BIN" || true
  echo "  忘记密码: sudo $RESET_PASSWORD_BIN [新密码]"
fi

AGENT_WS="$(external_to_ws "${EXTERNAL_URL:-https://${DOMAIN}}")"
echo "----------------------------------------------------------------"
echo "Agent 一键接入（以控制台「设备卡片」生成的命令为准，地址跟随系统设置）："
echo "  curl -fsSL ${DOWNLOAD_BASE}/agent-install.sh | sudo bash -s -- --server ${AGENT_WS} --token <设备令牌>"

RERUN_NGINX="curl -fsSL ${DOWNLOAD_BASE}/server-install.sh | sudo bash -s -- --domain ${DOMAIN} --ingress nginx --tls on"

if [ "$INGRESS" = "nginx" ]; then
  if [ "$INGRESS_RC" = "0" ] && ensure_nginx_cert; then
    echo "控制台地址: ${EXTERNAL_URL} （nginx 已监听 80/443 并反代到 ${LISTEN}，证书由 acme.sh 自动续期）"
    if cert_covers_wildcard "$TLS_CERT"; then
      echo "泛域证书已覆盖 *.${DOMAIN}，设备子域可直接使用 https/wss。"
    else
      echo "当前证书覆盖 ${DOMAIN} 与 www.${DOMAIN}；设备泛域 *.${DOMAIN} 需 DNS-01 泛域证书："
      echo "  重跑时通过 --cf-token（Cloudflare）或 --ali-key-id/--ali-key-secret（阿里云）提供凭据即可签发泛域证书（见 install/README.md）。"
    fi
  elif [ "$INGRESS_RC" = "0" ]; then
    echo "控制台地址: ${EXTERNAL_URL} （nginx 监听 80 反代到 ${LISTEN}；当前未启用 HTTPS）"
    echo "  云安全组放行入方向 TCP 80；网关端口 ${LISTEN##*:} 仅需本机 nginx 回源，无需对公网开放。"
  elif [ "$INGRESS_RC" = "2" ]; then
    warn "nginx/HTTP 已可用，但 HTTPS 证书自动签发失败，对外地址已收敛为 ${EXTERNAL_URL}（HTTP），避免生成不可用的 wss。"
    echo "  常见原因：主域/www 未解析到本机、云安全组未放行 80、80 被占用，或触发 ACME 频率限制。"
    echo "  修复 DNS/安全组后幂等重跑（程序与数据保留）："
    echo "    ${RERUN_NGINX}"
    echo "  泛域 *.${DOMAIN} 需 DNS-01：重跑时提供 Cloudflare --cf-token 或阿里云 --ali-key-id/--ali-key-secret；或用 --tls-cert/--tls-key 指定已有证书。"
  else
    warn "nginx 接入层未成功（退出码 ${INGRESS_RC}），网关仍在 ${LISTEN} 运行；按上方报错修复后幂等重跑："
    echo "    ${RERUN_NGINX}"
  fi

  if [ "$URL_AUTO" != "1" ] && ! ensure_nginx_cert && [[ "$EXTERNAL_URL" == https://* ]]; then
    warn "当前对外地址为手动指定的 ${EXTERNAL_URL}，但本机 443 证书尚未就绪，Agent/wss 可能无法连接。"
  fi
elif [ "$INGRESS" = "lb" ]; then
  echo "请按上方 LB/CDN 回源清单配置后，通过 ${EXTERNAL_URL} 访问。"
elif [ "$INGRESS" = "acme" ]; then
  echo "控制台地址: ${EXTERNAL_URL} （网关内置 ACME；若证书未就绪，见上方日志与内置 HTTPS 说明）"
elif [ "$INGRESS" = "none" ]; then
  echo "当前未配置接入层；参考上方手动清单，对外地址 ${EXTERNAL_URL}。"
fi

# 域名仍未解析时，在结尾给出精确的手动 A/泛解析清单与一键补救命令。
print_dns_hint || true
# 首装补充 TCP/RDP 端口段与云安全组放行提醒。
print_tcp_port_hint || true
echo "================================================================"

if [ "$INSTALL_FAILED" != "0" ]; then
  exit 1
fi
exit 0
