# 自研类 DDNSTO 远程访问系统

不依赖内网公网 IP、不做路由器端口转发，通过公网中转服务器 + 内网 Agent 长连接，让外网经 `https://<前缀>.你的域名` 访问内网设备；浏览器侧同时提供基于 WebRTC DataChannel 的 P2P HTTP 取流能力，P2P 不可用或未就绪时自动回退中转。架构与协议详见 [ARCHITECTURE.md](./ARCHITECTURE.md)。

## 一键安装（一个入口，自选服务端 / 客户端）

安装脚本与预编译产物由发布源（默认 `https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6`）提供，完整参数、Docker/Windows/卸载说明见 [install/README.md](./install/README.md)。

Linux / NAS 一条命令，进入菜单后选 `1` 服务端或 `2` 客户端，域名 / API / 令牌按提示填写：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash
```

也可跳过菜单，第一个参数直接指定角色（适合自动化）：

```bash
# 公网网关服务端（域名泛解析先指向本机）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash -s -- \
  server --domain example.com

# 内网 Agent 客户端（令牌在控制台设备卡片获取）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash -s -- \
  agent --server https://你的域名 --token '<设备令牌>' --name 深圳NAS
# NAS 偏好容器时在 agent 后加 --method docker
```

> 服务端外网接入按部署形态加 `--ingress`：前置云负载均衡 / CDN（ALB/SLB）用 `--ingress lb` 并按提示配置 HTTP 回源与健康检查；域名直连本机、由本机 nginx 终结证书用 `--ingress nginx`；内置 ACME 用 `--ingress acme`；已有反代用 `--ingress none`。详见 [install/README.md 的外网接入章节](./install/README.md#2-公网网关服务端一台-linux-vps)。

### 新装服务器要放行哪些端口（云安全组 + 本机防火墙都要配）

只跑网页/API：放行 **TCP 80、443**。要用远程桌面等 TCP 映射，再放行对应的公网端口：

| 端口 | 什么时候需要 |
|---|---|
| `80/tcp` | 必开：HTTP 访问、申请/续期 HTTPS 证书、跳转到 443 |
| `443/tcp` | 启用 HTTPS 后必开：控制台、API、Agent 接入、网页映射子域 |
| `3389/tcp` | 手动把 RDP 公网端口填成 3389 时（填的是哪个端口就开哪个） |
| `20000-20050/tcp` | TCP/RDP/SSH 映射用系统自动分配端口时，放行整个默认端口池；手动指定端口则只开指定端口 |
| `8080/tcp` | **不用对公网开**：nginx 在本机回源 `127.0.0.1:8080`；只有直连 `IP:8080` 或不用 nginx 时才开 |

> Agent（NAS/内网机器）只主动向外连接，**不需要任何入站端口**。RDP 子域名不改变端口，连接仍是 `子域:公网端口`（如 `office.example.com:3389`）。云厂商安全组在网页控制台配置，安装脚本无法代改；本机防火墙命令与自定义端口范围见 [install/README.md 的端口章节](./install/README.md#防火墙与云安全组端口)。

firewalld（CentOS/RHEL/Alibaba Cloud Linux）：

```bash
sudo firewall-cmd --permanent --add-service=http --add-service=https
sudo firewall-cmd --permanent --add-port=20000-20050/tcp   # 用自动端口池时
sudo firewall-cmd --permanent --add-port=3389/tcp         # 手动 RDP 端口，按实际增删
sudo firewall-cmd --reload
```

ufw（Debian/Ubuntu）：

```bash
sudo ufw allow 80,443/tcp
sudo ufw allow 20000:20050/tcp
sudo ufw allow 3389/tcp
```

Windows 客户端（管理员 PowerShell）：

```powershell
irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.ps1 | iex
```

> Windows 暂只提供客户端原生安装；在统一菜单选「服务端」会给出 Linux / WSL2 / Docker 部署命令。
> 脚本会自动识别 `amd64/arm64`、校验 SHA256、注册开机自启（systemd / 计划任务 / Docker），可重复执行用于升级。
> **装完找不到密码**：安装结尾会直接打印；SSH 里执行 `sudo /opt/ddnsto/bin/ddnsto-account` 可随时查看，
> 忘记密码用 `sudo /opt/ddnsto/bin/ddnsto-reset-password` 重置（详见 [install/README.md](./install/README.md#管理员账号查看与密码重置)）。
> 源码可直接构建：`agent/`、`server/` 为纯 Go 工程，各自带多阶段 `Dockerfile`。

<details>
<summary>直接调用分组件脚本（高级 / 旧链接）</summary>

内网 Agent（Linux，令牌在控制台设备卡片获取）：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- \
  --server wss://example.com --token '<设备令牌>' --name 深圳NAS
# NAS 偏好容器时：--method docker
```

Windows（管理员 PowerShell）：

```powershell
$env:DDNSTO_TOKEN = '<设备令牌>'
irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.ps1 | iex
```

公网网关服务端（域名泛解析先指向本机）：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com
```

</details>

## 浏览器 P2P 直连（HTTP over DataChannel）

映射域名下的 HTML 页面会自动注入同源脚本 `/__ddnsto/media-bridge.js` 与 `/__ddnsto/loader.js`：页面建立 WebRTC DataChannel 并注册 `/__ddnsto/sw.js`（scope `/`），把同源 `GET/HEAD` 请求（含 `Range`）经 DataChannel 发到内网 Agent；连接不可用、响应含 `Set-Cookie` 或网关返回可重试错误时，自动回退到原生 HTTP 隧道。当前为只读安全模式 `safe-read`，不代理写请求，也不替代业务应用自身鉴权。

默认媒体路径采用**原生 Blob P2P 模式**：当浏览器的原生媒体请求绕过 Service Worker 时，媒体桥接管正在播放的同源 `<video>/<audio>` 请求，通过 `window.DDNSTO_P2P.fetch` 拉取原始字节生成 Blob URL 交给原生解码器播放，不转码、不改编码；同一页面同一时刻只保留一个活跃 Blob 拉流，超过 64MB、未知总长度、超时或取流失败时自动恢复原始 URL。Service Worker 会缓存注入脚本，并可在同一浏览器的多个标签页之间复用已打开的共享 P2P 桥，避免新窗口重新等待约 2.5 秒选主和数秒 ICE 建连。

> 需要浏览器支持 Service Worker、WebRTC 及安全上下文（`https://` 或 localhost）；映射必须是已启用的 HTTP/HTTPS 映射。P2P 为可选加速层，回退后功能不受影响。

### 快速验证（通用探针）

打开任意已启用 HTTP 映射的域名，路径固定为 `/__ddnsto/probe`：

```text
https://<前缀>.<域名>/__ddnsto/probe?path=%2Fapi%2Fexample&range=bytes%3D0-1048575&max=1048576
```

探针不绑定固定应用、路径、视频 ID 或内网地址，按本次请求填写「映射内路径（含 query）」即可：

| 查询参数 | 说明 |
|---|---|
| `path` | 映射内路径（含 query），默认 `/` |
| `range` | 可选 `Range` 请求头，如 `bytes=0-1048575`（仅 `GET` 生效） |
| `max` | 最多读取字节数，`0` 表示不主动截断，默认 `2097152` |
| `method` | `GET` 或 `HEAD`，默认 `GET` |
| `autorun=1` | DataChannel 就绪后自动发起一次请求 |
| `mse=1` | 仅输出提示，不自动启动 MSE 分片或自动播放，需在页面手动点击按钮 |

状态显示 `DataChannel=open` 后点击「发起 P2P 请求」；达到 `max` 后会向 Agent 发送取消帧，不会下载完整大文件。

「原始流播放验证」提供两个手动按钮：

- **原生播放器经 SW 取流**：临时关闭媒体桥自动接管，把路径交给原生 `<video>` 播放，用于观察系统播放器请求是否被 Service Worker 接管；
- **MSE 分片实验（HEVC 可能不支持）**：仅在显式开启 `?ddnsto_media=1` 时手动触发 MP4Box + MSE 分片；`MediaSource` 不支持当前编码时恢复原生播放，默认媒体路径不走 MSE。

### 控制台 P2P 探测

控制台主域登录后点击右上角「P2P 探测」（`https://<主域>/rtc-probe`）：可先只检测本机 ICE 候选（IPv4/IPv6、host/srflx/relay 计数），再选择设备和已启用的 HTTP 映射发起 DataChannel 回声吞吐或真实 Range 请求。STUN/TURN 配置保存在当前浏览器 `localStorage`，开始 Agent 探测时经已鉴权信令帧下发；目录和限流不绑定单次网络路径。

### 页面 API

任意同源页面可直接调用 `window.DDNSTO_P2P`：

```js
await window.DDNSTO_P2P.ready(30000);                 // 等待本页 DataChannel open，或共享 SW 桥可用
const resp = await window.DDNSTO_P2P.fetch('/api/example', {
  method: 'GET',                                     // 仅 GET/HEAD
  headers: { Range: 'bytes=0-1048575' }              // 可选 Range
});
const reader = resp.body.getReader();                // 流式读取，可 reader.cancel()
window.DDNSTO_P2P.state();                           // { leader, sharedBridge, connecting, dc }
```

- 仅接受同源、`GET/HEAD`；跨源、写方法、响应带 `Set-Cookie` 会被拒绝或取消；30s 内未收到响应头会超时并取消本次请求。
- 调用方 `reader.cancel()` 会发送取消帧，Agent 侧同步取消上游请求。
- `ready(timeoutMs)` 在本页 DataChannel 打开或已有同源共享 SW 桥时即返回；未就绪时保持普通站点的原生 HTTP 行为，业务代码可按需捕获取消或回退。

### 媒体桥 API

`window.DDNSTO_MEDIA` 用于同源音视频接管（默认原生 Blob P2P，MSE 仅作显式实验）：

```js
window.DDNSTO_MEDIA.attach(videoEl, '/api/video/play/example');
window.DDNSTO_MEDIA.disable();    // 关闭自动接管
window.DDNSTO_MEDIA.enable();     // 重新开启
window.DDNSTO_MEDIA.isEnabled();
```

- 自动接管开关：URL `?ddnsto_media=1` 开启、`?ddnsto_media=0` 关闭，并写入 `localStorage` 的 `ddnsto_media`；探针页初始化会主动 `disable()`，不继承业务页开关。
- 默认原生 Blob 模式会把完整原始字节交给浏览器原生解码器（单文件上限 64MB）；MSE 仅显式开启 `?ddnsto_media=1` 时使用 `/__ddnsto/vendor/mp4box.all.mjs`，`MediaSource.isTypeSupported()` 不支持样本编码（例如 HEVC/H.265）时恢复原生播放。

### 边缘端点与诊断

| 路径 | 方法 | 说明 |
|---|---|---|
| `/__ddnsto/p2p/config` | GET | 返回映射短期票据（默认 5 分钟）与 ICE 服务器配置；限流 60 次/分钟/IP |
| `/__ddnsto/p2p/sessions` | POST | 提交 `ticket + sdp` 完成 Offer/Answer；限流 20 次/分钟/IP，请求体上限 256 KiB |
| `/__ddnsto/p2p/diag` | POST | 浏览器/SW 上报建连与媒体阶段事件；限流 180 次/分钟/IP，不接收票据、Cookie、完整 URL 或请求体 |
| `/__ddnsto/sw.js`、`/__ddnsto/loader.js`、`/__ddnsto/media-bridge.js`、`/__ddnsto/vendor/*` | GET | 同源 P2P 资源，由网关直接提供，不占用业务应用路径 |
| `/__ddnsto/probe` | GET | 通用同源取流探针页 |

服务端日志中 `p2p_diag` 记录建连/媒体阶段事件、状态、耗时与字节计数，便于对照 Nginx 与隧道日志定位。

### 已知限制

- P2P 只对已启用的 HTTP/HTTPS 映射生效，且当前为只读 `safe-read`（GET/HEAD）；写操作和带 `Set-Cookie` 的响应始终走原生 HTTP 隧道。
- 严格 NAT/对称 NAT 网络需配置 TURN，否则 ICE 建连失败并自动回退中转；P2P 不改变应用层鉴权，被暴露的内网服务仍需保留自己的登录校验。
- 移动端原生媒体栈存在浏览器差异：部分浏览器（如小米浏览器）的原生媒体请求会绕过 Service Worker，且可能不接受 HEVC/H.265 的 MSE 分片；默认走页面内原生 Blob P2P 取流规避该问题，但超过 64MB 或未知长度媒体仍会回退原生 HTTP URL，真机表现需按实际浏览器验证。
- 网关→Agent 的旧 HTTP 隧道当前按整段响应缓冲后回写，中转链路的超大文件/弱网首字节和吞吐仍受此限制；P2P 未就绪时会回退到该链路。

## 当前进度

- **M1 Web 穿透闭环（已在香港节点端到端自测通过）**：Agent 拨号鉴权/心跳重连、网关设备注册表、控制台设备与映射 CRUD、子域名/端口双模式 HTTP 回传、JSON 文件持久化（重启不丢）。自测中 Agent 上线后，外部 `https://<前缀>.example.com` 经隧道取回内网服务页面；离线设备访问返回 `device offline`。
- **控制台 UI（已对齐 ddnsto 操作方式）**：设备卡片头部（名称/在线徽章/掩码 ID/出口 IP/平台·架构）、标签页（外网域名 / 远程应用 / 文件管理 / 远程桌面 / TCP；远程桌面已支持 RDP/TCP 端口映射，远程应用与文件管理为占位，通用 TCP 暂复用远程桌面模板）、域名表格（外网域名 / 内网地址 / 备注 / 操作）、新增/编辑弹窗（前缀 + 协议下拉 + 内网地址 + 检测、访问路径、备注、收藏夹开关、启用开关）。新增设备可选 CPU 架构（amd64/arm64），接入命令按平台+架构生成对应二进制；出口 IP 取反代链 `X-Forwarded-For` 首段真实地址。映射新增 `path`（访问路径前缀，如 `/web`，留空保持原行为）与 `favorite`（收藏夹）字段，支持编辑回写；登录后控制台右上角提供「P2P 探测」入口。
- **M2 TCP 转发（已实现）**：网关 `tcpflow` 监听公网端口，经 Agent 长连接内 `tcp_open/tcp_data/tcp_close` 多路复用透传到内网目标；已用于 RDP（支持自动端口池/自定义端口与访问子域名），SSH/VNC/数据库等复用同一通道。
- **P2P 直连（HTTP over DataChannel，已用于生产）**：映射域名自动注入同源 loader/media-bridge 并注册 Service Worker；`window.DDNSTO_P2P` 支持同源 `GET/HEAD`、`Range`、流式响应与取消；`window.DDNSTO_MEDIA` 默认原生 Blob P2P 播放、单路拉流控制、共享 SW 桥跨标签页复用、通用探针 `/__ddnsto/probe`、控制台 `/rtc-probe` 与诊断端点均已落地并通过测试。生产验证中新窗口首条视频经共享桥约 0.9–1.4 秒完成，后续视频走本页 DataChannel 约 0.9–2.1 秒。
- **M3 应用层叠加**：浏览器终端、文件管理、带宽配额，待规划。

## 已部署实例（香港 203.0.113.10）

| 项 | 值 |
|---|---|
| 系统 | Alibaba Cloud Linux 3（Anolis / RHEL8 系），896M 内存，30G 盘；部署用静态二进制 + systemd，未走 Docker |
| 服务端 | `/opt/ddnsto/gateway`，systemd `ddnsto-gateway.service`，监听 `127.0.0.1:8080`，开机自启、崩溃重启 |
| 编译 | `CGO_ENABLED=0` 纯 Go 静态链接（兼容老 glibc，避免 GLIBC_2.34 报错） |
| 反代 | nginx 1.24，配置 `/etc/nginx/conf.d/ddnsto.conf`；80/443 主域本地静态控制台，`/api/` `/ws` 及泛解析子域反代网关，WS 透传 |
| 静态目录 | `/var/www/ddnsto/index.html`（控制台）；证书 `/etc/nginx/certs/example.com/` |
| 持久化 | `/opt/ddnsto/data/app.json`（设备/映射，原子落盘，重启不丢） |
| 控制台账号 | 首次启动由 `CONSOLE_USER/CONSOLE_PASSWORD` 引导，密码以 PBKDF2-HMAC-SHA256 加盐哈希存入 `data/auth.json`；安装结束会打印初始密码，也可执行 `/opt/ddnsto/bin/ddnsto-account` 查看、`ddnsto-reset-password` 重置；网页改密后以 `auth.json` 为准，`.env` 仅保留首次引导密码 |
| 域名 | `example.com`，NS 在 Cloudflare；A 记录 `example.com` 与 `*.example.com` → `203.0.113.10`（灰色云，仅 DNS） |
| 证书 | Let's Encrypt ECC 通配符 `*.example.com` + `example.com`，acme.sh DNS-01 签发，自动续期；本机 443 校验 `Verify return code: 0` |
| 外部验收 | `https://example.com/` 200、`/api/health` ok、子域隧道取回后端页面 ✅ |

### 备案卡点（已通过迁香港节点解决）

原深圳 ECS（`198.51.100.10`，cn-shenzhen）属内地节点：域名解析到内地服务器对外提供 Web 服务必须 ICP 备案，未备案会被监测阻断，非标端口不免除备案义务；而 `example.com` 是境外国家顶级域、注册商不在境内，**无法在大陆备案**。该卡点不可在 ECS 内部解除。

**已决策并落地**：网关迁到香港节点 `203.0.113.10`（境外节点无需备案），自研架构与代码原样复用；深圳那台保留作它用，可停用。香港节点 80/443 域名 Host 正常放行，无内地那道拦截。

### 其余待办

- 内网 Agent 部署到被访问设备（现用 ddnsto 的 NAS），接入 `wss://example.com` + 设备令牌。
- 中转 HTTP 隧道流式化（响应分块、取消传播）与弱网/大文件首字节优化；移动端 HEVC 播放兼容性验证。
- M3 浏览器终端/文件管理/带宽配额；通用 TCP 控制台界面开放。
- 控制台已按 ddnsto 风格可编辑（设备/域名新增、编辑回写、删除）；上线后改初始密码、SSH 改密钥登录。

## 目录

```
new-chat/
├── ARCHITECTURE.md          # 架构、协议、数据模型、里程碑
├── README.md
├── server/                  # 服务端 Go 工程(网关/路由/API/存储/P2P)
│   ├── Dockerfile
│   ├── go.mod
│   ├── cmd/gateway/
│   │   ├── main.go
│   │   └── rtcprobe.html    # 控制台 P2P 网络/HTTP 探测页
│   └── internal/{config,frame,registry,router,api,store,p2pticket,rtc,p2pweb,tcpflow,tlsauto}
│       └── p2pweb/          # sw.js / loader.js / media-bridge.js / probe.html / vendor
├── agent/                   # 内网 Agent Go 单二进制源码
│   ├── Dockerfile           # Agent 镜像(多阶段静态编译,amd64/arm64)
│   ├── go.mod
│   ├── main.go / client.go / msg.go / proxy_http.go / proxy_tcp.go
│   └── rtc.go / rtc_http.go # WebRTC 信令与 HTTP-over-DataChannel
├── agent-binaries/          # 已编译 Agent 四件套(linux/windows × amd64/arm64)
│   ├── agents.zip
│   ├── agent-linux-amd64 / agent-linux-arm64
│   └── agent-windows-amd64.exe / agent-windows-arm64.exe
├── console/                 # ddnsto 风格控制台前端(单页)
│   └── index.html
└── deploy/
    ├── docker-compose.yml   # 公网网关编排
    ├── Caddyfile
    ├── nginx.conf.example
    ├── ddnsto-gateway.service
    └── agent/              # 内网网关侧 Agent 编排(docker-compose + .env.example)
```

## 本地编译运行（需 Go 1.21+）

### 1. 起服务端

```powershell
cd server
go run ./cmd/gateway
# 默认监听 :8080；环境变量见 internal/config/config.go
```

### 2. 内网跑一个测试服务

```powershell
# 例如 5000 端口起一个本地页面
```

### 3. 注册设备与映射（先调 API）

```powershell
# 登录拿会话 token
Invoke-RestMethod -Method Post http://127.0.0.1:8080/api/auth/login `
  -ContentType "application/json" `
  -Body '{"username":"admin","password":"admin123"}'

# 新增设备(返回 device_id 与接入令牌 token;arch 可选 amd64/arm64,默认 amd64)
Invoke-RestMethod -Method Post http://127.0.0.1:8080/api/devices `
  -ContentType "application/json" -Body '{"name":"深圳NAS","platform":"synology","arch":"amd64"}'

# 新增映射:前缀 -> 内网目标
Invoke-RestMethod -Method Post http://127.0.0.1:8080/api/mappings `
  -Headers @{ Authorization = "Bearer <会话token>" } `
  -ContentType "application/json" `
  -Body '{"device_id":"<设备ID>","prefix":"demo123456","target":"http://127.0.0.1:5000"}'
```

### 4. 起 Agent

```powershell
cd agent
go run . -server ws://127.0.0.1:8080 -token <设备接入令牌> -name 深圳NAS
```

### 5. 验收

访问 `http://demo123456.127.0.0.1.nip.io:8080`（本地用 nip.io 把子域名解析到 127.0.0.1），应能看到 5000 端口的本地服务。生产环境用真实域名与 HTTPS。

## 公网部署

### DNS（Cloudflare，灰色云仅 DNS）

| 记录 | 类型 | 值 |
|---|---|---|
| `example.com` | A | `203.0.113.10`（香港节点） |
| `*.example.com` | A | `203.0.113.10`（香港节点） |

### 证书（通配符，必须 DNS-01）

- Cloudflare：`acme.sh --issue --dns dns_cf -d example.com -d '*.example.com'`。
- 阿里云云解析：`export Ali_Key='<AccessKey ID>'; export Ali_Secret='<AccessKey Secret>'; acme.sh --issue --dns dns_ali -d example.com -d '*.example.com'`（建议使用仅授予云解析 DNS 权限的专用 RAM 用户）。

### 起服务端（当前实例：二进制 + systemd，非 Docker）

服务端 `/opt/ddnsto/gateway`，systemd `ddnsto-gateway.service`；反代 nginx 把 `/api`、`/ws` 与 `*.example.com` 都指到网关 `127.0.0.1:8080`，WebSocket 必须放行 `Upgrade/Connection` 头。

### 内网 Agent：网关侧一处部署（推荐，整网免装）

没有公网 IP、靠隧道穿透时，**不需要在每台被访问设备上装 Agent**。只需选一台常开的内网机器（群晖 / 旁路由 / 软路由）跑一个 Agent 容器，由它统一代理整网；新增内网设备时，只在控制台加一条映射、目标填该设备内网地址即可，目标设备本身零部署。

> 模型对应：这台常驻机器在控制台建为一个「设备」（一个令牌、一条长连接），其下挂多条映射，分别指向不同内网目标。

#### Docker Compose（推荐）

编排文件在 `deploy/agent/`：`docker-compose.yml`、单阶段 `Dockerfile`、`.env.example`。把按目标架构交叉编译好的静态二进制 `agent` 放进同目录，`docker compose up -d` 即可本地构建起容器；也可改为从私有仓库拉镜像（见下）。

1. 在常驻机器上把 `deploy/agent/` 目录拷过去，复制 `.env.example` 为 `.env` 并填令牌（令牌在控制台设备卡片获取，泄露可重置）：

```bash
cd deploy/agent
cp .env.example .env
# 编辑 .env:DDNSTO_TOKEN 填控制台令牌
```

2. 启动（开机自启、崩溃自动重启）：

```bash
docker compose up -d
```

3. 回控制台确认该设备状态「在线」，再到「外网域名 → 添加域名」填前缀、内网地址（协议 + `host:port`）；外网经 `https://<前缀>.example.com` 访问。

**容器网络（host 模式）**：compose 使用 `network_mode: host`，容器直接复用宿主机网络栈。实测该内网链路经 Docker bridge NAT 出站的 WebSocket 长连接会被异常断开（普通 HTTPS GET 正常，现象为 Agent 反复 `1006 unexpected EOF`、网关 online/offline 循环）；host 模式与宿主机直跑等价，规避该问题。host 模式下访问宿主机自身服务直接用 `127.0.0.1` 或宿主机内网 IP，无需 `host.docker.internal`。

**默认镜像仓库**：`jingxiang2.gd.ddnsto.com/ddnsto-agent:latest`（公网节点，公开可信证书，其他机器直接 `docker compose up -d` 即可拉取，无需配 CA）。当前为 amd64 镜像。

**自建内网仓库**（`192.168.10.17:15000`，原生 Docker Registry V2，HTTPS 自签内部 CA）作为备选留存，同样推送了 `ddnsto-agent:latest` / `amd64`。

**重新构建并推送到内网仓库**（在放有预编译静态二进制 `agent` 的目录，用单阶段 Dockerfile）：

```bash
# amd64
docker build -t 192.168.10.17:15000/ddnsto-agent:latest -t 192.168.10.17:15000/ddnsto-agent:amd64 .
docker push 192.168.10.17:15000/ddnsto-agent:latest
docker push 192.168.10.17:15000/ddnsto-agent:amd64
```

> ARM64 机器（ARM 群晖、树莓派等）需先用 `GOARCH=arm64` 交叉编译对应二进制，另打 `arm64` 标签推送；当前仓库内仅有 amd64 镜像，不能在 ARM64 机器上直接拉 `latest` 运行。

**从内网仓库拉取时先信任自签 CA**（公网节点无需此步）。CA 证书在 `deploy/agent/ca/ca.crt`，两种方式任选：

方式一（规范，Docker 级信任）：把 CA 放到对应目录后重启 Docker：

```bash
sudo mkdir -p /etc/docker/certs.d/192.168.10.17:15000
sudo cp ca/ca.crt /etc/docker/certs.d/192.168.10.17:15000/ca.crt
# 重启 dockerd / Container Manager 后再 docker compose up -d
```

方式二（内网放宽，insecure 仓库）：在 Docker daemon 配置 `/etc/docker/daemon.json` 加入 `"insecure-registries": ["192.168.10.17:15000"]`，重启 `dockerd` 生效。

**镜像获取**（其余方式，备用）：

- 现场构建：内网机器能访问公网拉基础镜像时，按 compose 内「备选」注释启用 `build`，`docker compose up -d --build`。
- 离线导入：在能联网的机器 `docker build -t ddnsto-agent:latest .` 后 `docker save ddnsto-agent:latest -o agent.tar`，拷到内网机器 `docker load -i agent.tar`。

#### 备选：二进制直跑（不依赖 Docker）

纯静态四件套在 `agent-binaries/`（无 CGO，跨平台直接跑）：

| 文件 | 平台/架构 | 用途 |
|---|---|---|
| `agent-linux-amd64` | Linux x86_64（群晖/PC/容器） | 内网 Linux 主机 |
| `agent-linux-arm64` | Linux ARM64（ARM 群晖/开发板） | 内网 ARM 主机 |
| `agent-windows-amd64.exe` | Windows x86_64 | 内网 Windows PC |
| `agent-windows-arm64.exe` | Windows ARM64 | 内网 ARM Windows |

```bash
# Linux（按架构选 amd64 / arm64）
./agent-linux-amd64 -server wss://example.com -token <设备令牌> -name 深圳NAS
```

```powershell
# Windows（按架构选 amd64 / arm64）
agent-windows-amd64.exe -server wss://example.com -token <设备令牌> -name 深圳NAS
```

环境变量等价写法（容器/脚本用）：`DDNSTO_SERVER`、`DDNSTO_TOKEN`、`DDNSTO_NAME`、`DDNSTO_PLATFORM`、`DDNSTO_HEARTBEAT_SEC`。

**HTTPS / 证书**：nginx 443 已签 Let's Encrypt 通配符证书，SAN `*.example.com` + `example.com`，所有子域 `https://<前缀>.example.com` 均为有效 TLS；子域 443 反代到网关，WebSocket `/ws` 透传。令牌泄露可在设备卡片「重置令牌」，旧令牌立即失效。

## 安全提醒

- 隧道只负责把通道送到内网，**被暴露的 Web 服务仍要保留自身登录鉴权**。
- 接入令牌可在控制台重置；泄露后立即作废。
- 控制台密码使用 PBKDF2-HMAC-SHA256（20 万次迭代 + 每密码独立盐）存储，支持登录失败锁定、会话过期与网页改密；后续可再接已有 SSO。

## 下一步

1. 网关→Agent 旧 HTTP 隧道流式化（响应分块、取消传播、超时分层），改善中转弱网/大文件表现；
2. 完善大文件/直播媒体的分片传输与 TURN 配置，降低超过原生 Blob 上限时的回退；
3. M3 应用层能力：浏览器终端、文件管理、带宽配额；远程应用与通用 TCP 控制台界面开放。
