#!/usr/bin/env bash
set -euo pipefail
umask 077

# Exercise the new script against a real core, entirely inside disposable state.
# This does not start a service, open listeners, or modify system firewall rules.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
core_binary=${SBM_TEST_CORE:-$(command -v sing-box || :)}
[[ -n "$core_binary" && -x "$core_binary" ]] || {
  printf 'Set SBM_TEST_CORE to an executable sing-box binary.\n' >&2
  exit 1
}
core_binary=$(cd -- "$(dirname -- "$core_binary")" && printf '%s/%s' "$(pwd -P)" "$(basename -- "$core_binary")")
for dependency in jq openssl sed awk; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
artifact_parent=${SBM_TEST_ARTIFACT_DIR:-${TMPDIR:-/tmp}}
[[ -d "$artifact_parent" ]] || {
  printf 'Artifact parent must already exist.\n' >&2
  exit 1
}
artifact_parent=$(cd -- "$artifact_parent" && pwd -P)
artifact_root=$(mktemp -d "$artifact_parent/sbm-core.XXXXXX")
chmod 700 "$artifact_root"
cleanup() {
  if [[ "${SBM_TEST_KEEP_ARTIFACTS:-0}" == 1 ]]; then
    printf 'Private generated fixtures: %s\n' "$artifact_root"
  elif [[ -d "$artifact_root" && "$artifact_root" == "$artifact_parent"/sbm-core.* ]]; then
    rm -rf -- "$artifact_root"
  fi
}
trap cleanup EXIT

prepare_case() {
  export SBM_ROOT="$artifact_root/$1"
  mkdir -p -- "$SBM_ROOT"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  # The sourced builders and rebuild_config read SB_BIN.
  # shellcheck disable=SC2034
  SB_BIN="$core_binary"
  init_state || return 1
  # Only public address discovery and interaction are replaced. UUIDs, keys,
  # certificates, node construction and core configuration checks remain real.
  # shellcheck disable=SC2329
  server_ip() { printf '%s' '8.8.4.4'; }
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'Reality 伪装域名'* | *'TLS 域名'* | *'ShadowTLS 伪装域名'*) printf '%s' 'allowed.example' ;;
      *'请选择加密方式'*) printf '%s' "${TEST_SS_METHOD:-6}" ;;
      *'启用 Salamander'*) printf '%s' "${TEST_HY_OBFS:-n}" ;;
      *'Snell 版本'*) printf '%s' "${TEST_SNELL_VERSION:-6}" ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
}

check_case() {
  local choice="$1" built outbound proto
  built=$(build_by_choice "$choice" n-fixture 41000) || {
    printf 'Node construction failed\n' >&2
    return 1
  }
  jq --argjson built "$built" '.nodes = [{name:"fixture"} + $built]' "$NODES" | atomic_write "$NODES" || return 1
  rebuild_config >/dev/null 2>"$SBM_ROOT/server-check.log" || {
    printf 'Server configuration check failed\n' >&2
    return 1
  }
  proto=$(jq -r .share.proto <<<"$built") || return 1
  case "$proto" in
    ss-shadowtls) return 0 ;;
    snell) [[ "${TEST_SNELL_VERSION:-6}" != 5 ]] || return 0 ;;
  esac
  outbound=$(node_to_outbound "$built") || {
    printf 'Outbound construction failed\n' >&2
    return 1
  }
  validate_outbound "$outbound" || {
    printf 'Outbound field validation failed\n' >&2
    return 1
  }
  jq -n --argjson outbound "$outbound" '{log:{level:"error"},outbounds:[($outbound + {tag:"fixture"})],route:{final:"fixture"}}' >"$SBM_ROOT/client.json" || return 1
  "$core_binary" check -c "$SBM_ROOT/client.json" >"$SBM_ROOT/client-check.log" 2>&1 || {
    printf 'Client configuration check failed\n' >&2
    return 1
  }
}

passed=0
failed=0
run_case() {
  local name="$1" choice="$2"
  if (prepare_case "$name" && check_case "$choice") >"$artifact_root/$name.log" 2>&1; then
    printf 'PASS %s\n' "$name"
    ((passed += 1))
  else
    printf 'FAIL %s (see private fixture diagnostics when retention is enabled)\n' "$name" >&2
    ((failed += 1))
  fi
}

printf 'Core: %s\n' "$("$core_binary" version | head -n 1)"
for choice in 1 2 3 4 5 6 7 9 10 11 12; do
  run_case "menu-$choice" "$choice"
done
for TEST_SS_METHOD in 1 2 3 4 5 6 7 8; do
  run_case "shadowsocks-$TEST_SS_METHOD" 8
done
TEST_HY_OBFS=y run_case hysteria2-salamander 6
TEST_SNELL_VERSION=5 run_case snell-v5 11
printf '%s passed; %s failed (real core configuration checks; no services started).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
