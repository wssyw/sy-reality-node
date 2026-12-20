#!/usr/bin/env bash
# ==============================================================================
# SY-Reality-Node v1.1.11 零漏报严格隔离 Bash 离线行为测试套件
#
# 可靠性保证：
#   1. 每个用例在独立严格模式子进程（bash -euo pipefail）中执行，绝不使用 `if ("$@")`。
#   2. 彻底禁止裸写 `! cmd` 作为断言（Bash 中 `!` 不触发 errexit），所有断言统一使用
#      显式 assert_* 函数，失败立即打印诊断并 exit 1。
#   3. 所有宿主机危险命令默认拦截为报错（rc=99）且写入独立的 UNEXPECTED_LOG；
#      每个用例结束前强制检查 UNEXPECTED_LOG 必须为空（防止在条件分支中被吞掉）。
#
# 用法（Linux / macOS / Git Bash）：
#   bash tests/test_bash_behavior.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TARGET_SCRIPT="${PROJECT_ROOT}/install.sh"

PASS_COUNT=0
FAIL_COUNT=0

# 显式断言工具（全部在失败时立刻返回非零并触发严格子进程退出）
fail_assert() {
  printf "ASSERTION FAILED: %s\n" "$*" >&2
  exit 1
}

assert_eq() {
  local actual="$1" expected="$2" msg="${3:-values not equal}"
  [[ "${actual}" == "${expected}" ]] || fail_assert "${msg} (expected='${expected}', actual='${actual}')"
}

assert_rc_zero() {
  local rc="$1" msg="${2:-expected exit code 0}"
  (( rc == 0 )) || fail_assert "${msg} (actual rc=${rc})"
}

assert_rc_nonzero() {
  local rc="$1" msg="${2:-expected non-zero exit code}"
  (( rc != 0 )) || fail_assert "${msg} (actual rc=0)"
}

assert_file_exists() {
  [[ -f "$1" ]] || fail_assert "expected file to exist: $1"
}

assert_file_missing() {
  [[ ! -e "$1" ]] || fail_assert "expected path to be absent: $1"
}

assert_file_contains() {
  local file="$1" pattern="$2" msg="${3:-pattern not found}"
  [[ -r "${file}" ]] || fail_assert "${msg} (file unreadable: ${file})"
  local rc=0
  set +e
  grep -Eq -- "${pattern}" "${file}"
  rc=$?
  set -e
  (( rc == 0 )) || fail_assert "${msg} (pattern='${pattern}' not in ${file}, grep rc=${rc})"
}

assert_file_contains_exact() {
  local file="$1" line="$2" msg="${3:-exact line not found}"
  [[ -r "${file}" ]] || fail_assert "${msg} (file unreadable: ${file})"
  local rc=0
  set +e
  grep -Fxq -- "${line}" "${file}"
  rc=$?
  set -e
  (( rc == 0 )) || fail_assert "${msg} (line='${line}' not in ${file}, grep rc=${rc})"
}

assert_file_not_contains() {
  local file="$1" pattern="$2" msg="${3:-unexpected pattern found}"
  [[ -r "${file}" ]] || fail_assert "${msg} (file unreadable: ${file})"
  local rc=0
  set +e
  grep -Eq -- "${pattern}" "${file}"
  rc=$?
  set -e
  if (( rc == 0 )); then
    fail_assert "${msg} (forbidden pattern='${pattern}' found in ${file})"
  elif (( rc > 1 )); then
    fail_assert "${msg} (grep error rc=${rc} on ${file})"
  fi
}

assert_cmd_fails() {
  local rc=0
  set +e
  "$@"
  rc=$?
  set -e
  (( rc != 0 )) || fail_assert "expected command to fail but succeeded: $*"
}

assert_no_unexpected_host_cmds() {
  if [[ -n "${UNEXPECTED_LOG:-}" && -s "${UNEXPECTED_LOG}" ]]; then
    fail_assert "unexpected host commands invoked: $(tr '\n' '; ' < "${UNEXPECTED_LOG}")"
  fi
}

run_strict_case() {
  local name="$1"
  local fn_name="$2"
  local out_file err_file rc
  out_file="$(mktemp)"
  err_file="$(mktemp)"
  rc=0

  set +e
  bash -euo pipefail "${BASH_SOURCE[0]}" --run-single "${fn_name}" >"${out_file}" 2>"${err_file}"
  rc=$?
  set -e

  if [[ "${rc}" -eq 0 ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "[PASS] %s\n" "${name}"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf "[FAIL] %s (rc=%d)\n" "${name}" "${rc}" >&2
    if [[ -s "${err_file}" ]]; then
      sed 's/^/       /' "${err_file}" >&2
    fi
  fi
  rm -f -- "${out_file}" "${err_file}"
}

setup_sandbox() {
  SANDBOX="$(mktemp -d)"
  UNEXPECTED_LOG="${SANDBOX}/unexpected_host_cmds.log"
  export SY_TEST_HARNESS="1"
  export SY_APP_DIR="${SANDBOX}/opt/sy-reality"
  export SY_CONF_DIR="${SANDBOX}/etc/xray-sy"
  export SY_BACKUP_ROOT="${SANDBOX}/var/backups/sy-reality"
  export SY_SERVICE_FILE="${SANDBOX}/etc/systemd/system/xray-sy.service"
  export SY_BBR_SYSCTL_FILE="${SANDBOX}/etc/sysctl.d/99-xray-sy-bbr.conf"
  export SY_CLI_BIN="${SANDBOX}/usr/local/sbin/sy-node"
  export SY_LOCK_FILE="${SANDBOX}/run/lock/sy-reality-node.lock"
  export SY_SERVICE_USER="xray-sy"
  export SY_VERIFY_DELAY_SEC="0"
  mkdir -p "${SANDBOX}/etc/systemd/system" "${SANDBOX}/etc/sysctl.d" "${SANDBOX}/usr/local/sbin" "${SANDBOX}/run/lock" "${SANDBOX}/var/backups"

  # shellcheck disable=SC1090
  source "${TARGET_SCRIPT}"

  require_root() { return 0; }
  check_systemd() { return 0; }
  acquire_lock() { return 0; }
  chown() { return 0; }
  chmod() {
    if [[ "$1" == "+x" || "$1" == "0755" || "$1" == "755" || "$1" == "0700" || "$1" == "700" ]]; then
      command chmod "$@" 2>/dev/null || true
    fi
    return 0
  }
  install() {
    local dir_mode=0 mode="" args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -d) dir_mode=1; shift ;;
        -m) mode="$2"; shift 2 ;;
        -o|-g) shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    if [[ "${dir_mode}" == "1" ]]; then
      mkdir -p "${args[@]}"
    else
      cp -f "${args[0]}" "${args[1]}"
      if [[ "${mode}" == "0755" || "${mode}" == "755" || "${mode}" == "0750" ]]; then
        command chmod +x "${args[1]}" 2>/dev/null || true
      fi
    fi
  }

  # 默认拦截所有宿主机系统命令，并独立记录到 UNEXPECTED_LOG（绝不能在条件分支里被悄悄吞掉）
  _unexpected_cmd() {
    printf "%s\n" "$*" >> "${UNEXPECTED_LOG}"
    printf "UNEXPECTED_HOST_CMD: %s\n" "$*" >&2
    return 99
  }
  systemctl()    { _unexpected_cmd "systemctl" "$@"; }
  ufw()          { _unexpected_cmd "ufw" "$@"; }
  firewall-cmd() { _unexpected_cmd "firewall-cmd" "$@"; }
  sysctl()       { _unexpected_cmd "sysctl" "$@"; }
  useradd()      { _unexpected_cmd "useradd" "$@"; }
  userdel()      { _unexpected_cmd "userdel" "$@"; }
  id()           { _unexpected_cmd "id" "$@"; }
  getent()       { _unexpected_cmd "getent" "$@"; }
  ss()           { _unexpected_cmd "ss" "$@"; }
  curl()         { _unexpected_cmd "curl" "$@"; }
  apt-get()      { _unexpected_cmd "apt-get" "$@"; }
  dnf()          { _unexpected_cmd "dnf" "$@"; }
  yum()          { _unexpected_cmd "yum" "$@"; }
  flock()        { _unexpected_cmd "flock" "$@"; }
  qrencode()     { _unexpected_cmd "qrencode" "$@"; }
}

# 辅助：生成合法配置（支持 compact 单行与 pretty 多行两种 RFC8259 合法 JSON 形式）
make_valid_config_and_info() {
  local ver="${1:-v26.11.9}"
  local port="${2:-443}"
  local style="${3:-compact}"
  local uuid="11111111-2222-3333-4444-555555555555"
  local pbk="aB3dE5fG7hI9jK1lM3nO5pQ7rS9tU1vW3xY5zA7bC9d"
  local sid="0123456789abcdef"
  mkdir -p "${APP_DIR}/bin" "${XRAY_SHARE_DIR}" "${CONF_DIR}"
  cat > "${XRAY_BIN}" <<EOF
#!/usr/bin/env bash
echo "Xray ${ver}"
EOF
  command chmod +x "${XRAY_BIN}"
  if [[ "${style}" == "compact" ]]; then
    printf '{"inbounds":[{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["%s"]}}}]}\n' \
      "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
  else
    cat > "${CONF_FILE}" <<EOF
{
  "inbounds": [
    {
      "tag": "vless-reality-in",
      "port": ${port},
      "settings": {
        "clients": [
          {
            "id": "${uuid}"
          }
        ]
      },
      "streamSettings": {
        "realitySettings": {
          "serverNames": [
            "www.microsoft.com"
          ],
          "shortIds": [
            "${sid}"
          ]
        }
      }
    }
  ]
}
EOF
  fi
  save_node_info "1.2.3.4" "${port}" "www.microsoft.com" "${uuid}" "${pbk}" "${sid}" "SY" "${ver}"
}

mock_systemctl_inactive() {
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      disable|daemon-reload) return 0 ;;
      is-active) return 3 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
}

# Case 0: 元自测（验证严格子进程捕获中间失败 + assert_file_not_contains 捕获真实命中）
case_meta_strict_assertions() {
  local rc=0
  set +e
  bash -euo pipefail -c 'false; true' >/dev/null 2>&1
  rc=$?
  set -e
  assert_rc_nonzero "${rc}" "strict subshell must fail on mid-failure"

  local tmpf
  tmpf="$(mktemp)"
  echo "LEAKED_SECRET" > "${tmpf}"
  rc=0
  set +e
  (assert_file_not_contains "${tmpf}" "LEAKED_SECRET" "must fail") >/dev/null 2>&1
  rc=$?
  set -e
  rm -f -- "${tmpf}"
  assert_rc_nonzero "${rc}" "assert_file_not_contains must fail when pattern exists"
}

# Case 1: Bash 语法检查
case_syntax() {
  bash -n "${TARGET_SCRIPT}"
}

# Case 2: 正常卸载保留未知文件 + 二次卸载幂等
case_normal_uninstall_and_preserve_unknown() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "pretty"
  echo "user-custom-note" > "${CONF_DIR}/my-custom-file.txt"
  echo "[Unit]" > "${SERVICE_FILE}"
  echo "cli" > "${CLI_BIN}"
  save_manifest "1" "install"
  mock_systemctl_inactive

  cmd_uninstall
  assert_file_missing "${XRAY_BIN}"
  assert_file_missing "${CONF_FILE}"
  assert_file_missing "${MANIFEST_FILE}"
  assert_file_missing "${SERVICE_FILE}"
  assert_file_missing "${CLI_BIN}"
  assert_file_exists "${CONF_DIR}/my-custom-file.txt"

  rm -f "${CONF_DIR}/my-custom-file.txt"
  rmdir "${CONF_DIR}"
  cmd_uninstall
  assert_no_unexpected_host_cmds
}

# Case 3: UFW 4 行精确匹配矩阵（只允许删除编号 1，绝不误删 8443/tcp 与 xray-sy-reality-admin）
case_ufw_exact_matrix_no_substring_misdelete() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  MANIFEST_UFW_PORTS="443"
  MANIFEST_UFW_COMMENT="xray-sy-reality"
  save_manifest "1" "install"
  mock_systemctl_inactive

  local ufw_log="${SANDBOX}/ufw.log"
  ufw() {
    if [[ "$1" == "status" && "${2:-}" == "numbered" ]]; then
      cat <<'EOF'
Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 443/tcp                    ALLOW IN    Anywhere                   # xray-sy-reality
[ 2] 8443/tcp                   ALLOW IN    Anywhere                   # xray-sy-reality
[ 3] 443/tcp                    ALLOW IN    Anywhere                   # xray-sy-reality-admin
[ 4] 443/tcp                    ALLOW IN    Anywhere                   # unrelated
EOF
      return 0
    elif [[ "$1" == "status" ]]; then
      printf "Status: active\n"
      return 0
    fi
    printf "%s" "ufw" >> "${ufw_log}"
    local arg
    for arg in "$@"; do
      printf " %s" "${arg}" >> "${ufw_log}"
    done
    printf "\n" >> "${ufw_log}"
    return 0
  }

  cmd_uninstall
  assert_file_exists "${ufw_log}"
  assert_eq "$(wc -l < "${ufw_log}" | tr -d '[:space:]')" "1" "must only emit exactly 1 ufw delete"
  assert_file_contains_exact "${ufw_log}" "ufw --force delete 1" "must only delete rule 1"
  assert_file_not_contains "${ufw_log}" "delete [234]" "must not delete rules 2, 3, or 4"
  assert_no_unexpected_host_cmds
}

# Case 4: firewalld 同区双端口不同侧（443 原持久新增运行时 + 8443 原运行时新增持久）→ 卸载仅撤销新增的 2 项
case_firewalld_same_zone_independent_scopes() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  local fw_log="${SANDBOX}/fw.log"
  ufw() { return 1; }
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      is-active) [[ "${3:-}" == "firewalld" ]] && return 0 || return 3 ;;
      disable|daemon-reload) return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  firewall-cmd() {
    case "$*" in
      "--get-default-zone") echo "public"; return 0 ;;
      # 443: 原有持久(0), 无运行时(1)
      "--zone=public --permanent --query-port=443/tcp") return 0 ;;
      "--zone=public --query-port=443/tcp") return 1 ;;
      # 8443: 无持久(1), 原有运行时(0)
      "--zone=public --permanent --query-port=8443/tcp") return 1 ;;
      "--zone=public --query-port=8443/tcp") return 0 ;;
      *--add-port=*) return 0 ;;
      *--remove-port=*)
        printf "firewall-cmd" >> "${fw_log}"
        local a; for a in "$@"; do printf " %s" "${a}" >> "${fw_log}"; done
        printf "\n" >> "${fw_log}"
        return 0
        ;;
      *) _unexpected_cmd "firewall-cmd" "$@" ;;
    esac
  }

  open_firewall_port "443"
  open_firewall_port "8443"
  assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:443:tcp:runtime,public:8443:tcp:perm" "independent per-scope records"
  save_manifest "1" "install"

  cmd_uninstall
  assert_eq "$(wc -l < "${fw_log}" | tr -d '[:space:]')" "2" "must only revoke 2 owned entries"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=public --remove-port=443/tcp"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=public --permanent --remove-port=8443/tcp"
  assert_file_not_contains "${fw_log}" "--permanent --remove-port=443/tcp" "must keep admin 443 perm"
  assert_file_not_contains "${fw_log}" "--zone=public --remove-port=8443/tcp" "must keep admin 8443 runtime"
  assert_no_unexpected_host_cmds
}

# Case 5: firewalld 跨区域（public:443 + dmz:8443）独立登记与分别按原区域撤销
case_firewalld_cross_zone_isolation() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  local zone_file="${SANDBOX}/zone" fw_log="${SANDBOX}/fw.log"
  echo "public" > "${zone_file}"
  ufw() { return 1; }
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      is-active) [[ "${3:-}" == "firewalld" ]] && return 0 || return 3 ;;
      disable|daemon-reload) return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  firewall-cmd() {
    case "$*" in
      "--get-default-zone") cat "${zone_file}"; return 0 ;;
      *--query-port=*) return 1 ;;
      *--add-port=*) return 0 ;;
      *--remove-port=*)
        printf "firewall-cmd" >> "${fw_log}"
        local a; for a in "$@"; do printf " %s" "${a}" >> "${fw_log}"; done
        printf "\n" >> "${fw_log}"
        return 0
        ;;
      *) _unexpected_cmd "firewall-cmd" "$@" ;;
    esac
  }

  open_firewall_port "443"
  echo "dmz" > "${zone_file}"
  open_firewall_port "8443"
  save_manifest "1" "install"

  cmd_uninstall
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=public --permanent --remove-port=443/tcp"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=public --remove-port=443/tcp"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=dmz --permanent --remove-port=8443/tcp"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=dmz --remove-port=8443/tcp"
  assert_no_unexpected_host_cmds
}

# Case 6: firewalld 单侧添加失败后重试 → 首次记成功侧，重试补齐缺失侧，卸载全撤销
case_firewalld_partial_failure_then_retry() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  local attempt_file="${SANDBOX}/attempt"
  echo 1 > "${attempt_file}"
  ufw() { return 1; }
  systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 0; fi
    return 3
  }
  firewall-cmd() {
    local attempt
    attempt="$(cat "${attempt_file}")"
    case "$*" in
      "--get-default-zone") echo "public"; return 0 ;;
      "--zone=public --permanent --query-port=8443/tcp")
        [[ "${attempt}" == "1" ]] && return 1 || return 0
        ;;
      "--zone=public --query-port=8443/tcp") return 1 ;;
      "--zone=public --permanent --add-port=8443/tcp") return 0 ;;
      "--zone=public --add-port=8443/tcp")
        [[ "${attempt}" == "1" ]] && return 1 || return 0
        ;;
      *) _unexpected_cmd "firewall-cmd" "$@" ;;
    esac
  }

  open_firewall_port "8443"
  assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:8443:tcp:perm" "first attempt records only succeeded perm"
  echo 2 > "${attempt_file}"
  open_firewall_port "8443"
  assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:8443:tcp:perm,public:8443:tcp:runtime" "retry appends missing runtime"
  assert_no_unexpected_host_cmds
}

# Case 7: 卸载服务状态查询出错（rc=99）、状态转换中（deactivating）、停止失败 → 全部中止且 0 删除
case_uninstall_systemd_state_machine_guards() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  echo "[Unit]" > "${SERVICE_FILE}"
  save_manifest "1" "install"

  # 7a. 查询返回错误（如 rc=99）
  systemctl() { return 99; }
  local rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "query error must abort uninstall"
  assert_file_exists "${XRAY_BIN}"
  assert_file_exists "${CONF_FILE}"
  assert_file_exists "${MANIFEST_FILE}"
  assert_file_exists "${SERVICE_FILE}"

  # 7b. 状态转换中（deactivating）
  systemctl() {
    [[ "$1" == "show" ]] && { printf "LoadState=loaded\nActiveState=deactivating\nSubState=stop-sigterm\n"; return 0; }
    _unexpected_cmd "systemctl" "$@"
  }
  rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "transitioning state must abort uninstall"
  assert_file_exists "${XRAY_BIN}"
  assert_file_exists "${MANIFEST_FILE}"

  # 7c. 运行中且 stop 失败
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=active\nSubState=running\n"; return 0 ;;
      stop) return 1 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "stop failure must abort uninstall"
  assert_file_exists "${XRAY_BIN}"
  assert_file_exists "${MANIFEST_FILE}"
  assert_no_unexpected_host_cmds
}

# Case 8: 卸载删用户成功后另一项失败 → 清单仍独立于已删服务组可靠落盘且返回非零
case_uninstall_saves_remaining_manifest_after_user_deleted() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  echo "cli" > "${CLI_BIN}"
  MANIFEST_CREATED_USER="1"
  MANIFEST_FIREWALLD_RULES="public:443:tcp:perm"
  save_manifest "1" "install"

  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      is-active) [[ "${3:-}" == "firewalld" ]] && return 0 || return 3 ;;
      disable|daemon-reload) return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  firewall-cmd() { return 1; } # 模拟撤销 firewalld 失败
  id() { return 0; }
  userdel() { return 0; }      # 模拟用户和私有组已删成功
  # 模拟 chown 到已删除的 xray-sy 组会报错！验证 save_manifest 仅使用 root:root 仍可成功落盘
  chown() {
    if [[ "$1" == *"xray-sy"* ]]; then return 1; fi
    return 0
  }

  local rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "partial failure must return non-zero"
  assert_file_exists "${MANIFEST_FILE}"
  assert_file_exists "${CLI_BIN}"
  load_manifest_data
  assert_eq "${MANIFEST_CREATED_USER}" "0" "deleted user must be cleared in manifest"
  assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:443:tcp:perm" "failed rule must remain in manifest"
  assert_no_unexpected_host_cmds
}

# Case 9: 兼容 v1.1.0 旧清单（缺注释、缺哈希、旧合并 firewalld 字段）→ 默认全部保留不误删
case_v110_manifest_preserves_unproven_resources() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  echo "# admin custom bbr" > "${BBR_SYSCTL_FILE}"
  cat > "${MANIFEST_FILE}" <<'EOF'
INSTALL_COMPLETE='1'
SCRIPT_VERSION='1.1.0'
CREATED_USER='0'
OPENED_UFW_PORT='443'
OPENED_FIREWALLD_PORT='8443'
WROTE_BBR='1'
EOF
  mock_systemctl_inactive
  # 故意不 mock ufw / firewall-cmd / sysctl，若误调用则 UNEXPECTED_LOG 立刻报 FAIL！

  cmd_uninstall
  assert_file_missing "${XRAY_BIN}"
  assert_file_missing "${MANIFEST_FILE}"
  assert_file_exists "${BBR_SYSCTL_FILE}"
  assert_no_unexpected_host_cmds
}

# Case 10: 空白无关 JSON 一致性校验（紧凑单行 / 多行缩进通过，关键字段不一致失败）
case_json_consistency_whitespace_agnostic() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  load_node_info_data
  verify_info_matches_config

  make_valid_config_and_info "v26.11.9" "443" "pretty"
  load_node_info_data
  verify_info_matches_config

  # 篡改 config.json 中的 port，断言必须拒绝
  sed 's/"port": 443/"port": 8443/' "${CONF_FILE}" > "${CONF_FILE}.bad"
  mv -f "${CONF_FILE}.bad" "${CONF_FILE}"
  assert_cmd_fails verify_info_matches_config
  assert_no_unexpected_host_cmds
}

# Case 11: 节点信息字段不完整或 SHARE_URL 被篡改均被拒绝
case_node_info_strict_and_full_url_validation() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  load_node_info_data

  # 仅保留 vless:// 前缀但参数与字段不匹配，必须拒绝
  sed "s|^SHARE_URL=.*|SHARE_URL='vless://tampered'|" "${INFO_FILE}" > "${INFO_FILE}.tmp"
  mv -f "${INFO_FILE}.tmp" "${INFO_FILE}"
  assert_cmd_fails load_node_info_data

  # 缺少 UUID/PBK/SID 必须拒绝
  cat > "${INFO_FILE}" <<'EOF'
NODE_IP='1.2.3.4'
NODE_PORT='443'
NODE_SNI='www.microsoft.com'
NODE_UUID=''
NODE_PBK=''
NODE_SID=''
SHARE_URL='vless://bad'
EOF
  assert_cmd_fails load_node_info_data
  assert_no_unexpected_host_cmds
}

# Case 12: 升级写入失败（rc=23）、新版验证失败、回滚失败保留持久化备份（使用紧凑单行 JSON 样本！）
case_upgrade_rollback_and_persistent_backup() {
  # 12a: 写入失败触发回滚
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    local ev="${SANDBOX}/ev.log" st="${SANDBOX}/svc.st"
    echo "loaded|active|running" > "${st}"
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.12.0"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    systemctl() {
      printf "systemctl %s\n" "$*" >> "${ev}"
      case "$1" in
        show)
          local cur; cur="$(cat "${st}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        stop) echo "loaded|inactive|dead" > "${st}"; return 0 ;;
        restart) echo "loaded|active|running" > "${st}"; return 0 ;;
        *) return 0 ;;
      esac
    }
    verify_service_and_port() { printf "verify %s\n" "$*" >> "${ev}"; return 0; }
    install_staged_xray() { printf "write-fail-23\n" >> "${ev}"; return 23; }

    local rc=0
    set +e; (cmd_update) 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}"
    assert_file_contains "${ev}" "write-fail-23"
    assert_file_contains "${ev}" "verify 443"
    assert_file_contains "${XRAY_BIN}" "v26.11.9"
    assert_no_unexpected_host_cmds
  )

  # 12b: 新版验证失败，断言新旧版本先后各验证 1 次并恢复旧版
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    local vc="${SANDBOX}/vc" st="${SANDBOX}/svc.st"
    echo 0 > "${vc}"
    echo "loaded|active|running" > "${st}"
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.12.0"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nif [[ "$1" == "version" ]]; then echo "Xray v26.12.0"; fi\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    systemctl() {
      case "$1" in
        show)
          local cur; cur="$(cat "${st}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        stop) echo "loaded|inactive|dead" > "${st}"; return 0 ;;
        restart) echo "loaded|active|running" > "${st}"; return 0 ;;
        *) return 0 ;;
      esac
    }
    verify_service_and_port() {
      local c=$(( $(cat "${vc}") + 1 ))
      echo "${c}" > "${vc}"
      [[ "${c}" -ge 2 ]]
    }

    local rc=0
    set +e; (cmd_update) 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}"
    assert_eq "$(cat "${vc}")" "2" "must verify new version once then restored old version once"
    assert_file_contains "${XRAY_BIN}" "v26.11.9"
    assert_no_unexpected_host_cmds
  )

  # 12c: 回滚失败在生产 EXIT cleanup 后仍保留持久化备份目录
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    local st="${SANDBOX}/svc.st"
    echo "loaded|active|running" > "${st}"
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.12.0"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    systemctl() {
      case "$1" in
        show)
          local cur; cur="$(cat "${st}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        stop) echo "loaded|inactive|dead" > "${st}"; return 0 ;;
        *) return 1 ;;
      esac
    }

    local err_out="${SANDBOX}/err.txt" rc=0
    set +e
    ( trap cleanup EXIT; cmd_update ) 2>"${err_out}"
    rc=$?
    set -e
    assert_rc_nonzero "${rc}"
    local saved_bak
    saved_bak="$(sed -n 's/.*持久化备份已保留在：\([^，]*\)，.*/\1/p' "${err_out}" | head -n 1)"
    [[ -n "${saved_bak}" && "${saved_bak}" == "${BACKUP_ROOT}"/* ]] || fail_assert "backup path not under BACKUP_ROOT: ${saved_bak}"
    assert_file_exists "${saved_bak}/xray"
    assert_file_exists "${saved_bak}/node-info.env"
    assert_no_unexpected_host_cmds
  )
}

# Case 13: 迁移中断保护、v1.0.0 防覆盖保护、restart 缺信息不虚假成功
case_migrate_and_restart_guards() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  save_manifest "0" "migrate"
  assert_cmd_fails bash -c 'exit 1' # sanity
  local rc=0
  set +e; (cmd_install) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "interrupted migrate must block normal install"
  assert_file_contains "${CONF_FILE}" "11111111-2222-3333-4444-555555555555"

  rm -f "${MANIFEST_FILE}"
  rc=0
  set +e; (cmd_install) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "v1.0.0 without manifest must block normal install"

  rm -f "${INFO_FILE}"
  systemctl() { return 0; }
  local rerr="${SANDBOX}/restart.err"
  rc=0
  set +e; (cmd_restart) 2>"${rerr}"; rc=$?; set -e
  assert_rc_nonzero "${rc}" "restart without node-info must return non-zero"
  assert_file_not_contains "${rerr}" "归属正常" "must not report verified success"
  assert_no_unexpected_host_cmds
}

# Case 14: x25519 多格式解析 + 无冒号敏感串零泄露 + 输入校验器纯净 stdout
case_x25519_zero_leak_and_validators() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  mkdir -p "${APP_DIR}/bin"
  local sample_priv="aB3dE5fG7hI9jK1lM3nO5pQ7rS9tU1vW3xY5zA7bC9d"
  local sample_pub="zY9xW7vU5tS3rQ1pO9nM7lK5jI3hG1fE9dC7bA5zY3x"

  local mode
  for mode in v26 mid legacy; do
    cat > "${XRAY_BIN}" <<EOF
#!/usr/bin/env bash
case "\$1" in
  uuid) echo "11111111-2222-3333-4444-555555555555" ;;
  version) echo "Xray 26.11.9" ;;
  x25519)
    if [[ "${mode}" == "v26" ]]; then
      printf "PrivateKey: ${sample_priv}\nPassword (PublicKey): ${sample_pub}\nHash32: abc\n"
    elif [[ "${mode}" == "mid" ]]; then
      printf "PrivateKey: ${sample_priv}\nPassword: ${sample_pub}\n"
    else
      printf "Private key: ${sample_priv}\nPublic key: ${sample_pub}\n"
    fi
    ;;
esac
EOF
    command chmod +x "${XRAY_BIN}"
    generate_reality_credentials
    assert_eq "${GEN_PRIV_KEY}" "${sample_priv}" "${mode} priv"
    assert_eq "${GEN_PUB_KEY}" "${sample_pub}" "${mode} pub"
  done

  local secret_token="SUPER_SECRET_NO_COLON_PRIVATE_KEY_999888"
  cat > "${XRAY_BIN}" <<EOF
#!/usr/bin/env bash
case "\$1" in
  uuid) echo "11111111-2222-3333-4444-555555555555" ;;
  version) echo "Xray 26.11.9" ;;
  x25519) echo "${secret_token}" ;;
esac
EOF
  command chmod +x "${XRAY_BIN}"
  local err_file="${SANDBOX}/x25519.err" rc=0
  set +e; (generate_reality_credentials) 2>"${err_file}"; rc=$?; set -e
  assert_rc_nonzero "${rc}"
  assert_file_contains "${err_file}" "ERR_X25519_PARSE"
  assert_file_not_contains "${err_file}" "${secret_token}" "error output must never leak raw secret"

  validate_port "443"
  assert_cmd_fails validate_port "0443"
  assert_cmd_fails validate_port "65536"
  validate_ip "1.2.3.4"
  validate_ip "2001:db8::1"
  assert_cmd_fails validate_ip "999.999.999.999"
  assert_cmd_fails validate_ip ":"
  assert_cmd_fails validate_ip ":::"

  is_port_in_use_by_other() { [[ "$1" == "443" ]]; }
  is_port_in_use() { [[ "$1" == "443" ]]; }
  local picked
  picked="$(choose_port 2>/dev/null)"
  [[ "${picked}" =~ ^[0-9]+$ ]] && (( picked >= 20000 && picked <= 55000 )) || fail_assert "invalid fallback port: ${picked}"
  assert_no_unexpected_host_cmds
}

# Case 15: firewalld 默认区域查询失败(rc=99)/空输出/非法区域名 → 禁止回退 public，新增请求为 0，原清单不变
case_firewalld_default_zone_failure_skips_without_fallback() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  local mode_file="${SANDBOX}/zone_mode"
  ufw() { return 1; }
  systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 0; fi
    _unexpected_cmd "systemctl" "$@"
  }
  firewall-cmd() {
    local mode
    mode="$(cat "${mode_file}")"
    case "$*" in
      "--get-default-zone")
        case "${mode}" in
          rc99)    return 99 ;;
          empty)   printf ""; return 0 ;;
          invalid) printf "public bad\n"; return 0 ;;
          *)       return 99 ;;
        esac
        ;;
      *)
        # 若脚本错误回退到 public 并发起 query/add，将立刻写入 UNEXPECTED_LOG 并触发 FAIL
        _unexpected_cmd "firewall-cmd" "$@"
        ;;
    esac
  }

  MANIFEST_FIREWALLD_RULES="public:443:tcp:perm"
  local m
  for m in rc99 empty invalid; do
    echo "${m}" > "${mode_file}"
    open_firewall_port "8443"
    assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:443:tcp:perm" "manifest must stay unchanged on default-zone mode=${m}"
  done
  assert_no_unexpected_host_cmds
}

# Case 16: 卸载时 UFW & firewalld 状态查询异常(rc=99) → 保留待处理项与 CLI 并返回非零；恢复后重试仅处理剩余项并清零
case_uninstall_firewall_unknown_retains_manifest_and_cli_for_retry() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443"
  echo "[Unit]" > "${SERVICE_FILE}"
  echo "cli" > "${CLI_BIN}"
  MANIFEST_UFW_PORTS="443"
  MANIFEST_UFW_COMMENT="xray-sy-reality"
  MANIFEST_FIREWALLD_RULES="public:8443:tcp:perm,dmz:8443:tcp:runtime"
  save_manifest "1" "install"

  local ufw_log="${SANDBOX}/ufw.log" fw_log="${SANDBOX}/fw.log"
  local phase_file="${SANDBOX}/phase"
  echo "1" > "${phase_file}"

  systemctl() {
    local ph
    ph="$(cat "${phase_file}")"
    case "$1" in
      show)
        if [[ "${ph}" == "1" ]]; then
          printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"
        else
          printf "LoadState=not-found\nActiveState=inactive\nSubState=dead\n"
        fi
        return 0
        ;;
      is-active)
        if [[ "${3:-}" == "firewalld" ]]; then
          [[ "${ph}" == "1" ]] && return 99 || return 0
        fi
        return 3
        ;;
      disable|daemon-reload) return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }

  ufw() {
    local ph
    ph="$(cat "${phase_file}")"
    if [[ "${ph}" == "1" ]]; then
      if [[ "$1" == "status" ]]; then
        return 99
      fi
      _unexpected_cmd "ufw" "$@"
    fi
    if [[ "$1" == "status" && "${2:-}" == "numbered" ]]; then
      cat <<'EOF'
Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 443/tcp                    ALLOW IN    Anywhere                   # xray-sy-reality
[ 2] 22/tcp                     ALLOW IN    Anywhere                   # ssh-admin
EOF
      return 0
    elif [[ "$1" == "status" ]]; then
      printf "Status: active\n"
      return 0
    fi
    printf "ufw" >> "${ufw_log}"
    local arg; for arg in "$@"; do printf " %s" "${arg}" >> "${ufw_log}"; done
    printf "\n" >> "${ufw_log}"
    return 0
  }

  firewall-cmd() {
    local ph
    ph="$(cat "${phase_file}")"
    if [[ "${ph}" == "1" ]]; then
      _unexpected_cmd "firewall-cmd" "$@"
    fi
    case "$*" in
      *--remove-port=*)
        printf "firewall-cmd" >> "${fw_log}"
        local a; for a in "$@"; do printf " %s" "${a}" >> "${fw_log}"; done
        printf "\n" >> "${fw_log}"
        return 0
        ;;
      *) _unexpected_cmd "firewall-cmd" "$@" ;;
    esac
  }

  # 阶段 1：查询返回 99 → 保留待处理规则与 CLI，返回非零
  local rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "unknown firewall state must return non-zero"
  assert_file_missing "${XRAY_BIN}"
  assert_file_missing "${CONF_FILE}"
  assert_file_missing "${SERVICE_FILE}"
  assert_file_exists "${MANIFEST_FILE}"
  assert_file_exists "${CLI_BIN}"
  assert_file_missing "${ufw_log}"
  assert_file_missing "${fw_log}"
  load_manifest_data
  assert_eq "${MANIFEST_UFW_PORTS}" "443" "UFW port must remain in manifest"
  assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:8443:tcp:perm,dmz:8443:tcp:runtime" "firewalld rules must remain in manifest"

  # 阶段 2：恢复防火墙工具后重试卸载 → 仅撤销剩余项并最终清除 CLI 与清单
  echo "2" > "${phase_file}"
  cmd_uninstall
  assert_file_exists "${ufw_log}"
  assert_file_exists "${fw_log}"
  assert_eq "$(wc -l < "${ufw_log}" | tr -d '[:space:]')" "1" "retry must emit 1 ufw delete"
  assert_file_contains_exact "${ufw_log}" "ufw --force delete 1"
  assert_eq "$(wc -l < "${fw_log}" | tr -d '[:space:]')" "2" "retry must emit 2 firewalld removals"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=public --permanent --remove-port=8443/tcp"
  assert_file_contains_exact "${fw_log}" "firewall-cmd --zone=dmz --remove-port=8443/tcp"
  assert_file_missing "${CLI_BIN}"
  assert_file_missing "${MANIFEST_FILE}"
  assert_no_unexpected_host_cmds
}

# 辅助：生成 8 组 JSON 一致性对照样本
write_json_consistency_sample() {
  local sample="$1"
  local port="443"
  local uuid="11111111-2222-3333-4444-555555555555"
  local sid="0123456789abcdef"
  case "${sample}" in
    compact)
      printf '{"inbounds":[{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s","flow":"xtls-rprx-vision"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["%s"]}}}]}\n' \
        "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    pretty)
      cat > "${CONF_FILE}" <<EOF
{
  "inbounds": [
    {
      "tag": "vless-reality-in",
      "port": ${port},
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "flow": "xtls-rprx-vision"
          }
        ]
      },
      "streamSettings": {
        "realitySettings": {
          "serverNames": ["www.microsoft.com"],
          "shortIds": ["${sid}"]
        }
      }
    }
  ]
}
EOF
      ;;
    reordered)
      printf '{"inbounds":[{"streamSettings":{"realitySettings":{"shortIds":["%s"],"serverNames":["www.microsoft.com"]}},"settings":{"clients":[{"flow":"xtls-rprx-vision","id":"%s"}]},"port":%s,"tag":"vless-reality-in"}]}\n' \
        "${sid}" "${uuid}" "${port}" > "${CONF_FILE}"
      ;;
    multi_inbound)
      printf '{"inbounds":[{"tag":"other-in","port":80,"settings":{"clients":[{"id":"00000000-0000-0000-0000-000000000000"}]}},{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["%s"]}}}]}\n' \
        "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    wrong_sni)
      printf '{"inbounds":[{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["www.apple.com"],"shortIds":["%s"]}}}]}\n' \
        "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    empty_sni)
      printf '{"inbounds":[{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":[],"shortIds":["%s"]}}}]}\n' \
        "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    missing_sni)
      printf '{"inbounds":[{"tag":"vless-reality-in","port":%s,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"shortIds":["%s"]}}}]}\n' \
        "${port}" "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    wrong_port)
      printf '{"inbounds":[{"tag":"vless-reality-in","port":8443,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["%s"]}}}]}\n' \
        "${uuid}" "${sid}" > "${CONF_FILE}"
      ;;
    *)
      fail_assert "unknown sample: ${sample}"
      ;;
  esac
}

# Case 17: 必须具备结构化 JSON 解析器(python3/jq)、统一严格 serverNames 矩阵、命令行零凭据泄露
case_json_parser_required_strict_sni_and_zero_cmdline_secret() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  load_node_info_data

  # 本用例会隔离 PATH，包装脚本须直接指定解释器。
  local wrapper_shell=/bin/sh
  [[ -x "$wrapper_shell" ]] || wrapper_shell=/usr/bin/sh
  local orig_path="${PATH}" real_cat real_py="" real_jq=""
  # 公共键值文件检查依赖 awk，在隔离 JSON 解析器时仍保留它。
  local real_awk
  real_awk="$(type -P awk)"
  awk() { "$real_awk" "$@"; }
  real_cat="$(command -v cat)"
  real_py="$(command -v python3 2>/dev/null || true)"
  real_jq="$(command -v jq 2>/dev/null || true)"

  # 17a: 无 python3 且无 jq 时必须在停服前报错中止（不得回退文本解析）
  local no_parser_bin="${SANDBOX}/no_parser_bin"
  mkdir -p "${no_parser_bin}"
  printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_cat}" > "${no_parser_bin}/cat"
  command chmod +x "${no_parser_bin}/cat"

  local err_np="${SANDBOX}/no_parser.err" rc=0
  set +e
  ( PATH="${no_parser_bin}"; verify_info_matches_config ) 2>"${err_np}"
  rc=$?
  set -e
  assert_eq "$rc" "2" "missing python3 and jq must report missing parser"
  assert_file_contains "${err_np}" "python3.*jq" "must tell user to install python3 or jq"

  # 17b: 若存在真实 python3，执行全部 8 组样本矩阵并核验命令行零 UUID/ShortId 泄露
  local s
  if [[ -n "${real_py}" ]]; then
    local py_bin="${SANDBOX}/py_only_bin" py_argv="${SANDBOX}/py_argv.log"
    mkdir -p "${py_bin}"
    printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_cat}" > "${py_bin}/cat"
    cat > "${py_bin}/python3" <<EOF
#!$wrapper_shell
printf '%s\n' "\$*" >> "${py_argv}"
PATH="${orig_path}" exec "${real_py}" "\$@"
EOF
    command chmod +x "${py_bin}/cat" "${py_bin}/python3"

    for s in compact pretty reordered multi_inbound; do
      write_json_consistency_sample "${s}"
      rc=0
      set +e; ( PATH="${py_bin}"; verify_info_matches_config ); rc=$?; set -e
      assert_rc_zero "${rc}" "python3 branch must accept sample=${s}"
    done
    for s in wrong_sni empty_sni missing_sni wrong_port; do
      write_json_consistency_sample "${s}"
      rc=0
      set +e; ( PATH="${py_bin}"; verify_info_matches_config ); rc=$?; set -e
      assert_rc_nonzero "${rc}" "python3 branch must reject sample=${s}"
    done
    assert_file_not_contains "${py_argv}" "${INFO_NODE_UUID}" "python3 argv must not expose UUID"
    assert_file_not_contains "${py_argv}" "${INFO_NODE_SID}" "python3 argv must not expose ShortId"
  fi

  # 17c: jq 分支（若环境存在真实 jq 则跑全部 8 组样本；无真实 jq 则用 wrapper 核验命令行零凭据与 stdin 双 JSON 负载）
  local jq_bin="${SANDBOX}/jq_only_bin" jq_argv="${SANDBOX}/jq_argv.log" jq_stdin="${SANDBOX}/jq_stdin.log"
  mkdir -p "${jq_bin}"
  printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_cat}" > "${jq_bin}/cat"
  if [[ -n "${real_jq}" ]]; then
    cat > "${jq_bin}/jq" <<EOF
#!$wrapper_shell
printf '%s\n' "\$*" >> "${jq_argv}"
PATH="${orig_path}" exec "${real_jq}" "\$@"
EOF
    command chmod +x "${jq_bin}/cat" "${jq_bin}/jq"

    for s in compact pretty reordered multi_inbound; do
      write_json_consistency_sample "${s}"
      rc=0
      set +e; ( PATH="${jq_bin}"; verify_info_matches_config ); rc=$?; set -e
      assert_rc_zero "${rc}" "jq branch must accept sample=${s}"
    done
    for s in wrong_sni empty_sni missing_sni wrong_port; do
      write_json_consistency_sample "${s}"
      rc=0
      set +e; ( PATH="${jq_bin}"; verify_info_matches_config ); rc=$?; set -e
      assert_rc_nonzero "${rc}" "jq branch must reject sample=${s}"
    done
  else
    cat > "${jq_bin}/jq" <<EOF
#!$wrapper_shell
printf '%s\n' "\$*" >> "${jq_argv}"
"${real_cat}" > "${jq_stdin}"
exit 0
EOF
    command chmod +x "${jq_bin}/cat" "${jq_bin}/jq"

    write_json_consistency_sample "compact"
    rc=0
    set +e; ( PATH="${jq_bin}"; verify_info_matches_config ); rc=$?; set -e
    assert_rc_zero "${rc}" "mock jq wrapper invocation must succeed"
    assert_file_contains "${jq_stdin}" "\"uuid\":\"${INFO_NODE_UUID}\"" "jq stdin must carry expected JSON payload"
  fi
  assert_file_not_contains "${jq_argv}" "${INFO_NODE_UUID}" "jq argv must not expose UUID"
  assert_file_not_contains "${jq_argv}" "${INFO_NODE_SID}" "jq argv must not expose ShortId"
  assert_no_unexpected_host_cmds
}

# Case 18: 迁移回滚状态精准回报（原停用 vs 权限还原失败）+ 强制无清单且缺单元文件卸载的 systemd 状态查询封堵
case_migrate_rollback_reporting_and_force_uninstall_systemd_guard() {
  # 18a: 迁移前服务为停用态，切换失败回滚后必须准确报告“已恢复至原停用状态”，不得误报“已恢复运行”
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    echo "[Unit]" > "${SERVICE_FILE}"
    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() {
      [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"
    }
    systemctl() {
      case "$1" in
        show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
        is-enabled) printf "disabled\n"; return 1 ;;
        daemon-reload|disable) return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    apply_migrate_switch() { return 1; }

    local err_f="${SANDBOX}/mig_stopped.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "failed migrate must return non-zero"
    assert_file_contains "${err_f}" "已确认恢复至原停用状态" "must accurately report restored to stopped state"
    assert_file_not_contains "${err_f}" "已恢复运行" "must not misreport running when originally stopped"
    assert_no_unexpected_host_cmds
  )

  # 18b: 迁移前服务为运行态，回滚阶段 chmod 失败必须诚实报告回滚异常
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    echo "[Unit]" > "${SERVICE_FILE}"
    local rb_flag="${SANDBOX}/in_rb"
    echo "0" > "${rb_flag}"
    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() {
      [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"
    }
    systemctl() {
      case "$1" in
        show)
          if [[ "$(cat "${rb_flag}")" == "1" ]]; then
            printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"
          else
            printf "LoadState=loaded\nActiveState=active\nSubState=running\n"
          fi
          return 0
          ;;
        is-enabled) printf "enabled\n"; return 0 ;;
        stop|daemon-reload|restart|enable) return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    verify_service_and_port() { return 0; }
    apply_migrate_switch() { echo "1" > "${rb_flag}"; return 1; }
    chmod() {
      if [[ "$(cat "${rb_flag}")" == "1" ]]; then
        return 1
      fi
      return 0
    }

    local err_f="${SANDBOX}/mig_rb_fail.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "migrate with rollback failure must return non-zero"
    assert_file_contains "${err_f}" "回滚核验存在" "must honestly report rollback verification errors"
    assert_file_not_contains "${err_f}" "旧服务已恢复运行并通过" "must not claim clean recovery when chmod failed"
    assert_no_unexpected_host_cmds
  )

  # 18c: UNINSTALL_FORCE_WITHOUT_MANIFEST=1 且同时缺少清单与本地单元文件时，仍必须向 systemd 核验状态
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    echo "keep-me" > "${CONF_DIR}/custom.txt"
    rm -f -- "${MANIFEST_FILE}" "${SERVICE_FILE}"

    # 查询返回 99 → 中止且 0 删除
    systemctl() { return 99; }
    local rc=0
    set +e; ( UNINSTALL_FORCE_WITHOUT_MANIFEST=1 cmd_uninstall ) 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}" "force uninstall without manifest/unit must abort on systemctl error"
    assert_file_exists "${XRAY_BIN}"
    assert_file_exists "${CONF_FILE}"

    # 内存中仍在运行且 stop 失败 → 中止且 0 删除
    systemctl() {
      case "$1" in
        show) printf "LoadState=not-found\nActiveState=active\nSubState=running\n"; return 0 ;;
        stop) return 1 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    rc=0
    set +e; ( UNINSTALL_FORCE_WITHOUT_MANIFEST=1 cmd_uninstall ) 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}" "force uninstall must abort when in-memory service fails to stop"
    assert_file_exists "${XRAY_BIN}"
    assert_file_exists "${CONF_FILE}"

    # 确认 not-found + inactive → 安全清理已知文件、保留未知文件、且不误调 disable
    systemctl() {
      case "$1" in
        show) printf "LoadState=not-found\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
        daemon-reload) return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    UNINSTALL_FORCE_WITHOUT_MANIFEST=1 cmd_uninstall
    assert_file_missing "${XRAY_BIN}"
    assert_file_missing "${CONF_FILE}"
    assert_file_exists "${CONF_DIR}/custom.txt"
    assert_no_unexpected_host_cmds
  )
}

# Case 19: 保留真实 apply_migrate_switch 控制流，验证遵守原停用状态以及运行态回滚停服失败/查询失败保护
case_migrate_rollback_after_service_started_and_failures() {
  # 19a: 无旧单元、未运行 → 离线迁移绝不启动服务；save_node_info 失败 → 回滚撤销自启、删新单元并确认停用
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    rm -f -- "${SERVICE_FILE}"

    local state_f="${SANDBOX}/svc_state" en_f="${SANDBOX}/svc_enabled" sc_log="${SANDBOX}/sc.log"
    echo "not-found|inactive|dead" > "${state_f}"
    echo "not-found" > "${en_f}"

    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() { [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"; }
    verify_service_and_port() { return 0; }
    save_node_info() { return 1; }
    systemctl() {
      printf "systemctl %s\n" "$*" >> "${sc_log}"
      case "$1" in
        show)
          local cur; cur="$(cat "${state_f}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        is-enabled)
          local e; e="$(cat "${en_f}")"
          printf "%s\n" "${e}"
          [[ "${e}" == "enabled" ]] && return 0 || return 1
          ;;
        daemon-reload) return 0 ;;
        disable) echo "disabled" > "${en_f}"; return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    local err_f="${SANDBOX}/mig_19a.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "19a failed migrate must return non-zero"
    assert_file_not_contains "${sc_log}" "systemctl restart" "19a offline migrate must never start stopped service"
    assert_file_contains "${sc_log}" "systemctl disable xray-sy" "19a must disable newly written unit"
    assert_file_missing "${SERVICE_FILE}"
    assert_file_contains "${err_f}" "已确认恢复至原停用状态" "19a must report confirmed stopped state"
    assert_no_unexpected_host_cmds
  )

  # 19b: 有旧单元、未运行且未启用(disabled) → 离线迁移绝不启动；save_node_info 失败 → 还原旧单元、保持 disabled 并确认停用
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    printf "[Unit]\nDescription=OLD-UNIT-MARKER\n" > "${SERVICE_FILE}"

    local state_f="${SANDBOX}/svc_state" en_f="${SANDBOX}/svc_enabled" sc_log="${SANDBOX}/sc.log"
    echo "loaded|inactive|dead" > "${state_f}"
    echo "disabled" > "${en_f}"

    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() { [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"; }
    verify_service_and_port() { return 0; }
    save_node_info() { return 1; }
    systemctl() {
      printf "systemctl %s\n" "$*" >> "${sc_log}"
      case "$1" in
        show)
          local cur; cur="$(cat "${state_f}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        is-enabled)
          local e; e="$(cat "${en_f}")"
          printf "%s\n" "${e}"
          [[ "${e}" == "enabled" ]] && return 0 || return 1
          ;;
        daemon-reload) return 0 ;;
        disable) echo "disabled" > "${en_f}"; return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    local err_f="${SANDBOX}/mig_19b.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "19b failed migrate must return non-zero"
    assert_file_not_contains "${sc_log}" "systemctl restart" "19b offline migrate must never start stopped service"
    assert_file_contains "${sc_log}" "systemctl disable xray-sy" "19b must restore disabled state"
    assert_file_contains "${SERVICE_FILE}" "OLD-UNIT-MARKER" "19b old unit file must be restored"
    assert_file_contains "${err_f}" "已确认恢复至原停用状态" "19b must report confirmed stopped state"
    assert_no_unexpected_host_cmds
  )

  # 19c: 原运行态切换启动新服务后 save_node_info 失败，回滚阶段停止新服务失败 → 中止覆写配置与单元，保留排障入口与备份
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    printf "[Unit]\nDescription=OLD-UNIT-MARKER\n" > "${SERVICE_FILE}"

    local state_f="${SANDBOX}/svc_state" phase_f="${SANDBOX}/stop_phase"
    echo "loaded|active|running" > "${state_f}"
    echo "0" > "${phase_f}"

    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() { [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"; }
    verify_service_and_port() { return 0; }
    save_node_info() {
      # 标记已经进入切换尾声且修改了节点信息，确认回滚停服失败时绝不覆写文件
      echo "1" > "${phase_f}"
      printf "MODIFIED_MARKER='1'\n" > "${INFO_FILE}"
      return 1
    }
    systemctl() {
      case "$1" in
        show)
          local cur; cur="$(cat "${state_f}")"
          local l a s; IFS='|' read -r l a s <<< "${cur}"
          printf "LoadState=%s\nActiveState=%s\nSubState=%s\n" "${l}" "${a}" "${s}"
          return 0
          ;;
        is-enabled) printf "enabled\n"; return 0 ;;
        daemon-reload|enable) return 0 ;;
        restart) echo "loaded|active|running" > "${state_f}"; return 0 ;;
        stop)
          if [[ "$(cat "${phase_f}")" == "1" ]]; then
            return 1
          fi
          echo "loaded|inactive|dead" > "${state_f}"
          return 0
          ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    local err_f="${SANDBOX}/mig_19c.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "19c stop failure must return non-zero"
    assert_file_exists "${SERVICE_FILE}"
    assert_file_contains "${INFO_FILE}" "MODIFIED_MARKER" "19c must abort overwriting files before stop is confirmed"
    assert_file_contains "${err_f}" "回滚核验存在" "19c must report rollback errors"
    assert_file_not_contains "${err_f}" "已确认恢复至原停用状态" "19c must never report stopped on stop failure"
    assert_no_unexpected_host_cmds
  )

  # 19d: 回滚阶段查询 systemd 状态失败(rc=99) → 中止覆写并保留单元与备份，明确报告未恢复
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    printf "[Unit]\nDescription=OLD-UNIT-MARKER\n" > "${SERVICE_FILE}"

    local fail_show="${SANDBOX}/fail_show"
    echo "0" > "${fail_show}"

    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() { [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"; }
    verify_service_and_port() { return 0; }
    save_node_info() { echo "1" > "${fail_show}"; return 1; }
    systemctl() {
      case "$1" in
        show)
          if [[ "$(cat "${fail_show}")" == "1" ]]; then
            return 99
          fi
          printf "LoadState=loaded\nActiveState=active\nSubState=running\n"
          return 0
          ;;
        is-enabled) printf "enabled\n"; return 0 ;;
        daemon-reload|enable|stop|restart) return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    local err_f="${SANDBOX}/mig_19d.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "19d query failure must return non-zero"
    assert_file_exists "${SERVICE_FILE}"
    assert_file_contains "${err_f}" "回滚核验存在" "19d must report rollback errors"
    assert_file_not_contains "${err_f}" "已确认恢复至原停用状态" "19d must never report stopped on query error"
    assert_no_unexpected_host_cmds
  )
}

# Case 20: 重复键（端口/UUID/ShortId/SNI 同值重复、异值重复、顺序交换）在停服前被 Shell/Python/jq 一致拒绝且不泄露值
case_duplicate_kv_keys_rejected_consistently() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  local base_port="443" alt_port="8443"
  local base_uuid="11111111-2222-3333-4444-555555555555" alt_uuid="22222222-3333-4444-5555-666666666666"
  local base_sid="0123456789abcdef" alt_sid="fedcba9876543210"
  local base_sni="www.microsoft.com" alt_sni="www.apple.com"
  local pbk="aB3dE5fG7hI9jK1lM3nO5pQ7rS9tU1vW3xY5zA7bC9d"

  make_valid_config_and_info "v26.11.9" "${base_port}" "compact"
  local base_info="${SANDBOX}/base_info.env"
  cp "${INFO_FILE}" "${base_info}"
  load_node_info_data

  local wrapper_shell=/bin/sh
  [[ -x "$wrapper_shell" ]] || wrapper_shell=/usr/bin/sh
  local orig_path="${PATH}" real_cat real_py="" real_jq=""
  # 公共键值文件检查依赖 awk，在隔离 JSON 解析器时仍保留它。
  local real_awk
  real_awk="$(type -P awk)"
  awk() { "$real_awk" "$@"; }
  real_cat="$(command -v cat)"
  real_py="$(command -v python3 2>/dev/null || true)"
  real_jq="$(command -v jq 2>/dev/null || true)"

  local py_bin="${SANDBOX}/dup_py_bin" jq_bin="${SANDBOX}/dup_jq_bin"
  if [[ -n "${real_py}" ]]; then
    mkdir -p "${py_bin}"
    printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_cat}" > "${py_bin}/cat"
    printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_py}" > "${py_bin}/python3"
    command chmod +x "${py_bin}/cat" "${py_bin}/python3"
    ( PATH="${py_bin}"; verify_info_matches_config ) || fail_assert "python3 baseline must pass before duplicate checks"
  fi
  if [[ -n "${real_jq}" ]]; then
    mkdir -p "${jq_bin}"
    printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_cat}" > "${jq_bin}/cat"
    printf '#!%s\nPATH="%s" exec "%s" "$@"\n' "$wrapper_shell" "${orig_path}" "${real_jq}" > "${jq_bin}/jq"
    command chmod +x "${jq_bin}/cat" "${jq_bin}/jq"
    ( PATH="${jq_bin}"; verify_info_matches_config ) || fail_assert "jq baseline must pass before duplicate checks"
  fi

  local key base_val alt_val variant err_f rc
  local -a key_specs=(
    "NODE_PORT:${base_port}:${alt_port}"
    "NODE_UUID:${base_uuid}:${alt_uuid}"
    "NODE_SID:${base_sid}:${alt_sid}"
    "NODE_SNI:${base_sni}:${alt_sni}"
  )

  local spec
  for spec in "${key_specs[@]}"; do
    IFS=':' read -r key base_val alt_val <<< "${spec}"
    for variant in same_dup diff_first diff_swapped; do
      case "${variant}" in
        same_dup)
          cp "${base_info}" "${INFO_FILE}"
          printf "%s='%s'\n" "${key}" "${base_val}" >> "${INFO_FILE}"
          ;;
        diff_first)
          cp "${base_info}" "${INFO_FILE}"
          printf "%s='%s'\n" "${key}" "${alt_val}" >> "${INFO_FILE}"
          ;;
        diff_swapped)
          {
            printf "%s='%s'\n" "${key}" "${alt_val}"
            cat "${base_info}"
          } > "${INFO_FILE}"
          ;;
      esac

      err_f="${SANDBOX}/dup_${key}_${variant}.err"
      rc=0
      set +e; (load_node_info_data) 2>"${err_f}"; rc=$?; set -e
      assert_rc_nonzero "${rc}" "load_node_info_data must reject ${key}/${variant}"
      assert_file_contains "${err_f}" "${key}" "error message must name duplicate key ${key}"
      assert_file_not_contains "${err_f}" "${base_uuid}" "error message must not leak UUID"
      assert_file_not_contains "${err_f}" "${alt_uuid}" "error message must not leak alt UUID"
      assert_file_not_contains "${err_f}" "${base_sid}" "error message must not leak ShortId"
      assert_file_not_contains "${err_f}" "${alt_sid}" "error message must not leak alt ShortId"

      # 即使内存中保持有效变量，直接调用 verify_info_matches_config 也必须在完全隔离的 python3 与 jq 路径一致拒绝
      if [[ -n "${real_py}" ]]; then
        rc=0
        set +e; ( PATH="${py_bin}"; verify_info_matches_config ) 2>"$err_f"; rc=$?; set -e
        assert_rc_nonzero "${rc}" "python3 path must reject duplicate ${key}/${variant}"
        assert_file_contains "$err_f" "$key" "duplicate should fail in key validation (python3)"
      fi
      if [[ -n "${real_jq}" ]]; then
        rc=0
        set +e; ( PATH="${jq_bin}"; verify_info_matches_config ) 2>"$err_f"; rc=$?; set -e
        assert_rc_nonzero "${rc}" "jq path must reject duplicate ${key}/${variant}"
        assert_file_contains "$err_f" "$key" "duplicate should fail in key validation (jq)"
      fi
    done
  done

  # 复现复审报告场景：配置端口为 8443，信息文件先 443 后 8443 → cmd_update 必须在停服前直接中止（0 次 systemctl 调用）
  printf '{"inbounds":[{"tag":"vless-reality-in","port":8443,"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["%s"],"shortIds":["%s"]}}}]}\n' \
    "${base_uuid}" "${base_sni}" "${base_sid}" > "${CONF_FILE}"
  cp "${base_info}" "${INFO_FILE}"
  printf "NODE_PORT='8443'\n" >> "${INFO_FILE}"
  rc=0
  set +e; (cmd_update) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "cmd_update must abort before stop on duplicate NODE_PORT"
  assert_no_unexpected_host_cmds
}

# Case 21: 卸载中断记录 INSTALL_MODE='uninstall'，无参数主入口进入只读首页（绝不重装、绝不泄露凭据）
case_uninstall_interrupted_blocks_default_reinstall_and_hides_creds() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  echo "[Unit]" > "${SERVICE_FILE}"
  echo "cli" > "${CLI_BIN}"
  MANIFEST_FIREWALLD_RULES="public:443:tcp:perm"
  save_manifest "1" "install"

  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      is-active) [[ "${3:-}" == "firewalld" ]] && return 99 || return 3 ;;
      disable|daemon-reload) return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }

  local rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "interrupted uninstall must return non-zero"
  load_manifest_data
  assert_eq "${MANIFEST_INSTALL_MODE}" "uninstall" "manifest must record uninstall mode"
  assert_eq "${MANIFEST_COMPLETE}" "0" "manifest must record incomplete uninstall"

  # 若无参数 main 错进安装，以下桩将触发 UNEXPECTED_LOG 立刻 FAIL
  install_dependencies() { _unexpected_cmd "install_dependencies" "$@"; }
  download_and_stage_xray() { _unexpected_cmd "download_and_stage_xray" "$@"; }
  generate_reality_credentials() { _unexpected_cmd "generate_reality_credentials" "$@"; }

  local home_out="${SANDBOX}/home.out"
  main >"${home_out}" 2>&1
  assert_file_contains "${home_out}" "上次卸载尚未完成" "default entry after interrupted uninstall must show readonly home"
  assert_file_not_contains "${home_out}" "vless://" "home must never print vless:// link"
  assert_file_not_contains "${home_out}" "11111111-2222-3333-4444-555555555555" "home must never expose UUID"

  # 显式调用 cmd_install 也必须拒绝安装
  rc=0
  set +e; (cmd_install) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "cmd_install must block after interrupted uninstall"

  # 完整安装状态下再次调用 main 或 cmd_install，也不得输出完整连接凭据
  make_valid_config_and_info "v26.11.9" "443" "compact"
  MANIFEST_FIREWALLD_RULES=""
  save_manifest "1" "install"
  local repeat_out="${SANDBOX}/repeat.out"
  main >"${repeat_out}" 2>&1
  assert_file_not_contains "${repeat_out}" "vless://" "repeat default entry must hide credentials"
  assert_file_not_contains "${repeat_out}" "11111111-2222-3333-4444-555555555555" "repeat default entry must hide UUID"
  assert_no_unexpected_host_cmds
}

# Case 22: status 明确退出码（0=正常 / 1=停用异常 / 2=未知）且停用时 url/info 绝不误报运行正常
case_status_exit_codes_and_no_false_running_on_stopped_service() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"

  # 22a: 服务已停止 → status 返回 1 且不含 vless://；url 显式输出链接但诚实标注已停止
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  local st_stop="${SANDBOX}/st_stop.out" rc=0
  set +e; cmd_status >"${st_stop}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "1" "stopped service must return exit code 1"
  assert_file_contains "${st_stop}" "服务当前已停止"
  assert_file_not_contains "${st_stop}" "vless://"

  local url_stop="${SANDBOX}/url_stop.out"
  cmd_show_url >"${url_stop}" 2>&1
  assert_file_contains "${url_stop}" "vless://"
  assert_file_contains "${url_stop}" "服务当前已停止"
  assert_file_not_contains "${url_stop}" "已启动并运行正常"

  # 22b: 查询异常 → status 返回 2（未知）
  systemctl() { return 99; }
  local st_unk="${SANDBOX}/st_unk.out"
  rc=0
  set +e; cmd_status >"${st_unk}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "2" "query error must return exit code 2"
  assert_file_contains "${st_unk}" "无法判断服务状态"

  # 22c: 服务运行且端口归属正常 → status 返回 0 且不含凭据
  systemctl() {
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=active\nSubState=running\n"; return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  is_port_owned_by_service() { [[ "$1" == "443" ]]; }
  local st_ok="${SANDBOX}/st_ok.out"
  rc=0
  set +e; cmd_status >"${st_ok}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "0" "healthy running service must return exit code 0"
  assert_file_not_contains "${st_ok}" "vless://"
  assert_no_unexpected_host_cmds
}

# Case 23: 升级遵守原停用状态、升级回滚停服失败中止覆盖、迁移拒绝不支持的特殊启用态
case_upgrade_respects_stopped_state_and_rollback_stop_guard() {
  # 23a: 原本停用态执行 cmd_update → 离线更新二进制，0 次 systemctl restart
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    local sc_log="${SANDBOX}/up_stop.log"
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.12.0"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\necho "Xray v26.12.0"\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    systemctl() {
      printf "systemctl %s\n" "$*" >> "${sc_log}"
      case "$1" in
        show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    cmd_update
    assert_file_contains "${XRAY_BIN}" "v26.12.0"
    assert_file_not_contains "${sc_log}" "systemctl restart" "offline update must not start stopped service"
    assert_no_unexpected_host_cmds
  )

  # 23b: 升级回滚时停服失败 → 必须保留备份、中止覆盖 XRAY_BIN 并返回非零
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    local bak="${BACKUP_ROOT}/fake-bak"
    mkdir -p "${bak}"
    printf '#!/usr/bin/env bash\necho "OLD_BAK"\n' > "${bak}/xray"
    printf '#!/usr/bin/env bash\necho "NEW_RUNNING"\n' > "${XRAY_BIN}"
    systemctl() {
      case "$1" in
        show) printf "LoadState=loaded\nActiveState=active\nSubState=running\n"; return 0 ;;
        stop) return 1 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    local rc=0
    set +e; restore_upgrade_backup "v26.11.9" "${bak}" "1" 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}" "rollback must fail when stop fails"
    assert_file_contains "${XRAY_BIN}" "NEW_RUNNING" "must not overwrite binary when stop failed"
    assert_no_unexpected_host_cmds
  )

  # 23c: 迁移前检测到不支持的特殊启用态（enabled-runtime）→ 停服前中止
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "pretty"
    echo "[Unit]" > "${SERVICE_FILE}"
    install_dependencies() { return 0; }
    ensure_service_user() { return 0; }
    detect_arch() { echo "64"; }
    resolve_target_xray_version() { echo "v26.11.9"; }
    download_and_stage_xray() {
      mkdir -p "$3/extract"
      printf '#!/usr/bin/env bash\nexit 0\n' > "$3/extract/xray"
      command chmod +x "$3/extract/xray"
    }
    stat() { [[ "${2:-}" == "%u:%g" ]] && echo "0:0" || echo "750"; }
    systemctl() {
      case "$1" in
        show) printf "LoadState=loaded\nActiveState=active\nSubState=running\n"; return 0 ;;
        is-enabled) printf "enabled-runtime\n"; return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }
    local err_f="${SANDBOX}/mig_rt.err" rc=0
    set +e; ( trap cleanup EXIT; cmd_migrate ) 2>"${err_f}"; rc=$?; set -e
    assert_rc_nonzero "${rc}" "unsupported enabled-runtime state must abort migrate before stop"
    assert_file_contains "${err_f}" "enabled-runtime"
    assert_no_unexpected_host_cmds
  )
}

# Case 24: 安装阶段防火墙查询失败不误报“未开启” + 卸载时 firewalld 停用保留 perm 规则且清除 runtime
case_firewall_query_error_install_and_inactive_perm_rule_retained() {
  # 24a: 安装阶段 UFW 与 firewalld 查询均返回 99 → 输出“检查失败”，绝不输出“未开启”或“未启用”
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    ufw() { return 99; }
    systemctl() {
      if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 99; fi
      _unexpected_cmd "systemctl" "$@"
    }
    local fw_err="${SANDBOX}/fw_open.err"
    open_firewall_port "443" 2>"${fw_err}"
    assert_file_contains "${fw_err}" "检查失败" "must report firewall check failure"
    assert_file_not_contains "${fw_err}" "无需本地放行" "must never claim no firewall rule needed on query error"
    assert_no_unexpected_host_cmds
  )

  # 24b: 卸载时 firewalld 明确停用（rc=3）→ 清理 runtime，保留 perm 在 uninstall 清单中与 CLI，返回非零
  (
    setup_sandbox
    trap 'rm -rf -- "${SANDBOX}"' EXIT
    make_valid_config_and_info "v26.11.9" "443" "compact"
    echo "[Unit]" > "${SERVICE_FILE}"
    echo "cli" > "${CLI_BIN}"
    MANIFEST_FIREWALLD_RULES="public:443:tcp:perm,public:443:tcp:runtime"
    save_manifest "1" "install"

    systemctl() {
      case "$1" in
        show) printf "LoadState=loaded\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
        is-active) [[ "${3:-}" == "firewalld" ]] && return 3 || return 3 ;;
        disable|daemon-reload) return 0 ;;
        *) _unexpected_cmd "systemctl" "$@" ;;
      esac
    }

    local rc=0
    set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
    assert_rc_nonzero "${rc}" "inactive firewalld with perm rule must retain manifest and return non-zero"
    assert_file_exists "${MANIFEST_FILE}"
    assert_file_exists "${CLI_BIN}"
    load_manifest_data
    assert_eq "${MANIFEST_INSTALL_MODE}" "uninstall"
    assert_eq "${MANIFEST_FIREWALLD_RULES}" "public:443:tcp:perm" "only perm rule should remain; runtime cleared"
    assert_no_unexpected_host_cmds
  )
}

# Case 25: 卸载进度首次写入清单失败 → 0 次 stop/disable/删除，原运行和自启状态保持不变
case_uninstall_manifest_write_fail_before_stop_or_disable() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  echo "[Unit]" > "${SERVICE_FILE}"
  echo "cli" > "${CLI_BIN}"
  command chmod +x "${CLI_BIN}"
  save_manifest "1" "install"

  local sc_log="${SANDBOX}/sc.log"
  systemctl() {
    printf "systemctl %s\n" "$*" >> "${sc_log}"
    case "$1" in
      show) printf "LoadState=loaded\nActiveState=active\nSubState=running\n"; return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }
  save_manifest() { return 1; }

  local rc=0
  set +e; (cmd_uninstall) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "manifest write failure must abort uninstall"
  assert_file_not_contains "${sc_log}" "systemctl stop" "must not stop service if manifest write failed"
  assert_file_not_contains "${sc_log}" "systemctl disable" "must not disable service if manifest write failed"
  assert_file_exists "${SERVICE_FILE}"
  assert_file_exists "${XRAY_BIN}"
  assert_file_exists "${CONF_FILE}"
  assert_file_exists "${CLI_BIN}"
  load_manifest_data
  assert_eq "${MANIFEST_INSTALL_MODE}" "install" "disk manifest must remain install"
  assert_eq "${MANIFEST_COMPLETE}" "1" "disk manifest must remain complete=1"
  assert_no_unexpected_host_cmds
}

# Case 26: 保留配置且存在 uninstall/0 清单时，restart / update / migrate / install 全部在副作用前拒绝
case_incomplete_uninstall_blocks_all_write_commands() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  echo "[Unit]" > "${SERVICE_FILE}"
  echo "cli" > "${CLI_BIN}"
  command chmod +x "${CLI_BIN}"
  MANIFEST_FIREWALLD_RULES="public:443:tcp:perm"
  save_manifest "0" "uninstall"

  # 若任一写命令越过门禁执行副作用，立刻记录到 UNEXPECTED_LOG 并 FAIL
  install_dependencies() { _unexpected_cmd "install_dependencies" "$@"; }
  download_and_stage_xray() { _unexpected_cmd "download_and_stage_xray" "$@"; }

  local rc=0
  set +e; (cmd_restart) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "restart must be blocked during incomplete uninstall"

  rc=0
  set +e; (cmd_update) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "update must be blocked during incomplete uninstall"

  rc=0
  set +e; (cmd_migrate) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "migrate must be blocked during incomplete uninstall"

  rc=0
  set +e; (cmd_install) 2>/dev/null; rc=$?; set -e
  assert_rc_nonzero "${rc}" "install must be blocked during incomplete uninstall"

  assert_no_unexpected_host_cmds
}

# Case 27: 配置与节点信息已删且仅剩永久防火墙规则待处理 → 首页和状态页均给出一致建议且绝不推荐重启
case_incomplete_uninstall_home_and_status_consistent_no_restart() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  mkdir -p "${CONF_DIR}"
  printf '#!/bin/sh\nexit 0\n' > "${CLI_BIN}"
  command chmod +x "${CLI_BIN}"
  MANIFEST_FIREWALLD_RULES="public:443:tcp:perm"
  save_manifest "0" "uninstall"

  systemctl() {
    case "$1" in
      show) printf "LoadState=not-found\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }

  local home_out="${SANDBOX}/home27.out" st_out="${SANDBOX}/st27.out" rc=0
  cmd_home >"${home_out}" 2>&1
  assert_file_contains "${home_out}" "上次卸载尚未完成"
  assert_file_contains "${home_out}" "服务和连接资料已移除，无需重启"
  assert_file_contains "${home_out}" "sy-node uninstall"
  assert_file_not_contains "${home_out}" "sy-node restart" "home must not suggest restart during incomplete uninstall"
  assert_file_not_contains "${home_out}" "sy-node update" "home must not suggest update during incomplete uninstall"
  assert_file_not_contains "${home_out}" "sy-node url" "home must not suggest url when info deleted"

  set +e; cmd_status >"${st_out}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "1" "incomplete uninstall status should return 1"
  assert_file_contains "${st_out}" "上次卸载尚未完成"
  assert_file_contains "${st_out}" "服务和连接资料已移除，无需重启"
  assert_file_contains "${st_out}" "sy-node uninstall"
  assert_file_not_contains "${st_out}" "节点已配置" "status must not claim node configured"
  assert_file_not_contains "${st_out}" "sy-node restart" "status must not suggest restart"
  assert_no_unexpected_host_cmds
}

# Case 28: 服务为 active 时，区分主进程持有(0)、确认未监听(1)、查询 MainPID 失败(2) 与 ss 失败(2)
case_status_distinguishes_unverified_query_error_from_confirmed_down() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  make_valid_config_and_info "v26.11.9" "443" "compact"
  local mode_f="${SANDBOX}/probe_mode"

  systemctl() {
    local m; m="$(cat "${mode_f}")"
    if [[ "$1" == "show" && "${2:-}" == "-p" && "${3:-}" == "MainPID" ]]; then
      if [[ "${m}" == "pid_fail" ]]; then
        return 1
      fi
      printf "12345\n"
      return 0
    elif [[ "$1" == "show" ]]; then
      printf "LoadState=loaded\nActiveState=active\nSubState=running\n"
      return 0
    fi
    _unexpected_cmd "systemctl" "$@"
  }

  ss() {
    local m; m="$(cat "${mode_f}")"
    case "${m}" in
      ok)
        printf 'LISTEN 0 4096 *:443 *:* users:(("xray",pid=12345,fd=3))\n'
        return 0
        ;;
      not_listening)
        printf 'LISTEN 0 4096 *:22 *:* users:(("sshd",pid=999,fd=3))\n'
        return 0
        ;;
      ss_fail)
        return 1
        ;;
      *)
        _unexpected_cmd "ss" "$@"
        ;;
    esac
  }

  local rc=0 out_f="${SANDBOX}/st28.out"

  echo "ok" > "${mode_f}"
  set +e; cmd_status >"${out_f}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "0" "port owned by main pid must return 0"

  echo "not_listening" > "${mode_f}"
  set +e; cmd_status >"${out_f}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "1" "confirmed not listening must return 1"

  echo "pid_fail" > "${mode_f}"
  set +e; cmd_status >"${out_f}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "2" "MainPID query failure must return 2"
  assert_file_not_contains "${out_f}" "sy-node restart" "unknown status must not suggest restart"

  echo "ss_fail" > "${mode_f}"
  set +e; cmd_status >"${out_f}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "2" "ss query failure must return 2"
  assert_file_not_contains "${out_f}" "sy-node restart" "ss failure must not suggest restart"
  assert_no_unexpected_host_cmds
}

# Case 29: 历史清单登记 UFW 443 但真实 UFW 中已无该规则 → 报告差异告警且绝不静默重新开放
case_ufw_manifest_drift_reports_diff_without_silent_reopen() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  MANIFEST_UFW_PORTS="443"
  MANIFEST_UFW_COMMENT="xray-sy-reality"
  local ufw_mut="${SANDBOX}/ufw_mut.log"

  systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 3; fi
    _unexpected_cmd "systemctl" "$@"
  }
  ufw() {
    if [[ "$1" == "status" ]]; then
      printf "Status: active\n\nTo                         Action      From\n--                         ------      ----\n22/tcp                     ALLOW       Anywhere\n"
      return 0
    fi
    printf "ufw %s\n" "$*" >> "${ufw_mut}"
    _unexpected_cmd "ufw" "$@"
  }

  local err_f="${SANDBOX}/ufw29.err"
  open_firewall_port "443" 2>"${err_f}"
  assert_file_missing "${ufw_mut}"
  assert_file_contains "${err_f}" "差异告警" "must report drift between manifest and real UFW rules"
  assert_file_not_contains "${err_f}" "防火墙已确认" "must not report confirmed when rule is actually missing"
  assert_no_unexpected_host_cmds
}

# Case 30: 首装中断且 CLI 管理工具尚未安装 → 首页与状态页均给出当前可执行脚本命令而非不存在的 sy-node
case_first_install_interrupted_without_cli_gives_executable_hint() {
  setup_sandbox
  trap 'rm -rf -- "${SANDBOX}"' EXIT

  mkdir -p "${CONF_DIR}"
  rm -f -- "${CLI_BIN}"
  save_manifest "0" "install"

  systemctl() {
    case "$1" in
      show) printf "LoadState=not-found\nActiveState=inactive\nSubState=dead\n"; return 0 ;;
      *) _unexpected_cmd "systemctl" "$@" ;;
    esac
  }

  local home_out="${SANDBOX}/home30.out" st_out="${SANDBOX}/st30.out" rc=0
  cmd_home >"${home_out}" 2>&1
  assert_file_contains "${home_out}" "上次安装尚未完成"
  assert_file_contains "${home_out}" "bash .*install\.sh.* status"
  assert_file_not_contains "${home_out}" "sy-node status" "must not recommend uninstalled sy-node"

  set +e; cmd_status >"${st_out}" 2>&1; rc=$?; set -e
  assert_eq "${rc}" "1" "incomplete install status must return 1"
  assert_file_contains "${st_out}" "上次安装尚未完成"
  assert_file_contains "${st_out}" "bash .*install\.sh"
  assert_file_not_contains "${st_out}" "sy-node " "must not recommend uninstalled sy-node"
  assert_no_unexpected_host_cmds
}

# 31–36 为额外回归场景，只在 setup_sandbox 内执行。
case_restart_invalid_config_preflight() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  make_valid_config_and_info v26.11.9 443 compact
  save_manifest 1 install
  printf '{\n' > "$CONF_FILE"
  # 假核心模拟配置语法检查失败。禁止接触真实 systemd。
  printf '#!/bin/sh\nexit 1\n' > "$XRAY_BIN"
  command chmod +x "$XRAY_BIN"
  systemctl() {
    case "$1" in
      show) printf 'LoadState=loaded\nActiveState=active\nSubState=running\n' ;;
      restart) echo restart > "$SANDBOX/restarted"; return 1 ;;
      *) _unexpected_cmd systemctl "$@" ;;
    esac
  }
  local rc=0
  set +e; (cmd_restart) >"$SANDBOX/result" 2>&1; rc=$?; set -e
  assert_rc_nonzero "$rc"
  assert_no_unexpected_host_cmds
  [[ ! -f "$SANDBOX/restarted" ]] || fail_assert "无效 JSON 已触发 restart"
}

case_unreadable_uninstall_state_blocks_restart() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  make_valid_config_and_info v26.11.9 443 compact
  save_manifest 0 uninstall
  printf "INSTALL_MODE='uninstall'\n" >> "$MANIFEST_FILE"
  systemctl() {
    case "$1" in
      restart) echo restart > "$SANDBOX/restarted" ;;
      show) printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\n' ;;
      *) _unexpected_cmd systemctl "$@" ;;
    esac
  }
  verify_service_and_port() { return 0; }
  local rc=0
  set +e; (cmd_restart) >"$SANDBOX/result" 2>&1; rc=$?; set -e
  assert_no_unexpected_host_cmds
  [[ ! -f "$SANDBOX/restarted" ]] || fail_assert "清单重复字段已报错，仍触发 restart (rc=$rc)"
  assert_rc_nonzero "$rc"
}

case_enabled_unit_preserves_dependencies() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  make_valid_config_and_info v26.11.9 443 compact
  echo '[Unit]' > "$SERVICE_FILE"
  printf '#!/bin/sh\nexit 0\n' > "$CLI_BIN"
  command chmod +x "$CLI_BIN"
  save_manifest 1 install
  systemctl() {
    case "$1" in
      show) printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\n' ;;
      disable) return 1 ;;
      is-enabled) echo enabled ;;
      daemon-reload) return 0 ;;
      *) _unexpected_cmd systemctl "$@" ;;
    esac
  }
  local rc=0
  set +e; (cmd_uninstall) >"$SANDBOX/result" 2>&1; rc=$?; set -e
  assert_rc_nonzero "$rc"
  assert_no_unexpected_host_cmds
  assert_file_exists "$SERVICE_FILE"
  assert_file_exists "$CLI_BIN"
  assert_file_exists "$MANIFEST_FILE"
  [[ -f "$XRAY_BIN" && -f "$CONF_FILE" && -f "$INFO_FILE" ]] || fail_assert "单元仍 enabled，但核心或配置被移除"
}

case_port_probe_error_refuses_selection() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  ss() { return 99; }
  local rc=0 selected=""
  set +e; selected="$(NODE_PORT=443 choose_port 2>"$SANDBOX/err")"; rc=$?; set -e
  assert_no_unexpected_host_cmds
  assert_rc_nonzero "$rc" "ss 查询失败，仍选中了端口 $selected"
  assert_eq "$selected" "" "查询失败时不能输出可用端口"
}

case_ufw_restricted_rule_not_matching_owner() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  MANIFEST_UFW_PORTS=443
  MANIFEST_UFW_COMMENT=xray-sy-reality
  systemctl() {
    if [[ "$1" == is-active && "$3" == firewalld ]]; then return 3; fi
    _unexpected_cmd systemctl "$@"
  }
  ufw() {
    if [[ "$1" == status ]]; then
      printf 'Status: active\n\n'
      if [[ "$#" -gt 1 && "$2" == numbered ]]; then
        printf '[ 1] 443/tcp   ALLOW IN    192.0.2.5  # admin-only\n'
      else
        printf '443/tcp    ALLOW     192.0.2.5  # admin-only\n'
      fi
      return 0
    fi
    _unexpected_cmd ufw "$@"
  }
  open_firewall_port 443 2>"$SANDBOX/fw"
  assert_no_unexpected_host_cmds
  assert_file_not_contains "$SANDBOX/fw" "防火墙已确认" "不应把限来源的其他规则识别为自身规则"
  assert_file_contains "$SANDBOX/fw" "差异|无法确认|检查失败|受限" "应明确说明规则范围或归属不一致"
}

case_retry_install_hint_without_cli() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  mkdir -p "$CONF_DIR"
  save_manifest 0 install
  systemctl() {
    if [[ "$1" == show ]]; then printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\n'; return 0; fi
    _unexpected_cmd systemctl "$@"
  }
  local rc=0
  set +e; (main install) >"$SANDBOX/retry" 2>&1; rc=$?; set -e
  assert_rc_nonzero "$rc"
  assert_no_unexpected_host_cmds
  assert_file_not_contains "$SANDBOX/retry" 'sy-node status' "尚无 CLI，重试不应推荐不存在的 sy-node"
  assert_file_contains "$SANDBOX/retry" 'bash .*install\.sh.* status' "显式安装中断应给出可以使用的脚本命令"
}

case_restart_info_config_mismatch_preflight() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT
  make_valid_config_and_info v26.11.9 443 compact
  save_manifest 1 install
  sed 's/"port":443/"port":8443/' "$CONF_FILE" > "${CONF_FILE}.tmp"
  mv -f "${CONF_FILE}.tmp" "$CONF_FILE"
  printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
  command chmod +x "$XRAY_BIN"
  systemctl() {
    case "$1" in
      show) printf 'LoadState=loaded\nActiveState=active\nSubState=running\n' ;;
      restart) echo restart > "$SANDBOX/restarted" ;;
      *) _unexpected_cmd systemctl "$@" ;;
    esac
  }
  local rc=0
  set +e; (cmd_restart) >"$SANDBOX/result" 2>&1; rc=$?; set -e
  assert_rc_nonzero "$rc"
  assert_no_unexpected_host_cmds
  [[ ! -f "$SANDBOX/restarted" ]] || fail_assert "节点信息与配置不一致时仍触发 restart"
}

# Case 38: 服务尚未安装/运行(MainPID=0)且 443 被其他程序占用 → 拒绝 NODE_PORT=443 并能自动切高位空闲端口
case_choose_port_fallback_when_service_not_running_mainpid_zero() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT

  systemctl() {
    if [[ "$1" == "show" && "${2:-}" == "-p" && "${3:-}" == "MainPID" ]]; then
      printf '0\n'
      return 0
    fi
    _unexpected_cmd systemctl "$@"
  }
  ss() {
    printf 'LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=777,fd=6))\n'
    return 0
  }

  local rc=0 err_f="${SANDBOX}/p38.err" picked=""
  set +e; picked="$(NODE_PORT=443 choose_port 2>"${err_f}")"; rc=$?; set -e
  assert_rc_nonzero "${rc}" "occupied NODE_PORT=443 must fail"
  assert_eq "${picked}" "" "must not output occupied port"
  assert_file_contains "${err_f}" "已被其他程序占用" "must report port occupied, not ss failure"
  assert_file_not_contains "${err_f}" "ss 查询失败" "MainPID=0 must not be misclassified as ss error"

  picked="$(choose_port 2>/dev/null)"
  [[ "${picked}" =~ ^[0-9]+$ ]] && (( picked >= 20000 && picked <= 55000 )) || fail_assert "expected fallback high port, got: ${picked}"
  assert_no_unexpected_host_cmds
}

# Case 39: 历史清单登记 443+项目注释，但真实 UFW 仅剩管理员 Anywhere 规则 → 报告归属差异告警，不报项目规则已确认
case_ufw_manifest_drift_admin_anywhere_not_owned() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT

  MANIFEST_UFW_PORTS="443"
  MANIFEST_UFW_COMMENT="xray-sy-reality"
  systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 3; fi
    _unexpected_cmd systemctl "$@"
  }
  ufw() {
    if [[ "$1" == "status" && "${2:-}" == "numbered" ]]; then
      printf 'Status: active\n\n[ 1] 443/tcp                    ALLOW IN    Anywhere                   # admin-public\n'
      return 0
    elif [[ "$1" == "status" ]]; then
      printf 'Status: active\n\n443/tcp                    ALLOW       Anywhere                   # admin-public\n'
      return 0
    fi
    _unexpected_cmd ufw "$@"
  }

  local fw_err="${SANDBOX}/fw39.err"
  open_firewall_port "443" 2>"${fw_err}"
  assert_file_not_contains "${fw_err}" "防火墙已确认" "must not confirm ownership when comment differs"
  assert_file_contains "${fw_err}" "差异告警" "must warn about ownership drift"
  assert_no_unexpected_host_cmds
}

# Case 40: UFW 拒绝/出站/来源受限规则的注释含 ALLOW IN Anywhere 时，不得误判为已向公网放行
case_ufw_comment_with_allow_keywords_not_misread() {
  setup_sandbox
  trap 'rm -rf -- "$SANDBOX"' EXIT

  local ufw_log="${SANDBOX}/ufw40.log"
  : > "${ufw_log}"
  systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "firewalld" ]]; then return 3; fi
    _unexpected_cmd systemctl "$@"
  }

  # 场景 A：仅存在 DENY / REJECT / ALLOW OUT 规则，且注释均包含 "ALLOW IN Anywhere"
  ufw() {
    if [[ "$1" == "status" ]]; then
      printf 'Status: active\n\n'
      printf '443/tcp                    DENY        Anywhere                   # temp disable ALLOW IN Anywhere\n'
      printf '443/tcp                    REJECT IN   Anywhere                   # ALLOW Anywhere\n'
      printf '443/tcp                    ALLOW OUT   Anywhere                   # ALLOW IN Anywhere\n'
      return 0
    elif [[ "$1" == "allow" ]]; then
      printf '%s\n' "$*" >> "${ufw_log}"
      return 0
    fi
    _unexpected_cmd ufw "$@"
  }

  local rc=0
  set +e; ufw_rule_exists "443"; rc=$?; set -e
  assert_eq "${rc}" "1" "DENY/REJECT/ALLOW OUT rules with ALLOW IN Anywhere comments must return 1"

  local fw_err="${SANDBOX}/fw40.err"
  open_firewall_port "443" 2>"${fw_err}"
  assert_file_contains "${ufw_log}" "^allow 443/tcp comment xray-sy-reality$" "open_firewall_port must actually add allow rule instead of trusting DENY comment"
  assert_eq "${MANIFEST_UFW_PORTS}" "443" "opened port must be recorded in manifest"

  # 场景 B：来源受限的 ALLOW 规则，其注释包含 "ALLOW IN Anywhere" → 仍须判为来源受限 (rc=2)
  ufw() {
    if [[ "$1" == "status" ]]; then
      printf 'Status: active\n\n'
      printf '443/tcp                    ALLOW IN    10.0.0.0/8                 # ALLOW IN Anywhere\n'
      return 0
    fi
    _unexpected_cmd ufw "$@"
  }
  rc=0
  set +e; ufw_rule_exists "443"; rc=$?; set -e
  assert_eq "${rc}" "2" "source-restricted ALLOW rule with Anywhere in comment must still return 2"
  assert_no_unexpected_host_cmds
}

if [[ "${1:-}" == "--run-single" ]]; then
  shift
  "$1"
  exit 0
fi

run_strict_case "0. [元自测] 严格子进程与否定断言绝不漏报失败" case_meta_strict_assertions
run_strict_case "1. bash -n 语法检查" case_syntax
run_strict_case "2. 正常卸载保留未知文件与二次卸载幂等" case_normal_uninstall_and_preserve_unknown
run_strict_case "3. UFW 四行精确匹配矩阵（仅删编号 1，不误删 8443 与相似注释）" case_ufw_exact_matrix_no_substring_misdelete
run_strict_case "4. firewalld 同区双端口不同侧归属（仅撤销己方新增 2 项）" case_firewalld_same_zone_independent_scopes
run_strict_case "5. firewalld 跨区域（public/dmz）独立记录与撤销" case_firewalld_cross_zone_isolation
run_strict_case "6. firewalld 单侧添加失败后重试补齐与登记" case_firewalld_partial_failure_then_retry
run_strict_case "7. 卸载 systemd 状态机（查询错/转换中/停服失败均 0 删除）" case_uninstall_systemd_state_machine_guards
run_strict_case "8. 卸载先删用户后他项失败仍可靠落盘剩余清单" case_uninstall_saves_remaining_manifest_after_user_deleted
run_strict_case "9. 兼容 v1.1.0 旧清单默认保留无归属证明的 UFW/firewalld/BBR" case_v110_manifest_preserves_unproven_resources
run_strict_case "10. 空白无关 JSON 一致性校验（紧凑/缩进通过、篡改拒绝）" case_json_consistency_whitespace_agnostic
run_strict_case "11. 节点信息完整性与完整 SHARE_URL 精确校验" case_node_info_strict_and_full_url_validation
run_strict_case "12. 升级写入失败、验证失败与回滚失败持久化备份保护" case_upgrade_rollback_and_persistent_backup
run_strict_case "13. 迁移中断保护、v1.0.0 防覆盖与 restart 缺信息报错" case_migrate_and_restart_guards
run_strict_case "14. x25519 多格式零泄密与输入校验纯净 stdout" case_x25519_zero_leak_and_validators
run_strict_case "15. firewalld 默认区域查询失败/空/非法禁止回退 public 且清单不变" case_firewalld_default_zone_failure_skips_without_fallback
run_strict_case "16. 卸载防火墙状态查询异常保留清单与 CLI 且恢复后重试仅清剩余项" case_uninstall_firewall_unknown_retains_manifest_and_cli_for_retry
run_strict_case "17. 强制结构化 JSON 解析器、严格 serverNames 矩阵与命令行零凭据泄露" case_json_parser_required_strict_sni_and_zero_cmdline_secret
run_strict_case "18. 迁移回滚精准回报与强制无清单卸载 systemd 状态查询封堵" case_migrate_rollback_reporting_and_force_uninstall_systemd_guard
run_strict_case "19. 迁移遵守原停用状态与运行态回滚停服失败/查询失败中止覆写" case_migrate_rollback_after_service_started_and_failures
run_strict_case "20. 重复键值字段（端口/UUID/ShortId/SNI 同值异值交换）停服前一致拒绝" case_duplicate_kv_keys_rejected_consistently
run_strict_case "21. 卸载中断记录 uninstall 模式且默认入口进只读首页（不重装、不泄密）" case_uninstall_interrupted_blocks_default_reinstall_and_hides_creds
run_strict_case "22. status 明确退出码(0/1/2)且停用时 url/home 绝不误报运行正常" case_status_exit_codes_and_no_false_running_on_stopped_service
run_strict_case "23. 升级遵守原停用状态、升级回滚停服失败保备份、迁移拒绝特殊启用态" case_upgrade_respects_stopped_state_and_rollback_stop_guard
run_strict_case "24. 安装防火墙查询异常报检查失败且卸载停用 firewalld 保留 perm 规则" case_firewall_query_error_install_and_inactive_perm_rule_retained
run_strict_case "25. 卸载清单首次写入失败前不触发 stop/disable/删除" case_uninstall_manifest_write_fail_before_stop_or_disable
run_strict_case "26. 卸载未完成态拦截全部写命令（restart/update/migrate/install）" case_incomplete_uninstall_blocks_all_write_commands
run_strict_case "27. 配置已删且剩永久防火墙规则时首页与状态页一致不推荐重启" case_incomplete_uninstall_home_and_status_consistent_no_restart
run_strict_case "28. 服务运行态精确区分持端口(0)/未监听(1)/MainPID失败(2)/ss失败(2)" case_status_distinguishes_unverified_query_error_from_confirmed_down
run_strict_case "29. UFW 历史清单与真实规则漂移时报告差异且绝不静默重开" case_ufw_manifest_drift_reports_diff_without_silent_reopen
run_strict_case "30. 首装中断且未装 CLI 时首页与状态页给出可执行脚本命令提示" case_first_install_interrupted_without_cli_gives_executable_hint
run_strict_case "31. 重启前拒绝无效 JSON 配置" case_restart_invalid_config_preflight
run_strict_case "32. 损坏的卸载清单不能放行重启" case_unreadable_uninstall_state_blocks_restart
run_strict_case "33. 关闭开机自启失败且仍启用时保留所依赖文件" case_enabled_unit_preserves_dependencies
run_strict_case "34. 端口探测失败时不判为空闲" case_port_probe_error_refuses_selection
run_strict_case "35. 同端口的其他来源限定规则不能作为本项目放行证据" case_ufw_restricted_rule_not_matching_owner
run_strict_case "36. 首装中断后显式重试给出可用入口" case_retry_install_hint_without_cli
run_strict_case "37. 节点信息与配置不一致时重启前拒绝" case_restart_info_config_mismatch_preflight
run_strict_case "38. 全新安装(MainPID=0)且443被占时准确报占用并自动换高位端口" case_choose_port_fallback_when_service_not_running_mainpid_zero
run_strict_case "39. UFW 历史登记但仅存其他管理者公网规则时报告归属差异" case_ufw_manifest_drift_admin_anywhere_not_owned
run_strict_case "40. UFW 拒绝/出站/来源受限规则注释含 ALLOW 关键词时不误判为公网放行" case_ufw_comment_with_allow_keywords_not_misread

printf "\n零漏报严格行为测试汇总：PASS=%d, FAIL=%d\n" "${PASS_COUNT}" "${FAIL_COUNT}"
[[ "${FAIL_COUNT}" -eq 0 ]]
