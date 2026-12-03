# 协议、交互与运行管理回归测试

在有 Bash、jq、sed 和 awk 的环境执行：

```bash
bash tests/protocols.sh
bash tests/input-validation.sh
bash tests/import-validation.sh
bash tests/operations.sh
bash tests/core-lifecycle.sh
bash tests/state-safety.sh
bash tests/cron-safety.sh
```

测试指定的新版副本时可以设置 `SBM_SCRIPT=/绝对路径/new-sbm.sh`。Shell 测试通过 `sed` 截取 `# ---------- 入口 ----------` 标记前的函数再加载；新版 `sbm.sh` 本身也有 `BASH_SOURCE` 入口保护。测试不执行主菜单、安装依赖或修改系统服务。每组测试使用独立临时 `SBM_ROOT`，结束后清理。

各套测试分别覆盖：

| 脚本 | 覆盖行为 |
| --- | --- |
| `protocols.sh` | WBS、协议构建、辅助入口、分享与状态回滚 |
| `input-validation.sh` | 有限标准输入下的错误重输、回车/EOF/取消、名称/端口、WBS SNI、手动认证、沙盒隔离 |
| `import-validation.sh` | URI 转义、SS2022 密钥、Token 完整性及单 JSON、Clash 普通/中转节点与名称冲突 |
| `operations.sh` | 服务停止、UFW 规则所有权/双协议/删除失败、DNS 单次解析、nft 失败后的回滚 |
| `core-lifecycle.sh` | 核心候选校验、运行状态保持、更新失败恢复、异常服务状态拒绝 |
| `state-safety.sh` | 证书路径/失败清理、失败退出码及状态恢复、卸载防火墙追踪保护 |
| `cron-safety.sh` | crontab 读取/写入失败保护、仅删除受管行、无表新建、取消及卸载保留状态 |

运行管理测试把 systemctl/UFW/nft/cron 等系统边界替换为明确的测试函数；部分用例将 `ROOT` 设为空以进入实际逻辑，但所有文件路径仍绑定临时目录。这些结果证明脚本控制流程，不能替代真实防火墙和系统服务的端到端测试。

覆盖范围：

- 原 Reality 选项保留；WBS 独立菜单、回环 TCP 入站、精确 SNI 规则及拒绝规则。
- WBS 标准链接、Clash/Mihomo 输出和 Token outbound；不会导出服务端私钥。
- 多节点共存、删除、改端口、核心检查失败后的状态及配置回滚；内部端口不进入防火墙放行表；7 种损坏 WBS 状态拒绝重建并保留旧配置。
- WBS/ShadowTLS 中转的辅助入站保留、内部端口和 tag 冲突。
- Hysteria2 Salamander、gRPC 服务名、TLS 默认验证与显式跳过验证、Reality short ID 长度。
- SS2022 SIP002 userinfo 编码、ShadowTLS plugin URI、带空格的名称和 YAML 字符串保真。
- SOCKS/Snell 固定监听端口仅要求 TCP。

核心是明确标注的 JSON 检查 stub；公网地址查询、交互、随机值生成和 root 检查也由测试替代。因此通过这些测试只证明脚本状态及序列化行为，不代表真实 sing-box 能加载配置、TLS 回落过滤实际生效、systemd/UFW 正常或公网节点连通。真实内核配置检查及本机回环握手需要单独执行。

## 真实核心配置检查

```bash
SBM_TEST_CORE=/绝对路径/sing-box bash tests/core-configs.sh
```

使用真实内核、UUID/密钥和 OpenSSL 自签证书生成，覆盖全部 12 个协议菜单项；其中 Shadowsocks 分为 8 个选择，再加入 Hysteria2 Salamander 和 Snell v5 变体，共 21 组。每组检查服务端配置，并检查支持 Token 导出的客户端 outbound；SS+ShadowTLS 和 Snell v5 按脚本现有能力不做 Token outbound 检查。

此测试仍只使用临时状态并调用 `sing-box check`，不启动服务、不监听端口、不改防火墙。可用 `SBM_TEST_KEEP_ARTIFACTS=1` 保留私密测试目录供后续授权的回环测试使用；`SBM_TEST_ARTIFACT_DIR` 只能指定已有目录。生成的配置包含临时测试凭据，不应提交或作为日志公开。

## WBS 实际回环过滤与认证测试

`tests/wbs-runtime.cjs` 需要 Node.js 和可执行的 sing-box，仅使用 Node.js 内置模块，无需安装第三方依赖。

输入必须来自当前新版 SBM 生成的 WBS 临时节点，可以是包含该节点的 `config.json`，也可以是 `{ "node": ..., "config": ... }` 结构的测试 fixture。使用前一节保留的测试配置时，WBS 文件位于输出目录下的 `menu-12/etc/sing-box/config.json`：

```bash
node tests/wbs-runtime.cjs /私密测试目录/menu-12/etc/sing-box/config.json /绝对路径/sing-box
```

测试从副本选择 WBS 入口及内部过滤规则，把所有监听和连接目标改为 `127.0.0.1` 上自动分配的临时端口，并重新生成 UUID、Reality 密钥、short ID 和测试证书。其他节点、DNS 服务器及出站不载入测试实例；生产端口和凭据不复用。

它会启动独立的临时核心实例，检查内部过滤入口和 Reality 回落入口的实际行为：精确匹配的 SNI 可以到达本地 TLS 目标；其他域名、包含白名单名称的相似域名、子域名、缺失 SNI 和非 TLS 输入应在连接目标之前被拒绝。随后使用标准 VLESS Reality + Vision 客户端完成认证，访问白名单之外的本地 HTTP 测试目标，检查过滤没有误限已认证代理流量。结束或失败后会清理测试进程及临时文件，不调用生产 systemd 服务或修改防火墙。

本轮核心配置检查只证明配置被指定版本的核心接受；WBS 回环测试只验证上述本机过滤与认证链路。这些结果不代表所有协议已经通过公网客户端端到端连接验证。
