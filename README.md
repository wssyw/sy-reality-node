# SY-Reality-Node (`v1.1.11`)

极简、隔离、可审计的单文件 `VLESS + XTLS-Vision + REALITY (TCP)` 部署与管理脚本，直接调用官方 [`XTLS/Xray-core`](https://github.com/XTLS/Xray-core) 发布二进制，零嵌套远程脚本、无第三方推广广告、无遥测回传。

- **安全设计与完整审计说明**：见 [`README-安全设计与审计说明.md`](./README-安全设计与审计说明.md)
- **固定校验清单**：见 [`SHA256SUMS.txt`](./SHA256SUMS.txt)
- **支持系统**：Debian 11+ / Ubuntu 20.04+ / Rocky / Alma / CentOS Stream 9+（`amd64` / `arm64`）

---

## 快速安装（推荐：校验 SHA-256 后自动安装）

在海外 Linux VPS 以 `root` 身份复制执行以下整行命令（下载至独立临时目录 → 自动比对 `v1.1.11` SHA-256 → 执行安装 → 自动清理临时目录）：

```bash
(set -euo pipefail; D="$(mktemp -d)"; trap 'rm -rf -- "$D"' EXIT; curl -fsSL "https://github.com/wssyw/sy-reality-node/releases/download/v1.1.11/install.sh" -o "$D/install.sh"; printf '%s  %s\n' "d428d4e93c1ef7941355a0a14191d6f0662be2dfa0c5b3f0da4702d40071a17b" "$D/install.sh" | sha256sum -c -; bash "$D/install.sh" install)
```

> **提示**：请勿使用 `curl ... | bash` 管道执行，脚本需读取本地脚本路径以自动安装 `/usr/local/sbin/sy-node` 管理命令。

### 可选环境变量

```bash
NODE_PORT=443 NODE_SNI=www.nvidia.com NODE_NAME=MyVPS bash "$D/install.sh" install
```

- 默认自动探测支持 `TLSv1.3 + HTTP/2 + X25519` 且不触发 `Xray v26.11.9` 告警的预设域名（`www.nvidia.com` / `www.amd.com` / `www.cisco.com` / `aws.amazon.com`）。
- 若 443 端口已被其他程序占用，默认自动切换随机高位端口（`20000–54999`）并高亮提示。

---

## 日常管理命令

安装完成后可直接使用 `sy-node`：

| 命令 | 说明 |
| :--- | :--- |
| `sy-node` | 查看只读首页（不暴露连接链接与二维码） |
| `sy-node status` | 检查服务状态、监听端口与主进程归属（约定退出码 `0`/`1`/`2`） |
| `sy-node url` | 显式查看完整 `vless://` 分享链接（勿截图外发） |
| `sy-node qr` | 显式展示连接二维码（需已安装可选组件 `qrencode`） |
| `sy-node logs` | 查看最近运行日志 |
| `sy-node restart` | 配置预检后重启服务并复检端口归属 |
| `sy-node update` | 升级官方 `Xray-core`（遵守原运行/停用状态，失败保留持久化备份并自动回滚） |
| `sy-node uninstall` | 按安装清单精确卸载本项目资源，保留未知文件与其他服务 |

---

## 离线测试与审计复核

```bash
bash -n install.sh
python3 tests/test_audit_fixes.py
bash tests/test_bash_behavior.sh
```

当前版本（`v1.1.11`）包含 **41 组零漏报离线行为测试（Case 0–40）** 与 **20 组内嵌 Python JSON / 重复键静态样本校验**。

---

## 合规与许可

本项目基于 [MIT License](./LICENSE) 开源，仅面向合法合规的服务器运维与网络技术学习研究。请在严格遵守所在地法律法规的前提下使用。
