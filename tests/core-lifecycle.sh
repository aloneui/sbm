#!/usr/bin/env bash
set -euo pipefail
umask 077

# Candidate executables and every system boundary are local fixtures. These
# tests never download a release or control a host service/firewall.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-core-lifecycle.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-core-lifecycle.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

write_fake_core() {
  local destination="$1" version="$2"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'version=%q\n' "$version"
    cat <<'CORE'
case "${1:-}" in
  version) printf 'sing-box version %s\n' "$version" ;;
  check)
    [[ "${CORE_REJECT_CHECK:-0}" == 0 ]] || exit 42
    [[ "$2" == -c && -f "$3" ]]
    ;;
  *) exit 97 ;;
esac
CORE
  } >"$destination"
  chmod 700 "$destination"
}

setup_case() {
  export SBM_ROOT="$test_root/$1"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  init_state || return 1
  mkdir -p -- "${SB_BIN%/*}" "${UNIT%/*}"
  write_fake_core "$SB_BIN" 1.13.0 || return 1
  printf '[Unit]\nDescription=sing-box service (managed by sbm)\n# previous fixture\n' >"$UNIT"
  printf '%s\n' '{"inbounds":[]}' | atomic_write "$CONF" || return 1
  record_owned 'usr/local/bin/sing-box' || return 1
  record_owned 'etc/systemd/system/sing-box.service' || return 1
  record_owned 'etc/sing-box/config.json' || return 1
  candidate="$SBM_ROOT/candidate"
  write_fake_core "$candidate" 1.14.4 || return 1
  core_calls="$SBM_ROOT/system-calls"
  : >"$core_calls"
  cp -p -- "$SB_BIN" "$SBM_ROOT/before-binary"
  cp -p -- "$UNIT" "$SBM_ROOT/before-unit"
  cp -p -- "$OWNED" "$SBM_ROOT/before-owned"
  CORE_ACTIVE=active
  CORE_ENABLED=enabled
  CORE_RESTART_FAIL=0
  CORE_ENABLE_FAIL=0
  CORE_RELOAD_FAIL=0
  CORE_LISTENER_FAIL=0
  CORE_FOREIGN_UNIT=0
  export CORE_REJECT_CHECK=0
  # Paths above stay bound to the private fixture; system calls below are mocks.
  # shellcheck disable=SC2034
  ROOT=''
  # shellcheck disable=SC2329
  systemctl() { mock_systemctl "$@"; }
  # shellcheck disable=SC2329
  sleep() { :; }
  # shellcheck disable=SC2329
  verify_listeners() {
    printf 'listeners\n' >>"$core_calls"
    if [[ "$CORE_LISTENER_FAIL" -gt 0 ]]; then
      CORE_LISTENER_FAIL=$((CORE_LISTENER_FAIL - 1))
      return 1
    fi
    return 0
  }
  # shellcheck disable=SC2329
  curl() { return 97; }
  # shellcheck disable=SC2329
  ufw() { return 97; }
  # shellcheck disable=SC2329
  nft() { return 97; }
  # shellcheck disable=SC2329
  crontab() { return 97; }
}

mock_systemctl() {
  printf '%s\n' "$*" >>"$core_calls"
  case "$*" in
    'is-active sing-box')
      printf '%s\n' "$CORE_ACTIVE"
      [[ "$CORE_ACTIVE" == active ]]
      ;;
    'is-active --quiet sing-box') [[ "$CORE_ACTIVE" == active ]] ;;
    'is-enabled sing-box')
      printf '%s\n' "$CORE_ENABLED"
      [[ "$CORE_ENABLED" == enabled ]]
      ;;
    'show -p FragmentPath --value sing-box')
      if [[ "$CORE_FOREIGN_UNIT" == 1 ]]; then
        printf '/usr/lib/systemd/system/sing-box.service\n'
      elif [[ -f "$UNIT" ]]; then printf '%s\n' "$UNIT"; fi
      ;;
    'show -p LoadState --value sing-box')
      if [[ -f "$UNIT" ]]; then printf 'loaded\n'; else printf 'not-found\n'; fi
      ;;
    daemon-reload)
      if [[ "$CORE_RELOAD_FAIL" -gt 0 ]]; then
        CORE_RELOAD_FAIL=$((CORE_RELOAD_FAIL - 1))
        return 1
      fi
      ;;
    'enable sing-box')
      if [[ "$CORE_ENABLE_FAIL" -gt 0 ]]; then
        CORE_ENABLE_FAIL=$((CORE_ENABLE_FAIL - 1))
        return 1
      fi
      CORE_ENABLED=enabled
      ;;
    'disable sing-box') CORE_ENABLED=disabled ;;
    'restart sing-box')
      if [[ "$CORE_RESTART_FAIL" -gt 0 ]]; then
        CORE_RESTART_FAIL=$((CORE_RESTART_FAIL - 1))
        CORE_ACTIVE=failed
        return 1
      fi
      CORE_ACTIVE=active
      ;;
    *)
      printf 'Unexpected systemctl invocation\n' >&2
      return 97
      ;;
  esac
}

assert_old_files() {
  cmp -s -- "$SB_BIN" "$SBM_ROOT/before-binary" || return 1
  cmp -s -- "$UNIT" "$SBM_ROOT/before-unit" || return 1
  cmp -s -- "$OWNED" "$SBM_ROOT/before-owned"
}

test_mismatched_version_rejected() {
  write_fake_core "$candidate" 1.14.3 || return 1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ ! -s "$core_calls" ]]
}

test_incompatible_config_rejected() {
  CORE_REJECT_CHECK=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ ! -s "$core_calls" ]]
}

test_active_upgrade_restarts() {
  core_apply_candidate "$candidate" 1.14.4 || return 1
  [[ "$(core_version)" == 1.14.4 && "$CORE_ACTIVE" == active ]] || return 1
  [[ "$(grep -Fxc 'restart sing-box' "$core_calls")" == 1 ]] || return 1
  grep -Fxq listeners "$core_calls" || return 1
  ! grep -Eq '^(enable|disable) ' "$core_calls"
}

test_inactive_upgrade_stays_stopped() {
  CORE_ACTIVE=inactive
  CORE_ENABLED=disabled
  core_apply_candidate "$candidate" 1.14.4 || return 1
  [[ "$(core_version)" == 1.14.4 && "$CORE_ACTIVE" == inactive && "$CORE_ENABLED" == disabled ]] || return 1
  ! grep -Eq '^(start|restart|enable|disable) ' "$core_calls"
}

prepare_new_install() {
  rm -- "$SB_BIN" "$UNIT" "$CONF"
  unrecord_owned 'usr/local/bin/sing-box' || return 1
  unrecord_owned 'etc/systemd/system/sing-box.service' || return 1
  unrecord_owned 'etc/sing-box/config.json' || return 1
  cp -p -- "$OWNED" "$SBM_ROOT/before-owned"
  CORE_ACTIVE=inactive
  CORE_ENABLED=not-found
}

test_new_install_waits_for_configuration() {
  prepare_new_install || return 1
  core_apply_candidate "$candidate" 1.14.4 || return 1
  [[ "$(core_version)" == 1.14.4 && ! -f "$CONF" && "$CORE_ACTIVE" == inactive ]] || return 1
  grep -Fxq 'enable sing-box' "$core_calls" || return 1
  ! grep -Eq '^(start|restart) ' "$core_calls"
}

test_unit_failure_restores_files() {
  # shellcheck disable=SC2329
  write_unit() {
    printf 'broken replacement\n' | atomic_write "$UNIT" || return 1
    return 1
  }
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ "$CORE_ACTIVE" == active ]] || return 1
  ! grep -Fxq 'restart sing-box' "$core_calls"
}

test_unit_write_failure_restores_files() {
  CORE_ACTIVE=inactive
  CORE_ENABLED=disabled
  # Fail the real write_unit heredoc after a partial write, before chmod/mv.
  # shellcheck disable=SC2329
  cat() {
    printf '[Unit]\n# incomplete unit\n'
    printf 'partial-write\n' >>"$SBM_ROOT/unit-write-calls"
    return 1
  }
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ -s "$SBM_ROOT/unit-write-calls" && "$CORE_ACTIVE" == inactive && "$CORE_ENABLED" == disabled ]] || return 1
  ! grep -Fxq 'restart sing-box' "$core_calls"
}

test_enable_failure_removes_new_install() {
  prepare_new_install || return 1
  CORE_ENABLE_FAIL=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  [[ ! -e "$SB_BIN" && ! -e "$UNIT" && "$CORE_ACTIVE" == inactive ]] || return 1
  cmp -s -- "$OWNED" "$SBM_ROOT/before-owned" || return 1
  grep -Fxq 'disable sing-box' "$core_calls"
}

test_restart_failure_restores_old_service() {
  CORE_RESTART_FAIL=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ "$CORE_ACTIVE" == active && "$(grep -Fxc 'restart sing-box' "$core_calls")" == 2 ]]
}

test_listener_failure_restores_old_service() {
  CORE_LISTENER_FAIL=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ "$CORE_ACTIVE" == active && "$(grep -Fxc 'restart sing-box' "$core_calls")" == 2 ]]
}

test_reload_failure_restores_old_files() {
  CORE_RELOAD_FAIL=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  [[ "$(grep -Fxc daemon-reload "$core_calls")" == 2 ]]
}

test_busy_service_rejected() {
  CORE_ACTIVE=activating
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  ! grep -Eq '^(restart|daemon-reload)' "$core_calls"
}

test_unsupported_enable_state_rejected() {
  CORE_ENABLED=static
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  ! grep -Eq '^(restart|daemon-reload)' "$core_calls"
}

test_foreign_service_is_not_replaced() {
  CORE_FOREIGN_UNIT=1
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  ! grep -Eq '^(restart|daemon-reload)' "$core_calls"
}

test_rollback_failure_keeps_snapshot() {
  local backups=()
  CORE_RESTART_FAIL=2
  if core_apply_candidate "$candidate" 1.14.4; then return 1; fi
  assert_old_files || return 1
  shopt -s nullglob
  backups=("$ETC"/.core-upgrade.*)
  [[ "${#backups[@]}" == 1 && -f "${backups[0]}/sing-box" && -f "${backups[0]}/sing-box.service" ]]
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
run_test mismatched_version_rejected test_mismatched_version_rejected
run_test incompatible_config_rejected test_incompatible_config_rejected
run_test active_upgrade_restarts test_active_upgrade_restarts
run_test inactive_upgrade_stays_stopped test_inactive_upgrade_stays_stopped
run_test new_install_waits_for_configuration test_new_install_waits_for_configuration
run_test unit_failure_restores_files test_unit_failure_restores_files
run_test unit_write_failure_restores_files test_unit_write_failure_restores_files
run_test enable_failure_removes_new_install test_enable_failure_removes_new_install
run_test restart_failure_restores_old_service test_restart_failure_restores_old_service
run_test listener_failure_restores_old_service test_listener_failure_restores_old_service
run_test reload_failure_restores_old_files test_reload_failure_restores_old_files
run_test busy_service_rejected test_busy_service_rejected
run_test unsupported_enable_state_rejected test_unsupported_enable_state_rejected
run_test foreign_service_is_not_replaced test_foreign_service_is_not_replaced
run_test rollback_failure_keeps_snapshot test_rollback_failure_keeps_snapshot
printf '%s passed; %s failed (isolated core lifecycle tests, mocked services).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
