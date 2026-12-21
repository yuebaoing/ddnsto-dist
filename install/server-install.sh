#!/usr/bin/env bash
# =============================================================================
# DDNSTO 网关服务端一键安装（Linux x86_64，二进制 + systemd；可选 Docker）
#
# 全新 VPS 最简用法（域名泛解析 *.example.com 已指向本机）：
#   curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/server-install.sh | sudo bash -s -- \
#       --domain example.com
#
# 脚本会：
#   - 安装网关到 /opt/ddnsto，控制台到 /opt/ddnsto/console
#   - 首次安装随机生成管理员密码并在结尾只显示一次（bcrypt 落库，非明文存储）
#   - 写入 600 权限的 /opt/ddnsto/.env，注册 systemd 开机自启并做健康检查
#   - 不自动改 nginx/防火墙；结尾给出反代、端口、证书操作要点
#
# Docker 模式（镜像需可从目标机拉取；默认内网仓库，公网请用 --image 覆盖）：
#   curl ... | sudo bash -s -- --method docker --domain example.com \
#       --image 192.168.10.17:15000/ddnsto-gateway:latest
#
# 升级：重复执行即可，自动备份旧二进制/控制台，data 与 .env 保留。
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

OPT_DIR="/opt/ddnsto"
DATA_DIR="${OPT_DIR}/data"
CONSOLE_DIR="${OPT_DIR}/console"
ENV_FILE="${OPT_DIR}/.env"
UNIT_FILE="/etc/systemd/system/ddnsto-gateway.service"
DOCKER_COMPOSE="${OPT_DIR}/docker-compose.yaml"

c_blue='\033[1;34m'; c_green='\033[1;32m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_off='\033[0m'
log()  { printf "${c_blue}[gateway]${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}[成功]${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}[提示]${c_off} %s\n" "$*"; }
die()  { printf "${c_red}[错误]${c_off} %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: server-install.sh [选项]

  -d, --domain <域名>       主域名，如 example.com（首次必填，或用 MAIN_DOMAIN；未传且可交互时询问）
      --external-url <url>  对外 API / Agent 接入地址，如 https://example.com 或 http://IP:8080
      --api <url>           同 --external-url
  -u, --user <管理员>       控制台初始管理员，默认 admin
  -p, --password <密码>     初始管理员密码；不传则随机生成（仅首次生效）
  -l, --listen <地址>       监听地址，默认 0.0.0.0:8080；本机 nginx 反代可用 127.0.0.1:8080
  -m, --method <mode>       binary(默认) | docker
      --image <ref>         Docker 模式镜像
      --base <url>          二进制/控制台下载根地址
      --version <ver>       版本，默认 latest
      --acme-email <mail>   内置 ACME 邮箱（一般保持空，用 nginx 终止 TLS）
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
    --acme-email) ACME_EMAIL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --domain=*) DOMAIN="${1#*=}"; shift ;;
    --external-url=*|--api=*) EXTERNAL_URL="${1#*=}"; shift ;;
    --password=*) PASSWORD="${1#*=}"; shift ;;
    --listen=*) LISTEN="${1#*=}"; shift ;;
    --method=*) METHOD="${1#*=}"; shift ;;
    --image=*) GATEWAY_IMAGE="${1#*=}"; shift ;;
    --base=*) DOWNLOAD_BASE="${1#*=}"; shift ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    *) die "未知参数: $1（用 -h 查看帮助）" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "需要 root 权限：请用 sudo bash -s -- ... 运行。"

# 保存命令行显式传入的对外地址，避免 source 同名变量时被旧配置覆盖
CLI_EXTERNAL_URL="$EXTERNAL_URL"

# 已存在配置时沿用域名/监听/管理员，避免升级时被默认值覆盖
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  DOMAIN="${DOMAIN:-${MAIN_DOMAIN:-}}"
  LISTEN="${LISTEN:-${LISTEN_ADDR:-0.0.0.0:8080}}"
  CONSOLE_USER="${CONSOLE_USER:-admin}"
  EXTERNAL_URL="${CLI_EXTERNAL_URL:-${EXTERNAL_URL:-}}"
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

# 仅首次安装（尚无 .env）时交互询问域名与对外 API；升级/重跑不阻塞。
prompt_first_install() {
  [ -f "$ENV_FILE" ] && return 0

  if [ -z "$DOMAIN" ]; then
    if [ ! -r /dev/tty ]; then
      die "首次安装必须提供 --domain <主域名>（泛解析需先指向本机）；或在可交互终端运行按提示填写。"
    fi
    while [ -z "$DOMAIN" ]; do
      printf "主域名（如 example.com，且 *.example.com 已解析到本机）: " > /dev/tty
      read -r DOMAIN < /dev/tty || true
    done
  fi

  if [ -z "$EXTERNAL_URL" ]; then
    local def input=""
    def="https://${DOMAIN}"
    if [ -r /dev/tty ]; then
      printf "对外 API / Agent 接入地址（回车用 %s；内网直连可填 http://IP:端口）: " "$def" > /dev/tty
      read -r input < /dev/tty || true
    fi
    EXTERNAL_URL="${input:-$def}"
  fi
  EXTERNAL_URL="$(normalize_http_base "$EXTERNAL_URL")"
}

prompt_first_install

[ -n "$DOMAIN" ] || die "首次安装必须提供 --domain <主域名>（泛解析需先指向本机）。"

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
ACME_TLS=false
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

  # 可选：下载 nginx 反代模板供参考（失败不影响安装）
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
ACME_TLS=false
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

  payload="$(printf '{"main_domain":"%s","external_url":"%s","acme_email":"%s","acme_tls":false}' \
    "$(json_escape "$DOMAIN")" "$(json_escape "$EXTERNAL_URL")" "$(json_escape "$ACME_EMAIL")")"
  if curl -fsS --max-time 8 -X PUT "${base}/api/settings" \
      -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
      -d "$payload" >/dev/null 2>&1; then
    ok "已将主域名与对外 API 写入控制台设置：${EXTERNAL_URL}"
  else
    warn "对外 API 自动写入失败，请在控制台「系统设置」手动确认：${EXTERNAL_URL}"
  fi
}

FIRST_INSTALL=0
case "$METHOD" in
  binary) install_binary ;;
  docker) install_docker ;;
  *) die "未知 --method: $METHOD" ;;
esac

provision_settings

echo
echo "================================================================"
ok "DDNSTO 网关安装完成，主域名: ${DOMAIN}，监听: ${LISTEN}"
if [ "$FIRST_INSTALL" = "1" ] && [ -f "${DATA_DIR}/auth.json" ]; then
  warn "检测到 auth.json 已生成，初始密码以 auth.json 为准；.env 中的密码仅首次引导使用。"
fi
if [ "$FIRST_INSTALL" = "1" ] && [ ! -f "${DATA_DIR}/auth.json" ]; then
  echo "  首次登录管理员: ${CONSOLE_USER}"
  if grep -q '^CONSOLE_PASSWORD=' "$ENV_FILE" 2>/dev/null; then
    echo "  初始密码: ${PASSWORD}   （仅显示这一次，也记录在 ${ENV_FILE}，登录后请立即修改）"
  fi
fi
echo "----------------------------------------------------------------"
echo "后续公网 HTTPS（推荐 nginx 终止 TLS）："
echo "  1) DNS：${DOMAIN} 与 *.${DOMAIN} 的 A 记录指向本机公网 IP；"
echo "  2) 安全组/防火墙放行 80/443，以及 TCP 映射端口段 ${TCP_PORT_MIN:-20000}-${TCP_PORT_MAX:-20050} 和自定义端口；"
if [ -f "${OPT_DIR}/nginx-ddnsto.conf.example" ]; then
  echo "  3) 参考配置: ${OPT_DIR}/nginx-ddnsto.conf.example（改 server_name/证书路径后 nginx -t && reload）；"
else
  echo "  3) 使用仓库 deploy/gateway-docker/nginx-ddnsto.conf.example 配置 nginx 反代到 ${LISTEN}；"
fi
echo "  4) 泛域名证书需 DNS-01（HTTP-01 不能签发通配符），或在控制台「系统设置」配置。"
AGENT_WS="$(external_to_ws "${EXTERNAL_URL:-https://${DOMAIN}}")"
echo "  5) Agent 一键接入（以控制台「设备卡片」生成的命令为准，地址跟随系统设置）："
echo "     curl -fsSL ${DOWNLOAD_BASE}/agent-install.sh | sudo bash -s -- --server ${AGENT_WS} --token <设备令牌>"
echo "================================================================"
