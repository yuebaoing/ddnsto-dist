#!/usr/bin/env bash
# =============================================================================
# DDNSTO 网关服务端一键安装（Linux x86_64，二进制 + systemd；可选 Docker）
#
# 全新 VPS 最简用法（域名泛解析 *.example.com 已指向本机，或域名接入前置 LB/CDN）：
#   curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/server-install.sh | sudo bash -s -- \
#       --domain example.com
#
# 脚本会：
#   - 安装网关到 /opt/ddnsto，控制台到 /opt/ddnsto/console
#   - 首次安装随机生成管理员密码并在结尾只显示一次（bcrypt 落库，非明文存储）
#   - 写入 600 权限的 /opt/ddnsto/.env，注册 systemd 开机自启并做健康检查
#   - 按 --ingress 配置外网入口：
#       nginx（默认首装）: 自动安装 nginx 并反代到网关，监听 80；提供证书则同时监听 443
#       lb              : 前置负载均衡/CDN（火山 ALB、Cloudflare、宝塔等），只输出回源清单
#       acme            : 网关内置 Let's Encrypt 自动 HTTPS（域名直连、无前置代理）
#       none            : 不改动接入层，仅运行网关端口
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
VERSION="${DDNSTO_VERSION:-latest}"
DOWNLOAD_BASE="${DDNSTO_DOWNLOAD_BASE:-https://github.com/yuebaoing/ddnsto-dist/releases/latest/download}"
GATEWAY_IMAGE="${GATEWAY_IMAGE:-192.168.10.17:15000/ddnsto-gateway:latest}"
ACME_EMAIL="${ACME_EMAIL:-}"
GITHUB_REPO="${DDNSTO_GITHUB_REPO:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

# 外网接入模式：auto | nginx | lb | acme | none
INGRESS="${DDNSTO_INGRESS:-auto}"
TLS_CERT="${TLS_CERT:-}"           # nginx 已有证书 fullchain 路径（可选）
TLS_KEY="${TLS_KEY:-}"             # nginx 已有证书私钥路径（可选）

OPT_DIR="/opt/ddnsto"
DATA_DIR="${OPT_DIR}/data"
CONSOLE_DIR="${OPT_DIR}/console"
ENV_FILE="${OPT_DIR}/.env"
UNIT_FILE="/etc/systemd/system/ddnsto-gateway.service"
DOCKER_COMPOSE="${OPT_DIR}/docker-compose.yaml"
NGINX_CONF="/etc/nginx/conf.d/ddnsto.conf"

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
      --version <ver>       版本，默认 latest
      --ingress <mode>      外网接入：nginx(默认首装) | lb(前置负载均衡/CDN) | acme(内置HTTPS) | none
                            选择会记录到 .env(DDNSTO_INGRESS)，后续升级/覆盖安装默认沿用
      --acme                等价 --ingress acme
      --acme-email <mail>   内置 ACME 邮箱（--ingress acme 时建议提供）
      --tls-cert <path>     nginx HTTPS 证书 fullchain.pem（可选，需与 --tls-key 同时提供）
      --tls-key <path>      nginx HTTPS 证书私钥 key.pem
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
    --base) DOWNLOAD_BASE="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --ingress) INGRESS="$2"; shift 2 ;;
    --acme) INGRESS="acme"; shift ;;
    --acme-email) ACME_EMAIL="$2"; shift 2 ;;
    --tls-cert) TLS_CERT="$2"; shift 2 ;;
    --tls-key) TLS_KEY="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --domain=*) DOMAIN="${1#*=}"; shift ;;
    --external-url=*|--api=*) EXTERNAL_URL="${1#*=}"; shift ;;
    --password=*) PASSWORD="${1#*=}"; shift ;;
    --listen=*) LISTEN="${1#*=}"; shift ;;
    --method=*) METHOD="${1#*=}"; shift ;;
    --image=*) GATEWAY_IMAGE="${1#*=}"; shift ;;
    --base=*) DOWNLOAD_BASE="${1#*=}"; shift ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --ingress=*) INGRESS="${1#*=}"; shift ;;
    --acme-email=*) ACME_EMAIL="${1#*=}"; shift ;;
    --tls-cert=*) TLS_CERT="${1#*=}"; shift ;;
    --tls-key=*) TLS_KEY="${1#*=}"; shift ;;
    *) die "未知参数: $1（用 -h 查看帮助）" ;;
  esac
done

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

# 按“接入模式 + 证书是否就绪”推导默认对外基址，避免在只有 80 时打印 https 地址。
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
      if tls_material_ready; then printf 'https://%s' "$DOMAIN"; else printf 'http://%s' "$DOMAIN"; fi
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

# 首次安装询问对外 API/Agent 地址；默认值在接入模式确定后按实际协议推导。
prompt_external_url() {
  [ "$UPGRADE" = "1" ] && return 0

  local def input candidate
  def="$(default_external_url)"

  if [ -n "$EXTERNAL_URL" ]; then
    EXTERNAL_URL="$(normalize_http_base "$EXTERNAL_URL")"
    if external_url_acceptable "$EXTERNAL_URL"; then
      return 0
    fi
    warn "对外地址格式无效，或与公网主域不匹配（疑似误粘贴的令牌/短主机名）：${EXTERNAL_URL}"
    if ! tty_available; then
      warn "非交互安装回退为自动地址：${def}"
      EXTERNAL_URL="$def"
      return 0
    fi
    EXTERNAL_URL=""
  fi

  if tty_available; then
    while [ -z "$EXTERNAL_URL" ]; do
      printf "对外 API / Agent 接入地址（回车用 %s；前置 CDN/LB 或内网直连可改成对应地址）: " "$def" > /dev/tty
      read -r input < /dev/tty || true
      candidate="$(normalize_http_base "${input:-$def}")"
      if external_url_acceptable "$candidate"; then
        EXTERNAL_URL="$candidate"
      else
        warn "该地址不能作为公网入口（需 http(s)://完整域名或 IP[:端口]）：${candidate}"
      fi
    done
  else
    EXTERNAL_URL="$def"
  fi
}

# 顺序：先确定主域，再选接入层（决定默认协议/端口），最后确认对外地址。
prompt_domain
choose_ingress
prompt_external_url

case "$INGRESS" in
  nginx|lb|acme|none) ;;
  *) die "无效 --ingress: $INGRESS（可选 nginx|lb|acme|none）" ;;
esac

# 内置 ACME 仅在 acme 模式开启；nginx 终止 TLS 或前置 LB 终止时网关自身保持 HTTP。
WANT_ACME_TLS=false
[ "$INGRESS" = "acme" ] && WANT_ACME_TLS=true

[ -n "$DOMAIN" ] || die "首次安装必须提供 --domain <主域名>（或服务器 IP）。"
valid_host_label "$DOMAIN" || die "域名/IP 含非法字符: $DOMAIN"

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
    local auth=()
    if [ -n "$GITHUB_TOKEN" ] && [[ "$url" == *github.com* || "$url" == *githubusercontent.com* ]]; then
      auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl -fL --retry 3 --connect-timeout 15 "${auth[@]}" -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=3 -O "$dest" "$url"
  else
    die "未找到 curl/wget。"
  fi
}

verify() {
  local file="$1" url="$2" sum tmp
  tmp="$(mktemp)"
  if download "${url}.sha256" "$tmp" 2>/dev/null; then
    sum="$(awk '{print $1}' "$tmp" | tr -dc 'a-fA-F0-9')"
    rm -f "$tmp"
    if [ -n "$sum" ] && [ "$sum" != "$(sha256sum "$file" | awk '{print $1}')" ]; then
      die "SHA256 校验失败: $file"
    fi
    ok "校验通过: $(basename "$file")"
  else
    rm -f "$tmp"
    warn "缺少 ${url}.sha256，跳过校验。"
  fi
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
  if [ -n "$GITHUB_REPO" ]; then
    if [ "$VERSION" = "latest" ]; then
      gw_url="https://github.com/${GITHUB_REPO}/releases/latest/download/ddnsto-gateway-linux-amd64"
      ui_url="https://github.com/${GITHUB_REPO}/releases/latest/download/console-index.html"
    else
      gw_url="https://github.com/${GITHUB_REPO}/releases/download/${VERSION}/ddnsto-gateway-linux-amd64"
      ui_url="https://github.com/${GITHUB_REPO}/releases/download/${VERSION}/console-index.html"
    fi
  else
    if [ "$VERSION" = "latest" ]; then
      gw_url="${DOWNLOAD_BASE}/ddnsto-gateway-linux-amd64"
      ui_url="${DOWNLOAD_BASE}/console-index.html"
    else
      gw_url="${DOWNLOAD_BASE}/binaries/${VERSION}/ddnsto-gateway-linux-amd64"
      ui_url="${DOWNLOAD_BASE}/binaries/${VERSION}/console-index.html"
    fi
  fi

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

ensure_nginx_cert() {
  # 命令行显式证书优先；否则使用约定目录 /etc/nginx/certs/<domain>/。
  if [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] && [ -f "$TLS_CERT" ] && [ -f "$TLS_KEY" ]; then
    return 0
  fi
  local d dir
  d="$DOMAIN"
  dir="/etc/nginx/certs/${d}"
  if [ -f "${dir}/fullchain.pem" ] && [ -f "${dir}/key.pem" ]; then
    TLS_CERT="${dir}/fullchain.pem"
    TLS_KEY="${dir}/key.pem"
    return 0
  fi
  TLS_CERT=""; TLS_KEY=""
  return 1
}

render_nginx_conf() {
  local port names
  port="$(port_of_listen)"
  names="$(nginx_server_names)"
  ensure_nginx_cert || true

  # 所有 nginx 变量（$host 等）都放在引号 heredoc 中避免被 shell 展开；
  # 仅替换 __PORT__/__NAMES__/__CERT__/__KEY__ 占位符。
  {
    cat <<'NGINX_HEADER'
# 由 ddnsto server-install.sh 自动生成，可按需修改后 nginx -t && systemctl reload nginx。
# 链路: 客户端/前置LB -> 本机 nginx(:80/:443) -> 网关 127.0.0.1:__PORT__
# 网关已统一托管控制台静态页、/api、/ws 与泛域隧道，这里全量透传，不单独 root 静态目录。

map $http_upgrade $ddnsto_upgrade_conn {
    default upgrade;
    ''      close;
}

# 前置 LB/CDN 可能已写入 X-Forwarded-Proto；存在则保留（边缘 HTTPS、回源 HTTP 时尤其重要），
# 否则回退为本层协议，避免回源 80 时网关误判为 http。
map $http_x_forwarded_proto $ddnsto_xfp {
    default $http_x_forwarded_proto;
    ''      $scheme;
}

upstream ddnsto_gateway {
    server 127.0.0.1:__PORT__;
    keepalive 32;
}
NGINX_HEADER

    cat <<'NGINX_HTTP'

server {
    listen 80;
    server_name __NAMES__;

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
}
NGINX_HTTP

    if [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ]; then
      cat <<'NGINX_HTTPS'

server {
    listen 443 ssl http2;
    server_name __NAMES__;

    ssl_certificate     __CERT__;
    ssl_certificate_key __KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:DDNSTOSSL:10m;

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
}
NGINX_HTTPS
    fi
  } | sed \
      -e "s@__PORT__@${port}@g" \
      -e "s@__NAMES__@${names}@g" \
      -e "s@__CERT__@${TLS_CERT}@g" \
      -e "s@__KEY__@${TLS_KEY}@g" \
    > "$NGINX_CONF"
}

configure_nginx() {
  local port
  port="$(port_of_listen)"

  if ! command -v nginx >/dev/null 2>&1; then
    log "未检测到 nginx，尝试通过系统包管理器安装..."
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y nginx || { warn "nginx 安装失败（dnf）。可手动安装后重跑：--ingress nginx"; return 1; }
    elif command -v yum >/dev/null 2>&1; then
      yum install -y nginx || { warn "nginx 安装失败（yum）。可手动安装后重跑：--ingress nginx"; return 1; }
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y nginx || { warn "nginx 安装失败（apt）。可手动安装后重跑：--ingress nginx"; return 1; }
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

  mkdir -p /etc/nginx/conf.d
  if [ -f "$NGINX_CONF" ]; then
    cp -a "$NGINX_CONF" "${NGINX_CONF}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
  fi
  render_nginx_conf

  # RHEL 系 SELinux 默认禁止 nginx 回源本机端口，需打开开关，否则会 502。
  if command -v getenforce >/dev/null 2>&1 && command -v setsebool >/dev/null 2>&1; then
    if getenforce 2>/dev/null | grep -qi enforcing; then
      setsebool -P httpd_can_network_connect 1 2>/dev/null || warn "setsebool httpd_can_network_connect 未成功，若 nginx 502 请手动执行：setsebool -P httpd_can_network_connect 1"
    fi
  fi

  if ! nginx -t 2>&1; then
    warn "nginx -t 校验失败，未重载。请检查 ${NGINX_CONF} 与证书路径后手动 nginx -t && systemctl restart nginx。"
    return 1
  fi

  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx || systemctl reload nginx || true
  sleep 1

  if curl -fsS --max-time 8 -H "Host: ${DOMAIN}" "http://127.0.0.1/api/health" >/dev/null 2>&1; then
    ok "本机 nginx 已反代 80 -> 127.0.0.1:${port}，并通过 Host=${DOMAIN} 健康检查。"
  else
    warn "nginx 已配置，但本机经 80 的健康检查未通过；排查：nginx -t、systemctl status nginx、tail -n 50 /var/log/nginx/error.log"
    return 1
  fi

  if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-service=http >/dev/null 2>&1 || true
    if ensure_nginx_cert; then firewall-cmd --permanent --add-service=https >/dev/null 2>&1 || true; fi
    firewall-cmd --reload >/dev/null 2>&1 || true
    ok "firewalld 已放行 http(s)。云安全组仍需在云控制台放行 80/443。"
  fi

  if ! ensure_nginx_cert; then
    warn "当前仅配置 HTTP(80)。需要 HTTPS 时：把证书放到 /etc/nginx/certs/${DOMAIN}/fullchain.pem 与 key.pem 后重跑 --ingress nginx，或用 --tls-cert/--tls-key 指定。"
  fi
  return 0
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
         --domain ${DOMAIN} --external-url ${EXTERNAL_URL} --ingress nginx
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

provision_settings

# 接入层收敛（nginx 为本机幂等配置；lb/acme/none 输出对应指引）。
INGRESS_RC=0
case "$INGRESS" in
  nginx) configure_nginx || INGRESS_RC=$? ;;
  lb)    print_lb_guide ;;
  acme)  print_acme_guide ;;
  none)  print_manual_guide ;;
esac

echo
echo "================================================================"
ok "DDNSTO 网关安装完成，主域名: ${DOMAIN}，监听: ${LISTEN}，接入模式: ${INGRESS}"
if [ "$FIRST_INSTALL" = "1" ] && [ -f "${DATA_DIR}/auth.json" ]; then
  warn "检测到 auth.json 已生成，初始密码以 auth.json 为准；.env 中的密码仅首次引导使用。"
fi
if [ "$FIRST_INSTALL" = "1" ] && [ ! -f "${DATA_DIR}/auth.json" ]; then
  echo "  首次登录管理员: ${CONSOLE_USER}"
  if grep -q '^CONSOLE_PASSWORD=' "$ENV_FILE" 2>/dev/null; then
    echo "  初始密码: ${PASSWORD}   （仅显示这一次，也记录在 ${ENV_FILE}，登录后请立即修改）"
  fi
fi

AGENT_WS="$(external_to_ws "${EXTERNAL_URL:-https://${DOMAIN}}")"
echo "----------------------------------------------------------------"
echo "Agent 一键接入（以控制台「设备卡片」生成的命令为准，地址跟随系统设置）："
echo "  curl -fsSL ${DOWNLOAD_BASE}/agent-install.sh | sudo bash -s -- --server ${AGENT_WS} --token <设备令牌>"
if [ "$INGRESS" = "nginx" ] && [ "$INGRESS_RC" = "0" ]; then
  if tls_material_ready; then
    echo "控制台地址: ${EXTERNAL_URL} （本机 nginx 已监听 80/443 并反代到 ${LISTEN}）"
  else
    echo "控制台地址: ${EXTERNAL_URL} （本机 nginx 已监听 80 并反代到 ${LISTEN}；当前为 HTTP）"
    echo "  云防火墙/安全组：请在云控制台放行入方向 TCP 80（配置证书后再放行 443）。"
    echo "  网关端口 ${LISTEN##*:} 仅需本机 nginx 回源，无需对公网开放。"
    echo "  启用 HTTPS：将证书放到 /etc/nginx/certs/${DOMAIN}/fullchain.pem 与 key.pem 后重跑 --ingress nginx。"
    echo "  泛域名 *.${DOMAIN} 需 DNS-01 签发（HTTP-01 不支持通配符），或使用前置 LB/CDN 证书。"
  fi
elif [ "$INGRESS" = "nginx" ]; then
  warn "nginx 接入层未成功，网关本身仍在 ${LISTEN} 运行；按上方报错修复后可幂等重跑："
  echo "  curl -fsSL ${DOWNLOAD_BASE}/server-install.sh | sudo bash -s -- --domain ${DOMAIN} --ingress nginx"
elif [ "$INGRESS" = "lb" ]; then
  echo "请按上方 LB/CDN 回源清单配置后，通过 ${EXTERNAL_URL} 访问。"
fi
echo "================================================================"
exit 0
