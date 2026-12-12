#!/usr/bin/env bash
# singbox-lite: 全二进制轻量版节点（sing-box + nginx），不用 Docker、不用面板。
#
# 五协议 + 伪装站，按需选装（默认一个都不选，至少选一个协议）：
#   reality  VLESS+Reality，SNI 为用户输入的域名（不扫描、不验可用性）
#   anytls   AnyTLS 独立 TCP 端口（默认 8443），TLS 用伪装域名+证书
#   hy2      Hysteria2 UDP，TLS 用伪装域名+证书，Salamander 混淆默认开，
#            masquerade 指向伪装站
#   cdn      VLESS+WS 经 Cloudflare 橙云回源，任意回源端口 + Origin Rule，
#            客户端统一显示优选域名 cf.877774.xyz:443
#   ss2022   SS2022 多用户入站（中转站用，随机端口 20000-59999）
#   camo     公司内部门户伪装站（登录框不收集、不传输任何输入）
#
# WARP 可选（默认关）：direct 用户访问指定域名改走 Cloudflare WARP
# （免费版/ZT 注册或手动 wg-quick），中转用户不受影响。
#
# 出站池 = direct（常驻，始终绑全部已启用协议，不参与绑定调整）
# + 多条具名中转出站；中转出站可绑定任意条入站协议，也可一条不绑
# （仅存储，不生成节点，之后绑定才进节点池）；只生成绑定的
# 「协议 × 出站」组合，route 按 auth_user 路由。
# 节点服务器地址用本机 IPv4/IPv6（CDN 例外用优选域名），SNI/Host 仍为域名，
# 避免客户端链式代理时的 DNS 解析问题。
#
# 目标仓库: https://github.com/ahua80-arch/singbox
# 设计: 要么安装、要么卸载干净；没有备份/恢复、订阅、流量统计、系统调优。
# Token/凭据只存本机 0600 文件，不回显、不进日志。

set -euo pipefail

SCRIPT_VERSION="2.4.3"
STATE_VERSION="2"
REPO_URL="https://github.com/ahua80-arch/singbox"
DEFAULT_UPDATE_URL="https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh"

PREFIX="${SINGBOX_LITE_PREFIX:-}"
OPT_DIR="${PREFIX}/opt/singbox-lite"
BIN_PATH="${OPT_DIR}/bin/sing-box"
ACME_HOME="${OPT_DIR}/acme"
ETC_DIR="${PREFIX}/etc/singbox-lite"
ENV_PATH="${ETC_DIR}/env"
CONFIG_PATH="${ETC_DIR}/config.json"
NGINX_CONF="${ETC_DIR}/nginx.conf"
CERT_PATH="${ETC_DIR}/cert.pem"
KEY_PATH="${ETC_DIR}/key.pem"
CAMO_CERT_PATH="${ETC_DIR}/camo-cert.pem"
CAMO_KEY_PATH="${ETC_DIR}/camo-key.pem"
OUTBOUNDS_DIR="${ETC_DIR}/outbounds"
CREDENTIALS_DIR="${ETC_DIR}/credentials"
NODES_PATH="${ETC_DIR}/nodes.txt"
DDNS_STATUS_PATH="${ETC_DIR}/ddns-status"
WARP_CRED_PATH="${ETC_DIR}/warp.json"
RENEW_STATUS_PATH="${ETC_DIR}/renew-status"
WEB_ROOT="${PREFIX}/var/www/singbox-lite"
LOG_DIR="${PREFIX}/var/log/singbox-lite"
CACHE_DIR="${PREFIX}/var/cache/singbox-lite"
UNIT_DIR="${PREFIX}/etc/systemd/system"
SHORTCUT_PATH="${PREFIX}/usr/local/bin/singbox"
LOGROTATE_PATH="${PREFIX}/etc/logrotate.d/singbox-lite"
CERT_BACKUP_DIR="${PREFIX}/root/singbox-lite-cert-backup"
LOCK_PATH="${PREFIX}/run/singbox-lite.lock"
SERVICE_USER="singboxlite"
OS_RELEASE_FILE="${SINGBOX_LITE_OS_RELEASE:-/etc/os-release}"
GITHUB_API_LATEST="https://api.github.com/repos/SagerNet/sing-box/releases/latest"
CF_API_BASE="${SINGBOX_CF_API_BASE:-https://api.cloudflare.com/client/v4}"
WARP_API_HOST="${SINGBOX_WARP_API_HOST:-https://api.cloudflareclient.com}"
# WARP 注册无公开的客户端版本查询接口：内置已知版本候选（新→旧），
# 注册被版本相关错误拒绝时自动换下一候选重试，成功版本存状态优先用。
# 格式: 接口路径|CF-Client-Version|User-Agent
WARP_CLIENT_CANDIDATES="v0a5641|a-6.38.9-5641|1.1.1.1/6.38.9-5641 (Android 16.0.0)
v0a2158|a-7.21-0721|okhttp/3.12.1
v0a2158|a-6.10-2158|okhttp/3.12.1"
ACME_VERSION="3.1.8"
ACME_TARBALL_URL="https://github.com/acmesh-official/acme.sh/archive/refs/tags/${ACME_VERSION}.tar.gz"
DEFAULT_CDN_PREFERRED_DOMAIN="cf.877774.xyz"

DEFAULT_PORT=443
DEFAULT_ANYTLS_PORT=8443
INTERNAL_REALITY_PORT=10444
INTERNAL_HTTPS_PORT=11443
INTERNAL_HTTP_PORT=18080
INTERNAL_CDN_WS_PORT=10446
HTTP_PORT=80
PROTOCOL_FEATURES="reality anytls hy2 cdn ss2022"

ASSUME_YES=0
APT_UPDATED=0
UPDATE_ALL=0
SCRIPT_UPDATED=0
DELETE_DNS=0
KEEP_CERT=0
UNINSTALL_FULL=0
WITH_FEATURES=""
CLI_PORT=""
CLI_CDN_ORIGIN_PORT=""
CLI_ANYTLS_PORT=""
CLI_BIND_FEATURES=""
CLI_BIND_SET=0
CLI_NODE_NAME_PREFIX=""
CLI_NODE_NAME_PREFIX_SET=0
FIREWALL_AUTO_CLI=""
INSTALL_ARMED=0
INSTALL_OK=0
TMP_DIR=""
DL_TMP=""
CREATED_USER=0
DOWNLOADED_VERSION=""
CHANGE_BACKUP=""
CF_HTTP_CODE=""
CF_ZONES_JSON="[]"
CF_MISSING_PERMISSIONS=""
CF_OPTIONAL_MISSING=""
PENDING_OUTBOUND_NAMES=()
PENDING_OUTBOUND_FILES=()
PENDING_OUTBOUND_BINDINGS=()
CLI_OUTBOUND_SPECS=()
CLI_WARP_MODE=""
CLI_WARP_ORG=""
CLI_WARP_DOMAINS=""
CLI_WARP_WG_FILE=""
CLI_WARP_EMAIL=""
CLI_WARP_ZT_METHOD=""
INSTALL_INTERACTIVE=0

reset_cfg() {
    CFG_TOKEN="" CFG_ZONE="" CFG_CAMO_ZONE="" CFG_ZONE_ID="" CFG_CAMO_ZONE_ID=""
    CFG_CAMO_PREFIX="" CFG_CDN_PREFIX=""
    CFG_CAMO_DOMAIN="" CFG_CDN_DOMAIN=""
    CFG_LEGACY_NODE_DOMAIN=""
    CFG_FEATURES="" CFG_PORT="${DEFAULT_PORT}"
    CFG_ANYTLS_PORT="${DEFAULT_ANYTLS_PORT}"
    CFG_CDN_ORIGIN_PORT="" CFG_CDN_PREFERRED_DOMAIN="${DEFAULT_CDN_PREFERRED_DOMAIN}"
    CFG_CDN_PATH="" CFG_REALITY_TARGET=""
    CFG_REALITY_UUID="" CFG_REALITY_PRIVATE_KEY="" CFG_REALITY_PUBLIC_KEY=""
    CFG_REALITY_SHORT_ID=""
    CFG_HY2_OBFS=1 CFG_HY2_OBFS_PASSWORD=""
    CFG_SS_PORT="" CFG_SS_SERVER_PSK="" CFG_SS_ALLOW_IP=""
    CFG_PUBLIC_IPV4="" CFG_PUBLIC_IPV6="" CFG_NODE_NAME_PREFIX=""
    CFG_NODE_NAME_PREFIX_SET=0
    CFG_ACME_EMAIL="" CFG_VERSION="" CFG_USER_CREATED=0 CFG_NGINX_BY_US=0
    CFG_SSL_ORIGINAL="" CFG_SSL_CHANGED=0 CFG_FIREWALL_RULES=""
    CFG_CAMO_SSL_ORIGINAL="" CFG_CAMO_SSL_CHANGED=0
    CFG_SEPARATE_CAMO_ZONE=0
    CFG_CAMO_COMPANY="" CFG_CAMO_THEME=""
    CFG_WARP_ENABLED=0 CFG_WARP_MODE="" CFG_WARP_ORG="" CFG_WARP_EMAIL=""
    CFG_WARP_DOMAINS="" CFG_WARP_READY=0 CFG_WARP_CLIENT=""
    CFG_CAMO_NEWS_DAYS="" CFG_CAMO_UPTIME="" CFG_CAMO_EMPLOYEES=""
    CFG_CAMO_OFFICES="" CFG_CAMO_EXT=""
}
reset_cfg

log()  { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }
die()  { printf '错误: %s\n' "$*" >&2; exit 1; }

cleanup_tmp() {
    [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ] && rm -rf "${TMP_DIR}"
    TMP_DIR=""
    [ -n "${DL_TMP}" ] && [ -d "${DL_TMP}" ] && rm -rf "${DL_TMP}"
    DL_TMP=""
    return 0
}

make_tmp() {
    [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ] && return 0
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite.XXXXXX")"
}

detect_arch() {
    case "$1" in
        x86_64|amd64)  printf 'amd64\n' ;;
        aarch64|arm64) printf 'arm64\n' ;;
        *) return 1 ;;
    esac
}

detect_os() {
    [ -r "${OS_RELEASE_FILE}" ] \
        || die "读不到 ${OS_RELEASE_FILE}，无法确认系统类型。仅支持 Debian/Ubuntu + systemd。"
    local id="" id_like="" line
    while IFS= read -r line; do
        case "${line}" in
            ID=*)      id="${line#ID=}" ;;
            ID_LIKE=*) id_like="${line#ID_LIKE=}" ;;
        esac
    done < "${OS_RELEASE_FILE}"
    id="${id%\"}"; id="${id#\"}"
    id_like="${id_like%\"}"; id_like="${id_like#\"}"
    case " ${id} ${id_like} " in
        *" debian "*|*" ubuntu "*) return 0 ;;
        *) die "当前系统 (${id:-未知}) 不是 Debian/Ubuntu，本脚本不支持，已停止且未修改系统。" ;;
    esac
}

require_root() {
    [ "${EUID}" -eq 0 ] || die "需要 root 权限运行（例如 sudo $0）。"
}

require_systemd() {
    command -v systemctl >/dev/null 2>&1 \
        || die "找不到 systemctl，本脚本需要 systemd，已停止。"
    if [ -z "${PREFIX}" ] && [ ! -d /run/systemd/system ]; then
        die "systemd 没有在运行（/run/systemd/system 不存在），本脚本需要 systemd，已停止。"
    fi
}

validate_port() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

validate_hostname() {
    case "$1" in
        ''|.*|*.|-*|*-|*..*|*[!A-Za-z0-9.-]*) return 1 ;;
    esac
    [ "${#1}" -le 253 ]
}

validate_prefix() {
    [ "$1" = "@" ] && return 0
    case "$1" in
        ''|.*|*.|-*|*-|*..*|*[!A-Za-z0-9.-]*) return 1 ;;
    esac
    [ "${#1}" -le 200 ]
}

validate_ipv4() {
    local IFS='.' part count=0
    for part in $1; do
        count=$((count + 1))
        case "${part}" in ''|*[!0-9]*) return 1 ;; esac
        [ "${part}" -le 255 ] || return 1
    done
    [ "${count}" -eq 4 ]
}

validate_ipv6() {
    case "$1" in
        *:*) ;;
        *) return 1 ;;
    esac
    case "$1" in *[!0-9A-Fa-f:.]*) return 1 ;; esac
    return 0
}

domain_in_zone() {
    [ "$1" = "$2" ] && return 0
    case "$1" in *".$2") return 0 ;; *) return 1 ;; esac
}

normalize_domain() {
    local d
    d="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    printf '%s' "${d%.}"
}

join_domain() {
    if [ "$1" = "@" ] || [ -z "$1" ]; then
        printf '%s' "$2"
    else
        printf '%s.%s' "$(normalize_domain "$1")" "$2"
    fi
}

feature_enabled() {
    case ",${CFG_FEATURES}," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

normalize_features() {
    local input="$1" f out="" cleaned
    cleaned="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
    local IFS=','
    for f in ${cleaned}; do
        [ -n "${f}" ] || continue
        case "${f}" in
            reality|anytls|hy2|cdn|ss2022|camo) ;;
            *) die "未知功能: ${f}（可选 reality/anytls/hy2/cdn/ss2022/camo）。" ;;
        esac
    done
    # anytls/hy2 的 TLS 用伪装域名+证书，自动带上 camo（伪装站网页随之开启）。
    case ",${cleaned}," in
        *",anytls,"*|*",hy2,"*)
            case ",${cleaned}," in *",camo,"*) ;; *) cleaned="${cleaned},camo" ;; esac
            ;;
    esac
    for f in reality anytls hy2 cdn ss2022 camo; do
        case ",${cleaned}," in
            *",${f},"*) out="${out:+${out},}${f}" ;;
        esac
    done
    [ -n "${out}" ] || die "至少要选一个协议（reality/anytls/hy2/cdn/ss2022；只选伪装站 camo 不算）。"
    printf '%s' "${out}"
}

validate_feature_selection() {
    local f
    for f in ${PROTOCOL_FEATURES}; do
        case ",$1," in *",${f},"*) return 0 ;; esac
    done
    die "至少要选一个协议（reality/anytls/hy2/cdn/ss2022；只选伪装站 camo 不算），请重新选择。"
}

enabled_protocols() {
    local f
    for f in ${PROTOCOL_FEATURES}; do
        feature_enabled "${f}" && printf '%s\n' "${f}"
    done
}

needs_cf_cert() {
    feature_enabled anytls || feature_enabled hy2 \
        || feature_enabled cdn || feature_enabled camo
}

needs_nginx() {
    # AnyTLS 独立端口直连 sing-box，不经 nginx；hy2 经自动带上的 camo 需要。
    feature_enabled reality || feature_enabled cdn || feature_enabled camo
}

camo_cert_path() {
    if separate_camo_cert; then printf '%s' "${CAMO_CERT_PATH}"; else printf '%s' "${CERT_PATH}"; fi
}

camo_key_path() {
    if separate_camo_cert; then printf '%s' "${CAMO_KEY_PATH}"; else printf '%s' "${KEY_PATH}"; fi
}

separate_camo_zone() {
    [ -n "${CFG_CAMO_ZONE:-}" ] && [ -n "${CFG_ZONE:-}" ] \
        && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]
}

separate_camo_cert() {
    # 只有伪装与 CDN 都在、且分属不同主域名时才分两张证书；
    # 无 CDN 时伪装证书就是主证书（AnyTLS/Hy2 也用它）。
    feature_enabled camo && feature_enabled cdn || return 1
    [ "${CFG_SEPARATE_CAMO_ZONE:-0}" = "1" ] && return 0
    [ -n "${CFG_CAMO_ZONE}" ] && [ -n "${CFG_ZONE}" ] \
        && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]
}

reality_conflict_reason() {
    local target d
    target="$(normalize_domain "$1")"
    for d in "${CFG_CAMO_DOMAIN:-}" "${CFG_CDN_DOMAIN:-}"; do
        [ -n "${d}" ] || continue
        if [ "${target}" = "$(normalize_domain "${d}")" ]; then
            printf '与自有域名 %s 相同' "${d}"
            return 0
        fi
    done
    return 1
}

domain_resolves_to_ip() {
    [ -n "$2" ] || return 1
    if validate_ipv6 "$2"; then
        getent ahostsv6 "$1" 2>/dev/null | awk '{print $1}' | sort -u \
            | grep -qix "$2"
    else
        getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u \
            | grep -qx "$2"
    fi
}

validate_reality_target() {
    local reason ip
    validate_hostname "$1" || die "Reality 域名不合法: $1"
    if reason="$(reality_conflict_reason "$1")"; then
        die "Reality 域名 $1 与自有域名冲突（${reason}），SNI 分流会撞，已拒绝。请换一个域名。"
    fi
    for ip in "${CFG_PUBLIC_IPV4:-}" "${CFG_PUBLIC_IPV6:-}"; do
        [ -n "${ip}" ] || continue
        if domain_resolves_to_ip "$1" "${ip}"; then
            die "Reality 域名 $1 解析到本机 IP ${ip}，会形成回环，已拒绝。"
        fi
    done
}

confirm() {
    [ "${ASSUME_YES}" -eq 1 ] && return 0
    if [ ! -t 0 ]; then
        die "当前不是交互终端，且没有加 --yes，已停止。非交互运行请加 --yes 并给全参数。"
    fi
    local answer=""
    printf '%s [y/N] ' "$1"
    read -r answer || true
    case "${answer}" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) die "已取消，未做改动。" ;;
    esac
}

ask_yes_no() {
    local answer=""
    if [ "$2" = "y" ]; then
        printf '%s [Y/n] ' "$1"
    else
        printf '%s [y/N] ' "$1"
    fi
    read -r answer || true
    case "${answer}" in
        '') [ "$2" = "y" ] ;;
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}\$"
        return $?
    fi
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
        exec 3>&- 3<&-
        return 0
    fi
    return 1
}

udp_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -ulnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}\$"
        return $?
    fi
    return 1
}

port_occupant() {
    local flag="-tlnp"
    [ "$2" = "udp" ] && flag="-ulnp"
    ss ${flag} 2>/dev/null | grep -E "[:.]$1[[:space:]]" | head -n 1 \
        | sed -n 's/.*users:(\(.*\))/\1/p'
}

check_port_free() {
    local port="$1" proto="$2" what="$3" occupant=""
    if [ "${proto}" = "udp" ]; then
        udp_port_in_use "${port}" || return 0
    else
        port_in_use "${port}" || return 0
    fi
    occupant="$(port_occupant "${port}" "${proto}")"
    die "端口 ${port}/${proto}（${what}）已被占用${occupant:+，占用进程: ${occupant}}。已拒绝，不强占。请先释放该端口或换端口。"
}

validate_port_conflicts() {
    # 各对外 TCP 端口互不冲突（主端口/AnyTLS/CDN回源/SS2022/80）。
    local seen="" entry port what
    for entry in \
        "${CFG_PORT}:主端口" \
        "$(feature_enabled anytls && printf '%s:AnyTLS端口' "${CFG_ANYTLS_PORT}")" \
        "$(feature_enabled cdn && printf '%s:CDN回源端口' "${CFG_CDN_ORIGIN_PORT}")" \
        "$(feature_enabled ss2022 && [ -n "${CFG_SS_PORT}" ] && printf '%s:SS2022端口' "${CFG_SS_PORT}")" \
        "$(feature_enabled camo && printf '%s:HTTP跳转端口' "${HTTP_PORT}")"
    do
        [ -n "${entry}" ] || continue
        port="${entry%%:*}"; what="${entry#*:}"
        [ -n "${port}" ] || continue
        # CDN 回源与主端口相同是允许的（共用 nginx 监听）。
        if [ "${what}" = "CDN回源端口" ] && [ "${port}" = "${CFG_PORT}" ]; then
            continue
        fi
        case " ${seen} " in
            *" ${port} "*)
                die "端口冲突: ${what} ${port} 与其他已选端口相同，请换一个端口。" ;;
        esac
        seen="${seen} ${port}"
    done
    # AnyTLS 端口不能撞内部端口
    if feature_enabled anytls; then
        case "${CFG_ANYTLS_PORT}" in
            "${INTERNAL_REALITY_PORT}"|"${INTERNAL_HTTPS_PORT}"|\
            "${INTERNAL_HTTP_PORT}"|"${INTERNAL_CDN_WS_PORT}")
                die "AnyTLS 端口 ${CFG_ANYTLS_PORT} 与内部端口冲突，请换一个端口。" ;;
        esac
    fi
}

pick_free_port() {
    local lo="$1" hi="$2" proto="${3:-tcp}" tries=0 candidate span
    span=$((hi - lo + 1))
    while [ "${tries}" -lt 80 ]; do
        candidate=$((lo + RANDOM % span))
        case "${candidate}" in
            "${INTERNAL_REALITY_PORT}"|"${INTERNAL_HTTPS_PORT}"|\
            "${INTERNAL_HTTP_PORT}"|"${INTERNAL_CDN_WS_PORT}"|"${HTTP_PORT}"|\
            "${CFG_PORT:-}"|"${CFG_ANYTLS_PORT:-}"|"${CFG_CDN_ORIGIN_PORT:-}")
                tries=$((tries + 1)); continue ;;
        esac
        if [ "${proto}" = "tcp" ] && port_in_use "${candidate}"; then
            tries=$((tries + 1)); continue
        fi
        if [ "${proto}" = "udp" ] && udp_port_in_use "${candidate}"; then
            tries=$((tries + 1)); continue
        fi
        if [ "${proto}" = "both" ] \
            && { port_in_use "${candidate}" || udp_port_in_use "${candidate}"; }; then
            tries=$((tries + 1)); continue
        fi
        printf '%s' "${candidate}"
        return 0
    done
    return 1
}

pick_free_ss_port() {
    pick_free_port 20000 59999 both
}

resolve_cdn_origin_port() {
    local spec
    spec="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "${spec}" in
        ''|random)
            pick_free_port 20000 59999 tcp \
                || die "CDN 回源随机端口多次冲突，请用 CDN_ORIGIN_PORT 手动指定一个未占用端口。" ;;
        *)
            validate_port "${spec}" \
                || die "CDN 回源端口不合法: ${1}（应为 1-65535 的任意未占用端口，靠 Origin Rule 回源）。"
            printf '%s' "${spec}" ;;
    esac
}

url_encode() {
    local s="$1" out="" c i
    local LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "${c}" in
            [A-Za-z0-9.~_-]) out+="${c}" ;;
            *) printf -v c '%%%02X' "'${c}"; out+="${c}" ;;
        esac
    done
    printf '%s' "${out}"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "${s}"
}

gen_password() { openssl rand -hex 24; }
gen_uuid() {
    local uuid=""
    if [ -x "${BIN_PATH}" ]; then
        uuid="$("${BIN_PATH}" generate uuid 2>/dev/null || true)"
    fi
    [ -n "${uuid}" ] || uuid="$(cat /proc/sys/kernel/random/uuid)"
    printf '%s' "${uuid}"
}
b64_encode() { printf '%s' "$1" | openssl base64 -A; }
b64_decode() { printf '%s' "$1" | openssl base64 -d -A 2>/dev/null || true; }

validate_outbound_name() {
    case "$1" in
        direct|proxy|warp) return 1 ;;
        ''|*[!A-Za-z0-9_-]*|-*|_*) return 1 ;;
    esac
    [ "${#1}" -le 32 ]
}

outbound_names() {
    local f
    [ -d "${OUTBOUNDS_DIR}" ] || return 0
    for f in "${OUTBOUNDS_DIR}"/*.json; do
        [ -e "${f}" ] || continue
        basename "${f}" .json
    done | sort
}

all_outbound_names() {
    printf 'direct\n'
    outbound_names
}

cred_field() {
    jq -r --arg f "$2" '.[$f] // ""' "${CREDENTIALS_DIR}/$1.json" 2>/dev/null
}

normalize_bindings() {
    local input="$1" f out="" cleaned
    cleaned="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
    # 空 / none = 不绑定任何入站（仅存储出站），返回空。
    if [ -z "${cleaned}" ] || [ "${cleaned}" = "none" ]; then
        printf ''
        return 0
    fi
    if [ "${cleaned}" = "all" ]; then
        for f in ${PROTOCOL_FEATURES}; do
            feature_enabled "${f}" && out="${out:+${out},}${f}"
        done
        [ -n "${out}" ] || die "当前没有已启用协议可绑定。"
        printf '%s' "${out}"
        return 0
    fi
    local IFS=','
    for f in ${cleaned}; do
        [ -n "${f}" ] || continue
        case " ${PROTOCOL_FEATURES} " in
            *" ${f} "*) ;;
            *) die "绑定协议不合法: ${f}（可选 reality/anytls/hy2/cdn/ss2022）。" ;;
        esac
        feature_enabled "${f}" \
            || die "协议 ${f} 当前未启用，不能绑定。已启用: ${CFG_FEATURES}"
    done
    unset IFS
    for f in ${PROTOCOL_FEATURES}; do
        case ",${cleaned}," in
            *",${f},"*) out="${out:+${out},}${f}" ;;
        esac
    done
    [ -n "${out}" ] || die "绑定协议不合法: ${input}（可选 reality/anytls/hy2/cdn/ss2022、all，或 none 不绑定）。"
    printf '%s' "${out}"
}

outbound_bindings() {
    # direct 不参与绑定调整：始终绑全部已启用协议（-direct 节点常驻）。
    local raw=""
    if [ "$1" = "direct" ]; then
        raw="all"
    elif [ -f "${CREDENTIALS_DIR}/$1.json" ]; then
        raw="$(cred_field "$1" bindings)"
    fi
    if [ "${raw}" = "none" ]; then
        printf ''
        return 0
    fi
    if [ "${raw}" = "all" ]; then
        local f out=""
        for f in ${PROTOCOL_FEATURES}; do
            feature_enabled "${f}" && out="${out:+${out},}${f}"
        done
        printf '%s' "${out}"
    else
        printf '%s' "${raw}"
    fi
}

outbound_bound_to() {
    case ",$(outbound_bindings "$1")," in
        *",$2,"*) return 0 ;;
        *) return 1 ;;
    esac
}

bound_outbounds_for() {
    local name
    for name in $(all_outbound_names); do
        outbound_bound_to "${name}" "$1" && printf '%s\n' "${name}"
    done
}

bindings_display() {
    # $1 出站名。未绑定标注「未绑定（仅存储）」，供状态/列表显示。
    local b
    b="$(outbound_bindings "$1")"
    if [ -n "${b}" ]; then
        printf '%s' "${b}"
    else
        printf '未绑定（仅存储）'
    fi
}

node_pool_empty() {
    local proto
    for proto in ${PROTOCOL_FEATURES}; do
        feature_enabled "${proto}" || continue
        [ -n "$(bound_outbounds_for "${proto}")" ] && return 1
    done
    return 0
}

warn_if_node_pool_empty() {
    if node_pool_empty; then
        warn "当前没有任何出站绑定入站协议，节点池为空（没有可用节点）。出站数据都还在，在修改菜单「出站管理 -> 改绑定」或用 singbox set-binding <出站名> <协议列表|all> 绑回即可。"
    fi
}

gen_credentials() {
    # $1 出站名；$2 绑定列表（all / 协议列表 / none 或空=不绑定仅存储）。
    # 不传 $2 = 保留旧绑定；传了空/none = 显式清空绑定（存 none 哨兵，
    # 与旧状态「无绑定字段」区分）。direct 例外：始终绑全部，忽略 $2。
    local name="$1" bindings="${2:-}" bindings_given=0
    [ $# -ge 2 ] && bindings_given=1
    mkdir -p "${CREDENTIALS_DIR}"
    chmod 700 "${CREDENTIALS_DIR}"
    local file="${CREDENTIALS_DIR}/${name}.json"
    local uuid="" anytls_pw="" hy2_pw="" cdn_uuid="" ss_psk="" old_bindings=""
    if [ -f "${file}" ]; then
        uuid="$(cred_field "${name}" uuid)"
        anytls_pw="$(cred_field "${name}" anytls_password)"
        hy2_pw="$(cred_field "${name}" hy2_password)"
        cdn_uuid="$(cred_field "${name}" cdn_uuid)"
        ss_psk="$(cred_field "${name}" ss_user_psk)"
        old_bindings="$(cred_field "${name}" bindings)"
    fi
    if [ "${name}" = "direct" ]; then
        bindings="all"
    elif [ "${bindings_given}" -eq 1 ]; then
        [ -n "${bindings}" ] || bindings="none"
    else
        bindings="${old_bindings}"
        [ -n "${bindings}" ] || bindings="none"
    fi
    local effective="${bindings}"
    if [ "${effective}" = "all" ]; then
        effective="$(normalize_bindings all 2>/dev/null || printf '')"
    elif [ "${effective}" = "none" ]; then
        effective=""
    fi
    case ",${effective}," in *",reality,"*) [ -n "${uuid}" ] || uuid="$(gen_uuid)" ;; esac
    case ",${effective}," in *",anytls,"*) [ -n "${anytls_pw}" ] || anytls_pw="$(gen_password)" ;; esac
    case ",${effective}," in *",hy2,"*) [ -n "${hy2_pw}" ] || hy2_pw="$(gen_password)" ;; esac
    case ",${effective}," in *",cdn,"*) [ -n "${cdn_uuid}" ] || cdn_uuid="$(gen_uuid)" ;; esac
    case ",${effective}," in *",ss2022,"*) [ -n "${ss_psk}" ] || ss_psk="$(openssl rand -base64 16 | tr -d '\n')" ;; esac
    jq -n --arg uuid "${uuid}" --arg anytls "${anytls_pw}" \
        --arg hy2 "${hy2_pw}" --arg cdn "${cdn_uuid}" --arg ss "${ss_psk}" \
        --arg bindings "${bindings}" \
        '{uuid: $uuid, anytls_password: $anytls, hy2_password: $hy2,
          cdn_uuid: $cdn, ss_user_psk: $ss, bindings: $bindings}' \
        > "${file}.tmp"
    chmod 600 "${file}.tmp"
    mv "${file}.tmp" "${file}"
}

set_outbound_bindings() {
    local normalized
    normalized="$(normalize_bindings "$2")"
    gen_credentials "$1" "${normalized}"
}

reset_credential_fields() {
    local name="$1" proto="$2" file="${CREDENTIALS_DIR}/$1.json"
    [ -f "${file}" ] || die "没有出站 ${name} 的凭据。"
    local jq_expr='.'
    case "${proto}" in
        reality) jq_expr='.uuid = ""' ;;
        anytls) jq_expr='.anytls_password = ""' ;;
        hy2) jq_expr='.hy2_password = ""' ;;
        cdn) jq_expr='.cdn_uuid = ""' ;;
        ss2022) jq_expr='.ss_user_psk = ""' ;;
        all) jq_expr='.uuid = "" | .anytls_password = "" | .hy2_password = ""
                        | .cdn_uuid = "" | .ss_user_psk = ""' ;;
        *) die "未知协议: ${proto}" ;;
    esac
    jq "${jq_expr}" "${file}" > "${file}.tmp"
    chmod 600 "${file}.tmp"
    mv "${file}.tmp" "${file}"
    gen_credentials "${name}"
}

validate_outbound_json() {
    local file="$1"
    command -v jq >/dev/null 2>&1 || die "缺少 jq，无法校验 JSON。"
    jq -e 'type == "object"' "${file}" >/dev/null 2>&1 \
        || die "${file} 不是合法的 JSON 对象。应提供单个 sing-box outbound 对象，如 {\"type\":\"shadowsocks\",\"server\":\"203.0.113.1\",\"server_port\":23456,\"method\":\"2022-blake3-aes-128-gcm\",\"password\":\"...\"}。"
    local otype server server_port
    otype="$(jq -r '.type // ""' "${file}")"
    case "${otype}" in
        shadowsocks|anytls|vless|vmess|trojan|hysteria2|hysteria|tuic|socks|http|wireguard|ssh|naive|shadowtls) ;;
        '') die "outbound JSON 缺少 type 字段。" ;;
        *) die "不支持的 outbound type: ${otype}。" ;;
    esac
    server="$(jq -r '.server // ""' "${file}")"
    server_port="$(jq -r '.server_port // ""' "${file}")"
    if [ "${otype}" != "wireguard" ]; then
        [ -n "${server}" ] || die "outbound JSON 缺少 server 字段。"
        validate_port "${server_port}" \
            || die "outbound JSON 的 server_port 不合法: ${server_port:-空}。"
    fi
    case "${otype}" in
        shadowsocks)
            jq -e '.method and .password' "${file}" >/dev/null \
                || die "shadowsocks outbound 需要 method 与 password 字段。" ;;
        vless|vmess)
            jq -e '.uuid' "${file}" >/dev/null \
                || die "${otype} outbound 需要 uuid 字段。" ;;
        anytls|trojan|hysteria2|tuic)
            jq -e '.password' "${file}" >/dev/null \
                || die "${otype} outbound 需要 password 字段。" ;;
    esac
    printf '%s' "${otype}"
}

outbound_udp_note() {
    case "$1" in
        shadowsocks|anytls|hysteria2|hysteria|tuic)
            printf 'UDP 原生支持' ;;
        socks) printf 'UDP 需中转端支持 UDP ASSOCIATE，Hy2 经此出站可能不通' ;;
        vless|vmess) printf 'UDP 需 UoT 支持，Hy2 经此出站可能不通' ;;
        *) printf 'UDP 支持取决于出站协议，Hy2 经此出站请实测' ;;
    esac
}

# ---------- 节点链接解析（自定义出站输入） ----------
# 支持 ss://、vless://、vmess://、trojan://、hysteria2://（hy2://）、
# tuic://、anytls://、socks5:// / socks://、http:// / https:// 代理链接，
# 转 sing-box outbound JSON。wireguard/shadowtls/naive/ssh 等无通用链接
# 格式的类型明确报错，提示改用 outbound JSON。
# 解析失败只报错返回 1（不 die），交互调用方提示重输/跳过，不中断安装。

url_decode() {
    # $1 待解码串；$2=plus 时 '+' 按空格（仅链接 #名称用）。
    local s="$1" out="" i c hex
    [ "${2:-}" = "plus" ] && s="${s//+/ }"
    local LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        if [ "${c}" = "%" ] && [ $((i + 2)) -lt ${#s} ]; then
            hex="${s:i+1:2}"
            case "${hex}" in
                [0-9A-Fa-f][0-9A-Fa-f])
                    printf -v c '\\x%s' "${hex}"
                    # shellcheck disable=SC2059
                    printf -v c "${c}"
                    i=$((i + 2)) ;;
            esac
        fi
        out+="${c}"
    done
    printf '%s' "${out}"
}

b64url_decode() {
    # base64 / base64url 解码（容忍缺 padding）；非法字符返回 1。
    local s="$1" pad
    case "${s}" in ''|*[!A-Za-z0-9+/=_-]*) return 1 ;; esac
    s="$(printf '%s' "${s}" | tr '_-' '/+')"
    pad=$(( (4 - ${#s} % 4) % 4 ))
    while [ "${pad}" -gt 0 ]; do s="${s}="; pad=$((pad - 1)); done
    printf '%s' "${s}" | openssl base64 -d -A 2>/dev/null
}

sanitize_outbound_name() {
    # 链接 #名称 -> 合法出站名：URL 解码后非法字符折叠为连字符，
    # 去首尾连字符/下划线，截断 32 位；清洗后为空输出空。
    local name
    name="$(url_decode "$1" plus)"
    name="$(printf '%s' "${name}" | tr -c 'A-Za-z0-9_-' '-' \
        | sed -e 's/-\{2,\}/-/g' -e 's/^[-_]*//' -e 's/[-_]*$//')"
    name="${name:0:32}"
    name="$(printf '%s' "${name}" | sed -e 's/[-_]*$//')"
    case "${name}" in direct|proxy|warp) name="${name}-relay" ;; esac
    printf '%s' "${name}"
}


query_param() {
    # $1 query 串；其余参数为候选键名（大小写敏感，逐个试）。
    # 输出第一个命中的值（URL 解码）；无命中输出空。
    local query="$1"; shift
    local pair key value want
    local IFS='&'
    # shellcheck disable=SC2206
    local pairs=(${query})
    unset IFS
    for want in "$@"; do
        for pair in "${pairs[@]}"; do
            key="$(url_decode "${pair%%=*}")"
            if [ "${key}" = "${want}" ]; then
                case "${pair}" in
                    *=*) value="$(url_decode "${pair#*=}")" ;;
                    *) value="" ;;
                esac
                printf '%s' "${value}"
                return 0
            fi
        done
    done
    printf ''
}

link_truthy() {
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        1|true|yes) return 0 ;;
        *) return 1 ;;
    esac
}

build_tls_json() {
    # $1 sni $2 fp $3 alpn(逗号分隔) $4 insecure(0/1) $5 reality pbk $6 reality sid
    # 输出 sing-box tls 对象 JSON。
    jq -n --arg sni "$1" --arg fp "$2" --arg alpn "$3" \
        --argjson insecure "$4" --arg pbk "$5" --arg sid "$6" \
        '{enabled: true}
         + (if $sni != "" then {server_name: $sni} else {} end)
         + (if $insecure == 1 then {insecure: true} else {} end)
         + (if $alpn != "" then {alpn: ($alpn | split(",") | map(select(. != "")))} else {} end)
         + (if $fp != "" then {utls: {enabled: true, fingerprint: $fp}} else {} end)
         + (if $pbk != "" then {reality: ({enabled: true, public_key: $pbk}
             + (if $sid != "" then {short_id: $sid} else {} end))} else {} end)'
}

build_transport_json() {
    # $1 type(tcp/ws/grpc/httpupgrade/http) $2 path $3 host $4 serviceName
    # tcp 输出空（无 transport）；不支持的类型返回 1。
    case "$1" in
        ''|tcp|none) printf '' ;;
        ws|websocket)
            jq -n --arg path "${2:-/}" --arg host "$3" \
                '{type: "ws", path: $path}
                 + (if $host != "" then {headers: {Host: $host}} else {} end)' ;;
        grpc)
            jq -n --arg svc "$4" \
                '{type: "grpc"} + (if $svc != "" then {service_name: $svc} else {} end)' ;;
        httpupgrade)
            jq -n --arg path "${2:-/}" --arg host "$3" \
                '{type: "httpupgrade", path: $path}
                 + (if $host != "" then {host: $host} else {} end)' ;;
        http|h2)
            jq -n --arg path "${2:-/}" --arg host "$3" \
                '{type: "http", path: $path}
                 + (if $host != "" then {host: [$host]} else {} end)' ;;
        *) return 1 ;;
    esac
}

parse_vmess_link() {
    # $1 vmess:// 之后的 base64 JSON 串；$2 输出文件；$3 fragment 名称
    local payload="$1" outfile="$2" fragment="$3"
    local json
    json="$(b64url_decode "${payload%%[/?]*}")" || json=""
    if [ -z "${json}" ] || ! printf '%s' "${json}" | jq -e 'type == "object"' >/dev/null 2>&1; then
        printf 'vmess:// 链接不是合法的 base64 JSON。\n' >&2; return 1
    fi
    local add port id aid net host path tls sni fp alpn scy ps
    add="$(printf '%s' "${json}" | jq -r '.add // ""')"
    port="$(printf '%s' "${json}" | jq -r '.port // ""')"
    id="$(printf '%s' "${json}" | jq -r '.id // ""')"
    aid="$(printf '%s' "${json}" | jq -r '.aid // 0')"
    net="$(printf '%s' "${json}" | jq -r '.net // "tcp"' | tr 'A-Z' 'a-z')"
    host="$(printf '%s' "${json}" | jq -r '.host // ""')"
    path="$(printf '%s' "${json}" | jq -r '.path // ""')"
    tls="$(printf '%s' "${json}" | jq -r '.tls // ""' | tr 'A-Z' 'a-z')"
    sni="$(printf '%s' "${json}" | jq -r '.sni // ""')"
    fp="$(printf '%s' "${json}" | jq -r '.fp // ""')"
    alpn="$(printf '%s' "${json}" | jq -r '.alpn // ""')"
    scy="$(printf '%s' "${json}" | jq -r '.scy // "auto"')"
    ps="$(printf '%s' "${json}" | jq -r '.ps // ""')"
    if [ -z "${add}" ] || [ -z "${id}" ]; then
        printf 'vmess:// 链接缺少 add 或 id。\n' >&2; return 1
    fi
    [ -n "${port}" ] || port=443
    if ! validate_port "${port}"; then
        printf 'vmess:// 链接端口不合法: %s。\n' "${port}" >&2; return 1
    fi
    case "${aid}" in ''|*[!0-9]*) aid=0 ;; esac
    local transport=""
    case "${net}" in
        tcp|ws|grpc|httpupgrade|http|h2)
            transport="$(build_transport_json "${net}" "${path}" "${host}" "${path}")" \
                || { printf 'vmess:// 不支持的传输类型: %s。\n' "${net}" >&2; return 1; } ;;
        *)
            printf 'vmess:// 不支持的传输类型: %s（kcp/quic 等请改用 outbound JSON）。\n' "${net}" >&2
            return 1 ;;
    esac
    [ -n "${sni}" ] || sni="${host}"
    local tls_json="null"
    if [ "${tls}" = "tls" ]; then
        tls_json="$(build_tls_json "${sni}" "${fp}" "${alpn}" 0 "" "")"
    fi
    LINK_OUTBOUND_NAME="$(sanitize_outbound_name "${ps:-${fragment}}")"
    LINK_OUTBOUND_TYPE="vmess"
    jq -n --arg tag "${LINK_OUTBOUND_NAME:-relay}" --arg server "${add}" \
        --argjson port "${port}" --arg uuid "${id}" --argjson aid "${aid}" \
        --arg scy "${scy}" --argjson tls "${tls_json}" \
        --argjson transport "${transport:-null}" \
        '{type: "vmess", tag: $tag, server: $server, server_port: $port,
          uuid: $uuid, security: $scy, alter_id: $aid}
         + (if $tls != null then {tls: $tls} else {} end)
         + (if $transport != null then {transport: $transport} else {} end)' \
        > "${outfile}" || return 1
    chmod 600 "${outfile}" 2>/dev/null || true
    return 0
}

LINK_OUTBOUND_NAME=""
LINK_OUTBOUND_TYPE=""
parse_outbound_link() {
    # $1 链接；$2 输出 JSON 文件路径。
    # 成功：写 JSON（tag 暂用清洗后名称或 relay，调用方再改 tag），
    #       LINK_OUTBOUND_NAME=清洗后名称（可空），LINK_OUTBOUND_TYPE=类型。
    # 失败：stderr 说明原因，返回 1。
    local link="$1" outfile="$2"
    LINK_OUTBOUND_NAME=""
    LINK_OUTBOUND_TYPE=""
    link="$(printf '%s' "${link}" | tr -d '[:space:]')"
    local scheme rest fragment="" query="" authority userinfo="" hostport
    case "${link}" in
        *://*) ;;
        *) printf '不是节点链接（缺少 scheme://）: %s\n' "${link}" >&2; return 1 ;;
    esac
    scheme="$(printf '%s' "${link%%://*}" | tr 'A-Z' 'a-z')"
    rest="${link#*://}"
    case "${rest}" in
        *#*) fragment="${rest#*#}"; rest="${rest%%#*}" ;;
    esac
    case "${scheme}" in
        ss|socks|socks5|http|https|vless|vmess|trojan|hysteria2|hy2|tuic|anytls) ;;
        wireguard|wg|shadowtls|naive|ssh|hysteria|shadow-tls)
            printf '%s:// 没有通用链接格式（sing-box 虽支持该出站类型），请改用 outbound JSON 输入。\n' \
                "${scheme}" >&2
            return 1 ;;
        *)
            printf '不支持的链接类型 %s://（支持 ss/vless/vmess/trojan/hysteria2/hy2/tuic/anytls/socks5/http/https；其它协议请提供 outbound JSON）。\n' \
                "${scheme}" >&2
            return 1 ;;
    esac
    if [ "${scheme}" = "vmess" ]; then
        parse_vmess_link "${rest}" "${outfile}" "${fragment}"
        return $?
    fi
    # ss 旧式整串 base64：ss://base64(method:password@host:port)#名称
    if [ "${scheme}" = "ss" ]; then
        case "${rest}" in
            *@*) ;;
            *)
                local decoded
                if decoded="$(b64url_decode "${rest%%[/?]*}")" \
                    && [ -n "${decoded}" ]; then
                    case "${decoded}" in
                        *@*) rest="${decoded}" ;;
                    esac
                fi
                ;;
        esac
    fi
    case "${rest}" in
        *\?*) query="${rest#*\?}"; rest="${rest%%\?*}" ;;
    esac
    authority="${rest%%/*}"
    if [ "${scheme}" = "ss" ]; then
        case "&${query}&" in
            *"&plugin="*|*"&plugin%3d"*|*"&plugin%3D"*)
                printf 'ss:// 链接带 plugin 参数（SIP003 插件），sing-box shadowsocks 出站不支持插件，已拒绝。请去掉 plugin 或改用 outbound JSON。\n' >&2
                return 1 ;;
        esac
    fi
    case "${authority}" in
        *@*)
            userinfo="${authority%@*}"
            hostport="${authority##*@}" ;;
        *)
            hostport="${authority}" ;;
    esac
    # host:port（IPv6 用 [..]:port）
    local host="" port=""
    case "${hostport}" in
        \[*\]:*)
            host="${hostport#\[}"; host="${host%%\]*}"
            port="${hostport##*\]:}" ;;
        \[*\])
            host="${hostport#\[}"; host="${host%\]}" ;;
        *:*)
            host="${hostport%:*}"; port="${hostport##*:}" ;;
        *)
            host="${hostport}" ;;
    esac
    host="$(url_decode "${host}")"
    if [ -z "${host}" ]; then
        printf '链接缺少服务器地址。\n' >&2; return 1
    fi
    case "${host}" in
        *' '*|*'/'*|*'@'*)
            printf '链接服务器地址不合法: %s\n' "${host}" >&2; return 1 ;;
    esac
    if [ -z "${port}" ]; then
        case "${scheme}" in
            socks|socks5) port=1080 ;;
            http) port=80 ;;
            https|vless|trojan|hysteria2|hy2|tuic|anytls) port=443 ;;
            *)
                printf '链接缺少端口（%s:// 需要 host:port）。\n' "${scheme}" >&2
                return 1 ;;
        esac
    fi
    if ! validate_port "${port}"; then
        printf '链接端口不合法: %s（应为 1-65535）。\n' "${port}" >&2
        return 1
    fi
    LINK_OUTBOUND_NAME="$(sanitize_outbound_name "${fragment}")"
    local tag="${LINK_OUTBOUND_NAME:-relay}"
    case "${scheme}" in
        ss)
            local method="" password="" decoded_ui=""
            if [ -z "${userinfo}" ]; then
                printf 'ss:// 链接缺少 method:password。\n' >&2; return 1
            fi
            case "${userinfo}" in
                *:*)
                    # 明文 method:password（各自可能百分号编码）
                    method="$(url_decode "${userinfo%%:*}")"
                    password="$(url_decode "${userinfo#*:}")" ;;
                *)
                    # SIP002：base64(method:password)
                    decoded_ui="$(b64url_decode "${userinfo}")" || decoded_ui=""
                    case "${decoded_ui}" in
                        *:*)
                            method="${decoded_ui%%:*}"
                            password="${decoded_ui#*:}" ;;
                        *)
                            printf 'ss:// userinfo 不是合法的 base64(method:password)，也缺少明文 method:password。\n' >&2
                            return 1 ;;
                    esac ;;
            esac
            if [ -z "${method}" ] || [ -z "${password}" ]; then
                printf 'ss:// 链接的加密方式或密码为空。\n' >&2; return 1
            fi
            LINK_OUTBOUND_TYPE="shadowsocks"
            jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg method "${method}" \
                --arg password "${password}" \
                '{type: "shadowsocks", tag: $tag, server: $server,
                  server_port: $port, method: $method, password: $password}' \
                > "${outfile}" || return 1
            ;;
        socks|socks5)
            local username="" password=""
            if [ -n "${userinfo}" ]; then
                case "${userinfo}" in
                    *:*)
                        username="$(url_decode "${userinfo%%:*}")"
                        password="$(url_decode "${userinfo#*:}")" ;;
                    *)
                        username="$(url_decode "${userinfo}")" ;;
                esac
            fi
            LINK_OUTBOUND_TYPE="socks"
            jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg username "${username}" \
                --arg password "${password}" \
                '{type: "socks", tag: $tag, server: $server,
                  server_port: $port, version: "5"}
                 + (if $username != "" then {username: $username} else {} end)
                 + (if $password != "" then {password: $password} else {} end)' \
                > "${outfile}" || return 1
            ;;
        http|https)
            local username="" password=""
            if [ -n "${userinfo}" ]; then
                case "${userinfo}" in
                    *:*)
                        username="$(url_decode "${userinfo%%:*}")"
                        password="$(url_decode "${userinfo#*:}")" ;;
                    *)
                        username="$(url_decode "${userinfo}")" ;;
                esac
            fi
            LINK_OUTBOUND_TYPE="http"
            jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg username "${username}" \
                --arg password "${password}" \
                --argjson tls "$([ "${scheme}" = "https" ] && printf 'true' || printf 'false')" \
                '{type: "http", tag: $tag, server: $server,
                  server_port: $port}
                 + (if $username != "" then {username: $username} else {} end)
                 + (if $password != "" then {password: $password} else {} end)
                 + (if $tls then {tls: {enabled: true}} else {} end)' \
                > "${outfile}" || return 1
            ;;
        vless|trojan|hysteria2|hy2|tuic|anytls)
            local q_security q_sni q_fp q_alpn q_insecure q_type q_path q_host \
                q_svc q_flow q_pbk q_sid q_enc
            q_security="$(query_param "${query}" security | tr 'A-Z' 'a-z')"
            q_sni="$(query_param "${query}" sni peer serverName server_name)"
            q_fp="$(query_param "${query}" fp fingerprint)"
            q_alpn="$(query_param "${query}" alpn)"
            q_type="$(query_param "${query}" type network | tr 'A-Z' 'a-z')"
            q_path="$(query_param "${query}" path)"
            q_host="$(query_param "${query}" host)"
            q_svc="$(query_param "${query}" serviceName service_name)"
            q_flow="$(query_param "${query}" flow)"
            q_pbk="$(query_param "${query}" pbk publicKey)"
            q_sid="$(query_param "${query}" sid shortId)"
            q_enc="$(query_param "${query}" encryption | tr 'A-Z' 'a-z')"
            q_insecure=0
            if link_truthy "$(query_param "${query}" insecure allowInsecure allow_insecure)"; then
                q_insecure=1
            fi
            [ -n "${q_sni}" ] || q_sni="${q_host}"
            local transport="" tls_json="null"
            case "${scheme}" in
                vless|trojan)
                    transport="$(build_transport_json "${q_type:-tcp}" "${q_path}" "${q_host}" "${q_svc}")" \
                        || { printf '%s:// 不支持的传输类型: %s（请改用 outbound JSON）。\n' \
                                "${scheme}" "${q_type}" >&2; return 1; } ;;
            esac
            case "${scheme}" in
                vless)
                    if [ -n "${q_enc}" ] && [ "${q_enc}" != "none" ]; then
                        printf 'vless:// encryption=%s 不支持（仅 none）。\n' "${q_enc}" >&2
                        return 1
                    fi
                    case "${q_security}" in
                        ''|none) ;;
                        tls)
                            tls_json="$(build_tls_json "${q_sni}" "${q_fp}" "${q_alpn}" "${q_insecure}" "" "")" ;;
                        reality)
                            if [ -z "${q_pbk}" ]; then
                                printf 'vless:// Reality 链接缺少 pbk（公钥）。\n' >&2
                                return 1
                            fi
                            [ -n "${q_sni}" ] || q_sni="${host}"
                            tls_json="$(build_tls_json "${q_sni}" "${q_fp:-chrome}" "${q_alpn}" 0 "${q_pbk}" "${q_sid}")" ;;
                        *)
                            printf 'vless:// 不支持的 security: %s。\n' "${q_security}" >&2
                            return 1 ;;
                    esac
                    local uuid
                    uuid="$(url_decode "${userinfo}")"
                    [ -n "${uuid}" ] || { printf 'vless:// 链接缺少 uuid。\n' >&2; return 1; }
                    LINK_OUTBOUND_TYPE="vless"
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg uuid "${uuid}" \
                        --arg flow "${q_flow}" --argjson tls "${tls_json}" \
                        --argjson transport "${transport:-null}" \
                        '{type: "vless", tag: $tag, server: $server,
                          server_port: $port, uuid: $uuid}
                         + (if $flow != "" then {flow: $flow} else {} end)
                         + (if $tls != null then {tls: $tls} else {} end)
                         + (if $transport != null then {transport: $transport} else {} end)' \
                        > "${outfile}" || return 1
                    ;;
                trojan)
                    local password
                    password="$(url_decode "${userinfo}")"
                    [ -n "${password}" ] || { printf 'trojan:// 链接缺少密码。\n' >&2; return 1; }
                    tls_json="$(build_tls_json "${q_sni}" "${q_fp}" "${q_alpn}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="trojan"
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg password "${password}" \
                        --argjson tls "${tls_json}" \
                        --argjson transport "${transport:-null}" \
                        '{type: "trojan", tag: $tag, server: $server,
                          server_port: $port, password: $password, tls: $tls}
                         + (if $transport != null then {transport: $transport} else {} end)' \
                        > "${outfile}" || return 1
                    ;;
                hysteria2|hy2)
                    local password obfs obfs_pw pin
                    password="$(url_decode "${userinfo}")"
                    [ -n "${password}" ] || { printf 'hysteria2:// 链接缺少密码。\n' >&2; return 1; }
                    pin="$(query_param "${query}" pinSHA256 pinsha256 pin_sha256)"
                    if [ -n "${pin}" ]; then
                        printf 'hysteria2:// 链接带 pinSHA256（证书 DER 指纹），与 sing-box 的 certificate_public_key_sha256（SPKI 指纹）不是同一物，无法直接映射，已拒绝。请改用 insecure=1，或提供 outbound JSON 并填 base64 的 SPKI 指纹。\n' >&2
                        return 1
                    fi
                    obfs="$(query_param "${query}" obfs | tr 'A-Z' 'a-z')"
                    obfs_pw="$(query_param "${query}" obfs-password obfs_password obfsPassword)"
                    if [ -n "${obfs}" ] && [ "${obfs}" != "salamander" ]; then
                        printf 'hysteria2:// 不支持的 obfs: %s（仅 salamander）。\n' "${obfs}" >&2
                        return 1
                    fi
                    tls_json="$(build_tls_json "${q_sni}" "" "${q_alpn}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="hysteria2"
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg password "${password}" \
                        --arg obfs "${obfs}" --arg obfs_pw "${obfs_pw}" \
                        --argjson tls "${tls_json}" \
                        '{type: "hysteria2", tag: $tag, server: $server,
                          server_port: $port, password: $password, tls: $tls}
                         + (if $obfs != "" then {obfs: {type: $obfs, password: $obfs_pw}} else {} end)' \
                        > "${outfile}" || return 1
                    ;;
                tuic)
                    local uuid password cc urm
                    case "${userinfo}" in
                        *:*)
                            uuid="$(url_decode "${userinfo%%:*}")"
                            password="$(url_decode "${userinfo#*:}")" ;;
                        *)
                            printf 'tuic:// 链接应为 uuid:password@host:port。\n' >&2
                            return 1 ;;
                    esac
                    [ -n "${uuid}" ] && [ -n "${password}" ] \
                        || { printf 'tuic:// 链接缺少 uuid 或密码。\n' >&2; return 1; }
                    cc="$(query_param "${query}" congestion_control congestion-control congestionControl)"
                    urm="$(query_param "${query}" udp_relay_mode udp-relay-mode udpRelayMode)"
                    tls_json="$(build_tls_json "${q_sni}" "" "${q_alpn:-h3}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="tuic"
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg uuid "${uuid}" \
                        --arg password "${password}" --arg cc "${cc}" \
                        --arg urm "${urm}" --argjson tls "${tls_json}" \
                        '{type: "tuic", tag: $tag, server: $server,
                          server_port: $port, uuid: $uuid, password: $password,
                          tls: $tls}
                         + (if $cc != "" then {congestion_control: $cc} else {} end)
                         + (if $urm != "" then {udp_relay_mode: $urm} else {} end)' \
                        > "${outfile}" || return 1
                    ;;
                anytls)
                    local password
                    password="$(url_decode "${userinfo}")"
                    [ -n "${password}" ] || { printf 'anytls:// 链接缺少密码。\n' >&2; return 1; }
                    tls_json="$(build_tls_json "${q_sni}" "${q_fp}" "${q_alpn}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="anytls"
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg password "${password}" \
                        --argjson tls "${tls_json}" \
                        '{type: "anytls", tag: $tag, server: $server,
                          server_port: $port, password: $password, tls: $tls}' \
                        > "${outfile}" || return 1
                    ;;
            esac
            ;;
    esac
    chmod 600 "${outfile}" 2>/dev/null || true
    return 0
}

outbound_name_taken() {
    # $1 名字；$2 可选：允许与之同名（编辑出站时传自身名）。
    local name="$1" allow="${2:-}" existing
    [ "${name}" = "${allow}" ] && return 1
    for existing in "${PENDING_OUTBOUND_NAMES[@]:-}"; do
        [ "${existing}" = "${name}" ] && return 0
    done
    [ -f "${OUTBOUNDS_DIR}/${name}.json" ] && return 0
    return 1
}

auto_outbound_name() {
    # 生成未占用的 relay-N（$1 可选允许同名，编辑时传自身）。
    local n=1
    while outbound_name_taken "relay-${n}" "${1:-}"; do
        n=$((n + 1))
    done
    printf 'relay-%s' "${n}"
}

mask_host() {
    case "$1" in
        *.*.*.*)
            case "$1" in
                *[!0-9.]*) printf '*.%s' "${1#*.}" ;;
                *) printf '%s.%s.*.*' \
                    "$(printf '%s' "$1" | cut -d. -f1)" \
                    "$(printf '%s' "$1" | cut -d. -f2)" ;;
            esac ;;
        *.*) printf '*.%s' "${1#*.}" ;;
        *) printf '***' ;;
    esac
}

declare -A FILE_INPUT=()
parse_env_file() {
    local file="$1" line key value
    FILE_INPUT=()
    [ -r "${file}" ] || return 0
    while IFS= read -r line || [ -n "${line}" ]; do
        line="${line%$'\r'}"
        case "${line}" in ''|'#'*) continue ;; esac
        case "${line}" in *=*) ;; *) continue ;; esac
        key="${line%%=*}"; value="${line#*=}"
        key="$(printf '%s' "${key}" | tr -d '[:space:]')"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        case "${value}" in
            \"*\") value="${value#\"}"; value="${value%\"}" ;;
            \'*\') value="${value#\'}"; value="${value%\'}" ;;
        esac
        case "${key}" in
            CLOUDFLARE_TOKEN|ZONE_NAME|CAMO_ZONE_NAME|CAMO_PREFIX|\
            CDN_PREFIX|CAMO_DOMAIN|CDN_DOMAIN|FEATURES|SINGBOX_PORT|\
            NODE_PORT|ANYTLS_PORT|CDN_ORIGIN_PORT|CDN_PREFERRED_DOMAIN|REALITY_DOMAIN|\
            REALITY_TARGET|PUBLIC_IPV4|PUBLIC_IPV6|NODE_NAME_PREFIX|SS_PORT|\
            SS_ALLOW_IP|HY2_OBFS|ACME_EMAIL|FIREWALL_AUTO|\
            WARP_MODE|WARP_ORG|WARP_EMAIL|WARP_DOMAINS|WARP_WG_FILE|WARP_ZT_METHOD)
                FILE_INPUT["${key}"]="${value}" ;;
        esac
    done < "${file}"
}

input_value() {
    local name="$1"
    if [ -n "${!name:-}" ]; then
        printf '%s' "${!name}"
    else
        printf '%s' "${FILE_INPUT[${name}]:-}"
    fi
}

derive_domains() {
    if [ -z "${CFG_CDN_DOMAIN}" ] && [ -n "${CFG_CDN_PREFIX}" ] && [ -n "${CFG_ZONE}" ]; then
        CFG_CDN_DOMAIN="$(join_domain "${CFG_CDN_PREFIX}" "${CFG_ZONE}")"
    fi
    local camo_zone="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
    if [ -z "${CFG_CAMO_DOMAIN}" ] && [ -n "${CFG_CAMO_PREFIX}" ] && [ -n "${camo_zone}" ]; then
        CFG_CAMO_DOMAIN="$(join_domain "${CFG_CAMO_PREFIX}" "${camo_zone}")"
    fi
    [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_CAMO_ZONE}"
    [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
    if [ -n "${CFG_CAMO_ZONE}" ] && [ -n "${CFG_ZONE}" ] \
        && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]; then
        CFG_SEPARATE_CAMO_ZONE=1
    else
        CFG_SEPARATE_CAMO_ZONE=0
    fi
}

validate_cfg_domains() {
    local d
    for d in "${CFG_CAMO_DOMAIN}" "${CFG_CDN_DOMAIN}"; do
        [ -n "${d}" ] || continue
        validate_hostname "${d}" || die "域名不合法: ${d}"
    done
    if [ -n "${CFG_CAMO_DOMAIN}" ] && [ "${CFG_CAMO_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; then
        die "伪装域名与 CDN 域名不能相同: ${CFG_CAMO_DOMAIN}"
    fi
    if needs_cf_cert; then
        [ -n "${CFG_TOKEN}" ] \
            || die "所选功能 (${CFG_FEATURES}) 需要域名证书，缺少 CLOUDFLARE_TOKEN。Token 权限需 Zone Read + Zone DNS Edit（CDN 另需 Origin Rules Edit；Zone Settings Edit 与 Cache Rules Edit 可选，缺了只提示手动设置）。"
        case "${CFG_TOKEN}" in
            *[[:space:]]*) die "CLOUDFLARE_TOKEN 含空白字符，请检查是否复制完整。" ;;
        esac
        [ -n "${CFG_ZONE}" ] || die "缺少 ZONE_NAME（主域名，如 example.com；伪装分主域名时另给 CAMO_ZONE_NAME）。"
        validate_hostname "${CFG_ZONE}" || die "ZONE_NAME 不合法: ${CFG_ZONE}"
    fi
    if feature_enabled anytls; then
        validate_port "${CFG_ANYTLS_PORT}" \
            || die "AnyTLS 端口不合法: ${CFG_ANYTLS_PORT}（应为 1-65535）。"
    fi
    if feature_enabled cdn; then
        [ -n "${CFG_CDN_DOMAIN}" ] \
            || die "cdn 需要 CDN 域名：给 CDN_PREFIX（如 cdn）或 CDN_DOMAIN。"
        domain_in_zone "${CFG_CDN_DOMAIN}" "${CFG_ZONE}" \
            || die "CDN 域名 (${CFG_CDN_DOMAIN}) 不在主域名 (${CFG_ZONE}) 之下。"
    fi
    if feature_enabled camo; then
        [ -n "${CFG_CAMO_DOMAIN}" ] \
            || die "伪装域名缺失（anytls/hy2 的 TLS 也用它）：给 CAMO_PREFIX（不给则默认伪装公司名首词）或 CAMO_DOMAIN。"
        domain_in_zone "${CFG_CAMO_DOMAIN}" "${CFG_CAMO_ZONE}" \
            || die "伪装域名 (${CFG_CAMO_DOMAIN}) 不在伪装主域名 (${CFG_CAMO_ZONE}) 之下。"
    fi
    if feature_enabled reality; then
        [ -n "${CFG_REALITY_TARGET}" ] \
            || die "reality 需要 REALITY_DOMAIN（用户输入的完整域名，脚本不扫描、不验可用性）。"
        validate_reality_target "${CFG_REALITY_TARGET}"
    fi
    validate_port_conflicts
}

load_input() {
    local env_file="${SINGBOX_ENV_FILE:-.env}"
    parse_env_file "${env_file}"
    reset_cfg
    CFG_TOKEN="$(input_value CLOUDFLARE_TOKEN)"
    CFG_ZONE="$(normalize_domain "$(input_value ZONE_NAME)")"
    CFG_CAMO_ZONE="$(normalize_domain "$(input_value CAMO_ZONE_NAME)")"
    CFG_CAMO_PREFIX="$(normalize_domain "$(input_value CAMO_PREFIX)")"
    CFG_CDN_PREFIX="$(normalize_domain "$(input_value CDN_PREFIX)")"
    CFG_CAMO_DOMAIN="$(normalize_domain "$(input_value CAMO_DOMAIN)")"
    CFG_CDN_DOMAIN="$(normalize_domain "$(input_value CDN_DOMAIN)")"
    CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_DOMAIN)")"
    [ -n "${CFG_REALITY_TARGET}" ] \
        || CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_TARGET)")"
    CFG_PORT="${CLI_PORT:-$(input_value SINGBOX_PORT)}"
    [ -n "${CFG_PORT}" ] || CFG_PORT="$(input_value NODE_PORT)"
    [ -n "${CFG_PORT}" ] || CFG_PORT="${DEFAULT_PORT}"
    validate_port "${CFG_PORT}" || die "主端口不合法: ${CFG_PORT}（应为 1-65535）。"
    CFG_ANYTLS_PORT="${CLI_ANYTLS_PORT:-$(input_value ANYTLS_PORT)}"
    [ -n "${CFG_ANYTLS_PORT}" ] || CFG_ANYTLS_PORT="${DEFAULT_ANYTLS_PORT}"
    validate_port "${CFG_ANYTLS_PORT}" \
        || die "AnyTLS 端口不合法: ${CFG_ANYTLS_PORT}（应为 1-65535）。"
    CFG_PUBLIC_IPV4="$(input_value PUBLIC_IPV4)"
    CFG_PUBLIC_IPV6="$(input_value PUBLIC_IPV6)"
    [ -z "${CFG_PUBLIC_IPV4}" ] || validate_ipv4 "${CFG_PUBLIC_IPV4}" \
        || die "PUBLIC_IPV4 不合法: ${CFG_PUBLIC_IPV4}"
    [ -z "${CFG_PUBLIC_IPV6}" ] || validate_ipv6 "${CFG_PUBLIC_IPV6}" \
        || die "PUBLIC_IPV6 不合法: ${CFG_PUBLIC_IPV6}"
    # 节点名前缀：--node-name-prefix / NODE_NAME_PREFIX 给定用给定，
    # none（或显式空值）= 无前缀；未给则安装时自动生成国家-公司名首词
    # （见 cmd_install 公网 IP 探测后），此处只记录是否已指定。
    local prefix_raw="" prefix_given=0
    if [ "${CLI_NODE_NAME_PREFIX_SET}" -eq 1 ]; then
        prefix_raw="${CLI_NODE_NAME_PREFIX}"; prefix_given=1
    elif [ -n "${NODE_NAME_PREFIX+x}" ]; then
        prefix_raw="${NODE_NAME_PREFIX}"; prefix_given=1
    elif [ -n "${FILE_INPUT[NODE_NAME_PREFIX]+x}" ]; then
        prefix_raw="${FILE_INPUT[NODE_NAME_PREFIX]}"; prefix_given=1
    fi
    if [ "${prefix_given}" -eq 1 ]; then
        CFG_NODE_NAME_PREFIX_SET=1
        case "$(printf '%s' "${prefix_raw}" | tr 'A-Z' 'a-z')" in
            none|'') CFG_NODE_NAME_PREFIX="" ;;
            *) CFG_NODE_NAME_PREFIX="$(normalize_node_name_prefix "${prefix_raw}")" ;;
        esac
    fi
    case "${CFG_NODE_NAME_PREFIX}" in
        *[!A-Za-z0-9_-]*) die "NODE_NAME_PREFIX 不合法: ${CFG_NODE_NAME_PREFIX}（字母/数字/连字符/下划线）" ;;
    esac
    CFG_ACME_EMAIL="$(input_value ACME_EMAIL)"
    CFG_HY2_OBFS="$(input_value HY2_OBFS)"
    [ -n "${CFG_HY2_OBFS}" ] || CFG_HY2_OBFS=1
    case "${CFG_HY2_OBFS}" in 0|1) ;; *) die "HY2_OBFS 只能是 0 或 1（默认 1 开混淆）。" ;; esac
    CFG_SS_PORT="$(input_value SS_PORT)"
    if [ -n "${CFG_SS_PORT}" ]; then
        validate_port "${CFG_SS_PORT}" || die "SS_PORT 不合法: ${CFG_SS_PORT}"
    fi
    CFG_SS_ALLOW_IP="$(input_value SS_ALLOW_IP)"
    if [ -n "${CFG_SS_ALLOW_IP}" ] \
        && ! validate_ipv4 "${CFG_SS_ALLOW_IP}" \
        && ! validate_ipv6 "${CFG_SS_ALLOW_IP}"; then
        die "SS_ALLOW_IP 不合法: ${CFG_SS_ALLOW_IP}"
    fi
    local pref
    pref="$(input_value CDN_PREFERRED_DOMAIN)"
    [ -n "${pref}" ] && CFG_CDN_PREFERRED_DOMAIN="$(normalize_domain "${pref}")"
    validate_hostname "${CFG_CDN_PREFERRED_DOMAIN}" \
        || die "CDN_PREFERRED_DOMAIN 不合法: ${CFG_CDN_PREFERRED_DOMAIN}"
    # WARP 可选（默认关）：--warp / WARP_MODE = free|zero-trust|manual|off
    local warp_mode_input="${CLI_WARP_MODE:-$(input_value WARP_MODE)}"
    warp_mode_input="$(printf '%s' "${warp_mode_input}" | tr 'A-Z' 'a-z')"
    case "${warp_mode_input}" in
        ''|off|none|0) CFG_WARP_ENABLED=0 ;;
        free|zero-trust|manual|zt|teams)
            [ "${warp_mode_input}" = "zt" ] && warp_mode_input="zero-trust"
            [ "${warp_mode_input}" = "teams" ] && warp_mode_input="zero-trust"
            CFG_WARP_ENABLED=1
            CFG_WARP_MODE="${warp_mode_input}"
            CFG_WARP_ORG="${CLI_WARP_ORG:-$(input_value WARP_ORG)}"
            CFG_WARP_ORG="$(printf '%s' "${CFG_WARP_ORG}" | tr 'A-Z' 'a-z')"
            CFG_WARP_ORG="${CFG_WARP_ORG%.cloudflareaccess.com}"
            CFG_WARP_EMAIL="${CLI_WARP_EMAIL:-$(input_value WARP_EMAIL)}"
            if [ -n "${CFG_WARP_EMAIL}" ] && ! validate_email "${CFG_WARP_EMAIL}"; then
                die "WARP_EMAIL 不合法: ${CFG_WARP_EMAIL}"
            fi
            [ -n "${CLI_WARP_ZT_METHOD}" ] \
                || CLI_WARP_ZT_METHOD="$(input_value WARP_ZT_METHOD)"
            if [ "${CFG_WARP_MODE}" = "zero-trust" ]; then
                case "${CFG_WARP_ORG}" in
                    ''|*[!a-z0-9-]*|-*|*-)
                        die "Zero Trust WARP 需要组织名：--warp-org <组织名> 或 WARP_ORG。" ;;
                esac
            fi
            local warp_domains_input="${CLI_WARP_DOMAINS:-$(input_value WARP_DOMAINS)}"
            [ -n "${warp_domains_input}" ] \
                || die "启用 WARP 需要分流域名：--warp-domains '*.example.com,example.org' 或 WARP_DOMAINS。"
            CFG_WARP_DOMAINS="$(normalize_warp_domains "${warp_domains_input}")"
            [ -n "${CFG_WARP_DOMAINS}" ] || die "WARP 分流域名为空。"
            [ -n "${CLI_WARP_WG_FILE}" ] \
                || CLI_WARP_WG_FILE="$(input_value WARP_WG_FILE)"
            ;;
        *) die "WARP_MODE 不合法: ${warp_mode_input}（可选 free/zero-trust/manual/off，默认 off）。" ;;
    esac
    local features_input="${WITH_FEATURES:-$(input_value FEATURES)}"
    [ -n "${features_input}" ] \
        || die "缺少要安装的协议：用 --with reality,anytls,hy2,cdn,ss2022,camo 或 FEATURES 指定（默认一个都不选，至少选一个协议；只选 camo 不算）。"
    CFG_FEATURES="$(normalize_features "${features_input}")"
    validate_feature_selection "${CFG_FEATURES}"
    if feature_enabled cdn; then
        local origin_spec="${CLI_CDN_ORIGIN_PORT:-$(input_value CDN_ORIGIN_PORT)}"
        CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${origin_spec}")" || return 1
    fi
    # 非交互未给伪装前缀/完整域名时：先抽伪装公司，前缀默认公司名
    # 首词小写（如 Harborlight Technologies -> harborlight），与伪装站
    # 公司名同步；给了 CAMO_PREFIX/CAMO_DOMAIN 则用给定的。
    if feature_enabled camo && [ -z "${CFG_CAMO_PREFIX}" ] \
        && [ -z "${CFG_CAMO_DOMAIN}" ]; then
        ensure_camo_identity
        CFG_CAMO_PREFIX="$(camo_company_prefix)"
        log "伪装站公司 ${CFG_CAMO_COMPANY}，伪装前缀默认 ${CFG_CAMO_PREFIX}（未给 CAMO_PREFIX）。"
    fi
    local p
    for p in "${CFG_CAMO_PREFIX}" "${CFG_CDN_PREFIX}"; do
        [ -n "${p}" ] || continue
        validate_prefix "${p}" || die "子域名前缀不合法: ${p}（字母/数字/连字符/点，@ 表示主域名本身）"
    done
    derive_domains
    validate_cfg_domains
}

ensure_etc_perms() {
    # ETC_DIR 里有状态文件（含 Token）和 sing-box 配置/证书私钥。
    # 服务用户只需穿过目录读自己的 config.json 与私钥，不能列目录：
    # root:singboxlite 710；状态文件本身 600 root，服务用户读不到。
    mkdir -p "${ETC_DIR}"
    if [ -z "${PREFIX}" ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        chgrp "${SERVICE_USER}" "${ETC_DIR}" 2>/dev/null || true
        chmod 710 "${ETC_DIR}"
    else
        chmod 700 "${ETC_DIR}"
    fi
}

ensure_singbox_key_perms() {
    # AnyTLS/Hy2 由 sing-box 以 SERVICE_USER 读伪装私钥。存量安装的
    # camo-key.pem 可能是 root:root 600（旧架构只有 nginx root 读），
    # 迁移/repair 不重签证书就不会修正属主，服务会 permission denied。
    # 只修正 sing-box 实际要读的那把私钥，不放宽其他私钥。
    feature_enabled anytls || feature_enabled hy2 || return 0
    local key
    key="$(camo_key_path)"
    [ -f "${key}" ] || return 0
    chmod 600 "${key}" 2>/dev/null || true
    if id "${SERVICE_USER}" >/dev/null 2>&1; then
        chown "${SERVICE_USER}:${SERVICE_USER}" "${key}" 2>/dev/null || true
    fi
}

write_env_file() {
    ensure_etc_perms
    local tmp="${ENV_PATH}.tmp"
    umask 077
    cat > "${tmp}" <<EOF
STATE_VERSION=${STATE_VERSION}
SCRIPT_VERSION=${SCRIPT_VERSION}
CLOUDFLARE_TOKEN=${CFG_TOKEN}
ZONE_NAME=${CFG_ZONE}
CAMO_ZONE_NAME=${CFG_CAMO_ZONE}
SEPARATE_CAMO_ZONE=${CFG_SEPARATE_CAMO_ZONE}
CAMO_PREFIX=${CFG_CAMO_PREFIX}
CDN_PREFIX=${CFG_CDN_PREFIX}
CAMO_DOMAIN=${CFG_CAMO_DOMAIN}
CDN_DOMAIN=${CFG_CDN_DOMAIN}
FEATURES=${CFG_FEATURES}
SINGBOX_PORT=${CFG_PORT}
ANYTLS_PORT=${CFG_ANYTLS_PORT}
CDN_ORIGIN_PORT=${CFG_CDN_ORIGIN_PORT}
CDN_PREFERRED_DOMAIN=${CFG_CDN_PREFERRED_DOMAIN}
CDN_PATH=${CFG_CDN_PATH}
REALITY_DOMAIN=${CFG_REALITY_TARGET}
REALITY_UUID=${CFG_REALITY_UUID}
REALITY_PRIVATE_KEY_B64=$(b64_encode "${CFG_REALITY_PRIVATE_KEY}")
REALITY_PUBLIC_KEY=${CFG_REALITY_PUBLIC_KEY}
REALITY_SHORT_ID=${CFG_REALITY_SHORT_ID}
HY2_OBFS=${CFG_HY2_OBFS}
HY2_OBFS_PASSWORD_B64=$(b64_encode "${CFG_HY2_OBFS_PASSWORD}")
SS_PORT=${CFG_SS_PORT}
SS_SERVER_PSK_B64=$(b64_encode "${CFG_SS_SERVER_PSK}")
SS_ALLOW_IP=${CFG_SS_ALLOW_IP}
PUBLIC_IPV4=${CFG_PUBLIC_IPV4}
PUBLIC_IPV6=${CFG_PUBLIC_IPV6}
NODE_NAME_PREFIX=${CFG_NODE_NAME_PREFIX}
ACME_EMAIL=${CFG_ACME_EMAIL}
VERSION=${CFG_VERSION}
USER_CREATED=${CFG_USER_CREATED}
NGINX_INSTALLED_BY_US=${CFG_NGINX_BY_US}
SSL_ORIGINAL=${CFG_SSL_ORIGINAL}
SSL_CHANGED=${CFG_SSL_CHANGED}
CAMO_SSL_ORIGINAL=${CFG_CAMO_SSL_ORIGINAL}
CAMO_SSL_CHANGED=${CFG_CAMO_SSL_CHANGED}
CAMO_COMPANY=${CFG_CAMO_COMPANY}
CAMO_THEME=${CFG_CAMO_THEME}
CAMO_NEWS_DAYS=${CFG_CAMO_NEWS_DAYS}
CAMO_UPTIME=${CFG_CAMO_UPTIME}
CAMO_EMPLOYEES=${CFG_CAMO_EMPLOYEES}
CAMO_OFFICES=${CFG_CAMO_OFFICES}
CAMO_EXT=${CFG_CAMO_EXT}
FIREWALL_RULES=${CFG_FIREWALL_RULES}
WARP_ENABLED=${CFG_WARP_ENABLED}
WARP_MODE=${CFG_WARP_MODE}
WARP_ORG=${CFG_WARP_ORG}
WARP_EMAIL=${CFG_WARP_EMAIL}
WARP_DOMAINS=${CFG_WARP_DOMAINS}
WARP_READY=${CFG_WARP_READY}
WARP_CLIENT=${CFG_WARP_CLIENT}
EOF
    chmod 600 "${tmp}"
    mv "${tmp}" "${ENV_PATH}"
}

read_env_file() {
    [ -r "${ENV_PATH}" ] || die "读不到 ${ENV_PATH}，可能尚未安装。先运行: $0 install"
    reset_cfg
    local line key value
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in *=*) ;; *) continue ;; esac
        key="${line%%=*}"; value="${line#*=}"
        case "${key}" in
            CLOUDFLARE_TOKEN) CFG_TOKEN="${value}" ;;
            ZONE_NAME) CFG_ZONE="${value}" ;;
            CAMO_ZONE_NAME) CFG_CAMO_ZONE="${value}" ;;
            SEPARATE_CAMO_ZONE) CFG_SEPARATE_CAMO_ZONE="${value}" ;;
            NODE_PREFIX) ;;  # v2.3.0 起废弃，仅兼容旧状态
            CAMO_PREFIX) CFG_CAMO_PREFIX="${value}" ;;
            CDN_PREFIX) CFG_CDN_PREFIX="${value}" ;;
            NODE_DOMAIN) CFG_LEGACY_NODE_DOMAIN="${value}" ;;
            CAMO_DOMAIN) CFG_CAMO_DOMAIN="${value}" ;;
            CDN_DOMAIN) CFG_CDN_DOMAIN="${value}" ;;
            FEATURES) CFG_FEATURES="${value}" ;;
            SINGBOX_PORT) CFG_PORT="${value}" ;;
            ANYTLS_PORT) CFG_ANYTLS_PORT="${value}" ;;
            CDN_ORIGIN_PORT) CFG_CDN_ORIGIN_PORT="${value}" ;;
            CDN_PREFERRED_DOMAIN) CFG_CDN_PREFERRED_DOMAIN="${value}" ;;
            CDN_PATH) CFG_CDN_PATH="${value}" ;;
            REALITY_DOMAIN) CFG_REALITY_TARGET="${value}" ;;
            REALITY_UUID) CFG_REALITY_UUID="${value}" ;;
            REALITY_PRIVATE_KEY_B64) CFG_REALITY_PRIVATE_KEY="$(b64_decode "${value}")" ;;
            REALITY_PUBLIC_KEY) CFG_REALITY_PUBLIC_KEY="${value}" ;;
            REALITY_SHORT_ID) CFG_REALITY_SHORT_ID="${value}" ;;
            HY2_OBFS) CFG_HY2_OBFS="${value}" ;;
            HY2_OBFS_PASSWORD_B64) CFG_HY2_OBFS_PASSWORD="$(b64_decode "${value}")" ;;
            SS_PORT) CFG_SS_PORT="${value}" ;;
            SS_SERVER_PSK_B64) CFG_SS_SERVER_PSK="$(b64_decode "${value}")" ;;
            SS_ALLOW_IP) CFG_SS_ALLOW_IP="${value}" ;;
            PUBLIC_IPV4) CFG_PUBLIC_IPV4="${value}" ;;
            PUBLIC_IPV6) CFG_PUBLIC_IPV6="${value}" ;;
            NODE_NAME_PREFIX) CFG_NODE_NAME_PREFIX="${value}" ;;
            ACME_EMAIL) CFG_ACME_EMAIL="${value}" ;;
            VERSION) CFG_VERSION="${value}" ;;
            USER_CREATED) CFG_USER_CREATED="${value}" ;;
            NGINX_INSTALLED_BY_US) CFG_NGINX_BY_US="${value}" ;;
            SSL_ORIGINAL) CFG_SSL_ORIGINAL="${value}" ;;
            SSL_CHANGED) CFG_SSL_CHANGED="${value}" ;;
            CAMO_SSL_ORIGINAL) CFG_CAMO_SSL_ORIGINAL="${value}" ;;
            CAMO_SSL_CHANGED) CFG_CAMO_SSL_CHANGED="${value}" ;;
            CAMO_COMPANY) CFG_CAMO_COMPANY="${value}" ;;
            CAMO_THEME) CFG_CAMO_THEME="${value}" ;;
            CAMO_NEWS_DAYS) CFG_CAMO_NEWS_DAYS="${value}" ;;
            CAMO_UPTIME) CFG_CAMO_UPTIME="${value}" ;;
            CAMO_EMPLOYEES) CFG_CAMO_EMPLOYEES="${value}" ;;
            CAMO_OFFICES) CFG_CAMO_OFFICES="${value}" ;;
            CAMO_EXT) CFG_CAMO_EXT="${value}" ;;
            FIREWALL_RULES) CFG_FIREWALL_RULES="${value}" ;;
            WARP_ENABLED) CFG_WARP_ENABLED="${value}" ;;
            WARP_MODE) CFG_WARP_MODE="${value}" ;;
            WARP_ORG) CFG_WARP_ORG="${value}" ;;
            WARP_EMAIL) CFG_WARP_EMAIL="${value}" ;;
            WARP_DOMAINS) CFG_WARP_DOMAINS="${value}" ;;
            WARP_READY) CFG_WARP_READY="${value}" ;;
            WARP_CLIENT) CFG_WARP_CLIENT="${value}" ;;
        esac
    done < "${ENV_PATH}"
    [ -n "${CFG_CDN_PREFERRED_DOMAIN}" ] \
        || CFG_CDN_PREFERRED_DOMAIN="${DEFAULT_CDN_PREFERRED_DOMAIN}"
    [ -n "${CFG_ANYTLS_PORT}" ] || CFG_ANYTLS_PORT="${DEFAULT_ANYTLS_PORT}"
    [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_CAMO_ZONE}"
    [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
    # 存量状态可能没带 camo 但有 anytls/hy2：补上（TLS 用伪装域名）。
    if { case ",${CFG_FEATURES}," in *",anytls,"*|*",hy2,"*) true ;; *) false ;; esac; } \
        && [ -n "${CFG_FEATURES}" ]; then
        CFG_FEATURES="$(normalize_features "${CFG_FEATURES}")"
    fi
}

migrate_legacy_node_domain() {
    # v2.3.0 起取消节点域名：旧状态里的 NODE_DOMAIN 废弃并提示。
    # 调用方在 repair/变更落盘前调用；提示后清掉，避免重复提示。
    if [ -n "${CFG_LEGACY_NODE_DOMAIN}" ]; then
        warn "旧节点域名 ${CFG_LEGACY_NODE_DOMAIN} 已废弃（v2.3.0 起 AnyTLS/Hy2 的 TLS 改用伪装域名 ${CFG_CAMO_DOMAIN:-未定}，AnyTLS 改独立端口 ${CFG_ANYTLS_PORT}）。旧 DNS 记录未自动删除，如不需要请到 Cloudflare 手动删除；AnyTLS/Hy2 节点 SNI 与 AnyTLS 端口已变化，须重新导入节点。"
        CFG_LEGACY_NODE_DOMAIN=""
    fi
}

is_installed() {
    [ -f "${ENV_PATH}" ] && [ -x "${BIN_PATH}" ] \
        && [ -f "${UNIT_DIR}/singbox-lite.service" ]
}

has_partial_install() {
    [ -e "${ENV_PATH}" ] || [ -e "${BIN_PATH}" ] || [ -e "${CONFIG_PATH}" ] \
        || [ -e "${NGINX_CONF}" ] || [ -e "${UNIT_DIR}/singbox-lite.service" ] \
        || [ -e "${SHORTCUT_PATH}" ]
}

install_state() {
    if is_installed; then
        printf 'installed'
    elif has_partial_install; then
        printf 'partial'
    else
        printf 'none'
    fi
}

# ---------- 公网 IP / 预检 / 防火墙 ----------

detect_public_ipv4() {
    if [ -n "${CFG_PUBLIC_IPV4:-}" ]; then
        printf '%s' "${CFG_PUBLIC_IPV4}"
        return 0
    fi
    local url ip
    for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip="$(curl -4 -fsS --noproxy '*' --connect-timeout 5 --max-time 10 \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv4 "${ip}"; then
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}

detect_public_ipv6() {
    if [ -n "${CFG_PUBLIC_IPV6:-}" ]; then
        printf '%s' "${CFG_PUBLIC_IPV6}"
        return 0
    fi
    local url ip
    for url in https://api6.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip="$(curl -6 -fsS --noproxy '*' --connect-timeout 5 --max-time 10 \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv6 "${ip}"; then
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}

detect_public_ip() { detect_public_ipv4; }


# 基础工具：命令:apt包:显示名。验证 CF Token、下载、端口检查在装 nginx
# 之前就要用，预检阶段先补齐，免得极简系统在输 Token 那步才失败。
BASIC_TOOLS=(
    "curl:curl:curl"
    "jq:jq:jq"
    "openssl:openssl:openssl"
    "tar:tar:tar"
    "gzip:gzip:gzip"
    "ss:iproute2:ss(iproute2)"
    "update-ca-certificates:ca-certificates:ca-certificates"
)

missing_basic_tools() {
    # 输出缺失项，每行 "显示名 apt包"。
    local entry cmd pkg display
    for entry in "${BASIC_TOOLS[@]}"; do
        IFS=: read -r cmd pkg display <<< "${entry}"
        command -v "${cmd}" >/dev/null 2>&1 \
            || printf '%s %s\n' "${display}" "${pkg}"
    done
}

apt_update_once() {
    # apt-get update 只跑一次；输出走 stderr，不污染调用方的 stdout 捕获。
    [ "${APT_UPDATED}" -eq 1 ] && return 0
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >&2 \
        || die "apt-get update 失败：可能 apt 锁被占用（系统自动更新进行中）、网络或软件源有问题。稍后重试，或手动 apt-get update 看报错。"
    APT_UPDATED=1
}

ensure_basic_tools() {
    # 预检阶段补齐基础工具。提示全部走 stderr（preflight 的 stdout 只输出 arch）。
    local missing=() pkgs=() display pkg
    while read -r display pkg; do
        [ -n "${display}" ] || continue
        missing+=("${display}")
        pkgs+=("${pkg}")
    done < <(missing_basic_tools)
    [ "${#missing[@]}" -eq 0 ] && return 0
    warn "缺少基础依赖: ${missing[*]}（验证 Cloudflare、下载与端口检查要用）。"
    if [ "${ASSUME_YES}" -ne 1 ]; then
        if [ -t 0 ]; then
            ask_yes_no "现在用 apt 安装？(${pkgs[*]})" y >&2 \
                || die "已取消，未做任何改动。请先手动安装: apt-get install -y ${pkgs[*]}，再重跑脚本。"
        else
            die "缺少基础依赖且非交互运行。请先 apt-get install -y ${pkgs[*]}，或加 --yes 让脚本自动安装。"
        fi
    fi
    printf 'apt 安装基础依赖: %s...\n' "${pkgs[*]}" >&2
    apt_update_once
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y -qq "${pkgs[@]}" >&2 \
        || die "apt 安装基础依赖失败：可能 apt 锁被占用（系统自动更新进行中）、网络或软件源有问题。稍后重试，或手动 apt-get install -y ${pkgs[*]}。"
    hash -r
    local still=()
    while read -r display pkg; do
        [ -n "${display}" ] && still+=("${display}")
    done < <(missing_basic_tools)
    [ "${#still[@]}" -eq 0 ] \
        || die "基础依赖装完仍缺: ${still[*]}。请手动检查 apt 软件源后重试。"
    printf '基础依赖已齐全。\n' >&2
}

preflight() {
    require_root
    detect_os
    require_systemd
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)（仅 amd64/arm64）。"
    local avail_kb
    avail_kb="$(df -Pk "${PREFIX:-/}" 2>/dev/null | awk 'NR==2 {print $4}')"
    if [ -n "${avail_kb}" ] && [ "${avail_kb}" -lt 512000 ]; then
        die "磁盘可用空间不足 500MB（当前约 $((avail_kb / 1024))MB），已停止。"
    fi
    # 时钟同步：SS2022/证书/Reality 对时间敏感。
    if command -v timedatectl >/dev/null 2>&1; then
        local synced
        synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || printf '')"
        if [ "${synced}" = "no" ]; then
            warn "系统时钟未同步（NTP），SS2022/证书可能异常。"
            if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] \
                && ask_yes_no "现在开启 NTP 时间同步？" y >&2; then
                timedatectl set-ntp true 2>/dev/null \
                    || warn "开启 NTP 失败，请手动检查时间同步服务。"
            fi
        fi
    fi
    ensure_basic_tools
    # stdout 只输出 arch，调用方 arch="$(preflight)" 捕获。
    printf '%s' "${arch}"
}

firewall_backend() {
    if command -v ufw >/dev/null 2>&1 \
        && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        printf 'ufw'
    elif command -v firewall-cmd >/dev/null 2>&1 \
        && firewall-cmd --state 2>/dev/null | grep -qi '^running'; then
        printf 'firewalld'
    else
        printf ''
    fi
}

needed_firewall_rules() {
    # 输出 "port/proto" 每行一条。
    if needs_nginx; then printf '%s/tcp\n' "${CFG_PORT}"; fi
    if feature_enabled anytls; then printf '%s/tcp\n' "${CFG_ANYTLS_PORT}"; fi
    if feature_enabled cdn; then printf '%s/tcp\n' "${CFG_CDN_ORIGIN_PORT}"; fi
    if feature_enabled camo; then printf '%s/tcp\n' "${HTTP_PORT}"; fi
    if feature_enabled hy2; then printf '%s/udp\n' "${CFG_PORT}"; fi
    if feature_enabled ss2022; then
        printf '%s/tcp\n' "${CFG_SS_PORT}"
        printf '%s/udp\n' "${CFG_SS_PORT}"
    fi
}

apply_firewall_rules() {
    # $1: 1=自动放行。记录脚本添加的规则到 CFG_FIREWALL_RULES 供卸载删除。
    local auto="$1" backend rule port proto
    backend="$(firewall_backend)"
    [ -n "${backend}" ] || return 0
    if [ "${auto}" != "1" ]; then
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            ask_yes_no "检测到 ${backend} 正在启用，自动放行所需端口？" y \
                || return 0
        else
            return 0
        fi
    fi
    local added=""
    while IFS= read -r rule; do
        [ -n "${rule}" ] || continue
        port="${rule%/*}"; proto="${rule#*/}"
        case ",${CFG_FIREWALL_RULES}," in
            *",${backend}:${rule},"*) continue ;;
        esac
        if [ "${backend}" = "ufw" ]; then
            ufw allow "${port}/${proto}" comment 'singbox-lite' >/dev/null 2>&1 \
                || { warn "ufw 放行 ${rule} 失败，请手动放行。"; continue; }
        else
            firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 \
                || { warn "firewalld 放行 ${rule} 失败，请手动放行。"; continue; }
        fi
        added="${added:+${added},}${backend}:${rule}"
        log "防火墙: ${backend} 已放行 ${rule}"
    done <<EOF
$(needed_firewall_rules | sort -u)
EOF
    if [ "${backend}" = "firewalld" ] && [ -n "${added}" ]; then
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    if [ -n "${added}" ]; then
        CFG_FIREWALL_RULES="${CFG_FIREWALL_RULES:+${CFG_FIREWALL_RULES},}${added}"
    fi
}

remove_firewall_rules() {
    [ -n "${CFG_FIREWALL_RULES}" ] || return 0
    local entry backend rule port proto
    local IFS=','
    for entry in ${CFG_FIREWALL_RULES}; do
        backend="${entry%%:*}"; rule="${entry#*:}"
        port="${rule%/*}"; proto="${rule#*/}"
        if [ "${backend}" = "ufw" ] && command -v ufw >/dev/null 2>&1; then
            ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
        elif [ "${backend}" = "firewalld" ] && command -v firewall-cmd >/dev/null 2>&1; then
            firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true
        fi
    done
    if command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    CFG_FIREWALL_RULES=""
}

firewall_reminder() {
    log "防火墙提醒: 请确认云厂商安全组已放行（脚本只能管本机 ufw/firewalld）:"
    needs_nginx && log "  ${CFG_PORT}/TCP（Reality/伪装站/CDN 回源）"
    feature_enabled anytls && log "  ${CFG_ANYTLS_PORT}/TCP（AnyTLS 独立端口）"
    if feature_enabled cdn; then
        log "  ${CFG_CDN_ORIGIN_PORT}/TCP（CDN 回源，Cloudflare 经 Origin Rule 回源到此端口）"
    fi
    feature_enabled camo && log "  ${HTTP_PORT}/TCP（跳转伪装站）"
    feature_enabled hy2 && log "  ${CFG_PORT}/UDP（Hysteria2）"
    feature_enabled ss2022 && log "  ${CFG_SS_PORT}/TCP+UDP（SS2022 中转入站）"
}

# ---------- Cloudflare API ----------
# Token 经 curl --config 文件传递，不出现在进程命令行；不回显、不写日志。

cf_api_raw() {
    # $1 方法, $2 路径, $3 body（可空）。成功输出响应并返回 0；
    # 失败输出响应（可能为空）并返回 1，CF_HTTP_CODE 记录状态码。
    local method="$1" path="$2" body="${3:-}"
    local attempt=1 max_attempts=1
    [ "${method}" = "GET" ] && max_attempts=3
    local tmp_cfg tmp_out http_code response
    tmp_cfg="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-cf.XXXXXX")"
    tmp_out="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-cfout.XXXXXX")"
    chmod 600 "${tmp_cfg}"
    printf 'header = "Authorization: Bearer %s"\n' "${CFG_TOKEN}" > "${tmp_cfg}"
    printf 'header = "Content-Type: application/json"\n' >> "${tmp_cfg}"
    while :; do
        local curl_args=(-sS --connect-timeout 10 --max-time 30
            -K "${tmp_cfg}" -X "${method}" -o "${tmp_out}" -w '%{http_code}')
        [ -n "${body}" ] && curl_args+=(--data "${body}")
        http_code="$(curl "${curl_args[@]}" "${CF_API_BASE}${path}" 2>/dev/null \
            || printf '000')"
        response="$(cat "${tmp_out}" 2>/dev/null || true)"
        if [ "${http_code}" = "429" ] || [ "${http_code#5}" != "${http_code}" ]; then
            if [ "${attempt}" -lt "${max_attempts}" ]; then
                sleep $((attempt * 2))
                attempt=$((attempt + 1))
                continue
            fi
        fi
        break
    done
    rm -f "${tmp_cfg}" "${tmp_out}"
    CF_HTTP_CODE="${http_code}"
    printf '%s' "${response}"
    if [ "${http_code}" = "000" ]; then
        return 1
    fi
    printf '%s' "${response}" | jq -e '.success == true' >/dev/null 2>&1
}

cf_error_text() {
    # $1: 响应 JSON。输出错误码/信息（不含 Token）。
    local err
    err="$(printf '%s' "$1" \
        | jq -r '.errors[]? | "\(.code): \(.message)"' 2>/dev/null \
        | head -n 3 | tr '\n' ';' || true)"
    printf '%s' "${err:-响应无法解析}"
}

cf_api() {
    local method="$1" path="$2" body="${3:-}" resp
    if resp="$(cf_api_raw "${method}" "${path}" "${body}")"; then
        printf '%s' "${resp}"
        return 0
    fi
    if [ "${CF_HTTP_CODE}" = "000" ]; then
        die "Cloudflare API 请求失败（网络不通或超时）: ${method} ${path}。检查网络后重试。"
    fi
    die "Cloudflare API 错误 (HTTP ${CF_HTTP_CODE}) ${method} ${path}: $(cf_error_text "${resp}")。检查 Token 权限（Zone Read + Zone DNS Edit，CDN 另需 Origin Rules Edit）。"
}

cf_verify_token() {
    cf_api_raw GET "/user/tokens/verify" >/dev/null
}

cf_list_zones() {
    # 输出全部 zone 的 JSON 数组（分页拉完），同时存 CF_ZONES_JSON。
    local page=1 all="[]" resp count
    while :; do
        resp="$(cf_api GET "/zones?per_page=50&page=${page}")" || return 1
        count="$(printf '%s' "${resp}" | jq '.result | length')"
        all="$(printf '%s' "${resp}" | jq -c --argjson all "${all}" \
            '$all + .result')"
        [ "${count}" -lt 50 ] && break
        page=$((page + 1))
        [ "${page}" -gt 20 ] && break
    done
    CF_ZONES_JSON="${all}"
    printf '%s' "${all}"
}

cf_zone_id_for() {
    # $1: zone 名。用已列出的 CF_ZONES_JSON 查，查不到再按名查 API。
    local id
    id="$(printf '%s' "${CF_ZONES_JSON}" \
        | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' | head -n 1)"
    if [ -z "${id}" ]; then
        local resp
        resp="$(cf_api GET "/zones?name=$(url_encode "$1")")"
        id="$(printf '%s' "${resp}" | jq -r '.result[0].id // empty')"
    fi
    [ -n "${id}" ] \
        || die "在 Cloudflare 找不到 zone: $1（Token 无权访问或域名未托管到 Cloudflare）。"
    printf '%s' "${id}"
}

cf_zone_id() { cf_zone_id_for "${CFG_ZONE}"; }

cf_probe_zone() {
    # $1 zone_id, $2 是否需要 Origin Rules（1/0）。
    # 分层探针：读 DNS -> 写测试 TXT 再删 -> Origin/Cache 规则列表 -> SSL 设置读。
    # 必需权限缺失写入 CF_MISSING_PERMISSIONS 并返回 1；
    # 可选权限（Zone Settings / Cache Rules）缺失写入 CF_OPTIONAL_MISSING 不阻断。
    local zone_id="$1" need_origin="${2:-0}"
    CF_MISSING_PERMISSIONS=""
    CF_OPTIONAL_MISSING=""
    if ! cf_api_raw GET "/zones/${zone_id}/dns_records?per_page=1" >/dev/null; then
        CF_MISSING_PERMISSIONS="Zone DNS Read（读 DNS 记录）"
        return 1
    fi
    local probe_name
    probe_name="_singbox-lite-probe-$(openssl rand -hex 4)"
    local body resp record_id
    body="$(jq -cn --arg name "${probe_name}" \
        '{type:"TXT",name:$name,content:"singbox-lite-probe",ttl:60}')"
    if resp="$(cf_api_raw POST "/zones/${zone_id}/dns_records" "${body}")"; then
        record_id="$(printf '%s' "${resp}" | jq -r '.result.id // empty')"
        [ -n "${record_id}" ] \
            && cf_api_raw DELETE "/zones/${zone_id}/dns_records/${record_id}" >/dev/null || true
    else
        CF_MISSING_PERMISSIONS="Zone DNS Edit（写 DNS 记录，建记录/DDNS/证书 DNS-01 都需要）"
        return 1
    fi
    if [ "${need_origin}" = "1" ]; then
        if ! cf_api_raw GET "/zones/${zone_id}/rulesets" >/dev/null; then
            CF_MISSING_PERMISSIONS="Origin Rules Edit（CDN 回源端口改写需要）"
            return 1
        fi
        if ! cf_api_raw GET "/zones/${zone_id}/settings/ssl" >/dev/null; then
            CF_OPTIONAL_MISSING="${CF_OPTIONAL_MISSING}Zone Settings Edit（自动设 Full Strict 需要，可手动设置）;"
        fi
    fi
    return 0
}

cf_find_records() {
    local resp
    resp="$(cf_api GET "/zones/$1/dns_records?type=$2&name=$(url_encode "$3")&per_page=100")"
    printf '%s' "${resp}" | jq -c '.result'
}

cf_check_dns_conflicts() {
    # $1 zone_id, 其余为域名。CNAME 冲突报错；已有 A/AAAA 提示将更新。
    local zone_id="$1"; shift
    local name cname_count a_count aaaa_count
    for name in "$@"; do
        [ -n "${name}" ] || continue
        cname_count="$(cf_find_records "${zone_id}" CNAME "${name}" | jq 'length')"
        [ "${cname_count}" = "0" ] \
            || die "${name} 已有 CNAME 记录，与 A/AAAA 记录冲突。请先在 Cloudflare 删除该 CNAME 再重试。"
        a_count="$(cf_find_records "${zone_id}" A "${name}" | jq 'length')"
        aaaa_count="$(cf_find_records "${zone_id}" AAAA "${name}" | jq 'length')"
        if [ "${a_count}" -gt 1 ] || [ "${aaaa_count}" -gt 1 ]; then
            die "${name} 有多条 A/AAAA 记录（A=${a_count} AAAA=${aaaa_count}），无法确定更新哪条。请在 Cloudflare 清理到每种至多一条再重试。"
        fi
        if [ "${a_count}" = "1" ] || [ "${aaaa_count}" = "1" ]; then
            log "Cloudflare: ${name} 已有 DNS 记录，安装时将更新为本机 IP。"
        fi
    done
}

cf_upsert_record() {
    # $1 zone_id, $2 type(A/AAAA), $3 域名, $4 IP, $5 proxied
    local zone_id="$1" rtype="$2" name="$3" ip="$4" proxied_want="${5:-false}"
    local records count record_id current proxied body
    records="$(cf_find_records "${zone_id}" "${rtype}" "${name}")"
    count="$(printf '%s' "${records}" | jq 'length')"
    body="$(jq -cn --arg type "${rtype}" --arg name "${name}" --arg ip "${ip}" \
        --argjson proxied "${proxied_want}" \
        '{type:$type,name:$name,content:$ip,ttl:300,proxied:$proxied}')"
    if [ "${count}" = "0" ]; then
        cf_api POST "/zones/${zone_id}/dns_records" "${body}" >/dev/null
        log "Cloudflare: 已创建 ${rtype} 记录 ${name} -> ${ip}（$([ "${proxied_want}" = "true" ] && printf '橙云' || printf '灰云')）"
    elif [ "${count}" = "1" ]; then
        record_id="$(printf '%s' "${records}" | jq -r '.[0].id')"
        current="$(printf '%s' "${records}" | jq -r '.[0].content')"
        proxied="$(printf '%s' "${records}" | jq -r '.[0].proxied')"
        if [ "${current}" = "${ip}" ] && [ "${proxied}" = "${proxied_want}" ]; then
            log "Cloudflare: ${rtype} 记录 ${name} -> ${ip} 已是最新，未改动"
        else
            cf_api PUT "/zones/${zone_id}/dns_records/${record_id}" "${body}" >/dev/null
            log "Cloudflare: 已更新 ${rtype} 记录 ${name} -> ${ip}（$([ "${proxied_want}" = "true" ] && printf '橙云' || printf '灰云')）"
        fi
    else
        die "${name} 有 ${count} 条 ${rtype} 记录，无法确定更新哪条。请在 Cloudflare 清理到只剩一条再重试。"
    fi
}

cf_upsert_a() { cf_upsert_record "$1" A "$2" "$3" "${4:-false}"; }

cf_upsert_domain_ips() {
    # $1 zone_id, $2 域名, $3 proxied。按本机 v4/v6 建 A/AAAA。
    local zone_id="$1" name="$2" proxied="${3:-false}"
    [ -n "${CFG_PUBLIC_IPV4}" ] \
        && cf_upsert_record "${zone_id}" A "${name}" "${CFG_PUBLIC_IPV4}" "${proxied}"
    [ -n "${CFG_PUBLIC_IPV6}" ] \
        && cf_upsert_record "${zone_id}" AAAA "${name}" "${CFG_PUBLIC_IPV6}" "${proxied}"
    return 0
}

cf_delete_domain_records() {
    local zone_id="$1" name="$2" rtype records id
    for rtype in A AAAA; do
        records="$(cf_find_records "${zone_id}" "${rtype}" "${name}")"
        for id in $(printf '%s' "${records}" | jq -r '.[].id'); do
            cf_api DELETE "/zones/${zone_id}/dns_records/${id}" >/dev/null
            log "Cloudflare: 已删除 ${rtype} 记录 ${name} (${id})"
        done
    done
}

cf_get_ssl_mode() {
    local resp
    resp="$(cf_api_raw GET "/zones/$1/settings/ssl")" || return 1
    printf '%s' "${resp}" | jq -r '.result.value // empty'
}

domain_proxied() {
    # 伪装域名是否开橙云。伪装站是普通 HTTPS 站，可橙云；
    # AnyTLS/Hy2 客户端连本机 IP、只借伪装域名做 SNI/证书，不解析它，
    # 不受橙云影响。但 CF 代理回源端口受限，主端口非 443 时
    # 橙云回源会断，保持灰云。
    if [ "${CFG_PORT}" = "443" ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

cf_set_ssl_strict() {
    # $1 zone_id, $2 zone 名（提示文案）, $3 main|camo（原值记录到对应变量，
    # 卸载分别恢复）。尽力设 Full (Strict)：橙云域名需要它，
    # 否则 Flexible 回源走 HTTP 会和源站 80->443 跳转打架。
    local zone_id="$1" zone_name="${2:-${CFG_ZONE}}" kind="${3:-main}" current=""
    current="$(cf_get_ssl_mode "${zone_id}" || true)"
    if [ "${current}" = "strict" ]; then
        log "Cloudflare: zone ${zone_name} SSL 模式已是 Full (Strict)。"
        return 0
    fi
    if [ -n "${current}" ]; then
        if [ "${kind}" = "camo" ]; then
            [ -n "${CFG_CAMO_SSL_ORIGINAL}" ] || CFG_CAMO_SSL_ORIGINAL="${current}"
        else
            [ -n "${CFG_SSL_ORIGINAL}" ] || CFG_SSL_ORIGINAL="${current}"
        fi
    fi
    warn "将把 zone ${zone_name} 的 SSL 模式从 ${current:-未知} 改为 Full (Strict)。这是 Zone 级设置，会影响该域名下其他子域名。"
    if cf_api_raw PATCH "/zones/${zone_id}/settings/ssl" '{"value":"strict"}' >/dev/null; then
        if [ "${kind}" = "camo" ]; then
            CFG_CAMO_SSL_CHANGED=1
            log "Cloudflare: zone ${zone_name} SSL 模式已设为 Full (Strict)（原值 ${CFG_CAMO_SSL_ORIGINAL:-未知} 已记录，卸载时可恢复）。"
        else
            CFG_SSL_CHANGED=1
            log "Cloudflare: zone ${zone_name} SSL 模式已设为 Full (Strict)（原值 ${CFG_SSL_ORIGINAL:-未知} 已记录，卸载时可恢复）。"
        fi
    else
        warn "未能自动设置 Cloudflare SSL 模式（Token 可能缺 Zone Settings Edit 权限）。请手动到 Cloudflare 面板 SSL/TLS -> 概述，把 zone ${zone_name} 加密模式设为 Full (Strict)，否则橙云域名回源会失败。"
    fi
}

cf_ensure_ssl_strict_for_proxied() {
    # 有橙云域名就确保对应 zone 为 Full (Strict)：CDN 恒橙云；
    # 伪装域名仅主端口 443 时橙云。伪装分开主域名时单独处理伪装 zone。
    local need_main=0
    feature_enabled cdn && need_main=1
    if [ "$(domain_proxied)" = "true" ]; then
        if feature_enabled camo; then
            if separate_camo_zone; then
                [ -n "${CFG_CAMO_ZONE_ID}" ] \
                    || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_set_ssl_strict "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_ZONE}" camo
            else
                need_main=1
            fi
        fi
    fi
    if [ "${need_main}" -eq 1 ]; then
        [ -n "${CFG_ZONE_ID}" ] || CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        cf_set_ssl_strict "${CFG_ZONE_ID}" "${CFG_ZONE}" main
    fi
}

cf_restore_ssl_mode() {
    # $1 zone_id, $2 main|camo
    local zone_id="$1" kind="${2:-main}" changed="" original=""
    if [ "${kind}" = "camo" ]; then
        changed="${CFG_CAMO_SSL_CHANGED}"; original="${CFG_CAMO_SSL_ORIGINAL}"
    else
        changed="${CFG_SSL_CHANGED}"; original="${CFG_SSL_ORIGINAL}"
    fi
    [ "${changed}" = "1" ] && [ -n "${original}" ] || return 0
    if cf_api_raw PATCH "/zones/${zone_id}/settings/ssl" \
        "$(jq -cn --arg v "${original}" '{value:$v}')" >/dev/null; then
        log "Cloudflare: zone SSL 模式已恢复为 ${original}。"
        if [ "${kind}" = "camo" ]; then
            CFG_CAMO_SSL_CHANGED=0
        else
            CFG_SSL_CHANGED=0
        fi
    else
        warn "恢复 zone SSL 模式失败，请手动到 Cloudflare 面板改回 ${original}。"
    fi
}

# Rulesets 通用增删：只动自己 ref 的规则，保留他人规则。
cf_ruleset_upsert_rule() {
    # $1 zone_id, $2 phase, $3 rule JSON（含 ref）
    local zone_id="$1" phase="$2" rule="$3"
    local resp ruleset_id rules new_rules body
    resp="$(cf_api GET "/zones/${zone_id}/rulesets")"
    ruleset_id="$(printf '%s' "${resp}" | jq -r --arg phase "${phase}" \
        '.result[] | select(.phase == $phase and .kind == "zone") | .id' | head -n 1)"
    if [ -z "${ruleset_id}" ]; then
        body="$(jq -cn --arg phase "${phase}" --argjson rule "${rule}" \
            '{name:"singbox-lite",kind:"zone",phase:$phase,rules:[$rule]}')"
        cf_api POST "/zones/${zone_id}/rulesets" "${body}" >/dev/null
        return 0
    fi
    resp="$(cf_api GET "/zones/${zone_id}/rulesets/${ruleset_id}")"
    rules="$(printf '%s' "${resp}" | jq -c '.result.rules // []')"
    new_rules="$(printf '%s' "${rules}" | jq -c --argjson rule "${rule}" \
        '[.[] | select(.ref != $rule.ref)] + [$rule]')"
    body="$(jq -cn --argjson rules "${new_rules}" '{rules:$rules}')"
    cf_api PUT "/zones/${zone_id}/rulesets/${ruleset_id}" "${body}" >/dev/null
}

cf_ruleset_remove_rule() {
    # $1 zone_id, $2 phase, $3 ref
    local zone_id="$1" phase="$2" ref="$3"
    local resp ruleset_id rules new_rules body
    resp="$(cf_api_raw GET "/zones/${zone_id}/rulesets")" || return 0
    ruleset_id="$(printf '%s' "${resp}" | jq -r --arg phase "${phase}" \
        '.result[] | select(.phase == $phase and .kind == "zone") | .id' | head -n 1)"
    [ -n "${ruleset_id}" ] || return 0
    resp="$(cf_api GET "/zones/${zone_id}/rulesets/${ruleset_id}")"
    rules="$(printf '%s' "${resp}" | jq -c '.result.rules // []')"
    new_rules="$(printf '%s' "${rules}" | jq -c --arg ref "${ref}" \
        '[.[] | select(.ref != $ref)]')"
    if [ "$(printf '%s' "${rules}" | jq 'length')" = \
         "$(printf '%s' "${new_rules}" | jq 'length')" ]; then
        return 0
    fi
    body="$(jq -cn --argjson rules "${new_rules}" '{rules:$rules}')"
    cf_api PUT "/zones/${zone_id}/rulesets/${ruleset_id}" "${body}" >/dev/null
    log "Cloudflare: 已删除 singbox-lite 的 ${phase} 规则 (${ref})，其他规则保留。"
}

cf_set_cdn_rules() {
    # $1 zone_id。Origin Rule 改回源端口 + Cache Rule 秘密路径绕过缓存。
    local zone_id="$1" origin_rule cache_rule
    origin_rule="$(jq -cn --arg host "${CFG_CDN_DOMAIN}" \
        --argjson port "${CFG_CDN_ORIGIN_PORT}" \
        '{ref:"singbox_lite_cdn_origin",
          description:"singbox-lite CDN origin port",
          expression:("http.host eq \"" + $host + "\""),
          action:"route",
          action_parameters:{origin:{port:$port}}}')"
    cf_ruleset_upsert_rule "${zone_id}" "http_request_origin" "${origin_rule}"
    log "Cloudflare: Origin Rule 已设置（${CFG_CDN_DOMAIN} 回源端口 ${CFG_CDN_ORIGIN_PORT}，他人规则保留）。"
    cache_rule="$(jq -cn --arg host "${CFG_CDN_DOMAIN}" --arg path "${CFG_CDN_PATH}" \
        '{ref:"singbox_lite_cdn_cache",
          description:"singbox-lite CDN cache bypass",
          expression:("http.host eq \"" + $host + "\" and http.request.uri.path eq \"" + $path + "\""),
          action:"set_cache_settings",
          action_parameters:{cache:false}}')"
    if (cf_ruleset_upsert_rule "${zone_id}" "http_request_cache_settings" \
            "${cache_rule}") 2>/dev/null; then
        log "Cloudflare: Cache Rule 已设置（CDN 秘密路径绕过缓存）。"
    else
        warn "未能设置 Cache Rule（Token 可能缺 Cache Rules Edit 权限）。如自建了缓存规则，请对 CDN 秘密路径手动设 Bypass。"
    fi
}

cf_remove_cdn_rules() {
    local zone_id="$1"
    cf_ruleset_remove_rule "${zone_id}" "http_request_origin" "singbox_lite_cdn_origin"
    cf_ruleset_remove_rule "${zone_id}" "http_request_cache_settings" "singbox_lite_cdn_cache"
}

# ---------- WARP 可选出站（域名分流） ----------
# 可选、默认关。启用后 direct 用户访问指定域名时改走 Cloudflare WARP
# （sing-box WireGuard endpoint，tag=warp）；中转用户（auth_user 非 direct）
# 的路由规则排在 WARP 规则之前，命中域名仍走中转，不受影响。
# 注册走 WARP 客户端的非官方接口（免费版 / Zero Trust），失败不阻断
# 安装与其它功能：标记未就绪（WARP_READY=0），之后 warp rebuild 重试。
# 也可手动粘贴已有 wg-quick 配置（mode=manual）作为兜底。
# 凭据（WG 私钥等）只存 ${WARP_CRED_PATH}（0600），不回显、不进日志；
# 普通/全量卸载都删除（凭据不是证书，不保留）。

warp_mode_display() {
    case "${1:-${CFG_WARP_MODE}}" in
        free) printf '免费版' ;;
        zero-trust) printf 'Zero Trust' ;;
        manual) printf '手动 wg-quick' ;;
        *) printf '%s' "${1:-${CFG_WARP_MODE:-未定}}" ;;
    esac
}

normalize_warp_domains() {
    # $1 域名列表（逗号/空格/分号分隔）。支持 *.example.com（通配子域）
    # 与精确域名；小写规范化、去尾点、去重。非法项 die 并指出。
    local input="$1" item base out=""
    local cleaned
    cleaned="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr ',;' '  ')"
    for item in ${cleaned}; do
        item="${item%.}"
        case "${item}" in
            '*.'*) base="${item#\*.}" ;;
            '.'*)  base="${item#.}"; item="*.${base}" ;;
            *)     base="${item}" ;;
        esac
        case "${base}" in
            *.*) ;;
            *) die "WARP 分流域名不合法: ${item}（应为完整域名，如 example.com 或 *.example.com）。" ;;
        esac
        validate_hostname "${base}" \
            || die "WARP 分流域名不合法: ${item}（字母/数字/连字符/点，通配只允许 *. 前缀）。"
        case ",${out}," in
            *",${item},"*) ;;
            *) out="${out:+${out},}${item}" ;;
        esac
    done
    printf '%s' "${out}"
}

warp_domain_count() {
    [ -n "${CFG_WARP_DOMAINS}" ] || { printf '0'; return 0; }
    local IFS=',' count=0 d
    for d in ${CFG_WARP_DOMAINS}; do
        [ -n "${d}" ] && count=$((count + 1))
    done
    printf '%s' "${count}"
}

warp_cred_valid() {
    [ -f "${WARP_CRED_PATH}" ] || return 1
    jq -e '.private_key and .peer_public_key and .endpoint_address
           and (.endpoint_port | type == "number")
           and (.addresses | type == "array" and length > 0)' \
        "${WARP_CRED_PATH}" >/dev/null 2>&1
}

warp_active() {
    # 启用 + 已就绪 + 凭据齐全才生成 endpoint 与分流规则。
    [ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_READY}" = "1" ] \
        && warp_cred_valid
}

warp_write_cred() {
    # $1 凭据 JSON 文件（已校验字段）。原子写入 0600。
    mkdir -p "${ETC_DIR}"
    ensure_etc_perms
    local tmp="${WARP_CRED_PATH}.tmp"
    umask 077
    jq -c . "$1" > "${tmp}" || return 1
    chmod 600 "${tmp}"
    mv "${tmp}" "${WARP_CRED_PATH}"
}

warp_endpoint_json() {
    # 由凭据文件生成 sing-box 1.11+ WireGuard endpoint 对象（紧凑 JSON）。
    jq -c '{
        type: "wireguard",
        tag: "warp",
        address: .addresses,
        private_key: .private_key,
        mtu: (.mtu // 1280),
        peers: [(
            {
                address: .endpoint_address,
                port: .endpoint_port,
                public_key: .peer_public_key,
                allowed_ips: ["0.0.0.0/0", "::/0"],
                persistent_keepalive_interval: (.keepalive // 25)
            }
            + (if (.reserved // [] | length) > 0
               then {reserved: .reserved} else {} end)
            + (if (.preshared_key // "") != ""
               then {pre_shared_key: .preshared_key} else {} end)
        )]
    }' "${WARP_CRED_PATH}"
}

warp_route_rule_json() {
    # WARP 分流规则：仅 direct 用户 + 域名命中。*.example.com 转
    # domain_suffix ".example.com"（只匹配子域，不含裸域本身）；
    # 精确域名进 domain。输出单行 JSON（不含尾逗号）。
    local exact="" suffix="" d esep="" ssep=""
    local IFS=','
    for d in ${CFG_WARP_DOMAINS}; do
        [ -n "${d}" ] || continue
        case "${d}" in
            '*.'*)
                suffix="${suffix}${ssep}\"$(json_escape ".${d#\*.}")\""
                ssep=", " ;;
            *)
                exact="${exact}${esep}\"$(json_escape "${d}")\""
                esep=", " ;;
        esac
    done
    unset IFS
    local fields=""
    [ -n "${exact}" ] && fields="${fields}, \"domain\": [${exact}]"
    [ -n "${suffix}" ] && fields="${fields}, \"domain_suffix\": [${suffix}]"
    printf '{ "auth_user": ["direct"]%s, "outbound": "warp" }' "${fields}"
}

gen_wg_keypair() {
    # $1 可选 sing-box 二进制路径。输出 "私钥 公钥"（base64）。
    # 优先 sing-box generate wg-keypair（已装二进制时），否则 openssl
    # X25519：DER 尾部 32 字节即原始密钥。
    local bin="${1:-${BIN_PATH}}" out priv pub tmpdir
    if [ -n "${bin}" ] && [ -x "${bin}" ]; then
        if out="$("${bin}" generate wg-keypair 2>/dev/null)"; then
            priv="$(printf '%s\n' "${out}" \
                | sed -n 's/^PrivateKey:[[:space:]]*//p' | head -n 1)"
            pub="$(printf '%s\n' "${out}" \
                | sed -n 's/^PublicKey:[[:space:]]*//p' | head -n 1)"
            if [ -n "${priv}" ] && [ -n "${pub}" ]; then
                printf '%s %s' "${priv}" "${pub}"
                return 0
            fi
        fi
    fi
    command -v openssl >/dev/null 2>&1 || return 1
    make_tmp
    tmpdir="$(mktemp -d "${TMP_DIR}/wgkey.XXXXXX")" || return 1
    chmod 700 "${tmpdir}"
    openssl genpkey -algorithm X25519 -out "${tmpdir}/key.pem" \
        >/dev/null 2>&1 || { rm -rf "${tmpdir}"; return 1; }
    priv="$(openssl pkey -in "${tmpdir}/key.pem" -outform DER 2>/dev/null \
        | tail -c 32 | openssl base64 -A)"
    pub="$(openssl pkey -in "${tmpdir}/key.pem" -pubout -outform DER \
        2>/dev/null | tail -c 32 | openssl base64 -A)"
    rm -rf "${tmpdir}"
    [ "${#priv}" -eq 44 ] && [ "${#pub}" -eq 44 ] || return 1
    printf '%s %s' "${priv}" "${pub}"
}

warp_random_token() {
    # $1 长度。字母数字随机串（install_id / fcm_token 用）。
    local len="$1" out=""
    while [ "${#out}" -lt "${len}" ]; do
        out="${out}$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9')"
    done
    printf '%s' "${out}" | cut -c "1-${len}"
}

warp_extract_jwt() {
    # 从 com.cloudflare.warp://...?token=<JWT> / 成功页 onclick 串 /
    # 裸 JWT 中提取 JWT。提取不到或格式不对返回 1（不回显输入）。
    local input="$1" token=""
    case "${input}" in
        *token=*)
            token="${input#*token=}"
            token="${token%%[&\"\'\ )]*}"
            ;;
        *)
            token="$(printf '%s' "${input}" | tr -d '[:space:]')"
            ;;
    esac
    token="$(url_decode "${token}")"
    case "${token}" in
        *.*.*) ;;
        *) return 1 ;;
    esac
    case "${token}" in
        *[!A-Za-z0-9._-]*) return 1 ;;
    esac
    local seg count=0
    local IFS='.'
    for seg in ${token}; do
        count=$((count + 1))
        [ -n "${seg}" ] || return 1
    done
    unset IFS
    [ "${count}" -eq 3 ] || return 1
    printf '%s' "${token}"
}

warp_reserved_from_client_id() {
    # $1 client_id（base64，解码 3 字节）。输出 JSON 数组如 [1,2,3]；
    # 缺失/解码失败输出 []。
    [ -n "${1:-}" ] || { printf '[]'; return 0; }
    local bytes
    bytes="$(printf '%s' "$1" | openssl base64 -d -A 2>/dev/null \
        | od -An -tu1 | tr -s ' ' '\n' | grep -E '^[0-9]+$' | head -n 3 \
        | tr '\n' ',' | sed 's/,$//')"
    if [ -n "${bytes}" ]; then
        printf '[%s]' "${bytes}"
    else
        printf '[]'
    fi
}

warp_parse_endpoint() {
    # $1 host:port / [v6]:port / host（缺省端口 2408）。
    # 输出 "地址 端口"；不合法返回 1。
    local ep="$1" addr="" port="2408"
    case "${ep}" in
        '['*']:'*)
            addr="${ep#\[}"; addr="${addr%%\]*}"
            port="${ep##*:}"
            ;;
        *:*)
            # 多个冒号且末段非端口样式时按裸 IPv6 处理（端口缺省）
            case "${ep##*:}" in
                ''|*[!0-9]*) addr="${ep}" ;;
                *)
                    if [ "$(printf '%s' "${ep}" | tr -cd ':' | wc -c)" -gt 1 ] \
                        && ! validate_ipv6 "${ep%:*}"; then
                        addr="${ep}"
                    else
                        addr="${ep%:*}"; port="${ep##*:}"
                    fi
                    ;;
            esac
            ;;
        *) addr="${ep}" ;;
    esac
    [ -n "${addr}" ] || return 1
    validate_port "${port}" || return 1
    if ! validate_ipv4 "${addr}" && ! validate_ipv6 "${addr}"; then
        validate_hostname "${addr}" || return 1
    fi
    printf '%s %s' "${addr}" "${port}"
}

warp_client_candidates() {
    # 输出候选行（接口路径|客户端版本|UA）：上次成功版本优先，其后内置新→旧，去重。
    # 环境变量 SINGBOX_WARP_API_BASE / SINGBOX_WARP_CLIENT_VERSION 显式指定时只用它。
    if [ -n "${SINGBOX_WARP_API_BASE:-${WARP_API_BASE:-}}" ] || [ -n "${SINGBOX_WARP_CLIENT_VERSION:-}" ]; then
        local base="${SINGBOX_WARP_API_BASE:-${WARP_API_BASE:-${WARP_API_HOST}/v0a2158}}"
        printf '%s|%s|%s\n' "${base##*/}" \
            "${SINGBOX_WARP_CLIENT_VERSION:-a-6.10-2158}" \
            "${SINGBOX_WARP_USER_AGENT:-okhttp/3.12.1}"
        return 0
    fi
    { [ -n "${CFG_WARP_CLIENT:-}" ] && printf '%s\n' "${CFG_WARP_CLIENT}"
      printf '%s\n' "${WARP_CLIENT_CANDIDATES}"; } | awk '!seen[$0]++'
}

warp_register_api_once() {
    # $1 模式，$2 JWT，$3 公钥，$4 候选行。成功输出响应 JSON；
    # 失败返回码: 2=版本相关拒绝可换候选重试，1=其他失败。原因写 stderr。
    local mode="$1" jwt="$2" pubkey="$3" cand="$4" body
    local api_path client_version user_agent
    api_path="${cand%%|*}"; cand="${cand#*|}"
    client_version="${cand%%|*}"; user_agent="${cand#*|}"
    if [ "${mode}" = "zero-trust" ]; then
        body="$(jq -cn --arg key "${pubkey}" '{
            key: $key, install_id: "", fcm_token: "",
            type: "Android", locale: "en_US", model: "PC",
            name: "singbox-lite", serial_number: ""
        }')" || return 1
    else
        local install_id fcm tos
        install_id="$(warp_random_token 22)"
        fcm="${install_id}:APA91b$(warp_random_token 134)"
        tos="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"
        body="$(jq -cn --arg key "${pubkey}" \
            --arg install_id "${install_id}" --arg fcm "${fcm}" \
            --arg tos "${tos}" '{
            key: $key, install_id: $install_id, fcm_token: $fcm,
            tos: $tos, model: "PC", type: "Android", locale: "en_US"
        }')" || return 1
    fi
    local tmp_cfg tmp_out http_code response base_url
    tmp_cfg="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-warp.XXXXXX")"
    tmp_out="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-warpout.XXXXXX")"
    chmod 600 "${tmp_cfg}"
    {
        printf 'header = "CF-Client-Version: %s"\n' "${client_version}"
        printf 'header = "User-Agent: %s"\n' "${user_agent}"
        printf 'header = "Content-Type: application/json"\n'
        printf 'header = "Accept: application/json"\n'
        if [ "${mode}" = "zero-trust" ]; then
            printf 'header = "%s: %s"\n' \
                "${SINGBOX_WARP_ZT_HEADER:-CF-Access-Jwt-Assertion}" "${jwt}"
        fi
    } > "${tmp_cfg}"
    if [ -n "${SINGBOX_WARP_API_BASE:-${WARP_API_BASE:-}}" ]; then
        base_url="${SINGBOX_WARP_API_BASE:-${WARP_API_BASE}}"
    else
        base_url="${WARP_API_HOST}/${api_path}"
    fi
    local curl_args=(-sS --connect-timeout 10 --max-time 30
        -K "${tmp_cfg}" -X POST -o "${tmp_out}" -w '%{http_code}'
        --data "${body}")
    case "${base_url}" in
        https://*) curl_args+=(--tlsv1.2 --tls-max 1.2) ;;
    esac
    http_code="$(curl "${curl_args[@]}" "${base_url}/reg" 2>/dev/null \
        || printf '000')"
    response="$(cat "${tmp_out}" 2>/dev/null || true)"
    rm -f "${tmp_cfg}" "${tmp_out}"
    if [ "${http_code}" = "000" ]; then
        printf 'WARP 注册请求失败（网络不通或超时）。' >&2
        return 1
    fi
    case "${http_code}" in
        2*) ;;
        *)
            local err
            err="$(printf '%s' "${response}" \
                | jq -r '.errors[]? | "\(.code // ""): \(.message // "")"' \
                    2>/dev/null | head -n 2 | tr '\n' ';' || true)"
            printf 'WARP 注册被拒绝（HTTP %s，客户端版本 %s%s）。' \
                "${http_code}" "${client_version}" "${err:+，${err}}" >&2
            # 版本相关拒绝：429（不像官方客户端）/404（接口路径淘汰）/
            # 426，或错误信息提及版本升级——换下一候选重试。
            case "${http_code}" in
                429|404|426) return 2 ;;
            esac
            case "$(printf '%s' "${err}" | tr 'A-Z' 'a-z')" in
                *version*|*upgrade*|*outdated*|*client*) return 2 ;;
            esac
            if [ "${mode}" = "zero-trust" ]; then
                printf 'ZT token 约 60 秒过期，过期请重新打开组织登录页取新 token 再重试。' >&2
            fi
            return 1
            ;;
    esac
    printf '%s' "${response}" | jq -e '.config.peers[0].public_key' \
        >/dev/null 2>&1 || {
        printf 'WARP 注册响应缺少 config.peers，无法解析。' >&2
        return 1
    }
    printf '%s' "${response}"
}

warp_register_api() {
    # $1 模式 free|zero-trust，$2 JWT（zero-trust 时），$3 WG 公钥。
    # 依次用候选客户端版本注册；成功把候选存 CFG_WARP_CLIENT（随状态持久化）。
    local mode="$1" jwt="$2" pubkey="$3" cand resp rc
    while IFS= read -r cand; do
        [ -n "${cand}" ] || continue
        resp="$(warp_register_api_once "${mode}" "${jwt}" "${pubkey}" "${cand}")"
        rc=$?
        if [ "${rc}" -eq 0 ]; then
            # 本函数在命令替换子 shell 里跑，成功候选经文件回传父 shell
            printf '%s' "${cand}" > "${TMPDIR:-/tmp}/singbox-lite-warp-client-$$" 2>/dev/null || true
            printf '%s' "${resp}"
            return 0
        fi
        if [ "${rc}" -eq 2 ]; then
            printf ' 换客户端版本重试…' >&2
            continue
        fi
        return 1
    done <<EOF
$(warp_client_candidates)
EOF
    printf 'WARP 注册所有客户端版本候选均被拒绝，接口可能已变更；可手动粘贴 wg-quick 配置，或等脚本更新候选版本。' >&2
    return 1
}

warp_cred_from_response() {
    # $1 模式，$2 WG 私钥，$3 注册响应 JSON，$4 输出凭据文件。
    local mode="$1" priv="$2" resp="$3" out="$4"
    local peer_pub endpoint_host endpoint_v4 addr_port ep_addr ep_port
    peer_pub="$(printf '%s' "${resp}" | jq -r '.config.peers[0].public_key // ""')"
    endpoint_host="$(printf '%s' "${resp}" \
        | jq -r '.config.peers[0].endpoint.host // ""')"
    endpoint_v4="$(printf '%s' "${resp}" \
        | jq -r '.config.peers[0].endpoint.v4 // ""')"
    if [ -z "${endpoint_host}" ] && [ -n "${endpoint_v4}" ]; then
        # v4 形如 162.159.x.x:0（端口占位），取地址配默认端口
        endpoint_host="${endpoint_v4%:*}"
    fi
    [ -n "${endpoint_host}" ] || endpoint_host="engage.cloudflareclient.com:2408"
    addr_port="$(warp_parse_endpoint "${endpoint_host}")" || return 1
    ep_addr="${addr_port% *}"; ep_port="${addr_port#* }"
    local v4 v6 client_id reserved device_id access_token
    v4="$(printf '%s' "${resp}" | jq -r '.config.interface.addresses.v4 // ""')"
    v6="$(printf '%s' "${resp}" | jq -r '.config.interface.addresses.v6 // ""')"
    client_id="$(printf '%s' "${resp}" | jq -r '.config.client_id // ""')"
    reserved="$(warp_reserved_from_client_id "${client_id}")"
    device_id="$(printf '%s' "${resp}" | jq -r '.id // ""')"
    access_token="$(printf '%s' "${resp}" | jq -r '.token // ""')"
    local addresses="[]"
    if [ -n "${v4}" ]; then
        case "${v4}" in */*) ;; *) v4="${v4}/32" ;; esac
        addresses="$(printf '%s' "${addresses}" | jq -c --arg a "${v4}" '. + [$a]')"
    fi
    if [ -n "${v6}" ]; then
        case "${v6}" in */*) ;; *) v6="${v6}/128" ;; esac
        addresses="$(printf '%s' "${addresses}" | jq -c --arg a "${v6}" '. + [$a]')"
    fi
    [ "${addresses}" != "[]" ] || return 1
    [ -n "${peer_pub}" ] || return 1
    jq -cn --arg mode "${mode}" --arg org "${CFG_WARP_ORG}" \
        --arg priv "${priv}" --arg peer "${peer_pub}" \
        --arg ep "${ep_addr}" --argjson port "${ep_port}" \
        --argjson addresses "${addresses}" --argjson reserved "${reserved}" \
        --arg device_id "${device_id}" --arg access_token "${access_token}" \
        '{mode: $mode, org: $org, private_key: $priv,
          peer_public_key: $peer, endpoint_address: $ep,
          endpoint_port: $port, addresses: $addresses,
          reserved: $reserved, mtu: 1280, keepalive: 25,
          device_id: $device_id, access_token: $access_token}' > "${out}"
}

warp_register() {
    # $1 模式 free|zero-trust，$2 JWT（可空）。成功写凭据文件返回 0；
    # 失败返回 1（原因已打印），不写/不覆盖旧凭据。
    local mode="$1" jwt="${2:-}" keypair priv pub resp tmp_cred
    keypair="$(gen_wg_keypair)" || {
        warn "生成 WireGuard 密钥失败（sing-box 与 openssl 都不可用）。"
        return 1
    }
    priv="${keypair% *}"; pub="${keypair#* }"
    log "正在注册 WARP 设备（$(warp_mode_display "${mode}")）..."
    rm -f "${TMPDIR:-/tmp}/singbox-lite-warp-client-$$"
    if ! resp="$(warp_register_api "${mode}" "${jwt}" "${pub}")"; then
        printf '\n' >&2
        return 1
    fi
    if [ -r "${TMPDIR:-/tmp}/singbox-lite-warp-client-$$" ]; then
        CFG_WARP_CLIENT="$(cat "${TMPDIR:-/tmp}/singbox-lite-warp-client-$$")"
        rm -f "${TMPDIR:-/tmp}/singbox-lite-warp-client-$$"
    fi
    make_tmp
    tmp_cred="${TMP_DIR}/warp-cred-$$.json"
    if ! warp_cred_from_response "${mode}" "${priv}" "${resp}" "${tmp_cred}"; then
        warn "WARP 注册响应解析失败（地址/端点字段异常）。"
        rm -f "${tmp_cred}"
        return 1
    fi
    warp_write_cred "${tmp_cred}" || { rm -f "${tmp_cred}"; return 1; }
    rm -f "${tmp_cred}"
    log "WARP 注册成功，凭据已保存（0600，不回显）。"
    return 0
}

warp_parse_wg_quick() {
    # $1 wg-quick 配置文件，$2 输出凭据 JSON 文件。
    # 解析 [Interface] PrivateKey/Address/MTU 与 [Peer]
    # PublicKey/Endpoint/PersistentKeepalive/PresharedKey/Reserved。
    local file="$1" out="$2" section="" line key value
    local priv="" peer="" endpoint="" mtu="1280" keepalive="25"
    local preshared="" reserved="[]" addresses="[]"
    [ -r "${file}" ] || { warn "读不到 wg-quick 配置文件: ${file}"; return 1; }
    while IFS= read -r line || [ -n "${line}" ]; do
        line="${line%$'\r'}"
        line="$(printf '%s' "${line}" \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        case "${line}" in
            ''|'#'*|';'*) continue ;;
            '[Interface]') section="interface"; continue ;;
            '[Peer]') section="peer"; continue ;;
            '['*']') section="other"; continue ;;
        esac
        case "${line}" in *=*) ;; *) continue ;; esac
        key="$(printf '%s' "${line%%=*}" | tr -d '[:space:]' \
            | tr 'A-Z' 'a-z')"
        value="$(printf '%s' "${line#*=}" \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        if [ "${section}" = "interface" ]; then
            case "${key}" in
                privatekey) priv="${value}" ;;
                address)
                    local a
                    local IFS=','
                    for a in ${value}; do
                        a="$(printf '%s' "${a}" | tr -d '[:space:]')"
                        [ -n "${a}" ] || continue
                        case "${a}" in
                            */*) ;;
                            *:*) a="${a}/128" ;;
                            *) a="${a}/32" ;;
                        esac
                        addresses="$(printf '%s' "${addresses}" \
                            | jq -c --arg x "${a}" '. + [$x]')"
                    done
                    unset IFS
                    ;;
                mtu) validate_port "${value}" && mtu="${value}" ;;
            esac
        elif [ "${section}" = "peer" ]; then
            case "${key}" in
                publickey) peer="${value}" ;;
                endpoint) endpoint="${value}" ;;
                persistentkeepalive)
                    case "${value}" in ''|*[!0-9]*) ;; *) keepalive="${value}" ;; esac
                    ;;
                presharedkey) preshared="${value}" ;;
                reserved)
                    local nums
                    nums="$(printf '%s' "${value}" | tr -dc '0-9,' \
                        | sed -e 's/^,//' -e 's/,$//')"
                    [ -n "${nums}" ] && reserved="[${nums}]"
                    ;;
            esac
        fi
    done < "${file}"
    local k
    for k in "${priv}" "${peer}"; do
        if [ "${#k}" -ne 44 ] \
            || [ "$(printf '%s' "${k}" | openssl base64 -d -A 2>/dev/null \
                    | wc -c)" -ne 32 ]; then
            warn "wg-quick 配置里的 WireGuard 密钥不合法（应为 44 位 base64）。"
            return 1
        fi
    done
    [ "${addresses}" != "[]" ] || {
        warn "wg-quick 配置缺少 [Interface] Address。"
        return 1
    }
    [ -n "${endpoint}" ] || {
        warn "wg-quick 配置缺少 [Peer] Endpoint。"
        return 1
    }
    local addr_port
    addr_port="$(warp_parse_endpoint "${endpoint}")" || {
        warn "wg-quick 配置 Endpoint 不合法: ${endpoint}"
        return 1
    }
    jq -cn --arg org "${CFG_WARP_ORG}" --arg priv "${priv}" \
        --arg peer "${peer}" --arg ep "${addr_port% *}" \
        --argjson port "${addr_port#* }" --argjson addresses "${addresses}" \
        --argjson reserved "${reserved}" --argjson mtu "${mtu}" \
        --argjson keepalive "${keepalive}" --arg preshared "${preshared}" \
        '{mode: "manual", org: $org, private_key: $priv,
          peer_public_key: $peer, endpoint_address: $ep,
          endpoint_port: $port, addresses: $addresses,
          reserved: $reserved, mtu: $mtu, keepalive: $keepalive,
          preshared_key: $preshared, device_id: "", access_token: ""}' \
        > "${out}"
}

warp_import_wg_quick() {
    # $1 wg-quick 文件。成功写凭据返回 0。
    make_tmp
    local tmp_cred="${TMP_DIR}/warp-manual-$$.json"
    warp_parse_wg_quick "$1" "${tmp_cred}" || { rm -f "${tmp_cred}"; return 1; }
    warp_write_cred "${tmp_cred}" || { rm -f "${tmp_cred}"; return 1; }
    rm -f "${tmp_cred}"
    log "已导入手动 wg-quick 配置为 WARP 凭据（0600，不回显）。"
    return 0
}

prompt_warp_domains() {
    # 交互输入分流域名列表，写 CFG_WARP_DOMAINS；非法重输。
    local answer=""
    while :; do
        printf 'WARP 分流域名（逗号/空格分隔，*.example.com 通配子域、example.com 精确；如 *.openai.com,*.netflix.com）: ' >&2
        read -r answer || true
        if [ -z "$(printf '%s' "${answer}" | tr -d '[:space:],;')" ]; then
            printf '至少给一个分流域名（不启用 WARP 请选不启用/用 warp disable）。\n' >&2
            continue
        fi
        local normalized
        if normalized="$(normalize_warp_domains "${answer}" 2>&1)"; then
            CFG_WARP_DOMAINS="${normalized}"
            return 0
        fi
        printf '%s 请重输。\n' "${normalized}" >&2
    done
}

prompt_warp_org() {
    local answer=""
    while :; do
        printf 'Zero Trust 组织名（登录页 https://<组织名>.cloudflareaccess.com/warp 里的组织名）[%s]: ' \
            "${CFG_WARP_ORG:-}" >&2
        read -r answer || true
        [ -n "${answer}" ] || answer="${CFG_WARP_ORG}"
        answer="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
        answer="${answer%.cloudflareaccess.com}"
        answer="${answer#https://}"
        answer="${answer%%/*}"
        case "${answer}" in
            ''|*[!a-z0-9-]*|-*|*-)
                printf '组织名不合法（小写字母/数字/连字符），请重输。\n' >&2
                continue ;;
        esac
        CFG_WARP_ORG="${answer}"
        return 0
    done
}

warp_access_base() {
    # Zero Trust team domain：只输组织名，自动拼 <org>.cloudflareaccess.com。
    # SINGBOX_WARP_ACCESS_BASE 可覆盖（自定义 team domain / 测试 mock）。
    if [ -n "${SINGBOX_WARP_ACCESS_BASE:-}" ]; then
        printf '%s' "${SINGBOX_WARP_ACCESS_BASE%/}"
    else
        printf 'https://%s.cloudflareaccess.com' "${CFG_WARP_ORG}"
    fi
}

validate_email() {
    case "$1" in
        *@*.*) ;;
        *) return 1 ;;
    esac
    case "$1" in
        *[!A-Za-z0-9._%+-@]*|@*|*@|*@@*|.*|*.) return 1 ;;
    esac
    [ "${#1}" -le 254 ]
}

prompt_warp_email() {
    # 验证码发到哪个邮箱。回车跳过 = 注册时改走粘贴 token 等备选路径。
    local answer=""
    while :; do
        printf 'Zero Trust 登录邮箱（验证码发到此邮箱，须在组织 WARP 登录策略内；回车跳过，注册时改粘贴 token）[%s]: ' \
            "${CFG_WARP_EMAIL:-}" >&2
        read -r answer || true
        [ -n "${answer}" ] || answer="${CFG_WARP_EMAIL}"
        answer="$(printf '%s' "${answer}" | tr -d '[:space:]')"
        if [ -z "${answer}" ]; then
            CFG_WARP_EMAIL=""
            return 0
        fi
        if validate_email "${answer}"; then
            CFG_WARP_EMAIL="${answer}"
            return 0
        fi
        printf '邮箱格式不合法，请重输（或回车跳过）。\n' >&2
    done
}

warp_html_unescape() {
    printf '%s' "$1" | sed -e 's/&amp;/\&/g' -e 's/&quot;/"/g' \
        -e "s/&#39;/'/g" -e 's/&lt;/</g' -e 's/&gt;/>/g'
}

warp_html_form() {
    # $1 HTML 文件，$2 email|code。解析登录页表单（Access OTP 无公开
    # API，脚本按登录页自身表单的 action/隐藏字段回放同一流程）。
    # 输出行: ACTION=<url> / METHOD=<get|post> / FIELD=<字段名> /
    #         HIDDEN<TAB><name><TAB><value>
    # 找不到对应表单返回 1。
    local file="$1" kind="$2"
    sed -e 's#</[Ff][Oo][Rr][Mm]>#\n---SINGBOX-FORM---\n#g' "${file}" \
    | awk -v kind="${kind}" '
        BEGIN { RS = "---SINGBOX-FORM---" }
        function attr(tag, name,   re, m) {
            re = name "=\"[^\"]*\""
            if (match(tag, re)) {
                m = substr(tag, RSTART, RLENGTH)
                sub("^" name "=\"", "", m); sub("\"$", "", m)
                return m
            }
            re = name "='\''[^'\'']*'\''"
            if (match(tag, re)) {
                m = substr(tag, RSTART, RLENGTH)
                sub("^" name "='\''", "", m); sub("'\''$", "", m)
                return m
            }
            return ""
        }
        {
            chunk = $0
            low = tolower(chunk)
            if (low !~ /<form[ >]/) next
            # 拆 input 标签
            n = split(chunk, parts, /<[Ii][Nn][Pp][Uu][Tt][ >]/)
            field = ""; hidden = ""
            for (i = 2; i <= n; i++) {
                tag = parts[i]
                sub(/>.*/, "", tag)
                tlow = tolower(tag)
                type = attr(tlow, "type")
                name = attr(tag, "name")
                if (name == "") continue
                if (type == "hidden") {
                    hidden = hidden "HIDDEN\t" name "\t" attr(tag, "value") "\n"
                    continue
                }
                if (kind == "email") {
                    if (type == "email" || tolower(name) ~ /email/) field = name
                } else {
                    if (tolower(name) ~ /(code|pin|otp)/ \
                        || tlow ~ /one-time-code/) field = name
                }
            }
            if (field == "") next
            # form 标签属性
            ftag = chunk
            sub(/.*<[Ff][Oo][Rr][Mm]/, "", ftag)
            sub(/>.*/, "", ftag)
            action = attr(ftag, "action")
            method = tolower(attr(ftag, "method"))
            if (method == "") method = "get"
            print "ACTION=" action
            print "METHOD=" method
            print "FIELD=" field
            printf "%s", hidden
            found = 1
            exit
        }
        END { if (!found) exit 1 }
    '
}

warp_resolve_url() {
    # $1 基准 origin（scheme://host[:port]），$2 action（可相对/为空）
    local origin="$1" action="$2"
    case "${action}" in
        http://*|https://*) printf '%s' "${action}" ;;
        /*) printf '%s%s' "${origin}" "${action}" ;;
        '') printf '%s/warp' "${origin}" ;;
        *) printf '%s/%s' "${origin}" "${action}" ;;
    esac
}

warp_jwt_from_page() {
    # $1 HTML 文件。成功页 meta refresh / 按钮里 com.cloudflare.warp://
    # ...?token=<JWT>，提取 JWT 输出；没有返回 1。
    local raw
    raw="$(grep -o 'token=[A-Za-z0-9._%-]*' "$1" 2>/dev/null | head -n 1)"
    [ -n "${raw}" ] || return 1
    warp_extract_jwt "${raw}"
}

warp_submit_form() {
    # $1 cookie jar，$2 origin，$3 表单解析输出，$4 字段值，$5 输出页。
    # 跟随重定向，输出最终 URL。失败返回 1。
    local jar="$1" origin="$2" form="$3" value="$4" out="$5"
    local action method field line name val
    action="$(printf '%s\n' "${form}" | sed -n 's/^ACTION=//p' | head -n 1)"
    method="$(printf '%s\n' "${form}" | sed -n 's/^METHOD=//p' | head -n 1)"
    field="$(printf '%s\n' "${form}" | sed -n 's/^FIELD=//p' | head -n 1)"
    action="$(warp_html_unescape "${action}")"
    local url
    url="$(warp_resolve_url "${origin}" "${action}")"
    local args=(-sS --connect-timeout 10 --max-time 30 -L
        -b "${jar}" -c "${jar}" -o "${out}" -w '%{url_effective}')
    local data_args=()
    while IFS="$(printf '\t')" read -r _ name val; do
        [ -n "${name}" ] || continue
        data_args+=(--data-urlencode "${name}=$(warp_html_unescape "${val}")")
    done <<EOF
$(printf '%s\n' "${form}" | grep '^HIDDEN' || true)
EOF
    data_args+=(--data-urlencode "${field}=${value}")
    if [ "${method}" = "post" ]; then
        # 不用 -X POST：--data 已是 POST，且 302 后须转 GET 跟随到成功页
        curl "${args[@]}" "${data_args[@]}" "${url}" 2>/dev/null
    else
        curl "${args[@]}" -G "${data_args[@]}" "${url}" 2>/dev/null
    fi
}

warp_zt_otp_jwt() {
    # 邮箱验证码流程：组织名拼 team domain -> 打开 /warp 登录页 ->
    # 提交邮箱触发验证码 -> 提示输入验证码 -> 成功页提取 enrollment
    # JWT 输出到 stdout（提示走 stderr）。前提：组织启用 One-time PIN
    # 且邮箱在 WARP Login App 的 Allow 策略内（新组织默认 Cloudflare
    # IdP、OTP 不再自动添加；用 Google/Entra 等 IdP 的组织走不了此路，
    # 返回 2 由调用方给备选路径）。验证码 10 分钟有效、只能用一次；
    # 邮箱不在策略内时 Cloudflare 静默不发码（防枚举），页面无区别。
    local email="$1" base origin jar page page2 page3
    base="$(warp_access_base)"
    origin="${base}"
    make_tmp
    jar="${TMP_DIR}/warp-access-cookies-$$.txt"
    page="${TMP_DIR}/warp-access-page-$$.html"
    page2="${TMP_DIR}/warp-access-page2-$$.html"
    page3="${TMP_DIR}/warp-access-page3-$$.html"
    : > "${jar}"; chmod 600 "${jar}"
    log "打开 Zero Trust 登录页 ${base}/warp ..." >&2
    local effective=""
    effective="$(curl -sS --connect-timeout 10 --max-time 30 -L \
        -b "${jar}" -c "${jar}" -o "${page}" -w '%{url_effective}' \
        "${base}/warp" 2>/dev/null)" || {
        warn "打不开 ${base}/warp（组织名不对或网络不通）。"
        return 1
    }
    local jwt=""
    if jwt="$(warp_jwt_from_page "${page}")"; then
        printf '%s' "${jwt}"
        return 0
    fi
    case "${effective}" in
        "${origin}"/*|"${origin}") ;;
        *)
            warn "登录页跳转到了外部身份提供商（${effective%%/*}//${effective#*//}），组织用的是 IdP 登录（如 Google/Microsoft），邮箱验证码走不了。"
            return 2
            ;;
    esac
    if grep -qiE 'turnstile|captcha|hcaptcha' "${page}"; then
        warn "登录页带人机验证（Turnstile/captcha），脚本无法自动过。"
        return 2
    fi
    local form=""
    if ! form="$(warp_html_form "${page}" email)"; then
        if grep -qiE 'google|microsoft|entra|okta|github|saml|oidc|cloudflare.*sign|sign in with' "${page}"; then
            warn "登录页没有邮箱验证码入口，组织可能用 IdP 登录（Google/Microsoft 等）或未启用 One-time PIN。"
        else
            warn "登录页没有找到邮箱输入表单（组织可能未启用 One-time PIN，或登录页结构已变化）。"
        fi
        return 2
    fi
    log "向 ${email} 发送登录验证码..." >&2
    warp_submit_form "${jar}" "${origin}" "${form}" "${email}" "${page2}" \
        >/dev/null || {
        warn "提交邮箱失败（网络或登录页结构变化）。"
        return 1
    }
    if jwt="$(warp_jwt_from_page "${page2}")"; then
        printf '%s' "${jwt}"
        return 0
    fi
    local code_form=""
    if ! code_form="$(warp_html_form "${page2}" code)"; then
        warn "提交邮箱后没出现验证码输入表单（邮箱可能不在 WARP 登录策略内，或组织未启用 One-time PIN；不在策略内的邮箱 Cloudflare 静默不发码）。"
        return 2
    fi
    local code="" tries=0
    while [ "${tries}" -lt 3 ]; do
        printf '验证码已发送到 %s（10 分钟内有效，查收件箱/垃圾箱，发件人 noreply@notify.cloudflare.com），输入 6 位验证码: ' \
            "${email}" >&2
        read -r code || true
        code="$(printf '%s' "${code}" | tr -d '[:space:]')"
        case "${code}" in
            [0-9][0-9][0-9][0-9][0-9][0-9]) break ;;
            '')
                warn "未输入验证码，已取消邮箱验证码流程。"
                return 1 ;;
            *)
                printf '验证码应为 6 位数字，请重输。\n' >&2
                tries=$((tries + 1)) ;;
        esac
    done
    case "${code}" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) ;;
        *) warn "验证码格式不对，已取消。"; return 1 ;;
    esac
    warp_submit_form "${jar}" "${origin}" "${code_form}" "${code}" "${page3}" \
        >/dev/null || {
        warn "提交验证码失败（网络问题）。"
        return 1
    }
    if jwt="$(warp_jwt_from_page "${page3}")"; then
        printf '%s' "${jwt}"
        return 0
    fi
    # 兜底：CF_Authorization cookie 本身即 Access JWT
    local cookie_jwt
    cookie_jwt="$(awk '$6 == "CF_Authorization" {print $7}' "${jar}" \
        | tail -n 1)"
    if [ -n "${cookie_jwt}" ] && jwt="$(warp_extract_jwt "${cookie_jwt}")"; then
        printf '%s' "${jwt}"
        return 0
    fi
    warn "验证码未通过或登录未完成（验证码错误/过期/已用过，或邮箱不在 WARP 登录策略内）。可重新运行 singbox warp rebuild 再试。"
    return 1
}

warp_zt_service_token_jwt() {
    # $1 CF-Access-Client-Id，$2 CF-Access-Client-Secret。
    # 服务令牌需在 WARP Login App 策略里有 Service Auth 规则。
    local base tmp_cfg page
    base="$(warp_access_base)"
    make_tmp
    tmp_cfg="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-warpst.XXXXXX")"
    page="${TMP_DIR}/warp-access-service-$$.html"
    chmod 600 "${tmp_cfg}"
    {
        printf 'header = "CF-Access-Client-Id: %s"\n' "$1"
        printf 'header = "CF-Access-Client-Secret: %s"\n' "$2"
    } > "${tmp_cfg}"
    curl -sS --connect-timeout 10 --max-time 30 -L -K "${tmp_cfg}" \
        -o "${page}" "${base}/warp" 2>/dev/null
    local rc=$?
    rm -f "${tmp_cfg}"
    [ "${rc}" -eq 0 ] || { warn "服务令牌请求 ${base}/warp 失败。"; return 1; }
    warp_jwt_from_page "${page}" || {
        warn "服务令牌未换到 enrollment token（策略里可能没有给该服务令牌 Service Auth 规则）。"
        return 1
    }
}

prompt_warp_zt_token() {
    # 打印提取后的 JWT 到 stdout；提示走 stderr。token 约 60 秒过期，
    # 调用方应在真正注册前一刻才调本函数。
    local input="" jwt=""
    printf '请在浏览器打开 https://%s.cloudflareaccess.com/warp 登录，成功页 token 约 60 秒过期，立即粘贴 com.cloudflare.warp://...?token=... 整串或裸 JWT 后回车: ' \
        "${CFG_WARP_ORG}" >&2
    read -r input || true
    if jwt="$(warp_extract_jwt "${input}")"; then
        printf '%s' "${jwt}"
        return 0
    fi
    warn "粘贴内容里提取不到合法 JWT（应为 com.cloudflare.warp://...?token=... 或裸 JWT）。"
    return 1
}

prompt_warp_wg_quick_file() {
    # 交互粘贴 wg-quick 配置，写临时文件并输出路径。
    make_tmp
    local file="${TMP_DIR}/warp-paste-$$.conf" line
    printf '粘贴已有 wg-quick 配置（[Interface]/[Peer] 全文），粘贴完单独一行输入 END 回车:\n' >&2
    : > "${file}"
    chmod 600 "${file}"
    while IFS= read -r line; do
        [ "${line}" = "END" ] && break
        printf '%s\n' "${line}" >> "${file}"
    done
    printf '%s' "${file}"
}

warp_attempt_register() {
    # 按 CFG_WARP_MODE 尝试注册/导入；$1=1 时允许交互补问
    # （ZT token / 手动粘贴）。成功置 READY=1 返回 0；失败置
    # READY=0 返回 1（不 die，调用方决定是否阻断）。
    local interactive="${1:-0}" jwt="" wg_file=""
    case "${CFG_WARP_MODE}" in
        free)
            if warp_register free ""; then
                CFG_WARP_READY=1; return 0
            fi
            ;;
        zero-trust)
            # 主路径：组织名拼 team domain + 邮箱验证码（OTP）；
            # 备选：粘贴 enrollment token / 服务令牌 / wg-quick。
            local zt_method="${CLI_WARP_ZT_METHOD:-${WARP_ZT_METHOD:-}}"
            jwt="${WARP_ZT_TOKEN:-}"
            if [ -n "${jwt}" ]; then
                jwt="$(warp_extract_jwt "${jwt}")" || jwt=""
            fi
            if [ -z "${jwt}" ] && { [ "${zt_method}" = "service-token" ] \
                || { [ -n "${WARP_ACCESS_CLIENT_ID:-}" ] \
                     && [ -n "${WARP_ACCESS_CLIENT_SECRET:-}" ]; }; }; then
                jwt="$(warp_zt_service_token_jwt \
                    "${WARP_ACCESS_CLIENT_ID:-}" \
                    "${WARP_ACCESS_CLIENT_SECRET:-}")" || jwt=""
            fi
            if [ -z "${jwt}" ] && [ "${interactive}" -eq 1 ]; then
                if [ "${zt_method}" = "token" ]; then
                    jwt="$(prompt_warp_zt_token)" || jwt=""
                else
                    [ -n "${CLI_WARP_EMAIL:-}" ] && CFG_WARP_EMAIL="${CLI_WARP_EMAIL}"
                    [ -n "${CFG_WARP_EMAIL}" ] || prompt_warp_email
                    if [ -n "${CFG_WARP_EMAIL}" ]; then
                        jwt="$(warp_zt_otp_jwt "${CFG_WARP_EMAIL}")" || jwt=""
                    fi
                    if [ -z "${jwt}" ]; then
                        # OTP 走不通（IdP 组织/未启用 OTP/人机验证等）：备选菜单
                        local fb=""
                        while [ -z "${jwt}" ]; do
                            cat >&2 <<'EOF'
邮箱验证码流程未完成，改用备选路径:
  1) 浏览器打开组织登录页，粘贴 enrollment token（60 秒过期）
  2) 服务令牌（CF-Access-Client-Id/Secret，策略需 Service Auth 规则）
  3) 粘贴已有 wg-quick 配置（改手动模式）
  0) 放弃（WARP 标记未就绪，之后 singbox warp rebuild 重试）
EOF
                            printf '选择: ' >&2
                            read -r fb || true
                            case "${fb}" in
                                1) jwt="$(prompt_warp_zt_token)" || jwt="" ;;
                                2)
                                    local st_id="" st_secret=""
                                    printf 'CF-Access-Client-Id: ' >&2
                                    read -r st_id || true
                                    printf 'CF-Access-Client-Secret（隐藏输入）: ' >&2
                                    read -r -s st_secret || true
                                    printf '\n' >&2
                                    jwt="$(warp_zt_service_token_jwt \
                                        "${st_id}" "${st_secret}")" || jwt=""
                                    ;;
                                3)
                                    local fb_file
                                    fb_file="$(prompt_warp_wg_quick_file)"
                                    if warp_import_wg_quick "${fb_file}"; then
                                        CFG_WARP_MODE="manual"
                                        CFG_WARP_READY=1
                                        return 0
                                    fi
                                    ;;
                                0|'') break ;;
                                *) printf '输入不合法，请输入 1、2、3 或 0。\n' >&2 ;;
                            esac
                        done
                    fi
                fi
            fi
            if [ -z "${jwt}" ]; then
                warn "没有完成 Zero Trust 登录（非交互可用 WARP_ZT_TOKEN / 服务令牌环境变量，或装好后运行 singbox warp rebuild 走邮箱验证码）。"
            elif warp_register zero-trust "${jwt}"; then
                CFG_WARP_READY=1; return 0
            fi
            ;;
        manual)
            wg_file="${CLI_WARP_WG_FILE:-${WARP_WG_FILE:-}}"
            if [ -z "${wg_file}" ] && [ "${interactive}" -eq 1 ]; then
                wg_file="$(prompt_warp_wg_quick_file)"
            fi
            if [ -z "${wg_file}" ]; then
                warn "没有 wg-quick 配置来源（用 --wg-file <文件> 或 WARP_WG_FILE 指定，或交互粘贴）。"
            elif warp_import_wg_quick "${wg_file}"; then
                CFG_WARP_READY=1; return 0
            fi
            ;;
        *)
            warn "WARP 模式未定（free/zero-trust/manual），跳过注册。"
            ;;
    esac
    CFG_WARP_READY=0
    return 1
}

prompt_warp_install() {
    # 安装交互：选项式询问 WARP（默认不启用）。只收集模式/组织/邮箱/域名；
    # 验证码/token 等到真正注册前才触发（见 cmd_install）。
    local choice=""
    while :; do
        cat >&2 <<'EOF'
WARP 域名分流（可选，direct 用户访问指定域名改走 Cloudflare WARP 出口）:
  1) 不启用（默认）
  2) 免费版（自动注册，共享出口 IP，解锁不保证）
  3) Zero Trust（输组织名+邮箱，注册时收邮箱验证码）
  4) 手动粘贴已有 wg-quick 配置
EOF
        printf '选择 [1]: ' >&2
        read -r choice || true
        case "${choice}" in
            ''|1)
                CFG_WARP_ENABLED=0; CFG_WARP_MODE=""; CFG_WARP_READY=0
                log "不启用 WARP（装好后可在修改菜单开启）。"
                return 0 ;;
            2) CFG_WARP_MODE="free"; break ;;
            3) CFG_WARP_MODE="zero-trust"; prompt_warp_org; prompt_warp_email; break ;;
            4) CFG_WARP_MODE="manual"; break ;;
            *) printf '输入不合法，请输入 1、2、3 或 4。\n' >&2 ;;
        esac
    done
    CFG_WARP_ENABLED=1
    CFG_WARP_READY=0
    prompt_warp_domains
    log "将启用 WARP（$(warp_mode_display)，分流域名 ${CFG_WARP_DOMAINS}）；注册失败不阻断安装，装好后可 singbox warp rebuild 重试。"
}

warp_status_text() {
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        printf 'WARP: 未启用（singbox warp enable 开启）\n'
        return 0
    fi
    local ready_text="未就绪（singbox warp rebuild 重试）"
    if warp_active; then
        ready_text="就绪"
    elif [ "${CFG_WARP_READY}" = "1" ]; then
        ready_text="标记就绪但凭据缺失/损坏（singbox warp rebuild 重建）"
    fi
    printf 'WARP: 已启用（%s%s%s），分流域名 %s 个（%s），状态: %s\n' \
        "$(warp_mode_display)" \
        "$([ -n "${CFG_WARP_ORG}" ] && printf '，组织 %s' "${CFG_WARP_ORG}")" \
        "$([ -n "${CFG_WARP_EMAIL}" ] && printf '，邮箱 %s' "${CFG_WARP_EMAIL}")" \
        "$(warp_domain_count)" "${CFG_WARP_DOMAINS:-无}" "${ready_text}"
    if warp_cred_valid; then
        printf 'WARP 端点: %s:%s（凭据 0600，不回显）\n' \
            "$(jq -r '.endpoint_address' "${WARP_CRED_PATH}")" \
            "$(jq -r '.endpoint_port' "${WARP_CRED_PATH}")"
    fi
}

cmd_warp_status() {
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    warp_status_text
}

cmd_warp_enable() {
    # $1 模式（可空，交互选/沿用），$2 域名列表（可空）
    require_installed
    local mode="${1:-}" domains="${2:-}" interactive=0
    [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] && interactive=1
    if [ -z "${mode}" ]; then
        if [ "${interactive}" -eq 1 ]; then
            local choice=""
            while :; do
                cat <<'EOF'
启用 WARP 域名分流:
  1) 免费版（自动注册）
  2) Zero Trust（输组织名+邮箱，收邮箱验证码）
  3) 手动粘贴已有 wg-quick 配置
  0) 返回
EOF
                printf '选择: '
                read -r choice || true
                case "${choice}" in
                    1) mode="free"; break ;;
                    2) mode="zero-trust"; break ;;
                    3) mode="manual"; break ;;
                    0|'') log "已取消，未做改动。"; return 0 ;;
                    *) printf '输入不合法，请输入 1、2、3 或 0。\n' ;;
                esac
            done
        elif [ -n "${CFG_WARP_MODE}" ]; then
            mode="${CFG_WARP_MODE}"
        else
            die "用法: $0 warp enable --mode free|zero-trust|manual [--org 组织名] [--domains *.example.com,...] [--wg-file 文件] [--yes]"
        fi
    fi
    case "${mode}" in
        free|zero-trust|manual) ;;
        zt|teams) mode="zero-trust" ;;
        *) die "WARP 模式不合法: ${mode}（可选 free/zero-trust/manual）。" ;;
    esac
    local old_mode="${CFG_WARP_MODE}"
    CFG_WARP_MODE="${mode}"
    if [ "${mode}" = "zero-trust" ]; then
        [ -n "${CLI_WARP_ORG:-}" ] && CFG_WARP_ORG="${CLI_WARP_ORG}"
        if [ -z "${CFG_WARP_ORG}" ] && [ "${interactive}" -eq 1 ]; then
            prompt_warp_org
        fi
        [ -n "${CFG_WARP_ORG}" ] \
            || die "Zero Trust 需要组织名：--org <组织名>（登录页 https://<组织名>.cloudflareaccess.com/warp）。"
        [ -n "${CLI_WARP_EMAIL:-}" ] && CFG_WARP_EMAIL="${CLI_WARP_EMAIL}"
        if [ -n "${CFG_WARP_EMAIL}" ] && ! validate_email "${CFG_WARP_EMAIL}"; then
            die "邮箱不合法: ${CFG_WARP_EMAIL}"
        fi
        if [ -z "${CFG_WARP_EMAIL}" ] && [ "${interactive}" -eq 1 ] \
            && [ -z "${WARP_ZT_TOKEN:-}" ]; then
            prompt_warp_email
        fi
    fi
    if [ -n "${domains}" ]; then
        CFG_WARP_DOMAINS="$(normalize_warp_domains "${domains}")"
    elif [ -z "${CFG_WARP_DOMAINS}" ]; then
        if [ "${interactive}" -eq 1 ]; then
            prompt_warp_domains
        else
            die "启用 WARP 需要分流域名：--domains '*.example.com,example.org'。"
        fi
    fi
    [ -n "${CFG_WARP_DOMAINS}" ] \
        || die "启用 WARP 至少给一个分流域名（--domains）。"
    # 同模式已有有效凭据则复用不重注册（ZT 免再粘 token）；换模式/
    # 给了 --wg-file/凭据缺失才注册。重注册用 warp rebuild。
    local reuse=0
    if [ "${old_mode}" = "${mode}" ] && warp_cred_valid \
        && [ -z "${CLI_WARP_WG_FILE:-}" ]; then
        reuse=1
    fi
    confirm "确认启用 WARP（$(warp_mode_display)，分流域名 ${CFG_WARP_DOMAINS}$([ "${reuse}" -eq 1 ] && printf '，复用已有凭据不重注册')）？direct 用户命中域名走 WARP，中转用户不受影响。"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_WARP_ENABLED=1
    if [ "${reuse}" -eq 1 ]; then
        CFG_WARP_READY=1
    elif ! warp_attempt_register "${interactive}"; then
        warn "WARP 注册未成功，已标记未就绪：其它功能不受影响，稍后运行 singbox warp rebuild 重试（或 warp disable 关闭）。"
    fi
    finish_change
    warp_status_text
}

cmd_warp_disable() {
    require_installed
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        log "WARP 当前未启用。"
        return 0
    fi
    confirm "确认关闭 WARP 分流？（凭据保留，再次 enable 同模式可复用；卸载时凭据一并删除）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_WARP_ENABLED=0
    CFG_WARP_READY=0
    finish_change
    log "WARP 已关闭，direct 用户全部恢复本机直连。"
    warp_status_text
}

cmd_warp_set_domains() {
    require_installed
    [ "${CFG_WARP_ENABLED}" = "1" ] \
        || die "WARP 未启用，先 $0 warp enable --mode free --domains '*.example.com'。"
    local domains="${1:-}"
    if [ -z "${domains}" ]; then
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            prompt_warp_domains
            domains="${CFG_WARP_DOMAINS}"
        else
            die "用法: $0 warp set-domains '*.example.com,example.org' [--yes]"
        fi
    fi
    local normalized
    normalized="$(normalize_warp_domains "${domains}")"
    [ -n "${normalized}" ] || die "至少给一个分流域名（关闭分流用 warp disable）。"
    confirm "确认把 WARP 分流域名改为 ${normalized}？"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_WARP_DOMAINS="${normalized}"
    finish_change
    warp_status_text
}

cmd_warp_rebuild() {
    require_installed
    [ "${CFG_WARP_ENABLED}" = "1" ] \
        || die "WARP 未启用，先 $0 warp enable。"
    local interactive=0
    [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] && interactive=1
    [ -n "${CLI_WARP_ORG:-}" ] && CFG_WARP_ORG="${CLI_WARP_ORG}"
    [ -n "${CLI_WARP_EMAIL:-}" ] && CFG_WARP_EMAIL="${CLI_WARP_EMAIL}"
    # 重新注册：免费版重新生成密钥注册新账号替换旧配置；Zero Trust
    # 重新走组织名+邮箱验证码（或备选 token/服务令牌）；手动模式重新
    # 粘贴/导入 wg-quick。失败保留旧配置、不重启服务。
    confirm "确认重新注册 WARP（$(warp_mode_display)，生成新密钥注册新设备并替换旧配置；账号被回收/失效时用这个）？"
    begin_change
    trap on_exit_trap EXIT INT TERM
    local had_cred=0
    warp_cred_valid && had_cred=1
    if warp_attempt_register "${interactive}"; then
        log "WARP 重新注册成功，旧配置已替换。"
        finish_change
    elif [ "${had_cred}" -eq 1 ]; then
        # 失败保留旧凭据与旧配置，不走 finish_change、不重启服务，
        # 只落盘组织/邮箱等状态字段。
        CFG_WARP_READY=1
        warn "WARP 重新注册失败，旧配置保留并继续使用，服务未中断；稍后再试 singbox warp rebuild。"
        write_env_file
        CHANGE_BACKUP=""
    else
        warn "WARP 重新注册失败，仍为未就绪；其它功能不受影响，稍后重试 singbox warp rebuild。"
        finish_change
    fi
    warp_status_text
}

cmd_warp() {
    # $1 子命令 enable|disable|set-domains|status|rebuild，$2 可选参数
    local sub="${1:-status}" arg="${2:-}"
    case "${sub}" in
        enable) cmd_warp_enable "${CLI_WARP_MODE:-}" "${CLI_WARP_DOMAINS:-${arg}}" ;;
        disable) cmd_warp_disable ;;
        set-domains) cmd_warp_set_domains "${arg:-${CLI_WARP_DOMAINS:-}}" ;;
        status) cmd_warp_status ;;
        rebuild|re-register) cmd_warp_rebuild ;;
        *) die "用法: $0 warp enable|disable|set-domains|status|rebuild|re-register（见 $0 --help）" ;;
    esac
}

menu_warp() {
    while :; do
        printf '\n'
        warp_status_text
        cat <<'EOF'
  1) 启用免费版
  2) 启用 Zero Trust
  3) 手动粘贴 wg-quick 配置启用
  4) 改分流域名
  5) 重新注册（新密钥注册新设备，失败保留旧配置）
  6) 关闭 WARP
  0) 返回
EOF
        local choice=""
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1) CLI_WARP_MODE=""; cmd_warp_enable free "" ;;
            2) CLI_WARP_MODE=""; cmd_warp_enable zero-trust "" ;;
            3) CLI_WARP_MODE=""; CLI_WARP_WG_FILE=""; cmd_warp_enable manual "" ;;
            4) cmd_warp_set_domains "" ;;
            5) cmd_warp_rebuild ;;
            6) cmd_warp_disable ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
        read_env_file
    done
}

cert_groups() {
    # 每行: 组名|域名逗号列表|证书路径|私钥路径
    # 伪装证书供伪装站 + AnyTLS/Hy2 TLS；CDN 证书供 CDN 回源。
    # 分开主域名时两张（互不出现在对方 SAN），同主域名一张含两者。
    if separate_camo_cert; then
        printf 'camo|%s|%s|%s\n' "${CFG_CAMO_DOMAIN}" "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}"
        printf 'cdn|%s|%s|%s\n' "${CFG_CDN_DOMAIN}" "${CERT_PATH}" "${KEY_PATH}"
    else
        local all=""
        feature_enabled camo && all="${CFG_CAMO_DOMAIN}"
        if feature_enabled cdn; then
            all="${all:+${all},}${CFG_CDN_DOMAIN}"
        fi
        [ -n "${all}" ] && printf 'main|%s|%s|%s\n' "${all}" "${CERT_PATH}" "${KEY_PATH}"
    fi
}

cert_domains() {
    cert_groups | cut -d'|' -f2 | tr ',' '\n'
}

# ---------- 下载 sing-box / acme.sh / 脚本自身 ----------

parse_release_asset() {
    awk -v want="$1" '
        function field_value(line) {
            sub(/^[^:]*: *"/, "", line); sub(/".*$/, "", line); return line
        }
        /"name": *"/ { in_asset = (field_value($0) == want); next }
        in_asset && /"digest": *"/ {
            digest = field_value($0); sub(/^sha256:/, "", digest)
        }
        in_asset && /"browser_download_url": *"/ { url = field_value($0) }
        END {
            if (url != "" && digest != "") { print url " " digest; exit 0 }
            exit 1
        }
    '
}

download_singbox() {
    # 官方源下载，GitHub API asset digest (sha256) 校验；默认追最新版。
    local arch="$1" dest="$2"
    local api_json tag version asset parsed url digest tarball extract_dir found actual
    DL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-dl.XXXXXX")"
    api_json="${DL_TMP}/release.json"
    log "查询 sing-box 最新版..."
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
        -H 'Accept: application/vnd.github+json' \
        -o "${api_json}" "${GITHUB_API_LATEST}" \
        || die "访问 GitHub API 失败，检查网络后重试。"
    tag="$(jq -r '.tag_name // empty' "${api_json}")"
    [ -n "${tag}" ] || die "解析 GitHub API 响应失败：找不到 tag_name。"
    version="${tag#v}"
    asset="sing-box-${version}-linux-${arch}.tar.gz"
    parsed="$(parse_release_asset "${asset}" < "${api_json}")" \
        || die "最新版 ${tag} 里找不到 ${asset} 或其 sha256 digest，已停止（不安装未经校验的二进制）。"
    url="${parsed%% *}"; digest="${parsed##* }"
    case "${digest}" in *[!0-9a-f]*|'') die "GitHub API 返回的 digest 格式异常，已停止。" ;; esac
    [ "${#digest}" -eq 64 ] || die "GitHub API 返回的 digest 长度异常，已停止。"
    tarball="${DL_TMP}/${asset}"
    log "下载 sing-box ${tag} (${arch})..."
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 600 \
        -o "${tarball}" "${url}" || die "下载失败: ${url}，检查网络后重试。"
    actual="$(sha256sum "${tarball}" | awk '{print $1}')"
    [ "${actual}" = "${digest}" ] \
        || die "sha256 校验不通过（期望 ${digest}，实际 ${actual}），已停止，未安装任何文件。"
    extract_dir="${DL_TMP}/extract"
    mkdir -p "${extract_dir}"
    tar -xzf "${tarball}" -C "${extract_dir}" || die "解压 ${asset} 失败，已停止。"
    found="$(find "${extract_dir}" -maxdepth 2 -type f -name sing-box | head -n 1)"
    [ -n "${found}" ] || die "压缩包里找不到 sing-box 二进制，已停止。"
    chmod +x "${found}"
    "${found}" version >/dev/null 2>&1 || die "下载的 sing-box 二进制无法运行，已停止。"
    DOWNLOADED_VERSION="$("${found}" version | head -n 1 | awk '{print $3}')"
    [ -n "${DOWNLOADED_VERSION}" ] || DOWNLOADED_VERSION="${version}"
    mkdir -p "$(dirname "${dest}")"
    cp "${found}" "${dest}"
    chmod +x "${dest}"
    rm -rf "${DL_TMP}"; DL_TMP=""
}

download_acme() {
    local dest_dir="$1" tarball
    DL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-acme.XXXXXX")"
    tarball="${DL_TMP}/acme.tar.gz"
    log "下载 acme.sh ${ACME_VERSION}..."
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 \
        -o "${tarball}" "${ACME_TARBALL_URL}" || die "下载 acme.sh 失败，检查网络后重试。"
    mkdir -p "${dest_dir}"
    tar -xzf "${tarball}" -C "${dest_dir}" || die "解压 acme.sh 失败，已停止。"
    [ -f "${dest_dir}/acme.sh-${ACME_VERSION}/acme.sh" ] \
        || die "acme.sh 压缩包结构异常，已停止。"
    [ -f "${dest_dir}/acme.sh-${ACME_VERSION}/dnsapi/dns_cf.sh" ] \
        || die "acme.sh 缺少 dns_cf 插件，已停止。"
    rm -rf "${DL_TMP}"; DL_TMP=""
}

script_version_of() {
    sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$1" | head -n 1
}

download_script_update() {
    # $1: 输出路径。来源默认目标仓库 raw 地址，可用 SINGBOX_LITE_UPDATE_URL 覆盖；
    # SINGBOX_LITE_UPDATE_SHA256 给了就强制校验。
    local dest="$1" url
    url="$(script_update_url)"
    log "下载脚本更新: ${url}" >&2
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 120 \
        -o "${dest}" "${url}" \
        || die "下载脚本更新失败，检查网络后重试（仓库 ${REPO_URL}）。"
    if [ -n "${SINGBOX_LITE_UPDATE_SHA256:-}" ]; then
        local actual
        actual="$(sha256sum "${dest}" | awk '{print $1}')"
        [ "${actual}" = "${SINGBOX_LITE_UPDATE_SHA256}" ] \
            || die "脚本更新 sha256 校验不通过，已停止，未替换旧脚本。"
    fi
    bash -n "${dest}" || die "下载的脚本语法校验失败，已停止，未替换旧脚本。"
    local new_version
    new_version="$(script_version_of "${dest}")"
    [ -n "${new_version}" ] \
        || die "下载的脚本缺少 SCRIPT_VERSION 标记，已停止，未替换旧脚本。"
    printf '%s' "${new_version}"
}

# ---------- 配置生成 ----------

users_json_for() {
    # $1 协议, $2 凭据字段, $3 是否带 flow。只含绑定该协议的出站。
    local proto="$1" field="$2" with_flow="${3:-0}"
    local out="" sep="" name value
    for name in $(bound_outbounds_for "${proto}"); do
        value="$(cred_field "${name}" "${field}")"
        [ -n "${value}" ] \
            || die "出站 ${name} 绑定了 ${proto} 但缺少凭据，请先修复或重新绑定。"
        if [ "${field}" = "uuid" ] || [ "${field}" = "cdn_uuid" ]; then
            out="${out}${sep}
        { \"name\": \"$(json_escape "${name}")\", \"uuid\": \"$(json_escape "${value}")\"$([ "${with_flow}" = "1" ] && printf ', \"flow\": \"xtls-rprx-vision\"') }"
        else
            out="${out}${sep}
        { \"name\": \"$(json_escape "${name}")\", \"password\": \"$(json_escape "${value}")\" }"
        fi
        sep=","
    done
    printf '%s' "${out}"
}

write_singbox_config() {
    local obfs_block=""
    if feature_enabled hy2 && [ "${CFG_HY2_OBFS}" = "1" ] \
        && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
        obfs_block="\"obfs\": { \"type\": \"salamander\", \"password\": \"$(json_escape "${CFG_HY2_OBFS_PASSWORD}")\" },"
    fi
    # 路由顺序：私网拦截 -> SS2022 来源限制 -> 中转 auth_user ->
    # WARP 域名（仅 direct）-> direct -> 拒绝。中转用户命中 WARP
    # 域名仍走中转（其规则在前、且 WARP 规则只认 auth_user=direct）。
    local relay_block="" route_rules="" name f sep=""
    for name in $(all_outbound_names); do
        if [ "${name}" != "direct" ] && [ -n "$(outbound_bindings "${name}")" ]; then
            route_rules="${route_rules}${sep}
      { \"auth_user\": [\"$(json_escape "${name}")\"], \"outbound\": \"$(json_escape "${name}")\" }"
            sep=","
        fi
        if [ "${name}" != "direct" ]; then
            f="${OUTBOUNDS_DIR}/${name}.json"
            [ -f "${f}" ] || die "缺少出站文件 ${f}，无法生成配置。"
            relay_block="${relay_block},
    $(cat "${f}")"
        fi
    done
    local ss_allow_rule=""
    if feature_enabled ss2022 && [ -n "${CFG_SS_ALLOW_IP}" ]; then
        local cidr="${CFG_SS_ALLOW_IP}"
        validate_ipv6 "${cidr}" && cidr="${cidr}/128" || cidr="${cidr}/32"
        ss_allow_rule="
      { \"inbound\": [\"ss2022-in\"], \"source_ip_cidr\": [\"${cidr}\"], \"invert\": true, \"action\": \"reject\" },"
    fi
    local endpoints_block=""
    if warp_active; then
        endpoints_block=",
  \"endpoints\": [
    $(warp_endpoint_json)
  ]"
        route_rules="${route_rules}${sep}
      $(warp_route_rule_json)"
        sep=","
    elif [ "${CFG_WARP_ENABLED}" = "1" ]; then
        warn "WARP 已启用但未就绪（凭据缺失或注册未成功），本次配置不含 WARP 分流，direct 全部直连。运行 singbox warp rebuild 重试。"
    fi
    if [ -n "$(outbound_bindings direct)" ]; then
        route_rules="${route_rules}${sep}
      { \"auth_user\": [\"direct\"], \"outbound\": \"direct\" }"
        sep=","
    fi

    local inbounds="" isep=""
    if feature_enabled reality; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"vless\",
      \"tag\": \"vless-reality-in\",
      \"listen\": \"127.0.0.1\",
      \"listen_port\": ${INTERNAL_REALITY_PORT},
      \"users\": [$(users_json_for reality uuid 1)
      ],
      \"tls\": {
        \"enabled\": true,
        \"server_name\": \"$(json_escape "${CFG_REALITY_TARGET}")\",
        \"reality\": {
          \"enabled\": true,
          \"handshake\": { \"server\": \"$(json_escape "${CFG_REALITY_TARGET}")\", \"server_port\": 443 },
          \"private_key\": \"$(json_escape "${CFG_REALITY_PRIVATE_KEY}")\",
          \"short_id\": [\"$(json_escape "${CFG_REALITY_SHORT_ID}")\"]
        }
      }
    }"
        isep=","
    fi
    if feature_enabled anytls; then
        # AnyTLS 独立端口对外直连（不经 nginx），TLS 用伪装域名+证书。
        inbounds="${inbounds}${isep}
    {
      \"type\": \"anytls\",
      \"tag\": \"anytls-in\",
      \"listen\": \"::\",
      \"listen_port\": ${CFG_ANYTLS_PORT},
      \"users\": [$(users_json_for anytls anytls_password)
      ],
      \"tls\": {
        \"enabled\": true,
        \"server_name\": \"$(json_escape "${CFG_CAMO_DOMAIN}")\",
        \"certificate_path\": \"$(json_escape "$(camo_cert_path)")\",
        \"key_path\": \"$(json_escape "$(camo_key_path)")\"
      }
    }"
        isep=","
    fi
    if feature_enabled hy2; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"hysteria2\",
      \"tag\": \"hysteria2-in\",
      \"listen\": \"::\",
      \"listen_port\": ${CFG_PORT},
      ${obfs_block}
      \"users\": [$(users_json_for hy2 hy2_password)
      ],
      \"masquerade\": \"http://127.0.0.1:${INTERNAL_HTTP_PORT}\",
      \"tls\": {
        \"enabled\": true,
        \"server_name\": \"$(json_escape "${CFG_CAMO_DOMAIN}")\",
        \"certificate_path\": \"$(json_escape "$(camo_cert_path)")\",
        \"key_path\": \"$(json_escape "$(camo_key_path)")\"
      }
    }"
        isep=","
    fi
    if feature_enabled cdn; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"vless\",
      \"tag\": \"vless-cdn-in\",
      \"listen\": \"127.0.0.1\",
      \"listen_port\": ${INTERNAL_CDN_WS_PORT},
      \"users\": [$(users_json_for cdn cdn_uuid)
      ],
      \"transport\": {
        \"type\": \"ws\",
        \"path\": \"$(json_escape "${CFG_CDN_PATH}")\"
      }
    }"
        isep=","
    fi
    if feature_enabled ss2022; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"shadowsocks\",
      \"tag\": \"ss2022-in\",
      \"listen\": \"::\",
      \"listen_port\": ${CFG_SS_PORT},
      \"method\": \"2022-blake3-aes-128-gcm\",
      \"password\": \"$(json_escape "${CFG_SS_SERVER_PSK}")\",
      \"users\": [$(users_json_for ss2022 ss_user_psk)
      ]
    }"
        isep=","
    fi

    cat > "$1" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [${inbounds}
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }${relay_block}
  ]${endpoints_block},
  "route": {
    "rules": [
      { "ip_cidr": ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
                    "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24",
                    "192.0.2.0/24", "192.168.0.0/16", "198.51.100.0/24",
                    "198.18.0.0/15", "203.0.113.0/24", "224.0.0.0/4",
                    "240.0.0.0/4", "::1/128", "64:ff9b::/96", "100::/64",
                    "2001:db8::/32", "fc00::/7", "fe80::/10", "ff00::/8"],
        "action": "reject" },${ss_allow_rule}${route_rules},
      { "action": "reject" }
    ],
    "final": "direct"
  }
}
EOF
}

nginx_stream_module_line() {
    if [ -f /etc/nginx/modules-enabled/50-mod-stream.conf ]; then
        printf 'include /etc/nginx/modules-enabled/50-mod-stream.conf;'
    elif [ -f /usr/lib/nginx/modules/ngx_stream_module.so ]; then
        printf 'load_module /usr/lib/nginx/modules/ngx_stream_module.so;'
    else
        return 1
    fi
}

write_nginx_config() {
    local module_line
    module_line="$(nginx_stream_module_line)" \
        || die "找不到 nginx stream 模块（libnginx-mod-stream 未安装或路径异常），已停止。"
    local map_lines="" default_backend
    if needs_cf_cert; then
        default_backend="127.0.0.1:${INTERNAL_HTTPS_PORT}"
    elif feature_enabled reality; then
        default_backend="127.0.0.1:${INTERNAL_REALITY_PORT}"
    else
        default_backend="127.0.0.1:${INTERNAL_HTTPS_PORT}"
    fi
    if feature_enabled reality; then
        map_lines="${map_lines}
        ${CFG_REALITY_TARGET}  127.0.0.1:${INTERNAL_REALITY_PORT};"
    fi
    if feature_enabled camo; then
        map_lines="${map_lines}
        ${CFG_CAMO_DOMAIN}  127.0.0.1:${INTERNAL_HTTPS_PORT};"
    fi
    if feature_enabled cdn; then
        map_lines="${map_lines}
        ${CFG_CDN_DOMAIN}  127.0.0.1:${INTERNAL_HTTPS_PORT};"
    fi

    local http_block=""
    if needs_cf_cert; then
        local cdn_location=""
        if feature_enabled cdn; then
            cdn_location="
        location = ${CFG_CDN_PATH} {
            proxy_pass http://127.0.0.1:${INTERNAL_CDN_WS_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \"upgrade\";
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_read_timeout 1h;
            proxy_send_timeout 1h;
        }"
        fi
        local security_headers="
        add_header X-Content-Type-Options \"nosniff\" always;
        add_header X-Frame-Options \"SAMEORIGIN\" always;
        add_header Referrer-Policy \"same-origin\" always;
        add_header Permissions-Policy \"camera=(), microphone=(), geolocation=()\" always;
        add_header X-Robots-Tag \"noindex, nofollow\" always;
        add_header Strict-Transport-Security \"max-age=31536000\" always;"
        local servers=""
        if separate_camo_cert; then
            # 分主域名：伪装站与 CDN 各一张证书，SNI 选 server block。
            servers="
    server {
        listen 127.0.0.1:${INTERNAL_HTTPS_PORT} ssl default_server;
        server_name ${CFG_CAMO_DOMAIN};
        ssl_certificate ${CAMO_CERT_PATH};
        ssl_certificate_key ${CAMO_KEY_PATH};
        ssl_protocols TLSv1.2 TLSv1.3;
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;${security_headers}
        location / { try_files \$uri \$uri/ =404; }
    }"
            if feature_enabled cdn; then
                servers="${servers}
    server {
        listen 127.0.0.1:${INTERNAL_HTTPS_PORT} ssl;
        server_name ${CFG_CDN_DOMAIN};
        ssl_certificate ${CERT_PATH};
        ssl_certificate_key ${KEY_PATH};
        ssl_protocols TLSv1.2 TLSv1.3;
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;${security_headers}
        location / { try_files \$uri \$uri/ =404; }${cdn_location}
    }"
            fi
        else
            local server_names="_"
            [ -n "${CFG_CAMO_DOMAIN}" ] && server_names="${CFG_CAMO_DOMAIN} ${server_names}"
            [ -n "${CFG_CDN_DOMAIN}" ] && server_names="${CFG_CDN_DOMAIN} ${server_names}"
            local root_location
            if feature_enabled camo || feature_enabled cdn; then
                root_location="
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;
        location / { try_files \$uri \$uri/ =404; }"
            else
                # 无伪装站：默认 SNI 返回普通 404。
                root_location="
        location / { return 404; }"
            fi
            servers="
    server {
        listen 127.0.0.1:${INTERNAL_HTTPS_PORT} ssl default_server;
        server_name ${server_names};
        ssl_certificate ${CERT_PATH};
        ssl_certificate_key ${KEY_PATH};
        ssl_protocols TLSv1.2 TLSv1.3;${security_headers}${root_location}${cdn_location}
    }"
        fi
        if feature_enabled hy2; then
            # Hy2 masquerade 目标：内部 HTTP 伪装站（只绑 127.0.0.1）。
            servers="${servers}
    server {
        listen 127.0.0.1:${INTERNAL_HTTP_PORT};
        server_name _;
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;${security_headers}
        location / { try_files \$uri \$uri/ =404; }
    }"
        fi
        local redirect_block=""
        if feature_enabled camo; then
            redirect_block="
    server {
        listen ${HTTP_PORT};
        listen [::]:${HTTP_PORT};
        server_name _;
        return 301 https://${CFG_CAMO_DOMAIN}\$request_uri;
    }"
        fi
        http_block="
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    server_tokens off;
    access_log ${LOG_DIR}/nginx-access.log;
    client_body_temp_path ${CACHE_DIR}/client_body;
    proxy_temp_path ${CACHE_DIR}/proxy;
    fastcgi_temp_path ${CACHE_DIR}/fastcgi;
    uwsgi_temp_path ${CACHE_DIR}/uwsgi;
    scgi_temp_path ${CACHE_DIR}/scgi;
    sendfile on;
${servers}${redirect_block}
}"
    fi

    # CDN 回源端口独立监听（Origin Rule 把回源端口改到这里）；
    # 与主端口相同则共用，不重复 listen。
    local cdn_listen=""
    if feature_enabled cdn && [ "${CFG_CDN_ORIGIN_PORT}" != "${CFG_PORT}" ]; then
        cdn_listen="
        listen ${CFG_CDN_ORIGIN_PORT};
        listen [::]:${CFG_CDN_ORIGIN_PORT};"
    fi
    cat > "$1" <<EOF
# singbox-lite 专用 nginx 实例，由 install.sh 生成，勿手改（重装会覆盖）。
${module_line}
user www-data;
worker_processes auto;
pid ${PREFIX}/run/singbox-lite-nginx.pid;
error_log ${LOG_DIR}/nginx-error.log warn;

events {
    worker_connections 1024;
}

stream {
    map \$ssl_preread_server_name \$singbox_lite_backend {${map_lines}
        default             ${default_backend};
    }
    server {
        listen ${CFG_PORT};
        listen [::]:${CFG_PORT};${cdn_listen}
        ssl_preread on;
        proxy_pass \$singbox_lite_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
    }
}
${http_block}
EOF
}

# 伪装站身份：公司名与品牌色新安装时随机抽取并存入状态，
# repair/修改/更新沿用已存值，避免多台机器同一伪装指纹。
CAMO_COMPANIES=(
    "Northpeak Technologies" "Blueharbor Systems" "Clearpath Networks"
    "Ironwood Labs" "Silverpine Technologies" "Brightfield Systems"
    "Copperline Networks" "Everline Technologies" "Falconridge Systems"
    "Granitepeak Labs" "Harborlight Technologies" "Indigoworks Systems"
    "Larkspur Technologies" "Meadowbrook Systems" "Northfield Networks"
    "Oceanview Technologies" "Pinecrest Systems" "Quartzline Labs"
    "Riverstone Technologies" "Summitfield Systems" "Timberline Networks"
    "Umbraline Labs" "Valleyforge Technologies" "Westbrook Systems"
    "Yellowpine Labs" "Zenithline Technologies" "Amberfield Systems"
    "Beaconhill Networks" "Cedarline Systems" "Driftwood Labs"
    "Elmridge Technologies" "Frostline Systems" "Goldenhour Networks"
    "Highmeadow Technologies" "Ivoryline Labs" "Jetline Networks"
    "Kestrel Technologies" "Longbridge Systems" "Maplecrest Labs"
    "Novaline Technologies"
)
CAMO_THEMES=(blue teal indigo slate steel)

random_index() {
    # $1: 上界（不含）。/dev/urandom 取 2 字节取模，偏差可忽略。
    local n
    n="$(od -An -tu2 -N2 /dev/urandom | tr -d ' \n')"
    [ -n "${n}" ] || n="${RANDOM}"
    printf '%s' "$((n % $1))"
}

random_camo_company() {
    printf '%s' "${CAMO_COMPANIES[$(random_index "${#CAMO_COMPANIES[@]}")]}"
}

random_camo_theme() {
    printf '%s' "${CAMO_THEMES[$(random_index "${#CAMO_THEMES[@]}")]}"
}

random_range() {
    # $1..$2 闭区间随机整数
    printf '%s' "$(($1 + $(random_index "$(($2 - $1 + 1))")))"
}

random_camo_news_days() {
    # 5 条公告距今天数：首条 1-6 天，之后每条间隔 4-10 天，逗号分隔
    local d out
    d="$(random_range 1 6)"; out="${d}"
    for _ in 2 3 4 5; do
        d="$((d + $(random_range 4 10)))"; out="${out},${d}"
    done
    printf '%s' "${out}"
}

ensure_camo_identity() {
    # 已存身份/指标沿用不重抽；存量安装无此字段时在此抽取，
    # 随后的 write_env_file 会把新值持久化。
    [ -n "${CFG_CAMO_COMPANY:-}" ] || CFG_CAMO_COMPANY="$(random_camo_company)"
    case " ${CAMO_THEMES[*]} " in
        *" ${CFG_CAMO_THEME:-} "*) ;;
        *) CFG_CAMO_THEME="$(random_camo_theme)" ;;
    esac
    # 公告日期间隔与指标同样随机，避免多台机器同一套数字指纹；
    # 字段缺失或不合法（手改坏了）时重抽。
    if ! printf '%s' "${CFG_CAMO_NEWS_DAYS:-}" \
            | grep -qE '^[0-9]+(,[0-9]+){4}$'; then
        CFG_CAMO_NEWS_DAYS="$(random_camo_news_days)"
    fi
    if ! printf '%s' "${CFG_CAMO_UPTIME:-}" | grep -qE '^99\.[0-9]{2}$'; then
        CFG_CAMO_UPTIME="$(printf '99.%02d' "$(random_range 80 99)")"
    fi
    case "${CFG_CAMO_EMPLOYEES:-}" in
        ''|*[!0-9]*) CFG_CAMO_EMPLOYEES="$(( $(random_range 8 50) * 100 ))" ;;
    esac
    case "${CFG_CAMO_OFFICES:-}" in
        ''|*[!0-9]*) CFG_CAMO_OFFICES="$(random_range 3 12)" ;;
    esac
    if ! printf '%s' "${CFG_CAMO_EXT:-}" | grep -qE '^[0-9]{4}$'; then
        CFG_CAMO_EXT="$(random_range 1000 9999)"
    fi
}

camo_company_prefix() {
    # 伪装公司名首词小写作子域名前缀（如 Harborlight Technologies
    # -> harborlight），与伪装站公司名同步。只清洗不抽取：调用方先
    # ensure_camo_identity 确定公司（存量 set-domain 提示不擅自抽新公司）。
    local first="${CFG_CAMO_COMPANY%% *}"
    first="$(printf '%s' "${first}" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-')"
    while [ "${first#-}" != "${first}" ]; do first="${first#-}"; done
    while [ "${first%-}" != "${first}" ]; do first="${first%-}"; done
    if [ -z "${first}" ] || ! validate_prefix "${first}"; then
        first="www"
    fi
    printf '%s' "${first}"
}

camo_prefix_sync_hint() {
    # set-domain camo 时提示可与伪装公司名同步（不强制）。公司名
    # 未存（存量旧状态）时不提示、不抽取，避免擅自换伪装身份。
    [ -n "${CFG_CAMO_COMPANY:-}" ] || return 0
    log "提示: 伪装站公司 ${CFG_CAMO_COMPANY}，与公司名同步的前缀为 $(camo_company_prefix)（可不采用，不影响公司名）。"
}

# 无 JS 兜底日期：生成时按当天减 N 天写进 span，JS 打开时再覆盖为最新。
# GNU date（Debian/Ubuntu）-d "-N days"；LC_TIME=C 保证英文月份。
camo_rel_date_long() { LC_TIME=C date -d "-$1 days" '+%b %-d, %Y'; }
camo_rel_date_iso()  { date -d "-$1 days" '+%Y-%m-%d'; }

format_thousands() {
    # 2400 -> 2,400；小于 1000 原样
    if [ "$1" -ge 1000 ]; then
        printf '%s,%03d' "$(($1 / 1000))" "$(($1 % 1000))"
    else
        printf '%s' "$1"
    fi
}

html_escape() {
    local v="$1"
    v="${v//&/&amp;}"; v="${v//</&lt;}"; v="${v//>/&gt;}"
    v="${v//\"/&quot;}"; v="${v//\'/&#39;}"
    printf '%s' "${v}"
}

write_camo_site() {
    # $1: WEB_ROOT。公司内部门户多页（英文）；登录框纯前端演示，
    # 不收集、不传输任何输入（无表单提交、无网络请求）。
    # 全部自包含：内联 SVG 插画/图标 + CSS 图形，无外部资源。
    local root="$1"
    # 页脚邮箱只用绑定的主域名，不带伪装站子域名前缀（带前缀太假）
    local mail_domain="${CFG_CAMO_ZONE:-}"
    if [ -z "${mail_domain}" ] && [ -n "${CFG_CAMO_DOMAIN:-}" ]; then
        mail_domain="${CFG_CAMO_DOMAIN#*.}"
    fi
    [ -n "${mail_domain}" ] || mail_domain="example.internal"
    ensure_camo_identity
    local company company_short
    company="$(html_escape "${CFG_CAMO_COMPANY}")"
    company_short="$(html_escape "${CFG_CAMO_COMPANY%% *}")"
    local news1 news2 news3 news4 news5
    IFS=, read -r news1 news2 news3 news4 news5 <<< "${CFG_CAMO_NEWS_DAYS}"
    local date1 date2 date3 date4 date5 iso1 iso2 iso3 iso4 iso5
    date1="$(camo_rel_date_long "${news1}")"; iso1="$(camo_rel_date_iso "${news1}")"
    date2="$(camo_rel_date_long "${news2}")"; iso2="$(camo_rel_date_iso "${news2}")"
    date3="$(camo_rel_date_long "${news3}")"; iso3="$(camo_rel_date_iso "${news3}")"
    date4="$(camo_rel_date_long "${news4}")"; iso4="$(camo_rel_date_iso "${news4}")"
    date5="$(camo_rel_date_long "${news5}")"; iso5="$(camo_rel_date_iso "${news5}")"
    local employees_fmt year_now
    employees_fmt="$(format_thousands "${CFG_CAMO_EMPLOYEES}")"
    year_now="$(date '+%Y')"
    # 品牌色五套克制配色：brand / brand-dark / tint / hero 起色 / 页面底色
    local brand brand_dark tint hero_from bg_from
    case "${CFG_CAMO_THEME}" in
        teal)   brand="#0f766e"; brand_dark="#0b5a54"; tint="#e0f2f1"; hero_from="#083f3a"; bg_from="#e0efed" ;;
        indigo) brand="#4338ca"; brand_dark="#312e81"; tint="#e6e6fa"; hero_from="#23205e"; bg_from="#e6e7f5" ;;
        slate)  brand="#475569"; brand_dark="#334155"; tint="#e8edf2"; hero_from="#1e293b"; bg_from="#e6eaef" ;;
        steel)  brand="#0369a1"; brand_dark="#075985"; tint="#e0f2fe"; hero_from="#0c3a54"; bg_from="#e0edf5" ;;
        *)      brand="#14539e"; brand_dark="#0d3f78"; tint="#e8f0f9"; hero_from="#0b2f5e"; bg_from="#e3ecf6" ;;
    esac
    mkdir -p "${root}/assets"
    printf ':root{--ink:#1c2733;--muted:#5b6b7a;--brand:%s;--brand-dark:%s;--tint:%s;--hero-from:%s;--bg-from:%s;--line:#d9e2ec;--radius:10px;--gap:16px;--pad:20px;--fs:14px;--fs-sm:12.5px;--fs-h:16px}\n' \
        "${brand}" "${brand_dark}" "${tint}" "${hero_from}" "${bg_from}" \
        > "${root}/assets/style.css"
    cat >> "${root}/assets/style.css" <<'EOF'
*{box-sizing:border-box}
body{margin:0;font-family:"Segoe UI",system-ui,-apple-system,"Helvetica Neue",Arial,sans-serif;color:var(--ink);font-size:var(--fs);min-height:100vh;background:linear-gradient(160deg,var(--bg-from),#eef2f6 45%,var(--bg-from))}
header{position:relative;background:rgba(255,255,255,.95);border-bottom:1px solid var(--line)}
.nav{max-width:1080px;margin:0 auto;padding:10px 20px;display:flex;gap:24px;align-items:center;flex-wrap:wrap}
.logo{display:flex;align-items:center;gap:10px;font-weight:700;font-size:17px;color:var(--brand)}
.logo svg{width:32px;height:32px;flex:none}
.logo small{display:block;font-weight:500;font-size:10px;color:var(--muted);letter-spacing:1.6px;text-transform:uppercase}
.nav a{color:var(--ink);text-decoration:none;font-size:var(--fs)}
.nav a:hover{color:var(--brand)}
.nav .spacer{flex:1}
.nav .pill{font-size:var(--fs-sm);color:#0b6e4f;background:#e2f4ec;border:1px solid #b7e2cf;border-radius:999px;padding:4px 11px;display:inline-flex;gap:6px;align-items:center}
.dot{width:8px;height:8px;border-radius:50%;background:#17a673;flex:none}
.wrap{position:relative;max-width:1080px;margin:24px auto;padding:0 20px}
/* unified icon system: 24x24 viewBox, stroke 2, fixed display sizes */
.ic{width:40px;height:40px;border-radius:var(--radius);display:inline-flex;align-items:center;justify-content:center;color:var(--brand);background:var(--tint);flex:none}
.ic svg{width:20px;height:20px;flex:none;display:block}
.ic-sm{width:32px;height:32px}
.ic-sm svg{width:16px;height:16px}
.hero{overflow:hidden;border-radius:var(--radius);color:#fff;margin-bottom:var(--gap);background:linear-gradient(115deg,var(--hero-from),var(--brand))}
.hero-in{display:grid;grid-template-columns:1.2fr .8fr;gap:var(--gap);align-items:center;padding:24px 28px}
.hero h1{margin:0 0 8px;font-size:26px;line-height:1.25}
.hero p{margin:0;color:rgba(255,255,255,.85);line-height:1.6;font-size:var(--fs);max-width:500px}
.hero .tag{display:inline-block;font-size:11px;letter-spacing:2px;text-transform:uppercase;color:rgba(255,255,255,.85);border:1px solid rgba(255,255,255,.45);border-radius:999px;padding:3px 10px;margin-bottom:12px}
.hero-art{width:100%;max-width:300px;height:auto;display:block;margin:0 auto}
@media(max-width:760px){.hero-in{grid-template-columns:1fr;padding:20px}.hero h1{font-size:22px}.hero-art{max-width:220px}}
.grid{display:grid;grid-template-columns:340px 1fr;gap:var(--gap);align-items:stretch}
@media(max-width:760px){.grid{grid-template-columns:1fr}}
.card{background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:var(--pad);height:100%}
.card h2{margin:0 0 14px;font-size:var(--fs-h);display:flex;align-items:center;gap:10px}
label{display:block;font-size:13px;color:var(--muted);margin:12px 0 5px}
input{width:100%;padding:10px;border:1px solid var(--line);border-radius:6px;font-size:15px;background:#fbfdff}
input:focus{outline:2px solid color-mix(in srgb,var(--brand) 35%,transparent);border-color:var(--brand)}
button{width:100%;margin-top:16px;padding:11px;border:0;border-radius:6px;background:var(--brand);color:#fff;font-size:15px;cursor:pointer}
button:hover{background:var(--brand-dark)}
.err{display:none;margin-top:12px;padding:9px 12px;background:#fdf0f0;border:1px solid #f0c9c9;border-radius:6px;color:#9c2b2b;font-size:13px}
ul{margin:0;padding-left:18px;line-height:2}
a{color:var(--brand);text-decoration:none}a:hover{text-decoration:underline}
.meta{color:var(--muted);font-size:13px}
footer{position:relative;max-width:1080px;margin:10px auto 32px;padding:0 20px;color:var(--muted);font-size:13px;line-height:1.9}
table{width:100%;border-collapse:collapse;font-size:var(--fs)}
td,th{border-bottom:1px solid var(--line);padding:9px 6px;text-align:left;vertical-align:top}
.stats{display:grid;grid-template-columns:repeat(4,1fr);gap:var(--gap);margin:var(--gap) 0}
@media(max-width:760px){.stats{grid-template-columns:repeat(2,1fr)}}
.stat{background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:16px;height:100%}
.stat .num{font-size:24px;font-weight:700;color:var(--brand-dark);line-height:1.15}
.stat .num span{font-size:14px;color:var(--muted)}
.stat .lbl{font-size:var(--fs-sm);color:var(--muted);margin-top:5px;display:flex;gap:6px;align-items:center}
.stat .lbl svg{width:16px;height:16px;color:var(--brand);flex:none;display:block}
.sysgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:var(--gap)}
@media(max-width:760px){.sysgrid{grid-template-columns:repeat(2,1fr)}}
@media(max-width:430px){.sysgrid{grid-template-columns:1fr}}
.sys{display:block;border:1px solid var(--line);border-radius:var(--radius);padding:16px;background:#fff;color:var(--ink);height:100%}
.sys:hover{border-color:var(--brand);text-decoration:none}
.sys .ic{margin-bottom:10px}
.sys b{display:block;font-size:15px;margin-bottom:3px}
.sys span{font-size:var(--fs-sm);color:var(--muted);line-height:1.5;display:block}
.badge{display:inline-block;font-size:11px;font-weight:600;letter-spacing:.4px;border-radius:999px;padding:2px 9px;vertical-align:1px;margin-right:7px;background:var(--tint);color:var(--brand-dark)}
.news{list-style:none;padding:0;line-height:1.55}
.news li{padding:10px 0;border-bottom:1px solid var(--line)}
.news li:last-child{border-bottom:0}
.news .meta{display:block;margin-top:3px}
.statusbar{position:relative;max-width:1080px;margin:20px auto 0;padding:0 20px}
.statusbar-in{display:flex;flex-wrap:wrap;gap:8px 24px;align-items:center;background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:12px 16px;font-size:13px;color:var(--muted)}
.statusbar b{color:var(--ink);font-weight:600}
.statusbar .item{display:inline-flex;gap:7px;align-items:center}
.pagehead{display:flex;gap:14px;align-items:center;margin-bottom:var(--gap)}
.pagehead h1{margin:0;font-size:22px}
.pagehead p{margin:4px 0 0;color:var(--muted);font-size:var(--fs)}
.helplist{list-style:none;padding:0;line-height:1.6}
.helplist li{display:flex;gap:12px;padding:12px 0;border-bottom:1px solid var(--line);align-items:flex-start}
.helplist li:last-child{border-bottom:0}
.notfound{text-align:center;padding:20px 10px}
.notfound svg{width:min(260px,75vw);height:auto}
.notfound .code{font-size:48px;font-weight:800;letter-spacing:2px;color:var(--brand-dark);line-height:1.1}
EOF
    cat > "${root}/assets/app.js" <<'EOF'
// Internal portal sign-in: client-side only, nothing is sent anywhere.
document.addEventListener('DOMContentLoaded', function () {
  var form = document.getElementById('login-form');
  if (form) {
    form.addEventListener('submit', function (ev) {
      ev.preventDefault();
      var pw = document.getElementById('password');
      var err = document.getElementById('login-error');
      if (pw) pw.value = '';
      if (err) err.style.display = 'block';
    });
  }
  var months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  document.querySelectorAll('.rel-date').forEach(function (el) {
    var d = new Date(); d.setDate(d.getDate() - parseInt(el.getAttribute('data-days') || '0', 10));
    if (el.getAttribute('data-fmt') === 'iso') {
      el.textContent = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
    } else {
      el.textContent = months[d.getMonth()] + ' ' + d.getDate() + ', ' + d.getFullYear();
    }
  });
  var y = document.getElementById('year');
  if (y) y.textContent = new Date().getFullYear();
});
EOF
    cat > "${root}/favicon.svg" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="${brand}"/><path d="M12 45 L32 15 L52 45 L41 45 L32 29 L23 45 Z" fill="#fff"/><circle cx="32" cy="49" r="3.4" fill="#fff"/></svg>
EOF
    # 缓存标记用资产内容哈希前 8 位：内容变标记自动变（防旧缓存），
    # 每台机器因主题不同标记也不同，且不暴露脚本版本号。
    local asset_ver
    asset_ver="$(cat "${root}/assets/style.css" "${root}/assets/app.js" \
        "${root}/favicon.svg" | sha256sum | cut -c1-8)"
    local head="<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<meta name=\"robots\" content=\"noindex, nofollow\">
<link rel=\"icon\" href=\"/favicon.svg?v=${asset_ver}\" type=\"image/svg+xml\">
<link rel=\"stylesheet\" href=\"/assets/style.css?v=${asset_ver}\">"
    # SVG 图标库（内联 sprite，各页共用；无外部资源）
    local sprite="<svg width=\"0\" height=\"0\" style=\"position:absolute\" aria-hidden=\"true\"><defs>
<symbol id=\"i-logo\" viewBox=\"0 0 64 64\"><rect width=\"64\" height=\"64\" rx=\"14\" fill=\"${brand}\"/><path d=\"M12 45 L32 15 L52 45 L41 45 L32 29 L23 45 Z\" fill=\"#fff\"/><circle cx=\"32\" cy=\"49\" r=\"3.4\" fill=\"#fff\"/></symbol>
<symbol id=\"i-bell\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9\"/><path d=\"M13.7 21a2 2 0 0 1-3.4 0\"/></symbol>
<symbol id=\"i-grid\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"3\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/></symbol>
<symbol id=\"i-mail\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><rect x=\"2\" y=\"4\" width=\"20\" height=\"16\" rx=\"2\"/><path d=\"m22 7-10 6L2 7\"/></symbol>
<symbol id=\"i-clock\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 7v5l3 2\"/></symbol>
<symbol id=\"i-receipt\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M4 2v20l2-1 2 1 2-1 2 1 2-1 2 1 2-1 2 1V2l-2 1-2-1-2 1-2-1-2 1-2-1-2 1z\"/><path d=\"M8 7h8M8 11h8M8 15h5\"/></symbol>
<symbol id=\"i-kanban\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"3\" width=\"5\" height=\"18\" rx=\"1\"/><rect x=\"10\" y=\"3\" width=\"5\" height=\"12\" rx=\"1\"/><rect x=\"17\" y=\"3\" width=\"5\" height=\"15\" rx=\"1\" transform=\"translate(-1 0)\"/></symbol>
<symbol id=\"i-folder\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z\"/></symbol>
<symbol id=\"i-shield\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M12 2 4 5v6c0 5 3.4 9.4 8 11 4.6-1.6 8-6 8-11V5z\"/><path d=\"m9 12 2 2 4-4\"/></symbol>
<symbol id=\"i-key\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"8\" cy=\"15\" r=\"4.5\"/><path d=\"m11.2 11.8 8.3-8.3M17 6l3 3M14 9l2.5 2.5\"/></symbol>
<symbol id=\"i-user\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"8\" r=\"4\"/><path d=\"M4 21c0-4 3.6-6.5 8-6.5s8 2.5 8 6.5\"/></symbol>
<symbol id=\"i-users\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"9\" cy=\"8\" r=\"3.5\"/><path d=\"M2.5 20c0-3.4 2.9-5.5 6.5-5.5s6.5 2.1 6.5 5.5\"/><path d=\"M16 5.2a3.5 3.5 0 0 1 0 5.9M18.5 14.9c1.8.8 3 2.4 3 5.1\"/></symbol>
<symbol id=\"i-globe\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M3 12h18M12 3c2.7 2.6 4 5.7 4 9s-1.3 6.4-4 9c-2.7-2.6-4-5.7-4-9s1.3-6.4 4-9z\"/></symbol>
<symbol id=\"i-server\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"4\" width=\"18\" height=\"7\" rx=\"2\"/><rect x=\"3\" y=\"13\" width=\"18\" height=\"7\" rx=\"2\"/><path d=\"M7 7.5h.01M7 16.5h.01\"/></symbol>
<symbol id=\"i-building\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><path d=\"M4 21V5a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v16\"/><path d=\"M16 9h3a1 1 0 0 1 1 1v11\"/><path d=\"M2 21h20M8 7h2M8 11h2M8 15h2M12 7h0M12 11h0\"/></symbol>
<symbol id=\"i-help\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M9.5 9.3A2.6 2.6 0 1 1 12 12.5V14\"/><path d=\"M12 17.5h.01\"/></symbol>
<symbol id=\"i-wifi\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><path d=\"M2.5 9a15 15 0 0 1 19 0M5.5 12.5a10.5 10.5 0 0 1 13 0M8.6 16a6 6 0 0 1 6.8 0\"/><path d=\"M12 19.5h.01\"/></symbol>
<symbol id=\"i-check\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M4 12.5 9.5 18 20 6.5\"/></symbol>
</defs></svg>"
    local nav="<header><div class=\"nav\"><span class=\"logo\"><svg aria-hidden=\"true\"><use href=\"#i-logo\"/></svg><span>${company}<small>Employee Portal</small></span></span>
<a href=\"/\">Home</a><a href=\"/notice.html\">Announcements</a><a href=\"/systems.html\">Systems</a><a href=\"/help.html\">Help Center</a><span class=\"spacer\"></span><span class=\"pill\"><span class=\"dot\"></span>All systems normal</span></div></header>"
    local foot="<div class=\"statusbar\"><div class=\"statusbar-in\">
<span class=\"item\"><span class=\"dot\"></span><b>Service status</b></span>
<span class=\"item\">OA Workspace: Operational</span>
<span class=\"item\">Webmail: Operational</span>
<span class=\"item\">VPN Gateway: Operational</span>
<span class=\"item\">Campus Wi-Fi: Operational</span>
</div></div>
<footer>${company} &middot; Information Technology Department &middot; Internal system &mdash; authorized access only<br>
Service desk: weekdays 9:00&ndash;18:00 &middot; ext. ${CFG_CAMO_EXT} &middot; <a href=\"mailto:it-helpdesk@${mail_domain}\">it-helpdesk@${mail_domain}</a><br>
&copy; <span id=\"year\">${year_now}</span> ${company}. All rights reserved.</footer>
<script src=\"/assets/app.js?v=${asset_ver}\"></script>"
    cat > "${root}/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>Employee Sign In - ${company} Portal</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap">
<section class="hero"><div class="hero-in">
<div>
<span class="tag">${company_short} Internal</span>
<h1>One portal for every<br>company system</h1>
<p>Approvals, email, attendance, expenses and documents &mdash; sign in once with your company account and reach everything from here, on campus or on the road.</p>
</div>
<svg class="hero-art" viewBox="0 0 420 260" role="img" aria-label="Global network illustration">
<circle cx="210" cy="130" r="86" fill="none" stroke="rgba(255,255,255,.55)" stroke-width="1.6"/>
<ellipse cx="210" cy="130" rx="86" ry="34" fill="none" stroke="rgba(255,255,255,.35)" stroke-width="1.3"/>
<ellipse cx="210" cy="130" rx="34" ry="86" fill="none" stroke="rgba(255,255,255,.35)" stroke-width="1.3"/>
<path d="M124 130h172" stroke="rgba(255,255,255,.3)" stroke-width="1.1"/>
<path d="M60 196 Q210 60 360 178" fill="none" stroke="rgba(255,255,255,.75)" stroke-width="2" stroke-dasharray="5 7" stroke-linecap="round"/>
<g fill="#fff"><circle cx="60" cy="196" r="4.5"/><circle cx="360" cy="178" r="4.5"/><circle cx="210" cy="44" r="4"/></g>
</svg>
</div></section>
<div class="grid">
<section class="card">
<h2><span class="ic ic-sm"><svg><use href="#i-key"/></svg></span>Employee Sign In</h2>
<p class="meta">Sign in with your company account. New joiners: see the account setup guide in the Help Center before your first sign-in.</p>
<form id="login-form" autocomplete="off">
<label for="username">Employee ID / Username</label>
<input id="username" name="username" type="text" autocomplete="username" placeholder="e.g. jsmith">
<label for="password">Password</label>
<input id="password" name="password" type="password" autocomplete="current-password" placeholder="Enter your password">
<button type="submit">Sign In</button>
<div class="err" id="login-error">Incorrect username or password. Please check and try again. Five failed attempts will lock your account for 15 minutes.</div>
</form>
<p class="meta">Forgot your password? Contact the service desk to reset it, or see the <a href="/help.html">Help Center</a>.</p>
</section>
<section class="card">
<h2><span class="ic ic-sm"><svg><use href="#i-bell"/></svg></span>Announcements</h2>
<ul class="news">
<li><span class="badge">IT</span><a href="/notice.html">Office network upgrade and maintenance window</a><span class="meta">IT Department &middot; <span class="rel-date" data-days="${news1}">${date1}</span></span></li>
<li><span class="badge">HR</span><a href="/notice.html">Updated onboarding account provisioning process</a><span class="meta">Human Resources &middot; <span class="rel-date" data-days="${news2}">${date2}</span></span></li>
<li><span class="badge">Finance</span><a href="/notice.html">Travel expense submission policy (current edition)</a><span class="meta">Finance &middot; <span class="rel-date" data-days="${news3}">${date3}</span></span></li>
<li><span class="badge">Admin</span><a href="/notice.html">Meeting room booking system user guide</a><span class="meta">Administration &middot; <span class="rel-date" data-days="${news4}">${date4}</span></span></li>
<li><span class="badge">Security</span><a href="/notice.html">Security reminder: watch out for phishing email</a><span class="meta">IT Department &middot; <span class="rel-date" data-days="${news5}">${date5}</span></span></li>
</ul>
</section>
</div>
<div class="stats">
<div class="stat"><div class="num">${CFG_CAMO_UPTIME}<span>%</span></div><div class="lbl"><svg><use href="#i-server"/></svg>Core systems uptime (90 days)</div></div>
<div class="stat"><div class="num">${employees_fmt}<span>+</span></div><div class="lbl"><svg><use href="#i-users"/></svg>Employees on the portal</div></div>
<div class="stat"><div class="num">${CFG_CAMO_OFFICES}</div><div class="lbl"><svg><use href="#i-building"/></svg>Offices connected worldwide</div></div>
<div class="stat"><div class="num">24<span>/7</span></div><div class="lbl"><svg><use href="#i-shield"/></svg>Security monitoring coverage</div></div>
</div>
<section class="card">
<h2><span class="ic ic-sm"><svg><use href="#i-grid"/></svg></span>Quick Links</h2>
<div class="sysgrid">
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-grid"/></svg></span><b>OA Workspace</b><span>Approvals, documents and workflows</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-mail"/></svg></span><b>Webmail</b><span>Company email in your browser</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-clock"/></svg></span><b>Attendance</b><span>Clock-in, leave and overtime</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-receipt"/></svg></span><b>Expenses</b><span>Travel and daily expense claims</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-kanban"/></svg></span><b>Project Management</b><span>Tasks, boards and milestones</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-folder"/></svg></span><b>Document Center</b><span>Policies, templates and guides</span></a>
</div>
</section>
</div>
${foot}
</body>
</html>
EOF
    cat > "${root}/notice.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>Announcements - ${company} Portal</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap"><section class="card">
<div class="pagehead"><span class="ic"><svg><use href="#i-bell"/></svg></span><div><h1>Announcements</h1><p>Company notices from IT, HR, Finance and Administration.</p></div></div>
<table>
<tr><th>Title</th><th>Department</th><th>Date</th></tr>
<tr><td><span class="badge">IT</span>Office network upgrade and maintenance window</td><td>IT Department</td><td><span class="rel-date" data-days="${news1}" data-fmt="iso">${iso1}</span></td></tr>
<tr><td><span class="badge">HR</span>Updated onboarding account provisioning process</td><td>Human Resources</td><td><span class="rel-date" data-days="${news2}" data-fmt="iso">${iso2}</span></td></tr>
<tr><td><span class="badge">Finance</span>Travel expense submission policy (current edition)</td><td>Finance</td><td><span class="rel-date" data-days="${news3}" data-fmt="iso">${iso3}</span></td></tr>
<tr><td><span class="badge">Admin</span>Meeting room booking system user guide</td><td>Administration</td><td><span class="rel-date" data-days="${news4}" data-fmt="iso">${iso4}</span></td></tr>
<tr><td><span class="badge">Security</span>Security reminder: watch out for phishing email</td><td>IT Department</td><td><span class="rel-date" data-days="${news5}" data-fmt="iso">${iso5}</span></td></tr>
</table>
<p style="line-height:1.9">To improve office network stability, the IT Department will upgrade the core switching equipment in the coming days. Wired and wireless connectivity on campus may drop briefly during the maintenance window, so please save your work in advance and avoid scheduling important online meetings then. If you run into network problems, contact the service desk at ext. ${CFG_CAMO_EXT}.</p>
</section></div>
${foot}
</body>
</html>
EOF
    cat > "${root}/systems.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>Systems - ${company} Portal</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap"><section class="card">
<div class="pagehead"><span class="ic"><svg><use href="#i-grid"/></svg></span><div><h1>Company Systems</h1><p>Every internal system, one sign-in. All entries require your company account.</p></div></div>
<div class="sysgrid">
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-grid"/></svg></span><b>OA Workspace</b><span>Approvals, documents, workflows<br>Owner: IT Department</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-mail"/></svg></span><b>Webmail</b><span>Company email<br>Owner: IT Department</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-clock"/></svg></span><b>Attendance</b><span>Clock-in, leave, overtime<br>Owner: Human Resources</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-receipt"/></svg></span><b>Expenses</b><span>Travel and daily expense claims<br>Owner: Finance</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-kanban"/></svg></span><b>Project Management</b><span>Tasks and milestones<br>Owner: Engineering Operations</span></a>
<a class="sys" href="/systems.html"><span class="ic"><svg><use href="#i-folder"/></svg></span><b>Document Center</b><span>Policies and templates<br>Owner: Administration</span></a>
</div>
<p class="meta" style="margin-top:16px">All systems above require sign-in. For access requests, contact the owning department.</p>
</section></div>
${foot}
</body>
</html>
EOF
    cat > "${root}/help.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>Help Center - ${company} Portal</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap"><section class="card">
<div class="pagehead"><span class="ic"><svg><use href="#i-help"/></svg></span><div><h1>Help Center</h1><p>Account, access and network questions &mdash; start here before calling the service desk.</p></div></div>
<ul class="helplist">
<li><span class="ic"><svg><use href="#i-user"/></svg></span><div><b>Account setup</b><br>New joiner accounts are provisioned by Human Resources; the initial password is sent by SMS.</div></li>
<li><span class="ic"><svg><use href="#i-key"/></svg></span><div><b>Forgot your password</b><br>Bring your employee badge to the IT service desk, or call ext. ${CFG_CAMO_EXT} for identity verification and reset.</div></li>
<li><span class="ic"><svg><use href="#i-shield"/></svg></span><div><b>Account lockout</b><br>Five incorrect password attempts lock the account for 15 minutes. Please do not keep retrying while locked.</div></li>
<li><span class="ic"><svg><use href="#i-check"/></svg></span><div><b>Access requests</b><br>System access is granted after line-manager approval; submit the request in the OA Workspace.</div></li>
<li><span class="ic"><svg><use href="#i-wifi"/></svg></span><div><b>Network issues</b><br>Restart your computer and check the cable connection first. If the problem persists, take a screenshot of the error and contact the service desk.</div></li>
</ul>
</section></div>
${foot}
</body>
</html>
EOF
    cat > "${root}/404.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>Page Not Found - ${company} Portal</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap"><section class="card"><div class="notfound">
<svg viewBox="0 0 340 190" role="img" aria-label="Lost satellite illustration">
<defs><linearGradient id="ng1" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${brand}"/><stop offset="1" stop-color="${brand_dark}"/></linearGradient></defs>
<circle cx="170" cy="150" r="58" fill="none" stroke="${tint}" stroke-width="2"/>
<ellipse cx="170" cy="150" rx="58" ry="20" fill="none" stroke="${tint}" stroke-width="2"/>
<path d="M40 60 Q170 -30 300 60" fill="none" stroke="${brand}" stroke-width="2.4" stroke-dasharray="6 7" stroke-linecap="round"/>
<g transform="rotate(-18 170 52)"><rect x="152" y="38" width="36" height="28" rx="6" fill="${brand}"/><rect x="106" y="44" width="38" height="16" rx="3" fill="${tint}"/><rect x="196" y="44" width="38" height="16" rx="3" fill="${tint}"/><path d="M114 44v16M124 44v16M134 44v16M204 44v16M214 44v16M224 44v16" stroke="rgba(255,255,255,.7)" stroke-width="1.6"/><circle cx="170" cy="52" r="5" fill="#fff"/></g>
<g fill="${brand}"><circle cx="52" cy="120" r="3"/><circle cx="292" cy="112" r="3.4"/><circle cx="262" cy="34" r="2.6"/><circle cx="76" cy="30" r="2.6"/></g>
<g fill="${brand_dark}"><path d="M96 92l2.4 5.6L104 100l-5.6 2.4L96 108l-2.4-5.6L88 100l5.6-2.4z"/><path d="M248 140l2 4.6 4.6 2-4.6 2-2 4.6-2-4.6-4.6-2 4.6-2z"/></g>
</svg>
<div class="code">404</div>
<h2 style="justify-content:center">Page Not Found</h2>
<p>The page you requested may have been retired or the address may be incorrect.<br>Please return to the <a href="/">home page</a> and try again.</p>
</div></section></div>
${foot}
</body>
</html>
EOF
    cat > "${root}/robots.txt" <<'EOF'
User-agent: *
Disallow: /
EOF
    chmod -R a+rX "${root}"
}
write_units() {
    mkdir -p "${UNIT_DIR}"
    cat > "${UNIT_DIR}/singbox-lite.service" <<EOF
[Unit]
Description=singbox-lite sing-box
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
AmbientCapabilities=CAP_NET_BIND_SERVICE
ExecStart=${BIN_PATH} run -c ${CONFIG_PATH}
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200

[Install]
WantedBy=multi-user.target
EOF
    cat > "${UNIT_DIR}/singbox-lite-nginx.service" <<EOF
[Unit]
Description=singbox-lite nginx (SNI stream + camouflage site)
After=network-online.target singbox-lite.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=forking
PIDFile=${PREFIX}/run/singbox-lite-nginx.pid
ExecStartPre=/usr/sbin/nginx -t -c ${NGINX_CONF} -q
ExecStart=/usr/sbin/nginx -c ${NGINX_CONF}
ExecReload=/usr/sbin/nginx -c ${NGINX_CONF} -s reload
ExecStop=/usr/sbin/nginx -c ${NGINX_CONF} -s quit
Restart=on-failure
RestartSec=3s
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200

[Install]
WantedBy=multi-user.target
EOF
    cat > "${UNIT_DIR}/singbox-lite-ddns.service" <<EOF
[Unit]
Description=singbox-lite DDNS update (Cloudflare A/AAAA records)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OPT_DIR}/install.sh ddns
EOF
    cat > "${UNIT_DIR}/singbox-lite-ddns.timer" <<EOF
[Unit]
Description=singbox-lite DDNS timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
RandomizedDelaySec=30s

[Install]
WantedBy=timers.target
EOF
    cat > "${UNIT_DIR}/singbox-lite-renew.service" <<EOF
[Unit]
Description=singbox-lite certificate renewal (acme.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OPT_DIR}/install.sh renew-cert
EOF
    cat > "${UNIT_DIR}/singbox-lite-renew.timer" <<EOF
[Unit]
Description=singbox-lite certificate renewal timer

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    mkdir -p "$(dirname "${LOGROTATE_PATH}")"
    cat > "${LOGROTATE_PATH}" <<EOF
${LOG_DIR}/*.log {
    weekly
    rotate 4
    maxsize 20M
    compress
    missingok
    notifempty
    copytruncate
}
EOF
}

# ---------- 节点输出 ----------

normalize_node_name_prefix() {
    # 去首尾空格与连字符/下划线，避免生成 TEST--Reality 双连字符；
    # 内部非法字符原样保留，由调用方校验报错。空输入（清空）返回空。
    local prefix="$1"
    prefix="$(printf '%s' "${prefix}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    while :; do
        case "${prefix}" in
            [-_]*) prefix="${prefix#?}" ;;
            *[-_]) prefix="${prefix%?}" ;;
            *) break ;;
        esac
    done
    printf '%s' "${prefix}"
}

hostname_prefix() {
    # 国家/公司查不到时的回退前缀：主机名清洗为合法前缀
    local h
    h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
    h="$(printf '%s' "${h}" | tr -c 'A-Za-z0-9_-' '-' | cut -c1-32)"
    normalize_node_name_prefix "${h}"
}

org_first_word() {
    # $1 org 字符串（ipinfo 形如 "AS209604 ZENIX VERI ..."，
    # ipapi 形如 "ZENIX VERI ..."）-> 公司名首词清洗结果：
    # 去掉开头的 AS 号，取首词，只留字母数字、转大写、截断 12 位。
    # 首词为空 / 纯数字 / 过短（<2 位）时输出空，调用方回退 AS 号。
    local org="$1" word=""
    org="$(printf '%s' "${org}" | sed -E 's/^[[:space:]]*[Aa][Ss][0-9]+[[:space:]]+//')"
    word="$(printf '%s' "${org}" | awk '{print $1}')"
    word="$(printf '%s' "${word}" | tr -cd 'A-Za-z0-9' | tr 'a-z' 'A-Z' | cut -c1-12)"
    if [ "${#word}" -lt 2 ] || printf '%s' "${word}" | grep -Eq '^[0-9]+$'; then
        return 0
    fi
    printf '%s' "${word}"
}

auto_node_name_prefix() {
    # 自动生成节点名前缀「国家代码-公司名首词」（如 SG-ZENIX），多台
    # VPS 导入同一客户端时可区分。公司首词查不到/不合法时回退
    # 「国家-ASN」（如 SG-AS209604）。用本机公网 IP 查常规 IP 信息
    # 服务（ipapi.co / ipinfo.io），短超时、失败不阻断：都查不到
    # 回退主机名。
    local ip="" json="" country="" asn="" org="" company=""
    ip="${CFG_PUBLIC_IPV4:-}"
    [ -n "${ip}" ] || ip="$(detect_public_ipv4 2>/dev/null || true)"
    if [ -z "${ip}" ]; then
        ip="${CFG_PUBLIC_IPV6:-}"
        [ -n "${ip}" ] || ip="$(detect_public_ipv6 2>/dev/null || true)"
    fi
    if [ -n "${ip}" ]; then
        json="$(curl -fsS --connect-timeout 3 --max-time 6 \
            "https://ipapi.co/${ip}/json/" 2>/dev/null || true)"
        if [ -n "${json}" ]; then
            country="$(printf '%s' "${json}" \
                | jq -r '.country_code // empty' 2>/dev/null || true)"
            asn="$(printf '%s' "${json}" \
                | jq -r '.asn // empty' 2>/dev/null || true)"
            org="$(printf '%s' "${json}" \
                | jq -r '.org // empty' 2>/dev/null || true)"
            company="$(org_first_word "${org}")"
        fi
        if ! printf '%s' "${country}" | grep -Eq '^[A-Za-z]{2}$' \
            || [ -z "${company}" ]; then
            json="$(curl -fsS --connect-timeout 3 --max-time 6 \
                "https://ipinfo.io/${ip}/json" 2>/dev/null || true)"
            if [ -n "${json}" ]; then
                local c2 a2 o2
                c2="$(printf '%s' "${json}" \
                    | jq -r '.country // empty' 2>/dev/null || true)"
                a2="$(printf '%s' "${json}" \
                    | jq -r '.org // empty' 2>/dev/null || true)"
                o2="$(org_first_word "${a2}")"
                printf '%s' "${c2}" | grep -Eq '^[A-Za-z]{2}$' && country="${c2}"
                printf '%s' "${a2}" | grep -Eiq 'AS[0-9]+' && asn="${a2}"
                [ -n "${o2}" ] && company="${o2}"
            fi
        fi
    fi
    country="$(printf '%s' "${country}" | tr 'a-z' 'A-Z')"
    asn="$(printf '%s' "${asn}" | grep -Eio 'AS[0-9]+' | head -n 1 \
        | tr 'a-z' 'A-Z' || true)"
    local prefix="" tag="${company:-${asn}}"
    if printf '%s' "${country}" | grep -Eq '^[A-Z]{2}$' && [ -n "${tag}" ]; then
        prefix="${country}-${tag}"
    elif printf '%s' "${country}" | grep -Eq '^[A-Z]{2}$'; then
        prefix="${country}"
    elif [ -n "${tag}" ]; then
        prefix="${tag}"
    fi
    if [ -z "${prefix}" ]; then
        prefix="$(hostname_prefix)"
        [ -n "${prefix}" ] && warn "国家/公司查询失败，节点名前缀回退为本机主机名 ${prefix}，可在修改菜单改名。"
    fi
    normalize_node_name_prefix "${prefix}"
}

prompt_custom_node_name_prefix() {
    # 自定义前缀输入（安装/修改菜单选项 2）：规范化后输出到 stdout，
    # 提示走 stderr；不合法重输，回车视为未输入请重输（无前缀走选项 3）。
    local answer=""
    while :; do
        printf '自定义节点名前缀（如 HK-01）: ' >&2
        read -r answer || true
        answer="$(normalize_node_name_prefix "${answer}")"
        case "${answer}" in
            '') printf '未输入，请重输（无前缀请返回选 3）。\n' >&2 ;;
            *[!A-Za-z0-9_-]*)
                printf '节点名前缀不合法: %s（字母/数字/连字符/下划线），请重输。\n' \
                    "${answer}" >&2 ;;
            *) printf '%s' "${answer}"; return 0 ;;
        esac
    done
}

prompt_node_name_prefix_install() {
    # 安装时节点名前缀选项式询问：1 自动生成（显示探测结果）/
    # 2 自定义 / 3 无前缀，回车默认 1。结果写入 CFG_NODE_NAME_PREFIX。
    local suggested choice=""
    suggested="$(auto_node_name_prefix)"
    while :; do
        printf '节点名前缀:\n'
        printf '  1) 自动生成（%s）\n' "${suggested:-无}"
        printf '  2) 自定义\n'
        printf '  3) 无前缀\n'
        printf '选择 [1]: '
        read -r choice || true
        case "${choice}" in
            ''|1) CFG_NODE_NAME_PREFIX="${suggested}"; break ;;
            2) CFG_NODE_NAME_PREFIX="$(prompt_custom_node_name_prefix)"; break ;;
            3) CFG_NODE_NAME_PREFIX=""; break ;;
            *) printf '输入不合法，请选 1/2/3。\n' ;;
        esac
    done
    CFG_NODE_NAME_PREFIX_SET=1
}

menu_set_node_name_prefix() {
    # 修改菜单改节点名前缀选项式：1 自动生成 / 2 自定义 / 3 无前缀 /
    # 0 返回。选号后走 cmd_set_node_name_prefix（确认与落盘同命令行）。
    local choice="" custom=""
    while :; do
        printf '改节点名前缀（当前 %s）:\n' "${CFG_NODE_NAME_PREFIX:-无}"
        printf '  1) 自动生成（国家-公司名首词）\n'
        printf '  2) 自定义\n'
        printf '  3) 无前缀\n'
        printf '  0) 返回\n'
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1) cmd_set_node_name_prefix auto; return 0 ;;
            2) custom="$(prompt_custom_node_name_prefix)"
               cmd_set_node_name_prefix "${custom}"; return 0 ;;
            3) cmd_set_node_name_prefix none; return 0 ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请选 1/2/3/0。\n' ;;
        esac
    done
}

node_name() {
    # $1 协议显示名, $2 出站名, $3 后缀（v4/v6/空）
    local prefix=""
    local normalized
    normalized="$(normalize_node_name_prefix "${CFG_NODE_NAME_PREFIX}")"
    [ -n "${normalized}" ] && prefix="${normalized}-"
    if [ -n "$3" ]; then
        printf '%s%s-%s-%s' "${prefix}" "$1" "$2" "$3"
    else
        printf '%s%s-%s' "${prefix}" "$1" "$2"
    fi
}

print_client_info() {
    # $1: links（默认，只链接）| yaml（只 Clash YAML）|
    #     outbound（只中转 JSON）| all（全部，存 nodes.txt 用）
    local mode="${1:-links}"
    case "${mode}" in
        links|yaml|outbound|all) ;;
        *) die "未知显示模式: ${mode}（可选 links/yaml/outbound/all）。" ;;
    esac
    local links="" yaml="" group_names=""
    local name proto addr suffix display
    # 直连协议：地址用本机 v4/v6，SNI/Host 仍为域名。
    for proto in reality anytls hy2 ss2022; do
        feature_enabled "${proto}" || continue
        case "${proto}" in
            reality) display="Reality" ;;
            anytls) display="AnyTLS" ;;
            hy2) display="Hy2" ;;
            ss2022) display="SS2022" ;;
        esac
        for name in $(bound_outbounds_for "${proto}"); do
            local variants=""
            [ -n "${CFG_PUBLIC_IPV4}" ] && variants="${variants} v4:${CFG_PUBLIC_IPV4}"
            [ -n "${CFG_PUBLIC_IPV6}" ] && variants="${variants} v6:${CFG_PUBLIC_IPV6}"
            [ -n "${variants}" ] || variants=" v4:YOUR_SERVER_IP"
            local variant
            for variant in ${variants}; do
                suffix="${variant%%:*}"; addr="${variant#*:}"
                local link_addr="${addr}" yaml_addr="${addr}"
                if [ "${suffix}" = "v6" ]; then link_addr="[${addr}]"; fi
                local nname
                nname="$(node_name "${display}" "${name}" "${suffix}")"
                case "${proto}" in
                    reality)
                        local uuid
                        uuid="$(cred_field "${name}" uuid)"
                        links="${links}
vless://${uuid}@${link_addr}:${CFG_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${CFG_REALITY_TARGET}&fp=chrome&pbk=${CFG_REALITY_PUBLIC_KEY}&sid=${CFG_REALITY_SHORT_ID}&type=tcp&headerType=none#${nname}"
                        yaml="${yaml}
  - name: ${nname}
    type: vless
    server: ${yaml_addr}
    port: ${CFG_PORT}
    uuid: ${uuid}
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: ${CFG_REALITY_TARGET}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${CFG_REALITY_PUBLIC_KEY}
      short-id: ${CFG_REALITY_SHORT_ID}"
                        ;;
                    anytls)
                        local pw
                        pw="$(cred_field "${name}" anytls_password)"
                        links="${links}
anytls://$(url_encode "${pw}")@${link_addr}:${CFG_ANYTLS_PORT}/?sni=${CFG_CAMO_DOMAIN}&fp=chrome#${nname}"
                        yaml="${yaml}
  - name: ${nname}
    type: anytls
    server: ${yaml_addr}
    port: ${CFG_ANYTLS_PORT}
    password: \"${pw}\"
    sni: ${CFG_CAMO_DOMAIN}
    client-fingerprint: chrome
    udp: true"
                        ;;
                    hy2)
                        local hpw
                        hpw="$(cred_field "${name}" hy2_password)"
                        if [ "${CFG_HY2_OBFS}" = "1" ] && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
                            links="${links}
hysteria2://$(url_encode "${hpw}")@${link_addr}:${CFG_PORT}/?sni=${CFG_CAMO_DOMAIN}&obfs=salamander&obfs-password=$(url_encode "${CFG_HY2_OBFS_PASSWORD}")#${nname}"
                        else
                            links="${links}
hysteria2://$(url_encode "${hpw}")@${link_addr}:${CFG_PORT}/?sni=${CFG_CAMO_DOMAIN}#${nname}"
                        fi
                        yaml="${yaml}
  - name: ${nname}
    type: hysteria2
    server: ${yaml_addr}
    port: ${CFG_PORT}
    password: \"${hpw}\"
    sni: ${CFG_CAMO_DOMAIN}"
                        if [ "${CFG_HY2_OBFS}" = "1" ] && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
                            yaml="${yaml}
    obfs: salamander
    obfs-password: \"${CFG_HY2_OBFS_PASSWORD}\""
                        fi
                        ;;
                    ss2022)
                        local ss_user ss_userinfo
                        ss_user="$(cred_field "${name}" ss_user_psk)"
                        ss_userinfo="$(printf '%s' \
                            "2022-blake3-aes-128-gcm:${CFG_SS_SERVER_PSK}:${ss_user}" \
                            | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
                        links="${links}
ss://${ss_userinfo}@${link_addr}:${CFG_SS_PORT}#${nname}"
                        yaml="${yaml}
  - name: ${nname}
    type: ss
    server: ${yaml_addr}
    port: ${CFG_SS_PORT}
    cipher: 2022-blake3-aes-128-gcm
    password: \"${CFG_SS_SERVER_PSK}:${ss_user}\"
    udp: true"
                        ;;
                esac
                group_names="${group_names}
      - ${nname}"
            done
        done
    done
    # CDN：统一优选域名:443，SNI/Host 为用户 CDN 域名。
    if feature_enabled cdn; then
        for name in $(bound_outbounds_for cdn); do
            local cdn_uuid enc_path nname
            cdn_uuid="$(cred_field "${name}" cdn_uuid)"
            enc_path="$(url_encode "${CFG_CDN_PATH}")"
            nname="$(node_name CDN "${name}" "")"
            links="${links}
vless://${cdn_uuid}@${CFG_CDN_PREFERRED_DOMAIN}:443?encryption=none&security=tls&sni=${CFG_CDN_DOMAIN}&fp=chrome&type=ws&host=${CFG_CDN_DOMAIN}&path=${enc_path}#${nname}"
            yaml="${yaml}
  - name: ${nname}
    type: vless
    server: ${CFG_CDN_PREFERRED_DOMAIN}
    port: 443
    uuid: ${cdn_uuid}
    network: ws
    tls: true
    udp: true
    servername: ${CFG_CDN_DOMAIN}
    client-fingerprint: chrome
    ws-opts:
      path: \"${CFG_CDN_PATH}\"
      headers:
        Host: ${CFG_CDN_DOMAIN}"
            group_names="${group_names}
      - ${nname}"
        done
    fi

    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        cat <<EOF

==================== 节点池 ====================
功能: ${CFG_FEATURES}
出站绑定:
EOF
        for name in $(all_outbound_names); do
            printf '  %s -> %s\n' "${name}" "$(bindings_display "${name}")"
        done
        printf '只列实际绑定的组合；选哪个节点，流量就从哪个出站出去。\n'
        printf '服务器地址为本机 IP（v4/v6 分开出节点），SNI/Host 为域名。\n'
        feature_enabled camo && printf '伪装站: https://%s/\n' "${CFG_CAMO_DOMAIN}"
        feature_enabled reality && printf 'Reality SNI: %s（域名能不能用请导入节点实测）\n' "${CFG_REALITY_TARGET}"
        if feature_enabled cdn; then
            printf 'CDN 节点: %s:443（优选域名，SNI/Host 为 %s；回源端口 %s）\n' \
                "${CFG_CDN_PREFERRED_DOMAIN}" "${CFG_CDN_DOMAIN}" "${CFG_CDN_ORIGIN_PORT}"
        fi
    fi
    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        printf '\n--- 节点链接 ---%s\n' "${links}"
        if [ -z "${links}" ]; then
            printf '（节点池为空：没有任何出站绑定入站协议。用 singbox set-binding <出站名> <协议列表|all> 绑定后，这里会出现对应节点。）\n'
        fi
    fi
    if [ "${mode}" = "yaml" ] || [ "${mode}" = "all" ]; then
        if [ -z "${yaml}" ]; then
            printf '\n--- Clash Verge (Mihomo) YAML 片段 ---\nproxies: []\n（节点池为空：先用 singbox set-binding 绑定出站与入站协议。）\n'
        else
            cat <<EOF

--- Clash Verge (Mihomo) YAML 片段 ---
proxies:${yaml}
proxy-groups:
  - name: Singbox-Lite
    type: select
    proxies:${group_names}
EOF
        fi
    fi
    if [ "${mode}" = "all" ]; then
        cat <<'EOF'

导入说明:
- Clash Verge: YAML 片段加进配置（Mihomo 需较新版本）。
- v2rayN / Shadowrocket / Anywhere: 导入节点链接（需较新版本）。
- 地址用 IP、SNI 用域名，做链式代理时不用解析入口域名。
EOF
    fi
    # 中转 outbound JSON 只在纯中转机（只装 ss2022）显示，入口机不显示：
    # 需要时到中转机上运行脚本查看，第三方中转去第三方处看。
    local relay_only=0
    [ "${CFG_FEATURES}" = "ss2022" ] && relay_only=1
    if [ "${mode}" = "outbound" ] && [ "${relay_only}" -ne 1 ]; then
        printf '\n本机不是纯中转机，不显示中转 outbound JSON（到中转机上运行脚本查看）。\n'
    fi
    if { [ "${mode}" = "outbound" ] || [ "${mode}" = "all" ] || [ "${mode}" = "links" ]; } \
        && [ "${relay_only}" -eq 1 ]; then
        printf '\n--- 中转 outbound JSON（复制到入口机，add-outbound 时可选绑定节点，不绑则仅存储）---\n'
        for name in $(bound_outbounds_for ss2022); do
            local variant addr suffix
            local variants=""
            [ -n "${CFG_PUBLIC_IPV4}" ] && variants="${variants} v4:${CFG_PUBLIC_IPV4}"
            [ -n "${CFG_PUBLIC_IPV6}" ] && variants="${variants} v6:${CFG_PUBLIC_IPV6}"
            [ -n "${variants}" ] || variants=" v4:YOUR_SERVER_IP"
            for variant in ${variants}; do
                suffix="${variant%%:*}"; addr="${variant#*:}"
                printf '# 出站 %s（%s 地址）\n' "${name}" "${suffix}"
                cat <<EOF
{
  "type": "shadowsocks",
  "server": "${addr}",
  "server_port": ${CFG_SS_PORT},
  "method": "2022-blake3-aes-128-gcm",
  "password": "${CFG_SS_SERVER_PSK}:$(cred_field "${name}" ss_user_psk)"
}
EOF
            done
        done
    fi
    if [ "${mode}" = "links" ]; then
        printf '\nClash YAML 用 singbox show yaml。\n'
    fi
    printf '====================================================\n'
}

save_client_info() {
    mkdir -p "${ETC_DIR}"
    print_client_info all > "${NODES_PATH}.tmp"
    chmod 600 "${NODES_PATH}.tmp"
    mv "${NODES_PATH}.tmp" "${NODES_PATH}"
}

# ---------- 服务重启统一入口 ----------
# 快速连续修改会触发 systemd start-limit（Start request repeated too
# quickly），旧写法 restart 后立即 is-active 判定会误报失败。统一入口：
# 重启前 reset-failed 清限流计数，重启后轮询等待 active（默认约 10 秒），
# unit 另设 StartLimitIntervalSec=0 从源头关限流。

wait_service_active() {
    # $1 服务名；轮询等待 active，超时返回 1
    local svc="$1" tries="${SINGBOX_LITE_RESTART_TRIES:-20}" i=0
    while [ "${i}" -lt "${tries}" ]; do
        systemctl is-active --quiet "${svc}" 2>/dev/null && return 0
        i=$((i + 1))
        [ "${i}" -lt "${tries}" ] && sleep 0.5
    done
    systemctl is-active --quiet "${svc}" 2>/dev/null
}

restart_service() {
    # $1 服务名；reset-failed + restart + 等待 active
    local svc="$1"
    systemctl reset-failed "${svc}" >/dev/null 2>&1 || true
    systemctl restart "${svc}" || return 1
    wait_service_active "${svc}"
}

reload_or_restart_service() {
    # $1 服务名；优先 reload，失败（未运行/限流）则走 restart 入口
    local svc="$1"
    systemctl reset-failed "${svc}" >/dev/null 2>&1 || true
    if systemctl reload "${svc}" >/dev/null 2>&1 \
        && wait_service_active "${svc}"; then
        return 0
    fi
    restart_service "${svc}"
}

service_state() {
    systemctl is-active "$1" 2>/dev/null || printf '未知'
}

status_summary() {
    printf 'singbox-lite 脚本 %s / sing-box %s\n' \
        "${SCRIPT_VERSION}" "${CFG_VERSION:-未知}"
    local nginx_ver
    nginx_ver="$(nginx_current_version)"
    [ -n "${nginx_ver}" ] && printf 'nginx 版本: %s\n' "${nginx_ver}"
    printf '已装协议: %s\n' "${CFG_FEATURES}"
    local name
    for name in $(all_outbound_names); do
        printf '出站 %s 绑定: %s\n' "${name}" "$(bindings_display "${name}")"
    done
    printf '节点名前缀: %s\n' "${CFG_NODE_NAME_PREFIX:-（无）}"
    warp_status_text
    printf '主端口: %s  本机 IPv4: %s  IPv6: %s\n' \
        "${CFG_PORT}" "${CFG_PUBLIC_IPV4:-无}" "${CFG_PUBLIC_IPV6:-无}"
    feature_enabled anytls && printf 'AnyTLS 端口: %s（TLS SNI 为伪装域名）\n' "${CFG_ANYTLS_PORT}"
    [ -n "${CFG_CAMO_DOMAIN}" ] && printf '伪装域名: %s\n' "${CFG_CAMO_DOMAIN}"
    [ -n "${CFG_CDN_DOMAIN}" ] && printf 'CDN 域名: %s（回源端口 %s，优选 %s:443）\n' \
        "${CFG_CDN_DOMAIN}" "${CFG_CDN_ORIGIN_PORT}" "${CFG_CDN_PREFERRED_DOMAIN}"
    local svc
    for svc in singbox-lite.service singbox-lite-nginx.service \
               singbox-lite-ddns.timer singbox-lite-renew.timer; do
        printf '%s: %s\n' "${svc}" \
            "$(systemctl is-active "${svc}" 2>/dev/null || printf '未知')"
    done
    local cert
    for cert in "${CERT_PATH}" "${CAMO_CERT_PATH}"; do
        if [ -f "${cert}" ]; then
            printf '证书 %s 到期: %s\n' "$(basename "${cert}")" \
                "$(openssl x509 -in "${cert}" -noout -enddate 2>/dev/null | cut -d= -f2)"
        fi
    done
    [ -f "${DDNS_STATUS_PATH}" ] \
        && printf 'DDNS 上次结果: %s\n' "$(cat "${DDNS_STATUS_PATH}")"
    [ -f "${RENEW_STATUS_PATH}" ] \
        && printf '证书续期上次结果: %s\n' "$(cat "${RENEW_STATUS_PATH}")"
    printf '日志: journalctl -u singbox-lite -u singbox-lite-nginx\n'
    # IP 变化提示（探测失败不吵）
    local now4 now6
    now4="$(detect_public_ipv4 2>/dev/null || true)"
    now6="$(detect_public_ipv6 2>/dev/null || true)"
    if { [ -n "${now4}" ] && [ "${now4}" != "${CFG_PUBLIC_IPV4}" ]; } \
        || { [ -n "${now6}" ] && [ "${now6}" != "${CFG_PUBLIC_IPV6}" ]; }; then
        warn "公网 IP 已变化（现 IPv4=${now4:-无} IPv6=${now6:-无}），DDNS 会更新 DNS，节点链接地址需重新导入（查看现有节点）。"
    fi
}

# ---------- 变更事务（备份/回滚） ----------

begin_change() {
    make_tmp
    CHANGE_BACKUP="${TMP_DIR}/change-backup"
    rm -rf "${CHANGE_BACKUP}"
    mkdir -p "${CHANGE_BACKUP}"
    [ -d "${ETC_DIR}" ] && cp -a "${ETC_DIR}" "${CHANGE_BACKUP}/etc"
    [ -d "${WEB_ROOT}" ] && cp -a "${WEB_ROOT}" "${CHANGE_BACKUP}/web"
    mkdir -p "${CHANGE_BACKUP}/units"
    local u
    for u in "${UNIT_DIR}"/singbox-lite*; do
        [ -e "${u}" ] && cp -a "${u}" "${CHANGE_BACKUP}/units/"
    done
    return 0
}

rollback_change() {
    [ -n "${CHANGE_BACKUP}" ] && [ -d "${CHANGE_BACKUP}" ] || return 0
    warn "变更失败，正在回滚旧配置..."
    if [ -d "${CHANGE_BACKUP}/etc" ]; then
        rm -rf "${ETC_DIR}"
        cp -a "${CHANGE_BACKUP}/etc" "${ETC_DIR}"
    fi
    if [ -d "${CHANGE_BACKUP}/web" ]; then
        rm -rf "${WEB_ROOT}"
        cp -a "${CHANGE_BACKUP}/web" "${WEB_ROOT}"
    fi
    restart_service singbox-lite.service >/dev/null 2>&1 || true
    reload_or_restart_service singbox-lite-nginx.service >/dev/null 2>&1 || true
    CHANGE_BACKUP=""
}

finish_change() {
    # 重生成配置、校验、重启；失败回滚并 die。
    migrate_legacy_node_domain
    local ok=1
    mkdir -p "${ETC_DIR}" "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" \
        "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" "${UNIT_DIR}" \
        "${PREFIX}/run" || ok=0
    ensure_singbox_key_perms
    write_singbox_config "${CONFIG_PATH}" || ok=0
    if [ "${ok}" -eq 1 ]; then
        chown "${SERVICE_USER}:${SERVICE_USER}" "${CONFIG_PATH}" 2>/dev/null || true
        chmod 600 "${CONFIG_PATH}" || ok=0
    fi
    if [ "${ok}" -eq 1 ] && needs_nginx; then
        write_nginx_config "${NGINX_CONF}" || ok=0
        chmod 644 "${NGINX_CONF}" 2>/dev/null || true
        if feature_enabled camo || feature_enabled cdn; then
            write_camo_site "${WEB_ROOT}" || ok=0
        fi
    fi
    if [ "${ok}" -eq 1 ]; then
        write_units || ok=0
        write_env_file || ok=0
    fi
    if [ "${ok}" -eq 1 ] && needs_nginx; then
        /usr/sbin/nginx -t -c "${NGINX_CONF}" -q || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        "${BIN_PATH}" check -c "${CONFIG_PATH}" || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        restart_service singbox-lite.service || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        if needs_nginx; then
            systemctl enable singbox-lite-nginx.service >/dev/null 2>&1 || true
            reload_or_restart_service singbox-lite-nginx.service || ok=0
        else
            systemctl disable --now singbox-lite-nginx.service >/dev/null 2>&1 || true
        fi
        if needs_cf_cert; then
            systemctl enable --now singbox-lite-ddns.timer \
                singbox-lite-renew.timer >/dev/null 2>&1 || true
        else
            systemctl disable --now singbox-lite-ddns.timer \
                singbox-lite-renew.timer >/dev/null 2>&1 || true
        fi
    fi
    if [ "${ok}" -ne 1 ]; then
        rollback_change
        die "变更失败，已回滚旧配置。服务状态: singbox-lite=$(service_state singbox-lite.service) singbox-lite-nginx=$(service_state singbox-lite-nginx.service)。用 journalctl -u singbox-lite -u singbox-lite-nginx 查看原因。"
    fi
    CHANGE_BACKUP=""
    save_client_info
    offer_test_nodes
}

rollback_install() {
    warn "安装失败，正在清理本次安装写入的本机文件..."
    systemctl disable --now singbox-lite.service singbox-lite-nginx.service \
        singbox-lite-ddns.timer singbox-lite-renew.timer >/dev/null 2>&1 || true
    rm -f "${UNIT_DIR}/singbox-lite.service" "${UNIT_DIR}/singbox-lite-nginx.service" \
        "${UNIT_DIR}/singbox-lite-ddns.service" "${UNIT_DIR}/singbox-lite-ddns.timer" \
        "${UNIT_DIR}/singbox-lite-renew.service" "${UNIT_DIR}/singbox-lite-renew.timer" \
        "${LOGROTATE_PATH}" "${SHORTCUT_PATH}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    remove_firewall_rules
    # 证书不随回滚删除：备份到 /root 供重装复用，免重签撞限流。
    if [ -f "${CERT_PATH}" ] || [ -f "${CAMO_CERT_PATH}" ]; then
        local cert_backup="${CERT_BACKUP_DIR}"
        mkdir -p "${cert_backup}"; chmod 700 "${cert_backup}"
        [ -f "${CERT_PATH}" ] && install -m 644 "${CERT_PATH}" "${cert_backup}/cert.pem"
        [ -f "${KEY_PATH}" ] && install -m 600 "${KEY_PATH}" "${cert_backup}/key.pem"
        [ -f "${CAMO_CERT_PATH}" ] && install -m 644 "${CAMO_CERT_PATH}" "${cert_backup}/camo-cert.pem"
        [ -f "${CAMO_KEY_PATH}" ] && install -m 600 "${CAMO_KEY_PATH}" "${cert_backup}/camo-key.pem"
        warn "证书已备份到 ${cert_backup}，未删除。"
    fi
    local d
    for d in "${OPT_DIR}" "${ETC_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}"; do
        case "${d}" in */singbox-lite) rm -rf "${d}" ;; esac
    done
    if [ "${CREATED_USER}" -eq 1 ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        userdel "${SERVICE_USER}" >/dev/null 2>&1 || true
    fi
    warn "本机已清理。Cloudflare DNS 记录/Origin Rule 与已签证书是外部副作用，未回滚（证书计入 LE 限流）。"
}

on_exit_trap() {
    local rc=$?
    if [ "${INSTALL_ARMED}" -eq 1 ] && [ "${INSTALL_OK}" -ne 1 ]; then
        rollback_install
    elif [ -n "${CHANGE_BACKUP}" ] && [ "${rc}" -ne 0 ]; then
        rollback_change
    fi
    cleanup_tmp
    return 0
}

# ---------- 证书 ----------

cert_reusable() {
    # $1 证书 $2 私钥 $3 域名逗号列表：现有证书 SAN 全覆盖且 30 天内不过期则可复用，
    # 避免重复签发撞 Let's Encrypt 限流（重装/测试时把旧证书放回原路径即可）。
    local cert="$1" key="$2" domains="$3" d sans
    [ -f "${cert}" ] && [ -f "${key}" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    openssl x509 -in "${cert}" -noout -checkend 2592000 >/dev/null 2>&1 || return 1
    sans="$(openssl x509 -in "${cert}" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*DNS:\([^[:space:]]*\).*/\1/p' | tr 'A-Z' 'a-z')"
    [ -n "${sans}" ] || return 1
    local IFS=','
    for d in ${domains}; do
        printf '%s\n' "${sans}" | grep -qx "$(printf '%s' "${d}" | tr 'A-Z' 'a-z')" || return 1
    done
    return 0
}


cert_sans() {
    # 输出证书 SAN 域名（小写，每行一个）；解析失败输出空。
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*DNS:\([^[:space:]]*\).*/\1/p' | tr 'A-Z' 'a-z'
}

cert_enddate() {
    openssl x509 -in "$1" -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p'
}

backup_cert_pairs() {
    # 扫描证书备份目录，输出每行: 证书路径|私钥路径
    # 认 cert.pem/key.pem、camo-cert.pem/camo-key.pem 及任意 *-cert.pem/*-key.pem 配对。
    [ -d "${CERT_BACKUP_DIR}" ] || return 0
    local cert key base
    for cert in "${CERT_BACKUP_DIR}"/*cert*.pem; do
        [ -f "${cert}" ] || continue
        base="$(basename "${cert}")"
        case "${base}" in
            cert.pem) key="${CERT_BACKUP_DIR}/key.pem" ;;
            *-cert.pem) key="${CERT_BACKUP_DIR}/${base%-cert.pem}-key.pem" ;;
            *) continue ;;
        esac
        [ -f "${key}" ] && printf '%s|%s\n' "${cert}" "${key}"
    done
}

find_reusable_backup_cert() {
    # $1 域名逗号列表。找到 SAN 全覆盖且 30 天内不过期的备份证书时
    # 输出 证书路径|私钥路径|到期时间 并返回 0；备份存在但过期/不覆盖
    # 时 stderr 提示（不阻断）并返回 1。
    local domains="$1" cert key sans enddate found_any=0
    while IFS='|' read -r cert key; do
        [ -n "${cert}" ] || continue
        found_any=1
        if cert_reusable "${cert}" "${key}" "${domains}"; then
            printf '%s|%s|%s\n' "${cert}" "${key}" "$(cert_enddate "${cert}")"
            return 0
        fi
        sans="$(cert_sans "${cert}" | tr '\n' ',' | sed 's/,$//')"
        enddate="$(cert_enddate "${cert}")"
        warn "检测到证书备份 ${cert}（SAN: ${sans:-解析失败}，到期: ${enddate:-未知}），未全覆盖所需域名 ${domains} 或 30 天内到期，不复用，正常签发。"
    done <<EOF
$(backup_cert_pairs)
EOF
    return 1
}

restore_backup_cert() {
    # $1 备份证书 $2 备份私钥 $3 目标证书 $4 目标私钥 $5 域名 $6 到期
    install -m 644 "$1" "$3"
    install -m 600 "$2" "$4"
    chown "${SERVICE_USER}:${SERVICE_USER}" "$4" 2>/dev/null || true
    log "已复用证书备份（SAN: $5，到期: $6），跳过 ACME 签发，避免撞 Let's Encrypt 上限。"
}

issue_certs() {
    # 按 cert_groups 签发（分主域名时两张）。acme.sh 须已装到 ACME_HOME。
    local group domains cert key first d
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        if cert_reusable "${cert}" "${key}" "${domains}"; then
            log "复用现有证书（${group}，SAN: ${domains}，到期: $(cert_enddate "${cert}")），不重新签发。"
            chmod 644 "${cert}"; chmod 600 "${key}"
            # sing-box 以服务用户读 AnyTLS/Hy2 的伪装证书私钥，nginx 以 root 读。
            chown "${SERVICE_USER}:${SERVICE_USER}" "${key}" 2>/dev/null || true
            continue
        fi
        # 证书备份检测：普通卸载保留的备份若 SAN 全覆盖且 30 天内不过期，
        # 交互询问复用，非交互（--yes）默认自动复用并日志明示。
        local backup_hit backup_cert backup_key backup_end
        if backup_hit="$(find_reusable_backup_cert "${domains}")"; then
            backup_cert="${backup_hit%%|*}"
            backup_key="$(printf '%s' "${backup_hit}" | cut -d'|' -f2)"
            backup_end="${backup_hit##*|}"
            # 本循环 stdin 被 heredoc 占用，交互询问须读 /dev/tty。
            if [ "${ASSUME_YES}" -eq 1 ] \
                || { [ ! -t 0 ] && [ ! -t 1 ]; } || [ ! -r /dev/tty ]; then
                log "检测到 ${domains} 的有效证书备份（到期: ${backup_end}），非交互模式自动复用，不重新申请。"
                restore_backup_cert "${backup_cert}" "${backup_key}" \
                    "${cert}" "${key}" "${domains}" "${backup_end}"
                continue
            elif { printf '已有 %s 的有效证书备份（到期: %s），复用不重新申请？ [Y/n] ' \
                    "${domains}" "${backup_end}"
                   local reuse_answer=""; read -r reuse_answer < /dev/tty || reuse_answer=""
                   case "${reuse_answer}" in ''|y|Y|yes|YES|Yes) true ;; *) false ;; esac; }; then
                restore_backup_cert "${backup_cert}" "${backup_key}" \
                    "${cert}" "${key}" "${domains}" "${backup_end}"
                continue
            else
                log "不复用证书备份，正常签发（${group}: ${domains}）。"
            fi
        fi
        local args=()
        first=""
        local IFS=','
        for d in ${domains}; do
            args+=(-d "${d}")
            [ -n "${first}" ] || first="${d}"
        done
        unset IFS
        log "签发证书（${group}，DNS-01，SAN: ${domains}）..."
        log "提示: Let's Encrypt 同一组域名 7 天最多签 5 张，勿反复重装/增删证书类功能。"
        CF_Token="${CFG_TOKEN}" "${ACME_HOME}/acme.sh" --issue \
            --home "${ACME_HOME}" "${args[@]}" \
            --dns dns_cf --server letsencrypt --keylength ec-256 --force \
            || die "证书签发失败（${group}: ${domains}）。常见原因: Token 权限不足（需 Zone Read + Zone DNS Edit）、域名不在该 zone、Let's Encrypt 限流（同一组域名 168 小时最多 5 张）。"
        # 续期时 acme 以 root 重写私钥文件；sing-box 要读的那把须先改回
        # 服务用户属主再重启，否则 permission denied。
        local reload_cmd="systemctl reset-failed singbox-lite.service singbox-lite-nginx.service 2>/dev/null || true; systemctl reload singbox-lite-nginx.service 2>/dev/null || systemctl restart singbox-lite-nginx.service 2>/dev/null || true; systemctl restart singbox-lite.service 2>/dev/null || true"
        if { feature_enabled anytls || feature_enabled hy2; } \
            && [ "${key}" = "$(camo_key_path)" ]; then
            reload_cmd="chown ${SERVICE_USER}:${SERVICE_USER} ${key} 2>/dev/null || true; chmod 600 ${key} 2>/dev/null || true; ${reload_cmd}"
        fi
        "${ACME_HOME}/acme.sh" --install-cert --home "${ACME_HOME}" \
            -d "${first}" \
            --fullchain-file "${cert}" --key-file "${key}" \
            --reloadcmd "${reload_cmd}" >/dev/null \
            || die "证书安装到 ${ETC_DIR} 失败。"
        chmod 644 "${cert}"
        chmod 600 "${key}"
        chown "${SERVICE_USER}:${SERVICE_USER}" "${key}" 2>/dev/null || true
    done <<EOF
$(cert_groups)
EOF
}

ensure_acme() {
    [ -x "${ACME_HOME}/acme.sh" ] && return 0
    make_tmp
    download_acme "${TMP_DIR}/acme-src"
    local src="${TMP_DIR}/acme-src/acme.sh-${ACME_VERSION}/acme.sh"
    # acme.sh --install 按当前目录找 acme.sh 文件，须在源码目录里运行。
    if [ -n "${CFG_ACME_EMAIL}" ]; then
        (cd "$(dirname "${src}")" && ./acme.sh --install --home "${ACME_HOME}" \
            --nocron --noprofile -m "${CFG_ACME_EMAIL}" >/dev/null) \
            || die "acme.sh 安装失败。"
    else
        (cd "$(dirname "${src}")" && ./acme.sh --install --home "${ACME_HOME}" \
            --nocron --noprofile >/dev/null) \
            || die "acme.sh 安装失败。"
    fi
    chmod 700 "${ACME_HOME}"
    "${ACME_HOME}/acme.sh" --set-default-ca --server letsencrypt \
        --home "${ACME_HOME}" >/dev/null || die "acme.sh 设置默认 CA 失败。"
}

ensure_apt_deps() {
    local nginx_preexisting=0
    if needs_nginx; then
        if dpkg-query -W -f='${Status}' nginx 2>/dev/null \
            | grep -q 'install ok installed'; then
            nginx_preexisting=1
        fi
        if systemctl is-active --quiet nginx.service 2>/dev/null; then
            # 已有 nginx 不强占：只在它占了我们要用的端口时拒绝。
            local p
            for p in "${CFG_PORT}" "${HTTP_PORT}" "${CFG_CDN_ORIGIN_PORT}"; do
                [ -n "${p}" ] || continue
                if port_in_use "${p}"; then
                    die "系统 nginx.service 正在运行且占用端口 ${p}。已停止，未改动它。请先释放该端口、停掉系统 nginx，或换节点端口后重试。"
                fi
            done
            log "检测到系统 nginx 正在运行（未占用所需端口），不改动它的配置。"
        fi
    fi
    log "apt 安装依赖..."
    export DEBIAN_FRONTEND=noninteractive
    apt_update_once
    if needs_nginx; then
        apt-get install -y -qq nginx libnginx-mod-stream curl ca-certificates \
            openssl jq tar iproute2 logrotate >/dev/null \
            || die "apt 安装依赖失败，检查网络/软件源后重试。"
        if [ "${nginx_preexisting}" -eq 0 ]; then
            CFG_NGINX_BY_US=1
            systemctl stop nginx.service >/dev/null 2>&1 || true
            systemctl disable nginx.service >/dev/null 2>&1 || true
        fi
        nginx_stream_module_line >/dev/null \
            || die "nginx stream 模块不可用（libnginx-mod-stream 未正确安装），已停止。"
    else
        apt-get install -y -qq curl ca-certificates openssl jq tar iproute2 \
            logrotate >/dev/null \
            || die "apt 安装依赖失败，检查网络/软件源后重试。"
    fi
}

check_install_ports() {
    validate_port_conflicts
    if needs_nginx; then
        check_port_free "${CFG_PORT}" tcp "nginx SNI 分流"
        check_port_free "${INTERNAL_REALITY_PORT}" tcp "Reality 内部入站"
        check_port_free "${INTERNAL_HTTPS_PORT}" tcp "伪装站 HTTPS 内部"
        check_port_free "${INTERNAL_CDN_WS_PORT}" tcp "CDN WS 内部入站"
    fi
    feature_enabled anytls && check_port_free "${CFG_ANYTLS_PORT}" tcp "AnyTLS 入站"
    feature_enabled hy2 && check_port_free "${INTERNAL_HTTP_PORT}" tcp "Hy2 masquerade 内部伪装站"
    if feature_enabled cdn && [ "${CFG_CDN_ORIGIN_PORT}" != "${CFG_PORT}" ]; then
        check_port_free "${CFG_CDN_ORIGIN_PORT}" tcp "CDN 回源"
    fi
    feature_enabled camo && check_port_free "${HTTP_PORT}" tcp "80 跳转"
    feature_enabled hy2 && check_port_free "${CFG_PORT}" udp "Hysteria2"
    if feature_enabled ss2022; then
        check_port_free "${CFG_SS_PORT}" tcp "SS2022 入站"
        check_port_free "${CFG_SS_PORT}" udp "SS2022 入站"
    fi
}

prepare_secrets() {
    # $1: sing-box 二进制路径（生成 Reality 密钥用）
    if feature_enabled hy2 && [ "${CFG_HY2_OBFS}" = "1" ] \
        && [ -z "${CFG_HY2_OBFS_PASSWORD}" ]; then
        CFG_HY2_OBFS_PASSWORD="$(gen_password)"
    fi
    if [ "${CFG_HY2_OBFS}" != "1" ]; then
        CFG_HY2_OBFS_PASSWORD=""
    fi
    if feature_enabled cdn && [ -z "${CFG_CDN_PATH}" ]; then
        CFG_CDN_PATH="/$(openssl rand -hex 16)"
    fi
    if feature_enabled ss2022; then
        [ -n "${CFG_SS_SERVER_PSK}" ] \
            || CFG_SS_SERVER_PSK="$(openssl rand -base64 16 | tr -d '\n')"
        if [ -z "${CFG_SS_PORT}" ]; then
            CFG_SS_PORT="$(pick_free_ss_port)" \
                || die "随机 SS2022 端口多次冲突，请用 SS_PORT 手动指定。"
        fi
    fi
    if feature_enabled reality && [ -z "${CFG_REALITY_PRIVATE_KEY}" ] \
        && [ -x "$1" ]; then
        # 二进制还没下载时先跳过，下载后会再调一次 prepare_secrets 生成。
        local keypair
        keypair="$("$1" generate reality-keypair)" \
            || die "生成 Reality 密钥对失败。"
        CFG_REALITY_PRIVATE_KEY="$(printf '%s\n' "${keypair}" \
            | sed -n 's/^PrivateKey:[[:space:]]*//p')"
        CFG_REALITY_PUBLIC_KEY="$(printf '%s\n' "${keypair}" \
            | sed -n 's/^PublicKey:[[:space:]]*//p')"
        [ -n "${CFG_REALITY_PRIVATE_KEY}" ] && [ -n "${CFG_REALITY_PUBLIC_KEY}" ] \
            || die "解析 Reality 密钥对失败。"
        CFG_REALITY_UUID="$("$1" generate uuid)" || die "生成 UUID 失败。"
        CFG_REALITY_SHORT_ID="$(openssl rand -hex 8)"
    fi
}

install_pending_outbounds() {
    local i name file bindings otype
    for i in "${!PENDING_OUTBOUND_NAMES[@]}"; do
        name="${PENDING_OUTBOUND_NAMES[${i}]}"
        file="${PENDING_OUTBOUND_FILES[${i}]}"
        bindings="${PENDING_OUTBOUND_BINDINGS[${i}]}"
        otype="$(validate_outbound_json "${file}")"
        jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/ob-${name}.json"
        install -m 0600 "${TMP_DIR}/ob-${name}.json" "${OUTBOUNDS_DIR}/${name}.json"
        local normalized_bindings
        normalized_bindings="$(normalize_bindings "${bindings}")" \
            || die "绑定协议不合法，已取消。"
        gen_credentials "${name}" "${normalized_bindings}"
        log "中转出站 ${name}（${otype}）绑定: $(bindings_display "${name}")；$(outbound_udp_note "${otype}")"
    done
}

parse_cli_outbound_specs() {
    # --outbound name=file:reality,anytls（可重复）；
    # name=file / name=file: / name=file:none = 不绑定，仅存储出站。
    PENDING_OUTBOUND_NAMES=()
    PENDING_OUTBOUND_FILES=()
    PENDING_OUTBOUND_BINDINGS=()
    local spec name rest file bindings
    for spec in "${CLI_OUTBOUND_SPECS[@]:-}"; do
        [ -n "${spec}" ] || continue
        name="${spec%%=*}"; rest="${spec#*=}"
        case "${rest}" in
            *:*)
                file="${rest%:*}"; bindings="${rest##*:}"
                [ -n "${bindings}" ] || bindings="none"
                ;;
            *)
                file="${rest}"; bindings="none"
                ;;
        esac
        [ -n "${file}" ] \
            || die "--outbound 格式应为 name=file:协议列表，如 --outbound relay-hk=hk.json:reality,anytls（或 :all；不写绑定 = 仅存储不绑定）。"
        validate_outbound_name "${name}" \
            || die "出站名字不合法: ${name}（不能是 direct）。"
        [ -r "${file}" ] || die "读不到出站文件: ${file}"
        PENDING_OUTBOUND_NAMES+=("${name}")
        PENDING_OUTBOUND_FILES+=("${file}")
        PENDING_OUTBOUND_BINDINGS+=("${bindings}")
    done
}

# ---------- 交互输入 ----------

prompt_token_and_zones() {
    # 提前输入 CF API：验证 -> 列域名。权限不足指出缺哪项，y/n 继续，
    # y 可选改好重判或换 Token，重试上限 3 次。回车跳过返回 1。
    local attempt=0
    while [ "${attempt}" -lt 3 ]; do
        attempt=$((attempt + 1))
        local token=""
        printf 'Cloudflare API Token（隐藏输入；只装 Reality/SS2022 可回车跳过）: '
        read -r -s token || true
        printf '\n'
        if [ -z "${token}" ]; then
            CFG_TOKEN=""
            return 1
        fi
        CFG_TOKEN="${token}"
        if ! cf_verify_token; then
            warn "Token 验证失败：可能无效/过期，或缺 Zone Read 权限。"
            if ask_yes_no "继续尝试？" y; then
                continue
            fi
            die "已退出，未写入任何文件。"
        fi
        if ! cf_list_zones >/dev/null; then
            warn "列出域名失败：Token 可能缺 Zone Read 权限。"
            if ask_yes_no "继续尝试？" y; then
                continue
            fi
            die "已退出，未写入任何文件。"
        fi
        if [ "$(printf '%s' "${CF_ZONES_JSON}" | jq 'length')" = "0" ]; then
            warn "该 Token 下没有可用域名（Zone Read 权限或域名托管有问题）。"
            if ask_yes_no "继续尝试？" y; then
                continue
            fi
            die "已退出，未写入任何文件。"
        fi
        return 0
    done
    die "Token 验证重试超过 3 次，已退出，未写入任何文件。"
}

choose_zone() {
    # $1: 用途说明。输出选中的 zone 名。
    local count i name
    count="$(printf '%s' "${CF_ZONES_JSON}" | jq 'length')"
    if [ "${count}" = "1" ]; then
        name="$(printf '%s' "${CF_ZONES_JSON}" | jq -r '.[0].name')"
        log "可用域名只有一个，自动选用: ${name}" >&2
        printf '%s' "${name}"
        return 0
    fi
    printf '选择%s主域名:\n' "$1" >&2
    i=0
    while IFS= read -r name; do
        i=$((i + 1))
        printf '  %d) %s\n' "${i}" "${name}" >&2
    done <<EOF
$(printf '%s' "${CF_ZONES_JSON}" | jq -r '.[].name')
EOF
    local choice=""
    while :; do
        printf '输入编号: ' >&2
        read -r choice || true
        case "${choice}" in
            ''|*[!0-9]*) printf '请输入 1-%s 的编号。\n' "${count}" >&2 ;;
            *)
                if [ "${choice}" -ge 1 ] && [ "${choice}" -le "${count}" ]; then
                    printf '%s' "${CF_ZONES_JSON}" \
                        | jq -r --argjson i "$((choice - 1))" '.[$i].name'
                    return 0
                fi
                printf '请输入 1-%s 的编号。\n' "${count}" >&2 ;;
        esac
    done
}

probe_selected_zones_or_retry() {
    # 探针所选 zone；必需权限缺失时指出缺哪项并问继续 y/n（上限 3 次）。
    local attempt=0 need_origin=0
    feature_enabled cdn && need_origin=1
    while [ "${attempt}" -lt 3 ]; do
        attempt=$((attempt + 1))
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
            warn "主域名 ${CFG_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}"
            if ! ask_yes_no "继续？（y=改好权限后重新判断或换 Token；n=退出不留文件）" n; then
                die "已退出，未写入任何文件。"
            fi
            local choice=""
            printf '1) 已改好权限，重新判断\n2) 重新输入 Token\n选择: '
            read -r choice || true
            if [ "${choice}" = "2" ]; then
                prompt_token_and_zones \
                    || die "未输入 Token 且所选功能需要域名，已退出，未写入任何文件。"
                CFG_ZONE="$(choose_zone "CDN ")"
                if [ "${CFG_SEPARATE_CAMO_ZONE}" = "1" ]; then
                    CFG_CAMO_ZONE="$(choose_zone "伪装站 ")"
                else
                    CFG_CAMO_ZONE="${CFG_ZONE}"
                fi
                derive_domains
            fi
            continue
        fi
        [ -n "${CF_OPTIONAL_MISSING}" ] \
            && warn "可选权限缺失（不阻断）: ${CF_OPTIONAL_MISSING}"
        if separate_camo_zone; then
            CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
            if ! cf_probe_zone "${CFG_CAMO_ZONE_ID}" 0; then
                warn "伪装主域名 ${CFG_CAMO_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}"
                if ! ask_yes_no "继续？（改好权限后重新判断）" n; then
                    die "已退出，未写入任何文件。"
                fi
                continue
            fi
        fi
        return 0
    done
    die "权限判断重试超过 3 次，已退出，未写入任何文件。"
}

prompt_features_interactive() {
    while :; do
        cat <<'EOF'
选择要安装的协议（可多选，逗号或空格分隔；默认一个都不选）:
  1) reality  VLESS+Reality（SNI 用你输入的域名，不扫描）
  2) anytls   AnyTLS（正规证书）
  3) hy2      Hysteria2（UDP，正规证书，混淆默认开）
  4) cdn      VLESS+WS 套 Cloudflare CDN 回源
  5) ss2022   SS2022 入站（中转站用）
  6) camo     伪装站（公司内部门户页）
EOF
        local answer="" picked="" token
        printf '输入编号（如 1 2 3 6）: '
        read -r answer || true
        for token in $(printf '%s' "${answer}" | tr ',' ' '); do
            case "${token}" in
                1|reality) picked="${picked:+${picked},}reality" ;;
                2|anytls) picked="${picked:+${picked},}anytls" ;;
                3|hy2) picked="${picked:+${picked},}hy2" ;;
                4|cdn) picked="${picked:+${picked},}cdn" ;;
                5|ss2022) picked="${picked:+${picked},}ss2022" ;;
                6|camo) picked="${picked:+${picked},}camo" ;;
                *) printf '不认识的选项: %s\n' "${token}" ;;
            esac
        done
        if [ -z "${picked}" ]; then
            printf '至少选一个协议（只选伪装站不算），请重新选择。\n'
            continue
        fi
        CFG_FEATURES="$(normalize_features "${picked}")"
        local has_proto=0 f
        for f in ${PROTOCOL_FEATURES}; do
            feature_enabled "${f}" && has_proto=1
        done
        if [ "${has_proto}" -ne 1 ]; then
            printf '至少选一个协议（只选伪装站不算），请重新选择。\n'
            continue
        fi
        return 0
    done
}

prompt_prefix() {
    # $1 用途, $2 主域名, $3 默认前缀。输出前缀。
    local answer=""
    while :; do
        printf '%s名称前缀（只输前缀，完整域名为 %s；@ 表示主域名本身）[%s]: ' \
            "$1" "<前缀>.$2" "$3" >&2
        read -r answer || true
        [ -n "${answer}" ] || answer="$3"
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            printf '%s' "${answer}"
            return 0
        fi
        printf '前缀不合法（字母/数字/连字符/点），请重输。\n' >&2
    done
}

prompt_camo_prefix() {
    # $1 伪装主域名。先抽取/确定伪装公司（存入 CFG_CAMO_* 待用状态，
    # 随安装 write_env_file 持久化），前缀默认公司名首词小写。
    # 直接写 CFG_CAMO_PREFIX（不用命令替换，避免子 shell 丢公司名）；
    # 用户改前缀不影响公司名。
    ensure_camo_identity
    local zone="$1" default answer=""
    default="$(camo_company_prefix)"
    while :; do
        printf '伪装站公司 %s，前缀默认 %s（完整域名 %s.%s；@ 表示主域名本身），回车接受或输入自定义: ' \
            "${CFG_CAMO_COMPANY}" "${default}" "${default}" "${zone}" >&2
        read -r answer || true
        [ -n "${answer}" ] || answer="${default}"
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            CFG_CAMO_PREFIX="${answer}"
            return 0
        fi
        printf '前缀不合法（小写字母/数字/连字符/点），请重输。\n' >&2
    done
}

prompt_bindings() {
    # $1: 出站名。问绑定已建的哪些入站协议（编号或协议名，单选/多选；
    # all=全部；直接回车 / none = 不绑定，仅存储出站，之后再绑才生成节点）。
    local answer="" picked="" token
    printf '出站 %s 绑定哪条入站？（单选或多选，编号或协议名，逗号或空格分隔；all=全部已启用协议；直接回车=不绑定，仅存储这条出站）\n' "$1" >&2
    local protos=() proto
    for proto in $(enabled_protocols); do
        protos+=("${proto}")
    done
    local i
    for i in "${!protos[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${protos[${i}]}" >&2
    done
    while :; do
        printf '输入编号或协议名（如 1 2 或 reality,anytls；回车不绑定）: ' >&2
        read -r answer || true
        answer="$(printf '%s' "${answer}" | tr 'A-Z' 'a-z' | tr ',' ' ')"
        # 去掉首尾空白后判断空/none/all
        local trimmed
        trimmed="$(printf '%s' "${answer}" | tr -d '[:space:]')"
        if [ -z "${trimmed}" ] || [ "${trimmed}" = "none" ]; then
            printf 'none'
            return 0
        fi
        if [ "${trimmed}" = "all" ]; then
            printf 'all'
            return 0
        fi
        picked=""
        local ok=1
        for token in ${answer}; do
            case "${token}" in
                ''|*[!0-9]*)
                    case " ${PROTOCOL_FEATURES} " in
                        *" ${token} "*)
                            if feature_enabled "${token}"; then
                                case ",${picked}," in
                                    *",${token},"*) ;;
                                    *) picked="${picked:+${picked},}${token}" ;;
                                esac
                            else
                                ok=0
                                printf '协议 %s 未启用，不能绑定。\n' "${token}" >&2
                            fi ;;
                        *)
                            ok=0
                            printf '不认识的选项: %s\n' "${token}" >&2 ;;
                    esac ;;
                *)
                    if [ "${token}" -ge 1 ] && [ "${token}" -le "${#protos[@]}" ]; then
                        proto="${protos[$((token - 1))]}"
                        case ",${picked}," in
                            *",${proto},"*) ;;
                            *) picked="${picked:+${picked},}${proto}" ;;
                        esac
                    else
                        ok=0
                        printf '编号 %s 超出范围（1-%s）。\n' \
                            "${token}" "${#protos[@]}" >&2
                    fi ;;
            esac
        done
        if [ "${ok}" -eq 1 ] && [ -n "${picked}" ]; then
            printf '%s' "${picked}"
            return 0
        fi
        printf '输入不合法，请重新输入（或直接回车不绑定）。\n' >&2
    done
}

PROMPT_OB_NAME=""
PROMPT_OB_FILE=""
PROMPT_OB_TYPE=""
PROMPT_OB_SEQ=0
prompt_one_outbound() {
    # 交互输入一条自定义出站：节点链接 / outbound JSON 文件路径 /
    # 直接粘贴 JSON。$1 可选固定出站名（编辑出站时传，不再问名）。
    # 成功：PROMPT_OB_NAME/FILE/TYPE 置好，返回 0。
    # 回车跳过这条：返回 1。输入不合法：报错后重输（可回车跳过），不中断。
    local fixed_name="${1:-}"
    PROMPT_OB_NAME="" PROMPT_OB_FILE="" PROMPT_OB_TYPE=""
    make_tmp
    local input="" file="" suggested="" otype=""
    PROMPT_OB_SEQ=$((PROMPT_OB_SEQ + 1))
    while :; do
        printf '节点链接（ss://、socks5://、http://、https:// 代理）或 outbound JSON 文件路径；直接粘贴 JSON 以 { 开头；回车跳过这条: ' >&2
        read -r input || true
        input="$(printf '%s' "${input}" \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        if [ -z "${input}" ]; then
            return 1
        fi
        suggested=""
        case "${input}" in
            '{'*)
                file="${TMP_DIR}/prompt-outbound-$$-${PROMPT_OB_SEQ}.json"
                printf '%s\n' "${input}" > "${file}"
                # 单行不完整时继续读到空行（多行粘贴）
                if ! jq -e . "${file}" >/dev/null 2>&1; then
                    printf '继续粘贴 JSON（空行结束）:\n' >&2
                    local line
                    while IFS= read -r line; do
                        [ -n "${line}" ] || break
                        printf '%s\n' "${line}" >> "${file}"
                    done
                fi
                ;;
            *://*)
                file="${TMP_DIR}/prompt-outbound-$$-${PROMPT_OB_SEQ}.json"
                if ! parse_outbound_link "${input}" "${file}"; then
                    printf '链接解析失败，请重输（或回车跳过这条）。\n' >&2
                    continue
                fi
                suggested="${LINK_OUTBOUND_NAME}"
                ;;
            *)
                if [ -r "${input}" ]; then
                    file="${input}"
                else
                    printf '既不是节点链接/JSON，也读不到文件: %s。请重输（或回车跳过这条）。\n' \
                        "${input}" >&2
                    continue
                fi
                ;;
        esac
        otype="$(validate_outbound_json "${file}" 2>&1)" || {
            printf '%s\n请重输（或回车跳过这条）。\n' "${otype}" >&2
            continue
        }
        # 定出站名：固定名 > 链接 #名称清洗结果 > 自动 relay-N，均可改。
        if [ -n "${fixed_name}" ]; then
            PROMPT_OB_NAME="${fixed_name}"
        else
            [ -n "${suggested}" ] || suggested="$(auto_outbound_name)"
            local name=""
            while :; do
                printf '出站名 [%s]: ' "${suggested}" >&2
                read -r name || true
                [ -n "${name}" ] || name="${suggested}"
                if ! validate_outbound_name "${name}"; then
                    printf '出站名不合法（1-32 位字母/数字/连字符/下划线，不能是 direct），请改名。\n' >&2
                    continue
                fi
                if outbound_name_taken "${name}"; then
                    printf '出站名 %s 已存在，请改名。\n' "${name}" >&2
                    suggested="$(auto_outbound_name)"
                    continue
                fi
                break
            done
            PROMPT_OB_NAME="${name}"
        fi
        PROMPT_OB_FILE="${file}"
        PROMPT_OB_TYPE="${otype}"
        return 0
    done
}

prompt_outbounds_interactive() {
    # 安装时自定义出站：先问有无；没有全部 direct 跳过。
    # 有则逐条输入节点链接或 outbound JSON，回车后问绑定哪条入站
    # （单选/多选/回车不选=只存储），可循环添加多条。
    PENDING_OUTBOUND_NAMES=()
    PENDING_OUTBOUND_FILES=()
    PENDING_OUTBOUND_BINDINGS=()
    make_tmp
    if ! ask_yes_no "是否有自定义出站（中转）？（没有则全部 direct 出站）" n; then
        log "无自定义出站，全部节点 direct 出站（装好后可在修改菜单添加）。"
        return 0
    fi
    while :; do
        if prompt_one_outbound; then
            local name="${PROMPT_OB_NAME}" file="${PROMPT_OB_FILE}"
            local otype="${PROMPT_OB_TYPE}" bindings=""
            bindings="$(prompt_bindings "${name}")"
            PENDING_OUTBOUND_NAMES+=("${name}")
            PENDING_OUTBOUND_FILES+=("${file}")
            PENDING_OUTBOUND_BINDINGS+=("${bindings}")
            log "已记录出站 ${name}（${otype}，绑定 $([ "${bindings}" = "none" ] && printf '未绑定（仅存储）' || printf '%s' "${bindings}")；$(outbound_udp_note "${otype}")）"
        else
            log "已跳过这条出站。"
        fi
        ask_yes_no "再添加一条自定义出站？" n || break
    done
}

interactive_install_input() {
    reset_cfg
    # 1) 提前输入 CF API 并列域名
    local have_token=0
    if prompt_token_and_zones; then
        have_token=1
        if ask_yes_no "伪装站和 CDN 用同一主域名？" y; then
            CFG_ZONE="$(choose_zone "")"
            CFG_CAMO_ZONE="${CFG_ZONE}"
            CFG_SEPARATE_CAMO_ZONE=0
        else
            CFG_ZONE="$(choose_zone "CDN ")"
            CFG_CAMO_ZONE="$(choose_zone "伪装站 ")"
            CFG_SEPARATE_CAMO_ZONE=1
            [ "${CFG_ZONE}" != "${CFG_CAMO_ZONE}" ] \
                || die "伪装站与 CDN 选了同一个主域名 ${CFG_ZONE}，分开签证书无意义。已退出，未写入任何文件。"
        fi
    fi
    # 2) 选协议（默认全不选）
    prompt_features_interactive
    if needs_cf_cert && [ "${have_token}" -ne 1 ]; then
        log "所选功能需要域名证书，补输入 Cloudflare API。"
        prompt_token_and_zones \
            || die "未输入 Token 且所选功能需要域名，已退出，未写入任何文件。"
        if ask_yes_no "伪装站和 CDN 用同一主域名？" y; then
            CFG_ZONE="$(choose_zone "")"
            CFG_CAMO_ZONE="${CFG_ZONE}"
            CFG_SEPARATE_CAMO_ZONE=0
        else
            CFG_ZONE="$(choose_zone "CDN ")"
            CFG_CAMO_ZONE="$(choose_zone "伪装站 ")"
            CFG_SEPARATE_CAMO_ZONE=1
        fi
    fi
    # 3) 按协议收集输入（前缀）。AnyTLS/Hy2 的 TLS 用伪装域名，无节点域名。
    if feature_enabled cdn; then
        CFG_CDN_PREFIX="$(prompt_prefix "CDN" "${CFG_ZONE}" "cdn")"
        local origin_answer=""
        printf 'CDN 回源端口（任意未占用端口，回车随机）: '
        read -r origin_answer || true
        CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${origin_answer}")"
    fi
    if feature_enabled camo; then
        prompt_camo_prefix "${CFG_CAMO_ZONE}"
    fi
    if feature_enabled reality; then
        while :; do
            printf 'Reality 域名（完整域名，你自己选；脚本不扫描、能不能用导入节点实测）: '
            read -r CFG_REALITY_TARGET || true
            CFG_REALITY_TARGET="$(normalize_domain "${CFG_REALITY_TARGET}")"
            if validate_hostname "${CFG_REALITY_TARGET}"; then
                break
            fi
            printf '域名不合法，请重输。\n'
        done
    fi
    local port_answer=""
    printf '主端口（Reality/伪装站/CDN 回源）[%s]: ' "${DEFAULT_PORT}"
    read -r port_answer || true
    [ -n "${port_answer}" ] && CFG_PORT="${port_answer}"
    validate_port "${CFG_PORT}" || die "主端口不合法: ${CFG_PORT}"
    if feature_enabled anytls; then
        local anytls_answer=""
        printf 'AnyTLS 独立端口 [%s]: ' "${DEFAULT_ANYTLS_PORT}"
        read -r anytls_answer || true
        [ -n "${anytls_answer}" ] && CFG_ANYTLS_PORT="${anytls_answer}"
        validate_port "${CFG_ANYTLS_PORT}" \
            || die "AnyTLS 端口不合法: ${CFG_ANYTLS_PORT}"
    fi
    if feature_enabled ss2022; then
        local ss_answer=""
        printf 'SS2022 端口（回车随机 20000-59999）: '
        read -r ss_answer || true
        if [ -n "${ss_answer}" ]; then
            validate_port "${ss_answer}" || die "SS2022 端口不合法: ${ss_answer}"
            CFG_SS_PORT="${ss_answer}"
        fi
        printf 'SS2022 只允许哪个入口 IP 连接（回车不限制）: '
        read -r CFG_SS_ALLOW_IP || true
        if [ -n "${CFG_SS_ALLOW_IP}" ] \
            && ! validate_ipv4 "${CFG_SS_ALLOW_IP}" \
            && ! validate_ipv6 "${CFG_SS_ALLOW_IP}"; then
            die "入口 IP 不合法: ${CFG_SS_ALLOW_IP}"
        fi
    fi
    # 节点名前缀选项式询问：1 自动生成国家-公司名首词（多台 VPS
    # 导入时可区分）/ 2 自定义 / 3 无前缀，回车默认 1。
    prompt_node_name_prefix_install
    derive_domains
    validate_cfg_domains
    # 4) 权限探针 + DNS 冲突提前查
    if needs_cf_cert; then
        probe_selected_zones_or_retry
        derive_domains
        validate_cfg_domains
        feature_enabled cdn && cf_check_dns_conflicts "${CFG_ZONE_ID}" \
            "${CFG_CDN_DOMAIN}"
        if separate_camo_zone; then
            cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
        elif feature_enabled camo; then
            cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
        fi
    fi
    # 5) 可选多条中转出站
    prompt_outbounds_interactive
    # 6) 可选 WARP 域名分流（默认不启用；ZT token 注册前才问）
    prompt_warp_install
}

install_summary_and_confirm() {
    log "将安装 singbox-lite（全二进制），功能: ${CFG_FEATURES}"
    log "  节点名前缀: ${CFG_NODE_NAME_PREFIX:-（无）}"
    feature_enabled reality && log "  Reality: ${CFG_PORT}/TCP，SNI=${CFG_REALITY_TARGET}（用户输入）"
    feature_enabled anytls && log "  AnyTLS: TCP ${CFG_ANYTLS_PORT} 独立端口，TLS SNI=${CFG_CAMO_DOMAIN}（伪装域名证书）"
    feature_enabled hy2 && log "  Hysteria2: UDP ${CFG_PORT}（正规证书，混淆 $([ "${CFG_HY2_OBFS}" = "1" ] && printf '开' || printf '关')）"
    feature_enabled cdn && log "  CDN: ${CFG_CDN_DOMAIN} 橙云回源端口 ${CFG_CDN_ORIGIN_PORT}，客户端 ${CFG_CDN_PREFERRED_DOMAIN}:443"
    feature_enabled ss2022 && log "  SS2022: TCP+UDP ${CFG_SS_PORT:-随机}（中转站用）"
    feature_enabled camo && log "  伪装站: https://${CFG_CAMO_DOMAIN}/（${CFG_CAMO_COMPANY:-公司}内部门户页，前缀 ${CFG_CAMO_PREFIX}）"
    needs_cf_cert && log "  主域名: ${CFG_ZONE}；伪装主域名: ${CFG_CAMO_ZONE}$(separate_camo_cert && printf '（证书分开签）')"
    if feature_enabled camo; then
        if [ "$(domain_proxied)" = "true" ]; then
            log "  伪装域名: 橙云（proxied），zone SSL 将设为 Full (Strict)"
        else
            warn "主端口 ${CFG_PORT} 非 443（CF 代理回源端口受限），伪装域名保持灰云。"
        fi
    fi
    if [ "${CFG_WARP_ENABLED}" = "1" ]; then
        log "  WARP: $(warp_mode_display)${CFG_WARP_ORG:+（组织 ${CFG_WARP_ORG}）}，direct 用户分流域名 ${CFG_WARP_DOMAINS}（注册失败不阻断，可后补 rebuild）"
    else
        log "  WARP: 不启用"
    fi
    local i
    for i in "${!PENDING_OUTBOUND_NAMES[@]}"; do
        log "  中转出站 ${PENDING_OUTBOUND_NAMES[${i}]} 绑定: $([ "${PENDING_OUTBOUND_BINDINGS[${i}]}" = "none" ] && printf '未绑定（仅存储）' || printf '%s' "${PENDING_OUTBOUND_BINDINGS[${i}]}")"
    done
    confirm "确认安装？"
}

cmd_install() {
    local arch
    arch="$(preflight)"
    case "$(install_state)" in
        installed)
            die "已经安装过了。运行 singbox 进菜单（1 查看现有节点），或 $0 show / update / uninstall。" ;;
        partial)
            die "检测到残缺安装。运行 singbox 选择修复或卸载清理，或先 $0 uninstall 再 install。" ;;
    esac
    local interactive=0
    if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] && [ -z "${WITH_FEATURES}" ]; then
        interactive=1
    fi
    INSTALL_INTERACTIVE="${interactive}"
    if [ "${interactive}" -eq 1 ]; then
        interactive_install_input
    else
        load_input
        parse_cli_outbound_specs
        if needs_cf_cert; then
            cf_verify_token \
                || die "Cloudflare Token 验证失败：可能无效/过期，或缺 Zone Read 权限。"
            cf_list_zones >/dev/null \
                || die "列出 Cloudflare 域名失败：Token 可能缺 Zone Read 权限。"
            CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
            local need_origin=0
            feature_enabled cdn && need_origin=1
            if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
                die "主域名 ${CFG_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。请给 Token 补上该权限后重试。"
            fi
            [ -n "${CF_OPTIONAL_MISSING}" ] \
                && warn "可选权限缺失（不阻断）: ${CF_OPTIONAL_MISSING}"
            if separate_camo_zone; then
                CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                if ! cf_probe_zone "${CFG_CAMO_ZONE_ID}" 0; then
                    die "伪装主域名 ${CFG_CAMO_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
                fi
            fi
            feature_enabled cdn && cf_check_dns_conflicts "${CFG_ZONE_ID}" \
                "${CFG_CDN_DOMAIN}"
            if separate_camo_zone; then
                cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
            elif feature_enabled camo; then
                cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
            fi
        fi
    fi

    # 公网 IP（节点地址输出 + DNS 记录）
    CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
    CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
    if [ -z "${CFG_PUBLIC_IPV4}" ] && [ -z "${CFG_PUBLIC_IPV6}" ]; then
        if [ "${interactive}" -eq 1 ]; then
            warn "探测不到公网 IP（可能在 NAT 后）。"
            printf '手动输入公网 IPv4（回车跳过）: '
            read -r CFG_PUBLIC_IPV4 || true
            printf '手动输入公网 IPv6（回车跳过）: '
            read -r CFG_PUBLIC_IPV6 || true
        fi
    fi
    [ -z "${CFG_PUBLIC_IPV4}" ] || validate_ipv4 "${CFG_PUBLIC_IPV4}" \
        || die "公网 IPv4 不合法: ${CFG_PUBLIC_IPV4}"
    [ -z "${CFG_PUBLIC_IPV6}" ] || validate_ipv6 "${CFG_PUBLIC_IPV6}" \
        || die "公网 IPv6 不合法: ${CFG_PUBLIC_IPV6}"
    if needs_cf_cert && [ -z "${CFG_PUBLIC_IPV4}" ] && [ -z "${CFG_PUBLIC_IPV6}" ]; then
        die "探测不到公网 IP，无法建 DNS 记录。用 PUBLIC_IPV4/PUBLIC_IPV6 手动指定后重试。"
    fi
    # 未指定节点名前缀时自动生成国家-公司名首词（存量安装不走这里，不改名）
    if [ "${CFG_NODE_NAME_PREFIX_SET}" -ne 1 ]; then
        CFG_NODE_NAME_PREFIX="$(auto_node_name_prefix)"
        CFG_NODE_NAME_PREFIX_SET=1
        [ -n "${CFG_NODE_NAME_PREFIX}" ] \
            && log "节点名前缀自动生成: ${CFG_NODE_NAME_PREFIX}（修改菜单可改）"
    fi
    [ -n "${CFG_PUBLIC_IPV4}" ] && log "公网 IPv4: ${CFG_PUBLIC_IPV4}"
    [ -n "${CFG_PUBLIC_IPV6}" ] && log "公网 IPv6: ${CFG_PUBLIC_IPV6}"
    validate_cfg_domains

    make_tmp
    trap on_exit_trap EXIT INT TERM
    prepare_secrets "${BIN_PATH}"
    install_summary_and_confirm
    ensure_apt_deps
    check_install_ports
    download_singbox "${arch}" "${TMP_DIR}/sing-box"
    CFG_VERSION="${DOWNLOADED_VERSION}"
    prepare_secrets "${TMP_DIR}/sing-box"

    # Cloudflare 外部副作用（DNS / Origin Rule / SSL 模式）
    if needs_cf_cert; then
        [ -n "${CFG_ZONE_ID}" ] || CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        if feature_enabled cdn; then
            cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" true
        fi
        if feature_enabled camo; then
            if separate_camo_zone; then
                [ -n "${CFG_CAMO_ZONE_ID}" ] \
                    || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_upsert_domain_ips "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            else
                cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            fi
        fi
        cf_ensure_ssl_strict_for_proxied
        if feature_enabled cdn; then
            cf_set_cdn_rules "${CFG_ZONE_ID}"
        fi
    fi

    INSTALL_ARMED=1
    if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin \
            "${SERVICE_USER}" || die "创建系统用户 ${SERVICE_USER} 失败。"
        CREATED_USER=1
        CFG_USER_CREATED=1
    fi
    mkdir -p "${OPT_DIR}/bin" "${ETC_DIR}" "${OUTBOUNDS_DIR}" \
        "${CREDENTIALS_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" \
        "${UNIT_DIR}" "${PREFIX}/run" "$(dirname "${SHORTCUT_PATH}")"
    ensure_etc_perms
    chmod 700 "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
    chmod 755 "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}"
    chown "${SERVICE_USER}:${SERVICE_USER}" "${LOG_DIR}" "${CACHE_DIR}" 2>/dev/null || true
    install -m 0755 "${TMP_DIR}/sing-box" "${BIN_PATH}"
    local self_path
    self_path="$(readlink -f "$0")"
    if [ "${self_path}" != "${OPT_DIR}/install.sh" ]; then
        install -m 0700 "${self_path}" "${OPT_DIR}/install.sh"
    else
        chmod 0700 "${OPT_DIR}/install.sh"
    fi
    ln -sfn "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}"

    if needs_cf_cert; then
        ensure_acme
        issue_certs
    fi
    gen_credentials direct all
    install_pending_outbounds
    # WARP 注册放在二进制就位后（WG 密钥优先 sing-box 生成；ZT token
    # 此时才问，避开 60 秒过期）。失败只标记未就绪，不阻断安装。
    if [ "${CFG_WARP_ENABLED}" = "1" ]; then
        if ! warp_attempt_register "${INSTALL_INTERACTIVE}"; then
            warn "WARP 注册未成功，安装继续：装好后运行 singbox warp rebuild 重试，或 singbox warp disable 关闭。"
        fi
    fi
    ensure_singbox_key_perms
    write_singbox_config "${CONFIG_PATH}"
    chown "${SERVICE_USER}:${SERVICE_USER}" "${CONFIG_PATH}"
    chmod 600 "${CONFIG_PATH}"
    if needs_nginx; then
        write_nginx_config "${NGINX_CONF}"
        chmod 644 "${NGINX_CONF}"
        if feature_enabled camo || feature_enabled cdn; then
            write_camo_site "${WEB_ROOT}"
        fi
    fi
    write_units
    local fw_auto="${FIREWALL_AUTO_CLI:-$(input_value FIREWALL_AUTO)}"
    apply_firewall_rules "${fw_auto:-0}"
    write_env_file

    log "校验配置..."
    if needs_nginx; then
        /usr/sbin/nginx -t -c "${NGINX_CONF}" -q \
            || die "nginx 配置校验失败（nginx -t），已回滚。"
    fi
    "${BIN_PATH}" check -c "${CONFIG_PATH}" \
        || die "sing-box 配置校验失败（sing-box check），已回滚。"
    if command -v runuser >/dev/null 2>&1 && [ -z "${PREFIX}" ]; then
        runuser -u "${SERVICE_USER}" -- "${BIN_PATH}" check -c "${CONFIG_PATH}" \
            || die "以服务用户 ${SERVICE_USER} 身份校验配置失败（多半是文件权限），已回滚。"
    fi
    systemctl daemon-reload
    local units_to_enable=(singbox-lite.service)
    needs_nginx && units_to_enable+=(singbox-lite-nginx.service)
    needs_cf_cert && units_to_enable+=(singbox-lite-ddns.timer singbox-lite-renew.timer)
    systemctl enable "${units_to_enable[@]}" >/dev/null 2>&1 || true
    systemctl reset-failed singbox-lite.service singbox-lite-nginx.service \
        >/dev/null 2>&1 || true
    systemctl start "${units_to_enable[@]}" >/dev/null \
        || die "启动服务失败。服务状态: singbox-lite=$(service_state singbox-lite.service)。用 systemctl status singbox-lite 查看原因。"
    wait_service_active singbox-lite.service \
        || die "singbox-lite.service 未能保持运行（状态: $(service_state singbox-lite.service)）。用 journalctl -u singbox-lite 查看日志。"
    if needs_nginx; then
        wait_service_active singbox-lite-nginx.service \
            || die "singbox-lite-nginx.service 未能保持运行（状态: $(service_state singbox-lite-nginx.service)）。用 journalctl -u singbox-lite-nginx 查看日志。"
    fi
    if feature_enabled camo; then
        local camo_cert="${CERT_PATH}"
        separate_camo_cert && camo_cert="${CAMO_CERT_PATH}"
        if curl -fsS --noproxy '*' --cacert "${camo_cert}" \
            --resolve "${CFG_CAMO_DOMAIN}:${CFG_PORT}:127.0.0.1" \
            "https://${CFG_CAMO_DOMAIN}:${CFG_PORT}/" >/dev/null 2>&1; then
            log "自检通过: 伪装站 https://${CFG_CAMO_DOMAIN}/ 本机可达且证书有效。"
        else
            warn "自检未通过: 本机访问伪装站失败。服务已启动，请检查 journalctl -u singbox-lite-nginx 与防火墙/安全组。"
        fi
    fi
    INSTALL_OK=1
    save_client_info
    log ""
    log "安装完成。sing-box ${CFG_VERSION}，功能: ${CFG_FEATURES}。以后运行 singbox 进菜单。"
    print_client_info
    firewall_reminder
    offer_test_nodes
}

# ---------- 出站管理 ----------

require_installed() {
    require_root
    require_systemd
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
}

cmd_show() {
    # $1: 空/links（默认）| yaml | outbound | all
    local mode="${1:-links}"
    case "${mode}" in
        links|yaml|outbound|all) ;;
        *) die "用法: $0 show [links|yaml|outbound|all]" ;;
    esac
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        status_summary
    fi
    print_client_info "${mode}"
    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        firewall_reminder
    fi
}

cmd_status() {
    # 独立状态命令：与交互菜单顶部状态摘要一致，非交互可用，不进菜单
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    status_summary
}

# ---------- 健康自检 / 节点自测 / 日志 ----------
# doctor 与 test-nodes 只读：临时客户端配置写在 mktemp 目录（0600），
# 测完删除；输出只报节点名、出口 IP 与耗时，不回显任何凭据。

DOCTOR_PASS=0
DOCTOR_WARN=0
DOCTOR_FAIL=0

doctor_report() {
    # $1 pass|warn|fail, $2 项目, $3 详情
    case "$1" in
        pass) DOCTOR_PASS=$((DOCTOR_PASS + 1)); printf '✓ %s：%s\n' "$2" "$3" ;;
        warn) DOCTOR_WARN=$((DOCTOR_WARN + 1)); printf '⚠ %s：%s\n' "$2" "$3" ;;
        *)    DOCTOR_FAIL=$((DOCTOR_FAIL + 1)); printf '✗ %s：%s\n' "$2" "$3" ;;
    esac
}

doctor_service() {
    # $1 unit, $2 显示名, $3 是否必需（1/0）
    local state
    state="$(systemctl is-active "$1" 2>/dev/null || printf '未知')"
    if [ "${state}" = "active" ]; then
        doctor_report pass "$2" "active"
    elif [ "$3" = "1" ]; then
        doctor_report fail "$2" "状态 ${state}（journalctl -u $1 查看）"
    else
        doctor_report pass "$2" "未启用（当前功能不需要）"
    fi
}

doctor_port() {
    # $1 tcp|udp, $2 端口, $3 显示名
    if [ -z "$2" ]; then
        doctor_report fail "$3" "端口未配置"
    elif [ "$1" = "udp" ]; then
        if udp_port_in_use "$2"; then
            doctor_report pass "$3" "$2/UDP 监听中"
        else
            doctor_report fail "$3" "$2/UDP 未监听"
        fi
    elif port_in_use "$2"; then
        doctor_report pass "$3" "$2/TCP 监听中"
    else
        doctor_report fail "$3" "$2/TCP 未监听"
    fi
}

doctor_cert() {
    # $1 证书路径, $2 显示名
    local end epoch now days
    if [ ! -f "$1" ]; then
        doctor_report fail "$2" "证书文件不存在: $1"
        return 0
    fi
    end="$(cert_enddate "$1")"
    epoch="$(date -d "${end}" +%s 2>/dev/null || printf '')"
    if [ -z "${epoch}" ]; then
        doctor_report fail "$2" "无法解析到期时间（${end:-未知}）"
        return 0
    fi
    now="$(date +%s)"
    days=$(( (epoch - now) / 86400 ))
    if [ "${days}" -lt 0 ]; then
        doctor_report fail "$2" "已过期（${end}）"
    elif [ "${days}" -le 30 ]; then
        doctor_report warn "$2" "剩余 ${days} 天（${end}），续期定时器应自动处理"
    else
        doctor_report pass "$2" "剩余 ${days} 天（${end}）"
    fi
}

doctor_status_file() {
    # $1 状态文件, $2 显示名, $3 是否必需
    local content mtime age
    if [ "$3" != "1" ]; then
        doctor_report pass "$2" "未启用（当前功能不需要）"
        return 0
    fi
    if [ ! -f "$1" ]; then
        doctor_report warn "$2" "暂无记录（定时器尚未运行）"
        return 0
    fi
    content="$(cat "$1" 2>/dev/null || true)"
    mtime="$(stat -c %Y "$1" 2>/dev/null || printf '0')"
    age=$(( $(date +%s) - mtime ))
    case "${content}" in
        *失败*) doctor_report fail "$2" "${content}" ;;
        *)
            if [ "${age}" -gt 172800 ]; then
                doctor_report warn "$2" "上次记录超过 2 天：${content}"
            else
                doctor_report pass "$2" "${content}"
            fi
            ;;
    esac
}

doctor_cf_zone_id() {
    # $1 zone 名；只读查询，失败返回空（不 die，doctor 继续其它项）
    local resp
    resp="$(cf_api_raw GET "/zones?name=$(url_encode "$1")" 2>/dev/null)" || return 1
    printf '%s' "${resp}" | jq -r '.result[0].id // empty' 2>/dev/null
}

doctor_yellow_cloud_one() {
    # $1 域名, $2 zone 名, $3 期望 proxied(true/false), $4 显示名
    local zone_id resp records total proxied_count
    zone_id="$(doctor_cf_zone_id "$2")"
    if [ -z "${zone_id}" ]; then
        doctor_report warn "$4黄云" "查不到 zone $2，无法核实"
        return 0
    fi
    resp="$(cf_api_raw GET "/zones/${zone_id}/dns_records?name=$(url_encode "$1")&per_page=100" 2>/dev/null)" || {
        doctor_report warn "$4黄云" "Cloudflare API 查询失败，无法核实"
        return 0
    }
    records="$(printf '%s' "${resp}" | jq -c '[.result[] | select(.type == "A" or .type == "AAAA")]' 2>/dev/null || printf '[]')"
    total="$(printf '%s' "${records}" | jq 'length' 2>/dev/null || printf '0')"
    proxied_count="$(printf '%s' "${records}" | jq '[.[] | select(.proxied == true)] | length' 2>/dev/null || printf '0')"
    if [ "${total}" = "0" ]; then
        doctor_report fail "$4黄云" "${1} 没有 A/AAAA 记录"
    elif [ "$3" = "true" ] && [ "${proxied_count}" = "${total}" ]; then
        doctor_report pass "$4黄云" "${1} 已橙云（${total} 条记录）"
    elif [ "$3" = "false" ] && [ "${proxied_count}" = "0" ]; then
        doctor_report pass "$4黄云" "${1} 灰云（主端口非 443 时为预期）"
    else
        doctor_report warn "$4黄云" "${1} proxied 状态与预期不一致（橙云 ${proxied_count}/${total}，期望 $3），运行 singbox ddns 同步"
    fi
}

doctor_yellow_cloud() {
    if ! needs_cf_cert; then
        doctor_report pass "黄云状态" "无域名功能，不需要"
        return 0
    fi
    if [ -z "${CFG_TOKEN}" ]; then
        doctor_report warn "黄云状态" "无 Cloudflare Token，无法核实"
        return 0
    fi
    if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ]; then
        local camo_zone="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
        doctor_yellow_cloud_one "${CFG_CAMO_DOMAIN}" "${camo_zone}" \
            "$(domain_proxied)" "伪装域名"
    fi
    if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
        doctor_yellow_cloud_one "${CFG_CDN_DOMAIN}" "${CFG_ZONE}" "true" "CDN 域名"
    fi
}

ip_query_via_socks() {
    # $1 本地 socks 端口；依次试多个 IP 查询服务，输出出口 IP。
    local port="$1" url ip
    for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        # 必须走 socks5-hostname 远程解析；不能带 --noproxy '*'（会绕过
        # SOCKS 直连、出口恒为本机 IP 造成假阳性），并清掉 no_proxy 环境
        # 变量防止目标域名被判为直连。
        ip="$(unset no_proxy NO_PROXY; curl -fsS \
            --socks5-hostname "127.0.0.1:${port}" \
            --connect-timeout 3 --max-time "${SINGBOX_LITE_TEST_TIMEOUT:-8}" \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv4 "${ip}" || validate_ipv6 "${ip}"; then
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}

run_temp_singbox_client() {
    # $1 客户端配置路径, $2 socks 端口。启动临时 sing-box 客户端，
    # 等 socks 监听后查出口 IP；输出 IP。无论成败都杀掉临时进程。
    local config="$1" port="$2" pid="" i=0 ip=""
    [ -x "${BIN_PATH}" ] || return 1
    "${BIN_PATH}" check -c "${config}" >/dev/null 2>&1 || return 1
    "${BIN_PATH}" run -c "${config}" >/dev/null 2>&1 &
    pid=$!
    while [ "${i}" -lt 25 ]; do
        kill -0 "${pid}" 2>/dev/null || break
        port_in_use "${port}" && break
        i=$((i + 1)); sleep 0.2
    done
    if kill -0 "${pid}" 2>/dev/null && port_in_use "${port}"; then
        ip="$(ip_query_via_socks "${port}" || true)"
    fi
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
    [ -n "${ip}" ] || return 1
    printf '%s' "${ip}"
}

warp_egress_ip() {
    # 经 WARP endpoint 查出口 IP（临时客户端，只读）。输出 IP 或失败。
    make_tmp
    local dir port config
    dir="$(mktemp -d "${TMP_DIR}/warp-doctor.XXXXXX")" || return 1
    chmod 700 "${dir}"
    port="$(pick_free_port 20000 59999 tcp)" || { rm -rf "${dir}"; return 1; }
    config="${dir}/client.json"
    cat > "${config}" <<EOF
{
  "log": { "level": "error" },
  "inbounds": [
    { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": ${port} }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "endpoints": [
    $(warp_endpoint_json)
  ],
  "route": { "final": "warp" }
}
EOF
    chmod 600 "${config}"
    local ip
    ip="$(run_temp_singbox_client "${config}" "${port}" || true)"
    rm -rf "${dir}"
    [ -n "${ip}" ] || return 1
    printf '%s' "${ip}"
}

doctor_warp() {
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        doctor_report pass "WARP" "未启用（可选功能）"
        return 0
    fi
    if ! warp_active; then
        doctor_report fail "WARP" "已启用但未就绪（凭据缺失或注册未成功，运行 singbox warp rebuild）"
        return 0
    fi
    local ip
    ip="$(warp_egress_ip || true)"
    if [ -n "${ip}" ]; then
        doctor_report pass "WARP" "$(warp_mode_display) 出口连通，出口 IP ${ip}，分流域名 $(warp_domain_count) 个"
    else
        doctor_report fail "WARP" "$(warp_mode_display) 出口不通（握手/出口查询失败，可运行 singbox warp rebuild 重新注册）"
    fi
}

doctor_resources() {
    local avail_kb total_kb pct mem_kb
    avail_kb="$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')"
    total_kb="$(df -Pk / 2>/dev/null | awk 'NR==2 {print $2}')"
    case "${avail_kb}" in ''|*[!0-9]*) avail_kb=0 ;; esac
    case "${total_kb}" in ''|*[!0-9]*|0) total_kb=1 ;; esac
    pct=$((avail_kb * 100 / total_kb))
    if [ "${avail_kb}" -lt 512000 ]; then
        doctor_report fail "磁盘" "根分区剩余 $((avail_kb / 1024))MB（${pct}%），过低"
    elif [ "${avail_kb}" -lt 2097152 ]; then
        doctor_report warn "磁盘" "根分区剩余 $((avail_kb / 1024))MB（${pct}%）"
    else
        doctor_report pass "磁盘" "根分区剩余 $((avail_kb / 1024))MB（${pct}%）"
    fi
    mem_kb="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || printf '0')"
    case "${mem_kb}" in ''|*[!0-9]*) mem_kb=0 ;; esac
    if [ "${mem_kb}" -lt 51200 ]; then
        doctor_report fail "内存" "可用 $((mem_kb / 1024))MB，过低"
    elif [ "${mem_kb}" -lt 153600 ]; then
        doctor_report warn "内存" "可用 $((mem_kb / 1024))MB，偏紧"
    else
        doctor_report pass "内存" "可用 $((mem_kb / 1024))MB"
    fi
}

doctor_run() {
    DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
    printf 'singbox-lite 健康自检（只读）\n'
    doctor_service singbox-lite.service "sing-box 服务" 1
    if needs_nginx; then
        doctor_service singbox-lite-nginx.service "nginx 服务" 1
    else
        doctor_service singbox-lite-nginx.service "nginx 服务" 0
    fi
    if needs_cf_cert; then
        doctor_service singbox-lite-ddns.timer "DDNS 定时器" 1
        doctor_service singbox-lite-renew.timer "续期定时器" 1
    else
        doctor_service singbox-lite-ddns.timer "DDNS 定时器" 0
        doctor_service singbox-lite-renew.timer "续期定时器" 0
    fi
    if needs_nginx; then
        doctor_port tcp "${CFG_PORT}" "主端口（SNI 分流）"
    fi
    feature_enabled anytls && doctor_port tcp "${CFG_ANYTLS_PORT}" "AnyTLS 端口"
    feature_enabled hy2 && doctor_port udp "${CFG_PORT}" "Hy2 端口"
    if feature_enabled cdn; then
        doctor_port tcp "${CFG_CDN_ORIGIN_PORT}" "CDN 回源端口"
    fi
    if feature_enabled ss2022; then
        doctor_port tcp "${CFG_SS_PORT}" "SS2022 端口 TCP"
        doctor_port udp "${CFG_SS_PORT}" "SS2022 端口 UDP"
    fi
    feature_enabled camo && doctor_port tcp "${HTTP_PORT}" "HTTP 跳转端口"
    if needs_cf_cert; then
        doctor_cert "${CERT_PATH}" "主证书"
        if separate_camo_cert; then
            doctor_cert "${CAMO_CERT_PATH}" "伪装证书"
        fi
    else
        doctor_report pass "证书" "无域名功能，不需要"
    fi
    if needs_cf_cert; then
        doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 1
        doctor_status_file "${RENEW_STATUS_PATH}" "续期最近结果" 1
    else
        doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 0
    fi
    doctor_yellow_cloud
    if feature_enabled camo; then
        local code
        code="$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 8 \
            --cacert "$(camo_cert_path)" \
            --resolve "${CFG_CAMO_DOMAIN}:${CFG_PORT}:127.0.0.1" \
            -o /dev/null -w '%{http_code}' \
            "https://${CFG_CAMO_DOMAIN}:${CFG_PORT}/" 2>/dev/null || printf '000')"
        if [ "${code}" = "200" ]; then
            doctor_report pass "伪装站" "本地 HTTPS 200（${CFG_CAMO_DOMAIN}）"
        else
            doctor_report fail "伪装站" "本地 HTTPS 返回 ${code}（期望 200）"
        fi
    else
        doctor_report pass "伪装站" "未启用"
    fi
    doctor_warp
    doctor_resources
    printf '汇总: ✓ %d 项，⚠ %d 项，✗ %d 项\n' \
        "${DOCTOR_PASS}" "${DOCTOR_WARN}" "${DOCTOR_FAIL}"
    [ "${DOCTOR_FAIL}" -eq 0 ]
}

cmd_doctor() {
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    doctor_run
}

node_client_outbound_json() {
    # $1 协议, $2 出站名, $3 服务器地址。输出 sing-box 客户端 outbound
    # JSON（tag=proxy）。含凭据，调用方必须写入 0600 临时文件、不回显。
    local proto="$1" name="$2" addr="$3"
    case "${proto}" in
        reality)
            cat <<EOF
{
  "type": "vless", "tag": "proxy",
  "server": "$(json_escape "${addr}")", "server_port": ${CFG_PORT},
  "uuid": "$(json_escape "$(cred_field "${name}" uuid)")",
  "flow": "xtls-rprx-vision",
  "tls": {
    "enabled": true,
    "server_name": "$(json_escape "${CFG_REALITY_TARGET}")",
    "utls": { "enabled": true, "fingerprint": "chrome" },
    "reality": {
      "enabled": true,
      "public_key": "$(json_escape "${CFG_REALITY_PUBLIC_KEY}")",
      "short_id": "$(json_escape "${CFG_REALITY_SHORT_ID}")"
    }
  }
}
EOF
            ;;
        anytls)
            cat <<EOF
{
  "type": "anytls", "tag": "proxy",
  "server": "$(json_escape "${addr}")", "server_port": ${CFG_ANYTLS_PORT},
  "password": "$(json_escape "$(cred_field "${name}" anytls_password)")",
  "tls": {
    "enabled": true,
    "server_name": "$(json_escape "${CFG_CAMO_DOMAIN}")",
    "utls": { "enabled": true, "fingerprint": "chrome" }
  }
}
EOF
            ;;
        hy2)
            local obfs=""
            if [ "${CFG_HY2_OBFS}" = "1" ] && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
                obfs="\"obfs\": { \"type\": \"salamander\", \"password\": \"$(json_escape "${CFG_HY2_OBFS_PASSWORD}")\" },"
            fi
            cat <<EOF
{
  "type": "hysteria2", "tag": "proxy",
  "server": "$(json_escape "${addr}")", "server_port": ${CFG_PORT},
  "password": "$(json_escape "$(cred_field "${name}" hy2_password)")",
  ${obfs}
  "tls": {
    "enabled": true,
    "server_name": "$(json_escape "${CFG_CAMO_DOMAIN}")"
  }
}
EOF
            ;;
        ss2022)
            cat <<EOF
{
  "type": "shadowsocks", "tag": "proxy",
  "server": "$(json_escape "${addr}")", "server_port": ${CFG_SS_PORT},
  "method": "2022-blake3-aes-128-gcm",
  "password": "$(json_escape "${CFG_SS_SERVER_PSK}:$(cred_field "${name}" ss_user_psk)")"
}
EOF
            ;;
        cdn)
            cat <<EOF
{
  "type": "vless", "tag": "proxy",
  "server": "$(json_escape "${CFG_CDN_PREFERRED_DOMAIN}")", "server_port": 443,
  "uuid": "$(json_escape "$(cred_field "${name}" cdn_uuid)")",
  "tls": {
    "enabled": true,
    "server_name": "$(json_escape "${CFG_CDN_DOMAIN}")",
    "utls": { "enabled": true, "fingerprint": "chrome" }
  },
  "transport": {
    "type": "ws",
    "path": "$(json_escape "${CFG_CDN_PATH}")",
    "headers": { "Host": "$(json_escape "${CFG_CDN_DOMAIN}")" }
  }
}
EOF
            ;;
        *) return 1 ;;
    esac
}

test_one_node() {
    # $1 协议, $2 出站名, $3 地址, $4 节点显示名。
    # 报告一行并返回通/不通；凭据只进 0600 临时配置。
    local proto="$1" name="$2" addr="$3" display="$4"
    local dir port config start end elapsed ip
    make_tmp
    dir="$(mktemp -d "${TMP_DIR}/node-test.XXXXXX")" || return 1
    chmod 700 "${dir}"
    port="$(pick_free_port 20000 59999 tcp)" || { rm -rf "${dir}"; return 1; }
    config="${dir}/client.json"
    {
        printf '{\n  "log": { "level": "error" },\n'
        printf '  "inbounds": [ { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": %s } ],\n' "${port}"
        printf '  "outbounds": [\n'
        node_client_outbound_json "${proto}" "${name}" "${addr}"
        printf '  ],\n  "route": { "final": "proxy" }\n}\n'
    } > "${config}"
    chmod 600 "${config}"
    start="$(date +%s)"
    ip="$(run_temp_singbox_client "${config}" "${port}" || true)"
    end="$(date +%s)"; elapsed=$((end - start))
    rm -rf "${dir}"
    if [ -n "${ip}" ]; then
        printf '✓ %s：通，出口 IP %s，耗时 %ss\n' "${display}" "${ip}" "${elapsed}"
        return 0
    fi
    printf '✗ %s：不通（连接/握手或出口查询失败），耗时 %ss\n' "${display}" "${elapsed}"
    return 1
}

test_nodes_run() {
    # 逐个测节点池每个绑定组合（含 v4/v6 变体与 CDN 优选域名）。
    [ -x "${BIN_PATH}" ] || die "找不到 sing-box 二进制 ${BIN_PATH}，无法自测。"
    local total=0 passed=0 proto name display variants variant suffix addr nname
    printf '节点连通性自测（本机 sing-box 客户端逐个连接，目标为公网 IP 查询服务）\n'
    for proto in reality anytls hy2 ss2022; do
        feature_enabled "${proto}" || continue
        case "${proto}" in
            reality) display="Reality" ;;
            anytls) display="AnyTLS" ;;
            hy2) display="Hy2" ;;
            ss2022) display="SS2022" ;;
        esac
        for name in $(bound_outbounds_for "${proto}"); do
            variants=""
            [ -n "${CFG_PUBLIC_IPV4}" ] && variants="${variants} v4:${CFG_PUBLIC_IPV4}"
            [ -n "${CFG_PUBLIC_IPV6}" ] && variants="${variants} v6:${CFG_PUBLIC_IPV6}"
            [ -n "${variants}" ] || variants=" v4:127.0.0.1"
            for variant in ${variants}; do
                suffix="${variant%%:*}"; addr="${variant#*:}"
                nname="$(node_name "${display}" "${name}" "${suffix}")"
                total=$((total + 1))
                if test_one_node "${proto}" "${name}" "${addr}" "${nname}"; then
                    passed=$((passed + 1))
                fi
            done
        done
    done
    if feature_enabled cdn; then
        for name in $(bound_outbounds_for cdn); do
            nname="$(node_name CDN "${name}" "")"
            total=$((total + 1))
            if test_one_node cdn "${name}" "${CFG_CDN_PREFERRED_DOMAIN}" "${nname}"; then
                passed=$((passed + 1))
            fi
        done
    fi
    if [ "${total}" -eq 0 ]; then
        printf '节点池为空，没有可测节点（先绑定出站与入站协议）。\n'
        return 1
    fi
    printf '汇总: %d/%d 个节点通\n' "${passed}" "${total}"
    [ "${passed}" -eq "${total}" ]
}

cmd_test_nodes() {
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    test_nodes_run
}

offer_test_nodes() {
    # 安装/修改完成后可选自测：交互询问（默认否），--yes 只提示命令，
    # 不拖慢安装。SINGBOX_LITE_NO_TEST_NODES_PROMPT=1 可抑制。
    [ "${SINGBOX_LITE_NO_TEST_NODES_PROMPT:-0}" = "1" ] && return 0
    if [ "${ASSUME_YES}" -eq 1 ] || [ ! -t 0 ]; then
        log "提示: 可运行 singbox test-nodes 自测每个节点连通性，singbox doctor 做健康自检。"
        return 0
    fi
    if ask_yes_no "现在自测每个节点连通性（singbox test-nodes）？" n; then
        test_nodes_run || true
    fi
    return 0
}

cmd_logs() {
    # $1 singbox|nginx|timers（默认 singbox）, $2 行数（默认 50）
    local target="${1:-singbox}" lines="${2:-50}"
    case "${target}" in
        singbox|nginx|timers) ;;
        *) die "用法: $0 logs [singbox|nginx|timers] [行数]" ;;
    esac
    case "${lines}" in ''|*[!0-9]*) die "行数不合法: ${lines}（1-1000）" ;; esac
    if [ "${lines}" -lt 1 ] || [ "${lines}" -gt 1000 ]; then
        die "行数不合法: ${lines}（1-1000）"
    fi
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    command -v journalctl >/dev/null 2>&1 \
        || die "找不到 journalctl，无法查看日志。"
    case "${target}" in
        singbox) journalctl --no-pager -n "${lines}" -u singbox-lite.service ;;
        nginx)   journalctl --no-pager -n "${lines}" -u singbox-lite-nginx.service ;;
        timers)  journalctl --no-pager -n "${lines}" \
                     -u singbox-lite-ddns.service -u singbox-lite-renew.service ;;
    esac
}

menu_logs() {
    local choice="" lines=""
    while :; do
        cat <<'EOF'

查看日志:
  1) sing-box
  2) nginx
  3) DDNS / 证书续期
  0) 返回
EOF
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1|2|3)
                printf '显示最近多少行 [50]: '
                read -r lines || true
                [ -n "${lines}" ] || lines=50
                case "${choice}" in
                    1) cmd_logs singbox "${lines}" || true ;;
                    2) cmd_logs nginx "${lines}" || true ;;
                    3) cmd_logs timers "${lines}" || true ;;
                esac
                ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
    done
}

menu_show_nodes() {
    while :; do
        cat <<'EOF'

查看现有节点:
  1) 节点链接
  2) Clash YAML
EOF
        if [ "${CFG_FEATURES}" = "ss2022" ]; then
            printf '  3) 中转 outbound JSON\n'
        fi
        printf '  0) 返回\n'
        local choice=""
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1) print_client_info links; firewall_reminder ;;
            2) print_client_info yaml ;;
            3)
                if [ "${CFG_FEATURES}" = "ss2022" ]; then
                    print_client_info outbound
                else
                    printf '输入不合法，请重选。\n'
                fi
                ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
    done
}

resolve_outbound_source() {
    # $1: outbound JSON 文件路径或节点链接。输出可读的 JSON 文件路径；
    # 链接解析到临时文件。失败 die（命令行路径）。
    case "$1" in
        *://*)
            make_tmp
            local out="${TMP_DIR}/link-outbound-$$.json"
            parse_outbound_link "$1" "${out}" \
                || die "节点链接解析失败，已取消。"
            printf '%s' "${out}" ;;
        *)
            [ -r "$1" ] || die "读不到文件: $1"
            printf '%s' "$1" ;;
    esac
}

cmd_add_outbound() {
    require_installed
    local name="${1:-}" file="${2:-}" bindings=""
    [ -n "${name}" ] && [ -n "${file}" ] \
        || die "用法: $0 add-outbound <name> <outbound.json|节点链接> [--bind reality,anytls|all|none]（不带 --bind = 不绑定，仅存储）"
    validate_outbound_name "${name}" \
        || die "出站名字不合法: ${name}（1-32 位字母/数字/连字符/下划线，不能是 direct）。"
    file="$(resolve_outbound_source "${file}")"
    local otype
    otype="$(validate_outbound_json "${file}")"
    # 绑定来源：第三参数 > --bind > 交互询问（回车不绑定）> 默认不绑定仅存储。
    if [ $# -ge 3 ]; then
        bindings="$3"
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"
    elif [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        bindings="$(prompt_bindings "${name}")"
    else
        bindings="none"
    fi
    bindings="$(normalize_bindings "${bindings}")" || die "绑定协议不合法，已取消添加。"
    if [ -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
        confirm "出站 ${name} 已存在，覆盖它？（凭据保留）"
    fi
    log "将添加中转出站 ${name}: ${otype} -> $(mask_host "$(jq -r '.server // ""' "${file}")"):$(jq -r '.server_port // ""' "${file}")，绑定 ${bindings:-未绑定（仅存储）}；$(outbound_udp_note "${otype}")"
    confirm "确认添加？"
    begin_change
    trap on_exit_trap EXIT INT TERM
    mkdir -p "${OUTBOUNDS_DIR}"
    jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/new-outbound.json"
    install -m 0600 "${TMP_DIR}/new-outbound.json" "${OUTBOUNDS_DIR}/${name}.json"
    gen_credentials "${name}" "${bindings}"
    finish_change
    log "中转出站 ${name} 已添加，绑定: $(bindings_display "${name}")"
    warn_if_node_pool_empty
    print_client_info
}

cmd_edit_outbound() {
    require_installed
    local name="${1:-}" file="${2:-}" bindings="" bindings_given=0
    [ -n "${name}" ] && [ -n "${file}" ] \
        || die "用法: $0 edit-outbound <name> <outbound.json|节点链接> [--bind reality,anytls|all|none]（不带 --bind 保留原绑定，--bind none 清空绑定）"
    [ "${name}" != "direct" ] || die "direct 是内置出站，不能编辑。"
    [ -f "${OUTBOUNDS_DIR}/${name}.json" ] \
        || die "没有名为 ${name} 的中转出站。$0 list-outbounds 查看。"
    file="$(resolve_outbound_source "${file}")"
    local otype
    otype="$(validate_outbound_json "${file}")"
    if [ $# -ge 3 ]; then
        bindings="$3"; bindings_given=1
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"; bindings_given=1
    fi
    confirm "确认编辑出站 ${name}？（节点凭据保留，只换出站参数$([ "${bindings_given}" -eq 1 ] && printf '与绑定')）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/edit-outbound.json"
    install -m 0600 "${TMP_DIR}/edit-outbound.json" "${OUTBOUNDS_DIR}/${name}.json"
    if [ "${bindings_given}" -eq 1 ]; then
        local normalized_bindings
        normalized_bindings="$(normalize_bindings "${bindings}")" \
            || die "绑定协议不合法，已取消。"
        gen_credentials "${name}" "${normalized_bindings}"
    else
        gen_credentials "${name}"
    fi
    finish_change
    log "出站 ${name}（${otype}）已更新，绑定: $(bindings_display "${name}")"
    warn_if_node_pool_empty
    print_client_info
}

cmd_set_binding() {
    require_installed
    local name="${1:-}" bindings=""
    [ -n "${name}" ] || die "用法: $0 set-binding <name> <reality,anytls|all|none>（none 清空绑定；仅中转出站）"
    [ "${name}" != "direct" ] \
        || die "direct 不参与绑定调整：始终绑全部已启用协议，每个协议的 -direct 节点是常驻基础。绑定只用于中转出站。"
    if [ ! -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
        die "没有名为 ${name} 的出站。$0 list-outbounds 查看。"
    fi
    if [ $# -ge 2 ]; then
        bindings="$2"
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"
    elif [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        bindings="$(prompt_bindings "${name}")"
    else
        die "缺少绑定协议：set-binding ${name} reality,anytls（或 all；none 清空绑定）。"
    fi
    bindings="$(normalize_bindings "${bindings}")" || die "绑定协议不合法，已取消。"
    confirm "确认把出站 ${name} 的绑定改为 ${bindings:-未绑定（仅存储）}？（解绑组合节点消失但凭据保留，新绑组合生成凭据）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    gen_credentials "${name}" "${bindings}"
    finish_change
    log "出站 ${name} 绑定已改为: $(bindings_display "${name}")"
    warn_if_node_pool_empty
    print_client_info
}

cmd_list_outbounds() {
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    printf 'direct（本机直连，不可删，始终绑全部已启用协议；绑定 %s）\n' "$(bindings_display direct)"
    local name f
    for name in $(outbound_names); do
        f="${OUTBOUNDS_DIR}/${name}.json"
        printf '%s（%s -> %s:%s；绑定 %s）\n' \
            "${name}" \
            "$(jq -r '.type // "?"' "${f}" 2>/dev/null || printf '?')" \
            "$(mask_host "$(jq -r '.server // ""' "${f}" 2>/dev/null || true)")" \
            "$(jq -r '.server_port // ""' "${f}" 2>/dev/null || true)" \
            "$(bindings_display "${name}")"
    done
}

cmd_remove_outbound() {
    require_installed
    local name="${1:-}"
    [ -n "${name}" ] || die "用法: $0 remove-outbound <name>"
    [ "${name}" != "direct" ] || die "direct 是内置出站，不可删。"
    validate_outbound_name "${name}" || die "出站名字不合法: ${name}"
    [ -f "${OUTBOUNDS_DIR}/${name}.json" ] \
        || die "没有名为 ${name} 的中转出站。$0 list-outbounds 查看。"
    confirm "确认删除中转出站 ${name}？（其绑定组合节点与凭据一并删除，其他节点不受影响）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    rm -f "${OUTBOUNDS_DIR}/${name}.json" "${CREDENTIALS_DIR}/${name}.json"
    # finish_change 失败会回滚并 die；在子 shell 里跑以便报具体原因与
    # 服务状态（旧版只报通用变更失败，偶发失败无从判断）
    if ! ( finish_change ); then
        local restored="未恢复"
        [ -f "${OUTBOUNDS_DIR}/${name}.json" ] && restored="已随回滚恢复"
        die "删除中转出站 ${name} 失败：服务状态 singbox-lite=$(service_state singbox-lite.service) singbox-lite-nginx=$(service_state singbox-lite-nginx.service)，出站文件${restored}，其他节点不受影响。可稍后重试；用 journalctl -u singbox-lite -u singbox-lite-nginx 查看原因。"
    fi
    CHANGE_BACKUP=""
    log "中转出站 ${name} 已删除。"
}

# ---------- 协议增删 ----------

ensure_cf_for_feature() {
    # 启用证书类功能前确保 Token/zone/域名齐全；交互时补问。
    local feature="$1"
    if [ -z "${CFG_TOKEN}" ]; then
        CFG_TOKEN="$(input_value CLOUDFLARE_TOKEN)"
    fi
    [ -n "${CFG_ZONE}" ] || CFG_ZONE="$(normalize_domain "$(input_value ZONE_NAME)")"
    [ -n "${CFG_CAMO_ZONE}" ] \
        || CFG_CAMO_ZONE="$(normalize_domain "$(input_value CAMO_ZONE_NAME)")"
    if [ -z "${CFG_TOKEN}" ] && [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        prompt_token_and_zones || true
        if [ -n "${CFG_TOKEN}" ] && [ -z "${CFG_ZONE}" ]; then
            CFG_ZONE="$(choose_zone "")"
            CFG_CAMO_ZONE="${CFG_ZONE}"
        fi
    fi
    [ -n "${CFG_TOKEN}" ] && [ -n "${CFG_ZONE}" ] \
        || die "启用 ${feature} 需要域名证书，请提供 CLOUDFLARE_TOKEN 与 ZONE_NAME，或在交互终端运行。"
    cf_verify_token || die "Cloudflare Token 验证失败：可能无效/过期，或缺 Zone Read 权限。"
    cf_list_zones >/dev/null || die "列出 Cloudflare 域名失败：Token 可能缺 Zone Read 权限。"
    CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
    local need_origin=0
    [ "${feature}" = "cdn" ] && need_origin=1
    if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
        die "主域名 ${CFG_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
    fi
    [ -n "${CF_OPTIONAL_MISSING}" ] \
        && warn "可选权限缺失（不阻断）: ${CF_OPTIONAL_MISSING}"
    if separate_camo_zone; then
        CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
        if ! cf_probe_zone "${CFG_CAMO_ZONE_ID}" 0; then
            die "伪装主域名 ${CFG_CAMO_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
        fi
    fi
}

prompt_new_feature_bindings() {
    # $1: 新协议。direct 始终绑全部（含新协议，只补凭据）；
    # 问绑定哪些中转出站；非交互用 --bind 指定中转出站名列表，
    # --bind none / --bind= 表示新协议不绑定任何中转出站。
    local proto="$1"
    gen_credentials direct
    if [ "${CLI_BIND_SET}" -eq 1 ]; then
        case "$(printf '%s' "${CLI_BIND_FEATURES}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in
            ''|none) return 0 ;;
        esac
        local name
        local IFS=','
        for name in ${CLI_BIND_FEATURES}; do
            [ "${name}" = "direct" ] && continue
            if [ ! -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
                die "--bind 指定的出站不存在: ${name}"
            fi
            local current
            current="$(outbound_bindings "${name}")"
            case ",${current}," in
                *",${proto},"*) gen_credentials "${name}" ;;
                *) gen_credentials "${name}" "${current:+${current},}${proto}" ;;
            esac
        done
        unset IFS
        return 0
    fi
    if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        local name answer
        for name in $(outbound_names); do
            if outbound_bound_to "${name}" "${proto}"; then
                gen_credentials "${name}"
                continue
            fi
            if ask_yes_no "新协议 ${proto} 绑定中转出站 ${name}？" n; then
                local current
                current="$(outbound_bindings "${name}")"
                gen_credentials "${name}" "${current:+${current},}${proto}"
            fi
        done
        return 0
    fi
    # 非交互未指定：新协议只绑 direct（常驻基础，上面已补凭据），
    # 中转出站不擅自绑定，之后用 set-binding 再绑。
    return 0
}

cmd_enable() {
    require_installed
    local feature="${1:-}"
    [ -n "${feature}" ] || die "用法: $0 enable <reality|anytls|hy2|cdn|ss2022|camo>"
    feature="$(printf '%s' "${feature}" | tr 'A-Z' 'a-z')"
    case "${feature}" in
        reality|anytls|hy2|cdn|ss2022|camo) ;;
        *) die "未知功能: ${feature}（可选 reality/anytls/hy2/cdn/ss2022/camo）。" ;;
    esac
    if feature_enabled "${feature}"; then
        log "功能 ${feature} 已经启用。当前功能: ${CFG_FEATURES}"
        return 0
    fi
    parse_env_file "${SINGBOX_ENV_FILE:-.env}"
    # 新功能输入：环境变量/.env 优先，交互补问前缀
    [ -n "${CFG_CAMO_PREFIX}" ] \
        || CFG_CAMO_PREFIX="$(normalize_domain "$(input_value CAMO_PREFIX)")"
    [ -n "${CFG_CDN_PREFIX}" ] \
        || CFG_CDN_PREFIX="$(normalize_domain "$(input_value CDN_PREFIX)")"
    [ -n "${CFG_CAMO_DOMAIN}" ] \
        || CFG_CAMO_DOMAIN="$(normalize_domain "$(input_value CAMO_DOMAIN)")"
    [ -n "${CFG_CDN_DOMAIN}" ] \
        || CFG_CDN_DOMAIN="$(normalize_domain "$(input_value CDN_DOMAIN)")"
    if [ "${feature}" = "reality" ] && [ -z "${CFG_REALITY_TARGET}" ]; then
        CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_DOMAIN)")"
        if [ -z "${CFG_REALITY_TARGET}" ] && [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            printf 'Reality 域名（完整域名，你自己选；不扫描）: '
            read -r CFG_REALITY_TARGET || true
            CFG_REALITY_TARGET="$(normalize_domain "${CFG_REALITY_TARGET}")"
        fi
        [ -n "${CFG_REALITY_TARGET}" ] \
            || die "启用 reality 需要 REALITY_DOMAIN 环境变量。"
    fi
    local old_features="${CFG_FEATURES}"
    CFG_FEATURES="$(normalize_features "${CFG_FEATURES},${feature}")"
    if needs_cf_cert; then
        ensure_cf_for_feature "${feature}"
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            if feature_enabled cdn && [ -z "${CFG_CDN_DOMAIN}" ] \
                && [ -z "${CFG_CDN_PREFIX}" ]; then
                CFG_CDN_PREFIX="$(prompt_prefix "CDN" "${CFG_ZONE}" "cdn")"
            fi
            if feature_enabled camo && [ -z "${CFG_CAMO_DOMAIN}" ] \
                && [ -z "${CFG_CAMO_PREFIX}" ]; then
                prompt_camo_prefix "${CFG_CAMO_ZONE}"
            fi
        fi
        # 非交互后补启用伪装相关功能且未给前缀：默认公司名首词
        if feature_enabled camo && [ -z "${CFG_CAMO_DOMAIN}" ] \
            && [ -z "${CFG_CAMO_PREFIX}" ]; then
            ensure_camo_identity
            CFG_CAMO_PREFIX="$(camo_company_prefix)"
            log "伪装站公司 ${CFG_CAMO_COMPANY}，伪装前缀默认 ${CFG_CAMO_PREFIX}（未给 CAMO_PREFIX）。"
        fi
    fi
    if [ "${feature}" = "anytls" ]; then
        local anytls_spec="${CLI_ANYTLS_PORT:-$(input_value ANYTLS_PORT)}"
        [ -n "${anytls_spec}" ] && CFG_ANYTLS_PORT="${anytls_spec}"
        validate_port "${CFG_ANYTLS_PORT}" \
            || die "AnyTLS 端口不合法: ${CFG_ANYTLS_PORT}"
    fi
    derive_domains
    validate_cfg_domains
    if [ "${feature}" = "cdn" ]; then
        if [ -n "${CLI_CDN_ORIGIN_PORT}" ]; then
            CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${CLI_CDN_ORIGIN_PORT}")"
        elif [ -z "${CFG_CDN_ORIGIN_PORT}" ]; then
            CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "$(input_value CDN_ORIGIN_PORT)")"
        fi
        [ "${CFG_CDN_ORIGIN_PORT}" = "${CFG_PORT}" ] \
            || check_port_free "${CFG_CDN_ORIGIN_PORT}" tcp "CDN 回源"
    fi
    confirm "确认启用功能 ${feature}？（当前 ${old_features} -> ${CFG_FEATURES}；证书类功能会重签证书计入 LE 限流）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    ensure_apt_deps
    prepare_secrets "${BIN_PATH}"
    if [ "${feature}" = "ss2022" ]; then
        check_port_free "${CFG_SS_PORT}" tcp "SS2022 入站"
        check_port_free "${CFG_SS_PORT}" udp "SS2022 入站"
    fi
    if [ "${feature}" = "hy2" ]; then
        check_port_free "${CFG_PORT}" udp "Hysteria2"
    fi
    if [ "${feature}" = "anytls" ]; then
        check_port_free "${CFG_ANYTLS_PORT}" tcp "AnyTLS 入站"
    fi
    if needs_cf_cert; then
        CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
        CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
        [ -n "${CFG_PUBLIC_IPV4}" ] || [ -n "${CFG_PUBLIC_IPV6}" ] \
            || die "探测不到公网 IP。用 PUBLIC_IPV4/PUBLIC_IPV6 指定后重试。"
        [ -n "${CFG_ZONE_ID}" ] || CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        case "${feature}" in
            anytls|hy2|camo)
                # TLS/伪装域名记录（anytls/hy2 自动带 camo）
                if separate_camo_zone; then
                    [ -n "${CFG_CAMO_ZONE_ID}" ] \
                        || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                    cf_upsert_domain_ips "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
                else
                    cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
                fi
                ;;
            cdn)
                cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" true
                cf_set_cdn_rules "${CFG_ZONE_ID}"
                ;;
        esac
        cf_ensure_ssl_strict_for_proxied
        ensure_acme
        issue_certs
    fi
    case " ${PROTOCOL_FEATURES} " in
        *" ${feature} "*) prompt_new_feature_bindings "${feature}" ;;
    esac
    finish_change
    log "功能 ${feature} 已启用。当前功能: ${CFG_FEATURES}"
    print_client_info
    firewall_reminder
}

cmd_disable() {
    require_installed
    local feature="${1:-}"
    [ -n "${feature}" ] || die "用法: $0 disable <reality|anytls|hy2|cdn|ss2022|camo>"
    feature="$(printf '%s' "${feature}" | tr 'A-Z' 'a-z')"
    feature_enabled "${feature}" \
        || die "功能 ${feature} 当前未启用。当前功能: ${CFG_FEATURES}"
    if [ "${feature}" = "camo" ] \
        && { feature_enabled anytls || feature_enabled hy2; }; then
        die "anytls/hy2 的 TLS 用伪装域名，不能单独禁用 camo。先禁用 anytls 与 hy2，或用 uninstall。"
    fi
    local remaining
    remaining="$(printf '%s' ",${CFG_FEATURES}," \
        | sed "s/,${feature},/,/; s/^,//; s/,$//")"
    local has_proto=0 f
    for f in ${PROTOCOL_FEATURES}; do
        case ",${remaining}," in *",${f},"*) has_proto=1 ;; esac
    done
    [ "${has_proto}" -eq 1 ] \
        || die "不能禁用最后一个协议（只剩伪装站不算）。要全部移除请用 uninstall。"
    confirm "确认禁用功能 ${feature}？（凭据/绑定/DNS/证书保留，重新 enable 恢复原节点）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_FEATURES="$(normalize_features "${remaining}")"
    finish_change
    log "功能 ${feature} 已禁用。当前功能: ${CFG_FEATURES}（凭据/绑定/DNS/证书保留）"
    print_client_info
}

# ---------- 修改类命令 ----------

cmd_set_port() {
    require_installed
    local new_port="${1:-}"
    [ -n "${new_port}" ] || die "用法: $0 set-port <端口>（默认 443）"
    validate_port "${new_port}" || die "端口不合法: ${new_port}"
    [ "${new_port}" != "${CFG_PORT}" ] \
        || { log "当前主端口已经是 ${new_port}。"; return 0; }
    if needs_nginx && ! { feature_enabled cdn \
        && [ "${new_port}" = "${CFG_CDN_ORIGIN_PORT}" ]; }; then
        check_port_free "${new_port}" tcp "nginx SNI 分流"
    fi
    feature_enabled hy2 && check_port_free "${new_port}" udp "Hysteria2"
    if feature_enabled anytls && [ "${new_port}" = "${CFG_ANYTLS_PORT}" ]; then
        die "主端口不能与 AnyTLS 端口 ${CFG_ANYTLS_PORT} 相同。"
    fi
    confirm "确认把主端口从 ${CFG_PORT} 改为 ${new_port}？（客户端须重新导入）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_PORT="${new_port}"
    finish_change
    # 端口变化影响伪装域名橙云状态（443 橙云、自定义灰云），立即同步 DNS
    if needs_cf_cert; then
        cmd_ddns || warn "DNS 橙云状态同步失败，下次 DDNS 会自动修正。"
    fi
    log "主端口已改为 ${CFG_PORT}。"
    print_client_info
    firewall_reminder
}

cmd_set_anytls_port() {
    require_installed
    feature_enabled anytls || die "anytls 功能未启用。先 $0 enable anytls。"
    local new_port="${1:-}"
    [ -n "${new_port}" ] || die "用法: $0 set-anytls-port <端口>（默认 ${DEFAULT_ANYTLS_PORT}）"
    validate_port "${new_port}" || die "端口不合法: ${new_port}"
    [ "${new_port}" != "${CFG_ANYTLS_PORT}" ] \
        || { log "当前 AnyTLS 端口已经是 ${new_port}。"; return 0; }
    [ "${new_port}" != "${CFG_PORT}" ] \
        || die "AnyTLS 端口不能与主端口 ${CFG_PORT} 相同。"
    if feature_enabled cdn && [ "${new_port}" = "${CFG_CDN_ORIGIN_PORT}" ]; then
        die "AnyTLS 端口不能与 CDN 回源端口 ${CFG_CDN_ORIGIN_PORT} 相同。"
    fi
    if feature_enabled ss2022 && [ "${new_port}" = "${CFG_SS_PORT}" ]; then
        die "AnyTLS 端口不能与 SS2022 端口 ${CFG_SS_PORT} 相同。"
    fi
    check_port_free "${new_port}" tcp "AnyTLS 入站"
    confirm "确认把 AnyTLS 端口从 ${CFG_ANYTLS_PORT} 改为 ${new_port}？（客户端须重新导入）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_ANYTLS_PORT="${new_port}"
    finish_change
    log "AnyTLS 端口已改为 ${CFG_ANYTLS_PORT}。"
    print_client_info
    firewall_reminder
}

cmd_set_cdn_origin_port() {
    require_installed
    feature_enabled cdn || die "cdn 功能未启用。先 $0 enable cdn。"
    local spec="${1:-}" new_port
    [ -n "${spec}" ] || die "用法: $0 set-cdn-origin-port <端口|random>（任意未占用端口）"
    new_port="$(resolve_cdn_origin_port "${spec}")"
    [ "${new_port}" != "${CFG_CDN_ORIGIN_PORT}" ] \
        || { log "CDN 回源端口已经是 ${new_port}。"; return 0; }
    if feature_enabled anytls && [ "${new_port}" = "${CFG_ANYTLS_PORT}" ]; then
        die "CDN 回源端口不能与 AnyTLS 端口 ${CFG_ANYTLS_PORT} 相同。"
    fi
    [ "${new_port}" = "${CFG_PORT}" ] \
        || check_port_free "${new_port}" tcp "CDN 回源"
    confirm "确认把 CDN 回源端口从 ${CFG_CDN_ORIGIN_PORT} 改为 ${new_port}？（同步 Origin Rule；客户端地址不变）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_CDN_ORIGIN_PORT="${new_port}"
    CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
    cf_set_cdn_rules "${CFG_ZONE_ID}"
    finish_change
    log "CDN 回源端口已改为 ${CFG_CDN_ORIGIN_PORT}。"
    print_client_info
    firewall_reminder
}

cmd_set_cdn_preferred_domain() {
    require_installed
    feature_enabled cdn || die "cdn 功能未启用。先 $0 enable cdn。"
    local domain
    domain="$(normalize_domain "${1:-}")"
    [ -n "${domain}" ] || die "用法: $0 set-cdn-preferred-domain <域名>（默认 ${DEFAULT_CDN_PREFERRED_DOMAIN}）"
    validate_hostname "${domain}" || die "优选域名不合法: ${domain}"
    confirm "确认把 CDN 优选域名改为 ${domain}:443？（客户端须重新导入 CDN 节点）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_CDN_PREFERRED_DOMAIN="${domain}"
    finish_change
    log "CDN 优选域名已改为 ${domain}:443。"
    print_client_info
}

cmd_set_reality_domain() {
    require_installed
    feature_enabled reality || die "reality 功能未启用。先 $0 enable reality。"
    local domain
    domain="$(normalize_domain "${1:-}")"
    [ -n "${domain}" ] || die "用法: $0 set-reality-domain <完整域名>"
    validate_reality_target "${domain}"
    confirm "确认把 Reality 域名从 ${CFG_REALITY_TARGET} 改为 ${domain}？（客户端须重新导入）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_REALITY_TARGET="${domain}"
    finish_change
    log "Reality 域名已改为 ${domain}。"
    print_client_info
}

cmd_set_node_name_prefix() {
    require_installed
    # 无参数/空参数/none = 清空前缀，必须可靠成功（菜单回车清空同理）；
    # auto = 按本机公网 IP 重新探测生成国家-公司名首词前缀。
    local prefix
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        auto) prefix="$(auto_node_name_prefix)" ;;
        none|'') prefix="" ;;
        *) prefix="$(normalize_node_name_prefix "${1:-}")" ;;
    esac
    case "${prefix}" in
        *[!A-Za-z0-9_-]*) die "节点名前缀不合法: ${prefix}（字母/数字/连字符/下划线）" ;;
    esac
    confirm "确认把节点名前缀改为 '${prefix:-（清空）}'？（客户端节点名变化，凭据不变）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    CFG_NODE_NAME_PREFIX="${prefix}"
    finish_change
    log "节点名前缀已更新。"
    print_client_info
}

cmd_set_token() {
    require_installed
    local new_token="${1:-}"
    if [ -z "${new_token}" ]; then
        [ -t 0 ] || die "用法: $0 set-token（交互隐藏输入）或 CLOUDFLARE_TOKEN=... $0 set-token --yes"
        printf '新 Cloudflare API Token（隐藏输入）: '
        read -r -s new_token || true
        printf '\n'
    fi
    [ -n "${new_token}" ] || die "Token 为空，已取消。"
    local old_token="${CFG_TOKEN}"
    CFG_TOKEN="${new_token}"
    if ! cf_verify_token; then
        CFG_TOKEN="${old_token}"
        die "新 Token 验证失败（无效/过期或缺 Zone Read），旧 Token 保留未换。"
    fi
    if needs_cf_cert; then
        cf_list_zones >/dev/null \
            || { CFG_TOKEN="${old_token}"; die "新 Token 列域名失败，旧 Token 保留未换。"; }
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        local need_origin=0
        feature_enabled cdn && need_origin=1
        if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
            local missing="${CF_MISSING_PERMISSIONS}"
            CFG_TOKEN="${old_token}"
            die "新 Token 在主域名 ${CFG_ZONE} 权限不足，缺: ${missing}。旧 Token 保留未换。"
        fi
    fi
    confirm "新 Token 验证通过，确认替换？"
    begin_change
    trap on_exit_trap EXIT INT TERM
    finish_change
    log "Cloudflare Token 已更换。"
}

cmd_reset_credentials() {
    require_installed
    # 用法: reset-credentials [协议|cdn-path|all] [出站名]
    local target="${1:-all}" outbound="${2:-}"
    confirm "确认重置凭据（${target}${outbound:+，出站 ${outbound}}）？旧链接立即失效，须重新导入。"
    begin_change
    trap on_exit_trap EXIT INT TERM
    if [ "${target}" = "cdn-path" ]; then
        feature_enabled cdn || die "cdn 功能未启用。"
        CFG_CDN_PATH="/$(openssl rand -hex 16)"
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        cf_set_cdn_rules "${CFG_ZONE_ID}"
    else
        local names
        if [ -n "${outbound}" ]; then
            names="${outbound}"
        else
            names="$(all_outbound_names)"
        fi
        local name
        for name in ${names}; do
            reset_credential_fields "${name}" "${target}"
        done
        if [ "${target}" = "all" ] || [ "${target}" = "reality" ]; then
            if feature_enabled reality; then
                local keypair
                keypair="$("${BIN_PATH}" generate reality-keypair)"
                CFG_REALITY_PRIVATE_KEY="$(printf '%s\n' "${keypair}" \
                    | sed -n 's/^PrivateKey:[[:space:]]*//p')"
                CFG_REALITY_PUBLIC_KEY="$(printf '%s\n' "${keypair}" \
                    | sed -n 's/^PublicKey:[[:space:]]*//p')"
                CFG_REALITY_SHORT_ID="$(openssl rand -hex 8)"
            fi
        fi
        if [ "${target}" = "all" ] || [ "${target}" = "hy2" ]; then
            [ "${CFG_HY2_OBFS}" = "1" ] && CFG_HY2_OBFS_PASSWORD="$(gen_password)"
        fi
        if [ "${target}" = "all" ] || [ "${target}" = "ss2022" ]; then
            feature_enabled ss2022 \
                && CFG_SS_SERVER_PSK="$(openssl rand -base64 16 | tr -d '\n')"
        fi
    fi
    finish_change
    log "凭据已重置，请重新导入节点。"
    print_client_info
}

cmd_set_domain() {
    # 用法: set-domain <camo|cdn> <前缀> [主域名]
    require_installed
    local kind="${1:-}" prefix="${2:-}" zone="${3:-}"
    case "${kind}" in camo|cdn) ;; *) die "用法: $0 set-domain <camo|cdn> <前缀> [主域名]（v2.3.0 起无节点域名，AnyTLS/Hy2 用伪装域名）" ;; esac
    [ -n "${prefix}" ] || die "缺少新前缀。"
    validate_prefix "$(normalize_domain "${prefix}")" \
        || die "前缀不合法: ${prefix}"
    prefix="$(normalize_domain "${prefix}")"
    local old_domain=""
    case "${kind}" in
        camo) old_domain="${CFG_CAMO_DOMAIN}" ;;
        cdn) old_domain="${CFG_CDN_DOMAIN}" ;;
    esac
    if [ -n "${zone}" ]; then
        zone="$(normalize_domain "${zone}")"
        validate_hostname "${zone}" || die "主域名不合法: ${zone}"
    fi
    [ "${kind}" = "camo" ] && camo_prefix_sync_hint
    confirm "确认把 ${kind} 域名从 ${old_domain:-无} 改为 ${prefix}.${zone:-$([ "${kind}" = "camo" ] && printf '%s' "${CFG_CAMO_ZONE}" || printf '%s' "${CFG_ZONE}")}？（建新 DNS、重签证书；客户端须重新导入）"
    begin_change
    trap on_exit_trap EXIT INT TERM
    case "${kind}" in
        cdn)
            CFG_CDN_PREFIX="${prefix}"; CFG_CDN_DOMAIN=""
            [ -n "${zone}" ] && CFG_ZONE="${zone}"
            ;;
        camo)
            CFG_CAMO_PREFIX="${prefix}"; CFG_CAMO_DOMAIN=""
            if [ -n "${zone}" ]; then
                CFG_CAMO_ZONE="${zone}"
                [ "${zone}" != "${CFG_ZONE}" ] && CFG_SEPARATE_CAMO_ZONE=1
                [ "${zone}" = "${CFG_ZONE}" ] && CFG_SEPARATE_CAMO_ZONE=0
            fi
            ;;
    esac
    derive_domains
    validate_cfg_domains
    ensure_cf_for_feature "${kind}"
    CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
    CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
    [ -n "${CFG_ZONE_ID}" ] || CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
    case "${kind}" in
        cdn)
            cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" true
            cf_set_cdn_rules "${CFG_ZONE_ID}"
            ;;
        camo)
            if separate_camo_zone; then
                [ -n "${CFG_CAMO_ZONE_ID}" ] \
                    || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_upsert_domain_ips "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            else
                cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            fi
            ;;
    esac
    ensure_acme
    issue_certs
    finish_change
    log "${kind} 域名已更新。旧域名 ${old_domain} 的 DNS 记录保留，如不需要请到 Cloudflare 手动删除。"
    print_client_info
}

# ---------- 更新 / 卸载 / 修复 / 定时任务 ----------

# ---------- 统一更新检查（脚本 / sing-box / nginx） ----------

UPD_SCRIPT_CUR="" UPD_SCRIPT_LATEST="" UPD_SCRIPT_STATE=""
UPD_SINGBOX_CUR="" UPD_SINGBOX_LATEST="" UPD_SINGBOX_STATE=""
UPD_NGINX_CUR="" UPD_NGINX_LATEST="" UPD_NGINX_STATE=""
UPD_SELECTABLE=()

version_newer() {
    # $1 是否比 $2 新（Debian 版本比较优先，含 nginx 的发行版修订号）
    local a="${1#v}" b="${2#v}"
    [ -n "${a}" ] && [ -n "${b}" ] && [ "${a}" != "${b}" ] || return 1
    if command -v dpkg >/dev/null 2>&1; then
        dpkg --compare-versions "${a}" gt "${b}" 2>/dev/null
        return $?
    fi
    [ "$(printf '%s\n%s\n' "${b}" "${a}" | sort -V | tail -n 1)" = "${a}" ]
}

update_state_for() {
    # $1 当前版本 $2 最新版本 -> latest|update|failed
    [ -n "$2" ] || { printf 'failed'; return 0; }
    if version_newer "$2" "$1"; then printf 'update'; else printf 'latest'; fi
}

script_update_url() {
    local url="${SINGBOX_LITE_UPDATE_URL:-${DEFAULT_UPDATE_URL}}"
    case "${url}" in
        https://*) ;;
        file://*)
            [ "${SINGBOX_LITE_ALLOW_FILE_UPDATE:-0}" = "1" ] \
                || die "脚本更新来源必须是 https 地址: ${url}" ;;
        *) die "脚本更新来源必须是 https 地址: ${url}" ;;
    esac
    printf '%s' "${url}"
}

check_script_latest() {
    # 只取头部解析版本（range 请求），取不到再全量下载解析
    local url tmp version=""
    url="$(script_update_url)" || return 1
    tmp="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-ver.XXXXXX")" || return 1
    if curl -fsSL -r 0-8191 --connect-timeout 10 --max-time 30 \
            -o "${tmp}" "${url}" 2>/dev/null; then
        version="$(script_version_of "${tmp}")"
    fi
    if [ -z "${version}" ] && curl -fsSL --connect-timeout 10 --max-time 120 \
            -o "${tmp}" "${url}" 2>/dev/null; then
        version="$(script_version_of "${tmp}")"
    fi
    rm -f "${tmp}"
    [ -n "${version}" ] || return 1
    printf '%s' "${version}"
}

check_singbox_latest() {
    local api="${SINGBOX_LITE_GITHUB_API:-${GITHUB_API_LATEST}}" tag
    tag="$(curl -fsSL --connect-timeout 10 --max-time 60 \
        -H 'Accept: application/vnd.github+json' "${api}" 2>/dev/null \
        | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
    [ -n "${tag}" ] || return 1
    printf '%s' "${tag#v}"
}

singbox_current_version() {
    local v=""
    if [ -x "${BIN_PATH}" ]; then
        v="$("${BIN_PATH}" version 2>/dev/null | head -n 1 | awk '{print $3}')"
    fi
    printf '%s' "${v:-${CFG_VERSION:-}}"
}

nginx_current_version() {
    local out
    out="$(dpkg-query -W -f='${Status} ${Version}' nginx 2>/dev/null)" || return 0
    case "${out}" in
        "install ok installed "*) printf '%s' "${out##* }" ;;
    esac
}

parse_nginx_candidate() {
    awk '/^[[:space:]]*Candidate:/ { print $2; exit }'
}

run_apt_logged() {
    # $1 说明, 其余 apt 命令。输出收进日志，失败打印尾部；锁占用给友好提示。
    local label="$1"; shift
    local apt_log rc=0
    apt_log="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-apt.XXXXXX")" || return 1
    log "${label}（可能需要一会）..." >&2
    DEBIAN_FRONTEND=noninteractive "$@" >"${apt_log}" 2>&1 || rc=$?
    if [ "${rc}" -ne 0 ]; then
        if grep -qiE 'could not get lock|dpkg frontend lock|another process' \
                "${apt_log}"; then
            warn "apt 正被其他进程占用（可能有系统自动更新在跑），等它结束后再试。"
        else
            warn "${label}失败，apt 输出尾部:"
            tail -n 15 "${apt_log}" >&2 || true
        fi
    fi
    rm -f "${apt_log}"
    return "${rc}"
}

check_nginx_latest() {
    run_apt_logged "正在 apt-get update 检查 nginx 最新版" \
        apt-get update -qq || return 1
    local candidate
    candidate="$(apt-cache policy nginx 2>/dev/null | parse_nginx_candidate)"
    [ -n "${candidate}" ] && [ "${candidate}" != "(none)" ] || return 1
    printf '%s' "${candidate}"
}

check_updates() {
    # 统一检查三项，填充 UPD_* 全局变量；单项失败不中断其他项
    UPD_SCRIPT_CUR="${SCRIPT_VERSION}"
    log "检查脚本最新版..."
    UPD_SCRIPT_LATEST="$(check_script_latest || true)"
    UPD_SCRIPT_STATE="$(update_state_for "${UPD_SCRIPT_CUR}" "${UPD_SCRIPT_LATEST}")"

    UPD_SINGBOX_CUR="$(singbox_current_version)"
    log "检查 sing-box 最新版..."
    UPD_SINGBOX_LATEST="$(check_singbox_latest || true)"
    UPD_SINGBOX_STATE="$(update_state_for "${UPD_SINGBOX_CUR}" "${UPD_SINGBOX_LATEST}")"

    UPD_NGINX_CUR="$(nginx_current_version)"
    if [ -z "${UPD_NGINX_CUR}" ]; then
        UPD_NGINX_LATEST=""
        UPD_NGINX_STATE="not-installed"
    else
        UPD_NGINX_LATEST="$(check_nginx_latest || true)"
        UPD_NGINX_STATE="$(update_state_for "${UPD_NGINX_CUR}" "${UPD_NGINX_LATEST}")"
    fi

    UPD_SELECTABLE=()
    [ "${UPD_SCRIPT_STATE}" = "update" ] && UPD_SELECTABLE+=(script)
    [ "${UPD_SINGBOX_STATE}" = "update" ] && UPD_SELECTABLE+=(singbox)
    [ "${UPD_NGINX_STATE}" = "update" ] && UPD_SELECTABLE+=(nginx)
    return 0
}

update_state_cn() {
    case "$1" in
        latest) printf '已最新' ;;
        update) printf '可更新' ;;
        not-installed) printf '未安装（跳过）' ;;
        *) printf '检查失败' ;;
    esac
}

update_item_num() {
    # $1 项名 -> 可更新编号（不可更新输出 -）
    local i
    for i in "${!UPD_SELECTABLE[@]}"; do
        if [ "${UPD_SELECTABLE[${i}]}" = "$1" ]; then
            printf '%d' $((i + 1))
            return 0
        fi
    done
    printf '-'
}

print_update_table() {
    printf '\n更新检查（当前版本 -> 最新版本）:\n'
    printf '  [%s] %-10s %s -> %s  %s\n' "$(update_item_num script)" "脚本" \
        "${UPD_SCRIPT_CUR:-未知}" "${UPD_SCRIPT_LATEST:-未知}" \
        "$(update_state_cn "${UPD_SCRIPT_STATE}")"
    printf '  [%s] %-10s %s -> %s  %s\n' "$(update_item_num singbox)" "sing-box" \
        "${UPD_SINGBOX_CUR:-未知}" "${UPD_SINGBOX_LATEST:-未知}" \
        "$(update_state_cn "${UPD_SINGBOX_STATE}")"
    if [ "${UPD_NGINX_STATE}" = "not-installed" ]; then
        printf '  [%s] %-10s %s  %s\n' "-" "nginx" "未安装" \
            "$(update_state_cn "${UPD_NGINX_STATE}")"
    else
        printf '  [%s] %-10s %s -> %s  %s\n' "$(update_item_num nginx)" "nginx" \
            "${UPD_NGINX_CUR:-未知}" "${UPD_NGINX_LATEST:-未知}" \
            "$(update_state_cn "${UPD_NGINX_STATE}")"
    fi
}

parse_update_selection() {
    # $1 用户输入 $2 可选项总数 -> 输出空格分隔的编号；空输出=取消；非法返回 1
    local input count="$2" tok out="" seen=" "
    input="$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr ',' ' ')"
    input="$(printf '%s' "${input}" | sed 's/^ *//; s/ *$//')"
    case "${input}" in
        ''|0) return 0 ;;
        a|all|全部)
            local i
            for i in $(seq 1 "${count}"); do out="${out:+${out} }${i}"; done
            printf '%s' "${out}"
            return 0 ;;
    esac
    for tok in ${input}; do
        case "${tok}" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "${tok}" -ge 1 ] && [ "${tok}" -le "${count}" ] || return 1
        case "${seen}" in
            *" ${tok} "*) ;;
            *) seen="${seen}${tok} "; out="${out:+${out} }${tok}" ;;
        esac
    done
    printf '%s' "${out}"
}

update_item_cn() {
    case "$1" in
        script) printf '脚本' ;;
        singbox) printf 'sing-box' ;;
        nginx) printf 'nginx' ;;
    esac
}

execute_update_items() {
    # $@ 项名（script/singbox/nginx）。调用前已确认；执行顺序 sing-box -> nginx
    # -> 脚本（脚本最后换，避免中途换脚本）。单项失败不中断其余项，
    # 全部跑完汇总；有失败返回 1。
    local items=" $* " item failed="" saved_yes="${ASSUME_YES}"
    ASSUME_YES=1
    for item in singbox nginx script; do
        case "${items}" in *" ${item} "*) ;; *) continue ;; esac
        log "---- 更新$(update_item_cn "${item}") ----"
        local rc=0
        case "${item}" in
            singbox) ( cmd_update_singbox ) || rc=$? ;;
            nginx) ( cmd_update_nginx skip-apt-update ) || rc=$? ;;
            script) ( cmd_update_script ) || rc=$? ;;
        esac
        if [ "${rc}" -eq 0 ]; then
            [ "${item}" = "script" ] && SCRIPT_UPDATED=1
        else
            failed="${failed:+${failed} }$(update_item_cn "${item}")"
        fi
        read_env_file 2>/dev/null || true
    done
    ASSUME_YES="${saved_yes}"
    if [ -n "${failed}" ]; then
        warn "以下更新失败: ${failed}（其余所选项已处理，见上方日志）。"
        return 1
    fi
    log "所选更新全部完成。"
    [ "${SCRIPT_UPDATED}" -eq 1 ] \
        && log "脚本已更新，请退出后重新运行 singbox 使用新版菜单。"
    return 0
}

cmd_check_update() {
    require_installed
    check_updates
    print_update_table
    if [ "${#UPD_SELECTABLE[@]}" -gt 0 ]; then
        log "有可更新项。运行 singbox 选「更新」多选更新，或: $0 update --all --yes（全部）/ update（sing-box）/ update-nginx / update-script"
    else
        log "没有可更新项（检查失败的项见上表，可稍后重试）。"
    fi
}

cmd_update_all() {
    require_installed
    check_updates
    print_update_table
    if [ "${#UPD_SELECTABLE[@]}" -eq 0 ]; then
        log "全部已最新（或检查失败，见上表），无需更新。"
        return 0
    fi
    local names="" item
    for item in "${UPD_SELECTABLE[@]}"; do
        names="${names:+${names}、}$(update_item_cn "${item}")"
    done
    confirm "确认更新全部可更新项（${names}）？"
    execute_update_items "${UPD_SELECTABLE[@]}" \
        || die "部分更新失败，见上方日志。"
}

cmd_update_singbox() {
    require_installed
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)（仅 amd64/arm64）。"
    # 先查后下：与 check-update 共用 check_singbox_latest，已最新不下载
    # 30MB 包。统一更新流程刚查过时复用 UPD_SINGBOX_LATEST，不重复请求。
    local current latest
    current="$(singbox_current_version)"
    latest="${UPD_SINGBOX_LATEST:-}"
    if [ -z "${latest}" ]; then
        log "检查 sing-box 最新版..."
        latest="$(check_singbox_latest || true)"
    fi
    if [ -n "${latest}" ] && [ -n "${current}" ] \
        && ! version_newer "${latest}" "${current}"; then
        log "sing-box 已是最新版 ${current}，无需更新（未下载）。"
        return 0
    fi
    [ -n "${latest}" ] \
        || warn "查不到 sing-box 最新版（GitHub API 无响应），改为直接下载校验。"
    make_tmp
    trap on_exit_trap EXIT INT TERM
    download_singbox "${arch}" "${TMP_DIR}/sing-box"
    if [ "${DOWNLOADED_VERSION}" = "${CFG_VERSION}" ]; then
        log "sing-box 已是最新版 ${CFG_VERSION}，无需更新。"
        return 0
    fi
    log "sing-box ${CFG_VERSION} -> ${DOWNLOADED_VERSION}（官方源下载已校验，只换二进制）"
    confirm "确认更新 sing-box？"
    "${TMP_DIR}/sing-box" check -c "${CONFIG_PATH}" \
        || die "新版 sing-box 校验现有配置失败，已保留旧二进制，未做改动。"
    cp -a "${BIN_PATH}" "${TMP_DIR}/sing-box.old"
    install -m 0755 "${TMP_DIR}/sing-box" "${BIN_PATH}"
    if restart_service singbox-lite.service; then
        CFG_VERSION="${DOWNLOADED_VERSION}"
        write_env_file
        log "更新完成: sing-box ${CFG_VERSION}，服务运行正常。"
    else
        warn "新版启动失败（服务状态: $(service_state singbox-lite.service)），正在恢复旧二进制..."
        install -m 0755 "${TMP_DIR}/sing-box.old" "${BIN_PATH}"
        restart_service singbox-lite.service || true
        die "更新失败，已恢复旧版 sing-box ${CFG_VERSION}。用 journalctl -u singbox-lite 查看原因。"
    fi
}

migrate_state() {
    # 状态迁移：旧字段缺失时 read_env_file 给默认值；
    # v2.3.0 取消节点域名，旧 NODE_DOMAIN 在此废弃并提示。
    read_env_file
    migrate_legacy_node_domain
    write_env_file
    warn "脚本已更新：如需应用新架构（AnyTLS 独立端口 ${CFG_ANYTLS_PORT}、TLS 改伪装域名），请运行 singbox repair 或在修改菜单做一次变更，之后重新导入 AnyTLS/Hy2 节点。"
}

cmd_update_script() {
    require_installed
    make_tmp
    trap on_exit_trap EXIT INT TERM
    local new_version
    new_version="$(download_script_update "${TMP_DIR}/install.sh.new")"
    if [ "${new_version}" = "${SCRIPT_VERSION}" ]; then
        log "脚本已是最新版 ${SCRIPT_VERSION}，无需更新。"
        return 0
    fi
    log "脚本 ${SCRIPT_VERSION} -> ${new_version}（来源 ${SINGBOX_LITE_UPDATE_URL:-${DEFAULT_UPDATE_URL}}）"
    confirm "确认更新脚本本身？（保留状态与配置，失败保留旧脚本）"
    cp -a "${OPT_DIR}/install.sh" "${TMP_DIR}/install.sh.old"
    install -m 0700 "${TMP_DIR}/install.sh.new" "${OPT_DIR}/install.sh"
    ln -sfn "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}"
    if bash "${OPT_DIR}/install.sh" --help >/dev/null 2>&1; then
        migrate_state
        log "脚本已更新到 ${new_version}。重新运行 singbox 使用新版菜单。"
    else
        warn "新脚本自检失败，正在恢复旧脚本..."
        install -m 0700 "${TMP_DIR}/install.sh.old" "${OPT_DIR}/install.sh"
        die "脚本更新失败，已恢复旧版 ${SCRIPT_VERSION}。"
    fi
}

cmd_update_nginx() {
    # $1=skip-apt-update 时跳过 apt-get update（统一检查刚跑过）
    require_installed
    local current candidate new_version
    current="$(nginx_current_version)"
    [ -n "${current}" ] \
        || die "未检测到 nginx 软件包（纯中转机不需要 nginx），无需更新。"
    if [ "${1:-}" != "skip-apt-update" ]; then
        run_apt_logged "正在 apt-get update 检查 nginx 最新版" \
            apt-get update -qq \
            || die "apt-get update 失败，nginx 未更新。检查网络/软件源或等 apt 锁释放后重试。"
    fi
    candidate="$(apt-cache policy nginx 2>/dev/null | parse_nginx_candidate)"
    [ -n "${candidate}" ] && [ "${candidate}" != "(none)" ] \
        || die "查不到 nginx 候选版本（apt-cache policy 无 Candidate），未更新。"
    if ! version_newer "${candidate}" "${current}"; then
        log "nginx 已是最新版 ${current}，无需更新。"
        return 0
    fi
    log "nginx ${current} -> ${candidate}（apt 只升级 nginx 与 stream 模块，不动其他系统包）"
    confirm "确认更新 nginx？"
    run_apt_logged "正在升级 nginx" \
        apt-get install -y --only-upgrade nginx libnginx-mod-stream \
        || die "nginx 升级失败（apt 报错见上）。服务状态: $(systemctl is-active singbox-lite-nginx.service 2>/dev/null || printf '未知')；可稍后重试或手动 apt-get install --only-upgrade nginx。"
    new_version="$(nginx_current_version)"
    if needs_nginx && [ -f "${NGINX_CONF}" ]; then
        if ! /usr/sbin/nginx -t -c "${NGINX_CONF}" -q; then
            die "nginx 已升级到 ${new_version:-未知}，但用本脚本配置校验失败（nginx -t）。服务状态: $(systemctl is-active singbox-lite-nginx.service 2>/dev/null || printf '未知')；请查看上方报错，必要时手动处理（脚本不做 apt 降级）。"
        fi
        if ! restart_service singbox-lite-nginx.service; then
            die "nginx 已升级到 ${new_version:-未知} 且配置校验通过，但服务重启失败。服务状态: $(service_state singbox-lite-nginx.service)；用 journalctl -u singbox-lite-nginx 查看原因。"
        fi
    fi
    log "更新完成: nginx ${new_version:-${candidate}}，服务运行正常。"
}

cmd_uninstall() {
    require_root
    require_systemd
    if ! has_partial_install; then
        log "没有检测到 singbox-lite 安装，无需卸载。"
        return 0
    fi
    local have_env=0
    if [ -f "${ENV_PATH}" ]; then
        read_env_file
        have_env=1
    fi
    # 卸载模式：普通（默认，保留证书备份免重签撞 LE 上限）/ 全量（连证书
    # 与证书备份、acme 数据一起删）。--full 全量；--keep-cert 等价普通。
    local full_uninstall="${UNINSTALL_FULL}"
    if [ "${full_uninstall}" -ne 1 ] && [ "${KEEP_CERT}" -ne 1 ] \
        && [ "${ASSUME_YES}" -ne 1 ] && [ -t 0 ]; then
        while :; do
            printf '卸载方式:\n'
            printf '  1) 普通卸载（保留证书备份到 /root/singbox-lite-cert-backup，重装同域名复用，免重签撞 Let'\''s Encrypt 上限）\n'
            printf '  2) 全量卸载（连证书、证书备份、acme 账户/证书数据一起删，不留痕迹）\n'
            printf '  0) 返回\n'
            printf '请选择 [1]: '
            local uninstall_choice=""
            read -r uninstall_choice || uninstall_choice="0"
            case "${uninstall_choice}" in
                ''|1) full_uninstall=0; break ;;
                2) full_uninstall=1; break ;;
                0) log "已取消卸载。"; return 0 ;;
                *) printf '输入不合法，请输入 1、2 或 0。\n' ;;
            esac
        done
    fi
    if [ "${full_uninstall}" -eq 1 ]; then
        log "全量卸载 singbox-lite: 停服务、删 unit/二进制/配置/证书/证书备份/acme 数据/凭据（含 WARP 凭据）/出站/伪装站/日志/快捷命令 singbox，不留痕迹。"
    else
        log "普通卸载 singbox-lite: 停服务、删 unit/二进制/配置/凭据（含 WARP 凭据，凭据不是证书、不保留）/出站/伪装站/日志/快捷命令 singbox；证书备份保留到 /root/singbox-lite-cert-backup，重装同域名可复用。"
    fi
    log "apt 软件包（nginx 等）保留；不碰系统 DNS 与其他服务。"
    confirm "确认$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载？"
    if [ "${have_env}" -eq 1 ] && needs_cf_cert; then
        local delete_dns="${DELETE_DNS}" remove_rules=0 restore_ssl=0
        if [ "${ASSUME_YES}" -ne 1 ] && [ -t 0 ]; then
            if [ "${delete_dns}" -ne 1 ] \
                && ask_yes_no "同时删除 Cloudflare 上伪装/CDN 的 A/AAAA 记录？" n; then
                delete_dns=1
            fi
            if feature_enabled cdn \
                && ask_yes_no "同时删除 singbox-lite 的 Origin/Cache 规则（他人规则保留）？" y; then
                remove_rules=1
            fi
            if { [ "${CFG_SSL_CHANGED}" = "1" ] || [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]; } \
                && ask_yes_no "把 zone SSL 模式恢复为原值（主域名 ${CFG_SSL_ORIGINAL:-未改}，伪装域名 ${CFG_CAMO_SSL_ORIGINAL:-未改}）？" y; then
                restore_ssl=1
            fi
        else
            [ "${DELETE_DNS}" -eq 1 ] && remove_rules=1
            [ "${DELETE_DNS}" -eq 1 ] && restore_ssl=1
        fi
        if [ "${delete_dns}" -eq 1 ] || [ "${remove_rules}" -eq 1 ] \
            || [ "${restore_ssl}" -eq 1 ]; then
            CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
            if [ "${remove_rules}" -eq 1 ]; then
                cf_remove_cdn_rules "${CFG_ZONE_ID}"
            fi
            if [ "${restore_ssl}" -eq 1 ]; then
                cf_restore_ssl_mode "${CFG_ZONE_ID}" main
                if separate_camo_zone && [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]; then
                    CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                    cf_restore_ssl_mode "${CFG_CAMO_ZONE_ID}" camo
                fi
            fi
            if [ "${delete_dns}" -eq 1 ]; then
                [ -n "${CFG_LEGACY_NODE_DOMAIN}" ] \
                    && cf_delete_domain_records "${CFG_ZONE_ID}" "${CFG_LEGACY_NODE_DOMAIN}"
                [ -n "${CFG_CDN_DOMAIN}" ] \
                    && cf_delete_domain_records "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}"
                if [ -n "${CFG_CAMO_DOMAIN}" ]; then
                    if separate_camo_zone; then
                        CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                        cf_delete_domain_records "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
                    else
                        cf_delete_domain_records "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}"
                    fi
                fi
            fi
        fi
    fi
    if [ "${have_env}" -eq 1 ] && [ -n "${CFG_FIREWALL_RULES}" ]; then
        if [ "${ASSUME_YES}" -eq 1 ] \
            || { [ -t 0 ] && ask_yes_no "删除脚本添加的防火墙规则？" y; }; then
            remove_firewall_rules
        fi
    fi
    local cert_backup_dir="${CERT_BACKUP_DIR}"
    if [ "${full_uninstall}" -ne 1 ]; then
        if [ -f "${CERT_PATH}" ] || [ -f "${CAMO_CERT_PATH}" ]; then
            mkdir -p "${cert_backup_dir}"; chmod 700 "${cert_backup_dir}"
            [ -f "${CERT_PATH}" ] && install -m 644 "${CERT_PATH}" "${cert_backup_dir}/cert.pem"
            [ -f "${KEY_PATH}" ] && install -m 600 "${KEY_PATH}" "${cert_backup_dir}/key.pem"
            [ -f "${CAMO_CERT_PATH}" ] && install -m 644 "${CAMO_CERT_PATH}" "${cert_backup_dir}/camo-cert.pem"
            [ -f "${CAMO_KEY_PATH}" ] && install -m 600 "${CAMO_KEY_PATH}" "${cert_backup_dir}/camo-key.pem"
            log "证书已备份到 ${cert_backup_dir}（重装时放回 ${ETC_DIR}/ 即可复用）。"
        fi
    fi
    systemctl disable --now singbox-lite.service singbox-lite-nginx.service \
        singbox-lite-ddns.timer singbox-lite-renew.timer >/dev/null 2>&1 || true
    # WARP 凭据普通/全量卸载都删（随 ETC_DIR 一并删，这里显式先删明示）
    rm -f "${WARP_CRED_PATH}"
    rm -f "${UNIT_DIR}/singbox-lite.service" "${UNIT_DIR}/singbox-lite-nginx.service" \
        "${UNIT_DIR}/singbox-lite-ddns.service" "${UNIT_DIR}/singbox-lite-ddns.timer" \
        "${UNIT_DIR}/singbox-lite-renew.service" "${UNIT_DIR}/singbox-lite-renew.timer" \
        "${LOGROTATE_PATH}" "${SHORTCUT_PATH}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    local d
    for d in "${OPT_DIR}" "${ETC_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}"; do
        case "${d}" in
            */singbox-lite) rm -rf "${d}" ;;
            *) die "路径异常，拒绝删除: ${d}" ;;
        esac
    done
    if [ "${full_uninstall}" -eq 1 ]; then
        # acme 账户/证书数据在 ${OPT_DIR}/acme，已随 OPT_DIR 删除；
        # 再删证书备份目录与运行锁，不留脚本痕迹。
        case "${cert_backup_dir}" in
            */singbox-lite-cert-backup) rm -rf "${cert_backup_dir}" ;;
            *) die "路径异常，拒绝删除: ${cert_backup_dir}" ;;
        esac
        rm -f "${LOCK_PATH}"
    fi
    if [ "${CFG_USER_CREATED}" = "1" ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        userdel "${SERVICE_USER}" >/dev/null 2>&1 \
            || warn "删除系统用户 ${SERVICE_USER} 失败，可手动 userdel ${SERVICE_USER}。"
    fi
    log "$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载完成，本机已清理干净，回到未安装状态。"
    if [ "${full_uninstall}" -ne 1 ]; then
        if [ -d "${cert_backup_dir}" ]; then
            log "证书已保留在备份目录 ${cert_backup_dir}，重装同域名时脚本会检测并提醒复用，不重新申请。"
        else
            log "本次无证书可保留（未装证书类功能或证书文件不存在）。"
        fi
        log "注意: Cloudflare Token 随状态文件一并删除，重装时需重新准备并输入 CF Token。"
    fi
    if [ "${CFG_NGINX_BY_US}" = "1" ]; then
        log "提示: nginx 是本脚本 apt 装的，软件包保留，系统 nginx.service 保持禁用；需要时 systemctl enable --now nginx。"
    fi
}

cmd_repair() {
    require_root
    require_systemd
    [ -f "${ENV_PATH}" ] \
        || die "残缺安装且状态文件缺失，无法自动修复。请选择卸载清理后重新安装。"
    read_env_file
    migrate_legacy_node_domain
    confirm "按保存的状态修复安装（补二进制/配置/服务）？"
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)。"
    make_tmp
    trap on_exit_trap EXIT INT TERM
    if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin \
            "${SERVICE_USER}" || die "创建系统用户失败。"
        CREATED_USER=1
        CFG_USER_CREATED=1
    fi
    mkdir -p "${OPT_DIR}/bin" "${ETC_DIR}" "${OUTBOUNDS_DIR}" \
        "${CREDENTIALS_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" \
        "${UNIT_DIR}" "${PREFIX}/run" "$(dirname "${SHORTCUT_PATH}")"
    if [ ! -x "${BIN_PATH}" ]; then
        download_singbox "${arch}" "${BIN_PATH}"
        CFG_VERSION="${DOWNLOADED_VERSION}"
    fi
    local self_path
    self_path="$(readlink -f "$0")"
    if [ "${self_path}" != "${OPT_DIR}/install.sh" ]; then
        install -m 0700 "${self_path}" "${OPT_DIR}/install.sh"
    else
        chmod 0700 "${OPT_DIR}/install.sh"
    fi
    ln -sfn "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}"
    prepare_secrets "${BIN_PATH}"
    if needs_cf_cert && [ ! -f "${CERT_PATH}" ]; then
        ensure_cf_for_feature repair
        ensure_acme
        issue_certs
    fi
    gen_credentials direct
    if [ "${CFG_WARP_ENABLED}" = "1" ] && ! warp_cred_valid; then
        CFG_WARP_READY=0
        warn "WARP 已启用但凭据缺失/损坏，已标记未就绪；修复后运行 singbox warp rebuild 重建。"
    fi
    begin_change
    SINGBOX_LITE_NO_TEST_NODES_PROMPT=1 finish_change
    log "修复完成。"
    status_summary
    print_client_info
}

record_status() {
    # $1 文件, $2 内容
    mkdir -p "${ETC_DIR}"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$2" > "$1"
    chmod 600 "$1"
}

cmd_ddns() {
    read_env_file
    local old4="${CFG_PUBLIC_IPV4}" old6="${CFG_PUBLIC_IPV6}"
    CFG_PUBLIC_IPV4=""
    CFG_PUBLIC_IPV6=""
    local now4 now6
    now4="$(detect_public_ipv4 || true)"
    now6="$(detect_public_ipv6 || true)"
    CFG_PUBLIC_IPV4="${now4:-${old4}}"
    CFG_PUBLIC_IPV6="${now6:-${old6}}"
    if [ -z "${now4}" ] && [ -z "${now6}" ]; then
        record_status "${DDNS_STATUS_PATH}" "失败: 探测不到公网 IP"
        die "DDNS: 探测不到公网 IP，本次跳过。"
    fi
    if needs_cf_cert; then
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        if feature_enabled cdn; then
            cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" true
        fi
        if feature_enabled camo; then
            if separate_camo_zone; then
                CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_upsert_domain_ips "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            else
                cf_upsert_domain_ips "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" "$(domain_proxied)"
            fi
        fi
    fi
    write_env_file
    save_client_info
    if [ "${now4}" != "${old4}" ] || [ "${now6}" != "${old6}" ]; then
        record_status "${DDNS_STATUS_PATH}" \
            "IP 已更新 IPv4=${CFG_PUBLIC_IPV4:-无} IPv6=${CFG_PUBLIC_IPV6:-无}，节点链接需重新导入"
        log "DDNS: 公网 IP 已变化，DNS 已更新；节点链接地址变化，请重新导入。"
    else
        record_status "${DDNS_STATUS_PATH}" "正常 IPv4=${CFG_PUBLIC_IPV4:-无} IPv6=${CFG_PUBLIC_IPV6:-无}"
    fi
}

cmd_renew_cert() {
    read_env_file
    [ -x "${ACME_HOME}/acme.sh" ] \
        || { record_status "${RENEW_STATUS_PATH}" "失败: 找不到 acme.sh"; \
             die "找不到 ${ACME_HOME}/acme.sh，证书续期无法进行。"; }
    # acme.sh --cron 续期后经 reloadcmd 自动重载 nginx + 重启 sing-box。
    if CF_Token="${CFG_TOKEN}" "${ACME_HOME}/acme.sh" --cron \
        --home "${ACME_HOME}"; then
        record_status "${RENEW_STATUS_PATH}" "正常（已检查，续期后自动重载 nginx/sing-box）"
    else
        record_status "${RENEW_STATUS_PATH}" "失败: acme.sh --cron 返回错误，见 journalctl -u singbox-lite-renew"
        die "证书续期检查失败。用 journalctl -u singbox-lite-renew 查看原因。"
    fi
}

# ---------- 菜单 ----------

menu_update() {
    check_updates
    print_update_table
    if [ "${#UPD_SELECTABLE[@]}" -eq 0 ]; then
        log "全部已最新（或检查失败，见上表），无需更新。"
        return 0
    fi
    local answer="" selection="" num items="" names="" item
    while :; do
        printf '输入要更新的编号（空格/逗号分隔多选，a=全部，0/回车=取消）: '
        read -r answer || true
        if selection="$(parse_update_selection "${answer}" "${#UPD_SELECTABLE[@]}")"; then
            break
        fi
        printf '输入不合法，请重输（编号 1-%d，或 a 全部）。\n' "${#UPD_SELECTABLE[@]}"
    done
    [ -n "${selection}" ] || { log "已取消，未做更新。"; return 0; }
    for num in ${selection}; do
        item="${UPD_SELECTABLE[$((num - 1))]}"
        items="${items:+${items} }${item}"
        names="${names:+${names}、}$(update_item_cn "${item}")"
    done
    confirm "确认更新所选（${names}）？"
    # shellcheck disable=SC2086
    execute_update_items ${items} || true
    read_env_file 2>/dev/null || true
}

menu_modify() {
    while :; do
        cat <<'EOF'

修改:
  1) 增删协议
  2) 出站管理（添加多条/编辑/删除/改绑定）
  3) 改主端口 / AnyTLS 端口
  4) 改 CDN 回源端口 / 优选域名
  5) 改 Reality 域名
  6) 改伪装/CDN 名称或主域名
  7) 更换 Cloudflare API Token
  8) 重置凭据（含 CDN 秘密路径）
  9) 改节点名前缀
 10) WARP 域名分流（开关/改域名/换模式/重建）
  0) 返回
EOF
        local choice="" answer=""
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1)
                printf '当前功能: %s\n' "${CFG_FEATURES}"
                printf '输入 enable <功能> 或 disable <功能>: '
                read -r answer || true
                case "${answer}" in
                    enable\ *) cmd_enable "${answer#enable }" ;;
                    disable\ *) cmd_disable "${answer#disable }" ;;
                    *) printf '格式应为 enable anytls 或 disable hy2。\n' ;;
                esac
                ;;
            2)
                cmd_list_outbounds
                cat <<'EOF'
  a) 添加出站  e) 编辑出站  d) 删除出站  b) 改绑定（仅中转出站）  0) 返回
  添加/编辑可输入节点链接（ss://、socks5://、http://、https:// 代理）
  或 outbound JSON 文件路径 / 直接粘贴 JSON。
  direct 始终绑全部协议；中转出站添加时可回车不绑定（仅存储），改绑定回车/none 清空。
EOF
                printf '选择: '
                read -r answer || true
                local name="" file=""
                case "${answer}" in
                    a)
                        if prompt_one_outbound; then
                            cmd_add_outbound "${PROMPT_OB_NAME}" \
                                "${PROMPT_OB_FILE}"
                        else
                            printf '已跳过添加出站。\n'
                        fi
                        ;;
                    e)
                        printf '要编辑的出站名: '; read -r name || true
                        if [ -n "${name}" ] && prompt_one_outbound "${name}"; then
                            cmd_edit_outbound "${name}" "${PROMPT_OB_FILE}"
                        else
                            printf '已跳过编辑出站。\n'
                        fi
                        ;;
                    d)
                        printf '要删除的出站名: '; read -r name || true
                        cmd_remove_outbound "${name}"
                        ;;
                    b)
                        printf '中转出站名: '; read -r name || true
                        if [ "${name}" = "direct" ]; then
                            printf 'direct 不参与绑定调整，始终绑全部已启用协议。\n'
                        else
                            cmd_set_binding "${name}"
                        fi
                        ;;
                    0|'') ;;
                    *) printf '输入不合法。\n' ;;
                esac
                ;;
            3)
                printf '1) 改主端口（当前 %s）  2) 改 AnyTLS 端口（当前 %s）: ' \
                    "${CFG_PORT}" "${CFG_ANYTLS_PORT}"
                read -r answer || true
                if [ "${answer}" = "1" ]; then
                    printf '新主端口: '
                    read -r answer || true
                    [ -n "${answer}" ] && cmd_set_port "${answer}"
                elif [ "${answer}" = "2" ]; then
                    printf '新 AnyTLS 端口: '
                    read -r answer || true
                    [ -n "${answer}" ] && cmd_set_anytls_port "${answer}"
                fi
                ;;
            4)
                printf '1) 改回源端口  2) 改优选域名: '
                read -r answer || true
                if [ "${answer}" = "1" ]; then
                    printf '新回源端口（任意未占用，random 随机）: '
                    read -r answer || true
                    [ -n "${answer}" ] && cmd_set_cdn_origin_port "${answer}"
                elif [ "${answer}" = "2" ]; then
                    printf '新优选域名（当前 %s）: ' "${CFG_CDN_PREFERRED_DOMAIN}"
                    read -r answer || true
                    [ -n "${answer}" ] && cmd_set_cdn_preferred_domain "${answer}"
                fi
                ;;
            5)
                printf '新 Reality 域名（完整域名）: '
                read -r answer || true
                [ -n "${answer}" ] && cmd_set_reality_domain "${answer}"
                ;;
            6)
                printf '改哪个？camo/cdn: '
                read -r answer || true
                local prefix="" zone=""
                [ "${answer}" = "camo" ] && camo_prefix_sync_hint
                printf '新前缀（只输前缀）: '
                read -r prefix || true
                printf '新主域名（回车不换）: '
                read -r zone || true
                cmd_set_domain "${answer}" "${prefix}" "${zone}"
                ;;
            7) cmd_set_token ;;
            8)
                printf '重置范围 reality/anytls/hy2/cdn/ss2022/cdn-path/all [all]: '
                read -r answer || true
                cmd_reset_credentials "${answer:-all}"
                ;;
            9) menu_set_node_name_prefix ;;
            10) menu_warp ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
        read_env_file
    done
}

menu_installed() {
    read_env_file
    while :; do
        printf '\n'
        status_summary
        cat <<'EOF'

  1) 查看现有节点
  2) 更新
  3) 修改
  4) 卸载
  5) 健康自检（doctor）
  6) 节点连通性自测
  7) 查看日志
  0) 退出
EOF
        local choice=""
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1) menu_show_nodes ;;
            2) menu_update
               [ "${SCRIPT_UPDATED}" -eq 1 ] && return 0 ;;
            3) menu_modify ;;
            4) cmd_uninstall; return 0 ;;
            5) doctor_run || true ;;
            6) test_nodes_run || true ;;
            7) menu_logs ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
        [ -f "${ENV_PATH}" ] || return 0
        read_env_file
    done
}

menu_partial() {
    warn "检测到残缺安装（状态文件/二进制/服务缺一部分）。"
    while :; do
        cat <<'EOF'
  1) 修复（按保存状态补完）
  2) 卸载清理（清干净后重新安装）
  0) 退出
EOF
        local choice=""
        printf '选择: '
        read -r choice || true
        case "${choice}" in
            1) cmd_repair; return 0 ;;
            2) cmd_uninstall; return 0 ;;
            0|'') return 0 ;;
            *) printf '输入不合法，请重选。\n' ;;
        esac
    done
}

acquire_lock() {
    mkdir -p "$(dirname "${LOCK_PATH}")"
    if command -v flock >/dev/null 2>&1; then
        exec 9>"${LOCK_PATH}"
        if ! flock -w 30 9; then
            die "另一个 singbox-lite 实例正在运行（运行锁 ${LOCK_PATH}），请等它结束后再试。"
        fi
    else
        local lockdir="${LOCK_PATH}.d"
        if ! mkdir "${lockdir}" 2>/dev/null; then
            die "另一个 singbox-lite 实例正在运行（运行锁 ${lockdir}），请等它结束后再试。"
        fi
        trap 'rmdir "'"${lockdir}"'" 2>/dev/null || true' EXIT
    fi
}

usage() {
    cat <<EOF
singbox-lite ${SCRIPT_VERSION}: 全二进制轻量版（sing-box + nginx），五协议+伪装站按需选装。
direct 始终绑全部协议；中转出站可绑定任意条入站协议，也可不绑定仅存储。节点地址用本机 IPv4/IPv6（CDN 用优选域名）。
仓库: ${REPO_URL}（安装后快捷命令: singbox）

用法:
  singbox                               交互菜单（三态判断；已安装第一项查看现有节点）
  ./install.sh install [--with reality,anytls,hy2,cdn,camo] [--port 主端口]
                       [--anytls-port 端口] [--cdn-origin-port 端口|random]
                       [--outbound name=file:reality,anytls]
                       [--node-name-prefix 前缀|none]
                       [--warp free|zero-trust|manual|off --warp-domains 域名列表
                        --warp-org 组织名 --warp-email 邮箱] [--yes]
                                        （--outbound 不写绑定 = 仅存储不绑定）
                                        安装（默认协议全不选，至少选一个协议）
  ./install.sh install-relay [端口] [--yes]
                                        中转机 = install --with ss2022
  ./install.sh show [links|yaml|outbound|all]
                                        查看节点（默认只链接；yaml/outbound/all 按需）
  ./install.sh status                   状态摘要（版本/协议/出站/端口/服务/证书，非交互）
  ./install.sh doctor                   健康自检（服务/端口/证书/DDNS/黄云/伪装站/WARP/资源，只读；有 ✗ 退出码非零）
  ./install.sh test-nodes               节点连通性自测（本机逐个连接节点池，报出口 IP/耗时）
  ./install.sh logs [singbox|nginx|timers] [行数]
                                        查看最近日志（默认 singbox，50 行）
  ./install.sh repair [--yes]           按保存状态修复残缺安装
  ./install.sh ddns                     立即同步 Cloudflare DNS 记录（定时器同款）
  ./install.sh renew-cert               立即检查并续期证书（未临期跳过，定时器同款）
  ./install.sh check-update             统一检查脚本/sing-box/nginx 版本（只查不装）
  ./install.sh update [--yes]           更新 sing-box（官方源校验）
  ./install.sh update --all [--yes]     更新全部可更新项（脚本/sing-box/nginx）
  ./install.sh update-nginx [--yes]     更新 nginx（apt 只升级 nginx 与 stream 模块）
  ./install.sh update-script [--yes]    更新脚本本身（${DEFAULT_UPDATE_URL}）
  ./install.sh uninstall [--yes] [--delete-dns] [--keep-cert|--full]
                                        默认普通卸载（保留证书备份）；--full 全量卸载连证书备份/acme 数据一起删
  ./install.sh enable <功能> [--bind 出站名列表|none] [--yes]
  ./install.sh disable <功能> [--yes]   凭据/绑定/DNS/证书保留
  ./install.sh add-outbound <name> <文件|节点链接> [--bind reality,anytls|all|none] [--yes]
                                        不带 --bind = 不绑定，仅存储出站
  ./install.sh edit-outbound <name> <文件|节点链接> [--bind ...|none] [--yes]
                                        不带 --bind 保留原绑定；--bind none 清空
  ./install.sh set-binding <name> <reality,anytls|all|none> [--yes]
                                        仅中转出站；none 清空绑定仅存储
  ./install.sh list-outbounds
  ./install.sh remove-outbound <name> [--yes]
  ./install.sh set-port <主端口> [--yes]
  ./install.sh set-anytls-port <端口> [--yes]   默认 ${DEFAULT_ANYTLS_PORT}
  ./install.sh set-cdn-origin-port <端口|random> [--yes]
  ./install.sh set-cdn-preferred-domain <域名> [--yes]   默认 ${DEFAULT_CDN_PREFERRED_DOMAIN}
  ./install.sh set-reality-domain <完整域名> [--yes]
  ./install.sh set-domain <camo|cdn> <前缀> [主域名] [--yes]
  ./install.sh set-token [--yes]        更换 CF Token（验证通过才替换）
  ./install.sh reset-credentials [协议|cdn-path|all] [出站名] [--yes]
  ./install.sh warp enable [--mode free|zero-trust|manual] [--org 组织名]
                       [--email 邮箱] [--domains '*.example.com,example.org']
                       [--wg-file 文件] [--yes]
                                        启用 WARP 域名分流（默认关；ZT 输组织名+
                                        邮箱收验证码，IdP 组织改粘贴 token/服务令牌）
  ./install.sh warp disable [--yes]     关闭 WARP（凭据保留，卸载时删）
  ./install.sh warp set-domains <域名列表> [--yes]
  ./install.sh warp rebuild [--org 组织名] [--email 邮箱] [--yes]
                                        重新注册 WARP（别名 re-register；免费版新密钥
                                        注册新账号，ZT 重新走邮箱验证码；失败保留旧配置
                                        不中断服务）
  ./install.sh warp status              WARP 开关/模式/域名数/就绪状态
  ./install.sh set-node-name-prefix [前缀|auto|none] [--yes]
                                        不给参数/none = 清空；auto = 按公网 IP
                                        自动生成国家-公司名首词前缀（如 SG-ZENIX）

非交互输入（环境变量优先，其次 .env）:
  CLOUDFLARE_TOKEN / ZONE_NAME / CAMO_ZONE_NAME（伪装分主域名时）
  CAMO_PREFIX / CDN_PREFIX（只输前缀；或 CAMO_DOMAIN/CDN_DOMAIN 完整域名；
                        CAMO_PREFIX 不给则默认伪装公司名首词小写）
  FEATURES / SINGBOX_PORT / ANYTLS_PORT / CDN_ORIGIN_PORT / CDN_PREFERRED_DOMAIN
  REALITY_DOMAIN / PUBLIC_IPV4 / PUBLIC_IPV6
  NODE_NAME_PREFIX（未给则安装时自动生成国家-公司名首词；none = 无前缀）
  SS_PORT / SS_ALLOW_IP / HY2_OBFS（默认 1）/ ACME_EMAIL / FIREWALL_AUTO
  WARP_MODE（free|zero-trust|manual|off，默认 off）/ WARP_DOMAINS
  WARP_ORG / WARP_EMAIL（ZT 组织名与验证码邮箱）/ WARP_WG_FILE
  WARP_ZT_TOKEN / WARP_ACCESS_CLIENT_ID+SECRET（ZT 非交互备选，只走环境变量）
EOF
}

main() {
    local cmd="" cmd_arg="" cmd_arg2="" cmd_arg3=""
    while [ $# -gt 0 ]; do
        case "$1" in
            install|update|update-all|update-script|update-nginx|check-update|uninstall|list-outbounds|ddns|renew-cert|repair|status|doctor|test-nodes)
                cmd="$1" ;;
            show)
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi ;;
            install-relay)
                cmd="install"
                WITH_FEATURES="ss2022"
                if [ $# -ge 2 ]; then
                    case "$2" in
                        --yes|-y) ;;
                        *) SS_PORT="$2"; export SS_PORT; shift ;;
                    esac
                fi ;;
            add-outbound|edit-outbound)
                cmd="$1"; shift
                [ $# -ge 2 ] || die "用法: $0 ${cmd} <name> <outbound.json> [--bind reality,anytls|all|none]"
                cmd_arg="$1"; cmd_arg2="$2"; shift ;;
            set-binding)
                cmd="$1"; shift
                [ $# -ge 1 ] || die "用法: $0 set-binding <name> <reality,anytls|all|none>"
                cmd_arg="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) cmd_arg2="$2"; shift ;; esac
                fi ;;
            set-domain)
                cmd="$1"; shift
                [ $# -ge 2 ] || die "用法: $0 set-domain <camo|cdn> <前缀> [主域名]"
                cmd_arg="$1"; cmd_arg2="$2"; shift
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) cmd_arg3="$2"; shift ;; esac
                fi ;;
            reset-credentials)
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                fi ;;
            remove-outbound|enable|disable|set-port|set-anytls-port|set-cdn-origin-port|\
            set-cdn-preferred-domain|set-reality-domain)
                cmd="$1"; shift
                [ $# -gt 0 ] || die "用法: $0 ${cmd} <参数>"
                cmd_arg="$1" ;;
            set-node-name-prefix)
                # 参数可选：不给 = 清空前缀
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi ;;
            set-token) cmd="$1" ;;
            logs)
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                fi ;;
            warp)
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in
                        enable|disable|status|rebuild|re-register)
                            shift; cmd_arg="$1" ;;
                        set-domains)
                            shift; cmd_arg="$1"
                            if [ $# -ge 2 ]; then
                                case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                            fi ;;
                        --*) cmd_arg="status" ;;
                        *) die "用法: $0 warp enable|disable|set-domains|status|rebuild|re-register（见 $0 --help）" ;;
                    esac
                else
                    cmd_arg="status"
                fi ;;
            --with) shift; [ $# -gt 0 ] || die "用法: --with reality,anytls,hy2,cdn,ss2022,camo"
                WITH_FEATURES="$1" ;;
            --with=*) WITH_FEATURES="${1#--with=}" ;;
            --port) shift; [ $# -gt 0 ] || die "用法: --port <端口>"
                CLI_PORT="$1" ;;
            --port=*) CLI_PORT="${1#--port=}" ;;
            --anytls-port) shift; [ $# -gt 0 ] || die "用法: --anytls-port <端口>"
                CLI_ANYTLS_PORT="$1" ;;
            --anytls-port=*) CLI_ANYTLS_PORT="${1#--anytls-port=}" ;;
            --node-name-prefix) shift; [ $# -gt 0 ] || die "用法: --node-name-prefix <前缀|none>"
                CLI_NODE_NAME_PREFIX="$1"; CLI_NODE_NAME_PREFIX_SET=1 ;;
            --node-name-prefix=*) CLI_NODE_NAME_PREFIX="${1#--node-name-prefix=}"
                CLI_NODE_NAME_PREFIX_SET=1 ;;
            --cdn-origin-port) shift
                [ $# -gt 0 ] || die "用法: --cdn-origin-port <端口|random>"
                CLI_CDN_ORIGIN_PORT="$1" ;;
            --cdn-origin-port=*) CLI_CDN_ORIGIN_PORT="${1#--cdn-origin-port=}" ;;
            --bind) shift; [ $# -gt 0 ] || die "用法: --bind reality,anytls|all|none"
                CLI_BIND_FEATURES="$1"; CLI_BIND_SET=1 ;;
            --bind=*) CLI_BIND_FEATURES="${1#--bind=}"; CLI_BIND_SET=1 ;;
            --outbound) shift
                [ $# -gt 0 ] || die "用法: --outbound name=file:reality,anytls"
                CLI_OUTBOUND_SPECS+=("$1") ;;
            --outbound=*) CLI_OUTBOUND_SPECS+=("${1#--outbound=}") ;;
            --warp) shift; [ $# -gt 0 ] || die "用法: --warp free|zero-trust|manual|off"
                CLI_WARP_MODE="$1" ;;
            --warp=*) CLI_WARP_MODE="${1#--warp=}" ;;
            --mode) shift; [ $# -gt 0 ] || die "用法: --mode free|zero-trust|manual"
                CLI_WARP_MODE="$1" ;;
            --mode=*) CLI_WARP_MODE="${1#--mode=}" ;;
            --org|--warp-org) shift; [ $# -gt 0 ] || die "用法: --org <组织名>"
                CLI_WARP_ORG="$1" ;;
            --org=*) CLI_WARP_ORG="${1#--org=}" ;;
            --warp-org=*) CLI_WARP_ORG="${1#--warp-org=}" ;;
            --email|--warp-email) shift; [ $# -gt 0 ] || die "用法: --email <邮箱>"
                CLI_WARP_EMAIL="$1" ;;
            --email=*) CLI_WARP_EMAIL="${1#--email=}" ;;
            --warp-email=*) CLI_WARP_EMAIL="${1#--warp-email=}" ;;
            --domains|--warp-domains) shift
                [ $# -gt 0 ] || die "用法: --domains '*.example.com,example.org'"
                CLI_WARP_DOMAINS="$1" ;;
            --domains=*) CLI_WARP_DOMAINS="${1#--domains=}" ;;
            --warp-domains=*) CLI_WARP_DOMAINS="${1#--warp-domains=}" ;;
            --wg-file) shift; [ $# -gt 0 ] || die "用法: --wg-file <wg-quick配置文件>"
                CLI_WARP_WG_FILE="$1" ;;
            --wg-file=*) CLI_WARP_WG_FILE="${1#--wg-file=}" ;;
            --zt-method) shift
                [ $# -gt 0 ] || die "用法: --zt-method otp|token|service-token"
                CLI_WARP_ZT_METHOD="$1" ;;
            --zt-method=*) CLI_WARP_ZT_METHOD="${1#--zt-method=}" ;;
            --firewall-auto) FIREWALL_AUTO_CLI=1 ;;
            --yes|-y) ASSUME_YES=1 ;;
            --all) UPDATE_ALL=1 ;;
            --delete-dns) DELETE_DNS=1 ;;
            --keep-cert) KEEP_CERT=1 ;;
            --full) UNINSTALL_FULL=1 ;;
            -h|--help|help) usage; return 0 ;;
            *) die "未知参数: $1。运行 $0 --help 查看用法。" ;;
        esac
        shift
    done

    # 无命令：交互三态菜单（非交互终端则报具体用法）
    if [ -z "${cmd}" ]; then
        if [ ! -t 0 ]; then
            die "非交互运行请指定命令与参数，如: $0 install --with reality,anytls --yes（缺参数会逐项报错）。$0 --help 查看用法。"
        fi
        require_root
        acquire_lock
        trap on_exit_trap EXIT INT TERM
        case "$(install_state)" in
            installed) menu_installed ;;
            partial) menu_partial ;;
            none) cmd_install ;;
        esac
        return 0
    fi

    if [ "${UNINSTALL_FULL}" -eq 1 ] && [ "${KEEP_CERT}" -eq 1 ]; then
        die "--full（全量卸载删证书）与 --keep-cert（保留证书）冲突，只能选一个。"
    fi
    if [ "${UNINSTALL_FULL}" -eq 1 ] && [ "${cmd}" != "uninstall" ]; then
        die "--full 只用于 uninstall 命令。"
    fi
    case "${cmd}" in
        show|list-outbounds|status|doctor|test-nodes|logs) ;;
        warp) [ "${cmd_arg}" = "status" ] || acquire_lock ;;
        *) acquire_lock ;;
    esac
    trap on_exit_trap EXIT INT TERM
    case "${cmd}" in
        install) cmd_install ;;
        update)
            if [ "${UPDATE_ALL}" -eq 1 ]; then cmd_update_all; else cmd_update_singbox; fi ;;
        update-all) cmd_update_all ;;
        update-script) cmd_update_script ;;
        update-nginx) cmd_update_nginx ;;
        check-update) cmd_check_update ;;
        uninstall) cmd_uninstall ;;
        repair) cmd_repair ;;
        show) cmd_show "${cmd_arg}" ;;
        status) cmd_status ;;
        doctor) cmd_doctor ;;
        test-nodes) cmd_test_nodes ;;
        logs) cmd_logs "${cmd_arg:-singbox}" "${cmd_arg2:-50}" ;;
        enable) cmd_enable "${cmd_arg}" ;;
        disable) cmd_disable "${cmd_arg}" ;;
        add-outbound) cmd_add_outbound "${cmd_arg}" "${cmd_arg2}" ;;
        edit-outbound) cmd_edit_outbound "${cmd_arg}" "${cmd_arg2}" ;;
        set-binding) cmd_set_binding "${cmd_arg}" "${cmd_arg2}" ;;
        list-outbounds) cmd_list_outbounds ;;
        remove-outbound) cmd_remove_outbound "${cmd_arg}" ;;
        set-port) cmd_set_port "${cmd_arg}" ;;
        set-anytls-port) cmd_set_anytls_port "${cmd_arg}" ;;
        set-cdn-origin-port) cmd_set_cdn_origin_port "${cmd_arg}" ;;
        set-cdn-preferred-domain) cmd_set_cdn_preferred_domain "${cmd_arg}" ;;
        set-reality-domain) cmd_set_reality_domain "${cmd_arg}" ;;
        set-domain) cmd_set_domain "${cmd_arg}" "${cmd_arg2}" "${cmd_arg3}" ;;
        set-token) cmd_set_token "${CLOUDFLARE_TOKEN:-}" ;;
        reset-credentials) cmd_reset_credentials "${cmd_arg:-all}" "${cmd_arg2}" ;;
        set-node-name-prefix) cmd_set_node_name_prefix "${cmd_arg}" ;;
        warp) cmd_warp "${cmd_arg:-status}" "${cmd_arg2}" ;;
        ddns) cmd_ddns ;;
        renew-cert) cmd_renew_cert ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
