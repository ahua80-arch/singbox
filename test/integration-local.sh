#!/usr/bin/env bash
# shellcheck disable=SC2034
# singbox-lite 本地集成测试：沙箱内真实跑 nginx stream SNI 分流 +
# sing-box 多入站多用户（绑定组合） + SS2022 中转出站（本地模拟中转机）。
# 不连远程、不调真实 Cloudflare。证书为本地自签测试证书（/tmp）。
# 用法: SING_BOX_BIN=/path/to/sing-box bash test/integration-local.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB="${SING_BOX_BIN:-/tmp/singbox-lite-work/sing-box}"
if [ ! -x "${SB}" ]; then
    echo "跳过: 找不到 sing-box 二进制 (${SB})，用 SING_BOX_BIN 指定。"
    exit 0
fi
command -v nginx >/dev/null 2>&1 || { echo "跳过: 沙箱没有 nginx。"; exit 0; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-integ.XXXXXX")"
chmod 755 "${TMP}"  # nginx worker (www-data) 需要读伪装页/日志目录
PASS=0 FAIL=0
PIDS=()
cleanup() {
    set +e  # install.sh 的 set -e 会让首个 kill 失败就中断清理
    local pid
    for pid in "${PIDS[@]:-}"; do [ -n "${pid}" ] && kill "${pid}" 2>/dev/null; done
    sleep 1
    for pid in "${PIDS[@]:-}"; do [ -n "${pid}" ] && kill -9 "${pid}" 2>/dev/null; done
    [ -f "${TMP}/prefix/run/singbox-lite-nginx.pid" ] && \
        kill "$(cat "${TMP}/prefix/run/singbox-lite-nginx.pid")" 2>/dev/null
    [ -n "${DEBUG_KEEP:-}" ] && echo "保留调试目录: ${TMP}" || rm -rf "${TMP}"
}
trap cleanup EXIT
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

export SINGBOX_LITE_PREFIX="${TMP}/prefix"
mkdir -p "${SINGBOX_LITE_PREFIX}/etc/singbox-lite" \
         "${SINGBOX_LITE_PREFIX}/var/www/singbox-lite" \
         "${SINGBOX_LITE_PREFIX}/var/log/singbox-lite" \
         "${SINGBOX_LITE_PREFIX}/var/cache/singbox-lite" \
         "${SINGBOX_LITE_PREFIX}/run"
# shellcheck disable=SC1091,SC2034
source "${SCRIPT_DIR}/install.sh"
set +e

# 高位端口，避免特权与冲突
CFG_PORT=18443 HTTP_PORT=18080 CFG_CDN_ORIGIN_PORT=18448  # CDN 独立回源端口监听
CFG_ANYTLS_PORT=18449 INTERNAL_REALITY_PORT=18445 INTERNAL_HTTPS_PORT=18446 INTERNAL_HTTP_PORT=18089
CFG_FEATURES="reality,anytls,hy2,cdn,camo"
CFG_CAMO_DOMAIN="www.example.com"
CFG_CDN_DOMAIN="cdn.example.com" CFG_CDN_PATH="/integ-secret-path" CFG_CDN_PREFERRED_DOMAIN="cf.877774.xyz"
CFG_REALITY_TARGET="target.test"
CFG_HY2_OBFS_PASSWORD="integ-obfs-password"

# 双 SAN 自签测试证书 + Reality 目标站证书
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${KEY_PATH}" -out "${CERT_PATH}" -days 1 \
    -subj "/CN=${CFG_CAMO_DOMAIN}" \
    -addext "subjectAltName=DNS:${CFG_CAMO_DOMAIN},DNS:${CFG_CDN_DOMAIN}" \
    >/dev/null 2>&1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "${TMP}/target-key.pem" -out "${TMP}/target-cert.pem" -days 1 \
    -subj "/CN=${CFG_REALITY_TARGET}" \
    -addext "subjectAltName=DNS:${CFG_REALITY_TARGET}" >/dev/null 2>&1

KEYPAIR="$("${SB}" generate reality-keypair)"
CFG_REALITY_PRIVATE_KEY="$(printf '%s\n' "${KEYPAIR}" | sed -n 's/^PrivateKey:[[:space:]]*//p')"
CFG_REALITY_PUBLIC_KEY="$(printf '%s\n' "${KEYPAIR}" | sed -n 's/^PublicKey:[[:space:]]*//p')"
CFG_REALITY_SHORT_ID="$(openssl rand -hex 8)"
DIRECT_UUID="$("${SB}" generate uuid)"
CFG_HY2_OBFS=1
CFG_PUBLIC_IPV4="127.0.0.1"
gen_credentials direct all
gen_credentials relay-hk "anytls,hy2"
jq --arg uuid "${DIRECT_UUID}" \
    '.uuid = $uuid | .anytls_password = "integ-anytls-direct"
     | .hy2_password = "integ-hy2-direct"' \
    "${CREDENTIALS_DIR}/direct.json" > "${TMP}/direct.json"
mv "${TMP}/direct.json" "${CREDENTIALS_DIR}/direct.json"
jq '.anytls_password = "integ-anytls-relay" | .hy2_password = "integ-hy2-relay"' \
    "${CREDENTIALS_DIR}/relay-hk.json" > "${TMP}/relay-cred.json"
mv "${TMP}/relay-cred.json" "${CREDENTIALS_DIR}/relay-hk.json"
chmod 600 "${CREDENTIALS_DIR}/direct.json" "${CREDENTIALS_DIR}/relay-hk.json"

# 中转出站: SS2022 连本地模拟中转机
RELAY_PSK="$(openssl rand -base64 16 | tr -d '\n')"
mkdir -p "${OUTBOUNDS_DIR}"
cat > "${OUTBOUNDS_DIR}/relay-hk.json" <<EOF
{"type":"shadowsocks","tag":"relay-hk","server":"127.0.0.1","server_port":18388,
 "method":"2022-blake3-aes-128-gcm","password":"${RELAY_PSK}"}
EOF

write_singbox_config "${TMP}/server.json"
# 测试专用: Reality handshake 指向本地目标站（生产为目标域名:443）
python3 - "${TMP}/server.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
cfg["log"]["level"] = "info"
# 本地集成目标是 127.0.0.1，按设计会被内网拦截规则拒绝；此处移除该条
# 只测连通性（拦截规则本身由单元测试覆盖）。
cfg["route"]["rules"] = [r for r in cfg["route"]["rules"] if "ip_cidr" not in r]
for inb in cfg["inbounds"]:
    if inb["tag"] == "vless-reality-in":
        inb["tls"]["reality"]["handshake"] = {"server": "127.0.0.1", "server_port": 18447}
json.dump(cfg, open(sys.argv[1], "w"))
PY
write_nginx_config "${TMP}/nginx.conf"
write_camo_site "${WEB_ROOT}"
chmod 755 "${SINGBOX_LITE_PREFIX}"
chmod -R a+rX "${SINGBOX_LITE_PREFIX}/var"  # 沙箱 umask 0007，nginx worker 需读

"${SB}" check -c "${TMP}/server.json" && ok "sing-box check 多入站绑定组合配置" || bad "sing-box check 配置"
nginx -t -c "${TMP}/nginx.conf" -q && ok "nginx -t SNI 分流配置" || bad "nginx -t 配置"

# 模拟中转机（SS2022 入站）+ Reality 目标站 + 目标 HTTP 服务
cat > "${TMP}/relay.json" <<EOF
{"log":{"level":"warn"},"inbounds":[{"type":"shadowsocks","listen":"127.0.0.1",
"listen_port":18388,"method":"2022-blake3-aes-128-gcm","password":"${RELAY_PSK}"}],
"outbounds":[{"type":"direct","tag":"direct"}]}
EOF
cat > "${TMP}/target-server.py" <<'PY'
import http.server, ssl
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/tmp/target-cert.pem", "/tmp/target-key.pem")
ctx.minimum_version = ssl.TLSVersion.TLSv1_3
ctx.set_alpn_protocols(['h2', 'http/1.1'])
srv = http.server.HTTPServer(("127.0.0.1", 18447), http.server.SimpleHTTPRequestHandler)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY
sed -i "s#/tmp/target-#${TMP}/target-#g" "${TMP}/target-server.py"
mkdir -p "${TMP}/www" && echo "dest-ok" > "${TMP}/www/index.html"

"${SB}" run -c "${TMP}/relay.json" >"${TMP}/relay.log" 2>&1 & RELAY_PID=$!; PIDS+=("${RELAY_PID}")
python3 "${TMP}/target-server.py" >"${TMP}/target.log" 2>&1 & PIDS+=($!)
python3 -m http.server 18081 --bind 127.0.0.1 --directory "${TMP}/www" >"${TMP}/http.log" 2>&1 & PIDS+=($!)
"${SB}" run -c "${TMP}/server.json" >"${TMP}/server.log" 2>&1 & PIDS+=($!)
nginx -c "${TMP}/nginx.conf" -g 'daemon off;' >"${TMP}/nginx.log" 2>&1 & PIDS+=($!)
sleep 2

DEST_IP="127.0.0.1"  # 沙箱 host IP 直连不通；auth_user 路由与目标是否回环无关
curl_noproxy() { env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u no_proxy -u NO_PROXY curl -s --max-time 8 "$@"; }

# 伪装站 SNI
BODY="$(curl_noproxy -k --resolve "${CFG_CAMO_DOMAIN}:${CFG_PORT}:127.0.0.1" \
    "https://${CFG_CAMO_DOMAIN}:${CFG_PORT}/" || true)"
printf '%s' "${BODY}" | grep -q 'Employee Sign In' \
    && ok "伪装站 SNI 返回网页" || bad "伪装站 SNI 返回网页"
# 未知 SNI -> 伪装站（证书为伪装域名，自签需 -k）
BODY="$(curl_noproxy -k --resolve "unknown.example.org:${CFG_PORT}:127.0.0.1" \
    "https://unknown.example.org:${CFG_PORT}/" || true)"
printf '%s' "${BODY}" | grep -q 'Employee Sign In' \
    && ok "未知 SNI 落到伪装站" || bad "未知 SNI 落到伪装站"
# 80 跳转
CODE="$(curl_noproxy -o /dev/null -w '%{http_code} %{redirect_url}' \
    "http://127.0.0.1:${HTTP_PORT}/abc" || true)"
[ "${CODE}" = "301 https://${CFG_CAMO_DOMAIN}/abc" ] \
    && ok "80 跳转伪装站" || bad "80 跳转伪装站: ${CODE}"
# 浏览器直访 AnyTLS 独立端口: 无 fallback，空响应；伪装站本体在主端口
if curl_noproxy -k --resolve "${CFG_CAMO_DOMAIN}:${CFG_ANYTLS_PORT}:127.0.0.1" \
    "https://${CFG_CAMO_DOMAIN}:${CFG_ANYTLS_PORT}/" >/dev/null 2>&1; then
    bad "AnyTLS 端口浏览器访问应为空响应（无 fallback）"
else
    ok "AnyTLS 独立端口浏览器访问为空响应（无 fallback，已知限制）"
fi
# masquerade 内部 HTTP 服务应返回伪装网页
BODY="$(curl_noproxy "http://127.0.0.1:${INTERNAL_HTTP_PORT}/" || true)"
printf '%s' "${BODY}" | grep -q 'Employee Sign In' \
    && ok "Hy2 masquerade 内部 HTTP 返回伪装网页" || bad "Hy2 masquerade 内部 HTTP"
# Reality SNI 未认证探针: 应拿到目标站证书（fallback 转发）
SUBJECT="$(echo | timeout 5 openssl s_client -connect "127.0.0.1:${CFG_PORT}" \
    -servername "${CFG_REALITY_TARGET}" 2>/dev/null | grep -m1 '^subject=' || true)"
printf '%s' "${SUBJECT}" | grep -q "${CFG_REALITY_TARGET}" \
    && ok "Reality SNI 探针拿到目标站证书" || bad "Reality SNI 探针证书: ${SUBJECT}"

# 客户端: Reality-direct / AnyTLS-relay-hk / Hy2-direct / Hy2-relay-hk
make_client() { # $1 文件 $2 socks端口 $3 outbound JSON
    cat > "$1" <<EOF
{"log":{"level":"warn"},
 "inbounds":[{"type":"socks","listen":"127.0.0.1","listen_port":$2}],
 "outbounds":[$3],
 "route":{"final":"proxy"}}
EOF
}
make_client "${TMP}/c-reality.json" 11080 "{\"type\":\"vless\",\"tag\":\"proxy\",\"server\":\"127.0.0.1\",\"server_port\":${CFG_PORT},\"uuid\":\"${DIRECT_UUID}\",\"flow\":\"xtls-rprx-vision\",\"tls\":{\"enabled\":true,\"server_name\":\"${CFG_REALITY_TARGET}\",\"utls\":{\"enabled\":true,\"fingerprint\":\"chrome\"},\"reality\":{\"enabled\":true,\"public_key\":\"${CFG_REALITY_PUBLIC_KEY}\",\"short_id\":\"${CFG_REALITY_SHORT_ID}\" }}}"
make_client "${TMP}/c-anytls.json" 11081 "{\"type\":\"anytls\",\"tag\":\"proxy\",\"server\":\"127.0.0.1\",\"server_port\":${CFG_ANYTLS_PORT},\"password\":\"integ-anytls-relay\",\"tls\":{\"enabled\":true,\"server_name\":\"${CFG_CAMO_DOMAIN}\",\"insecure\":true,\"utls\":{\"enabled\":true,\"fingerprint\":\"chrome\"}}}"
make_client "${TMP}/c-hy2.json" 11082 "{\"type\":\"hysteria2\",\"tag\":\"proxy\",\"server\":\"127.0.0.1\",\"server_port\":${CFG_PORT},\"password\":\"integ-hy2-direct\",\"obfs\":{\"type\":\"salamander\",\"password\":\"${CFG_HY2_OBFS_PASSWORD}\"},\"tls\":{\"enabled\":true,\"server_name\":\"${CFG_CAMO_DOMAIN}\",\"insecure\":true}}"
make_client "${TMP}/c-hy2-relay.json" 11083 "{\"type\":\"hysteria2\",\"tag\":\"proxy\",\"server\":\"127.0.0.1\",\"server_port\":${CFG_PORT},\"password\":\"integ-hy2-relay\",\"obfs\":{\"type\":\"salamander\",\"password\":\"${CFG_HY2_OBFS_PASSWORD}\"},\"tls\":{\"enabled\":true,\"server_name\":\"${CFG_CAMO_DOMAIN}\",\"insecure\":true}}"
CDN_UUID="$(cred_field direct cdn_uuid)"
make_client "${TMP}/c-cdn.json" 11084 "{\"type\":\"vless\",\"tag\":\"proxy\",\"server\":\"127.0.0.1\",\"server_port\":${CFG_CDN_ORIGIN_PORT},\"uuid\":\"${CDN_UUID}\",\"tls\":{\"enabled\":true,\"server_name\":\"${CFG_CDN_DOMAIN}\",\"insecure\":true,\"utls\":{\"enabled\":true,\"fingerprint\":\"chrome\"}},\"transport\":{\"type\":\"ws\",\"path\":\"${CFG_CDN_PATH}\",\"headers\":{\"Host\":\"${CFG_CDN_DOMAIN}\"}}}"
for c in reality anytls hy2 hy2-relay cdn; do
    "${SB}" run -c "${TMP}/c-${c}.json" >"${TMP}/c-${c}.log" 2>&1 & PIDS+=($!)
done
sleep 2
via_socks() { curl_noproxy --socks5-hostname "127.0.0.1:$1" "http://${DEST_IP}:18081/" || true; }
[ "$(via_socks 11080)" = "dest-ok" ] \
    && ok "Reality-direct 经 stream 透传连通" || bad "Reality-direct 连通"
[ "$(via_socks 11081)" = "dest-ok" ] \
    && ok "AnyTLS 独立端口 relay-hk 经 SS2022 中转连通" || bad "AnyTLS-relay-hk 连通"
# 沙箱可能禁止 UDP socket（EPERM），此时 Hy2 无法本地实测，跳过并标注
if python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("127.0.0.1",0)); s.sendto(b"x",s.getsockname())' 2>/dev/null; then
    [ "$(via_socks 11082)" = "dest-ok" ] \
        && ok "Hy2-direct UDP 连通" || bad "Hy2-direct 连通"
    [ "$(via_socks 11083)" = "dest-ok" ] \
        && ok "Hy2-relay-hk 经中转连通" || bad "Hy2-relay-hk 连通"
else
    echo "skip Hy2 UDP 连通（沙箱禁止 UDP socket，需测试机实测）"
fi

[ "$(via_socks 11084)" = "dest-ok" ] \
    && ok "CDN-direct WS 经 nginx 反代连通" || bad "CDN-direct 连通"
# CDN 域名普通路径走伪装站
BODY="$(curl_noproxy -k --resolve "${CFG_CDN_DOMAIN}:${CFG_CDN_ORIGIN_PORT}:127.0.0.1" \
    "https://${CFG_CDN_DOMAIN}:${CFG_CDN_ORIGIN_PORT}/" || true)"
printf '%s' "${BODY}" | grep -q 'Employee Sign In' \
    && ok "CDN 域名非秘密路径走伪装站" || bad "CDN 域名非秘密路径走伪装站"

# 停掉中转机: relay 节点应失败，direct 节点不受影响（证明 auth_user 路由区分）
kill "${RELAY_PID}" 2>/dev/null; sleep 1
if [ "$(via_socks 11081)" = "dest-ok" ]; then
    bad "中转停机后 AnyTLS-relay-hk 应失败"
else
    ok "中转停机后 AnyTLS-relay-hk 失败（auth_user 路由生效）"
fi
[ "$(via_socks 11080)" = "dest-ok" ] \
    && ok "中转停机后 Reality-direct 不受影响" || bad "中转停机后 direct 不受影响"

printf '\n结果: %d 通过, %d 失败\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
