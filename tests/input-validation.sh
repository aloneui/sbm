#!/usr/bin/env bash
set -euo pipefail
umask 077

# Exercise the real prompts with finite stdin. Only core/network boundaries are
# stubbed; no system service, firewall, credential or public endpoint is used.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-input.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-input.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

setup_case() {
  export SBM_ROOT="$test_root/$1"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  init_state || return 1
  mkdir -p -- "${SB_BIN%/*}"
  cat >"$SB_BIN" <<'CORE'
#!/bin/sh
set -eu
case "$*" in
  'generate reality-keypair')
    printf '%s\n' 'PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' 'PublicKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ;;
  *) exit 1 ;;
esac
CORE
  chmod 700 "$SB_BIN"
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  gen_uuid() { printf '%s' '00000000-0000-4000-8000-000000000001'; }
  # shellcheck disable=SC2329
  rand_hex() { printf '%0*d' "$(($1 * 2))" 0; }
  # shellcheck disable=SC2329
  rand_port() { printf '42000'; }
  # shellcheck disable=SC2329
  server_ip() { printf '%s' '8.8.4.4'; }
  # shellcheck disable=SC2329
  write_clash_yaml() { :; }
  # shellcheck disable=SC2329
  rebuild_config() { printf 'applied\n' >>"$SBM_ROOT/applied"; }
}

test_eof_is_not_enter() {
  local answer
  if answer=$(ask '监听端口 [随机]: ' 41000 </dev/null); then return 1; fi
  [[ -z "$answer" ]]
}
test_invalid_then_eof() {
  local answer
  if answer=$(ask 'Reality 伪装域名 SNI: ' allowed.example <<<'https://bad.example/path'); then return 1; fi
  [[ -z "$answer" ]]
}
test_invalid_then_correct() {
  local answer
  answer=$(ask '监听端口 [随机]: ' 41000 <<<$'abc\n65536\n00443') || return 1
  [[ "$answer" == 443 ]]
}
test_empty_line_uses_default() {
  [[ "$(ask '监听端口 [随机]: ' 41000 <<<'')" == 41000 ]]
}
test_cancel() {
  local answer
  if answer=$(ask '节点名称: ' default-name <<<'/cancel'); then return 1; fi
  [[ -z "$answer" ]]
}
test_menu_single_choice() {
  ! validate_prompt '请输入协议选项 [0]: ' '1 2'
}
test_sni_is_domain() {
  ! validate_prompt 'Reality 伪装域名 SNI: ' '1.2.3.4' || return 1
  ! validate_prompt 'Reality 伪装域名 SNI: ' '*.example.com' || return 1
  ! validate_prompt 'Reality 伪装域名 SNI: ' 'https://example.com' || return 1
  validate_prompt 'Reality 伪装域名 SNI: ' 'www.example.com'
}
test_ipv6_edges() {
  ! valid_ipv6 ':1::2' || return 1
  ! valid_ipv6 '::1:' || return 1
  valid_ipv6 '2001:db8::1' && valid_ipv6 '::1'
}
test_uri_path_escape() {
  ! valid_path '/bad%GG' || return 1
  ! valid_path '/bad%' || return 1
  valid_path '/valid%20path'
}
test_reserved_names() {
  ! valid_name 'DIRECT' || return 1
  ! valid_name 'PROXY' || return 1
  ! valid_name '..' || return 1
  valid_name 'friendly name'
}
test_add_stops_before_next_prompt() {
  if node_add <<<$'9\nvalid-name\nbad-port' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts"; then return 1; fi
  [[ "$(jq '.nodes | length' "$NODES")" == 0 && ! -e "$SBM_ROOT/applied" && ! -e "$NODES.bak" ]]
}
test_builder_stops_on_eof() {
  local built
  if built=$(build_by_choice 12 n-aborted 41001 </dev/null); then return 1; fi
  [[ -z "$built" ]]
}
test_corrupt_state_rejected() {
  printf '%s\n' '{"nodes":{}}' >"$NODES"
  ! init_state
}
test_space_name_safe_tag() {
  local tag
  tag=$(uniq_tag n 'friendly name') || return 1
  [[ "$tag" =~ ^[A-Za-z0-9_.-]+$ && "$tag" != *..* ]]
}
test_duplicate_name_reprompt() {
  printf '%s\n' '{"nodes":[{"name":"existing","inbound":{"tag":"n-existing","listen_port":41001},"share":{"proto":"vless-tcp"}}]}' >"$NODES"
  node_add <<<$'9\nexisting\nunique\n41002' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
  [[ "$(jq -r '.nodes[-1].name' "$NODES")" == unique ]]
}
test_init_failure_no_prompt() {
  printf 'invalid JSON\n' >"$NODES"
  if node_add <<<$'9\nname\n41000' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts"; then return 1; fi
  ! grep -q '请输入协议选项' "$SBM_ROOT/prompts" && [[ ! -e "$SBM_ROOT/applied" ]]
}

test_occupied_port_reprompt() {
  printf '%s\n' '{"nodes":[{"name":"existing","inbound":{"tag":"n-existing","listen_port":41001},"share":{"proto":"vless-tcp"}}]}' >"$NODES"
  node_add <<<$'9\nnew-node\n41001\n41002' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
  jq -e '(.nodes | length) == 2 and .nodes[0].inbound.listen_port == 41001 and .nodes[1].inbound.listen_port == 41002' "$NODES" >/dev/null || return 1
  [[ "$(cat "$SBM_ROOT/applied")" == applied ]] || return 1
  grep -q '端口 41001 已被' "$SBM_ROOT/prompts"
}

test_modify_cancel_no_backup() {
  local input before
  printf '%s\n' '{"nodes":[{"name":"existing","inbound":{"tag":"n-existing","listen_port":41001},"share":{"proto":"vless-tcp"}}]}' >"$NODES"
  before=$(jq -cS . "$NODES") || return 1
  for input in $'1\n1\n/cancel' $'1\n2\n/cancel'; do
    if node_modify <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts"; then return 1; fi
    [[ ! -e "$NODES.bak" && ! -e "$SBM_ROOT/applied" && "$(jq -cS . "$NODES")" == "$before" ]] || return 1
  done
}

test_wbs_bad_sni_reprompt() {
  node_add <<<$'12\nwbs-node\n41003\nhttps://bad.example/path\nAllowed.Example' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
  jq -e '
    (.nodes | length) == 1
    and .nodes[0].share.proto == "vless-reality-wbs"
    and .nodes[0].share.sni == "allowed.example"
    and .nodes[0].inbound.tls.reality.handshake == {server:"127.0.0.1",server_port:42000}
    and .nodes[0].route_rules[1].domain == ["allowed.example"]
    and .nodes[0].route_rules[-1].action == "reject"
  ' "$NODES" >/dev/null || return 1
  [[ "$(cat "$SBM_ROOT/applied")" == applied ]]
}

test_unknown_prompt_rejected() {
  local answer
  if validate_prompt '未定义的选项: ' ordinary; then return 1; fi
  if answer=$(ask '未定义的选项: ' ordinary <<<'value'); then return 1; fi
  [[ -z "$answer" ]]
}

test_sandbox_sched_engine_isolation() {
  local before_meta
  before_meta=$(jq -cS . "$META") || return 1
  # Every host boundary records an invocation and fails; the sandbox must not
  # reach even a read-only crontab/systemctl probe or any interaction.
  # shellcheck disable=SC2329
  crontab() {
    printf 'crontab\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  # shellcheck disable=SC2329
  systemctl() {
    printf 'systemctl\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  # shellcheck disable=SC2329
  sysctl() {
    printf 'sysctl\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  # shellcheck disable=SC2329
  nft() {
    printf 'nft\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  # shellcheck disable=SC2329
  apt-get() {
    printf 'apt-get\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  # shellcheck disable=SC2329
  ask() {
    printf 'prompt\n' >>"$SBM_ROOT/host-calls"
    return 1
  }
  if sched_restart </dev/null; then return 1; fi
  if engine_switch </dev/null; then return 1; fi
  [[ ! -e "$SBM_ROOT/host-calls" && ! -e "$ETC/.cron-restart" && ! -e "$META.bak" && "$(jq -cS . "$META")" == "$before_meta" ]]
}

capture_manual_import() {
  # Capture only the synthetic outbound at the boundary before relay creation;
  # use the real import function and all real prompts/validators.
  # shellcheck disable=SC2329
  relay_add_with_outbound() {
    printf '%s' "$1" >"$SBM_ROOT/imported.json"
    printf 'relay\n' >>"$SBM_ROOT/relay-calls"
  }
}

test_manual_password_without_username() {
  local choice input
  capture_manual_import
  for choice in 3 4; do
    : >"$SBM_ROOT/relay-calls"
    printf -v input '%s\nproxy.example\n1080\n\norphan-password\ncorrect-user\ncorrect-password\nn' "$choice"
    third_party_import <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
    jq -e '.username == "correct-user" and .password == "correct-password"' "$SBM_ROOT/imported.json" >/dev/null || return 1
    [[ "$(cat "$SBM_ROOT/relay-calls")" == relay ]] || return 1
  done
}

test_manual_username_without_password() {
  local choice input
  capture_manual_import
  for choice in 3 4; do
    : >"$SBM_ROOT/relay-calls"
    printf -v input '%s\nproxy.example\n1080\norphan-user\n\ncorrect-user\ncorrect-password\nn' "$choice"
    third_party_import <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
    jq -e '.username == "correct-user" and .password == "correct-password"' "$SBM_ROOT/imported.json" >/dev/null || return 1
    [[ "$(cat "$SBM_ROOT/relay-calls")" == relay ]] || return 1
  done
}

test_manual_socks_password_byte_limit() {
  local password input
  capture_manual_import
  printf -v password '%128s' ''
  password=${password// /é}
  jq -ne --arg password "$password" '$password | utf8bytelength == 256' >/dev/null || return 1
  printf -v input '3\nproxy.example\n1080\nuser\n%s\nuser\ncorrect-password' "$password"
  third_party_import <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
  jq -e '.type == "socks" and .username == "user" and .password == "correct-password"' "$SBM_ROOT/imported.json" >/dev/null || return 1
  [[ "$(cat "$SBM_ROOT/relay-calls")" == relay ]]
}

test_manual_invalid_username_reprompt() {
  capture_manual_import
  third_party_import <<<$'3\nproxy.example\n1080\nbad user\ncorrect-user\ncorrect-password' >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
  jq -e '.username == "correct-user" and .password == "correct-password"' "$SBM_ROOT/imported.json" >/dev/null || return 1
  [[ "$(cat "$SBM_ROOT/relay-calls")" == relay ]]
}

test_manual_auth_abort_without_relay() {
  local input
  capture_manual_import
  for input in $'3\nproxy.example\n1080\n' $'3\nproxy.example\n1080\nuser' $'3\nproxy.example\n1080\n/cancel' $'4\nproxy.example\n8080\nuser\n/cancel'; do
    if third_party_import <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts"; then return 1; fi
    [[ ! -e "$SBM_ROOT/imported.json" && ! -e "$SBM_ROOT/relay-calls" ]] || return 1
  done
}

test_manual_empty_auth_is_explicit() {
  local choice input
  capture_manual_import
  for choice in 3 4; do
    : >"$SBM_ROOT/relay-calls"
    printf -v input '%s\nproxy.example\n1080\n\n\nn' "$choice"
    third_party_import <<<"$input" >"$SBM_ROOT/output" 2>"$SBM_ROOT/prompts" || return 1
    jq -e '(has("username") or has("password")) | not' "$SBM_ROOT/imported.json" >/dev/null || return 1
    [[ "$(cat "$SBM_ROOT/relay-calls")" == relay ]] || return 1
  done
}

passed=0 failed=0
for case_name in eof_is_not_enter invalid_then_eof invalid_then_correct empty_line_uses_default cancel menu_single_choice sni_is_domain ipv6_edges uri_path_escape reserved_names add_stops_before_next_prompt builder_stops_on_eof corrupt_state_rejected space_name_safe_tag duplicate_name_reprompt init_failure_no_prompt occupied_port_reprompt modify_cancel_no_backup wbs_bad_sni_reprompt unknown_prompt_rejected sandbox_sched_engine_isolation manual_password_without_username manual_username_without_password manual_socks_password_byte_limit manual_invalid_username_reprompt manual_auth_abort_without_relay manual_empty_auth_is_explicit; do
  if (setup_case "$case_name" && "test_$case_name") >"$test_root/$case_name.log" 2>&1; then
    printf 'PASS %s\n' "$case_name"
    ((passed += 1))
  else
    printf 'FAIL %s\n' "$case_name"
    ((failed += 1))
  fi
done
printf '%s passed; %s failed (real prompt and input validation tests).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
