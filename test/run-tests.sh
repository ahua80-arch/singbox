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
# 出站添加前真连测试默认旁路（避免既有添加用例真连假服务器拖慢/
# 误报）；v2.8.7 专项用例显式取消旁路并 mock 出口查询。
export SINGBOX_LITE_NO_OUTBOUND_TEST=1

# 测试 CA：证书复用/doctor 已拒绝自签，夹具证书须 CA 签发
# （issuer != subject，模拟 Let's Encrypt 叶子证书）。
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${TMP}/test-ca-key.pem" -out "${TMP}/test-ca.pem" -days 3650 \
    -subj "/CN=Test CA" >/dev/null 2>&1
make_test_cert() {
    # $1 证书 $2 私钥 $3 天数 $4 CN $5 SAN 逗号列表（可空=CN）
    local cert="$1" key="$2" days="$3" cn="$4" sans="${5:-$4}"
    local csr="${TMP}/test-cert-$$.csr" ext="${TMP}/test-cert-$$.ext"
    local san_ext="" d
    local IFS=','
    for d in ${sans}; do san_ext="${san_ext:+${san_ext},}DNS:${d}"; done
    unset IFS
    printf 'subjectAltName=%s\n' "${san_ext}" > "${ext}"
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "${key}" -out "${csr}" -subj "/CN=${cn}" >/dev/null 2>&1
    openssl x509 -req -in "${csr}" -CA "${TMP}/test-ca.pem" \
        -CAkey "${TMP}/test-ca-key.pem" -CAcreateserial \
        -out "${cert}" -days "${days}" -extfile "${ext}" >/dev/null 2>&1
    rm -f "${csr}" "${ext}"
}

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
CLOUDFLARE_TOKEN=testtoken123
ZONE_NAME=Example.COM
CAMO_PREFIX=www
CDN_PREFIX=cdn
FEATURES=reality,anytls,hy2,cdn,camo
REALITY_DOMAIN=www.debian.org
ANYTLS_PORT=8443
CDN_ORIGIN_PORT=23456
PUBLIC_IPV4=203.0.113.10
PUBLIC_IPV6=2001:db8::10
NODE_NAME_PREFIX=hk1
EOF
SINGBOX_ENV_FILE="${TMP}/.env" load_input
[ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && ok "load_input 伪装域名+AnyTLS自定8443" || bad "load_input 伪装域名+AnyTLS自定8443"
[ "${CFG_CDN_ORIGIN_PORT}" = "23456" ] \
    && ok "load_input CDN 任意回源端口" || bad "load_input CDN 任意回源端口"
[ "${CFG_CDN_PREFERRED_DOMAIN}" = "cf.090227.xyz" ] \
    && ok "CDN 优选域名默认 cf.090227.xyz" || bad "CDN 优选域名默认"
[ "${CFG_HY2_OBFS}" = "1" ] && [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ] \
    && ok "Hy2 混淆默认开且新装默认 gecko" || bad "Hy2 混淆默认 gecko: type=${CFG_HY2_OBFS_TYPE}"
# 分主域名
cat > "${TMP}/sep.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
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
printf 'CLOUDFLARE_TOKEN=testtoken123\n' > "${TMP}/nofeat.env"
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
if (SINGBOX_ENV_FILE="${TMP}/relay.env" load_input) >/dev/null 2>&1; then
    bad "ss2022 无域名应无法继续"
else
    ok "ss2022 无域名无法继续（必须有域名）"
fi
printf 'CLOUDFLARE_TOKEN=testtoken123\nZONE_NAME=example.com\nCAMO_PREFIX=www\nFEATURES=ss2022\n' > "${TMP}/relay.env"
( SINGBOX_ENV_FILE="${TMP}/relay.env" load_input \
    && [ "${CFG_FEATURES}" = "ss2022,camo" ] ) \
    && ok "ss2022 有域名统一带伪装" || bad "ss2022 有域名统一带伪装"
# Reality 与自有域名冲突（大小写/尾点）
cat > "${TMP}/clash.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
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
assert inb["hysteria2-in"]["obfs"]["type"] == "gecko", inb["hysteria2-in"]["obfs"]
assert 128 <= inb["hysteria2-in"]["obfs"]["min_packet_size"] < inb["hysteria2-in"]["obfs"]["max_packet_size"] <= 1452
assert inb["anytls-in"]["padding_scheme"][0] == "stop=8" and len(inb["anytls-in"]["padding_scheme"]) == 9
assert inb["anytls-in"]["listen"] == "::" and inb["anytls-in"]["listen_port"] == 8443, inb["anytls-in"]
assert inb["anytls-in"]["tls"]["server_name"] == "www.example.com"
assert inb["hysteria2-in"]["tls"]["server_name"] == "www.example.com"
assert inb["hysteria2-in"]["masquerade"] == "http://127.0.0.1:18080", inb["hysteria2-in"]
rules = cfg["route"]["rules"]
assert rules[0] == {"auth_user": ["direct"], "action": "resolve"}, rules[0]
assert "10.0.0.0/8" in rules[1]["ip_cidr"] and rules[1]["action"] == "reject"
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
grep -q '@203.0.113.10:443.*#hk1-Reality-v4' <<< "${INFO}" \
    && ok "Reality 节点用 IPv4 地址" || bad "Reality 节点用 IPv4 地址"
grep -q '@\[2001:db8::10\]:8443/?sni=www.example.com.*#hk1-AnyTLS-v6' <<< "${INFO}" \
    && ok "AnyTLS 节点 IPv6+8443+伪装SNI" || bad "AnyTLS 节点 IPv6+8443+伪装SNI"
grep -q 'hysteria2://.*@203.0.113.10:443/?sni=www.example.com' <<< "${INFO}" \
    && ok "Hy2 节点伪装SNI" || bad "Hy2 节点伪装SNI"
grep -q '#hk1-AnyTLS-relay-hk-v4' <<< "${INFO}" \
    && ok "绑定组合节点存在" || bad "绑定组合节点存在"
if grep -q 'Reality-relay-hk' <<< "${INFO}"; then
    bad "未绑定组合不应出现 Reality-relay-hk"
else
    ok "未绑定组合不出现"
fi
grep -q '@cf.090227.xyz:443.*sni=cdn.example.com.*#hk1-CDN' <<< "${INFO}" \
    && ok "CDN 节点优选域名:443" || bad "CDN 节点优选域名:443"
if grep -q 'CDN-relay-hk' <<< "${INFO}"; then
    bad "未绑定 CDN 不应出现 CDN-relay-hk"
else
    ok "未绑定 CDN 不出现"
fi
YAML_INFO="$(print_client_info yaml)"
grep -q 'server: 203.0.113.10' <<< "${YAML_INFO}" \
    && grep -q 'server: cf.090227.xyz' <<< "${YAML_INFO}" \
    && ok "Clash YAML 地址 IP/CDN 优选域名" || bad "Clash YAML 地址"
# 显示分层：links 默认不含 YAML，yaml 不含链接行，outbound 未启用 SS2022 时提示
if grep -q 'proxies:' <<< "${INFO}"; then
    bad "links 模式不应含 YAML proxies:"
else
    ok "links 模式不含 YAML"
fi
grep -q 'singbox show yaml' <<< "${INFO}" \
    && ok "links 模式提示按需显示命令" || bad "links 模式提示按需显示命令"
grep -q 'proxies:' <<< "${YAML_INFO}" \
    && ok "yaml 模式含 proxies:" || bad "yaml 模式含 proxies:"
if grep -qE '^(vless|anytls|hysteria2|ss)://' <<< "${YAML_INFO}"; then
    bad "yaml 模式不应含节点链接行"
else
    ok "yaml 模式不含节点链接"
fi
grep -q '未启用 SS2022' <<< "$(print_client_info outbound)" \
    && ok "未启用SS2022不显示中转 JSON" || bad "未启用SS2022不显示中转 JSON"
ALL_INFO="$(print_client_info all)"
grep -q 'proxies:' <<< "${ALL_INFO}" \
    && grep -q 'vless://' <<< "${ALL_INFO}" \
    && ok "all 模式含链接与 YAML" || bad "all 模式含链接与 YAML"
# v2.6.0 节点链接每条之间空一行（links/all），YAML 不受影响；
# v2.8.2 起组间另有分组标题（空行+标题+空行）
printf '%s' "${INFO}" > "${TMP}/v260-links.txt"
printf '%s' "${YAML_INFO}" > "${TMP}/v260-yaml.txt"
python3 - "${TMP}/v260-links.txt" "${TMP}/v260-yaml.txt" <<'PYEOF' && ok "v2.6.0 节点链接空行分隔且YAML不受影响" || bad "v2.6.0 节点链接空行分隔"
import re, sys
lines = open(sys.argv[1]).read().splitlines()
yaml_text = open(sys.argv[2]).read()
idx = [i for i, l in enumerate(lines)
       if re.match(r'^(vless|anytls|hysteria2|ss)://', l)]
assert len(idx) >= 2, lines
heads = {'IPv4 节点:', 'IPv6 节点:', 'CDN 节点:', 'Tunnel 节点:'}
for a, b in zip(idx, idx[1:]):
    same_group = b == a + 2 and lines[a + 1] == ''
    next_group = (b == a + 4 and lines[a + 1] == ''
                  and lines[a + 2] in heads and lines[a + 3] == '')
    assert same_group or next_group, (a, b, lines[a:b + 1])
assert chr(10) * 2 + '  - name:' not in yaml_text, yaml_text
PYEOF
# v2.8.2 查看节点链接按 IPv4/IPv6/CDN 分组分开（空组不显示标题）
python3 - "${TMP}/v260-links.txt" <<'PYEOF' && ok "v2.8.2 节点链接v4/v6/CDN分组分开" || bad "v2.8.2 节点链接分组"
import re, sys
lines = open(sys.argv[1]).read().splitlines()
def head(name):
    pos = [i for i, l in enumerate(lines) if l == name]
    assert len(pos) == 1, (name, pos, lines)
    return pos[0]
h4, h6, hc = head('IPv4 节点:'), head('IPv6 节点:'), head('CDN 节点:')
assert h4 < h6 < hc, (h4, h6, hc)
assert 'Tunnel 节点:' not in lines
idx = [i for i, l in enumerate(lines)
       if re.match(r'^(vless|anytls|hysteria2|ss)://', l)]
v4 = [i for i in idx if lines[i].endswith('-v4')]
v6 = [i for i in idx if lines[i].endswith('-v6')]
cdn = [i for i in idx if lines[i].endswith('-CDN')]
assert len(v4) == 5 and len(v6) == 5 and len(cdn) == 1, (v4, v6, cdn)
assert all(h4 < i < h6 for i in v4), v4
assert all(h6 < i < hc for i in v6), v6
assert all(i > hc for i in cdn), cdn
assert len(idx) == len(v4) + len(v6) + len(cdn)
PYEOF
V282_V4ONLY="$(CFG_PUBLIC_IPV6=""; print_client_info links)"
if grep -q '^IPv4 节点:' <<< "${V282_V4ONLY}" \
    && ! grep -q '^IPv6 节点:' <<< "${V282_V4ONLY}" \
    && ! grep -q -- '-v6' <<< "${V282_V4ONLY}"; then
    ok "v2.8.2 只有IPv4时不显示IPv6组"
else bad "v2.8.2 只有IPv4分组"; fi
V282_V6ONLY="$(CFG_PUBLIC_IPV4=""; print_client_info links)"
if grep -q '^IPv6 节点:' <<< "${V282_V6ONLY}" \
    && ! grep -q '^IPv4 节点:' <<< "${V282_V6ONLY}" \
    && ! grep -q -- '-v4' <<< "${V282_V6ONLY}"; then
    ok "v2.8.2 只有IPv6时不显示IPv4组"
else bad "v2.8.2 只有IPv6分组"; fi
save_client_info
[ "$(stat -c '%a' "${NODES_PATH}")" = "600" ] \
    && ok "节点结果文件 600" || bad "节点结果文件 600"
grep -q 'proxies:' "${NODES_PATH}" && grep -q 'vless://' "${NODES_PATH}" \
    && ok "nodes.txt 保存全量" || bad "nodes.txt 保存全量"
grep -q '^IPv4 节点:' "${NODES_PATH}" && grep -q '^IPv6 节点:' "${NODES_PATH}" \
    && ok "v2.8.2 nodes.txt 链接同样分组" || bad "v2.8.2 nodes.txt 分组"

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
grep -qE 'Sign In|Log In' "${TMP}/www/index.html" \
    && grep -qE 'Announcements|Notices|Company News' "${TMP}/www/index.html" \
    && grep -q 'lang="en"' "${TMP}/www/index.html" \
    && ok "伪装站内部门户内容" || bad "伪装站内部门户内容"
grep -qE '(it-helpdesk|helpdesk|it-support|servicedesk)@example\.com' "${TMP}/www/index.html" \
    && ok "伪装站页脚邮箱用主域名后缀" || bad "伪装站页脚邮箱用主域名后缀"
grep -q 'noindex' "${TMP}/www/index.html" \
    && ok "伪装站 noindex" || bad "伪装站 noindex"
grep -q '<svg' "${TMP}/www/index.html" \
    && grep -qE 'hero-art-[0-9a-f]{4}' "${TMP}/www/index.html" \
    && grep -q '<svg' "${TMP}/www/404.html" \
    && grep -qE 'sysgrid-[0-9a-f]{4}' "${TMP}/www/systems.html" \
    && ok "伪装站内联 SVG 插画与图标" || bad "伪装站内联 SVG 插画与图标"
if grep -qE 'src="http|href="http|url\(http|@import' \
        "${TMP}/www/index.html" "${TMP}/www/assets/style.css"; then
    bad "伪装站不应引用外部资源"
else
    ok "伪装站无外部资源"
fi
if grep -qE 'fetch\(|XMLHttpRequest|sendBeacon' \
        "${TMP}/www/index.html" "${TMP}/www/assets/app.js"; then
    bad "登录框不应收集/传输凭据"
elif grep -qE 'action="/(auth|signin|login|access|sso|account)-[0-9a-f]{4}"' \
        "${TMP}/www/index.html"; then
    ok "登录框不收集/不传输凭据（随机接口路径+前端拦截）"
else
    bad "登录接口路径应为每台随机路径"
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
grep -q 'Testpeak Systems' "${TMP}/www-id/index.html" \
    && grep -q '<title>[^<]*Testpeak Systems' "${TMP}/www-id/index.html" \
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
    && grep -qE '<div class="num-[0-9a-f]{4}">9</div>' "${TMP}/www-fp/index.html" \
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
    grep -qE '^99\.(8[0-9]|9[0-9])$' <<< "${CFG_CAMO_UPTIME}" || rand_ok=0
    [ "${CFG_CAMO_EMPLOYEES}" -ge 800 ] && [ "${CFG_CAMO_EMPLOYEES}" -le 5000 ] \
        && [ $((CFG_CAMO_EMPLOYEES % 100)) -eq 0 ] || rand_ok=0
    [ "${CFG_CAMO_OFFICES}" -ge 3 ] && [ "${CFG_CAMO_OFFICES}" -le 12 ] || rand_ok=0
    grep -qE '^[0-9]{4}$' <<< "${CFG_CAMO_EXT}" || rand_ok=0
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
[ "$(printf '%s' "${ZONES}" | jq 'length')" = "3" ] \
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
    *"Origin Rules Read"*"无法核实 Edit"*) ok "探针读失败只标缺Read不误标Edit" ;;
    *) bad "探针读失败标注: ${CF_MISSING_PERMISSIONS}" ;;
esac
CFG_TOKEN="token-no-settings"
check "token-no-settings 探针不阻断" cf_probe_zone zone123 1
# v2.7.7: 读 SSL 失败无法无副作用验证，不提示（真设置失败再提示）
case "${CF_OPTIONAL_MISSING}" in
    *"Zone Settings"*) bad "v2.7.7 未核实不应提示: ${CF_OPTIONAL_MISSING}" ;;
    *) ok "v2.7.7 可选权限未核实不提示" ;;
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
origin_refs = [r for r in refs if r.startswith("singbox_lite_cdn_origin_")]
assert len(origin_refs) == 1, refs
assert refs[origin_refs[0]]["action_parameters"]["origin"]["port"] == 23456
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
if (ASSUME_YES=0 cf_check_dns_conflicts zone123 www.example.com <<<"0") >/dev/null 2>&1; then
    bad "CNAME 冲突选取消应失败"
else
    ok "CNAME 冲突提示后取消"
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
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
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
if grep -q 'relay-store-\|-relay-store' <<< "${STORE_INFO}"; then
    bad "零绑定出站不应进节点池"
else
    ok "零绑定出站不进节点池"
fi
grep -q 'relay-store -> 未绑定（仅存储）' <<< "${STORE_INFO}" \
    && ok "节点池标注未绑定（仅存储）" || bad "未绑定标注"
LIST_OUT="$(cmd_list_outbounds)"
grep -q 'relay-store.*未绑定（仅存储）' <<< "${LIST_OUT}" \
    && ok "list-outbounds 标注未绑定" || bad "list-outbounds 未绑定标注"
write_singbox_config "${TMP}/config-store.json"
python3 - "${TMP}/config-store.json" <<'PYEOF' && ok "零绑定不生成入站用户/路由" || bad "零绑定入站用户/路由"
import json, sys
cfg = json.load(open(sys.argv[1]))
assert all(u["name"] != "relay-store" for i in cfg["inbounds"] for u in i.get("users", []))
assert not any(r.get("auth_user") == ["relay-store"] for r in cfg["route"]["rules"])
assert "relay-store" not in [o["tag"] for o in cfg["outbounds"]]  # P2 零绑定不进配置
assert all(any(u["name"] == "direct" for u in i.get("users", [])) for i in cfg["inbounds"])
PYEOF
# 之后绑定才出现节点；解绑全部凭据保留，重新绑定恢复
cmd_set_binding relay-store anytls >/dev/null
STORE_PW="$(cred_field relay-store anytls_password)"
STORE_INFO="$(print_client_info)"
[ -n "${STORE_PW}" ] && grep -q '#hk1-AnyTLS-relay-store-v4' <<< "${STORE_INFO}" \
    && ok "零绑定后绑定出现节点" || bad "绑定后出现节点"
cmd_set_binding relay-store none >/dev/null
[ -z "$(outbound_bindings relay-store)" ] \
    && [ "$(cred_field relay-store anytls_password)" = "${STORE_PW}" ] \
    && ok "set-binding none 清空且凭据保留" || bad "set-binding none"
STORE_INFO="$(print_client_info)"
if grep -q 'AnyTLS-relay-store' <<< "${STORE_INFO}"; then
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

# ---- 删除最后一个协议拒绝 ----
CFG_FEATURES="anytls,camo"
write_env_file
if (cmd_disable anytls) >/dev/null 2>&1; then
    bad "删除最后一个协议应拒绝"
else
    ok "删除最后一个协议拒绝"
fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
write_env_file

# ---- 交互：选协议默认全不选后重选、绑定多选、选 zone ----
CFG_FEATURES=""
printf '\n1 2\n' > "${TMP}/menu-input.txt"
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
grep -q '1) 查看现有节点' <<< "${MENU_OUT}" \
    && grep -q '1) 节点链接' <<< "${MENU_OUT}" \
    && grep -q '2) Clash YAML' <<< "${MENU_OUT}" \
    && grep -q '节点池' <<< "${MENU_OUT}" \
    && ok "已安装菜单第一项查看现有节点" || bad "已安装菜单第一项查看现有节点"

# v2.6.0 菜单首页只一行版本+协议，完整状态选 7 才显示
V260_MENU_HOME="$(printf '0\n' | menu_installed 2>&1)"
V260_MENU_STATUS="$(printf '7\n0\n' | menu_installed 2>&1)"
if grep -q 'singbox-lite .*，协议:' <<< "${V260_MENU_HOME}" \
    && grep -q '7) 查看脚本设置/状态' <<< "${V260_MENU_HOME}" \
    && ! grep -q '已装协议:' <<< "${V260_MENU_HOME}" \
    && ! grep -q '节点名前缀:' <<< "${V260_MENU_HOME}"; then
    ok "v2.6.0 菜单首页只一行不刷状态"
else bad "v2.6.0 菜单首页: ${V260_MENU_HOME}"; fi
grep -q '已装协议:' <<< "${V260_MENU_STATUS}" \
    && grep -q '节点名前缀:' <<< "${V260_MENU_STATUS}" \
    && ok "v2.6.0 菜单7显示完整状态汇总" || bad "v2.6.0 菜单7状态"

# v2.6.1 子菜单提示行间空行 + 增删协议拆开（增加只列未安装并
# 提示已安装，删除只列已安装）
V261_PROTO="$(printf '2\n1\n1\n0\n0\n0\n' | menu_installed 2>&1)"
V261_ADD="$(printf '1\n0\n' | menu_add_remove_protocol 2>&1)"
V261_DEL="$(printf '2\n0\n' | menu_add_remove_protocol 2>&1)"
V261_PREFIX="$(printf '0\n' | menu_set_node_name_prefix 2>&1)"
V261_PROTO="${V261_PROTO}" V261_ADD="${V261_ADD}" V261_DEL="${V261_DEL}" \
V261_PREFIX="${V261_PREFIX}" python3 - <<'PYEOF' && ok "v2.6.1 子菜单空行且增删协议拆开" || bad "v2.6.1 子菜单空行/增删拆分"
import os
proto, add, dele, prefix = (os.environ[k] for k in
    ("V261_PROTO", "V261_ADD", "V261_DEL", "V261_PREFIX"))
assert "协议: reality,anytls,hy2,cdn（含伪装站）\n\n  1) 查看现有节点" in proto
assert "当前协议: reality,anytls,hy2,cdn（含伪装站）\n\n  1) 增加协议" in proto
assert "1) 增加协议\n\n  2) 删除协议" in proto
assert "0) 退出\n\n选择:" in proto
assert "已安装:" in add and "可增加:" in add
assert "可删除（彻底删除、无反悔）:" in dele
assert "改节点名前缀" in prefix and ":\n\n  1)" in prefix
assert "0) 返回\n\n选择:" in prefix
PYEOF
# 增加列表不含已安装、删除列表只含已安装（按当前 CFG_FEATURES 核对；
# 伪装站 camo 不是协议，不进增删列表）
V261_LIST_OK=1
for f in reality anytls hy2 cdn ss2022; do
    if feature_enabled "${f}"; then
        grep -qE "^  [0-9]+\) ${f}（" <<< "${V261_ADD}" && V261_LIST_OK=0
        grep -qE "^  [0-9]+\) ${f}（" <<< "${V261_DEL}" || V261_LIST_OK=0
    else
        grep -qE "^  [0-9]+\) ${f}（" <<< "${V261_ADD}" || V261_LIST_OK=0
        grep -qE "^  [0-9]+\) ${f}（" <<< "${V261_DEL}" && V261_LIST_OK=0
    fi
done
[ "${V261_LIST_OK}" -eq 1 ] \
    && ok "v2.6.1 增加只列未安装/删除只列已安装" \
    || bad "v2.6.1 增删列表: add=${V261_ADD} del=${V261_DEL}"
# v2.6.2 伪装站不进增删列表，协议行只注明含伪装站
if ! grep -qE '^  [0-9]+\) camo（' <<< "${V261_ADD}" \
    && ! grep -qE '^  [0-9]+\) camo（' <<< "${V261_DEL}" \
    && ! grep -q '伪装站 https://' <<< "${V261_DEL}" \
    && grep -q '已安装: reality,anytls,hy2,cdn（含伪装站）' <<< "${V261_ADD}" \
    && [ "$(protocols_display)" = "reality,anytls,hy2,cdn（含伪装站）" ]; then
    ok "v2.6.2 增删列表移除camo且协议行注明含伪装站"
else bad "v2.6.2 camo列表: add=${V261_ADD} del=${V261_DEL} display=$(protocols_display)"; fi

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
if grep -q '443/tcp' <<< "${RULES}" \
    && grep -q '443/udp' <<< "${RULES}" \
    && grep -q '23456/tcp' <<< "${RULES}" \
    && grep -q '80/tcp' <<< "${RULES}"; then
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
printf '{"tag_name":"3.1.9"}' > "${TMP}/acme-release.json"
mkdir -p "${ACME_HOME}"
printf 'VER=3.1.8\n' > "${ACME_HOME}/acme.sh"
OLD_PATH="${PATH}"
export PATH="${STUB_BIN}:${PATH}"
export SINGBOX_LITE_ALLOW_FILE_UPDATE=1
export SINGBOX_LITE_UPDATE_URL="file://${TMP}/new-install.sh"
export SINGBOX_LITE_GITHUB_API="file://${TMP}/release.json"
export SINGBOX_LITE_ACME_GITHUB_API="file://${TMP}/acme-release.json"
[ "$(check_script_latest)" = "9.9.9" ] \
    && ok "check_script_latest 头部解析" || bad "check_script_latest"
[ "$(github_latest_tag singbox)" = "1.99.0" ] \
    && ok "github_latest_tag singbox 解析" || bad "github_latest_tag singbox"
[ "$(github_latest_tag acme)" = "3.1.9" ] && [ "$(acme_current_version)" = "3.1.8" ] \
    && ok "v2.7.8 github_latest_tag acme与当前版本解析" || bad "v2.7.8 acme版本解析"
CFG_FEATURES="reality,camo" CFG_VERSION="1.14.9"
rm -f "${BIN_PATH}"
check_updates >"${TMP}/check.log" 2>&1
[ "${UPD_SCRIPT_STATE}" = "update" ] && [ "${UPD_SINGBOX_STATE}" = "update" ] \
    && [ "${UPD_NGINX_STATE}" = "update" ] && [ "${UPD_ACME_STATE}" = "update" ] \
    && [ "${UPD_SELECTABLE[*]}" = "script singbox nginx acme" ] \
    && ok "v2.7.8 统一检查四项可更新" \
    || bad "统一检查四项: ${UPD_SCRIPT_STATE}/${UPD_SINGBOX_STATE}/${UPD_NGINX_STATE}/${UPD_ACME_STATE} ${UPD_SELECTABLE[*]}"
TABLE_OUT="$(print_update_table)"
grep -q "\[1\] 脚本.*${SCRIPT_VERSION} -> 9.9.9.*可更新" <<< "${TABLE_OUT}" \
    && grep -q '\[3\] nginx.*1.24.0-2ubuntu7 -> 1.26.3-3ubuntu1.*可更新' <<< "${TABLE_OUT}" \
    && grep -q '\[4\] acme.sh.*3.1.8 -> 3.1.9.*可更新' <<< "${TABLE_OUT}" \
    && ok "更新对照表编号与版本" || bad "更新对照表: ${TABLE_OUT}"
# 纯中转机不用 nginx：即使装有/未装都显示不需要跳过且不可选（P2）
CFG_FEATURES="ss2022"
: > "${TMP}/nginx-absent"
check_updates >"${TMP}/check2.log" 2>&1
TABLE2_OUT="$(print_update_table)"
[ "${UPD_NGINX_STATE}" = "not-needed" ] && [ "${UPD_ACME_STATE}" = "not-needed" ] \
    && [ "${UPD_SELECTABLE[*]}" = "script singbox" ] \
    && grep -q 'nginx.*不需要（跳过）' <<< "${TABLE2_OUT}" \
    && grep -q 'acme.sh.*不需要（跳过）' <<< "${TABLE2_OUT}" \
    && ok "纯中转 nginx/acme 不需要跳过" || bad "纯中转 nginx/acme 状态: ${UPD_NGINX_STATE}/${UPD_ACME_STATE}"
rm -f "${TMP}/nginx-absent"

# 自动检查多选只更新 nginx（脚本/sing-box 已最新夹具）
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
CFG_FEATURES="reality,camo" CFG_VERSION="1.14.9"
write_env_file
rm -f "${NGINX_CONF}"
MENU_UPD_OUT="$(printf '1\ny\n' | auto_check_updates 2>&1)"
grep -q '更新完成: nginx 1.26.3-3ubuntu1' <<< "${MENU_UPD_OUT}" \
    && grep -q 'apt-get install -y --only-upgrade nginx libnginx-mod-stream' "${TMP}/apt.log" \
    && ok "自动检查多选更新 nginx" || bad "自动检查多选更新 nginx: ${MENU_UPD_OUT}"
export PATH="${OLD_PATH}"
unset SINGBOX_LITE_ALLOW_FILE_UPDATE SINGBOX_LITE_UPDATE_URL SINGBOX_LITE_GITHUB_API SINGBOX_LITE_ACME_GITHUB_API


# ---- 基础依赖预检（提前到 CF 输入之前）----
# 缺依赖检测：PATH 只剩空目录时应列出 curl/jq/ss 等
mkdir -p "${TMP}/emptybin"
MISSING_OUT="$(PATH="${TMP}/emptybin" missing_basic_tools)"
grep -q '^curl curl$' <<< "${MISSING_OUT}" \
    && grep -q '^jq jq$' <<< "${MISSING_OUT}" \
    && grep -q '^ss(iproute2) iproute2$' <<< "${MISSING_OUT}" \
    && grep -q '^ca-certificates ca-certificates$' <<< "${MISSING_OUT}" \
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
    && grep -q 'apt-get install -y curl jq' <<< "${REFUSE_OUT}" \
    && ok "缺依赖非交互拒绝退出" || bad "缺依赖非交互拒绝: rc=${REFUSE_RC} ${REFUSE_OUT}"
# 交互拒绝（pty 输入 n）：退出不留文件
if command -v script >/dev/null 2>&1; then
    PTY_OUT="$(printf 'n\n' | script -qec "/bin/bash -c 'source \"${SCRIPT_DIR}/install.sh\"; ASSUME_YES=0; PATH=\"${TMP}/emptybin\"; ensure_basic_tools'" /dev/null 2>&1)"
    PTY_RC=$?
    [ "${PTY_RC}" -ne 0 ] \
        && grep -q '已取消，未做任何改动' <<< "${PTY_OUT}" \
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
    && grep -q 'apt 锁被占用' <<< "${APTFAIL_OUT}" \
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
    && ok "旧状态已启用AnyTLS缺端口兼容旧值8443" \
    || bad "旧状态已启用AnyTLS缺端口兼容旧值8443"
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
# anytls 在时不能单独删除 camo
CFG_FEATURES="anytls,camo"
if (ASSUME_YES=1 cmd_disable camo) >/dev/null 2>&1; then
    bad "anytls 在时删除 camo 应拒绝"
else
    ok "anytls 在时删除 camo 拒绝"
fi
# 无 CDN 时分主域名也只有伪装一张证书；有 CDN 分开两张
CFG_FEATURES="anytls,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"
CFG_CAMO_DOMAIN="www.example.org"
[ "$(cert_groups | wc -l)" = "1" ] \
    && grep -q 'www.example.org' <<< "$(cert_groups)" \
    && ok "无CDN时伪装证书一张" || bad "无CDN时伪装证书一张"
CFG_FEATURES="anytls,cdn,camo"; CFG_CDN_DOMAIN="cdn.example.com"
[ "$(cert_groups | wc -l)" = "2" ] \
    && ok "分主域名伪装/CDN两张证书" || bad "分主域名伪装/CDN两张证书"
# 防火墙规则含 AnyTLS 端口
CFG_FEATURES="anytls,hy2,camo"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
grep -qx '8443/tcp' <<< "$(needed_firewall_rules)" \
    && grep -qx '443/udp' <<< "$(needed_firewall_rules)" \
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
    && grep -qx "root:root ${KEY_PATH}" "${CHOWN_LOG}" \
    && [ "$(stat -c %a "${CAMO_KEY_PATH}")" = "600" ] \
    && ok "存量 camo-key 属主修正且 CDN 私钥收回 root" \
    || bad "存量 camo-key 属主修正且 CDN 私钥收回 root"
# 同主域名（无分开证书）时修正主私钥；无 anytls/hy2 时私钥收回 root
: > "${CHOWN_LOG}"
CFG_FEATURES="hy2,camo"; CFG_CAMO_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
ensure_singbox_key_perms
grep -qx "${SERVICE_USER}:${SERVICE_USER} ${KEY_PATH}" "${CHOWN_LOG}" \
    && ok "同主域名修正主私钥属主" || bad "同主域名修正主私钥属主"
: > "${CHOWN_LOG}"
CFG_FEATURES="cdn,camo"
ensure_singbox_key_perms
grep -qx "root:root ${KEY_PATH}" "${CHOWN_LOG}" \
    && [ "$(wc -l < "${CHOWN_LOG}")" -eq 1 ] \
    && ok "无 anytls/hy2 私钥收回 root 不放宽" || bad "无 anytls/hy2 私钥收回 root"
unset -f chown
# 上面用 junk 内容测属主修正，恢复有效证书供后续 nginx -t 用
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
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
make_test_cert "${UN_TMP}/etc/singbox-lite/cert.pem" \
    "${UN_TMP}/etc/singbox-lite/key.pem" 90 www.example.com
printf '{}' > "${UN_TMP}/etc/singbox-lite/config.json"
make_test_cert "${UN_TMP}/root/singbox-lite-cert-backup/cert.pem" \
    "${UN_TMP}/root/singbox-lite-cert-backup/key.pem" 40 www.example.com
UN_CERT_SHA="$(sha256sum "${UN_TMP}/etc/singbox-lite/cert.pem" | awk '{print $1}')"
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
    && [ "$(sha256sum "${UN_TMP}/root/singbox-lite-cert-backup/cert.pem" | awk '{print $1}')" = "${UN_CERT_SHA}" ] \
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



# 证书备份检测复用：CA 签发证书验 SAN/到期解析与复用分支（自签不复用见 P2 回归）
mkdir -p "${CERT_BACKUP_DIR}" "${ETC_DIR}"
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" 90 www.example.com www.example.com,cdn.example.com
make_test_cert "${CERT_BACKUP_DIR}/camo-cert.pem" "${CERT_BACKUP_DIR}/camo-key.pem" 90 intranet.other.com
[ "$(cert_sans "${CERT_BACKUP_DIR}/cert.pem" | tr '\n' ',')" = "www.example.com,cdn.example.com," ] \
    && [ -n "$(cert_enddate "${CERT_BACKUP_DIR}/cert.pem")" ] \
    && ok "备份证书 SAN/到期解析" || bad "备份证书 SAN/到期解析"
HIT="$(find_reusable_backup_cert "www.example.com,cdn.example.com" 2>/dev/null)"
[ "${HIT%%|*}" = "${CERT_BACKUP_DIR}/cert.pem" ] \
    && ok "备份精确SAN命中（双 SAN）" || bad "备份精确SAN命中: ${HIT}"
HIT="$(find_reusable_backup_cert "intranet.other.com" 2>/dev/null)"
[ "${HIT%%|*}" = "${CERT_BACKUP_DIR}/camo-cert.pem" ] \
    && ok "分主域名备份分别匹配" || bad "分主域名备份匹配: ${HIT}"
if find_reusable_backup_cert "nope.example.com" >/dev/null 2>"${TMP}/backup-miss.log"; then
    bad "备份不覆盖应不命中"
elif grep -q "不复用" "${TMP}/backup-miss.log"; then
    ok "备份不覆盖提示不阻断"
else bad "备份不覆盖提示"; fi
# 30 天内到期不复用
make_test_cert "${CERT_BACKUP_DIR}/short-cert.pem" "${CERT_BACKUP_DIR}/short-key.pem" 10 short.example.com
if find_reusable_backup_cert "short.example.com" >/dev/null 2>&1; then
    bad "30 天内到期备份应不复用"
else ok "30 天内到期备份不复用"; fi
rm -f "${CERT_BACKUP_DIR}/short-cert.pem" "${CERT_BACKUP_DIR}/short-key.pem"
# mock acme.sh：--install-cert 记录部署目标、--renew 记录并成功
# （存在 acme-renew-skip 标记时 --renew 返回 2=未到期），--issue 失败
# （复用分支必须注册 acme 续期；选 n 走签发时以失败证明没复用）
mkdir -p "${ACME_HOME}"
cat > "${ACME_HOME}/acme.sh" <<MOCKACME
#!/bin/sh
printf '%s\n' "\$*" >> "${TMP}/acme-mock.log"
case " \$* " in
    *" --issue "*) exit 1 ;;
    *" --renew "*)
        [ -f "${TMP}/acme-renew-skip" ] && exit 2
        exit 0 ;;
    *" --install-cert "*)
        _d=""; _fc=""; _kf=""; _home=""
        while [ \$# -gt 0 ]; do
            case "\$1" in
                -d) _d="\$2"; shift 2 ;;
                --fullchain-file) _fc="\$2"; shift 2 ;;
                --key-file) _kf="\$2"; shift 2 ;;
                --home) _home="\$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        if [ -n "\$_d" ] && [ -n "\$_home" ]; then
            mkdir -p "\$_home/\${_d}_ecc"
            printf "Le_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
                "\$_fc" "\$_kf" >> "\$_home/\${_d}_ecc/\${_d}.conf"
        fi
        exit 0 ;;
esac
exit 0
MOCKACME
chmod +x "${ACME_HOME}/acme.sh"
: > "${TMP}/acme-mock.log"
# 非交互 issue_certs 自动复用备份、跳过签发但注册 acme 续期
CFG_FEATURES="camo,cdn"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
rm -f "${CERT_PATH}" "${KEY_PATH}"
ASSUME_YES=1
issue_certs >"${TMP}/issue-reuse.log" 2>&1
ASSUME_YES=0
if [ -f "${CERT_PATH}" ] && grep -q "自动复用" "${TMP}/issue-reuse.log" \
    && cmp -s "${CERT_PATH}" "${CERT_BACKUP_DIR}/cert.pem" \
    && grep -q -- '--install-cert' "${TMP}/acme-mock.log" \
    && [ -f "${ACME_HOME}/www.example.com_ecc/www.example.com.conf" ]; then
    ok "非交互自动复用证书备份跳过签发并注册 acme"
else bad "非交互自动复用证书备份"; cat "${TMP}/issue-reuse.log"; cat "${TMP}/acme-mock.log"; fi
# 交互选 n：pty 输入 n 后应走签发（mock acme --issue 失败即证明没复用）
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
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
cp "${CERT_PATH}" "${CAMO_CERT_PATH}"; cp "${KEY_PATH}" "${CAMO_KEY_PATH}"



# ---- v2.3.5 实测问题修复 ----
# 节点名前缀规范化：去首尾连字符/空格/下划线，不双连字符，清空可靠
[ "$(normalize_node_name_prefix 'TEST-')" = "TEST" ] \
    && [ "$(normalize_node_name_prefix ' -hk1_ ')" = "hk1" ] \
    && [ -z "$(normalize_node_name_prefix '')" ] \
    && [ -z "$(normalize_node_name_prefix '--')" ] \
    && ok "前缀规范化去首尾连字符/空格" || bad "前缀规范化"
CFG_NODE_NAME_PREFIX="TEST-"
[ "$(node_name Reality direct v4)" = "TEST-Reality-v4" ] \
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
grep -q '已装协议' <<< "${STATUS_OUT}" \
    && ok "singbox status 输出状态摘要" || bad "cmd_status"
HELP_OUT="$(usage)"
if grep -q 'install.sh status' <<< "${HELP_OUT}" \
    && grep -q 'install.sh ddns' <<< "${HELP_OUT}" \
    && grep -q 'install.sh renew-cert' <<< "${HELP_OUT}" \
    && grep -q 'install.sh repair' <<< "${HELP_OUT}"; then
    ok "help 含 status/ddns/renew-cert/repair"
else bad "help 命令补齐"; fi
# update 先查后下：已最新不下载
CFG_VERSION="1.14.9"; UPD_SINGBOX_LATEST=""
rm -f "${TMP}/download-called"
UPDATE_OUT="$(
    github_latest_tag() { printf '1.14.9'; }
    download_singbox() { touch "${TMP}/download-called"; }
    cmd_update_singbox 2>&1
)"
if [ ! -e "${TMP}/download-called" ] \
    && grep -q '已是最新版.*未下载' <<< "${UPDATE_OUT}"; then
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
if grep -q '删除中转出站 relay-rmtest 失败' <<< "${RM_OUT}" \
    && grep -q '服务状态' <<< "${RM_OUT}" \
    && grep -q '已随回滚恢复' <<< "${RM_OUT}" \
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
if grep -q '证书已保留在备份目录' <<< "${UN_OUT}" \
    && grep -q '重装时需重新准备并输入 CF Token' <<< "${UN_OUT}"; then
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
[ "${AUTO_OUT}" = "🇸🇬 SG-ZENIX" ] \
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
[ "${AUTO_OUT}" = "🇯🇵 JP-EXAMPLE" ] \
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
[ "${AUTO_OUT}" = "🇭🇰 HK-AS12345" ] \
    && ok "auto 前缀公司首词不合法回退 ASN" || bad "auto 前缀回退 ASN: ${AUTO_OUT}"
AUTO_OUT="$(
    curl() { return 1; }
    hostname() { printf 'my-vps-01\n'; }
    auto_node_name_prefix 2>/dev/null
)"
[ "${AUTO_OUT}" = "my-vps-01" ] \
    && ok "auto 前缀查询失败回退主机名" || bad "auto 前缀回退主机名: ${AUTO_OUT}"
CFG_NODE_NAME_PREFIX="${AUTO_OUT}"
[ "$(node_name AnyTLS direct v4)" = "my-vps-01-AnyTLS-v4" ] \
    && ok "node_name 带自动前缀" || bad "node_name 自动前缀"
# load_input：CLI 自定义覆盖 / none 无前缀 / 未给标记待自动生成
printf 'CLOUDFLARE_TOKEN=testtoken123\nZONE_NAME=example.com\nCAMO_PREFIX=www\nFEATURES=ss2022\n' > "${TMP}/prefix.env"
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
  printf 'CLOUDFLARE_TOKEN=testtoken123\nZONE_NAME=example.com\nCAMO_PREFIX=www\nFEATURES=ss2022\nNODE_NAME_PREFIX=none\n' > "${TMP}/prefix2.env"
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
[ "${CFG_NODE_NAME_PREFIX}" = "🇸🇬 SG-ZENIX" ] \
    && ok "set-node-name-prefix auto 重新探测带国旗" || bad "set auto: ${CFG_NODE_NAME_PREFIX}"
unset -f curl
cmd_set_node_name_prefix none >/dev/null 2>&1
[ -z "${CFG_NODE_NAME_PREFIX}" ] \
    && ok "set-node-name-prefix none 清空" || bad "set none 清空"
# status 显示当前前缀
CFG_NODE_NAME_PREFIX="SG-ZENIX"
STATUS_OUT="$(status_summary 2>/dev/null)"
grep -q '节点名前缀: SG-ZENIX' <<< "${STATUS_OUT}" \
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
grep -q '1) 自动生成（SG-ZENIX）' <<< "${PTY_OUT}" \
    && grep -q 'RESULT:SG-ZENIX' <<< "${PTY_OUT}" \
    && ok "安装前缀回车默认自动生成" || bad "安装前缀默认: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '2\nHK-01')"
grep -q 'RESULT:HK-01' <<< "${PTY_OUT}" \
    && ok "安装前缀选 2 自定义" || bad "安装前缀自定义: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '3')"
grep -q 'RESULT:$' <<< "${PTY_OUT//$'\r'/}" \
    && ok "安装前缀选 3 无前缀" || bad "安装前缀无前缀: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty install '9\n1')"
grep -q '输入不合法' <<< "${PTY_OUT}" \
    && grep -q 'RESULT:SG-ZENIX' <<< "${PTY_OUT}" \
    && ok "安装前缀非法重选" || bad "安装前缀非法: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '1')"
grep -q '改节点名前缀（当前 OLD）' <<< "${PTY_OUT}" \
    && grep -q 'SET:auto' <<< "${PTY_OUT}" \
    && ok "修改菜单前缀选 1 自动生成" || bad "菜单前缀自动: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '2\nJP-02')"
grep -q 'SET:JP-02' <<< "${PTY_OUT}" \
    && ok "修改菜单前缀选 2 自定义" || bad "菜单前缀自定义: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '3')"
grep -q 'SET:none' <<< "${PTY_OUT}" \
    && ok "修改菜单前缀选 3 无前缀" || bad "菜单前缀无前缀: ${PTY_OUT}"
PTY_OUT="$(run_prefix_pty menu '9\n0')"
grep -q '输入不合法' <<< "${PTY_OUT}" \
    && ! grep -q 'SET:' <<< "${PTY_OUT}" \
    && grep -q 'DONE' <<< "${PTY_OUT}" \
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
    && grep -q '伪装域名名字（回车=harborlight' \
        "${TMP}/camo-prompt.log" \
    && ok "交互伪装前缀回车默认公司首词" || bad "交互默认前缀: ${CFG_CAMO_PREFIX}"
# v2.6.3 默认值提示统一体现回车采用值
if grep -q '新前缀（只输前缀，回车=%s，0 返回）' "${SCRIPT_DIR}/install.sh" \
    && grep -q '名称前缀（只输前缀，回车=%s' "${SCRIPT_DIR}/install.sh" \
    && grep -q "printf '%s（回车=%s，0 返回）" "${SCRIPT_DIR}/install.sh" \
    && grep -q '选择（回车=1）' "${SCRIPT_DIR}/install.sh" \
    && grep -qF '选择（回车=${#reset_opts[@]}）' "${SCRIPT_DIR}/install.sh" \
    && grep -q '出站名（回车=%s' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.6.3 默认值输入提示体现回车采用"
else bad "v2.6.3 默认值提示"; fi
# v2.6.3 CDN 前缀回车随机、冲突重生成、自输覆盖
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_REALITY_TARGET="www.microsoft.com"
V263_RAND="$(random_cdn_prefix example.com)"
V263_CDN_IN="$(prompt_cdn_prefix example.com <<<"" 2>"${TMP}/cdn-prompt.log")"
if grep -Eq '^cdn[0-9a-f]{8}$' <<< "${V263_RAND}" \
    && [ "${V263_RAND}.example.com" != "${CFG_CAMO_DOMAIN}" ] \
    && grep -Eq '^cdn[0-9a-f]{8}$' <<< "${V263_CDN_IN}" \
    && grep -q '回车=随机 cdn' "${TMP}/cdn-prompt.log" \
    && [ "$(prompt_cdn_prefix example.com <<<"mycdn" 2>/dev/null)" = "mycdn" ]; then
    ok "v2.6.3 CDN前缀回车随机且提示体现"
else bad "v2.6.3 CDN随机前缀: rand=${V263_RAND} in=${V263_CDN_IN} log=$(cat "${TMP}/cdn-prompt.log")"; fi
# v2.6.3 已删协议残留绑定清理 + direct 显示无残留 + 出站列表非编号
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
mkdir -p "${CREDENTIALS_DIR}"
printf '{"uuid":"u","bindings":"all"}\n' > "${CREDENTIALS_DIR}/direct.json"
printf '{"uuid":"u","bindings":"all"}\n' > "${CREDENTIALS_DIR}/relay-stale.json"
printf '{"uuid":"u","bindings":"anytls,ss2022"}\n' > "${CREDENTIALS_DIR}/relay-stale2.json"
prune_stale_bindings
if [ "$(bindings_display direct)" = "reality,anytls,hy2,cdn" ] \
    && [ "$(cred_field relay-stale bindings)" = "reality,anytls,hy2,cdn" ] \
    && [ "$(cred_field relay-stale2 bindings)" = "anytls" ] \
    && grep -q 'prompt_outbound_select' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '中转出站编号' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.6.3 残留绑定清理且出站列表非菜单编号"
else bad "v2.6.3 残留绑定: direct=$(bindings_display direct) stale=$(cred_field relay-stale bindings) stale2=$(cred_field relay-stale2 bindings)"; fi
rm -f "${CREDENTIALS_DIR}/relay-stale.json" "${CREDENTIALS_DIR}/relay-stale2.json"
# v2.7.0 安装顺序：先输API→统一伪装→选协议→选CDN才建CDN域名
if grep -q '本脚本必须有域名（Cloudflare 托管）：先输入 Cloudflare API' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'collect_camo_domain auto || return 1' "${SCRIPT_DIR}/install.sh" \
    && grep -q '选了 CDN 才建 CDN 域名+证书' "${SCRIPT_DIR}/install.sh" \
    && grep -q '伪装域名同时用作 AnyTLS/Hy2 的 TLS' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '只选 reality/ss2022 不问 API' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.0 安装先API统一伪装选CDN才建CDN域名"
else bad "v2.7.0 安装域名流程"; fi
prompt_camo_prefix example.com <<<"portal" 2>/dev/null
[ "${CFG_CAMO_PREFIX}" = "portal" ] \
    && [ "${CFG_CAMO_COMPANY}" = "Harborlight Technologies" ] \
    && ok "交互伪装前缀自定义不影响公司名" || bad "交互自定义前缀: ${CFG_CAMO_PREFIX}"
prompt_camo_prefix example.com <<EOF 2>/dev/null
bad_prefix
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
# mock WARP 免费版注册接口（Zero Trust 已于 v2.6.0 取消）
WARP_MOCK_PORT=$((20000 + RANDOM % 20000))
: > "${TMP}/warp-requests.log"
cat > "${TMP}/mock_warp.py" <<'PYEOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port, log_path = int(sys.argv[1]), sys.argv[2]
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
        self.send_html("ok")
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.record(body)
        if self.path.endswith("/fail/reg"):
            return self.send_html('{"errors":[{"code":1,"message":"boom"}]}', 500)
        if self.path.endswith("/reg"):
            if self.headers.get("CF-Client-Version") == "a-6.38.9-5641":
                return self.send_html('{"errors":[{"code":429,"message":"client version outdated"}]}', 429)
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
CLI_WARP_MODE=""; CLI_WARP_DOMAINS=""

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
# WG 密钥（openssl 兜底）与 reserved 解码
WARP_KP="$(gen_wg_keypair /nonexistent)"
[ "${#WARP_KP}" -eq 89 ] && ok "WG 密钥 openssl 生成" || bad "WG 密钥生成: ${WARP_KP}"
[ "$(warp_reserved_from_client_id AQID)" = "[1,2,3]" ] \
    && ok "client_id 解码 reserved" || bad "reserved 解码"
[ "$(warp_reserved_from_client_id '')" = "[]" ] \
    && ok "client_id 缺失 reserved 空" || bad "reserved 空"

# load_input WARP 非交互输入
cat > "${TMP}/warp.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=ss2022
WARP_MODE=free
WARP_DOMAINS=*.openai.com,example.org
EOF
( SINGBOX_ENV_FILE="${TMP}/warp.env" load_input >/dev/null \
    && [ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_MODE}" = "free" ] \
    && [ "${CFG_WARP_DOMAINS}" = "*.openai.com,example.org" ] ) \
    && ok "load_input WARP 免费版" || bad "load_input WARP"
printf 'FEATURES=ss2022\nWARP_MODE=zero-trust\nWARP_DOMAINS=example.org\n' \
    > "${TMP}/warp-zt.env"
V260_ZT_OUT="$( (SINGBOX_ENV_FILE="${TMP}/warp-zt.env" load_input) 2>&1 )"; V260_ZT_RC=$?
if [ "${V260_ZT_RC}" -ne 0 ] \
    && grep -q '该模式已在 v2.6.0 取消' <<< "${V260_ZT_OUT}" \
    && grep -q '改用 free' <<< "${V260_ZT_OUT}"; then
    ok "v2.6.0 load_input ZT模式明确拒绝并提示改free"
else bad "v2.6.0 load_input ZT: rc=${V260_ZT_RC} ${V260_ZT_OUT}"; fi

# 免费版 mock 注册：请求头/body + 凭据落盘 600
CFG_WARP_ENABLED=1; CFG_WARP_MODE="free"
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
i_resolve = idx(lambda r: r.get("action") == "resolve")
assert rules[i_resolve]["auth_user"] == ["direct"]
i_priv = idx(lambda r: r.get("action") == "reject" and "ip_cidr" in r)
assert i_resolve < i_priv, rules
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

# 存量 Zero Trust 状态：未迁移不生效、提示 rebuild 改免费版
CFG_WARP_ENABLED=1; CFG_WARP_MODE="zero-trust"; CFG_WARP_READY=1
CFG_WARP_DOMAINS="*.openai.com,example.org"
rm -f "${WARP_CRED_PATH}"
if warp_active; then bad "v2.6.0 存量ZT不应active"
elif grep -q 'Zero Trust 模式已在 v2.6.0 取消' <<< "$(warp_ready_problem)" \
    && grep -q 'warp rebuild 改免费临时账号' <<< "$(warp_ready_problem)"; then
    ok "v2.6.0 存量ZT未迁移不生效且提示迁移"
else bad "v2.6.0 存量ZT提示: $(warp_ready_problem)"; fi
if warp_attempt_register 0 >/dev/null 2>&1; then
    bad "v2.6.0 ZT模式注册应失败"
else
    [ "${CFG_WARP_READY}" = "0" ] \
        && ok "v2.6.0 ZT模式不再注册" || bad "v2.6.0 ZT注册READY标记"
fi
warp_status_text > "${TMP}/warp-zt-status.txt"
grep -q 'Zero Trust（已取消）' "${TMP}/warp-zt-status.txt" \
    && grep -q '存量状态未迁移' "${TMP}/warp-zt-status.txt" \
    && ok "v2.6.0 存量ZT状态摘要提示迁移" || bad "v2.6.0 ZT状态摘要"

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

# v2.6.0 手动 wg-quick 已取消：存量 manual 状态未迁移不生效、
# 提示 rebuild 改免费版；状态行不显示端点/组织/邮箱
CFG_WARP_ENABLED=1; CFG_WARP_MODE="manual"; CFG_WARP_READY=1
CFG_WARP_DOMAINS="example.org"
if warp_active; then bad "v2.6.0 存量manual不应active"
elif grep -q '手动 wg-quick 模式已在 v2.6.0 取消' <<< "$(warp_ready_problem)" \
    && grep -q 'warp rebuild 改免费临时账号' <<< "$(warp_ready_problem)"; then
    ok "v2.6.0 存量manual未迁移不生效且提示迁移"
else bad "v2.6.0 存量manual提示: $(warp_ready_problem)"; fi
warp_status_text > "${TMP}/warp-manual-status.txt"
if grep -q '手动 wg-quick（已取消）' "${TMP}/warp-manual-status.txt" \
    && ! grep -q 'WARP 端点' "${TMP}/warp-manual-status.txt" \
    && ! grep -q 'engage.cloudflareclient.com' "${TMP}/warp-manual-status.txt"; then
    ok "v2.6.0 WARP状态行无端点行"
else bad "v2.6.0 WARP状态行: $(cat "${TMP}/warp-manual-status.txt")"; fi
if grep -qE 'warp_parse_wg_quick|warp_import_wg_quick|prompt_warp_wg_quick|--wg-file' "${SCRIPT_DIR}/install.sh"; then
    bad "v2.6.0 仍有wg-quick导入代码"
else
    ok "v2.6.0 wg-quick导入代码已删"
fi

# 免费注册一份凭据供后续状态/命令测试
CFG_WARP_ENABLED=1; CFG_WARP_MODE="free"; CFG_WARP_READY=0
CFG_WARP_DOMAINS="*.openai.com,example.org"
warp_attempt_register >/dev/null 2>&1
[ "${CFG_WARP_READY}" = "1" ] && [ -f "${WARP_CRED_PATH}" ] \
    && ok "v2.6.0 免费临时账号注册凭据" || bad "v2.6.0 免费注册凭据"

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
CFG_WARP_ENABLED=1; CFG_WARP_MODE="free"
CFG_WARP_DOMAINS="*.openai.com,example.org"
CFG_WARP_READY=1
write_env_file
read_env_file
[ "${CFG_WARP_ENABLED}" = "1" ] && [ "${CFG_WARP_MODE}" = "free" ] \
    && [ "${CFG_WARP_DOMAINS}" = "*.openai.com,example.org" ] \
    && ! grep -q '^WARP_ORG=' "${ENV_PATH}" \
    && ! grep -q '^WARP_EMAIL=' "${ENV_PATH}" \
    && ok "WARP 状态文件往返（无ZT字段）" || bad "WARP 状态往返"
warp_status_text > "${TMP}/warp-status.txt"
grep -q '免费版' "${TMP}/warp-status.txt" \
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
    && ok "warp disable 保留凭据" || bad "warp disable: enabled=${CFG_WARP_ENABLED} cred=$(ls -l "${WARP_CRED_PATH}" 2>&1) log=$(cat "${TMP}/warp-cmd.log")"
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
# 存量 ZT 状态迁移：rebuild 改免费临时账号重新注册（域名保留）
CFG_WARP_MODE="zero-trust"; CFG_WARP_READY=1; write_env_file
read_env_file
[ "${CFG_WARP_MODE}" = "zero-trust" ] \
    && ok "v2.6.0 存量ZT状态读入保留待迁移" || bad "v2.6.0 ZT状态读入"
if (cmd_warp_set_domains "*.example.net") >"${TMP}/warp-zt-set.log" 2>&1; then
    bad "v2.6.0 存量ZT改域名应先迁移"
elif grep -q '先运行 singbox warp rebuild' "${TMP}/warp-zt-set.log"; then
    ok "v2.6.0 存量ZT改域名提示先迁移"
else bad "v2.6.0 ZT改域名提示: $(cat "${TMP}/warp-zt-set.log")"; fi
(cmd_warp_rebuild) >>"${TMP}/warp-cmd.log" 2>&1 || cat "${TMP}/warp-cmd.log"
read_env_file
[ "${CFG_WARP_READY}" = "1" ] && [ "${CFG_WARP_MODE}" = "free" ] \
    && [ "$(jq -r .mode "${WARP_CRED_PATH}")" = "free" ] \
    && [ "${CFG_WARP_DOMAINS}" = "*.openai.com" ] \
    && ok "v2.6.0 存量ZT rebuild迁移免费版" || bad "v2.6.0 ZT rebuild迁移"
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
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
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
    && grep -q '✓ sing-box 服务' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ AnyTLS 端口：8443/TCP' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ Hy2 端口：443/UDP' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ 主证书：剩余' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ DDNS 最近结果' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ 伪装域名黄云' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ CDN 域名黄云' <<< "${DOCTOR_OUT}" \
    && grep -q '✓ 伪装站：本地 HTTPS 200' <<< "${DOCTOR_OUT}" \
    && grep -q '汇总: ✓' <<< "${DOCTOR_OUT}"; then
    ok "doctor 全项通过汇总"
else bad "doctor 全项通过 rc=${DOCTOR_RC}"; printf '%s\n' "${DOCTOR_OUT}"; fi
# doctor 有 ✗ 时退出码非零
port_in_use() { [ "$1" != "8443" ]; }
DOCTOR_OUT="$(doctor_run 2>&1)"; DOCTOR_RC=$?
if [ "${DOCTOR_RC}" -ne 0 ] \
    && grep -q '✗ AnyTLS 端口：8443/TCP 未监听' <<< "${DOCTOR_OUT}"; then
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
make_test_cert "${TMP}/short-cert.pem" "${TMP}/short-key.pem" 1 www.example.com
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
DOCTOR_CERT_OUT="$(doctor_cert "${TMP}/short-cert.pem" 测试证书 www.example.com)"
grep -q '⚠ 测试证书：剩余' <<< "${DOCTOR_CERT_OUT}" \
    && ok "doctor 证书临期警告" || bad "doctor 证书临期: ${DOCTOR_CERT_OUT}"
# WARP 启用时经出口查 IP
CFG_WARP_ENABLED=1; CFG_WARP_READY=1; CFG_WARP_MODE="$(jq -r .mode "${WARP_CRED_PATH}")"
CFG_WARP_DOMAINS="example.org"
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
DOCTOR_WARP_OUT="$(doctor_warp)"
grep -q '✓ WARP：.*出口 IP 203.0.113.99' <<< "${DOCTOR_WARP_OUT}" \
    && ok "doctor WARP 出口连通" || bad "doctor WARP: ${DOCTOR_WARP_OUT}"
CFG_WARP_ENABLED=0; CFG_WARP_READY=0
# 节点自测：全协议 + 绑定中转组合，出口 IP/耗时，不回显凭据
TEST_PW="$(cred_field direct anytls_password)"
TEST_NODES_OUT="$(test_nodes_run 2>&1)"; TEST_NODES_RC=$?
if [ "${TEST_NODES_RC}" -eq 0 ] \
    && grep -q '✓ hk1-Reality-v4：通，出口 IP 203.0.113.99' <<< "${TEST_NODES_OUT}" \
    && grep -q '✓ hk1-AnyTLS-relay-hk-v4' <<< "${TEST_NODES_OUT}" \
    && grep -q '✓ hk1-Hy2-relay-hk-v4' <<< "${TEST_NODES_OUT}" \
    && grep -q '✓ hk1-CDN' <<< "${TEST_NODES_OUT}" \
    && grep -q '✓ hk1-SS2022-v4' <<< "${TEST_NODES_OUT}" \
    && grep -q '汇总: 7/7 个节点通' <<< "${TEST_NODES_OUT}" \
    && ! grep -qF "${TEST_PW}" <<< "${TEST_NODES_OUT}"; then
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
    && grep -q '汇总: 0/7 个节点通' <<< "${TEST_NODES_OUT}"; then
    ok "test-nodes 不通退出码非零"
else bad "test-nodes 不通 rc=${TEST_NODES_RC}"; fi
unset -f curl
# 回归（v2.4.3）：ip_query_via_socks 不得带 --noproxy '*' 绕过 SOCKS 直连
# （曾造成 test-nodes/doctor WARP 出口假阳性）；socks 端口无效必须失败。
if grep -q -- '--noproxy' <<< "$(sed -n '/^ip_query_via_socks()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -v '^[[:space:]]*#')"; then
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
mkdir -p "$(dirname "${ENV_PATH}")" "$(dirname "${BIN_PATH}")" "${UNIT_DIR}"
[ -f "${ENV_PATH}" ] || : > "${ENV_PATH}"
[ -x "${BIN_PATH}" ] || { printf '#!/bin/sh\nexit 0\n' > "${BIN_PATH}"; chmod +x "${BIN_PATH}"; }
[ -f "${UNIT_DIR}/singbox-lite.service" ] || : > "${UNIT_DIR}/singbox-lite.service"
journalctl() { printf 'journalctl %s\n' "$*"; }
LOGS_OUT="$(cmd_logs nginx 20)"
grep -q -- '-n 20 -u singbox-lite-nginx.service' <<< "${LOGS_OUT}" \
    && ok "logs nginx 指定行数" || bad "logs nginx: ${LOGS_OUT}"
LOGS_OUT="$(cmd_logs timers)"
grep -q 'singbox-lite-ddns.service' <<< "${LOGS_OUT}" \
    && grep -q 'singbox-lite-renew.service' <<< "${LOGS_OUT}" \
    && ok "logs timers 默认 50 行" || bad "logs timers: ${LOGS_OUT}"
if (cmd_logs bogus) >/dev/null 2>&1; then bad "logs 拒绝非法目标"; else ok "logs 拒绝非法目标"; fi
if (cmd_logs singbox 0) >/dev/null 2>&1; then bad "logs 拒绝 0 行"; else ok "logs 拒绝 0 行"; fi
MENU_LOGS_OUT="$(printf '2\n20\n0\n' | menu_logs 2>&1)"
grep -q '1) sing-box' <<< "${MENU_LOGS_OUT}" \
    && grep -q 'singbox-lite-nginx.service' <<< "${MENU_LOGS_OUT}" \
    && ok "日志菜单选项式" || bad "日志菜单: ${MENU_LOGS_OUT}"
unset -f journalctl
# 主菜单含 doctor/test-nodes/logs 入口，help 同步
MENU_OUT="$(printf '0\n' | menu_installed 2>&1)"
grep -q '4) 健康自检（doctor）' <<< "${MENU_OUT}" \
    && grep -q '5) 节点连通性自测' <<< "${MENU_OUT}" \
    && grep -q '6) 查看日志' <<< "${MENU_OUT}" \
    && ! grep -q '2) 更新' <<< "${MENU_OUT}" \
    && ok "主菜单 doctor/test-nodes/logs 入口" || bad "主菜单新入口"
HELP_OUT="$(usage)"
# 字符串匹配不用 grep -q：大文本 pipefail 下 grep 早退 SIGPIPE 会误报
case "${HELP_OUT}" in *'install.sh doctor'*) HELP_OK=1 ;; *) HELP_OK=0 ;; esac
case "${HELP_OUT}" in *'install.sh test-nodes'*) ;; *) HELP_OK=0 ;; esac
case "${HELP_OUT}" in *'install.sh logs'*) ;; *) HELP_OK=0 ;; esac
[ "${HELP_OK}" -eq 1 ] \
    && ok "help 含 doctor/test-nodes/logs" || bad "help 新命令"
# 安装/修改完成提示：--yes 只提示不跑，抑制开关无输出
ASSUME_YES=1
OFFER_OUT="$(offer_test_nodes)"
grep -q 'singbox test-nodes' <<< "${OFFER_OUT}" \
    && ok "完成提示 test-nodes（--yes 不自动跑）" || bad "offer 提示"
[ -z "$(SINGBOX_LITE_NO_TEST_NODES_PROMPT=1 offer_test_nodes)" ] \
    && ok "offer 抑制开关" || bad "offer 抑制"
ASSUME_YES=0


# ---- P0 审查修复回归 ----
# 1) README 参数核对：README 里的 --xxx 必须都在解析器允许列表里
#    （--only-upgrade 是 apt 的参数、--help/--version 是通用命令，白名单放行）
README_OPTS="$(grep -oE -- '--[a-z][a-z0-9-]*' "${SCRIPT_DIR}/README.md" | sort -u)"
PARSER_OPTS="$(sed -n '/^cli_validate_opts()/,/^}/p' "${SCRIPT_DIR}/install.sh" \
    | grep -oE -- '--[a-z][a-z0-9-]*' | sort -u)"
README_BAD_OPTS=""
for opt in ${README_OPTS}; do
    case "${opt}" in --only-upgrade|--help|--version|--token-file) continue ;; esac
    grep -qx -- "${opt}" <<< "${PARSER_OPTS}" \
        || README_BAD_OPTS="${README_BAD_OPTS} ${opt}"
done
if [ -z "${README_BAD_OPTS}" ] \
    && ! grep -q 'CF_TOKEN' "${SCRIPT_DIR}/README.md" \
    && ! grep -q '非交互' "${SCRIPT_DIR}/README.md"; then
    ok "README 参数与解析器对齐且不写非交互"
else bad "README 参数不对齐:${README_BAD_OPTS}"; fi

# 2) 分主域名禁用 CDN 后伪装证书不切错
CFG_FEATURES="anytls,hy2,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"; CFG_SEPARATE_CAMO_ZONE=1
CFG_CAMO_DOMAIN="www.example.org"; CFG_CDN_DOMAIN="cdn.example.com"
if separate_camo_cert \
    && [ "$(camo_cert_path)" = "${CAMO_CERT_PATH}" ] \
    && [ "$(camo_key_path)" = "${CAMO_KEY_PATH}" ] \
    && [ "$(cert_groups | wc -l)" = "1" ] \
    && grep -q "^camo|www.example.org|${CAMO_CERT_PATH}|" <<< "$(cert_groups)"; then
    ok "分主域名禁用CDN伪装证书仍独立"
else bad "分主域名禁用CDN伪装证书: $(cert_groups)"; fi
write_nginx_config "${TMP}/nginx-sep-nocdn.conf"
if grep -q 'ssl_certificate .*camo-cert.pem' "${TMP}/nginx-sep-nocdn.conf" \
    && ! grep -q 'server_name cdn.example.com' "${TMP}/nginx-sep-nocdn.conf"; then
    ok "禁用CDN后 nginx 伪装站用伪装证书"
else bad "禁用CDN后 nginx 证书"; fi
gen_credentials direct all
write_singbox_config "${TMP}/config-sep-nocdn.json"
python3 - "${TMP}/config-sep-nocdn.json" "${CAMO_CERT_PATH}" <<'PY' && ok "禁用CDN后 AnyTLS/Hy2 用伪装证书" || bad "禁用CDN后 AnyTLS/Hy2 证书"
import json, sys
cfg = json.load(open(sys.argv[1]))
inb = {i["tag"]: i for i in cfg["inbounds"]}
assert inb["anytls-in"]["tls"]["certificate_path"] == sys.argv[2], inb["anytls-in"]
assert inb["hysteria2-in"]["tls"]["certificate_path"] == sys.argv[2], inb["hysteria2-in"]
PY
CFG_FEATURES="anytls,hy2,cdn,camo"
[ "$(cert_groups | wc -l)" = "2" ] \
    && ok "分主域名启用CDN两组证书" || bad "分主域名启用CDN两组证书"
CFG_CAMO_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
if separate_camo_cert; then
    bad "同主域名不应分开伪装证书"
else ok "同主域名不分开伪装证书"; fi

# 3) 复用证书注册 acme 续期 + reloadcmd 含私钥 chown + 续期逐组核对
CFG_FEATURES="anytls,camo,cdn"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
rm -rf "${ACME_HOME}/www.example.com_ecc"
: > "${TMP}/acme-mock.log"
ASSUME_YES=1
issue_certs >"${TMP}/issue-reuse-existing.log" 2>&1
ASSUME_YES=0
ACME_CONF="${ACME_HOME}/www.example.com_ecc/www.example.com.conf"
NEXT_RENEW="$(sed -n "s/^Le_NextRenewTime='\\([0-9]*\\)'/\\1/p" "${ACME_CONF}" 2>/dev/null)"
if [ -f "${ACME_CONF}" ] \
    && grep -q "^Le_Webroot='dns_cf'" "${ACME_CONF}" \
    && grep -q "^Le_Alt='cdn.example.com'" "${ACME_CONF}" \
    && [ -n "${NEXT_RENEW}" ] && [ "${NEXT_RENEW}" -gt "$(date +%s)" ] \
    && grep -q -- '--install-cert' "${TMP}/acme-mock.log" \
    && grep -q "chown ${SERVICE_USER}:${SERVICE_USER} ${KEY_PATH}" "${TMP}/acme-mock.log"; then
    ok "复用现有证书注册 acme 且 reloadcmd 含私钥 chown"
else bad "复用证书注册 acme"; cat "${TMP}/issue-reuse-existing.log"; cat "${TMP}/acme-mock.log"; fi
# 续期：已注册时逐组显式 --renew（不用 --cron）+ 核对通过
CFG_TOKEN="test-token"; write_env_file
: > "${TMP}/acme-mock.log"
if (cmd_renew_cert) >"${TMP}/renew-ok.log" 2>&1 \
    && grep -q -- '--renew -d www.example.com --ecc' "${TMP}/acme-mock.log" \
    && ! grep -q -- '--cron' "${TMP}/acme-mock.log" \
    && grep -q '正常' "${RENEW_STATUS_PATH}" \
    && grep -q '剩余' "${TMP}/renew-ok.log"; then
    ok "renew-cert 已注册逐组显式续期核对通过"
else bad "renew-cert 已注册"; cat "${TMP}/renew-ok.log"; fi
# 续期：未注册记失败（不跑 --renew、不报正常）
rm -rf "${ACME_HOME}/www.example.com_ecc"
: > "${TMP}/acme-mock.log"
if (cmd_renew_cert) >"${TMP}/renew-unreg.log" 2>&1; then
    bad "renew-cert 未注册应失败"
elif grep -q '未注册' "${RENEW_STATUS_PATH}" \
    && ! grep -q -- '--renew' "${TMP}/acme-mock.log"; then
    ok "renew-cert 未注册记失败"
else bad "renew-cert 未注册记录"; cat "${TMP}/renew-unreg.log"; cat "${RENEW_STATUS_PATH}"; fi
# 续期：SAN 不覆盖记失败
ASSUME_YES=1; issue_certs >/dev/null 2>&1; ASSUME_YES=0
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 other.example.com
if (cmd_renew_cert) >"${TMP}/renew-san.log" 2>&1; then
    bad "renew-cert SAN 不覆盖应失败"
elif grep -q '失败' "${RENEW_STATUS_PATH}"; then
    ok "renew-cert SAN 不覆盖记失败"
else bad "renew-cert SAN 记录"; cat "${TMP}/renew-san.log"; fi

# 4) INT/TERM trap：回滚后以 130/143 退出、不继续执行、防重入
cat > "${TMP}/trap-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
source "$1/install.sh"
set +e
rollback_install() { printf 'ROLLED_INSTALL\n'; }
rollback_change() { printf 'ROLLED_CHANGE\n'; }
case "$2" in
    int) INSTALL_ARMED=1; INSTALL_OK=0; install_traps; kill -INT $$ ;;
    term) CHANGE_BACKUP="/tmp/x"; install_traps; kill -TERM $$ ;;
    reenter)
        rollback_install() { printf 'ROLLED_INSTALL\n'; kill -INT $$; printf 'AFTER_ROLLBACK\n'; }
        INSTALL_ARMED=1; INSTALL_OK=0; install_traps; kill -INT $$ ;;
esac
printf 'SHOULD_NOT_REACH\n'
DRIVER
TRAP_OUT="$(bash "${TMP}/trap-driver.sh" "${SCRIPT_DIR}" int 2>&1)"; TRAP_RC=$?
if [ "${TRAP_RC}" -eq 130 ] \
    && [ "$(printf '%s' "${TRAP_OUT}" | grep -c ROLLED_INSTALL)" = "1" ] \
    && ! grep -q SHOULD_NOT_REACH <<< "${TRAP_OUT}"; then
    ok "INT trap 回滚后 exit 130"
else bad "INT trap rc=${TRAP_RC}: ${TRAP_OUT}"; fi
TRAP_OUT="$(bash "${TMP}/trap-driver.sh" "${SCRIPT_DIR}" term 2>&1)"; TRAP_RC=$?
if [ "${TRAP_RC}" -eq 143 ] \
    && grep -q ROLLED_CHANGE <<< "${TRAP_OUT}" \
    && ! grep -q SHOULD_NOT_REACH <<< "${TRAP_OUT}"; then
    ok "TERM trap 回滚后 exit 143"
else bad "TERM trap rc=${TRAP_RC}: ${TRAP_OUT}"; fi
TRAP_OUT="$(bash "${TMP}/trap-driver.sh" "${SCRIPT_DIR}" reenter 2>&1)"; TRAP_RC=$?
if [ "${TRAP_RC}" -eq 130 ] \
    && [ "$(printf '%s' "${TRAP_OUT}" | grep -c ROLLED_INSTALL)" = "1" ] \
    && ! grep -q SHOULD_NOT_REACH <<< "${TRAP_OUT}"; then
    ok "trap 防重入（回滚中再来信号不二次回滚）"
else bad "trap 防重入 rc=${TRAP_RC}: ${TRAP_OUT}"; fi

# 5) 命令解析器严格化
PARSER_BAD=0
for bad_args in \
    "install --yes uninstall" \
    "--yes" \
    "--full" \
    "--with reality" \
    "install --with --yes" \
    "install --with=" \
    "install --port --yes" \
    "install --port 443 --port 8443" \
    "status --yes" \
    "show --full" \
    "install --delete-dns" \
    "uninstall --with reality" \
    "update-all --all" \
    "install-relay" \
    "warp status --yes" \
    "warp enable --warp free" \
    "enable --yes" \
    "add-outbound a b --port 443" \
    "install extra" \
    "--help extra" \
    "help install" \
; do
    # shellcheck disable=SC2086
    if (main ${bad_args}) >/dev/null 2>&1; then
        printf 'parser 应拒绝但放行: %s\n' "${bad_args}"
        PARSER_BAD=1
    fi
done
[ "${PARSER_BAD}" -eq 0 ] \
    && ok "解析器拒绝多命令/无关参数/缺值/无命令带参数" \
    || bad "解析器严格化"
if (main --help) >/dev/null 2>&1 && (main help) >/dev/null 2>&1; then
    ok "解析器 --help/help 正常"
else bad "解析器 help"; fi
CLI_SEEN_OPTS=" --with --yes "
if (cli_validate_opts install "") >/dev/null 2>&1; then
    ok "cli_validate_opts install 合法参数通过"
else bad "cli_validate_opts install"; fi
CLI_SEEN_OPTS=" --full "
if (cli_validate_opts install "") >/dev/null 2>&1; then
    bad "cli_validate_opts 应拒绝 install --full"
else ok "cli_validate_opts 拒绝无关参数"; fi
CLI_SEEN_OPTS=" "

# 6) 私网拦截：SS 来源限制最前、direct resolve、CIDR 补全、final reject
CFG_FEATURES="reality,anytls,hy2,cdn,ss2022,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
CFG_SS_ALLOW_IP="203.0.113.1"; CFG_SS_PORT=23457
CFG_WARP_ENABLED=0; CFG_WARP_READY=0
gen_credentials direct all
gen_credentials relay-hk "anytls,hy2"
write_singbox_config "${TMP}/config-private.json"
python3 - "${TMP}/config-private.json" <<'PY' && ok "私网拦截 resolve+CIDR+final reject+路由顺序" || bad "私网拦截配置"
import json, sys
cfg = json.load(open(sys.argv[1]))
rules = cfg["route"]["rules"]
def idx(pred):
    return next(i for i, r in enumerate(rules) if pred(r))
i_resolve = idx(lambda r: r.get("action") == "resolve")
i_priv = idx(lambda r: r.get("action") == "reject" and "ip_cidr" in r)
i_ss = idx(lambda r: r.get("source_ip_cidr") == ["203.0.113.1/32"])
i_relay = idx(lambda r: r.get("auth_user") == ["relay-hk"])
i_direct = idx(lambda r: r.get("auth_user") == ["direct"] and r.get("outbound") == "direct")
assert rules[i_resolve]["auth_user"] == ["direct"], rules[i_resolve]
assert not any(r.get("action") == "resolve" and r.get("auth_user") != ["direct"] for r in rules)
assert i_ss < i_resolve < i_priv < i_relay < i_direct < len(rules) - 1, rules
assert rules[-1] == {"action": "reject"}
assert cfg["route"]["final"] == "reject", cfg["route"]
assert any(o.get("tag") == "reject" for o in cfg["outbounds"]), cfg["outbounds"]
cidrs = rules[i_priv]["ip_cidr"]
for want in ["10.0.0.0/8", "192.168.0.0/16", "fc00::/7",
             "::ffff:a00:0/104", "::ffff:7f00:0/104", "::ffff:c0a8:0/112",
             "64:ff9b::/96", "64:ff9b:1::/48",
             "203.0.113.10/32", "2001:db8::10/128"]:
    assert want in cidrs, (want, cidrs)
PY
CFG_SS_ALLOW_IP=""

# ---- P1 审查修复回归 ----
# 前面 doctor 测试 stub 了 cf_api_raw，这里恢复真实实现再测 CF 相关项
eval "$(sed -n '/^cf_api_raw()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
# 8) 统一端口模型：内部端口、纯 SS2022 用 443、互斥
CFG_FEATURES="ss2022"; CFG_PORT=443; CFG_SS_PORT=443
check "纯SS2022可用443不被默认主端口误拒" validate_port_conflicts
CFG_FEATURES="reality"; CFG_PORT=10444
if (validate_port_conflicts) >/dev/null 2>&1; then bad "主端口=内部端口应拒绝"; else ok "主端口=内部端口拒绝"; fi
CFG_FEATURES="cdn,camo"; CFG_PORT=443; CFG_CDN_ORIGIN_PORT=11443
if (validate_port_conflicts) >/dev/null 2>&1; then bad "CDN回源=内部端口应拒绝"; else ok "CDN回源=内部端口拒绝"; fi
CFG_FEATURES="ss2022"; CFG_SS_PORT=18080
if (validate_port_conflicts) >/dev/null 2>&1; then bad "SS2022=内部端口应拒绝"; else ok "SS2022=内部端口拒绝"; fi
CFG_FEATURES="hy2,ss2022,camo"; CFG_PORT=443; CFG_SS_PORT=443
if (validate_port_conflicts) >/dev/null 2>&1; then bad "SS2022撞Hy2 UDP应拒绝"; else ok "SS2022撞Hy2 UDP拒绝"; fi
CFG_FEATURES="cdn,ss2022,camo"; CFG_CDN_ORIGIN_PORT=23456; CFG_SS_PORT=23456
if (validate_port_conflicts) >/dev/null 2>&1; then bad "CDN回源撞SS2022应拒绝"; else ok "CDN回源撞SS2022拒绝"; fi
CFG_FEATURES="reality,camo"; CFG_PORT=80
if (validate_port_conflicts) >/dev/null 2>&1; then bad "主端口80撞HTTP跳转应拒绝"; else ok "主端口80撞HTTP跳转拒绝"; fi
CFG_PORT=443

# 9/10) confirm 取消普通返回、EOF 不刷屏、菜单卸载取消回主菜单
ASSUME_YES=0
if (printf 'n\n' | confirm "确认？" >/dev/null 2>&1); then
    bad "confirm 选N应返回非零"
else
    ok "confirm 选N普通返回非零（不die）"
fi
if (printf '' | confirm "确认？" >/dev/null 2>&1); then
    bad "confirm EOF应返回非零"
else
    ok "confirm EOF普通返回非零"
fi
CF_ZONES_JSON='[{"id":"zone123","name":"example.com"},{"id":"zone456","name":"example.org"}]'
if (printf '' | timeout 5 bash -c 'source "$1/install.sh"; CF_ZONES_JSON="$2"; choose_zone ""' _ "${SCRIPT_DIR}" "${CF_ZONES_JSON}") >/dev/null 2>&1; then
    bad "choose_zone EOF应返回非零"
else
    ok "choose_zone EOF立即返回不刷屏"
fi
CFG_FEATURES=""
if (printf '' | prompt_features_interactive) >/dev/null 2>&1; then
    bad "选协议EOF应取消"
else
    ok "选协议EOF取消返回"
fi
if (printf '0\n' | prompt_features_interactive) >/dev/null 2>&1; then
    bad "选协议0应返回"
else
    ok "选协议0返回"
fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
CFG_CDN_ORIGIN_PORT=23456; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_TOKEN="test-token-dummy"
write_env_file
MENU_CANCEL_OUT="$(printf '3\n0\n0\n' | timeout 60 bash -c '
    source "$1/install.sh"; set +e
    export SINGBOX_LITE_PREFIX="$2"
    menu_installed' _ "${SCRIPT_DIR}" "${SINGBOX_LITE_PREFIX}" 2>&1)"
if [ "$(printf '%s' "${MENU_CANCEL_OUT}" | grep -c '1) 查看现有节点')" -ge 2 ]; then
    ok "卸载选返回后回主菜单不退出"
else
    bad "卸载取消回主菜单: ${MENU_CANCEL_OUT}"
fi
# 修改菜单启用展示端口
MENU_MOD_OUT="$(printf '1\n2\n0\n0\n' | menu_modify 2>&1)"
grep -q 'anytls（独立端口 8443/TCP）' <<< "${MENU_MOD_OUT}" \
    && ok "菜单增删协议展示各协议端口" || bad "菜单启用展示端口"

# 11) CLI 参数带入交互默认值 + 非交互一次性预校验
reset_cfg
CLI_PORT=8444; CLI_ANYTLS_PORT=9443; WITH_FEATURES=""
apply_cli_install_defaults
[ "${CFG_PORT}" = "8444" ] && [ "${CFG_ANYTLS_PORT}" = "9443" ] \
    && ok "CLI端口带入交互默认值" || bad "CLI端口带入: ${CFG_PORT}/${CFG_ANYTLS_PORT}"
reset_cfg
WITH_FEATURES="ss2022"; CLI_PORT=""; CLI_ANYTLS_PORT=""
apply_cli_install_defaults
if [ "${INSTALL_FEATURES_PRESET}" -eq 1 ] && needs_cf_cert \
    && [ "${CFG_FEATURES}" = "ss2022,camo" ]; then
    ok "--with ss2022预选统一伪装需域名"
else
    bad "--with ss2022预选"
fi
WITH_FEATURES=""
: > "${TMP}/empty.env"
PREVAL_OUT="$(CLI_OUTBOUND_SPECS=(); WITH_FEATURES="anytls,cdn"; \
    SINGBOX_ENV_FILE="${TMP}/empty.env"; install_prevalidate_noninteractive 2>&1)"
PREVAL_RC=$?
if [ "${PREVAL_RC}" -ne 0 ] \
    && grep -q 'CLOUDFLARE_TOKEN' <<< "${PREVAL_OUT}" \
    && grep -q 'ZONE_NAME' <<< "${PREVAL_OUT}" \
    && ! grep -q 'CDN_PREFIX' <<< "${PREVAL_OUT}"; then
    ok "非交互预校验一次性列全缺失"
else
    bad "非交互预校验列全: rc=${PREVAL_RC} ${PREVAL_OUT}"
fi
cat > "${TMP}/preval.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
ZONE_NAME=example.com
CAMO_PREFIX=www
EOF
PREVAL_OUT="$(CLI_OUTBOUND_SPECS=("bad=${TMP}/nonexistent.json:anytls"); \
    WITH_FEATURES="anytls"; SINGBOX_ENV_FILE="${TMP}/preval.env"; \
    install_prevalidate_noninteractive 2>&1)"
PREVAL_RC=$?
if [ "${PREVAL_RC}" -ne 0 ] && grep -q '出站' <<< "${PREVAL_OUT}"; then
    ok "非交互预校验出站提前报错"
else
    bad "非交互预校验出站: rc=${PREVAL_RC} ${PREVAL_OUT}"
fi
CLI_OUTBOUND_SPECS=()

# 12) 纯 SS2022 不问主端口；占用端口字段级重输
CFG_FEATURES="ss2022"; CFG_PORT=443; CFG_SS_PORT=""; CFG_SS_ALLOW_IP=""
printf '\n\n' | collect_install_ports >/dev/null 2>&1
# collect 在管道子 shell 里跑，CFG 不回传；改用重定向验证不问主端口文案
CFG_SS_PORT=""
collect_install_ports >"${TMP}/collect-ss.log" 2>&1 <<'EOF'


EOF
if [ -n "${CFG_SS_PORT}" ] && ! grep -q '主端口' "${TMP}/collect-ss.log"; then
    ok "纯SS2022只问SS端口不问主端口"
else
    bad "纯SS2022端口收集: ss=${CFG_SS_PORT} $(cat "${TMP}/collect-ss.log")"
fi
P1_SAVED_PORT_IN_USE="$(declare -f port_in_use)"
port_in_use() { [ "$1" = "23456" ]; }
prompt_port_value "测试端口" "" tcp 0 >"${TMP}/prompt-port.log" 2>&1 <<'EOF'
23456
23457
EOF
[ "${PROMPT_PORT_VALUE}" = "23457" ] \
    && grep -q '已被占用' "${TMP}/prompt-port.log" \
    && ok "占用端口当场重输" || bad "占用端口重输: ${PROMPT_PORT_VALUE}"
eval "${P1_SAVED_PORT_IN_USE}"

# 13) DDNS：手动 IP 不覆盖、单族探测失败保留旧值连续3次才删、
# 橙云确保 Strict、失败记状态
CFG_FEATURES="camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="ddns-p1.example.com"; CFG_PORT=443
CFG_TOKEN="test-token-dummy"; CFG_ZONE_ID="zone123"
CFG_PUBLIC_IPV4="203.0.113.99"; CFG_PUBLIC_IPV4_SOURCE="manual"
CFG_PUBLIC_IPV6="2001:db8::99"; CFG_PUBLIC_IPV6_SOURCE="auto"
cf_upsert_record zone123 AAAA ddns-p1.example.com 2001:db8::99 true >/dev/null 2>&1
write_env_file
P1_SAVED_DETECT4="$(declare -f detect_public_ipv4)"
P1_SAVED_DETECT6="$(declare -f detect_public_ipv6)"
detect_public_ipv4() { printf '198.51.100.1'; }
detect_public_ipv6() { return 1; }
# 第 1 次 IPv6 探测失败：保留旧 IPv6 与 AAAA，不删
cmd_ddns >"${TMP}/ddns.log" 2>&1
DDNS_RC=$?
read_env_file
DDNS_A="$(cf_find_records zone123 A ddns-p1.example.com | jq -r '.[0].content // ""')"
DDNS_AAAA_COUNT="$(cf_find_records zone123 AAAA ddns-p1.example.com | jq 'length')"
DDNS_SSL="$(cf_get_ssl_mode zone123)"
if [ "${DDNS_RC}" -eq 0 ] && [ "${CFG_PUBLIC_IPV4}" = "203.0.113.99" ] \
    && [ "${CFG_PUBLIC_IPV6}" = "2001:db8::99" ] \
    && [ "${CFG_DDNS_MISS_IPV6}" = "1" ] \
    && [ "${DDNS_A}" = "203.0.113.99" ] && [ "${DDNS_AAAA_COUNT}" = "1" ] \
    && [ "${DDNS_SSL}" = "strict" ] \
    && grep -q '保留旧值' "${DDNS_STATUS_PATH}"; then
    ok "DDNS手动IP不覆盖+单次探测失败保留AAAA+橙云Strict"
else
    bad "DDNS保留: rc=${DDNS_RC} v4=${CFG_PUBLIC_IPV4} v6=${CFG_PUBLIC_IPV6} miss=${CFG_DDNS_MISS_IPV6} A=${DDNS_A} AAAA=${DDNS_AAAA_COUNT} ssl=${DDNS_SSL} log=$(cat "${TMP}/ddns.log")"
fi
# 第 2 次仍保留；第 3 次确认消失删 AAAA
cmd_ddns >>"${TMP}/ddns.log" 2>&1
read_env_file
DDNS_AAAA_COUNT="$(cf_find_records zone123 AAAA ddns-p1.example.com | jq 'length')"
[ "${CFG_DDNS_MISS_IPV6}" = "2" ] && [ "${DDNS_AAAA_COUNT}" = "1" ] \
    && ok "DDNS第2次探测失败仍保留AAAA" \
    || bad "DDNS第2次保留: miss=${CFG_DDNS_MISS_IPV6} AAAA=${DDNS_AAAA_COUNT}"
cmd_ddns >>"${TMP}/ddns.log" 2>&1
read_env_file
DDNS_AAAA_COUNT="$(cf_find_records zone123 AAAA ddns-p1.example.com | jq 'length')"
if [ "${CFG_DDNS_MISS_IPV6}" = "3" ] && [ -z "${CFG_PUBLIC_IPV6}" ] \
    && [ "${DDNS_AAAA_COUNT}" = "0" ]; then
    ok "DDNS连续3次探测失败确认消失删AAAA"
else
    bad "DDNS第3次删除: miss=${CFG_DDNS_MISS_IPV6} v6=${CFG_PUBLIC_IPV6} AAAA=${DDNS_AAAA_COUNT}"
fi
# 探测恢复：计数清零、AAAA 重建
detect_public_ipv6() { printf '2001:db8::100'; }
cmd_ddns >>"${TMP}/ddns.log" 2>&1
read_env_file
DDNS_AAAA="$(cf_find_records zone123 AAAA ddns-p1.example.com | jq -r '.[0].content // ""')"
if [ "${CFG_DDNS_MISS_IPV6}" = "0" ] && [ "${CFG_PUBLIC_IPV6}" = "2001:db8::100" ] \
    && [ "${DDNS_AAAA}" = "2001:db8::100" ]; then
    ok "DDNS探测恢复计数清零重建AAAA"
else
    bad "DDNS恢复: miss=${CFG_DDNS_MISS_IPV6} v6=${CFG_PUBLIC_IPV6} AAAA=${DDNS_AAAA}"
fi
# 两族都探测不到（无手动）：跳过不删、计数不累加
CFG_PUBLIC_IPV4_SOURCE="auto"; write_env_file
detect_public_ipv4() { return 1; }
detect_public_ipv6() { return 1; }
if cmd_ddns >>"${TMP}/ddns.log" 2>&1; then
    bad "DDNS两族探测失败应跳过返回非零"
else
    read_env_file
    DDNS_AAAA_COUNT="$(cf_find_records zone123 AAAA ddns-p1.example.com | jq 'length')"
    if [ "${CFG_DDNS_MISS_IPV4}" = "0" ] && [ "${CFG_DDNS_MISS_IPV6}" = "0" ] \
        && [ "${CFG_PUBLIC_IPV6}" = "2001:db8::100" ] \
        && [ "${DDNS_AAAA_COUNT}" = "1" ]; then
        ok "DDNS两族探测失败跳过不删计数不累加"
    else
        bad "DDNS两族失败: miss4=${CFG_DDNS_MISS_IPV4} miss6=${CFG_DDNS_MISS_IPV6} v6=${CFG_PUBLIC_IPV6} AAAA=${DDNS_AAAA_COUNT}"
    fi
fi
CFG_PUBLIC_IPV4="203.0.113.99"; CFG_PUBLIC_IPV4_SOURCE="manual"; write_env_file
eval "${P1_SAVED_DETECT4}"; eval "${P1_SAVED_DETECT6}"
CFG_TOKEN="bad-token"; write_env_file
if cmd_ddns >"${TMP}/ddns-fail.log" 2>&1; then
    bad "DDNS CF失败应返回非零"
elif grep -q '失败' "${DDNS_STATUS_PATH}"; then
    ok "DDNS CF失败写失败状态"
else
    bad "DDNS失败状态: $(cat "${DDNS_STATUS_PATH}" 2>/dev/null)"
fi
CFG_TOKEN="test-token-dummy"

# 14) 防火墙差量：只删脚本新增，用户原有规则保留
mkdir -p "${TMP}/fwbin"
printf '443/tcp\n' > "${TMP}/fw-state"
cat > "${TMP}/fwbin/ufw" <<EOF
#!/bin/sh
state="${TMP}/fw-state"
case "\$1" in
  status) echo "Status: active"; while read -r r; do echo "\$r ALLOW Anywhere"; done < "\$state" ;;
  allow) grep -qx "\$2" "\$state" || echo "\$2" >> "\$state" ;;
  delete) grep -vx "\$3" "\$state" > "\$state.tmp" || true; mv "\$state.tmp" "\$state" ;;
esac
exit 0
EOF
chmod +x "${TMP}/fwbin/ufw"
P1_SAVED_FW_BACKEND="$(declare -f firewall_backend)"
firewall_backend() { printf 'ufw'; }
P1_OLD_PATH="${PATH}"; export PATH="${TMP}/fwbin:${PATH}"
CFG_FEATURES="reality,camo"; CFG_PORT=443; CFG_FIREWALL_RULES=""
sync_firewall_rules 1 >/dev/null 2>&1
FW_OK=1
case ",${CFG_FIREWALL_RULES}," in *",ufw:80/tcp,"*) ;; *) FW_OK=0 ;; esac
case ",${CFG_FIREWALL_RULES}," in *",ufw:443/tcp,"*) FW_OK=0 ;; esac
CFG_FEATURES="reality"; CFG_PORT=8443
sync_firewall_rules 0 >/dev/null 2>&1
grep -qx '8443/tcp' "${TMP}/fw-state" || FW_OK=0
grep -qx '80/tcp' "${TMP}/fw-state" && FW_OK=0
remove_firewall_rules >/dev/null 2>&1
grep -qx '443/tcp' "${TMP}/fw-state" || FW_OK=0
grep -qx '8443/tcp' "${TMP}/fw-state" && FW_OK=0
[ "${FW_OK}" -eq 1 ] \
    && ok "防火墙差量增删且不删用户原有规则" \
    || bad "防火墙差量: rules=${CFG_FIREWALL_RULES} state=$(cat "${TMP}/fw-state")"
export PATH="${P1_OLD_PATH}"
eval "${P1_SAVED_FW_BACKEND}"

# 7) 事务回滚：units/etc 恢复 + CF 新建 DNS 补偿删除
CFG_FEATURES="camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_TOKEN="test-token-dummy"
printf 'marker-old\n' > "${ETC_DIR}/p1-marker"
mkdir -p "${UNIT_DIR}"
printf 'unit-old\n' > "${UNIT_DIR}/singbox-lite.service"
systemctl() {
    case "$1" in
        is-enabled) printf 'enabled' ;;
        is-active) printf 'active' ;;
        *) return 0 ;;
    esac
}
make_tmp
begin_change
printf 'marker-new\n' > "${ETC_DIR}/p1-marker"
printf 'unit-new\n' > "${UNIT_DIR}/singbox-lite.service"
cf_upsert_record zone123 A p1-rollback.example.com 203.0.113.7 false >/dev/null 2>&1
rollback_change >"${TMP}/rollback.log" 2>&1
P1_RB_DNS="$(cf_find_records zone123 A p1-rollback.example.com | jq 'length')"
if [ "$(cat "${ETC_DIR}/p1-marker")" = "marker-old" ] \
    && [ "$(cat "${UNIT_DIR}/singbox-lite.service")" = "unit-old" ] \
    && [ "${P1_RB_DNS}" = "0" ]; then
    ok "回滚恢复etc/units并补偿删除新建DNS"
else
    bad "回滚: marker=$(cat "${ETC_DIR}/p1-marker") unit=$(cat "${UNIT_DIR}/singbox-lite.service") dns=${P1_RB_DNS} log=$(cat "${TMP}/rollback.log")"
fi
# finish_change: save_client_info 失败也回滚（备份未提前清）
CFG_FEATURES="ss2022"; CFG_SS_PORT=23457; CFG_FIREWALL_RULES=""
CFG_SS_SERVER_PSK="dGVzdHBzay10ZXN0cHNrLXRlc3Rwc2s="
gen_credentials direct all
write_env_file
printf 'marker-old2\n' > "${ETC_DIR}/p1-marker"
firewall_backend() { printf ''; }
P1_SAVED_SAVE="$(declare -f save_client_info)"
save_client_info() { return 1; }
begin_change
printf 'marker-new2\n' > "${ETC_DIR}/p1-marker"
if (finish_change) >/dev/null 2>&1; then
    bad "finish save失败应die回滚"
elif [ "$(cat "${ETC_DIR}/p1-marker")" = "marker-old2" ]; then
    ok "finish落盘失败回滚（备份未提前清）"
else
    bad "finish回滚 marker=$(cat "${ETC_DIR}/p1-marker")"
fi
eval "${P1_SAVED_SAVE}"
eval "${P1_SAVED_FW_BACKEND}"
unset -f systemctl

# 15) 修改命令校验前置
CFG_FEATURES="reality,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; write_env_file
if (ASSUME_YES=0 cmd_reset_credentials bogus </dev/null) >"${TMP}/reset-bad.log" 2>&1; then
    bad "reset非法范围应拒绝"
elif grep -q '重置范围不合法' "${TMP}/reset-bad.log"; then
    ok "reset校验前置到确认前"
else
    bad "reset校验前置: $(cat "${TMP}/reset-bad.log")"
fi
if (ASSUME_YES=0 cmd_set_domain cdn cdn2 </dev/null) >"${TMP}/setdomain.log" 2>&1; then
    bad "set-domain未启用cdn应拒绝"
elif grep -q 'cdn 功能未启用' "${TMP}/setdomain.log"; then
    ok "set-domain查启用状态"
else
    bad "set-domain启用校验: $(cat "${TMP}/setdomain.log")"
fi
mkdir -p "${OUTBOUNDS_DIR}"
printf '{"type":"socks","tag":"relay-x","server":"203.0.113.1","server_port":1080}' \
    > "${OUTBOUNDS_DIR}/relay-x.json"
if (ASSUME_YES=0 cmd_edit_outbound relay-x "${OUTBOUNDS_DIR}/relay-x.json" cdn </dev/null) \
    >"${TMP}/edit-bind.log" 2>&1; then
    bad "edit绑定未启用协议应拒绝"
elif grep -q '未启用' "${TMP}/edit-bind.log"; then
    ok "edit-outbound绑定校验前置"
else
    bad "edit绑定校验: $(cat "${TMP}/edit-bind.log")"
fi
rm -f "${OUTBOUNDS_DIR}/relay-x.json"
if grep -q 'CFG_CAMO_ZONE_ID.*cf_zone_id_for' <<< "$(sed -n '/^cmd_set_token/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && grep -q 'cf_probe_zone "${CFG_CAMO_ZONE_ID}"' <<< "$(sed -n '/^cmd_set_token/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "set-token探双zone"
else
    bad "set-token探双zone"
fi

# 16/17) 凭据不进 argv、WARP 临时文件、状态注入
if grep -Eq -- '--arg (password|uuid|obfs_pw|priv|access_token|preshared)' "${SCRIPT_DIR}/install.sh"; then
    bad "仍有凭据走jq --arg"
else
    ok "凭据不走jq --arg（\$ENV传递）"
fi
if grep -q 'singbox-lite-warp-client-\$\$' "${SCRIPT_DIR}/install.sh"; then
    bad "WARP候选仍用可预测/tmp路径"
else
    ok "WARP候选回传走mktemp目录+白名单"
fi
CFG_CAMO_COMPANY="$(printf 'x\nCLOUDFLARE_TOKEN=evil')"
if (write_env_file) >/dev/null 2>&1; then
    bad "write_env含换行应拒绝"
else
    ok "write_env拒绝换行注入"
fi
CFG_CAMO_COMPANY=""

# 18) acme sha256 / 自更新拒绝降级 / sing-box URL 路径
case "${ACME_SHA256}" in
    [0-9a-f]*)
        [ "${#ACME_SHA256}" -eq 64 ] \
            && ok "acme固定版本+sha256内置" || bad "acme sha256长度" ;;
    *) bad "acme sha256格式" ;;
esac
mkdir -p "${TMP}/dlbin"
cat > "${TMP}/dlbin/curl" <<'EOF'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac
done
printf 'garbage-not-acme' > "$out"
exit 0
EOF
chmod +x "${TMP}/dlbin/curl"
if (PATH="${TMP}/dlbin:${PATH}" download_acme "${TMP}/acme-dl") >"${TMP}/acme-sha.log" 2>&1; then
    bad "acme sha不符应拒绝"
elif grep -q 'sha256 校验不通过' "${TMP}/acme-sha.log"; then
    ok "acme sha256校验拒绝坏包"
else
    bad "acme sha校验: $(cat "${TMP}/acme-sha.log")"
fi
cat > "${TMP}/old-install.sh" <<'EOF'
#!/usr/bin/env bash
SCRIPT_VERSION="0.0.1"
EOF
if (SINGBOX_LITE_ALLOW_FILE_UPDATE=1 \
    SINGBOX_LITE_UPDATE_URL="file://${TMP}/old-install.sh" \
    download_script_update "${TMP}/dl-old.sh") >"${TMP}/downgrade.log" 2>&1; then
    bad "脚本自更新降级应拒绝"
elif grep -q '拒绝降级' "${TMP}/downgrade.log"; then
    ok "脚本自更新拒绝降级"
else
    bad "自更新降级: $(cat "${TMP}/downgrade.log")"
fi
cat > "${TMP}/dlbin/curl" <<'EOF'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac
done
cat > "$out" <<'JSON'
{
  "tag_name": "v1.99.0",
  "assets": [
    {
      "name": "sing-box-1.99.0-linux-amd64.tar.gz",
      "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "browser_download_url": "https://evil.example.com/sing-box.tar.gz"
    }
  ]
}
JSON
exit 0
EOF
chmod +x "${TMP}/dlbin/curl"
if (PATH="${TMP}/dlbin:${PATH}" download_singbox amd64 "${TMP}/sb-dl") >"${TMP}/sb-url.log" 2>&1; then
    bad "sing-box非官方URL应拒绝"
elif grep -q '不是官方 release 路径' "${TMP}/sb-url.log"; then
    ok "sing-box下载URL校验官方路径"
else
    bad "sing-box URL校验: $(cat "${TMP}/sb-url.log")"
fi


# ---- P2 审查修复回归 ----
require_root() { :; }
require_systemd() { :; }
systemctl() { return 0; }
ASSUME_YES=1
CLI_BIND_SET=0; CLI_BIND_FEATURES=""
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_CAMO_PREFIX="www"; CFG_CDN_PREFIX="cdn"
CFG_PORT=443; CFG_ANYTLS_PORT=8443; CFG_CDN_ORIGIN_PORT=23456
CFG_CDN_PATH="/p2-secret-path"; CFG_REALITY_TARGET="www.debian.org"
CFG_REALITY_PRIVATE_KEY="p2-priv"; CFG_REALITY_PUBLIC_KEY="p2-pub"
CFG_REALITY_SHORT_ID="0123456789abcdef"
CFG_HY2_OBFS=1; CFG_HY2_OBFS_PASSWORD="p2-obfs-pw"
CFG_SS_PORT=23457; CFG_SS_SERVER_PSK="cDJwc2VydmVycHNr"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
CFG_TOKEN="test-token-dummy"; CFG_VERSION="1.14.9"
CFG_NODE_NAME_PREFIX="hk1"; CFG_FIREWALL_RULES=""
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" "$(dirname "${BIN_PATH}")" "${UNIT_DIR}"
cat > "${TMP}/fake-sing-box-p2" <<'STUB'
#!/bin/sh
if [ "$1" = "version" ]; then echo "sing-box version 1.14.9"; exit 0; fi
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then cat /proc/sys/kernel/random/uuid; exit 0; fi
if [ "$1" = "generate" ] && [ "$2" = "reality-keypair" ]; then
  echo "PrivateKey: new-priv"; echo "PublicKey: new-pub"; exit 0
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box-p2"
BIN_PATH="${TMP}/fake-sing-box-p2"
: > "${UNIT_DIR}/singbox-lite.service"
gen_credentials direct all
write_env_file
cat > "${TMP}/p2-relay.json" <<'EOF'
{"type":"socks","server":"relay-p2.example.net","server_port":1080,"version":"5"}
EOF

# 19) 安装重复 --outbound 拒绝
if (CLI_OUTBOUND_SPECS=("dup=${TMP}/p2-relay.json:anytls" "dup=${TMP}/p2-relay.json:hy2"); \
    parse_cli_outbound_specs) >"${TMP}/p2-dup.log" 2>&1; then
    bad "重复--outbound应拒绝"
elif grep -q '出站名重复' "${TMP}/p2-dup.log"; then
    ok "安装重复--outbound拒绝"
else
    bad "重复--outbound: $(cat "${TMP}/p2-dup.log")"
fi
CLI_OUTBOUND_SPECS=()
PENDING_OUTBOUND_NAMES=(dup dup)
PENDING_OUTBOUND_FILES=("${TMP}/p2-relay.json" "${TMP}/p2-relay.json")
PENDING_OUTBOUND_BINDINGS=(anytls hy2)
if (validate_pending_outbounds 1) >"${TMP}/p2-dup2.log" 2>&1; then
    bad "validate_pending重复应拒绝"
else
    ok "validate_pending重复出站拒绝"
fi
PENDING_OUTBOUND_NAMES=(); PENDING_OUTBOUND_FILES=(); PENDING_OUTBOUND_BINDINGS=()

# 19) add 覆盖默认保留绑定，显式 none 清空
cmd_add_outbound relay-p2 "${TMP}/p2-relay.json" "anytls,hy2" >/dev/null 2>&1
cmd_add_outbound relay-p2 "${TMP}/p2-relay.json" >/dev/null 2>&1
[ "$(outbound_bindings relay-p2)" = "anytls,hy2" ] \
    && ok "add覆盖非交互默认保留绑定" || bad "add覆盖保留绑定: $(outbound_bindings relay-p2)"
# 19) set-binding 未传/空参数非交互报错且不清空
if (cmd_set_binding relay-p2) >"${TMP}/p2-sb.log" 2>&1; then
    bad "set-binding未传应报错"
elif [ "$(outbound_bindings relay-p2)" = "anytls,hy2" ]; then
    ok "set-binding未传报错不清空"
else
    bad "set-binding未传后绑定: $(outbound_bindings relay-p2)"
fi
if (cmd_set_binding relay-p2 "") >/dev/null 2>&1; then
    bad "set-binding空参数应报错"
else
    ok "set-binding空参数视为未传报错"
fi
[ "$(outbound_bindings relay-p2)" = "anytls,hy2" ] \
    && ok "set-binding空参数不清空" || bad "set-binding空参数清空了绑定"
# 19) edit/set-binding 出站名校验（../ 不拼目录）
if (cmd_edit_outbound "../evil" "${TMP}/p2-relay.json") >"${TMP}/p2-name.log" 2>&1; then
    bad "edit ../evil应拒绝"
elif grep -q '出站名字不合法' "${TMP}/p2-name.log" && [ ! -e "${ETC_DIR}/evil.json" ]; then
    ok "edit-outbound校验出站名"
else
    bad "edit出站名校验: $(cat "${TMP}/p2-name.log")"
fi
if (cmd_set_binding "../evil" anytls) >/dev/null 2>&1; then
    bad "set-binding ../evil应拒绝"
else
    ok "set-binding校验出站名"
fi
# 19) v2.6.0 真删除：删协议清绑定/凭据，调整绑定不保留已删协议，
# 重新添加不自动恢复旧绑定（新凭据需重新选绑定）
cmd_set_binding relay-p2 "anytls,cdn" >/dev/null 2>&1
V260_OLD_CDN_UUID="$(cred_field relay-p2 cdn_uuid)"
CFG_FEATURES="reality,anytls,hy2,camo"; write_env_file
purge_feature_credentials cdn
cmd_set_binding relay-p2 "anytls" >/dev/null 2>&1
if [ "$(outbound_bindings_stored relay-p2)" = "anytls" ] \
    && [ -z "$(cred_field relay-p2 cdn_uuid)" ] \
    && [ -z "$(cred_field direct cdn_uuid)" ]; then
    ok "v2.6.0 删协议清绑定与凭据"
else
    bad "v2.6.0 删协议清绑定: stored=$(outbound_bindings_stored relay-p2) relay_cdn=$(cred_field relay-p2 cdn_uuid) direct_cdn=$(cred_field direct cdn_uuid)"
fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file
CLI_BIND_SET=0; ASSUME_YES=1
prompt_new_feature_bindings cdn >/dev/null 2>&1
if [ "$(outbound_bindings relay-p2)" = "anytls" ] \
    && [ -n "$(cred_field direct cdn_uuid)" ] \
    && [ "$(cred_field direct cdn_uuid)" != "${V260_OLD_CDN_UUID}" ]; then
    ok "v2.6.0 重新添加不恢复旧绑定且direct新凭据"
else
    bad "v2.6.0 重添加: bindings=$(outbound_bindings relay-p2) direct_cdn=$(cred_field direct cdn_uuid)"
fi
# 只绑已删除协议残留不进配置；显式 none 清空
cmd_set_binding relay-p2 "cdn" >/dev/null 2>&1
CFG_FEATURES="reality,anytls,hy2,camo"; write_env_file
read_env_file
write_singbox_config "${TMP}/p2-config.json"
if grep -q '"tag": "relay-p2"' "${TMP}/p2-config.json"; then
    bad "只绑已删协议不应进配置"
else
    ok "只绑已删协议残留不进sing-box配置"
fi
cmd_set_binding relay-p2 none >/dev/null 2>&1
[ -z "$(outbound_bindings_stored relay-p2)" ] \
    && ok "set-binding none清空绑定" || bad "none清绑定: $(outbound_bindings_stored relay-p2)"
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file
cmd_set_binding relay-p2 "anytls,hy2" >/dev/null 2>&1
# v2.6.0 cmd_disable 真删除 ss2022：状态/凭据/绑定全清，
# 重新 enable 生成全新 server PSK 与用户凭据
CFG_FEATURES="reality,anytls,hy2,cdn,camo,ss2022"
CFG_SS_PORT=34567; CFG_SS_SERVER_PSK="old-server-psk-260"; CFG_SS_ALLOW_IP="203.0.113.9"
gen_credentials direct all
gen_credentials relay-p2 "anytls,ss2022"
V260_OLD_SS_USER="$(cred_field relay-p2 ss_user_psk)"
write_env_file
if (ASSUME_YES=1 cmd_disable ss2022) >"${TMP}/v260-delete-ss.log" 2>&1; then
    read_env_file
    if [ "${CFG_FEATURES}" = "reality,anytls,hy2,cdn,camo" ] \
        && [ -z "${CFG_SS_PORT}" ] && [ -z "${CFG_SS_SERVER_PSK}" ] \
        && [ -z "${CFG_SS_ALLOW_IP}" ] \
        && [ -z "$(cred_field direct ss_user_psk)" ] \
        && [ -z "$(cred_field relay-p2 ss_user_psk)" ] \
        && [ "$(outbound_bindings_stored relay-p2)" = "anytls" ] \
        && grep -q '已彻底删除' "${TMP}/v260-delete-ss.log"; then
        ok "v2.6.0 cmd_disable真删除ss2022清配置凭据绑定"
    else bad "v2.6.0 真删除ss2022: feat=${CFG_FEATURES} port=${CFG_SS_PORT} psk=${CFG_SS_SERVER_PSK} bindings=$(outbound_bindings_stored relay-p2) log=$(cat "${TMP}/v260-delete-ss.log")"; fi
else bad "v2.6.0 cmd_disable ss2022应成功: $(cat "${TMP}/v260-delete-ss.log")"; fi
if (ensure_apt_deps() { :; }; ensure_acme() { :; }; issue_certs() { :; }; ASSUME_YES=1 CLI_BIND_SET=1 CLI_BIND_FEATURES=none cmd_enable ss2022) >"${TMP}/v260-reenable-ss.log" 2>&1; then
    read_env_file
    if feature_enabled ss2022 && [ -n "${CFG_SS_SERVER_PSK}" ] \
        && [ "${CFG_SS_SERVER_PSK}" != "old-server-psk-260" ] \
        && [ -n "$(cred_field direct ss_user_psk)" ] \
        && [ "$(outbound_bindings_stored relay-p2)" = "anytls" ]; then
        ok "v2.6.0 重新添加ss2022全新凭据不恢复旧绑定"
    else bad "v2.6.0 重添加ss2022: feat=${CFG_FEATURES} psk=${CFG_SS_SERVER_PSK} bindings=$(outbound_bindings_stored relay-p2) log=$(cat "${TMP}/v260-reenable-ss.log")"; fi
else bad "v2.6.0 cmd_enable ss2022应成功: $(cat "${TMP}/v260-reenable-ss.log")"; fi
# 恢复后续测试预期状态
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_SS_SERVER_PSK="cDJwc2VydmVycHNr"; write_env_file
gen_credentials relay-p2 "anytls,hy2"
# v2.6.2 删 anytls/hy2 不连带删伪装站/证书/DNS：伪装站是
# TLS 基础，只在卸载或明确 disable camo 时才清
# 分主域名场景：伪装证书是独立证书对，删协议后须原样保留
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"; CFG_SEPARATE_CAMO_ZONE=1
CFG_CAMO_PREFIX="www"; CFG_CDN_PREFIX="cdn"
CFG_CAMO_DOMAIN="www.example.org"; CFG_CDN_DOMAIN="cdn.example.com"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 cdn.example.com
make_test_cert "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" 365 www.example.org
V262_CERT_SUM="$(sha256sum "${CERT_PATH}" | awk '{print $1}')"
V262_CAMO_CERT_SUM="$(sha256sum "${CAMO_CERT_PATH}" | awk '{print $1}')"
rm -f "${TMP}/v262-dns-deleted"
write_env_file
if ( cf_delete_domain_records() { printf '%s\n' "$2" >> "${TMP}/v262-dns-deleted"; }
     ASSUME_YES=1 cmd_disable anytls ) >"${TMP}/v262-delete-anytls.log" 2>&1 \
    && ( cf_delete_domain_records() { printf '%s\n' "$2" >> "${TMP}/v262-dns-deleted"; }
         ASSUME_YES=1 cmd_disable hy2 ) >"${TMP}/v262-delete-hy2.log" 2>&1; then
    read_env_file
    if [ "${CFG_FEATURES}" = "reality,cdn,camo" ] \
        && feature_enabled camo \
        && [ "${CFG_CAMO_DOMAIN}" = "www.example.org" ] \
        && [ -f "${CERT_PATH}" ] && [ -f "${KEY_PATH}" ] \
        && [ -f "${CAMO_CERT_PATH}" ] && [ -f "${CAMO_KEY_PATH}" ] \
        && [ "$(sha256sum "${CERT_PATH}" | awk '{print $1}')" = "${V262_CERT_SUM}" ] \
        && [ "$(sha256sum "${CAMO_CERT_PATH}" | awk '{print $1}')" = "${V262_CAMO_CERT_SUM}" ] \
        && [ ! -e "${TMP}/v262-dns-deleted" ]; then
        ok "v2.6.2 删anytls/hy2保留伪装站证书DNS"
    else bad "v2.6.2 删anytls/hy2保留: feat=${CFG_FEATURES} camo=${CFG_CAMO_DOMAIN} dns=$(cat "${TMP}/v262-dns-deleted" 2>/dev/null) log=$(cat "${TMP}/v262-delete-anytls.log" "${TMP}/v262-delete-hy2.log")"; fi
else bad "v2.6.2 删anytls/hy2应成功: $(cat "${TMP}/v262-delete-anytls.log" "${TMP}/v262-delete-hy2.log" 2>/dev/null)"; fi
# 恢复后续测试预期状态（凭据/绑定/域名/证书一并恢复）
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www"; CFG_CDN_PREFIX="cdn"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_HY2_OBFS_PASSWORD="p2-obfs-pw"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com \
    www.example.com,cdn.example.com
cp "${CERT_PATH}" "${CAMO_CERT_PATH}"; cp "${KEY_PATH}" "${CAMO_KEY_PATH}"
write_env_file
gen_credentials direct all
gen_credentials relay-p2 "anytls,hy2"
cmd_set_binding relay-p2 "anytls,hy2" >/dev/null 2>&1
# v2.6.2 改伪装/CDN 域名删旧 DNS/旧登记，确认文案明示无反悔
if grep -q '老站脚本内所有数据及 Cloudflare 上数据（旧 DNS 记录、旧证书登记等）将在新证书签发并生效、服务正常后一并删除、无反悔' "${SCRIPT_DIR}/install.sh" \
    && grep -q '伪装站/证书/DNS 保留不连带删除' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '旧域名 DNS 保留待手动清理' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '旧域名 .* 的 DNS 记录保留' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.6.2 改域名确认明示删旧数据无反悔"
else bad "v2.6.2 改域名确认文案"; fi
rm -f "${TMP}/v262-old-dns-deleted"
if ( ensure_cf_for_feature() { CFG_ZONE_ID="zone-main"; CFG_CAMO_ZONE_ID="zone-main"; }
     cf_check_dns_conflicts() { :; }
     cf_upsert_domain_ips() { :; }
     cf_set_cdn_rules() { :; }
     cf_ensure_ssl_strict_for_proxied() { :; }
     ensure_acme() { :; }
     issue_certs() { printf 'issue\n' >> "${TMP}/v263-order"; }
     cert_reusable() { printf 'cert-ok\n' >> "${TMP}/v263-order"; }
     begin_change() { :; }
     install_traps() { :; }
     finish_change() { printf 'finish\n' >> "${TMP}/v263-order"; }
     cleanup_stale_acme_registrations() { printf 'cleanup\n' >> "${TMP}/v263-order"; }
     offer_test_nodes() { :; }
     print_client_info() { :; }
     cf_zone_id_for() { printf 'zone-%s' "$1"; }
     cf_delete_domain_records() { printf 'delete-old\n' >> "${TMP}/v263-order"; printf '%s %s\n' "$1" "$2" >> "${TMP}/v262-old-dns-deleted"; }
     ASSUME_YES=1 cmd_set_domain camo harbor ) >"${TMP}/v262-setdomain-camo.log" 2>&1 \
    && ( ensure_cf_for_feature() { CFG_ZONE_ID="zone-main"; CFG_CAMO_ZONE_ID="zone-main"; }
         cf_check_dns_conflicts() { :; }
         cf_upsert_domain_ips() { :; }
         cf_set_cdn_rules() { :; }
         cf_ensure_ssl_strict_for_proxied() { :; }
         ensure_acme() { :; }
         issue_certs() { printf 'issue\n' >> "${TMP}/v263-order"; }
         cert_reusable() { printf 'cert-ok\n' >> "${TMP}/v263-order"; }
         begin_change() { :; }
         install_traps() { :; }
         finish_change() { printf 'finish\n' >> "${TMP}/v263-order"; }
         cleanup_stale_acme_registrations() { printf 'cleanup\n' >> "${TMP}/v263-order"; }
         offer_test_nodes() { :; }
         print_client_info() { :; }
         cf_zone_id_for() { printf 'zone-%s' "$1"; }
         cf_delete_domain_records() { printf 'delete-old\n' >> "${TMP}/v263-order"; printf '%s %s\n' "$1" "$2" >> "${TMP}/v262-old-dns-deleted"; }
         ASSUME_YES=1 cmd_set_domain cdn cdnnew ) >"${TMP}/v262-setdomain-cdn.log" 2>&1; then
    if grep -qx 'zone-main www.example.com' "${TMP}/v262-old-dns-deleted" \
        && grep -qx 'zone-main cdn.example.com' "${TMP}/v262-old-dns-deleted" \
        && grep -q '旧域名 www.example.com 的 DNS 记录与旧证书登记已删除' "${TMP}/v262-setdomain-camo.log" \
        && grep -q '旧域名 cdn.example.com 的 DNS 记录与旧证书登记已删除' "${TMP}/v262-setdomain-cdn.log" \
        && ! grep -qi '手动删除\|手动清理' "${TMP}/v262-setdomain-camo.log" "${TMP}/v262-setdomain-cdn.log"; then
        ok "v2.6.2 改伪装/CDN域名直接删旧DNS不提示手动删"
    else bad "v2.6.2 改域名删旧DNS: deleted=$(cat "${TMP}/v262-old-dns-deleted" 2>/dev/null) log=$(cat "${TMP}/v262-setdomain-camo.log" "${TMP}/v262-setdomain-cdn.log")"; fi
else bad "v2.6.2 cmd_set_domain应成功: $(cat "${TMP}/v262-setdomain-camo.log" "${TMP}/v262-setdomain-cdn.log" 2>/dev/null)"; fi
# v2.6.3 改域名顺序：签新证→确认生效→服务正常(finish)→删旧→清登记
if [ "$(tr '\n' ' ' < "${TMP}/v263-order")" = "issue cert-ok finish delete-old cleanup issue cert-ok finish delete-old cleanup " ]; then
    ok "v2.6.3 改域名先新证生效服务正常后删旧"
else bad "v2.6.3 改域名顺序: $(cat "${TMP}/v263-order" 2>/dev/null)"; fi
# v2.6.3 新证未生效不删旧数据
rm -f "${TMP}/v263-order"
if ( ensure_cf_for_feature() { CFG_ZONE_ID="zone-main"; CFG_CAMO_ZONE_ID="zone-main"; }
     cf_check_dns_conflicts() { :; }
     cf_upsert_domain_ips() { :; }
     cf_ensure_ssl_strict_for_proxied() { :; }
     ensure_acme() { :; }
     issue_certs() { :; }
     cert_reusable() { return 1; }
     begin_change() { :; }
     install_traps() { :; }
     finish_change() { printf 'finish\n' >> "${TMP}/v263-order"; }
     print_client_info() { :; }
     cf_delete_domain_records() { printf 'delete-old\n' >> "${TMP}/v263-order"; }
     ASSUME_YES=1 cmd_set_domain camo harbor2 ) >"${TMP}/v263-setdomain-fail.log" 2>&1; then
    bad "v2.6.3 新证未生效应失败"
else
    if [ ! -s "${TMP}/v263-order" ] \
        && grep -q '新证书未生效.*旧数据未删' "${TMP}/v263-setdomain-fail.log"; then
        ok "v2.6.3 新证未生效不删旧数据"
    else bad "v2.6.3 新证未生效: order=$(cat "${TMP}/v263-order" 2>/dev/null) log=$(cat "${TMP}/v263-setdomain-fail.log")"; fi
fi

# 20) 重置单出站不连带共享轮换/其它出站
read_env_file
P2_DIRECT_PW="$(cred_field direct anytls_password)"
P2_RELAY_PW="$(cred_field relay-p2 anytls_password)"
cmd_reset_credentials anytls relay-p2 >/dev/null 2>&1
read_env_file
if [ "$(cred_field relay-p2 anytls_password)" != "${P2_RELAY_PW}" ] \
    && [ "$(cred_field direct anytls_password)" = "${P2_DIRECT_PW}" ] \
    && [ "${CFG_REALITY_PRIVATE_KEY}" = "p2-priv" ] \
    && [ "${CFG_HY2_OBFS_PASSWORD}" = "p2-obfs-pw" ] \
    && [ "${CFG_SS_SERVER_PSK}" = "cDJwc2VydmVycHNr" ]; then
    ok "重置单出站不连带共享轮换"
else
    bad "重置单出站连带: priv=${CFG_REALITY_PRIVATE_KEY} obfs=${CFG_HY2_OBFS_PASSWORD}"
fi
cmd_reset_credentials all relay-p2 >/dev/null 2>&1
read_env_file
[ "${CFG_REALITY_PRIVATE_KEY}" = "p2-priv" ] \
    && ok "reset all带出站名仍不轮换共享密钥" || bad "reset all单出站轮换了共享密钥"
if (cmd_reset_credentials cdn relay-p2) >"${TMP}/p2-reset.log" 2>&1; then
    bad "重置未绑定协议应拒绝"
elif grep -q '未绑定协议' "${TMP}/p2-reset.log"; then
    ok "重置未绑定协议拒绝"
else
    bad "重置未绑定: $(cat "${TMP}/p2-reset.log")"
fi
# 不带出站名才轮换共享
cmd_reset_credentials reality >/dev/null 2>&1
read_env_file
[ "${CFG_REALITY_PRIVATE_KEY}" = "new-priv" ] \
    && ok "不带出站名轮换Reality共享密钥" || bad "共享轮换: ${CFG_REALITY_PRIVATE_KEY}"
CFG_REALITY_PRIVATE_KEY="p2-priv"; CFG_REALITY_PUBLIC_KEY="p2-pub"; write_env_file

# 21) 版本单调：ahead / sing-box 拒绝降级
[ "$(update_state_for 2.0.0 1.0.0)" = "ahead" ] \
    && ok "update_state_for ahead不降级" || bad "update_state_for ahead"
UPD_SINGBOX_LATEST=""
P2_UPD_OUT="$(
    github_latest_tag() { printf '1.0.0'; }
    download_singbox() { touch "${TMP}/p2-download-called"; }
    cmd_update_singbox 2>&1
)"
if [ ! -e "${TMP}/p2-download-called" ] \
    && grep -q '拒绝降级' <<< "${P2_UPD_OUT}"; then
    ok "sing-box源版本旧拒绝降级不下载"
else
    bad "sing-box降级: ${P2_UPD_OUT}"
fi
P2_UPD_OUT="$(
    github_latest_tag() { printf '9.9.9'; }
    download_singbox() { DOWNLOADED_VERSION="1.0.0"; printf 'x' > "$2"; }
    cmd_update_singbox 2>&1
)"
grep -q '拒绝降级' <<< "${P2_UPD_OUT}" \
    && ok "sing-box下载版本旧拒绝替换" || bad "sing-box下载降级: ${P2_UPD_OUT}"
UPD_SINGBOX_LATEST=""
# 21) 纯中转不更新 nginx
CFG_FEATURES="ss2022"; write_env_file
if (cmd_update_nginx) >"${TMP}/p2-nginx.log" 2>&1; then
    bad "纯中转update-nginx应拒绝"
elif grep -q '不需要 nginx' "${TMP}/p2-nginx.log"; then
    ok "纯中转不更新系统nginx"
else
    bad "纯中转nginx: $(cat "${TMP}/p2-nginx.log")"
fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file
# 21) nginx 缺 stream 模块补装
mkdir -p "${TMP}/p2bin"
cat > "${TMP}/p2bin/apt-get" <<EOF
#!/bin/sh
echo "apt-get \$*" >> "${TMP}/p2-apt.log"
touch "${TMP}/p2-stream-ok"
exit 0
EOF
cat > "${TMP}/p2bin/apt-cache" <<'EOF'
#!/bin/sh
printf 'nginx:\n  Candidate: 1.26.0-1\n'
EOF
cat > "${TMP}/p2bin/dpkg-query" <<'EOF'
#!/bin/sh
printf 'install ok installed 1.24.0-1'
EOF
chmod +x "${TMP}/p2bin/apt-get" "${TMP}/p2bin/apt-cache" "${TMP}/p2bin/dpkg-query"
rm -f "${TMP}/p2-stream-ok" "${TMP}/p2-apt.log" "${NGINX_CONF}"
P2_SAVED_STREAM="$(declare -f nginx_stream_module_line)"
nginx_stream_module_line() {
    [ -f "${TMP}/p2-stream-ok" ] && printf '# stream ok' || return 1
}
( PATH="${TMP}/p2bin:${PATH}" cmd_update_nginx skip-apt-update ) \
    >"${TMP}/p2-nginx2.log" 2>&1
P2_NGINX_RC=$?
eval "${P2_SAVED_STREAM}"
if [ "${P2_NGINX_RC}" -eq 0 ] \
    && grep -q 'apt-get install -y nginx libnginx-mod-stream' "${TMP}/p2-apt.log" \
    && ! grep -q 'only-upgrade' "${TMP}/p2-apt.log"; then
    ok "nginx缺stream模块补装"
else
    bad "nginx补stream: rc=${P2_NGINX_RC} $(cat "${TMP}/p2-nginx2.log") apt=$(cat "${TMP}/p2-apt.log" 2>/dev/null)"
fi
# 21) 状态版本不兼容拒绝读写
write_env_file
cp -a "${ENV_PATH}" "${TMP}/p2-env-good"
sed -i 's/^STATE_VERSION=.*/STATE_VERSION=99/' "${ENV_PATH}"
if read_env_file soft >/dev/null 2>&1; then
    bad "STATE_VERSION过新soft读应失败"
else
    ok "STATE_VERSION过新拒绝读(soft)"
fi
if (read_env_file) >/dev/null 2>&1; then
    bad "STATE_VERSION过新应die"
else
    ok "STATE_VERSION过新拒绝读(die)"
fi
if write_env_file >/dev/null 2>&1; then
    bad "STATE_VERSION过新应拒绝写"
else
    ok "STATE_VERSION过新拒绝写入"
fi
grep -q '^STATE_VERSION=99' "${ENV_PATH}" \
    && ok "拒绝写入后状态文件未被改" || bad "状态文件被旧脚本改写"
cp -a "${TMP}/p2-env-good" "${ENV_PATH}"
sed -i 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION=99.0.0/' "${ENV_PATH}"
if write_env_file >/dev/null 2>&1; then
    bad "新脚本状态应拒绝旧脚本写"
else
    ok "新脚本写入的状态拒绝旧脚本覆盖"
fi
cp -a "${TMP}/p2-env-good" "${ENV_PATH}"
read_env_file
# 21) 迁移由新脚本子进程执行
if grep -q '__migrate-state' <<< "$(sed -n '/^cmd_update_script/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && ! grep -qE '^[[:space:]]+migrate_state$' <<< "$(sed -n '/^cmd_update_script/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "脚本更新迁移走新脚本子进程"
else
    bad "迁移子进程"
fi
sed -i 's/^STATE_VERSION=.*/STATE_VERSION=1/' "${ENV_PATH}"
if SINGBOX_LITE_MIGRATE=1 SINGBOX_LITE_PREFIX="${SINGBOX_LITE_PREFIX}" \
        bash "${SCRIPT_DIR}/install.sh" __migrate-state >/dev/null 2>&1 \
    && grep -q "^STATE_VERSION=${STATE_VERSION}$" "${ENV_PATH}"; then
    ok "__migrate-state子进程迁移状态版本"
else
    bad "__migrate-state迁移"
fi
read_env_file

# 22) 卸载 CF 范围按保留标记 + Token 失效降级
CFG_FEATURES="ss2022"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_SSL_CHANGED=1; CFG_SSL_ORIGINAL="full"
if cf_cleanup_scope_needed; then
    ok "禁用证书功能后CF清理范围按保留标记"
else
    bad "CF清理范围标记"
fi
CFG_TOKEN="invalid-token-p2"
cf_cleanup_best_effort 1 1 1 >"${TMP}/p2-cf.out" 2>&1
P2_CF_RC=$?
if [ "${P2_CF_RC}" -eq 0 ] && [ -n "${CF_CLEANUP_PENDING}" ]; then
    ok "Token失效CF清理降级不卡卸载且记未删项"
else
    bad "CF降级: rc=${P2_CF_RC} pending=${CF_CLEANUP_PENDING}"
fi
CFG_TOKEN="test-token-dummy"; CFG_SSL_CHANGED=0; CFG_SSL_ORIGINAL=""
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file; read_env_file
# 22) repair 逐证书组校验：缺失/私钥不匹配/acme未注册
mkdir -p "${ACME_HOME}"
printf '#!/bin/sh\nexit 0\n' > "${ACME_HOME}/acme.sh"; chmod +x "${ACME_HOME}/acme.sh"
make_test_cert "${TMP}/p2-camo-cert.pem" "${TMP}/p2-camo-key.pem" 90 www.example.com
make_test_cert "${TMP}/p2-other-cert.pem" "${TMP}/p2-other-key.pem" 90 other.example.com
if cert_key_matches "${TMP}/p2-camo-cert.pem" "${TMP}/p2-camo-key.pem" \
    && ! cert_key_matches "${TMP}/p2-camo-cert.pem" "${TMP}/p2-other-key.pem"; then
    ok "cert_key_matches配对校验"
else
    bad "cert_key_matches"
fi
if cert_reusable "${TMP}/p2-camo-cert.pem" "${TMP}/p2-other-key.pem" "www.example.com"; then
    bad "私钥不匹配不应复用证书"
else
    ok "私钥不匹配不复用证书"
fi
rm -rf "${ACME_HOME}/www.example.com_ecc"
if cert_group_needs_repair camo "www.example.com" \
        "${TMP}/p2-camo-cert.pem" "${TMP}/p2-camo-key.pem"; then
    ok "acme未注册证书组需repair"
else
    bad "acme未注册应需repair"
fi
mkdir -p "${ACME_HOME}/www.example.com_ecc"
printf "Le_Domain='www.example.com'\n" \
    > "${ACME_HOME}/www.example.com_ecc/www.example.com.conf"
if cert_group_needs_repair camo "www.example.com" \
        "${TMP}/p2-camo-cert.pem" "${TMP}/p2-camo-key.pem"; then
    bad "健康证书组不应需repair"
else
    ok "健康证书组不需repair"
fi
if cert_group_needs_repair camo "www.example.com" \
        "${TMP}/nonexistent-cert.pem" "${TMP}/p2-camo-key.pem"; then
    ok "证书缺失组需repair"
else
    bad "证书缺失应需repair"
fi
if grep -q 'cert_groups' <<< "$(sed -n '/^cmd_repair/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && grep -q 'begin_change' <<< "$(sed -n '/^cmd_repair/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "repair逐证书组校验且事务内写入"
else
    bad "repair结构"
fi

# 23) 菜单动作持锁、空闲释放；lockdir fallback 清理/残留回收
p2_lock_probe() {
    if flock -n "${LOCK_PATH}" true 2>/dev/null; then
        printf 'free' > "${TMP}/p2-lock-state"
    else
        printf 'held' > "${TMP}/p2-lock-state"
    fi
}
menu_run p2_lock_probe >/dev/null 2>&1
if [ "$(cat "${TMP}/p2-lock-state")" = "held" ] \
    && [ "${LOCK_HELD}" -eq 0 ] \
    && flock -n "${LOCK_PATH}" true 2>/dev/null; then
    ok "菜单动作持锁空闲释放"
else
    bad "菜单锁: state=$(cat "${TMP}/p2-lock-state" 2>/dev/null) held=${LOCK_HELD}"
fi
mkdir -p "${TMP}/p2-nolock-bin"
for c in mkdir rm cat dirname rmdir mv sleep; do
    ln -sf "$(command -v "${c}")" "${TMP}/p2-nolock-bin/${c}"
done
rm -rf "${LOCK_PATH}.d"
( PATH="${TMP}/p2-nolock-bin"; install_traps; acquire_lock; \
  [ -d "${LOCK_PATH}.d" ] )
if [ ! -d "${LOCK_PATH}.d" ]; then
    ok "lockdir fallback退出统一清理"
else
    bad "lockdir fallback残留"
    rm -rf "${LOCK_PATH}.d"
fi
mkdir -p "${LOCK_PATH}.d"
printf '999999\n' > "${LOCK_PATH}.d/pid"
( PATH="${TMP}/p2-nolock-bin"; install_traps; acquire_lock )
if [ ! -d "${LOCK_PATH}.d" ]; then
    ok "lockdir残留死pid回收"
else
    bad "lockdir残留回收"
    rm -rf "${LOCK_PATH}.d"
fi

# 24) outbound JSON 危险字段
cat > "${TMP}/p2-danger.json" <<'EOF'
{"type":"vless","server":"192.168.1.5","server_port":443,"uuid":"123e4567-e89b-12d3-a456-426614174000",
 "detour":"direct","tls":{"enabled":true,"insecure":true,
 "certificate_path":"/etc/passwd"},"bogus_field":1}
EOF
P2_DANGERS="$(outbound_json_dangers "${TMP}/p2-danger.json")"
if grep -q 'detour' <<< "${P2_DANGERS}" \
    && grep -q 'tls.insecure' <<< "${P2_DANGERS}" \
    && grep -q 'certificate_path' <<< "${P2_DANGERS}" \
    && grep -q '私网' <<< "${P2_DANGERS}" \
    && grep -q '未知顶层字段 bogus_field' <<< "${P2_DANGERS}"; then
    ok "outbound危险字段逐项检出"
else
    bad "危险字段检出: ${P2_DANGERS}"
fi
if (ASSUME_YES=0 validate_outbound_json "${TMP}/p2-danger.json") \
        >"${TMP}/p2-danger.log" 2>&1 </dev/null; then
    bad "危险JSON非交互无--yes应拒绝"
elif grep -q -- '--yes 明示确认' "${TMP}/p2-danger.log"; then
    ok "危险JSON非交互无--yes拒绝"
else
    bad "危险JSON拒绝文案: $(cat "${TMP}/p2-danger.log")"
fi
DANGER_CONFIRMED_HASHES=" "
if (ASSUME_YES=1 validate_outbound_json "${TMP}/p2-danger.json") \
        >"${TMP}/p2-danger2.log" 2>&1 \
    && grep -q '已按 --yes 确认' "${TMP}/p2-danger2.log"; then
    ok "危险JSON --yes确认并明示"
else
    bad "危险JSON --yes: $(cat "${TMP}/p2-danger2.log")"
fi
[ -z "$(outbound_json_dangers "${TMP}/p2-relay.json")" ] \
    && ok "干净outbound JSON无危险误报" || bad "干净JSON误报: $(outbound_json_dangers "${TMP}/p2-relay.json")"
if is_private_ip 10.0.0.5 && is_private_ip 172.16.0.1 \
    && is_private_ip ::1 && is_private_ip fe80::1 \
    && ! is_private_ip 203.0.113.5 && ! is_private_ip 8.8.8.8; then
    ok "is_private_ip私网判断"
else
    bad "is_private_ip"
fi

# 25) nginx 日志权限 + CDN access_log off
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_CDN_PATH="/p2-secret-path"
write_nginx_config "${TMP}/p2-nginx.conf"
if grep -q 'access_log off;' <<< "$(grep -A2 'location = /p2-secret-path' "${TMP}/p2-nginx.conf")"; then
    ok "CDN秘密路径access_log off"
else
    bad "CDN access_log off"
fi
mkdir -p "${LOG_DIR}"
printf 'log\n' > "${LOG_DIR}/nginx-access.log"
chmod 755 "${LOG_DIR}"; chmod 644 "${LOG_DIR}/nginx-access.log"
ensure_log_perms
if [ "$(stat -c '%a' "${LOG_DIR}")" = "750" ] \
    && [ "$(stat -c '%a' "${LOG_DIR}/nginx-access.log")" = "640" ]; then
    ok "nginx日志目录750文件640"
else
    bad "日志权限: dir=$(stat -c '%a' "${LOG_DIR}") file=$(stat -c '%a' "${LOG_DIR}/nginx-access.log")"
fi
write_units
grep -q 'su root www-data' "${LOGROTATE_PATH}" \
    && grep -q 'create 640 root www-data' "${LOGROTATE_PATH}" \
    && ok "logrotate su/create 640" || bad "logrotate权限"

# 26) 是/否输入严格化
P2_YN_OUT="$(printf 'junk\ny\n' | ask_yes_no "q" n 2>&1)"
P2_YN_RC=$?
if [ "${P2_YN_RC}" -eq 0 ] \
    && grep -q '请输入 y 或 n' <<< "${P2_YN_OUT}"; then
    ok "ask_yes_no非法输入重问"
else
    bad "ask重问: rc=${P2_YN_RC} ${P2_YN_OUT}"
fi
printf 'junk\nno\n' | ask_yes_no "q" y >/dev/null 2>&1
[ $? -eq 1 ] && ok "ask_yes_no junk后no" || bad "ask junk/no"
printf '' | ask_yes_no "q" y >/dev/null 2>&1
[ $? -eq 2 ] && ok "ask_yes_no EOF不按默认y取消" || bad "ask EOF默认"
printf '\n' | ask_yes_no "q" y >/dev/null 2>&1
[ $? -eq 0 ] && ok "ask_yes_no回车取默认y" || bad "ask回车默认"
printf 'YES\n' | ask_yes_no "q" n >/dev/null 2>&1
[ $? -eq 0 ] && ok "ask_yes_no YES接受" || bad "ask YES"
if grep -q '请输入 y 或 n' <<< "$(sed -n '/^confirm()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "confirm非法输入重问"
else
    bad "confirm重问"
fi

# ---- P3 审查修复回归（27 输入校验 / 28 README同步 / 29 小项） ----
# 27) 端口规范化: 0443 == 443
[ "$(normalize_port 0443)" = "443" ] && [ "$(normalize_port 00080)" = "80" ] \
    && ok "P3 normalize_port去前导零" || bad "P3 normalize_port"
reset_cfg; CFG_FEATURES="reality,anytls,camo"; CFG_PORT=0443; CFG_ANYTLS_PORT=443
CFG_CAMO_DOMAIN="www.example.com"; CFG_REALITY_TARGET="www.microsoft.com"
if port_model_error >/dev/null 2>&1; then
    bad "P3 0443与443应判冲突"
else
    ok "P3 端口0443与443字符串比较冲突检出"
fi
[ "${CFG_PORT}" = "443" ] && ok "P3 port_model规范化CFG端口" || bad "P3 CFG端口规范化: ${CFG_PORT}"
# 主机名 label 级
if validate_hostname "localhost"; then bad "P3 单标签主机名应拒绝"; else ok "P3 主机名单标签拒绝"; fi
if validate_hostname "com"; then bad "P3 单标签com应拒绝"; else ok "P3 主机名com拒绝"; fi
LONG_LABEL="$(printf 'a%.0s' $(seq 1 64))"
if validate_hostname "${LONG_LABEL}.example.com"; then bad "P3 超63label应拒绝"; else ok "P3 主机名label超63拒绝"; fi
if validate_hostname "www.-bad.com" || validate_hostname "www.bad-.com"; then
    bad "P3 label连字符开头结尾应拒绝"
else ok "P3 主机名label连字符边缘拒绝"; fi
check "P3 合法主机名通过" validate_hostname "www.example.com"
if validate_prefix "-bad" || validate_prefix "bad-" || validate_prefix "${LONG_LABEL}"; then
    bad "P3 前缀label校验应拒绝"
else ok "P3 前缀label级校验"; fi
# IPv6 真解析
for bad6 in "1::2::3" "1:2:3" "12345::1" ":1:2:3:4:5:6:7:8" "1:2:3:4:5:6:7:8:9" "::ffff:999.1.1.1" "fe80::1%eth0"; do
    if validate_ipv6 "${bad6}"; then bad "P3 IPv6应拒绝 ${bad6}"; else ok "P3 IPv6拒绝 ${bad6}"; fi
done
for good6 in "::" "::1" "2001:db8::1" "1:2:3:4:5:6:7:8" "::ffff:192.0.2.1"; do
    check "P3 IPv6合法 ${good6}" validate_ipv6 "${good6}"
done
# 证书 SAN 精确 + 生效期
make_test_cert "${TMP}/p3-cert.pem" "${TMP}/p3-cert-key.pem" 90 www.example.com www.example.com,cdn.example.com
check "P3 证书SAN精确相等可复用" cert_reusable "${TMP}/p3-cert.pem" "${TMP}/p3-cert-key.pem" "cdn.example.com,www.example.com"
if cert_reusable "${TMP}/p3-cert.pem" "${TMP}/p3-cert-key.pem" "www.example.com"; then
    bad "P3 证书SAN超集应不复用"
else ok "P3 证书SAN超集不复用(分主域名隔离)"; fi
if ( date() { if [ "$1" = "+%s" ]; then printf '0'; else command date "$@"; fi; }
     cert_reusable "${TMP}/p3-cert.pem" "${TMP}/p3-cert-key.pem" "www.example.com,cdn.example.com" ); then
    bad "P3 证书未生效应不复用"
else ok "P3 证书生效期校验"; fi
grep -q 'grep -qxF' "${SCRIPT_DIR}/install.sh" \
    && ok "P3 域名固定字符串匹配(grep -F)" || bad "P3 grep -F"
# 枚举大小写
reset_cfg; CFG_FEATURES="ss2022"; CFG_SS_PORT=23456
P3_YAML_OUT="$(print_client_info YAML 2>&1)"
grep -q '未知显示模式' <<< "${P3_YAML_OUT}" \
    && bad "P3 show YAML大写应接受" || ok "P3 枚举大小写统一(show YAML)"
# 协议多选混入未知编号整组重问
reset_cfg
P3_FEAT_OUT="$(printf '1 9\n2\n' | prompt_features_interactive 2>&1)"
if grep -q '本组选择已作废' <<< "${P3_FEAT_OUT}"; then
    ok "P3 协议多选未知编号整组重问"
else bad "P3 协议多选重问: ${P3_FEAT_OUT}"; fi
# 28) 状态摘要已禁用域名/纯SS2022主端口
reset_cfg; CFG_FEATURES="ss2022"; CFG_SS_PORT=23456; CFG_PORT=443
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_PUBLIC_IPV4="203.0.113.10"
P3_STATUS="$(status_summary 2>/dev/null)"
if grep -q '伪装域名\|CDN 域名\|主端口' <<< "${P3_STATUS}"; then
    bad "P3 状态摘要不应显示已禁用域名/纯SS主端口: ${P3_STATUS}"
else ok "P3 状态摘要隐藏已禁用域名与纯SS主端口"; fi
grep -q 'SS2022 端口: 23456' <<< "${P3_STATUS}" \
    && ok "P3 状态摘要显示SS2022端口" || bad "P3 状态SS端口"
# test-nodes 无公网IP不测127
P3_TN_OUT="$(CFG_PUBLIC_IPV4=""; CFG_PUBLIC_IPV6=""; test_nodes_run 2>&1)"
if grep -q '无公网 IP 记录，跳过' <<< "${P3_TN_OUT}" \
    && ! grep -q '127.0.0.1.*通' <<< "${P3_TN_OUT}"; then
    ok "P3 test-nodes无公网IP跳过不测127"
else bad "P3 test-nodes无IP: ${P3_TN_OUT}"; fi
# README/菜单同步静态检查
for pat in '健康自检（doctor）' '节点连通性自测' '查看日志' \
           'show yaml' '注册失败不阻断' '主端口（默认 443）' \
           '已存中转可在出站管理改名' \
           '中转机同样全功能安装' '80 跳转' 'DDNS：定时器每 5 分钟'; do
    grep -qF "${pat}" "${SCRIPT_DIR}/README.md" \
        && ok "P3 README同步: ${pat}" || bad "P3 README缺: ${pat}"
done
grep -q 'ss/socks/http/vless/vmess/trojan/hy2/tuic/anytls' "${SCRIPT_DIR}/install.sh" \
    && ok "P3 出站提示列全类型" || bad "P3 出站提示类型"
grep -q '1) 增加协议' "${SCRIPT_DIR}/install.sh" \
    && grep -q "'1) 添加出站'" "${SCRIPT_DIR}/install.sh" \
    && grep -q "'4) 改绑定（仅中转出站）'" "${SCRIPT_DIR}/install.sh" \
    && ok "P3 修改菜单增删协议/出站编号化" || bad "P3 菜单编号化"
grep -q 'cert_reissue_needed' "${SCRIPT_DIR}/install.sh" \
    && ok "P3 启用协议重签警告按需" || bad "P3 重签警告"
# 29) CDN 防火墙提示
reset_cfg; CFG_FEATURES="cdn,camo"; CFG_PORT=443; CFG_CDN_ORIGIN_PORT=23456
P3_FW="$(firewall_reminder 2>&1)"
grep -q 'CDN 回源端口全网开放' <<< "${P3_FW}" \
    && grep -q '秘密 WS 路径' <<< "${P3_FW}" \
    && ! grep -q '只放行 CF IP 段' <<< "${P3_FW}" \
    && ok "v2.6.0 CDN回源全网开放+秘密路径说明" || bad "v2.6.0 CDN防火墙说明"
# CDN 私钥属主不过宽
reset_cfg; CFG_FEATURES="anytls,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.org"
CFG_CAMO_DOMAIN="www.example.org"; CFG_CDN_DOMAIN="cdn.example.com"
if key_needs_service_user "${KEY_PATH}"; then
    bad "P3 CDN私钥不应归服务用户"
else ok "P3 CDN私钥保持root"; fi
check "P3 伪装私钥归服务用户" key_needs_service_user "${CAMO_KEY_PATH}"
grep -q 'chown root:root' <<< "$(cert_reload_cmd "${KEY_PATH}")" \
    && ok "P3 CDN私钥续期收回root" || bad "P3 CDN私钥reload属主"
# unit 沙箱
write_units
for u in singbox-lite-nginx.service singbox-lite-ddns.service singbox-lite-renew.service; do
    if grep -q 'ProtectSystem=strict' "${UNIT_DIR}/${u}" \
        && grep -q 'ReadWritePaths=' "${UNIT_DIR}/${u}" \
        && grep -q 'PrivateDevices=true' "${UNIT_DIR}/${u}"; then
        ok "P3 unit沙箱 ${u}"
    else bad "P3 unit沙箱 ${u}"; fi
done
# Token 字符集
check "P3 Token合法字符集" validate_cf_token "abc_DEF-123.xyz~"
if validate_cf_token 'bad"token' || validate_cf_token 'bad token' \
    || validate_cf_token "$(printf 'bad\ntoken')"; then
    bad "P3 Token非法字符应拒绝"
else ok "P3 Token拼curl配置字符集校验"; fi
if (CFG_TOKEN='bad"injection'; cf_api_raw GET /zones) >/dev/null 2>&1; then
    bad "P3 cf_api_raw应拒绝注入Token"
else ok "P3 cf_api_raw拒绝注入Token"; fi
# 目录权限 repair 复核
mkdir -p "${ETC_DIR}" "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
chmod 755 "${ETC_DIR}" "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
reset_cfg; CFG_FEATURES="ss2022"
ensure_dir_perms
if [ "$(stat -c '%a' "${OUTBOUNDS_DIR}")" = "700" ] \
    && [ "$(stat -c '%a' "${CREDENTIALS_DIR}")" = "700" ]; then
    ok "P3 目录权限复核收紧"
else bad "P3 目录权限: $(stat -c '%a' "${OUTBOUNDS_DIR}")"; fi
# 预存目录标记删除
mkdir -p "${TMP}/p3-foreign/singbox-lite"
printf 'keep\n' > "${TMP}/p3-foreign/singbox-lite/foreign.txt"
printf 'x\n' > "${TMP}/p3-foreign/singbox-lite/index.html"
remove_managed_dir "${TMP}/p3-foreign/singbox-lite" index.html >/dev/null 2>&1
if [ -f "${TMP}/p3-foreign/singbox-lite/foreign.txt" ] \
    && [ ! -e "${TMP}/p3-foreign/singbox-lite/index.html" ]; then
    ok "P3 预存目录只删脚本文件保留外来文件"
else bad "P3 预存目录删除"; fi
ensure_managed_dir "${TMP}/p3-managed/singbox-lite"
printf 'x\n' > "${TMP}/p3-managed/singbox-lite/index.html"
remove_managed_dir "${TMP}/p3-managed/singbox-lite" index.html
[ ! -d "${TMP}/p3-managed/singbox-lite" ] \
    && ok "P3 带标记目录整体删除" || bad "P3 带标记目录删除"
# 规则 ref 唯一化 + 分页
P3_REF_A="$(SINGBOX_LITE_MACHINE_ID=machine-a cf_rule_ref origin)"
P3_REF_B="$(SINGBOX_LITE_MACHINE_ID=machine-b cf_rule_ref origin)"
if [ "${P3_REF_A}" != "${P3_REF_B}" ] \
    && [ "${P3_REF_A}" = "$(SINGBOX_LITE_MACHINE_ID=machine-a cf_rule_ref origin)" ]; then
    ok "P3 规则ref机器唯一且稳定"
else bad "P3 规则ref: ${P3_REF_A} ${P3_REF_B}"; fi
P3_PAGE_COUNT="$(
    cf_api_raw() {
        case "$2" in
            *page=1*) jq -cn '{success:true,result:[range(50)|{id:("rs"+tostring),phase:"x",kind:"zone"}]}' ;;
            *page=2*) jq -cn '{success:true,result:[{id:"rs-last",phase:"http_request_origin",kind:"zone"}]}' ;;
            *) return 1 ;;
        esac
    }
    cf_list_rulesets zone123 | jq 'length'
)"
[ "${P3_PAGE_COUNT}" = "51" ] && ok "P3 rulesets分页拉完" || bad "P3 rulesets分页: ${P3_PAGE_COUNT}"
# 探针 Cache/Settings Edit 验证（mock 全权限 + 已有 cache ruleset 时不报未核实）
CFG_TOKEN="test-token-dummy"
if cf_probe_zone zone123 1; then
    case "${CF_OPTIONAL_MISSING}" in
        *"Zone Settings Edit"*) bad "P3 探针Settings Edit误报: ${CF_OPTIONAL_MISSING}" ;;
        *) ok "P3 探针Cache/Settings验Edit(全权限通过)" ;;
    esac
else bad "P3 探针全权限应通过: ${CF_MISSING_PERMISSIONS}"; fi
# WARP 凭据字段/空域名/ZT凭据拒绝
mkdir -p "${ETC_DIR}"
WG_PRIV="$(openssl rand -base64 32 | tr -d '\n')"
WG_PEER="$(openssl rand -base64 32 | tr -d '\n')"
jq -cn --arg priv "${WG_PRIV}" --arg peer "${WG_PEER}" \
    '{mode:"free",private_key:$priv,peer_public_key:$peer,
      endpoint_address:"engage.cloudflareclient.com",endpoint_port:2408,
      addresses:["172.16.0.2/32"],reserved:[1,2,3],mtu:1280}' > "${WARP_CRED_PATH}"
check "P3 WARP合法凭据通过" warp_cred_valid
jq '.mode="zero-trust"' "${WARP_CRED_PATH}" > "${TMP}/p3-warp-zt.json"
cp "${TMP}/p3-warp-zt.json" "${WARP_CRED_PATH}"
if warp_cred_valid; then bad "v2.6.0 ZT凭据应拒绝"
else ok "v2.6.0 ZT凭据不合法不生效"; fi
jq '.endpoint_port=99999' "${WARP_CRED_PATH}" > "${TMP}/p3-warp-bad.json"
cp "${TMP}/p3-warp-bad.json" "${WARP_CRED_PATH}"
if warp_cred_valid; then bad "P3 WARP坏端口凭据应拒绝"; else ok "P3 WARP凭据字段校验"; fi
jq -cn --arg priv "${WG_PRIV}" --arg peer "${WG_PEER}" \
    '{mode:"free",private_key:$priv,peer_public_key:$peer,
      endpoint_address:"engage.cloudflareclient.com",endpoint_port:2408,
      addresses:["172.16.0.2/32"],reserved:[1,2,3],mtu:1280}' > "${WARP_CRED_PATH}"
reset_cfg; CFG_WARP_ENABLED=1; CFG_WARP_READY=1; CFG_WARP_MODE="free"; CFG_WARP_DOMAINS=""
if warp_active; then bad "P3 WARP域名为空不应active"; else ok "P3 WARP域名为空不全量走WARP"; fi
CFG_WARP_DOMAINS="*.example.com"
check "P3 WARP有域名active" warp_active
if grep -qE 'warp_zt|cloudflareaccess|CF-Access|warp_extract_jwt' "${SCRIPT_DIR}/install.sh"; then
    bad "v2.6.0 ZT登录代码应已移除"
else ok "v2.6.0 ZT登录/OTP/token代码已移除"; fi
# json_escape C0
P3_JSON="\"$(json_escape "$(printf 'a\x01\x08\x0c\x1fb')")\""
if printf '%s' "${P3_JSON}" | jq -e . >/dev/null 2>&1 \
    && grep -q 'u0001' <<< "${P3_JSON}" \
    && grep -q 'u001f' <<< "${P3_JSON}"; then
    ok "P3 json_escape补C0控制字符"
else bad "P3 json_escape: ${P3_JSON}"; fi
# 版本
grep -q 'SCRIPT_VERSION="2.8.24"' "${SCRIPT_DIR}/install.sh" \
    && grep -q '当前版本 v2.8.24' "${SCRIPT_DIR}/README.md" \
    && ok "版本bump 2.8.24" || bad "P3 版本bump"


# ---- P1 第二轮回归 ----
# 1) 普通卸载清全部受管子目录（含 outbounds/credentials）
UN2_TMP="${TMP}/uninstall2-prefix"
mkdir -p "${UN2_TMP}/opt/singbox-lite/bin" "${UN2_TMP}/opt/singbox-lite/acme" \
         "${UN2_TMP}/etc/singbox-lite/outbounds" \
         "${UN2_TMP}/etc/singbox-lite/credentials" \
         "${UN2_TMP}/etc/systemd/system" "${UN2_TMP}/etc/logrotate.d" \
         "${UN2_TMP}/run" "${UN2_TMP}/var/www/singbox-lite" \
         "${UN2_TMP}/var/log/singbox-lite" "${UN2_TMP}/var/cache/singbox-lite" \
         "${UN2_TMP}/usr/local/bin"
make_test_cert "${UN2_TMP}/etc/singbox-lite/cert.pem" \
    "${UN2_TMP}/etc/singbox-lite/key.pem" 90 www.example.com
printf '{}' > "${UN2_TMP}/etc/singbox-lite/config.json"
printf '{"type":"socks"}' > "${UN2_TMP}/etc/singbox-lite/outbounds/relay.json"
printf '{"uuid":"x"}' > "${UN2_TMP}/etc/singbox-lite/credentials/direct.json"
printf 'bin' > "${UN2_TMP}/opt/singbox-lite/bin/sing-box"
printf 'acme' > "${UN2_TMP}/opt/singbox-lite/acme/account.conf"
printf 'unit' > "${UN2_TMP}/etc/systemd/system/singbox-lite.service"
printf 'lr' > "${UN2_TMP}/etc/logrotate.d/singbox-lite"
printf 'sc' > "${UN2_TMP}/usr/local/bin/singbox"
printf 'web' > "${UN2_TMP}/var/www/singbox-lite/notice.html"
printf 'log' > "${UN2_TMP}/var/log/singbox-lite/nginx-access.log"
bash "${TMP}/uninstall-driver.sh" "${UN2_TMP}" "${SCRIPT_DIR}" 0 \
    >"${TMP}/uninstall2.log" 2>&1
UN2_RC=$?
if [ "${UN2_RC}" -eq 0 ] \
    && [ ! -e "${UN2_TMP}/etc/singbox-lite" ] \
    && [ ! -e "${UN2_TMP}/opt/singbox-lite" ] \
    && [ ! -e "${UN2_TMP}/var/www/singbox-lite" ] \
    && [ ! -e "${UN2_TMP}/var/log/singbox-lite" ] \
    && [ ! -e "${UN2_TMP}/etc/systemd/system/singbox-lite.service" ] \
    && [ ! -e "${UN2_TMP}/usr/local/bin/singbox" ] \
    && [ -f "${UN2_TMP}/root/singbox-lite-cert-backup/cert.pem" ]; then
    ok "P1普通卸载清outbounds/credentials等全部受管目录"
else
    bad "P1普通卸载: rc=${UN2_RC} log=$(cat "${TMP}/uninstall2.log")"
fi
# 白名单外路径仍拒绝
mkdir -p "${TMP}/p1-evil"
printf 'x' > "${TMP}/p1-evil/keep.txt"
if remove_managed_dir "${TMP}/p1-evil" keep.txt >/dev/null 2>&1; then
    bad "P1白名单外目录应拒绝删除"
elif [ -f "${TMP}/p1-evil/keep.txt" ]; then
    ok "P1白名单外目录拒绝删除"
else bad "P1白名单外目录文件被删"; fi

# 2) acme 旧注册清理 + 逐组显式续期 + 未到期跳过
CFG_FEATURES="anytls,camo,cdn"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_TOKEN="test-token"
mkdir -p "${ETC_DIR}" "${ACME_HOME}"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com www.example.com,cdn.example.com
# 重装记录型 mock acme（前文 repair 测试已覆盖为 exit 0 版）
cat > "${ACME_HOME}/acme.sh" <<MOCKACME2
#!/bin/sh
printf '%s\n' "\$*" >> "${TMP}/acme-mock.log"
case " \$* " in
    *" --issue "*) exit 1 ;;
    *" --renew "*)
        [ -f "${TMP}/acme-renew-skip" ] && exit 2
        exit 0 ;;
    *" --install-cert "*)
        _d=""; _fc=""; _kf=""; _home=""
        while [ \$# -gt 0 ]; do
            case "\$1" in
                -d) _d="\$2"; shift 2 ;;
                --fullchain-file) _fc="\$2"; shift 2 ;;
                --key-file) _kf="\$2"; shift 2 ;;
                --home) _home="\$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        if [ -n "\$_d" ] && [ -n "\$_home" ]; then
            mkdir -p "\$_home/\${_d}_ecc"
            printf "Le_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
                "\$_fc" "\$_kf" >> "\$_home/\${_d}_ecc/\${_d}.conf"
        fi
        exit 0 ;;
esac
exit 0
MOCKACME2
chmod +x "${ACME_HOME}/acme.sh"
rm -rf "${ACME_HOME}/www.example.com_ecc" "${ACME_HOME}/old.example.com_ecc" \
       "${ACME_HOME}/other.example.com_ecc"
ASSUME_YES=1; issue_certs >/dev/null 2>&1; ASSUME_YES=0
mkdir -p "${ACME_HOME}/old.example.com_ecc" "${ACME_HOME}/other.example.com_ecc"
printf "Le_Domain='old.example.com'\nLe_Alt=''\nLe_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
    "${CERT_PATH}" "${KEY_PATH}" > "${ACME_HOME}/old.example.com_ecc/old.example.com.conf"
printf "Le_Domain='other.example.com'\nLe_Alt=''\nLe_RealFullChainPath='%s'\n" \
    "${TMP}/other-cert.pem" > "${ACME_HOME}/other.example.com_ecc/other.example.com.conf"
write_env_file
: > "${TMP}/acme-mock.log"
if (cmd_renew_cert) >"${TMP}/renew-stale.log" 2>&1 \
    && [ ! -d "${ACME_HOME}/old.example.com_ecc" ] \
    && [ -d "${ACME_HOME}/other.example.com_ecc" ] \
    && [ -d "${ACME_HOME}/www.example.com_ecc" ] \
    && grep -q -- '--renew -d www.example.com --ecc' "${TMP}/acme-mock.log" \
    && ! grep -q -- '--cron' "${TMP}/acme-mock.log" \
    && ! grep -q 'old.example.com' "${TMP}/acme-mock.log"; then
    ok "P1续期清旧acme注册保留外来注册且逐组显式续期"
else
    bad "P1续期清旧注册: log=$(cat "${TMP}/renew-stale.log") mock=$(cat "${TMP}/acme-mock.log")"
fi
# 未到期（acme 返回 2）不算失败
: > "${TMP}/acme-renew-skip"
if (cmd_renew_cert) >"${TMP}/renew-skip.log" 2>&1 \
    && grep -q '未到期' "${TMP}/renew-skip.log" \
    && grep -q '正常' "${RENEW_STATUS_PATH}"; then
    ok "P1续期未到期跳过不算失败"
else bad "P1续期未到期: $(cat "${TMP}/renew-skip.log")"; fi
rm -f "${TMP}/acme-renew-skip"
# 同首域名 alt 残留旧域名：注册判不一致、清理后记失败不覆盖
printf "Le_Alt='stale.example.com'\n" >> "${ACME_HOME}/www.example.com_ecc/www.example.com.conf"
# acme_conf_value 取首个 Le_Alt，须改原行模拟残留
sed -i "s/^Le_Alt=.*/Le_Alt='stale.example.com'/" \
    "${ACME_HOME}/www.example.com_ecc/www.example.com.conf"
if (cmd_renew_cert) >"${TMP}/renew-alt.log" 2>&1; then
    bad "P1 alt残留注册续期应失败"
elif [ ! -d "${ACME_HOME}/www.example.com_ecc" ] \
    && grep -q '失败' "${RENEW_STATUS_PATH}"; then
    ok "P1 alt残留旧注册被清理且续期记失败不覆盖现证书"
else bad "P1 alt残留: $(cat "${TMP}/renew-alt.log")"; fi
ASSUME_YES=1; issue_certs >/dev/null 2>&1; ASSUME_YES=0

# 4) 交互加出站：危险清单与 y/n 确认直达终端可见
printf '{"type":"socks","server":"192.168.1.1","server_port":1080,"detour":"direct","tls":{"insecure":true}}' \
    > "${TMP}/p1-danger.json"
cat > "${TMP}/prompt-ob-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
ASSUME_YES=0
if prompt_one_outbound; then
    printf 'PROMPT_OK name=%s type=%s\n' "${PROMPT_OB_NAME}" "${PROMPT_OB_TYPE}"
else
    printf 'PROMPT_SKIP\n'
fi
DRIVER
P1_OB_OUT="$(python3 - "${SINGBOX_LITE_PREFIX}" "${SCRIPT_DIR}" \
    "${TMP}/prompt-ob-driver.sh" "${TMP}/p1-danger.json" <<'PYEOF' 2>&1
import os, pty, sys, time, select
prefix, script_dir, driver, danger = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", driver, prefix, script_dir])
out = b""
def drain(secs):
    global out
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
drain(1.0)
os.write(fd, (danger + "\n").encode())
drain(1.0)
os.write(fd, b"y\n")
drain(1.0)
os.write(fd, b"relay-danger\n")
drain(1.0)
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass
sys.stdout.write(out.decode(errors="replace"))
PYEOF
)"
if grep -q 'detour' <<< "${P1_OB_OUT}" \
    && grep -q 'tls.insecure' <<< "${P1_OB_OUT}" \
    && grep -q '私网' <<< "${P1_OB_OUT}" \
    && grep -q '确认仍要使用这条出站' <<< "${P1_OB_OUT}" \
    && grep -q 'PROMPT_OK name=relay-danger type=socks' <<< "${P1_OB_OUT}"; then
    ok "P1交互出站危险清单与确认提示终端可见"
else
    bad "P1交互出站危险确认可见: ${P1_OB_OUT}"
fi
# 危险确认选 n：回到重输/跳过，不退出整个流程
P1_OB_OUT2="$(printf '%s\nn\n\n' "${TMP}/p1-danger.json" \
    | python3 - "${SINGBOX_LITE_PREFIX}" "${SCRIPT_DIR}" \
    "${TMP}/prompt-ob-driver.sh" "${TMP}/p1-danger.json" <<'PYEOF' 2>&1
import os, pty, sys, time, select
prefix, script_dir, driver, danger = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", driver, prefix, script_dir])
out = b""
def drain(secs):
    global out
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
drain(1.0)
os.write(fd, (danger + "\n").encode())
drain(1.0)
os.write(fd, b"n\n")
drain(1.0)
os.write(fd, b"\n")
drain(1.0)
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass
sys.stdout.write(out.decode(errors="replace"))
PYEOF
)"
if grep -q '危险字段未确认' <<< "${P1_OB_OUT2}" \
    && grep -q 'PROMPT_SKIP' <<< "${P1_OB_OUT2}"; then
    ok "P1危险确认选n回重输可跳过不退出"
else
    bad "P1危险确认选n: ${P1_OB_OUT2}"
fi

# 5) glob 不改写输入（敌对当前目录）+ 意向 glob 仍可用
mkdir -p "${TMP}/glob-cwd"
touch "${TMP}/glob-cwd/a.example.com" "${TMP}/glob-cwd/b.example.com" \
      "${TMP}/glob-cwd/reality" "${TMP}/glob-cwd/x.json"
mkdir -p "${OUTBOUNDS_DIR}"
printf '{}' > "${OUTBOUNDS_DIR}/globtest.json"
mkdir -p "${CERT_BACKUP_DIR}"
printf 'cert' > "${CERT_BACKUP_DIR}/cert.pem"
printf 'key' > "${CERT_BACKUP_DIR}/key.pem"
P1_GLOB_OUT="$(
    cd "${TMP}/glob-cwd" || exit 1
    printf 'warp=%s\n' "$(normalize_warp_domains '*.example.com')"
    printf 'query=%s\n' "$(query_param 'path=*.example.com&x=1' path)"
    printf 'feat=%s\n' "$(normalize_features 'reality,ss2022')"
    if validate_ipv4 '*.1.1.1'; then printf 'ipv4=bad\n'; else printf 'ipv4=rejected\n'; fi
    if (normalize_features '*') >/dev/null 2>&1; then printf 'star=bad\n'; else printf 'star=rejected\n'; fi
    printf 'obnames=%s\n' "$(outbound_names | tr '\n' ',')"
    printf 'backup=%s\n' "$(backup_cert_pairs | head -n 1 | cut -d'|' -f1)"
)"
rm -f "${OUTBOUNDS_DIR}/globtest.json"
if grep -qx 'warp=\*.example.com' <<< "${P1_GLOB_OUT}" \
    && grep -qx 'query=\*.example.com' <<< "${P1_GLOB_OUT}" \
    && grep -qx 'feat=reality,ss2022' <<< "${P1_GLOB_OUT}" \
    && grep -qx 'ipv4=rejected' <<< "${P1_GLOB_OUT}" \
    && grep -qx 'star=rejected' <<< "${P1_GLOB_OUT}" \
    && grep -q 'globtest' <<< "${P1_GLOB_OUT}" \
    && grep -q 'backup=.*cert.pem' <<< "${P1_GLOB_OUT}"; then
    ok "P1 glob不改写输入且意向glob仍可用"
else
    bad "P1 glob: ${P1_GLOB_OUT}"
fi

# 6) 快照 absent/present 对称：变更回滚 + 安装回滚
cat > "${TMP}/snapshot-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
systemctl() {
    case "$1" in
        is-enabled) printf 'disabled' ;;
        is-active) printf 'inactive' ;;
        *) return 0 ;;
    esac
}
firewall_backend() { printf ''; }
CFG_FIREWALL_RULES=""
mode="$3"
make_tmp
case "${mode}" in
    change-absent)
        begin_change
        mkdir -p "${ETC_DIR}/credentials" "${WEB_ROOT}" "${LOG_DIR}" \
                 "${CACHE_DIR}" "${OPT_DIR}/bin" "${ACME_HOME}" \
                 "${UNIT_DIR}" "$(dirname "${LOGROTATE_PATH}")" \
                 "$(dirname "${SHORTCUT_PATH}")"
        printf 'x' > "${ETC_DIR}/credentials/direct.json"
        printf 'x' > "${WEB_ROOT}/index.html"
        printf 'x' > "${BIN_PATH}"
        printf 'x' > "${OPT_DIR}/install.sh"
        printf 'x' > "${ACME_HOME}/account.conf"
        printf 'x' > "${UNIT_DIR}/singbox-lite.service"
        printf 'x' > "${LOGROTATE_PATH}"
        printf 'x' > "${SHORTCUT_PATH}"
        ensure_managed_dirs
        rollback_change >/dev/null 2>&1
        for p in "${ETC_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" \
                 "${OPT_DIR}" "${UNIT_DIR}/singbox-lite.service" \
                 "${LOGROTATE_PATH}" "${SHORTCUT_PATH}"; do
            [ -e "${p}" ] && { printf 'REMAINS %s\n' "${p}"; exit 1; }
        done
        printf 'CHANGE_ABSENT_OK\n' ;;
    change-present|install-present)
        mkdir -p "${ETC_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" \
                 "${OPT_DIR}/bin" "${ACME_HOME}" "${UNIT_DIR}" \
                 "$(dirname "${LOGROTATE_PATH}")" \
                 "$(dirname "${SHORTCUT_PATH}")"
        printf 'old-etc' > "${ETC_DIR}/marker"
        printf 'old-web' > "${WEB_ROOT}/index.html"
        printf 'old-log' > "${LOG_DIR}/keep.log"
        printf 'old-cache' > "${CACHE_DIR}/keep"
        printf 'old-bin' > "${BIN_PATH}"
        printf 'old-script' > "${OPT_DIR}/install.sh"
        printf 'old-acme' > "${ACME_HOME}/account.conf"
        printf 'old-unit' > "${UNIT_DIR}/singbox-lite.service"
        printf 'old-lr' > "${LOGROTATE_PATH}"
        printf 'old-shortcut' > "${SHORTCUT_PATH}"
        if [ "${mode}" = "change-present" ]; then
            begin_change
        else
            snapshot_install_preexisting
        fi
        mkdir -p "${ETC_DIR}/credentials"
        printf 'new' > "${ETC_DIR}/marker"
        printf 'new' > "${ETC_DIR}/credentials/direct.json"
        printf 'new' > "${WEB_ROOT}/index.html"
        printf 'new' > "${BIN_PATH}"
        printf 'new' > "${OPT_DIR}/install.sh"
        printf 'new' > "${ACME_HOME}/account.conf"
        printf 'new' > "${UNIT_DIR}/singbox-lite.service"
        printf 'new' > "${LOGROTATE_PATH}"
        printf 'new' > "${SHORTCUT_PATH}"
        rm -f "${LOG_DIR}/keep.log"
        if [ "${mode}" = "change-present" ]; then
            rollback_change >/dev/null 2>&1
        else
            CREATED_USER=0
            rollback_install >/dev/null 2>&1
        fi
        ok=1
        [ "$(cat "${ETC_DIR}/marker")" = "old-etc" ] || ok=0
        [ ! -e "${ETC_DIR}/credentials" ] || ok=0
        [ "$(cat "${WEB_ROOT}/index.html")" = "old-web" ] || ok=0
        [ "$(cat "${BIN_PATH}")" = "old-bin" ] || ok=0
        [ "$(cat "${OPT_DIR}/install.sh")" = "old-script" ] || ok=0
        [ "$(cat "${ACME_HOME}/account.conf")" = "old-acme" ] || ok=0
        [ "$(cat "${UNIT_DIR}/singbox-lite.service")" = "old-unit" ] || ok=0
        [ "$(cat "${LOGROTATE_PATH}")" = "old-lr" ] || ok=0
        [ "$(cat "${SHORTCUT_PATH}")" = "old-shortcut" ] || ok=0
        [ "${ok}" -eq 1 ] && printf 'PRESENT_OK\n' || printf 'PRESENT_BAD\n' ;;
    install-absent)
        snapshot_install_preexisting
        mkdir -p "${ETC_DIR}/credentials" "${WEB_ROOT}" "${LOG_DIR}" \
                 "${CACHE_DIR}" "${OPT_DIR}/bin" "${ACME_HOME}" \
                 "${UNIT_DIR}" "$(dirname "${LOGROTATE_PATH}")" \
                 "$(dirname "${SHORTCUT_PATH}")"
        cp "${SNAP_CERT}" "${CERT_PATH}"
        cp "${SNAP_KEY}" "${KEY_PATH}"
        printf 'x' > "${ETC_DIR}/credentials/direct.json"
        printf 'x' > "${WEB_ROOT}/index.html"
        printf 'x' > "${BIN_PATH}"
        printf 'x' > "${OPT_DIR}/install.sh"
        printf 'x' > "${UNIT_DIR}/singbox-lite.service"
        printf 'x' > "${LOGROTATE_PATH}"
        ln -s "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}"
        ensure_managed_dirs
        CREATED_USER=0
        rollback_install >/dev/null 2>&1
        for p in "${ETC_DIR}" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}" \
                 "${OPT_DIR}" "${UNIT_DIR}/singbox-lite.service" \
                 "${LOGROTATE_PATH}" "${SHORTCUT_PATH}"; do
            [ -e "${p}" ] || [ -L "${p}" ] && { printf 'REMAINS %s\n' "${p}"; exit 1; }
        done
        [ -f "${CERT_BACKUP_DIR}/cert.pem" ] || { printf 'NO_CERT_BACKUP\n'; exit 1; }
        printf 'INSTALL_ABSENT_OK\n' ;;
esac
DRIVER
make_test_cert "${TMP}/snap-cert.pem" "${TMP}/snap-key.pem" 90 www.example.com
export SNAP_CERT="${TMP}/snap-cert.pem" SNAP_KEY="${TMP}/snap-key.pem"
for snap_mode in change-absent change-present install-present install-absent; do
    SNAP_TMP="${TMP}/snap-${snap_mode}"
    mkdir -p "${SNAP_TMP}"
    SNAP_OUT="$(bash "${TMP}/snapshot-driver.sh" "${SNAP_TMP}" \
        "${SCRIPT_DIR}" "${snap_mode}" 2>&1)"
    case "${snap_mode}" in
        change-absent) SNAP_WANT="CHANGE_ABSENT_OK" ;;
        install-absent) SNAP_WANT="INSTALL_ABSENT_OK" ;;
        *) SNAP_WANT="PRESENT_OK" ;;
    esac
    if grep -qx "${SNAP_WANT}" <<< "${SNAP_OUT}"; then
        ok "P1快照对称回滚 ${snap_mode}"
    else
        bad "P1快照对称回滚 ${snap_mode}: ${SNAP_OUT}"
    fi
done

# ---- 外部审查十项回归 ----
# 1) read_env_file 未知键告警忽略、存量可读、每键只告警一次
mkdir -p "${ETC_DIR}"
write_env_file
printf 'UNKNOWN_FUTURE_FIELD=xyz\nMALFORMED_LINE_NO_EQUALS\n' >> "${ENV_PATH}"
P1_ENV_BOTH="$(READ_ENV_WARNED_KEYS=" "; read_env_file 2>&1; printf 'features=%s\n---SECOND---\n' "${CFG_FEATURES}"; read_env_file 2>&1)"
P1_ENV_OUT="${P1_ENV_BOTH%%---SECOND---*}"
P1_ENV_OUT2="${P1_ENV_BOTH##*---SECOND---}"
if grep -q '未知字段 UNKNOWN_FUTURE_FIELD' <<< "${P1_ENV_OUT}" \
    && grep -q '无法解析的行' <<< "${P1_ENV_OUT}" \
    && grep -q 'features=' <<< "${P1_ENV_OUT}" \
    && ! grep -q 'UNKNOWN_FUTURE_FIELD' <<< "${P1_ENV_OUT2}"; then
    ok "审查1未知状态字段告警忽略且只告警一次"
else
    bad "审查1未知字段: ${P1_ENV_OUT} / ${P1_ENV_OUT2}"
fi
write_env_file
# 2) acme_conf_set 单引号/&/| 转义 + 重复键去重
printf "Le_Domain='www.example.com'\nLe_Alt='old'\nLe_Alt='dup'\n" \
    > "${TMP}/acme-set.conf"
acme_conf_set "${TMP}/acme-set.conf" Le_Alt "a'b&c|d.example.com"
P1_ACME_VAL="$(bash -c 'source "$1"; printf %s "${Le_Alt}"' _ "${TMP}/acme-set.conf")"
if [ "${P1_ACME_VAL}" = "a'b&c|d.example.com" ] \
    && [ "$(grep -c '^Le_Alt=' "${TMP}/acme-set.conf")" = "1" ]; then
    ok "审查2 acme_conf_set转义与去重"
else
    bad "审查2 acme_conf_set: val=${P1_ACME_VAL} conf=$(cat "${TMP}/acme-set.conf")"
fi
# 3) cf_probe 固定名 + 残留清理（只删探针标记记录）
CFG_TOKEN="test-token-dummy"
cf_api_raw POST "/zones/zone123/dns_records" \
    '{"type":"TXT","name":"_singbox-lite-probe-deadbeef.example.com","content":"singbox-lite-probe","ttl":60}' >/dev/null
cf_api_raw POST "/zones/zone123/dns_records" \
    '{"type":"TXT","name":"_singbox-lite-probe.example.com","content":"user-owned","ttl":60}' >/dev/null
if cf_probe_zone zone123 0 >/dev/null 2>&1; then
    P1_PROBE_LEFT="$(cf_find_records zone123 TXT _singbox-lite-probe-deadbeef.example.com | jq 'length')"
    P1_PROBE_USER="$(cf_find_records zone123 TXT _singbox-lite-probe.example.com | jq -r '.[0].content // ""')"
    P1_PROBE_FIXED="$(cf_find_records zone123 TXT _singbox-lite-probe | jq 'length')"
    if [ "${P1_PROBE_LEFT}" = "0" ] && [ "${P1_PROBE_USER}" = "user-owned" ] \
        && [ "${P1_PROBE_FIXED}" = "0" ]; then
        ok "审查3探针残留清理且不碰用户TXT"
    else
        bad "审查3探针残留: left=${P1_PROBE_LEFT} user=${P1_PROBE_USER} fixed=${P1_PROBE_FIXED}"
    fi
else
    bad "审查3 cf_probe_zone 应通过: ${CF_MISSING_PERMISSIONS}"
fi
# 清理用户 TXT 夹具
P1_USER_TXT_ID="$(cf_find_records zone123 TXT _singbox-lite-probe.example.com | jq -r '.[0].id // ""')"
[ -n "${P1_USER_TXT_ID}" ] \
    && cf_api_raw DELETE "/zones/zone123/dns_records/${P1_USER_TXT_ID}" >/dev/null 2>&1
# 4) SCRIPT_UPDATED 不经 menu_run 子 shell：execute_update_items
# 在调用方 shell 内置位（核实无丢失，回归锁定）
P1_SAVED_UPDATE_SCRIPT="$(declare -f cmd_update_script)"
cmd_update_script() { return 0; }
SCRIPT_UPDATED=0
execute_update_items script >/dev/null 2>&1
P1_UPD_FLAG="${SCRIPT_UPDATED}"
eval "${P1_SAVED_UPDATE_SCRIPT}"
SCRIPT_UPDATED=0
if [ "${P1_UPD_FLAG}" = "1" ] \
    && ! grep -q 'menu_run' <<< "$(grep -A3 '^auto_check_updates()' "${SCRIPT_DIR}/install.sh")"; then
    ok "审查4 SCRIPT_UPDATED同shell传播无丢失"
else
    bad "审查4 SCRIPT_UPDATED: flag=${P1_UPD_FLAG}"
fi
# 5) WARP 注册 TLS 只设下限不锁死 1.2
if grep -q -- '--tlsv1.2' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q -- '--tls-max' "${SCRIPT_DIR}/install.sh"; then
    ok "审查5 WARP TLS放宽默认协商"
else
    bad "审查5 WARP TLS仍锁死"
fi
# 6) private_cidrs golden 清单锁定
CFG_FEATURES="ss2022"; CFG_SS_PORT=23457
CFG_SS_SERVER_PSK="dGVzdHBzay10ZXN0cHNrLXRlc3Rwc2s="
CFG_PUBLIC_IPV4="8.8.8.8"; CFG_PUBLIC_IPV6="2001:4860:4860::8888"
CFG_WARP_ENABLED=0
gen_credentials direct all
write_singbox_config "${TMP}/golden-config.json"
P1_CIDRS="$(jq -c '[.route.rules[] | select(.ip_cidr) | .ip_cidr][0]' "${TMP}/golden-config.json")"
P1_CIDRS_WANT='["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.0.0.0/24","192.0.2.0/24","192.168.0.0/16","198.51.100.0/24","198.18.0.0/15","203.0.113.0/24","224.0.0.0/4","240.0.0.0/4","::/128","::1/128","64:ff9b::/96","64:ff9b:1::/48","100::/64","2001:db8::/32","fc00::/7","fe80::/10","ff00::/8","::ffff:0:0/104","::ffff:a00:0/104","::ffff:6440:0/106","::ffff:7f00:0/104","::ffff:a9fe:0/112","::ffff:ac10:0/108","::ffff:c000:0/120","::ffff:c000:200/120","::ffff:c0a8:0/112","::ffff:c612:0/111","::ffff:c633:6400/120","::ffff:cb00:7100/120","::ffff:e000:0/100","::ffff:f000:0/100","::/104","::a00:0/104","::6440:0/106","::7f00:0/104","::a9fe:0/112","::ac10:0/108","::c000:0/120","::c0a8:0/112","::e000:0/100","::f000:0/100","::ffff:0:0:0/104","::ffff:0:a00:0/104","::ffff:0:6440:0/106","::ffff:0:7f00:0/104","::ffff:0:a9fe:0/112","::ffff:0:ac10:0/108","::ffff:0:c000:0/120","::ffff:0:c0a8:0/112","::ffff:0:e000:0/100","::ffff:0:f000:0/100","2001::/32","2002:0::/24","2002:a00::/24","2002:6440::/26","2002:7f00::/24","2002:a9fe::/32","2002:ac10::/28","2002:c000::/40","2002:c0a8::/32","2002:e000::/20","2002:f000::/20","8.8.8.8/32","2001:4860:4860::8888/128"]'
[ "${P1_CIDRS}" = "${P1_CIDRS_WANT}" ] \
    && ok "审查6 private_cidrs golden清单锁定" \
    || bad "审查6 private_cidrs: ${P1_CIDRS}"
# 7) .example.com 不静默改通配，明确拒绝并提示写法
if (normalize_warp_domains '.example.com') >"${TMP}/warp-dot.log" 2>&1; then
    bad "审查7 .example.com应拒绝"
elif grep -q '不会自动当通配' "${TMP}/warp-dot.log" \
    && grep -q '\*\.example\.com' "${TMP}/warp-dot.log"; then
    ok "审查7点开头域名拒绝并明示通配写法"
else
    bad "审查7点开头域名: $(cat "${TMP}/warp-dot.log")"
fi
# 8) doctor CDN 优选域名只读探测：失败警告不报错
CFG_FEATURES="cdn,camo"; CFG_CDN_PREFERRED_DOMAIN="preferred.invalid"
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P1_SAVED_GETENT="$(declare -f getent 2>/dev/null || true)"
getent() { return 2; }
P1_DOCTOR_OUT="$(doctor_cdn_preferred 2>&1)"
if [ -n "${P1_SAVED_GETENT}" ]; then eval "${P1_SAVED_GETENT}"; else unset -f getent; fi
if grep -q '优选地址' <<< "${P1_DOCTOR_OUT}" \
    && grep -q '解析失败' <<< "${P1_DOCTOR_OUT}"; then
    ok "审查8 doctor优选地址解析失败警告"
else
    bad "审查8 doctor优选地址: ${P1_DOCTOR_OUT}"
fi
# 9) 无 ss 时不用 /dev/tcp 回退，明示无法准确查占用
# 子进程新 source（本进程 port_in_use 已被前文 stub 覆盖）
P1_SS_OUT="$(bash -c 'source "$1/install.sh"; set +e; hash -r; PATH=/nonexistent-none; port_in_use 443' _ "${SCRIPT_DIR}" 2>&1)"; P1_SS_RC=$?
if [ "${P1_SS_RC}" -ne 0 ] \
    && grep -q '缺少 ss' <<< "${P1_SS_OUT}" \
    && ! grep -q 'exec 3<>/dev/tcp' "${SCRIPT_DIR}/install.sh"; then
    ok "审查9无ss明示不回退/dev/tcp"
else
    bad "审查9无ss: rc=${P1_SS_RC} out=${P1_SS_OUT}"
fi
SS_MISSING_WARNED=0
# 10) 日志脱敏：凭据样值不得出现在状态/校验日志输出
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_TOKEN="SENTINEL-TOKEN-12345"
CFG_REALITY_PRIVATE_KEY="SENTINEL-REALITY-PRIVATE"
CFG_HY2_OBFS_PASSWORD="SENTINEL-HY2-PASSWORD"
CFG_SS_SERVER_PSK="SENTINEL-SS-PSK"
printf '{"type":"socks","server":"192.168.1.1","server_port":1080,"password":"SENTINEL-OB-PASSWORD","detour":"direct"}' \
    > "${TMP}/sentinel-ob.json"
P1_LOG_OUT="$(
    status_summary 2>&1
    warp_status_text 2>&1
    ASSUME_YES=1 validate_outbound_json "${TMP}/sentinel-ob.json" 2>&1
    printf '\n'
)"
if grep -q 'SENTINEL-' <<< "${P1_LOG_OUT}"; then
    bad "审查10日志泄漏凭据样值"
elif grep -E '(log|warn) "[^"]*\$\{(CFG_TOKEN|CFG_REALITY_PRIVATE_KEY|CFG_HY2_OBFS_PASSWORD|CFG_SS_SERVER_PSK)' \
        "${SCRIPT_DIR}/install.sh" >/dev/null; then
    bad "审查10静态grep发现日志直引凭据变量"
else
    ok "审查10日志脱敏样值不出现"
fi

# ---- 第二轮审查 P2 回归（第二批十项） ----
# 1) outbound 危险扫描：mapped IPv6 展开/十六进制、WG 危险字段
P2B_PRIV_OK=1
for ip in "::ffff:7f00:1" "::ffff:127.0.0.1" "0:0:0:0:0:ffff:7f00:0001" \
        "::ffff:a00:1" "::7f00:1" "64:ff9b::7f00:1" "2002:7f00:1::" \
        "fe80::1" "fd00::1"; do
    is_private_ip "${ip}" || P2B_PRIV_OK=0
done
for ip in "::ffff:808:808" "2001:4860:4860::8888" "8.8.8.8"; do
    is_private_ip "${ip}" && P2B_PRIV_OK=0
done
nonstandard_ipv4_private "127.1" || P2B_PRIV_OK=0
nonstandard_ipv4_private "0x7f000001" || P2B_PRIV_OK=0
[ "${P2B_PRIV_OK}" -eq 1 ] \
    && ok "P2 mapped/展开IPv6与非标准IPv4私网检出" \
    || bad "P2 mapped IPv6 私网检出"
cat > "${TMP}/p2b-wg.json" <<'EOF'
{"type":"wireguard","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/32"],"system_interface":true,"interface_name":"wg0",
 "listen_port":51820,
 "peers":[{"address":"::ffff:7f00:1","port":51820,
   "public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
   "allowed_ips":["10.0.0.0/8","0.0.0.0/0"]}]}
EOF
P2B_DANGERS="$(outbound_json_dangers "${TMP}/p2b-wg.json")"
if grep -q 'system_interface' <<< "${P2B_DANGERS}" \
    && grep -q 'interface_name' <<< "${P2B_DANGERS}" \
    && grep -q 'listen_port' <<< "${P2B_DANGERS}" \
    && grep -q 'allowed_ips=10.0.0.0/8' <<< "${P2B_DANGERS}" \
    && grep -q '::ffff:7f00:1' <<< "${P2B_DANGERS}"; then
    ok "P2 WG危险字段进确认清单"
else
    bad "P2 WG危险字段: ${P2B_DANGERS}"
fi
printf '{"type":"shadowsocks","server":"127.1","server_port":8388,"method":"aes-256-gcm","password":"x","plugin":"/bin/sh"}' \
    > "${TMP}/p2b-ss.json"
P2B_DANGERS="$(outbound_json_dangers "${TMP}/p2b-ss.json")"
grep -q 'plugin' <<< "${P2B_DANGERS}" \
    && grep -q '127.1' <<< "${P2B_DANGERS}" \
    && ok "P2 SS plugin与127.1检出" || bad "P2 SS plugin: ${P2B_DANGERS}"
printf '{"type":"vless","server":"203.0.113.1","server_port":"443","uuid":"x"}' \
    > "${TMP}/p2b-type.json"
if validate_outbound_json "${TMP}/p2b-type.json" >/dev/null 2>&1; then
    bad "P2 server_port字符串应拒绝"
else ok "P2 outbound字段类型严格"; fi

# 2) CF 补偿日志：多记录删除全部恢复
CFG_TOKEN="test-token-dummy"
for ip in 203.0.113.21 203.0.113.22 203.0.113.23; do
    cf_api_raw POST "/zones/zone123/dns_records" \
        "{\"type\":\"A\",\"name\":\"multi.example.com\",\"content\":\"${ip}\",\"ttl\":300,\"proxied\":false}" \
        >/dev/null
done
CF_JOURNAL_FILE="${TMP}/p2b-journal.jsonl"; : > "${CF_JOURNAL_FILE}"
cf_delete_record_type zone123 A multi.example.com >/dev/null 2>&1
P2B_LEFT="$(cf_find_records zone123 A multi.example.com | jq 'length')"
cf_journal_rollback >/dev/null 2>&1
P2B_RESTORED="$(cf_find_records zone123 A multi.example.com \
    | jq -r '[.[].content] | sort | join(",")')"
if [ "${P2B_LEFT}" = "0" ] \
    && [ "${P2B_RESTORED}" = "203.0.113.21,203.0.113.22,203.0.113.23" ]; then
    ok "P2 CF多记录删除补偿全部恢复"
else
    bad "P2 CF多记录补偿: left=${P2B_LEFT} restored=${P2B_RESTORED}"
fi
cf_delete_record_type zone123 A multi.example.com >/dev/null 2>&1

# 3) 防火墙：ufw DENY 不误判、firewalld runtime+permanent
mkdir -p "${TMP}/p2b-fwbin"
cat > "${TMP}/p2b-fwbin/ufw" <<EOF
#!/bin/sh
case "\$1" in
  status)
    echo "Status: active"
    echo "443/tcp DENY Anywhere"
    echo "8443/tcp ALLOW Anywhere"
    echo "8443/tcp (v6) ALLOW Anywhere (v6)" ;;
  allow) echo "allow \$2" >> "${TMP}/p2b-ufw.log" ;;
  delete) echo "delete \$*" >> "${TMP}/p2b-ufw.log" ;;
esac
exit 0
EOF
chmod +x "${TMP}/p2b-fwbin/ufw"
: > "${TMP}/p2b-ufw.log"
P2B_OLD_PATH="${PATH}"; export PATH="${TMP}/p2b-fwbin:${PATH}"
CFG_FIREWALL_RULES=""
if firewall_rule_exists ufw 443/tcp; then
    bad "P2 ufw DENY误判已放行"
else ok "P2 ufw DENY不误判已放行"; fi
check "P2 ufw ALLOW判已放行" firewall_rule_exists ufw 8443/tcp
if firewall_add_one ufw 443/tcp >/dev/null 2>&1; then
    bad "P2 ufw DENY时add应拒绝"
elif [ ! -s "${TMP}/p2b-ufw.log" ] && [ -z "${CFG_FIREWALL_RULES}" ]; then
    ok "P2 ufw DENY不追加无效ALLOW不记录"
else bad "P2 ufw DENY add: log=$(cat "${TMP}/p2b-ufw.log") rules=${CFG_FIREWALL_RULES}"; fi
export PATH="${P2B_OLD_PATH}"
# firewalld stub：runtime/permanent 两套状态文件
printf '443/tcp\n' > "${TMP}/p2b-fwd-runtime"
printf '' > "${TMP}/p2b-fwd-permanent"
cat > "${TMP}/p2b-fwbin/firewall-cmd" <<EOF
#!/bin/sh
perm=0
for a in "\$@"; do [ "\$a" = "--permanent" ] && perm=1; done
if [ "\$perm" -eq 1 ]; then state="${TMP}/p2b-fwd-permanent"; else state="${TMP}/p2b-fwd-runtime"; fi
for a in "\$@"; do
  case "\$a" in
    --list-ports) tr '\n' ' ' < "\$state"; echo ;;
    --add-port=*) r="\${a#--add-port=}"; grep -qx "\$r" "\$state" || echo "\$r" >> "\$state" ;;
    --remove-port=*) r="\${a#--remove-port=}"; grep -vx "\$r" "\$state" > "\$state.tmp" || true; mv "\$state.tmp" "\$state" ;;
    --reload) echo reload >> "${TMP}/p2b-fwd-reload.log" ;;
  esac
done
exit 0
EOF
chmod +x "${TMP}/p2b-fwbin/firewall-cmd"
: > "${TMP}/p2b-fwd-reload.log"
export PATH="${TMP}/p2b-fwbin:${PATH}"
CFG_FIREWALL_RULES=""
if firewall_rule_exists firewalld 443/tcp; then
    bad "P2 firewalld只runtime误判已放行"
else ok "P2 firewalld runtime/permanent须都有"; fi
firewall_add_one firewalld 443/tcp >/dev/null 2>&1
if grep -qx '443/tcp' "${TMP}/p2b-fwd-permanent" \
    && [ -z "${CFG_FIREWALL_RULES}" ]; then
    ok "P2 firewalld半成品补齐不记录(不误删用户规则)"
else bad "P2 firewalld补齐: rules=${CFG_FIREWALL_RULES}"; fi
firewall_add_one firewalld 8443/tcp >/dev/null 2>&1
P2B_FWD_OK=1
grep -qx '8443/tcp' "${TMP}/p2b-fwd-runtime" || P2B_FWD_OK=0
grep -qx '8443/tcp' "${TMP}/p2b-fwd-permanent" || P2B_FWD_OK=0
case ",${CFG_FIREWALL_RULES}," in *",firewalld:8443/tcp,"*) ;; *) P2B_FWD_OK=0 ;; esac
firewall_remove_one firewalld 8443/tcp >/dev/null 2>&1
grep -qx '8443/tcp' "${TMP}/p2b-fwd-runtime" && P2B_FWD_OK=0
grep -qx '8443/tcp' "${TMP}/p2b-fwd-permanent" && P2B_FWD_OK=0
grep -qx '443/tcp' "${TMP}/p2b-fwd-runtime" || P2B_FWD_OK=0
[ -s "${TMP}/p2b-fwd-reload.log" ] && P2B_FWD_OK=0
[ "${P2B_FWD_OK}" -eq 1 ] \
    && ok "P2 firewalld双写双删不用reload" \
    || bad "P2 firewalld双写双删"
export PATH="${P2B_OLD_PATH}"
CFG_FIREWALL_RULES=""

# 4) 证书 issuer/SAN：自签不复用、doctor 分级
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${TMP}/p2b-self-key.pem" -out "${TMP}/p2b-self-cert.pem" \
    -days 90 -subj "/CN=www.example.com" \
    -addext "subjectAltName=DNS:www.example.com" >/dev/null 2>&1
if cert_reusable "${TMP}/p2b-self-cert.pem" "${TMP}/p2b-self-key.pem" \
        "www.example.com"; then
    bad "P2 自签证书应不复用"
else ok "P2 自签证书不复用"; fi
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P2B_DOC="$(doctor_cert "${TMP}/p2b-self-cert.pem" 测试证书 www.example.com)"
grep -q '✗ 测试证书：自签' <<< "${P2B_DOC}" \
    && ok "P2 doctor自签判失败" || bad "P2 doctor自签: ${P2B_DOC}"
make_test_cert "${TMP}/p2b-ca-cert.pem" "${TMP}/p2b-ca-key.pem" 90 www.example.com
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P2B_DOC="$(doctor_cert "${TMP}/p2b-ca-cert.pem" 测试证书 cdn.example.com)"
grep -q '✗ 测试证书：SAN 不精确覆盖' <<< "${P2B_DOC}" \
    && ok "P2 doctor SAN不覆盖判失败" || bad "P2 doctor SAN: ${P2B_DOC}"
P2B_DOC="$(doctor_cert "${TMP}/p2b-ca-cert.pem" 测试证书 www.example.com)"
grep -q '✓ 测试证书：.*issuer.*Test CA' <<< "${P2B_DOC}" \
    && ok "P2 doctor CA证书报issuer通过" || bad "P2 doctor issuer: ${P2B_DOC}"

# 5) 修改路径：enable camo 查 80、set-port DDNS 失败非零、预校验列全
P2B_SAVED_PORT_IN_USE="$(declare -f port_in_use)"
port_in_use() { [ "$1" = "80" ]; }
CFG_FEATURES="reality,camo"; CFG_PORT=443
if (enable_new_listener_checks "reality" camo) >/dev/null 2>&1; then
    bad "P2 enable camo 80被占应拒绝"
else ok "P2 enable camo查80占用"; fi
if (enable_new_listener_checks "reality,camo" reality) >/dev/null 2>&1; then
    ok "P2 已有camo不重复查80(自家监听)"
else bad "P2 已有camo误查80"; fi
eval "${P2B_SAVED_PORT_IN_USE}"
P2B_SETPORT_OUT="$(
    require_installed() { :; }
    confirm() { return 0; }
    begin_change() { :; }
    install_traps() { :; }
    finish_change() { :; }
    cmd_ddns() { return 7; }
    print_client_info() { :; }
    firewall_reminder() { :; }
    check_port_free() { :; }
    CFG_FEATURES="camo"; CFG_PORT=443; ASSUME_YES=1
    cmd_set_port 8443 2>&1
)"
P2B_SETPORT_RC=$?
if [ "${P2B_SETPORT_RC}" -eq 7 ] \
    && grep -q '同步失败.*singbox ddns' <<< "${P2B_SETPORT_OUT}"; then
    ok "P2 set-port DDNS失败报部分成功非零退出"
else
    bad "P2 set-port DDNS失败: rc=${P2B_SETPORT_RC} ${P2B_SETPORT_OUT}"
fi
cat > "${TMP}/p2b-preval.env" <<'EOF'
CLOUDFLARE_TOKEN=bad token!
ZONE_NAME=not_a_zone
CAMO_PREFIX=-bad
FEATURES=anytls,cdn,reality
REALITY_DOMAIN=cdn.not_a_zone
PUBLIC_IPV4=999.1.1.1
HY2_OBFS=2
SS_PORT=70000
FIREWALL_AUTO=2
WARP_MODE=manual
WARP_DOMAINS=bad_domain
EOF
P2B_PREVAL_OUT="$(CLI_OUTBOUND_SPECS=(); WITH_FEATURES=""; \
    SINGBOX_ENV_FILE="${TMP}/p2b-preval.env"; \
    install_prevalidate_noninteractive 2>&1)"
P2B_PREVAL_RC=$?
P2B_PREVAL_OK=1
for pat in CLOUDFLARE_TOKEN ZONE_NAME 前缀 REALITY_DOMAIN PUBLIC_IPV4 \
        HY2_OBFS SS_PORT FIREWALL_AUTO WARP; do
    grep -q "${pat}" <<< "${P2B_PREVAL_OUT}" || P2B_PREVAL_OK=0
done
if [ "${P2B_PREVAL_RC}" -ne 0 ] && [ "${P2B_PREVAL_OK}" -eq 1 ]; then
    ok "P2 非交互预校验一次性列全字段问题"
else
    bad "P2 预校验列全: rc=${P2B_PREVAL_RC} ${P2B_PREVAL_OUT}"
fi

# 6) CF 规则：自有置前保他人顺序、探针并发重读重试
python3 - "${TMP}/cf-state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
state.setdefault("rulesets", {})["zone123"] = [{
    "id": "rs-p2b", "name": "Origin Rules", "kind": "zone",
    "phase": "http_request_origin",
    "rules": [
        {"ref": "user_broad", "expression": "true", "action": "route",
         "action_parameters": {"origin": {"port": 9000}}},
        {"ref": "user_other", "expression": "http.host eq \"x.example.com\"",
         "action": "route", "action_parameters": {"origin": {"port": 9001}}},
    ],
}]
json.dump(state, open(sys.argv[1], "w"))
PY
CFG_CDN_DOMAIN="cdn.example.com"; CFG_CDN_ORIGIN_PORT=23456
CFG_CDN_PATH="/p2b-secret"
cf_set_cdn_rules zone123 >/dev/null 2>&1
python3 - "${TMP}/cf-state.json" <<'PY' && ok "P2 Origin自有规则置前他人保序" || bad "P2 Origin规则顺序"
import json, sys
state = json.load(open(sys.argv[1]))
origin = [r for r in state["rulesets"]["zone123"]
          if r["phase"] == "http_request_origin"][0]
refs = [r["ref"] for r in origin["rules"]]
assert refs[0].startswith("singbox_lite_cdn_origin_"), refs
assert refs[1:] == ["user_broad", "user_other"], refs
PY
cf_remove_cdn_rules zone123 >/dev/null 2>&1
# 探针并发：第一次快照后规则被改，须以新快照 PUT 不覆盖
printf '0' > "${TMP}/p2b-probe-count"
P2B_PROBE_OUT="$(
    cf_api_raw() {
        local n
        n="$(cat "${TMP}/p2b-probe-count")"; n=$((n + 1))
        printf '%s' "${n}" > "${TMP}/p2b-probe-count"
        case "$1" in
            GET)
                if [ "${n}" -le 1 ]; then
                    printf '{"success":true,"result":{"rules":[{"ref":"v1"}]}}'
                else
                    printf '{"success":true,"result":{"rules":[{"ref":"v2"}]}}'
                fi
                ;;
            PUT)
                printf '%s' "$3" > "${TMP}/p2b-probe-put.json"
                printf '{"success":true,"result":{}}'
                ;;
        esac
        return 0
    }
    cf_probe_ruleset_edit zone123 rs-x
    printf 'rc=%s' "$?"
)"
if [ "${P2B_PROBE_OUT}" = "rc=0" ] \
    && grep -q '"v2"' "${TMP}/p2b-probe-put.json" \
    && ! grep -q '"v1"' "${TMP}/p2b-probe-put.json"; then
    ok "P2 CF探针并发改动重读重试不覆盖"
else
    bad "P2 CF探针并发: ${P2B_PROBE_OUT} put=$(cat "${TMP}/p2b-probe-put.json" 2>/dev/null)"
fi

# 7) WARP READY 一致性（旧 manual 凭据已不合法）
WARP_KP3="$(gen_wg_keypair /nonexistent)"
# READY=1 但凭据为已取消的 manual 模式：status/doctor 如实
CFG_WARP_ENABLED=1; CFG_WARP_READY=1; CFG_WARP_MODE="free"
CFG_WARP_DOMAINS="example.org"
mkdir -p "${ETC_DIR}"
jq -n --arg priv "${WARP_KP3% *}" \
    '{mode:"manual",private_key:$priv,
      peer_public_key:"bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
      endpoint_address:"engage.cloudflareclient.com",endpoint_port:2408,
      addresses:["172.16.0.3/32"],reserved:[4,5,6],mtu:1280,keepalive:25}' \
    > "${WARP_CRED_PATH}"
chmod 600 "${WARP_CRED_PATH}"
P2B_WARP_STATUS="$(warp_status_text)"
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P2B_WARP_DOC="$(doctor_warp)"
if grep -q '凭据字段损坏' <<< "${P2B_WARP_STATUS}" \
    && grep -q '实际未生效' <<< "${P2B_WARP_DOC}" \
    && ! warp_active; then
    ok "P2 WARP READY与实际不一致如实展示"
else
    bad "P2 WARP READY一致性: ${P2B_WARP_STATUS} / ${P2B_WARP_DOC}"
fi
CFG_WARP_ENABLED=0; CFG_WARP_READY=0

# 8) 链接解析静默降级拒绝
for vm_json in \
    '{"add":"203.0.113.6","port":"443","id":"x","tls":true}' \
    '{"add":"203.0.113.6","port":"443","id":"x","tls":"yes"}' \
    '{"add":"203.0.113.6","port":"443","id":"x","aid":"abc"}' \
    '{"add":"203.0.113.6","port":"443","id":"x","net":123}'; do
    VM_B64_BAD="$(printf '%s' "${vm_json}" | openssl base64 -A)"
    if parse_outbound_link "vmess://${VM_B64_BAD}" "${TMP}/p2b-vm.json" \
            >/dev/null 2>&1; then
        bad "P2 vmess类型错误应拒绝: ${vm_json}"
    else
        ok "P2 vmess类型错误明确拒绝"
    fi
done
if parse_outbound_link "trojan://pw@203.0.113.7:443?security=none" \
        "${TMP}/p2b-vm.json" >/dev/null 2>&1; then
    bad "P2 trojan security=none应拒绝"
else ok "P2 trojan security矛盾拒绝"; fi
if parse_outbound_link "vless://x@203.0.113.7:443?security=tls&insecure=banana" \
        "${TMP}/p2b-vm.json" >/dev/null 2>&1; then
    bad "P2 insecure非法值应拒绝"
else ok "P2 insecure非法值拒绝"; fi

# 9) check-update 只读：check_nginx_latest 不跑 apt-get
mkdir -p "${TMP}/p2b-aptbin"
cat > "${TMP}/p2b-aptbin/apt-get" <<EOF
#!/bin/sh
echo "apt-get \$*" >> "${TMP}/p2b-apt.log"
exit 0
EOF
cat > "${TMP}/p2b-aptbin/apt-cache" <<'EOF'
#!/bin/sh
printf 'nginx:\n  Installed: 1.24.0\n  Candidate: 1.26.3\n'
EOF
chmod +x "${TMP}/p2b-aptbin/apt-get" "${TMP}/p2b-aptbin/apt-cache"
: > "${TMP}/p2b-apt.log"
P2B_NGINX_LATEST="$(PATH="${TMP}/p2b-aptbin:${PATH}" check_nginx_latest)"
if [ "${P2B_NGINX_LATEST}" = "1.26.3" ] && [ ! -s "${TMP}/p2b-apt.log" ]; then
    ok "P2 check nginx只读不apt-get update"
else
    bad "P2 check只读: latest=${P2B_NGINX_LATEST} aptlog=$(cat "${TMP}/p2b-apt.log")"
fi

# 10) 卸载文案如实 + 坏证书不覆盖好备份
if grep -q '不留痕迹' "${SCRIPT_DIR}/install.sh" \
    || grep -q '不留痕迹' "${SCRIPT_DIR}/README.md"; then
    bad "P2 卸载文案仍称不留痕迹"
else ok "P2 卸载文案如实说明系统残留"; fi
mkdir -p "${CERT_BACKUP_DIR}"
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" \
    90 www.example.com
P2B_GOOD_SHA="$(sha256sum "${CERT_BACKUP_DIR}/cert.pem" | awk '{print $1}')"
printf 'GARBAGE' > "${TMP}/p2b-bad-cert.pem"
printf 'GARBAGE' > "${TMP}/p2b-bad-key.pem"
if backup_cert_pair "${TMP}/p2b-bad-cert.pem" "${TMP}/p2b-bad-key.pem" \
        cert.pem key.pem >/dev/null 2>&1; then
    bad "P2 坏证书备份应拒绝"
elif [ "$(sha256sum "${CERT_BACKUP_DIR}/cert.pem" | awk '{print $1}')" \
        = "${P2B_GOOD_SHA}" ]; then
    ok "P2 坏证书不覆盖好备份"
else bad "P2 坏证书覆盖了好备份"; fi
# 自签当前证书同样不覆盖
if backup_cert_pair "${TMP}/p2b-self-cert.pem" "${TMP}/p2b-self-key.pem" \
        cert.pem key.pem >/dev/null 2>&1; then
    bad "P2 自签证书备份应拒绝"
elif [ "$(sha256sum "${CERT_BACKUP_DIR}/cert.pem" | awk '{print $1}')" \
        = "${P2B_GOOD_SHA}" ]; then
    ok "P2 自签证书不覆盖好备份"
else bad "P2 自签覆盖了好备份"; fi


# ---- P3/外部收尾回归 ----
# P3-1 编号 08/09 不当八进制
[ "$(normalize_number 08)" = "8" ] && [ "$(normalize_number 000)" = "0" ] \
    && [ "$(parse_update_selection '08 09 8' 10)" = "8 9" ] \
    && ok "P3 编号08/09规范化不八进制报错" || bad "P3 编号规范化"
CF_ZONES_JSON='[{"name":"z1.example"},{"name":"z2.example"},{"name":"z3.example"},{"name":"z4.example"},{"name":"z5.example"},{"name":"z6.example"},{"name":"z7.example"},{"name":"z8.example"},{"name":"z9.example"}]'
P3_ZONE="$(printf '09\n' | choose_zone '' '' 2>/dev/null)"
[ "${P3_ZONE}" = "z9.example" ] \
    && ok "P3 choose_zone 输入09选第9个" || bad "P3 choose_zone 09: ${P3_ZONE}"

# P3-3 service_state inactive 不拼裸未知行
systemctl() { printf 'inactive\n'; return 3; }
[ "$(service_state singbox-lite.service)" = "inactive" ] \
    && ok "P3 service_state inactive单行" || bad "P3 service_state: $(service_state x)"
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P3_DOC_SVC="$(doctor_service singbox-lite.service sing-box服务 1)"
if grep -q '状态 inactive' <<< "${P3_DOC_SVC}" \
    && ! grep -qx '未知' <<< "${P3_DOC_SVC}"; then
    ok "P3 doctor服务inactive无裸未知行"
else bad "P3 doctor服务状态: ${P3_DOC_SVC}"; fi

# P3-2 状态摘要 IP 变化真探测（手动 IP 不比）
CFG_FEATURES="ss2022"; CFG_SS_PORT=23457; CFG_PORT=443
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
CFG_PUBLIC_IPV4_SOURCE="auto"; CFG_PUBLIC_IPV6_SOURCE="manual"
CFG_NODE_NAME_PREFIX=""; CFG_WARP_ENABLED=0
curl() { printf '203.0.113.20'; }
P3_STATUS="$(status_summary 2>&1)"
grep -q '公网 IP 已变化.*203.0.113.20' <<< "${P3_STATUS}" \
    && ok "P3 状态摘要IP变化提示真探测" || bad "P3 IP变化提示: ${P3_STATUS}"
CFG_PUBLIC_IPV4_SOURCE="manual"
P3_STATUS="$(status_summary 2>&1)"
if grep -q '公网 IP 已变化' <<< "${P3_STATUS}"; then
    bad "P3 手动IP不应报变化"
else ok "P3 手动IP不比对探测值"; fi
curl() { return 1; }

# P3-4 存量状态大小写/端口/布尔规范化
cat > "${ENV_PATH}" <<'EOF'
STATE_VERSION=2
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=Example.COM.
CAMO_ZONE_NAME=EXAMPLE.com
CAMO_PREFIX=WWW
CDN_PREFIX=CDN
CAMO_DOMAIN=WWW.Example.COM.
CDN_DOMAIN=CDN.example.com
FEATURES=HY2, REALITY
SINGBOX_PORT=0443
ANYTLS_PORT=08443
CDN_ORIGIN_PORT=023456
CDN_PREFERRED_DOMAIN=CF.Example.NET.
REALITY_DOMAIN=WWW.Debian.ORG.
HY2_OBFS=01
SS_PORT=023457
PUBLIC_IPV4=203.0.113.10
DDNS_MISS_IPV4=08
DDNS_MISS_IPV6=00
WARP_ENABLED=00
WARP_MODE=FREE
SSL_ORIGINAL=Flexible
EOF
read_env_file
if [ "${CFG_ZONE}" = "example.com" ] && [ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && [ "${CFG_FEATURES}" = "reality,hy2,camo" ] && [ "${CFG_PORT}" = "443" ] \
    && [ "${CFG_CDN_ORIGIN_PORT}" = "23456" ] && [ "${CFG_SS_PORT}" = "23457" ] \
    && [ "${CFG_DDNS_MISS_IPV4}" = "8" ] && [ "${CFG_HY2_OBFS}" = "1" ] \
    && [ "${CFG_WARP_MODE}" = "free" ] && [ "${CFG_SSL_ORIGINAL}" = "flexible" ] \
    && [ "${CFG_CDN_PREFERRED_DOMAIN}" = "cf.example.net" ]; then
    ok "P3 存量状态大小写端口规范化"
else
    bad "P3 存量规范化: zone=${CFG_ZONE} feat=${CFG_FEATURES} port=${CFG_PORT} miss=${CFG_DDNS_MISS_IPV4}"
fi

# P3-5 lockdir: 活属主竞争失败 / pid复用判残留 / 空pid残留 / release不删后继
rm -rf "${LOCK_PATH}.d"; mkdir -p "${LOCK_PATH}.d"
printf '%s %s othertoken\n' "$$" "$(proc_start_time $$)" > "${LOCK_PATH}.d/pid"
if ( PATH="${TMP}/p2-nolock-bin"; acquire_lock return ) >/dev/null 2>&1; then
    bad "P3 lockdir活属主应竞争失败"
elif [ -d "${LOCK_PATH}.d" ]; then
    ok "P3 lockdir活属主竞争失败且锁保留"
else bad "P3 lockdir活属主锁被删"; fi
printf '%s 1 othertoken\n' "$$" > "${LOCK_PATH}.d/pid"
( PATH="${TMP}/p2-nolock-bin"; install_traps; acquire_lock )
[ ! -d "${LOCK_PATH}.d" ] \
    && ok "P3 lockdir pid复用(启动时刻不符)判残留回收" || { bad "P3 lockdir pid复用"; rm -rf "${LOCK_PATH}.d"; }
mkdir -p "${LOCK_PATH}.d"
( PATH="${TMP}/p2-nolock-bin"; SINGBOX_LITE_LOCK_GRACE_TRIES=2; install_traps; acquire_lock )
[ ! -d "${LOCK_PATH}.d" ] \
    && ok "P3 lockdir空pid残留回收" || { bad "P3 lockdir空pid残留"; rm -rf "${LOCK_PATH}.d"; }
( PATH="${TMP}/p2-nolock-bin"; acquire_lock; \
  printf '999999 1 successor\n' > "${LOCK_PATH}.d/pid"; release_lock )
if [ -d "${LOCK_PATH}.d" ] && grep -q successor "${LOCK_PATH}.d/pid"; then
    ok "P3 lockdir release不删后继者锁"
else bad "P3 lockdir release误删后继锁"; fi
rm -rf "${LOCK_PATH}.d"

# P3-6 菜单子shell trap不删共享TMP
P3_TMP_SAVE="${TMP_DIR}"; TMP_DIR=""; TMP_OWNER_PID=""
make_tmp; : > "${TMP_DIR}/shared-marker"
( install_traps; true )
[ -f "${TMP_DIR}/shared-marker" ] \
    && ok "P3 子shell trap不删父进程共享TMP" || bad "P3 子shell删共享TMP"
cleanup_tmp
P3_OWN_TMP="$( ( TMP_DIR=""; TMP_OWNER_PID=""; make_tmp; printf '%s' "${TMP_DIR}" > "${TMP}/p3-own-tmp-path"; install_traps ) ; cat "${TMP}/p3-own-tmp-path" )"
[ -n "${P3_OWN_TMP}" ] && [ ! -d "${P3_OWN_TMP}" ] \
    && ok "P3 子shell自建TMP退出清理" || bad "P3 子shell自建TMP残留: ${P3_OWN_TMP}"
TMP_DIR="${P3_TMP_SAVE}"

# P3-7 只装CDN不对外服务伪装站
CFG_FEATURES="cdn"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_SEPARATE_CAMO_ZONE=0; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_CDN_PATH="/test-secret-path"
CFG_PORT=443; CFG_CDN_ORIGIN_PORT=23456
write_nginx_config "${TMP}/nginx-cdn-only.conf"
if grep -q 'location / { return 404; }' "${TMP}/nginx-cdn-only.conf" \
    && ! grep -q "root ${WEB_ROOT}" "${TMP}/nginx-cdn-only.conf" \
    && ! grep -q 'server_name www.example.com' "${TMP}/nginx-cdn-only.conf"; then
    ok "P3 只装CDN非秘密路径404不服务伪装站"
else bad "P3 只装CDN仍服务伪装站"; fi
CFG_FEATURES="cdn,camo"
write_nginx_config "${TMP}/nginx-cdn-camo.conf"
grep -q "root ${WEB_ROOT}" "${TMP}/nginx-cdn-camo.conf" \
    && ok "P3 CDN+伪装时其余路径伪装站" || bad "P3 CDN+伪装root缺失"

# P3-8 临时客户端清理超时（忽略TERM也限时KILL）
bash -c 'trap "" TERM; sleep 30' &
P3_STUBBORN_PID=$!
P3_T0="$(date +%s)"
SINGBOX_LITE_KILL_TRIES=5 kill_wait_timeout "${P3_STUBBORN_PID}"
P3_T1="$(date +%s)"
if ! kill -0 "${P3_STUBBORN_PID}" 2>/dev/null && [ $((P3_T1 - P3_T0)) -lt 10 ]; then
    ok "P3 kill_wait_timeout忽略TERM限时清理"
else bad "P3 kill超时清理 pid=${P3_STUBBORN_PID} elapsed=$((P3_T1 - P3_T0))"; kill -9 "${P3_STUBBORN_PID}" 2>/dev/null; fi

# P3-9 --version
P3_VER="$(bash "${SCRIPT_DIR}/install.sh" --version)"
[ "${P3_VER}" = "singbox-lite ${SCRIPT_VERSION}" ] \
    && ok "P3 --version输出版本" || bad "P3 --version: ${P3_VER}"
if bash "${SCRIPT_DIR}/install.sh" --version --yes >/dev/null 2>&1; then
    bad "P3 --version带无关参数应拒绝"
else ok "P3 --version无关参数拒绝"; fi

# P3-11 DDNS quiet SSL失败只警告一次/成功只报一次/Strict清标记
CFG_ZONE="example.com"; CFG_SSL_CHANGED=0; CFG_SSL_ORIGINAL=""
rm -f "$(cf_ssl_quiet_marker main)"
cf_get_ssl_mode() { return 1; }
cf_api_raw() { return 1; }
P3_SSL1="$(cf_set_ssl_strict zone1 example.com main quiet 2>&1)"
P3_SSL2="$(cf_set_ssl_strict zone1 example.com main quiet 2>&1)"
if grep -q '只提示这一次' <<< "${P3_SSL1}" && [ -z "${P3_SSL2}" ]; then
    ok "P3 DDNS SSL quiet失败只警告一次"
else bad "P3 DDNS SSL降噪: 1=${P3_SSL1} 2=${P3_SSL2}"; fi
cf_api_raw() { printf '{"success":true}'; }
P3_SSL1="$(cf_set_ssl_strict zone1 example.com main quiet 2>&1)"
P3_SSL2="$(cf_set_ssl_strict zone1 example.com main quiet 2>&1)"
if grep -q '已确保为 Full' <<< "${P3_SSL1}" && [ -z "${P3_SSL2}" ]; then
    ok "P3 DDNS SSL quiet成功只报一次"
else bad "P3 DDNS SSL成功降噪: 1=${P3_SSL1} 2=${P3_SSL2}"; fi
cf_get_ssl_mode() { printf 'strict'; }
cf_set_ssl_strict zone1 example.com main quiet >/dev/null 2>&1
[ ! -f "$(cf_ssl_quiet_marker main)" ] \
    && ok "P3 DDNS SSL确认Strict清降噪标记" || bad "P3 SSL标记未清"

# 外部3 doctor时钟校验
timedatectl() {
    case "$1" in
        show) printf 'no\n' ;;
        timesync-status) printf '       Offset: +1.234s\n' ;;
    esac
}
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
P3_CLOCK="$(doctor_clock)"
if grep -q '⚠ 时钟同步：NTP 未同步' <<< "${P3_CLOCK}" \
    && grep -q 'Offset +1.234s' <<< "${P3_CLOCK}"; then
    ok "外部 doctor时钟未同步警告带偏差"
else bad "外部 doctor时钟: ${P3_CLOCK}"; fi
timedatectl() {
    case "$1" in
        show) printf 'yes\n' ;;
        timesync-status) printf '       Offset: +0.012s\n' ;;
    esac
}
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
# 先捕获再 grep：doctor_clock | grep -q 在 pipefail 下有 SIGPIPE
# 竞态（grep 匹配后先退出，上游 printf 被 SIGPIPE 杀，整条
# 管道非零），JP 真机实测约五分之一概率误报失败。
P3_CLOCK_OK="$(doctor_clock)"
grep -q '✓ 时钟同步：NTP 已同步' <<< "${P3_CLOCK_OK}" \
    && ok "外部 doctor时钟已同步通过" || bad "外部 doctor时钟已同步: ${P3_CLOCK_OK}"

# 外部4 doctor CDN回源暴露警告
CFG_FEATURES="cdn"; CFG_PORT=443; CFG_CDN_ORIGIN_PORT=23456
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
grep -q '✓ CDN 回源暴露.*全网开放.*秘密 WS 路径' <<< "$(doctor_cdn_origin_exposure)" \
    && ok "v2.6.0 doctor CDN回源全网开放说明不警告" || bad "v2.6.0 doctor CDN回源说明"
CFG_CDN_ORIGIN_PORT=443
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
grep -q '✓ CDN 回源暴露.*共用.*全网开放.*秘密 WS 路径' <<< "$(doctor_cdn_origin_exposure)" \
    && ok "v2.6.0 doctor CDN回源共用主端口说明" || bad "v2.6.0 doctor CDN回源共用"

# v2.6.0 ZT CLI 参数已移除（未知参数报错，不静默忽略）
V260_CLI_OUT="$(bash "${SCRIPT_DIR}/install.sh" warp enable --mode zero-trust --yes 2>&1)"; V260_CLI_RC=$?
V260_ORG_OUT="$(bash "${SCRIPT_DIR}/install.sh" warp enable --mode free --org testorg --yes 2>&1)"; V260_ORG_RC=$?
if [ "${V260_CLI_RC}" -ne 0 ] && [ "${V260_ORG_RC}" -ne 0 ] \
    && grep -q '未知参数: --org' <<< "${V260_ORG_OUT}"; then
    ok "v2.6.0 ZT模式与--org参数已移除"
else bad "v2.6.0 ZT CLI: rc=${V260_CLI_RC}/${V260_ORG_RC} ${V260_CLI_OUT} ${V260_ORG_OUT}"; fi
curl() { return 1; }

# 外部6 旧节点域名: 非交互不删 / 交互确认才删 / 交互默认不删
CFG_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_ANYTLS_PORT=8443
CFG_TOKEN="test-token-dummy"; ASSUME_YES=0
rm -f "${TMP}/p3-legacy-deleted"
cf_delete_domain_records() { : > "${TMP}/p3-legacy-deleted"; }
CFG_LEGACY_NODE_DOMAIN="node.example.com"
migrate_legacy_node_domain </dev/null >/dev/null 2>&1
[ ! -f "${TMP}/p3-legacy-deleted" ] \
    && ok "外部 旧节点域名非交互不删" || bad "外部 旧节点域名非交互误删"
cat > "${TMP}/p3-legacy-inner.sh" <<EOF
source "${SCRIPT_DIR}/install.sh"
cf_zone_id_for() { printf 'zone1'; }
cf_delete_domain_records() { : > "${TMP}/p3-legacy-deleted"; }
CFG_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_ANYTLS_PORT=8443
CFG_TOKEN="test-token-dummy"; ASSUME_YES=0
CFG_LEGACY_NODE_DOMAIN="node.example.com"
migrate_legacy_node_domain
EOF
printf 'y\n' | script -qec "bash ${TMP}/p3-legacy-inner.sh" /dev/null >/dev/null 2>&1
[ -f "${TMP}/p3-legacy-deleted" ] \
    && ok "外部 旧节点域名交互确认删除" || bad "外部 旧节点域名交互确认未删"
rm -f "${TMP}/p3-legacy-deleted"
printf '\n' | script -qec "bash ${TMP}/p3-legacy-inner.sh" /dev/null >/dev/null 2>&1
[ ! -f "${TMP}/p3-legacy-deleted" ] \
    && ok "外部 旧节点域名交互默认不删" || bad "外部 旧节点域名默认误删"


# ---- v2.5.2 四项小修回归 ----
# 1) 已启用协议 users 为空/凭据缺失：生成前明确报错、旧配置不覆盖
V252_CRED_SAVE="${CREDENTIALS_DIR}"; V252_FEAT_SAVE="${CFG_FEATURES}"
mkdir -p "${TMP}/v252-creds"
printf '{"bindings":"all"}' > "${TMP}/v252-creds/direct.json"
CREDENTIALS_DIR="${TMP}/v252-creds"; CFG_FEATURES="reality"
printf 'sentinel-old-config' > "${TMP}/v252-config.json"
V252_ERR="$(write_singbox_config "${TMP}/v252-config.json" 2>&1)"; V252_RC=$?
if [ "${V252_RC}" -ne 0 ] \
    && grep -q '协议 reality.*出站 direct 缺少凭据字段 uuid' <<< "${V252_ERR}" \
    && [ "$(cat "${TMP}/v252-config.json")" = "sentinel-old-config" ]; then
    ok "v2.5.2 users凭据缺失明确报错且不覆盖旧配置"
else bad "v2.5.2 users凭据缺失 rc=${V252_RC}: ${V252_ERR}"; fi
V252_ERR2="$( ( bound_outbounds_for() { :; }; CFG_FEATURES="reality"; validate_inbound_users ) 2>&1 )"; V252_RC2=$?
if [ "${V252_RC2}" -ne 0 ] \
    && grep -q '协议 reality 已启用但没有任何绑定出站用户' <<< "${V252_ERR2}"; then
    ok "v2.5.2 users为空明确报错定位协议"
else bad "v2.5.2 users为空 rc=${V252_RC2}: ${V252_ERR2}"; fi
CREDENTIALS_DIR="${V252_CRED_SAVE}"; CFG_FEATURES="${V252_FEAT_SAVE}"

# 2) 仅 Reality：未知/无 SNI 进黑洞 127.0.0.1:9，不打 Reality 入站；
#    有伪装站时 default 仍落伪装站内部 HTTPS
CFG_FEATURES="reality"; CFG_REALITY_TARGET="www.example.com"
CFG_PORT=443; CFG_CDN_ORIGIN_PORT=23456
write_nginx_config "${TMP}/nginx-reality-only.conf"
if grep -qE 'default[[:space:]]+127\.0\.0\.1:9;' "${TMP}/nginx-reality-only.conf" \
    && grep -q 'www.example.com.*127.0.0.1:10444' "${TMP}/nginx-reality-only.conf" \
    && ! grep -qE 'default[[:space:]]+127\.0\.0\.1:10444;' "${TMP}/nginx-reality-only.conf"; then
    ok "v2.5.2 仅Reality未知SNI进黑洞不打入站"
else bad "v2.5.2 仅Reality default路由"; fi
CFG_FEATURES="reality,camo"; CFG_CAMO_DOMAIN="www.example.com"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
write_nginx_config "${TMP}/nginx-reality-camo.conf"
grep -qE 'default[[:space:]]+127\.0\.0\.1:11443;' "${TMP}/nginx-reality-camo.conf" \
    && ok "v2.5.2 有伪装站未知SNI仍落伪装站" \
    || bad "v2.5.2 有伪装站default路由"

# 3) vless flow=xtls-rprx-vision-udp443 映射接受
U="123e4567-e89b-12d3-a456-426614174000"
parse_outbound_link "vless://${U}@203.0.113.5:443?security=reality&sni=www.microsoft.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision-udp443&type=tcp#VL443" "${TMP}/link-vless-udp443.json" \
    && [ "$(jq -r '.flow' "${TMP}/link-vless-udp443.json")" = "xtls-rprx-vision" ] \
    && ok "v2.5.2 vless flow udp443变体映射" || bad "v2.5.2 vless flow udp443映射"

# 4) Clash YAML SS2022 password 引号/反斜杠转义
mkdir -p "${TMP}/v252-creds2"
printf '{"bindings":"all","ss_user_psk":"x\\"y\\\\z"}' > "${TMP}/v252-creds2/direct.json"
CREDENTIALS_DIR="${TMP}/v252-creds2"; CFG_FEATURES="ss2022"
CFG_SS_SERVER_PSK='a"b\c'; CFG_SS_PORT=23456
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""; CFG_NODE_NAME_PREFIX=""
V252_YAML="$(print_client_info yaml)"
if grep -qF 'password: "a\"b\\c:x\"y\\z"' <<< "${V252_YAML}"; then
    ok "v2.5.2 YAML SS2022密码转义"
else bad "v2.5.2 YAML密码转义: ${V252_YAML}"; fi
CREDENTIALS_DIR="${V252_CRED_SAVE}"; CFG_FEATURES="${V252_FEAT_SAVE}"


# ---- v2.5.3 九项修复回归 ----
# 1) CACHE_DIR 属主归 nginx worker（www-data），子目录预建
V253_CHOWN_LOG="${TMP}/v253-chown.log"; : > "${V253_CHOWN_LOG}"
( id() { [ "$1" = "www-data" ] && return 0; command id "$@"; }
  chown() { printf '%s\n' "$*" >> "${V253_CHOWN_LOG}"; }
  ensure_dir_perms ) >/dev/null 2>&1
if grep -q "www-data:www-data ${CACHE_DIR}" "${V253_CHOWN_LOG}" \
    && grep -q "www-data:www-data ${CACHE_DIR}/client_body" "${V253_CHOWN_LOG}" \
    && [ -d "${CACHE_DIR}/proxy" ] \
    && ! grep -q "${SERVICE_USER}:${SERVICE_USER} ${CACHE_DIR}" "${V253_CHOWN_LOG}"; then
    ok "v2.5.3 CACHE_DIR属主为nginx worker"
else bad "v2.5.3 CACHE_DIR属主: $(cat "${V253_CHOWN_LOG}")"; fi

WARP_KP253="$(gen_wg_keypair /nonexistent)"

# 3) 链接端口前导零规范化（ss/trojan 统一）
parse_outbound_link "ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ@203.0.113.5:0443#SS253" \
    "${TMP}/v253-ss.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.server_port' "${TMP}/v253-ss.json")" = "443" ] \
    && parse_outbound_link "trojan://pw253@203.0.113.5:08443?sni=example.com#TJ253" \
        "${TMP}/v253-tj.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.server_port' "${TMP}/v253-tj.json")" = "8443" ] \
    && ok "v2.5.3 链接端口前导零规范化" || bad "v2.5.3 端口前导零"

# 5) remove-outbound 子 shell 失败/成功后父 shell 清事务标记（不二次回滚）
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
printf '{}' > "${OUTBOUNDS_DIR}/v253-rm.json"
V253_RM_FAIL="$( ( require_installed() { :; }
    confirm() { return 0; }
    begin_change() { CHANGE_BACKUP="${TMP}/v253-backup"; CF_JOURNAL_FILE="${TMP}/v253-journal"; }
    install_traps() { :; }
    finish_change() { return 1; }
    die() { printf 'backup=[%s] journal=[%s]' "${CHANGE_BACKUP}" "${CF_JOURNAL_FILE}"; exit 99; }
    cmd_remove_outbound v253-rm ) 2>&1 )"
printf '{}' > "${OUTBOUNDS_DIR}/v253-rm.json"
V253_RM_OK="$( ( require_installed() { :; }
    confirm() { return 0; }
    begin_change() { CHANGE_BACKUP="${TMP}/v253-backup"; CF_JOURNAL_FILE="${TMP}/v253-journal"; }
    install_traps() { :; }
    finish_change() { CHANGE_BACKUP=""; CF_JOURNAL_FILE=""; return 0; }
    cmd_remove_outbound v253-rm >/dev/null 2>&1
    printf 'backup=[%s] journal=[%s]' "${CHANGE_BACKUP}" "${CF_JOURNAL_FILE}" ) 2>&1 )"
if [ "${V253_RM_FAIL}" = "backup=[] journal=[]" ] \
    && [ "${V253_RM_OK}" = "backup=[] journal=[]" ]; then
    ok "v2.5.3 remove-outbound不二次回滚且清journal"
else bad "v2.5.3 remove-outbound标记: fail=${V253_RM_FAIL} ok=${V253_RM_OK}"; fi

# 6) GitHub JSON 用 jq 解析：单行压缩 + 字段顺序变化
V253_ASSET="$(printf '%s' '{"assets":[{"digest":"sha256:abc123","browser_download_url":"https://example.com/a.tgz","name":"sing-box-1.0-linux-amd64.tar.gz"}]}' \
    | parse_release_asset "sing-box-1.0-linux-amd64.tar.gz")"
printf '%s' '{"assets":[],"tag_name":"v2.0.1"}' > "${TMP}/v253-release.json"
V253_LATEST="$(unset -f curl; SINGBOX_LITE_GITHUB_API="file://${TMP}/v253-release.json" github_latest_tag singbox)"
if [ "${V253_ASSET}" = "https://example.com/a.tgz abc123" ] \
    && [ "${V253_LATEST}" = "2.0.1" ]; then
    ok "v2.5.3 GitHub JSON jq解析单行/字段序"
else bad "v2.5.3 GitHub JSON: asset=${V253_ASSET} latest=${V253_LATEST}"; fi

# 7/8/9) DDNS IP 变化刷新防回环 + SS 来源规则最前 + 显式 dns/resolver
CFG_FEATURES="ss2022"; CFG_SS_PORT=23458
CFG_SS_SERVER_PSK="dGVzdHBzay10ZXN0cHNrLXRlc3Rwc2s="
CFG_SS_ALLOW_IP="203.0.113.1"; CFG_WARP_ENABLED=0; CFG_WARP_READY=0
CFG_PUBLIC_IPV4="198.51.100.7"; CFG_PUBLIC_IPV6=""
CFG_VERSION="1.14.9"
gen_credentials direct all
write_singbox_config "${CONFIG_PATH}"
CFG_PUBLIC_IPV4="198.51.100.8"
V253_RESTART_LOG="${TMP}/v253-restart.log"; : > "${V253_RESTART_LOG}"
( unit_state() { printf 'active'; }
  restart_service() { printf '%s\n' "$1" >> "${V253_RESTART_LOG}"; return 0; }
  BIN_PATH="${TMP}/fake-sing-box-check"
  refresh_config_for_public_ips ) >/dev/null 2>&1
V253_DDNS_RC=$?
python3 - "${CONFIG_PATH}" <<'PYEOF' && V253_CFG_OK=1 || V253_CFG_OK=0
import json, sys
cfg = json.load(open(sys.argv[1]))
assert cfg["dns"]["servers"] == [{"type": "local", "tag": "local"}], cfg["dns"]
assert cfg["dns"]["final"] == "local"
assert cfg["route"]["default_domain_resolver"] == "local"
rules = cfg["route"]["rules"]
assert rules[0].get("source_ip_cidr") == ["203.0.113.1/32"], rules[0]
assert rules[1] == {"auth_user": ["direct"], "action": "resolve"}, rules[1]
cidrs = rules[2]["ip_cidr"]
assert "198.51.100.8/32" in cidrs and "198.51.100.7/32" not in cidrs, cidrs
PYEOF
if [ "${V253_DDNS_RC}" -eq 0 ] && [ "${V253_CFG_OK}" -eq 1 ] \
    && grep -q 'singbox-lite.service' "${V253_RESTART_LOG}"; then
    ok "v2.5.3 DDNS刷新防回环+SS规则最前+dns/resolver显式"
else bad "v2.5.3 DDNS/dns/顺序 rc=${V253_DDNS_RC} cfg=${V253_CFG_OK}"; fi
CFG_SS_ALLOW_IP=""

# 4) remove_install_dirs 白名单补 assets/favicon/robots/ssl-quiet（预存目录只删已知）
mkdir -p "${WEB_ROOT}/assets" "${ETC_DIR}"
printf 'css' > "${WEB_ROOT}/assets/style.css"
printf 'svg' > "${WEB_ROOT}/favicon.svg"
printf 'txt' > "${WEB_ROOT}/robots.txt"
printf 'foreign' > "${WEB_ROOT}/keep-foreign.txt"
printf 'q' > "${ETC_DIR}/ssl-quiet-main"
printf 'q' > "${ETC_DIR}/ssl-quiet-camo"
printf 'foreign' > "${ETC_DIR}/keep-foreign.txt"
rm -f "${WEB_ROOT}/${MANAGED_MARKER}" "${ETC_DIR}/${MANAGED_MARKER}"
remove_install_dirs >/dev/null 2>&1
if [ ! -e "${WEB_ROOT}/assets" ] && [ ! -e "${WEB_ROOT}/favicon.svg" ] \
    && [ ! -e "${WEB_ROOT}/robots.txt" ] \
    && [ ! -e "${ETC_DIR}/ssl-quiet-main" ] \
    && [ ! -e "${ETC_DIR}/ssl-quiet-camo" ] \
    && [ -f "${WEB_ROOT}/keep-foreign.txt" ] \
    && [ -f "${ETC_DIR}/keep-foreign.txt" ]; then
    ok "v2.5.3 卸载白名单补全且保留外来文件"
else bad "v2.5.3 卸载白名单残留"; fi



# ---- v2.5.4 十一项修复回归 ----
# 5) 链接 host 格式校验
if parse_outbound_link "trojan://pw@999.999.999.999:443?sni=example.com#BAD" "${TMP}/v254-bad.json" >/dev/null 2>&1; then
    bad "v2.5.4 非法IP host应拒绝"
elif parse_outbound_link "trojan://pw@bad_host!:443?sni=example.com#BAD" "${TMP}/v254-bad.json" >/dev/null 2>&1; then
    bad "v2.5.4 非法主机名应拒绝"
elif parse_outbound_link "trojan://pw@relay.example.com.:443?sni=example.com#OK254" "${TMP}/v254-ok.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.server' "${TMP}/v254-ok.json")" = "relay.example.com" ]; then
    ok "v2.5.4 链接host格式校验"
else bad "v2.5.4 链接host校验"; fi

# 6/7) wireguard 必需字段校验 + dangers 私网全形式
printf '{"type":"wireguard","private_key":"x"}' > "${TMP}/v254-wg-bad.json"
validate_outbound_json "${TMP}/v254-wg-bad.json" >/dev/null 2>&1 \
    && bad "v2.5.4 wireguard缺字段应拒绝" || ok "v2.5.4 wireguard必需字段校验"
cat > "${TMP}/v254-wg-ok.json" <<'EOF'
{"type":"wireguard","tag":"wg254","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,
   "public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
   "allowed_ips":["0.0.0.0/0","::/0"]}]}
EOF
[ "$(validate_outbound_json "${TMP}/v254-wg-ok.json" 2>/dev/null)" = "wireguard" ] \
    && ok "v2.5.4 wireguard合法JSON接受" || bad "v2.5.4 wireguard合法JSON"
cat > "${TMP}/v254-dangers.json" <<'EOF'
{"type":"wireguard","private_key":"x","address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,"public_key":"y",
   "allowed_ips":["0:0:0:0:0:0:0:1/128","::ffff:127.0.0.1/128",
     "0.0.0.0/8","192.0.0.0/24","224.0.0.0/4","0.0.0.0/0","::/0"]}]}
EOF
V254_DANGERS="$(outbound_json_dangers "${TMP}/v254-dangers.json")"
V254_DCOUNT="$(printf '%s\n' "${V254_DANGERS}" | grep -c 'allowed_ips=')"
[ "${V254_DCOUNT}" -eq 5 ] \
    && ok "v2.5.4 dangers展开/mapped/保留段全检出" \
    || bad "v2.5.4 dangers检出数=${V254_DCOUNT}: ${V254_DANGERS}"

# 6) wireguard 出站注入 endpoints 而非 outbounds
CFG_FEATURES="ss2022"; CFG_SS_PORT=23459
CFG_SS_SERVER_PSK="dGVzdHBzay10ZXN0cHNrLXRlc3Rwc2s="
CFG_WARP_ENABLED=0; CFG_WARP_READY=0
CFG_PUBLIC_IPV4="198.51.100.9"; CFG_PUBLIC_IPV6=""
mkdir -p "${OUTBOUNDS_DIR}"
cp "${TMP}/v254-wg-ok.json" "${OUTBOUNDS_DIR}/wg254.json"
gen_credentials direct all
gen_credentials wg254 ss2022
write_singbox_config "${TMP}/v254-config.json"
python3 - "${TMP}/v254-config.json" <<'PYEOF' && V254_EP_OK=1 || V254_EP_OK=0
import json, sys
cfg = json.load(open(sys.argv[1]))
assert all(o["type"] != "wireguard" for o in cfg["outbounds"]), cfg["outbounds"]
eps = cfg.get("endpoints") or []
assert len(eps) == 1 and eps[0]["type"] == "wireguard" and eps[0]["tag"] == "wg254", eps
assert any(r.get("outbound") == "wg254" for r in cfg["route"]["rules"]), cfg["route"]
PYEOF
rm -f "${OUTBOUNDS_DIR}/wg254.json" "${CREDENTIALS_DIR}/wg254.json"
[ "${V254_EP_OK}" -eq 1 ] \
    && ok "v2.5.4 wireguard注入endpoints" || bad "v2.5.4 wireguard endpoints注入"

# 11) 中转 outbound JSON 转义
CFG_FEATURES="ss2022"; CFG_SS_PORT=23460
CFG_SS_SERVER_PSK='a"b\c'; CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
gen_credentials direct all
V254_OUT="$(print_client_info outbound)"
printf '%s' "${V254_OUT}" | sed -n '/^{$/,/^}$/p' | jq -e '.server=="203.0.113.10"' >/dev/null \
    && ok "v2.5.4 中转JSON转义可解析" || bad "v2.5.4 中转JSON转义: ${V254_OUT}"

# 3) 临时客户端 dns/resolver（静态断言两处生成点）
if grep -A2 'warp_egress_ip()' "${SCRIPT_DIR}/install.sh" >/dev/null \
    && [ "$(grep -c 'default_domain_resolver.: .local' "${SCRIPT_DIR}/install.sh")" -ge 3 ]; then
    ok "v2.5.4 临时客户端dns/resolver"
else bad "v2.5.4 临时客户端dns/resolver"; fi

# 1/2/8/9/10) 静态断言：DDNS 落盘顺序/同目录临时文件/回滚删用户/
# require_root/load_input 无空转
V254_INSTALL="${SCRIPT_DIR}/install.sh" python3 - <<'PYEOF' && ok "v2.5.4 DDNS顺序/原子mv/回滚用户/root/空转" || bad "v2.5.4 静态断言"
import os
s = open(os.environ["V254_INSTALL"]).read()
ddns = s[s.index("cmd_ddns_inner()"):s.index("cmd_ddns() {")]
assert ddns.index("refresh_config_for_public_ips") < ddns.index("write_env_file"), "ddns order"
refresh = s[s.index("refresh_config_for_public_ips()"):s.index("cmd_ddns_inner()")]
assert 'mktemp "${cfg_dir}/.config.' in refresh and "/tmp/singbox-lite-config" not in refresh
rollback = s[s.index("rollback_change()"):s.index("finish_change()")]
assert 'userdel "${SERVICE_USER}"' in rollback
assert "cmd_ddns() {\n    require_root" in s
assert "cmd_renew_cert() {\n    require_root" in s
load = s[s.index("load_input()"):s.index("validate_feature_selection()", s.index("load_input()"))] if "validate_feature_selection()" in s[s.index("load_input()"):] else s[s.index("load_input()"):s.index("load_input()")+6000]
assert "normalize_cfg_ports" not in load
PYEOF



# ---- v2.5.5 八项修复回归 ----
# 1) sing-box 版本条件输出 dns/resolver：1.11 省略、1.12+ 输出、
#    探不到保守省略；三处生成点一致（主配置实际生成验证，
#    临时客户端静态断言走同一 helper）
printf '#!/bin/sh\nif [ "$1" = version ]; then echo "sing-box version 1.11.15"; fi\nexit 0\n' \
    > "${TMP}/v255-sb111"; chmod +x "${TMP}/v255-sb111"
printf '#!/bin/sh\nif [ "$1" = version ]; then echo "sing-box version 1.12.0"; fi\nexit 0\n' \
    > "${TMP}/v255-sb112"; chmod +x "${TMP}/v255-sb112"
CFG_FEATURES="ss2022"; CFG_SS_PORT=23461
CFG_SS_SERVER_PSK="dGVzdHBzay10ZXN0cHNrLXRlc3Rwc2s="
CFG_WARP_ENABLED=0; CFG_WARP_READY=0; CFG_SS_ALLOW_IP=""
CFG_PUBLIC_IPV4="198.51.100.11"; CFG_PUBLIC_IPV6=""
gen_credentials direct all
V255_BIN_SAVE="${BIN_PATH}"; V255_VER_SAVE="${CFG_VERSION}"
BIN_PATH="${TMP}/v255-sb111"; CFG_VERSION="1.11.15"
write_singbox_config "${TMP}/v255-cfg111.json"
BIN_PATH="${TMP}/v255-sb112"; CFG_VERSION="1.12.0"
write_singbox_config "${TMP}/v255-cfg112.json"
BIN_PATH="${TMP}/v255-no-such-bin"; CFG_VERSION=""
write_singbox_config "${TMP}/v255-cfgunknown.json"
BIN_PATH="${V255_BIN_SAVE}"; CFG_VERSION="${V255_VER_SAVE}"
python3 - "${TMP}/v255-cfg111.json" "${TMP}/v255-cfg112.json" \
    "${TMP}/v255-cfgunknown.json" <<'PYEOF' && V255_DNS_OK=1 || V255_DNS_OK=0
import json, sys
old, new, unknown = (json.load(open(f)) for f in sys.argv[1:4])
assert "dns" not in old and "default_domain_resolver" not in old["route"], old
assert new["dns"]["servers"] == [{"type": "local", "tag": "local"}], new["dns"]
assert new["route"]["default_domain_resolver"] == "local"
assert "dns" not in unknown and "default_domain_resolver" not in unknown["route"]
PYEOF
if [ "${V255_DNS_OK}" -eq 1 ] \
    && [ "$(grep -c 'singbox_supports_modern_dns' "${SCRIPT_DIR}/install.sh")" -ge 4 ]; then
    ok "v2.5.5 sing-box版本条件dns/resolver三处一致"
else bad "v2.5.5 版本条件dns"; fi

# 3) refresh 临时文件残留：白名单 + 刷新前清理
mkdir -p "${ETC_DIR}"; rm -f "${ETC_DIR}/${MANAGED_MARKER}"
printf 'x' > "${ETC_DIR}/.config.AbC123"
printf 'x' > "${ETC_DIR}/.config-bak.XyZ789"
printf 'foreign' > "${ETC_DIR}/keep-foreign.txt"
remove_install_dirs >/dev/null 2>&1
if [ ! -e "${ETC_DIR}/.config.AbC123" ] \
    && [ ! -e "${ETC_DIR}/.config-bak.XyZ789" ] \
    && [ -f "${ETC_DIR}/keep-foreign.txt" ]; then
    ok "v2.5.5 refresh临时文件入卸载白名单"
else bad "v2.5.5 refresh临时文件白名单"; fi

# 5) wireguard CIDR 校验 + dangers 非标准私网/含空格分词安全
cat > "${TMP}/v255-wg-badcidr.json" <<'EOF'
{"type":"wireguard","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/99"],
 "peers":[{"address":"203.0.113.20","port":51820,
   "public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
   "allowed_ips":["0.0.0.0/0"]}]}
EOF
validate_outbound_json "${TMP}/v255-wg-badcidr.json" >/dev/null 2>&1 \
    && bad "v2.5.5 wireguard非法CIDR应拒绝" || ok "v2.5.5 wireguard CIDR校验"
sed -i 's|172.16.0.2/99|172.16.0.2/32|; s|0.0.0.0/0|10.0.0.0/08|' \
    "${TMP}/v255-wg-badcidr.json"
validate_outbound_json "${TMP}/v255-wg-badcidr.json" >/dev/null 2>&1 \
    && bad "v2.5.5 wireguard前导零CIDR应拒绝" || ok "v2.5.5 wireguard CIDR前导零拒绝"
cat > "${TMP}/v255-dangers.json" <<'EOF'
{"type":"wireguard","private_key":"x","address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,"public_key":"y",
   "allowed_ips":["127.1/32","0x7f000001/32","10.0.0.0 /8","0.0.0.0/0"]}]}
EOF
V255_DANGERS="$(outbound_json_dangers "${TMP}/v255-dangers.json")"
V255_DCOUNT="$(printf '%s\n' "${V255_DANGERS}" | grep -c 'allowed_ips=')"
[ "${V255_DCOUNT}" -eq 2 ] \
    && ok "v2.5.5 dangers非标准私网检出且含空格不分词" \
    || bad "v2.5.5 dangers检出数=${V255_DCOUNT}: ${V255_DANGERS}"
# 5) wireguard 展示 peers 地址 + UDP 原生
cat > "${TMP}/v255-wg-show.json" <<'EOF'
{"type":"wireguard","private_key":"x","address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,"public_key":"y",
   "allowed_ips":["0.0.0.0/0"]},
  {"address":"203.0.113.21","port":51821,"public_key":"z",
   "allowed_ips":["::/0"]}]}
EOF
if [ "$(outbound_endpoint_display "${TMP}/v255-wg-show.json")" = "203.0.*.*:51820（共 2 个 peer）" ] \
    && [ "$(outbound_udp_note wireguard)" = "UDP 原生支持" ]; then
    ok "v2.5.5 wireguard展示peers+UDP原生"
else bad "v2.5.5 wireguard展示: $(outbound_endpoint_display "${TMP}/v255-wg-show.json")"; fi

# 7) vmess 与普通链接单标签主机名一致接受、纯数字拒绝
V255_VMESS_JSON='{"v":"2","ps":"vm255","add":"relay1","port":"443","id":"123e4567-e89b-12d3-a456-426614174000","aid":"0","net":"tcp","type":"none","host":"","path":"","tls":""}'
V255_VMESS_B64="$(printf '%s' "${V255_VMESS_JSON}" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
if parse_outbound_link "vmess://${V255_VMESS_B64}" "${TMP}/v255-vmess.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.server' "${TMP}/v255-vmess.json")" = "relay1" ] \
    && parse_outbound_link "trojan://pw@relay1:443?sni=example.com#T255" \
        "${TMP}/v255-trojan.json" >/dev/null 2>&1; then
    ok "v2.5.5 vmess/普通链接单标签主机名一致"
else bad "v2.5.5 单标签主机名一致性"; fi
V255_VMESS_BAD="$(printf '%s' "${V255_VMESS_JSON}" | sed 's/"relay1"/"12345"/' \
    | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
parse_outbound_link "vmess://${V255_VMESS_BAD}" "${TMP}/v255-vmess-bad.json" >/dev/null 2>&1 \
    && bad "v2.5.5 vmess纯数字主机应拒绝" || ok "v2.5.5 vmess纯数字主机拒绝"

# 2/4/8) 静态断言：require_root 在 acquire_lock 前、回滚条件清
# CFG_USER_CREATED、warp rebuild 失败清 journal、refresh 清残留
V255_INSTALL="${SCRIPT_DIR}/install.sh" python3 - <<'PYEOF' && ok "v2.5.5 root顺序/回滚标记/warp journal/refresh清残留" || bad "v2.5.5 静态断言"
import os
s = open(os.environ["V255_INSTALL"]).read()
main = s[s.index('    install_traps\n    # 写命令先 require_root'):]
assert main.index("require_root; acquire_lock") < main.index('case "${cmd}" in\n        install)')
assert "show|list-outbounds|status|doctor|test-nodes|logs|check-update) ;;" in main
rollback = s[s.index("rollback_change()"):s.index("finish_change()")]
assert rollback.index('if [ "${CREATED_USER}" -eq 1 ]; then') \
    < rollback.index("CFG_USER_CREATED=0")
assert rollback.count("CFG_USER_CREATED=0") == 1
rebuild = s[s.index("cmd_warp_rebuild()"):s.index("cmd_warp() {")]
assert 'write_env_file\n        CHANGE_BACKUP=""\n        CF_JOURNAL_FILE=""' in rebuild
refresh = s[s.index("refresh_config_for_public_ips()"):s.index("cmd_ddns_inner()")]
assert 'for stale in "${cfg_dir}"/.config.* "${cfg_dir}"/.config-bak.*' in refresh
PYEOF



# ---- v2.5.6 八项修复回归 ----
# 1) ACME_HOME 运行期产物入卸载白名单（预存目录只删脚本文件）
mkdir -p "${ACME_HOME}/example.com_ecc" "${ACME_HOME}/other_ecc"
rm -f "${ACME_HOME}/${MANAGED_MARKER}"
printf 'x' > "${ACME_HOME}/example.com_ecc/example.com.key"
printf 'x' > "${ACME_HOME}/http.header"
printf 'x' > "${ACME_HOME}/acme.sh.env"
printf 'foreign' > "${ACME_HOME}/keep-foreign.txt"
remove_install_dirs >/dev/null 2>&1
if [ ! -e "${ACME_HOME}/example.com_ecc" ] \
    && [ ! -e "${ACME_HOME}/other_ecc" ] \
    && [ ! -e "${ACME_HOME}/http.header" ] \
    && [ ! -e "${ACME_HOME}/acme.sh.env" ] \
    && [ -f "${ACME_HOME}/keep-foreign.txt" ]; then
    ok "v2.5.6 ACME运行期产物入卸载白名单"
else bad "v2.5.6 ACME白名单"; fi

# 4) 宽网段覆盖私网检出 + 等价全量写法不报
cat > "${TMP}/v256-dangers.json" <<'EOF'
{"type":"wireguard","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,
   "public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
   "allowed_ips":["128.0.0.0/1","8000::/1","8.0.0.0/8",
     "0.0.0.0/0","::0/0","0000::/0"]}]}
EOF
V256_DANGERS="$(outbound_json_dangers "${TMP}/v256-dangers.json")"
V256_DCOUNT="$(printf '%s\n' "${V256_DANGERS}" | grep -c 'allowed_ips=')"
if [ "${V256_DCOUNT}" -eq 2 ] \
    && grep -q '128.0.0.0/1' <<< "${V256_DANGERS}" \
    && grep -q '8000::/1' <<< "${V256_DANGERS}"; then
    ok "v2.5.6 宽网段覆盖私网检出且等价全量不报"
else bad "v2.5.6 宽网段检出数=${V256_DCOUNT}: ${V256_DANGERS}"; fi

# 5) wireguard peers address/密钥格式校验 + system 高危识别
cat > "${TMP}/v256-wg.json" <<'EOF'
{"type":"wireguard","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/32"],
 "peers":[{"address":"bad host!","port":51820,
   "public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
   "allowed_ips":["0.0.0.0/0"]}]}
EOF
ASSUME_YES=1 validate_outbound_json "${TMP}/v256-wg.json" >/dev/null 2>&1 \
    && bad "v2.5.6 wireguard非法peer address应拒绝" \
    || ok "v2.5.6 wireguard peer address校验"
sed -i 's/bad host!/203.0.113.20/; s/"private_key":"A*/"private_key":"short/' \
    "${TMP}/v256-wg.json"
ASSUME_YES=1 validate_outbound_json "${TMP}/v256-wg.json" >/dev/null 2>&1 \
    && bad "v2.5.6 wireguard非法private_key应拒绝" \
    || ok "v2.5.6 wireguard private_key格式校验"
cat > "${TMP}/v256-wg2.json" <<'EOF'
{"type":"wireguard","private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
 "address":["172.16.0.2/32"],
 "peers":[{"address":"203.0.113.20","port":51820,"public_key":"badkey",
   "allowed_ips":["0.0.0.0/0"]}]}
EOF
ASSUME_YES=1 validate_outbound_json "${TMP}/v256-wg2.json" >/dev/null 2>&1 \
    && bad "v2.5.6 wireguard非法public_key应拒绝" \
    || ok "v2.5.6 wireguard public_key格式校验"
sed -i 's/"public_key":"badkey"/"public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="/; s/^{/{"system":true,/' \
    "${TMP}/v256-wg2.json"
V256_SYS="$(outbound_json_dangers "${TMP}/v256-wg2.json")"
if grep -q 'system=true' <<< "${V256_SYS}" \
    && ! grep -q '未知顶层字段 system' <<< "${V256_SYS}"; then
    ok "v2.5.6 wireguard system字段高危识别"
else bad "v2.5.6 system识别: ${V256_SYS}"; fi

# 7) 前缀纯分隔符统一拒绝（helper + 改前缀命令）
if node_name_prefix_pure_separators "---" \
    && node_name_prefix_pure_separators "_-_" \
    && ! node_name_prefix_pure_separators "none" \
    && ! node_name_prefix_pure_separators "" \
    && ! node_name_prefix_pure_separators "HK-01"; then
    ok "v2.5.6 前缀纯分隔符判定"
else bad "v2.5.6 前缀纯分隔符判定"; fi
( cmd_set_node_name_prefix "---" ) >/dev/null 2>&1 \
    && bad "v2.5.6 改前缀纯分隔符应拒绝" \
    || ok "v2.5.6 改前缀纯分隔符拒绝"

# 2/3/6/8) 静态断言：交互先探IP、升级重写配置、回滚原子mv、
# journal 逐条核对
V256_INSTALL="${SCRIPT_DIR}/install.sh" python3 - <<'PYEOF' && ok "v2.5.6 交互探IP/升级重写/原子回滚/journal逐条" || bad "v2.5.6 静态断言"
import os
s = open(os.environ["V256_INSTALL"]).read()
collect = s[s.index("collect_selected_domains()"):s.index("install_probe_and_dns_check()")]
assert collect.index("detect_public_ipv4") < collect.index("reality_target_error")
assert 'CFG_PUBLIC_IPV4_SOURCE="auto"' in collect
upd = s[s.index("cmd_update_singbox()"):s.index("migrate_state()")]
assert 'BIN_PATH="${TMP_DIR}/sing-box"' in upd
assert '( write_singbox_config "${new_cfg}" )' in upd
assert '"${TMP_DIR}/sing-box" check -c "${new_cfg}"' in upd
assert 'mv "${old_cfg_bak}" "${CONFIG_PATH}"' in upd
assert "换二进制并按新版重写配置" in upd
refresh = s[s.index("refresh_config_for_public_ips()"):s.index("cmd_ddns_inner()")]
assert 'mv "${bak}" "${CONFIG_PATH}"' in refresh
assert 'cp "${bak}" "${CONFIG_PATH}"' not in refresh
journal = s[s.index("cf_journal_rollback()"):s.index("cf_api_raw()")]
assert ".[0].id" not in journal and ".[0].content" not in journal
assert "[.id, .content] | @tsv" in journal
# load_input/apply_cli 两处纯分隔符拒绝
assert s.count("node_name_prefix_pure_separators") >= 4
PYEOF

# ---- v2.5.7 七项修复回归 ----
systemctl() { return 0; }
SERVICE_USER="$(id -un)"
mkdir -p "${ETC_DIR}" "${ACME_HOME}" "${CERT_BACKUP_DIR}" "$(dirname "${BIN_PATH}")"
printf '#!/bin/sh\nexit 0\n' > "${BIN_PATH}"; chmod +x "${BIN_PATH}"
# 记录型 mock acme（--issue 失败，复用备份分支必须注册续期）
cat > "${ACME_HOME}/acme.sh" <<MOCKACME257
#!/bin/sh
printf '%s\n' "\$*" >> "${TMP}/acme-mock.log"
case " \$* " in
    *" --issue "*) exit 1 ;;
    *" --renew "*) exit 0 ;;
    *" --install-cert "*)
        _d=""; _fc=""; _kf=""; _home=""
        while [ \$# -gt 0 ]; do
            case "\$1" in
                -d) _d="\$2"; shift 2 ;;
                --fullchain-file) _fc="\$2"; shift 2 ;;
                --key-file) _kf="\$2"; shift 2 ;;
                --home) _home="\$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        if [ -n "\$_d" ] && [ -n "\$_home" ]; then
            mkdir -p "\$_home/\${_d}_ecc"
            printf "Le_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
                "\$_fc" "\$_kf" >> "\$_home/\${_d}_ecc/\${_d}.conf"
        fi
        exit 0 ;;
esac
exit 0
MOCKACME257
chmod +x "${ACME_HOME}/acme.sh"

# 1a) 同主域名合并证书删 cdn：同步删DNS/规则，证书域名保留，合并证书
# 与注册不动，续期继续覆盖两域名
CFG_FEATURES="anytls,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www257"; CFG_CDN_PREFIX="cdn257"
CFG_CAMO_DOMAIN="www257.example.com"; CFG_CDN_DOMAIN="cdn257.example.com"
CFG_TOKEN="test-token-dummy"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
CFG_CDN_ORIGIN_PORT=23456; CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
CFG_NODE_NAME_PREFIX=""; CFG_WARP_ENABLED=0
gen_credentials direct all
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www257.example.com \
    www257.example.com,cdn257.example.com
make_test_cert "${CERT_BACKUP_DIR}/v257-cert.pem" \
    "${CERT_BACKUP_DIR}/v257-key.pem" 365 www257.example.com
rm -rf "${ACME_HOME}/www257.example.com_ecc"
mkdir -p "${ACME_HOME}/www257.example.com_ecc"
printf "Le_Domain='www257.example.com'\nLe_Alt='cdn257.example.com'\nLe_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
    "${CERT_PATH}" "${KEY_PATH}" \
    > "${ACME_HOME}/www257.example.com_ecc/www257.example.com.conf"
write_env_file
if (ASSUME_YES=1 cmd_disable cdn) >"${TMP}/v257-disable-cdn.log" 2>&1; then
    read_env_file
    if [ "${CFG_FEATURES}" = "anytls,camo" ] \
        && [ "${CFG_CDN_RETAINED}" = "1" ] \
        && [ "${CFG_CDN_DOMAIN}" = "cdn257.example.com" ] \
        && [ "$(cert_sans "${CERT_PATH}" | tr '\n' ',')" = "www257.example.com,cdn257.example.com," ] \
        && acme_registration_matches "www257.example.com,cdn257.example.com" "${CERT_PATH}" "${KEY_PATH}" \
        && (cmd_renew_cert) >>"${TMP}/v257-disable-cdn.log" 2>&1; then
        ok "v2.7.0 删cdn同步删DNS/规则且保留证书域名/注册+续期"
    else bad "v2.5.7 删cdn证书: feat=${CFG_FEATURES} sans=$(cert_sans "${CERT_PATH}" | tr '\n' ',') log=$(cat "${TMP}/v257-disable-cdn.log")"; fi
else bad "v2.5.7 删cdn应成功: $(cat "${TMP}/v257-disable-cdn.log")"; fi

# 1b) 同主域名合并证书禁用 camo：剩余 cdn 域名同理，
# 旧合并注册（首域名 www257）被清理
CFG_FEATURES="reality,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www257"; CFG_CDN_PREFIX="cdn257"
CFG_CAMO_DOMAIN="www257.example.com"; CFG_CDN_DOMAIN="cdn257.example.com"
CFG_CDN_ORIGIN_PORT=23456; CFG_CDN_PATH="/test-secret-path"
CFG_REALITY_TARGET="www.debian.org"
CFG_REALITY_PRIVATE_KEY="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
CFG_REALITY_PUBLIC_KEY="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
CFG_REALITY_SHORT_ID="0123abcd"
gen_credentials direct all
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www257.example.com \
    www257.example.com,cdn257.example.com
make_test_cert "${CERT_BACKUP_DIR}/v257cdn-cert.pem" \
    "${CERT_BACKUP_DIR}/v257cdn-key.pem" 365 cdn257.example.com
rm -rf "${ACME_HOME}/www257.example.com_ecc" "${ACME_HOME}/cdn257.example.com_ecc"
mkdir -p "${ACME_HOME}/www257.example.com_ecc"
printf "Le_Domain='www257.example.com'\nLe_Alt='cdn257.example.com'\nLe_RealFullChainPath='%s'\nLe_RealKeyPath='%s'\n" \
    "${CERT_PATH}" "${KEY_PATH}" \
    > "${ACME_HOME}/www257.example.com_ecc/www257.example.com.conf"
write_env_file
if (ASSUME_YES=1 cmd_disable camo) >"${TMP}/v257-disable-camo.log" 2>&1; then
    read_env_file
    if [ "${CFG_FEATURES}" = "reality,cdn" ] \
        && [ "$(cert_sans "${CERT_PATH}" | tr '\n' ',')" = "cdn257.example.com," ] \
        && acme_registration_matches "cdn257.example.com" "${CERT_PATH}" "${KEY_PATH}" \
        && [ ! -d "${ACME_HOME}/www257.example.com_ecc" ] \
        && (cmd_renew_cert) >>"${TMP}/v257-disable-camo.log" 2>&1; then
        ok "v2.5.7 合并证书删camo后剩余域名精确证书+注册+续期"
    else bad "v2.5.7 删camo证书: feat=${CFG_FEATURES} sans=$(cert_sans "${CERT_PATH}" | tr '\n' ',') log=$(cat "${TMP}/v257-disable-camo.log")"; fi
else bad "v2.5.7 删camo应成功: $(cat "${TMP}/v257-disable-camo.log")"; fi

# 2) 仅 cdn 启用时分主域名判断不看保留的旧 camo zone：
# ensure_cf_for_feature 不探针未启用 camo 的旧 zone
CFG_FEATURES="cdn"; CFG_ZONE="example.org"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_PREFIX="cdn"; CFG_CDN_DOMAIN=""
derive_domains
if ! separate_camo_zone && separate_camo_zone_retained \
    && [ "${CFG_SEPARATE_CAMO_ZONE}" = "0" ] \
    && [ "${CFG_CDN_DOMAIN}" = "cdn.example.org" ]; then
    ok "v2.5.7 仅cdn时separate只看已启用功能"
else bad "v2.5.7 separate判断: flag=${CFG_SEPARATE_CAMO_ZONE} cdn=${CFG_CDN_DOMAIN}"; fi
CFG_FEATURES="cdn,camo"
if separate_camo_zone; then
    ok "v2.5.7 camo启用时分主域名判断恢复"
else bad "v2.5.7 camo启用separate应为真"; fi
CFG_FEATURES="cdn"; CFG_TOKEN="test-token-dummy"
: > "${TMP}/v257-probed.log"
( cf_verify_token() { return 0; }
  cf_list_zones() { printf '[]'; }
  cf_zone_id_for() { printf 'id-%s' "$1"; }
  cf_probe_zone() { printf '%s\n' "$1" >> "${TMP}/v257-probed.log"; return 0; }
  CF_OPTIONAL_MISSING=""
  ensure_cf_for_feature cdn ) >/dev/null 2>&1
if [ "$(cat "${TMP}/v257-probed.log")" = "id-example.org" ]; then
    ok "v2.5.7 仅cdn改域名不探针未启用camo旧zone"
else bad "v2.5.7 探针zone: $(cat "${TMP}/v257-probed.log")"; fi

# 3a) status 只显示当前证书组，残留旧 camo-cert 不显示
CFG_FEATURES="anytls,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_DOMAIN="www257.example.com"; CFG_CDN_DOMAIN="cdn257.example.com"
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www257.example.com \
    www257.example.com,cdn257.example.com
make_test_cert "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" 365 www257.example.com
V257_STATUS="$(status_summary 2>/dev/null)"
if grep -q '证书 cert.pem 到期' <<< "${V257_STATUS}" \
    && ! grep -q 'camo-cert.pem' <<< "${V257_STATUS}"; then
    ok "v2.5.7 status不显示残留旧camo证书"
else bad "v2.5.7 status证书行: $(printf '%s' "${V257_STATUS}" | grep '证书')"; fi

# 3b/6) 卸载驱动：合并回同主域名残留 camo 证书对不误备份；
# 状态版本过高/损坏容错卸载（本地清理照常、输出明示）
cat > "${TMP}/v257-uninstall-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
export SINGBOX_LITE_PREFIX="$1"
source "$2/install.sh"
set +e
require_root() { :; }
require_systemd() { :; }
systemctl() { :; }
ASSUME_YES=1
UNINSTALL_FULL=0
cmd_uninstall
DRIVER
v257_uninstall_case() {
    # $1 目录 $2 STATE_VERSION 值
    rm -rf "$1"
    mkdir -p "$1/etc/singbox-lite" "$1/etc/systemd/system" "$1/run" \
             "$1/opt/singbox-lite" "$1/usr/local/bin"
    make_test_cert "$1/etc/singbox-lite/cert.pem" \
        "$1/etc/singbox-lite/key.pem" 365 www257.example.com \
        www257.example.com,cdn257.example.com
    make_test_cert "$1/etc/singbox-lite/camo-cert.pem" \
        "$1/etc/singbox-lite/camo-key.pem" 365 www257.example.com
    printf '{}' > "$1/etc/singbox-lite/config.json"
    cat > "$1/etc/singbox-lite/env" <<EOF
STATE_VERSION=$2
ZONE_NAME=example.com
CAMO_ZONE_NAME=example.com
CAMO_PREFIX=www257
CDN_PREFIX=cdn257
CAMO_DOMAIN=www257.example.com
CDN_DOMAIN=cdn257.example.com
FEATURES=anytls,cdn,camo
SINGBOX_PORT=443
EOF
}
v257_uninstall_case "${TMP}/v257-un-merge" "${STATE_VERSION}"
bash "${TMP}/v257-uninstall-driver.sh" "${TMP}/v257-un-merge" \
    "${SCRIPT_DIR}" >"${TMP}/v257-un-merge.log" 2>&1
if [ -f "${TMP}/v257-un-merge/root/singbox-lite-cert-backup/cert.pem" ] \
    && [ ! -e "${TMP}/v257-un-merge/root/singbox-lite-cert-backup/camo-cert.pem" ] \
    && [ ! -e "${TMP}/v257-un-merge/etc/singbox-lite/env" ]; then
    ok "v2.5.7 合并后卸载不误备份残留camo证书对"
else bad "v2.5.7 卸载误备份: $(ls -R "${TMP}/v257-un-merge/root" 2>/dev/null) log=$(cat "${TMP}/v257-un-merge.log")"; fi
v257_uninstall_case "${TMP}/v257-un-newer" 999
bash "${TMP}/v257-uninstall-driver.sh" "${TMP}/v257-un-newer" \
    "${SCRIPT_DIR}" >"${TMP}/v257-un-newer.log" 2>&1
if [ ! -e "${TMP}/v257-un-newer/etc/singbox-lite/env" ] \
    && [ -f "${TMP}/v257-un-newer/root/singbox-lite-cert-backup/cert.pem" ] \
    && grep -q '卸载容错继续' "${TMP}/v257-un-newer.log" \
    && grep -q '卸载完成' "${TMP}/v257-un-newer.log"; then
    ok "v2.5.7 状态版本过高容错卸载"
else bad "v2.5.7 版本过高卸载: $(cat "${TMP}/v257-un-newer.log")"; fi
v257_uninstall_case "${TMP}/v257-un-corrupt" corrupt
bash "${TMP}/v257-uninstall-driver.sh" "${TMP}/v257-un-corrupt" \
    "${SCRIPT_DIR}" >"${TMP}/v257-un-corrupt.log" 2>&1
if [ ! -e "${TMP}/v257-un-corrupt/etc/singbox-lite/env" ] \
    && grep -q 'STATE_VERSION 不合法' "${TMP}/v257-un-corrupt.log" \
    && grep -q '卸载完成' "${TMP}/v257-un-corrupt.log"; then
    ok "v2.5.7 状态版本损坏容错卸载"
else bad "v2.5.7 版本损坏卸载: $(cat "${TMP}/v257-un-corrupt.log")"; fi
# 普通读仍拒绝过高版本（容错只限卸载）
cat > "${ENV_PATH}" <<'EOF'
STATE_VERSION=999
FEATURES=reality
EOF
if (read_env_file) >/dev/null 2>&1; then
    bad "v2.5.7 普通读过高版本应拒绝"
else ok "v2.5.7 普通读过高版本仍拒绝"; fi
if read_env_file uninstall >/dev/null 2>&1 \
    && [ "${CFG_FEATURES}" = "reality" ]; then
    ok "v2.5.7 卸载容错读解析已知字段"
else bad "v2.5.7 卸载容错读: feat=${CFG_FEATURES}"; fi

# 4) ruleset PUT 后比较排除服务端元数据：upsert/remove 一次成功
if cf_rules_equal \
        '[{"ref":"a","id":"1","version":1,"last_updated":"t1","action_parameters":{"origin":{"port":8443},"id":"n1"}}]' \
        '[{"ref":"a","id":"2","version":2,"last_updated":"t2","created_on":"c","modified_on":"m","action_parameters":{"origin":{"port":8443},"id":"n2","version":3}}]' \
    && ! cf_rules_equal '[{"ref":"a","expression":"x"}]' \
        '[{"ref":"a","expression":"y","id":"2"}]'; then
    ok "v2.5.7 ruleset比较排除元数据保留语义"
else bad "v2.5.7 cf_rules_equal"; fi
cat > "${TMP}/v257-rules-state.json" <<'EOF'
[{"ref":"user-rule","expression":"(http.host eq \"other.example.com\")","action":"rewrite","id":"old-id","version":1,"last_updated":"2026-01-01T00:00:00Z"}]
EOF
: > "${TMP}/v257-rules-put.log"
( CF_JOURNAL_FILE=""
  cf_list_rulesets() { printf '[{"id":"rs1","phase":"http_request_origin","kind":"zone"}]'; }
  cf_ruleset_get_rules() { cat "${TMP}/v257-rules-state.json"; }
  cf_api() {
      printf 'PUT\n' >> "${TMP}/v257-rules-put.log"
      printf '%s' "$3" | jq -c '.rules | map(. + {id:"srv-new",version:99,last_updated:"2030-01-01T00:00:00Z",created_on:"c",modified_on:"m"})' \
          > "${TMP}/v257-rules-state.json.tmp"
      mv "${TMP}/v257-rules-state.json.tmp" "${TMP}/v257-rules-state.json"
      printf '{"success":true}'
  }
  cf_ruleset_upsert_rule zone123 http_request_origin \
      '{"ref":"singbox-lite-test","expression":"(http.host eq \"cdn257.example.com\")","action":"rewrite","action_parameters":{"origin":{"port":23456}},"description":"singbox-lite"}' \
      && cf_ruleset_remove_rule zone123 http_request_origin singbox-lite-test
) >"${TMP}/v257-rules.log" 2>&1
V257_PUTS="$(grep -c PUT "${TMP}/v257-rules-put.log")"
if [ "${V257_PUTS}" = "2" ] \
    && [ "$(jq -r '.[0].ref' "${TMP}/v257-rules-state.json")" = "user-rule" ] \
    && [ "$(jq 'length' "${TMP}/v257-rules-state.json")" = "1" ]; then
    ok "v2.5.7 ruleset元数据变化upsert/remove一次成功不误判并发"
else bad "v2.5.7 ruleset元数据: puts=${V257_PUTS} state=$(cat "${TMP}/v257-rules-state.json") log=$(cat "${TMP}/v257-rules.log")"; fi

# 5) sing-box 更新中断 trap 回滚旧二进制/配置+清理临时文件
mkdir -p "${TMP}/v257-upd-etc"
printf 'new-bin' > "${TMP}/v257-upd-bin"
printf 'old-bin' > "${TMP}/v257-upd-bin.old"
printf 'new-config' > "${TMP}/v257-upd-etc/config.json"
printf 'new-config-tmp' > "${TMP}/v257-upd-etc/.config.abc123"
printf 'old-config' > "${TMP}/v257-upd-etc/.config-bak.abc123"
: > "${TMP}/v257-upd-restart.log"
( BIN_PATH="${TMP}/v257-upd-bin"
  CONFIG_PATH="${TMP}/v257-upd-etc/config.json"
  SERVICE_USER="$(id -un)"
  systemctl() {
      case "$1" in
          restart) printf 'restart %s\n' "$2" >> "${TMP}/v257-upd-restart.log" ;;
      esac
      return 0
  }
  UPDATE_SINGBOX_NEW_CFG="${TMP}/v257-upd-etc/.config.abc123"
  UPDATE_SINGBOX_OLD_CFG_BAK="${TMP}/v257-upd-etc/.config-bak.abc123"
  UPDATE_SINGBOX_OLD_BIN="${TMP}/v257-upd-bin.old"
  UPDATE_SINGBOX_SWAP_ARMED=1
  install_traps
  kill -TERM "${BASHPID}"
) >"${TMP}/v257-upd.log" 2>&1
V257_UPD_RC=$?
if [ "${V257_UPD_RC}" -eq 143 ] \
    && [ "$(cat "${TMP}/v257-upd-bin")" = "old-bin" ] \
    && [ "$(cat "${TMP}/v257-upd-etc/config.json")" = "old-config" ] \
    && [ ! -e "${TMP}/v257-upd-etc/.config.abc123" ] \
    && [ ! -e "${TMP}/v257-upd-etc/.config-bak.abc123" ] \
    && grep -q 'restart singbox-lite.service' "${TMP}/v257-upd-restart.log"; then
    ok "v2.5.7 更新中断trap回滚旧二进制配置清临时文件重启"
else bad "v2.5.7 更新中断回滚: rc=${V257_UPD_RC} bin=$(cat "${TMP}/v257-upd-bin") cfg=$(cat "${TMP}/v257-upd-etc/config.json") log=$(cat "${TMP}/v257-upd.log")"; fi
# 未武装（换二进制前中断）只清临时文件、不动二进制/配置/不重启
printf 'cur-bin' > "${TMP}/v257-upd-bin"
printf 'cur-config' > "${TMP}/v257-upd-etc/config.json"
printf 'tmp1' > "${TMP}/v257-upd-etc/.config.def456"
printf 'tmp2' > "${TMP}/v257-upd-etc/.config-bak.def456"
: > "${TMP}/v257-upd-restart.log"
( BIN_PATH="${TMP}/v257-upd-bin"
  CONFIG_PATH="${TMP}/v257-upd-etc/config.json"
  systemctl() {
      case "$1" in
          restart) printf 'restart\n' >> "${TMP}/v257-upd-restart.log" ;;
      esac
      return 0
  }
  UPDATE_SINGBOX_NEW_CFG="${TMP}/v257-upd-etc/.config.def456"
  UPDATE_SINGBOX_OLD_CFG_BAK="${TMP}/v257-upd-etc/.config-bak.def456"
  UPDATE_SINGBOX_OLD_BIN=""
  UPDATE_SINGBOX_SWAP_ARMED=0
  rollback_update_singbox
) >/dev/null 2>&1
if [ "$(cat "${TMP}/v257-upd-bin")" = "cur-bin" ] \
    && [ "$(cat "${TMP}/v257-upd-etc/config.json")" = "cur-config" ] \
    && [ ! -e "${TMP}/v257-upd-etc/.config.def456" ] \
    && [ ! -e "${TMP}/v257-upd-etc/.config-bak.def456" ] \
    && [ ! -s "${TMP}/v257-upd-restart.log" ]; then
    ok "v2.5.7 更新未武装中断只清临时文件"
else bad "v2.5.7 更新未武装清理"; fi

# 7) 私网 CIDR 口径：192.0.0.0/24 收窄 + SIIT/6to4 内嵌私网
V257_CIDR_OK=1
for c in "::ffff:c000:0/120" "192.0.0.0/24" "::ffff:0:0:0/96" \
         "::ffff:0:7f00:0/104" "::ffff:0:c0a8:0/112" \
         "::ffff:0:c000:0/120" "2002::/16" "2002:7f00::/24" \
         "2002:c0a8::/32" "2002:6440::/26" "2002:c000::/40"; do
    cidr_covers_private "${c}" || V257_CIDR_OK=0
done
for c in "::ffff:c000:100/120" "192.0.1.0/24" "::ffff:0:c000:100/120" \
         "::ffff:0:808:808/128" "2002:808:808::/48" \
         "2002:c000:100::/40"; do
    cidr_covers_private "${c}" && V257_CIDR_OK=0
done
if [ "${V257_CIDR_OK}" -eq 1 ] \
    && is_private_ip "192.0.0.1" && ! is_private_ip "192.0.1.1" \
    && ! is_private_ip "::ffff:c000:101" \
    && is_private_ip "::ffff:0:7f00:1" \
    && is_private_ip "2002:c0a8:101::1"; then
    ok "v2.5.7 私网CIDR收窄192.0.0.0/24补SIIT与6to4"
else bad "v2.5.7 私网CIDR口径"; fi

# 静态断言：set-domain 合并清理、update 武装/解除、卸载容错读
V257_INSTALL="${SCRIPT_DIR}/install.sh" python3 - <<'PYEOF' && ok "v2.5.7 静态断言合并清理/更新武装/卸载容错" || bad "v2.5.7 静态断言"
import os
s = open(os.environ["V257_INSTALL"]).read()
sd = s[s.index("cmd_set_domain()"):s.index("version_newer()")]
assert 'rm -f "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}"' in sd
assert sd.index("issue_certs") < sd.index('rm -f "${CAMO_CERT_PATH}"')
assert sd.index("finish_change keep_backup") < sd.index('rm -f "${CAMO_CERT_PATH}"')
upd = s[s.index("cmd_update_singbox()"):s.index("migrate_state()")]
assert 'UPDATE_SINGBOX_NEW_CFG="${new_cfg}"' in upd
assert upd.index('cp -a "${BIN_PATH}"') < upd.index("UPDATE_SINGBOX_SWAP_ARMED=1")
assert upd.index("UPDATE_SINGBOX_SWAP_ARMED=1") < upd.index('install -m 0755 "${TMP_DIR}/sing-box"')
assert upd.count("UPDATE_SINGBOX_SWAP_ARMED=0") >= 2
trap = s[s.index("on_exit_trap()"):s.index("cert_key_matches()")]
assert trap.index("\n        rollback_update_singbox\n") < trap.index("\n    cleanup_tmp\n")
un = s[s.index("cmd_uninstall()"):]
assert "read_env_file uninstall || true" in un
dis = s[s.index("cmd_disable()"):s.index("cmd_set_port()")]
assert "cert_acme_registration_stale" in dis and "issue_certs" in dis
PYEOF


# ---- v2.5.8 cf_rules 归一化键排序与异常兜底 ----
if cf_rules_equal '[{"ref":"r","action":"route","id":"1","version":"2"}]' \
        '[{"version":"9","id":"7","action":"route","ref":"r"}]' \
    && ! cf_rules_equal 'not-json' 'also-not-json' \
    && ! cf_rules_equal '[{"ref":"r"}]' 'broken' \
    && ! cf_rules_equal '[{"ref":"r","action":"route"}]' '[{"ref":"r","action":"block"}]'; then
    ok "v2.5.8 cf_rules键序不同判相等、jq异常判不等"
else bad "v2.5.8 cf_rules归一化"; fi



# ---- v2.5.9 四项收尾 ----
# 2) acme_conf_set 多单引号/反斜杠/$/反引号往返，换行拒绝
printf "Le_Alt='old'\n" > "${TMP}/acme259.conf"
V259_VAL="a'b''c\\d\$e\`f&g|h.example.com"
acme_conf_set "${TMP}/acme259.conf" Le_Alt "${V259_VAL}"
V259_GOT="$(bash -c 'source "$1"; printf %s "${Le_Alt}"' _ "${TMP}/acme259.conf")"
if [ "${V259_GOT}" = "${V259_VAL}" ] \
    && ! acme_conf_set "${TMP}/acme259.conf" Le_Alt "$(printf 'a\nb')"; then
    ok "v2.5.9 acme_conf_set单引号等特殊字符转义往返"
else bad "v2.5.9 acme_conf_set: got=${V259_GOT}"; fi
# 3) 固定探针名 + 探针前强制清理残留（刚建的也清），不碰用户 TXT
# 前文把 cf_api_raw 换成了 stub，先恢复真实实现走 mock API
eval "$(sed -n '/^cf_api_raw()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
unset -f curl 2>/dev/null || true
CF_API_BASE="http://127.0.0.1:${MOCK_PORT}"
if ! kill -0 "${MOCK_PID}" 2>/dev/null; then
    python3 "${SCRIPT_DIR}/test/mock_cf.py" "${MOCK_PORT}" \
        "${TMP}/cf-state.json" "${TMP}/cf-requests.log" &
    MOCK_PID=$!
    sleep 0.5
fi
CFG_TOKEN=test-token-dummy
cf_api_raw POST "/zones/zone123/dns_records" \
    '{"type":"TXT","name":"_singbox-lite-probe.example.com","content":"singbox-lite-probe","ttl":60}' >/dev/null
cf_api_raw POST "/zones/zone123/dns_records" \
    '{"type":"TXT","name":"_singbox-lite-probe-cafebabe.example.com","content":"singbox-lite-probe","ttl":60}' >/dev/null
cf_api_raw POST "/zones/zone123/dns_records" \
    '{"type":"TXT","name":"_singbox-lite-probe.example.com","content":"user-owned-259","ttl":60}' >/dev/null
if cf_probe_zone zone123 0 >/dev/null 2>&1; then
    V259_MARKER="$(cf_api_raw GET "/zones/zone123/dns_records?type=TXT&per_page=100" \
        | jq '[.result[] | select(.content=="singbox-lite-probe")] | length')"
    V259_USER="$(cf_find_records zone123 TXT _singbox-lite-probe.example.com \
        | jq -r '[.[] | select(.content=="user-owned-259")] | length')"
    if [ "${V259_MARKER}" = "0" ] && [ "${V259_USER}" = "1" ] \
        && grep -q 'local probe_name="_singbox-lite-probe"' "${SCRIPT_DIR}/install.sh" \
        && awk '/^cmd_install\(\)/,/^}/' "${SCRIPT_DIR}/install.sh" \
            | grep 'cf_cleanup_probe_records "${CFG_ZONE_ID}" 1' >/dev/null; then
        ok "v2.5.9固定探针名探针前与安装结束清理残留"
    else bad "v2.5.9探针清理: marker=${V259_MARKER} user=${V259_USER}"; fi
else bad "v2.5.9 cf_probe_zone应通过: ${CF_MISSING_PERMISSIONS}"; fi
V259_USER_ID="$(cf_find_records zone123 TXT _singbox-lite-probe.example.com \
    | jq -r '.[] | select(.content=="user-owned-259") | .id' | head -n 1)"
[ -n "${V259_USER_ID}" ] \
    && cf_api_raw DELETE "/zones/zone123/dns_records/${V259_USER_ID}" >/dev/null 2>&1
# 9) 无 ss 明确报错：port_in_use 返回 2、端口校验拒绝、选端口拒绝
V259_SS_OUT="$(bash -c 'source "$1/install.sh"; set +e; hash -r; PATH=/nonexistent-none; port_in_use 443; echo rc=$?; port_free_error 443 tcp 测试; echo free_rc=$?; pick_free_port 20000 59999 both; echo pick_rc=$?' _ "${SCRIPT_DIR}" 2>&1)"
if grep -q 'rc=2' <<< "${V259_SS_OUT}" \
    && grep -q 'free_rc=1' <<< "${V259_SS_OUT}" \
    && grep -q 'pick_rc=2' <<< "${V259_SS_OUT}" \
    && grep -q '缺少 ss' <<< "${V259_SS_OUT}" \
    && ! grep -qE 'exec [0-9]+<>/dev/tcp' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.5.9无ss明确报错不回退/dev/tcp不当空闲"
else bad "v2.5.9无ss: ${V259_SS_OUT}"; fi
SS_MISSING_WARNED=0
# 10) 日志脱敏：uuid/密码/token 样值不进日志/提示输出 + 静态 grep
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_TOKEN=SENTINEL259-TOKEN
CFG_REALITY_PRIVATE_KEY="SENTINEL259-PRIVATE"
CFG_HY2_OBFS_PASSWORD=SENTINEL259-OBFS
CFG_SS_SERVER_PSK="SENTINEL259-PSK"
printf '{"type":"socks","server":"192.168.1.1","server_port":1080,"username":"u","password":"SENTINEL259-PASSWORD","detour":"direct"}' \
    > "${TMP}/sentinel259-ob.json"
printf '{"type":"vless","server":"192.168.1.1","server_port":443,"uuid":"SENTINEL259-UUID","detour":"direct"}' \
    > "${TMP}/sentinel259-uuid.json"
V259_LOG_OUT="$(
    status_summary 2>&1
    warp_status_text 2>&1
    ASSUME_YES=1 validate_outbound_json "${TMP}/sentinel259-ob.json" 2>&1
    ASSUME_YES=1 validate_outbound_json "${TMP}/sentinel259-uuid.json" 2>&1
    cf_error_text '{"errors":[{"code":1,"message":"denied"}]}' 2>&1
    printf '\n'
)"
if grep -q 'SENTINEL259-' <<< "${V259_LOG_OUT}"; then
    bad "v2.5.9日志泄漏凭据样值"
elif grep -E '(log|warn|die) "[^"]*\$\{?[A-Za-z_]*(TOKEN|PASSWORD|PRIVATE|PSK|SECRET|UUID)' \
        "${SCRIPT_DIR}/install.sh" >/dev/null; then
    bad "v2.5.9静态grep发现日志直引凭据变量"
else
    ok "v2.5.9日志脱敏uuid密码token样值不出现"
fi



# ---- v2.5.10 Clash YAML 缩进回归 ----
SINGBOX_ENV_FILE="${TMP}/.env" load_input
CFG_FEATURES="reality,anytls,hy2,ss2022,cdn,camo"
CFG_REALITY_PRIVATE_KEY="test-private-key"
CFG_REALITY_PUBLIC_KEY="test-public-key"
CFG_REALITY_SHORT_ID="0123456789abcdef"
CFG_HY2_OBFS=1
CFG_HY2_OBFS_PASSWORD="obfs-pass"
CFG_SS_SERVER_PSK="dGVzdHNlcnZlcnBzaw=="
CFG_SS_PORT=23456
CFG_CDN_PATH="/test-secret-path"
OUTBOUNDS_DIR="${TMP}/v2510-outbounds"; CREDENTIALS_DIR="${TMP}/v2510-creds"
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
gen_credentials direct all
print_client_info yaml > "${TMP}/v2510.yaml"
python3 - "${TMP}/v2510.yaml" <<'PYEOF' && ok "v2.5.10 Clash YAML缩进可解析且组内成员非空" || bad "v2.5.10 Clash YAML缩进"
import sys
text = open(sys.argv[1]).read()
frag = text.split("--- Clash Verge (Mihomo) YAML 片段 ---\n", 1)[1]
# 缩进字面锁定：条目两空格、组内成员六空格，不得顶格
assert "\n- name:" not in "\n" + frag, frag
assert frag.count("\n  - name: ") == 10, frag  # 9 proxies + 1 group
PYEOF
python3 - "${TMP}/v2510.yaml" <<'PYEOF' && ok "v2.5.10 YAML解析proxies与组员一致" || bad "v2.5.10 YAML解析"
import sys
text = open(sys.argv[1]).read()
frag = text.split("--- Clash Verge (Mihomo) YAML 片段 ---\n", 1)[1]
frag = "\n".join(l for l in frag.splitlines() if not l.startswith("===="))
# 截到 YAML 段结束（proxy-groups 之后的首个空行/分隔）
lines = frag.splitlines(); cut = len(lines)
for i, l in enumerate(lines):
    if i > 0 and l and not l.startswith((" ", "-")) and not l.startswith(("proxies:", "proxy-groups:")):
        cut = i; break
frag = "\n".join(lines[:cut])
try:
    import yaml
    doc = yaml.safe_load(frag)
except ImportError:
    # 无 PyYAML 时等价校验：条目/组员缩进层级
    lines = frag.splitlines()
    assert sum(1 for l in lines if l.startswith("  - name: ")) == 10, frag
    assert sum(1 for l in lines if l.startswith("      - ")) == 9, frag
    assert not any(l.startswith("- ") for l in lines), frag
    sys.exit(0)
proxies = doc["proxies"]
groups = doc["proxy-groups"]
assert isinstance(proxies, list) and len(proxies) == 9, proxies
assert {p["type"] for p in proxies} == {"vless", "anytls", "hysteria2", "ss"}, proxies
assert all(p.get("name") and p.get("server") and p.get("port") for p in proxies), proxies
assert len(groups) == 1 and groups[0]["name"] == "Singbox-Lite", groups
members = groups[0]["proxies"]
assert members and set(members) == {p["name"] for p in proxies}, (members, proxies)
PYEOF



# v2.6.0 acme 旧登记清理等内部动作不打印提醒
if grep -q '已清理旧 acme 注册' "${SCRIPT_DIR}/install.sh"; then
    bad "v2.6.0 acme旧登记清理不应打印"
else
    ok "v2.6.0 acme旧登记清理不打印提醒"
fi

# v2.6.0 菜单竖排+编号右对齐；WARP 菜单简化
V260_WARP_MENU="$(printf '0\n' | menu_warp 2>&1)"
if grep -q '  1) 启用' <<< "${V260_WARP_MENU}" \
    && grep -q '  2) 改分流域名' <<< "${V260_WARP_MENU}" \
    && grep -q '  3) 重新注册' <<< "${V260_WARP_MENU}" \
    && grep -q '  4) 关闭' <<< "${V260_WARP_MENU}" \
    && ! grep -q 'wg-quick' <<< "${V260_WARP_MENU}"; then
    ok "v2.6.0 WARP菜单简化启用/改域名/重新注册/关闭"
else bad "v2.6.0 WARP菜单: ${V260_WARP_MENU}"; fi
if grep -qE '1\) 添加出站  2\)|printf .1\) 改主端口.*2\)|重置范围: 1\)' "${SCRIPT_DIR}/install.sh"; then
    bad "v2.6.0 仍有横排菜单"
else
    ok "v2.6.0 菜单选项竖排无横排"
fi
if grep -q "'10) WARP" "${SCRIPT_DIR}/install.sh" \
    && grep -q "'1) 增删协议'" "${SCRIPT_DIR}/install.sh"; then
    ok "v2.6.0 菜单编号右对齐"
else
    bad "v2.6.0 菜单编号对齐"
fi

# ---- v2.6.0 输出空行 + CDN 回源说明 ----
V260_LOG_OUT="$(log '提示一'; log '提示二')"
V260_STATUS_OUT="$(status_summary 2>/dev/null)"
V260_DOCTOR_OUT="$(DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0; doctor_report pass 甲 一; doctor_report pass 乙 二)"
printf '%s\n' "${V260_LOG_OUT}" > "${TMP}/v260-log.txt"
printf '%s\n' "${V260_STATUS_OUT}" > "${TMP}/v260-status.txt"
printf '%s\n' "${V260_DOCTOR_OUT}" > "${TMP}/v260-doctor.txt"
python3 - "${TMP}/v260-log.txt" "${TMP}/v260-status.txt" "${TMP}/v260-doctor.txt" <<'PYEOF' && ok "v2.6.0 输出提示行间空行" || bad "v2.6.0 输出空行"
import sys
log = open(sys.argv[1]).read().splitlines()
assert log[:3] == ['提示一', '', '提示二'], log
status = [l for l in open(sys.argv[2]).read().splitlines()]
assert len(status) >= 5, status
# 状态汇总非空行之间必有空行（不连续两行非空）
for a, b in zip(status, status[1:]):
    assert not (a.strip() and b.strip()), (a, b)
doctor = open(sys.argv[3]).read().splitlines()
assert doctor[0].startswith('✓ 甲') and doctor[1] == '' and doctor[2].startswith('✓ 乙'), doctor
PYEOF
if grep -q '只放行 CF IP 段\|只放行 Cloudflare\|不要全网放行' "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/README.md"; then
    bad "v2.6.0 仍有提示只放行CF IP段文案"
else
    ok "v2.6.0 无提示只放行CF IP段文案"
fi


# ---- v2.7.0 定版：必须有域名 / 删 relay / CDN 选了才建 / 删CDN留证书 ----
[ "$(normalize_install_features 'reality,ss2022')" = "reality,ss2022,camo" ] \
    && [ "$(normalize_install_features 'cdn')" = "cdn,camo" ] \
    && ok "v2.7.0 安装统一带伪装站" || bad "v2.7.0 安装统一伪装"
if grep -q 'install-relay)' "${SCRIPT_DIR}/install.sh" \
    || grep -q 'bash install.sh install-relay' "${SCRIPT_DIR}/README.md"; then
    bad "v2.7.0 install-relay 入口未删干净"
else
    ok "v2.7.0 install-relay 入口已删除"
fi
# 非交互无 Token/无域名预校验明确无法继续；只选 reality 也要域名
cat > "${TMP}/v270.env" <<'EOF'
FEATURES=reality
REALITY_DOMAIN=www.debian.org
EOF
V270_PRE="$(SINGBOX_ENV_FILE="${TMP}/v270.env" WITH_FEATURES="" \
    install_prevalidate_noninteractive 2>&1)"; V270_RC=$?
if [ "${V270_RC}" -ne 0 ] \
    && grep -q '必须有域名' <<< "${V270_PRE}" \
    && grep -q 'CLOUDFLARE_TOKEN' <<< "${V270_PRE}"; then
    ok "v2.7.0 非交互无域名无法继续"
else bad "v2.7.0 非交互无域名: rc=${V270_RC} ${V270_PRE}"; fi
# 非交互选 CDN 未给前缀随机生成；不选 CDN 不生成 CDN 域名
cat > "${TMP}/v270-cdn.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=cdn
PUBLIC_IPV4=203.0.113.10
EOF
V270_CDN="$(SINGBOX_ENV_FILE="${TMP}/v270-cdn.env" WITH_FEATURES="" \
    bash -c 'source "$1/install.sh"; load_input >/dev/null 2>&1; printf "%s|%s" "${CFG_FEATURES}" "${CFG_CDN_DOMAIN}"' _ "${SCRIPT_DIR}")"
cat > "${TMP}/v270-nocdn.env" <<'EOF'
CLOUDFLARE_TOKEN=testtoken123
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=reality
REALITY_DOMAIN=www.debian.org
PUBLIC_IPV4=203.0.113.10
EOF
V270_NOCDN="$(SINGBOX_ENV_FILE="${TMP}/v270-nocdn.env" WITH_FEATURES="" \
    bash -c 'source "$1/install.sh"; load_input >/dev/null 2>&1; printf "%s|%s" "${CFG_FEATURES}" "${CFG_CDN_DOMAIN}"' _ "${SCRIPT_DIR}")"
if grep -Eq '^cdn,camo\|cdn[0-9a-f]{8}\.example\.com$' <<< "${V270_CDN}" \
    && [ "${V270_NOCDN}" = "reality,camo|" ]; then
    ok "v2.7.0 CDN选了才建域名不选不建"
else bad "v2.7.0 CDN按需建: cdn=${V270_CDN} nocdn=${V270_NOCDN}"; fi
# 删 CDN 同步删 DNS/规则、证书域名保留；重加提示复用
CFG_FEATURES="anytls,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www270"; CFG_CDN_PREFIX="cdn270"
CFG_CAMO_DOMAIN="www270.example.com"; CFG_CDN_DOMAIN="cdn270.example.com"
CFG_TOKEN="test-token-dummy"; CFG_PORT=443; CFG_ANYTLS_PORT=8443
CFG_CDN_ORIGIN_PORT=23456; CFG_CDN_RETAINED=0
gen_credentials direct all
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www270.example.com \
    www270.example.com,cdn270.example.com
rm -f "${ENV_PATH}"
write_env_file
: > "${TMP}/v270-deleted.log"
if ( cf_zone_id_for() { printf 'zone-id'; }
     cf_delete_domain_records() { printf 'dns %s\n' "$2" >> "${TMP}/v270-deleted.log"; }
     cf_remove_cdn_rules() { printf 'rules\n' >> "${TMP}/v270-deleted.log"; }
     ASSUME_YES=1 cmd_disable cdn ) >"${TMP}/v270-disable.log" 2>&1; then
    read_env_file
    if grep -qx 'dns cdn270.example.com' "${TMP}/v270-deleted.log" \
        && grep -qx 'rules' "${TMP}/v270-deleted.log" \
        && [ "${CFG_CDN_RETAINED}" = "1" ] \
        && [ "${CFG_CDN_DOMAIN}" = "cdn270.example.com" ] \
        && grep -q '证书与证书域名 ${CFG_CDN_DOMAIN} 保留复用' "${SCRIPT_DIR}/install.sh"; then
        ok "v2.7.0 删CDN同步删DNS/规则留证书域名"
    else bad "v2.7.0 删CDN: deleted=$(cat "${TMP}/v270-deleted.log") retained=${CFG_CDN_RETAINED} domain=${CFG_CDN_DOMAIN} log=$(cat "${TMP}/v270-disable.log")"; fi
else bad "v2.7.0 删CDN应成功: $(cat "${TMP}/v270-disable.log")"; fi
if grep -q '检测到保留的 CDN 证书域名' "${SCRIPT_DIR}/install.sh" \
    && grep -q '直接使用这个域名' "${SCRIPT_DIR}/install.sh" \
    && grep -q '复用保留的 CDN 证书域名' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.0 重加CDN提示复用保留证书域名"
else bad "v2.7.0 重加CDN复用提示"; fi

# ---- v2.7.1 双机测试小修 ----
if grep -q 'legacy_node_domain="${CFG_LEGACY_NODE_DOMAIN}"' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'legacy_node_domain' <<< "$(grep -A2 '架构警告只在旧架构' "${SCRIPT_DIR}/install.sh")"; then
    ok "v2.7.1 更新架构警告只在旧架构迁移时提示"
else bad "v2.7.1 架构警告条件"; fi
if grep -q 'WARP 域名分流（开关/改域名/重新注册）' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '换模式' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.1 修改菜单WARP文案去换模式"
else bad "v2.7.1 WARP菜单文案"; fi
if grep -q "绑定 %s）\\\\n\\\\n" "${SCRIPT_DIR}/install.sh" \
    && grep -q '存量无域名安装' "${SCRIPT_DIR}/install.sh" \
    && grep -q "健康自检（只读）\\\\n\\\\n" "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.1 出站页空行/存量无域名注明/doctor标题空行"
else bad "v2.7.1 空行与存量注明"; fi

# ---- v2.7.2 状态机/边界小修 ----
# 1) 未启用 CDN 时 set-domain camo 换主域名同步 CFG_ZONE，
# 不误入分主域名（探针/上行/证书组都走新主域名）
CFG_FEATURES="reality,camo"
CFG_ZONE="a.com"; CFG_CAMO_ZONE="a.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.a.com"
CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=""
CFG_CDN_RETAINED=0; CFG_TOKEN="test-token-272"
CFG_REALITY_TARGET="www.debian.org"; CFG_PORT=443
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
write_env_file
rm -f "${TMP}/v272-setdomain.capture" "${TMP}/v272-setdomain.upsert" \
    "${TMP}/v272-setdomain.check" "${TMP}/v272-setdomain.delete" \
    "${TMP}/v272-setdomain.groups"
if ( ensure_cf_for_feature() { CFG_ZONE_ID="zone-${CFG_ZONE}"; CFG_CAMO_ZONE_ID="zone-${CFG_CAMO_ZONE}"; }
     cf_check_dns_conflicts() { printf '%s %s\n' "$1" "$2" >> "${TMP}/v272-setdomain.check"; }
     cf_upsert_domain_ips() { printf '%s %s\n' "$1" "$2" >> "${TMP}/v272-setdomain.upsert"; }
     cf_ensure_ssl_strict_for_proxied() { :; }
     ensure_acme() { :; }
     issue_certs() { cert_groups >> "${TMP}/v272-setdomain.groups"; }
     cert_reusable() { return 0; }
     begin_change() { :; }
     install_traps() { :; }
     finish_change() { printf '%s|%s|%s\n' "${CFG_ZONE}" "${CFG_CAMO_ZONE}" "${CFG_SEPARATE_CAMO_ZONE}" > "${TMP}/v272-setdomain.capture"; }
     cleanup_stale_acme_registrations() { :; }
     offer_test_nodes() { :; }
     print_client_info() { :; }
     cf_zone_id_for() { printf 'zone-%s' "$1"; }
     cf_delete_domain_records() { printf '%s %s\n' "$1" "$2" >> "${TMP}/v272-setdomain.delete"; }
     ASSUME_YES=1 cmd_set_domain camo blog b.com ) >"${TMP}/v272-setdomain.log" 2>&1 \
    && grep -qx 'b.com|b.com|0' "${TMP}/v272-setdomain.capture" \
    && grep -qx 'zone-b.com blog.b.com' "${TMP}/v272-setdomain.check" \
    && grep -qx 'zone-b.com blog.b.com' "${TMP}/v272-setdomain.upsert" \
    && grep -qx 'zone-a.com www.a.com' "${TMP}/v272-setdomain.delete" \
    && grep -q '^main|blog\.b\.com|' "${TMP}/v272-setdomain.groups"; then
    ok "v2.7.2 set-domain camo换主域名同步CFG_ZONE不误判分主域名"
else bad "v2.7.2 set-domain camo换主域名: capture=$(cat "${TMP}/v272-setdomain.capture" 2>/dev/null) log=$(cat "${TMP}/v272-setdomain.log" 2>/dev/null)"; fi
# 2A) 汇总页返回改伪装主域名（未选 CDN）：CFG_ZONE 同步新伪装主域名
CFG_FEATURES="reality,camo"
CFG_ZONE="a.com"; CFG_ZONE_ID="zone-a"; CFG_CAMO_ZONE="b.com"
CFG_CAMO_PREFIX="blog"; CFG_CAMO_DOMAIN="blog.b.com"
CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=""
CFG_CDN_RETAINED=0; CFG_TOKEN="test-token-272"
CFG_REALITY_TARGET="www.debian.org"; CFG_PORT=443
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
if collect_selected_domains >"${TMP}/v272-collect-a.log" 2>&1 <<<"" \
    && [ "${CFG_ZONE}" = "b.com" ] && [ -z "${CFG_ZONE_ID}" ] \
    && [ "${CFG_SEPARATE_CAMO_ZONE}" = "0" ] \
    && [ "${CFG_CAMO_DOMAIN}" = "blog.b.com" ]; then
    ok "v2.7.2 安装返回改伪装主域名同步CFG_ZONE"
else bad "v2.7.2 collect改伪装主域名: zone=${CFG_ZONE} id=${CFG_ZONE_ID} sep=${CFG_SEPARATE_CAMO_ZONE} log=$(cat "${TMP}/v272-collect-a.log" 2>/dev/null)"; fi
# 2B) 汇总页返回去掉 CDN：旧 CFG_CDN_* 与旧 zone id 清空
CFG_FEATURES="reality,camo"
CFG_ZONE="a.com"; CFG_ZONE_ID="zone-a"; CFG_CAMO_ZONE="a.com"
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.a.com"
CFG_CDN_PREFIX="cdn"; CFG_CDN_DOMAIN="cdn.a.com"
CFG_CDN_ORIGIN_PORT=23456; CFG_CDN_RETAINED=1
CFG_TOKEN="test-token-272"; CFG_REALITY_TARGET="www.debian.org"
CFG_PORT=443; CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
if collect_selected_domains >"${TMP}/v272-collect-b.log" 2>&1 <<<"" \
    && [ -z "${CFG_CDN_PREFIX}" ] && [ -z "${CFG_CDN_DOMAIN}" ] \
    && [ -z "${CFG_CDN_ORIGIN_PORT}" ] && [ "${CFG_CDN_RETAINED}" = "0" ] \
    && [ "${CFG_ZONE}" = "a.com" ] && [ -z "${CFG_ZONE_ID}" ]; then
    ok "v2.7.2 安装返回去掉CDN清旧CDN残留"
else bad "v2.7.2 collect去掉CDN: prefix=${CFG_CDN_PREFIX} domain=${CFG_CDN_DOMAIN} origin=${CFG_CDN_ORIGIN_PORT} zone=${CFG_ZONE} log=$(cat "${TMP}/v272-collect-b.log" 2>/dev/null)"; fi
# 3) disable cdn 留证书后再 disable camo：purge 不清 CFG_ZONE
# （needs_cf_cert 仍真，DDNS 不在空 zone 处持续失败）；无保留时照清
CFG_FEATURES="reality"
CFG_ZONE="example.com"; CFG_ZONE_ID="zone-id"; CFG_CAMO_ZONE="example.com"
CFG_CDN_DOMAIN="cdn.example.com"; CFG_CDN_RETAINED=1
purge_feature_state camo
V272_PURGE_OK=0
if [ "${CFG_ZONE}" = "example.com" ] && [ "${CFG_ZONE_ID}" = "zone-id" ] \
    && [ -z "${CFG_CAMO_ZONE}" ] && needs_cf_cert; then
    CFG_ZONE="example.com"; CFG_ZONE_ID="zone-id"
    CFG_CAMO_ZONE="example.com"; CFG_CDN_DOMAIN=""; CFG_CDN_RETAINED=0
    purge_feature_state camo
    [ -z "${CFG_ZONE}" ] && [ -z "${CFG_ZONE_ID}" ] && V272_PURGE_OK=1
fi
if [ "${V272_PURGE_OK}" -eq 1 ]; then
    ok "v2.7.2 删CDN留证书后删camo不清CFG_ZONE"
else bad "v2.7.2 purge camo保留zone: zone=${CFG_ZONE} id=${CFG_ZONE_ID}"; fi
# 4) 非交互 enable cdn --yes 未给前缀/域名随机生成（同 install）
CFG_FEATURES="reality,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=23456
CFG_CDN_RETAINED=0; CFG_TOKEN="test-token-272"
CFG_REALITY_TARGET="www.debian.org"; CFG_PORT=443
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
write_env_file
: > "${TMP}/v272-empty.env"
rm -f "${TMP}/v272-enable.capture"
if ( unset CDN_PREFIX CDN_DOMAIN CAMO_PREFIX CAMO_DOMAIN CDN_ORIGIN_PORT
     CLI_CDN_ORIGIN_PORT=""
     SINGBOX_ENV_FILE="${TMP}/v272-empty.env"
     ensure_cf_for_feature() { CFG_ZONE_ID="zone-${CFG_ZONE}"; }
     enable_new_listener_checks() { :; }
     cf_check_dns_conflicts() { :; }
     cert_reissue_needed() { return 1; }
     begin_change() { :; }
     install_traps() { :; }
     ensure_apt_deps() { :; }
     prepare_secrets() { :; }
     cf_upsert_domain_ips() { :; }
     cf_set_cdn_rules() { :; }
     cf_ensure_ssl_strict_for_proxied() { :; }
     ensure_acme() { :; }
     issue_certs() { :; }
     prompt_new_feature_bindings() { :; }
     finish_change() { printf '%s|%s\n' "${CFG_CDN_PREFIX}" "${CFG_CDN_DOMAIN}" > "${TMP}/v272-enable.capture"; }
     print_client_info() { :; }
     firewall_reminder() { :; }
     ASSUME_YES=1 cmd_enable cdn ) >"${TMP}/v272-enable.log" 2>&1 \
    && grep -Eq '^cdn[0-9a-f]{8}\|cdn[0-9a-f]{8}\.example\.com$' "${TMP}/v272-enable.capture" \
    && grep -q 'CDN 前缀随机生成' "${TMP}/v272-enable.log"; then
    ok "v2.7.2 非交互enable cdn自动随机前缀"
else bad "v2.7.2 enable cdn随机前缀: capture=$(cat "${TMP}/v272-enable.capture" 2>/dev/null) log=$(cat "${TMP}/v272-enable.log" 2>/dev/null)"; fi
# 5) warp 两处字面换行改回 \n 转义（静态断言）
V272_INSTALL="${SCRIPT_DIR}/install.sh" python3 - <<'PYEOF' && ok "v2.7.2 warp字面换行改回反斜杠n" || bad "v2.7.2 warp换行转义"
import os
s = open(os.environ["V272_INSTALL"]).read()
warp = s[s.index("warp_register_api_once()"):s.index("warp_register_api()")]
menu = s[s.index("menu_warp()"):s.index("cert_groups()")]
assert 'header = "CF-Client-Version: %s"\\n' in warp
assert 'header = "Content-Type: application/json"\\n' in warp
assert "tr '\\n' ';'" in warp
assert "invalid_input '请重选。'" in menu
assert "printf '\n'" not in warp + menu
assert "tr '\n'" not in warp
PYEOF

# ---- v2.7.3 进程替换自拷贝 ----
mkdir -p "${TMP}/v273/opt" "${TMP}/v273/bin" "${TMP}/v273/tmp"
if ( exec -a /dev/fd/63 bash -c '
        source "$1"
        OPT_DIR="$2"; SHORTCUT_PATH="$3"; TMP_DIR="$4"
        export SINGBOX_LITE_UPDATE_URL="file://$1" SINGBOX_LITE_ALLOW_FILE_UPDATE=1
        install_self_script
     ' _ "${SCRIPT_DIR}/install.sh" "${TMP}/v273/opt" "${TMP}/v273/bin/singbox" "${TMP}/v273/tmp" ) \
    >"${TMP}/v273.log" 2>&1 \
    && cmp -s "${SCRIPT_DIR}/install.sh" "${TMP}/v273/opt/install.sh" \
    && [ "$(stat -c %a "${TMP}/v273/opt/install.sh")" = "700" ] \
    && [ "$(readlink "${TMP}/v273/bin/singbox")" = "${TMP}/v273/opt/install.sh" ]; then
    ok "v2.7.3 进程替换pipe自拷贝重新下载安装"
else bad "v2.7.3 pipe自拷贝: $(cat "${TMP}/v273.log" 2>/dev/null)"; fi


# ---- v2.7.4 输出空行统一 / 国旗前缀 / 静默日志 / 安装直达节点 ----
[ "$(country_flag US)" = "🇺🇸" ] && [ -z "$(country_flag XX1)" ] \
    && [ -z "$(country_flag '')" ] \
    && ok "v2.7.4 country_flag生成且非法国家为空" || bad "v2.7.4 country_flag"
valid_node_name_prefix "🇺🇸 US-XTOM" && valid_node_name_prefix "🇺🇸US-XTOM" && valid_node_name_prefix "HK-01" \
    && ! valid_node_name_prefix "🇺🇸" && ! valid_node_name_prefix "US XTOM" \
    && ok "v2.7.4 前缀校验接受国旗拒绝纯国旗" || bad "v2.7.4 前缀校验"
CFG_NODE_NAME_PREFIX="🇺🇸US-XTOM"
V274_NAME="$(node_name Reality direct v4)"
[ "${V274_NAME}" = "🇺🇸 US-XTOM-Reality-v4" ] \
    && [ "$(url_encode "${V274_NAME}")" = "%F0%9F%87%BA%F0%9F%87%B8%20US-XTOM-Reality-v4" ] \
    && ok "v2.7.4 节点名国旗且链接fragment百分号编码" || bad "v2.7.4 节点名编码: ${V274_NAME}"
# YAML 名称双引号转义含国旗原文且可解析（复用当前凭据夹具时仅静态查生成代码）
grep -q 'nname_yaml=.*yaml_dq_escape' "${SCRIPT_DIR}/install.sh" \
    && grep -q '#${nname_link}' "${SCRIPT_DIR}/install.sh" \
    && ok "v2.7.4 YAML名称双引号转义链接用编码名" || bad "v2.7.4 YAML/链接名"
# 查看节点菜单选项空行一致（无 SS 与有 SS 两种）
V274_SAVED_FEATURES="${CFG_FEATURES}"
CFG_FEATURES="reality,anytls,camo"
V274_MENU="$(printf '0\n' | menu_show_nodes 2>&1)"
CFG_FEATURES="reality,ss2022,camo"
V274_MENU_SS="$(printf '0\n' | menu_show_nodes 2>&1)"
CFG_FEATURES="${V274_SAVED_FEATURES}"
grep -qz '2) Clash YAML

  0) 返回' <<< "${V274_MENU}" \
    && grep -qz '2) Clash YAML

  3) 中转 outbound JSON

  0) 返回' <<< "${V274_MENU_SS}" \
    && ok "v2.7.4 查看节点菜单选项空行一致" || bad "v2.7.4 查看节点菜单空行"
# prompt_read 读完补空行（stderr，不污染捕获）
V274_PROMPT="$(printf 'x\n' | { prompt_read V274_V; printf 'V=%s' "${V274_V}"; } 2>&1)"
[ "${V274_PROMPT}" = "
V=x" ] && ok "v2.7.4 prompt_read后补空行" || bad "v2.7.4 prompt_read空行: [${V274_PROMPT}]"
# run_quiet 成功收起、失败显示、rc2 可接受
V274_QUIET="$(run_quiet 0 bash -c 'echo acme-detail' 2>&1)"
V274_QUIET_FAIL="$(run_quiet 0 bash -c 'echo acme-error-detail; exit 3' 2>&1; printf 'rc=%s' "$?")"
V274_QUIET_RC2="$(run_quiet "0 2" bash -c 'echo renew-skip-detail; exit 2' 2>&1; printf 'rc=%s' "$?")"
[ -z "${V274_QUIET}" ] \
    && grep -q 'acme-error-detail' <<< "${V274_QUIET_FAIL}" \
    && grep -q 'rc=3' <<< "${V274_QUIET_FAIL}" \
    && [ "${V274_QUIET_RC2}" = "rc=2" ] \
    && ok "v2.7.4 run_quiet成功收起失败显示" || bad "v2.7.4 run_quiet"
# curl 下载无进度条 + acme 静默 + 交互安装直达查看节点（静态）
if grep -q 'curl -fL ' "${SCRIPT_DIR}/install.sh"; then
    bad "v2.7.4 curl下载仍有进度条"
elif grep -q 'run_quiet 0.*acme.sh.*--issue' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'run_quiet "0 2".*acme.sh.*--renew' "${SCRIPT_DIR}/install.sh" \
    && grep -q '证书签发完成' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.4 curl无进度acme静默只留结果"
else bad "v2.7.4 静默日志静态"; fi
python3 - "${SCRIPT_DIR}/install.sh" <<'PYEOF' && ok "v2.7.4 交互安装完成直达查看节点" || bad "v2.7.4 安装直达节点"
import sys
s = open(sys.argv[1]).read()
seg = s[s.index("INSTALL_OK=1"):s.index("# ---------- 出站管理 ----------")]
assert 'if [ "${interactive}" -eq 1 ]' in seg
assert "menu_show_nodes" in seg
assert "print_client_info" in seg  # 非交互仍直接输出
PYEOF



# 卸载完成提示：CF 清干净不提手动清理，未删项具体列出（静态+pending）
python3 - "${SCRIPT_DIR}/install.sh" <<'PYEOF' && ok "v2.7.4 卸载CF清干净不提手动清理未删具体列" || bad "v2.7.4 卸载完成提示"
import sys
s = open(sys.argv[1]).read()
seg = s[s.index("cmd_uninstall() {"):s.index("cert_group_needs_repair()")]
assert "Cloudflare 侧未确认删除项需手动清理" not in seg
assert "Cloudflare 侧已清干净" in seg
assert "需手动清理: ${CF_CLEANUP_PENDING}" in seg
assert "cf_pending" in seg  # 未选删除项也记清单
PYEOF
CFG_TOKEN=""; CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN=""
CFG_LEGACY_NODE_DOMAIN=""; CFG_SSL_CHANGED=0; CFG_CAMO_SSL_CHANGED=0
cf_cleanup_best_effort 1 0 0 >/dev/null 2>&1
[ "${CF_CLEANUP_PENDING}" = "DNS记录www.example.com" ] \
    && ok "v2.7.4 无Token未删DNS具体记清单" || bad "v2.7.4 pending清单: ${CF_CLEANUP_PENDING}"


# ---- v2.7.5 重装备份证书配合域名选择 ----
# 有效备份：选域名时明确提醒并一步到位自动设置伪装域名/
# 主域名/公司名（不消费输入），汇总改域名时可改选新域名。
rm -rf "${CERT_BACKUP_DIR}"
mkdir -p "${CERT_BACKUP_DIR}"
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" \
    90 longbridge.sunshh.com
CF_ZONES_JSON='[{"name":"sunshh.com"},{"name":"example.com"}]'
reset_cfg; CFG_FEATURES=""
collect_camo_domain auto </dev/null >"${TMP}/v275-auto.log" 2>&1
if [ "${CFG_CAMO_DOMAIN}" = "longbridge.sunshh.com" ] \
    && [ "${CFG_CAMO_ZONE}" = "sunshh.com" ] \
    && [ "${CFG_ZONE}" = "sunshh.com" ] \
    && [ "${CFG_CAMO_PREFIX}" = "longbridge" ] \
    && [ "${CFG_CAMO_COMPANY}" = "Longbridge Systems" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 1 ] \
    && grep -q '检测到备份证书，域名 longbridge.sunshh.com' "${TMP}/v275-auto.log" \
    && grep -q '已自动设置伪装域名 longbridge.sunshh.com、主域名 sunshh.com、伪装站公司 Longbridge Systems' "${TMP}/v275-auto.log" \
    && grep -q '同步添加/更新 DNS，复用备份证书不重新签发' "${TMP}/v275-auto.log" \
    && grep -q 'collect_camo_domain auto' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.5 有效备份自动设置伪装域名/主域名/公司名并提醒"
else bad "v2.7.5 备份自动设置: domain=${CFG_CAMO_DOMAIN} zone=${CFG_ZONE} prefix=${CFG_CAMO_PREFIX} company=${CFG_CAMO_COMPANY} approved=${BACKUP_CAMO_REUSE_APPROVED} log=$(cat "${TMP}/v275-auto.log")"; fi
# 汇总返回改域名：问是否继续用备份，选 n 改选新域名
collect_camo_domain ask >"${TMP}/v275-decline.log" 2>&1 <<'EOF'
n
portal
2
EOF
if [ "${CFG_CAMO_DOMAIN}" = "portal.example.com" ] \
    && [ "${CFG_CAMO_ZONE}" = "example.com" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 0 ] \
    && grep -q '检测到备份证书，域名 longbridge.sunshh.com' "${TMP}/v275-decline.log" \
    && grep -q '不使用备份证书域名 longbridge.sunshh.com，改选新伪装域名' "${TMP}/v275-decline.log"; then
    ok "v2.7.5 汇总改域名可改选新域名"
else bad "v2.7.5 改选新域名: domain=${CFG_CAMO_DOMAIN} approved=${BACKUP_CAMO_REUSE_APPROVED} log=$(cat "${TMP}/v275-decline.log")"; fi
# 备份主域名不在当前 Token：明确提醒检测到但无法加 DNS，走新域名
CF_ZONES_JSON='[{"name":"example.com"}]'
reset_cfg; CFG_FEATURES=""
collect_camo_domain auto >"${TMP}/v275-unavail.log" 2>&1 <<'EOF'

EOF
if [ "${CFG_CAMO_DOMAIN}" != "longbridge.sunshh.com" ] \
    && [ "${CFG_CAMO_ZONE}" = "example.com" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 0 ] \
    && grep -q '检测到备份证书，域名 longbridge.sunshh.com' "${TMP}/v275-unavail.log" \
    && grep -q '当前 Token 下没有它的主域名，无法为它添加 DNS' "${TMP}/v275-unavail.log"; then
    ok "v2.7.5 备份主域名不在Token明确提醒走新域名"
else bad "v2.7.5 备份不可用提醒: domain=${CFG_CAMO_DOMAIN} log=$(cat "${TMP}/v275-unavail.log")"; fi
# 双 SAN 备份：第二域名预置 CDN，选 CDN 回车保留整张复用
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" \
    90 longbridge.sunshh.com "longbridge.sunshh.com,cdnabc.sunshh.com"
CF_ZONES_JSON='[{"name":"sunshh.com"}]'
reset_cfg; CFG_FEATURES=""; CFG_TOKEN="test-token"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV4_SOURCE="manual"
collect_camo_domain auto </dev/null >"${TMP}/v275-double.log" 2>&1
CFG_FEATURES="reality,anytls,cdn,camo"
collect_selected_domains >"${TMP}/v275-double2.log" 2>&1 <<'EOF'

www.microsoft.com
EOF
if [ "${CFG_CAMO_DOMAIN}" = "longbridge.sunshh.com" ] \
    && [ "${CFG_CDN_DOMAIN}" = "cdnabc.sunshh.com" ] \
    && [ "${CFG_CDN_PREFIX}" = "cdnabc" ] \
    && backup_reuse_will_apply \
    && grep -q '备份证书还含 cdnabc.sunshh.com' "${TMP}/v275-double.log"; then
    ok "v2.7.5 双SAN备份第二域名预置CDN整张复用"
else bad "v2.7.5 双SAN预置: camo=${CFG_CAMO_DOMAIN} cdn=${CFG_CDN_DOMAIN} log=$(cat "${TMP}/v275-double.log" "${TMP}/v275-double2.log")"; fi
# 签发阶段认选域名时批准，不再二次询问（mock acme --issue 失败兜底）
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" \
    90 longbridge.sunshh.com
mkdir -p "${TMP}/v275-acme"
cat > "${TMP}/v275-acme/acme.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "${TMP}/v275-acme.log"
case " \$* " in *" --issue "*) exit 1 ;; esac
exit 0
EOF
chmod +x "${TMP}/v275-acme/acme.sh"
: > "${TMP}/v275-acme.log"
ACME_HOME="${TMP}/v275-acme"
reset_cfg
CFG_FEATURES="anytls,camo"; CFG_CAMO_DOMAIN="longbridge.sunshh.com"
CFG_CAMO_PREFIX="longbridge"; CFG_CAMO_ZONE="sunshh.com"
CFG_ZONE="sunshh.com"; CFG_SEPARATE_CAMO_ZONE=0
BACKUP_CAMO_REUSE_APPROVED=1; ASSUME_YES=0
rm -f "${CERT_PATH}" "${KEY_PATH}"
issue_certs >"${TMP}/v275-issue.log" 2>&1
if cmp -s "${CERT_PATH}" "${CERT_BACKUP_DIR}/cert.pem" \
    && grep -q '已在选域名时确认复用，不重新申请' "${TMP}/v275-issue.log" \
    && ! grep -q -- '--issue' "${TMP}/v275-acme.log"; then
    ok "v2.7.5 签发阶段复用备份不二次询问不重签"
else bad "v2.7.5 签发复用: log=$(cat "${TMP}/v275-issue.log") acme=$(cat "${TMP}/v275-acme.log")"; fi
# 非交互未给伪装前缀：自动采用给定主域名下的备份域名
cat > "${TMP}/v275.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=sunshh.com
FEATURES=anytls
EOF
( SINGBOX_ENV_FILE="${TMP}/v275.env" load_input >"${TMP}/v275-load.log" 2>&1 \
    && [ "${CFG_CAMO_DOMAIN}" = "longbridge.sunshh.com" ] \
    && [ "${CFG_CAMO_PREFIX}" = "longbridge" ] \
    && [ "${CFG_CAMO_COMPANY}" = "Longbridge Systems" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 1 ] ) \
    && grep -q '检测到备份证书，域名 longbridge.sunshh.com' "${TMP}/v275-load.log" \
    && ok "v2.7.5 非交互未给前缀自动采用备份域名" \
    || bad "v2.7.5 非交互自动采用: $(cat "${TMP}/v275-load.log")"
# 非交互给了 CAMO_PREFIX：尊重给定，不擅自换备份域名
cat > "${TMP}/v275-given.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token
ZONE_NAME=sunshh.com
CAMO_PREFIX=portal
FEATURES=anytls
EOF
( SINGBOX_ENV_FILE="${TMP}/v275-given.env" load_input >/dev/null 2>&1 \
    && [ "${CFG_CAMO_DOMAIN}" = "portal.sunshh.com" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 0 ] ) \
    && ok "v2.7.5 非交互给定前缀尊重给定" || bad "v2.7.5 非交互给定前缀"
# 30 天内到期备份：明确提醒检测到但不自动采用
make_test_cert "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem" \
    10 longbridge.sunshh.com
CF_ZONES_JSON='[{"name":"sunshh.com"}]'
reset_cfg; CFG_FEATURES=""
collect_camo_domain auto >"${TMP}/v275-short.log" 2>&1 <<'EOF'

EOF
if [ "${CFG_CAMO_DOMAIN}" != "longbridge.sunshh.com" ] \
    && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 0 ] \
    && grep -q '检测到备份证书，域名 longbridge.sunshh.com' "${TMP}/v275-short.log" \
    && grep -q '证书不可复用' "${TMP}/v275-short.log"; then
    ok "v2.7.5 临期备份提醒但不自动采用"
else bad "v2.7.5 临期备份: domain=${CFG_CAMO_DOMAIN} log=$(cat "${TMP}/v275-short.log")"; fi
rm -rf "${CERT_BACKUP_DIR}"
BACKUP_CAMO_REUSE_APPROVED=0

# ---- v2.7.6 两个假警报 ----
# doctor 暂无记录：定时器正常 + 证书 >30 天显示 ✓ 注明尚未首跑
reset_cfg
CFG_FEATURES="reality,camo"; CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 90 www.example.com
rm -f "${DDNS_STATUS_PATH}" "${RENEW_STATUS_PATH}"
V276_TIMER_STATE="active"
systemctl() {
    if [ "$1" = "is-active" ]; then
        printf '%s\n' "${V276_TIMER_STATE}"
        [ "${V276_TIMER_STATE}" = "active" ]
        return
    fi
    return 0
}
DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
V276_OUT="$(doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 1 \
    singbox-lite-ddns.timer
doctor_status_file "${RENEW_STATUS_PATH}" "续期最近结果" 1 \
    singbox-lite-renew.timer 1)"
if grep -q '✓ DDNS 最近结果：暂无记录（定时器尚未首跑' <<< "${V276_OUT}" \
    && grep -q '✓ 续期最近结果：暂无记录（定时器尚未首跑，定时器正常，证书剩余' <<< "${V276_OUT}" \
    && ! grep -q '⚠' <<< "${V276_OUT}"; then
    ok "v2.7.6 doctor暂无记录定时器正常证书充足显示✓"
else bad "v2.7.6 doctor暂无记录✓: ${V276_OUT}"; fi
# 证书临期（≤30 天）：续期暂无记录 ⚠，DDNS 与证书无关仍 ✓
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 10 www.example.com
V276_OUT="$(doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 1 \
    singbox-lite-ddns.timer
doctor_status_file "${RENEW_STATUS_PATH}" "续期最近结果" 1 \
    singbox-lite-renew.timer 1)"
if grep -q '✓ DDNS 最近结果：暂无记录（定时器尚未首跑' <<<"${V276_OUT}" \
    && grep -q '⚠ 续期最近结果：暂无记录，且证书剩余' <<<"${V276_OUT}"; then
    ok "v2.7.6 doctor证书临期续期暂无记录⚠"
else bad "v2.7.6 doctor临期⚠: ${V276_OUT}"; fi
# 定时器异常：暂无记录 ⚠（证书充足也不掩盖）
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 90 www.example.com
V276_TIMER_STATE="inactive"
V276_OUT="$(doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 1 \
    singbox-lite-ddns.timer
doctor_status_file "${RENEW_STATUS_PATH}" "续期最近结果" 1 \
    singbox-lite-renew.timer 1)"
if grep -q '⚠ DDNS 最近结果：暂无记录，且定时器 singbox-lite-ddns.timer 状态 inactive' <<< "${V276_OUT}" \
    && grep -q '⚠ 续期最近结果：暂无记录，且定时器 singbox-lite-renew.timer 状态 inactive' <<< "${V276_OUT}"; then
    ok "v2.7.6 doctor定时器异常暂无记录⚠"
else bad "v2.7.6 doctor定时器异常⚠: ${V276_OUT}"; fi
V276_TIMER_STATE="active"
# 定时任务抢不到运行锁：skip 返回 2 并说明本轮跳过（flock 路径）
rm -rf "${LOCK_PATH}.d"
( flock -x "${LOCK_PATH}" sleep 5 ) &
V276_HOLDER_PID=$!
sleep 0.3
( SINGBOX_LITE_LOCK_WAIT=0; acquire_lock skip ) \
    >"${TMP}/v276-lock.log" 2>&1
V276_RC=$?
if [ "${V276_RC}" -eq 2 ] \
    && grep -q '本轮定时任务跳过，下个周期自动重试' "${TMP}/v276-lock.log"; then
    ok "v2.7.6 定时任务抢锁失败skip返回2"
else bad "v2.7.6 skip rc=${V276_RC}: $(cat "${TMP}/v276-lock.log")"; fi
# main 入口 ddns/renew-cert 抢锁失败正常退出 0，不记 failed
SINGBOX_LITE_LOCK_WAIT=0 bash "${SCRIPT_DIR}/install.sh" ddns \
    >"${TMP}/v276-main-ddns.log" 2>&1
V276_RC=$?
SINGBOX_LITE_LOCK_WAIT=0 bash "${SCRIPT_DIR}/install.sh" renew-cert \
    >"${TMP}/v276-main-renew.log" 2>&1
V276_RC2=$?
if [ "${V276_RC}" -eq 0 ] && [ "${V276_RC2}" -eq 0 ] \
    && grep -q '本轮定时任务跳过' "${TMP}/v276-main-ddns.log" \
    && grep -q '本轮定时任务跳过' "${TMP}/v276-main-renew.log"; then
    ok "v2.7.6 main ddns/renew-cert抢锁失败退出0"
else bad "v2.7.6 main跳过 rc=${V276_RC}/${V276_RC2}: $(cat "${TMP}/v276-main-ddns.log" "${TMP}/v276-main-renew.log")"; fi
kill "${V276_HOLDER_PID}" 2>/dev/null; wait "${V276_HOLDER_PID}" 2>/dev/null
# lockdir fallback 同口径：活属主时 skip 返回 2、锁保留
mkdir -p "${LOCK_PATH}.d"
printf '%s %s othertoken\n' "$$" "$(proc_start_time $$)" > "${LOCK_PATH}.d/pid"
( PATH="${TMP}/p2-nolock-bin"; acquire_lock skip ) \
    >"${TMP}/v276-lockdir.log" 2>&1
V276_RC=$?
if [ "${V276_RC}" -eq 2 ] && [ -d "${LOCK_PATH}.d" ] \
    && grep -q '本轮定时任务跳过' "${TMP}/v276-lockdir.log"; then
    ok "v2.7.6 lockdir抢锁失败skip返回2"
else bad "v2.7.6 lockdir skip rc=${V276_RC}: $(cat "${TMP}/v276-lockdir.log")"; fi
rm -rf "${LOCK_PATH}.d"

# ---- v2.7.6 DNS 冲突检测 / 国旗空格 ----
# 国旗后空格：规范化补空格、校验接受、纯国旗仍拒绝
if [ "$(normalize_node_name_prefix '🇺🇸US-XTOM')" = "🇺🇸 US-XTOM" ] \
    && [ "$(normalize_node_name_prefix '🇺🇸  US-XTOM')" = "🇺🇸 US-XTOM" ] \
    && valid_node_name_prefix "🇺🇸 US-XTOM" \
    && ! valid_node_name_prefix "🇺🇸 " \
    && ! valid_node_name_prefix "🇺🇸"; then
    ok "v2.7.6 国旗后空格规范化与校验"
else bad "v2.7.6 国旗空格: $(normalize_node_name_prefix '🇺🇸US-XTOM')"; fi
# 冲突夹具：伪装域名已有 A 指向别的 IP
reset_cfg
CFG_FEATURES="reality,camo,cdn"; CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CAMO_PREFIX="www"; CFG_CDN_DOMAIN="cdn.example.com"; CFG_CDN_PREFIX="cdn"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6="2001:db8::10"
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
CFG_TOKEN="test-token-dummy"; ASSUME_YES=0
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
state["records"] = [r for r in state["records"]
                    if r["name"] not in ("www.example.com", "cdn.example.com",
                                         "portal.example.com")]
state["records"].append({"id": "conflict-a", "type": "A", "zone_id": "zone123",
                         "name": "www.example.com", "content": "198.51.100.9",
                         "proxied": True, "ttl": 300})
json.dump(state, open(sys.argv[1], "w"))
PYEOF
# 指向本机直接用（先把记录改回本机测，再改回冲突值）
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
for r in state["records"]:
    if r["id"] == "conflict-a":
        r["content"] = "203.0.113.10"
json.dump(state, open(sys.argv[1], "w"))
PYEOF
V276_OUT="$(cf_check_dns_conflicts zone123 www.example.com </dev/null 2>&1)"
V276_RC=$?
if [ "${V276_RC}" -eq 0 ] \
    && grep -q '已有 DNS 记录且指向本机.*直接使用' <<< "${V276_OUT}"; then
    ok "v2.7.6 DNS指向本机直接使用"
else bad "v2.7.6 指向本机 rc=${V276_RC}: ${V276_OUT}"; fi
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
for r in state["records"]:
    if r["id"] == "conflict-a":
        r["content"] = "198.51.100.9"
json.dump(state, open(sys.argv[1], "w"))
PYEOF
# 冲突选取消：返回 1，域名不变，未记覆盖批准
DNS_OVERWRITE_APPROVED=" "
if cf_check_dns_conflicts zone123 www.example.com >"${TMP}/v276-conflict-cancel.log" 2>&1 <<'EOF'
0
EOF
then
    bad "v2.7.6 冲突取消应返回1"
elif [ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && ! dns_overwrite_approved zone123 www.example.com \
    && grep -q 'DNS 冲突: www.example.com 现有记录指向别处（A -> 198.51.100.9' "${TMP}/v276-conflict-cancel.log" \
    && grep -q '1) 改名' "${TMP}/v276-conflict-cancel.log" \
    && grep -q '2) 覆盖' "${TMP}/v276-conflict-cancel.log"; then
    ok "v2.7.6 DNS冲突提示改名/覆盖/取消且取消不改动"
else bad "v2.7.6 冲突取消: domain=${CFG_CAMO_DOMAIN} log=$(cat "${TMP}/v276-conflict-cancel.log")"; fi
# 冲突选覆盖：记批准，upsert 后记录改指向本机
if cf_check_dns_conflicts zone123 www.example.com >"${TMP}/v276-conflict-overwrite.log" 2>&1 <<'EOF'
2
EOF
then
    cf_upsert_domain_ips zone123 www.example.com true >/dev/null 2>&1
    if dns_overwrite_approved zone123 www.example.com \
        && python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
recs = [r for r in json.load(open(sys.argv[1]))["records"]
        if r["name"] == "www.example.com" and r["type"] == "A"]
assert len(recs) == 1 and recs[0]["content"] == "203.0.113.10", recs
PYEOF
    then ok "v2.7.6 DNS冲突覆盖确认后改指向本机"
    else bad "v2.7.6 冲突覆盖 upsert"; fi
else bad "v2.7.6 冲突覆盖应成功: $(cat "${TMP}/v276-conflict-overwrite.log")"; fi
# 冲突选改名：换前缀后重新检查通过，CFG 同步，备份复用取消
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
for r in state["records"]:
    if r["name"] == "www.example.com" and r["type"] == "A":
        r["content"] = "198.51.100.9"
json.dump(state, open(sys.argv[1], "w"))
PYEOF
CFG_CAMO_DOMAIN="www.example.com"; CFG_CAMO_PREFIX="www"
BACKUP_CAMO_REUSE_APPROVED=1; BACKUP_CAMO_DOMAIN="www.example.com"
DNS_OVERWRITE_APPROVED=" "
if cf_check_dns_conflicts zone123 www.example.com >"${TMP}/v276-conflict-rename.log" 2>&1 <<'EOF'
1
portal
EOF
then
    if [ "${CFG_CAMO_DOMAIN}" = "portal.example.com" ] \
        && [ "${CFG_CAMO_PREFIX}" = "portal" ] \
        && [ "${BACKUP_CAMO_REUSE_APPROVED}" -eq 0 ] \
        && grep -q '已改名为 portal.example.com，重新检查 DNS' "${TMP}/v276-conflict-rename.log"; then
        ok "v2.7.6 DNS冲突改名同步CFG且取消备份复用"
    else bad "v2.7.6 冲突改名: domain=${CFG_CAMO_DOMAIN} approved=${BACKUP_CAMO_REUSE_APPROVED}"; fi
else bad "v2.7.6 冲突改名应成功: $(cat "${TMP}/v276-conflict-rename.log")"; fi
BACKUP_CAMO_REUSE_APPROVED=0; BACKUP_CAMO_DOMAIN=""
# CDN 冲突改名同逻辑
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
state["records"].append({"id": "conflict-cdn", "type": "A", "zone_id": "zone123",
                         "name": "cdn.example.com", "content": "198.51.100.20",
                         "proxied": True, "ttl": 300})
json.dump(state, open(sys.argv[1], "w"))
PYEOF
CFG_CDN_DOMAIN="cdn.example.com"; CFG_CDN_PREFIX="cdn"
if cf_check_dns_conflicts zone123 cdn.example.com >"${TMP}/v276-conflict-cdn.log" 2>&1 <<'EOF'
1
cdnnew
EOF
then
    [ "${CFG_CDN_DOMAIN}" = "cdnnew.example.com" ] \
        && ok "v2.7.6 CDN域名冲突改名同逻辑" \
        || bad "v2.7.6 CDN改名: ${CFG_CDN_DOMAIN}"
else bad "v2.7.6 CDN冲突改名应成功: $(cat "${TMP}/v276-conflict-cdn.log")"; fi
# --yes 视为已确认覆盖并警告
CFG_CAMO_DOMAIN="www.example.com"; CFG_CAMO_PREFIX="www"
DNS_OVERWRITE_APPROVED=" "
V276_OUT="$(ASSUME_YES=1 cf_check_dns_conflicts zone123 www.example.com </dev/null 2>&1)"
V276_RC=$?
if [ "${V276_RC}" -eq 0 ] \
    && grep -q -- '--yes 已确认覆盖' <<< "${V276_OUT}"; then
    ok "v2.7.6 DNS冲突--yes确认覆盖"
else bad "v2.7.6 --yes覆盖 rc=${V276_RC}: ${V276_OUT}"; fi
ASSUME_YES=0
# CNAME 覆盖：批准后 upsert 删 CNAME 建 A/AAAA
python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
state = json.load(open(sys.argv[1]))
state["records"] = [r for r in state["records"] if r["name"] != "portal.example.com"]
state["records"].append({"id": "conflict-cname", "type": "CNAME",
                         "zone_id": "zone123", "name": "portal.example.com",
                         "content": "elsewhere.example.net",
                         "proxied": False, "ttl": 300})
json.dump(state, open(sys.argv[1], "w"))
PYEOF
CFG_CAMO_DOMAIN="portal.example.com"; CFG_CAMO_PREFIX="portal"
DNS_OVERWRITE_APPROVED=" "
if cf_check_dns_conflicts zone123 portal.example.com >"${TMP}/v276-conflict-cname.log" 2>&1 <<'EOF'
2
EOF
then
    cf_upsert_domain_ips zone123 portal.example.com true >/dev/null 2>&1
    if python3 - "${TMP}/cf-state.json" <<'PYEOF'
import json, sys
recs = [r for r in json.load(open(sys.argv[1]))["records"]
        if r["name"] == "portal.example.com"]
assert {r["type"] for r in recs} == {"A", "AAAA"}, recs
PYEOF
    then ok "v2.7.6 CNAME冲突覆盖删CNAME建A/AAAA"
    else bad "v2.7.6 CNAME覆盖 upsert"; fi
else bad "v2.7.6 CNAME冲突覆盖应成功: $(cat "${TMP}/v276-conflict-cname.log")"; fi
DNS_OVERWRITE_APPROVED=" "


# ---- v2.7.7 可选权限未核实不提示 ----
# 无 ruleset 的 zone（zone456 未建规则）全权限探针：Origin/Cache
# 无法无副作用验证，不应写入可选权限警告。
CFG_TOKEN="test-token-dummy"
if cf_probe_zone zone456 1; then
    if [ -z "${CF_OPTIONAL_MISSING}" ]; then
        ok "v2.7.7 无ruleset未核实不警告"
    else bad "v2.7.7 无ruleset应无可选警告: ${CF_OPTIONAL_MISSING}"; fi
else bad "v2.7.7 zone456探针应通过: ${CF_MISSING_PERMISSIONS}"; fi
# Zone Settings 读失败同样不提示
CFG_TOKEN="token-no-settings"
if cf_probe_zone zone456 1 && [ -z "${CF_OPTIONAL_MISSING}" ]; then
    ok "v2.7.7 ZoneSettings读失败未核实不警告"
else bad "v2.7.7 settings读失败: ${CF_OPTIONAL_MISSING}"; fi
CFG_TOKEN="test-token-dummy"
# 验证确认缺失与真设置失败的提示仍保留（静态断言）
if ! grep -q 'Cache Rules Edit 未核实' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q 'Zone Settings.*未核实' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q 'Origin Rules Edit 未核实' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'Cache Rules Edit（CDN 秘密路径绕过缓存需要' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'Zone Settings Edit（自动设 Full Strict 需要' "${SCRIPT_DIR}/install.sh" \
    && grep -q '未能设置 Cache Rule.*手动设 Bypass' "${SCRIPT_DIR}/install.sh" \
    && grep -q '未能自动设置 Cloudflare SSL 模式' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.7 确认缺失/真失败提示保留"
else bad "v2.7.7 提示保留静态断言"; fi

# ---- v2.7.8 acme.sh 合并更新 ----
# 夹具：假 acme 3.1.9 tarball（--install 拷贝自身到 home）
V278_SRC="${TMP}/v278-acme-src/acme.sh-3.1.9"
mkdir -p "${V278_SRC}/dnsapi"
cat > "${V278_SRC}/acme.sh" <<'EOF'
#!/bin/sh
VER=3.1.9
case "$1" in
    --install)
        home=""
        while [ $# -gt 0 ]; do
            case "$1" in --home) home="$2"; shift 2 ;; *) shift ;; esac
        done
        mkdir -p "${home}/dnsapi"
        cp "$0" "${home}/acme.sh"
        cp dnsapi/dns_cf.sh "${home}/dnsapi/dns_cf.sh"
        chmod +x "${home}/acme.sh"
        ;;
    --set-default-ca) exit 0 ;;
esac
exit 0
EOF
printf '# dns_cf fixture\n' > "${V278_SRC}/dnsapi/dns_cf.sh"
chmod +x "${V278_SRC}/acme.sh"
tar -czf "${TMP}/v278-acme.tar.gz" -C "${TMP}/v278-acme-src" acme.sh-3.1.9
V278_SHA="$(sha256sum "${TMP}/v278-acme.tar.gz" | awk '{print $1}')"
mkdir -p "${TMP}/v278-bin"
cat > "${TMP}/v278-bin/curl" <<EOF
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift 2 ;; *) shift ;; esac
done
cp "${TMP}/v278-acme.tar.gz" "\$out"
exit 0
EOF
chmod +x "${TMP}/v278-bin/curl"
# sha256 强制校验：错哈希拒绝、对哈希通过并记录
if (PATH="${TMP}/v278-bin:${PATH}" \
    SINGBOX_LITE_ACME_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
    download_acme "${TMP}/v278-dl-bad" 3.1.9) >"${TMP}/v278-sha-bad.log" 2>&1; then
    bad "v2.7.8 acme sha不符应拒绝"
elif grep -q 'sha256 校验不通过' "${TMP}/v278-sha-bad.log"; then
    ok "v2.7.8 acme更新sha256校验拒绝坏包"
else bad "v2.7.8 acme sha校验: $(cat "${TMP}/v278-sha-bad.log")"; fi
if (PATH="${TMP}/v278-bin:${PATH}" SINGBOX_LITE_ACME_SHA256="${V278_SHA}" \
    download_acme "${TMP}/v278-dl" 3.1.9 \
    && [ "${DOWNLOADED_ACME_SHA256}" = "${V278_SHA}" ]) \
    >"${TMP}/v278-sha-ok.log" 2>&1 \
    && [ -f "${TMP}/v278-dl/acme.sh-3.1.9/dnsapi/dns_cf.sh" ]; then
    ok "v2.7.8 acme更新sha256校验通过并记录"
else bad "v2.7.8 acme下载: $(cat "${TMP}/v278-sha-ok.log")"; fi
# cmd_update_acme：升级保留账户文件、版本核对
V278_HOME="${TMP}/v278-acme-home"
mkdir -p "${V278_HOME}"
printf '#!/bin/sh\nVER=3.1.8\n' > "${V278_HOME}/acme.sh"
chmod +x "${V278_HOME}/acme.sh"
printf 'account-marker' > "${V278_HOME}/account.conf"
if (require_installed() { :; }; CFG_FEATURES="reality,camo" CFG_ACME_EMAIL="" \
    ACME_HOME="${V278_HOME}" ASSUME_YES=1 UPD_ACME_LATEST="3.1.9" \
    PATH="${TMP}/v278-bin:${PATH}" cmd_update_acme) \
    >"${TMP}/v278-update.log" 2>&1 \
    && [ "$(acme_version_of "${V278_HOME}/acme.sh")" = "3.1.9" ] \
    && [ "$(cat "${V278_HOME}/account.conf")" = "account-marker" ] \
    && grep -q '更新完成: acme.sh 3.1.9' "${TMP}/v278-update.log"; then
    ok "v2.7.8 cmd_update_acme升级保留账户"
else bad "v2.7.8 cmd_update_acme: $(cat "${TMP}/v278-update.log")"; fi
# 拒绝降级 + 无证书功能不更新
if (require_installed() { :; }; CFG_FEATURES="reality,camo" CFG_ACME_EMAIL="" \
    ACME_HOME="${V278_HOME}" ASSUME_YES=1 UPD_ACME_LATEST="3.1.8" \
    cmd_update_acme) >"${TMP}/v278-down.log" 2>&1 \
    && grep -q '拒绝降级' "${TMP}/v278-down.log"; then
    ok "v2.7.8 acme拒绝降级"
else bad "v2.7.8 acme降级: $(cat "${TMP}/v278-down.log")"; fi
if (require_installed() { :; }; CFG_FEATURES="ss2022" \
    ACME_HOME="${V278_HOME}" ASSUME_YES=1 UPD_ACME_LATEST="3.1.9" \
    cmd_update_acme) >"${TMP}/v278-notneeded.log" 2>&1; then
    bad "v2.7.8 无证书功能不应更新acme"
elif grep -q '不需要证书/acme.sh' "${TMP}/v278-notneeded.log"; then
    ok "v2.7.8 无证书功能不更新acme"
else bad "v2.7.8 acme not-needed: $(cat "${TMP}/v278-notneeded.log")"; fi
# CLI/usage 接入 update-acme
if grep -q 'update-acme) cmd_update_acme' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'update-acme \[--yes\]' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'acme) ( cmd_update_acme )' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.7.8 update-acme CLI与合并执行接入"
else bad "v2.7.8 update-acme 接入静态断言"; fi


# 节点名 direct 不显示、中转出站名保留
CFG_NODE_NAME_PREFIX="🇺🇸 US-XTOM"
if [ "$(node_name Reality direct v4)" = "🇺🇸 US-XTOM-Reality-v4" ] \
    && [ "$(node_name AnyTLS relay-vps2 v4)" = "🇺🇸 US-XTOM-AnyTLS-relay-vps2-v4" ] \
    && [ "$(node_name CDN direct "")" = "🇺🇸 US-XTOM-CDN" ] \
    && [ "$(node_name CDN relay-vps2 "")" = "🇺🇸 US-XTOM-CDN-relay-vps2" ]; then
    ok "v2.7.8 节点名direct不显示中转保留"
else bad "v2.7.8 节点名: $(node_name Reality direct v4) / $(node_name AnyTLS relay-vps2 v4)"; fi
CFG_NODE_NAME_PREFIX=""

# ---- v2.8.0 Tunnel 可选节点 ----
CFG_FEATURES="reality,tunnel,camo"
[ "$(normalize_features 'ss2022,tunnel,reality')" = "reality,tunnel,ss2022" ] \
    && [ "$(normalize_bindings 'tunnel,reality')" = "reality,tunnel" ] \
    && ok "v2.8.0 tunnel协议顺序与绑定规范化" || bad "v2.8.0 tunnel规范化"
check "v2.8.0 tunnel名称合法" validate_tunnel_name "US-XTOM"
if validate_tunnel_name "bad name!"; then bad "v2.8.0 tunnel名称应拒绝空格"; else ok "v2.8.0 tunnel名称拒绝非法"; fi
CFG_NODE_NAME_PREFIX="🇺🇸 US-XTOM"
[ "$(default_tunnel_name)" = "US-XTOM" ] \
    && ok "v2.8.0 隧道名默认国家+公司名" || bad "v2.8.0 默认隧道名: $(default_tunnel_name)"
CFG_NODE_NAME_PREFIX=""
CFG_CAMO_DOMAIN="www.example.com" CFG_CDN_DOMAIN="" CFG_TUNNEL_DOMAIN="" CFG_REALITY_TARGET=""
V280_RP="$(random_tunnel_prefix example.com)"
case "${V280_RP}" in tunnel[0-9a-f]*) ok "v2.8.0 Tunnel随机前缀" ;; *) bad "v2.8.0 随机前缀: ${V280_RP}" ;; esac
cat > "${TMP}/tunnel.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token-dummy
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=tunnel
TUNNEL_PREFIX=tun
TUNNEL_NAME=US-XTOM
PUBLIC_IPV4=203.0.113.10
NODE_NAME_PREFIX=US-XTOM
EOF
SINGBOX_ENV_FILE="${TMP}/tunnel.env" load_input
if [ "${CFG_FEATURES}" = "tunnel,camo" ] && [ "${CFG_TUNNEL_DOMAIN}" = "tun.example.com" ] \
    && [ "${CFG_TUNNEL_ZONE}" = "example.com" ] && [ "${CFG_TUNNEL_NAME}" = "US-XTOM" ]; then
    ok "v2.8.0 load_input Tunnel域名/名称"
else bad "v2.8.0 load_input: ${CFG_FEATURES} ${CFG_TUNNEL_DOMAIN} ${CFG_TUNNEL_NAME}"; fi
CFG_TUNNEL_ID="tunnelX" CFG_CF_ACCOUNT_ID="acct123" CFG_TUNNEL_PATH="/secretpath"
write_env_file; read_env_file
if [ "${CFG_TUNNEL_NAME}" = "US-XTOM" ] && [ "${CFG_TUNNEL_ID}" = "tunnelX" ] \
    && [ "${CFG_CF_ACCOUNT_ID}" = "acct123" ] && [ "${CFG_TUNNEL_PATH}" = "/secretpath" ]; then
    ok "v2.8.0 Tunnel状态往返"
else bad "v2.8.0 状态往返: ${CFG_TUNNEL_NAME}/${CFG_TUNNEL_ID}/${CFG_CF_ACCOUNT_ID}"; fi
cat > "${TMP}/tunnel-clash.env" <<'EOF'
CLOUDFLARE_TOKEN=test-token-dummy
ZONE_NAME=example.com
CAMO_PREFIX=www
FEATURES=tunnel
TUNNEL_PREFIX=www
TUNNEL_NAME=bad name
EOF
if (SINGBOX_ENV_FILE="${TMP}/tunnel-clash.env" install_prevalidate_noninteractive) \
        >"${TMP}/v280-pre.log" 2>&1; then
    bad "v2.8.0 预校验应拒绝Tunnel冲突/非法名"
elif grep -q 'Tunnel 域名不能与伪装/CDN 域名相同' "${TMP}/v280-pre.log" \
    && grep -q 'TUNNEL_NAME 不合法' "${TMP}/v280-pre.log"; then
    ok "v2.8.0 非交互预校验Tunnel冲突与名称"
else bad "v2.8.0 预校验: $(cat "${TMP}/v280-pre.log")"; fi
CFG_FEATURES="tunnel,camo" CFG_CAMO_DOMAIN="www.example.com" CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com" CFG_TUNNEL_DOMAIN="tun.example.com" CFG_TUNNEL_ZONE="example.com"
CFG_TUNNEL_NAME="US-XTOM" CFG_TUNNEL_PATH="/tunnelsecret" CFG_PUBLIC_IPV4="203.0.113.10"
CFG_NODE_NAME_PREFIX="US-XTOM" CFG_CDN_PREFERRED_DOMAIN="cf.090227.xyz"
gen_credentials direct all
mkdir -p "${OUTBOUNDS_DIR}"
cat > "${OUTBOUNDS_DIR}/relay-tun.json" <<'EOF'
{"type":"shadowsocks","tag":"relay-tun","server":"203.0.113.50","server_port":8388,
 "method":"2022-blake3-aes-128-gcm","password":"dGVzdA=="}
EOF
gen_credentials relay-tun "tunnel"
write_singbox_config "${TMP}/config-tunnel.json"
python3 - "${TMP}/config-tunnel.json" <<'PYEOF' && ok "v2.8.0 Tunnel入站配置与绑定用户" || bad "v2.8.0 Tunnel入站配置"
import json, sys
cfg = json.load(open(sys.argv[1]))
inb = {i["tag"]: i for i in cfg["inbounds"]}
t = inb["vless-tunnel-in"]
assert t["listen"] == "127.0.0.1" and t["listen_port"] == 10447, t
assert [u["name"] for u in t["users"]] == ["direct", "relay-tun"], t
assert t["transport"] == {"type": "ws", "path": "/tunnelsecret"}, t
PYEOF
V280_INFO="$(print_client_info all)"
if grep -q 'vless://.*@cf.090227.xyz:443?.*sni=tun.example.com.*host=tun.example.com.*path=%2Ftunnelsecret#US-XTOM-Tunnel' <<< "${V280_INFO}" \
    && grep -q 'US-XTOM-Tunnel-relay-tun' <<< "${V280_INFO}" \
    && grep -q 'servername: tun.example.com' <<< "${V280_INFO}"; then
    ok "v2.8.0 Tunnel节点链接/YAML/节点名"
else bad "v2.8.0 Tunnel节点池: ${V280_INFO}"; fi
# v2.8.1 CDN 与 Tunnel 链接每条空一行（Tunnel 曾误用字面 \n 挤在一起）；
# v2.8.2 起 CDN/Tunnel 各自成组、组间有标题，无直连时不出 v4/v6 标题
CFG_FEATURES="cdn,tunnel,camo" CFG_CDN_DOMAIN="cdn.example.com"
CFG_CDN_PATH="/cdnsecret" CFG_CDN_ORIGIN_PORT="52434"
gen_credentials direct all
print_client_info all > "${TMP}/v281-info.txt"
CFG_FEATURES="tunnel,camo"
python3 - "${TMP}/v281-info.txt" <<'PYEOF' && ok "v2.8.1 CDN/Tunnel链接空行分隔且YAML无字面换行" || bad "v2.8.1 CDN/Tunnel链接空行"
import re, sys
text = open(sys.argv[1]).read()
assert "\\n" not in text, text
lines = text.splitlines()
idx = [i for i, l in enumerate(lines)
       if re.match(r'^(vless|anytls|hysteria2|ss)://', l)]
assert len(idx) >= 3, lines
heads = {'IPv4 节点:', 'IPv6 节点:', 'CDN 节点:', 'Tunnel 节点:'}
for a, b in zip(idx, idx[1:]):
    same_group = b == a + 2 and lines[a + 1] == ''
    next_group = (b == a + 4 and lines[a + 1] == ''
                  and lines[a + 2] in heads and lines[a + 3] == '')
    assert same_group or next_group, (a, b, lines[a:b + 1])
assert any('sni=cdn.example.com' in lines[i] for i in idx)
assert any('sni=tun.example.com' in lines[i] for i in idx)
assert "\n  - name:" in text and "servername: tun.example.com" in text
# v2.8.2 分组：CDN 组在 Tunnel 组前，无 v4/v6 空标题
assert lines.count('CDN 节点:') == 1 and lines.count('Tunnel 节点:') == 1
assert 'IPv4 节点:' not in lines and 'IPv6 节点:' not in lines
hc, ht = lines.index('CDN 节点:'), lines.index('Tunnel 节点:')
assert hc < ht
assert all(hc < i < ht for i in idx if 'sni=cdn.example.com' in lines[i])
assert all(i > ht for i in idx if 'sni=tun.example.com' in lines[i])
PYEOF
V280_CLIENT_JSON="$(node_client_outbound_json tunnel direct cf.090227.xyz)"
printf '%s' "${V280_CLIENT_JSON}" | jq -e '.server == "cf.090227.xyz" and .tls.server_name == "tun.example.com" and .transport.path == "/tunnelsecret"' >/dev/null \
    && ok "v2.8.0 test-nodes Tunnel客户端配置" || bad "v2.8.0 Tunnel客户端JSON"
V280_OLD_UUID="$(cred_field relay-tun tunnel_uuid)"
reset_credential_fields relay-tun tunnel
[ -n "$(cred_field relay-tun tunnel_uuid)" ] \
    && [ "$(cred_field relay-tun tunnel_uuid)" != "${V280_OLD_UUID}" ] \
    && ok "v2.8.0 重置Tunnel凭据字段" || bad "v2.8.0 reset tunnel_uuid"
gen_credentials relay-tun "tunnel"
CFG_TOKEN="test-token-dummy" CFG_TUNNEL_ID="" CFG_CF_ACCOUNT_ID="" CFG_TUNNEL_ZONE_ID=""
CF_ZONES_JSON="[]"; cf_list_zones >/dev/null
mkdir -p "${ETC_DIR}" "$(dirname "${CLOUDFLARED_BIN}")"
printf '#!/bin/sh\necho "cloudflared version 2026.1.0 (built test)"\n' > "${CLOUDFLARED_BIN}"
chmod +x "${CLOUDFLARED_BIN}"
CF_JOURNAL_FILE="${TMP}/v280-journal.jsonl"; : > "${CF_JOURNAL_FILE}"
cf_ensure_tunnel >"${TMP}/v280-ensure.log" 2>&1
V280_TID="${CFG_TUNNEL_ID}"
V280_STATE_OK=0
python3 - "${TMP}/cf-state.json" "${V280_TID}" <<'PYEOF' && V280_STATE_OK=1
import json, sys
st = json.load(open(sys.argv[1])); tid = sys.argv[2]
tun = [t for t in st["tunnels"] if t["id"] == tid and not t.get("deleted_at")]
assert len(tun) == 1 and tun[0]["name"] == "US-XTOM", tun
ing = tun[0]["config"]["ingress"]
assert ing[0] == {"hostname": "tun.example.com", "path": "^/tunnelsecret$",
                  "service": "http://127.0.0.1:10447"}, ing
assert ing[1] == {"hostname": "tun.example.com",
                  "service": "http://127.0.0.1:18080"}, ing
assert ing[2] == {"service": "http_status:404"}, ing
rec = [r for r in st["records"] if r["name"] == "tun.example.com" and r["type"] == "CNAME"]
assert len(rec) == 1 and rec[0]["content"] == f"{tid}.cfargotunnel.com" and rec[0]["proxied"] is True, rec
PYEOF
if [ -n "${V280_TID}" ] && [ "${CFG_CF_ACCOUNT_ID}" = "acct123" ] \
    && [ "$(stat -c '%a' "${TUNNEL_TOKEN_PATH}")" = "600" ] \
    && grep -q "mock-tunnel-token-${V280_TID}" "${TUNNEL_TOKEN_PATH}" \
    && [ "${V280_STATE_OK}" = "1" ]; then
    ok "v2.8.0 API建隧道/ingress/DNS/token0600"
else bad "v2.8.0 cf_ensure_tunnel: $(cat "${TMP}/v280-ensure.log")"; fi
cf_ensure_tunnel >"${TMP}/v280-ensure2.log" 2>&1
[ "${CFG_TUNNEL_ID}" = "${V280_TID}" ] \
    && ok "v2.8.0 Tunnel复用幂等" || bad "v2.8.0 Tunnel幂等: ${CFG_TUNNEL_ID} vs ${V280_TID}"
DOCTOR_PASS=0 DOCTOR_WARN=0 DOCTOR_FAIL=0
V280_DOCTOR="$(doctor_tunnel)"
grep -q '✓ Tunnel：US-XTOM healthy' <<< "${V280_DOCTOR}" \
    && ok "v2.8.0 doctor Tunnel healthy+DNS" || bad "v2.8.0 doctor: ${V280_DOCTOR}"
write_units
if grep -q 'Description=singbox-lite cloudflared' "${UNIT_DIR}/singbox-lite-cloudflared.service" \
    && grep -q -- '--token-file' "${UNIT_DIR}/singbox-lite-cloudflared.service" \
    && ! grep -q 'mock-tunnel-token' "${UNIT_DIR}/singbox-lite-cloudflared.service"; then
    ok "v2.8.0 cloudflared unit token-file不进argv"
else bad "v2.8.0 cloudflared unit"; fi
( CFG_FEATURES="reality,camo"; write_units )
[ ! -e "${UNIT_DIR}/singbox-lite-cloudflared.service" ] \
    && ok "v2.8.0 不选Tunnel不写cloudflared unit" || bad "v2.8.0 unit残留"
write_units
if (CFG_TOKEN="token-no-tunnel"; cf_probe_tunnel acct123) >/dev/null 2>&1; then
    bad "v2.8.0 无Tunnel权限应探针失败"
else
    V280_PROBE_OUT="$(CFG_TOKEN="token-no-tunnel"; cf_probe_tunnel acct123 >/dev/null 2>&1; \
     printf '%s' "${CF_MISSING_PERMISSIONS}")"
    grep -q 'Cloudflare Tunnel Edit' <<< "${V280_PROBE_OUT}" \
        && ok "v2.8.0 Tunnel权限探针指出缺项" || bad "v2.8.0 Tunnel探针文案"
fi
CFG_TOKEN="test-token-dummy"
CFG_TUNNEL_NAME="ROLLBACK-TEST" CFG_TUNNEL_DOMAIN="tunrb.example.com" CFG_TUNNEL_ID=""
CF_JOURNAL_FILE="${TMP}/v280-journal2.jsonl"; : > "${CF_JOURNAL_FILE}"
cf_ensure_tunnel >"${TMP}/v280-rb.log" 2>&1
V280_RB_ID="${CFG_TUNNEL_ID}"
cf_journal_rollback >"${TMP}/v280-rb2.log" 2>&1
python3 - "${TMP}/cf-state.json" "${V280_RB_ID}" <<'PYEOF' && ok "v2.8.0 Tunnel journal回滚删隧道" || bad "v2.8.0 journal回滚"
import json, sys
st = json.load(open(sys.argv[1]))
tun = [t for t in st["tunnels"] if t["id"] == sys.argv[2]]
assert tun and tun[0].get("deleted_at"), tun
PYEOF
CFG_TUNNEL_NAME="US-XTOM" CFG_TUNNEL_DOMAIN="tun.example.com" CFG_TUNNEL_PREFIX="tun"
CFG_TUNNEL_ZONE="example.com" CFG_TUNNEL_ID="${V280_TID}" CFG_FEATURES="tunnel,camo"
V280_SETDOM_OUT="$(
    systemctl() { return 0; }
    offer_test_nodes() { :; }
    ASSUME_YES=1 cmd_set_tunnel_domain tunnew example.com 2>&1
)"
V280_SETDOM_OK=0
python3 - "${TMP}/cf-state.json" "${V280_TID}" <<'PYEOF' && V280_SETDOM_OK=1
import json, sys
st = json.load(open(sys.argv[1])); tid = sys.argv[2]
tun = [t for t in st["tunnels"] if t["id"] == tid][0]
assert tun["config"]["ingress"][0]["hostname"] == "tunnew.example.com", tun
assert tun["config"]["ingress"][1] == {"hostname": "tunnew.example.com",
    "service": "http://127.0.0.1:18080"}, tun
names = [r["name"] for r in st["records"] if r["type"] == "CNAME"]
assert "tunnew.example.com" in names and "tun.example.com" not in names, names
PYEOF
if grep -q 'tunnel 域名已更新为 tunnew.example.com' <<< "${V280_SETDOM_OUT}" \
    && [ "${V280_SETDOM_OK}" = "1" ]; then
    ok "v2.8.0 set-domain tunnel换域名删旧CNAME"
else bad "v2.8.0 set-domain tunnel: ${V280_SETDOM_OUT}"; fi
CFG_TUNNEL_DOMAIN="tunnew.example.com" CFG_TUNNEL_PREFIX="tunnew"
delete_feature_cf_cleanup tunnel "${CFG_TUNNEL_DOMAIN}" example.com 0 0 \
    >"${TMP}/v280-del.log" 2>&1
purge_feature_credentials tunnel
purge_feature_state tunnel
V280_DEL_OK=0
python3 - "${TMP}/cf-state.json" "${V280_TID}" <<'PYEOF' && V280_DEL_OK=1
import json, sys
st = json.load(open(sys.argv[1])); tid = sys.argv[2]
tun = [t for t in st["tunnels"] if t["id"] == tid]
assert tun and tun[0].get("deleted_at"), tun
assert not [r for r in st["records"] if r["name"] == "tunnew.example.com"], st["records"]
PYEOF
if [ "${V280_DEL_OK}" = "1" ] && [ -z "${CFG_TUNNEL_DOMAIN}" ] && [ -z "${CFG_TUNNEL_ID}" ] \
    && [ ! -e "${TUNNEL_TOKEN_PATH}" ] && [ ! -e "${CLOUDFLARED_BIN}" ] \
    && [ -z "$(cred_field direct tunnel_uuid)" ]; then
    ok "v2.8.0 删除Tunnel清隧道/DNS/凭据/状态/token/二进制"
else bad "v2.8.0 删除清理: $(cat "${TMP}/v280-del.log")"; fi
printf '#!/bin/sh\necho "cloudflared version 2026.1.0 (built test)"\n' > "${CLOUDFLARED_BIN}"
chmod +x "${CLOUDFLARED_BIN}"
printf '{"tag_name":"2026.2.0"}' > "${TMP}/cloudflared-release.json"
export SINGBOX_LITE_CLOUDFLARED_GITHUB_API="file://${TMP}/cloudflared-release.json"
[ "$(github_latest_tag cloudflared)" = "2026.2.0" ] && [ "$(cloudflared_current_version)" = "2026.1.0" ] \
    && ok "v2.8.0 cloudflared版本解析" || bad "v2.8.0 cloudflared版本"
CFG_FEATURES="tunnel,camo" CFG_VERSION="1.14.9"
check_updates >"${TMP}/v280-check.log" 2>&1
V280_TABLE="$(print_update_table)"
if [ "${UPD_CLOUDFLARED_STATE}" = "update" ] \
    && grep -qw cloudflared <<< "${UPD_SELECTABLE[*]}" \
    && grep -q 'cloudflared.*2026.1.0 -> 2026.2.0.*可更新' <<< "${V280_TABLE}"; then
    ok "v2.8.0 合并更新含cloudflared可选"
else bad "v2.8.0 合并更新: ${UPD_CLOUDFLARED_STATE} ${UPD_SELECTABLE[*]} ${V280_TABLE}"; fi
CFG_FEATURES="reality,camo"
check_updates >"${TMP}/v280-check2.log" 2>&1
unset SINGBOX_LITE_CLOUDFLARED_GITHUB_API
V280_TABLE2="$(print_update_table)"
if [ "${UPD_CLOUDFLARED_STATE}" = "not-needed" ] \
    && ! grep -qw cloudflared <<< "${UPD_SELECTABLE[*]}" \
    && ! grep -q cloudflared <<< "${V280_TABLE2}"; then
    ok "v2.8.0 不选Tunnel合并更新不查cloudflared"
else bad "v2.8.0 不选Tunnel更新: ${UPD_CLOUDFLARED_STATE} ${UPD_SELECTABLE[*]}"; fi
if (require_installed() { :; }; CFG_FEATURES="reality,camo" ASSUME_YES=1 cmd_update_cloudflared) \
        >"${TMP}/v280-upd.log" 2>&1; then
    bad "v2.8.0 未启用Tunnel不应更新cloudflared"
elif grep -q '未启用 Tunnel，不更新 cloudflared' "${TMP}/v280-upd.log"; then
    ok "v2.8.0 update-cloudflared未启用拒绝"
else bad "v2.8.0 update-cloudflared: $(cat "${TMP}/v280-upd.log")"; fi
if (require_installed() { :; }; CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.1.0" cmd_update_cloudflared) \
        >"${TMP}/v280-upd2.log" 2>&1 \
    && grep -q '已是最新版 2026.1.0' "${TMP}/v280-upd2.log"; then
    ok "v2.8.0 cloudflared已最新不下载"
else bad "v2.8.0 cloudflared已最新: $(cat "${TMP}/v280-upd2.log")"; fi
if grep -q '5) tunnel' "${SCRIPT_DIR}/install.sh" \
    && grep -qF 'all_feats=("${PROTOCOL_FEATURE_LIST[@]}")' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'update-cloudflared) cmd_update_cloudflared' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'cloudflared) ( cmd_update_cloudflared )' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'logs \[singbox|nginx|cloudflared|timers\]' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'set-domain <camo|cdn|tunnel>' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.0 安装/增删列表与CLI接入Tunnel"
else bad "v2.8.0 静态接入断言"; fi
CFG_NODE_NAME_PREFIX=""

# ---- v2.8.3 已存中转出站改名 ----
OUTBOUNDS_DIR="${ETC_DIR}/outbounds"; CREDENTIALS_DIR="${ETC_DIR}/credentials"
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
systemctl() { return 0; }
ASSUME_YES=1
cat > "${TMP}/fake-sing-box-rename" <<'STUB'
#!/bin/sh
if [ "$1" = "check" ] && [ -f "${FAIL_FLAG:-/nonexistent}" ]; then exit 1; fi
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then
    cat /proc/sys/kernel/random/uuid; exit 0
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box-rename"
BIN_PATH="${TMP}/fake-sing-box-rename"
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_CDN_PATH="/cdnsecret"; CFG_CDN_ORIGIN_PORT=52434
CFG_REALITY_TARGET="www.debian.org"; CFG_PUBLIC_IPV4="203.0.113.10"
CFG_PUBLIC_IPV6=""; CFG_NODE_NAME_PREFIX="hk1"
CFG_PORT=443; CFG_ANYTLS_PORT=8443
gen_credentials direct all
write_env_file
cmd_add_outbound relay-old "${TMP}/jp.json" "reality,anytls" >/dev/null
V283_UUID="$(cred_field relay-old uuid)"
V283_PW="$(cred_field relay-old anytls_password)"
cmd_rename_outbound relay-old relay-new >"${TMP}/v283-rename.log" 2>&1
if [ ! -e "${OUTBOUNDS_DIR}/relay-old.json" ] \
    && [ ! -e "${CREDENTIALS_DIR}/relay-old.json" ] \
    && [ "$(jq -r '.tag' "${OUTBOUNDS_DIR}/relay-new.json")" = "relay-new" ] \
    && [ "$(jq -r '.server' "${OUTBOUNDS_DIR}/relay-new.json")" = "relay-jp.example.net" ] \
    && [ "$(stat -c '%a' "${OUTBOUNDS_DIR}/relay-new.json")" = "600" ] \
    && [ "$(stat -c '%a' "${CREDENTIALS_DIR}/relay-new.json")" = "600" ] \
    && [ "$(cred_field relay-new uuid)" = "${V283_UUID}" ] \
    && [ "$(cred_field relay-new anytls_password)" = "${V283_PW}" ] \
    && [ "$(outbound_bindings relay-new)" = "reality,anytls" ]; then
    ok "v2.8.3 改名同步文件/tag且绑定凭据保留"
else bad "v2.8.3 改名: $(cat "${TMP}/v283-rename.log")"; fi
write_singbox_config "${TMP}/config-v283.json"
python3 - "${TMP}/config-v283.json" <<'PYEOF' && ok "v2.8.3 改名同步入站用户名/auth_user/outbound tag" || bad "v2.8.3 配置同步"
import json, sys
cfg = json.load(open(sys.argv[1]))
users = [u["name"] for i in cfg["inbounds"] for u in i.get("users", [])]
assert "relay-new" in users and "relay-old" not in users, users
assert any(r.get("auth_user") == ["relay-new"] and r.get("outbound") == "relay-new"
           for r in cfg["route"]["rules"]), cfg["route"]["rules"]
assert not any(r.get("auth_user") == ["relay-old"] for r in cfg["route"]["rules"])
tags = [o["tag"] for o in cfg["outbounds"]]
assert "relay-new" in tags and "relay-old" not in tags, tags
PYEOF
V283_INFO="$(print_client_info)"
if grep -q '#hk1-AnyTLS-relay-new-v4' <<< "${V283_INFO}" \
    && ! grep -q 'relay-old' <<< "${V283_INFO}" \
    && grep -q 'relay-new' "${NODES_PATH}" \
    && ! grep -q 'relay-old' "${NODES_PATH}"; then
    ok "v2.8.3 改名同步节点名与nodes.txt"
else bad "v2.8.3 节点名同步"; fi
# 零绑定仅存储出站也可改名，仍不进节点池/配置
cmd_add_outbound relay-store-old "${TMP}/jp.json" none >/dev/null
cmd_rename_outbound relay-store-old relay-store-new >/dev/null
write_singbox_config "${TMP}/config-v283-store.json"
V283_INFO="$(print_client_info)"
if [ -z "$(outbound_bindings relay-store-new)" ] \
    && [ "$(bindings_display relay-store-new)" = "未绑定（仅存储）" ] \
    && ! grep -q 'relay-store-new' "${TMP}/config-v283-store.json" \
    && grep -q 'relay-store-new -> 未绑定（仅存储）' <<< "${V283_INFO}" \
    && ! grep -q 'AnyTLS-relay-store-new' <<< "${V283_INFO}"; then
    ok "v2.8.3 零绑定出站改名仍仅存储"
else bad "v2.8.3 零绑定改名"; fi
# 重名（含仅剩凭据文件的孤儿名）拒绝且原出站不动
cmd_add_outbound relay-taken "${TMP}/jp.json" none >/dev/null
printf '{"bindings":"anytls"}\n' > "${CREDENTIALS_DIR}/relay-orphan.json"
V283_DUP_OK=1
for V283_TARGET in relay-taken relay-orphan; do
    if (cmd_rename_outbound relay-new "${V283_TARGET}") \
            >"${TMP}/v283-dup.log" 2>&1; then
        V283_DUP_OK=0
    fi
    grep -q '已存在，请改名' "${TMP}/v283-dup.log" || V283_DUP_OK=0
done
rm -f "${CREDENTIALS_DIR}/relay-orphan.json"
if [ "${V283_DUP_OK}" = "1" ] \
    && [ -f "${OUTBOUNDS_DIR}/relay-new.json" ] \
    && [ "$(cred_field relay-new anytls_password)" = "${V283_PW}" ] \
    && [ -f "${OUTBOUNDS_DIR}/relay-taken.json" ]; then
    ok "v2.8.3 改名重名拒绝且原出站不动"
else bad "v2.8.3 重名拒绝"; fi
# 同名/保留名/非法名、direct 与不存在的旧名拒绝
V283_BAD_OK=1
for V283_TARGET in relay-new direct proxy warp reject 'bad/name' '-bad'; do
    (cmd_rename_outbound relay-new "${V283_TARGET}") >/dev/null 2>&1 \
        && V283_BAD_OK=0
done
(cmd_rename_outbound direct relay-direct-new) >/dev/null 2>&1 && V283_BAD_OK=0
(cmd_rename_outbound relay-missing relay-x) >/dev/null 2>&1 && V283_BAD_OK=0
if [ "${V283_BAD_OK}" = "1" ] \
    && [ -f "${OUTBOUNDS_DIR}/relay-new.json" ] \
    && [ ! -e "${OUTBOUNDS_DIR}/relay-x.json" ]; then
    ok "v2.8.3 改名同名/保留/非法/direct/不存在拒绝"
else bad "v2.8.3 非法改名拒绝"; fi
# 改名中途校验失败回滚：旧名文件/凭据恢复，新名无残留
export FAIL_FLAG="${TMP}/fail-flag"
touch "${FAIL_FLAG}"
V283_STUB_FAILS=0
"${BIN_PATH}" check -c /dev/null >/dev/null 2>&1 || V283_STUB_FAILS=1
if [ "${V283_STUB_FAILS}" != "1" ]; then
    bad "v2.8.3 改名回滚夹具check应失败"
elif (cmd_rename_outbound relay-new relay-rolled) >"${TMP}/v283-roll.log" 2>&1; then
    bad "v2.8.3 改名check失败应报错"
else
    ok "v2.8.3 改名check失败报错"
fi
rm -f "${FAIL_FLAG}"
if [ -f "${OUTBOUNDS_DIR}/relay-new.json" ] \
    && [ "$(cred_field relay-new anytls_password)" = "${V283_PW}" ] \
    && [ ! -e "${OUTBOUNDS_DIR}/relay-rolled.json" ] \
    && [ ! -e "${CREDENTIALS_DIR}/relay-rolled.json" ]; then
    ok "v2.8.3 改名失败回滚旧名无残留"
else bad "v2.8.3 改名回滚: outbounds=$(ls "${OUTBOUNDS_DIR}" 2>/dev/null | tr '\n' ' ') credentials=$(ls "${CREDENTIALS_DIR}" 2>/dev/null | tr '\n' ' ') pw_same=$([ "$(cred_field relay-new anytls_password)" = "${V283_PW}" ] && printf yes || printf no) log=$(tail -n 5 "${TMP}/v283-roll.log" | tr '\n' '|') armed=${INSTALL_ARMED}/${INSTALL_OK} tmpdir=${TMP_DIR} backup=${CHANGE_BACKUP} snap=$(ls "${TMP_DIR}/change-backup/etc/outbounds" 2>/dev/null | tr '\n' ' ') etcld=$(ls -ld "${ETC_DIR}" "${OUTBOUNDS_DIR}" 2>/dev/null | tr '\n' '|')"; fi
# 菜单改名：重名提示重输，改对后确认执行
# 选出站已改编号/箭头选择（v2.8.18）：relay-store-new 为第 2 个
V283_MENU_OUT="$(printf '2\n5\n2\nrelay-taken\nrelay-store-renamed\n0\n' \
    | menu_modify 2>&1)"
if grep -q '5) 改名（仅中转出站）' <<< "${V283_MENU_OUT}" \
    && grep -q '出站名 relay-taken 已存在，请改名' <<< "${V283_MENU_OUT}" \
    && [ -f "${OUTBOUNDS_DIR}/relay-store-renamed.json" ] \
    && [ ! -e "${OUTBOUNDS_DIR}/relay-store-new.json" ]; then
    ok "v2.8.3 出站管理菜单改名重名重输"
else bad "v2.8.3 菜单改名: ${V283_MENU_OUT}"; fi
# CLI 接入：usage/dispatch/菜单文案，缺参 与无关参数拒绝
if grep -q 'rename-outbound <旧名> <新名>' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'rename-outbound) cmd_rename_outbound' "${SCRIPT_DIR}/install.sh" \
    && grep -q '出站管理（添加多条/编辑/删除/改绑定/改名）' "${SCRIPT_DIR}/install.sh" \
    && ! (main rename-outbound relay-new) >/dev/null 2>&1 \
    && ! (main rename-outbound relay-new relay-x --bind anytls) >/dev/null 2>&1; then
    ok "v2.8.3 rename-outbound CLI/菜单/README接入"
else bad "v2.8.3 CLI接入"; fi


# ---- v2.8.3 删除协议多选 + 运行 singbox 自动检查更新 ----
# 当前 reality,anytls,hy2,cdn,camo（改名段状态）；删光全部拒绝且不动
if (ASSUME_YES=1 cmd_disable reality,anytls,hy2,cdn) >"${TMP}/v283-delall.log" 2>&1; then
    bad "v2.8.3 删除全部协议应拒绝"
elif grep -q '不能删除全部协议' "${TMP}/v283-delall.log" \
    && feature_enabled hy2 && feature_enabled cdn; then
    ok "v2.8.3 多选删除全部协议拒绝且不动"
else bad "v2.8.3 删全部: $(cat "${TMP}/v283-delall.log")"; fi
# 一次多选删 hy2+cdn：一个事务，凭据/绑定清，CDN 证书域名保留
ASSUME_YES=1 cmd_disable hy2,cdn >"${TMP}/v283-del2.log" 2>&1
read_env_file
V283_DEL_INFO="$(print_client_info)"
if [ "${CFG_FEATURES}" = "reality,anytls,camo" ] \
    && [ -z "$(cred_field direct hy2_password)" ] \
    && [ -z "$(cred_field direct cdn_uuid)" ] \
    && [ "$(outbound_bindings relay-new)" = "reality,anytls" ] \
    && [ "${CFG_CDN_RETAINED}" = "1" ] && [ -z "${CFG_CDN_PATH}" ] \
    && ! grep -q 'Hy2-relay-new\|CDN-relay-new' <<< "${V283_DEL_INFO}"; then
    ok "v2.8.3 多选删除hy2+cdn一次删完保留CDN证书域名"
else bad "v2.8.3 多选删除: ${CFG_FEATURES} $(cat "${TMP}/v283-del2.log")"; fi
# 菜单删除多选：非法编号重输、选满全部重选、最后单选删 anytls
V283_MENU_DEL="$(printf '2\n9\n1 2\n2\n' | menu_add_remove_protocol 2>&1)"
read_env_file
if grep -q '可多选' <<< "${V283_MENU_DEL}" \
    && grep -q '输入不合法' <<< "${V283_MENU_DEL}" \
    && grep -q '不能删除全部协议，至少保留一个' <<< "${V283_MENU_DEL}" \
    && [ "${CFG_FEATURES}" = "reality,camo" ] \
    && [ -z "$(cred_field direct anytls_password)" ]; then
    ok "v2.8.3 菜单删除多选非法/删光重选后删除"
else bad "v2.8.3 菜单删除多选: ${CFG_FEATURES} ${V283_MENU_DEL}"; fi
# 菜单无更新项、入口自动检查；跳过开关与 README/usage 同步
if ! grep -q '^menu_update()' "${SCRIPT_DIR}/install.sh" \
    && grep -q '^auto_check_updates()' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'auto_check_updates' <<< "$(grep -A8 '^menu_installed()' "${SCRIPT_DIR}/install.sh")" \
    && grep -q 'SINGBOX_LITE_NO_UPDATE_CHECK' "${SCRIPT_DIR}/install.sh" \
    && grep -q '每次运行自动检查更新' "${SCRIPT_DIR}/README.md" \
    && grep -q 'disable <功能>\[,<功能>...\]' "${SCRIPT_DIR}/install.sh" \
    && [ -z "$(SINGBOX_LITE_NO_UPDATE_CHECK=1 auto_check_updates)" ]; then
    ok "v2.8.3 菜单删更新项改入口自动检查可跳过"
else bad "v2.8.3 自动检查更新接入"; fi



# ---- v2.8.4 自动检查 6 小时缓存 + 失败静默 + 手动强制实查 ----
# 计数型夹具：各 latest 查询实查必留痕，缓存命中应零调用。
V284_CALLS="${TMP}/v284-calls.log"; : > "${V284_CALLS}"
check_script_latest() { echo script >> "${V284_CALLS}"; printf '%s' "${SCRIPT_VERSION}"; }
github_latest_tag() { echo "$1" >> "${V284_CALLS}"; case "$1" in singbox) printf '1.14.9' ;; acme) printf '3.1.8' ;; cloudflared) printf '2025.1.0' ;; esac; }
check_nginx_latest() { echo nginx >> "${V284_CALLS}"; printf '1.26.3-3ubuntu1'; }
singbox_current_version() { printf '1.14.9'; }
nginx_current_version() { printf '1.26.3-3ubuntu1'; }
acme_current_version() { printf '3.1.8'; }
cloudflared_current_version() { printf ''; }
CFG_FEATURES="reality,camo"
# 跳过开关保留：不查、不写缓存
update_cache_clear; : > "${V284_CALLS}"
V284_OUT="$(SINGBOX_LITE_NO_UPDATE_CHECK=1 auto_check_updates 2>&1)"
if [ -z "${V284_OUT}" ] && [ ! -s "${V284_CALLS}" ] \
    && [ ! -e "${UPDATE_CACHE_PATH}" ]; then
    ok "v2.8.4 NO_UPDATE_CHECK 跳过自动检查"
else bad "v2.8.4 跳过开关: out=${V284_OUT} calls=$(cat "${V284_CALLS}")"; fi
# 无缓存实查并落缓存（600，含 checked_at 与各组件状态）
V284_OUT="$(auto_check_updates 2>&1)"
if grep -q '全部已最新' <<< "${V284_OUT}" \
    && [ "$(wc -l < "${V284_CALLS}")" -eq 4 ] \
    && grep -q '^checked_at=[0-9]' "${UPDATE_CACHE_PATH}" \
    && grep -q '^script_state=latest$' "${UPDATE_CACHE_PATH}" \
    && grep -q '^cloudflared_state=not-needed$' "${UPDATE_CACHE_PATH}" \
    && [ "$(stat -c %a "${UPDATE_CACHE_PATH}")" = "600" ]; then
    ok "v2.8.4 无缓存实查并落缓存"
else bad "v2.8.4 实查落缓存: out=${V284_OUT} calls=$(cat "${V284_CALLS}") cache=$(cat "${UPDATE_CACHE_PATH}" 2>/dev/null)"; fi
# 缓存命中不实查，全部最新报一行
: > "${V284_CALLS}"
V284_OUT="$(auto_check_updates 2>&1)"
if [ "${V284_OUT}" = "自动检查更新：全部已最新。" ] \
    && [ ! -s "${V284_CALLS}" ]; then
    ok "v2.8.4 缓存命中不实查"
else bad "v2.8.4 缓存命中: out=${V284_OUT} calls=$(cat "${V284_CALLS}")"; fi
# 缓存里有可更新项仍出对照表提示多选（不实查）
UPD_SCRIPT_LATEST="9.9.9" UPD_SCRIPT_STATE="update" update_cache_save
: > "${V284_CALLS}"
V284_OUT="$(printf '0\n' | auto_check_updates 2>&1)"
if grep -q '脚本.*9.9.9.*可更新' <<< "${V284_OUT}" \
    && grep -q '已取消，未做更新' <<< "${V284_OUT}" \
    && [ ! -s "${V284_CALLS}" ]; then
    ok "v2.8.4 缓存有更新仍提示多选"
else bad "v2.8.4 缓存提示更新: out=${V284_OUT} calls=$(cat "${V284_CALLS}")"; fi
# 缓存过期（>6 小时）实查并刷新 checked_at
V284_OLD=$(( $(date +%s) - UPDATE_CACHE_TTL - 1 ))
sed -i "s/^checked_at=.*/checked_at=${V284_OLD}/" "${UPDATE_CACHE_PATH}"
: > "${V284_CALLS}"
V284_OUT="$(auto_check_updates 2>&1)"
V284_NEW="$(sed -n 's/^checked_at=//p' "${UPDATE_CACHE_PATH}")"
if grep -q '全部已最新' <<< "${V284_OUT}" \
    && [ -s "${V284_CALLS}" ] && [ "${V284_NEW}" -gt "${V284_OLD}" ]; then
    ok "v2.8.4 缓存过期实查并刷新"
else bad "v2.8.4 缓存过期: out=${V284_OUT} calls=$(cat "${V284_CALLS}") new=${V284_NEW}"; fi
# 自动模式检查失败静默：实查失败不 warn，缓存命中失败零输出
github_latest_tag() { echo "$1" >> "${V284_CALLS}"; case "$1" in singbox) return 1 ;; acme) printf '3.1.8' ;; cloudflared) printf '2025.1.0' ;; esac; }
update_cache_clear
V284_OUT="$(auto_check_updates 2>&1)"
V284_OUT2="$(auto_check_updates 2>&1)"
if ! grep -q '警告\|检查失败\|部分检查失败' <<< "${V284_OUT}" \
    && [ -z "${V284_OUT2}" ] \
    && grep -q '^singbox_state=failed$' "${UPDATE_CACHE_PATH}"; then
    ok "v2.8.4 自动检查失败静默进菜单"
else bad "v2.8.4 失败静默: out=${V284_OUT} out2=${V284_OUT2}"; fi
# 手动 check-update 绕过新鲜缓存强制实查并显示失败详情
require_installed() { read_env_file; }
: > "${V284_CALLS}"
V284_OUT="$(cmd_check_update 2>&1)"
if [ -s "${V284_CALLS}" ] \
    && grep -q '检查失败项: sing-box' <<< "${V284_OUT}" \
    && grep -q 'sing-box.*检查失败' <<< "${V284_OUT}"; then
    ok "v2.8.4 手动check-update绕过缓存显示失败"
else bad "v2.8.4 手动实查: out=${V284_OUT} calls=$(cat "${V284_CALLS}")"; fi
# 执行更新后缓存失效
cmd_update_nginx() { return 0; }
execute_update_items nginx >"${TMP}/v284-exec.log" 2>&1
if [ ! -e "${UPDATE_CACHE_PATH}" ]; then
    ok "v2.8.4 执行更新后缓存失效"
else bad "v2.8.4 更新后缓存仍在"; fi
# 卸载清理清单含缓存文件，README 同步缓存/静默/手动说明
if grep -q 'update-check-cache update-check-cache.tmp' "${SCRIPT_DIR}/install.sh" \
    && grep -q '缓存 6 小时' "${SCRIPT_DIR}/README.md" \
    && grep -q '失败静默' "${SCRIPT_DIR}/README.md" \
    && grep -q 'check-update` 强制实查' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.4 卸载清缓存与README同步"
else bad "v2.8.4 卸载/README同步"; fi


# ---- v2.8.4 Tunnel ingress 路径分流（秘密路径进节点、其余回伪装站）----
CFG_FEATURES="tunnel,camo" CFG_CAMO_DOMAIN="www.example.com" CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com" CFG_SEPARATE_CAMO_ZONE=0
CFG_TUNNEL_DOMAIN="tun.example.com" CFG_TUNNEL_ZONE="example.com"
CFG_TUNNEL_NAME="US-XTOM" CFG_TUNNEL_PATH="/tunnelsecret" CFG_PORT=443
CFG_CDN_DOMAIN="cdn.example.com" CFG_CDN_PATH="/cdnsecret" CFG_CDN_ORIGIN_PORT=52434
V284_ING="$(cf_tunnel_ingress_body)"
if printf '%s' "${V284_ING}" | jq -e '.config.ingress == [
        {hostname:"tun.example.com",path:"^/tunnelsecret$",
         service:"http://127.0.0.1:10447"},
        {hostname:"tun.example.com",service:"http://127.0.0.1:18080"},
        {service:"http_status:404"}]' >/dev/null; then
    ok "v2.8.4 Tunnel ingress秘密路径进WS其余回伪装站"
else bad "v2.8.4 Tunnel ingress: ${V284_ING}"; fi
# 秘密路径正则元字符转义+锚定，只认完整路径
V284_ING2="$(cf_tunnel_ingress_body tun.example.com '/a.b+c')"
if printf '%s' "${V284_ING2}" | jq -e \
        '.config.ingress[0].path == "^/a\\.b\\+c$"' >/dev/null; then
    ok "v2.8.4 Tunnel ingress路径正则转义锚定"
else bad "v2.8.4 Tunnel ingress正则: ${V284_ING2}"; fi
# 无伪装站（旧形态）其余路径回普通404，不进WS入站掐断
V284_ING3="$(CFG_FEATURES="tunnel"; cf_tunnel_ingress_body)"
if printf '%s' "${V284_ING3}" | jq -e \
        '.config.ingress[1] == {hostname:"tun.example.com",service:"http_status:404"}' \
        >/dev/null; then
    ok "v2.8.4 无伪装站Tunnel其余路径404不掐断"
else bad "v2.8.4 无伪装站ingress: ${V284_ING3}"; fi
# nginx 内部伪装站监听：tunnel+camo（无hy2）要有，reality+camo不要
write_nginx_config "${TMP}/nginx-tunnel-camo.conf"
CFG_FEATURES="reality,camo" CFG_REALITY_TARGET="www.microsoft.com"
write_nginx_config "${TMP}/nginx-reality-camo2.conf"
CFG_FEATURES="tunnel,camo"
if grep -q 'listen 127.0.0.1:18080' "${TMP}/nginx-tunnel-camo.conf" \
    && ! grep -q 'listen 127.0.0.1:18080' "${TMP}/nginx-reality-camo2.conf"; then
    ok "v2.8.4 nginx内部伪装站供Tunnel回落"
else bad "v2.8.4 nginx内部伪装站监听"; fi
# doctor：旧式ingress（整域名进WS）warn指repair，同步后pass
CFG_TOKEN="test-token-dummy"
CF_ZONES_JSON="[]"; cf_list_zones >/dev/null
mkdir -p "${ETC_DIR}" "$(dirname "${CLOUDFLARED_BIN}")"
printf '#!/bin/sh\necho "cloudflared version 2026.1.0 (built test)"\n' > "${CLOUDFLARED_BIN}"
chmod +x "${CLOUDFLARED_BIN}"
CFG_TUNNEL_ID="" CFG_CF_ACCOUNT_ID=""
CF_JOURNAL_FILE="${TMP}/v284-journal.jsonl"; : > "${CF_JOURNAL_FILE}"
cf_ensure_tunnel >"${TMP}/v284-ensure.log" 2>&1
cf_api_raw PUT "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}/configurations" \
    "$(jq -cn --arg h "${CFG_TUNNEL_DOMAIN}" \
        '{config:{ingress:[{hostname:$h,service:"http://127.0.0.1:10447"},{service:"http_status:404"}]}}')" \
    >/dev/null
DOCTOR_PASS=0 DOCTOR_WARN=0 DOCTOR_FAIL=0
V284_DOC_OLD="$(doctor_tunnel)"
cf_ensure_tunnel >"${TMP}/v284-ensure2.log" 2>&1
DOCTOR_PASS=0 DOCTOR_WARN=0 DOCTOR_FAIL=0
V284_DOC_NEW="$(doctor_tunnel)"
if grep -q '⚠ Tunnel.*ingress 不是路径分流.*repair' <<< "${V284_DOC_OLD}" \
    && grep -q '✓ Tunnel.*其余路径回伪装站' <<< "${V284_DOC_NEW}"; then
    ok "v2.8.4 doctor旧式ingress提示repair同步后通过"
else bad "v2.8.4 doctor ingress: old=${V284_DOC_OLD} new=${V284_DOC_NEW}"; fi
# 重置Tunnel秘密路径同步ingress（新路径进WS、其余仍回伪装站）
gen_credentials direct all
V284_OLD_PATH="${CFG_TUNNEL_PATH}"
V284_RESET_OUT="$(
    systemctl() { return 0; }
    offer_test_nodes() { :; }
    require_installed() { :; }
    ASSUME_YES=1 cmd_reset_credentials tunnel-path 2>&1
)"
V284_NEW_PATH="$(printf '%s' "${V284_RESET_OUT}" | sed -n 's/.*path=%2F\([0-9a-f]*\).*/\/\1/p' | head -n 1)"
V284_RESET_OK=0
python3 - "${TMP}/cf-state.json" "${CFG_TUNNEL_ID}" "${V284_NEW_PATH}" <<'PYEOF' && V284_RESET_OK=1
import json, sys
st = json.load(open(sys.argv[1])); tid, path = sys.argv[2], sys.argv[3]
assert path and path != "/tunnelsecret", path
tun = [t for t in st["tunnels"] if t["id"] == tid and not t.get("deleted_at")][0]
ing = tun["config"]["ingress"]
assert ing[0] == {"hostname": "tun.example.com", "path": f"^{path}$",
                  "service": "http://127.0.0.1:10447"}, ing
assert ing[1] == {"hostname": "tun.example.com",
                  "service": "http://127.0.0.1:18080"}, ing
PYEOF
if [ "${V284_RESET_OK}" = "1" ]; then
    ok "v2.8.4 重置Tunnel秘密路径同步ingress"
else bad "v2.8.4 重置路径同步ingress: path=${V284_NEW_PATH} out=${V284_RESET_OUT}"; fi
CFG_TUNNEL_PATH="${V284_OLD_PATH}"
# README 同步分流/repair说明
if grep -q '根路径等其余路径返回伪装站' "${SCRIPT_DIR}/README.md" \
    && grep -q 'repair` 同步 ingress 分流' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.4 README Tunnel路径分流说明"
else bad "v2.8.4 README Tunnel分流说明"; fi
if grep -q '官方入站无 fallback' "${SCRIPT_DIR}/README.md" \
    && grep -q 'nginx SNI 前置也挡不住带正确 SNI 的主动探测' "${SCRIPT_DIR}/README.md" \
    && grep -q 'AnyTLS 为备用' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.4 README AnyTLS无fallback与SNI前置说明"
else bad "v2.8.4 README AnyTLS fallback说明"; fi

# ---- v2.8.5 AnyTLS 填充随机 / 伪装站随机 / Hy2 gecko 默认 ----
# AnyTLS padding：生成合法、不同安装不同、ensure 稳定、存量补生成
V285_PAD_OK=1; V285_PADS=""
for _ in $(seq 1 20); do
    V285_P="$(random_anytls_padding)"
    anytls_padding_valid "${V285_P}" || V285_PAD_OK=0
    V285_PADS="${V285_PADS}
${V285_P}"
done
V285_PAD_UNIQ="$(printf '%s\n' "${V285_PADS}" | sort -u | grep -c .)"
if [ "${V285_PAD_OK}" = "1" ] && [ "${V285_PAD_UNIQ}" -ge 15 ]; then
    ok "v2.8.5 AnyTLS填充方案随机生成且语法合法（20次${V285_PAD_UNIQ}种）"
else bad "v2.8.5 padding生成: ok=${V285_PAD_OK} uniq=${V285_PAD_UNIQ}"; fi
if anytls_padding_valid "stop=8;0=30-30" || anytls_padding_valid "bogus" \
    || anytls_padding_valid "stop=2;0=500-100;1=1-2"; then
    bad "v2.8.5 padding校验应拒绝残缺/非法方案"
else ok "v2.8.5 padding校验拒绝残缺/非法方案"; fi
CFG_FEATURES="anytls,hy2,camo"
CFG_CAMO_DOMAIN="www.example.com"; CFG_CAMO_ZONE="example.com"; CFG_ZONE="example.com"
CFG_SEPARATE_CAMO_ZONE=0; CFG_PORT=443; CFG_ANYTLS_PORT=8443
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""; CFG_NODE_NAME_PREFIX="hk1"
CFG_ANYTLS_PADDING=""
ensure_anytls_padding
V285_PAD1="${CFG_ANYTLS_PADDING}"
ensure_anytls_padding
gen_credentials direct all
write_singbox_config "${TMP}/v285-config.json"
V285_PAD_CFG_OK=0
python3 - "${TMP}/v285-config.json" "${V285_PAD1}" <<'PYEOF' && V285_PAD_CFG_OK=1
import json, sys
cfg=json.load(open(sys.argv[1]))
inb={i["tag"]:i for i in cfg["inbounds"]}
assert inb["anytls-in"]["padding_scheme"]==sys.argv[2].split(";"), inb["anytls-in"]
PYEOF
if [ -n "${V285_PAD1}" ] && [ "${CFG_ANYTLS_PADDING}" = "${V285_PAD1}" ] \
    && [ "${V285_PAD_CFG_OK}" = "1" ]; then
    ok "v2.8.5 存量无填充记录补生成一次并稳定写入配置"
else bad "v2.8.5 padding存量补生成/配置"; fi
# 链接不变（padding 纯服务端）
gen_credentials direct all
CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="gecko"; CFG_HY2_OBFS_PASSWORD="v285-obfs-pw"
CFG_HY2_GECKO_MIN=""; CFG_HY2_GECKO_MAX=""
ensure_hy2_obfs
V285_INFO="$(print_client_info all)"
if grep -q 'anytls://' <<< "${V285_INFO}" \
    && ! grep -qi 'padding' <<< "${V285_INFO}"; then
    ok "v2.8.5 AnyTLS链接/YAML不含padding（客户端零改动）"
else bad "v2.8.5 AnyTLS链接含padding"; fi
# gecko 包大小随机/稳定/链接/YAML/配置同步
V285_GMIN="${CFG_HY2_GECKO_MIN}"; V285_GMAX="${CFG_HY2_GECKO_MAX}"
ensure_hy2_obfs
write_singbox_config "${TMP}/v285-config2.json"
V285_GECKO_CFG_OK=0
python3 - "${TMP}/v285-config2.json" "${V285_GMIN}" "${V285_GMAX}" <<'PYEOF' && V285_GECKO_CFG_OK=1
import json, sys
cfg=json.load(open(sys.argv[1]))
inb={i["tag"]:i for i in cfg["inbounds"]}
obfs=inb["hysteria2-in"]["obfs"]
assert obfs["type"]=="gecko" and obfs["min_packet_size"]==int(sys.argv[2]) \
    and obfs["max_packet_size"]==int(sys.argv[3]), obfs
PYEOF
if [ -n "${V285_GMIN}" ] && [ "${CFG_HY2_GECKO_MIN}" = "${V285_GMIN}" ] \
    && [ "${V285_GMIN}" -ge 128 ] && [ "${V285_GMIN}" -lt "${V285_GMAX}" ] \
    && [ "${V285_GMAX}" -le 1452 ] && [ "${V285_GECKO_CFG_OK}" = "1" ] \
    && grep -q "obfs=gecko&obfs-password=v285-obfs-pw&minPacketSize=${V285_GMIN}&maxPacketSize=${V285_GMAX}" <<< "${V285_INFO}" \
    && grep -q 'obfs: gecko' <<< "${V285_INFO}" \
    && grep -q "obfs-min-packet-size: ${V285_GMIN}" <<< "${V285_INFO}" \
    && grep -q "obfs-max-packet-size: ${V285_GMAX}" <<< "${V285_INFO}"; then
    ok "v2.8.5 gecko包大小随机稳定且配置/链接/YAML同步"
else bad "v2.8.5 gecko输出: min=${V285_GMIN} max=${V285_GMAX}"; fi
# salamander 可选：链接/YAML 回到旧格式
CFG_HY2_OBFS_TYPE="salamander"
V285_INFO_SAL="$(print_client_info all)"
if grep -q 'obfs=salamander&obfs-password=v285-obfs-pw#' <<< "${V285_INFO_SAL}" \
    && grep -q 'obfs: salamander' <<< "${V285_INFO_SAL}" \
    && ! grep -q 'minPacketSize' <<< "${V285_INFO_SAL}"; then
    ok "v2.8.5 salamander可选且链接/YAML旧格式"
else bad "v2.8.5 salamander输出"; fi
# 存量无类型记录保持 salamander 不迁移；状态往返
CFG_HY2_OBFS_TYPE=""; CFG_HY2_GECKO_MIN=""; CFG_HY2_GECKO_MAX=""
ensure_hy2_obfs
[ "${CFG_HY2_OBFS_TYPE}" = "salamander" ] \
    && ok "v2.8.5 存量无混淆类型记录保持salamander不迁移" \
    || bad "v2.8.5 存量迁移: type=${CFG_HY2_OBFS_TYPE}"
CFG_HY2_OBFS_TYPE="gecko"; CFG_HY2_GECKO_MIN="${V285_GMIN}"; CFG_HY2_GECKO_MAX="${V285_GMAX}"
CFG_CAMO_PAGE_SEED="0123456789ab"
write_env_file
CFG_HY2_OBFS_TYPE=""; CFG_HY2_GECKO_MIN=""; CFG_HY2_GECKO_MAX=""
CFG_ANYTLS_PADDING=""; CFG_CAMO_PAGE_SEED=""
read_env_file
if [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ] \
    && [ "${CFG_HY2_GECKO_MIN}" = "${V285_GMIN}" ] \
    && [ "${CFG_HY2_GECKO_MAX}" = "${V285_GMAX}" ] \
    && [ "${CFG_ANYTLS_PADDING}" = "${V285_PAD1}" ] \
    && [ "${CFG_CAMO_PAGE_SEED}" = "0123456789ab" ]; then
    ok "v2.8.5 填充/gecko/伪装种子状态往返"
else bad "v2.8.5 状态往返: type=${CFG_HY2_OBFS_TYPE} pad=${CFG_ANYTLS_PADDING} seed=${CFG_CAMO_PAGE_SEED}"; fi
# 非交互 HY2_OBFS_TYPE=salamander 与非法值
printf 'CLOUDFLARE_TOKEN=test-token-123\nZONE_NAME=example.com\nCAMO_PREFIX=www\nFEATURES=hy2\nHY2_OBFS_TYPE=salamander\n' > "${TMP}/v285-sal.env"
( SINGBOX_ENV_FILE="${TMP}/v285-sal.env" load_input \
    && [ "${CFG_HY2_OBFS_TYPE}" = "salamander" ] ) \
    && ok "v2.8.5 HY2_OBFS_TYPE=salamander可选" || bad "v2.8.5 HY2_OBFS_TYPE=salamander"
printf 'CLOUDFLARE_TOKEN=test-token-123\nZONE_NAME=example.com\nCAMO_PREFIX=www\nFEATURES=hy2\nHY2_OBFS_TYPE=bogus\n' > "${TMP}/v285-bogus.env"
if (SINGBOX_ENV_FILE="${TMP}/v285-bogus.env" load_input) >/dev/null 2>&1; then
    bad "v2.8.5 HY2_OBFS_TYPE非法应拒绝"
else ok "v2.8.5 HY2_OBFS_TYPE非法拒绝"; fi
# 切换混淆：提示重新导入，类型真切换（stub 事务）
CFG_FEATURES="anytls,hy2,camo"; CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="salamander"
V285_SWITCH_OUT="$(
    require_installed() { :; }
    begin_change() { :; }
    install_traps() { :; }
    finish_change() { :; }
    print_client_info() { :; }
    ASSUME_YES=1 cmd_set_hy2_obfs gecko 2>&1
    printf 'TYPE=%s MIN=%s MAX=%s\n' "${CFG_HY2_OBFS_TYPE}" "${CFG_HY2_GECKO_MIN}" "${CFG_HY2_GECKO_MAX}"
)"
if grep -q 'TYPE=gecko' <<< "${V285_SWITCH_OUT}" \
    && grep -q '重新导入' <<< "${V285_SWITCH_OUT}"; then
    ok "v2.8.5 切换gecko提示重新导入"
else bad "v2.8.5 切换gecko: ${V285_SWITCH_OUT}"; fi
grep -q '老客户端可能丢节点' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'sing-box 1.14+ / mihomo 1.19.34+ / hysteria 2.9.2+' "${SCRIPT_DIR}/install.sh" \
    && ok "v2.8.5 选择/切换界面含gecko兼容说明" || bad "v2.8.5 兼容说明缺失"
# 第三方 gecko 链接解析（出站兼容）
parse_outbound_link "hysteria2://pw@203.0.113.8:443?sni=e.com&obfs=gecko&obfs-password=ob&minPacketSize=512&maxPacketSize=1200#HY2" "${TMP}/link-hy2-gecko.json" \
    && [ "$(jq -r '.obfs.type + " " + (.obfs.min_packet_size|tostring) + " " + (.obfs.max_packet_size|tostring)' "${TMP}/link-hy2-gecko.json")" = "gecko 512 1200" ] \
    && ok "v2.8.5 第三方gecko链接可解析为出站" || bad "v2.8.5 gecko链接解析"
if parse_outbound_link "hysteria2://pw@203.0.113.8:443?sni=e.com&obfs=gecko&obfs-password=ob&minPacketSize=1300&maxPacketSize=1200#HY2" "${TMP}/link-hy2-bad.json" 2>/dev/null; then
    bad "v2.8.5 gecko包大小min>max应拒绝"
else ok "v2.8.5 gecko包大小范围校验"; fi
# 伪装站：不同种子页面不同（标题/接口/class），同种子一致，存量补种子
CFG_CAMO_COMPANY="Harborlight Systems"; CFG_CAMO_THEME="blue"
CFG_CAMO_PAGE_SEED="0123456789ab"; write_camo_site "${TMP}/v285-camo-a"
CFG_CAMO_PAGE_SEED="fedcba987654"; write_camo_site "${TMP}/v285-camo-b"
write_camo_site "${TMP}/v285-camo-b2"
V285_TITLE_A="$(sed -n 's/.*<title>\([^<]*\)<\/title>.*/\1/p' "${TMP}/v285-camo-a/index.html")"
V285_TITLE_B="$(sed -n 's/.*<title>\([^<]*\)<\/title>.*/\1/p' "${TMP}/v285-camo-b/index.html")"
V285_ACT_A="$(sed -n 's/.*action="\([^"]*\)".*/\1/p' "${TMP}/v285-camo-a/index.html")"
V285_ACT_B="$(sed -n 's/.*action="\([^"]*\)".*/\1/p' "${TMP}/v285-camo-b/index.html")"
if [ "${V285_TITLE_A}" != "${V285_TITLE_B}" ] && [ "${V285_ACT_A}" != "${V285_ACT_B}" ] \
    && ! diff -q "${TMP}/v285-camo-a/assets/style.css" "${TMP}/v285-camo-b/assets/style.css" >/dev/null \
    && diff -r "${TMP}/v285-camo-b" "${TMP}/v285-camo-b2" >/dev/null; then
    ok "v2.8.5 伪装站不同安装标题/接口/配色不同同机重生成一致"
else bad "v2.8.5 伪装随机: title ${V285_TITLE_A} vs ${V285_TITLE_B}; action ${V285_ACT_A} vs ${V285_ACT_B}"; fi
CFG_CAMO_PAGE_SEED=""
ensure_camo_identity
V285_SEED1="${CFG_CAMO_PAGE_SEED}"
ensure_camo_identity
if grep -qE '^[0-9a-f]{12}$' <<< "${V285_SEED1}" \
    && [ "${CFG_CAMO_PAGE_SEED}" = "${V285_SEED1}" ]; then
    ok "v2.8.5 存量无伪装种子补生成一次并稳定"
else bad "v2.8.5 伪装种子补生成: ${V285_SEED1}"; fi
if grep -rq 'singbox-lite\|sing-box' "${TMP}/v285-camo-a" ; then
    bad "v2.8.5 伪装站不应留脚本指纹"
else ok "v2.8.5 伪装站无脚本指纹字符串"; fi
# README 同步断言
if grep -q '混淆默认 gecko' "${SCRIPT_DIR}/README.md" \
    && grep -q '可换 salamander 或关闭' "${SCRIPT_DIR}/README.md" \
    && grep -q '混淆默认 gecko' "${SCRIPT_DIR}/README.md" \
    && grep -q 'v2rayNG 旧版（如 2.3.15）可能握手失败' "${SCRIPT_DIR}/README.md" \
    && grep -q 'padding 每台随机' "${SCRIPT_DIR}/README.md" \
    && grep -q 'SNI/证书用伪装域名' "${SCRIPT_DIR}/README.md" \
    && grep -q '每台随机生成并沿用' "${SCRIPT_DIR}/README.md" \
    && grep -q '不能「偷自己」' "${SCRIPT_DIR}/README.md" \
    && grep -q '黄云' "${SCRIPT_DIR}/README.md" \
    && grep -q 'CT 日志可见' "${SCRIPT_DIR}/README.md" \
    && grep -q '当 ProxyIP 偷流量' "${SCRIPT_DIR}/README.md" \
    && grep -q '目标用第三方大站' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.5 README三项功能与Reality不能偷自己说明"
else bad "v2.8.5 README同步"; fi

# ---- v2.8.6 AnyTLS 默认随机高位端口 ----
v286_in_range() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 20000 ] && [ "$1" -le 59999 ]
}
# 随机选端口：避开主端口/CDN回源/SS2022 与已占用端口
printf '0' > "${TMP}/v286-seq"
V286_PICK="$(
    CFG_FEATURES="anytls,cdn,ss2022,camo"; CFG_PORT=23456
    CFG_CDN_ORIGIN_PORT=23457; CFG_SS_PORT=23458; CFG_ANYTLS_PORT=""
    random_range() {
        local n
        n="$(cat "${TMP}/v286-seq")"; n=$((n + 1))
        printf '%s' "${n}" > "${TMP}/v286-seq"
        case "${n}" in
            1) printf '23456' ;; 2) printf '23457' ;;
            3) printf '23458' ;; 4) printf '23459' ;;
            *) printf '23460' ;;
        esac
    }
    port_in_use() { [ "$1" = "23459" ]; }
    resolve_anytls_port_spec ""
)"
if [ "${V286_PICK}" = "23460" ] && [ "$(cat "${TMP}/v286-seq")" = "5" ]; then
    ok "v2.8.6 AnyTLS随机端口避开脚本已用与占用端口"
else bad "v2.8.6 随机避冲突: pick=${V286_PICK} seq=$(cat "${TMP}/v286-seq")"; fi
V286_OK=1; V286_PORTS=""
CFG_FEATURES="anytls,camo"; CFG_PORT=443; CFG_ANYTLS_PORT=""
CFG_CDN_ORIGIN_PORT=""; CFG_SS_PORT=""
for _ in $(seq 1 30); do
    V286_P="$(resolve_anytls_port_spec "")"
    v286_in_range "${V286_P}" || V286_OK=0
    V286_PORTS="${V286_PORTS} ${V286_P}"
done
V286_UNIQ="$(printf '%s\n' "${V286_PORTS}" | tr ' ' '\n' | sort -u | grep -c .)"
if [ "${V286_OK}" = "1" ] && [ "${V286_UNIQ}" -ge 25 ]; then
    ok "v2.8.6 AnyTLS随机端口在20000-59999且随机分布（30次${V286_UNIQ}种）"
else bad "v2.8.6 随机范围: ok=${V286_OK} uniq=${V286_UNIQ}"; fi
if [ "$(resolve_anytls_port_spec 8443)" = "8443" ] \
    && ! resolve_anytls_port_spec abc >/dev/null 2>&1 \
    && ! resolve_anytls_port_spec 10444 >/dev/null 2>&1; then
    ok "v2.8.6 AnyTLS自定8443可用且非法/内部端口拒绝"
else bad "v2.8.6 AnyTLS自定端口校验"; fi
# 非交互 load_input：未给/random 默认随机且避开已知脚本端口；自定生效
cat > "${TMP}/v286-default.env" <<'EOF'
CLOUDFLARE_TOKEN=dummy-token
ZONE_NAME=example.com
CAMO_PREFIX=www
CDN_PREFIX=cdn
FEATURES=anytls,cdn,ss2022,camo
SINGBOX_PORT=23458
CDN_ORIGIN_PORT=23456
SS_PORT=23457
EOF
V286_LOAD="$(CLI_ANYTLS_PORT=""; WITH_FEATURES=""; \
    SINGBOX_ENV_FILE="${TMP}/v286-default.env" load_input >/dev/null 2>&1; \
    printf '%s' "${CFG_ANYTLS_PORT}")"
sed 's/^SS_PORT=.*/SS_PORT=23457\nANYTLS_PORT=random/' \
    "${TMP}/v286-default.env" > "${TMP}/v286-random.env"
V286_LOAD_RANDOM="$(CLI_ANYTLS_PORT=""; WITH_FEATURES=""; \
    SINGBOX_ENV_FILE="${TMP}/v286-random.env" load_input >/dev/null 2>&1; \
    printf '%s' "${CFG_ANYTLS_PORT}")"
V286_LOAD_CUSTOM="$(CLI_ANYTLS_PORT=8443; WITH_FEATURES=""; \
    SINGBOX_ENV_FILE="${TMP}/v286-default.env" load_input >/dev/null 2>&1; \
    printf '%s' "${CFG_ANYTLS_PORT}")"
if v286_in_range "${V286_LOAD}" && [ "${V286_LOAD}" != "23456" ] \
    && [ "${V286_LOAD}" != "23457" ] && [ "${V286_LOAD}" != "23458" ] \
    && v286_in_range "${V286_LOAD_RANDOM}" \
    && [ "${V286_LOAD_CUSTOM}" = "8443" ]; then
    ok "v2.8.6 非交互AnyTLS未给/random随机高位且自定8443生效"
else bad "v2.8.6 load_input端口: default=${V286_LOAD} random=${V286_LOAD_RANDOM} custom=${V286_LOAD_CUSTOM}"; fi
# 非交互预校验：未给/random 通过，非法值列入问题
V286_PRE_OK=1
for V286_ENV in v286-default.env v286-random.env; do
    (CLI_OUTBOUND_SPECS=(); WITH_FEATURES=""; CLI_ANYTLS_PORT=""; \
        SINGBOX_ENV_FILE="${TMP}/${V286_ENV}"; \
        install_prevalidate_noninteractive >/dev/null 2>&1) || V286_PRE_OK=0
done
printf 'CLOUDFLARE_TOKEN=dummy-token\nZONE_NAME=example.com\nFEATURES=anytls,camo\nANYTLS_PORT=abc\n' \
    > "${TMP}/v286-bad.env"
V286_PRE_BAD="$(CLI_OUTBOUND_SPECS=(); WITH_FEATURES=""; CLI_ANYTLS_PORT=""; \
    SINGBOX_ENV_FILE="${TMP}/v286-bad.env"; \
    install_prevalidate_noninteractive 2>&1)"
if [ "${V286_PRE_OK}" = "1" ] \
    && grep -q 'AnyTLS端口不合法' <<< "${V286_PRE_BAD}"; then
    ok "v2.8.6 非交互预校验AnyTLS随机默认与非法值"
else bad "v2.8.6 预校验: ok=${V286_PRE_OK} bad=${V286_PRE_BAD}"; fi
# 交互安装端口：回车用随机候选、自定、random 重抽
V286_COLLECT_ENTER="$(printf '\n\n' | (
    CFG_FEATURES="anytls,camo"; CFG_PORT=23458; CFG_ANYTLS_PORT=""
    CFG_CDN_ORIGIN_PORT=""; CFG_SS_PORT=""; CLI_CDN_ORIGIN_PORT=""
    collect_install_ports >/dev/null 2>&1
    printf 'FINAL=%s\n' "${CFG_ANYTLS_PORT}"
))"
V286_COLLECT_ENTER_PORT="$(printf '%s' "${V286_COLLECT_ENTER}" | sed -n 's/^FINAL=//p')"
V286_COLLECT_CUSTOM="$(printf '\n18443\n' | (
    CFG_FEATURES="anytls,camo"; CFG_PORT=23458; CFG_ANYTLS_PORT=""
    CFG_CDN_ORIGIN_PORT=""; CFG_SS_PORT=""; CLI_CDN_ORIGIN_PORT=""
    collect_install_ports >/dev/null 2>&1
    printf 'FINAL=%s\n' "${CFG_ANYTLS_PORT}"
) | sed -n 's/^FINAL=//p')"
V286_COLLECT_RANDOM="$(printf '\nrandom\n' | (
    CFG_FEATURES="anytls,camo"; CFG_PORT=23458; CFG_ANYTLS_PORT=""
    CFG_CDN_ORIGIN_PORT=""; CFG_SS_PORT=""; CLI_CDN_ORIGIN_PORT=""
    collect_install_ports >/dev/null 2>&1
    printf 'FINAL=%s\n' "${CFG_ANYTLS_PORT}"
) | sed -n 's/^FINAL=//p')"
if v286_in_range "${V286_COLLECT_ENTER_PORT}" \
    && [ "${V286_COLLECT_CUSTOM}" = "18443" ] \
    && v286_in_range "${V286_COLLECT_RANDOM}"; then
    ok "v2.8.6 交互安装AnyTLS回车随机候选/自定/random重抽"
else bad "v2.8.6 交互端口: enter=${V286_COLLECT_ENTER_PORT} custom=${V286_COLLECT_CUSTOM} random=${V286_COLLECT_RANDOM}"; fi
# 新加 AnyTLS：残留旧端口不沿用；删除后端口清空；自定生效
CFG_FEATURES="ss2022,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_ZONE_ID="zone123"; CFG_CAMO_ZONE_ID="zone123"; CFG_TOKEN="dummy-token"
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.example.com"; CFG_SEPARATE_CAMO_ZONE=0
CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=""
CFG_PORT=443; CFG_ANYTLS_PORT=8443; CFG_SS_PORT=34567
CFG_SS_SERVER_PSK="cDJwc2VydmVycHNr"; CFG_SS_ALLOW_IP=""
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""; CFG_NODE_NAME_PREFIX="hk1"
CFG_PUBLIC_IPV4_SOURCE="manual"; CFG_PUBLIC_IPV6_SOURCE="manual"
CFG_WARP_ENABLED=0; CFG_FIREWALL_AUTO=0
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com
make_test_cert "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" 365 www.example.com
gen_credentials direct all
write_env_file
: > "${TMP}/v286-empty.env"
if (ensure_apt_deps() { :; }; ensure_acme() { :; }; issue_certs() { :; }; \
        ensure_cf_for_feature() { :; }; cf_check_dns_conflicts() { :; }; \
        cf_zone_id_for() { printf 'zone123'; }; \
        cf_upsert_domain_ips() { :; }; cf_ensure_ssl_strict_for_proxied() { :; }; \
        ASSUME_YES=1 CLI_BIND_SET=1 CLI_BIND_FEATURES=none CLI_ANYTLS_PORT="" \
        SINGBOX_ENV_FILE="${TMP}/v286-empty.env" cmd_enable anytls) \
        >"${TMP}/v286-enable.log" 2>&1; then
    read_env_file
    V286_ENABLED_PORT="${CFG_ANYTLS_PORT}"
    V286_CFG_PORT="$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .listen_port' "${CONFIG_PATH}")"
    if feature_enabled anytls && v286_in_range "${V286_ENABLED_PORT}" \
        && [ "${V286_CFG_PORT}" = "${V286_ENABLED_PORT}" ] \
        && grep -q "AnyTLS 端口随机生成: ${V286_ENABLED_PORT}/TCP" "${TMP}/v286-enable.log" \
        && grep -q "云安全组需放行 TCP ${V286_ENABLED_PORT}" "${TMP}/v286-enable.log"; then
        ok "v2.8.6 新加AnyTLS默认随机高位不沿用残留8443"
    else bad "v2.8.6 新加AnyTLS: port=${V286_ENABLED_PORT} cfg=${V286_CFG_PORT} log=$(cat "${TMP}/v286-enable.log")"; fi
else bad "v2.8.6 cmd_enable anytls应成功: $(cat "${TMP}/v286-enable.log")"; fi
if (ensure_acme() { :; }; issue_certs() { :; }; \
        ensure_cf_for_feature() { :; }; cf_check_dns_conflicts() { :; }; \
        ASSUME_YES=1 cmd_disable anytls) >"${TMP}/v286-disable.log" 2>&1; then
    read_env_file
    if ! feature_enabled anytls && [ -z "${CFG_ANYTLS_PORT}" ]; then
        ok "v2.8.6 删除AnyTLS清空端口供下次随机"
    else bad "v2.8.6 删除AnyTLS: feat=${CFG_FEATURES} port=${CFG_ANYTLS_PORT}"; fi
else bad "v2.8.6 cmd_disable anytls应成功: $(cat "${TMP}/v286-disable.log")"; fi
# 交互新加 AnyTLS（pty）：回车即随机候选，确认含安全组提示
cat > "${TMP}/v286-enable-pty.sh" <<EOF
#!/usr/bin/env bash
source "${SCRIPT_DIR}/install.sh"
require_installed() { read_env_file; }
ensure_apt_deps() { :; }
ensure_acme() { :; }
issue_certs() { :; }
ensure_cf_for_feature() { :; }
cf_check_dns_conflicts() { :; }
cf_zone_id_for() { printf 'zone123'; }
cf_upsert_domain_ips() { :; }
cf_ensure_ssl_strict_for_proxied() { :; }
begin_change() { :; }
install_traps() { :; }
finish_change() { write_env_file; }
print_client_info() { :; }
firewall_reminder() { :; }
ASSUME_YES=0 CLI_BIND_SET=1 CLI_BIND_FEATURES=none CLI_ANYTLS_PORT="" \\
    SINGBOX_ENV_FILE="${TMP}/v286-empty.env" cmd_enable anytls
EOF
chmod +x "${TMP}/v286-enable-pty.sh"
V286_PTY_OUT="$(printf '\ny\n' | script -qec "bash ${TMP}/v286-enable-pty.sh" /dev/null 2>&1)"
read_env_file
if feature_enabled anytls && v286_in_range "${CFG_ANYTLS_PORT}" \
    && grep -q 'AnyTLS 独立端口（默认随机高位，可自定）' <<< "${V286_PTY_OUT}" \
    && grep -q "云安全组需放行 TCP ${CFG_ANYTLS_PORT}" <<< "${V286_PTY_OUT}"; then
    ok "v2.8.6 交互新加AnyTLS回车随机候选且提示安全组"
else bad "v2.8.6 交互新加AnyTLS: port=${CFG_ANYTLS_PORT} out=${V286_PTY_OUT}"; fi
(ensure_acme() { :; }; issue_certs() { :; }; \
    ensure_cf_for_feature() { :; }; cf_check_dns_conflicts() { :; }; \
    ASSUME_YES=1 cmd_disable anytls) >/dev/null 2>&1
read_env_file
if (ensure_apt_deps() { :; }; ensure_acme() { :; }; issue_certs() { :; }; \
        ensure_cf_for_feature() { :; }; cf_check_dns_conflicts() { :; }; \
        cf_zone_id_for() { printf 'zone123'; }; \
        cf_upsert_domain_ips() { :; }; cf_ensure_ssl_strict_for_proxied() { :; }; \
        ASSUME_YES=1 CLI_BIND_SET=1 CLI_BIND_FEATURES=none CLI_ANYTLS_PORT=18443 \
        SINGBOX_ENV_FILE="${TMP}/v286-empty.env" cmd_enable anytls) \
        >"${TMP}/v286-enable-custom.log" 2>&1; then
    read_env_file
    [ "${CFG_ANYTLS_PORT}" = "18443" ] \
        && ok "v2.8.6 新加AnyTLS自定端口生效" \
        || bad "v2.8.6 新加AnyTLS自定端口: ${CFG_ANYTLS_PORT}"
else bad "v2.8.6 cmd_enable anytls自定应成功: $(cat "${TMP}/v286-enable-custom.log")"; fi
# 改端口 CLI：自定/random 均提示重新导入与安全组
V286_SET_OUT="$(ASSUME_YES=1 cmd_set_anytls_port 18444 2>&1)"
read_env_file
if [ "${CFG_ANYTLS_PORT}" = "18444" ] \
    && grep -q '节点链接变化，客户端须重新导入；云安全组需放行新端口 TCP' "${SCRIPT_DIR}/install.sh" \
    && grep -q '节点链接已变化，请重新导入 AnyTLS 节点' <<< "${V286_SET_OUT}" \
    && grep -q '云安全组已放行 TCP 18444' <<< "${V286_SET_OUT}"; then
    ok "v2.8.6 CLI改AnyTLS端口提示重新导入与安全组"
else bad "v2.8.6 CLI改端口: port=${CFG_ANYTLS_PORT} out=${V286_SET_OUT}"; fi
V286_SET_RANDOM_OUT="$(ASSUME_YES=1 cmd_set_anytls_port random 2>&1)"
read_env_file
if v286_in_range "${CFG_ANYTLS_PORT}" && [ "${CFG_ANYTLS_PORT}" != "18444" ] \
    && grep -q "云安全组已放行 TCP ${CFG_ANYTLS_PORT}" <<< "${V286_SET_RANDOM_OUT}"; then
    ok "v2.8.6 CLI改AnyTLS端口支持random随机高位"
else bad "v2.8.6 CLI改random: port=${CFG_ANYTLS_PORT} out=${V286_SET_RANDOM_OUT}"; fi
# 修改菜单改端口：编号进入，回车随机；自定输入生效
V286_MENU_OUT="$(printf '3\n2\n\n0\n' | ASSUME_YES=1 menu_modify 2>&1)"
read_env_file
if v286_in_range "${CFG_ANYTLS_PORT}" \
    && grep -q '新 AnyTLS 端口（回车随机高位，可自定，0 返回）' <<< "${V286_MENU_OUT}" \
    && grep -q '节点链接已变化，请重新导入 AnyTLS 节点' <<< "${V286_MENU_OUT}" \
    && grep -q "云安全组已放行 TCP ${CFG_ANYTLS_PORT}" <<< "${V286_MENU_OUT}"; then
    ok "v2.8.6 修改菜单改AnyTLS端口回车随机并提示"
else bad "v2.8.6 菜单改端口随机: port=${CFG_ANYTLS_PORT} out=${V286_MENU_OUT}"; fi
V286_MENU_CUSTOM_OUT="$(printf '3\n2\n18445\n0\n' | ASSUME_YES=1 menu_modify 2>&1)"
read_env_file
if [ "${CFG_ANYTLS_PORT}" = "18445" ] \
    && grep -q '请重新导入 AnyTLS 节点' <<< "${V286_MENU_CUSTOM_OUT}"; then
    ok "v2.8.6 修改菜单改AnyTLS端口自定生效"
else bad "v2.8.6 菜单改端口自定: port=${CFG_ANYTLS_PORT} out=${V286_MENU_CUSTOM_OUT}"; fi
# 存量端口：状态往返与 repair 后保持 8443 不迁移
CFG_ANYTLS_PORT=8443; write_env_file
CFG_ANYTLS_PORT=""; read_env_file
V286_STOCK_BEFORE="${CFG_ANYTLS_PORT}"
V286_REPAIR_OUT="$(
    require_root() { :; }
    require_systemd() { :; }
    id() { return 0; }
    nginx_stream_module_line() { return 0; }
    download_singbox() { DOWNLOADED_VERSION="test"; }
    install_self_script() { :; }
    cert_group_needs_repair() { return 1; }
    ensure_acme() { :; }
    issue_certs() { :; }
    ensure_cf_for_feature() { :; }
    prepare_secrets() { ensure_anytls_padding; }
    finish_change() { write_env_file; write_singbox_config "${CONFIG_PATH}"; }
    print_client_info() { :; }
    ASSUME_YES=1 cmd_repair 2>&1
)"
read_env_file
V286_REPAIR_CFG_PORT="$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .listen_port' "${CONFIG_PATH}")"
if [ "${V286_STOCK_BEFORE}" = "8443" ] && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && [ "${V286_REPAIR_CFG_PORT}" = "8443" ] \
    && grep -q '修复完成' <<< "${V286_REPAIR_OUT}"; then
    ok "v2.8.6 存量AnyTLS端口状态往返/repair后不变"
else bad "v2.8.6 存量repair: before=${V286_STOCK_BEFORE} after=${CFG_ANYTLS_PORT} cfg=${V286_REPAIR_CFG_PORT} out=${V286_REPAIR_OUT}"; fi
# 汇总/状态/防火墙提醒/节点链接显示实际端口
CFG_ANYTLS_PORT=23456
gen_credentials direct anytls
V286_SUMMARY="$(print_install_summary 2>&1)"
V286_STATUS="$(status_summary 2>&1)"
V286_FW="$(firewall_reminder 2>&1)"
V286_INFO="$(print_client_info links 2>&1)"
if grep -q 'AnyTLS: TCP 23456' <<< "${V286_SUMMARY}" \
    && grep -q '云安全组需放行 TCP 23456' <<< "${V286_SUMMARY}" \
    && grep -q 'AnyTLS 端口: 23456' <<< "${V286_STATUS}" \
    && grep -q '23456/TCP' <<< "${V286_FW}" \
    && grep -q '@203.0.113.10:23456/' <<< "${V286_INFO}"; then
    ok "v2.8.6 汇总/状态/安全组提醒/节点链接显示AnyTLS实际端口"
else bad "v2.8.6 实际端口显示: summary=${V286_SUMMARY} status=${V286_STATUS} fw=${V286_FW} info=${V286_INFO}"; fi
# README：精简后保留必备内容，新增抗封锁设计；
# 正常说明默认随机/自定/存量不迁移/改端口重新导入，
# 不写默认随机高位的原因解释
if grep -q '当前版本 v2.8.24' "${SCRIPT_DIR}/README.md" \
    && grep -q 'AnyTLS 端口 TCP（默认随机 20000–59999）' "${SCRIPT_DIR}/README.md" \
    && grep -q '存量 AnyTLS 端口不迁移' "${SCRIPT_DIR}/README.md" \
    && grep -q '存量 AnyTLS 端口不迁移' "${SCRIPT_DIR}/README.md" \
    && grep -q '改 AnyTLS 端口或 Hy2 混淆后须重新导入' "${SCRIPT_DIR}/README.md" \
    && grep -q '云安全组放行新端口' "${SCRIPT_DIR}/README.md" \
    && ! grep -qi 'muse' "${SCRIPT_DIR}/README.md" \
    && grep -q 'Zone → DNS → Edit' "${SCRIPT_DIR}/README.md" \
    && grep -q '区域 → DNS → 编辑' "${SCRIPT_DIR}/README.md" \
    && grep -q 'Account → Cloudflare Tunnel → Edit' "${SCRIPT_DIR}/README.md" \
    && grep -q '账户 → Cloudflare Tunnel → 编辑' "${SCRIPT_DIR}/README.md" \
    && grep -q 'DDNS：定时器每 5 分钟检查一次公网 IP' "${SCRIPT_DIR}/README.md" \
    && grep -q 'gecko 需客户端 sing-box 1.14+' "${SCRIPT_DIR}/README.md" \
    && grep -q 'mihomo 1.19.34+' "${SCRIPT_DIR}/README.md" \
    && grep -q 'v2rayNG 旧版（如 2.3.15）可能握手失败' "${SCRIPT_DIR}/README.md" \
    && grep -q '可换客户端或改 salamander' "${SCRIPT_DIR}/README.md" \
    && grep -q '不能「偷自己」' "${SCRIPT_DIR}/README.md" \
    && grep -q '官方入站无 fallback' "${SCRIPT_DIR}/README.md" \
    && grep -q 'nginx SNI 前置也挡不住带正确 SNI 的主动探测' "${SCRIPT_DIR}/README.md" \
    && grep -q '^## 为抗封锁所做的设计' "${SCRIPT_DIR}/README.md" \
    && grep -q 'Reality 为主力' "${SCRIPT_DIR}/README.md" \
    && grep -q 'Vision + chrome 指纹' "${SCRIPT_DIR}/README.md" \
    && grep -q '伪装站.*黄云 + 真证书' "${SCRIPT_DIR}/README.md" \
    && grep -q '每台随机生成并沿用' "${SCRIPT_DIR}/README.md" \
    && grep -q 'AnyTLS 为备用.*随机高位端口' "${SCRIPT_DIR}/README.md" \
    && grep -q 'padding 每台随机' "${SCRIPT_DIR}/README.md" \
    && grep -q 'Hysteria2.*UDP 443，默认 gecko 混淆' "${SCRIPT_DIR}/README.md" \
    && grep -q 'masquerade 指向伪装站' "${SCRIPT_DIR}/README.md" \
    && grep -q 'CDN / Tunnel 备用' "${SCRIPT_DIR}/README.md" \
    && grep -q '根路径等其余路径返回伪装站' "${SCRIPT_DIR}/README.md" \
    && grep -q '证书与 DDNS.*自动签发续期' "${SCRIPT_DIR}/README.md" \
    && ! grep -qE 'alt-https|测绘|必扫|被发现概率|索引.*证书|8443.*扫描|扫描.*8443' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.6 README精简保留必备/抗封锁设计且不写随机端口原因"
else bad "v2.8.6 README同步"; fi

# ---- v2.8.7 出站真连测试/裸格式 + 重置凭据 ----
# 裸格式三种解析（mock 探测选型）
V287_BARE1="$(
    outbound_probe_proxy_type() { printf 'socks'; }
    parse_outbound_link "203.0.113.20:1080:user1:pass1" "${TMP}/v287-bare1.json" \
        && jq -r '.type + " " + .server + " " + (.server_port|tostring) + " " + .username + " " + .password + " " + .version' "${TMP}/v287-bare1.json"
)"
[ "${V287_BARE1}" = "socks 203.0.113.20 1080 user1 pass1 5" ] \
    && ok "v2.8.7 裸格式 IP:端口:用户:密码解析" || bad "v2.8.7 裸格式1: ${V287_BARE1}"
V287_BARE2="$(
    outbound_probe_proxy_type() { printf 'http'; }
    parse_outbound_link "user2:pass2@203.0.113.21:8080" "${TMP}/v287-bare2.json" \
        && jq -r '.type + " " + .server + " " + (.server_port|tostring) + " " + .username + " " + .password' "${TMP}/v287-bare2.json"
)"
[ "${V287_BARE2}" = "http 203.0.113.21 8080 user2 pass2" ] \
    && ok "v2.8.7 裸格式 用户:密码@IP:端口解析" || bad "v2.8.7 裸格式2: ${V287_BARE2}"
V287_BARE3="$(
    outbound_probe_proxy_type() { printf 'socks'; }
    parse_outbound_link "203.0.113.22:1080" "${TMP}/v287-bare3.json" \
        && jq -r '.type + " " + .server + " " + (has("username")|tostring) + " " + (has("password")|tostring)' "${TMP}/v287-bare3.json"
)"
[ "${V287_BARE3}" = "socks 203.0.113.22 false false" ] \
    && ok "v2.8.7 裸格式 IP:端口无认证解析" || bad "v2.8.7 裸格式3: ${V287_BARE3}"
# 探测选型：mock curl_via_proxy_ip 只通 http / 只通 socks / 都不通
V287_PROBE_HTTP="$(
    curl_via_proxy_ip() { [ "$1" = "http" ] && printf '198.51.100.1' || return 1; }
    outbound_probe_proxy_type 203.0.113.20 8080 u p
)"
V287_PROBE_SOCKS="$(
    curl_via_proxy_ip() { [ "$1" = "socks" ] && printf '198.51.100.1' || return 1; }
    outbound_probe_proxy_type 203.0.113.20 1080 u p
)"
if [ "${V287_PROBE_HTTP}" = "http" ] && [ "${V287_PROBE_SOCKS}" = "socks" ] \
    && ! (curl_via_proxy_ip() { return 1; }; \
        outbound_probe_proxy_type 203.0.113.20 1080 u p) >/dev/null 2>&1; then
    ok "v2.8.7 无协议探测选型 socks/http/都不通报错"
else bad "v2.8.7 探测选型: http=${V287_PROBE_HTTP} socks=${V287_PROBE_SOCKS}"; fi
# 探测不出明确报错且不回显密码；端口/格式不合法报错
V287_BARE_FAIL="$(
    outbound_probe_proxy_type() { return 1; }
    parse_outbound_link "203.0.113.20:1080:user1:secretpw287" "${TMP}/v287-barex.json" 2>&1
)"
V287_BARE_FAIL_RC=$?
if [ "${V287_BARE_FAIL_RC}" -ne 0 ] \
    && grep -q '探测不出是 socks5 还是 http' <<< "${V287_BARE_FAIL}" \
    && ! grep -q 'secretpw287' <<< "${V287_BARE_FAIL}"; then
    ok "v2.8.7 裸格式探测不出报错不回显密码"
else bad "v2.8.7 裸格式探测失败: rc=${V287_BARE_FAIL_RC} ${V287_BARE_FAIL}"; fi
if (outbound_probe_proxy_type() { printf 'socks'; }; \
        parse_outbound_link "203.0.113.20:99999:u:secretpw287" "${TMP}/v287-barex.json") \
        >"${TMP}/v287-bare-port.log" 2>&1; then
    bad "v2.8.7 裸格式非法端口应报错"
elif grep -q '端口不合法' "${TMP}/v287-bare-port.log" \
    && ! grep -q 'secretpw287' "${TMP}/v287-bare-port.log"; then
    ok "v2.8.7 裸格式端口范围校验"
else bad "v2.8.7 裸格式端口: $(cat "${TMP}/v287-bare-port.log")"; fi
if (parse_outbound_link "203.0.113.20:1080:onlyuser" "${TMP}/v287-barex.json") \
        >/dev/null 2>&1; then
    bad "v2.8.7 裸格式缺密码段应报错"
else ok "v2.8.7 裸格式格式不合法报错"; fi
# 添加前真连测试：通过显示出口 IP/地区
printf '{"type":"socks","server":"203.0.113.30","server_port":1080,"version":"5"}' \
    > "${TMP}/v287-ob.json"
V287_PRE_PASS="$(
    SINGBOX_LITE_NO_OUTBOUND_TEST=0
    outbound_egress_ip() { printf '198.51.100.99'; }
    ip_region_lookup() { printf 'Japan'; }
    outbound_preadd_check "${TMP}/v287-ob.json" relay-v287 2>&1
    printf 'RC:%s' "$?"
)"
if grep -q '真连测试通过：出口 IP 198.51.100.99（Japan）' <<< "${V287_PRE_PASS}" \
    && grep -q 'RC:0' <<< "${V287_PRE_PASS}"; then
    ok "v2.8.7 加入前真连测试通过显示出口IP/地区"
else bad "v2.8.7 真连通过: ${V287_PRE_PASS}"; fi
# 不通非交互：只提示不阻止
V287_PRE_FAIL_NI="$(
    SINGBOX_LITE_NO_OUTBOUND_TEST=0
    ASSUME_YES=1
    outbound_egress_ip() { return 1; }
    outbound_preadd_check "${TMP}/v287-ob.json" relay-v287 2>&1
    printf 'RC:%s' "$?"
)"
if grep -q '真连测试不通' <<< "${V287_PRE_FAIL_NI}" \
    && grep -q '非交互模式照常添加' <<< "${V287_PRE_FAIL_NI}" \
    && grep -q 'RC:0' <<< "${V287_PRE_FAIL_NI}"; then
    ok "v2.8.7 真连不通非交互不阻止添加"
else bad "v2.8.7 真连不通非交互: ${V287_PRE_FAIL_NI}"; fi
# 不通交互：编号询问，回车默认取消 / 选 1 仍添加（pty）
cat > "${TMP}/v287-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
source "$1/install.sh"
set +e
export SINGBOX_LITE_NO_OUTBOUND_TEST=0
ASSUME_YES=0
outbound_egress_ip() { return 1; }
outbound_preadd_check "$2" relay-v287
printf 'RC:%s\n' "$?"
DRIVER
if command -v script >/dev/null 2>&1; then
    V287_PTY_CANCEL="$(printf '\n' | script -qec \
        "bash ${TMP}/v287-driver.sh ${SCRIPT_DIR} ${TMP}/v287-ob.json" /dev/null 2>&1)"
    V287_PTY_ADD="$(printf '1\n' | script -qec \
        "bash ${TMP}/v287-driver.sh ${SCRIPT_DIR} ${TMP}/v287-ob.json" /dev/null 2>&1)"
    if grep -q '1) 仍添加' <<< "${V287_PTY_CANCEL}" \
        && grep -q '2) 取消这条出站（默认）' <<< "${V287_PTY_CANCEL}" \
        && grep -q 'RC:1' <<< "${V287_PTY_CANCEL}" \
        && grep -q 'RC:0' <<< "${V287_PTY_ADD}"; then
        ok "v2.8.7 真连不通交互编号询问回车取消/选1仍添加"
    else bad "v2.8.7 真连交互: cancel=${V287_PTY_CANCEL} add=${V287_PTY_ADD}"; fi
else
    ok "v2.8.7 真连不通交互编号询问（无 script 命令，跳过）"
fi
# cmd_add_outbound 集成：真连不通非交互照常保存；通过显示出口
V287_ADD_FAIL_OUT="$(
    SINGBOX_LITE_NO_OUTBOUND_TEST=0
    outbound_egress_ip() { return 1; }
    ASSUME_YES=1 cmd_add_outbound relay-v287 "${TMP}/v287-ob.json" none 2>&1
)"
if [ -f "${OUTBOUNDS_DIR}/relay-v287.json" ] \
    && grep -q '非交互模式照常添加' <<< "${V287_ADD_FAIL_OUT}"; then
    ok "v2.8.7 add-outbound真连不通非交互照常保存"
else bad "v2.8.7 add-outbound不通: ${V287_ADD_FAIL_OUT}"; fi
cmd_remove_outbound relay-v287 >/dev/null 2>&1
V287_ADD_PASS_OUT="$(
    SINGBOX_LITE_NO_OUTBOUND_TEST=0
    outbound_egress_ip() { printf '198.51.100.77'; }
    ip_region_lookup() { printf ''; }
    ASSUME_YES=1 cmd_add_outbound relay-v287 "${TMP}/v287-ob.json" none 2>&1
)"
if [ -f "${OUTBOUNDS_DIR}/relay-v287.json" ] \
    && grep -q '出口 IP 198.51.100.77' <<< "${V287_ADD_PASS_OUT}"; then
    ok "v2.8.7 add-outbound真连通过显示出口IP"
else bad "v2.8.7 add-outbound通过: ${V287_ADD_PASS_OUT}"; fi
cmd_remove_outbound relay-v287 >/dev/null 2>&1
# 重置凭据 all：各协议凭据+填充变化，端口/域名/绑定不变
read_env_file
CFG_FEATURES="reality,anytls,hy2,cdn,ss2022,camo"
CFG_ANYTLS_PORT=23456
ensure_anytls_padding
write_env_file
gen_credentials direct all
V287_SNAP_PORT="${CFG_PORT}"; V287_SNAP_ANYTLS_PORT="${CFG_ANYTLS_PORT}"
V287_SNAP_CAMO="${CFG_CAMO_DOMAIN}"; V287_SNAP_BIND="$(outbound_bindings direct)"
V287_OLD_UUID="$(cred_field direct uuid)"
V287_OLD_ANYTLS="$(cred_field direct anytls_password)"
V287_OLD_HY2="$(cred_field direct hy2_password)"
V287_OLD_CDN="$(cred_field direct cdn_uuid)"
V287_OLD_SS="$(cred_field direct ss_user_psk)"
V287_OLD_PADDING="${CFG_ANYTLS_PADDING}"
V287_OLD_SID="${CFG_REALITY_SHORT_ID}"
ASSUME_YES=1 cmd_reset_credentials all >/dev/null 2>&1
read_env_file
if [ "$(cred_field direct uuid)" != "${V287_OLD_UUID}" ] \
    && [ "$(cred_field direct anytls_password)" != "${V287_OLD_ANYTLS}" ] \
    && [ "$(cred_field direct hy2_password)" != "${V287_OLD_HY2}" ] \
    && [ "$(cred_field direct cdn_uuid)" != "${V287_OLD_CDN}" ] \
    && [ "$(cred_field direct ss_user_psk)" != "${V287_OLD_SS}" ] \
    && [ -n "${CFG_ANYTLS_PADDING}" ] \
    && [ "${CFG_ANYTLS_PADDING}" != "${V287_OLD_PADDING}" ] \
    && [ "${CFG_PORT}" = "${V287_SNAP_PORT}" ] \
    && [ "${CFG_ANYTLS_PORT}" = "${V287_SNAP_ANYTLS_PORT}" ] \
    && [ "${CFG_CAMO_DOMAIN}" = "${V287_SNAP_CAMO}" ] \
    && [ "$(outbound_bindings direct)" = "${V287_SNAP_BIND}" ]; then
    ok "v2.8.7 重置all凭据与AnyTLS填充变化且端口/域名/绑定不变"
else bad "v2.8.7 重置all: padding=${CFG_ANYTLS_PADDING} old=${V287_OLD_PADDING} port=${CFG_PORT}/${CFG_ANYTLS_PORT} camo=${CFG_CAMO_DOMAIN} bind=$(outbound_bindings direct)"; fi
# 重置单个 anytls：填充随换，其它协议凭据不动
V287_OLD_ANYTLS2="$(cred_field direct anytls_password)"
V287_OLD_HY2_2="$(cred_field direct hy2_password)"
V287_OLD_PADDING2="${CFG_ANYTLS_PADDING}"
ASSUME_YES=1 cmd_reset_credentials anytls >/dev/null 2>&1
read_env_file
if [ "$(cred_field direct anytls_password)" != "${V287_OLD_ANYTLS2}" ] \
    && [ "${CFG_ANYTLS_PADDING}" != "${V287_OLD_PADDING2}" ] \
    && [ "$(cred_field direct hy2_password)" = "${V287_OLD_HY2_2}" ]; then
    ok "v2.8.7 重置anytls填充随换其它协议不动"
else bad "v2.8.7 重置anytls: padding=${CFG_ANYTLS_PADDING}"; fi
# 修改菜单重置只列已启用协议
CFG_FEATURES="anytls,camo"; write_env_file
V287_MENU_RESET="$(printf '8\n0\n0\n' | ASSUME_YES=1 menu_modify 2>&1)"
if grep -q '1) anytls' <<< "${V287_MENU_RESET}" \
    && grep -q '2) all（全部重置，默认）' <<< "${V287_MENU_RESET}" \
    && ! grep -q 'cdn-path' <<< "${V287_MENU_RESET}" \
    && ! grep -q '1) reality' <<< "${V287_MENU_RESET}"; then
    ok "v2.8.7 修改菜单重置凭据只列已启用协议编号选择"
else bad "v2.8.7 菜单重置列表: ${V287_MENU_RESET}"; fi
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file
# 回归（JP 真机 nginx -t 发现）：功能启用但域名为空时，map 行
# 不得写成单参数，否则 nginx emerg 整份配置不可用。
V287_SAVED_CDN_DOMAIN="${CFG_CDN_DOMAIN}"
V287_SAVED_CDN_ORIGIN="${CFG_CDN_ORIGIN_PORT}"
CFG_FEATURES="reality,anytls,hy2,cdn,ss2022,camo"; CFG_CDN_DOMAIN=""
CFG_CDN_ORIGIN_PORT=""
write_nginx_config "${TMP}/nginx-empty-cdn-domain.conf"
if ! grep -qE '^[[:space:]]+127\.0\.0\.1:[0-9]+;' "${TMP}/nginx-empty-cdn-domain.conf" \
    && ! grep -qE 'listen( \[::\])?:?;' "${TMP}/nginx-empty-cdn-domain.conf" \
    && grep -q 'map \$ssl_preread_server_name' "${TMP}/nginx-empty-cdn-domain.conf"; then
    ok "v2.8.7 nginx map空域名不写单参数行"
else bad "v2.8.7 nginx map空域名"; fi
CFG_CDN_DOMAIN="${V287_SAVED_CDN_DOMAIN}"
CFG_CDN_ORIGIN_PORT="${V287_SAVED_CDN_ORIGIN}"
CFG_FEATURES="reality,anytls,hy2,cdn,camo"; write_env_file
# README 同步两项新功能且保持精简/抗封锁节不动
if grep -q '当前版本 v2.8.24' "${SCRIPT_DIR}/README.md" \
    && grep -q '裸格式代理' "${SCRIPT_DIR}/README.md" \
    && grep -q 'IP:端口:用户:密码' "${SCRIPT_DIR}/README.md" \
    && grep -q '自动探测 socks5/http' "${SCRIPT_DIR}/README.md" \
    && grep -q '添加前真连测试并显示' "${SCRIPT_DIR}/README.md" \
    && grep -q '不通时询问仍添加/取消' "${SCRIPT_DIR}/README.md" \
    && grep -q '重置凭据选单个已启用协议或全部' "${SCRIPT_DIR}/README.md" \
    && grep -q 'AnyTLS 填充一并轮换' "${SCRIPT_DIR}/README.md" \
    && grep -q '旧链接重启后失效' "${SCRIPT_DIR}/README.md" \
    && grep -q '^## 为抗封锁所做的设计' "${SCRIPT_DIR}/README.md" \
    && ! grep -qE 'alt-https|测绘|必扫|被发现概率|索引.*证书|8443.*扫描|扫描.*8443' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.7 README同步裸格式/真连测试/重置凭据"
else bad "v2.8.7 README同步"; fi

# v2.8.8 更新完成提示 repair 说明（offer 函数内 + README）
if [ "$(grep -c '更新后如节点不能使用，先运行 singbox repair 一次，再重新导入节点' "${SCRIPT_DIR}/install.sh")" -ge 2 ] \
    && grep -q '节点不能使用' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.8 更新后repair说明"
else bad "v2.8.8 更新后repair说明"; fi

# v2.8.8 更新跨 repair 界线询问 + 主菜单修复入口
# 界线判断：跨界线/已在界线/已过界线/界线为空/三段版本号大小
if update_crosses_repair_since 2.8.6 2.8.8 2.8.7 \
    && update_crosses_repair_since 2.8.6 2.8.7 2.8.7 \
    && ! update_crosses_repair_since 2.8.7 2.8.8 2.8.7 \
    && ! update_crosses_repair_since 2.8.8 2.8.9 2.8.7 \
    && ! update_crosses_repair_since 2.8.6 2.8.8 "" \
    && update_crosses_repair_since 2.9.9 2.10.0 2.10.0 \
    && ! update_crosses_repair_since 2.10.0 2.10.1 2.10.0; then
    ok "v2.8.8 repair界线判断"
else bad "v2.8.8 repair界线判断"; fi
# 界线从新脚本文件读
printf 'SCRIPT_VERSION="9.9.9"\nREPAIR_SINCE="2.8.7"\n' > "${TMP}/v288-new.sh"
if [ "$(script_repair_since_of "${TMP}/v288-new.sh")" = "2.8.7" ] \
    && [ -z "$(script_repair_since_of "${TMP}/v288-new.sh.missing" 2>/dev/null)" ]; then
    ok "v2.8.8 界线从新脚本读"
else bad "v2.8.8 界线从新脚本读"; fi
# 跨界线询问：选 1 立即 repair（子 shell 变量不回传，用标记文件）
V288_REPAIR_RC=0
run_repair_after_update() { : > "${TMP}/v288-repair-called"; return "${V288_REPAIR_RC:-0}"; }
rm -f "${TMP}/v288-repair-called"
V288_OUT="$(printf '1\n' | SINGBOX_LITE_UPDATE_ASK_REPAIR=1 ASSUME_YES=1 offer_repair_after_update 2.8.6 2.8.8 2.8.7 2>&1)"
if [ -f "${TMP}/v288-repair-called" ] \
    && grep -q '需要 repair 才生效' <<< "${V288_OUT}" \
    && grep -q '短暂重启' <<< "${V288_OUT}"; then
    ok "v2.8.8 跨界线询问选立即repair"
else bad "v2.8.8 跨界线询问选立即: ${V288_OUT}"; fi
# 回车默认立即
rm -f "${TMP}/v288-repair-called"
printf '\n' | SINGBOX_LITE_UPDATE_ASK_REPAIR=1 ASSUME_YES=1 offer_repair_after_update 2.8.6 2.8.8 2.8.7 >/dev/null 2>&1
[ -f "${TMP}/v288-repair-called" ] \
    && ok "v2.8.8 跨界线询问回车默认repair" || bad "v2.8.8 回车默认repair"
# 选 2 稍后：不 repair，打印说明
rm -f "${TMP}/v288-repair-called"
V288_OUT="$(printf '2\n' | SINGBOX_LITE_UPDATE_ASK_REPAIR=1 ASSUME_YES=1 offer_repair_after_update 2.8.6 2.8.8 2.8.7 2>&1)"
if [ ! -f "${TMP}/v288-repair-called" ] \
    && grep -q '先运行 singbox repair 一次' <<< "${V288_OUT}"; then
    ok "v2.8.8 跨界线选稍后只说明"
else bad "v2.8.8 选稍后: ${V288_OUT}"; fi
# 不跨界线：不询问（无输入也不挂起）、不 repair、打印说明
rm -f "${TMP}/v288-repair-called"
V288_OUT="$(SINGBOX_LITE_UPDATE_ASK_REPAIR=1 ASSUME_YES=0 offer_repair_after_update 2.8.7 2.8.8 2.8.7 </dev/null 2>&1)"
if [ ! -f "${TMP}/v288-repair-called" ] \
    && ! grep -q '立即 repair' <<< "${V288_OUT}" \
    && grep -q '先运行 singbox repair 一次' <<< "${V288_OUT}"; then
    ok "v2.8.8 不跨界线不询问"
else bad "v2.8.8 不跨界线: ${V288_OUT}"; fi
# --yes 跨界线自动 repair 并明示
rm -f "${TMP}/v288-repair-called"
V288_OUT="$(SINGBOX_LITE_UPDATE_ASK_REPAIR=0 ASSUME_YES=1 offer_repair_after_update 2.8.6 2.8.8 2.8.7 </dev/null 2>&1)"
if [ -f "${TMP}/v288-repair-called" ] \
    && grep -q -- '--yes 自动执行 repair' <<< "${V288_OUT}"; then
    ok "v2.8.8 --yes跨界线自动repair"
else bad "v2.8.8 --yes自动: ${V288_OUT}"; fi
# 非交互无 --yes：不执行、不挂起、只说明
rm -f "${TMP}/v288-repair-called"
V288_OUT="$(SINGBOX_LITE_UPDATE_ASK_REPAIR=0 ASSUME_YES=0 offer_repair_after_update 2.8.6 2.8.8 2.8.7 </dev/null 2>&1)"
if [ ! -f "${TMP}/v288-repair-called" ] \
    && grep -q '先运行 singbox repair 一次' <<< "${V288_OUT}"; then
    ok "v2.8.8 非交互无--yes只说明不挂起"
else bad "v2.8.8 非交互: ${V288_OUT}"; fi
# repair 失败：明确报告、不回滚、函数返回 0
V288_REPAIR_RC=1
V288_OUT="$(printf '1\n' | SINGBOX_LITE_UPDATE_ASK_REPAIR=1 ASSUME_YES=1 offer_repair_after_update 2.8.6 2.8.8 2.8.7 2>&1)"; V288_RC=$?
V288_REPAIR_RC=0
if [ "${V288_RC}" -eq 0 ] \
    && grep -q 'repair 失败（未回滚脚本）。请手动运行 singbox repair' <<< "${V288_OUT}"; then
    ok "v2.8.8 repair失败报告不回滚"
else bad "v2.8.8 repair失败: rc=${V288_RC} ${V288_OUT}"; fi
# 主菜单含 8) 修复且现有编号不变；选 8 后取消回菜单
ASSUME_YES=0
# confirm_numbered 要求 tty，管道测试里打桩为取消（其本身另有覆盖）
confirm_numbered() { printf '%s\n' "$1"; return 1; }
V288_MENU="$(printf '8\n0\n' | menu_installed 2>&1)"
unset -f confirm_numbered
if grep -q '7) 查看脚本设置/状态' <<< "${V288_MENU}" \
    && grep -q '8) 修复（repair）' <<< "${V288_MENU}" \
    && grep -q '1) 查看现有节点' <<< "${V288_MENU}" \
    && grep -q '确认执行修复（repair）' <<< "${V288_MENU}"; then
    ok "v2.8.8 主菜单修复入口编号不变"
else bad "v2.8.8 主菜单修复入口"; fi
# README 同步菜单与跨界线询问
if grep -q '修复（repair）' "${SCRIPT_DIR}/README.md" \
    && grep -q '更新后会询问是否立即 repair' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.8 README菜单与询问repair"
else bad "v2.8.8 README菜单与询问repair"; fi


# ---- v2.8.9 打勾多选 / 单选上下键 / 确认上下键 / 粘贴空格 ----
cat > "${TMP}/v289-inner.sh" <<'EOF'
#!/usr/bin/env bash
source "${SCRIPT_DIR}/install.sh"
set +e
case "$1" in
    checkbox)
        if checkbox_select '测试多选:' '返回' '2' '甲' '乙' '丙'; then
            printf 'RESULT:%s\n' "${CHECKBOX_RESULT}"
        else
            printf 'RESULT:CANCEL\n'
        fi ;;
    features)
        CFG_FEATURES="${V289_PRESET:-}"
        if prompt_features_interactive; then
            printf 'RESULT:%s\n' "${CFG_FEATURES}"
        else
            printf 'RESULT:CANCEL\n'
        fi ;;
    bindings)
        CFG_FEATURES="reality,anytls,hy2,cdn,camo"
        OUTBOUNDS_DIR="${TMP}/v289-outbounds"
        mkdir -p "${OUTBOUNDS_DIR}"
        if V289_BIND="$(prompt_bindings relay-v289)"; then
            printf 'RESULT:%s\n' "${V289_BIND}"
        else
            printf 'RESULT:CANCEL\n'
        fi ;;
    menu)
        menu_choose '测试菜单:' '0' '退出' '选择: ' \
            '1) 甲' '2) 乙' '10) 癸' '11) 子' '0) 退出'
        printf 'RESULT:%s\n' "${MENU_CHOICE}" ;;
    mainmenu)
        CFG_FEATURES="reality,camo"
        PROTOCOL_FEATURES="reality anytls hy2 cdn tunnel ss2022"
        SINGBOX_LITE_NO_UPDATE_CHECK=1
        menu_installed
        printf 'RESULT:DONE\n' ;;
    yesno)
        ask_yes_no '继续吗？' "${V289_DEFAULT:-n}"
        printf 'RESULT:%s\n' "$?" ;;
    confirm)
        ASSUME_YES=0
        confirm '确认执行？'
        printf 'RESULT:%s\n' "$?" ;;
    confirmnum)
        ASSUME_YES=0
        confirm_numbered '确认执行修复？'
        printf 'RESULT:%s\n' "$?" ;;
    progress)
        SINGBOX_LITE_PROGRESS_DELAY=0
        with_progress '测试等待' sleep 1
        printf 'RESULT:DONE\n' ;;
    progressshort)
        with_progress '短操作' sleep 0.1
        printf 'RESULT:DONE\n' ;;
    progressapi)
        with_progress_tty '读取 Cloudflare 域名' sleep 1
        printf 'RESULT:DONE\n' ;;
    progressdie)
        # 模拟菜单子 shell 里 die：with_progress 尾部清理跑不到，
        # spinner 不得成孤儿在回菜单后继续刷运行中
        _die_fn() { sleep 1; die '模拟创建失败'; }
        SINGBOX_LITE_PROGRESS_DELAY=0
        ( install_traps; with_progress '创建测试' _die_fn ) || true
        printf 'MARKER\n'
        sleep 1
        printf 'RESULT:DONE\n' ;;
    progressfail)
        SINGBOX_LITE_PROGRESS_DELAY=0
        with_progress '失败等待' bash -c 'sleep 1; exit 3' || true
        printf 'MARKER\n'
        sleep 1
        printf 'RESULT:DONE\n' ;;
    progressnested)
        # 模拟 cf_ensure_tunnel：外层进度包内部一串 API 请求
        # （内层 with_progress_tty 嵌套被抑制）。整段约 1 秒，
        # 外层若用 2 秒延迟全程无提示（v2.8.18 实测）。
        _cf_ensure_tunnel_inner() {
            local _x
            _x="$(with_progress_tty 'Cloudflare Tunnel API' sleep 1; printf 'hi')"
            log 'Cloudflare: 已创建 Tunnel TEST。'
        }
        cf_ensure_tunnel
        printf 'MARKER\n'
        sleep 1
        printf 'RESULT:DONE\n' ;;
    outboundselect|outboundmulti)
        OUTBOUNDS_DIR="${TMP}/v2818-outbounds"
        mkdir -p "${OUTBOUNDS_DIR}"
        printf '{"type":"socks","server":"1.2.3.4","server_port":1080,"bindings":"reality"}' \
            > "${OUTBOUNDS_DIR}/relay-a.json"
        printf '{"type":"shadowsocks","server":"5.6.7.8","server_port":8388,"bindings":""}' \
            > "${OUTBOUNDS_DIR}/relay-b.json"
        CFG_FEATURES="reality,camo"
        if [ "$1" = "outboundselect" ]; then
            if prompt_outbound_select '选择要编辑的出站:'; then
                printf 'RESULT:%s\n' "${OUTBOUND_SELECT_NAME}"
            else
                printf 'RESULT:CANCEL\n'
            fi
        else
            if prompt_outbound_multi '选择要删除的出站（勾选后逐个删除；空选回车返回）:'; then
                printf 'RESULT:%s\n' "${OUTBOUND_SELECT_NAMES}"
            else
                printf 'RESULT:CANCEL\n'
            fi
        fi ;;
    longmenu)
        menu_choose '测试菜单:' '0' '退出' '选择: ' \
            "1) $(printf '长%.0s' {1..30})" '2) 乙' '0) 退出'
        printf 'RESULT:%s\n' "${MENU_CHOICE}" ;;
esac
EOF
export SCRIPT_DIR TMP
# 伪终端喂键：python pty 等提示出现再发键（script(1) 会把 ^C
# 转成 SIGINT，测不了 raw 模式 Ctrl-C 取消）。TERM 非 dumb
# 才启用上下键。
cat > "${TMP}/v289-pty.py" <<'PYEOF'
import fcntl, os, pty, select, struct, sys, termios, time
mode, keys = sys.argv[1], sys.argv[2]
key_bytes = keys.encode().decode("unicode_escape").encode("latin1")
pid, fd = pty.fork()
if pid == 0:
    cols = int(os.environ.get("V2810_COLS", "0"))
    if cols:
        fcntl.ioctl(0, termios.TIOCSWINSZ,
                    struct.pack("HHHH", 24, cols, 0, 0))
    os.environ["TERM"] = "xterm"
    os.execvp("bash", ["bash", os.environ["TMP"] + "/v289-inner.sh", mode])
out = b""
deadline = time.time() + 10
sent = False
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if fd in r:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
        if not sent and ("q ".encode() in out or "直达".encode() in out):
            os.write(fd, key_bytes)
            sent = True
    done, _ = os.waitpid(pid, os.WNOHANG)
    if done:
        # 读尽剩余输出
        while True:
            r, _, _ = select.select([fd], [], [], 0.2)
            if fd not in r:
                break
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        break
else:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
sys.stdout.write(out.decode("utf-8", "replace").replace("\r", ""))
PYEOF
run_v289_pty() {
    python3 "${TMP}/v289-pty.py" "$1" "$2"
}
# 移动/勾选/取消预勾/确认：↓ 到乙空格取消预勾，↑ 回甲空格勾选，回车 -> 1
V289_OUT="$(run_v289_pty checkbox '\033[B \033[A \r')"
if grep -q 'RESULT:1$' <<< "${V289_OUT}" \
    && grep -q '空格勾选/取消' <<< "${V289_OUT}"; then
    ok "v2.8.9 打勾移动勾选取消预勾确认"
else bad "v2.8.9 打勾基本: ${V289_OUT}"; fi
# a 全选再 a 全不选，空格勾甲回车 -> 1；j/k 移动
V289_OUT="$(run_v289_pty checkbox 'aajk \r')"
if grep -q 'RESULT:1$' <<< "${V289_OUT}"; then
    ok "v2.8.9 打勾a全选全不选与jk移动"
else bad "v2.8.9 打勾a/jk: ${V289_OUT}"; fi
# q / Esc / Ctrl-C 均取消
V289_Q="$(run_v289_pty checkbox 'q')"
V289_ESC="$(run_v289_pty checkbox '\033')"
V289_CC="$(run_v289_pty checkbox '\003')"
if grep -q 'RESULT:CANCEL' <<< "${V289_Q}" \
    && grep -q 'RESULT:CANCEL' <<< "${V289_ESC}" \
    && grep -q 'RESULT:CANCEL' <<< "${V289_CC}"; then
    ok "v2.8.9 打勾q/Esc/Ctrl-C取消"
else bad "v2.8.9 打勾取消: q=${V289_Q} esc=${V289_ESC} cc=${V289_CC}"; fi
# 安装选协议打勾：空格勾 reality，jj 到 hy2 空格，回车
V289_OUT="$(run_v289_pty features ' jj \r')"
if grep -q 'RESULT:reality,hy2' <<< "${V289_OUT}"; then
    ok "v2.8.9 安装选协议打勾"
else bad "v2.8.9 安装选协议打勾: ${V289_OUT}"; fi
# 安装选协议空选回车不退出、提示重选，再勾选确认
V289_OUT="$(run_v289_pty features '\r \r')"
if grep -q '至少选一个节点协议' <<< "${V289_OUT}" \
    && grep -q 'RESULT:reality' <<< "${V289_OUT}"; then
    ok "v2.8.9 安装选协议空选重选"
else bad "v2.8.9 安装空选: ${V289_OUT}"; fi
# 安装选协议预勾当前值：回车保留
V289_OUT="$(V289_PRESET='anytls,camo' run_v289_pty features '\r')"
if grep -q 'RESULT:anytls' <<< "${V289_OUT}"; then
    ok "v2.8.9 安装选协议预勾当前回车保留"
else bad "v2.8.9 安装预勾: ${V289_OUT}"; fi
# 出站绑定打勾：j 到 anytls 空格回车；q 取消这条出站
V289_OUT="$(run_v289_pty bindings 'j \r')"
V289_Q="$(run_v289_pty bindings 'q')"
if grep -q 'RESULT:anytls' <<< "${V289_OUT}" \
    && grep -q 'RESULT:CANCEL' <<< "${V289_Q}"; then
    ok "v2.8.9 出站绑定打勾与q取消"
else bad "v2.8.9 出站绑定打勾: ${V289_OUT} / ${V289_Q}"; fi
# 单选：默认停 0 回车退出；↓↓ 回车选 10；数字 11 直达；数字 2 直达；q 返回
V289_OUT="$(run_v289_pty menu '\r')"
V289_DOWN="$(run_v289_pty menu '\033[A\033[A\r')"
V289_DIGIT="$(run_v289_pty menu '11')"
V289_DIGIT2="$(run_v289_pty menu '2')"
V289_Q="$(run_v289_pty menu 'q')"
if grep -q 'RESULT:0$' <<< "${V289_OUT}" \
    && grep -q 'RESULT:10$' <<< "${V289_DOWN}" \
    && grep -q 'RESULT:11$' <<< "${V289_DIGIT}" \
    && grep -q 'RESULT:2$' <<< "${V289_DIGIT2}" \
    && grep -q 'RESULT:0$' <<< "${V289_Q}"; then
    ok "v2.8.9 单选默认/移动/数字直达/q返回"
else bad "v2.8.9 单选: ${V289_OUT} | ${V289_DOWN} | ${V289_DIGIT} | ${V289_DIGIT2} | ${V289_Q}"; fi
# 主菜单上下键：回车默认退出；数字 7 直达状态后 q 退出
V289_OUT="$(run_v289_pty mainmenu '\r')"
V289_DIGIT="$(run_v289_pty mainmenu '7q')"
if grep -q 'RESULT:DONE' <<< "${V289_OUT}" \
    && grep -q '查看脚本设置/状态' <<< "${V289_DIGIT}" \
    && grep -q 'RESULT:DONE' <<< "${V289_DIGIT}"; then
    ok "v2.8.9 主菜单上下键默认退出与数字直达"
else bad "v2.8.9 主菜单: ${V289_OUT} | ${V289_DIGIT}"; fi
# ask_yes_no：默认 n 回车=1；y 直达=0；默认 y 回车=0；↓ 回车改否=1
V289_OUT="$(run_v289_pty yesno '\r')"
V289_Y="$(run_v289_pty yesno 'y')"
V289_DEFY="$(V289_DEFAULT=y run_v289_pty yesno '\r')"
V289_DOWN="$(V289_DEFAULT=y run_v289_pty yesno '\033[B\r')"
if grep -q 'RESULT:1$' <<< "${V289_OUT}" \
    && grep -q 'RESULT:0$' <<< "${V289_Y}" \
    && grep -q 'RESULT:0$' <<< "${V289_DEFY}" \
    && grep -q 'RESULT:1$' <<< "${V289_DOWN}"; then
    ok "v2.8.9 ask_yes_no默认位置/y直达/上下切换"
else bad "v2.8.9 ask_yes_no: ${V289_OUT} | ${V289_Y} | ${V289_DEFY} | ${V289_DOWN}"; fi
# confirm 默认否回车取消；confirm_numbered 数字 1 直达、回车默认取消
V289_OUT="$(run_v289_pty confirm '\r')"
V289_NUM="$(run_v289_pty confirmnum '1')"
V289_NUMDEF="$(run_v289_pty confirmnum '\r')"
if grep -q 'RESULT:1$' <<< "${V289_OUT}" \
    && grep -q 'RESULT:0$' <<< "${V289_NUM}" \
    && grep -q 'RESULT:1$' <<< "${V289_NUMDEF}"; then
    ok "v2.8.9 confirm/confirm_numbered上下键默认与数字直达"
else bad "v2.8.9 confirm: ${V289_OUT} | ${V289_NUM} | ${V289_NUMDEF}"; fi
# 非 tty 回退编号输入 + 全角逗号/全角空格分隔
CFG_FEATURES=""
prompt_features_interactive <<< '1，3' >/dev/null 2>&1
V289_FEAT="${CFG_FEATURES}"
if grep -q 'reality' <<< "${V289_FEAT}" && grep -q 'hy2' <<< "${V289_FEAT}" \
    && [ "$(parse_update_selection '1，3' 3)" = "1 3" ] \
    && [ "$(CFG_FEATURES='reality,anytls,hy2,camo'; printf '1，2\n' | prompt_bindings relay-v289 2>/dev/null)" = "reality,anytls" ] \
    && ! checkbox_available </dev/null; then
    ok "v2.8.9 非tty回退编号含全角逗号"
else bad "v2.8.9 非tty回退: feat=${V289_FEAT}"; fi
# 粘贴空格：prompt_read 去首尾（含全角），内部保留；
# Token/域名/端口去全部空白与成对引号
V289_TRIM=""
prompt_read V289_TRIM <<< '　 HK 01 　'
if [ "${V289_TRIM}" = "HK 01" ] \
    && [ "$(strip_outer_quotes "$(strip_all_whitespace ' "ab c　d" ')")" = "abcd" ] \
    && [ "$(normalize_domain ' "Www.Example.COM. " ')" = "www.example.com" ] \
    && [ "$(normalize_node_name_prefix ' HK 01 ')" = "HK 01" ]; then
    ok "v2.8.9 粘贴空格去首尾/全去/引号且内部空格保留"
else bad "v2.8.9 粘贴空格: [${V289_TRIM}]"; fi
# README 交互说明
if grep -q '选择均为上下键' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.9 README上下键说明"
else bad "v2.8.9 README上下键说明"; fi

# ---- v2.8.10 application cursor 方向键 / 窄终端重绘 ----
# Esc O A/B（application cursor 模式）与 Esc [ A/B 等价：
# 打勾 ↓↓ 到丙空格勾选（预勾乙保留）-> 2 3；单选 ↑ 回车 -> 11
V2810_OUT="$(run_v289_pty checkbox '\033OB\033OB \r')"
V2810_MENU="$(run_v289_pty menu '\033OA\r')"
if grep -q 'RESULT:2 3$' <<< "${V2810_OUT}" \
    && grep -q 'RESULT:11$' <<< "${V2810_MENU}"; then
    ok "v2.8.10 Esc O A/B方向键移动"
else bad "v2.8.10 OA/OB: ${V2810_OUT} | ${V2810_MENU}"; fi
# 显示宽度：中文双宽、国旗合计双宽、箭头一宽
display_width '中文a🇯🇵↑'
V2810_W="${DISPLAY_WIDTH}"
line_rows "$(printf '长%.0s' {1..30})" 40
if [ "${V2810_W}" -eq 8 ] && [ "${LINE_ROWS}" -eq 2 ]; then
    ok "v2.8.10 显示宽度与占行数估算"
else bad "v2.8.10 宽度: w=${V2810_W} rows=${LINE_ROWS}"; fi
# 窄终端（40 列）长标签换行：帧占 8 行（标题1+空1+长标签2
# +乙1+退出1+空1+提示1），重绘上移 7 行不叠层；
# 80 列长标签不换行，上移 6 行与原行为一致
V2810_NARROW="$(V2810_COLS=40 run_v289_pty longmenu '\033[B\033[B\r')"
V2810_WIDE="$(V2810_COLS=80 run_v289_pty longmenu '\033[B\033[B\r')"
V2810_NARROW_OK=0; V2810_WIDE_OK=0
case "${V2810_NARROW}" in *$'\033[7A'*) V2810_NARROW_OK=1 ;; esac
case "${V2810_WIDE}" in *$'\033[6A'*) V2810_WIDE_OK=1 ;; esac
if [ "${V2810_NARROW_OK}" -eq 1 ] && [ "${V2810_WIDE_OK}" -eq 1 ] \
    && grep -q 'RESULT:2$' <<< "${V2810_NARROW}" \
    && grep -q 'RESULT:2$' <<< "${V2810_WIDE}"; then
    ok "v2.8.10 窄终端重绘上移行数正确"
else bad "v2.8.10 窄终端: narrow_ok=${V2810_NARROW_OK} wide_ok=${V2810_WIDE_OK}"; fi

# ---- v2.8.11 重构：版本查询合并 / 常量单一来源 / 菜单提示收拢 ----
# 常量值与派生关系（行为零变化的锚点）
if [ "${PROTOCOL_FEATURES}" = "reality anytls hy2 cdn tunnel ss2022" ] \
    && [ "${ALL_FEATURES}" = "${PROTOCOL_FEATURES} camo" ] \
    && [ "${DIRECT_PROTOCOLS}" = "reality anytls hy2 ss2022" ] \
    && [ "${RANDOM_PORT_MIN}" = "20000" ] && [ "${RANDOM_PORT_MAX}" = "59999" ] \
    && [ "${UNIT_SINGBOX}" = "singbox-lite.service" ] \
    && [ "${UNIT_NGINX}" = "singbox-lite-nginx.service" ] \
    && [ "${UNIT_CLOUDFLARED}" = "singbox-lite-cloudflared.service" ] \
    && [ "${KNOWN_UNITS}" = "singbox-lite.service singbox-lite-nginx.service singbox-lite-cloudflared.service singbox-lite-ddns.service singbox-lite-ddns.timer singbox-lite-renew.service singbox-lite-renew.timer" ]; then
    ok "v2.8.11 协议/端口/unit常量值不变"
else bad "v2.8.11 常量: ${ALL_FEATURES}|${DIRECT_PROTOCOLS}|${RANDOM_PORT_MIN}-${RANDOM_PORT_MAX}|${KNOWN_UNITS}"; fi
# unit 字面量只剩常量定义处（代码全走常量）
V2811_UNIT_LITERALS="$(grep -E 'singbox-lite(-[a-z]+)?\.(service|timer)' "${SCRIPT_DIR}/install.sh" \
    | grep -vcE '^UNIT_[A-Z_]+="')"
if [ "${V2811_UNIT_LITERALS}" = "0" ] \
    && ! grep -q 'pick_free_port 20000 59999' "${SCRIPT_DIR}/install.sh" \
    && ! grep -qE 'for (f|proto) in reality anytls' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.11 unit/端口/协议顺序无手写残留"
else bad "v2.8.11 手写残留: unit_literals=${V2811_UNIT_LITERALS}"; fi
# valid_feature 成员判断与 glob 输入拒绝
if valid_feature reality && valid_feature camo && valid_feature ss2022 \
    && ! valid_feature trojan && ! valid_feature '*' && ! valid_feature '' \
    && ! valid_feature 'real*'; then
    ok "v2.8.11 valid_feature成员判断"
else bad "v2.8.11 valid_feature"; fi
# invalid_input 输出与原 printf 逐字一致（含空行）
V2811_INV="$(invalid_input '请选 1/2/0。'; printf 'END')"
if [ "${V2811_INV}" = "$(printf '输入不合法，请选 1/2/0。\n\nEND')" ]; then
    ok "v2.8.11 invalid_input文案不变"
else bad "v2.8.11 invalid_input: ${V2811_INV}"; fi
# github_latest_tag 未知组件失败且无输出（子 shell 重载真实函数，
# 避开前面用例的 stub）
V2811_BOGUS="$( (source "${SCRIPT_DIR}/install.sh" >/dev/null 2>&1; github_latest_tag bogus) 2>/dev/null )"
V2811_BOGUS_RC=$?
if [ "${V2811_BOGUS_RC}" -ne 0 ] && [ -z "${V2811_BOGUS}" ]; then
    ok "v2.8.11 github_latest_tag未知组件拒绝"
else bad "v2.8.11 github_latest_tag bogus: rc=${V2811_BOGUS_RC} out=${V2811_BOGUS}"; fi


# ---- v2.8.12 重构：下载骨架合并 / 状态字段注册表化 ----
# ④ 两下载函数共用 download_github_binary 骨架（薄封装保留）
if grep -q '^download_github_binary()' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'download_github_binary singbox "$1" "$2"' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'download_github_binary cloudflared "$1" "$2"' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.12 下载骨架合并薄封装"
else bad "v2.8.12 下载骨架合并"; fi
# ④ cloudflared 非官方 URL 同样拒绝（骨架校验不降）
mkdir -p "${TMP}/dlbin2812"
cat > "${TMP}/dlbin2812/curl" <<'EOF'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac
done
cat > "$out" <<'JSON'
{"tag_name":"2026.2.0","assets":[{"name":"cloudflared-linux-amd64","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","browser_download_url":"https://evil.example.com/cloudflared"}]}
JSON
exit 0
EOF
chmod +x "${TMP}/dlbin2812/curl"
if (PATH="${TMP}/dlbin2812:${PATH}" download_cloudflared amd64 "${TMP}/cfd-dl2812") \
        >"${TMP}/cfd-url2812.log" 2>&1; then
    bad "v2.8.12 cloudflared非官方URL应拒绝"
elif grep -q 'cloudflared 下载 URL 不是官方 release 路径' "${TMP}/cfd-url2812.log" \
    && [ ! -e "${TMP}/cfd-dl2812" ]; then
    ok "v2.8.12 cloudflared下载URL校验官方路径且不留半成品"
else
    bad "v2.8.12 cloudflared URL校验: $(cat "${TMP}/cfd-url2812.log")"
fi

# ⑤ 全字段 roundtrip：每 rw 字段设非默认值 -> 写 -> 读 -> 逐字段比对
V2812_ENV_SAVED="${ENV_PATH}"
ENV_PATH="${TMP}/v2812-env"
rm -f "${ENV_PATH}"
reset_cfg
declare -A V2812_EXPECT=()
V2812_COUNT=0
V2812_IDX=0
for _e in "${CFG_FIELD_REGISTRY[@]}"; do
    IFS='|' read -r _k _v _d _enc _safe _norm _mode <<< "${_e}"
    [ "${_mode}" = "rw" ] || continue
    V2812_IDX=$((V2812_IDX + 1))
    case "${_norm}" in
        domain|preferred) _val="x${V2812_IDX}.example.com" ;;
        port) _val="$((21000 + V2812_IDX))" ;;
        number) _val="7" ;;
        ddns) _val="3" ;;
        source) _val="manual" ;;
        lower) _val="abc" ;;
        hy2type) _val="salamander" ;;
        warpmode) _val="free" ;;
        *)
            if [ "${_v}" = "CFG_FEATURES" ]; then
                _val="reality,anytls,hy2,cdn,tunnel,ss2022,camo"
            else
                _val="v-${_v}"
            fi
            ;;
    esac
    printf -v "${_v}" '%s' "${_val}"
    V2812_EXPECT["${_v}"]="${_val}"
    V2812_COUNT=$((V2812_COUNT + 1))
done
write_env_file
# 落盘键顺序与注册表化前逐字一致（67 键锚点）
V2812_KEYS="$(cut -d= -f1 "${ENV_PATH}" | tr '\n' ' ')"
V2812_KEYS_EXPECT="STATE_VERSION SCRIPT_VERSION CLOUDFLARE_TOKEN ZONE_NAME CAMO_ZONE_NAME SEPARATE_CAMO_ZONE CAMO_PREFIX CDN_PREFIX CAMO_DOMAIN CDN_DOMAIN TUNNEL_PREFIX TUNNEL_DOMAIN TUNNEL_ZONE_NAME TUNNEL_PATH TUNNEL_ID CF_ACCOUNT_ID TUNNEL_NAME FEATURES SINGBOX_PORT ANYTLS_PORT CDN_ORIGIN_PORT CDN_PREFERRED_DOMAIN CDN_PREFERRED_PORT CDN_PATH CDN_RETAINED REALITY_DOMAIN REALITY_UUID REALITY_PRIVATE_KEY_B64 REALITY_PUBLIC_KEY REALITY_SHORT_ID HY2_OBFS HY2_OBFS_TYPE HY2_GECKO_MIN HY2_GECKO_MAX HY2_OBFS_PASSWORD_B64 ANYTLS_PADDING SS_PORT SS_SERVER_PSK_B64 SS_ALLOW_IP PUBLIC_IPV4 PUBLIC_IPV6 PUBLIC_IPV4_SOURCE PUBLIC_IPV6_SOURCE DDNS_MISS_IPV4 DDNS_MISS_IPV6 NODE_NAME_PREFIX ACME_EMAIL VERSION USER_CREATED NGINX_INSTALLED_BY_US SSL_ORIGINAL SSL_CHANGED CAMO_SSL_ORIGINAL CAMO_SSL_CHANGED CAMO_COMPANY CAMO_THEME CAMO_NEWS_DAYS CAMO_UPTIME CAMO_EMPLOYEES CAMO_OFFICES CAMO_EXT CAMO_PAGE_SEED FIREWALL_RULES WARP_ENABLED WARP_MODE WARP_DOMAINS WARP_READY WARP_CLIENT "
reset_cfg
read_env_file
V2812_RT_OK=1
for _v in "${!V2812_EXPECT[@]}"; do
    if [ "${!_v}" != "${V2812_EXPECT[${_v}]}" ]; then
        V2812_RT_OK=0
        printf 'roundtrip mismatch %s: got=%s want=%s\n' \
            "${_v}" "${!_v}" "${V2812_EXPECT[${_v}]}" >&2
    fi
done
if [ "${V2812_RT_OK}" -eq 1 ] && [ "${V2812_COUNT}" -eq 66 ] \
    && [ "${V2812_KEYS}" = "${V2812_KEYS_EXPECT}" ] \
    && [ "${CFG_STATE_VERSION}" = "${STATE_VERSION}" ] \
    && [ "${CFG_STATE_SCRIPT_VERSION}" = "${SCRIPT_VERSION}" ]; then
    ok "v2.8.12 状态全字段roundtrip(${V2812_COUNT}字段+2meta)+键顺序不变"
else
    bad "v2.8.12 roundtrip count=${V2812_COUNT} keys=${V2812_KEYS}"
fi
# ⑤ 旧格式样本兼容：旧键/忽略键/大小写/前导零/枚举非法/b64
V2812_B64="$(printf '%s' 'old-secret-value' | base64 | tr -d '\n')"
cat > "${ENV_PATH}" <<EOF
STATE_VERSION=2
SCRIPT_VERSION=2.8.11
CLOUDFLARE_TOKEN=old-token-value
ZONE_NAME=Example.COM.
CAMO_ZONE_NAME=EXAMPLE.com
SEPARATE_CAMO_ZONE=01
NODE_PREFIX=legacy-node
NODE_DOMAIN=Legacy.Example.COM.
CAMO_PREFIX=WWW
CDN_PREFIX=CDN
CAMO_DOMAIN=WWW.Example.COM.
CDN_DOMAIN=CDN.example.com
FEATURES=AnyTLS,Reality
SINGBOX_PORT=0443
ANYTLS_PORT=
CDN_PREFERRED_DOMAIN=
REALITY_DOMAIN=WWW.Debian.ORG.
REALITY_PRIVATE_KEY_B64=${V2812_B64}
HY2_OBFS=01
HY2_OBFS_TYPE=GECKO
HY2_GECKO_MIN=08
HY2_OBFS_PASSWORD_B64=${V2812_B64}
SS_SERVER_PSK_B64=${V2812_B64}
PUBLIC_IPV4_SOURCE=bogus
PUBLIC_IPV6_SOURCE=auto
DDNS_MISS_IPV4=abc
DDNS_MISS_IPV6=02
SSL_ORIGINAL=TLSv1.2
WARP_ENABLED=01
WARP_MODE=ZT
WARP_ORG=legacy-org
WARP_EMAIL=legacy@example.com
WARP_READY=00
EOF
READ_ENV_WARNED_KEYS=" "
read_env_file
if [ "${CFG_ZONE}" = "example.com" ] && [ "${CFG_CAMO_ZONE}" = "example.com" ] \
    && [ "${CFG_SEPARATE_CAMO_ZONE}" = "1" ] \
    && [ "${CFG_LEGACY_NODE_DOMAIN}" = "legacy.example.com" ] \
    && [ "${CFG_CAMO_PREFIX}" = "www" ] \
    && [ "${CFG_CAMO_DOMAIN}" = "www.example.com" ] \
    && [ "${CFG_FEATURES}" = "reality,anytls,camo" ] \
    && [ "${CFG_PORT}" = "443" ] && [ "${CFG_ANYTLS_PORT}" = "8443" ] \
    && [ "${CFG_CDN_PREFERRED_DOMAIN}" = "${DEFAULT_CDN_PREFERRED_DOMAIN}" ] \
    && [ "${CFG_REALITY_TARGET}" = "www.debian.org" ] \
    && [ "${CFG_REALITY_PRIVATE_KEY}" = "old-secret-value" ] \
    && [ "${CFG_HY2_OBFS}" = "1" ] && [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ] \
    && [ "${CFG_HY2_GECKO_MIN}" = "8" ] \
    && [ "${CFG_HY2_OBFS_PASSWORD}" = "old-secret-value" ] \
    && [ "${CFG_SS_SERVER_PSK}" = "old-secret-value" ] \
    && [ -z "${CFG_PUBLIC_IPV4_SOURCE}" ] \
    && [ "${CFG_PUBLIC_IPV6_SOURCE}" = "auto" ] \
    && [ "${CFG_DDNS_MISS_IPV4}" = "0" ] && [ "${CFG_DDNS_MISS_IPV6}" = "2" ] \
    && [ "${CFG_SSL_ORIGINAL}" = "tlsv1.2" ] \
    && [ "${CFG_WARP_ENABLED}" = "1" ] \
    && [ "${CFG_WARP_MODE}" = "zero-trust" ] \
    && [ "${CFG_WARP_READY}" = "0" ] \
    && [ "${CFG_STATE_SCRIPT_VERSION}" = "2.8.11" ]; then
    ok "v2.8.12 旧格式状态样本兼容读取+规范化不变"
else
    bad "v2.8.12 旧格式兼容 zone=${CFG_ZONE} feat=${CFG_FEATURES} port=${CFG_PORT}/${CFG_ANYTLS_PORT} warp=${CFG_WARP_MODE} ddns=${CFG_DDNS_MISS_IPV4}/${CFG_DDNS_MISS_IPV6}"
fi
# 旧样本写回：旧键/忽略键不写回，键顺序仍为新格式 67 键
write_env_file
V2812_KEYS2="$(cut -d= -f1 "${ENV_PATH}" | tr '\n' ' ')"
if [ "${V2812_KEYS2}" = "${V2812_KEYS_EXPECT}" ] \
    && ! grep -qE '^(NODE_DOMAIN|NODE_PREFIX|WARP_ORG|WARP_EMAIL)=' "${ENV_PATH}"; then
    ok "v2.8.12 旧状态写回不带旧键且格式不变"
else
    bad "v2.8.12 旧状态写回 keys=${V2812_KEYS2}"
fi
ENV_PATH="${V2812_ENV_SAVED}"
reset_cfg



# ---- v2.8.13 Gemini 小修：IPv6 禁用监听/白名单补漏/死代码与密码统一 ----
reset_cfg
CFG_FEATURES="reality,anytls,hy2,ss2022,cdn,camo"
CFG_PORT=443; CFG_HTTP_PORT=80; CFG_CDN_ORIGIN_PORT=8443
CFG_CAMO_DOMAIN="camo.example.com"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_REALITY_TARGET="www.debian.org"
CFG_ANYTLS_PORT=23456; CFG_SS_PORT=34567
SINGBOX_LITE_IPV6_STACK=0 write_nginx_config "${TMP}/nginx-noipv6.conf"
SINGBOX_LITE_IPV6_STACK=0 write_singbox_config "${TMP}/sb-noipv6.json"
SINGBOX_LITE_IPV6_STACK=1 write_nginx_config "${TMP}/nginx-ipv6.conf"
SINGBOX_LITE_IPV6_STACK=1 write_singbox_config "${TMP}/sb-ipv6.json"
if ! grep -q 'listen \[::\]' "${TMP}/nginx-noipv6.conf" \
    && grep -q 'listen 443;' "${TMP}/nginx-noipv6.conf" \
    && grep -q 'listen 8443;' "${TMP}/nginx-noipv6.conf" \
    && ! grep -q '"listen": "::"' "${TMP}/sb-noipv6.json" \
    && [ "$(grep -c '"listen": "0.0.0.0"' "${TMP}/sb-noipv6.json")" = "3" ]; then
    ok "v2.8.13 无IPv6时nginx/sing-box只写IPv4监听"
else bad "v2.8.13 无IPv6监听"; fi
if [ "$(grep -c 'listen \[::\]' "${TMP}/nginx-ipv6.conf")" = "3" ] \
    && [ "$(grep -c '"listen": "::"' "${TMP}/sb-ipv6.json")" = "3" ]; then
    ok "v2.8.13 有IPv6时双栈监听不变"
else bad "v2.8.13 有IPv6监听"; fi
reset_cfg
if grep -q 'remove_managed_dir "${OPT_DIR}/bin" sing-box cloudflared' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'cloudflared-token' <<< "$(awk '/^remove_install_dirs\(\)/,/^}/' "${SCRIPT_DIR}/install.sh")"; then
    ok "v2.8.13 remove_install_dirs白名单含cloudflared与token"
else bad "v2.8.13 白名单补漏"; fi
if ! grep -q 'nname_link' <<< "$(awk '/^test_nodes_run\(\)/,/^}/' "${SCRIPT_DIR}/install.sh")" \
    && ! grep -q 'CFG_HY2_OBFS_PASSWORD="$(openssl rand -base64' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.13 死代码删除+混淆密码统一gen_password"
else bad "v2.8.13 死代码/密码统一"; fi

# ---- v2.8.14 三处边界：zone补选/版本检测时序/doctor文案 ----
reset_cfg
V2814_OUT="$(script -qec "/bin/bash -c '
source \"${SCRIPT_DIR}/install.sh\"
ASSUME_YES=0; CFG_TOKEN=dummy-token; CFG_ZONE=\"\"; CFG_CAMO_ZONE=\"\"
cf_verify_token() { return 0; }
cf_list_zones() { CF_ZONES_JSON=\"[]\"; printf \"[]\"; }
choose_zone() { printf \"example.com\"; }
cf_zone_id_for() { printf \"id-%s\" \"\$1\"; }
cf_probe_zone() { return 0; }
CF_OPTIONAL_MISSING=\"\"
ensure_cf_for_feature anytls
printf \"ZONE=%s CAMO=%s\" \"\${CFG_ZONE}\" \"\${CFG_CAMO_ZONE}\"
'" /dev/null 2>&1)"
if grep -q 'ZONE=example.com CAMO=example.com' <<< "${V2814_OUT}"; then
    ok "v2.8.14 Token已存zone为空时交互补选主域名"
else bad "v2.8.14 zone补选: ${V2814_OUT}"; fi
reset_cfg
mkdir -p "${TMP}/v2814bin"
printf '#!/bin/sh\nexit 0\n' > "${TMP}/v2814bin/sing-box"
chmod +x "${TMP}/v2814bin/sing-box"
printf '{"type":"socks","server":"127.0.0.1","server_port":1080}' \
    > "${TMP}/v2814-out.json"
V2814_SEEN=""
V2814_IP="$( PATH="${TMP}/v2814bin:${PATH}"; BIN_PATH="/nonexistent/sing-box"
  singbox_supports_modern_dns() { printf '%s' "${BIN_PATH}" > "${TMP}/v2814-seen"; return 0; }
  run_temp_singbox_client() { printf '1.2.3.4'; }
  outbound_egress_ip "${TMP}/v2814-out.json"
  printf '|%s' "${BIN_PATH}" )"
if [ "${V2814_IP}" = "1.2.3.4|/nonexistent/sing-box" ] \
    && [ "$(cat "${TMP}/v2814-seen")" = "${TMP}/v2814bin/sing-box" ]; then
    ok "v2.8.14 outbound版本检测读回退二进制且还原BIN_PATH"
else bad "v2.8.14 版本时序: ip=${V2814_IP} seen=$(cat "${TMP}/v2814-seen" 2>/dev/null)"; fi
reset_cfg
CFG_FEATURES="reality,tunnel"
V2814_DOC="$(doctor_yellow_cloud 2>&1)"
CFG_FEATURES="reality"
V2814_DOC2="$(doctor_yellow_cloud 2>&1)"
if grep -q '仅启用 Tunnel（黄云状态见下方 Tunnel 项）' <<< "${V2814_DOC}" \
    && grep -q '无域名功能，不需要' <<< "${V2814_DOC2}"; then
    ok "v2.8.14 doctor仅Tunnel时黄云文案不矛盾"
else bad "v2.8.14 doctor文案: ${V2814_DOC} / ${V2814_DOC2}"; fi
reset_cfg


# ---- v2.8.15 菜单光标隐藏 / 长耗时运行中进度 ----
V2815_CB="$(run_v289_pty checkbox '\r')"
V2815_MENU="$(run_v289_pty menu '\r')"
V2815_HIDE=0; V2815_SHOW=0
case "${V2815_CB}" in *$'\033[?25l'*) V2815_HIDE=1 ;; esac
case "${V2815_CB}" in *$'\033[?25h'*) V2815_SHOW=1 ;; esac
case "${V2815_MENU}" in *$'\033[?25l'*) ;; *) V2815_HIDE=0 ;; esac
case "${V2815_MENU}" in *$'\033[?25h'*) ;; *) V2815_SHOW=0 ;; esac
if [ "${V2815_HIDE}" -eq 1 ] && [ "${V2815_SHOW}" -eq 1 ]; then
    ok "v2.8.15 菜单进入隐藏光标退出恢复"
else bad "v2.8.15 光标: hide=${V2815_HIDE} show=${V2815_SHOW}"; fi
# 非 tty 进度：开始/完成静态行走 stderr，stdout 不污染；失败行
V2815_OUT="$(with_progress '测试任务' printf 'hi' 2>"${TMP}/v2815-err")"
V2815_ERR="$(cat "${TMP}/v2815-err")"
with_progress '失败任务' false 2>"${TMP}/v2815-err2" || true
V2815_ERR2="$(cat "${TMP}/v2815-err2")"
if [ "${V2815_OUT}" = "hi" ] \
    && grep -q '运行中：测试任务' <<< "${V2815_ERR}" \
    && grep -q '✓ 测试任务完成' <<< "${V2815_ERR}" \
    && grep -q '✗ 失败任务失败' <<< "${V2815_ERR2}"; then
    ok "v2.8.15 进度非tty静态行且不污染stdout"
else bad "v2.8.15 进度非tty: out=${V2815_OUT} err=${V2815_ERR} err2=${V2815_ERR2}"; fi
# tty 进度：运行中旋转行 + 完成行 + 光标隐藏/恢复
V2815_PROG="$(run_v289_pty progress '')"
if grep -q '运行中：测试等待' <<< "${V2815_PROG}" \
    && grep -q '✓ 测试等待完成' <<< "${V2815_PROG}" \
    && grep -q 'RESULT:DONE' <<< "${V2815_PROG}"; then
    ok "v2.8.15 进度tty运行中提示与完成行"
else bad "v2.8.15 进度tty: ${V2815_PROG}"; fi
# 短操作 tty 不闪：无运行中、无完成行
V2815_SHORT="$(run_v289_pty progressshort '')"
if ! grep -q '运行中' <<< "${V2815_SHORT}" \
    && ! grep -q '完成' <<< "${V2815_SHORT}" \
    && grep -q 'RESULT:DONE' <<< "${V2815_SHORT}"; then
    ok "v2.8.15 短操作不显示进度"
else bad "v2.8.15 短操作: ${V2815_SHORT}"; fi
# with_progress_tty 非 tty 静默
V2815_TTYOUT="$(with_progress_tty '内部等待' printf 'x' 2>"${TMP}/v2815-err3")"
if [ "${V2815_TTYOUT}" = "x" ] && [ ! -s "${TMP}/v2815-err3" ]; then
    ok "v2.8.15 内部等待非tty静默"
else bad "v2.8.15 tty静默: ${V2815_TTYOUT}"; fi

# ---- v2.8.16 进度提示漏覆盖（增 Tunnel 读域名空白）----
# 内部等待 0.3 秒即显示运行中（不等 2 秒），一串短 API
# 请求不再整段空白；完成行仍只在 >=2 秒时打。
V2816_API="$(run_v289_pty progressapi '')"
if grep -q '运行中：读取 Cloudflare 域名' <<< "${V2816_API}" \
    && grep -q 'RESULT:DONE' <<< "${V2816_API}"; then
    ok "v2.8.16 内部等待0.3秒显示运行中"
else bad "v2.8.16 内部等待: ${V2816_API}"; fi
if [ "$(cf_api_label GET '/zones?per_page=50&page=1')" = "读取 Cloudflare 域名" ] \
    && [ "$(cf_api_label GET '/user/tokens/verify')" = "验证 Cloudflare Token" ] \
    && grep -q 'cf_verify_and_list_zones' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'with_progress_tty "校验 Cloudflare 域名权限"' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.16 API进度文案与阶段聚合"
else bad "v2.8.16 API文案/聚合"; fi

# ---- v2.8.17 进度 spinner 残留（die/失败路径）----
V2817_DIE="$(run_v289_pty progressdie '')"
V2817_FAIL="$(run_v289_pty progressfail '')"
# MARKER 之后不得再有运行中行（spinner 已停并清行）
V2817_DIE_TAIL="${V2817_DIE##*MARKER}"
V2817_FAIL_TAIL="${V2817_FAIL##*MARKER}"
if grep -q '运行中：创建测试' <<< "${V2817_DIE}" \
    && grep -q '模拟创建失败' <<< "${V2817_DIE}" \
    && ! grep -q '运行中' <<< "${V2817_DIE_TAIL}" \
    && grep -q 'RESULT:DONE' <<< "${V2817_DIE}"; then
    ok "v2.8.17 die退出子shell后spinner不残留"
else bad "v2.8.17 die残留: ${V2817_DIE}"; fi
if grep -q '运行中：失败等待' <<< "${V2817_FAIL}" \
    && ! grep -q '运行中' <<< "${V2817_FAIL_TAIL}" \
    && grep -q 'RESULT:DONE' <<< "${V2817_FAIL}"; then
    ok "v2.8.17 命令失败后spinner不残留"
else bad "v2.8.17 失败残留: ${V2817_FAIL}"; fi

# ---- v2.8.17 换 Token/选 zone 后 account id 自愈 ----
# 存量旧 account id + cf_ensure_tunnel 现取刷新（mock zone
# example.com 属 acct123）：旧值不得残留。
reset_cfg
CFG_FEATURES="ss2022,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_TUNNEL_ZONE="example.com"; CFG_TUNNEL_DOMAIN="tunheal.example.com"
CFG_TUNNEL_PREFIX="tunheal"; CFG_TUNNEL_NAME="HEAL-TEST"; CFG_TUNNEL_ID=""
CFG_CF_ACCOUNT_ID="stale-old-account"
CFG_TOKEN="test-token-dummy"
CF_ZONES_JSON="[]"; cf_list_zones >/dev/null
CF_JOURNAL_FILE="${TMP}/v2817-journal.jsonl"; : > "${CF_JOURNAL_FILE}"
if cf_ensure_tunnel >"${TMP}/v2817-heal.log" 2>&1 \
    && [ "${CFG_CF_ACCOUNT_ID}" = "acct123" ] && [ -n "${CFG_TUNNEL_ID}" ]; then
    ok "v2.8.17 存量旧account增Tunnel现取自愈"
else bad "v2.8.17 account自愈: acct=${CFG_CF_ACCOUNT_ID} $(cat "${TMP}/v2817-heal.log")"; fi
# 换 Token（Tunnel 未启用）清存量 account id；选 zone 后重探
V2817_SETTOKEN="$(sed -n '/^cmd_set_token/,/^}/p' "${SCRIPT_DIR}/install.sh")"
V2817_ENABLE="$(sed -n '/^cmd_enable/,/^}/p' "${SCRIPT_DIR}/install.sh")"
if grep -q 'feature_enabled tunnel || CFG_CF_ACCOUNT_ID=""' <<< "${V2817_SETTOKEN}" \
    && grep -q '选的 zone 变了 account id 必须现取重探' <<< "${V2817_ENABLE}"; then
    ok "v2.8.17 换Token清account且选zone后重探"
else bad "v2.8.17 换Token/选zone account刷新"; fi
reset_cfg

# ---- v2.8.18 建 Tunnel 进度提示 + 探针账户可见性 ----
# 嵌套场景：cf_ensure_tunnel 外层运行中 0.3 秒可见（整段
# 约 1 秒），结束后 MARKER 后无残留。
V2818_NESTED="$(run_v289_pty progressnested '')"
V2818_NESTED_TAIL="${V2818_NESTED##*MARKER}"
if grep -q '运行中：创建/同步 Cloudflare Tunnel' <<< "${V2818_NESTED}" \
    && grep -q 'RESULT:DONE' <<< "${V2818_NESTED}" \
    && ! grep -q '运行中' <<< "${V2818_NESTED_TAIL}"; then
    ok "v2.8.18 建Tunnel嵌套进度可见且无残留"
else bad "v2.8.18 嵌套进度: ${V2818_NESTED}"; fi
# 探针三种账户列表情况：非空不含目标账户拦截；空列表与
# 查询失败不拦截（防误杀只有 Tunnel Edit 的 Token）。
reset_cfg
CFG_TOKEN="token-other-acct"; CF_MISSING_PERMISSIONS=""
if ! cf_probe_tunnel acct123 \
    && grep -q '可见账户列表不含该账户' <<< "${CF_MISSING_PERMISSIONS}"; then
    ok "v2.8.18 探针账户列表非空不含目标拦截"
else bad "v2.8.18 探针拦截: ${CF_MISSING_PERMISSIONS}"; fi
CFG_TOKEN="token-no-acct-list"
if cf_probe_tunnel acct123; then
    ok "v2.8.18 探针账户列表为空不拦截"
else bad "v2.8.18 探针空列表误杀"; fi
CFG_TOKEN="token-acct-list-fail"
if cf_probe_tunnel acct123; then
    ok "v2.8.18 探针账户列表查询失败不拦截"
else bad "v2.8.18 探针查询失败误杀"; fi
CFG_TOKEN="test-token-dummy"
if cf_probe_tunnel acct123; then
    ok "v2.8.18 探针正常Token通过"
else bad "v2.8.18 探针正常Token误杀"; fi
reset_cfg
# 出站管理选出站箭头选择：↓ 回车选第二个，标签含类型摘要；
# 删除打勾多选两个；q 取消。
V2818_OBSEL="$(run_v289_pty outboundselect '\033[B\r')"
V2818_OBMULTI="$(run_v289_pty outboundmulti ' \033[B \r')"
V2818_OBQ="$(run_v289_pty outboundselect 'q')"
if grep -q 'RESULT:relay-b' <<< "${V2818_OBSEL}" \
    && grep -q 'relay-a（socks' <<< "${V2818_OBSEL}" \
    && grep -q 'RESULT:relay-a relay-b' <<< "${V2818_OBMULTI}" \
    && grep -q 'RESULT:CANCEL' <<< "${V2818_OBQ}"; then
    ok "v2.8.18 出站箭头单选与删除打勾多选"
else bad "v2.8.18 出站选择: sel=${V2818_OBSEL} multi=${V2818_OBMULTI} q=${V2818_OBQ}"; fi
# 非 tty 编号回退：单选输 2、多选输 1,2
OUTBOUNDS_DIR="${TMP}/v2818-outbounds"
printf '2\n' > "${TMP}/v2818-ob-in"
if prompt_outbound_select '选择要改绑定的出站:' <"${TMP}/v2818-ob-in" 2>/dev/null \
    && [ "${OUTBOUND_SELECT_NAME}" = "relay-b" ]; then
    ok "v2.8.18 出站单选非tty编号回退"
else bad "v2.8.18 出站单选回退: ${OUTBOUND_SELECT_NAME:-}"; fi
printf '1,2\n' > "${TMP}/v2818-ob-in2"
if prompt_outbound_multi '选择要删除的出站:' <"${TMP}/v2818-ob-in2" 2>/dev/null \
    && [ "${OUTBOUND_SELECT_NAMES}" = "relay-a relay-b" ]; then
    ok "v2.8.18 出站删除多选非tty编号回退"
else bad "v2.8.18 出站多选回退: ${OUTBOUND_SELECT_NAMES:-}"; fi
# direct 强绑定说明文案已删（界面与 README）
if ! grep -q 'direct 始终绑全部协议' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '不可删，始终绑' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '输入出站名' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q '绑全部协议' "${SCRIPT_DIR}/README.md"; then
    ok "v2.8.18 direct强绑定说明已删且不再打字选出站"
else bad "v2.8.18 direct文案/打字选出站残留"; fi
reset_cfg

# ---- v2.8.19 Tunnel 第三主域名重探 + 跨账户换域名删旧隧道 ----
# 问题1：已有 CFG_ZONE=example.com、CFG_CAMO_ZONE=example.org，
# enable tunnel 交互改选第 3 个主域名 example.net（Token 对其
# 缺 DNS Edit）：确认前拦截，不得拖到建 CNAME。
: > "${TMP}/v2819-empty.env"
cat > "${TMP}/v2819-enable-pty.sh" <<EOF
#!/usr/bin/env bash
source "${SCRIPT_DIR}/install.sh"
require_installed() {
    reset_cfg
    CFG_FEATURES="ss2022,camo"; CFG_ZONE="example.com"
    CFG_CAMO_ZONE="example.org"; CFG_SEPARATE_CAMO_ZONE=1
    CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.example.org"
    CFG_TOKEN="token-zone789-no-dns"; CFG_SS_PORT=34567
}
ASSUME_YES=0 SINGBOX_ENV_FILE="${TMP}/v2819-empty.env" cmd_enable tunnel
EOF
chmod +x "${TMP}/v2819-enable-pty.sh"
V2819_ENABLE_OUT="$(printf '3\n\n\n' | script -qec "bash ${TMP}/v2819-enable-pty.sh" /dev/null 2>&1)"
if grep -q 'Tunnel 主域名 example.net 权限不足' <<< "${V2819_ENABLE_OUT}" \
    && grep -q 'Zone DNS Edit' <<< "${V2819_ENABLE_OUT}" \
    && ! grep -q '确认启用功能 tunnel' <<< "${V2819_ENABLE_OUT}"; then
    ok "v2.8.19 enable tunnel改选第三主域名重探DNS权限确认前拦截"
else bad "v2.8.19 第三主域名重探: ${V2819_ENABLE_OUT}"; fi
# 问题2：跨账户换域名。旧隧道在 acct123/example.com，
# set-domain tunnel 到 example.net（acct456）：新隧道建在
# acct456 并生效后，旧账户旧隧道与旧 CNAME 都删。
reset_cfg
CFG_FEATURES="tunnel,camo"; CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.example.com"
CFG_TOKEN="test-token-dummy"; CFG_TUNNEL_NAME="XACCT-TEST"
CFG_TUNNEL_PREFIX="tunx"; CFG_TUNNEL_DOMAIN="tunx.example.com"
CFG_TUNNEL_ZONE="example.com"; CFG_TUNNEL_PATH="/tunnelsecret"
CFG_TUNNEL_ID=""; CFG_CF_ACCOUNT_ID=""; CFG_TUNNEL_ZONE_ID=""
CF_ZONES_JSON="[]"; cf_list_zones >/dev/null
gen_credentials direct all
mkdir -p "${ETC_DIR}" "$(dirname "${CLOUDFLARED_BIN}")"
printf '#!/bin/sh\necho "cloudflared version 2026.1.0 (built test)"\n' > "${CLOUDFLARED_BIN}"
chmod +x "${CLOUDFLARED_BIN}"
CF_JOURNAL_FILE="${TMP}/v2819-journal.jsonl"; : > "${CF_JOURNAL_FILE}"
cf_ensure_tunnel >"${TMP}/v2819-ensure-old.log" 2>&1
V2819_OLD_ID="${CFG_TUNNEL_ID}"
write_env_file
V2819_XACCT_OUT="$(
    systemctl() { return 0; }
    offer_test_nodes() { :; }
    ASSUME_YES=1 cmd_set_tunnel_domain tunxnew example.net 2>&1
)"
V2819_XACCT_OK=0
python3 - "${TMP}/cf-state.json" "${V2819_OLD_ID}" <<'PYEOF' && V2819_XACCT_OK=1
import json, sys
st = json.load(open(sys.argv[1])); old_id = sys.argv[2]
old = [t for t in st["tunnels"] if t["id"] == old_id]
assert old and old[0].get("deleted_at"), old
new = [t for t in st["tunnels"] if t.get("account") == "acct456"
       and not t.get("deleted_at") and t["name"] == "XACCT-TEST"]
assert len(new) == 1, new
assert new[0]["config"]["ingress"][0]["hostname"] == "tunxnew.example.net", new
rec = [r for r in st["records"] if r["type"] == "CNAME"
       and r["name"] == "tunxnew.example.net"]
assert len(rec) == 1 and rec[0]["zone_id"] == "zone789" \
    and rec[0]["content"] == f"{new[0]['id']}.cfargotunnel.com", rec
assert not [r for r in st["records"] if r["name"] == "tunx.example.com"]
PYEOF
if [ "${V2819_XACCT_OK}" = "1" ] \
    && grep -q '已删除旧账户 acct123 的旧 Tunnel XACCT-TEST' <<< "${V2819_XACCT_OUT}" \
    && grep -q '^CF_ACCOUNT_ID=acct456$' "${ETC_DIR}/env"; then
    ok "v2.8.19 跨账户换Tunnel域名新隧道生效后删旧隧道"
else bad "v2.8.19 跨账户换域名: ${V2819_XACCT_OUT}"; fi
# 跨账户回滚：新隧道建好后 finish 失败，旧隧道/旧 CNAME
# 必须保留可用，新隧道/新 CNAME 被补偿删除。
read_env_file
CFG_TUNNEL_PREFIX="tunxnew"; CFG_TUNNEL_DOMAIN="tunxnew.example.net"
CFG_TUNNEL_ZONE="example.net"
V2819_OLD2_ID="${CFG_TUNNEL_ID}"
V2819_RB_OUT="$(
    systemctl() { return 0; }
    offer_test_nodes() { :; }
    finish_change() { die "模拟 finish 失败"; }
    TMP_DIR=""; TMP_OWNER_PID=""
    ASSUME_YES=1 cmd_set_tunnel_domain tunxback example.com 2>&1
)"
V2819_RB_OK=0
python3 - "${TMP}/cf-state.json" "${V2819_OLD2_ID}" <<'PYEOF' && V2819_RB_OK=1
import json, sys
st = json.load(open(sys.argv[1])); old_id = sys.argv[2]
old = [t for t in st["tunnels"] if t["id"] == old_id]
assert old and not old[0].get("deleted_at"), old
assert old[0]["config"]["ingress"][0]["hostname"] == "tunxnew.example.net", old
assert [r for r in st["records"] if r["name"] == "tunxnew.example.net"
        and r["type"] == "CNAME"], st["records"]
assert not [r for r in st["records"] if r["name"] == "tunxback.example.com"]
new = [t for t in st["tunnels"] if t.get("account") == "acct123"
       and not t.get("deleted_at") and t["name"] == "XACCT-TEST"]
assert not new, new
PYEOF
if [ "${V2819_RB_OK}" = "1" ]; then
    ok "v2.8.19 跨账户换域名回滚保留旧隧道删新隧道"
else bad "v2.8.19 跨账户回滚: ${V2819_RB_OUT}"; fi
# 删旧隧道失败：新隧道已生效不回滚，明确警告手动删。
read_env_file
CFG_TUNNEL_PREFIX="tunxnew"; CFG_TUNNEL_DOMAIN="tunxnew.example.net"
CFG_TUNNEL_ZONE="example.net"; CFG_CF_ACCOUNT_ID="acct456"
V2819_DELFAIL_OUT="$(
    systemctl() { return 0; }
    offer_test_nodes() { :; }
    cf_tunnel_delete_api() { return 1; }
    ASSUME_YES=1 cmd_set_tunnel_domain tunxfinal example.com 2>&1
)"
V2819_DELFAIL_OK=0
python3 - "${TMP}/cf-state.json" "${V2819_OLD2_ID}" <<'PYEOF' && V2819_DELFAIL_OK=1
import json, sys
st = json.load(open(sys.argv[1])); old_id = sys.argv[2]
old = [t for t in st["tunnels"] if t["id"] == old_id]
assert old and not old[0].get("deleted_at"), old
new = [t for t in st["tunnels"] if t.get("account") == "acct123"
       and not t.get("deleted_at") and t["name"] == "XACCT-TEST"]
assert len(new) == 1 \
    and new[0]["config"]["ingress"][0]["hostname"] == "tunxfinal.example.com", new
PYEOF
if [ "${V2819_DELFAIL_OK}" = "1" ] \
    && grep -q '旧 Tunnel XACCT-TEST.*删除失败，新隧道已生效不受影响' <<< "${V2819_DELFAIL_OUT}" \
    && grep -q '手动删除该隧道' <<< "${V2819_DELFAIL_OUT}" \
    && grep -q 'tunnel 域名已更新为 tunxfinal.example.com' <<< "${V2819_DELFAIL_OUT}"; then
    ok "v2.8.19 删旧隧道失败警告手动删且不回滚新隧道"
else bad "v2.8.19 删旧失败: ${V2819_DELFAIL_OUT}"; fi
reset_cfg

# ---- 审计批1（高优先1-5）----
# 1) 粘贴 JSON 注入 curl 配置：server/handshake.server
# 含换行等控制字符或非法主机字符，校验阶段拒绝（--yes
# 也不放行）；curl 路径含控制字符直接拒绝且不调用 curl。
printf '%s' '{"type":"socks","tag":"x","server":"203.0.113.1\noutput = \"/tmp/pwn\"","server_port":1080}' \
    > "${TMP}/aud1-inj.json"
if (ASSUME_YES=1 validate_outbound_json "${TMP}/aud1-inj.json") >/dev/null 2>&1; then
    bad "审计1 server换行注入应拒绝"
else ok "审计1 server换行注入curl配置拒绝"; fi
printf '%s' '{"type":"shadowtls","tag":"x","server":"203.0.113.1","server_port":443,"password":"p","handshake":{"server":"a.example.com\noutput=\"/tmp/pwn\"","server_port":443}}' \
    > "${TMP}/aud1-hs-inj.json"
printf '%s' '{"type":"socks","tag":"x","server":"bad host.example.com","server_port":1080}' \
    > "${TMP}/aud1-badhost.json"
if (ASSUME_YES=1 validate_outbound_json "${TMP}/aud1-hs-inj.json") >/dev/null 2>&1 \
    || (ASSUME_YES=1 validate_outbound_json "${TMP}/aud1-badhost.json") >/dev/null 2>&1; then
    bad "审计1 handshake.server注入/非法主机应拒绝"
else ok "审计1 handshake.server注入与非法主机字符拒绝"; fi
printf '%s' '{"type":"socks","tag":"x","server":"relay.example.invalid.","server_port":1080}' \
    > "${TMP}/aud1-ok.json"
printf '%s' '{"type":"socks","tag":"x","server":"[2001:db8::1]","server_port":1080}' \
    > "${TMP}/aud1-ok6.json"
if (ASSUME_YES=1 validate_outbound_json "${TMP}/aud1-ok.json") >/dev/null 2>&1 \
    && (ASSUME_YES=1 validate_outbound_json "${TMP}/aud1-ok6.json") >/dev/null 2>&1; then
    ok "审计1 合法尾点域名与方括号IPv6 server通过"
else bad "审计1 合法server误拒"; fi
rm -f "${TMP}/aud1-curl-called"
AUD1_ESC="$(curl_proxy_config_escape "$(printf 'a"b\\c\nd')")"
if ( curl() { : > "${TMP}/aud1-curl-called"; printf '203.0.113.1'; }
     curl_via_proxy_ip socks 203.0.113.1 1080 user \
         "$(printf 'p\noutput=\"/tmp/pwn\"')" ) >/dev/null 2>&1; then
    bad "审计1 curl密码换行应拒绝"
elif [ -e "${TMP}/aud1-curl-called" ]; then
    bad "审计1 curl控制字符不应调用curl"
else
    case "${AUD1_ESC}" in
        *$'\n'*) bad "审计1 curl转义残留真实换行: ${AUD1_ESC}" ;;
        *'\n'*) ok "审计1 curl含控制字符拒绝且转义无真实换行" ;;
        *) bad "审计1 curl转义缺失: ${AUD1_ESC}" ;;
    esac
fi

# 2) JSON server 私网绕过：尾点/方括号/%zone/单标签解析
AUD1_DANGER_OK=1
for AUD1_HOST in 'localhost.' 'foo.local.' 'metadata.google.internal.' \
    'fe80::1%eth0' '127.0.0.1.' '[::1]'; do
    jq -cn --arg s "${AUD1_HOST}" \
        '{type:"socks",tag:"x",server:$s,server_port:1080}' \
        > "${TMP}/aud1-danger.json"
    [ -n "$(outbound_json_dangers "${TMP}/aud1-danger.json")" ] \
        || AUD1_DANGER_OK=0
done
if [ "${AUD1_DANGER_OK}" -eq 1 ]; then
    ok "审计2 尾点内网域名/尾点私网IP/%zone链路本地报危险"
else bad "审计2 私网绕过形式漏报"; fi
jq -cn '{type:"socks",tag:"x",server:"router",server_port:1080}' \
    > "${TMP}/aud1-router.json"
AUD1_ROUTER_PRIV="$(
    getent() { printf '192.168.1.1 STREAM router\n'; }
    outbound_json_dangers "${TMP}/aud1-router.json")"
if [ -n "${AUD1_ROUTER_PRIV}" ]; then
    ok "审计2 单标签router解析到私网报危险"
else bad "审计2 单标签router私网漏报"; fi
AUD1_ROUTER_PUB="$(
    getent() { printf '203.0.113.9 STREAM router\n'; }
    outbound_json_dangers "${TMP}/aud1-router.json")"
if [ -z "${AUD1_ROUTER_PUB}" ]; then
    ok "审计2 单标签解析公网不误报"
else bad "审计2 单标签公网误报: ${AUD1_ROUTER_PUB}"; fi

# 3) 菜单删协议 purge 失败被吞：逐文件收集错误处理完
# 再返回；cmd_disable 检查并整体回滚（旧凭据不残留复活，
# 功能未被删除）。
AUD1_CRED="${TMP}/aud1-creds"; mkdir -p "${AUD1_CRED}"
printf '{broken' > "${AUD1_CRED}/aaa.json"
printf '{"uuid":"old-direct","bindings":"all"}\n' > "${AUD1_CRED}/direct.json"
printf '{"uuid":"old-zzz","bindings":"reality,anytls"}\n' > "${AUD1_CRED}/zzz.json"
( CREDENTIALS_DIR="${AUD1_CRED}"; purge_feature_credentials reality ) \
    >/dev/null 2>&1
AUD1_PURGE_RC=$?
if [ "${AUD1_PURGE_RC}" -ne 0 ] \
    && [ -z "$(jq -r .uuid "${AUD1_CRED}/direct.json")" ] \
    && [ -z "$(jq -r .uuid "${AUD1_CRED}/zzz.json")" ] \
    && [ "$(jq -r .bindings "${AUD1_CRED}/zzz.json")" = "anytls" ] \
    && [ ! -e "${AUD1_CRED}/aaa.json.tmp" ] \
    && [ ! -e "${AUD1_CRED}/direct.json.tmp" ]; then
    ok "审计3 purge损坏文件收集错误且其余文件照常清理"
else bad "审计3 purge收集错误: rc=${AUD1_PURGE_RC}"; fi
reset_cfg
CFG_FEATURES="reality,ss2022,camo"; CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com"; CFG_CAMO_PREFIX="www"
CFG_CAMO_DOMAIN="www.example.com"; CFG_REALITY_TARGET="www.debian.org"
CFG_SS_PORT=34568; CFG_SS_SERVER_PSK="YXVkMXNlcnZlcnBzaw=="
gen_credentials direct all
AUD1_OLD_SS="$(cred_field direct ss_user_psk)"
write_env_file
printf '{broken' > "${CREDENTIALS_DIR}/aaa-corrupt.json"
if ( systemctl() { return 0; }
     ASSUME_YES=1 cmd_disable ss2022 ) >"${TMP}/aud1-disable.log" 2>&1; then
    bad "审计3 凭据损坏时cmd_disable应失败回滚"
else
    read_env_file
    if feature_enabled ss2022 \
        && [ "$(cred_field direct ss_user_psk)" = "${AUD1_OLD_SS}" ] \
        && [ -n "${AUD1_OLD_SS}" ] \
        && grep -q '清理凭据失败' "${TMP}/aud1-disable.log" \
        && grep -q '已回滚' "${TMP}/aud1-disable.log" \
        && [ ! -e "${CREDENTIALS_DIR}/aaa-corrupt.json.tmp" ] \
        && [ ! -e "${CREDENTIALS_DIR}/direct.json.tmp" ]; then
        ok "审计3 cmd_disable purge失败回滚且旧凭据完整保留"
    else bad "审计3 cmd_disable回滚: feat=${CFG_FEATURES} log=$(cat "${TMP}/aud1-disable.log")"; fi
fi
rm -f "${CREDENTIALS_DIR}/aaa-corrupt.json"
reset_cfg

# 4) env/nodes/凭据写失败不发布截断：生产者失败删 tmp
# 返回 1，旧文件原样保留。
AUD1_ENV_SUM="$(sha256sum "${ENV_PATH}" | awk '{print $1}')"
if ( b64_encode() { printf 'partial'; return 1; }; write_env_file ) \
        >/dev/null 2>&1; then
    bad "审计4 write_env_file生产者失败应返回1"
elif [ "$(sha256sum "${ENV_PATH}" | awk '{print $1}')" = "${AUD1_ENV_SUM}" ] \
    && [ ! -e "${ENV_PATH}.tmp" ]; then
    ok "审计4 write_env_file失败保留旧状态且无tmp残留"
else bad "审计4 write_env_file失败发布截断"; fi
printf 'old-nodes\n' > "${NODES_PATH}"
if ( print_client_info() { printf 'partial'; return 1; }
     save_client_info ) >/dev/null 2>&1; then
    bad "审计4 save_client_info生产者失败应返回1"
elif [ "$(cat "${NODES_PATH}")" = "old-nodes" ] \
    && [ ! -e "${NODES_PATH}.tmp" ]; then
    ok "审计4 save_client_info失败保留旧nodes且无tmp残留"
else bad "审计4 save_client_info失败发布截断"; fi
AUD1_CRED2="${TMP}/aud1-creds2"; mkdir -p "${AUD1_CRED2}"
printf '{"uuid":"old-relay","bindings":"none"}\n' > "${AUD1_CRED2}/relay.json"
if ( CREDENTIALS_DIR="${AUD1_CRED2}"
     jq() { printf 'partial'; return 1; }
     gen_credentials relay none ) >/dev/null 2>&1; then
    bad "审计4 gen_credentials生产者失败应返回1"
elif grep -q 'old-relay' "${AUD1_CRED2}/relay.json" \
    && [ ! -e "${AUD1_CRED2}/relay.json.tmp" ]; then
    ok "审计4 gen_credentials失败保留旧凭据且无tmp残留"
else bad "审计4 gen_credentials失败发布截断"; fi
if ( CREDENTIALS_DIR="${AUD1_CRED2}"
     jq() { printf 'partial'; return 1; }
     reset_credential_fields relay reality ) >/dev/null 2>&1; then
    bad "审计4 reset_credential_fields生产者失败应返回1"
elif grep -q 'old-relay' "${AUD1_CRED2}/relay.json" \
    && [ ! -e "${AUD1_CRED2}/relay.json.tmp" ]; then
    ok "审计4 reset_credential_fields失败保留旧凭据且无tmp残留"
else bad "审计4 reset_credential_fields失败发布截断"; fi
AUD1_WG_PRIV="$(openssl rand -base64 32 | tr -d '\n')"
AUD1_WG_PEER="$(openssl rand -base64 32 | tr -d '\n')"
jq -cn --arg priv "${AUD1_WG_PRIV}" --arg peer "${AUD1_WG_PEER}" \
    '{mode:"free",private_key:$priv,peer_public_key:$peer,
      endpoint_address:"engage.cloudflareclient.com",endpoint_port:2408,
      addresses:["172.16.0.2/32"],reserved:[1,2,3],mtu:1280}' \
    > "${TMP}/aud1-warp-src.json"
printf 'old-warp-cred\n' > "${WARP_CRED_PATH}"
if ( jq() {
         if [ "$1" = "-c" ]; then printf 'partial'; return 1; fi
         command jq "$@"
     }
     warp_write_cred "${TMP}/aud1-warp-src.json" ) >/dev/null 2>&1; then
    bad "审计4 warp_write_cred生产者失败应返回1"
elif [ "$(cat "${WARP_CRED_PATH}")" = "old-warp-cred" ] \
    && [ ! -e "${WARP_CRED_PATH}.tmp" ]; then
    ok "审计4 warp_write_cred失败保留旧凭据且无tmp残留"
else bad "审计4 warp_write_cred失败发布截断"; fi

# 5) config/nginx.conf 原子写：mktemp -> check -> mv，
# 校验/生成失败旧配置原样保留、无 tmp 残留。
printf 'old-config\n' > "${CONFIG_PATH}"
printf '#!/bin/sh\nexit 1\n' > "${TMP}/aud1-bin-fail"
chmod +x "${TMP}/aud1-bin-fail"
if ( BIN_PATH="${TMP}/aud1-bin-fail"
     write_singbox_config() { printf '{"new":true}\n' > "$1"; }
     publish_singbox_config ) >/dev/null 2>&1; then
    bad "审计5 sing-box check失败应拒绝发布"
elif [ "$(cat "${CONFIG_PATH}")" = "old-config" ] \
    && ! compgen -G "${ETC_DIR}/.config-publish.*" >/dev/null; then
    ok "审计5 config校验失败保留旧配置且无tmp残留"
else bad "审计5 config校验失败发布截断"; fi
printf '#!/bin/sh\nexit 0\n' > "${TMP}/aud1-bin-ok"
chmod +x "${TMP}/aud1-bin-ok"
if ( BIN_PATH="${TMP}/aud1-bin-ok"
     write_singbox_config() { printf '{"new":true}\n' > "$1"; }
     publish_singbox_config ) >/dev/null 2>&1 \
    && grep -q '"new":true' "${CONFIG_PATH}" \
    && [ "$(stat -c '%a' "${CONFIG_PATH}")" = "600" ]; then
    ok "审计5 config校验通过原子发布且权限600"
else bad "审计5 config原子发布成功路径"; fi
printf 'old-nginx\n' > "${NGINX_CONF}"
if ( write_nginx_config() { printf 'partial' > "$1"; return 1; }
     publish_nginx_config ) >/dev/null 2>&1; then
    bad "审计5 nginx生成失败应拒绝发布"
elif [ "$(cat "${NGINX_CONF}")" = "old-nginx" ] \
    && ! compgen -G "${ETC_DIR}/.nginx-publish.*" >/dev/null; then
    ok "审计5 nginx生成失败保留旧配置且无tmp残留"
else bad "审计5 nginx生成失败发布截断"; fi
if ( write_nginx_config() { printf 'this is not nginx;\n' > "$1"; }
     publish_nginx_config ) >/dev/null 2>&1; then
    bad "审计5 nginx -t失败应拒绝发布"
elif [ "$(cat "${NGINX_CONF}")" = "old-nginx" ] \
    && ! compgen -G "${ETC_DIR}/.nginx-publish.*" >/dev/null; then
    ok "审计5 nginx校验失败保留旧配置且无tmp残留"
else bad "审计5 nginx校验失败发布截断"; fi
if ( write_nginx_config() {
         printf 'error_log %s;\npid %s;\nevents { worker_connections 64; }\n' \
             "${TMP}/aud1-nginx-error.log" "${TMP}/aud1-nginx.pid" > "$1"
     }
     publish_nginx_config ) >/dev/null 2>&1 \
    && grep -q 'worker_connections' "${NGINX_CONF}" \
    && [ "$(stat -c '%a' "${NGINX_CONF}")" = "644" ]; then
    ok "审计5 nginx校验通过原子发布且权限644"
else bad "审计5 nginx原子发布成功路径"; fi
if grep -q 'publish_singbox_config' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'publish_nginx_config' "${SCRIPT_DIR}/install.sh" \
    && ! grep -q 'write_singbox_config "${CONFIG_PATH}"' \
        "${SCRIPT_DIR}/install.sh" \
    && ! grep -q 'write_nginx_config "${NGINX_CONF}"' \
        "${SCRIPT_DIR}/install.sh"; then
    ok "审计5 finish/install均走原子发布不再原地覆写"
else bad "审计5 仍有原地覆写配置路径"; fi
reset_cfg

# ---- 审计批2（中6-12）----
# 6) base64 字段损坏：读严格校验报错、拒绝写回覆盖
AUD2_ENV_BAK="${TMP}/aud2-env.bak"
cp "${ENV_PATH}" "${AUD2_ENV_BAK}" 2>/dev/null || : > "${AUD2_ENV_BAK}"
reset_cfg
CFG_FEATURES="ss2022,camo"; CFG_ZONE="example.com"
CFG_CAMO_ZONE="example.com"; CFG_CAMO_PREFIX="www"
CFG_CAMO_DOMAIN="www.example.com"
CFG_HY2_OBFS_PASSWORD="aud2-secret-value"
write_env_file
AUD2_GOOD_SUM="$(sha256sum "${ENV_PATH}" | awk '{print $1}')"
read_env_file
[ "${CFG_HY2_OBFS_PASSWORD}" = "aud2-secret-value" ] \
    && ok "审计6 合法b64字段往返" || bad "审计6 合法b64往返"
sed -i 's|^HY2_OBFS_PASSWORD_B64=.*|HY2_OBFS_PASSWORD_B64=!!!not-base64!!!|' \
    "${ENV_PATH}"
AUD2_CORRUPT_SUM="$(sha256sum "${ENV_PATH}" | awk '{print $1}')"
if (read_env_file) >"${TMP}/aud2-read.log" 2>&1; then
    bad "审计6 b64损坏读应报错"
elif grep -q 'HY2_OBFS_PASSWORD_B64.*base64 已损坏' "${TMP}/aud2-read.log" \
    && ! grep -q 'not-base64' "${TMP}/aud2-read.log"; then
    ok "审计6 b64损坏读报错且不回显损坏值"
else bad "审计6 b64损坏读: $(cat "${TMP}/aud2-read.log")"; fi
if (read_env_file soft) >/dev/null 2>&1; then
    bad "审计6 b64损坏soft读应返回1"
else ok "审计6 b64损坏soft读返回1不die菜单"; fi
if (read_env_file uninstall) >"${TMP}/aud2-uninst.log" 2>&1 \
    && grep -q '卸载容错继续' "${TMP}/aud2-uninst.log"; then
    ok "审计6 b64损坏卸载容错继续"
else bad "审计6 卸载容错: $(cat "${TMP}/aud2-uninst.log")"; fi
# 内存标记与磁盘扫描两条写回路径都拒绝，旧文件不变
if (read_env_file uninstall >/dev/null 2>&1; write_env_file) \
        >/dev/null 2>&1; then
    bad "审计6 损坏后写回覆盖应拒绝"
elif [ "$(sha256sum "${ENV_PATH}" | awk '{print $1}')" \
        != "${AUD2_CORRUPT_SUM}" ]; then
    bad "审计6 写回拒绝但文件已变"
else ok "审计6 损坏标记拒绝写回且旧文件不变"; fi
if (reset_cfg; write_env_file) >/dev/null 2>&1; then
    bad "审计6 磁盘损坏b64写回覆盖应拒绝"
elif [ "$(sha256sum "${ENV_PATH}" | awk '{print $1}')" \
        = "${AUD2_CORRUPT_SUM}" ]; then
    ok "审计6 磁盘扫描拒绝写回覆盖损坏状态"
else bad "审计6 磁盘扫描写回文件已变"; fi
cp "${AUD2_ENV_BAK}" "${ENV_PATH}"
reset_cfg

# 7) 裸格式危险确认前不真连探测：先validate后探测
rm -f "${TMP}/aud2-probed"
if ( DANGER_CONFIRMED_HASHES=" "; ASSUME_YES=0
     outbound_probe_proxy_type() { : > "${TMP}/aud2-probed"; printf 'socks'; }
     parse_outbound_link "192.168.1.1:1080:u:p" "${TMP}/aud2-bare.json" \
         </dev/null ) >"${TMP}/aud2-bare.log" 2>&1; then
    bad "审计7 裸格式私网未确认应拒绝"
elif [ -e "${TMP}/aud2-probed" ]; then
    bad "审计7 危险确认前已真连探测"
elif grep -q '真连探测前须确认' "${TMP}/aud2-bare.log"; then
    ok "审计7 裸格式私网确认前不探测"
else bad "审计7 裸格式私网: $(cat "${TMP}/aud2-bare.log")"; fi
AUD2_BARE_YES="$(
    DANGER_CONFIRMED_HASHES=" "; ASSUME_YES=1
    outbound_probe_proxy_type() { printf 'socks'; }
    parse_outbound_link "192.168.1.1:1080:u:p" "${TMP}/aud2-bare.json" \
        >/dev/null 2>&1 && printf 'parsed '
    ASSUME_YES=0
    validate_outbound_json "${TMP}/aud2-bare.json" </dev/null >/dev/null 2>&1 \
        && printf 'validated'
)"
[ "${AUD2_BARE_YES}" = "parsed validated" ] \
    && ok "审计7 裸格式--yes确认后探测且不重复确认" \
    || bad "审计7 裸格式确认后: ${AUD2_BARE_YES}"

# 8) UUID/method/Reality参数/headers校验
AUD2_U="123e4567-e89b-12d3-a456-426614174000"
if parse_outbound_link "vless://not-a-uuid@203.0.113.5:443?security=tls&sni=e.com" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1 \
    || parse_outbound_link "tuic://bad:pw@203.0.113.9:443?sni=e.com" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1 \
    || parse_outbound_link "ss://rc4-md5:pw@203.0.113.5:8388" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1; then
    bad "审计8 坏uuid/ss method应拒绝"
else ok "审计8 链接uuid与ss method白名单拒绝"; fi
parse_outbound_link \
    "vless://123E4567E89B12D3A456426614174000@203.0.113.5:443?security=tls&sni=e.com" \
    "${TMP}/aud2-uuid.json" >/dev/null 2>&1 \
    && [ "$(jq -r .uuid "${TMP}/aud2-uuid.json")" = "${AUD2_U}" ] \
    && ok "审计8 UUID大写无连字符规范化" || bad "审计8 UUID规范化"
if parse_outbound_link \
        "vless://${AUD2_U}@203.0.113.5:443?security=reality&sni=e.com&pbk=short&sid=abcd" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1 \
    || parse_outbound_link \
        "vless://${AUD2_U}@203.0.113.5:443?security=reality&sni=e.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=xyz" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1 \
    || parse_outbound_link \
        "vless://${AUD2_U}@203.0.113.5:443?security=tls&sni=e.com&fp=bogusfp" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1; then
    bad "审计8 坏pbk/sid/fp应拒绝"
else ok "审计8 Reality pbk/sid与fp校验拒绝"; fi
if parse_outbound_link \
        "trojan://pw@203.0.113.7:443?sni=e.com&type=ws&path=%2Fws&host=e.com%0d%0aX-Evil:%201" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1; then
    bad "审计8 headers CRLF应拒绝"
else ok "审计8 链接host头CRLF注入拒绝"; fi
printf '%s' '{"type":"vless","server":"203.0.113.1","server_port":443,"uuid":"123e4567-e89b-12d3-a456-426614174000","transport":{"type":"ws","headers":{"Host":"a.example.com\r\nX-Evil: 1"}}}' \
    > "${TMP}/aud2-hdr.json"
if (ASSUME_YES=1 validate_outbound_json "${TMP}/aud2-hdr.json") \
        >/dev/null 2>&1; then
    bad "审计8 JSON headers CRLF应拒绝"
else ok "审计8 JSON headers CRLF拒绝"; fi

# 9) vmess/ss旧式标准base64含/不截断（只剥?query）
parse_outbound_link \
    "vmess://eyJ2IjogIjIiLCAicHMiOiAiPz8/Vk0iLCAiYWRkIjogIjIwMy4wLjExMy42IiwgInBvcnQiOiAiNDQzIiwgImlkIjogIjEyM2U0NTY3LWU4OWItMTJkMy1hNDU2LTQyNjYxNDE3NDAwMCIsICJhaWQiOiAiMCIsICJuZXQiOiAidGNwIiwgInRscyI6ICJ0bHMiLCAic25pIjogImUuY29tIn0=" \
    "${TMP}/aud2-vmess-slash.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.server + " " + .uuid' "${TMP}/aud2-vmess-slash.json")" \
         = "203.0.113.6 ${AUD2_U}" ] \
    && ok "审计9 vmess标准base64含斜杠不截断" \
    || bad "审计9 vmess含斜杠解析"
parse_outbound_link \
    "ss://YWVzLTI1Ni1nY206Pz8/cHdAMjAzLjAuMTEzLjU6ODM4OA==#old" \
    "${TMP}/aud2-ss-slash.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.method + " " + .server' "${TMP}/aud2-ss-slash.json")" \
         = "aes-256-gcm 203.0.113.5" ] \
    && ok "审计9 ss旧式标准base64含斜杠不截断" \
    || bad "审计9 ss旧式含斜杠解析"
if parse_outbound_link \
        "ss://YWVzLTI1Ni1nY206Pz8/cHdAMjAzLjAuMTEzLjU6ODM4OA==?plugin=obfs-local" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1; then
    bad "审计9 ss旧式query plugin应拒绝"
else ok "审计9 ss旧式只剥query且plugin仍拒绝"; fi

# 10) query键大小写/重复/未知关键参数
parse_outbound_link \
    "vless://${AUD2_U}@203.0.113.5:443?Security=REALITY&SNI=www.microsoft.com&FP=Chrome&PBK=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&SID=ABCD" \
    "${TMP}/aud2-case.json" >/dev/null 2>&1 \
    && [ "$(jq -r '.tls.server_name + " " + .tls.utls.fingerprint + " " + .tls.reality.short_id' \
            "${TMP}/aud2-case.json")" = "www.microsoft.com chrome abcd" ] \
    && ok "审计10 query键大小写不敏感" || bad "审计10 query大小写"
if parse_outbound_link \
        "trojan://pw@203.0.113.7:443?sni=a.example.com&SNI=b.example.com" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1 \
    || parse_outbound_link \
        "trojan://pw@203.0.113.7:443?sni=a.example.com&serverName=b.example.com" \
        "${TMP}/aud2-x.json" >/dev/null 2>&1; then
    bad "审计10 query重复/别名冲突应拒绝"
else ok "审计10 query重复键与别名冲突拒绝"; fi
AUD2_WARN_OUT="$(
    parse_outbound_link \
        "hysteria2://pw@203.0.113.8:443?sni=e.com&mport=20000-30000" \
        "${TMP}/aud2-mport.json" 2>&1
    parse_outbound_link \
        "vless://${AUD2_U}@203.0.113.5:443?security=reality&sni=e.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&spx=%2Fpath" \
        "${TMP}/aud2-spx.json" 2>&1
)"
if grep -q '参数 mport 本脚本不支持' <<< "${AUD2_WARN_OUT}" \
    && grep -q '参数 spx 本脚本不支持' <<< "${AUD2_WARN_OUT}" \
    && [ "$(jq -r .type "${TMP}/aud2-mport.json")" = "hysteria2" ]; then
    ok "审计10 mport/spx未知关键参数明示警告不静默降级"
else bad "审计10 mport/spx警告: ${AUD2_WARN_OUT}"; fi

# 11) JSON必填字段与TLS必需性
AUD2_JSON_OK=1
for AUD2_BAD_JSON in \
    '{"type":"trojan","server":"203.0.113.1","server_port":443,"password":"p"}' \
    '{"type":"anytls","server":"203.0.113.1","server_port":443,"password":"p","tls":{"enabled":false}}' \
    '{"type":"hysteria2","server":"203.0.113.1","server_port":443,"password":"p"}' \
    '{"type":"tuic","server":"203.0.113.1","server_port":443,"password":"p","tls":{"enabled":true}}' \
    '{"type":"tuic","server":"203.0.113.1","server_port":443,"uuid":"123e4567-e89b-12d3-a456-426614174000","password":"p"}' \
    '{"type":"shadowtls","server":"203.0.113.1","server_port":443,"password":"p"}' \
    '{"type":"ssh","server":"203.0.113.1","server_port":22}' \
    '{"type":"shadowsocks","server":"203.0.113.1","server_port":8388,"method":"aes-128-ctr","password":"p"}'; do
    printf '%s' "${AUD2_BAD_JSON}" > "${TMP}/aud2-bad.json"
    (ASSUME_YES=1 validate_outbound_json "${TMP}/aud2-bad.json") \
        >/dev/null 2>&1 && AUD2_JSON_OK=0
done
[ "${AUD2_JSON_OK}" -eq 1 ] \
    && ok "审计11 trojan/anytls/hy2/tuic无tls及必填缺失拒绝" \
    || bad "审计11 JSON必填/TLS必需性漏放"
printf '%s' '{"type":"trojan","server":"203.0.113.1","server_port":443,"password":"p","tls":{"enabled":true,"server_name":"e.example.com"}}' \
    > "${TMP}/aud2-good.json"
(ASSUME_YES=1 validate_outbound_json "${TMP}/aud2-good.json") \
        >/dev/null 2>&1 \
    && ok "审计11 合法trojan带tls通过" || bad "审计11 合法trojan误拒"

# 12) 危险字段误报/漏报
printf '%s' '{"type":"hysteria2","server":"203.0.113.8","server_port":443,"password":"p","tls":{"enabled":true},"obfs":{"type":"gecko","password":"x","min_packet_size":512,"max_packet_size":1200},"tcp_multi_path":true,"transport":{"type":"ws","path":"/ws","headers":{"x_path":"/a","detour":"h"}}}' \
    > "${TMP}/aud2-clean.json"
[ -z "$(outbound_json_dangers "${TMP}/aud2-clean.json")" ] \
    && ok "审计12 gecko/tcp_multi_path/headers x_path不误报" \
    || bad "审计12 误报: $(outbound_json_dangers "${TMP}/aud2-clean.json")"
printf '%s' '{"type":"trojan","server":"203.0.113.8","server_port":443,"password":"p","domain_strategy":"ipv4_only","tls":{"enabled":true,"disable_sni":true,"certificate_path":"/etc/passwd"},"multiplex":{"enabled":true,"brutal":{"enabled":true,"bogus":1}},"udp_over_tcp":{"enabled":true,"bogus2":1},"domain_resolver":{"server":"local","bogus3":1}}' \
    > "${TMP}/aud2-danger.json"
AUD2_DANGERS="$(outbound_json_dangers "${TMP}/aud2-danger.json")"
if grep -q 'certificate_path' <<< "${AUD2_DANGERS}" \
    && grep -q 'tls.disable_sni=true' <<< "${AUD2_DANGERS}" \
    && grep -q 'domain_strategy=ipv4_only' <<< "${AUD2_DANGERS}" \
    && grep -q 'multiplex.brutal.bogus' <<< "${AUD2_DANGERS}" \
    && grep -q 'udp_over_tcp.bogus2' <<< "${AUD2_DANGERS}" \
    && grep -q 'domain_resolver.bogus3' <<< "${AUD2_DANGERS}"; then
    ok "审计12 嵌套未知/disable_sni/domain_strategy漏报补齐"
else bad "审计12 漏报: ${AUD2_DANGERS}"; fi
reset_cfg


# ---- 审计批3（中低/低13-21）----
# 13) 交互安装 --node-name-prefix 校验 + 21) 前缀长度上限
if ( CLI_NODE_NAME_PREFIX_SET=1 CLI_NODE_NAME_PREFIX='bad prefix!' \
        apply_cli_install_defaults ) >/dev/null 2>&1; then
    bad "审计13 交互--node-name-prefix非法应拒绝"
else ok "审计13 交互安装节点名前缀补校验"; fi
if ( CLI_NODE_NAME_PREFIX_SET=1 CLI_NODE_NAME_PREFIX='HK-01' \
        apply_cli_install_defaults \
        && [ "${CFG_NODE_NAME_PREFIX}" = "HK-01" ] ) >/dev/null 2>&1; then
    ok "审计13 合法交互前缀通过"
else bad "审计13 合法前缀误拒"; fi
AUD3_P32="$(printf 'A%.0s' $(seq 1 32))"
AUD3_P33="$(printf 'A%.0s' $(seq 1 33))"
if valid_node_name_prefix "${AUD3_P32}" \
    && ! valid_node_name_prefix "${AUD3_P33}"; then
    ok "审计21 节点名前缀32位上限"
else bad "审计21 前缀长度上限"; fi

# 14) 删出站清 .tmp + add 查孤儿凭据不复活
reset_cfg
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_ZONE="example.com"; CFG_CAMO_ZONE="example.com"
CFG_CAMO_PREFIX="www"; CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_PREFIX="cdn"; CFG_CDN_DOMAIN="cdn.example.com"
CFG_REALITY_TARGET="www.debian.org"; CFG_PUBLIC_IPV4="203.0.113.10"
make_test_cert "${CERT_PATH}" "${KEY_PATH}" 365 www.example.com \
    www.example.com,cdn.example.com
cat > "${TMP}/fake-sing-box" <<'STUB'
#!/bin/sh
if [ "$1" = "generate" ] && [ "$2" = "uuid" ]; then
    cat /proc/sys/kernel/random/uuid; exit 0
fi
exit 0
STUB
chmod +x "${TMP}/fake-sing-box"
BIN_PATH="${TMP}/fake-sing-box"
gen_credentials direct all
write_env_file
ASSUME_YES=1; CLI_BIND_SET=0; CLI_BIND_FEATURES=""
printf '%s' '{"type":"socks","server":"198.51.100.20","server_port":1080,"version":"5"}' \
    > "${TMP}/aud3-ob.json"
( cmd_add_outbound aud3-relay "${TMP}/aud3-ob.json" none ) >/dev/null 2>&1
printf 'stale' > "${OUTBOUNDS_DIR}/aud3-relay.json.tmp"
printf 'stale' > "${CREDENTIALS_DIR}/aud3-relay.json.tmp"
( cmd_remove_outbound aud3-relay ) >/dev/null 2>&1
if [ ! -e "${OUTBOUNDS_DIR}/aud3-relay.json" ] \
    && [ ! -e "${OUTBOUNDS_DIR}/aud3-relay.json.tmp" ] \
    && [ ! -e "${CREDENTIALS_DIR}/aud3-relay.json" ] \
    && [ ! -e "${CREDENTIALS_DIR}/aud3-relay.json.tmp" ]; then
    ok "审计14 删出站清json与tmp"
else bad "审计14 删出站tmp残留"; fi
printf '%s' '{"uuid":"old-orphan-uuid","bindings":"reality"}' \
    > "${CREDENTIALS_DIR}/aud3-orphan.json"
AUD3_ORPHAN_OUT="$(cmd_add_outbound aud3-orphan "${TMP}/aud3-ob.json" none 2>&1)"
if grep -q '孤儿凭据' <<< "${AUD3_ORPHAN_OUT}" \
    && [ "$(cred_field aud3-orphan uuid)" != "old-orphan-uuid" ] \
    && [ -z "$(outbound_bindings aud3-orphan)" ]; then
    ok "审计14 add查孤儿凭据丢弃不复活旧uuid/绑定"
else bad "审计14 孤儿凭据复活: $(cat "${CREDENTIALS_DIR}/aud3-orphan.json" 2>/dev/null)"; fi
( cmd_remove_outbound aud3-orphan ) >/dev/null 2>&1
reset_cfg

# 15) 状态重复键/超大版本号 + 21) 状态 CRLF
AUD3_ENV="${TMP}/aud3-env"
printf 'STATE_VERSION=999999999999999999999999999999\nSCRIPT_VERSION=%s\nFEATURES=reality\n' \
    "${SCRIPT_VERSION}" > "${AUD3_ENV}"
if ( ENV_PATH="${AUD3_ENV}"; check_state_writable ) >/dev/null 2>&1; then
    bad "审计15 超大STATE_VERSION应拒绝写入"
else ok "审计15 超大版本号判定不溢出绕过"; fi
printf 'STATE_VERSION=999\nSTATE_VERSION=2\nSCRIPT_VERSION=%s\nFEATURES=reality\n' \
    "${SCRIPT_VERSION}" > "${AUD3_ENV}"
AUD3_DUP_OUT="$( ( ENV_PATH="${AUD3_ENV}"; read_env_file; \
    printf 'feat=%s sv=%s' "${CFG_FEATURES}" "$(state_file_value STATE_VERSION)" ) 2>&1 )"
if grep -q '重复出现' <<< "${AUD3_DUP_OUT}" \
    && grep -q 'feat=reality sv=2' <<< "${AUD3_DUP_OUT}" \
    && ( ENV_PATH="${AUD3_ENV}"; check_state_writable ) >/dev/null 2>&1; then
    ok "审计15 重复键后行胜出且警告、版本门口径一致"
else bad "审计15 重复键: ${AUD3_DUP_OUT}"; fi
printf 'STATE_VERSION=2\nSTATE_VERSION=999\nSCRIPT_VERSION=%s\nFEATURES=reality\n' \
    "${SCRIPT_VERSION}" > "${AUD3_ENV}"
if ( ENV_PATH="${AUD3_ENV}"; check_state_writable ) >/dev/null 2>&1; then
    bad "审计15 重复键后行新版本应拒绝写入"
else ok "审计15 重复键后行新版本拒绝写入"; fi
printf 'STATE_VERSION=2\r\nSCRIPT_VERSION=%s\r\nFEATURES=reality\r\n' \
    "${SCRIPT_VERSION}" > "${AUD3_ENV}"
AUD3_CRLF="$( ( ENV_PATH="${AUD3_ENV}"; read_env_file; \
    printf '[%s][%s]' "${CFG_FEATURES}" "${CFG_STATE_VERSION}" ) 2>&1 )"
if [ "${AUD3_CRLF}" = "[reality][2]" ]; then
    ok "审计21 状态CRLF行尾CR不进值"
else bad "审计21 状态CRLF: ${AUD3_CRLF}"; fi
printf 'STATE_VERSION=2\nSCRIPT_VERSION=%s\nFEATURES=reality\nSS_SERVER_PSK_B64=!!!bad!!!\nSS_SERVER_PSK_B64=%s\n' \
    "${SCRIPT_VERSION}" "$(printf 'psk' | openssl base64 -A)" > "${AUD3_ENV}"
if ( ENV_PATH="${AUD3_ENV}"; read_env_file \
        && [ "${CFG_SS_SERVER_PSK}" = "psk" ] \
        && write_env_file ) >/dev/null 2>&1; then
    ok "审计15 b64重复键后行有效不误拦写回"
else bad "审计15 b64重复键写回误拦"; fi
reset_cfg

# 16) yaml_dq_escape DEL/C1/U+FFFE/U+2028/非法UTF-8
AUD3_YAML_ESC="$(yaml_dq_escape "$(printf 'a\x7fb\xc2\x85c\xe2\x80\xa8d\xef\xbf\xbee\xef\xbf\xbf')" 2>/dev/null)"
if [ "${AUD3_YAML_ESC}" = 'a\u007fb\u0085c\u2028d\ufffee\uffff' ]; then
    ok "审计16 yaml转义DEL/C1/2028/FFFE/FFFF"
else bad "审计16 yaml转义: ${AUD3_YAML_ESC}"; fi
AUD3_YAML_BAD="$(yaml_dq_escape "$(printf 'x\xffy')" 2>"${TMP}/aud3-yaml.err")"
if [ "${AUD3_YAML_BAD}" = 'x\u00ffy' ] \
    && grep -q '非法 UTF-8' "${TMP}/aud3-yaml.err"; then
    ok "审计16/21 yaml非法UTF-8转义并警告"
else bad "审计16 yaml非法UTF-8: ${AUD3_YAML_BAD}"; fi
[ "$(yaml_dq_escape 'plain-1_2')" = 'plain-1_2' ] \
    && ok "审计16 yaml普通值不变" || bad "审计16 yaml普通值改写"

# 17) 生成路径信任磁盘状态
AUD3_OB="${TMP}/aud3-outbounds"; AUD3_CR="${TMP}/aud3-creds"
mkdir -p "${AUD3_OB}" "${AUD3_CR}"
printf '%s' '{"type":"socks","tag":"reject","server":"198.51.100.1","server_port":1080}' \
    > "${AUD3_OB}/reject.json"
printf '%s' '{"type":"direct","tag":"direct"}' > "${AUD3_OB}/direct.json"
printf '%s' '{"type":"socks","tag":"a b","server":"198.51.100.1","server_port":1080}' \
    > "${AUD3_OB}/a b.json"
AUD3_DISK_OUT="$( ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
    validate_disk_outbounds ) 2>&1 )"
AUD3_DISK_RC=$?
if [ "${AUD3_DISK_RC}" -ne 0 ] \
    && grep -q 'reject.json' <<< "${AUD3_DISK_OUT}" \
    && grep -q 'direct.json' <<< "${AUD3_DISK_OUT}" \
    && grep -q 'a b.json' <<< "${AUD3_DISK_OUT}"; then
    ok "审计17 reject/direct/空格名出站文件明确报错不静默丢弃"
else bad "审计17 磁盘状态: rc=${AUD3_DISK_RC} ${AUD3_DISK_OUT}"; fi
rm -f "${AUD3_OB}/reject.json" "${AUD3_OB}/direct.json" "${AUD3_OB}/a b.json"
printf '{broken' > "${AUD3_OB}/relay1.json"
printf '%s' '{"type":"socks","tag":"other","server":"198.51.100.1","server_port":1080}' \
    > "${AUD3_OB}/relay2.json"
printf '%s' '{"uuid":"u1","bindings":"reality"}' > "${AUD3_CR}/ghost.json"
AUD3_DISK_OUT="$( ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
    CFG_FEATURES="reality"; validate_disk_outbounds ) 2>&1 )"
AUD3_DISK_RC=$?
if [ "${AUD3_DISK_RC}" -ne 0 ] \
    && grep -q 'relay1.json 损坏' <<< "${AUD3_DISK_OUT}" \
    && grep -q 'tag（other）与文件名不一致' <<< "${AUD3_DISK_OUT}" \
    && grep -q 'ghost 绑定了协议但缺少出站文件' <<< "${AUD3_DISK_OUT}"; then
    ok "审计17 出站损坏/tag不一致/绑定缺文件明确报错"
else bad "审计17 损坏类: rc=${AUD3_DISK_RC} ${AUD3_DISK_OUT}"; fi
rm -f "${AUD3_OB}/relay1.json" "${AUD3_CR}/ghost.json"
printf '%s' '{"type":"socks","tag":"relay2","server":"198.51.100.1","server_port":1080}' \
    > "${AUD3_OB}/relay2.json"
if ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
        CFG_FEATURES="reality"; validate_disk_outbounds ) >/dev/null 2>&1; then
    ok "审计17 合法磁盘出站通过"
else bad "审计17 合法出站误拒"; fi
printf '%s' '{"type":"socks","tag":"reject","server":"198.51.100.1","server_port":1080}' \
    > "${AUD3_OB}/reject.json"
printf '%s' '{"uuid":"u-reject","bindings":"reality"}' > "${AUD3_CR}/reject.json"
if ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
        CFG_FEATURES="reality"; write_singbox_config "${TMP}/aud3-cfg.json" ) \
        >/dev/null 2>&1; then
    bad "审计17 write_singbox_config应拒绝reject.json重复tag"
else ok "审计17 生成配置拒绝重复tag磁盘状态"; fi
reset_cfg

# 18) 保留名大小写与 sanitize 一致
if ! validate_outbound_name Direct && ! validate_outbound_name REJECT \
    && ! validate_outbound_name Proxy \
    && [ "$(sanitize_outbound_name reject)" = "reject-relay" ] \
    && [ "$(sanitize_outbound_name Reject)" = "Reject-relay" ] \
    && [ "$(sanitize_outbound_name DIRECT)" = "DIRECT-relay" ]; then
    ok "审计18 保留名大小写不敏感且sanitize含reject"
else bad "审计18 保留名/sanitize不一致"; fi
AUD3_SAN_ERR="$(sanitize_outbound_name "$(printf '%%ff%%fe')" 2>&1 >/dev/null)"
case "${AUD3_SAN_ERR}" in
    *'非法 UTF-8'*) ok "审计21 链接名非法UTF-8替换提示" ;;
    *) bad "审计21 非法UTF-8无提示: ${AUD3_SAN_ERR}" ;;
esac

# 19) 路由私网异形 IPv6 与 is_private_ip 对齐
if is_private_ip "::7f00:1" && is_private_ip "::ffff:0:7f00:1" \
    && is_private_ip "2002:7f00::1" && is_private_ip "2001::1" \
    && ! is_private_ip "2002:cb00:7100::1" \
    && cidr_covers_private "::7f00:0/104" \
    && cidr_covers_private "::ffff:0:7f00:0/104" \
    && cidr_covers_private "2002:7f00::/24" \
    && cidr_covers_private "2001::/32"; then
    ok "审计19 compatible/SIIT/6to4/Teredo内嵌回环判私网"
else bad "审计19 异形IPv6私网漏判"; fi
reset_cfg; CFG_FEATURES="reality"; CFG_PORT=443
CFG_REALITY_TARGET="www.debian.org"
mkdir -p "${AUD3_OB}" "${AUD3_CR}"; ( set +f; rm -f "${AUD3_OB}"/*.json "${AUD3_CR}"/*.json )
( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
  gen_credentials direct all; write_singbox_config "${TMP}/aud3-cfg.json" ) \
    >/dev/null 2>&1
if grep -q '"::7f00:0/104"' "${TMP}/aud3-cfg.json" \
    && grep -q '"::ffff:0:7f00:0/104"' "${TMP}/aud3-cfg.json" \
    && grep -q '"2002:7f00::/24"' "${TMP}/aud3-cfg.json" \
    && grep -q '"2001::/32"' "${TMP}/aud3-cfg.json" \
    && jq -e . "${TMP}/aud3-cfg.json" >/dev/null; then
    ok "审计19 路由私网段含compatible/SIIT/6to4/Teredo"
else bad "审计19 路由私网段缺失"; fi
reset_cfg

# 20) 密码特殊字符不静默改写
AUD3_PW_OK=1
for AUD3_LINK in \
    'trojan://p%00ss@203.0.113.1:443?sni=e.example.com' \
    'trojan://p#ss@203.0.113.1:443' \
    'trojan://p?ss@203.0.113.1:443' \
    'trojan://p/ss@203.0.113.1:443'; do
    AUD3_PW_OUT="$(parse_outbound_link "${AUD3_LINK}" "${TMP}/aud3-pw.json" 2>&1)"
    [ $? -ne 0 ] || AUD3_PW_OK=0
    case "${AUD3_PW_OUT}" in
        *'%00'*|*'未编码'*) ;;
        *) AUD3_PW_OK=0 ;;
    esac
done
[ "${AUD3_PW_OK}" -eq 1 ] \
    && ok "审计20 %00/未编码#?/明确报错不静默截断" \
    || bad "审计20 密码特殊字符静默改写"
if parse_outbound_link 'trojan://p%23ss%3Fx%2Fy@203.0.113.1:443?sni=e.example.com' \
        "${TMP}/aud3-pw.json" >/dev/null 2>&1 \
    && [ "$(jq -r .password "${TMP}/aud3-pw.json")" = 'p#ss?x/y' ] \
    && parse_outbound_link 'trojan://pw@203.0.113.1:443?sni=e.example.com#name@x' \
        "${TMP}/aud3-pw.json" >/dev/null 2>&1; then
    ok "审计20 百分号编码密码正确解码、名称含@不误拒"
else bad "审计20 编码密码/名称误拒"; fi
AUD3_BARE_OUT="$( ( outbound_probe_proxy_type() { printf 'socks'; }; \
    parse_outbound_link '203.0.113.1:1080:user:p@ss' "${TMP}/aud3-bare.json" \
    && jq -r '"\(.server) \(.server_port) \(.username) \(.password)"' \
        "${TMP}/aud3-bare.json" ) 2>&1 )"
if [ "${AUD3_BARE_OUT}" = "203.0.113.1 1080 user p@ss" ]; then
    ok "审计20 裸格式冒号形式密码含@不误判"
else bad "审计20 裸格式@误判: ${AUD3_BARE_OUT}"; fi

# 21) print_client_info uuid/域名转义
reset_cfg; CFG_FEATURES="reality"; CFG_PORT=443
CFG_REALITY_TARGET='evil.example.com: injected'
CFG_PUBLIC_IPV4="203.0.113.10"
mkdir -p "${AUD3_OB}" "${AUD3_CR}"; ( set +f; rm -f "${AUD3_OB}"/*.json "${AUD3_CR}"/*.json )
AUD3_INFO="$( ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
    gen_credentials direct all; \
    jq '.uuid = "bad\"uuid"' "${AUD3_CR}/direct.json" > "${AUD3_CR}/d.tmp" \
        && mv "${AUD3_CR}/d.tmp" "${AUD3_CR}/direct.json"; \
    print_client_info all ) 2>&1 )"
if grep -q 'vless://bad%22uuid@' <<< "${AUD3_INFO}" \
    && grep -q 'uuid: "bad\\"uuid"' <<< "${AUD3_INFO}" \
    && grep -q 'servername: "evil.example.com: injected"' <<< "${AUD3_INFO}" \
    && grep -q 'server: 203.0.113.10' <<< "${AUD3_INFO}"; then
    ok "审计21 print_client_info uuid/域名转义且正常值格式不变"
else bad "审计21 print转义: ${AUD3_INFO}"; fi
reset_cfg

# 21) SS_ALLOW_IP / gecko 参数校验
reset_cfg; CFG_FEATURES="ss2022"; CFG_SS_PORT=34569
CFG_SS_SERVER_PSK="YXVkM3NlcnZlcnBzaw=="; CFG_SS_ALLOW_IP='evil", "x": "1'
mkdir -p "${AUD3_OB}" "${AUD3_CR}"; ( set +f; rm -f "${AUD3_OB}"/*.json "${AUD3_CR}"/*.json )
AUD3_SS_OUT="$( ( OUTBOUNDS_DIR="${AUD3_OB}"; CREDENTIALS_DIR="${AUD3_CR}"; \
    gen_credentials direct all; write_singbox_config "${TMP}/aud3-cfg.json" ) 2>&1 )"
if [ $? -ne 0 ] && grep -q 'SS_ALLOW_IP 不合法' <<< "${AUD3_SS_OUT}"; then
    ok "审计21 SS_ALLOW_IP非法停生成不注入JSON"
else bad "审计21 SS_ALLOW_IP: ${AUD3_SS_OUT}"; fi
reset_cfg; CFG_HY2_OBFS_TYPE="gecko"
CFG_HY2_GECKO_MIN="99999999999999999999"; CFG_HY2_GECKO_MAX="99999999999999999999"
ensure_hy2_obfs
if [ "${CFG_HY2_GECKO_MIN}" -ge 128 ] \
    && [ "${CFG_HY2_GECKO_MIN}" -lt "${CFG_HY2_GECKO_MAX}" ] \
    && [ "${CFG_HY2_GECKO_MAX}" -le 1452 ] \
    && ! anytls_padding_valid 'stop=99999999999999999999;0=1-2'; then
    ok "审计21 gecko/padding超大参数判废重生成"
else bad "审计21 gecko超大参数: ${CFG_HY2_GECKO_MIN}/${CFG_HY2_GECKO_MAX}"; fi
reset_cfg

# 21) 删 camo 清旧伪装页文件（外来文件保留）
AUD3_WEB="${TMP}/aud3-web"; mkdir -p "${AUD3_WEB}/assets"
for AUD3_F in index.html notice.html systems.html help.html 404.html \
        login.html announcements.html favicon.svg robots.txt; do
    printf 'old' > "${AUD3_WEB}/${AUD3_F}"
done
printf 'old' > "${AUD3_WEB}/assets/style.css"
printf 'old' > "${AUD3_WEB}/assets/app.js"
printf 'mine' > "${AUD3_WEB}/keep.txt"
( WEB_ROOT="${AUD3_WEB}"; purge_feature_state camo ) >/dev/null 2>&1
if [ ! -e "${AUD3_WEB}/index.html" ] && [ ! -e "${AUD3_WEB}/login.html" ] \
    && [ ! -e "${AUD3_WEB}/assets/style.css" ] \
    && [ -e "${AUD3_WEB}/keep.txt" ]; then
    ok "审计21 删camo清旧伪装页且保留外来文件"
else bad "审计21 camo旧页清理"; fi
reset_cfg

# ---- 审计批4（GPT三项）: systemd沙箱 / cloudflared更新事务 / 临时Token文件 ----
# 1) sing-box unit 沙箱补强（CapabilityBoundingSet 与 Ambient 同限、
#    AF 含 NETLINK 供接口监听/WG userspace、无 SystemCallFilter）
reset_cfg; CFG_FEATURES="reality,tunnel,camo"
write_units
AUD4_SB_UNIT="${UNIT_DIR}/${UNIT_SINGBOX}"
AUD4_CF_UNIT="${UNIT_DIR}/${UNIT_CLOUDFLARED}"
if grep -qx 'AmbientCapabilities=CAP_NET_BIND_SERVICE' "${AUD4_SB_UNIT}" \
    && grep -qx 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE' "${AUD4_SB_UNIT}" \
    && grep -qx 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK' "${AUD4_SB_UNIT}" \
    && grep -qx 'PrivateDevices=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'ProtectKernelTunables=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'ProtectKernelModules=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'ProtectControlGroups=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'RestrictNamespaces=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'RestrictSUIDSGID=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'LockPersonality=true' "${AUD4_SB_UNIT}" \
    && grep -qx 'RestrictRealtime=true' "${AUD4_SB_UNIT}" \
    && ! grep -q '^SystemCallFilter=' "${AUD4_SB_UNIT}"; then
    ok "批4 sing-box unit沙箱补强且无SystemCallFilter"
else bad "批4 sing-box unit沙箱"; cat "${AUD4_SB_UNIT}"; fi
# 2) cloudflared unit 同理：能力集清空、AF 不含 NETLINK（存量已验证）
if grep -qx 'CapabilityBoundingSet=' "${AUD4_CF_UNIT}" \
    && grep -qx 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX' "${AUD4_CF_UNIT}" \
    && grep -qx 'RestrictNamespaces=true' "${AUD4_CF_UNIT}" \
    && grep -qx 'RestrictSUIDSGID=true' "${AUD4_CF_UNIT}" \
    && grep -qx 'LockPersonality=true' "${AUD4_CF_UNIT}" \
    && grep -qx 'RestrictRealtime=true' "${AUD4_CF_UNIT}" \
    && ! grep -q 'AmbientCapabilities' "${AUD4_CF_UNIT}" \
    && ! grep -q '^SystemCallFilter=' "${AUD4_CF_UNIT}"; then
    ok "批4 cloudflared unit沙箱补强且无SystemCallFilter"
else bad "批4 cloudflared unit沙箱"; cat "${AUD4_CF_UNIT}"; fi
# 3) repair 重写 units 才生效的路径 + REPAIR_SINCE 不抬
if grep -q 'finish_change' <<< "$(sed -n '/^cmd_repair()/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && grep -q 'write_units' <<< "$(sed -n '/^finish_change()/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && grep -q 'daemon-reload' <<< "$(sed -n '/^finish_change()/,/^}/p' "${SCRIPT_DIR}/install.sh")" \
    && grep -qx 'REPAIR_SINCE="2.8.7"' "${SCRIPT_DIR}/install.sh"; then
    ok "批4 repair经finish_change重写units且REPAIR_SINCE保持2.8.7"
else bad "批4 repair重写units路径"; fi
reset_cfg

# 4) cloudflared 更新事务：启动失败同步恢复旧二进制+旧units+
#    logrotate，并按更新前服务状态恢复（disabled/inactive）
mkdir -p "$(dirname "${CLOUDFLARED_BIN}")" "${UNIT_DIR}" \
    "$(dirname "${LOGROTATE_PATH}")"
printf 'OLD-BIN\n' > "${CLOUDFLARED_BIN}"; chmod +x "${CLOUDFLARED_BIN}"
printf 'OLD-CF-UNIT\n' > "${AUD4_CF_UNIT}"
printf 'OLD-SB-UNIT\n' > "${AUD4_SB_UNIT}"
printf 'OLD-LOGROTATE\n' > "${LOGROTATE_PATH}"
AUD4_SYSLOG="${TMP}/aud4-systemctl.log"; : > "${AUD4_SYSLOG}"
AUD4_UPD_OUT="$(
    require_installed() { :; }
    cloudflared_current_version() { printf '2026.1.0'; }
    download_cloudflared() {
        printf 'NEW-BIN\n' > "$2"; DOWNLOADED_CLOUDFLARED_VERSION="2026.2.0"
    }
    systemctl() {
        printf '%s\n' "$*" >> "${AUD4_SYSLOG}"
        case "$1" in
            is-enabled) printf 'disabled\n'; return 1 ;;
            is-active) printf 'inactive\n'; return 1 ;;
        esac
        return 0
    }
    restart_service() { return 1; }
    TMP_DIR=""; TMP_OWNER_PID=""
    CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.2.0" cmd_update_cloudflared 2>&1
)"
AUD4_UPD_RC=$?
if [ "${AUD4_UPD_RC}" -ne 0 ] \
    && [ "$(cat "${CLOUDFLARED_BIN}")" = "OLD-BIN" ] \
    && [ "$(cat "${AUD4_CF_UNIT}")" = "OLD-CF-UNIT" ] \
    && [ "$(cat "${AUD4_SB_UNIT}")" = "OLD-SB-UNIT" ] \
    && [ "$(cat "${LOGROTATE_PATH}")" = "OLD-LOGROTATE" ] \
    && grep -qx 'daemon-reload' "${AUD4_SYSLOG}" \
    && grep -qx "disable ${UNIT_CLOUDFLARED}" "${AUD4_SYSLOG}" \
    && grep -qx "stop ${UNIT_CLOUDFLARED}" "${AUD4_SYSLOG}"; then
    ok "批4 cloudflared更新失败恢复旧二进制+旧unit+原服务状态(disabled/inactive)"
else
    bad "批4 cloudflared事务回滚: rc=${AUD4_UPD_RC} bin=$(cat "${CLOUDFLARED_BIN}" 2>/dev/null) unit=$(cat "${AUD4_CF_UNIT}" 2>/dev/null) out=${AUD4_UPD_OUT}"; cat "${AUD4_SYSLOG}"
fi
# 5) 同事务 enabled/active：回滚恢复 enable 并重启旧版
: > "${AUD4_SYSLOG}"
AUD4_RESTART_COUNT="${TMP}/aud4-restart.count"; printf '0' > "${AUD4_RESTART_COUNT}"
AUD4_UPD_OUT="$(
    require_installed() { :; }
    cloudflared_current_version() { printf '2026.1.0'; }
    download_cloudflared() {
        printf 'NEW-BIN\n' > "$2"; DOWNLOADED_CLOUDFLARED_VERSION="2026.2.0"
    }
    systemctl() {
        printf '%s\n' "$*" >> "${AUD4_SYSLOG}"
        case "$1" in
            is-enabled) printf 'enabled\n' ;;
            is-active) printf 'active\n' ;;
        esac
        return 0
    }
    restart_service() {
        n="$(cat "${AUD4_RESTART_COUNT}")"; n=$((n + 1))
        printf '%s' "${n}" > "${AUD4_RESTART_COUNT}"
        [ "${n}" -ge 2 ]
    }
    TMP_DIR=""; TMP_OWNER_PID=""
    CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.2.0" cmd_update_cloudflared 2>&1
)"
AUD4_UPD_RC=$?
if [ "${AUD4_UPD_RC}" -ne 0 ] \
    && [ "$(cat "${CLOUDFLARED_BIN}")" = "OLD-BIN" ] \
    && [ "$(cat "${AUD4_CF_UNIT}")" = "OLD-CF-UNIT" ] \
    && [ "$(cat "${AUD4_RESTART_COUNT}")" = "2" ] \
    && grep -qx "enable ${UNIT_CLOUDFLARED}" "${AUD4_SYSLOG}"; then
    ok "批4 cloudflared更新失败恢复enabled/active并重启旧版"
else bad "批4 cloudflared事务enabled/active: rc=${AUD4_UPD_RC} restarts=$(cat "${AUD4_RESTART_COUNT}") out=${AUD4_UPD_OUT}"; fi
# 6) 原本无二进制/unit（补装失败）：absent 对称删除本次新建
rm -f "${CLOUDFLARED_BIN}" "${AUD4_CF_UNIT}"
: > "${AUD4_SYSLOG}"
AUD4_UPD_OUT="$(
    require_installed() { :; }
    cloudflared_current_version() { printf ''; }
    download_cloudflared() {
        printf 'NEW-BIN\n' > "$2"; DOWNLOADED_CLOUDFLARED_VERSION="2026.2.0"
    }
    systemctl() {
        printf '%s\n' "$*" >> "${AUD4_SYSLOG}"
        case "$1" in
            is-enabled) printf 'not-found\n'; return 1 ;;
            is-active) printf 'inactive\n'; return 1 ;;
        esac
        return 0
    }
    restart_service() { return 1; }
    TMP_DIR=""; TMP_OWNER_PID=""
    CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.2.0" cmd_update_cloudflared 2>&1
)"
AUD4_UPD_RC=$?
if [ "${AUD4_UPD_RC}" -ne 0 ] \
    && [ ! -e "${CLOUDFLARED_BIN}" ] \
    && [ ! -e "${AUD4_CF_UNIT}" ] \
    && grep -qx "disable ${UNIT_CLOUDFLARED}" "${AUD4_SYSLOG}" \
    && grep -qx "stop ${UNIT_CLOUDFLARED}" "${AUD4_SYSLOG}"; then
    ok "批4 cloudflared补装失败删本次新建二进制/unit"
else bad "批4 cloudflared补装回滚: rc=${AUD4_UPD_RC} out=${AUD4_UPD_OUT}"; fi
# trap 接入静态断言（中断走同一回滚）
if grep -q 'rollback_update_cloudflared' <<< "$(sed -n '/^on_exit_trap()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "批4 cloudflared事务中断trap回滚接入"
else bad "批4 cloudflared trap接入"; fi
reset_cfg; CFG_FEATURES="reality,tunnel,camo"; write_units; reset_cfg

# 7) 临时 Token 文件：独立 0700 目录 + 属主 pid 命名
AUD4_TMPDIR="${TMP}/aud4-tmp"; mkdir -p "${AUD4_TMPDIR}"
AUD4_SECRET_DIR="$(TMPDIR="${AUD4_TMPDIR}" make_secret_tmpdir)"
if [ -d "${AUD4_SECRET_DIR}" ] \
    && [ "$(stat -c '%a' "${AUD4_SECRET_DIR}")" = "700" ] \
    && case "${AUD4_SECRET_DIR}" in
           "${AUD4_TMPDIR}/singbox-lite-secret.$$."*) true ;;
           *) false ;;
       esac; then
    ok "批4 secret临时目录0700且带属主pid"
else bad "批4 secret临时目录: ${AUD4_SECRET_DIR}"; fi
rm -rf "${AUD4_SECRET_DIR}"
# 8) 启动清理：属主已死删、属主活着留、旧版裸文件超1小时删/新鲜留
sleep 30 & AUD4_DEAD_PID=$!
kill "${AUD4_DEAD_PID}" 2>/dev/null; wait "${AUD4_DEAD_PID}" 2>/dev/null
mkdir -p "${AUD4_TMPDIR}/singbox-lite-secret.${AUD4_DEAD_PID}.AbC123" \
         "${AUD4_TMPDIR}/singbox-lite-secret.$$.XyZ789"
printf 'token' > "${AUD4_TMPDIR}/singbox-lite-secret.${AUD4_DEAD_PID}.AbC123/cf-curl.cfg"
printf 'token' > "${AUD4_TMPDIR}/singbox-lite-cf.old123"
printf 'token' > "${AUD4_TMPDIR}/singbox-lite-warpbody.fresh1"
touch -d '2 hours ago' "${AUD4_TMPDIR}/singbox-lite-cf.old123"
TMPDIR="${AUD4_TMPDIR}" cleanup_stale_secret_tmpdirs
if [ ! -e "${AUD4_TMPDIR}/singbox-lite-secret.${AUD4_DEAD_PID}.AbC123" ] \
    && [ -d "${AUD4_TMPDIR}/singbox-lite-secret.$$.XyZ789" ] \
    && [ ! -e "${AUD4_TMPDIR}/singbox-lite-cf.old123" ] \
    && [ -e "${AUD4_TMPDIR}/singbox-lite-warpbody.fresh1" ]; then
    ok "批4 启动清理残留(死属主/旧裸文件删,活属主/新鲜留)"
else bad "批4 启动清理残留"; ls -la "${AUD4_TMPDIR}"; fi
rm -rf "${AUD4_TMPDIR}"
# 9) cf_api_raw / WARP 注册走 secret 目录且用完不残留
AUD4_TMPDIR2="${TMP}/aud4-tmp2"; mkdir -p "${AUD4_TMPDIR2}"
CFG_TOKEN="test-token-""dummy"
AUD4_CF_OUT="$(TMPDIR="${AUD4_TMPDIR2}" cf_api_raw GET "/zones" 2>&1)"; AUD4_CF_RC=$?
AUD4_CF_FN="$(sed -n '/^cf_api_raw()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
AUD4_WARP_FN="$(sed -n '/^warp_register_api_once()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
if [ "${AUD4_CF_RC}" -eq 0 ] \
    && [ -z "$(ls -A "${AUD4_TMPDIR2}")" ] \
    && grep -q 'make_secret_tmpdir' <<< "${AUD4_CF_FN}" \
    && ! grep -q 'mktemp.*singbox-lite-cf' <<< "${AUD4_CF_FN}" \
    && grep -q 'make_secret_tmpdir' <<< "${AUD4_WARP_FN}" \
    && ! grep -q 'mktemp.*singbox-lite-warp' <<< "${AUD4_WARP_FN}"; then
    ok "批4 cf/WARP curl配置进0700目录且不残留"
else bad "批4 cf/WARP secret目录 rc=${AUD4_CF_RC} out=${AUD4_CF_OUT}"; ls -la "${AUD4_TMPDIR2}"; fi
rm -rf "${AUD4_TMPDIR2}"
# 10) main 启动清理接线
if grep -q 'cleanup_stale_secret_tmpdirs' <<< "$(sed -n '/^main()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "批4 main启动清理残留接线"
else bad "批4 main启动清理接线"; fi
reset_cfg

# 11) 多级菜单取消回上一级：出站管理五子选择（添加/编辑/删除/
#     改绑定/改名）取消回出站管理菜单，不跳修改菜单；
#     出站管理选 0 才回修改菜单（菜单出现次数断言）
reset_cfg; CFG_FEATURES="reality,hy2,camo"; CFG_PORT=443
write_env_file; write_units
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" "$(dirname "${BIN_PATH}")"
[ -x "${BIN_PATH}" ] || { printf '#!/bin/sh\nexit 0\n' > "${BIN_PATH}"; chmod +x "${BIN_PATH}"; }
printf '{"type":"socks","server":"203.0.113.1","server_port":1080}\n' \
    > "${OUTBOUNDS_DIR}/relay-menu.json"
printf '{"bindings":""}\n' > "${CREDENTIALS_DIR}/relay-menu.json"
AUD4_MENU_OK=1
for AUD4_SUB in 1 2 3 4 5; do
    AUD4_MENU_OUT="$(printf '2\n%s\n0\n0\n0\n' "${AUD4_SUB}" \
        | menu_modify 2>&1)"
    [ "$(grep -c '2) 编辑出站' <<< "${AUD4_MENU_OUT}")" -eq 2 ] \
        || AUD4_MENU_OK=0
    [ "$(grep -c '2) 出站管理' <<< "${AUD4_MENU_OUT}")" -eq 2 ] \
        || AUD4_MENU_OK=0
done
[ "${AUD4_MENU_OK}" -eq 1 ] \
    && ok "批4 出站管理五子选择取消回出站菜单不跳级" \
    || bad "批4 出站菜单取消跳级: ${AUD4_MENU_OUT}"
rm -f "${OUTBOUNDS_DIR}/relay-menu.json" "${CREDENTIALS_DIR}/relay-menu.json"
# 12) 其他多级菜单同类：增删协议/端口/CDN/域名子输入取消回子菜单，
#     重置/Hy2 子菜单选 0 回修改菜单，日志行数取消回日志菜单
AUD4_MENU2_OK=1
AUD4_M="$(printf '1\n1\n0\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c '1) 增加协议' <<< "${AUD4_M}")" -eq 2 ] || AUD4_MENU2_OK=0
AUD4_M="$(printf '3\n1\n0\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c '1) 改主端口' <<< "${AUD4_M}")" -eq 2 ] || AUD4_MENU2_OK=0
AUD4_M="$(printf '4\n1\n0\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c '1) 改回源端口' <<< "${AUD4_M}")" -eq 2 ] || AUD4_MENU2_OK=0
AUD4_M="$(printf '6\n1\n0\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c '改哪个？' <<< "${AUD4_M}")" -eq 2 ] || AUD4_MENU2_OK=0
AUD4_M="$(printf '8\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c '重置凭据（只换凭据' <<< "${AUD4_M}")" -eq 1 ] \
    && [ "$(grep -c '8) 重置凭据' <<< "${AUD4_M}")" -eq 2 ] \
    || AUD4_MENU2_OK=0
AUD4_M="$(printf '11\n0\n0\n' | menu_modify 2>&1)"
[ "$(grep -c 'Hy2 混淆类型（当前' <<< "${AUD4_M}")" -eq 1 ] \
    && [ "$(grep -c '11) Hy2 混淆' <<< "${AUD4_M}")" -eq 2 ] \
    || AUD4_MENU2_OK=0
AUD4_M="$(printf '1\n0\n0\n' | menu_logs 2>&1)"
[ "$(grep -c '查看日志:' <<< "${AUD4_M}")" -eq 2 ] || AUD4_MENU2_OK=0
[ "${AUD4_MENU2_OK}" -eq 1 ] \
    && ok "批4 其他子菜单取消回上一级不跳级" \
    || bad "批4 其他子菜单取消跳级: ${AUD4_M}"
reset_cfg

# ---- v2.8.21 GPT四项+Gemini六项 ----
unset SINGBOX_LITE_GITHUB_API SINGBOX_LITE_CLOUDFLARED_GITHUB_API SINGBOX_LITE_ACME_GITHUB_API SINGBOX_LITE_UPDATE_URL SINGBOX_LITE_ALLOW_FILE_UPDATE
# 1) WARP 请求头 curl 注入：环境变量/候选含换行拒绝
V21_WARP_OUT="$(warp_register_api_once 'pubkey' "$(printf 'v0a2158|a-1|okhttp\noutput = /tmp/evil')" 2>&1)"
V21_WARP_RC=$?
if [ "${V21_WARP_RC}" -ne 0 ] \
    && grep -q '含控制字符' <<< "${V21_WARP_OUT}"; then
    ok "v2.8.21 WARP UA换行注入拒绝"
else bad "v2.8.21 WARP UA注入: rc=${V21_WARP_RC} out=${V21_WARP_OUT}"; fi
V21_WARP_OUT="$(warp_register_api_once 'pubkey' "$(printf 'v0a2158|a-1\ninsecure|okhttp')" 2>&1)"
[ $? -ne 0 ] && grep -q '含控制字符' <<< "${V21_WARP_OUT}" \
    && ok "v2.8.21 WARP client-version换行注入拒绝" \
    || bad "v2.8.21 WARP版本注入: ${V21_WARP_OUT}"
# 2) CF_API_BASE 重定向校验（官方/localhost放行，第三方/userinfo拒绝）
V21_CF_OK=1
( CF_API_BASE='https://api.cloudflare.com/client/v4'; validate_env_overrides ) 2>/dev/null || V21_CF_OK=0
( CF_API_BASE="http://127.0.0.1:${MOCK_PORT}"; validate_env_overrides ) 2>/dev/null || V21_CF_OK=0
( CF_API_BASE='http://localhost:8080/client/v4'; validate_env_overrides ) 2>/dev/null || V21_CF_OK=0
( CF_API_BASE='http://attacker.example'; validate_env_overrides ) 2>/dev/null && V21_CF_OK=0
( CF_API_BASE='https://api.cloudflare.com.evil.example/client/v4'; validate_env_overrides ) 2>/dev/null && V21_CF_OK=0
( CF_API_BASE='http://127.0.0.1:80@attacker.example'; validate_env_overrides ) 2>/dev/null && V21_CF_OK=0
( CF_API_BASE='http://api.cloudflare.com/client/v4'; validate_env_overrides ) 2>/dev/null && V21_CF_OK=0
[ "${V21_CF_OK}" -eq 1 ] \
    && ok "v2.8.21 CF_API_BASE官方/localhost放行第三方与userinfo拒绝" \
    || bad "v2.8.21 CF_API_BASE校验"
# 3) PREFIX 路径校验
V21_PF_OK=1
( PREFIX="${TMP}/prefix"; validate_env_overrides ) 2>/dev/null || V21_PF_OK=0
( PREFIX=''; validate_env_overrides ) 2>/dev/null || V21_PF_OK=0
( PREFIX='relative/path'; validate_env_overrides ) 2>/dev/null && V21_PF_OK=0
( PREFIX='/tmp/has space'; validate_env_overrides ) 2>/dev/null && V21_PF_OK=0
( PREFIX="$(printf '/tmp/x\nExecStart=/bin/evil')"; validate_env_overrides ) 2>/dev/null && V21_PF_OK=0
( PREFIX='/tmp/trail/'; validate_env_overrides ) 2>/dev/null && V21_PF_OK=0
[ "${V21_PF_OK}" -eq 1 ] \
    && ok "v2.8.21 PREFIX绝对路径校验拒空格换行相对路径" \
    || bad "v2.8.21 PREFIX校验"
# main 入口接线（执行模式才校验）
if grep -q 'validate_env_overrides' \
        <<< "$(sed -n '/^main()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; then
    ok "v2.8.21 validate_env_overrides接main入口"
else bad "v2.8.21 validate接线"; fi
# 4) cloudflared 更新 daemon-reload/enable 失败回滚
mkdir -p "$(dirname "${CLOUDFLARED_BIN}")" "${UNIT_DIR}" "$(dirname "${LOGROTATE_PATH}")"
printf 'OLD-BIN\n' > "${CLOUDFLARED_BIN}"; chmod +x "${CLOUDFLARED_BIN}"
printf 'OLD-CF-UNIT\n' > "${UNIT_DIR}/${UNIT_CLOUDFLARED}"
V21_SYSLOG="${TMP}/v21-systemctl.log"; : > "${V21_SYSLOG}"
V21_UPD_OUT="$(
    require_installed() { :; }
    cloudflared_current_version() { printf '2026.1.0'; }
    download_cloudflared() {
        printf 'NEW-BIN\n' > "$2"; DOWNLOADED_CLOUDFLARED_VERSION="2026.2.0"
    }
    systemctl() {
        printf '%s\n' "$*" >> "${V21_SYSLOG}"
        case "$1" in
            is-enabled) printf 'enabled\n' ;;
            is-active) printf 'active\n' ;;
            daemon-reload) return 1 ;;
        esac
        return 0
    }
    restart_service() { return 0; }
    TMP_DIR=""; TMP_OWNER_PID=""
    CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.2.0" cmd_update_cloudflared 2>&1
)"
V21_UPD_RC=$?
if [ "${V21_UPD_RC}" -ne 0 ] \
    && grep -q 'daemon-reload 失败' <<< "${V21_UPD_OUT}" \
    && [ "$(cat "${CLOUDFLARED_BIN}")" = "OLD-BIN" ] \
    && [ "$(cat "${UNIT_DIR}/${UNIT_CLOUDFLARED}")" = "OLD-CF-UNIT" ]; then
    ok "v2.8.21 cloudflared daemon-reload失败回滚旧二进制+unit"
else bad "v2.8.21 daemon-reload回滚: rc=${V21_UPD_RC} out=${V21_UPD_OUT}"; fi
printf 'OLD-BIN\n' > "${CLOUDFLARED_BIN}"; chmod +x "${CLOUDFLARED_BIN}"
printf 'OLD-CF-UNIT\n' > "${UNIT_DIR}/${UNIT_CLOUDFLARED}"
V21_UPD_OUT="$(
    require_installed() { :; }
    cloudflared_current_version() { printf '2026.1.0'; }
    download_cloudflared() {
        printf 'NEW-BIN\n' > "$2"; DOWNLOADED_CLOUDFLARED_VERSION="2026.2.0"
    }
    systemctl() {
        case "$1" in
            is-enabled) printf 'enabled\n' ;;
            is-active) printf 'active\n' ;;
            enable) return 1 ;;
        esac
        return 0
    }
    restart_service() { return 0; }
    TMP_DIR=""; TMP_OWNER_PID=""
    CFG_FEATURES="tunnel,camo" ASSUME_YES=1 \
        UPD_CLOUDFLARED_LATEST="2026.2.0" cmd_update_cloudflared 2>&1
)"
V21_UPD_RC=$?
if [ "${V21_UPD_RC}" -ne 0 ] \
    && grep -q 'enable .* 失败' <<< "${V21_UPD_OUT}" \
    && [ "$(cat "${CLOUDFLARED_BIN}")" = "OLD-BIN" ]; then
    ok "v2.8.21 cloudflared enable失败回滚"
else bad "v2.8.21 enable回滚: rc=${V21_UPD_RC} out=${V21_UPD_OUT}"; fi
reset_cfg
# 5) yaml_scalar short-id 浮点误判 + 关键字大小写/.inf/.nan
V21_YAML_OK=1
[ "$(yaml_scalar '123456789012e456')" = '"123456789012e456"' ] || V21_YAML_OK=0
[ "$(yaml_scalar '1e999')" = '"1e999"' ] || V21_YAML_OK=0
[ "$(yaml_scalar 'True')" = '"True"' ] || V21_YAML_OK=0
[ "$(yaml_scalar 'FALSE')" = '"FALSE"' ] || V21_YAML_OK=0
[ "$(yaml_scalar '.inf')" = '".inf"' ] || V21_YAML_OK=0
[ "$(yaml_scalar '.NaN')" = '".NaN"' ] || V21_YAML_OK=0
[ "$(yaml_scalar 'example.com')" = 'example.com' ] || V21_YAML_OK=0
grep -q 'short-id: \\"$(yaml_dq_escape' "${SCRIPT_DIR}/install.sh" || V21_YAML_OK=0
[ "${V21_YAML_OK}" -eq 1 ] \
    && ok "v2.8.21 yaml short-id科学计数/关键字大小写加引号" \
    || bad "v2.8.21 yaml_scalar"
# 6) 裸格式危险提示不重复：resolve 不走子 shell，确认哈希保留
#    （静态接线 + 全局变量行为）
if ! grep -q 'file="$(resolve_outbound_source' "${SCRIPT_DIR}/install.sh" \
    && grep -q 'RESOLVED_OUTBOUND_FILE=' "${SCRIPT_DIR}/install.sh"; then
    ok "v2.8.21 resolve_outbound_source改全局变量不走子shell"
else bad "v2.8.21 resolve全局变量"; fi
# 7) BOM：state_file_value 与 write_env_file 磁盘预检剥 BOM
mkdir -p "${ETC_DIR}"
printf '\357\273\277STATE_VERSION=99\nSCRIPT_VERSION=2.8.21\n' > "${ENV_PATH}"
if [ "$(state_file_value STATE_VERSION)" = "99" ] \
    && ! ( check_state_writable ) 2>/dev/null; then
    ok "v2.8.21 BOM首行STATE_VERSION可读且版本门拦截"
else bad "v2.8.21 BOM state_file_value: [$(state_file_value STATE_VERSION)]"; fi
# BOM + b64 损坏字段在首行：write_env_file 预检须检出
V21_B64_KEY="$(printf '%s\n' "${CFG_FIELD_REGISTRY[@]}" \
    | awk -F'|' '$4=="b64"{print $1; exit}')"
printf '\357\273\277%s=!!!bad!!!\nSTATE_VERSION=2\n' "${V21_B64_KEY}" > "${ENV_PATH}"
reset_cfg
if ( write_env_file ) >/dev/null 2>&1; then
    bad "v2.8.21 BOM首行b64损坏未被预检拦截"
else
    ok "v2.8.21 BOM首行b64损坏write预检拦截"
fi
rm -f "${ENV_PATH}"; reset_cfg; write_env_file
# 8) 孤儿凭据 set-binding none 可解绑、绑协议拒绝
reset_cfg; CFG_FEATURES="reality,camo"; CFG_PORT=443
write_env_file
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
rm -f "${OUTBOUNDS_DIR}/orphan1.json"
printf '{"bindings":"reality","reality_uuid":"11111111-2222-3333-4444-555555555555"}\n' \
    > "${CREDENTIALS_DIR}/orphan1.json"
V21_ORPH_OUT="$(ASSUME_YES=1 cmd_set_binding orphan1 reality 2>&1)"
V21_ORPH_RC=$?
if [ "${V21_ORPH_RC}" -ne 0 ] \
    && grep -q '孤儿凭据' <<< "${V21_ORPH_OUT}"; then
    ok "v2.8.21 孤儿凭据绑协议拒绝"
else bad "v2.8.21 孤儿绑协议: rc=${V21_ORPH_RC} out=${V21_ORPH_OUT}"; fi
# finish_change 依赖服务 mock：只验解绑逻辑到 gen_credentials 前的
# 放行——用子 shell 桩掉 finish_change/print_client_info
V21_ORPH_OUT="$(
    finish_change() { :; }
    print_client_info() { :; }
    warn_if_node_pool_empty() { :; }
    ASSUME_YES=1 cmd_set_binding orphan1 none 2>&1
)"
V21_ORPH_RC=$?
if [ "${V21_ORPH_RC}" -eq 0 ] \
    && [ -z "$(outbound_bindings orphan1)" ]; then
    ok "v2.8.21 孤儿凭据set-binding none解绑成功"
else bad "v2.8.21 孤儿解绑: rc=${V21_ORPH_RC} out=${V21_ORPH_OUT} bindings=[$(outbound_bindings orphan1)]"; fi
rm -f "${CREDENTIALS_DIR}/orphan1.json"
reset_cfg
# 9) remove_install_dirs 白名单补 publish/tmp 残留
mkdir -p "${ETC_DIR}"
: > "${ETC_DIR}/.config-publish.abc123"
: > "${ETC_DIR}/.nginx-publish.def456"
: > "${ETC_DIR}/cloudflared-token.tmp"
remove_install_dirs >/dev/null 2>&1 || true
if [ ! -e "${ETC_DIR}/.config-publish.abc123" ] \
    && [ ! -e "${ETC_DIR}/.nginx-publish.def456" ] \
    && [ ! -e "${ETC_DIR}/cloudflared-token.tmp" ]; then
    ok "v2.8.21 ETC白名单清publish与token.tmp残留"
else bad "v2.8.21 ETC白名单残留未清"; ls -a "${ETC_DIR}"; fi
# 10) REPAIR_SINCE 保持 2.8.7
grep -qx 'REPAIR_SINCE="2.8.7"' "${SCRIPT_DIR}/install.sh" \
    && ok "v2.8.21 REPAIR_SINCE保持2.8.7静默加固" \
    || bad "v2.8.21 REPAIR_SINCE被抬"
reset_cfg


# ---- v2.8.22 GPT三项+Gemini三项 ----
# 1) short-id 引号转义回归：科学计数形态输出带引号且 YAML 解析为字符串
reset_cfg
CFG_FEATURES="reality,camo"; CFG_PORT=443
CFG_CAMO_DOMAIN="www.example.com"; CFG_REALITY_TARGET="www.microsoft.com"
CFG_REALITY_PUBLIC_KEY="test-public-key"
CFG_REALITY_SHORT_ID="123456789012e456"
CFG_PUBLIC_IPV4="203.0.113.10"; CFG_PUBLIC_IPV6=""
OUTBOUNDS_DIR="${TMP}/v22-outbounds"; CREDENTIALS_DIR="${TMP}/v22-creds"
mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}"
gen_credentials direct all
V22_YAML="$(print_client_info yaml)"
if grep -q 'short-id: "123456789012e456"' <<< "${V22_YAML}"; then
    ok "v2.8.22 short-id输出带引号"
else bad "v2.8.22 short-id无引号: $(grep 'short-id' <<< "${V22_YAML}")"; fi
printf '%s\n' "${V22_YAML}" > "${TMP}/v22.yaml"
python3 - "${TMP}/v22.yaml" <<'PYEOF' && ok "v2.8.22 short-id YAML解析为字符串非浮点" || bad "v2.8.22 short-id YAML解析"
import sys
try:
    import yaml
except ImportError:
    # 无 PyYAML 时退化为字面断言（引号已由上一项锁定）
    assert 'short-id: "123456789012e456"' in open(sys.argv[1]).read()
    raise SystemExit(0)
text = open(sys.argv[1]).read()
frag = text.split("--- Clash Verge (Mihomo) YAML 片段 ---\n", 1)[1]
frag = "\n".join(l for l in frag.splitlines() if not l.startswith("===="))
lines = frag.splitlines(); cut = len(lines)
for i, l in enumerate(lines):
    if i > 0 and l and not l.startswith((" ", "-")) and not l.startswith(("proxies:", "proxy-groups:")):
        cut = i; break
doc = yaml.safe_load("\n".join(lines[:cut]))
sid = doc["proxies"][0]["reality-opts"]["short-id"]
assert sid == "123456789012e456" and isinstance(sid, str), repr(sid)
PYEOF
# 2) yaml_scalar -.inf/+.inf 与冒号结尾加引号
V22_YAML_OK=1
[ "$(yaml_scalar '-.inf')" = '"-.inf"' ] || V22_YAML_OK=0
[ "$(yaml_scalar '+.Inf')" = '"+.Inf"' ] || V22_YAML_OK=0
[ "$(yaml_scalar '2001:db8::')" = '"2001:db8::"' ] || V22_YAML_OK=0
[ "$(yaml_scalar '2001:db8::10')" = '2001:db8::10' ] || V22_YAML_OK=0
[ "${V22_YAML_OK}" -eq 1 ] \
    && ok "v2.8.22 yaml_scalar带点无穷与冒号结尾加引号" \
    || bad "v2.8.22 yaml_scalar边界"
reset_cfg
# 3) rollback_update_cloudflared 回滚阶段错误累计
mkdir -p "$(dirname "${CLOUDFLARED_BIN}")" "${UNIT_DIR}" "$(dirname "${LOGROTATE_PATH}")"
V22_BAK="${TMP}/v22-cf-backup"; mkdir -p "${V22_BAK}/units"
printf 'OLD-BIN\n' > "${V22_BAK}/cloudflared-bin"
printf 'OLD-CF-UNIT\n' > "${V22_BAK}/units/${UNIT_CLOUDFLARED}"
# 快照须 absent/present 对称完整（同真实 cmd_update_cloudflared）：
# 缺条目 restore_path 按快照异常报失败（v2.8.23）。
for V22_U in ${KNOWN_UNITS}; do
    [ "${V22_U}" = "${UNIT_CLOUDFLARED}" ] || : > "${V22_BAK}/units/${V22_U}-absent"
done
: > "${V22_BAK}/logrotate-absent"
printf 'NEW-BIN\n' > "${CLOUDFLARED_BIN}"; chmod +x "${CLOUDFLARED_BIN}"
printf 'NEW-CF-UNIT\n' > "${UNIT_DIR}/${UNIT_CLOUDFLARED}"
V22_RB_OUT="$(
    systemctl() {
        case "$1" in
            daemon-reload) return 1 ;;
            enable) return 1 ;;
        esac
        return 0
    }
    restart_service() { return 0; }
    UPDATE_CLOUDFLARED_BACKUP="${V22_BAK}"
    UPDATE_CLOUDFLARED_WAS_ENABLED="enabled"
    UPDATE_CLOUDFLARED_WAS_ACTIVE="active"
    UPDATE_CLOUDFLARED_SWAP_ARMED=1
    rollback_update_cloudflared 2>&1
)"
V22_RB_RC=$?
if [ "${V22_RB_RC}" -ne 0 ] \
    && grep -q '回滚不完整' <<< "${V22_RB_OUT}" \
    && grep -q 'daemon-reload 失败' <<< "${V22_RB_OUT}" \
    && [ "$(cat "${CLOUDFLARED_BIN}")" = "OLD-BIN" ]; then
    ok "v2.8.22 cloudflared回滚daemon-reload/enable失败累计报不完整"
else bad "v2.8.22 回滚错误累计: rc=${V22_RB_RC} out=${V22_RB_OUT}"; fi
V22_RB_OUT="$(
    systemctl() { return 0; }
    restart_service() { return 0; }
    UPDATE_CLOUDFLARED_BACKUP="${V22_BAK}"
    UPDATE_CLOUDFLARED_WAS_ENABLED="enabled"
    UPDATE_CLOUDFLARED_WAS_ACTIVE="active"
    UPDATE_CLOUDFLARED_SWAP_ARMED=1
    rollback_update_cloudflared 2>&1
)"
V22_RB_RC=$?
if [ "${V22_RB_RC}" -eq 0 ] && ! grep -q '回滚不完整' <<< "${V22_RB_OUT}"; then
    ok "v2.8.22 cloudflared回滚全成功返回0"
else bad "v2.8.22 回滚成功路径: rc=${V22_RB_RC} out=${V22_RB_OUT}"; fi
reset_cfg
# 4) WARP API 地址覆盖校验（官方/本机放行，第三方/userinfo拒绝）
V22_WARP_OK=1
( SINGBOX_WARP_API_BASE='https://api.cloudflareclient.com/v0a2158' WARP_API_BASE='' validate_env_overrides ) 2>/dev/null || V22_WARP_OK=0
( SINGBOX_WARP_API_BASE="http://127.0.0.1:${WARP_MOCK_PORT}/v0a2158" WARP_API_BASE='' validate_env_overrides ) 2>/dev/null || V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='https://attacker.example/v0a2158' WARP_API_BASE='' validate_env_overrides ) 2>/dev/null && V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='http://127.0.0.1:80@attacker.example/v0a2158' WARP_API_BASE='' validate_env_overrides ) 2>/dev/null && V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='' WARP_API_BASE='https://api.cloudflareclient.com.evil.example/v0a2158' validate_env_overrides ) 2>/dev/null && V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='' WARP_API_BASE='' WARP_API_HOST='https://api.cloudflareclient.com' validate_env_overrides ) 2>/dev/null || V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='' WARP_API_BASE='' WARP_API_HOST="http://127.0.0.1:${WARP_MOCK_PORT}" validate_env_overrides ) 2>/dev/null || V22_WARP_OK=0
( SINGBOX_WARP_API_BASE='' WARP_API_BASE='' WARP_API_HOST='https://attacker.example' validate_env_overrides ) 2>/dev/null && V22_WARP_OK=0
[ "${V22_WARP_OK}" -eq 1 ] \
    && ok "v2.8.22 WARP API地址官方/本机放行第三方拒绝" \
    || bad "v2.8.22 WARP API地址校验"
# 注册路径本身也拒绝第三方 base（不发请求）
V22_WARP_OUT="$(SINGBOX_WARP_API_BASE='https://attacker.example/v0a2158' warp_register_api_once 'pubkey' 'v0a2158|a-1|okhttp' 2>&1)"
V22_WARP_RC=$?
if [ "${V22_WARP_RC}" -ne 0 ] && grep -q '不在允许范围' <<< "${V22_WARP_OUT}"; then
    ok "v2.8.22 WARP注册拒绝第三方API地址"
else bad "v2.8.22 WARP注册地址拒绝: rc=${V22_WARP_RC} out=${V22_WARP_OUT}"; fi
# 5) CF_API_BASE 末尾斜杠去尾不拼双斜杠
V22_CF_OUT="$(
    CF_API_BASE='https://api.cloudflare.com/client/v4/'
    SINGBOX_WARP_API_BASE='' WARP_API_BASE=''
    validate_env_overrides 2>/dev/null
    printf '%s' "${CF_API_BASE}"
)"
V22_CF_OUT2="$(
    CF_API_BASE="http://127.0.0.1:${MOCK_PORT}///"
    SINGBOX_WARP_API_BASE='' WARP_API_BASE=''
    validate_env_overrides 2>/dev/null
    printf '%s' "${CF_API_BASE}"
)"
if [ "${V22_CF_OUT}" = 'https://api.cloudflare.com/client/v4' ] \
    && [ "${V22_CF_OUT2}" = "http://127.0.0.1:${MOCK_PORT}" ]; then
    ok "v2.8.22 CF_API_BASE末尾斜杠去尾"
else bad "v2.8.22 CF尾斜杠: [${V22_CF_OUT}] [${V22_CF_OUT2}]"; fi
reset_cfg


# ---- v2.8.22 自审计追加 ----
# yaml_scalar/yaml_dq_escape 边界全扫：产物经 YAML 解析类型不变
V22_SWEEP="${TMP}/v22-yaml-sweep.yaml"; : > "${V22_SWEEP}"
V22_I=0
for V22_V in '' 'true' 'True' 'TRUE' 'false' 'False' 'null' 'Null' '~' \
        'yes' 'Yes' 'no' 'on' 'off' '.inf' '-.inf' '+.inf' '-inf' '+inf' \
        '.nan' '.NaN' '123456789012e456' '1e999' '1E5' '-1.5e-3' '0123' \
        '0' '-0' '3.14' '2001:db8::' '2001:db8::10' '::1' 'example.com' \
        'a"b' 'a\b' 'a:b' 'a #b' '-abc' '_abc' 'a_b-c.d'; do
    V22_I=$((V22_I + 1))
    printf 'k%d: %s\n' "${V22_I}" "$(yaml_scalar "${V22_V}")" >> "${V22_SWEEP}"
    printf '%s\n' "${V22_V}" >> "${TMP}/v22-yaml-expect.txt"
done
python3 - "${V22_SWEEP}" "${TMP}/v22-yaml-expect.txt" <<'PYEOF' && ok "v2.8.22自审计 yaml_scalar全扫解析类型不变" || bad "v2.8.22自审计 yaml全扫"
import sys
try:
    import yaml
except ImportError:
    # 无 PyYAML（测试机）：退化为产物字面断言——危险形态必须带引号
    text = open(sys.argv[1]).read()
    for risky in ['"true"', '"-.inf"', '"+.inf"', '"123456789012e456"',
                  '"2001:db8::"', '"0123"', '""']:
        assert risky in text, risky
    raise SystemExit(0)
doc = yaml.safe_load(open(sys.argv[1]))
expect = open(sys.argv[2]).read().splitlines()
assert len(doc) == len(expect), (len(doc), len(expect))
for i, exp in enumerate(expect, 1):
    val = doc[f"k{i}"]
    # 空串 yaml_scalar 输出 "" 解析为空串；其余须原样字符串
    assert isinstance(val, str) and val == exp, (i, exp, repr(val))
PYEOF
rm -f "${TMP}/v22-yaml-expect.txt"
# 环境变量全入口：GitHub API/更新源/sha/数值/控制字符
V22_ENV_OK=1
( SINGBOX_LITE_GITHUB_API='https://api.github.com/repos/SagerNet/sing-box/releases/latest' validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_LITE_GITHUB_API='https://api.github.com/repos/evil/sing-box/releases/latest' validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_CLOUDFLARED_GITHUB_API='https://attacker.example/x' validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_ACME_GITHUB_API="http://127.0.0.1:${MOCK_PORT}/acme.json" validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_LITE_UPDATE_URL='https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh' validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_LITE_UPDATE_URL='https://attacker.example/install.sh' validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_UPDATE_URL="file://${TMP}/x.sh" validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_ALLOW_FILE_UPDATE=1 SINGBOX_LITE_UPDATE_URL="file://${TMP}/x.sh" validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_LITE_UPDATE_SHA256='xyz' validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_ACME_SHA256='0000000000000000000000000000000000000000000000000000000000000000' validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_LITE_PROGRESS_DELAY='1;evil' validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
( SINGBOX_LITE_TEST_TIMEOUT='8' validate_env_overrides ) 2>/dev/null || V22_ENV_OK=0
( SINGBOX_WARP_USER_AGENT="$(printf 'ok\noutput=/tmp/x')" validate_env_overrides ) 2>/dev/null && V22_ENV_OK=0
[ "${V22_ENV_OK}" -eq 1 ] \
    && ok "v2.8.22自审计 环境变量全入口校验" \
    || bad "v2.8.22自审计 环境变量校验"
# PROGRESS_DELAY 算术注入：恶意值不得执行命令
rm -f "${TMP}/v22-arith-pwn"
( SINGBOX_LITE_PROGRESS_DELAY="x[\$(touch ${TMP}/v22-arith-pwn)]" \
    with_progress '自审计' true ) >/dev/null 2>&1 || true
if [ ! -e "${TMP}/v22-arith-pwn" ]; then
    ok "v2.8.22自审计 PROGRESS_DELAY算术注入不执行"
else bad "v2.8.22自审计 PROGRESS_DELAY算术注入"; fi
reset_cfg



# ---- v2.8.23 restore_path 吞恢复失败 + 同类自审计 ----
# 1) restore_path：cp 失败 / rm 失败 / 快照缺失 / 空与根路径
V23_DIR="${TMP}/v23-restore"; mkdir -p "${V23_DIR}/snap" "${V23_DIR}/dst"
printf 'OLD\n' > "${V23_DIR}/snap/item"
printf 'NEW\n' > "${V23_DIR}/dst/item"
( cp() { return 1; }; restore_path "${V23_DIR}/snap" item "${V23_DIR}/dst/item" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 restore_path cp失败返回1不吞错" \
    || bad "v2.8.23 restore_path cp失败仍返回0"
: > "${V23_DIR}/snap/gone-absent"
printf 'NEW\n' > "${V23_DIR}/dst/gone"
( rm() { return 1; }; restore_path "${V23_DIR}/snap" gone "${V23_DIR}/dst/gone" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 restore_path absent rm失败返回1" \
    || bad "v2.8.23 restore_path rm失败仍返回0"
V23_OK=1
restore_path "${V23_DIR}/snap" missing "${V23_DIR}/dst/missing" 2>/dev/null && V23_OK=0
restore_path "${V23_DIR}/snap" item "" 2>/dev/null && V23_OK=0
restore_path "${V23_DIR}/snap" item "/" 2>/dev/null && V23_OK=0
restore_existence "${V23_DIR}/snap" missing "${V23_DIR}/dst/missing" 2>/dev/null && V23_OK=0
[ "${V23_OK}" -eq 1 ] \
    && ok "v2.8.23 restore快照缺失/空/根路径拒绝" \
    || bad "v2.8.23 restore缺失快照未拒绝"
# 磁盘满模拟：ulimit -f 限制文件大小，cp 大文件须失败并报出
head -c 1048576 /dev/zero > "${V23_DIR}/snap/big" 2>/dev/null
( ulimit -f 16; restore_path "${V23_DIR}/snap" big "${V23_DIR}/dst/big" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 restore_path磁盘满(ulimit)失败返回1" \
    || bad "v2.8.23 restore_path磁盘满仍返回0"
# 正常恢复仍成功且内容正确
restore_path "${V23_DIR}/snap" item "${V23_DIR}/dst/item" \
    && [ "$(cat "${V23_DIR}/dst/item")" = "OLD" ] \
    && ok "v2.8.23 restore_path正常恢复内容正确" \
    || bad "v2.8.23 restore_path正常恢复"
# 2) snapshot 失败不吞：cp 失败 snapshot_path/snapshot_managed_tree 返回1
( cp() { return 1; }; snapshot_path "${V23_DIR}/snap" x "${V23_DIR}/dst/item" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 snapshot_path cp失败返回1" \
    || bad "v2.8.23 snapshot_path吞错"
# 3) cloudflared 回滚 cp 失败 -> 回滚不完整提示
mkdir -p "$(dirname "${CLOUDFLARED_BIN}")" "${UNIT_DIR}"
V23_BAK="${TMP}/v23-cf-backup"; mkdir -p "${V23_BAK}/units"
printf 'OLD-BIN\n' > "${V23_BAK}/cloudflared-bin"
printf 'NEW-BIN\n' > "${CLOUDFLARED_BIN}"; chmod +x "${CLOUDFLARED_BIN}"
for V23_U in ${KNOWN_UNITS}; do : > "${V23_BAK}/units/${V23_U}-absent"; done
: > "${V23_BAK}/logrotate-absent"
V23_OUT="$(
    cp() { return 1; }
    systemctl() { return 0; }
    restart_service() { return 0; }
    UPDATE_CLOUDFLARED_BACKUP="${V23_BAK}"
    UPDATE_CLOUDFLARED_WAS_ENABLED="enabled"
    UPDATE_CLOUDFLARED_WAS_ACTIVE="active"
    UPDATE_CLOUDFLARED_SWAP_ARMED=1
    rollback_update_cloudflared 2>&1
)"
V23_RC=$?
if [ "${V23_RC}" -ne 0 ] \
    && grep -q '恢复旧 cloudflared 二进制失败' <<< "${V23_OUT}" \
    && grep -q '回滚不完整' <<< "${V23_OUT}"; then
    ok "v2.8.23 cloudflared回滚cp失败报回滚不完整"
else bad "v2.8.23 cloudflared回滚cp失败: rc=${V23_RC} out=${V23_OUT}"; fi
# 4) 通用事务回滚 cp 失败 -> 变更回滚不完整；全 absent 成功返回0
V23_CHG="${TMP}/v23-change-backup"; mkdir -p "${V23_CHG}/units"
for V23_E in web acme logrotate sing-box-bin cloudflared-bin \
        opt-install.sh shortcut opt-marker bin-marker; do
    : > "${V23_CHG}/${V23_E}-absent"
done
: > "${V23_CHG}/log-absent"; : > "${V23_CHG}/cache-absent"
for V23_U in ${KNOWN_UNITS}; do : > "${V23_CHG}/units/${V23_U}-absent"; done
mkdir -p "${V23_CHG}/etc"; printf 'OLD-ENV\n' > "${V23_CHG}/etc/env"
V23_OUT="$(
    cp() { return 1; }
    systemctl() { return 0; }
    restart_service() { return 0; }
    reload_or_restart_service() { return 0; }
    CHANGE_BACKUP="${V23_CHG}"; CF_JOURNAL_FILE=""
    CFG_FIREWALL_RULES=""; CHANGE_OLD_FIREWALL_RULES=""
    CREATED_USER=0; SYSTEM_NGINX_WAS_ENABLED=""; SYSTEM_NGINX_WAS_ACTIVE=""
    rollback_change 2>&1
)"
V23_RC=$?
if [ "${V23_RC}" -ne 0 ] && grep -q '变更回滚不完整' <<< "${V23_OUT}"; then
    ok "v2.8.23 通用回滚cp失败报回滚不完整"
else bad "v2.8.23 通用回滚cp失败: rc=${V23_RC} out=${V23_OUT}"; fi
rm -rf "${V23_CHG}/etc"; : > "${V23_CHG}/etc-absent"
V23_OUT="$(
    systemctl() { return 0; }
    restart_service() { return 0; }
    reload_or_restart_service() { return 0; }
    CHANGE_BACKUP="${V23_CHG}"; CF_JOURNAL_FILE=""
    CFG_FIREWALL_RULES=""; CHANGE_OLD_FIREWALL_RULES=""
    CREATED_USER=0; SYSTEM_NGINX_WAS_ENABLED=""; SYSTEM_NGINX_WAS_ACTIVE=""
    rollback_change 2>&1
)"
V23_RC=$?
if [ "${V23_RC}" -eq 0 ] && ! grep -q '回滚不完整' <<< "${V23_OUT}"; then
    ok "v2.8.23 通用回滚全成功返回0"
else bad "v2.8.23 通用回滚成功路径: rc=${V23_RC} out=${V23_OUT}"; fi
mkdir -p "${ETC_DIR}" "${OPT_DIR}/bin" "${WEB_ROOT}" "${LOG_DIR}" "${CACHE_DIR}"
reset_cfg; write_env_file
# 5) 同类：remove_managed_dir / backup_cert_pair / ensure_managed_dir
mkdir -p "${TMP}/v23-del/singbox-lite"
: > "${TMP}/v23-del/singbox-lite/${MANAGED_MARKER}"
( rm() { return 1; }; remove_managed_dir "${TMP}/v23-del/singbox-lite" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 remove_managed_dir rm失败返回1" \
    || bad "v2.8.23 remove_managed_dir吞错"
V23_OUT="$(
    cert_pair_backup_worthy() { [ "$1" = "${TMP}/v23-src-cert.pem" ]; }
    cert_sans() { printf 'example.com\n'; }
    cert_enddate() { printf '2099-01-01\n'; }
    install() { return 1; }
    backup_cert_pair "${TMP}/v23-src-cert.pem" "${TMP}/v23-src-key.pem" \
        cert.pem key.pem 2>&1
)"
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 backup_cert_pair install失败返回1" \
    || bad "v2.8.23 backup_cert_pair吞错: out=${V23_OUT}"
( mkdir() { return 1; }; ensure_managed_dir "${TMP}/v23-newdir" ) 2>/dev/null
V23_RC=$?
[ "${V23_RC}" -ne 0 ] \
    && ok "v2.8.23 ensure_managed_dir mkdir失败返回1" \
    || bad "v2.8.23 ensure_managed_dir吞错"
# 6) 同类：cf_journal_rollback / remove_firewall_rules 失败累计
printf '{"kind":"tunnel","account_id":"a1","tunnel_id":"t1","name":"tn"}\n' \
    > "${TMP}/v23-journal.jsonl"
V23_OUT="$(
    cf_tunnel_delete_api() { return 1; }
    CF_JOURNAL_FILE="${TMP}/v23-journal.jsonl"
    cf_journal_rollback 2>&1
)"
V23_RC=$?
if [ "${V23_RC}" -ne 0 ] && grep -q 'Cloudflare 回滚失败' <<< "${V23_OUT}"; then
    ok "v2.8.23 cf_journal_rollback失败返回1"
else bad "v2.8.23 cf_journal_rollback吞错: rc=${V23_RC} out=${V23_OUT}"; fi
V23_OUT="$(
    firewall_remove_one() { return 1; }
    CFG_FIREWALL_RULES="ufw:443/tcp"
    remove_firewall_rules 2>&1
    printf 'rules=[%s]\n' "${CFG_FIREWALL_RULES}"
)"
V23_RC=$?
if grep -q '删除防火墙规则失败' <<< "${V23_OUT}" \
    && grep -q 'rules=\[ufw:443/tcp\]' <<< "${V23_OUT}"; then
    ok "v2.8.23 remove_firewall_rules失败保留记录"
else bad "v2.8.23 remove_firewall_rules吞错: out=${V23_OUT}"; fi
reset_cfg



# ---- v2.8.24 优选地址域名/IP/端口 + 检验优选 IP ----
reset_cfg
parse_preferred_address "" && [ "${PREF_ADDR}" = "cf.090227.xyz" ] && [ "${PREF_PORT}" = "443" ] && [ "${PREF_IS_IP}" = "0" ] \
    && ok "v2.8.24 空白默认 cf.090227.xyz:443" || bad "v2.8.24 空白默认"
parse_preferred_address "104.18.43.178:8443" && [ "${PREF_ADDR}" = "104.18.43.178" ] && [ "${PREF_PORT}" = "8443" ] && [ "${PREF_IS_IP}" = "1" ] \
    && ok "v2.8.24 IPv4:端口解析" || bad "v2.8.24 IPv4:端口"
parse_preferred_address "[2606:4700::6812:2bb2]:2053" && [ "${PREF_ADDR}" = "2606:4700::6812:2bb2" ] && [ "${PREF_PORT}" = "2053" ] \
    && ok "v2.8.24 [IPv6]:端口解析" || bad "v2.8.24 IPv6端口"
parse_preferred_address "2606:4700::6812:2bb2" && [ "${PREF_PORT}" = "443" ] \
    && ok "v2.8.24 裸IPv6默认443" || bad "v2.8.24 裸IPv6"
parse_preferred_address "CF.Example.COM:8443" && [ "${PREF_ADDR}" = "cf.example.com" ] && [ "${PREF_IS_IP}" = "0" ] \
    && ok "v2.8.24 域名:端口解析" || bad "v2.8.24 域名端口"
for V24_BAD in "1.2.3.4:99999" "1.2.3.4:0" "bad host" "a/b.com" "1.2.3.999" "[::1" "example.com:abc" $'1.2.3.4\noutput=/tmp/x'; do
    if parse_preferred_address "${V24_BAD}" 2>/dev/null; then
        bad "v2.8.24 恶意优选输入应拒绝: ${V24_BAD}"
    else
        ok "v2.8.24 恶意优选输入拒绝"
    fi
done
# 产物：IP+端口链接/YAML/JSON 解析断言
reset_cfg
CFG_FEATURES="cdn,tunnel,camo"; CFG_CDN_DOMAIN="cdn.example.com"; CFG_TUNNEL_DOMAIN="tun.example.com"
CFG_CDN_PATH="/cdnsecret"; CFG_TUNNEL_PATH="/tunsecret"; CFG_CDN_ORIGIN_PORT=36611
CFG_CDN_PREFERRED_DOMAIN="104.18.43.178"; CFG_CDN_PREFERRED_PORT=8443
mkdir -p "${ETC_DIR}/credentials"
printf '{"cdn_uuid":"11111111-1111-4111-8111-111111111111","tunnel_uuid":"22222222-2222-4222-8222-222222222222"}\n' > "${ETC_DIR}/credentials/direct.json"
V24_INFO="$(print_client_info all 2>/dev/null)"
grep -q '@104.18.43.178:8443?.*sni=cdn.example.com' <<< "${V24_INFO}" \
    && grep -q '@104.18.43.178:8443?.*sni=tun.example.com' <<< "${V24_INFO}" \
    && ok "v2.8.24 IP优选链接产物" || bad "v2.8.24 IP链接: ${V24_INFO}"
grep -q 'server: 104.18.43.178' <<< "${V24_INFO}" && grep -q 'port: 8443' <<< "${V24_INFO}" \
    && ok "v2.8.24 IP优选YAML产物" || bad "v2.8.24 IP YAML"
V24_JSON="$(node_client_outbound_json cdn direct 104.18.43.178)"
printf '%s' "${V24_JSON}" | jq -e '.server=="104.18.43.178" and .server_port==8443' >/dev/null \
    && ok "v2.8.24 IP优选JSON产物" || bad "v2.8.24 IP JSON: ${V24_JSON}"
CFG_CDN_PREFERRED_DOMAIN="2606:4700::6812:2bb2"; CFG_CDN_PREFERRED_PORT=443
V24_INFO="$(print_client_info links 2>/dev/null)"
grep -q '@\[2606:4700::6812:2bb2\]:443?' <<< "${V24_INFO}" \
    && ok "v2.8.24 IPv6优选链接方括号" || bad "v2.8.24 IPv6链接"
# 检验三路径（mock curl）
V24_OUT="$(curl() { printf '200'; }; preferred_ip_verdict 104.18.1.1 443 cdn.example.com 2>&1)"; V24_RC=$?
[ "${V24_RC}" -eq 0 ] && grep -q '可用' <<< "${V24_OUT}" \
    && ok "v2.8.24 检验200可用" || bad "v2.8.24 检验200"
V24_OUT="$(curl() { printf '403'; }; preferred_ip_verdict 162.159.1.1 443 cdn.example.com 2>&1)"; V24_RC=$?
[ "${V24_RC}" -ne 0 ] && grep -q '1034' <<< "${V24_OUT}" \
    && ok "v2.8.24 检验403提示1034" || bad "v2.8.24 检验403"
V24_OUT="$(curl() { return 28; }; preferred_ip_verdict 104.18.1.1 443 cdn.example.com 2>&1)"; V24_RC=$?
[ "${V24_RC}" -ne 0 ] && grep -q '超时' <<< "${V24_OUT}" \
    && ok "v2.8.24 检验超时" || bad "v2.8.24 检验超时"
# 旧状态兼容：无端口字段默认443，旧域名不迁移
mkdir -p "${ETC_DIR}"
printf 'STATE_VERSION=2\nFEATURES=cdn,camo\nCDN_PREFERRED_DOMAIN=cf.877774.xyz\n' > "${ENV_PATH}"
reset_cfg; read_env_file soft
[ "${CFG_CDN_PREFERRED_DOMAIN}" = "cf.877774.xyz" ] && [ "${CFG_CDN_PREFERRED_PORT}" = "443" ] \
    && ok "v2.8.24 旧状态兼容不迁移" || bad "v2.8.24 旧状态: ${CFG_CDN_PREFERRED_DOMAIN}:${CFG_CDN_PREFERRED_PORT}"
write_env_file
grep -q '^CDN_PREFERRED_PORT=443$' "${ENV_PATH}" \
    && ok "v2.8.24 新端口字段落盘" || bad "v2.8.24 端口落盘"
# 主菜单检验入口存在
grep -q '9) 检验优选 IP' "${SCRIPT_DIR}/install.sh" \
    && grep -q '检验优选 IP' "${SCRIPT_DIR}/README.md" \
    && grep -q '1034' "${SCRIPT_DIR}/README.md" \
    && ok "v2.8.24 主菜单检验入口+README" || bad "v2.8.24 菜单/README"
reset_cfg


printf '\n结果: %d 通过, %d 失败\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
