#!/usr/bin/env bash
# Local transaction simulation. Requires Bash 4+ and GNU/Linux utilities.
# No Proxmox, network, real service, elevated access or application build.
set -euo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_dir/ct/wiimuniversalremote.sh"
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT

# Source only the helper definitions; the Community Scripts bootstrap and the
# actual update entry point are deliberately not executed.
awk '/^function wiim_valid_version\(\)/ { copy=1 }
     /^function update_script\(\)/ { copy=0 }
     copy' "$script" >"$test_dir/helpers.sh"
source "$test_dir/helpers.sh"

msg_info() { :; }
msg_ok() { :; }
msg_warn() { :; }
msg_error() { printf '%s\n' "$*" >&2; }
version_gt() {
  test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}
sleep() { :; }

# Simulate root ownership while keeping actual permission bits and using real
# rename, sync, rm and file creation on an isolated temporary filesystem.
stat() {
  local args=("$@") fmt="$2" file="${*: -1}"
  case "$fmt" in
    '%u:%g:%a') printf '0:0:%s\n' "$(command stat -c '%a' -- "$file")" ;;
    '%u:%g') printf '0:0\n' ;;
    *) command stat "${args[@]}" ;;
  esac
}
chown() { :; }
install() {
  # The production script requests root ownership. The test is unprivileged.
  local -a filtered=()
  while (($#)); do
    case "$1" in
      -o|-g) shift 2 ;;
      *) filtered+=("$1"); shift ;;
    esac
  done
  command install "${filtered[@]}"
}

systemctl() {
  case "$1" in
    stop)  printf 'stop\n' >>"$test_dir/service.log"; SERVICE_ACTIVE=0 ;;
    start)
      [[ -s "$WIIM_APP_DIR/.next/standalone/server.js" ]] || return 1
      printf 'start\n' >>"$test_dir/service.log"
      SERVICE_ACTIVE=1
      ;;
    is-active) [[ $SERVICE_ACTIVE == 1 ]] ;;
    *) return 1 ;;
  esac
}
curl() {
  local current
  current=$(<"$WIIM_APP_DIR/.installed-version") || return 1
  [[ "$*" == *--noproxy* && "${*: -1}" == http://127.0.0.1:3000/api/health ]] || return 1
  if [[ "$current" == "$CURL_FAILURE_VERSION" ]]; then
    printf 'curl: (7) Failed to connect\n' >&2
    printf '000'
    return 7
  fi
  if [[ "$current" == "$UNHEALTHY_VERSION" ]]; then printf '503'; else printf '200'; fi
}
fetch_and_deploy_gh_tag() {
  [[ "$1" == 'wiimuniversalremote-staging' &&
     "$2" == 'gthibo/wiim-universal-remote' &&
     "$3" == 'v0.1.4' && "$4" == "$WIIM_STAGING_DIR" &&
     -z "${var_appversion:-}" ]] || return 1
  mkdir -p "$4/public"
  touch "$4/package.json" "$4/package-lock.json" "$4/public/mock.png"
  printf '%s\n' "$3" >"$WIIM_STAGE_VERSION_FILE"
}
npm() {
  case "$*" in
    ci) mkdir -p node_modules ;;
    'run build')
      [[ ${FAIL_BUILD:-0} == 0 ]] || return 1
      mkdir -p .next/standalone/.next .next/static .next/cache
      printf 'simulated server\n' > .next/standalone/server.js
      ;;
    *) return 1 ;;
  esac
}
STD=""
previous=v0.1.3
target=v0.1.4

new_case() {
  rm -rf -- "$test_dir/case"
  mkdir -p "$test_dir/case/root" "$test_dir/case/opt"
  HOME="$test_dir/case/root"
  WIIM_PARENT="$test_dir/case/opt"
  WIIM_APP_DIR="$WIIM_PARENT/wiimuniversalremote"
  WIIM_STAGING_DIR="$WIIM_APP_DIR.staging"
  WIIM_ROLLBACK_DIR="$WIIM_APP_DIR.rollback"
  WIIM_TX_FILE="$WIIM_PARENT/.wiimuniversalremote.transaction"
  WIIM_VERSION_FILE="$HOME/.wiimuniversalremote"
  WIIM_STAGE_VERSION_FILE="$HOME/.wiimuniversalremote-staging"
  SERVICE_ACTIVE=1
  UNHEALTHY_VERSION=""
  CURL_FAILURE_VERSION=""
  FAIL_BUILD=0
  : >"$test_dir/service.log"
  make_app "$WIIM_APP_DIR" "$previous"
  make_app "$WIIM_STAGING_DIR" "$target"
  wiim_write_version "$WIIM_VERSION_FILE" "$previous"
  wiim_write_version "$WIIM_STAGE_VERSION_FILE" "$target"
}
make_app() {
  mkdir -p "$1/.next/standalone/.next/static" "$1/.next/standalone/public"
  printf 'simulated server\n' >"$1/.next/standalone/server.js"
  wiim_write_version "$1/.installed-version" "$2"
}
assert_installed() {
  wiim_validate_app_version "$WIIM_APP_DIR" "$1"
  [[ "$(wiim_read_version "$WIIM_VERSION_FILE")" == "$1" ]]
  [[ ! -e "$WIIM_TX_FILE" && ! -e "$WIIM_ROLLBACK_DIR" ]]
  systemctl is-active --quiet wiimuniversalremote
}
passed=0
pass() { printf 'PASS %s\n' "$1"; passed=$((passed + 1)); }
reject() { if "$@"; then printf 'FAIL: unexpectedly succeeded: %s\n' "$*" >&2; exit 1; fi; }

new_case
wiim_switch_version "$previous" "$target"
wiim_finalize_transaction
assert_installed "$target"
[[ ! -e "$WIIM_STAGING_DIR" && ! -e "$WIIM_STAGE_VERSION_FILE" ]]
pass 'successful transaction and cleanup'

new_case
UNHEALTHY_VERSION="$target"
reject wiim_switch_version "$previous" "$target"
wiim_recover_transaction
assert_installed "$previous"
pass 'HTTP 503 triggers restoration of previous release'

new_case
CURL_FAILURE_VERSION="$target"
reject wiim_switch_version "$previous" "$target" 2>"$test_dir/health-failure.log"
[[ $(grep -c 'health check failed after 15 attempts:' "$test_dir/health-failure.log") -eq 1 ]]
grep -Fq 'curl exit 7: curl: (7) Failed to connect' "$test_dir/health-failure.log"
wiim_recover_transaction
assert_installed "$previous"
pass 'persistent connection failure reports once and triggers rollback'

new_case
wiim_write_transaction PREPARED "$previous" "$target"
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption before stopping production'

new_case
wiim_write_transaction SWITCHING "$previous" "$target"
systemctl stop wiimuniversalremote
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption after service stop'

new_case
wiim_write_transaction SWITCHING "$previous" "$target"
systemctl stop wiimuniversalremote
mv -T "$WIIM_APP_DIR" "$WIIM_ROLLBACK_DIR"
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption after moving old tree'

new_case
wiim_write_transaction SWITCHING "$previous" "$target"
mv -T "$WIIM_APP_DIR" "$WIIM_ROLLBACK_DIR"
mv -T "$WIIM_STAGING_DIR" "$WIIM_APP_DIR"
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption after promoting candidate'

new_case
wiim_write_transaction TESTING "$previous" "$target"
mv -T "$WIIM_APP_DIR" "$WIIM_ROLLBACK_DIR"
mv -T "$WIIM_STAGING_DIR" "$WIIM_APP_DIR"
wiim_write_version "$WIIM_VERSION_FILE" "$target"
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption after external version stamp, before commit'

new_case
wiim_write_transaction ROLLING_BACK "$previous" "$target"
wiim_recover_transaction
assert_installed "$previous"
pass 'interruption during restoration, old tree already in place'

new_case
wiim_switch_version "$previous" "$target"
wiim_recover_transaction
assert_installed "$target"
pass 'resume committed update'

new_case
wiim_switch_version "$previous" "$target"
wiim_write_transaction CLEANING "$previous" "$target"
rm -f "$WIIM_ROLLBACK_DIR/.installed-version"
wiim_recover_transaction
assert_installed "$target"
pass 'resume partial deletion of obsolete release'

new_case
wiim_switch_version "$previous" "$target"
UNHEALTHY_VERSION="$target"
reject wiim_finalize_transaction
[[ -d "$WIIM_ROLLBACK_DIR" && -f "$WIIM_TX_FILE" ]]
pass 'unhealthy committed release retains backup'

new_case
wiim_write_version "$WIIM_STAGING_DIR/.installed-version" v9.9.9
reject wiim_switch_version "$previous" "$target"
assert_installed "$previous"
[[ ! -s "$test_dir/service.log" ]]
pass 'candidate version mismatch refused before service stop'

new_case
mv -T "$WIIM_STAGING_DIR" "$WIIM_ROLLBACK_DIR"
reject wiim_recover_transaction
[[ -d "$WIIM_ROLLBACK_DIR" ]]
pass 'unexplained rollback tree preserved'

new_case
wiim_write_transaction SWITCHING "$previous" "$target"
chmod 644 "$WIIM_TX_FILE"
reject wiim_recover_transaction
[[ -f "$WIIM_TX_FILE" && ! -s "$test_dir/service.log" ]]
pass 'unsafe journal permissions refused'

new_case
rm -rf "$WIIM_STAGING_DIR"
ln -s "$WIIM_APP_DIR" "$WIIM_STAGING_DIR"
reject wiim_recover_transaction
[[ -L "$WIIM_STAGING_DIR" ]]
pass 'symlink staging path refused'

new_case
FAIL_BUILD=1
reject wiim_prepare_staging "$target"
assert_installed "$previous"
[[ ! -s "$test_dir/service.log" ]]
wiim_remove_staging
pass 'simulated build failure leaves production untouched'

new_case
var_appversion='v9.9.9'
wiim_prepare_staging "$target"
wiim_validate_app_version "$WIIM_STAGING_DIR" "$target"
[[ "$(wiim_read_version "$WIIM_VERSION_FILE")" == "$previous" ]]
[[ ! -s "$test_dir/service.log" ]]
pass 'staging uses official explicit tag and independent stamp'

reject wiim_valid_version v0.1.4-rc1
reject wiim_valid_version main
reject wiim_newer_version v0.1.2 v0.1.3
reject wiim_newer_version v0.1.3 v0.1.3
pass 'pre-release, branch, downgrade and same-version rejected'

printf '%s simulations passed.\n' "$passed"
