#!/usr/bin/env bash
set -euo pipefail

# Use only temporary state, a rejecting core fixture and mocked system commands.
# ROOT is cleared only for uninstall_firewall, whose file paths stay temporary.
# Complete uninstall cases keep ROOT nonempty and all file targets temporary.
# This suite never starts a real service.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk comm cmp stat mktemp; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done

test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-state-safety.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-state-safety.* ]]; then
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
[ "$#" = 3 ] && [ "$1" = check ] && [ "$2" = -c ] || exit 97
cp -- "$3" "$SBM_ROOT/checked-config.json"
cp -- "$SBM_ROOT/etc/sbm/nodes.json" "$SBM_ROOT/checked-nodes.json"
cp -- "$SBM_ROOT/etc/sbm/relay.json" "$SBM_ROOT/checked-relay.json"
cp -- "$SBM_ROOT/etc/sbm/meta.json" "$SBM_ROOT/checked-meta.json"
printf 'check\n' >>"$SBM_ROOT/core-calls"
printf 'Intentional fixture rejection\n' >&2
exit 1
CORE
  chmod 700 "$SB_BIN"
  MOCK_UFW_STATE="$SBM_ROOT/ufw-state"
  MOCK_UFW_CALLS="$SBM_ROOT/ufw-calls"
  MOCK_UFW_FAIL_RULE=''
  MOCK_UFW_ACTIVE=1
  MOCK_UFW_STATUS_FAIL=0
  : >"$MOCK_UFW_STATE"
  : >"$MOCK_UFW_CALLS"
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  systemctl() { unexpected_boundary systemctl "$@"; }
  # shellcheck disable=SC2329
  nft() { unexpected_boundary nft "$@"; }
  # shellcheck disable=SC2329
  crontab() { unexpected_boundary crontab "$@"; }
  # shellcheck disable=SC2329
  curl() { unexpected_boundary curl "$@"; }
  # shellcheck disable=SC2329
  getent() { unexpected_boundary getent "$@"; }
  # shellcheck disable=SC2329
  ss() { unexpected_boundary ss "$@"; }
  # shellcheck disable=SC2329
  openssl() { unexpected_boundary openssl "$@"; }
  # shellcheck disable=SC2329
  write_clash_yaml() { unexpected_boundary write_clash_yaml "$@"; }
  # shellcheck disable=SC2329
  ufw() { mock_ufw "$@"; }
}

unexpected_boundary() {
  printf '%s\n' "$1" >>"$SBM_ROOT/unexpected-boundary"
  return 97
}

mock_ufw_remove() {
  local rule="$*"
  [[ "$rule" != "$MOCK_UFW_FAIL_RULE" ]] || return 1
  awk -v rule="$rule" '$0 != rule' "$MOCK_UFW_STATE" >"$MOCK_UFW_STATE.next" || return 1
  mv -- "$MOCK_UFW_STATE.next" "$MOCK_UFW_STATE"
}

mock_ufw() {
  local kind host port proto
  printf '%s\n' "$*" >>"$MOCK_UFW_CALLS"
  case "$*" in
    status)
      [[ "$MOCK_UFW_STATUS_FAIL" == 0 ]] || return 1
      if [[ "$MOCK_UFW_ACTIVE" == 0 ]]; then
        printf 'Status: inactive\n'
        return 0
      fi
      printf 'Status: active\n'
      while read -r kind host port proto; do
        case "$kind" in
          allow) printf '%s ALLOW Anywhere\n' "$host" ;;
          route) printf '%s %s/%s ALLOW FWD Anywhere\n' "$host" "$port" "$proto" ;;
          *) return 97 ;;
        esac
      done <"$MOCK_UFW_STATE"
      ;;
    'delete allow '*) mock_ufw_remove allow "$3" ;;
    'route delete allow to '*) mock_ufw_remove route "$5" "$7" "$9" ;;
    *) unexpected_boundary ufw "$@" ;;
  esac
}

mock_certificate() {
  local key='' crt=''
  [[ "$1" == req ]] || return 97
  shift
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      -keyout)
        key="$2"
        shift 2
        ;;
      -out)
        crt="$2"
        shift 2
        ;;
      *) shift ;;
    esac
  done
  [[ "$key" == "$CERTDIR"/.cert.*/key && "$crt" == "${key%/*}/crt" ]] || return 97
  printf 'synthetic private key\n' >"$key"
  printf 'synthetic certificate\n' >"$crt"
  chmod 644 "$key" "$crt" || return 1
  printf 'req\n' >>"$SBM_ROOT/openssl-calls"
  [[ "${MOCK_CERT_FAIL:-0}" == 0 ]]
}

test_certificate_symlinks_rejected() {
  local kind output target
  for kind in directory crt key; do
    (
      setup_case "certificate-symlinks-$kind" || exit 1
      target="$SBM_ROOT/unrelated"
      if [[ "$kind" == directory ]]; then
        mkdir -p -- "$target"
        printf 'keep\n' >"$target/sentinel"
        rmdir -- "$CERTDIR" || exit 1
        ln -s -- "$target" "$CERTDIR" || exit 1
      else
        printf 'keep\n' >"$target"
        ln -s -- "$target" "$CERTDIR/n-cert.$kind" || exit 1
      fi
      if output=$(make_cert n-cert cert.example); then exit 1; fi
      [[ -z "$output" && ! -e "$SBM_ROOT/unexpected-boundary" ]] || exit 1
      if [[ "$kind" == directory ]]; then
        [[ -L "$CERTDIR" && "$(cat "$target/sentinel")" == keep ]] || exit 1
        [[ ! -e "$target/n-cert.crt" && ! -e "$target/n-cert.key" ]]
      else
        [[ -L "$CERTDIR/n-cert.$kind" && "$(cat "$target")" == keep ]] || exit 1
        if [[ "$kind" == crt ]]; then
          [[ ! -e "$CERTDIR/n-cert.key" ]]
        else [[ ! -e "$CERTDIR/n-cert.crt" ]]; fi
      fi
    ) || return 1
  done
}

test_certificate_failure_leaves_no_files() {
  local output
  local -a remaining=()
  # shellcheck disable=SC2329
  openssl() { mock_certificate "$@"; }
  MOCK_CERT_FAIL=1
  if output=$(make_cert n-cert cert.example); then return 1; fi
  [[ -z "$output" && "$(cat "$SBM_ROOT/openssl-calls")" == req ]] || return 1
  shopt -s nullglob dotglob
  remaining=("$CERTDIR"/*)
  [[ "${#remaining[@]}" == 0 ]] || return 1
  ! owned_has 'etc/sing-box/certs/n-cert.crt' || return 1
  ! owned_has 'etc/sing-box/certs/n-cert.key' || return 1
  [[ ! -e "$SBM_ROOT/unexpected-boundary" ]]
}

test_certificate_success_permissions() {
  local output first
  # shellcheck disable=SC2329
  openssl() { mock_certificate "$@"; }
  output=$(make_cert n-cert cert.example) || return 1
  [[ "$output" == "$CERTDIR/n-cert.crt|$CERTDIR/n-cert.key" ]] || return 1
  [[ "$(stat -c '%a' "$CERTDIR/n-cert.crt")" == 600 && "$(stat -c '%a' "$CERTDIR/n-cert.key")" == 600 ]] || return 1
  owned_has 'etc/sing-box/certs/n-cert.crt' && owned_has 'etc/sing-box/certs/n-cert.key' || return 1
  [[ "$(cat "$SBM_ROOT/openssl-calls")" == req ]] || return 1
  if compgen -G "$CERTDIR/.cert.*" >/dev/null; then return 1; fi
  first="$output"
  output=$(make_cert n-cert cert.example) || return 1
  [[ "$output" == "$first" && "$(cat "$SBM_ROOT/openssl-calls")" == req && ! -e "$SBM_ROOT/unexpected-boundary" ]]
}

prepare_rollback_case() {
  cat <<'NODES' | atomic_write "$NODES" || return 1
{"nodes":[{"name":"original-node","inbound":{"type":"socks","tag":"n-original","listen":"::","listen_port":41001,"users":[{"username":"fixture","password":"synthetic-password"}]},"share":{"proto":"socks","user":"fixture","pass":"synthetic-password"}},{"name":"retained-node","inbound":{"type":"http","tag":"n-retained","listen":"::","listen_port":41002},"share":{"proto":"http"}}]}
NODES
  cat <<'RELAY' | atomic_write "$RELAY" || return 1
{"routes":[{"name":"original-relay","inbound":{"type":"socks","tag":"r-original","listen":"::","listen_port":42001},"share":{"proto":"socks"},"outbound":{"type":"socks","tag":"o-original","server":"192.0.2.10","server_port":1080}},{"name":"retained-relay","inbound":{"type":"http","tag":"r-retained","listen":"::","listen_port":42002},"share":{"proto":"http"},"outbound":{"type":"http","tag":"o-retained","server":"192.0.2.11","server_port":8080}}],"forwards":[{"tag":"fwd-43001","listen_port":43001,"target_host":"192.0.2.12","target_port":443,"network":"tcp"}]}
RELAY
  printf '%s\n' '{"dns":"cf","fw_engine":"sing-box"}' | atomic_write "$META" || return 1
  record_owned 'etc/sing-box/config.json' || return 1
  printf '%s\n' '{"inbounds":[],"route":{"rules":[]},"fixture":"previous-config"}' | atomic_write "$CONF" || return 1
  cp -- "$NODES" "$SBM_ROOT/original-nodes.json" && cp -- "$RELAY" "$SBM_ROOT/original-relay.json" && cp -- "$META" "$SBM_ROOT/original-meta.json" && cp -- "$CONF" "$SBM_ROOT/original-config.json"
}

assert_rollback() {
  local path
  [[ "$(cat "$SBM_ROOT/core-calls")" == check ]] || return 1
  cmp -s -- "$NODES" "$SBM_ROOT/original-nodes.json" && cmp -s -- "$RELAY" "$SBM_ROOT/original-relay.json" && cmp -s -- "$META" "$SBM_ROOT/original-meta.json" && cmp -s -- "$CONF" "$SBM_ROOT/original-config.json" || return 1
  for path in "$NODES" "$RELAY" "$META" "$CONF"; do
    [[ ! -e "$path.bak" && "$(stat -c '%a' "$path")" == 600 ]] || return 1
  done
  if compgen -G "$SB_ETC/.config.json.*" >/dev/null; then return 1; fi
  [[ ! -e "$ETC/.config.prev.json" && ! -e "$SBM_ROOT/unexpected-boundary" && ! -s "$MOCK_UFW_CALLS" ]]
}

test_node_delete_rejection_restores_state() {
  prepare_rollback_case || return 1
  if node_delete <<<$'1\ny'; then return 1; fi
  assert_rollback || return 1
  jq -e '.nodes | length == 1 and .[0].name == "retained-node"' "$SBM_ROOT/checked-nodes.json" >/dev/null
}

test_node_modify_rejection_restores_state() {
  local kind input
  for kind in name port; do
    (
      setup_case "node-modify-$kind" && prepare_rollback_case || exit 1
      if [[ "$kind" == name ]]; then
        input=$'1\n1\nrenamed-node'
      else input=$'1\n2\n44001'; fi
      if node_modify <<<"$input"; then exit 1; fi
      assert_rollback || exit 1
      if [[ "$kind" == name ]]; then
        jq -e '.nodes[0].name == "renamed-node"' "$SBM_ROOT/checked-nodes.json" >/dev/null
      else
        jq -e '.nodes[0].inbound.listen_port == 44001' "$SBM_ROOT/checked-nodes.json" >/dev/null
      fi
    ) || return 1
  done
}

test_relay_delete_rejection_restores_state() {
  prepare_rollback_case || return 1
  if relay_delete <<<$'1\ny'; then return 1; fi
  assert_rollback || return 1
  jq -e '.routes | length == 1 and .[0].name == "retained-relay"' "$SBM_ROOT/checked-relay.json" >/dev/null
}

test_relay_port_rejection_restores_state() {
  prepare_rollback_case || return 1
  if relay_change_port <<<$'1\n44001'; then return 1; fi
  assert_rollback || return 1
  jq -e '.routes[0].inbound.listen_port == 44001' "$SBM_ROOT/checked-relay.json" >/dev/null
}

test_relay_clear_rejection_restores_state() {
  prepare_rollback_case || return 1
  if relay_clear <<<y; then return 1; fi
  assert_rollback || return 1
  jq -e '(.routes | length) == 0 and (.forwards | length) == 1' "$SBM_ROOT/checked-relay.json" >/dev/null
}

test_dns_rejection_restores_state() {
  prepare_rollback_case || return 1
  if dns_menu <<<2; then return 1; fi
  assert_rollback || return 1
  jq -e '.dns == "google"' "$SBM_ROOT/checked-meta.json" >/dev/null || return 1
  jq -e '.dns.servers[0].server == "8.8.8.8"' "$SBM_ROOT/checked-config.json" >/dev/null
}

test_config_check_failure_preserves_state() {
  prepare_rollback_case || return 1
  if config_check; then return 1; fi
  assert_rollback || return 1
  cmp -s -- "$CONF" "$SBM_ROOT/checked-config.json"
}

prepare_firewall_case() {
  record_owned 'etc/sbm/fw.list' && record_owned 'etc/sbm/fwroute.list' || return 1
  printf '41001/tcp\n' >"$ETC/fw.list"
  printf 'route 192.0.2.10 443 tcp\n' >"$ETC/fwroute.list"
  printf '%s\n' 'allow 41001/tcp' 'route 192.0.2.10 443 tcp' 'allow 51999/tcp' 'route 198.51.100.20 8443 tcp' >"$MOCK_UFW_STATE"
}

test_uninstall_validates_tracking_before_changes() {
  local kind variant list rel target
  for kind in input route; do
    for variant in foreign symlink malformed; do
      (
        setup_case "uninstall-invalid-$kind-$variant" && prepare_firewall_case || exit 1
        if [[ "$kind" == input ]]; then
          rel='etc/sbm/fw.list'
        else rel='etc/sbm/fwroute.list'; fi
        list="$ETC/${rel##*/}"
        case "$variant" in
          foreign) unrecord_owned "$rel" || exit 1 ;;
          symlink)
            target="$SBM_ROOT/foreign-tracking"
            mv -- "$list" "$target" && ln -s -- "$target" "$list" || exit 1
            ;;
          malformed) printf 'not-a-firewall-rule\n' >"$list" ;;
        esac
        cp -- "$ETC/fw.list" "$SBM_ROOT/original-input" && cp -- "$ETC/fwroute.list" "$SBM_ROOT/original-route" && cp -- "$MOCK_UFW_STATE" "$SBM_ROOT/original-ufw" || exit 1
        if ROOT='' uninstall_firewall; then exit 1; fi
        cmp -s -- "$ETC/fw.list" "$SBM_ROOT/original-input" && cmp -s -- "$ETC/fwroute.list" "$SBM_ROOT/original-route" && cmp -s -- "$MOCK_UFW_STATE" "$SBM_ROOT/original-ufw" || exit 1
        [[ ! -s "$MOCK_UFW_CALLS" && ! -e "$SBM_ROOT/unexpected-boundary" ]] || exit 1
        if [[ "$variant" == symlink ]]; then [[ -L "$list" ]] || exit 1; fi
      ) || return 1
    done
  done
  for variant in inactive query-failure; do
    (
      setup_case "uninstall-$variant" && prepare_firewall_case || exit 1
      if [[ "$variant" == inactive ]]; then
        MOCK_UFW_ACTIVE=0
      else MOCK_UFW_STATUS_FAIL=1; fi
      cp -- "$MOCK_UFW_STATE" "$SBM_ROOT/original-ufw" || exit 1
      if ROOT='' uninstall_firewall; then exit 1; fi
      [[ "$(cat "$MOCK_UFW_CALLS")" == status ]] || exit 1
      grep -Fxq '41001/tcp' "$ETC/fw.list" && grep -Fxq 'route 192.0.2.10 443 tcp' "$ETC/fwroute.list" || exit 1
      cmp -s -- "$MOCK_UFW_STATE" "$SBM_ROOT/original-ufw"
    ) || return 1
  done
}

test_uninstall_delete_failure_preserves_tracking() {
  local kind
  for kind in input route; do
    (
      setup_case "uninstall-failed-$kind" && prepare_firewall_case || exit 1
      if [[ "$kind" == input ]]; then
        MOCK_UFW_FAIL_RULE='allow 41001/tcp'
      else MOCK_UFW_FAIL_RULE='route 192.0.2.10 443 tcp'; fi
      if ROOT='' uninstall_firewall; then exit 1; fi
      grep -Fxq "$MOCK_UFW_FAIL_RULE" "$MOCK_UFW_STATE" || exit 1
      if [[ "$kind" == input ]]; then
        [[ "$(cat "$ETC/fw.list")" == 41001/tcp && ! -s "$ETC/fwroute.list" ]] || exit 1
      else
        [[ "$(cat "$ETC/fwroute.list")" == 'route 192.0.2.10 443 tcp' && ! -s "$ETC/fw.list" ]] || exit 1
      fi
      grep -Fxq 'allow 51999/tcp' "$MOCK_UFW_STATE" && grep -Fxq 'route 198.51.100.20 8443 tcp' "$MOCK_UFW_STATE" || exit 1
      MOCK_UFW_FAIL_RULE=''
      ROOT='' uninstall_firewall || exit 1
      [[ ! -s "$ETC/fw.list" && ! -s "$ETC/fwroute.list" && ! -e "$SBM_ROOT/unexpected-boundary" ]]
    ) || return 1
  done
}

test_uninstall_removes_only_owned_rules() {
  prepare_firewall_case || return 1
  ROOT='' uninstall_firewall || return 1
  [[ ! -s "$ETC/fw.list" && ! -s "$ETC/fwroute.list" ]] || return 1
  printf '%s\n' 'allow 51999/tcp' 'route 198.51.100.20 8443 tcp' >"$SBM_ROOT/expected-ufw"
  cmp -s -- "$MOCK_UFW_STATE" "$SBM_ROOT/expected-ufw" || return 1
  [[ "$(stat -c '%a' "$ETC/fw.list")" == 600 && "$(stat -c '%a' "$ETC/fwroute.list")" == 600 ]] || return 1
  [[ ! -e "$SBM_ROOT/unexpected-boundary" ]]
}

prepare_full_uninstall_case() {
  [[ -n "$ROOT" && "$ROOT" == "$SBM_ROOT" && "$ROOT" == "$test_root"/* ]] || return 1
  owned_has 'etc/sbm/' && owned_has 'etc/sing-box/' && owned_has 'etc/sing-box/certs/' || return 1
  record_owned 'usr/local/bin/sing-box' || return 1
  # shellcheck disable=SC2329
  openssl() { mock_certificate "$@"; }
  make_cert n-uninstall cert.example >/dev/null || return 1
  printf 'unrelated-file\n' >"$SBM_ROOT/unrelated"
}

assert_full_uninstall_complete() {
  [[ -n "$ROOT" && "$ROOT" == "$SBM_ROOT" ]] || return 1
  [[ ! -e "$OWNED" && ! -e "$NODES" && ! -e "$RELAY" && ! -e "$META" && ! -e "$SB_BIN" ]] || return 1
  [[ ! -d "$ETC" && ! -d "$CERTDIR" && ! -d "$SB_ETC" ]] || return 1
  [[ "$(cat "$SBM_ROOT/unrelated")" == unrelated-file && ! -e "$SBM_ROOT/unexpected-boundary" && ! -s "$MOCK_UFW_CALLS" ]]
}

test_full_uninstall_handles_owned_directories() {
  prepare_full_uninstall_case || return 1
  core_uninstall <<<y || return 1
  assert_full_uninstall_complete
}

test_full_uninstall_file_failure_is_retryable() {
  prepare_full_uninstall_case || return 1
  # Fail only the first deletion of nodes.json. Other file removals remain real
  # but must stay under this case's temporary root; recursive removal is refused.
  # shellcheck disable=SC2329
  rm() {
    local path
    [[ -n "$ROOT" && "$ROOT" == "$SBM_ROOT" && "$ROOT" == "$test_root"/* ]] || return 97
    for path in "$@"; do
      case "$path" in
        -f | --) continue ;;
        "$SBM_ROOT"/*) ;;
        *)
          unexpected_boundary rm
          return 97
          ;;
      esac
      if [[ "$path" == "$NODES" && ! -e "$SBM_ROOT/remove-failed-once" ]]; then
        : >"$SBM_ROOT/remove-failed-once"
        return 1
      fi
    done
    command rm "$@"
  }
  if core_uninstall <<<y; then return 1; fi
  [[ -f "$SBM_ROOT/remove-failed-once" && -f "$NODES" && -f "$OWNED" ]] || return 1
  owned_has 'etc/sbm/nodes.json' || return 1
  [[ ! -e "$META" && ! -e "$RELAY" && ! -e "$SB_BIN" && ! -e "$CERTDIR/n-uninstall.crt" && ! -e "$CERTDIR/n-uninstall.key" ]] || return 1
  ! owned_has 'etc/sbm/meta.json' && ! owned_has 'etc/sbm/relay.json' && ! owned_has 'usr/local/bin/sing-box' || return 1
  ! owned_has 'etc/sing-box/certs/n-uninstall.crt' && ! owned_has 'etc/sing-box/certs/n-uninstall.key' || return 1
  [[ "$(cat "$SBM_ROOT/unrelated")" == unrelated-file && ! -e "$SBM_ROOT/unexpected-boundary" && ! -s "$MOCK_UFW_CALLS" ]] || return 1
  core_uninstall <<<y || return 1
  assert_full_uninstall_complete
}

passed=0
failed=0
for case_name in certificate_symlinks_rejected certificate_failure_leaves_no_files certificate_success_permissions node_delete_rejection_restores_state node_modify_rejection_restores_state relay_delete_rejection_restores_state relay_port_rejection_restores_state relay_clear_rejection_restores_state dns_rejection_restores_state config_check_failure_preserves_state uninstall_validates_tracking_before_changes uninstall_delete_failure_preserves_tracking uninstall_removes_only_owned_rules full_uninstall_handles_owned_directories full_uninstall_file_failure_is_retryable; do
  if (setup_case "$case_name" && "test_$case_name") >"$test_root/$case_name.log" 2>&1; then
    printf 'PASS %s\n' "$case_name"
    ((passed += 1))
  else
    printf 'FAIL %s\n' "$case_name" >&2
    ((failed += 1))
  fi
done
printf '%s passed; %s failed (temporary state safety and mocked system commands).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
