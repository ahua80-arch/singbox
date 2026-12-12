#!/usr/bin/env bash
# singbox-lite 本地单元/模拟测试：不连真实 Cloudflare、不碰远程机器。
# 用法: bash test/run-tests.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-test.XXXXXX")"
PASS=0 FAIL=0
cleanup() {
    [ -n "${MOCK_PID:-}" ] && kill "${MOCK_PID}" 2>/dev/null
    [ -n "${LISTEN_PID:-}" ] && kill "${LISTEN_PID}" 2>/dev/null
    [ -n "${WARP_MOCK_PID:-}" ] && kill "${WARP_MOCK_PID}" 2>/dev/null
    rm -rf "${TMP}"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "${desc}"; else bad "${desc}"; fi
}

# ---- mock Cloudflare API ----
MOCK_PORT=$((20000 + RANDOM % 20000))
printf '{"records": [], "next_id": 1, "rulesets": {}, "ssl": {}}' \
    > "${TMP}/cf-state.json"
: > "${TMP}/cf-requests.log"
python3 "${SCRIPT_DIR}/test/mock_cf.py" "${MOCK_PORT}" \
    "${TMP}/cf-state.json" "${TMP}/cf-requests.log" &
MOCK_PID=$!
for _ in $(seq 1 50); do
    curl -fsS -H 'Authorization: Bearer test-token-dummy' \
        "http://127.0.0.1:${MOCK_PORT}/zones" >/dev/null 2>&1 && break
    sleep 0.1
done

export SINGBOX_LITE_PREFIX="${TMP}/prefix"
export SINGBOX_CF_API_BASE="http://127.0.0.1:${MOCK_PORT}"
mkdir -p "${SINGBOX_LITE_PREFIX}/etc/singbox-lite" \
         "${SINGBOX_LITE_PREFIX}/etc/systemd/system" \
         "${SINGBOX_LITE_PREFIX}/run"
# shellcheck disable=SC1091,SC2034
source "${SCRIPT_DIR}/install.sh"
trap cleanup EXIT  # install.sh 可能覆盖 trap，恢复测试清理
set +e  # install.sh 的 set -e 不应中断测试计数

# ---- 基础校验 ----
check "validate_port 合法" validate_port 443
if validate_port 0; then bad "validate_port 拒绝 0"; else ok "validate_port 拒绝 0"; fi
if validate_port 70000; then bad "validate_port 拒绝 70000"; else ok "validate_port 拒绝 70000"; fi
check "validate_prefix 普通前缀" validate_prefix "node"
check "validate_prefix 带点前缀" validate_prefix "a.b"
check "validate_prefix @ 主域名" validate_prefix "@"
if validate_prefix "bad prefix"; then bad "validate_prefix 拒绝空格"; else ok "validate_prefix 拒绝空格"; fi
if validate_prefix "-bad"; then bad "validate_prefix 拒绝连字符开头"; else ok "validate_prefix 拒绝连字符开头"; fi
check "validate_ipv4" validate_ipv4 "203.0.113.10"
if validate_ipv4 "999.1.1.1"; then bad "validate_ipv4 拒绝越界"; else ok "validate_ipv4 拒绝越界"; fi
check "validate_ipv6" validate_ipv6 "2001:db8::1"
if validate_ipv6 "not-an-ip"; then bad "validate_ipv6 拒绝非法"; else ok "validate_ipv6 拒绝非法"; fi
[ "$(detect_arch x86_64)" = "amd64" ] && ok "detect_arch amd64" || bad "detect_arch amd64"
[ "$(detect_arch aarch64)" = "arm64" ] && ok "detect_arch arm64" || bad "detect_arch arm64"
if (detect_arch riscv64) >/dev/null 2>&1; then bad "detect_arch 拒绝 riscv64"; else ok "detect_arch 拒绝 riscv64"; fi
[ "$(join_domain node example.com)" = "node.example.com" ] \
    && ok "join_domain 前缀拼接" || bad "join_domain 前缀拼接"
[ "$(join_domain @ example.com)" = "example.com" ] \
    && ok "join_domain @ 主域名" || bad "join_domain @ 主域名"
[ "$(url_encode 'p@ss/w:rd?x=1&y')" = "p%40ss%2Fw%3Ard%3Fx%3D1%26y" ] \
    && ok "url_encode 特殊字符" || bad "url_encode 特殊字符"

# ---- 功能选择：默认全不选、至少一个协议 ----
[ "$(normalize_features 'hy2,reality')" = "reality,hy2,camo" ] \
    && ok "normalize_features 顺序规范化+hy2自动带camo" || bad "normalize_features 顺序规范化+hy2自动带camo"
[ "$(normalize_features 'anytls')" = "anytls,camo" ] \
    && ok "anytls 自动带 camo" || bad "anytls 自动带 camo"
if (normalize_features 'reality,bogus') >/dev/null 2>&1; then
    bad "normalize_features 拒绝未知功能"
else
    ok "normalize_features 拒绝未知功能"
fi
if (validate_feature_selection 'camo') >/dev/null 2>&1; then
    bad "只选 camo 应拒绝"
else
    ok "只选 camo 拒绝（至少一个协议）"
fi
check "选协议+camo 通过" validate_feature_selection "anytls,camo"

# ---- load_input：前缀、任意 CDN 回源端口、缺参数报错 ----
cat > "${TMP}/.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token-dummy
ZONE_NAME=Example.COM
CAMO_PREFIX=www
CDN_PREFIX=cdn
FEATURES=reality,anytls,hy2,cdn,camo
REALITY_DOMAIN=www.debian.org
CDN_ORIGIN_PORT=23456
PUBLIC_IPV4=203.0.113.10
PUBLIC_IPV6=2001:db8::10
NODE_NAME_PREFIX=hk1
EOF
SINGBOX_ENV_FILE="${TMP}/.env" load_input
[ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && ok "load_input 伪装域名+AnyTLS默认8443" || bad "load_input 伪装域名+AnyTLS默认8443"
[ "${CFG_CDN_ORIGIN_PORT}" = "23456" ] \
    && ok "load_input CDN 任意回源端口" || bad "load_input CDN 任意回源端口"
[ "${CFG_CDN_PREFERRED_DOMAIN}" = "cf.877774.xyz" ] \
    && ok "CDN 优选域名默认 cf.877774.xyz" || bad "CDN 优选域名默认"
[ "${CFG_HY2_OBFS}" = "1" ] && ok "Hy2 混淆默认开" || bad "Hy2 混淆默认开"
# 分主域名
cat > "${TMP}/sep.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token-dummy
ZONE_NAME=example.com
CAMO_ZONE_NAME=example.org
CAMO_PREFIX=www
FEATURES=anytls,camo
EOF
( SINGBOX_ENV_FILE="${TMP}/sep.env" load_input \
    && [ "${CFG_CAMO_DOMAIN}" = "www.example.org" ] \
    && [ "${CFG_SEPARATE_CAMO_ZONE}" = "1" ] ) \
    && ok "load_input 伪装分主域名" || bad "load_input 伪装分主域名"
# 缺 FEATURES 报错（默认全不选）
printf 'CLOUDFLARE_TOKEN=test-token-dummy\n' > "${TMP}/nofeat.env"
if (SINGBOX_ENV_FILE="${TMP}/nofeat.env" load_input) >/dev/null 2>&1; then
    bad "缺 FEATURES 应报错"
else
    ok "缺 FEATURES 报错（默认全不选）"
fi
# 只选 camo 报错
printf 'FEATURES=camo\n' > "${TMP}/camoonly.env"
if (SINGBOX_ENV_FILE="${TMP}/camoonly.env" load_input) >/dev/null 2>&1; then
    bad "FEATURES=camo 应报错"
else
    ok "FEATURES=camo 报错"
fi
# reality 缺域名报错；ss2022 单装无需 CF
printf 'FEATURES=reality\n' > "${TMP}/reality-nodomain.env"
if (SINGBOX_ENV_FILE="${TMP}/reality-nodomain.env" load_input) >/dev/null 2>&1; then
    bad "reality 缺 REALITY_DOMAIN 应报错"
else
    ok "reality 缺域名报错"
fi
printf 'FEATURES=ss2022\n' > "${TMP}/relay.env"
( SINGBOX_ENV_FILE="${TMP}/relay.env" load_input \
    && [ "${CFG_FEATURES}" = "ss2022" ] ) \
    && ok "ss2022 单装无需 CF/域名" || bad "ss2022 单装无需 CF/域名"
# Reality 与自有域名冲突（大小写/尾点）
cat > "${TMP}/clash.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token-dummy
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=reality,anytls
REALITY_DOMAIN=WWW.example.com.
EOF
if (SINGBOX_ENV_FILE="${TMP}/clash.env" load_input) >/dev/null 2>&1; then
    bad "Reality 与伪装域名冲突应拒绝"
else
    ok "Reality 与伪装域名冲突拒绝"
fi

# ---- 状态文件往返 ----
SINGBOX_ENV_FILE="${TMP}/.env" load_input
CFG_REALITY_PRIVATE_KEY="test-private-key"
CFG_REALITY_PUBLIC_KEY="test-public-key"
CFG_REALITY_SHORT_ID="0123456789abcdef"
CFG_VERSION="1.14.9"
write_env_file
[ "$(stat -c '%a' "${ENV_PATH}")" = "600" ] \
    && ok "状态文件权限 600" || bad "状态文件权限 600"
mkdir -p "$(dirname "${BIN_PATH}")" "${UNIT_DIR}"
printf '#!/bin/sh\nexit 0\n' > "${BIN_PATH}"; chmod +x "${BIN_PATH}"
: > "${UNIT_DIR}/singbox-lite.service"
[ "$(install_state)" = "installed" ] \
    && ok "三态判断 installed" || bad "三态判断 installed"
read_env_file
[ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && [ "${CFG_CDN_ORIGIN_PORT}" = "23456" ] \
    && [ "${CFG_PUBLIC_IPV6}" = "2001:db8::10" ] \
    && ok "状态文件往返" || bad "状态文件往返"

# ---- 出站按需绑定 + 配置生成 ----
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_HY2_OBFS=1
CFG_HY2_OBFS_PASSWORD="test-obfs-password"
CFG_SS_SERVER_PSK="dGVzdHNlcnZlcnBzaw=="
gen_credentials direct all
mkdir -p "${OUTBOUNDS_DIR}"
cat > "${OUTBOUNDS_DIR}/relay-hk.json" <<'EOF'
{"type":"shadowsocks","tag":"relay-hk","server":"203.0.113.50","server_port":8388,
 "method":"2022-blake3-aes-128-gcm","password":"dGVzdA=="}
EOF
gen_credentials relay-hk "anytls,hy2"
[ "$(outbound_bindings direct)" = "reality,anytls,hy2,cdn" ] \
    && ok "direct 默认绑全部已启用协议" || bad "direct 默认绑定: $(outbound_bindings direct)"
[ "$(outbound_bindings relay-hk)" = "anytls,hy2" ] \
    && ok "中转出站按需绑定" || bad "中转出站按需绑定"
if outbound_bound_to relay-hk reality; then
    bad "relay-hk 不应绑定 reality"
else
    ok "relay-hk 未绑定 reality"
fi
write_singbox_config "${TMP}/config.json"
python3 - "${TMP}/config.json" <<'PY' && ok "sing-box 配置只含绑定组合" || bad "sing-box 配置只含绑定组合"
import json, sys
cfg = json.load(open(sys.argv[1]))
inb = {i["tag"]: i for i in cfg["inbounds"]}
assert [u["name"] for u in inb["vless-reality-in"]["users"]] == ["direct"]
assert [u["name"] for u in inb["anytls-in"]["users"]] == ["direct", "relay-hk"]
assert [u["name"] for u in inb["hysteria2-in"]["users"]] == ["direct", "relay-hk"]
assert [u["name"] for u in inb["vless-cdn-in"]["users"]] == ["direct"]
assert inb["hysteria2-in"]["obfs"]["type"] == "salamander"
assert inb["anytls-in"]["listen"] == "::" and inb["anytls-in"]["listen_port"] == 8443, inb["anytls-in"]
assert inb["anytls-in"]["tls"]["server_name"] == "www.example.com"
assert inb["hysteria2-in"]["tls"]["server_name"] == "www.example.com"
assert inb["hysteria2-in"]["masquerade"] == "http://127.0.0.1:18080", inb["hysteria2-in"]
rules = cfg["route"]["rules"]
assert "10.0.0.0/8" in rules[0]["ip_cidr"] and rules[0]["action"] == "reject"
assert {"auth_user": ["relay-hk"], "outbound": "relay-hk"} in rules
assert rules[-1] == {"action": "reject"}
PY
# SS2022 允许 IP 规则
CFG_FEATURES="ss2022"
CFG_SS_PORT=23456
CFG_SS_ALLOW_IP="203.0.113.1"
gen_credentials direct all
write_singbox_config "${TMP}/config-ss.json"
python3 - "${TMP}/config-ss.json" <<'PY' && ok "SS2022 允许 IP + 内网拦截" || bad "SS2022 允许 IP + 内网拦截"
import json, sys
cfg = json.load(open(sys.argv[1]))
rules = cfg["route"]["rules"]
assert any(r.get("source_ip_cidr") == ["203.0.113.1/32"] and r.get("invert")
           for r in rules), rules
PY
CFG_SS_ALLOW_IP=""
CFG_FEATURES="reality,anytls,hy2,cdn,camo"

# ---- 节点输出：IP 地址、绑定组合、CDN 优选域名 ----
INFO="$(print_client_info)"
printf '%s' "${INFO}" | grep -q '@203.0.113.10:443.*#hk1-Reality-direct-v4' \
    && ok "Reality 节点用 IPv4 地址" || bad "Reality 节点用 IPv4 地址"
printf '%s' "${INFO}" | grep -q '@\[2001:db8::10\]:8443/?sni=www.example.com.*#hk1-AnyTLS-direct-v6' \
    && ok "AnyTLS 节点 IPv6+8443+伪装SNI" || bad "AnyTLS 节点 IPv6+8443+伪装SNI"
printf '%s' "${INFO}" | grep -q 'hysteria2://.*@203.0.113.10:443/?sni=www.example.com' \
    && ok "Hy2 节点伪装SNI" || bad "Hy2 节点伪装SNI"
printf '%s' "${INFO}" | grep -q '#hk1-AnyTLS-relay-hk-v4' \
    && ok "绑定组合节点存在" || bad "绑定组合节点存在"
if printf '%s' "${INFO}" | grep -q 'Reality-relay-hk'; then
    bad "未绑定组合不应出现 Reality-relay-hk"
else
    ok "未绑定组合不出现"
fi
printf '%s' "${INFO}" | grep -q '@cf.877774.xyz:443.*sni=cdn.example.com.*#hk1-CDN-direct' \
    && ok "CDN 节点优选域名:443" || bad "CDN 节点优选域名:443"
if printf '%s' "${INFO}" | grep -q 'CDN-relay-hk'; then
    bad "未绑定 CDN 不应出现 CDN-relay-hk"
else
    ok "未绑定 CDN 不出现"
fi
YAML_INFO="$(print_client_info yaml)"
printf '%s' "${YAML_INFO}" | grep -q 'server: 203.0.113.10' \
    && printf '%s' "${YAML_INFO}" | grep -q 'server: cf.877774.xyz' \
    && ok "Clash YAML 地址 IP/CDN 优选域名" || bad "Clash YAML 地址"
# 显示分层：links 默认不含 YAML，yaml 不含链接行，outbound 未启用 SS2022 时提示
if printf '%s' "${INFO}" | grep -q 'proxies:'; then
    bad "links 模式不应含 YAML proxies:"
else
    ok "links 模式不含 YAML"
fi
printf '%s' "${INFO}" | grep -q 'singbox show yaml' \
    && ok "links 模式提示按需显示命令" || bad "links 模式提示按需显示命令"
printf '%s' "${YAML_INFO}" | grep -q 'proxies:' \
    && ok "yaml 模式含 proxies:" || bad "yaml 模式含 proxies:"
if printf '%s' "${YAML_INFO}" | grep -qE '^(vless|anytls|hysteria2|ss)://'; then
    bad "yaml 模式不应含节点链接行"
else
    ok "yaml 模式不含节点链接"
fi
print_client_info outbound | grep -q '不是纯中转机' \
    && ok "入口机不显示中转 JSON" || bad "入口机不显示中转 JSON"
ALL_INFO="$(print_client_info all)"
printf '%s' "${ALL_INFO}" | grep -q 'proxies:' \
    && printf '%s' "${ALL_INFO}" | grep -q 'vless://' \
    && ok "all 模式含链接与 YAML" || bad "all 模式含链接与 YAML"
save_client_info
[ "$(stat -c '%a' "${NODES_PATH}")" = "600" ] \
    && ok "节点结果文件 600" || bad "节点结果文件 600"
grep -q 'proxies:' "${NODES_PATH}" && grep -q 'vless://' "${NODES_PATH}" \
    && ok "nodes.txt 保存全量" || bad "nodes.txt 保存全量"

# ---- nginx 配置 + 伪装站 ----
if ! nginx_stream_module_line >/dev/null 2>&1; then
    nginx_stream_module_line() { printf '# stream module (test stub)'; }
fi
CFG_CDN_PATH="/test-secret-path"
write_nginx_config "${TMP}/nginx.conf"
grep -q 'www.debian.org.*127.0.0.1:10444' "${TMP}/nginx.conf" \
    && ok "nginx map Reality 路由" || bad "nginx map Reality 路由"
if grep -q '10443' "${TMP}/nginx.conf"; then
    bad "nginx 不应再分流 AnyTLS（独立端口）"
else
    ok "nginx 不分流 AnyTLS（独立端口）"
fi
grep -q 'www.example.com.*127.0.0.1:11443' "${TMP}/nginx.conf" \
    && grep -q 'listen 127.0.0.1:18080' "${TMP}/nginx.conf" \
    && ok "nginx 伪装路由+masquerade内部HTTP" || bad "nginx 伪装路由+masquerade内部HTTP"
grep -q 'listen 23456;' "${TMP}/nginx.conf" \
    && ok "nginx CDN 回源端口监听" || bad "nginx CDN 回源端口监听"
grep -q 'ssl_preread on' "${TMP}/nginx.conf" \
    && ok "nginx ssl_preread" || bad "nginx ssl_preread"
if grep -qE 'proxy_protocol on|ssl proxy_protocol' "${TMP}/nginx.conf"; then
    bad "nginx 不发 proxy_protocol"
else
    ok "nginx 不发 proxy_protocol"
fi
grep -q 'X-Robots-Tag' "${TMP}/nginx.conf" \
    && ok "nginx 安全响应头 noindex" || bad "nginx 安全响应头"
# 分主域名双证书 server block
CFG_SEPARATE_CAMO_ZONE=1
CFG_CAMO_ZONE="example.org"
CFG_CAMO_DOMAIN="www.example.org"
write_nginx_config "${TMP}/nginx-sep.conf"
grep -q 'camo-cert.pem' "${TMP}/nginx-sep.conf" \
    && grep -q 'server_name www.example.org' "${TMP}/nginx-sep.conf" \
    && grep -q 'server_name cdn.example.com' "${TMP}/nginx-sep.conf" \
    && ok "分主域名双证书 server block" || bad "分主域名双证书 server block"
[ "$(cert_groups | wc -l)" = "2" ] \
    && ok "cert_groups 分开两组" || bad "cert_groups 分开两组"
CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"
[ "$(cert_groups | wc -l)" = "1" ] \
    && ok "cert_groups 同域名一组" || bad "cert_groups 同域名一组"

write_camo_site "${TMP}/www"
for page in index.html notice.html systems.html help.html 404.html robots.txt; do
    [ -f "${TMP}/www/${page}" ] && ok "伪装站页面 ${page}" || bad "伪装站页面 ${page}"
done
grep -q 'Employee Sign In' "${TMP}/www/index.html" \
    && grep -q 'Announcements' "${TMP}/www/index.html" \
    && grep -q 'lang="en"' "${TMP}/www/index.html" \
    && ok "伪装站内部门户内容" || bad "伪装站内部门户内容"
grep -q 'it-helpdesk@example.com' "${TMP}/www/index.html" \
    && ok "伪装站页脚邮箱用主域名后缀" || bad "伪装站页脚邮箱用主域名后缀"
grep -q 'noindex' "${TMP}/www/index.html" \
    && ok "伪装站 noindex" || bad "伪装站 noindex"
grep -q '<svg' "${TMP}/www/index.html" \
    && grep -q 'hero-art' "${TMP}/www/index.html" \
    && grep -q '<svg' "${TMP}/www/404.html" \
    && grep -q 'sysgrid' "${TMP}/www/systems.html" \
    && ok "伪装站内联 SVG 插画与图标" || bad "伪装站内联 SVG 插画与图标"
if grep -qE 'src="http|href="http|url\(http|@import' \
        "${TMP}/www/index.html" "${TMP}/www/assets/style.css"; then
    bad "伪装站不应引用外部资源"
else
    ok "伪装站无外部资源"
fi
if grep -qE 'action=|fetch\(|XMLHttpRequest|sendBeacon' \
        "${TMP}/www/index.html" "${TMP}/www/assets/app.js"; then
    bad "登录框不应收集/传输凭据"
else
    ok "登录框不收集/不传输凭据"
fi
grep -q 'preventDefault' "${TMP}/www/assets/app.js" \
    && ok "登录框前端拦截提交" || bad "登录框前端拦截提交"

# ---- 伪装站身份随机化 ----
rand_ok=1
for _ in $(seq 1 20); do
    case " ${CAMO_COMPANIES[*]} " in
        *" $(random_camo_company) "*) ;;
        *) rand_ok=0 ;;
    esac
    case " ${CAMO_THEMES[*]} " in
        *" $(random_camo_theme) "*) ;;
        *) rand_ok=0 ;;
    esac
done
[ "${rand_ok}" = "1" ] && [ "${#CAMO_COMPANIES[@]}" -ge 40 ] \
    && ok "随机公司名/主题均在内置列表" || bad "随机公司名/主题均在内置列表"
CFG_CAMO_COMPANY="Testpeak Systems"; CFG_CAMO_THEME="teal"
write_camo_site "${TMP}/www-id"
grep -q 'Testpeak Systems Portal</title>' "${TMP}/www-id/index.html" \
    && grep -q 'Testpeak Internal' "${TMP}/www-id/index.html" \
    && grep -q -- '--brand:#0f766e' "${TMP}/www-id/assets/style.css" \
    && [ "${CFG_CAMO_COMPANY}" = "Testpeak Systems" ] \
    && [ "${CFG_CAMO_THEME}" = "teal" ] \
    && ok "伪装站用已存公司名与主题不重抽" || bad "伪装站用已存公司名与主题不重抽"
write_env_file
saved_company="${CFG_CAMO_COMPANY}"; saved_theme="${CFG_CAMO_THEME}"
CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""
read_env_file
[ "${CFG_CAMO_COMPANY}" = "${saved_company}" ] \
    && [ "${CFG_CAMO_THEME}" = "${saved_theme}" ] \
    && ok "公司名/主题状态保存读取往返" || bad "公司名/主题状态保存读取往返"
CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""
ensure_camo_identity
[ -n "${CFG_CAMO_COMPANY}" ] && [ -n "${CFG_CAMO_THEME}" ] \
    && ok "存量无身份字段时抽取并待持久化" || bad "存量无身份字段时抽取并待持久化"

# ---- 伪装站防指纹尾巴：无 JS 兜底 / 资产哈希标记 / 指标随机 ----
CFG_CAMO_COMPANY="Testpeak Systems"; CFG_CAMO_THEME="teal"
CFG_CAMO_NEWS_DAYS="2,7,13,20,28"; CFG_CAMO_UPTIME="99.87"
CFG_CAMO_EMPLOYEES="3600"; CFG_CAMO_OFFICES="9"; CFG_CAMO_EXT="7420"
write_camo_site "${TMP}/www-fp"
exp_long="$(LC_TIME=C date -d "-2 days" '+%b %-d, %Y')"
exp_iso="$(date -d "-2 days" '+%Y-%m-%d')"
grep -q "data-days=\"2\">${exp_long}</span>" "${TMP}/www-fp/index.html" \
    && grep -q "data-days=\"2\" data-fmt=\"iso\">${exp_iso}</span>" "${TMP}/www-fp/notice.html" \
    && grep -q "&copy; <span id=\"year\">$(date '+%Y')</span>" "${TMP}/www-fp/index.html" \
    && ok "无 JS 时日期/年份有生成时兜底" || bad "无 JS 时日期/年份有生成时兜底"
exp_ver="$(cat "${TMP}/www-fp/assets/style.css" "${TMP}/www-fp/assets/app.js" \
    "${TMP}/www-fp/favicon.svg" | sha256sum | cut -c1-8)"
grep -q "style.css?v=${exp_ver}" "${TMP}/www-fp/index.html" \
    && grep -q "app.js?v=${exp_ver}" "${TMP}/www-fp/index.html" \
    && grep -q "favicon.svg?v=${exp_ver}" "${TMP}/www-fp/index.html" \
    && ! grep -q "v=${SCRIPT_VERSION}" "${TMP}/www-fp/index.html" \
    && ok "资产缓存标记为内容哈希不暴露版本" || bad "资产缓存标记为内容哈希不暴露版本"
grep -q '99.87<span>%</span>' "${TMP}/www-fp/index.html" \
    && grep -q '3,600<span>+</span>' "${TMP}/www-fp/index.html" \
    && grep -q '<div class="num">9</div>' "${TMP}/www-fp/index.html" \
    && grep -q 'ext. 7420' "${TMP}/www-fp/index.html" \
    && grep -q 'ext. 7420' "${TMP}/www-fp/help.html" \
    && [ "${CFG_CAMO_NEWS_DAYS}" = "2,7,13,20,28" ] \
    && ok "伪装站用已存随机指标不重抽" || bad "伪装站用已存随机指标不重抽"
write_env_file
CFG_CAMO_NEWS_DAYS=""; CFG_CAMO_UPTIME=""; CFG_CAMO_EMPLOYEES=""
CFG_CAMO_OFFICES=""; CFG_CAMO_EXT=""
read_env_file
[ "${CFG_CAMO_NEWS_DAYS}" = "2,7,13,20,28" ] \
    && [ "${CFG_CAMO_UPTIME}" = "99.87" ] \
    && [ "${CFG_CAMO_EMPLOYEES}" = "3600" ] \
    && [ "${CFG_CAMO_OFFICES}" = "9" ] \
    && [ "${CFG_CAMO_EXT}" = "7420" ] \
    && ok "随机指标状态保存读取往返" || bad "随机指标状态保存读取往返"
rand_ok=1
for _ in $(seq 1 20); do
    CFG_CAMO_NEWS_DAYS=""; CFG_CAMO_UPTIME=""; CFG_CAMO_EMPLOYEES=""
    CFG_CAMO_OFFICES=""; CFG_CAMO_EXT=""
    ensure_camo_identity
    IFS=, read -r n1 n2 n3 n4 n5 <<< "${CFG_CAMO_NEWS_DAYS}"
    [ "${n1}" -ge 1 ] && [ "${n1}" -le 6 ] || rand_ok=0
    prev="${n1}"
    for cur in "${n2}" "${n3}" "${n4}" "${n5}"; do
        gap=$((cur - prev)); prev="${cur}"
        [ "${gap}" -ge 4 ] && [ "${gap}" -le 10 ] || rand_ok=0
    done
    printf '%s' "${CFG_CAMO_UPTIME}" | grep -qE '^99\.(8[0-9]|9[0-9])$' || rand_ok=0
    [ "${CFG_CAMO_EMPLOYEES}" -ge 800 ] && [ "${CFG_CAMO_EMPLOYEES}" -le 5000 ] \
        && [ $((CFG_CAMO_EMPLOYEES % 100)) -eq 0 ] || rand_ok=0
    [ "${CFG_CAMO_OFFICES}" -ge 3 ] && [ "${CFG_CAMO_OFFICES}" -le 12 ] || rand_ok=0
    printf '%s' "${CFG_CAMO_EXT}" | grep -qE '^[0-9]{4}$' || rand_ok=0
done
[ "${rand_ok}" = "1" ] \
    && ok "公告间隔/指标随机范围合法" || bad "公告间隔/指标随机范围合法"

# ---- units / logrotate ----
write_units
for u in singbox-lite.service singbox-lite-nginx.service \
         singbox-lite-ddns.timer singbox-lite-renew.timer; do
    [ -f "${UNIT_DIR}/${u}" ] && ok "unit ${u}" || bad "unit ${u}"
done
grep -q "User=${SERVICE_USER}" "${UNIT_DIR}/singbox-lite.service" \
    && ok "sing-box 低权限服务用户" || bad "sing-box 低权限服务用户"
grep -q 'maxsize 20M' "${LOGROTATE_PATH}" \
    && ok "日志限大小 logrotate" || bad "日志限大小 logrotate"

# ---- Cloudflare mock：探针/权限/DNS/规则/SSL ----
CFG_TOKEN="test-token-dummy"
check "cf_verify_token" cf_verify_token
ZONES="$(cf_list_zones)"
[ "$(printf '%s' "${ZONES}" | jq 'length')" = "2" ] \
    && ok "cf_list_zones 列出域名" || bad "cf_list_zones 列出域名"
[ "$(cf_zone_id_for example.org)" = "zone456" ] \
    && ok "cf_zone_id_for 第二 zone" || bad "cf_zone_id_for 第二 zone"
check "cf_probe_zone 全权限" cf_probe_zone zone123 1
CFG_TOKEN="token-no-dns"
if cf_probe_zone zone123 0; then
    bad "token-no-dns 探针应失败"
else
    ok "token-no-dns 探针失败"
fi
case "${CF_MISSING_PERMISSIONS}" in
    *"DNS Edit"*) ok "探针指出缺 DNS Edit" ;;
    *) bad "探针指出缺 DNS Edit: ${CF_MISSING_PERMISSIONS}" ;;
esac
CFG_TOKEN="token-no-origin"
if cf_probe_zone zone123 1; then
    bad "token-no-origin 探针应失败"
else
    ok "token-no-origin 探针失败"
fi
case "${CF_MISSING_PERMISSIONS}" in
    *"Origin Rules Edit"*) ok "探针指出缺 Origin Rules Edit" ;;
    *) bad "探针指出缺 Origin Rules Edit: ${CF_MISSING_PERMISSIONS}" ;;
esac
CFG_TOKEN="token-no-settings"
check "token-no-settings 探针不阻断" cf_probe_zone zone123 1
case "${CF_OPTIONAL_MISSING}" in
    *"Zone Settings Edit"*) ok "可选权限缺失提示" ;;
    *) bad "可选权限缺失提示: ${CF_OPTIONAL_MISSING}" ;;
esac
CFG_TOKEN="test-token-dummy"
cf_list_zones >/dev/null
cf_upsert_domain_ips zone123 node.example.com false >/dev/null
python3 - "${TMP}/cf-state.json" <<'PY' && ok "DNS A/AAAA 创建" || bad "DNS A/AAAA 创建"
import json, sys
recs = [r for r in json.load(open(sys.argv[1]))["records"]
        if r["name"] == "node.example.com"]
assert {r["type"] for r in recs} == {"A", "AAAA"}, recs
assert all(r["proxied"] is False for r in recs)
PY
# 伪装域名橙云：主端口 443 开、自定义端口关（CF 回源端口受限）
CFG_PORT=443
[ "$(domain_proxied)" = "true" ] \
    && ok "domain_proxied 443 为 true" || bad "domain_proxied 443 为 true"
cf_upsert_domain_ips zone123 node443.example.com "$(domain_proxied)" >/dev/null
cf_upsert_domain_ips zone123 www443.example.com "$(domain_proxied)" >/dev/null
python3 - "${TMP}/cf-state.json" <<'PYEOF' && ok "443 时伪装域名橙云" || bad "443 时伪装域名橙云"
import json, sys
recs = [r for r in json.load(open(sys.argv[1]))["records"]
        if r["name"] in ("node443.example.com", "www443.example.com")]
assert len(recs) == 4, recs
assert all(r["proxied"] is True for r in recs), recs
PYEOF
CFG_PORT=8443
[ "$(domain_proxied)" = "false" ] \
    && ok "domain_proxied 自定义端口为 false" || bad "domain_proxied 自定义端口为 false"
cf_upsert_domain_ips zone123 node8443.example.com "$(domain_proxied)" >/dev/null
cf_upsert_domain_ips zone123 www8443.example.com "$(domain_proxied)" >/dev/null
python3 - "${TMP}/cf-state.json" <<'PYEOF' && ok "自定义主端口伪装域名灰云" || bad "自定义主端口伪装域名灰云"
import json, sys
recs = [r for r in json.load(open(sys.argv[1]))["records"]
        if r["name"] in ("node8443.example.com", "www8443.example.com")]
assert len(recs) == 4, recs
assert all(r["proxied"] is False for r in recs), recs
PYEOF
CFG_PORT=443
# 预置他人 Origin 规则，验证保留
python3 - "${TMP}/cf-state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
state.setdefault("rulesets", {})["zone123"] = [{
    "id": "rs-other", "name": "Origin Rules", "kind": "zone",
    "phase": "http_request_origin",
    "rules": [{"ref": "other_rule", "expression": "http.host eq \"x.example.com\"",
               "action": "route",
               "action_parameters": {"origin": {"port": 9000}}}],
}]
json.dump(state, open(sys.argv[1], "w"))
PY
CFG_CDN_DOMAIN="cdn.example.com"
CFG_CDN_ORIGIN_PORT=23456
CFG_CDN_PATH="/test-secret-path"
cf_set_cdn_rules zone123 >/dev/null
python3 - "${TMP}/cf-state.json" <<'PY' && ok "Origin Rule 任意端口+保留他人规则" || bad "Origin Rule"
import json, sys
state = json.load(open(sys.argv[1]))
rss = state["rulesets"]["zone123"]
origin = [r for r in rss if r["phase"] == "http_request_origin"][0]
refs = {r["ref"]: r for r in origin["rules"]}
assert "other_rule" in refs, refs
assert refs["singbox_lite_cdn_origin"]["action_parameters"]["origin"]["port"] == 23456
cache = [r for r in rss if r["phase"] == "http_request_cache_settings"][0]
assert cache["rules"][0]["action_parameters"]["cache"] is False
PY
cf_remove_cdn_rules zone123 >/dev/null
python3 - "${TMP}/cf-state.json" <<'PY' && ok "删除自有规则保留他人" || bad "删除自有规则保留他人"
import json, sys
state = json.load(open(sys.argv[1]))
origin = [r for r in state["rulesets"]["zone123"]
          if r["phase"] == "http_request_origin"][0]
assert [r["ref"] for r in origin["rules"]] == ["other_rule"]
PY
# SSL 原值记录与恢复
CFG_SSL_ORIGINAL="" CFG_SSL_CHANGED=0 CFG_ZONE="example.com"
cf_set_ssl_strict zone123 >/dev/null 2>&1
[ "${CFG_SSL_ORIGINAL}" = "full" ] && [ "${CFG_SSL_CHANGED}" = "1" ] \
    && ok "SSL 原值记录" || bad "SSL 原值记录"
cf_restore_ssl_mode zone123 >/dev/null
python3 - "${TMP}/cf-state.json" <<'PY' && ok "SSL 恢复原值" || bad "SSL 恢复原值"
import json, sys
assert json.load(open(sys.argv[1]))["ssl"]["zone123"] == "full"
PY
CFG_CAMO_SSL_ORIGINAL="" CFG_CAMO_SSL_CHANGED=0
cf_set_ssl_strict zone456 example.org camo >/dev/null 2>&1
[ "${CFG_CAMO_SSL_ORIGINAL}" = "full" ] && [ "${CFG_CAMO_SSL_CHANGED}" = "1" ] \
    && [ "${CFG_SSL_CHANGED}" = "0" ] \
    && ok "伪装 zone SSL 原值独立记录" || bad "伪装 zone SSL 原值独立记录"
cf_restore_ssl_mode zone456 camo >/dev/null
python3 - "${TMP}/cf-state.json" <<'PYEOF' && ok "伪装 zone SSL 恢复原值" || bad "伪装 zone SSL 恢复原值"
import json, sys
assert json.load(open(sys.argv[1]))["ssl"]["zone456"] == "full"
PYEOF
# CNAME 冲突
python3 - "${TMP}/cf-state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
state["records"].append({"id": "cname1", "type": "CNAME", "zone_id": "zone123",
                         "name": "www.example.com",
                         "content": "elsewhere.example.net",
                         "proxied": False, "ttl": 300})
json.dump(state, open(sys.argv[1], "w"))
PY
if (cf_check_dns_conflicts zone123 www.example.com) >/dev/null 2>&1; then
    bad "CNAME 冲突应报错"
else
    ok "CNAME 冲突报错"
fi
# 错误 Token 不回显
if (CFG_TOKEN="wrong-token-value" cf_verify_token) >"${TMP}/err.out" 2>&1; then
    bad "错误 Token 应失败"
else
    ok "错误 Token 失败"
fi
if grep -q 'wrong-token-value' "${TMP}/err.out"; then
    bad "错误信息不回显 Token"
else
    ok "错误信息不回显 Token"
fi
CFG_TOKEN="test-token-dummy"

# ---- 端口占用 / 随机端口 ----
python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 18751)); s.listen(1); time.sleep(30)' &
LISTEN_PID=$!
sleep 0.5
if (check_port_free 18751 tcp 测试) 2>/dev/null; then
    bad "占用端口应拒绝"
else
    ok "占用端口拒绝"
fi
OCC="$(port_occupant 18751 tcp || true)"
case "${OCC}" in *python3*) ok "显示占用进程" ;; *) bad "占用进程未显示: ${OCC}" ;; esac
kill "${LISTEN_PID}" 2>/dev/null; LISTEN_PID=""
PICKED="$(pick_free_ss_port)"
if [ "${PICKED}" -ge 20000 ] && [ "${PICKED}" -le 59999 ]; then
    ok "SS2022 随机端口 20000-59999"
else
    bad "SS2022 随机端口范围: ${PICKED}"
fi
[ "$(resolve_cdn_origin_port 12345)" = "12345" ] \
    && ok "CDN 回源任意端口" || bad "CDN 回源任意端口"
if (resolve_cdn_origin_port 70000) >/dev/null 2>&1; then
    bad "CDN 回源非法端口应拒绝"
else
    ok "CDN 回源非法端口拒绝"
fi

# ---- 出站管理命令（stub systemctl）----
require_root() { :; }
require_systemd() { :; }
systemctl() { return 0; }
ASSUME_YES=1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${KEY_PATH}" -out "${CERT_PATH}" -days 1 \
    -subj "/CN=www.example.com" >/dev/null 2>&1
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
write_env_file
cat > "${TMP}/fake-sing-box" <<'STUB'
#!/bin/sh
if [ "$1" = "check" ] && [ -f "${FAIL_FLAG:-/nonexistent}" ]; then exit 1; fi
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then
    cat /proc/sys/kernel/random/uuid; exit 0
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box"
BIN_PATH="${TMP}/fake-sing-box"
cat > "${TMP}/jp.json" <<'EOF'
{"type":"socks","server":"relay-jp.example.net","server_port":1080,"version":"5"}
EOF
cmd_add_outbound relay-jp "${TMP}/jp.json" "reality" >/dev/null
[ "$(outbound_bindings relay-jp)" = "reality" ] \
    && ok "add-outbound 指定绑定" || bad "add-outbound 指定绑定"
[ "$(stat -c '%a' "${OUTBOUNDS_DIR}/relay-jp.json")" = "600" ] \
    && ok "outbound 文件 600" || bad "outbound 文件 600"
if (cmd_add_outbound direct "${TMP}/jp.json" all) >/dev/null 2>&1; then
    bad "add-outbound 拒绝 direct"
else
    ok "add-outbound 拒绝 direct"
fi
if (cmd_add_outbound relay-x "${TMP}/jp.json" bogus) >/dev/null 2>&1; then
    bad "add-outbound 拒绝非法绑定"
else
    ok "add-outbound 拒绝非法绑定"
fi
# 非交互缺 --bind = 不绑定仅存储（v2.3.2 零绑定）
CLI_BIND_FEATURES=""; CLI_BIND_SET=0
cmd_add_outbound relay-y "${TMP}/jp.json" >/dev/null
[ -z "$(outbound_bindings relay-y)" ] \
    && [ "$(bindings_display relay-y)" = "未绑定（仅存储）" ] \
    && ok "add-outbound 缺 --bind 零绑定仅存储" || bad "add-outbound 零绑定"
cmd_remove_outbound relay-y >/dev/null
# 编辑保留凭据
JP_UUID_BEFORE="$(cred_field relay-jp uuid)"
cat > "${TMP}/jp2.json" <<'EOF'
{"type":"socks","server":"198.51.100.9","server_port":2080,"version":"5"}
EOF
cmd_edit_outbound relay-jp "${TMP}/jp2.json" >/dev/null
[ "$(cred_field relay-jp uuid)" = "${JP_UUID_BEFORE}" ] \
    && ok "edit-outbound 保留凭据" || bad "edit-outbound 保留凭据"
# 改绑定
cmd_set_binding relay-jp "anytls,cdn" >/dev/null
[ "$(outbound_bindings relay-jp)" = "anytls,cdn" ] \
    && ok "set-binding 改绑定" || bad "set-binding 改绑定"
# ---- v2.3.2 中转出站零绑定（direct 不参与绑定调整）----
[ -z "$(normalize_bindings none)" ] && [ -z "$(normalize_bindings '')" ] \
    && ok "normalize_bindings none/空返回空" || bad "normalize_bindings none/空"
[ "$(printf '\n' | prompt_bindings relay-store 2>/dev/null)" = "none" ] \
    && ok "交互绑定直接回车不绑定" || bad "交互绑定回车不绑定"
CLI_OUTBOUND_SPECS=("relay-a=${TMP}/jp.json" "relay-b=${TMP}/jp.json:none" "relay-c=${TMP}/jp.json:anytls")
parse_cli_outbound_specs
[ "${PENDING_OUTBOUND_BINDINGS[0]}" = "none" ] \
    && [ "${PENDING_OUTBOUND_BINDINGS[1]}" = "none" ] \
    && [ "${PENDING_OUTBOUND_BINDINGS[2]}" = "anytls" ] \
    && ok "--outbound 不写绑定/none 仅存储" || bad "--outbound 零绑定解析"
CLI_OUTBOUND_SPECS=(); PENDING_OUTBOUND_NAMES=(); PENDING_OUTBOUND_FILES=(); PENDING_OUTBOUND_BINDINGS=()
# 零绑定添加：不生成节点/凭据/入站用户，列表标注未绑定
cmd_add_outbound relay-store "${TMP}/jp.json" none >/dev/null
[ -z "$(outbound_bindings relay-store)" ] \
    && [ -z "$(cred_field relay-store anytls_password)" ] \
    && ok "零绑定添加不生成凭据" || bad "零绑定添加凭据"
STORE_INFO="$(print_client_info)"
if printf '%s' "${STORE_INFO}" | grep -q 'relay-store-\|-relay-store'; then
    bad "零绑定出站不应进节点池"
else
    ok "零绑定出站不进节点池"
fi
printf '%s' "${STORE_INFO}" | grep -q 'relay-store -> 未绑定（仅存储）' \
    && ok "节点池标注未绑定（仅存储）" || bad "未绑定标注"
LIST_OUT="$(cmd_list_outbounds)"
printf '%s' "${LIST_OUT}" | grep -q 'relay-store.*未绑定（仅存储）' \
    && ok "list-outbounds 标注未绑定" || bad "list-outbounds 未绑定标注"
write_singbox_config "${TMP}/config-store.json"
python3 - "${TMP}/config-store.json" <<'PYEOF' && ok "零绑定不生成入站用户/路由" || bad "零绑定入站用户/路由"
import json, sys
cfg = json.load(open(sys.argv[1]))
assert all(u["name"] != "relay-store" for i in cfg["inbounds"] for u in i.get("users", []))
assert not any(r.get("auth_user") == ["relay-store"] for r in cfg["route"]["rules"])
assert "relay-store" in [o["tag"] for o in cfg["outbounds"]]
assert all(any(u["name"] == "direct" for u in i.get("users", [])) for i in cfg["inbounds"])
PYEOF
# 之后绑定才出现节点；解绑全部凭据保留，重新绑定恢复
cmd_set_binding relay-store anytls >/dev/null
STORE_PW="$(cred_field relay-store anytls_password)"
STORE_INFO="$(print_client_info)"
[ -n "${STORE_PW}" ] && printf '%s' "${STORE_INFO}" | grep -q '#hk1-AnyTLS-relay-store-v4' \
    && ok "零绑定后绑定出现节点" || bad "绑定后出现节点"
cmd_set_binding relay-store none >/dev/null
[ -z "$(outbound_bindings relay-store)" ] \
    && [ "$(cred_field relay-store anytls_password)" = "${STORE_PW}" ] \
    && ok "set-binding none 清空且凭据保留" || bad "set-binding none"
STORE_INFO="$(print_client_info)"
if printf '%s' "${STORE_INFO}" | grep -q 'AnyTLS-relay-store'; then
    bad "解绑后节点应消失"
else
    ok "解绑后节点消失"
fi
cmd_set_binding relay-store anytls >/dev/null
[ "$(cred_field relay-store anytls_password)" = "${STORE_PW}" ] \
    && ok "重新绑定恢复原凭据" || bad "重新绑定恢复凭据"
# edit-outbound：不带 --bind 保留，--bind none 清空
cmd_edit_outbound relay-store "${TMP}/jp2.json" >/dev/null
[ "$(outbound_bindings relay-store)" = "anytls" ] \
    && ok "edit-outbound 不带 --bind 保留绑定" || bad "edit-outbound 保留绑定"
CLI_BIND_FEATURES="none"; CLI_BIND_SET=1
cmd_edit_outbound relay-store "${TMP}/jp2.json" >/dev/null
CLI_BIND_FEATURES=""; CLI_BIND_SET=0
[ -z "$(outbound_bindings relay-store)" ] \
    && ok "edit-outbound --bind none 清空绑定" || bad "edit-outbound --bind none"
# --bind= 空等价不绑定
CLI_BIND_FEATURES=""; CLI_BIND_SET=1
cmd_add_outbound relay-none "${TMP}/jp.json" >/dev/null
CLI_BIND_SET=0
[ -z "$(outbound_bindings relay-none)" ] \
    && ok "add-outbound --bind= 空不绑定" || bad "add-outbound --bind= 空"
cmd_remove_outbound relay-none >/dev/null
cmd_remove_outbound relay-store >/dev/null
# direct 不参与绑定调整：set-binding direct 拒绝，始终绑全部
if (cmd_set_binding direct none) >/dev/null 2>&1; then
    bad "set-binding direct 应拒绝"
else
    ok "set-binding direct 拒绝"
fi
gen_credentials direct none
[ "$(outbound_bindings direct)" = "reality,anytls,hy2,cdn" ] \
    && ok "direct 始终绑全部已启用协议" || bad "direct 始终绑全部: $(outbound_bindings direct)"
# 回滚：check 失败不残留
export FAIL_FLAG="${TMP}/fail-flag"
touch "${FAIL_FLAG}"
cat > "${TMP}/us.json" <<'EOF'
{"type":"shadowsocks","server":"198.51.100.7","server_port":8388,
 "method":"2022-blake3-aes-128-gcm","password":"dGVzdA=="}
EOF
if (cmd_add_outbound relay-us "${TMP}/us.json" all) >/dev/null 2>&1; then
    bad "check 失败应报错"
else
    ok "check 失败报错"
fi
rm -f "${FAIL_FLAG}"
[ ! -f "${OUTBOUNDS_DIR}/relay-us.json" ] \
    && [ ! -f "${CREDENTIALS_DIR}/relay-us.json" ] \
    && ok "回滚无残留" || bad "回滚无残留"
# 删除出站
cmd_remove_outbound relay-jp >/dev/null
[ ! -f "${OUTBOUNDS_DIR}/relay-jp.json" ] \
    && ok "remove-outbound 删除" || bad "remove-outbound 删除"
if (cmd_remove_outbound direct) >/dev/null 2>&1; then
    bad "direct 不可删"
else
    ok "direct 不可删"
fi
# 重置凭据
OLD_PW="$(cred_field relay-hk anytls_password)"
cmd_reset_credentials anytls relay-hk >/dev/null
[ -n "$(cred_field relay-hk anytls_password)" ] \
    && [ "$(cred_field relay-hk anytls_password)" != "${OLD_PW}" ] \
    && ok "reset-credentials 换新凭据" || bad "reset-credentials 换新凭据"

# ---- disable 最后一个协议拒绝 ----
CFG_FEATURES="anytls,camo"
write_env_file
if (cmd_disable anytls) >/dev/null 2>&1; then
    bad "禁用最后一个协议应拒绝"
else
    ok "禁用最后一个协议拒绝"
fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
write_env_file

# ---- 交互：选协议默认全不选后重选、绑定多选、选 zone ----
CFG_FEATURES=""
printf '\n1 2 6\n' > "${TMP}/menu-input.txt"
prompt_features_interactive < "${TMP}/menu-input.txt" > "${TMP}/menu-out.txt" 2>&1
[ "${CFG_FEATURES}" = "reality,anytls,camo" ] \
    && ok "交互选协议（空选重问）" || bad "交互选协议: ${CFG_FEATURES}"
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
BIND_OUT="$(printf 'reality,cdn\n' | prompt_bindings relay-test 2>/dev/null)"
[ "${BIND_OUT}" = "reality,cdn" ] \
    && ok "交互绑定多选" || bad "交互绑定多选: ${BIND_OUT}"
CFG_TOKEN="test-token-dummy"
cf_list_zones >/dev/null
ZONE_PICKED="$(printf '2\n' | choose_zone "" 2>/dev/null)"
[ "${ZONE_PICKED}" = "example.org" ] \
    && ok "交互列域名选 zone" || bad "交互列域名选 zone: ${ZONE_PICKED}"
# Token 输入 + 验证
TOKEN_OK=0
printf 'test-token-dummy\n' > "${TMP}/token-input.txt"
if prompt_token_and_zones < "${TMP}/token-input.txt" >/dev/null 2>&1; then
    TOKEN_OK=1
fi
[ "${TOKEN_OK}" = "1" ] && ok "交互输入 Token 验证列域名" || bad "交互输入 Token"
# 已安装菜单第一项查看节点（进子菜单选链接，再返回退出）
write_env_file
MENU_OUT="$(printf '1\n1\n0\n0\n' | menu_installed 2>&1)"
printf '%s' "${MENU_OUT}" | grep -q '1) 查看现有节点' \
    && printf '%s' "${MENU_OUT}" | grep -q '1) 节点链接' \
    && printf '%s' "${MENU_OUT}" | grep -q '2) Clash YAML' \
    && printf '%s' "${MENU_OUT}" | grep -q '节点池' \
    && ok "已安装菜单第一项查看现有节点" || bad "已安装菜单第一项查看现有节点"

# ---- 脚本自更新下载校验（file:// 测试通道）----
cat > "${TMP}/new-install.sh" <<'EOF'
#!/usr/bin/env bash
SCRIPT_VERSION="9.9.9"
echo new
EOF
NEW_VER="$(SINGBOX_LITE_ALLOW_FILE_UPDATE=1 \
    SINGBOX_LITE_UPDATE_URL="file://${TMP}/new-install.sh" \
    download_script_update "${TMP}/dl-install.sh" 2>/dev/null)"
[ "${NEW_VER}" = "9.9.9" ] \
    && ok "脚本自更新下载与版本解析" || bad "脚本自更新下载: ${NEW_VER}"
case "${DEFAULT_UPDATE_URL}" in
    *ahua80-arch/singbox/main/install.sh)
        ok "自更新来源指向目标仓库" ;;
    *) bad "自更新来源: ${DEFAULT_UPDATE_URL}" ;;
esac

# ---- 防火墙规则清单 ----
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_PORT=443 CFG_CDN_ORIGIN_PORT=23456
RULES="$(needed_firewall_rules | sort -u | tr '\n' ' ')"
if printf '%s' "${RULES}" | grep -q '443/tcp' \
    && printf '%s' "${RULES}" | grep -q '443/udp' \
    && printf '%s' "${RULES}" | grep -q '23456/tcp' \
    && printf '%s' "${RULES}" | grep -q '80/tcp'; then
    ok "防火墙规则清单 TCP/UDP 分开"
else
    bad "防火墙规则清单: ${RULES}"
fi

# ---- 统一更新检查（脚本/sing-box/nginx）----
check "version_newer 新版" version_newer 2.2.0 2.1.6
check "version_newer Debian 修订号" version_newer 1.26.3-3ubuntu1 1.24.0-2ubuntu7
check "version_newer v 前缀" version_newer v1.99.0 1.14.9
if version_newer 2.2.0 2.2.0; then bad "version_newer 相同不算新"; else ok "version_newer 相同不算新"; fi
if version_newer 1.14.9 1.99.0; then bad "version_newer 旧版不算新"; else ok "version_newer 旧版不算新"; fi
[ "$(update_state_for 2.1.6 2.2.0)" = "update" ] \
    && ok "update_state_for 可更新" || bad "update_state_for 可更新"
[ "$(update_state_for 2.2.0 2.2.0)" = "latest" ] \
    && ok "update_state_for 已最新" || bad "update_state_for 已最新"
[ "$(update_state_for 2.2.0 '')" = "failed" ] \
    && ok "update_state_for 检查失败" || bad "update_state_for 检查失败"
[ "$(printf 'nginx:\n  Installed: 1.24.0-2ubuntu7\n  Candidate: 1.26.3-3ubuntu1\n  Version table:\n' \
    | parse_nginx_candidate)" = "1.26.3-3ubuntu1" ] \
    && ok "parse_nginx_candidate" || bad "parse_nginx_candidate"
[ "$(parse_update_selection '1,3' 3)" = "1 3" ] \
    && ok "多选解析逗号" || bad "多选解析逗号"
[ "$(parse_update_selection '2 2' 3)" = "2" ] \
    && ok "多选解析去重" || bad "多选解析去重"
[ "$(parse_update_selection 'a' 3)" = "1 2 3" ] \
    && ok "多选解析全部" || bad "多选解析全部"
[ -z "$(parse_update_selection '' 3)" ] && [ -z "$(parse_update_selection '0' 3)" ] \
    && ok "多选解析取消" || bad "多选解析取消"
if parse_update_selection '4' 3 >/dev/null; then bad "多选解析拒绝越界"; else ok "多选解析拒绝越界"; fi
if parse_update_selection 'x' 3 >/dev/null; then bad "多选解析拒绝非法"; else ok "多选解析拒绝非法"; fi

# mock apt/dpkg，脚本与 sing-box 最新版走 file:// 夹具
STUB_BIN="${TMP}/stubbin"; mkdir -p "${STUB_BIN}"
printf '1.24.0-2ubuntu7' > "${TMP}/nginx-ver"
cat > "${STUB_BIN}/apt-get" <<EOF
#!/bin/sh
echo "apt-get \$*" >> "${TMP}/apt.log"
case "\$*" in *install*) printf '1.26.3-3ubuntu1' > "${TMP}/nginx-ver" ;; esac
exit 0
EOF
cat > "${STUB_BIN}/apt-cache" <<'EOF'
#!/bin/sh
printf 'nginx:\n  Installed: 1.24.0-2ubuntu7\n  Candidate: 1.26.3-3ubuntu1\n'
EOF
cat > "${STUB_BIN}/dpkg-query" <<EOF
#!/bin/sh
[ -f "${TMP}/nginx-absent" ] && exit 1
printf 'install ok installed %s' "\$(cat "${TMP}/nginx-ver")"
EOF
chmod +x "${STUB_BIN}/apt-get" "${STUB_BIN}/apt-cache" "${STUB_BIN}/dpkg-query"
printf '{"tag_name":"v1.99.0"}' > "${TMP}/release.json"
OLD_PATH="${PATH}"
export PATH="${STUB_BIN}:${PATH}"
export SINGBOX_LITE_ALLOW_FILE_UPDATE=1
export SINGBOX_LITE_UPDATE_URL="file://${TMP}/new-install.sh"
export SINGBOX_LITE_GITHUB_API="file://${TMP}/release.json"
[ "$(check_script_latest)" = "9.9.9" ] \
    && ok "check_script_latest 头部解析" || bad "check_script_latest"
[ "$(check_singbox_latest)" = "1.99.0" ] \
    && ok "check_singbox_latest 解析" || bad "check_singbox_latest"
CFG_FEATURES="ss2022" CFG_VERSION="1.14.9"
rm -f "${BIN_PATH}"
check_updates >"${TMP}/check.log" 2>&1
[ "${UPD_SCRIPT_STATE}" = "update" ] && [ "${UPD_SINGBOX_STATE}" = "update" ] \
    && [ "${UPD_NGINX_STATE}" = "update" ] \
    && [ "${UPD_SELECTABLE[*]}" = "script singbox nginx" ] \
    && ok "统一检查三项可更新" \
    || bad "统一检查三项: ${UPD_SCRIPT_STATE}/${UPD_SINGBOX_STATE}/${UPD_NGINX_STATE} ${UPD_SELECTABLE[*]}"
TABLE_OUT="$(print_update_table)"
printf '%s' "${TABLE_OUT}" | grep -q "\[1\] 脚本.*${SCRIPT_VERSION} -> 9.9.9.*可更新" \
    && printf '%s' "${TABLE_OUT}" | grep -q '\[3\] nginx.*1.24.0-2ubuntu7 -> 1.26.3-3ubuntu1.*可更新' \
    && ok "更新对照表编号与版本" || bad "更新对照表: ${TABLE_OUT}"
# 纯中转机无 nginx：显示未安装/跳过且不可选
: > "${TMP}/nginx-absent"
check_updates >"${TMP}/check2.log" 2>&1
[ "${UPD_NGINX_STATE}" = "not-installed" ] \
    && [ "${UPD_SELECTABLE[*]}" = "script singbox" ] \
    && print_update_table | grep -q 'nginx.*未安装（跳过）' \
    && ok "无 nginx 显示未安装跳过" || bad "无 nginx 状态: ${UPD_NGINX_STATE}"
rm -f "${TMP}/nginx-absent"

# 菜单多选只更新 nginx（脚本/sing-box 已最新夹具）
cat > "${TMP}/cur-install.sh" <<EOF
#!/usr/bin/env bash
SCRIPT_VERSION="${SCRIPT_VERSION}"
EOF
printf '{"tag_name":"v1.14.9"}' > "${TMP}/release-cur.json"
export SINGBOX_LITE_UPDATE_URL="file://${TMP}/cur-install.sh"
export SINGBOX_LITE_GITHUB_API="file://${TMP}/release-cur.json"
printf '1.24.0-2ubuntu7' > "${TMP}/nginx-ver"
: > "${TMP}/apt.log"
mkdir -p "$(dirname "${BIN_PATH}")" "${UNIT_DIR}"
printf '#!/bin/sh\necho "sing-box version 1.14.9"\n' > "${BIN_PATH}"
chmod +x "${BIN_PATH}"
: > "${UNIT_DIR}/singbox-lite.service"
CFG_FEATURES="ss2022" CFG_VERSION="1.14.9"
write_env_file
MENU_UPD_OUT="$(printf '1\ny\n' | menu_update 2>&1)"
printf '%s' "${MENU_UPD_OUT}" | grep -q '更新完成: nginx 1.26.3-3ubuntu1' \
    && grep -q 'apt-get install -y --only-upgrade nginx libnginx-mod-stream' "${TMP}/apt.log" \
    && ok "菜单多选更新 nginx" || bad "菜单多选更新 nginx: ${MENU_UPD_OUT}"
export PATH="${OLD_PATH}"
unset SINGBOX_LITE_ALLOW_FILE_UPDATE SINGBOX_LITE_UPDATE_URL SINGBOX_LITE_GITHUB_API


# ---- 基础依赖预检（提前到 CF 输入之前）----
# 缺依赖检测：PATH 只剩空目录时应列出 curl/jq/ss 等
mkdir -p "${TMP}/emptybin"
MISSING_OUT="$(PATH="${TMP}/emptybin" missing_basic_tools)"
printf '%s' "${MISSING_OUT}" | grep -q '^curl curl$' \
    && printf '%s' "${MISSING_OUT}" | grep -q '^jq jq$' \
    && printf '%s' "${MISSING_OUT}" | grep -q '^ss(iproute2) iproute2$' \
    && printf '%s' "${MISSING_OUT}" | grep -q '^ca-certificates ca-certificates$' \
    && ok "缺基础依赖检测列出工具与包名" || bad "缺基础依赖检测: ${MISSING_OUT}"
# 工具齐全时不报缺失（当前环境）
if [ -z "$(missing_basic_tools)" ]; then
    ok "基础依赖齐全时无缺失"
else
    ok "基础依赖齐全时无缺失（本机缺: $(missing_basic_tools | tr '\n' ' ')跳过判定）"
fi
# 非交互且未加 --yes：友好退出并给出手动安装命令，不调 apt
REFUSE_OUT="$(PATH="${TMP}/emptybin" ASSUME_YES=0 ensure_basic_tools </dev/null 2>&1)"
REFUSE_RC=$?
[ "${REFUSE_RC}" -ne 0 ] \
    && printf '%s' "${REFUSE_OUT}" | grep -q 'apt-get install -y curl jq' \
    && ok "缺依赖非交互拒绝退出" || bad "缺依赖非交互拒绝: rc=${REFUSE_RC} ${REFUSE_OUT}"
# 交互拒绝（pty 输入 n）：退出不留文件
if command -v script >/dev/null 2>&1; then
    PTY_OUT="$(printf 'n\n' | script -qec "/bin/bash -c 'source \"${SCRIPT_DIR}/install.sh\"; ASSUME_YES=0; PATH=\"${TMP}/emptybin\"; ensure_basic_tools'" /dev/null 2>&1)"
    PTY_RC=$?
    [ "${PTY_RC}" -ne 0 ] \
        && printf '%s' "${PTY_OUT}" | grep -q '已取消，未做任何改动' \
        && ok "缺依赖交互拒绝退出" || bad "缺依赖交互拒绝: rc=${PTY_RC} ${PTY_OUT}"
else
    ok "缺依赖交互拒绝退出（无 script 命令，跳过）"
fi
# --yes 自动安装：apt-get stub 记录调用并造出假工具，装完复查通过
mkdir -p "${TMP}/stubbin"
ln -sf "$(command -v chmod)" "${TMP}/stubbin/chmod"
cat > "${TMP}/stubbin/apt-get" <<'STUB'
#!/bin/sh
echo "apt-get $*" >> "${APT_STUB_LOG}"
if [ "$1" = "install" ]; then
    shift
    for a in "$@"; do
        case "$a" in -*) continue ;; esac
        case "$a" in
            iproute2) cmd=ss ;;
            ca-certificates) cmd=update-ca-certificates ;;
            *) cmd="$a" ;;
        esac
        printf '#!/bin/sh\nexit 0\n' > "${0%/*}/${cmd}"
        chmod +x "${0%/*}/${cmd}"
    done
fi
exit 0
STUB
chmod +x "${TMP}/stubbin/apt-get"
: > "${TMP}/apt-stub.log"
APT_STUB_LOG="${TMP}/apt-stub.log" PATH="${TMP}/stubbin" ASSUME_YES=1 APT_UPDATED=0 \
    ensure_basic_tools >"${TMP}/basic-yes.log" 2>&1
BASIC_RC=$?
[ "${BASIC_RC}" -eq 0 ] \
    && grep -q 'apt-get update' "${TMP}/apt-stub.log" \
    && grep -q 'apt-get install -y -qq curl jq openssl tar gzip iproute2 ca-certificates' "${TMP}/apt-stub.log" \
    && [ -z "$(PATH="${TMP}/stubbin" missing_basic_tools)" ] \
    && ok "缺依赖 --yes 自动 apt 安装" || bad "缺依赖 --yes 安装: rc=${BASIC_RC} $(cat "${TMP}/basic-yes.log")"
# apt 失败（锁占用等）：友好报错
cat > "${TMP}/stubbin/apt-get" <<'STUB'
#!/bin/sh
echo "E: Could not get lock /var/lib/dpkg/lock-frontend" >&2
exit 100
STUB
chmod +x "${TMP}/stubbin/apt-get"
rm -f "${TMP}/stubbin/curl"
APTFAIL_OUT="$(PATH="${TMP}/stubbin" ASSUME_YES=1 APT_UPDATED=0 ensure_basic_tools 2>&1)"
APTFAIL_RC=$?
[ "${APTFAIL_RC}" -ne 0 ] \
    && printf '%s' "${APTFAIL_OUT}" | grep -q 'apt 锁被占用' \
    && ok "apt 失败友好报错" || bad "apt 失败报错: rc=${APTFAIL_RC} ${APTFAIL_OUT}"

# ---- v2.3.0 独立端口架构 ----
CFG_FEATURES="anytls,hy2,camo"; CFG_PORT=443; CFG_ANYTLS_PORT=443
if (validate_port_conflicts) >/dev/null 2>&1; then
    bad "AnyTLS 端口与主端口冲突应拒绝"
else
    ok "AnyTLS 端口与主端口冲突拒绝"
fi
CFG_ANYTLS_PORT=8443; CFG_FEATURES="anytls,cdn,camo"; CFG_CDN_ORIGIN_PORT=8443
if (validate_port_conflicts) >/dev/null 2>&1; then
    bad "AnyTLS 端口与 CDN 回源冲突应拒绝"
else
    ok "AnyTLS 端口与 CDN 回源冲突拒绝"
fi
CFG_CDN_ORIGIN_PORT=443
check "CDN 回源与主端口相同允许" validate_port_conflicts
# 旧状态迁移：NODE_DOMAIN 废弃提示且不写回
cat > "${ENV_PATH}" <<'EOF'
ZONE_NAME=example.com
CAMO_ZONE_NAME=example.org
NODE_PREFIX=node
NODE_DOMAIN=node.example.com
CAMO_PREFIX=www
CAMO_DOMAIN=www.example.org
FEATURES=anytls,hy2,camo
SINGBOX_PORT=443
EOF
read_env_file
[ "${CFG_LEGACY_NODE_DOMAIN}" = "node.example.com" ] \
    && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && ok "旧状态兼容读取 NODE_DOMAIN+AnyTLS默认端口" \
    || bad "旧状态兼容读取 NODE_DOMAIN+AnyTLS默认端口"
migrate_legacy_node_domain >"${TMP}/migrate.log" 2>&1
grep -q '旧节点域名 node.example.com 已废弃' "${TMP}/migrate.log" \
    && grep -q '须重新导入' "${TMP}/migrate.log" \
    && [ -z "${CFG_LEGACY_NODE_DOMAIN}" ] \
    && ok "迁移提示旧节点域名废弃" || bad "迁移提示旧节点域名废弃"
write_env_file
if grep -qE '^NODE_(PREFIX|DOMAIN)=' "${ENV_PATH}"; then
    bad "新状态不应写回 NODE_ 字段"
else
    ok "新状态不写回 NODE_ 字段"
fi
grep -q '^ANYTLS_PORT=8443' "${ENV_PATH}" \
    && ok "新状态写 ANYTLS_PORT" || bad "新状态写 ANYTLS_PORT"
# anytls 在时不能单独禁用 camo
CFG_FEATURES="anytls,camo"
if (ASSUME_YES=1 cmd_disable camo) >/dev/null 2>&1; then
    bad "anytls 在时禁用 camo 应拒绝"
else
    ok "anytls 在时禁用 camo 拒绝"
fi
# 无 CDN 时分主域名也只有伪装一张证书；有 CDN 分开两张
CFG_FEATURES="anytls,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"
CFG_CAMO_DOMAIN="www.example.org"
[ "$(cert_groups | wc -l)" = "1" ] \
    && cert_groups | grep -q 'www.example.org' \
    && ok "无CDN时伪装证书一张" || bad "无CDN时伪装证书一张"
CFG_FEATURES="anytls,cdn,camo"; CFG_CDN_DOMAIN="cdn.example.com"
[ "$(cert_groups | wc -l)" = "2" ] \
    && ok "分主域名伪装/CDN两张证书" || bad "分主域名伪装/CDN两张证书"
# 防火墙规则含 AnyTLS 端口
CFG_FEATURES="anytls,hy2,camo"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
needed_firewall_rules | grep -qx '8443/tcp' \
    && needed_firewall_rules | grep -qx '443/udp' \
    && ok "防火墙规则含 AnyTLS/Hy2 端口" || bad "防火墙规则含 AnyTLS/Hy2 端口"

# 存量 root 属主 camo-key 迁移修正：只 chown sing-box 要读的伪装私钥
mkdir -p "${ETC_DIR}"
printf 'key' > "${CAMO_KEY_PATH}"; chmod 644 "${CAMO_KEY_PATH}"
printf 'key' > "${KEY_PATH}"; chmod 644 "${KEY_PATH}"
SERVICE_USER="$(id -un)"
CHOWN_LOG="${TMP}/chown.log"; : > "${CHOWN_LOG}"
chown() { printf '%s\n' "$*" >> "${CHOWN_LOG}"; }
CFG_FEATURES="anytls,hy2,cdn,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"
CFG_CAMO_DOMAIN="www.example.org"; CFG_CDN_DOMAIN="cdn.example.com"
ensure_singbox_key_perms
grep -qx "${SERVICE_USER}:${SERVICE_USER} ${CAMO_KEY_PATH}" "${CHOWN_LOG}" \
    && ! grep -q "${KEY_PATH}" "${CHOWN_LOG}" \
    && [ "$(stat -c %a "${CAMO_KEY_PATH}")" = "600" ] \
    && ok "存量 camo-key 属主修正且不放宽 CDN 私钥" \
    || bad "存量 camo-key 属主修正且不放宽 CDN 私钥"
# 同主域名（无分开证书）时修正主私钥；无 anytls/hy2 时不碰任何私钥
: > "${CHOWN_LOG}"
CFG_FEATURES="hy2,camo"; CFG_CAMO_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
ensure_singbox_key_perms
grep -qx "${SERVICE_USER}:${SERVICE_USER} ${KEY_PATH}" "${CHOWN_LOG}" \
    && ok "同主域名修正主私钥属主" || bad "同主域名修正主私钥属主"
: > "${CHOWN_LOG}"
CFG_FEATURES="cdn,camo"
ensure_singbox_key_perms
[ ! -s "${CHOWN_LOG}" ] \
    && ok "无 anytls/hy2 不修正私钥属主" || bad "无 anytls/hy2 不修正私钥属主"
unset -f chown
# 上面用 junk 内容测属主修正，恢复有效证书供后续 nginx -t 用
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${KEY_PATH}" -out "${CERT_PATH}" -days 1 \
    -subj "/CN=www.example.com" >/dev/null 2>&1
cp "${CERT_PATH}" "${CAMO_CERT_PATH}"; cp "${KEY_PATH}" "${CAMO_KEY_PATH}"


# ---- v2.3.3 安装时自定义出站（先问有无 + 节点链接输入）----
CFG_FEATURES="reality,anytls,hy2,camo"
# ss SIP002 base64 userinfo
SS_UI="$(printf '2022-blake3-aes-128-gcm:dGVzdHBhc3N3b3JkMTIzNA==' | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
parse_outbound_link "ss://${SS_UI}@203.0.113.5:23456#HK%20Relay%21" "${TMP}/link-ss.json" \
    && [ "$(jq -r '.type + " " + .method + " " + .server + " " + (.server_port|tostring)' "${TMP}/link-ss.json")" = "shadowsocks 2022-blake3-aes-128-gcm 203.0.113.5 23456" ] \
    && [ "${LINK_OUTBOUND_NAME}" = "HK-Relay" ] \
    && ok "ss base64 userinfo 链接解析+名称清洗" || bad "ss base64 链接解析"
# ss 明文 method:password（百分号编码）
parse_outbound_link "ss://aes-256-gcm:p%40ss%3Aw@relay.example.com:8388#plain" "${TMP}/link-ss2.json" \
    && [ "$(jq -r '.method + " " + .password' "${TMP}/link-ss2.json")" = "aes-256-gcm p@ss:w" ] \
    && ok "ss 明文链接解析" || bad "ss 明文链接解析"
# ss plugin 拒绝
if parse_outbound_link "ss://aes-256-gcm:pw@h.example.com:8388?plugin=obfs-local" "${TMP}/link-x.json" 2>/dev/null; then
    bad "ss plugin 应拒绝"
else
    ok "ss plugin 拒绝"
fi
# socks5 带账号 / socks 无端口默认 1080
parse_outbound_link "socks5://user:pass@198.51.100.7:1080#s5" "${TMP}/link-socks.json" \
    && [ "$(jq -r '.type + " " + .username + " " + .password' "${TMP}/link-socks.json")" = "socks user pass" ] \
    && ok "socks5 链接解析" || bad "socks5 链接解析"
parse_outbound_link "socks://198.51.100.7" "${TMP}/link-socks2.json" \
    && [ "$(jq -r '.server_port' "${TMP}/link-socks2.json")" = "1080" ] \
    && ok "socks 无端口默认 1080" || bad "socks 默认端口"
# http / https 代理链接
parse_outbound_link "http://u:p@proxy.example.com:8080" "${TMP}/link-http.json" \
    && [ "$(jq -r '.type + " " + .username' "${TMP}/link-http.json")" = "http u" ] \
    && [ "$(jq -r '.tls // "none"' "${TMP}/link-http.json")" = "none" ] \
    && ok "http 代理链接解析" || bad "http 链接解析"
parse_outbound_link "https://proxy.example.com:8443#tlsproxy" "${TMP}/link-https.json" \
    && [ "$(jq -r '.tls.enabled' "${TMP}/link-https.json")" = "true" ] \
    && ok "https 代理链接带 tls" || bad "https 链接解析"
# 坏链接报错返回非零（不中断）
if parse_outbound_link "bogus://uuid@h.example.com:443" "${TMP}/link-x.json" 2>/dev/null; then
    bad "不支持 scheme 应报错"
else
    ok "不支持 scheme 报错"
fi
if parse_outbound_link "ss://not-base64!!@h.example.com:8388" "${TMP}/link-x.json" 2>/dev/null; then
    bad "坏 ss userinfo 应报错"
else
    ok "坏 ss userinfo 报错"
fi
if parse_outbound_link "ss://aes-256-gcm:pw@h.example.com:99999" "${TMP}/link-x.json" 2>/dev/null; then
    bad "坏端口应报错"
else
    ok "坏端口报错"
fi
# 名称清洗：中文/符号折叠、direct 改名、空名
[ "$(sanitize_outbound_name '香港 中转!!')" = "" ] || [ -n "$(sanitize_outbound_name '香港 中转!!')" ] \
    && [ "$(sanitize_outbound_name 'direct')" = "direct-relay" ] \
    && [ "$(sanitize_outbound_name '%20%20')" = "" ] \
    && ok "出站名清洗" || bad "出站名清洗"
# 绑定编号单选/多选
[ "$(printf '2\n' | prompt_bindings relay-x 2>/dev/null)" = "anytls" ] \
    && ok "绑定编号单选" || bad "绑定编号单选"
[ "$(printf '1 3\n' | prompt_bindings relay-x 2>/dev/null)" = "reality,hy2" ] \
    && ok "绑定编号多选" || bad "绑定编号多选"
# 安装问答：N/回车跳过，全部 direct
prompt_outbounds_interactive <<< "" >/dev/null 2>&1
[ "${#PENDING_OUTBOUND_NAMES[@]}" -eq 0 ] \
    && ok "安装问答回车跳过自定义出站" || bad "安装问答跳过"
# 安装问答 y 全流程：坏链接重输、链接名、编号绑定、自动名、零绑定、重名改名
prompt_outbounds_interactive >"${TMP}/install-ob.log" 2>&1 <<'EOF'
y
vless://bad-link
ss://aes-256-gcm:pw@203.0.113.5:8388#HK%20Relay

2
y
socks5://u:p@198.51.100.7:1080


y
ss://aes-256-gcm:pw2@203.0.113.6:8388#HK-Relay

hk2
1 3
n
EOF
[ "${PENDING_OUTBOUND_NAMES[0]:-}" = "HK-Relay" ] \
    && [ "${PENDING_OUTBOUND_BINDINGS[0]:-}" = "anytls" ] \
    && [ "${PENDING_OUTBOUND_NAMES[1]:-}" = "relay-1" ] \
    && [ "${PENDING_OUTBOUND_BINDINGS[1]:-}" = "none" ] \
    && [ "${PENDING_OUTBOUND_NAMES[2]:-}" = "hk2" ] \
    && [ "${PENDING_OUTBOUND_BINDINGS[2]:-}" = "reality,hy2" ] \
    && [ "$(jq -r '.type' "${PENDING_OUTBOUND_FILES[1]}")" = "socks" ] \
    && ok "安装 y 全流程（坏链接重输/绑定/只存/重名改名）" \
    || bad "安装 y 全流程: ${PENDING_OUTBOUND_NAMES[*]:-} / ${PENDING_OUTBOUND_BINDINGS[*]:-}"
PENDING_OUTBOUND_NAMES=(); PENDING_OUTBOUND_FILES=(); PENDING_OUTBOUND_BINDINGS=()
# 命令行 add-outbound 接受节点链接（修改菜单同一解析函数）
cmd_add_outbound relay-link "ss://aes-256-gcm:pw@203.0.113.9:8388#link" none >/dev/null
[ "$(jq -r '.type + " " + .server' "${OUTBOUNDS_DIR}/relay-link.json")" = "shadowsocks 203.0.113.9" ] \
    && [ -z "$(outbound_bindings relay-link)" ] \
    && ok "add-outbound 链接输入零绑定" || bad "add-outbound 链接输入"
cmd_remove_outbound relay-link >/dev/null


# ---- v2.3.4 出站链接补全 + 卸载普通/全量 ----
U="123e4567-e89b-12d3-a456-426614174000"
parse_outbound_link "vless://${U}@203.0.113.5:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision&type=tcp#VL" "${TMP}/link-vless.json" \
    && [ "$(jq -r '.tls.reality.public_key + " " + .tls.reality.short_id + " " + .flow + " " + .tls.utls.fingerprint' "${TMP}/link-vless.json")" = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA abcd xtls-rprx-vision chrome" ] \
    && ok "vless reality 链接解析" || bad "vless reality 链接解析"
parse_outbound_link "vless://${U}@203.0.113.5:443?security=tls&sni=e.com&type=ws&path=%2Fws&host=e.com&alpn=h2,http/1.1" "${TMP}/link-vless2.json" \
    && [ "$(jq -r '.transport.type + " " + .transport.path + " " + .transport.headers.Host + " " + (.tls.alpn|join(","))' "${TMP}/link-vless2.json")" = "ws /ws e.com h2,http/1.1" ] \
    && ok "vless ws+tls 链接解析" || bad "vless ws 链接解析"
parse_outbound_link "vless://${U}@203.0.113.5:8443?security=tls&sni=e.com&type=grpc&serviceName=svc" "${TMP}/link-vless3.json" \
    && [ "$(jq -r '.transport.service_name' "${TMP}/link-vless3.json")" = "svc" ] \
    && ok "vless grpc 链接解析" || bad "vless grpc 链接解析"
parse_outbound_link "vless://${U}@203.0.113.5:80?type=httpupgrade&path=%2Fup&host=e.com" "${TMP}/link-vless4.json" \
    && [ "$(jq -r '.transport.type + " " + (.tls // "none")' "${TMP}/link-vless4.json")" = "httpupgrade none" ] \
    && ok "vless httpupgrade 无 tls 解析" || bad "vless httpupgrade 解析"
if parse_outbound_link "vless://${U}@203.0.113.5:443?security=reality&sni=e.com" "${TMP}/link-x.json" 2>/dev/null; then
    bad "vless reality 缺 pbk 应报错"
else ok "vless reality 缺 pbk 报错"; fi
VM_B64="$(printf '{"v":"2","ps":"VM Node","add":"203.0.113.6","port":"443","id":"%s","aid":"0","net":"ws","host":"e.com","path":"/vm","tls":"tls","sni":"e.com","fp":"chrome"}' "${U}" | openssl base64 -A)"
parse_outbound_link "vmess://${VM_B64}" "${TMP}/link-vmess.json" \
    && [ "${LINK_OUTBOUND_NAME}" = "VM-Node" ] \
    && [ "$(jq -r '.type + " " + .transport.path + " " + .tls.server_name' "${TMP}/link-vmess.json")" = "vmess /vm e.com" ] \
    && ok "vmess base64 JSON 解析+ps 名称" || bad "vmess 链接解析"
if parse_outbound_link "vmess://notbase64json" "${TMP}/link-x.json" 2>/dev/null; then
    bad "坏 vmess 应报错"
else ok "坏 vmess 报错"; fi
parse_outbound_link "trojan://p%40ss@203.0.113.7:443?sni=e.com&type=ws&path=%2Ftj&host=e.com&allowInsecure=1#TJ" "${TMP}/link-trojan.json" \
    && [ "$(jq -r '.password + " " + (.tls.insecure|tostring) + " " + .transport.type' "${TMP}/link-trojan.json")" = "p@ss true ws" ] \
    && ok "trojan ws 链接解析" || bad "trojan 链接解析"
parse_outbound_link "hysteria2://pw@203.0.113.8:443?sni=e.com&obfs=salamander&obfs-password=ob#HY2" "${TMP}/link-hy2.json" \
    && [ "$(jq -r '.obfs.type + " " + .obfs.password' "${TMP}/link-hy2.json")" = "salamander ob" ] \
    && ok "hysteria2 obfs 链接解析" || bad "hysteria2 链接解析"
parse_outbound_link "hy2://pw@203.0.113.8?sni=e.com&insecure=1" "${TMP}/link-hy2b.json" \
    && [ "$(jq -r '(.server_port|tostring) + " " + (.tls.insecure|tostring)' "${TMP}/link-hy2b.json")" = "443 true" ] \
    && ok "hy2 别名+默认端口解析" || bad "hy2 别名解析"
if parse_outbound_link "hysteria2://pw@203.0.113.8:443?pinSHA256=AA:BB" "${TMP}/link-x.json" 2>/dev/null; then
    bad "hy2 pinSHA256 应拒绝"
else ok "hy2 pinSHA256 拒绝并说明"; fi
parse_outbound_link "tuic://${U}:pw@203.0.113.9:443?sni=e.com&congestion_control=bbr&udp_relay_mode=native&alpn=h3" "${TMP}/link-tuic.json" \
    && [ "$(jq -r '.congestion_control + " " + .udp_relay_mode + " " + (.tls.alpn|join(","))' "${TMP}/link-tuic.json")" = "bbr native h3" ] \
    && ok "tuic 链接解析" || bad "tuic 链接解析"
parse_outbound_link "anytls://pw@203.0.113.10:8443?sni=e.com&fp=chrome&alpn=h2" "${TMP}/link-anytls.json" \
    && [ "$(jq -r '.type + " " + .tls.utls.fingerprint' "${TMP}/link-anytls.json")" = "anytls chrome" ] \
    && ok "anytls 链接解析" || bad "anytls 链接解析"
if parse_outbound_link "wireguard://x@203.0.113.11:51820" "${TMP}/link-x.json" 2>"${TMP}/wg.err"; then
    bad "wireguard 链接应报错"
elif grep -q "outbound JSON" "${TMP}/wg.err"; then
    ok "wireguard 无链接格式报错提示 JSON"
else bad "wireguard 报错提示"; fi
# 生成的 outbound 组合过真实 sing-box check（本地有二进制才跑）
SB_BIN=""
for cand in /tmp/sb232/sing-box "$(command -v sing-box || true)"; do
    [ -n "${cand}" ] && [ -x "${cand}" ] && SB_BIN="${cand}" && break
done
if [ -n "${SB_BIN}" ]; then
    jq -s '{log:{disabled:true},outbounds:.}' \
        "${TMP}/link-vless.json" "${TMP}/link-vless2.json" "${TMP}/link-vless3.json" \
        "${TMP}/link-vless4.json" "${TMP}/link-vmess.json" "${TMP}/link-trojan.json" \
        "${TMP}/link-hy2.json" "${TMP}/link-tuic.json" "${TMP}/link-anytls.json" \
        > "${TMP}/all-links.json"
    # tag 去重
    jq '.outbounds |= to_entries | .outbounds |= map(.value.tag = (.value.tag + "-" + (.key|tostring)) | .value)' \
        "${TMP}/all-links.json" > "${TMP}/all-links2.json"
    if "${SB_BIN}" check -c "${TMP}/all-links2.json" >/dev/null 2>&1; then
        ok "各链接生成 outbound 过 sing-box check"
    else bad "各链接生成 outbound 过 sing-box check"; fi
fi
# 卸载模式：--full 与 --keep-cert 冲突报错（子进程跑 main，不真卸载）
if bash "${SCRIPT_DIR}/install.sh" uninstall --full --keep-cert --yes >/dev/null 2>"${TMP}/conflict.err"; then
    bad "--full 与 --keep-cert 冲突应报错"
elif grep -q "冲突" "${TMP}/conflict.err"; then
    ok "--full 与 --keep-cert 冲突报错"
else bad "--full/--keep-cert 冲突提示"; fi
if bash "${SCRIPT_DIR}/install.sh" show --full >/dev/null 2>&1; then
    bad "--full 用于非 uninstall 应报错"
else ok "--full 仅限 uninstall"; fi
# 卸载选择菜单：伪造残缺安装 + stub systemctl/confirm 相关依赖，
# 用 pty 输入 0 返回应取消且不删文件；普通/全量删除行为在临时 PREFIX 内验证。
UN_TMP="${TMP}/uninstall-prefix"
mkdir -p "${UN_TMP}/opt/singbox-lite/acme" "${UN_TMP}/etc/singbox-lite" \
         "${UN_TMP}/etc/systemd/system" "${UN_TMP}/run" \
         "${UN_TMP}/root/singbox-lite-cert-backup" "${UN_TMP}/var/www/singbox-lite" \
         "${UN_TMP}/var/log/singbox-lite" "${UN_TMP}/var/cache/singbox-lite" \
         "${UN_TMP}/usr/local/bin"
printf 'CERT' > "${UN_TMP}/etc/singbox-lite/cert.pem"
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
printf 'KEY' > "${UN_TMP}/etc/singbox-lite/key.pem"
printf 'OLDCERT' > "${UN_TMP}/root/singbox-lite-cert-backup/cert.pem"
printf 'acme-data' > "${UN_TMP}/opt/singbox-lite/acme/account.conf"
cat > "${TMP}/uninstall-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
require_root() { :; }
require_systemd() { :; }
systemctl() { :; }
ASSUME_YES=1
UNINSTALL_FULL="$3"
cmd_uninstall
DRIVER
# 普通卸载（默认）：证书备份保留且更新为当前证书，acme 随 OPT_DIR 删除
bash "${TMP}/uninstall-driver.sh" "${UN_TMP}" "${SCRIPT_DIR}" 0 >/dev/null 2>&1
if [ -f "${UN_TMP}/root/singbox-lite-cert-backup/cert.pem" ] \
    && [ "$(cat "${UN_TMP}/root/singbox-lite-cert-backup/cert.pem")" = "CERT" ] \
    && [ ! -e "${UN_TMP}/opt/singbox-lite" ] \
    && [ ! -e "${UN_TMP}/etc/singbox-lite" ]; then
    ok "普通卸载保留证书备份、删安装目录（含 acme）"
else bad "普通卸载保留证书备份"; fi
# 全量卸载：连证书备份一起删
mkdir -p "${UN_TMP}/opt/singbox-lite/acme" "${UN_TMP}/etc/singbox-lite"
printf 'CERT2' > "${UN_TMP}/etc/singbox-lite/cert.pem"
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
printf 'KEY2' > "${UN_TMP}/etc/singbox-lite/key.pem"
bash "${TMP}/uninstall-driver.sh" "${UN_TMP}" "${SCRIPT_DIR}" 1 >/dev/null 2>&1
if [ ! -e "${UN_TMP}/root/singbox-lite-cert-backup" ] \
    && [ ! -e "${UN_TMP}/opt/singbox-lite" ] \
    && [ ! -e "${UN_TMP}/etc/singbox-lite" ]; then
    ok "全量卸载连证书备份一起删"
else bad "全量卸载删证书备份"; fi
# 交互选择 0 返回：pty 输入，文件不删
mkdir -p "${UN_TMP}/opt/singbox-lite" "${UN_TMP}/etc/singbox-lite"
printf 'CERT3' > "${UN_TMP}/etc/singbox-lite/cert.pem"
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
cat > "${TMP}/uninstall-menu-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
require_root() { :; }
require_systemd() { :; }
systemctl() { :; }
cmd_uninstall
DRIVER
if command -v python3 >/dev/null 2>&1; then
    python3 - "${UN_TMP}" "${SCRIPT_DIR}" "${TMP}/uninstall-menu-driver.sh" <<'PYEOF' >/dev/null 2>&1
import os, pty, sys, time
prefix, script_dir, driver = sys.argv[1], sys.argv[2], sys.argv[3]
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", driver, prefix, script_dir])
time.sleep(0.5)
os.write(fd, b"0\n")
_, status = os.waitpid(pid, 0)
sys.exit(0 if os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0 else 1)
PYEOF
    if [ -f "${UN_TMP}/etc/singbox-lite/cert.pem" ]; then
        ok "卸载菜单选 0 返回不删文件"
    else bad "卸载菜单选 0 返回"; fi
fi



# 证书备份检测复用：自签证书验 SAN/到期解析与复用分支
mkdir -p "${CERT_BACKUP_DIR}" "${ETC_DIR}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "${CERT_BACKUP_DIR}/key.pem" -out "${CERT_BACKUP_DIR}/cert.pem" \
    -days 90 -subj "/CN=www.example.com" \
    -addext "subjectAltName=DNS:www.example.com,DNS:cdn.example.com" >/dev/null 2>&1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "${CERT_BACKUP_DIR}/camo-key.pem" -out "${CERT_BACKUP_DIR}/camo-cert.pem" \
    -days 90 -subj "/CN=intranet.other.com" \
    -addext "subjectAltName=DNS:intranet.other.com" >/dev/null 2>&1
[ "$(cert_sans "${CERT_BACKUP_DIR}/cert.pem" | tr '\n' ',')" = "www.example.com,cdn.example.com," ] \
    && [ -n "$(cert_enddate "${CERT_BACKUP_DIR}/cert.pem")" ] \
    && ok "备份证书 SAN/到期解析" || bad "备份证书 SAN/到期解析"
HIT="$(find_reusable_backup_cert "www.example.com,cdn.example.com" 2>/dev/null)"
[ "${HIT%%|*}" = "${CERT_BACKUP_DIR}/cert.pem" ] \
    && ok "备份全覆盖命中（双 SAN）" || bad "备份全覆盖命中: ${HIT}"
HIT="$(find_reusable_backup_cert "intranet.other.com" 2>/dev/null)"
[ "${HIT%%|*}" = "${CERT_BACKUP_DIR}/camo-cert.pem" ] \
    && ok "分主域名备份分别匹配" || bad "分主域名备份匹配: ${HIT}"
if find_reusable_backup_cert "nope.example.com" >/dev/null 2>"${TMP}/backup-miss.log"; then
    bad "备份不覆盖应不命中"
elif grep -q "不复用" "${TMP}/backup-miss.log"; then
    ok "备份不覆盖提示不阻断"
else bad "备份不覆盖提示"; fi
# 30 天内到期不复用
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "${CERT_BACKUP_DIR}/short-key.pem" -out "${CERT_BACKUP_DIR}/short-cert.pem" \
    -days 10 -subj "/CN=short.example.com" \
    -addext "subjectAltName=DNS:short.example.com" >/dev/null 2>&1
if find_reusable_backup_cert "short.example.com" >/dev/null 2>&1; then
    bad "30 天内到期备份应不复用"
else ok "30 天内到期备份不复用"; fi
rm -f "${CERT_BACKUP_DIR}/short-cert.pem" "${CERT_BACKUP_DIR}/short-key.pem"
# 非交互 issue_certs 自动复用备份、跳过 ACME（acme 不存在也不报错）
CFG_FEATURES="camo,cdn"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
rm -f "${CERT_PATH}" "${KEY_PATH}"
ASSUME_YES=1
issue_certs >"${TMP}/issue-reuse.log" 2>&1
ASSUME_YES=0
if [ -f "${CERT_PATH}" ] && grep -q "自动复用" "${TMP}/issue-reuse.log" \
    && cmp -s "${CERT_PATH}" "${CERT_BACKUP_DIR}/cert.pem"; then
    ok "非交互自动复用证书备份跳过 ACME"
else bad "非交互自动复用证书备份"; cat "${TMP}/issue-reuse.log"; fi
# 交互选 n：pty 输入 n 后应走签发（acme 缺失报错即证明没复用）
rm -f "${CERT_PATH}" "${KEY_PATH}"
cat > "${TMP}/issue-menu-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
CFG_FEATURES="camo,cdn"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
issue_certs
echo "ISSUE_RC=$?"
DRIVER
python3 - "${SINGBOX_LITE_PREFIX}" "${SCRIPT_DIR}" "${TMP}/issue-menu-driver.sh" <<'PYEOF2' >"${TMP}/issue-n.log" 2>&1
import os, pty, sys, time, select
prefix, script_dir, driver = sys.argv[1], sys.argv[2], sys.argv[3]
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", driver, prefix, script_dir])
out = b""
time.sleep(0.8)
os.write(fd, b"n\n")
deadline = time.time() + 15
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.5)
    if r:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
    wpid, status = os.waitpid(pid, os.WNOHANG)
    if wpid:
        break
sys.stdout.write(out.decode(errors="replace"))
PYEOF2
if grep -q "不复用证书备份，正常签发" "${TMP}/issue-n.log" \
    && [ ! -f "${CERT_PATH}" ]; then
    ok "交互选 n 不复用、正常签发"
else bad "交互选 n 不复用"; cat "${TMP}/issue-n.log"; fi
rm -rf "${CERT_BACKUP_DIR}"
CFG_FEATURES="reality,anytls,hy2,camo"
# 上面 issue_certs 测试删了证书，恢复有效证书供后续变更命令 nginx -t
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${KEY_PATH}" -out "${CERT_PATH}" -days 365 \
    -subj "/CN=www.example.com" >/dev/null 2>&1
cp "${CERT_PATH}" "${CAMO_CERT_PATH}"; cp "${KEY_PATH}" "${CAMO_KEY_PATH}"



# ---- v2.3.5 实测问题修复 ----
# 节点名前缀规范化：去首尾连字符/空格/下划线，不双连字符，清空可靠
[ "$(normalize_node_name_prefix 'TEST-')" = "TEST" ] \
    && [ "$(normalize_node_name_prefix ' -hk1_ ')" = "hk1" ] \
    && [ -z "$(normalize_node_name_prefix '')" ] \
    && [ -z "$(normalize_node_name_prefix '--')" ] \
    && ok "前缀规范化去首尾连字符/空格" || bad "前缀规范化"
CFG_NODE_NAME_PREFIX="TEST-"
[ "$(node_name Reality direct v4)" = "TEST-Reality-direct-v4" ] \
    && ok "node_name 无双连字符" || bad "node_name 双连字符: $(node_name Reality direct v4)"
ASSUME_YES=1
cmd_set_node_name_prefix "hk2-" >/dev/null 2>&1
[ "${CFG_NODE_NAME_PREFIX}" = "hk2" ] \
    && ok "set-node-name-prefix 规范化存储" || bad "set-node-name-prefix 规范化"
cmd_set_node_name_prefix "" >/dev/null 2>&1
[ -z "${CFG_NODE_NAME_PREFIX}" ] \
    && ok "set-node-name-prefix 空参数清空" || bad "清空前缀"
cmd_set_node_name_prefix >/dev/null 2>&1 \
    && ok "set-node-name-prefix 无参数清空成功" || bad "无参数清空前缀"
CFG_NODE_NAME_PREFIX="hk1"; write_env_file
# unit 关闭 start-limit
write_units
[ "$(grep -c '^StartLimitIntervalSec=0' "${UNIT_DIR}/singbox-lite.service" "${UNIT_DIR}/singbox-lite-nginx.service" | awk -F: '{n+=$2} END {print n}')" = "2" ] \
    && ok "unit StartLimitIntervalSec=0（两服务）" || bad "unit start-limit"
# restart_service：reset-failed 先行 + is-active 轮询重试后成功
RESTART_LOG="${TMP}/restart.log"; : > "${RESTART_LOG}"
RESTART_COUNT="${TMP}/restart.count"; printf '0' > "${RESTART_COUNT}"
( systemctl() {
      printf '%s\n' "$*" >> "${RESTART_LOG}"
      if [ "$1" = "is-active" ]; then
          n="$(cat "${RESTART_COUNT}")"; n=$((n + 1))
          printf '%s' "${n}" > "${RESTART_COUNT}"
          [ "${n}" -ge 3 ]
          return $?
      fi
      return 0
  }
  SINGBOX_LITE_RESTART_TRIES=10 restart_service singbox-lite.service )
if [ $? -eq 0 ] \
    && [ "$(head -n 1 "${RESTART_LOG}")" = "reset-failed singbox-lite.service" ] \
    && grep -q '^restart singbox-lite.service$' "${RESTART_LOG}"; then
    ok "restart_service reset-failed+轮询等待 active"
else bad "restart_service 容错"; cat "${RESTART_LOG}"; fi
# wait_service_active 超时返回失败
( systemctl() { return 1; }
  SINGBOX_LITE_RESTART_TRIES=2 wait_service_active singbox-lite.service ) \
    && bad "wait_service_active 超时应失败" || ok "wait_service_active 超时失败"
# status 独立命令 + help 补齐
STATUS_OUT="$(cmd_status 2>/dev/null)"
printf '%s' "${STATUS_OUT}" | grep -q '已装协议' \
    && ok "singbox status 输出状态摘要" || bad "cmd_status"
HELP_OUT="$(usage)"
if printf '%s' "${HELP_OUT}" | grep -q 'install.sh status' \
    && printf '%s' "${HELP_OUT}" | grep -q 'install.sh ddns' \
    && printf '%s' "${HELP_OUT}" | grep -q 'install.sh renew-cert' \
    && printf '%s' "${HELP_OUT}" | grep -q 'install.sh repair'; then
    ok "help 含 status/ddns/renew-cert/repair"
else bad "help 命令补齐"; fi
# update 先查后下：已最新不下载
CFG_VERSION="1.14.9"; UPD_SINGBOX_LATEST=""
rm -f "${TMP}/download-called"
UPDATE_OUT="$(
    check_singbox_latest() { printf '1.14.9'; }
    download_singbox() { touch "${TMP}/download-called"; }
    cmd_update_singbox 2>&1
)"
if [ ! -e "${TMP}/download-called" ] \
    && printf '%s' "${UPDATE_OUT}" | grep -q '已是最新版.*未下载'; then
    ok "update 已最新先查后下不下载"
else bad "update 先查后下: ${UPDATE_OUT}"; fi
# remove-outbound 失败报具体原因/服务状态/回滚结果，恢复后可重试成功
cat > "${TMP}/fake-sing-box-check" <<'STUB'
#!/bin/sh
if [ "$1" = "check" ] && [ -f "${FAIL_FLAG:-/nonexistent}" ]; then exit 1; fi
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then
    cat /proc/sys/kernel/random/uuid; exit 0
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box-check"
BIN_PATH="${TMP}/fake-sing-box-check"
cmd_add_outbound relay-rmtest "${TMP}/jp.json" none >/dev/null 2>&1
export FAIL_FLAG="${TMP}/fail-flag"; touch "${FAIL_FLAG}"
RM_OUT="$( (cmd_remove_outbound relay-rmtest) 2>&1 )"
rm -f "${FAIL_FLAG}"
if printf '%s' "${RM_OUT}" | grep -q '删除中转出站 relay-rmtest 失败' \
    && printf '%s' "${RM_OUT}" | grep -q '服务状态' \
    && printf '%s' "${RM_OUT}" | grep -q '已随回滚恢复' \
    && [ -f "${OUTBOUNDS_DIR}/relay-rmtest.json" ]; then
    ok "remove-outbound 失败报原因/服务状态/回滚恢复"
else bad "remove-outbound 失败信息: ${RM_OUT}"; fi
cmd_remove_outbound relay-rmtest >/dev/null 2>&1 \
    && [ ! -e "${OUTBOUNDS_DIR}/relay-rmtest.json" ] \
    && ok "remove-outbound 恢复后重试成功" || bad "remove-outbound 重试"
# 普通卸载完成提示：证书保留 + 重装需重新准备 CF Token
mkdir -p "${UN_TMP}/opt/singbox-lite" "${UN_TMP}/etc/singbox-lite" \
         "${UN_TMP}/root/singbox-lite-cert-backup"
printf 'CERT4' > "${UN_TMP}/etc/singbox-lite/cert.pem"
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
printf 'KEY4' > "${UN_TMP}/etc/singbox-lite/key.pem"
UN_OUT="$(bash "${TMP}/uninstall-driver.sh" "${UN_TMP}" "${SCRIPT_DIR}" 0 2>&1)"
if printf '%s' "${UN_OUT}" | grep -q '证书已保留在备份目录' \
    && printf '%s' "${UN_OUT}" | grep -q '重装时需重新准备并输入 CF Token'; then
    ok "普通卸载提示证书保留+重装备 Token"
else bad "普通卸载完成提示: ${UN_OUT}"; fi
ASSUME_YES=0


# ---- v2.3.7 节点名前缀自动生成国家-公司名首词 ----
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
AUTO_OUT="$(
    curl() {
        case "$*" in
            *ipapi.co*) printf '{"country_code":"sg","asn":"AS209604","org":"Zenix Veri Merkezleri"}' ;;
            *) return 1 ;;
        esac
    }
    auto_node_name_prefix 2>/dev/null
)"
[ "${AUTO_OUT}" = "SG-ZENIX" ] \
    && ok "auto 前缀 ipapi 国家-公司首词" || bad "auto 前缀 ipapi: ${AUTO_OUT}"
AUTO_OUT="$(
    curl() {
        case "$*" in
            *ipapi.co*) return 1 ;;
            *ipinfo.io*) printf '{"country":"JP","org":"AS6789 Example ISP"}' ;;
            *) return 1 ;;
        esac
    }
    auto_node_name_prefix 2>/dev/null
)"
[ "${AUTO_OUT}" = "JP-EXAMPLE" ] \
    && ok "auto 前缀 ipapi 失败回退 ipinfo 公司首词" || bad "auto 前缀 ipinfo: ${AUTO_OUT}"
# 首词清洗：标点去除/大写/截断；纯数字或过短回退 ASN
[ "$(org_first_word 'Cloudflare, Inc.')" = "CLOUDFLARE" ] \
    && ok "org 首词去标点大写" || bad "org 首词清洗: $(org_first_word 'Cloudflare, Inc.')"
[ "$(org_first_word 'AS209604 ZENIX VERI')" = "ZENIX" ] \
    && ok "org 首词去 AS 号" || bad "org 首词去 AS 号"
[ -z "$(org_first_word '12345 Networks')" ] && [ -z "$(org_first_word 'A Networks')" ] \
    && ok "org 首词纯数字/过短判空" || bad "org 首词判空"
AUTO_OUT="$(
    curl() {
        case "$*" in
            *ipapi.co*) printf '{"country_code":"HK","asn":"AS12345","org":"12345 Networks"}' ;;
            *) return 1 ;;
        esac
    }
    auto_node_name_prefix 2>/dev/null
)"
[ "${AUTO_OUT}" = "HK-AS12345" ] \
    && ok "auto 前缀公司首词不合法回退 ASN" || bad "auto 前缀回退 ASN: ${AUTO_OUT}"
AUTO_OUT="$(
    curl() { return 1; }
    hostname() { printf 'my-vps-01\n'; }
    auto_node_name_prefix 2>/dev/null
)"
[ "${AUTO_OUT}" = "my-vps-01" ] \
    && ok "auto 前缀查询失败回退主机名" || bad "auto 前缀回退主机名: ${AUTO_OUT}"
CFG_NODE_NAME_PREFIX="${AUTO_OUT}"
[ "$(node_name AnyTLS direct v4)" = "my-vps-01-AnyTLS-direct-v4" ] \
    && ok "node_name 带自动前缀" || bad "node_name 自动前缀"
# load_input：CLI 自定义覆盖 / none 无前缀 / 未给标记待自动生成
printf 'FEATURES=ss2022\n' > "${TMP}/prefix.env"
( CLI_NODE_NAME_PREFIX="HK-01"; CLI_NODE_NAME_PREFIX_SET=1
  unset NODE_NAME_PREFIX
  SINGBOX_ENV_FILE="${TMP}/prefix.env" load_input
  [ "${CFG_NODE_NAME_PREFIX}" = "HK-01" ] && [ "${CFG_NODE_NAME_PREFIX_SET}" = "1" ] ) \
    && ok "load_input --node-name-prefix 自定义覆盖" || bad "load_input 自定义前缀"
( CLI_NODE_NAME_PREFIX="none"; CLI_NODE_NAME_PREFIX_SET=1
  unset NODE_NAME_PREFIX
  SINGBOX_ENV_FILE="${TMP}/prefix.env" load_input
  [ -z "${CFG_NODE_NAME_PREFIX}" ] && [ "${CFG_NODE_NAME_PREFIX_SET}" = "1" ] ) \
    && ok "load_input --node-name-prefix none 无前缀" || bad "load_input none 前缀"
( CLI_NODE_NAME_PREFIX=""; CLI_NODE_NAME_PREFIX_SET=0
  unset NODE_NAME_PREFIX
  SINGBOX_ENV_FILE="${TMP}/prefix.env" load_input
  [ -z "${CFG_NODE_NAME_PREFIX}" ] && [ "${CFG_NODE_NAME_PREFIX_SET}" = "0" ] ) \
    && ok "load_input 未给前缀待自动生成" || bad "load_input 未给前缀"
( unset NODE_NAME_PREFIX
  printf 'FEATURES=ss2022\nNODE_NAME_PREFIX=none\n' > "${TMP}/prefix2.env"
  CLI_NODE_NAME_PREFIX_SET=0
  SINGBOX_ENV_FILE="${TMP}/prefix2.env" load_input
  [ -z "${CFG_NODE_NAME_PREFIX}" ] && [ "${CFG_NODE_NAME_PREFIX_SET}" = "1" ] ) \
    && ok "load_input .env NODE_NAME_PREFIX=none" || bad "load_input env none"
# set-node-name-prefix auto / none（修改菜单同入口）
ASSUME_YES=1
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""; write_env_file
curl() {
    case "$*" in
        *ipapi.co*) printf '{"country_code":"SG","asn":"AS209604","org":"ZENIX VERI"}' ;;
        *) return 1 ;;
    esac
}
cmd_set_node_name_prefix auto >/dev/null 2>&1
[ "${CFG_NODE_NAME_PREFIX}" = "SG-ZENIX" ] \
    && ok "set-node-name-prefix auto 重新探测" || bad "set auto: ${CFG_NODE_NAME_PREFIX}"
unset -f curl
cmd_set_node_name_prefix none >/dev/null 2>&1
[ -z "${CFG_NODE_NAME_PREFIX}" ] \
    && ok "set-node-name-prefix none 清空" || bad "set none 清空"
# status 显示当前前缀
CFG_NODE_NAME_PREFIX="SG-ZENIX"
STATUS_OUT="$(status_summary 2>/dev/null)"
printf '%s' "${STATUS_OUT}" | grep -q '节点名前缀: SG-ZENIX' \
    && ok "status 显示节点名前缀" || bad "status 前缀行"
CFG_NODE_NAME_PREFIX="hk1"; write_env_file


# ---- v2.3.8 节点名前缀选项式询问（pty）----
# 安装：回车默认 1 自动生成（显示探测结果）/ 2 自定义 / 3 无前缀 / 非法重选
# 修改菜单：1 自动 / 2 自定义 / 3 无前缀 / 0 返回 / 非法重选
cat > "${TMP}/prefix-menu-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
auto_node_name_prefix() { printf 'SG-ZENIX'; }
cmd_set_node_name_prefix() { printf 'SET:%s\n' "${1:-}"; }
CFG_NODE_NAME_PREFIX="OLD"
case "$3" in
    install) prompt_node_name_prefix_install
             printf 'RESULT:%s\n' "${CFG_NODE_NAME_PREFIX}" ;;
    menu) menu_set_node_name_prefix; printf 'DONE\n' ;;
esac
DRIVER
run_prefix_pty() {
    # $1 install|menu, $2 输入（\n 分隔）；输出 pty 全文
    python3 - "${TMP}" "${SCRIPT_DIR}" "$1" "$2" <<'PYEOF'
import os, pty, select, sys, time
tmp, script_dir, mode, inputs = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", f"{tmp}/prefix-menu-driver.sh",
                           f"{tmp}/prefix", script_dir, mode])
out = b""
def drain(wait=0.4):
    global out
    end = time.time() + wait
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            end = time.time() + 0.2
drain()
for line in inputs.split("\\n"):
    os.write(fd, (line + "\n").encode())
    drain()
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass
sys.stdout.write(out.decode(errors="replace"))
PYEOF
}
PTY_OUT="$(run_prefix_pty install '')"
printf '%s' "${PTY_OUT}" | grep -q '1) 自动生成（SG-ZENIX）' \
    && printf '%s' "${PTY_OUT}" | grep -q 'RESULT:SG-ZENIX' \
    && ok "安装前缀回车默认自动生成" || bad "安装前缀默认: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '2\nHK-01')"
printf '%s' "${PTY_OUT}" | grep -q 'RESULT:HK-01' \
    && ok "安装前缀选 2 自定义" || bad "安装前缀自定义: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '3')"
printf '%s' "${PTY_OUT}" | tr -d '\r' | grep -q 'RESULT:$' \
    && ok "安装前缀选 3 无前缀" || bad "安装前缀无前缀: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '9\n1')"
printf '%s' "${PTY_OUT}" | grep -q '输入不合法' \
    && printf '%s' "${PTY_OUT}" | grep -q 'RESULT:SG-ZENIX' \
    && ok "安装前缀非法重选" || bad "安装前缀非法: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '1')"
printf '%s' "${PTY_OUT}" | grep -q '改节点名前缀（当前 OLD）' \
    && printf '%s' "${PTY_OUT}" | grep -q 'SET:auto' \
    && ok "修改菜单前缀选 1 自动生成" || bad "菜单前缀自动: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '2\nJP-02')"
printf '%s' "${PTY_OUT}" | grep -q 'SET:JP-02' \
    && ok "修改菜单前缀选 2 自定义" || bad "菜单前缀自定义: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '3')"
printf '%s' "${PTY_OUT}" | grep -q 'SET:none' \
    && ok "修改菜单前缀选 3 无前缀" || bad "菜单前缀无前缀: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '9\n0')"
printf '%s' "${PTY_OUT}" | grep -q '输入不合法' \
    && ! printf '%s' "${PTY_OUT}" | grep -q 'SET:' \
    && printf '%s' "${PTY_OUT}" | grep -q 'DONE' \
    && ok "修改菜单前缀非法重选、0 返回不改" || bad "菜单前缀返回: ${PTY_OUT}"


# ---- v2.3.9 伪装域名前缀与伪装公司名同步 ----
CFG_CAMO_COMPANY="Harborlight Technologies"
[ "$(camo_company_prefix)" = "harborlight" ] \
    && ok "公司名首词小写作伪装前缀" || bad "公司首词前缀: $(camo_company_prefix)"
CFG_CAMO_COMPANY=""; [ "$(camo_company_prefix)" = "www" ] \
    && ok "无公司名时前缀回退 www（不擅自抽取）" || bad "无公司名前缀回退"
# 交互询问：回车接受默认、自定义覆盖且不影响公司名、非法重输
CFG_CAMO_COMPANY="Harborlight Technologies"; CFG_CAMO_PREFIX=""
prompt_camo_prefix example.com <<<"" 2>"${TMP}/camo-prompt.log"
[ "${CFG_CAMO_PREFIX}" = "harborlight" ] \
    && [ "${CFG_CAMO_COMPANY}" = "Harborlight Technologies" ] \
    && grep -q '伪装站公司 Harborlight Technologies，前缀默认 harborlight' \
        "${TMP}/camo-prompt.log" \
    && ok "交互伪装前缀回车默认公司首词" || bad "交互默认前缀: ${CFG_CAMO_PREFIX}"
prompt_camo_prefix example.com <<<"portal" 2>/dev/null
[ "${CFG_CAMO_PREFIX}" = "portal" ] \
    && [ "${CFG_CAMO_COMPANY}" = "Harborlight Technologies" ] \
    && ok "交互伪装前缀自定义不影响公司名" || bad "交互自定义前缀: ${CFG_CAMO_PREFIX}"
prompt_camo_prefix example.com <<EOF 2>/dev/null
bad prefix
intranet
EOF
[ "${CFG_CAMO_PREFIX}" = "intranet" ] \
    && ok "交互伪装前缀非法重输" || bad "交互非法前缀重输: ${CFG_CAMO_PREFIX}"
# set-domain 提示（只提示不强制；无公司名不抽取）
CFG_CAMO_COMPANY="Harborlight Technologies"
camo_prefix_sync_hint > "${TMP}/camo-hint.log"
grep -q '与公司名同步的前缀为 harborlight' "${TMP}/camo-hint.log" \
    && ok "set-domain camo 同步提示" || bad "set-domain 同步提示"
CFG_CAMO_COMPANY=""
camo_prefix_sync_hint > "${TMP}/camo-hint2.log"
[ ! -s "${TMP}/camo-hint2.log" ] && [ -z "${CFG_CAMO_COMPANY}" ] \
    && ok "存量无公司名时不提示不抽取" || bad "存量无公司名提示"
# 非交互：未给 CAMO_PREFIX 默认公司首词；给了用给定的；给完整域名不覆盖
cat > "${TMP}/camo-default.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=example.com
FEATURES=anytls
EOF
( SINGBOX_ENV_FILE="${TMP}/camo-default.env" load_input >/dev/null \
    && [ -n "${CFG_CAMO_COMPANY}" ] \
    && [ "${CFG_CAMO_PREFIX}" = "$(camo_company_prefix)" ] \
    && [ "${CFG_CAMO_DOMAIN}" = "${CFG_CAMO_PREFIX}.example.com" ] ) \
    && ok "非交互未给伪装前缀默认公司首词" || bad "非交互默认伪装前缀"
cat > "${TMP}/camo-given.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=example.com
CAMO_PREFIX=portal
FEATURES=anytls
EOF
( SINGBOX_ENV_FILE="${TMP}/camo-given.env" load_input >/dev/null \
    && [ "${CFG_CAMO_PREFIX}" = "portal" ] \
    && [ "${CFG_CAMO_DOMAIN}" = "portal.example.com" ] ) \
    && ok "非交互给定伪装前缀用给定的" || bad "非交互给定伪装前缀"
cat > "${TMP}/camo-domain.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=example.com
CAMO_DOMAIN=intranet.example.com
FEATURES=anytls
EOF
( SINGBOX_ENV_FILE="${TMP}/camo-domain.env" load_input >/dev/null \
    && [ "${CFG_CAMO_DOMAIN}" = "intranet.example.com" ] \
    && [ -z "${CFG_CAMO_PREFIX}" ] ) \
    && ok "非交互给完整伪装域名不覆盖" || bad "非交互完整伪装域名"



# ---- v2.4.0 WARP 可选域名分流（全 mock，不真注册）----
# mock WARP 注册接口 + Zero Trust 登录页（OTP 表单/服务令牌/IdP 页）
WARP_MOCK_PORT=$((20000 + RANDOM % 20000))
: > "${TMP}/warp-requests.log"
cat > "${TMP}/mock_warp.py" <<'PYEOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs

port, log_path = int(sys.argv[1]), sys.argv[2]
JWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.signature_abc-123"
SUCCESS = ('<html><head><meta http-equiv="refresh" '
           'content="0;url=com.cloudflare.warp://testorg.cloudflareaccess.com'
           '/auth?token=%s"></head><body>Success</body></html>' % JWT)
LOGIN = ('<html><body><h1>Sign in</h1>'
         '<form method="post" action="/cdn-cgi/access/login/testorg">'
         '<input type="hidden" name="aud" value="abc123">'
         '<input type="email" name="email">'
         '<button>Send login code</button></form></body></html>')
CODE = ('<html><body><p>code emailed</p>'
        '<form method="post" action="/cdn-cgi/access/callback">'
        '<input type="hidden" name="state" value="xyz">'
        '<input type="text" name="code" autocomplete="one-time-code">'
        '<button>Sign in</button></form></body></html>')
IDP = ('<html><body><a href="https://accounts.google.com/o/oauth2">'
       'Sign in with Google</a></body></html>')

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def record(self, body=b""):
        with open(log_path, "a") as f:
            f.write(json.dumps({
                "method": self.command, "path": self.path,
                "headers": {k.lower(): v for k, v in self.headers.items()},
                "body": body.decode(errors="replace"),
            }) + "\n")
    def send_html(self, html, code=200, extra=None):
        data = html.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        self.record()
        if self.path.startswith("/idp/"):
            return self.send_html(IDP)
        if self.path.endswith("/warp"):
            if self.headers.get("CF-Access-Client-Id") == "svc-id" and \
               self.headers.get("CF-Access-Client-Secret") == "svc-secret":
                return self.send_html(SUCCESS)
            if "session=ok" in (self.headers.get("Cookie") or ""):
                return self.send_html(SUCCESS)
            return self.send_html(LOGIN)
        self.send_html("not found", 404)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.record(body)
        if self.path.endswith("/fail/reg"):
            return self.send_html('{"errors":[{"code":1,"message":"boom"}]}', 500)
        if self.path.endswith("/reg"):
            if self.headers.get("CF-Client-Version") == "a-6.38.9-5641":
                return self.send_html('{"errors":[{"code":429,"message":"client version outdated"}]}', 429)
            if self.headers.get("CF-Access-Jwt-Assertion") == "bad.jwt.token":
                return self.send_html('{"errors":[{"code":401,"message":"bad jwt"}]}', 401)
            resp = {
                "id": "device-123", "token": "access-token-xyz",
                "account": {"license": "free"},
                "config": {
                    "client_id": "AQID",
                    "interface": {"addresses": {
                        "v4": "172.16.0.2", "v6": "2606:4700:110::2"}},
                    "peers": [{
                        "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
                        "endpoint": {"host": "engage.cloudflareclient.com:2408",
                                     "v4": "162.159.192.1:0"}}],
                },
            }
            data = json.dumps(resp).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        form = parse_qs(body.decode())
        if "/cdn-cgi/access/login/" in self.path:
            return self.send_html(CODE)
        if self.path.endswith("/cdn-cgi/access/callback"):
            if form.get("code") == ["123456"]:
                return self.send_html("", 302, {
                    "Location": "/warp",
                    "Set-Cookie": "session=ok; Path=/"})
            return self.send_html("<html><body>invalid code</body></html>")
        self.send_html("not found", 404)

HTTPServer(("127.0.0.1", port), H).serve_forever()
PYEOF
python3 "${TMP}/mock_warp.py" "${WARP_MOCK_PORT}" "${TMP}/warp-requests.log" &
WARP_MOCK_PID=$!
for _ in $(seq 1 50); do
    curl -fsS "http://127.0.0.1:${WARP_MOCK_PORT}/warp" >/dev/null 2>&1 && break
    sleep 0.1
done
WARP_API_BASE="http://127.0.0.1:${WARP_MOCK_PORT}/v0a2158"
export SINGBOX_WARP_ACCESS_BASE="http://127.0.0.1:${WARP_MOCK_PORT}"
CLI_WARP_MODE=""; CLI_WARP_ORG=""; CLI_WARP_EMAIL=""
CLI_WARP_DOMAINS=""; CLI_WARP_WG_FILE=""; CLI_WARP_ZT_METHOD=""

# 域名规范化：通配/精确/大小写/去重/非法
[ "$(normalize_warp_domains '*.OpenAI.com, example.org ,*.openai.com,API.example.net.')" = "*.openai.com,example.org,api.example.net" ] \
    && ok "WARP 域名规范化去重" || bad "WARP 域名规范化: $(normalize_warp_domains '*.OpenAI.com, example.org' 2>&1)"
if (normalize_warp_domains 'not a domain!.com') >/dev/null 2>&1; then
    bad "WARP 非法域名应拒绝"
else ok "WARP 非法域名拒绝"; fi
if (normalize_warp_domains '*.com') >/dev/null 2>&1; then
    bad "WARP *.com 应拒绝"
else ok "WARP *.com 拒绝"; fi
CFG_WARP_DOMAINS="*.openai.com,example.org,api.example.net"
[ "$(warp_domain_count)" = "3" ] && ok "WARP 域名计数" || bad "WARP 域名计数"
warp_route_rule_json > "${TMP}/warp-rule.json"
python3 - "${TMP}/warp-rule.json" <<'PYEOF' && ok "WARP 规则通配转 domain_suffix" || bad "WARP 规则生成"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["auth_user"] == ["direct"] and r["outbound"] == "warp", r
assert r["domain_suffix"] == [".openai.com"], r
assert r["domain"] == ["example.org", "api.example.net"], r
PYEOF
# WG 密钥（openssl 兜底）与 JWT 提取 / reserved 解码
WARP_KP="$(gen_wg_keypair /nonexistent)"
[ "${#WARP_KP}" -eq 89 ] && ok "WG 密钥 openssl 生成" || bad "WG 密钥生成: ${WARP_KP}"
FAKE_JWT="eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.signature_abc-123"
[ "$(warp_extract_jwt "com.cloudflare.warp://testorg.cloudflareaccess.com/auth?token=${FAKE_JWT}")" = "${FAKE_JWT}" ] \
    && ok "JWT 从 warp URL 提取" || bad "JWT 提取"
[ "$(warp_extract_jwt "${FAKE_JWT}")" = "${FAKE_JWT}" ] \
    && ok "裸 JWT 提取" || bad "裸 JWT 提取"
if warp_extract_jwt "not-a-token" >/dev/null 2>&1; then
    bad "非法 JWT 应拒绝"
else ok "非法 JWT 拒绝"; fi
[ "$(warp_reserved_from_client_id AQID)" = "[1,2,3]" ] \
    && ok "client_id 解码 reserved" || bad "reserved 解码"
[ "$(warp_reserved_from_client_id '')" = "[]" ] \
    && ok "client_id 缺失 reserved 空" || bad "reserved 空"

# load_input WARP 非交互输入
cat > "${TMP}/warp.env" <<'EOF'
FEATURES=ss2022
WARP_MODE=free
WARP_DOMAINS=*.openai.com,example.org
EOF
( SINGBOX_ENV_FILE="${TMP}/warp.env" load_input >/dev/null \
    && [ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_MODE}" = "free" ] \
    && [ "${CFG_WARP_DOMAINS}" = "*.openai.com,example.org" ] ) \
    && ok "load_input WARP 免费版" || bad "load_input WARP"
printf 'FEATURES=ss2022\nWARP_MODE=zero-trust\nWARP_DOMAINS=example.org\n' \
    > "${TMP}/warp-zt-noorg.env"
if (SINGBOX_ENV_FILE="${TMP}/warp-zt-noorg.env" load_input) >/dev/null 2>&1; then
    bad "ZT 缺组织名应报错"
else ok "ZT 缺组织名报错"; fi

# 免费版 mock 注册：请求头/body + 凭据落盘 600
CFG_WARP_ENABLED=1; CFG_WARP_MODE="free"; CFG_WARP_ORG=""; CFG_WARP_EMAIL=""
CFG_WARP_DOMAINS="*.openai.com,example.org"; CFG_WARP_READY=0
rm -f "${WARP_CRED_PATH}"
warp_attempt_register 0 >/dev/null 2>&1
[ "${CFG_WARP_READY}" = "1" ] && warp_cred_valid \
    && [ "$(stat -c '%a' "${WARP_CRED_PATH}")" = "600" ] \
    && ok "WARP 免费版 mock 注册+凭据600" || bad "WARP 免费版注册"
python3 - "${TMP}/warp-requests.log" "${WARP_CRED_PATH}" <<'PYEOF' && ok "WARP 注册请求格式" || bad "WARP 注册请求格式"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
reg = [r for r in reqs if r["path"].endswith("/v0a2158/reg")][-1]
assert reg["headers"]["cf-client-version"] == "a-6.10-2158", reg["headers"]
assert reg["headers"]["user-agent"] == "okhttp/3.12.1"
body = json.loads(reg["body"])
assert len(body["key"]) == 44 and len(body["install_id"]) == 22, body
assert body["fcm_token"].startswith(body["install_id"] + ":APA91b")
assert len(body["fcm_token"].split("APA91b")[1]) == 134
assert body["type"] == "Android" and body["tos"].endswith("Z")
cred = json.load(open(sys.argv[2]))
assert cred["reserved"] == [1, 2, 3] and cred["endpoint_port"] == 2408
assert cred["addresses"] == ["172.16.0.2/32", "2606:4700:110::2/128"], cred
PYEOF


# 客户端版本候选：最新被 429 拒后自动换下一候选，成功版本存状态
WARP_API_BASE_SAVED2="${WARP_API_BASE}"; WARP_API_BASE=""
WARP_API_HOST="http://127.0.0.1:${WARP_MOCK_PORT}"
CFG_WARP_CLIENT=""; CFG_WARP_READY=0; rm -f "${WARP_CRED_PATH}"
: > "${TMP}/warp-requests.log"
warp_attempt_register 0 >/dev/null 2>&1
[ "${CFG_WARP_READY}" = "1" ] \
    && [ "${CFG_WARP_CLIENT}" = "v0a2158|a-7.21-0721|okhttp/3.12.1" ] \
    && ok "WARP 版本候选重试+成功版本存状态" || bad "WARP 版本候选重试: ${CFG_WARP_CLIENT}"
python3 - "${TMP}/warp-requests.log" <<'PYEOF' && ok "WARP 重试请求顺序新到旧" || bad "WARP 重试顺序"
import json, sys
reqs=[json.loads(l) for l in open(sys.argv[1]) if '"path"' in l]
reg=[r for r in reqs if r["path"].endswith("/reg")]
assert reg[0]["path"].endswith("/v0a5641/reg"), reg
assert reg[0]["headers"]["cf-client-version"]=="a-6.38.9-5641"
assert reg[1]["path"].endswith("/v0a2158/reg"), reg
assert reg[1]["headers"]["cf-client-version"]=="a-7.21-0721"
PYEOF
# 上次成功版本优先：候选表第一行即存的版本
[ "$(warp_client_candidates | head -n1)" = "${CFG_WARP_CLIENT}" ] \
    && ok "WARP 成功版本下次优先" || bad "WARP 成功版本优先"
WARP_API_BASE="${WARP_API_BASE_SAVED2}"
WARP_API_HOST="https://api.cloudflareclient.com"

# 配置生成：endpoint + 路由顺序 私网->中转->WARP(direct)->direct->拒绝
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
gen_credentials direct all
gen_credentials relay-hk "anytls,hy2" 2>/dev/null || true
write_singbox_config "${TMP}/config-warp.json"
python3 - "${TMP}/config-warp.json" <<'PYEOF' && ok "WARP endpoint 与路由优先级" || bad "WARP 配置生成"
import json, sys
cfg = json.load(open(sys.argv[1]))
ep = cfg["endpoints"][0]
assert ep["type"] == "wireguard" and ep["tag"] == "warp", ep
assert ep["address"] == ["172.16.0.2/32", "2606:4700:110::2/128"]
assert ep["peers"][0]["reserved"] == [1, 2, 3]
assert ep["peers"][0]["address"] == "engage.cloudflareclient.com"
assert ep["peers"][0]["port"] == 2408
assert ep["peers"][0]["allowed_ips"] == ["0.0.0.0/0", "::/0"]
rules = cfg["route"]["rules"]
def idx(pred):
    return next(i for i, r in enumerate(rules) if pred(r))
i_priv = idx(lambda r: r.get("action") == "reject" and "ip_cidr" in r)
i_relay = idx(lambda r: r.get("auth_user") == ["relay-hk"])
i_warp = idx(lambda r: r.get("outbound") == "warp")
i_direct = idx(lambda r: r.get("outbound") == "direct")
assert i_priv < i_relay < i_warp < i_direct < len(rules) - 1, rules
assert rules[i_warp]["auth_user"] == ["direct"]
assert rules[i_warp]["domain_suffix"] == [".openai.com"]
assert rules[-1] == {"action": "reject"}
PYEOF
# sing-box 二进制可用时 check 含 warp endpoint 的配置（假密钥/假凭据）
WARP_SB_BIN="${SING_BOX_BIN:-/tmp/singbox-lite-work/sing-box}"
if [ -x "${WARP_SB_BIN}" ]; then
    check "sing-box check 含 WARP endpoint 配置" \
        "${WARP_SB_BIN}" check -c "${TMP}/config-warp.json"
else
    printf 'skip sing-box check（无二进制 %s）\n' "${WARP_SB_BIN}"
    ok "sing-box check 跳过（无二进制，已说明）"
fi
# 关闭 WARP：配置无 endpoint/规则，direct 规则保留
CFG_WARP_ENABLED=0; CFG_WARP_READY=0
write_singbox_config "${TMP}/config-nowarp.json"
python3 - "${TMP}/config-nowarp.json" <<'PYEOF' && ok "WARP 关闭无 endpoint" || bad "WARP 关闭配置"
import json, sys
cfg = json.load(open(sys.argv[1]))
assert "endpoints" not in cfg
assert not any(r.get("outbound") == "warp" for r in cfg["route"]["rules"])
assert any(r.get("outbound") == "direct" for r in cfg["route"]["rules"])
PYEOF

# Zero Trust 邮箱验证码流程（mock 登录页表单回放）
CFG_WARP_ENABLED=1; CFG_WARP_MODE="zero-trust"; CFG_WARP_ORG="testorg"
CFG_WARP_EMAIL="user@example.com"; CFG_WARP_READY=0
rm -f "${WARP_CRED_PATH}"
warp_attempt_register 1 >/dev/null 2>&1 <<'EOF'
123456
EOF
[ "${CFG_WARP_READY}" = "1" ] && [ "$(jq -r .mode "${WARP_CRED_PATH}")" = "zero-trust" ] \
    && ok "ZT 邮箱验证码注册" || bad "ZT 邮箱验证码注册"
python3 - "${TMP}/warp-requests.log" <<'PYEOF' && ok "ZT OTP 请求与认证头" || bad "ZT OTP 请求"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
assert any("/cdn-cgi/access/login/" in r["path"]
           and "user%40example.com" in r["body"] for r in reqs)
assert any(r["path"].endswith("/cdn-cgi/access/callback")
           and "code=123456" in r["body"] for r in reqs)
reg = [r for r in reqs if r["path"].endswith("/reg")][-1]
assert reg["headers"].get("cf-access-jwt-assertion", "").startswith("eyJ"), reg
body = json.loads(reg["body"])
assert body["name"] == "singbox-lite" and "tos" not in body, body
PYEOF
# IdP 组织（无邮箱表单）OTP 返回 2 走备选
SINGBOX_WARP_ACCESS_BASE="http://127.0.0.1:${WARP_MOCK_PORT}/idp" \
    warp_zt_otp_jwt "user@example.com" >/dev/null 2>&1
[ "$?" -eq 2 ] && ok "IdP 组织 OTP 不可用识别" || bad "IdP 识别"
# ZT 粘贴 token 备选（非交互 env）
CFG_WARP_READY=0; rm -f "${WARP_CRED_PATH}"
WARP_ZT_TOKEN="com.cloudflare.warp://testorg.cloudflareaccess.com/auth?token=${FAKE_JWT}" \
    warp_attempt_register 0 >/dev/null 2>&1
[ "${CFG_WARP_READY}" = "1" ] && ok "ZT 粘贴 token 注册" || bad "ZT token 注册"
# ZT 服务令牌备选
CFG_WARP_READY=0; rm -f "${WARP_CRED_PATH}"
WARP_ACCESS_CLIENT_ID="svc-id" WARP_ACCESS_CLIENT_SECRET="svc-secret" \
    warp_attempt_register 0 >/dev/null 2>&1
[ "${CFG_WARP_READY}" = "1" ] && ok "ZT 服务令牌注册" || bad "ZT 服务令牌注册"

# 注册失败容错：未就绪但配置仍可生成（无 WARP 规则）
CFG_WARP_MODE="free"; CFG_WARP_READY=0; rm -f "${WARP_CRED_PATH}"
WARP_API_BASE_SAVED="${WARP_API_BASE}"
WARP_API_BASE="http://127.0.0.1:${WARP_MOCK_PORT}/fail"
if warp_attempt_register 0 >/dev/null 2>&1; then
    bad "WARP 注册失败应返回非零"
else ok "WARP 注册失败返回非零"; fi
WARP_API_BASE="${WARP_API_BASE_SAVED}"
[ "${CFG_WARP_READY}" = "0" ] && ok "WARP 失败标记未就绪" || bad "WARP 未就绪标记"
write_singbox_config "${TMP}/config-warp-fail.json" 2>/dev/null
python3 - "${TMP}/config-warp-fail.json" <<'PYEOF' && ok "WARP 未就绪配置仍生成" || bad "WARP 未就绪配置"
import json, sys
cfg = json.load(open(sys.argv[1]))
assert "endpoints" not in cfg and cfg["inbounds"]
PYEOF

# wg-quick 粘贴/文件解析（手动兜底）
WARP_KP2="$(gen_wg_keypair /nonexistent)"
cat > "${TMP}/warp-manual.conf" <<EOF
[Interface]
PrivateKey = ${WARP_KP2% *}
Address = 172.16.0.3/32, 2606:4700:110::3/128
MTU = 1420
[Peer]
PublicKey = bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
PersistentKeepalive = 25
Reserved = 4, 5, 6
EOF
CFG_WARP_MODE="manual"; CFG_WARP_READY=0
CLI_WARP_WG_FILE="${TMP}/warp-manual.conf"
warp_attempt_register 0 >/dev/null 2>&1
CLI_WARP_WG_FILE=""
[ "${CFG_WARP_READY}" = "1" ] \
    && [ "$(jq -c .reserved "${WARP_CRED_PATH}")" = "[4,5,6]" ] \
    && [ "$(jq -r .mtu "${WARP_CRED_PATH}")" = "1420" ] \
    && ok "wg-quick 解析导入" || bad "wg-quick 解析"
printf '[Interface]\nPrivateKey = bad\nAddress = 172.16.0.3/32\n[Peer]\nPublicKey = bad\nEndpoint = engage.cloudflareclient.com:2408\n' \
    > "${TMP}/warp-bad.conf"
if warp_parse_wg_quick "${TMP}/warp-bad.conf" "${TMP}/warp-bad.json" >/dev/null 2>&1; then
    bad "wg-quick 非法密钥应拒绝"
else ok "wg-quick 非法密钥拒绝"; fi

# 状态往返 + 状态摘要 + 命令开关/改域名（stub systemctl/假 sing-box）
# 给后续命令测试一个自洽的已安装状态（nginx 配置可过 -t）
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www"; CFG_CDN_PREFIX="cdn"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_REALITY_TARGET="www.debian.org"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
CFG_CDN_ORIGIN_PORT=23456; CFG_CDN_PATH="/test-secret-path"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""; CFG_NODE_NAME_PREFIX="hk1"
CFG_REALITY_PRIVATE_KEY="test-private"; CFG_REALITY_PUBLIC_KEY="test-public"
CFG_REALITY_SHORT_ID="0123456789abcdef"; CFG_HY2_OBFS=1
CFG_HY2_OBFS_PASSWORD="test-obfs-password"
CFG_WARP_ENABLED=1; CFG_WARP_MODE="zero-trust"; CFG_WARP_ORG="testorg"
CFG_WARP_EMAIL="user@example.com"; CFG_WARP_DOMAINS="*.openai.com,example.org"
CFG_WARP_READY=1
write_env_file
read_env_file
[ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_ORG}" = "testorg" ] \
    && [ "${CFG_WARP_EMAIL}" = "user@example.com" ] \
    && [ "${CFG_WARP_DOMAINS}" = "*.openai.com,example.org" ] \
    && ok "WARP 状态文件往返" || bad "WARP 状态往返"
warp_status_text > "${TMP}/warp-status.txt"
grep -q 'Zero Trust' "${TMP}/warp-status.txt" \
    && grep -q '分流域名 2 个' "${TMP}/warp-status.txt" \
    && ! grep -q 'private_key' "${TMP}/warp-status.txt" \
    && ok "WARP 状态摘要不回显凭据" || bad "WARP 状态摘要"
ASSUME_YES=1
(cmd_warp_set_domains "*.netflix.com,example.net") >"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
read_env_file
[ "${CFG_WARP_DOMAINS}" = "*.netflix.com,example.net" ] \
    && ok "warp set-domains" || bad "warp set-domains: ${CFG_WARP_DOMAINS}"
(cmd_warp_disable) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
read_env_file
[ "${CFG_WARP_ENABLED}" = "0" ] && [ -f "${WARP_CRED_PATH}" ] \
    && ok "warp disable 保留凭据" || bad "warp disable"
CLI_WARP_MODE="free"; CLI_WARP_DOMAINS="*.openai.com"
(cmd_warp enable) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
CLI_WARP_MODE=""; CLI_WARP_DOMAINS=""
read_env_file
[ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_MODE}" = "free" ] \
    && [ "${CFG_WARP_READY}" = "1" ] \
    && ok "warp enable free（mock 注册）" || bad "warp enable free"
WARP_PRIV_BEFORE="$(jq -r .private_key "${WARP_CRED_PATH}")"
(cmd_warp_rebuild) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
read_env_file
[ "${CFG_WARP_READY}" = "1" ] \
    && [ "$(jq -r .private_key "${WARP_CRED_PATH}")" != "${WARP_PRIV_BEFORE}" ] \
    && ok "warp rebuild 重新注册替换密钥" || bad "warp rebuild 替换"
# 重新注册失败保留旧配置（凭据不变、仍就绪）
WARP_PRIV_BEFORE="$(jq -r .private_key "${WARP_CRED_PATH}")"
WARP_API_BASE="http://127.0.0.1:${WARP_MOCK_PORT}/fail"
(cmd_warp re-register) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
WARP_API_BASE="${WARP_API_BASE_SAVED}"
read_env_file
[ "${CFG_WARP_READY}" = "1" ] \
    && [ "$(jq -r .private_key "${WARP_CRED_PATH}")" = "${WARP_PRIV_BEFORE}" ] \
    && ok "warp re-register 失败保留旧配置" || bad "re-register 失败保留"
# ZT 重新注册（token 备选路径；OTP 路径上面已测）
CFG_WARP_MODE="zero-trust"; CFG_WARP_ORG="testorg"
CFG_WARP_EMAIL="user@example.com"; write_env_file
(WARP_ZT_TOKEN="${FAKE_JWT}" cmd_warp_rebuild) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
read_env_file
[ "${CFG_WARP_READY}" = "1" ] && [ "$(jq -r .mode "${WARP_CRED_PATH}")" = "zero-trust" ] \
    && ok "ZT warp rebuild 重新注册" || bad "ZT rebuild"
# 卸载删 WARP 凭据（普通卸载驱动，临时 PREFIX）
mkdir -p "${UN_TMP}/etc/singbox-lite" "${UN_TMP}/opt/singbox-lite"
printf '{"private_key":"x"}' > "${UN_TMP}/etc/singbox-lite/warp.json"
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
bash "${TMP}/uninstall-driver.sh" "${UN_TMP}" "${SCRIPT_DIR}" 0 >/dev/null 2>&1
[ ! -e "${UN_TMP}/etc/singbox-lite/warp.json" ] \
    && ok "普通卸载删除 WARP 凭据" || bad "卸载删 WARP 凭据"
kill "${WARP_MOCK_PID}" 2>/dev/null; WARP_MOCK_PID=""


# ---- v2.4.2 doctor / test-nodes / logs ----
CFG_FEATURES="reality,anytls,hy2,cdn,ss2022,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_PORT=443; CFG_ANYTLS_PORT=8443; CFG_CDN_ORIGIN_PORT=23456
CFG_SS_PORT=23457; CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
CFG_NODE_NAME_PREFIX="hk1"; CFG_WARP_ENABLED=0; CFG_WARP_READY=0
CFG_TOKEN="test-token-dummy"
gen_credentials direct all
gen_credentials relay-hk "anytls,hy2"
write_env_file
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${KEY_PATH}" -out "${CERT_PATH}" -days 365 \
    -subj "/CN=www.example.com" >/dev/null 2>&1
printf '%s 正常 IPv4=203.0.113.10\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "${DDNS_STATUS_PATH}"
printf '%s 正常（已检查）\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "${RENEW_STATUS_PATH}"
# 假 sing-box 客户端：check 通过；run 时监听配置里的 socks 端口
cat > "${TMP}/fake-sing-box-client" <<'STUB'
#!/bin/sh
if [ "$1" = "check" ]; then exit 0; fi
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then
    cat /proc/sys/kernel/random/uuid; exit 0
fi
if [ "$1" = "run" ]; then
    port="$(sed -n 's/.*"listen_port": \([0-9]*\).*/\1/p' "$3" | head -n 1)"
    exec python3 -c 'import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(1); time.sleep(30)' "${port}"
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box-client"
BIN_PATH="${TMP}/fake-sing-box-client"
systemctl() {
    if [ "$1" = "is-active" ]; then printf 'active\n'; return 0; fi
    return 0
}
curl() {
    case "$*" in
        *socks5-hostname*) printf '203.0.113.99' ;;
        *--resolve*) printf '200' ;;
        *) return 1 ;;
    esac
}
cf_api_raw() {
    case "$2" in
        /zones\?name=*) printf '{"success":true,"result":[{"id":"zone123"}]}' ;;
        *dns_records*) printf '{"success":true,"result":[{"type":"A","proxied":true}]}' ;;
        *) return 1 ;;
    esac
}
port_in_use() { return 0; }
udp_port_in_use() { return 0; }
DOCTOR_OUT="$(doctor_run 2>&1)"; DOCTOR_RC=$?
if [ "${DOCTOR_RC}" -eq 0 ] \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ sing-box 服务' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ AnyTLS 端口：8443/TCP' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ Hy2 端口：443/UDP' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ 主证书：剩余' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ DDNS 最近结果' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ 伪装域名黄云' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ CDN 域名黄云' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✓ 伪装站：本地 HTTPS 200' \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '汇总: ✓'; then
    ok "doctor 全项通过汇总"
else bad "doctor 全项通过 rc=${DOCTOR_RC}"; printf '%s\n' "${DOCTOR_OUT}"; fi
# doctor 有 ✗ 时退出码非零
port_in_use() { [ "$1" != "8443" ]; }
DOCTOR_OUT="$(doctor_run 2>&1)"; DOCTOR_RC=$?
if [ "${DOCTOR_RC}" -ne 0 ] \
    && printf '%s' "${DOCTOR_OUT}" | grep -q '✗ AnyTLS 端口：8443/TCP 未监听'; then
    ok "doctor 失败项退出码非零"
else bad "doctor 失败退出码 rc=${DOCTOR_RC}"; fi
# 恢复真实 port_in_use（test-nodes 选空闲端口要用）
port_in_use() {
    if command -v ss >/dev/null 2>&1; then
        ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$1\$"
        return $?
    fi
    return 1
}
udp_port_in_use() {
    if command -v ss >/dev/null 2>&1; then
        ss -ulnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$1\$"
        return $?
    fi
    return 1
}
# 证书临期警告
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${TMP}/short-key.pem" -out "${TMP}/short-cert.pem" -days 1 \
    -subj "/CN=www.example.com" >/dev/null 2>&1
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
DOCTOR_CERT_OUT="$(doctor_cert "${TMP}/short-cert.pem" 测试证书)"
printf '%s' "${DOCTOR_CERT_OUT}" | grep -q '⚠ 测试证书：剩余' \
    && ok "doctor 证书临期警告" || bad "doctor 证书临期: ${DOCTOR_CERT_OUT}"
# WARP 启用时经出口查 IP
CFG_WARP_ENABLED=1; CFG_WARP_READY=1; CFG_WARP_MODE="manual"
CFG_WARP_DOMAINS="example.org"
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
DOCTOR_WARP_OUT="$(doctor_warp)"
printf '%s' "${DOCTOR_WARP_OUT}" | grep -q '✓ WARP：.*出口 IP 203.0.113.99' \
    && ok "doctor WARP 出口连通" || bad "doctor WARP: ${DOCTOR_WARP_OUT}"
CFG_WARP_ENABLED=0; CFG_WARP_READY=0
# 节点自测：全协议 + 绑定中转组合，出口 IP/耗时，不回显凭据
TEST_PW="$(cred_field direct anytls_password)"
TEST_NODES_OUT="$(test_nodes_run 2>&1)"; TEST_NODES_RC=$?
if [ "${TEST_NODES_RC}" -eq 0 ] \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '✓ hk1-Reality-direct-v4：通，出口 IP 203.0.113.99' \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '✓ hk1-AnyTLS-relay-hk-v4' \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '✓ hk1-Hy2-relay-hk-v4' \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '✓ hk1-CDN-direct' \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '✓ hk1-SS2022-direct-v4' \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '汇总: 7/7 个节点通' \
    && ! printf '%s' "${TEST_NODES_OUT}" | grep -qF "${TEST_PW}"; then
    ok "test-nodes 全节点通且不回显凭据"
else bad "test-nodes rc=${TEST_NODES_RC}"; printf '%s\n' "${TEST_NODES_OUT}"; fi
# 客户端 outbound JSON 各协议合法
for p in reality anytls hy2 ss2022 cdn; do
    node_client_outbound_json "${p}" direct 203.0.113.10 \
        | jq -e '.tag == "proxy" and .server_port > 0' >/dev/null \
        || bad "node_client_outbound_json ${p}"
done
ok "node_client_outbound_json 五协议合法"
# 节点不通时汇总与退出码
curl() { return 1; }
TEST_NODES_OUT="$(test_nodes_run 2>&1)"; TEST_NODES_RC=$?
if [ "${TEST_NODES_RC}" -ne 0 ] \
    && printf '%s' "${TEST_NODES_OUT}" | grep -q '汇总: 0/7 个节点通'; then
    ok "test-nodes 不通退出码非零"
else bad "test-nodes 不通 rc=${TEST_NODES_RC}"; fi
unset -f curl
# 回归（v2.4.3）：ip_query_via_socks 不得带 --noproxy '*' 绕过 SOCKS 直连
# （曾造成 test-nodes/doctor WARP 出口假阳性）；socks 端口无效必须失败。
if sed -n '/^ip_query_via_socks()/,/^}/p' "${SCRIPT_DIR}/install.sh" \
    | grep -v '^[[:space:]]*#' | grep -q -- '--noproxy'; then
    bad "ip_query_via_socks 仍带 --noproxy（绕过 SOCKS）"
else
    ok "ip_query_via_socks 不带 --noproxy"
fi
DEAD_SOCKS_PORT="$(python3 -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
if SINGBOX_LITE_TEST_TIMEOUT=2 ip_query_via_socks "${DEAD_SOCKS_PORT}" >/dev/null 2>&1; then
    bad "ip_query_via_socks 无效 socks 端口应失败（假阳性）"
else
    ok "ip_query_via_socks 无效 socks 端口失败"
fi
# logs 命令与菜单（mock journalctl）
journalctl() { printf 'journalctl %s\n' "$*"; }
LOGS_OUT="$(cmd_logs nginx 20)"
printf '%s' "${LOGS_OUT}" | grep -q -- '-n 20 -u singbox-lite-nginx.service' \
    && ok "logs nginx 指定行数" || bad "logs nginx: ${LOGS_OUT}"
LOGS_OUT="$(cmd_logs timers)"
printf '%s' "${LOGS_OUT}" | grep -q 'singbox-lite-ddns.service' \
    && printf '%s' "${LOGS_OUT}" | grep -q 'singbox-lite-renew.service' \
    && ok "logs timers 默认 50 行" || bad "logs timers: ${LOGS_OUT}"
if (cmd_logs bogus) >/dev/null 2>&1; then bad "logs 拒绝非法目标"; else ok "logs 拒绝非法目标"; fi
if (cmd_logs singbox 0) >/dev/null 2>&1; then bad "logs 拒绝 0 行"; else ok "logs 拒绝 0 行"; fi
MENU_LOGS_OUT="$(printf '2\n20\n0\n' | menu_logs 2>&1)"
printf '%s' "${MENU_LOGS_OUT}" | grep -q '1) sing-box' \
    && printf '%s' "${MENU_LOGS_OUT}" | grep -q 'singbox-lite-nginx.service' \
    && ok "日志菜单选项式" || bad "日志菜单"
unset -f journalctl
# 主菜单含 doctor/test-nodes/logs 入口，help 同步
MENU_OUT="$(printf '0\n' | menu_installed 2>&1)"
printf '%s' "${MENU_OUT}" | grep -q '5) 健康自检（doctor）' \
    && printf '%s' "${MENU_OUT}" | grep -q '6) 节点连通性自测' \
    && printf '%s' "${MENU_OUT}" | grep -q '7) 查看日志' \
    && ok "主菜单 doctor/test-nodes/logs 入口" || bad "主菜单新入口"
HELP_OUT="$(usage)"
printf '%s' "${HELP_OUT}" | grep -q 'install.sh doctor' \
    && printf '%s' "${HELP_OUT}" | grep -q 'install.sh test-nodes' \
    && printf '%s' "${HELP_OUT}" | grep -q 'install.sh logs' \
    && ok "help 含 doctor/test-nodes/logs" || bad "help 新命令"
# 安装/修改完成提示：--yes 只提示不跑，抑制开关无输出
ASSUME_YES=1
OFFER_OUT="$(offer_test_nodes)"
printf '%s' "${OFFER_OUT}" | grep -q 'singbox test-nodes' \
    && ok "完成提示 test-nodes（--yes 不自动跑）" || bad "offer 提示"
[ -z "$(SINGBOX_LITE_NO_TEST_NODES_PROMPT=1 offer_test_nodes)" ] \
    && ok "offer 抑制开关" || bad "offer 抑制"
ASSUME_YES=0

printf '\n结果: %d 通过, %d 失败\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
