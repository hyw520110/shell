<#
.SYNOPSIS
  Win10 远程连接一键引导（最小化）：开启 SSH + RDP，输出连接信息，便于 Mac 先连上再继续配置。

.DESCRIPTION
  单文件可独立运行（无其他依赖）。幂等，可重复执行。
  只做“先连上”所需的最小动作：安装/启用 OpenSSH Server(22) + 启用 RDP/NLA(3389) + 放行防火墙。
  不安装 WSL/Tailscale，不修改 SSH 安全策略；后续请在 Mac 连接后执行 setup-remote-access.ps1。

  v1.1.0 修正点（对应“只输出系统信息就中断”）：
  1) 根因：旧版 SSH 段硬依赖在线能力包。Get-WindowsCapability 返回 OpenSSH.Server=NotPresent 后，
     直接执行 Add-WindowsCapability；本机 wuauserv(Windows Update) 被禁用(Start=4)，该命令立即抛
     0x80070005 Access is denied。旧版设置了 $ErrorActionPreference='Stop'，异常直达最外层 catch，
     整个脚本退出，RDP 段与连接信息都不会执行。
  2) 能力包通道加超时(Start-Job + Wait-Job)与异常兜底，失败/超时自动降级：
     已存在的 sshd 服务 > 已知路径的 Win32-OpenSSH sshd.exe（自动 sc create 注册）。
  3) 取消全局 Stop 语义：SSH 段与 RDP 段各自 try/catch，单段失败不再中断另一段，最后统一汇总退出码。
  4) 22 端口防火墙改为按“入站 + Allow + TCP + LocalPort=22”实际匹配，不再只认固定规则名
     OpenSSH-Server-In-TCP（本机实际规则名是 GUID，旧版会误判为不存在而重复建规则）。
  5) RDP 防火墙改为按规则名 RemoteDesktop-UserMode-In-TCP/UDP 启用；旧版用英文 DisplayGroup
     'Remote Desktop'，中文系统该组名叫“远程桌面”，永远匹配不到，等于没放行。
  6) NLA 写入后重启 TermService 并回读校验，确保 UserAuthentication=1 真正生效。
  7) 连接信息用 $env:USERNAME（不再输出 机器名\用户 这种 Mac 上不可用的写法），
     并过滤 WSL/Default Switch/APIPA 地址，直接给出可粘贴到 Mac 的命令。

.PARAMETER AllowFrom
  可选，限制 22/3389 防火墙来源 CIDR（逗号分隔），如 "192.168.0.0/16,100.64.0.0/10"

.PARAMETER CapabilityTimeoutSec
  在线能力包探测/安装的超时秒数，默认 30；超时即降级，不再无限等待。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\bootstrap.ps1
  powershell -ExecutionPolicy Bypass -File .\bootstrap.ps1 -AllowFrom "192.168.0.0/16"

.NOTES
  作者: ops  日期: 2026-12-28  版本: 1.1.0
  退出码: 0 关键动作全部成功 / 1 存在关键失败
#>
[CmdletBinding()]
param(
    [string]$AllowFrom = '',
    [int]$CapabilityTimeoutSec = 30
)

$ErrorActionPreference = 'Continue'
$script:Results = New-Object System.Collections.ArrayList

function Write-State([string]$Item, [string]$State, [string]$Detail) {
    [void]$script:Results.Add([pscustomobject]@{ Item = $Item; State = $State; Detail = $Detail })
    $c = 'Gray'
    if ($State -eq 'OK') { $c = 'Green' } elseif ($State -eq 'WARN') { $c = 'Yellow' } elseif ($State -eq 'FAIL') { $c = 'Red' }
    Write-Host ("[{0,-4}] {1}: {2}" -f $State, $Item, $Detail) -ForegroundColor $c
}

function Info([string]$m) { Write-Host ("[INFO]  {0} {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -ForegroundColor Cyan }

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-CapState([string]$Name, [int]$TimeoutSec) {
    $job = Start-Job -ScriptBlock {
        param($n)
        try { (Get-WindowsCapability -Online -Name $n -ErrorAction Stop).State } catch { 'ERROR: ' + $_.Exception.Message }
    } -ArgumentList $Name
    if (-not (Wait-Job -Job $job -Timeout $TimeoutSec)) {
        Stop-Job $job -ErrorAction SilentlyContinue
        Remove-Job $job -Force -ErrorAction SilentlyContinue
        return 'TIMEOUT'
    }
    $r = Receive-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    if ($null -eq $r) { return 'UNKNOWN' }
    $s = (($r | ForEach-Object { "$_" }) -join ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return 'UNKNOWN' }
    return $s
}

function Install-Capability([string]$Name, [int]$TimeoutSec) {
    $job = Start-Job -ScriptBlock {
        param($n)
        try { Add-WindowsCapability -Online -Name $n -ErrorAction Stop | Out-Null; 'SUCCESS' } catch { 'ERROR: ' + $_.Exception.Message }
    } -ArgumentList $Name
    if (-not (Wait-Job -Job $job -Timeout $TimeoutSec)) {
        Stop-Job $job -ErrorAction SilentlyContinue
        Remove-Job $job -Force -ErrorAction SilentlyContinue
        return 'TIMEOUT'
    }
    $r = Receive-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    if ($null -eq $r) { return 'UNKNOWN' }
    return ((($r | ForEach-Object { "$_" }) -join ' ').Trim())
}

function Get-SshdExePath {
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc) {
        $raw = ''
        try { $raw = (Get-CimInstance -ClassName Win32_Service -Filter "Name='sshd'" -ErrorAction Stop).PathName } catch {}
        if ($raw) {
            if ($raw -match '^"([^"]+)"') { return $Matches[1] }
            return ($raw -split ' ')[0]
        }
    }
    foreach ($c in @('C:\Windows\System32\OpenSSH\sshd.exe', 'C:\Program Files\OpenSSH\sshd.exe', 'C:\OpenSSH-Win64\sshd.exe')) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

function Ensure-Sshd {
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        Info '未发现 sshd 服务，先探测在线能力包通道'
        $state = Get-CapState 'OpenSSH.Server~~~~0.0.1.0' $CapabilityTimeoutSec
        Write-State '能力包探测' 'INFO' "OpenSSH.Server State=$state"
        if ($state -eq 'NotPresent') {
            Info '能力包未安装，尝试 Add-WindowsCapability（失败自动降级）'
            $ins = Install-Capability 'OpenSSH.Server~~~~0.0.1.0' $CapabilityTimeoutSec
            if ($ins -eq 'SUCCESS') {
                Write-State 'OpenSSH Server' 'OK' '能力包安装成功'
            } else {
                Write-State '能力包安装' 'WARN' ("失败/不可用：" + $ins + "（多为 wuauserv 被禁用导致 0x80070005），改用 Win32-OpenSSH")
            }
        } elseif ($state -eq 'TIMEOUT' -or $state -like 'ERROR*') {
            Write-State '能力包通道' 'WARN' ("在线通道不可用（" + $state + "），跳过能力包安装，改用 Win32-OpenSSH")
        }
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    }

    if (-not $svc) {
        $exe = Get-SshdExePath
        if (-not $exe) {
            Write-State 'OpenSSH Server' 'FAIL' '能力包通道不可用，且本机未发现 sshd.exe；请先落地 Win32-OpenSSH 后再重跑'
            return $false
        }
        Info "用已存在的 sshd.exe 注册服务：$exe"
        & sc.exe create sshd binPath= "`"$exe`"" start= auto DisplayName= "OpenSSH SSH Server" | Out-Null
        & sc.exe description sshd "OpenSSH SSH Server (Win32-OpenSSH)" | Out-Null
        New-Item -ItemType Directory -Path 'C:\ProgramData\ssh' -Force -ErrorAction SilentlyContinue | Out-Null
        $cfg = 'C:\ProgramData\ssh\sshd_config'
        if (-not (Test-Path -LiteralPath $cfg)) {
            $defCfg = Join-Path (Split-Path -Parent $exe) 'sshd_config_default'
            if (Test-Path -LiteralPath $defCfg) { Copy-Item -LiteralPath $defCfg -Destination $cfg -Force }
        }
        $kg = Join-Path (Split-Path -Parent $exe) 'ssh-keygen.exe'
        if (Test-Path -LiteralPath $kg) { & $kg -A 2>&1 | Out-Null }
        Start-Sleep -Seconds 1
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    }

    if (-not $svc) { Write-State 'OpenSSH Server' 'FAIL' 'sshd 服务仍不存在'; return $false }

    try { Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop } catch { Write-State 'sshd 启动类型' 'WARN' $_.Exception.Message }
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc.Status -ne 'Running') {
        try { Start-Service -Name sshd -ErrorAction Stop; Write-State 'sshd 启动' 'OK' '已启动' }
        catch { Write-State 'sshd 启动' 'FAIL' $_.Exception.Message; return $false }
    } else {
        Write-State 'sshd 启动' 'OK' '已在运行'
    }
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    $st = $svc.Status; $sType = $svc.StartType
    if ($st -eq 'Running' -and $sType -eq 'Automatic') {
        Write-State 'sshd 服务' 'OK' ("Status=" + $st + " StartType=" + $sType)
        return $true
    }
    Write-State 'sshd 服务' 'WARN' ("Status=" + $st + " StartType=" + $sType)
    return ($st -eq 'Running')
}

function Get-InboundAllowRulesByPort([int]$Port) {
    # 批量取端口过滤器再反查规则：654 条过滤器约 0.3s；逐条规则反查需 30s+
    $out = @()
    $seen = @{}
    foreach ($f in @(Get-NetFirewallPortFilter -ErrorAction SilentlyContinue | Where-Object { @($_.LocalPort) -contains "$Port" })) {
        foreach ($r in @($f | Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
            if ($r.Direction -ne 'Inbound' -or $r.Action -ne 'Allow') { continue }
            if ($seen.ContainsKey($r.Name)) { continue }
            $seen[$r.Name] = $true
            $out += $r
        }
    }
    return $out
}

function Ensure-PortFirewall([int]$Port, [string]$RuleName, [string]$DisplayName) {
    # 快速路径：先按已知规则名命中，避免逐条规则反查端口（数百条规则会耗时数十秒）
    $found = @(Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue | Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' })
    if ($found.Count -eq 0) { $found = @(Get-InboundAllowRulesByPort $Port) }
    if ($found.Count -gt 0) {
        foreach ($r in $found) { try { Enable-NetFirewallRule -Name $r.Name -ErrorAction Stop | Out-Null } catch {} }
        Write-State "防火墙 $Port" 'OK' ("已存在 " + $found.Count + " 条允许入站规则：" + (($found | ForEach-Object { $_.DisplayName }) -join ' | '))
        return $found
    }
    try {
        New-NetFirewallRule -Name $RuleName -DisplayName $DisplayName -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort $Port -Profile Any -ErrorAction Stop | Out-Null
        Write-State "防火墙 $Port" 'OK' '已新建允许入站规则'
    } catch {
        Write-State "防火墙 $Port" 'FAIL' $_.Exception.Message
    }
    return @()
}

function Set-FwRemoteAddr($Rules, [string]$AllowFrom) {
    if ([string]::IsNullOrWhiteSpace($AllowFrom)) { return }
    if ($null -eq $Rules -or $Rules.Count -eq 0) { return }
    $addrs = @($AllowFrom.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($addrs.Count -eq 0) { return }
    foreach ($r in $Rules) { try { Set-NetFirewallRule -Name $r.Name -RemoteAddress $addrs -ErrorAction Stop | Out-Null } catch {} }
    Write-State '防火墙来源限制' 'OK' ("已限制为 " + $AllowFrom)
}

function Ensure-Rdp {
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $tcp = Join-Path $ts 'WinStations\RDP-Tcp'
    try { Set-ItemProperty -Path $ts -Name 'fDenyTSConnections' -Value 0 -Type DWord -ErrorAction Stop } catch { Write-State 'RDP 开关' 'WARN' $_.Exception.Message }
    $deny = (Get-ItemProperty -Path $ts -Name 'fDenyTSConnections' -ErrorAction SilentlyContinue).fDenyTSConnections
    if ($deny -eq 0) { Write-State 'RDP 开关' 'OK' 'fDenyTSConnections=0（允许远程）' } else { Write-State 'RDP 开关' 'FAIL' ("fDenyTSConnections=" + $deny) }

    $oldNla = (Get-ItemProperty -Path $tcp -Name 'UserAuthentication' -ErrorAction SilentlyContinue).UserAuthentication
    if ($oldNla -ne 1) {
        try { Set-ItemProperty -Path $tcp -Name 'UserAuthentication' -Value 1 -Type DWord -ErrorAction Stop } catch { Write-State 'NLA 写入' 'FAIL' $_.Exception.Message }
    }
    try { Set-Service -Name TermService -StartupType Automatic -ErrorAction Stop } catch {}
    $tsvc = Get-Service -Name TermService -ErrorAction SilentlyContinue
    if ($tsvc -and $tsvc.Status -ne 'Running') { try { Start-Service -Name TermService -ErrorAction Stop } catch {} }

    $nla = (Get-ItemProperty -Path $tcp -Name 'UserAuthentication' -ErrorAction SilentlyContinue).UserAuthentication
    if ($nla -ne 1) {
        Write-State 'NLA 生效' 'INFO' '需要重启 TermService 才能让 NLA 生效（不重启系统）'
        try { Restart-Service -Name TermService -Force -ErrorAction Stop; Start-Sleep -Seconds 3 } catch { Write-State 'TermService 重启' 'WARN' $_.Exception.Message }
        $nla = (Get-ItemProperty -Path $tcp -Name 'UserAuthentication' -ErrorAction SilentlyContinue).UserAuthentication
    }
    if ($nla -eq 1) { Write-State 'NLA' 'OK' ("UserAuthentication=1（要求 NLA），变更前=" + $oldNla) }
    else { Write-State 'NLA' 'WARN' ("UserAuthentication=" + $nla + "（未启用 NLA），变更前=" + $oldNla) }

    $hit = @(Get-NetFirewallRule -Name @('RemoteDesktop-UserMode-In-TCP', 'RemoteDesktop-UserMode-In-UDP') -ErrorAction SilentlyContinue)
    if ($hit.Count -gt 0) {
        foreach ($r in $hit) { try { Enable-NetFirewallRule -Name $r.Name -ErrorAction Stop | Out-Null } catch {} }
        Write-State '防火墙 3389' 'OK' ("已启用规则：" + (($hit | ForEach-Object { $_.Name }) -join ', '))
        return $hit
    }
    Write-State '防火墙 3389' 'WARN' '未找到 RemoteDesktop-UserMode-* 规则，按端口新建'
    return @(Ensure-PortFirewall 3389 'RemoteDesktop-Win10-TCP-In' '远程桌面 - 修正版 (TCP-In)')
}

function Test-Tcp([string]$Target, [int]$Port, [int]$TimeoutMs = 3000) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect($Target, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch { return $false } finally { $client.Close() }
}

try {
    Info 'bootstrap v1.1.0 开始执行'
    if (-not (Test-Admin)) {
        Write-State '管理员权限' 'FAIL' '请用“以管理员身份运行”的 PowerShell 再执行'
        exit 1
    }
    Write-State '管理员权限' 'OK' '已提升'

    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    Info ("系统: " + $cv.ProductName + " " + $cv.EditionID + " 构建 " + $cv.CurrentBuildNumber)

    Info '【1/3】OpenSSH Server (22)'
    $sshOk = $false
    try { $sshOk = Ensure-Sshd } catch { Write-State 'SSH 段' 'FAIL' $_.Exception.Message }
    if ($sshOk) {
        try {
            $sshRules = @(Ensure-PortFirewall 22 'OpenSSH-Server-In-TCP' 'OpenSSH Server (sshd)')
            Set-FwRemoteAddr $sshRules $AllowFrom
        } catch { Write-State 'SSH 防火墙' 'FAIL' $_.Exception.Message }
    } else {
        Write-State 'SSH 防火墙' 'WARN' 'sshd 不可用，跳过 22 放行'
    }

    Info '【2/3】远程桌面 RDP (3389, NLA)'
    try {
        $rdpRules = @(Ensure-Rdp)
        Set-FwRemoteAddr $rdpRules $AllowFrom
    } catch { Write-State 'RDP 段' 'FAIL' $_.Exception.Message }

    Info '【3/3】自检'
    if (Test-Tcp '127.0.0.1' 22) { Write-State '端口自检 22' 'OK' '127.0.0.1:22 可连接' } else { Write-State '端口自检 22' 'FAIL' '127.0.0.1:22 无法连接' }
    if (Test-Tcp '127.0.0.1' 3389) { Write-State '端口自检 3389' 'OK' '127.0.0.1:3389 可连接' } else { Write-State '端口自检 3389' 'FAIL' '127.0.0.1:3389 无法连接' }
    $listen22 = @(Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue)
    if ($listen22.Count -gt 0) { Write-State '监听 22' 'OK' (($listen22 | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" }) -join ', ') } else { Write-State '监听 22' 'FAIL' '无监听' }

    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and
            $_.InterfaceAlias -notlike '*WSL*' -and $_.InterfaceAlias -notlike '*Default Switch*' -and
            $_.InterfaceAlias -notlike 'Loopback*'
        } | Select-Object -ExpandProperty IPAddress)
    $lanIp = ($ips | Where-Object { $_ -like '192.168.*' } | Select-Object -First 1)
    if (-not $lanIp) { $lanIp = ($ips | Where-Object { $_ -like '10.*' } | Select-Object -First 1) }
    if (-not $lanIp) { $lanIp = ($ips | Select-Object -First 1) }
    if (-not $lanIp) { $lanIp = '<本机IP>' }

    $user = $env:USERNAME
    $hostName = $env:COMPUTERNAME

    Write-Host ''
    Write-Host '========== 连接信息（在 Mac 上使用） ==========' -ForegroundColor Green
    Write-Host "主机名 : $hostName"
    Write-Host "账号   : $user"
    Write-Host "IP     : $($ips -join ', ')"
    Write-Host ''
    Write-Host '命令行(SSH):' -ForegroundColor Yellow
    Write-Host "  ssh $user@$lanIp"
    Write-Host ''
    Write-Host '图形(RDP):' -ForegroundColor Yellow
    Write-Host ("  Microsoft Remote Desktop -> " + $lanIp + ":3389")
    Write-Host '===============================================' -ForegroundColor Green

    $failCount = @($script:Results | Where-Object { $_.State -eq 'FAIL' }).Count
    Write-Host ''
    Write-Host ("汇总: 共 " + $script:Results.Count + " 项，FAIL=" + $failCount) -ForegroundColor Cyan
    if ($failCount -eq 0) { exit 0 } else { exit 1 }
} catch {
    Write-State '脚本异常' 'FAIL' ($_.Exception.Message)
    exit 1
}
