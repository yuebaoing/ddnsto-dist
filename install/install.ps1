<#
.SYNOPSIS
  DDNSTO 统一安装入口（Windows）。运行后选择安装客户端 Agent，或查看服务端部署方式。

.DESCRIPTION
  客户端连接参数可通过 -Server/-Token/-Name 传入，也可使用环境变量
  DDNSTO_SERVER / DDNSTO_TOKEN / DDNSTO_NAME；未提供且可交互时会逐项询问。
  安装会注册为开机启动的计划任务，需以管理员身份运行。

  Windows 不提供网关服务端原生二进制；选择“服务端”时会给出 Linux / WSL2 /
  Docker 的对应部署命令，避免下载不存在的产物。

.EXAMPLE
  # 管理员 PowerShell：一条命令，进入后按菜单选择
  irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/install.ps1 | iex

.EXAMPLE
  .\install.ps1 -Role Agent -Server https://你的域名 -Token <设备令牌> -Name 办公PC

.EXAMPLE
  .\install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
  [ValidateSet('', 'Agent', 'Server')]
  [string]$Role = '',
  [string]$Base = 'https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6',
  [string]$Server = $(if ($env:DDNSTO_SERVER) { $env:DDNSTO_SERVER } else { '' }),
  [string]$Token  = $(if ($env:DDNSTO_TOKEN)  { $env:DDNSTO_TOKEN }  else { '' }),
  [string]$Name   = $(if ($env:DDNSTO_NAME)   { $env:DDNSTO_NAME }   else { $env:COMPUTERNAME }),
  [string]$Platform = 'windows',
  [string]$Version = 'v1.2.6',
  [switch]$Uninstall,
  [switch]$Purge
)

$ErrorActionPreference = 'Stop'

function Write-Step($m) { Write-Host "[ddnsto] $m" -ForegroundColor Cyan }
function Write-Ok($m)   { Write-Host "[成功] $m" -ForegroundColor Green }
function Write-Tip($m) { Write-Host "[提示] $m" -ForegroundColor Yellow }
function Die($m)       { Write-Host "[错误] $m" -ForegroundColor Red; exit 1 }

if (-not $Role -and $env:DDNSTO_ROLE) { $Role = [string]$env:DDNSTO_ROLE }

if (-not $Role) {
  $interactive = $false
  try { $interactive = [Environment]::UserInteractive -and (-not $env:DDNSTO_NONINTERACTIVE) } catch { }
  if (-not $interactive) {
    Die "当前无法交互选择，请用 -Role Agent（或 Server）显式指定。`n示例: .\install.ps1 -Role Agent -Server https://你的域名 -Token <设备令牌>"
  }

  Write-Host ""
  Write-Host "================================================================"
  Write-Host " DDNSTO 一键安装"
  Write-Host "----------------------------------------------------------------"
  Write-Host "   1) 客户端  Agent（本机 Windows，注册开机计划任务）"
  Write-Host "   2) 服务端  网关 + 控制台（需 Linux VPS / WSL2 / Docker）"
  Write-Host "================================================================"

  $done = $false
  while (-not $done) {
    $choice = Read-Host "请选择 [1/2]"
    switch -Regex ($choice) {
      '^(1|a|agent|client|客户端)$' { $Role = 'Agent'; $done = $true }
      '^(2|s|server|服务端)$'       { $Role = 'Server'; $done = $true }
      default { Write-Host "无效选择，请输入 1 或 2。" -ForegroundColor Yellow }
    }
  }
}

if ($Role -eq 'Server') {
  Write-Host ""
  Write-Tip "Windows 不提供网关服务端原生二进制；请在 Linux VPS、WSL2 或可访问镜像的 Docker 主机上部署。"
  Write-Host "在 Linux / WSL2 终端执行（进入后选 1 服务端，也可直接带参数）：" -ForegroundColor Cyan
  Write-Host "  curl -fsSL $Base/install.sh | sudo bash -s -- server --domain example.com"
  Write-Host ""
  Write-Host "Docker Compose、nginx 反代与泛域名证书说明见 install/README.md 与 deploy/gateway-docker/。"
  return
}

# ---- Agent：管理员校验 ----
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Die "安装客户端需要管理员权限：请右键“以管理员身份运行” PowerShell 后重试。"
}

$url = "$Base/agent-install.ps1"
$tmp = Join-Path $env:TEMP ("ddnsto-agent-install-{0}.ps1" -f ([guid]::NewGuid().ToString('N').Substring(0, 8)))

Write-Step "下载客户端安装程序: $url"
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 120
} catch {
  Die "下载失败：$($_.Exception.Message)`n可手动下载 $url 后执行。"
}

# 可选 SHA256 校验（优先旁车 .sha256，其次 SHA256SUMS.txt）
$expected = ''
try {
  $sumTmp = "$tmp.sha256"
  Invoke-WebRequest -Uri "$url.sha256" -OutFile $sumTmp -UseBasicParsing -TimeoutSec 30
  $expected = ((Get-Content $sumTmp -TotalCount 1) -split '\s+')[0].Trim().ToLower()
  Remove-Item $sumTmp -Force -ErrorAction SilentlyContinue
} catch {
  try {
    $sumsTmp = "$tmp.sums.txt"
    Invoke-WebRequest -Uri "$($Base.TrimEnd('/'))/SHA256SUMS.txt" -OutFile $sumsTmp -UseBasicParsing -TimeoutSec 30
    $leaf = Split-Path $url -Leaf
    $line = Get-Content $sumsTmp | Where-Object { $_ -match "\s+$([regex]::Escape($leaf))$" } | Select-Object -First 1
    if ($line) { $expected = ($line -split '\s+')[0].Trim().ToLower() }
    Remove-Item $sumsTmp -Force -ErrorAction SilentlyContinue
  } catch { }
}
if ($expected) {
  $actual = (Get-FileHash $tmp -Algorithm SHA256).Hash.ToLower()
  if ($expected -ne $actual) {
    Die "SHA256 校验失败：期望 $expected，实际 $actual。"
  }
  Write-Ok "校验通过: agent-install.ps1"
} else {
  Write-Tip "未获取到 agent-install.ps1.sha256 / SHA256SUMS.txt，跳过校验。"
}

# 仅转发子脚本声明的参数；未显式提供的项由子脚本自行询问或读环境变量。
$fwd = @{}
foreach ($name in 'Base', 'Server', 'Token', 'Name', 'Platform', 'Version') {
  $value = Get-Variable -Name $name -ValueOnly
  if ($value) { $fwd[$name] = $value }
}
if ($Uninstall) { $fwd['Uninstall'] = $true }
if ($Purge)     { $fwd['Purge'] = $true }

try {
  & $tmp @fwd
} finally {
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}
