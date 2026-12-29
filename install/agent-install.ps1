<#
.SYNOPSIS
  DDNSTO Agent 一键安装（Windows x64 / ARM64），注册为开机启动的计划任务。

.DESCRIPTION
  令牌写入 ProgramData 下仅 SYSTEM/管理员可读的配置文件，计划任务通过 wrapper 读取，
  避免令牌出现在任务命令行中。需以管理员身份运行。

.EXAMPLE
  # 管理员 PowerShell：
  .\agent-install.ps1 -Server wss://你的网关域名 -Token <设备令牌> -Name 办公PC

.EXAMPLE
  $env:DDNSTO_TOKEN='<设备令牌>'; irm https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6/agent-install.ps1 | iex

.EXAMPLE
  .\agent-install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
  [string]$Server = $(if ($env:DDNSTO_SERVER) { $env:DDNSTO_SERVER } else { '' }),
  [string]$Token  = $(if ($env:DDNSTO_TOKEN)  { $env:DDNSTO_TOKEN }  else { '' }),
  [string]$Name   = $(if ($env:DDNSTO_NAME)   { $env:DDNSTO_NAME }   else { $env:COMPUTERNAME }),
  [string]$Platform = 'windows',
  [string]$Base   = 'https://gitee.com/yeubao/ddnsto-dist/releases/download/v1.2.6',
  [string]$Version = 'v1.2.6',
  [switch]$Uninstall,
  [switch]$Purge
)

$ErrorActionPreference = 'Stop'
$TaskName = 'DDNSTO-Agent'
$InstallDir = Join-Path $env:ProgramFiles 'ddnsto'
$DataDir    = Join-Path $env:ProgramData 'ddnsto'
$ExePath    = Join-Path $InstallDir 'ddnsto-agent.exe'
$EnvPath    = Join-Path $DataDir 'agent.env.ps1'
$WrapperPath = Join-Path $DataDir 'run-agent.ps1'

function Write-Step($m) { Write-Host "[ddnsto] $m" -ForegroundColor Cyan }
function Write-Ok($m)   { Write-Host "[成功] $m" -ForegroundColor Green }
function Die($m)        { Write-Host "[错误] $m" -ForegroundColor Red; exit 1 }

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $p = New-Object Security.Principal.WindowsPrincipal($id)
  return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
  Die "请以管理员身份运行 PowerShell 后重试（右键“以管理员身份运行”）。"
}

if ($Uninstall) {
  Write-Step "停止并删除计划任务 $TaskName ..."
  schtasks /End /TN $TaskName 2>$null | Out-Null
  schtasks /Delete /TN $TaskName /F 2>$null | Out-Null
  if (Test-Path $ExePath) { Remove-Item $ExePath -Force }
  Write-Ok "已删除程序与开机任务。"
  if ($Purge -and (Test-Path $DataDir)) {
    Remove-Item $DataDir -Recurse -Force
    Write-Ok "已删除配置目录 $DataDir。"
  } else {
    Write-Host "配置保留在 $EnvPath；加 -Purge 可一并删除。"
  }
  exit 0
}

# 把粘贴的网关 API 地址规范化为 ws(s)://host[:port]（自动去除路径）。
function ConvertTo-WsUrl([string]$Raw) {
  if ($null -eq $Raw) { $Raw = '' }
  $u = $Raw.Trim().TrimEnd('/')
  if (-not $u) { return '' }
  if ($u -notmatch '^[a-z][a-z0-9+.-]*://') {
    $isLocal = ($u -match '^(\d{1,3}\.){3}\d{1,3}') -or ($u -like 'localhost*') -or $u.StartsWith('[')
    $u = ($(if ($isLocal) { 'ws://' } else { 'wss://' })) + $u
  }
  try {
    $uri = [Uri]$u
    $wsScheme = switch ($uri.Scheme) {
      'https' { 'wss' }
      'http'  { 'ws' }
      default { $uri.Scheme }
    }
    return "${wsScheme}://$($uri.Authority)"
  } catch {
    return $u
  }
}

# 已安装过时，从受保护的旧配置补全未显式传入的 Server/Token。
if (Test-Path $EnvPath) {
  . $EnvPath
  if (-not $Token -and $env:DDNSTO_TOKEN) { $Token = $env:DDNSTO_TOKEN }
  if (-not $Server -and $env:DDNSTO_SERVER) { $Server = $env:DDNSTO_SERVER }
}

$interactive = $false
try { $interactive = [Environment]::UserInteractive -and (-not $env:DDNSTO_NONINTERACTIVE) } catch {}

if (-not $Server) {
  if ($interactive) {
    try {
      $ans = Read-Host '网关 API 地址，如 https://你的域名 或 http://192.168.10.10:8080'
      $Server = ConvertTo-WsUrl $ans
    } catch { $Server = '' }
  }
  if (-not $Server) {
    Die "缺少 -Server（或环境变量 DDNSTO_SERVER），且当前无法交互输入。`n示例: .\agent-install.ps1 -Server wss://你的域名 -Token <设备令牌>"
  }
} else {
  $Server = ConvertTo-WsUrl $Server
}

if (-not $Token) {
  if ($interactive) {
    try { $Token = Read-Host '设备令牌（控制台新增设备后获取）' } catch { $Token = '' }
  }
  if (-not $Token) { Die "缺少 -Token（或环境变量 DDNSTO_TOKEN）。令牌在控制台设备卡片获取。" }
}

# 架构识别
$arch = switch ($env:PROCESSOR_ARCHITECTURE) {
  'AMD64' { 'amd64' }
  'ARM64' { 'arm64' }
  default { Die "不支持的 Windows 架构: $($env:PROCESSOR_ARCHITECTURE)" }
}
Write-Step "检测到 Windows/$arch"

if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
if (-not (Test-Path $DataDir))    { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }

$fileName = "ddnsto-agent-windows-$arch.exe"
$url = "$($Base.TrimEnd('/'))/$fileName"
$tmp = Join-Path $env:TEMP $fileName
Write-Step "下载 $url"
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 120
} catch {
  Die "下载失败：$($_.Exception.Message)`n可手动下载 $url 放到 $ExePath 后重跑本脚本。"
}

# 可选 SHA256 校验（优先旁车 .sha256，其次 SHA256SUMS.txt）
$expected = ''
try {
  $sumUrl = "$url.sha256"
  $sumTmp = "$tmp.sha256"
  Invoke-WebRequest -Uri $sumUrl -OutFile $sumTmp -UseBasicParsing -TimeoutSec 30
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
  Write-Ok "SHA256 校验通过"
} else {
  Write-Host "[提示] 未获取到 .sha256 / SHA256SUMS.txt 校验文件，跳过校验。" -ForegroundColor Yellow
}

Move-Item $tmp $ExePath -Force
Write-Ok "已安装 $ExePath"

# 写配置（token 不进任务命令行），并收紧 ACL；单引号转义避免设备名破坏脚本
function Q([string]$s) { if ($null -eq $s) { return '' } else { return $s.Replace("'", "''") } }
$envContent = @(
  "`$env:DDNSTO_SERVER = '$(Q $Server)'"
  "`$env:DDNSTO_TOKEN = '$(Q $Token)'"
  "`$env:DDNSTO_NAME = '$(Q $Name)'"
  "`$env:DDNSTO_PLATFORM = '$(Q $Platform)'"
) -join "`r`n"
Set-Content -Path $EnvPath -Value $envContent -Encoding UTF8

$wrapper = @'
$ErrorActionPreference = "Continue"
. "C:\ProgramData\ddnsto\agent.env.ps1"
& "C:\Program Files\ddnsto\ddnsto-agent.exe"
'@
Set-Content -Path $WrapperPath -Value $wrapper -Encoding UTF8

# 仅 SYSTEM 与 Administrators 可访问配置目录
icacls $DataDir /inheritance:r /grant:r "SYSTEM:(OI)(CI)F" "Administrators:(OI)(CI)F" | Out-Null

# 注册开机启动计划任务（SYSTEM、最高权限、崩溃由 agent 自身重连）
$tr = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$WrapperPath`""
schtasks /Create /TN $TaskName /TR $tr /SC ONSTART /RU SYSTEM /RL HIGHEST /F | Out-Null
schtasks /End /TN $TaskName 2>$null | Out-Null
schtasks /Run /TN $TaskName | Out-Null
Start-Sleep -Seconds 2

$running = Get-Process -Name 'ddnsto-agent' -ErrorAction SilentlyContinue
if ($running) {
  Write-Ok "ddnsto-agent 已启动，并注册为开机自启任务 [$TaskName]。"
} else {
  Write-Host "[提示] 进程未立即出现，可查看任务状态：schtasks /Query /TN $TaskName /V /FO LIST" -ForegroundColor Yellow
}
Write-Host "回到控制台刷新，设备应显示在线。日志可在任务计划程序或手动运行 $WrapperPath 查看。"
