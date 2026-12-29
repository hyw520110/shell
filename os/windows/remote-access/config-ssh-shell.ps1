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
  - No restart unless -Restart is supplied. Use restore for the first backup.

.PARAMETER Action
  status (read-only) | powershell | cmd | restore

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
    [ValidateSet('status', 'powershell', 'cmd', 'restore')][string]$Action = 'status',
    [string]$PSShellArgs = '-NoProfile',
    [switch]$AcceptLegacyBackup,
    [switch]$Restart,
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
        } elseif ($c.Shell -match 'cmd\.exe$|^<unset') {
            Warn "default shell is cmd"
        } else {
            Info "custom default shell"
        }
    }
    elseif ($Action -in 'powershell', 'cmd', 'restore') {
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
        $backup = "$reg\shell-bak"
        if (-not (Test-Path $reg)) { throw 'OpenSSH registry key not found' }
        if ($Action -eq 'restore' -and -not (Test-Path $backup)) { throw 'No backup available' }
        if (-not (Test-Path $backup)) {
            New-Item -Path $backup -ErrorAction Stop | Out-Null
            try {
                if ($null -ne $c.Shell) { New-ItemProperty $backup -Name DefaultShell -Value $c.Shell -PropertyType String | Out-Null }
                if ($null -ne $c.Args) { New-ItemProperty $backup -Name DefaultShellArguments -Value $c.Args -PropertyType String | Out-Null }
                New-ItemProperty $backup -Name Complete -Value 1 -PropertyType DWord | Out-Null
            } catch {
                Remove-Item -LiteralPath $backup -Force
                throw
            }
        }
        $saved = Get-Item -LiteralPath $backup
        if ($saved.GetValue('Complete') -ne 1) {
            if (-not $AcceptLegacyBackup) { throw 'Verify legacy backup values before supplying -AcceptLegacyBackup' }
            if ($saved.GetValueNames() -contains 'Complete') { throw 'Invalid backup marker' }
            New-ItemProperty $backup -Name Complete -Value 1 -PropertyType DWord | Out-Null
        }
        if ($Action -eq 'restore') {
            foreach ($key in 'DefaultShell','DefaultShellArguments') {
                if ($saved.GetValueNames() -contains $key) {
                    Set-ItemProperty -Path $reg -Name $key -Value $saved.GetValue($key) -Type String
                } elseif ((Get-Item $reg).GetValueNames() -contains $key) {
                    Remove-ItemProperty -Path $reg -Name $key
                }
            }
        } elseif ($Action -eq 'powershell') {
            $exe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
            Set-ItemProperty -Path $reg -Name DefaultShell -Value $exe -Type String
            Set-ItemProperty -Path $reg -Name DefaultShellArguments -Value $PSShellArgs -Type String
            Info "DefaultShell -> $exe  (args: $PSShellArgs)"
        } else {
            Remove-ItemProperty -Path $reg -Name DefaultShell -ErrorAction SilentlyContinue
            Remove-ItemProperty -Path $reg -Name DefaultShellArguments -ErrorAction SilentlyContinue
            Info "overrides removed (OpenSSH default shell = cmd.exe)"
        }

        if ($Restart) {
            Warn "Restarting sshd may disconnect remote sessions."
            Restart-Service sshd -ErrorAction Stop
        }
        Ok "Registry updated. Verify interactive login, remote commands and file transfer in a second session."
    }
exit 0
