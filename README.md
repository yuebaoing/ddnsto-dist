# DDNSTO 自托管 · 一键安装分发

本仓库只存放**安装脚本与预编译产物**，通过 [Releases](../../releases) 分发。
脚本和二进制**不内置任何具体实例的域名或 IP**：安装时再填写你自己的服务端地址与设备令牌；
登录控制台后，也会按当前访问域名动态生成 Windows / Linux / Docker Compose 的接入文件。

## 快速开始

下列命令默认从最新正式 Release（`releases/latest/download`）下载。

### Linux 设备端（Agent）

交互式安装（自动询问服务端地址与令牌）：

```bash
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/agent-install.sh | sudo bash
```

非交互安装（把地址、令牌、设备名换成你自己的；地址支持 `wss://你的域名` 或 `ws://IP:端口`）：

```bash
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/agent-install.sh | sudo bash -s -- \
  --server wss://你的域名 --token 你的设备令牌 --name 设备名
```

### Windows 设备端（Agent）

以管理员身份打开 PowerShell：

```powershell
irm https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/agent-install.ps1 | iex
```

### Linux 服务端（Gateway + 控制台）

```bash
curl -fsSL https://github.com/yuebaoing/ddnsto-dist/releases/latest/download/server-install.sh | sudo bash
```

首次安装按提示设置管理员密码、主域名与对外访问地址；也可用参数非交互安装，完整参数见脚本 `--help`。

## 控制台生成接入文件

登录控制台 →「接入设备 / 安装部署」，选择 Windows、Linux 或 Docker Compose：

- Linux：一键 `curl | bash` 命令；
- Windows：PowerShell `irm | iex` 命令；
- Docker Compose：下载 `docker-compose.yaml` 与 `agent.env`，令牌只写入 env 文件。

生成的接入地址跟随控制台当前的对外域名（系统设置中的 ExternalURL），更换域名后无需改脚本。

## Release 资产

| 文件 | 说明 |
| --- | --- |
| `ddnsto-agent-linux-amd64` / `-arm64` | Linux Agent 二进制 |
| `ddnsto-agent-windows-amd64.exe` / `-arm64.exe` | Windows Agent 二进制 |
| `ddnsto-gateway-linux-amd64` | Linux 服务端网关二进制 |
| `agent-install.sh` / `agent-install.ps1` | Agent 安装脚本 |
| `server-install.sh` | 服务端一键安装脚本 |
| `console-index.html` | 控制台静态页面 |
| `nginx-ddnsto.conf.example` | Nginx 反向代理示例 |
| `*.sha256` | 对应文件的 SHA256 校验值 |

校验示例：

```bash
sha256sum -c ddnsto-agent-linux-amd64.sha256
```

## 下载源与接入地址

二者相互独立：

- **下载源**：脚本/二进制从哪里下载，默认本仓库 Release，可用 `--base`（Linux）或 `-Base`（Windows）切换到镜像或自建静态目录；
- **接入地址**：Agent 运行时连接的网关地址，是你自己的域名或 `IP:端口`，安装时填写。

## 说明

仅用于你自有设备与网络的远程访问和内网穿透，请遵守所在地法律法规。
