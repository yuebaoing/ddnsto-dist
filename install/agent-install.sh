#!/usr/bin/env bash
# =============================================================================
# DDNSTO Agent 一键安装脚本（Linux：群晖 / 绿联 / 通用 systemd / Docker）
#
# 最简用法（令牌在控制台「设备卡片 -> 接入命令」获取；域名/API 换成你自己的）：
#   curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- \
#       --server wss://你的网关域名 --token <设备令牌> --name 深圳NAS
#
# 不带 --server/--token 直接运行时，会在终端依次询问网关 API 地址与令牌。
#
# Docker 模式（NAS 推荐，需已装 docker compose）：
#   curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- \
#       --method docker --server wss://你的网关域名 --token <设备令牌> --name 深圳NAS
#
# 已安装过的机器升级 / 改配置：重复执行即可；不传 --token 时沿用原令牌。
# 卸载：
#   curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- --uninstall
# =============================================================================
set -euo pipefail

# ---- 默认值（环境变量可覆盖；命令行参数优先级最高）----
SERVER="${DDNSTO_SERVER:-}"   # 不再内置业务域名；缺省时交互询问或由 --server 传入
TOKEN="${DDNSTO_TOKEN:-}"
NAME="${DDNSTO_NAME:-}"
PLATFORM="${DDNSTO_PLATFORM:-}"
METHOD="${DDNSTO_METHOD:-auto}"          # auto | binary | docker
DEFAULT_RELEASE_VERSION="v1.2.6"
VERSION="${DDNSTO_VERSION:-$DEFAULT_RELEASE_VERSION}"
DOWNLOAD_BASE="${DDNSTO_DOWNLOAD_BASE:-https://gitee.com/yeubao/ddnsto-dist/releases/download/${DEFAULT_RELEASE_VERSION}}"
DOWNLOAD_BASE_CUSTOM=0
[ -n "${DDNSTO_DOWNLOAD_BASE:-}" ] && DOWNLOAD_BASE_CUSTOM=1
AGENT_IMAGE="${DDNSTO_AGENT_IMAGE:-jingxiang2.gd.ddnsto.com/ddnsto-agent:latest}"
GITEE_REPO="${DDNSTO_GITEE_REPO:-}"      # 例如 owner/repo；设置后从 Gitee Release 下载

BIN_NAME="ddnsto-agent"
INSTALL_DIR="/usr/local/bin"
CONF_DIR="/etc/ddnsto"
CONF_FILE="${CONF_DIR}/agent.env"
UNIT_FILE="/etc/systemd/system/ddnsto-agent.service"
DOCKER_DIR="/opt/ddnsto-agent"

UNINSTALL=0
PURGE=0

c_blue='\033[1;34m'; c_green='\033[1;32m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_off='\033[0m'
log()  { printf "${c_blue}[ddnsto]${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}[成功]${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}[提示]${c_off} %s\n" "$*"; }
die()  { printf "${c_red}[错误]${c_off} %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: agent-install.sh [选项]

  -s, --server <url>     网关 API/WS 地址（http(s) 或 ws(s) 均可）；缺省时安装中询问
  -t, --token <token>    设备接入令牌（首次必填；升级可省略，沿用 /etc/ddnsto/agent.env）
  -n, --name <name>      设备名称，默认主机名
  -p, --platform <p>     上报平台：linux/synology/docker，默认按安装方式自动
  -m, --method <mode>    auto(默认) | binary | docker
      --image <ref>      Docker 模式镜像，默认 jingxiang2.gd.ddnsto.com/ddnsto-agent:latest
      --base <url>       二进制下载根地址（安装包分发源），默认 https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6
      --version <ver>    Gitee Release 标签，默认 v1.2.6
      --gitee <o/r>      从 Gitee Release 下载（替代 --base）
      --uninstall        停止并卸载服务（保留配置）
      --purge            与 --uninstall 合用，同时删除配置
  -h, --help             显示帮助
EOF
}

# 同时支持 --key=value 与 --key value
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -s|--server)   SERVER="$2"; shift 2 ;;
      -t|--token)    TOKEN="$2"; shift 2 ;;
      -n|--name)     NAME="$2"; shift 2 ;;
      -p|--platform) PLATFORM="$2"; shift 2 ;;
      -m|--method)   METHOD="$2"; shift 2 ;;
      --image)       AGENT_IMAGE="$2"; shift 2 ;;
      --base)        DOWNLOAD_BASE="$2"; DOWNLOAD_BASE_CUSTOM=1; shift 2 ;;
      --version)     VERSION="$2"; shift 2 ;;
      --gitee)       GITEE_REPO="$2"; shift 2 ;;
      --uninstall)   UNINSTALL=1; shift ;;
      --purge)       PURGE=1; shift ;;
      -h|--help)     usage; exit 0 ;;
      --server=*)    SERVER="${1#*=}"; shift ;;
      --token=*)     TOKEN="${1#*=}"; shift ;;
      --name=*)      NAME="${1#*=}"; shift ;;
      --platform=*)  PLATFORM="${1#*=}"; shift ;;
      --method=*)    METHOD="${1#*=}"; shift ;;
      --image=*)     AGENT_IMAGE="${1#*=}"; shift ;;
      --base=*)      DOWNLOAD_BASE="${1#*=}"; DOWNLOAD_BASE_CUSTOM=1; shift ;;
      --version=*)   VERSION="${1#*=}"; shift ;;
      --gitee=*)     GITEE_REPO="${1#*=}"; shift ;;
      *) die "未知参数: $1（用 -h 查看帮助）" ;;
    esac
  done
}

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "安装系统服务需要 root 权限。请用：curl -fsSL <脚本地址> | sudo bash -s -- $*"
  fi
}

# 把用户粘贴的网关 API 地址规范化为 Agent 使用的 ws(s)://host[:port]（去掉路径）。
# 支持 https://域名、http://IP:端口、wss://域名；裸域名默认 wss，裸 IP/localhost 默认 ws。
normalize_server() {
  local u
  u="$(printf '%s' "$1" | tr -d '[:space:]')"
  u="${u%/}"
  case "$u" in
    https://*) u="wss://${u#https://}" ;;
    http://*)  u="ws://${u#http://}" ;;
    wss://*|ws://*) ;;
    *)
      if [[ "$u" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3} ]] || [[ "$u" == localhost* ]] || [[ "$u" == \[* ]]; then
        u="ws://${u}"
      else
        u="wss://${u}"
      fi
      ;;
  esac
  printf '%s' "$u" | sed -E 's#^(wss?://[^/]+).*#\1#'
}

# 首次安装且未通过参数/环境变量给全 server、token 时，从控制终端交互询问。
# curl | bash 会占用 stdin，因此显式读 /dev/tty；无 TTY 时不挂起，直接给非交互示例。
prompt_config() {
  local env_file="" input=""
  if [ -f "$CONF_FILE" ]; then
    env_file="$CONF_FILE"
  elif [ -f "$DOCKER_DIR/.env" ]; then
    env_file="$DOCKER_DIR/.env"
  fi
  if [ -n "$env_file" ]; then
    # shellcheck disable=SC1090
    . "$env_file" || true
    SERVER="${SERVER:-${DDNSTO_SERVER:-}}"
    TOKEN="${TOKEN:-${DDNSTO_TOKEN:-}}"
    NAME="${NAME:-${DDNSTO_NAME:-}}"
    PLATFORM="${PLATFORM:-${DDNSTO_PLATFORM:-}}"
  fi

  if [ -n "$SERVER" ] && [ -n "$TOKEN" ]; then
    return 0
  fi

  if [ ! -r /dev/tty ]; then
    die "缺少网关地址或令牌，且当前不是可交互终端（无法询问）。请显式传参，例如：
  curl -fsSL ${DOWNLOAD_BASE}/agent-install.sh | sudo bash -s -- \\
      --server wss://你的网关域名 --token <设备令牌> --name <设备名>
或在可交互的终端中直接运行本脚本，按提示填写。"
  fi

  echo
  log "首次安装：填写网关接入信息（可直接粘贴控制台「系统设置」里的对外 API 地址）。"
  if [ -z "$SERVER" ]; then
    while [ -z "$input" ]; do
      printf "网关 API 地址，如 https://你的域名 或 http://192.168.10.10:8080: " > /dev/tty
      read -r input < /dev/tty || true
    done
    SERVER="$(normalize_server "$input")"
  fi
  if [ -z "$TOKEN" ]; then
    input=""
    while [ -z "$TOKEN" ]; do
      printf "设备令牌（控制台新增设备后获取）: " > /dev/tty
      read -r TOKEN < /dev/tty || true
    done
  fi
  if [ -z "$NAME" ]; then
    printf "设备名称（回车默认主机名）: " > /dev/tty
    read -r NAME < /dev/tty || true
  fi
  echo > /dev/tty
  ok "网关接入地址: ${SERVER}"
}

detect_arch() {
  local m
  m="$(uname -m)"
  case "$m" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armhf) die "当前为 32 位 ARM($m)，未提供预编译产物，请在该机器上用 Go 1.21+ 自行编译。" ;;
    *) die "不支持的 CPU 架构: $m" ;;
  esac
}

download() {
  # $1=URL  $2=目标文件
  local url="$1" dest="$2"
  log "下载: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 15 -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=3 -O "$dest" "$url"
  else
    die "未找到 curl 或 wget，请先安装其一。"
  fi
}

# 组装二进制下载地址（优先 --base；设置 --gitee 时走 Gitee Release）
binary_url() {
  local arch="$1"
  local file="${BIN_NAME}-linux-${arch}"
  echo "${DOWNLOAD_BASE}/${file}"
}

verify_checksum() {
  # $1=已下载文件  $2=二进制 URL（优先 <url>.sha256，其次同目录 SHA256SUMS.txt）
  local file="$1" url="$2" tmp_sum expected actual base name
  tmp_sum="$(mktemp)"
  if download "${url}.sha256" "$tmp_sum" 2>/dev/null; then
    expected="$(awk '{print $1}' "$tmp_sum" | tr -dc 'a-fA-F0-9')"
  else
    base="${url%/*}"; name="${url##*/}"
    if download "${base}/SHA256SUMS.txt" "$tmp_sum" 2>/dev/null; then
      expected="$(awk -v f="$name" '$2==f {print $1; exit}' "$tmp_sum" | tr -dc 'a-fA-F0-9')"
    else
      expected=""
    fi
  fi
  rm -f "$tmp_sum"
  if [ -z "$expected" ]; then
    warn "未提供 .sha256 / SHA256SUMS.txt 校验文件，跳过完整性校验。"
    return 0
  fi
  actual="$(sha256sum "$file" | awk '{print $1}')"
  if [ "$expected" != "$actual" ]; then
    die "SHA256 校验失败：期望 $expected，实际 $actual。文件可能损坏或被篡改。"
  fi
  ok "SHA256 校验通过"
}

write_env_file() {
  # 已有配置且本次未显式传 token 时，保留原 token/server；其余项按需更新
  mkdir -p "$CONF_DIR"
  chmod 700 "$CONF_DIR"
  if [ -z "$TOKEN" ] && [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONF_FILE"
    TOKEN="${DDNSTO_TOKEN:-}"
    SERVER="${DDNSTO_SERVER:-$SERVER}"
    NAME="${DDNSTO_NAME:-$NAME}"
  fi
  [ -n "$TOKEN" ] || die "缺少 --token（首次安装必填；令牌在控制台设备卡片获取）。"
  [ -n "$NAME" ] || NAME="$(hostname 2>/dev/null || echo nas)"
  [ -n "$PLATFORM" ] || PLATFORM="linux"

  umask 077
  cat > "$CONF_FILE" <<EOF
DDNSTO_SERVER="${SERVER}"
DDNSTO_TOKEN="${TOKEN}"
DDNSTO_NAME="${NAME}"
DDNSTO_PLATFORM="${PLATFORM}"
EOF
  chmod 600 "$CONF_FILE"
  ok "配置已写入 $CONF_FILE（权限 600）"
}

install_binary_systemd() {
  local arch tmp url
  arch="$(detect_arch)"
  url="$(binary_url "$arch")"
  tmp="$(mktemp)"
  download "$url" "$tmp"
  verify_checksum "$tmp" "$url"
  install -m 0755 "$tmp" "${INSTALL_DIR}/${BIN_NAME}"
  rm -f "$tmp"
  ok "二进制已安装: ${INSTALL_DIR}/${BIN_NAME}"

  write_env_file

  if [ ! -d /run/systemd/system ]; then
    warn "当前系统未运行 systemd（常见于容器内或精简系统）。"
    warn "可改用 Docker 模式：加 --method docker 重新执行；或手动运行："
    echo "    ${INSTALL_DIR}/${BIN_NAME} --server '${SERVER}' --token '<令牌>' --name '${NAME}'"
    exit 0
  fi

  cat > "$UNIT_FILE" <<'EOF'
[Unit]
Description=DDNSTO Agent (self-hosted tunnel client)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/ddnsto/agent.env
ExecStart=/usr/local/bin/ddnsto-agent
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable ddnsto-agent >/dev/null 2>&1 || true
  systemctl restart ddnsto-agent
  sleep 2
  if systemctl is-active --quiet ddnsto-agent; then
    ok "ddnsto-agent 服务已启动并设为开机自启。"
  else
    warn "服务可能未正常运行，请查看日志：journalctl -u ddnsto-agent -n 50 --no-pager"
    systemctl status ddnsto-agent --no-pager -l || true
  fi
}

compose_cmd() {
  if docker compose version >/dev/null 2>&1; then
    docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then
    docker-compose "$@"
  else
    die "未找到 docker compose（插件或 docker-compose）。"
  fi
}

install_docker() {
  command -v docker >/dev/null 2>&1 || die "未安装 Docker。可改用二进制模式：--method binary"
  docker info >/dev/null 2>&1 || die "Docker 守护进程不可用或当前用户无权限（请用 root / sudo）。"

  # Docker 模式配置独立目录
  mkdir -p "$DOCKER_DIR"
  if [ -z "$TOKEN" ] && [ -f "${DOCKER_DIR}/.env" ]; then
    # shellcheck disable=SC1090
    . "${DOCKER_DIR}/.env"
    TOKEN="${DDNSTO_TOKEN:-}"
    SERVER="${DDNSTO_SERVER:-$SERVER}"
    NAME="${DDNSTO_NAME:-$NAME}"
  fi
  [ -n "$TOKEN" ] || die "缺少 --token（首次安装必填）。"
  [ -n "$NAME" ] || NAME="$(hostname 2>/dev/null || echo nas)"
  [ -n "$PLATFORM" ] || PLATFORM="docker"

  # .env 仅作为安装器升级时沿用 server/token 的本地状态（权限 600）；真正启动用的
  # docker-compose.yaml 自包含全部 environment，不再 env_file 引用外部文件，以兼容
  # NAS 图形化 Compose 与不自动加载同目录 env 的旧版本。
  umask 077
  cat > "${DOCKER_DIR}/.env" <<EOF
DDNSTO_SERVER=${SERVER}
DDNSTO_TOKEN=${TOKEN}
DDNSTO_NAME=${NAME}
DDNSTO_PLATFORM=${PLATFORM}
EOF
  chmod 600 "${DOCKER_DIR}/.env"

  yaml_q() { printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"; }
  local y_server y_token y_name y_platform
  y_server="$(yaml_q "$SERVER")"
  y_token="$(yaml_q "$TOKEN")"
  y_name="$(yaml_q "$NAME")"
  y_platform="$(yaml_q "$PLATFORM")"

  cat > "${DOCKER_DIR}/docker-compose.yaml" <<EOF
services:
  ddnsto-agent:
    image: ${AGENT_IMAGE}
    container_name: ddnsto-agent
    restart: unless-stopped
    network_mode: host
    environment:
      DDNSTO_SERVER: ${y_server}
      DDNSTO_TOKEN: ${y_token}
      DDNSTO_NAME: ${y_name}
      DDNSTO_PLATFORM: ${y_platform}
      DDNSTO_HEARTBEAT_SEC: "30"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF

  ( cd "$DOCKER_DIR" && compose_cmd up -d )
  sleep 2
  if docker ps --format '{{.Names}}' | grep -q '^ddnsto-agent$'; then
    ok "ddnsto-agent 容器已启动（host 网络、开机自启）。"
    docker logs --tail 20 ddnsto-agent 2>/dev/null || true
  else
    warn "容器可能未正常启动，请查看：cd ${DOCKER_DIR} && docker compose logs --tail=50"
  fi
}

do_uninstall() {
  need_root
  if [ -f "$UNIT_FILE" ]; then
    systemctl disable --now ddnsto-agent >/dev/null 2>&1 || true
    rm -f "$UNIT_FILE"
    systemctl daemon-reload || true
    log "已移除 systemd 服务。"
  fi
  if [ -d "$DOCKER_DIR" ]; then
    ( cd "$DOCKER_DIR" && compose_cmd down ) 2>/dev/null || true
    log "已停止并移除 Docker 容器（编排目录 ${DOCKER_DIR}）。"
  fi
  rm -f "${INSTALL_DIR}/${BIN_NAME}"
  log "已删除二进制 ${INSTALL_DIR}/${BIN_NAME}。"
  if [ "$PURGE" = "1" ]; then
    rm -rf "$CONF_DIR" "$DOCKER_DIR"
    warn "已删除配置目录 ${CONF_DIR} 与 ${DOCKER_DIR}。"
  else
    warn "配置保留在 ${CONF_DIR} 与 ${DOCKER_DIR}/.env；加 --purge 可一并删除。"
  fi
  ok "卸载完成。"
}

main() {
  parse_args "$@"
  [ "$VERSION" = "latest" ] && VERSION="$DEFAULT_RELEASE_VERSION"
  if [ -n "$GITEE_REPO" ]; then
    DOWNLOAD_BASE="https://gitee.com/${GITEE_REPO}/releases/download/${VERSION}"
  elif [ "$DOWNLOAD_BASE_CUSTOM" = "0" ]; then
    DOWNLOAD_BASE="https://gitee.com/yeubao/ddnsto-dist/releases/download/${VERSION}"
  fi
  if [ "$UNINSTALL" = "1" ]; then
    do_uninstall
    exit 0
  fi
  need_root

  prompt_config

  if [ "$METHOD" = "auto" ]; then
    # 通用 Linux 默认二进制+systemd（不依赖镜像仓库）；无 systemd 且有 docker 时走容器。
    if [ -d /run/systemd/system ]; then
      METHOD="binary"
    elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
      METHOD="docker"
    else
      METHOD="binary"
    fi
    log "自动选择安装方式: ${METHOD}（可用 --method 强制指定）"
  fi

  case "$METHOD" in
    binary) install_binary_systemd ;;
    docker) install_docker ;;
    *) die "未知 --method: $METHOD（仅支持 binary / docker / auto）" ;;
  esac

  echo
  ok "全部完成。回到控制台刷新，该设备应显示「在线」；若离线请检查："
  echo "    1) 网关地址/证书：${SERVER}"
  echo "    2) 令牌是否正确、是否被重置"
  echo "    3) 日志：journalctl -u ddnsto-agent -f   或   docker logs -f ddnsto-agent"
}

main "$@"
