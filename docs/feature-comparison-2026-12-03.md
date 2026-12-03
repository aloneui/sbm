# SBM 与 singbox-lite 源码功能对比（2026-12-03）

## 对比基线与结论边界

- 上游：`0xdabiaoge/singbox-lite`，固定提交 `a6d062248a00c4af450a3e0446c73fa2878e622f`，提交时间 `2026-11-24T11:43:23+08:00`。核对了 `singbox.sh`、`advanced_relay.sh`、`parser.sh` 和 `xray_manager.sh` 的函数实现与菜单调用，未执行上游脚本。
- 本地：`aloneui/sbm` 工作区，基准提交 `cfceff3c13bd0583e9a37cbbab625c3ed4805712`，包含本轮尚未提交的 WBS 与协议修复。本地证据使用函数名定位，避免本轮新增代码导致行号漂移；下文反映包含输入校验、Token、中转 Clash 和核心升级事务修复的当前工作区，不代表已发布版本。
- 这是**源码功能对比**。有实现不等于所有客户端都兼容，也不等于公网连接、长期稳定性或性能已经验证；功能差距不直接等于违反协议。协议配置问题另见 `protocol-review-2026-12-02.md`。
- “已具备”指核心用途已有实现；“部分支持”指用途已有，但参数、交互或运行保障较少；“缺失”指在所读实现中没有对应功能；“菜单占位”指菜单展示后只提示未实现。

SBM 已覆盖上游主要 sing-box 节点类型、基本中转和双引擎端口转发，但不是上游完整功能的等价实现。差距集中在高级参数、管理流程、系统环境适配和 Argo/Xray 子系统。WBS 是本轮 SBM 新增的独立选项，上游此固定版本没有相同的回环 SNI 过滤拓扑。

## 已具备的主要能力

| 能力 | SBM 实际实现 | 上游源码证据 |
| --- | --- | --- |
| 主要 sing-box 节点 | VLESS TCP Reality Vision、VLESS WS TLS、Trojan WS TLS、VLESS gRPC TLS、AnyTLS、Hysteria2、TUIC v5、VLESS TCP、SOCKS5；见 `build_by_choice()` / `menu_protocols()` | [节点菜单及实际函数调用][u-menu]；[各节点构建器][u-builders] |
| Shadowsocks 基础与组合 | 经典四种、SS2022 三种及 SS2022 + ShadowTLS v3；见 `build_shadowsocks()` / `build_ss_shadowtls()`。Multiplex/Padding 另列缺失项 | [上游 Shadowsocks 菜单与构建][u-ss] |
| Snell | 本地可创建 v5/v6，Token 导出限定 v6；见 `build_snell()`、`node_to_outbound()`。上游此版本主要提供 v6 | [上游 Snell v6][u-snell] |
| 基本节点管理 | 添加、查看 URI/配置行、删除、改名称、改公开端口；见 `node_add()` 至 `node_modify()` | [上游单节点删除][u-delete]；[上游修改菜单][u-modify] |
| sing-box 中转 | 本项目 Token 导出/导入、第三方 VLESS/SS 导入、手动 SOCKS5/HTTP(S)，中转列表、删除、改端口、清空；见 `token_export()`、`third_party_import()`、`relay_*()` | [落地导出][u-token]；[中转构建][u-relay]；[中转管理][u-relay-manage] |
| 端口转发 | sing-box direct 与 nftables 两个引擎，添加/查看/修改/删除/清空/切换；见 `nft_sync()`、`engine_switch()`、`forward_menu()` | [上游端口转发实现][u-forward] |
| 基本运行维护 | 官方核心下载与摘要核对、systemd 服务、启停/状态/日志、配置检查、定时重启、DNS 切换；见 `core_install()`、`write_unit()`、`menu_service()` 等 | [上游核心安装][u-install]；[服务管理][u-services]；[DNS][u-dns-menu]；[定时重启][u-schedule] |
| 普通节点与中转 Clash/Mihomo 输出 | `write_clash_yaml()`以结构化 JSON 输出合法 YAML，合并 `.nodes[]` 与 `.routes[]`；新增/删除/改端口/清空中转后更新文件，并拒绝重复或保留名称 | 上游各节点构建器调用 `_add_node_to_yaml()`，例如 [HY2 输出][u-hy2]；[中转 Clash 管理][u-relay-clash] |

## 本轮已补齐的交互与运行保障

这些内容按当前 SBM 源码重新核对，不再列为待实现差距：

- `ask()`、`ask_name()`、`ask_port()`：选项必须单选；字段错误原地重问；EOF、`/cancel` 中止当前操作；节点和中转名称共同查重并排除客户端保留名称；显示名称可有空格，内部 tag 使用安全字符；占用端口可以重选。
- `parse_vless_link()`、`parse_ss_link()` 与 `validate_outbound()`：严格处理 URI 百分号、Base64、重复/不支持的语义参数、Reality 密钥/Short ID、SS2022 密钥长度及各协议字段白名单；无效链接在链接输入处重试。`ask_proxy_auth()` 将手动 SOCKS/HTTP 的用户名和密码作为一组校验，不完整组合重新输入；SOCKS 认证按 UTF-8 字节数限制。
- `valid_token()`、`token_import()`：格式不完整时不询问密码，完整性/解密/结构/协议检查失败时重新输入；导出前验证 outbound 与加密结果。SBM1 的未认证历史格式仍会提示其限制。
- `write_clash_yaml()` 与中转增删改函数：普通节点和中转共用一个输出，名称冲突或不合法时拒绝产生错误配置。
- `network_sync()`：UFW 的旧受管规则按操作前快照恢复，未受管的既有规则只复用不接管；旧 `both` 记录先展开为 TCP/UDP；nft 和 UFW 共享域名解析结果。规则存在性检查仍有 IPv4/IPv6 家族粒度的限制，也不代表公网可达性。
- `core_apply_candidate()` / `core_rollback_install()`：候选校验、二进制/服务单元/所有权清单快照、原运行状态保留与失败回滚已实现；核心版本锁定仍未提供。

## 部分支持与交互差距

| 项目 | SBM 当前行为 | 上游多出的能力与证据 |
| --- | --- | --- |
| 节点修改 | `node_modify()`只有名称和公开监听端口。中转也主要只改入口端口 | 可改客户端连接地址、认证信息、SNI/证书、Reality 密钥、WS 路径/gRPC 服务名、HY2 混淆/跳跃/客户端带宽等；[修改实现与菜单][u-modify] |
| 客户端连接地址 | `server_ip()`探测公网 IPv4，分享时使用该结果；没有为每个节点保存独立连接域名/IP/IPv6 的入口 | 创建节点可自定义服务器地址；WS/CDN 场景还区分源站监听端口与客户端连接端口；[WS TLS 交互][u-ws]、[Reality 交互][u-reality]。这是连接地址，与 TLS SNI 不是同一个字段 |
| TLS 证书选择 | `make_cert()`生成自签证书，构建器没有“使用自备证书路径”的分支 | WS/gRPC/Trojan WS 等向导支持自签或自备证书，以及 CDN/源站相关配置；[WS TLS][u-ws]、[gRPC/Trojan TLS][u-grpc-trojan]。源码提供的是使用已有证书，不能据此称其自动申请 ACME 证书 |
| 自签证书分享策略 | TLS 分享依靠跳过证书验证相关参数，Clash/Token 也有相应设置；没有证书指纹分享字段 | `_tls_insecure_params()` 优先生成 `pcs`，取不到证书哈希才回退 `insecure=1`；[具体实现][u-tls-link]。这只是两项目生成参数的差异，具体客户端是否接受仍需按版本验证 |
| Hysteria2 | `build_hysteria2()`支持基本节点和可选 Salamander，密码自动生成；无跳跃范围和客户端带宽交互 | 可输入密码、配置跳跃范围，优先 nft redirect，失败时在数量上限内使用多入站监听；另保存/导出客户端 `up/down` 元数据；[HY2 实现][u-hy2]。这些带宽字段不能称为服务端流量配额 |
| 中转入口 | 复用本地 sing-box 协议构建器，包括新增 WBS；创建成功显示入口 URI，并更新统一 Clash 文件 | 可按入口协议使用 sing-box/Xray，包含 XHTTP Reality 和更完整的 CF WS 向导；[中转构建][u-relay]。Xray 和高级 CF 向导仍是差距，中转 Clash 输出已补齐 |
| 第三方导入 | VLESS 与 SS URI，以及手动 SOCKS5/HTTP(S)。没有 HTTP(S) URI 解析或 HTTPS 证书/SNI 检测向导；见 `parse_vless_link()`、`parse_ss_link()`、`third_party_import()` | HTTP/HTTPS URI 与简写解析、HTTPS 证书候选名称检查和明确的验证选择；[HTTP 解析][u-parser-http]、[TLS 检查][u-relay-tls]。但上游解析白名单也有限，**不能说上游支持所有协议导入**；它不提供 Trojan/HY2/TUIC/AnyTLS/VMess URI 解析。SBM 的 VLESS gRPC 与部分 SS 算法导入反而更广；[上游 parser 模式白名单][u-parser-modes] |
| Token 互通 | `SBM2` 使用加密加 HMAC，兼容本项目旧 `SBM1`；`token_export()` / `token_import()` 已先检查公开格式、再校验完整性与解密，结构或协议参数无效时重新输入 | 上游使用 `ENC2:` 及其历史格式；[上游 Token][u-token]。两者格式不互通，不能直接导入对方 Token。这属于格式选择，不应为了照搬而去掉 SBM2 的完整性校验 |
| DNS | `dns_block()` / `dns_menu()`只有 CF/Google/阿里 UDP DNS 预设 | 有系统 local、DoH 预设、自定义 local/UDP/TCP/TLS/HTTPS 与域名 bootstrap、IPv4/IPv6 策略；[配置生成][u-dns-build]、[设置菜单][u-dns-menu] |
| 时间与定时重启 | `time_check()`显示系统时间/同步状态，选择重启 timesyncd；`sched_restart()`固定每天 04:00 cron | 有时间偏差诊断和 sing-box 内置 NTP 补偿；[时间功能][u-time]。重启时间可输入 HH:MM，systemd timer 或 OpenRC 调度；[定时重启][u-schedule] |
| 核心版本策略 | `core_install()` 下载 latest、核对摘要；`core_apply_candidate()` 已检查候选版本与现有配置，快照旧核心/服务单元/所有权清单，失败恢复。原来运行的服务才重启并核验，原来停止的保持停止；部分回滚失败保留快照 | 上游额外提供固定 `1.14.4` 并锁定升级的选择；[安装及二进制事务][u-install]、[升级入口][u-update]。SBM 已补齐核心升级事务，仍未提供固定版本选择/锁定策略 |
| nft 转发的 IPv6、域名与能力探测 | `resolve_forward_targets()` 在一次同步内生成共享 IPv4 解析计划，UFW/nft 使用同一结果；解析失败或 IPv6 目标会拒绝整次应用。IPv6 需选择 sing-box 引擎，没有定时刷新目标地址 | 自动探测 nft 写权限并降级，处理 IPv4/IPv6；域名规则每分钟刷新，解析失败保留原规则；[探测及地址处理][u-forward-detect]、[DNS 定时设置][u-forward-cron]、[刷新实现][u-forward-dns] |
| Snell 客户端输出 | 本地主要给 Surge 配置行、Clash 条目与 v6 Token outbound | 上游额外显示完整 sing-box/v2rayN 客户端 JSON；[Snell 输出][u-snell]。这不是新增 Snell 协议版本 |

## 当前缺失的功能

| 功能 | 上游实际实现 | SBM 判断依据 |
| --- | --- | --- |
| Any-Reality | `_add_anytls()` 可选择 AnyTLS、Any-Reality 或同时创建；`_create_anyreality_node()` 生成 AnyTLS + Reality；[源码][u-anyreality] | `build_anytls()`仅生成普通 TLS，协议菜单无此组合。它是认证/传输组合扩展，不能简单按“又缺一种加密算法”计数 |
| SS2022 Multiplex/Padding | SS 子菜单独立选项；服务端写入 `.multiplex={enabled:true,padding:true}`，客户端写入 `smux`；[构建与客户端输出][u-ss] | `build_shadowsocks()`只有普通算法与 ShadowTLS 分支。准确说法是“本项目尚未提供复用填充组合”，不能写成“sing-box 没有 padding 字段”；这里是 multiplex 下的字段 |
| Argo 完整生命周期 | cloudflared 安装、临时/固定 Token 隧道、VLESS/Trojan WS、查看/删除/启停/日志/保活；[Argo 实现][u-argo] | 主菜单 `[2]` 仅调用 `not_in_v1` |
| Xray 核心与节点管理 | 有核心安装、服务/配置管理和真实节点构建器；含 TCP Reality Vision、纯 TCP、gRPC Reality、XHTTP Reality、Trojan 的 Reality 组合、SS、TLS 传输等；[核心管理][u-xray-core]、[节点菜单][u-xray-menu] | 主菜单 `[16]`、`[19]` 仅调用 `not_in_v1`。上游名为 “H2 TLS” 的一个构建器实际使用 `xhttp` 的 `stream-one`，不能把菜单名当旧版 `network=h2` 实现；[该构建器][u-xray-h2] |
| 批量创建节点 | 支持协议编号列表、端口规划、批次状态快照和失败回滚；[批量创建][u-batch] | `node_add()`一次创建一个；没有批量菜单或调用。上游批量只接受编号 1–10，并排除 WS/Trojan WS/gRPC TLS（2/3/4）；也不含单节点菜单的 Snell（12），不应宣称所有协议都能批量创建 |
| OpenRC / 无 init 的 direct 管理模式 | 检测 systemd/OpenRC/direct 并使用对应服务操作；[检测][u-init]、[管理][u-services] | `write_unit()` / `svc()`依赖 systemd。包管理器识别 Alpine 不等于已具备 OpenRC 服务生命周期 |
| 更完整的系统适配 | 识别 musl 安装包、根据物理/cgroup 内存设置限制等；[安装平台分支][u-install]、[内存处理][u-memory] | 本地核心下载只按架构拼接普通 Linux 包，systemd 内存/运行参数没有上游同等环境分支 |
| 一次删除全部普通节点 | 单独提供删除全部节点和确认流程；[删除全部][u-delete-all] | `node_delete()`只删除一个；清空中转/转发不等同于清空普通节点 |

上游还有脚本自身在线更新流程，见[源码][u-self-update]。SBM 明确选择“无自更新”，这是维护策略差异，**不列为必须补齐的缺陷**。同样，不需要为了功能数量照搬所有组合、默认值或客户端兼容策略。

## 明确的菜单占位

| SBM 主菜单 | 实际行为 | 是否完成 |
| --- | --- | --- |
| `[2] Argo 隧道节点` | `not_in_v1 "Argo 隧道节点"` | 未实现 |
| `[16] 安装/更新 Xray 核心` | `not_in_v1 "Xray 核心"` | 未实现 |
| `[19] Xray 节点管理` | `not_in_v1 "Xray 节点管理"` | 未实现 |

证据：`not_in_v1()`与 `main_menu()`。批量创建只在计划文字中出现，没有对应的已显示菜单入口；它属于缺失功能，不应与这三项菜单占位混为一谈。

## WBS 的交互与上游差异

| 项目 | SBM 新增 WBS | 上游固定版本的 Reality |
| --- | --- | --- |
| 选择入口 | 添加节点 / 中转入口菜单 `[12] VLESS + TCP + Reality + Vision + WBS（SNI 白名单）`；原 `[1]` 保留 | 普通 Reality 节点；未提供同拓扑 WBS 选项 |
| 用户输入 | 普通节点：协议 → 名称 → 公开监听端口 → Reality SNI；中转：名称 → 协议 → 公开监听端口 → Reality SNI | 服务器连接地址、伪装域名、监听端口、节点名称；[Reality 构建][u-reality] |
| 默认值 | 名称与公开端口可用随机默认，SNI 默认 `www.microsoft.com` | 默认伪装域名 `www.analog.com`；这只是两项目交互默认值，不代表任一目标永久可用 |
| 自动生成 | UUID、Reality 密钥对、Short ID，以及 WBS 回环端口和内部 tag | UUID、Reality 密钥对与 Short ID |
| 回落路径 | Reality 握手先发往 `127.0.0.1:内部端口`；内部 direct 只监听回环 TCP。TLS 嗅探后要求 SNI **精确相等**，随后固定路由到同一域名的 443，其他流量拒绝 | sing-box `handshake.server=SNI, server_port=443` 直接连接目标；Xray `_build_reality_stream()` 也用 `dest=SNI:443`；[sing-box 构建][u-reality]、[Xray 构建][u-xray-reality] |
| 客户端使用 | 仍为正常 VLESS TCP Reality Vision，分享中保留该参数组合；WBS 是服务端回落控制方式 | 正常 VLESS TCP Reality Vision |

本地证据：`build_vless_reality_wbs()`、`rebuild_config()`、`menu_protocols()`及 `node_add()` / `relay_add_with_outbound()`。上游四脚本未检出 WBS 名称；更关键的正面证据是两个 Reality 构建器都直接配置远端握手目标，没有本地回环入口与 SNI 白名单规则。

只询问一个 SNI 是当前实现的合理简化：它同时决定白名单和固定目标，避免白名单与实际回落目标不一致。内部端口属于自动分配的实现细节，无需让用户填写。当前也没有独立的多 SNI 白名单、伪装目标 IP 或目标端口交互；如果以后支持这些高级配置，需要一起约束证书、SNI 与目标的关系。

本轮已补齐创建时的说明：SNI 同时充当白名单与固定目标、内部端口无需开放，以及该方法的带宽边界。`valid_domain()` 已拒绝纯 IP、URL、路径和通配符；无效输入会原地重问，EOF 和 `/cancel` 立即退出当前操作，不再用默认值继续生成节点。仍没有自动完成目标 TLS/可达性与 Reality 适用性检测，不能仅凭 `sing-box check` 通过便认定伪装目标可用。

WBS 约束的是未认证连接的伪装回落路径。通过 Reality 认证的正常用户依然可以代理访问其他站点；白名单目标的正常 HTTPS 流量也仍会消耗带宽。因此它不能替代用户配额、限速或抗 DDoS，也不能宣称“完全杜绝偷流量”。

## 后续优化顺序建议

1. 先完善现有路径的可用性：提供独立的客户端连接地址，让证书/伪装目标限制更易理解；可考虑目标适用性诊断，但不能把配置通过当作公网连接成功。
2. 再补管理能力：自备证书路径、更多节点字段修改，以及按需选择的核心版本锁定；保留本轮已经补齐的输入中断处理、共享中转 Clash 输出与升级事务。
3. 按使用需求选择高级参数：Any-Reality、SS Multiplex/Padding、HY2 跳跃、DNS/NTP 与 nft 域名刷新。这些应各自有独立选项、导出和删除/回滚闭环。
4. Argo、Xray、批量创建和 OpenRC 属于完整子系统，适合分别设计、验证；不应为了菜单看起来齐全只添加字段或入口。

## 固定提交源码索引

以下上游链接全部锁定本次读取的提交，不随主分支变化。

[u-menu]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L8834-L8905
[u-builders]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L3968-L5507
[u-ss]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L5171-L5406
[u-snell]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L5452-L5507
[u-delete]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L5730-L5829
[u-delete-all]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L5830-L5943
[u-modify]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L6978-L7432
[u-token]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L1648-L1929
[u-relay]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L2008-L2615
[u-relay-manage]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L2693-L3366
[u-relay-clash]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L884-L994
[u-forward]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L3887-L4744
[u-install]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L1547-L1765
[u-update]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L7592-L7715
[u-services]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L588-L678
[u-ws]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L3968-L4149
[u-reality]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L4798-L4851
[u-grpc-trojan]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L4150-L4506
[u-tls-link]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L136-L173
[u-hy2]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L4900-L5101
[u-parser-http]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/parser.sh#L532-L659
[u-parser-modes]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/parser.sh#L687-L713
[u-relay-tls]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L1374-L1473
[u-dns-build]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L790-L848
[u-dns-menu]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L6055-L6153
[u-time]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L849-L1100
[u-schedule]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L8196-L8414
[u-forward-detect]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L3589-L3756
[u-forward-cron]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L3551-L3564
[u-forward-dns]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/advanced_relay.sh#L4420-L4504
[u-anyreality]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L4629-L4797
[u-argo]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L1767-L3185
[u-xray-core]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/xray_manager.sh#L589-L780
[u-xray-menu]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/xray_manager.sh#L1992-L2035
[u-xray-h2]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/xray_manager.sh#L1535-L1620
[u-xray-reality]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/xray_manager.sh#L1011-L1027
[u-batch]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L8421-L8833
[u-init]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L191-L206
[u-memory]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L1245-L1298
[u-self-update]: https://github.com/0xdabiaoge/singbox-lite/blob/a6d062248a00c4af450a3e0446c73fa2878e622f/singbox.sh#L7433-L7582
