#!/usr/bin/env bash
# xns-dns 行为测试套件：真实执行脚本生命周期；systemctl/resolvectl/bench 全部 mock，不触碰真实系统
# 用法： bash tests/test_xns_dns.sh    （Linux / WSL / Git Bash 均可）
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$ROOT/xns-dns.sh"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/xns-test.XXXXXX")"
MOCKDIR="$(mktemp -d "${TMPDIR:-/tmp}/xns-mock.XXXXXX")"
cleanup() { rm -rf "$SANDBOX" "$MOCKDIR"; }
trap cleanup EXIT

PY="$(command -v python3 || command -v python || true)"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
assert_has() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1 —— 期望包含「$3」，实际：「$(printf '%s' "$2" | head -c 300)」" ;; esac; }
assert_lacks() { case "$2" in *"$3"*) no "$1 —— 不应出现「$3」" ;; *) ok "$1" ;; esac; }
section() { printf '\n== %s ==\n' "$1"; }

# ---------------------------------------------------------------- mock 服务
cat >"$MOCKDIR/systemctl" <<'MOCK'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"${XNS_MOCK_LOG:-/dev/null}"
case "${1:-}" in
  is-enabled|is-active)
    case "${2:-}" in
      *NetworkManager*) echo inactive ;;
      *) echo active ;;
    esac
    ;;
  *) : ;;
esac
exit 0
MOCK
cat >"$MOCKDIR/resolvectl" <<'MOCK'
#!/usr/bin/env bash
printf 'resolvectl %s\n' "$*" >>"${XNS_MOCK_LOG:-/dev/null}"
exit 0
MOCK
chmod +x "$MOCKDIR/systemctl" "$MOCKDIR/resolvectl"
export XNS_MOCK_SYSTEMCTL_BIN="$MOCKDIR/systemctl"
export XNS_MOCK_RESOLVECTL_BIN="$MOCKDIR/resolvectl"
export XNS_MOCK_SYSTEMD_VER=255
export XNS_MOCK_LOG="$MOCKDIR/calls.log"

# 在隔离沙箱中 source 脚本并执行一段代码（不触发任何真实系统写入）
run_src() {
  local code="$1"
  XNS_SOURCE_ONLY=1 XNS_ROOT="$SANDBOX" timeout 30 bash -c 'source "$1" >/dev/null 2>&1; eval "$2"' _ "$SCRIPT" "$code" 2>&1
}
run_cli() { XNS_ROOT="${RUN_ROOT:-$SANDBOX}" timeout 60 bash "$SCRIPT" "$@" </dev/null 2>&1; }
listing() { find "$SANDBOX" \( -type f -o -type l \) -printf '%p %y %l\n' 2>/dev/null | sort; }
tree_fp() {
  {
    find "$SANDBOX" -type f -exec sha256sum {} + 2>/dev/null | sort
    find "$SANDBOX" -type l -printf 'LINK %p -> %l\n' 2>/dev/null | sort
  } | sed "s#$SANDBOX##"
}
mkroot() {
  local r="$SANDBOX/$1"
  mkdir -p "$r/etc/xns-dns" "$r/etc/systemd" "$r/usr/local/bin"
  ln -sfn /run/systemd/resolve/resolv.conf "$r/etc/resolv.conf"
  printf '%s' "$r"
}
seed_config() {
  local r="$1" cluster="$2" port="$3"
  cat >"$r/etc/xns-dns/config.env" <<EOF
XNS_NICK='demo1234'
XNS_SUID_TOKEN='TestSuid001'
XNS_TAG='box'
XNS_EXPIRY='2027-02-03'
XNS_PRIMARY_CLUSTER='$cluster'
XNS_PRIMARY_PORT='$port'
XNS_PRIMARY_IP='203.0.113.10'
XNS_SECONDARY_CLUSTER=''
XNS_SECONDARY_PORT=''
XNS_SECONDARY_IP=''
XNS_LAST_SYNC=''
XNS_LAST_APPLY=''
XNS_QUOTA_LIMIT=''
XNS_QUOTA_REMAINING=''
XNS_PRIMARY_WARM_MS=''
EOF
  chmod 600 "$r/etc/xns-dns/config.env"
}

# ---------------------------------------------------------------- 1. 语法与编码
section "1. 语法与编码"
if bash -n "$SCRIPT" 2>/dev/null; then ok "bash -n xns-dns.sh 语法正确"; else no "bash -n xns-dns.sh 语法错误"; fi
cr_files=""
while IFS= read -r f; do
  if LC_ALL=C grep -q "$(printf '\r')" "$f" 2>/dev/null; then cr_files="$cr_files $f"; fi
done < <(find "$ROOT" -name '*.sh' -type f 2>/dev/null)
if [ -z "$cr_files" ]; then ok "所有 .sh 文件 0 个 CR 字节（纯 LF）"; else no "发现 CRLF 文件：$cr_files"; fi

# ------------------------------------------------------- 2. 4 合 1 凭据解析器
section "2. 4 合 1 凭据解析器"
t_parse() {
  local name="$1" input="$2" want="$3" got
  got="$(run_src "parse_credential_input '$input' >/dev/null 2>&1; printf 'NICK=<%s> SUID=<%s> TAG=<%s>' \"\$XNS_NICK\" \"\$XNS_SUID_TOKEN\" \"\$XNS_TAG\"")"
  assert_has "$name" "$got" "$want"
}
t_parse "@NickID"                    "@demo1234"                                            "NICK=<demo1234>"
t_parse "裸 NickID"                  "demo1234"                                             "NICK=<demo1234>"
t_parse "DoT URL + tag"              "tls://at-demo1234---box.hk.nxns.link:8853"            "NICK=<demo1234> SUID=<> TAG=<box>"
t_parse "DoH URL 带 @NickID"         "https://global.novaxns.one/@demo1234/dns-query"       "NICK=<demo1234>"
t_parse "DoH URL 带 SUID"            "https://b.xns.one/TestSuid001/dns-query"              "SUID=<TestSuid001>"
t_parse "裸 11 位 SUID"              "TestSuid001"                                          "SUID=<TestSuid001>"
bad_input="$(run_src "parse_credential_input '这不是凭据'" 2>&1)"
case "$bad_input" in *"无法识别"*) ok "非法输入被拒绝并提示格式" ;; *) no "非法输入未被拒绝" ;; esac
assert_has "凭据错误提示包含官方 TG 机器人" "$bad_input" "t.me/novaxns_bot?start=login"

# SUID-only 执行 apply 必须拒绝，且不得写入任何配置
SR="$(mkroot suidonly)"
cat >"$SR/etc/xns-dns/config.env" <<'EOF'
XNS_SUID_TOKEN='TestSuid001'
EOF
chmod 600 "$SR/etc/xns-dns/config.env"
suid_out="$(RUN_ROOT="$SR" run_cli apply --dry-run)"; suid_rc=$?
if [ "$suid_rc" -ne 0 ]; then ok "SUID-only 的 apply 退出非零（rc=$suid_rc）"; else no "SUID-only 的 apply 未拒绝（rc=0）"; fi
case "$suid_out" in *NickID*|*"@ NickID"*|*登录链接*) ok "SUID-only 提示需要 @NickID / TG 链接" ;; *) no "SUID-only 提示不明确" ;; esac
assert_has "SUID-only 引导到官方 TG 机器人" "$suid_out" "t.me/novaxns_bot?start=login"
if [ -z "$(find "$SR/etc/systemd" -type f 2>/dev/null)" ]; then ok "SUID-only 未写入任何 drop-in"; else no "SUID-only 写入了 drop-in"; fi

# --------------------------------------------------- 3. TG SSR HTML 抓取（离线）
section "3. TG 魔法登录 SSR 抓取"
FIXTURE="$SANDBOX/ssr.html"
{
  printf '<html><body><div>'
  printf 'https://demo.nxns.one/TestSuid001/dns-query '
  printf 'https://demo.nxns.one/@demo1234/dns-query '
  printf 'tls://at-demo1234---box.hk.nxns.link '
  printf '到期：2027-02-03'
  printf '<select>'
  i=1; while [ "$i" -le 20 ]; do printf '<option value="n%s">Node-%s</option>' "$i" "$i"; i=$((i + 1)); done
  printf '<option value="sg-new">SG-New</option>'
  printf '</select></div></body></html>'
} >"$FIXTURE"
mkdir -p "$SANDBOX/etc/xns-dns"
i=1; : >"$SANDBOX/etc/xns-dns/nodes.snapshot"
while [ "$i" -le 20 ]; do printf 'Node-%s\n' "$i" >>"$SANDBOX/etc/xns-dns/nodes.snapshot"; i=$((i + 1)); done
ssr_out="$(XNS_MOCK_LOGIN_HTML="$FIXTURE" run_src 'sync_from_login_url "https://dash.xns.one/Account/Login"; printf "SUID=<%s> NICK=<%s> EXP=<%s>" "$XNS_SUID_TOKEN" "$XNS_NICK" "$XNS_EXPIRY"')"
assert_has "SUID 令牌提取" "$ssr_out" "SUID=<TestSuid001>"
assert_has "NickID 提取" "$ssr_out" "NICK=<demo1234>"
assert_has "到期日提取" "$ssr_out" "EXP=<2027-02-03>"
case "$ssr_out" in *sg-new*|*SG-New*) ok "检测到第 21 个新增节点" ;; *) no "未检测到新增节点" ;; esac
assert_lacks "登录 URL 不进入长期配置" "$(run_src 'printf "%s" "${XNS_LOGIN_URL:-}"')" "Login?x="

# ------------------------------------------------- 4. 假 IP / 内网 IP 拒绝策略
section "4. 假 IP / 内网 IP 拒绝"
if [ -z "$PY" ]; then
  no "缺少 python 解释器，跳过 IP 策略检查"
else
  ip_verdict="$("$PY" - "$SCRIPT" <<'PY'
import ipaddress, re, sys
src = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
nets = [ipaddress.ip_network(c) for c in set(re.findall(r"\b(?:\d{1,3}\.){3}\d{1,3}/\d{1,2}\b", src))]
bad = [bytes([198,18,0,1]), bytes([127,0,0,1]), bytes([10,0,0,1]), bytes([100,64,0,1]),
       bytes([172,16,0,5]), bytes([192,168,1,1]), bytes([169,254,1,1]), bytes([0,0,0,0])]
good = [bytes([103,143,81,71]), bytes([152,175,4,87])]
def inside(b):
    a = ipaddress.ip_address(b)
    return any(a in n for n in nets)
print(" ".join(["BAD" if inside(b) else "LEAK" for b in bad] +
               ["OK" if not inside(b) else "OVERBLOCK" for b in good]))
PY
)"
  assert_has "8 个假 IP/内网段全部拒绝、公网 IP 放行" "$ip_verdict" "BAD BAD BAD BAD BAD BAD BAD BAD OK OK"
fi

# -------------------------------------------------------- 5. 通配子域解析契约
section "5. 通配子域解析契约"
cnt_wild="$(grep -c 'wild_prefix' "$SCRIPT" || true)"
cnt_fb="$(grep -cE '^[[:space:]]*\[(hk|jp|us)\]="([0-9]{1,3}\.){3}[0-9]{1,3}"' "$SCRIPT" || true)"
cnt_ph="$(grep -cE 'public[-]ip[-]' "$SCRIPT" || true)"
[ "${cnt_wild:-0}" -ge 2 ] && ok "解析前补 at-<nick>---<tag> 前缀（$cnt_wild 处）" || no "缺少 wildcard 前缀逻辑"
assert_has "绝不放行裸集群域名" "$(grep -c 'startswith("at-")' "$SCRIPT")" "1"
[ "${cnt_ph:-0}" -eq 0 ] && ok "回退表不含占位符令牌（RFC 5737 文档地址）" || no "回退表仍含占位符令牌"
[ "${cnt_fb:-0}" -ge 3 ] && ok "回退表恢复官方 hk/jp/us（$cnt_fb 处）" || no "回退表缺少 hk/jp/us"

# -------------------------------------------------- 6. systemd-resolved drop-in
section "6. systemd-resolved drop-in 生成"
drop_out="$(run_src 'build_dropin_content 853 203.0.113.10 at-demo1234---box.hk.nxns.link 8853 198.51.100.20 at-demo1234---box.jp.nxns.link 255')"
assert_has "853 端口不带 :port" "$drop_out" "DNS=203.0.113.10#at-demo1234---box.hk.nxns.link"
assert_has "非 853 端口带 :port" "$drop_out" ":8853#at-demo1234---box.jp.nxns.link"
assert_has "强制 DNSOverTLS=yes" "$drop_out" "DNSOverTLS=yes"
assert_has "DNSSEC allow-downgrade" "$drop_out" "DNSSEC=allow-downgrade"
ver245="$(run_src 'build_dropin_content 853 203.0.113.10 sni1 8853 198.51.100.20 sni2 245')"
assert_lacks "systemd<247 丢弃 :8853" "$ver245" ":8853"
global_on="$(run_src 'OPT_GLOBAL_ROUTE=1; build_dropin_content 853 203.0.113.10 sni1 853 198.51.100.20 sni2 255')"
global_off="$(run_src 'OPT_GLOBAL_ROUTE=0; build_dropin_content 853 203.0.113.10 sni1 853 198.51.100.20 sni2 255')"
assert_has "默认添加 Domains=~. 防泄漏" "$global_on" "Domains=~."
assert_lacks "--no-global-route 省略 Domains" "$global_off" "Domains=~."
hdr_drop="$(run_src 'build_dropin_content 853 203.0.113.10 sni1 853 198.51.100.20 sni2 255 box.hk box.jp')"
assert_has "drop-in 注释头含主集群名与端口" "$hdr_drop" "主 box.hk:853"
assert_has "drop-in 注释头含备集群名与端口" "$hdr_drop" "备 box.jp:853"

# --------------------------------- 7. RFC 7858 两字节长度前缀（真实函数回环）
section "7. RFC 7858 长度前缀与 keep-alive 解析"
if [ -z "$PY" ]; then
  no "缺少 python 解释器，跳过 RFC 7858 回环测试"
else
  framing_out="$("$PY" - "$SCRIPT" <<'PY_FRAME'
import os
import re
import socket
import struct
import sys

src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"<<'PY_BENCH'\n(.*?)\nPY_BENCH\n", src, re.S)
assert m, "PY_BENCH heredoc not found"
os.environ.update({"XNS_B_TARGETS": "", "XNS_B_QUIET": "1", "XNS_B_JSON_ONLY": "0",
                   "XNS_B_NICK": "", "XNS_B_TAG": "", "XNS_B_TIMEOUT": "2"})
ns = {}
try:
    code = m.group(1).split("\nresults = []")[0]
    exec(compile(code, "PY_BENCH", "exec"), ns)
except SystemExit:
    pass

qpacket = ns["qpacket"]
read_dot_response = ns["read_dot_response"]

pkt = qpacket()
payload = pkt[2:]
assert pkt[:2] == struct.pack("!H", len(pkt) - 2), "length prefix must be 2-byte big-endian"
assert payload[2:4] == b"\x01\x00", "RD flag missing"
assert struct.unpack("!HH", payload[-4:]) == (1, 1), "QTYPE/QCLASS must be A/IN"
txid = struct.unpack("!H", payload[:2])[0]

def frame(resp):
    return struct.pack("!H", len(resp)) + resp

r_ok = struct.pack("!HHHHHH", txid, 0x8180, 1, 1, 0, 0)      # RCODE=0, ANCOUNT=1
r_notauth = struct.pack("!HHHHHH", txid, 0x8189, 1, 0, 0, 0)  # RCODE=9, ANCOUNT=0

a, b = socket.socketpair()
b.sendall(frame(r_ok) + frame(r_notauth))
rc1, an1 = read_dot_response(a, txid)
rc2, an2 = read_dot_response(a, txid)  # keep-alive：对端未关闭也能读第二帧
assert (rc1, an1) == (0, 1), (rc1, an1)
assert (rc2, an2) == (9, 0), (rc2, an2)
b.sendall(frame(struct.pack("!HHHHHH", txid ^ 0xFFFF, 0x8180, 1, 1, 0, 0)))
try:
    read_dot_response(a, txid)
    raise AssertionError("txid mismatch not rejected")
except ValueError:
    pass
a.close()
b.close()
print("FRAMING_OK")
PY_FRAME
)"
  assert_has "qpacket !H 长度前缀 + RCODE/ANCOUNT 精确解析 + keep-alive 双帧" "$framing_out" "FRAMING_OK"
fi

# ------------------------------------------- 8. 备份 / 应用 / 恢复生命周期
section "8. 备份 / 应用 / 恢复生命周期（XNS_ROOT 隔离 + mock systemd）"
LROOT="$(mkroot lifecycle)"
seed_config "$LROOT" hk 8853
apply_out="$(RUN_ROOT="$LROOT" run_cli apply --no-bench)"; rc=$?
if [ "$rc" -eq 0 ]; then ok "apply --no-bench 真实执行成功"; else no "apply 失败 rc=$rc：$(printf '%s' "$apply_out" | head -c 300)"; fi
BK="$LROOT/var/backups/xns-dns"
[ -d "$BK" ] && ok "备份目录已创建" || no "备份目录缺失"
[ -d "$BK/initial" ] && [ -e "$BK/latest" ] && ok "initial / latest 快照存在" || no "快照软链缺失"
perm="$(stat -c '%a' "$LROOT/etc/xns-dns/config.env" 2>/dev/null || echo '?')"
[ "$perm" = "600" ] && ok "config.env 权限 600" || no "config.env 权限为 $perm"
cfg="$(cat "$LROOT/etc/xns-dns/config.env" 2>/dev/null)"
assert_lacks "config.env 不含登录 URL" "$cfg" "dash.xns.one"
assert_lacks "config.env 不含 Cookie" "$cfg" "Cookie"
drop="$LROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf"
assert_has "drop-in DNS=<ip>:<port>#at-..." "$(cat "$drop" 2>/dev/null)" "DNS=203.0.113.10:8853#at-demo1234---box.hk.nxns.link"
assert_has "drop-in DNSOverTLS=yes" "$(cat "$drop" 2>/dev/null)" "DNSOverTLS=yes"
assert_has "drop-in Domains=~." "$(cat "$drop" 2>/dev/null)" "Domains=~."
[ "$(readlink "$LROOT/etc/resolv.conf")" = "/run/systemd/resolve/stub-resolv.conf" ] && ok "apply 后 resolv.conf 指向 stub" || no "resolv.conf 未指向 stub"
restore_out="$(RUN_ROOT="$LROOT" run_cli restore initial)"; rc=$?
[ "$rc" -eq 0 ] && ok "restore initial 成功" || no "restore initial 失败 rc=$rc"
[ "$(readlink "$LROOT/etc/resolv.conf")" = "/run/systemd/resolve/resolv.conf" ] && ok "restore 恢复原始 resolv.conf 软链目标" || no "resolv.conf 软链未恢复"
[ ! -e "$drop" ] && ok "restore 后 99-xns-dns.conf 已移除" || no "restore 后 drop-in 仍存在"

# --------------------------------------------- 9. 死人来电开关自动回滚
section "9. 死人来电开关自动回滚"
DROOT="$(mkroot deadman)"
seed_config "$DROOT" hk 8853
export XNS_MOCK_VERIFY_FAIL=1
dm_out="$(RUN_ROOT="$DROOT" run_cli apply --no-bench)"; rc=$?
unset XNS_MOCK_VERIFY_FAIL
[ "$rc" -ne 0 ] && ok "自检失败时 apply 退出非零（rc=$rc）" || no "自检失败时 apply 仍返回 0"
[ "$(readlink "$DROOT/etc/resolv.conf")" = "/run/systemd/resolve/resolv.conf" ] && ok "死人开关已回滚 resolv.conf" || no "resolv.conf 未回滚"
[ ! -e "$DROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" ] && ok "死人开关已移除坏 drop-in" || no "坏 drop-in 残留"

# ------------------------------- 10. timer 安装 / 状态 / 移除 + auto-check 防抖
section "10. timer 生命周期与 auto-check 防抖"
TROOT="$(mkroot timer)"
seed_config "$TROOT" hk 853
RUN_ROOT="$TROOT" run_cli timer install >/dev/null; rc=$?
svc="$TROOT/etc/systemd/system/xns-dns-auto-check.service"
tmr="$TROOT/etc/systemd/system/xns-dns-auto-check.timer"
[ "$rc" -eq 0 ] && [ -f "$svc" ] && [ -f "$tmr" ] && ok "timer install 写入 .service 与 .timer" || no "timer install 未写入单元文件"
assert_has "ExecStart 指向安装路径" "$(cat "$svc" 2>/dev/null)" "ExecStart=$TROOT/usr/local/bin/xns-dns auto-check"
RUN_ROOT="$TROOT" run_cli timer status >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "timer status 正常退出" || no "timer status 退出码 $rc"

cat >"$SANDBOX/bench-small.json" <<'JSON'
[{"cluster":"hk","port":853,"ip":"203.0.113.10","ok":true,"warm_ms":100.0,"cold_ms":120.0},
 {"cluster":"jp","port":853,"ip":"198.51.100.20","ok":true,"warm_ms":90.0,"cold_ms":110.0}]
JSON
export XNS_MOCK_BENCH_JSON="$SANDBOX/bench-small.json"
ac1="$(RUN_ROOT="$TROOT" run_cli auto-check)"; rc=$?
[ "$rc" -eq 0 ] && ok "auto-check（小增益）正常退出" || no "auto-check 退出码 $rc"
assert_has "小增益不切换" "$ac1" "增益不足"
[ ! -e "$TROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" ] && ok "小增益未写 drop-in" || no "小增益误切换"

cat >"$SANDBOX/bench-big.json" <<'JSON'
[{"cluster":"hk","port":853,"ip":"203.0.113.10","ok":true,"warm_ms":200.0,"cold_ms":220.0},
 {"cluster":"jp","port":8853,"ip":"198.51.100.20","ok":true,"warm_ms":50.0,"cold_ms":80.0}]
JSON
export XNS_MOCK_BENCH_JSON="$SANDBOX/bench-big.json"
ac2="$(RUN_ROOT="$TROOT" run_cli auto-check)"; rc=$?
[ "$rc" -eq 0 ] && ok "auto-check（大增益）正常退出" || no "auto-check 退出码 $rc"
assert_has "大增益触发切换" "$ac2" "增益达标"
assert_has "切换后 drop-in 指向 jp" "$(cat "$TROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" 2>/dev/null)" "198.51.100.20:8853#at-demo1234---box.jp.nxns.link"
RUN_ROOT="$TROOT" run_cli timer remove >/dev/null; rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$svc" ] && [ ! -e "$tmr" ] && ok "timer remove 清理单元文件" || no "timer remove 未清理"

UROOT="$(mkroot unhealthy)"
seed_config "$UROOT" hk 853
cat >"$SANDBOX/bench-down.json" <<'JSON'
[{"cluster":"hk","port":853,"ip":"203.0.113.10","ok":false,"warm_ms":null,"cold_ms":null},
 {"cluster":"jp","port":853,"ip":"198.51.100.20","ok":true,"warm_ms":80.0,"cold_ms":100.0}]
JSON
export XNS_MOCK_BENCH_JSON="$SANDBOX/bench-down.json"
ac3="$(RUN_ROOT="$UROOT" run_cli auto-check)"; rc=$?
[ "$rc" -eq 0 ] && ok "auto-check（主节点不健康）正常退出" || no "auto-check 退出码 $rc"
assert_has "主节点不健康立即故障转移" "$ac3" "故障转移"
assert_has "故障转移 drop-in 指向 jp" "$(cat "$UROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" 2>/dev/null)" "at-demo1234---box.jp.nxns.link"
unset XNS_MOCK_BENCH_JSON

# ------------------------------------------------------------- 11. 卸载
section "11. uninstall --yes 清理"
RUN_ROOT="$UROOT" run_cli install >/dev/null 2>&1
[ -x "$UROOT/usr/local/bin/xns-dns" ] && ok "install 复制脚本到 XNS_ROOT 前缀路径" || no "install 未产出可执行文件"
RUN_ROOT="$UROOT" run_cli timer install >/dev/null 2>&1
un_out="$(RUN_ROOT="$UROOT" run_cli uninstall --yes)"; rc=$?
[ "$rc" -eq 0 ] && ok "uninstall --yes 成功退出" || no "uninstall --yes 退出码 $rc：$(printf '%s' "$un_out" | head -c 200)"
[ ! -e "$UROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" ] && ok "卸载后 drop-in 已移除" || no "卸载后 drop-in 残留"
[ ! -e "$UROOT/etc/systemd/system/xns-dns-auto-check.timer" ] && ok "卸载后 timer 已移除" || no "卸载后 timer 残留"
[ ! -e "$UROOT/usr/local/bin/xns-dns" ] && ok "卸载后安装的 bin 已移除" || no "卸载后 bin 残留"
[ ! -e "$UROOT/etc/xns-dns" ] && ok "卸载后配置目录已移除" || no "卸载后配置目录残留"
[ "$(readlink "$UROOT/etc/resolv.conf")" = "/run/systemd/resolve/resolv.conf" ] && ok "卸载后 resolv.conf 恢复初始软链" || no "卸载后 resolv.conf 未恢复"

# --------------------------------------------------- 12. 管道 install（无 $0 文件）
section "12. 管道 install（$0 不是磁盘文件）"
PROOT="$(mktemp -d "$SANDBOX/piped.XXXXXX")"
piped_out="$(cat "$SCRIPT" | XNS_ROOT="$PROOT" XNS_INSTALL_URL="file://$SCRIPT" timeout 60 bash -s -- install 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "cat xns-dns.sh | bash -s -- install 成功" || no "管道安装失败 rc=$rc：$(printf '%s' "$piped_out" | head -c 200)"
assert_lacks "管道安装未出现 cannot stat bash" "$piped_out" "cannot stat"
[ -x "$PROOT/usr/local/bin/xns-dns" ] && ok "管道安装产出可执行文件" || no "管道安装未产出可执行文件"
assert_has "管道安装内容为脚本本体" "$(head -n 20 "$PROOT/usr/local/bin/xns-dns" 2>/dev/null | grep -c 'XNS_VERSION=')" "1"

# ------------------------------------------------- 13. dry-run 零磁盘变更
section "13. dry-run 零磁盘变更"
WROOT="$(mkroot dryrun)"
seed_config "$WROOT" hk 8853
RUN_ROOT="$WROOT" run_cli apply --no-bench >/dev/null 2>&1
before="$(tree_fp)"
RUN_ROOT="$WROOT" run_cli apply --dry-run --no-bench >/dev/null 2>&1
RUN_ROOT="$WROOT" run_cli restore --dry-run >/dev/null 2>&1
RUN_ROOT="$WROOT" run_cli timer install --dry-run >/dev/null 2>&1
RUN_ROOT="$WROOT" run_cli uninstall --dry-run >/dev/null 2>&1
after="$(tree_fp)"
if [ "$before" = "$after" ]; then ok "apply/restore/timer/uninstall dry-run 零文件变更"; else no "dry-run 改动了沙箱：$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -c 300)"; fi

# ------------------------------------------------------- 14. 密钥脱敏与零泄漏
section "14. 密钥脱敏与零泄漏"
assert_has "写入前对密钥做 sanitize" "$(grep -c 'sanitize_token' "$SCRIPT")" "1"
assert_has "写入配置前 umask 077" "$(grep -c 'umask 077' "$SCRIPT")" "1"
leak="$(grep -rIl -E 'eyJ[A-Za-z0-9_-]{10,}|dash\.xns\.one/Account/Login\?x=[A-Za-z0-9]' "$ROOT" --include='*.sh' --include='*.md' 2>/dev/null || true)"
if [ -z "$leak" ]; then ok "仓库内无 JWT / 真实 TG 登录链接"; else no "疑似密钥泄漏：$leak"; fi
pi="$(grep -rIc 'public[-]ip[-]' "$ROOT" --include='*.sh' --include='*.md' --exclude-dir=.git 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')"
[ "${pi:-0}" -eq 0 ] && ok "全仓无占位符令牌" || no "全仓仍有 ${pi} 处占位符令牌"
assert_has "README 使用 <YOUR_SUID_TOKEN> 占位" "$(grep -c '<YOUR_SUID_TOKEN>' "$ROOT/README.md")" "1"
if [ "$(grep -c 't.me/novaxns_bot?start=login' "$ROOT/README.md")" -ge 1 ]; then ok "README 含官方 TG 登录链接"; else no "README 缺少官方 TG 登录链接"; fi
assert_has "脚本 help 含官方 TG 登录链接" "$(grep -c 't.me/novaxns_bot?start=login' "$SCRIPT")" "1"

# ------------------------------------- 15. --auto 自动优选契约（apply / switch）
section "15. --auto 自动优选契约（apply / switch）"
AROOT="$(mkroot autoflag)"
seed_config "$AROOT" hk 8853
abefore="$(find "$AROOT" -type f 2>/dev/null | sort)"
auto_out="$(RUN_ROOT="$AROOT" run_cli apply --auto --tag box --dry-run --yes --no-bench)"; rc=$?
[ "$rc" -eq 0 ] && ok "apply --auto --tag box --dry-run --yes 退出 0" || no "apply --auto 退出 $rc：$(printf '%s' "$auto_out" | head -c 300)"
assert_lacks "apply --auto 无未知选项错误" "$auto_out" "未知选项"
case "$auto_out" in *"[Resolve]"*) ok "apply --auto dry-run 渲染 [Resolve] drop-in" ;; *) no "apply --auto dry-run 未渲染 [Resolve] drop-in" ;; esac
aafter="$(find "$AROOT" -type f 2>/dev/null | sort)"
if [ "$abefore" = "$aafter" ]; then ok "apply --auto dry-run 写入 0 个文件"; else no "apply --auto dry-run 改动了文件：$(diff <(printf '%s\n' "$abefore") <(printf '%s\n' "$aafter") | head -c 200)"; fi
[ ! -e "$AROOT/etc/systemd/resolved.conf.d/99-xns-dns.conf" ] && ok "apply --auto dry-run 未创建 drop-in" || no "apply --auto dry-run 创建了 drop-in"
sw_out="$(RUN_ROOT="$AROOT" run_cli switch --auto --dry-run --yes --no-bench)"; rc=$?
[ "$rc" -eq 0 ] && ok "switch --auto --dry-run --yes 退出 0" || no "switch --auto 退出 $rc：$(printf '%s' "$sw_out" | head -c 300)"
assert_lacks "switch --auto 无未知选项错误" "$sw_out" "未知选项"
HELP_OUT="$(bash "$SCRIPT" --help 2>&1 || true)"
assert_has "help 的 apply 行列出 --auto" "$HELP_OUT" "apply [--auto]"
assert_has "help 的 switch 行列出 --auto" "$HELP_OUT" "switch [--auto]"
assert_has "README 的 apply 示例含 --auto" "$(cat "$ROOT/README.md")" "apply --auto"

# ---------------------------------------------------------------------- 汇总
printf '\n== 汇总 ==\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
