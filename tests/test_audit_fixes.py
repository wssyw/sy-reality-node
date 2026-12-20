#!/usr/bin/env python3
"""SY-Reality-Node v1.1.11 只读静态结构与规范检查脚本。

说明：
- 本脚本严格只读，绝不修改任何源文件；
- 项目根目录从当前测试文件位置动态推导，无硬编码本地路径；
- 真实运行时行为验证请运行同目录下的 tests/test_bash_behavior.sh（需 Bash 5+ 环境）。
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = ROOT / "install.sh"
README_PATH = ROOT / "README-安全设计与审计说明.md"
BEHAVIOR_TEST_PATH = ROOT / "tests" / "test_bash_behavior.sh"


def main() -> int:
    for target in (SCRIPT_PATH, BEHAVIOR_TEST_PATH):
        raw = target.read_bytes()
        assert not raw.startswith(b"\xef\xbb\xbf"), f"{target.name} 不得包含 UTF-8 BOM"
        assert b"\r\n" not in raw, f"{target.name} 必须使用纯 Linux LF 换行符"

    text = SCRIPT_PATH.read_text(encoding="utf-8")
    test_text = BEHAVIOR_TEST_PATH.read_text(encoding="utf-8")

    # 1. 测试套件无 `if ("$@")` 反模式，无裸 `! grep` 漏报写法，grep 模式均带 `--` 选项终止符，具备独立 UNEXPECTED_LOG 审计
    test_code = [ln for ln in test_text.splitlines() if not ln.lstrip().startswith("#")]
    assert all('if ("$@")' not in ln for ln in test_code), "test_bash_behavior.sh 禁止使用 if (\"$@\")"
    assert all(not re.match(r"^\s*!\s+(grep|validate_)", ln) for ln in test_code), "禁止裸写 ! grep/validate_ 作为断言"
    assert 'grep -Eq -- "${pattern}" "${file}"' in test_text, "assert_file_contains / not_contains 必须带 -- 终止符"
    assert 'grep -Fxq -- "${line}" "${file}"' in test_text, "assert_file_contains_exact 必须带 -- 终止符"
    assert "UNEXPECTED_LOG" in test_text and "assert_no_unexpected_host_cmds" in test_text

    # 2. 版本号一致且日志函数全部重定向至 stderr
    assert 'readonly SCRIPT_VERSION="1.1.11"' in text, "install.sh 版本号应为 1.1.11"
    for fn in ("log_info", "log_ok", "log_warn", "log_error"):
        m = re.search(rf"^{fn}\(\).*?$", text, re.M)
        assert m and ">&2" in m.group(0), f"{fn} 必须重定向至 stderr"

    # 3. 生产路径锁定、资源隔离、禁止 source 清单或信息文件
    assert 'if [[ "${BASH_SOURCE[0]}" != "$0" && "${SY_TEST_HARNESS:-0}" == "1" ]]' in text
    assert 'readonly BACKUP_ROOT="/var/backups/sy-reality"' in text
    assert 'KEEP_BACKUP_ON_EXIT="1"' in text
    assert "/usr/local/bin/xray" not in text
    assert "/usr/local/share/xray" not in text
    assert 'source "${MANIFEST_FILE}"' not in text
    assert 'source "${INFO_FILE}"' not in text

    # 4. 核对 v1.1.11 核心精准治理函数存在，无全局 local IFS=',' 污染，无默认回退 public，无脆弱文本 JSON 回退
    for required_fn in (
        "ufw_find_exact_owned_rule_numbers()",
        "ufw_delete_owned_port_rules()",
        "query_ufw_status()",
        "query_firewalld_service_state()",
        "validate_firewalld_rule_item()",
        "query_systemd_unit_state()",
        "query_systemd_unit_enabled_state()",
        "shell_quote_path()",
        "get_manage_cmd_hint()",
        "guard_against_incomplete_uninstall()",
        "inspect_service_health()",
        "print_pending_uninstall_summary()",
        "cmd_home()",
        "cmd_show_url()",
        "cmd_show_qr()",
        "cmd_logs()",
        "build_share_url()",
        "verify_info_matches_config()",
        "cmd_migrate()",
        "cmd_restart()",
    ):
        assert required_fn in text, f"缺少必要函数：{required_fn}"

    m_ufw_ex = re.search(r"ufw_rule_exists\(\)\s*\{.*?\n\}", text, re.S)
    assert m_ufw_ex and 'sub(/[ \\t]*#.*$/, "", line)' in m_ufw_ex.group(0), "ufw_rule_exists 必须先剥离 # 注释再解析动作与来源"
    assert 'f[idx] == "OUT" || f[idx] == "FWD"' in m_ufw_ex.group(0), "ufw_rule_exists 必须排除 OUT/FWD 非入站规则"

    m_owner = re.search(r"is_port_owned_by_service\(\)\s*\{.*?\n\}", text, re.S)
    assert m_owner and 'if [[ "${main_pid}" == "0" ]]; then' in m_owner.group(0), "MainPID=0 须返回 1（非本服务持有），不得误判为查询失败"
    m_rst = re.search(r"cmd_restart\(\)\s*\{.*?\n\}", text, re.S)
    assert m_rst and "run -test -config" in m_rst.group(0), "cmd_restart 必须在重启前执行 xray run -test 预检"

    assert "OPENED_FIREWALLD_RULES='" in text, "firewalld 须逐条独立记录"
    assert "local IFS=','" not in text, "禁止在函数作用域修改 local IFS=','"
    assert 'fw_zone="public"' not in text, "firewalld 默认区域查询失败禁止回退到 public"
    assert 'save_manifest "0" "uninstall"' in text, "卸载前必须记录 uninstall 进行中状态"
    assert 'systemctl stop "${SERVICE_NAME}" 2>/dev/null || true' not in text, "升级/卸载/迁移均禁止静默忽略 stop 失败"
    m_home = re.search(r"cmd_home\(\)\s*\{.*?\n\}", text, re.S)
    assert m_home and "vless://" not in m_home.group(0), "cmd_home 不得包含 vless:// 字样"

    # 4b. 核对 verify_info_matches_config：无文本回退、命令行零凭据参数、严格拒绝空 serverNames
    m_ver = re.search(r"verify_info_matches_config\(\)\s*\{.*?\n\}", text, re.S)
    assert m_ver, "缺少 verify_info_matches_config"
    ver_body = m_ver.group(0)
    assert 'flat="$(tr -d' not in ver_body, "禁止保留脆弱的无解析器文本回退"
    assert '--arg uuid' not in ver_body and '--arg sid' not in ver_body, "禁止通过 jq 命令行 --arg 暴露凭据"
    assert 'python3 - "${CONF_FILE}" "${INFO_FILE}"' in ver_body, "python3 分支必须仅传入受保护文件路径"
    assert 'if snames and ' not in ver_body, "python3 分支不得放行空 serverNames"
    assert 'length == 0' not in ver_body, "jq 分支不得放行空 serverNames"

    # 4c. 实际运行 verify_info_matches_config 内嵌 Python 代码核验 8 组 JSON 对照样本
    m_py = re.search(r"<<'PYEOF'[^\n]*\n(.*?)\nPYEOF", ver_body, re.S)
    assert m_py, "未提取到 verify_info_matches_config 内嵌 Python 校验代码"
    embedded_py = m_py.group(1)
    sample_uuid = "11111111-2222-3333-4444-555555555555"
    sample_sid = "0123456789abcdef"
    sample_sni = "www.microsoft.com"
    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        info_f = td_path / "node-info.env"
        cfg_f = td_path / "config.json"
        info_f.write_text(
            f"NODE_IP='1.2.3.4'\nNODE_PORT='443'\nNODE_SNI='{sample_sni}'\n"
            f"NODE_UUID='{sample_uuid}'\nNODE_SID='{sample_sid}'\n",
            encoding="utf-8",
        )
        samples = [
            ("compact", '{"inbounds":[{"tag":"vless-reality-in","port":443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555","flow":"xtls-rprx-vision"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["0123456789abcdef"]}}}]}', 0),
            ("pretty", '{\n  "inbounds": [\n    {\n      "tag": "vless-reality-in",\n      "port": 443,\n      "settings": {"clients": [{"id": "11111111-2222-3333-4444-555555555555"}]},\n      "streamSettings": {"realitySettings": {"serverNames": ["www.microsoft.com"], "shortIds": ["0123456789abcdef"]}}\n    }\n  ]\n}\n', 0),
            ("reordered", '{"inbounds":[{"streamSettings":{"realitySettings":{"shortIds":["0123456789abcdef"],"serverNames":["www.microsoft.com"]}},"settings":{"clients":[{"flow":"xtls-rprx-vision","id":"11111111-2222-3333-4444-555555555555"}]},"port":443,"tag":"vless-reality-in"}]}', 0),
            ("multi_inbound", '{"inbounds":[{"tag":"other-in","port":80,"settings":{"clients":[{"id":"00000000-0000-0000-0000-000000000000"}]}},{"tag":"vless-reality-in","port":443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["0123456789abcdef"]}}}]}', 0),
            ("wrong_sni", '{"inbounds":[{"tag":"vless-reality-in","port":443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555"}]},"streamSettings":{"realitySettings":{"serverNames":["www.apple.com"],"shortIds":["0123456789abcdef"]}}}]}', 1),
            ("empty_sni", '{"inbounds":[{"tag":"vless-reality-in","port":443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555"}]},"streamSettings":{"realitySettings":{"serverNames":[],"shortIds":["0123456789abcdef"]}}}]}', 1),
            ("missing_sni", '{"inbounds":[{"tag":"vless-reality-in","port":443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555"}]},"streamSettings":{"realitySettings":{"shortIds":["0123456789abcdef"]}}}]}', 1),
            ("wrong_port", '{"inbounds":[{"tag":"vless-reality-in","port":8443,"settings":{"clients":[{"id":"11111111-2222-3333-4444-555555555555"}]},"streamSettings":{"realitySettings":{"serverNames":["www.microsoft.com"],"shortIds":["0123456789abcdef"]}}}]}', 1),
        ]
        for label, payload, exp_rc in samples:
            cfg_f.write_text(payload, encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, "-", str(cfg_f), str(info_f)],
                input=embedded_py,
                text=True,
                capture_output=True,
                check=False,
            )
            assert proc.returncode == exp_rc, f"Python JSON 校验样本 {label} 预期 rc={exp_rc}，实际 rc={proc.returncode}"

        # 4c-2. 实跑 12 组重复键样本（端口/UUID/ShortId/SNI 同值、异值、顺序交换），验证内嵌 Python 独立拒绝且仅报字段名
        cfg_f.write_text(samples[0][1], encoding="utf-8")
        base_info_text = info_f.read_text(encoding="utf-8")
        dup_specs = [
            ("NODE_PORT", "443", "8443"),
            ("NODE_UUID", sample_uuid, "22222222-3333-4444-5555-666666666666"),
            ("NODE_SID", sample_sid, "fedcba9876543210"),
            ("NODE_SNI", sample_sni, "www.apple.com"),
        ]
        for k, v1, v2 in dup_specs:
            variants = [
                ("same", base_info_text + f"{k}='{v1}'\n"),
                ("diff", base_info_text + f"{k}='{v2}'\n"),
                ("swap", f"{k}='{v2}'\n" + base_info_text),
            ]
            for vname, content in variants:
                info_f.write_text(content, encoding="utf-8")
                proc = subprocess.run(
                    [sys.executable, "-", str(cfg_f), str(info_f)],
                    input=embedded_py,
                    text=True,
                    capture_output=True,
                    check=False,
                )
                assert proc.returncode != 0, f"内嵌 Python 必须拒绝重复键 {k}/{vname}"
                assert k in proc.stderr, f"内嵌 Python 报错应包含重复字段名 {k}"
                assert sample_uuid not in proc.stderr and sample_sid not in proc.stderr, "重复键报错不得泄露敏感凭据值"

    # 4d. 核对 cmd_migrate 元数据校验、先停服再改文件顺序及回滚状态精准区分
    m_mig = re.search(r"cmd_migrate\(\)\s*\{.*?\n\}", text, re.S)
    assert m_mig
    mig_body = m_mig.group(0)
    assert "stat -c '%u:%g' \"${CONF_DIR}\" 2>/dev/null || true" not in mig_body, "cmd_migrate 不得忽略 stat 读取失败"
    assert "已确认恢复至原停用状态" in mig_body and "旧服务已恢复运行并通过端口" in mig_body, "cmd_migrate 须区分汇报停用与运行恢复状态"
    idx_stop_guard = mig_body.find('if [[ "${stop_confirmed}" == "1" ]]; then')
    idx_cp_restore = mig_body.find('cp -a "${bak_dir}/config.json" "${CONF_FILE}"')
    assert 0 < idx_stop_guard < idx_cp_restore, "迁移回滚必须先确认停服再还原配置与权限"

    # 5. 校验固定版本 SHA2-256 哈希格式
    m_s64 = re.search(r'readonly PINNED_SHA256_64="([a-f0-9]+)"', text)
    m_sarm = re.search(r'readonly PINNED_SHA256_ARM64="([a-f0-9]+)"', text)
    assert m_s64 and len(m_s64.group(1)) == 64
    assert m_sarm and len(m_sarm.group(1)) == 64

    # 5b. 核对 DEFAULT_SNI_LIST 已避开触发 Xray v26.11.9 告警的旧域名
    m_sni_list = re.search(r"readonly DEFAULT_SNI_LIST=\((.*?)\)", text, re.S)
    assert m_sni_list, "缺少 DEFAULT_SNI_LIST 定义"
    for deprecated_sni in ("www.microsoft.com", "learn.microsoft.com", "www.apple.com", "www.icloud.com"):
        assert deprecated_sni not in m_sni_list.group(1), f"DEFAULT_SNI_LIST 不应包含触发 Xray 告警的旧域名：{deprecated_sni}"
    for expected_sni in ("www.nvidia.com", "www.amd.com", "www.cisco.com", "aws.amazon.com"):
        assert expected_sni in m_sni_list.group(1), f"DEFAULT_SNI_LIST 缺少预期域名：{expected_sni}"

    # 6. 卸载逻辑禁止盲目 rm -rf、禁止忽略 stop 失败、禁止绕过 systemd 查询、禁止提前删除 CLI；save_manifest 不依赖 SERVICE_USER 组
    m_uninst = re.search(r"cmd_uninstall\(\)\s*\{.*?\n\}", text, re.S)
    assert m_uninst
    uninst_body = m_uninst.group(0)
    uninst_code = [ln for ln in uninst_body.splitlines() if not ln.lstrip().startswith("#")]
    assert all("rm -rf" not in ln for ln in uninst_code)
    assert all('systemctl stop "${SERVICE_NAME}" 2>/dev/null || true' not in ln for ln in uninst_code)
    assert 'if [[ -f "${SERVICE_FILE}" || "${has_valid_manifest}" == "1" ]]' not in uninst_body, "强制无清单卸载不得跳过 systemd 状态查询"
    assert 'rm -f -- "${SERVICE_FILE}" "${CLI_BIN}"' not in uninst_body, "不得提前删除 CLI_BIN"
    idx_save_uninst = uninst_body.find('save_manifest "0" "uninstall"')
    idx_stop_svc = uninst_body.find('systemctl stop "${SERVICE_NAME}"')
    idx_err_check = uninst_body.find("if (( uninstall_errors > 0 )); then")
    idx_rm_cli = uninst_body.find('rm -f -- "${CLI_BIN}"')
    idx_rm_manifest = uninst_body.find('rm -f -- "${MANIFEST_FILE}"')
    assert 0 < idx_save_uninst < idx_stop_svc < idx_err_check < idx_rm_cli < idx_rm_manifest, "卸载必须先写 uninstall 清单再停服，最后无错后依次删 CLI 与清单"

    m_save_m = re.search(r"save_manifest\(\)\s*\{.*?\n\}", text, re.S)
    assert m_save_m and "${SERVICE_USER}" not in m_save_m.group(0), "save_manifest 不得依赖待删除的服务组"

    # 7. 验证 Xray JSON 模板结构合法
    m_json = re.search(
        r'atomic_write_file "\$\{CONF_FILE\}" 0640 "root:\$\{SERVICE_USER\}" <<EOF\n(.*?)\nEOF',
        text,
        re.S,
    )
    assert m_json
    sample_json = (
        m_json.group(1)
        .replace("${listen_addr}", "::")
        .replace("${port}", "443")
        .replace("${uuid}", "11111111-2222-3333-4444-555555555555")
        .replace("${sni}", "www.microsoft.com")
        .replace("${priv_key}", "aB3dE5fG7hI9jK1lM3nO5pQ7rS9tU1vW3xY5zA7bC9d")
        .replace("${short_id}", "0123456789abcdef")
    )
    cfg = json.loads(sample_json)
    assert cfg["inbounds"][0]["port"] == 443
    assert "169.254.0.0/16" in cfg["routing"]["rules"][0]["ip"]

    # 8. 核对 README 版本、措辞与外网地址完整性
    readme = README_PATH.read_text(encoding="utf-8")
    assert "v1.1.11" in readme.splitlines()[0], "README 首行标题应同步更新至 v1.1.11"
    for forbidden in ("已写入加密配置文件", "外部扫描无法区分", "杜绝命令注入与 JSON 注入", "100% 兼容最新版", "兜底空白压缩流解析"):
        assert forbidden not in readme, f"README 仍残留过时或过度承诺措辞：{forbidden}"
    assert "api6.ipify.org" in readme and "ipv6.icanhazip.com" in readme
    for expected_sni in ("www.nvidia.com:443", "www.amd.com:443", "www.cisco.com:443", "aws.amazon.com:443"):
        assert expected_sni in readme, f"README 外网请求清单缺少探测域名：{expected_sni}"

    print(
        f"STATIC READ-ONLY CHECKS PASSED: "
        f"install.sh ({len(text.splitlines())} lines, {len(SCRIPT_PATH.read_bytes())} bytes), "
        f"test_bash_behavior.sh ({len(test_text.splitlines())} lines)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
