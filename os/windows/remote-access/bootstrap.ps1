<#
.SYNOPSIS
  Win10 远程连接一键引导（最小化）：开启 SSH + RDP，输出连接信息，便于 Mac 先连上再继续配置。

.DESCRIPTION
  单文件可独立运行（无其他依赖）。幂等，可重复执行。
  只做“先连上”所需的最小动作：安装/启用 OpenSSH Server(22) + 启用 RDP/NLA(3389) + 放行防火墙。
  不安装 WSL/Tailscale，不修改 SSH 安全策略；后续请在 Mac 连接后执行 setup-remote-access.ps1。

.PARAMETER AllowFrom
  可选，限制 22/3389 防火墙来源 CIDR（逗号分隔），如 "192.168.0.0/16,100.64.0.0/10"

.EXAMPLE
  # 管理员 PowerShell 本地执行
  powershell -ExecutionPolicy Bypass -File .\bootstrap.ps1

.EXAMPLE
  # 一行下载并执行（仓库已推送后）
  irm https://raw.githubusercontent.com/hyw520110/shell/main/os/windows/remote-access/bootstrap.ps1 -OutFile $env:TEMP\b.ps1; powershell -ExecutionPolicy Bypass -File $env:TEMP\b.ps1

.NOTES
  作者: ops  日期: 2026-12-28  版本: 1.0.0
  退出码: 0 成功 / 1 失败
#>
[CmdletBinding()]
param(
    [string]$AllowFrom = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Info($m) { Write-Host "[INFO]  $(Get-Date -Format 'HH:mm:ss') $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "[OK]    $(Get-Date -Format 'HH:mm:ss') $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[WARN]  $(Get-Date -Format 'HH:mm:ss') $m" -ForegroundColor Yellow }
function Err($m)  { Write-Host "[ERROR] $(Get-Date -Format 'HH:mm:ss') $m" -ForegroundColor Red }

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-FwRemote([string]$Name, [string]$Group, [string]$AllowFrom) {
    if ([string]::IsNullOrWhiteSpace($AllowFrom)) { return }
    $addrs = $AllowFrom.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($addrs.Count -eq 0) { return }
    if ($Name) {
        if (Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue) {
            Set-NetFirewallRule -Name $Name -RemoteAddress $addrs | Out-Null
            Info "防火墙 $Name 已限制来源: $AllowFrom"
        }
    } elseif ($Group) {
        Get-NetFirewallRule -DisplayGroup $Group -ErrorAction SilentlyContinue | ForEach-Object {
            try { Set-NetFirewallRule -Name $_.Name -RemoteAddress $addrs | Out-Null } catch {}
        }
        Info "防火墙组 '$Group' 已限制来源: $AllowFrom"
    }
}

$script:BootstrapExit = 0
function Finish-Bootstrap([int]$Code) {
    $script:BootstrapExit = $Code
    if ($MyInvocation.ScriptName) { exit $Code }
    $global:LASTEXITCODE = $Code
}

try {
    if (-not (Test-Admin)) {
        Err "请用“以管理员身份运行”PowerShell 再执行本脚本。"
        Err "方法：开始菜单搜 PowerShell -> 右键 -> 以管理员身份运行，然后再粘贴命令。"
        Finish-Bootstrap 1; return
    }

    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    Info "系统: $($cv.ProductName) $($cv.EditionID) 构建 $($cv.CurrentBuildNumber)"

    # --- SSH ---
    Info "配置 OpenSSH Server (22)..."
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    if ($cap.State -ne 'Installed') {
        Info "安装 OpenSSH Server..."
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
        Ok "OpenSSH Server 已安装。"
    } else {
        Info "OpenSSH Server 已安装，跳过。"
    }
    Set-Service -Name sshd -StartupType Automatic
    if ((Get-Service sshd).Status -ne 'Running') { Start-Service sshd; Ok "sshd 已启动。" } else { Info "sshd 已在运行。" }
    if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
        Ok "已放行 SSH 防火墙(22)。"
    } else {
        Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' | Out-Null
        Info "SSH 防火墙规则已启用。"
    }
    Set-FwRemote -Name 'OpenSSH-Server-In-TCP' -Group $null -AllowFrom $AllowFrom

    # --- RDP ---
    Info "配置远程桌面 RDP (3389, NLA)..."
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $tcp = "$ts\WinStations\RDP-Tcp"
    Set-ItemProperty -Path $ts -Name 'fDenyTSConnections' -Value 0
    Set-ItemProperty -Path $tcp -Name 'UserAuthentication' -Value 1
    Set-Service -Name TermService -StartupType Automatic -ErrorAction SilentlyContinue
    try { if ((Get-Service TermService).Status -ne 'Running') { Start-Service TermService } } catch {}
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Out-Null
    Set-FwRemote -Name $null -Group 'Remote Desktop' -AllowFrom $AllowFrom
    Ok "RDP 已启用（NLA 已开启）。"

    # --- 连接信息 ---
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -ExpandProperty IPAddress)
    $user = whoami
    $hostName = hostname

    Write-Host ""
    Write-Host "========== 连接信息（在 Mac 上使用） ==========" -ForegroundColor Green
    Write-Host "主机名 : $hostName"
    Write-Host "用户   : $user"
    Write-Host "IP     : $($ips -join ', ')"
    Write-Host ""
    Write-Host "命令行(SSH):" -ForegroundColor Yellow
    foreach ($ip in $ips) { Write-Host "  ssh $user@$ip" }
    Write-Host ""
    Write-Host "图形(RDP): Microsoft Remote Desktop 连接 -> $($ips | Select-Object -First 1):3389" -ForegroundColor Yellow
    Write-Host "===============================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "下一步（Mac 连上后执行）:" -ForegroundColor Cyan
    $firstIp = if ($ips.Count -gt 0) { $ips | Select-Object -First 1 } else { '<本机IP>' }
    Write-Host "  1) 先测通: ssh $user@$firstIp"
    Write-Host "  2) 传完整配置脚本并继续（WSL2/Tailscale/安全加固）:"
    Write-Host "     scp /Users/mac/workspace/shell/os/windows/remote-access/setup-remote-access.ps1 ${user}@${firstIp}:~/"
    Write-Host "     # 然后在 Windows 管理员 PowerShell 执行:"
    Write-Host "     powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action status"
    Write-Host "     powershell -ExecutionPolicy Bypass -File .\setup-remote-access.ps1 -Action install -EnableWSL -InstallTailscale -Yes"
    Write-Host ""
    Ok "临时连接通道已就绪（SSH/RDP 已开启）。"
    Finish-Bootstrap 0; return
} catch {
    Err $_.Exception.Message
    Finish-Bootstrap 1; return
}
