<#
.SYNOPSIS
  Set / query the Windows OpenSSH default login shell (cmd.exe <-> PowerShell).

.DESCRIPTION
  OpenSSH on Windows chooses the post-login shell from the registry keys
  HKLM:\SOFTWARE\OpenSSH -> DefaultShell / DefaultShellArguments.

  Switching to PowerShell makes the familiar aliases (ls, pwd, cat, cp, mv)
  available right after `ssh user@winbox`. Switching back to cmd simply removes
  the overrides (OpenSSH falls back to the default cmd.exe).

  - Idempotent, and backs up the original values under HKLM:\SOFTWARE\OpenSSH\shell-bak
    (written once, so repeated runs do not clobber the first backup).
  - Applies by scheduling a delayed `Restart-Service sshd` so the calling SSH
    session is not dropped mid-command.

.PARAMETER Action
  status (read-only) | powershell | cmd

.PARAMETER PSShellArgs
  Argument string for powershell.exe when Action=powershell (default -NoProfile).

.PARAMETER Yes
  Apply without the interactive confirmation prompt. Required when run
  non-interactively (piped over SSH).

.EXAMPLE
  .\config-ssh-shell.ps1 -Action status
  .\config-ssh-shell.ps1 -Action powershell -Yes
  .\config-ssh-shell.ps1 -Action cmd -Yes

.NOTES
  Author: ops  Date: 2026-12-28  Version: 1.0.0
  ASCII-only on purpose: this script is piped over SSH stdin, which Windows
  PowerShell 5.1 decodes using the console code page. Chinese docs live in
  README.md.
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'powershell', 'cmd')][string]$Action = 'status',
    [string]$PSShellArgs = '-NoProfile',
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'

function Info($m) { Write-Host "[INFO]  $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "[OK]    $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[WARN]  $m" -ForegroundColor Yellow }

$reg = 'HKLM:\SOFTWARE\OpenSSH'

function Read-Cur {
    $s = (Get-ItemProperty -Path $reg -Name DefaultShell -ErrorAction SilentlyContinue).DefaultShell
    $a = (Get-ItemProperty -Path $reg -Name DefaultShellArguments -ErrorAction SilentlyContinue).DefaultShellArguments
    return [pscustomobject]@{ Shell = $s; Args = $a }
}

if ($Action -eq 'status') {
        $c = Read-Cur
        if (-not $c.Shell) { $c.Shell = '<unset: default cmd.exe>' }
        if ($null -eq $c.Args) { $c.Args = '' }
        Info "DefaultShell          = $($c.Shell)"
        Info "DefaultShellArguments = $([string]$c.Args)"
        if ("$($c.Shell)" -match 'powershell') {
            Ok "default shell is PowerShell (ls/pwd/cat available after login)"
        } else {
            Warn "default shell is cmd (Linux-style commands unavailable; run -Action powershell -Yes to switch)"
        }
    }
    elseif ($Action -in 'powershell', 'cmd') {
        if (-not $Yes) {
            if ([Environment]::UserInteractive) {
                Write-Host "Set default OpenSSH shell to '$Action'? (y/N)"
                $ans = Read-Host
                if ($ans -notin 'y', 'Y') { Info 'aborted (no change)'; exit 0 }
            } else {
                Info 'non-interactive: re-run with -Yes to apply'
                exit 1
            }
        }

        $c = Read-Cur
        if (-not (Test-Path "$reg\shell-bak")) {
            New-Item -Path "$reg\shell-bak" -Force | Out-Null
            if ($c.Shell) { Set-ItemProperty -Path "$reg\shell-bak" -Name DefaultShell -Value $c.Shell -Type String }
            if ($null -ne $c.Args) { Set-ItemProperty -Path "$reg\shell-bak" -Name DefaultShellArguments -Value $c.Args -Type String }
            Info "original values backed up to $reg\shell-bak"
        }

        if ($Action -eq 'powershell') {
            $exe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
            Set-ItemProperty -Path $reg -Name DefaultShell -Value $exe -Type String
            Set-ItemProperty -Path $reg -Name DefaultShellArguments -Value $PSShellArgs -Type String
            Info "DefaultShell -> $exe  (args: $PSShellArgs)"
        } else {
            Remove-ItemProperty -Path $reg -Name DefaultShell -ErrorAction SilentlyContinue
            Remove-ItemProperty -Path $reg -Name DefaultShellArguments -ErrorAction SilentlyContinue
            Info "overrides removed (OpenSSH default shell = cmd.exe)"
        }

        # Apply on the next connection; schedule a delayed restart so this session survives.
        Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 1; Restart-Service sshd -Force') | Out-Null
        Ok "registry updated; sshd will restart in ~1s to apply. Verify next connection: ssh user@winbox 'ls'"
    }
exit 0
