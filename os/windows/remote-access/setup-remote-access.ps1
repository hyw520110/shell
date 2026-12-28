<#
.SYNOPSIS
  Windows 10 专业版远程开发配套主机一键配置（SSH / RDP / WSL2 / Tailscale）

.DESCRIPTION
  面向公司局域网 Win10 专业版开发配套机，开启命令行(SSH)与图形(RDP)远程访问，
  并可选启用 WSL2 Linux 环境与安装 Tailscale（公司/回家均可直连）。
  脚本幂等：重复执行只汇报已配置项，不重复破坏现有配置。

.PARAMETER Action
  install | uninstall | status（默认 status，只读检查）

.PARAMETER EnableWSL
  安装时同时启用 WSL2（需要重启后再运行一次以完成发行版安装）

.PARAMETER Distro
  WSL 发行版名称（默认 Ubuntu），仅在 -EnableWSL 时生效

.PARAMETER InstallTailscale
  安装时通过 winget 安装 Tailscale（未安装 winget 时回退官方 MSI）

.PARAMETER AllowFrom
  限制防火墙入站来源 CIDR（如 100.64.0.0/10,192.168.0.0/16）；默认不限制（仅建议在可信网段使用）

.PARAMETER Yes
  卸载等破坏性操作跳过确认；非交互会话自动视为已确认

.EXAMPLE
  # 以管理员 PowerShell 运行：只读检查
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action status

.EXAMPLE
  # 开启 SSH + RDP（推荐最小落地）
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -Yes

.EXAMPLE
  # 开启 SSH + RDP + WSL2 + Tailscale
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes

.NOTES
  作者: ops
  日期: 2026-12-28
  版本: 1.0.0
  运行要求: Windows 10 专业版 2004+(19041+)；必须以管理员身份运行 install/uninstall
  退出码: 0 成功 / 1 执行失败 / 2 参数错误
#>
[CmdletBinding()]
param(
    [ValidateSet('install', 'uninstall', 'status')]
    [string]$Action = 'status',

    [switch]$EnableWSL,
    [string]$Distro = 'Ubuntu',
    [switch]$InstallTailscale,
    [string]$AllowFrom = '',
    [switch]$Yes,
    [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Show-Usage {
    @"
Windows 10 远程开发配套主机一键配置

用法（管理员 PowerShell）:
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action status
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -Yes
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes
  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action uninstall -Yes

参数:
  -Action install|uninstall|status   动作，默认 status（只读检查）
  -EnableWSL                         同时启用 WSL2 与指定发行版（可能需要重启）
  -Distro <名称>                     WSL 发行版，默认 Ubuntu
  -InstallTailscale                  安装 Tailscale（winget 优先，回退官方 MSI）
  -AllowFrom <CIDR[,CIDR...]>        限制 22/3389 防火墙来源（建议填 Tailscale 100.64.0.0/10 与公司网段）
  -Yes                               跳过确认（非交互自动生效）
  -Help                              显示帮助

说明:
  - install/uninstall 需要管理员权限；status 可普通权限运行（部分信息可能不完整）。
  - 不会把 RDP/SSH 暴露到公网；回家访问推荐配合 Tailscale。
  - WSL2 启用后若提示重启，请重启后再执行一次本脚本完成发行版安装。
"@
}

function Write-Info($Message)  { Write-Host "[INFO]  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message" }
function Write-Warn($Message)  { Write-Host "[WARN]  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message" -ForegroundColor Yellow }
function Write-Err($Message)   { Write-Host "[ERROR] $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message" -ForegroundColor Red }
function Write-Ok($Message)    { Write-Host "[OK]    $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message" -ForegroundColor Green }

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Admin {
    if (-not (Test-IsAdmin)) {
        Write-Err "install/uninstall 需要管理员权限。请用“以管理员身份运行”打开 PowerShell 后重试。"
        exit 1
    }
}

function Test-CommandExists($Name) {
    $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-WindowsVersionInfo {
    $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    [PSCustomObject]@{
        ProductName   = $cv.ProductName
        EditionID     = $cv.EditionID
        DisplayVersion= $cv.DisplayVersion
        CurrentBuild  = [int]$cv.CurrentBuildNumber
        UBR           = $cv.UBR
    }
}

function Assert-SupportedWindows {
    $v = Get-WindowsVersionInfo
    Write-Info "系统: $($v.ProductName) ($($v.EditionID)) 版本 $($v.DisplayVersion) 构建 $($v.CurrentBuild).$($v.UBR)"
    if ($v.CurrentBuild -lt 19041) {
        Write-Err "需要 Windows 10 2004 (19041) 或更高版本以支持 WSL2/本脚本。当前构建: $($v.CurrentBuild)"
        exit 1
    }
    $supportedEditions = @('Professional', 'ProfessionalWorkstation', 'Enterprise', 'Education', 'ServerStandard', 'ServerDatacenter')
    if ($v.EditionID -notin $supportedEditions) {
        Write-Warn "当前版本 $($v.EditionID) 可能不支持原生 RDP 主机（家庭版常见限制）。脚本仍会配置 SSH/WSL/Tailscale，但 RDP 可能不可用。"
    }
}

function Get-SSHDStatus {
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction SilentlyContinue
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    $listen = $null
    try { $listen = Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
    $fw = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    [PSCustomObject]@{
        CapabilityState = if ($cap) { $cap.State } else { 'NotFound' }
        ServiceStatus   = if ($svc) { $svc.Status } else { 'NotInstalled' }
        ServiceStartType= if ($svc) { $svc.StartType } else { 'NotInstalled' }
        Listening22     = [bool]$listen
        FirewallEnabled = if ($fw) { $fw.Enabled -eq 'True' -or $fw.Enabled -eq $true } else { $false }
    }
}

function Get-RDPStatus {
    $deny = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -ErrorAction SilentlyContinue).fDenyTSConnections
    $nla  = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'UserAuthentication' -ErrorAction SilentlyContinue).UserAuthentication
    $svc  = Get-Service -Name TermService -ErrorAction SilentlyContinue
    $listen = $null
    try { $listen = Get-NetTCPConnection -State Listen -LocalPort 3389 -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
    $fw = Get-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -or $_.Enabled -eq $true }
    [PSCustomObject]@{
        RDPEnabled      = ($deny -eq 0)
        NLAEnabled      = ($nla -eq 1)
        ServiceStatus   = if ($svc) { $svc.Status } else { 'NotInstalled' }
        Listening3389   = [bool]$listen
        FirewallEnabled = [bool]$fw
    }
}

function Get-WSLStatus {
    $wslCmd = Test-CommandExists 'wsl.exe'
    $vmp = $null
    $wslf = $null
    try { $vmp = (Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -ErrorAction SilentlyContinue).State } catch {}
    try { $wslf = (Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -ErrorAction SilentlyContinue).State } catch {}
    $version = ''
    $distros = @()
    if ($wslCmd) {
        try { $version = (& wsl.exe --version 2>$null | Out-String).Trim() } catch {}
        try { $distros = @(& wsl.exe -l -q 2>$null | Where-Object { $_ -and $_.Trim() }) } catch {}
    }
    [PSCustomObject]@{
        WSLCommand      = $wslCmd
        VMPFeature      = if ($vmp) { $vmp } else { 'Unknown' }
        WSLFeature      = if ($wslf) { $wslf } else { 'Unknown' }
        DefaultDistro   = if ($distros.Count -gt 0) { $distros[0].Trim() } else { '' }
        Distros         = ($distros -join ', ')
        VersionInfo     = $version
    }
}

function Get-TailscaleStatus {
    $svc = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    $ip = ''
    if ($cmd) {
        try { $ip = (& tailscale.exe ip -4 2>$null | Select-Object -First 1) } catch {}
    }
    [PSCustomObject]@{
        Installed     = [bool]($svc -or $cmd)
        ServiceStatus = if ($svc) { $svc.Status } else { 'NotInstalled' }
        TailscaleIP   = if ($ip) { $ip.Trim() } else { '' }
    }
}

function Show-Status {
    $v = Get-WindowsVersionInfo
    Write-Info "========== 远程访问状态（只读） =========="
    Write-Info "系统: $($v.ProductName) $($v.EditionID) 构建 $($v.CurrentBuild) 版本 $($v.DisplayVersion)"

    $ssh = Get-SSHDStatus
    Write-Info "SSH(OpenSSH Server): 能力=$($ssh.CapabilityState) 服务=$($ssh.ServiceStatus) 启动类型=$($ssh.ServiceStartType) 监听22=$($ssh.Listening22) 防火墙放行=$($ssh.FirewallEnabled)"

    $rdp = Get-RDPStatus
    Write-Info "RDP(远程桌面): 启用=$($rdp.RDPEnabled) NLA=$($rdp.NLAEnabled) 服务=$($rdp.ServiceStatus) 监听3389=$($rdp.Listening3389) 防火墙放行=$($rdp.FirewallEnabled)"

    $wsl = Get-WSLStatus
    Write-Info "WSL: 命令可用=$($wsl.WSLCommand) WSL功能=$($wsl.WSLFeature) VMP功能=$($wsl.VMPFeature) 已安装发行版=$($wsl.Distros)"

    $ts = Get-TailscaleStatus
    Write-Info "Tailscale: 已安装=$($ts.Installed) 服务=$($ts.ServiceStatus) IPv4=$($ts.TailscaleIP)"

    $need = @()
    if ($ssh.CapabilityState -ne 'Installed' -or $ssh.ServiceStatus -ne 'Running') { $need += 'SSH' }
    if (-not $rdp.RDPEnabled -or -not $rdp.NLAEnabled) { $need += 'RDP' }
    if ($wsl.WSLFeature -ne 'Enabled' -or $wsl.VMPFeature -ne 'Enabled') { $need += 'WSL2' }
    if (-not $ts.Installed) { $need += 'Tailscale' }
    if ($need.Count -eq 0) { Write-Ok "核心组件均已就绪。" } else { Write-Warn "待处理: $($need -join ', ')" }
}

function Set-FirewallRemoteAddress($RuleName, $DisplayGroup, $AllowFrom) {
    if ([string]::IsNullOrWhiteSpace($AllowFrom)) { return }
    $addrs = $AllowFrom.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($addrs.Count -eq 0) { return }
    if ($RuleName) {
        $rule = Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
        if ($rule) { Set-NetFirewallRule -Name $RuleName -RemoteAddress $addrs | Out-Null; Write-Info "已限制防火墙规则 $RuleName 来源: $AllowFrom" }
    } elseif ($DisplayGroup) {
        $rules = Get-NetFirewallRule -DisplayGroup $DisplayGroup -ErrorAction SilentlyContinue
        foreach ($r in $rules) {
            try { Set-NetFirewallRule -Name $r.Name -RemoteAddress $addrs | Out-Null } catch {}
        }
        if ($rules) { Write-Info "已限制防火墙组 '$DisplayGroup' 来源: $AllowFrom" }
    }
}

function Install-SSHD {
    Write-Info "配置 OpenSSH Server..."
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    if ($cap.State -ne 'Installed') {
        Write-Info "安装 OpenSSH Server 能力..."
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
    } else {
        Write-Info "OpenSSH Server 已安装，跳过安装。"
    }

    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $svc) { throw "OpenSSH Server 安装后未发现 sshd 服务，请检查 Windows 可选功能。" }

    if ($svc.StartType -ne 'Automatic') {
        Set-Service -Name sshd -StartupType Automatic
        Write-Info "已设置 sshd 为自动启动。"
    }
    if ($svc.Status -ne 'Running') {
        Start-Service sshd
        Write-Info "已启动 sshd 服务。"
    } else {
        Write-Info "sshd 服务已在运行。"
    }

    # 确保防火墙规则存在并启用
    $fw = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    if (-not $fw) {
        New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
        Write-Info "已创建 SSH 防火墙入站规则（TCP 22）。"
    } elseif (-not ($fw.Enabled -eq 'True' -or $fw.Enabled -eq $true)) {
        Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled True
        Write-Info "已启用 SSH 防火墙入站规则。"
    } else {
        Write-Info "SSH 防火墙规则已启用。"
    }
    Set-FirewallRemoteAddress -RuleName 'OpenSSH-Server-In-TCP' -DisplayGroup $null -AllowFrom $AllowFrom

    # 默认 shell 设为 PowerShell（可按需改 cmd/pwsh）；不覆盖已有配置
    $shellKey = 'HKLM:\SOFTWARE\OpenSSH'
    $currentShell = (Get-ItemProperty -Path $shellKey -Name DefaultShell -ErrorAction SilentlyContinue).DefaultShell
    if (-not $currentShell) {
        New-Item -Path $shellKey -Force | Out-Null
        New-ItemProperty -Path $shellKey -Name DefaultShell -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -PropertyType String -Force | Out-Null
        Write-Info "已设置 OpenSSH 默认 Shell 为 Windows PowerShell（未覆盖已有配置）。"
    } else {
        Write-Info "OpenSSH 默认 Shell 已配置: $currentShell（保留不覆盖）"
    }

    Write-Ok "OpenSSH Server 配置完成。"
}

function Install-RDP {
    Write-Info "配置远程桌面(RDP)..."
    $tsPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $rdpTcp = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'

    $deny = (Get-ItemProperty -Path $tsPath -Name 'fDenyTSConnections').fDenyTSConnections
    if ($deny -ne 0) {
        Set-ItemProperty -Path $tsPath -Name 'fDenyTSConnections' -Value 0
        Write-Info "已启用远程桌面。"
    } else {
        Write-Info "远程桌面已启用。"
    }

    $nla = (Get-ItemProperty -Path $rdpTcp -Name 'UserAuthentication').UserAuthentication
    if ($nla -ne 1) {
        Set-ItemProperty -Path $rdpTcp -Name 'UserAuthentication' -Value 1
        Write-Info "已启用 NLA（网络级别身份验证）。"
    } else {
        Write-Info "NLA 已启用。"
    }

    $svc = Get-Service -Name TermService -ErrorAction SilentlyContinue
    if ($svc -and $svc.StartType -ne 'Automatic') { Set-Service -Name TermService -StartupType Automatic }
    if ($svc -and $svc.Status -ne 'Running') { Start-Service TermService }

    # 启用防火墙组
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Out-Null
    $fw = Get-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -or $_.Enabled -eq $true }
    if ($fw) { Write-Info "远程桌面防火墙规则已启用。" } else { Write-Warn "未找到“远程桌面”防火墙组规则，请手动确认防火墙设置。" }
    Set-FirewallRemoteAddress -RuleName $null -DisplayGroup 'Remote Desktop' -AllowFrom $AllowFrom

    Write-Ok "RDP 配置完成（端口 3389，已启用 NLA）。"
}

function Enable-WSL2 {
    Write-Info "配置 WSL2..."
    $vmp = (Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform).State
    $wslf = (Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux).State
    $needReboot = $false

    if ($wslf -ne 'Enabled') {
        Write-Info "启用 Windows Subsystem for Linux..."
        $r = Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -NoRestart
        if ($r.RestartNeeded) { $needReboot = $true }
    } else {
        Write-Info "WSL 功能已启用。"
    }

    if ($vmp -ne 'Enabled') {
        Write-Info "启用 Virtual Machine Platform..."
        $r = Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -NoRestart
        if ($r.RestartNeeded) { $needReboot = $true }
    } else {
        Write-Info "VirtualMachinePlatform 已启用。"
    }

    if ($needReboot) {
        Write-Warn "WSL2 底层功能已启用，但系统需要重启。请重启后重新运行："
        Write-Warn "  powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -Distro $Distro -Yes"
        return
    }

    # 设置默认版本为 2
    try { & wsl.exe --set-default-version 2 2>$null | Out-Null; Write-Info "WSL 默认版本已设置为 2。" } catch { Write-Warn "设置 WSL 默认版本失败（可能需要先更新 WSL 内核）：$($_.Exception.Message)" }

    # 检查发行版
    $distros = @()
    try { $distros = @(& wsl.exe -l -q 2>$null | Where-Object { $_ -and $_.Trim() }) } catch {}
    $hasDistro = $false
    foreach ($d in $distros) { if ($d.Trim() -eq $Distro) { $hasDistro = $true; break } }
    if ($hasDistro) {
        Write-Info "WSL 发行版已安装: $Distro"
    } else {
        Write-Info "安装 WSL 发行版: $Distro（首次安装会弹出 Linux 用户创建向导）..."
        try {
            & wsl.exe --install -d $Distro
        } catch {
            Write-Warn "自动安装 $Distro 失败：$($_.Exception.Message)"
            Write-Warn "可手动执行: wsl --install -d $Distro"
        }
    }
    Write-Ok "WSL2 配置流程完成。"
}

function Install-TailscaleApp {
    Write-Info "安装 Tailscale..."
    $ts = Get-TailscaleStatus
    if ($ts.Installed) {
        Write-Info "Tailscale 已安装（服务状态: $($ts.ServiceStatus)），跳过安装。"
        if ($ts.TailscaleIP) { Write-Info "当前 Tailscale IPv4: $($ts.TailscaleIP)" }
        return
    }

    if (Test-CommandExists 'winget.exe') {
        Write-Info "使用 winget 安装 Tailscale..."
        & winget.exe install --id Tailscale.Tailscale -e --accept-source-agreements --accept-package-agreements
        if ($LASTEXITCODE -ne 0) { throw "winget 安装 Tailscale 失败，退出码: $LASTEXITCODE" }
    } else {
        Write-Warn "未找到 winget，回退到官方 MSI 安装..."
        $msiUrl = 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi'
        $tmp = Join-Path $env:TEMP 'tailscale-setup-latest-amd64.msi'
        Write-Info "下载: $msiUrl"
        Invoke-WebRequest -Uri $msiUrl -OutFile $tmp -UseBasicParsing
        if (-not (Test-Path $tmp) -or (Get-Item $tmp).Length -le 0) { throw "Tailscale MSI 下载失败或文件为空: $tmp" }
        Write-Info "静默安装 Tailscale MSI..."
        $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', $tmp, '/qn', '/norestart') -Wait -PassThru
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        if ($p.ExitCode -ne 0) { throw "Tailscale MSI 安装失败，退出码: $($p.ExitCode)" }
    }

    Write-Ok "Tailscale 安装完成。请登录 Tailscale（系统托盘图标或执行 tailscale up）后再做远程验证。"
}

function Uninstall-SSHD {
    Write-Info "关闭 OpenSSH Server..."
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.Status -ne 'Stopped') { Stop-Service sshd -Force -ErrorAction SilentlyContinue }
        Set-Service -Name sshd -StartupType Disabled -ErrorAction SilentlyContinue
        Write-Info "已停止并禁用 sshd 服务。"
    }
    $fw = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    if ($fw) { Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled False | Out-Null; Write-Info "已禁用 SSH 防火墙规则（未删除能力组件）。" }
    Write-Ok "OpenSSH Server 已禁用（组件保留，可按需在可选功能中移除）。"
}

function Uninstall-RDP {
    Write-Info "关闭远程桌面(RDP)..."
    $tsPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    Set-ItemProperty -Path $tsPath -Name 'fDenyTSConnections' -Value 1
    Disable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Out-Null
    Write-Ok "远程桌面已禁用，防火墙规则已关闭。"
}

function Confirm-Action($Message) {
    if ($Yes) { return $true }
    if (-not [Environment]::UserInteractive) {
        Write-Warn "非交互环境未指定 -Yes，默认取消破坏性操作。"
        return $false
    }
    $ans = Read-Host "$Message (输入 yes 继续)"
    return $ans -eq 'yes'
}

# ---------- main ----------
if ($Help -or $Action -eq '-h' -or $Action -eq '--help') { Show-Usage; exit 0 }

try {
    switch ($Action) {
        'status' {
            Assert-SupportedWindows
            Show-Status
            exit 0
        }
        'install' {
            Assert-Admin
            Assert-SupportedWindows
            Install-SSHD
            Install-RDP
            if ($EnableWSL) { Enable-WSL2 } else { Write-Info "未指定 -EnableWSL，跳过 WSL2 配置。" }
            if ($InstallTailscale) { Install-TailscaleApp } else { Write-Info "未指定 -InstallTailscale，跳过 Tailscale 安装。" }
            Write-Ok "安装/配置完成。建议立即执行一次 status 核对，并做公司/回家两次远程连通验证。"
            Show-Status
            exit 0
        }
        'uninstall' {
            Assert-Admin
            if (-not (Confirm-Action "确认禁用本机 SSH 与 RDP 远程访问？")) { Write-Info "已取消。"; exit 0 }
            Uninstall-SSHD
            Uninstall-RDP
            Write-Warn "未卸载 WSL2/Tailscale（避免误删数据）；如需移除请手动处理。"
            Show-Status
            exit 0
        }
        default {
            Write-Err "未知 Action: $Action"
            Show-Usage
            exit 2
        }
    }
} catch {
    Write-Err $_.Exception.Message
    if ($_.ScriptStackTrace) { Write-Err $_.ScriptStackTrace }
    exit 1
}
