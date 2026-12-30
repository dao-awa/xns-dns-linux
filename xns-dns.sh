#!/usr/bin/env bash
# =============================================================================
# xns-dns.sh —— NovaXNS 原生 systemd-resolved DoT 管理器（Linux）
#
# 纯原生：只用 systemd-resolved 的 DNS-over-TLS，不安装 Docker、代理或外部二进制。
# 功能：并行 RFC 7858 DoT 测速、优选集群、写入 resolved.conf.d、快照备份、
#       死人来电开关（Dead-Man's Switch）自动回滚、定时巡检与防抖切换。
#
# 用法：  sudo ./xns-dns.sh            # 交互式中文菜单
#         sudo ./xns-dns.sh --help     # 完整帮助
#
# 项目主页：https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh
# 许可证：MIT
# =============================================================================
set -euo pipefail

XNS_VERSION="2.0.0"
XNS_RAW_URL="https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh"
XNS_INSTALL_URL="${XNS_INSTALL_URL:-$XNS_RAW_URL}"
XNS_TG_BOT_URL="https://t.me/novaxns_bot?start=login"
XNS_SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"

# -----------------------------------------------------------------------------
# 路径（全部受 XNS_ROOT 前缀控制，测试时可整体放进临时目录，绝不碰真机）
# -----------------------------------------------------------------------------
XNS_ROOT="${XNS_ROOT:-}"
XNS_ETC_DIR="${XNS_ROOT}/etc/xns-dns"
XNS_CONFIG_FILE="${XNS_ETC_DIR}/config.env"
XNS_CUSTOM_DOT="${XNS_ETC_DIR}/custom-dot.conf"
XNS_NODES_SNAPSHOT="${XNS_ETC_DIR}/nodes.snapshot"
XNS_RESOLV_CONF="${XNS_ROOT}/etc/resolv.conf"
XNS_RESOLVED_CONF="${XNS_ROOT}/etc/systemd/resolved.conf"
XNS_RESOLVED_DROPIN_DIR="${XNS_ROOT}/etc/systemd/resolved.conf.d"
XNS_RESOLVED_DROPIN="${XNS_RESOLVED_DROPIN_DIR}/99-xns-dns.conf"
XNS_NM_DROPIN_DIR="${XNS_ROOT}/etc/NetworkManager/conf.d"
XNS_NM_DROPIN="${XNS_NM_DROPIN_DIR}/99-xns-dns.conf"
XNS_BACKUP_DIR="${XNS_ROOT}/var/backups/xns-dns"
XNS_LOG_FILE="${XNS_ROOT}/var/log/xns-dns.log"
XNS_INSTALL_PATH="${XNS_ROOT}/usr/local/bin/xns-dns"
XNS_SYSTEMD_UNIT_DIR="${XNS_ROOT}/etc/systemd/system"
XNS_RESOLVED_STUB="/run/systemd/resolve/stub-resolv.conf"

# -----------------------------------------------------------------------------
# 已验证的 6 个 DoT 集群（*.nxns.link）
# -----------------------------------------------------------------------------
XNS_CLUSTER_KEYS=(hk jp us hk-kahkee hk-pro jp-pro)
declare -gA XNS_CLUSTER_PORTS=(
  [hk]="853 8853"
  [jp]="853 8853"
  [us]="853 8853"
  [hk-kahkee]="853 8853"
  [hk-pro]="853 6053"
  [jp-pro]="853 8853"
)
# 最后一档回退 IPv4 使用 RFC 5737 文档地址（服务端可能轮换，请按需替换为真实地址）。
# 仅在系统 DNS 与 DoH 引导全部失败时使用；hk-kahkee / hk-pro / jp-pro
# 没有公布回退地址，靠通配子域 at-<nick>---<tag>.<cluster>.nxns.link 实时解析。
# 也可在 ${XNS_ETC_DIR}/custom-dot.conf 或 --nodes-url 中以
# "key|ports|fallback_ip" 形式覆盖（第三列必须是真实 IPv4/IPv6）。
declare -gA XNS_CLUSTER_FALLBACK_IP=(
  [hk]="203.0.113.10"
  [jp]="198.51.100.20"
  [us]="192.0.2.30"
  [hk-kahkee]=""
  [hk-pro]=""
  [jp-pro]=""
)
declare -gA XNS_CLUSTER_TIER=(
  [hk]="Beta/Pro"
  [jp]="Global/Beta/Pro"
  [us]="Beta"
  [hk-kahkee]="Beta"
  [hk-pro]="Pro"
  [jp-pro]="Pro"
)
declare -gA XNS_CLUSTER_NODES=(
  [hk]="HK-Beta,HK1-Beta,HK2-Beta,JP-Kahkee,SG-Kahkee,HK-Raito,HK1-Pro"
  [jp]="Cloudflare,BunnyCDN,LightCDN,Fastly,JP-Beta,JP-Raito,CloudNexus,vxCDN,KR-Pro"
  [us]="US-Beta"
  [hk-kahkee]="HK-Kahkee"
  [hk-pro]="HK-Pro"
  [jp-pro]="JP-Pro"
)

# 20 个已验证 DoH 节点（用于 6h 配额查询、TG 节点差异检测与 bench --doh）
XNS_DOH_ORDER=(cloudflare bunnycdn lightcdn-basic fastly hk-beta hk1-beta hk2-beta jp-beta us-beta jp-kahkee sg-kahkee hk-kahkee hk-raito jp-raito cloudnexuscdn vxtrans hk-pro jp-pro kr-pro hk1-pro)
declare -gA XNS_DOH_NODES=(
  [cloudflare]="global.novaxns.one"
  [bunnycdn]="b.xns.one"
  [lightcdn-basic]="l.xns.one"
  [fastly]="f.xns.one"
  [hk-beta]="hk.beta.xns.one"
  [hk1-beta]="hk1.beta.xns.one"
  [hk2-beta]="hk2.beta.xns.one:5443"
  [jp-beta]="jp.beta.xns.one"
  [us-beta]="us.novaxns.one"
  [jp-kahkee]="jp.kahkee.xns.one"
  [sg-kahkee]="sg.kahkee.xns.one"
  [hk-kahkee]="hk.kahkee.xns.one"
  [hk-raito]="hk.raito.xns.one"
  [jp-raito]="jp.raito.xns.one"
  [cloudnexuscdn]="n.xns.one"
  [vxtrans]="v.xns.one"
  [hk-pro]="hk.pro.xns.one"
  [jp-pro]="jp.pro.xns.one"
  [kr-pro]="kr.pro.xns.one"
  [hk1-pro]="hk1.pro.xns.one"
)

# 公共 DoH 引导服务器（假 IP 环境下解析 at-*.nxns.link）
# 主机名与 IP 端点同时保留：主机名走系统证书校验，IP 端点做无 SNI 兜底。
XNS_DOH_BOOTSTRAP=(
  "https://dns.alidns.com/resolve"
  "https://doh.pub/dns-query"
  "https://cloudflare-dns.com/dns-query"
  "https://223.5.5.5/resolve"
  "https://1.1.1.1/dns-query"
)

# -----------------------------------------------------------------------------
# 全局选项（每个子命令开始时由 xns_parse_flags 重置）
# -----------------------------------------------------------------------------
OPT_DRY_RUN=0
OPT_JSON=0
OPT_IPV6=0
OPT_DOH=0
OPT_TAG=""
OPT_NICK=""
OPT_NODES_URL=""
OPT_GLOBAL_ROUTE=1
OPT_KEEP_BACKUPS=0
OPT_MIN_GAIN_MS=20
OPT_MIN_GAIN_PCT=25
OPT_TIMEOUT=5
OPT_LIST=0
OPT_QUIET=0
OPT_NO_BENCH=0
OPT_YES=0
OPT_AUTO=0
XNS_ARGS=()

# 凭据与状态（config.env 加载后覆盖）
XNS_NICK="${XNS_NICK:-}"
XNS_SUID_TOKEN="${XNS_SUID_TOKEN:-}"
XNS_TAG="${XNS_TAG:-}"
XNS_EXPIRY="${XNS_EXPIRY:-}"
XNS_PRIMARY_CLUSTER="${XNS_PRIMARY_CLUSTER:-}"
XNS_PRIMARY_PORT="${XNS_PRIMARY_PORT:-}"
XNS_PRIMARY_IP="${XNS_PRIMARY_IP:-}"
XNS_SECONDARY_CLUSTER="${XNS_SECONDARY_CLUSTER:-}"
XNS_SECONDARY_PORT="${XNS_SECONDARY_PORT:-}"
XNS_SECONDARY_IP="${XNS_SECONDARY_IP:-}"
XNS_LAST_SYNC="${XNS_LAST_SYNC:-}"
XNS_LAST_APPLY="${XNS_LAST_APPLY:-}"
XNS_QUOTA_LIMIT="${XNS_QUOTA_LIMIT:-}"
XNS_QUOTA_REMAINING="${XNS_QUOTA_REMAINING:-}"
XNS_PRIMARY_WARM_MS="${XNS_PRIMARY_WARM_MS:-}"

XNS_PYTHON_BIN="${XNS_PYTHON_BIN:-}"
XNS_TMP_DIR=""

# -----------------------------------------------------------------------------
# 基础 UI / 日志
# -----------------------------------------------------------------------------
if [ -t 2 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYN=$'\033[36m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_RST=""
fi

mask_secret() {
  local v="$1" n=${#1}
  if [ "$n" -le 4 ]; then printf '****'; else printf '%s****%s' "${v:0:2}" "${v: -2}"; fi
}

mask_nick() {
  local v="$1" n=${#1}
  if [ "$n" -le 2 ]; then printf '****'; else printf '%s****' "${v:0:2}"; fi
}

mask_all() {
  local s="$1"
  if [ -n "${XNS_NICK:-}" ]; then s="${s//$XNS_NICK/$(mask_secret "$XNS_NICK")}"; fi
  if [ -n "${XNS_SUID_TOKEN:-}" ]; then s="${s//$XNS_SUID_TOKEN/$(mask_secret "$XNS_SUID_TOKEN")}"; fi
  printf '%s' "$s"
}

xns_log_line() {
  local line="$1"
  line="$(mask_all "$line")"
  if [ -n "$XNS_ROOT" ]; then
    mkdir -p "$(dirname "$XNS_LOG_FILE")" 2>/dev/null || true
  fi
  if [ -d "$(dirname "$XNS_LOG_FILE")" ] && { [ -n "$XNS_ROOT" ] || [ "$(id -u 2>/dev/null || echo 1)" = "0" ]; }; then
    printf '%s %s\n' "$(date '+%F %T')" "$line" >>"$XNS_LOG_FILE" 2>/dev/null || true
  fi
}

info() { printf '%s[信息]%s %s\n' "$C_CYN" "$C_RST" "$(mask_all "$*")" >&2; }
ok()   { printf '%s[成功]%s %s\n' "$C_GRN" "$C_RST" "$(mask_all "$*")" >&2; }
warn() { printf '%s[警告]%s %s\n' "$C_YEL" "$C_RST" "$(mask_all "$*")" >&2; }
err()  { printf '%s[错误]%s %s\n' "$C_RED" "$C_RST" "$(mask_all "$*")" >&2; }
die()  { err "$*"; exit 1; }

log() { xns_log_line "[$*]"; }

xns_init_tmpdir() {
  if [ -z "$XNS_TMP_DIR" ]; then
    XNS_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xns-dns.XXXXXX")"
    # shellcheck disable=SC2064
    trap 'rm -rf "${XNS_TMP_DIR:-}"' EXIT
  fi
}

# 从 /dev/tty 读取，兼容 curl | bash 之类的管道场景
xns_read_line() {
  local __var="$1" __prompt="$2" __def="${3:-}" __value=""
  if [ -t 0 ]; then
    if [ -n "$__def" ]; then
      read -r -p "$__prompt [$__def]: " __value || true
      __value="${__value:-$__def}"
    else
      read -r -p "$__prompt" __value || true
    fi
  elif [ -r /dev/tty ]; then
    if [ -n "$__def" ]; then
      read -r -p "$__prompt [$__def]: " __value </dev/tty || true
      __value="${__value:-$__def}"
    else
      read -r -p "$__prompt" __value </dev/tty || true
    fi
  else
    read -r __value || true
    [ -n "$__value" ] || __value="$__def"
  fi
  printf -v "$__var" '%s' "$__value"
}

# 隐藏读取（口令/令牌）
xns_read_secret() {
  local __var="$1" __prompt="$2" __value=""
  if [ -t 0 ]; then
    read -rs -p "$__prompt" __value || true
  elif [ -r /dev/tty ]; then
    read -rs -p "$__prompt" __value </dev/tty || true
  else
    read -rs __value || true
  fi
  printf '\n' >&2
  printf -v "$__var" '%s' "$__value"
}

confirm() {
  local prompt="$1" ans=""
  xns_read_line ans "$prompt (y/N): "
  case "$ans" in y|Y|yes|YES|是) return 0;; *) return 1;; esac
}

# -----------------------------------------------------------------------------
# systemd / 路径辅助（全部支持 mock，便于无 root 测试）
# -----------------------------------------------------------------------------
systemctl_cmd() {
  if [ -n "${XNS_MOCK_SYSTEMCTL_BIN:-}" ]; then "$XNS_MOCK_SYSTEMCTL_BIN" "$@"; else systemctl "$@"; fi
}

resolvectl_cmd() {
  if [ -n "${XNS_MOCK_RESOLVECTL_BIN:-}" ]; then "$XNS_MOCK_RESOLVECTL_BIN" "$@"; else resolvectl "$@"; fi
}

run_cmd() {
  if [ "$OPT_DRY_RUN" = "1" ]; then printf '[dry-run] %s\n' "$*"; return 0; fi
  "$@"
}

run_systemctl() {
  if [ "$OPT_DRY_RUN" = "1" ]; then printf '[dry-run] systemctl %s\n' "$*"; return 0; fi
  systemctl_cmd "$@"
}

run_resolvectl() {
  if [ "$OPT_DRY_RUN" = "1" ]; then printf '[dry-run] resolvectl %s\n' "$*"; return 0; fi
  resolvectl_cmd "$@"
}

detect_systemd_ver() {
  local v=""
  if [ -n "${XNS_MOCK_SYSTEMD_VER:-}" ]; then
    printf '%s\n' "$XNS_MOCK_SYSTEMD_VER"
    return 0
  fi
  v="$(systemctl_cmd --version 2>/dev/null | head -n 1 | grep -oE '[0-9]+' | head -n 1 || true)"
  printf '%s\n' "${v:-0}"
}

is_root() { [ "$(id -u 2>/dev/null || echo 1)" = "0" ]; }

ensure_root_or_mock() {
  if [ -n "$XNS_ROOT" ] || is_root; then return 0; fi
  if [ "$OPT_DRY_RUN" = "1" ]; then return 0; fi
  die "需要 root 权限（请用 sudo 运行），或设置 XNS_ROOT 指向测试目录。"
}

ensure_python() {
  if [ -n "$XNS_PYTHON_BIN" ] && command -v "$XNS_PYTHON_BIN" >/dev/null 2>&1; then return 0; fi
  if command -v python3 >/dev/null 2>&1 && python3 -c 'pass' >/dev/null 2>&1; then
    XNS_PYTHON_BIN="python3"
  elif command -v python >/dev/null 2>&1 && python -c 'pass' >/dev/null 2>&1; then
    XNS_PYTHON_BIN="python"
  else
    XNS_PYTHON_BIN="python3"
    die "缺少 python3（DoT 测速与解析需要）。请先安装 python3。"
  fi
}

# -----------------------------------------------------------------------------
# 参数解析
# -----------------------------------------------------------------------------
xns_parse_flags() {
  OPT_DRY_RUN=0; OPT_JSON=0; OPT_IPV6=0; OPT_DOH=0; OPT_TAG=""; OPT_NICK=""
  OPT_NODES_URL=""; OPT_GLOBAL_ROUTE=1; OPT_KEEP_BACKUPS=0
  OPT_MIN_GAIN_MS=20; OPT_MIN_GAIN_PCT=25; OPT_TIMEOUT=5; OPT_LIST=0; OPT_QUIET=0; OPT_NO_BENCH=0; OPT_AUTO=0
  XNS_ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run)      OPT_DRY_RUN=1 ;;
      --json)         OPT_JSON=1 ;;
      --ipv6)         OPT_IPV6=1 ;;
      --doh)          OPT_DOH=1 ;;
      --no-global-route) OPT_GLOBAL_ROUTE=0 ;;
      --keep-backups) OPT_KEEP_BACKUPS=1 ;;
      --yes) OPT_YES=1 ;;
      --auto)        OPT_AUTO=1 ;;
      --list)         OPT_LIST=1 ;;
      --quiet)        OPT_QUIET=1 ;;
      --no-bench)     OPT_NO_BENCH=1 ;;
      --tag)          [ $# -ge 2 ] || die "--tag 需要参数"; OPT_TAG="$2"; shift ;;
      --nick)         [ $# -ge 2 ] || die "--nick 需要参数"; OPT_NICK="$2"; shift ;;
      --nodes-url)    [ $# -ge 2 ] || die "--nodes-url 需要参数"; OPT_NODES_URL="$2"; shift ;;
      --timeout)      [ $# -ge 2 ] || die "--timeout 需要参数"; OPT_TIMEOUT="$2"; shift ;;
      --min-gain-ms)  [ $# -ge 2 ] || die "--min-gain-ms 需要参数"; OPT_MIN_GAIN_MS="$2"; shift ;;
      --min-gain-pct) [ $# -ge 2 ] || die "--min-gain-pct 需要参数"; OPT_MIN_GAIN_PCT="$2"; shift ;;
      --) shift; while [ $# -gt 0 ]; do XNS_ARGS+=("$1"); shift; done ;;
      --version)      printf '%s\n' "$XNS_VERSION"; exit 0 ;;
      --help) usage; exit 0 ;;
      -*) die "未知选项: $1" ;;
      *) XNS_ARGS+=("$1") ;;
    esac
    shift
  done
}

sanitize_tag() {
  local t=""
  t="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | cut -c1-32)"
  t="${t#-}"; t="${t%-}"
  [ -n "$t" ] || t="linux"
  printf '%s' "$t"
}

sanitize_token() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-'
}

default_tag() {
  local h=""
  h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo linux)"
  sanitize_tag "$h"
}

clean_nick() {
  local n="$1"
  n="${n#@}"
  printf '%s' "$n" | tr -cd 'A-Za-z0-9'
}

valid_nick() { [[ "$1" =~ ^[A-Za-z0-9]{8}$ ]]; }
valid_suid() { [[ "$1" =~ ^[A-Za-z0-9]{11}$ ]]; }

# -----------------------------------------------------------------------------
# 配置读写
# -----------------------------------------------------------------------------
load_config() {
  XNS_NICK="${XNS_NICK:-}"; XNS_SUID_TOKEN="${XNS_SUID_TOKEN:-}"; XNS_TAG="${XNS_TAG:-}"
  if [ -f "$XNS_CONFIG_FILE" ]; then
    # 配置文件由本脚本以 600 权限生成，仅含 XNS_* 变量
    set -a
    # shellcheck disable=SC1090
    . "$XNS_CONFIG_FILE"
    set +a
  fi
}

save_config() {
  mkdir -p "$XNS_ETC_DIR"
  local old_umask tmp
  old_umask="$(umask)"
  umask 077
  tmp="$(mktemp "$XNS_ETC_DIR/.config.env.XXXXXX")"
  {
    printf '# xns-dns 配置（自动生成，含凭据，权限 600，请勿外传）\n'
    printf "XNS_CONFIG_VERSION='%s'\n" "$XNS_VERSION"
    printf "XNS_NICK='%s'\n" "$(sanitize_token "$XNS_NICK")"
    printf "XNS_SUID_TOKEN='%s'\n" "$(sanitize_token "$XNS_SUID_TOKEN")"
    printf "XNS_TAG='%s'\n" "$(sanitize_token "$XNS_TAG")"
    printf "XNS_EXPIRY='%s'\n" "$(sanitize_token "$XNS_EXPIRY")"
    printf "XNS_PRIMARY_CLUSTER='%s'\n" "$(sanitize_token "$XNS_PRIMARY_CLUSTER")"
    printf "XNS_PRIMARY_PORT='%s'\n" "$(sanitize_token "$XNS_PRIMARY_PORT")"
    printf "XNS_PRIMARY_IP='%s'\n" "$(sanitize_token "$XNS_PRIMARY_IP")"
    printf "XNS_SECONDARY_CLUSTER='%s'\n" "$(sanitize_token "$XNS_SECONDARY_CLUSTER")"
    printf "XNS_SECONDARY_PORT='%s'\n" "$(sanitize_token "$XNS_SECONDARY_PORT")"
    printf "XNS_SECONDARY_IP='%s'\n" "$(sanitize_token "$XNS_SECONDARY_IP")"
    printf "XNS_LAST_SYNC='%s'\n" "$(sanitize_token "$XNS_LAST_SYNC")"
    printf "XNS_LAST_APPLY='%s'\n" "$(sanitize_token "$XNS_LAST_APPLY")"
    printf "XNS_QUOTA_LIMIT='%s'\n" "$(sanitize_token "$XNS_QUOTA_LIMIT")"
    printf "XNS_QUOTA_REMAINING='%s'\n" "$(sanitize_token "$XNS_QUOTA_REMAINING")"
    printf "XNS_PRIMARY_WARM_MS='%s'\n" "$(sanitize_token "$XNS_PRIMARY_WARM_MS")"
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$XNS_CONFIG_FILE"
  umask "$old_umask"
  log "配置已保存到 $XNS_CONFIG_FILE（权限 600）"
}

# -----------------------------------------------------------------------------
# 凭据输入解析（4 合 1）
#  1) TG 魔法登录链接 dash.xns.one/Account/Login?...
#  2) @NickID / 8 位 NickID / tls://at-... DoT 地址
#  3) 完整 DoH 地址 https://.../@nick/... 或 https://.../<11位 SUID>/...
#  4) 11 位 SUID 令牌
# -----------------------------------------------------------------------------
parse_credential_input() {
  local input="$1"
  input="$(printf '%s' "$input" | tr -d '[:space:]')"
  [ -n "$input" ] || die "凭据输入为空。"

  case "$input" in
    *dash.xns.one*Account/Login*|*dash.xns.one*/Account/Login*)
      sync_from_login_url "$input"
      return 0
      ;;
    tls://*)
      local host
      host="${input#tls://}"
      host="${host%%/*}"
      host="${host%%:*}"
      if [[ "$host" =~ ^at-([A-Za-z0-9]{8})(---([a-z0-9-]{1,32}))?\.([a-z0-9-]+)\.nxns\.link$ ]]; then
        XNS_NICK="${BASH_REMATCH[1]}"
        [ -n "${BASH_REMATCH[3]:-}" ] && XNS_TAG="$(sanitize_tag "${BASH_REMATCH[3]}")"
        info "已识别 DoT 地址：节点 ${BASH_REMATCH[4]}，NickID $(mask_secret "$XNS_NICK")"
        return 0
      fi
      die "无法解析 DoT 地址：$input"
      ;;
    https://*)
      local rest
      rest="${input#https://}"
      if [[ "$rest" =~ /@([A-Za-z0-9]{8})/ ]]; then
        XNS_NICK="${BASH_REMATCH[1]}"
        info "已识别 DoH 地址中的 NickID：$(mask_secret "$XNS_NICK")"
        return 0
      fi
      if [[ "$rest" =~ /([A-Za-z0-9]{11})/ ]]; then
        XNS_SUID_TOKEN="${BASH_REMATCH[1]}"
        info "已识别 DoH 地址中的 SUID 令牌：$(mask_secret "$XNS_SUID_TOKEN")"
        return 0
      fi
      die "无法从 DoH 地址中提取 NickID 或 SUID：$input"
      ;;
    @*)
      XNS_NICK="$(clean_nick "$input")"
      valid_nick "$XNS_NICK" || die "NickID 格式错误：应为 8 位字母数字。"
      return 0
      ;;
  esac

  local tok
  tok="$(printf '%s' "$input" | tr -cd 'A-Za-z0-9')"
  if [ "$tok" != "$input" ]; then
    die "无法识别的凭据格式。支持：TG 登录链接 / @NickID / tls:// 地址 / DoH 地址 / 11 位 SUID。TG 一键登录：${XNS_TG_BOT_URL}"
  fi
  if valid_nick "$tok"; then
    XNS_NICK="$tok"
    info "已识别 NickID：$(mask_secret "$XNS_NICK")"
    return 0
  fi
  if valid_suid "$tok"; then
    XNS_SUID_TOKEN="$tok"
    info "已识别 SUID 令牌：$(mask_secret "$XNS_SUID_TOKEN")"
    return 0
  fi
  die "无法识别的凭据：长度 $(printf '%s' "$tok" | wc -c)（需 8 位 NickID 或 11 位 SUID）。"
}

# TG 魔法登录链接：只提取长期凭据；绝不保存登录 URL / Cookie / JWT
sync_from_login_url() {
  local url="$1" tmp_cookie tmp_html host="" suid="" nick="" expiry="" nodes=""
  ensure_python
  command -v curl >/dev/null 2>&1 || die "缺少 curl，无法同步 TG 登录链接。"
  tmp_cookie="$(mktemp "${TMPDIR:-/tmp}/xns-cookie.XXXXXX")"
  tmp_html="$(mktemp "${TMPDIR:-/tmp}/xns-login.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp_cookie' '$tmp_html'" RETURN

  info "正在通过 TG 魔法链接登录（Cookie 仅存在于临时文件，结束即删）..."
  if [ -n "${XNS_MOCK_LOGIN_HTML:-}" ]; then
    # 测试桩：直接使用本地 SSR HTML，完全不发网络请求
    [ -r "$XNS_MOCK_LOGIN_HTML" ] || die "测试桩文件不可读：$XNS_MOCK_LOGIN_HTML"
    cp "$XNS_MOCK_LOGIN_HTML" "$tmp_html"
  elif ! curl -fsSL --max-time 30 --retry 1 -c "$tmp_cookie" -b "$tmp_cookie" "$url" -o "$tmp_html"; then
    rm -f "$tmp_cookie" "$tmp_html"
    die "登录链接请求失败（可能已过期，请在 TG 重新获取：${XNS_TG_BOT_URL}）。"
  fi

  suid="$(grep -oE 'https://[A-Za-z0-9.-]+/[A-Za-z0-9]{11}/dns-query' "$tmp_html" 2>/dev/null | head -n 1 | sed -E 's#.*/([A-Za-z0-9]{11})/dns-query#\1#' || true)"
  host="$(grep -oE 'https://[A-Za-z0-9.-]+/[A-Za-z0-9]{11}/dns-query' "$tmp_html" 2>/dev/null | head -n 1 | sed -E 's#https://([^/]+)/.*#\1#' || true)"
  nick="$(grep -oE '/@[A-Za-z0-9]{8}/dns-query' "$tmp_html" 2>/dev/null | head -n 1 | sed -E 's#/@([A-Za-z0-9]{8})/dns-query#\1#' || true)"
  if [ -z "$nick" ]; then
    nick="$(grep -oE 'at-[A-Za-z0-9]{8}[.-]' "$tmp_html" 2>/dev/null | head -n 1 | sed -E 's/^at-([A-Za-z0-9]{8}).*/\1/' || true)"
  fi
  expiry="$(grep -oE '20[0-9]{2}-[0-9]{2}-[0-9]{2}' "$tmp_html" 2>/dev/null | sort -u | tail -n 1 || true)"
  nodes="$(grep -oE '<option value="[^"]*">[^<]+</option>' "$tmp_html" 2>/dev/null | sed -E 's#<option value="[^"]*">([^<]+)</option>#\1#' || true)"

  [ -n "$host" ] && info "登录成功，节点域名：$host"
  [ -n "$suid" ] && XNS_SUID_TOKEN="$suid"
  [ -n "$nick" ] && XNS_NICK="$nick"
  [ -n "$expiry" ] && XNS_EXPIRY="$expiry"
  XNS_LAST_SYNC="$(date '+%F %T')"

  # TG <option> 节点差异检测（用于发现新增/下线节点）
  if [ -n "$nodes" ]; then
    mkdir -p "$XNS_ETC_DIR"
    if [ -f "$XNS_NODES_SNAPSHOT" ]; then
      local added removed
      added="$(comm -13 <(sort "$XNS_NODES_SNAPSHOT") <(printf '%s\n' "$nodes" | sort) 2>/dev/null || true)"
      removed="$(comm -23 <(sort "$XNS_NODES_SNAPSHOT") <(printf '%s\n' "$nodes" | sort) 2>/dev/null || true)"
      [ -n "$added" ] && info "TG 节点新增：$(printf '%s' "$added" | tr '\n' ' ')"
      [ -n "$removed" ] && warn "TG 节点下线：$(printf '%s' "$removed" | tr '\n' ' ')"
    fi
    printf '%s\n' "$nodes" | sort -u >"$XNS_NODES_SNAPSHOT"
    chmod 600 "$XNS_NODES_SNAPSHOT" 2>/dev/null || true
  fi

  rm -f "$tmp_cookie" "$tmp_html"

  if [ -z "$XNS_NICK" ] && [ -z "$XNS_SUID_TOKEN" ]; then
    die "登录成功但未在页面中识别到 NickID / SUID，请把完整页面内容反馈给开发者。"
  fi
  if [ -z "$XNS_NICK" ]; then
    warn "只拿到 11 位 SUID 令牌：DoH 可用，但原生 DoT 需要 @NickID。提示：可在 Telegram 打开 ${XNS_TG_BOT_URL} 一键获取登录链接并粘贴。"
  fi
  save_config
  ok "账号同步完成。到期时间：${XNS_EXPIRY:-未知}"
}

# -----------------------------------------------------------------------------
# DoH 辅助（配额 / 引导解析）
# -----------------------------------------------------------------------------
doh_path() {
  if [ -n "$XNS_SUID_TOKEN" ] && valid_suid "$XNS_SUID_TOKEN"; then
    printf '/%s/dns-query' "$XNS_SUID_TOKEN"
  elif [ -n "$XNS_NICK" ] && valid_nick "$XNS_NICK"; then
    printf '/@%s/dns-query' "$XNS_NICK"
  else
    printf '/dns-query'
  fi
}

# 查询 6 小时限速配额，输出 "limit|remaining"（无则空）
query_doh_quota() {
  local host="${1:-${XNS_DOH_NODES[cloudflare]}}" headers path
  command -v curl >/dev/null 2>&1 || { printf ''; return 0; }
  path="$(doh_path)"
  headers="$(curl -sS --max-time 8 -D - -o /dev/null \
      -H 'Accept: application/dns-json' \
      "https://${host}${path}?name=example.com&type=A" 2>/dev/null | tr -d '\r' || true)"
  local limit remaining
  limit="$(printf '%s\n' "$headers" | grep -i '^x-rate-limit-limit:' | head -n 1 | awk '{print $2}' || true)"
  remaining="$(printf '%s\n' "$headers" | grep -i '^x-rate-limit-remaining:' | head -n 1 | awk '{print $2}' || true)"
  if [ -n "$limit" ] || [ -n "$remaining" ]; then
    printf '%s|%s\n' "${limit:-?}" "${remaining:-?}"
  fi
}

cmd_sync() {
  xns_parse_flags "$@"
  load_config
  local input="${XNS_ARGS[0]:-}"
  if [ -n "$input" ]; then
    parse_credential_input "$input"
    save_config
  elif [ -z "$XNS_NICK" ] && [ -z "$XNS_SUID_TOKEN" ]; then
    xns_read_line input "请粘贴 TG 登录链接 / @NickID / DoH 地址 / 11 位 SUID: "
    parse_credential_input "$input"
    save_config
  fi

  local quota
  quota="$(query_doh_quota || true)"
  if [ -n "$quota" ]; then
    XNS_QUOTA_LIMIT="${quota%%|*}"
    XNS_QUOTA_REMAINING="${quota##*|}"
    XNS_LAST_SYNC="$(date '+%F %T')"
    save_config
    info "6 小时 DoH 配额：剩余 ${XNS_QUOTA_REMAINING} / 上限 ${XNS_QUOTA_LIMIT}"
  else
    warn "未能获取 DoH 配额（网络或凭据问题）。"
  fi

  if [ -z "$XNS_NICK" ]; then
    warn "当前只有 SUID 令牌：DoH 可用，DoT 需要 @NickID。"
  fi
  ok "同步完成。"
}

# -----------------------------------------------------------------------------
# 假 IP 防护 + 实时 IP 解析（系统解析 → DoH 引导 → 官方回退）
# -----------------------------------------------------------------------------
xns_resolve_all() {
  local items="$1" fallbacks="$2"
  ensure_python
  XNS_R_ITEMS="$items" XNS_R_FALLBACKS="$fallbacks" XNS_R_IPV6="$OPT_IPV6" \
  XNS_R_TIMEOUT="4" XNS_R_BOOTSTRAP="${XNS_DOH_BOOTSTRAP[*]}" \
  XNS_R_WILD_PREFIX="at-${XNS_NICK:-probe}---${XNS_TAG:-xns}" \
  "$XNS_PYTHON_BIN" - <<'PY_IPC'
import ipaddress, json, os, socket, ssl, sys, urllib.request

# NovaXNS 的权威 DNS 只在通配子域 *.<cluster>.nxns.link 上发布 A/AAAA，
# 裸 <cluster>.nxns.link 返回 NOERROR/NODATA（ANCOUNT=0），因此解析前
# 一律补上 at-<nick>---<tag>. 前缀，绝不解析裸集群域名。
wild_prefix = os.environ.get("XNS_R_WILD_PREFIX", "at-probe---xns")

items = []
for line in os.environ.get("XNS_R_ITEMS", "").splitlines():
    if "|" in line:
        k, h = line.split("|", 1)
        k, h = k.strip(), h.strip()
        if h and not h.startswith("at-"):
            h = "%s.%s" % (wild_prefix, h)
        items.append((k, h))

fallbacks = {}
for line in os.environ.get("XNS_R_FALLBACKS", "").splitlines():
    if "|" in line:
        k, v = line.split("|", 1)
        fallbacks[k.strip()] = v.strip()

ipv6 = os.environ.get("XNS_R_IPV6") == "1"
timeout = float(os.environ.get("XNS_R_TIMEOUT", "4"))
bootstrap = os.environ.get("XNS_R_BOOTSTRAP", "").split()

BAD4 = [ipaddress.ip_network(n) for n in (
    "198.18.0.0/15", "127.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10",
    "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "0.0.0.0/8",
)]
BAD6 = [ipaddress.ip_network(n) for n in ("::1/128", "fc00::/7", "fe80::/10")]

def bad_ip(value):
    try:
        addr = ipaddress.ip_address(value)
    except ValueError:
        return True
    if addr.is_multicast or addr.is_unspecified:
        return True
    nets = BAD6 if addr.version == 6 else BAD4
    return any(addr in net for net in nets)

def via_system(host):
    fam = socket.AF_INET6 if ipv6 else socket.AF_INET
    try:
        infos = socket.getaddrinfo(host, 443, fam, socket.SOCK_STREAM)
    except OSError:
        return []
    out = []
    for info in infos:
        ip = info[4][0]
        if not bad_ip(ip) and ip not in out:
            out.append(ip)
    return out

def via_doh(host):
    qtype = "AAAA" if ipv6 else "A"
    for base in bootstrap:
        sep = "&" if "?" in base else "?"
        url = "%s%sname=%s&type=%s" % (base, sep, host, qtype)
        req = urllib.request.Request(url, headers={
            "Accept": "application/dns-json",
            "User-Agent": "xns-dns/2.0",
        })
        for ctx in (ssl.create_default_context(), ssl._create_unverified_context()):
            try:
                with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
                    data = json.loads(resp.read().decode("utf-8", "replace"))
            except Exception:
                continue
            if data.get("Status") != 0:
                break
            ips = []
            for ans in data.get("Answer") or []:
                d = str(ans.get("data", "")).strip()
                try:
                    ipaddress.ip_address(d)
                except ValueError:
                    continue
                if not bad_ip(d) and d not in ips:
                    ips.append(d)
            if ips:
                return ips
            break
    return []

for key, host in items:
    ips = via_system(host) or via_doh(host)
    if not ips:
        fb = fallbacks.get(key, "").strip()
        if fb and fb not in ("-", "none") and not bad_ip(fb):
            ips = [fb]
    print("%s|%s" % (key, ips[0] if ips else ""))
PY_IPC
}

cluster_host() { printf '%s.nxns.link' "$1"; }
cluster_ports() { printf '%s' "${XNS_CLUSTER_PORTS[$1]:-853}"; }
cluster_fallback_ip() { printf '%s' "${XNS_CLUSTER_FALLBACK_IP[$1]:-}"; }

# 从 custom-dot.conf / --nodes-url 读取自定义节点：每行 key|ports|fallback_ip
load_custom_targets() {
  local src="" line key ports fb
  if [ -n "$OPT_NODES_URL" ]; then
    command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载 --nodes-url。"
    xns_init_tmpdir
    src="${XNS_TMP_DIR}/nodes-url.txt"
    curl -fsSL --max-time 15 "$OPT_NODES_URL" -o "$src" || die "下载自定义节点列表失败：$OPT_NODES_URL"
  elif [ -f "$XNS_CUSTOM_DOT" ]; then
    src="$XNS_CUSTOM_DOT"
  else
    return 0
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '\r' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    [ -n "$line" ] || continue
    IFS='|' read -r key ports fb <<<"$line"
    key="$(printf '%s' "$key" | tr -cd 'a-z0-9-')"
    [ -n "$key" ] || continue
    if [[ " ${XNS_CLUSTER_KEYS[*]} " != *" $key "* ]]; then
      XNS_CLUSTER_KEYS+=("$key")
    fi
    XNS_CLUSTER_PORTS[$key]="${ports:-853 8853}"
    XNS_CLUSTER_FALLBACK_IP[$key]="${fb:-}"
    XNS_CLUSTER_TIER[$key]="${XNS_CLUSTER_TIER[$key]:-custom}"
    XNS_CLUSTER_NODES[$key]="${XNS_CLUSTER_NODES[$key]:-custom}"
  done <"$src"
  info "已加载自定义节点配置：$src"
}

# -----------------------------------------------------------------------------
# DoT 基准测试（内嵌 python3，并行 RFC 7858）
# -----------------------------------------------------------------------------
build_dot_targets() {
  local keys=("$@") items="" fallbacks="" key host ports port
  local -A ips=()
  for key in "${keys[@]}"; do
    items+="${key}|$(cluster_host "$key")"$'\n'
    fallbacks+="${key}|$(cluster_fallback_ip "$key")"$'\n'
  done
  while IFS='|' read -r key ip; do
    if [ -n "$key" ]; then ips["$key"]="$ip"; fi
  done < <(xns_resolve_all "$items" "$fallbacks")
  local targets=""
  for key in "${keys[@]}"; do
    ports="$(cluster_ports "$key")"
    for port in $ports; do
      targets+="${key}|${port}|${ips[$key]:-}"$'\n'
    done
  done
  printf '%s' "$targets"
}

xns_bench_dot() {
  local targets="$1" json_out="$2"
  if [ -n "${XNS_MOCK_BENCH_JSON:-}" ]; then
    [ -r "$XNS_MOCK_BENCH_JSON" ] || die "测试桩文件不可读：$XNS_MOCK_BENCH_JSON"
    mkdir -p "$(dirname "$json_out")"
    cp "$XNS_MOCK_BENCH_JSON" "$json_out"
    return 0
  fi
  ensure_python
  XNS_B_TARGETS="$targets" XNS_B_NICK="$XNS_NICK" XNS_B_TAG="$XNS_TAG" \
  XNS_B_MASK_NICK="$(mask_nick "$XNS_NICK")" XNS_B_TIMEOUT="$OPT_TIMEOUT" \
  XNS_B_JSON_OUT="$json_out" XNS_B_QUIET="$OPT_QUIET" XNS_B_JSON_ONLY="$OPT_JSON" \
  "$XNS_PYTHON_BIN" - <<'PY_BENCH'
import datetime, json, os, socket, ssl, struct, sys, time
from concurrent.futures import ThreadPoolExecutor

nick = os.environ.get("XNS_B_NICK", "")
tag = os.environ.get("XNS_B_TAG", "")
mask_nick = os.environ.get("XNS_B_MASK_NICK", "****")
timeout = float(os.environ.get("XNS_B_TIMEOUT", "5"))
json_out = os.environ.get("XNS_B_JSON_OUT", "")
quiet = os.environ.get("XNS_B_QUIET") == "1"
json_only = os.environ.get("XNS_B_JSON_ONLY") == "1"

targets = []
for line in os.environ.get("XNS_B_TARGETS", "").splitlines():
    parts = line.split("|")
    if len(parts) != 3:
        continue
    cluster, port, ip = parts
    targets.append((cluster, int(port), ip))

def qpacket(qname="example.com"):
    labels = b"".join(bytes([len(x)]) + x.encode() for x in qname.split(".")) + b"\x00"
    payload = struct.pack("!HHHHHH", 0x4D58, 0x0100, 1, 0, 0, 0) + labels + struct.pack("!HH", 1, 1)
    # RFC 7858：TCP 承载的 DNS 消息必须先加 2 字节无符号大端长度前缀
    return struct.pack("!H", len(payload)) + payload

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("EOF")
        buf += chunk
    return buf

def read_dot_response(tls, txid):
    # RFC 7858：先读 2 字节长度头，再精确读取消息体，不等待 EOF
    msg_len = struct.unpack("!H", recv_exact(tls, 2))[0]
    resp = recv_exact(tls, msg_len)
    if len(resp) < 12:
        raise ValueError("truncated DNS response")
    rid = struct.unpack("!H", resp[:2])[0]
    if rid != txid:
        raise ValueError("transaction id mismatch")
    rcode = resp[3] & 0x0F
    ancount = struct.unpack("!H", resp[6:8])[0]
    return rcode, ancount

def cert_days(cert):
    if not cert:
        return None
    not_after = cert.get("notAfter")
    if not not_after:
        return None
    try:
        exp = datetime.datetime.strptime(not_after, "%b %d %H:%M:%S %Y %Z")
    except ValueError:
        return None
    exp = exp.replace(tzinfo=datetime.timezone.utc)
    now = datetime.datetime.now(datetime.timezone.utc)
    return (exp - now).days

def probe(cluster, port, ip):
    sni = "at-%s---%s.%s.nxns.link" % (nick, tag, cluster)
    sni_show = "at-%s---%s.%s.nxns.link" % (mask_nick, tag, cluster)
    res = {
        "cluster": cluster, "port": port, "ip": ip, "sni": sni_show,
        "ok": False, "error": "", "rcode": None, "ancount": None,
        "cold_ms": None, "warm_ms": None, "min_ms": None,
        "cert_days": None, "tls": "",
    }
    if not ip:
        res["error"] = "DNS_FAIL"
        return res

    ctx = ssl.create_default_context()
    # 最低 TLS 1.2：服务端支持时会自动协商到 TLS 1.3，但不拒绝 TLS 1.2 节点。
    # 证书校验必须保持 CERT_REQUIRED + check_hostname（jp-pro:8853 过期证书要被抓出）。
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    if not ctx.cert_store_stats().get("x509_ca", 0):
        for _ca in ("/etc/ssl/certs/ca-certificates.crt",
                    "/etc/pki/tls/certs/ca-bundle.crt",
                    "/etc/ssl/cert.pem"):
            try:
                ctx.load_verify_locations(cafile=_ca)
                break
            except Exception:
                continue
    sock = None
    tls = None
    try:
        t0 = time.monotonic()
        sock = socket.create_connection((ip, port), timeout=timeout)
        tls = ctx.wrap_socket(sock, server_hostname=sni)
        res["cold_ms"] = round((time.monotonic() - t0) * 1000, 1)
        res["tls"] = tls.version() or ""
        res["cert_days"] = cert_days(tls.getpeercert())

        query = qpacket()
        txid = struct.unpack("!H", query[2:4])[0]
        rtts, rcodes, ancs = [], [], []
        for _ in range(3):
            t1 = time.monotonic()
            try:
                tls.sendall(query)
                rcode, an = read_dot_response(tls, txid)
            except (ConnectionError, ssl.SSLError):
                # 服务器在单次查询后关闭连接：在同一目标上重连后重试
                try:
                    tls.close()
                except Exception:
                    pass
                sock = socket.create_connection((ip, port), timeout=timeout)
                tls = ctx.wrap_socket(sock, server_hostname=sni)
                t1 = time.monotonic()
                tls.sendall(query)
                rcode, an = read_dot_response(tls, txid)
            rtts.append((time.monotonic() - t1) * 1000)
            rcodes.append(rcode)
            ancs.append(an)
        res["warm_ms"] = round(sum(rtts) / len(rtts), 1)
        res["min_ms"] = round(min(rtts), 1)
        res["rcode"] = rcodes[-1]
        res["ancount"] = ancs[-1]
        if all(r == 0 for r in rcodes) and all(a >= 1 for a in ancs):
            res["ok"] = True
        elif 9 in rcodes:
            res["error"] = "NOTAUTH"
        else:
            res["error"] = "RCODE_%s" % rcodes[-1]
    except ssl.SSLCertVerificationError as exc:
        reason = getattr(exc, "verify_message", None) or str(exc)
        res["error"] = "CERT_ERR: " + reason
    except (socket.timeout, TimeoutError):
        res["error"] = "TIMEOUT"
    except ssl.SSLError as exc:
        res["error"] = "TLS_ERR: " + str(exc)
    except ConnectionRefusedError:
        res["error"] = "REFUSED"
    except OSError as exc:
        res["error"] = "NET_ERR: " + str(exc)
    except Exception as exc:  # noqa: BLE001
        res["error"] = "ERR: " + str(exc)
    finally:
        try:
            if tls is not None:
                tls.close()
            elif sock is not None:
                sock.close()
        except Exception:
            pass
    return res

results = []
if targets:
    with ThreadPoolExecutor(max_workers=min(32, max(1, len(targets)))) as pool:
        futures = [pool.submit(probe, c, p, ip) for c, p, ip in targets]
        for fut in futures:
            results.append(fut.result())

if json_out:
    with open(json_out, "w", encoding="utf-8") as fh:
        json.dump(results, fh, ensure_ascii=False, indent=1)

if not json_only and not quiet:
    header = "%-6s %-10s %-5s %-16s %10s %10s %8s %8s %s" % (
        "状态", "集群", "端口", "IP", "冷握手ms", "平均ms", "RCODE", "证书天", "错误")
    print(header)
    print("-" * 118)
    for r in results:
        status = "OK" if r["ok"] else "失败"
        print("%-6s %-10s %-5s %-16s %10s %10s %8s %8s %s" % (
            status, r["cluster"], r["port"], r["ip"] or "-",
            r["cold_ms"] if r["cold_ms"] is not None else "-",
            r["warm_ms"] if r["warm_ms"] is not None else "-",
            r["rcode"] if r["rcode"] is not None else "-",
            r["cert_days"] if r["cert_days"] is not None else "-",
            r["error"] or ""))
    healthy = [r for r in results if r["ok"]]
    bad_cert = ["%s:%s" % (r["cluster"], r["port"]) for r in results
                if str(r["error"]).startswith("CERT_ERR")]
    notauth = ["%s:%s" % (r["cluster"], r["port"]) for r in results
               if r["error"] == "NOTAUTH"]
    print("-" * 118)
    print("汇总：健康 %d/%d" % (len(healthy), len(results)))
    if notauth:
        print("NOTAUTH（RCODE=9，凭据无效或未授权）：" + ", ".join(notauth))
    if bad_cert:
        print("已剔除（证书错误）：" + ", ".join(bad_cert))
    for r in results:
        if r["error"].startswith("CERT_ERR") and r["cert_days"] is not None:
            print("  证书剩余 %s 天：%s:%s" % (r["cert_days"], r["cluster"], r["port"]))
PY_BENCH
}

# -----------------------------------------------------------------------------
# 从 bench JSON 选取主/备节点（备选优先不同集群；过滤系统不支持的端口）
# -----------------------------------------------------------------------------
xns_select_from_json() {
  local json_file="$1" allowed_ports="$2" cur_cluster="${3:-}" cur_port="${4:-}"
  ensure_python
  XNS_SEL_JSON="$json_file" XNS_SEL_PORTS="$allowed_ports" \
  XNS_SEL_CUR_CLUSTER="$cur_cluster" XNS_SEL_CUR_PORT="$cur_port" \
  "$XNS_PYTHON_BIN" - <<'PY_SELECT'
import json, os

with open(os.environ["XNS_SEL_JSON"], encoding="utf-8") as fh:
    data = json.load(fh)
allowed = set(os.environ.get("XNS_SEL_PORTS", "853").split())
cur_cluster = os.environ.get("XNS_SEL_CUR_CLUSTER", "")
cur_port = os.environ.get("XNS_SEL_CUR_PORT", "")

healthy = [r for r in data if r.get("ok") and str(r.get("port")) in allowed]
healthy.sort(key=lambda r: (r.get("warm_ms") or 9e9, r.get("cold_ms") or 9e9))

primary = healthy[0] if healthy else None
secondary = None
if primary is not None:
    for r in healthy[1:]:
        if r["cluster"] != primary["cluster"]:
            secondary = r
            break
    if secondary is None and len(healthy) > 1:
        secondary = healthy[1]

if primary is not None:
    print("PRIMARY|%s|%s|%s|%s" % (primary["cluster"], primary["port"], primary["ip"], primary["warm_ms"]))
if secondary is not None:
    print("SECONDARY|%s|%s|%s|%s" % (secondary["cluster"], secondary["port"], secondary["ip"], secondary["warm_ms"]))

current = None
for r in data:
    if str(r.get("cluster")) == cur_cluster and str(r.get("port")) == str(cur_port):
        current = r
        break
if current is not None:
    print("CURRENT|%s|%s|%s|%s" % (
        current["cluster"], current["port"], 1 if current.get("ok") else 0,
        current.get("warm_ms") if current.get("warm_ms") is not None else "-"))
PY_SELECT
}

# -----------------------------------------------------------------------------
# DoH 基准（20 节点，Accept: application/dns-json）
# -----------------------------------------------------------------------------
xns_bench_doh() {
  local lines="" key
  ensure_python
  for key in "${XNS_DOH_ORDER[@]}"; do
    lines+="${key}|${XNS_DOH_NODES[$key]}"$'\n'
  done
  local path
  path="$(doh_path)"
  XNS_DH_NODES="$lines" XNS_DH_PATH="$path" XNS_DH_TIMEOUT="$OPT_TIMEOUT" \
  XNS_DH_JSON_ONLY="$OPT_JSON" XNS_DH_QUIET="$OPT_QUIET" \
  "$XNS_PYTHON_BIN" - <<'PY_DOH'
import json, os, ssl, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

nodes = []
for line in os.environ.get("XNS_DH_NODES", "").splitlines():
    if "|" in line:
        name, host = line.split("|", 1)
        nodes.append((name.strip(), host.strip()))

path = os.environ.get("XNS_DH_PATH", "/dns-query")
timeout = float(os.environ.get("XNS_DH_TIMEOUT", "5"))
json_only = os.environ.get("XNS_DH_JSON_ONLY") == "1"
quiet = os.environ.get("XNS_DH_QUIET") == "1"
ctx = ssl.create_default_context()

def probe(name, host):
    url = "https://%s%s?name=example.com&type=A" % (host, path)
    req = urllib.request.Request(url, headers={
        "Accept": "application/dns-json",
        "User-Agent": "xns-dns/2.0",
    })
    res = {"name": name, "host": host, "ok": False, "http": None, "ms": None,
           "remaining": "", "limit": "", "status": None, "error": ""}
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            body = resp.read()
            res["http"] = resp.status
            res["remaining"] = resp.headers.get("X-Rate-Limit-Remaining", "") or ""
            res["limit"] = resp.headers.get("X-Rate-Limit-Limit", "") or ""
        res["ms"] = round((time.monotonic() - t0) * 1000, 1)
        data = json.loads(body.decode("utf-8", "replace"))
        res["status"] = data.get("Status")
        if res["http"] == 200 and data.get("Status") == 0:
            res["ok"] = True
        else:
            res["error"] = "HTTP_%s/STATUS_%s" % (res["http"], data.get("Status"))
    except urllib.error.HTTPError as exc:
        res["http"] = exc.code
        res["error"] = "HTTP_%s" % exc.code
    except Exception as exc:  # noqa: BLE001
        res["error"] = "ERR: %s" % exc
    return res

results = []
with ThreadPoolExecutor(max_workers=min(20, max(1, len(nodes)))) as pool:
    results = list(pool.map(lambda n: probe(*n), nodes))

if not json_only and not quiet:
    print("%-6s %-16s %-28s %10s %12s %-10s %s" % (
        "状态", "节点", "主机", "耗时ms", "剩余配额", "HTTP", "错误"))
    print("-" * 110)
    for r in results:
        print("%-6s %-16s %-28s %10s %12s %-10s %s" % (
            "OK" if r["ok"] else "失败", r["name"], r["host"],
            r["ms"] if r["ms"] is not None else "-",
            r["remaining"] or "-", r["http"] or "-", r["error"]))
    okd = sum(1 for r in results if r["ok"])
    print("-" * 110)
    print("DoH 汇总：健康 %d/%d" % (okd, len(results)))
elif json_only:
    print(json.dumps(results, ensure_ascii=False))
PY_DOH
}

# -----------------------------------------------------------------------------
# 备份快照 / 恢复
# -----------------------------------------------------------------------------
create_backup_snapshot() {
  local ts dir
  ts="$(date '+%Y%m%d-%H%M%S')"
  dir="${XNS_BACKUP_DIR}/${ts}"
  if [ "$OPT_DRY_RUN" = "1" ]; then
    printf '[dry-run] mkdir -p %s\n' "$dir"
    printf '%s' "$dir"
    return 0
  fi
  mkdir -p "$dir/resolved.conf.d" "$dir/nm"

  # /etc/resolv.conf：内容 + 符号链接目标 + 不可变标志
  if [ -L "$XNS_RESOLV_CONF" ]; then
    readlink "$XNS_RESOLV_CONF" >"$dir/resolv.conf.symlink" 2>/dev/null || echo "?" >"$dir/resolv.conf.symlink"
  else
    echo "regular-file" >"$dir/resolv.conf.symlink"
  fi
  if [ -e "$XNS_RESOLV_CONF" ]; then
    cp -a "$XNS_RESOLV_CONF" "$dir/resolv.conf" 2>/dev/null || true
    echo 1 >"$dir/resolv.conf.existed"
  else
    echo 0 >"$dir/resolv.conf.existed"
  fi
  if command -v lsattr >/dev/null 2>&1 && [ -e "$XNS_RESOLV_CONF" ]; then
    if lsattr -d "$XNS_RESOLV_CONF" 2>/dev/null | awk '{print $1}' | grep -q 'i'; then
      echo 1 >"$dir/resolv.conf.immutable"
    else
      echo 0 >"$dir/resolv.conf.immutable"
    fi
  else
    echo 0 >"$dir/resolv.conf.immutable"
  fi

  if [ -f "$XNS_RESOLVED_CONF" ]; then
    cp -a "$XNS_RESOLVED_CONF" "$dir/systemd-resolved.conf" 2>/dev/null || true
    echo 1 >"$dir/resolved.conf.existed"
  else
    echo 0 >"$dir/resolved.conf.existed"
  fi

  if [ -d "$XNS_RESOLVED_DROPIN_DIR" ]; then
    cp -a "$XNS_RESOLVED_DROPIN_DIR/." "$dir/resolved.conf.d/" 2>/dev/null || true
    echo 1 >"$dir/dropin_dir.existed"
  else
    echo 0 >"$dir/dropin_dir.existed"
  fi

  if [ -f "$XNS_NM_DROPIN" ]; then
    cp -a "$XNS_NM_DROPIN" "$dir/nm/99-xns-dns.conf" 2>/dev/null || true
    echo 1 >"$dir/nm_dropin.existed"
  else
    echo 0 >"$dir/nm_dropin.existed"
  fi

  {
    printf 'SNAPSHOT_TS=%s\n' "$ts"
    printf 'RESOLVED_ENABLED=%s\n' "$(systemctl_cmd is-enabled systemd-resolved 2>/dev/null || echo unknown)"
    printf 'RESOLVED_ACTIVE=%s\n' "$(systemctl_cmd is-active systemd-resolved 2>/dev/null || echo unknown)"
  } >"$dir/metadata.env"

  ln -sfn "$ts" "$XNS_BACKUP_DIR/latest"
  if [ ! -e "$XNS_BACKUP_DIR/initial" ]; then
    ln -sfn "$ts" "$XNS_BACKUP_DIR/initial"
  fi
  log "已创建备份快照：$dir"
  printf '%s' "$dir"
}

resolve_snapshot() {
  local target="$1" dir=""
  case "$target" in
    ""|latest) dir="${XNS_BACKUP_DIR}/latest" ;;
    initial)   dir="${XNS_BACKUP_DIR}/initial" ;;
    *)
      if [ -d "${XNS_BACKUP_DIR}/${target}" ]; then
        dir="${XNS_BACKUP_DIR}/${target}"
      elif [ -d "$target" ]; then
        dir="$target"
      else
        die "找不到备份快照：$target"
      fi
      ;;
  esac
  [ -e "$dir" ] || die "备份快照不存在：$target（可先用 restore --list 查看）"
  readlink -f "$dir" 2>/dev/null || printf '%s' "$dir"
}

restore_snapshot_files() {
  local snap="$1" target immutable existed
  [ -d "$snap" ] || die "快照目录无效：$snap"
  info "从快照恢复：$snap"

  immutable="$(cat "$snap/resolv.conf.immutable" 2>/dev/null || echo 0)"
  if [ "$immutable" = "1" ] && command -v chattr >/dev/null 2>&1; then
    run_cmd chattr -i "$XNS_RESOLV_CONF" || warn "chattr -i 失败，继续尝试恢复。"
  fi

  if [ -e "$XNS_RESOLV_CONF" ] || [ -L "$XNS_RESOLV_CONF" ]; then
    run_cmd rm -f "$XNS_RESOLV_CONF"
  fi
  target="$(cat "$snap/resolv.conf.symlink" 2>/dev/null || echo regular-file)"
  if [ "$target" != "regular-file" ] && [ -n "$target" ] && [ "$target" != "?" ]; then
    run_cmd ln -s "$target" "$XNS_RESOLV_CONF"
  elif [ -f "$snap/resolv.conf" ]; then
    run_cmd cp -a "$snap/resolv.conf" "$XNS_RESOLV_CONF"
  fi
  existed="$(cat "$snap/resolv.conf.existed" 2>/dev/null || echo 1)"
  if [ "$existed" = "1" ] && [ ! -e "$XNS_RESOLV_CONF" ] && [ -f "$snap/resolv.conf" ]; then
    run_cmd cp -a "$snap/resolv.conf" "$XNS_RESOLV_CONF"
  fi
  if [ "$immutable" = "1" ] && command -v chattr >/dev/null 2>&1; then
    run_cmd chattr +i "$XNS_RESOLV_CONF" || true
  fi

  if [ -f "$snap/systemd-resolved.conf" ]; then
    run_cmd mkdir -p "$(dirname "$XNS_RESOLVED_CONF")"
    run_cmd cp -a "$snap/systemd-resolved.conf" "$XNS_RESOLVED_CONF"
  elif [ "$(cat "$snap/resolved.conf.existed" 2>/dev/null || echo 0)" = "0" ]; then
    run_cmd rm -f "$XNS_RESOLVED_CONF"
  fi

  if [ -d "$snap/resolved.conf.d" ]; then
    run_cmd rm -rf "$XNS_RESOLVED_DROPIN_DIR"
    run_cmd mkdir -p "$XNS_RESOLVED_DROPIN_DIR"
    run_cmd cp -a "$snap/resolved.conf.d/." "$XNS_RESOLVED_DROPIN_DIR/"
  fi

  if [ -f "$snap/nm/99-xns-dns.conf" ]; then
    run_cmd mkdir -p "$XNS_NM_DROPIN_DIR"
    run_cmd cp -a "$snap/nm/99-xns-dns.conf" "$XNS_NM_DROPIN"
  elif [ "$(cat "$snap/nm_dropin.existed" 2>/dev/null || echo 0)" = "0" ]; then
    run_cmd rm -f "$XNS_NM_DROPIN"
  fi

  if [ "$OPT_DRY_RUN" != "1" ]; then
    run_systemctl restart systemd-resolved || warn "重启 systemd-resolved 失败。"
    run_resolvectl flush-caches || true
  fi
}

xns_verify() {
  local domain
  if [ -n "${XNS_MOCK_VERIFY_FAIL:-}" ] && [ "${XNS_MOCK_VERIFY_FAIL}" != "0" ]; then
    log "连通性自检被 XNS_MOCK_VERIFY_FAIL 强制置为失败"
    return 1
  fi
  if [ "$OPT_DRY_RUN" = "1" ]; then
    printf '[dry-run] resolvectl query example.com/cloudflare.com/github.com\n'
    return 0
  fi
  for domain in example.com cloudflare.com github.com; do
    if ! resolvectl_cmd query "$domain" >/dev/null 2>&1; then
      warn "DNS 自检失败：$domain"
      return 1
    fi
  done
  return 0
}

# -----------------------------------------------------------------------------
# 生成 drop-in 并应用（含死人来电开关）
# -----------------------------------------------------------------------------
build_dropin_content() {
  local p_port="$1" p_ip="$2" p_sni="$3" s_port="$4" s_ip="$5" s_sni="$6" s_ver="$7"
  # 集群名供注释头使用：显式传入（第 8/9 参数）优先，兼容旧的 7 参数调用（回退读全局配置）
  local p_cluster="${8:-$XNS_PRIMARY_CLUSTER}" s_cluster="${9:-$XNS_SECONDARY_CLUSTER}"
  local dns_line="" primary secondary ver_num
  ver_num="${s_ver//[!0-9]/}"
  # systemd < 247 无法解析 IP:PORT#SNI，非 853 端口必须丢弃，避免写坏配置
  if [ -n "$ver_num" ] && [ "$ver_num" -lt 247 ]; then
    if [ "$p_port" != "853" ]; then p_ip=""; p_sni=""; fi
    if [ "$s_port" != "853" ]; then s_ip=""; s_sni=""; fi
    if [ -z "$p_ip" ] && [ -n "$s_ip" ]; then
      p_port="$s_port"; p_ip="$s_ip"; p_sni="$s_sni"; s_ip=""
      p_cluster="$s_cluster"; s_cluster=""
    fi
  fi
  if [ "$p_port" = "853" ]; then
    [ -n "$p_ip" ] && primary="${p_ip}#${p_sni}"
  elif [ -n "$p_ip" ]; then
    primary="${p_ip}:${p_port}#${p_sni}"
  fi
  if [ -z "$s_ip" ]; then
    dns_line="${primary}"
  else
    if [ "$s_port" = "853" ]; then secondary="${s_ip}#${s_sni}"; else secondary="${s_ip}:${s_port}#${s_sni}"; fi
    dns_line="${primary} ${secondary}"
  fi
  local s_note_cluster="无" s_note_port="无"
  if [ -n "$s_ip" ]; then s_note_cluster="${s_cluster:-无}"; s_note_port="${s_port:-无}"; fi
  {
    printf '# 由 xns-dns %s 生成于 %s\n' "$XNS_VERSION" "$(date '+%F %T')"
    printf '# 集群：主 %s:%s / 备 %s:%s（systemd %s）\n' \
      "${p_cluster:-无}" "$p_port" "$s_note_cluster" "$s_note_port" "$s_ver"
    printf '[Resolve]\n'
    printf 'DNS=%s\n' "$dns_line"
    printf 'FallbackDNS=1.1.1.1#cloudflare-dns.com 8.8.8.8#dns.google\n'
    printf 'DNSOverTLS=yes\n'
    printf 'DNSSEC=allow-downgrade\n'
    printf 'Cache=yes\n'
    if [ "$OPT_GLOBAL_ROUTE" = "1" ]; then
      printf 'Domains=~.\n'
    fi
  }
}

xns_apply_selection() {
  local p_cluster="$1" p_port="$2" p_ip="$3" s_cluster="$4" s_port="$5" s_ip="$6"
  local p_sni s_sni ver dropin_tmp nm_active=0 snap="" provision_ok=0
  local resolved_enabled="" resolved_active=""
  ver="$(detect_systemd_ver)"
  p_sni="at-${XNS_NICK}---${XNS_TAG}.${p_cluster}.nxns.link"
  s_sni=""
  if [ -n "$s_cluster" ] && [ -n "$s_ip" ]; then
    s_sni="at-${XNS_NICK}---${XNS_TAG}.${s_cluster}.nxns.link"
  fi

  printf '%s\n' "${C_DIM}—— 应用计划 ——${C_RST}" >&2
  info "主用：${p_cluster} ${p_ip} 端口 ${p_port}（SNI at-$(mask_secret "$XNS_NICK")---${XNS_TAG}.${p_cluster}.nxns.link）"
  if [ -n "$s_ip" ]; then
    info "备用：${s_cluster} ${s_ip} 端口 ${s_port}"
  else
    warn "没有可用的备用节点（将只写入主用）。"
  fi
  if [ "$OPT_GLOBAL_ROUTE" = "1" ]; then
    info "全局路由：Domains=~.（所有查询走 DoT）"
  else
    info "已指定 --no-global-route：不写入 Domains=~."
  fi
  info "systemd 版本：${ver}（<247 仅支持 853 端口的带 SNI 写法）"

  xns_init_tmpdir
  dropin_tmp="${XNS_TMP_DIR}/99-xns-dns.conf"
  build_dropin_content "$p_port" "$p_ip" "$p_sni" "$s_port" "$s_ip" "$s_sni" "$ver" "$p_cluster" "${s_cluster:-}" >"$dropin_tmp"
  printf '%s\n' "${C_DIM}—— $XNS_RESOLVED_DROPIN 内容预览 ——${C_RST}" >&2
  sed 's/^/    /' "$dropin_tmp" >&2

  if [ "$OPT_DRY_RUN" = "1" ]; then
    printf '[dry-run] mkdir -p %s\n' "$XNS_RESOLVED_DROPIN_DIR"
    printf '[dry-run] 写入 %s（见上方预览）\n' "$XNS_RESOLVED_DROPIN"
    printf '[dry-run] 备份快照到 %s/<时间戳>/\n' "$XNS_BACKUP_DIR"
    printf '[dry-run] systemctl restart systemd-resolved && resolvectl flush-caches\n'
    printf '[dry-run] 自检 example.com / cloudflare.com / github.com\n'
    printf '[dry-run] 保存配置到 %s\n' "$XNS_CONFIG_FILE"
    info "--dry-run：未修改任何文件或服务。"
    return 0
  fi

  ensure_root_or_mock

  # 1) 备份快照
  snap="$(create_backup_snapshot)"
  resolved_enabled="$(systemctl_cmd is-enabled systemd-resolved 2>/dev/null || echo unknown)"
  resolved_active="$(systemctl_cmd is-active systemd-resolved 2>/dev/null || echo unknown)"

  # 2) 写入 drop-in
  mkdir -p "$XNS_RESOLVED_DROPIN_DIR"
  cp "$dropin_tmp" "$XNS_RESOLVED_DROPIN"
  chmod 644 "$XNS_RESOLVED_DROPIN" 2>/dev/null || true

  # 3) 处理 /etc/resolv.conf 指向 stub（可用 XNS_ROOT 隔离）
  if [ -L "$XNS_RESOLV_CONF" ]; then
    local cur_target; cur_target="$(readlink "$XNS_RESOLV_CONF" 2>/dev/null || true)"
    if [ "$cur_target" != "$XNS_RESOLVED_STUB" ] && [ "$cur_target" != "../run/systemd/resolve/stub-resolv.conf" ]; then
      info "resolv.conf 当前指向 ${cur_target:-未知}，改为 stub。"
      if command -v chattr >/dev/null 2>&1; then chattr -i "$XNS_RESOLV_CONF" 2>/dev/null || true; fi
      rm -f "$XNS_RESOLV_CONF"
      ln -s "$XNS_RESOLVED_STUB" "$XNS_RESOLV_CONF"
    fi
  else
    info "resolv.conf 不是符号链接，重建为 stub（原内容已备份）。"
    if command -v chattr >/dev/null 2>&1; then chattr -i "$XNS_RESOLV_CONF" 2>/dev/null || true; fi
    rm -f "$XNS_RESOLV_CONF"
    mkdir -p "$(dirname "$XNS_RESOLV_CONF")"
    ln -s "$XNS_RESOLVED_STUB" "$XNS_RESOLV_CONF"
  fi

  # 4) NetworkManager 走 systemd-resolved
  if [ "$(systemctl_cmd is-active NetworkManager 2>/dev/null || echo inactive)" = "active" ]; then
    nm_active=1
    info "检测到 NetworkManager 正在运行，写入 dns=systemd-resolved 配置。"
    mkdir -p "$XNS_NM_DROPIN_DIR"
    cat >"$XNS_NM_DROPIN" <<'EOF'
[main]
dns=systemd-resolved
EOF
    run_systemctl restart NetworkManager || warn "重启 NetworkManager 失败，请手动检查。"
  fi

  # 5) 重启服务并刷新缓存
  run_systemctl restart systemd-resolved || { err "重启 systemd-resolved 失败。"; }
  run_resolvectl flush-caches || true

  # 6) 死人来电开关：任一连通性自检失败 → 立即回滚
  if ! xns_verify; then
    err "连通性自检失败，触发死人来电开关，立即回滚！"
    restore_snapshot_files "$snap"
    if xns_verify; then
      err "已回滚到上一状态，DNS 已恢复。请更换节点后重试。"
    else
      err "回滚后 DNS 仍不可用，请检查网络或手动执行：xns-dns restore initial"
    fi
    log "应用失败并已回滚（主 ${p_cluster}:${p_port} / 备 ${s_cluster:-无}:${s_port:-无}）"
    exit 1
  fi

  # 7) 持久化
  XNS_PRIMARY_CLUSTER="$p_cluster"
  XNS_PRIMARY_PORT="$p_port"
  XNS_PRIMARY_IP="$p_ip"
  XNS_SECONDARY_CLUSTER="${s_cluster:-}"
  XNS_SECONDARY_PORT="${s_port:-}"
  XNS_SECONDARY_IP="${s_ip:-}"
  if [ "$s_ip" = "$p_ip" ] && [ "$s_port" = "$p_port" ]; then
    XNS_SECONDARY_CLUSTER=""; XNS_SECONDARY_PORT=""; XNS_SECONDARY_IP=""
  fi
  XNS_LAST_APPLY="$(date '+%F %T')"
  save_config
  log "已启用：主 ${p_cluster}:${p_port}(${p_ip}) 备 ${s_cluster:-无}:${s_port:-无}(${s_ip:-无})"
  ok "已生效：systemd-resolved 正在使用 NovaXNS DoT。"
  info "验证命令：resolvectl status | grep -E 'DNS Servers|DNS over TLS'"
}

# -----------------------------------------------------------------------------
# 凭据 & 标签准备
# -----------------------------------------------------------------------------
prepare_credentials() {
  load_config
  if [ -n "$OPT_NICK" ]; then
    XNS_NICK="$(clean_nick "$OPT_NICK")"
  fi
  if [ -n "$OPT_TAG" ]; then
    XNS_TAG="$(sanitize_tag "$OPT_TAG")"
  elif [ -z "$XNS_TAG" ]; then
    XNS_TAG="$(default_tag)"
  fi
}

ensure_dot_credentials() {
  if [ -z "$XNS_NICK" ]; then
    err "DoT 需要 8 位 @NickID（或含 at- 的 DoT 地址 / TG 登录链接）。"
    err "当前只有 SUID 令牌也能用 DoH，但原生 DoT 认证必须带 NickID。"
    err "提示：可在 Telegram 打开 ${XNS_TG_BOT_URL} 一键获取登录链接并粘贴"
    die "请先执行：xns-dns sync '<TG 登录链接>' 或 xns-dns sync '@你的NickID'"
  fi
  valid_nick "$XNS_NICK" || die "NickID 格式错误：$XNS_NICK（应为 8 位字母数字）"
}

# -----------------------------------------------------------------------------
# bench 子命令
# -----------------------------------------------------------------------------
cmd_bench() {
  xns_parse_flags "$@"
  load_config
  prepare_credentials
  local json_file="" targets=""

  if [ "$OPT_DOH" = "1" ]; then
    if [ -z "$XNS_NICK" ] && [ -z "$XNS_SUID_TOKEN" ]; then
      die "DoH 测速需要 @NickID 或 11 位 SUID 令牌。"
    fi
    xns_bench_doh
    local quota
    quota="$(query_doh_quota || true)"
    if [ -n "$quota" ]; then
      info "6 小时配额：剩余 ${quota##*|} / 上限 ${quota%%|*}"
      XNS_QUOTA_LIMIT="${quota%%|*}"; XNS_QUOTA_REMAINING="${quota##*|}"
      save_config
    fi
    return 0
  fi

  ensure_dot_credentials
  load_custom_targets
  targets="$(build_dot_targets "${XNS_CLUSTER_KEYS[@]}")"

  xns_init_tmpdir
  json_file="${XNS_TMP_DIR}/bench.json"
  xns_bench_dot "$targets" "$json_file"
  if [ "$OPT_JSON" = "1" ] && [ -f "$json_file" ]; then
    cat "$json_file"
  fi

  if [ -n "$XNS_SUID_TOKEN" ] || [ -n "$XNS_NICK" ]; then
    local quota
    quota="$(query_doh_quota || true)"
    if [ -n "$quota" ]; then
      info "6 小时 DoH 配额：剩余 ${quota##*|} / 上限 ${quota%%|*}"
    fi
  fi
}

# -----------------------------------------------------------------------------
# apply / switch（测速 → 优选 → 写入 → 自检 → 回滚）
# -----------------------------------------------------------------------------
xns_provision() {
  local mode="$1"; shift
  xns_parse_flags "$@"
  load_config
  prepare_credentials
  ensure_dot_credentials
  if [ "$OPT_AUTO" = "1" ]; then
    info "auto 模式：自动优选最快主用 + 不同集群健康备用（跳过交互选择）"
  fi

  local ver allowed="853" json_file="" targets="" selection=""
  ver="$(detect_systemd_ver)"
  if [ "$ver" -ge 247 ] 2>/dev/null; then
    allowed="853 8853 6053"
  fi

  # 允许直接复用上次优选（测试/离线场景）
  if [ "$OPT_NO_BENCH" = "1" ] && [ -n "$XNS_PRIMARY_IP" ]; then
    info "跳过测速，复用上次优选：${XNS_PRIMARY_CLUSTER}:${XNS_PRIMARY_PORT}"
    if [ "$OPT_DRY_RUN" = "1" ]; then
      :
    fi
    xns_apply_selection "$XNS_PRIMARY_CLUSTER" "$XNS_PRIMARY_PORT" "$XNS_PRIMARY_IP" \
      "$XNS_SECONDARY_CLUSTER" "$XNS_SECONDARY_PORT" "$XNS_SECONDARY_IP"
    return 0
  fi

  load_custom_targets
  info "开始并行测速（RFC 7858 DoT，TLS1.3 严格校验）..."
  targets="$(build_dot_targets "${XNS_CLUSTER_KEYS[@]}")"
  xns_init_tmpdir
  json_file="${XNS_TMP_DIR}/bench.json"
  xns_bench_dot "$targets" "$json_file"

  if [ ! -f "$json_file" ]; then
    die "测速结果生成失败。"
  fi

  selection="$(xns_select_from_json "$json_file" "$allowed" "$XNS_PRIMARY_CLUSTER" "$XNS_PRIMARY_PORT")"
  local primary secondary p_cluster p_port p_ip s_cluster s_port s_ip
  primary="$(printf '%s\n' "$selection" | grep -m1 '^PRIMARY|' || true)"
  secondary="$(printf '%s\n' "$selection" | grep -m1 '^SECONDARY|' || true)"
  if [ -z "$primary" ]; then
    die "没有健康的 DoT 节点（全部失败或端口不被当前 systemd 支持），保持现有配置不变。"
  fi
  IFS='|' read -r _ p_cluster p_port p_ip _p_warm <<<"$primary"
  s_cluster=""; s_port=""; s_ip=""
  if [ -n "$secondary" ]; then
    IFS='|' read -r _ s_cluster s_port s_ip _s_warm <<<"$secondary"
  fi

  info "优选结果：主 ${p_cluster}:${p_port} ${p_ip}；备 ${s_cluster:-无}:${s_port:-无} ${s_ip:-}"

  xns_apply_selection "$p_cluster" "$p_port" "$p_ip" "$s_cluster" "$s_port" "$s_ip"
}

cmd_apply()  { xns_provision apply "$@"; }
cmd_switch() { xns_provision switch "$@"; }

# -----------------------------------------------------------------------------
# auto-check：主节点失效立即切换；否则需同时满足最小增益（防抖）
# -----------------------------------------------------------------------------
cmd_auto_check() {
  xns_parse_flags "$@"
  load_config
  prepare_credentials
  ensure_dot_credentials

  local ver allowed="853" json_file targets selection
  ver="$(detect_systemd_ver)"
  if [ "$ver" -ge 247 ] 2>/dev/null; then allowed="853 8853 6053"; fi

  load_custom_targets
  info "auto-check：并行测速中..."
  if [ -n "${XNS_MOCK_BENCH_JSON:-}" ]; then
    targets=""
  else
    targets="$(build_dot_targets "${XNS_CLUSTER_KEYS[@]}")"
  fi
  xns_init_tmpdir
  json_file="${XNS_TMP_DIR}/bench.json"
  xns_bench_dot "$targets" "$json_file" >/dev/null

  selection="$(xns_select_from_json "$json_file" "$allowed" "$XNS_PRIMARY_CLUSTER" "$XNS_PRIMARY_PORT")"
  local primary current
  primary="$(printf '%s\n' "$selection" | grep -m1 '^PRIMARY|' || true)"
  current="$(printf '%s\n' "$selection" | grep -m1 '^CURRENT|' || true)"
  [ -n "$primary" ] || die "auto-check：没有健康节点，保持现状。"

  local p_cluster p_port p_ip p_warm cur_ok cur_warm gain_ms="0" gain_pct="0"
  IFS='|' read -r _ p_cluster p_port p_ip p_warm <<<"$primary"
  if [ -n "$current" ]; then
    IFS='|' read -r _ _ _ cur_ok cur_warm <<<"$current"
  else
    cur_ok="0"; cur_warm="-"
  fi

  if [ "$cur_ok" != "1" ] || [ -z "$current" ]; then
    warn "当前主节点不健康（${XNS_PRIMARY_CLUSTER:-未配置}），立即故障转移 → ${p_cluster}:${p_port}"
    xns_apply_selection "$p_cluster" "$p_port" "$p_ip" "" "" ""
    return 0
  fi

  # 主节点健康：比较最优节点增益，阈值同时满足才切换
  if [ "$cur_warm" != "-" ] && [ "$p_warm" != "-" ] && [ -n "$p_warm" ]; then
    gain_ms="$(awk -v a="$cur_warm" -v b="$p_warm" 'BEGIN{printf "%.1f", a-b}')"
    gain_pct="$(awk -v a="$cur_warm" -v b="$p_warm" 'BEGIN{ if (a>0) printf "%.1f", (a-b)/a*100; else print 0 }')"
  fi

  if awk -v g="$gain_ms" -v pct="$gain_pct" -v mg="$OPT_MIN_GAIN_MS" -v mp="$OPT_MIN_GAIN_PCT" 'BEGIN{exit !(g>=mg && pct>=mp)}'; then
    info "增益达标：快 ${gain_ms}ms（${gain_pct}%），切换 → ${p_cluster}:${p_port}"
    xns_apply_selection "$p_cluster" "$p_port" "$p_ip" "" "" ""
  else
    info "增益不足（${gain_ms}ms / ${gain_pct}%），保持 ${XNS_PRIMARY_CLUSTER}:${XNS_PRIMARY_PORT} 不变。"
    log "auto-check：保持现状（增益 ${gain_ms}ms / ${gain_pct}%，阈值 ${OPT_MIN_GAIN_MS}ms / ${OPT_MIN_GAIN_PCT}%）"
  fi
}

# -----------------------------------------------------------------------------
# status / doctor
# -----------------------------------------------------------------------------
cmd_status() {
  xns_parse_flags "$@"
  load_config
  local ver
  ver="$(detect_systemd_ver)"
  printf '%s\n' "${C_CYN}=== xns-dns 状态 ===${C_RST}" >&2

  if [ -f "$XNS_CONFIG_FILE" ]; then
    info "NickID：$( [ -n "$XNS_NICK" ] && mask_secret "$XNS_NICK" || echo 未配置 )"
    info "SUID 令牌：$( [ -n "$XNS_SUID_TOKEN" ] && mask_secret "$XNS_SUID_TOKEN" || echo 未配置 )"
    info "设备标签：${XNS_TAG:-未配置}"
    info "账号到期：${XNS_EXPIRY:-未知}"
    info "最后同步：${XNS_LAST_SYNC:-无}"
    info "最后应用：${XNS_LAST_APPLY:-无}"
    info "主节点：${XNS_PRIMARY_CLUSTER:-无}:${XNS_PRIMARY_PORT:-} ${XNS_PRIMARY_IP:-}"
    if [ -n "$XNS_SECONDARY_IP" ]; then
      info "备节点：${XNS_SECONDARY_CLUSTER}:${XNS_SECONDARY_PORT} ${XNS_SECONDARY_IP}"
    fi
    if [ -n "$XNS_QUOTA_REMAINING" ] && [ "$XNS_QUOTA_REMAINING" != "?" ]; then
      info "DoH 配额：剩余 ${XNS_QUOTA_REMAINING} / ${XNS_QUOTA_LIMIT:-?}"
    fi
  else
    warn "尚未初始化：$XNS_CONFIG_FILE 不存在（先执行 xns-dns sync）"
  fi

  info "systemd 版本：${ver}（$( [ "$ver" -ge 247 ] 2>/dev/null && echo '支持 853/8853/6053 端口写法' || echo '仅支持 853' )）"

  if [ -f "$XNS_RESOLVED_DROPIN" ]; then
    printf '%s\n' "${C_DIM}—— resolved.conf.d/99-xns-dns.conf ——${C_RST}" >&2
    sed 's/^/    /' "$XNS_RESOLVED_DROPIN" >&2
  else
    warn "尚未写入 drop-in：$XNS_RESOLVED_DROPIN"
  fi

  printf '%s\n' "${C_DIM}—— systemd-resolved 服务 ——${C_RST}" >&2
  printf '    enabled: %s\n' "$(systemctl_cmd is-enabled systemd-resolved 2>/dev/null || echo unknown)" >&2
  printf '    active : %s\n' "$(systemctl_cmd is-active systemd-resolved 2>/dev/null || echo unknown)" >&2
  if [ -L "$XNS_RESOLV_CONF" ]; then
    printf '    resolv.conf → %s\n' "$(readlink "$XNS_RESOLV_CONF" 2>/dev/null || echo '?')" >&2
  elif [ -e "$XNS_RESOLV_CONF" ]; then
    printf '    resolv.conf 为普通文件（建议指向 %s）\n' "$XNS_RESOLVED_STUB" >&2
  else
    printf '    resolv.conf 不存在\n' >&2
  fi

  if [ -d "$XNS_BACKUP_DIR" ]; then
    info "备份快照：$(find "$XNS_BACKUP_DIR" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l) 份（latest → $(readlink "$XNS_BACKUP_DIR/latest" 2>/dev/null || echo 无)）"
  fi

  if [ "$OPT_JSON" = "1" ]; then
    printf '{"nick":"%s","tag":"%s","expiry":"%s","primary":"%s:%s","primary_ip":"%s","secondary":"%s:%s","secondary_ip":"%s","systemd":%s}\n' \
      "$( [ -n "$XNS_NICK" ] && mask_secret "$XNS_NICK" || echo '' )" "${XNS_TAG:-}" "${XNS_EXPIRY:-}" \
      "${XNS_PRIMARY_CLUSTER:-}" "${XNS_PRIMARY_PORT:-}" "${XNS_PRIMARY_IP:-}" \
      "${XNS_SECONDARY_CLUSTER:-}" "${XNS_SECONDARY_PORT:-}" "${XNS_SECONDARY_IP:-}" \
      "${ver:-0}"
  fi
}

cmd_doctor() {
  xns_parse_flags "$@"
  load_config
  local fails=0 warns=0 ver
  ver="$(detect_systemd_ver)"
  printf '%s\n' "${C_CYN}=== xns-dns 体检 ===${C_RST}" >&2

  check_fail() { err "✗ $*"; fails=$((fails + 1)); }
  check_warn() { warn "! $*"; warns=$((warns + 1)); }
  check_ok()   { ok "✓ $*"; }

  if [ -n "$XNS_ROOT" ] || is_root; then check_ok "权限：$( [ -n "$XNS_ROOT" ] && echo "测试模式 XNS_ROOT=$XNS_ROOT" || echo root )"; else check_fail "权限：需要 root（sudo）"; fi
  if command -v systemctl >/dev/null 2>&1 || [ -n "${XNS_MOCK_SYSTEMCTL_BIN:-}" ]; then check_ok "systemctl 可用"; else check_fail "systemctl 不可用（非 systemd 系统？）"; fi
  if command -v resolvectl >/dev/null 2>&1 || [ -n "${XNS_MOCK_RESOLVECTL_BIN:-}" ]; then check_ok "resolvectl 可用"; else check_fail "resolvectl 不可用"; fi
  if [ "$ver" -ge 247 ] 2>/dev/null; then check_ok "systemd 版本 ${ver}：支持 853/8853/6053"; else check_warn "systemd 版本 ${ver}：仅支持 853 端口 DoT"; fi
  if command -v curl >/dev/null 2>&1; then check_ok "curl 可用"; else check_warn "curl 不可用：TG 同步与配额查询不可用"; fi
  if command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then check_ok "python3 可用"; else check_fail "python3 不可用：测速不可用"; fi

  if [ -n "$XNS_NICK" ]; then check_ok "NickID 已配置：$(mask_secret "$XNS_NICK")"; else check_warn "未配置 NickID（DoT 需要）"; fi
  if [ -n "$XNS_SUID_TOKEN" ]; then check_ok "SUID 令牌已配置：$(mask_secret "$XNS_SUID_TOKEN")"; else check_warn "未配置 SUID 令牌"; fi
  if [ -f "$XNS_CONFIG_FILE" ]; then
    local perm; perm="$(stat -c '%a' "$XNS_CONFIG_FILE" 2>/dev/null || echo '?')"
    if [ "$perm" = "600" ]; then check_ok "配置文件权限 600"; else check_warn "配置文件权限为 ${perm}（建议 600）"; fi
  fi
  if [ -n "$XNS_EXPIRY" ]; then
    if [ "$XNS_EXPIRY" \< "$(date '+%F')" ]; then check_fail "账号已过期：$XNS_EXPIRY"; else check_ok "账号有效期至：$XNS_EXPIRY"; fi
  fi

  if [ -f "$XNS_RESOLVED_DROPIN" ]; then check_ok "drop-in 已写入：$XNS_RESOLVED_DROPIN"; else check_warn "drop-in 尚未写入（未 apply）"; fi
  if [ -L "$XNS_RESOLV_CONF" ] && [ "$(readlink "$XNS_RESOLV_CONF" 2>/dev/null || true)" = "$XNS_RESOLVED_STUB" ]; then
    check_ok "resolv.conf → stub"
  else
    check_warn "resolv.conf 未指向 $XNS_RESOLVED_STUB"
  fi
  if [ "$(systemctl_cmd is-active systemd-resolved 2>/dev/null || echo inactive)" = "active" ]; then
    check_ok "systemd-resolved 运行中"
  else
    check_warn "systemd-resolved 未运行"
  fi

  if [ -n "$XNS_NICK" ] && [ -f "$XNS_CONFIG_FILE" ]; then
    if xns_verify; then check_ok "DNS 连通性自检通过"; else check_fail "DNS 连通性自检失败"; fi
    local quota; quota="$(query_doh_quota || true)"
    if [ -n "$quota" ]; then check_ok "DoH 配额：剩余 ${quota##*|} / 上限 ${quota%%|*}"; else check_warn "DoH 配额查询失败"; fi
  fi

  printf '%s\n' "${C_CYN}—— 体检结果：失败 ${fails}，警告 ${warns} ——${C_RST}" >&2
  if [ "$fails" -gt 0 ]; then return 1; fi
  return 0
}

# -----------------------------------------------------------------------------
# timer
# -----------------------------------------------------------------------------
cmd_timer() {
  xns_parse_flags "$@"
  load_config
  local action="${XNS_ARGS[0]:-status}"
  local svc="${XNS_SYSTEMD_UNIT_DIR}/xns-dns-auto-check.service"
  local tmr="${XNS_SYSTEMD_UNIT_DIR}/xns-dns-auto-check.timer"
  ensure_root_or_mock

  case "$action" in
    install)
      if [ "$OPT_DRY_RUN" = "1" ]; then
        printf '[dry-run] 写入 %s 与 %s\n' "$svc" "$tmr"
        printf '[dry-run] systemctl daemon-reload && systemctl enable --now xns-dns-auto-check.timer\n'
        return 0
      fi
      mkdir -p "$XNS_SYSTEMD_UNIT_DIR"
      cat >"$svc" <<EOF
[Unit]
Description=xns-dns 自动巡检与优选切换
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${XNS_INSTALL_PATH} auto-check
EOF
      cat >"$tmr" <<EOF
[Unit]
Description=xns-dns 定时巡检（每 15 分钟）

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
RandomizedDelaySec=60
Persistent=true

[Install]
WantedBy=timers.target
EOF
      run_systemctl daemon-reload || true
      run_systemctl enable --now xns-dns-auto-check.timer || warn "启用 timer 失败。"
      ok "已安装定时巡检（每 15 分钟，带防抖阈值 ${OPT_MIN_GAIN_MS}ms / ${OPT_MIN_GAIN_PCT}%）。"
      ;;
    remove)
      if [ "$OPT_DRY_RUN" = "1" ]; then
        printf '[dry-run] systemctl disable --now xns-dns-auto-check.timer\n'
        printf '[dry-run] rm -f %s %s\n' "$svc" "$tmr"
        return 0
      fi
      run_systemctl disable --now xns-dns-auto-check.timer 2>/dev/null || true
      rm -f "$svc" "$tmr"
      run_systemctl daemon-reload || true
      ok "已移除定时巡检。"
      ;;
    status|*)
      if [ -f "$tmr" ]; then
        info "timer 已安装：$tmr"
        systemctl_cmd list-timers xns-dns-auto-check.timer 2>/dev/null || true
        systemctl_cmd status xns-dns-auto-check.timer --no-pager 2>/dev/null | head -n 12 || true
      else
        warn "timer 未安装（xns-dns timer install 安装）。"
      fi
      ;;
  esac
}

# -----------------------------------------------------------------------------
# restore
# -----------------------------------------------------------------------------
cmd_restore() {
  xns_parse_flags "$@"
  load_config
  ensure_root_or_mock
  local target="${XNS_ARGS[0]:-latest}" snap=""

  if [ "$OPT_LIST" = "1" ] || [ "$target" = "--list" ]; then
    if [ -d "$XNS_BACKUP_DIR" ]; then
      printf '%s\n' "可用备份快照（$XNS_BACKUP_DIR）：" >&2
      find "$XNS_BACKUP_DIR" -maxdepth 1 -mindepth 1 -type d -printf '    %f\n' 2>/dev/null | sort >&2 || true
      printf '    latest  → %s\n' "$(readlink "$XNS_BACKUP_DIR/latest" 2>/dev/null || echo 无)" >&2
      printf '    initial → %s\n' "$(readlink "$XNS_BACKUP_DIR/initial" 2>/dev/null || echo 无)" >&2
    else
      warn "尚无备份：$XNS_BACKUP_DIR"
    fi
    return 0
  fi

  snap="$(resolve_snapshot "$target")"
  if [ "$OPT_DRY_RUN" = "1" ]; then
    printf '[dry-run] 将恢复快照 %s\n' "$snap"
    printf '[dry-run] 恢复 resolv.conf / resolved.conf / resolved.conf.d / NM 配置\n'
    printf '[dry-run] systemctl restart systemd-resolved && resolvectl flush-caches\n'
    printf '[dry-run] DNS 连通性自检\n'
    return 0
  fi

  restore_snapshot_files "$snap"
  if xns_verify; then
    ok "已恢复到快照 $(basename "$snap")，DNS 正常。"
  else
    err "恢复完成但 DNS 自检失败，请检查系统网络配置。"
    exit 1
  fi
  log "已恢复快照：$snap"
}

# -----------------------------------------------------------------------------
# install / uninstall
# -----------------------------------------------------------------------------
cmd_install() {
  xns_parse_flags "$@"
  ensure_root_or_mock
  local src="${BASH_SOURCE[0]:-}" url="${XNS_INSTALL_URL:-$XNS_RAW_URL}" tmp="" first=""
  if [ "$OPT_DRY_RUN" = "1" ]; then
    if [ -n "$src" ] && [ -f "$src" ] && [ -r "$src" ]; then
      printf '[dry-run] install -m 755 %s %s\n' "$src" "$XNS_INSTALL_PATH"
    else
      printf '[dry-run] curl -fsSL %s -o <tmp> && chmod 755 <tmp> && mv <tmp> %s\n' "$url" "$XNS_INSTALL_PATH"
    fi
    return 0
  fi
  mkdir -p "$(dirname "$XNS_INSTALL_PATH")"
  tmp="$(mktemp "$(dirname "$XNS_INSTALL_PATH")/.xns-dns.XXXXXX")" || die "无法在 $(dirname "$XNS_INSTALL_PATH") 创建临时文件。"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" RETURN
  if [ -n "$src" ] && [ -f "$src" ] && [ -r "$src" ]; then
    cp "$src" "$tmp" || die "复制源脚本失败：$src"
  else
    # 管道 / 进程替换安装：$0 是 bash 或 /dev/fd/*，只能重新下载官方脚本
    command -v curl >/dev/null 2>&1 || die "管道安装需要 curl；也可先把脚本保存为文件再执行 install。"
    info "检测到管道安装，正在从 ${url} 下载脚本..."
    curl -fsSL --max-time 60 --retry 2 "$url" -o "$tmp" || die "下载脚本失败：$url"
    first="$(head -n 1 "$tmp" 2>/dev/null || true)"
    case "$first" in
      '#!/usr/bin/env bash'*) : ;;
      *) die "下载内容不是合法的 xns-dns 脚本（首行：${first:-空}）。" ;;
    esac
    bash -n "$tmp" || die "下载脚本语法检查失败，已放弃安装。"
  fi
  chmod 755 "$tmp" || die "chmod 755 失败：$tmp"
  mv -f "$tmp" "$XNS_INSTALL_PATH" || die "安装到 $XNS_INSTALL_PATH 失败。"
  trap - RETURN
  ok "已安装到 $XNS_INSTALL_PATH"
  info "之后可直接运行：sudo $XNS_INSTALL_PATH （或 sudo xns-dns）"
  info "自更新：curl -fsSL $url | sudo bash -s -- install"
}

cmd_uninstall() {
  xns_parse_flags "$@"
  load_config
  ensure_root_or_mock
  if [ "$OPT_DRY_RUN" = "1" ]; then
    printf '[dry-run] 恢复 initial 快照（如存在）\n'
    printf '[dry-run] 移除 drop-in、NM 配置、timer、%s\n' "$XNS_INSTALL_PATH"
    printf '[dry-run] 移除 %s（除非 --keep-backups）\n' "$XNS_BACKUP_DIR"
    return 0
  fi
  if [ "$OPT_YES" != "1" ]; then
    confirm "确认卸载 xns-dns 并恢复初始 DNS 配置？" || { info "已取消。"; return 0; }
  fi

  if [ -e "$XNS_BACKUP_DIR/initial" ]; then
    local snap; snap="$(resolve_snapshot initial)"
    info "恢复 initial 快照：$snap"
    restore_snapshot_files "$snap" || warn "恢复 initial 快照失败。"
  fi
  cmd_timer remove --quiet || true
  rm -f "$XNS_RESOLVED_DROPIN" "$XNS_NM_DROPIN"
  rm -f "$XNS_INSTALL_PATH"
  if [ "$OPT_KEEP_BACKUPS" = "1" ]; then
    info "已保留备份：$XNS_BACKUP_DIR"
  else
    rm -rf "$XNS_BACKUP_DIR"
  fi
  rm -rf "$XNS_ETC_DIR"
  run_systemctl restart systemd-resolved 2>/dev/null || true
  run_resolvectl flush-caches 2>/dev/null || true
  ok "已卸载。"
}

# -----------------------------------------------------------------------------
# 帮助 / 菜单
# -----------------------------------------------------------------------------
usage() {
  cat <<EOF
xns-dns ${XNS_VERSION} —— NovaXNS 原生 systemd-resolved DoT 管理器（Linux）

用法：
  sudo xns-dns                       交互式中文菜单
  sudo xns-dns <子命令> [选项]

子命令：
  bench                 并行测速全部 DoT 节点（RFC 7858）
  apply [--auto]        测速 → 优选 → 写入 resolved.conf.d → 自检（失败自动回滚）
  switch [--auto]       重新优选并切换（等同 apply）
  sync [凭据]           同步账号（TG 登录链接 / @NickID / DoH 地址 / 11 位 SUID）
                        TG 一键登录：${XNS_TG_BOT_URL}
  status                显示当前配置与服务状态
  doctor                体检系统与配置
  timer install|status|remove   定时巡检（每 15 分钟，防抖切换）
  auto-check            单次巡检：主节点失效立即切换，否则增益达标才切换
  restore [latest|initial|<时间戳>] [--list]   恢复备份快照
  install               把脚本安装到 /usr/local/bin/xns-dns（支持管道安装）
  uninstall [--keep-backups]                   卸载并恢复初始配置
  --help                显示本帮助
  --version             显示版本

选项：
  --dry-run             只展示计划，零磁盘/服务变更（apply/switch/restore/timer/uninstall）
  --nick <8位>          指定 @NickID（也可用 @前缀）
  --tag <标签>          设备标签（默认主机名，sanitize 为 [a-z0-9-]，最长 32）
  --ipv6                测速时只用 IPv6
  --doh                 bench 改为测试全部 20 个 DoH 节点
  --json                机器可读 JSON 输出
  --nodes-url <URL>     从 URL 加载自定义节点列表
  --no-global-route     不写入 Domains=~.（默认全局路由）
  --no-bench            复用上次优选结果直接应用
  --timeout <秒>        单次连接/查询超时（默认 5）
  --min-gain-ms <ms>    auto-check 最小切换增益（默认 20）
  --min-gain-pct <pct>  auto-check 最小切换增益百分比（默认 25）
  --yes                 无人值守确认（uninstall）
  --auto                apply/switch 全自动优选：最快主用 + 不同集群健康备用（无交互，可与 --yes / --dry-run 组合）
  --keep-backups        uninstall 时保留备份
  --list                restore --list 列出快照

自定义节点文件：
  ${XNS_CUSTOM_DOT}（可选），每行：key|端口列表|回退IP
  例：myhk|853 8853|203.0.113.10

测试用环境变量（普通用户无需关心）：
  XNS_ROOT              路径前缀，全部文件/服务操作限定在测试目录内
  XNS_MOCK_SYSTEMCTL_BIN / XNS_MOCK_RESOLVECTL_BIN   替换 systemctl/resolvectl
  XNS_MOCK_SYSTEMD_VER  伪装 systemd 主版本（<247 时只允许 853）
  XNS_MOCK_VERIFY_FAIL  置 1 强制连通性自检失败（测试死人来电开关回滚）
  XNS_MOCK_BENCH_JSON   用本地 JSON 桩替代真实 DoT 测速（测试用）
  XNS_SOURCE_ONLY=1     被 source 时只加载函数，不执行 main

自更新：
  curl -fsSL ${XNS_RAW_URL} | sudo bash -s -- install

许可证：MIT
EOF
}

cmd_menu() {
  load_config
  while true; do
    printf '\n%s================ xns-dns 主菜单 ================%s\n' "$C_CYN" "$C_RST" >&2
    printf '  1) 测速（DoT 全部节点）        2) 应用配置（自动优选+回滚保护）\n' >&2
    printf '  3) 切换优选                    4) 同步账号（TG / NickID / SUID）\n' >&2
    printf '  5) 状态                        6) 体检\n' >&2
    printf '  7) 定时巡检安装/查看/移除      8) 立即巡检（auto-check）\n' >&2
    printf '  9) 恢复备份                   10) 安装命令到系统\n' >&2
    printf ' 11) 卸载                       12) DoH 测速与配额\n' >&2
    printf '  0) 退出\n' >&2
    local choice=""
    xns_read_line choice "请选择" ""
    case "$choice" in
      1) cmd_bench ;;
      2)
        if [ -z "$XNS_NICK" ]; then
          local input=""; xns_read_line input "请粘贴 TG 登录链接（${XNS_TG_BOT_URL}）/ @NickID / DoH 地址 / 11 位 SUID"
          parse_credential_input "$input" || continue
        fi
        cmd_apply
        ;;
      3) cmd_switch ;;
      4)
        local input=""; xns_read_line input "请粘贴 TG 登录链接（${XNS_TG_BOT_URL}）/ @NickID / DoH 地址 / 11 位 SUID"
        [ -n "$input" ] && cmd_sync "$input"
        ;;
      5) cmd_status ;;
      6) cmd_doctor ;;
      7)
        local act=""; xns_read_line act "install / status / remove" "status"
        cmd_timer "$act"
        ;;
      8) cmd_auto_check ;;
      9)
        local t=""; xns_read_line t "恢复目标（latest / initial / 时间戳，--list 查看）" "latest"
        cmd_restore "$t"
        ;;
      10) cmd_install ;;
      11) cmd_uninstall ;;
      12)
        OPT_DOH=1 cmd_bench --doh
        ;;
      0|q|Q) info "再见。"; break ;;
      *) warn "无效选择：$choice" ;;
    esac
    xns_read_line _ "按回车返回菜单" "" >/dev/null 2>&1 || true
  done
}

# -----------------------------------------------------------------------------
# main
# -----------------------------------------------------------------------------
main() {
  load_config
  if [ $# -eq 0 ]; then
    cmd_menu
    return 0
  fi
  local cmd="$1"; shift
  case "$cmd" in
    bench)      cmd_bench "$@" ;;
    apply)      cmd_apply "$@" ;;
    switch)     cmd_switch "$@" ;;
    sync)       cmd_sync "$@" ;;
    status)     cmd_status "$@" ;;
    doctor)     cmd_doctor "$@" ;;
    timer)      cmd_timer "$@" ;;
    auto-check) cmd_auto_check "$@" ;;
    restore)    cmd_restore "$@" ;;
    install)    cmd_install "$@" ;;
    uninstall)  cmd_uninstall "$@" ;;
    menu)       cmd_menu ;;
    --help|-h|help) usage ;;
    --version|-v)   printf 'xns-dns %s\n' "$XNS_VERSION" ;;
    *) err "未知命令：$cmd"; usage >&2; exit 1 ;;
  esac
}

# 允许测试脚本 source 后直接单测函数
if [ "${XNS_SOURCE_ONLY:-0}" = "1" ]; then
  if [ "${BASH_SOURCE[0]:-}" != "$0" ]; then
    return 0 2>/dev/null || true
  fi
  exit 0
fi

main "$@"
