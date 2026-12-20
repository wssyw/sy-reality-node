#!/usr/bin/env bash
# ==============================================================================
# SY-Reality-Node v1.1.11: 极简、隔离、可审计的 VLESS + XTLS-Vision + REALITY 脚本
#
# 设计原则：
#   1. 单文件透明开源：无嵌套远程脚本、无第三方推广广告、无遥测回传。
#   2. 供应链强校验：默认安装已人工审核的固定官方版本与内置 SHA2-256 哈希；
#      升级或自定义版本时才回退至官方 GitHub .dgst 同源摘要并明确提示风险。
#   3. 资源完全隔离：生产入口锁定固定只读路径（/opt/sy-reality、/etc/xray-sy、
#      /var/backups/sy-reality、xray-sy），不接受环境变量覆写，不干扰其他 Xray 服务。
#   4. 最小权限与保守操作：并发文件锁、严格账号归属核验、UFW 全字段精确匹配、
#      firewalld 逐条规则独立记录、systemd 完整状态机核验、缺少归属证明默认保留。
#   5. 安全升级与持久化回滚：备份位于 root 专属持久目录且默认保留；空白无关 JSON
#      一致性校验 + 完整分享链接核验；迁移失败还原目录属主权限；清单独立于服务组落盘。
#
# 支持系统：Debian 11+ / Ubuntu 20.04+ / Rocky / Alma / CentOS Stream 9+ (amd64 / arm64)
# 用法：
#   全新安装：sudo bash install.sh
#   旧版迁移：sudo bash install.sh migrate
#   可选参数：NODE_PORT=443 NODE_SNI=www.nvidia.com NODE_NAME=MyVPS sudo -E bash install.sh
#   指定版本：XRAY_VERSION=latest sudo -E bash install.sh（默认安装内置已审核固定版本）
#   日常管理：安装完成后运行 sy-node（只读首页）或 sy-node [status|url|qr|logs|restart|update|migrate|uninstall]
# ==============================================================================

set -euo pipefail
umask 027

readonly SCRIPT_VERSION="1.1.11"
readonly XRAY_REPO="XTLS/Xray-core"

# 默认固定经核验的官方版本及 SHA2-256（来自官方 XTLS/Xray-core v26.11.9 .dgst）
readonly PINNED_XRAY_VERSION="v26.11.9"
readonly PINNED_SHA256_64="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
readonly PINNED_SHA256_ARM64="64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"

# 生产入口严格锁定固定只读隔离路径；仅测试套件 source 且声明 SY_TEST_HARNESS=1 时允许沙箱覆写
if [[ "${BASH_SOURCE[0]}" != "$0" && "${SY_TEST_HARNESS:-0}" == "1" ]]; then
  APP_DIR="${SY_APP_DIR:-/opt/sy-reality}"
  CONF_DIR="${SY_CONF_DIR:-/etc/xray-sy}"
  BACKUP_ROOT="${SY_BACKUP_ROOT:-/var/backups/sy-reality}"
  SERVICE_FILE="${SY_SERVICE_FILE:-/etc/systemd/system/xray-sy.service}"
  BBR_SYSCTL_FILE="${SY_BBR_SYSCTL_FILE:-/etc/sysctl.d/99-xray-sy-bbr.conf}"
  CLI_BIN="${SY_CLI_BIN:-/usr/local/sbin/sy-node}"
  LOCK_FILE="${SY_LOCK_FILE:-/run/lock/sy-reality-node.lock}"
  SERVICE_USER="${SY_SERVICE_USER:-xray-sy}"
  VERIFY_DELAY_SEC="${SY_VERIFY_DELAY_SEC:-1}"
else
  readonly APP_DIR="/opt/sy-reality"
  readonly CONF_DIR="/etc/xray-sy"
  readonly BACKUP_ROOT="/var/backups/sy-reality"
  readonly SERVICE_FILE="/etc/systemd/system/xray-sy.service"
  readonly BBR_SYSCTL_FILE="/etc/sysctl.d/99-xray-sy-bbr.conf"
  readonly CLI_BIN="/usr/local/sbin/sy-node"
  readonly LOCK_FILE="/run/lock/sy-reality-node.lock"
  readonly SERVICE_USER="xray-sy"
  readonly VERIFY_DELAY_SEC="1"
fi

XRAY_BIN="${APP_DIR}/bin/xray"
XRAY_SHARE_DIR="${APP_DIR}/share"
CONF_FILE="${CONF_DIR}/config.json"
INFO_FILE="${CONF_DIR}/node-info.env"
MANIFEST_FILE="${CONF_DIR}/install-manifest.env"
readonly SERVICE_NAME="xray-sy"

# REALITY 伪装候选大厂域名（均需支持 TLSv1.3 + HTTP/2 + X25519，且避开 Xray v26.11.9 告警列表，安装时自动测通）
readonly DEFAULT_SNI_LIST=(
  "www.nvidia.com"
  "www.amd.com"
  "www.cisco.com"
  "aws.amazon.com"
)

if [[ -t 2 ]]; then
  readonly C_GREEN="\033[0;32m"
  readonly C_YELLOW="\033[1;33m"
  readonly C_RED="\033[0;31m"
  readonly C_CYAN="\033[0;36m"
  readonly C_BOLD="\033[1m"
  readonly C_RESET="\033[0m"
else
  readonly C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_BOLD="" C_RESET=""
fi

TMP_DIR=""
BACKUP_DIR=""
KEEP_BACKUP_ON_EXIT="1"
LOCK_HELD="0"

# 清单内存状态（统一由只读键值解析器载入，绝不 source 清单文件）
MANIFEST_VALID="0"
MANIFEST_COMPLETE="0"
MANIFEST_INSTALL_MODE="install"
MANIFEST_SCRIPT_VER=""
MANIFEST_CREATED_USER="0"
MANIFEST_UFW_PORTS=""
MANIFEST_UFW_COMMENT=""
# firewalld 逐条独立记录，格式：zone:port:tcp:perm 或 zone:port:tcp:runtime（逗号分隔）
MANIFEST_FIREWALLD_RULES=""
# 旧清单遗留字段（缺少逐条归属时仅用于提醒人工核查，不自动删除）
MANIFEST_LEGACY_FIREWALLD_PORTS=""
MANIFEST_WROTE_BBR="0"
MANIFEST_BBR_SHA256=""
MANIFEST_PREV_QDISC=""
MANIFEST_PREV_CC=""

# 节点信息内存状态（同样不 source，纯数据解析）
INFO_NODE_IP=""
INFO_NODE_PORT=""
INFO_NODE_SNI=""
INFO_NODE_UUID=""
INFO_NODE_PBK=""
INFO_NODE_SID=""
INFO_NODE_NAME=""
INFO_XRAY_VERSION=""
INFO_SHARE_URL=""

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" ]]; then
    rm -rf -- "${TMP_DIR}"
  fi
  if [[ -n "${BACKUP_DIR:-}" && -d "${BACKUP_DIR}" ]]; then
    if [[ "${KEEP_BACKUP_ON_EXIT}" == "0" ]]; then
      rm -rf -- "${BACKUP_DIR}"
    else
      printf "%b[重要]%b 持久化备份目录已保留以便人工恢复：%s\n" "${C_YELLOW}" "${C_RESET}" "${BACKUP_DIR}" >&2
    fi
  fi
}
trap cleanup EXIT

# 所有日志统一输出到 stderr，确保任何函数的 stdout 只返回纯净数据
log_info()  { printf "%b[信息]%b %s\n" "${C_CYAN}" "${C_RESET}" "$*" >&2; }
log_ok()    { printf "%b[成功]%b %s\n" "${C_GREEN}" "${C_RESET}" "$*" >&2; }
log_warn()  { printf "%b[提醒]%b %s\n" "${C_YELLOW}" "${C_RESET}" "$*" >&2; }
log_error() { printf "%b[错误]%b %s\n" "${C_RED}" "${C_RESET}" "$*" >&2; }
die()       { log_error "$*"; exit 1; }

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "请使用 root 权限运行本脚本（可先执行 sudo -i 切换到 root 后再运行）。"
  fi
}

check_systemd() {
  if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    die "当前系统不支持 systemd，本脚本仅支持主流 systemd Linux 发行版（如 Ubuntu 22.04/24.04、Debian 12）。"
  fi
}

acquire_lock() {
  if [[ "${LOCK_HELD}" == "1" ]]; then
    return 0
  fi
  if ! command -v flock >/dev/null 2>&1; then
    die "当前系统缺少并发锁工具 flock（通常位于 util-linux 软件包），为防并发写冲突已中止操作，请先安装 util-linux 后重试。"
  fi
  local lock_path="${LOCK_FILE}"
  local lock_dir
  lock_dir="$(dirname "${lock_path}")"
  if [[ ! -d "${lock_dir}" ]]; then
    mkdir -p "${lock_dir}" 2>/dev/null || lock_path="/tmp/sy-reality-node.lock"
  fi
  exec 9>"${lock_path}" || die "无法创建并发锁文件：${lock_path}"
  if ! flock -n 9; then
    die "检测到另一个 ${SERVICE_NAME} 安装/升级/迁移/卸载任务正在运行，请等待其结束后再试。"
  fi
  LOCK_HELD="1"
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "${machine}" in
    x86_64|amd64)
      echo "64"
      ;;
    aarch64|arm64)
      echo "arm64-v8a"
      ;;
    *)
      die "不支持的 CPU 架构：${machine}（当前仅支持 x86_64 与 arm64）。"
      ;;
  esac
}

# 原子写文件：先在目标目录创建临时文件、设好属主权限，再 mv 原子替换
atomic_write_file() {
  local target="$1"
  local mode="$2"
  local owner="$3"
  local dir tmp_file
  dir="$(dirname "${target}")"
  tmp_file="$(mktemp "${dir}/.tmp.XXXXXX")" || return 1
  if ! cat > "${tmp_file}"; then
    rm -f -- "${tmp_file}"
    return 1
  fi
  if [[ -n "${owner}" ]]; then
    if ! chown "${owner}" "${tmp_file}"; then
      rm -f -- "${tmp_file}"
      return 1
    fi
  fi
  if ! chmod "${mode}" "${tmp_file}"; then
    rm -f -- "${tmp_file}"
    return 1
  fi
  if ! mv -f -- "${tmp_file}" "${target}"; then
    rm -f -- "${tmp_file}"
    return 1
  fi
}

# 纯数据键值对解析器：仅接受形如 KEY='VALUE' 且不含未转义单引号的行，绝不执行代码
read_kv_value() {
  local file="$1"
  local key="$2"
  [[ -r "${file}" ]] || return 1
  awk -v k="${key}" '
    BEGIN { found = 0 }
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    {
      prefix = k "='\''"
      if (index($0, prefix) == 1 && substr($0, length($0), 1) == "'\''") {
        val = substr($0, length(prefix) + 1, length($0) - length(prefix) - 1)
        if (index(val, "'\''") == 0) {
          print val
          found = 1
          exit
        }
      }
    }
    END { exit !found }
  ' "${file}"
}

validate_kv_file_structure() {
  local file="$1"
  [[ -r "${file}" ]] || return 1
  local dup_key="" rc=0
  dup_key="$(awk '
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    /^[A-Z0-9_]+='\''[^'\'']*'\''$/ {
      eq = index($0, "=")
      k = substr($0, 1, eq - 1)
      if (k in keys) {
        print k
        dup = 1
        exit
      }
      keys[k] = 1
      seen = 1
      next
    }
    { bad = 1; exit }
    END {
      if (dup) exit 2
      exit (bad || !seen) ? 1 : 0
    }
  ' "${file}")" || rc=$?
  if (( rc == 2 )); then
    log_error "键值文件 ${file} 存在重复字段：${dup_key}（已拒绝解析）。"
    return 1
  fi
  return "${rc}"
}

# 通用逗号分隔列表辅助函数（全部仅在 read 语句局部指定 IFS，不污染调用方作用域）
csv_list_contains() {
  local list="$1"
  local target="$2"
  [[ -n "${list}" && ",${list}," == *",${target},"* ]]
}

csv_list_add() {
  local list="$1"
  local item="$2"
  if [[ -z "${list}" ]]; then
    echo "${item}"
  elif csv_list_contains "${list}" "${item}"; then
    echo "${list}"
  else
    echo "${list},${item}"
  fi
}

csv_list_remove() {
  local list="$1"
  local target="$2"
  local -a items=()
  local out="" x
  IFS=',' read -r -a items <<< "${list}"
  for x in "${items[@]}"; do
    [[ -z "${x}" || "${x}" == "${target}" ]] && continue
    out="$(csv_list_add "${out}" "${x}")"
  done
  echo "${out}"
}

validate_port_list() {
  local list="$1"
  [[ -z "${list}" ]] && return 0
  local -a items=()
  local p
  IFS=',' read -r -a items <<< "${list}"
  for p in "${items[@]}"; do
    validate_port "${p}" || return 1
  done
  return 0
}

validate_firewalld_rule_item() {
  local item="$1"
  # 严格格式：zone:port:tcp:(perm|runtime)
  local z="" p="" proto="" scope="" extra=""
  IFS=':' read -r z p proto scope extra <<< "${item}"
  [[ -z "${extra}" ]] || return 1
  [[ "${z}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  validate_port "${p}" || return 1
  [[ "${proto}" == "tcp" ]] || return 1
  [[ "${scope}" == "perm" || "${scope}" == "runtime" ]] || return 1
  return 0
}

validate_firewalld_rules_list() {
  local list="$1"
  [[ -z "${list}" ]] && return 0
  local -a items=()
  local r
  IFS=',' read -r -a items <<< "${list}"
  for r in "${items[@]}"; do
    validate_firewalld_rule_item "${r}" || return 1
  done
  return 0
}

reset_manifest_state() {
  MANIFEST_VALID="0"
  MANIFEST_COMPLETE="0"
  MANIFEST_INSTALL_MODE="install"
  MANIFEST_SCRIPT_VER=""
  MANIFEST_CREATED_USER="0"
  MANIFEST_UFW_PORTS=""
  MANIFEST_UFW_COMMENT=""
  MANIFEST_FIREWALLD_RULES=""
  MANIFEST_LEGACY_FIREWALLD_PORTS=""
  MANIFEST_WROTE_BBR="0"
  MANIFEST_BBR_SHA256=""
  MANIFEST_PREV_QDISC=""
  MANIFEST_PREV_CC=""
}

load_manifest_data() {
  reset_manifest_state
  [[ -f "${MANIFEST_FILE}" ]] || return 1
  validate_kv_file_structure "${MANIFEST_FILE}" || return 1

  local complete mode ver created_user ufw_ports ufw_comment fw_rules legacy_fw_ports wrote_bbr bbr_sha prev_qdisc prev_cc
  complete="$(read_kv_value "${MANIFEST_FILE}" "INSTALL_COMPLETE" || echo "")"
  [[ "${complete}" == "0" || "${complete}" == "1" ]] || return 1

  mode="$(read_kv_value "${MANIFEST_FILE}" "INSTALL_MODE" || echo "install")"
  [[ "${mode}" == "install" || "${mode}" == "migrate" || "${mode}" == "uninstall" ]] || return 1

  ver="$(read_kv_value "${MANIFEST_FILE}" "INSTALLED_SCRIPT_VERSION" || read_kv_value "${MANIFEST_FILE}" "SCRIPT_VERSION" || echo "")"
  [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]] || return 1

  created_user="$(read_kv_value "${MANIFEST_FILE}" "CREATED_USER" || echo "0")"
  [[ "${created_user}" == "0" || "${created_user}" == "1" ]] || return 1

  ufw_ports="$(read_kv_value "${MANIFEST_FILE}" "OPENED_UFW_PORTS" || read_kv_value "${MANIFEST_FILE}" "OPENED_UFW_PORT" || echo "")"
  validate_port_list "${ufw_ports}" || return 1
  ufw_comment="$(read_kv_value "${MANIFEST_FILE}" "OPENED_UFW_COMMENT" || echo "")"
  if [[ -n "${ufw_comment}" && ! "${ufw_comment}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    return 1
  fi

  # 新版逐条 firewalld 规则列表
  fw_rules="$(read_kv_value "${MANIFEST_FILE}" "OPENED_FIREWALLD_RULES" || echo "")"
  validate_firewalld_rules_list "${fw_rules}" || return 1

  # 旧清单遗留的合并 firewalld 字段：无法区分逐条归属，仅登记到 legacy 字段以便提醒人工核查
  legacy_fw_ports="$(read_kv_value "${MANIFEST_FILE}" "OPENED_FIREWALLD_PORTS" || read_kv_value "${MANIFEST_FILE}" "OPENED_FIREWALLD_PORT" || echo "")"
  validate_port_list "${legacy_fw_ports}" || return 1

  wrote_bbr="$(read_kv_value "${MANIFEST_FILE}" "WROTE_BBR" || echo "0")"
  [[ "${wrote_bbr}" == "0" || "${wrote_bbr}" == "1" ]] || return 1
  bbr_sha="$(read_kv_value "${MANIFEST_FILE}" "BBR_FILE_SHA256" || echo "")"
  if [[ -n "${bbr_sha}" && ! "${bbr_sha}" =~ ^[a-f0-9]{64}$ ]]; then
    return 1
  fi
  prev_qdisc="$(read_kv_value "${MANIFEST_FILE}" "PREV_QDISC" || echo "")"
  if [[ -n "${prev_qdisc}" && ! "${prev_qdisc}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    return 1
  fi
  prev_cc="$(read_kv_value "${MANIFEST_FILE}" "PREV_CC" || echo "")"
  if [[ -n "${prev_cc}" && ! "${prev_cc}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    return 1
  fi

  MANIFEST_VALID="1"
  MANIFEST_COMPLETE="${complete}"
  MANIFEST_INSTALL_MODE="${mode}"
  MANIFEST_SCRIPT_VER="${ver}"
  MANIFEST_CREATED_USER="${created_user}"
  MANIFEST_UFW_PORTS="${ufw_ports}"
  MANIFEST_UFW_COMMENT="${ufw_comment}"
  MANIFEST_FIREWALLD_RULES="${fw_rules}"
  MANIFEST_LEGACY_FIREWALLD_PORTS="${legacy_fw_ports}"
  MANIFEST_WROTE_BBR="${wrote_bbr}"
  MANIFEST_BBR_SHA256="${bbr_sha}"
  MANIFEST_PREV_QDISC="${prev_qdisc}"
  MANIFEST_PREV_CC="${prev_cc}"
  return 0
}

build_share_url() {
  local ip="$1"
  local port="$2"
  local sni="$3"
  local uuid="$4"
  local pub_key="$5"
  local short_id="$6"
  local node_name="$7"
  local host_part="${ip}"
  if [[ "${ip}" == *:* ]]; then
    host_part="[${ip}]"
  fi
  printf "vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#%s" \
    "${uuid}" "${host_part}" "${port}" "${sni}" "${pub_key}" "${short_id}" "${node_name}"
}

# 严格校验节点信息全部核心字段及完整 SHARE_URL 字段一致性
load_node_info_data() {
  INFO_NODE_IP=""
  INFO_NODE_PORT=""
  INFO_NODE_SNI=""
  INFO_NODE_UUID=""
  INFO_NODE_PBK=""
  INFO_NODE_SID=""
  INFO_NODE_NAME=""
  INFO_XRAY_VERSION=""
  INFO_SHARE_URL=""

  [[ -f "${INFO_FILE}" ]] || return 1
  validate_kv_file_structure "${INFO_FILE}" || return 1

  INFO_NODE_IP="$(read_kv_value "${INFO_FILE}" "NODE_IP" || echo "")"
  INFO_NODE_PORT="$(read_kv_value "${INFO_FILE}" "NODE_PORT" || echo "")"
  INFO_NODE_SNI="$(read_kv_value "${INFO_FILE}" "NODE_SNI" || echo "")"
  INFO_NODE_UUID="$(read_kv_value "${INFO_FILE}" "NODE_UUID" || echo "")"
  INFO_NODE_PBK="$(read_kv_value "${INFO_FILE}" "NODE_PBK" || echo "")"
  INFO_NODE_SID="$(read_kv_value "${INFO_FILE}" "NODE_SID" || echo "")"
  INFO_NODE_NAME="$(read_kv_value "${INFO_FILE}" "NODE_NAME" || echo "SY-Reality")"
  INFO_XRAY_VERSION="$(read_kv_value "${INFO_FILE}" "INSTALLED_XRAY_VERSION" || read_kv_value "${INFO_FILE}" "XRAY_VERSION" || echo "unknown")"
  INFO_SHARE_URL="$(read_kv_value "${INFO_FILE}" "SHARE_URL" || echo "")"

  validate_ip "${INFO_NODE_IP}" || return 1
  validate_port "${INFO_NODE_PORT}" || return 1
  validate_sni "${INFO_NODE_SNI}" || return 1
  validate_uuid "${INFO_NODE_UUID}" || return 1
  validate_x25519_key "${INFO_NODE_PBK}" || return 1
  validate_short_id "${INFO_NODE_SID}" || return 1
  [[ "${INFO_NODE_NAME}" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || return 1

  # 核对完整 SHARE_URL 与各字段精确一致，而非仅查 vless:// 前缀
  local expected_url
  expected_url="$(build_share_url "${INFO_NODE_IP}" "${INFO_NODE_PORT}" "${INFO_NODE_SNI}" "${INFO_NODE_UUID}" "${INFO_NODE_PBK}" "${INFO_NODE_SID}" "${INFO_NODE_NAME}")"
  [[ "${INFO_SHARE_URL}" == "${expected_url}" ]] || return 1
  return 0
}

# 严格结构化 JSON 一致性校验：必须具备 python3 或 jq 之一（禁止无解析器文本回退），
# 且严禁将 UUID / ShortId 等凭据传入子进程命令行参数（仅传受保护文件路径或经 stdin 传入）。
verify_info_matches_config() {
  [[ -r "${CONF_FILE}" && -r "${INFO_FILE}" ]] || return 1
  validate_kv_file_structure "${INFO_FILE}" || return 1
  validate_port "${INFO_NODE_PORT}" || return 1
  validate_uuid "${INFO_NODE_UUID}" || return 1
  validate_short_id "${INFO_NODE_SID}" || return 1
  validate_sni "${INFO_NODE_SNI}" || return 1

  if command -v python3 >/dev/null 2>&1; then
    local py_rc=0
    python3 - "${CONF_FILE}" "${INFO_FILE}" <<'PYEOF' || py_rc=$?
import json
import sys

cfg_path, info_path = sys.argv[1], sys.argv[2]


def load_kv(path):
    kv = {}
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if "='" not in line or not line.endswith("'"):
                return None
            k, rest = line.split("='", 1)
            v = rest[:-1]
            if not k or "'" in v:
                return None
            if k in kv:
                sys.stderr.write(f"duplicate key: {k}\n")
                return None
            kv[k] = v
    return kv


try:
    info = load_kv(info_path)
    if not info:
        sys.exit(1)
    exp_port_str = info.get("NODE_PORT", "")
    exp_uuid = info.get("NODE_UUID", "")
    exp_sid = info.get("NODE_SID", "")
    exp_sni = info.get("NODE_SNI", "")
    if not (exp_port_str.isdigit() and exp_uuid and exp_sid and exp_sni):
        sys.exit(1)
    exp_port = int(exp_port_str)
    with open(cfg_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)

if not isinstance(data, dict):
    sys.exit(1)
inbounds = data.get("inbounds")
if not isinstance(inbounds, list) or not inbounds:
    sys.exit(1)

target = None
for ib in inbounds:
    if isinstance(ib, dict) and ib.get("tag") == "vless-reality-in":
        target = ib
        break
if target is None:
    target = inbounds[0] if isinstance(inbounds[0], dict) else None
if not isinstance(target, dict):
    sys.exit(1)

port_val = target.get("port")
if type(port_val) is not int or port_val != exp_port:
    sys.exit(1)

settings = target.get("settings")
if not isinstance(settings, dict):
    sys.exit(1)
clients = settings.get("clients")
if not isinstance(clients, list) or not clients or not isinstance(clients[0], dict):
    sys.exit(1)
if clients[0].get("id") != exp_uuid:
    sys.exit(1)

stream = target.get("streamSettings")
if not isinstance(stream, dict):
    sys.exit(1)
reality = stream.get("realitySettings")
if not isinstance(reality, dict):
    sys.exit(1)

sids = reality.get("shortIds")
if not isinstance(sids, list) or not any(isinstance(x, str) and x == exp_sid for x in sids):
    sys.exit(1)

snames = reality.get("serverNames")
if not isinstance(snames, list) or not snames or not any(isinstance(x, str) and x == exp_sni for x in snames):
    sys.exit(1)

sys.exit(0)
PYEOF
    return "${py_rc}"
  fi

  if command -v jq >/dev/null 2>&1; then
    local jq_rc=0
    {
      printf '{"port":%s,"uuid":"%s","sid":"%s","sni":"%s"}\n' \
        "${INFO_NODE_PORT}" "${INFO_NODE_UUID}" "${INFO_NODE_SID}" "${INFO_NODE_SNI}"
      cat -- "${CONF_FILE}"
    } | jq -e -s '
      if (length == 2) then
        .[0] as $exp
        | .[1] as $cfg
        | if ($cfg | type == "object") and ($cfg.inbounds | type == "array") and (($cfg.inbounds | length) > 0) then
            (($cfg.inbounds | map(select(type == "object" and .tag == "vless-reality-in")) | .[0]) // $cfg.inbounds[0]) as $ib
            | ($ib | type == "object")
            and (($ib.port | type == "number") and ($ib.port == $exp.port))
            and ($ib.settings | type == "object")
            and ($ib.settings.clients | type == "array")
            and (($ib.settings.clients | length) > 0)
            and ($ib.settings.clients[0] | type == "object")
            and ($ib.settings.clients[0].id == $exp.uuid)
            and ($ib.streamSettings | type == "object")
            and ($ib.streamSettings.realitySettings | type == "object")
            and ($ib.streamSettings.realitySettings.shortIds | type == "array")
            and (($ib.streamSettings.realitySettings.shortIds | map(select(type == "string" and . == $exp.sid)) | length) > 0)
            and ($ib.streamSettings.realitySettings.serverNames | type == "array")
            and (($ib.streamSettings.realitySettings.serverNames | length) > 0)
            and (($ib.streamSettings.realitySettings.serverNames | map(select(type == "string" and . == $exp.sni)) | length) > 0)
          else
            false
          end
      else
        false
      end
    ' >/dev/null 2>&1 || jq_rc=$?
    return "${jq_rc}"
  fi

  log_error "当前系统未安装 python3 或 jq，无法执行严格的结构化 JSON 配置一致性校验，已中止操作。请先安装 python3 或 jq 后重试。"
  return 2
}

install_dependencies() {
  local missing=()
  local cmd
  for cmd in curl unzip openssl sha256sum ss awk flock; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      missing+=("${cmd}")
    fi
  done
  local need_json_parser="0"
  if ! command -v python3 >/dev/null 2>&1 && ! command -v jq >/dev/null 2>&1; then
    need_json_parser="1"
  fi

  if command -v apt-get >/dev/null 2>&1; then
    if [[ ${#missing[@]} -gt 0 || "${need_json_parser}" == "1" ]] || ! command -v qrencode >/dev/null 2>&1; then
      log_info "正在检查并安装必要基础工具（curl / unzip / openssl / ca-certificates / iproute2 / gawk / util-linux / jq / qrencode）..."
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq curl unzip openssl ca-certificates iproute2 gawk util-linux >/dev/null
      if [[ "${need_json_parser}" == "1" ]]; then
        apt-get install -y -qq jq >/dev/null 2>&1 || apt-get install -y -qq python3 >/dev/null 2>&1 || true
      fi
      apt-get install -y -qq qrencode >/dev/null 2>&1 || true
    fi
  elif command -v dnf >/dev/null 2>&1; then
    if [[ ${#missing[@]} -gt 0 || "${need_json_parser}" == "1" ]]; then
      log_info "正在检查并安装必要基础工具..."
      dnf install -y -q curl unzip openssl ca-certificates iproute gawk util-linux >/dev/null
      if [[ "${need_json_parser}" == "1" ]]; then
        dnf install -y -q jq >/dev/null 2>&1 || dnf install -y -q python3 >/dev/null 2>&1 || true
      fi
      dnf install -y -q qrencode >/dev/null 2>&1 || true
    fi
  elif command -v yum >/dev/null 2>&1; then
    if [[ ${#missing[@]} -gt 0 || "${need_json_parser}" == "1" ]]; then
      log_info "正在检查并安装必要基础工具..."
      yum install -y -q curl unzip openssl ca-certificates iproute gawk util-linux >/dev/null
      if [[ "${need_json_parser}" == "1" ]]; then
        yum install -y -q jq >/dev/null 2>&1 || yum install -y -q python3 >/dev/null 2>&1 || true
      fi
      yum install -y -q qrencode >/dev/null 2>&1 || true
    fi
  else
    if [[ ${#missing[@]} -gt 0 ]]; then
      die "未识别系统包管理器，且缺少必要工具：${missing[*]}，请手动安装后重试。"
    fi
  fi

  if ! command -v python3 >/dev/null 2>&1 && ! command -v jq >/dev/null 2>&1; then
    die "当前系统缺少结构化 JSON 解析器（python3 或 jq），后续维护校验将无法工作，请先安装 python3 或 jq 后重试。"
  fi
}

# 严格输入白名单校验函数
validate_port() {
  local p="$1"
  [[ "${p}" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#${p} >= 1 && 10#${p} <= 65535 ))
}

validate_sni() {
  local d="$1"
  [[ "${d}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

validate_uuid() {
  local u="$1"
  [[ "${u}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

validate_x25519_key() {
  local k="$1"
  [[ "${k}" =~ ^[A-Za-z0-9+/_-]{43,44}=?$ ]]
}

validate_short_id() {
  local s="$1"
  [[ "${s}" =~ ^[a-f0-9]{16}$ ]]
}

validate_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets=()
  IFS='.' read -r -a octets <<< "${ip}"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  local o
  for o in "${octets[@]}"; do
    if [[ "${o}" =~ ^0[0-9]+$ ]] || (( 10#${o} < 0 || 10#${o} > 255 )); then
      return 1
    fi
  done
  [[ "${ip}" != "0.0.0.0" && "${ip}" != "255.255.255.255" ]]
}

validate_ipv6() {
  local ip="$1"
  [[ "${ip}" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  [[ "${ip}" == *:*:* ]] || return 1
  [[ "${ip}" != *:::* ]] || return 1
  if [[ "${ip}" =~ ^:[^:] || "${ip}" =~ [^:]:$ ]]; then
    return 1
  fi
  local without_dc="${ip//::/}"
  local dc_count=$(( (${#ip} - ${#without_dc}) / 2 ))
  (( dc_count <= 1 )) || return 1

  local tmp="${ip//::/:}"
  tmp="${tmp#:}"
  tmp="${tmp%:}"
  local -a groups=()
  if [[ -n "${tmp}" ]]; then
    IFS=':' read -r -a groups <<< "${tmp}"
  fi
  local g
  for g in "${groups[@]}"; do
    [[ "${g}" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
  done
  if (( dc_count == 1 )); then
    (( ${#groups[@]} >= 1 && ${#groups[@]} <= 7 ))
  else
    (( ${#groups[@]} == 8 ))
  fi
}

validate_ip() {
  local ip="$1"
  validate_ipv4 "${ip}" || validate_ipv6 "${ip}"
}

detect_listen_addr() {
  local pub_ip="${1:-}"
  if [[ "${pub_ip}" == *:* ]]; then
    echo "::"
    return
  fi
  if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] \
    && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "0" ]] \
    && [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)" == "0" ]]; then
    echo "::"
  else
    echo "0.0.0.0"
  fi
}

sanitize_node_name() {
  local raw="$1"
  local clean
  clean="$(printf '%s' "${raw}" | tr -cd 'A-Za-z0-9_-')"
  if [[ -z "${clean}" ]]; then
    clean="SY-Reality"
  fi
  printf '%s' "${clean:0:32}"
}

# 返回码：0=已确认占用，1=查询成功且空闲，2=ss 查询失败或不可用
is_port_in_use() {
  local p="$1" out="" ss_rc=0
  command -v ss >/dev/null 2>&1 || return 2
  out="$(ss -tlnH 2>/dev/null)" || ss_rc=$?
  (( ss_rc == 0 )) || return 2
  printf '%s\n' "${out}" | awk -v port="${p}" '
    {
      n = split($4, parts, ":")
      if (parts[n] == port) { found = 1; exit }
    }
    END { exit !found }
  '
}

# 返回码约定：
#   0 = 已确认目标端口由主进程持有
#   1 = 查询成功但确认未由主进程监听
#   2 = 查询过程失败（systemctl show MainPID 失败、MainPID 异常、或 ss 不可用/执行失败）
is_port_owned_by_service() {
  local p="$1"
  command -v systemctl >/dev/null 2>&1 || return 2
  command -v ss >/dev/null 2>&1 || return 2

  local main_pid_raw="" pid_rc=0 main_pid=""
  main_pid_raw="$(systemctl show -p MainPID --value "${SERVICE_NAME}" 2>/dev/null)" || pid_rc=$?
  if (( pid_rc != 0 )); then
    return 2
  fi
  main_pid="$(printf '%s' "${main_pid_raw}" | tr -d '[:space:]')"
  if [[ "${main_pid}" == "0" ]]; then
    return 1
  fi
  if [[ ! "${main_pid}" =~ ^[1-9][0-9]*$ ]]; then
    return 2
  fi

  local ss_out="" ss_rc=0
  ss_out="$(ss -tlnpH 2>/dev/null)" || ss_rc=$?
  if (( ss_rc != 0 )); then
    return 2
  fi

  printf '%s\n' "${ss_out}" | awk -v port="${p}" -v pid="pid=${main_pid}," -v pid2="pid=${main_pid})" '
    {
      n = split($4, parts, ":")
      if (parts[n] == port && (index($0, pid) > 0 || index($0, pid2) > 0)) {
        found = 1
        exit
      }
    }
    END { exit !found }
  '
}

verify_service_and_port() {
  local port="$1"
  sleep "${VERIFY_DELAY_SEC}"
  systemctl is-active --quiet "${SERVICE_NAME}" || return 1
  is_port_owned_by_service "${port}" || return 1
  sleep "${VERIFY_DELAY_SEC}"
  systemctl is-active --quiet "${SERVICE_NAME}" || return 1
  is_port_owned_by_service "${port}" || return 1
  return 0
}

# 严格查询 systemd 单元状态（输出 LoadState|ActiveState|SubState），查询失败或管理器不可达一律返回非零
query_systemd_unit_state() {
  local unit="$1"
  command -v systemctl >/dev/null 2>&1 || return 1
  local out load="" active="" sub=""
  out="$(systemctl show -p LoadState -p ActiveState -p SubState "${unit}" 2>/dev/null)" || return 1
  load="$(printf '%s\n' "${out}" | awk -F'=' '/^LoadState=/{print $2; exit}')"
  active="$(printf '%s\n' "${out}" | awk -F'=' '/^ActiveState=/{print $2; exit}')"
  sub="$(printf '%s\n' "${out}" | awk -F'=' '/^SubState=/{print $2; exit}')"
  if [[ -z "${load}" || -z "${active}" ]]; then
    return 1
  fi
  printf '%s|%s|%s\n' "${load}" "${active}" "${sub}"
}

# 严格查询 systemd 单元开机启用状态，查询异常或输出无法识别一律返回非零
query_systemd_unit_enabled_state() {
  local unit="$1"
  local known_load_state="${2:-}"
  command -v systemctl >/dev/null 2>&1 || return 1
  local out="" rc=0
  out="$(systemctl is-enabled "${unit}" 2>/dev/null)" || rc=$?
  out="$(printf '%s' "${out}" | head -n 1 | tr -d '[:space:]')"
  case "${out}" in
    enabled|enabled-runtime|static|indirect|linked|linked-runtime|alias|generated)
      (( rc == 0 )) || return 1
      printf '%s\n' "${out}"
      return 0
      ;;
    disabled|masked|masked-runtime)
      (( rc == 1 )) || return 1
      printf '%s\n' "${out}"
      return 0
      ;;
    not-found)
      (( rc == 1 || rc == 4 )) || return 1
      printf 'not-found\n'
      return 0
      ;;
    "")
      if [[ "${known_load_state}" == "not-found" ]] && (( rc == 1 || rc == 4 )); then
        printf 'not-found\n'
        return 0
      fi
      return 1
      ;;
    *)
      return 1
      ;;
  esac
}

# 返回码：0=端口被其他程序占用，1=确认空闲或由本服务占用，2=查询失败
is_port_in_use_by_other() {
  local p="$1" probe_rc=0 owner_rc=0
  is_port_in_use "${p}" || probe_rc=$?
  case "${probe_rc}" in
    1) return 1 ;;
    2) return 2 ;;
  esac
  is_port_owned_by_service "${p}" || owner_rc=$?
  case "${owner_rc}" in
    0) return 1 ;;
    1) return 0 ;;
    *) return 2 ;;
  esac
}

choose_port() {
  local port_rc=0
  if [[ -n "${NODE_PORT:-}" ]]; then
    if ! validate_port "${NODE_PORT}"; then
      die "自定义端口 NODE_PORT=${NODE_PORT} 无效，请填写 1~65535 之间且无前导零的纯数字。"
    fi
    is_port_in_use_by_other "${NODE_PORT}" || port_rc=$?
    case "${port_rc}" in
      0) die "自定义端口 ${NODE_PORT} 已被其他程序占用，请更换端口后重试。" ;;
      1) printf '%s\n' "${NODE_PORT}"; return 0 ;;
      *) die "无法可靠查询自定义端口 ${NODE_PORT}（ss 查询失败），为防止误判端口冲突已中止安装。" ;;
    esac
  fi

  is_port_in_use_by_other 443 || port_rc=$?
  case "${port_rc}" in
    1) printf '443\n'; return 0 ;;
    2) die "无法可靠查询 TCP 443（ss 查询失败），为防止误判端口状态已中止安装。" ;;
  esac

  log_warn "检测到 443 端口已被其他程序占用（例如建站程序），将自动选择未占用的随机高位端口。"
  local i candidate candidate_rc=0
  for i in $(seq 1 30); do
    candidate_rc=0
    candidate="$(( ( $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 35000 ) + 20000 ))"
    is_port_in_use "${candidate}" || candidate_rc=$?
    case "${candidate_rc}" in
      1) printf '%s\n' "${candidate}"; return 0 ;;
      2) die "无法可靠查询候选端口 ${candidate}（ss 查询失败），已中止安装。" ;;
    esac
  done
  die "未能自动找到空闲端口，请通过 NODE_PORT=xxxx 手动指定。"
}

test_sni_tls13() {
  local domain="$1"
  timeout 6 openssl s_client -connect "${domain}:443" -servername "${domain}" -tls1_3 </dev/null >/dev/null 2>&1
}

choose_sni() {
  if [[ -n "${NODE_SNI:-}" ]]; then
    if ! validate_sni "${NODE_SNI}"; then
      die "自定义伪装域名 NODE_SNI=${NODE_SNI} 格式无效。"
    fi
    if ! test_sni_tls13 "${NODE_SNI}"; then
      log_warn "当前服务器访问 ${NODE_SNI}:443 的 TLSv1.3 握手探测未通过，将继续使用但请确认连通性。"
    fi
    echo "${NODE_SNI}"
    return
  fi

  local domain
  for domain in "${DEFAULT_SNI_LIST[@]}"; do
    if test_sni_tls13 "${domain}"; then
      echo "${domain}"
      return
    fi
  done

  log_warn "自动探测预设伪装域名均超时，回退使用默认域名 ${DEFAULT_SNI_LIST[0]}。"
  echo "${DEFAULT_SNI_LIST[0]}"
}

detect_public_ip() {
  if [[ -n "${NODE_IP:-}" ]]; then
    validate_ip "${NODE_IP}" || die "自定义 NODE_IP=${NODE_IP} 不是合法的公网 IPv4/IPv6 地址。"
    printf '%s' "${NODE_IP}"
    return
  fi

  local ip=""
  local url
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip="$(curl -4 -fsS --max-time 6 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if validate_ipv4 "${ip}"; then
      printf '%s' "${ip}"
      return
    fi
  done

  for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
    ip="$(curl -6 -fsS --max-time 6 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if validate_ipv6 "${ip}"; then
      printf '%s' "${ip}"
      return
    fi
  done

  die "无法自动获取服务器公网 IP，请检查网络连接或使用 NODE_IP=你的公网IP 重新执行。"
}

fetch_latest_xray_version() {
  local api_url="https://api.github.com/repos/${XRAY_REPO}/releases/latest"
  local tag=""
  local raw_api
  raw_api="$(curl -fsSL --max-time 15 -H "Accept: application/vnd.github+json" "${api_url}" 2>/dev/null || true)"
  if [[ -n "${raw_api}" ]]; then
    tag="$(printf '%s\n' "${raw_api}" | awk -F'"' '/"tag_name"[ \t]*:/{print $4; exit}')"
  fi

  if [[ -z "${tag}" ]]; then
    local effective_url
    effective_url="$(curl -fsSLI --max-time 15 -o /dev/null -w '%{url_effective}' "https://github.com/${XRAY_REPO}/releases/latest" || true)"
    tag="${effective_url##*/}"
  fi

  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
    die "无法从 GitHub 获取官方 Xray-core 最新版本号，请确认本台 VPS 可以访问 github.com。"
  fi
  echo "${tag}"
}

resolve_target_xray_version() {
  local req="${XRAY_VERSION:-}"
  if [[ -z "${req}" ]]; then
    echo "${PINNED_XRAY_VERSION}"
    return
  fi
  if [[ "${req}" == "latest" ]]; then
    fetch_latest_xray_version
    return
  fi
  if [[ ! "${req}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
    die "自定义 XRAY_VERSION=${req} 格式无效（示例：v26.11.9 或 latest）。"
  fi
  echo "${req}"
}

get_pinned_sha256() {
  local version="$1"
  local arch="$2"
  if [[ "${version}" != "${PINNED_XRAY_VERSION}" ]]; then
    echo ""
    return
  fi
  case "${arch}" in
    64)        echo "${PINNED_SHA256_64}" ;;
    arm64-v8a) echo "${PINNED_SHA256_ARM64}" ;;
    *)         echo "" ;;
  esac
}

download_and_stage_xray() {
  local arch="$1"
  local version="$2"
  local stage_dir="$3"
  local zip_name="Xray-linux-${arch}.zip"
  local base_url="https://github.com/${XRAY_REPO}/releases/download/${version}"
  local zip_url="${base_url}/${zip_name}"
  local dgst_url="${base_url}/${zip_name}.dgst"
  local zip_path="${stage_dir}/${zip_name}"
  local dgst_path="${stage_dir}/${zip_name}.dgst"

  log_info "正在从官方 GitHub 仓库下载 Xray-core ${version}（${zip_name}）..."
  curl -fSL --retry 3 --max-time 120 -o "${zip_path}" "${zip_url}" \
    || die "下载 Xray-core 失败：${zip_url}"

  local expected_sha actual_sha pinned_sha
  pinned_sha="$(get_pinned_sha256 "${version}" "${arch}")"
  actual_sha="$(sha256sum "${zip_path}" | awk '{print tolower($1)}')"

  if [[ -n "${pinned_sha}" ]]; then
    expected_sha="${pinned_sha}"
    if [[ "${expected_sha}" != "${actual_sha}" ]]; then
      die "内置固定 SHA2-256 校验不匹配！预期=${expected_sha} 实际=${actual_sha}，已中止安装。"
    fi
    log_ok "内置已审核 SHA2-256 校验通过（${actual_sha:0:16}...）"
  else
    log_warn "当前版本 ${version} 非内置固定版本，将使用 GitHub 发布页同源 .dgst 文件校验 SHA2-256。"
    curl -fSL --retry 3 --max-time 30 -o "${dgst_path}" "${dgst_url}" \
      || die "下载官方 SHA256 校验文件失败：${dgst_url}"
    expected_sha="$(awk -F'=' '/^SHA2-256[ \t]*=/{gsub(/[ \t\r]/, "", $2); print tolower($2); exit}' "${dgst_path}")"
    if [[ ! "${expected_sha}" =~ ^[a-f0-9]{64}$ ]]; then
      die "官方 .dgst 校验文件格式异常，已中止安装以确保安全。"
    fi
    if [[ "${expected_sha}" != "${actual_sha}" ]]; then
      die "SHA2-256 校验不匹配！预期=${expected_sha} 实际=${actual_sha}，已中止安装。"
    fi
    log_ok "官方 .dgst SHA2-256 校验通过（${actual_sha:0:16}...）"
  fi

  mkdir -p "${stage_dir}/extract"
  unzip -q -o "${zip_path}" -d "${stage_dir}/extract"
  [[ -f "${stage_dir}/extract/xray" ]] || die "解压后未找到 xray 主程序。"
  chmod 0755 "${stage_dir}/extract/xray"
}

install_staged_xray() {
  local extract_dir="$1"
  install -d -m 0755 "${APP_DIR}" "${APP_DIR}/bin" "${XRAY_SHARE_DIR}" || return 1
  install -m 0755 "${extract_dir}/xray" "${XRAY_BIN}" || return 1
  if [[ -f "${extract_dir}/geoip.dat" ]]; then
    install -m 0644 "${extract_dir}/geoip.dat" "${XRAY_SHARE_DIR}/geoip.dat" || return 1
  fi
  if [[ -f "${extract_dir}/geosite.dat" ]]; then
    install -m 0644 "${extract_dir}/geosite.dat" "${XRAY_SHARE_DIR}/geosite.dat" || return 1
  fi
  local ver_line
  ver_line="$("${XRAY_BIN}" version 2>/dev/null | awk 'NR==1{print}' || true)"
  log_ok "已安装隔离路径官方 Xray-core（${XRAY_BIN}）：${ver_line}"
  return 0
}

verify_existing_service_user() {
  local uid gid shell grp_gid grp_members passwd_entry group_entry
  passwd_entry="$(getent passwd "${SERVICE_USER}" 2>/dev/null || true)"
  [[ -n "${passwd_entry}" ]] || return 1

  uid="$(printf '%s' "${passwd_entry}" | awk -F':' '{print $3}')"
  gid="$(printf '%s' "${passwd_entry}" | awk -F':' '{print $4}')"
  shell="$(printf '%s' "${passwd_entry}" | awk -F':' '{print $7}')"

  if [[ ! "${uid}" =~ ^[0-9]+$ ]] || (( uid == 0 || uid >= 1000 )); then
    log_error "已存在同名用户 ${SERVICE_USER} 的 UID=${uid} 非系统受限账号（须为 1~999），拒绝复用。"
    return 1
  fi

  case "${shell}" in
    */nologin|/bin/false|/usr/bin/false) ;;
    *)
      log_error "已存在同名用户 ${SERVICE_USER} 的 Shell=${shell} 允许登录，不符合最小权限要求，拒绝复用。"
      return 1
      ;;
  esac

  group_entry="$(getent group "${SERVICE_USER}" 2>/dev/null || true)"
  if [[ -z "${group_entry}" ]]; then
    log_error "已存在同名用户 ${SERVICE_USER} 但缺少对应同名主组，拒绝复用。"
    return 1
  fi

  grp_gid="$(printf '%s' "${group_entry}" | awk -F':' '{print $3}')"
  grp_members="$(printf '%s' "${group_entry}" | awk -F':' '{print $4}')"
  if [[ "${gid}" != "${grp_gid}" ]]; then
    log_error "用户 ${SERVICE_USER} 主组 GID(${gid}) 与组 ${SERVICE_USER}(${grp_gid}) 不一致，拒绝复用。"
    return 1
  fi
  if [[ -n "${grp_members}" && "${grp_members}" != "${SERVICE_USER}" ]]; then
    log_error "用户组 ${SERVICE_USER} 包含其他成员（${grp_members}），会导致 0640 配置文件泄露，拒绝复用。"
    return 1
  fi
  return 0
}

ensure_service_user() {
  if id -u "${SERVICE_USER}" >/dev/null 2>&1; then
    verify_existing_service_user || die "系统账号 ${SERVICE_USER} 身份核验未通过，为防权限冲突与配置泄露已中止。"
    log_info "已核验并安全复用专用系统账号：${SERVICE_USER}（无登录权限、独立空组）"
  else
    local existing_grp
    existing_grp="$(getent group "${SERVICE_USER}" 2>/dev/null || true)"
    if [[ -n "${existing_grp}" ]]; then
      local members
      members="$(printf '%s' "${existing_grp}" | awk -F':' '{print $4}')"
      if [[ -n "${members}" ]]; then
        die "已存在同名用户组 ${SERVICE_USER} 且包含其他成员（${members}），拒绝创建复用。"
      fi
    fi
    local nologin_bin="/usr/sbin/nologin"
    [[ -x "${nologin_bin}" ]] || nologin_bin="/sbin/nologin"
    [[ -x "${nologin_bin}" ]] || nologin_bin="/bin/false"
    if [[ -n "${existing_grp}" ]]; then
      useradd --system --no-create-home --gid "${SERVICE_USER}" --shell "${nologin_bin}" "${SERVICE_USER}"
    else
      useradd --system --no-create-home --user-group --shell "${nologin_bin}" "${SERVICE_USER}"
    fi
    MANIFEST_CREATED_USER="1"
    log_ok "已创建专用最小权限系统运行用户：${SERVICE_USER}（禁止登录）"
  fi
}

generate_reality_credentials() {
  local uuid x25519_out priv_key pub_key short_id

  uuid="$("${XRAY_BIN}" uuid | tr -d '[:space:]')"
  validate_uuid "${uuid}" || die "ERR_UUID_INVALID：生成的 UUID 格式异常，已中止安装。"

  x25519_out="$("${XRAY_BIN}" x25519)"
  priv_key="$(printf '%s\n' "${x25519_out}" | awk -F':' '/^Private[ \t]*[Kk]ey[ \t]*:/{gsub(/[ \t\r]/, "", $2); print $2; exit}')"
  pub_key="$(printf '%s\n' "${x25519_out}" | awk -F':' '/^(Password([ \t]*\([ \t]*Public[ \t]*[Kk]ey[ \t]*\))?|Public[ \t]*[Kk]ey)[ \t]*:/{gsub(/[ \t\r]/, "", $2); print $2; exit}')"

  local has_priv="no" has_pub="no" priv_ok="no" pub_ok="no"
  [[ -n "${priv_key}" ]] && has_priv="yes"
  [[ -n "${pub_key}" ]] && has_pub="yes"
  validate_x25519_key "${priv_key}" && priv_ok="yes"
  validate_x25519_key "${pub_key}" && pub_ok="yes"

  if [[ "${priv_ok}" != "yes" || "${pub_ok}" != "yes" || "${priv_key}" == "${pub_key}" ]]; then
    local ver_line
    ver_line="$("${XRAY_BIN}" version 2>/dev/null | awk 'NR==1{print}' || echo unknown)"
    die "ERR_X25519_PARSE：解析 X25519 密钥失败（version=${ver_line}, has_private_label=${has_priv}, has_public_label=${has_pub}, private_format_ok=${priv_ok}, public_format_ok=${pub_ok}）。为保护密钥安全，未输出任何原始文本。"
  fi

  short_id="$(openssl rand -hex 8)"
  validate_short_id "${short_id}" || die "ERR_SHORTID_INVALID：生成 ShortId 失败。"

  GEN_UUID="${uuid}"
  GEN_PRIV_KEY="${priv_key}"
  GEN_PUB_KEY="${pub_key}"
  GEN_SHORT_ID="${short_id}"
}

write_xray_config() {
  local port="$1"
  local sni="$2"
  local uuid="$3"
  local priv_key="$4"
  local short_id="$5"
  local pub_ip="$6"
  local listen_addr
  listen_addr="$(detect_listen_addr "${pub_ip}")"

  install -d -m 0750 -o root -g "${SERVICE_USER}" "${CONF_DIR}"

  atomic_write_file "${CONF_FILE}" 0640 "root:${SERVICE_USER}" <<EOF
{
  "log": {
    "access": "none",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-reality-in",
      "listen": "${listen_addr}",
      "port": ${port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${sni}:443",
          "xver": 0,
          "serverNames": [
            "${sni}"
          ],
          "privateKey": "${priv_key}",
          "shortIds": [
            "${short_id}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": [
          "127.0.0.0/8",
          "10.0.0.0/8",
          "100.64.0.0/10",
          "169.254.0.0/16",
          "172.16.0.0/12",
          "192.168.0.0/16",
          "::1/128",
          "fc00::/7",
          "fe80::/10"
        ],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF

  XRAY_LOCATION_ASSET="${XRAY_SHARE_DIR}" "${XRAY_BIN}" run -test -config "${CONF_FILE}" >/dev/null \
    || die "生成的 Xray 配置文件语法校验未通过，已停止启动。"
  log_ok "已原子写入受文件权限保护（0640，仅 root 与 ${SERVICE_USER} 可读）的配置文件并通过 Xray 官方语法校验。"
}

write_systemd_service_unit() {
  local sandbox_directives=""
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
    log_warn "检测到当前 VPS 为容器虚拟化（LXC/OpenVZ），已启用兼容模式最小权限加固（跳过只读挂载命名空间）。"
  else
    sandbox_directives=$'PrivateTmp=true\nProtectSystem=strict\nProtectHome=true\nProtectKernelTunables=true\nProtectKernelModules=true\nProtectControlGroups=true\nReadOnlyPaths='"${CONF_DIR} ${APP_DIR}"
  fi

  atomic_write_file "${SERVICE_FILE}" 0644 "root:root" <<EOF
[Unit]
Description=SY Minimal Secure Xray VLESS-REALITY Service
Documentation=https://xtls.github.io/
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
Environment="XRAY_LOCATION_ASSET=${XRAY_SHARE_DIR}"
ExecStart=${XRAY_BIN} run -config ${CONF_FILE}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

# Systemd 最小权限沙箱加固（不具备 root 与提权能力）
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
RestrictSUIDSGID=true
LockPersonality=true
${sandbox_directives}

[Install]
WantedBy=multi-user.target
EOF
}

write_systemd_service() {
  local port="$1"
  write_systemd_service_unit || return 1
  systemctl daemon-reload || return 1
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
  systemctl restart "${SERVICE_NAME}" || return 1
  verify_service_and_port "${port}" || return 1
  log_ok "已配置并启动最小权限沙箱服务（${SERVICE_NAME}.service），且已双重验证端口归属。"
  return 0
}

# 返回码：0=存在公网 Anywhere 放行，1=无目标入站放行规则，2=仅存在来源/接口受限放行规则（无法确认公网客户端可用），3=查询失败
ufw_rule_exists() {
  local port="$1"
  local out="" rc=0
  out="$(ufw status 2>/dev/null)" || rc=$?
  if (( rc != 0 )); then
    return 3
  fi
  printf '%s\n' "${out}" | awk -v p="${port}" '
    {
      # 先剥离行内 # 注释与首尾空白，避免注释中的 ALLOW / Anywhere 干扰规则动作与来源解析
      line = $0
      sub(/[ \t]*#.*$/, "", line)
      sub(/^[ \t\r]+/, "", line)
      sub(/[ \t\r]+$/, "", line)
      if (line == "") next

      n = split(line, f, /[ \t]+/)
      if (n < 3) next
      if (f[1] != p "/tcp" && f[1] != p) next

      idx = 2
      is_v6 = 0
      if (idx <= n && f[idx] == "(v6)") {
        is_v6 = 1
        idx++
      }

      # 仅识别入站放行动作（ALLOW / ALLOW IN），显式排除 DENY/REJECT/LIMIT 及 OUT/FWD 规则
      if (idx > n || f[idx] != "ALLOW") next
      idx++
      if (idx <= n && (f[idx] == "OUT" || f[idx] == "FWD")) next
      if (idx <= n && f[idx] == "IN") idx++
      if (idx > n) next

      if (f[idx] == "Anywhere") {
        idx++
        if (idx <= n && f[idx] == "(v6)") idx++
        if (idx > n) {
          if (is_v6) public_v6 = 1
          else public_v4 = 1
        } else {
          restricted = 1
        }
      } else {
        restricted = 1
      }
    }
    END {
      if (public_v4) exit 0
      if (restricted) exit 2
      if (public_v6) exit 0
      exit 1
    }
  '
}

# 严格按结构字段解析 `ufw status numbered` 匹配精确归属规则：
# 必须同时满足：目标精确等于 port/tcp（含可选 (v6)）、动作为 ALLOW IN（或 ALLOW）、
# 来源精确为 Anywhere（含可选 (v6)）、注释精确全等于目标 comment（绝不做子串匹配）。
ufw_find_exact_owned_rule_numbers() {
  local numbered="$1"
  local port="$2"
  local comment="$3"
  printf '%s\n' "${numbered}" | awk -v target_port="${port}/tcp" -v target_cmt="${comment}" '
    function trim(s) {
      sub(/^[ \t\r]+/, "", s)
      sub(/[ \t\r]+$/, "", s)
      return s
    }
    /^\[[ \t]*[0-9]+\]/ {
      hash_pos = index($0, "#")
      if (hash_pos == 0) next
      cmt = trim(substr($0, hash_pos + 1))
      if (cmt != target_cmt) next

      left = substr($0, 1, hash_pos - 1)
      close_br = index(left, "]")
      if (close_br == 0) next
      num = trim(substr(left, 2, close_br - 2))
      if (num !~ /^[0-9]+$/) next

      body = trim(substr(left, close_br + 1))
      n = split(body, f, /[ \t]+/)
      if (n < 3) next

      # 1. 目标端口与协议（允许 443/tcp 或 443/tcp (v6)）
      idx = 1
      if (f[idx] != target_port) next
      idx++
      if (idx <= n && f[idx] == "(v6)") idx++

      # 2. 动作与方向（ALLOW IN 或 ALLOW）
      if (idx > n || f[idx] != "ALLOW") next
      idx++
      if (idx <= n && f[idx] == "IN") idx++

      # 3. 来源必须为 Anywhere 或 Anywhere (v6)（排除限定来源 IP 的管理员自定义规则）
      if (idx > n || f[idx] != "Anywhere") next
      idx++
      if (idx <= n && f[idx] == "(v6)") idx++

      # 不允许存在未识别的额外后缀字段
      if (idx <= n) next

      print num
    }
  ' | sort -rn
}

# 严格区分 UFW 状态：missing（工具缺失）| active | inactive | error（查询异常或输出无法判定）
query_ufw_status() {
  if ! command -v ufw >/dev/null 2>&1; then
    echo "missing"
    return 0
  fi
  local out="" rc=0
  out="$(ufw status 2>/dev/null)" || rc=$?
  if (( rc != 0 )); then
    echo "error:${rc}"
    return 1
  fi
  if printf '%s\n' "${out}" | grep -Eiq '^Status:[[:space:]]+active([[:space:]]|$)'; then
    echo "active"
    return 0
  fi
  if printf '%s\n' "${out}" | grep -Eiq '^Status:[[:space:]]+inactive([[:space:]]|$)'; then
    echo "inactive"
    return 0
  fi
  echo "error:unknown_output"
  return 1
}

# 严格区分 firewalld 运行状态：missing（工具缺失）| active | inactive（明确停用/未安装单元）| error（查询异常）
query_firewalld_service_state() {
  if ! command -v firewall-cmd >/dev/null 2>&1; then
    echo "missing"
    return 0
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "error:no_systemctl"
    return 1
  fi
  local rc=0
  systemctl is-active --quiet firewalld 2>/dev/null || rc=$?
  if (( rc == 0 )); then
    echo "active"
    return 0
  elif (( rc == 3 || rc == 4 )); then
    echo "inactive"
    return 0
  else
    echo "error:${rc}"
    return 1
  fi
}

# 倒序精准删除且每次删除前重新确认编号仍指向精确归属规则，防止编号漂移误删
ufw_delete_owned_port_rules() {
  local port="$1"
  local comment="$2"
  local numbered="" num_rc=0 nums="" num="" all_ok="1"
  numbered="$(ufw status numbered 2>/dev/null)" || num_rc=$?
  if (( num_rc != 0 )) || [[ -z "${numbered}" ]]; then
    return 1
  fi

  nums="$(ufw_find_exact_owned_rule_numbers "${numbered}" "${port}" "${comment}")"
  if [[ -z "${nums}" ]]; then
    return 2
  fi

  while IFS= read -r num; do
    [[ -z "${num}" ]] && continue
    # 删除前二次核对当前编号仍精确匹配本项目规则
    local fresh_numbered="" fresh_rc=0 fresh_nums=""
    fresh_numbered="$(ufw status numbered 2>/dev/null)" || fresh_rc=$?
    if (( fresh_rc != 0 )) || [[ -z "${fresh_numbered}" ]]; then
      log_warn "刷新 UFW 规则列表失败（rc=${fresh_rc}），已跳过编号 [${num}] 删除以防误删。"
      all_ok="0"
      continue
    fi
    fresh_nums="$(ufw_find_exact_owned_rule_numbers "${fresh_numbered}" "${port}" "${comment}")"
    if ! printf '%s\n' "${fresh_nums}" | grep -Fxq -- "${num}"; then
      log_warn "UFW 规则编号 [${num}] 状态发生变化，已跳过该条删除以防误删。"
      all_ok="0"
      continue
    fi
    if ! ufw --force delete "${num}" >/dev/null 2>&1; then
      all_ok="0"
    fi
  done <<< "${nums}"

  [[ "${all_ok}" == "1" ]]
}

open_firewall_port() {
  local port="$1"
  local ufw_state="" fw_state=""
  ufw_state="$(query_ufw_status || true)"
  fw_state="$(query_firewalld_service_state || true)"

  case "${ufw_state}" in
    active)
      local ufw_exists_rc=0
      ufw_rule_exists "${port}" || ufw_exists_rc=$?
      if csv_list_contains "${MANIFEST_UFW_PORTS}" "${port}" && [[ -n "${MANIFEST_UFW_COMMENT}" ]]; then
        local ufw_num_out="" ufw_num_rc=0 ufw_owned_nums=""
        ufw_num_out="$(ufw status numbered 2>/dev/null)" || ufw_num_rc=$?
        if (( ufw_num_rc != 0 )) || [[ -z "${ufw_num_out}" ]]; then
          log_warn "[防火墙检查失败] 查询真实 UFW 编号规则异常（rc=${ufw_num_rc}），未自动修改 ${port}/tcp，请人工核查。"
        else
          ufw_owned_nums="$(ufw_find_exact_owned_rule_numbers "${ufw_num_out}" "${port}" "${MANIFEST_UFW_COMMENT}")"
          if [[ -n "${ufw_owned_nums}" ]]; then
            log_info "[防火墙已确认] UFW 规则 ${port}/tcp（注释 ${MANIFEST_UFW_COMMENT}）已由本项目登记且当前仍生效，保持原记录不变。"
          elif (( ufw_exists_rc == 2 )); then
            log_warn "[防火墙差异告警] 历史清单曾登记 UFW 端口 ${port}/tcp（注释 ${MANIFEST_UFW_COMMENT}），但当前仅检测到来源受限的其他规则（已有限制，无法确认当前客户端可用），未修改现有规则，请人工核查：ufw status numbered"
          elif (( ufw_exists_rc == 0 )); then
            log_warn "[防火墙差异告警] 历史清单曾登记 UFW 端口 ${port}/tcp（注释 ${MANIFEST_UFW_COMMENT}），但当前未匹配到本项目注释规则（仅存在其他管理者的公网放行规则），请人工核查：ufw status numbered"
          elif (( ufw_exists_rc == 1 )); then
            log_warn "[防火墙差异告警] 历史清单曾登记 UFW 端口 ${port}/tcp，但当前真实 UFW 规则中已不存在（可能被管理员手动移除）；为避免违背管理员意图未静默重新放行，请人工确认后按需执行：ufw allow ${port}/tcp comment 'xray-sy-reality'"
          else
            log_warn "[防火墙检查失败] 查询真实 UFW 规则状态异常（rc=${ufw_exists_rc}），未自动修改 ${port}/tcp，请人工核查。"
          fi
        fi
      elif (( ufw_exists_rc == 0 )); then
        log_info "[防火墙已确认] 系统 UFW 原本已放行 ${port}/tcp，本项目直接沿用（未登记新增，卸载时不会删除该原有规则）。"
      elif (( ufw_exists_rc == 2 )); then
        log_warn "[防火墙规则受限] 检测到系统 UFW 对 ${port}/tcp 已存在来源受限规则（已有限制，无法确认当前公网客户端可用），已保持现有规则且未接管删除权，请人工核查：ufw status numbered"
      elif (( ufw_exists_rc == 1 )); then
        if ufw allow "${port}/tcp" comment "xray-sy-reality" >/dev/null 2>&1; then
          MANIFEST_UFW_PORTS="$(csv_list_add "${MANIFEST_UFW_PORTS}" "${port}")"
          MANIFEST_UFW_COMMENT="xray-sy-reality"
          log_ok "[防火墙已确认] 已在系统 UFW 防火墙新增放行 ${port}/tcp 端口（未关闭防火墙，SSH 规则不受影响）。"
        else
          log_warn "[防火墙检查失败] 系统 UFW 处于开启状态，但自动放行 ${port}/tcp 失败，请手动执行：ufw allow ${port}/tcp"
        fi
      else
        log_warn "[防火墙检查失败] 查询真实 UFW 规则状态异常（rc=${ufw_exists_rc}），未自动修改 ${port}/tcp，请人工核查。"
      fi
      ;;
    inactive|missing)
      ;;
    *)
      log_warn "[防火墙检查失败] 查询系统 UFW 状态异常（${ufw_state:-unknown}），未执行自动修改，请人工核查 TCP ${port} 放行状态。"
      ;;
  esac

  case "${fw_state}" in
    active)
      local fw_zone_raw="" fw_zone="" fw_zone_rc=0
      fw_zone_raw="$(firewall-cmd --get-default-zone 2>/dev/null)" || fw_zone_rc=$?
      fw_zone="${fw_zone_raw%$'\r'}"
      if (( fw_zone_rc != 0 )) || [[ -z "${fw_zone}" ]] || [[ ! "${fw_zone}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        log_warn "[防火墙检查失败] 无法可靠获取 firewalld 默认区域（rc=${fw_zone_rc}，结果为空或格式不合法），已跳过本次自动放行 ${port}/tcp 以防修改错误区域，请手动放行。"
      else
        # 严格区分 firewall-cmd --query-port 返回码：0=已存在, 1=不存在, >1=查询出错
        local perm_rc=0 rt_rc=0
        firewall-cmd --zone="${fw_zone}" --permanent --query-port="${port}/tcp" >/dev/null 2>&1 || perm_rc=$?
        firewall-cmd --zone="${fw_zone}" --query-port="${port}/tcp" >/dev/null 2>&1 || rt_rc=$?

        if (( perm_rc > 1 || rt_rc > 1 )); then
          log_warn "[防火墙检查失败] 查询 firewalld（zone=${fw_zone}）规则状态异常（perm_rc=${perm_rc}, rt_rc=${rt_rc}），已跳过自动修改，请手动放行 ${port}/tcp。"
        elif (( perm_rc == 0 && rt_rc == 0 )); then
          log_info "[防火墙已确认] 系统 firewalld（zone=${fw_zone}）已放行 ${port}/tcp（持久与运行时均已生效），直接沿用。"
        else
          local added_perm="0" added_rt="0" perm_err="0" rt_err="0"
          if (( perm_rc == 1 )); then
            if firewall-cmd --zone="${fw_zone}" --permanent --add-port="${port}/tcp" >/dev/null 2>&1; then
              added_perm="1"
              MANIFEST_FIREWALLD_RULES="$(csv_list_add "${MANIFEST_FIREWALLD_RULES}" "${fw_zone}:${port}:tcp:perm")"
            else
              perm_err="1"
            fi
          fi
          if (( rt_rc == 1 )); then
            if firewall-cmd --zone="${fw_zone}" --add-port="${port}/tcp" >/dev/null 2>&1; then
              added_rt="1"
              MANIFEST_FIREWALLD_RULES="$(csv_list_add "${MANIFEST_FIREWALLD_RULES}" "${fw_zone}:${port}:tcp:runtime")"
            else
              rt_err="1"
            fi
          fi

          if [[ "${perm_err}" == "0" && "${rt_err}" == "0" ]]; then
            log_ok "[防火墙已确认] 已在系统 firewalld（zone=${fw_zone}）逐条登记新增 ${port}/tcp（perm=${added_perm}, runtime=${added_rt}）。"
          else
            log_warn "[防火墙检查失败] 系统 firewalld（zone=${fw_zone}）放行 ${port}/tcp 部分失败（added_perm=${added_perm}, added_rt=${added_rt}），已仅登记成功生效的条目，请手动补齐失败项。"
          fi
        fi
      fi
      ;;
    inactive|missing)
      ;;
    *)
      log_warn "[防火墙检查失败] 查询系统 firewalld 状态异常（${fw_state:-unknown}），未执行自动修改，请人工核查 TCP ${port} 放行状态。"
      ;;
  esac

  if [[ "${ufw_state}" != "active" && "${fw_state}" != "active" ]]; then
    if [[ ( "${ufw_state}" == "missing" || "${ufw_state}" == "inactive" ) && ( "${fw_state}" == "missing" || "${fw_state}" == "inactive" ) ]]; then
      log_info "[防火墙未启用] 已确认系统本地 UFW/firewalld 未启用，无需本地放行（若 VPS 商家后台有安全组，请确认放行 TCP ${port}）。"
    else
      log_warn "[防火墙检查失败] 至少一项本地防火墙状态无法确定（ufw=${ufw_state:-unknown}, firewalld=${fw_state:-unknown}），请手动检查并确认放行 TCP ${port}。"
    fi
  fi
}

enable_bbr() {
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -w "bbr" >/dev/null; then
    log_warn "当前内核未内置 BBR 模块，已跳过加速配置（不影响节点正常使用）。"
    return
  fi

  if [[ -f "${BBR_SYSCTL_FILE}" ]] && ! head -n 1 "${BBR_SYSCTL_FILE}" 2>/dev/null | grep -F "# SY-Reality-Node:" >/dev/null; then
    log_warn "检测到 ${BBR_SYSCTL_FILE} 已存在且非本项目创建，已保留原文件未做修改。"
    return
  fi

  local cur_qdisc cur_cc
  cur_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null | tr -d '[:space:]' || true)"
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | tr -d '[:space:]' || true)"

  if [[ "${cur_cc}" == "bbr" && "${MANIFEST_WROTE_BBR}" != "1" ]]; then
    log_info "系统当前已处于 BBR 加速模式，沿用现有内核配置（卸载时不会修改原参数）。"
    return
  fi

  if [[ "${MANIFEST_WROTE_BBR}" != "1" ]]; then
    [[ "${cur_qdisc}" =~ ^[A-Za-z0-9_.-]+$ ]] && MANIFEST_PREV_QDISC="${cur_qdisc}"
    [[ "${cur_cc}" =~ ^[A-Za-z0-9_.-]+$ ]] && MANIFEST_PREV_CC="${cur_cc}"
  fi

  atomic_write_file "${BBR_SYSCTL_FILE}" 0644 "root:root" <<'EOF'
# SY-Reality-Node: 启用 Linux 原生 BBR 拥塞控制加速
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

  if sysctl -p "${BBR_SYSCTL_FILE}" >/dev/null 2>&1 \
    && [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | tr -d '[:space:]' || true)" == "bbr" ]]; then
    MANIFEST_WROTE_BBR="1"
    MANIFEST_BBR_SHA256="$(sha256sum "${BBR_SYSCTL_FILE}" | awk '{print tolower($1)}')"
    log_ok "已启用并验证 Linux 内核 BBR 拥塞控制加速（独立配置 ${BBR_SYSCTL_FILE}）。"
  else
    rm -f -- "${BBR_SYSCTL_FILE}"
    MANIFEST_WROTE_BBR="0"
    MANIFEST_BBR_SHA256=""
    log_warn "当前环境不允许修改内核 sysctl 参数（常见于部分容器 VPS），已自动清理配置并跳过 BBR（不影响节点使用）。"
  fi
}

save_node_info() {
  local ip="$1"
  local port="$2"
  local sni="$3"
  local uuid="$4"
  local pub_key="$5"
  local short_id="$6"
  local node_name="$7"
  local xray_ver="$8"

  local share_url
  share_url="$(build_share_url "${ip}" "${port}" "${sni}" "${uuid}" "${pub_key}" "${short_id}" "${node_name}")"

  atomic_write_file "${INFO_FILE}" 0600 "root:root" <<EOF
NODE_IP='${ip}'
NODE_PORT='${port}'
NODE_SNI='${sni}'
NODE_UUID='${uuid}'
NODE_PBK='${pub_key}'
NODE_SID='${short_id}'
NODE_NAME='${node_name}'
INSTALLED_XRAY_VERSION='${xray_ver}'
SHARE_URL='${share_url}'
EOF
}

# 清单写入严格独立于待删除的服务组（仅依赖 root:root），确保卸载部分失败时仍可可靠落盘
save_manifest() {
  local complete="$1"
  local mode="${2:-${MANIFEST_INSTALL_MODE:-install}}"
  MANIFEST_COMPLETE="${complete}"
  MANIFEST_INSTALL_MODE="${mode}"
  if [[ ! -d "${CONF_DIR}" ]]; then
    install -d -m 0750 -o root -g root "${CONF_DIR}" || return 1
  fi
  atomic_write_file "${MANIFEST_FILE}" 0600 "root:root" <<EOF
INSTALL_COMPLETE='${complete}'
INSTALL_MODE='${mode}'
INSTALLED_SCRIPT_VERSION='${SCRIPT_VERSION}'
CREATED_USER='${MANIFEST_CREATED_USER:-0}'
OPENED_UFW_PORTS='${MANIFEST_UFW_PORTS:-}'
OPENED_UFW_COMMENT='${MANIFEST_UFW_COMMENT:-}'
OPENED_FIREWALLD_RULES='${MANIFEST_FIREWALLD_RULES:-}'
WROTE_BBR='${MANIFEST_WROTE_BBR:-0}'
BBR_FILE_SHA256='${MANIFEST_BBR_SHA256:-}'
PREV_QDISC='${MANIFEST_PREV_QDISC:-}'
PREV_CC='${MANIFEST_PREV_CC:-}'
EOF
}

install_self_cli() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -n "${src}" && -f "${src}" && "${src}" != "${CLI_BIN}" ]]; then
    install -m 0750 -o root -g root "${src}" "${CLI_BIN}"
  fi
}

# 辅助：生成当前环境真实可执行的管理命令前缀（管理工具未安装时返回当前脚本路径，避免提示尚不存在的 sy-node）
shell_quote_path() {
  local value="$1"
  value="${value//\'/\'\\\'\'}"
  printf "'%s'" "${value}"
}

get_manage_cmd_hint() {
  if [[ -x "${CLI_BIN}" ]]; then
    printf 'sy-node'
  elif [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    printf 'bash %s' "$(shell_quote_path "${BASH_SOURCE[0]}")"
  elif [[ -n "${0:-}" ]]; then
    printf 'bash %s' "$(shell_quote_path "${0}")"
  else
    printf 'bash install.sh'
  fi
}

# 公共写操作门禁：损坏清单和未完成卸载均在任何副作用前拒绝
guard_against_incomplete_uninstall() {
  local op_name="$1"
  if [[ -f "${MANIFEST_FILE}" ]] && ! load_manifest_data; then
    local cmd_hint
    cmd_hint="$(get_manage_cmd_hint)"
    log_error "检测到安装清单 ${MANIFEST_FILE} 存在但损坏或不可读，已拒绝执行 ${op_name}（未修改任何服务或文件）。"
    log_info "  • 请先人工核对清单格式与资源归属，再运行 ${cmd_hint} status"
    log_info "  • 确认归属后如需保守卸载，可显式执行 UNINSTALL_FORCE_WITHOUT_MANIFEST=1 ${cmd_hint} uninstall"
    exit 1
  fi
  if load_manifest_data && [[ "${MANIFEST_COMPLETE}" == "0" && "${MANIFEST_INSTALL_MODE}" == "uninstall" ]]; then
    local cmd_hint
    cmd_hint="$(get_manage_cmd_hint)"
    log_error "检测到上一次卸载（uninstall）尚未完成，已拒绝执行 ${op_name}（未修改任何服务或文件）。"
    log_info "  • 查看待清理项与只读状态：${cmd_hint} status"
    log_info "  • 继续完成卸载清理：${cmd_hint} uninstall"
    exit 1
  fi
}

# 辅助：查询服务健康摘要（输出 "running|..." / "stopped|..." / "degraded|..." / "unknown|..."）
# 严格约定退出码：0=本机正常 / 1=确认异常或已停止 / 2=查询失败或状态无法判断
inspect_service_health() {
  local state_str="" load_state="" active_state="" sub_state=""
  if ! state_str="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    echo "unknown|无法查询 systemd 服务状态"
    return 2
  fi
  IFS='|' read -r load_state active_state sub_state <<< "${state_str}"
  case "${active_state}" in
    active)
      if load_node_info_data; then
        local port_rc=0
        is_port_owned_by_service "${INFO_NODE_PORT}" || port_rc=$?
        if (( port_rc == 0 )); then
          echo "running|已确认监听 TCP ${INFO_NODE_PORT}"
          return 0
        elif (( port_rc == 1 )); then
          echo "degraded|服务在运行但未检测到主进程监听 TCP ${INFO_NODE_PORT}"
          return 1
        else
          echo "unknown|服务在运行但查询主进程 PID 或本机监听失败，无法核验端口归属"
          return 2
        fi
      else
        echo "unknown|服务在运行但节点信息缺失或损坏，无法核验端口归属"
        return 2
      fi
      ;;
    inactive|failed)
      echo "stopped|ActiveState=${active_state}, SubState=${sub_state:-dead}"
      return 1
      ;;
    *)
      echo "unknown|LoadState=${load_state}, ActiveState=${active_state}, SubState=${sub_state}"
      return 2
      ;;
  esac
}

# 辅助：打印未完成卸载时的待清理摘要（首页与状态页共用，保证建议完全一致）
print_pending_uninstall_summary() {
  local cmd_hint
  cmd_hint="$(get_manage_cmd_hint)"
  if [[ ! -f "${CONF_FILE}" && ! -f "${INFO_FILE}" && ! -f "${SERVICE_FILE}" ]]; then
    printf "  资源状态     : 服务和连接资料已移除，无需重启。\n"
  else
    printf "  资源状态     : 部分服务或配置文件尚未清理完毕。\n"
  fi
  [[ -n "${MANIFEST_UFW_PORTS}" ]] && printf "  待清理 UFW   : %s（永久规则待核实）\n" "${MANIFEST_UFW_PORTS}"
  [[ -n "${MANIFEST_FIREWALLD_RULES}" ]] && printf "  待清理 FW    : %s（永久规则待核实）\n" "${MANIFEST_FIREWALLD_RULES}"
  [[ "${MANIFEST_WROTE_BBR}" == "1" ]] && printf "  待清理 BBR   : %s\n" "${BBR_SYSCTL_FILE}"
  [[ "${MANIFEST_CREATED_USER}" == "1" ]] && printf "  待清理用户   : %s\n" "${SERVICE_USER}"
  printf "\n  下一步建议   : 请先查看上方待清理项，确认后执行 %s uninstall 继续完成卸载。\n" "${cmd_hint}"
}

# 只读首页 / 状态摘要（绝不输出完整链接、UUID、私钥、ShortId 或二维码；按当前状态仅呈现可用动作）
cmd_home() {
  local has_manifest="0" has_info="0" manifest_corrupt="0" cmd_hint=""
  cmd_hint="$(get_manage_cmd_hint)"
  if [[ -f "${MANIFEST_FILE}" ]]; then
    if load_manifest_data; then
      has_manifest="1"
    else
      manifest_corrupt="1"
    fi
  fi
  if load_node_info_data; then
    has_info="1"
  fi

  local health_raw="" health_code=0 health_kind="unknown" health_detail=""
  health_raw="$(inspect_service_health)" || health_code=$?
  IFS='|' read -r health_kind health_detail <<< "${health_raw}"

  printf "\n"
  printf "%b====================================================================%b\n" "${C_CYAN}" "${C_RESET}"
  printf "%b  SY-Reality-Node 管理首页（只读，不显示连接凭据）%b\n" "${C_BOLD}${C_CYAN}" "${C_RESET}"
  printf "%b====================================================================%b\n" "${C_CYAN}" "${C_RESET}"
  printf "  管理脚本版本 : v%s\n" "${SCRIPT_VERSION}"
  if [[ "${manifest_corrupt}" == "1" ]]; then
    printf "  当前状态     : %b安装清单损坏或不可读，已进入只读保护%b\n" "${C_RED}" "${C_RESET}"
    printf "  原因说明     : 已有清单无法完成完整性校验，为避免误重启、升级或迁移，相关写操作已拦截。\n"
    printf "  处理建议     : 请先人工核对 %s 的格式与资源归属，再执行 %s status。\n" "${MANIFEST_FILE}" "${cmd_hint}"
    printf "  保守卸载     : 确认只清理本项目已知资源后，显式执行 UNINSTALL_FORCE_WITHOUT_MANIFEST=1 %s uninstall。\n" "${cmd_hint}"
    printf "%b====================================================================%b\n\n" "${C_CYAN}" "${C_RESET}"
    return 1
  fi
  if [[ "${has_info}" == "1" ]]; then
    printf "  Xray核心版本 : %s\n" "${INFO_XRAY_VERSION}"
    printf "  配置监听端口 : %s (TCP) | 伪装域名: %s\n" "${INFO_NODE_PORT}" "${INFO_NODE_SNI}"
  fi

  if [[ "${has_manifest}" == "1" && "${MANIFEST_COMPLETE}" == "0" ]]; then
    case "${MANIFEST_INSTALL_MODE}" in
      uninstall)
        printf "  当前状态     : %b上次卸载尚未完成（存在待清理残留项）%b\n" "${C_YELLOW}" "${C_RESET}"
        print_pending_uninstall_summary
        printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
        printf "  当前可用命令 :\n"
        printf "    %s status    查看当前未完成卸载进度\n" "${cmd_hint}"
        printf "    %s uninstall 继续完成剩余资源清理\n" "${cmd_hint}"
        printf "%b====================================================================%b\n\n" "${C_CYAN}" "${C_RESET}"
        return 0
        ;;
      migrate)
        printf "  当前状态     : %b上次旧版迁移尚未完成%b\n" "${C_YELLOW}" "${C_RESET}"
        printf "\n  下一步建议   : 请先运行 %s status 检查当前状态，再执行 %s migrate 继续迁移。\n" "${cmd_hint}" "${cmd_hint}"
        printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
        printf "  当前可用命令 :\n"
        printf "    %s status    只读检查当前服务与配置状态\n" "${cmd_hint}"
        printf "    %s migrate   继续完成旧版迁移\n" "${cmd_hint}"
        printf "    %s logs      查看最近 25 条服务日志\n" "${cmd_hint}"
        printf "%b====================================================================%b\n\n" "${C_CYAN}" "${C_RESET}"
        return 0
        ;;
      *)
        printf "  当前状态     : %b上次安装尚未完成%b\n" "${C_YELLOW}" "${C_RESET}"
        printf "\n  下一步建议   : 请先运行 %s status 查看当前只读状态；确认需重新安装时再执行 FORCE_REINSTALL=1 %s install。\n" "${cmd_hint}" "${cmd_hint}"
        printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
        printf "  当前可用命令 :\n"
        printf "    %s status    只读检查当前安装残留与服务状态\n" "${cmd_hint}"
        printf "    %s uninstall 按清单清理未完成的安装残留\n" "${cmd_hint}"
        printf "    FORCE_REINSTALL=1 %s install   确认覆盖并重新执行安装\n" "${cmd_hint}"
        printf "%b====================================================================%b\n\n" "${C_CYAN}" "${C_RESET}"
        return 0
        ;;
    esac
  fi

  case "${health_kind}" in
    running)
      printf "  当前状态     : %b运行中（本机监听已确认，公网连接尚未验证）%b\n" "${C_GREEN}" "${C_RESET}"
      ;;
    stopped)
      printf "  当前状态     : %b服务当前已停止（%s）%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
    degraded)
      printf "  当前状态     : %b异常（%s）%b\n" "${C_RED}" "${health_detail}" "${C_RESET}"
      ;;
    *)
      printf "  当前状态     : %b无法确定（%s）%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
  esac
  printf "  连接资料     : %s\n" "$([[ "${has_info}" == "1" ]] && echo "已保存（默认隐藏，避免截屏泄露）" || echo "未检测到完整资料")"

  printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
  printf "  常用管理命令 :\n"
  printf "    %s status    查看本机服务与监听健康状态（返回码 0=正常 / 1=异常 / 2=未知）\n" "${cmd_hint}"
  if [[ "${has_info}" == "1" ]]; then
    printf "    %s url       查看节点链接（含敏感凭据，勿截图外发）\n" "${cmd_hint}"
    printf "    %s qr        显式展示连接二维码（含敏感凭据，勿截图外发）\n" "${cmd_hint}"
  fi
  printf "    %s logs      查看最近 25 条服务运行日志\n" "${cmd_hint}"
  printf "    %s restart   启动或重启服务并复检监听\n" "${cmd_hint}"
  printf "    %s update    升级官方 Xray-core（遵守原运行/停用状态）\n" "${cmd_hint}"
  printf "    %s uninstall 按清单安全卸载本项目资源\n" "${cmd_hint}"
  printf "%b====================================================================%b\n\n" "${C_CYAN}" "${C_RESET}"
  return 0
}

# 首次安装或迁移刚完成时的导入指引（显式突出实际端口，仅在刚部署完成时调用）
print_first_setup_guide() {
  local is_fallback_port="${1:-0}"
  load_node_info_data || die "未找到完整有效的节点信息文件（${INFO_FILE}），请检查文件完整性。"

  printf "\n"
  printf "%b====================================================================%b\n" "${C_GREEN}" "${C_RESET}"
  printf "%b  部署完成！本机服务监听已确认（公网连通尚待客户端验证）%b\n" "${C_BOLD}${C_GREEN}" "${C_RESET}"
  printf "%b====================================================================%b\n" "${C_GREEN}" "${C_RESET}"
  printf "  管理脚本版本 : v%s | Xray核心版本 : %s\n" "${SCRIPT_VERSION}" "${INFO_XRAY_VERSION}"
  printf "  协议类型     : VLESS + XTLS-Vision + REALITY (TCP，免域名/免证书)\n"
  printf "  服务器 IP    : %s\n" "${INFO_NODE_IP}"
  if [[ "${is_fallback_port}" == "1" ]]; then
    printf "  实际监听端口 : %b%s (TCP)（443 已被占用，已自动切换端口，云商安全组请放行此端口！）%b\n" "${C_YELLOW}" "${INFO_NODE_PORT}" "${C_RESET}"
  else
    printf "  实际监听端口 : %s (TCP)\n" "${INFO_NODE_PORT}"
  fi
  printf "  伪装域名     : %s\n" "${INFO_NODE_SNI}"
  printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
  printf "%b【请妥善保管！切勿将下方链接或二维码截图发给他人或公开分享】%b\n" "${C_YELLOW}" "${C_RESET}"
  printf "%b【复制下方一整行链接，粘贴进 v2rayN / v2rayNG / 小火箭即可导入】%b\n\n" "${C_YELLOW}" "${C_RESET}"
  printf "%s\n\n" "${INFO_SHARE_URL}"

  if command -v qrencode >/dev/null 2>&1; then
    printf "%b【手机端（v2rayNG / 小火箭）可扫下方二维码导入】%b\n" "${C_YELLOW}" "${C_RESET}"
    if ! printf '%s' "${INFO_SHARE_URL}" | qrencode -t ANSIUTF8 -m 2; then
      log_warn "二维码生成失败，不影响节点使用，请直接复制上方 vless:// 链接导入。"
    fi
    printf "\n"
  else
    log_info "当前环境未安装 qrencode（可选组件），请直接复制上方 vless:// 链接导入客户端。"
  fi

  printf "%b--------------------------------------------------------------------%b\n" "${C_CYAN}" "${C_RESET}"
  printf "  云商安全组提醒 : 若 VPS 商家后台有独立防火墙/安全组，请放行 TCP %s。\n" "${INFO_NODE_PORT}"
  printf "  日常管理入口   : 运行 sy-node（只读首页，不暴露链接）| sy-node status | sy-node url | sy-node uninstall\n"
  printf "%b====================================================================%b\n\n" "${C_GREEN}" "${C_RESET}"
}

cmd_show_url() {
  load_node_info_data || die "未找到完整有效的节点信息文件（${INFO_FILE}），请检查文件完整性。"
  local health_raw="" health_code=0 health_kind="unknown" health_detail=""
  health_raw="$(inspect_service_health)" || health_code=$?
  IFS='|' read -r health_kind health_detail <<< "${health_raw}"

  printf "\n"
  case "${health_kind}" in
    running)
      printf "当前服务状态 : 运行中（本机监听已确认 TCP %s，公网连接尚未验证）\n" "${INFO_NODE_PORT}"
      ;;
    stopped)
      printf "%b当前服务状态 : 服务当前已停止（%s），导入后需先执行 sy-node restart 才能连接。%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
    degraded)
      printf "%b当前服务状态 : 异常（%s），请先运行 sy-node status 或 sy-node logs 排查。%b\n" "${C_RED}" "${health_detail}" "${C_RESET}"
      ;;
    *)
      printf "%b当前服务状态 : 无法确定（%s），请运行 sy-node status 核查。%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
  esac
  printf "实际监听端口 : %s (TCP) | 伪装域名 : %s | Xray版本 : %s\n" "${INFO_NODE_PORT}" "${INFO_NODE_SNI}" "${INFO_XRAY_VERSION}"
  printf "%b【包含敏感连接凭据，请勿将下方链接截图或发给他人】%b\n\n" "${C_YELLOW}" "${C_RESET}"
  printf "%s\n\n" "${INFO_SHARE_URL}"
}

cmd_show_qr() {
  load_node_info_data || die "未找到完整有效的节点信息文件（${INFO_FILE}），请检查文件完整性。"
  local health_raw="" health_code=0 health_kind="unknown" health_detail=""
  health_raw="$(inspect_service_health)" || health_code=$?
  IFS='|' read -r health_kind health_detail <<< "${health_raw}"

  printf "\n"
  case "${health_kind}" in
    running)
      printf "当前服务状态 : 运行中（本机监听已确认 TCP %s，公网连接尚未验证）\n" "${INFO_NODE_PORT}"
      ;;
    stopped)
      printf "%b当前服务状态 : 服务当前已停止（%s），扫码后需先执行 sy-node restart 才能连接。%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
    degraded)
      printf "%b当前服务状态 : 异常（%s），请先运行 sy-node status 排查。%b\n" "${C_RED}" "${health_detail}" "${C_RESET}"
      ;;
    *)
      printf "%b当前服务状态 : 无法确定（%s），请运行 sy-node status 核查。%b\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      ;;
  esac
  printf "%b【包含敏感连接凭据，请勿将下方二维码截图或发给他人】%b\n" "${C_YELLOW}" "${C_RESET}"
  if ! command -v qrencode >/dev/null 2>&1; then
    die "当前系统未安装 qrencode，无法生成二维码；您仍可运行 sy-node url 复制链接导入客户端。"
  fi
  if ! printf '%s' "${INFO_SHARE_URL}" | qrencode -t ANSIUTF8 -m 2; then
    die "二维码生成失败，请改用 sy-node url 复制连接链接导入客户端。"
  fi
  printf "\n"
}

# 健康检查约定退出码：0=本机正常、1=确认异常/已停止/存在未完成中断、2=查询失败或状态无法判断（绝不打印连接凭据或原始日志）
cmd_status() {
  local cmd_hint=""
  cmd_hint="$(get_manage_cmd_hint)"

  if [[ -f "${MANIFEST_FILE}" ]] && ! load_manifest_data; then
    printf "\n%b安装清单损坏或不可读，当前仅提供只读保护提示%b\n" "${C_RED}" "${C_RESET}"
    printf "原因：%s 无法通过完整性校验，已拒绝 restart/update/migrate。\n" "${MANIFEST_FILE}"
    printf "请先人工核对清单与资源归属，再按需执行 %s uninstall 或保守卸载。\n\n" "${cmd_hint}"
    return 2
  fi

  # 优先识别安装/迁移/卸载中断进度，保证状态页与首页给出一致的下一步建议
  if load_manifest_data && [[ "${MANIFEST_COMPLETE}" == "0" ]]; then
    printf "\n"
    case "${MANIFEST_INSTALL_MODE}" in
      uninstall)
        printf "%b上次卸载尚未完成%b\n\n" "${C_YELLOW}" "${C_RESET}"
        print_pending_uninstall_summary
        printf "\n"
        return 1
        ;;
      migrate)
        printf "%b上次旧版迁移尚未完成%b\n\n" "${C_YELLOW}" "${C_RESET}"
        printf "请先核对备份与配置，再执行 %s migrate 继续迁移。\n\n" "${cmd_hint}"
        return 1
        ;;
      *)
        printf "%b上次安装尚未完成%b\n\n" "${C_YELLOW}" "${C_RESET}"
        printf "当前尚未完成全部部署步骤，请执行 %s uninstall 清理残留，或确认后执行 FORCE_REINSTALL=1 %s install 重新安装。\n\n" "${cmd_hint}" "${cmd_hint}"
        return 1
        ;;
    esac
  fi

  local has_info="0"
  if load_node_info_data; then
    has_info="1"
  fi
  local health_raw="" health_code=0 health_kind="unknown" health_detail=""
  health_raw="$(inspect_service_health)" || health_code=$?
  IFS='|' read -r health_kind health_detail <<< "${health_raw}"

  printf "\n"
  case "${health_kind}" in
    running)
      printf "%b节点已配置，服务当前运行中%b\n\n" "${C_GREEN}" "${C_RESET}"
      printf "管理脚本    v%s\n" "${SCRIPT_VERSION}"
      printf "核心版本    %s\n" "${INFO_XRAY_VERSION}"
      printf "连接资料    已保存（运行 %s url 查看）\n" "${cmd_hint}"
      printf "本机监听    已确认（TCP %s，主进程归属正常）\n" "${INFO_NODE_PORT}"
      printf "公网连接    尚未验证（请使用客户端实测并确认云商安全组放行 TCP %s）\n\n" "${INFO_NODE_PORT}"
      printf "请勿发送包含连接链接或二维码的截图\n\n"
      return 0
      ;;
    stopped)
      printf "%b节点已配置，服务当前已停止%b\n\n" "${C_YELLOW}" "${C_RESET}"
      printf "连接资料    %s\n" "$([[ "${has_info}" == "1" ]] && echo "已保存" || echo "未检测到完整资料")"
      printf "本机监听    未检测到\n"
      printf "公网连接    尚未验证\n\n"
      printf "若你希望恢复运行，请执行 %s restart\n" "${cmd_hint}"
      printf "若你刚刚主动停用，无需处理\n"
      printf "如需查看详细日志，请执行 %s logs\n" "${cmd_hint}"
      printf "请勿发送包含连接链接或二维码的截图\n\n"
      return 1
      ;;
    degraded)
      printf "%b服务异常：%s%b\n\n" "${C_RED}" "${health_detail}" "${C_RESET}"
      printf "连接资料    %s\n" "$([[ "${has_info}" == "1" ]] && echo "已保存" || echo "未检测到完整资料")"
      printf "本机监听    未确认归属（TCP %s）\n" "${INFO_NODE_PORT:-unknown}"
      printf "公网连接    尚未验证\n\n"
      printf "请执行 %s logs 查看运行日志，或执行 %s restart 尝试恢复\n" "${cmd_hint}" "${cmd_hint}"
      printf "请勿发送包含连接链接或二维码的截图\n\n"
      return 1
      ;;
    *)
      printf "%b无法判断服务状态（%s）%b\n\n" "${C_YELLOW}" "${health_detail}" "${C_RESET}"
      printf "连接资料    %s\n" "$([[ "${has_info}" == "1" ]] && echo "已保存" || echo "未检测到完整资料")"
      printf "本机监听    状态未知（相关检查命令执行失败，未建议重启）\n"
      printf "公网连接    尚未验证\n\n"
      printf "请先排查 systemd / ss 命令运行环境后重试，或执行 %s logs 查看日志\n" "${cmd_hint}"
      printf "请勿发送包含连接链接或二维码的截图\n\n"
      return 2
      ;;
  esac
}

cmd_logs() {
  printf "%b--- 最近 25 条 %s 服务日志 ---%b\n" "${C_CYAN}" "${SERVICE_NAME}" "${C_RESET}"
  journalctl -u "${SERVICE_NAME}" -n 25 --no-pager || die "读取 ${SERVICE_NAME} 日志失败（journalctl 不可用或返回错误）。"
}

apply_upgrade_and_verify() {
  local extract_dir="$1"
  local new_version="$2"
  local was_running="${3:-1}"
  install_staged_xray "${extract_dir}" || return 1
  if [[ "${was_running}" == "1" ]]; then
    systemctl restart "${SERVICE_NAME}" || return 1
    verify_service_and_port "${INFO_NODE_PORT}" || return 1
  else
    XRAY_LOCATION_ASSET="${XRAY_SHARE_DIR}" "${XRAY_BIN}" run -test -config "${CONF_FILE}" >/dev/null 2>&1 || return 1
  fi
  save_node_info "${INFO_NODE_IP}" "${INFO_NODE_PORT}" "${INFO_NODE_SNI}" "${INFO_NODE_UUID}" "${INFO_NODE_PBK}" "${INFO_NODE_SID}" "${INFO_NODE_NAME}" "${new_version}" || return 1
  return 0
}

restore_upgrade_backup() {
  local old_version="$1"
  local backup_dir="$2"
  local was_running="${3:-1}"
  KEEP_BACKUP_ON_EXIT="1"

  log_error "新版本替换、验证或信息写入失败，正在自动回滚至旧版本 ${old_version}..."

  # 回滚覆盖现网文件前必须确认服务已停止；停止失败或无法确认状态时保留备份并中止覆盖
  local rb_state="" rb_load="" rb_active="" rb_sub=""
  if ! rb_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    log_error "回滚前无法查询 ${SERVICE_NAME} 状态，已保留持久化备份并中止覆盖现网文件。"
    return 1
  fi
  IFS='|' read -r rb_load rb_active rb_sub <<< "${rb_state}"
  if [[ "${rb_active}" != "inactive" && "${rb_active}" != "failed" ]]; then
    if ! systemctl stop "${SERVICE_NAME}" 2>/dev/null; then
      log_error "回滚前停止 ${SERVICE_NAME} 失败（ActiveState=${rb_active}），已保留持久化备份并中止覆盖现网文件。"
      return 1
    fi
    local after_state="" after_load="" after_active="" after_sub=""
    if ! after_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
      log_error "回滚执行 stop 后无法再次确认 ${SERVICE_NAME} 状态，已保留持久化备份并中止覆盖现网文件。"
      return 1
    fi
    IFS='|' read -r after_load after_active after_sub <<< "${after_state}"
    if [[ "${after_active}" != "inactive" && "${after_active}" != "failed" ]]; then
      log_error "回滚执行 stop 后 ${SERVICE_NAME} 仍未停止（ActiveState=${after_active}），已保留持久化备份并中止覆盖现网文件。"
      return 1
    fi
  fi

  if ! install -d -m 0755 "${APP_DIR}" "${APP_DIR}/bin" "${XRAY_SHARE_DIR}"; then
    return 1
  fi
  if ! install -m 0755 "${backup_dir}/xray" "${XRAY_BIN}"; then
    return 1
  fi
  if [[ -f "${backup_dir}/share/geoip.dat" ]]; then
    install -m 0644 "${backup_dir}/share/geoip.dat" "${XRAY_SHARE_DIR}/geoip.dat" || return 1
  fi
  if [[ -f "${backup_dir}/share/geosite.dat" ]]; then
    install -m 0644 "${backup_dir}/share/geosite.dat" "${XRAY_SHARE_DIR}/geosite.dat" || return 1
  fi
  if [[ -f "${backup_dir}/node-info.env" ]]; then
    install -m 0600 -o root -g root "${backup_dir}/node-info.env" "${INFO_FILE}" || return 1
  fi
  if [[ "${was_running}" == "1" ]]; then
    if ! systemctl restart "${SERVICE_NAME}"; then
      return 1
    fi
    if ! verify_service_and_port "${INFO_NODE_PORT}"; then
      return 1
    fi
  else
    local final_state="" final_load="" final_active="" final_sub=""
    final_state="$(query_systemd_unit_state "${SERVICE_NAME}")" || return 1
    IFS='|' read -r final_load final_active final_sub <<< "${final_state}"
    if [[ "${final_active}" != "inactive" && "${final_active}" != "failed" ]]; then
      return 1
    fi
  fi
  return 0
}

cmd_update() {
  require_root
  check_systemd
  acquire_lock
  guard_against_incomplete_uninstall "update"

  [[ -f "${CONF_FILE}" && -x "${XRAY_BIN}" ]] \
    || die "未检测到已完整安装的 ${SERVICE_NAME}（缺少配置或隔离可执行二进制），无需升级。"
  load_node_info_data || die "节点信息文件 ${INFO_FILE} 缺失、存在重复键或核心字段不完整，已中止升级。"

  local match_rc=0
  verify_info_matches_config || match_rc=$?
  if (( match_rc == 2 )); then
    die "缺少结构化 JSON 解析器（python3 或 jq），无法完成升级前一致性校验，已中止升级（请先安装 python3 或 jq）。"
  elif (( match_rc != 0 )); then
    die "节点信息文件 ${INFO_FILE} 与现有配置 ${CONF_FILE} 不一致或无法读取，已中止升级并保留原文件。"
  fi

  local pre_state="" pre_load="" pre_active="" pre_sub="" was_running="0"
  if ! pre_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    die "无法查询 ${SERVICE_NAME} 当前运行状态，已中止升级（未触碰现网文件）。"
  fi
  IFS='|' read -r pre_load pre_active pre_sub <<< "${pre_state}"
  case "${pre_active}" in
    active)
      was_running="1"
      ;;
    inactive|failed)
      was_running="0"
      ;;
    *)
      die "${SERVICE_NAME} 当前处于非稳定状态（LoadState=${pre_load}, ActiveState=${pre_active}, SubState=${pre_sub}），请待状态稳定后再执行升级。"
      ;;
  esac

  local requested_ver="${XRAY_VERSION:-latest}"
  local arch version current_ver
  current_ver="${INFO_XRAY_VERSION}"
  arch="$(detect_arch)"
  version="$(XRAY_VERSION="${requested_ver}" resolve_target_xray_version)"
  if [[ "${version}" == "${current_ver}" ]]; then
    log_ok "当前已是目标 Xray-core 版本（${version}），无需升级。"
    return 0
  fi

  local pinned_notice="非内置固定版本（使用官方 GitHub .dgst 校验）"
  if [[ "${version}" == "${PINNED_XRAY_VERSION}" ]]; then
    pinned_notice="已审核内置固定版本（内置 SHA2-256 校验）"
  fi
  log_info "升级计划：管理脚本=v${SCRIPT_VERSION}（不变） | 核心=${current_ver} -> ${version}（${pinned_notice}） | 原服务状态=$([[ "${was_running}" == "1" ]] && echo "运行中（将短暂中断重启）" || echo "已停用（仅离线更新，不自动启动）")"

  TMP_DIR="$(mktemp -d /tmp/sy-xray-upgrade.XXXXXX)"
  download_and_stage_xray "${arch}" "${version}" "${TMP_DIR}"

  local staged_bin="${TMP_DIR}/extract/xray"
  local staged_share="${TMP_DIR}/extract"
  log_info "正在使用新版本预检现有配置文件兼容性（现网原状态保持不变）..."
  if ! XRAY_LOCATION_ASSET="${staged_share}" "${staged_bin}" run -test -config "${CONF_FILE}" >/dev/null 2>&1; then
    die "新版本 ${version} 与当前配置文件不兼容，已安全中止升级（原服务状态未变）。"
  fi
  log_ok "新版本配置兼容性预检通过。"

  install -d -m 0700 -o root -g root "${BACKUP_ROOT}" || die "无法创建持久化备份根目录 ${BACKUP_ROOT}，已中止升级。"
  KEEP_BACKUP_ON_EXIT="1"
  BACKUP_DIR="$(mktemp -d "${BACKUP_ROOT}/upgrade-$(date +%Y%m%d-%H%M%S).XXXXXX")"
  chmod 0700 "${BACKUP_DIR}"
  cp -a "${XRAY_BIN}" "${BACKUP_DIR}/xray" || die "备份旧二进制失败，已中止升级（未覆盖现网文件）。"
  mkdir -p "${BACKUP_DIR}/share"
  [[ -f "${XRAY_SHARE_DIR}/geoip.dat" ]] && cp -a "${XRAY_SHARE_DIR}/geoip.dat" "${BACKUP_DIR}/share/geoip.dat"
  [[ -f "${XRAY_SHARE_DIR}/geosite.dat" ]] && cp -a "${XRAY_SHARE_DIR}/geosite.dat" "${BACKUP_DIR}/share/geosite.dat"
  cp -a "${INFO_FILE}" "${BACKUP_DIR}/node-info.env" || die "备份节点信息失败，已中止升级（未覆盖现网文件）。"

  if [[ "${was_running}" == "1" ]]; then
    if ! systemctl stop "${SERVICE_NAME}"; then
      KEEP_BACKUP_ON_EXIT="0"
      die "停止旧服务失败，已中止升级，未覆盖任何现网文件。"
    fi
    local stop_check="" sc_load="" sc_active="" sc_sub=""
    if ! stop_check="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
      KEEP_BACKUP_ON_EXIT="0"
      die "停止旧服务后无法确认服务状态，已中止升级，未覆盖任何现网文件。"
    fi
    IFS='|' read -r sc_load sc_active sc_sub <<< "${stop_check}"
    if [[ "${sc_active}" != "inactive" && "${sc_active}" != "failed" ]]; then
      KEEP_BACKUP_ON_EXIT="0"
      die "停止旧服务后服务仍未停用（ActiveState=${sc_active}），已中止升级，未覆盖任何现网文件。"
    fi
  fi

  if apply_upgrade_and_verify "${TMP_DIR}/extract" "${version}" "${was_running}"; then
    KEEP_BACKUP_ON_EXIT="0"
    if [[ "${was_running}" == "1" ]]; then
      log_ok "已升级至官方 Xray-core ${version} 并双重验证服务与端口归属正常，原有节点链接完全不变！"
    else
      log_ok "已离线升级至官方 Xray-core ${version}，已遵守原停用状态未自动启动（如需启动请执行 sy-node restart）。"
    fi
    return 0
  fi

  if restore_upgrade_backup "${current_ver}" "${BACKUP_DIR}" "${was_running}"; then
    KEEP_BACKUP_ON_EXIT="0"
    if [[ "${was_running}" == "1" ]]; then
      die "新版本 ${version} 升级失败，但已自动回滚并双重验证旧版本 ${current_ver} 恢复正常运行与监听。"
    else
      die "新版本 ${version} 升级失败，但已自动回滚至旧版本 ${current_ver} 并确认保持原停用状态。"
    fi
  else
    KEEP_BACKUP_ON_EXIT="1"
    die "严重告警：新版本 ${version} 升级失败，且自动回滚未能确认恢复！持久化备份已保留在：${BACKUP_DIR}，请立即人工排查。"
  fi
}

apply_migrate_switch() {
  local extract_dir="$1"
  local version="$2"
  local had_running="${3:-1}"
  local orig_enabled="${4:-enabled}"
  install_staged_xray "${extract_dir}" || return 1
  chown root:"${SERVICE_USER}" "${CONF_DIR}" "${CONF_FILE}" || return 1
  chmod 0750 "${CONF_DIR}" || return 1
  chmod 0640 "${CONF_FILE}" || return 1
  if [[ "${had_running}" == "1" ]]; then
    write_systemd_service "${INFO_NODE_PORT}" || return 1
    if [[ "${orig_enabled}" == "disabled" ]]; then
      systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
    fi
  else
    write_systemd_service_unit || return 1
    systemctl daemon-reload || return 1
    if [[ "${orig_enabled}" == "enabled" ]]; then
      systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
    elif [[ "${orig_enabled}" == "disabled" ]]; then
      systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
    fi
  fi
  save_node_info "${INFO_NODE_IP}" "${INFO_NODE_PORT}" "${INFO_NODE_SNI}" "${INFO_NODE_UUID}" "${INFO_NODE_PBK}" "${INFO_NODE_SID}" "${INFO_NODE_NAME}" "${version}" || return 1
  return 0
}

cmd_migrate() {
  require_root
  check_systemd
  acquire_lock
  guard_against_incomplete_uninstall "migrate"

  if load_manifest_data && [[ "${MANIFEST_COMPLETE}" == "1" ]]; then
    log_ok "当前环境已经具备有效的 v1.1+ 安装清单（版本 ${MANIFEST_SCRIPT_VER}），无需重复迁移。"
    return 0
  fi

  [[ -f "${CONF_FILE}" ]] || die "未找到可迁移的配置文件（${CONF_FILE}），如需全新安装请直接运行 install。"
  install_dependencies
  load_node_info_data || die "未找到完整有效的旧版节点信息文件（${INFO_FILE}，可能缺失、存在重复键或字段损坏），无法安全迁移，请先人工核对配置。"
  local match_rc=0
  verify_info_matches_config || match_rc=$?
  if (( match_rc == 2 )); then
    die "缺少结构化 JSON 解析器（python3 或 jq），无法完成迁移前一致性校验，请先安装 python3 或 jq 后重试（未触碰原服务）。"
  elif (( match_rc != 0 )); then
    die "旧版节点信息 ${INFO_FILE} 与 ${CONF_FILE} 字段不一致或无法读取，已中止迁移并保留原配置。"
  fi

  log_info "开始从旧版本平滑迁移至 v${SCRIPT_VERSION} 隔离路径（保留原有 UUID、私钥、端口与客户端链接）..."

  # 停服前严格读取并校验原配置目录与文件的属主/属组和权限元数据，确保失败回滚可准确还原
  local orig_dir_owner="" orig_dir_mode="" orig_cfg_owner="" orig_cfg_mode=""
  orig_dir_owner="$(stat -c '%u:%g' "${CONF_DIR}" 2>/dev/null)" || die "无法读取配置目录 ${CONF_DIR} 的原属主元数据，已中止迁移（未触碰原服务）。"
  orig_dir_mode="$(stat -c '%a' "${CONF_DIR}" 2>/dev/null)" || die "无法读取配置目录 ${CONF_DIR} 的原权限元数据，已中止迁移（未触碰原服务）。"
  orig_cfg_owner="$(stat -c '%u:%g' "${CONF_FILE}" 2>/dev/null)" || die "无法读取配置文件 ${CONF_FILE} 的原属主元数据，已中止迁移（未触碰原服务）。"
  orig_cfg_mode="$(stat -c '%a' "${CONF_FILE}" 2>/dev/null)" || die "无法读取配置文件 ${CONF_FILE} 的原权限元数据，已中止迁移（未触碰原服务）。"
  if [[ ! "${orig_dir_owner}" =~ ^[0-9]+:[0-9]+$ || ! "${orig_dir_mode}" =~ ^[0-7]{3,4}$ || ! "${orig_cfg_owner}" =~ ^[0-9]+:[0-9]+$ || ! "${orig_cfg_mode}" =~ ^[0-7]{3,4}$ ]]; then
    die "读取到的原配置目录/文件元数据格式异常（dir=${orig_dir_owner}/${orig_dir_mode}, cfg=${orig_cfg_owner}/${orig_cfg_mode}），已中止迁移（未触碰原服务）。"
  fi

  install -d -m 0700 -o root -g root "${BACKUP_ROOT}" || die "无法创建持久化备份目录 ${BACKUP_ROOT}。"
  local ts bak_dir arch version
  ts="$(date +%Y%m%d-%H%M%S)"
  bak_dir="${BACKUP_ROOT}/pre-migrate-${ts}"
  install -d -m 0700 -o root -g root "${bak_dir}" || die "无法创建迁移持久化备份子目录 ${bak_dir}。"
  cp -a "${CONF_FILE}" "${bak_dir}/config.json" || die "备份旧版配置 ${CONF_FILE} 失败，已中止迁移。"
  cp -a "${INFO_FILE}" "${bak_dir}/node-info.env" || die "备份旧版节点信息 ${INFO_FILE} 失败，已中止迁移。"
  if [[ -f "${SERVICE_FILE}" ]]; then
    cp -a "${SERVICE_FILE}" "${bak_dir}/${SERVICE_NAME}.service" || die "备份旧版服务单元 ${SERVICE_FILE} 失败，已中止迁移。"
  fi
  log_ok "已持久化备份旧版配置与服务文件至：${bak_dir}"

  arch="$(detect_arch)"
  version="$(resolve_target_xray_version)"
  TMP_DIR="$(mktemp -d /tmp/sy-xray-migrate.XXXXXX)"
  download_and_stage_xray "${arch}" "${version}" "${TMP_DIR}"

  XRAY_LOCATION_ASSET="${TMP_DIR}/extract" "${TMP_DIR}/extract/xray" run -test -config "${CONF_FILE}" >/dev/null \
    || die "隔离版 Xray ${version} 无法兼容旧版 ${CONF_FILE}，已中止迁移（未触碰原服务）。"

  if ! load_manifest_data; then
    reset_manifest_state
  fi
  ensure_service_user
  save_manifest "0" "migrate" || die "写入迁移状态清单失败，已中止迁移。"

  local had_service_running="0"
  local pre_state="" pre_load="" pre_active="" pre_sub="" orig_enabled_state=""
  if ! pre_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    die "无法查询旧服务 ${SERVICE_NAME} 当前运行状态，已中止迁移（备份保留在 ${bak_dir}）。"
  fi
  IFS='|' read -r pre_load pre_active pre_sub <<< "${pre_state}"
  if ! orig_enabled_state="$(query_systemd_unit_enabled_state "${SERVICE_NAME}" "${pre_load}")"; then
    die "无法查询旧服务 ${SERVICE_NAME} 的原开机启用状态，已中止迁移（备份保留在 ${bak_dir}）。"
  fi
  case "${orig_enabled_state}" in
    enabled|disabled|not-found) ;;
    *)
      die "旧服务 ${SERVICE_NAME} 当前处于特殊开机启用状态（${orig_enabled_state}），为防回滚无法精确复原已中止迁移（未触碰原服务，备份保留在 ${bak_dir}）。"
      ;;
  esac
  case "${pre_active}" in
    active)
      had_service_running="1"
      systemctl stop "${SERVICE_NAME}" || die "停止旧服务失败，已中止迁移（备份保留在 ${bak_dir}）。"
      ;;
    inactive|failed)
      had_service_running="0"
      ;;
    *)
      die "旧服务 ${SERVICE_NAME} 当前处于非稳定状态（LoadState=${pre_load}, ActiveState=${pre_active}, SubState=${pre_sub}），请待状态稳定后再执行迁移（备份保留在 ${bak_dir}）。"
      ;;
  esac

  if apply_migrate_switch "${TMP_DIR}/extract" "${version}" "${had_service_running}" "${orig_enabled_state}"; then
    install_self_cli
    save_manifest "1" "migrate" || die "迁移已切换但写入完成清单失败，请立即检查 ${MANIFEST_FILE}。"
    if [[ "${had_service_running}" == "1" ]]; then
      log_ok "旧版本迁移完成！已切至隔离路径 ${XRAY_BIN} 与专用用户 ${SERVICE_USER}，原有客户端链接保持完全不变。"
    else
      log_ok "旧版本离线迁移完成！已遵守原停用状态未自动启动（如需启动请执行 sy-node restart）。"
    fi
    cmd_home
    return 0
  fi

  # 迁移切换失败：第一步必须先检查并停止本次可能启动的新服务；未确认停服前绝不覆写任何配置、权限或单元文件！
  log_error "迁移切换失败，正在先确认服务已停止，再从 ${bak_dir} 逐项还原原配置、目录权限、服务单元与开机启用状态..."
  local rollback_errors=0
  local stop_confirmed="0"
  local cur_rb_state="" cur_rb_load="" cur_rb_active="" cur_rb_sub=""
  if ! cur_rb_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    log_error "回滚前无法查询 ${SERVICE_NAME} 当前运行状态，已中止覆写并保留单元与备份供排障。"
    rollback_errors=$((rollback_errors + 1))
  else
    IFS='|' read -r cur_rb_load cur_rb_active cur_rb_sub <<< "${cur_rb_state}"
    if [[ "${cur_rb_active}" == "inactive" || "${cur_rb_active}" == "failed" ]]; then
      stop_confirmed="1"
    else
      if ! systemctl stop "${SERVICE_NAME}" 2>/dev/null; then
        log_error "回滚阶段停止本次启动的新服务 ${SERVICE_NAME} 失败（当前 ActiveState=${cur_rb_active}，已中止覆写并保留单元与备份供排障）。"
        rollback_errors=$((rollback_errors + 1))
      else
        local after_stop_state="" after_stop_load="" after_stop_active="" after_stop_sub=""
        if ! after_stop_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
          log_error "回滚执行 stop 后无法再次查询确认 ${SERVICE_NAME} 已停止（已中止覆写并保留单元与备份供排障）。"
          rollback_errors=$((rollback_errors + 1))
        else
          IFS='|' read -r after_stop_load after_stop_active after_stop_sub <<< "${after_stop_state}"
          if [[ "${after_stop_active}" == "inactive" || "${after_stop_active}" == "failed" ]]; then
            stop_confirmed="1"
          else
            log_error "回滚执行 stop 后 ${SERVICE_NAME} 仍未处于停止状态（ActiveState=${after_stop_active}, SubState=${after_stop_sub}，已中止覆写并保留单元与备份供排障）。"
            rollback_errors=$((rollback_errors + 1))
          fi
        fi
      fi
    fi
  fi

  local service_restored_state="unknown"
  if [[ "${stop_confirmed}" == "1" ]]; then
    if ! cp -a "${bak_dir}/config.json" "${CONF_FILE}" 2>/dev/null; then
      log_error "回滚还原配置文件 ${CONF_FILE} 失败。"
      rollback_errors=$((rollback_errors + 1))
    fi
    if ! cp -a "${bak_dir}/node-info.env" "${INFO_FILE}" 2>/dev/null; then
      log_error "回滚还原节点信息 ${INFO_FILE} 失败。"
      rollback_errors=$((rollback_errors + 1))
    fi
    if ! chown "${orig_dir_owner}" "${CONF_DIR}" 2>/dev/null; then
      log_error "回滚还原目录属主（${orig_dir_owner} -> ${CONF_DIR}）失败。"
      rollback_errors=$((rollback_errors + 1))
    fi
    if ! chmod "${orig_dir_mode}" "${CONF_DIR}" 2>/dev/null; then
      log_error "回滚还原目录权限（${orig_dir_mode} -> ${CONF_DIR}）失败。"
      rollback_errors=$((rollback_errors + 1))
    fi
    if ! chown "${orig_cfg_owner}" "${CONF_FILE}" 2>/dev/null; then
      log_error "回滚还原配置属主（${orig_cfg_owner} -> ${CONF_FILE}）失败。"
      rollback_errors=$((rollback_errors + 1))
    fi
    if ! chmod "${orig_cfg_mode}" "${CONF_FILE}" 2>/dev/null; then
      log_error "回滚还原配置权限（${orig_cfg_mode} -> ${CONF_FILE}）失败。"
      rollback_errors=$((rollback_errors + 1))
    fi

    if [[ -f "${bak_dir}/${SERVICE_NAME}.service" ]]; then
      if ! cp -a "${bak_dir}/${SERVICE_NAME}.service" "${SERVICE_FILE}" 2>/dev/null; then
        log_error "回滚还原原服务单元 ${SERVICE_FILE} 失败。"
        rollback_errors=$((rollback_errors + 1))
      elif ! systemctl daemon-reload 2>/dev/null; then
        log_error "回滚后执行 systemctl daemon-reload 失败。"
        rollback_errors=$((rollback_errors + 1))
      else
        case "${orig_enabled_state}" in
          disabled)
            if ! systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1; then
              log_error "回滚恢复原未启用状态（systemctl disable）失败。"
              rollback_errors=$((rollback_errors + 1))
            fi
            ;;
          enabled)
            if ! systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1; then
              log_error "回滚恢复原开机启用状态（systemctl enable）失败。"
              rollback_errors=$((rollback_errors + 1))
            fi
            ;;
          *)
            ;;
        esac

        if [[ "${had_service_running}" == "1" ]]; then
          if systemctl restart "${SERVICE_NAME}" 2>/dev/null && verify_service_and_port "${INFO_NODE_PORT}"; then
            service_restored_state="running"
          else
            log_error "回滚后重启旧服务或端口 TCP ${INFO_NODE_PORT} 监听验证未通过。"
            rollback_errors=$((rollback_errors + 1))
          fi
        else
          local post_rb_state="" post_rb_load="" post_rb_active="" post_rb_sub=""
          if post_rb_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
            IFS='|' read -r post_rb_load post_rb_active post_rb_sub <<< "${post_rb_state}"
            if [[ "${post_rb_active}" == "inactive" || "${post_rb_active}" == "failed" ]]; then
              service_restored_state="stopped"
            else
              log_error "迁移前旧服务处于停用状态，但回滚后当前仍处于非停止状态（ActiveState=${post_rb_active}）。"
              rollback_errors=$((rollback_errors + 1))
            fi
          else
            log_error "回滚后无法查询 ${SERVICE_NAME} 状态以确认恢复至原停用状态。"
            rollback_errors=$((rollback_errors + 1))
          fi
        fi
      fi
    else
      # 原环境无旧服务单元文件：先撤销本次切换可能创建的开机启用软链，再删新单元并重载，最后必须向 systemd 查询确认停用
      if [[ -f "${SERVICE_FILE}" ]]; then
        if ! systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1; then
          log_error "回滚撤销迁移中途创建的开机启用链接（systemctl disable）失败。"
          rollback_errors=$((rollback_errors + 1))
        fi
        if ! rm -f -- "${SERVICE_FILE}" 2>/dev/null; then
          log_error "清理迁移中途生成的服务单元 ${SERVICE_FILE} 失败。"
          rollback_errors=$((rollback_errors + 1))
        elif ! systemctl daemon-reload 2>/dev/null; then
          log_error "清理临时服务单元后执行 systemctl daemon-reload 失败。"
          rollback_errors=$((rollback_errors + 1))
        fi
      fi
      if [[ "${had_service_running}" == "0" ]]; then
        local final_rb_state="" final_rb_load="" final_rb_active="" final_rb_sub=""
        if final_rb_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
          IFS='|' read -r final_rb_load final_rb_active final_rb_sub <<< "${final_rb_state}"
          if [[ "${final_rb_active}" == "inactive" || "${final_rb_active}" == "failed" ]]; then
            service_restored_state="stopped"
          else
            log_error "清理临时服务单元后 ${SERVICE_NAME} 仍未处于停止状态（ActiveState=${final_rb_active}）。"
            rollback_errors=$((rollback_errors + 1))
          fi
        else
          log_error "清理临时服务单元后无法向 systemd 确认 ${SERVICE_NAME} 已处于停止状态。"
          rollback_errors=$((rollback_errors + 1))
        fi
      else
        log_error "迁移前服务处于运行态但缺少旧服务单元备份，无法自动恢复运行。"
        rollback_errors=$((rollback_errors + 1))
      fi
    fi
  fi

  if (( rollback_errors == 0 )) && [[ "${service_restored_state}" == "running" ]]; then
    die "迁移失败，已还原原配置、目录权限、服务单元与开机启用状态，旧服务已恢复运行并通过端口 TCP ${INFO_NODE_PORT} 监听验证！备份保留在 ${bak_dir}，请排查后重试 bash $0 migrate。"
  elif (( rollback_errors == 0 )) && [[ "${service_restored_state}" == "stopped" ]]; then
    die "迁移失败，已还原原配置、目录权限、服务单元与开机启用状态，已确认恢复至原停用状态！备份保留在 ${bak_dir}，请排查后重试 bash $0 migrate。"
  else
    die "迁移失败且回滚核验存在 ${rollback_errors} 项异常，未能确认完整恢复！原配置备份保留在 ${bak_dir}，请立即人工排查（请勿直接运行普通 install）。"
  fi
}

cmd_uninstall() {
  require_root
  acquire_lock

  if [[ ! -f "${SERVICE_FILE}" && ! -d "${APP_DIR}" && ! -d "${CONF_DIR}" && ! -f "${CLI_BIN}" ]]; then
    log_warn "未检测到本机安装过 ${SERVICE_NAME}，未执行任何删除操作。"
    return 0
  fi

  local has_valid_manifest="1"
  if ! load_manifest_data; then
    has_valid_manifest="0"
    if [[ "${UNINSTALL_FORCE_WITHOUT_MANIFEST:-0}" != "1" ]]; then
      log_error "未找到有效安装清单（${MANIFEST_FILE} 不存在或格式损坏），为防误删未知归属的资源，已拒绝自动清理。"
      log_info "请先人工确认 ${APP_DIR}、${CONF_DIR}、${SERVICE_FILE} 归属；如确认仅清理本项目已知文件（不删未知文件、不改防火墙/用户），请执行："
      log_info "  UNINSTALL_FORCE_WITHOUT_MANIFEST=1 bash $0 uninstall"
      exit 1
    fi
    log_warn "已启用无清单保守卸载模式：仅确认停服并移除本项目已知登记文件，保留所有未知文件、用户与防火墙规则。"
    reset_manifest_state
  fi

  log_warn "正在按安装清单卸载 ${SERVICE_NAME}（仅清理本项目登记资源，不影响宿主机其他 Xray 服务）..."

  # 1. 先只读核验 systemd 状态（绝不在任何状态变更前修改服务），查询失败或处于状态转换中立即中止！
  local need_disable="0" need_stop="0"
  local state_str="" load_state="" active_state="" sub_state=""
  if ! state_str="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
    die "无法查询 ${SERVICE_NAME} 服务状态（systemctl 不可用、管理器不可达或查询返回错误）！为防止服务仍在运行而文件被删，已中止卸载。"
  fi
  IFS='|' read -r load_state active_state sub_state <<< "${state_str}"

  case "${active_state}" in
    inactive|failed)
      if [[ "${load_state}" != "not-found" ]]; then
        need_disable="1"
      fi
      ;;
    active)
      need_stop="1"
      need_disable="1"
      ;;
    activating|deactivating|reloading)
      die "${SERVICE_NAME} 当前处于状态转换中（ActiveState=${active_state}, SubState=${sub_state}），请稍后待状态稳定后再执行卸载（未改动任何服务或文件）。"
      ;;
    *)
      die "无法确认 ${SERVICE_NAME} 是否已安全停止（LoadState=${load_state}, ActiveState=${active_state}），已中止卸载（未改动任何服务或文件）。"
      ;;
  esac

  # 2. 在执行任何停服、取消自启或删除动作前，先把“卸载进行中”状态可靠写入清单！
  #    若写清单失败，服务运行状态、自启状态与磁盘文件全部保持原样。
  if [[ "${has_valid_manifest}" == "1" ]]; then
    save_manifest "0" "uninstall" || die "写入卸载状态清单失败，已中止卸载（未停止服务、未关闭自启、未删除任何文件）。"
  fi

  # 3. 执行停服并二次确认停服；停服失败一律在删除任何文件前中止（清单已记录 uninstall 进度便于首页识别）
  if [[ "${need_stop}" == "1" ]]; then
    if ! systemctl stop "${SERVICE_NAME}"; then
      die "停止 ${SERVICE_NAME} 服务失败！已中止卸载（未删除任何文件，清单已记录卸载进度）。"
    fi
    local post_state="" post_load="" post_active="" post_sub=""
    if ! post_state="$(query_systemd_unit_state "${SERVICE_NAME}")"; then
      die "执行 stop 后无法再次确认 ${SERVICE_NAME} 状态！已中止卸载（未删除任何文件）。"
    fi
    IFS='|' read -r post_load post_active post_sub <<< "${post_state}"
    if [[ "${post_active}" != "inactive" && "${post_active}" != "failed" ]]; then
      die "执行 stop 后 ${SERVICE_NAME} 仍处于非停止状态（ActiveState=${post_active}, SubState=${post_sub}）！已中止卸载（未删除任何文件）。"
    fi
  fi

  local uninstall_errors=0
  local keep_service_unit="0"
  if [[ "${need_disable}" == "1" ]]; then
    if ! systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1; then
      local after_dis_en=""
      if after_dis_en="$(query_systemd_unit_enabled_state "${SERVICE_NAME}" "${load_state}")"; then
        if [[ "${after_dis_en}" == "enabled" || "${after_dis_en}" == "enabled-runtime" ]]; then
          log_error "关闭 ${SERVICE_NAME} 开机自启失败（当前仍为 ${after_dis_en}），已保留单元文件与清单以便重试。"
          keep_service_unit="1"
          uninstall_errors=$((uninstall_errors + 1))
        else
          log_warn "禁用 ${SERVICE_NAME} 开机自启返回非零，但已核实当前状态为 ${after_dis_en}，继续清理服务单元文件。"
        fi
      else
        log_error "关闭 ${SERVICE_NAME} 开机自启失败且无法核实最终启用状态，已保留单元文件与清单以便重试。"
        keep_service_unit="1"
        uninstall_errors=$((uninstall_errors + 1))
      fi
    fi
  fi

  # 4. 清理服务文件、隔离二进制与配置（CLI 管理入口与清单文件留到全部清理无错后再删，确保部分失败后可直接重试）
  if [[ "${keep_service_unit}" == "1" ]]; then
    if [[ "${has_valid_manifest}" == "1" ]]; then
      save_manifest "0" "uninstall" || true
    fi
    die "关闭 ${SERVICE_NAME} 开机自启失败且无法确认已关闭，已立即暂停卸载；服务单元、Xray 核心、配置、账户、CLI 与清单均保留，请排查后重试。"
  fi

  rm -f -- "${SERVICE_FILE}" || uninstall_errors=$((uninstall_errors + 1))
  rm -f -- "${XRAY_BIN}" "${XRAY_SHARE_DIR}/geoip.dat" "${XRAY_SHARE_DIR}/geosite.dat" || uninstall_errors=$((uninstall_errors + 1))
  rm -f -- "${CONF_FILE}" "${INFO_FILE}" || uninstall_errors=$((uninstall_errors + 1))

  rmdir "${APP_DIR}/bin" 2>/dev/null || true
  rmdir "${XRAY_SHARE_DIR}" 2>/dev/null || true
  if [[ -d "${APP_DIR}" ]] && ! rmdir "${APP_DIR}" 2>/dev/null; then
    log_warn "目录 ${APP_DIR} 中存在未知文件，已安全保留未删除。"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
  fi

  # 3. BBR 清理：缺少哈希归属证明默认保留
  if [[ "${MANIFEST_WROTE_BBR}" == "1" ]]; then
    if [[ ! -f "${BBR_SYSCTL_FILE}" ]]; then
      MANIFEST_WROTE_BBR="0"
      MANIFEST_BBR_SHA256=""
    elif [[ -z "${MANIFEST_BBR_SHA256}" ]]; then
      log_warn "历史清单缺少 ${BBR_SYSCTL_FILE} 的哈希归属证明，为防误删已默认保留，请人工核查：${BBR_SYSCTL_FILE}"
      MANIFEST_WROTE_BBR="0"
    else
      local cur_sha=""
      cur_sha="$(sha256sum "${BBR_SYSCTL_FILE}" | awk '{print tolower($1)}' || true)"
      if [[ "${cur_sha}" != "${MANIFEST_BBR_SHA256}" ]]; then
        log_warn "检测到 ${BBR_SYSCTL_FILE} 在安装后曾被管理员修改，已保留该文件未做还原。"
        MANIFEST_WROTE_BBR="0"
        MANIFEST_BBR_SHA256=""
      else
        if rm -f -- "${BBR_SYSCTL_FILE}"; then
          local bbr_restore_warn="0"
          if [[ -n "${MANIFEST_PREV_QDISC}" ]]; then
            if ! sysctl -w "net.core.default_qdisc=${MANIFEST_PREV_QDISC}" >/dev/null 2>&1; then
              log_warn "恢复原内核参数 net.core.default_qdisc=${MANIFEST_PREV_QDISC} 返回非零，请按需人工核查。"
              bbr_restore_warn="1"
            fi
          fi
          if [[ -n "${MANIFEST_PREV_CC}" ]]; then
            if ! sysctl -w "net.ipv4.tcp_congestion_control=${MANIFEST_PREV_CC}" >/dev/null 2>&1; then
              log_warn "恢复原内核参数 net.ipv4.tcp_congestion_control=${MANIFEST_PREV_CC} 返回非零，请按需人工核查。"
              bbr_restore_warn="1"
            fi
          fi
          MANIFEST_WROTE_BBR="0"
          MANIFEST_BBR_SHA256=""
          if [[ "${bbr_restore_warn}" == "0" ]]; then
            log_ok "已清理本项目创建的 BBR 配置文件并恢复原参数（qdisc=${MANIFEST_PREV_QDISC:-unchanged}, cc=${MANIFEST_PREV_CC:-unchanged}）。"
          else
            log_warn "已清理本项目创建的 BBR 配置文件，但部分运行时 sysctl 恢复返回非零（重启后将恢复系统默认）。"
          fi
        else
          log_error "删除 ${BBR_SYSCTL_FILE} 失败。"
          uninstall_errors=$((uninstall_errors + 1))
        fi
      fi
    fi
  fi

  # 4. UFW 清理：严格区分缺少注释证明 / 工具缺失 / 明确停用 / 状态查询异常 / 规则已不存在 / 撤销失败
  if [[ -n "${MANIFEST_UFW_PORTS}" ]]; then
    if [[ -z "${MANIFEST_UFW_COMMENT}" ]]; then
      log_warn "历史清单记录了 UFW 端口（${MANIFEST_UFW_PORTS}）但缺少规则注释归属证明，为防误删原有防火墙规则已默认保留，请人工核查：ufw status numbered"
      MANIFEST_UFW_PORTS=""
    else
      local ufw_state=""
      ufw_state="$(query_ufw_status || true)"
      case "${ufw_state}" in
        active)
          local -a ufw_list=()
          local p del_rc
          IFS=',' read -r -a ufw_list <<< "${MANIFEST_UFW_PORTS}"
          for p in "${ufw_list[@]}"; do
            [[ -z "${p}" ]] && continue
            del_rc=0
            ufw_delete_owned_port_rules "${p}" "${MANIFEST_UFW_COMMENT}" || del_rc=$?
            if (( del_rc == 0 )); then
              MANIFEST_UFW_PORTS="$(csv_list_remove "${MANIFEST_UFW_PORTS}" "${p}")"
              log_ok "已按全字段精确匹配（${p}/tcp + 注释 ${MANIFEST_UFW_COMMENT}）撤销 UFW 规则，同端口及相似注释的其他规则未受影响。"
            elif (( del_rc == 2 )); then
              MANIFEST_UFW_PORTS="$(csv_list_remove "${MANIFEST_UFW_PORTS}" "${p}")"
              log_warn "UFW 中未找到完全匹配 ${p}/tcp 且注释全等于 ${MANIFEST_UFW_COMMENT} 的规则（规则已不存在或已被手动修改），已从清单移除并保留现有规则。"
            else
              log_error "撤销 UFW 端口 ${p}/tcp 规则失败，已保留在清单中以便重试。"
              uninstall_errors=$((uninstall_errors + 1))
            fi
          done
          ;;
        missing)
          log_warn "[无法核实] 系统未安装 ufw 命令，无法确认已登记规则（${MANIFEST_UFW_PORTS}）是否已撤销，已保留在待清理清单中以便人工核查（确认已无残留后可手动清理 ${MANIFEST_FILE}）。"
          uninstall_errors=$((uninstall_errors + 1))
          ;;
        inactive)
          log_warn "系统 UFW 当前处于停用状态（Status: inactive），不会自动启动防火墙；已登记的持久规则（${MANIFEST_UFW_PORTS}）保留在待清理清单中，启用 UFW 后可执行 sy-node uninstall 清理。"
          uninstall_errors=$((uninstall_errors + 1))
          ;;
        *)
          log_error "查询系统 UFW 状态异常（${ufw_state:-unknown}），无法确认已登记端口（${MANIFEST_UFW_PORTS}）是否已撤销，已保留在清单中以便重试。"
          uninstall_errors=$((uninstall_errors + 1))
          ;;
      esac
    fi
  fi

  # 5. firewalld 清理：严格区分工具缺失 / 明确停用 / 运行中 / 状态查询异常 / 撤销失败；旧合并字段默认保留提醒
  if [[ -n "${MANIFEST_LEGACY_FIREWALLD_PORTS}" && -z "${MANIFEST_FIREWALLD_RULES}" ]]; then
    log_warn "历史清单包含旧版合并 firewalld 端口记录（${MANIFEST_LEGACY_FIREWALLD_PORTS}），无法区分各端口持久/运行时与区域归属，已默认保留，请人工核查。"
  fi
  if [[ -n "${MANIFEST_FIREWALLD_RULES}" ]]; then
    local fw_state=""
    fw_state="$(query_firewalld_service_state || true)"
    case "${fw_state}" in
      active)
        local -a fw_rules_arr=()
        local rule rz rp rproto rscope rm_ok
        IFS=',' read -r -a fw_rules_arr <<< "${MANIFEST_FIREWALLD_RULES}"
        for rule in "${fw_rules_arr[@]}"; do
          [[ -z "${rule}" ]] && continue
          IFS=':' read -r rz rp rproto rscope <<< "${rule}"
          rm_ok="0"
          if [[ "${rscope}" == "perm" ]]; then
            if firewall-cmd --zone="${rz}" --permanent --remove-port="${rp}/${rproto}" >/dev/null 2>&1; then
              rm_ok="1"
            fi
          elif [[ "${rscope}" == "runtime" ]]; then
            if firewall-cmd --zone="${rz}" --remove-port="${rp}/${rproto}" >/dev/null 2>&1; then
              rm_ok="1"
            fi
          fi
          if [[ "${rm_ok}" == "1" ]]; then
            MANIFEST_FIREWALLD_RULES="$(csv_list_remove "${MANIFEST_FIREWALLD_RULES}" "${rule}")"
            log_ok "已精准撤销 firewalld 规则：${rule}"
          else
            log_error "撤销 firewalld 规则失败（已保留在清单中以便重试）：${rule}"
            uninstall_errors=$((uninstall_errors + 1))
          fi
        done
        ;;
      missing)
        local -a fw_miss_arr=()
        local mrule mrz mrp mrproto mrscope remaining_miss_perm=""
        IFS=',' read -r -a fw_miss_arr <<< "${MANIFEST_FIREWALLD_RULES}"
        for mrule in "${fw_miss_arr[@]}"; do
          [[ -z "${mrule}" ]] && continue
          IFS=':' read -r mrz mrp mrproto mrscope <<< "${mrule}"
          if [[ "${mrscope}" == "perm" ]]; then
            remaining_miss_perm="$(csv_list_add "${remaining_miss_perm}" "${mrule}")"
          fi
        done
        MANIFEST_FIREWALLD_RULES="${remaining_miss_perm}"
        if [[ -n "${MANIFEST_FIREWALLD_RULES}" ]]; then
          log_warn "[无法核实] 系统未安装 firewall-cmd 工具，已清理 runtime 记录，但无法核实持久规则（${MANIFEST_FIREWALLD_RULES}）是否仍残留于配置文件，已保留在待清理清单中以便人工核查（确认无残留后可手动删除 ${MANIFEST_FILE}）。"
          uninstall_errors=$((uninstall_errors + 1))
        else
          log_info "系统未安装 firewall-cmd 工具，已登记规则均为 runtime，已从清单移除。"
        fi
        ;;
      inactive)
        # firewalld 停用时运行时规则已自动失效可移除，但永久规则仍保存在区域配置中，不主动拉起防火墙，保留 perm 记录待重试
        local -a fw_inactive_arr=()
        local irule irz irp irproto irscope remaining_perm=""
        IFS=',' read -r -a fw_inactive_arr <<< "${MANIFEST_FIREWALLD_RULES}"
        for irule in "${fw_inactive_arr[@]}"; do
          [[ -z "${irule}" ]] && continue
          IFS=':' read -r irz irp irproto irscope <<< "${irule}"
          if [[ "${irscope}" == "perm" ]]; then
            remaining_perm="$(csv_list_add "${remaining_perm}" "${irule}")"
          fi
        done
        MANIFEST_FIREWALLD_RULES="${remaining_perm}"
        if [[ -n "${MANIFEST_FIREWALLD_RULES}" ]]; then
          log_warn "系统 firewalld 当前处于停用状态，不会自动启动防火墙；已清理失效的 runtime 记录，无法核实的持久规则（${MANIFEST_FIREWALLD_RULES}）已保留在待清理清单中，启动 firewalld 后请运行 sy-node uninstall 完成清理。"
          uninstall_errors=$((uninstall_errors + 1))
        else
          log_info "系统 firewalld 当前处于停用状态，已登记规则均为 runtime（停用即失效），已从清单移除。"
        fi
        ;;
      *)
        log_error "查询系统 firewalld 状态异常（${fw_state:-unknown}），无法确认已登记规则（${MANIFEST_FIREWALLD_RULES}）是否已撤销，已保留在清单中以便重试。"
        uninstall_errors=$((uninstall_errors + 1))
        ;;
    esac
  fi

  # 6. 专用用户清理：记录失败不吞错
  if [[ "${MANIFEST_CREATED_USER}" == "1" ]]; then
    if id -u "${SERVICE_USER}" >/dev/null 2>&1; then
      if userdel "${SERVICE_USER}" >/dev/null 2>&1; then
        MANIFEST_CREATED_USER="0"
        log_ok "已删除本项目创建的专用运行用户：${SERVICE_USER}"
      else
        log_error "删除专用运行用户 ${SERVICE_USER} 失败（可能仍有残留进程占用），已保留清单以便排查后重试。"
        uninstall_errors=$((uninstall_errors + 1))
      fi
    else
      MANIFEST_CREATED_USER="0"
    fi
  fi

  # 7. CLI 与清单最终处理：存在失败项时保留 CLI 入口并可靠写回剩余清单，全部无错后才依次删除 CLI 与清单
  if (( uninstall_errors > 0 )); then
    if [[ "${has_valid_manifest}" == "1" ]]; then
      if save_manifest "0" "uninstall"; then
        die "卸载未完全成功（共有 ${uninstall_errors} 项待处理/失败），剩余项已可靠保存至清单 ${MANIFEST_FILE}（模式 uninstall），管理工具 ${CLI_BIN} 已保留，请排查后重新执行：sy-node uninstall（或 bash $0 uninstall）。"
      else
        die "卸载未完全成功（共有 ${uninstall_errors} 项待处理/失败），且写回剩余清单 ${MANIFEST_FILE} 也失败，管理工具 ${CLI_BIN} 已保留，请立即人工核对上方日志中的残留项！"
      fi
    else
      die "无清单保守卸载遇到 ${uninstall_errors} 项删除失败，管理工具 ${CLI_BIN} 已保留，请人工检查残留文件。"
    fi
  fi

  if ! rm -f -- "${CLI_BIN}"; then
    if [[ "${has_valid_manifest}" == "1" ]]; then
      save_manifest "0" "uninstall" || true
    fi
    die "其余已登记资源清理完成，但删除管理工具 ${CLI_BIN} 失败，清单已保留，请排查权限后重试。"
  fi

  rm -f -- "${MANIFEST_FILE}"
  if [[ -d "${CONF_DIR}" ]] && ! rmdir "${CONF_DIR}" 2>/dev/null; then
    log_warn "目录 ${CONF_DIR} 中存在其他未知文件，已安全保留未删除。"
  fi

  log_ok "卸载完成！已按清单清理本项目登记的文件、服务及相关配置。"
}

cmd_install() {
  require_root
  check_systemd
  acquire_lock

  if load_manifest_data; then
    if [[ "${MANIFEST_COMPLETE}" == "0" && "${MANIFEST_INSTALL_MODE}" == "uninstall" && "${FORCE_REINSTALL:-0}" != "1" ]]; then
      log_error "检测到上一次卸载（uninstall）尚未完成，仍有待清理项！"
      log_info "为防止误触发重新安装并生成新密钥，已中止本次安装。"
      log_info "  • 查看剩余项与状态：sy-node（或 sy-node status）"
      log_info "  • 继续完成卸载清理：sy-node uninstall（或 bash $0 uninstall）"
      log_info "  • 确认放弃继续卸载并强制全新重装：FORCE_REINSTALL=1 bash $0 install"
      exit 1
    fi
    if [[ "${MANIFEST_COMPLETE}" == "0" && "${MANIFEST_INSTALL_MODE}" == "migrate" && "${FORCE_REINSTALL:-0}" != "1" ]]; then
      log_error "检测到上一次旧版本迁移（migrate）尚未完成！"
      log_info "为防止普通安装覆盖您原本打算保留的旧节点密钥，已中止本次安装。"
      log_info "  • 继续完成迁移保留原密钥：bash $0 migrate"
      log_info "  • 确认放弃原密钥全新重装：FORCE_REINSTALL=1 bash $0 install"
      exit 1
    fi
    if [[ "${MANIFEST_COMPLETE}" == "0" && "${MANIFEST_INSTALL_MODE}" == "install" && "${FORCE_REINSTALL:-0}" != "1" ]]; then
      local cmd_hint=""
      cmd_hint="$(get_manage_cmd_hint)"
      log_error "检测到上一次安装尚未完整完成！"
      log_info "为避免自动重跑覆盖现有半成品配置，默认仅执行只读提示（未改动任何文件）。"
      log_info "  • 查看当前只读状态：${cmd_hint} status"
      log_info "  • 清理未完成安装残留：${cmd_hint} uninstall"
      log_info "  • 确认继续/覆盖重装：FORCE_REINSTALL=1 ${cmd_hint} install"
      exit 1
    fi
    if [[ "${MANIFEST_COMPLETE}" == "1" && "${FORCE_REINSTALL:-0}" != "1" ]]; then
      log_warn "检测到本机已经完整安装过 ${SERVICE_NAME}（v${MANIFEST_SCRIPT_VER}），为防覆盖正在使用的节点，已停止重复安装。"
      log_info "如需查看连接链接，请显式执行：sy-node url（或 sy-node qr）"
      log_info "如需重装生成全新密钥，请运行：FORCE_REINSTALL=1 bash $0 install"
      cmd_home
      return 0
    fi
    if [[ "${FORCE_REINSTALL:-0}" == "1" ]]; then
      log_warn "已启用 FORCE_REINSTALL=1，将继承原有清单中的用户/防火墙/BBR 创建记录并重新生成节点配置。"
    fi
  else
    if [[ -f "${MANIFEST_FILE}" || -f "${CONF_FILE}" || -f "${INFO_FILE}" || -f "${SERVICE_FILE}" ]]; then
      if [[ "${FORCE_REINSTALL:-0}" != "1" ]]; then
        log_error "检测到本机已存在 ${SERVICE_NAME} 的配置或服务文件，但缺少有效的 v1.1+ 安装清单（可能是 v1.0.0 旧版本安装，或清单文件已损坏）。"
        log_info "为防止覆盖您正在使用的原有节点密钥，已中止自动安装！"
        log_info "  • 保留原有密钥并平滑迁移至 v${SCRIPT_VERSION}：bash $0 migrate"
        log_info "  • 确认放弃旧配置并全新重装：FORCE_REINSTALL=1 bash $0"
        exit 1
      fi
      log_warn "已启用 FORCE_REINSTALL=1 且无有效旧清单，将保守重置资源记录（不会接管历史用户或历史防火墙规则的删除权）。"
    fi
    reset_manifest_state
  fi

  log_info "开始部署 SY-Reality-Node v${SCRIPT_VERSION}（官方 XTLS/Xray-core 独立隔离模式）..."
  install_dependencies

  local arch version port sni pub_ip node_name
  arch="$(detect_arch)"
  version="$(resolve_target_xray_version)"
  port="$(choose_port)"
  sni="$(choose_sni)"
  pub_ip="$(detect_public_ip)"
  node_name="$(sanitize_node_name "${NODE_NAME:-SY-Reality}")"

  log_info "部署参数确认：架构=${arch} | Xray=${version} | 端口=${port} | 伪装域名=${sni}"

  TMP_DIR="$(mktemp -d /tmp/sy-xray-install.XXXXXX)"
  download_and_stage_xray "${arch}" "${version}" "${TMP_DIR}"

  ensure_service_user
  save_manifest "0" "install" || die "写入初始安装清单失败。"

  if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    systemctl stop "${SERVICE_NAME}" || die "停止既有服务失败，已中止安装。"
  fi
  install_staged_xray "${TMP_DIR}/extract" || die "安装隔离版 Xray 失败。"

  generate_reality_credentials
  write_xray_config "${port}" "${sni}" "${GEN_UUID}" "${GEN_PRIV_KEY}" "${GEN_SHORT_ID}" "${pub_ip}"
  if ! write_systemd_service "${port}"; then
    log_error "服务启动或端口归属复检未通过，最近日志如下："
    journalctl -u "${SERVICE_NAME}" -n 25 --no-pager >&2 || true
    die "${SERVICE_NAME} 服务未能正常稳定监听 TCP ${port}。"
  fi

  open_firewall_port "${port}"
  save_manifest "0" "install" || die "更新防火墙清单失败。"

  enable_bbr
  save_manifest "0" "install" || die "更新 BBR 清单失败。"

  save_node_info "${pub_ip}" "${port}" "${sni}" "${GEN_UUID}" "${GEN_PUB_KEY}" "${GEN_SHORT_ID}" "${node_name}" "${version}"
  install_self_cli

  save_manifest "1" "install" || die "写入最终完成清单失败。"
  local fallback_port="0"
  if [[ -z "${NODE_PORT:-}" && "${port}" != "443" ]]; then
    fallback_port="1"
  fi
  print_first_setup_guide "${fallback_port}"
}

cmd_restart() {
  require_root
  check_systemd
  acquire_lock
  guard_against_incomplete_uninstall "restart"

  if [[ ! -f "${CONF_FILE}" ]] || ! load_node_info_data; then
    die "配置文件（${CONF_FILE}）或节点信息（${INFO_FILE}）缺失/损坏，已拒绝重启，请先运行 $(get_manage_cmd_hint) status 排查。"
  fi
  local match_rc=0
  verify_info_matches_config || match_rc=$?
  if (( match_rc == 2 )); then
    die "缺少结构化 JSON 解析器（python3 或 jq），无法完成重启前配置一致性校验，已拒绝重启。"
  elif (( match_rc != 0 )); then
    die "节点信息与配置文件字段不一致或配置 JSON 无法解析，已拒绝重启（未调用 restart）。"
  fi
  [[ -x "${XRAY_BIN}" ]] || die "未找到可执行的 Xray 核心（${XRAY_BIN}），已拒绝重启。"
  XRAY_LOCATION_ASSET="${XRAY_SHARE_DIR}" "${XRAY_BIN}" run -test -config "${CONF_FILE}" >/dev/null 2>&1 \
    || die "Xray 配置预检失败，已拒绝重启（未调用 restart）。"

  systemctl restart "${SERVICE_NAME}" || die "重启 ${SERVICE_NAME} 服务失败。"

  if ! verify_service_and_port "${INFO_NODE_PORT}"; then
    die "重启完成但服务活跃或端口 TCP ${INFO_NODE_PORT} 归属复检未通过，请运行 $(get_manage_cmd_hint) status 或 $(get_manage_cmd_hint) logs 排查。"
  fi
  log_ok "已重启 ${SERVICE_NAME} 服务并双重验证端口 TCP ${INFO_NODE_PORT} 归属正常。"
}

main() {
  local action="${1:-}"
  if [[ -z "${action}" ]]; then
    local invoker_name
    invoker_name="$(basename -- "${0:-}")"
    if [[ "${invoker_name}" == "sy-node" || "${0:-}" == "${CLI_BIN}" \
      || -f "${MANIFEST_FILE}" || -f "${CONF_FILE}" || -f "${INFO_FILE}" || -f "${SERVICE_FILE}" || -f "${CLI_BIN}" ]]; then
      action="home"
    else
      action="install"
    fi
  fi

  case "${action}" in
    home|info)
      require_root
      cmd_home
      ;;
    install)
      cmd_install
      ;;
    migrate)
      cmd_migrate
      ;;
    url)
      require_root
      cmd_show_url
      ;;
    qr)
      require_root
      cmd_show_qr
      ;;
    status)
      require_root
      cmd_status
      ;;
    logs|log)
      require_root
      cmd_logs
      ;;
    restart)
      cmd_restart
      ;;
    update|upgrade)
      cmd_update
      ;;
    uninstall|remove)
      cmd_uninstall
      ;;
    -h|--help|help)
      printf "用法: %s [home|install|migrate|status|url|qr|logs|restart|update|uninstall]\n" "$0"
      ;;
    *)
      die "未知命令：${action}（支持：home | install | migrate | status | url | qr | logs | restart | update | uninstall）"
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

