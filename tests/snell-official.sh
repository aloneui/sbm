#!/usr/bin/env bash
set -euo pipefail
umask 077

# Snell 官方 snell-server 后端回归: 沙盒模式只写 conf/unit 文件,
# 不下载二进制、不调用 systemctl。核心为 JSON 检查 stub。
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SBM_SCRIPT=${SBM_SCRIPT:-"$repo_dir/sbm.sh"}
for dependency in jq sed awk; do
  command -v "$dependency" >/dev/null || {
    printf 'Missing test dependency: %s\n' "$dependency" >&2
    exit 1
  }
done
test_parent=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
test_root=$(mktemp -d "$test_parent/sbm-snell.XXXXXX")
cleanup() {
  if [[ -d "$test_root" && "$test_root" == "$test_parent"/sbm-snell.* ]]; then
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
case "${1:-}" in
  check) jq -e '(.inbounds | type == "array")' "$3" >/dev/null ;;
  *) exit 1 ;;
esac
CORE
  chmod 700 "$SB_BIN" || return 1
  # shellcheck disable=SC2329
  need_root() { :; }
  # shellcheck disable=SC2329
  server_ip() { printf '%s' '8.8.4.4'; }
  # shellcheck disable=SC2329
  rand_pw() { printf '%s' 'fixture-password'; }
  # shellcheck disable=SC2329
  ask() {
    case "$1" in
      *'Snell 版本'*) printf '%s' "${TEST_SNELL_VERSION:-5}" ;;
      *'Snell 后端'*) printf '%s' "${TEST_SNELL_BACKEND:-1}" ;;
      *) printf '%s' "${2:-}" ;;
    esac
  }
}

assert_json() {
  jq -e "$2" >/dev/null <<<"$1" || {
    printf 'Assertion failed: %s\n' "$3" >&2
    return 1
  }
}

add_node() { # <name> <built-json>
  jq --arg name "$1" --argjson built "$2" '.nodes += [{name:$name} + $built]' "$NODES" | atomic_write "$NODES"
}

test_build_versions_backends() {
  local v built
  for v in 4 5 6; do
    built=$(TEST_SNELL_VERSION=$v TEST_SNELL_BACKEND=1 build_snell "n-v$v" 42000) || return 1
    assert_json "$built" ".share.backend == \"official\" and .share.version == $v
      and .inbound.type == \"snell\" and .inbound.version == $v" "official v$v state" || return 1
  done
  built=$(TEST_SNELL_VERSION=6 TEST_SNELL_BACKEND=2 build_snell n-sb 42001) || return 1
  assert_json "$built" '.share.backend == "sing-box" and .share.version == 6' 'sing-box backend state' || return 1
  # sing-box 后端不支持 v4 入站
  ! TEST_SNELL_VERSION=4 TEST_SNELL_BACKEND=2 build_snell n-bad 42002 >/dev/null 2>&1 || return 1
  # 默认版本 5 / 默认后端官方
  built=$(build_snell n-def 42003) || return 1
  assert_json "$built" '.share.version == 5 and .share.backend == "official"' 'defaults v5 official'
}

test_rebuild_excludes_official() {
  local off sb legacy
  off=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=1 build_snell n-off 42010) || return 1
  sb=$(TEST_SNELL_VERSION=6 TEST_SNELL_BACKEND=2 build_snell n-sb 42011) || return 1
  # 旧节点无 backend 字段视为 sing-box, 不自动迁移
  legacy=$(jq 'del(.share.backend)' <<<"$sb") || return 1
  legacy=$(jq '.inbound.tag = "n-legacy" | .inbound.listen_port = 42012' <<<"$legacy") || return 1
  add_node off "$off" && add_node sb "$sb" && add_node legacy "$legacy" || return 1
  rebuild_config >/dev/null 2>&1 || return 1
  jq -e '[.inbounds[].tag] | index("n-off") == null
    and index("n-sb") != null and index("n-legacy") != null' "$CONF" >/dev/null || return 1
  # conf/unit 生成内容
  local conf="$SNELL_ETC/n-off.conf" unit="$ROOT/etc/systemd/system/sbm-snell-n-off.service"
  [[ -f "$conf" && -f "$unit" ]] || return 1
  grep -Fxq '# managed by sbm; do not edit' "$conf" || return 1
  grep -Fxq '[snell-server]' "$conf" || return 1
  grep -Fxq 'listen = 0.0.0.0:42010' "$conf" || return 1
  grep -Fxq 'obfs = off' "$conf" || return 1
  grep -Fxq 'ipv6 = true' "$conf" || return 1
  grep -Fq 'Description=Snell server n-off (managed by sbm)' "$unit" || return 1
  grep -Fq "ExecStart=$ROOT/usr/local/bin/snell-server-v5.0.1 -c $conf" "$unit" || return 1
  grep -Fxq 'Restart=on-failure' "$unit" || return 1
  # sing-box 后端节点不生成官方文件
  [[ ! -e "$SNELL_ETC/n-sb.conf" && ! -e "$ROOT/etc/systemd/system/sbm-snell-n-sb.service" ]] || return 1
  # fw_desired: v5 official 含 tcp+udp; sing-box v6 仅 tcp
  local fw
  fw=$(fw_desired) || return 1
  [[ "$fw" == *'42010/tcp'* && "$fw" == *'42010/udp'* ]] || return 1
  [[ "$fw" == *'42011/tcp'* && "$fw" != *'42011/udp'* ]] || return 1
}

test_v6_conf_mode_and_listen_addr() {
  local built
  built=$(TEST_SNELL_VERSION=6 TEST_SNELL_BACKEND=1 build_snell n-v6 42020) || return 1
  # 专线网卡具体地址原样写入 listen
  built=$(jq '.inbound.listen = "172.16.4.37"' <<<"$built") || return 1
  add_node v6 "$built" || return 1
  rebuild_config >/dev/null 2>&1 || return 1
  grep -Fxq 'listen = 172.16.4.37:42020' "$SNELL_ETC/n-v6.conf" || return 1
  grep -Fxq 'mode = default' "$SNELL_ETC/n-v6.conf" || return 1
  grep -Fq "snell-server-v6.0.0 -c" "$ROOT/etc/systemd/system/sbm-snell-n-v6.service" || return 1
  # v6 官方仅 tcp 进防火墙
  local fw
  fw=$(fw_desired) || return 1
  [[ "$fw" == *'42020/tcp'* && "$fw" != *'42020/udp'* ]]
}

test_stale_cleanup() {
  local built
  built=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=1 build_snell n-gone 42030) || return 1
  add_node gone "$built" || return 1
  rebuild_config >/dev/null 2>&1 || return 1
  [[ -f "$SNELL_ETC/n-gone.conf" ]] || return 1
  # 非 sbm 标记的残留文件不得清理
  printf '%s\n' '[snell-server]' >"$SNELL_ETC/foreign.conf"
  printf '%s\n' '[Unit]' 'Description=foreign' >"$ROOT/etc/systemd/system/sbm-snell-foreign.service"
  jq '.nodes = []' "$NODES" | atomic_write "$NODES" || return 1
  rebuild_config >/dev/null 2>&1 || return 1
  [[ ! -e "$SNELL_ETC/n-gone.conf" ]] || return 1
  [[ ! -e "$ROOT/etc/systemd/system/sbm-snell-n-gone.service" ]] || return 1
  [[ -f "$SNELL_ETC/foreign.conf" && -f "$ROOT/etc/systemd/system/sbm-snell-foreign.service" ]]
}

test_share_link_block_quic() {
  local built link
  built=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=1 build_snell n-q 42040) || return 1
  link=$(share_link 8.8.4.4 42040 qnode "$(jq -c .share <<<"$built")") || return 1
  [[ "$link" == *'version = 5, block-quic = off' ]] || return 1
  built=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=2 build_snell n-q2 42041) || return 1
  link=$(share_link 8.8.4.4 42041 qnode2 "$(jq -c .share <<<"$built")") || return 1
  [[ "$link" != *'block-quic'* ]] || return 1
  built=$(TEST_SNELL_VERSION=6 TEST_SNELL_BACKEND=1 build_snell n-q3 42042) || return 1
  link=$(share_link 8.8.4.4 42042 qnode3 "$(jq -c .share <<<"$built")") || return 1
  [[ "$link" != *'block-quic'* ]]
}

test_official_relay_rejected() {
  local built
  built=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=1 build_snell r-off 42050) || return 1
  jq --argjson b "$built" '.routes += [{name:"relay"} + $b + {outbound:{type:"direct",tag:"out-r-off"}}]' \
    "$RELAY" | atomic_write "$RELAY" || return 1
  ! rebuild_config >/dev/null 2>&1
}

test_relay_entry_forces_singbox() {
  local built
  # 中转入口固定 sing-box 后端, 不询问后端; v4 直接拒绝
  built=$(BUILD_FOR_RELAY=1 TEST_SNELL_VERSION=6 build_snell r-sb 42060 2>/dev/null) || return 1
  assert_json "$built" '.share.backend == "sing-box" and .share.version == 6' 'relay entry sing-box' || return 1
  if BUILD_FOR_RELAY=1 TEST_SNELL_VERSION=4 build_snell r-bad 42061 >/dev/null 2>&1; then return 1; fi
}

test_share_label() {
  local built
  built=$(TEST_SNELL_VERSION=5 TEST_SNELL_BACKEND=1 build_snell n-lab 42070) || return 1
  [[ "$(share_label "$(jq -c .share <<<"$built")")" == 'Snell v5 (官方)' ]] || return 1
  built=$(TEST_SNELL_VERSION=6 TEST_SNELL_BACKEND=2 build_snell n-lab2 42071) || return 1
  [[ "$(share_label "$(jq -c .share <<<"$built")")" == 'Snell v6 (sing-box)' ]] || return 1
  [[ "$(share_label '{"proto":"ss"}')" == 'Shadowsocks' ]]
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

run_test build_versions_backends test_build_versions_backends
run_test rebuild_excludes_official test_rebuild_excludes_official
run_test v6_conf_mode_and_listen_addr test_v6_conf_mode_and_listen_addr
run_test stale_cleanup test_stale_cleanup
run_test share_link_block_quic test_share_link_block_quic
run_test official_relay_rejected test_official_relay_rejected
run_test relay_entry_forces_singbox test_relay_entry_forces_singbox
run_test share_label test_share_label
printf '%s passed; %s failed (isolated logic tests, mock core).\n' "$passed" "$failed"
[[ "$failed" == 0 ]]
