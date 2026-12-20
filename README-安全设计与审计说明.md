# SY-Reality-Node 安全设计与代码审计说明（v1.1.11）

> **文档定位**：本文件随 `install.sh` 一并公开，供技术审阅者及第三方审计逐项核验设计边界、已验证行为与待验证目标。文中严格区分**本机只读静态检查**、**需 Bash 5+ 运行的离线行为测试**及**尚待真实 Linux VPS 完成的端到端验收**。
>
> **核心代码文件**：`install.sh`（单文件、零嵌套远程脚本、无第三方推广广告、无遥测回传）

---

## 一、设计目标与严格隔离架构

1. **采用官方 `XTLS/Xray-core` 单一协议 `VLESS + XTLS-Vision + REALITY (TCP)`**：
   - 无需自有域名或自签证书，**不依赖 `allowInsecure`**，按主流客户端链接格式规范生成分享链接（仍须在真实客户端完成连通验证）；
   - 走标准 TCP，减少部分网络环境对 UDP 协议的限速或丢包干扰；
   - 不部署 Web 管理面板，公网仅暴露 **1 个** TCP 端口，缩小宿主机暴露面。
2. **生产路径严格锁定与资源完全隔离**：
   - 生产入口直接运行时，全部路径与服务账号锁定为 `readonly` 常量，**忽略外部测试环境变量**：
     - 二进制目录：`/opt/sy-reality/bin/xray`
     - 数据目录：`/opt/sy-reality/share`
     - 配置与清单目录：`/etc/xray-sy`（含 `config.json`、`node-info.env`、`install-manifest.env`）
     - 持久化备份根目录：`/var/backups/sy-reality`（权限 `0700`，仅 `root` 可读）
     - 专用运行账号与同名组：`xray-sy`（无登录 shell）
     - Systemd 服务名：`xray-sy.service`
     - 并发操作锁：`/run/lock/sy-reality-node.lock`（基于 `flock`）
   - 仅当测试套件通过 `source install.sh` 且显式声明 `SY_TEST_HARNESS=1` 时，才允许注入沙箱隔离路径。

---

## 二、安全加固矩阵（逐项可对照 `install.sh` 源码核验）

| 安全维度 | 具体实现与准确边界 | 对应源码函数 |
| :--- | :--- | :--- |
| **供应链与完整性校验** | 无二级 `curl \| bash` 嵌套脚本。默认安装固定已人工核验的官方版本（`v26.11.9`）与硬编码 `SHA2-256` 哈希（`amd64` / `arm64-v8a`，已与 GitHub 官方发布元数据一致）。仅当用户主动指定 `XRAY_VERSION=latest` / 自定义版本或执行 `sy-node update` 时，才回退使用 GitHub 发布页同源 `.dgst` 文件并显式提醒同源校验风险。 | `resolve_target_xray_version()`<br>`download_and_stage_xray()` |
| **纯数据读取、防重复键与严格结构化 JSON 校验** | 彻底废除对清单与信息文件的 `source` 执行，改用纯数据键值解析器 `read_kv_value()` + 结构校验。`validate_kv_file_structure()` 与内嵌 Python `load_kv()` 双重拒绝重复字段（报错仅输出字段名，绝不泄露值）。升级与迁移停服前通过 `verify_info_matches_config()` 强制要求 `python3` 或 `jq` 之一（**已移除脆弱文本回退**，并将“缺少解析器(rc=2)”与“字段不一致/不可读(rc=1)”错误分离），统一核对目标入站的 `port`、`clients[0].id`、`shortIds` 与非空 `serverNames`；仅向 `python3` 传受保护文件路径或经 `stdin` 向 `jq` 传参，避免 UUID / ShortId 进入 `/proc/<pid>/cmdline`。 | `validate_kv_file_structure()`<br>`load_node_info_data()`<br>`verify_info_matches_config()` |
| **入口隔离、默认隐藏凭据与健康状态码** | 严格分离“首次安装入口”与“日常管理入口”：首页 `cmd_home()` 与状态页 `cmd_status()` 优先识别安装/迁移/卸载中断进度，给出一致建议并按当前状态仅呈现可用动作（例如卸载未完成时不显示 `restart`/`update`/`url`/`qr`），且在管理工具尚未安装时通过 `get_manage_cmd_hint()` 给出实际可执行的脚本路径。首页与状态页绝不输出 `vless://` 链接、UUID 或二维码；`sy-node status` 与 `is_port_owned_by_service()` 严格区分 `0`（确认主进程持端口）、`1`（查询成功但确认停用或未监听 / 存在未完成中断）、`2`（`systemctl`/`MainPID`/`ss` 查询失败，不建议误重启）；日志独立为 `sy-node logs`。 | `get_manage_cmd_hint()`<br>`inspect_service_health()`<br>`cmd_home()`<br>`cmd_status()`<br>`cmd_show_url()`<br>`cmd_show_qr()`<br>`cmd_logs()` |
| **密钥生成与防泄露** | 调用官方 `xray uuid`、`xray x25519`、`openssl rand -hex 8` 生成凭据；兼容 `Password (PublicKey):`、`Password:` 与 `Public key:` 格式并校验字符集与长度；**解析失败时严禁输出任何原始文本片段（即使无冒号也不会泄露）**，仅输出固定错误码 `ERR_X25519_PARSE`、版本号与布尔检查项。二维码（可选组件）通过 `stdin` 传入 `qrencode`，失败或缺失时提示仍可用 `sy-node url` 导入。 | `generate_reality_credentials()`<br>`print_first_setup_guide()` |
| **账号核验、并发锁与最小权限沙箱** | 复用同名用户 `xray-sy` 前核验 UID（1~999）、无登录 shell、主组一致且组内无其他成员；写操作入口强制依赖 `flock` 并发锁（缺失即中止）。Systemd 启用 `NoNewPrivileges=true`、`RestrictSUIDSGID=true`、`LockPersonality=true` 与 `CAP_NET_BIND_SERVICE`；常规 KVM/物理机启用只读挂载沙箱（容器环境自动跳过只读挂载命名空间以避免 `226/NAMESPACE`）。 | `acquire_lock()`<br>`verify_existing_service_user()`<br>`write_systemd_service()` |
| **UFW / firewalld 真实状态核验与持久规则保守处理** | 安装与卸载统一复用 `query_ufw_status()` 与 `query_firewalld_service_state()`。安装阶段明确区分“已确认”“差异告警”“未启用”“检查失败”；即使历史清单登记过 UFW 端口，仍重新核验真实 `ufw status` 规则，若管理员已手动移除则报告差异告警且**绝不静默重开**；`firewall-cmd --get-default-zone` 失败、为空或非法时禁止回退至 `public`。卸载阶段严格区分“已撤销”与“无法核实”：遇到查询异常、撤销失败，或防火墙停用/工具缺失但清单仍有无法核实的持久规则（UFW 已登记端口、`firewalld` 的 `perm` 条目）时，不主动拉起防火墙，清除失效的 `runtime` 条目并保留精简待清理清单（`INSTALL_MODE='uninstall'`）与 `sy-node` 入口后返回非零。（当前由离线模拟覆盖，待真实 UFW / firewalld 宿主机验收。） | `query_ufw_status()`<br>`query_firewalld_service_state()`<br>`open_firewall_port()`<br>`ufw_delete_owned_port_rules()` |
| **卸载先写清单、全写命令统一门禁与进度持久化** | 卸载先只读核验 systemd 状态，在任何 `stop`/`disable`/删除动作之前先落盘 `INSTALL_MODE='uninstall'`、`INSTALL_COMPLETE='0'`（写清单失败则 0 改动中止）；若 `disable` 失败则复查启用状态，未确认关闭则保留单元与清单。`restart`/`update`/`migrate`/`install` 全部写命令共用 `guard_against_incomplete_uninstall()` 门禁，卸载未完成时拒绝任何写操作；`restart` 并在重启前先校验配置与节点信息完整。清单仅依赖 `root:root` 写入；`${CLI_BIN}` 与 `${MANIFEST_FILE}` 留到全部清理无错后依次删除。（当前由离线模拟覆盖，待真实 systemd 宿主机验收。） | `guard_against_incomplete_uninstall()`<br>`query_systemd_unit_state()`<br>`save_manifest()`<br>`cmd_uninstall()` |
| **升级与迁移遵守原状态、持久化备份及回滚核验** | 升级与迁移前均先查询原运行状态（迁移同步校验 `stat` 元数据与开机启用状态，且仅接受可精确复原的 `enabled`/`disabled`/`not-found`）：原本停用的服务仅做离线替换与配置检验，**绝不擅自启动**。升级或迁移切换失败进入回滚时，**第一步先检查并确认服务已停止**；若停服失败或无法确认停服，保留持久化备份（`/var/backups/sy-reality/`）与当前单元作为排障入口并中止覆写任何文件；确认停服后再逐项还原文件、权限、服务单元与原启用/运行状态并准确汇报。（离线模拟仅验证控制流，真实 Linux 生命周期、权限、重启后恢复能力仍待真机 VPS 验收。） | `cmd_update()`<br>`restore_upgrade_backup()`<br>`cmd_migrate()` |
| **私网地址与 BT 限制及文件权限** | `routing.rules` 显式阻断标准私网、环回、CGNAT 与云元数据 CIDR 段并限制可识别的 `bittorrent` 流量（依据 Xray 官方路由文档，路由阶段解析不改写最终连接目标，属于风险降低措施）。`config.json` 以明文 JSON 存储私钥，依赖 `0640`（`root:xray-sy`）文件权限与原子写入保护；默认关闭 Xray 访问日志，保留系统 journald 警告/错误日志。 | `write_xray_config()`<br>`atomic_write_file()` |

---

## 三、全部外网请求清单（只读、零遥测）

1. **系统官方软件源**：仅在缺少 `curl`/`unzip`/`openssl`/`iproute2` 时调用系统 `apt-get` / `dnf` / `yum` 安装基础包（可选安装 `qrencode`）。
2. **GitHub 官方仓库 (`XTLS/Xray-core`)**：
   - `https://github.com/XTLS/Xray-core/releases/download/<ver>/Xray-linux-<arch>.zip`
   - 仅在非固定版本或 `sy-node update` 时访问：`https://api.github.com/repos/XTLS/Xray-core/releases/latest`、`https://github.com/XTLS/Xray-core/releases/latest` 及对应 `.dgst` 文件。
3. **公网 IP 查询（仅当未传 `NODE_IP` 时使用）**：
   - IPv4：`https://api.ipify.org`、`https://ipv4.icanhazip.com`、`https://ifconfig.me/ip`
   - IPv6：`https://api6.ipify.org`、`https://ipv6.icanhazip.com`
4. **目标伪装站点 TLSv1.3 握手探活**：
   - 本地 `openssl s_client` 仅对 `www.nvidia.com:443`、`www.amd.com:443`、`www.cisco.com:443`、`aws.amazon.com:443`（或自定义 `NODE_SNI`）执行只读 TLS 握手检查。

---

## 四、近期复审收口记录

### v1.1.10 → v1.1.11（UFW 注释剥离与结构化字段解析收口）
- **修复 `ufw_rule_exists()` 未剥离注释导致误判**：解析 `ufw status` 规则行前先截除 `#` 及之后的注释部分，改按 UFW 标准列顺序严格校验端口、可选 `(v6)`、`ALLOW`、方向（排除 `OUT`/`FWD`）与来源（区分 `Anywhere` 公网放行与受限规则），杜绝 `DENY`/`REJECT`/`ALLOW OUT`/来源受限规则注释中含 `ALLOW IN Anywhere` 关键词时误报已放行。
- **补齐回归测试与静态检查**：新增 **Case 40**（总计 **41 组用例 Case 0–40**）覆盖拒绝/出站/来源受限规则注释含 `ALLOW` 关键词场景；`tests/test_audit_fixes.py` 新增 `ufw_rule_exists()` 注释剥离与方向过滤断言。

### v1.1.9 → v1.1.10（真机实测驱动的默认 SNI 净化与排障补全）
- **优化默认伪装域名列表消除官方 Warning**：经真实 `Xray-core v26.11.9` 测试，原默认列表（`www.microsoft.com` / `learn.microsoft.com` / `www.apple.com` / `www.icloud.com`）均触发官方 GFW 风险告警；已整体替换为实测零告警且支持 `TLSv1.3 + HTTP/2 + X25519` 的大厂候选列表（`www.nvidia.com`、`www.amd.com`、`www.cisco.com`、`aws.amazon.com`），超时兜底改为 `${DEFAULT_SNI_LIST[0]}`。
- **同步静态检查与小白排障文档**：`tests/test_audit_fixes.py` 新增默认 SNI 列表与 README 外网清单一致性校验；教程草稿补充两项真机高频踩坑排查（`v2rayN` 开启 TUN 测 REALITY 报 `received real certificate` 解决法、以及用 `port.ping.pe` 区分 ICMP 绿与 TCP 端口阻断）。

### v1.1.8 → v1.1.9（冷审缺陷清零与文档测试对齐）
- **修复 `MainPID=0` 导致全新安装换端口误报失败**：`is_port_owned_by_service()` 将合法的 `MainPID=0`（服务尚未运行）归类为 `1`（非本服务持有）而非 `2`（查询失败），并在 `choose_port()` 随机端口循环内显式重置 `candidate_rc=0`，确保 443 被占用时正常自动换高位端口。
- **完善 UFW 来源受限与项目注释归属复核**：`ufw_rule_exists()` 避免 IPv6 `Anywhere (v6)` 掩盖 IPv4 受限规则；`open_firewall_port()` 显式区分 `rc=2`（来源受限规则）并提示“已有限制，无法确认当前客户端可用”，同时对历史登记端口经 `ufw status numbered` 复核项目注释归属。
- **测试与文档对齐**：修复 Case 27/33 模拟 CLI 的 `#!/bin/sh` 声明与 Case 37 的非 GNU `sed` 兼容写法；新增 **Case 38–39**（总计 **40 组用例 Case 0–39**）；教程补齐子 shell 失败重连恢复提示。

### v1.1.7 → v1.1.8
- **重启预检与损坏清单三态拦截**：`cmd_restart()` 持锁后前置执行 JSON 一致性校验与 `xray run -test` 预检；`guard_against_incomplete_uninstall()`、`cmd_home()` 与 `cmd_status()` 区分清单缺失（保留旧版迁移）、有效与损坏（拒绝写操作并进入只读保护）。
- **禁用自启失败暂停卸载与端口三态探测**：`cmd_uninstall()` 在 `systemctl disable` 失败且无法确认已关闭时立即暂停，保留核心、配置、账户、CLI 与清单；`is_port_in_use()` / `choose_port()` 改三态拒绝 `ss` 探测失败；`shell_quote_path()` 转义含空格脚本路径；教程下载步骤迁入独立子 shell。

### v1.1.6 → v1.1.7（v1.1.6 五维复审 6 项边界全面收口）
- **卸载先写清单与全写命令门禁**：`cmd_uninstall()` 改为只读检查后先持久化 `INSTALL_MODE='uninstall'` 再停服/关自启（写清单失败 0 副作用；`disable` 失败复查启用态并保留单元）；新增 `guard_against_incomplete_uninstall()` 拦截 `restart`/`update`/`migrate`/`install`，`cmd_restart()` 并在重启前先核验配置与节点信息。
- **首页与状态页状态前置统一 & 动作裁剪**：`cmd_home()`（应用 `v1.1.6-home.patch` 去除文案中的 `vless://`）与 `cmd_status()` 均优先识别安装/迁移/卸载中断状态，给出一致建议且不向未完成卸载展示/推荐重启；新增 `get_manage_cmd_hint()` 解决首装中断尚无 `sy-node` 时命令不可执行的问题。
- **端口归属三态退出码（0/1/2）**：`is_port_owned_by_service()` 与 `inspect_service_health()` 严格区分主进程持端口（`0`）、查询成功但未监听（`1`）、`MainPID`/`ss` 查询失败（`2`，不误导重启）。
- **UFW 真实规则漂移告警 & 卸载工具缺失保守保留**：`open_firewall_port()` 重新核验真实 `ufw status`，历史记录与真实规则不符时告警且绝不静默重开；卸载工具缺失时不再静默清空持久规则，明确区分“已撤销”与“无法核实”。
- **教程下载校验加固与回归用例补齐**：教程草稿下载步骤改为 `mktemp -d` 独立临时目录 + `sha256sum -c` 自动比对通过后才执行安装；离线行为测试扩充 **Case 25–30**，总计 **31 组用例**。

### v1.1.5 → v1.1.6（五维复审全面收口）
- **安装入口与管理入口分离、卸载进度持久化**：删除第一项资源前写入 `INSTALL_MODE='uninstall'`、`INSTALL_COMPLETE='0'`；无参数进入或重复运行已安装主机时默认进入只读首页 `cmd_home()`，不再触发重装，不再默认打印 `vless://` 链接与二维码。
- **连接资料、健康状态与日志分离**：`sy-node status` 约定 `0=正常 / 1=确认异常或停用 / 2=未知` 且不混入日志与凭据；日志独立为 `sy-node logs`；显式 `sy-node url` / `sy-node qr` 先查并如实报告服务真实状态。
- **升级与迁移遵守原运行/启用状态及回滚停服优先**：原本停用的服务升级/迁移不再擅自启动；升级与迁移回滚均先确认停服再覆盖文件，停服失败立即中止覆盖并保留持久化备份与排障入口；迁移前拒绝无法精确复原的特殊启用态（如 `enabled-runtime`）。
- **防火墙查询失败与未启用分离、停用态保留持久规则**：安装复用 `query_ufw_status()` / `query_firewalld_service_state()` 区分已确认/未启用/检查失败；卸载遇防火墙停用时清理失效的 `runtime` 条目，但保留无法核实的 `perm`/UFW 持久记录于 `uninstall` 待处理清单中并保持 CLI 可重试。
- **依赖预检与测试/教程同步**：将 `awk`/`flock`/`jq`(或 `python3`) 纳入安装依赖预检，分离“缺解析器”与“内容不一致”报错；融合 `v1.1.5-tests-docs.patch`，扩充离线行为套件至 **25 组用例（Case 0–24）**，同步修正新手教程草稿的密码保存、SSH 主机指纹核验与排障表述。

### v1.1.4 → v1.1.5
- 公共键值文件检查与内嵌 Python 读取双重拒绝重复字段（报错仅写字段名）；迁移回滚增加停服确认与开机启用态处理；修正 Case 17 隔离 PATH 解释器路径并新增 Case 19、20。

### v1.1.3 → v1.1.4
- 修复 `tests/test_bash_behavior.sh` 的 3 处 `grep --` 断言；禁止 `firewalld` 默认区域查询失败回退 `public`；卸载延后删除 CLI 并保留防火墙状态查询异常项；移除脆弱文本 JSON 回退并消除进程命令行凭据暴露；封堵无清单强制卸载跳过 systemd 查询的缺口。

---

## 五、当前验证状态与待完成的验收目标

### 已完成（本机只读静态检查 + Ubuntu 24.04 KVM 真机阶段性验收）
- 已通过 `tests/test_audit_fixes.py` 严格只读检查（UTF-8/LF、版本号 `1.1.11`、全部关键治理函数、`ufw_rule_exists` 注释剥离与方向过滤、`DEFAULT_SNI_LIST` 告警净化校验、`grep --` 选项终止符、首页不含 `vless://`、`MainPID=0` 处理、重启前 `run -test` 预检、卸载先写清单再停服顺序、迁移回滚先停服再改文件顺序、无静默忽略 `systemctl stop`、JSON 模板合法、README 措辞与外网清单核对通过），并直接运行从 `install.sh` 提取的内嵌 Python 校验代码通过 **8 组 JSON 对照样本 + 12 组重复键拒收样本**。
- 已在纯净海外 **Ubuntu 24.04.4 LTS (KVM / x86_64)** 测试 VPS（原生 Bash 5.2 + Python3 + `jq-1.7` + OpenSSL）实测通过：
  - `bash tests/test_bash_behavior.sh` **41/41** 全部 `PASS` 且 `UNEXPECTED_LOG` 为空；
  - 全新安装与内置 SHA2-256 校验、隔离路径/权限与 `xray-sy` 非 root 沙箱运行、只读首页防泄密、`status` 退出码（`0`/`1`）、`443` 占用自动换高位端口、卸载保留未知文件与二次卸载幂等；
  - `Xray 26.11.9` 零 SNI 告警启动验证及 Windows `v2rayN` 同款 `Xray 26.5.9` ↔ 服务端 `Xray 26.11.9` 跨版本端到端代理实测（`HTTP 204`）。

### 待补充（剩余真实环境分支验收）
- [ ] 在启用了真实 **UFW / firewalld** 的宿主机实测防火墙放行、漂移告警与卸载精准撤销；
- [ ] 实测真实 **重启（`reboot`）后开机自启**、SSH 中断恢复、停用态升级与升级失败回滚，以及在国内 TCP 直连可达的 VPS 上补跑 `v2rayN` / `v2rayNG` 公网直连测速；
- [ ] 如公开支持 Debian 12 / Rocky / ARM64，在对应目标机补齐实测记录后再发布。
