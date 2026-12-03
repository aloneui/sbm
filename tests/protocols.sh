#!/usr/bin/env bash
set -euo pipefail
umask 077

# Isolated state/serialization regressions. The core below is a JSON-checking
# stub: these tests do not claim to verify real sing-box or public connectivity.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-protocols.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-protocols.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

setup_case() {
  export SBM_ROOT="$test_root/$1"
  mkdir -p -- "$SBM_ROOT"
  # Load definitions only so the CLI setup and entry point cannot run.
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  init_state || return 1
  mkdir -p -- "${SB_BIN%/*}"
  cat >"$SB_BIN" <<'CORE'
#!/usr/bin/env sh
set -eu
case "${1:-}" in
  generate)
    case "${2:-}" in
      uuid) printf '%s\n' '00000000-0000-4000-8000-000000000001' ;;
      reality-keypair)
        printf '%s\n' 'PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' 'PublicKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        ;;
      *) exit 1 ;;
    esac
    ;;
  check)
    if [ -n "${SBM_TEST_CHECK_MARKER:-}" ]; then
      printf '%s\n' check >>"$SBM_TEST_CHECK_MARKER"
    fi
    [ "${SBM_TEST_REJECT_CHECK:-0}" = 0 ] || exit 1
    jq -e '(.inbounds | type == "array") and (.route.rules | type == "array")' "$3" >/dev/null
    ;;
  *) exit 1 ;;
esac
CORE
  chmod 700 "$SB_BIN" || return 1
  # These overrides are called by the sourced production functions.
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  server_ip() { printf '%s' '8.8.4.4'; }
  # Random values are fixtures; cryptographic generation is outside this suite.
  # shellcheck disable=SC2329
  rand_hex() { printf '%0*d' "$(($1 * 2))" 0; }
  # shellcheck disable=SC2329
  rand_pw() { printf '%s' 'fixture-password'; }
  # shellcheck disable=SC2329
  openssl() {
    if [[ "$*" == 'rand -base64 32' ]]; then
      printf '%s\n' 'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA='
    else
      printf 'Unexpected OpenSSL operation in fixture test\n' >&2
      return 1
    fi
  }
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'Reality 伪装域名'*) printf '%s' 'allowed.example' ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
}

assert_json() {
  local data="$1" expression="$2" label="$3"
  jq -e "$expression" >/dev/null <<<"$data" || {
    printf 'Assertion failed: %s\n' "$label" >&2
    return 1
  }
}

add_fixture_node() {
  jq --arg name "$1" --argjson built "$2" '.nodes += [{name:$name} + $built]' "$NODES" | atomic_write "$NODES"
}

test_legacy_reality() {
  local built
  built=$(build_by_choice 1 n-legacy 41001) || return 1
  assert_json "$built" '
    .share.proto == "vless-reality"
    and .inbound.tls.reality.handshake == {server:"allowed.example",server_port:443}
    and .inbound.users[0].flow == "xtls-rprx-vision"
    and (has("inbound_extra") | not) and (has("route_rules") | not)
  ' 'original Reality behavior is preserved'
}

test_wbs_menu() {
  local menu
  menu=$(menu_protocols 2>&1) || return 1
  [[ "$menu" == *'[1] VLESS + TCP + Reality + Vision'* && "$menu" == *'[12]'* && "$menu" == *WBS* ]] || return 1
  validate_prompt '请输入协议选项 [0]: ' 12 || return 1
  validate_prompt '选择中转入口协议 [0 取消]: ' 12
}

test_wbs_guard() {
  local built
  built=$(build_by_choice 12 n-guard 41002) || return 1
  # $guard is a jq variable, not a shell expansion.
  # shellcheck disable=SC2016
  assert_json "$built" '
    .inbound_extra[0] as $guard |
    .share.proto == "vless-reality-wbs"
    and .inbound.users[0].flow == "xtls-rprx-vision"
    and .inbound.tls.reality.handshake == {server:"127.0.0.1",server_port:$guard.listen_port}
    and $guard.type == "direct" and $guard.listen == "127.0.0.1" and $guard.network == "tcp"
    and $guard.listen_port != .inbound.listen_port
    and ($guard | has("override_address") | not)
    and (.route_rules | length) == 3
    and all(.route_rules[]; .inbound == [$guard.tag])
    and .route_rules[0].action == "sniff" and .route_rules[0].sniffer == ["tls"]
    and (.route_rules[1].protocol | if type == "array" then . else [.] end) == ["tls"]
    and .route_rules[1].domain == ["allowed.example"]
    and .route_rules[1].action == "route" and .route_rules[1].outbound == "direct"
    and .route_rules[1].override_address == "allowed.example" and .route_rules[1].override_port == 443
    and .route_rules[2].action == "reject"
  ' 'WBS filters only successfully sniffed, exact-SNI fallback traffic'
}

test_wbs_link() {
  local built share link legacy_link outbound
  built=$(build_by_choice 12 n-share 41003) || return 1
  share=$(jq -c .share <<<"$built") || return 1
  link=$(share_link 8.8.4.4 41003 wbs-node "$share") || return 1
  legacy_link=$(share_link 8.8.4.4 41003 wbs-node "$(jq '.proto="vless-reality"' <<<"$share")") || return 1
  [[ "$link" == "$legacy_link" ]] || return 1
  outbound=$(parse_vless_link "$link") || return 1
  validate_outbound "$outbound" || return 1
  assert_json "$outbound" '.tls.reality.enabled and .flow == "xtls-rprx-vision" and .server_port == 41003' 'WBS uses an ordinary Reality client link'
}

test_wbs_clash_and_token() {
  local built outbound
  built=$(build_by_choice 12 n-export 41004) || return 1
  add_fixture_node wbs-node "$built" || return 1
  write_clash_yaml >/dev/null || return 1
  # SBM writes JSON, which is valid YAML and retains string scalar types.
  assert_json "$(cat "$SB_ETC/clash.yaml")" '
    any(.proxies[]; .name == "wbs-node" and .type == "vless" and ."reality-opts"."public-key" != null)
    and any(."proxy-groups"[]; .name == "PROXY" and .proxies == ["DIRECT","wbs-node"])
  ' 'WBS appears both as a proxy and as a selectable proxy-group member' || return 1
  outbound=$(node_to_outbound "$built") || return 1
  validate_outbound "$outbound" || return 1
  assert_json "$outbound" '
    .type == "vless" and .tls.reality.enabled and .flow == "xtls-rprx-vision"
    and .server == "8.8.4.4" and .server_port == 41004
    and (.tls.reality | has("private_key") | not)
    and (has("route_rules") | not) and (has("inbound_extra") | not)
  ' 'Token contains only public client parameters'
}

test_wbs_delete() {
  local first second legacy tag guard
  first=$(build_by_choice 12 n-first 41005) || return 1
  add_fixture_node first "$first" || return 1
  second=$(build_by_choice 12 n-second 41006) || return 1
  add_fixture_node second "$second" || return 1
  legacy=$(build_by_choice 1 n-legacy 41007) || return 1
  add_fixture_node legacy "$legacy" || return 1
  rebuild_config >/dev/null || return 1
  assert_json "$(cat "$CONF")" '(.inbounds | length) == 5 and (.route.rules | length) == 6' 'two WBS nodes coexist with legacy Reality' || return 1
  [[ "$(fw_desired)" == $'41005/tcp\n41006/tcp\n41007/tcp' ]] || return 1
  tag=$(jq -r .inbound.tag <<<"$first")
  guard=$(jq -r .inbound_extra[0].tag <<<"$first")
  # shellcheck disable=SC2329
  ask() {
    case "$1" in *'输入要删除的序号'*) printf 1 ;; *'确认删除'*) printf y ;; *) return 1 ;; esac
  }
  node_delete >/dev/null || return 1
  jq -e --arg public "$tag" --arg guard "$guard" '
    (.inbounds | length) == 3 and (.route.rules | length) == 3
    and all(.inbounds[]; .tag != $public and .tag != $guard)
    and all(.route.rules[]; (.inbound | index($guard)) == null)
  ' "$CONF" >/dev/null
}

test_wbs_port_change() {
  local built internal
  built=$(build_by_choice 12 n-change 41008) || return 1
  internal=$(jq -r .inbound_extra[0].listen_port <<<"$built") || return 1
  add_fixture_node change "$built" || return 1
  rebuild_config >/dev/null || return 1
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'输入要修改的序号'*) printf 1 ;;
      *'[1] 改名称'*) printf 2 ;;
      *'新端口'*) printf 41009 ;;
      *) return 1 ;;
    esac
  }
  node_modify >/dev/null || return 1
  jq -e --argjson internal "$internal" '
    .nodes[0].inbound.listen_port == 41009
    and .nodes[0].inbound_extra[0].listen_port == $internal
    and .nodes[0].inbound.tls.reality.handshake.server_port == $internal
  ' "$NODES" >/dev/null || return 1
  ! check_port_free "$internal" n-change >/dev/null 2>&1
}

test_relay_wbs() {
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'中转节点名称'*) printf relay-wbs ;;
      *'选择中转入口协议'*) printf 12 ;;
      *'中转监听端口'*) printf 41010 ;;
      *'Reality 伪装域名'*) printf allowed.example ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
  relay_add_with_outbound '{"type":"socks","tag":"","server":"proxy.example","server_port":1080,"version":"5"}' >/dev/null || return 1
  assert_json "$(cat "$RELAY")" '(.routes[0].inbound_extra | length) == 1 and (.routes[0].route_rules | length) == 3' 'relay persists its helper inbound and guard rules' || return 1
  assert_json "$(cat "$CONF")" '
    (.inbounds | length) == 2 and (.route.rules | length) == 4
    and .route.rules[0].action == "sniff" and .route.rules[2].action == "reject"
    and .route.rules[1].outbound == "direct"
    and .route.rules[3].outbound == "out-r-relay-wbs"
    and .route.rules[3].inbound == ["r-relay-wbs"]
  ' 'fallback stays direct while authenticated relay traffic uses its destination'
}

test_relay_shadowtls() {
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'中转节点名称'*) printf relay-shadow ;;
      *'选择中转入口协议'*) printf 8 ;;
      *'中转监听端口'*) printf 41011 ;;
      *'请选择加密方式'*) printf 8 ;;
      *'ShadowTLS 伪装域名'*) printf allowed.example ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
  relay_add_with_outbound '{"type":"socks","tag":"","server":"proxy.example","server_port":1080,"version":"5"}' >/dev/null || return 1
  # $all and $tag are jq variables.
  # shellcheck disable=SC2016
  assert_json "$(cat "$CONF")" '
    . as $config | .inbounds as $all |
    any($all[]; .type == "shadowtls" and (.detour as $tag |
      any($all[]; .tag == $tag and .type == "shadowsocks")
      and any($config.route.rules[]; .inbound == [$tag] and .outbound == "out-r-relay-shadow")))
  ' 'ShadowTLS relay routes authenticated detour traffic to its configured destination'
}

test_clash_string_scalars() {
  local built
  built=$(build_by_choice 1 n-scalars 41020) || return 1
  built=$(jq '.share.sid="00112233"' <<<"$built") || return 1
  add_fixture_node 'true' "$built" || return 1
  write_clash_yaml >/dev/null || return 1
  assert_json "$(cat "$SB_ETC/clash.yaml")" '
    .proxies[0].name == "true"
    and .proxies[0]."reality-opts"."short-id" == "00112233"
    and ."proxy-groups"[0].proxies == ["DIRECT","true"]
  ' 'YAML-compatible export preserves leading-zero short IDs and boolean-looking names'
}

test_ss2022_link() {
  local share link outbound password
  share='{"proto":"ss","method":"2022-blake3-aes-256-gcm","password":"//////////////////////////////////////////8="}'
  password=$(jq -r .password <<<"$share")
  password="+${password:1}"
  share=$(jq --arg password "$password" '.password=$password' <<<"$share") || return 1
  link=$(share_link 8.8.4.4 41021 'node name' "$share") || return 1
  [[ "$link" == 'ss://2022-blake3-aes-256-gcm:'* && "$link" == *'%2B'* && "$link" == *'%2F'* && "$link" == *'%3D@8.8.4.4:41021#node%20name' ]] || return 1
  outbound=$(parse_ss_link "$link") || return 1
  [[ "$(jq -r .password <<<"$outbound")" == "$password" ]] || return 1
  assert_json "$outbound" '.method == "2022-blake3-aes-256-gcm"' 'SS2022 SIP002 userinfo round-trips special password bytes' || return 1
  validate_outbound "$outbound"
}

test_shadowtls_plugin_link() {
  local share link
  share='{"proto":"ss-shadowtls","method":"2022-blake3-aes-256-gcm","password":"//////////////////////////////////////////8=","stls_password":"fixture-password","stls_host":"allowed.example","version":3}'
  link=$(share_link 8.8.4.4 41022 'plugin name' "$share") || return 1
  [[ "$link" == 'ss://2022-blake3-aes-256-gcm:'* && "$link" == *'@8.8.4.4:41022/?plugin='* && "$link" == *'#plugin%20name' ]]
}

test_helper_conflicts() {
  printf '%s\n' '{"routes":[{"inbound":{"tag":"r-parent","listen_port":41012},"inbound_extra":[{"tag":"n-collision","listen_port":41013}]}],"forwards":[]}' | atomic_write "$RELAY" || return 1
  port_conflict 41013 || return 1
  ! check_port_free 41013 r-parent >/dev/null 2>&1 || return 1
  [[ "$(uniq_tag n collision)" != n-collision ]]
}

test_add_rollback() {
  local legacy before_nodes before_config
  legacy=$(build_by_choice 1 n-existing 41014) || return 1
  add_fixture_node existing "$legacy" || return 1
  rebuild_config >/dev/null || return 1
  before_nodes=$(jq -cS . "$NODES")
  before_config=$(jq -cS . "$CONF")
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'请输入协议选项'*) printf 12 ;;
      *'节点名称'*) printf rejected ;;
      *'监听端口'*) printf 41015 ;;
      *'Reality 伪装域名'*) printf allowed.example ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
  export SBM_TEST_REJECT_CHECK=1
  export SBM_TEST_CHECK_MARKER="$SBM_ROOT/check-attempts"
  if node_add >/dev/null 2>&1; then return 1; fi
  [[ -f "$SBM_TEST_CHECK_MARKER" && "$(cat "$SBM_TEST_CHECK_MARKER")" == check ]] || return 1
  [[ "$(jq -cS . "$NODES")" == "$before_nodes" && "$(jq -cS . "$CONF")" == "$before_config" ]]
}

test_wbs_corrupt_state_rejected() {
  local built original_nodes original_config mutation
  built=$(build_by_choice 12 n-corrupt 41023) || return 1
  add_fixture_node corrupt "$built" || return 1
  rebuild_config >/dev/null || return 1
  original_nodes=$(jq -cS . "$NODES")
  original_config=$(jq -cS . "$CONF")
  for mutation in \
    'del(.nodes[0].route_rules)' \
    'del(.nodes[0].inbound_extra)' \
    '.nodes[0].inbound.tls.reality.handshake.server="allowed.example"' \
    '.nodes[0].inbound_extra[0].listen="::"' \
    '.nodes[0].route_rules[1].domain=["other.example"]' \
    'del(.nodes[0].route_rules[1].protocol)' \
    'del(.nodes[0].route_rules[2])'; do
    jq "$mutation" <<<"$original_nodes" | atomic_write "$NODES" || return 1
    if rebuild_config >/dev/null 2>&1; then
      printf 'Damaged WBS state was accepted\n' >&2
      return 1
    fi
    [[ "$(jq -cS . "$CONF")" == "$original_config" ]] || return 1
  done
}

test_hysteria_obfs() {
  local row outbound invalid
  row='{"inbound":{"listen_port":41016},"share":{"proto":"hysteria2","sni":"allowed.example","password":"fixture-password","obfs":"fixture-obfs"}}'
  outbound=$(node_to_outbound "$row") || return 1
  assert_json "$outbound" '.obfs == {type:"salamander",password:"fixture-obfs"}' 'Hysteria2 Token preserves Salamander' || return 1
  validate_outbound "$outbound" || return 1
  invalid=$(jq '.obfs.type="unknown"' <<<"$outbound")
  ! validate_outbound "$invalid" || return 1
  invalid=$(jq '.obfs.password=""' <<<"$outbound")
  ! validate_outbound "$invalid" || return 1
  outbound=$(node_to_outbound "$(jq '.share.obfs=""' <<<"$row")") || return 1
  assert_json "$outbound" 'has("obfs") | not' 'disabled obfuscation stays absent' || return 1
  validate_outbound "$outbound"
}

test_grpc_token() {
  local row outbound
  row='{"inbound":{"listen_port":41017},"share":{"proto":"vless-grpc","sni":"allowed.example","uuid":"00000000-0000-4000-8000-000000000001","service":"grpc-service"}}'
  outbound=$(node_to_outbound "$row") || return 1
  assert_json "$outbound" '.type == "vless" and .transport == {type:"grpc",service_name:"grpc-service"} and .tls.enabled' 'gRPC Token preserves transport service name' || return 1
  validate_outbound "$outbound"
}

test_tls_default_verification() {
  local outbound
  outbound=$(parse_vless_link 'vless://00000000-0000-4000-8000-000000000001@proxy.example:443?security=tls&type=tcp&sni=allowed.example') || return 1
  assert_json "$outbound" '.tls.enabled and ((.tls.insecure // false) == false)' 'third-party TLS verifies certificates by default'
}

test_tls_explicit_insecure() {
  local link outbound
  link='vless://00000000-0000-4000-8000-000000000001@proxy.example:443?security=tls&type=tcp&sni=allowed.example'
  outbound=$(parse_vless_link "$link&allowInsecure=1") || return 1
  assert_json "$outbound" '.tls.insecure == true' 'explicit TLS insecure opt-in is retained' || return 1
  outbound=$(parse_vless_link "$link&allowInsecure=0") || return 1
  assert_json "$outbound" '(.tls.insecure // false) == false' 'explicit false remains secure' || return 1
  ! parse_vless_link "$link&allowInsecure=2" >/dev/null 2>&1 || return 1
  ! parse_vless_link "$link&allowInsecure=1&allowInsecure=0" >/dev/null 2>&1
}

test_reality_short_id() {
  local link outbound
  link='vless://00000000-0000-4000-8000-000000000001@proxy.example:443?security=reality&type=tcp&sni=allowed.example&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  outbound=$(parse_vless_link "$link&sid=00") || return 1
  validate_outbound "$outbound" || return 1
  ! parse_vless_link "$link&sid=a" >/dev/null 2>&1 || return 1
  outbound=$(jq '.tls.reality.short_id="a"' <<<"$outbound") || return 1
  ! validate_outbound "$outbound"
}

test_tcp_listener_protocols() {
  printf '%s\n' '{"inbounds":[{"type":"socks","listen":"::","listen_port":41018},{"type":"snell","listen":"::","listen_port":41019}]}' | atomic_write "$CONF" || return 1
  # The sourced verify_listeners function reads ROOT and calls ss.
  # shellcheck disable=SC2034
  ROOT=''
  # shellcheck disable=SC2329
  ss() {
    case "$*" in
      *-lnt*) printf '%s\n' 'LISTEN 0 128 [::]:41018 [::]:*' 'LISTEN 0 128 [::]:41019 [::]:*' ;;
      *-lnu*) : ;;
      *) return 1 ;;
    esac
  }
  verify_listeners || return 1
  [[ "$(fw_desired)" == $'41018/tcp\n41019/tcp' ]]
}

passed=0
failed=0
run_test() {
  local name="$1" fn="$2" log="$test_root/$1.log"
  if (setup_case "$name" && "$fn") >"$log" 2>&1; then
    printf 'PASS %s\n' "$name"
    ((passed += 1))
  else
    # Do not echo captured function output: production functions may print links.
    printf 'FAIL %s\n' "$name" >&2
    ((failed += 1))
  fi
}

run_test legacy_reality test_legacy_reality
run_test wbs_menu test_wbs_menu
run_test wbs_guard test_wbs_guard
run_test wbs_standard_link test_wbs_link
run_test wbs_clash_and_token test_wbs_clash_and_token
run_test wbs_delete test_wbs_delete
run_test wbs_port_change test_wbs_port_change
run_test relay_wbs test_relay_wbs
run_test relay_shadowtls test_relay_shadowtls
run_test clash_string_scalars test_clash_string_scalars
run_test ss2022_link test_ss2022_link
run_test shadowtls_plugin_link test_shadowtls_plugin_link
run_test helper_conflicts test_helper_conflicts
run_test add_rollback test_add_rollback
run_test wbs_corrupt_state_rejected test_wbs_corrupt_state_rejected
run_test hysteria_obfs test_hysteria_obfs
run_test grpc_token test_grpc_token
run_test tls_default_verification test_tls_default_verification
run_test tls_explicit_insecure test_tls_explicit_insecure
run_test reality_short_id test_reality_short_id
run_test tcp_listener_protocols test_tcp_listener_protocols
printf '%s passed; %s failed (isolated logic tests, mock core).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
