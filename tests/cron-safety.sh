#!/usr/bin/env bash
set -euo pipefail
umask 077

# Every system boundary is a shell mock. All state lives below test_root; these
# tests never invoke the host crontab, service manager, firewall or network.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk cmp; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-cron-safety.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-cron-safety.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

setup_case() {
  export SBM_ROOT="$test_root/$1"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  init_state || return 1
  export TMPDIR="$SBM_ROOT/private-tmp"
  mkdir -p -- "$TMPDIR"
  cron_state="$SBM_ROOT/crontab"
  cron_calls="$SBM_ROOT/cron-calls"
  cron_reads="$SBM_ROOT/cron-reads"
  printf '# Existing jobs\nMAILTO=""\n13 2 * * * /usr/local/bin/existing-job\n' >"$cron_state"
  cp -- "$cron_state" "$SBM_ROOT/before-crontab"
  : >"$cron_calls"
  printf '0\n' >"$cron_reads"
  cron_mode=ok
  cron_fail_after=0
  cron_write_fail=0
  cron_available=1
  cron_line='0 4 * * * /usr/bin/systemctl restart sing-box'
  # Paths stay bound to private state while the functions exercise live branches.
  # shellcheck disable=SC2034
  ROOT=''
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  id() { [[ "$*" == -un ]] && printf 'fixture-root\n'; }
  # shellcheck disable=SC2329
  has() {
    if [[ "$1" == crontab ]]; then [[ "$cron_available" == 1 ]]; else command -v "$1" >/dev/null 2>&1; fi
  }
  # shellcheck disable=SC2329
  crontab() { mock_crontab "$@"; }
  # shellcheck disable=SC2329
  systemctl() { [[ "$*" == daemon-reload ]]; }
  # shellcheck disable=SC2329
  uninstall_firewall() { :; }
  # shellcheck disable=SC2329
  ufw() { return 97; }
  # shellcheck disable=SC2329
  nft() { return 97; }
  # shellcheck disable=SC2329
  curl() { return 97; }
  # Fail closed even if a regressed uninstall unexpectedly reaches file removal.
  # shellcheck disable=SC2329
  rm() { guarded_remove rm "$@"; }
  # shellcheck disable=SC2329
  rmdir() { guarded_remove rmdir "$@"; }
}

guarded_remove() {
  local operation="$1" path
  shift
  [[ "$SBM_ROOT" == "$test_root"/* && -d "$SBM_ROOT" ]] || return 97
  for path in "$@"; do
    case "$path" in
      -f | --) continue ;;
      *'/../'* | *'/..' | *'/./'*)
        : >"$SBM_ROOT/unexpected-boundary"
        return 97
        ;;
      "$SBM_ROOT"/*) ;;
      *)
        : >"$SBM_ROOT/unexpected-boundary"
        return 97
        ;;
    esac
  done
  command "$operation" "$@"
}

mock_crontab() {
  local reads
  [[ "${LC_ALL:-}" == C ]] || return 96
  case "$*" in
    -l)
      printf 'read\n' >>"$cron_calls"
      reads=$(<"$cron_reads")
      reads=$((reads + 1))
      printf '%s\n' "$reads" >"$cron_reads"
      if [[ "$cron_fail_after" -gt 0 && "$reads" -gt "$cron_fail_after" ]]; then
        printf 'private-read-error-do-not-log\n' >&2
        return 2
      fi
      case "$cron_mode" in
        ok) cat -- "$cron_state" ;;
        absent)
          printf 'no crontab for fixture-root\n' >&2
          return 1
          ;;
        failure)
          printf 'private-read-error-do-not-log\n' >&2
          return 2
          ;;
        silent) return 1 ;;
        wrong-user)
          printf 'no crontab for someone-else\n' >&2
          return 1
          ;;
        mixed)
          printf 'no crontab for fixture-root\nprivate-read-error-do-not-log\n' >&2
          return 1
          ;;
        partial)
          cat -- "$cron_state"
          printf 'no crontab for fixture-root\n' >&2
          return 1
          ;;
        wrong-status)
          printf 'no crontab for fixture-root\n' >&2
          return 2
          ;;
        *) return 97 ;;
      esac
      ;;
    -)
      printf 'write\n' >>"$cron_calls"
      if [[ "$cron_write_fail" == 1 ]]; then
        printf 'private-write-error-do-not-log\n' >&2
        return 2
      fi
      cat >"$cron_state"
      ;;
    *) return 97 ;;
  esac
}

mark_cron_owned() {
  record_owned 'etc/sbm/.cron-restart' || return 1
  printf 'created-by-sbm\n' | atomic_write "$ETC/.cron-restart"
}

assert_no_write() {
  ! grep -Fxq write "$cron_calls" || return 1
  cmp -s -- "$cron_state" "$SBM_ROOT/before-crontab"
}

assert_no_private_diagnostic() {
  ! grep -Eq 'private-(read|write)-error-do-not-log' "$SBM_ROOT/output" || return 1
  ! compgen -G "$TMPDIR/sbm-cron-stderr.*" >/dev/null
}

test_read_failure_does_not_write() {
  cron_mode=failure
  if sched_restart <<<1 >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart' || return 1
  [[ ! -e "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_confirmation_reread_failure_does_not_write() {
  cron_fail_after=1
  if sched_restart <<<1 >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart' || return 1
  assert_no_private_diagnostic
}

test_install_preserves_other_entries() {
  sched_restart <<<1 >"$SBM_ROOT/output" 2>&1 || return 1
  {
    cat -- "$SBM_ROOT/before-crontab"
    printf '%s\n' "$cron_line"
  } >"$SBM_ROOT/expected"
  cmp -s -- "$cron_state" "$SBM_ROOT/expected" || return 1
  owned_has 'etc/sbm/.cron-restart' && [[ -f "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_absent_table_can_be_created() {
  cron_mode=absent
  sched_restart <<<1 >"$SBM_ROOT/output" 2>&1 || return 1
  printf '%s\n' "$cron_line" >"$SBM_ROOT/expected"
  cmp -s -- "$cron_state" "$SBM_ROOT/expected" || return 1
  owned_has 'etc/sbm/.cron-restart' || return 1
  assert_no_private_diagnostic
}

test_remove_preserves_other_entries() {
  mark_cron_owned || return 1
  printf '%s\n' "$cron_line" >>"$cron_state"
  sched_restart <<<2 >"$SBM_ROOT/output" 2>&1 || return 1
  cmp -s -- "$cron_state" "$SBM_ROOT/before-crontab" || return 1
  ! owned_has 'etc/sbm/.cron-restart' || return 1
  [[ ! -e "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_remove_only_entry_writes_empty_table() {
  mark_cron_owned || return 1
  printf '%s\n' "$cron_line" >"$cron_state"
  sched_restart <<<2 >"$SBM_ROOT/output" 2>&1 || return 1
  [[ ! -s "$cron_state" && ! -e "$ETC/.cron-restart" ]] || return 1
  ! owned_has 'etc/sbm/.cron-restart'
}

test_remove_failure_keeps_state() {
  mark_cron_owned || return 1
  printf '%s\n' "$cron_line" >>"$cron_state"
  cp -- "$cron_state" "$SBM_ROOT/before-crontab"
  cron_fail_after=1
  if sched_restart <<<2 >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  owned_has 'etc/sbm/.cron-restart' && [[ -f "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_cancel_does_not_write() {
  if sched_restart <<<'/cancel' >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart'
}

test_eof_does_not_write() {
  if sched_restart </dev/null >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart'
}

test_return_does_not_write() {
  sched_restart <<<0 >"$SBM_ROOT/output" 2>&1 || return 1
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart'
}

test_similar_errors_are_not_empty_table() {
  local mode
  for mode in silent wrong-user mixed partial wrong-status; do
    cron_mode="$mode"
    if sched_restart <<<1 >"$SBM_ROOT/output" 2>&1; then return 1; fi
    assert_no_write || return 1
    ! owned_has 'etc/sbm/.cron-restart' || return 1
    assert_no_private_diagnostic || return 1
  done
}

test_existing_foreign_entry_is_not_claimed() {
  printf '%s\n' "$cron_line" >>"$cron_state"
  cp -- "$cron_state" "$SBM_ROOT/before-crontab"
  sched_restart <<<1 >"$SBM_ROOT/output" 2>&1 || return 1
  assert_no_write || return 1
  ! owned_has 'etc/sbm/.cron-restart'
}

test_install_write_failure_cleans_new_marker() {
  cron_write_fail=1
  if sched_restart <<<1 >"$SBM_ROOT/output" 2>&1; then return 1; fi
  cmp -s -- "$cron_state" "$SBM_ROOT/before-crontab" || return 1
  ! owned_has 'etc/sbm/.cron-restart' || return 1
  [[ ! -e "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_remove_write_failure_keeps_marker() {
  mark_cron_owned || return 1
  printf '%s\n' "$cron_line" >>"$cron_state"
  cp -- "$cron_state" "$SBM_ROOT/before-crontab"
  cron_write_fail=1
  if sched_restart <<<2 >"$SBM_ROOT/output" 2>&1; then return 1; fi
  cmp -s -- "$cron_state" "$SBM_ROOT/before-crontab" || return 1
  owned_has 'etc/sbm/.cron-restart' && [[ -f "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_uninstall_read_failure_keeps_state() {
  mark_cron_owned || return 1
  cp -- "$OWNED" "$SBM_ROOT/before-owned"
  cron_mode=failure
  if core_uninstall <<<y >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  cmp -s -- "$OWNED" "$SBM_ROOT/before-owned" || return 1
  [[ -f "$NODES" && -f "$ETC/.cron-restart" ]] || return 1
  assert_no_private_diagnostic
}

test_uninstall_missing_crontab_keeps_state() {
  mark_cron_owned || return 1
  cp -- "$OWNED" "$SBM_ROOT/before-owned"
  cron_available=0
  if core_uninstall <<<y >"$SBM_ROOT/output" 2>&1; then return 1; fi
  assert_no_write || return 1
  cmp -s -- "$OWNED" "$SBM_ROOT/before-owned" || return 1
  [[ -f "$NODES" && -f "$ETC/.cron-restart" && ! -s "$cron_calls" ]]
}

tests=(
  test_read_failure_does_not_write
  test_confirmation_reread_failure_does_not_write
  test_install_preserves_other_entries
  test_absent_table_can_be_created
  test_remove_preserves_other_entries
  test_remove_only_entry_writes_empty_table
  test_remove_failure_keeps_state
  test_cancel_does_not_write
  test_eof_does_not_write
  test_return_does_not_write
  test_similar_errors_are_not_empty_table
  test_existing_foreign_entry_is_not_claimed
  test_install_write_failure_cleans_new_marker
  test_remove_write_failure_keeps_marker
  test_uninstall_read_failure_keeps_state
  test_uninstall_missing_crontab_keeps_state
)
failures=0
for test_name in "${tests[@]}"; do
  if (setup_case "$test_name" && "$test_name" && [[ ! -e "$SBM_ROOT/unexpected-boundary" ]]); then
    printf 'PASS %s\n' "$test_name"
  else
    printf 'FAIL %s\n' "$test_name" >&2
    failures=$((failures + 1))
  fi
done
[[ "$failures" == 0 ]] || exit 1
printf 'Cron safety checks passed: %s\n' "${#tests[@]}"
