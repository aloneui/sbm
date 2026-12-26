# sbm — sing-box 节点/中转管理脚本

由 Muse 从零编写（不含任何第三方脚本代码）。
版本 v0.7.0，单文件 bash；依赖 jq、curl、openssl、flock（util-linux）与 ss（iproute2），缺项时脚本会尝试通过系统包管理器安装。

## v0.7.0：Snell 官方服务端后端

- Snell 节点默认改用 Surge 官方 `snell-server` 独立进程承载（v4→4.1.1、v5→5.0.1、v6→6.0.0，固定版本从 dl.nssurge.com 下载，不自更新）；sing-box 后端保留作回退（仅 v5/v6）。旧节点无后端标记时仍按 sing-box 后端运行，不自动迁移。
- v5 官方后端同端口监听 TCP+UDP，启用 QUIC Proxy Mode；分享的 Surge 配置行自动带 `block-quic = off`。UFW 同步放行/回收官方节点端口（v5 含 UDP）。
- 官方节点由 sbm 管理独立 systemd 服务与配置（删除节点自动清理，卸载一并回收）；官方服务端为直出进程，不能作中转入口，中转入口的 Snell 固定 sing-box 后端。
- direct 出站默认 `prefer_ipv4`，配置重建不再冲掉该设置。

## v0.6.1：交互校验、导入与运行管理修复

- 输入错误留在当前步骤重输；回车才使用默认值，`/cancel` 或 EOF 中止当前操作。补齐名称重名/保留名称、端口占用、域名/IP、路径转义和手动代理认证组合校验；取消修改不会遗留状态备份。
- Token 在询问口令前检查格式，拒绝损坏盐头、非法 Base64、NUL/控制字符和多份 JSON；SS2022 检查密钥字节数，URI 百分号解码不会误解释反斜杠。
- Clash 导出包含普通节点和中转入口，WBS 可正常导出；历史重复名称或保留名称会明确报错并保留原文件。
- UFW 追踪分开管理 TCP/UDP，补齐缺失规则；不接管用户已有的放行，删除/查询失败不再报告成功。域名转发在一次同步中共享同一解析结果，失败恢复旧规则。
- 修复服务停止误判；核心更新先验证候选版本及现有配置，再替换并按原运行状态处理，失败恢复旧核心/服务文件。卸载拒绝异常追踪文件，回收失败保留记录。
- 自签证书拒绝符号链接，生成失败清理临时文件；配置/节点/中转/DNS 操作失败返回非零状态。

审查与验证状态见 [功能审查记录](docs/functional-review-2026-12-03.md)，与上游固定提交逐项对比见 [功能差异表](docs/feature-comparison-2026-12-03.md)。新增功能不会自动部署到现有服务。

### v0.6.1 验证记录（2026-12-03）

使用本轮新版脚本，在用户授权 VPS 的隔离状态中通过 140 项逻辑回归；真实 sing-box `1.14.4` 接受 21 组服务端与 19 组客户端配置。WBS 的 14 个回环过滤正反例及真实 Reality + Vision 认证代理测试通过。原服务 PID 和监听集合保持不变，测试临时资源由执行器清理；未替换正式服务或发布到 GitHub。

上述服务、防火墙、升级与 cron 逻辑测试使用替身；真实运行测试仅覆盖 WBS 本机回环，不代表所有协议的公网连通性或长期稳定性。主脚本仍有 24 条 ShellCheck 提示和既有格式差异；详细范围、结果及被测脚本摘要见功能审查记录。

## v0.6.0：独立 Reality WBS 选项与协议配置修复

添加节点和中转入口菜单新增 **[12] VLESS + TCP + Reality + Vision + WBS（SNI 白名单）**。
原 **[1] VLESS + TCP + Reality + Vision** 保留，已有节点不会自动迁移。

WBS 参考 [XTLS 的 without being stolen 示例](https://github.com/XTLS/Xray-examples/tree/main/VLESS-TCP-REALITY%20%28without%20being%20stolen%29)，
使用 sing-box 的回环 direct 入站与路由嗅探实现：Reality 伪装握手先进入 `127.0.0.1` 的专用 TCP 端口，
仅成功嗅探到 TLS 且 SNI 精确等于所选伪装域名时，才转发到固定伪装站的 443 端口；其余连接拒绝。
过滤仅作用于伪装握手通道，认证后的代理请求保持正常路由。客户端仍用标准 Reality + Vision 链接、Clash 配置和 Token，无须新协议支持。

这能降低伪装通道被用于其他 SNI 的风险，但白名单站点自身的流量仍会消耗带宽；它不是流量配额、限速或抗 DDoS，不能防止有效节点凭据被分享。
内部入口不向 UFW 申请放行，内部端口/tag 会避开现有节点、中转及转发。删除节点同步移除内部入口与规则。
每次配置重建都会检查 WBS 内部入口、握手目标和保护规则是否完整；缺失或被修改时拒绝应用，保留现有配置。

本次同时修复：

- Hysteria2 Salamander 混淆参数未进入 Token；VLESS gRPC 缺少 Token 导出分支。
- ShadowTLS 作为中转入口时内部入站丢失、认证后路由未匹配 detour tag，以及内部端口不查冲突。
- SOCKS5/Snell 错误要求固定 UDP 监听，导致本机部署核验误报。
- SS2022 分享链接改为 SIP002 要求的凭据编码；节点名称和 WS 路径正确 URI 转义。
- Clash 文件改为结构化 JSON（合法 YAML），保留数字型 short ID、名称及其他字符串的原值。
- 第三方 VLESS TLS 和手动 HTTPS 代理默认验证证书；VLESS 仅在显式 `allowInsecure=1/true` 时跳过验证，Reality short ID 拒绝奇数位十六进制。
- 自签 VLESS WS/gRPC、Trojan WS 链接显式携带 `allowInsecure=1`，与现有 Clash/Token 行为一致。部分客户端可能需手动配置该选项；自签跳过验证仍不具备服务器身份验证，应由使用者了解这一限制。

审查依据、具体问题和本次测试证据见 [协议审查报告](docs/protocol-review-2026-12-02.md)。

### v0.6.0 历史验证记录（2026-12-03 汇总）

用户授权的 Debian 13 VPS、隔离临时状态中，21 项逻辑回归通过；sing-box `1.14.4` 的 21 组服务端配置与 19 组客户端出站配置检查通过。WBS 的 14 个回环 SNI/非 TLS 正反例全部通过，真实 VLESS Reality+Vision 客户端经 SOCKS5 成功访问与伪装目标不同的本地 HTTP 服务。

主脚本及两份 Shell 测试的 Bash 语法检查通过；主脚本仍有 39 条 ShellCheck 提示，提示类型和数量与基线一致，全文件格式检查未通过。上述运行测试全部使用回环链路，未做真实中转落地、所有协议的公网客户端复测、性能测试或长期稳定性测试。测试命令与范围见 [tests/README.md](tests/README.md)。

## 设计原则
1. 核心只从 sing-box 官方 GitHub Release 下载；必须取得 Release API 提供的 SHA-256 摘要并匹配，否则中止安装
2. **脚本永不自更新、无回传配置数据**；除发行版包管理器与官方 Release 外，仅在生成分享链接/Clash 配置时查询公网 IP（api.ipify.org，不发送任何配置）
3. UFW 联动: 配置重建后自动同步防火墙 (放行新节点端口/回收已删端口, sbm 管理的规则记在 /etc/sbm/fw.list)
4. 状态保存在权限收紧的 `/etc/sbm/` 文件中；修改由状态锁串行化，配置以唯一临时文件原子替换。
   每次重建必须通过 `sing-box check`；实机路径还核验 systemd、监听端口与本机防火墙/转发规则。
   这些检查不代表云厂商防火墙、运营商路径或公网客户端连通性已验证。

## 本地安全加固补丁
- 新导出使用 `SBM2` Token（AES-256-CBC/PBKDF2 加密并附 HMAC-SHA256 完整性标签）；旧 `SBM1` 仍可导入，但会提示其未认证。
- VLESS、Shadowsocks 链接及 Token outbound 会验证地址、端口、凭据和传输参数；错误的交互输入会要求重输。
- 敏感状态及 Clash 输出使用严格权限；卸载只删除所有权清单记录的 SBM 文件，并保留其他文件。
- 沙盒测试只证明配置/逻辑路径，不会启动真实服务，也不验证公网可达性。
- CLI 菜单按用途分组、未实现的 v2 项目单独标注；空列表会给出明确提示，删除节点/路由/转发前会二次确认，非终端输出支持纯文本。
- 节点/中转成功提示只报告本机配置、服务及监听检查；外部可达性、云防火墙和运营商/IP 封锁需从公网客户端另行验证。

## v0.5.0 修复（2026-11-24，对照 singbox-lite 功能描述复审）
- 中转列表判断 `[ "$rn"!= 0 ]` 缺空格已修复
- 回滚补全：删除/改名/改端口节点、删除/改端口/清空中转、切换 DNS 失败时均回滚状态；配置通过校验但服务重启失败时自动恢复上一份配置并回滚
- Clash/Mihomo 配置补全：新增 VLESS+gRPC、VLESS+TCP、Snell 条目；Hysteria2 带 Salamander 混淆时写入 obfs 字段；proxy-group 只引用实际生成的节点，不再产生坏配置
- 新增端口冲突检查：新建/修改节点、中转、转发时校验端口合法性与占用（状态内查重 + 系统监听提醒）
- 第三方导入收紧：带 plugin 的 ss:// 链接明确拒绝（不再静默剥离）；vless:// 校验 UUID 格式、Reality 公钥/SNI、WS 路径；地址不带端口时按协议默认端口解析
- 卸载清理补全：回收 UFW 放行/转发规则、定时重启 crontab、nft 服务与规则表、sbm 命令本体
- nft 转发引擎：域名目标在每次同步时解析为 IPv4；v0.6.1 起 IPv6 或解析失败会拒绝应用整次修改并保留旧配置（IPv6 请改用 sing-box 引擎）；切回 sing-box 引擎不再强制关闭 ip_forward（避免误伤 Docker 等）
- 防火墙：当时为 Snell 入站补放行 UDP（v0.6.0 已按真实固定 TCP listener 修正）；SS 加密方式菜单输错不再静默套用默认项
- 主菜单 [13] 改为“检查新版本（仅检查不安装）”，与 [15] 安装/更新不再重复；[9] 日志改为实时跟随
- 落地 Token 菜单标注 SS+ShadowTLS 不支持导出（原“全协议”说法不准确）

## 与上游 singbox-lite 仍存在的差距（诚实标注）
- Any-Reality、SS2022 Multiplex/Padding、OpenRC/direct 运行及 musl/内存适配尚未实现
- Argo 隧道、Xray 双核心、批量创建：仍在 v2 计划，未实现
- 修改节点目前只有改名/改端口；上游可改认证、SNI/证书、Reality 密钥、WS/gRPC 路径、Hysteria2 混淆与带宽
- 暂无自备证书、独立客户端连接地址/端口、核心版本锁定、普通节点一键清空和完整 DNS/NTP 向导
- Hysteria2 无端口跳跃；节点分享地址使用生成时的当前公网 IP，IP 变更后需重新查看链接
- nft 引擎域名目标在同步时解析，无上游的每分钟自动刷新

差异、上游实现范围和固定源码证据见 [完整对比](docs/feature-comparison-2026-12-03.md)。这些缺项未在本轮自动全部引入。

## 开荒脚本（kaihuang/）
本仓库同时收录 VPS 开荒流程脚本，详见 `kaihuang/README.md`：
- 开荒采用 `kaihuang/README.md` 中的手动流程；仓库已移除一键开荒脚本。
- `kaihuang/inspect.sh` — 只读巡检脚本：打印系统/资源/监听端口/服务/Docker/定时任务/登录记录，不做任何修改

## 使用
```bash
bash sbm.sh              # 交互菜单
bash sbm.sh --install-self   # 安装为系统命令 sbm
bash sbm.sh check        # 由状态重建配置并校验
```

## 已实现
- 核心：安装/更新（官方源）、卸载、systemd 服务托管
- 节点：添加/链接查看/删除/改名改端口；12 个主菜单协议选项
  VLESS+Reality+Vision、VLESS+Reality+Vision+WBS、VLESS+WS+TLS、Trojan+WS+TLS、VLESS+gRPC+TLS、AnyTLS、
  Hysteria2（含 Salamander 混淆）、TUIC v5、Shadowsocks（含 2022）、VLESS+TCP、SOCKS5、
  Snell v4/v5/v6（默认官方 snell-server 后端，sing-box 后端作回退；未提供 obfs 配置；Token 仅导出 v6，分享为 Surge 配置行）
- Shadowsocks 全量菜单：经典 4 种（aes-128-gcm / aes-256-gcm / chacha20-ietf-poly1305 /
  xchacha20-ietf-poly1305）+ SS-2022 三种（blake3-aes-128-gcm / blake3-aes-256-gcm /
  blake3-chacha20-poly1305）+ SS-2022+ShadowTLS v3 组合（公开 ShadowTLS 入站 detour
  回环 SS 入站，防火墙只放行公开端口；分享为 SIP002 plugin 链接）。
  注：本项目尚未提供 SS2022 Multiplex/Padding 组合；上游所用字段是 `multiplex.padding`。
- 分享：各协议链接 + Clash/Mihomo YAML（/etc/sing-box/clash.yaml）
- 中转：落地 Token（AES-256-CBC + PBKDF2 加密，口令单独发送）导出/导入；
  第三方 vless://、ss:// 链接导入（带地址/端口/加密方式白名单校验）；手动 SOCKS5/HTTP 落地；
  链路查看/删除/改端口/清空
- 端口转发双引擎：sing-box 引擎（direct 入站）/ nftables 引擎（内核 DNAT+masquerade，
  自动 ip_forward、UFW route 放行、开机自启恢复）；子菜单：添加/查看/修改/删除/切换引擎/清空，
  切换引擎自动迁移现有规则
- 服务：重启/停止/状态/日志、定时重启（cron）、时间诊断/校时、配置检查、DNS 切换（CF/Google/阿里）

## v2 计划
Argo 隧道节点、Xray 核心与节点管理已有标注为未实现的菜单占位；批量创建节点尚无菜单入口。

## 历史测试记录（2026-11-23，非本次复测结果）
历史记录称 11 种协议在真实机器上逐个添加并进行外部客户端验证、出口 IP 正确，其中 Snell v5 当时仅验证入站监听，未测试客户端连接；UFW 自动放行/回收双向验证通过；Token 跨沙盒导入导出闭环通过；
第三方链接导入、垃圾链接拒绝、端口转发、校验失败回滚均验证通过。
v0.4.0 追加实测：ShadowTLS 组合节点客户端连通（出口 IP 正确）；nft 引擎转发经
DNS-over-TCP 端到端验证；引擎双向切换迁移规则、UFW route 放行/回收均通过。

## 稳健性审计（v0.4.1–v0.4.3）
起因：nft 引擎的 UFW route 规则删除语法写错且被静默吞掉，造成追踪状态与实际漂移。
已全面排查同类"静默失败"点并修复：两套防火墙同步（端口规则/route 规则）改为
每次同步先按 `ufw status` 真实状态过滤追踪表、同步后双向核验写回，漂移一轮自愈
（已在实机人为删规则/塞幽灵条目验证）；防火墙同步不再受服务启用状态门控；
依赖安装失败在启动时明确报错退出；服务自启、nft 开机恢复、crontab 写入失败均改为可见告警。
