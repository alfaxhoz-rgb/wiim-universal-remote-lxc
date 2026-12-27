#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Copyright (c) 2026 Edwin Gallego
# Author: Edwin Gallego (alfaxhoz-rgb)
# License: MIT | https://github.com/alfaxhoz-rgb/wiim-universal-remote-lxc/blob/main/LICENSE
# Source: https://github.com/gthibo/wiim-universal-remote

if [[ -z "${FUNCTIONS_FILE_PATH:-}" ]]; then
  printf '%s\n' "This installer requires the Community Scripts framework" >&2
  exit 1
fi
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
if ! declare -F color verb_ip6 catch_errors setting_up_container network_check update_os >/dev/null; then
  printf '%s\n' "Unable to load Community Scripts installation functions" >&2
  exit 1
fi
color
verb_ip6
catch_errors
set -e
setting_up_container
network_check
update_os

if [[ $EUID -ne 0 ]]; then
  msg_error "This installer must run as root inside the LXC"
  exit 1
fi
export HOME=/root
WIIM_APP_DIR="/opt/wiimuniversalremote"
WIIM_ENV_FILE="/opt/wiimuniversalremote.env"
WIIM_UNIT_FILE="/etc/systemd/system/wiimuniversalremote.service"
WIIM_VERSION_FILE="$HOME/.wiimuniversalremote"
WIIM_STAGING_VERSION_FILE="$HOME/.wiimuniversalremote-staging"

# A fresh install must not overwrite a previous deployment or configuration.
for WIIM_PATH in "$WIIM_APP_DIR" "$WIIM_ENV_FILE" "$WIIM_UNIT_FILE" \
  "$WIIM_VERSION_FILE" "$WIIM_STAGING_VERSION_FILE" "$WIIM_APP_DIR.staging" \
  "$WIIM_APP_DIR.rollback" /opt/.wiimuniversalremote.transaction /etc/wiimuniversalremote; do
  if [[ -e "$WIIM_PATH" || -L "$WIIM_PATH" ]]; then
    msg_error "Existing WiiM Universal Remote files found: ${WIIM_PATH}"
    exit 1
  fi
done

NODE_VERSION="22" setup_nodejs

msg_info "Creating and validating WiiM Universal Remote system user"
if ! getent group nodejs >/dev/null; then
  groupadd --system nodejs
fi
if ! id -u nextjs >/dev/null 2>&1; then
  useradd --system --gid nodejs --home-dir /nonexistent \
    --no-create-home --shell /usr/sbin/nologin nextjs
fi

WIIM_USER_ENTRY=$(getent passwd nextjs)
WIIM_GROUP_ENTRY=$(getent group nodejs)
IFS=: read -r WIIM_USER_NAME WIIM_USER_PASSWORD WIIM_USER_UID WIIM_USER_GID \
  WIIM_USER_GECOS WIIM_USER_HOME WIIM_USER_SHELL <<<"$WIIM_USER_ENTRY"
IFS=: read -r WIIM_GROUP_NAME WIIM_GROUP_PASSWORD WIIM_GROUP_GID \
  WIIM_GROUP_MEMBERS <<<"$WIIM_GROUP_ENTRY"

if [[ "$WIIM_USER_NAME" != "nextjs" || "$WIIM_GROUP_NAME" != "nodejs" ||
      ! "$WIIM_USER_UID" =~ ^[0-9]+$ || ! "$WIIM_GROUP_GID" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid WiiM Universal Remote system account"
  exit 1
fi
if ((WIIM_USER_UID == 0 || WIIM_USER_UID >= 1000 ||
     WIIM_GROUP_GID == 0 || WIIM_GROUP_GID >= 1000)); then
  msg_error "Unsafe WiiM Universal Remote system account identifiers"
  exit 1
fi
if [[ "$WIIM_USER_GID" != "$WIIM_GROUP_GID" ||
      "$WIIM_USER_HOME" != "/nonexistent" ||
      "$WIIM_USER_SHELL" != "/usr/sbin/nologin" ||
      "$(id -G nextjs)" != "$WIIM_GROUP_GID" ]]; then
  msg_error "Invalid WiiM Universal Remote system account configuration"
  exit 1
fi
if [[ -n "$WIIM_GROUP_MEMBERS" && "$WIIM_GROUP_MEMBERS" != "nextjs" ]]; then
  msg_error "The nodejs group has unexpected members"
  exit 1
fi
WIIM_PASSWORD_STATUS=$(LC_ALL=C passwd -S nextjs)
read -r WIIM_PASSWORD_USER WIIM_PASSWORD_STATE WIIM_PASSWORD_DETAILS <<<"$WIIM_PASSWORD_STATUS"
if [[ "$WIIM_PASSWORD_USER" != "nextjs" || "$WIIM_PASSWORD_STATE" != "L" ]]; then
  msg_error "The nextjs system account password is not locked"
  exit 1
fi
msg_ok "Created and validated WiiM Universal Remote system user"

msg_info "Checking official WiiM Universal Remote version"
if ! WIIM_VERSION=$(get_latest_gh_tag "gthibo/wiim-universal-remote" "v"); then
  msg_error "Unable to retrieve an official WiiM Universal Remote tag"
  exit 1
fi
if [[ ! "$WIIM_VERSION" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  msg_error "Unsupported WiiM Universal Remote version: ${WIIM_VERSION}"
  exit 1
fi
msg_ok "Selected official version: ${WIIM_VERSION}"

# Use the official tag helper with a temporary stamp, not the production stamp.
if ! var_appversion="" fetch_and_deploy_gh_tag \
  "wiimuniversalremote-staging" "gthibo/wiim-universal-remote" \
  "$WIIM_VERSION" "$WIIM_APP_DIR"; then
  msg_error "Unable to deploy the official WiiM Universal Remote source"
  exit 1
fi
if [[ ! -f "$WIIM_STAGING_VERSION_FILE" || -L "$WIIM_STAGING_VERSION_FILE" ||
      "$(<"$WIIM_STAGING_VERSION_FILE")" != "$WIIM_VERSION" ]]; then
  msg_error "WiiM Universal Remote version marker validation failed"
  exit 1
fi
chown root:root "$WIIM_STAGING_VERSION_FILE"
chmod 600 "$WIIM_STAGING_VERSION_FILE"

msg_info "Building WiiM Universal Remote"
if ! (
  cd "$WIIM_APP_DIR" || exit 1
  export NEXT_TELEMETRY_DISABLED=1
  [[ -f package.json && -f package-lock.json ]] || exit 1
  $STD npm ci || exit 1
  $STD npm run build || exit 1
  [[ -s .next/standalone/server.js && -d .next/static && -d public ]] || exit 1
  cp -a .next/static .next/standalone/.next/ || exit 1
  cp -a public .next/standalone/ || exit 1
  rm -rf -- node_modules .next/cache || exit 1
); then
  msg_error "WiiM Universal Remote build failed"
  exit 1
fi
msg_ok "Built WiiM Universal Remote"

msg_info "Setting application permissions"
chown -R root:root "$WIIM_APP_DIR"
chmod -R u=rwX,go=rX "$WIIM_APP_DIR"

WIIM_INTERNAL_VERSION_FILE="$WIIM_APP_DIR/.installed-version"
if [[ -e "$WIIM_INTERNAL_VERSION_FILE" || -L "$WIIM_INTERNAL_VERSION_FILE" ]]; then
  msg_error "Unexpected internal WiiM Universal Remote version marker"
  exit 1
fi
(
  umask 077
  printf '%s\n' "$WIIM_VERSION" >"$WIIM_INTERNAL_VERSION_FILE"
)
chown root:root "$WIIM_INTERNAL_VERSION_FILE"
chmod 600 "$WIIM_INTERNAL_VERSION_FILE"
sync -f "$WIIM_APP_DIR"
msg_ok "Set application permissions and internal version marker"

msg_info "Configuring WiiM Universal Remote"
(
  umask 077
  cat <<'ENV' >"$WIIM_ENV_FILE"
# Optional settings (uncomment and configure as needed).
# REMOTE_TOKEN=
# LOG_REQUESTS=true
# WIIM_CLIENT_CERT_PATH=/etc/wiimuniversalremote/client.crt
# WIIM_CLIENT_KEY_PATH=/etc/wiimuniversalremote/client.key
ENV
)
chown root:root "$WIIM_ENV_FILE"
chmod 600 "$WIIM_ENV_FILE"
# Optional external certificate location, outside of the application tree.
install -d -o root -g nodejs -m 0750 /etc/wiimuniversalremote
msg_ok "Configured WiiM Universal Remote"

msg_info "Creating WiiM Universal Remote service"
cat <<'UNIT' >"$WIIM_UNIT_FILE"
[Unit]
Description=WiiM Universal Remote
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nextjs
Group=nodejs
WorkingDirectory=/opt/wiimuniversalremote/.next/standalone
Environment=NODE_ENV=production
Environment=NEXT_TELEMETRY_DISABLED=1
Environment=PORT=3000
Environment=HOSTNAME=0.0.0.0
EnvironmentFile=/opt/wiimuniversalremote.env
ExecStart=/usr/bin/node /opt/wiimuniversalremote/.next/standalone/server.js
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictSUIDSGID=true
UMask=0027

[Install]
WantedBy=multi-user.target
UNIT
chown root:root "$WIIM_UNIT_FILE"
chmod 644 "$WIIM_UNIT_FILE"
systemctl daemon-reload
systemctl start wiimuniversalremote
msg_ok "Created WiiM Universal Remote service"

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

msg_info "Validating WiiM Universal Remote service health"
if ! wiim_health_check; then
  systemctl stop wiimuniversalremote || true
  msg_error "WiiM Universal Remote service health validation failed"
  exit 1
fi
msg_ok "Validated WiiM Universal Remote service health"
systemctl enable -q wiimuniversalremote

msg_info "Saving validated WiiM Universal Remote version"
sync -f "$WIIM_STAGING_VERSION_FILE"
mv -fT -- "$WIIM_STAGING_VERSION_FILE" "$WIIM_VERSION_FILE"
sync -f "$WIIM_VERSION_FILE"
msg_ok "Installed WiiM Universal Remote ${WIIM_VERSION}"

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

motd_ssh
customize
cleanup_lxc
if ! wiim_configure_login_profile /etc/profile.d/00_lxc-details.sh install; then
  msg_warn "Unable to configure the login profile; application installation completed"
fi
