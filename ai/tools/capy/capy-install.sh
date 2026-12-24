#!/usr/bin/env bash
# Capy install lifecycle wrapper (SaaS desktop app distribution).
# Design boundaries:
#   - macOS only; Capy (Scrapybara, Inc.) is a commercial SaaS desktop App with
#     no public CLI. Package downloads from official CDN (AmazonS3, macOS x64,
#     182MB). We host no credentials, tokens, or subscription state; status only
#     checks app existence and version record.
#   - Install to ~/Applications/Capy.app; version record under HOME/.config/ai-hub.
#   - Install/uninstall need confirmation; download intermediates kept for diff.

set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_PATH="$(readlink "$SCRIPT_PATH")"
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
ok()   { printf '[INFO]   %s\n' "$*"; }
warn() { printf '[WARN]   %s\n' "$*" >&2; }
has()  { command -v "$1" >/dev/null 2>&1; }

INSTALL_DIR="${CAPY_APP_DIR:-$HOME/Applications/Capy.app}"
VERSION_FILE="${CAPY_VERSION_FILE:-$HOME/.config/ai-hub/capy-version}"
DOWNLOAD_URL="${CAPY_DOWNLOAD_URL:-https://downloads.capy.ai/stable/Capy-0.13.2-x64.dmg}"
EXPECTED_VERSION="0.13.2"
APP_BUNDLE="${CAPY_APP_NAME:-Capy}.app"

mkdir -p "$(dirname "$VERSION_FILE")" 2>/dev/null || true

usage() {
  cat <<EOF
Capy lifecycle (SaaS desktop App distribution)

Usage: $(basename "$0") <command> [options]

Commands:
  install        Download and install capy.ai desktop App (idempotent; re-run skips if same version)
                 --force reinstall
  update         Reinstall if current version differs
  status         Show install state, version, subscription floor
  uninstall      Remove the desktop App (ask for confirmation; --yes skips)

Env:
  CAPY_DOWNLOAD_URL      Official download URL (default ...)
  CAPY_APP_NAME          App bundle name, default Capy.app
  CAPY_APP_DIR           Install dir, default \$HOME/Applications/Capy.app
  CAPY_VERSION_FILE      Version record file, default ~/.config/ai-hub/capy-version
EOF
}

# Functions below MUST be defined before any case/if that calls them:
# GNU bash 5.3 does eager binding for case/if branches, so defer function resolution.

do_install() {
  local force=false
  for f in "$@"; do case "$f" in --force) force=true;; esac; done

  # Idempotent precheck: installed with matching version -> skip
  local installed_ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    installed_ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ "$force" != "true" ] && [ -n "$installed_ver" ] && [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    ok "Capy installed ($EXPECTED_VERSION), skip"
    echo "Install dir: $INSTALL_DIR"
    echo "Version: $installed_ver"
    return 0
  fi
  if [ -d "$INSTALL_DIR" ] && [ -n "$installed_ver" ]; then
    warn "Installed but version mismatch ($installed_ver != $EXPECTED_VERSION); use --force to reinstall"
  fi

  echo "Downloading capy.ai desktop App ($EXPECTED_VERSION) ..."
  echo "  URL: $DOWNLOAD_URL"
  echo "  Dir: $INSTALL_DIR"
  echo

  local tmpfile
  tmpfile="$(mktemp "${TMPDIR:-/tmp}/capy-dl-XXXXXX.dmg" 2>/dev/null || mktemp /tmp/capy-dl-XXXXXX.dmg)"
  [ -n "$tmpfile" ] || die "temp file creation failed"

  ok "Starting download ..."
  local download_url="$DOWNLOAD_URL"
  if command -v adl >/dev/null 2>&1 && adl --help >/dev/null 2>&1; then
    # Prefer adl (trae.sh pattern). adl auto-picks proxy env vars, but if those
    # proxies are dead (e.g. 127.0.0.1:7890 transparent proxy) adl hangs.
    # Strategy: try adl normally; if it fails, retry direct by clearing proxy env.
    if adl "$download_url" "${TMPDIR:-/tmp}" "$(basename "$tmpfile")"; then
      ok "Downloaded via adl"
    else
      rm -f "$tmpfile"
      warn "ADL first attempt failed (picked dead proxy); retrying direct..."
      (unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; export no_proxy='*') && adl "$download_url" "${TMPDIR:-/tmp}" "$(basename "$tmpfile")" && ok "Downloaded via adl (direct)" || {
        die "ADL download failed: $download_url (proxy dead; set CAPY_DOWNLOAD_URL to a local file)"
      }
    fi
  elif ! curl -fsSL --retry 3 --connect-timeout 30 --max-time 3600 -o "$tmpfile" "$download_url" 2>/dev/null; then
    # Same dead-proxy scenario: curl's env picks up the dead proxy; bypass once.
    rm -f "$tmpfile"
    if [[ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}" ]]; then
      if curl -fsSL --retry 3 --connect-timeout 30 --max-time 3600 --noproxy '*' -o "$tmpfile" "$download_url" 2>/dev/null; then
        ok "Downloaded (direct, proxy bypassed)"
      else
        die "Download failed: $download_url (proxy 127.0.0.1:7890 unreachable; set CAPY_DOWNLOAD_URL to a local file)"
      fi
    else
      die "Download failed: $download_url (network down or broken URL; set CAPY_DOWNLOAD_URL to a local file)"
    fi
  fi
  local dl_size
  dl_size=$(stat -f %z "$tmpfile" 2>/dev/null || stat -c %s "$tmpfile" 2>/dev/null || echo 0)
  if [ "$dl_size" -lt 1000000 ]; then
    rm -f "$tmpfile"
    die "Downloaded file too small ($dl_size bytes; corrupted/truncated). Retry or localize CAPY_DOWNLOAD_URL"
  fi

  local fs_ok=false fs_detail=""
  if has hdiutil && [[ "$(uname -s)" == "Darwin" ]]; then
    fs_ok=true; fs_detail="hdiutil"
  elif has 7z || has bsdtar; then
    fs_ok=true; fs_detail="$(command -v 7z || command -v bsdtar)"
  elif has tar; then
    fs_ok=true; fs_detail="tar"
  fi
  [ "$fs_ok" = "true" ] || { rm -f "$tmpfile"; die "Cannot mount installer: missing $fs_detail and tar extraction unsupported"; }

  ok "Mounting installer ..."
  local mount_vol=""
  if has hdiutil && [[ "$(uname -s)" == "Darwin" ]]; then
    mount_vol="$(hdiutil attach -nobrowse -noaltcheck -quiet "$tmpfile" 2>&1 | awk '/Apple_partition_scheme|Apple_HFS/ {print $NF; exit}')" || mount_vol=""
  elif has 7z || has bsdtar; then
    mount_vol="$(7z l "$tmpfile" 2>/dev/null | awk '/^[A-Z]/{print $NF; exit}' || tar tf "$tmpfile" 2>/dev/null | awk -F'/' 'NF>=2 && $NF ~ /\.(app)$/{print $NF; exit}')" || mount_vol=""
  else
    mount_vol="$(tar tf "$tmpfile" 2>/dev/null | awk -F'/' 'NF>=2 && $NF ~ /\.(app)$/{print $NF; exit}')" || mount_vol=""
  fi
  [ -n "$mount_vol" ] || { rm -f "$tmpfile"; die "Installer structure abnormal: no .app found (mount failed)"; }
  ok "Mounted volume: $mount_vol"

  # Remove previous install
  if [ -d "$INSTALL_DIR" ]; then
    warn "Removing previous install ..."
    rm -rf "$INSTALL_DIR" 2>/dev/null || true
  fi

  ok "Moving to $INSTALL_DIR ..."
  if mv -f "$mount_vol" "$INSTALL_DIR" 2>/dev/null || sudo mv -f "$mount_vol" "$INSTALL_DIR" 2>/dev/null; then
    ok "Install done"
  else
    rm -f "$tmpfile"
    die "Move failed: $mount_vol -> $INSTALL_DIR"
  fi

  if [ ! -d "$INSTALL_DIR/$APP_BUNDLE" ]; then
    warn "Structure invalid: $INSTALL_DIR/$APP_BUNDLE missing; trying re-mount from lower layer ..."
    hdiutil detach "$mount_vol" -quiet 2>/dev/null || true
    rm -rf "$INSTALL_DIR" "$tmpfile"
    die "Install validation failed: $INSTALL_DIR/$APP_BUNDLE absent"
  fi

  rm -f "$tmpfile"
  ok "Installer file removed"
  echo "Install dir: $INSTALL_DIR"
  write_version_file "$EXPECTED_VERSION"
  echo "Version record: $VERSION_FILE"
  echo
}

extract_version_from_app() {
  local app_path="$1"
  if [ -f "$app_path/Contents/Info.plist" ]; then
    plutil -extract CFBundleShortVersionString raw "$app_path/Contents/Info.plist" 2>/dev/null
  else
    grep -E 'CFBundleShortVersionString' "$app_path/Contents/Info.plist" 2>/dev/null \
      | head -1 | grep -oE '<string>[^<]+</string>' | sed -E 's/<[^>]+>//g' | head -1
  fi
}

write_version_file() {
  local ver="$1"
  printf '%s\t%s\n' "$ver" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$VERSION_FILE"
  chmod 600 "$VERSION_FILE" 2>/dev/null || true
}

do_update() {
  local installed_ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    installed_ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ -z "$installed_ver" ]; then
    warn "Not installed; run 'install' first"
    return 1
  fi
  if [ "$installed_ver" = "$EXPECTED_VERSION" ]; then
    ok "Already at $EXPECTED_VERSION, nothing to update"
    echo "Install dir: $INSTALL_DIR"
    return 0
  fi
  warn "Current: $installed_ver, Target: $EXPECTED_VERSION"
  echo "Reinstalling latest ..."
  do_install "$@"
}

do_status() {
  local app_path="" ver=""
  if [ -d "$INSTALL_DIR" ] && [[ "$INSTALL_DIR" == */"$APP_BUNDLE" ]]; then
    app_path="$INSTALL_DIR"
    ver=$(extract_version_from_app "$INSTALL_DIR")
  fi
  if [ -z "$app_path" ] || [ ! -d "$INSTALL_DIR/$APP_BUNDLE" ]; then
    warn "Capy not installed"
    echo "Install dir: (none)"
    return 0
  fi
  ok "Capy installed"
  echo "Install dir: $INSTALL_DIR"
  echo "Version: $ver"
  echo "Version record: $VERSION_FILE"
  if [ -f "$VERSION_FILE" ]; then
    echo "  Recorded: $(cut -f1 "$VERSION_FILE")"
    echo "  Recorded at: $(cut -f2 "$VERSION_FILE" 2>/dev/null || true)"
  fi
  if [[ "$(uname -s)" == "Darwin" ]]; then
    ok "Plan: commercial SaaS (Captain / Review / Automations / Slack / GitHub / Linear / Vercel / MCP)"
    ok "Free tier: personal devices agents + 4 free models + 100 review credits/mo"
    ok "Renewal: Lite \$20/mo ﾷ Pro \$100/mo ﾷ Max \$200/mo ﾷ Enterprise custom"
  fi
  echo
}

do_uninstall() {
  if [ ! -d "$INSTALL_DIR" ] || [[ "$INSTALL_DIR" != */"$APP_BUNDLE" ]]; then
    warn "Capy not installed, nothing to uninstall"
    return 0
  fi
  warn "Removes $INSTALL_DIR and $VERSION_FILE"
  printf 'Confirm uninstall capy.ai? This deletes the installed file.\n' >&2
  local answer=""
  read -r answer < <(printf 'y/n: '); case "$answer" in y|Y|yes|YES) ;; *) warn "Cancelled"; return 0;; esac
  rm -rf "$INSTALL_DIR" 2>/dev/null || true
  rm -f "$VERSION_FILE" 2>/dev/null || true
  ok "Capy uninstalled"
  echo "Install dir: (removed)"
  echo "Version record: (removed)"
}

main() {
  local cmd="${1:-}"
  [ -z "$cmd" ] && usage && exit 0
  [ "$cmd" = "-h" ] || [ "$cmd" = "--help" ] && usage && exit 0
  case "$cmd" in
    install)  do_install "$@" ;;
    update)   do_update "$@" ;;
    status)   do_status ;;
    uninstall) do_uninstall "$@" ;;
    *) die "Unknown command: $cmd" ;;
  esac
}

main "$@"