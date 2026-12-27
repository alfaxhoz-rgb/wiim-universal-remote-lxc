#!/usr/bin/env bash
# Offline Linux health-check tests. No real service, network or root access.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
ct="$repo_dir/ct/wiimuniversalremote.sh"
installer="$repo_dir/install/wiimuniversalremote-install.sh"
extract_health() {
  sed -n '/^function wiim_health_check() {$/,/^}$/p' "$1"
}
extract_health "$ct" >"$test_dir/health.sh"
extract_health "$installer" >"$test_dir/install-health.sh"
test -s "$test_dir/health.sh"
cmp "$test_dir/health.sh" "$test_dir/install-health.sh"
source "$test_dir/health.sh"

# Mock only the external commands; file counters survive command substitutions.
systemctl() {
  case "$*" in
    'is-active --quiet wiimuniversalremote')
      printf 'active\n' >>"$test_dir/service.log"
      local calls
      calls=$(wc -l <"$test_dir/service.log")
      case "$MODE" in
        inactive) return 1 ;;
        drops) (( calls % 2 == 1 )) ;;
        *) return 0 ;;
      esac ;;
    'stop wiimuniversalremote') printf 'stop\n' >>"$test_dir/actions.log" ;;
    'enable -q wiimuniversalremote') printf 'enable\n' >>"$test_dir/actions.log" ;;
    *) printf 'unexpected systemctl: %s\n' "$*" >>"$test_dir/unexpected"; return 1 ;;
  esac
}
curl() {
  local calls
  if [[ "$#" != 13 || "$*" != "--noproxy * --connect-timeout 2 --max-time 5 --silent --show-error --output /dev/null --write-out %{http_code} http://127.0.0.1:3000/api/health" ]]; then
    printf 'unexpected curl: %s\n' "$*" >>"$test_dir/unexpected"
    return 99
  fi
  printf 'curl\n' >>"$test_dir/curl.log"
  calls=$(wc -l <"$test_dir/curl.log")
  case "$MODE" in
    transient)
      if ((calls == 1)); then printf 'curl: (7) Failed to connect\n' >&2; printf '000'; return 7; fi
      if ((calls == 2)); then printf '503'; return 0; fi ;;
    connection_failure) printf 'curl: (7) Failed to connect\n' >&2; printf '000'; return 7 ;;
    http_failure) printf '503'; return 0 ;;
    error_with_200) printf '200'; return 7 ;;
  esac
  printf '200'
}
sleep() {
  [[ "$*" == 2 ]] || { printf 'unexpected sleep: %s\n' "$*" >>"$test_dir/unexpected"; return 1; }
  printf 'sleep\n' >>"$test_dir/sleep.log"
}
msg_info() { :; }
msg_ok() { :; }
msg_error() { printf '%s\n' "$*" >&2; }
passed=0
pass() { printf 'PASS %s\n' "$1"; passed=$((passed + 1)); }
new_case() {
  MODE="$1"
  for file in service.log curl.log sleep.log actions.log unexpected out err; do : >"$test_dir/$file"; done
}
counts() {
  [[ $(wc -l <"$test_dir/curl.log") -eq "$1" ]]
  [[ $(wc -l <"$test_dir/service.log") -eq "$2" ]]
  [[ $(wc -l <"$test_dir/sleep.log") -eq "$3" ]]
  [[ ! -s "$test_dir/unexpected" ]]
}
success() {
  wiim_health_check >"$test_dir/out" 2>"$test_dir/err"
  [[ ! -s "$test_dir/out" && ! -s "$test_dir/err" ]]
}
failure() {
  if wiim_health_check >"$test_dir/out" 2>"$test_dir/err"; then return 1; fi
  [[ ! -s "$test_dir/out" ]]
  [[ $(grep -c 'health check failed after 15 attempts:' "$test_dir/err") -eq 1 ]]
  grep -Fq "$1" "$test_dir/err"
}

new_case healthy
success
counts 1 2 0
pass 'HTTP 200 and active service succeed immediately'

new_case transient
success
counts 3 4 2
pass 'transient connection refusal and HTTP 503 are silent, then recover'

new_case connection_failure
failure 'curl exit 7: curl: (7) Failed to connect'
counts 15 15 14
[[ $(grep -c 'Failed to connect' "$test_dir/err") -eq 1 ]]
pass 'persistent curl error is reported once after all retries'

new_case http_failure
failure 'HTTP status 503 (expected 200)'
counts 15 15 14
pass 'non-200 status remains a failure after 15 attempts'

new_case inactive
failure 'systemd service is not active before the HTTP check'
counts 0 15 14
pass 'inactive service cannot pass and skips HTTP probes'

new_case drops
failure 'systemd service is not active after HTTP 200'
counts 15 30 14
pass 'HTTP 200 is insufficient if service stops after the probe'

new_case error_with_200
failure 'curl exit 7: 200'
counts 15 15 14
pass 'HTTP 200 with a failing curl exit status cannot pass'

# Exercise the real installation decision block without starting or installing
# anything. Only the mocks above are called.
sed -n '/^msg_info "Validating WiiM Universal Remote service health"$/,/^systemctl enable -q wiimuniversalremote$/p' "$installer" >"$test_dir/install-decision.sh"
test -s "$test_dir/install-decision.sh"
new_case transient
(source "$test_dir/install-decision.sh") >"$test_dir/out" 2>"$test_dir/err"
counts 3 4 2
[[ ! -s "$test_dir/err" ]]
[[ $(cat "$test_dir/actions.log") == enable ]]
pass 'installer enables service only after successful health validation'

new_case connection_failure
rc=0
(source "$test_dir/install-decision.sh") >"$test_dir/out" 2>"$test_dir/err" || rc=$?
[[ "$rc" == 1 ]]
counts 15 15 14
[[ $(cat "$test_dir/actions.log") == stop ]]
grep -Fq 'WiiM Universal Remote service health validation failed' "$test_dir/err"
grep -Fq 'curl exit 7:' "$test_dir/err"
pass 'installer stops failed service and retains final error diagnostic'

printf '%s health-check simulations passed.\n' "$passed"
