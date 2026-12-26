#!/usr/bin/env bash
# sbm — sing-box 节点/中转管理脚本
# 由 Muse 从零编写。不含任何第三方脚本代码。
# 设计原则:
#   1. 核心只从 sing-box 官方 GitHub Release 下载, 必须取得并匹配官方 SHA-256 摘要
#   2. 本脚本永不自更新, 不回传配置数据; 除包管理器和官方 Release 外, 仅在生成分享链接时查询公网 IP (api.ipify.org, 不发送任何配置)
#   3. 所有状态保存在 /etc/sbm/*.json, 配置由状态文件全量重建, 可审计可回滚
#   4. Snell 官方后端只从 Surge 官方 dl.nssurge.com 下载固定版本 snell-server (v4.1.1/v5.0.1/v6.0.0), 不自更新; sing-box 后端保留作回退
# 用法: 以 root 运行  bash sbm.sh   (可用 SBM_ROOT=/tmp/xxx 做沙盒测试)
set -uo pipefail
umask 077

ROOT="${SBM_ROOT:-}"
ETC="$ROOT/etc/sbm"
SB_ETC="$ROOT/etc/sing-box"
SB_BIN="$ROOT/usr/local/bin/sing-box"
SB_LINK="$ROOT/usr/local/bin/sbm"
UNIT="$ROOT/etc/systemd/system/sing-box.service"
CONF="$SB_ETC/config.json"
NODES="$ETC/nodes.json"
RELAY="$ETC/relay.json"
META="$ETC/meta.json"
OWNED="$ETC/.owned-files"
CERTDIR="$SB_ETC/certs"
SNELL_ETC="$ETC/snell"
VER="0.7.0"
if [[ -t 1 && -t 2 && -z "${NO_COLOR:-}" ]]; then
  C_R=$'\033[0m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_RED=$'\033[31m'
else
  C_R=''; C_G=''; C_Y=''; C_B=''; C_RED=''
fi
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_R" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_R" "$*"; }
err()  { printf '%s[x]%s %s\n' "$C_RED" "$C_R" "$*" >&2; }
valid_port() {
  local v="${1:-}"
  [[ "$v" =~ ^[0-9]{1,5}$ ]] || return 1
  (( 10#$v >= 1 && 10#$v <= 65535 ))
}
valid_ipv4() {
  local v="${1:-}" octet
  [[ "$v" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  local IFS=.; read -r -a _octets <<<"$v"
  for octet in "${_octets[@]}"; do (( 10#$octet <= 255 )) || return 1; done
}
valid_public_ipv4() {
  valid_ipv4 "${1:-}" || return 1
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  a=$((10#$a)); b=$((10#$b)); c=$((10#$c))
  (( a > 0 && a < 224 && a != 10 && a != 127 )) || return 1
  (( a == 169 && b == 254 )) && return 1
  (( a == 172 && b >= 16 && b <= 31 )) && return 1
  (( a == 192 && b == 168 )) && return 1
  (( a == 100 && b >= 64 && b <= 127 )) && return 1
  (( a == 192 && b == 0 && c == 0 )) && return 1
  (( a == 192 && b == 0 && c == 2 )) && return 1
  (( a == 192 && b == 88 && c == 99 )) && return 1
  (( a == 198 && (b == 18 || b == 19) )) && return 1
  (( a == 198 && b == 51 && c == 100 )) && return 1
  (( a == 203 && b == 0 && c == 113 )) && return 1
  return 0
}
valid_domain() {
  local v="${1:-}" label
  [[ ${#v} -le 253 && "$v" =~ ^[A-Za-z0-9.-]+$ && "$v" != .* && "$v" != *. ]] || return 1
  [[ ! "$v" =~ ^[0-9.]+$ ]] || return 1
  [[ "$v" == *.* ]] || return 1
  local IFS=.; read -r -a _labels <<<"$v"
  for label in "${_labels[@]}"; do
    [[ ${#label} -ge 1 && ${#label} -le 63 && "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
}
valid_ipv6() {
  local v="${1:-}" left right part count=0
  local -a left_parts=() right_parts=() parts=()
  [[ "$v" == *:* && "$v" != *:::* ]] || return 1
  if [[ "$v" == *::* ]]; then
    left="${v%%::*}"; right="${v#*::}"
    [[ "$right" != *::* ]] || return 1
    [[ "$left" != :* && "$left" != *: && "$right" != :* && "$right" != *: ]] || return 1
    IFS=: read -r -a left_parts <<<"$left"
    IFS=: read -r -a right_parts <<<"$right"
    for part in "${left_parts[@]}" "${right_parts[@]}"; do
      [ -n "$part" ] || continue
      [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
      ((count+=1))
    done
    (( count < 8 ))
  else
    [[ "$v" != :* && "$v" != *: ]] || return 1
    IFS=: read -r -a parts <<<"$v"
    for part in "${parts[@]}"; do
      [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
      ((count+=1))
    done
    (( count == 8 ))
  fi
}
valid_host() {
  local v="${1:-}"
  [[ ${#v} -le 253 && "$v" != *[[:space:][:cntrl:]]* ]] || return 1
  if [[ "$v" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then valid_ipv4 "$v"; return; fi
  valid_domain "$v" || valid_ipv6 "$v"
}
valid_name() {
  local v="${1:-}"
  [[ ${#v} -ge 1 && ${#v} -le 64 && "$v" =~ ^[A-Za-z0-9_.\ -]+$ && "$v" != " "* && "$v" != *" " && "$v" != *..* ]] || return 1
  case "$v" in DIRECT|REJECT|REJECT-DROP|PASS|COMPATIBLE|GLOBAL|PROXY) return 1 ;; esac
}
valid_path() {
  local v="${1:-}" rest
  [[ ${#v} -le 2048 && "$v" =~ ^/[A-Za-z0-9._~/%-]*$ && "$v" != *..* ]] || return 1
  rest="$v"
  while [[ "$rest" == *%* ]]; do
    rest="${rest#*%}"
    [[ "$rest" =~ ^[A-Fa-f0-9]{2} ]] || return 1
    case "${rest:0:2}" in 0[0-9a-fA-F]|1[0-9a-fA-F]|7[fF]) return 1 ;; esac
    rest="${rest:2}"
  done
}
valid_service() { [[ "${1:-}" =~ ^[A-Za-z0-9_.-]{1,128}$ ]]; }
valid_user() { [[ "${1:-}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; }
valid_choice() { local v="${1:-}" allowed="$2"; [[ "$v" =~ ^[0-9]+$ && " $allowed " == *" $v "* ]]; }

validate_prompt() {
  local p="$1" v="$2" n
  [[ ${#v} -le 65536 && "$v" != *[[:cntrl:]]* ]] || return 1
  case "$p" in
    *"确认卸载?"*|*"确认清空"*|*"确认删除"*|*"启用 Salamander"*|*"启用 TLS"*|*"尝试校时"*)
      [[ "$v" == y || "$v" == Y || "$v" == n || "$v" == N ]] ;;
    *"[1] 改名称"*) valid_choice "$v" "0 1 2" ;;
    *"[1] 目标地址"*) valid_choice "$v" "0 1 2 3 4" ;;
    *"Reality 伪装域名"*|*"TLS 域名"*|*"ShadowTLS 伪装域名"*) valid_domain "$v" ;;
    *"WebSocket 路径"*) valid_path "$v" ;;
    *"gRPC 服务名"*) valid_service "$v" ;;
    *"节点名称"*|*"新名称"*) valid_name "$v" ;;
    *"服务器地址"*|*"目标地址 (IP/域名)"*|*"新目标地址"*) valid_host "$v" ;;
    *"端口"*) valid_port "$v" ;;
    *"用户名 [user]"*) valid_user "$v" ;;
    *"用户名 (可空)"*) [[ -z "$v" ]] || valid_user "$v" ;;
    *"主菜单选项"*) valid_choice "$v" "0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19" ;;
    *"中转菜单选项"*) valid_choice "$v" "0 1 2 3 4 5 6 7 8" ;;
    *"转发菜单选项"*) valid_choice "$v" "0 1 2 3 4 5 6" ;;
    *"请输入协议选项"*|*"选择中转入口协议"*) valid_choice "$v" "0 1 2 3 4 5 6 7 8 9 10 11 12" ;;
    *"请选择加密方式"*) valid_choice "$v" "1 2 3 4 5 6 7 8" ;;
    *"协议 [1]TCP+UDP"*) valid_choice "$v" "1 2 3" ;;
    *"[1] sing-box 引擎"*) valid_choice "$v" "0 1 2" ;;
    *"[1] 每天 04:00"*) valid_choice "$v" "0 1 2" ;;
    *"[1] Cloudflare"*) valid_choice "$v" "0 1 2 3" ;;
    *"[1] vless:// 链接"*) valid_choice "$v" "0 1 2 3 4" ;;
    *"选择导入方式"*) valid_choice "$v" "0 1 2 3 4" ;;
    *"输入要删除的序号"*|*"输入要删除的链路序号"*|*"输入要修改的序号"*|*"输入要修改的转发序号"*|*"选择要导出的落地节点"*|*"输入链路序号"*|*"删除序号"*)
      [[ "$v" == 0 ]] && return 0
      [[ "$v" =~ ^[0-9]{1,6}$ ]] || return 1
      case "$p" in
        *"落地节点"*) n=$(jq '.nodes|length' "$NODES" 2>/dev/null || echo 0) ;;
        *"链路序号"*) n=$(jq '.routes|length' "$RELAY" 2>/dev/null || echo 0) ;;
        *"删除序号"*) n=$(jq '.forwards|length' "$RELAY" 2>/dev/null || echo 0) ;;
        *"转发序号"*) n=$(jq '.forwards|length' "$RELAY" 2>/dev/null || echo 0) ;;
        *"链路"*) n=$(jq '.routes|length' "$RELAY" 2>/dev/null || echo 0) ;;
        *) n=$(jq '.nodes|length' "$NODES" 2>/dev/null || echo 0); [[ "$p" == *"链路"* ]] && n=$(jq '.routes|length' "$RELAY" 2>/dev/null || echo 0) ;;
      esac
      (( 10#$v >= 1 && 10#$v <= n )) ;;
    *"粘贴 vless:// 链接"*) parse_vless_link "$v" >/dev/null 2>&1 ;;
    *"粘贴 ss:// 链接"*) parse_ss_link "$v" >/dev/null 2>&1 ;;
    *"落地 Token"*) valid_token "$v" ;;
    *"解密口令"*) [[ ${#v} -ge 8 && ${#v} -le 256 ]] ;;
    *"密码 (可空)"*) [[ ${#v} -le 256 ]] ;;
    *"Snell 版本"*) valid_choice "$v" "4 5 6" ;;
    *"Snell 后端"*) valid_choice "$v" "1 2" ;;
    *) err "该输入项尚未配置校验规则，已中止"; return 1 ;;
  esac
}
input_hint() {
  case "$1" in
    *"域名"*) err "请输入完整域名，如 www.microsoft.com；不要填 IP、https://、端口、路径或通配符" ;;
    *"名称"*) err "名称需为 1–64 位字母、数字、空格或 _.-；不能首尾空格、含连续点、使用 DIRECT/PROXY 等保留名称" ;;
    *"端口"*) err "端口必须是 1–65535 的整数" ;;
    *"路径"*) err "路径必须以 / 开头；百分号后需有两位十六进制，不能含控制字符或连续点" ;;
    *"Token"*) err "请输入完整 SBM1/SBM2 Token；不能缺少密文或完整性标签" ;;
    *"链接"*) err "链接格式或协议参数无效；请检查完整链接、认证、地址、端口和传输参数" ;;
    *) err "输入无效，请按当前提示重新输入；输入 /cancel 可取消本次操作" ;;
  esac
}
ask() {
  local p="$1" d="${2:-}" v
  while true; do
    printf '%s' "$p" >&2
    if ! IFS= read -r v; then
      err "输入已结束，已中止当前操作"; return 1
    fi
    [[ "$v" != /cancel ]] || { err "已取消当前操作"; return 1; }
    v="${v:-$d}"
    case "$p" in *"(y/N"*|*"(y/n"*) v="${v,,}" ;; esac
    if validate_prompt "$p" "$v"; then
      case "$p" in
        *"端口"*) [[ "$v" =~ ^[0-9]+$ ]] && v=$((10#$v)) ;;
        *"序号"*|*"落地节点"*) [[ "$v" =~ ^[0-9]+$ ]] && v=$((10#$v)) ;;
      esac
      printf '%s' "$v"; return 0
    fi
    input_hint "$p"
  done
}
ask_name() { # <prompt> <default> [exclude-inbound-tag]
  local prompt="$1" default="${2:-}" exclude="${3:-}" value taken
  while true; do
    value=$(ask "$prompt" "$default") || return 1
    taken=$(jq -sr --arg name "$value" --arg ex "$exclude" '
      any((.[0].nodes[]?, .[1].routes[]?); .name == $name and .inbound.tag != $ex)' "$NODES" "$RELAY") || return 1
    if [[ "$taken" == false ]]; then printf '%s' "$value"; return 0; fi
    err "该名称已被节点或中转使用，请输入其他名称"
  done
}
ask_port() { # <prompt> <default> [exclude-tag]
  local value
  while true; do
    value=$(ask "$1" "${2:-}") || return 1
    if check_port_free "$value" "${3:-}"; then printf '%s' "$value"; return 0; fi
  done
}
pause(){ printf '按回车继续...' >&2; read -r _ || true; }

atomic_write() {
  local dest="$1" dir base tmp
  dir="${dest%/*}"; base="${dest##*/}"
  [ ! -L "$dest" ] && { [ ! -e "$dest" ] || [ -f "$dest" ]; } || { err "原子写入目标不是普通文件，拒绝替换: $dest"; return 1; }
  tmp=$(mktemp "$dir/.${base}.XXXXXX") || return 1
  if cat > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$dest"; then return 0; fi
  rm -f -- "$tmp"; return 1
}
acquire_state_lock() {
  has flock || { err "缺少 flock，无法安全锁定状态；请安装 util-linux 后重试"; return 1; }
  [ ! -L "$ETC" ] || { err "状态目录是符号链接，拒绝访问: $ETC"; return 1; }
  [ -d "$ETC" ] || mark_owned_if_new 'etc/sbm/' "$ETC" || return 1
  mkdir -p "$ETC" || return 1; chmod 700 "$ETC" || return 1
  [ ! -L "$ETC/.lock" ] || { err "状态锁文件是符号链接，拒绝访问"; return 1; }
  exec {SBM_LOCK_FD}>"$ETC/.lock" || return 1
  chmod 600 "$ETC/.lock" || { err "无法保护状态锁文件权限"; return 1; }
  flock -n "$SBM_LOCK_FD" || { err "另一个 sbm 实例正在修改状态，请稍后重试"; return 1; }
}
mark_owned_if_new() {
  local rel="$1" path="$2"
  [ ! -L "$path" ] || { err "目标是符号链接，拒绝替换: $path"; return 1; }
  [ -e "$path" ] && return 0
  record_owned "$rel"
}
owned_has() { [ -f "$OWNED" ] && grep -Fxq -- "$1" "$OWNED"; }
record_owned() {
  local rel="$1"
  [[ "$rel" =~ ^[A-Za-z0-9._/-]+$ && "$rel" != /* && "$rel" != *..* ]] || { err "拒绝记录不安全的所有权路径"; return 1; }
  [ ! -L "$ETC" ] || { err "状态目录是符号链接，拒绝写入所有权清单"; return 1; }
  mkdir -p "$ETC" && chmod 700 "$ETC" || { err "无法保护所有权清单目录"; return 1; }
  [ ! -L "$OWNED" ] && { [ ! -e "$OWNED" ] || [ -f "$OWNED" ]; } || { err "所有权清单不是普通文件，拒绝访问"; return 1; }
  touch "$OWNED" && chmod 600 "$OWNED" || { err "无法保护所有权清单权限"; return 1; }
  grep -Fxq -- "$rel" "$OWNED" 2>/dev/null || printf '%s\n' "$rel" >> "$OWNED"
}
unrecord_owned() {
  local rel="$1"
  owned_has "$rel" || return 0
  (grep -Fxv -- "$rel" "$OWNED" || true) | atomic_write "$OWNED"
}
restore_state() {
  local backup="$1" dest="$2"
  mv -f -- "$backup" "$dest" && chmod 600 "$dest" || { err "严重：状态回滚失败，需人工检查 $backup 与 $dest"; return 1; }
}
backup_state() {
  local src="$1" dest="${1}.bak" rel
  if [ -e "$dest" ] || [ -L "$dest" ]; then err "发现未处理的状态备份，拒绝覆盖: $dest"; return 1; fi
  rel="etc/sbm/${src##*/}.bak"
  record_owned "$rel" || return 1
  cp -- "$src" "$dest" && chmod 600 "$dest"
}

need_root() { [ "$(id -u)" = 0 ] || { err "需要 root 运行"; exit 1; }; }
has() { command -v "$1" >/dev/null 2>&1; }

install_deps() {
  local miss=()
  has jq || miss+=(jq); has curl || miss+=(curl); has openssl || miss+=(openssl)
  has flock || miss+=(util-linux); has ss || miss+=(iproute2)
  [ ${#miss[@]} -eq 0 ] && return 0
  warn "安装依赖: ${miss[*]}"
  if has apt-get; then apt-get update -qq && apt-get install -y -qq "${miss[@]}" >/dev/null
  elif has apk; then apk add --no-cache "${miss[@]}"
  elif has dnf; then dnf install -y "${miss[@]}"
  else err "未知包管理器, 请手动安装: ${miss[*]}"; return 1; fi
}

init_state() {
  local path
  for path in "$ETC" "$SB_ETC" "$CERTDIR"; do
    [ ! -L "$path" ] || { err "状态目录是符号链接，拒绝访问: $path"; return 1; }
  done
  [ ! -L "$OWNED" ] && { [ ! -e "$OWNED" ] || [ -f "$OWNED" ]; } || { err "所有权清单不是普通文件，拒绝访问"; return 1; }
  [ -d "$ETC" ] || mark_owned_if_new 'etc/sbm/' "$ETC" || return 1
  [ -d "$SB_ETC" ] || mark_owned_if_new 'etc/sing-box/' "$SB_ETC" || return 1
  [ -d "$CERTDIR" ] || mark_owned_if_new 'etc/sing-box/certs/' "$CERTDIR" || return 1
  install -d -m 700 "$ETC" "$SB_ETC" "$CERTDIR" || return 1
  if [ ! -f "$NODES" ]; then mark_owned_if_new 'etc/sbm/nodes.json' "$NODES" || return 1; printf '%s\n' '{"nodes":[]}' | atomic_write "$NODES" || return 1; fi
  if [ ! -f "$RELAY" ]; then mark_owned_if_new 'etc/sbm/relay.json' "$RELAY" || return 1; printf '%s\n' '{"routes":[],"forwards":[]}' | atomic_write "$RELAY" || return 1; fi
  if [ ! -f "$META" ]; then mark_owned_if_new 'etc/sbm/meta.json' "$META" || return 1; printf '%s\n' '{"dns":"cf"}' | atomic_write "$META" || return 1; fi
  for path in "$NODES" "$RELAY" "$META"; do
    [ ! -L "$path" ] && [ -f "$path" ] || { err "状态文件不是普通文件，拒绝访问: $path"; return 1; }
  done
  chmod 700 "$ETC" "$SB_ETC" "$CERTDIR" || { err "无法保护状态目录权限"; return 1; }
  chmod 600 "$NODES" "$RELAY" "$META" || { err "无法保护敏感状态文件权限"; return 1; }
  if ! jq -se 'length == 1 and (.[0] | type == "object" and (.nodes | type == "array")
    and all(.nodes[]; type == "object" and (.name | type == "string") and (.inbound | type == "object") and (.share | type == "object")))' "$NODES" >/dev/null 2>&1 \
    || ! jq -se 'length == 1 and (.[0] | type == "object" and (.routes | type == "array") and (.forwards | type == "array")
    and all(.routes[]; type == "object" and (.name | type == "string") and (.inbound | type == "object") and (.share | type == "object") and (.outbound | type == "object"))
    and all(.forwards[]; type == "object" and (.tag | type == "string") and (.target_host | type == "string")
      and (.network | IN("tcp","udp","tcp_and_udp"))
      and (.listen_port | type == "number" and floor == . and . >= 1 and . <= 65535)
      and (.target_port | type == "number" and floor == . and . >= 1 and . <= 65535)))' "$RELAY" >/dev/null 2>&1 \
    || ! jq -se 'length == 1 and (.[0] | type == "object" and (.dns | IN("cf","google","ali"))
    and ((.fw_engine // "sing-box") | IN("sing-box","nft")))' "$META" >/dev/null 2>&1; then
    err "状态文件损坏或结构不合法；请先修复 nodes.json / relay.json / meta.json，当前操作已中止"
    return 1
  fi
}

# ---------- 随机/生成 ----------
rand_port() { echo $(( (RANDOM % 40000) + 20000 )); }
rand_hex()  { openssl rand -hex "$1"; }
rand_pw()   { openssl rand -base64 18 | tr -d '/+=' | head -c "${1:-16}"; }
gen_uuid()  { if [ -x "$SB_BIN" ]; then "$SB_BIN" generate uuid; else cat /proc/sys/kernel/random/uuid; fi; }
_SBM_IP_CACHE=""; _SBM_IP_LOOKED=0
server_ip() { # 本进程内缓存, 避免一次操作多次查询公网 IP
  if [ "$_SBM_IP_LOOKED" = 0 ]; then
    _SBM_IP_LOOKED=1
    local candidate
    candidate=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)
    candidate="${candidate//$'\n'/}"
    valid_public_ipv4 "$candidate" && _SBM_IP_CACHE="$candidate"
  fi
  printf '%s' "$_SBM_IP_CACHE"
}

# ---------- 核心管理 ----------
core_version() { [ -x "$SB_BIN" ] && "$SB_BIN" version 2>/dev/null | head -1 | awk '{print $3}' || echo ""; }

core_restore_file() { # 从私密快照原子恢复文件及其原权限
  local source="$1" target="$2" tmp
  tmp=$(mktemp "${target}.restore.XXXXXX") || return 1
  if cp -p -- "$source" "$tmp" && mv -f -- "$tmp" "$target"; then return 0; fi
  rm -f -- "$tmp"; return 1
}

core_rollback_install() {
  local backup="$1" had_bin="$2" had_unit="$3" had_owned="$4" restarted="$5" enabled_new="$6" failed=0
  if [ -z "$ROOT" ] && [ "$enabled_new" = 1 ]; then
    systemctl disable sing-box >/dev/null 2>&1 || { err "严重：无法取消本次新增的服务自启"; failed=1; }
  fi
  if [ "$had_bin" = 1 ]; then core_restore_file "$backup/sing-box" "$SB_BIN" || { err "严重：旧核心恢复失败"; failed=1; }
  else rm -f -- "$SB_BIN" || { err "严重：本次新增核心无法移除"; failed=1; }; fi
  if [ -z "$ROOT" ]; then
    if [ "$had_unit" = 1 ]; then core_restore_file "$backup/sing-box.service" "$UNIT" || { err "严重：旧服务单元恢复失败"; failed=1; }
    else rm -f -- "$UNIT" || { err "严重：本次新增服务单元无法移除"; failed=1; }; fi
  fi
  if [ "$had_owned" = 1 ]; then core_restore_file "$backup/owned-files" "$OWNED" || { err "严重：所有权记录恢复失败"; failed=1; }
  else rm -f -- "$OWNED" || { err "严重：本次所有权记录无法移除"; failed=1; }; fi
  if [ -z "$ROOT" ]; then
    systemctl daemon-reload || { err "严重：恢复服务单元后 daemon-reload 失败"; failed=1; }
    if [ "$restarted" = 1 ]; then
      if systemctl restart sing-box && { sleep 1; systemctl is-active --quiet sing-box; } && verify_listeners; then :
      else err "严重：旧核心已尝试恢复，但服务运行/监听核验失败"; failed=1; fi
    fi
  fi
  [ "$failed" = 0 ]
}

core_apply_candidate() { # <同目录候选文件> <期望版本>
  local candidate="$1" expected="$2" version_text old_active="inactive" old_enabled="" fragment="" load_state="" backup
  local had_bin=0 had_unit=0 had_owned=0 restarted=0 enabled_new=0 failed=0
  [ -f "$candidate" ] && [ -x "$candidate" ] && [ ! -L "$candidate" ] || { err "候选核心不是普通可执行文件"; return 1; }
  if [ -L "$SB_BIN" ] || { [ -e "$SB_BIN" ] && [ ! -f "$SB_BIN" ]; }; then err "核心目标不是普通文件，拒绝安装"; return 1; fi
  if [ -L "$CONF" ] || { [ -e "$CONF" ] && [ ! -f "$CONF" ]; }; then err "现有配置不是普通文件，拒绝升级"; return 1; fi
  if [ -L "$UNIT" ] || { [ -e "$UNIT" ] && [ ! -f "$UNIT" ]; }; then err "服务单元不是普通文件，拒绝升级"; return 1; fi
  if [ -e "$UNIT" ] && ! grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then err "发现非 SBM 服务单元，拒绝覆盖"; return 1; fi
  if [ -e "$SB_BIN" ] && ! owned_has 'usr/local/bin/sing-box' && [ ! -f "$UNIT" ]; then err "现有核心未登记为 SBM 管理，拒绝覆盖"; return 1; fi
  if [ -L "$OWNED" ] || { [ -e "$OWNED" ] && [ ! -f "$OWNED" ]; }; then err "所有权记录不是普通文件，拒绝升级"; return 1; fi
  version_text=$("$candidate" version 2>/dev/null) || { err "候选核心无法运行，旧核心未改动"; return 1; }
  [ "${version_text%%$'\n'*}" = "sing-box version $expected" ] || { err "候选核心版本与下载版本不符，旧核心未改动"; return 1; }
  if [ -f "$CONF" ] && ! "$candidate" check -c "$CONF" >/dev/null 2>&1; then err "候选核心不兼容现有配置，旧核心未改动"; return 1; fi
  if [ -z "$ROOT" ]; then
    load_state=$(systemctl show -p LoadState --value sing-box 2>/dev/null) || :
    fragment=$(systemctl show -p FragmentPath --value sing-box 2>/dev/null) || :
    case "$load_state" in
      not-found)
        [ ! -e "$UNIT" ] && [ -z "$fragment" ] || { err "服务单元文件与 systemd 状态不一致，暂不安装"; return 1; }
        old_active=inactive; old_enabled=not-found ;;
      loaded)
        [ "$fragment" = "$UNIT" ] && [ -f "$UNIT" ] || { err "sing-box 服务来自其他安装位置，拒绝接管"; return 1; }
        old_active=$(systemctl is-active sing-box 2>/dev/null) || :
        case "$old_active" in active|inactive|failed) ;; *) err "无法确认服务稳定状态，暂不升级: ${old_active:-unknown}"; return 1;; esac
        old_enabled=$(systemctl is-enabled sing-box 2>/dev/null) || :
        case "$old_enabled" in enabled|enabled-runtime|disabled) ;; *) err "服务自启状态不支持安全升级: ${old_enabled:-unknown}"; return 1;; esac ;;
      *) err "无法确认服务加载状态，暂不升级: ${load_state:-unknown}"; return 1 ;;
    esac
    if [ "$old_active" = active ] && { [ ! -f "$CONF" ] || [ ! -x "$SB_BIN" ] || [ ! -f "$UNIT" ]; }; then err "运行中的服务缺少可回滚的核心、配置或服务单元，拒绝升级"; return 1; fi
  fi
  backup=$(mktemp -d "$ETC/.core-upgrade.XXXXXX") || { err "无法创建升级快照"; return 1; }
  if [ -f "$SB_BIN" ]; then had_bin=1; cp -p -- "$SB_BIN" "$backup/sing-box" || failed=1; fi
  if [ -f "$UNIT" ]; then had_unit=1; cp -p -- "$UNIT" "$backup/sing-box.service" || failed=1; fi
  if [ -f "$OWNED" ]; then had_owned=1; cp -p -- "$OWNED" "$backup/owned-files" || failed=1; fi
  [ "$failed" = 0 ] || { rm -rf -- "$backup"; err "升级快照失败，旧核心未改动"; return 1; }
  if ! record_owned 'usr/local/bin/sing-box' || ! mv -f -- "$candidate" "$SB_BIN"; then
    err "核心原子替换失败"; failed=1
  elif ! write_unit; then err "服务单元更新失败"; failed=1
  elif [ -z "$ROOT" ] && [ "$had_unit" = 0 ]; then
    enabled_new=1
    enable_service || { err "新服务自启设置失败"; failed=1; }
  fi
  if [ "$failed" = 0 ] && [ -z "$ROOT" ] && [ "$old_active" = active ]; then
    restarted=1
    if systemctl restart sing-box && { sleep 1; systemctl is-active --quiet sing-box; } && verify_listeners; then :
    else err "新核心的服务运行/监听核验失败"; failed=1; fi
  fi
  if [ "$failed" != 0 ]; then
    if core_rollback_install "$backup" "$had_bin" "$had_unit" "$had_owned" "$restarted" "$enabled_new"; then
      rm -rf -- "$backup"; err "核心升级失败，已恢复升级前的文件与服务状态"
    else err "核心升级及部分回滚失败；保留私密快照供修复: $backup"; fi
    return 1
  fi
  rm -rf -- "$backup"
  ok "sing-box 已安装: sing-box version $expected"
  if [ -n "$ROOT" ]; then warn "沙盒模式：已验证核心和现有配置，未操作系统服务"
  elif [ "$old_active" = active ]; then ok "服务已使用新核心运行并通过监听核验"
  elif [ ! -f "$CONF" ]; then warn "尚无节点配置；添加节点后启动服务"
  else say "服务原本未运行；已保留该状态，可从服务菜单启动"; fi
}

core_install() {
  need_root; install_deps || return 1
  [ ! -L "$SB_BIN" ] || { err "sing-box 核心路径是符号链接，拒绝更新"; return 1; }
  [ ! -e "$SB_BIN" ] || [ -f "$SB_BIN" ] || { err "sing-box 核心目标不是普通文件，拒绝更新"; return 1; }
  if [ -e "$SB_BIN" ] && ! owned_has 'usr/local/bin/sing-box'; then
    if [ -f "$UNIT" ] && [ ! -L "$UNIT" ] && grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then
      :
    else err "发现未登记的 sing-box 核心，拒绝覆盖以免影响现有安装: $SB_BIN"; return 1; fi
  fi
  local arch tarball url rel ver tmp digest actual
  case "$(uname -m)" in
    x86_64) arch="amd64" ;; aarch64) arch="arm64" ;; armv7l) arch="armv7" ;;
    *) err "不支持的架构: $(uname -m)"; return 1 ;;
  esac
  rel=$(curl -fsSL --max-time 20 https://api.github.com/repos/SagerNet/sing-box/releases/latest) || { err "获取官方版本失败"; return 1; }
  ver=$(printf '%s' "$rel" | jq -r '.tag_name' | sed 's/^v//')
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || { err "Release 版本号格式无效，拒绝拼接下载路径"; return 1; }
  tarball="sing-box-${ver}-linux-${arch}.tar.gz"
  digest=$(printf '%s' "$rel" | jq -r --arg n "$tarball" '.assets[]? | select(.name == $n) | .digest // empty' | head -1)
  [[ "$digest" =~ ^sha256:[0-9a-fA-F]{64}$ ]] || { err "GitHub Release API 未提供该安装包的 SHA-256 摘要，按安全策略中止安装"; return 1; }
  url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/${tarball}"
  tmp=$(mktemp -d) || { err "无法创建下载临时目录，已中止安装"; return 1; }
  say "下载官方 sing-box v${ver} (${arch}) ..."
  curl --proto '=https' -fL --max-time 300 -o "$tmp/$tarball" "$url" || { err "下载失败"; rm -rf "$tmp"; return 1; }
  actual="sha256:$(sha256sum "$tmp/$tarball" | awk '{print $1}')"
  [ "${actual,,}" = "${digest,,}" ] || { err "安装包 SHA-256 与 GitHub Release API 摘要不符，已中止"; rm -rf "$tmp"; return 1; }
  ok "GitHub Release API SHA-256 校验通过: ${actual#sha256:}"
  tar -xzf "$tmp/$tarball" -C "$tmp" || { err "解压失败"; rm -rf "$tmp"; return 1; }
  [ ! -L "$SB_BIN" ] || { err "sing-box 路径是符号链接，拒绝覆盖"; rm -rf "$tmp"; return 1; }
  local insttmp
  [ -d "${SB_BIN%/*}" ] || install -d -m 755 "${SB_BIN%/*}" || { rm -rf "$tmp"; err "无法创建核心安装目录"; return 1; }
  insttmp=$(mktemp "${SB_BIN}.XXXXXX") || { err "无法创建核心安装临时文件"; rm -rf "$tmp"; return 1; }
  install -m 755 "$tmp/sing-box-${ver}-linux-${arch}/sing-box" "$insttmp" || { rm -f "$insttmp"; rm -rf "$tmp"; err "核心文件安装失败"; return 1; }
  rm -rf "$tmp"
  if core_apply_candidate "$insttmp" "$ver"; then return 0; fi
  rm -f -- "$insttmp"; return 1
}

write_unit() {
  [ -n "$ROOT" ] && return 0   # 沙盒模式不写 systemd
  [ ! -L "$UNIT" ] || { err "sing-box.service 是符号链接，拒绝覆盖"; return 1; }
  if [ -e "$UNIT" ] && ! grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then
    err "发现非 sbm 管理的 sing-box.service，拒绝覆盖"; return 1
  fi
  if [ -e "$UNIT" ]; then record_owned 'etc/systemd/system/sing-box.service' || return 1
  else mark_owned_if_new 'etc/systemd/system/sing-box.service' "$UNIT" || return 1; fi
  local unit_tmp
  unit_tmp=$(mktemp "${UNIT%/*}/.sing-box.service.XXXXXX") || return 1
  cat > "$unit_tmp" <<EOF || { rm -f -- "$unit_tmp"; err "sing-box.service 临时文件写入失败"; return 1; }
[Unit]
Description=sing-box service (managed by sbm)
After=network.target nss-lookup.target

[Service]
User=root
ExecStart=$SB_BIN run -c $CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  chmod 600 "$unit_tmp" && mv -f "$unit_tmp" "$UNIT" || { rm -f "$unit_tmp"; err "sing-box.service 原子写入失败"; return 1; }
  systemctl daemon-reload
}
enable_service() { [ -n "$ROOT" ] && return 0; systemctl enable sing-box >/dev/null 2>&1 || { err "服务自启设置失败, 请手动执行: systemctl enable sing-box"; return 1; }; }
svc() { # svc <action>
  if [ -n "$ROOT" ]; then say "(沙盒模式, 跳过 systemctl $1)"; return 0; fi
  systemctl "$1" sing-box
}
svc_state() {
  if [ -n "$ROOT" ]; then echo "沙盒"; return; fi
  local state
  state=$(systemctl is-active sing-box 2>/dev/null) || :
  printf '%s\n' "${state:-unknown}"
}

uninstall_firewall() {
  local input route failed=0
  input=$(fw_tracking input) && route=$(fw_tracking route) || return 1
  [ -z "$ROOT" ] || return 0
  [ -n "$input$route" ] || return 0
  if ! fw_active; then
    err "仍有 SBM 受管 UFW 规则，但 UFW 未启用或状态不可查询；保留追踪文件，请先恢复 UFW 后重试卸载"
    return 1
  fi
  fw_apply_rules input '' || failed=1
  fw_apply_rules route '' || failed=1
  [ "$failed" = 0 ] || { err "防火墙规则未完全回收，已保留追踪记录并中止卸载"; return 1; }
}

core_uninstall() {
  need_root
  if [ -L "$ETC" ] || [ -L "$OWNED" ] || { [ -e "$OWNED" ] && [ ! -f "$OWNED" ]; }; then
    err "卸载安全检查失败：状态目录或所有权清单异常"; return 1
  fi
  local a failed=0 tables rel
  a=$(ask "确认卸载? 将停止服务并删除核心与全部节点/中转配置 (y/N): " "n") || return 1
  [ "$a" = "y" ] || { say "已取消"; return; }
  if [ -z "$ROOT" ]; then
    if owned_has 'etc/systemd/system/sing-box.service'; then
      if [ ! -f "$UNIT" ] || [ -L "$UNIT" ] || ! grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then
        err "服务单元不再匹配 SBM 标记，已中止卸载"; return 1
      fi
    fi
    if owned_has 'etc/systemd/system/sbm-nft.service'; then
      if [ ! -f /etc/systemd/system/sbm-nft.service ] || [ -L /etc/systemd/system/sbm-nft.service ] || ! grep -Fq 'Description=sbm nftables port forwarding' /etc/systemd/system/sbm-nft.service; then
        err "nft 服务单元不再匹配 SBM 标记，已中止卸载"; return 1
      fi
    fi
  fi
  uninstall_firewall || return 1
  if [ -z "$ROOT" ]; then
    if owned_has 'etc/systemd/system/sing-box.service'; then
      if [ -f "$UNIT" ] && [ ! -L "$UNIT" ] && grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then
        systemctl stop sing-box 2>/dev/null || { err "停止 sing-box 失败，已中止卸载"; return 1; }
        systemctl disable sing-box 2>/dev/null || { err "取消 sing-box 自启失败，已中止卸载"; return 1; }
      else err "sing-box.service 已不再匹配 SBM 标记，已中止卸载；请先确认服务所有权"; return 1; fi
    fi
    # 只移除 SBM 明确标记创建的精确 crontab 条目
    if owned_has 'etc/sbm/.cron-restart'; then
      has crontab || { err "缺少 crontab，无法清理 SBM 定时重启；已保留状态并中止卸载"; return 1; }
      local cron_table cron_remaining
      cron_table=$(cron_read) || return 1
      if grep -Fxq '0 4 * * * /usr/bin/systemctl restart sing-box' <<<"$cron_table"; then
        cron_remaining=$(printf '%s\n' "$cron_table" | awk '$0 != "0 4 * * * /usr/bin/systemctl restart sing-box"') || { err "无法准备定时任务清理，已保留原任务与状态"; return 1; }
        { if [ -n "$cron_remaining" ]; then printf '%s\n' "$cron_remaining"; fi; } | LC_ALL=C crontab - 2>/dev/null || { err "无法清理 SBM 定时重启条目，已保留状态并中止卸载"; return 1; }
      fi
    fi
    # 仅清理所有权清单记录的 nft 表/服务
    if owned_has 'etc/sbm/sbm.nft'; then
      tables=$(nft list tables 2>/dev/null) || { err "无法查询 nft 表，已保留状态并中止卸载"; return 1; }
      if grep -Fxq 'table ip sbm_fwd' <<<"$tables"; then
        nft delete table ip sbm_fwd 2>/dev/null || { err "无法删除 SBM 的 nft 表，已保留状态并中止卸载"; return 1; }
      fi
    fi
    if owned_has 'etc/systemd/system/sbm-nft.service'; then
      if [ -f /etc/systemd/system/sbm-nft.service ] && [ ! -L /etc/systemd/system/sbm-nft.service ] && grep -Fq 'Description=sbm nftables port forwarding' /etc/systemd/system/sbm-nft.service; then
        systemctl disable sbm-nft >/dev/null 2>&1 || { err "无法取消 nft 服务自启，已保留状态并中止卸载"; return 1; }
      else warn "sbm-nft.service 已不再匹配 SBM 标记；保留该服务且不禁用它"; fi
    fi
    local snell_unit snell_tag
    for snell_unit in /etc/systemd/system/sbm-snell-*.service; do
      [ -e "$snell_unit" ] || continue
      if [ -f "$snell_unit" ] && [ ! -L "$snell_unit" ] && grep -Fq '(managed by sbm)' "$snell_unit"; then
        snell_tag="${snell_unit##*/}"; snell_tag="${snell_tag%.service}"
        systemctl stop "$snell_tag" >/dev/null 2>&1 || { err "停止 $snell_tag 失败，已中止卸载"; return 1; }
        systemctl disable "$snell_tag" >/dev/null 2>&1 || { err "取消 $snell_tag 自启失败，已中止卸载"; return 1; }
      fi
    done
    systemctl daemon-reload
  fi
  if [ -f "$OWNED" ]; then
    while IFS= read -r rel; do
      if ! case "$rel" in
        etc/sbm/nodes.json) rm -f "$NODES" ;;
        etc/sbm/relay.json) rm -f "$RELAY" ;;
        etc/sbm/meta.json) rm -f "$META" ;;
        etc/sbm/.check.log|etc/sbm/.config.prev.json|etc/sbm/.cron-restart|etc/sbm/fw.list|etc/sbm/fwroute.list|etc/sbm/sbm.nft) rm -f -- "$ROOT/$rel" ;;
        etc/sbm/.route.json|etc/sbm/nodes.json.bak|etc/sbm/relay.json.bak|etc/sbm/meta.json.bak) rm -f -- "$ROOT/$rel" ;;
        etc/sbm/) rmdir "$ETC" 2>/dev/null || true ;;
        etc/sing-box/) rmdir "$CERTDIR" "$SB_ETC" 2>/dev/null || true ;;
        etc/sing-box/certs/) rmdir "$CERTDIR" 2>/dev/null || true ;;
        etc/sing-box/config.json) rm -f "$CONF" ;;
        etc/sing-box/clash.yaml) rm -f "$SB_ETC/clash.yaml" ;;
        etc/sing-box/certs/*)
          [[ "$rel" =~ ^etc/sing-box/certs/[A-Za-z0-9_.-]+\.(crt|key)$ ]] && rm -f -- "$ROOT/$rel" ;;
        usr/local/bin/sing-box) rm -f "$SB_BIN" ;;
        usr/local/bin/snell-server-v4.1.1|usr/local/bin/snell-server-v5.0.1|usr/local/bin/snell-server-v6.0.0) rm -f -- "$ROOT/$rel" ;;
        etc/sbm/snell/) rmdir "$SNELL_ETC" 2>/dev/null || true ;;
        etc/sbm/snell/*.conf)
          [[ "$rel" =~ ^etc/sbm/snell/[A-Za-z0-9_.-]+\.conf$ ]] && [ -f "$ROOT/$rel" ] && grep -Fq '# managed by sbm' "$ROOT/$rel" && rm -f -- "$ROOT/$rel" ;;
        etc/systemd/system/sbm-snell-*.service)
          if [[ "$rel" =~ ^etc/systemd/system/sbm-snell-[A-Za-z0-9_.-]+\.service$ ]] && [ -f "$ROOT/$rel" ] && [ ! -L "$ROOT/$rel" ] && grep -Fq '(managed by sbm)' "$ROOT/$rel"; then rm -f -- "$ROOT/$rel"
          else warn "保留未匹配 SBM 标记的 $rel"; fi ;;
        usr/local/bin/sbm) rm -f "$SB_LINK" ;;
        etc/systemd/system/sing-box.service)
          if [ -f "$UNIT" ] && [ ! -L "$UNIT" ] && grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then rm -f "$UNIT"
          else warn "保留未匹配 SBM 标记的 sing-box.service"; fi ;;
        etc/systemd/system/sbm-nft.service)
          if [ -z "$ROOT" ] && [ -f /etc/systemd/system/sbm-nft.service ] && [ ! -L /etc/systemd/system/sbm-nft.service ] && grep -Fq 'Description=sbm nftables port forwarding' /etc/systemd/system/sbm-nft.service; then rm -f /etc/systemd/system/sbm-nft.service
          else warn "保留未匹配 SBM 标记的 sbm-nft.service"; fi ;;
        etc/sysctl.d/99-sbm-fwd.conf)
          if [ -z "$ROOT" ] && [ -f /etc/sysctl.d/99-sbm-fwd.conf ] && [ ! -L /etc/sysctl.d/99-sbm-fwd.conf ] && grep -Fq '# Managed by sbm; do not edit while nft forwarding is enabled.' /etc/sysctl.d/99-sbm-fwd.conf; then rm -f /etc/sysctl.d/99-sbm-fwd.conf
          else warn "保留未匹配 SBM 标记的 sysctl 文件"; fi ;;
        *) err "不识别的所有权记录，拒绝据此删除文件: $rel"; false ;;
      esac; then
        err "文件清理失败，保留所有权记录供重试: $rel"; failed=1
      else
        unrecord_owned "$rel" || { err "清理完成但所有权记录更新失败: $rel"; failed=1; }
      fi
    done < "$OWNED"
  fi
  [ "$failed" = 0 ] || return 1
  if [ -z "$ROOT" ] && ! systemctl daemon-reload >/dev/null 2>&1; then
    err "卸载文件已清理，但 systemd 刷新失败；保留清单供重试"; return 1
  fi
  rm -f "$OWNED" || { err "无法清理所有权记录，卸载未完成"; return 1; }
  rmdir "$CERTDIR" "$SB_ETC" "$ETC" 2>/dev/null || warn "保留了目录中非 sbm 创建的其他文件"
  ok "已卸载；仅移除了所有权清单记录的 sbm 文件，其他文件/目录均保留"
}

# ---------- 配置重建 ----------
dns_block() {
  case "$(jq -r '.dns' "$META")" in
    google) echo '{"servers":[{"type":"udp","tag":"dns","server":"8.8.8.8"}],"final":"dns"}' ;;
    ali)    echo '{"servers":[{"type":"udp","tag":"dns","server":"223.5.5.5"}],"final":"dns"}' ;;
    *)      echo '{"servers":[{"type":"udp","tag":"dns","server":"1.1.1.1"}],"final":"dns"}' ;;
  esac
}

# ---------- Snell 官方服务端后端 ----------
# share.backend == "official" 的 Snell 节点不进 sing-box 配置, 由官方
# snell-server 独立进程承载 (v5 同端口 TCP+UDP/QUIC Proxy Mode; v4/v6 仅 TCP)。
# 旧节点无 backend 字段视为 sing-box 后端, 存量不自动迁移。
snell_official_version() { # <4|5|6> -> 官方固定版本号
  case "$1" in 4) echo 4.1.1 ;; 5) echo 5.0.1 ;; 6) echo 6.0.0 ;; *) return 1 ;; esac
}
snell_official_bin() { # <4|5|6>
  local ver; ver=$(snell_official_version "$1") || return 1
  printf '%s/usr/local/bin/snell-server-v%s' "$ROOT" "$ver"
}
snell_official_stag() { # 节点 tag 可含空格, 文件名/unit 名需净化
  printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_'
}
snell_official_nodes() { # 官方后端节点 (nodes+routes), 每行一个 JSON
  jq -cs '
    def official: .share.proto == "snell" and (.share.backend // "sing-box") == "official";
    (.[0].nodes[]?, .[1].routes[]?) | select(official)
    | {tag: .inbound.tag, listen: (.inbound.listen // "::"),
       port: .inbound.listen_port, version: .share.version, psk: .share.psk}' \
    "$NODES" "$RELAY" 2>/dev/null
}
snell_official_ensure_bin() { # <4|5|6>: 确保对应版本官方二进制已装 (沙盒跳过)
  [ -n "$ROOT" ] && return 0
  local major="$1" ver bin rel arch url tmp
  ver=$(snell_official_version "$major") || { err "Snell 官方后端版本无效: $major"; return 1; }
  bin=$(snell_official_bin "$major") || return 1
  rel="usr/local/bin/snell-server-v$ver"
  if [ -x "$bin" ]; then
    owned_has "$rel" && return 0
    err "发现未登记的 snell-server 二进制, 拒绝覆盖: $bin"; return 1
  fi
  [ ! -e "$bin" ] && [ ! -L "$bin" ] || { err "snell-server 目标不是普通文件, 拒绝覆盖: $bin"; return 1; }
  case "$(uname -m)" in
    x86_64) arch=amd64 ;; aarch64) arch=aarch64 ;;
    i386|i686) arch=i386 ;; armv7l) arch=armv7l ;;
    *) err "不支持的架构: $(uname -m)"; return 1 ;;
  esac
  if [ "$major" = 6 ] && [ "$arch" = armv7l ]; then
    err "官方 snell-server v6 无 armv7l 构建, 请改用 v5 或 sing-box 后端"; return 1
  fi
  has curl || { err "缺少 curl, 无法下载官方 snell-server"; return 1; }
  url="https://dl.nssurge.com/snell/snell-server-v${ver}-linux-${arch}.zip"
  tmp=$(mktemp -d) || { err "无法创建下载临时目录"; return 1; }
  say "下载官方 snell-server v${ver} (${arch}) ..."
  if ! curl --proto '=https' -fL --max-time 300 -o "$tmp/snell.zip" "$url"; then
    err "官方 snell-server 下载失败: $url"; rm -rf "$tmp"; return 1
  fi
  # 只解压包内名为 snell-server 的单个文件, 拒绝路径穿越成员
  if has python3; then
    python3 - "$tmp/snell.zip" "$tmp/snell-server" <<'PY' || { err "官方 snell-server 解压失败"; rm -rf "$tmp"; return 1; }
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = [n for n in z.namelist() if not n.endswith('/')]
assert names == ['snell-server'], names
open(sys.argv[2], 'wb').write(z.read('snell-server'))
PY
  elif has unzip; then
    unzip -p "$tmp/snell.zip" snell-server > "$tmp/snell-server" || { err "官方 snell-server 解压失败"; rm -rf "$tmp"; return 1; }
  else
    err "缺少 python3/unzip, 无法解压官方 snell-server"; rm -rf "$tmp"; return 1
  fi
  [ -s "$tmp/snell-server" ] || { err "官方 snell-server 解压结果为空"; rm -rf "$tmp"; return 1; }
  [ -d "${bin%/*}" ] || install -d -m 755 "${bin%/*}" || { rm -rf "$tmp"; err "无法创建二进制安装目录"; return 1; }
  record_owned "$rel" || { rm -rf "$tmp"; return 1; }
  local insttmp
  insttmp=$(mktemp "${bin}.XXXXXX") || { rm -rf "$tmp"; return 1; }
  if install -m 755 "$tmp/snell-server" "$insttmp" && mv -f "$insttmp" "$bin"; then
    rm -rf "$tmp"; ok "官方 snell-server v${ver} 已安装: $bin"; return 0
  fi
  rm -f "$insttmp"; rm -rf "$tmp"; err "官方 snell-server 安装失败"; return 1
}
snell_official_sync() {
  # 与状态文件对齐官方 Snell 服务: 写 conf/unit、清理残留、(实机)启停验证。
  # 沙盒模式只写文件, 不下载、不调用 systemctl。
  local rows row tag stag listen port version psk bin conf unit addr desired=" " f base utag
  rows=$(snell_official_nodes) || { err "无法读取 Snell 官方后端节点状态"; return 1; }
  # 官方服务端是直出进程, 不能承载中转入口 (无 outbound 路由能力)
  if jq -e 'any(.routes[]?; .share.proto == "snell" and (.share.backend // "sing-box") == "official")' "$RELAY" >/dev/null 2>&1; then
    err "Snell 官方后端不能作中转入口 (直出进程无法路由到落地 outbound); 请改用 sing-box 后端或删除该中转"
    return 1
  fi
  [ ! -L "$SNELL_ETC" ] || { err "Snell 配置目录是符号链接, 拒绝访问: $SNELL_ETC"; return 1; }
  [ -d "$SNELL_ETC" ] || mark_owned_if_new 'etc/sbm/snell/' "$SNELL_ETC" || return 1
  install -d -m 700 "$SNELL_ETC" || return 1
  [ -d "$ROOT/etc/systemd/system" ] || install -d -m 755 "$ROOT/etc/systemd/system" || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    tag=$(jq -r .tag <<<"$row"); listen=$(jq -r .listen <<<"$row")
    port=$(jq -r .port <<<"$row"); version=$(jq -r .version <<<"$row")
    psk=$(jq -r .psk <<<"$row")
    [[ "$tag" =~ ^[A-Za-z0-9_.\ -]{1,80}$ && "$tag" != *..* ]] || { err "Snell 官方节点标识不合法: $tag"; return 1; }
    stag=$(snell_official_stag "$tag")
    valid_port "$port" || { err "Snell 官方节点端口不合法: $tag"; return 1; }
    case "$version" in 4|5|6) ;; *) err "Snell 官方节点版本不合法: $tag v$version"; return 1 ;; esac
    [[ -n "$psk" && "$psk" != *[[:cntrl:]]* ]] || { err "Snell 官方节点 PSK 无效: $tag"; return 1; }
    if [ "$version" = 6 ] && [ "${#psk}" -lt 12 ]; then
      err "Snell v6 PSK 至少 12 字符: $tag"; return 1
    fi
    desired+="$stag "
    snell_official_ensure_bin "$version" || return 1
    bin=$(snell_official_bin "$version") || return 1
    case "$listen" in
      '::'|'') addr="0.0.0.0" ;;
      *:*) addr="[$listen]" ;;
      *) valid_ipv4 "$listen" || { err "Snell 官方节点监听地址不合法: $tag $listen"; return 1; }; addr="$listen" ;;
    esac
    conf="$SNELL_ETC/$stag.conf"; unit="$ROOT/etc/systemd/system/sbm-snell-$stag.service"
    [ ! -L "$conf" ] && { [ ! -e "$conf" ] || [ -f "$conf" ]; } || { err "Snell 配置目标异常, 拒绝覆盖: $conf"; return 1; }
    if [ -e "$conf" ] && ! grep -Fq '# managed by sbm' "$conf"; then
      err "发现非 sbm 管理的 Snell 配置, 拒绝覆盖: $conf"; return 1
    fi
    record_owned "etc/sbm/snell/$stag.conf" || return 1
    { printf '%s\n' '# managed by sbm; do not edit'
      printf '%s\n' '[snell-server]'
      printf 'listen = %s:%s\n' "$addr" "$port"
      printf 'psk = %s\n' "$psk"
      printf '%s\n' 'obfs = off' 'ipv6 = true'
      [ "$version" != 6 ] || printf '%s\n' 'mode = default'
    } | atomic_write "$conf" || { err "Snell 配置写入失败: $conf"; return 1; }
    [ ! -L "$unit" ] && { [ ! -e "$unit" ] || [ -f "$unit" ]; } || { err "Snell 服务单元目标异常, 拒绝覆盖: $unit"; return 1; }
    if [ -e "$unit" ] && ! grep -Fq '(managed by sbm)' "$unit"; then
      err "发现非 sbm 管理的服务单元, 拒绝覆盖: $unit"; return 1
    fi
    record_owned "etc/systemd/system/sbm-snell-$stag.service" || return 1
    { printf '%s\n' '[Unit]'
      printf 'Description=Snell server %s (managed by sbm)\n' "$tag"
      printf '%s\n' 'After=network.target nss-lookup.target' '' '[Service]' 'User=root'
      printf 'ExecStart=%s -c %s\n' "$bin" "$conf"
      printf '%s\n' 'Restart=on-failure' 'RestartSec=3' 'LimitNOFILE=1048576' '' '[Install]' 'WantedBy=multi-user.target'
    } | atomic_write "$unit" || { err "Snell 服务单元写入失败: $unit"; return 1; }
  done <<<"$rows"
  # 清理残留: 只动带 managed by sbm 标记的 unit/conf
  for f in "$ROOT"/etc/systemd/system/sbm-snell-*.service; do
    [ -e "$f" ] || continue
    base="${f##*/}"; utag="${base#sbm-snell-}"; utag="${utag%.service}"
    case "$desired" in *" $utag "*) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] && grep -Fq '(managed by sbm)' "$f" || { warn "保留未匹配 sbm 标记的服务单元: $f"; continue; }
    if [ -z "$ROOT" ]; then
      systemctl stop "sbm-snell-$utag" >/dev/null 2>&1 || true
      systemctl disable "sbm-snell-$utag" >/dev/null 2>&1 || true
    fi
    rm -f -- "$f" || { err "残留 Snell 服务单元清理失败: $f"; return 1; }
    unrecord_owned "etc/systemd/system/sbm-snell-$utag.service" || return 1
  done
  for f in "$SNELL_ETC"/*.conf; do
    [ -e "$f" ] || continue
    base="${f##*/}"; utag="${base%.conf}"
    case "$desired" in *" $utag "*) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] && grep -Fq '# managed by sbm' "$f" || { warn "保留未匹配 sbm 标记的 Snell 配置: $f"; continue; }
    rm -f -- "$f" || { err "残留 Snell 配置清理失败: $f"; return 1; }
    unrecord_owned "etc/sbm/snell/$utag.conf" || return 1
  done
  [ -n "$ROOT" ] && return 0
  systemctl daemon-reload || { err "systemd daemon-reload 失败"; return 1; }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    tag=$(jq -r .tag <<<"$row"); port=$(jq -r .port <<<"$row"); version=$(jq -r .version <<<"$row")
    stag=$(snell_official_stag "$tag")
    systemctl enable "sbm-snell-$stag" >/dev/null 2>&1 || { err "Snell 服务自启设置失败: sbm-snell-$stag"; return 1; }
    if ! systemctl restart "sbm-snell-$stag" || { sleep 1; ! systemctl is-active --quiet "sbm-snell-$stag"; }; then
      err "Snell 官方服务未能正常运行: sbm-snell-$stag (journalctl -u sbm-snell-$stag)"; return 1
    fi
    verify_port_listen "$port" tcp || { err "Snell 官方服务未监听 TCP $port: $tag"; return 1; }
    if [ "$version" = 5 ]; then
      verify_port_listen "$port" udp || { err "Snell v5 官方服务未监听 UDP $port (QUIC): $tag"; return 1; }
    fi
  done <<<"$rows"
  return 0
}
verify_port_listen() { # <port> <tcp|udp>
  local port="$1" proto="$2" ss_args
  has ss || { err "缺少 ss，无法确认端口监听状态"; return 1; }
  case "$proto" in tcp) ss_args=(-H -lnt);; udp) ss_args=(-H -lnu);; *) return 1;; esac
  ss "${ss_args[@]}" 2>/dev/null | awk -v suffix=":$port" \
    '(substr($4, length($4)-length(suffix)+1) == suffix || substr($5, length($5)-length(suffix)+1) == suffix) {found=1} END {exit !found}'
}

rebuild_config() {
  init_state || return 1
  # WBS 规则缺失会让回环入口落到默认直连，不能把它当普通节点静默重建。
  if ! jq -se '
    all((.[0].nodes[]?, .[1].routes[]?);
      if .share.proto == "vless-reality-wbs" then
        . as $node | .inbound_extra[0] as $gate
        | (.inbound_extra | length) == 1
        and $gate.type == "direct" and $gate.listen == "127.0.0.1" and $gate.network == "tcp"
        and ($gate.tag | type == "string" and length > 0) and $gate.tag != .inbound.tag
        and ($gate.listen_port | type == "number" and floor == . and . >= 1 and . <= 65535)
        and $gate.listen_port != .inbound.listen_port
        and ($gate | has("override_address") or has("override_port") | not)
        and .inbound.tls.reality.handshake == {server:"127.0.0.1",server_port:$gate.listen_port}
        and (.share.sni | type == "string" and length > 0)
        and .inbound.tls.server_name == .share.sni
        and .route_rules == [
          {inbound:[$gate.tag],action:"sniff",sniffer:["tls"],timeout:"2s"},
          {inbound:[$gate.tag],protocol:["tls"],domain:[$node.share.sni],action:"route",outbound:"direct",
           override_address:$node.share.sni,override_port:443},
          {inbound:[$gate.tag],action:"reject"}
        ]
      else true end)' "$NODES" "$RELAY" >/dev/null; then
    err "WBS 状态不完整或保护规则被修改，拒绝重建；请恢复该节点状态或删除后重建"
    return 1
  fi
  local tmp
  [ ! -L "$CONF" ] || { err "sing-box 配置是符号链接，拒绝替换"; return 1; }
  [ ! -e "$CONF" ] || [ -f "$CONF" ] || { err "sing-box 配置目标不是普通文件，拒绝替换"; return 1; }
  [ ! -L "$ETC/.check.log" ] || { err "sing-box 检查日志是符号链接，拒绝写入"; return 1; }
  [ ! -L "$ETC/.config.prev.json" ] || { err "sing-box 配置备份是符号链接，拒绝写入"; return 1; }
  tmp=$(mktemp "$SB_ETC/.config.json.XXXXXX") || { err "无法创建配置临时文件"; return 1; }
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  jq -n \
    --slurpfile nodes "$NODES" --slurpfile relay "$RELAY" \
    --arg engine "$(jq -r '.fw_engine // "sing-box"' "$META")" \
    --argjson dns "$(dns_block)" '
    ($nodes[0].nodes) as $n
    | ($relay[0].routes) as $r
    | ($relay[0].forwards) as $f
    | {
        log: {level: "info", timestamp: true},
        dns: $dns,
        inbounds: (
          [ $n[] | select(.share.proto != "snell" or (.share.backend // "sing-box") != "official")
            | (.inbound, (.inbound_extra // [])[]) ]
          + [ $r[] | select(.share.proto != "snell" or (.share.backend // "sing-box") != "official")
            | (.inbound, (.inbound_extra // [])[]) ]
          + (if $engine == "nft" then [] else [ $f[] | ({type: "direct", tag: .tag, listen: "::", listen_port: .listen_port,
                      override_address: .target_host, override_port: .target_port}
                     + (if .network == "tcp" or .network == "udp" then {network: .network} else {} end)) ] end)
        ),
        outbounds: (
          [ {type: "direct", tag: "direct", domain_resolver: {server: "dns", strategy: "prefer_ipv4"}}, {type: "block", tag: "block"} ]
          + [ $r[] | .outbound ]
        ),
        route: {
          rules: ([ ($n + $r)[]
              | select(.share.proto != "snell" or (.share.backend // "sing-box") != "official")
              | (.route_rules // [])[] ]
            + [ $r[] | {inbound: [(.inbound.detour // .inbound.tag)], action: "route", outbound: .outbound.tag} ]),
          final: "direct"
        }
      }' > "$tmp" || { err "配置生成失败"; rm -f "$tmp"; return 1; }
  [ -x "$SB_BIN" ] || { err "sing-box 核心不可执行，拒绝应用未经核心校验的配置"; rm -f "$tmp"; return 1; }
  if [ -e "$ETC/.check.log" ] && ! owned_has 'etc/sbm/.check.log'; then
    err "发现未登记的 sing-box 检查日志，拒绝覆盖: $ETC/.check.log"; rm -f "$tmp"; return 1
  fi
  record_owned 'etc/sbm/.check.log' || { rm -f "$tmp"; return 1; }
  : > "$ETC/.check.log" && chmod 600 "$ETC/.check.log" || { rm -f "$tmp"; err "无法保护 sing-box 检查日志"; return 1; }
  if ! "$SB_BIN" check -c "$tmp" 2>"$ETC/.check.log"; then
    err "sing-box 配置校验未通过, 未应用. 详情: $ETC/.check.log"; sed 's/^/    /' "$ETC/.check.log" >&2; rm -f "$tmp"; return 1
  fi
  if [ -f "$CONF" ]; then
    if ! owned_has 'etc/sing-box/config.json'; then
      if [ -f "$UNIT" ] && grep -Fq 'Description=sing-box service (managed by sbm)' "$UNIT"; then
        record_owned 'etc/sing-box/config.json' || { rm -f "$tmp"; return 1; }
      else
        rm -f "$tmp"; err "发现未登记的 sing-box 配置，拒绝覆盖: $CONF"; return 1
      fi
    fi
    if [ -e "$ETC/.config.prev.json" ] && [ ! -f "$ETC/.config.prev.json" ]; then
      rm -f "$tmp"; err "旧配置备份不是普通文件，拒绝覆盖"; return 1
    fi
    if [ -e "$ETC/.config.prev.json" ] && ! owned_has 'etc/sbm/.config.prev.json'; then
      rm -f "$tmp"; err "发现未登记的旧配置备份，拒绝覆盖: $ETC/.config.prev.json"; return 1
    fi
    record_owned 'etc/sbm/.config.prev.json' || { rm -f "$tmp"; return 1; }
    cp -p "$CONF" "$ETC/.config.prev.json" && chmod 600 "$ETC/.config.prev.json" || { rm -f "$tmp"; err "无法备份旧配置，未应用新配置"; return 1; }
  fi
  mark_owned_if_new 'etc/sing-box/config.json' "$CONF" || { rm -f "$tmp"; return 1; }
  if ! mv "$tmp" "$CONF" || ! chmod 600 "$CONF"; then
    if [ -f "$ETC/.config.prev.json" ]; then cp "$ETC/.config.prev.json" "$CONF" && chmod 600 "$CONF" || err "严重：配置文件替换失败且旧配置恢复失败"
    else rm -f "$CONF"; fi
    rm -f "$tmp"; err "配置文件原子替换失败，未报告应用成功"; return 1
  fi
  ok "配置文件已通过 sing-box 检查；继续验证服务状态和端口监听"
  if [ -z "$ROOT" ]; then
    if ! systemctl restart sing-box || { sleep 1; ! systemctl is-active --quiet sing-box; }; then
      err "服务重启后未能正常运行, 正在恢复上一份配置"
      if [ -f "$ETC/.config.prev.json" ]; then
        cp "$ETC/.config.prev.json" "$CONF"
        systemctl restart sing-box >/dev/null 2>&1 || true
      else
        rm -f "$CONF"; systemctl stop sing-box >/dev/null 2>&1 || true
      fi
      return 1
    fi
    ok "服务已重启并正常运行"
    if ! snell_official_sync; then
      err "Snell 官方服务未能确认应用；本次配置不报告成功，正在恢复旧配置"
      if [ -f "$ETC/.config.prev.json" ]; then
        cp "$ETC/.config.prev.json" "$CONF"; chmod 600 "$CONF"
        [ -z "$ROOT" ] && systemctl restart sing-box >/dev/null 2>&1 || true
      else
        rm -f "$CONF"
        [ -z "$ROOT" ] && systemctl stop sing-box >/dev/null 2>&1 || true
      fi
      return 1
    fi
    if ! verify_listeners; then
      err "服务未监听配置中要求的全部端口；正在恢复上一份配置"
      if [ -f "$ETC/.config.prev.json" ]; then cp "$ETC/.config.prev.json" "$CONF"; systemctl restart sing-box >/dev/null 2>&1 || true
      else rm -f "$CONF"; systemctl stop sing-box >/dev/null 2>&1 || true; fi
      return 1
    fi
  else
    warn "沙盒模式：配置通过核心校验，但未启动服务或验证实际监听端口"
    snell_official_sync || return 1
  fi
  if ! network_sync; then
    err "防火墙/转发规则未能确认应用；本次配置不报告成功，正在恢复旧配置"
    if [ -f "$ETC/.config.prev.json" ]; then
      cp "$ETC/.config.prev.json" "$CONF"; chmod 600 "$CONF"
      [ -z "$ROOT" ] && systemctl restart sing-box >/dev/null 2>&1 || true
    else
      rm -f "$CONF"
      [ -z "$ROOT" ] && systemctl stop sing-box >/dev/null 2>&1 || true
    fi
    return 1
  fi
}

verify_listeners() {
  [ -z "$ROOT" ] || return 0
  has ss || { err "缺少 ss，无法确认端口监听状态"; return 1; }
  local spec port proto ss_args
  while IFS=/ read -r port proto; do
    [ -n "$port" ] || continue
    case "$proto" in tcp) ss_args=(-H -lnt);; udp) ss_args=(-H -lnu);; *) err "内部端口协议无效: $proto"; return 1;; esac
    if ! ss "${ss_args[@]}" 2>/dev/null | awk -v suffix=":$port" '(substr($4, length($4)-length(suffix)+1) == suffix || substr($5, length($5)-length(suffix)+1) == suffix) {found=1} END {exit !found}'; then
      err "$proto 端口 $port 未出现在系统监听列表中"; return 1
    fi
  done < <({ jq -r '
    .inbounds[]? | .listen_port as $p |
    if .type == "hysteria2" or .type == "tuic" then "\($p)/udp"
    elif .type == "shadowsocks" then "\($p)/tcp", "\($p)/udp"
    elif .type == "direct" then (if .network == "tcp" then "\($p)/tcp" elif .network == "udp" then "\($p)/udp" else "\($p)/tcp", "\($p)/udp" end)
    else "\($p)/tcp" end' "$CONF" 2>/dev/null
    snell_official_nodes | jq -r '"\(.port)/tcp", (select(.version == 5) | "\(.port)/udp")'
  } | sort -u)
}


# ---------- 防火墙联动 (UFW) ----------
fw_active() { # 0=启用，1=未启用/沙盒，2=查询失败
  [ -z "$ROOT" ] && has ufw || return 1
  local status
  status=$(LC_ALL=C ufw status 2>/dev/null) || { err "无法查询 UFW 状态"; return 2; }
  case "$status" in 'Status: active'*) return 0;; 'Status: inactive'*) return 1;; *) err "无法识别 UFW 状态"; return 2;; esac
}
fw_desired() {
  { jq -r '
    def proto_of:
      if .type == "hysteria2" or .type == "tuic" then "udp"
      elif .type == "shadowsocks" then "both"
      elif .type == "direct" then (if .network == "tcp" then "tcp" elif .network == "udp" then "udp" else "both" end)
      else "tcp" end;
    .inbounds[] | select(.listen != "127.0.0.1") | .listen_port as $p | proto_of as $pr
    | if $pr == "both" then "\($p)/tcp", "\($p)/udp" else "\($p)/\($pr)" end
  ' "$CONF" 2>/dev/null
    # 官方 Snell 不在 sing-box 配置里, 从状态文件合并 (v5 含 QUIC UDP)
    snell_official_nodes | jq -r 'select(.listen != "127.0.0.1")
      | "\(.port)/tcp", (select(.version == 5) | "\(.port)/udp")'
  } | sort -u
}
fw_exists() { # <port/proto> : ufw 中是否确有这条放行 (v4/v6 任一即可)
  local status
  status=$(LC_ALL=C ufw status 2>/dev/null) || return 2
  awk -v rule="$1" '
    {sub(/[[:space:]]+#.*$/, "")}
    $1 == rule && (($2 == "ALLOW" && $3 == "Anywhere" && NF == 3) ||
      ($2 == "(v6)" && $3 == "ALLOW" && $4 == "Anywhere" && $5 == "(v6)" && NF == 5)) {found=1}
    END {exit !found}' <<<"$status"
}

fw_route_exists() { # <IPv4> <port> <proto> : 精确的、来源不受限的转发放行
  local status
  status=$(LC_ALL=C ufw status 2>/dev/null) || return 2
  awk -v h="$1" -v pp="$2/$3" '{sub(/[[:space:]]+#.*$/, "")} $1 == h && $2 == pp && $3 == "ALLOW" && $4 == "FWD" && $5 == "Anywhere" && NF == 5 {found=1} END {exit !found}' <<<"$status"
}

canonical_ipv4() {
  valid_ipv4 "${1:-}" || return 1
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  printf '%d.%d.%d.%d\n' "$((10#$a))" "$((10#$b))" "$((10#$c))" "$((10#$d))"
}

fw_normalize() { # <input|route>，从 stdin 读取；旧 both 记录展开后再比较
  local kind="$1" rule host port proto out=""
  while IFS= read -r rule || [ -n "$rule" ]; do
    [ -n "$rule" ] || continue
    if [ "$kind" = input ]; then
      [[ "$rule" =~ ^([0-9]{1,5})/(tcp|udp)$ ]] || return 1
      port="${BASH_REMATCH[1]}"; proto="${BASH_REMATCH[2]}"
      valid_port "$port" || return 1
      out+="$((10#$port))/$proto"$'\n'
    elif [ "$kind" = route ]; then
      [[ "$rule" =~ ^route\ ([0-9.]+)\ ([0-9]{1,5})\ (tcp|udp|both)$ ]] || return 1
      host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"; proto="${BASH_REMATCH[3]}"
      host=$(canonical_ipv4 "$host") && valid_port "$port" || return 1
      if [ "$proto" = both ]; then
        out+="route $host $((10#$port)) tcp"$'\n'; out+="route $host $((10#$port)) udp"$'\n'
      else out+="route $host $((10#$port)) $proto"$'\n'; fi
    else return 1; fi
  done
  printf '%s' "$out" | LC_ALL=C sort -u
}

fw_tracking() {
  local kind="$1" rel list
  case "$kind" in input) rel='etc/sbm/fw.list';; route) rel='etc/sbm/fwroute.list';; *) return 1;; esac
  list="$ETC/${rel##*/}"
  if [ -L "$list" ] || { [ -e "$list" ] && [ ! -f "$list" ]; }; then err "UFW 追踪目标不是普通文件: $list"; return 1; fi
  [ -e "$list" ] || return 0
  owned_has "$rel" || { err "发现未登记的 UFW 规则追踪文件，拒绝修改: $list"; return 1; }
  fw_normalize "$kind" < "$list" || { err "UFW 规则追踪文件格式无效: $list"; return 1; }
}

fw_rule_exists() {
  local kind="$1" rule="$2" host port proto
  if [ "$kind" = input ]; then fw_exists "$rule"
  else read -r _ host port proto <<<"$rule"; fw_route_exists "$host" "$port" "$proto"; fi
}

fw_rule_change() {
  local kind="$1" action="$2" rule="$3" host port proto
  if [ "$kind" = input ]; then
    if [ "$action" = add ]; then ufw allow "$rule"; else ufw delete allow "$rule"; fi
  else
    read -r _ host port proto <<<"$rule"
    if [ "$action" = add ]; then ufw route allow to "$host" port "$port" proto "$proto"
    else ufw route delete allow to "$host" port "$port" proto "$proto"; fi
  fi
}

fw_managed_snapshot() { # 只快照操作前实际存在、且已受管的规则
  local kind="$1" tracked rule rc out=""
  tracked=$(fw_tracking "$kind") || return 1
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    if fw_rule_exists "$kind" "$rule"; then out+="$rule"$'\n'
    else rc=$?; [ "$rc" = 1 ] || { err "无法快照 UFW 规则"; return 1; }; fi
  done <<<"$tracked"
  printf '%s' "$out"
}

fw_apply_rules() { # <input|route> <期望规则>；既有非受管放行只借用，不接管
  local kind="$1" want tracked candidates retained="" list rel rule rc failed=0
  want=$(fw_normalize "$kind" <<<"$2") || { err "UFW 期望规则格式无效"; return 1; }
  tracked=$(fw_tracking "$kind") || return 1
  case "$kind" in input) rel='etc/sbm/fw.list';; route) rel='etc/sbm/fwroute.list';; *) return 1;; esac
  list="$ETC/${rel##*/}"; candidates="$tracked"
  mark_owned_if_new "$rel" "$list" || return 1
  printf '%s' "$tracked" | atomic_write "$list" || return 1
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    if fw_rule_exists "$kind" "$rule"; then continue
    else rc=$?; [ "$rc" = 1 ] || { err "无法查询 UFW 规则: $rule"; failed=1; continue; }; fi
    candidates=$(printf '%s\n%s\n' "$candidates" "$rule" | fw_normalize "$kind") || return 1
    # 先持久化新增候选；即使命令中断，也不会遗失本次创建规则的所有权。
    printf '%s\n' "$candidates" | atomic_write "$list" || return 1
    if fw_rule_change "$kind" add "$rule" >/dev/null 2>&1; then say "  防火墙放行: $rule"
    else err "UFW 未能放行: $rule"; failed=1; fi
  done <<<"$want"
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    grep -Fxq -- "$rule" <<<"$want" && continue
    if fw_rule_exists "$kind" "$rule"; then
      if fw_rule_change "$kind" delete "$rule" >/dev/null 2>&1; then say "  防火墙回收: $rule"
      else err "UFW 未能删除受管规则: $rule"; failed=1; fi
    else rc=$?; [ "$rc" = 1 ] || { err "无法查询待删除的 UFW 规则: $rule"; failed=1; }; fi
  done <<<"$tracked"
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    if fw_rule_exists "$kind" "$rule"; then
      retained+="$rule"$'\n'
      grep -Fxq -- "$rule" <<<"$want" || { err "UFW 删除核验失败: $rule"; failed=1; }
    else
      rc=$?
      if [ "$rc" != 1 ]; then retained+="$rule"$'\n'; err "UFW 核验失败，保留受管记录: $rule"; failed=1; fi
    fi
  done <<<"$candidates"
  printf '%s' "$retained" | atomic_write "$list" || { err "UFW 规则已操作，但追踪记录更新失败"; return 1; }
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    fw_rule_exists "$kind" "$rule" || { err "UFW 放行核验失败: $rule"; failed=1; }
  done <<<"$want"
  [ "$failed" = 0 ]
}

resolve_forward_targets() { # 每次同步共享一个解析计划，不改写用户保存的域名
  local rows row host port network ip addresses candidate plan='[]' cache_key
  local -A resolved=()
  rows=$(jq -c '.forwards[]' "$RELAY") || { err "无法读取转发目标"; return 1; }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    host=$(jq -er '.target_host' <<<"$row") && port=$(jq -er '.target_port' <<<"$row") && network=$(jq -er '.network' <<<"$row") || return 1
    valid_port "$port" || { err "转发目标端口无效"; return 1; }
    case "$network" in tcp|udp|tcp_and_udp) ;; *) err "转发网络类型无效"; return 1;; esac
    if valid_ipv4 "$host"; then ip=$(canonical_ipv4 "$host") || return 1
    elif [[ "$host" == *:* ]]; then err "nft 引擎暂不支持 IPv6 转发目标: $host；规则未应用"; return 1
    else
      valid_domain "$host" || { err "转发目标域名无效"; return 1; }
      cache_key="${host,,}"
      if [ -n "${resolved[$cache_key]:-}" ]; then ip="${resolved[$cache_key]}"
      else
        addresses=$(getent ahostsv4 "$host" 2>/dev/null) || { err "转发目标域名解析失败，规则未应用: $host"; return 1; }
        ip=""
        while read -r candidate _; do
          if valid_ipv4 "$candidate"; then ip=$(canonical_ipv4 "$candidate") || return 1; break; fi
        done <<<"$addresses"
        [ -n "$ip" ] || { err "转发目标没有有效 IPv4 地址，规则未应用: $host"; return 1; }
        resolved[$cache_key]="$ip"
      fi
    fi
    plan=$(jq -cn --argjson plan "$plan" --argjson row "$row" --arg ip "$ip" '$plan + [$row + {target_ip:$ip}]') || return 1
  done <<<"$rows"
  printf '%s\n' "$plan"
}

fw_route_desired() {
  jq -r '.[] | .target_ip as $ip | .target_port as $port
    | (if .network == "udp" then ["udp"] elif .network == "tcp" then ["tcp"] else ["tcp","udp"] end)[]
    | "route \($ip) \($port) \(.)"' <<<"$1" | fw_normalize route
}

fw_sync() { # [INPUT期望] [route期望]；显式空参数表示回收全部受管规则
  local active_rc want route_want engine plan
  if fw_active; then :; else active_rc=$?; [ "$active_rc" = 1 ] && return 0; return 1; fi
  if [ "$#" -gt 0 ]; then want="$1"
  else [ -f "$CONF" ] || return 0; want=$(fw_desired) || return 1; fi
  if [ "$#" -gt 1 ]; then route_want="$2"
  else
    engine=$(jq -er '.fw_engine // "sing-box"' "$META") || return 1
    if [ "$engine" = nft ]; then plan=$(resolve_forward_targets) && route_want=$(fw_route_desired "$plan") || return 1
    else route_want=""; fi
  fi
  fw_apply_rules input "$want" || return 1
  fw_route_sync "$route_want"
}

fw_route_sync() {
  local active_rc want engine plan
  if fw_active; then :; else active_rc=$?; [ "$active_rc" = 1 ] && return 0; return 1; fi
  if [ "$#" -gt 0 ]; then want="$1"
  else
    engine=$(jq -er '.fw_engine // "sing-box"' "$META") || return 1
    if [ "$engine" = nft ]; then plan=$(resolve_forward_targets) && want=$(fw_route_desired "$plan") || return 1
    else want=""; fi
  fi
  fw_apply_rules route "$want"
}

network_sync() {
  local engine plan='[]' want route_want="" old_input="" old_route="" active=0 active_rc
  engine=$(jq -er '.fw_engine // "sing-box"' "$META") || return 1
  if [ "$engine" = nft ]; then plan=$(resolve_forward_targets) && route_want=$(fw_route_desired "$plan") || return 1; fi
  want=$(fw_desired) || return 1
  if fw_active; then
    active=1
    old_input=$(fw_managed_snapshot input) && old_route=$(fw_managed_snapshot route) || return 1
  else active_rc=$?; [ "$active_rc" = 1 ] || return 1; fi
  if fw_sync "$want" "$route_want" && nft_sync "$plan"; then return 0; fi
  # nft_sync 自行恢复旧表；这里仅恢复操作前的 UFW 规则，不读取尚未回滚的 RELAY。
  if [ "$active" = 1 ]; then
    fw_apply_rules input "$old_input" || err "严重：UFW 入站规则回滚失败，请检查 fw.list"
    fw_apply_rules route "$old_route" || err "严重：UFW 转发规则回滚失败，请检查 fwroute.list"
  fi
  return 1
}

# ---------- nftables 转发引擎 ----------
nft_sync() {
  [ -n "$ROOT" ] && return 0
  [ "$(jq -r '.fw_engine // "sing-box"' "$META")" = "nft" ] || return 0
  has nft || { err "已选择 nft 引擎但未安装 nft，无法应用转发规则"; return 1; }
  local f="$ETC/sbm.nft" pre="" post="" row ip plan rows oldfile="" had_table=0 had_file=0 part
  if [ "$#" -gt 0 ]; then plan="$1"; else plan=$(resolve_forward_targets) || return 1; fi
  jq -e 'type == "array"' <<<"$plan" >/dev/null || { err "nft 转发计划格式无效"; return 1; }
  rows=$(jq -c '.[]' <<<"$plan") || return 1
  while read -r row; do
    [ -n "$row" ] || continue
    if ! ip=$(jq -er '.target_ip' <<<"$row") || ! valid_ipv4 "$ip"; then err "nft 转发计划缺少有效 IPv4 目标"; return 1; fi
    jq -e '(.listen_port | type == "number" and floor == . and . >= 1 and . <= 65535)
      and (.target_port | type == "number" and floor == . and . >= 1 and . <= 65535)
      and (.network | IN("tcp","udp","tcp_and_udp"))' <<<"$row" >/dev/null || { err "nft 转发计划中的端口或网络类型无效"; return 1; }
    part=$(jq -r --arg ip "$ip" '(if .network == "udp" then ["udp"] elif .network == "tcp" then ["tcp"] else ["tcp", "udp"] end)[] as $pr | "    \($pr) dport \(.listen_port) dnat to \($ip):\(.target_port)"' <<<"$row") || return 1
    pre+="$part"$'\n'
    part=$(jq -r --arg ip "$ip" '(if .network == "udp" then ["udp"] elif .network == "tcp" then ["tcp"] else ["tcp", "udp"] end)[] as $pr | "    ip daddr \($ip) \($pr) dport \(.target_port) masquerade"' <<<"$row") || return 1
    post+="$part"$'\n'
  done <<<"$rows"
  if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then err "nft 规则文件不是普通文件，拒绝修改"; return 1; fi
  if [ -f "$f" ]; then
    owned_has 'etc/sbm/sbm.nft' || { err "发现未登记的 nft 规则文件，拒绝覆盖: $f"; return 1; }
    had_file=1
    oldfile=$(mktemp "$ETC/.sbm.nft.prev.XXXXXX") || return 1
    cp "$f" "$oldfile" || { rm -f "$oldfile"; return 1; }
  fi
  if nft list table ip sbm_fwd >/dev/null 2>&1; then
    had_table=1
    [ "$had_file" = 1 ] || { err "存在 nft 表 ip sbm_fwd，但缺少 SBM 规则备份；拒绝覆盖未知规则"; return 1; }
  fi
  mark_owned_if_new 'etc/sbm/sbm.nft' "$f" || { rm -f "$oldfile"; return 1; }
  {
    echo "table ip sbm_fwd {"
    echo "  chain prerouting { type nat hook prerouting priority -100; policy accept;"
    [ -n "$pre" ] && printf '%s' "$pre"
    echo "  }"
    echo "  chain postrouting { type nat hook postrouting priority 100; policy accept;"
    [ -n "$post" ] && printf '%s' "$post"
    echo "  }"
    echo "}"
  } | atomic_write "$f" || { rm -f "$oldfile"; err "无法安全写入 nft 规则文件"; return 1; }
  if [ "$had_table" = 1 ]; then
    if ! nft delete table ip sbm_fwd; then
      if [ "$had_file" = 1 ]; then atomic_write "$f" < "$oldfile" || err "旧 nft 文件恢复失败"; else rm -f "$f"; fi
      rm -f "$oldfile"; err "无法安全替换现有 nft 表"; return 1
    fi
  fi
  if [ -n "$pre" ]; then
    if ! nft -f "$f"; then
      err "nftables 规则应用失败，正在恢复上一份规则"
      if [ "$had_table" = 1 ] && [ -s "$oldfile" ]; then
        nft -f "$oldfile" || err "严重：旧 nft 规则恢复失败，请立即检查本机 nftables"
      fi
      if [ "$had_file" = 1 ]; then atomic_write "$f" < "$oldfile" || err "旧 nft 规则文件恢复失败"; else rm -f "$f"; fi
      rm -f "$oldfile"
      return 1
    fi
    ok "nftables 转发规则已应用 (域名目标在每次同步时解析, 解析变更后需重新同步)"
  fi
  rm -f "$oldfile"
}

nft_boot_enable() {
  local unit=/etc/systemd/system/sbm-nft.service
  [ ! -L "$unit" ] || { err "sbm-nft.service 是符号链接，拒绝覆盖"; return 1; }
  if [ -e "$unit" ] && ! grep -Fq 'Description=sbm nftables port forwarding' "$unit"; then
    err "发现非 sbm 管理的 sbm-nft.service，拒绝覆盖"; return 1
  fi
  if [ -e "$unit" ]; then record_owned 'etc/systemd/system/sbm-nft.service' || return 1
  else mark_owned_if_new 'etc/systemd/system/sbm-nft.service' "$unit" || return 1; fi
  cat <<EOF | atomic_write "$unit" || { err "无法安全写入 sbm-nft.service"; return 1; }
[Unit]
Description=sbm nftables port forwarding
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $ETC/sbm.nft
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload || { err "systemd daemon-reload 失败"; return 1; }
  systemctl enable sbm-nft >/dev/null 2>&1 || { err "nft 转发开机恢复设置失败"; return 1; }
}
nft_boot_disable() {
  if owned_has 'etc/systemd/system/sbm-nft.service'; then
    local unit=/etc/systemd/system/sbm-nft.service
    [ -f "$unit" ] && [ ! -L "$unit" ] && grep -Fq 'Description=sbm nftables port forwarding' "$unit" || { err "sbm-nft.service 不匹配 SBM 标记，拒绝禁用或删除"; return 1; }
    systemctl disable sbm-nft >/dev/null 2>&1 || { err "无法禁用 SBM nft 服务"; return 1; }
    rm -f "$unit" || return 1
    systemctl daemon-reload || { err "systemd daemon-reload 失败"; return 1; }
  fi
}

restore_engine_switch() {
  local sysfile="$1" sysbak="$2" syshad="$3" oldip="$4" unit="$5" unitbak="$6" unithad="$7" oldenabled="$8"
  local failed=0
  if [ "$syshad" = 1 ]; then cp "$sysbak" "$sysfile" && chmod 600 "$sysfile" || { err "严重：无法恢复旧 sysctl 文件"; failed=1; }
  elif owned_has 'etc/sysctl.d/99-sbm-fwd.conf'; then rm -f "$sysfile" || { err "严重：无法移除本次创建的 sysctl 文件"; failed=1; }; fi
  if [ "$unithad" = 1 ]; then cp "$unitbak" "$unit" && chmod 600 "$unit" || { err "严重：无法恢复旧 nft 服务单元"; failed=1; }
  elif owned_has 'etc/systemd/system/sbm-nft.service'; then rm -f "$unit" || { err "严重：无法移除本次创建的 nft 服务单元"; failed=1; }; fi
  systemctl daemon-reload >/dev/null 2>&1 || { err "严重：systemd daemon-reload 恢复失败"; failed=1; }
  if [ "$oldenabled" = enabled ]; then systemctl enable sbm-nft >/dev/null 2>&1 || { err "严重：无法恢复 nft 服务自启状态"; failed=1; }
  else systemctl disable sbm-nft >/dev/null 2>&1 || { err "严重：无法恢复 nft 服务禁用状态"; failed=1; }; fi
  sysctl -w "net.ipv4.ip_forward=$oldip" >/dev/null 2>&1 || { err "严重：无法恢复原 ip_forward=$oldip"; failed=1; }
  return "$failed"
}

engine_switch() {
  [ -z "$ROOT" ] || { err "沙盒模式不能切换主机转发引擎"; return 1; }
  need_root; init_state || return 1
  local cur; cur=$(jq -r '.fw_engine // "sing-box"' "$META")
  [[ "$cur" == sing-box || "$cur" == nft ]] || { err "状态中的转发引擎值无效，拒绝切换"; return 1; }
  say "当前转发引擎: $cur (sing-box=随服务运行, nftables=内核转发)" >&2
  local c target=""
  c=$(ask "[1] sing-box 引擎  [2] nftables 引擎  [0] 返回: " "0") || return 1
  case "$c" in 1) target="sing-box" ;; 2) target="nft" ;; *) return ;; esac
  [ "$target" = "$cur" ] && { say "已经是该引擎, 无需切换"; return; }

  local sysfile=/etc/sysctl.d/99-sbm-fwd.conf unit=/etc/systemd/system/sbm-nft.service
  local sysbak unitbak syshad=0 unithad=0 oldip oldenabled restore_failed=0
  local metab="$META.bak"
  [ ! -L "$sysfile" ] && [ ! -L "$unit" ] || { err "引擎配置目标是符号链接，拒绝修改"; return 1; }
  if [ "$cur" = nft ] && [ -e "$sysfile" ]; then
    owned_has 'etc/sysctl.d/99-sbm-fwd.conf' && grep -Fq '# Managed by sbm; do not edit while nft forwarding is enabled.' "$sysfile" || { err "sysctl 转发文件不匹配 SBM 标记，拒绝删除或修改"; return 1; }
  fi
  if [ "$cur" = nft ] && [ -e "$unit" ]; then
    owned_has 'etc/systemd/system/sbm-nft.service' && grep -Fq 'Description=sbm nftables port forwarding' "$unit" || { err "sbm-nft.service 不匹配 SBM 标记，拒绝禁用或删除"; return 1; }
  fi
  backup_state "$META" || { err "无法备份引擎状态"; return 1; }
  sysbak=$(mktemp "$ETC/.sysctl.engine.XXXXXX") || { rm -f "$metab"; return 1; }
  unitbak=$(mktemp "$ETC/.unit.engine.XXXXXX") || { rm -f "$metab" "$sysbak"; return 1; }
  if [ -e "$sysfile" ]; then syshad=1; cp "$sysfile" "$sysbak" || { rm -f "$metab" "$sysbak" "$unitbak"; return 1; }; fi
  if [ -e "$unit" ]; then unithad=1; cp "$unit" "$unitbak" || { rm -f "$metab" "$sysbak" "$unitbak"; return 1; }; fi
  oldip=$(sysctl -n net.ipv4.ip_forward 2>/dev/null) || { rm -f "$metab" "$sysbak" "$unitbak"; err "无法读取 ip_forward，拒绝切换"; return 1; }
  oldenabled=$(systemctl is-enabled sbm-nft 2>/dev/null || echo disabled)

  if [ "$target" = nft ]; then
    if ! has nft; then
      warn "安装 nftables ..."
      apt-get update -qq && apt-get install -y -qq nftables >/dev/null || { rm -f "$metab" "$sysbak" "$unitbak"; err "nftables 安装失败"; return 1; }
    fi
    if [ -e "$sysfile" ] && ! owned_has 'etc/sysctl.d/99-sbm-fwd.conf'; then
      rm -f "$metab" "$sysbak" "$unitbak"; err "发现非 SBM 管理的 $sysfile，拒绝覆盖"; return 1
    fi
    if [ -e "$unit" ] && ! owned_has 'etc/systemd/system/sbm-nft.service'; then
      rm -f "$metab" "$sysbak" "$unitbak"; err "发现未登记的 sbm-nft.service，拒绝覆盖"; return 1
    fi
    mark_owned_if_new 'etc/sysctl.d/99-sbm-fwd.conf' "$sysfile" || { rm -f "$metab" "$sysbak" "$unitbak"; return 1; }
    printf '# Managed by sbm; do not edit while nft forwarding is enabled.\nnet.ipv4.ip_forward=1\n' | atomic_write "$sysfile" || {
      restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || err "严重：引擎状态未能完整恢复"; rm -f "$metab" "$sysbak" "$unitbak"; err "sysctl 文件写入失败，已尝试恢复旧状态；请留意严重错误提示"; return 1; }
    sysctl -w net.ipv4.ip_forward=1 >/dev/null || {
      restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || err "严重：引擎状态未能完整恢复"; rm -f "$metab" "$sysbak" "$unitbak"; err "启用 ip_forward 失败，已尝试恢复旧状态；请留意严重错误提示"; return 1; }
    nft_boot_enable || {
      restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || err "严重：引擎状态未能完整恢复"; rm -f "$metab" "$sysbak" "$unitbak"; return 1; }
  else
    if [ -e "$unit" ] && ! owned_has 'etc/systemd/system/sbm-nft.service'; then
      rm -f "$metab" "$sysbak" "$unitbak"; err "发现非 SBM 管理的 sbm-nft.service，拒绝禁用或删除"; return 1
    fi
    if nft list table ip sbm_fwd >/dev/null 2>&1; then
      owned_has 'etc/sbm/sbm.nft' || { rm -f "$metab" "$sysbak" "$unitbak"; err "发现未知 nft 表 ip sbm_fwd，拒绝删除"; return 1; }
      nft delete table ip sbm_fwd || { rm -f "$metab" "$sysbak" "$unitbak"; err "无法删除 SBM nft 转发表"; return 1; }
    fi
    nft_boot_disable || { restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || err "严重：系统文件/服务回滚失败"; nft_sync || err "严重：旧 nft 规则恢复失败"; rm -f "$metab" "$sysbak" "$unitbak"; return 1; }
    if owned_has 'etc/sysctl.d/99-sbm-fwd.conf'; then
      rm -f "$sysfile" || { restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || err "严重：系统文件/服务回滚失败"; nft_sync || err "严重：旧 nft 规则恢复失败"; rm -f "$metab" "$sysbak" "$unitbak"; err "无法删除 SBM sysctl 文件"; return 1; }
    fi
    # 不把 ip_forward 强制改回 0；其他服务 (如 Docker) 可能依赖它。
  fi

  if ! jq --arg e "$target" '.fw_engine = $e' "$META" | atomic_write "$META"; then
    restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled" || restore_failed=1
    restore_state "$metab" "$META" || restore_failed=1
    if [ "$cur" = nft ]; then nft_sync || restore_failed=1; fw_route_sync || restore_failed=1; fi
    rm -f "$sysbak" "$unitbak"
    [ "$restore_failed" = 0 ] && err "引擎状态写入失败；旧系统状态恢复命令均通过" || err "严重：引擎状态写入失败且回滚不完整，需立即人工检查"
    return 1
  fi
  if rebuild_config; then
    rm -f "$metab" "$sysbak" "$unitbak"
    ok "已切换到 $target 引擎"
    return 0
  fi
  restore_state "$metab" "$META" || { err "严重：引擎状态回滚失败"; rm -f "$sysbak" "$unitbak"; return 1; }
  if restore_engine_switch "$sysfile" "$sysbak" "$syshad" "$oldip" "$unit" "$unitbak" "$unithad" "$oldenabled"; then
    restore_failed=0
    if [ "$cur" = nft ]; then nft_sync || restore_failed=1; fw_route_sync || restore_failed=1; fi
    if [ "$restore_failed" = 0 ]; then err "引擎切换未通过配置/服务验证；旧系统状态及适用的转发规则均已核验恢复"
    else err "严重：引擎切换失败且转发规则回滚不完整，需立即人工检查"; fi
  else
    err "严重：引擎切换未通过验证且系统状态回滚不完整，需立即人工检查"
  fi
  rm -f "$sysbak" "$unitbak"
  return 1
}

# ---------- 端口冲突检查 ----------
port_conflict() { # port_conflict <port> [exclude-tag] : 已被本脚本其他入站/转发占用返回 0
  local p="$1" ex="${2:-}"
  jq -e --argjson p "$p" --arg ex "$ex" '
    ([.nodes[]? | (.inbound, (.inbound_extra // [])[]) | select(.tag != $ex) | .listen_port] | index($p)) != null' "$NODES" >/dev/null 2>&1 && return 0
  jq -e --argjson p "$p" --arg ex "$ex" '
    (([.routes[]? | (.inbound, (.inbound_extra // [])[]) | select(.tag != $ex) | .listen_port] + [.forwards[]? | select(.tag != $ex) | .listen_port]) | index($p)) != null' "$RELAY" >/dev/null 2>&1 && return 0
  return 1
}
check_port_free() { # check_port_free <port> [exclude-tag]
  valid_port "${1:-}" || { err "端口必须是 1-65535 的整数: ${1:-}"; return 1; }
  if port_conflict "$1" "${2:-}"; then err "端口 $1 已被其他节点/中转/转发占用"; return 1; fi
  if [ -z "$ROOT" ] && has ss && ss -tuln 2>/dev/null | awk '{print $5}' | grep -q ":$1\$"; then
    if [ -n "${2:-}" ] && jq -s -e --arg ex "$2" --argjson p "$1" '
      (any(.[0].nodes[]? | (.inbound, (.inbound_extra // [])[]) | .tag == $ex and .listen_port == $p))
      or (any(.[1].routes[]? | (.inbound, (.inbound_extra // [])[]) | .tag == $ex and .listen_port == $p))
      or (any(.[1].forwards[]? | .tag == $ex and .listen_port == $p))' "$NODES" "$RELAY" >/dev/null 2>&1; then :
    else err "端口 $1 已被系统进程占用，拒绝继续以免服务启动失败"; return 1; fi
  fi
  return 0
}

internal_port() { # <public-port>: 同时避开状态内端口和实机监听，失败时不创建半成品
  local public_port="$1" candidate attempt
  for ((attempt=0; attempt<128; attempt++)); do
    candidate=$(rand_port)
    [ "$candidate" != "$public_port" ] || continue
    if check_port_free "$candidate" 2>/dev/null; then printf '%s' "$candidate"; return 0; fi
  done
  err "无法分配未占用的内部端口，请检查现有节点/中转/转发与系统监听"
  return 1
}

# ---------- 证书 ----------
make_cert() { # make_cert <tag> <domain> -> 回显 "crt|key"
  local tag="$1" dom="$2" crt key tmp
  crt="$CERTDIR/$tag.crt"; key="$CERTDIR/$tag.key"
  [[ "$tag" =~ ^[A-Za-z0-9_.-]{1,80}$ && "$tag" != *..* ]] || { err "节点标识不安全，拒绝写入证书路径"; return 1; }
  valid_domain "$dom" || { err "证书域名无效"; return 1; }
  [ ! -L "$CERTDIR" ] && [ ! -L "$crt" ] && [ ! -L "$key" ] || { err "证书路径是符号链接，拒绝访问"; return 1; }
  if [ -e "$crt" ] || [ -e "$key" ]; then
    [ -f "$crt" ] && [ -f "$key" ] || { err "证书文件不完整，拒绝覆盖现有文件"; return 1; }
  else
    tmp=$(mktemp -d "$CERTDIR/.cert.XXXXXX") || return 1
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout "$tmp/key" -out "$tmp/crt" -days 3650 -subj "/CN=$dom" \
      -addext "subjectAltName=DNS:$dom" >/dev/null 2>&1 \
      || ! chmod 600 "$tmp/key" "$tmp/crt"; then
      rm -f -- "$tmp/key" "$tmp/crt"; rmdir -- "$tmp"
      err "证书生成失败，未写入节点证书"; return 1
    fi
    if mark_owned_if_new "etc/sing-box/certs/$tag.crt" "$crt" \
      && mark_owned_if_new "etc/sing-box/certs/$tag.key" "$key" \
      && mv -- "$tmp/key" "$key" && mv -- "$tmp/crt" "$crt"; then
      rmdir -- "$tmp" || return 1
    else
      rm -f -- "$tmp/key" "$tmp/crt" "$key" "$crt"; rmdir -- "$tmp"
      err "证书保存失败，已清理本次生成的文件"; return 1
    fi
  fi
  printf '%s|%s' "$crt" "$key"
}

# ---------- 入站构建 ----------
# 每个 build_* 回显一个 JSON: {inbound:{...}, share:{...}}
# inbound.tag 规则: n-<name> (普通节点) / r-<name> (中转入口)
uniq_tag() { # uniq_tag <prefix> <name>
  local base="$1-${2// /_}" t attempt collision
  t="$base"
  for ((attempt=0; attempt<128; attempt++)); do
    collision=$(jq -sr --arg t "$t" '
      ([.[0].nodes[]?, .[1].routes[]? | (.inbound, (.inbound_extra // [])[]) | .tag]
       + [.[1].forwards[]?.tag] | index($t)) != null' "$NODES" "$RELAY") || { err "节点状态无法解析，不能分配标识"; return 1; }
    if [ "$collision" = false ]; then
      printf '%s' "$t"; return 0
    fi
    t="$base-$(rand_hex 2)" || { err "无法生成节点标识后缀"; return 1; }
  done
  err "无法生成唯一节点标识"; return 1
}

build_vless_reality() { # <tag> <port>
  local tag="$1" port="$2" uuid sni kp priv pub sid
  uuid=$(gen_uuid) || return 1; sni=$(ask "Reality 伪装域名 SNI [www.microsoft.com]: " "www.microsoft.com") || return 1
  kp=$("$SB_BIN" generate reality-keypair) || return 1
  priv=$(printf '%s' "$kp" | awk '/PrivateKey/{print $2}'); pub=$(printf '%s' "$kp" | awk '/PublicKey/{print $2}')
  sid=$(rand_hex 4) || return 1
  jq -n --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
        --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" '
    {inbound: {type:"vless", tag:$tag, listen:"::", listen_port:$port,
               users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
               tls:{enabled:true, server_name:$sni,
                    reality:{enabled:true, handshake:{server:$sni, server_port:443},
                             private_key:$priv, short_id:[$sid]}}},
     share: {proto:"vless-reality", uuid:$uuid, sni:$sni, pbk:$pub, sid:$sid}}'
}

build_vless_reality_wbs() { # <tag> <port>: 独立选项，原 Reality 构建器保持原有行为
  local tag="$1" port="$2" built gate iport
  say "WBS：下面填写的 SNI 同时作为精确白名单和固定伪装目标（443）。" >&2
  say "请输入支持 Reality 握手的完整域名；内部回环端口自动分配，无需开放。" >&2
  built=$(build_vless_reality "$tag" "$port") || return 1
  gate=$(uniq_tag "$tag" wbs) || return 1
  iport=$(internal_port "$port") || return 1
  warn "WBS 仅允许指定 SNI 的伪装握手；该站点流量仍会消耗带宽，不是流量配额或抗 DDoS。" >&2
  jq --arg gate "$gate" --argjson iport "$iport" '
    .share.proto = "vless-reality-wbs"
    | .share.sni |= ascii_downcase
    | .inbound.tls.server_name = .share.sni
    | .inbound.tls.reality.handshake = {server:"127.0.0.1", server_port:$iport}
    | .inbound_extra = [{type:"direct", tag:$gate, listen:"127.0.0.1", listen_port:$iport, network:"tcp"}]
    # 不在入口预置域名，否则无 SNI 时 domain 匹配可能回退到固定目标而误放行。
    | .route_rules = [
        {inbound:[$gate], action:"sniff", sniffer:["tls"], timeout:"2s"},
        {inbound:[$gate], protocol:["tls"], domain:[.share.sni], action:"route", outbound:"direct",
         override_address:.share.sni, override_port:443},
        {inbound:[$gate], action:"reject"}
      ]' <<<"$built"
}

build_vless_ws_tls() { # <tag> <port>
  local tag="$1" port="$2" uuid dom path ck crt key
  uuid=$(gen_uuid) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  path=$(ask "WebSocket 路径 [/ws]: " "/ws") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  jq -n --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg dom "$dom" \
        --arg path "$path" --arg crt "$crt" --arg key "$key" '
    {inbound: {type:"vless", tag:$tag, listen:"::", listen_port:$port,
               users:[{uuid:$uuid}],
               transport:{type:"ws", path:$path},
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key}},
     share: {proto:"vless-ws", uuid:$uuid, sni:$dom, path:$path}}'
}

build_trojan_ws_tls() { # <tag> <port>
  local tag="$1" port="$2" pw dom path ck crt key
  pw=$(rand_pw 16) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  path=$(ask "WebSocket 路径 [/ws]: " "/ws") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  jq -n --arg tag "$tag" --argjson port "$port" --arg pw "$pw" --arg dom "$dom" \
        --arg path "$path" --arg crt "$crt" --arg key "$key" '
    {inbound: {type:"trojan", tag:$tag, listen:"::", listen_port:$port,
               users:[{password:$pw}],
               transport:{type:"ws", path:$path},
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key}},
     share: {proto:"trojan-ws", password:$pw, sni:$dom, path:$path}}'
}

build_vless_grpc_tls() { # <tag> <port>
  local tag="$1" port="$2" uuid dom svc ck crt key
  uuid=$(gen_uuid) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  svc=$(ask "gRPC 服务名 [grpc]: " "grpc") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  jq -n --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg dom "$dom" \
        --arg svc "$svc" --arg crt "$crt" --arg key "$key" '
    {inbound: {type:"vless", tag:$tag, listen:"::", listen_port:$port,
               users:[{uuid:$uuid}],
               transport:{type:"grpc", service_name:$svc},
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key}},
     share: {proto:"vless-grpc", uuid:$uuid, sni:$dom, service:$svc}}'
}

build_anytls() { # <tag> <port>
  local tag="$1" port="$2" pw dom ck crt key
  pw=$(rand_pw 16) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  jq -n --arg tag "$tag" --argjson port "$port" --arg pw "$pw" --arg dom "$dom" \
        --arg crt "$crt" --arg key "$key" '
    {inbound: {type:"anytls", tag:$tag, listen:"::", listen_port:$port,
               users:[{password:$pw}],
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key}},
     share: {proto:"anytls", password:$pw, sni:$dom}}'
}

build_hysteria2() { # <tag> <port>
  local tag="$1" port="$2" pw obfs dom ck crt key use_obfs
  pw=$(rand_pw 16) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  use_obfs=$(ask "启用 Salamander 混淆? (y/N): " "n") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  obfs=""
  if [ "$use_obfs" = "y" ]; then obfs=$(rand_pw 12) || return 1; fi
  jq -n --arg tag "$tag" --argjson port "$port" --arg pw "$pw" --arg dom "$dom" \
        --arg obfs "$obfs" --arg crt "$crt" --arg key "$key" '
    {inbound: ({type:"hysteria2", tag:$tag, listen:"::", listen_port:$port,
               users:[{password:$pw}],
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key}}
              + (if $obfs != "" then {obfs:{type:"salamander", password:$obfs}} else {} end)),
     share: {proto:"hysteria2", password:$pw, sni:$dom, obfs:$obfs}}'
}

build_tuic() { # <tag> <port>
  local tag="$1" port="$2" uuid pw dom ck crt key
  uuid=$(gen_uuid) || return 1; pw=$(rand_pw 16) || return 1; dom=$(ask "TLS 域名 (自签证书 CN) [www.bing.com]: " "www.bing.com") || return 1
  ck=$(make_cert "$tag" "$dom") || return 1; crt="${ck%%|*}"; key="${ck##*|}"
  jq -n --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg pw "$pw" --arg dom "$dom" \
        --arg crt "$crt" --arg key "$key" '
    {inbound: {type:"tuic", tag:$tag, listen:"::", listen_port:$port,
               users:[{uuid:$uuid, password:$pw}], congestion_control:"bbr",
               tls:{enabled:true, server_name:$dom, certificate_path:$crt, key_path:$key, alpn:["h3"]}},
     share: {proto:"tuic", uuid:$uuid, password:$pw, sni:$dom}}'
}

build_shadowsocks() { # <tag> <port>
  local tag="$1" port="$2" method pw m
  cat >&2 <<'EOF'
  [经典 SS]
    1) aes-128-gcm
    2) aes-256-gcm
    3) chacha20-ietf-poly1305
    4) xchacha20-ietf-poly1305
  [SS-2022]
    5) 2022-blake3-aes-128-gcm
    6) 2022-blake3-aes-256-gcm
    7) 2022-blake3-chacha20-poly1305
  [组合]
    8) 2022-blake3-aes-256-gcm + ShadowTLS v3
EOF
  m=$(ask "请选择加密方式 [6]: " "6") || return 1
  case "$m" in
    1) method="aes-128-gcm"; pw=$(rand_pw 16) ;;
    2) method="aes-256-gcm"; pw=$(rand_pw 16) ;;
    3) method="chacha20-ietf-poly1305"; pw=$(rand_pw 16) ;;
    4) method="xchacha20-ietf-poly1305"; pw=$(rand_pw 16) ;;
    5) method="2022-blake3-aes-128-gcm"; pw=$(openssl rand -base64 16) ;;
    7) method="2022-blake3-chacha20-poly1305"; pw=$(openssl rand -base64 32) ;;
    8) build_ss_shadowtls "$tag" "$port"; return ;;
    6) method="2022-blake3-aes-256-gcm"; pw=$(openssl rand -base64 32) ;;
    *) err "无效的加密方式选择: $m"; return 1 ;;
  esac
  jq -n --arg tag "$tag" --argjson port "$port" --arg method "$method" --arg pw "$pw" '
    {inbound: {type:"shadowsocks", tag:$tag, listen:"::", listen_port:$port,
               method:$method, password:$pw},
     share: {proto:"ss", method:$method, password:$pw}}'
}

build_ss_shadowtls() { # <tag> <port> : 公开 ShadowTLS 入站 + 回环 SS 入站 (detour)
  local tag="$1" port="$2" host ss_psk stls_pw iport inner_tag
  host=$(ask "ShadowTLS 伪装域名 [www.microsoft.com]: " "www.microsoft.com") || return 1
  ss_psk=$(openssl rand -base64 32) || return 1; stls_pw=$(rand_pw 16) || return 1
  iport=$(internal_port "$port") || return 1
  inner_tag=$(uniq_tag "$tag" ss) || return 1
  jq -n --arg tag "$tag" --argjson port "$port" --arg host "$host" \
        --arg sspsk "$ss_psk" --arg stlspw "$stls_pw" --argjson iport "$iport" --arg inner "$inner_tag" '
    {inbound: {type:"shadowtls", tag:$tag, listen:"::", listen_port:$port, version:3,
               users:[{name:"user", password:$stlspw}],
               handshake:{server:$host, server_port:443}, detour:$inner},
     inbound_extra: [{type:"shadowsocks", tag:$inner, listen:"127.0.0.1", listen_port:$iport,
               method:"2022-blake3-aes-256-gcm", password:$sspsk}],
     share: {proto:"ss-shadowtls", method:"2022-blake3-aes-256-gcm", password:$sspsk,
             stls_password:$stlspw, stls_host:$host, version:3}}'
}

build_vless_tcp() { # <tag> <port>
  local tag="$1" port="$2" uuid
  uuid=$(gen_uuid) || return 1
  jq -n --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" '
    {inbound: {type:"vless", tag:$tag, listen:"::", listen_port:$port, users:[{uuid:$uuid}]},
     share: {proto:"vless-tcp", uuid:$uuid}}'
}

build_socks5() { # <tag> <port>
  local tag="$1" port="$2" user pw
  user=$(ask "用户名 [user]: " "user") || return 1; pw=$(rand_pw 16) || return 1
  jq -n --arg tag "$tag" --argjson port "$port" --arg user "$user" --arg pw "$pw" '
    {inbound: {type:"socks", tag:$tag, listen:"::", listen_port:$port,
               users:[{username:$user, password:$pw}]},
     share: {proto:"socks5", username:$user, password:$pw}}'
}

build_snell() { # <tag> <port>  (默认官方 snell-server 后端; sing-box 后端作回退, 其出站仅 v6)
  local tag="$1" port="$2" v b backend psk
  cat >&2 <<'EOF'
  [Snell 版本]
    4) v4
    5) v5 (官方后端含 QUIC Proxy Mode; 不能被中转机作落地)
    6) v6 (流量整形, 无 QUIC)
EOF
  v=$(ask "请选择 Snell 版本 [5]: " "5") || return 1
  case "$v" in 4|5|6) ;; *) err "无效的 Snell 版本选择: $v"; return 1 ;; esac
  if [ "${BUILD_FOR_RELAY:-}" = 1 ]; then
    # 官方服务端是直出进程, 不能作中转入口; 中转入口固定 sing-box 后端
    backend=sing-box
    [ "$v" != 4 ] || { err "中转入口的 Snell 固定 sing-box 后端, 入站仅支持 v5/v6, 请改选版本"; return 1; }
    warn "中转入口 Snell 使用 sing-box 后端 (官方后端为直出进程, 无法路由到落地)" >&2
  else
    cat >&2 <<'EOF'
  [Snell 服务端后端]
    1) 官方 snell-server (Surge 官方; v5 含 QUIC Proxy Mode)
    2) sing-box 回退 (仅 v5/v6, 无 QUIC)
EOF
    b=$(ask "请选择 Snell 后端 [1]: " "1") || return 1
    case "$b" in
      1) backend=official ;;
      2) backend=sing-box
         [ "$v" != 4 ] || { err "sing-box 后端入站仅支持 Snell v5/v6, v4 请用官方后端"; return 1; } ;;
      *) err "无效的 Snell 后端选择: $b"; return 1 ;;
    esac
  fi
  psk=$(rand_pw 16) || return 1
  jq -n --arg tag "$tag" --argjson port "$port" --argjson ver "$v" --arg psk "$psk" --arg backend "$backend" '
    {inbound: {type:"snell", tag:$tag, listen:"::", listen_port:$port, version:$ver, psk:$psk},
     share: {proto:"snell", psk:$psk, version:$ver, backend:$backend}}'
}

# 协议编号 -> 构建函数
build_by_choice() { # <choice> <tag> <port>
  valid_port "$3" || { err "节点端口不合法，已中止构建"; return 1; }
  [[ "$2" =~ ^[A-Za-z0-9_.-]{1,80}$ && "$2" != *..* ]] || { err "节点标识不合法，已中止构建"; return 1; }
  case "$1" in
    1) build_vless_reality "$2" "$3" ;;  2) build_vless_ws_tls "$2" "$3" ;;
    3) build_trojan_ws_tls "$2" "$3" ;;  4) build_vless_grpc_tls "$2" "$3" ;;
    5) build_anytls "$2" "$3" ;;         6) build_hysteria2 "$2" "$3" ;;
    7) build_tuic "$2" "$3" ;;           8) build_shadowsocks "$2" "$3" ;;
    9) build_vless_tcp "$2" "$3" ;;      10) build_socks5 "$2" "$3" ;;
    11) build_snell "$2" "$3" ;;
    12) build_vless_reality_wbs "$2" "$3" ;;
    *) return 1 ;;
  esac
}
proto_name() {
  case "$1" in
    vless-reality-wbs) echo "VLESS+TCP+Reality+Vision+WBS (SNI 白名单)" ;;
    vless-reality) echo "VLESS+Reality+Vision" ;; vless-ws) echo "VLESS+WS+TLS" ;;
    trojan-ws) echo "Trojan+WS+TLS" ;; vless-grpc) echo "VLESS+gRPC+TLS" ;;
    anytls) echo "AnyTLS" ;; hysteria2) echo "Hysteria2" ;; tuic) echo "TUIC v5" ;;
    ss) echo "Shadowsocks" ;; vless-tcp) echo "VLESS+TCP" ;; socks5) echo "SOCKS5" ;;
    snell) echo "Snell" ;; ss-shadowtls) echo "SS2022+ShadowTLS" ;;
    *) echo "$1" ;;
  esac
}

share_label() { # <share-json>: 列表/成功文案用的协议标注 (Snell 带版本与后端)
  local proto; proto=$(jq -r .proto <<<"$1") || { echo "$1"; return; }
  if [ "$proto" = snell ]; then
    if [ "$(jq -r '.backend // "sing-box"' <<<"$1")" = official ]; then
      printf 'Snell v%s (官方)' "$(jq -r .version <<<"$1")"
    else
      printf 'Snell v%s (sing-box)' "$(jq -r .version <<<"$1")"
    fi
  else proto_name "$proto"; fi
}

# ---------- 分享链接 ----------
ss_userinfo() { # SIP002: AEAD-2022 凭据必须逐项 percent-encode，经典 SS 才用 Base64URL
  local share="$1" method
  method=$(jq -r .method <<<"$share") || return 1
  case "$method" in
    2022-*) jq -r '(.method | @uri) + ":" + (.password | @uri)' <<<"$share" ;;
    *) printf '%s:%s' "$method" "$(jq -r .password <<<"$share")" | base64 -w0 | tr '+/' '-_' | tr -d '=' ;;
  esac
}

share_link() { # share_link <ip> <port> <name> <share-json>
  local ip="$1" port="$2" name="$3" s="$4" proto enc display_name="$3"
  valid_public_ipv4 "$ip" || { err "分享链接需要有效公网 IPv4"; return 1; }
  name=$(jq -rn --arg name "$name" '$name | @uri') || return 1
  proto=$(printf '%s' "$s" | jq -r '.proto')
  case "$proto" in
    vless-reality|vless-reality-wbs)
      printf 'vless://%s@%s:%s?security=reality&encryption=none&pbk=%s&sid=%s&sni=%s&fp=chrome&flow=xtls-rprx-vision&type=tcp#%s' \
        "$(jq -r .uuid <<<"$s")" "$ip" "$port" "$(jq -r .pbk <<<"$s")" "$(jq -r .sid <<<"$s")" "$(jq -r .sni <<<"$s")" "$name" ;;
    vless-ws)
      printf 'vless://%s@%s:%s?security=tls&encryption=none&allowInsecure=1&sni=%s&type=ws&host=%s&path=%s#%s' \
        "$(jq -r .uuid <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$(jq -r .sni <<<"$s")" "$(jq -r '.path | @uri' <<<"$s")" "$name" ;;
    trojan-ws)
      printf 'trojan://%s@%s:%s?security=tls&allowInsecure=1&sni=%s&type=ws&host=%s&path=%s#%s' \
        "$(jq -r .password <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$(jq -r .sni <<<"$s")" "$(jq -r '.path | @uri' <<<"$s")" "$name" ;;
    vless-grpc)
      printf 'vless://%s@%s:%s?security=tls&encryption=none&allowInsecure=1&sni=%s&type=grpc&serviceName=%s#%s' \
        "$(jq -r .uuid <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$(jq -r .service <<<"$s")" "$name" ;;
    anytls)
      printf 'anytls://%s@%s:%s?sni=%s&insecure=1#%s' \
        "$(jq -r .password <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$name" ;;
    hysteria2)
      if [ -n "$(jq -r '.obfs // empty' <<<"$s")" ]; then
        printf 'hysteria2://%s@%s:%s?sni=%s&insecure=1&obfs=salamander&obfs-password=%s#%s' \
          "$(jq -r .password <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$(jq -r .obfs <<<"$s")" "$name"
      else
        printf 'hysteria2://%s@%s:%s?sni=%s&insecure=1#%s' \
          "$(jq -r .password <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$name"
      fi ;;
    tuic)
      printf 'tuic://%s:%s@%s:%s?sni=%s&congestion_control=bbr&alpn=h3&allow_insecure=1#%s' \
        "$(jq -r .uuid <<<"$s")" "$(jq -r .password <<<"$s")" "$ip" "$port" "$(jq -r .sni <<<"$s")" "$name" ;;
    ss)
      enc=$(ss_userinfo "$s") || return 1
      printf 'ss://%s@%s:%s#%s' "$enc" "$ip" "$port" "$name" ;;
    vless-tcp)
      printf 'vless://%s@%s:%s?encryption=none&type=tcp#%s' \
        "$(jq -r .uuid <<<"$s")" "$ip" "$port" "$name" ;;
    socks5)
      printf 'socks://%s:%s@%s:%s#%s' \
        "$(jq -r .username <<<"$s")" "$(jq -r .password <<<"$s")" "$ip" "$port" "$name" ;;
    ss-shadowtls)
      enc=$(ss_userinfo "$s") || return 1
      printf 'ss://%s@%s:%s/?plugin=shadow-tls%%3Bhost%%3D%s%%3Bpassword%%3D%s%%3Bversion%%3D3#%s' \
        "$enc" "$ip" "$port" "$(jq -r .stls_host <<<"$s")" "$(jq -r .stls_password <<<"$s")" "$name" ;;
    snell)
      local quic=""
      if [ "$(jq -r .version <<<"$s")" = 5 ] && [ "$(jq -r '.backend // "sing-box"' <<<"$s")" = official ]; then
        quic=", block-quic = off"
      fi
      printf 'Surge 配置行: %s = snell, %s, %s, psk = %s, version = %s%s' \
        "$display_name" "$ip" "$port" "$(jq -r .psk <<<"$s")" "$(jq -r .version <<<"$s")" "$quic" ;;
    *) echo "(无分享链接)" ;;
  esac
}

write_clash_yaml() {
  local ip f="$SB_ETC/clash.yaml" tmp
  if ! jq -se '
    ([.[0].nodes[], .[1].routes[]] | map(.name)) as $names
    | ($names | length) == ($names | unique | length)
      and all($names[]; type == "string" and test("^[A-Za-z0-9_. -]{1,64}$")
        and (startswith(" ") | not) and (endswith(" ") | not) and (contains("..") | not)
        and (IN("DIRECT","REJECT","REJECT-DROP","PASS","COMPATIBLE","GLOBAL","PROXY") | not))
    ' "$NODES" "$RELAY" >/dev/null 2>&1; then
    err "节点或中转名称重复、无效或使用了 DIRECT/PROXY 等保留名称；请先修改名称，Clash 文件未更新"
    return 1
  fi
  tmp=$(mktemp "$SB_ETC/.clash.yaml.XXXXXX") || { err "无法创建 Clash 临时文件"; return 1; }
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  ip=$(server_ip)
  [ -n "$ip" ] || { rm -f "$tmp"; err "无法确认公网 IPv4，拒绝生成包含空/私网地址的 Clash 配置"; return 1; }
  [ ! -e "$f" ] || [ -f "$f" ] || { rm -f "$tmp"; err "Clash 输出目标不是普通文件，拒绝替换"; return 1; }
  if [ -e "$f" ] && ! owned_has 'etc/sing-box/clash.yaml'; then
    rm -f "$tmp"; err "发现未登记的 Clash 配置，拒绝覆盖: $f"; return 1
  fi
  # JSON 是合法 YAML；结构化输出可保留 short-id、数字/布尔形式名称等字符串。
  if ! jq --arg ip "$ip" --slurpfile relay "$RELAY" '
    [(.nodes + ($relay[0].routes // []))[] | .share as $s | .inbound.listen_port as $p |
      {name:.name, server:$ip, port:$p} +
      (if $s.proto=="vless-reality" or $s.proto=="vless-reality-wbs" then
        {type:"vless", uuid:$s.uuid, network:"tcp", flow:"xtls-rprx-vision", tls:true,
         servername:$s.sni, "reality-opts":{"public-key":$s.pbk,"short-id":$s.sid}, "client-fingerprint":"chrome"}
      elif $s.proto=="vless-ws" then
        {type:"vless", uuid:$s.uuid, network:"ws", tls:true, servername:$s.sni,
         "ws-opts":{path:$s.path,headers:{Host:$s.sni}}, "skip-cert-verify":true}
      elif $s.proto=="trojan-ws" then
        {type:"trojan", password:$s.password, network:"ws", sni:$s.sni,
         "ws-opts":{path:$s.path,headers:{Host:$s.sni}}, "skip-cert-verify":true}
      elif $s.proto=="vless-grpc" then
        {type:"vless", uuid:$s.uuid, network:"grpc", tls:true, servername:$s.sni,
         "grpc-opts":{"grpc-service-name":$s.service}, "skip-cert-verify":true}
      elif $s.proto=="vless-tcp" then
        {type:"vless", uuid:$s.uuid, network:"tcp", tls:false}
      elif $s.proto=="snell" then
        {type:"snell", psk:$s.psk, version:$s.version, udp:true}
      elif $s.proto=="anytls" then
        {type:"anytls", password:$s.password, sni:$s.sni, "skip-cert-verify":true}
      elif $s.proto=="hysteria2" then
        {type:"hysteria2", password:$s.password, sni:$s.sni, "skip-cert-verify":true}
        + (if ($s.obfs // "") != "" then {obfs:"salamander", "obfs-password":$s.obfs} else {} end)
      elif $s.proto=="tuic" then
        {type:"tuic", uuid:$s.uuid, password:$s.password, sni:$s.sni, alpn:["h3"],
         "congestion-controller":"bbr", "skip-cert-verify":true}
      elif $s.proto=="ss-shadowtls" then
        {type:"ss", cipher:$s.method, password:$s.password, plugin:"shadow-tls",
         "plugin-opts":{host:$s.stls_host,password:$s.stls_password,version:3}}
      elif $s.proto=="ss" then
        {type:"ss", cipher:$s.method, password:$s.password}
      elif $s.proto=="socks5" then
        {type:"socks5", username:$s.username, password:$s.password}
      else empty end)
    ] as $proxies
    | {proxies:$proxies,
       "proxy-groups":[{name:"PROXY",type:"select",proxies:(["DIRECT"] + [$proxies[].name])}],
       rules:["MATCH,PROXY"]}' "$NODES" > "$tmp"; then
    rm -f "$tmp"; err "Clash 配置生成失败"; return 1
  fi
  mark_owned_if_new 'etc/sing-box/clash.yaml' "$f" && mv "$tmp" "$f" && chmod 600 "$f" || { rm -f "$tmp"; err "Clash 配置写入失败"; return 1; }
  ok "Clash/Mihomo 配置已更新: $f"
}

# ---------- 节点管理 ----------
menu_protocols() {
cat >&2 <<'EOF'


[1] VLESS + TCP + Reality + Vision
[2] VLESS (WebSocket+TLS)
[3] Trojan (WebSocket+TLS)
[4] VLESS (gRPC+TLS)
[5] AnyTLS
[6] Hysteria2
[7] TUICv5
[8] Shadowsocks
[9] VLESS (TCP)
[10] SOCKS5
[11] Snell (v4/v5/v6, 官方服务端)
[12] VLESS + TCP + Reality + Vision + WBS (SNI 白名单)
[0] 返回
EOF
}

node_add() {
need_root; init_state || return 1
[ -x "$SB_BIN" ] || { warn "核心未安装, 先用主菜单 [15] 安装"; return;}
menu_protocols
local c name port tag built ip
c=$(ask "请输入协议选项 [0]: " "0") || return 1; [ "$c" = "0" ] && return
name=$(ask_name "节点名称: " "node-$(rand_hex 2)") || return 1
port=$(ask_port "监听端口 [随机]: " "$(rand_port)") || return 1
tag=$(uniq_tag n "$name") || return 1
built=$(build_by_choice "$c" "$tag" "$port") || { err "创建失败"; return 1;}
backup_state "$NODES" || return 1
if ! jq --arg name "$name" --argjson b "$built" '.nodes += [{name:$name} + $b]' "$NODES" | atomic_write "$NODES"; then
  restore_state "$NODES.bak" "$NODES"; err "节点状态写入失败，未应用配置"; return 1
fi
if ! rebuild_config; then restore_state "$NODES.bak" "$NODES"; err "已回滚节点状态"; return 1; fi
rm -f "$NODES.bak"
write_clash_yaml || warn "节点配置已保存，但 Clash 文件未生成；请检查上方错误"
ip=$(server_ip)
if [ -n "$ROOT" ]; then
  ok "节点配置已保存并通过配置检查: $name ($(share_label "$(jq -c .share <<<"$built")"))"
  warn "沙盒模式未启动服务或验证系统监听；这不代表 VPS 节点已部署成功"
else
  ok "节点本机部署已验证: $name ($(share_label "$(jq -c .share <<<"$built")"))；配置检查通过、systemd 为 active、配置端口均已监听"
fi
warn "以上仅为本机配置/服务验证，未测试外部客户端可达性；云防火墙、运营商路径或 IP 封锁需从外部另行确认"
if [ -n "$ip" ]; then say " 链接: $(share_link "$ip" "$port" "$name" "$(jq -c .share <<<"$built")")"
else warn "未能获取公网 IPv4，未生成分享链接；本机监听成功不等于公网可达，需另行检查云防火墙/运营商网络"; fi
}

node_list_links() {
init_state || return 1
local ip n rn
n=$(jq '.nodes|length' "$NODES")
rn=$(jq '.routes|length' "$RELAY")
if [ "$n" = 0 ] && [ "$rn" = 0 ]; then say "暂无节点或中转链路"; return; fi
ip=$(server_ip)
if [ -z "$ip" ]; then warn "无法确认公网 IPv4，暂不输出可能错误的分享链接；请检查公网地址服务后重试"; return 1; fi
if [ "$n" = 0 ]; then say "本机暂无节点"; else jq -c '.nodes[]' "$NODES" | while read -r row; do
local nm pt pr sh
nm=$(jq -r .name <<<"$row"); pt=$(jq -r .inbound.listen_port <<<"$row")
pr=$(jq -r .share.proto <<<"$row"); sh=$(jq -c .share <<<"$row")
printf '\n%s (%s) 端口 %s\n %s\n' "$nm" "$(share_label "$sh")" "$pt" "$(share_link "$ip" "$pt" "$nm" "$sh")"
done; fi
if [ "$rn" != "0" ]; then
say ""; say "中转入口:"
jq -c '.routes[]' "$RELAY" | while read -r row; do
local nm pt pr sh
nm=$(jq -r .name <<<"$row"); pt=$(jq -r .inbound.listen_port <<<"$row")
pr=$(jq -r .share.proto <<<"$row"); sh=$(jq -c .share <<<"$row")
printf '\n%s (%s -> 落地 %s) 端口 %s\n %s\n' "$nm" "$(share_label "$sh")" "$(jq -r .outbound.tag <<<"$row")" "$pt" "$(share_link "$ip" "$pt" "$nm" "$sh")"
done
fi
}

node_delete() {
init_state || return 1
local n; n=$(jq '.nodes|length' "$NODES")
[ "$n" -gt 0 ] || { say "暂无节点可删除"; return; }
jq -r '.nodes | to_entries[] | " [\(.key+1)] \(.value.name) (\(.value.share.proto) 端口 \(.value.inbound.listen_port))"' "$NODES" >&2
local idx row name port answer
idx=$(ask "输入要删除的序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && return
n=$(jq '.nodes|length' "$NODES"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; return 1;}
row=$(jq -c --argjson i "$((idx-1))" '.nodes[$i]' "$NODES")
name=$(jq -r '.name' <<<"$row"); port=$(jq -r '.inbound.listen_port' <<<"$row")
answer=$(ask "确认删除节点「$name」（监听端口 $port）? (y/N): " "n") || return 1
[ "$answer" = "y" ] || { say "已取消删除"; return; }
backup_state "$NODES" || return 1
if ! jq --argjson i "$((idx-1))" 'del(.nodes[$i])' "$NODES" | atomic_write "$NODES"; then restore_state "$NODES.bak" "$NODES"; err "状态写入失败，已回滚"; return 1; fi
if rebuild_config; then
  rm -f "$NODES.bak"
  if write_clash_yaml; then ok "节点已删除并更新 Clash 文件"
  else warn "节点已删除且配置已应用，但 Clash 文件未更新；请检查上方错误"; fi
else restore_state "$NODES.bak" "$NODES"; err "删除失败, 已回滚"; return 1; fi
}

node_modify() {
init_state || return 1
local n; n=$(jq '.nodes|length' "$NODES")
[ "$n" -gt 0 ] || { say "暂无节点可修改"; return; }
jq -r '.nodes | to_entries[] | " [\(.key+1)] \(.value.name) 端口 \(.value.inbound.listen_port)"' "$NODES" >&2
local idx what name port tag
idx=$(ask "输入要修改的序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && return
n=$(jq '.nodes|length' "$NODES"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; return 1;}
what=$(ask "[1] 改名称 [2] 改端口 [0] 取消: " "0") || return 1
tag=$(jq -r --argjson i "$((idx-1))" '.nodes[$i].inbound.tag' "$NODES") || return 1
case "$what" in
1) name=$(ask_name "新名称: " "" "$tag") || return 1
backup_state "$NODES" || return 1
jq --argjson i "$((idx-1))" --arg v "$name" '.nodes[$i].name = $v' "$NODES" | atomic_write "$NODES" || { restore_state "$NODES.bak" "$NODES"; err "状态写入失败，已回滚"; return 1; };;
2) port=$(ask_port "新端口: " "" "$tag") || return 1
backup_state "$NODES" || return 1
jq --argjson i "$((idx-1))" --argjson v "$port" '.nodes[$i].inbound.listen_port = $v' "$NODES" | atomic_write "$NODES" || { restore_state "$NODES.bak" "$NODES"; err "状态写入失败，已回滚"; return 1; };;
*) return;;
esac
if rebuild_config; then
  rm -f "$NODES.bak"
  if write_clash_yaml; then ok "节点已修改并更新 Clash 文件"
  else warn "节点已修改且配置已应用，但 Clash 文件未更新；请检查上方错误"; fi
else restore_state "$NODES.bak" "$NODES"; err "修改失败, 已回滚"; return 1; fi
}

# ---------- 落地 / 中转 ----------
token_export() {
  init_state || return 1
  local n; n=$(jq '.nodes|length' "$NODES") || return 1; [ "$n" = 0 ] && { say "本机暂无节点可导出"; return;}
  jq -r '.nodes | to_entries[] | " [\(.key+1)] \(.value.name) (\(.value.share.proto))"' "$NODES" >&2
  local idx; idx=$(ask "选择要导出的落地节点 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && return
  if [[ ! "$idx" =~ ^[0-9]{1,6}$ ]] || (( 10#$idx < 1 || 10#$idx > n )); then err "节点序号无效"; return 1; fi
  local row outbound pass blob mac name
  row=$(jq -c --argjson i "$((10#$idx-1))" '.nodes[$i]' "$NODES") || return 1
  name=$(jq -r '.name' <<<"$row") || return 1
  valid_name "$name" || { err "节点名称无效，无法导出 Token"; return 1; }
  outbound=$(node_to_outbound "$row") || { err "该协议暂不支持 Token 导出"; return 1;}
  validate_outbound "$outbound" || { err "节点出站参数无效，未生成 Token"; return 1; }
  pass=$(rand_pw 12) || { err "无法生成 Token 口令，未开始加密"; return 1; }
  [[ ${#pass} -ge 12 && ${#pass} -le 256 && "$pass" != *[[:cntrl:]]* ]] || { err "生成的 Token 口令无效，未开始加密"; return 1; }
  blob=$(jq -n --arg name "$name" --argjson ob "$outbound" \
  '{v:1, name:$name, outbound:$ob}' \
  | openssl enc -aes-256-cbc -pbkdf2 -salt -pass fd:3 -base64 -A 3< <(printf '%s\n' "$pass")) || { err "加密失败"; return 1;}
  mac=$(token_mac "$pass" "SBM2:$blob") || { err "Token 完整性标签生成失败"; return 1; }
  valid_token "SBM2:$blob:$mac" || { err "Token 加密输出不完整，未导出"; return 1; }
  say ""; ok "落地 Token (通过一种渠道发送):"
  say "SBM2:$blob:$mac"
  say ""; ok "解密口令 (请通过另一种渠道发送): $pass"
}

token_mac() {
  local pass="$1" data="$2" digest
  digest=$(printf '%s' "$data" | openssl dgst -sha256 -hmac "$pass") || return 1
  digest="${digest##* }"
  [[ "$digest" =~ ^[A-Fa-f0-9]{64}$ ]] || return 1
  printf '%s' "$digest"
}

valid_token() { # 只校验公开格式；密码提示和解密必须在此之后。
  local tok="${1:-}" payload blob mac canonical bytes
  [[ ${#tok} -le 65536 && "$tok" != *[[:space:][:cntrl:]]* ]] || return 1
  case "$tok" in
    SBM2:*)
      payload="${tok#SBM2:}"; blob="${payload%%:*}"; mac="${payload#*:}"
      [[ "$payload" == *:* && "$mac" =~ ^[A-Fa-f0-9]{64}$ ]] || return 1 ;;
    SBM1:*) blob="${tok#SBM1:}" ;;
    *) return 1 ;;
  esac
  [[ "$blob" =~ ^[A-Za-z0-9+/]+={0,2}$ && "$blob" == U2FsdGVkX1[89+/]* ]] || return 1
  canonical=$(canonical_base64 "$blob") || return 1
  [[ "$canonical" == "$blob" ]] || return 1
  bytes=$((${#blob} * 3 / 4))
  [[ "$blob" != *= ]] || ((bytes-=1))
  [[ "$blob" != *== ]] || ((bytes-=1))
  (( bytes >= 32 && bytes % 16 == 0 ))
}

validate_outbound() {
  local outbound="$1" type host port value method password key canonical key_bytes
  local -a keys=()
  jq -e '
    def only($allowed): (keys - $allowed) == [];
    type == "object"
    and all(.. | strings; explode | all(.[]; . >= 32 and . != 127))
    and only(["type","tag","server","server_port","uuid","flow","tls","transport","method","password","username","version","psk","congestion_control","obfs"])
    and (.type | IN("vless","shadowsocks","socks","http","trojan","hysteria2","tuic","anytls","snell"))
    and (.server | type == "string" and length > 0)
    and (.server_port | type == "number" and floor == . and . >= 1 and . <= 65535)
    and (if has("tag") then (.tag | type == "string" and (length == 0 or test("^[A-Za-z0-9_.-]{1,80}$"))) else true end)
    and (if has("tls") then
      (.tls | type == "object" and only(["enabled","server_name","insecure","utls","reality","alpn"])
        and .enabled == true
        and (if has("insecure") then (.insecure | type == "boolean") else true end)
        and (if has("server_name") then (.server_name | type == "string" and length > 0) else true end)
        and (if has("alpn") then (.alpn | type == "array" and all(.[]; type == "string" and length > 0)) else true end)
        and (if has("utls") then (.utls | type == "object" and only(["enabled","fingerprint"]) and .enabled == true and (.fingerprint | IN("chrome","firefox","safari","edge"))) else true end)
        and (if has("reality") then (.reality | type == "object" and only(["enabled","public_key","short_id"]) and .enabled == true
          and (.public_key | type == "string") and (if has("short_id") then (.short_id | type == "string") else true end)) else true end))
      else true end)
    and (if has("transport") then
      (.transport | type == "object" and only(["type","path","service_name","headers"])
        and (.type | IN("ws","grpc"))
        and (if .type == "ws" then only(["type","path","headers"]) and (.path | type == "string")
             else only(["type","service_name"]) and (.service_name | type == "string") end)
        and (if has("headers") then (.headers | type == "object" and only(["Host"]) and (.Host | type == "string" and length > 0)) else true end))
      else true end)' >/dev/null 2>&1 <<<"$outbound" || return 1
  host=$(jq -r '.server' <<<"$outbound"); port=$(jq -r '.server_port' <<<"$outbound")
  valid_host "$host" && valid_port "$port" || return 1
  type=$(jq -r '.type' <<<"$outbound")
  value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); [ -z "$value" ] || valid_host "$value" || return 1
  if [ "$type" != vless ]; then
    jq -e '.tls | has("reality") | not' >/dev/null 2>&1 <<<"$outbound" || return 1
  fi
  case "$(jq -r '.transport.type // "tcp"' <<<"$outbound")" in
    ws) value=$(jq -r '.transport.path' <<<"$outbound"); valid_path "$value" || return 1
        value=$(jq -r '.transport.headers.Host // empty' <<<"$outbound"); [ -z "$value" ] || valid_host "$value" || return 1 ;;
    grpc) value=$(jq -r '.transport.service_name' <<<"$outbound"); valid_service "$value" || return 1 ;;
  esac
  case "$type" in
    vless)
      jq -e 'keys - ["type","tag","server","server_port","uuid","flow","tls","transport"] == []' >/dev/null 2>&1 <<<"$outbound" || return 1
      jq -e '.uuid | type == "string" and test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")' >/dev/null 2>&1 <<<"$outbound" || return 1
      jq -e 'if has("flow") then (.flow | type == "string") else true end' >/dev/null 2>&1 <<<"$outbound" || return 1
      value=$(jq -r '.flow // empty' <<<"$outbound"); [ -z "$value" ] || { [ "$value" = "xtls-rprx-vision" ] && jq -e '.tls.reality.enabled == true' >/dev/null 2>&1 <<<"$outbound"; } || return 1
      value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); [ -z "$value" ] || valid_host "$value" || return 1
      if jq -e '.tls.reality.enabled == true' >/dev/null 2>&1 <<<"$outbound"; then
        [ "$(jq -r '.tls.enabled' <<<"$outbound")" = true ] || return 1
        value=$(jq -r '.tls.reality.public_key // empty' <<<"$outbound"); [[ "$value" =~ ^[A-Za-z0-9_-]{43}$ ]] || return 1
        canonical_base64 "$value" >/dev/null || return 1
        value=$(jq -r '.tls.reality.short_id // empty' <<<"$outbound"); [[ "$value" =~ ^([A-Fa-f0-9]{2}){0,8}$ ]] || return 1
        value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); valid_domain "$value" || return 1
        [ "$(jq -r '.transport.type // "tcp"' <<<"$outbound")" = tcp ] || return 1
      fi
      case "$(jq -r '.transport.type // "tcp"' <<<"$outbound")" in
        tcp) ;;
        ws) value=$(jq -r '.transport.path // empty' <<<"$outbound"); valid_path "$value" || return 1
            value=$(jq -r '.transport.headers.Host // empty' <<<"$outbound"); [ -z "$value" ] || valid_host "$value" || return 1 ;;
        grpc) value=$(jq -r '.transport.service_name // empty' <<<"$outbound"); valid_service "$value" || return 1 ;;
        *) return 1 ;;
      esac ;;
    shadowsocks)
      jq -e 'keys - ["type","tag","server","server_port","method","password"] == []' >/dev/null 2>&1 <<<"$outbound" || return 1
      jq -e '(.method | IN("aes-128-gcm","aes-256-gcm","chacha20-ietf-poly1305","xchacha20-ietf-poly1305","2022-blake3-aes-128-gcm","2022-blake3-aes-256-gcm","2022-blake3-chacha20-poly1305")) and (.password | type == "string" and length > 0)' >/dev/null 2>&1 <<<"$outbound" || return 1
      method=$(jq -r '.method' <<<"$outbound") || return 1
      if [[ "$method" == 2022-* ]]; then
        password=$(jq -r '.password' <<<"$outbound") || return 1
        [[ "$password" != :* && "$password" != *: && "$password" != *::* ]] || return 1
        [[ "$method" != 2022-blake3-chacha20-poly1305 || "$password" != *:* ]] || return 1
        IFS=: read -r -a keys <<<"$password"
        key_bytes=32; [[ "$method" != 2022-blake3-aes-128-gcm ]] || key_bytes=16
        for key in "${keys[@]}"; do
          [[ "$key" =~ ^[A-Za-z0-9+/]+={1,2}$ ]] || return 1
          canonical=$(canonical_base64 "$key") || return 1
          [[ "$canonical" == "$key" ]] || return 1
          if [ "$key_bytes" = 16 ]; then [[ ${#key} = 24 && "$key" == *== ]] || return 1
          else [[ ${#key} = 44 && "$key" != *== ]] || return 1; fi
        done
      fi ;;
    socks|http)
      jq -e 'keys - (if .type == "socks" then ["type","tag","server","server_port","version","username","password"] else ["type","tag","server","server_port","username","password","tls"] end) == []
        and (if has("username") or has("password") then (.username | type == "string" and length > 0) and (.password | type == "string" and length > 0) else true end)
        and (if .type == "socks" then .version == "5" and (if has("username") then (.username | utf8bytelength <= 255) and (.password | utf8bytelength <= 255) else true end) else true end)' >/dev/null 2>&1 <<<"$outbound" || return 1
      if [ "$type" = http ]; then value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); [ -z "$value" ] || valid_host "$value" || return 1; fi ;;
    snell)
      jq -e 'keys - ["type","tag","server","server_port","version","psk"] == [] and .version == 6 and (.psk | type == "string" and length > 0)' >/dev/null 2>&1 <<<"$outbound" || return 1 ;;
    tuic)
      jq -e 'keys - ["type","tag","server","server_port","uuid","password","congestion_control","tls"] == [] and (.uuid | type == "string" and test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")) and (.password | type == "string" and length > 0) and .congestion_control == "bbr" and .tls.enabled == true and (.tls | has("utls") | not)' >/dev/null 2>&1 <<<"$outbound" || return 1
      value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); valid_host "$value" || return 1 ;;
    trojan|hysteria2|anytls)
      jq -e 'keys - (if .type == "trojan" then ["type","tag","server","server_port","password","transport","tls"] elif .type == "hysteria2" then ["type","tag","server","server_port","password","tls","obfs"] else ["type","tag","server","server_port","password","tls"] end) == [] and (.password | type == "string" and length > 0)
        and (if has("obfs") then (.obfs | type == "object" and (keys - ["type","password"] == []) and .type == "salamander" and (.password | type == "string" and length > 0)) else true end)' >/dev/null 2>&1 <<<"$outbound" || return 1
      jq -e '.tls.enabled == true and (if .type == "trojan" then .transport.type == "ws" else (has("transport") | not) end)' >/dev/null 2>&1 <<<"$outbound" || return 1
      value=$(jq -r '.tls.server_name // empty' <<<"$outbound"); valid_host "$value" || return 1
      if [ "$type" = hysteria2 ]; then jq -e '.tls | has("utls") | not' >/dev/null 2>&1 <<<"$outbound" || return 1; fi ;;
  esac
}

# 把本机节点条目转换成可供中转机使用的 outbound; 不支持的协议返回非 0
node_to_outbound() {
local row="$1" proto ip port
proto=$(jq -r .share.proto <<<"$row"); ip=$(server_ip); port=$(jq -r .inbound.listen_port <<<"$row")
[ -n "$ip" ] || { err "无法确认公网 IPv4，拒绝导出地址为空的 Token"; return 1; }
jq -n --arg ip "$ip" --argjson port "$port" --argjson s "$(jq -c .share <<<"$row")" '
if $s.proto=="vless-reality" or $s.proto=="vless-reality-wbs" then
{type:"vless", tag:"", server:$ip, server_port:$port, uuid:$s.uuid, flow:"xtls-rprx-vision",
tls:{enabled:true, server_name:$s.sni, utls:{enabled:true, fingerprint:"chrome"},
reality:{enabled:true, public_key:$s.pbk, short_id:$s.sid}}}
elif $s.proto=="vless-ws" then
{type:"vless", tag:"", server:$ip, server_port:$port, uuid:$s.uuid,
transport:{type:"ws", path:$s.path, headers:{Host:$s.sni}},
tls:{enabled:true, server_name:$s.sni, insecure:true}}
elif $s.proto=="vless-grpc" then
{type:"vless", tag:"", server:$ip, server_port:$port, uuid:$s.uuid,
transport:{type:"grpc", service_name:$s.service},
tls:{enabled:true, server_name:$s.sni, insecure:true}}
elif $s.proto=="trojan-ws" then
{type:"trojan", tag:"", server:$ip, server_port:$port, password:$s.password,
transport:{type:"ws", path:$s.path, headers:{Host:$s.sni}},
tls:{enabled:true, server_name:$s.sni, insecure:true}}
elif $s.proto=="anytls" then
{type:"anytls", tag:"", server:$ip, server_port:$port, password:$s.password,
tls:{enabled:true, server_name:$s.sni, insecure:true}}
elif $s.proto=="hysteria2" then
{type:"hysteria2", tag:"", server:$ip, server_port:$port, password:$s.password,
tls:{enabled:true, server_name:$s.sni, insecure:true}}
+ (if ($s.obfs // "") != "" then {obfs:{type:"salamander", password:$s.obfs}} else {} end)
elif $s.proto=="tuic" then
{type:"tuic", tag:"", server:$ip, server_port:$port, uuid:$s.uuid, password:$s.password,
congestion_control:"bbr", tls:{enabled:true, server_name:$s.sni, insecure:true, alpn:["h3"]}}
elif $s.proto=="ss" then
{type:"shadowsocks", tag:"", server:$ip, server_port:$port, method:$s.method, password:$s.password}
elif $s.proto=="vless-tcp" then
{type:"vless", tag:"", server:$ip, server_port:$port, uuid:$s.uuid}
elif $s.proto=="socks5" then
{type:"socks", tag:"", server:$ip, server_port:$port, version:"5", username:$s.username, password:$s.password}
elif $s.proto=="snell" and ($s.version|tonumber)==6 then
      {type:"snell", tag:"", server:$ip, server_port:$port, version:6, psk:$s.psk}
    else error("unsupported") end' 2>/dev/null
}

relay_add_with_outbound() { # <outbound-json> <建议名>
local outbound="$1" defname="${2:-relay}" name port c tag built ip
init_state || return 1
validate_outbound "$outbound" || { err "落地参数无效，未进入中转创建"; return 1; }
valid_name "$defname" || defname=relay
name=$(ask_name "中转节点名称 [$defname]: " "$defname") || return 1
menu_protocols
c=$(ask "选择中转入口协议 [0 取消]: " "0") || return 1; [ "$c" = "0" ] && return
port=$(ask_port "中转监听端口 [随机]: " "$(rand_port)") || return 1
tag=$(uniq_tag r "$name") || return 1
built=$(BUILD_FOR_RELAY=1 build_by_choice "$c" "$tag" "$port") || { err "入口创建失败"; return 1;}
outbound=$(jq --arg t "out-$tag" '.tag = $t' <<<"$outbound")
jq -n --arg name "$name" --argjson b "$built" --argjson ob "$outbound" \
'$b + {name:$name, outbound:$ob}' | atomic_write "$ETC/.route.json" || { err "中转临时状态写入失败"; return 1; }
backup_state "$RELAY" || { rm -f "$ETC/.route.json"; return 1; }
if ! jq --slurpfile r "$ETC/.route.json" '.routes += $r' "$RELAY" | atomic_write "$RELAY"; then
  restore_state "$RELAY.bak" "$RELAY"; rm -f "$ETC/.route.json"; err "中转状态写入失败，已回滚"; return 1
fi
rm -f "$ETC/.route.json"
if ! rebuild_config; then restore_state "$RELAY.bak" "$RELAY"; err "已回滚中转状态"; return 1; fi
rm -f "$RELAY.bak"
write_clash_yaml || warn "中转配置已保存，但 Clash 文件未更新；请检查上方错误"
ip=$(server_ip)
if [ -n "$ROOT" ]; then
  ok "中转配置已保存并通过 sing-box 检查: $name -> $(jq -r .server <<<"$outbound"):$(jq -r .server_port <<<"$outbound")"
  warn "沙盒模式未启动服务或核验系统监听"
else
  ok "中转本机部署已验证: $name；sing-box 检查通过、systemd 为 active、配置端口均已监听"
fi
warn "以上不代表入口端口从公网可达；云防火墙、运营商路径或 IP 封锁需从外部另行确认"
if [ -n "$ip" ]; then say " 链接: $(share_link "$ip" "$port" "$name" "$(jq -c .share <<<"$built")")"
else warn "未能获取公网 IPv4，未生成入口分享链接；公网可达性尚未验证"; fi
}

token_import() {
  init_state || return 1
  [ -x "$SB_BIN" ] || { warn "核心未安装, 先用主菜单 [15] 安装"; return;}
  local tok pass plain outbound payload blob mac expected name
  while true; do
    tok=$(ask "粘贴落地 Token (SBM2:...): " "") || return 1
    valid_token "$tok" || { err "Token 格式错误或版本不受支持，请重新输入"; continue; }
    pass=$(ask "输入解密口令: " "") || return 1
    [[ ${#pass} -ge 8 && ${#pass} -le 256 && "$pass" != *[[:cntrl:]]* ]] || { err "解密口令格式错误，请重新输入"; continue; }
    case "$tok" in
      SBM2:*)
        payload="${tok#SBM2:}"; blob="${payload%%:*}"; mac="${payload#*:}"
        expected=$(token_mac "$pass" "SBM2:$blob") || { err "Token 完整性校验工具执行失败，已中止导入"; return 1; }
        if [ "${expected,,}" != "${mac,,}" ]; then err "Token 完整性校验失败（内容被改动或口令错误），请重新输入"; continue; fi
        plain=$(printf '%s' "$blob" | openssl enc -d -aes-256-cbc -pbkdf2 -base64 -A -pass fd:3 3< <(printf '%s\n' "$pass") 2>/dev/null \
          | jq -cse 'if length == 1 then .[0] else error("expected one JSON value") end' 2>/dev/null) || { err "Token 解密或 JSON 解析失败，请重新输入"; continue; } ;;
      SBM1:*)
        warn "这是旧版 SBM1 Token，无法验证其完整性；继续导入前请确认来源可信"
        plain=$(printf '%s' "${tok#SBM1:}" | openssl enc -d -aes-256-cbc -pbkdf2 -base64 -A -pass fd:3 3< <(printf '%s\n' "$pass") 2>/dev/null \
          | jq -cse 'if length == 1 then .[0] else error("expected one JSON value") end' 2>/dev/null) || { err "旧版 Token 解密或 JSON 解析失败，请重新输入"; continue; } ;;
      *) err "Token 版本不受支持，请重新输入"; continue ;;
    esac
    if ! jq -e 'type == "object" and (keys - ["v","name","outbound"] == [])
      and all(.. | strings; explode | all(.[]; . >= 32 and . != 127))
      and .v == 1 and (.name | type == "string" and length > 0 and length <= 64) and (.outbound | type == "object")' >/dev/null 2>&1 <<<"$plain"; then
      err "Token 内容结构/版本无效，请重新输入"; continue
    fi
    name=$(jq -r '.name' <<<"$plain") || return 1
    if ! valid_name "$name"; then err "Token 节点名称无效，请重新输入"; continue; fi
    outbound=$(jq -c '.outbound' <<<"$plain") || return 1
    if ! validate_outbound "$outbound"; then err "Token 中 outbound 字段不完整或参数非法，请重新输入"; continue; fi
    break
  done
  relay_add_with_outbound "$outbound" "$name"
}

# ---------- 第三方节点导入 ----------
urldecode() { # URI percent-encoding；不是表单编码，+ 和原始反斜杠保持原值。
  local rest="$1" decoded='' byte hex value LC_ALL=C
  while [ -n "$rest" ]; do
    byte="${rest:0:1}"
    if [ "$byte" = '%' ]; then
      hex="${rest:1:2}"
      [[ "$hex" =~ ^[A-Fa-f0-9]{2}$ ]] || return 1
      value=$((16#$hex)); (( value >= 32 && value != 127 )) || return 1
      printf -v byte '%b' "\\x$hex"
      rest="${rest:3}"
    else
      [[ "$byte" != *[[:cntrl:]]* ]] || return 1
      rest="${rest:1}"
    fi
    decoded+="$byte"
  done
  printf '%s' "$decoded"
}
canonical_base64() { # 允许标准和 URL-safe 字母表、可省略的完整 padding；拒绝无效尾位。
  local s="$1" raw padded canonical
  s="${s//-/+}"; s="${s//_/\/}"
  [[ -n "$s" && "$s" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
  raw="${s%%=*}"; padded="$raw"
  case $((${#raw} % 4)) in 0) ;; 2) padded+='==' ;; 3) padded+='=' ;; *) return 1 ;; esac
  [[ "$s" == "$raw" || "$s" == "$padded" ]] || return 1
  canonical=$(printf '%s' "$padded" | base64 -d 2>/dev/null | base64 -w0) || return 1
  [[ "$canonical" == "$padded" ]] || return 1
  printf '%s' "$canonical"
}
b64d() { # 仅解码 URI 文本凭据；先检查原始字节，避免 Bash 丢弃 NUL/末尾换行。
  local canonical hex byte value escaped=''
  canonical=$(canonical_base64 "$1") || return 1
  hex=$(printf '%s' "$canonical" | base64 -d 2>/dev/null | od -An -v -tx1) || return 1
  for byte in $hex; do
    [[ "$byte" =~ ^[0-9a-f]{2}$ ]] || return 1
    value=$((16#$byte)); (( value >= 32 && value != 127 )) || return 1
    escaped+="\\x$byte"
  done
  printf '%b' "$escaped"
}
qparam() { # qparam <query> <key>
  local pair
  local -a pairs=()
  IFS='&' read -r -a pairs <<<"$1"
  for pair in "${pairs[@]}"; do
    if [ "${pair%%=*}" = "$2" ]; then printf '%s' "${pair#*=}"; return 0; fi
  done
  return 0
}

parse_vless_link() { # 回显 outbound json；所有字段先做白名单校验
  local link="$1" rest uuid hostport query uuidpart host port suffix outbound
  [[ "$link" == vless://* ]] || return 1
  [[ ${#link} -le 65536 && "$link" != *[[:cntrl:]]* ]] || return 1
  rest="${link#vless://}"; rest="${rest%%#*}"
  [[ "$rest" == *@* && "${rest#*@}" != *@* ]] || return 1
  uuidpart="${rest%%@*}"; rest="${rest#*@}"
  hostport="${rest%%\?*}"; query=""; case "$rest" in *\?*) query="${rest#*\?}";; esac
  [[ -n "$uuidpart" && -n "$hostport" ]] || return 1
  if [[ "$hostport" == "["* ]]; then
    [[ "$hostport" == *"]"* ]] || return 1
    host="${hostport#\[}"; host="${host%%\]*}"; suffix="${hostport#*\]}"
    valid_ipv6 "$host" || return 1
    case "$suffix" in "") port="" ;; :*) port="${suffix#:}"; [[ -n "$port" ]] || return 1 ;; *) return 1 ;; esac
  elif [[ "$hostport" == *":"* ]]; then
    host="${hostport%:*}"; port="${hostport##*:}"
    [[ "$host" != *:* && -n "$port" ]] || return 1
  else host="$hostport"; port=""; fi
  valid_host "$host" || return 1
  port="${port:-443}"; valid_port "$port" || return 1; port=$((10#$port))
  uuid=$(urldecode "$uuidpart") || return 1
  [[ "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 1
  local security type sni pbk sid flow path hosthdr svc key count fp encryption pair qkey insecure
  local -a query_pairs=()
  IFS='&' read -r -a query_pairs <<<"$query"
  for pair in "${query_pairs[@]}"; do
    [ -n "$pair" ] || continue
    [[ "$pair" == *=* ]] || return 1
    qkey="${pair%%=*}"
    case "$qkey" in security|type|sni|pbk|sid|flow|path|host|serviceName|encryption|fp|allowInsecure) ;; *) return 1 ;; esac
  done
  for key in security type sni pbk sid flow path host serviceName encryption fp allowInsecure; do
    count=$(printf '%s' "$query" | tr '&' '\n' | awk -F= -v k="$key" '$1==k{n++} END{print n+0}')
    (( count <= 1 )) || return 1
  done
  security=$(urldecode "$(qparam "$query" security)") || return 1; security="${security:-none}"
  type=$(urldecode "$(qparam "$query" type)") || return 1; type="${type:-tcp}"
  sni=$(urldecode "$(qparam "$query" sni)") || return 1; pbk=$(urldecode "$(qparam "$query" pbk)") || return 1
  sid=$(urldecode "$(qparam "$query" sid)") || return 1; flow=$(urldecode "$(qparam "$query" flow)") || return 1
  path=$(urldecode "$(qparam "$query" path)") || return 1; hosthdr=$(urldecode "$(qparam "$query" host)") || return 1
  svc=$(urldecode "$(qparam "$query" serviceName)") || return 1
  encryption=$(urldecode "$(qparam "$query" encryption)") || return 1; encryption="${encryption:-none}"
  fp=$(urldecode "$(qparam "$query" fp)") || return 1
  insecure=$(urldecode "$(qparam "$query" allowInsecure)") || return 1
  case "$insecure" in ""|0|false) insecure=false ;; 1|true) insecure=true ;; *) return 1 ;; esac
  [ "$insecure" = false ] || [ "$security" = tls ] || return 1
  [ "$encryption" = none ] || return 1
  [ -z "$fp" ] || [[ "$fp" =~ ^(chrome|firefox|safari|edge)$ ]] || return 1
  case "$security" in none|tls|reality) ;; *) return 1 ;; esac
  case "$type" in tcp|ws|grpc) ;; *) return 1 ;; esac
  if [ "$security" = reality ]; then
    [ "$type" = tcp ] || return 1
    valid_domain "$sni" && [[ "$pbk" =~ ^[A-Za-z0-9_-]{43}$ && "$sid" =~ ^([A-Fa-f0-9]{2}){0,8}$ ]] || return 1
    [[ -z "$flow" || "$flow" == xtls-rprx-vision ]] || return 1
  elif [[ -n "$flow" || -n "$pbk" || -n "$sid" ]]; then return 1
  fi
  if [ "$security" = tls ]; then
    sni="${sni:-$host}"
    valid_host "$sni" || return 1
  elif [ "$security" = none ] && [[ -n "$fp" || -n "$sni" ]]; then return 1
  fi
  if [ "$type" = ws ]; then
    [ -z "$svc" ] || return 1
    path="${path:-/}"; valid_path "$path" || return 1
    hosthdr="${hosthdr:-${sni:-$host}}"; valid_host "$hosthdr" || return 1
  elif [ "$type" = grpc ]; then
    [[ -z "$path" && -z "$hosthdr" ]] || return 1
    valid_service "$svc" || return 1
  else
    [[ -z "$path" && -z "$hosthdr" && -z "$svc" ]] || return 1
  fi
  outbound=$(jq -n --arg host "$host" --argjson port "$port" --arg uuid "$uuid" --arg security "$security" \
    --arg type "$type" --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg flow "$flow" --arg fp "$fp" \
    --arg path "$path" --arg hosthdr "$hosthdr" --arg svc "$svc" --argjson insecure "$insecure" '
    {type:"vless", tag:"", server:$host, server_port:$port, uuid:$uuid}
    + (if $flow != "" then {flow:$flow} else {} end)
    + (if $security=="reality" then
      {tls:{enabled:true, server_name:$sni, utls:{enabled:true, fingerprint:(if $fp == "" then "chrome" else $fp end)}, reality:{enabled:true, public_key:$pbk, short_id:$sid}}}
      elif $security=="tls" then {tls: ({enabled:true, server_name:$sni, insecure:$insecure} + (if $fp != "" then {utls:{enabled:true, fingerprint:$fp}} else {} end))} else {} end)
    + (if $type=="ws" then {transport:{type:"ws", path:$path, headers:{Host:$hosthdr}}}
      elif $type=="grpc" then {transport:{type:"grpc", service_name:$svc}} else {} end)') || return 1
  validate_outbound "$outbound" || return 1
  printf '%s' "$outbound"
}

parse_ss_link() { # 回显 outbound json
  local link="$1" rest cred hostport method pw host port dec suffix query pair key value outbound
  local -a query_pairs=()
  [[ "$link" == ss://* ]] || return 1
  [[ ${#link} -le 65536 && "$link" != *[[:cntrl:]]* ]] || return 1
  rest="${link#ss://}"; rest="${rest%%#*}"
  query=''; case "$rest" in *\?*) query="${rest#*\?}" ;; esac
  IFS='&' read -r -a query_pairs <<<"$query"
  for pair in "${query_pairs[@]}"; do
    [[ -n "$pair" && "$pair" == *=* ]] || return 1
    key=$(urldecode "${pair%%=*}") || return 1
    value=$(urldecode "${pair#*=}") || return 1
    # SIP002 允许忽略未知参数，但插件会改变传输，必须明确拒绝。
    [[ -n "$key" && "$key" != plugin ]] || return 1
  done
  rest="${rest%%\?*}"
  rest="${rest%/}"
  if [[ "$rest" == *@* ]]; then
    [[ "${rest#*@}" != *@* ]] || return 1
    cred="${rest%%@*}"; hostport="${rest#*@}"
    if [[ "$cred" == *":"* ]]; then method=$(urldecode "${cred%%:*}") || return 1; pw=$(urldecode "${cred#*:}") || return 1
    else dec=$(b64d "$cred") || return 1; [[ "$dec" == *:* ]] || return 1; method="${dec%%:*}"; pw="${dec#*:}"; fi
  else
    dec=$(b64d "$rest") || return 1; [[ "$dec" == *@* ]] || return 1
    cred="${dec%%@*}"; hostport="${dec#*@}"
    [[ "$cred" == *:* ]] || return 1; method="${cred%%:*}"; pw="${cred#*:}"
  fi
  if [[ "$hostport" == "["* ]]; then
    [[ "$hostport" == *"]"* ]] || return 1
    host="${hostport#\[}"; host="${host%%\]*}"; suffix="${hostport#*\]}"
    valid_ipv6 "$host" || return 1
    case "$suffix" in "") port="" ;; :*) port="${suffix#:}"; [[ -n "$port" ]] || return 1 ;; *) return 1 ;; esac
  elif [[ "$hostport" == *":"* ]]; then
    host="${hostport%:*}"; port="${hostport##*:}"
    [[ "$host" != *:* && -n "$port" ]] || return 1
  else host="$hostport"; port=""; fi
  port="${port:-8388}"; valid_host "$host" && valid_port "$port" || return 1; port=$((10#$port))
  [[ -n "$pw" ]] || return 1
  case "$method" in aes-128-gcm|aes-256-gcm|chacha20-ietf-poly1305|xchacha20-ietf-poly1305|2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;; *) return 1 ;; esac
  outbound=$(jq -n --arg host "$host" --argjson port "$port" --arg method "$method" --arg pw "$pw" \
    '{type:"shadowsocks", tag:"", server:$host, server_port:$port, method:$method, password:$pw}') || return 1
  validate_outbound "$outbound" || return 1
  printf '%s' "$outbound"
}

ask_proxy_auth() { # <socks|http>: 无认证时两项均为空，认证参数作为一个整体重试
  local kind="$1" username password bytes
  case "$kind" in socks | http) ;; *)
    err "代理认证类型无效"
    return 1
    ;;
  esac
  while true; do
    username=$(ask "用户名 (可空): " "") || return 1
    if [ "$kind" = socks ]; then
      bytes=$(jq -nr --arg value "$username" '$value | utf8bytelength') || return 1
      if [ "$bytes" -gt 255 ]; then
        err "SOCKS 用户名不能超过 255 字节，请重新输入"
        continue
      fi
    fi
    password=$(ask "密码 (可空): " "") || return 1
    if [ -z "$username" ] && [ -z "$password" ]; then
      printf '%s' '{}'
      return 0
    fi
    if [ -z "$username" ] || [ -z "$password" ]; then
      err "代理认证需要同时填写用户名和密码；无认证请将两项都留空。请重新输入认证信息"
      continue
    fi
    if [ "$kind" = socks ]; then
      bytes=$(jq -nr --arg value "$password" '$value | utf8bytelength') || return 1
      if [ "$bytes" -gt 255 ]; then
        err "SOCKS 密码不能超过 255 字节，请重新输入认证信息"
        continue
      fi
    fi
    jq -cn --arg username "$username" --arg password "$password" '{username:$username,password:$password}'
    return
  done
}

third_party_import() {
  init_state || return 1
  [ -x "$SB_BIN" ] || {
    warn "核心未安装, 先用主菜单 [15] 安装"
    return
  }
  say "支持: [1] vless:// 链接 [2] ss:// 链接 [3] 手动 SOCKS5 [4] 手动 HTTP(S) 代理" >&2
  local c link outbound auth
  c=$(ask "选择导入方式 [0 取消]: " "0") || return 1
  case "$c" in
  1)
    link=$(ask "粘贴 vless:// 链接: " "") || return 1
    outbound=$(parse_vless_link "$link")
    ;;
  2)
    link=$(ask "粘贴 ss:// 链接: " "") || return 1
    if printf '%s' "$link" | grep -q '[?&]plugin='; then
      err "带 plugin 的 SS 链接不受支持 (ShadowTLS/混淆插件请改用本机节点创建)"
      return 1
    fi
    outbound=$(parse_ss_link "$link")
    ;;
  3)
    local h p
    h=$(ask "服务器地址: " "") || return 1
    p=$(ask "端口 [1080]: " "1080") || return 1
    auth=$(ask_proxy_auth socks) || return 1
    outbound=$(jq -n --arg h "$h" --argjson p "$p" --argjson auth "$auth" '
{type:"socks", tag:"", server:$h, server_port:$p, version:"5"}
+ $auth') || return 1
    ;;
  4)
    local h p tls
    h=$(ask "服务器地址: " "") || return 1
    p=$(ask "端口 [8080]: " "8080") || return 1
    auth=$(ask_proxy_auth http) || return 1
    tls=$(ask "启用 TLS (HTTPS 代理)? (y/N): " "n") || return 1
    outbound=$(jq -n --arg h "$h" --argjson p "$p" --argjson auth "$auth" --arg tls "$tls" '
{type:"http", tag:"", server:$h, server_port:$p}
+ $auth
+ (if $tls == "y" then {tls:{enabled:true, server_name:$h, insecure:false}} else {} end)') || return 1
    ;;
  *) return ;;
  esac
  validate_outbound "$outbound" || {
    err "解析失败或参数不合法 (地址/端口/认证/传输字段)，未保存；请重新输入"
    return 1
  }
  say "已解析落地: $(jq -c '{type, server, server_port}' <<<"$outbound")" >&2
  relay_add_with_outbound "$outbound"
}

relay_list() {
init_state || return 1
local rn; rn=$(jq '.routes|length' "$RELAY")
[ "$rn" = 0 ] && { say "暂无中转链路"; return;}
jq -r '.routes | to_entries[] |
" [\(.key+1)] \(.value.name): 入口 \(.value.inbound.listen_port) (\(.value.share.proto)) -> \(.value.outbound.type) \(.value.outbound.server):\(.value.outbound.server_port)"' "$RELAY"
}

relay_delete() {
init_state || return 1; relay_list
local idx n row name port answer
n=$(jq '.routes|length' "$RELAY"); [ "$n" -gt 0 ] || return
idx=$(ask "输入要删除的链路序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && return
n=$(jq '.routes|length' "$RELAY"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; return 1;}
row=$(jq -c --argjson i "$((idx-1))" '.routes[$i]' "$RELAY")
name=$(jq -r '.name' <<<"$row"); port=$(jq -r '.inbound.listen_port' <<<"$row")
answer=$(ask "确认删除中转链路「$name」（入口端口 $port）? (y/N): " "n") || return 1
[ "$answer" = "y" ] || { say "已取消删除"; return; }
backup_state "$RELAY" || { err "无法创建状态备份"; return 1; }
if ! jq --argjson i "$((idx-1))" 'del(.routes[$i])' "$RELAY" | atomic_write "$RELAY"; then restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; return 1; fi
if rebuild_config; then rm -f "$RELAY.bak"; write_clash_yaml || warn "中转已删除，但 Clash 文件未更新"; ok "已删除"
else restore_state "$RELAY.bak" "$RELAY"; err "删除失败, 已回滚"; return 1; fi
}

relay_change_port() {
init_state || return 1; relay_list
local idx n port
n=$(jq '.routes|length' "$RELAY"); [ "$n" -gt 0 ] || return
idx=$(ask "输入链路序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && return
n=$(jq '.routes|length' "$RELAY"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; return 1;}
port=$(ask_port "新监听端口: " "" "$(jq -r --argjson i "$((idx-1))" '.routes[$i].inbound.tag' "$RELAY")") || return 1
backup_state "$RELAY" || { err "无法创建状态备份"; return 1; }
if ! jq --argjson i "$((idx-1))" --argjson p "$port" '.routes[$i].inbound.listen_port = $p' "$RELAY" | atomic_write "$RELAY"; then restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; return 1; fi
if rebuild_config; then rm -f "$RELAY.bak"; write_clash_yaml || warn "中转端口已修改，但 Clash 文件未更新"; ok "已修改"
else restore_state "$RELAY.bak" "$RELAY"; err "修改失败, 已回滚"; return 1; fi
}

relay_clear() {
init_state || return 1
local rn; rn=$(jq '.routes|length' "$RELAY")
[ "$rn" -gt 0 ] || { say "暂无中转链路可清空"; return; }
local a; a=$(ask "确认清空全部中转配置? (y/N): " "n") || return 1; [ "$a" = "y" ] || return
backup_state "$RELAY" || { err "无法创建状态备份"; return 1; }
if ! jq '.routes = []' "$RELAY" | atomic_write "$RELAY"; then restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; return 1; fi
if rebuild_config; then rm -f "$RELAY.bak"; write_clash_yaml || warn "中转已清空，但 Clash 文件未更新"; ok "已清空"
else restore_state "$RELAY.bak" "$RELAY"; err "清空失败, 已回滚"; return 1; fi
}

# ---------- 端口转发 (sing-box direct 入站, TCP/UDP) ----------
forward_menu() {
  init_state || return 1
  while true; do
    local cnt eng
    cnt=$(jq '.forwards|length' "$RELAY")
    eng=$(jq -r '.fw_engine // "sing-box"' "$META")
    cat >&2 <<EOF

  【端口转发管理】 (当前规则: $cnt 条, 引擎: $eng)
    [1] 添加转发规则
    [2] 查看当前转发规则
    [3] 修改转发规则
    [4] 删除转发规则
    [5] 切换转发引擎
    [6] 清空所有转发规则
    [0] 返回上级菜单
EOF
    local c; c=$(ask "转发菜单选项 [0]: " "0") || return 1
    case "$c" in
      1) local h p lp net tag
         h=$(ask "目标地址 (IP/域名): " "") || return 1; [ -n "$h" ] || continue
         p=$(ask "目标端口: " "") || return 1; lp=$(ask_port "本机监听端口 [随机]: " "$(rand_port)") || return 1
         net=$(ask "协议 [1]TCP+UDP [2]TCP [3]UDP: " "1") || return 1
         case "$net" in 2) net="tcp" ;; 3) net="udp" ;; *) net="tcp_and_udp" ;; esac
         check_port_free "$lp" || continue
         tag="fwd-$lp"
         backup_state "$RELAY" || continue
         jq --arg tag "$tag" --argjson lp "$lp" --arg h "$h" --argjson p "$p" --arg net "$net" \
           '.forwards += [{tag:$tag, listen_port:$lp, target_host:$h, target_port:$p, network:$net}]' \
           "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; }
         if rebuild_config; then rm -f "$RELAY.bak"; ok "转发已添加: :$lp -> $h:$p ($net)"
         else restore_state "$RELAY.bak" "$RELAY"; err "已回滚转发状态"; fi ;;
      2) [ "$cnt" -gt 0 ] && jq -r '.forwards | to_entries[] | "  [\(.key+1)] :\(.value.listen_port) -> \(.value.target_host):\(.value.target_port) (\(.value.network))"' "$RELAY" || say "暂无转发规则" ;;
      3) local idx n what v
         [ "$cnt" -gt 0 ] || { say "暂无转发规则可修改"; continue; }
         jq -r '.forwards | to_entries[] | "  [\(.key+1)] :\(.value.listen_port) -> \(.value.target_host):\(.value.target_port) (\(.value.network))"' "$RELAY" >&2
         idx=$(ask "输入要修改的转发序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && continue
         n=$(jq '.forwards|length' "$RELAY"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; continue; }
         what=$(ask "[1] 目标地址  [2] 目标端口  [3] 监听端口  [4] 协议  [0] 取消: " "0") || return 1
         case "$what" in
           1) v=$(ask "新目标地址: " "") || return 1
              backup_state "$RELAY" || continue
              jq --argjson i "$((idx-1))" --arg v "$v" '.forwards[$i].target_host = $v' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; } ;;
           2) v=$(ask "新目标端口: " "") || return 1
              backup_state "$RELAY" || continue
              jq --argjson i "$((idx-1))" --argjson v "$v" '.forwards[$i].target_port = $v' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; } ;;
           3) v=$(ask_port "新监听端口: " "" "$(jq -r --argjson i "$((idx-1))" '.forwards[$i].tag' "$RELAY")") || return 1
              backup_state "$RELAY" || continue
              jq --argjson i "$((idx-1))" --argjson v "$v" '.forwards[$i].listen_port = $v | .forwards[$i].tag = "fwd-\($v)"' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; } ;;
           4) v=$(ask "协议 [1]TCP+UDP [2]TCP [3]UDP: " "1") || return 1
              backup_state "$RELAY" || continue
              case "$v" in 2) v="tcp" ;; 3) v="udp" ;; *) v="tcp_and_udp" ;; esac
              jq --argjson i "$((idx-1))" --arg v "$v" '.forwards[$i].network = $v' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; } ;;
           *) continue ;;
         esac
         if rebuild_config; then rm -f "$RELAY.bak"; ok "已修改"; else restore_state "$RELAY.bak" "$RELAY"; err "已回滚"; fi ;;
      4) local idx n
         [ "$cnt" -gt 0 ] || { say "暂无转发规则可删除"; continue; }
         jq -r '.forwards | to_entries[] | "  [\(.key+1)] :\(.value.listen_port) -> \(.value.target_host):\(.value.target_port)"' "$RELAY" >&2
         idx=$(ask "删除序号 [0 取消]: " "0") || return 1; [ "$idx" = "0" ] && continue
         n=$(jq '.forwards|length' "$RELAY"); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || { err "序号无效"; continue; }
         local row name port answer
         row=$(jq -c --argjson i "$((idx-1))" '.forwards[$i]' "$RELAY")
         name=$(jq -r '.target_host' <<<"$row"); port=$(jq -r '.listen_port' <<<"$row")
         answer=$(ask "确认删除转发规则「:$port -> $name」? (y/N): " "n") || return 1
         [ "$answer" = "y" ] || { say "已取消删除"; continue; }
         backup_state "$RELAY" || continue
         jq --argjson i "$((idx-1))" 'del(.forwards[$i])' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; }
         if rebuild_config; then rm -f "$RELAY.bak"; ok "转发规则已删除"; else restore_state "$RELAY.bak" "$RELAY"; err "已回滚"; fi ;;
      5) engine_switch ;;
      6) [ "$cnt" -gt 0 ] || { say "当前没有转发规则"; continue; }
         local a; a=$(ask "确认清空全部转发规则? (y/N): " "n") || return 1; [ "$a" = "y" ] || continue
         backup_state "$RELAY" || continue
         jq '.forwards = []' "$RELAY" | atomic_write "$RELAY" || { restore_state "$RELAY.bak" "$RELAY"; err "状态写入失败，已回滚"; continue; }
         if rebuild_config; then rm -f "$RELAY.bak"; ok "转发规则已清空"; else restore_state "$RELAY.bak" "$RELAY"; err "已回滚"; fi ;;
      0) return ;;
    esac
  done
}

menu_relay() {
while true; do
cat >&2 <<'EOF'



[1] 落地机: 生成落地 Token (SS+ShadowTLS 不支持导出)
[2] 中转机: 通过 Token 导入规则
[3] 中转机: 导入第三方节点

[4] 查看当前中转链路
[5] 删除指定中转路由
[6] 修改中转监听端口
[7] 清空所有中转配置

[8] 端口转发管理
[0] 返回主菜单
EOF
local c; c=$(ask "中转菜单选项 [0]: " "0") || return 1
case "$c" in
1) token_export;; 2) token_import;; 3) third_party_import;;
4) relay_list;; 5) relay_delete;; 6) relay_change_port;;
7) relay_clear;; 8) forward_menu;; 0) return;;
*) warn "无效选项";;
esac
done
}

# ---------- 服务控制 ----------
menu_service() { # <action>
case "$1" in
restart)
  if [ -n "$ROOT" ]; then warn "沙盒模式：未执行 systemctl restart，服务状态未验证"; return 0; fi
  if svc restart && [ "$(svc_state)" = "active" ]; then ok "sing-box 已重启并确认处于 active 状态"
  else err "sing-box 重启或运行状态验证失败；请查看 systemctl status sing-box"; return 1; fi ;;
stop)
  if [ -n "$ROOT" ]; then warn "沙盒模式：未执行 systemctl stop，服务状态未改变"; return 0; fi
  if svc stop; then
    local state; state=$(svc_state)
    case "$state" in inactive|dead) ok "sing-box 已停止并确认未运行";; *) err "停止命令已返回，但服务状态为 $state；请查看 systemctl status sing-box"; return 1;; esac
  else err "sing-box 停止失败；请查看 systemctl status sing-box"; return 1; fi ;;
status)
say "sing-box: $(svc_state) 版本: $(core_version)"
say "节点数: $(jq '.nodes|length' "$NODES" 2>/dev/null || echo 0) 中转链路: $(jq '.routes|length' "$RELAY" 2>/dev/null || echo 0) 端口转发: $(jq '.forwards|length' "$RELAY" 2>/dev/null || echo 0)"
[ -z "$ROOT" ] && ss -tulnp 2>/dev/null | grep -E 'sing-box' || true;;
log) [ -n "$ROOT" ] && { say "(沙盒模式无日志)"; return;}; journalctl -u sing-box -n 100 -f;;
esac
}

cron_read() {
  local cron_user cron_error cron_table cron_diagnostic cron_status=0
  cron_user=$(LC_ALL=C id -un 2>/dev/null) || {
    err "无法确认定时任务所属用户，未修改 crontab"
    return 1
  }
  cron_error=$(mktemp "${TMPDIR:-/tmp}/sbm-cron-stderr.XXXXXX") || {
    err "无法创建私密临时文件，未修改 crontab"
    return 1
  }
  if ! chmod 600 "$cron_error"; then
    rm -f -- "$cron_error"
    err "无法保护定时任务读取诊断，未修改 crontab"
    return 1
  fi
  if cron_table=$(LC_ALL=C crontab -l 2>"$cron_error"); then
    cron_status=0
  else
    cron_status=$?
  fi
  cron_diagnostic=$(<"$cron_error")
  rm -f -- "$cron_error" || {
    err "无法清理定时任务诊断临时文件，未修改 crontab"
    return 1
  }
  if [ "$cron_status" = 0 ]; then
    printf '%s' "$cron_table"
    return 0
  fi
  # Cronie and Vixie cron report an absent table with this exact C-locale message.
  if [ "$cron_status" = 1 ] && [ -z "$cron_table" ] && [ "$cron_diagnostic" = "no crontab for $cron_user" ]; then
    return 0
  fi
  err "无法读取现有 crontab（退出码 $cron_status），未修改任务；请检查 cron 服务、访问权限或磁盘状态后重试"
  return 1
}
sched_restart() {
  need_root
  [ -z "$ROOT" ] || {
    err "沙盒模式不能修改主机定时任务"
    return 1
  }
  has crontab || {
    err "缺少 crontab，请安装 cron 后重试"
    return 1
  }
  local a cron_table cron_remaining had_owned=0
  local line='0 4 * * * /usr/bin/systemctl restart sing-box'
  cron_table=$(cron_read) || return 1
  if grep -Fxq -- "$line" <<<"$cron_table"; then
    say "当前: 每天 04:00 重启" >&2
  else say "当前: 未设置" >&2; fi
  a=$(ask "[1] 每天 04:00 重启 [2] 取消定时重启 [0] 返回: " "0") || return 1
  case "$a" in
    1)
      cron_table=$(cron_read) || return 1
      if grep -Fxq -- "$line" <<<"$cron_table"; then
        warn "已有完全相同的定时任务，未新增或接管该任务"
        return
      fi
      if [ -e "$ETC/.cron-restart" ] || [ -L "$ETC/.cron-restart" ]; then
        if ! owned_has 'etc/sbm/.cron-restart' || [ ! -f "$ETC/.cron-restart" ] || [ -L "$ETC/.cron-restart" ]; then
          err "定时重启标记不属于 SBM 或不是普通文件，拒绝覆盖"
          return 1
        fi
      fi
      if owned_has 'etc/sbm/.cron-restart'; then had_owned=1; fi
      record_owned 'etc/sbm/.cron-restart' || return 1
      if ! printf 'created-by-sbm\n' | atomic_write "$ETC/.cron-restart"; then
        if [ "$had_owned" = 0 ]; then unrecord_owned 'etc/sbm/.cron-restart' || err "所有权标记清理失败"; fi
        err "无法写入定时重启标记，未修改 crontab"
        return 1
      fi
      if {
        if [ -n "$cron_table" ]; then printf '%s\n' "$cron_table"; fi
        printf '%s\n' "$line"
      } | LC_ALL=C crontab - 2>/dev/null; then
        ok "已设置每天 04:00 重启"
      else
        if [ "$had_owned" = 0 ]; then
          if ! rm -f -- "$ETC/.cron-restart" || ! unrecord_owned 'etc/sbm/.cron-restart'; then err "所有权标记清理失败"; fi
        fi
        err "crontab 写入失败"
        return 1
      fi
      ;;
    2)
      if ! owned_has 'etc/sbm/.cron-restart' || [ ! -f "$ETC/.cron-restart" ] || [ -L "$ETC/.cron-restart" ]; then
        err "没有有效的 SBM 定时任务标记，未修改现有 crontab"
        return 1
      fi
      cron_table=$(cron_read) || return 1
      if grep -Fxq -- "$line" <<<"$cron_table"; then
        cron_remaining=$(printf '%s\n' "$cron_table" | awk -v line="$line" '$0 != line') || {
          err "无法准备定时任务清理，已保留原任务与状态"
          return 1
        }
        { if [ -n "$cron_remaining" ]; then printf '%s\n' "$cron_remaining"; fi; } | LC_ALL=C crontab - 2>/dev/null || {
          err "crontab 写入失败，已保留定时任务标记"
          return 1
        }
      fi
      if ! rm -f -- "$ETC/.cron-restart" || ! unrecord_owned 'etc/sbm/.cron-restart'; then
        err "定时任务已清理，但所有权标记清理失败"
        return 1
      fi
      ok "已取消"
      ;;
  esac
}

time_check() {
say "系统时间: $(date '+%F %T %Z') UTC: $(date -u '+%F %T')"
if [ -z "$ROOT" ] && has timedatectl; then timedatectl 2>/dev/null | grep -E 'synchronized|NTP service' || true; fi
local a; a=$(ask "尝试校时 (重启 timesyncd)? (y/N): " "n") || return 1
if [ "$a" = "y" ] && [ -z "$ROOT" ];  then
systemctl restart systemd-timesyncd 2>/dev/null && ok "已触发校时" || warn "校时失败, 可考虑安装 chrony"
fi
}

dns_menu() {
init_state || return 1
say "当前 DNS: $(jq -r .dns "$META") (cf=Cloudflare, google=Google, ali=阿里)" >&2
local c; c=$(ask "[1] Cloudflare [2] Google [3] 阿里 [0] 返回: " "0") || return 1
[ "$c" = "0" ] && return
backup_state "$META" || return 1
case "$c" in
1) jq '.dns="cf"' "$META" | atomic_write "$META" || { restore_state "$META.bak" "$META"; err "DNS 状态写入失败，已回滚"; return 1; };;
2) jq '.dns="google"' "$META" | atomic_write "$META" || { restore_state "$META.bak" "$META"; err "DNS 状态写入失败，已回滚"; return 1; };;
3) jq '.dns="ali"' "$META" | atomic_write "$META" || { restore_state "$META.bak" "$META"; err "DNS 状态写入失败，已回滚"; return 1; };;
*) return;;
esac
if rebuild_config; then rm -f "$META.bak"; ok "DNS 已更新"
else restore_state "$META.bak" "$META"; err "DNS 更新失败, 已回滚"; return 1; fi
}

config_check() {
init_state || return 1
[ -x "$SB_BIN" ] || { warn "核心未安装"; return 1;}
if [ -f "$CONF" ] && "$SB_BIN" check -c "$CONF"; then
  ok "本机 sing-box 配置格式校验通过"
  warn "此项不验证公网客户端可达性、云防火墙或运营商路径"
else err "配置校验失败或配置不存在"; return 1; fi
}

not_in_v1() { warn "该功能暂未实现（规划中）: $1";}

core_check_update() { # 仅查询官方最新版本, 不下载不安装
  install_deps || return 1
  local rel latest cur
  rel=$(curl -fsSL --max-time 20 https://api.github.com/repos/SagerNet/sing-box/releases/latest) || { err "获取官方版本失败"; return 1; }
  latest=$(printf '%s' "$rel" | jq -r '.tag_name' | sed 's/^v//')
  cur=$(core_version)
  say "当前版本: ${cur:-未安装}  官方最新: ${latest:-未知}"
  if [ -n "$cur" ] && [ "$cur" = "$latest" ]; then ok "已是最新版"
  elif [ -n "$cur" ]; then warn "有新版本可用, 用主菜单 [15] 安装/更新"; fi
}

# ---------- 主菜单 ----------
main_menu() {
acquire_state_lock || return 1
init_state || return 1
while true; do
local st="未运行" svc
svc=$(svc_state)
case "$svc" in active) st="${C_G}运行中${C_R}";; 沙盒) st="沙盒模式（服务控制未执行）";; esac
cat >&2 <<EOF

sbm v$VER — sing-box 管理 (Muse 编写, 无自更新/无回传)
输入错误会要求重输；回车使用默认值，/cancel 取消当前操作，Ctrl+D 结束输入。
系统版本: $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}")
sing-box: $(core_version || echo 未安装)  服务: $st


【节点】
[1] 添加节点   [3] 查看节点链接   [4] 删除节点   [5] 修改节点

【服务】
[6] 重启服务 [7] 停止服务
[8] 查看运行状态 [9] 查看实时日志
[10] 定时重启设置 [11] 时间诊断/校时

【配置与系统】
[12] 检查配置文件 [13] 检查 Sing-box 新版本 (仅检查)
[14] DNS 设置
[15] 安装/更新 Sing-box 核心
[17] 卸载

【中转与扩展】
[18] 落地/中转/第三方节点导入/端口转发
[2] Argo 隧道节点（暂未实现）
[16] 安装/更新 Xray 核心（暂未实现）
[19] Xray 节点管理（暂未实现）
[0] 退出
EOF
local c; c=$(ask "主菜单选项 [0]: " "0") || return 1
case "$c" in
1) node_add;; 2) not_in_v1 "Argo 隧道节点";;
3) node_list_links;; 4) node_delete;;
5) node_modify;;
6) menu_service restart;; 7) menu_service stop;;
8) menu_service status;; 9) menu_service log;;
10) sched_restart;; 11) time_check;;
12) config_check;; 13) core_check_update;;
14) dns_menu;;
15) core_install;; 16) not_in_v1 "Xray 核心";;
17) core_uninstall;;
18) menu_relay;; 19) not_in_v1 "Xray 节点管理";;
0) say "再见"; return 0;;
*) warn "无效选项";;
esac
done
}

# ---------- 入口 ----------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
case "${1:-}" in
--install-self)
need_root
acquire_state_lock || exit 1
if { [ -e "$SB_LINK" ] || [ -L "$SB_LINK" ]; } && ! owned_has 'usr/local/bin/sbm'; then
  err "发现未登记的 sbm 命令文件，拒绝覆盖: $SB_LINK"; exit 1
fi
mark_owned_if_new 'usr/local/bin/sbm' "$SB_LINK" || exit 1
mkdir -p "${SB_LINK%/*}" || { err "无法创建命令安装目录"; exit 1; }
local_tmp=$(mktemp "${SB_LINK}.XXXXXX") || { err "无法创建 sbm 命令临时文件"; exit 1; }
install -m 755 "$0" "$local_tmp" && mv -f "$local_tmp" "$SB_LINK" || { rm -f "$local_tmp"; err "命令安装失败"; exit 1; }
ok "已安装为命令: sbm (以后直接运行 sbm)"
;;
check) acquire_state_lock && init_state && rebuild_config;;
version) say "sbm v$VER";;
*) install_deps >/dev/null 2>&1 || true
   if ! has jq || ! has curl || ! has openssl; then
     err "依赖缺失 (需要 jq / curl / openssl), 自动安装失败, 请手动安装后重试"; exit 1
   fi
   main_menu;;
esac
fi
