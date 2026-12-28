<#
.SYNOPSIS
  Install local SSH public key on Windows OpenSSH server and set exact authorized_keys ACL.

.DESCRIPTION
  ASCII-only on purpose: Windows PowerShell 5.1 reads stdin using the console code page,
  so non-ASCII text piped over SSH would be garbled. Chinese docs are in README.md.

  Typical usage from Mac (see network/ssh-key-setup.sh):
    { printf "$pub = '%s'\n" "$(tr -d '\r\n' < ~/.ssh/id_ed25519.pub)"; cat install-ssh-key.ps1 } |
      ssh <user>@<WinIP> "powershell -NoProfile -ExecutionPolicy Bypass -Command -"

  - Admin accounts require C:\ProgramData\ssh\administrators_authorized_keys
    with ACL = SYSTEM + Administrators ONLY (no other ACEs, no inheritance)
  - Also writes %USERPROFILE%\.ssh\authorized_keys
    with ACL = current user SID + SYSTEM ONLY (no other ACEs, no inheritance)
  - Win32-OpenSSH refuses public key auth if authorized_keys has extra readable ACEs

.NOTES
  Author: ops  Date: 2026-12-28  Version: 1.2.0
  No hardcoded keys or passwords; public key comes from $pub or $env:SSH_PUBLIC_KEY.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Marker: Mac caller uses it to confirm the remote is Windows/PowerShell
Write-Output 'WIN_POWERSHELL_OK'

function Info($m) { Write-Host "[INFO]  $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "[OK]    $m" -ForegroundColor Green }
function Err($m)  { Write-Host "[ERROR] $m" -ForegroundColor Red }

# $pub is injected by the caller before piping this script to "powershell -Command -"
if (-not (Test-Path -Path 'variable:pub')) { $pub = '' }
if (-not $pub) { $pub = [string]$env:SSH_PUBLIC_KEY }

function Set-DedupedLine($Path, $Line) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $existing = @()
    if (Test-Path $Path) { $existing = @(Get-Content -Path $Path | Where-Object { $_ -and $_.Trim() }) }
    if ($existing -contains $Line) {
        Info "Public key already exists in $Path"
        return
    }
    $existing += $Line
    # Atomic replace to avoid partial writes
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllLines($tmp, $existing, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $Path -Force
    Info "Public key written to $Path (total lines: $($existing.Count))"
    Get-Content -Path $Path | Where-Object { $_ } | ForEach-Object {
        Info "  key line: $($_.Substring(0, [Math]::Min(70, $_.Length)))"
    }
}

function Set-ExactWinSshAcl($Path, [string[]]$AllowedSids) {
    # Deterministic ACL: disable inheritance, drop ALL existing ACEs, grant only allowed SIDs.
    # Win32-OpenSSH (check_secure_file_permission) rejects files with any extra ACE.
    $acl = [System.IO.File]::GetAccessControl($Path)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
        $acl.RemoveAccessRule($rule) | Out-Null
    }
    foreach ($sidValue in $AllowedSids) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($sidValue)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $sid,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    [System.IO.File]::SetAccessControl($Path, $acl)
    Info "Exact ACL set: $Path -> $($AllowedSids -join ', ')"
    icacls $Path
}

try {
    $key = ([string]$pub).Trim()
    if (-not $key -or $key -notmatch '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com)\s+[A-Za-z0-9+/=]+') {
        Err "No valid public key found. Set `$pub or `$env:SSH_PUBLIC_KEY before running."
        exit 1
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $ownerSid = $identity.User.Value
    Info "Current user: $($identity.Name) (Admin: $isAdmin)"
    Info "Injected public key: $($key.Substring(0, [Math]::Min(70, $key.Length)))"

    if ($isAdmin) {
        $adminKeys = 'C:\ProgramData\ssh\administrators_authorized_keys'
        Set-DedupedLine -Path $adminKeys -Line $key
        # Microsoft docs: administrators_authorized_keys allows SYSTEM + Administrators ONLY
        Set-ExactWinSshAcl -Path $adminKeys -AllowedSids @('S-1-5-18', 'S-1-5-32-544')
    }

    $userKeys = Join-Path $env:USERPROFILE '.ssh\authorized_keys'
    Set-DedupedLine -Path $userKeys -Line $key
    # User authorized_keys allows owner + SYSTEM ONLY
    Set-ExactWinSshAcl -Path $userKeys -AllowedSids @('S-1-5-18', $ownerSid)

    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service sshd }

    $cfg = 'C:\ProgramData\ssh\sshd_config'
    if (Test-Path $cfg) {
        Select-String -Path $cfg -Pattern '^\s*(PubkeyAuthentication|AuthorizedKeysFile|Match|StrictModes)' | ForEach-Object {
            Info "sshd_config: $($_.Line.Trim())"
        }
    }

    Ok "Windows public key installed. Verify from Mac: ssh -o BatchMode=yes $($identity.Name.Split('\')[-1])@<WinIP> echo OK"
    exit 0
} catch {
    Err $_.Exception.Message
    exit 1
}
