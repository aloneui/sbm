# SBM 协议配置审查与 Reality WBS 方案

审查开始日期：2026-12-02。基线：`cfceff3c13bd0583e9a37cbbab625c3ed4805712`。审查对象为该提交的 `sbm.sh`，以及本次在工作区进行的协议修复与新增 WBS 选项。下文问题位置均为**基线行号**，避免后续增加代码导致定位混淆。

验证汇总日期：**2026-12-03**。本次已通过 21 项隔离逻辑回归，以及 sing-box `1.14.4` 的 21 组服务端配置检查、19 组客户端出站配置检查。WBS 的 14 个回环 SNI/非 TLS 正反例和完整 VLESS Reality+Vision 认证访问用例通过。主脚本仍有 39 条 ShellCheck 提示，提示类型及数量与基线一致；全文件格式检查未通过。具体证据和限度见“本次验证记录”。

本报告结合源代码、Git 历史、官方协议资料和本次测试结果；基线 README 中的历史测试不作为本次通过证据。报告不记录测试机器地址、账号、密钥、节点认证信息或完整分享链接。

## 协议审查结论

原有 `VLESS + TCP + Reality + Vision` 的基本配置符合 sing-box 对应入站结构：VLESS 用户携带 `xtls-rprx-vision`，Reality 使用服务端私钥、short ID 和伪装握手目标。让 Reality 直接连接伪装站是正常基础用法；没有附加 SNI 过滤，不应单独定性为“违反 Reality 协议”。[1][2]

确认的问题主要发生在分享格式、客户端信任设置、中转组合节点保存、以及监听核验环节。这些环节可能造成“服务端配置合法但导出配置连不上”，或把实际成功监听误判为部署失败。新增 WBS 是独立、可选的服务端保护方式，保留原 `[1]` 节点的握手目标与行为；客户端仍使用标准 VLESS TCP Reality Vision，不需要识别新的传输协议。

## 审查范围与证据边界

检查了全部 `build_*` 入站构建器、`build_by_choice`、`share_link`、`write_clash_yaml`、`node_to_outbound`、`validate_outbound`、`parse_vless_link`、`parse_ss_link`，以及这些函数连接到节点创建/修改/删除、中转保存、配置重建、端口查重、监听核验和 UFW 规则生成的路径。

Git 历史显示，Token 出站转换主体来自 `f6f0fe5`，较严格的出站及链接字段校验来自 `11463a1`。此次使用 `git blame`/`git show` 定位基线行为；没有通过切换、重置或清理工作区来开展审查。

官方实现行为尽量核对 sing-box `v1.14.4` 的固定版本源码。网站文档与 Mihomo 主分支会继续变化，引用表示本次阅读时可见的能力，不保证任意旧客户端都支持。`singbox-lite` 作为用户指定的功能对照来源，其功能说明不替代协议规范，也不证明 SBM 的同名功能已实现或测试通过。[3]

本次范围不构成对核心全部源代码、系统安全、云防火墙、运营商链路、性能或抗攻击能力的完整审计。

## 已确认问题与本次修复

| 编号 | 优先级 | 基线位置 | 触发条件与影响 | 本次修复 |
| --- | --- | --- | --- | --- |
| P-01 | P1 | `parse_vless_link:1617`；手动 HTTPS 导入 `1674` | 第三方 TLS 节点即使未要求跳过证书验证，也被强制写入 `insecure:true`。网络路径攻击者具备冒充落地服务器的机会。 | 第三方 VLESS TLS、手动 HTTPS 默认验证证书；VLESS 仅在 TLS 模式显式 `allowInsecure=1/true` 时跳过验证，拒绝重复或非法值。自签本机节点保留现有兼容设置。 |
| P-02 | P1 | `verify_listeners:565`；`fw_desired:577` | SOCKS5/Snell 被要求在相同固定端口同时监听 TCP 和 UDP。内核的固定入站 listener 实际仅为 TCP，核验可能误报失败并回滚配置。 | 根据真实传输层检查固定 TCP 监听。不能把“能代理 UDP”直接等同于“该入站固定监听 UDP”。 |
| P-03 | P2 | `node_to_outbound:1460–1462`；校验白名单 `1377/1433` | Hysteria2 服务端启用 Salamander 后，Token 出站丢失混淆设置；即使手工补齐，原校验也拒绝 `obfs`。Token 可以成功生成，但落地连接参数不匹配。 | 已同步导出 `obfs.type/password`，仅为 Hysteria2 接受经过结构校验的 Salamander 配置。 |
| P-04 | P2 | `relay_add_with_outbound:1488`；`rebuild_config:470/480` | SS2022 + ShadowTLS 可选作中转入口，但保存和重建均丢弃内部 SS 入站。`detour` 目标不存在。只补内部入站仍不够：认证后 tag 改为内部 SS tag，原路由可能落到默认直连。 | 保留组合节点的额外入站与局部路由；中转业务路由匹配 detour 后的认证入站 tag。WBS 新增的内部入口也必须完整保存、重建与删除。 |
| P-05 | P2 | `share_link:1160–1161/1169–1171` | SS2022 仍把 `method:password` 做 Base64URL，与 SIP002 对 AEAD2022 的格式要求冲突。带 plugin 的地址后缺 `/`；节点名称含空格时也未转义。 | AEAD2022 分别 percent encode method/password；经典 SS 保留其允许的 Base64URL 格式；补齐 plugin 分隔与 URI 名称编码。 |
| P-06 | P2 | `write_clash_yaml:1194` 及各字符串插值；`1219` | `short-id`、名称等作为无引号 YAML 标量写入。`01234567` 可被按八进制整数解析后转换，导致 Reality short ID 改变；`false/null/001` 等名称会触发类型或引用问题。 | 改为 jq 结构化 JSON 输出（合法 YAML），保留所有字符串原值；代理组从实际生成的代理对象构建。 |
| P-07 | P2 | `share_link:1137–1144`，对比 `1196–1200/1452/1456` | VLESS WS、Trojan WS、VLESS gRPC 使用自签证书，但分享链接未表达相应客户端信任设置，Clash/Token 却跳过验证。不同导出路径行为不一致。 | 分享链接增加 `allowInsecure=1`，与现有 Clash/Token 行为一致。不同客户端对 URI 扩展参数的支持仍需分别验证，跳过证书验证的限制没有消失。 |
| P-08 | P2 | `build_ss_shadowtls:1065–1072` | 内部 SS 端口随机选取而不查重，可能撞到已有节点、另一个内部入口或其他系统进程，造成服务重启失败。 | 统一检查普通/中转/额外入站及系统监听；分配回环端口时避开本次公网入口端口。 |
| P-09 | P3 | `node_to_outbound:1445–1474` | VLESS gRPC 可创建且有链接/Clash 导出，但 Token 转换没有该分支，选择后只返回不支持。 | 补齐 gRPC 出站及服务名，验证导出到导入的参数一致性。 |

P-01 的安全影响由 TLS `insecure` 的含义支持：它接受任意服务器证书。原本使用有效证书的第三方落地不应在导入时被自动降级。[2] 本机自签节点的现有跳过验证行为仍是需要说明的限制，不能因为链接修复就视为已经具备服务器身份验证。

P-02 由固定版本的 SOCKS、Snell 入站源码确认：两者建立的固定 listener 均为 `NetworkTCP`。SOCKS5 的 UDP ASSOCIATE 可以动态建立 UDP 通道；Snell 的 UDP 代理能力不要求该固定端口另建 UDP listener。此次修正固定端口核验不等于证明 SOCKS5 UDP 在任意 UFW/云防火墙配置下可用。[4][5]

P-03 对应 Hysteria2 官方的 `obfs` 字段，省略表示关闭混淆。[6] P-04 的 detour 行为可在 sing-box 路由源码中定位：找不到目标入站会报错，找到后会将 `metadata.Inbound` 改成该目标 tag。[7]

P-05 直接对应 SIP002 的 AEAD2022 userinfo 约束与 URI 转义要求。[8] P-06 是对 YAML 解析链的源码分析：Mihomo 使用 go-yaml v3，再用弱类型解码将数字转换为十进制字符串；源码分析本身不是一次实际 Mihomo 加载测试。[9]

## 各协议构建和导出覆盖

以下表格描述已检查的代码路径和本次修复后的能力，实际通过情况以报告末尾的验证记录为准。“标准字段匹配”仅表示没有在已检查部分找到确定错配，不代表全部协议已完成公网连接测试。

| 节点类型 | 构建检查 | 导出与仍需注意的限制 |
| --- | --- | --- |
| VLESS TCP Reality Vision | 标准字段匹配；原配置保留 | 标准 VLESS URI、Clash/Mihomo、Token；客户端须支持 Reality/Vision。伪装站的 TLS 能力与可达性不能由字段检查证明。 |
| VLESS TCP Reality Vision WBS | 新增独立选项 `[12]` | 沿用相同客户端协议与公开端口；WBS 只描述服务端策略。额外回环入口和规则不应进入客户端配置。 |
| VLESS WS TLS | UUID、WS 路径、TLS 字段匹配 | 链接/Clash/Token；现有构建流程是自签证书，信任策略见 P-07。不能仅凭此配置宣称已配置 CDN。 |
| Trojan WS TLS | 密码、WS 路径、TLS 字段匹配 | 链接/Clash/Token；同样受自签证书信任限制。 |
| VLESS gRPC TLS | UUID、gRPC service name、TLS 字段匹配 | 链接/Clash 已有；Token 分支按 P-09 补齐。客户端须支持 gRPC 及对应服务名。 |
| AnyTLS | 密码与 TLS 入站字段匹配 | 链接/Clash/Token；需支持 AnyTLS 的客户端，现有自签信任限制仍在。 |
| Hysteria2 | QUIC/TLS、密码与可选 Salamander 字段匹配 | 链接/Clash 已携带混淆；Token 按 P-03 补齐。端口跳跃及带宽调优不在本次新增范围。 |
| TUIC v5 | UUID、密码、BBR、`h3` ALPN 字段匹配 | 链接/Clash/Token；服务端传输使用 UDP，需实际验证 UDP 路径，仍使用自签证书。 |
| 经典 Shadowsocks | 四种菜单密码算法及凭据字段匹配 | SIP002 链接/Clash/Token；应由客户端确认对应算法支持。 |
| Shadowsocks 2022 | 菜单生成 AES-128 的 16 字节密钥、其余 32 字节密钥 | SIP002 按 P-05 修正；Clash/Token 需保留完整 Base64 密钥字符串。 |
| SS2022 + ShadowTLS v3 | 公网 ShadowTLS detour 到回环 SS 的基本组合成立 | SIP002 plugin 链接/Clash；需客户端支持 ShadowTLS v3。SBM 当前不提供该组合的 Token 出站导出。中转入口与内部端口按 P-04/P-08 修复。 |
| 纯 VLESS TCP | 入站可表达该协议 | 链接/Clash/Token；没有传输加密，不能称为加密节点。某些客户端对公网明文 VLESS 还有额外限制。 |
| SOCKS5 | 用户认证字段匹配 | SOCKS URI/Clash/Token；没有传输加密。固定 TCP 监听核验与 UDP ASSOCIATE 的外部可用性分别验证。 |
| Snell v5/v6 | 服务端版本与 PSK 字段匹配 | Surge 配置行、当前 Mihomo 支持对应版本；SBM Token 仍只导出 v6。v5 的 sing-box 客户端兼容策略未在本次补齐。 |

Mihomo 当前官方说明支持 Snell 1/2/3/4/5/6，UDP 支持 3/4/5/6；v6 的 mode 必须与服务端一致。[10] sing-box 官方出站说明列出 4/6，并说明其 v5 服务端未实现 QUIC 代理模式，TCP 线协议与 v4 等效。[11] 因此“SBM 暂不导出 v5 Token”是当前管理脚本的范围限制，不能据此断言所有 sing-box 客户端均无法连接 v5 服务端。

第三方链接导入是受限子集，不是通用订阅转换器：目前主要接受 VLESS 的指定 TCP/WS/gRPC 组合与无插件 SS。Reality 传输、flow、未知扩展参数和插件受到显式限制。需要新增支持时应连同参数校验和 round-trip 测试一起扩展，不能静默丢弃未知安全字段。

## Reality WBS 新选项

参考 XTLS 官方 “without being stolen” 示例的原则：在 Reality 连接伪装目标的通道上检查 TLS SNI，并限制该通道能够转发的目标。[12] 本项目沿用 sing-box 实现同类策略，不引入 Xray 的 `dokodemo-door` JSON，也不把 Xray 专用字段写入 sing-box 配置。

WBS 在这里是该部署方式的菜单名称，不是新的 VLESS 协议或密码套件。新增选项 `[12]` 显示为 `VLESS + TCP + Reality + Vision + WBS (SNI 白名单)`，原选项 `[1]` 保留。

```mermaid
flowchart LR
    A[公网客户端] --> B[VLESS TCP Reality Vision 入站]
    B -->|认证后的代理请求| C[节点直连或指定中转落地]
    B -->|Reality 伪装握手通道| D[127.0.0.1 专用 TCP direct 入站]
    D --> E[TLS ClientHello 嗅探]
    E -->|TLS 且 SNI 精确匹配| F[固定伪装域名的 443 端口]
    E -->|其他情况| G[拒绝]
```

新增构建器保留标准 VLESS Reality Vision 的用户和密钥字段，仅对**新创建的 WBS 节点**使用下列服务端组织方式：

1. `tls.reality.handshake` 指向 `127.0.0.1` 的独立 TCP 端口。
2. 对应额外 `direct` 入站仅绑定回环地址，不向防火墙申请公网放行；在此入口预先不写固定域名。
3. 第一条局部路由对该内部 tag 执行 `sniff`，仅使用 TLS 嗅探，当前构建器的超时为 2 秒。
4. 第二条规则同时要求该 tag、`protocol:"tls"` 与精确 `domain` 匹配，成功后才使用 `override_address`/`override_port` 转发到配置的伪装域名和 443。
5. 最后一条规则拒绝该内部 tag 的其他连接，防止它落到全局默认直连。
6. 每次重建前核对 WBS 内部入口、回环握手地址/端口、SNI 及完整的三条规则；缺失或修改这些保护字段时拒绝应用并保留现有配置。

采用“嗅探成功后才指定远端目标”的顺序，是为了避免无 SNI 或嗅探失败时，域名匹配误用预设目标域名。精确 `domain` 条件不应替换为不必要的子串或后缀放行。相关配置字段见 sing-box 的 direct 入站、路由动作与路由规则文档。[13]

这些局部规则必须排在一般中转业务路由之前，且只匹配 WBS 内部 tag。认证后的 VLESS 用户访问正常互联网目标时，不应受伪装域名白名单限制。多节点之间需要独立内部 tag 和端口；删除 WBS 节点应同时移除其内部入口与规则，改公网端口不应误改该内部目标。

保护边界如下：

- 可以限制伪装通道被用来连接其他 SNI，降低共享目标地址或 CDN 上其他站点被借用的机会；实际效果必须通过允许/拒绝用例验证。
- 允许的伪装站本身仍可被未认证连接访问，依然消耗带宽。此方法不是流量配额、限速、抗 DDoS 或防扫描保证。
- 已泄露的有效 VLESS 认证信息仍可用于正常代理。WBS 不替代凭据保护，也不阻止获授权用户自行共享节点。
- SNI 是 ClientHello 中的可观察名称，并不等同于验证后续 HTTP Host 或所有应用内容。目标站的同名服务、域名前置行为等决定剩余可利用空间，不能承诺“绝不偷流量”。
- 缺失、无法嗅探或不匹配的 SNI 应拒绝。ECH、非常规 ClientHello、分片和超时等兼容性应在支持的客户端与内核上验证。
- 选择的伪装域名仍需满足 Reality 的握手兼容性和可达性。脚本能生成合法配置，不等于任意填写的域名都适用。

## 本次验证记录（2026-12-03 汇总）

被测 `sbm.sh` SHA-256：`fed641394e385b8d251f329d57823bd539246fc3aa775080c7bb82d7869fa6f0`。本地只读哈希核对与测试副本一致。逻辑回归与真实核心配置检查在用户授权的 Debian 13 VPS、隔离临时 `SBM_ROOT` 中执行，真实核心为 sing-box `1.14.4`；记录日期采用 Asia/Shanghai 时区。这些测试没有替换生产配置或系统服务。

### 配置构建和导出回归

`bash tests/protocols.sh`：**21 项通过，0 项失败**。这组测试用 JSON 检查 stub 替代真实核心，替代公网地址查询、交互和随机值生成，证明状态管理与序列化行为；不能单凭它证明服务启动、握手或公网可达。

| 验证项目 | 本次结果及证据边界 |
| --- | --- |
| 原 Reality 与独立 WBS 选项 | 原构建器行为、独立菜单 `[12]`、标准客户端链接和 Token/Clash 字段断言通过。 |
| WBS 多节点、修改端口、删除、回滚 | 内部入口/规则随状态保留或删除，公网端口修改不误改内部端口，核心检查失败后恢复状态及配置；内部端口不进入防火墙放行列表。以上为逻辑测试，不是实机 UFW 操作验证。 |
| 损坏 WBS 状态 | 删除规则、删除内部入口、修改握手目标、公开内部监听、改变白名单域名、移除 TLS 条件、移除拒绝规则，共 7 种变体均拒绝重建，旧配置保持原样。 |
| Hysteria2 Salamander、VLESS gRPC Token | outbound 保留混淆参数/服务名，并通过字段校验；错误混淆类型或空密码被拒绝。 |
| WBS/ShadowTLS 中转、辅助端口与 tag | 辅助入站和规则保存完整；ShadowTLS 业务路由使用 detour 后的 tag；状态内端口和 tag 冲突用例通过。 |
| SOCKS/Snell 固定 TCP 监听核验 | 模拟 TCP listener 的核验及防火墙协议列表断言通过；本次结果不包括 SOCKS UDP ASSOCIATE 的公网可用性。 |
| SIP002、URI 编码和字符串保真 | SS2022 密钥特殊字符编码及解析往返、ShadowTLS plugin 分隔、含空格名称、前导零 short ID、布尔外观名称均通过序列化断言。 |
| 第三方 TLS 与 Reality short ID | 默认验证证书、显式跳过验证及非法/重复参数拒绝通过；奇数位十六进制 short ID 被拒绝。 |

### 真实核心配置检查

`SBM_TEST_CORE=/绝对路径/sing-box bash tests/core-configs.sh`：**21 组服务端配置、19 组客户端出站配置全部通过 sing-box 1.14.4 的 `check`**。测试使用真实核心生成 UUID/Reality 密钥，并使用 OpenSSL 生成临时自签证书；覆盖 11 个非 Shadowsocks 主菜单选项、8 个 Shadowsocks 子选项，以及 Hysteria2 Salamander 和 Snell v5 两个附加变体，合计 21 组。

19 组客户端检查仅覆盖脚本实际支持的 Token outbound；SS2022+ShadowTLS 和 Snell v5 未导出 Token，未计入客户端通过数量。`check` 只验证配置能被内核接受，没有在这组测试中启动服务或建立协议连接，也不能替代 Mihomo/Surge 加载验证。

### WBS 真实运行检查

命令摘要：`node tests/wbs-runtime.cjs <本次生成的私密配置> <sing-box可执行文件>`。在同一授权 VPS 使用 sing-box `1.14.4` 执行，**退出码 0**；运行脚本 SHA-256 为 `b0bf3597c91e217759e0f2b304722be8be70bfbea38afaafed7f7d1b77305c94`。夹具从本次生成的 WBS 配置提取入站与规则，使用临时密钥和证书，把监听及拨号目标全部改为回环地址，未访问外部服务。

| 实际运行检查 | 结果 |
| --- | --- |
| 内部 direct 入口和外层 Reality 伪装回落，各用精确 SNI 连接 | 两个入口均完成 TLS 并收到本地伪装目标响应。 |
| 两个入口分别发送不同 SNI、仅含子串的 SNI、追加后缀的 SNI、子域名、无 SNI、非 TLS 数据 | 共 12 个反例全部拒绝；目标端连接计数未增加，确认在拨号到伪装目标前拒绝。连同两个正例，共 14 个用例通过。 |
| 真实客户端经 SOCKS5 发起 VLESS Reality+Vision 认证访问 | Chrome 指纹客户端成功到达与伪装目标不同的本地 HTTP 服务，收到预期响应，确认认证后的业务请求未被 SNI 白名单误限。 |

测试夹具最终使用临时 ECDSA 证书。最初的 Ed25519 夹具不兼容所测 Chrome 指纹，修正夹具后完成了上述整组复测；此前失败不作为生产协议故障结论。此次没有测试真实中转落地的数据通道，中转仅有构建、状态保存和路由规则证据。

运行后核对原有 sing-box 进程及监听保持原状；测试核心子进程、运行时临时目录和含临时凭据的夹具已清理。隔离目录只保留新版源码和测试工具，没有安装或覆盖原有 SBM。

### 静态检查

| 检查 | 工具与结果 |
| --- | --- |
| Bash 语法 | 授权 VPS 的 GNU Bash `5.2.37(1)-release`，对新版主脚本、`tests/protocols.sh`、`tests/core-configs.sh` 分别执行 `bash -n`，退出码均为 0。 |
| 主脚本 ShellCheck | 本地 ShellCheck `0.11.0`，退出码 1，仍有 39 条提示；按 `code + level` 分组后的数量与基线 39 条完全一致，提示类型和数量均未增加。此结果不是 lint 全部通过。 |
| 新增 Shell 测试的 ShellCheck | 同一工具检查 `tests/protocols.sh` 和 `tests/core-configs.sh`，退出码均为 0。 |
| Shell 格式 | shfmt `3.14.1`，使用 `-d -i 2 -ci`；两份新增 Shell 测试退出码为 0，主脚本退出码为 1，仍存在整体格式差异。此次没有整文件重排生产脚本。 |
| 运行测试 JavaScript 语法 | `node --check tests/wbs-runtime.cjs`，退出码 0。 |
| 补丁空白 | `git diff --check`，退出码 0。 |

### 未覆盖范围

本次没有把所有协议逐一从公网客户端连通验证，也未完成 Mihomo/Surge 的独立配置加载测试。WBS 运行证据仅限回环链路，不证明公网客户端、真实中转落地、UFW/云防火墙或运营商路径可用；ECH、非常规或慢速分片 ClientHello、不同客户端版本需要各自验证。此次没有压力测试、吞吐对比或长期运行观察，不能据此得出性能提升、VPS 容量或抗 DDoS 能力结论。

## 参考资料

1. [sing-box VLESS 入站](https://sing-box.sagernet.org/configuration/inbound/vless/) 与 [VLESS 出站](https://sing-box.sagernet.org/configuration/outbound/vless/)。
2. [sing-box TLS / Reality 配置](https://sing-box.sagernet.org/configuration/shared/tls/)。
3. [用户指定的 singbox-lite 上游](https://github.com/0xdabiaoge/singbox-lite)；[第三方链接解析器](https://github.com/0xdabiaoge/singbox-lite/blob/main/parser.sh)。
4. [sing-box v1.14.4 SOCKS 入站源码](https://github.com/SagerNet/sing-box/blob/v1.14.4/protocol/socks/inbound.go)。
5. [sing-box v1.14.4 Snell 入站源码](https://github.com/SagerNet/sing-box/blob/v1.14.4/protocol/snell/inbound.go)。
6. [sing-box Hysteria2 出站](https://sing-box.sagernet.org/configuration/outbound/hysteria2/)。
7. [sing-box v1.14.4 ShadowTLS 入站源码](https://github.com/SagerNet/sing-box/blob/v1.14.4/protocol/shadowtls/inbound.go) 与 [路由源码](https://github.com/SagerNet/sing-box/blob/v1.14.4/route/route.go)。
8. [Shadowsocks SIP002 URI 规范](https://shadowsocks.org/doc/sip002.html)。
9. [Mihomo YAML 封装](https://github.com/MetaCubeX/mihomo/blob/Meta/common/yaml/yaml.go)、[代理配置解析](https://github.com/MetaCubeX/mihomo/blob/Meta/adapter/parser.go)、[结构解码](https://github.com/MetaCubeX/mihomo/blob/Meta/common/structure/structure.go)、[go-yaml v3 标量解析](https://github.com/yaml/go-yaml/blob/v3/resolve.go)。
10. [Mihomo Snell 文档](https://wiki.metacubex.one/config/proxies/snell/)。
11. [sing-box Snell 入站](https://sing-box.sagernet.org/configuration/inbound/snell/) 与 [Snell 出站](https://sing-box.sagernet.org/configuration/outbound/snell/)。
12. [XTLS 官方 Reality 防借用示例](https://github.com/XTLS/Xray-examples/tree/main/VLESS-TCP-REALITY%20%28without%20being%20stolen%29)。本次采用其拓扑原则并针对 sing-box 编写实现，未逐字复制示例说明。
13. [sing-box direct 入站](https://sing-box.sagernet.org/configuration/inbound/direct/)、[路由动作](https://sing-box.sagernet.org/configuration/route/rule_action/) 与 [路由规则](https://sing-box.sagernet.org/configuration/route/rule/)。
