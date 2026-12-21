# DDNSTO 自托管 · 一键安装分发

本仓库只存放**安装脚本与预编译产物**，通过 [Releases](../../releases) 分发。
脚本和二进制**不内置任何具体实例的域名或 IP**：安装时再填写你自己的域名、服务端地址与设备令牌；
登录控制台后，也会按当前访问域名动态生成 Windows / Linux / Docker Compose 的接入文件。

完整参数、Docker / NAS / Windows / 卸载说明见 [`install/README.md`](./install/README.md)。

## 一个入口，自选服务端 / 客户端（推荐）

### Linux / NAS

```bash
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.sh | sudo bash
```

进入菜单后选择：

- `1` 服务端：公网网关 + Web 控制台（通常装在公网 Linux VPS）；
- `2` 客户端：内网 Agent（装在要被访问的 NAS / Linux 主机）。

也可以跳过菜单，第一个参数直接指定角色，适合自动化：

```bash
# 服务端（域名按提示填写；ingress 按服务器前面的接入层选择，见下节）
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.sh | sudo bash -s -- \
  server --domain 你的域名 --ingress lb

# 客户端（令牌在控制台设备卡片获取）
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.sh | sudo bash -s -- \
  agent --server https://你的域名 --token '<设备令牌>' --name 设备名
```

### Windows 客户端

以管理员身份打开 PowerShell：

```powershell
irm https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.ps1 | iex
```

Windows 不提供服务端原生二进制；在统一菜单选择「服务端」时，会给出 Linux / WSL2 / Docker 的对应部署命令。

> 脚本会自动识别 `amd64/arm64`、校验 SHA256，并注册开机自启（systemd / Windows 计划任务 / Docker），可重复执行用于升级。

## 安装后登录与管理员密码（装完不知道密码必看）

服务端安装结束时，终端会**直接打印控制台地址、用户名和初始密码**；密码只在首次初始化时生成一次。

滚屏错过、或之后想确认密码，在服务器上执行：

```bash
sudo /opt/ddnsto/bin/ddnsto-account
```

它会显示控制台地址与用户名，并自动判断 `.env` 里的初始密码是否仍是当前登录密码：

- 未在网页改过密码：直接显示当前密码；
- 已修改：提示密码以网页修改后的为准（哈希无法反查），不会显示一串已失效的旧密码。

忘记密码时可直接重置（至少 8 位；会备份旧认证数据、清空旧登录会话并重启网关，systemd 与 Docker 部署均适用）：

```bash
sudo /opt/ddnsto/bin/ddnsto-reset-password            # 交互输入，直接回车则随机生成
sudo /opt/ddnsto/bin/ddnsto-reset-password '你的新密码'
```

尚未在控制台改密时，也可以直接查看首次引导密码：

```bash
sudo grep -E '^CONSOLE_(USER|PASSWORD)=' /opt/ddnsto/.env
```

想在安装时就固定密码，给服务端安装命令追加 `-p`（仅首次初始化生效）：

```bash
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/server-install.sh | sudo bash -s -- \
  --domain 你的域名 --ingress nginx -p '你的初始密码'
```

> 覆盖升级、保留 `/opt/ddnsto` 时，账号、映射与设备均不变；只有清空 `/opt/ddnsto` 或重装系统才会重新生成随机密码，此时 Agent 需重新接入、域名映射需重新添加。完整说明见 [`install/README.md`](./install/README.md#管理员账号查看与密码重置)。

## 服务端外网接入（域名打不开 / 503 必看）

服务端网关安装后默认监听 `8080` 端口；**域名能否从外网打开，取决于 80/443 接入层如何回源**。安装时通过 `--ingress` 指定接入形态：

| 模式 | 适用场景 | 安装器行为 |
| --- | --- | --- |
| `lb` | 服务器前面有云负载均衡 / CDN（如 ALB、SLB、CDN） | 打印负载均衡回源配置清单；云控制台的监听器、回源端口、健康检查需自行配置 |
| `nginx` | 域名 A 记录直接解析到本机，由本机 nginx 反代并终结 TLS | 自动安装并渲染 nginx 全量反代（WebSocket、`X-Forwarded-*`、长超时），处理 SELinux / 防火墙，并探测本机证书 |
| `acme` | 域名直连本机，使用网关内置 ACME 申请证书 | 直接监听 80/443；内置 ACME 为单域名证书，**不支持泛域名** |
| `none` | 已有反代 / 面板 / 其他接入方式 | 不改动系统配置，仅安装网关 |

非交互示例：

```bash
# 前置云负载均衡 / CDN：HTTP 回源到网关端口
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.sh | sudo bash -s -- \
  server --domain 你的域名 --ingress lb

# 域名直连本机、由本机 nginx 提供 HTTPS（证书放到 /etc/nginx/certs/你的域名/）
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/install.sh | sudo bash -s -- \
  server --domain 你的域名 --ingress nginx
```

选择 `lb` 时，请在负载均衡 / CDN 控制台完成：

1. 后端服务器组**回源协议 HTTP、回源端口 `8080`**（或你设置的 `LISTEN` 端口）；
2. 健康检查路径 `GET /api/health`；
3. 透传 `Host`、`X-Forwarded-Proto`、`X-Forwarded-For`（边缘为 HTTPS 时 `X-Forwarded-Proto` 必须是 `https`，否则控制台登录态与对外地址会判断错误）；
4. 开启 WebSocket 支持，放通负载均衡到本机 `8080` 的安全组 / 防火墙。

选择 `nginx` 且本机已有证书时，放置：

```
/etc/nginx/certs/你的域名/fullchain.pem
/etc/nginx/certs/你的域名/key.pem
```

> 升级重跑安装器时默认不改动已有 nginx 配置，避免覆盖你正在使用的反代；需要重新渲染可显式传 `--ingress nginx`。

## 直接调用分组件脚本（高级 / 旧链接）

统一入口会按角色下载并校验下列脚本；也可以直接调用：

```bash
# 服务端
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/server-install.sh | sudo bash -s -- \
  --domain 你的域名 --ingress nginx

# Linux 客户端
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/agent-install.sh | sudo bash -s -- \
  --server wss://你的域名 --token '<设备令牌>' --name 设备名
```

```powershell
# Windows 客户端
irm https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/agent-install.ps1 | iex
```

## 控制台生成接入文件

登录控制台 →「接入设备 / 安装部署」，选择 Windows、Linux 或 Docker Compose：

- Linux：一键 `curl | bash` 命令；
- Windows：PowerShell `irm | iex` 命令；
- Docker Compose：下载 `docker-compose.yaml` 与 `agent.env`，令牌只写入 env 文件。

生成的接入地址跟随控制台当前的对外域名（系统设置中的 ExternalURL），更换域名后无需改脚本。

## Release 资产

| 文件 | 说明 |
| --- | --- |
| `install.sh` / `install.ps1` | 统一安装入口（菜单选择服务端 / 客户端） |
| `server-install.sh` | Linux 服务端一键安装脚本（支持 `--ingress`） |
| `agent-install.sh` / `agent-install.ps1` | 客户端安装脚本 |
| `ddnsto-gateway-linux-amd64` | Linux 服务端网关二进制 |
| `ddnsto-agent-linux-amd64` / `-arm64` | Linux Agent 二进制 |
| `ddnsto-agent-windows-amd64.exe` / `-arm64.exe` | Windows Agent 二进制 |
| `console-index.html` | 控制台静态页面 |
| `nginx-ddnsto.conf.example` | Nginx 反向代理示例 |
| `*.sha256` | 对应文件的 SHA256 校验值 |

校验示例：

```bash
sha256sum -c server-install.sh.sha256
```

## 下载源与接入地址

二者相互独立：

- **下载源**：脚本 / 二进制从哪里下载，默认本仓库 Release，可用 `--base`（Linux）或 `-Base`（Windows）切换到镜像或自建静态目录；
- **接入地址**：Agent 运行时连接的网关地址，是你自己的域名或 `IP:端口`，安装时填写。

## 说明

仅用于你自有设备与网络的远程访问和内网穿透，请遵守所在地法律法规。被暴露的 Web 服务应保留自身登录鉴权，接入令牌泄露后可在控制台重置。
