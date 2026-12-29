# 一键安装

所有脚本只依赖系统自带工具（`curl/wget`、`sha256sum`、`systemd` 或 Docker），可重复执行：已安装时为升级/改配置，不传令牌会沿用本机已有配置。

> 下载源可通过 `--base`（Linux）或 `-Base`（Windows）切换。默认 `https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6`；
> 若使用自己的 Gitee Release 分发仓，可加 `--gitee <owner>/<repo>`（或 `--version <标签>`）。Gitee 不支持
> `releases/latest/download` 形式的固定直链，升级发布新版本时需同步更新默认标签；给 NAS/新机器免登录安装时，建议用自有域名或内网源。

## 0. 统一入口（推荐：一个链接，自选服务端 / 客户端）

Linux / NAS：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash
```

进入菜单后输入 `1` 安装服务端、`2` 安装客户端；主域名、对外 API、设备令牌等仍按提示填写，分发链接不绑定任何实例地址。也可跳过菜单（适合自动化）：

```bash
# 服务端（等价 server-install.sh）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash -s -- \
  server --domain example.com

# 客户端（等价 agent-install.sh）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.sh | sudo bash -s -- \
  agent --server https://你的域名 --token '<设备令牌>' --name 深圳NAS
```

Windows（管理员 PowerShell）：

```powershell
irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.ps1 | iex
```

Windows 统一入口原生安装客户端；选择「服务端」时会给出 Linux / WSL2 / Docker 部署命令（网关不提供 Windows 原生二进制）。

统一入口只负责选择角色、下载并校验对应的 `server-install.sh` / `agent-install.sh`（Windows 为 `agent-install.ps1`），其余参数原样透传。下面各节是直接调用分组件脚本的高级用法。

> **装完不知道账号密码？** 安装结束时终端会直接打印控制台地址、用户名和初始密码；滚屏错过也没关系，
> 在服务器执行 `sudo /opt/ddnsto/bin/ddnsto-account` 即可查看（会自动判断密码是否已在网页修改）。
> 忘记密码用 `sudo /opt/ddnsto/bin/ddnsto-reset-password` 重置。详见
> [管理员账号查看与密码重置](#管理员账号查看与密码重置)。

---

## 1. 内网 Agent（被访问网络里常开的一台机器即可）

控制台先新增设备，复制该设备令牌，然后在目标机执行。

> **分发源与接入地址是两回事**：上面的 `https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6` 只是脚本/二进制的下载源（可用 `--base` 换成自己的源）；
> `--server` 才是你自己的网关 API，安装时填写，脚本不内置任何业务域名。可填 `https://你的域名`、
> `http://IP:端口` 或 `ws(s)://主机`，会自动规范化为 `ws/wss`。不带 `--server/--token` 直接运行时，
> 脚本会从终端依次询问；非交互环境缺参则直接报错并给出示例，不会挂起。

### Linux（二进制 + systemd，通用）

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- \
  --server https://你的域名 \
  --token '<设备令牌>' \
  --name 深圳NAS
```

- 自动识别 `amd64 / arm64`，安装到 `/usr/local/bin/ddnsto-agent`；
- 配置 `/etc/ddnsto/agent.env`（权限 600），注册 `ddnsto-agent.service` 开机自启；
- 群晖/绿联若更习惯容器，用 Docker 模式：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- \
  --method docker \
  --server https://你的域名 \
  --token '<设备令牌>' \
  --name 深圳NAS
# 镜像可用 --image 覆盖（默认 jingxiang2.gd.ddnsto.com/ddnsto-agent:latest）
```

升级：重跑同一命令（可省略 `--token`）。卸载：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.sh | sudo bash -s -- --uninstall
# 同时删除 /etc/ddnsto 配置：再加 --purge
```

### Windows（管理员 PowerShell）

```powershell
# 方式一：先下载再执行（可传参）
Invoke-WebRequest https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.ps1 -OutFile agent-install.ps1
.\agent-install.ps1 -Server https://你的域名 -Token '<设备令牌>' -Name 办公PC

# 方式二：环境变量 + 远程执行
$env:DDNSTO_SERVER = 'https://你的域名'
$env:DDNSTO_TOKEN  = '<设备令牌>'
irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.ps1 | iex
```

不传 `-Server/-Token` 时会在控制台交互询问（自动化场景可用 `DDNSTO_NONINTERACTIVE=1` 关闭询问并改为缺参报错）。

安装到 `C:\Program Files\ddnsto\`，令牌写入 `C:\ProgramData\ddnsto\agent.env.ps1`（仅 SYSTEM/管理员可读），
注册开机计划任务 `DDNSTO-Agent`。卸载：`.\agent-install.ps1 -Uninstall [-Purge]`。

## 2. 公网网关服务端（一台 Linux VPS）

域名 `example.com`（建议同时配置 `www` 与泛域名 `*.example.com`）的 A 记录先指向服务器，并在云安全组放行入方向 TCP `80/443`：

```bash
# 全新 VPS、域名已解析到本机：默认 nginx 接入并自动申请主域证书，装完即为 https
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com
```

首次安装在终端依次询问 **主域名 → 外网接入方式 → 是否自动 HTTPS（邮箱 / 可选 Cloudflare 或阿里云 DNS API）→ 对外 API 地址**；
非交互（`curl | bash` 无 TTY）缺域名会直接报错并给出示例，不会挂起，接入方式默认 `nginx`、证书策略默认 `auto`
（HTTP-01 自动签发，邮箱缺省 `admin@主域`）。仅需 HTTP 时加 `--tls off`。

安装成功后结尾会打印控制台地址、用户名与初始密码；若错过输出，在服务器运行
`sudo /opt/ddnsto/bin/ddnsto-account` 查看，或用 `sudo /opt/ddnsto/bin/ddnsto-reset-password` 重置，
详见[管理员账号查看与密码重置](#管理员账号查看与密码重置)。

对外地址 `--external-url`（别名 `--api`）未显式提供、且由安装器自动推导时，按“接入模式 + 证书状态/签发计划”收敛，保证打印的地址当前就能打开：

- `nginx` 且证书已就位或本次将自动签发：`https://主域名`；若签发最终失败，会回退为 `http://主域名` 并以非零退出码结束，避免生成连不上的 `wss://`；
- `--tls off`、纯 IP：`http://主域名` / `http://IP`；
- `acme` / `lb`：`https://主域名`（分别由内置 ACME、前置 LB 终止 TLS）；
- 其余模式纯 IP 为 `http://IP:8080`；内网直连也可显式填 `http://IP:8080`。

> 手动输入或命令行显式传入的 `--external-url` 会被原样尊重，证书失败时只告警、不自动改写；只有“回车采用默认值/非交互自动值”会随证书结果在 `http/https` 间收敛并回写 `.env`。

若填入的地址语法非法，或在公网主域下是无法解析的无点短令牌（例如误粘贴的 `cfut_xxxx`），交互时会要求重填、
非交互时回退到上述自动地址并告警，不会把错误地址写入 `.env` 与控制台设置。
nginx/证书与本机健康检查通过后，脚本才用初始管理员登录并把最终主域名/对外地址写入控制台「系统设置」，
之后控制台生成的 Windows / Linux / Docker Compose 接入命令与 `.env`、`.yaml` 文件均跟随该地址。

### 外网接入方式 `--ingress`

全新机器“装完域名打不开”通常不是网关问题（网关本机 `/api/health` 为 200），而是 80/443 接入层或前置
负载均衡回源未配置。安装器提供四种模式：

| 模式 | 适用场景 | 安装器动作 |
|---|---|---|
| `nginx`（首装默认） | 域名直连本机，或前置 LB/CDN 回源本机 80 | 低内存机自动创建 swap；安装 nginx 并渲染 `/etc/nginx/conf.d/ddnsto.conf`；域名模式自动签发证书、配置 80/443 与跳转，放行 firewalld、处理 SELinux |
| `lb` | 火山 ALB/SLB、Cloudflare、宝塔等前置代理，直接回源网关端口 | 不装 nginx，输出回源端口/健康检查/Host/WebSocket/安全组清单 |
| `acme` | 域名 A 记录直连本机、无前置代理，用内置 Let's Encrypt | 网关监听 80/443 自动签发（仅主域/www/已映射子域，**不含泛域名**） |
| `none` | 已有 nginx/面板/自行处理 | 仅运行网关，打印手动要点 |

前置负载均衡/CDN（边缘 HTTPS、HTTP 回源）示例——对外仍是 `https://域名`，源站按 LB 清单回源：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --external-url https://example.com --ingress lb
```

#### 防火墙与云安全组端口

网关只监听 TCP，**Agent 全部为出站连接、不需要任何入站端口**。需要在「云厂商安全组」和
「本机防火墙（firewalld/ufw）」两层同时放行下表中实际用到的端口：

| 端口 / 范围 | 协议 | 是否对公网开放 | 用途 |
|---|---|---|---|
| `80` | TCP | 必需 | HTTP 入口、ACME HTTP-01 证书校验，并 301 跳转到 HTTPS |
| `443` | TCP | 启用 HTTPS 时必需 | 控制台/API、Agent `wss://` 接入、各 HTTP 映射子域 |
| `8080` | TCP | 按需 | 网关原生监听端口。`nginx`/LB 在本机回源时**无需**对公网开放（建议安装时加 `--listen 127.0.0.1:8080`）；仅 `--ingress none/acme` 直连或 Agent 用 `http://IP:8080` 接入时才放行 |
| `20000-20050` | TCP | 使用 TCP/RDP 映射时 | 四层映射**自动分配**的公网端口池（`TCP_PORT_MIN`/`TCP_PORT_MAX`，默认 20000–20050） |
| `3389` 等自定义端口 | TCP | 按映射逐个放行 | 创建 TCP/RDP/SSH 映射时手动指定的公网端口（可落在自动端口段之外），控制台每条映射显示的「公网端口」都要放行 |

> - RDP/TCP 的自定义子域名只改变展示/连接主机名，**不改变端口**：实际连接地址仍是
>   `子域:公网端口`（例如 `office.example.com:3389`），因此配好 DNS 后仍需放行对应 TCP 端口。
> - 云安全组无法由安装器代配；本机 `firewalld` 在 `nginx` 模式下会自动放行 `80/443`，
>   TCP 映射端口请按实际分配放行。`ufw` 默认不随安装器修改。
> - 请保留你自己运维服务器用的 SSH 端口（通常 `22`），避免改安全组时把自己锁在外面。

firewalld（CentOS/RHEL/Rocky 等）示例：

```bash
sudo firewall-cmd --permanent --add-service=http --add-service=https
sudo firewall-cmd --permanent --add-port=20000-20050/tcp   # TCP 自动端口池
sudo firewall-cmd --permanent --add-port=3389/tcp         # 按实际自定义映射端口增删
sudo firewall-cmd --reload
```

ufw（Debian/Ubuntu）示例：

```bash
sudo ufw allow 80,443/tcp
sudo ufw allow 20000:20050/tcp
sudo ufw allow 3389/tcp        # 按实际自定义映射端口增删
sudo ufw reload
```

调整 TCP 自动端口池范围（默认 51 个端口）：binary/systemd 部署编辑 `/opt/ddnsto/.env`
的 `TCP_PORT_MIN` / `TCP_PORT_MAX` 后执行 `sudo systemctl restart ddnsto-gateway`；
Docker 部署在 `compose.yaml` 的 `environment` 中设置同名变量后 `docker compose up -d`。
已手动指定的映射端口不受端口池范围限制，但仍需本机监听空闲且防火墙/安全组放行。

#### 域名解析（A / 泛解析）与换域名

证书签发和外网访问都要求域名先指向本机。安装器内置零依赖工具
`/opt/ddnsto/bin/ddnsto-dns`（安装时自动下载，仅需 `python3`）：

- **提供了 Cloudflare 或阿里云云解析 DNS 凭据**（`--cf-token` / `CF_Token`，或 `--ali-key-id` / `--ali-key-secret` / `Ali_Key` / `Ali_Secret`，或本机此前 DNS-01 已保存凭据），
  且接入方式是本机直连（`nginx` / `acme` / `none`）时，安装器会在签发证书前幂等创建/对齐：
  - `example.com` 的 A 记录；
  - `*.example.com` 的 A 记录（泛解析，覆盖各 Web 前缀与 TCP 子域别名）。

  云主机网卡通常是 VPC 内网地址，公网 IP 默认经外部回显服务自动探测；NAT/多线路或前置
  LB/CDN 时可用 `--public-ip <接入IP>` 显式指定。
  阿里云建议创建专用 RAM 用户并授予 `AliyunDNSFullAccess`（或云解析 DNS 解析记录的查询/新增/修改权限），不要使用主账号 AccessKey。
- **没有 DNS API 凭据**（域名在其他 DNS 商，或不想授权 API）时安装不会失败，结尾会打印
  精确的手动记录清单；也可随时用下面的命令查看：

```bash
# 查看应添加的两条 A 记录（IP 默认自动探测，可用 --ip 指定）
sudo /opt/ddnsto/bin/ddnsto-dns plan -d example.com

# 通过公共 DoH 校验根域/随机泛子域是否已生效（绕过本机 hosts 与内网 DNS 视图）
/opt/ddnsto/bin/ddnsto-dns check -d example.com

# Cloudflare：有 Token 时一键同步（DNS only 灰云）；Token 需该 Zone 的 DNS Edit 权限
sudo /opt/ddnsto/bin/ddnsto-dns sync --provider cloudflare -d example.com --token '<CF_API_Token>'

# 阿里云云解析：有 AccessKey 时一键同步（@ 与 * 两条 A 记录）
sudo /opt/ddnsto/bin/ddnsto-dns sync --provider aliyun -d example.com \
  --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'

# 单独校验凭据是否有效、是否能访问该域名所在 Zone/云解析域名（仅需 python3）
/opt/ddnsto/bin/ddnsto-dns verify --provider cloudflare -d example.com --token '<CF_API_Token>'
/opt/ddnsto/bin/ddnsto-dns verify --provider aliyun -d example.com \
  --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'
```

> **必须灰云（DNS only）的场景。** RDP/SSH 等四层 TCP 映射走 `子域:端口` 直连，Cloudflare
> 橙云代理只代理 HTTP/HTTPS，会让非 HTTP 端口连不通。已存在的橙云记录默认**不覆盖**，避免破坏
> 前置 CDN/LB；确认要改为直连灰云时加 `--unproxy`。`--ingress lb` 模式同样不自动写源站 A，
> 解析应指向你的负载均衡/CDN 接入地址。

**换一个新域名**（例如从 `a.example.com` 切到 `b.example.net`）：

```bash
# 1) 新域名解析：有 Cloudflare Token 或阿里云 AccessKey 直接同步（自动匹配对应 Zone/云解析域名）
sudo /opt/ddnsto/bin/ddnsto-dns sync --provider cloudflare -d b.example.net --token '<CF_API_Token>'
sudo /opt/ddnsto/bin/ddnsto-dns sync --provider aliyun -d b.example.net \
  --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'
#    没有凭据：按 plan 输出到 DNS 商手动添加，再 check 确认生效。

# 2) 用新域名幂等重跑安装器（会更新主域/对外地址并按新域名收敛证书）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh \
  | sudo CF_Token='<CF_API_Token>' bash -s -- --domain b.example.net --ingress nginx --tls on

# 阿里云示例：
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh \
  | sudo Ali_Key='<AccessKey ID>' Ali_Secret='<AccessKey Secret>' bash -s -- \
      --domain b.example.net --ingress nginx --tls on
```

若主域是在控制台「系统设置」里改的（未重跑安装器），DNS 需手动执行第 1 步；证书由
`ddnsto-cert-reconcile` 按新前缀自动补签，或手动运行
`sudo /opt/ddnsto/bin/ddnsto-cert-reconcile.sh`。

成功使用的 Cloudflare Token 会另存一份到 `/root/.config/ddnsto/cf_token`，与
`/root/.acme.sh` 的 `SAVED_CF_Token` 一样仅供本机续期和换域名复用；删除该文件即可清除。
阿里云 AccessKey 会另存到 `/root/.config/ddnsto/ali_key_id` 与 `ali_key_secret`（仅 root 可读），
并与 acme.sh 的 `SAVED_Ali_Key` / `SAVED_Ali_Secret` 配合用于自动续期；删除这两个文件即可清除。
本机最近一次成功同步使用的服务商记录在 `/root/.config/ddnsto/dns_provider`；同时保存了两家凭据时，
可用 `--dns-provider cloudflare|aliyun` 明确指定（安装器与 `ddnsto-dns` 均支持）。
设置 `DDNSTO_SKIP_DNS=1` 或加 `--no-dns` 可完全跳过自动 DNS 写入与结尾提示。

#### 自动 HTTPS（默认）

域名已解析且 80 可达时，`nginx` 模式默认通过 [acme.sh](https://acme.sh) 以 HTTP-01 申请
`example.com` 与 `www.example.com`，安装到 `/etc/nginx/certs/example.com/`，并自动配置：
80 保留 `/.well-known/acme-challenge/` 续期校验路径、其余请求 301 到 443，443 全量反代网关。
acme.sh 的定时任务会自动续期并 `reload nginx`。

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --ingress nginx --tls on --acme-email admin@example.com
```

#### 泛域证书（DNS-01：Cloudflare / 阿里云云解析）

设备访问使用 `*.example.com` 子域，而 HTTP-01 不能签发通配符证书。提供 Cloudflare 或阿里云云解析 DNS API 凭据后改用 DNS-01，
一张证书覆盖 `example.com` 与 `*.example.com`（泛域已包含 `www` 等所有一级子域），并为设备泛域子域开启 443。
注意：DNS-01 订单**不能**再把 `www.example.com` 作为独立域名与 `*.example.com` 一起提交，否则 Let's Encrypt
返回 `400 ... redundant with a wildcard domain`；根域 `example.com` 不在泛域范围内，仍需单独包含。

```bash
# Cloudflare 自动化：API Token（建议仅授予该 Zone 的 DNS Edit 权限）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --ingress nginx --tls on --cf-token '<CF_API_Token>' [--cf-account-id '<AccountID>']

# Cloudflare Global API Key 方式：
#   --cf-key '<KEY>' --cf-email '<CF登录邮箱>'

# 阿里云云解析自动化：AccessKey ID + Secret（建议专用 RAM 用户，授予 AliyunDNSFullAccess）
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --ingress nginx --tls on \
  --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'
```

更谨慎地避免凭据进入 shell 历史，可先下载再以环境变量运行（凭据仅保存在本机
`/root/.acme.sh` 与 `/root/.config/ddnsto` 供续期，不会写入 `/opt/ddnsto/.env`、数据目录或发布包）：

```bash
# Cloudflare
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh -o /tmp/server-install.sh
sudo CF_Token='<CF_API_Token>' bash /tmp/server-install.sh --domain example.com --ingress nginx --tls on

# 阿里云云解析（环境变量名 Ali_Key / Ali_Secret，与 acme.sh dns_ali 一致）
sudo Ali_Key='<AccessKey ID>' Ali_Secret='<AccessKey Secret>' \
  bash /tmp/server-install.sh --domain example.com --ingress nginx --tls on
```

未取得泛域证书时，设备子域 `*.example.com` 仍走 80 全量反代（不会强制跳转到证书名称不匹配的 443），
主域控制台与 API 正常使用 HTTPS。

#### 控制台新增前缀后自动签发（HTTP-01）

没有 DNS-01 泛域证书时，`nginx` 模式会安装 `ddnsto-cert-reconcile.timer`（开机后约 90 秒首次运行，
之后每 2 分钟一次）。它读取 `data/app.json` 中已启用的域名型映射前缀，发现当前证书缺少对应 SAN 时，
自动用 HTTP-01 重签一张包含 **根域 + `www` + 全部前缀** 的证书并 `reload nginx`，无需手动操作：

- 前提：`*.example.com` 泛解析（或至少每个前缀的 A 记录）指向本机，且公网 80 的 ACME 校验路径可达。
- 证书文件缺失（例如首次 DNS-01 签发失败）或当前证书缺少对应 SAN 时都会尝试补签，不会因文件缺失直接退出。
- 新增前缀后最多等待一个周期；想立即生效可幂等重跑安装器，或手动执行
  `sudo /opt/ddnsto/bin/ddnsto-cert-reconcile.sh`，日志用
  `journalctl -u ddnsto-cert-reconcile` 查看。
- 已签发 DNS-01 泛域证书（SAN 含 `*.example.com`）时该任务直接跳过；通过 `--tls-cert/--tls-key`
  指定的外部证书也不会被接管。
- 四层映射（TCP/RDP/SSH/VNC）不使用域名前缀，不参与证书签发。

> **外网域名返回 502/503？先核对内网地址协议。** 网关到 Agent 再到目标服务这一段使用你在
> 「内网地址」里选择的协议：目标端口若是明文 HTTP（例如 `http://<内网IP>:<端口>`），协议却选成
> HTTPS，会在 TLS 握手阶段快速失败并由网关返回 502。可在内网机器用
> `curl -I http://<host>:<port>` 与 `curl -kI https://<host>:<port>` 对比确认后，在控制台编辑该映射。
> 注意：浏览器到公网域名的 HTTPS 与 Agent 回源到内网的 HTTP 是两段独立连接，内网用 HTTP 不影响外网以 HTTPS 访问。

> **填写了 Cloudflare Token 或阿里云 AccessKey 却一直失败？** 凭据不会写入 `/opt/ddnsto/.env` 或控制台数据库；
> 只有 DNS-01 流程真正走通后，acme.sh 才会把它保存到 `/root/.acme.sh`（`SAVED_CF_Token` 或 `SAVED_Ali_Key`/`SAVED_Ali_Secret`）用于自动续期。
> 安装器会在交互输入凭据后立即调用对应服务商校验（可重试 3 次），并在同步阶段识别凭据无效：
> Cloudflare（`401 / Invalid API Token / code=9109`）或阿里云（`InvalidAccessKeyId.* / SignatureDoesNotMatch`）明确无效时，
> `ddnsto-dns` 返回退出码 `6`，只清理与本机保存值一致的失效凭据（Cloudflare：`/root/.config/ddnsto/cf_token` 与 acme.sh 保存项；
> 阿里云：`/root/.config/ddnsto/ali_key_id`、`ali_key_secret` 与 acme.sh 的 `SAVED_Ali_Key`/`SAVED_Ali_Secret`），
> 不再继续拿旧凭据反复重试 DNS 与证书；此时重新创建有效凭据（Cloudflare：该 Zone 的 Zone:Read + DNS:Edit；
> 阿里云：RAM 用户需云解析 DNS 解析记录读写权限，并确认系统时间准确）后重跑安装器即可。
> 若上次证书仍未签发，重跑（升级）时仍会弹出交互提问补录凭据；也可用上面的环境变量或对应命令行参数显式传入。

> **证书补签成功后，控制台/Agent 命令仍是 `ws://`？** 网关以控制台「系统设置」里的对外地址
> （`data/app.json` 的 `external_url`）为权威，`.env` 中的 `EXTERNAL_URL` 仅作安装记录、网关运行时不读取。
> 自动管理模式（`DDNSTO_URL_AUTO=1` 且本次未手动传 `--external-url`）下重跑安装器，会在证书就绪后停启一次
> 网关并把该设置对齐为最终的 `https://`，Agent 命令随之变为 `wss://`；若该地址由你在控制台手动维护，
> 安装器只提示、不覆盖，可在「系统设置」手动保存，或加 `--external-url https://<主域>` 显式重跑。

#### 手动证书 / 仅 HTTP

```bash
# 已有证书：参数指定，或放到 /etc/nginx/certs/example.com/{fullchain.pem,key.pem} 后重跑
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --ingress nginx \
  --tls-cert /path/fullchain.pem --tls-key /path/key.pem

# 明确只配置 HTTP(80)，不自动申请证书，也不因缺少证书返回失败
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --domain example.com --ingress nginx --tls off
```

> 接入模式会记录在 `.env` 的 `DDNSTO_INGRESS`。升级/覆盖安装且未显式传 `--ingress` 时沿用上次模式；
> 旧版本没有该记录时保守取 `none`，不会抢占或改动既有 nginx，需要收敛反代可显式加 `--ingress nginx`（幂等）。
> 覆盖升级时 `--tls auto` **不会主动发起新的外部签发**（仅复用已有证书）；需要在升级/修复时签发请显式 `--tls on`。
> nginx 配置为**全量反代**（控制台也由网关输出），并保留前置 LB 的 `X-Forwarded-Proto`。证书就绪后
> **主域/www 的 80 会 301 到 443；泛域在没有泛域证书时不跳转**，避免设备 HTTP 隧道被强跳到名称不匹配的 443。
> 若前置 LB/CDN 已在边缘终止 HTTPS 并以 HTTP 回源，请使用 `--ingress lb`，不要在源站再开强制跳转，以免重定向循环。
>
> **云防火墙/安全组**：阿里云/腾讯云**轻量应用服务器**除机内 firewalld 外，还有一层控制台防火墙，
> 需在云控制台放行入方向 TCP `80` 与 `443`；网关 `8080` 仅需本机 nginx 回源，
> 无需对公网开放。`443 connection refused` 多为证书未签发/未监听，`8080 timeout` 多为云防火墙未放行。
> 小内存机型（如 1GB 以下）安装 nginx 时可能被 OOM Kill，脚本会自动创建 1GB swap（可用 `--swap-mb` 调整或 `--no-swap` 关闭）。

- 二进制模式（默认）：网关 `/opt/ddnsto/gateway`、控制台 `/opt/ddnsto/console`、
  配置 `/opt/ddnsto/.env`（600）、systemd 服务 `ddnsto-gateway`；
- 首次安装若不指定 `--password`，会随机生成管理员密码并在结尾通过 `ddnsto-account` 显示；密码经 PBKDF2-HMAC-SHA256 加盐哈希存入 `data/auth.json`；
- 升级直接重跑，旧二进制/控制台自动备份到 `/opt/ddnsto/backup-时间戳/`，`data/` 与 `.env` 保留；
- Docker 模式：

```bash
curl -fsSL https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/server-install.sh | sudo bash -s -- \
  --method docker --domain example.com \
  --image 192.168.10.17:15000/ddnsto-gateway:latest
```

安装后脚本会重试本机 `/api/health`；`nginx` 模式在证书就绪后经 `https://127.0.0.1`（本机回环忽略证书名）
带域名 Host 校验，否则经 80 校验。退出码约定：

- `0`：安装与接入层检查通过（或显式 `--tls off` 的纯 HTTP 模式）；
- `1`：网关本机健康检查失败，或 nginx 安装 / `nginx -t` / 反代健康检查失败；
- `2`：nginx 与 HTTP 可用，但 HTTPS 证书自动签发失败（对外地址已收敛为 `http://主域`，避免生成不可用的 `wss://`）。

失败时结尾会打印可复制的幂等重跑命令（已带 `--tls on`，升级/修复场景也会强制重试签发）；修好 DNS 解析、
80/443 安全组或 Cloudflare / 阿里云 DNS API 凭据后直接重跑即可，程序、`data/` 与 `.env` 均保留。`lb/acme/none` 模式分别输出回源清单、
内置证书说明或手动反代/安全组要点。

HTTP-01 校验回连为 `403` 时，通常是严格 umask 导致 `/var/www` 校验目录不可被 nginx 读取，新版会自动把
webroot 目录修正为 `755`；手动修复可执行：

```bash
chmod 755 /var/www /var/www/acme /var/www/acme/.well-known /var/www/acme/.well-known/acme-challenge
```

### 管理员账号查看与密码重置

密码只在**首次初始化**时由 `.env` 的 `CONSOLE_PASSWORD` 引导生成，之后以 `data/auth.json` 中的哈希为准；在控制台修改密码后，`.env` 不会同步更新，因此直接 `cat .env` 看到的可能是已失效的旧引导密码。

```bash
# 查看控制台地址/用户名，并离线核对 .env 初始密码是否仍可登录（不调用登录接口、不触发失败锁定）
sudo /opt/ddnsto/bin/ddnsto-account

# 重置密码：可交互式输入，也可直接带新密码（至少 8 位）。
# 会备份旧 auth.json、清空全部登录会话并重启网关；二进制(systemd) 与 Docker 模式均适用。
sudo /opt/ddnsto/bin/ddnsto-reset-password
sudo /opt/ddnsto/bin/ddnsto-reset-password '你的新密码'
```

确认尚未在控制台改密时，也可直接查看首装引导密码：

```bash
sudo grep -E '^CONSOLE_(USER|PASSWORD)=' /opt/ddnsto/.env
```

> 全新安装（删除/清空 `/opt/ddnsto` 或重装系统）会重新生成随机密码，并清空 `data/` 下的映射与设备；
> 覆盖升级、保留 `/opt/ddnsto` 时账号、映射与设备均不变。需要固定首装密码，可在安装命令追加
> `-p '你的密码'`（仅首次初始化生效）。

## 3. 产物与校验

发布目录（下载源根路径）建议结构：

```
/install/
├── install.sh                # 统一入口（Linux）：菜单选服务端/客户端
├── install.ps1               # 统一入口（Windows）：客户端 + 服务端部署指引
├── agent-install.sh
├── agent-install.ps1
├── server-install.sh
├── ddnsto-agent-linux-amd64
├── ddnsto-agent-linux-arm64
├── ddnsto-agent-windows-amd64.exe
├── ddnsto-agent-windows-arm64.exe
├── ddnsto-gateway-linux-amd64
├── console-index.html
├── ddnsto-dns                  # 可选：DNS 自检 / Cloudflare 与阿里云云解析 A·泛解析同步（安装器自动下载）
├── nginx-ddnsto.conf.example
└── binaries/<version>/...      # 带版本归档
```

每个二进制可附带同名 `.sha256`，脚本下载后自动校验。

## 4. 常用参数

| 脚本 | 参数 | 说明 |
|---|---|---|
| agent | `--server` / `-s` | 网关 API/WS 地址；无默认值，缺失且可交互时询问 |
| agent | `--token` / `-t` | 设备令牌，首次必填（升级可沿用本机配置） |
| agent | `--name` / `-n` | 设备名，默认主机名 |
| agent | `--method` / `-m` | `auto` / `binary` / `docker` |
| agent | `--image` | Docker 镜像，默认 `jingxiang2.gd.ddnsto.com/ddnsto-agent:latest` |
| server | `--domain` / `-d` | 主域名，首次必填（可交互补填） |
| server | `--external-url` / `--api` | 对外 API / Agent 接入基址；自动值按 `--ingress` 与证书状态/签发结果在 `https/http` 间收敛（首装域名 nginx 默认计划 HTTPS，签发失败降级 HTTP 并非零退出）；手动指定值原样保留；非法/疑似误粘贴值会要求重填或回退 |
| server | `--listen` / `-l` | 监听地址，默认 `0.0.0.0:8080`；仅本机 nginx 反代且 LB 不直连端口时可用 `127.0.0.1:8080` |
| server | `--ingress` | 外网接入：`nginx`（首装默认）/ `lb` / `acme` / `none`；升级默认沿用 `.env` 的 `DDNSTO_INGRESS`，无记录为 `none`；`--acme` 为快捷方式 |
| server | `--tls` | 证书策略：`auto`（首装默认，升级不主动新签）/ `on`（强制自动签发）/ `off`（仅 HTTP）/ `manual`；`--https`、`--no-tls` 为快捷方式 |
| server | `--tls-cert` / `--tls-key` | 手动 PEM 证书与私钥（也可放到 `/etc/nginx/certs/<域名>/`），提供后跳过自动签发 |
| server | `--cf-token` / `--cf-account-id` | Cloudflare API Token（可选 Account ID），以 DNS-01 签发含 `*.主域` 的证书；本机直连时还会自动添加根域/泛解析 A 记录；等价环境变量 `CF_Token` / `CF_Account_ID` |
| server | `--cf-key` / `--cf-email` | Cloudflare Global API Key 与账户邮箱（或 `CF_Key` / `CF_Email`），与 Token 二选一 |
| server | `--ali-key-id` / `--ali-key-secret` | 阿里云云解析 AccessKey ID/Secret，以 DNS-01 签发含 `*.主域` 的证书；本机直连时还会自动添加根域/泛解析 A 记录；等价环境变量 `Ali_Key` / `Ali_Secret`（也兼容 `ALIYUN_ACCESS_KEY_ID` / `ALIYUN_ACCESS_KEY_SECRET`） |
| server | `--dns-provider` | DNS 服务商：`auto`（默认，优先沿用本机上次成功选择）/ `cloudflare` / `aliyun`；同时保存两家凭据时用于明确指定 |
| server | `--public-ip` | DNS A 记录指向的公网 IPv4（默认自动探测；前置 LB/CDN 时指向接入地址）；等价 `PUBLIC_IP` |
| server | `--no-dns` | 跳过 DNS A/泛解析自动写入与结尾 DNS 提示；等价 `DDNSTO_SKIP_DNS=1` |
| server | `--acme-email` | 证书通知邮箱（nginx 自动签发与内置 `acme` 模式共用），缺省 `admin@主域名` |
| server | `--swap-mb` / `--no-swap` | 低内存机自动创建的 swap 大小（默认 1024MB）/ 关闭自动 swap |
| server | `--password` / `-p` | 初始管理员密码（不传随机生成，仅首次） |
| server | `--method` / `-m` | `binary` / `docker` |

也可用环境变量：`DDNSTO_SERVER`、`DDNSTO_TOKEN`、`DDNSTO_NAME`、`DDNSTO_AGENT_IMAGE`、
`DDNSTO_DOWNLOAD_BASE`、`MAIN_DOMAIN`、`EXTERNAL_URL`、`DDNSTO_INGRESS`、`DDNSTO_TLS`、
`CF_Token` / `CF_Account_ID`（或 `CF_Key` / `CF_Email`）、`Ali_Key` / `Ali_Secret`、`DDNSTO_DNS_PROVIDER`、`PUBLIC_IP`、`DDNSTO_SKIP_DNS`、
`TCP_PORT_MIN` / `TCP_PORT_MAX`、
`DDNSTO_SWAP_MB`、`DDNSTO_NO_SWAP`、
`ACME_EMAIL`、`DDNSTO_GITEE_REPO`、`DDNSTO_VERSION` 等。Cloudflare / 阿里云凭据只用于本机 DNS 解析、签发与续期，不会写入 `.env` 或发布产物。
