#!/usr/bin/env bash
set -euo pipefail
umask 077

# Import validation only: synthetic credentials, isolated state, no network,
# no real encryption or running core. Valid imports must keep their semantics;
# malformed imports must stop before relay creation or encryption.
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk base64; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-imports.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-imports.* ]]; then
    rm -rf -- "$test_root"
  fi
}
trap cleanup EXIT

setup_case() {
  export SBM_ROOT="$test_root/$1"
  mkdir -p -- "$SBM_ROOT"
  # shellcheck disable=SC1090
  source <(sed '/^# ---------- 入口 ----------/,$d' "$SBM_SCRIPT")
  mkdir -p -- "$ETC" "${SB_BIN%/*}"
  printf '#!/bin/sh\nexit 1\n' >"$SB_BIN"
  chmod 700 "$SB_BIN"
  printf '%s\n' '{"nodes":[{"name":"fixture","share":{"proto":"vless-tcp"}}]}' >"$NODES"
  printf '%s\n' '{"routes":[],"forwards":[]}' >"$RELAY"
  fixture_uuid=00000000-0000-4000-8000-000000000001
  # Derive the key from exactly 32 synthetic bytes; avoid hand-counted Base64.
  fixture_key=$(printf '%032d' 0 | base64 -w0) || return 1
  fixture_blob='U2FsdGVkX18AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
  fixture_mac=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  fixture_outbound='{"type":"vless","server":"proxy.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"}'
  # The production functions call these boundary overrides.
  # shellcheck disable=SC2329
  init_state() { :; }
  # shellcheck disable=SC2329
  relay_add_with_outbound() { printf 'relay\n' >>"$SBM_ROOT/stages"; }
}

assert_json() {
  jq -e "$2" >/dev/null <<<"$1"
}

test_decoder_preserves_literals() {
  [[ "$(urldecode 'a+b%2Bc%5Ccd')" == 'a+b+c\cd' ]] || return 1
  [[ "$(urldecode 'literal\cvalue')" == 'literal\cvalue' ]]
}

test_decoder_rejects_bad_bytes() {
  local value
  for value in '%' '%0' '%GG' '%00' '%0a' '%0D' '%1F' '%7f' $'a\nb'; do
    if urldecode "$value" >/dev/null 2>&1; then return 1; fi
  done
}

test_vless_rejects_normalized_uuid() {
  local suffix
  for suffix in '%00' '\cgarbage'; do
    if parse_vless_link "vless://$fixture_uuid$suffix@proxy.example:443?type=tcp" >/dev/null 2>&1; then return 1; fi
  done
}

test_vless_rejects_bad_percent_path() {
  ! parse_vless_link "vless://$fixture_uuid@proxy.example:443?type=ws&path=/test%GG" >/dev/null 2>&1
}

test_vless_preserves_valid_options() {
  local outbound
  outbound=$(parse_vless_link "vless://$fixture_uuid@proxy.example:00443?security=tls&type=ws&sni=allowed.example&path=%2Fws&host=allowed.example&allowInsecure=0") || return 1
  validate_outbound "$outbound" || return 1
  assert_json "$outbound" '.server_port == 443 and .transport.path == "/ws" and .tls.insecure == false'
}

test_vless_ipv6_tls() {
  local outbound
  outbound=$(parse_vless_link "vless://$fixture_uuid@[2001:db8::1]:443?security=tls&type=tcp") || return 1
  validate_outbound "$outbound"
}

test_ss_trailing_slash() {
  local outbound
  outbound=$(parse_ss_link 'ss://YWVzLTEyOC1nY206c3ludGhldGlj@proxy.example:8388/') || return 1
  validate_outbound "$outbound" || return 1
  assert_json "$outbound" '.server_port == 8388 and .method == "aes-128-gcm" and .password == "synthetic"'
}

test_ss_literal_password() {
  local outbound
  outbound=$(parse_ss_link 'ss://aes-128-gcm:a+b%5Ccd@proxy.example:8388') || return 1
  assert_json "$outbound" '.password == "a+b\\cd"'
}

test_ss_plugin_location() {
  local outbound
  outbound=$(parse_ss_link 'ss://aes-128-gcm:plugin=value@proxy.example:8388') || return 1
  assert_json "$outbound" '.password == "plugin=value"' || return 1
  ! parse_ss_link 'ss://aes-128-gcm:synthetic@proxy.example:8388/?%70lugin=shadow-tls' >/dev/null 2>&1
}

test_ss2022_invalid_key() {
  local outbound
  if parse_ss_link 'ss://2022-blake3-aes-256-gcm:short@proxy.example:8388' >/dev/null 2>&1; then return 1; fi
  outbound='{"type":"shadowsocks","server":"proxy.example","server_port":8388,"method":"2022-blake3-aes-256-gcm","password":"short"}'
  ! validate_outbound "$outbound"
}

test_ss2022_valid_key() {
  local outbound
  outbound=$(parse_ss_link "ss://2022-blake3-aes-256-gcm:${fixture_key%=}%3D@proxy.example:8388") || return 1
  validate_outbound "$outbound" || return 1
  assert_json "$outbound" '(.password | @base64d) == ("0" * 32)'
}

test_b64_rejects_control_bytes() {
  ! b64d 'YQA=' >/dev/null 2>&1 || return 1
  ! b64d 'YQo=' >/dev/null 2>&1
}

test_tuic_uuid() {
  ! validate_outbound '{"type":"tuic","server":"proxy.example","server_port":443,"uuid":"------------------------------------","password":"synthetic","congestion_control":"bbr","tls":{"enabled":true,"server_name":"allowed.example"}}'
}

test_tuic_requires_tls() {
  ! validate_outbound '{"type":"tuic","server":"proxy.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001","password":"synthetic","congestion_control":"bbr","tls":{"enabled":false,"server_name":"allowed.example"}}'
}

test_trojan_transport_types() {
  ! validate_outbound '{"type":"trojan","server":"proxy.example","server_port":443,"password":"synthetic","tls":{"enabled":true,"server_name":"allowed.example"},"transport":{"type":"ws","path":123}}' || return 1
  ! validate_outbound '{"type":"trojan","server":"proxy.example","server_port":443,"password":"synthetic","tls":{"enabled":true,"server_name":"allowed.example"},"transport":{"type":"ws","path":"/ws","headers":{"Host":"bad host"}}}'
}

test_token_format_before_password() {
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'落地 Token'*)
        [[ ! -f "$SBM_ROOT/asked-token" ]] || return 1
        : >"$SBM_ROOT/asked-token"
        printf 'SBM2:x'
        ;;
      *'解密口令'*)
        printf 'password\n' >>"$SBM_ROOT/stages"
        return 1
        ;;
      *) return 1 ;;
    esac
  }
  if token_import >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_token_exact_salt_header() {
  local bad_blob version
  valid_token "SBM2:$fixture_blob:$fixture_mac" || return 1
  bad_blob=$(printf 'Salted_P%024d' 0 | base64 -w0) || return 1
  for version in SBM1 SBM2; do
    if [[ "$version" == SBM1 ]]; then
      if valid_token "$version:$bad_blob"; then return 1; fi
    elif valid_token "$version:$bad_blob:$fixture_mac"; then return 1; fi
  done
}

test_token_export_random_failure() {
  # shellcheck disable=SC2329
  ask() { printf 1; }
  # shellcheck disable=SC2329
  node_to_outbound() { printf '%s' "$fixture_outbound"; }
  # shellcheck disable=SC2329
  rand_pw() { return 1; }
  # shellcheck disable=SC2329
  openssl() {
    printf 'encryption\n' >>"$SBM_ROOT/stages"
    return 1
  }
  if token_export >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_token_export_invalid_outbound() {
  # shellcheck disable=SC2329
  ask() { printf 1; }
  # shellcheck disable=SC2329
  node_to_outbound() { printf '{}'; }
  # shellcheck disable=SC2329
  rand_pw() { printf 'synthetic-password'; }
  # shellcheck disable=SC2329
  openssl() {
    printf 'encryption\n' >>"$SBM_ROOT/stages"
    return 1
  }
  if token_export >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

setup_token_decryption() {
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'落地 Token'*)
        [[ ! -f "$SBM_ROOT/asked-token" ]] || return 1
        : >"$SBM_ROOT/asked-token"
        printf 'SBM2:%s:%s' "$fixture_blob" "$fixture_mac"
        ;;
      *'解密口令'*) printf 'synthetic-password' ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329
  token_mac() { printf '%s' "$fixture_mac"; }
  # shellcheck disable=SC2329
  openssl() { cat "$SBM_ROOT/plain.json"; }
}

test_token_valid_import() {
  jq -n --argjson outbound "$fixture_outbound" '{v:1,name:"fixture",outbound:$outbound}' >"$SBM_ROOT/plain.json" || return 1
  setup_token_decryption
  token_import >/dev/null 2>&1 || return 1
  [[ "$(cat "$SBM_ROOT/stages")" == relay ]]
}

test_token_invalid_name() {
  jq -n --argjson outbound "$fixture_outbound" '{v:1,name:"bad\nname",outbound:$outbound}' >"$SBM_ROOT/plain.json" || return 1
  setup_token_decryption
  if token_import >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_token_escaped_nul_name() {
  jq -n --argjson outbound "$fixture_outbound" '{v:1,name:"bad\u0000name",outbound:$outbound}' >"$SBM_ROOT/plain.json" || return 1
  setup_token_decryption
  if token_import >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_token_raw_nul() {
  jq -n --argjson outbound "$fixture_outbound" '{v:1,name:"fixture",outbound:$outbound}' >"$SBM_ROOT/plain.json" || return 1
  printf '\0' >>"$SBM_ROOT/plain.json"
  setup_token_decryption
  if token_import >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_token_multiple_json_values() {
  jq -n --argjson outbound "$fixture_outbound" '{v:1,name:"fixture",outbound:$outbound}' >"$SBM_ROOT/plain.json" || return 1
  cat "$SBM_ROOT/plain.json" "$SBM_ROOT/plain.json" >"$SBM_ROOT/two.json" || return 1
  mv "$SBM_ROOT/two.json" "$SBM_ROOT/plain.json"
  setup_token_decryption
  if token_import >/dev/null 2>&1; then return 1; fi
  [[ ! -e "$SBM_ROOT/stages" ]]
}

test_clash_includes_relay_entries() {
  mkdir -p -- "$SB_ETC"
  # Only public-address discovery and ownership registration are test fixtures.
  # shellcheck disable=SC2329
  server_ip() { printf '%s' '8.8.4.4'; }
  # shellcheck disable=SC2329
  mark_owned_if_new() { :; }
  # shellcheck disable=SC2329
  owned_has() { return 0; }
  jq -n --arg uuid "$fixture_uuid" '{nodes:[{name:"ordinary",inbound:{listen_port:41001},share:{proto:"vless-tcp",uuid:$uuid}}]}' >"$NODES" || return 1
  jq -n --arg uuid "$fixture_uuid" '{routes:[
    {name:"relay-plain",inbound:{listen_port:41002},share:{proto:"vless-tcp",uuid:$uuid}},
    {name:"relay-wbs",inbound:{listen_port:41003,tls:{reality:{private_key:"synthetic-private-key"}}},
     share:{proto:"vless-reality-wbs",uuid:$uuid,sni:"allowed.example",pbk:"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",sid:"00"},
     inbound_extra:[{tag:"private-gate",listen:"127.0.0.1",listen_port:41004}],
     route_rules:[{inbound:["private-gate"],action:"reject"}]}
  ],forwards:[]}' >"$RELAY" || return 1
  write_clash_yaml >/dev/null || return 1
  assert_json "$(cat "$SB_ETC/clash.yaml")" '
    (.proxies | map(.name)) == ["ordinary","relay-plain","relay-wbs"]
    and (.proxies | map(.port)) == [41001,41002,41003]
    and ."proxy-groups"[0].proxies == ["DIRECT","ordinary","relay-plain","relay-wbs"]
    and all(.. | objects; (has("private_key") or has("inbound_extra") or has("route_rules") or has("listen")) | not)
    and all(.. | strings; . != "private-gate" and . != "synthetic-private-key")
  ' || return 1
  printf '%s\n' '{"routes":[],"forwards":[]}' >"$RELAY"
  write_clash_yaml >/dev/null || return 1
  assert_json "$(cat "$SB_ETC/clash.yaml")" '(.proxies | map(.name)) == ["ordinary"] and ."proxy-groups"[0].proxies == ["DIRECT","ordinary"]'
}

test_clash_rejects_conflicting_names() {
  local conflict
  test_clash_includes_relay_entries || return 1
  cp "$SB_ETC/clash.yaml" "$SBM_ROOT/clash-before.json" || return 1
  for conflict in ordinary DIRECT PROXY REJECT REJECT-DROP PASS COMPATIBLE GLOBAL 'bad..name' 'bad/name'; do
    jq -n --arg uuid "$fixture_uuid" --arg name "$conflict" '{routes:[{name:$name,inbound:{listen_port:41002},share:{proto:"vless-tcp",uuid:$uuid}}],forwards:[]}' >"$RELAY" || return 1
    if write_clash_yaml >/dev/null 2>&1; then return 1; fi
    cmp -s "$SB_ETC/clash.yaml" "$SBM_ROOT/clash-before.json" || return 1
  done
}

passed=0
failed=0
run_test() {
  local name="$1" fn="$2" log="$test_root/$1.log"
  if (setup_case "$name" && "$fn") >"$log" 2>&1; then
    printf 'PASS %s\n' "$name"
    ((passed += 1))
  else
    # Never echo captured production output: real functions may contain links.
    printf 'FAIL %s\n' "$name" >&2
    ((failed += 1))
  fi
}

run_test decoder_preserves_literals test_decoder_preserves_literals
run_test decoder_rejects_bad_bytes test_decoder_rejects_bad_bytes
run_test vless_normalized_uuid test_vless_rejects_normalized_uuid
run_test vless_bad_percent_path test_vless_rejects_bad_percent_path
run_test vless_valid_options test_vless_preserves_valid_options
run_test vless_ipv6_tls test_vless_ipv6_tls
run_test ss_trailing_slash test_ss_trailing_slash
run_test ss_literal_password test_ss_literal_password
run_test ss_plugin_location test_ss_plugin_location
run_test ss2022_invalid_key test_ss2022_invalid_key
run_test ss2022_valid_key test_ss2022_valid_key
run_test b64_control_bytes test_b64_rejects_control_bytes
run_test tuic_uuid test_tuic_uuid
run_test tuic_tls test_tuic_requires_tls
run_test trojan_transport test_trojan_transport_types
run_test token_format_before_password test_token_format_before_password
run_test token_exact_salt_header test_token_exact_salt_header
run_test token_export_random_failure test_token_export_random_failure
run_test token_export_invalid_outbound test_token_export_invalid_outbound
run_test token_valid_import test_token_valid_import
run_test token_invalid_name test_token_invalid_name
run_test token_escaped_nul_name test_token_escaped_nul_name
run_test token_raw_nul test_token_raw_nul
run_test token_multiple_json_values test_token_multiple_json_values
run_test clash_relay_exports test_clash_includes_relay_entries
run_test clash_conflicting_names test_clash_rejects_conflicting_names
printf '%s passed; %s failed (isolated import validation, mock boundaries).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
