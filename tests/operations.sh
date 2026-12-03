#!/usr/bin/env bash
set -euo pipefail

# Lifecycle regressions use temporary state and explicit mocks for every system
# boundary. They never invoke the real systemd, UFW, nftables or crontab commands.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk comm; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-operations.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-operations.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

setup_case() {
  export SBM_ROOT="$test_root/$1"
  mkdir -p -- "$SBM_ROOT"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  init_state || return 1
  mkdir -p -- "${SB_BIN%/*}"
  cat >"$SB_BIN" <<'CORE'
#!/usr/bin/env sh
set -eu
[ "$1" = check ] || exit 1
jq -e '(.inbounds | type == "array") and (.route.rules | type == "array")' "$3" >/dev/null
CORE
  chmod 700 "$SB_BIN"
  MOCK_UFW_STATE="$SBM_ROOT/ufw-state"
  : >"$MOCK_UFW_STATE"
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  systemctl() {
    printf 'Unexpected systemctl call: %s\n' "$*" >&2
    return 97
  }
  # shellcheck disable=SC2329
  nft() {
    printf 'Unexpected nft call: %s\n' "$*" >&2
    return 97
  }
  # shellcheck disable=SC2329
  crontab() {
    printf 'Unexpected crontab call: %s\n' "$*" >&2
    return 97
  }
  # shellcheck disable=SC2329
  ufw() { mock_ufw "$@"; }
  # UFW is always an in-memory fixture, including cases with sandbox paths.
  # shellcheck disable=SC2329
  fw_active() { return 0; }
}

mock_ufw_add() {
  local rule="$*"
  if ! grep -Fxq -- "$rule" "$MOCK_UFW_STATE"; then
    printf '%s\n' "$rule" >>"$MOCK_UFW_STATE"
  fi
}

mock_ufw_remove() {
  [[ "${MOCK_UFW_DELETE_FAIL:-0}" == 0 ]] || return 1
  awk -v rule="$*" '$0 != rule' "$MOCK_UFW_STATE" >"$MOCK_UFW_STATE.next" || return 1
  mv -- "$MOCK_UFW_STATE.next" "$MOCK_UFW_STATE"
}

mock_ufw() {
  local kind first second third
  case "$*" in
    status)
      printf 'Status: active\n'
      while read -r kind first second third; do
        case "$kind" in
          allow) printf '%s ALLOW Anywhere\n' "$first" ;;
          allow-comment) printf '%s ALLOW Anywhere # preexisting rule\n' "$first" ;;
          deny) printf '%s DENY Anywhere\n' "$first" ;;
          route) printf '%s %s/%s ALLOW FWD Anywhere\n' "$first" "$second" "$third" ;;
          route-comment) printf '%s %s/%s ALLOW FWD Anywhere # preexisting route\n' "$first" "$second" "$third" ;;
          route-deny) printf '%s %s/%s DENY FWD Anywhere\n' "$first" "$second" "$third" ;;
        esac
      done <"$MOCK_UFW_STATE"
      ;;
    'allow '*) mock_ufw_add allow "$2" ;;
    'delete allow '*) mock_ufw_remove allow "$3" ;;
    'route allow to '*) mock_ufw_add route "$4" "$6" "$8" ;;
    'route delete allow to '*) mock_ufw_remove route "$5" "$7" "$9" ;;
    *)
      printf 'Unexpected UFW call: %s\n' "$*" >&2
      return 97
      ;;
  esac
}

test_stopped_service() {
  # ROOT is only read by service helpers; all systemctl calls stay mocked.
  # shellcheck disable=SC2034
  ROOT=''
  # shellcheck disable=SC2329
  systemctl() {
    case "$*" in
      'stop sing-box') return 0 ;;
      'is-active sing-box')
        printf 'inactive\n'
        return 3
        ;;
      *) return 97 ;;
    esac
  }
  [[ "$(svc_state)" == inactive ]] || return 1
  menu_service stop >/dev/null
}

test_remove_last_firewall_rule() {
  printf '%s\n' '{"inbounds":[]}' | atomic_write "$CONF" || return 1
  record_owned 'etc/sbm/fw.list' || return 1
  printf '41001/tcp\n' >"$ETC/fw.list"
  mock_ufw_add allow 41001/tcp
  # shellcheck disable=SC2329
  fw_active() { return 0; }
  fw_sync >/dev/null || return 1
  [[ ! -s "$MOCK_UFW_STATE" && ! -s "$ETC/fw.list" ]]
}

test_remove_last_route_rule() {
  record_owned 'etc/sbm/fwroute.list' || return 1
  printf 'route 192.0.2.10 443 tcp\n' >"$ETC/fwroute.list"
  mock_ufw_add route 192.0.2.10 443 tcp
  fw_route_sync >/dev/null || return 1
  [[ ! -s "$MOCK_UFW_STATE" && ! -s "$ETC/fwroute.list" ]]
}

test_partial_both_route_is_repaired() {
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"target_host":"192.0.2.10","target_port":443,"network":"tcp_and_udp"}]}' | atomic_write "$RELAY" || return 1
  record_owned 'etc/sbm/fwroute.list' || return 1
  printf 'route 192.0.2.10 443 both\n' >"$ETC/fwroute.list"
  # Simulate an independently removed UDP half of an existing dual rule.
  mock_ufw_add route 192.0.2.10 443 tcp
  fw_route_sync >/dev/null || return 1
  grep -Fxq 'route 192.0.2.10 443 tcp' "$MOCK_UFW_STATE" || return 1
  grep -Fxq 'route 192.0.2.10 443 udp' "$MOCK_UFW_STATE"
}

test_firewall_delete_failure_is_reported() {
  printf '%s\n' '{"inbounds":[{"type":"vless","listen":"::","listen_port":41002}]}' | atomic_write "$CONF" || return 1
  record_owned 'etc/sbm/fw.list' || return 1
  printf '41001/tcp\n' >"$ETC/fw.list"
  mock_ufw_add allow 41001/tcp
  MOCK_UFW_DELETE_FAIL=1
  # shellcheck disable=SC2329
  fw_active() { return 0; }
  if fw_sync >/dev/null 2>&1; then return 1; fi
  grep -Fxq '41001/tcp' "$ETC/fw.list"
}

test_route_delete_failure_is_reported() {
  record_owned 'etc/sbm/fwroute.list' || return 1
  printf 'route 192.0.2.10 443 tcp\n' >"$ETC/fwroute.list"
  mock_ufw_add route 192.0.2.10 443 tcp
  MOCK_UFW_DELETE_FAIL=1
  if fw_route_sync >/dev/null 2>&1; then return 1; fi
  grep -Fxq 'route 192.0.2.10 443 tcp' "$ETC/fwroute.list"
}

assert_rule_absent() {
  local rc
  if "$@"; then return 1; else rc=$?; fi
  [[ "$rc" == 1 ]]
}

test_allow_rules_are_detected() {
  # shellcheck disable=SC2329
  ufw() {
    [[ "$*" == status ]] || return 97
    cat <<'STATUS'
Status: active
41001/tcp ALLOW Anywhere
41002/udp (v6) ALLOW Anywhere (v6)
41003/tcp ALLOW Anywhere # preexisting v4 rule
41004/udp (v6) ALLOW Anywhere (v6) # preexisting v6 rule
192.0.2.10 443/tcp ALLOW FWD Anywhere
STATUS
  }
  fw_exists 41001/tcp && fw_exists 41002/udp && fw_exists 41003/tcp && fw_exists 41004/udp || return 1
  fw_route_exists 192.0.2.10 443 tcp
}

test_deny_is_not_allow() {
  printf '%s\n' 'deny 41001/tcp' 'route-deny 192.0.2.10 443 tcp' >"$MOCK_UFW_STATE"
  assert_rule_absent fw_exists 41001/tcp || return 1
  assert_rule_absent fw_route_exists 192.0.2.10 443 tcp
}

test_wrong_direction_or_source_is_not_allow() {
  # shellcheck disable=SC2329
  ufw() {
    [[ "$*" == status ]] || return 97
    cat <<'STATUS'
Status: active
41001/tcp ALLOW OUT Anywhere
41002/tcp ALLOW FWD Anywhere
41003/tcp ALLOW 198.51.100.8
192.0.2.10 443/tcp ALLOW FWD 198.51.100.8
192.0.2.20 443/tcp ALLOW OUT Anywhere
STATUS
  }
  assert_rule_absent fw_exists 41001/tcp || return 1
  assert_rule_absent fw_exists 41002/tcp || return 1
  assert_rule_absent fw_exists 41003/tcp || return 1
  assert_rule_absent fw_route_exists 192.0.2.10 443 tcp || return 1
  assert_rule_absent fw_route_exists 192.0.2.20 443 tcp
}

test_commented_preexisting_rules_are_preserved() {
  printf '%s\n' '{"inbounds":[{"type":"vless","listen":"::","listen_port":41001}]}' | atomic_write "$CONF" || return 1
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"target_host":"192.0.2.10","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  mock_ufw_add allow-comment 41001/tcp
  mock_ufw_add route-comment 192.0.2.10 443 tcp
  fw_sync >/dev/null || return 1
  [[ ! -s "$ETC/fw.list" && ! -s "$ETC/fwroute.list" ]] || return 1
  printf '%s\n' '{"inbounds":[]}' | atomic_write "$CONF" || return 1
  printf '%s\n' '{"routes":[],"forwards":[]}' | atomic_write "$RELAY" || return 1
  fw_sync >/dev/null || return 1
  grep -Fxq 'allow-comment 41001/tcp' "$MOCK_UFW_STATE" || return 1
  grep -Fxq 'route-comment 192.0.2.10 443 tcp' "$MOCK_UFW_STATE"
}

test_firewall_query_failure_is_reported() {
  local rc
  printf '%s\n' '{"inbounds":[{"type":"vless","listen":"::","listen_port":41001}]}' | atomic_write "$CONF" || return 1
  # shellcheck disable=SC2329
  ufw() { return 97; }
  if fw_exists 41001/tcp; then return 1; else rc=$?; fi
  [[ "$rc" == 2 ]] || return 1
  if fw_route_exists 192.0.2.10 443 tcp; then return 1; else rc=$?; fi
  [[ "$rc" == 2 ]] || return 1
  ! fw_sync >/dev/null 2>&1
}

test_preexisting_firewall_rule_is_preserved() {
  printf '%s\n' '{"inbounds":[{"type":"vless","listen":"::","listen_port":41001}]}' | atomic_write "$CONF" || return 1
  mock_ufw_add allow 41001/tcp
  # shellcheck disable=SC2329
  fw_active() { return 0; }
  fw_sync >/dev/null || return 1
  [[ ! -s "$ETC/fw.list" ]] || return 1
  printf '%s\n' '{"inbounds":[]}' | atomic_write "$CONF" || return 1
  fw_sync >/dev/null || return 1
  grep -Fxq 'allow 41001/tcp' "$MOCK_UFW_STATE"
}

test_preexisting_route_rule_is_preserved() {
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"target_host":"192.0.2.10","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  mock_ufw_add route 192.0.2.10 443 tcp
  fw_route_sync >/dev/null || return 1
  [[ ! -s "$ETC/fwroute.list" ]] || return 1
  printf '%s\n' '{"routes":[],"forwards":[]}' | atomic_write "$RELAY" || return 1
  fw_route_sync >/dev/null || return 1
  grep -Fxq 'route 192.0.2.10 443 tcp' "$MOCK_UFW_STATE"
}

test_both_to_tcp_keeps_tcp() {
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"target_host":"192.0.2.10","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  record_owned 'etc/sbm/fwroute.list' || return 1
  printf 'route 192.0.2.10 443 both\n' >"$ETC/fwroute.list"
  mock_ufw_add route 192.0.2.10 443 tcp
  mock_ufw_add route 192.0.2.10 443 udp
  fw_route_sync >/dev/null || return 1
  [[ "$(cat "$MOCK_UFW_STATE")" == 'route 192.0.2.10 443 tcp' ]]
}

test_tcp_to_both_keeps_tcp() {
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"target_host":"192.0.2.10","target_port":443,"network":"tcp_and_udp"}]}' | atomic_write "$RELAY" || return 1
  record_owned 'etc/sbm/fwroute.list' || return 1
  printf 'route 192.0.2.10 443 tcp\n' >"$ETC/fwroute.list"
  mock_ufw_add route 192.0.2.10 443 tcp
  fw_route_sync >/dev/null || return 1
  grep -Fxq 'route 192.0.2.10 443 tcp' "$MOCK_UFW_STATE" || return 1
  grep -Fxq 'route 192.0.2.10 443 udp' "$MOCK_UFW_STATE"
}

test_nft_failure_restores_firewall_target() {
  local before_relay fail_once
  fail_once="$SBM_ROOT/fail-next-nft"
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"tag":"fwd-41003","listen_port":41003,"target_host":"192.0.2.10","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  # shellcheck disable=SC2329
  fw_active() { return 0; }
  # shellcheck disable=SC2329
  nft_sync() {
    if [[ -f "$fail_once" ]]; then
      rm -- "$fail_once"
      return 1
    fi
    return 0
  }
  rebuild_config >/dev/null || return 1
  before_relay=$(jq -cS . "$RELAY")
  backup_state "$RELAY" || return 1
  jq '.forwards[0].target_host="192.0.2.20"' "$RELAY" | atomic_write "$RELAY" || return 1
  : >"$fail_once"
  if rebuild_config >/dev/null 2>&1; then return 1; fi
  if [[ -f "$RELAY.bak" ]]; then restore_state "$RELAY.bak" "$RELAY" || return 1; fi
  [[ "$(jq -cS . "$RELAY")" == "$before_relay" ]] || return 1
  [[ "$(cat "$MOCK_UFW_STATE")" == 'route 192.0.2.10 443 tcp' ]]
}

test_failed_rebuild_restores_forward_target() {
  local before_config before_relay applied failed_once
  applied="$SBM_ROOT/applied-forward-target"
  failed_once="$SBM_ROOT/fail-next-firewall"
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"tag":"fwd-41003","listen_port":41003,"target_host":"192.0.2.10","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  # Model independent firewall and nft application without touching the host.
  # shellcheck disable=SC2329
  fw_sync() {
    if [[ -f "$failed_once" ]]; then
      rm -- "$failed_once"
      return 1
    fi
    return 0
  }
  # shellcheck disable=SC2329
  nft_sync() { jq -r '.forwards[0].target_host' "$RELAY" >"$applied"; }
  rebuild_config >/dev/null || return 1
  before_config=$(jq -cS . "$CONF")
  before_relay=$(jq -cS . "$RELAY")
  backup_state "$RELAY" || return 1
  jq '.forwards[0].target_host="192.0.2.20"' "$RELAY" | atomic_write "$RELAY" || return 1
  : >"$failed_once"
  if rebuild_config >/dev/null 2>&1; then return 1; fi
  # Match the production CRUD caller's recovery, if the implementation has not
  # already consumed this backup while restoring dependent system resources.
  if [[ -f "$RELAY.bak" ]]; then restore_state "$RELAY.bak" "$RELAY" || return 1; fi
  [[ "$(jq -cS . "$CONF")" == "$before_config" ]] || return 1
  [[ "$(jq -cS . "$RELAY")" == "$before_relay" ]] || return 1
  [[ "$(cat "$applied")" == 192.0.2.10 ]]
}

test_domain_forwarding_uses_one_resolution() {
  local dns_calls nft_applied
  dns_calls="$SBM_ROOT/dns-calls"
  nft_applied="$SBM_ROOT/nft-applied"
  : >"$dns_calls"
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"tag":"fwd-41004","listen_port":41004,"target_host":"target.example","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  # Paths were already bound to the private fixture; system calls stay mocked.
  # shellcheck disable=SC2034
  ROOT=''
  # shellcheck disable=SC2329
  systemctl() { return 0; }
  # shellcheck disable=SC2329
  sleep() { :; }
  # shellcheck disable=SC2329
  verify_listeners() { return 0; }
  # shellcheck disable=SC2329
  getent() {
    [[ "$*" == 'ahostsv4 target.example' ]] || return 97
    if [[ -s "$dns_calls" ]]; then
      printf '192.0.2.20 STREAM target.example\n'
    else printf '192.0.2.10 STREAM target.example\n'; fi
    printf 'resolution\n' >>"$dns_calls"
  }
  # shellcheck disable=SC2329
  nft() {
    case "$*" in
      'list table ip sbm_fwd') [[ -f "$nft_applied" ]] ;;
      'delete table ip sbm_fwd') rm -f -- "$nft_applied" ;;
      '-f '*) cp -- "$2" "$nft_applied" ;;
      *) return 97 ;;
    esac
  }
  rebuild_config >/dev/null || return 1
  [[ "$(wc -l <"$dns_calls")" -eq 1 ]] || return 1
  grep -Fxq 'route 192.0.2.10 443 tcp' "$MOCK_UFW_STATE" || return 1
  grep -Fq 'dnat to 192.0.2.10:443' "$nft_applied" || return 1
  [[ "$(jq -r '.forwards[0].target_host' "$RELAY")" == target.example ]]
}

test_unresolvable_target_is_rejected() {
  local nft_called
  nft_called="$SBM_ROOT/nft-called"
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"tag":"fwd-41005","listen_port":41005,"target_host":"missing.example","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  # shellcheck disable=SC2329
  getent() { return 2; }
  # shellcheck disable=SC2329
  nft_sync() {
    : >"$nft_called"
    return 0
  }
  if rebuild_config >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$nft_called" && ! -s "$MOCK_UFW_STATE" ]]
}

test_ipv6_nft_target_is_rejected() {
  local nft_called
  nft_called="$SBM_ROOT/nft-called"
  printf '%s\n' '{"dns":"cf","fw_engine":"nft"}' | atomic_write "$META" || return 1
  printf '%s\n' '{"routes":[],"forwards":[{"tag":"fwd-41006","listen_port":41006,"target_host":"2001:db8::1","target_port":443,"network":"tcp"}]}' | atomic_write "$RELAY" || return 1
  # shellcheck disable=SC2329
  nft_sync() {
    : >"$nft_called"
    return 0
  }
  if rebuild_config >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$nft_called" && ! -s "$MOCK_UFW_STATE" ]]
}

passed=0
failed=0
run_test() {
  local name="$1" fn="$2" log="$test_root/$1.log"
  if (setup_case "$name" && "$fn") >"$log" 2>&1; then
    printf 'PASS %s\n' "$name"
    ((passed += 1))
  else
    printf 'FAIL %s\n' "$name" >&2
    ((failed += 1))
  fi
}

run_test stopped_service test_stopped_service
run_test remove_last_firewall_rule test_remove_last_firewall_rule
run_test remove_last_route_rule test_remove_last_route_rule
run_test partial_both_route_is_repaired test_partial_both_route_is_repaired
run_test firewall_delete_failure_is_reported test_firewall_delete_failure_is_reported
run_test route_delete_failure_is_reported test_route_delete_failure_is_reported
run_test allow_rules_are_detected test_allow_rules_are_detected
run_test deny_is_not_allow test_deny_is_not_allow
run_test wrong_direction_or_source_is_not_allow test_wrong_direction_or_source_is_not_allow
run_test commented_preexisting_rules_are_preserved test_commented_preexisting_rules_are_preserved
run_test firewall_query_failure_is_reported test_firewall_query_failure_is_reported
run_test preexisting_firewall_rule_is_preserved test_preexisting_firewall_rule_is_preserved
run_test preexisting_route_rule_is_preserved test_preexisting_route_rule_is_preserved
run_test both_to_tcp_keeps_tcp test_both_to_tcp_keeps_tcp
run_test tcp_to_both_keeps_tcp test_tcp_to_both_keeps_tcp
run_test nft_failure_restores_firewall_target test_nft_failure_restores_firewall_target
run_test failed_rebuild_restores_forward_target test_failed_rebuild_restores_forward_target
run_test domain_forwarding_uses_one_resolution test_domain_forwarding_uses_one_resolution
run_test unresolvable_target_is_rejected test_unresolvable_target_is_rejected
run_test ipv6_nft_target_is_rejected test_ipv6_nft_target_is_rejected
printf '%s passed; %s failed (isolated operations tests, mocked system commands).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
