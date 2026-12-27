#!/usr/bin/env bash
_CS_DEFAULT_URL="https://raw.githubusercontent.com/alfaxhoz-rgb/wiim-universal-remote-lxc/main"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

# Copyright (c) 2021-2026 community-scripts ORG
# Copyright (c) 2026 Edwin Gallego
# Author: Edwin Gallego (alfaxhoz-rgb)
# License: MIT | https://github.com/alfaxhoz-rgb/wiim-universal-remote-lxc/blob/main/LICENSE
# Source: https://github.com/gthibo/wiim-universal-remote

APP="WiiM Universal Remote"
var_tags="${var_tags:-media;remote;wiim}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-7}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-no}" # ARM64 native installation has not been tested.
var_unprivileged="${var_unprivileged:-1}"

# A failed framework download must not be mistaken for a successful install.
if ! declare -F header_info variables color catch_errors start >/dev/null; then
  printf '%s\n' "Unable to load the Community Scripts framework" >&2
  exit 1
fi

# Local header for this independent installer.
# The framework calls this hook again when entering/redrawing its menus.
# Print once per script invocation, without clearing or fetching a banner.
# Keep the hook callable, and return success on subsequent calls.
WIIM_HEADER_PRINTED=0
function header_info() {
  if [[ "${WIIM_HEADER_PRINTED:-0}" == 1 ]]; then return 0; fi
  WIIM_HEADER_PRINTED=1
  printf '\n'
  printf '%s\n' "WiiM Universal Remote"
  printf '%s\n' "------------------------------------------------------------"
  printf '%s\n' "Native Proxmox LXC Installer"
  printf '%s\n' "Maintainer: Edwin Gallego (alfaxhoz-rgb)"
  printf '%s\n' "Original application: Greg Thibodeaux (gthibo)"
  printf '%s\n' "Powered by Community Scripts"
  printf '\n'
}

header_info "$APP"
variables
color
catch_errors

# Update helpers use the paths scoped to update_script. All application and
# transaction files are maintained by root, never by the runtime account.
function wiim_valid_version() {
  [[ "$1" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}

function wiim_newer_version() {
  wiim_valid_version "$1" && wiim_valid_version "$2" &&
    [[ "$1" != "$2" ]] && version_gt "$1" "$2"
}

function wiim_private_file() {
  [[ -f "$1" && ! -L "$1" ]] &&
    [[ "$(stat -c '%u:%g:%a' -- "$1")" == '0:0:600' ]]
}

function wiim_read_version() {
  local value
  wiim_private_file "$1" || return 1
  value=$(<"$1") || return 1
  wiim_valid_version "$value" || return 1
  printf '%s\n' "$value"
}

# Atomically replace a root-only file, then synchronize its filesystem.
function wiim_write_private_file() {
  local file="$1" tmp
  shift
  tmp=$(mktemp "${file}.XXXXXX") || return 1
  if ! printf '%s\n' "$@" >"$tmp" ||
     ! chown root:root "$tmp" || ! chmod 600 "$tmp" ||
     ! sync -f "$tmp" || ! mv -fT -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    return 1
  fi
  sync -f "$file"
}

function wiim_write_version() {
  wiim_valid_version "$2" || return 1
  wiim_write_private_file "$1" "$2"
}

function wiim_write_transaction() {
  local state="$1" previous="$2" target="$3"
  case "$state" in
    PREPARED|SWITCHING|TESTING|COMMITTED|CLEANING|ROLLING_BACK) ;;
    *) return 1 ;;
  esac
  wiim_newer_version "$target" "$previous" || return 1
  wiim_write_private_file "$WIIM_TX_FILE" \
    "STATE=$state" "PREVIOUS_VERSION=$previous" "TARGET_VERSION=$target"
}

function wiim_read_transaction() {
  local -a lines=()
  local state previous target
  wiim_private_file "$WIIM_TX_FILE" || return 1
  mapfile -t lines <"$WIIM_TX_FILE" || return 1
  [[ ${#lines[@]} -eq 3 ]] || return 1
  [[ "${lines[0]}" == STATE=* && "${lines[1]}" == PREVIOUS_VERSION=* &&
     "${lines[2]}" == TARGET_VERSION=* ]] || return 1
  state="${lines[0]#STATE=}"
  previous="${lines[1]#PREVIOUS_VERSION=}"
  target="${lines[2]#TARGET_VERSION=}"
  case "$state" in
    PREPARED|SWITCHING|TESTING|COMMITTED|CLEANING|ROLLING_BACK) ;;
    *) return 1 ;;
  esac
  wiim_newer_version "$target" "$previous" || return 1
  WIIM_TX_STATE="$state"
  WIIM_TX_PREVIOUS_VERSION="$previous"
  WIIM_TX_TARGET_VERSION="$target"
}

function wiim_exists() {
  [[ -e "$1" || -L "$1" ]]
}

# These directories must never be symlinks or mount points. The renames must
# remain on one filesystem, otherwise a rename could turn into a copy.
function wiim_validate_layout() {
  local path parent_device
  parent_device=$(stat -c '%d' -- "$WIIM_PARENT") || return 1
  for path in "$WIIM_APP_DIR" "$WIIM_STAGING_DIR" "$WIIM_ROLLBACK_DIR"; do
    if wiim_exists "$path"; then
      [[ -d "$path" && ! -L "$path" ]] || return 1
      [[ "$(stat -c '%d' -- "$path")" == "$parent_device" ]] || return 1
      [[ "$(stat -c '%u:%g' -- "$path")" == '0:0' ]] || return 1
      if mountpoint -q -- "$path"; then return 1; fi
    fi
  done
  return 0
}

# A candidate which failed its health check may have broken application files.
# Its identity can still be checked separately from its runtime readiness.
function wiim_identify_app() {
  local actual
  [[ -d "$1" && ! -L "$1" ]] || return 1
  actual=$(wiim_read_version "$1/.installed-version") || return 1
  [[ "$actual" == "$2" ]]
}

function wiim_validate_app_version() {
  wiim_identify_app "$1" "$2" || return 1
  [[ -s "$1/.next/standalone/server.js" &&
     -d "$1/.next/standalone/.next/static" &&
     -d "$1/.next/standalone/public" ]]
}

# Keep this helper identical in the install and CT scripts.
# Expected startup failures stay quiet; report the last failure on exhaustion.
function wiim_health_check() {
  local attempt status curl_rc last_error
  for ((attempt = 1; attempt <= 15; attempt++)); do
    if ! systemctl is-active --quiet wiimuniversalremote; then
      last_error="systemd service is not active before the HTTP check"
    elif status=$(curl --noproxy '*' --connect-timeout 2 --max-time 5 \
      --silent --show-error --output /dev/null --write-out '%{http_code}' \
      http://127.0.0.1:3000/api/health 2>&1); then
      if [[ "$status" != '200' ]]; then
        last_error="HTTP status $status (expected 200)"
      elif ! systemctl is-active --quiet wiimuniversalremote; then
        last_error="systemd service is not active after HTTP 200"
      else
        return 0
      fi
    else
      curl_rc=$?
      last_error="curl exit $curl_rc: $status"
    fi
    if ((attempt < 15)); then sleep 2; fi
  done
  printf 'WiiM Universal Remote health check failed after 15 attempts: %s\n' "$last_error" >&2
  return 1
}

function wiim_remove_staging() {
  wiim_validate_layout || return 1
  if wiim_exists "$WIIM_STAGE_VERSION_FILE"; then
    [[ -f "$WIIM_STAGE_VERSION_FILE" && ! -L "$WIIM_STAGE_VERSION_FILE" ]] || return 1
  fi
  rm -rf --one-file-system -- "$WIIM_STAGING_DIR" || return 1
  rm -f -- "$WIIM_STAGE_VERSION_FILE" || return 1
  sync -f "$WIIM_PARENT" && sync -f "$HOME"
}

# A PREPARED/SWITCHING/TESTING transaction is not committed. Restore the old
# version using the internal markers, not just the existence of a directory.
function wiim_rollback() {
  local previous="$1" target="$2" state="$3" installed
  wiim_validate_layout || return 1
  installed=$(wiim_read_version "$WIIM_VERSION_FILE") || return 1
  [[ "$installed" == "$previous" || "$installed" == "$target" ]] || return 1

  if [[ -d "$WIIM_ROLLBACK_DIR" ]]; then
    wiim_validate_app_version "$WIIM_ROLLBACK_DIR" "$previous" || return 1
    # Both candidate directories cannot exist during a valid transaction.
    if [[ -d "$WIIM_APP_DIR" && -d "$WIIM_STAGING_DIR" ]]; then return 1; fi
    if [[ -d "$WIIM_APP_DIR" ]]; then
      wiim_identify_app "$WIIM_APP_DIR" "$target" || return 1
    elif [[ -d "$WIIM_STAGING_DIR" ]]; then
      wiim_identify_app "$WIIM_STAGING_DIR" "$target" || return 1
    fi
  else
    # The switch may not have started, or a previous recovery already moved
    # the old version back. TESTING always requires a rollback directory.
    [[ "$state" != 'TESTING' ]] || return 1
    wiim_validate_app_version "$WIIM_APP_DIR" "$previous" || return 1
    if [[ -d "$WIIM_STAGING_DIR" ]]; then
      wiim_identify_app "$WIIM_STAGING_DIR" "$target" || return 1
    fi
  fi

  wiim_write_transaction ROLLING_BACK "$previous" "$target" || return 1
  msg_info "Restoring WiiM Universal Remote ${previous}"
  if [[ -d "$WIIM_ROLLBACK_DIR" ]]; then
    systemctl stop wiimuniversalremote || return 1
    if [[ -d "$WIIM_APP_DIR" ]]; then
      mv -T -- "$WIIM_APP_DIR" "$WIIM_STAGING_DIR" || return 1
      sync -f "$WIIM_PARENT" || return 1
    fi
    mv -T -- "$WIIM_ROLLBACK_DIR" "$WIIM_APP_DIR" || return 1
    sync -f "$WIIM_PARENT" || return 1
  fi

  wiim_validate_app_version "$WIIM_APP_DIR" "$previous" || return 1
  systemctl start wiimuniversalremote || return 1
  wiim_health_check || return 1
  wiim_write_version "$WIIM_VERSION_FILE" "$previous" || return 1
  # The old service and its version are now restored. End the transaction
  # before deleting staging, so interrupted cleanup cannot prevent recovery.
  rm -f -- "$WIIM_TX_FILE" || return 1
  sync -f "$WIIM_PARENT" || return 1
  wiim_remove_staging || return 1
  msg_ok "Restored WiiM Universal Remote ${previous}"
  return 0
}

function wiim_switch_version() {
  local previous="$1" target="$2" installed staged
  wiim_newer_version "$target" "$previous" || return 1
  wiim_validate_layout || return 1
  if wiim_exists "$WIIM_TX_FILE" || wiim_exists "$WIIM_ROLLBACK_DIR"; then return 1; fi
  wiim_validate_app_version "$WIIM_APP_DIR" "$previous" || return 1
  wiim_validate_app_version "$WIIM_STAGING_DIR" "$target" || return 1
  installed=$(wiim_read_version "$WIIM_VERSION_FILE") || return 1
  staged=$(wiim_read_version "$WIIM_STAGE_VERSION_FILE") || return 1
  [[ "$installed" == "$previous" && "$staged" == "$target" ]] || return 1
  wiim_health_check || return 1
  sync -f "$WIIM_STAGING_DIR" || return 1

  wiim_write_transaction PREPARED "$previous" "$target" || return 1
  wiim_write_transaction SWITCHING "$previous" "$target" || return 1
  msg_info "Switching WiiM Universal Remote to ${target}"
  systemctl stop wiimuniversalremote || return 1
  mv -T -- "$WIIM_APP_DIR" "$WIIM_ROLLBACK_DIR" || return 1
  sync -f "$WIIM_PARENT" || return 1
  mv -T -- "$WIIM_STAGING_DIR" "$WIIM_APP_DIR" || return 1
  sync -f "$WIIM_PARENT" || return 1
  wiim_validate_app_version "$WIIM_APP_DIR" "$target" || return 1
  wiim_validate_app_version "$WIIM_ROLLBACK_DIR" "$previous" || return 1
  if wiim_exists "$WIIM_STAGING_DIR"; then return 1; fi

  wiim_write_transaction TESTING "$previous" "$target" || return 1
  systemctl start wiimuniversalremote || return 1
  wiim_health_check || return 1
  wiim_write_version "$WIIM_VERSION_FILE" "$target" || return 1
  wiim_write_transaction COMMITTED "$previous" "$target"
}

# CLEANING is durable before the old tree is removed. Recovery can therefore
# resume even if an interruption occurred halfway through deleting that tree.
function wiim_finalize_transaction() {
  local state previous target installed staged
  wiim_read_transaction || return 1
  state="$WIIM_TX_STATE" previous="$WIIM_TX_PREVIOUS_VERSION" target="$WIIM_TX_TARGET_VERSION"
  [[ "$state" == 'COMMITTED' || "$state" == 'CLEANING' ]] || return 1
  wiim_validate_layout || return 1
  if wiim_exists "$WIIM_STAGING_DIR"; then return 1; fi
  installed=$(wiim_read_version "$WIIM_VERSION_FILE") || return 1
  [[ "$installed" == "$target" ]] || return 1
  wiim_validate_app_version "$WIIM_APP_DIR" "$target" || return 1
  if wiim_exists "$WIIM_STAGE_VERSION_FILE"; then
    staged=$(wiim_read_version "$WIIM_STAGE_VERSION_FILE") || return 1
    [[ "$staged" == "$target" ]] || return 1
  fi
  systemctl start wiimuniversalremote || return 1
  wiim_health_check || return 1
  sync -f "$WIIM_VERSION_FILE" || return 1
  sync -f "$WIIM_TX_FILE" || return 1
  if [[ "$state" == 'COMMITTED' ]]; then
    wiim_validate_app_version "$WIIM_ROLLBACK_DIR" "$previous" || return 1
    wiim_write_transaction CLEANING "$previous" "$target" || return 1
  fi
  msg_info "Finalizing WiiM Universal Remote ${target}"
  rm -rf --one-file-system -- "$WIIM_ROLLBACK_DIR" || return 1
  sync -f "$WIIM_PARENT" || return 1
  rm -f -- "$WIIM_STAGE_VERSION_FILE" || return 1
  sync -f "$HOME" || return 1
  rm -f -- "$WIIM_TX_FILE" || return 1
  sync -f "$WIIM_PARENT" || return 1
  msg_ok "Updated WiiM Universal Remote to ${target}"
  return 0
}

function wiim_recover_transaction() {
  local state previous target installed
  wiim_validate_layout || return 1
  if ! wiim_exists "$WIIM_TX_FILE"; then
    # An unexplained rollback directory must never be deleted automatically.
    if wiim_exists "$WIIM_ROLLBACK_DIR"; then return 1; fi
    return 0
  fi
  wiim_read_transaction || return 1
  state="$WIIM_TX_STATE" previous="$WIIM_TX_PREVIOUS_VERSION" target="$WIIM_TX_TARGET_VERSION"
  installed=$(wiim_read_version "$WIIM_VERSION_FILE") || return 1
  [[ "$installed" == "$previous" || "$installed" == "$target" ]] || return 1
  msg_info "Recovering interrupted WiiM Universal Remote transaction (${state})"
  case "$state" in
    PREPARED)
      [[ "$installed" == "$previous" ]] || return 1
      if wiim_exists "$WIIM_ROLLBACK_DIR"; then return 1; fi
      wiim_validate_app_version "$WIIM_APP_DIR" "$previous" || return 1
      if [[ -d "$WIIM_STAGING_DIR" ]]; then
        wiim_identify_app "$WIIM_STAGING_DIR" "$target" || return 1
      fi
      systemctl start wiimuniversalremote || return 1
      wiim_health_check || return 1
      rm -f -- "$WIIM_TX_FILE" || return 1
      sync -f "$WIIM_PARENT" || return 1
      wiim_remove_staging || return 1
      msg_ok "Cancelled interrupted WiiM Universal Remote preparation"
      ;;
    SWITCHING|TESTING|ROLLING_BACK)
      wiim_rollback "$previous" "$target" "$state" || return 1
      ;;
    COMMITTED|CLEANING)
      wiim_finalize_transaction || return 1
      ;;
  esac
  return 0
}

function wiim_prepare_staging() {
  local target="$1" staged
  wiim_remove_staging || return 1
  install -d -o root -g root -m 0755 "$WIIM_STAGING_DIR" || return 1
  # Use a separate stamp so the official Community Scripts tag helper cannot
  # change the installed-version marker before the build and health checks.
  msg_info "Downloading official WiiM Universal Remote ${target}"
  var_appversion="" fetch_and_deploy_gh_tag \
    "wiimuniversalremote-staging" "gthibo/wiim-universal-remote" \
    "$target" "$WIIM_STAGING_DIR" || return 1
  [[ -f "$WIIM_STAGE_VERSION_FILE" && ! -L "$WIIM_STAGE_VERSION_FILE" ]] || return 1
  chown root:root "$WIIM_STAGE_VERSION_FILE" || return 1
  chmod 600 "$WIIM_STAGE_VERSION_FILE" || return 1
  staged=$(wiim_read_version "$WIIM_STAGE_VERSION_FILE") || return 1
  [[ "$staged" == "$target" ]] || return 1
  msg_info "Building WiiM Universal Remote in staging"
  (
    cd "$WIIM_STAGING_DIR" || exit 1
    export NEXT_TELEMETRY_DISABLED=1
    [[ -f package.json && -f package-lock.json ]] || exit 1
    $STD npm ci || exit 1
    $STD npm run build || exit 1
    [[ -s .next/standalone/server.js && -d .next/static && -d public ]] || exit 1
    cp -a .next/static .next/standalone/.next/ || exit 1
    cp -a public .next/standalone/ || exit 1
    rm -rf -- node_modules .next/cache || exit 1
  ) || return 1
  chown -R root:root "$WIIM_STAGING_DIR" || return 1
  chmod -R u=rwX,go=rX "$WIIM_STAGING_DIR" || return 1
  if wiim_exists "$WIIM_STAGING_DIR/.installed-version"; then return 1; fi
  wiim_write_version "$WIIM_STAGING_DIR/.installed-version" "$target" || return 1
  wiim_validate_app_version "$WIIM_STAGING_DIR" "$target" || return 1
  msg_ok "Built and validated staged WiiM Universal Remote ${target}"
  return 0
}

# BEGIN LOGIN PROFILE HELPERS
# Keep this block identical in the CT and install scripts: no extra network fetch.
function wiim_render_login_profile() {
  cat <<'PROFILE'
# WiiM Universal Remote LXC integration: managed login profile (v2).
# Display in interactive and automated login shells; never clear the terminal.
(
  if [ "${TERM:-}" != dumb ]; then
    label_color=$(printf '\033[33m')
    value_color=$(printf '\033[1;91m')
    title_color=$(printf '\033[1;33m')
    host_color=$(printf '\033[1;92m')
    reset_color=$(printf '\033[0m')
  else
    label_color= value_color= title_color= host_color= reset_color=
  fi
  os=$(if [ -r /etc/os-release ]; then
    . /etc/os-release
  fi
  printf '%s - Version: %s' "${NAME:-Linux}" "${VERSION_ID:-unknown}")
  host=$(hostname 2>/dev/null || uname -n 2>/dev/null || printf 'Unknown')
  address=$(ip -4 route get 1 2>/dev/null |
    sed -n 's/.* src \([0-9.]\+\).*/\1/p' | head -n 1) || address=
  printf '\n%sWiiM Universal Remote LXC Container%s\n\n' "$title_color" "$reset_color"
  printf '    🌐   %sMaintainer:%s %s%s%s\n' "$label_color" "$reset_color" "$value_color" 'Edwin Gallego (alfaxhoz-rgb)' "$reset_color"
  printf '    🔗   %sGitHub:%s %s%s%s\n' "$label_color" "$reset_color" "$value_color" 'https://github.com/alfaxhoz-rgb/wiim-universal-remote-lxc' "$reset_color"
  printf '    👤   %sOriginal application:%s %s%s%s\n' "$label_color" "$reset_color" "$value_color" 'Greg Thibodeaux (gthibo)' "$reset_color"
  printf '    🔗   %sSource:%s %s%s%s\n' "$label_color" "$reset_color" "$value_color" 'https://github.com/gthibo/wiim-universal-remote' "$reset_color"
  # Keep this credit human-readable; the upstream MOTD updater uses a
  # case-sensitive ownership check for its own repository slug.
  printf '    ⚙️   %sFramework:%s %s%s%s\n\n' "$label_color" "$reset_color" "$value_color" 'Community Scripts' "$reset_color"
  printf '    🖥️   %sOS:%s %s%s%s\n' "$label_color" "$reset_color" "$value_color" "$os" "$reset_color"
  printf '    🏠   %sHostname:%s %s%s%s\n' "$label_color" "$reset_color" "$host_color" "$host" "$reset_color"
  printf '    💡   %sIP Address:%s %s%s%s\n\n' "$label_color" "$reset_color" "$value_color" "${address:-Unavailable}" "$reset_color"
)
PROFILE
}

# Recognize only the audited standard framework banner for this application,
# including the version with its first (clear-screen) line manually removed.
# Ignore SGR colors and the known standard icons, not arbitrary extra lines.
function wiim_is_standard_login_profile() {
  local file="$1" normalized clear_line os_line ip_line
  local esc=$'\033'
  local -a lines=()
  normalized=$(sed -E \
    -e "s/${esc}\\[[0-9;]*m//g" \
    -e 's/\\033\[[0-9;]*m//g' \
    -e 's/^echo -e " *(🌐|🖥️|🏠|💡)? */echo -e "/' -- "$file") || return 1
  mapfile -t lines <<<"$normalized"
  clear_line=$(cat <<'CLEAR'
[ -z "${SSH_CONNECTION:-}${SSH_TTY:-}" ] && [ -t 1 ] && printf '\033[3J\033[H\033[2J'
CLEAR
)
  if [[ "${lines[0]:-}" == "$clear_line" ]]; then
    lines=("${lines[@]:1}")
  fi
  [[ ${#lines[@]} -eq 8 ]] || return 1
  os_line=$(cat <<'OS'
echo -e "OS: $(if [ -r /etc/os-release ]; then . /etc/os-release; fi; echo "${NAME:-Linux} - Version: ${VERSION_ID:-rolling}")"
OS
)
  ip_line=$(cat <<'IP'
echo -e "IP Address: $(ip -4 route get 1 2>/dev/null | sed -n 's/.* src \([0-9.]\+\).*/\1/p' | head -1)"
IP
)
  [[ "${lines[0]}" == 'echo ""' &&
     "${lines[1]}" == 'echo -e "WiiM Universal Remote LXC Container"' &&
     "${lines[2]}" == 'echo -e "Provided by: community-scripts ORG | GitHub: https://github.com/community-scripts/ProxmoxVE"' &&
     "${lines[3]}" == 'echo ""' &&
     "${lines[4]}" == "$os_line" &&
     "${lines[7]}" == 'echo ""' ]] || return 1
  local host_re='^echo -e "Hostname: [A-Za-z0-9._-]+"$'
  local ip_re='^echo -e "IP Address: [0-9]{1,3}(\.[0-9]{1,3}){3}"$'
  [[ "${lines[5]}" == 'echo -e "Hostname: $(uname -n)"' ||
     "${lines[5]}" =~ $host_re ]] || return 1
  [[ "${lines[6]}" == "$ip_line" ||
     "${lines[6]}" =~ $ip_re ]]
}

# Recognize the exact previously shipped v1 profile, not just its marker.
# An administrator-edited v1 or v2 profile is deliberately not replaced.
function wiim_is_known_login_profile() {
  local digest
  if wiim_is_standard_login_profile "$1"; then return 0; fi
  digest=$(sha256sum -- "$1") || return 1
  [[ "${digest%% *}" == '274f8cb6a047509d037417981f00f2b38d8ab2cf8571c7f7141b8e3e86e738f4' ]]
}

# Replace only a recognized framework or v1 profile; never overwrite user changes,
# symlinks or an unsafe file. Leave a deliberately absent profile alone on update.
function wiim_configure_login_profile() {
  local profile="$1" mode="$2" tmp backup snapshot permissions
  backup="${profile}.wiim-original"
  [[ "$mode" == install || "$mode" == update ]] || return 1
  if [[ -L "$profile" || ( -e "$profile" && ! -f "$profile" ) ]]; then
    msg_warn "Login profile is not a regular file; leaving it unchanged"
    return 0
  fi
  if [[ ! -e "$profile" && "$mode" == update ]]; then
    return 0
  fi
  if [[ -f "$profile" ]]; then
    [[ "$(stat -c '%u:%g' -- "$profile")" == '0:0' ]] || return 1
    permissions=$(stat -c '%a' -- "$profile") || return 1
    [[ "$permissions" =~ ^[0-7]{3,4}$ ]] || return 1
    (( (8#$permissions & 022) == 0 )) || return 1
  fi
  tmp=$(mktemp "${profile}.new.XXXXXX") || return 1
  if ! wiim_render_login_profile >"$tmp" || ! sh -n "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [[ -f "$profile" ]]; then
    if cmp -s -- "$profile" "$tmp"; then
      rm -f -- "$tmp"
      return 0
    fi
    if ! wiim_is_known_login_profile "$profile"; then
      rm -f -- "$tmp"
      msg_warn "Custom or unrecognized login profile preserved; inspect it manually if it clears the terminal"
      return 0
    fi
    # Save a snapshot of the recognized contents, once, outside the
    # profile.d *.sh glob. Refuse an unexpected backup object.
    snapshot=$(mktemp "${profile}.backup.XXXXXX") || { rm -f -- "$tmp"; return 1; }
    if ! cp -- "$profile" "$snapshot" || ! chown root:root "$snapshot" ||
       ! chmod 600 "$snapshot" || ! wiim_is_known_login_profile "$snapshot"; then
      rm -f -- "$tmp" "$snapshot"
      return 1
    fi
    if [[ -e "$backup" || -L "$backup" ]]; then
      if [[ ! -f "$backup" || -L "$backup" ||
            "$(stat -c '%u:%g:%a' -- "$backup")" != '0:0:600' ]]; then
        rm -f -- "$tmp" "$snapshot"
        return 1
      fi
    elif ! ln -- "$snapshot" "$backup"; then
      rm -f -- "$tmp" "$snapshot"
      return 1
    fi
    if ! cmp -s -- "$profile" "$snapshot" || [[ -L "$profile" ]]; then
      rm -f -- "$tmp" "$snapshot"
      return 1
    fi
    rm -f -- "$snapshot"
  fi
  if ! chown root:root "$tmp" || ! chmod 755 "$tmp" ||
     ! mv -fT -- "$tmp" "$profile"; then
    rm -f -- "$tmp"
    return 1
  fi
  msg_ok "Configured WiiM Universal Remote login profile"
  return 0
}
# END LOGIN PROFILE HELPERS

function update_script() {
  if [[ $EUID -ne 0 ]]; then
    msg_error "Run the update as root inside the LXC"
    exit 1
  fi
  local HOME=/root
  export HOME
  local WIIM_PARENT=/opt
  local WIIM_APP_DIR="$WIIM_PARENT/wiimuniversalremote"
  local WIIM_STAGING_DIR="$WIIM_APP_DIR.staging"
  local WIIM_ROLLBACK_DIR="$WIIM_APP_DIR.rollback"
  local WIIM_TX_FILE="$WIIM_PARENT/.wiimuniversalremote.transaction"
  local WIIM_VERSION_FILE="$HOME/.wiimuniversalremote"
  local WIIM_STAGE_VERSION_FILE="$HOME/.wiimuniversalremote-staging"
  local WIIM_TX_STATE WIIM_TX_PREVIOUS_VERSION WIIM_TX_TARGET_VERSION
  local lock_dir=/run/wiimuniversalremote-update lock_fd current target node_version
  local runtime_uid runtime_gid

  if ! command -v flock >/dev/null || ! command -v mountpoint >/dev/null; then
    msg_error "flock and mountpoint are required for safe updates"
    exit 1
  fi
  # This lock is inside a root-owned private directory and is never unlinked.
  if ! wiim_exists "$lock_dir"; then
    # Another updater may have created it concurrently; validate below.
    if ! mkdir -m 0700 -- "$lock_dir" && ! wiim_exists "$lock_dir"; then
      msg_error "Unable to create WiiM Universal Remote lock directory"
      exit 1
    fi
  fi
  if [[ ! -d "$lock_dir" || -L "$lock_dir" ||
        "$(stat -c '%u:%g:%a' -- "$lock_dir")" != '0:0:700' ]]; then
    msg_error "Unsafe WiiM Universal Remote lock directory"
    exit 1
  fi
  if wiim_exists "$lock_dir/update.lock"; then
    if [[ ! -f "$lock_dir/update.lock" || -L "$lock_dir/update.lock" ]]; then
      msg_error "Unsafe WiiM Universal Remote lock file"
      exit 1
    fi
  fi
  if ! exec {lock_fd}>"$lock_dir/update.lock"; then
    msg_error "Unable to open WiiM Universal Remote lock file"
    exit 1
  fi
  if ! flock -n "$lock_fd"; then
    msg_error "Another WiiM Universal Remote update is already running"
    exit 1
  fi

  # Cosmetic migration is independent of application releases and rollback.
  if ! wiim_configure_login_profile /etc/profile.d/00_lxc-details.sh update; then
    msg_warn "Unable to configure the login profile; application update will continue"
  fi

  # Recover before resource checks, downloads or version lookups. Do not
  # immediately retry a failed release when a prior transaction was recovered.
  if wiim_exists "$WIIM_TX_FILE"; then
    if ! wiim_recover_transaction; then
      msg_error "Transaction recovery failed. Manual inspection is required"
      exit 1
    fi
    msg_ok "Recovery completed. Run update again to check for new versions"
    exit 0
  fi
  if ! wiim_recover_transaction; then
    msg_error "Unexpected application directory layout. Manual inspection is required"
    exit 1
  fi
  if ! current=$(wiim_read_version "$WIIM_VERSION_FILE") ||
     ! wiim_validate_app_version "$WIIM_APP_DIR" "$current"; then
    msg_error "Missing or inconsistent installed version; this updater requires the current LXC installer"
    exit 1
  fi
  if ! runtime_uid=$(id -u nextjs) || ! runtime_gid=$(id -g nextjs) ||
     [[ ! "$runtime_uid" =~ ^[0-9]+$ || ! "$runtime_gid" =~ ^[0-9]+$ ]] ||
     ((runtime_uid == 0 || runtime_uid >= 1000 || runtime_gid == 0 || runtime_gid >= 1000)) ||
     [[ "$(systemctl show -p User --value wiimuniversalremote)" != 'nextjs' ||
        "$(systemctl show -p Group --value wiimuniversalremote)" != 'nodejs' ||
        "$(id -gn nextjs)" != 'nodejs' ||
        "$(id -G nextjs)" != "$runtime_gid" ]]; then
    msg_error "Unexpected service account. Manual inspection is required"
    exit 1
  fi
  if ! wiim_health_check; then
    msg_error "The installed WiiM Universal Remote service is not healthy"
    exit 1
  fi
  # Clean residue from an interrupted pre-switch build before checking space.
  if ! wiim_remove_staging; then
    msg_error "Unable to clean abandoned staging files safely"
    exit 1
  fi
  check_container_storage
  check_container_resources

  msg_info "Checking official WiiM Universal Remote version"
  if ! target=$(get_latest_gh_tag "gthibo/wiim-universal-remote" "v") ||
     ! wiim_valid_version "$target"; then
    msg_error "Unable to retrieve a supported official stable tag"
    exit 1
  fi
  if [[ "$current" == "$target" ]]; then
    msg_ok "No update available: WiiM Universal Remote (${current})"
    exit 0
  fi
  if ! wiim_newer_version "$target" "$current"; then
    msg_error "Downgrade refused: ${current} -> ${target}"
    exit 1
  fi
  # Keep the active runtime unchanged during the application transaction.
  if ! node_version=$(node --version) || [[ "$node_version" != v22.* ]] ||
     ! command -v npm >/dev/null; then
    msg_error "Node.js 22 and npm are required for this update"
    exit 1
  fi
  msg_ok "Official update available: ${current} -> ${target}"
  if ! wiim_prepare_staging "$target"; then
    # No service stop or directory switch occurred. The production copy stays
    # installed. Cleanup is best effort and can also be retried next time.
    if ! wiim_remove_staging; then msg_warn "Staging cleanup failed; inspect free disk space"; fi
    msg_error "Staging failed; the installed version was not replaced"
    exit 1
  fi

  if ! wiim_switch_version "$current" "$target"; then
    if wiim_exists "$WIIM_TX_FILE"; then
      msg_info "Attempting automatic transaction recovery"
      if ! wiim_recover_transaction; then
        msg_error "Automatic recovery failed. Manual inspection is required"
        exit 1
      fi
      msg_error "Update transaction reported an error; recovery completed. Run update again to check the installed version"
    else
      # No durable transaction: production was not switched.
      if ! wiim_remove_staging; then msg_warn "Staging cleanup failed"; fi
      msg_error "Unable to start the update transaction"
    fi
    exit 1
  fi
  if ! wiim_finalize_transaction; then
    msg_error "Update finalization failed. Run update again to resume recovery"
    exit 1
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}WiiM Universal Remote setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:3000${CL}"
