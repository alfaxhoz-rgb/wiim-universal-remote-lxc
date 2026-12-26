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

msg_info "Validating WiiM Universal Remote service health"
WIIM_HEALTHY=0
for ((WIIM_ATTEMPT = 1; WIIM_ATTEMPT <= 15; WIIM_ATTEMPT++)); do
  if systemctl is-active --quiet wiimuniversalremote &&
     WIIM_HTTP_STATUS=$(curl --noproxy '*' --connect-timeout 2 --max-time 5 \
       --silent --show-error --output /dev/null --write-out '%{http_code}' \
       http://127.0.0.1:3000/api/health) &&
     [[ "$WIIM_HTTP_STATUS" == "200" ]] &&
     systemctl is-active --quiet wiimuniversalremote; then
    WIIM_HEALTHY=1
    break
  fi
  if ((WIIM_ATTEMPT < 15)); then sleep 2; fi
done
if [[ "$WIIM_HEALTHY" != "1" ]]; then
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

motd_ssh
customize
cleanup_lxc
