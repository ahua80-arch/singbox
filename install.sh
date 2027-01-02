#!/usr/bin/env bash
# singbox-lite: 全二进制轻量版节点（sing-box，选 CDN/伪装站另加
# nginx，选 Tunnel 另加 cloudflared），不用 Docker、不用面板。
#
# 安装先选协议（默认一个都不选，至少选一个），按最高档决定流程：
# 一档免域名 Reality+SS2022（不输 CF API、不建伪装站、不装 nginx，
# Reality 直听主端口）；二档 CDN/Tunnel 需 Cloudflare 域名但不建
# 伪装站；三档独立 AnyTLS/Hy2 需 Cloudflare 域名+伪装站。混合
# 勾选按最高档；后加协议升档、删协议不反向迁移。中转机同样全
# 功能安装、任选协议作中转入站：
#   reality  Reality（内层 VLESS+Vision 默认 / AnyTLS 可选），
#            SNI 为用户输入的域名（不扫描、不验可用性）
#   anytls   AnyTLS 独立 TCP 端口（默认随机高位 20000-59999，
#            可自定），TLS 用伪装域名+证书，
#            填充方案每台随机（服务端下发，客户端零改动）
#   hy2      Hysteria2 UDP，TLS 用伪装域名+证书，混淆默认 gecko
#            （Salamander 可选，存量保持原类型不迁移），
#            masquerade 指向伪装站
#   cdn      VLESS+WS 经 Cloudflare 橙云回源，任意回源端口 + Origin Rule，
#            客户端统一显示优选域名 cf.090227.xyz:443
#   tunnel   VLESS+WS 经 Cloudflare Tunnel（可选，选了才装 cloudflared/建隧道）
#   ss2022   SS2022 多用户入站（也可作中转入站；随机端口 20000-59999）
#   camo     公司内部门户伪装站（每台随机身份/文案/结构；登录框
#            不收集、不传输任何输入）
#
# WARP 可选（默认关）：direct 用户访问指定域名改走 Cloudflare WARP
# （免费临时账号注册），中转用户不受影响。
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
# 全局关闭 pathname expansion（glob）：脚本多处对用户输入做未引用
# 分词（协议/绑定/WARP 域名/query 参数等），输入含 * ? [ 时绝不能
# 被当前目录文件名展开改写（如 *.example.com）。意向 glob（列
# outbounds/*.json、证书备份、删除已知条目等）只在子 shell 里
# 局部 set +f 开启。case/参数展开的模式匹配不受 set -f 影响。
set -f

SCRIPT_VERSION="3.3.14"
# 需要 repair 才生效的最低版本界线：脚本更新跨过此版本时询问
# 是否立即 repair（新配置/新状态靠 repair 重生成才启用）。
# 以后哪个版本改动需要 repair 生效，就把界线抬到那个版本；
# 纯文案/菜单改动不抬。更新时从下载到的新脚本读此值判断，
# 旧脚本没有此常量也不影响（判断逻辑在新版更新流程里）。
REPAIR_SINCE="2.8.7"
STATE_VERSION="2"
REPO_URL="https://github.com/ahua80-arch/singbox"
DEFAULT_UPDATE_URL="https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh"

PREFIX="${SINGBOX_LITE_PREFIX:-}"
OPT_DIR="${PREFIX}/opt/singbox-lite"
BIN_PATH="${OPT_DIR}/bin/sing-box"
CLOUDFLARED_BIN="${OPT_DIR}/bin/cloudflared"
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
TUNNEL_TOKEN_PATH="${ETC_DIR}/cloudflared-token"
RENEW_STATUS_PATH="${ETC_DIR}/renew-status"
RENEW_RELOAD_FAIL_PATH="${ETC_DIR}/renew-reload-failed"
UPDATE_CACHE_PATH="${ETC_DIR}/update-check-cache"
# 自动检查更新结果缓存有效期（秒）：6 小时内进菜单直接用缓存，
# 不重复打未认证 GitHub API（60 次/小时/IP，频繁进菜单会打满
# 额度后每次误报检查失败）；手动 check-update 绕过缓存强制实查。
UPDATE_CACHE_TTL=21600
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
CLOUDFLARED_GITHUB_API_LATEST="https://api.github.com/repos/cloudflare/cloudflared/releases/latest"
CF_API_BASE="${SINGBOX_CF_API_BASE:-https://api.cloudflare.com/client/v4}"
# 去尾斜杠：请求拼接为 ${CF_API_BASE}${path}（path 以 / 开头），
# 尾斜杠会拼出双斜杠。
while [ "${CF_API_BASE}" != "${CF_API_BASE%/}" ]; do
    CF_API_BASE="${CF_API_BASE%/}"
done
WARP_API_HOST="${SINGBOX_WARP_API_HOST:-https://api.cloudflareclient.com}"
# WARP 注册无公开的客户端版本查询接口：内置已知版本候选（新→旧），
# 注册被版本相关错误拒绝时自动换下一候选重试，成功版本存状态优先用。
# 格式: 接口路径|CF-Client-Version|User-Agent
WARP_CLIENT_CANDIDATES="v0a5641|a-6.38.9-5641|1.1.1.1/6.38.9-5641 (Android 16.0.0)
v0a2158|a-7.21-0721|okhttp/3.12.1
v0a2158|a-6.10-2158|okhttp/3.12.1"
ACME_VERSION="3.1.8"
# 固定版本 tarball 的 sha256（与 FreeBSD ports distinfo 记录一致，
# 升级 ACME_VERSION 时必须同步更新此哈希；校验不过拒绝解压）。
ACME_SHA256="86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7"
ACME_TARBALL_URL="https://github.com/acmesh-official/acme.sh/archive/refs/tags/${ACME_VERSION}.tar.gz"
ACME_GITHUB_API_LATEST="https://api.github.com/repos/acmesh-official/acme.sh/releases/latest"
DEFAULT_CDN_PREFERRED_DOMAIN="cf.090227.xyz"
# DDNS 单地址族探测失败不立即当消失删 DNS：连续失败达到此
# 次数（定时器 5 分钟一轮，约 10-15 分钟）才确认地址族消失。
DDNS_MISS_THRESHOLD=3

DEFAULT_PORT=443
# 旧版本 AnyTLS 默认端口：仅用于存量已启用 AnyTLS、但状态
# 缺 ANYTLS_PORT 时按当时实际默认值兼容读取；新装/新加不用它。
LEGACY_ANYTLS_PORT=8443
INTERNAL_REALITY_PORT=10444
INTERNAL_HTTPS_PORT=11443
INTERNAL_HTTP_PORT=18080
INTERNAL_CDN_WS_PORT=10446
INTERNAL_TUNNEL_WS_PORT=10447
HTTP_PORT=80
PROTOCOL_FEATURE_LIST=(reality anytls hy2 cdn tunnel ss2022)
PROTOCOL_FEATURES="$(printf '%s ' "${PROTOCOL_FEATURE_LIST[@]}")"
PROTOCOL_FEATURES="${PROTOCOL_FEATURES% }"
# 全部功能（含伪装站 camo，恒排最后：删 CDN 保留证书域名后
# 再清 camo，主域名才不会被误清）与直连协议子集（地址用本机
# v4/v6 的四协议，顺序与 PROTOCOL_FEATURE_LIST 一致）。数组形式
# 供循环用，不受调用方 IFS 影响；字符串形式供成员判断/拼接。
ALL_FEATURE_LIST=("${PROTOCOL_FEATURE_LIST[@]}" camo)
ALL_FEATURES="${PROTOCOL_FEATURES} camo"
DIRECT_PROTOCOL_LIST=(reality anytls hy2 ss2022)
DIRECT_PROTOCOLS="$(printf '%s ' "${DIRECT_PROTOCOL_LIST[@]}")"
DIRECT_PROTOCOLS="${DIRECT_PROTOCOLS% }"
# 随机高位端口范围（AnyTLS/SS2022/CDN 回源默认）。
RANDOM_PORT_MIN=20000
RANDOM_PORT_MAX=59999
# systemd unit 名单一来源。
UNIT_SINGBOX="singbox-lite.service"
UNIT_NGINX="singbox-lite-nginx.service"
UNIT_CLOUDFLARED="singbox-lite-cloudflared.service"
UNIT_DDNS="singbox-lite-ddns.service"
UNIT_DDNS_TIMER="singbox-lite-ddns.timer"
UNIT_RENEW="singbox-lite-renew.service"
UNIT_RENEW_TIMER="singbox-lite-renew.timer"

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
CLI_REALITY_INNER=""
CLI_BIND_FEATURES=""
CLI_BIND_SET=0
CLI_NODE_NAME_PREFIX=""
CLI_NODE_NAME_PREFIX_SET=0
FIREWALL_AUTO_CLI=""
INSTALL_ARMED=0
INSTALL_OK=0
TMP_DIR=""
TMP_OWNER_PID=""
DL_TMP=""
DL_TMP_OWNER_PID=""
CREATED_USER=0
DOWNLOADED_VERSION=""
CHANGE_BACKUP=""
INSTALL_BACKUP=""
# 回滚快照持久化也失败时置 1：cleanup_tmp 不删临时目录，
# 快照留在原地供手动恢复（双重失败不丢最后一份）。
KEEP_TMP=0
# sing-box 更新事务（cmd_update_singbox）：临时新配置/旧配置备份
# 在 ETC_DIR 下（含凭据），中断时 trap 须清理；已开始换二进制/
# 配置后中断须恢复旧二进制+旧配置并重启，不能只清临时文件。
UPDATE_SINGBOX_NEW_CFG=""
UPDATE_SINGBOX_OLD_CFG_BAK=""
UPDATE_SINGBOX_OLD_BIN=""
UPDATE_SINGBOX_SWAP_ARMED=0
# cloudflared 更新事务（cmd_update_cloudflared）：换二进制前
# 快照旧二进制 + 全部 units/logrotate（write_units 会整套
# 重写）+ cloudflared 服务 enable/active 状态；启动失败或
# 中断时同步恢复旧二进制与旧 unit 并按原状态启停，不能
# 留下新 unit 配旧二进制（或反之）的混搭。
UPDATE_CLOUDFLARED_BACKUP=""
UPDATE_CLOUDFLARED_WAS_ENABLED=""
UPDATE_CLOUDFLARED_WAS_ACTIVE=""
UPDATE_CLOUDFLARED_SWAP_ARMED=0
READ_ENV_WARNED_KEYS=" "
CF_HTTP_CODE=""
CF_ZONES_JSON="[]"
CF_MISSING_PERMISSIONS=""
CF_OPTIONAL_MISSING=""
PENDING_OUTBOUND_NAMES=()
PENDING_OUTBOUND_FILES=()
PENDING_OUTBOUND_BINDINGS=()
CLI_OUTBOUND_SPECS=()
CLI_WARP_MODE=""
CLI_WARP_DOMAINS=""
INSTALL_INTERACTIVE=0
TRAP_RUNNING=0
MENU_MODE=0
CF_JOURNAL_FILE=""
# DNS 冲突覆盖已确认清单（" zone_id:域名 "）：用户在冲突选项里
# 选了覆盖（或 --yes）才记，upsert 时才据此删 CNAME/多条记录；
# 只在本次进程内有效，不落状态文件。
DNS_OVERWRITE_APPROVED=" "
CHANGE_OLD_FIREWALL_RULES=""
SYSTEM_NGINX_WAS_ACTIVE=""
SYSTEM_NGINX_WAS_ENABLED=""
LOCK_HELD=0
LOCK_MODE=""
LOCK_OWNER_PID=""
LOCK_DIR_PATH=""
LOCK_TOKEN=""
DANGER_CONFIRMED_HASHES=" "
CFG_B64_CORRUPT_FIELDS=""
# 安装选域名时用户已明确接受备份证书域名：签发阶段复用同一
# 备份不再重复询问。只在本次安装进程内有效，不落状态文件。
BACKUP_CAMO_REUSE_APPROVED=0
BACKUP_CAMO_DOMAIN="" BACKUP_CAMO_ZONE="" BACKUP_CAMO_PREFIX=""
BACKUP_CAMO_SANS="" BACKUP_CAMO_ENDDATE=""
BACKUP_CAMO_CERT="" BACKUP_CAMO_KEY=""
BACKUP_DETECTED_DOMAIN="" BACKUP_DETECTED_SANS=""
BACKUP_DETECTED_ENDDATE="" BACKUP_DETECTED_REASON=""

# 状态字段注册表：CFG_* 字段的单一来源，驱动默认值
# （reset_cfg）、写入前换行校验（write_env_file 的
# env_value_safe 清单）、状态文件写入顺序/编码
# （write_env_file）、状态文件读取映射（read_env_file）与
# 读取后规范化（read_env_file / normalize_cfg_ports）。
# 每行格式: 状态键|CFG变量|默认值|编码|校验序|规范化|模式
#   编码: plain 原样 / b64 落盘 base64 / meta 写脚本常量
#   校验序: 0=不做 env_value_safe 检查；>0 为检查顺序
#           （与注册表化前清单顺序一致，多字段同时非法时
#           先报哪个不变）
#   规范化: - 无 / domain 域名小写去末尾点 / number 去前导零
#           / port 合法才去前导零 / lower 小写 / source 枚举
#           manual|auto 否则清空 / ddns 非数字归 0 后去前导零
#           / hy2type 小写+枚举 / warpmode 小写+旧别名归一
#           / realityinner 只小写（非法值保留，由校验明确报错，
#           不静默清空改语义）
#   模式: rw 读写 / meta STATE_VERSION、SCRIPT_VERSION
#         readonly 只读旧键（NODE_DOMAIN，不写回）
#         ignore 旧键忽略（NODE_PREFIX、WARP_ORG、WARP_EMAIL）
#         memory 仅内存不落盘（状态键为 -）
# 默认值 @DEFAULT_PORT@ / @DEFAULT_CDN_PREFERRED_DOMAIN@
# 在 reset_cfg 里展开对应常量。落盘字段顺序即注册表 rw/meta
# 顺序，与注册表化前逐字一致；新增字段只加一行。
CFG_FIELD_REGISTRY=(
    "STATE_VERSION|CFG_STATE_VERSION||meta|0|-|meta"
    "SCRIPT_VERSION|CFG_STATE_SCRIPT_VERSION||meta|0|-|meta"
    "CLOUDFLARE_TOKEN|CFG_TOKEN||plain|1|-|rw"
    "ZONE_NAME|CFG_ZONE||plain|2|domain|rw"
    "CAMO_ZONE_NAME|CFG_CAMO_ZONE||plain|3|domain|rw"
    "SEPARATE_CAMO_ZONE|CFG_SEPARATE_CAMO_ZONE|0|plain|0|number|rw"
    "CAMO_PREFIX|CFG_CAMO_PREFIX||plain|4|domain|rw"
    "CDN_PREFIX|CFG_CDN_PREFIX||plain|5|domain|rw"
    "CAMO_DOMAIN|CFG_CAMO_DOMAIN||plain|6|domain|rw"
    "CDN_DOMAIN|CFG_CDN_DOMAIN||plain|7|domain|rw"
    "TUNNEL_PREFIX|CFG_TUNNEL_PREFIX||plain|8|domain|rw"
    "TUNNEL_DOMAIN|CFG_TUNNEL_DOMAIN||plain|9|domain|rw"
    "TUNNEL_ZONE_NAME|CFG_TUNNEL_ZONE||plain|10|domain|rw"
    "TUNNEL_PATH|CFG_TUNNEL_PATH||plain|11|-|rw"
    "TUNNEL_ID|CFG_TUNNEL_ID||plain|12|-|rw"
    "CF_ACCOUNT_ID|CFG_CF_ACCOUNT_ID||plain|13|-|rw"
    "TUNNEL_NAME|CFG_TUNNEL_NAME||plain|14|-|rw"
    "FEATURES|CFG_FEATURES||plain|15|-|rw"
    "SINGBOX_PORT|CFG_PORT|@DEFAULT_PORT@|plain|0|port|rw"
    "ANYTLS_PORT|CFG_ANYTLS_PORT||plain|0|port|rw"
    "CDN_ORIGIN_PORT|CFG_CDN_ORIGIN_PORT||plain|0|port|rw"
    "CDN_PREFERRED_DOMAIN|CFG_CDN_PREFERRED_DOMAIN|@DEFAULT_CDN_PREFERRED_DOMAIN@|plain|16|preferred|rw"
    "CDN_PREFERRED_PORT|CFG_CDN_PREFERRED_PORT|443|plain|0|port|rw"
    "CDN_PATH|CFG_CDN_PATH||plain|17|-|rw"
    "CDN_RETAINED|CFG_CDN_RETAINED|0|plain|0|number|rw"
    "REALITY_DOMAIN|CFG_REALITY_TARGET||plain|18|domain|rw"
    "REALITY_UUID|CFG_REALITY_UUID||plain|0|-|rw"
    "REALITY_PRIVATE_KEY_B64|CFG_REALITY_PRIVATE_KEY||b64|0|-|rw"
    "REALITY_PUBLIC_KEY|CFG_REALITY_PUBLIC_KEY||plain|19|-|rw"
    "REALITY_SHORT_ID|CFG_REALITY_SHORT_ID||plain|20|-|rw"
    "REALITY_INNER|CFG_REALITY_INNER||plain|49|realityinner|rw"
    "HY2_OBFS|CFG_HY2_OBFS|1|plain|0|number|rw"
    "HY2_OBFS_TYPE|CFG_HY2_OBFS_TYPE||plain|42|hy2type|rw"
    "HY2_GECKO_MIN|CFG_HY2_GECKO_MIN||plain|43|number|rw"
    "HY2_GECKO_MAX|CFG_HY2_GECKO_MAX||plain|44|number|rw"
    "HY2_OBFS_PASSWORD_B64|CFG_HY2_OBFS_PASSWORD||b64|0|-|rw"
    "ANYTLS_PADDING|CFG_ANYTLS_PADDING||plain|41|-|rw"
    "SS_PORT|CFG_SS_PORT||plain|0|port|rw"
    "SS_SERVER_PSK_B64|CFG_SS_SERVER_PSK||b64|0|-|rw"
    "SS_ALLOW_IP|CFG_SS_ALLOW_IP||plain|21|-|rw"
    "PUBLIC_IPV4|CFG_PUBLIC_IPV4||plain|22|-|rw"
    "PUBLIC_IPV6|CFG_PUBLIC_IPV6||plain|23|-|rw"
    "PUBLIC_IPV4_SOURCE|CFG_PUBLIC_IPV4_SOURCE||plain|24|source|rw"
    "PUBLIC_IPV6_SOURCE|CFG_PUBLIC_IPV6_SOURCE||plain|25|source|rw"
    "DDNS_MISS_IPV4|CFG_DDNS_MISS_IPV4|0|plain|27|ddns|rw"
    "DDNS_MISS_IPV6|CFG_DDNS_MISS_IPV6|0|plain|28|ddns|rw"
    "NODE_NAME_PREFIX|CFG_NODE_NAME_PREFIX||plain|26|-|rw"
    "ACME_EMAIL|CFG_ACME_EMAIL||plain|29|-|rw"
    "VERSION|CFG_VERSION||plain|30|-|rw"
    "USER_CREATED|CFG_USER_CREATED|0|plain|0|number|rw"
    "NGINX_INSTALLED_BY_US|CFG_NGINX_BY_US|0|plain|0|number|rw"
    "SSL_ORIGINAL|CFG_SSL_ORIGINAL||plain|31|lower|rw"
    "SSL_CHANGED|CFG_SSL_CHANGED|0|plain|0|number|rw"
    "CAMO_SSL_ORIGINAL|CFG_CAMO_SSL_ORIGINAL||plain|32|lower|rw"
    "CAMO_SSL_CHANGED|CFG_CAMO_SSL_CHANGED|0|plain|0|number|rw"
    "CAMO_COMPANY|CFG_CAMO_COMPANY||plain|33|-|rw"
    "CAMO_THEME|CFG_CAMO_THEME||plain|34|-|rw"
    "CAMO_NEWS_DAYS|CFG_CAMO_NEWS_DAYS||plain|35|-|rw"
    "CAMO_UPTIME|CFG_CAMO_UPTIME||plain|36|-|rw"
    "CAMO_EMPLOYEES|CFG_CAMO_EMPLOYEES||plain|37|-|rw"
    "CAMO_OFFICES|CFG_CAMO_OFFICES||plain|38|-|rw"
    "CAMO_EXT|CFG_CAMO_EXT||plain|39|-|rw"
    "CAMO_PAGE_SEED|CFG_CAMO_PAGE_SEED||plain|40|-|rw"
    "FIREWALL_RULES|CFG_FIREWALL_RULES||plain|45|-|rw"
    "WARP_ENABLED|CFG_WARP_ENABLED|0|plain|0|number|rw"
    "WARP_MODE|CFG_WARP_MODE||plain|46|warpmode|rw"
    "WARP_DOMAINS|CFG_WARP_DOMAINS||plain|47|-|rw"
    "WARP_READY|CFG_WARP_READY|0|plain|0|number|rw"
    "WARP_CLIENT|CFG_WARP_CLIENT||plain|48|-|rw"
    "NODE_DOMAIN|CFG_LEGACY_NODE_DOMAIN||plain|0|domain|readonly"
    "NODE_PREFIX|-||plain|0|-|ignore"
    "WARP_ORG|-||plain|0|-|ignore"
    "WARP_EMAIL|-||plain|0|-|ignore"
    "-|CFG_CAMO_ZONE_ID||plain|0|-|memory"
    "-|CFG_NODE_NAME_PREFIX_SET|0|plain|0|-|memory"
    "-|CFG_TUNNEL_ZONE_ID||plain|0|-|memory"
    "-|CAMO_PREFIX_AUTO|0|plain|0|-|memory"
    "-|CFG_ZONE_ID||plain|0|-|memory"
)

reset_cfg() {
    local _entry _key _var _default _enc _safe _norm _mode
    for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
        IFS='|' read -r _key _var _default _enc _safe _norm _mode \
            <<< "${_entry}"
        [ "${_var}" != "-" ] || continue
        case "${_default}" in
            @DEFAULT_PORT@) _default="${DEFAULT_PORT}" ;;
            @DEFAULT_CDN_PREFERRED_DOMAIN@)
                _default="${DEFAULT_CDN_PREFERRED_DOMAIN}" ;;
        esac
        printf -v "${_var}" '%s' "${_default}"
    done
    CFG_B64_CORRUPT_FIELDS=""
    BACKUP_CAMO_REUSE_APPROVED=0
    DNS_OVERWRITE_APPROVED=" "
}
reset_cfg

# 输出提示行之间空一行（太密集眼睛累）：log/warn 每条后空一行，
# prompt_read 读完输入后补空行（见下），菜单/节点池/状态汇总
# 同样行间空一行。YAML/JSON/链接本身格式不受影响。
log()  { printf '%s\n\n' "$*"; }
warn() { printf '警告: %s\n\n' "$*" >&2; }
die()  { printf '错误: %s\n\n' "$*" >&2; exit 1; }

warp_api_base_allowed() {
    # $1 WARP API base（含路径，如官方 .../v0a2158 或本机
    # mock）：只允许官方 https://api.cloudflareclient.com
    # 或本机 127.0.0.1/localhost（严格正则防 userinfo 形态）。
    printf '%s' "$1" | grep -Eq \
        '^https://api\.cloudflareclient\.com(/[A-Za-z0-9._~/-]*)?$|^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'
}

warp_api_host_allowed() {
    # $1 WARP API host（不含路径，后拼 /<api_path>）：同上
    # 只允许官方或本机 mock。
    printf '%s' "$1" | grep -Eq \
        '^https://api\.cloudflareclient\.com/?$|^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?/?$'
}

validate_env_overrides() {
    # 环境变量覆盖校验（main 入口执行，source 测试不触发）：
    # 这些变量以 root 身份决定路径与 API 目标，含控制字符/
    # 换行可注入 systemd unit 或把 CF Token 发往第三方，
    # 入口统一拒绝，不带病运行。
    if [ -n "${PREFIX}" ]; then
        case "${PREFIX}" in
            /*) ;;
            *) die "SINGBOX_LITE_PREFIX 必须是绝对路径: ${PREFIX}" ;;
        esac
        case "${PREFIX}" in
            *[!A-Za-z0-9/._-]*)
                die "SINGBOX_LITE_PREFIX 含不支持的字符（只允许字母/数字/._-/，拒绝空格与控制字符防 unit 注入）: ${PREFIX}" ;;
        esac
        case "${PREFIX}" in
            */) die "SINGBOX_LITE_PREFIX 不能以 / 结尾: ${PREFIX}" ;;
        esac
    fi
    # 严格正则（不用通配：127.0.0.1:80@evil 的 userinfo
    # 形态通配会误放，实际主机是 evil）。官方地址或本机
    # mock（127.0.0.1/localhost，可带端口/路径）才放行。
    if ! printf '%s' "${CF_API_BASE}" | grep -Eq \
        '^https://api\.cloudflare\.com/client/v4/?$|^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'; then
        die "SINGBOX_CF_API_BASE 不在允许范围（只允许官方 https://api.cloudflare.com/client/v4 或本机 127.0.0.1/localhost 测试地址，拒绝把 Cloudflare Token 发往第三方）: ${CF_API_BASE}"
    fi
    # 去尾斜杠防 ${CF_API_BASE}${path} 拼出双斜杠（初始化
    # 已去一遍，这里兜住校验前被改写的值）。
    while [ "${CF_API_BASE}" != "${CF_API_BASE%/}" ]; do
        CF_API_BASE="${CF_API_BASE%/}"
    done
    # WARP API 地址覆盖与 CF 同策略：注册请求体含公钥/
    # install_id/FCM token，只许官方或本机 mock。
    local warp_base="${SINGBOX_WARP_API_BASE:-${WARP_API_BASE:-}}"
    if [ -n "${warp_base}" ] && ! warp_api_base_allowed "${warp_base}"; then
        die "SINGBOX_WARP_API_BASE/WARP_API_BASE 不在允许范围（只允许官方 https://api.cloudflareclient.com 或本机 127.0.0.1/localhost 测试地址，拒绝把 WARP 注册数据发往第三方）: ${warp_base}"
    fi
    if ! warp_api_host_allowed "${WARP_API_HOST}"; then
        die "SINGBOX_WARP_API_HOST 不在允许范围（只允许官方 https://api.cloudflareclient.com 或本机 127.0.0.1/localhost 测试地址，拒绝把 WARP 注册数据发往第三方）: ${WARP_API_HOST}"
    fi
    # GitHub API 覆盖决定二进制下载来源与 digest 出处：
    # 只允许对应官方仓库 releases/latest、本机 mock，或
    # 显式 ALLOW_FILE_UPDATE 时的 file://（测试夹具）。
    local gh_var gh_val gh_repo
    for gh_var in SINGBOX_LITE_GITHUB_API SINGBOX_LITE_CLOUDFLARED_GITHUB_API SINGBOX_LITE_ACME_GITHUB_API; do
        gh_val="${!gh_var:-}"
        [ -n "${gh_val}" ] || continue
        case "${gh_var}" in
            SINGBOX_LITE_GITHUB_API) gh_repo="SagerNet/sing-box" ;;
            SINGBOX_LITE_CLOUDFLARED_GITHUB_API) gh_repo="cloudflare/cloudflared" ;;
            *) gh_repo="acmesh-official/acme.sh" ;;
        esac
        if printf '%s' "${gh_val}" | grep -Eq \
            "^https://api\.github\.com/repos/${gh_repo}/releases/latest$|^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$"; then
            :
        elif [ "${SINGBOX_LITE_ALLOW_FILE_UPDATE:-0}" = "1" ]; then
            case "${gh_val}" in
                file://*) ;;
                *) die "${gh_var} 不在允许范围（只允许官方 api.github.com 仓库地址或本机测试地址）: ${gh_val}" ;;
            esac
        else
            die "${gh_var} 不在允许范围（只允许官方 api.github.com 仓库地址或本机测试地址）: ${gh_val}"
        fi
    done
    # 脚本更新来源（script_update_url 使用处再查一遍）。
    if [ -n "${SINGBOX_LITE_UPDATE_URL:-}" ]; then
        script_update_url >/dev/null
    fi
    # sha256 覆盖必须是规范十六进制，防把校验值改成
    # 永不匹配/含控制字符的形态悄悄改变校验语义。
    local sha_var sha_val
    for sha_var in SINGBOX_LITE_UPDATE_SHA256 SINGBOX_LITE_ACME_SHA256; do
        sha_val="${!sha_var:-}"
        [ -n "${sha_val}" ] || continue
        printf '%s' "${sha_val}" | grep -Eq '^[0-9a-fA-F]{64}$' \
            || die "${sha_var} 必须是 64 位十六进制 sha256: ${sha_val}"
    done
    # 数值型覆盖只允许纯数字（部分参与算术求值，非数字
    # 形态会被 bash 二次求值）。
    local num_var num_val
    for num_var in SINGBOX_LITE_LOCK_WAIT SINGBOX_LITE_LOCK_GRACE_TRIES \
            SINGBOX_LITE_KILL_TRIES SINGBOX_LITE_RESTART_TRIES \
            SINGBOX_LITE_TEST_TIMEOUT SINGBOX_LITE_PROGRESS_DELAY; do
        num_val="${!num_var:-}"
        [ -n "${num_val}" ] || continue
        case "${num_val}" in
            *[!0-9]*) die "${num_var} 必须是纯数字: ${num_val}" ;;
        esac
    done
    # 路径/版本类覆盖拒控制字符（拼进命令参数/配置前防线；
    # WARP 版本/UA 注册处另有检查，这里入口先拦）。
    local ctl_var ctl_val
    for ctl_var in SINGBOX_LITE_OS_RELEASE SINGBOX_ENV_FILE \
            SINGBOX_WARP_CLIENT_VERSION SINGBOX_WARP_USER_AGENT; do
        ctl_val="${!ctl_var:-}"
        [ -n "${ctl_val}" ] || continue
        if value_has_control_chars "${ctl_val}"; then
            die "${ctl_var} 含控制字符，已拒绝。"
        fi
    done
}

cleanup_tmp() {
    # 只删自己创建的临时目录：menu_run 子 shell 继承父进程的
    # TMP_DIR/DL_TMP 变量，其 EXIT trap 若无条件删除，会把菜单
    # 父进程仍在用的共享临时目录（出站文件等）删掉。属主为空
    # （外部预置）按自己处理，兼容旧调用。
    if [ -n "${TMP_DIR}" ] \
        && { [ -z "${TMP_OWNER_PID}" ] || [ "${TMP_OWNER_PID}" = "${BASHPID}" ]; }; then
        if [ "${KEEP_TMP}" -eq 1 ]; then
            warn "临时目录 ${TMP_DIR} 已保留（内含回滚快照，可能含凭据，手动恢复后请删除）。"
        else
            [ -d "${TMP_DIR}" ] && rm -rf "${TMP_DIR}"
        fi
        TMP_DIR=""; TMP_OWNER_PID=""
    fi
    if [ -n "${DL_TMP}" ] \
        && { [ -z "${DL_TMP_OWNER_PID}" ] || [ "${DL_TMP_OWNER_PID}" = "${BASHPID}" ]; }; then
        [ -d "${DL_TMP}" ] && rm -rf "${DL_TMP}"
        DL_TMP=""; DL_TMP_OWNER_PID=""
    fi
    return 0
}

make_tmp() {
    [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ] && return 0
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite.$$.XXXXXX")"
    TMP_OWNER_PID="${BASHPID}"
}

make_secret_tmpdir() {
    # 含凭据的 curl 配置（CF Token / WARP 注册体）专用独立
    # 0700 临时目录：文件不再裸放在全员可列的 /tmp 下，
    # kill -9 残留也只在 0700 目录内。目录名带属主 pid
    # （$$ 为主进程，命令替换子 shell 里不变），启动清理
    # 据此只删属主已死的残留，不误删并发实例正在用的。
    local dir
    dir="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-secret.$$.XXXXXX")" \
        || return 1
    chmod 700 "${dir}" || { rm -rf "${dir}"; return 1; }
    printf '%s' "${dir}"
}

cleanup_stale_secret_tmpdirs() {
    # 启动清理凭据临时残留：新版 secret 目录属主 pid 已死
    # 即删（pid 被复用时误留，靠 1 天年龄兜底删）；旧版
    # 裸放在 /tmp 的 cf/warp curl 配置文件无属主标记，
    # 只删 1 小时前的（单次请求最长 30 秒+重试，1 小时前
    # 的不可能是并发实例正在用的）。只动自己属主的条目，
    # 不跟随符号链接（链接本身只删链接）。失败静默，
    # 清理不成不阻断正常命令。
    local base="${TMPDIR:-/tmp}" path name rest pid
    [ -d "${base}" ] || return 0
    ( set +f
      for path in "${base}"/singbox-lite-secret.*.*; do
          [ -e "${path}" ] || [ -L "${path}" ] || continue
          [ -O "${path}" ] || continue
          name="${path##*/}"
          rest="${name#singbox-lite-secret.}"
          pid="${rest%%.*}"
          case "${pid}" in ''|*[!0-9]*) continue ;; esac
          if kill -0 "${pid}" 2>/dev/null; then
              # 属主还活着（或 pid 已复用）：只在超 1 天时
              # 才删，防 pid 复用让残留永不清。
              [ -n "$(find "${path}" -maxdepth 0 -mmin +1440 \
                      2>/dev/null)" ] || continue
          fi
          if [ -L "${path}" ]; then
              rm -f "${path}" 2>/dev/null || true
          else
              rm -rf "${path}" 2>/dev/null || true
          fi
      done
      for path in "${base}"/singbox-lite-cf.* \
                  "${base}"/singbox-lite-cfout.* \
                  "${base}"/singbox-lite-cfbody.* \
                  "${base}"/singbox-lite-warp.* \
                  "${base}"/singbox-lite-warpout.* \
                  "${base}"/singbox-lite-warpbody.*; do
          [ -f "${path}" ] && [ ! -L "${path}" ] || continue
          [ -O "${path}" ] || continue
          [ -n "$(find "${path}" -maxdepth 0 -mmin +60 \
                  2>/dev/null)" ] || continue
          rm -f "${path}" 2>/dev/null || true
      done )
    return 0
}

cleanup_stale_tmpdirs() {
    # 启动清理普通临时目录残留（kill -9/断电 trap 不跑时）：
    # 新版目录名带属主 pid，属主已死即删、活着超 1 天才删
    # （pid 复用兜底）；旧版无 pid 的 singbox-lite.XXXXXX
    # 只删 1 天前的。只动自己属主条目、不跟随符号链接，
    # 失败静默不阻断。与 secret 目录同口径。
    local base="${TMPDIR:-/tmp}" path name rest pid
    [ -d "${base}" ] || return 0
    ( set +f
      for path in "${base}"/singbox-lite.*.* \
                  "${base}"/singbox-lite-dl.*.* \
                  "${base}"/singbox-lite-cfd.*.* \
                  "${base}"/singbox-lite-acme.*.*; do
          [ -e "${path}" ] || [ -L "${path}" ] || continue
          [ -O "${path}" ] || continue
          name="${path##*/}"
          case "${name}" in
              singbox-lite-secret.*) continue ;;
          esac
          rest="${name#singbox-lite.}"
          rest="${rest#singbox-lite-dl.}"
          rest="${rest#singbox-lite-cfd.}"
          rest="${rest#singbox-lite-acme.}"
          pid="${rest%%.*}"
          case "${pid}" in ''|*[!0-9]*) continue ;; esac
          if kill -0 "${pid}" 2>/dev/null; then
              [ -n "$(find "${path}" -maxdepth 0 -mmin +1440 \
                      2>/dev/null)" ] || continue
          fi
          if [ -L "${path}" ]; then
              rm -f "${path}" 2>/dev/null || true
          else
              rm -rf "${path}" 2>/dev/null || true
          fi
      done
      for path in "${base}"/singbox-lite.??????; do
          [ -d "${path}" ] && [ ! -L "${path}" ] || continue
          [ -O "${path}" ] || continue
          [ -n "$(find "${path}" -maxdepth 0 -mmin +1440 \
                  2>/dev/null)" ] || continue
          rm -rf "${path}" 2>/dev/null || true
      done )
    return 0
}

proc_start_time() {
    # /proc/<pid>/stat 第 22 字段（进程启动时刻），防 pid 复用
    # 把无关新进程误认成锁持有者。comm 可含空格/括号，先剥掉
    # 最后一个 ") " 之前的部分，之后 $1=state(字段3)，
    # starttime(字段22) 即 $20。读不到输出空。
    local stat
    stat="$(cat "/proc/$1/stat" 2>/dev/null || true)"
    [ -n "${stat}" ] || return 0
    stat="${stat##*) }"
    # shellcheck disable=SC2086
    set -- ${stat}
    printf '%s' "${20:-}"
}

lock_owner_alive() {
    # $1 pid, $2 启动时刻（可空，旧格式 pid 文件）。pid 活着且
    # 启动时刻一致（或无从核对）才算持有者仍在。
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    [ -n "${2:-}" ] || return 0
    local now_start
    now_start="$(proc_start_time "$1")"
    [ -z "${now_start}" ] || [ "${now_start}" = "$2" ]
}

lock_contended() {
    # $1 return|skip|空, $2 锁路径。取不到锁：return 模式返回 1
    # （菜单用），skip 模式返回 2（DDNS/续期定时任务用：撞上
    # 安装/修改等持锁操作属正常，本轮跳过、下个周期自动重试，
    # 正常退出不记 systemd failed 假警报），默认 die。
    if [ "$1" = "return" ]; then
        warn "另一个 singbox-lite 实例正在运行（运行锁 $2），请等它结束后再试。"
        return 1
    fi
    if [ "$1" = "skip" ]; then
        log "另一个 singbox-lite 实例正在运行（运行锁 $2），本轮定时任务跳过，下个周期自动重试。"
        return 2
    fi
    die "另一个 singbox-lite 实例正在运行（运行锁 $2），请等它结束后再试。"
}

acquire_lock() {
    # 运行锁：菜单空闲不持有（DDNS/续期定时器可正常跑），
    # 动作执行时才取。$1=return 时取不到只返回 1（菜单用），
    # $1=skip 时取不到返回 2（定时任务跳过本轮），默认 die
    # （CLI 用）。无 flock 时 lockdir fallback，清理
    # 走统一 on_exit_trap，不再单独设 EXIT trap 被覆盖残留。
    [ "${LOCK_HELD}" -eq 1 ] && return 0
    local lock_arg="${1:-}" lock_wait=30
    if [ "${lock_arg}" = "skip" ]; then
        # 定时任务只短等（默认 5 秒）：持锁方是安装/修改这类
        # 长操作时不等满 30 秒再跳过；短操作几秒内放锁则照常跑。
        lock_wait="${SINGBOX_LITE_LOCK_WAIT:-5}"
        case "${lock_wait}" in ''|*[!0-9]*) lock_wait=5 ;; esac
        lock_wait="$(normalize_number "${lock_wait}")"
    fi
    mkdir -p "$(dirname "${LOCK_PATH}")" \
        || die "创建运行锁目录失败: $(dirname "${LOCK_PATH}")"
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"${LOCK_PATH}"
        if ! flock -w "${lock_wait}" 9; then
            exec 9>&-
            lock_contended "${lock_arg}" "${LOCK_PATH}" || return $?
        fi
        LOCK_MODE="flock"
    else
        # lockdir fallback。竞态处理：
        # - mkdir 成功到写 pid 文件之间有窗口，竞争者看到空 pid
        #   先等一小段时间再判残留，不误抢刚建的锁；
        # - 残留回收不用 rm -rf 后 mkdir（两个回收者会互删对方
        #   刚拿到的锁、双双持有），改原子 rename 抢占：只有一个
        #   mv 成功，抢到的目录核对属主确为已死/空才删；若抢到
        #   的是别人刚建的新锁（属主活着且与观察不符）则还原；
        # - pid 文件带启动时刻+随机令牌，防 pid 复用误判，
        #   release 只删令牌匹配的自己的锁。
        LOCK_DIR_PATH="${LOCK_PATH}.d"
        LOCK_TOKEN="${BASHPID}-${RANDOM}-${RANDOM}"
        local attempt=0 empty_waits=0
        local grace="${SINGBOX_LITE_LOCK_GRACE_TRIES:-20}"
        case "${grace}" in ''|*[!0-9]*) grace=20 ;; esac
        grace="$(normalize_number "${grace}")"
        while [ "${attempt}" -lt 50 ]; do
            attempt=$((attempt + 1))
            if mkdir "${LOCK_DIR_PATH}" 2>/dev/null; then
                if ! printf '%s %s %s\n' "${BASHPID}" \
                    "$(proc_start_time "${BASHPID}")" "${LOCK_TOKEN}" \
                    > "${LOCK_DIR_PATH}/pid.tmp.${BASHPID}" \
                    || ! mv "${LOCK_DIR_PATH}/pid.tmp.${BASHPID}" \
                        "${LOCK_DIR_PATH}/pid"; then
                    # pid 写不进去的锁会被别人当残留回收，
                    # 等于没锁：清掉自己刚建的目录并报错。
                    rm -rf "${LOCK_DIR_PATH}"
                    die "写入运行锁 pid 失败: ${LOCK_DIR_PATH}"
                fi
                LOCK_MODE="lockdir"
                break
            fi
            local owner_line="" owner_pid="" owner_start="" owner_token=""
            owner_line="$(cat "${LOCK_DIR_PATH}/pid" 2>/dev/null || true)"
            # shellcheck disable=SC2086
            set -- ${owner_line}
            owner_pid="${1:-}"; owner_start="${2:-}"; owner_token="${3:-}"
            if lock_owner_alive "${owner_pid}" "${owner_start}"; then
                lock_contended "${lock_arg}" "${LOCK_DIR_PATH}" || return $?
            fi
            case "${owner_pid}" in
                ''|*[!0-9]*)
                    # 空/坏 pid：可能是持有者刚 mkdir 还没写完，
                    # 等 grace 次（每次 0.1s）仍为空才按残留回收。
                    if [ "${empty_waits}" -lt "${grace}" ]; then
                        empty_waits=$((empty_waits + 1))
                        sleep 0.1
                        continue
                    fi
                    ;;
            esac
            # 残留锁：原子 rename 抢占，只有一个回收者成功。
            local trash="${LOCK_DIR_PATH}.stale.${BASHPID}.${RANDOM}"
            if ! mv "${LOCK_DIR_PATH}" "${trash}" 2>/dev/null; then
                continue
            fi
            local stolen_line="" stolen_pid="" stolen_start=""
            stolen_line="$(cat "${trash}/pid" 2>/dev/null || true)"
            # shellcheck disable=SC2086
            set -- ${stolen_line}
            stolen_pid="${1:-}"; stolen_start="${2:-}"
            if lock_owner_alive "${stolen_pid}" "${stolen_start}"; then
                # 抢到的是别人刚建的新锁：尽量还原后按竞争失败。
                if [ ! -e "${LOCK_DIR_PATH}" ]; then
                    mv "${trash}" "${LOCK_DIR_PATH}" 2>/dev/null || true
                else
                    rm -rf "${trash}"
                fi
                lock_contended "${lock_arg}" "${LOCK_DIR_PATH}" || return $?
            fi
            rm -rf "${trash}"
            empty_waits=0
        done
        [ "${LOCK_MODE}" = "lockdir" ] \
            || { lock_contended "${lock_arg}" "${LOCK_DIR_PATH}" || return $?; }
    fi
    LOCK_HELD=1
    LOCK_OWNER_PID="${BASHPID}"
    return 0
}

release_lock() {
    # 只释放自己持有的锁：menu_run 子 shell 继承 fd 与变量，
    # 其 EXIT trap 不能把父进程的锁放掉（BASHPID 守卫）。
    [ "${LOCK_HELD}" -eq 1 ] || return 0
    [ "${LOCK_OWNER_PID}" = "${BASHPID}" ] || return 0
    if [ "${LOCK_MODE}" = "flock" ]; then
        flock -u 9 2>/dev/null || true
        # 不能带 2>/dev/null：exec 无命令时重定向对当前 shell
        # 永久生效，会把 stderr 永久打到 /dev/null，后续菜单
        # （画 stderr）全部看不见。关未打开的 fd 本身不报错。
        exec 9>&- || true
    elif [ "${LOCK_MODE}" = "lockdir" ] && [ -n "${LOCK_DIR_PATH}" ]; then
        # 只删令牌匹配的锁目录：若锁已被当残留回收、原地是
        # 后继者的新锁，绝不能顺手删掉。rename 到唯一垃圾名
        # 后再核对令牌，删的确定是自己那份。
        local owner_line="" owner_token=""
        owner_line="$(cat "${LOCK_DIR_PATH}/pid" 2>/dev/null || true)"
        # shellcheck disable=SC2086
        set -- ${owner_line}
        owner_token="${3:-}"
        if [ -z "${LOCK_TOKEN}" ] || [ "${owner_token}" = "${LOCK_TOKEN}" ]; then
            local trash="${LOCK_DIR_PATH}.rel.${BASHPID}.${RANDOM}"
            if mv "${LOCK_DIR_PATH}" "${trash}" 2>/dev/null; then
                local trash_line="" trash_token=""
                trash_line="$(cat "${trash}/pid" 2>/dev/null || true)"
                # shellcheck disable=SC2086
                set -- ${trash_line}
                trash_token="${3:-}"
                if [ -z "${LOCK_TOKEN}" ] \
                    || [ "${trash_token}" = "${LOCK_TOKEN}" ]; then
                    rm -rf "${trash}"
                elif [ ! -e "${LOCK_DIR_PATH}" ]; then
                    mv "${trash}" "${LOCK_DIR_PATH}" 2>/dev/null || true
                else
                    rm -rf "${trash}"
                fi
            fi
        fi
    fi
    LOCK_HELD=0
    LOCK_MODE=""
    LOCK_OWNER_PID=""
    LOCK_TOKEN=""
    LOCK_DIR_PATH=""
    return 0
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

normalize_number() {
    # 去前导零规范化十进制编号（08 -> 8）：用户输入的编号直接进
    # $(( )) 会被 bash 当八进制，08/09 直接算术错误。非法输入
    # 原样输出，由调用方校验拒绝。
    local n="$1"
    case "${n}" in ''|*[!0-9]*) printf '%s' "${n}"; return 0 ;; esac
    while [ "${#n}" -gt 1 ]; do
        case "${n}" in 0*) n="${n#0}" ;; *) break ;; esac
    done
    printf '%s' "${n}"
}

uint_gt() {
    # $1 > $2（两者均为十进制数字串）：按位数+字典序比较，
    # 超大数值（手改状态 STATE_VERSION=999...9）不进 test
    # 算术比较，避免整数溢出报错被当成「不大于」绕过版本门。
    local a b
    a="$(normalize_number "$1")"; b="$(normalize_number "$2")"
    case "${a}${b}" in *[!0-9]*|'') return 1 ;; esac
    if [ "${#a}" -ne "${#b}" ]; then
        [ "${#a}" -gt "${#b}" ]
        return $?
    fi
    [[ "${a}" > "${b}" ]]
}

utf8_valid() {
    # $1 是否合法 UTF-8。iconv 不可用时放行（不误报）；
    # 非法字节进 YAML/JSON/节点名会被解析器拒绝或替换，
    # 调用方据此明示警告，不静默改写。
    command -v iconv >/dev/null 2>&1 || return 0
    printf '%s' "$1" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1
}

normalize_port() {
    # 去前导零规范化（0443 -> 443）：端口一律先规范化再比较/落盘/
    # 拼 JSON，避免字符串比较把 0443 与 443 当两个端口、JSON 里
    # 出现非法数字。非法输入原样输出，由 validate_port 拒绝。
    local p="$1"
    case "${p}" in ''|*[!0-9]*) printf '%s' "${p}"; return 0 ;; esac
    while [ "${#p}" -gt 1 ]; do
        case "${p}" in 0*) p="${p#0}" ;; *) break ;; esac
    done
    printf '%s' "${p}"
}

validate_port() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    local p
    p="$(normalize_port "$1")"
    [ "${#p}" -le 5 ] && [ "${p}" -ge 1 ] && [ "${p}" -le 65535 ]
}

normalize_cfg_ports() {
    # 把 CFG 里端口字段（注册表规范化=port）就地规范化
    # （合法才改，非法留原样报错）。
    local _entry _key _var _default _enc _safe _norm _mode
    for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
        IFS='|' read -r _key _var _default _enc _safe _norm _mode \
            <<< "${_entry}"
        [ "${_norm}" = "port" ] || continue
        if validate_port "${!_var}"; then
            printf -v "${_var}" '%s' "$(normalize_port "${!_var}")"
        fi
    done
}

validate_dns_labels() {
    # label 级校验：每段 1-63、字母/数字/连字符、不以连字符开头结尾；
    # 总长 <=253。$2=1 时要求至少两段（完整主机名，单标签拒绝）。
    local name="$1" need_dot="${2:-0}" label count=0
    case "${name}" in ''|.*|*.|*..*|*[!A-Za-z0-9.-]*) return 1 ;; esac
    [ "${#name}" -le 253 ] || return 1
    local IFS='.'
    for label in ${name}; do
        count=$((count + 1))
        [ -n "${label}" ] && [ "${#label}" -le 63 ] || return 1
        case "${label}" in -*|*-) return 1 ;; esac
    done
    [ "${need_dot}" != "1" ] || [ "${count}" -ge 2 ]
}

validate_hostname() {
    # 完整主机名：至少两段（单标签如 localhost/com 拒绝），
    # label 级校验，末段不能纯数字（防把残缺 IP 当域名）。
    validate_dns_labels "$1" 1 || return 1
    case "${1##*.}" in ''|*[!0-9]*) return 0 ;; *) return 1 ;; esac
}

validate_link_host() {
    # 节点链接服务器地址统一校验（parse_outbound_link 与
    # parse_vmess_link 共用，行为一致）：合法 IPv4/IPv6、完整
    # 主机名，或含字母的单标签主机名（如内网 relay1）；纯数字
    # 单标签/残缺 IP 拒绝。调用方先去末尾点/IPv6 方括号。
    validate_ipv4 "$1" || validate_ipv6 "$1" \
        || validate_hostname "$1" \
        || { validate_dns_labels "$1" 0 \
             && case "$1" in *[A-Za-z]*) true ;; *) false ;; esac; }
}

validate_cidr() {
    # 合法 CIDR 且无前导零歧义：前缀 /08、IPv4 段 010 这类
    # 写法 sing-box 解析会失败或按八进制误读，一律拒绝；
    # IPv6 组内前导零（0db8）是标准写法，允许。
    local cidr="$1" ip prefix
    case "${cidr}" in */*) ;; *) return 1 ;; esac
    ip="${cidr%/*}"; prefix="${cidr##*/}"
    case "${prefix}" in ''|*[!0-9]*|0?*) return 1 ;; esac
    if validate_ipv4 "${ip}"; then
        [ "${prefix}" -le 32 ]
    elif validate_ipv6 "${ip}"; then
        [ "${prefix}" -le 128 ]
    else
        return 1
    fi
}

singbox_supports_modern_dns() {
    # sing-box 1.12+ 才支持 dns.servers[].type=local 与
    # route.default_domain_resolver。存量 1.11.x 先更新脚本、
    # 未升级内核时无条件输出会让所有修改/DDNS 刷新在
    # sing-box check 失败，故按已装二进制版本条件输出
    # （主配置/临时测试客户端三处一致）。
    # 探测顺序：已装二进制 version 输出 -> 状态文件记录版本；
    # 都探不到时保守按旧版处理（省略新字段，旧语法新旧内核
    # 都能解析），不拿未知版本赌新字段。
    local v="" major minor rest
    if [ -x "${BIN_PATH}" ]; then
        v="$("${BIN_PATH}" version 2>/dev/null | head -n 1 \
            | awk '{print $3}')"
    fi
    [ -n "${v}" ] || v="${CFG_VERSION:-}"
    v="${v#v}"
    major="${v%%.*}"; rest="${v#*.}"; minor="${rest%%.*}"
    case "${major}" in ''|*[!0-9]*) return 1 ;; esac
    case "${minor}" in ''|*[!0-9]*) return 1 ;; esac
    major="$(normalize_number "${major}")"
    minor="$(normalize_number "${minor}")"
    [ "${major}" -gt 1 ] || { [ "${major}" -eq 1 ] && [ "${minor}" -ge 12 ]; }
}

validate_prefix() {
    [ "$1" = "@" ] && return 0
    validate_dns_labels "$1" 0 || return 1
    [ "${#1}" -le 200 ]
}

validate_ipv4() {
    local IFS='.' part count=0
    for part in $1; do
        count=$((count + 1))
        case "${part}" in ''|*[!0-9]*) return 1 ;; esac
        # 前导零（010）有八进制歧义，拒绝；每段至多 3 位。
        case "${part}" in 0?*) return 1 ;; esac
        [ "${#part}" -le 3 ] && [ "${part}" -le 255 ] || return 1
    done
    [ "${count}" -eq 4 ]
}

validate_ipv6() {
    # 真解析校验（不只查字符集）：:: 至多一次、每组 1-4 位十六进制、
    # 无 :: 时恰 8 组（末尾内嵌 IPv4 占 2 组）、有 :: 时显式组数 <8、
    # 不允许单冒号开头/结尾、:::、zone id（%eth0）。
    local addr="$1" rest groups=0 part has_dc=0
    case "${addr}" in ''|*[!0-9A-Fa-f:.]*) return 1 ;; esac
    case "${addr}" in *:::*) return 1 ;; esac
    case "${addr}" in
        *::*::* ) return 1 ;;
        *::*) has_dc=1 ;;
    esac
    case "${addr}" in
        :*) case "${addr}" in ::*) ;; *) return 1 ;; esac ;;
    esac
    case "${addr}" in
        *:) case "${addr}" in *::) ;; *) return 1 ;; esac ;;
    esac
    # 内嵌 IPv4 只允许在末尾且合法，占 2 组。
    case "${addr}" in
        *.*)
            local v4="${addr##*:}"
            validate_ipv4 "${v4}" || return 1
            addr="${addr%:*}:0:0"
            ;;
    esac
    rest="${addr}"
    # 把 :: 展开成一个空组标记后逐组数
    local IFS=':'
    for part in ${rest}; do
        if [ -z "${part}" ]; then
            continue
        fi
        case "${part}" in *[!0-9A-Fa-f]*) return 1 ;; esac
        [ "${#part}" -le 4 ] || return 1
        groups=$((groups + 1))
    done
    if [ "${has_dc}" -eq 1 ]; then
        [ "${groups}" -le 7 ]
    else
        [ "${groups}" -eq 8 ]
    fi
}

validate_cf_token() {
    # Cloudflare Token 只允许 [A-Za-z0-9._~-]：它要拼进 curl -K
    # 配置文件的引号里，含引号/换行/空白会注入额外 curl 选项。
    case "$1" in ''|*[!A-Za-z0-9._~-]*) return 1 ;; *) return 0 ;; esac
}

domain_in_zone() {
    [ "$1" = "$2" ] && return 0
    case "$1" in *".$2") return 0 ;; *) return 1 ;; esac
}

normalize_domain() {
    # 域名不允许含空格/引号：粘贴带入的空白与成对引号一并清掉
    local d
    d="$(strip_outer_quotes "$(strip_all_whitespace "$1")")"
    d="$(printf '%s' "${d}" | tr 'A-Z' 'a-z')"
    printf '%s' "${d%.}"
}


# 优选地址（CDN/Tunnel 共用）：域名或 IP，可带端口
# （IP:端口 / 域名:端口 / [IPv6]:端口），无端口默认 443，
# 空白用默认优选域名。SNI/Host 始终是 CDN/Tunnel 域名。
PREF_ADDR=""; PREF_PORT=443; PREF_IS_IP=0
parse_preferred_address() {
    # $1 输入（空白=默认域名:443）。成功写 PREF_ADDR/
    # PREF_PORT/PREF_IS_IP 返回 0；不合法返回 1。
    local in addr port=""
    in="$(strip_outer_quotes "$(strip_all_whitespace "${1:-}")")"
    PREF_ADDR=""; PREF_PORT=443; PREF_IS_IP=0
    if [ -z "${in}" ]; then
        PREF_ADDR="${DEFAULT_CDN_PREFERRED_DOMAIN}"
        return 0
    fi
    case "${in}" in
        \[*\]*)
            addr="${in#\[}"; addr="${addr%%\]*}"
            case "${in}" in
                \["${addr}"\]) ;;
                \["${addr}"\]:*) port="${in##*:}" ;;
                *) return 1 ;;
            esac
            validate_ipv6 "${addr}" || return 1
            PREF_IS_IP=1
            ;;
        *)
            addr="${in}"
            # 单冒号且冒号后纯数字 = 带端口；多冒号按裸 IPv6
            case "${in}" in
                *:*:*) ;;
                *:*)
                    addr="${in%:*}"; port="${in##*:}"
                    ;;
            esac
            if validate_ipv4 "${addr}" || validate_ipv6 "${addr}"; then
                PREF_IS_IP=1
            else
                addr="$(normalize_domain "${addr}")"
                validate_hostname "${addr}" || return 1
            fi
            ;;
    esac
    if [ -n "${port}" ]; then
        validate_port "${port}" || return 1
        PREF_PORT="$(normalize_port "${port}")"
    fi
    PREF_ADDR="$(printf '%s' "${addr}" | tr 'A-Z' 'a-z')"
    return 0
}

preferred_is_ip() {
    validate_ipv4 "$1" || validate_ipv6 "$1"
}

preferred_link_addr() {
    # 链接地址部分：IPv6 加方括号，其余原样。
    if validate_ipv6 "${CFG_CDN_PREFERRED_DOMAIN}"; then
        printf '[%s]' "${CFG_CDN_PREFERRED_DOMAIN}"
    else
        printf '%s' "${CFG_CDN_PREFERRED_DOMAIN}"
    fi
}

preferred_display() {
    printf '%s:%s' "$(preferred_link_addr)" \
        "${CFG_CDN_PREFERRED_PORT:-443}"
}

check_preferred_ip() {
    # $1 IP $2 端口 $3 橙云域名。拿域名对该 IP 发 HTTPS
    # 请求验边缘授权：输出 HTTP 码（000=超时/连不上）。
    # 优选 IP 分段授权，部分段对普通橙云域名 403/1034。
    local code
    code="$(with_progress_tty "检验优选 IP" \
        curl -sS --noproxy '*' --connect-timeout 4 --max-time 8 \
        --resolve "$3:$2:$1" \
        -o /dev/null -w '%{http_code}' "https://$3:$2/" 2>/dev/null \
        || printf '000')"
    printf '%s' "${code:-000}"
}

preferred_ip_verdict() {
    # $1 IP $2 端口 $3 域名。打印检验结论；能用返回 0。
    local code
    code="$(check_preferred_ip "$1" "$2" "$3")"
    case "${code}" in
        2*|3*)
            log "优选 IP $1:$2 对 ${3} 可用（HTTP ${code}）。"
            return 0 ;;
        403)
            warn "优选 IP $1:$2 对 ${3} 返回 403（多为 error 1034，该 IP 段未对普通橙云域名授权）。"
            return 1 ;;
        000)
            warn "优选 IP $1:$2 对 ${3} 连接超时/失败。"
            return 1 ;;
        *)
            warn "优选 IP $1:$2 对 ${3} 返回 HTTP ${code}，可能不通。"
            return 1 ;;
    esac
}

cmd_check_preferred_ip() {
    # 主菜单/CLI 检验优选 IP：输入 IP[:端口]，拿 CDN 域名
    # 验（无 CDN 用伪装域名，两者同为橙云结果一致）。
    require_installed
    local in="${1:-}"
    if [ -z "${in}" ]; then
        printf '优选 IP（IP 或 IP:端口，无端口默认 443，0 返回）: '
        prompt_read in || return 0
        in="$(strip_outer_quotes "$(strip_all_whitespace "${in}")")"
        case "${in}" in ''|0) return 0 ;; esac
    fi
    parse_preferred_address "${in}" \
        || die "优选 IP 不合法: ${in}（应为 IP 或 IP:端口）"
    [ "${PREF_IS_IP}" -eq 1 ] \
        || die "这里检验的是优选 IP，域名不用验: ${in}"
    local domain=""
    if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
        domain="${CFG_CDN_DOMAIN}"
    elif [ -n "${CFG_CAMO_DOMAIN}" ]; then
        domain="${CFG_CAMO_DOMAIN}"
    else
        die "没有橙云域名可验（未建 CDN/伪装站），先安装或启用 CDN。"
    fi
    preferred_ip_verdict "${PREF_ADDR}" "${PREF_PORT}" "${domain}"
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

reality_inner() {
    # Reality 内层协议：存量状态无 REALITY_INNER（空）按 vless，
    # 老机器零影响；非法值原样输出，由 validate_cfg_domains
    # 等校验入口明确报错，不在这里静默归一。
    case "${CFG_REALITY_INNER:-}" in
        '') printf 'vless' ;;
        *) printf '%s' "${CFG_REALITY_INNER}" ;;
    esac
}

reality_inner_anytls() {
    feature_enabled reality && [ "$(reality_inner)" = "anytls" ]
}

reality_inner_display() {
    case "$(reality_inner)" in
        anytls) printf 'AnyTLS' ;;
        *) printf 'VLESS+Vision' ;;
    esac
}

REALITY_ANYTLS_CLIENT_NOTE="不是所有客户端都支持（Clash/mihomo、Anywhere 不支持；小火箭、misub、v2rayN 可正常导入）"

valid_feature() {
    # $1 是否为已知功能名（含 camo）。先挡 glob 字符，避免
    # 输入 * 之类在成员判断里被当模式匹配。
    case "$1" in ''|*[!a-z0-9]*) return 1 ;; esac
    case " ${ALL_FEATURES} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

normalize_features() {
    local input="$1" f out="" cleaned
    cleaned="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
    local IFS=','
    for f in ${cleaned}; do
        [ -n "${f}" ] || continue
        valid_feature "${f}" \
            || die "未知功能: ${f}（可选 reality/anytls/hy2/cdn/tunnel/ss2022/camo）。"
    done
    # anytls/hy2 的 TLS 用伪装域名+证书，自动带上 camo（伪装站网页随之开启）。
    case ",${cleaned}," in
        *",anytls,"*|*",hy2,"*)
            case ",${cleaned}," in *",camo,"*) ;; *) cleaned="${cleaned},camo" ;; esac
            ;;
    esac
    for f in "${ALL_FEATURE_LIST[@]}"; do
        case ",${cleaned}," in
            *",${f},"*) out="${out:+${out},}${f}" ;;
        esac
    done
    [ -n "${out}" ] || die "至少要选一个协议（reality/anytls/hy2/cdn/tunnel/ss2022；只选伪装站 camo 不算）。"
    printf '%s' "${out}"
}

normalize_install_features() {
    # 安装按档（v3.2.0）：anytls/hy2 自动带伪装站（三档，
    # normalize_features 已处理），其余不强加 camo（一档
    # 免域名、二档域名无伪装站）；显式选 camo 仍建伪装站。
    # 存量状态读取不走这里，旧形态不被静默改写。
    normalize_features "$1"
}

validate_feature_selection() {
    local f
    for f in ${PROTOCOL_FEATURES}; do
        case ",$1," in *",${f},"*) return 0 ;; esac
    done
    die "至少要选一个协议（reality/anytls/hy2/cdn/tunnel/ss2022；只选伪装站 camo 不算），请重新选择。"
}

enabled_protocols() {
    local f
    for f in ${PROTOCOL_FEATURES}; do
        feature_enabled "${f}" && printf '%s\n' "${f}"
    done
}

protocols_display() {
    # 协议列表展示：伪装站 camo 不是协议，不混进协议清单；
    # 已启用时只在末尾注明（含伪装站），随 anytls/hy2 自动存在。
    local f out=""
    for f in ${PROTOCOL_FEATURES}; do
        feature_enabled "${f}" && out="${out:+${out},}${f}"
    done
    [ -n "${out}" ] || out="无"
    if feature_enabled camo; then
        printf '%s（含伪装站）' "${out}"
    else
        printf '%s' "${out}"
    fi
}

cdn_domain_retained() {
    # 删 CDN 节点同步删 CDN 域名 DNS/Origin/Cache 规则，但
    # 证书与证书域名保留复用（续期继续覆盖、DDNS 不重建 DNS）；
    # 下次添加 CDN 时提示直接使用该证书域名。标记落盘。
    [ "${CFG_CDN_RETAINED:-0}" = "1" ] && [ -n "${CFG_CDN_DOMAIN:-}" ]
}

needs_cf_cert() {
    feature_enabled anytls || feature_enabled hy2 \
        || feature_enabled cdn || feature_enabled camo \
        || cdn_domain_retained
}

needs_cf() {
    # 需要 Cloudflare API（证书类或 Tunnel）；Tunnel 本身不签证书、
    # 不需要 DDNS/acme，只需要建隧道+DNS。
    needs_cf_cert || feature_enabled tunnel
}

needs_nginx() {
    # nginx 只在 CDN（WS 回源+Reality SNI 分流）或伪装站
    # （camo）存在时需要：一档 reality/ss2022、tunnel-only
    # 不装不起 nginx，Reality 入站直听主端口；加 CDN/伪装站
    # 升档时 Reality 退到 nginx 后内部端口（链接不变）。
    # AnyTLS 独立端口直连 sing-box，不经 nginx；hy2 经自动
    # 带上的 camo 需要。
    feature_enabled cdn || feature_enabled camo
}

# 安装档位：1 免域名（reality/ss2022）；2 需 CF 域名不建
# 伪装站（cdn/tunnel）；3 需 CF 域名+伪装站（anytls/hy2，
# 或显式选 camo）。混合勾选按最高档；后加协议升档、删协议
# 不反向迁移（伪装站/nginx/证书保留）。
install_tier() {
    if feature_enabled anytls || feature_enabled hy2 \
        || feature_enabled camo; then
        printf '3'
    elif feature_enabled cdn || feature_enabled tunnel; then
        printf '2'
    else
        printf '1'
    fi
}

install_mode_display() {
    # status 显示的当前模式（按实际保留状态：删光高档协议
    # 后伪装站保留，仍显示伪装站模式）。
    if feature_enabled camo; then
        printf '伪装站'
    elif needs_cf; then
        printf '域名无伪装站'
    else
        printf '免域名'
    fi
}

camo_cert_path() {
    if separate_camo_cert; then printf '%s' "${CAMO_CERT_PATH}"; else printf '%s' "${CERT_PATH}"; fi
}

camo_key_path() {
    if separate_camo_cert; then printf '%s' "${CAMO_KEY_PATH}"; else printf '%s' "${KEY_PATH}"; fi
}

separate_camo_zone_retained() {
    # 原始分主域名关系（不看功能启用状态）：卸载清理保留域名
    # 时要用——旧版本 camo 禁用保留的域名/DNS 仍在旧伪装 zone，
    # 清理仍须去那个 zone，不能按主 zone 查。
    [ -n "${CFG_CAMO_ZONE:-}" ] && [ -n "${CFG_ZONE:-}" ] \
        && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]
}

separate_camo_zone() {
    # 只看已启用功能：camo 未启用时 CFG_CAMO_ZONE 只是旧版本残留的
    # 旧值（如仅启用 cdn 时换 CDN 主域名），不能因此误判分
    # 主域名、去探针/校验未启用 camo 的旧 zone（新 Token 无
    # 旧域名权限时会直接失败）。与 separate_camo_cert 同口径。
    feature_enabled camo || return 1
    separate_camo_zone_retained
}

separate_camo_cert() {
    # 伪装主域名与 CDN 主域名不同时，伪装证书始终是独立的
    # camo-cert.pem，与 CDN 是否启用无关：分主域名后禁用 CDN，
    # 伪装站/AnyTLS/Hy2 仍须用伪装证书，不能切到 CDN 的主证书
    # （其 SAN 只有 CDN 域名）。同主域名时一张主证书含两者。
    feature_enabled camo || return 1
    [ -n "${CFG_CAMO_ZONE:-}" ] && [ -n "${CFG_ZONE:-}" ] \
        && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]
}

reality_conflict_reason() {
    local target d
    target="$(normalize_domain "$1")"
    for d in "${CFG_CAMO_DOMAIN:-}" "${CFG_CDN_DOMAIN:-}" "${CFG_TUNNEL_DOMAIN:-}"; do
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
            | grep -qixF "$2"
    else
        getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u \
            | grep -qxF "$2"
    fi
}

reality_target_error() {
    # 合法返回 0；非法打印原因返回 1（交互重输）。
    local reason ip
    if ! validate_hostname "$1"; then
        printf 'Reality 域名不合法: %s' "$1"
        return 1
    fi
    if reason="$(reality_conflict_reason "$1")"; then
        printf 'Reality 域名 %s 与自有域名冲突（%s），SNI 分流会撞，已拒绝。请换一个域名。' "$1" "${reason}"
        return 1
    fi
    for ip in "${CFG_PUBLIC_IPV4:-}" "${CFG_PUBLIC_IPV6:-}"; do
        [ -n "${ip}" ] || continue
        if domain_resolves_to_ip "$1" "${ip}"; then
            printf 'Reality 域名 %s 解析到本机 IP %s，会形成回环，已拒绝。' "$1" "${ip}"
            return 1
        fi
    done
    return 0
}

validate_reality_target() {
    local err
    err="$(reality_target_error "$1")" || die "${err}"
}

# ---------- 交互读取（统一区分 EOF 与回车） ----------
# prompt_read <变量名> [silent]: 成功读一行（含空行=回车）返回 0；
# EOF（Ctrl-D / 输入关闭）返回 1，调用方按取消处理，绝不无限刷屏。
# 注意：read 在 EOF 前有残余无换行内容时返回非零但变量有值，
# 那是最后一行输入，按成功处理。
prompt_read() {
    # 读完一行后补一个空行（走 stderr，不污染命令替换捕获的
    # stdout，如 choose_zone/prompt_prefix 的返回值）：输入行与
    # 下一条提示/菜单标题之间统一空一行，不再挤在一起。
    # silent 输入终端不回显换行，须补两个换行（结束提示行+空行）。
    local -n _pr_var="$1"
    local _pr_silent="${2:-}" _pr_rc=1
    _pr_var=""
    if [ "${_pr_silent}" = "silent" ]; then
        if IFS= read -r -s _pr_var; then printf '\n\n' >&2; _pr_rc=0; fi
    else
        if IFS= read -r _pr_var; then printf '\n' >&2; _pr_rc=0; fi
    fi
    if [ "${_pr_rc}" -ne 0 ] && [ -n "${_pr_var}" ]; then
        [ "${_pr_silent}" = "silent" ] && printf '\n\n' >&2 || printf '\n' >&2
        _pr_rc=0
    fi
    # 复制粘贴常带首尾空格/全角空格，统一去掉；内部空格保留
    # （节点名、公司名等可能有意带空格）。silent（Token）同处理。
    while :; do
        case "${_pr_var}" in
            ' '*) _pr_var="${_pr_var# }" ;;
            $'\t'*) _pr_var="${_pr_var#$'\t'}" ;;
            '　'*) _pr_var="${_pr_var#　}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "${_pr_var}" in
            *' ') _pr_var="${_pr_var% }" ;;
            *$'\t') _pr_var="${_pr_var%$'\t'}" ;;
            *'　') _pr_var="${_pr_var%　}" ;;
            *) break ;;
        esac
    done
    return "${_pr_rc}"
}

strip_all_whitespace() {
    # 去掉全部空白（空格/Tab/全角空格）：Token、域名、端口、
    # 链接等本身不允许含空格的粘贴输入用，复制折行带入的
    # 空格一并清掉。
    local v="$1"
    v="${v//[[:space:]]/}"
    v="${v//　/}"
    printf '%s' "${v}"
}

strip_outer_quotes() {
    # 剥掉成对的外层单/双引号（复制时带入）；不成对不动。
    local v="$1"
    case "${v}" in
        \"*\") v="${v#\"}"; v="${v%\"}" ;;
        \'*\') v="${v#\'}"; v="${v%\'}" ;;
    esac
    printf '%s' "${v}"
}

# ---------- 打勾多选（v2.8.9） ----------
# 终端里用方向键/空格打勾替代输编号多选：↑↓（或 j/k）移动，
# 空格勾选/取消，a 全选/全不选，回车确认，q/Esc/Ctrl-C 取消。
# 界面画在 stderr（出站绑定等处 stdout 被命令替换捕获返回值，
# 不能污染），结果放全局 CHECKBOX_RESULT（空格分隔的 1 起编号，
# 空=空选确认）。返回 0=确认，1=取消。
# 非 tty / TERM=dumb / SINGBOX_LITE_NO_CHECKBOX=1 时
# checkbox_available 返回假，调用方回退原编号输入，语义不变。
CHECKBOX_RESULT=""
checkbox_available() {
    [ "${SINGBOX_LITE_NO_CHECKBOX:-0}" != "1" ] \
        && [ -t 0 ] && [ -t 2 ] && [ "${TERM:-}" != "dumb" ]
}
normalize_selection_separators() {
    # 编号回退输入的分隔符归一：全角逗号/全角空格与半角等价，
    # 中文输入法下输 1，2 不再整组判不合法。输出归一后的字符串。
    local v="$1"
    v="${v//，/,}"
    v="${v//　/ }"
    printf '%s' "${v}"
}
term_cols() {
    # 当前终端列数：stty size（stdin）优先，tput 兜底，
    # 都取不到回退 80。窄终端重绘算行数用。
    local size cols=""
    size="$(stty size 2>/dev/null)" && cols="${size##* }"
    case "${cols}" in
        ''|*[!0-9]*|0) cols="$(tput cols 2>/dev/null)" ;;
    esac
    case "${cols}" in
        ''|*[!0-9]*|0) cols=80 ;;
    esac
    printf '%s' "${cols}"
}
DISPLAY_WIDTH=0
display_width() {
    # 估算字符串终端显示宽度，结果放 DISPLAY_WIDTH：
    # 中文/全角/常见 emoji 按双宽，组合符/变体选择符/ZWJ
    # 按零宽，国旗的两个区域指示符各按一宽（合计双宽），
    # 其余按一宽。逐字节解 UTF-8，不依赖 locale。
    local LC_ALL=C
    local s="$1" i=0 n=${#1} b cp len w
    DISPLAY_WIDTH=0
    while [ "${i}" -lt "${n}" ]; do
        printf -v b '%d' "'${s:${i}:1}"
        if [ "${b}" -lt 128 ]; then
            cp="${b}"; len=1
        elif [ "${b}" -ge 240 ]; then
            cp=$((b & 7)); len=4
        elif [ "${b}" -ge 224 ]; then
            cp=$((b & 15)); len=3
        elif [ "${b}" -ge 192 ]; then
            cp=$((b & 31)); len=2
        else
            # 孤立续字节：按一宽跳过，不死循环
            DISPLAY_WIDTH=$((DISPLAY_WIDTH + 1))
            i=$((i + 1))
            continue
        fi
        local j=1
        while [ "${j}" -lt "${len}" ] && [ $((i + j)) -lt "${n}" ]; do
            printf -v b '%d' "'${s:$((i + j)):1}"
            cp=$(((cp << 6) | (b & 63)))
            j=$((j + 1))
        done
        i=$((i + len))
        w=1
        if [ "${cp}" -lt 32 ] \
            || { [ "${cp}" -ge 768 ] && [ "${cp}" -le 879 ]; } \
            || [ "${cp}" -eq 8205 ] \
            || { [ "${cp}" -ge 65024 ] && [ "${cp}" -le 65039 ]; }; then
            w=0
        elif { [ "${cp}" -ge 4352 ] && [ "${cp}" -le 4447 ]; } \
            || { [ "${cp}" -ge 11904 ] && [ "${cp}" -le 42191 ]; } \
            || { [ "${cp}" -ge 44032 ] && [ "${cp}" -le 55215 ]; } \
            || { [ "${cp}" -ge 63744 ] && [ "${cp}" -le 64255 ]; } \
            || { [ "${cp}" -ge 65072 ] && [ "${cp}" -le 65103 ]; } \
            || { [ "${cp}" -ge 65280 ] && [ "${cp}" -le 65376 ]; } \
            || { [ "${cp}" -ge 65504 ] && [ "${cp}" -le 65510 ]; } \
            || { [ "${cp}" -ge 127744 ] && [ "${cp}" -le 128591 ]; } \
            || { [ "${cp}" -ge 129280 ] && [ "${cp}" -le 129791 ]; } \
            || [ "${cp}" -ge 131072 ]; then
            w=2
        fi
        DISPLAY_WIDTH=$((DISPLAY_WIDTH + w))
    done
}
line_rows() {
    # $1 字符串 $2 列数：该行在终端实际占的行数（至少 1），
    # 结果放 LINE_ROWS。恰好占满整行不额外算一行。
    display_width "$1"
    LINE_ROWS=$(((DISPLAY_WIDTH + $2 - 1) / $2))
    [ "${LINE_ROWS}" -lt 1 ] && LINE_ROWS=1
}
LINE_ROWS=1
_KEY_INT=0
KEY_CHAR=""
read_one_key() {
    # 逐键读一个字节到 KEY_CHAR：0=读到 1=EOF 2=Ctrl-C。
    # read -t 轮询 INT 标志（bash read 会恢复 ISIG，Ctrl-C
    # 以信号到达）；超时返回 >128 与 EOF 的 1 区分。
    local rc
    while :; do
        [ "${_KEY_INT}" -eq 1 ] && return 2
        IFS= read -rsn1 -t 0.2 KEY_CHAR
        rc=$?
        [ "${rc}" -eq 0 ] && return 0
        [ "${rc}" -eq 1 ] && return 1
    done
}
with_int_trap() {
    # 在 INT trap 置标志的保护下跑 $@，退出恢复原 trap。
    local _old_int_trap _rc=0
    _old_int_trap="$(trap -p INT)"
    _KEY_INT=0
    trap '_KEY_INT=1' INT
    "$@" || _rc=$?
    if [ -n "${_old_int_trap}" ]; then
        eval "${_old_int_trap}"
    else
        trap - INT
    fi
    return "${_rc}"
}
restore_term() {
    # 恢复 stty 并显示光标（菜单进入时隐藏防重绘乱闪，
    # 所有退出路径与 stty 恢复同位置调用）。
    [ -n "${1:-}" ] && stty "$1" 2>/dev/null
    printf '\033[?25h' >&2
}
checkbox_select() {
    with_int_trap _checkbox_select_inner "$@"
}
_checkbox_select_inner() {
    # $1 标题 $2 取消词（返回/取消） $3 预勾编号（空格分隔，可空）
    # $4.. 选项标签。标题由调用方写清语义与空选后果。
    local title="$1" cancel_word="$2" preselected="$3"
    shift 3
    local labels=("$@") count=$#
    local checked=() i cur=0 key rest old_stty=""
    for i in "${!labels[@]}"; do
        case " ${preselected} " in
            *" $((i + 1)) "*) checked+=(1) ;;
            *) checked+=(0) ;;
        esac
    done
    CHECKBOX_RESULT=""
    old_stty="$(stty -g 2>/dev/null)" || old_stty=""
    # -isig：Ctrl-C 读成字节自行处理为取消，不靠信号打断；
    # 退出各路径统一恢复原终端状态。
    stty -echo -icanon -isig min 1 time 0 2>/dev/null || true
    printf '\033[?25l' >&2
    local drawn=0 redraw_up=0 cols rows hint
    hint="↑↓ 移动，空格勾选/取消，a 全选，回车确认，q ${cancel_word}"
    while :; do
        # 重绘上移按上一帧实际占行数（含标题/提示行换行），
        # 窄终端长标签换行时不叠层。
        cols="$(term_cols)"
        rows=0
        # 整帧拼好一次 printf 输出，减少重绘中间态闪烁。
        local frame=""
        if [ "${drawn}" -eq 1 ] && [ "${redraw_up}" -gt 0 ]; then
            printf -v frame '\033[%dA' "${redraw_up}"
        fi
        frame="${frame}"$'\r\033[K'"${title}"$'\n\n'
        line_rows "${title}" "${cols}"; rows=$((rows + LINE_ROWS + 1))
        for i in "${!labels[@]}"; do
            local mark=' ' pointer='  '
            [ "${checked[${i}]}" -eq 1 ] && mark='x'
            [ "${i}" -eq "${cur}" ] && pointer='> '
            frame="${frame}"$'\r\033[K'"${pointer}[${mark}] ${labels[${i}]}"$'\n'
            line_rows "${pointer}[${mark}] ${labels[${i}]}" "${cols}"
            rows=$((rows + LINE_ROWS))
        done
        frame="${frame}"$'\r\033[K\n'
        rows=$((rows + 1))
        frame="${frame}"$'\r\033[K'"${hint}"
        printf '%s' "${frame}" >&2
        line_rows "${hint}" "${cols}"; rows=$((rows + LINE_ROWS))
        redraw_up=$((rows - 1))
        drawn=1
        if ! read_one_key; then
            # EOF/Ctrl-C：按取消处理，恢复终端
            restore_term "${old_stty}"
            printf '\n\n' >&2
            return 1
        fi
        key="${KEY_CHAR}"
        case "${key}" in
            ''|$'\n'|$'\r')
                restore_term "${old_stty}"
                printf '\n\n' >&2
                for i in "${!labels[@]}"; do
                    [ "${checked[${i}]}" -eq 1 ] \
                        && CHECKBOX_RESULT="${CHECKBOX_RESULT:+${CHECKBOX_RESULT} }$((i + 1))"
                done
                return 0 ;;
            ' ')
                if [ "${checked[${cur}]}" -eq 1 ]; then
                    checked[${cur}]=0
                else
                    checked[${cur}]=1
                fi ;;
            a|A)
                local any_unchecked=0
                for i in "${!labels[@]}"; do
                    [ "${checked[${i}]}" -eq 0 ] && any_unchecked=1
                done
                for i in "${!labels[@]}"; do
                    checked[${i}]="${any_unchecked}"
                done ;;
            j|J) cur=$(((cur + 1) % count)) ;;
            k|K) cur=$(((cur - 1 + count) % count)) ;;
            q|Q|$'\003')
                restore_term "${old_stty}"
                printf '\n\n' >&2
                return 1 ;;
            $'\033')
                # 方向键是 Esc [ A/B 或 application cursor 模式的
                # Esc O A/B 三字节；裸 Esc 为取消。
                rest=""
                IFS= read -rsn2 -t 0.05 rest || rest=""
                case "${rest}" in
                    '[A'|'OA') cur=$(((cur - 1 + count) % count)) ;;
                    '[B'|'OB') cur=$(((cur + 1) % count)) ;;
                    '')
                        restore_term "${old_stty}"
                        printf '\n\n' >&2
                        return 1 ;;
                    *) ;;
                esac ;;
            *) ;;
        esac
    done
}

# ---------- 单选菜单（v2.8.9） ----------
# 与打勾多选共用 raw 终端逐键读取：↑↓（j/k）移动、回车选定、
# 数字/字母键直达（标签以「编号) 」或「y) 」开头）、q/Esc/
# Ctrl-C/EOF 等价选 0 项（无 0 项时返回 1 表示取消）。
# 界面画 stderr，结果放 MENU_SELECT_RESULT（选中的编号/字母）。
MENU_SELECT_RESULT=""
menu_select() {
    with_int_trap _menu_select_inner "$@"
}
_menu_select_inner() {
    # $1 标题（可空） $2 取消词（返回/退出/取消） $3 默认编号
    # $4 提示行 $5.. 标签（「编号) 文本」）
    local title="$1" cancel_word="$2" default_key="$3" hint="$4"
    shift 4
    local labels=("$@") count=$# keys=() i cur=0 key rest old_stty=""
    for i in "${!labels[@]}"; do
        keys+=("${labels[${i}]%%)*}")
        [ "${keys[${i}]}" = "${default_key}" ] && cur="${i}"
    done
    MENU_SELECT_RESULT=""
    old_stty="$(stty -g 2>/dev/null)" || old_stty=""
    stty -echo -icanon -isig min 1 time 0 2>/dev/null || true
    printf '\033[?25l' >&2
    local drawn=0 pending="" redraw_up=0 cols rows
    while :; do
        # 重绘上移按上一帧实际占行数（含标题/提示行换行），
        # 窄终端长标签换行时不叠层。
        cols="$(term_cols)"
        rows=0
        local frame=""
        if [ "${drawn}" -eq 1 ] && [ "${redraw_up}" -gt 0 ]; then
            printf -v frame '\033[%dA' "${redraw_up}"
        fi
        if [ -n "${title}" ]; then
            frame="${frame}"$'\r\033[K'"${title}"$'\n\n'
            line_rows "${title}" "${cols}"; rows=$((rows + LINE_ROWS + 1))
        fi
        for i in "${!labels[@]}"; do
            local pointer='  '
            [ "${i}" -eq "${cur}" ] && pointer='> '
            frame="${frame}"$'\r\033[K'"${pointer}${labels[${i}]}"$'\n'
            line_rows "${pointer}${labels[${i}]}" "${cols}"
            rows=$((rows + LINE_ROWS))
        done
        frame="${frame}"$'\r\033[K\n'
        rows=$((rows + 1))
        frame="${frame}"$'\r\033[K'"${hint}"
        printf '%s' "${frame}" >&2
        line_rows "${hint}" "${cols}"; rows=$((rows + LINE_ROWS))
        redraw_up=$((rows - 1))
        drawn=1
        if [ -n "${pending}" ]; then
            # 两位编号第一位已按，等第二位（超时按一位选定）
            if ! IFS= read -rsn1 -t 0.6 key; then
                key=""
            fi
            if [ "${_KEY_INT}" -eq 1 ]; then
                restore_term "${old_stty}"
                printf '\n\n' >&2
                for i in "${!keys[@]}"; do
                    if [ "${keys[${i}]}" = "0" ]; then
                        MENU_SELECT_RESULT="0"
                        return 0
                    fi
                done
                return 1
            fi
            case "${key}" in
                [0-9])
                    local two="${pending}${key}"
                    pending=""
                    for i in "${!keys[@]}"; do
                        if [ "${keys[${i}]}" = "${two}" ]; then
                            restore_term "${old_stty}"
                            printf '\n\n' >&2
                            MENU_SELECT_RESULT="${two}"
                            return 0
                        fi
                    done
                    continue ;;
                *)
                    local one="${pending}"
                    pending=""
                    for i in "${!keys[@]}"; do
                        if [ "${keys[${i}]}" = "${one}" ]; then
                            restore_term "${old_stty}"
                            printf '\n\n' >&2
                            MENU_SELECT_RESULT="${one}"
                            return 0
                        fi
                    done
                    # 非数字键落到下面正常处理（key 已读出）
                    ;;
            esac
        elif ! read_one_key; then
            # EOF/Ctrl-C 等价选 0 项（无 0 项返回 1）
            restore_term "${old_stty}"
            printf '\n\n' >&2
            for i in "${!keys[@]}"; do
                if [ "${keys[${i}]}" = "0" ]; then
                    MENU_SELECT_RESULT="0"
                    return 0
                fi
            done
            return 1
        else
            key="${KEY_CHAR}"
        fi
        case "${key}" in
            ''|$'\n'|$'\r')
                restore_term "${old_stty}"
                printf '\n\n' >&2
                MENU_SELECT_RESULT="${keys[${cur}]}"
                return 0 ;;
            j|J) cur=$(((cur + 1) % count)) ;;
            k|K) cur=$(((cur - 1 + count) % count)) ;;
            q|Q|$'\003')
                restore_term "${old_stty}"
                printf '\n\n' >&2
                for i in "${!keys[@]}"; do
                    if [ "${keys[${i}]}" = "0" ]; then
                        MENU_SELECT_RESULT="0"
                        return 0
                    fi
                done
                return 1 ;;
            $'\033')
                rest=""
                IFS= read -rsn2 -t 0.05 rest || rest=""
                case "${rest}" in
                    '[A'|'OA') cur=$(((cur - 1 + count) % count)) ;;
                    '[B'|'OB') cur=$(((cur + 1) % count)) ;;
                    '')
                        restore_term "${old_stty}"
                        printf '\n\n' >&2
                        for i in "${!keys[@]}"; do
                            if [ "${keys[${i}]}" = "0" ]; then
                                MENU_SELECT_RESULT="0"
                                return 0
                            fi
                        done
                        return 1 ;;
                    *) ;;
                esac ;;
            [0-9])
                # 可能为两位编号首位时先等第二位
                local could_two=0
                for i in "${!keys[@]}"; do
                    case "${keys[${i}]}" in
                        "${key}"[0-9]) could_two=1 ;;
                    esac
                done
                if [ "${could_two}" -eq 1 ]; then
                    pending="${key}"
                    continue
                fi
                for i in "${!keys[@]}"; do
                    if [ "${keys[${i}]}" = "${key}" ]; then
                        restore_term "${old_stty}"
                        printf '\n\n' >&2
                        MENU_SELECT_RESULT="${key}"
                        return 0
                    fi
                done ;;
            [a-zA-Z])
                local lk="${key,,}"
                for i in "${!keys[@]}"; do
                    if [ "${keys[${i}]}" = "${lk}" ]; then
                        restore_term "${old_stty}"
                        printf '\n\n' >&2
                        MENU_SELECT_RESULT="${lk}"
                        return 0
                    fi
                done ;;
            *) ;;
        esac
    done
}

MENU_CHOICE=""
menu_choose() {
    # 单选菜单统一入口：tty 上下键选择，非 tty 回退编号输入。
    # $1 标题（可空） $2 默认编号（可空/0） $3 取消词
    # $4 回退提示文本（如「选择: 」「选择（回车=1）: 」）
    # $5.. 标签（「编号) 文本」，含 0 项）
    # 结果 MENU_CHOICE；EOF 返回 1（回退路径），tty 取消等价选 0。
    local title="$1" default_key="$2" cancel_word="$3" prompt_text="$4"
    shift 4
    MENU_CHOICE=""
    if checkbox_available; then
        menu_select "${title}" "${cancel_word}" "${default_key}" \
            "↑↓ 移动，回车选择，数字键直达，q ${cancel_word}" "$@" \
            || return 1
        MENU_CHOICE="${MENU_SELECT_RESULT}"
        return 0
    fi
    [ -n "${title}" ] && printf '%s\n\n' "${title}" >&2
    local label
    for label in "$@"; do
        printf '  %s\n\n' "${label}" >&2
    done
    printf '%s' "${prompt_text}" >&2
    local answer=""
    prompt_read answer || return 1
    MENU_CHOICE="$(normalize_number "${answer}")"
    return 0
}

invalid_input() {
    # 菜单/确认编号输入不合法统一提示：$1 为后缀（如「请选
    # 1/2/0。」「请重选。」），各处原文案不变。输出流由调用方
    # 重定向决定（默认 stdout，个别处 >&2）。
    printf '输入不合法，%s\n\n' "$1"
}

# ---------- 长耗时进度提示（v2.8.15） ----------
# with_progress <说明> <命令...>: tty 时延迟 2 秒后显示旋转
# 指示 + 已用秒数原地刷新（短操作不闪），完成清行并打完成行；
# 非 tty 只打开始/完成两行静态日志。进度走 /dev/tty（无则
# stderr），不污染 stdout 命令替换捕获。嵌套调用只跑命令。
PROGRESS_ACTIVE=0
PROGRESS_SPINNER_PID=""
PROGRESS_SPINNER_OWNER=""
PROGRESS_OUT=""
progress_stop() {
    # 停 spinner 并清行/恢复光标。die 在菜单子 shell 里 exit
    # 时 with_progress 尾部清理跑不到，on_exit_trap 调这里
    # 收尾；无 spinner 时无操作。
    # 只停自己启动的 spinner：子 shell 继承的 PROGRESS_SPINNER_PID
    # 是父 shell 的子进程，子 shell 的 on_exit_trap 若去 kill/wait
    # 它，会误杀父 spinner 且 wait 非子进程触发 bash 的
    # wait_for: No record of process 噪音（v3.2.2 实机）。
    [ -n "${PROGRESS_SPINNER_PID}" ] || return 0
    if [ "${PROGRESS_SPINNER_OWNER}" != "${BASHPID}" ]; then
        return 0
    fi
    kill "${PROGRESS_SPINNER_PID}" 2>/dev/null || true
    # spinner 启动时已 disown（不在 job 表里），这里不 wait：
    # kill 后 wait 已被 SIGCHLD 回收的 job 同样会触发
    # wait_for 噪音。短轮询等它退出清行即可，僵尸由 bash
    # 的 SIGCHLD 处理回收。
    local _tries=0
    while kill -0 "${PROGRESS_SPINNER_PID}" 2>/dev/null \
        && [ "${_tries}" -lt 10 ]; do
        sleep 0.05
        _tries=$((_tries + 1))
    done
    PROGRESS_SPINNER_PID=""
    PROGRESS_SPINNER_OWNER=""
    [ -n "${PROGRESS_OUT}" ] \
        && printf '\r\033[K\033[?25h' >"${PROGRESS_OUT}" 2>/dev/null
    PROGRESS_OUT=""
    return 0
}
progress_available() {
    [ "${SINGBOX_LITE_NO_PROGRESS:-0}" != "1" ] \
        && [ -t 2 ] && [ "${TERM:-}" != "dumb" ]
}
with_progress() {
    local label="$1"; shift
    if [ "${PROGRESS_ACTIVE}" -eq 1 ]; then
        "$@"
        return $?
    fi
    local start="${SECONDS}" rc=0 elapsed
    if ! progress_available; then
        printf '运行中：%s…\n' "${label}" >&2
        PROGRESS_ACTIVE=1
        "$@" || rc=$?
        PROGRESS_ACTIVE=0
        elapsed=$((SECONDS - start))
        if [ "${rc}" -eq 0 ]; then
            printf '✓ %s完成（%ss）\n\n' "${label}" "${elapsed}" >&2
        else
            printf '✗ %s失败（%ss）\n\n' "${label}" "${elapsed}" >&2
        fi
        return "${rc}"
    fi
    local out=/dev/stderr
    [ -w /dev/tty ] && out=/dev/tty
    # spinner 存活判断看启动它的 shell（BASHPID），不能用 $$：
    # $$ 在子 shell 里仍是主进程，菜单子 shell 被 die 退出后
    # spinner 会成孤儿继续刷屏（v2.8.17 修复增 Tunnel 失败
    # 回菜单后运行中残留）。
    local owner="${BASHPID}"
    local delay="${SINGBOX_LITE_PROGRESS_DELAY:-2}"
    # delay 参与 $((delay * 10)) 算术求值：非数字值（如
    # 数组下标形态）会被 bash 二次求值执行命令，必须先
    # 限定纯数字再进算术。
    case "${delay}" in ''|*[!0-9]*) delay=2 ;; esac
    delay="$(normalize_number "${delay}")"
    # 显示延迟可细到 0.1 秒（内部 API 等待用 0.3 秒：一串
    # 单个 <2 秒的请求总时长很长，若每个请求都等 2 秒才
    # 显示，整段等待全程空白）。完成行阈值与显示延迟分离，
    # 仍按 delay 秒，避免短请求刷完成行。
    local delay_tenths="${PROGRESS_DELAY_TENTHS:-$((delay * 10))}"
    (
        trap 'printf "\r\033[K\033[?25h" >"${out}" 2>/dev/null; exit 0' TERM INT
        # 延迟期内小步睡，被 kill 时 trap 能及时响应，
        # 不拖慢短操作。
        local waited=0
        while [ "${waited}" -lt "${delay_tenths}" ]; do
            kill -0 "${owner}" 2>/dev/null || exit 0
            sleep 0.1
            waited=$((waited + 1))
        done
        printf '\033[?25l' >"${out}" 2>/dev/null
        local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
        local i=0
        while kill -0 "${owner}" 2>/dev/null; do
            printf '\r\033[K%s 运行中：%s… %ss' "${frames[$((i % 10))]}" \
                "${label}" "$((SECONDS - start))" >"${out}" 2>/dev/null
            i=$((i + 1))
            sleep 0.2
        done
        printf '\r\033[K\033[?25h' >"${out}" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 &
    # spinner 只写 ${out}（tty/stderr），stdin/stdout 必须隔离：
    # with_progress 在命令替换里跑时，spinner 若继承 stdout 管道
    # 会拖住 EOF，响应捕获与候选回传都可能被竞态干扰。
    PROGRESS_SPINNER_PID=$!
    PROGRESS_SPINNER_OWNER="${owner}"
    # 移出 job 表：progress_stop 只 kill 不 wait，避免 wait
    # 已回收 job 的 wait_for 噪音（见 progress_stop 注释）。
    disown "${PROGRESS_SPINNER_PID}" 2>/dev/null || true
    PROGRESS_OUT="${out}"
    PROGRESS_ACTIVE=1
    "$@" || rc=$?
    PROGRESS_ACTIVE=0
    progress_stop
    elapsed=$((SECONDS - start))
    # 短操作（未到延迟）不打完成行，避免闪一下又一行噪音。
    if [ "${elapsed}" -ge "${delay}" ]; then
        if [ "${rc}" -eq 0 ]; then
            printf '✓ %s完成（%ss）\n\n' "${label}" "${elapsed}" >"${out}"
        else
            printf '✗ %s失败（%ss）\n\n' "${label}" "${elapsed}" >"${out}"
        fi
    fi
    return "${rc}"
}

with_progress_tty() {
    # 高频/内部等待（CF API、服务启停、真连测试等）专用：
    # 只在 tty 显示运行中提示，非 tty 静默不刷日志。显示
    # 延迟 0.3 秒（不等 2 秒）：这类等待常是一串短请求，
    # 逐个等 2 秒等于全程无提示（v2.8.16 修复增 Tunnel
    # 时读域名空白）。完成行仍只在 >=2 秒时打。
    local label="$1"; shift
    if progress_available; then
        PROGRESS_DELAY_TENTHS=3 with_progress "${label}" "$@"
        return $?
    fi
    "$@"
}

run_quiet() {
    # $1 可接受的退出码列表（空格分隔，如 "0" 或 "0 2"），其余为命令。
    # 收起不必要的详细输出（acme 签发/续期等）：成功只留调用方的
    # 关键步骤与结果日志；失败时把捕获的详情打到 stderr 再返回原码。
    local _ok=" $1 " _logf _rc=0
    shift
    _logf="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-quiet.XXXXXX")" || return 1
    chmod 600 "${_logf}" 2>/dev/null || true
    "$@" >"${_logf}" 2>&1 || _rc=$?
    case "${_ok}" in
        *" ${_rc} "*) ;;
        *)
            if [ -s "${_logf}" ]; then
                cat "${_logf}" >&2
                printf '\n' >&2
            fi
            ;;
    esac
    rm -f "${_logf}"
    return "${_rc}"
}

confirm() {
    # 确认：y/yes 返回 0；回车/n/no/EOF/非交互无 --yes 返回 1
    # （普通取消，不 die）；其它输入不默认当否，重问。菜单层捕获
    # 返回码回到菜单；CLI 入口把非零转退出码。调用方必须写
    # confirm "..." || return 1，不得忽略返回值。--yes 非交互
    # 路径直接通过（其语义含确认危险 outbound 字段，见
    # validate_outbound_json）。
    [ "${ASSUME_YES}" -eq 1 ] && return 0
    if checkbox_available; then
        if menu_select "$1" '取消' 'n' \
            '↑↓ 移动，回车确认，y/n 直达' 'y) 是' 'n) 否（默认）'; then
            [ "${MENU_SELECT_RESULT}" = "y" ] && return 0
        fi
        printf '已取消，未做改动。\n\n'
        return 1
    fi
    local answer=""
    while :; do
        printf '%s（回车=n）[y/N] ' "$1"
        if ! prompt_read answer; then
            printf '\n\n已取消（输入结束），未做改动。\n\n'
            return 1
        fi
        local _a="${answer,,}"; _a="${_a//[[:space:]]/}"
        case "${_a}" in
            y|yes) return 0 ;;
            ''|n|no|0) printf '已取消，未做改动。\n\n'; return 1 ;;
            *) printf '请输入 y 或 n（回车 = n）。\n\n' ;;
        esac
    done
}

confirm_numbered() {
    # 编号确认（减少打字）：1 确认 / 2 取消，回车/EOF 默认取消。
    # --yes 直接通过；非交互无 --yes 返回 1。调用方写
    # confirm_numbered "..." || return 1。
    [ "${ASSUME_YES}" -eq 1 ] && return 0
    if checkbox_available; then
        if menu_select "$1" '取消' '2' \
            '↑↓ 移动，回车选择，数字键直达，q 取消' \
            '1) 确认' '2) 取消（默认）'; then
            [ "${MENU_SELECT_RESULT}" = "1" ] && return 0
        fi
        printf '已取消，未做改动。\n\n'
        return 1
    fi
    local answer=""
    while :; do
        printf '%s\n\n  1) 确认\n\n  2) 取消（默认）\n\n选择（回车=2）: ' "$1"
        if ! prompt_read answer; then
            printf '已取消，未做改动。\n\n'
            return 1
        fi
        answer="$(normalize_number "${answer}")"
        case "${answer}" in
            1) return 0 ;;
            2|''|0) printf '已取消，未做改动。\n\n'; return 1 ;;
            *) invalid_input '请选 1 或 2（回车=2）。' ;;
        esac
    done
}

ask_yes_no() {
    # $1 问题 $2 默认 y|n。y=0, n=1, EOF=2（与回车取默认区分，
    # EOF 一律按取消处理，绝不按默认执行）。只接受回车/y/yes/
    # n/no（大小写不敏感），其它输入重问，不默认当否。
    if checkbox_available; then
        local yes_label='y) 是' no_label='n) 否'
        if [ "$2" = "y" ]; then
            yes_label='y) 是（默认）'
        else
            no_label='n) 否（默认）'
        fi
        if menu_select "$1" '取消' "$2" \
            '↑↓ 移动，回车确认，y/n 直达' "${yes_label}" "${no_label}"; then
            [ "${MENU_SELECT_RESULT}" = "y" ] && return 0
            return 1
        fi
        return 2
    fi
    local answer="" hint="（回车=n）[y/N]"
    [ "$2" = "y" ] && hint="（回车=y）[Y/n]"
    while :; do
        printf '%s %s ' "$1" "${hint}"
        if ! prompt_read answer; then
            printf '\n\n'
            return 2
        fi
        local _a="${answer,,}"; _a="${_a//[[:space:]]/}"
        case "${_a}" in
            '') [ "$2" = "y" ] && return 0 || return 1 ;;
            y|yes) return 0 ;;
            n|no) return 1 ;;
            0) return 2 ;;
            *) printf '请输入 y 或 n（回车 = %s）。\n\n' "$2" ;;
        esac
    done
}

SS_MISSING_WARNED=0
warn_ss_missing() {
    # ss 是基础依赖（preflight/apt 都会装 iproute2）；缺失时
    # 不用 /dev/tcp 回退（只探 127.0.0.1、会误判绑外部 IP 的
    # 监听且会真连目标服务），明示无法准确查占用。
    [ "${SS_MISSING_WARNED}" -eq 1 ] && return 0
    SS_MISSING_WARNED=1
    warn "错误: 缺少 ss（iproute2），无法检查端口占用，已拒绝继续；请先 apt-get install -y iproute2。"
}

port_in_use() {
    # 0=占用 1=空闲 2=缺少 ss 无法判断（调用方不得当空闲）。
    local port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        warn_ss_missing
        return 2
    fi
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}\$"
}

udp_port_in_use() {
    # 0=占用 1=空闲 2=缺少 ss 无法判断（调用方不得当空闲）。
    local port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        warn_ss_missing
        return 2
    fi
    ss -ulnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}\$"
}

port_occupant() {
    local flag="-tlnp"
    [ "$2" = "udp" ] && flag="-ulnp"
    ss ${flag} 2>/dev/null | grep -E "[:.]$1[[:space:]]" | head -n 1 \
        | sed -n 's/.*users:(\(.*\))/\1/p'
}

port_free_error() {
    # $1 端口 $2 tcp|udp $3 用途。空闲返回 0；占用打印原因返回 1。
    local port="$1" proto="$2" what="$3" occupant="" rc=0
    if [ "${proto}" = "udp" ]; then
        udp_port_in_use "${port}" || rc=$?
    else
        port_in_use "${port}" || rc=$?
    fi
    if [ "${rc}" -eq 2 ]; then
        printf '缺少 ss（iproute2），无法检查端口 %s/%s（%s）是否占用。已拒绝，请先 apt-get install -y iproute2。' \
            "${port}" "${proto}" "${what}"
        return 1
    fi
    [ "${rc}" -eq 0 ] || return 0
    occupant="$(port_occupant "${port}" "${proto}")"
    printf '端口 %s/%s（%s）已被占用%s。已拒绝，不强占。请先释放该端口或换端口。' \
        "${port}" "${proto}" "${what}" \
        "${occupant:+，占用进程: ${occupant}}"
    return 1
}

check_port_free() {
    local err
    err="$(port_free_error "$1" "$2" "$3")" || die "${err}"
}

# ---------- 端口劫持规则检测与清理（v3.0.1） ----------
# 旧 Docker 等残留的 DNAT/REDIRECT 规则会把脚本端口的流量
# 转发到已不存在的容器：ss 看监听一切正常，节点却不通（真实
# 事故：残留 DNAT 劫持 80/443，Reality 不通、AnyTLS 高位
# 端口正常）。原则：用了脚本就是脚本接管节点端口——残留规则
# 自动清理，指向活服务的规则才询问。doctor 只报告，repair
# 与 install 清理。规则文本一律按 token 解析后以 argv 传给
# iptables/nft，绝不 eval；解析不了的规则按活冲突报告、不删。
HIJACK_SEP=$'\037'
HIJACK_RECORDS=()
HIJACK_DOCKER_RULES=()
HIJACK_DOCKER_CHAINS=()
HIJACK_SCAN_STATUS="ok"
HIJACK_UNREADABLE=""
HIJACK_PORTS=""
HIJACK_LIVE_APPROVED=0
HIJACK_GATE_SIG=""
RULE_TOKENS=()

hijack_script_ports() {
    # 输出脚本当前对外端口清单（每行 port/proto，去重）：按已
    # 启用功能取，有伪装站含 80。内部端口不查：外部 DNAT
    # 劫持不到 127.0.0.1 内部入站。Reality 直听主端口也查。
    local out="" p
    feature_enabled camo && out="${out} ${HTTP_PORT}/tcp"
    { feature_enabled reality || needs_nginx; } && out="${out} ${CFG_PORT}/tcp"
    feature_enabled hy2 && out="${out} ${CFG_PORT}/udp"
    feature_enabled anytls && [ -n "${CFG_ANYTLS_PORT:-}" ] \
        && out="${out} ${CFG_ANYTLS_PORT}/tcp"
    feature_enabled cdn && [ -n "${CFG_CDN_ORIGIN_PORT:-}" ] \
        && out="${out} ${CFG_CDN_ORIGIN_PORT}/tcp"
    if feature_enabled ss2022 && [ -n "${CFG_SS_PORT:-}" ]; then
        out="${out} ${CFG_SS_PORT}/tcp ${CFG_SS_PORT}/udp"
    fi
    local seen=" "
    for p in ${out}; do
        case "${seen}" in *" ${p} "*) continue ;; esac
        seen="${seen}${p} "
        printf '%s\n' "${p}"
    done
}

hijack_dport_hit() {
    # $1 规则协议 tcp|udp|all, $2 dport 规格（单端口/范围
    # lo:hi 或 lo-hi/逗号列表/空=全部端口）。命中脚本端口时
    # 输出 port/proto 并返回 0。
    local proto="$1" spec="$2" entry port eproto lo hi part hits=""
    while IFS= read -r entry; do
        [ -n "${entry}" ] || continue
        port="${entry%%/*}"; eproto="${entry##*/}"
        [ "${proto}" = "all" ] || [ "${proto}" = "${eproto}" ] || continue
        if [ -z "${spec}" ]; then
            hits="${hits:+${hits} }${entry}"; continue
        fi
        local IFS=','
        for part in ${spec}; do
            case "${part}" in
                *:*)
                    lo="${part%%:*}"; hi="${part##*:}" ;;
                *-*)
                    lo="${part%%-*}"; hi="${part##*-}" ;;
                *)
                    lo="${part}"; hi="${part}" ;;
            esac
            case "${lo}" in ''|*[!0-9]*) continue ;; esac
            case "${hi}" in ''|*[!0-9]*) continue ;; esac
            lo="$(normalize_port "${lo}")"; hi="$(normalize_port "${hi}")"
            if [ "${port}" -ge "${lo}" ] && [ "${port}" -le "${hi}" ]; then
                hits="${hits:+${hits} }${entry}"; break
            fi
        done
        unset IFS
    done <<EOF_HP
${HIJACK_PORTS}
EOF_HP
    [ -n "${hits}" ] || return 1
    printf '%s' "${hits}"
}

tokenize_rule() {
    # $1 规则行 -> RULE_TOKENS 数组。处理单/双引号与反斜杠
    # 转义；未闭合引号/控制字符返回 1。只分词不求值，含
    # $()/反引号/分号的 token 原样保留为普通参数。
    RULE_TOKENS=()
    local line="$1" i c cur="" quote="" has=0
    case "${line}" in *[$'\001'-$'\010'$'\013'-$'\037'$'\177']*) return 1 ;; esac
    for ((i = 0; i < ${#line}; i++)); do
        c="${line:i:1}"
        if [ -n "${quote}" ]; then
            if [ "${c}" = "${quote}" ]; then
                quote=""
            elif [ "${c}" = '\' ] && [ "${quote}" = '"' ]; then
                i=$((i + 1)); [ "${i}" -lt "${#line}" ] || return 1
                cur+="${line:i:1}"
            else
                cur+="${c}"
            fi
            has=1
        elif [ "${c}" = '"' ] || [ "${c}" = "'" ]; then
            quote="${c}"; has=1
        elif [ "${c}" = '\' ]; then
            i=$((i + 1)); [ "${i}" -lt "${#line}" ] || return 1
            cur+="${line:i:1}"; has=1
        elif [ "${c}" = ' ' ] || [ "${c}" = $'\t' ]; then
            if [ "${has}" -eq 1 ]; then
                RULE_TOKENS+=("${cur}"); cur=""; has=0
            fi
        else
            cur+="${c}"; has=1
        fi
    done
    [ -z "${quote}" ] || return 1
    [ "${has}" -eq 1 ] && RULE_TOKENS+=("${cur}")
    [ "${#RULE_TOKENS[@]}" -gt 0 ]
}

hijack_iface_exists() {
    # 0 存在 / 1 不存在 / 2 无法判断（无 ip 命令）
    command -v ip >/dev/null 2>&1 || return 2
    ip link show dev "$1" >/dev/null 2>&1
}

hijack_docker_bridges() {
    # 0 有 docker 网桥 / 1 无 / 2 无法判断
    command -v ip >/dev/null 2>&1 || return 2
    local out
    out="$(ip -o link show 2>/dev/null)" || return 2
    printf '%s' "${out}" | grep -Eq ': (docker0|br-[0-9a-f]+)[@:]'
}

hijack_docker_absent() {
    # Docker 整体不存在：无网桥，且（无 docker 二进制或服务
    # 未运行）。拿不准（无 ip/有网桥/服务在跑）返回 1 保守。
    local br=0
    hijack_docker_bridges || br=$?
    [ "${br}" -eq 1 ] || return 1
    command -v docker >/dev/null 2>&1 || return 0
    if command -v systemctl >/dev/null 2>&1; then
        [ "$(service_state docker.service)" != "active" ]
        return $?
    fi
    return 1
}

hijack_listener() {
    # $1 proto $2 port：0 有监听 / 1 无 / 2 无法判断（无 ss）
    command -v ss >/dev/null 2>&1 || return 2
    if [ "$1" = "udp" ]; then
        udp_port_in_use "$2"
    else
        port_in_use "$2"
    fi
}

hijack_target_local() {
    # $1 IP：0 本机地址（含回环）/ 1 非本机 / 2 无法判断
    case "$1" in 127.*|::1) return 0 ;; esac
    command -v ip >/dev/null 2>&1 || return 2
    local out
    out="$(ip -o addr show 2>/dev/null)" || return 2
    printf '%s' "${out}" | grep -Fq " $1/"
}

hijack_classify() {
    # $1 链名 $2 kind(DNAT|REDIRECT) $3 目标IP(可空) $4 目标端口
    # $5 协议 $6 入接口(可空) $7 入接口是否取反(0/1)
    # 输出 stale|live + 原因（空格分隔，原因不含空格）。
    # 保守原则：证据确凿是残留才判 stale，拿不准判 live。
    local chain="$1" kind="$2" tip="$3" tport="$4" proto="$5" \
        iface="$6" neg="$7" rc=0
    if [ -n "${iface}" ] && [ "${neg}" != "1" ]; then
        hijack_iface_exists "${iface}" || rc=$?
        if [ "${rc}" -eq 1 ]; then
            printf 'stale 入接口%s不存在' "${iface}"; return 0
        fi
    fi
    case "${chain}" in
        DOCKER|DOCKER-*)
            if hijack_docker_absent; then
                printf 'stale Docker已不存在的残留规则'; return 0
            fi
            ;;
    esac
    # Docker 生成的规则带网桥接口条件（! -i br-* 等），Docker
    # 已不存在时即残留，不看目标网段（172.16/12 也可能是有意
    # 转发到局域网主机，不能凭网段判死）。
    case "${iface}" in
        docker0|br-[0-9a-f]*)
            if hijack_docker_absent; then
                printf 'stale Docker已不存在的残留规则'; return 0
            fi
            ;;
    esac
    if [ "${kind}" = "REDIRECT" ]; then
        case "${tport}" in ''|*[!0-9]*)
            printf 'live 重定向目标无法解析'; return 0 ;;
        esac
        rc=0; hijack_listener "${proto}" "${tport}" || rc=$?
        if [ "${rc}" -eq 1 ]; then
            printf 'stale 重定向目标端口无监听'; return 0
        fi
        printf 'live 重定向目标可能在用'; return 0
    fi
    # DNAT 到本机地址但目标端口无监听：流量被转进黑洞，残留。
    rc=0; hijack_target_local "${tip}" || rc=$?
    if [ "${rc}" -eq 0 ] && [ -n "${tport}" ]; then
        local lrc=0
        hijack_listener "${proto}" "${tport}" || lrc=$?
        if [ "${lrc}" -eq 1 ]; then
            printf 'stale 目标为本机且端口无监听'; return 0
        fi
    fi
    printf 'live 目标可能还活着'
}

hijack_add_record() {
    # $1 backend $2 位置 $3 命中port/proto $4 目标描述
    # $5 class $6 原因 $7 删除载荷 $8 链内序号
    HIJACK_RECORDS+=("$1${HIJACK_SEP}$2${HIJACK_SEP}$3${HIJACK_SEP}$4${HIJACK_SEP}$5${HIJACK_SEP}$6${HIJACK_SEP}$7${HIJACK_SEP}$8")
}

hijack_scan_iptables() {
    # $1 backend(ipt4|ipt6) $2 命令(iptables|ip6tables)
    # 返回 0 已扫 / 3 无此工具 / 4 读不了
    local backend="$1" cmd="$2"
    command -v "${cmd}" >/dev/null 2>&1 || return 3
    local out
    out="$("${cmd}" -t nat -S 2>/dev/null)" || return 4
    # 只查 PREROUTING 可达链上的规则：OUTPUT 独占链的 DNAT
    # 只影响本机外连、不劫持入站节点流量，不报不删。
    local -A reachable=([PREROUTING]=1)
    local edges="" eline echain etarget changed=1 e
    while IFS= read -r eline; do
        case "${eline}" in '-A '*) ;; *) continue ;; esac
        echain="${eline#-A }"; echain="${echain%% *}"
        if [[ "${eline}" =~ [[:space:]]-j[[:space:]]([A-Za-z0-9_-]+) ]]; then
            edges="${edges} ${echain}>${BASH_REMATCH[1]}"
        fi
    done <<EOF_HE
${out}
EOF_HE
    while [ "${changed}" -eq 1 ]; do
        changed=0
        for e in ${edges}; do
            if [ -n "${reachable[${e%%>*}]:-}" ] \
                && [ -z "${reachable[${e##*>}]:-}" ]; then
                reachable[${e##*>}]=1; changed=1
            fi
        done
    done
    local -A chain_idx=()
    local line chain idx
    while IFS= read -r line; do
        case "${line}" in '-A '*) ;; *) continue ;; esac
        chain="${line#-A }"; chain="${chain%% *}"
        idx=$(( ${chain_idx[${chain}]:-0} + 1 ))
        chain_idx[${chain}]="${idx}"
        [ -n "${reachable[${chain}]:-}" ] || continue
        case "${line}" in
            *' -j DNAT'*|*' -j REDIRECT'*) ;;
            *) continue ;;
        esac
        if ! tokenize_rule "${line}"; then
            hijack_add_record "${backend}" "nat/${chain}" "未知" \
                "无法解析的规则" "live" "规则无法解析需手动处理" \
                "UNPARSEABLE" "${idx}"
            continue
        fi
        local proto="all" dport="" kind="" dest="" tports="" \
            iface="" iface_neg=0 i tok neg=0
        for ((i = 0; i < ${#RULE_TOKENS[@]}; i++)); do
            tok="${RULE_TOKENS[i]}"
            case "${tok}" in
                '!')
                    neg=1 ;;
                -p|--protocol)
                    proto="${RULE_TOKENS[i + 1]:-all}"; neg=0 ;;
                --dport|--destination-port)
                    dport="${RULE_TOKENS[i + 1]:-}"; neg=0 ;;
                --dports)
                    dport="${RULE_TOKENS[i + 1]:-}"; neg=0 ;;
                -i|--in-interface)
                    iface="${RULE_TOKENS[i + 1]:-}"; iface_neg="${neg}"; neg=0 ;;
                -j|--jump)
                    kind="${RULE_TOKENS[i + 1]:-}"; neg=0 ;;
                --to-destination)
                    dest="${RULE_TOKENS[i + 1]:-}"; neg=0 ;;
                --to-ports)
                    tports="${RULE_TOKENS[i + 1]:-}"; neg=0 ;;
                *)
                    neg=0 ;;
            esac
        done
        case "${kind}" in DNAT|REDIRECT) ;; *) continue ;; esac
        case "${proto}" in
            tcp|udp) ;;
            all|0) proto="all" ;;
            *) continue ;;
        esac
        local hit
        hit="$(hijack_dport_hit "${proto}" "${dport}")" || continue
        local tip="" tport="" tdesc=""
        if [ "${kind}" = "REDIRECT" ]; then
            tport="${tports%%-*}"
            tdesc="本机:${tports}"
        else
            tdesc="${dest}"
            case "${dest}" in
                '['*']'*)
                    tip="${dest#\[}"; tip="${tip%%\]*}"
                    tport="${dest##*\]:}"
                    [ "${tport}" = "${dest}" ] && tport=""
                    ;;
                *:*)
                    tip="${dest%:*}"; tport="${dest##*:}"
                    case "${tip}" in *-*) tip="${tip%%-*}" ;; esac
                    case "${tport}" in *-*) tport="${tport%%-*}" ;; esac
                    ;;
                *)
                    tip="${dest%%-*}" ;;
            esac
            case "${tport}" in ''|*[!0-9]*) tport="" ;; esac
        fi
        local cls reason
        read -r cls reason <<EOF_HC
$(hijack_classify "${chain}" "${kind}" "${tip}" "${tport}" \
    "${hit##*/}" "${iface}" "${iface_neg}")
EOF_HC
        hijack_add_record "${backend}" "nat/${chain}" "${hit}" \
            "${tdesc}" "${cls}" "${reason}" "${line}" "${idx}"
    done <<EOF_HS
${out}
EOF_HS
    return 0
}

hijack_scan_docker_residue() {
    # Docker 整体不存在时，登记全部 Docker iptables 规则与链
    # （四表、v4/v6），供清理器连带清掉。Docker 还在则不登记。
    hijack_docker_absent || return 0
    local backend cmd table out line chain idx
    for backend in ipt4 ipt6; do
        cmd="iptables"; [ "${backend}" = "ipt6" ] && cmd="ip6tables"
        command -v "${cmd}" >/dev/null 2>&1 || continue
        for table in raw mangle nat filter; do
            out="$("${cmd}" -t "${table}" -S 2>/dev/null)" || continue
            local -A chain_idx=()
            while IFS= read -r line; do
                case "${line}" in
                    '-N DOCKER'*)
                        chain="${line#-N }"; chain="${chain%% *}"
                        HIJACK_DOCKER_CHAINS+=("${backend}${HIJACK_SEP}${table}${HIJACK_SEP}${chain}")
                        ;;
                    '-A '*)
                        chain="${line#-A }"; chain="${chain%% *}"
                        idx=$(( ${chain_idx[${chain}]:-0} + 1 ))
                        chain_idx[${chain}]="${idx}"
                        case "${line}" in
                            '-A DOCKER '*|'-A DOCKER-'*|\
                            *' -j DOCKER '*|*' -j DOCKER'|*' -j DOCKER-'*|\
                            *' br-'[0-9a-f]*|*' docker0'*|\
                            *' -s 172.1'[6-9].*'-j MASQUERADE'*|\
                            *' -s 172.2'[0-9].*'-j MASQUERADE'*|\
                            *' -s 172.3'[01].*'-j MASQUERADE'*)
                                HIJACK_DOCKER_RULES+=("${backend}${HIJACK_SEP}${table}${HIJACK_SEP}${idx}${HIJACK_SEP}${line}")
                                ;;
                        esac
                        ;;
                esac
            done <<EOF_HD
${out}
EOF_HD
        done
    done
    return 0
}

hijack_scan_nft() {
    # nft 原生规则集。iptables-nft 后端下 ip/ip6 的标准表与
    # iptables 视图重复，对应 iptables 命令存在时跳过防双删；
    # inet 与非标准表名（如 firewalld）照常查。
    command -v nft >/dev/null 2>&1 || return 3
    local out
    out="$(nft -a list ruleset 2>/dev/null)" || return 4
    local line family="" table="" chain="" trimmed hook=""
    while IFS= read -r line; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        case "${trimmed}" in
            'table '*)
                local _t
                read -r _t family table _t <<EOF_HT
${trimmed}
EOF_HT
                chain=""; hook=""
                continue
                ;;
            'chain '*)
                chain="${trimmed#chain }"; chain="${chain%% *}"
                chain="${chain%\{}"
                hook=""
                continue
                ;;
            'type nat hook '*)
                hook="${trimmed#type nat hook }"; hook="${hook%% *}"
                continue
                ;;
            '}')
                continue
                ;;
        esac
        [ -n "${family}" ] && [ -n "${chain}" ] || continue
        [ "${hook}" != "output" ] || continue
        case "${family}" in
            ip)
                case "${table}" in
                    nat|filter|raw|mangle|security)
                        command -v iptables >/dev/null 2>&1 && continue
                        ;;
                esac
                ;;
            ip6)
                case "${table}" in
                    nat|filter|raw|mangle|security)
                        command -v ip6tables >/dev/null 2>&1 && continue
                        ;;
                esac
                ;;
        esac
        case "${trimmed}" in
            *' dnat '*|*' redirect '*) ;;
            *) continue ;;
        esac
        local kind="DNAT"
        case "${trimmed}" in *' redirect '*) kind="REDIRECT" ;; esac
        local proto="all" dport=""
        if [[ "${trimmed}" =~ (tcp|udp)[[:space:]]+dport[[:space:]]+(\{[^\}]*\}|[0-9]+(-[0-9]+)?) ]]; then
            proto="${BASH_REMATCH[1]}"
            dport="${BASH_REMATCH[2]}"
            dport="${dport//[\{\} ]/}"
        fi
        local hit
        hit="$(hijack_dport_hit "${proto}" "${dport}")" || continue
        local handle=""
        if [[ "${trimmed}" =~ \#[[:space:]]handle[[:space:]]([0-9]+) ]]; then
            handle="${BASH_REMATCH[1]}"
        fi
        local target="" tip="" tport=""
        if [ "${kind}" = "REDIRECT" ]; then
            if [[ "${trimmed}" =~ redirect[[:space:]]+to[[:space:]]+:?([0-9]+) ]]; then
                tport="${BASH_REMATCH[1]}"; target="本机:${tport}"
            fi
        elif [[ "${trimmed}" =~ dnat[[:space:]]+(ip6?[[:space:]]+)?to[[:space:]]+(\[[0-9a-fA-F:]+\]|[0-9.]+)(:([0-9]+))? ]]; then
            tip="${BASH_REMATCH[2]}"; tport="${BASH_REMATCH[4]:-}"
            tip="${tip#\[}"; tip="${tip%\]}"
            target="${tip}${tport:+:${tport}}"
        fi
        local iface="" iface_neg=0
        if [[ "${trimmed}" =~ iifname[[:space:]]+(!=)?[[:space:]]*\"?([A-Za-z0-9_.-]+)\"? ]]; then
            [ -n "${BASH_REMATCH[1]:-}" ] && iface_neg=1
            iface="${BASH_REMATCH[2]}"
        fi
        local cls reason
        read -r cls reason <<EOF_HC2
$(hijack_classify "${chain}" "${kind}" "${tip}" "${tport}" \
    "${hit##*/}" "${iface}" "${iface_neg}")
EOF_HC2
        local payload="${family}|${table}|${chain}|${handle}|${trimmed}"
        [ -n "${handle}" ] || { cls="live"; reason="规则无handle需手动处理"; }
        hijack_add_record "nft" "${family}/${table}/${chain}" \
            "${hit}" "${target:-未知}" "${cls}" "${reason}" \
            "${payload}" "0"
    done <<EOF_HN
${out}
EOF_HN
    return 0
}

hijack_scan() {
    HIJACK_RECORDS=()
    HIJACK_DOCKER_RULES=()
    HIJACK_DOCKER_CHAINS=()
    HIJACK_UNREADABLE=""
    HIJACK_PORTS="$(hijack_script_ports)"
    local tools=0 rc=0
    hijack_scan_iptables ipt4 iptables || rc=$?
    case "${rc}" in
        0) tools=1 ;;
        4) tools=1; HIJACK_UNREADABLE="${HIJACK_UNREADABLE} iptables" ;;
    esac
    rc=0
    hijack_scan_iptables ipt6 ip6tables || rc=$?
    case "${rc}" in
        0) tools=1 ;;
        4) tools=1; HIJACK_UNREADABLE="${HIJACK_UNREADABLE} ip6tables" ;;
    esac
    rc=0
    hijack_scan_nft || rc=$?
    case "${rc}" in
        0) tools=1 ;;
        4) tools=1; HIJACK_UNREADABLE="${HIJACK_UNREADABLE} nft" ;;
    esac
    hijack_scan_docker_residue
    if [ "${tools}" -eq 0 ]; then
        HIJACK_SCAN_STATUS="notools"
    elif [ -n "${HIJACK_UNREADABLE}" ]; then
        HIJACK_SCAN_STATUS="unreadable"
    else
        HIJACK_SCAN_STATUS="ok"
    fi
    return 0
}

hijack_count() {
    # $1 class 过滤（stale|live|all）
    local n=0 rec cls
    for rec in "${HIJACK_RECORDS[@]}"; do
        cls="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f5)"
        [ "$1" = "all" ] || [ "${cls}" = "$1" ] || continue
        n=$((n + 1))
    done
    printf '%s' "${n}"
}

hijack_print_records() {
    # $1 class 过滤；逐条打印（不含删除载荷原文中的敏感信息，
    # 规则本身无凭据）。
    local rec backend pos hit target cls reason
    for rec in "${HIJACK_RECORDS[@]}"; do
        IFS="${HIJACK_SEP}" read -r backend pos hit target cls reason _rest \
            <<< "${rec}"
        [ "$1" = "all" ] || [ "${cls}" = "$1" ] || continue
        if [ "${cls}" = "stale" ]; then
            printf '  - [%s %s] %s 被转发到 %s（残留：%s）\n' \
                "${backend}" "${pos}" "${hit}" "${target}" "${reason}"
        else
            printf '  - [%s %s] %s 被转发到 %s（活冲突：%s）\n' \
                "${backend}" "${pos}" "${hit}" "${target}" "${reason}"
        fi
    done
}

hijack_ipt_cmd() {
    [ "$1" = "ipt6" ] && printf 'ip6tables' || printf 'iptables'
}

hijack_delete_record() {
    # $1 记录。按精确规格删一条。
    local backend pos hit target cls reason payload idx
    IFS="${HIJACK_SEP}" read -r backend pos hit target cls reason payload idx \
        <<< "$1"
    [ "${payload}" != "UNPARSEABLE" ] || return 1
    if [ "${backend}" = "nft" ]; then
        local fam tbl ch handle _raw
        IFS='|' read -r fam tbl ch handle _raw <<< "${payload}"
        case "${handle}" in ''|*[!0-9]*) return 1 ;; esac
        case "${fam}" in ip|ip6|inet) ;; *) return 1 ;; esac
        case "${tbl}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
        case "${ch}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
        nft delete rule "${fam}" "${tbl}" "${ch}" handle "${handle}" \
            >/dev/null 2>&1
        return $?
    fi
    tokenize_rule "${payload}" || return 1
    [ "${RULE_TOKENS[0]:-}" = "-A" ] || return 1
    RULE_TOKENS[0]="-D"
    "$(hijack_ipt_cmd "${backend}")" -t nat "${RULE_TOKENS[@]}" \
        >/dev/null 2>&1
}

hijack_restore_record() {
    # $1 记录。把已删规则加回（iptables 按原链内序号插入；
    # nft 追加到链尾，顺序可能变化）。
    local backend pos hit target cls reason payload idx
    IFS="${HIJACK_SEP}" read -r backend pos hit target cls reason payload idx \
        <<< "$1"
    [ "${payload}" != "UNPARSEABLE" ] || return 1
    if [ "${backend}" = "nft" ]; then
        local fam tbl ch handle raw
        IFS='|' read -r fam tbl ch handle raw <<< "${payload}"
        raw="${raw% # handle *}"
        tokenize_rule "${raw}" || return 1
        nft add rule "${fam}" "${tbl}" "${ch}" "${RULE_TOKENS[@]}" \
            >/dev/null 2>&1
        return $?
    fi
    tokenize_rule "${payload}" || return 1
    [ "${RULE_TOKENS[0]:-}" = "-A" ] || return 1
    local chain="${RULE_TOKENS[1]:-}"
    case "${idx}" in ''|*[!0-9]*|0) idx=1 ;; esac
    "$(hijack_ipt_cmd "${backend}")" -t nat -I "${chain}" "${idx}" \
        "${RULE_TOKENS[@]:2}" >/dev/null 2>&1
}

hijack_rules_file() {
    # $1 backend -> 持久化文件路径
    case "$1" in
        ipt4) printf '%s/etc/iptables/rules.v4' "${PREFIX}" ;;
        ipt6) printf '%s/etc/iptables/rules.v6' "${PREFIX}" ;;
        nft) printf '%s/etc/nftables.conf' "${PREFIX}" ;;
    esac
}

hijack_filter_rules_content() {
    # $1 输入文件 $2 输出文件 $3 backend。删掉与已删规则对应
    # 的行；Docker 已不存在时连带删 Docker 残留行。其余行
    # 原样保留。已删规则行清单从全局 HIJACK_DELETED_LINES 读
    # （每行 backend<TAB>原文）。
    local in="$1" out="$2" backend="$3" line trimmed dline dback drop
    local docker_gone=0
    hijack_docker_absent && docker_gone=1
    : > "${out}" || return 1
    while IFS= read -r line || [ -n "${line}" ]; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        drop=0
        while IFS=$'\t' read -r dback dline; do
            [ "${dback}" = "${backend}" ] || continue
            if [ "${trimmed}" = "${dline}" ]; then drop=1; break; fi
        done <<EOF_HF
${HIJACK_DELETED_LINES:-}
EOF_HF
        if [ "${drop}" -eq 0 ] && [ "${docker_gone}" -eq 1 ] \
            && [ "${backend}" != "nft" ]; then
            case "${trimmed}" in
                ':DOCKER '*|':DOCKER-'*' '*|'-A DOCKER '*|'-A DOCKER-'*' '*)
                    drop=1 ;;
                *' -j DOCKER '*|*' -j DOCKER-'*|*' -j DOCKER')
                    drop=1 ;;
                *' -i br-'[0-9a-f]*|*' ! -i br-'[0-9a-f]*|\
                *' -o br-'[0-9a-f]*|*' -i docker0 '*|*' -o docker0 '*)
                    drop=1 ;;
                *' -s 172.1'[6-9].*'-j MASQUERADE'*|\
                *' -s 172.2'[0-9].*'-j MASQUERADE'*|\
                *' -s 172.3'[01].*'-j MASQUERADE'*)
                    drop=1 ;;
            esac
        fi
        [ "${drop}" -eq 1 ] || printf '%s\n' "${line}" >> "${out}"
    done < "${in}"
    return 0
}

hijack_restore_deleted() {
    # 恢复 hijack_clean_inner 已删的内核规则（动态作用域读
    # deleted/deleted_docker_rules/deleted_docker_chains）：
    # 先重建链、再按原序号升序加回 Docker 规则、最后加回
    # 劫持规则。任一失败返回 1。
    local restore_fail=0 crec drec backend2 dtable didx dline cchain i
    for crec in "${deleted_docker_chains[@]}"; do
        IFS="${HIJACK_SEP}" read -r backend2 dtable cchain <<< "${crec}"
        "$(hijack_ipt_cmd "${backend2}")" -t "${dtable}" \
            -N "${cchain}" >/dev/null 2>&1 || restore_fail=1
    done
    for ((i = ${#deleted_docker_rules[@]} - 1; i >= 0; i--)); do
        drec="${deleted_docker_rules[i]}"
        IFS="${HIJACK_SEP}" read -r backend2 dtable didx dline <<< "${drec}"
        if tokenize_rule "${dline}" \
            && [ "${RULE_TOKENS[0]:-}" = "-A" ]; then
            local rchain="${RULE_TOKENS[1]:-}"
            "$(hijack_ipt_cmd "${backend2}")" -t "${dtable}" \
                -I "${rchain}" "${didx}" "${RULE_TOKENS[@]:2}" \
                >/dev/null 2>&1 || restore_fail=1
        else
            restore_fail=1
        fi
    done
    for ((i = ${#deleted[@]} - 1; i >= 0; i--)); do
        hijack_restore_record "${deleted[i]}" || restore_fail=1
    done
    [ "${restore_fail}" -eq 0 ]
}

hijack_rollback_synced_files() {
    # $1 已同步文件数。把此前已同步的持久文件从备份还原
    # （动态作用域读 persist_files/persist_backups）。
    local synced="$1" j ok=1
    for ((j = 0; j < synced; j++)); do
        cp -a "${persist_backups[j]}" "${persist_files[j]}" || ok=0
    done
    [ "${ok}" -eq 1 ]
}

hijack_clean_inner() {
    # $1 是否连活冲突一起删（1/0）。删残留（+已批准的活规则）
    # 与 Docker 残留，同步持久化文件。任一步失败：恢复已删
    # 规则并返回 1，如实报告不完整。
    local include_live="$1"
    local -a todo=() deleted=()
    local rec cls
    for rec in "${HIJACK_RECORDS[@]}"; do
        cls="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f5)"
        if [ "${cls}" = "stale" ] || [ "${include_live}" = "1" ]; then
            todo+=("${rec}")
        fi
    done
    local docker_residue=0
    if [ "${#HIJACK_DOCKER_RULES[@]}" -gt 0 ] \
        || [ "${#HIJACK_DOCKER_CHAINS[@]}" -gt 0 ]; then
        docker_residue=1
    fi
    if [ "${#todo[@]}" -eq 0 ] && [ "${docker_residue}" -eq 0 ]; then
        return 0
    fi
    # 已删规则原文清单（供持久化文件过滤）
    HIJACK_DELETED_LINES=""
    local backend payload
    for rec in "${todo[@]}"; do
        backend="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f1)"
        payload="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f7)"
        if [ "${backend}" = "nft" ]; then
            payload="${payload##*|}"
            payload="${payload% # handle *}"
        fi
        [ "${payload}" = "UNPARSEABLE" ] && continue
        HIJACK_DELETED_LINES="${HIJACK_DELETED_LINES}${backend}"$'\t'"${payload}"$'\n'
    done
    # 先准备持久化文件新内容（同目录临时文件），准备失败不
    # 动内核规则。
    local -a persist_files=() persist_tmps=() persist_backups=()
    local be file tmp backup stamp
    stamp="$(date +%Y%m%d%H%M%S)"
    for be in ipt4 ipt6 nft; do
        file="$(hijack_rules_file "${be}")"
        [ -f "${file}" ] || continue
        # 该后端无删除且无 Docker 残留则不动文件
        local relevant=0
        case "${HIJACK_DELETED_LINES}" in "${be}"$'\t'*) relevant=1 ;; esac
        case $'\n'"${HIJACK_DELETED_LINES}" in *$'\n'"${be}"$'\t'*) relevant=1 ;; esac
        [ "${docker_residue}" -eq 1 ] && [ "${be}" != "nft" ] && relevant=1
        [ "${relevant}" -eq 1 ] || continue
        tmp="$(mktemp "$(dirname "${file}")/.rules-hijack.XXXXXX")" || {
            warn "端口劫持清理中止：无法在 $(dirname "${file}") 建临时文件，未改动任何规则。"
            return 1
        }
        if ! hijack_filter_rules_content "${file}" "${tmp}" "${be}"; then
            rm -f "${tmp}"
            warn "端口劫持清理中止：处理 ${file} 失败，未改动任何规则。"
            return 1
        fi
        if cmp -s "${file}" "${tmp}"; then
            rm -f "${tmp}"; continue
        fi
        backup="${file}.bak-${stamp}"
        [ -e "${backup}" ] && backup="${backup}-$$"
        persist_files+=("${file}")
        persist_tmps+=("${tmp}")
        persist_backups+=("${backup}")
    done
    # 删劫持规则（逆序）
    local i fail=0
    for ((i = ${#todo[@]} - 1; i >= 0; i--)); do
        if hijack_delete_record "${todo[i]}"; then
            deleted+=("${todo[i]}")
        else
            fail=1; break
        fi
    done
    # 连带清 Docker 残留（规则逆序删、再删链）
    local -a deleted_docker_rules=() deleted_docker_chains=()
    if [ "${fail}" -eq 0 ] && [ "${docker_residue}" -eq 1 ]; then
        local -A already=()
        for rec in "${deleted[@]}"; do
            backend="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f1)"
            payload="$(printf '%s' "${rec}" | cut -d"${HIJACK_SEP}" -f7)"
            already["${backend}|${payload}"]=1
        done
        local drec dtable didx dline
        for ((i = ${#HIJACK_DOCKER_RULES[@]} - 1; i >= 0; i--)); do
            drec="${HIJACK_DOCKER_RULES[i]}"
            IFS="${HIJACK_SEP}" read -r backend dtable didx dline <<< "${drec}"
            [ -n "${already[${backend}|${dline}]:-}" ] && continue
            if tokenize_rule "${dline}" \
                && [ "${RULE_TOKENS[0]:-}" = "-A" ]; then
                RULE_TOKENS[0]="-D"
                if "$(hijack_ipt_cmd "${backend}")" -t "${dtable}" \
                    "${RULE_TOKENS[@]}" >/dev/null 2>&1; then
                    deleted_docker_rules+=("${drec}")
                    continue
                fi
            fi
            fail=1; break
        done
        if [ "${fail}" -eq 0 ]; then
            local crec cchain
            for crec in "${HIJACK_DOCKER_CHAINS[@]}"; do
                IFS="${HIJACK_SEP}" read -r backend dtable cchain <<< "${crec}"
                "$(hijack_ipt_cmd "${backend}")" -t "${dtable}" \
                    -F "${cchain}" >/dev/null 2>&1 || true
                if "$(hijack_ipt_cmd "${backend}")" -t "${dtable}" \
                    -X "${cchain}" >/dev/null 2>&1; then
                    deleted_docker_chains+=("${crec}")
                else
                    fail=1; break
                fi
            done
        fi
    fi
    if [ "${fail}" -ne 0 ]; then
        if hijack_restore_deleted; then
            warn "端口劫持清理失败，已恢复原规则，未做改动。请手动检查 iptables/nft 规则后重试。"
        else
            warn "端口劫持清理失败且恢复不完整，规则状态可能已变化。请立即手动检查 iptables/nft 规则。"
        fi
        for tmp in "${persist_tmps[@]}"; do rm -f "${tmp}"; done
        return 1
    fi
    # 内核删完，落盘持久化文件（先备份原文件）。文件同步
    # 失败则恢复内核规则：否则运行态已删、磁盘仍留旧规则，
    # 重启复活且不在 repair 事务回滚范围内。
    local synced=0
    for ((i = 0; i < ${#persist_files[@]}; i++)); do
        chmod --reference="${persist_files[i]}" \
            "${persist_tmps[i]}" 2>/dev/null || true
        if ! cp -a "${persist_files[i]}" "${persist_backups[i]}" \
            || ! mv "${persist_tmps[i]}" "${persist_files[i]}"; then
            rm -f "${persist_tmps[i]}"
            # 此前已同步的持久文件一并从备份还原，与恢复的
            # 内核规则一致，不留运行态/重启后状态不同的窗口。
            local files_ok=1
            hijack_rollback_synced_files "${synced}" || files_ok=0
            if hijack_restore_deleted && [ "${files_ok}" -eq 1 ]; then
                warn "同步 ${persist_files[i]} 失败，已恢复内核原规则与此前已同步的持久文件，未做改动。请手动处理该文件后重试。"
            else
                warn "同步 ${persist_files[i]} 失败且恢复不完整（内核规则或已同步持久文件），规则状态可能已变化（备份: ${persist_backups[i]}）。请立即手动检查 iptables/nft 规则与持久文件。"
            fi
            return 1
        fi
        synced=$((synced + 1))
        log "已同步清理 ${persist_files[i]}（原文件备份: ${persist_backups[i]}）"
    done
    if [ "${#deleted[@]}" -gt 0 ]; then
        log "已清理 ${#deleted[@]} 条端口劫持规则。"
    fi
    if [ "${docker_residue}" -eq 1 ]; then
        log "已连带清理 Docker 残留 iptables 规则与链（Docker 已不存在）。"
    fi
    # 复查：应删的劫持规则确实消失
    hijack_scan
    local remain_stale remain_live
    remain_stale="$(hijack_count stale)"
    remain_live="$(hijack_count live)"
    if [ "${remain_stale}" -ne 0 ] \
        || { [ "${include_live}" = "1" ] && [ "${remain_live}" -ne 0 ]; }; then
        warn "端口劫持清理后复查仍有规则残留（残留 ${remain_stale} 条、活冲突 ${remain_live} 条），请手动检查。"
        return 1
    fi
    return 0
}

hijack_clean() {
    # $1 是否连活冲突一起删。带运行中提示。
    with_progress_tty "清理端口劫持规则" hijack_clean_inner "$1"
}

hijack_gate_install() {
    # 安装确认汇总阶段：扫描并处理询问（不删，确认安装后才
    # 删）。残留只告知；活冲突询问接管/中止，--yes 视为接管。
    # 返回 1 表示中止安装。
    hijack_scan
    local sig="${HIJACK_RECORDS[*]:-}|${#HIJACK_DOCKER_RULES[@]}"
    if [ "${sig}" = "${HIJACK_GATE_SIG}" ]; then
        return 0
    fi
    if [ "${HIJACK_SCAN_STATUS}" = "unreadable" ]; then
        warn "部分防火墙规则无法读取（${HIJACK_UNREADABLE# }），端口劫持检查可能不完整；若装完节点不通，请手动检查 DNAT/REDIRECT 规则。"
    fi
    local stale live
    stale="$(hijack_count stale)"; live="$(hijack_count live)"
    if [ "${stale}" -gt 0 ]; then
        log "发现 ${stale} 条残留端口劫持规则（指向已不存在的服务），确认安装后自动清理："
        hijack_print_records stale
        printf '\n'
    fi
    if [ "${live}" -gt 0 ]; then
        log "发现 ${live} 条端口转发规则指向可能还活着的服务，与脚本端口冲突："
        hijack_print_records live
        printf '\n'
        if confirm "清掉以上规则、由脚本接管端口？（清掉后不恢复，指向的服务将失去该端口）"; then
            HIJACK_LIVE_APPROVED=1
            HIJACK_GATE_SIG="${sig}"
            return 0
        fi
        return 1
    fi
    HIJACK_GATE_SIG="${sig}"
    return 0
}

hijack_clean_for_install() {
    # 确认安装后、查端口占用前实际清理。失败 die（规则已由
    # 清理器恢复，不带病安装）。
    hijack_scan
    if [ "${HIJACK_SCAN_STATUS}" = "unreadable" ]; then
        warn "部分防火墙规则无法读取（${HIJACK_UNREADABLE# }），只清理已读到的劫持规则；若装完节点不通，请手动检查 DNAT/REDIRECT 规则。"
    fi
    local live include_live=0
    live="$(hijack_count live)"
    if [ "${live}" -gt 0 ]; then
        if [ "${HIJACK_LIVE_APPROVED}" -eq 1 ] || [ "${ASSUME_YES}" -eq 1 ]; then
            include_live=1
        else
            # 汇总后新出现的活冲突（或未走汇总的路径）再问一次
            log "发现 ${live} 条端口转发规则指向可能还活着的服务，与脚本端口冲突："
            hijack_print_records live
            printf '\n'
            confirm "清掉以上规则、由脚本接管端口？（清掉后不恢复，指向的服务将失去该端口）" \
                || die "已取消安装，未改动转发规则。"
            include_live=1
        fi
    fi
    hijack_clean "${include_live}" \
        || die "端口劫持清理失败（见上），已中止安装。"
}

hijack_clean_for_repair() {
    # repair：残留自动清；活冲突单独确认，拒绝则保留并继续
    # 其余修复。清理失败返回 1（调用方中止 repair）。
    hijack_scan
    if [ "${HIJACK_SCAN_STATUS}" = "unreadable" ]; then
        warn "部分防火墙规则无法读取（${HIJACK_UNREADABLE# }），只清理已读到的劫持规则；其余修复继续。"
    fi
    local stale live include_live=0
    stale="$(hijack_count stale)"; live="$(hijack_count live)"
    if [ "${stale}" -eq 0 ] && [ "${live}" -eq 0 ] \
        && [ "${#HIJACK_DOCKER_RULES[@]}" -eq 0 ] \
        && [ "${#HIJACK_DOCKER_CHAINS[@]}" -eq 0 ]; then
        return 0
    fi
    if [ "${stale}" -gt 0 ]; then
        log "发现 ${stale} 条残留端口劫持规则，自动清理："
        hijack_print_records stale
        printf '\n'
    fi
    if [ "${live}" -gt 0 ]; then
        log "发现 ${live} 条端口转发规则指向可能还活着的服务，与脚本端口冲突："
        hijack_print_records live
        printf '\n'
        if confirm "清掉以上规则、由脚本接管端口？（清掉后不恢复，指向的服务将失去该端口）"; then
            include_live=1
        else
            warn "已保留活冲突转发规则，相关节点端口可能仍不通；其余修复继续。"
        fi
    fi
    hijack_clean "${include_live}"
}

doctor_hijack() {
    hijack_scan
    if [ "${HIJACK_SCAN_STATUS}" = "notools" ]; then
        doctor_report pass "端口劫持" "无 iptables/nft，无劫持规则"
        return 0
    fi
    local stale live detail=""
    stale="$(hijack_count stale)"; live="$(hijack_count live)"
    if [ "${stale}" -eq 0 ] && [ "${live}" -eq 0 ]; then
        if [ "${HIJACK_SCAN_STATUS}" = "unreadable" ]; then
            doctor_report warn "端口劫持" \
                "部分防火墙规则无法读取（${HIJACK_UNREADABLE# }），未能完整核实 DNAT/REDIRECT 劫持"
            return 0
        fi
        if [ "${#HIJACK_DOCKER_RULES[@]}" -gt 0 ]; then
            doctor_report pass "端口劫持" \
                "脚本端口无劫持（另有 Docker 残留规则 ${#HIJACK_DOCKER_RULES[@]} 条不影响节点，repair 可连带清理）"
        else
            doctor_report pass "端口劫持" "脚本端口无 DNAT/REDIRECT 劫持"
        fi
        return 0
    fi
    local rec backend pos hit target cls reason
    for rec in "${HIJACK_RECORDS[@]}"; do
        IFS="${HIJACK_SEP}" read -r backend pos hit target cls reason _rest \
            <<< "${rec}"
        detail="${detail}${hit}→${target}（${backend} ${pos}，${reason}）；"
    done
    doctor_report fail "端口劫持" \
        "${detail}流量被转发走、节点不通，运行 singbox repair 清理（残留自动清，活冲突会询问）"
}

is_internal_port() {
    case "$(normalize_port "$1")" in
        "${INTERNAL_REALITY_PORT}"|"${INTERNAL_HTTPS_PORT}"|\
        "${INTERNAL_HTTP_PORT}"|"${INTERNAL_CDN_WS_PORT}"|\
        "${INTERNAL_TUNNEL_WS_PORT}") return 0 ;;
        *) return 1 ;;
    esac
}

main_port_in_use() {
    # 主端口是否被当前功能实际使用：reality 直听主端口或经
    # nginx 分流（cdn/camo 时）、Hy2 UDP。纯 SS2022 / 纯
    # Tunnel / 纯 AnyTLS（无 camo 存量）不用主端口时，
    # SS2022 可用 443，不被默认主端口误拒。
    feature_enabled reality || needs_nginx || feature_enabled hy2
}

port_model_error() {
    # 统一端口模型校验（安装/enable/set-*-port 共用，副作用前调用）：
    # 格式、内部端口保留、对外端口互斥。合法返回 0；非法打印
    # 原因并返回 1（交互调用方可重输，非交互 die）。
    # CDN 回源与主端口相同允许（共用 nginx 监听）。
    normalize_cfg_ports
    local entry port what proto seen=""
    local entries=()
    if main_port_in_use; then
        entries+=("${CFG_PORT}:主端口:tcp")
        feature_enabled hy2 && entries+=("${CFG_PORT}:Hysteria2端口:udp")
    fi
    feature_enabled anytls && entries+=("${CFG_ANYTLS_PORT}:AnyTLS端口:tcp")
    feature_enabled cdn && [ -n "${CFG_CDN_ORIGIN_PORT}" ] \
        && entries+=("${CFG_CDN_ORIGIN_PORT}:CDN回源端口:tcp")
    feature_enabled ss2022 && [ -n "${CFG_SS_PORT}" ] \
        && entries+=("${CFG_SS_PORT}:SS2022端口:tcp" "${CFG_SS_PORT}:SS2022端口:udp")
    feature_enabled camo && entries+=("${HTTP_PORT}:HTTP跳转端口:tcp")
    for entry in "${entries[@]}"; do
        port="${entry%%:*}"; what="${entry#*:}"; what="${what%:*}"
        proto="${entry##*:}"
        if ! validate_port "${port}"; then
            printf '%s不合法: %s（应为 1-65535）。' "${what}" "${port:-空}"
            return 1
        fi
        if is_internal_port "${port}"; then
            printf '%s %s 与脚本内部端口（%s/%s/%s/%s/%s）冲突，请换一个端口。' \
                "${what}" "${port}" "${INTERNAL_REALITY_PORT}" \
                "${INTERNAL_HTTPS_PORT}" "${INTERNAL_HTTP_PORT}" \
                "${INTERNAL_CDN_WS_PORT}" "${INTERNAL_TUNNEL_WS_PORT}"
            return 1
        fi
        # CDN 回源与主端口共用 nginx 监听，不算冲突。
        if [ "${what}" = "CDN回源端口" ] && main_port_in_use \
            && [ "${port}" = "${CFG_PORT}" ]; then
            continue
        fi
        # 同一用途 tcp+udp 同号（SS2022）合法；不同用途同号同协议冲突
        # （含 SS2022 撞主端口 TCP、SS2022 撞 Hy2 UDP）。
        local prior
        for prior in ${seen}; do
            if [ "${prior%%:*}" = "${port}/${proto}" ] \
                && [ "${prior#*:}" != "${what}" ]; then
                printf '端口冲突: %s %s/%s 与 %s 相同，请换一个端口。' \
                    "${what}" "${port}" "${proto}" "${prior#*:}"
                return 1
            fi
        done
        seen="${seen} ${port}/${proto}:${what}"
    done
    return 0
}

validate_port_conflicts() {
    local err
    err="$(port_model_error)" || die "${err}"
}

pick_free_port() {
    local lo="$1" hi="$2" proto="${3:-tcp}" tries=0 candidate span
    if ! command -v ss >/dev/null 2>&1; then
        warn_ss_missing
        return 2
    fi
    span=$((hi - lo + 1))
    while [ "${tries}" -lt 80 ]; do
        candidate="$(random_range "${lo}" "${hi}")"
        case "${candidate}" in
            "${INTERNAL_REALITY_PORT}"|"${INTERNAL_HTTPS_PORT}"|\
            "${INTERNAL_HTTP_PORT}"|"${INTERNAL_CDN_WS_PORT}"|\
        "${INTERNAL_TUNNEL_WS_PORT}"|"${HTTP_PORT}"|\
            "${CFG_PORT:-}"|"${CFG_ANYTLS_PORT:-}"|"${CFG_CDN_ORIGIN_PORT:-}"|"${CFG_SS_PORT:-}")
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
    pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" both
}

pick_free_anytls_port() {
    # AnyTLS 只用 TCP：随机高位端口查 TCP 占用，并避开脚本
    # 已知的主端口/CDN 回源/SS2022/内部端口（pick_free_port 内置）。
    pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" tcp
}

resolve_anytls_port_spec() {
    # $1: 空/random=随机高位；数字=自定端口（含 8443）。
    # 合法输出端口；非法打印原因到 stderr 并返回 1。
    local spec lower
    spec="${1:-}"
    lower="$(printf '%s' "${spec}" | tr 'A-Z' 'a-z')"
    case "${lower}" in
        ''|random)
            pick_free_anytls_port \
                || { printf 'AnyTLS 随机端口多次冲突，请手动指定一个未占用端口。\n' >&2; return 1; } ;;
        *)
            if ! validate_port "${spec}"; then
                printf 'AnyTLS 端口不合法: %s（应为 1-65535，或 random 随机高位）。\n' "${spec}" >&2
                return 1
            fi
            spec="$(normalize_port "${spec}")"
            if is_internal_port "${spec}"; then
                printf 'AnyTLS 端口 %s 与脚本内部端口冲突，请换一个端口。\n' "${spec}" >&2
                return 1
            fi
            printf '%s' "${spec}" ;;
    esac
}

resolve_cdn_origin_port() {
    # 合法输出端口；非法打印原因到 stderr 并返回 1（交互重输、
    # 非交互由调用方 die / set -e 退出）。
    local spec
    spec="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "${spec}" in
        ''|random)
            pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" tcp \
                || { printf 'CDN 回源随机端口多次冲突，请手动指定一个未占用端口。\n' >&2; return 1; } ;;
        *)
            if ! validate_port "${spec}"; then
                printf 'CDN 回源端口不合法: %s（应为 1-65535 的任意未占用端口，靠 Origin Rule 回源）。\n' "${1}" >&2
                return 1
            fi
            spec="$(normalize_port "${spec}")"
            if is_internal_port "${spec}"; then
                printf 'CDN 回源端口 %s 与脚本内部端口冲突，请换一个端口。\n' "${spec}" >&2
                return 1
            fi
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
    # JSON 字符串转义：反斜杠/引号 + 全部 C0 控制字符（\u00XX，
    # \b \f \n \r \t 用短形式），裸控制字符会让 sing-box 配置
    # JSON 解析失败。逐字节处理（LC_ALL=C），UTF-8 多字节原样保留。
    local s="$1" out="" c i ord
    local LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "${c}" in
            '\') out+='\\' ;;
            '"') out+='\"' ;;
            $'\b') out+='\b' ;;
            $'\f') out+='\f' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            *)
                printf -v ord '%d' "'${c}"
                if [ "${ord}" -lt 32 ]; then
                    printf -v c '\\u%04x' "${ord}"
                fi
                out+="${c}" ;;
        esac
    done
    printf '%s' "${out}"
}

yaml_dq_escape() {
    # YAML 双引号标量转义：不能直接复用 json_escape——JSON
    # 允许裸 DEL(0x7F)、C1 控制符(U+0080-009F，含 NEL
    # U+0085 行分隔)、U+2028/2029、U+FFFE/U+FFFF，YAML
    # 规范把这些列为非打印字符，裸写会被解析器拒绝或当
    # 换行截断。逐字节扫描 UTF-8 序列：上述字符转 \uXXXX，
    # 非法 UTF-8 字节转 \u00XX 并警告（不静默替换丢失）。
    local s="$1" out="" c i ord n1 n2 n3 need j ok
    local LC_ALL=C
    if ! utf8_valid "${s}"; then
        printf '警告: 待写入 YAML 的值含非法 UTF-8 字节，已逐字节转义替换（原值可能已损坏，请检查状态/凭据）。\n' >&2
    fi
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "${c}" in
            '\') out+='\\'; continue ;;
            '"') out+='\"'; continue ;;
            $'\b') out+='\b'; continue ;;
            $'\f') out+='\f'; continue ;;
            $'\n') out+='\n'; continue ;;
            $'\r') out+='\r'; continue ;;
            $'\t') out+='\t'; continue ;;
        esac
        printf -v ord '%d' "'${c}"
        if [ "${ord}" -lt 32 ] || [ "${ord}" -eq 127 ]; then
            printf -v c '\\u%04x' "${ord}"; out+="${c}"; continue
        fi
        if [ "${ord}" -lt 128 ]; then out+="${c}"; continue; fi
        n1=0; n2=0; n3=0
        [ $((i + 1)) -lt ${#s} ] && printf -v n1 '%d' "'${s:i+1:1}"
        [ $((i + 2)) -lt ${#s} ] && printf -v n2 '%d' "'${s:i+2:1}"
        if [ "${ord}" -eq 194 ] && [ "${n1}" -ge 128 ] \
            && [ "${n1}" -le 159 ]; then
            printf -v c '\\u%04x' "${n1}"; out+="${c}"
            i=$((i + 1)); continue
        fi
        if [ "${ord}" -eq 226 ] && [ "${n1}" -eq 128 ] \
            && { [ "${n2}" -eq 168 ] || [ "${n2}" -eq 169 ]; }; then
            printf -v c '\\u202%x' $((n2 - 160)); out+="${c}"
            i=$((i + 2)); continue
        fi
        if [ "${ord}" -eq 239 ] && [ "${n1}" -eq 191 ] \
            && { [ "${n2}" -eq 190 ] || [ "${n2}" -eq 191 ]; }; then
            printf -v c '\\ufff%x' $((n2 - 176)); out+="${c}"
            i=$((i + 2)); continue
        fi
        # 其余多字节：校验续字节完整才原样保留，非法字节转义
        if [ "${ord}" -ge 194 ] && [ "${ord}" -le 223 ]; then need=1
        elif [ "${ord}" -ge 224 ] && [ "${ord}" -le 239 ]; then need=2
        elif [ "${ord}" -ge 240 ] && [ "${ord}" -le 244 ]; then need=3
        else need=0; fi
        ok=1
        if [ "${need}" -eq 0 ]; then ok=0; fi
        for ((j = 1; j <= need; j++)); do
            if [ $((i + j)) -ge ${#s} ]; then ok=0; break; fi
            printf -v n3 '%d' "'${s:i+j:1}"
            if [ "${n3}" -lt 128 ] || [ "${n3}" -gt 191 ]; then
                ok=0; break
            fi
        done
        if [ "${ok}" -eq 1 ]; then
            out+="${s:i:need+1}"; i=$((i + need))
        else
            printf -v c '\\u%04x' "${ord}"; out+="${c}"
        fi
    done
    printf '%s' "${out}"
}

yaml_scalar() {
    # YAML 标量：安全 plain 形式（域名/UUID/IP 等正常值）
    # 原样输出保持既有格式；含特殊字符、或会被解析成
    # bool/null/数字的值（状态被手改时）改双引号转义，
    # 不让一个字段注入/损坏整个 YAML。
    local lower
    lower="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    case "${lower}" in
        ''|true|false|null|yes|no|on|off|'~'|'.inf'|'-inf'|'+inf'|'-.inf'|'+.inf'|'.nan')
            printf '"%s"' "$(yaml_dq_escape "$1")"; return 0 ;;
    esac
    # 科学计数形态（如 short-id 恰为 123456789012e456）会被
    # YAML 解析成浮点甚至 +Inf，必须加引号保字符串。
    if printf '%s' "$1" | grep -Eq '^[+-]?[0-9]+(\.[0-9]*)?([eE][+-]?[0-9]+)?$'; then
        printf '"%s"' "$(yaml_dq_escape "$1")"; return 0
    fi
    case "$1" in
        *:)
            # 以冒号结尾（如 IPv6 2001:db8::）plain 输出会被
            # YAML 解析器判成 mapping key，必须加引号。
            printf '"%s"' "$(yaml_dq_escape "$1")" ;;
        *[!A-Za-z0-9._:-]*)
            printf '"%s"' "$(yaml_dq_escape "$1")" ;;
        *[!0-9]*)
            printf '%s' "$1" ;;
        *)
            printf '"%s"' "$(yaml_dq_escape "$1")" ;;
    esac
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

b64_decode_strict() {
    # 状态文件 b64 字段严格解码：空值合法；非空须为规范
    # base64（字符集、长度为 4 的倍数、填充只在末尾至多
    # 两个、重编码与原文逐字一致）。损坏返回 1 且不输出，
    # 调用方报错并拒绝写回，绝不静默降级成空值后覆盖
    # 原状态（凭据丢失）。宽容的 b64_decode 只用于内部
    # jq @base64 传参等可信来源。
    local v="$1" decoded
    [ -n "${v}" ] || return 0
    case "${v}" in *[!A-Za-z0-9+/=]*) return 1 ;; esac
    [ $(( ${#v} % 4 )) -eq 0 ] || return 1
    case "${v}" in
        *===*) return 1 ;;
        *==) case "${v%==}" in *=*) return 1 ;; esac ;;
        *=) case "${v%=}" in *=*) return 1 ;; esac ;;
    esac
    decoded="$(printf '%s' "${v}" | openssl base64 -d -A 2>/dev/null)" \
        || return 1
    [ "$(b64_encode "${decoded}")" = "${v}" ] || return 1
    printf '%s' "${decoded}"
}

validate_outbound_name() {
    # 保留名大小写不敏感：Direct/REJECT 等与内置 tag 只差
    # 大小写，节点名/路由里极易混淆，按保留名拒绝。
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        direct|proxy|warp|reject) return 1 ;;
        ''|*[!A-Za-z0-9_-]*|-*|_*) return 1 ;;
    esac
    [ "${#1}" -le 32 ]
}

outbound_names() {
    [ -d "${OUTBOUNDS_DIR}" ] || return 0
    ( set +f
      for f in "${OUTBOUNDS_DIR}"/*.json; do
          [ -e "${f}" ] || continue
          basename "${f}" .json
      done ) | sort
}

all_outbound_names() {
    printf 'direct\n'
    outbound_names
}

validate_disk_outbounds() {
    # 生成路径不信任磁盘状态：出站目录里手放/残留的
    # direct.json/reject.json（与内置 tag 重复）、含空格等
    # 非法名文件（分词遍历会静默丢弃）、损坏 JSON、tag 与
    # 文件名不一致、绑定了却缺出站文件/凭据损坏，都明确
    # 报错返回 1，调用方停生成配置，不静默产出重复 tag
    # 或丢节点。全部合法返回 0。$1=warn-ghost 时绑定缺
    # 文件/凭据损坏只警告不拦生成：这类状态节点本已缺失，
    # 硬拦会让 remove/set-binding 等修复路径也走不通；
    # 已绑定（会进配置）的重复 tag/非法名/损坏仍硬拦，
    # 未绑定仅存储的异常文件警告后跳过不静默丢弃。
    local rc=0 f base name tag warn_ghost="${1:-}"
    local files=()
    if [ -d "${OUTBOUNDS_DIR}" ]; then
        local _had_f=0
        case "$-" in *f*) _had_f=1 ;; esac
        set +f
        files=("${OUTBOUNDS_DIR}"/*.json)
        [ "${_had_f}" -eq 1 ] && set -f
        for f in "${files[@]}"; do
            [ -e "${f}" ] || continue
            base="$(basename "${f}")"; name="${base%.json}"
            local _bound=0 _problem=""
            [ -n "$(outbound_bindings "${name}" 2>/dev/null)" ] \
                && _bound=1
            if ! validate_outbound_name "${name}"; then
                _problem="出站文件 ${f} 名字不合法（不能是 direct/proxy/warp/reject，含大小写变体；只能字母/数字/连字符/下划线）"
            elif ! jq -e 'type == "object"' "${f}" >/dev/null 2>&1; then
                _problem="出站文件 ${f} 损坏（不是合法 JSON 对象）"
            else
                tag="$(jq -r '.tag // ""' "${f}" 2>/dev/null)"
                if [ "${tag}" != "${name}" ]; then
                    _problem="出站文件 ${f} 的 tag（${tag:-空}）与文件名不一致，可能与内置/其它出站 tag 重复"
                elif [ -z "$(jq -r '.type // ""' "${f}" 2>/dev/null)" ]; then
                    _problem="出站文件 ${f} 缺少 type 字段"
                fi
            fi
            [ -n "${_problem}" ] || continue
            if [ "${warn_ghost}" = "warn-ghost" ] \
                && [ "${_bound}" -eq 0 ]; then
                # 未绑定仅存储的异常文件不进配置：明示警告
                # 不静默丢弃，但不拦生成/管理路径。
                printf '警告: %s。该出站未绑定，本次不生成其节点；请删除或修复该文件。\n' \
                    "${_problem}" >&2
            else
                printf '错误: %s，已停止生成配置。请修复或删除该文件后重试。\n' \
                    "${_problem}" >&2
                rc=1
            fi
        done
    fi
    # 凭据侧：绑定了协议却缺出站文件（节点会静默消失）、
    # 或对应凭据文件损坏，都明确报错。零绑定孤儿凭据不拦
    # 生成（add 同名时查孤儿丢弃，见 cmd_add_outbound）。
    if [ -d "${CREDENTIALS_DIR}" ]; then
        local _had_f2=0 cfiles=()
        case "$-" in *f*) _had_f2=1 ;; esac
        set +f
        cfiles=("${CREDENTIALS_DIR}"/*.json)
        [ "${_had_f2}" -eq 1 ] && set -f
        for f in "${cfiles[@]}"; do
            [ -e "${f}" ] || continue
            base="$(basename "${f}")"; name="${base%.json}"
            [ "${name}" = "direct" ] && continue
            validate_outbound_name "${name}" || continue
            if [ -n "$(outbound_bindings "${name}")" ] \
                && [ ! -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
                if [ "${warn_ghost}" = "warn-ghost" ]; then
                    printf '警告: 出站 %s 绑定了协议但缺少出站文件 %s/%s.json，该节点本次不生成。请恢复该文件、解绑（singbox set-binding %s none）或删除凭据文件 %s。\n' \
                        "${name}" "${OUTBOUNDS_DIR}" "${name}" \
                        "${name}" "${f}" >&2
                else
                    printf '错误: 出站 %s 绑定了协议但缺少出站文件 %s/%s.json，节点会消失。请恢复该文件、解绑（singbox set-binding %s none）或删除凭据文件 %s 后重试。\n' \
                        "${name}" "${OUTBOUNDS_DIR}" "${name}" \
                        "${name}" "${f}" >&2
                    rc=1
                fi
                continue
            fi
            if [ -f "${OUTBOUNDS_DIR}/${name}.json" ] \
                && ! jq -e 'type == "object"' "${f}" >/dev/null 2>&1; then
                if [ "${warn_ghost}" = "warn-ghost" ]; then
                    printf '警告: 出站 %s 凭据文件 %s 损坏（不是合法 JSON 对象），该出站节点本次不生成。请修复或删除该文件。\n' \
                        "${name}" "${f}" >&2
                else
                    printf '错误: 出站 %s 凭据文件 %s 损坏（不是合法 JSON 对象）。请修复或删除该文件后重试。\n' \
                        "${name}" "${f}" >&2
                    rc=1
                fi
                continue
            fi
        done
    fi
    return "${rc}"
}

cred_field() {
    jq -r --arg f "$2" '.[$f] // ""' "${CREDENTIALS_DIR}/$1.json" 2>/dev/null
}

normalize_bindings() {
    # 用户新指定的绑定列表规范化：只接受已启用协议（绑未启用/
    # 已删除协议拒绝）；空/none 返回空（显式清空）；all = 全部
    # 已启用。删除协议即真删（配置/凭据/绑定/节点全清），
    # 不存在禁用保留、重新添加是全新凭据。
    local input="$1" f out="" cleaned
    cleaned="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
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
            *) die "绑定协议不合法: ${f}（可选 reality/anytls/hy2/cdn/tunnel/ss2022）。" ;;
        esac
        feature_enabled "${f}" \
            || die "协议 ${f} 当前未启用，不能绑定。已启用: ${CFG_FEATURES}（先在修改菜单增删协议里添加该协议）"
    done
    unset IFS
    for f in ${PROTOCOL_FEATURES}; do
        case ",${cleaned}," in
            *",${f},"*) out="${out:+${out},}${f}" ;;
        esac
    done
    [ -n "${out}" ] || die "绑定协议不合法: ${input}（可选 reality/anytls/hy2/cdn/tunnel/ss2022、all，或 none 不绑定）。"
    printf '%s' "${out}"
}

outbound_bindings_stored() {
    # 存储的绑定（旧版本禁用保留的残留绑定可能含已删除协议，
    # 有效绑定会过滤掉，删除/调整时清掉）。
    # direct 存储 all；旧状态 all 展开为全部协议；none/无字段为空。
    local raw=""
    if [ "$1" = "direct" ]; then
        raw="all"
    elif [ -f "${CREDENTIALS_DIR}/$1.json" ]; then
        raw="$(cred_field "$1" bindings)"
    fi
    case "${raw}" in
        ''|none) printf '' ;;
        all) printf '%s' "$(printf '%s' "${PROTOCOL_FEATURES}" | tr ' ' ',')" ;;
        *)
            local f out=""
            for f in ${PROTOCOL_FEATURES}; do
                case ",${raw}," in
                    *",${f},"*) out="${out:+${out},}${f}" ;;
                esac
            done
            printf '%s' "${out}"
            ;;
    esac
}

outbound_bindings() {
    # 有效绑定 = 存储绑定 ∩ 已启用协议（节点池/配置/路由用）。
    # direct 始终绑全部已启用协议，不参与绑定调整。
    local stored f out=""
    stored="$(outbound_bindings_stored "$1")"
    for f in ${PROTOCOL_FEATURES}; do
        case ",${stored}," in
            *",${f},"*) feature_enabled "${f}" && out="${out:+${out},}${f}" ;;
        esac
    done
    printf '%s' "${out}"
}

outbound_bound_to() {
    # 有效绑定判断（协议已启用且已绑定才算，节点池用）。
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
    # $1 出站名。有效绑定；direct 始终绑全部已启用协议，
    # 不显示已删除协议残留（all 展开不算残留）。
    local eff stored f disabled=""
    if [ "$1" = "direct" ]; then
        outbound_bindings direct
        return 0
    fi
    eff="$(outbound_bindings "$1")"
    stored="$(outbound_bindings_stored "$1")"
    for f in ${PROTOCOL_FEATURES}; do
        case ",${stored}," in
            *",${f},"*)
                feature_enabled "${f}" || disabled="${disabled:+${disabled},}${f}"
                ;;
        esac
    done
    if [ -n "${eff}" ] && [ -n "${disabled}" ]; then
        printf '%s（已删除协议残留绑定: %s）' "${eff}" "${disabled}"
    elif [ -n "${eff}" ]; then
        printf '%s' "${eff}"
    elif [ -n "${disabled}" ]; then
        printf '%s（协议已删除，绑定已失效）' "${disabled}"
    else
        printf '未绑定（仅存储）'
    fi
}

prune_stale_bindings() {
    # 清理存储绑定里已删除协议残留（含 all 展开）：只保留
    # 已启用协议；direct 保持 all。协议真删除与每次变更收尾
    # 调用，存量残留一并清掉不再显示。
    [ -d "${CREDENTIALS_DIR}" ] || return 0
    local enabled="" f file name rc=0
    for f in ${PROTOCOL_FEATURES}; do
        feature_enabled "${f}" && enabled="${enabled:+${enabled},}${f}"
    done
    local files
    files="$(set +f; printf '%s\n' "${CREDENTIALS_DIR}"/*.json)"
    for file in ${files}; do
        [ -e "${file}" ] || continue
        name="$(basename "${file}" .json)"
        [ "${name}" = "direct" ] && continue
        # 写失败删 tmp、不发布截断文件，逐文件收集错误
        jq --arg enabled "${enabled}" '
            .bindings = (
              if (.bindings // "") == "all" then
                (if $enabled == "" then "none" else $enabled end)
              else
                ((.bindings // "") | split(",")
                 | map(. as $x | select($x != "" and $x != "none"
                              and (($enabled | split(",")) | index($x))))) as $b
                | if ($b | length) == 0 then "none" else ($b | join(",")) end
              end)' "${file}" > "${file}.tmp" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
        chmod 600 "${file}.tmp" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
        mv "${file}.tmp" "${file}" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
    done
    return "${rc}"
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
    mkdir -p "${CREDENTIALS_DIR}" || return 1
    chmod 700 "${CREDENTIALS_DIR}" || return 1
    local file="${CREDENTIALS_DIR}/${name}.json"
    local uuid="" anytls_pw="" reality_anytls_pw="" hy2_pw="" cdn_uuid="" tunnel_uuid="" ss_psk="" old_bindings=""
    if [ -f "${file}" ]; then
        uuid="$(cred_field "${name}" uuid)"
        anytls_pw="$(cred_field "${name}" anytls_password)"
        reality_anytls_pw="$(cred_field "${name}" reality_anytls_password)"
        hy2_pw="$(cred_field "${name}" hy2_password)"
        cdn_uuid="$(cred_field "${name}" cdn_uuid)"
        tunnel_uuid="$(cred_field "${name}" tunnel_uuid)"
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
        effective="$(printf '%s' "${PROTOCOL_FEATURES}" | tr ' ' ',')"
    elif [ "${effective}" = "none" ]; then
        effective=""
    fi
    # 只为已启用协议生成凭据：删除协议即清凭据，之后任何
    # gen_credentials 都不得把已删除协议的凭据重新生成出来；
    # 重新添加协议时才生成全新凭据。
    local _eff="" _f
    for _f in ${PROTOCOL_FEATURES}; do
        case ",${effective}," in
            *",${_f},"*) feature_enabled "${_f}" && _eff="${_eff:+${_eff},}${_f}" ;;
        esac
    done
    effective="${_eff}"
    case ",${effective}," in *",reality,"*) [ -n "${uuid}" ] || uuid="$(gen_uuid)" ;; esac
    # Reality 内层 AnyTLS 用独立密码（与独立 AnyTLS 的
    # anytls_password 分开生成/清理，删其一不影响另一条）。
    if reality_inner_anytls; then
        case ",${effective}," in
            *",reality,"*) [ -n "${reality_anytls_pw}" ] || reality_anytls_pw="$(gen_password)" ;;
        esac
    fi
    case ",${effective}," in *",anytls,"*) [ -n "${anytls_pw}" ] || anytls_pw="$(gen_password)" ;; esac
    case ",${effective}," in *",hy2,"*) [ -n "${hy2_pw}" ] || hy2_pw="$(gen_password)" ;; esac
    case ",${effective}," in *",cdn,"*) [ -n "${cdn_uuid}" ] || cdn_uuid="$(gen_uuid)" ;; esac
    case ",${effective}," in *",tunnel,"*) [ -n "${tunnel_uuid}" ] || tunnel_uuid="$(gen_uuid)" ;; esac
    case ",${effective}," in *",ss2022,"*) [ -n "${ss_psk}" ] || ss_psk="$(openssl rand -base64 16 | tr -d '\n')" ;; esac
    # 凭据经环境变量 $ENV 传给 jq，不出现在进程命令行（argv）。
    # 生产者/chmod/mv 任一失败删 tmp 返回 1，绝不把截断的
    # tmp 发布成凭据文件（旧凭据原样保留）。
    SB_CRED_UUID="${uuid}" SB_CRED_ANYTLS="${anytls_pw}" \
    SB_CRED_REALITY_ANYTLS="${reality_anytls_pw}" \
    SB_CRED_HY2="${hy2_pw}" SB_CRED_CDN="${cdn_uuid}" SB_CRED_TUNNEL="${tunnel_uuid}" \
    SB_CRED_SS="${ss_psk}" SB_CRED_BINDINGS="${bindings}" \
    jq -n '{uuid: $ENV.SB_CRED_UUID, anytls_password: $ENV.SB_CRED_ANYTLS,
          reality_anytls_password: $ENV.SB_CRED_REALITY_ANYTLS,
          hy2_password: $ENV.SB_CRED_HY2, cdn_uuid: $ENV.SB_CRED_CDN, tunnel_uuid: $ENV.SB_CRED_TUNNEL,
          ss_user_psk: $ENV.SB_CRED_SS, bindings: $ENV.SB_CRED_BINDINGS}' \
        > "${file}.tmp" \
        || { rm -f "${file}.tmp"; return 1; }
    chmod 600 "${file}.tmp" \
        || { rm -f "${file}.tmp"; return 1; }
    mv "${file}.tmp" "${file}" \
        || { rm -f "${file}.tmp"; return 1; }
}


reset_credential_fields() {
    local name="$1" proto="$2" file="${CREDENTIALS_DIR}/$1.json"
    [ -f "${file}" ] || die "没有出站 ${name} 的凭据。"
    local jq_expr='.'
    case "${proto}" in
        reality) jq_expr='.uuid = "" | .reality_anytls_password = ""' ;;
        anytls) jq_expr='.anytls_password = ""' ;;
        hy2) jq_expr='.hy2_password = ""' ;;
        cdn) jq_expr='.cdn_uuid = ""' ;;
        tunnel) jq_expr='.tunnel_uuid = ""' ;;
        ss2022) jq_expr='.ss_user_psk = ""' ;;
        all) jq_expr='.uuid = "" | .anytls_password = ""
                        | .reality_anytls_password = "" | .hy2_password = ""
                        | .cdn_uuid = "" | .tunnel_uuid = "" | .ss_user_psk = ""' ;;
        *) die "未知协议: ${proto}" ;;
    esac
    jq "${jq_expr}" "${file}" > "${file}.tmp" \
        || { rm -f "${file}.tmp"; return 1; }
    chmod 600 "${file}.tmp" \
        || { rm -f "${file}.tmp"; return 1; }
    mv "${file}.tmp" "${file}" \
        || { rm -f "${file}.tmp"; return 1; }
    gen_credentials "${name}"
}

ipv6_expand_groups() {
    # 输出展开后的 8 组十进制数（空格分隔）；非法返回 1。
    # ::ffff:7f00:1、0:0:0:0:0:ffff:127.0.0.1 等展开/十六进制
    # 形式都先规范化再判段，字符串前缀匹配会被这些形式绕过。
    local addr="$1" left="" right="" part
    validate_ipv6 "${addr}" || return 1
    addr="$(printf '%s' "${addr}" | tr 'A-Z' 'a-z')"
    case "${addr}" in
        *.*)
            local v4="${addr##*:}" o1 o2 o3 o4
            IFS=. read -r o1 o2 o3 o4 <<EOF_V4
${v4}
EOF_V4
            addr="$(printf '%s:%x:%x' "${addr%:*}" \
                $((o1 * 256 + o2)) $((o3 * 256 + o4)))"
            ;;
    esac
    local groups=() left_groups=() right_groups=()
    case "${addr}" in
        *::*)
            left="${addr%%::*}"; right="${addr##*::}"
            if [ -n "${left}" ]; then
                local IFS=':'
                for part in ${left}; do left_groups+=("${part}"); done
                unset IFS
            fi
            if [ -n "${right}" ]; then
                local IFS=':'
                for part in ${right}; do right_groups+=("${part}"); done
                unset IFS
            fi
            local fill=$((8 - ${#left_groups[@]} - ${#right_groups[@]})) i
            [ "${fill}" -ge 1 ] || return 1
            groups=("${left_groups[@]:-}")
            [ "${#left_groups[@]}" -eq 0 ] && groups=()
            for ((i = 0; i < fill; i++)); do groups+=("0"); done
            groups+=("${right_groups[@]:-}")
            [ "${#right_groups[@]}" -eq 0 ] && groups=("${groups[@]:0:8}")
            ;;
        *)
            local IFS=':'
            for part in ${addr}; do groups+=("${part}"); done
            unset IFS
            ;;
    esac
    [ "${#groups[@]}" -eq 8 ] || return 1
    local out="" g
    for g in "${groups[@]}"; do
        [ -n "${g}" ] || g="0"
        out="${out:+${out} }$((16#${g}))"
    done
    printf '%s' "${out}"
}

is_private_ipv4_octets() {
    # $1..$4 十进制八位组。私网/环回/链路本地/CGNAT/保留
    # （不含 TEST-NET 文档段，示例与测试夹具常用，不误报）。
    # 192.0.0.0/24 是 IETF 协议分配段；192.0.1.0/24 等其余
    # 192.0.x.x 是公网，不能按 192.0.0.0/16 误判。
    local o1="$1" o2="$2" o3="$3"
    case "${o1}" in
        0|10|127) return 0 ;;
        100) [ "${o2}" -ge 64 ] && [ "${o2}" -le 127 ] && return 0 ;;
        169) [ "${o2}" -eq 254 ] && return 0 ;;
        172) [ "${o2}" -ge 16 ] && [ "${o2}" -le 31 ] && return 0 ;;
        192)
            [ "${o2}" -eq 168 ] && return 0
            [ "${o2}" -eq 0 ] && [ "${o3}" -eq 0 ] && return 0
            ;;
        # 198.18/15 是基准段兼常见 fake-ip 池，域名解析常落
        # 这里，不算私网误报（直连目的地仍被路由拦截）
        224|225|226|227|228|229|230|231|232|233|234|235|236|237|238|239|240|241|242|243|244|245|246|247|248|249|250|251|252|253|254|255)
            return 0 ;;
    esac
    return 1
}

is_private_ip() {
    # 私网/环回/链路本地/CGNAT/保留。IPv4 + IPv6（规范化后
    # 判段，含 mapped/compatible/translated/6to4 内嵌 IPv4）。
    local ip="$1"
    case "${ip}" in
        *:*)
            local groups g1 g2 g3 g4 g5 g6 g7 g8
            groups="$(ipv6_expand_groups "${ip}")" || return 1
            read -r g1 g2 g3 g4 g5 g6 g7 g8 <<EOF_G
${groups}
EOF_G
            # :: / ::1 / ::a.b.c.d compatible 形式内嵌 IPv4
            if [ "${g1}${g2}${g3}${g4}${g5}${g6}" = "000000" ]; then
                if [ "${g7}" -eq 0 ] && [ "${g8}" -le 1 ]; then
                    return 0
                fi
                is_private_ipv4_octets $((g7 / 256)) $((g7 % 256)) \
                    $((g8 / 256)) $((g8 % 256)) && return 0
                [ "${g7}" -eq 0 ] && return 0
            fi
            # ::ffff:a.b.c.d mapped（含 ::ffff:7f00:1 十六进制）
            if [ "${g1}${g2}${g3}${g4}${g5}" = "00000" ] \
                && [ "${g6}" -eq 65535 ]; then
                is_private_ipv4_octets $((g7 / 256)) $((g7 % 256)) \
                    $((g8 / 256)) $((g8 % 256))
                return $?
            fi
            # ::ffff:0:a.b.c.d IPv4-translated (SIIT)
            if [ "${g1}${g2}${g3}${g4}" = "0000" ] \
                && [ "${g5}" -eq 65535 ] && [ "${g6}" -eq 0 ]; then
                is_private_ipv4_octets $((g7 / 256)) $((g7 % 256)) \
                    $((g8 / 256)) $((g8 % 256))
                return $?
            fi
            # fe80::/10 链路本地、fc00::/7 ULA、ff00::/8 组播
            [ $((g1 & 65472)) -eq 65152 ] && return 0
            [ $((g1 & 65024)) -eq 64512 ] && return 0
            [ $((g1 / 256)) -eq 255 ] && return 0
            # 100::/64 discard-only
            if [ "${g1}" -eq 256 ] && [ "${g2}${g3}${g4}" = "000" ]; then
                return 0
            fi
            # 64:ff9b::/96 NAT64、64:ff9b:1::/48 本地 NAT64：
            # 内嵌地址可指向私网，保守按危险处理
            if [ "${g1}" -eq 100 ] && [ "${g2}" -eq 65435 ]; then
                if [ "${g3}${g4}${g5}${g6}" = "0000" ] \
                    || [ "${g3}" -eq 1 ]; then
                    return 0
                fi
            fi
            # 2002::/16 6to4：内嵌 IPv4 在第 2/3 组
            if [ "${g1}" -eq 8194 ]; then
                is_private_ipv4_octets $((g2 / 256)) $((g2 % 256)) \
                    $((g3 / 256)) $((g3 % 256)) && return 0
            fi
            # 2001:0000::/32 Teredo：服务器/映射地址可指向内网
            if [ "${g1}" -eq 8193 ] && [ "${g2}" -eq 0 ]; then
                return 0
            fi
            return 1
            ;;
        *.*.*.*)
            validate_ipv4 "${ip}" || return 1
            local o1 o2 o3 o4
            IFS=. read -r o1 o2 o3 o4 <<EOF_IP
${ip}
EOF_IP
            is_private_ipv4_octets "${o1}" "${o2}" "${o3}" "${o4}"
            return $?
            ;;
    esac
    return 1
}

nonstandard_ipv4_private() {
    # inet_aton 式非标准 IPv4 字面量（127.1、2130706433、
    # 0x7f000001、0177.0.0.1）：部分解析器会当 IP 用。
    # 能解出且为私网返回 0；非此形式/公网返回 1。
    local host="$1" part val
    case "${host}" in
        ''|*[!0-9a-fA-FxX.]*) return 1 ;;
        *[a-zA-Z]*)
            case "${host}" in
                0[xX]*|*.0[xX]*) ;;
                *) return 1 ;;
            esac
            ;;
    esac
    local parts=() vals=()
    local IFS='.'
    for part in ${host}; do parts+=("${part}"); done
    unset IFS
    [ "${#parts[@]}" -ge 1 ] && [ "${#parts[@]}" -le 4 ] || return 1
    for part in "${parts[@]}"; do
        case "${part}" in
            0[xX]*)
                case "${part#0[xX]}" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
                val=$((16#${part#0[xX]})) ;;
            0?*)
                case "${part}" in *[!0-7]*) return 1 ;; esac
                val=$((8#${part})) ;;
            ''|*[!0-9]*) return 1 ;;
            *) val=$((10#${part})) ;;
        esac
        vals+=("${val}")
    done
    local o1 o2 o3 o4 n="${#vals[@]}"
    case "${n}" in
        1)
            [ "${vals[0]}" -le 4294967295 ] || return 1
            o1=$((vals[0] / 16777216)); o2=$(((vals[0] / 65536) % 256))
            o3=$(((vals[0] / 256) % 256)); o4=$((vals[0] % 256)) ;;
        2)
            [ "${vals[0]}" -le 255 ] && [ "${vals[1]}" -le 16777215 ] || return 1
            o1="${vals[0]}"; o2=$((vals[1] / 65536))
            o3=$(((vals[1] / 256) % 256)); o4=$((vals[1] % 256)) ;;
        3)
            [ "${vals[0]}" -le 255 ] && [ "${vals[1]}" -le 255 ] \
                && [ "${vals[2]}" -le 65535 ] || return 1
            o1="${vals[0]}"; o2="${vals[1]}"
            o3=$((vals[2] / 256)); o4=$((vals[2] % 256)) ;;
        4)
            for val in "${vals[@]}"; do [ "${val}" -le 255 ] || return 1; done
            o1="${vals[0]}"; o2="${vals[1]}"; o3="${vals[2]}"; o4="${vals[3]}" ;;
    esac
    # 标准四段十进制已由 is_private_ip 处理，这里只补非标准形式
    if [ "${n}" -eq 4 ] && validate_ipv4 "${host}"; then
        return 1
    fi
    is_private_ipv4_octets "${o1}" "${o2}" "${o3}" "${o4}"
}


cidr_is_full_range() {
    # $1 CIDR：全量放行（WireGuard 出站本义）的等价写法识别：
    # 0.0.0.0/0、::/0、::0/0、0000::/0 等起始地址全零且前缀 0。
    local cidr="$1" ip prefix groups g
    case "${cidr}" in */*) ;; *) return 1 ;; esac
    ip="${cidr%/*}"; prefix="${cidr##*/}"
    [ "${prefix}" = "0" ] || return 1
    if validate_ipv4 "${ip}"; then
        [ "${ip}" = "0.0.0.0" ]
        return $?
    fi
    groups="$(ipv6_expand_groups "${ip}")" || return 1
    for g in ${groups}; do
        [ "${g}" -eq 0 ] || return 1
    done
    return 0
}

cidr_covers_private() {
    # $1 CIDR：网段与私网/保留段有交集返回 0。只判起始 IP
    # 会被宽网段绕过（128.0.0.0/1 覆盖 172.16/12、192.168/16，
    # 8000::/1 覆盖 fc00::/7、fe80::/10、ff00::/8），须按
    # 区间/前缀重叠判。全量 /0 由调用方先行放行（WG 本义）。
    local cidr="$1" ip prefix
    validate_cidr "${cidr}" || return 1
    ip="${cidr%/*}"; prefix="${cidr##*/}"
    if validate_ipv4 "${ip}"; then
        local o1 o2 o3 o4 start end size pstart pend prange
        IFS=. read -r o1 o2 o3 o4 <<EOF_CIDR4
${ip}
EOF_CIDR4
        start=$((o1 * 16777216 + o2 * 65536 + o3 * 256 + o4))
        size=$((1 << (32 - prefix)))
        start=$((start / size * size))
        end=$((start + size - 1))
        # 与 is_private_ipv4_octets 同口径的私网/保留段
        for prange in "0 16777215" "167772160 184549375" \
            "1681915904 1686110207" "2130706432 2147483647" \
            "2851995648 2852061183" "2886729728 2887778303" \
            "3221225472 3221225727" "3232235520 3232301055" \
            "3758096384 4294967295"; do
            pstart="${prange%% *}"; pend="${prange##* }"
            if [ "${start}" -le "${pend}" ] && [ "${pstart}" -le "${end}" ]; then
                return 0
            fi
        done
        return 1
    fi
    # IPv6：与私网/保留前缀逐个判重叠（前 min(前缀) 位相等即重叠）
    local groups priv pgroups pfx minbits full rem mask i
    local -a garr parr
    groups="$(ipv6_expand_groups "${ip}")" || return 1
    read -ra garr <<< "${groups}"
    # IPv4-mapped（::ffff:a.b.c.d）/ SIIT（::ffff:0:a.b.c.d）/
    # 6to4（2002:xxxx:xxxx::）三种内嵌 IPv4 形式都逐段列出与
    # is_private_ipv4_octets 同口径的私网子段：宽网段只要覆盖
    # 任一内嵌私网子段即算覆盖私网（只列内嵌私网子段而非整个
    # 转换前缀，内嵌公网的等价全覆盖形式不误报）。
    # mapped 的 192.0.0.0/24 对应 /120（此前误写 /112，把
    # 192.0.1.0/24 等公网也算私网，与 is_private_ipv4 不一致）。
    for priv in "::/128" "::1/128" "fe80::/10" "fc00::/7" \
        "ff00::/8" "100::/64" "64:ff9b::/96" "64:ff9b:1::/48" \
        "2001::/32" "::ffff:0:0/104" "::ffff:a00:0/104" \
        "::ffff:6440:0/106" "::ffff:7f00:0/104" \
        "::ffff:a9fe:0/112" "::ffff:ac10:0/108" \
        "::ffff:c000:0/120" "::ffff:c0a8:0/112" \
        "::ffff:e000:0/100" "::ffff:f000:0/100" \
        "::ffff:0:0:0/104" "::ffff:0:a00:0/104" \
        "::ffff:0:6440:0/106" "::ffff:0:7f00:0/104" \
        "::ffff:0:a9fe:0/112" "::ffff:0:ac10:0/108" \
        "::ffff:0:c000:0/120" "::ffff:0:c0a8:0/112" \
        "::ffff:0:e000:0/100" "::ffff:0:f000:0/100" \
        "2002:0::/24" "2002:a00::/24" "2002:6440::/26" \
        "2002:7f00::/24" "2002:a9fe::/32" "2002:ac10::/28" \
        "2002:c000::/40" "2002:c0a8::/32" \
        "2002:e000::/20" "2002:f000::/20" \
        "::/104" "::a00:0/104" "::6440:0/106" "::7f00:0/104" \
        "::a9fe:0/112" "::ac10:0/108" "::c000:0/120" \
        "::c0a8:0/112" "::e000:0/100" "::f000:0/100"; do
        pfx="${priv##*/}"
        pgroups="$(ipv6_expand_groups "${priv%/*}")" || continue
        read -ra parr <<< "${pgroups}"
        minbits="${prefix}"
        [ "${pfx}" -lt "${minbits}" ] && minbits="${pfx}"
        full=$((minbits / 16)); rem=$((minbits % 16))
        local overlap=1
        for ((i = 0; i < full; i++)); do
            [ "${garr[${i}]}" -eq "${parr[${i}]}" ] || { overlap=0; break; }
        done
        if [ "${overlap}" -eq 1 ] && [ "${rem}" -gt 0 ]; then
            mask=$(((65535 << (16 - rem)) & 65535))
            [ $((garr[full] & mask)) -eq $((parr[full] & mask)) ] \
                || overlap=0
        fi
        [ "${overlap}" -eq 1 ] && return 0
    done
    return 1
}

validate_wireguard_key() {
    # WireGuard 密钥：32 字节的 base64，44 字符以 = 结尾。
    case "$1" in
        *[!A-Za-z0-9+/=]*|'') return 1 ;;
    esac
    [ "${#1}" -eq 44 ] || return 1
    case "$1" in *=) ;; *) return 1 ;; esac
    case "${1%=}" in *=*) return 1 ;; esac
    return 0
}

normalize_uuid() {
    # UUID 格式校验并规范化为小写连字符形式输出；接受
    # 大写、32 位无连字符、{...} 与 urn:uuid: 前缀写法，
    # 其余（任意字符串冒充 uuid）返回 1 不输出。
    local u="$1"
    case "${u}" in
        urn:uuid:*) u="${u#urn:uuid:}" ;;
        URN:UUID:*) u="${u#URN:UUID:}" ;;
    esac
    case "${u}" in '{'*'}') u="${u#\{}"; u="${u%\}}" ;; esac
    u="$(printf '%s' "${u}" | tr 'A-Z' 'a-z')"
    if [[ "${u}" =~ ^[0-9a-f]{32}$ ]]; then
        printf '%s-%s-%s-%s-%s' "${u:0:8}" "${u:8:4}" "${u:12:4}" \
            "${u:16:4}" "${u:20:12}"
        return 0
    fi
    [[ "${u}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
        || return 1
    printf '%s' "${u}"
}

validate_ss_method() {
    # sing-box shadowsocks 支持的加密方式白名单（大小写
    # 不敏感判，链接解析时规范化小写）；旧式 rc4/aes-ctr
    # 等内核不支持的方法当场拒绝，不等启动失败。
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        none|aes-128-gcm|aes-192-gcm|aes-256-gcm|\
        chacha20-ietf-poly1305|xchacha20-ietf-poly1305|\
        2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|\
        2022-blake3-chacha20-poly1305) return 0 ;;
        *) return 1 ;;
    esac
}

validate_reality_pbk() {
    # Reality 公钥：32 字节的 base64url（43 字符，可带一个
    # = 填充），重编码须与原文一致（末字符填充位规范）。
    local k="${1%=}"
    case "${k}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
    [ "${#k}" -eq 43 ] || return 1
    local decoded reenc
    decoded="$(b64url_decode "${k}" | openssl base64 -A 2>/dev/null)" \
        || return 1
    reenc="$(printf '%s' "${decoded}" | tr '+/' '-_' | tr -d '=')"
    [ "${reenc}" = "${k}" ]
}

validate_reality_sid() {
    # Reality short_id：可空；非空须为偶数位十六进制且
    # 不超过 8 字节（16 位）。
    case "$1" in
        '') return 0 ;;
        *[!0-9A-Fa-f]*) return 1 ;;
    esac
    [ "${#1}" -le 16 ] && [ $(( ${#1} % 2 )) -eq 0 ]
}

validate_utls_fp() {
    # uTLS 指纹白名单（大小写不敏感判，解析时规范化小写）。
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        chrome|firefox|edge|safari|360|qq|ios|android|\
        random|randomized) return 0 ;;
        *) return 1 ;;
    esac
}

outbound_json_dangers() {
    # $1 文件。逐行输出危险字段说明（无危险输出空）：
    # detour（链到其它出站绕过绑定路由）、*_path（读本机文件）、
    # tls.insecure（跳过证书校验）、bind/routing_mark/domain_resolver
    # 等本机网络字段、未知顶层/tls 字段（未来字段不默默透传）、
    # server 为私网 IP/localhost/内网域名或解析到私网。
    local file="$1"
    jq -r '
      def known_top: ["type","tag","server","server_port","username",
        "password","uuid","alter_id","security","method","plugin","plugin_opts","network",
        "udp_over_tcp","tls","transport","multiplex","flow",
        "packet_encoding","global_padding","authenticated_length",
        "padding_scheme","obfs","up_mbps","down_mbps","hop_interval",
        "hop_ports","congestion_control","udp_relay_mode",
        "zero_rtt_handshake","heartbeat","version","headers","path",
        "host","private_key","public_key","preshared_key","address",
        "peers","mtu","workers","idle_timeout","keepalive_period",
        "listen_port","system_interface","system","interface_name","gso",
        "handshake","handshake_for_server_name","strict_mode",
        "udp_timeout","udp_fragment","tcp_fast_open","tcp_multi_path",
        "disable_tcp_keep_alive","tcp_keep_alive","tcp_keep_alive_interval",
        "fallback_delay","network_strategy","network_type",
        "fallback_network_type","fallback_network_strategy",
        "connect_timeout","domain_strategy","server_name","detour",
        "auth","auth_str","user","host_key","host_key_algorithms",
        "private_key_passphrase","client_version","quic",
        "quic_congestion_control","extra_headers",
        "insecure_concurrency","padding"];
      def known_tls: ["enabled","disable_sni","server_name","insecure",
        "alpn","min_version","max_version","cipher_suites",
        "curve_preferences","certificate","certificate_path","key","key_path","ech","reality","utls",
        "fragment","fragment_fallback_delay","record_fragment",
        "certificate_public_key_sha256"];
      ([paths(scalars) as $p | $p[-1] | select(type == "string")] ) as $keys
      | (if has("detour") then "detour（链式转发到其它出站，绕过绑定路由）" else empty end),
        # 嵌套 detour（如 domain_resolver.detour）同样绕过绑定
        # 路由；headers 里的同名请求头不是字段，不报。
        (paths(scalars) as $p
         | select(($p | length) > 1 and $p[-1] == "detour"
                  and $p[-2] != "headers")
         | "嵌套 detour（\($p | map(tostring) | join("."))，链式转发绕过绑定路由）"),
        (if (.tls.insecure // false) == true then "tls.insecure=true（跳过服务器证书校验）" else empty end),
        (if (.tls.disable_sni // false) == true then "tls.disable_sni=true（不发送 SNI，改变 TLS 握手与证书校验语义）" else empty end),
        (if ((.domain_strategy // "") | type == "string" and length > 0)
         then "domain_strategy=\(.domain_strategy)（改变域名解析策略，可能解析到私网/非预期地址族）" else empty end),
        # *_path 文件路径：tcp_multi_path 是布尔开关不是路径、
        # headers 里的 x_path 等是请求头名，均不误报；空值
        # 不读文件也不报。certificate_path/key_path/
        # config_path 等非空字符串照常报。
        (paths(scalars) as $p | $p[-1] as $k
         | select(($k | type) == "string" and ($k | test("_path$"))
                  and $k != "tcp_multi_path"
                  and (($p | length) < 2 or $p[-2] != "headers")
                  and (getpath($p) | type == "string" and length > 0))
         | "\($k)（读取本机文件路径）"),
        (paths(scalars) as $p | $p[-1] as $k
         | select(($k | type) == "string"
                  and (($p | length) < 2 or $p[-2] != "headers")
                  and ($k == "bind_interface"
                       or $k == "inet4_bind_address"
                       or $k == "inet6_bind_address"
                       or $k == "routing_mark"
                       or $k == "domain_resolver"
                       or $k == "fallback_address"))
         | "\($k)（本机网络/解析字段）"),
        (if (.system_interface // false) == true
         then "system_interface=true（创建系统 TUN 接口并改本机路由）" else empty end),
        (if (.system // false) == true
         then "system=true（WireGuard endpoint 创建系统 TUN 接口并改本机路由）" else empty end),
        (if ((.interface_name // "") | type == "string" and length > 0)
         then "interface_name（指定本机网络接口名）" else empty end),
        (if has("listen_port")
         then "listen_port（在本机监听端口，如 WireGuard endpoint）" else empty end),
        (if ((.plugin // "") | type == "string" and length > 0)
         then "plugin（Shadowsocks 插件会执行本机外部程序）" else empty end),
        (if has("plugin_opts") and ((.plugin // "") == "")
         then "plugin_opts（插件参数，配合 plugin 执行外部程序）" else empty end),
        (if ((.tls.key // "") | type == "string" and length > 0)
         then "tls.key（内嵌客户端私钥）" else empty end),
        (if ((.private_key // "") | type == "string" and length > 0)
            and .type == "ssh"
         then "private_key（SSH 内嵌私钥）" else empty end),
        (keys[] | select(. as $k | known_top | index($k) | not)
         | "未知顶层字段 \(.)（不默默透传进配置）"),
        ((.tls // {}) | if type == "object" then
           (keys[] | select(. as $k | known_tls | index($k) | not)
            | "未知 tls 字段 tls.\(.)")
         else empty end),
        # 嵌套对象未知字段同样不默默透传（transport/obfs/
        # multiplex/handshake/peers/tls.reality/tls.utls/tls.ech）
        ((.transport // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["type","path","host","headers","service_name",
               "idle_timeout","ping_timeout","permit_without_stream",
               "max_early_data","early_data_header_name"] | index($k) | not)
            | "未知 transport 字段 transport.\(.)")
         else empty end),
        ((.obfs // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["type","password","min_packet_size","max_packet_size"]
              | index($k) | not)
            | "未知 obfs 字段 obfs.\(.)")
         else empty end),
        ((.multiplex // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","protocol","max_connections","min_streams",
               "max_streams","padding","brutal"] | index($k) | not)
            | "未知 multiplex 字段 multiplex.\(.)")
         else empty end),
        ((.handshake // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["server","server_port","version"] | index($k) | not)
            | "未知 handshake 字段 handshake.\(.)")
         else empty end),
        ((.peers // [])[]? | if type == "object" then
           (keys[] | select(. as $k |
              ["address","port","public_key","pre_shared_key",
               "allowed_ips","persistent_keepalive_interval","reserved"]
              | index($k) | not)
            | "未知 peers 字段 peers.\(.)")
         else empty end),
        ((.tls.reality // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","public_key","short_id"] | index($k) | not)
            | "未知 tls.reality 字段 tls.reality.\(.)")
         else empty end),
        ((.tls.utls // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","fingerprint"] | index($k) | not)
            | "未知 tls.utls 字段 tls.utls.\(.)")
         else empty end),
        ((.tls.ech // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","config","config_path","query_server_name"]
              | index($k) | not)
            | "未知 tls.ech 字段 tls.ech.\(.)")
         else empty end),
        ((.multiplex.brutal // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","up_mbps","down_mbps"] | index($k) | not)
            | "未知 multiplex.brutal 字段 multiplex.brutal.\(.)")
         else empty end),
        ((.udp_over_tcp // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["enabled","version"] | index($k) | not)
            | "未知 udp_over_tcp 字段 udp_over_tcp.\(.)")
         else empty end),
        ((.domain_resolver // {}) | if type == "object" then
           (keys[] | select(. as $k |
              ["server","strategy","detour","rewrite_ttl",
               "client_subnet"] | index($k) | not)
            | "未知 domain_resolver 字段 domain_resolver.\(.)")
         else empty end)
    ' "${file}" 2>/dev/null | sort -u
    # WireGuard peers.allowed_ips 含私网/保留段（全量 0.0.0.0/0 与
    # ::/0 及等价写法是 WG 出站本义，不报）：宽网段覆盖私网
    # （128.0.0.0/1、8000::/1）按区间重叠判，覆盖
    # 全展开 IPv6、IPv4-mapped、0.0.0.0/8、192.0.0.0/24、
    # 224.0.0.0/4 等保留段（正则前缀匹配会漏报这些形式）。
    local aip
    # 逐行读（不用未引用分词）：allowed_ips 含空格的字符串
    # 不能被拆成两项漏检/误检；非标准 IPv4 形式（127.1、
    # 0x7f000001 等）与 server 字段同强度一并检。
    while IFS= read -r aip; do
        [ -n "${aip}" ] || continue
        cidr_is_full_range "${aip}" && continue
        if cidr_covers_private "${aip}" \
            || is_private_ip "${aip%/*}" \
            || nonstandard_ipv4_private "${aip%/*}"; then
            printf 'peers.allowed_ips=%s（经 WireGuard peer 可达私网/保留段）\n' "${aip}"
        fi
    done <<EOF_AIP
$(jq -r '(.peers // [])[]? | (.allowed_ips // [])[]?
    | select(type == "string")' "${file}" 2>/dev/null)
EOF_AIP
    # server/handshake.server/peers[].address 逐个检私网：
    # 先剥方括号与尾点再判（localhost.、foo.local.、
    # metadata.google.internal.、127.0.0.1. 与无尾点等价，
    # 不剥会被内网域名/IP 判定绕过）；%zone 剥掉后按基址判
    # （fe80::1%eth0 是链路本地）；单标签主机名（router）
    # 同样走 getent 解析检查（validate_hostname 要求两段，
    # 只查它会放行解析到私网的单标签名）。host 经 base64
    # 逐行传，避免含空白/换行的值被分词拆开漏检。
    local host_b64 host stripped lower nozone resolved rip
    while IFS= read -r host_b64; do
        [ -n "${host_b64}" ] || continue
        host="$(b64_decode "${host_b64}")"
        [ -n "${host}" ] || continue
        stripped="${host#[}"; stripped="${stripped%]}"
        while case "${stripped}" in *.) true ;; *) false ;; esac; do
            stripped="${stripped%.}"
        done
        lower="$(printf '%s' "${stripped}" | tr 'A-Z' 'a-z')"
        case "${lower}" in
            localhost|*.localhost|*.local|*.internal|*.lan|*.home.arpa)
                printf 'server=%s（内网域名）\n' "${host}"
                continue ;;
        esac
        nozone="${stripped%%\%*}"
        if is_private_ip "${nozone}" \
            || nonstandard_ipv4_private "${nozone}"; then
            printf 'server=%s（私网/保留 IP）\n' "${host}"
        elif validate_hostname "${stripped}" 2>/dev/null \
            || { validate_dns_labels "${stripped}" 0 2>/dev/null \
                 && case "${stripped}" in *[A-Za-z]*) true ;; *) false ;; esac; }; then
            resolved="$(getent ahosts "${stripped}" 2>/dev/null \
                | awk '{print $1}' | sort -u)"
            for rip in ${resolved}; do
                if is_private_ip "${rip%%\%*}"; then
                    printf 'server=%s 解析到私网 %s\n' "${host}" "${rip}"
                    break
                fi
            done
        fi
    done <<EOF_SERVER
$(jq -r '[.server,
    (.handshake | if type == "object" then .server else empty end),
    ((.peers // [])[]? | if type == "object" then .address else empty end)]
  | .[] | select(type == "string" and length > 0) | @base64' \
    "${file}" 2>/dev/null)
EOF_SERVER
}

confirm_outbound_dangers() {
    # $1 文件 $2 危险清单 $3 可选场景说明。交互逐项明示确认；--yes 视为已确认
    # 并日志明示；非交互无 --yes 拒绝。同内容本进程确认过不重复问
    # （安装预校验/写入阶段会多次校验同一文件）。
    local file="$1" dangers="$2" hash=""
    hash="$(sha256sum "${file}" 2>/dev/null | awk '{print $1}')"
    if [ -n "${hash}" ]; then
        case "${DANGER_CONFIRMED_HASHES}" in
            *" ${hash} "*) return 0 ;;
        esac
    fi
    warn "${3:-outbound JSON 含危险字段，原样进 sing-box 配置前须确认}："
    printf '%s\n' "${dangers}" | sed 's/^/  - /' >&2
    if [ "${ASSUME_YES}" -eq 1 ]; then
        warn "已按 --yes 确认上述危险字段（--yes 同时确认 outbound 危险字段）。"
    elif [ -t 0 ]; then
        local yn=0
        ask_yes_no "确认仍要使用这条出站（含上述危险字段）？" n >&2 || yn=$?
        if [ "${yn}" -ne 0 ]; then
            printf '错误: 已取消：outbound JSON 危险字段未确认。\n' >&2
            return 1
        fi
    else
        printf '错误: 出站含危险字段（见上），非交互运行须加 --yes 明示确认，或改用不含危险字段的出站。\n' >&2
        return 1
    fi
    [ -n "${hash}" ] && DANGER_CONFIRMED_HASHES="${DANGER_CONFIRMED_HASHES}${hash} "
    return 0
}

VALIDATED_OUTBOUND_TYPE=""
validate_outbound_json() {
    # 成功输出 type 到 stdout（命令替换调用方用），同时写
    # VALIDATED_OUTBOUND_TYPE：交互调用方直接调用（不捕获）时
    # 危险清单/y-n 确认走 stderr 直达终端，且确认记录
    # DANGER_CONFIRMED_HASHES 留在本进程不重复问。
    # 失败只报错返回 1 不 die：交互调用方要重输/跳过而非退出
    # 整个安装；非交互调用方须显式 || die（set -e 在菜单子
    # shell 里被抑制，不能靠它兜底）。
    local file="$1"
    command -v jq >/dev/null 2>&1 \
        || { printf '错误: 缺少 jq，无法校验 JSON。\n' >&2; return 1; }
    jq -e 'type == "object"' "${file}" >/dev/null 2>&1 \
        || { printf '错误: %s 不是合法的 JSON 对象。应提供单个 sing-box outbound 对象，如 {"type":"shadowsocks","server":"203.0.113.1","server_port":23456,"method":"2022-blake3-aes-128-gcm","password":"..."}。\n' "${file}" >&2; return 1; }
    # 字段类型严格校验：数字/布尔/对象不静默转字符串降级
    # （如 server_port:"443"、uuid:123、tls:"yes" 进 sing-box
    # 只会启动失败或语义被改，必须当场明确报错）。
    local type_err
    type_err="$(jq -r '
      [ (if has("type") and (.type | type != "string")
         then "type 应为字符串" else empty end),
        (if has("server") and (.server | type != "string")
         then "server 应为字符串" else empty end),
        (if has("server_port") and ((.server_port | type != "number")
             or (.server_port != (.server_port | floor)))
         then "server_port 应为整数数字（不要加引号）" else empty end),
        (if has("tls") and (.tls | type != "object")
         then "tls 应为对象" else empty end),
        (if has("transport") and (.transport | type != "object")
         then "transport 应为对象" else empty end),
        (if has("detour") and (.detour | type != "string")
         then "detour 应为字符串" else empty end),
        (["uuid","password","method","username","flow","plugin",
          "system_interface","interface_name"][] as $k
         | if has($k) and $k != "system_interface"
              and (.[$k] | type != "string")
           then "\($k) 应为字符串" else empty end),
        (if has("system_interface")
            and (.system_interface | type != "boolean")
         then "system_interface 应为布尔值" else empty end),
        (if has("system") and (.system | type != "boolean")
         then "system 应为布尔值" else empty end),
        (if has("listen_port") and ((.listen_port | type != "number")
             or (.listen_port != (.listen_port | floor)))
         then "listen_port 应为整数数字" else empty end),
        (if has("peers") and (.peers | type != "array")
         then "peers 应为数组" else empty end),
        (if has("handshake") and (.handshake | type != "object")
         then "handshake 应为对象" else empty end),
        (if (.handshake | type == "object") and (.handshake | has("server"))
            and (.handshake.server | type != "string")
         then "handshake.server 应为字符串" else empty end),
        (if (.handshake | type == "object")
            and (.handshake | has("server_port"))
            and ((.handshake.server_port | type != "number")
                 or (.handshake.server_port
                     != (.handshake.server_port | floor)))
         then "handshake.server_port 应为整数数字（不要加引号）" else empty end)
      ] | .[0] // ""' "${file}" 2>/dev/null)"
    if [ -n "${type_err}" ]; then
        printf '错误: outbound JSON 字段类型不合法: %s。\n' "${type_err}" >&2
        return 1
    fi
    local otype server server_port
    otype="$(jq -r '.type // ""' "${file}")"
    case "${otype}" in
        shadowsocks|anytls|vless|vmess|trojan|hysteria2|hysteria|tuic|socks|http|wireguard|ssh|naive|shadowtls) ;;
        '') printf '错误: outbound JSON 缺少 type 字段。\n' >&2; return 1 ;;
        *) printf '错误: 不支持的 outbound type: %s。\n' "${otype}" >&2; return 1 ;;
    esac
    server="$(jq -r '.server // ""' "${file}")"
    server_port="$(jq -r '.server_port // ""' "${file}")"
    if [ "${otype}" != "wireguard" ]; then
        [ -n "${server}" ] \
            || { printf '错误: outbound JSON 缺少 server 字段。\n' >&2; return 1; }
        validate_port "${server_port}" \
            || { printf '错误: outbound JSON 的 server_port 不合法: %s。\n' "${server_port:-空}" >&2; return 1; }
    fi
    # server/handshake.server/peers[].address 主机字符校验
    # （与节点链接同强度 validate_link_host）：粘贴 JSON 的
    # server 若含换行/引号/空格等，后续拼 curl --config
    # 测出口 IP 时可注入任意 curl 配置行（如 output 写文件），
    # 必须在校验阶段拒绝，不靠下游转义兜底。控制字符用 jq
    # 直接查原值（命令替换会吞尾随换行，shell 侧查不到）；
    # 报错不回显原值，防换行伪造日志行。
    if jq -e '[.server,
        (.handshake | if type == "object" then .server else empty end),
        ((.peers // [])[]?
         | if type == "object" then .address else empty end)]
      | any(.[]?; type == "string" and test("[[:cntrl:]]"))' \
        "${file}" >/dev/null 2>&1; then
        printf '错误: outbound JSON 的 server/handshake.server/peers[].address 含控制字符（换行等），已拒绝。\n' >&2
        return 1
    fi
    local hs_server hs_port check_host host_stripped
    hs_server="$(jq -r 'if (.handshake | type) == "object"
        then (.handshake.server // "") else "" end' "${file}")"
    hs_port="$(jq -r 'if (.handshake | type) == "object"
        then (.handshake.server_port // "") else "" end' "${file}")"
    for check_host in "${server}" "${hs_server}"; do
        [ -n "${check_host}" ] || continue
        host_stripped="${check_host#[}"
        host_stripped="${host_stripped%]}"
        host_stripped="${host_stripped%.}"
        validate_link_host "${host_stripped}" || {
            printf '错误: outbound JSON 的 server/handshake.server 不合法（应为合法 IPv4/IPv6/主机名，不含空格、引号或控制字符）。\n' >&2
            return 1
        }
    done
    if [ -n "${hs_port}" ]; then
        validate_port "${hs_port}" || {
            printf '错误: outbound JSON 的 handshake.server_port 不合法: %s。\n' \
                "${hs_port}" >&2
            return 1
        }
    fi
    if [ "${otype}" = "wireguard" ]; then
        # sing-box 1.13+ 已移除 outbounds 中的 wireguard 类型：
        # 校验 endpoint 必需字段，生成配置时改注入 endpoints
        # （见 write_singbox_config），不原样塞进 outbounds。
        jq -e '(.private_key|type=="string" and length>0)
            and (.address|type=="array" and length>0
                 and all(.[]; type=="string" and length>0))
            and (.peers|type=="array" and length>0
                 and all(.[]; type=="object"
                   and (.address|type=="string" and length>0)
                   and (.port|type=="number" and .==floor
                        and .>=1 and .<=65535)
                   and (.public_key|type=="string" and length>0)
                   and (.allowed_ips|type=="array" and length>0
                        and all(.[]; type=="string" and length>0))))' \
            "${file}" >/dev/null \
            || { printf '错误: wireguard outbound 需要 private_key、address[] 与 peers[]（每项含 address/port/public_key/allowed_ips[]）字段，将作为 sing-box endpoint 注入。\n' >&2; return 1; }
        local wg_cidr
        while IFS= read -r wg_cidr; do
            [ -n "${wg_cidr}" ] || continue
            validate_cidr "${wg_cidr}" || {
                printf '错误: wireguard outbound 的 address/allowed_ips 不是合法 CIDR: %s（须为 IP/前缀，前缀不带前导零且 IPv4 ≤32、IPv6 ≤128）。\n' \
                    "${wg_cidr}" >&2
                return 1
            }
        done <<EOF_WG_CIDR
$(jq -r '(.address[]?), (.peers[]?.allowed_ips[]?)
    | select(type == "string")' "${file}" 2>/dev/null)
EOF_WG_CIDR
        local wg_key wg_addr
        wg_key="$(jq -r '.private_key // ""' "${file}")"
        validate_wireguard_key "${wg_key}" || {
            printf '错误: wireguard outbound 的 private_key 不是合法 WireGuard 密钥（32 字节 base64，44 字符以 = 结尾）。\n' >&2
            return 1
        }
        while IFS= read -r wg_key; do
            [ -n "${wg_key}" ] || continue
            validate_wireguard_key "${wg_key}" || {
                printf '错误: wireguard outbound 的 peers[].public_key 不是合法 WireGuard 密钥（32 字节 base64，44 字符以 = 结尾）: %s\n' \
                    "${wg_key}" >&2
                return 1
            }
        done <<EOF_WG_KEY
$(jq -r '.peers[]?.public_key | select(type == "string")' "${file}" 2>/dev/null)
EOF_WG_KEY
        while IFS= read -r wg_addr; do
            [ -n "${wg_addr}" ] || continue
            wg_addr="${wg_addr#[}"; wg_addr="${wg_addr%]}"
            wg_addr="${wg_addr%.}"
            validate_link_host "${wg_addr}" || {
                printf '错误: wireguard outbound 的 peers[].address 不合法: %s（应为合法 IPv4/IPv6/主机名）。\n' \
                    "${wg_addr}" >&2
                return 1
            }
        done <<EOF_WG_ADDR
$(jq -r '.peers[]?.address | select(type == "string")' "${file}" 2>/dev/null)
EOF_WG_ADDR
    fi
    # 各类型必填字段与 TLS 必需性：trojan/anytls/hy2/tuic
    # 等协议本身即 TLS，无 tls 或 tls.enabled!=true 会明文
    # 降级或启动失败，必须当场拒绝不放行；tuic 还须 uuid，
    # shadowtls 须 handshake，ssh 须 user 与认证方式。
    case "${otype}" in
        shadowsocks)
            jq -e '(.method|type=="string" and length>0) and (.password|type=="string" and length>0)' "${file}" >/dev/null \
                || { printf '错误: shadowsocks outbound 需要 method 与 password 字段。\n' >&2; return 1; }
            local ob_method
            ob_method="$(jq -r '.method // ""' "${file}")"
            validate_ss_method "${ob_method}" || {
                printf '错误: shadowsocks outbound 的 method 不受 sing-box 支持: %s（可选 aes-128-gcm/aes-192-gcm/aes-256-gcm/chacha20-ietf-poly1305/xchacha20-ietf-poly1305/2022-blake3-aes-128-gcm/2022-blake3-aes-256-gcm/2022-blake3-chacha20-poly1305/none）。\n' \
                    "${ob_method}" >&2
                return 1
            } ;;
        vless|vmess|tuic)
            jq -e '(.uuid|type=="string" and length>0)' "${file}" >/dev/null \
                || { printf '错误: %s outbound 需要 uuid 字段。\n' "${otype}" >&2; return 1; }
            local ob_uuid
            ob_uuid="$(jq -r '.uuid // ""' "${file}")"
            normalize_uuid "${ob_uuid}" >/dev/null || {
                printf '错误: %s outbound 的 uuid 不是合法 UUID 格式（应为 8-4-4-4-12 十六进制）。\n' \
                    "${otype}" >&2
                return 1
            }
            if [ "${otype}" = "tuic" ]; then
                jq -e '(.password|type=="string" and length>0)' "${file}" >/dev/null \
                    || { printf '错误: tuic outbound 需要 password 字段。\n' >&2; return 1; }
            fi ;;
        anytls|trojan|hysteria2)
            jq -e '(.password|type=="string" and length>0)' "${file}" >/dev/null \
                || { printf '错误: %s outbound 需要 password 字段。\n' "${otype}" >&2; return 1; } ;;
        shadowtls)
            jq -e '(.handshake|type=="object")
                and (.handshake.server|type=="string" and length>0)
                and (.handshake.server_port|type=="number"
                     and .==floor and .>=1 and .<=65535)' \
                "${file}" >/dev/null \
                || { printf '错误: shadowtls outbound 需要 handshake.server 与 handshake.server_port 字段。\n' >&2; return 1; }
            if [ "$(jq -r '.version // 3' "${file}")" != "1" ]; then
                jq -e '(.password|type=="string" and length>0)' "${file}" >/dev/null \
                    || { printf '错误: shadowtls outbound（version 2/3）需要 password 字段。\n' >&2; return 1; }
            fi ;;
        ssh)
            jq -e '(.user|type=="string" and length>0)
                and (((.password // "")|type=="string" and length>0)
                     or ((.private_key // "")|type=="string" and length>0))' \
                "${file}" >/dev/null \
                || { printf '错误: ssh outbound 需要 user 字段与 password/private_key 之一。\n' >&2; return 1; } ;;
        socks)
            local ob_ver
            ob_ver="$(jq -r 'if has("version") then (.version|tostring) else "" end' "${file}")"
            case "${ob_ver}" in
                ''|4|4a|5) ;;
                *) printf '错误: socks outbound 的 version 不合法: %s（可选 4/4a/5）。\n' \
                       "${ob_ver}" >&2; return 1 ;;
            esac ;;
    esac
    case "${otype}" in
        trojan|anytls|hysteria2|hysteria|tuic|naive)
            jq -e '(.tls|type=="object") and (.tls.enabled == true)' \
                "${file}" >/dev/null \
                || { printf '错误: %s outbound 必须带 tls 且 tls.enabled=true（该协议固定 TLS，无 TLS 会明文降级/启动失败）。\n' \
                        "${otype}" >&2; return 1; } ;;
    esac
    # tls 子字段格式：enabled/insecure/disable_sni 须布尔、
    # server_name 须合法主机、reality 公钥/short_id 与
    # utls 指纹格式校验（与链接解析同强度）。
    if jq -e '(.tls|type=="object") and (
        ((.tls|has("enabled")) and (.tls.enabled|type!="boolean"))
        or ((.tls|has("insecure")) and (.tls.insecure|type!="boolean"))
        or ((.tls|has("disable_sni")) and (.tls.disable_sni|type!="boolean"))
        or ((.tls|has("server_name")) and (.tls.server_name|type!="string"))
        or ((.tls.reality|type=="object") and (.tls.reality|has("enabled"))
            and (.tls.reality.enabled|type!="boolean"))
        or ((.tls.utls|type=="object") and (.tls.utls|has("enabled"))
            and (.tls.utls.enabled|type!="boolean")))' \
        "${file}" >/dev/null 2>&1; then
        printf '错误: outbound JSON 的 tls.enabled/insecure/disable_sni/reality.enabled/utls.enabled 应为布尔值，tls.server_name 应为字符串。\n' >&2
        return 1
    fi
    local ob_sni ob_pbk ob_sid ob_fp
    ob_sni="$(jq -r 'if (.tls|type)=="object" then (.tls.server_name // "") else "" end' "${file}")"
    if [ -n "${ob_sni}" ]; then
        validate_link_host "${ob_sni%.}" || {
            printf '错误: outbound JSON 的 tls.server_name 不合法（应为合法主机名/IP，不含空格或控制字符）。\n' >&2
            return 1
        }
    fi
    if jq -e '(.tls.reality|type=="object") and (.tls.reality.enabled == true)' \
        "${file}" >/dev/null 2>&1; then
        jq -e '(.tls.enabled == true)' "${file}" >/dev/null \
            || { printf '错误: outbound JSON 启用了 tls.reality 但 tls.enabled 不是 true。\n' >&2; return 1; }
        ob_pbk="$(jq -r '.tls.reality.public_key // ""' "${file}")"
        validate_reality_pbk "${ob_pbk}" || {
            printf '错误: outbound JSON 的 tls.reality.public_key 不是合法 Reality 公钥（32 字节 base64url，43 字符）。\n' >&2
            return 1
        }
        ob_sid="$(jq -r '.tls.reality.short_id // ""' "${file}")"
        validate_reality_sid "${ob_sid}" || {
            printf '错误: outbound JSON 的 tls.reality.short_id 不合法（应为偶数位十六进制、至多 16 位，可空）。\n' >&2
            return 1
        }
    fi
    ob_fp="$(jq -r 'if (.tls.utls|type)=="object" then (.tls.utls.fingerprint // "") else "" end' "${file}")"
    if [ -n "${ob_fp}" ] && ! validate_utls_fp "${ob_fp}"; then
        printf '错误: outbound JSON 的 tls.utls.fingerprint 不合法: %s（可选 chrome/firefox/edge/safari/360/qq/ios/android/random/randomized）。\n' \
            "${ob_fp}" >&2
        return 1
    fi
    # headers（顶层与 transport）键/值拒控制字符（CRLF 可
    # 注入额外请求头）；值须字符串或字符串数组。
    if jq -e '([.headers,
        (.transport | if type=="object" then .headers else empty end),
        .extra_headers]
      | map(select(. != null)) | any(.[]; type != "object"))
      or ([.headers,
        (.transport | if type=="object" then .headers else empty end),
        .extra_headers]
      | map(select(type=="object")) | .[]
      | to_entries[]
      | select((.key | test("[[:cntrl:]]"))
               or ((.value | type) != "string"
                   and ((.value | type) != "array"
                        or (any(.value[]?; type != "string"))))
               or ((.value | if type=="array" then .[] else . end)
                   | test("[[:cntrl:]]"))))' \
        "${file}" >/dev/null 2>&1; then
        printf '错误: outbound JSON 的 headers 键/值含控制字符（CRLF 等）或值不是字符串/字符串数组，已拒绝。\n' >&2
        return 1
    fi
    # obfs gecko 包大小与 transport 类型格式（未知值不透传
    # 给内核启动失败）。
    if jq -e '(.obfs|type=="object") and (.obfs.type == "gecko") and (
        ((.obfs|has("min_packet_size"))
         and ((.obfs.min_packet_size|type!="number")
              or (.obfs.min_packet_size != (.obfs.min_packet_size|floor))
              or (.obfs.min_packet_size < 1)
              or (.obfs.min_packet_size > 2048)))
        or ((.obfs|has("max_packet_size"))
         and ((.obfs.max_packet_size|type!="number")
              or (.obfs.max_packet_size != (.obfs.max_packet_size|floor))
              or (.obfs.max_packet_size < 1)
              or (.obfs.max_packet_size > 2048)))
        or ((.obfs|has("min_packet_size")) and (.obfs|has("max_packet_size"))
            and (.obfs.min_packet_size > .obfs.max_packet_size)))' \
        "${file}" >/dev/null 2>&1; then
        printf '错误: outbound JSON 的 obfs gecko min/max_packet_size 不合法（须整数且 1<=min<=max<=2048）。\n' >&2
        return 1
    fi
    local ob_transport
    ob_transport="$(jq -r 'if (.transport|type)=="object" then (.transport.type // "") else "" end' "${file}")"
    case "${ob_transport}" in
        ''|http|ws|quic|grpc|httpupgrade) ;;
        *) printf '错误: outbound JSON 的 transport.type 不受 sing-box 支持: %s。\n' \
               "${ob_transport}" >&2; return 1 ;;
    esac
    local dangers
    dangers="$(outbound_json_dangers "${file}")"
    [ -z "${dangers}" ] || confirm_outbound_dangers "${file}" "${dangers}" \
        || return 1
    VALIDATED_OUTBOUND_TYPE="${otype}"
    printf '%s' "${otype}"
}

outbound_udp_note() {
    case "$1" in
        shadowsocks|anytls|hysteria2|hysteria|tuic|wireguard)
            printf 'UDP 原生支持' ;;
        socks) printf 'UDP 需中转端支持 UDP ASSOCIATE，Hy2 经此出站可能不通' ;;
        vless|vmess) printf 'UDP 需 UoT 支持，Hy2 经此出站可能不通' ;;
        *) printf 'UDP 支持取决于出站协议，Hy2 经此出站请实测' ;;
    esac
}

outbound_endpoint_display() {
    # $1 outbound JSON 文件。输出打码的 host:port 展示串：
    # wireguard 无顶层 server/server_port，取 peers[0] 的
    # address/port（多 peer 附注个数），其余类型取顶层字段。
    local file="$1" otype host port peers
    otype="$(jq -r '.type // ""' "${file}" 2>/dev/null || true)"
    if [ "${otype}" = "wireguard" ]; then
        host="$(jq -r '.peers[0].address // ""' "${file}" 2>/dev/null || true)"
        port="$(jq -r '.peers[0].port // ""' "${file}" 2>/dev/null || true)"
        peers="$(jq -r '(.peers // []) | length' "${file}" 2>/dev/null || true)"
        printf '%s:%s' "$(mask_host "${host}")" "${port}"
        case "${peers}" in ''|*[!0-9]*|0|1) ;; *)
            printf '（共 %s 个 peer）' "${peers}" ;;
        esac
    else
        host="$(jq -r '.server // ""' "${file}" 2>/dev/null || true)"
        port="$(jq -r '.server_port // ""' "${file}" 2>/dev/null || true)"
        printf '%s:%s' "$(mask_host "${host}")" "${port}"
    fi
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
    if [ -n "${name}" ] && ! utf8_valid "${name}"; then
        printf '警告: 链接名称含非法 UTF-8 字节，清洗出站名时已替换为连字符。\n' >&2
    fi
    name="$(printf '%s' "${name}" | tr -c 'A-Za-z0-9_-' '-' \
        | sed -e 's/-\{2,\}/-/g' -e 's/^[-_]*//' -e 's/[-_]*$//')"
    name="${name:0:32}"
    name="$(printf '%s' "${name}" | sed -e 's/[-_]*$//')"
    # 保留名（含 reject、任意大小写）加后缀，与
    # validate_outbound_name 同口径，清洗结果必合法。
    case "$(printf '%s' "${name}" | tr 'A-Z' 'a-z')" in
        direct|proxy|warp|reject) name="${name}-relay" ;;
    esac
    printf '%s' "${name}"
}


query_param() {
    # $1 query 串；其余参数为候选键名（键名大小写不敏感，
    # 逐个试）。输出第一个命中的值（URL 解码）；无命中空。
    # 重复键/别名冲突由 validate_link_query 在解析前拒绝，
    # 这里不做静默取舍。
    local query="$1"; shift
    local pair key value want key_l want_l
    local IFS='&'
    # shellcheck disable=SC2206
    local pairs=(${query})
    unset IFS
    for want in "$@"; do
        want_l="$(printf '%s' "${want}" | tr 'A-Z' 'a-z')"
        for pair in "${pairs[@]}"; do
            key="$(url_decode "${pair%%=*}")"
            key_l="$(printf '%s' "${key}" | tr 'A-Z' 'a-z')"
            if [ "${key_l}" = "${want_l}" ]; then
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

query_has_param() {
    # $1 query 串 $2 键名（大小写不敏感）：键存在（含空值）
    # 返回 0。plugin= 这类空值也要检出，不能只看值非空。
    local query="$1" want_l pair key_l
    want_l="$(printf '%s' "$2" | tr 'A-Z' 'a-z')"
    local IFS='&'
    # shellcheck disable=SC2206
    local pairs=(${query})
    unset IFS
    for pair in "${pairs[@]}"; do
        [ -n "${pair}" ] || continue
        key_l="$(url_decode "${pair%%=*}" | tr 'A-Z' 'a-z')"
        [ "${key_l}" = "${want_l}" ] && return 0
    done
    return 1
}

validate_link_query() {
    # $1 query 串 $2 scheme。解析前校验：重复键（大小写
    # 不敏感）明确报错不静默取一；别名键（sni/serverName
    # 等）同时出现且值冲突报错；未知关键参数（mport 端口
    # 跳跃、spx Reality spiderX、pqv、ech 等本脚本不支持
    # 且会改变连接语义的）明示警告已忽略，不静默降级。
    local query="$1" scheme="$2"
    [ -n "${query}" ] || return 0
    local pair key key_l value canon seen_keys=" " seen_alias=" "
    local IFS='&'
    # shellcheck disable=SC2206
    local pairs=(${query})
    unset IFS
    for pair in "${pairs[@]}"; do
        [ -n "${pair}" ] || continue
        key="$(url_decode "${pair%%=*}")"
        key_l="$(printf '%s' "${key}" | tr 'A-Z' 'a-z')"
        case "${pair}" in
            *=*) value="$(url_decode "${pair#*=}")" ;;
            *) value="" ;;
        esac
        case "${seen_keys}" in
            *" ${key_l} "*)
                printf '%s:// 链接 query 参数 %s 重复出现，已拒绝（不静默取其一）。\n' \
                    "${scheme}" "${key}" >&2
                return 1 ;;
        esac
        seen_keys="${seen_keys}${key_l} "
        case "${key_l}" in
            sni|peer|servername|server_name) canon="sni" ;;
            fp|fingerprint) canon="fp" ;;
            type|network) canon="type" ;;
            servicename|service_name) canon="service_name" ;;
            pbk|publickey) canon="pbk" ;;
            sid|shortid) canon="sid" ;;
            insecure|allowinsecure|allow_insecure) canon="insecure" ;;
            obfs-password|obfs_password|obfspassword) canon="obfs-password" ;;
            minpacketsize|obfs-min-packet-size|min_packet_size)
                canon="min_packet_size" ;;
            maxpacketsize|obfs-max-packet-size|max_packet_size)
                canon="max_packet_size" ;;
            congestion_control|congestion-control|congestioncontrol)
                canon="congestion_control" ;;
            udp_relay_mode|udp-relay-mode|udprelaymode)
                canon="udp_relay_mode" ;;
            pinsha256|pin_sha256) canon="pinsha256" ;;
            *) canon="" ;;
        esac
        if [ -n "${canon}" ]; then
            case "${seen_alias}" in
                *" ${canon}="*)
                    local prev="${seen_alias##* ${canon}=}"
                    prev="${prev%% *}"
                    if [ "$(b64_decode "${prev}")" != "${value}" ]; then
                        printf '%s:// 链接 query 别名参数 %s 与同义键值冲突，已拒绝（不静默取其一）。\n' \
                            "${scheme}" "${key}" >&2
                        return 1
                    fi
                    ;;
                *)
                    seen_alias="${seen_alias}${canon}=$(b64_encode "${value}") "
                    ;;
            esac
        fi
        case "${key_l}" in
            mport|spx|pqv|ech|pcs)
                printf '警告: %s:// 链接参数 %s 本脚本不支持，已忽略，实际连接可能与链接预期不同（如端口跳跃/Reality spiderX 未生效）。\n\n' \
                    "${scheme}" "${key}" >&2
                ;;
        esac
    done
    return 0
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
    # 只剥 ?query 不剥 /：标准 base64 本身可含 /，按 / 截断
    # 会把合法 vmess 链接截坏。末尾多余 /（路径式写法）时
    # 全串解码失败再回退剥尾斜杠重试。
    payload="${payload%%\?*}"
    json="$(b64url_decode "${payload}")" || json=""
    if [ -z "${json}" ]; then
        local trimmed="${payload}"
        while case "${trimmed}" in */) true ;; *) false ;; esac; do
            trimmed="${trimmed%/}"
        done
        [ "${trimmed}" != "${payload}" ] \
            && json="$(b64url_decode "${trimmed}")" || json=""
    fi
    if [ -z "${json}" ] || ! printf '%s' "${json}" | jq -e 'type == "object"' >/dev/null 2>&1; then
        printf 'vmess:// 链接不是合法的 base64 JSON。\n' >&2; return 1
    fi
    # 字段类型严格校验：tls:true / tls:1 / net:123 等非字符串
    # 绝不静默按无 TLS/默认传输降级（降级会把加密连接变明文），
    # 当场明确报错拒绝。port/aid 允许字符串或整数数字（常见）。
    local type_err
    type_err="$(printf '%s' "${json}" | jq -r '
      [ (["add","id","net","host","path","tls","sni","fp","alpn",
          "scy","ps","type"][] as $k
         | if has($k) and (.[$k] | type != "string")
           then "\($k) 应为字符串（实际 \(.[$k] | type)）" else empty end),
        (["port","aid"][] as $k
         | if has($k) and ((.[$k] | type) != "string"
               and ((.[$k] | type) != "number"
                    or .[$k] != (.[$k] | floor)))
           then "\($k) 应为字符串或整数" else empty end),
        (if has("v") and ((.v | type) != "string"
               and (.v | type) != "number")
         then "v 应为字符串或数字" else empty end)
      ] | .[0] // ""' 2>/dev/null)"
    if [ -n "${type_err}" ]; then
        printf 'vmess:// 链接字段类型不合法: %s，已拒绝（不静默降级）。\n' \
            "${type_err}" >&2
        return 1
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
    port="$(normalize_port "${port}")"
    case "${aid}" in
        ''|*[!0-9]*)
            printf 'vmess:// 链接 aid 不合法: %s（应为非负整数）。\n' "${aid}" >&2
            return 1 ;;
    esac
    aid="$(normalize_port "${aid}")"
    case "${tls}" in
        ''|none|tls) ;;
        *)
            printf 'vmess:// 链接 tls 不合法: %s（只允许 tls/none/空，不静默按无 TLS 处理）。\n' "${tls}" >&2
            return 1 ;;
    esac
    case "${scy}" in
        auto|aes-128-gcm|chacha20-poly1305|none|zero) ;;
        *)
            printf 'vmess:// 链接 scy 不合法: %s（可选 auto/aes-128-gcm/chacha20-poly1305/none/zero）。\n' "${scy}" >&2
            return 1 ;;
    esac
    add="${add#[}"; add="${add%]}"; add="${add%.}"
    if ! validate_link_host "${add}"; then
        printf 'vmess:// 链接服务器地址不合法: %s。\n' "${add}" >&2
        return 1
    fi
    local id_norm=""
    id_norm="$(normalize_uuid "${id}")" || {
        printf 'vmess:// 链接 id 不是合法 UUID 格式。\n' >&2
        return 1
    }
    id="${id_norm}"
    if [ -n "${fp}" ]; then
        fp="$(printf '%s' "${fp}" | tr 'A-Z' 'a-z')"
        validate_utls_fp "${fp}" || {
            printf 'vmess:// 链接 fp 不合法: %s（可选 chrome/firefox/edge/safari/360/qq/ios/android/random/randomized）。\n' \
                "${fp}" >&2
            return 1
        }
    fi
    if value_has_control_chars "${host}" \
        || value_has_control_chars "${path}" \
        || value_has_control_chars "${sni}"; then
        printf 'vmess:// 链接 host/path/sni 含控制字符（CRLF 等），已拒绝。\n' >&2
        return 1
    fi
    if [ -n "${sni}" ] && ! validate_link_host "${sni%.}"; then
        printf 'vmess:// 链接 sni 不合法: %s。\n' "${sni}" >&2
        return 1
    fi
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
    SB_LINK_UUID="${id}" jq -n --arg tag "${LINK_OUTBOUND_NAME:-relay}" --arg server "${add}" \
        --argjson port "${port}" --argjson aid "${aid}" \
        --arg scy "${scy}" --argjson tls "${tls_json}" \
        --argjson transport "${transport:-null}" \
        '{type: "vmess", tag: $tag, server: $server, server_port: $port,
          uuid: $ENV.SB_LINK_UUID, security: $scy, alter_id: $aid}
         + (if $tls != null then {tls: $tls} else {} end)
         + (if $transport != null then {transport: $transport} else {} end)' \
        > "${outfile}" || return 1
    chmod 600 "${outfile}" 2>/dev/null || true
    return 0
}

LINK_OUTBOUND_NAME=""
LINK_OUTBOUND_TYPE=""

value_has_control_chars() {
    case "$1" in *[[:cntrl:]]*) return 0 ;; *) return 1 ;; esac
}

curl_proxy_config_escape() {
    # curl --config 双引号值转义（凭据只进 0600 临时配置文件，
    # 不出现在进程命令行 argv）。换行/回车/制表转字面 \n/\r/\t，
    # 值里绝不能出现真实换行把后续内容变成新的配置行。
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//$'\n'/\\n}"
    v="${v//$'\r'/\\r}"
    v="${v//$'\t'/\\t}"
    printf '%s' "${v}"
}

curl_via_proxy_ip() {
    # $1 socks|http, $2 host, $3 port, $4 user, $5 password。
    # 经代理查出口 IP，输出 IP；失败返回 1。超时有界。
    local ptype="$1" host="$2" port="$3" user="$4" pass="$5"
    local cfg url ip scheme
    case "${ptype}" in
        socks) scheme="socks5h" ;;
        http) scheme="http" ;;
        *) return 1 ;;
    esac
    # host/user/pass 任一含控制字符直接拒绝 curl 路径：
    # 换行可注入任意 curl 配置行（output 等写文件），
    # 转义只作第二道防线，不把含换行的凭据送进配置文件。
    # （含换行密码的出站仍可经 sing-box 临时客户端真连测试。）
    if value_has_control_chars "${host}" \
        || value_has_control_chars "${user}" \
        || value_has_control_chars "${pass}"; then
        return 1
    fi
    [ -n "${host}" ] && validate_port "${port}" || return 1
    port="$(normalize_port "${port}")"
    # IPv6 host 在 proxy URL 里须带方括号
    host="${host#[}"; host="${host%]}"
    case "${host}" in *:*) host="[${host}]" ;; esac
    make_tmp
    cfg="$(mktemp "${TMP_DIR}/proxy-curl.XXXXXX")" || return 1
    chmod 600 "${cfg}" || { rm -f "${cfg}"; return 1; }
    {
        printf 'proxy = "%s://%s:%s"\n' "${scheme}" \
            "$(curl_proxy_config_escape "${host}")" "${port}"
        if [ -n "${user}" ]; then
            printf 'proxy-user = "%s:%s"\n' \
                "$(curl_proxy_config_escape "${user}")" \
                "$(curl_proxy_config_escape "${pass}")"
        fi
    } > "${cfg}" || { rm -f "${cfg}"; return 1; }
    for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip="$(unset no_proxy NO_PROXY; with_progress_tty "经代理查出口 IP" \
            curl -fsS --config "${cfg}" \
            --connect-timeout 3 \
            --max-time "${SINGBOX_LITE_TEST_TIMEOUT:-8}" \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv4 "${ip}" || validate_ipv6 "${ip}"; then
            rm -f "${cfg}"
            printf '%s' "${ip}"
            return 0
        fi
    done
    rm -f "${cfg}"
    return 1
}

outbound_probe_proxy_type() {
    # $1 host, $2 port, $3 user, $4 password。裸格式无协议标识时
    # 真连探测：先 socks5 后 http，哪个能查到出口 IP 用哪个；
    # 都不通返回 1（不乱猜，调用方明确报错让用户显式写协议）。
    local host="$1" port="$2" user="$3" pass="$4"
    if curl_via_proxy_ip socks "${host}" "${port}" "${user}" "${pass}" \
            >/dev/null 2>&1; then
        printf 'socks'
        return 0
    fi
    if curl_via_proxy_ip http "${host}" "${port}" "${user}" "${pass}" \
            >/dev/null 2>&1; then
        printf 'http'
        return 0
    fi
    return 1
}

parse_bare_proxy_link() {
    # 裸格式（代理商常见写法，无 scheme）：
    #   IP:端口:用户:密码 / 用户:密码@IP:端口 / IP:端口
    # 无协议标识，真连探测 socks5/http（outbound_probe_proxy_type）；
    # 探测不出明确报错。报错不回显输入（内含密码）。
    local input="$1" outfile="$2"
    local host="" port="" user="" pass="" rest=""
    # IP:端口:用户:密码 形式且密码含 @：含 @ 会被下面
    # 用户:密码@IP:端口 分支误判（把密码尾段当 host）。
    # 判据：前两段是合法 host:端口、第三段后还有内容，
    # 且最后一个 @ 之后不像 host:端口——此时按冒号形式
    # 解析，密码保留 @ 与后续冒号原样。
    case "${input}" in
        *@*)
            local _bh="${input%%:*}" _brest="${input#*:}"
            local _bp="${_brest%%:*}" _brest2="${_brest#*:}"
            local _bafter="${input##*@}"
            case "${_brest2}" in
                *:*)
                    case "${_bafter}" in
                        *:*)
                            case "${_bafter##*:}" in
                                ''|*[!0-9]*)
                                    if validate_link_host "${_bh%.}" \
                                        && validate_port "${_bp}"; then
                                        host="${_bh}"; port="${_bp}"
                                        user="${_brest2%%:*}"
                                        pass="${_brest2#*:}"
                                    fi
                                    ;;
                            esac
                            ;;
                        *)
                            if validate_link_host "${_bh%.}" \
                                && validate_port "${_bp}"; then
                                host="${_bh}"; port="${_bp}"
                                user="${_brest2%%:*}"
                                pass="${_brest2#*:}"
                            fi
                            ;;
                    esac
                    ;;
            esac
            ;;
    esac
    if [ -n "${host}" ]; then
        : # 已按冒号形式解析，跳过下面分支
    else
    case "${input}" in
        *@*)
            local userinfo="${input%@*}" hostport="${input##*@}"
            case "${userinfo}" in
                *:*)
                    user="${userinfo%%:*}"; pass="${userinfo#*:}" ;;
                *)
                    user="${userinfo}" ;;
            esac
            case "${hostport}" in
                *:*)
                    host="${hostport%:*}"; port="${hostport##*:}" ;;
                *)
                    printf '裸格式不合法：应为 用户:密码@IP:端口。\n' >&2
                    return 1 ;;
            esac
            ;;
        *:*)
            host="${input%%:*}"; rest="${input#*:}"
            case "${rest}" in
                *:*)
                    port="${rest%%:*}"; rest="${rest#*:}"
                    case "${rest}" in
                        *:*)
                            user="${rest%%:*}"; pass="${rest#*:}" ;;
                        *)
                            printf '裸格式不合法：应为 IP:端口:用户:密码，或 IP:端口。\n' >&2
                            return 1 ;;
                    esac
                    ;;
                *)
                    port="${rest}" ;;
            esac
            ;;
        *)
            printf '不是节点链接，也不是裸格式代理（IP:端口:用户:密码 / 用户:密码@IP:端口 / IP:端口）。\n' >&2
            return 1 ;;
    esac
    fi
    host="${host%.}"
    if ! validate_link_host "${host}"; then
        printf '裸格式服务器地址不合法（应为合法 IPv4/主机名；IPv6 请用 socks5://[地址]:端口 形式）。\n' >&2
        return 1
    fi
    if ! validate_port "${port}"; then
        printf '裸格式端口不合法: %s（应为 1-65535）。\n' "${port}" >&2
        return 1
    fi
    port="$(normalize_port "${port}")"
    if [ -n "${user}" ] && [ -z "${pass}" ]; then
        printf '裸格式给了用户但密码为空；无认证请只写 IP:端口。\n' >&2
        return 1
    fi
    if value_has_control_chars "${host}" \
        || value_has_control_chars "${user}" \
        || value_has_control_chars "${pass}"; then
        printf '裸格式含控制字符，已拒绝（不真连探测）。\n' >&2
        return 1
    fi
    # 先 validate 后探测：私网/内网域名等危险目标须先经
    # 危险确认（与 outbound JSON 同一清单/确认语义），
    # 确认前绝不真连探测——否则未确认就已连上内网代理。
    # 探测用临时 JSON 只含 host/port 不含凭据；确认后把
    # 最终文件的危险清单哈希登记为已确认，后续
    # validate_outbound_json 不重复问同一危险。
    local bare_dangers="" bare_tmp=""
    make_tmp
    bare_tmp="$(mktemp "${TMP_DIR}/bare-validate.XXXXXX")" || return 1
    chmod 600 "${bare_tmp}" 2>/dev/null || true
    jq -n --arg server "${host}" --argjson port "${port}" \
        '{type: "socks", tag: "relay", server: $server,
          server_port: $port, version: "5"}' > "${bare_tmp}" \
        || { rm -f "${bare_tmp}"; return 1; }
    bare_dangers="$(outbound_json_dangers "${bare_tmp}")"
    if [ -n "${bare_dangers}" ]; then
        if ! confirm_outbound_dangers "${bare_tmp}" "${bare_dangers}" \
            "裸格式代理目标含危险字段，真连探测前须确认"; then
            rm -f "${bare_tmp}"
            printf '已取消：裸格式代理危险目标未确认，未做真连探测。\n' >&2
            return 1
        fi
    fi
    rm -f "${bare_tmp}"
    local ptype=""
    ptype="$(outbound_probe_proxy_type "${host}" "${port}" "${user}" "${pass}")" || {
        printf '裸格式探测不出是 socks5 还是 http 代理（真连 %s:%s 未查到出口 IP）；请确认地址/端口/凭据，或显式写 socks5://用户:密码@IP:端口、http://用户:密码@IP:端口。\n' \
            "$(mask_host "${host}")" "${port}" >&2
        return 1
    }
    LINK_OUTBOUND_NAME=""
    LINK_OUTBOUND_TYPE="${ptype}"
    SB_LINK_PASSWORD="${pass}" jq -n --arg type "${ptype}" \
        --arg server "${host}" --argjson port "${port}" \
        --arg username "${user}" \
        '{type: $type, tag: "relay", server: $server, server_port: $port}
         + (if $type == "socks" then {version: "5"} else {} end)
         + (if $username != "" then {username: $username} else {} end)
         + (if $ENV.SB_LINK_PASSWORD != "" then {password: $ENV.SB_LINK_PASSWORD} else {} end)' \
        > "${outfile}" || return 1
    chmod 600 "${outfile}" 2>/dev/null || true
    if [ -n "${bare_dangers}" ] \
        && [ "$(outbound_json_dangers "${outfile}")" = "${bare_dangers}" ]; then
        local bare_hash
        bare_hash="$(sha256sum "${outfile}" 2>/dev/null | awk '{print $1}')"
        if [ -n "${bare_hash}" ]; then
            case "${DANGER_CONFIRMED_HASHES}" in
                *" ${bare_hash} "*) ;;
                *) DANGER_CONFIRMED_HASHES="${DANGER_CONFIRMED_HASHES}${bare_hash} " ;;
            esac
        fi
    fi
    return 0
}

parse_outbound_link() {
    # $1 链接；$2 输出 JSON 文件路径。
    # 成功：写 JSON（tag 暂用清洗后名称或 relay，调用方再改 tag），
    #       LINK_OUTBOUND_NAME=清洗后名称（可空），LINK_OUTBOUND_TYPE=类型。
    # 失败：stderr 说明原因，返回 1。
    local link="$1" outfile="$2"
    LINK_OUTBOUND_NAME=""
    LINK_OUTBOUND_TYPE=""
    link="$(printf '%s' "${link}" | tr -d '[:space:]')"
    # %00 解码出的 NUL 在 bash 字符串里会被静默吞掉，
    # 密码/uuid 被改写后还报成功——明确拒绝，不静默改写。
    case "${link}" in
        *%00*)
            printf '链接含 %%00（NUL 字节），无法无损解析，已拒绝（密码含特殊字符请百分号编码，或改用 outbound JSON）。\n' >&2
            return 1 ;;
    esac
    local scheme rest fragment="" query="" authority userinfo="" hostport
    case "${link}" in
        *://*) ;;
        *)
            # 无 scheme：裸格式代理（IP:端口:用户:密码 等），
            # 真连探测 socks5/http；报错不回显输入（内含密码）。
            parse_bare_proxy_link "${link}" "${outfile}"
            return $?
            ;;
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
    # 只剥 ?query 不剥 /：标准 base64 本身可含 / 与 +，按 /
    # 截断会把合法旧式链接截坏；query 单独保留供 plugin
    # 等参数校验。末尾多余 / 时全串失败再回退剥尾重试。
    local ss_old_decoded=0
    if [ "${scheme}" = "ss" ]; then
        case "${rest}" in
            *@*) ;;
            *)
                local decoded ss_payload="${rest}" ss_query=""
                case "${ss_payload}" in
                    *\?*)
                        ss_query="${ss_payload#*\?}"
                        ss_payload="${ss_payload%%\?*}" ;;
                esac
                decoded="$(b64url_decode "${ss_payload}")" || decoded=""
                if [ -z "${decoded}" ]; then
                    local ss_trimmed="${ss_payload}"
                    while case "${ss_trimmed}" in */) true ;; *) false ;; esac; do
                        ss_trimmed="${ss_trimmed%/}"
                    done
                    [ "${ss_trimmed}" != "${ss_payload}" ] \
                        && decoded="$(b64url_decode "${ss_trimmed}")" \
                        || decoded=""
                fi
                case "${decoded}" in
                    *@*)
                        # 解码后密码可含 ?/ 等字符，不能再走
                        # 通用 query 剥离；原 query 单独赋值。
                        rest="${decoded}"
                        query="${ss_query}"
                        ss_old_decoded=1
                        ;;
                esac
                ;;
        esac
    fi
    if [ "${ss_old_decoded}" -ne 1 ]; then
        case "${rest}" in
            *\?*) query="${rest#*\?}"; rest="${rest%%\?*}" ;;
        esac
    fi
    validate_link_query "${query}" "${scheme}" || return 1
    if [ "${scheme}" = "ss" ]; then
        # SIP002 userinfo 标准 base64 也可含 /：authority
        # 不能按首个 / 截断，须以最后一个 @ 分 userinfo 与
        # host:port，host:port 后的 /path 再剥。
        case "${rest}" in
            *@*)
                userinfo="${rest%@*}"
                hostport="${rest##*@}"
                hostport="${hostport%%/*}"
                authority="${userinfo}@${hostport}"
                ;;
            *) authority="${rest%%/*}" ;;
        esac
    else
        authority="${rest%%/*}"
    fi
    if [ "${scheme}" = "ss" ] && query_has_param "${query}" plugin; then
        printf 'ss:// 链接带 plugin 参数（SIP003 插件），sing-box shadowsocks 出站不支持插件，已拒绝。请去掉 plugin 或改用 outbound JSON。\n' >&2
        return 1
    fi
    case "${authority}" in
        *@*)
            userinfo="${authority%@*}"
            hostport="${authority##*@}" ;;
        *)
            hostport="${authority}" ;;
    esac
    # 密码含未编码 # ? / 时链接已被截断：fragment/query/
    # path 里出现 @host:port 形态，或本应有 userinfo 的
    # 协议 authority 里没有 @ 而截断段里有，就是截断
    # 痕迹。明确报错指出编码问题，不报误导性的「缺少
    # 密码/地址不合法」。合法链接名称含 @（如 name@x、
    # 默认端口无 :port）不误拒：只认 @...:数字 形态。
    if [ "${ss_old_decoded}" -ne 1 ]; then
        local _trunc=0
        local _re_frag='@[^@]*:[0-9]+$' _re_query='@[^@&]*:[0-9]+(&|$)'
        local _re_path='/[^/]*@[^@/]*:[0-9]+$'
        if [[ "${fragment}" =~ ${_re_frag} ]] \
            || [[ "${query}" =~ ${_re_query} ]] \
            || [[ "${rest}" =~ ${_re_path} ]]; then
            _trunc=1
        fi
        if [ -z "${userinfo}" ]; then
            case "${scheme}" in
                trojan|hysteria2|hy2|anytls|vless|tuic|ss)
                    case "${fragment}${query}" in
                        *@*) _trunc=1 ;;
                    esac
                    case "${rest}" in */*@*) _trunc=1 ;; esac
                    ;;
            esac
        fi
        if [ "${_trunc}" -eq 1 ]; then
            printf '%s:// 链接疑似密码含未编码的 #、? 或 /，已被截断无法可靠解析，已拒绝。请把密码中的 # 编码为 %%23、? 编码为 %%3F、/ 编码为 %%2F 后重试，或改用 outbound JSON。\n' \
                "${scheme}" >&2
            return 1
        fi
    fi
    # userinfo 解码后含控制字符（%%0A 等）同样拒绝：
    # 静默保留会把改写过的密码写进配置。
    if [ -n "${userinfo}" ] \
        && value_has_control_chars "$(url_decode "${userinfo}")"; then
        printf '%s:// 链接 userinfo（用户/密码/uuid）含控制字符，已拒绝（不静默改写凭据）。\n' \
            "${scheme}" >&2
        return 1
    fi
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
    host="${host%.}"
    if ! validate_link_host "${host}"; then
        printf '链接服务器地址不合法: %s（应为合法 IPv4/IPv6/主机名）。\n' "${host}" >&2
        return 1
    fi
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
    # 前导零规范化（:0443 -> 443）：所有链接类型统一在此处理，
    # 否则含前导零的端口进 jq --argjson 是非法 JSON 数字。
    port="$(normalize_port "${port}")"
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
            method="$(printf '%s' "${method}" | tr 'A-Z' 'a-z')"
            validate_ss_method "${method}" || {
                printf 'ss:// 链接加密方式不受 sing-box 支持: %s（可选 aes-128-gcm/aes-192-gcm/aes-256-gcm/chacha20-ietf-poly1305/xchacha20-ietf-poly1305/2022-blake3-aes-128-gcm/2022-blake3-aes-256-gcm/2022-blake3-chacha20-poly1305/none）。\n' \
                    "${method}" >&2
                return 1
            }
            LINK_OUTBOUND_TYPE="shadowsocks"
            SB_LINK_PASSWORD="${password}" jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg method "${method}" \
                '{type: "shadowsocks", tag: $tag, server: $server,
                  server_port: $port, method: $method, password: $ENV.SB_LINK_PASSWORD}' \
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
            SB_LINK_PASSWORD="${password}" jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg username "${username}" \
                '{type: "socks", tag: $tag, server: $server,
                  server_port: $port, version: "5"}
                 + (if $username != "" then {username: $username} else {} end)
                 + (if $ENV.SB_LINK_PASSWORD != "" then {password: $ENV.SB_LINK_PASSWORD} else {} end)' \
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
            SB_LINK_PASSWORD="${password}" jq -n --arg tag "${tag}" --arg server "${host}" \
                --argjson port "${port}" --arg username "${username}" \
                --argjson tls "$([ "${scheme}" = "https" ] && printf 'true' || printf 'false')" \
                '{type: "http", tag: $tag, server: $server,
                  server_port: $port}
                 + (if $username != "" then {username: $username} else {} end)
                 + (if $ENV.SB_LINK_PASSWORD != "" then {password: $ENV.SB_LINK_PASSWORD} else {} end)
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
            local insecure_raw
            insecure_raw="$(query_param "${query}" insecure allowInsecure allow_insecure)"
            if [ -n "${insecure_raw}" ]; then
                if link_truthy "${insecure_raw}"; then
                    q_insecure=1
                else
                    case "$(printf '%s' "${insecure_raw}" | tr 'A-Z' 'a-z')" in
                        0|false|no) ;;
                        *)
                            printf '%s:// insecure 参数不合法: %s（只允许 1/0/true/false，不静默忽略）。\n' \
                                "${scheme}" "${insecure_raw}" >&2
                            return 1 ;;
                    esac
                fi
            fi
            # trojan/hy2/tuic/anytls 本身即 TLS：security=none 等
            # 与协议矛盾的值不静默忽略（会误以为明文或降级）。
            case "${scheme}" in
                trojan|hysteria2|hy2|tuic)
                    case "${q_security}" in
                        ''|tls) ;;
                        *)
                            printf '%s:// 不支持的 security: %s（该协议固定 TLS）。\n' \
                                "${scheme}" "${q_security}" >&2
                            return 1 ;;
                    esac
                    ;;
                anytls)
                    # AnyTLS 可走普通 TLS，也可套 Reality
                    # （security=reality+pbk/sid，本脚本杂交链接）。
                    case "${q_security}" in
                        ''|tls|reality) ;;
                        *)
                            printf 'anytls:// 不支持的 security: %s（可选 tls/reality）。\n' \
                                "${q_security}" >&2
                            return 1 ;;
                    esac
                    ;;
            esac
            [ -n "${q_sni}" ] || q_sni="${q_host}"
            # fp/pbk/sid 格式与 headers 相关字段 CRLF 校验
            # （与 outbound JSON 同强度，不静默透传给内核）。
            if [ -n "${q_fp}" ]; then
                q_fp="$(printf '%s' "${q_fp}" | tr 'A-Z' 'a-z')"
                validate_utls_fp "${q_fp}" || {
                    printf '%s:// fp 不合法: %s（可选 chrome/firefox/edge/safari/360/qq/ios/android/random/randomized）。\n' \
                        "${scheme}" "${q_fp}" >&2
                    return 1
                }
            fi
            if [ -n "${q_pbk}" ] && ! validate_reality_pbk "${q_pbk}"; then
                printf '%s:// pbk 不是合法 Reality 公钥（32 字节 base64url，43 字符）。\n' \
                    "${scheme}" >&2
                return 1
            fi
            if ! validate_reality_sid "${q_sid}"; then
                printf '%s:// sid 不合法: %s（应为偶数位十六进制、至多 16 位，可空）。\n' \
                    "${scheme}" "${q_sid}" >&2
                return 1
            fi
            q_sid="$(printf '%s' "${q_sid}" | tr 'A-Z' 'a-z')"
            if value_has_control_chars "${q_host}" \
                || value_has_control_chars "${q_path}" \
                || value_has_control_chars "${q_sni}" \
                || value_has_control_chars "${q_svc}" \
                || value_has_control_chars "${q_alpn}"; then
                printf '%s:// host/path/sni/serviceName/alpn 含控制字符（CRLF 等），已拒绝。\n' \
                    "${scheme}" >&2
                return 1
            fi
            if [ -n "${q_sni}" ] && ! validate_link_host "${q_sni%.}"; then
                printf '%s:// sni 不合法: %s。\n' "${scheme}" "${q_sni}" >&2
                return 1
            fi
            case "${q_alpn}" in
                *[!A-Za-z0-9.,/_-]*)
                    printf '%s:// alpn 不合法: %s。\n' "${scheme}" "${q_alpn}" >&2
                    return 1 ;;
            esac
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
                    if [ "${q_security}" != "reality" ] \
                        && { [ -n "${q_pbk}" ] || [ -n "${q_sid}" ]; }; then
                        printf 'vless:// 带 pbk/sid 但 security 不是 reality，已拒绝（不静默忽略 Reality 参数）。\n' >&2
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
                    case "${q_flow}" in
                        ''|xtls-rprx-vision) ;;
                        xtls-rprx-vision-udp443)
                            # 部分第三方面板/订阅导出此变体，sing-box
                            # 只认 xtls-rprx-vision，映射后接受导入。
                            q_flow="xtls-rprx-vision" ;;
                        *)
                            printf 'vless:// 不支持的 flow: %s（仅 xtls-rprx-vision）。\n' "${q_flow}" >&2
                            return 1 ;;
                    esac
                    local uuid
                    uuid="$(url_decode "${userinfo}")"
                    [ -n "${uuid}" ] || { printf 'vless:// 链接缺少 uuid。\n' >&2; return 1; }
                    uuid="$(normalize_uuid "${uuid}")" || {
                        printf 'vless:// 链接 uuid 不是合法 UUID 格式。\n' >&2
                        return 1
                    }
                    LINK_OUTBOUND_TYPE="vless"
                    SB_LINK_UUID="${uuid}" jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" \
                        --arg flow "${q_flow}" --argjson tls "${tls_json}" \
                        --argjson transport "${transport:-null}" \
                        '{type: "vless", tag: $tag, server: $server,
                          server_port: $port, uuid: $ENV.SB_LINK_UUID}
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
                    SB_LINK_PASSWORD="${password}" jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" \
                        --argjson tls "${tls_json}" \
                        --argjson transport "${transport:-null}" \
                        '{type: "trojan", tag: $tag, server: $server,
                          server_port: $port, password: $ENV.SB_LINK_PASSWORD, tls: $tls}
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
                    if [ -z "${obfs}" ] && [ -n "${obfs_pw}" ]; then
                        printf 'hysteria2:// 带 obfs-password 但缺 obfs 类型，已拒绝（不静默忽略）。\n' >&2
                        return 1
                    fi
                    if [ -n "${obfs}" ] && [ -z "${obfs_pw}" ]; then
                        printf 'hysteria2:// obfs=%s 缺少 obfs-password。\n' "${obfs}" >&2
                        return 1
                    fi
                    if [ -n "${obfs}" ] && [ "${obfs}" != "salamander" ] \
                        && [ "${obfs}" != "gecko" ]; then
                        printf 'hysteria2:// 不支持的 obfs: %s（仅 salamander/gecko）。\n' "${obfs}" >&2
                        return 1
                    fi
                    local obfs_min obfs_max
                    obfs_min="$(query_param "${query}" minPacketSize obfs-min-packet-size min_packet_size)"
                    obfs_max="$(query_param "${query}" maxPacketSize obfs-max-packet-size max_packet_size)"
                    if [ "${obfs}" = "gecko" ]; then
                        case "${obfs_min}${obfs_max}" in
                            *[!0-9]*)
                                printf 'hysteria2:// gecko 包大小不合法: min=%s max=%s。\n' "${obfs_min}" "${obfs_max}" >&2
                                return 1 ;;
                        esac
                        if [ -n "${obfs_min}" ] || [ -n "${obfs_max}" ]; then
                            if [ -z "${obfs_min}" ] || [ -z "${obfs_max}" ] \
                                || [ "${obfs_min}" -lt 1 ] \
                                || [ "${obfs_min}" -gt "${obfs_max}" ] \
                                || [ "${obfs_max}" -gt 2048 ]; then
                                printf 'hysteria2:// gecko 包大小范围不合法: min=%s max=%s（须 1<=min<=max<=2048）。\n' "${obfs_min}" "${obfs_max}" >&2
                                return 1
                            fi
                        fi
                    elif [ -n "${obfs_min}" ] || [ -n "${obfs_max}" ]; then
                        printf 'hysteria2:// minPacketSize/maxPacketSize 只适用于 obfs=gecko，已拒绝（不静默忽略）。\n' >&2
                        return 1
                    fi
                    tls_json="$(build_tls_json "${q_sni}" "" "${q_alpn}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="hysteria2"
                    SB_LINK_PASSWORD="${password}" SB_LINK_OBFS_PW="${obfs_pw}" \
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" \
                        --arg obfs "${obfs}" \
                        --arg obfs_min "${obfs_min}" --arg obfs_max "${obfs_max}" \
                        --argjson tls "${tls_json}" \
                        '{type: "hysteria2", tag: $tag, server: $server,
                          server_port: $port, password: $ENV.SB_LINK_PASSWORD, tls: $tls}
                         + (if $obfs != "" then {obfs: ({type: $obfs, password: $ENV.SB_LINK_OBFS_PW}
                             + (if $obfs_min != "" then {min_packet_size: ($obfs_min | tonumber),
                                 max_packet_size: ($obfs_max | tonumber)} else {} end))} else {} end)' \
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
                    uuid="$(normalize_uuid "${uuid}")" || {
                        printf 'tuic:// 链接 uuid 不是合法 UUID 格式。\n' >&2
                        return 1
                    }
                    cc="$(query_param "${query}" congestion_control congestion-control congestionControl)"
                    urm="$(query_param "${query}" udp_relay_mode udp-relay-mode udpRelayMode)"
                    case "${cc}" in
                        ''|cubic|new_reno|bbr) ;;
                        *) printf 'tuic:// congestion_control 不合法: %s。\n' "${cc}" >&2; return 1 ;;
                    esac
                    case "${urm}" in
                        ''|native|quic) ;;
                        *) printf 'tuic:// udp_relay_mode 不合法: %s。\n' "${urm}" >&2; return 1 ;;
                    esac
                    tls_json="$(build_tls_json "${q_sni}" "" "${q_alpn:-h3}" "${q_insecure}" "" "")"
                    LINK_OUTBOUND_TYPE="tuic"
                    SB_LINK_UUID="${uuid}" SB_LINK_PASSWORD="${password}" \
                    jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" --arg cc "${cc}" \
                        --arg urm "${urm}" --argjson tls "${tls_json}" \
                        '{type: "tuic", tag: $tag, server: $server,
                          server_port: $port, uuid: $ENV.SB_LINK_UUID, password: $ENV.SB_LINK_PASSWORD,
                          tls: $tls}
                         + (if $cc != "" then {congestion_control: $cc} else {} end)
                         + (if $urm != "" then {udp_relay_mode: $urm} else {} end)' \
                        > "${outfile}" || return 1
                    ;;
                anytls)
                    local password
                    password="$(url_decode "${userinfo}")"
                    [ -n "${password}" ] || { printf 'anytls:// 链接缺少密码。\n' >&2; return 1; }
                    if [ "${q_security}" = "reality" ]; then
                        if [ -z "${q_pbk}" ]; then
                            printf 'anytls:// Reality 链接缺少 pbk（公钥）。\n' >&2
                            return 1
                        fi
                        [ -n "${q_sni}" ] || q_sni="${host}"
                        tls_json="$(build_tls_json "${q_sni}" "${q_fp:-chrome}" "${q_alpn}" 0 "${q_pbk}" "${q_sid}")"
                    else
                        if [ -n "${q_pbk}" ] || [ -n "${q_sid}" ]; then
                            printf 'anytls:// 带 pbk/sid 但 security 不是 reality，已拒绝（不静默忽略 Reality 参数）。\n' >&2
                            return 1
                        fi
                        tls_json="$(build_tls_json "${q_sni}" "${q_fp}" "${q_alpn}" "${q_insecure}" "" "")"
                    fi
                    LINK_OUTBOUND_TYPE="anytls"
                    SB_LINK_PASSWORD="${password}" jq -n --arg tag "${tag}" --arg server "${host}" \
                        --argjson port "${port}" \
                        --argjson tls "${tls_json}" \
                        '{type: "anytls", tag: $tag, server: $server,
                          server_port: $port, password: $ENV.SB_LINK_PASSWORD, tls: $tls}' \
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
            CDN_PREFIX|TUNNEL_PREFIX|TUNNEL_NAME|CAMO_DOMAIN|CDN_DOMAIN|TUNNEL_DOMAIN|TUNNEL_ZONE_NAME|FEATURES|SINGBOX_PORT|\
            NODE_PORT|ANYTLS_PORT|CDN_ORIGIN_PORT|CDN_PREFERRED_DOMAIN|REALITY_DOMAIN|\
            REALITY_TARGET|REALITY_INNER|PUBLIC_IPV4|PUBLIC_IPV6|NODE_NAME_PREFIX|SS_PORT|\
            SS_ALLOW_IP|HY2_OBFS|HY2_OBFS_TYPE|ACME_EMAIL|FIREWALL_AUTO|\
            WARP_MODE|WARP_DOMAINS)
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
    local tunnel_zone="${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}"
    if [ -z "${CFG_TUNNEL_DOMAIN}" ] && [ -n "${CFG_TUNNEL_PREFIX}" ] && [ -n "${tunnel_zone}" ]; then
        CFG_TUNNEL_DOMAIN="$(join_domain "${CFG_TUNNEL_PREFIX}" "${tunnel_zone}")"
    fi
    local camo_zone="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
    if [ -z "${CFG_CAMO_DOMAIN}" ] && [ -n "${CFG_CAMO_PREFIX}" ] && [ -n "${camo_zone}" ]; then
        CFG_CAMO_DOMAIN="$(join_domain "${CFG_CAMO_PREFIX}" "${camo_zone}")"
    fi
    [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_CAMO_ZONE}"
    # 无伪装站形态（一/二档）不填伪装 zone，避免状态残留
    # 误判分主域名；camo 启用或保留伪装域名时才补齐。
    if feature_enabled camo || [ -n "${CFG_CAMO_DOMAIN}" ]; then
        [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
    fi
    # 分主域名标志与 separate_camo_zone 同口径：camo 未启用时
    # 保留的旧伪装 zone 不算分主域名（状态文件不误记）。
    if separate_camo_zone; then
        CFG_SEPARATE_CAMO_ZONE=1
    else
        CFG_SEPARATE_CAMO_ZONE=0
    fi
}

validate_cfg_domains() {
    # $1=skip-ports：交互安装域名收集阶段端口尚未生成（AnyTLS
    # 随机端口在 collect_install_ports 才抽），只验域名不验端口；
    # 端口定完后 install_probe_and_dns_check 等无参调用仍严格校验。
    local d
    for d in "${CFG_CAMO_DOMAIN}" "${CFG_CDN_DOMAIN}" "${CFG_TUNNEL_DOMAIN}"; do
        [ -n "${d}" ] || continue
        validate_hostname "${d}" || die "域名不合法: ${d}"
    done
    if [ -n "${CFG_CAMO_DOMAIN}" ] && [ "${CFG_CAMO_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; then
        die "伪装域名与 CDN 域名不能相同: ${CFG_CAMO_DOMAIN}"
    fi
    if [ -n "${CFG_TUNNEL_DOMAIN}" ] && { [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CAMO_DOMAIN}" ] || [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; }; then
        die "Tunnel 域名不能与伪装/CDN 域名相同: ${CFG_TUNNEL_DOMAIN}"
    fi
    if needs_cf; then
        # 二/三档（CDN/Tunnel/AnyTLS/Hy2/伪装站）才需要
        # Cloudflare 域名；一档 reality/ss2022 免域名不查。
        [ -n "${CFG_TOKEN}" ] \
            || die "所选协议需要 Cloudflare 域名，缺少 CLOUDFLARE_TOKEN，无法继续。Token 权限需 Zone Read + Zone DNS Edit（CDN 另需 Origin Rules Edit，Tunnel 另需 Account Cloudflare Tunnel Edit；Zone Settings Edit 与 Cache Rules Edit 可选，缺了只提示手动设置）。"
        validate_cf_token "${CFG_TOKEN}" \
            || die "CLOUDFLARE_TOKEN 含非法字符（只允许字母/数字/._~-），请检查是否复制完整。"
        if needs_cf_cert; then
            [ -n "${CFG_ZONE}" ] || die "缺少 ZONE_NAME（主域名，如 example.com；伪装分主域名时另给 CAMO_ZONE_NAME）。"
            validate_hostname "${CFG_ZONE}" || die "ZONE_NAME 不合法: ${CFG_ZONE}"
        elif feature_enabled tunnel; then
            [ -n "${CFG_TUNNEL_ZONE}" ] \
                || CFG_TUNNEL_ZONE="${CFG_ZONE}"
            [ -n "${CFG_TUNNEL_ZONE}" ] \
                || die "缺少 ZONE_NAME 或 TUNNEL_ZONE_NAME（Tunnel 域名所在主域名，如 example.com）。"
            validate_hostname "${CFG_TUNNEL_ZONE}" \
                || die "TUNNEL_ZONE_NAME 不合法: ${CFG_TUNNEL_ZONE}"
            [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_TUNNEL_ZONE}"
        fi
    fi
    if feature_enabled anytls && [ "${1:-}" != "skip-ports" ]; then
        validate_port "${CFG_ANYTLS_PORT}" \
            || die "AnyTLS 端口不合法: ${CFG_ANYTLS_PORT}（应为 1-65535）。"
    fi
    if feature_enabled cdn; then
        [ -n "${CFG_CDN_DOMAIN}" ] \
            || die "cdn 需要 CDN 域名：给 CDN_PREFIX（如 cdn）或 CDN_DOMAIN。"
        domain_in_zone "${CFG_CDN_DOMAIN}" "${CFG_ZONE}" \
            || die "CDN 域名 (${CFG_CDN_DOMAIN}) 不在主域名 (${CFG_ZONE}) 之下。"
    fi
    if feature_enabled tunnel; then
        validate_tunnel_name "${CFG_TUNNEL_NAME:-singbox-lite}" \
            || die "Tunnel 名称不合法: ${CFG_TUNNEL_NAME}（1-64 位字母/数字/连字符/下划线/点，字母或数字开头）"
        [ -n "${CFG_TUNNEL_DOMAIN}" ] || die "tunnel 需要 Tunnel 域名：给 TUNNEL_PREFIX 或 TUNNEL_DOMAIN。"
        [ -n "${CFG_TUNNEL_ZONE}" ] || CFG_TUNNEL_ZONE="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
        domain_in_zone "${CFG_TUNNEL_DOMAIN}" "${CFG_TUNNEL_ZONE}" || die "Tunnel 域名 (${CFG_TUNNEL_DOMAIN}) 不在 Tunnel 主域名 (${CFG_TUNNEL_ZONE}) 之下。"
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
        case "${CFG_REALITY_INNER:-}" in
            ''|vless|anytls) ;;
            *) die "REALITY_INNER 不合法: ${CFG_REALITY_INNER}（可选 vless/anytls，默认 vless）。" ;;
        esac
    fi
    [ "${1:-}" = "skip-ports" ] || validate_port_conflicts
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
    CFG_TUNNEL_PREFIX="$(normalize_domain "$(input_value TUNNEL_PREFIX)")"
    CFG_TUNNEL_DOMAIN="$(normalize_domain "$(input_value TUNNEL_DOMAIN)")"
    CFG_TUNNEL_ZONE="$(normalize_domain "$(input_value TUNNEL_ZONE_NAME)")"
    CFG_TUNNEL_NAME="$(input_value TUNNEL_NAME)"
    CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_DOMAIN)")"
    [ -n "${CFG_REALITY_TARGET}" ] \
        || CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_TARGET)")"
    # Reality 内层：--reality-inner / REALITY_INNER，默认 vless；
    # 非法值当场报错，不静默落盘。未选 reality 时不保留残值。
    CFG_REALITY_INNER="$(printf '%s' "${CLI_REALITY_INNER:-$(input_value REALITY_INNER)}" | tr 'A-Z' 'a-z')"
    case "${CFG_REALITY_INNER}" in
        ''|vless) CFG_REALITY_INNER="vless" ;;
        anytls) ;;
        *) die "REALITY_INNER 不合法: ${CFG_REALITY_INNER}（可选 vless/anytls，默认 vless）。" ;;
    esac
    CFG_PORT="${CLI_PORT:-$(input_value SINGBOX_PORT)}"
    [ -n "${CFG_PORT}" ] || CFG_PORT="$(input_value NODE_PORT)"
    [ -n "${CFG_PORT}" ] || CFG_PORT="${DEFAULT_PORT}"
    validate_port "${CFG_PORT}" || die "主端口不合法: ${CFG_PORT}（应为 1-65535）。"
    CFG_PORT="$(normalize_port "${CFG_PORT}")"
    # AnyTLS 未给端口或给 random 时不在这里定值：等协议与
    # CDN 回源/SS2022 端口都确定后再随机，避免撞脚本已用端口。
    local anytls_spec
    anytls_spec="${CLI_ANYTLS_PORT:-$(input_value ANYTLS_PORT)}"
    case "$(printf '%s' "${anytls_spec}" | tr 'A-Z' 'a-z')" in
        ''|random) CFG_ANYTLS_PORT="" ;;
        *)
            validate_port "${anytls_spec}" \
                || die "AnyTLS 端口不合法: ${anytls_spec}（应为 1-65535，或 random）。"
            CFG_ANYTLS_PORT="$(normalize_port "${anytls_spec}")" ;;
    esac
    CFG_PUBLIC_IPV4="$(input_value PUBLIC_IPV4)"
    CFG_PUBLIC_IPV6="$(input_value PUBLIC_IPV6)"
    # 手动给定的 IP 记来源 manual：DDNS 定时器不覆盖（见 cmd_ddns）。
    [ -n "${CFG_PUBLIC_IPV4}" ] && CFG_PUBLIC_IPV4_SOURCE="manual"
    [ -n "${CFG_PUBLIC_IPV6}" ] && CFG_PUBLIC_IPV6_SOURCE="manual"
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
        if node_name_prefix_pure_separators "${prefix_raw}"; then
            die "NODE_NAME_PREFIX 不合法: ${prefix_raw}（纯分隔符不算前缀；无前缀请用 none）"
        fi
        case "$(printf '%s' "${prefix_raw}" | tr 'A-Z' 'a-z')" in
            none|'') CFG_NODE_NAME_PREFIX="" ;;
            *) CFG_NODE_NAME_PREFIX="$(normalize_node_name_prefix "${prefix_raw}")" ;;
        esac
    fi
    valid_node_name_prefix "${CFG_NODE_NAME_PREFIX}" \
        || die "NODE_NAME_PREFIX 不合法: ${CFG_NODE_NAME_PREFIX}（字母/数字/连字符/下划线，可带国旗 emoji 前缀）"
    CFG_ACME_EMAIL="$(input_value ACME_EMAIL)"
    CFG_HY2_OBFS="$(input_value HY2_OBFS)"
    [ -n "${CFG_HY2_OBFS}" ] || CFG_HY2_OBFS=1
    case "${CFG_HY2_OBFS}" in 0|1) ;; *) die "HY2_OBFS 只能是 0 或 1（默认 1 开混淆）。" ;; esac
    # 新装默认 gecko（Salamander 可选）；存量状态无类型记录时
    # 由 ensure_hy2_obfs 按现有实际配置补 Salamander，不迁移。
    CFG_HY2_OBFS_TYPE="$(printf '%s' "$(input_value HY2_OBFS_TYPE)" | tr 'A-Z' 'a-z')"
    case "${CFG_HY2_OBFS_TYPE}" in
        ''|gecko) CFG_HY2_OBFS_TYPE="gecko" ;;
        salamander|off|none)
            [ "${CFG_HY2_OBFS_TYPE}" = "salamander" ] || CFG_HY2_OBFS=0
            CFG_HY2_OBFS_TYPE="salamander" ;;
        *) die "HY2_OBFS_TYPE 不合法: ${CFG_HY2_OBFS_TYPE}（可选 gecko/salamander，默认 gecko；关混淆用 HY2_OBFS=0）。" ;;
    esac
    CFG_SS_PORT="$(input_value SS_PORT)"
    if [ -n "${CFG_SS_PORT}" ]; then
        validate_port "${CFG_SS_PORT}" || die "SS_PORT 不合法: ${CFG_SS_PORT}"
        CFG_SS_PORT="$(normalize_port "${CFG_SS_PORT}")"
    fi
    CFG_SS_ALLOW_IP="$(input_value SS_ALLOW_IP)"
    if [ -n "${CFG_SS_ALLOW_IP}" ] \
        && ! validate_ipv4 "${CFG_SS_ALLOW_IP}" \
        && ! validate_ipv6 "${CFG_SS_ALLOW_IP}"; then
        die "SS_ALLOW_IP 不合法: ${CFG_SS_ALLOW_IP}"
    fi
    local pref
    pref="$(input_value CDN_PREFERRED_DOMAIN)"
    parse_preferred_address "${pref}" \
        || die "CDN_PREFERRED_DOMAIN 不合法: ${pref}（域名/IP，可带 :端口）"
    CFG_CDN_PREFERRED_DOMAIN="${PREF_ADDR}"
    CFG_CDN_PREFERRED_PORT="${PREF_PORT}"
    # WARP 可选（默认关）：--warp / WARP_MODE = free|off。
    # v2.6.0 傻瓜版：Zero Trust 与手动 wg-quick 均已取消，
    # 只保留免费临时账号（失效 warp rebuild 重新注册）。
    local warp_mode_input
    warp_mode_input="${CLI_WARP_MODE:-$(input_value WARP_MODE)}"
    warp_mode_input="$(printf '%s' "${warp_mode_input}" | tr 'A-Z' 'a-z')"
    case "${warp_mode_input}" in
        ''|off|none|0) CFG_WARP_ENABLED=0 ;;
        zero-trust|zt|teams|manual)
            die "WARP 该模式已在 v2.6.0 取消，只保留免费临时账号：请改用 free（失效可 warp rebuild 重新注册）。" ;;
        free)
            CFG_WARP_ENABLED=1
            CFG_WARP_MODE="${warp_mode_input}"
            local warp_domains_input
            warp_domains_input="${CLI_WARP_DOMAINS:-$(input_value WARP_DOMAINS)}"
            [ -n "${warp_domains_input}" ] \
                || die "启用 WARP 需要分流域名：--warp-domains '*.example.com,example.org' 或 WARP_DOMAINS。"
            CFG_WARP_DOMAINS="$(normalize_warp_domains "${warp_domains_input}")"
            [ -n "${CFG_WARP_DOMAINS}" ] || die "WARP 分流域名为空。"
            ;;
        *) die "WARP_MODE 不合法: ${warp_mode_input}（可选 free/off，默认 off）。" ;;
    esac
    local features_input
    features_input="${WITH_FEATURES:-$(input_value FEATURES)}"
    [ -n "${features_input}" ] \
        || die "缺少要安装的节点协议：用 --with reality,anytls,hy2,cdn,tunnel,ss2022 或 FEATURES 指定（默认一个都不选，至少选一个；按最高档决定要不要域名/伪装站）。"
    CFG_FEATURES="$(normalize_install_features "${features_input}")"
    validate_feature_selection "${CFG_FEATURES}"
    feature_enabled reality || CFG_REALITY_INNER=""
    # 按档清理不相关输入，不静默落盘：一档免域名不存 CF
    # Token/域名（环境里给了也不落盘）；二档不建伪装站，
    # 伪装字段不保留。未选 cdn/tunnel 的域名残值同样清。
    if ! needs_cf; then
        CFG_TOKEN=""; CFG_ZONE=""; CFG_CAMO_ZONE=""
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""
        CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""
        CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""
        CFG_TUNNEL_ZONE=""; CFG_TUNNEL_NAME=""
        CFG_SEPARATE_CAMO_ZONE=0
    elif ! feature_enabled camo; then
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""; CFG_CAMO_ZONE=""
        CFG_SEPARATE_CAMO_ZONE=0
    fi
    if ! feature_enabled cdn; then
        CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""
    fi
    if ! feature_enabled tunnel; then
        CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""
        CFG_TUNNEL_ZONE=""; CFG_TUNNEL_NAME=""
    fi
    # tunnel-only 只给 TUNNEL_ZONE_NAME 时主域名即隧道主域名
    if feature_enabled tunnel && [ -z "${CFG_ZONE}" ] \
        && [ -n "${CFG_TUNNEL_ZONE}" ]; then
        CFG_ZONE="${CFG_TUNNEL_ZONE}"
    fi
    if feature_enabled cdn; then
        local origin_spec
        origin_spec="${CLI_CDN_ORIGIN_PORT:-$(input_value CDN_ORIGIN_PORT)}"
        CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${origin_spec}")" || return 1
    fi
    if feature_enabled anytls && [ -z "${CFG_ANYTLS_PORT}" ]; then
        CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "")" \
            || die "AnyTLS 随机端口生成失败，请用 ANYTLS_PORT 手动指定。"
        log "AnyTLS 端口随机生成: ${CFG_ANYTLS_PORT}/TCP（未给 ANYTLS_PORT；云安全组需放行 TCP ${CFG_ANYTLS_PORT}）。"
    fi
    # 非交互未给伪装前缀/完整域名时先查证书备份：给定主域名下
    # 有可复用备份就自动采用其域名作伪装域名（添加/更新 DNS+
    # 复用证书不重签），不随机生成新名字；给了 CAMO_PREFIX/
    # CAMO_DOMAIN 则尊重给定，不擅自换域名。
    if feature_enabled camo && [ -z "${CFG_CAMO_PREFIX}" ] \
        && [ -z "${CFG_CAMO_DOMAIN}" ] \
        && find_backup_camo_candidate "${CFG_CAMO_ZONE:-${CFG_ZONE}}"; then
        adopt_backup_camo_candidate "${CFG_ZONE}" 0
        log "检测到备份证书，域名 ${BACKUP_CAMO_DOMAIN}（SAN: ${BACKUP_CAMO_SANS}，到期: ${BACKUP_CAMO_ENDDATE}）；未给 CAMO_PREFIX/CAMO_DOMAIN，非交互自动采用它作伪装域名，安装时添加/更新 DNS 并复用证书不重新签发。"
    fi
    if feature_enabled cdn && [ -z "${CFG_CDN_PREFIX}" ] \
        && [ -z "${CFG_CDN_DOMAIN}" ]; then
        CFG_CDN_PREFIX="$(random_cdn_prefix "${CFG_ZONE}")"
        log "CDN 前缀随机生成: ${CFG_CDN_PREFIX}（未给 CDN_PREFIX/CDN_DOMAIN）。"
    fi
    if feature_enabled tunnel && [ -z "${CFG_TUNNEL_PREFIX}" ] && [ -z "${CFG_TUNNEL_DOMAIN}" ]; then
        CFG_TUNNEL_PREFIX="$(random_tunnel_prefix "${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}")"
        log "Tunnel 前缀随机生成: ${CFG_TUNNEL_PREFIX}（未给 TUNNEL_PREFIX/TUNNEL_DOMAIN）。"
    fi
    # 非交互未给伪装前缀/完整域名且无可用备份时：先抽伪装公司，前缀默认公司名
    # 首词小写（如 Harborlight Technologies -> harborlight），与伪装站
    # 公司名同步；给了 CAMO_PREFIX/CAMO_DOMAIN 则用给定的。
    if feature_enabled camo && [ -z "${CFG_CAMO_PREFIX}" ] \
        && [ -z "${CFG_CAMO_DOMAIN}" ]; then
        ensure_camo_identity
        CFG_CAMO_PREFIX="$(camo_company_prefix)"
        CAMO_PREFIX_AUTO=1
        log "伪装站公司 ${CFG_CAMO_COMPANY}，伪装前缀默认 ${CFG_CAMO_PREFIX}（未给 CAMO_PREFIX）。"
    fi
    local p
    for p in "${CFG_CAMO_PREFIX}" "${CFG_CDN_PREFIX}" "${CFG_TUNNEL_PREFIX}"; do
        [ -n "${p}" ] || continue
        validate_prefix "${p}" || die "子域名前缀不合法: ${p}（字母/数字/连字符/点，@ 表示主域名本身）"
    done
    derive_domains
    validate_cfg_domains
}

MANAGED_MARKER=".singbox-lite-managed"

ensure_managed_dir() {
    # 建目录并打「脚本创建」标记：回滚/卸载只对带标记的目录整体
    # rm -rf；预存且含外来文件的目录不打标记，删除时只删脚本已知
    # 文件、保留目录与外来文件。预存空目录视为脚本接管，打标记。
    local dir="$1"
    if [ ! -d "${dir}" ]; then
        # mkdir/打标记失败必须报出来：调用方在 || 上下文时
        # errexit 被抑制，吞掉会让后续写入在无目录/无标记
        # 状态下继续，回滚/卸载按外来目录处理留残留。
        mkdir -p "${dir}" || return 1
        : > "${dir}/${MANAGED_MARKER}" || return 1
        chmod 644 "${dir}/${MANAGED_MARKER}" || return 1
        return 0
    fi
    [ -e "${dir}/${MANAGED_MARKER}" ] && return 0
    if [ -z "$(ls -A "${dir}" 2>/dev/null)" ]; then
        : > "${dir}/${MANAGED_MARKER}" || return 1
        chmod 644 "${dir}/${MANAGED_MARKER}" || return 1
    fi
    return 0
}

ensure_managed_dirs() {
    local d fail=0
    for d in "${OPT_DIR}" "${OPT_DIR}/bin" "${ETC_DIR}" \
             "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" "${WEB_ROOT}" \
             "${LOG_DIR}" "${CACHE_DIR}"; do
        ensure_managed_dir "${d}" || fail=1
    done
    [ "${fail}" -eq 0 ]
}

remove_managed_dir() {
    # $1 目录，其余参数为该目录下脚本已知条目（相对路径）。
    # 带标记整体删；无标记只删已知条目，目录空了才 rmdir，
    # 有外来文件则保留并警告（预存目录不被整体 rm -rf）。
    local dir="$1"; shift
    [ -d "${dir}" ] || return 0
    # 白名单须含全部受管目录：etc/opt/web/log/cache 以 singbox-lite
    # 结尾，另有 bin、acme、outbounds、credentials 子目录与证书
    # 备份目录。漏一个（如 outbounds）卸载/回滚就会中途失败留残留。
    case "${dir}" in
        */singbox-lite|*/singbox-lite-cert-backup|*/bin|*/acme|\
        */outbounds|*/credentials) ;;
        *) warn "路径异常，拒绝删除: ${dir}"; return 1 ;;
    esac
    if [ -e "${dir}/${MANAGED_MARKER}" ]; then
        # 删除失败必须返回 1：remove_install_dirs 靠返回值
        # 汇总失败目录，吞掉会宣称卸载干净、凭据实际残留。
        rm -rf "${dir}" || return 1
        [ ! -e "${dir}" ] || return 1
        return 0
    fi
    local entry fail=0
    for entry in "$@"; do
        # 已知条目只允许单层相对名：含 / 或 .. 的一律跳过，
        # 防条目本身把删除范围扩到目录外。
        case "${entry}" in /*|*/*|*..*) continue ;; esac
        case "${entry}" in
            *'*'*|*'?'*|*'['*)
                # 意向 glob：子 shell 局部开 glob（全局 set -f）。
                # 子 shell 内逐个累计失败并以退出码传出，
                # 不能让最后一个 rm 的结果代表整批。
                ( set +f
                  gfail=0
                  for f in "${dir}"/${entry}; do
                      [ -e "${f}" ] || [ -L "${f}" ] || continue
                      rm -rf "${f}" || gfail=1
                      [ ! -e "${f}" ] || gfail=1
                  done
                  [ "${gfail}" -eq 0 ] ) || fail=1 ;;
            *) rm -rf "${dir:?}/${entry}" || fail=1
               [ ! -e "${dir}/${entry}" ] || fail=1 ;;
        esac
    done
    rm -f "${dir}/${MANAGED_MARKER}" || fail=1
    if rmdir "${dir}" 2>/dev/null; then
        [ "${fail}" -eq 0 ]
        return $?
    fi
    if [ -z "$(ls -A "${dir}" 2>/dev/null)" ]; then
        # 目录已空却删不掉（权限/占用）：是真失败，不是
        # 预存外来文件保留，须报给调用方汇总。
        warn "目录 ${dir} 已清空但删除失败，请手动检查。"
        return 1
    fi
    warn "目录 ${dir} 是预存目录且含非脚本文件，已只删除脚本文件，保留该目录与其中外来文件。"
    [ "${fail}" -eq 0 ]
}

remove_install_dirs() {
    # 回滚/卸载共用：逐目录按标记删除；子目录先按各自标记删，
    # 预存父目录里的外来子目录不被连带整体删。单个目录失败不
    # 中断其余目录（否则中途 abort 留凭据/服务用户残留且重试
    # 死循环）：全部尝试完汇总失败并返回 1，调用方继续收尾
    # （删服务用户等）后明示。
    local failures=""
    remove_managed_dir "${OPT_DIR}/bin" sing-box cloudflared \
        || failures="${failures} ${OPT_DIR}/bin"
    remove_managed_dir "${ACME_HOME}" acme.sh account.conf ca \
        dnsapi deploy notify '*_ecc' http.header acme.sh.env \
        || failures="${failures} ${ACME_HOME}"
    # bin/acme 子目录已在上面按各自白名单处理，父目录不再列
    # 它们：子目录因外来文件保留时父目录不能连带整体删。
    remove_managed_dir "${OPT_DIR}" install.sh \
        || failures="${failures} ${OPT_DIR}"
    remove_managed_dir "${OUTBOUNDS_DIR}" '*.json' \
        || failures="${failures} ${OUTBOUNDS_DIR}"
    remove_managed_dir "${CREDENTIALS_DIR}" '*.json' \
        || failures="${failures} ${CREDENTIALS_DIR}"
    remove_managed_dir "${ETC_DIR}" env env.tmp config.json nginx.conf \
        cert.pem cert.pem.tmp key.pem key.pem.tmp \
        camo-cert.pem camo-cert.pem.tmp camo-key.pem camo-key.pem.tmp \
        nodes.txt nodes.txt.tmp ddns-status renew-status renew-reload-failed \
        update-check-cache update-check-cache.tmp \
        warp.json warp.json.tmp ssl-quiet-main ssl-quiet-camo \
        cloudflared-token cloudflared-token.tmp \
        '.config.*' '.config-bak.*' \
        '.config-publish.*' '.nginx-publish.*' \
        || failures="${failures} ${ETC_DIR}"
    remove_managed_dir "${WEB_ROOT}" index.html notice.html \
        systems.html help.html 404.html login.html announcements.html \
        assets favicon.svg robots.txt \
        || failures="${failures} ${WEB_ROOT}"
    remove_managed_dir "${LOG_DIR}" 'nginx-*.log*' \
        nginx-access.log nginx-error.log \
        || failures="${failures} ${LOG_DIR}"
    remove_managed_dir "${CACHE_DIR}" client_body proxy fastcgi uwsgi scgi \
        || failures="${failures} ${CACHE_DIR}"
    if [ -n "${failures}" ]; then
        warn "以下受管目录未能删除:${failures}。请手动检查后删除（其中可能含凭据）。"
        return 1
    fi
    return 0
}

key_needs_service_user() {
    # 只有 sing-box 以服务用户直读的那把私钥（AnyTLS/Hy2 的伪装
    # 私钥）才归服务用户；CDN 私钥只有 nginx master(root) 读，
    # 保持 root，不放宽。
    { feature_enabled anytls || feature_enabled hy2; } \
        && [ "$1" = "$(camo_key_path)" ]
}

apply_key_owner() {
    # $1 私钥路径：600 + 属主（服务用户或 root，见上）。
    # 失败返回 1：吞掉会留宽权限私钥或服务用户读不到，
    # repair 还假报完成。
    [ -f "$1" ] || return 0
    local fail=0
    chmod 600 "$1" || fail=1
    if key_needs_service_user "$1"; then
        if id "${SERVICE_USER}" >/dev/null 2>&1; then
            chown "${SERVICE_USER}:${SERVICE_USER}" "$1" || fail=1
        else
            warn "服务用户 ${SERVICE_USER} 不存在，私钥 $1 属主无法设置。"
            fail=1
        fi
    else
        chown "root:root" "$1" || fail=1
    fi
    [ "${fail}" -eq 0 ]
}

nginx_worker_user() {
    # nginx.conf 写死 user www-data（Debian/Ubuntu 包的标准 worker
    # 用户）；探测不到时回退服务用户（nginx 本身也会因缺用户起不来，
    # 这里只保证缓存目录属主与 worker 一致、不误归 sing-box 用户）。
    if id www-data >/dev/null 2>&1; then
        printf 'www-data'
    else
        printf '%s' "${SERVICE_USER}"
    fi
}

ensure_service_user() {
    # 服务用户必须在任何 chown 它之前存在：全新机装 Tunnel 时
    # cf_ensure_tunnel 写 token 要 chown，旧顺序用户在 CF 副作用
    # 之后才建，全新机必失败回滚（存量机用户已存在所以没暴露）。
    # PREFIX 隔离测试不建真用户。新建时记 CREATED_USER 供回滚/
    # 卸载删除；已存在不动标记。
    [ -n "${PREFIX}" ] && return 0
    if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin \
            "${SERVICE_USER}" || return 1
        CREATED_USER=1
        CFG_USER_CREATED=1
    fi
}

ensure_dir_perms() {
    # 目录/文件权限复核（repair/变更/安装共用）：存量安装权限被
    # 手改宽后 repair 能收回来。只收紧脚本自己的目录与文件。
    local fail=0
    ensure_managed_dirs || fail=1
    ensure_etc_perms || fail=1
    chmod 755 "${OPT_DIR}" "${OPT_DIR}/bin" "${WEB_ROOT}" || fail=1
    chmod 700 "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" || fail=1
    # CACHE_DIR 是 nginx 的 client_body/proxy 等临时目录：worker
    # 以 www-data 运行，属主必须是 worker 用户（归 singboxlite 时
    # worker 写临时文件权限不足）。子目录预建并归 worker、700；
    # 父目录 755 供 master/worker 穿过。
    local cache_user cache_sub
    cache_user="$(nginx_worker_user)"
    mkdir -p "${CACHE_DIR}/client_body" "${CACHE_DIR}/proxy" \
        "${CACHE_DIR}/fastcgi" "${CACHE_DIR}/uwsgi" "${CACHE_DIR}/scgi" \
        || fail=1
    chmod 755 "${CACHE_DIR}" || fail=1
    chown "${cache_user}:${cache_user}" "${CACHE_DIR}" || fail=1
    for cache_sub in client_body proxy fastcgi uwsgi scgi; do
        chmod 700 "${CACHE_DIR}/${cache_sub}" || fail=1
        chown "${cache_user}:${cache_user}" "${CACHE_DIR}/${cache_sub}" \
            || fail=1
    done
    if [ -d "${ACME_HOME}" ]; then
        chmod 700 "${ACME_HOME}" || fail=1
    fi
    ensure_log_perms || fail=1
    local f
    for f in "${ENV_PATH}" "${NODES_PATH}" "${WARP_CRED_PATH}" \
             "${DDNS_STATUS_PATH}" "${RENEW_STATUS_PATH}" \
             "${UPDATE_CACHE_PATH}"; do
        if [ -f "${f}" ]; then
            chmod 600 "${f}" || fail=1
        fi
    done
    ( set +f; _pf=0
      for f in "${OUTBOUNDS_DIR}"/*.json "${CREDENTIALS_DIR}"/*.json; do
          if [ -e "${f}" ]; then
              chmod 600 "${f}" || _pf=1
          fi
      done
      [ "${_pf}" -eq 0 ] ) || fail=1
    if [ -f "${CONFIG_PATH}" ]; then
        chmod 600 "${CONFIG_PATH}" || fail=1
    fi
    if [ -f "${OPT_DIR}/install.sh" ]; then
        chmod 700 "${OPT_DIR}/install.sh" || fail=1
    fi
    ensure_singbox_key_perms || fail=1
    [ "${fail}" -eq 0 ]
}

ensure_etc_perms() {
    # ETC_DIR 里有状态文件（含 Token）和 sing-box 配置/证书私钥。
    # 服务用户只需穿过目录读自己的 config.json 与私钥，不能列目录：
    # root:singboxlite 710；状态文件本身 600 root，服务用户读不到。
    mkdir -p "${ETC_DIR}" || return 1
    if [ -z "${PREFIX}" ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        # chgrp 失败后 chmod 710 会让服务用户穿不过目录，
        # 不能吞：报失败让调用方（finish_change）回滚。
        chgrp "${SERVICE_USER}" "${ETC_DIR}" || return 1
        chmod 710 "${ETC_DIR}" || return 1
    else
        chmod 700 "${ETC_DIR}" || return 1
    fi
}

ensure_singbox_key_perms() {
    # AnyTLS/Hy2 由 sing-box 以 SERVICE_USER 读伪装私钥。存量安装的
    # camo-key.pem 可能是 root:root 600（旧架构只有 nginx root 读），
    # 迁移/repair 不重签证书就不会修正属主，服务会 permission denied。
    # 只放宽 sing-box 实际要读的那把；CDN 私钥（分主域名时独立的
    # key.pem）只有 nginx root 读，收回 root 属主，不过宽。
    local fail=0
    apply_key_owner "$(camo_key_path)" || fail=1
    if separate_camo_cert; then
        apply_key_owner "${KEY_PATH}" || fail=1
    fi
    [ "${fail}" -eq 0 ]
}

ensure_log_perms() {
    # nginx 日志含访问路径（CDN 秘密路径另在 location 关
    # access_log）：目录 750、日志 640，组 www-data（nginx
    # master 以 root 开日志，worker 不需要写；logrotate root 跑）。
    mkdir -p "${LOG_DIR}" || return 1
    chmod 750 "${LOG_DIR}" || return 1
    local fail=0
    if getent group www-data >/dev/null 2>&1; then
        chgrp www-data "${LOG_DIR}" || fail=1
    fi
    ( set +f; _lf=0
      for f in "${LOG_DIR}"/*.log; do
          [ -e "${f}" ] || continue
          chmod 640 "${f}" || _lf=1
          if getent group www-data >/dev/null 2>&1; then
              chgrp www-data "${f}" || _lf=1
          fi
      done
      [ "${_lf}" -eq 0 ] ) || fail=1
    [ "${fail}" -eq 0 ]
}

env_value_safe() {
    # 状态文件是 KEY=VALUE 逐行格式：值含换行/回车会注入伪造字段
    # （如公司名里塞 \nCLOUDFLARE_TOKEN=...），写前逐项拒绝。
    case "$2" in
        *$'\n'*|*$'\r'*)
            printf '状态字段 %s 含换行，已拒绝写入（防状态文件注入）。\n' "$1" >&2
            return 1 ;;
    esac
    return 0
}

state_file_value() {
    # $1 键：从现有状态文件读原始值（无文件/无键输出空）。
    # 重复键取最后一行，与 read_env_file 后行覆盖先行同
    # 口径（此前取首行，版本门与实际读入判定不一致可绕过）；
    # 行尾 CR（CRLF 状态文件）剥掉，不进值。
    [ -f "${ENV_PATH}" ] || return 0
    # 首行 BOM 先剥（与 read_env_file 同口径）：BOM 在首行
    # STATE_VERSION 前时 ^键= 匹配不到，版本门会被绕过。
    sed '1s/^\xef\xbb\xbf//' "${ENV_PATH}" \
        | sed -n "s/^$1=//p" | tail -n 1 | tr -d '\r'
}

check_state_writable() {
    # 旧脚本写新状态会丢新字段：状态版本或写状态的脚本版本
    # 比当前新时拒绝写入（读可以，写不行）。新脚本迁移子进程
    # 写旧状态不受影响（其版本更高）。
    [ -f "${ENV_PATH}" ] || return 0
    local sv ssv
    sv="$(state_file_value STATE_VERSION)"
    case "${sv}" in
        ''|*[!0-9]*) ;;
        *)
            if uint_gt "${sv}" "${STATE_VERSION}"; then
                printf '错误: 状态文件版本 %s 比当前脚本支持的 %s 新，拒绝写入以免丢字段。请用新版脚本（singbox）操作。\n' \
                    "${sv}" "${STATE_VERSION}" >&2
                return 1
            fi
            ;;
    esac
    ssv="$(state_file_value SCRIPT_VERSION)"
    if [ -n "${ssv}" ] && version_newer "${ssv}" "${SCRIPT_VERSION}"; then
        printf '错误: 状态文件由更新的脚本 %s 写入（当前 %s），拒绝写入以免丢新字段。请退出后用新版 singbox 操作。\n' \
            "${ssv}" "${SCRIPT_VERSION}" >&2
        return 1
    fi
    return 0
}

write_env_file() {
    check_state_writable || return 1
    # 损坏 b64 拒绝写回覆盖：内存标记（read_env_file 检出）
    # 或磁盘现文件任一 b64 字段不规范，都拒绝写入且旧文件
    # 原样保留——静默降级成空值写回会把凭据永久丢掉。
    # 修复状态文件或卸载（容错读）后重装才能再写。
    if [ -n "${CFG_B64_CORRUPT_FIELDS}" ]; then
        printf '错误: 状态字段 %s 的 base64 已损坏，拒绝写回覆盖以免凭据丢失。请修复 %s 中该字段，或卸载后重装。\n' \
            "${CFG_B64_CORRUPT_FIELDS}" "${ENV_PATH}" >&2
        return 1
    fi
    if [ -f "${ENV_PATH}" ]; then
        local _dline _dkey _dval _dentry _dk _dv _dd _de _ds _dn _dm
        local _dcorrupt=""
        local -A _dlast=()
        while IFS= read -r _dline || [ -n "${_dline}" ]; do
            _dline="${_dline%$'\r'}"
            _dline="${_dline#$'\357\273\277'}"
            case "${_dline}" in *=*) ;; *) continue ;; esac
            _dkey="${_dline%%=*}"; _dval="${_dline#*=}"
            # 重复键只看最后一行（与 read_env_file 同口径）：
            # 先行损坏、后行有效时不误拦写回。
            _dlast["${_dkey}"]="${_dval}"
        done < "${ENV_PATH}"
        for _dkey in "${!_dlast[@]}"; do
            _dval="${_dlast[${_dkey}]}"
            for _dentry in "${CFG_FIELD_REGISTRY[@]}"; do
                IFS='|' read -r _dk _dv _dd _de _ds _dn _dm \
                    <<< "${_dentry}"
                [ "${_dk}" = "${_dkey}" ] && [ "${_de}" = "b64" ] \
                    || continue
                b64_decode_strict "${_dval}" >/dev/null \
                    || _dcorrupt="${_dcorrupt:+${_dcorrupt} }${_dkey}"
                break
            done
        done
        if [ -n "${_dcorrupt}" ]; then
            printf '错误: 现有状态字段 %s 的 base64 已损坏，拒绝写回覆盖以免凭据丢失。请修复 %s 中该字段，或卸载后重装。\n' \
                "${_dcorrupt}" "${ENV_PATH}" >&2
            return 1
        fi
    fi
    # 写入前换行校验：注册表校验序 >0 的字段按序检查
    # （顺序与注册表化前清单一致）。
    local _entry _key _var _default _enc _safe _norm _mode _rank
    for ((_rank = 1; _rank <= ${#CFG_FIELD_REGISTRY[@]}; _rank++)); do
        for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
            IFS='|' read -r _key _var _default _enc _safe _norm _mode \
                <<< "${_entry}"
            [ "${_safe}" = "${_rank}" ] || continue
            env_value_safe "${_var}" "${!_var:-}" || return 1
        done
    done
    ensure_etc_perms
    local tmp="${ENV_PATH}.tmp"
    umask 077
    # 按注册表 rw/meta 顺序逐行写 KEY=VALUE（b64 字段编码后
    # 写、meta 写脚本常量），字段顺序/空值写法与注册表化前
    # 逐字一致。生产者（b64_encode/printf）任一失败删 tmp
    # 返回 1：b64 失败若只嵌在 printf 参数里会被吞成空值
    # 发布，状态文件截断/丢字段；旧状态文件原样保留。
    local _write_ok=1 _val=""
    {
        for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
            IFS='|' read -r _key _var _default _enc _safe _norm _mode \
                <<< "${_entry}"
            case "${_mode}" in rw|meta) ;; *) continue ;; esac
            case "${_enc}" in
                meta)
                    case "${_key}" in
                        STATE_VERSION)
                            printf '%s=%s\n' "${_key}" "${STATE_VERSION}" \
                                || { _write_ok=0; break; } ;;
                        SCRIPT_VERSION)
                            printf '%s=%s\n' "${_key}" "${SCRIPT_VERSION}" \
                                || { _write_ok=0; break; } ;;
                    esac
                    ;;
                b64)
                    _val="$(b64_encode "${!_var:-}")" \
                        || { _write_ok=0; break; }
                    printf '%s=%s\n' "${_key}" "${_val}" \
                        || { _write_ok=0; break; } ;;
                *)
                    printf '%s=%s\n' "${_key}" "${!_var:-}" \
                        || { _write_ok=0; break; } ;;
            esac
        done
    } > "${tmp}" || _write_ok=0
    if [ "${_write_ok}" -ne 1 ]; then
        rm -f "${tmp}"
        return 1
    fi
    chmod 600 "${tmp}" || { rm -f "${tmp}"; return 1; }
    mv "${tmp}" "${ENV_PATH}" || { rm -f "${tmp}"; return 1; }
}

read_env_file() {
    # $1=soft 时版本不兼容只返回 1 不 die（菜单父进程重读状态用，
    # 脚本刚更新完不能把菜单打死；动作子 shell 里仍 die 保证
    # set -e 被抑制时也不会带着半份状态继续）。
    # $1=uninstall 时容错读（soft 读）：卸载是最后出路，状态
    # 版本损坏/比脚本新/文件不可读都不能拦住本地清理——能解析
    # 的字段照常解析规范化（供 Cloudflare/防火墙/用户清理尽力
    # 而为），解析不了的按未知处理并告警，绝不 die。
    local soft="${1:-}"
    if [ ! -r "${ENV_PATH}" ]; then
        if [ "${soft}" = "uninstall" ]; then
            reset_cfg
            warn "读不到状态文件 ${ENV_PATH}，卸载将按未知状态继续本地清理（Cloudflare/防火墙规则可能需手动清理）。"
            return 1
        fi
        die "读不到 ${ENV_PATH}，可能尚未安装。先运行: $0 install"
    fi
    reset_cfg
    local line key value _seen_keys=" "
    while IFS= read -r line || [ -n "${line}" ]; do
        # CRLF 状态文件（Windows 编辑器改过）行尾 CR 不进值，
        # 否则版本/端口/b64 全判损坏；首行 BOM 同样剥掉。
        line="${line%$'\r'}"
        line="${line#$'\357\273\277'}"
        case "${line}" in
            *=*)
                case "${_seen_keys}" in
                    *" ${line%%=*} "*)
                        case "${READ_ENV_WARNED_KEYS}" in
                            *" __dup_${line%%=*}__ "*) ;;
                            *)
                                READ_ENV_WARNED_KEYS="${READ_ENV_WARNED_KEYS}__dup_${line%%=*}__ "
                                warn "状态文件字段 ${line%%=*} 重复出现，已按最后一行取值（与版本门判定同口径）；下次写入状态时只保留一行。"
                                ;;
                        esac
                        ;;
                    *) _seen_keys="${_seen_keys}${line%%=*} " ;;
                esac
                ;;
        esac
        case "${line}" in
            *=*) ;;
            ''|'#'*) continue ;;
            *)
                # 无法解析的行告警一次后忽略，不让存量状态读不了
                case "${READ_ENV_WARNED_KEYS}" in
                    *" __malformed__ "*) ;;
                    *)
                        READ_ENV_WARNED_KEYS="${READ_ENV_WARNED_KEYS}__malformed__ "
                        warn "状态文件 ${ENV_PATH} 含无法解析的行（无 =），已忽略该行；如状态异常请检查该文件。"
                        ;;
                esac
                continue ;;
        esac
        key="${line%%=*}"; value="${line#*=}"
        # 按注册表查键：rw/meta/readonly 赋值（b64 解码），
        # ignore 旧键忽略，未知键告警后忽略（兼容旧/新状态
        # 字段，不拒绝读取；每键每进程只告警一次，菜单重读
        # 不刷屏）。写入时未知键会被丢弃，
        # check_state_writable 已拦更新版本脚本写的状态。
        local _entry _rkey _rvar _rdefault _renc _rsafe _rnorm _rmode
        local _found=0
        for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
            IFS='|' read -r _rkey _rvar _rdefault _renc _rsafe \
                _rnorm _rmode <<< "${_entry}"
            [ "${_rkey}" = "${key}" ] || continue
            _found=1
            case "${_rmode}" in
                ignore) ;;
                *)
                    if [ "${_renc}" = "b64" ]; then
                        # 严格校验：损坏不静默降级成空值，
                        # 记录字段名，读完统一报错（见下），
                        # 且 write_env_file 拒绝写回覆盖。
                        local _decoded=""
                        if _decoded="$(b64_decode_strict "${value}")"; then
                            printf -v "${_rvar}" '%s' "${_decoded}"
                            # 同键后行有效值覆盖先行损坏记录
                            CFG_B64_CORRUPT_FIELDS="$(printf '%s' \
                                " ${CFG_B64_CORRUPT_FIELDS} " \
                                | sed "s/ ${_rkey} / /g; s/^ //; s/ $//")"
                        else
                            printf -v "${_rvar}" '%s' ""
                            case " ${CFG_B64_CORRUPT_FIELDS} " in
                                *" ${_rkey} "*) ;;
                                *) CFG_B64_CORRUPT_FIELDS="${CFG_B64_CORRUPT_FIELDS:+${CFG_B64_CORRUPT_FIELDS} }${_rkey}" ;;
                            esac
                        fi
                    else
                        printf -v "${_rvar}" '%s' "${value}"
                    fi
                    ;;
            esac
            break
        done
        if [ "${_found}" -eq 0 ]; then
            case "${READ_ENV_WARNED_KEYS}" in
                *" ${key} "*) ;;
                *)
                    READ_ENV_WARNED_KEYS="${READ_ENV_WARNED_KEYS}${key} "
                    warn "状态文件含未知字段 ${key}，已忽略（可能来自更新版本脚本或手工编辑；下次写入状态时该字段会被丢弃）。"
                    ;;
            esac
        fi
    done < "${ENV_PATH}"
    if [ -n "${CFG_B64_CORRUPT_FIELDS}" ]; then
        if [ "${soft}" = "uninstall" ]; then
            warn "状态字段 ${CFG_B64_CORRUPT_FIELDS} 的 base64 已损坏，卸载容错继续：该字段按空处理，相关凭据清理可能不完整；状态文件不会被写回覆盖。"
        elif [ "${soft}" = "soft" ]; then
            printf '错误: 状态字段 %s 的 base64 已损坏，已停止读写以免写回覆盖丢失凭据。请修复 %s 中该字段，或卸载后重装。\n' \
                "${CFG_B64_CORRUPT_FIELDS}" "${ENV_PATH}" >&2
            return 1
        else
            die "状态字段 ${CFG_B64_CORRUPT_FIELDS} 的 base64 已损坏，已停止读写以免写回覆盖丢失凭据。请修复 ${ENV_PATH} 中该字段，或卸载后重装。"
        fi
    fi
    case "${CFG_STATE_VERSION}" in
        ''|*[!0-9]*)
            if [ -n "${CFG_STATE_VERSION}" ]; then
                if [ "${soft}" = "soft" ]; then
                    printf '错误: 状态文件 STATE_VERSION 不合法: %s\n' "${CFG_STATE_VERSION}" >&2
                    return 1
                fi
                if [ "${soft}" = "uninstall" ]; then
                    warn "状态文件 STATE_VERSION 不合法（${CFG_STATE_VERSION}），卸载容错继续：能解析的字段照常用于清理，Cloudflare/防火墙/服务用户清理可能不完整，请按卸载输出手动核对。"
                else
                    die "状态文件 STATE_VERSION 不合法: ${CFG_STATE_VERSION}，已停止以免误写。"
                fi
            fi
            ;;
        *)
            if uint_gt "${CFG_STATE_VERSION}" "${STATE_VERSION}"; then
                if [ "${soft}" = "soft" ]; then
                    printf '错误: 状态文件版本 %s 比当前脚本支持的 %s 新。\n' \
                        "${CFG_STATE_VERSION}" "${STATE_VERSION}" >&2
                    return 1
                fi
                if [ "${soft}" = "uninstall" ]; then
                    warn "状态文件版本 ${CFG_STATE_VERSION} 比当前脚本支持的 ${STATE_VERSION} 新，卸载容错继续：未知新字段会被忽略，Cloudflare/防火墙/服务用户清理可能不完整，请按卸载输出手动核对。"
                else
                    die "状态文件版本 ${CFG_STATE_VERSION} 比当前脚本支持的 ${STATE_VERSION} 新，已停止读写以免丢字段。请用新版脚本操作。"
                fi
            fi
            ;;
    esac
    if [ "${soft}" != "soft" ] && [ -n "${CFG_STATE_SCRIPT_VERSION}" ] \
        && version_newer "${CFG_STATE_SCRIPT_VERSION}" "${SCRIPT_VERSION}"; then
        warn "状态文件由更新的脚本 ${CFG_STATE_SCRIPT_VERSION} 写入（当前 ${SCRIPT_VERSION}），只读查看可以，写入将被拒绝以免丢新字段。"
    fi
    # 存量状态规范化（手改/旧版本写入的大小写与前导零不能让
    # 后续比较、算术、SNI 匹配失效）：按注册表规范化列逐字段
    # 处理（域名类小写去末尾点，端口/布尔/计数去前导零——08
    # 进 $(( )) 是八进制错误，模式类小写，枚举类非法清空，
    # DDNS 计数非数字归 0）。只规范化格式，不改语义值；规则
    # 与注册表化前逐字段一致。存量 Zero Trust 状态（v2.6.0 已
    # 取消该模式）统一规范化为 zero-trust 保留在状态里，由
    # warp_ready_problem/status/doctor 提示迁移（warp rebuild
    # 改免费版重新注册或 warp disable），不静默改模式、不让
    # 旧凭据继续生效。
    local _entry _nkey _nvar _ndefault _nenc _nsafe _nnorm _nmode
    for _entry in "${CFG_FIELD_REGISTRY[@]}"; do
        IFS='|' read -r _nkey _nvar _ndefault _nenc _nsafe \
            _nnorm _nmode <<< "${_entry}"
        [ "${_nvar}" != "-" ] || continue
        case "${_nnorm}" in
            domain)
                [ -n "${!_nvar}" ] \
                    && printf -v "${_nvar}" '%s' \
                        "$(normalize_domain "${!_nvar}")"
                ;;
            number)
                case "${!_nvar}" in
                    ''|*[!0-9]*) ;;
                    *) printf -v "${_nvar}" '%s' \
                           "$(normalize_number "${!_nvar}")" ;;
                esac
                ;;
            ddns)
                case "${!_nvar}" in
                    ''|*[!0-9]*) printf -v "${_nvar}" '%s' "0" ;;
                    *) printf -v "${_nvar}" '%s' \
                           "$(normalize_number "${!_nvar}")" ;;
                esac
                ;;
            source)
                case "${!_nvar}" in
                    manual|auto) ;;
                    *) printf -v "${_nvar}" '%s' "" ;;
                esac
                ;;
            lower)
                printf -v "${_nvar}" '%s' \
                    "$(printf '%s' "${!_nvar}" | tr 'A-Z' 'a-z')"
                ;;
            hy2type)
                printf -v "${_nvar}" '%s' \
                    "$(printf '%s' "${!_nvar}" | tr 'A-Z' 'a-z')"
                case "${!_nvar}" in
                    gecko|salamander) ;;
                    *) printf -v "${_nvar}" '%s' "" ;;
                esac
                ;;
            preferred)
                # 优选地址：域名小写去尾点，IP 小写原样
                printf -v "${_nvar}" '%s' \
                    "$(printf '%s' "${!_nvar}" | tr 'A-Z' 'a-z')"
                if ! validate_ipv4 "${!_nvar}" \
                    && ! validate_ipv6 "${!_nvar}"; then
                    printf -v "${_nvar}" '%s' "${!_nvar%.}"
                fi
                ;;
            realityinner)
                printf -v "${_nvar}" '%s' \
                    "$(printf '%s' "${!_nvar}" | tr 'A-Z' 'a-z')"
                ;;
            warpmode)
                printf -v "${_nvar}" '%s' \
                    "$(printf '%s' "${!_nvar}" | tr 'A-Z' 'a-z')"
                case "${!_nvar}" in
                    zt|teams) printf -v "${_nvar}" '%s' "zero-trust" ;;
                esac
                ;;
        esac
    done
    [ -n "${CFG_CDN_PREFERRED_DOMAIN}" ] \
        || CFG_CDN_PREFERRED_DOMAIN="${DEFAULT_CDN_PREFERRED_DOMAIN}"
    normalize_cfg_ports
    [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_CAMO_ZONE}"
    [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
    # 功能列表规范化（大小写/空格/顺序，anytls/hy2 自动带 camo）：
    # 能规范化就规范化；含未知功能等非法存量不 die（soft 读也
    # 不能把菜单打死），保留小写原样让后续校验明确报错。
    if [ -n "${CFG_FEATURES}" ]; then
        local _nf=""
        if _nf="$(normalize_features "${CFG_FEATURES}" 2>/dev/null)"; then
            CFG_FEATURES="${_nf}"
        else
            CFG_FEATURES="$(printf '%s' "${CFG_FEATURES}" \
                | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
        fi
    fi
    # 存量已启用 AnyTLS 但状态缺端口：按旧版本实际默认值兼容，
    # 更新/repair 不迁移端口。未启用时保持空，之后新加才随机。
    if feature_enabled anytls && [ -z "${CFG_ANYTLS_PORT}" ]; then
        CFG_ANYTLS_PORT="${LEGACY_ANYTLS_PORT}"
    fi
}

migrate_legacy_node_domain() {
    # v2.3.0 起取消节点域名：旧状态里的 NODE_DOMAIN 废弃并提示。
    # 调用方在 repair/变更落盘前调用；提示后清掉，避免重复提示。
    # 旧 DNS 记录默认不删；仅交互终端（非 --yes）且有 Token、
    # 旧域名确属主 zone 且不与现用伪装/CDN 域名重合时，询问
    # 是否现在删除（默认否）。非交互/无 Token 一律不删，只提示
    # 手动清理。删除走 cf_delete_domain_records，事务内会记
    # 补偿日志（回滚时恢复），失败只警告不阻断迁移。
    [ -n "${CFG_LEGACY_NODE_DOMAIN}" ] || return 0
    local legacy="${CFG_LEGACY_NODE_DOMAIN}"
    warn "旧节点域名 ${legacy} 已废弃（v2.3.0 起 AnyTLS/Hy2 的 TLS 改用伪装域名 ${CFG_CAMO_DOMAIN:-未定}，AnyTLS 改独立端口 ${CFG_ANYTLS_PORT}）。AnyTLS/Hy2 节点 SNI 与 AnyTLS 端口已变化，须重新导入节点。"
    CFG_LEGACY_NODE_DOMAIN=""
    if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] && [ -n "${CFG_TOKEN:-}" ] \
        && [ -n "${CFG_ZONE:-}" ] \
        && [ "${legacy}" != "${CFG_CAMO_DOMAIN:-}" ] \
        && [ "${legacy}" != "${CFG_CDN_DOMAIN:-}" ] \
        && domain_in_zone "${legacy}" "${CFG_ZONE}"; then
        local yn=0
        ask_yes_no "现在删除旧节点域名 ${legacy} 的 DNS 记录（A/AAAA）？（默认不删，之后需到 Cloudflare 手动清理）" n || yn=$?
        if [ "${yn}" -eq 0 ]; then
            local zone_id=""
            zone_id="$( (cf_zone_id_for "${CFG_ZONE}") 2>/dev/null )" || zone_id=""
            if [ -n "${zone_id}" ] \
                && ( cf_delete_domain_records "${zone_id}" "${legacy}" ); then
                log "Cloudflare: 旧节点域名 ${legacy} 的 DNS 记录已删除。"
            else
                warn "删除旧节点域名 ${legacy} 的 DNS 记录失败（Token 权限/网络），请到 Cloudflare 手动删除。"
            fi
            return 0
        fi
        log "旧节点域名 ${legacy} 的 DNS 记录保留，如不需要请到 Cloudflare 手动删除。"
        return 0
    fi
    warn "旧节点域名 ${legacy} 的 DNS 记录未自动删除，如不需要请到 Cloudflare 手动删除。"
}

is_installed() {
    [ -f "${ENV_PATH}" ] && [ -x "${BIN_PATH}" ] \
        && [ -f "${UNIT_DIR}/${UNIT_SINGBOX}" ]
}

has_partial_install() {
    [ -e "${ENV_PATH}" ] || [ -e "${BIN_PATH}" ] || [ -e "${CONFIG_PATH}" ] \
        || [ -e "${NGINX_CONF}" ] || [ -e "${UNIT_DIR}/${UNIT_SINGBOX}" ] \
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

ipv4_is_nat_egress() {
    # $1 探测到的公网 IPv4。网卡上没有这个地址 = NAT 共享出口
    # （v6vps 类 NAT 机：网卡只有 100.64 内网地址，公网 v4 是
    # 商家共享的，443 入站到不了本机）。这种地址建 A 记录会让
    # Cloudflare 橙云回源连共享 IP 的 443 超时、伪装站打不开，
    # 节点 v4 链接也连不上。判 NAT 后不建 A、不出 v4 节点。
    # 读不到网卡地址（无 ip 命令/隔离测试）时不判 NAT，保持旧
    # 行为。SINGBOX_LITE_LOCAL_IPV4S 仅供测试模拟网卡地址列表。
    local ip="$1" local_ips addr
    validate_ipv4 "${ip}" || return 1
    if [ -n "${SINGBOX_LITE_LOCAL_IPV4S+x}" ]; then
        local_ips="${SINGBOX_LITE_LOCAL_IPV4S}"
        [ -n "${local_ips}" ] || return 1
    else
        command -v ip >/dev/null 2>&1 || return 1
        local_ips="$(ip -4 -o addr show scope global 2>/dev/null \
            | awk '{print $4}' | cut -d/ -f1)" || return 1
        [ -n "${local_ips}" ] || return 1
    fi
    for addr in ${local_ips}; do
        [ "${addr}" = "${ip}" ] && return 1
    done
    return 0
}

local_ipv4s() {
    if [ -n "${SINGBOX_LITE_LOCAL_IPV4S+x}" ]; then
        printf '%s' "${SINGBOX_LITE_LOCAL_IPV4S}"
        return 0
    fi
    command -v ip >/dev/null 2>&1 || return 1
    ip -4 -o addr show scope global 2>/dev/null \
        | awk '{print $4}' | cut -d/ -f1
}

ipv4_is_onetoone_nat() {
    # $1 探测到的公网 IPv4（不在网卡上）。网卡只有 RFC1918
    # 私网地址（10/172.16/192.168）= 云厂商 1:1 NAT 映射
    # （AWS EIP、Joysol SJC 类）：公网 IP 入站直达本机，可
    # 直接当公网 IPv4 用，不用手动输入。网卡有 100.64/10
    # CGNAT 地址 = 商家共享出口（v6vps 类），入站到不了，
    # 不算 1:1。读不到网卡地址不判 1:1，保持旧行为。
    local ip="$1" local_ips addr a b
    validate_ipv4 "${ip}" || return 1
    local_ips="$(local_ipv4s)" || return 1
    [ -n "${local_ips}" ] || return 1
    for addr in ${local_ips}; do
        [ "${addr}" = "${ip}" ] && return 1
        a="${addr%%.*}"; b="${addr#*.}"; b="${b%%.*}"
        case "${a}" in
            10) ;;
            172) [ "${b}" -ge 16 ] && [ "${b}" -le 31 ] || return 1 ;;
            192) [ "${b}" = "168" ] || return 1 ;;
            *) return 1 ;;
        esac
    done
    return 0
}

detect_public_ipv4() {
    if [ -n "${CFG_PUBLIC_IPV4:-}" ]; then
        printf '%s' "${CFG_PUBLIC_IPV4}"
        return 0
    fi
    local url ip
    for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip="$(with_progress_tty "探测公网 IPv4" \
            curl -4 -fsS --noproxy '*' --connect-timeout 5 --max-time 10 \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv4 "${ip}"; then
            # NAT 共享出口不是本机可达地址：当无公网 IPv4 处理
            # （不建 A 记录、不出 v4 节点，伪装站靠 AAAA 回源）。
            # 手动 PUBLIC_IPV4 不走这里，用户明确给的照用。
            if ipv4_is_nat_egress "${ip}"; then
                if ipv4_is_onetoone_nat "${ip}"; then
                    printf '探测到的 IPv4 %s 经 1:1 NAT 映射到本机（网卡私网地址），直接用作公网 IPv4。\n\n' "${ip}" >&2
                    printf '%s' "${ip}"
                    return 0
                fi
                warn "探测到的 IPv4 ${ip} 不在本机网卡上（NAT 共享出口），不建 A 记录、不生成 IPv4 节点；伪装站/CDN 回源走 IPv6。"
                return 1
            fi
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}

detect_egress_ipv4_raw() {
    # 只探测出口 IPv4，不判 NAT：手动输入提示的默认值用，
    # 回车即用探测到的地址，不用手打。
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

ipv6_stack_available() {
    # 内核禁用 IPv6（disable_ipv6=1/无协议栈）时 /proc/net/if_inet6
    # 不存在或为空；此时 nginx listen [::] 与 sing-box listen "::"
    # 都会启动失败，配置生成须只写 IPv4 监听。
    # SINGBOX_LITE_IPV6_STACK=0/1 仅供测试模拟。
    case "${SINGBOX_LITE_IPV6_STACK:-}" in
        0) return 1 ;;
        1) return 0 ;;
    esac
    # proc 文件大小恒为 0，不能用 -s，须读内容判断。
    [ -r /proc/net/if_inet6 ] && grep -q . /proc/net/if_inet6
}

detect_public_ipv6() {
    if [ -n "${CFG_PUBLIC_IPV6:-}" ]; then
        printf '%s' "${CFG_PUBLIC_IPV6}"
        return 0
    fi
    local url ip
    for url in https://api6.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip="$(with_progress_tty "探测公网 IPv6" \
            curl -6 -fsS --noproxy '*' --connect-timeout 5 --max-time 10 \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv6 "${ip}"; then
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}


detect_public_ips_fresh() {
    # $1/$2 = 是否探测 v4/v6（1/0）。两族并行探测（各自内部
    # 仍按服务顺序重试），输出 "ipv4<TAB>ipv6"，失败族为空。
    # 状态汇总专用：串行最长约 60 秒，并行减半；子探测关
    # 进度提示防两个 spinner 抢终端，外层统一提示。
    local want4="${1:-1}" want6="${2:-1}" d pid4="" pid6=""
    d="$(mktemp -d)" || return 1
    if [ "${want4}" = "1" ]; then
        ( CFG_PUBLIC_IPV4=""; SINGBOX_LITE_NO_PROGRESS=1 \
            detect_public_ipv4 > "${d}/4" 2>/dev/null ) &
        pid4=$!
    fi
    if [ "${want6}" = "1" ]; then
        ( CFG_PUBLIC_IPV6=""; SINGBOX_LITE_NO_PROGRESS=1 \
            detect_public_ipv6 > "${d}/6" 2>/dev/null ) &
        pid6=$!
    fi
    # wait 抑制 stderr：子探测可能已被 SIGCHLD 回收，bash 对
    # 已回收 pid 的 wait 会打 wait_for: No record of process
    # 噪音（2027-01-02 SJC 实机确认菜单前出现，假警报）。
    [ -n "${pid4}" ] && { wait "${pid4}" 2>/dev/null || true; }
    [ -n "${pid6}" ] && { wait "${pid6}" 2>/dev/null || true; }
    printf '%s\t%s' "$(cat "${d}/4" 2>/dev/null)" "$(cat "${d}/6" 2>/dev/null)"
    rm -rf "${d}"
}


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
    with_progress "apt-get update" apt-get update -qq >&2 \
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
    apt_update_once
    export DEBIAN_FRONTEND=noninteractive
    with_progress "apt 安装基础依赖: ${pkgs[*]}" \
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
            if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
                local ntp_yn=0
                ask_yes_no "现在开启 NTP 时间同步？" y >&2 || ntp_yn=$?
                # EOF(2) 按取消：不开启，也不按默认 y 执行
                if [ "${ntp_yn}" -eq 0 ]; then
                    timedatectl set-ntp true 2>/dev/null \
                        || warn "开启 NTP 失败，请手动检查时间同步服务。"
                fi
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
    # 主端口 TCP：reality 直听或 nginx SNI 分流（cdn/camo）。
    if feature_enabled reality || needs_nginx; then
        printf '%s/tcp\n' "${CFG_PORT}"
    fi
    if feature_enabled anytls; then printf '%s/tcp\n' "${CFG_ANYTLS_PORT}"; fi
    if feature_enabled cdn; then printf '%s/tcp\n' "${CFG_CDN_ORIGIN_PORT}"; fi
    if feature_enabled camo; then printf '%s/tcp\n' "${HTTP_PORT}"; fi
    if feature_enabled hy2; then printf '%s/udp\n' "${CFG_PORT}"; fi
    if feature_enabled ss2022; then
        printf '%s/tcp\n' "${CFG_SS_PORT}"
        printf '%s/udp\n' "${CFG_SS_PORT}"
    fi
}

ufw_rule_action() {
    # $1 rule(port/proto)。输出该端口首条匹配规则的动作
    # ALLOW/DENY/REJECT/LIMIT（无匹配输出空）。ufw 按顺序
    # 首条命中生效：DENY 在前时后面再加 ALLOW 也不通，
    # 绝不能把 DENY 行误判为已放行。
    local rule="$1"
    ufw status 2>/dev/null | awk -v rule="${rule}" '
        $1 == rule && $2 == "(v6)" { print $3; exit }
        $1 == rule { print $2; exit }'
}

firewalld_rule_in() {
    # $1 runtime|permanent, $2 rule。firewalld 两套配置独立：
    # permanent 重启后生效、runtime 当前生效，只看一套会误判
    # （permanent 有而 runtime 无 = 当前不通；反之重启后丢）。
    if [ "$1" = "permanent" ]; then
        firewall-cmd --permanent --list-ports 2>/dev/null \
            | tr ' ' '\n' | grep -qx "$2"
    else
        firewall-cmd --list-ports 2>/dev/null \
            | tr ' ' '\n' | grep -qx "$2"
    fi
}

firewall_rule_exists() {
    # $1 backend, $2 rule(port/proto)。当前真正放行？
    # ufw 首条动作须为 ALLOW；firewalld 须 runtime 与
    # permanent 都有（当前通且重启后还在）。
    local backend="$1" rule="$2"
    if [ "${backend}" = "ufw" ]; then
        [ "$(ufw_rule_action "${rule}")" = "ALLOW" ]
    else
        firewalld_rule_in runtime "${rule}" \
            && firewalld_rule_in permanent "${rule}"
    fi
}

firewall_recorded_has() {
    case ",${CFG_FIREWALL_RULES}," in
        *",$1:$2,"*) return 0 ;;
        *) return 1 ;;
    esac
}

firewall_record_add() {
    firewall_recorded_has "$1" "$2" && return 0
    CFG_FIREWALL_RULES="${CFG_FIREWALL_RULES:+${CFG_FIREWALL_RULES},}$1:$2"
}

firewall_record_remove() {
    local out="" entry
    local IFS=','
    for entry in ${CFG_FIREWALL_RULES}; do
        [ "${entry}" = "$1:$2" ] && continue
        out="${out:+${out},}${entry}"
    done
    CFG_FIREWALL_RULES="${out}"
}

firewall_add_one() {
    # $1 backend, $2 rule。只在规则原本完全不存在时添加并记录为
    # 「脚本新增」；用户原有规则（含 firewalld 只在一套配置里
    # 的半成品）补齐但不记录，卸载/禁用时绝不误删。
    local backend="$1" rule="$2" port proto
    port="${rule%/*}"; proto="${rule#*/}"
    if [ "${backend}" = "ufw" ]; then
        local action
        action="$(ufw_rule_action "${rule}")"
        case "${action}" in
            ALLOW)
                firewall_recorded_has "${backend}" "${rule}" \
                    || log "防火墙: ufw 已有 ${rule} ALLOW 规则（非脚本添加，不记录、不会删除）。"
                return 0 ;;
            DENY|REJECT|LIMIT)
                # 首条命中即拒绝/限速，追加 ALLOW 无效；不擅自
                # 删改用户拒绝规则，明示手动处理且不记录。
                warn "防火墙: ufw 已有 ${rule} ${action} 规则（首条命中），追加 ALLOW 不会生效。未改动它；请手动删除该 ${action} 规则或改放行后重试（sudo ufw status numbered 查看编号）。"
                return 1 ;;
        esac
        ufw allow "${port}/${proto}" comment 'singbox-lite' >/dev/null 2>&1 \
            || { warn "ufw 放行 ${rule} 失败，请手动放行。"; return 1; }
        firewall_record_add "${backend}" "${rule}"
        log "防火墙: ufw 已放行 ${rule}（脚本新增，已记录）"
        return 0
    fi
    # firewalld：runtime 与 permanent 两套都要有才算放行；
    # 同步写两套，不用 --reload（reload 会冲掉用户 runtime-only
    # 规则）。原本一套已有的视为用户规则：补齐另一套不记录。
    local in_runtime=0 in_permanent=0
    firewalld_rule_in runtime "${rule}" && in_runtime=1
    firewalld_rule_in permanent "${rule}" && in_permanent=1
    if [ "${in_runtime}" -eq 1 ] && [ "${in_permanent}" -eq 1 ]; then
        firewall_recorded_has "${backend}" "${rule}" \
            || log "防火墙: firewalld 已有 ${rule} 放行规则（runtime+permanent，非脚本添加，不记录、不会删除）。"
        return 0
    fi
    if [ "${in_permanent}" -eq 0 ]; then
        firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 \
            || { warn "firewalld 放行 ${rule}（permanent）失败，请手动放行。"; return 1; }
    fi
    if [ "${in_runtime}" -eq 0 ]; then
        if ! firewall-cmd --add-port="${port}/${proto}" >/dev/null 2>&1; then
            warn "firewalld 放行 ${rule}（runtime）失败，请手动放行。"
            if [ "${in_permanent}" -eq 0 ]; then
                # permanent 是本次刚写的：撤销它，否则留下未记录
                # 的半成品，重试会被当用户规则补齐、卸载删不掉。
                # 撤销也失败则记录该规则，卸载/重试可处理。
                firewall-cmd --permanent --remove-port="${port}/${proto}" \
                    >/dev/null 2>&1 \
                    || { firewall_record_add "${backend}" "${rule}"
                         warn "firewalld 撤销 ${rule}（permanent）也失败，已记录该规则，卸载时将删除。"; }
            fi
            return 1
        fi
    fi
    if [ "${in_runtime}" -eq 1 ] || [ "${in_permanent}" -eq 1 ]; then
        if firewall_recorded_has "${backend}" "${rule}"; then
            log "防火墙: firewalld 已补齐脚本规则 ${rule} 的 runtime/permanent。"
        else
            log "防火墙: firewalld 原有 ${rule} 只在一套配置中，已补齐另一套（非脚本新增，不记录、不会删除）。"
        fi
        return 0
    fi
    firewall_record_add "${backend}" "${rule}"
    log "防火墙: firewalld 已放行 ${rule}（runtime+permanent，脚本新增，已记录）"
    return 0
}

firewall_remove_one() {
    # $1 backend, $2 rule。只删脚本记录新增的规则。
    local backend="$1" rule="$2" port proto
    firewall_recorded_has "${backend}" "${rule}" || return 0
    port="${rule%/*}"; proto="${rule#*/}"
    if [ "${backend}" = "ufw" ] && command -v ufw >/dev/null 2>&1; then
        # 只删 ALLOW：用户已把脚本规则改成 DENY/REJECT 时
        # 那是用户现行策略，不删、只清记录并明示。
        local action
        action="$(ufw_rule_action "${rule}")"
        case "${action}" in
            ALLOW)
                ufw delete allow "${port}/${proto}" >/dev/null 2>&1 \
                    || { warn "删除 ufw 规则 ${rule} 失败，请手动删除。"; return 1; }
                log "防火墙: ufw 已删除脚本添加的 ${rule} ALLOW 规则。" ;;
            '')
                log "防火墙: ufw 脚本规则 ${rule} 已不存在，清记录。" ;;
            *)
                warn "防火墙: ufw ${rule} 现为 ${action}（非脚本 ALLOW），不删除，只清脚本记录。" ;;
        esac
    elif [ "${backend}" = "firewalld" ] && command -v firewall-cmd >/dev/null 2>&1; then
        # 两套都删（只删存在的），不用 --reload 冲用户规则
        if firewalld_rule_in permanent "${rule}"; then
            firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 \
                || { warn "删除 firewalld 规则 ${rule}（permanent）失败，请手动删除。"; return 1; }
        fi
        if firewalld_rule_in runtime "${rule}"; then
            firewall-cmd --remove-port="${port}/${proto}" >/dev/null 2>&1 \
                || { warn "删除 firewalld 规则 ${rule}（runtime）失败，请手动删除。"; return 1; }
        fi
        log "防火墙: firewalld 已删除脚本添加的 ${rule} 规则（runtime+permanent）。"
    fi
    firewall_record_remove "${backend}" "${rule}"
    return 0
}

sync_firewall_rules() {
    # 差量同步：按当前功能所需规则增删。$1=1 表示用户已同意自动
    # 管理（安装 --firewall-auto / 交互确认）；否则仅当已有脚本
    # 记录（之前同意过）或 FIREWALL_AUTO=1 时自动同步，交互时
    # 询问，未同意只提醒不擅自改防火墙。失败只警告不阻断变更。
    local opted_in="${1:-0}" backend rule entry
    backend="$(firewall_backend)"
    [ -n "${backend}" ] || return 0
    local needed="" to_add="" to_remove=""
    needed="$(needed_firewall_rules | sort -u)"
    while IFS= read -r rule; do
        [ -n "${rule}" ] || continue
        if ! firewall_rule_exists "${backend}" "${rule}"; then
            to_add="${to_add:+${to_add} }${rule}"
        fi
    done <<EOF
${needed}
EOF
    local IFS=','
    for entry in ${CFG_FIREWALL_RULES}; do
        [ "${entry%%:*}" = "${backend}" ] || continue
        rule="${entry#*:}"
        printf '%s\n' "${needed}" | grep -qx "${rule}" \
            || to_remove="${to_remove:+${to_remove} }${rule}"
    done
    unset IFS
    [ -n "${to_add}" ] || [ -n "${to_remove}" ] || return 0
    if [ "${opted_in}" != "1" ] && [ -z "${CFG_FIREWALL_RULES}" ] \
        && [ "${FIREWALL_AUTO_CLI:-}" != "1" ] \
        && [ "$(input_value FIREWALL_AUTO 2>/dev/null)" != "1" ]; then
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            local fw_yn=0
            ask_yes_no "检测到 ${backend} 正在启用，自动同步防火墙规则（新增: ${to_add:-无}；删除脚本旧规则: ${to_remove:-无}）？" y \
                || fw_yn=$?
            # EOF(2) 按取消：不改防火墙，不按默认 y 执行
            if [ "${fw_yn}" -ne 0 ]; then
                warn "未自动改防火墙。请手动确认 ${backend} 放行: ${to_add:-无}。"
                return 0
            fi
        else
            warn "未自动改防火墙（未开启 FIREWALL_AUTO）。请手动确认 ${backend} 放行: ${to_add:-无}${to_remove:+；可删除脚本旧规则: ${to_remove}}。"
            return 0
        fi
    fi
    local changed=0
    for rule in ${to_add}; do
        firewall_add_one "${backend}" "${rule}" && changed=1
    done
    for rule in ${to_remove}; do
        firewall_remove_one "${backend}" "${rule}" && changed=1
    done
    # firewalld 已双写 runtime+permanent，不 --reload
    # （reload 会冲掉用户 runtime-only 规则）。
    : "${changed}"
    return 0
}

apply_firewall_rules() {
    # $1: 1=自动放行（安装时）。差量同步的安装入口。
    sync_firewall_rules "$1"
}

remove_firewall_rules() {
    # 只删脚本记录新增的规则，用户原有规则不在记录里、不会被删。
    [ -n "${CFG_FIREWALL_RULES}" ] || return 0
    local entry backend rule entries="${CFG_FIREWALL_RULES}" fail=0
    local IFS=','
    for entry in ${entries}; do
        backend="${entry%%:*}"; rule="${entry#*:}"
        firewall_remove_one "${backend}" "${rule}" \
            || { warn "删除防火墙规则失败: ${entry}，请手动检查。"; fail=1; }
    done
    unset IFS
    # 全部删成功才清记录；失败保留记录供重试/手动核对。
    [ "${fail}" -eq 0 ] && CFG_FIREWALL_RULES=""
    [ "${fail}" -eq 0 ]
}

firewall_reminder() {
    log "防火墙提醒: 请确认云厂商安全组已放行（脚本只能管本机 ufw/firewalld）:"
    { feature_enabled reality || needs_nginx; } \
        && log "  ${CFG_PORT}/TCP（Reality/伪装站/CDN 回源）"
    feature_enabled anytls && log "  ${CFG_ANYTLS_PORT}/TCP（AnyTLS 独立端口）"
    if feature_enabled cdn; then
        log "  ${CFG_CDN_ORIGIN_PORT}/TCP（CDN 回源，Cloudflare 经 Origin Rule 回源到此端口）"
        log "  说明: CDN 回源端口全网开放（已决定不维护 Cloudflare IP 段限制）；防护靠秘密 WS 路径+UUID 凭据，非秘密路径只返回伪装站（有伪装站时）/404。"
    fi
    feature_enabled camo && log "  ${HTTP_PORT}/TCP（跳转伪装站）"
    feature_enabled hy2 && log "  ${CFG_PORT}/UDP（Hysteria2）"
    feature_enabled ss2022 && log "  ${CFG_SS_PORT}/TCP+UDP（SS2022 入站）"
    if feature_enabled tunnel; then
        log "  Tunnel 无需放行任何入站端口（cloudflared 主动连 Cloudflare）"
    fi
    return 0
}

# ---------- Cloudflare API ----------
# Token 经 curl --config 文件传递，不出现在进程命令行；不回显、不写日志。

# ---------- Cloudflare 变更补偿日志 ----------
# 事务（begin_change）或安装（arm 后）期间，CF 侧每次变更前把
# 原值记入 CF_JOURNAL_FILE（0700 临时目录内 0600 文件，JSON 行，
# 同一资源只记第一次的原值）。回滚时逆序补偿：新建的 DNS 删除、
# 改过的恢复原值、删掉的重建、SSL 模式恢复、规则集恢复旧规则。
# 事务外（DDNS/卸载）不记日志。补偿失败只警告并提示手动处理，
# 不掩盖原始失败原因。
cf_journal_record() {
    # $1 key, $2 JSON 对象（不含 key，函数补上）
    [ -n "${CF_JOURNAL_FILE:-}" ] || return 0
    local key="$1" obj="$2"
    if [ ! -f "${CF_JOURNAL_FILE}" ]; then
        { : > "${CF_JOURNAL_FILE}" && chmod 600 "${CF_JOURNAL_FILE}"; } \
            || die "Cloudflare 补偿日志创建失败，${key} 的原值无法记录，已停止（未继续修改 Cloudflare 配置；此前已做的远端变更回滚时需手动确认）。"
    fi
    if grep -qF "\"key\":\"${key}\"" "${CF_JOURNAL_FILE}" 2>/dev/null; then
        return 0
    fi
    # 记录失败必须中止：调用方都不查返回值，继续做远端
    # 变更的话回滚不知道原值，静默留残留。die 后事务
    # trap 回滚已记录的部分。
    printf '%s' "${obj}" | jq -c --arg k "${key}" '. + {key: $k}' \
        >> "${CF_JOURNAL_FILE}" 2>/dev/null \
        || die "Cloudflare 补偿日志写入失败，${key} 的原值无法记录，已停止（未继续修改 Cloudflare 配置；此前已做的远端变更回滚时需手动确认）。"
}

cf_journal_rollback() {
    [ -n "${CF_JOURNAL_FILE:-}" ] && [ -s "${CF_JOURNAL_FILE}" ] || return 0
    local journal="${CF_JOURNAL_FILE}" line kind fail=0
    CF_JOURNAL_FILE=""  # 补偿动作本身不再记日志
    warn "正在补偿回滚 Cloudflare 侧变更（DNS/规则/SSL 恢复原值）..."
    while IFS= read -r line; do
        [ -n "${line}" ] || continue
        kind="$(printf '%s' "${line}" | jq -r '.kind // ""')"
        case "${kind}" in
            dns)
                local zone_id rtype name existed rid content proxied ttl new_content
                zone_id="$(printf '%s' "${line}" | jq -r '.zone_id')"
                rtype="$(printf '%s' "${line}" | jq -r '.type')"
                name="$(printf '%s' "${line}" | jq -r '.name')"
                existed="$(printf '%s' "${line}" | jq -r '.existed')"
                rid="$(printf '%s' "${line}" | jq -r '.id // ""')"
                content="$(printf '%s' "${line}" | jq -r '.content // ""')"
                proxied="$(printf '%s' "${line}" | jq -r '.proxied // false')"
                ttl="$(printf '%s' "${line}" | jq -r '.ttl // 300')"
                new_content="$(printf '%s' "${line}" | jq -r '.new_content // ""')"
                if [ "${existed}" = "true" ]; then
                    local body
                    body="$(jq -cn --arg t "${rtype}" --arg n "${name}" \
                        --arg c "${content}" --argjson p "${proxied}" \
                        --argjson ttl "${ttl}" \
                        '{type:$t,name:$n,content:$c,ttl:$ttl,proxied:$p}')"
                    # 先查原记录是否还在：在则 PUT 恢复原值，
                    # 已被删则 POST 重建（多条被删记录逐条重建）。
                    # 不能无条件 PUT 失败就 POST：PUT 因权限失败
                    # 时原记录还在，POST 会造出重复记录。
                    local cur_recs still_exists=0
                    cur_recs="$(cf_api_raw GET "/zones/${zone_id}/dns_records?type=${rtype}&name=$(url_encode "${name}")&per_page=100" \
                        | jq -c '.result // []' 2>/dev/null || printf '[]')"
                    if [ -n "${rid}" ] && printf '%s' "${cur_recs}" \
                        | jq -e --arg id "${rid}" \
                            'any(.[]; .id == $id)' >/dev/null 2>&1; then
                        still_exists=1
                    fi
                    if [ "${still_exists}" -eq 1 ] && cf_api_raw PUT \
                        "/zones/${zone_id}/dns_records/${rid}" "${body}" >/dev/null; then
                        log "Cloudflare 回滚: ${rtype} ${name} 已恢复为 ${content}。"
                    elif [ "${still_exists}" -eq 0 ] && cf_api_raw POST "/zones/${zone_id}/dns_records" \
                        "${body}" >/dev/null; then
                        log "Cloudflare 回滚: ${rtype} ${name} 已重建为 ${content}。"
                    else
                        warn "Cloudflare 回滚失败: ${rtype} ${name} 未能恢复为 ${content}，请手动处理。"; fail=1
                    fi
                else
                    # 本次新建的记录：逐条核对同名同类型全部记录，
                    # 只删内容仍为本次写入值的（同名其它记录排在
                    # 首位时只查首条会漏删本次新建的），避免误删
                    # 他人改动/原有记录。
                    local recs cur_id cur_content matched=0 seen=0
                    recs="$(cf_api_raw GET "/zones/${zone_id}/dns_records?type=${rtype}&name=$(url_encode "${name}")&per_page=100" \
                        | jq -c '.result // []' 2>/dev/null || printf '[]')"
                    while IFS="$(printf '\t')" read -r cur_id cur_content; do
                        [ -n "${cur_id}" ] || continue
                        seen=1
                        [ "${cur_content}" = "${new_content}" ] || continue
                        matched=1
                        if cf_api_raw DELETE \
                            "/zones/${zone_id}/dns_records/${cur_id}" >/dev/null; then
                            log "Cloudflare 回滚: 已删除本次新建的 ${rtype} ${name}。"
                        else
                            warn "Cloudflare 回滚失败: 本次新建的 ${rtype} ${name} 未能删除，请手动删除。"; fail=1
                        fi
                    done <<EOF_RECS
$(printf '%s' "${recs}" | jq -r '.[] | [.id, .content] | @tsv' 2>/dev/null)
EOF_RECS
                    if [ "${seen}" -eq 1 ] && [ "${matched}" -eq 0 ]; then
                        warn "Cloudflare 回滚跳过: ${rtype} ${name} 无内容为本次写入值（${new_content}）的记录，内容可能已被改动，不删除，请手动确认。"; fail=1
                    fi
                fi
                ;;
            tunnel)
                local t_account t_id t_name
                t_account="$(printf '%s' "${line}" | jq -r '.account_id // ""')"
                t_id="$(printf '%s' "${line}" | jq -r '.tunnel_id // ""')"
                t_name="$(printf '%s' "${line}" | jq -r '.name // ""')"
                if [ -n "${t_account}" ] && [ -n "${t_id}" ] \
                    && cf_tunnel_delete_api "${t_account}" "${t_id}"; then
                    log "Cloudflare 回滚: 已删除本次新建的 Tunnel ${t_name}。"
                else
                    warn "Cloudflare 回滚失败: 本次新建的 Tunnel ${t_name}（${t_id}）未能删除，请到 Cloudflare Zero Trust 手动删除。"; fail=1
                fi
                ;;
            tunnel-ingress)
                local ti_account ti_id ti_host ti_path ti_body
                ti_account="$(printf '%s' "${line}" | jq -r '.account_id // ""')"
                ti_id="$(printf '%s' "${line}" | jq -r '.tunnel_id // ""')"
                ti_host="$(printf '%s' "${line}" | jq -r '.hostname // ""')"
                ti_path="$(printf '%s' "${line}" | jq -r '.path // ""')"
                [ -n "${ti_path}" ] || ti_path="${CFG_TUNNEL_PATH}"
                ti_body="$(cf_tunnel_ingress_body "${ti_host}" "${ti_path}")"
                if [ -n "${ti_account}" ] && [ -n "${ti_id}" ] \
                    && cf_api_raw PUT "/accounts/${ti_account}/cfd_tunnel/${ti_id}/configurations" "${ti_body}" >/dev/null; then
                    log "Cloudflare 回滚: Tunnel ingress 已恢复为 ${ti_host}。"
                else
                    warn "Cloudflare 回滚失败: Tunnel ingress 未能恢复为 ${ti_host}，请手动确认。"; fail=1
                fi
                ;;
            tunnel-ingress-raw)
                local tr_account tr_id tr_config
                tr_account="$(printf '%s' "${line}" | jq -r '.account_id // ""')"
                tr_id="$(printf '%s' "${line}" | jq -r '.tunnel_id // ""')"
                tr_config="$(printf '%s' "${line}" | jq -c '.config // {}')"
                if [ -n "${tr_account}" ] && [ -n "${tr_id}" ] \
                    && cf_api_raw PUT "/accounts/${tr_account}/cfd_tunnel/${tr_id}/configurations" \
                        "$(jq -cn --argjson c "${tr_config}" '{config:$c}')" >/dev/null; then
                    log "Cloudflare 回滚: Tunnel ingress 已恢复原配置。"
                else
                    warn "Cloudflare 回滚失败: Tunnel ingress 原配置未能恢复，请手动确认。"; fail=1
                fi
                ;;
            ssl)
                local zone_id original
                zone_id="$(printf '%s' "${line}" | jq -r '.zone_id')"
                original="$(printf '%s' "${line}" | jq -r '.original // ""')"
                if [ -n "${original}" ] && cf_api_raw PATCH \
                    "/zones/${zone_id}/settings/ssl" \
                    "$(jq -cn --arg v "${original}" '{value:$v}')" >/dev/null; then
                    log "Cloudflare 回滚: zone SSL 模式已恢复为 ${original}。"
                else
                    warn "Cloudflare 回滚: zone SSL 模式未能恢复${original:+为 ${original}}，请手动确认（本次可能已改为 Full Strict）。"; fail=1
                fi
                ;;
            ruleset)
                local zone_id phase rs_id old_rules
                zone_id="$(printf '%s' "${line}" | jq -r '.zone_id')"
                phase="$(printf '%s' "${line}" | jq -r '.phase')"
                rs_id="$(printf '%s' "${line}" | jq -r '.ruleset_id // ""')"
                old_rules="$(printf '%s' "${line}" | jq -c '.old_rules // []')"
                if [ -n "${rs_id}" ]; then
                    if cf_api_raw PUT "/zones/${zone_id}/rulesets/${rs_id}" \
                        "$(jq -cn --argjson r "${old_rules}" '{rules:$r}')" >/dev/null; then
                        log "Cloudflare 回滚: ${phase} 规则集已恢复旧规则。"
                    else
                        warn "Cloudflare 回滚失败: ${phase} 规则集未能恢复，请手动确认 singbox-lite 规则。"; fail=1
                    fi
                else
                    # 规则集是本次新建的：清空其规则（API 无删规则集的
                    # 通用路径时至少移除本次规则，空规则集无副作用）
                    local all_rs new_id
                    all_rs="$(cf_list_rulesets "${zone_id}" || printf '[]')"
                    new_id="$(cf_ruleset_id_for_phase "${all_rs}" "${phase}")"
                    if [ -n "${new_id}" ]; then
                        if cf_api_raw PUT "/zones/${zone_id}/rulesets/${new_id}" \
                            '{"rules":[]}' >/dev/null; then
                            log "Cloudflare 回滚: 本次新建的 ${phase} 规则已清空。"
                        else
                            warn "Cloudflare 回滚失败: 本次新建的 ${phase} 规则未能清空，请手动删除 singbox-lite 规则。"
                            fail=1
                        fi
                    else
                        warn "Cloudflare 回滚失败: 查不到 ${phase} 规则集，未能清空本次新建规则，请手动确认。"
                        fail=1
                    fi
                fi
                ;;
        esac
    done <<EOF
$(tac "${journal}" 2>/dev/null || cat "${journal}")
EOF
    rm -f "${journal}" || fail=1
    [ "${fail}" -eq 0 ]
}


cf_api_label() {
    # $1 方法 $2 路径。进度提示文案：说明正在做什么，
    # 而不是笼统的「Cloudflare API 请求」。
    case "$2" in
        /user/tokens/verify) printf '验证 Cloudflare Token' ;;
        /zones\?*|/zones) printf '读取 Cloudflare 域名' ;;
        */dns_records*) printf '同步 Cloudflare DNS 记录' ;;
        */rulesets*) printf '校验 Cloudflare 规则权限' ;;
        */settings/*) printf '校验 Cloudflare 域名设置' ;;
        *tunnels*) printf 'Cloudflare Tunnel API' ;;
        /accounts*) printf '读取 Cloudflare 账户' ;;
        *) printf 'Cloudflare API 请求' ;;
    esac
}

cf_api_raw() {
    # $1 方法, $2 路径, $3 body（可空）。成功输出响应并返回 0；
    # 失败输出响应（可能为空）并返回 1，CF_HTTP_CODE 记录状态码。
    local method="$1" path="$2" body="${3:-}"
    if ! validate_cf_token "${CFG_TOKEN}"; then
        CF_HTTP_CODE="000"
        printf ''
        return 1
    fi
    local attempt=1 max_attempts=1
    [ "${method}" = "GET" ] && max_attempts=3
    local tmp_dir tmp_cfg tmp_out tmp_body http_code response
    # Token 配置进独立 0700 临时目录，不裸放 /tmp；
    # 残留由启动清理按属主 pid 收（见 make_secret_tmpdir）。
    tmp_dir="$(make_secret_tmpdir)" || {
        CF_HTTP_CODE="000"; printf ''; return 1; }
    tmp_cfg="${tmp_dir}/cf-curl.cfg"
    tmp_out="${tmp_dir}/cf-out"
    tmp_body="${tmp_dir}/cf-body"
    : > "${tmp_cfg}"; : > "${tmp_body}"
    chmod 600 "${tmp_cfg}" "${tmp_body}"
    printf '%s' "${body}" > "${tmp_body}"
    printf 'header = "Authorization: Bearer %s"\n' "${CFG_TOKEN}" > "${tmp_cfg}"
    printf 'header = "Content-Type: application/json"\n' >> "${tmp_cfg}"
    while :; do
        local curl_args=(-sS --connect-timeout 10 --max-time 30
            -K "${tmp_cfg}" -X "${method}" -o "${tmp_out}" -w '%{http_code}')
        [ -n "${body}" ] && curl_args+=(--data "@${tmp_body}")
        http_code="$(with_progress_tty "$(cf_api_label "${method}" "${path}")" \
            curl "${curl_args[@]}" "${CF_API_BASE}${path}" 2>/dev/null \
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
    rm -rf "${tmp_dir}"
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
    die "Cloudflare API 错误 (HTTP ${CF_HTTP_CODE}) ${method} ${path}: $(cf_error_text "${resp}")。检查 Token 权限（Zone Read + Zone DNS Edit，CDN 另需 Origin Rules Edit，Tunnel 另需 Account Cloudflare Tunnel Edit）。"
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

_cf_verify_and_list_zones_inner() {
    cf_verify_token || return 1
    cf_list_zones >/dev/null || return 2
    return 0
}

cf_verify_and_list_zones() {
    # 验证 Token + 列域名聚合为一个进度阶段（返回 1=验证
    # 失败 2=列域名失败），避免一串短请求逐个等提示延迟、
    # 整段空白。增 Tunnel 时用户实测漏提示即此处。
    with_progress_tty "读取 Cloudflare 域名" \
        _cf_verify_and_list_zones_inner
}

cf_zone_id_for() {
    # $1: zone 名。用已列出的 CF_ZONES_JSON 查，查不到再按名查 API。
    local id
    id="$(printf '%s' "${CF_ZONES_JSON}" \
        | jq -r --arg n "$1" '.[] | select(.name == $n) | .id // empty' | head -n 1)"
    if [ -z "${id}" ]; then
        local resp
        resp="$(cf_api GET "/zones?name=$(url_encode "$1")")"
        id="$(printf '%s' "${resp}" | jq -r '.result[0].id // empty')"
    fi
    [ -n "${id}" ] \
        || die "在 Cloudflare 找不到 zone: $1（Token 无权访问或域名未托管到 Cloudflare）。"
    printf '%s' "${id}"
}


cf_cleanup_probe_records() {
    # $1 zone_id，$2 force=1 时不看年龄全清（探针前/安装结束
    # 统一清理）；默认只清 1 小时前残留。固定名 + 旧版随机名，
    # 只删 content 为探针标记的记录，不碰用户同名 TXT。
    # 探针进程在 POST 与 DELETE 之间被 kill -9 时残留靠此清理。
    local zone_id="$1" force="${2:-0}" page=1 resp count ids id
    while :; do
        resp="$(cf_api_raw GET \
            "/zones/${zone_id}/dns_records?type=TXT&per_page=100&page=${page}")" \
            || return 1
        count="$(printf '%s' "${resp}" | jq '.result | length' 2>/dev/null || printf '0')"
        ids="$(printf '%s' "${resp}" | jq -r --argjson force "${force}" \
            '.result[]? | select(.content == "singbox-lite-probe"
                and (.name | test("^_singbox-lite-probe(-[0-9a-f]+)?(\\.|$)"))
                and ($force == 1
                     or ((.created_on // "") == "")
                     or (try ((.created_on | fromdateiso8601)
                               < (now - 3600)) catch true)))
             | .id' 2>/dev/null)"
        for id in ${ids}; do
            cf_api_raw DELETE "/zones/${zone_id}/dns_records/${id}" \
                >/dev/null 2>&1 || true
        done
        [ "${count}" -lt 100 ] && break
        page=$((page + 1))
        [ "${page}" -gt 20 ] && break
    done
    return 0
}

cf_probe_ruleset_edit() {
    # $1 zone_id, $2 ruleset_id。无副作用验证 Edit：读规则后
    # 原样 PUT 回。PUT 前重读比对：期间规则被并发改动则用
    # 新快照重试（最多 3 次），绝不拿旧快照覆盖他人新规则；
    # 持续变动返回 2（无法核实），PUT 被拒返回 1，成功 0。
    local zone_id="$1" rs_id="$2" attempt=1 resp rules fresh
    while [ "${attempt}" -le 3 ]; do
        resp="$(cf_api_raw GET "/zones/${zone_id}/rulesets/${rs_id}")" \
            || return 2
        rules="$(printf '%s' "${resp}" | jq -c '.result.rules // []')"
        resp="$(cf_api_raw GET "/zones/${zone_id}/rulesets/${rs_id}")" \
            || return 2
        fresh="$(printf '%s' "${resp}" | jq -c '.result.rules // []')"
        if ! cf_rules_equal "${fresh}" "${rules}"; then
            attempt=$((attempt + 1))
            continue
        fi
        if cf_api_raw PUT "/zones/${zone_id}/rulesets/${rs_id}" \
                "$(jq -cn --argjson r "${rules}" '{rules:$r}')" >/dev/null; then
            return 0
        fi
        return 1
    done
    return 2
}

cf_probe_zone() {
    with_progress_tty "校验 Cloudflare 域名权限" _cf_probe_zone_inner "$@"
}

_cf_probe_zone_inner() {
    # $1 zone_id, $2 是否需要 Origin Rules（1/0）。
    # 分层探针：读 DNS -> 写测试 TXT 再删 -> 规则集列表（分页）->
    # Origin/Cache Edit 无副作用写验证（已有 ruleset 时原样 PUT
    # 回去；无 ruleset 时无法无副作用验证，静默跳过、不提示，
    # 真设置失败时再明确报错）-> SSL 设置读 + 原值 PATCH 回去
    # 验 Zone Settings Edit。
    # 必需权限缺失写入 CF_MISSING_PERMISSIONS 并返回 1；
    # 可选权限（Zone Settings / Cache Rules）只有验证确认缺失
    # 才写入 CF_OPTIONAL_MISSING 不阻断；无法无副作用验证
    # （无 ruleset/并发修改/读失败）一律不提示，避免歧义，
    # 真设置失败时再提示手动设置。
    local zone_id="$1" need_origin="${2:-0}"
    CF_MISSING_PERMISSIONS=""
    CF_OPTIONAL_MISSING=""
    if ! cf_api_raw GET "/zones/${zone_id}/dns_records?per_page=1" >/dev/null; then
        CF_MISSING_PERMISSIONS="Zone DNS Read（读 DNS 记录）"
        return 1
    fi
    # 固定探针名 + 探针前统一清理残留（含 kill -9 留下的）：
    # 只删 content 为探针标记的记录，不碰用户同名 TXT。
    cf_cleanup_probe_records "${zone_id}" 1 || true
    local probe_name="_singbox-lite-probe"
    local body resp record_id
    body="$(jq -cn --arg name "${probe_name}" \
        '{type:"TXT",name:$name,content:"singbox-lite-probe",ttl:60}')"
    if resp="$(cf_api_raw POST "/zones/${zone_id}/dns_records" "${body}")"; then
        record_id="$(printf '%s' "${resp}" | jq -r '.result.id // empty')"
        if [ -n "${record_id}" ] \
            && ! cf_api_raw DELETE "/zones/${zone_id}/dns_records/${record_id}" >/dev/null 2>&1; then
            warn "Cloudflare 探针 TXT 记录删除失败（${probe_name}），下次探针会自动清理残留。"
        fi
    else
        CF_MISSING_PERMISSIONS="Zone DNS Edit（写 DNS 记录，建记录/DDNS/证书 DNS-01 都需要）"
        return 1
    fi
    if [ "${need_origin}" = "1" ]; then
        local all_rulesets=""
        if ! all_rulesets="$(cf_list_rulesets "${zone_id}")"; then
            CF_MISSING_PERMISSIONS="Origin Rules Read（读规则集失败，无法核实 Edit；CDN 需要 Origin Rules Read+Edit）"
            return 1
        fi
        # Origin Edit 验证：已有 origin ruleset 时原样 PUT 回去。
        local origin_id cache_id
        origin_id="$(cf_ruleset_id_for_phase "${all_rulesets}" "http_request_origin")"
        if [ -n "${origin_id}" ]; then
            local probe_rc=0
            cf_probe_ruleset_edit "${zone_id}" "${origin_id}" || probe_rc=$?
            if [ "${probe_rc}" -eq 1 ]; then
                CF_MISSING_PERMISSIONS="Origin Rules Edit（CDN 回源端口改写需要）"
                return 1
            elif [ "${probe_rc}" -eq 2 ]; then
                CF_MISSING_PERMISSIONS="Origin Rules Edit 无法核实（规则集正被并发修改或读取失败，请稍后重试）"
                return 1
            fi
        fi
        # 无 Origin ruleset 无法无副作用验证：不提示，
        # 设置 Origin Rule 真失败时会明确报错。
        # Cache Edit 验证（可选）：已有 cache ruleset 时原样 PUT。
        cache_id="$(cf_ruleset_id_for_phase "${all_rulesets}" "http_request_cache_settings")"
        if [ -n "${cache_id}" ]; then
            local cache_rc=0
            cf_probe_ruleset_edit "${zone_id}" "${cache_id}" || cache_rc=$?
            if [ "${cache_rc}" -eq 1 ]; then
                CF_OPTIONAL_MISSING="${CF_OPTIONAL_MISSING}Cache Rules Edit（CDN 秘密路径绕过缓存需要，可手动设置 Bypass）;"
            fi
            # cache_rc=2 无法核实：不提示，真设置失败再提示手动 Bypass。
        fi
        # 无 Cache ruleset 无法无副作用验证：不提示，
        # 设置 Cache Rule 真失败时会提示手动 Bypass。
    fi
    # Zone Settings Edit 验证（可选）：读当前 SSL 模式后原值 PATCH
    # 回去（语义无变化），只读权限会在 PATCH 时暴露。
    local ssl_resp ssl_value ssl_fresh ssl_attempt=1 ssl_done=0
    if ssl_resp="$(cf_api_raw GET "/zones/${zone_id}/settings/ssl")"; then
        ssl_value="$(printf '%s' "${ssl_resp}" | jq -r '.result.value // empty')"
        while [ -n "${ssl_value}" ] && [ "${ssl_attempt}" -le 3 ]; do
            # PATCH 前重读：值已被并发改动则以新值为准重试，
            # 绝不把旧值写回去覆盖他人改动
            ssl_resp="$(cf_api_raw GET "/zones/${zone_id}/settings/ssl")" \
                || break
            ssl_fresh="$(printf '%s' "${ssl_resp}" | jq -r '.result.value // empty')"
            if [ "${ssl_fresh}" != "${ssl_value}" ]; then
                ssl_value="${ssl_fresh}"
                ssl_attempt=$((ssl_attempt + 1))
                continue
            fi
            if cf_api_raw PATCH "/zones/${zone_id}/settings/ssl" \
                    "$(jq -cn --arg v "${ssl_value}" '{value:$v}')" >/dev/null; then
                ssl_done=1
            else
                CF_OPTIONAL_MISSING="${CF_OPTIONAL_MISSING}Zone Settings Edit（自动设 Full Strict 需要，可手动设置）;"
                ssl_done=1
            fi
            break
        done
        # 并发修改无法核实：不提示，真设置失败再提示手动设置。
    fi
    # 读 SSL 设置失败无法核实：不提示，自动设 Full Strict
    # 真失败时会提示手动设置。
    return 0
}

cf_find_records() {
    local resp
    resp="$(cf_api GET "/zones/$1/dns_records?type=$2&name=$(url_encode "$3")&per_page=100")"
    printf '%s' "${resp}" | jq -c '.result'
}

dns_overwrite_approved() {
    # $1 zone_id, $2 域名：冲突覆盖是否已确认。
    case "${DNS_OVERWRITE_APPROVED}" in
        *" $1:$2 "*) return 0 ;;
        *) return 1 ;;
    esac
}

dns_overwrite_approve() {
    dns_overwrite_approved "$1" "$2" \
        || DNS_OVERWRITE_APPROVED="${DNS_OVERWRITE_APPROVED}$1:$2 "
}

ensure_public_ips_for_dns_check() {
    # DNS 冲突判断要拿现有记录与本机 IP 比：未探测先探测并存入
    # CFG（来源 auto，与安装主流程同口径，后续直接复用不重探）。
    if [ -z "${CFG_PUBLIC_IPV4:-}" ]; then
        CFG_PUBLIC_IPV4="$(detect_public_ipv4 2>/dev/null || true)"
        [ -n "${CFG_PUBLIC_IPV4}" ] \
            && [ -z "${CFG_PUBLIC_IPV4_SOURCE:-}" ] \
            && CFG_PUBLIC_IPV4_SOURCE="auto"
    fi
    if [ -z "${CFG_PUBLIC_IPV6:-}" ]; then
        CFG_PUBLIC_IPV6="$(detect_public_ipv6 2>/dev/null || true)"
        [ -n "${CFG_PUBLIC_IPV6}" ] \
            && [ -z "${CFG_PUBLIC_IPV6_SOURCE:-}" ] \
            && CFG_PUBLIC_IPV6_SOURCE="auto"
    fi
    return 0
}

dns_conflict_rename() {
    # $1 camo|cdn|tunnel, $2 冲突域名。问新前缀并更新 CFG 域名；
    # 取消/EOF 返回 1。改名后调用方重新检查新域名 DNS。
    local kind="$1" old_name="$2" zone="" default="" answer="" new_name="" label=""
    case "${kind}" in
        camo) label="伪装" ;;
        cdn) label="CDN" ;;
        tunnel) label="Tunnel" ;;
    esac
    if [ "${kind}" = "camo" ]; then
        zone="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
        default="$(camo_company_prefix)"
        [ "${default}" = "$(domain_prefix_in_zone "${old_name}" "${zone}")" ] \
            && default=""
    elif [ "${kind}" = "tunnel" ]; then
        zone="${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}"
        default="$(random_tunnel_prefix "${zone}")"
    else
        zone="${CFG_ZONE}"
        default="$(random_cdn_prefix "${zone}")"
    fi
    while :; do
        if [ -n "${default}" ]; then
            printf '新%s前缀（只输前缀，回车=%s，完整域名为 %s.%s；@ 表示主域名本身，0 取消）: ' \
                "${label}" "${default}" "${default}" "${zone}"
        else
            printf '新%s前缀（只输前缀，完整域名为 <前缀>.%s；@ 表示主域名本身，0 取消）: ' \
                "${label}" "${zone}"
        fi
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="${default}"
        answer="$(normalize_domain "${answer}")"
        if ! validate_prefix "${answer}"; then
            printf '前缀不合法（字母/数字/连字符/点），请重输。\n\n'
            continue
        fi
        new_name="$(join_domain "${answer}" "${zone}")"
        if [ "${new_name}" = "${old_name}" ]; then
            printf '与冲突域名相同，请换一个前缀。\n\n'
            continue
        fi
        if { [ "${kind}" != "camo" ] && [ "${new_name}" = "${CFG_CAMO_DOMAIN:-}" ]; } \
            || { [ "${kind}" != "cdn" ] && [ "${new_name}" = "${CFG_CDN_DOMAIN:-}" ]; } \
            || { [ "${kind}" != "tunnel" ] && [ "${new_name}" = "${CFG_TUNNEL_DOMAIN:-}" ]; } \
            || [ "${new_name}" = "$(normalize_domain "${CFG_REALITY_TARGET:-}")" ]; then
            printf '新域名 %s 与另一自有域名/Reality 域名冲突，请换一个前缀。\n\n' \
                "${new_name}"
            continue
        fi
        if [ "${kind}" = "camo" ]; then
            CFG_CAMO_PREFIX="${answer}"; CFG_CAMO_DOMAIN="${new_name}"
            if [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -eq 1 ] \
                && [ "${new_name}" != "${BACKUP_CAMO_DOMAIN:-}" ]; then
                BACKUP_CAMO_REUSE_APPROVED=0
                log "已改名，备份证书域名 ${BACKUP_CAMO_DOMAIN} 不再复用（备份保留不动），新域名证书将重新签发。"
            fi
        elif [ "${kind}" = "tunnel" ]; then
            CFG_TUNNEL_PREFIX="${answer}"; CFG_TUNNEL_DOMAIN="${new_name}"
        else
            CFG_CDN_PREFIX="${answer}"; CFG_CDN_DOMAIN="${new_name}"
        fi
        log "已改名为 ${new_name}，重新检查 DNS。"
        return 0
    done
}

cf_check_one_dns_conflict() {
    # $1 zone_id, $2 域名。现有 DNS 指向本机直接用；指向别的
    # IP/CNAME/多条记录提示冲突，选项改名/覆盖确认/取消
    # （--yes 视为已确认覆盖）。取消/EOF 返回 1，不 die，
    # 调用方按上下文取消安装/修改。覆盖只记批准清单，真正删
    # CNAME/多条记录在 upsert 时（确认后、事务内）才执行。
    local zone_id="$1" name="$2" kind="" auto_redraws=0
    [ "${name}" = "${CFG_CAMO_DOMAIN:-}" ] && kind="camo"
    [ "${name}" = "${CFG_CDN_DOMAIN:-}" ] && kind="cdn"
    [ "${name}" = "${CFG_TUNNEL_DOMAIN:-}" ] && kind="tunnel"
    while :; do
        local cname_recs a_recs aaaa_recs
        cname_recs="$(cf_find_records "${zone_id}" CNAME "${name}")" || return 1
        a_recs="$(cf_find_records "${zone_id}" A "${name}")" || return 1
        aaaa_recs="$(cf_find_records "${zone_id}" AAAA "${name}")" || return 1
        local cname_count a_count aaaa_count
        cname_count="$(printf '%s' "${cname_recs}" | jq 'length')"
        a_count="$(printf '%s' "${a_recs}" | jq 'length')"
        aaaa_count="$(printf '%s' "${aaaa_recs}" | jq 'length')"
        if [ "${cname_count}" = "0" ] && [ "${a_count}" = "0" ] \
            && [ "${aaaa_count}" = "0" ]; then
            return 0
        fi
        ensure_public_ips_for_dns_check
        local conflicts="" mine=""
        if [ "${cname_count}" != "0" ]; then
            local cname_content
            cname_content="$(printf '%s' "${cname_recs}" | jq -r '.[0].content')"
            if [ "${kind}" = "tunnel" ] && [ "${cname_count}" = "1" ] \
                && [ -n "${CFG_TUNNEL_ID:-}" ] \
                && [ "${cname_content}" = "${CFG_TUNNEL_ID}.cfargotunnel.com" ] \
                && [ "${a_count}" = "0" ] && [ "${aaaa_count}" = "0" ]; then
                mine="${mine}CNAME -> ${cname_content}（本机隧道）；"
            else
                conflicts="${conflicts}CNAME -> $(printf '%s' "${cname_recs}" | jq -r '[.[].content] | join(", ")')；"
            fi
        fi
        if [ "${a_count}" -gt 1 ]; then
            conflicts="${conflicts}A 多条 -> $(printf '%s' "${a_recs}" | jq -r '[.[].content] | join(", ")')；"
        elif [ "${a_count}" = "1" ]; then
            local a_content
            a_content="$(printf '%s' "${a_recs}" | jq -r '.[0].content')"
            if [ -n "${CFG_PUBLIC_IPV4:-}" ] \
                && [ "${a_content}" = "${CFG_PUBLIC_IPV4}" ]; then
                mine="${mine}A -> ${a_content}；"
            else
                conflicts="${conflicts}A -> ${a_content}（本机 IPv4 ${CFG_PUBLIC_IPV4:-未探测到}）；"
            fi
        fi
        if [ "${aaaa_count}" -gt 1 ]; then
            conflicts="${conflicts}AAAA 多条 -> $(printf '%s' "${aaaa_recs}" | jq -r '[.[].content] | join(", ")')；"
        elif [ "${aaaa_count}" = "1" ]; then
            local aaaa_content
            aaaa_content="$(printf '%s' "${aaaa_recs}" | jq -r '.[0].content')"
            if [ -n "${CFG_PUBLIC_IPV6:-}" ] \
                && [ "${aaaa_content}" = "${CFG_PUBLIC_IPV6}" ]; then
                mine="${mine}AAAA -> ${aaaa_content}；"
            else
                conflicts="${conflicts}AAAA -> ${aaaa_content}（本机 IPv6 ${CFG_PUBLIC_IPV6:-未探测到}）；"
            fi
        fi
        if [ -z "${conflicts}" ]; then
            log "Cloudflare: ${name} 已有 DNS 记录且指向本机（${mine}），直接使用。"
            return 0
        fi
        if [ "${kind}" = "camo" ] && [ "${CAMO_PREFIX_AUTO:-0}" -eq 1 ] \
            && [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -ne 1 ] \
            && [ "${auto_redraws}" -lt 10 ]; then
            # 自动生成的前缀撞已用域名：不进冲突菜单，整套
            # 重抽公司名+前缀再查（最多 10 次）；手动输入的
            # 前缀不走这里，保持改名/覆盖/取消菜单。
            auto_redraws=$((auto_redraws + 1))
            log "伪装域名 ${name} 已有指向别处的 DNS 记录，自动避开已用域名，重新生成伪装公司名（第 ${auto_redraws}/10 次）。"
            redraw_camo_identity
            name="${CFG_CAMO_DOMAIN}"
            continue
        fi
        if [ "${ASSUME_YES}" -eq 1 ]; then
            warn "DNS 冲突: ${name} 现有记录指向别处（${conflicts}），--yes 已确认覆盖为本机 IP。"
            dns_overwrite_approve "${zone_id}" "${name}"
            return 0
        fi
        warn "DNS 冲突: ${name} 现有记录指向别处（${conflicts}），直接使用会把该域名流量切到本机。"
        local choice=""
        while :; do
            local dns_labels=()
            if [ -n "${kind}" ]; then
                dns_labels+=("1) 改名（换一个$(case "${kind}" in camo) printf '伪装' ;; cdn) printf 'CDN' ;; *) printf 'Tunnel' ;; esac)前缀）")
            fi
            dns_labels+=('2) 覆盖（把现有记录改指向本机，原指向失效）' '0) 取消')
            if ! menu_choose '' '0' '取消' '选择: ' "${dns_labels[@]}"; then
                log "已取消（输入结束），未做改动。"
                return 1
            fi
            choice="${MENU_CHOICE}"
            case "${choice}" in
                1)
                    [ -n "${kind}" ] || { invalid_input '请选 2/0。'; continue; }
                    dns_conflict_rename "${kind}" "${name}" || return 1
                    case "${kind}" in
                        camo) name="${CFG_CAMO_DOMAIN}" ;;
                        tunnel) name="${CFG_TUNNEL_DOMAIN}" ;;
                        *) name="${CFG_CDN_DOMAIN}" ;;
                    esac
                    break
                    ;;
                2)
                    dns_overwrite_approve "${zone_id}" "${name}"
                    log "已确认覆盖 ${name} 的现有 DNS 记录，执行时改指向本机。"
                    return 0
                    ;;
                0)
                    log "已取消，未做改动。"
                    return 1
                    ;;
                *)
                    if [ -n "${kind}" ]; then
                        invalid_input '请选 1/2/0。'
                    else
                        invalid_input '请选 2/0。'
                    fi
                    ;;
            esac
        done
    done
}

cf_check_dns_conflicts() {
    # 不包 with_progress_tty：inner 冲突时有交互菜单
    # （改名/覆盖/取消），spinner 后台刷 tty 会与菜单打架
    # （v3.2.1 实机：菜单出现后运行中行持续刷屏、选择无反应）。
    # inner 的 cf_api 调用各自已有 with_progress_tty。
    _cf_check_dns_conflicts_inner "$@"
}

_cf_check_dns_conflicts_inner() {
    # $1 zone_id, 其余为域名（伪装/CDN）。逐个冲突检测，
    # 任一取消返回 1。安装（含备份证书自动设置域名）、增协议、
    # 修改改域名共用同一逻辑。
    local zone_id="$1"; shift
    local name
    for name in "$@"; do
        [ -n "${name}" ] || continue
        cf_check_one_dns_conflict "${zone_id}" "${name}" || return 1
    done
    return 0
}

cf_upsert_record() {
    # $1 zone_id, $2 type(A/AAAA), $3 域名, $4 IP, $5 proxied
    local zone_id="$1" rtype="$2" name="$3" ip="$4" proxied_want="${5:-false}"
    local records count record_id current proxied body
    records="$(cf_find_records "${zone_id}" "${rtype}" "${name}")"
    count="$(printf '%s' "${records}" | jq 'length')"
    if [ "${count}" -gt 1 ] && dns_overwrite_approved "${zone_id}" "${name}"; then
        # 冲突时用户已确认覆盖：多条同类型记录全删后重建本机一条
        # （逐条记补偿日志，失败回滚恢复）。
        cf_delete_record_type "${zone_id}" "${rtype}" "${name}"
        records="[]"; count="0"
    fi
    body="$(jq -cn --arg type "${rtype}" --arg name "${name}" --arg ip "${ip}" \
        --argjson proxied "${proxied_want}" \
        '{type:$type,name:$name,content:$ip,ttl:300,proxied:$proxied}')"
    if [ "${count}" = "0" ]; then
        cf_journal_record "dns:${zone_id}:${rtype}:${name}" \
            "$(jq -cn --arg z "${zone_id}" --arg t "${rtype}" --arg n "${name}" \
                --arg nc "${ip}" \
                '{kind:"dns",zone_id:$z,type:$t,name:$n,existed:false,new_content:$nc}')"
        cf_api POST "/zones/${zone_id}/dns_records" "${body}" >/dev/null
        log "Cloudflare: 已创建 ${rtype} 记录 ${name} -> ${ip}（$([ "${proxied_want}" = "true" ] && printf '橙云' || printf '灰云')）"
    elif [ "${count}" = "1" ]; then
        record_id="$(printf '%s' "${records}" | jq -r '.[0].id')"
        current="$(printf '%s' "${records}" | jq -r '.[0].content')"
        proxied="$(printf '%s' "${records}" | jq -r '.[0].proxied')"
        if [ "${current}" = "${ip}" ] && [ "${proxied}" = "${proxied_want}" ]; then
            log "Cloudflare: ${rtype} 记录 ${name} -> ${ip} 已是最新，未改动"
        else
            cf_journal_record "dns:${zone_id}:${rtype}:${name}" \
                "$(printf '%s' "${records}" | jq -c --arg z "${zone_id}" \
                    --arg nc "${ip}" \
                    '{kind:"dns",zone_id:$z,type:.[0].type,name:.[0].name,
                      existed:true,id:.[0].id,content:.[0].content,
                      proxied:.[0].proxied,ttl:(.[0].ttl // 300),new_content:$nc}')"
            cf_api PUT "/zones/${zone_id}/dns_records/${record_id}" "${body}" >/dev/null
            log "Cloudflare: 已更新 ${rtype} 记录 ${name} -> ${ip}（$([ "${proxied_want}" = "true" ] && printf '橙云' || printf '灰云')）"
        fi
    else
        die "${name} 有 ${count} 条 ${rtype} 记录，无法确定更新哪条。请在 Cloudflare 清理到只剩一条再重试。"
    fi
}


cf_upsert_domain_ips() {
    # $1 zone_id, $2 域名, $3 proxied。按本机 v4/v6 建 A/AAAA。
    # 冲突覆盖已确认时先删同名 CNAME（记补偿日志），否则
    # A/AAAA 与 CNAME 不能共存、API 会拒绝创建；未探测到的
    # 地址族一并删旧记录，否则域名继续解析到旧主机（探测
    # 偶发失败误删的，DDNS 下一轮重建）。
    local zone_id="$1" name="$2" proxied="${3:-false}"
    if dns_overwrite_approved "${zone_id}" "${name}"; then
        cf_delete_record_type "${zone_id}" CNAME "${name}"
        [ -n "${CFG_PUBLIC_IPV4}" ] \
            || cf_delete_record_type "${zone_id}" A "${name}"
        [ -n "${CFG_PUBLIC_IPV6}" ] \
            || cf_delete_record_type "${zone_id}" AAAA "${name}"
    fi
    [ -n "${CFG_PUBLIC_IPV4}" ] \
        && cf_upsert_record "${zone_id}" A "${name}" "${CFG_PUBLIC_IPV4}" "${proxied}"
    [ -n "${CFG_PUBLIC_IPV6}" ] \
        && cf_upsert_record "${zone_id}" AAAA "${name}" "${CFG_PUBLIC_IPV6}" "${proxied}"
    return 0
}

cf_delete_record_type() {
    # $1 zone_id, $2 type, $3 域名。删该类型全部记录（记补偿日志）。
    local zone_id="$1" rtype="$2" name="$3" records id
    records="$(cf_find_records "${zone_id}" "${rtype}" "${name}")"
    for id in $(printf '%s' "${records}" | jq -r '.[].id'); do
        # key 带记录 id：同名同类型多条记录逐条记补偿，
        # 只记第一条会让回滚只恢复一条、其余被删记录丢失。
        cf_journal_record "dns:${zone_id}:${rtype}:${name}:${id}" \
            "$(printf '%s' "${records}" | jq -c --arg z "${zone_id}" --arg id "${id}" \
                '.[] | select(.id == $id) |
                 {kind:"dns",zone_id:$z,type:.type,name:.name,existed:true,
                  id:.id,content:.content,proxied:.proxied,ttl:(.ttl // 300)}')"
        cf_api DELETE "/zones/${zone_id}/dns_records/${id}" >/dev/null
        log "Cloudflare: 已删除 ${rtype} 记录 ${name} (${id})"
    done
}

cf_delete_domain_records() {
    local zone_id="$1" name="$2" rtype
    for rtype in A AAAA; do
        cf_delete_record_type "${zone_id}" "${rtype}" "${name}"
    done
}

cf_sync_domain_ips() {
    # $1 zone_id, $2 域名, $3 proxied, $4 IPv4 动作, $5 IPv6 动作。
    # 动作 upsert=建/更新，delete=删旧记录（地址族确认消失），
    # keep=探测失败保留期不动该族记录（不删也不重建）。
    # 不给动作时按 CFG_PUBLIC_IPv4/v6 是否为空推导（兼容旧调用）。
    local zone_id="$1" name="$2" proxied="${3:-false}"
    local act4="${4:-}" act6="${5:-}"
    [ -n "${act4}" ] || { [ -n "${CFG_PUBLIC_IPV4}" ] && act4=upsert || act4=delete; }
    [ -n "${act6}" ] || { [ -n "${CFG_PUBLIC_IPV6}" ] && act6=upsert || act6=delete; }
    case "${act4}" in
        upsert) cf_upsert_record "${zone_id}" A "${name}" "${CFG_PUBLIC_IPV4}" "${proxied}" ;;
        delete) cf_delete_record_type "${zone_id}" A "${name}" ;;
        keep) ;;
    esac
    case "${act6}" in
        upsert) cf_upsert_record "${zone_id}" AAAA "${name}" "${CFG_PUBLIC_IPV6}" "${proxied}" ;;
        delete) cf_delete_record_type "${zone_id}" AAAA "${name}" ;;
        keep) ;;
    esac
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

cf_ssl_quiet_marker() {
    # DDNS 定时 quiet 模式的降噪标记：同一 zone 同一结果只提示
    # 一次（权限不足时每 5 分钟刷一条「未知->Strict」警告没有
    # 信息量）。标记存状态目录，卸载随目录删除；确认已是
    # Strict 时清除，之后再出问题会重新提示一次。
    printf '%s/ssl-quiet-%s' "${ETC_DIR}" "$1"
}

cf_set_ssl_strict() {
    # $1 zone_id, $2 zone 名（提示文案）, $3 main|camo（原值记录到对应变量，
    # 卸载分别恢复）, $4=quiet 时降噪（DDNS 定时用：已 Strict
    # 静默；读不到当前值/设置失败只警告一次，见标记文件）。
    # 尽力设 Full (Strict)：橙云域名需要它，
    # 否则 Flexible 回源走 HTTP 会和源站 80->443 跳转打架。
    local zone_id="$1" zone_name="${2:-${CFG_ZONE}}" kind="${3:-main}" current=""
    local quiet=0 marker="" marker_val=""
    [ "${4:-}" = "quiet" ] && quiet=1
    marker="$(cf_ssl_quiet_marker "${kind}")"
    current="$(cf_get_ssl_mode "${zone_id}" || true)"
    if [ "${current}" = "strict" ]; then
        rm -f "${marker}" 2>/dev/null || true
        [ "${quiet}" -eq 1 ] \
            || log "Cloudflare: zone ${zone_name} SSL 模式已是 Full (Strict)。"
        return 0
    fi
    if [ -z "${current}" ]; then
        # 原值读不到就不改：改了 Strict 也没原值可恢复，
        # 卸载会误报恢复成功。警告手动设置（quiet 降噪同
        # PATCH 失败口径）。
        if [ "${quiet}" -eq 1 ]; then
            marker_val="$(cat "${marker}" 2>/dev/null || true)"
            if [ "${marker_val}" != "${zone_id} fail" ]; then
                warn "读不到 zone ${zone_name} 的 SSL 原模式，未自动修改。请手动到 Cloudflare 面板 SSL/TLS -> 概述确认加密模式为 Full (Strict)，否则橙云域名回源会失败。（DDNS 定时同步同状态只提示这一次）"
                mkdir -p "${ETC_DIR}" 2>/dev/null || true
                printf '%s fail\n' "${zone_id}" > "${marker}" 2>/dev/null || true
                chmod 600 "${marker}" 2>/dev/null || true
            fi
        else
            warn "读不到 zone ${zone_name} 的 SSL 原模式，未自动修改（改了也无法恢复原值）。请手动到 Cloudflare 面板 SSL/TLS -> 概述，把加密模式设为 Full (Strict)，否则橙云域名回源会失败。"
        fi
        return 0
    fi
    cf_journal_record "ssl:${zone_id}" \
        "$(jq -cn --arg z "${zone_id}" --arg o "${current}" \
            '{kind:"ssl",zone_id:$z,original:$o}')"
    if [ -n "${current}" ]; then
        if [ "${kind}" = "camo" ]; then
            [ -n "${CFG_CAMO_SSL_ORIGINAL}" ] || CFG_CAMO_SSL_ORIGINAL="${current}"
        else
            [ -n "${CFG_SSL_ORIGINAL}" ] || CFG_SSL_ORIGINAL="${current}"
        fi
    fi
    if [ "${quiet}" -ne 1 ]; then
        warn "将把 zone ${zone_name} 的 SSL 模式从 ${current:-未知} 改为 Full (Strict)。这是 Zone 级设置，会影响该域名下其他子域名。"
    fi
    if cf_api_raw PATCH "/zones/${zone_id}/settings/ssl" '{"value":"strict"}' >/dev/null; then
        if [ "${kind}" = "camo" ]; then
            CFG_CAMO_SSL_CHANGED=1
        else
            CFG_SSL_CHANGED=1
        fi
        if [ "${quiet}" -eq 1 ]; then
            # quiet 成功降为信息且同 zone 只报一次（当前值读不到
            # 时每轮都会走到这里，不能每 5 分钟刷一条）。
            marker_val="$(cat "${marker}" 2>/dev/null || true)"
            if [ "${marker_val}" != "${zone_id} ok" ]; then
                log "Cloudflare: zone ${zone_name} SSL 模式已确保为 Full (Strict)（DDNS 同步；同状态不再重复提示）。"
                mkdir -p "${ETC_DIR}" 2>/dev/null || true
                printf '%s ok\n' "${zone_id}" > "${marker}" 2>/dev/null || true
                chmod 600 "${marker}" 2>/dev/null || true
            fi
        elif [ "${kind}" = "camo" ]; then
            log "Cloudflare: zone ${zone_name} SSL 模式已设为 Full (Strict)（原值 ${CFG_CAMO_SSL_ORIGINAL:-未知} 已记录，卸载时可恢复）。"
        else
            log "Cloudflare: zone ${zone_name} SSL 模式已设为 Full (Strict)（原值 ${CFG_SSL_ORIGINAL:-未知} 已记录，卸载时可恢复）。"
        fi
    elif [ "${quiet}" -eq 1 ]; then
        marker_val="$(cat "${marker}" 2>/dev/null || true)"
        if [ "${marker_val}" != "${zone_id} fail" ]; then
            warn "未能自动设置 Cloudflare SSL 模式（Token 可能缺 Zone Settings 权限，当前模式${current:-未知}）。请手动到 Cloudflare 面板 SSL/TLS -> 概述，把 zone ${zone_name} 加密模式设为 Full (Strict)，否则橙云域名回源会失败。（DDNS 定时同步同状态只提示这一次）"
            mkdir -p "${ETC_DIR}" 2>/dev/null || true
            printf '%s fail\n' "${zone_id}" > "${marker}" 2>/dev/null || true
            chmod 600 "${marker}" 2>/dev/null || true
        fi
    else
        warn "未能自动设置 Cloudflare SSL 模式（Token 可能缺 Zone Settings Edit 权限）。请手动到 Cloudflare 面板 SSL/TLS -> 概述，把 zone ${zone_name} 加密模式设为 Full (Strict)，否则橙云域名回源会失败。"
    fi
}

cf_ensure_ssl_strict_for_proxied() {
    # $1=quiet 透传（DDNS 定时同步用，避免每 5 分钟刷日志）
    # 有橙云域名就确保对应 zone 为 Full (Strict)：CDN 恒橙云；
    # 伪装域名仅主端口 443 时橙云。伪装分开主域名时单独处理伪装 zone。
    local need_main=0
    feature_enabled cdn && need_main=1
    if [ "$(domain_proxied)" = "true" ]; then
        if feature_enabled camo; then
            if separate_camo_zone; then
                [ -n "${CFG_CAMO_ZONE_ID}" ] \
                    || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_set_ssl_strict "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_ZONE}" camo "${1:-}"
            else
                need_main=1
            fi
        fi
    fi
    if [ "${need_main}" -eq 1 ]; then
        [ -n "${CFG_ZONE_ID}" ] || CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        cf_set_ssl_strict "${CFG_ZONE_ID}" "${CFG_ZONE}" main "${1:-}"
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
    # 记反向补偿（original=strict）：删除事务后续失败回滚时
    # 把 SSL 设回 Strict，与恢复的本地功能/DNS 一致。key 与
    # 设 Strict 时的 ssl:<zone> 分开，防补偿日志去重撞车。
    cf_journal_record "ssl-restore:${zone_id}" \
        "$(jq -cn --arg z "${zone_id}" \
            '{kind:"ssl",zone_id:$z,original:"strict"}')"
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
        return 1
    fi
}

cf_machine_suffix() {
    # 规则 ref 的机器标识后缀：同 zone 多台机器各用各的 ref，
    # 不再互相覆盖。优先 /etc/machine-id，其次主机名+公网 IP；
    # SINGBOX_LITE_MACHINE_ID 可覆盖（测试/克隆机区分）。
    local seed="${SINGBOX_LITE_MACHINE_ID:-}"
    if [ -z "${seed}" ] && [ -r /etc/machine-id ]; then
        seed="$(cat /etc/machine-id 2>/dev/null || true)"
    fi
    [ -n "${seed}" ] || seed="$(hostname 2>/dev/null || printf 'unknown')-${CFG_PUBLIC_IPV4:-}"
    printf '%s' "${seed}" | openssl dgst -sha256 2>/dev/null \
        | awk '{print substr($NF, 1, 8)}'
}

cf_rule_ref() {
    # $1 origin|cache。输出本机专属 ref。
    printf 'singbox_lite_cdn_%s_%s' "$1" "$(cf_machine_suffix)"
}

cf_list_rulesets() {
    # $1 zone_id。分页拉完全部 rulesets，输出 JSON 数组。
    # 失败返回 1（探针用，不 die）。
    local zone_id="$1" page=1 all="[]" resp count
    while :; do
        resp="$(cf_api_raw GET "/zones/${zone_id}/rulesets?per_page=50&page=${page}")" \
            || return 1
        count="$(printf '%s' "${resp}" | jq '.result | length' 2>/dev/null || printf '0')"
        all="$(printf '%s' "${resp}" | jq -c --argjson all "${all}" \
            '$all + (.result // [])' 2>/dev/null || printf '%s' "${all}")"
        [ "${count}" -lt 50 ] && break
        page=$((page + 1))
        [ "${page}" -gt 20 ] && break
    done
    printf '%s' "${all}"
}

cf_ruleset_id_for_phase() {
    # $1 rulesets JSON 数组, $2 phase。输出 zone kind 的 ruleset id。
    printf '%s' "$1" | jq -r --arg phase "$2" \
        '.[] | select(.phase == $phase and .kind == "zone") | .id' 2>/dev/null | head -n 1
}

# Rulesets 通用增删：只动自己 ref 的规则，保留他人规则。
# read-modify-write 并发防护：PUT 前重读比对快照，期间被
# 并发改动则基于新快照重试（最多 3 次），不拿旧快照覆盖
# 他人新规则；PUT 后重读核对自有规则与他人规则都在。
# 自有规则插到最前：Origin/Cache 规则按序首条命中，用户
# 的宽泛规则排在前面会遮蔽 CDN 主机规则使其不生效；
# 自有规则表达式只匹配 CDN 域名（Cache 还限定秘密路径），
# 置前不影响其它域名，用户规则相对顺序保持不变。
cf_ruleset_get_rules() {
    # $1 zone_id, $2 ruleset_id。输出 rules JSON 数组。
    local resp
    resp="$(cf_api GET "/zones/$1/rulesets/$2")"
    printf '%s' "${resp}" | jq -c '.result.rules // []'
}

cf_rules_normalized() {
    # stdin: rules JSON。输出剥掉服务端元数据后的紧凑 JSON。
    # Cloudflare 每次 PUT 都会给规则重新分配 id、递增 version、
    # 更新 last_updated/created_on/modified_on（action_parameters
    # 等嵌套对象里也可能带）；拿 PUT 前快照与 PUT 后重读做
    # 字节级/深比较时不排除这些字段，会把自己的写入误判成
    # 并发修改、重试 3 次后误报冲突。语义字段（ref/expression/
    # action/action_parameters/description/enabled 等）全保留。
    # -S 键排序：API 返回的键序与本地构造的 new_rules 可能不同，
    # 不排序做字符串比对会误判并发冲突。jq 失败原样返回非零，
    # 不兜底输出 null——否则两端都异常时会误判相等。
    jq -cS 'walk(if type == "object"
        then del(.id, .version, .last_updated,
                 .created_on, .modified_on)
        else . end)' 2>/dev/null
}

cf_rules_equal() {
    # $1 $2: rules JSON 数组。排除服务端元数据后相等返回 0；
    # 任一归一化失败（非法 JSON）返回 1，不误判相等。
    local a b
    a="$(printf '%s' "$1" | cf_rules_normalized)" || return 1
    b="$(printf '%s' "$2" | cf_rules_normalized)" || return 1
    [ "${a}" = "${b}" ]
}

cf_ruleset_upsert_rule() {
    # $1 zone_id, $2 phase, $3 rule JSON（含 ref）
    local zone_id="$1" phase="$2" rule="$3"
    local ruleset_id rules new_rules body all_rulesets attempt=1 fresh
    while [ "${attempt}" -le 3 ]; do
        all_rulesets="$(cf_list_rulesets "${zone_id}")" \
            || die "Cloudflare API 错误: 列出 rulesets 失败（Token 可能缺 Origin/Cache Rules Read 权限）。"
        ruleset_id="$(cf_ruleset_id_for_phase "${all_rulesets}" "${phase}")"
        if [ -z "${ruleset_id}" ]; then
            cf_journal_record "ruleset:${zone_id}:${phase}" \
                "$(jq -cn --arg z "${zone_id}" --arg ph "${phase}" \
                    '{kind:"ruleset",zone_id:$z,phase:$ph,ruleset_id:"",old_rules:[]}')"
            body="$(jq -cn --arg phase "${phase}" --argjson rule "${rule}" \
                '{name:"singbox-lite",kind:"zone",phase:$phase,rules:[$rule]}')"
            cf_api POST "/zones/${zone_id}/rulesets" "${body}" >/dev/null
            return 0
        fi
        rules="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        cf_journal_record "ruleset:${zone_id}:${phase}" \
            "$(jq -cn --arg z "${zone_id}" --arg ph "${phase}" \
                --arg id "${ruleset_id}" --argjson old "${rules}" \
                '{kind:"ruleset",zone_id:$z,phase:$ph,ruleset_id:$id,old_rules:$old}')"
        # 自有规则置前，其余规则原序保留
        new_rules="$(printf '%s' "${rules}" | jq -c --argjson rule "${rule}" \
            '[$rule] + [.[] | select(.ref != $rule.ref)]')"
        # PUT 前重读：快照已变则重试，不覆盖并发改动
        # （比较排除 id/version/last_updated 等服务端元数据）
        fresh="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        if ! cf_rules_equal "${fresh}" "${rules}"; then
            attempt=$((attempt + 1))
            continue
        fi
        body="$(jq -cn --argjson rules "${new_rules}" '{rules:$rules}')"
        cf_api PUT "/zones/${zone_id}/rulesets/${ruleset_id}" "${body}" >/dev/null
        # PUT 后核对：自有规则在首位、语义字段与提交一致，
        # 且他人规则一条不少、原序保留；比较一律排除服务端
        # 元数据（PUT 后 id/version/last_updated 必变，不排除
        # 会把自己的写入误判并发、3 次后误报冲突）。
        # 不符（并发写入交错）基于最新状态重试修复
        fresh="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        if printf '%s' "${fresh}" | jq -e --argjson rule "${rule}" \
                '.[0].ref == $rule.ref
                 and .[0].expression == $rule.expression
                 and .[0].action == $rule.action
                 and ((.[0].action_parameters // null)
                      == ($rule.action_parameters // null))
                 and ((.[0].description // "")
                      == ($rule.description // ""))' \
                >/dev/null 2>&1 \
            && cf_rules_equal \
                "$(printf '%s' "${fresh}" | jq -c --argjson rule "${rule}" \
                    '[.[] | select(.ref != $rule.ref)]')" \
                "$(printf '%s' "${rules}" | jq -c --argjson rule "${rule}" \
                    '[.[] | select(.ref != $rule.ref)]')"; then
            return 0
        fi
        attempt=$((attempt + 1))
    done
    die "Cloudflare ${phase} 规则集正被并发修改，3 次重试仍冲突，已停止（未覆盖他人规则）。稍后重试，或手动确认 singbox-lite 规则。"
}

cf_ruleset_remove_rule() {
    # $1 zone_id, $2 phase, $3 ref
    local zone_id="$1" phase="$2" ref="$3"
    local ruleset_id rules new_rules body all_rulesets attempt=1 fresh
    while [ "${attempt}" -le 3 ]; do
        # 列 rulesets 失败不能当已删：返回 1，卸载/删 CDN
        # 据此报未清干净，不宣称 Cloudflare 侧已清理。
        all_rulesets="$(cf_list_rulesets "${zone_id}")" || return 1
        ruleset_id="$(cf_ruleset_id_for_phase "${all_rulesets}" "${phase}")"
        [ -n "${ruleset_id}" ] || return 0
        rules="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        new_rules="$(printf '%s' "${rules}" | jq -c --arg ref "${ref}" \
            '[.[] | select(.ref != $ref)]')"
        if [ "$(printf '%s' "${rules}" | jq 'length')" = \
             "$(printf '%s' "${new_rules}" | jq 'length')" ]; then
            return 0
        fi
        cf_journal_record "ruleset:${zone_id}:${phase}" \
            "$(jq -cn --arg z "${zone_id}" --arg ph "${phase}" \
                --arg id "${ruleset_id}" --argjson old "${rules}" \
                '{kind:"ruleset",zone_id:$z,phase:$ph,ruleset_id:$id,old_rules:$old}')"
        fresh="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        if ! cf_rules_equal "${fresh}" "${rules}"; then
            attempt=$((attempt + 1))
            continue
        fi
        body="$(jq -cn --argjson rules "${new_rules}" '{rules:$rules}')"
        cf_api PUT "/zones/${zone_id}/rulesets/${ruleset_id}" "${body}" >/dev/null
        fresh="$(cf_ruleset_get_rules "${zone_id}" "${ruleset_id}")"
        # PUT 后剩余规则的 id/version/last_updated 会被服务端
        # 更新，比较须排除元数据，否则误判并发重试后误报
        if cf_rules_equal "${fresh}" "${new_rules}"; then
            log "Cloudflare: 已删除 singbox-lite 的 ${phase} 规则 (${ref})，其他规则保留。"
            return 0
        fi
        attempt=$((attempt + 1))
    done
    die "Cloudflare ${phase} 规则集正被并发修改，3 次重试仍冲突，已停止（未覆盖他人规则）。稍后重试。"
}

cf_set_cdn_rules() {
    # $1 zone_id。Origin Rule 改回源端口 + Cache Rule 秘密路径绕过缓存。
    local zone_id="$1" origin_rule cache_rule
    origin_rule="$(jq -cn --arg host "${CFG_CDN_DOMAIN}" \
        --arg ref "$(cf_rule_ref origin)" \
        --argjson port "${CFG_CDN_ORIGIN_PORT}" \
        '{ref:$ref,
          description:"singbox-lite CDN origin port",
          expression:("http.host eq \"" + $host + "\""),
          action:"route",
          action_parameters:{origin:{port:$port}}}')"
    cf_ruleset_upsert_rule "${zone_id}" "http_request_origin" "${origin_rule}"
    log "Cloudflare: Origin Rule 已设置（${CFG_CDN_DOMAIN} 回源端口 ${CFG_CDN_ORIGIN_PORT}，自有规则置前确保生效，他人规则保留原序）。"
    cache_rule="$(jq -cn --arg host "${CFG_CDN_DOMAIN}" --arg path "${CFG_CDN_PATH}" \
        --arg ref "$(cf_rule_ref cache)" \
        '{ref:$ref,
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
    # 只删本机 ref；旧版固定 ref 可能是同 zone 另一台机器的，
    # 不擅自删（手动清理提示里会列出）。
    local zone_id="$1"
    local fail=0
    cf_ruleset_remove_rule "${zone_id}" "http_request_origin" "$(cf_rule_ref origin)" || fail=1
    cf_ruleset_remove_rule "${zone_id}" "http_request_cache_settings" "$(cf_rule_ref cache)" || fail=1
    [ "${fail}" -eq 0 ]
}


# ---------- Cloudflare Tunnel（可选，选了才建） ----------
# VLESS+WS 经 cloudflared 主动连 Cloudflare：客户端连优选域名
# 443、SNI/Host 为 Tunnel 域名，ingress 按路径分流：秘密
# WS 路径转发到本机 127.0.0.1:10447 的 sing-box WS 入站，
# 根路径等其余路径回内部伪装站（无伪装站回 404），探测
# 看到正常门户页、不被 bad path 掐断。不选 tunnel 不装
# cloudflared、不建隧道/DNS、不留状态。隧道远程管理
# （config_src=cloudflare），ingress 由 API 下发；运行 token
# 只存 0600 文件，unit 用 --token-file，不进 argv/日志。

validate_tunnel_name() {
    case "$1" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    case "$1" in [A-Za-z0-9]*) ;; *) return 1 ;; esac
    [ "${#1}" -le 64 ]
}

default_tunnel_name() {
    # 默认隧道名「国家-VPS公司名」（如 US-XTOM）：优先已定节点名
    # 前缀去掉国旗，其次自动探测，查不到回退主机名。
    local base=""
    base="$(normalize_node_name_prefix "${CFG_NODE_NAME_PREFIX:-}")"
    # 去掉国旗 emoji + 空格（区域指示符 UTF-8 字节）
    base="$(printf '%s' "${base}" | sed 's/^[^A-Za-z0-9]*//')"
    if [ -z "${base}" ]; then
        base="$(auto_node_name_prefix 2>/dev/null || true)"
        base="$(printf '%s' "${base}" | sed 's/^[^A-Za-z0-9]*//')"
    fi
    [ -n "${base}" ] || base="$(hostname_prefix)"
    base="$(printf '%s' "${base}" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-64)"
    base="$(printf '%s' "${base}" | sed 's/^[-._]*//; s/[-._]*$//')"
    [ -n "${base}" ] || base="singbox-lite"
    printf '%s' "${base}"
}

ensure_tunnel_name() {
    [ -n "${CFG_TUNNEL_NAME}" ] || CFG_TUNNEL_NAME="$(default_tunnel_name)"
    validate_tunnel_name "${CFG_TUNNEL_NAME}" \
        || die "Tunnel 名称不合法: ${CFG_TUNNEL_NAME}（1-64 位字母/数字/连字符/下划线/点，字母或数字开头）"
}

prompt_tunnel_name() {
    # 回车默认国家+公司名，也可自定；0 返回。直接写 CFG。
    local default answer=""
    default="${CFG_TUNNEL_NAME:-$(default_tunnel_name)}"
    while :; do
        printf 'Tunnel 名称（回车=%s，国家+VPS公司名；也可自定，0 返回）: ' \
            "${default}" >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="${default}"
        if validate_tunnel_name "${answer}"; then
            CFG_TUNNEL_NAME="${answer}"
            return 0
        fi
        printf 'Tunnel 名称不合法（1-64 位字母/数字/连字符/下划线/点，字母或数字开头），请重输。\n\n' >&2
    done
}

random_tunnel_prefix() {
    # $1 主域名。tunnel+8位十六进制，与本机已有域名冲突重生成。
    local zone="$1" cand domain i
    for i in $(seq 1 20); do
        cand="tunnel$(openssl rand -hex 4)"
        domain="$(join_domain "${cand}" "${zone}")"
        case "${domain}" in
            "${CFG_CAMO_DOMAIN:-}"|"${CFG_CDN_DOMAIN:-}"|"${CFG_TUNNEL_DOMAIN:-}"|"${CFG_REALITY_TARGET:-}") continue ;;
        esac
        validate_prefix "${cand}" || continue
        printf '%s' "${cand}"
        return 0
    done
    printf 'tunnel%s' "$(openssl rand -hex 6)"
}

prompt_tunnel_prefix() {
    # $1 主域名。回车随机，也可自输；0 返回。
    local zone="$1" default answer=""
    default="${CFG_TUNNEL_PREFIX:-$(random_tunnel_prefix "${zone}")}"
    while :; do
        printf 'Tunnel 域名前缀（只输前缀，回车=随机 %s，完整域名为 %s.%s；@ 表示主域名本身，0 返回）: ' \
            "${default}" "${default}" "${zone}" >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="${default}"
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            printf '%s' "${answer}"
            return 0
        fi
        printf '前缀不合法（字母/数字/连字符/点），请重输。\n\n' >&2
    done
}

cf_account_id_for_zone() {
    with_progress_tty "读取 Cloudflare 账户" _cf_account_id_for_zone_inner "$@"
}

_cf_account_id_for_zone_inner() {
    # $1 zone 名 -> account id（zone 所属账户）。优先已列 zones，
    # 其次按名查 zone，最后 /accounts 取第一个。
    local id=""
    id="$(printf '%s' "${CF_ZONES_JSON}" \
        | jq -r --arg n "$1" '.[] | select(.name == $n) | .account.id // empty' \
        | head -n 1)"
    if [ -z "${id}" ]; then
        local resp
        resp="$(cf_api_raw GET "/zones?name=$(url_encode "$1")" 2>/dev/null || true)"
        id="$(printf '%s' "${resp}" | jq -r '.result[0].account.id // empty' 2>/dev/null || true)"
    fi
    if [ -z "${id}" ]; then
        local resp2
        resp2="$(cf_api_raw GET "/accounts?per_page=1" 2>/dev/null || true)"
        id="$(printf '%s' "${resp2}" | jq -r '.result[0].id // empty' 2>/dev/null || true)"
    fi
    [ -n "${id}" ] || return 1
    printf '%s' "${id}"
}

cf_probe_tunnel() {
    with_progress_tty "校验 Cloudflare Tunnel 权限" _cf_probe_tunnel_inner "$@"
}

_cf_probe_tunnel_inner() {
    # $1 account_id。只读列隧道探权限；失败写 CF_MISSING_PERMISSIONS。
    if ! cf_api_raw GET "/accounts/$1/cfd_tunnel?is_deleted=false&per_page=1" >/dev/null; then
        CF_MISSING_PERMISSIONS="Account Cloudflare Tunnel Edit（账户 → Cloudflare Tunnel → 编辑，建/删隧道需要）"
        return 1
    fi
    # Cloudflare 对无账户级权限的 Token 列隧道返回 success
    # 空列表，上面探针会误判通过、到创建才报 10000
    # （v2.8.18 实机）。再查 Token 可见账户列表：查询成功、
    # 列表非空却不含目标账户 = 账户级权限确未生效，提前
    # 拦截。列表为空或查询失败不拦截：只有 Tunnel Edit、
    # 缺 Account Settings Read 的 Token /accounts 也可能
    # 为空/失败，不能误杀能正常建隧道的 Token，那种情况
    # 靠创建失败文案提示。
    local page=1 resp count total_pages seen=0
    while [ "${page}" -le 20 ]; do
        resp="$(cf_api_raw GET "/accounts?per_page=50&page=${page}" 2>/dev/null)" \
            || return 0
        count="$(printf '%s' "${resp}" | jq '.result | length' 2>/dev/null || printf '0')"
        case "${count}" in ''|*[!0-9]*) return 0 ;; esac
        seen=$((seen + count))
        if printf '%s' "${resp}" \
            | jq -e --arg a "$1" '.result[]? | select(.id == $a)' >/dev/null 2>&1; then
            return 0
        fi
        total_pages="$(printf '%s' "${resp}" \
            | jq -r '.result_info.total_pages // 1' 2>/dev/null || printf '1')"
        case "${total_pages}" in ''|*[!0-9]*) total_pages=1 ;; esac
        [ "${page}" -ge "${total_pages}" ] && break
        page=$((page + 1))
    done
    if [ "${seen}" -gt 0 ]; then
        CF_MISSING_PERMISSIONS="Account Cloudflare Tunnel Edit 且 Account Resources 包含主域名所属账户（Token 可见账户列表不含该账户，账户级权限未生效，检查 Token 的 Account Resources 与 Tunnel Edit）"
        return 1
    fi
    return 0
}

cf_tunnel_delete_api() {
    # $1 account_id $2 tunnel_id。先断连接再删隧道（best-effort）。
    cf_api_raw DELETE "/accounts/$1/cfd_tunnel/$2/connections" >/dev/null 2>&1 || true
    cf_api_raw DELETE "/accounts/$1/cfd_tunnel/$2" >/dev/null 2>&1
}

tunnel_fallback_service() {
    # Tunnel 域名非秘密路径的去处：有伪装站回内部 HTTP 伪装站
    # （127.0.0.1:18080，与 Hy2 masquerade 同一服务，边缘已
    # 终止 TLS、本机明文回环即可），浏览器/探测看到正常门户
    # 页，不再进 WS 入站被 bad path 掐断暴露特征。无伪装站
    # （旧无 camo 形态后加 Tunnel）回普通 404，同样不掐断。
    if feature_enabled camo; then
        printf 'http://127.0.0.1:%s' "${INTERNAL_HTTP_PORT}"
    else
        printf 'http_status:404'
    fi
}

cf_tunnel_ingress_body() {
    # $1 主机名（默认 CFG_TUNNEL_DOMAIN）$2 秘密路径（默认
    # CFG_TUNNEL_PATH）。ingress 按序首命中：秘密 WS 路径
    # 精确匹配 -> sing-box WS 入站；同域名其余路径（根路径
    # 等）-> 伪装站/404；其他主机名 -> 404。path 是正则，
    # 秘密路径的正则元字符须转义并锚定首尾，只认完整路径。
    local host="${1:-${CFG_TUNNEL_DOMAIN}}" path="${2:-${CFG_TUNNEL_PATH}}"
    local regex
    regex="^$(printf '%s' "${path}" | sed 's/[][\\.^$*+?(){}|]/\\&/g')$"
    jq -cn --arg host "${host}" --arg path "${regex}" \
        --arg svc "http://127.0.0.1:${INTERNAL_TUNNEL_WS_PORT}" \
        --arg fallback "$(tunnel_fallback_service)" \
        '{config:{ingress:[{hostname:$host,path:$path,service:$svc},
                           {hostname:$host,service:$fallback},
                           {service:"http_status:404"}]}}'
}

cf_upsert_tunnel_dns() {
    # $1 zone_id。Tunnel 域名 CNAME -> <id>.cfargotunnel.com 橙云。
    # 冲突覆盖已确认时先删同名 A/AAAA（记补偿日志）。
    local zone_id="$1" target="${CFG_TUNNEL_ID}.cfargotunnel.com"
    if dns_overwrite_approved "${zone_id}" "${CFG_TUNNEL_DOMAIN}"; then
        cf_delete_record_type "${zone_id}" A "${CFG_TUNNEL_DOMAIN}"
        cf_delete_record_type "${zone_id}" AAAA "${CFG_TUNNEL_DOMAIN}"
    fi
    cf_upsert_record "${zone_id}" CNAME "${CFG_TUNNEL_DOMAIN}" "${target}" true
}

_cf_ensure_tunnel_inner() {
    # 建/复用隧道 + ingress + DNS + token 落盘。调用前须已定
    # CFG_TUNNEL_ZONE/DOMAIN/NAME，zone 已探针。事务内调用：
    # 新建隧道记补偿日志，失败回滚删隧道与 DNS。
    ensure_tunnel_name
    [ -n "${CFG_TUNNEL_ZONE_ID}" ] \
        || CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
    # account id 每次现取比对：存量值可能来自旧 Token/旧 zone
    # （换 Token 后增 Tunnel、选了与探针时不同的主域名），
    # 拿旧 account id + 新 Token 建隧道必报 10000（v2.8.17）。
    local fresh_account=""
    fresh_account="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE}" || true)"
    [ -n "${fresh_account}" ] && CFG_CF_ACCOUNT_ID="${fresh_account}"
    if [ -z "${CFG_CF_ACCOUNT_ID}" ]; then
        die "查不到 Tunnel 主域名 ${CFG_TUNNEL_ZONE} 所属 Cloudflare 账户，无法建隧道。检查 Token 的 Account 权限（Cloudflare Tunnel Edit 须包含该账户）。"
    fi
    if ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
        die "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS}。请给 Token 补上该权限后重试。"
    fi
    prepare_secrets "${BIN_PATH}"
    local resp="" token="" tunnel_created=0
    if [ -n "${CFG_TUNNEL_ID}" ]; then
        resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}" 2>/dev/null || true)"
        if ! printf '%s' "${resp}" | jq -e '.success == true and (.result.deleted_at // null) == null' >/dev/null 2>&1; then
            warn "状态里的 Tunnel ${CFG_TUNNEL_ID} 在 Cloudflare 已不存在，将重新创建。"
            CFG_TUNNEL_ID=""
        fi
    fi
    if [ -z "${CFG_TUNNEL_ID}" ]; then
        # 同名未删隧道复用（重装/修复幂等，不重复建）
        resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel?name=$(url_encode "${CFG_TUNNEL_NAME}")&is_deleted=false" 2>/dev/null || true)"
        CFG_TUNNEL_ID="$(printf '%s' "${resp}" \
            | jq -r --arg n "${CFG_TUNNEL_NAME}" \
                '[.result[]? | select(.name == $n and (.deleted_at // null) == null)][0].id // empty' \
            2>/dev/null || true)"
        if [ -n "${CFG_TUNNEL_ID}" ]; then
            log "Cloudflare: 复用已有 Tunnel ${CFG_TUNNEL_NAME}。"
        else
            local body
            body="$(jq -cn --arg n "${CFG_TUNNEL_NAME}" \
                '{name:$n,config_src:"cloudflare"}')"
            if ! resp="$(cf_api_raw POST "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel" "${body}")"; then
                die "创建 Cloudflare Tunnel 失败 (HTTP ${CF_HTTP_CODE}): $(cf_error_text "${resp}")。排查：Token 权限须为 Account Cloudflare Tunnel Edit（不是 Read），且 Account Resources 须包含主域名 ${CFG_TUNNEL_ZONE} 所属账户；刚换过 Token 的话确认新 Token 的账户范围覆盖该账户。"
            fi
            CFG_TUNNEL_ID="$(printf '%s' "${resp}" | jq -r '.result.id // empty')"
            token="$(printf '%s' "${resp}" | jq -r '.result.token // empty')"
            [ -n "${CFG_TUNNEL_ID}" ] \
                || die "创建 Cloudflare Tunnel 响应缺少隧道 ID，已停止。"
            tunnel_created=1
            cf_journal_record "tunnel:${CFG_TUNNEL_ID}" \
                "$(jq -cn --arg a "${CFG_CF_ACCOUNT_ID}" \
                    --arg id "${CFG_TUNNEL_ID}" --arg n "${CFG_TUNNEL_NAME}" \
                    '{kind:"tunnel",account_id:$a,tunnel_id:$id,name:$n}')"
            log "Cloudflare: 已创建 Tunnel ${CFG_TUNNEL_NAME}。"
        fi
    fi
    # 复用已有隧道时先快照原 ingress 记补偿日志：PUT 会整表
    # 覆盖，原配置可能承载其他 hostname/路径，事务失败回滚
    # 须能原样恢复。新建隧道回滚直接删隧道，不需要。
    if [ "${tunnel_created}" -eq 0 ]; then
        resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}/configurations" 2>/dev/null || true)"
        if printf '%s' "${resp}" | jq -e '.success == true' >/dev/null 2>&1; then
            cf_journal_record "tunnel-ingress-raw:${CFG_TUNNEL_ID}" \
                "$(printf '%s' "${resp}" | jq -c --arg a "${CFG_CF_ACCOUNT_ID}" \
                    --arg id "${CFG_TUNNEL_ID}" \
                    '{kind:"tunnel-ingress-raw",account_id:$a,tunnel_id:$id,config:(.result.config // {})}')"
        else
            die "读取已有 Tunnel ${CFG_TUNNEL_NAME} 的原 ingress 配置失败，已停止（未覆盖原配置）。检查 Token 权限/网络后重试。"
        fi
    fi
    # ingress：秘密路径 -> 本机 WS 入站，其余路径 -> 伪装站/404
    if ! resp="$(cf_api_raw PUT "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}/configurations" "$(cf_tunnel_ingress_body)")"; then
        die "设置 Tunnel ingress 失败 (HTTP ${CF_HTTP_CODE}): $(cf_error_text "${resp}")。"
    fi
    cf_upsert_tunnel_dns "${CFG_TUNNEL_ZONE_ID}"
    if [ -z "${token}" ]; then
        resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}/token" 2>/dev/null || true)"
        token="$(printf '%s' "${resp}" | jq -r '.result // empty' 2>/dev/null || true)"
    fi
    [ -n "${token}" ] \
        || die "取不到 Tunnel 运行 token（Token 权限不足？需 Account Cloudflare Tunnel Edit），已停止。"
    ensure_etc_perms
    local tmp="${TUNNEL_TOKEN_PATH}.tmp"
    ( umask 077; printf '%s' "${token}" > "${tmp}" ) \
        || { rm -f "${tmp}"; die "写入 Tunnel token 失败，已停止（旧 token 保留）。"; }
    chmod 600 "${tmp}" \
        || { rm -f "${tmp}"; die "写入 Tunnel token 失败，已停止（旧 token 保留）。"; }
    chown "${SERVICE_USER}:${SERVICE_USER}" "${tmp}" 2>/dev/null \
        || { rm -f "${tmp}"; die "Tunnel token 属主设置失败，已停止（旧 token 保留，cloudflared 以服务用户运行读不了 root 所有 token）。"; }
    mv "${tmp}" "${TUNNEL_TOKEN_PATH}" \
        || { rm -f "${tmp}"; die "写入 Tunnel token 失败，已停止（旧 token 保留）。"; }
    log "Cloudflare: Tunnel ${CFG_TUNNEL_NAME} 已就绪（${CFG_TUNNEL_DOMAIN} 秘密路径 -> 本机 WS 入站、其余路径 -> 伪装站，token 已存 0600 文件）。"
}

cf_ensure_tunnel() {
    # 用 with_progress_tty（0.3 秒显示）不用 with_progress
    # （2 秒）：内部 cf_api_raw 的进度是嵌套调用、被外层
    # 抑制，建立隧道整段常在 2 秒内完成或前 2 秒空白，
    # 用户实测看不到运行中提示（v2.8.18）。完成行仍只在
    # >=2 秒时打。
    with_progress_tty "创建/同步 Cloudflare Tunnel" _cf_ensure_tunnel_inner
}

cloudflared_current_version() {
    local v=""
    if [ -x "${CLOUDFLARED_BIN}" ]; then
        v="$("${CLOUDFLARED_BIN}" --version 2>/dev/null \
            | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
    fi
    printf '%s' "${v}"
}

github_latest_tag() {
    # $1 组件名 singbox|cloudflared|acme：查官方 GitHub
    # releases/latest 的 tag，去掉 v 前缀输出（cloudflared 年份版
    # 与 acme 无 v 前缀 tag 同样适用）。失败返回 1、输出空；
    # SINGBOX_LITE_*_GITHUB_API 环境变量可覆盖 API 地址（测试用）。
    local api tag
    case "$1" in
        singbox) api="${SINGBOX_LITE_GITHUB_API:-${GITHUB_API_LATEST}}" ;;
        cloudflared) api="${SINGBOX_LITE_CLOUDFLARED_GITHUB_API:-${CLOUDFLARED_GITHUB_API_LATEST}}" ;;
        acme) api="${SINGBOX_LITE_ACME_GITHUB_API:-${ACME_GITHUB_API_LATEST}}" ;;
        *) return 1 ;;
    esac
    local proto_args=""
    case "${api}" in
        https://*) proto_args="--proto =https --proto-redir =https" ;;
    esac
    # shellcheck disable=SC2086 # proto_args 为固定字面量分词
    tag="$(with_progress_tty "查询 ${1} 最新版" \
        curl -fsSL ${proto_args} --connect-timeout 10 --max-time 60 \
        -H 'Accept: application/vnd.github+json' "${api}" 2>/dev/null \
        | jq -r '.tag_name // empty' 2>/dev/null)"
    [ -n "${tag}" ] || return 1
    printf '%s' "${tag#v}"
}

download_cloudflared() {
    # $1 arch $2 dest。官方 GitHub release 单文件二进制，
    # asset digest sha256 校验（与 sing-box 同口径）。
    # 骨架与 download_singbox 共用 download_github_binary。
    download_github_binary cloudflared "$1" "$2"
}

ensure_cloudflared_binary() {
    # Tunnel 启用时确保二进制就位（缺失/不可运行才下载）。
    if [ -x "${CLOUDFLARED_BIN}" ] \
        && "${CLOUDFLARED_BIN}" --version >/dev/null 2>&1; then
        return 0
    fi
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)（仅 amd64/arm64）。"
    mkdir -p "$(dirname "${CLOUDFLARED_BIN}")"
    download_cloudflared "${arch}" "${CLOUDFLARED_BIN}"
}

# ---------- WARP 可选出站（域名分流） ----------
# 可选、默认关。启用后 direct 用户访问指定域名时改走 Cloudflare WARP
# （sing-box WireGuard endpoint，tag=warp）；中转用户（auth_user 非 direct）
# 的路由规则排在 WARP 规则之前，命中域名仍走中转，不受影响。
# 注册走 WARP 客户端的非官方接口（免费临时账号，傻瓜版唯一
# 模式；Zero Trust 与手动 wg-quick 已于 v2.6.0 取消），失败
# 不阻断安装与其它功能：标记未就绪，之后 warp rebuild 重试。
# 凭据（WG 私钥等）只存 ${WARP_CRED_PATH}（0600），不回显、不进日志；
# 普通/全量卸载都删除（凭据不是证书，不保留）。

warp_mode_display() {
    case "${1:-${CFG_WARP_MODE}}" in
        free) printf '免费版' ;;
        zero-trust) printf 'Zero Trust（已取消）' ;;
        manual) printf '手动 wg-quick（已取消）' ;;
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
            '.'*)  die "WARP 分流域名不合法: ${item}（以 . 开头不会自动当通配；通配子域请写 *.${item#.}，精确域名请写 ${item#.}）。" ;;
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

warp_wg_key_valid() {
    # WireGuard 密钥：44 位 base64 解出 32 字节。
    [ "${#1}" -eq 44 ] || return 1
    case "$1" in *[!A-Za-z0-9+/=]*) return 1 ;; esac
    [ "$(printf '%s' "$1" | openssl base64 -d -A 2>/dev/null | wc -c)" -eq 32 ]
}

warp_cred_valid_file() {
    # $1 凭据文件。字段级校验：类型/密钥格式/端点/端口/地址
    # CIDR/MTU/reserved/keepalive/mode 都合法才算就绪，
    # 损坏凭据不进 sing-box 配置。写入前先验临时文件，
    # 坏凭据不覆盖旧的好凭据。
    local cred_file="$1"
    [ -f "${cred_file}" ] || return 1
    jq -e '(.private_key | type == "string")
           and (.peer_public_key | type == "string")
           and (.endpoint_address | type == "string" and length > 0)
           and (.endpoint_port | type == "number" and . == floor
                and . >= 1 and . <= 65535)
           and (.addresses | type == "array" and length > 0
                and all(.[]; type == "string"))
           and ((.mtu // 1280) | type == "number" and . == floor
                and . >= 576 and . <= 1500)
           and ((.reserved // []) | type == "array"
                and (length == 0 or length == 3)
                and all(.[]; type == "number" and . == floor
                        and . >= 0 and . <= 255))
           and ((.keepalive // 25) | type == "number" and . == floor
                and . >= 0 and . <= 3600)
           and ((.mode // "") == "free")
           and ((.preshared_key // "") | type == "string")' \
        "${cred_file}" >/dev/null 2>&1 || return 1
    local priv peer ep port addr
    priv="$(jq -r '.private_key' "${cred_file}")"
    peer="$(jq -r '.peer_public_key' "${cred_file}")"
    warp_wg_key_valid "${priv}" || return 1
    warp_wg_key_valid "${peer}" || return 1
    [ "${priv}" != "${peer}" ] || return 1
    local psk
    psk="$(jq -r '.preshared_key // ""' "${cred_file}")"
    [ -z "${psk}" ] || warp_wg_key_valid "${psk}" || return 1
    ep="$(jq -r '.endpoint_address' "${cred_file}")"
    validate_ipv4 "${ep}" || validate_ipv6 "${ep}" \
        || validate_hostname "${ep}" || return 1
    # WARP endpoint 应为公网地址：私网 endpoint 会把分流
    # 流量送进内网设备，按损坏/危险凭据拒绝
    is_private_ip "${ep}" && return 1
    nonstandard_ipv4_private "${ep}" && return 1
    port="$(jq -r '.endpoint_port' "${cred_file}")"
    validate_port "${port}" || return 1
    local cidr
    while IFS= read -r cidr; do
        [ -n "${cidr}" ] || continue
        # 含前导零拦截（/08、010.x）：落盘 warp.json 后
        # sing-box 解析 CIDR 会失败，凭据校验阶段就拒绝。
        validate_cidr "${cidr}" || return 1
    done <<EOF
$(jq -r '.addresses[]' "${cred_file}" 2>/dev/null)
EOF
    return 0
}

warp_cred_valid() {
    warp_cred_valid_file "${WARP_CRED_PATH}"
}

warp_ready_problem() {
    # READY 标记与实际配置一致性：就绪输出空；不一致输出
    # 具体原因（status/doctor 如实展示，不拿标记冒充实际）。
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        printf '未启用'
        return 0
    fi
    if [ "${CFG_WARP_MODE}" = "zero-trust" ]; then
        printf 'Zero Trust 模式已在 v2.6.0 取消，存量状态未迁移、WARP 未生效：运行 singbox warp rebuild 改免费临时账号重新注册，或 singbox warp disable 关闭'
        return 0
    fi
    if [ "${CFG_WARP_MODE}" = "manual" ]; then
        printf '手动 wg-quick 模式已在 v2.6.0 取消，存量状态未迁移、WARP 未生效：运行 singbox warp rebuild 改免费临时账号重新注册，或 singbox warp disable 关闭'
        return 0
    fi
    if [ "${CFG_WARP_READY}" != "1" ]; then
        printf '未就绪（READY=0，singbox warp rebuild 重试）'
        return 0
    fi
    if [ ! -f "${WARP_CRED_PATH}" ]; then
        printf '标记就绪但凭据文件缺失（singbox warp rebuild 重建）'
        return 0
    fi
    if ! warp_cred_valid; then
        printf '标记就绪但凭据字段损坏/不合法（singbox warp rebuild 重建）'
        return 0
    fi
    local cred_mode
    cred_mode="$(jq -r '.mode // ""' "${WARP_CRED_PATH}" 2>/dev/null)"
    if [ "${cred_mode}" != "${CFG_WARP_MODE}" ]; then
        printf '标记就绪但凭据模式 %s 与当前模式 %s 不符（singbox warp rebuild 重建）' \
            "${cred_mode:-未知}" "${CFG_WARP_MODE:-未定}"
        return 0
    fi
    if [ -z "${CFG_WARP_DOMAINS}" ]; then
        printf '标记就绪但分流域名为空（实际未生效，singbox warp set-domains 设置）'
        return 0
    fi
    printf ''
}

warp_active() {
    # 启用 + 已就绪 + 凭据齐全 + 分流域名非空才生成 endpoint 与
    # 分流规则（域名为空的规则只剩 auth_user=direct，会把全部
    # direct 流量送进 WARP，绝不能生成）。
    [ "${CFG_WARP_ENABLED}" = "1" ] && [ -z "$(warp_ready_problem)" ]
}

warp_write_cred() {
    # $1 凭据 JSON 文件。写入前逐字段校验，坏凭据不覆盖
    # 旧的好凭据；原子写入 0600。
    warp_cred_valid_file "$1" || {
        warn "WARP 凭据字段校验不通过，未写入（旧凭据保留）。"
        return 1
    }
    mkdir -p "${ETC_DIR}" || return 1
    ensure_etc_perms
    local tmp="${WARP_CRED_PATH}.tmp"
    umask 077
    jq -c . "$1" > "${tmp}" || { rm -f "${tmp}"; return 1; }
    chmod 600 "${tmp}" || { rm -f "${tmp}"; return 1; }
    mv "${tmp}" "${WARP_CRED_PATH}" || { rm -f "${tmp}"; return 1; }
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
    port="$(normalize_port "${port}")"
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
    # $1 公钥，$2 候选行。成功输出响应 JSON；
    # 失败返回码: 2=版本相关拒绝可换候选重试，1=其他失败。原因写 stderr。
    # 免费临时账号注册（Zero Trust 已取消，无登录/token 流程）。
    local pubkey="$1" cand="$2" body
    local api_path client_version user_agent
    api_path="${cand%%|*}"; cand="${cand#*|}"
    client_version="${cand%%|*}"; user_agent="${cand#*|}"
    # client_version/user_agent 可来自环境变量或存量状态，
    # 下面拼进 curl -K 配置文件：含控制字符（尤其换行）
    # 可注入任意 curl 配置行（output 等），直接拒绝；
    # 引号/反斜杠经 curl_proxy_config_escape 转义。
    if value_has_control_chars "${client_version}" \
        || value_has_control_chars "${user_agent}" \
        || value_has_control_chars "${api_path}"; then
        printf 'WARP 客户端版本/User-Agent 含控制字符，已拒绝注册请求。' >&2
        return 1
    fi
    local install_id fcm tos
    install_id="$(warp_random_token 22)"
    fcm="${install_id}:APA91b$(warp_random_token 134)"
    tos="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"
    body="$(SB_WARP_KEY="${pubkey}" SB_WARP_INSTALL_ID="${install_id}" \
        SB_WARP_FCM="${fcm}" jq -cn --arg tos "${tos}" '{
        key: $ENV.SB_WARP_KEY, install_id: $ENV.SB_WARP_INSTALL_ID,
        fcm_token: $ENV.SB_WARP_FCM,
        tos: $tos, model: "PC", type: "Android", locale: "en_US"
    }')" || return 1
    local tmp_dir tmp_cfg tmp_out tmp_body http_code response base_url
    # 注册体含 install_id/fcm_token，与 CF Token 同待遇：
    # 独立 0700 临时目录，残留启动清理。
    tmp_dir="$(make_secret_tmpdir)" || return 1
    tmp_cfg="${tmp_dir}/warp-curl.cfg"
    tmp_out="${tmp_dir}/warp-out"
    tmp_body="${tmp_dir}/warp-body"
    : > "${tmp_cfg}"; : > "${tmp_body}"
    chmod 600 "${tmp_cfg}" "${tmp_body}"
    printf '%s' "${body}" > "${tmp_body}"
    {
        printf 'header = "CF-Client-Version: %s"\n' \
            "$(curl_proxy_config_escape "${client_version}")"
        printf 'header = "User-Agent: %s"\n' \
            "$(curl_proxy_config_escape "${user_agent}")"
        printf 'header = "Content-Type: application/json"\n'
        printf 'header = "Accept: application/json"\n'
    } > "${tmp_cfg}"
    if [ -n "${SINGBOX_WARP_API_BASE:-${WARP_API_BASE:-}}" ]; then
        base_url="${SINGBOX_WARP_API_BASE:-${WARP_API_BASE}}"
    else
        base_url="${WARP_API_HOST}/${api_path}"
    fi
    while [ "${base_url}" != "${base_url%/}" ]; do
        base_url="${base_url%/}"
    done
    if ! warp_api_base_allowed "${base_url}"; then
        rm -rf "${tmp_dir}"
        printf 'WARP API 地址不在允许范围（只允许官方 https://api.cloudflareclient.com 或本机测试地址），已拒绝注册请求。' >&2
        return 1
    fi
    local curl_args=(-sS --connect-timeout 10 --max-time 30
        -K "${tmp_cfg}" -X POST -o "${tmp_out}" -w '%{http_code}'
        --data "@${tmp_body}")
    case "${base_url}" in
        https://*) curl_args+=(--tlsv1.2) ;;  # 只设下限，不锁死 1.2（服务端升级 1.3 时仍可协商）
    esac
    http_code="$(curl "${curl_args[@]}" "${base_url}/reg" 2>/dev/null \
        || printf '000')"
    response="$(cat "${tmp_out}" 2>/dev/null || true)"
    rm -rf "${tmp_dir}"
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
    # $1 WG 公钥。依次用候选客户端版本注册免费临时账号；
    # 成功把候选存 CFG_WARP_CLIENT（随状态持久化）。
    local pubkey="$1" cand resp rc
    while IFS= read -r cand; do
        [ -n "${cand}" ] || continue
        resp="$(warp_register_api_once "${pubkey}" "${cand}")"
        rc=$?
        if [ "${rc}" -eq 0 ]; then
            # 调用方 warp_register 不再用命令替换跑本函数（响应重定向
            # 到临时文件），这里直接写 CFG_WARP_CLIENT 同 shell 回传，
            # 不经候选文件跨子 shell 传递（实机曾出现候选丢失）。
            # cand 只来自 warp_client_candidates 列表本身，无注入面。
            CFG_WARP_CLIENT="${cand}"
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
    printf 'WARP 注册所有客户端版本候选均被拒绝，接口可能已变更；请等脚本更新候选版本后 warp rebuild 重试。' >&2
    return 1
}

warp_cred_from_response() {
    # $1 WG 私钥，$2 注册响应 JSON，$3 输出凭据文件（免费版凭据）。
    local priv="$1" resp="$2" out="$3"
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
    SB_WARP_PRIV="${priv}" SB_WARP_ACCESS_TOKEN="${access_token}" \
    jq -cn --arg mode "free" \
        --arg peer "${peer_pub}" \
        --arg ep "${ep_addr}" --argjson port "${ep_port}" \
        --argjson addresses "${addresses}" --argjson reserved "${reserved}" \
        --arg device_id "${device_id}" \
        '{mode: $mode, private_key: $ENV.SB_WARP_PRIV,
          peer_public_key: $peer, endpoint_address: $ep,
          endpoint_port: $port, addresses: $addresses,
          reserved: $reserved, mtu: 1280, keepalive: 25,
          device_id: $device_id, access_token: $ENV.SB_WARP_ACCESS_TOKEN}' > "${out}"
}

warp_register() {
    # 注册免费临时账号。成功写凭据文件返回 0；
    # 失败返回 1（原因已打印），不写/不覆盖旧凭据。
    local keypair priv pub resp tmp_cred
    keypair="$(gen_wg_keypair)" || {
        warn "生成 WireGuard 密钥失败（sing-box 与 openssl 都不可用）。"
        return 1
    }
    priv="${keypair% *}"; pub="${keypair#* }"
    make_tmp
    # 响应重定向到 0700 临时目录内文件，不用命令替换：with_progress
    # 的 spinner 与命令替换 stdout 管道交互曾在实机导致成功候选
    # 回传丢失；同 shell 跑 warp_register_api 直接写 CFG_WARP_CLIENT。
    local resp_file
    resp_file="$(mktemp "${TMP_DIR}/warp-resp.XXXXXX")" || return 1
    if ! with_progress "注册 WARP 免费临时账号" \
            warp_register_api "${pub}" > "${resp_file}"; then
        printf '\n' >&2
        rm -f "${resp_file}"
        return 1
    fi
    resp="$(cat "${resp_file}")"
    rm -f "${resp_file}"
    tmp_cred="${TMP_DIR}/warp-cred-$$.json"
    if ! warp_cred_from_response "${priv}" "${resp}" "${tmp_cred}"; then
        warn "WARP 注册响应解析失败（地址/端点字段异常）。"
        rm -f "${tmp_cred}"
        return 1
    fi
    warp_write_cred "${tmp_cred}" || { rm -f "${tmp_cred}"; return 1; }
    rm -f "${tmp_cred}"
    log "WARP 注册成功，凭据已保存（0600，不回显）。"
    return 0
}

prompt_warp_domains() {
    # 交互输入分流域名列表，写 CFG_WARP_DOMAINS；非法重输。
    local answer=""
    while :; do
        printf 'WARP 分流域名（逗号/空格分隔，*.example.com 通配子域、example.com 精确；如 *.openai.com,*.netflix.com；0 返回）: ' >&2
        prompt_read answer || return 1
        [ "$(printf '%s' "${answer}" | tr -d '[:space:]')" = "0" ] && return 1
        if [ -z "$(printf '%s' "${answer}" | tr -d '[:space:],;')" ]; then
            printf '至少给一个分流域名（不启用 WARP 请选不启用/用 warp disable）。\n' >&2
            continue
        fi
        local normalized
        if normalized="$(normalize_warp_domains "${answer}" 2>&1)"; then
            CFG_WARP_DOMAINS="${normalized}"
            return 0
        fi
        printf '%s 请重输。\n\n' "${normalized}" >&2
    done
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











warp_attempt_register() {
    # 免费临时账号注册。成功置 READY=1 返回 0；失败置
    # READY=0 返回 1（不 die，调用方决定是否阻断）。账号
    # 被回收/失效时 warp rebuild 即重新注册替换。
    case "${CFG_WARP_MODE}" in
        free)
            if warp_register; then
                CFG_WARP_READY=1; return 0
            fi
            ;;
        zero-trust|manual)
            warn "WARP 该模式已在 v2.6.0 取消：运行 singbox warp rebuild 改免费临时账号重新注册，或 singbox warp disable 关闭。"
            ;;
        *)
            warn "WARP 模式未定，跳过注册。"
            ;;
    esac
    CFG_WARP_READY=0
    return 1
}

prompt_warp_install() {
    # 安装交互：选项式询问 WARP（默认不启用）。只收集模式/域名；
    # 注册等二进制就位后才触发（见 cmd_install）。
    local choice=""
    while :; do
        menu_choose \
            'WARP 域名分流（可选，direct 用户访问指定域名改走 Cloudflare WARP 出口）:' \
            '1' '返回' '选择（回车=1）: ' \
            '1) 不启用（默认）' \
            '2) 启用（免费临时账号自动注册，共享出口 IP，解锁不保证；失效可重新注册）' \
            '0) 返回（取消安装）' || return 1
        choice="${MENU_CHOICE}"
        case "${choice}" in
            ''|1)
                CFG_WARP_ENABLED=0; CFG_WARP_MODE=""; CFG_WARP_READY=0
                log "不启用 WARP（装好后可在修改菜单开启）。"
                return 0 ;;
            2) CFG_WARP_MODE="free"; break ;;
            0) return 1 ;;
            *) invalid_input '请输入 1、2 或 0。' >&2 ;;
        esac
    done
    CFG_WARP_ENABLED=1
    CFG_WARP_READY=0
    prompt_warp_domains || return 1
    log "将启用 WARP（$(warp_mode_display)，分流域名 ${CFG_WARP_DOMAINS}）；注册失败不阻断安装，装好后可 singbox warp rebuild 重试。"
}

warp_status_text() {
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        printf 'WARP: 未启用（singbox warp enable 开启）\n'
        return 0
    fi
    local ready_text problem
    problem="$(warp_ready_problem)"
    if [ -z "${problem}" ]; then
        ready_text="就绪"
    else
        ready_text="${problem}"
    fi
    printf 'WARP: 已启用（%s），分流域名 %s 个（%s），状态: %s\n' \
        "$(warp_mode_display)" \
        "$(warp_domain_count)" "${CFG_WARP_DOMAINS:-无}" "${ready_text}"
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
        # 傻瓜版只有免费临时账号：交互直接启用，不再选模式。
        mode="free"
    fi
    mode="$(printf '%s' "${mode}" | tr 'A-Z' 'a-z')"
    case "${mode}" in
        free) ;;
        zero-trust|zt|teams|manual)
            die "WARP 该模式已在 v2.6.0 取消，只保留免费临时账号：请改用 --mode free（失效可 warp rebuild 重新注册）。" ;;
        *) die "WARP 模式不合法: ${mode}（只可选 free）。" ;;
    esac
    local old_mode="${CFG_WARP_MODE}"
    CFG_WARP_MODE="${mode}"
    if [ -n "${domains}" ]; then
        CFG_WARP_DOMAINS="$(normalize_warp_domains "${domains}")"
    elif [ -z "${CFG_WARP_DOMAINS}" ]; then
        if [ "${interactive}" -eq 1 ]; then
            prompt_warp_domains || return 1
        else
            die "启用 WARP 需要分流域名：--domains '*.example.com,example.org'。"
        fi
    fi
    [ -n "${CFG_WARP_DOMAINS}" ] \
        || die "启用 WARP 至少给一个分流域名（--domains）。"
    # 已有有效免费凭据则复用不重注册；凭据缺失/模式不符
    # （含旧 ZT/manual 存量）才注册。重注册用 warp rebuild。
    local reuse=0
    if [ "${old_mode}" = "${mode}" ] && warp_cred_valid; then
        local cred_mode
        cred_mode="$(jq -r '.mode // ""' "${WARP_CRED_PATH}" 2>/dev/null)"
        if [ "${cred_mode}" = "${mode}" ]; then
            reuse=1
        else
            log "已有 WARP 凭据与当前模式不符（凭据 ${cred_mode:-未知}，当前 ${mode}），将重新注册。"
        fi
    fi
    confirm "确认启用 WARP（$(warp_mode_display)，分流域名 ${CFG_WARP_DOMAINS}$([ "${reuse}" -eq 1 ] && printf '，复用已有凭据不重注册')）？direct 用户命中域名走 WARP，中转用户不受影响。" || return 1
    begin_change
    install_traps
    CFG_WARP_ENABLED=1
    if [ "${reuse}" -eq 1 ]; then
        CFG_WARP_READY=1
    elif ! warp_attempt_register; then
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
    confirm "确认关闭 WARP 分流？（凭据保留，再次 enable 同模式可复用；卸载时凭据一并删除）" || return 1
    begin_change
    install_traps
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
    case "${CFG_WARP_MODE}" in
        zero-trust|manual)
            die "WARP 该模式已在 v2.6.0 取消，存量状态未迁移：先运行 singbox warp rebuild 改免费临时账号重新注册（分流域名保留），或 singbox warp disable 关闭。" ;;
    esac
    local domains="${1:-}"
    if [ -z "${domains}" ]; then
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            prompt_warp_domains || return 1
            domains="${CFG_WARP_DOMAINS}"
        else
            die "用法: $0 warp set-domains '*.example.com,example.org' [--yes]"
        fi
    fi
    local normalized
    normalized="$(normalize_warp_domains "${domains}")"
    [ -n "${normalized}" ] || die "至少给一个分流域名（关闭分流用 warp disable）。"
    confirm "确认把 WARP 分流域名改为 ${normalized}？" || return 1
    begin_change
    install_traps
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
    # 存量 Zero Trust/manual 状态迁移：rebuild 直接改免费临时
    # 账号重新注册（分流域名保留）；注册失败则落盘 free 未
    # 就绪，可重试或 warp disable，不回退已取消的模式。
    case "${CFG_WARP_MODE}" in
        zero-trust|manual)
            warn "WARP 该模式已在 v2.6.0 取消：将改用免费临时账号重新注册（分流域名 ${CFG_WARP_DOMAINS:-无} 保留）。"
            CFG_WARP_MODE="free"
            CFG_WARP_READY=0
            ;;
    esac
    # 重新注册：重新生成密钥注册新临时账号替换旧配置
    # （账号被回收/失效时用这个）。失败保留旧配置、不重启。
    confirm "确认重新注册 WARP（$(warp_mode_display)，生成新密钥注册新设备并替换旧配置；账号被回收/失效时用这个）？" || return 1
    begin_change
    install_traps
    local had_cred=0
    warp_cred_valid && had_cred=1
    if warp_attempt_register; then
        log "WARP 重新注册成功，旧配置已替换。"
        finish_change
    elif [ "${had_cred}" -eq 1 ]; then
        # 失败保留旧凭据与旧配置，不走 finish_change、不重启服务，
        # 只落盘状态字段。
        CFG_WARP_READY=1
        warn "WARP 重新注册失败，旧配置保留并继续使用，服务未中断；稍后再试 singbox warp rebuild。"
        write_env_file
        CHANGE_BACKUP=""
        CF_JOURNAL_FILE=""
    else
        warn "WARP 重新注册失败，仍为未就绪；其它功能不受影响，稍后重试 singbox warp rebuild。"
        finish_change
    fi
    warp_status_text
}

cmd_warp() {
    # $1 子命令 enable|disable|set-domains|status|rebuild，$2 可选参数
    local sub arg="${2:-}"
    sub="$(printf '%s' "${1:-status}" | tr 'A-Z' 'a-z')"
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
        warp_status_text
        local choice=""
        menu_choose '' '0' '返回' '选择: ' \
            '1) 启用' '2) 改分流域名' '3) 重新注册' \
            '4) 关闭' '0) 返回' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) CLI_WARP_MODE=""; menu_run cmd_warp_enable free "" ;;
            2) menu_run cmd_warp_set_domains "" ;;
            3) menu_run cmd_warp_rebuild ;;
            4) menu_run cmd_warp_disable ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
        [ -f "${ENV_PATH}" ] || return 0
        read_env_file soft 2>/dev/null || return 0
    done
}

cert_groups() {
    # 每行: 组名|域名逗号列表|证书路径|私钥路径
    # 伪装证书供伪装站 + AnyTLS/Hy2 TLS；CDN 证书供 CDN 回源。
    # 分开主域名时伪装一张、CDN 启用时再一张（互不出现在对方 SAN）；
    # 同主域名一张含两者。
    if separate_camo_cert; then
        printf 'camo|%s|%s|%s\n' "${CFG_CAMO_DOMAIN}" "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}"
        # CDN 启用或删节点后域名保留时都签/续 CDN 证书。
        if feature_enabled cdn || cdn_domain_retained; then
            printf 'cdn|%s|%s|%s\n' "${CFG_CDN_DOMAIN}" "${CERT_PATH}" "${KEY_PATH}"
        fi
    else
        local all=""
        feature_enabled camo && all="${CFG_CAMO_DOMAIN}"
        if feature_enabled cdn || cdn_domain_retained; then
            all="${all:+${all},}${CFG_CDN_DOMAIN}"
        fi
        [ -n "${all}" ] && printf 'main|%s|%s|%s\n' "${all}" "${CERT_PATH}" "${KEY_PATH}"
    fi
}


cert_reissue_needed() {
    # 任一证书组现有证书不可复用（SAN 不精确/自签/未生效/临期/私钥不配）
    # 且无可复用备份时返回 0（真需要重签，计入 LE 限流）。
    local group domains cert key bcert bkey
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        cert_reusable "${cert}" "${key}" "${domains}" && continue
        local backup_ok=0
        while IFS='|' read -r bcert bkey; do
            [ -n "${bcert}" ] || continue
            if cert_reusable "${bcert}" "${bkey}" "${domains}"; then
                backup_ok=1; break
            fi
        done <<EOF_B
$(backup_cert_pairs)
EOF_B
        [ "${backup_ok}" -eq 1 ] || return 0
    done <<EOF_G
$(cert_groups)
EOF_G
    return 1
}

cert_acme_registration_stale() {
    # 任一当前证书组的 acme 注册与组不匹配（无注册/alt 残留旧
    # 域名/目标路径不对）返回 0：续期校验会持续失败，须重新
    # 注册（issue_certs 复用证书时只注册不重签）。
    local group domains cert key
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        acme_registration_matches "${domains}" "${cert}" "${key}" \
            || return 0
    done <<EOF_G
$(cert_groups)
EOF_G
    return 1
}

# ---------- 下载 sing-box / acme.sh / 脚本自身 ----------

parse_release_asset() {
    # stdin: GitHub release JSON；$1 asset 名。输出 "url digest"。
    # 用 jq 真解析（单行压缩响应/字段顺序变化都不受影响），
    # 不再按行正则匹配。
    jq -er --arg want "$1" '
        (.assets[]? | select(.name == $want)) as $a
        | select($a != null)
        | ($a.browser_download_url // "") as $url
        | (($a.digest // "") | sub("^sha256:"; "")) as $digest
        | select($url != "" and $digest != "")
        | "\($url) \($digest)"'
}

install_file_atomic() {
    # $1 src $2 dest $3 mode。先写 dest 同目录临时文件再 mv
    # 原子替换：中断/磁盘满只丢临时文件，旧 dest 不损坏；
    # 直接 install 覆盖目标会在复制中途留下半截二进制/脚本。
    local src="$1" dest="$2" mode="$3" dir tmp
    dir="$(dirname "${dest}")"
    mkdir -p "${dir}" || return 1
    tmp="$(mktemp "${dir}/.singbox-lite-replace.XXXXXX")" || return 1
    if ! install -m "${mode}" "${src}" "${tmp}"; then
        rm -f "${tmp}"
        return 1
    fi
    mv -f "${tmp}" "${dest}" || { rm -f "${tmp}"; return 1; }
}

download_github_binary() {
    # $1 组件 singbox|cloudflared $2 arch $3 dest。两组件共用
    # 骨架：查官方 GitHub releases/latest -> parse_release_asset
    # 解析资产名+sha256 digest -> 校验 tag/官方 URL/digest 格式
    # -> 下载 -> sha256 校验 -> 解包（tar.gz/单文件）-> 试运行
    # 取版本 -> 安装到 dest。组件差异（API 地址、资产名模式、
    # 解包方式、版本命令/解析、落版本变量、错误文案）在此
    # 参数化，校验强度与文案与合并前逐字一致；失败 die 时
    # DL_TMP 由退出 trap 清理，dest 只在全部校验通过后写入，
    # 不留半成品。
    local component="$1" arch="$2" dest="$3"
    local api_url tmp_prefix label repo_path unpack inner_name
    local version_var tag_format_check
    local query_msg api_fail_msg tag_missing_msg tag_illegal_msg
    local url_mismatch_msg download_fail_msg sha_fail_msg
    local run_fail_msg
    case "${component}" in
        singbox)
            api_url="${GITHUB_API_LATEST}"
            tmp_prefix="singbox-lite-dl"
            label="sing-box"
            repo_path="SagerNet/sing-box"
            unpack="tar"
            inner_name="sing-box"
            version_var="DOWNLOADED_VERSION"
            tag_format_check=1
            query_msg="查询 sing-box 最新版..."
            api_fail_msg="访问 GitHub API 失败，检查网络后重试。"
            tag_missing_msg="解析 GitHub API 响应失败：找不到 tag_name。"
            tag_illegal_msg="GitHub API 返回的 tag 含非法字符"
            url_mismatch_msg="GitHub API 返回的下载 URL 不是官方 release 路径"
            download_fail_msg="下载失败"
            sha_fail_msg="sha256 校验不通过"
            run_fail_msg="下载的 sing-box 二进制无法运行，已停止。"
            ;;
        cloudflared)
            api_url="${SINGBOX_LITE_CLOUDFLARED_GITHUB_API:-${CLOUDFLARED_GITHUB_API_LATEST}}"
            tmp_prefix="singbox-lite-cfd"
            label="cloudflared"
            repo_path="cloudflare/cloudflared"
            unpack="raw"
            inner_name="cloudflared"
            version_var="DOWNLOADED_CLOUDFLARED_VERSION"
            tag_format_check=0
            query_msg="查询 cloudflared 最新版..."
            api_fail_msg="访问 GitHub API 失败（cloudflared），检查网络后重试。"
            tag_missing_msg="解析 GitHub API 响应失败：找不到 cloudflared tag_name。"
            tag_illegal_msg="GitHub API 返回的 cloudflared tag 含非法字符"
            url_mismatch_msg="GitHub API 返回的 cloudflared 下载 URL 不是官方 release 路径"
            download_fail_msg="下载 cloudflared 失败"
            sha_fail_msg="cloudflared sha256 校验不通过"
            run_fail_msg="下载的 cloudflared 二进制无法运行，已停止。"
            ;;
        *) die "内部错误：未知下载组件 ${component}。" ;;
    esac
    local api_json tag version asset parsed url digest dl_file
    local extract_dir found actual downloaded_version
    DL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/${tmp_prefix}.$$.XXXXXX")"
    DL_TMP_OWNER_PID="${BASHPID}"
    api_json="${DL_TMP}/release.json"
    local proto_args=""
    case "${api_url}" in
        https://*) proto_args="--proto =https --proto-redir =https" ;;
    esac
    # shellcheck disable=SC2086 # proto_args 为固定字面量分词
    with_progress "${query_msg%...}" curl -fsSL ${proto_args} --retry 3 --retry-delay 2 \
        --connect-timeout 10 --max-time 60 \
        -H 'Accept: application/vnd.github+json' \
        -o "${api_json}" "${api_url}" \
        || die "${api_fail_msg}"
    tag="$(jq -r '.tag_name // empty' "${api_json}")"
    [ -n "${tag}" ] || die "${tag_missing_msg}"
    version="${tag#v}"
    case "${component}" in
        singbox) asset="sing-box-${version}-linux-${arch}.tar.gz" ;;
        cloudflared) asset="cloudflared-linux-${arch}" ;;
    esac
    parsed="$(parse_release_asset "${asset}" < "${api_json}")" \
        || die "最新版 ${tag} 里找不到 ${asset} 或其 sha256 digest，已停止（不安装未经校验的二进制）。"
    url="${parsed%% *}"; digest="${parsed##* }"
    if [ "${tag_format_check}" -eq 1 ]; then
        case "${tag}" in
            v[0-9]*.[0-9]*.[0-9]*) ;;
            *) die "GitHub API 返回的 tag 格式异常: ${tag}，已停止。" ;;
        esac
    fi
    case "${tag}" in *[!A-Za-z0-9._-]*) die "${tag_illegal_msg}: ${tag}，已停止。" ;; esac
    # 下载 URL 必须是官方仓库该 tag 下该 asset 的 release 路径，
    # API 响应被污染时不跟随到第三方地址（digest 校验之外再加一层）。
    local expected_url="https://github.com/${repo_path}/releases/download/${tag}/${asset}"
    [ "${url}" = "${expected_url}" ] \
        || die "${url_mismatch_msg}（${url}），已停止，未下载。"
    case "${digest}" in *[!0-9a-f]*|'') die "GitHub API 返回的 digest 格式异常，已停止。" ;; esac
    [ "${#digest}" -eq 64 ] || die "GitHub API 返回的 digest 长度异常，已停止。"
    dl_file="${DL_TMP}/${asset}"
    with_progress "下载 ${label} ${tag} (${arch})" \
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 600 \
        -o "${dl_file}" "${url}" || die "${download_fail_msg}: ${url}，检查网络后重试。"
    actual="$(sha256sum "${dl_file}" | awk '{print $1}')"
    [ "${actual}" = "${digest}" ] \
        || die "${sha_fail_msg}（期望 ${digest}，实际 ${actual}），已停止，未安装任何文件。"
    if [ "${unpack}" = "tar" ]; then
        extract_dir="${DL_TMP}/extract"
        mkdir -p "${extract_dir}"
        tar --no-same-owner -xzf "${dl_file}" -C "${extract_dir}" || die "解压 ${asset} 失败，已停止。"
        found="$(find "${extract_dir}" -maxdepth 2 -type f -name "${inner_name}" | head -n 1)"
        [ -n "${found}" ] || die "压缩包里找不到 ${inner_name} 二进制，已停止。"
    else
        found="${dl_file}"
    fi
    chmod +x "${found}"
    case "${component}" in
        singbox)
            "${found}" version >/dev/null 2>&1 || die "${run_fail_msg}"
            downloaded_version="$("${found}" version | head -n 1 | awk '{print $3}')"
            ;;
        cloudflared)
            "${found}" --version >/dev/null 2>&1 || die "${run_fail_msg}"
            downloaded_version="$("${found}" --version 2>/dev/null \
                | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
            ;;
    esac
    [ -n "${downloaded_version}" ] || downloaded_version="${version}"
    printf -v "${version_var}" '%s' "${downloaded_version}"
    mkdir -p "$(dirname "${dest}")"
    cp "${found}" "${dest}"
    chmod +x "${dest}"
    rm -rf "${DL_TMP}"; DL_TMP=""; DL_TMP_OWNER_PID=""
}

download_singbox() {
    # 官方源下载，GitHub API asset digest (sha256) 校验；默认追最新版。
    # 骨架与 download_cloudflared 共用 download_github_binary。
    download_github_binary singbox "$1" "$2"
}

download_acme() {
    # $1 解压目录 [$2 版本，默认内置 ACME_VERSION] [$3 期望 sha256]。
    # 内置版本强制用内置 ACME_SHA256 校验；更新到更新的官方
    # release 时上游不发布校验和文件：从官方 GitHub tag 下载，
    # 计算并记录 sha256（给了 SINGBOX_LITE_ACME_SHA256 则强制
    # 校验），再核对包内 VER 与目标版本一致、语法与 dns_cf 齐全。
    local dest_dir="$1" version="${2:-${ACME_VERSION}}" expected="${3:-}"
    local tarball url actual src_ver
    case "${version}" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *) die "acme.sh 版本格式异常: ${version}，已停止。" ;;
    esac
    case "${version}" in *[!0-9.]*) die "acme.sh 版本含非法字符: ${version}，已停止。" ;; esac
    if [ "${version}" = "${ACME_VERSION}" ]; then
        expected="${expected:-${ACME_SHA256}}"
        url="${ACME_TARBALL_URL}"
    else
        expected="${expected:-${SINGBOX_LITE_ACME_SHA256:-}}"
        url="https://github.com/acmesh-official/acme.sh/archive/refs/tags/${version}.tar.gz"
    fi
    DL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/singbox-lite-acme.$$.XXXXXX")"
    DL_TMP_OWNER_PID="${BASHPID}"
    tarball="${DL_TMP}/acme.tar.gz"
    with_progress "下载 acme.sh ${version}" \
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 \
        -o "${tarball}" "${url}" || die "下载 acme.sh 失败，检查网络后重试。"
    actual="$(sha256sum "${tarball}" | awk '{print $1}')"
    DOWNLOADED_ACME_SHA256="${actual}"
    if [ -n "${expected}" ]; then
        [ "${actual}" = "${expected}" ] \
            || die "acme.sh ${version} sha256 校验不通过（期望 ${expected}，实际 ${actual}），已停止，未解压。"
        log "acme.sh ${version} sha256 校验通过。"
    else
        log "acme.sh ${version} sha256: ${actual}（官方未发布校验和，已记录；包内版本与结构校验见下）。"
    fi
    mkdir -p "${dest_dir}"
    tar --no-same-owner -xzf "${tarball}" -C "${dest_dir}" || die "解压 acme.sh 失败，已停止。"
    [ -f "${dest_dir}/acme.sh-${version}/acme.sh" ] \
        || die "acme.sh 压缩包结构异常，已停止。"
    [ -f "${dest_dir}/acme.sh-${version}/dnsapi/dns_cf.sh" ] \
        || die "acme.sh 缺少 dns_cf 插件，已停止。"
    src_ver="$(acme_version_of "${dest_dir}/acme.sh-${version}/acme.sh")"
    [ "${src_ver}" = "${version}" ] \
        || die "acme.sh 包内版本 ${src_ver:-未知} 与目标 ${version} 不一致，已停止，未安装。"
    bash -n "${dest_dir}/acme.sh-${version}/acme.sh" \
        || die "acme.sh 语法校验失败，已停止，未安装。"
    rm -rf "${DL_TMP}"; DL_TMP=""; DL_TMP_OWNER_PID=""
}

acme_version_of() {
    # $1 acme.sh 文件路径 -> VER= 版本（取不到输出空）
    [ -f "$1" ] || return 0
    sed -n 's/^VER=\([0-9][0-9.]*\).*/\1/p' "$1" | head -n 1
}

acme_current_version() {
    acme_version_of "${ACME_HOME}/acme.sh"
}

script_version_of() {
    sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$1" | head -n 1
}

script_repair_since_of() {
    # 从下载到的新脚本读 REPAIR_SINCE 界线（旧脚本可能没有
    # 此常量，不能只看自己这份）。读不到输出空。
    sed -n 's/^REPAIR_SINCE="\([^"]*\)".*/\1/p' "$1" | head -n 1
}

update_crosses_repair_since() {
    # $1 旧版本 $2 新版本 $3 界线：旧 < 界线 <= 新 才算跨界线
    # （已在界线版本或更高不问；界线为空不问）。
    [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
    version_newer "$3" "$1" || return 1
    ! version_newer "$3" "$2"
}

run_repair_after_update() {
    # 用新脚本子进程执行 repair。父进程（更新流程）正持有运行
    # 锁，子进程带 SINGBOX_LITE_PARENT_LOCK=1 不再取锁（同
    # __migrate-state 模式），其余进程仍被父锁挡住。
    SINGBOX_LITE_PARENT_LOCK=1 bash "${OPT_DIR}/install.sh" repair --yes
}

offer_repair_after_update() {
    # $1 旧版本 $2 新版本 $3 新脚本的 REPAIR_SINCE 界线。
    # 跨界线才询问/自动 repair；未跨或选稍后只打印说明。
    # 返回值恒 0：repair 失败不回滚脚本，更新本身算成功。
    local old_version="$1" new_version="$2" since="$3"
    if ! update_crosses_repair_since "${old_version}" "${new_version}" "${since}"; then
        log "更新后如节点不能使用，先运行 singbox repair 一次，再重新导入节点。"
        return 0
    fi
    local do_repair=0
    if [ "${SINGBOX_LITE_UPDATE_ASK_REPAIR:-0}" = "1" ] \
        || { [ "${ASSUME_YES}" -eq 0 ] && [ -t 0 ]; }; then
        # 交互询问（菜单多选更新内部强制 ASSUME_YES=1，靠
        # SINGBOX_LITE_UPDATE_ASK_REPAIR 标记保留询问）。
        local answer=""
        while :; do
            if ! menu_choose \
                "本次更新（${old_version} -> ${new_version}）的内容需要 repair 才生效。" \
                '1' '取消' '选择（回车=1）: ' \
                '1) 立即 repair（会短暂重启 sing-box/nginx 服务，默认）' \
                '2) 稍后手动 repair'; then
                answer="2"
                break
            fi
            answer="${MENU_CHOICE}"
            case "${answer}" in
                1|'') do_repair=1; break ;;
                2) break ;;
                *) invalid_input '请选 1 或 2（回车=1）。' ;;
            esac
        done
    elif [ "${ASSUME_YES}" -eq 1 ]; then
        log "本次更新（${old_version} -> ${new_version}）的内容需要 repair 才生效，--yes 自动执行 repair（会短暂重启 sing-box/nginx 服务）。"
        do_repair=1
    else
        log "更新后如节点不能使用，先运行 singbox repair 一次，再重新导入节点。"
        return 0
    fi
    if [ "${do_repair}" -eq 0 ]; then
        log "已跳过 repair。更新后如节点不能使用，先运行 singbox repair 一次，再重新导入节点。"
        return 0
    fi
    if with_progress "执行 repair（会短暂重启 sing-box/nginx 服务）" \
            run_repair_after_update; then
        log "repair 完成，新版改动已生效。如节点链接有变，请重新导入节点。"
    else
        warn "脚本已更新到 ${new_version}，但 repair 失败（未回滚脚本）。请手动运行 singbox repair，完成后重新导入节点。"
    fi
    return 0
}

download_script_update() {
    # $1: 输出路径。来源默认目标仓库 raw 地址，可用 SINGBOX_LITE_UPDATE_URL 覆盖；
    # SINGBOX_LITE_UPDATE_SHA256 给了就强制校验。
    local dest="$1" url proto_args=""
    url="$(script_update_url)"
    case "${url}" in
        https://*) proto_args="--proto =https --proto-redir =https" ;;
    esac
    # shellcheck disable=SC2086 # proto_args 为固定字面量分词
    with_progress "下载脚本更新" \
        curl -fsSL ${proto_args} --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 120 \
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
    # 拒绝降级：下载到的版本比当前旧（源被回滚/污染）时不替换；
    # 相同版本放行，由调用方报「已最新」。确需降级请手动替换脚本。
    if [ "${new_version}" != "${SCRIPT_VERSION}" ] \
        && ! version_newer "${new_version}" "${SCRIPT_VERSION}"; then
        die "下载的脚本版本 ${new_version} 比当前 ${SCRIPT_VERSION} 旧，拒绝降级，未替换旧脚本（确需降级请手动操作）。"
    fi
    printf '%s' "${new_version}"
}

install_self_script() {
    # 自拷贝到 ${OPT_DIR}/install.sh。bash <(curl ...) 进程替换时
    # $0 是 /dev/fd/63 之类 pipe，readlink -f 得到 /proc/<pid>/fd/pipe:[...]
    # 且内容已被 bash 消费，install/cp 都 stat 失败。此时从更新源
    # 重新下载同一脚本（版本校验不降级）再安装。
    local self_path
    self_path="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
    # 裸写失败显式返回：调用方在 || 上下文时 set -e 抑制，
    # 只看最后一条 ln 会把半截脚本当装好。
    if [ "${self_path}" = "${OPT_DIR}/install.sh" ]; then
        chmod 0700 "${OPT_DIR}/install.sh" || return 1
    elif [ -f "${self_path}" ]; then
        install_file_atomic "${self_path}" "${OPT_DIR}/install.sh" 0700 || return 1
    else
        log "经管道/进程替换运行，重新下载脚本安装到 ${OPT_DIR}/install.sh ..."
        local tmp_self="${TMP_DIR:-/tmp}/install-self.sh"
        download_script_update "${tmp_self}" >/dev/null || return 1
        install_file_atomic "${tmp_self}" "${OPT_DIR}/install.sh" 0700 || return 1
    fi
    ln -sfn "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}"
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
        if [ "${field}" = "uuid" ] || [ "${field}" = "cdn_uuid" ] || [ "${field}" = "tunnel_uuid" ]; then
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

validate_inbound_users() {
    # 生成配置前校验：每个已启用协议至少有一个绑定用户且凭据
    # 非空。否则会产出 "users": []，sing-box check 才报错且
    # 定位不到协议；users_json_for 在命令替换子 shell 里 die
    # 也传不回调用方（finish_change 的 || 上下文更会吞掉）。
    # 这里在主 shell 明确报错并 return 1，旧配置不被覆盖。
    local proto field name count
    for proto in "${PROTOCOL_FEATURE_LIST[@]}"; do
        feature_enabled "${proto}" || continue
        case "${proto}" in
            reality)
                if reality_inner_anytls; then
                    field="reality_anytls_password"
                else
                    field="uuid"
                fi ;;
            anytls) field="anytls_password" ;;
            hy2) field="hy2_password" ;;
            cdn) field="cdn_uuid" ;;
            tunnel) field="tunnel_uuid" ;;
            ss2022) field="ss_user_psk" ;;
        esac
        count=0
        for name in $(bound_outbounds_for "${proto}"); do
            count=$((count + 1))
            if [ -z "$(cred_field "${name}" "${field}")" ]; then
                printf '错误: 协议 %s 的绑定出站 %s 缺少凭据字段 %s（%s/%s.json 缺失、损坏或该字段为空），已停止生成配置。请修复凭据文件，或用 singbox reset-credentials %s 重置后重试。\n' \
                    "${proto}" "${name}" "${field}" "${CREDENTIALS_DIR}" "${name}" "${name}" >&2
                return 1
            fi
        done
        if [ "${count}" -eq 0 ]; then
            printf '错误: 协议 %s 已启用但没有任何绑定出站用户（users 为空），已停止生成配置。请检查 %s 下凭据文件的 bindings，或用 singbox set-binding 绑定后重试。\n' \
                "${proto}" "${CREDENTIALS_DIR}" >&2
            return 1
        fi
    done
    return 0
}

write_singbox_config() {
    validate_disk_outbounds warn-ghost || return 1
    validate_inbound_users || return 1
    local obfs_block=""
    if feature_enabled hy2 && [ "${CFG_HY2_OBFS}" = "1" ] \
        && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
        obfs_block="$(hy2_obfs_json),"
    fi
    ensure_anytls_padding
    # 路由顺序：SS2022 来源限制 -> direct resolve -> 私网拦截 ->
    # 中转 auth_user -> WARP 域名（仅 direct）-> direct -> 拒绝。
    # 来源限制排最前：非白名单来源在触发本机 DNS 解析前就被拒。
    # 中转用户命中 WARP 域名仍走中转（其规则在前、且 WARP 规则只认
    # auth_user=direct）。resolve 只给 direct：域名先在本机解析成 IP，
    # 下一条 ip_cidr 才能拦住解析到私网的域名（否则域名目的地不匹配
    # ip_cidr 可绕过）；中转用户不本地解析，域名原样交给中转站解析，
    # 避免本机 DNS 泄露与中转侧解析结果不一致。direct 拨号用 resolve
    # 的结果，不二次解析，防 DNS rebinding 检查后换 IP。
    local relay_block="" wg_endpoints_block="" route_rules="" name f sep=","
    for name in $(all_outbound_names); do
        if [ "${name}" != "direct" ] && [ -n "$(outbound_bindings "${name}")" ]; then
            route_rules="${route_rules}${sep}
      { \"auth_user\": [\"$(json_escape "${name}")\"], \"outbound\": \"$(json_escape "${name}")\" }"
            sep=","
        fi
        # 零绑定（或只绑已删除协议残留）的出站仅存储，不进配置：
        # 没有入站用户能路由到它，写进去只会暴露凭据面。
        if [ "${name}" != "direct" ] \
            && [ -n "$(outbound_bindings "${name}")" ]; then
            f="${OUTBOUNDS_DIR}/${name}.json"
            [ -f "${f}" ] || die "缺少出站文件 ${f}，无法生成配置。"
            if [ "$(jq -r '.type // ""' "${f}" 2>/dev/null)" = "wireguard" ]; then
                # sing-box 1.13+ outbounds 无 wireguard 类型：改注入
                # endpoints（route 规则按 tag 引用 endpoint 同样有效）
                wg_endpoints_block="${wg_endpoints_block}${wg_endpoints_block:+,}
    $(cat "${f}")"
            else
                relay_block="${relay_block},
    $(cat "${f}")"
            fi
        fi
    done
    # route.final 只能填出站 tag（sing-box 1.13+ 无 block 出站），
    # 故内置一个指向 127.0.0.1:1 的 socks 出站冒充 reject 作 final：
    # 末条 reject 规则已拦住一切未匹配流量，final 实际不可达，
    # 只是兜底保证未知 auth_user 绝不落到 direct。
    # 私网/保留段：IPv4 私网+保留、IPv6 私网+保留、IPv4-mapped
    # （::ffff:x.x.x.x）对应的私网段、NAT64 well-known 与本地段
    # （64:ff9b::/96、64:ff9b:1::/48 内嵌 IPv4 可达私网），外加
    # 本机公网 IP（防经节点回环打本机服务）。
    # 内嵌 IPv4 形式与 is_private_ip/cidr_covers_private 同
    # 口径全列：mapped(::ffff:x)、SIIT(::ffff:0:x)、
    # compatible(::x，如 ::7f00:1=127.0.0.1)、6to4
    # (2002:xxxx::)、Teredo(2001::/32) 都不能绕过私网拦截。
    local private_cidrs='"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.51.100.0/24", "198.18.0.0/15", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4", "::/128", "::1/128", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001:db8::/32", "fc00::/7", "fe80::/10", "ff00::/8", "::ffff:0:0/104", "::ffff:a00:0/104", "::ffff:6440:0/106", "::ffff:7f00:0/104", "::ffff:a9fe:0/112", "::ffff:ac10:0/108", "::ffff:c000:0/120", "::ffff:c000:200/120", "::ffff:c0a8:0/112", "::ffff:c612:0/111", "::ffff:c633:6400/120", "::ffff:cb00:7100/120", "::ffff:e000:0/100", "::ffff:f000:0/100", "::/104", "::a00:0/104", "::6440:0/106", "::7f00:0/104", "::a9fe:0/112", "::ac10:0/108", "::c000:0/120", "::c0a8:0/112", "::e000:0/100", "::f000:0/100", "::ffff:0:0:0/104", "::ffff:0:a00:0/104", "::ffff:0:6440:0/106", "::ffff:0:7f00:0/104", "::ffff:0:a9fe:0/112", "::ffff:0:ac10:0/108", "::ffff:0:c000:0/120", "::ffff:0:c0a8:0/112", "::ffff:0:e000:0/100", "::ffff:0:f000:0/100", "2001::/32", "2002:0::/24", "2002:a00::/24", "2002:6440::/26", "2002:7f00::/24", "2002:a9fe::/32", "2002:ac10::/28", "2002:c000::/40", "2002:c0a8::/32", "2002:e000::/20", "2002:f000::/20"'
    if [ -n "${CFG_PUBLIC_IPV4:-}" ] && validate_ipv4 "${CFG_PUBLIC_IPV4}"; then
        private_cidrs="${private_cidrs}, \"${CFG_PUBLIC_IPV4}/32\""
    fi
    if [ -n "${CFG_PUBLIC_IPV6:-}" ] && validate_ipv6 "${CFG_PUBLIC_IPV6}"; then
        private_cidrs="${private_cidrs}, \"${CFG_PUBLIC_IPV6}/128\""
    fi
    local ss_allow_rule=""
    if feature_enabled ss2022 && [ -n "${CFG_SS_ALLOW_IP}" ]; then
        # 状态被手改时 SS_ALLOW_IP 直拼 JSON：先校验，
        # 非法明确报错停生成，不产出注入/损坏配置。
        if ! validate_ipv4 "${CFG_SS_ALLOW_IP}" \
            && ! validate_ipv6 "${CFG_SS_ALLOW_IP}"; then
            printf '错误: SS_ALLOW_IP 不合法: %s（应为单个 IPv4/IPv6 地址），已停止生成配置。请修复状态文件或重新设置后重试。\n' \
                "${CFG_SS_ALLOW_IP}" >&2
            return 1
        fi
        local cidr="${CFG_SS_ALLOW_IP}"
        validate_ipv6 "${cidr}" && cidr="${cidr}/128" || cidr="${cidr}/32"
        ss_allow_rule="
      { \"inbound\": [\"ss2022-in\"], \"source_ip_cidr\": [\"${cidr}\"], \"invert\": true, \"action\": \"reject\" },"
    fi
    local endpoints_block="" endpoints_items="${wg_endpoints_block}"
    if warp_active; then
        endpoints_items="${endpoints_items}${endpoints_items:+,}
    $(warp_endpoint_json)"
        route_rules="${route_rules}${sep}
      $(warp_route_rule_json)"
        sep=","
    elif [ "${CFG_WARP_ENABLED}" = "1" ]; then
        warn "WARP 已启用但未就绪（凭据缺失或注册未成功），本次配置不含 WARP 分流，direct 全部直连。运行 singbox warp rebuild 重试。"
    fi
    if [ -n "${endpoints_items}" ]; then
        endpoints_block=",
  \"endpoints\": [${endpoints_items}
  ]"
    fi
    if [ -n "$(outbound_bindings direct)" ]; then
        route_rules="${route_rules}${sep}
      { \"auth_user\": [\"direct\"], \"outbound\": \"direct\" }"
        sep=","
    fi

    local inbounds="" isep="" listen_addr="::"
    ipv6_stack_available || listen_addr="0.0.0.0"
    if feature_enabled reality; then
        # 内层二选一：vless（默认，存量形态不变）/ anytls
        # （连接复用+填充，users 为每出站独立密码）。tag、
        # 内部端口、tls.reality 块与 nginx SNI 分流两内层
        # 一致，doctor/test-nodes 按 type 区分。
        local reality_users reality_padding_block=""
        # 无 nginx（一档/tunnel 搭配）Reality 直听主端口；
        # 有 nginx（cdn/camo）退到内部端口经 SNI 分流。
        # 升档时链接地址/端口/SNI/密钥不变。
        local reality_listen="127.0.0.1" reality_port="${INTERNAL_REALITY_PORT}"
        if ! needs_nginx; then
            reality_listen="${listen_addr}"; reality_port="${CFG_PORT}"
        fi
        if reality_inner_anytls; then
            reality_users="$(users_json_for reality reality_anytls_password)"
            reality_padding_block="
      \"padding_scheme\": $(anytls_padding_json),"
            inbounds="${inbounds}${isep}
    {
      \"type\": \"anytls\",
      \"tag\": \"vless-reality-in\",
      \"listen\": \"${reality_listen}\",
      \"listen_port\": ${reality_port},
      \"users\": [${reality_users}
      ],${reality_padding_block}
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
        else
            inbounds="${inbounds}${isep}
    {
      \"type\": \"vless\",
      \"tag\": \"vless-reality-in\",
      \"listen\": \"${reality_listen}\",
      \"listen_port\": ${reality_port},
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
        fi
        isep=","
    fi
    if feature_enabled anytls; then
        # AnyTLS 独立端口对外直连（不经 nginx），TLS 用伪装域名+证书。
        inbounds="${inbounds}${isep}
    {
      \"type\": \"anytls\",
      \"tag\": \"anytls-in\",
      \"listen\": \"${listen_addr}\",
      \"listen_port\": ${CFG_ANYTLS_PORT},
      \"users\": [$(users_json_for anytls anytls_password)
      ],
      \"padding_scheme\": $(anytls_padding_json),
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
      \"listen\": \"${listen_addr}\",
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
    if feature_enabled tunnel; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"vless\",
      \"tag\": \"vless-tunnel-in\",
      \"listen\": \"127.0.0.1\",
      \"listen_port\": ${INTERNAL_TUNNEL_WS_PORT},
      \"users\": [$(users_json_for tunnel tunnel_uuid)
      ],
      \"transport\": {
        \"type\": \"ws\",
        \"path\": \"$(json_escape "${CFG_TUNNEL_PATH}")\"
      }
    }"
        isep=","
    fi
    if feature_enabled ss2022; then
        inbounds="${inbounds}${isep}
    {
      \"type\": \"shadowsocks\",
      \"tag\": \"ss2022-in\",
      \"listen\": \"${listen_addr}\",
      \"listen_port\": ${CFG_SS_PORT},
      \"method\": \"2022-blake3-aes-128-gcm\",
      \"password\": \"$(json_escape "${CFG_SS_SERVER_PSK}")\",
      \"users\": [$(users_json_for ss2022 ss_user_psk)
      ]
    }"
        isep=","
    fi

    # dns/resolver 新字段按已装 sing-box 版本条件输出
    # （<1.12 或版本探不到时省略，见 singbox_supports_modern_dns）
    local dns_block="" resolver_line=""
    if singbox_supports_modern_dns; then
        dns_block='
  "dns": {
    "servers": [
      { "type": "local", "tag": "local" }
    ],
    "final": "local"
  },'
        resolver_line=',
    "default_domain_resolver": "local"'
    fi
    cat > "$1" <<EOF
{
  "log": { "level": "warn", "timestamp": true },${dns_block}
  "inbounds": [${inbounds}
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" },
    { "type": "socks", "tag": "reject", "server": "127.0.0.1", "server_port": 1 }${relay_block}
  ]${endpoints_block},
  "route": {
    "rules": [${ss_allow_rule}
      { "auth_user": ["direct"], "action": "resolve" },
      { "ip_cidr": [${private_cidrs}],
        "action": "reject" }${route_rules},
      { "action": "reject" }
    ],
    "final": "reject"${resolver_line}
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
    if feature_enabled camo; then
        # 有伪装站：未知/无 SNI 落内部 HTTPS 伪装站。
        default_backend="127.0.0.1:${INTERNAL_HTTPS_PORT}"
    else
        # 无伪装站（CDN 无伪装站/Reality 搭配）：未知/无 SNI
        # 探测流量进黑洞 127.0.0.1:9（discard 端口，通常无
        # 监听立即拒绝），不暴露 CDN 证书；只有 SNI 精确
        # 命中 Reality/CDN 域名才转发对应后端。CDN 域名
        # 非秘密路径在内部 HTTPS 返回 404。
        default_backend="127.0.0.1:9"
    fi
    # 域名为空时不写 map 行：单参数 map 行会让 nginx -t 直接
    # emerg（invalid number of the map parameters）。正常状态
    # 功能启用必有域名，这里防状态残缺时整份配置不可用。
    if feature_enabled reality && [ -n "${CFG_REALITY_TARGET}" ]; then
        map_lines="${map_lines}
        ${CFG_REALITY_TARGET}  127.0.0.1:${INTERNAL_REALITY_PORT};"
    fi
    if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ]; then
        map_lines="${map_lines}
        ${CFG_CAMO_DOMAIN}  127.0.0.1:${INTERNAL_HTTPS_PORT};"
    fi
    if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
        map_lines="${map_lines}
        ${CFG_CDN_DOMAIN}  127.0.0.1:${INTERNAL_HTTPS_PORT};"
    fi

    local http_block=""
    if needs_cf_cert; then
        local cdn_location=""
        if feature_enabled cdn && [ -n "${CFG_CDN_PATH}" ]; then
            cdn_location="
        location = ${CFG_CDN_PATH} {
            access_log off;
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
            # 未启用伪装站时不对外服务伪装站：CDN 域名非秘密路径
            # 返回普通 404（与 README 一致，只装 CDN 不带伪装站）。
            local camo_root=""
            if feature_enabled camo; then
                camo_root="
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;
        location / { try_files \$uri \$uri/ =404; }"
            else
                camo_root="
        location / { return 404; }"
            fi
            servers="
    server {
        listen 127.0.0.1:${INTERNAL_HTTPS_PORT} ssl default_server;
        server_name ${CFG_CAMO_DOMAIN:-_};
        ssl_certificate ${CAMO_CERT_PATH};
        ssl_certificate_key ${CAMO_KEY_PATH};
        ssl_protocols TLSv1.2 TLSv1.3;${security_headers}${camo_root}
    }"
            if feature_enabled cdn; then
                servers="${servers}
    server {
        listen 127.0.0.1:${INTERNAL_HTTPS_PORT} ssl;
        server_name ${CFG_CDN_DOMAIN:-_};
        ssl_certificate ${CERT_PATH};
        ssl_certificate_key ${KEY_PATH};
        ssl_protocols TLSv1.2 TLSv1.3;${security_headers}${camo_root}${cdn_location}
    }"
            fi
        else
            local server_names="_"
            # 只列已启用功能的域名：禁用后保留的域名不进
            # server_name（证书 SAN 可能已不含它）。
            if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ]; then
                server_names="${CFG_CAMO_DOMAIN} ${server_names}"
            fi
            if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
                server_names="${CFG_CDN_DOMAIN} ${server_names}"
            fi
            local root_location
            if feature_enabled camo; then
                root_location="
        root ${WEB_ROOT};
        index index.html;
        error_page 404 /404.html;
        location / { try_files \$uri \$uri/ =404; }"
            else
                # 未启用伪装站（含只装 CDN）：非秘密路径普通 404，
                # 不对外服务伪装站（与 README 一致）。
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
        if feature_enabled hy2 || { feature_enabled tunnel && feature_enabled camo; }; then
            # 内部 HTTP 伪装站（只绑 127.0.0.1）：Hy2 masquerade
            # 目标 + Tunnel 域名非秘密路径的 ingress 回落。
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
        if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ]; then
            local http_listen6=""
            ipv6_stack_available && http_listen6="
        listen [::]:${HTTP_PORT};"
            redirect_block="
    server {
        listen ${HTTP_PORT};${http_listen6}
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
    if feature_enabled cdn && [ -n "${CFG_CDN_ORIGIN_PORT}" ] \
        && [ "${CFG_CDN_ORIGIN_PORT}" != "${CFG_PORT}" ]; then
        cdn_listen="
        listen ${CFG_CDN_ORIGIN_PORT};"
        if ipv6_stack_available; then
            cdn_listen="${cdn_listen}
        listen [::]:${CFG_CDN_ORIGIN_PORT};"
        fi
    fi
    local main_listen6=""
    ipv6_stack_available && main_listen6="
        listen [::]:${CFG_PORT};"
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
        listen ${CFG_PORT};${main_listen6}${cdn_listen}
        ssl_preread on;
        proxy_pass \$singbox_lite_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
    }
}
${http_block}
EOF
}

publish_singbox_config() {
    # 原子发布 sing-box 配置（照 DDNS refresh 范式）：同目录
    # mktemp 写临时文件 -> sing-box check 校验 -> mv 原子替换。
    # 旧写法原地截断覆写 CONFIG_PATH 后才校验，校验失败/
    # 中途被杀时磁盘上只剩截断或非法配置，服务一重启就起
    # 不来；现在任一步失败删 tmp、旧配置原样保留。
    local dir tmp stale
    dir="$(dirname "${CONFIG_PATH}")"
    mkdir -p "${dir}" || return 1
    ( set +f
      for stale in "${dir}"/.config-publish.*; do
          [ -e "${stale}" ] || [ -L "${stale}" ] || continue
          rm -f "${stale}"
      done )
    tmp="$(mktemp "${dir}/.config-publish.XXXXXX")" || return 1
    if ! write_singbox_config "${tmp}"; then
        rm -f "${tmp}"; return 1
    fi
    chmod 600 "${tmp}" || { rm -f "${tmp}"; return 1; }
    # 属主 mv 前确认（mv 后原样保留）：失败旧配置原样保留，
    # 不留服务用户读不了的 root 所有 600 配置。
    chown "${SERVICE_USER}:${SERVICE_USER}" "${tmp}" 2>/dev/null \
        || { rm -f "${tmp}"; return 1; }
    if ! "${BIN_PATH}" check -c "${tmp}"; then
        rm -f "${tmp}"; return 1
    fi
    mv "${tmp}" "${CONFIG_PATH}" || { rm -f "${tmp}"; return 1; }
    return 0
}

publish_nginx_config() {
    # 原子发布 nginx 配置：同目录 mktemp -> nginx -t 校验
    # -> mv 原子替换，失败删 tmp、旧配置原样保留（同上）。
    local dir tmp stale
    dir="$(dirname "${NGINX_CONF}")"
    mkdir -p "${dir}" || return 1
    ( set +f
      for stale in "${dir}"/.nginx-publish.*; do
          [ -e "${stale}" ] || [ -L "${stale}" ] || continue
          rm -f "${stale}"
      done )
    tmp="$(mktemp "${dir}/.nginx-publish.XXXXXX")" || return 1
    if ! write_nginx_config "${tmp}"; then
        rm -f "${tmp}"; return 1
    fi
    chmod 644 "${tmp}" || { rm -f "${tmp}"; return 1; }
    if ! /usr/sbin/nginx -t -c "${tmp}" -q; then
        rm -f "${tmp}"; return 1
    fi
    mv "${tmp}" "${NGINX_CONF}" || { rm -f "${tmp}"; return 1; }
    chmod 644 "${NGINX_CONF}" || return 1
    return 0
}

# 伪装站身份：公司名生成式拼读（无固定名池，机器多了不撞车；
# 首词决定伪装前缀唯一性），品牌色随机抽取，均存入状态，
# repair/修改/更新沿用已存值，避免多台机器同一伪装指纹。
CAMO_THEMES=(blue teal indigo slate steel)
CAMO_COMPANY_SUFFIXES=(Technologies Systems Networks Labs Group
    Solutions Partners Dynamics)

random_index() {
    # $1: 上界（不含）。/dev/urandom 取 2 字节取模，偏差可忽略。
    local n
    n="$(od -An -tu2 -N2 /dev/urandom | tr -d ' \n')"
    [ -n "${n}" ] || n="${RANDOM}"
    printf '%s' "$((n % $1))"
}

random_camo_company() {
    # 生成式公司名：三音节拼读首词（辅音/元音交替，7-11
    # 字母，首字母大写，如 Tarvelin/Morvanta）+ 常见公司
    # 后缀。无固定名池，首词空间足够大，机器多了也不撞车；
    # 撞已用域名时自动前缀路径还会重抽兜底（见
    # cf_check_one_dns_conflict）。随机源用 random_index
    # （/dev/urandom），不引入新依赖。
    # 首音节可带辅音丛，后续音节单辅音起头、单响音收尾，
    # 避免辅音堆叠读不出来。
    local onsets=(b br d dr f fl g gr h k kr l m n p pr r s sk st
        t tr v z)
    local singles=(b d f g h k l m n p r s t v z)
    local vowels=(a e i o u)
    local codas=("" l m n r s)
    local first="" syllable i
    while [ "${#first}" -lt 7 ] || [ "${#first}" -gt 11 ]; do
        first=""
        for i in 1 2 3; do
            if [ "${i}" -eq 1 ]; then
                syllable="${onsets[$(random_index "${#onsets[@]}")]}"
            else
                syllable="${singles[$(random_index "${#singles[@]}")]}"
            fi
            syllable="${syllable}${vowels[$(random_index "${#vowels[@]}")]}"
            syllable="${syllable}${codas[$(random_index "${#codas[@]}")]}"
            first="${first}${syllable}"
        done
    done
    first="$(printf '%s' "${first:0:1}" | tr 'a-z' 'A-Z')${first:1}"
    printf '%s %s' "${first}" \
        "${CAMO_COMPANY_SUFFIXES[$(random_index "${#CAMO_COMPANY_SUFFIXES[@]}")]}"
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


# ---------- 每台随机：AnyTLS 填充 / Hy2 gecko 包大小 ----------
# 随机参数安装时生成并存入状态，repair/更新/重生成配置复用
# 同一套；存量无记录时生成一次并随下次落盘持久化，之后稳定。
# 目的：避免所有安装同一套可统计指纹（填充包大小分布、gecko
# 分片大小、伪装站页面特征）被批量标记。

anytls_padding_valid() {
    # $1 分号分隔的 scheme 行。结构须与官方默认同形：
    # stop=N 后跟 0..N-1 行，每行逗号分隔的 数字-数字 或 c。
    local scheme="$1" line idx=0 stop=""
    [ -n "${scheme}" ] || return 1
    local IFS=';'
    for line in ${scheme}; do
        if [ "${idx}" -eq 0 ]; then
            case "${line}" in
                stop=[0-9]*) stop="${line#stop=}" ;;
                *) return 1 ;;
            esac
            case "${stop}" in ''|*[!0-9]*|0?*) return 1 ;; esac
            [ "${#stop}" -le 2 ] || return 1
            [ "${stop}" -ge 1 ] && [ "${stop}" -le 16 ] || return 1
        else
            case "${line}" in
                "$((idx - 1))="*) ;;
                *) return 1 ;;
            esac
            local rest="${line#*=}" seg lo hi
            local IFS=','
            for seg in ${rest}; do
                if [ "${seg}" = "c" ]; then continue; fi
                case "${seg}" in
                    [0-9]*-[0-9]*) ;;
                    *) return 1 ;;
                esac
                lo="${seg%%-*}"; hi="${seg##*-}"
                case "${lo}${hi}" in *[!0-9]*) return 1 ;; esac
                case "${lo}" in 0?*) return 1 ;; esac
                case "${hi}" in 0?*) return 1 ;; esac
                [ "${#lo}" -le 4 ] && [ "${#hi}" -le 4 ] || return 1
                [ "${lo}" -ge 1 ] && [ "${lo}" -le "${hi}" ] \
                    && [ "${hi}" -le 4096 ] || return 1
            done
            IFS=';'
        fi
        idx=$((idx + 1))
    done
    unset IFS
    [ "${idx}" -eq $((stop + 1)) ]
}

random_anytls_padding() {
    # 在官方默认方案结构内扰动数值：stop 与行数不变，
    # 各段范围量级与默认相近（前期填充总量不夸张）。
    local a lo hi out i seg
    a="$(random_range 24 40)"
    lo="$(random_range 80 140)"; hi=$((lo + $(random_range 200 360)))
    out="stop=8;0=${a}-${a};1=${lo}-${hi}"
    # 第 2 行：首段 + 3 组 c,大段（同默认结构）
    lo="$(random_range 320 480)"; hi=$((lo + $(random_range 80 160)))
    seg="2=${lo}-${hi}"
    for i in 1 2 3; do
        lo="$(random_range 420 620)"; hi=$((lo + $(random_range 300 560)))
        seg="${seg},c,${lo}-${hi}"
    done
    out="${out};${seg}"
    a="$(random_range 8 12)"
    lo="$(random_range 420 620)"; hi=$((lo + $(random_range 300 560)))
    out="${out};3=${a}-${a},${lo}-${hi}"
    for i in 4 5 6 7; do
        lo="$(random_range 420 620)"; hi=$((lo + $(random_range 300 560)))
        out="${out};${i}=${lo}-${hi}"
    done
    printf '%s' "${out}"
}

ensure_anytls_padding() {
    # 独立 AnyTLS 与 Reality 内层 AnyTLS 共用同一随机填充
    # 方案；只选杂交（未勾独立 anytls）时也要生成。
    feature_enabled anytls || reality_inner_anytls || return 0
    anytls_padding_valid "${CFG_ANYTLS_PADDING:-}" && return 0
    CFG_ANYTLS_PADDING="$(random_anytls_padding)"
}

anytls_padding_json() {
    # 输出 JSON 数组字面量（scheme 字符集仅数字/字母/=,-,; 安全）
    printf '["%s"]' "$(printf '%s' "${CFG_ANYTLS_PADDING}" | sed 's/;/","/g')"
}

hy2_obfs_display() {
    # 当前混淆显示名：关 / gecko / salamander。类型无记录
    # （存量）按现有实际配置 Salamander 显示，不自动迁移。
    if [ "${CFG_HY2_OBFS:-1}" != "1" ]; then
        printf '关'
    elif [ "${CFG_HY2_OBFS_TYPE:-}" = "gecko" ]; then
        printf 'gecko'
    else
        printf 'salamander'
    fi
}

ensure_hy2_obfs() {
    # 类型无记录补 Salamander（存量实际配置）；新装入口已显式
    # 设 gecko/用户选择，不走这里改默认。gecko 包大小无记录
    # 或不合法时随机生成一次（min<max<=1452），之后稳定。
    case "${CFG_HY2_OBFS_TYPE:-}" in
        gecko|salamander) ;;
        *) CFG_HY2_OBFS_TYPE="salamander" ;;
    esac
    if [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ]; then
        case "${CFG_HY2_GECKO_MIN:-}" in ''|*[!0-9]*) CFG_HY2_GECKO_MIN="" ;; esac
        case "${CFG_HY2_GECKO_MAX:-}" in ''|*[!0-9]*) CFG_HY2_GECKO_MAX="" ;; esac
        # 超长数字先按位数判废再进算术比较：999...9 进
        # test 比较溢出报错会被当成范围合法，巨数直达配置。
        [ "${#CFG_HY2_GECKO_MIN}" -le 4 ] || CFG_HY2_GECKO_MIN=""
        [ "${#CFG_HY2_GECKO_MAX}" -le 4 ] || CFG_HY2_GECKO_MAX=""
        CFG_HY2_GECKO_MIN="$(normalize_number "${CFG_HY2_GECKO_MIN}")"
        CFG_HY2_GECKO_MAX="$(normalize_number "${CFG_HY2_GECKO_MAX}")"
        if [ -z "${CFG_HY2_GECKO_MIN}" ] || [ -z "${CFG_HY2_GECKO_MAX}" ] \
            || [ "${CFG_HY2_GECKO_MIN}" -lt 128 ] \
            || [ "${CFG_HY2_GECKO_MIN}" -ge "${CFG_HY2_GECKO_MAX}" ] \
            || [ "${CFG_HY2_GECKO_MAX}" -gt 1452 ]; then
            CFG_HY2_GECKO_MIN="$(random_range 400 700)"
            CFG_HY2_GECKO_MAX="$(random_range 1000 1452)"
        fi
    fi
}

hy2_obfs_json() {
    # sing-box obfs 对象字面量（调用方已确认混淆开且密码非空）
    ensure_hy2_obfs
    if [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ]; then
        printf '"obfs": { "type": "gecko", "password": "%s", "min_packet_size": %s, "max_packet_size": %s }' \
            "$(json_escape "${CFG_HY2_OBFS_PASSWORD}")" \
            "${CFG_HY2_GECKO_MIN}" "${CFG_HY2_GECKO_MAX}"
    else
        printf '"obfs": { "type": "salamander", "password": "%s" }' \
            "$(json_escape "${CFG_HY2_OBFS_PASSWORD}")"
    fi
}

prompt_hy2_obfs_type() {
    # 交互选 Hy2 混淆类型（编号，回车默认 gecko）。兼容要求
    # 正常说明、让用户知情选择，不用警告语气。0/EOF 返回 1。
    local answer=""
    while :; do
        menu_choose 'Hysteria2 混淆类型:' '1' '返回' '选择（回车=1）: ' \
            '1) gecko（默认，握手包随机分片；客户端需 sing-box 1.14+ / mihomo 1.19.34+ / hysteria 2.9.2+，老客户端可能丢节点）' \
            '2) salamander（兼容面最广）' '3) 关闭混淆' \
            '0) 返回' || return 1
        answer="${MENU_CHOICE}"
        case "$(normalize_number "${answer}")" in
            ''|1) CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="gecko"; return 0 ;;
            2) CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="salamander"; return 0 ;;
            3) CFG_HY2_OBFS=0; CFG_HY2_OBFS_TYPE="salamander"; return 0 ;;
            0) return 1 ;;
            *) invalid_input '请选 1/2/3/0。' ;;
        esac
    done
}

collect_hy2_obfs_interactive() {
    # 选了 Hy2 时定混淆类型：环境变量已给则照用，否则编号
    # 选择（回车默认 gecko，含兼容说明）。
    feature_enabled hy2 || return 0
    local preset
    preset="$(printf '%s' "${HY2_OBFS_TYPE:-}" | tr 'A-Z' 'a-z')"
    case "${preset}" in
        gecko|salamander)
            CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="${preset}"; return 0 ;;
        off|none)
            CFG_HY2_OBFS=0; CFG_HY2_OBFS_TYPE="salamander"; return 0 ;;
        '') ;;
        *) die "HY2_OBFS_TYPE 不合法: ${preset}（可选 gecko/salamander，默认 gecko）。" ;;
    esac
    prompt_hy2_obfs_type
}

prompt_reality_inner() {
    # 交互选 Reality 内层（箭头单选/编号回退，回车默认
    # VLESS+Vision）。AnyTLS 选项带客户端兼容提醒，让用户
    # 知情选择。0/EOF 返回 1。
    local answer="" default_key=1
    [ "$(reality_inner)" = "anytls" ] && default_key=2
    while :; do
        menu_choose 'Reality 内层协议:' "${default_key}" '返回' \
            "选择（回车=${default_key}）: " \
            '1) VLESS+Vision（默认，客户端兼容最广）' \
            "2) AnyTLS（连接复用+填充；${REALITY_ANYTLS_CLIENT_NOTE}）" \
            '0) 返回' || return 1
        answer="${MENU_CHOICE}"
        case "$(normalize_number "${answer}")" in
            ''|1) CFG_REALITY_INNER="vless"; return 0 ;;
            2) CFG_REALITY_INNER="anytls"; return 0 ;;
            0) return 1 ;;
            *) invalid_input '请选 1/2/0。' ;;
        esac
    done
}

collect_reality_inner_interactive() {
    # 选了 Reality 时定内层：--reality-inner/REALITY_INNER
    # 预设照用（非法报错）；已选定（汇总页改协议/改域名回
    # 到这里）不重复问、不丢选择；未选 Reality 清残值；
    # 非交互未给预设默认 vless。
    if ! feature_enabled reality; then
        CFG_REALITY_INNER=""
        return 0
    fi
    local preset
    preset="$(printf '%s' "${CLI_REALITY_INNER:-$(input_value REALITY_INNER)}" | tr 'A-Z' 'a-z')"
    case "${preset}" in
        vless|anytls) CFG_REALITY_INNER="${preset}"; return 0 ;;
        '') ;;
        *) die "REALITY_INNER 不合法: ${preset}（可选 vless/anytls，默认 vless）。" ;;
    esac
    case "${CFG_REALITY_INNER:-}" in
        vless|anytls) return 0 ;;
    esac
    # 非 tty 时 menu_choose 回退编号输入（与其它 collect 一致）；
    # --yes 未给预设才默认 vless。
    if [ "${ASSUME_YES}" -ne 1 ]; then
        prompt_reality_inner
    else
        CFG_REALITY_INNER="vless"
    fi
}

camo_pick() {
    # $1 种子整数 $2 盐 $3 选项数：确定性伪随机下标（同种子
    # 同结果，保证同机页面身份稳定；不同种子组合各异）。
    local x=$(( ($1 ^ ($2 * 2654435761)) & 2147483647 ))
    x=$(( (x * 1103515245 + 12345) & 2147483647 ))
    printf '%s' "$((x % $3))"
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
    # 页面随机种子：标题/文案/登录接口/报错/结构变体由此派生，
    # 存状态沿用（repair/更新/改域名不重刷，页面身份稳定）；
    # 存量无种子时生成一次并随落盘持久化。
    if ! printf '%s' "${CFG_CAMO_PAGE_SEED:-}" | grep -qE '^[0-9a-f]{8,16}$'; then
        CFG_CAMO_PAGE_SEED="$(openssl rand -hex 6)"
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

reset_camo_identity() {
    # 清空全部伪装身份字段（公司名/主题/公告/指标/页面种子）：
    # 自动前缀撞已用域名重抽时整套换新，避免公司名与页面
    # 身份不一致。存量/repair/改域名不走这里。
    CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""; CFG_CAMO_NEWS_DAYS=""
    CFG_CAMO_UPTIME=""; CFG_CAMO_EMPLOYEES=""; CFG_CAMO_OFFICES=""
    CFG_CAMO_EXT=""; CFG_CAMO_PAGE_SEED=""
}

redraw_camo_identity() {
    # 自动前缀撞已用域名时重抽整套伪装身份并同步前缀/域名；
    # 新域名与 CDN/Tunnel/Reality 域名相同时继续重抽。
    local zone="${CFG_CAMO_ZONE:-${CFG_ZONE}}" i
    for i in 1 2 3 4 5; do
        reset_camo_identity
        ensure_camo_identity
        CFG_CAMO_PREFIX="$(camo_company_prefix)"
        CFG_CAMO_DOMAIN="$(join_domain "${CFG_CAMO_PREFIX}" "${zone}")"
        case "${CFG_CAMO_DOMAIN}" in
            "${CFG_CDN_DOMAIN:-}"|"${CFG_TUNNEL_DOMAIN:-}"|"${CFG_REALITY_TARGET:-}")
                continue ;;
        esac
        return 0
    done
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
    # 历史版本遗留页（现生成集已无 login/announcements）
    # 重生成时清掉，不让旧页面继续被服务。
    rm -f "${root}/login.html" "${root}/announcements.html"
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

    # 页面变体全部由状态里的种子派生：同机重生成完全一致，
    # 不同机器标题/文案/配色细节/登录接口/报错/结构组合各异，
    # 避免所有安装同一套页面指纹被批量标记。
    local seed_num=$((16#${CFG_CAMO_PAGE_SEED:0:8}))
    local cls="-${CFG_CAMO_PAGE_SEED:6:4}"
    local portal_names=("Employee Portal" "Staff Portal" "Internal Portal" \
        "Workplace Portal" "Company Intranet" "Employee Center")
    local portal_name="${portal_names[$(camo_pick "${seed_num}" 11 6)]}"
    local title_suffix home_title
    case "$(camo_pick "${seed_num}" 12 4)" in
        0) title_suffix="- ${company} Portal" ;;
        1) title_suffix="| ${company} ${portal_name}" ;;
        2) title_suffix="- ${company} ${portal_name}" ;;
        *) title_suffix="| ${company} Internal" ;;
    esac
    local login_heads=("Employee Sign In" "Staff Sign In" "Portal Sign In" "Account Sign In")
    local login_h2="${login_heads[$(camo_pick "${seed_num}" 13 4)]}"
    case "$(camo_pick "${seed_num}" 14 4)" in
        0) home_title="${login_h2} - ${company} Portal" ;;
        1) home_title="${company} ${portal_name} - Sign In" ;;
        2) home_title="Sign In | ${company} ${portal_name}" ;;
        *) home_title="${company} ${portal_name}" ;;
    esac
    local hero_tags=("${company_short} Internal" "Internal Use Only" \
        "${company_short} Workplace" "Staff Access")
    local hero_tag="${hero_tags[$(camo_pick "${seed_num}" 15 4)]}"
    local hero_h1 hero_p
    case "$(camo_pick "${seed_num}" 16 4)" in
        0) hero_h1="One portal for every<br>company system"
           hero_p="Approvals, email, attendance, expenses and documents &mdash; sign in once with your company account and reach everything from here, on campus or on the road." ;;
        1) hero_h1="Your workplace,<br>all in one place"
           hero_p="Company announcements, internal systems and support resources in a single sign-in. Use your employee account to continue." ;;
        2) hero_h1="Welcome to the<br>${company_short} intranet"
           hero_p="Find the tools you use every day &mdash; workspace, webmail, attendance and expenses &mdash; behind one secure sign-in." ;;
        *) hero_h1="Everything you need,<br>one sign-in away"
           hero_p="Access internal applications, read the latest notices and get help from IT, whether you are in the office or working remotely." ;;
    esac
    local login_intros=(
        "Sign in with your company account. New joiners: see the account setup guide in the Help Center before your first sign-in."
        "Use your employee ID and password to continue. Accounts are provisioned by Human Resources on your first day."
        "Authorized staff only. If this is your first sign-in, please read the account guide under Help first.")
    local login_intro="${login_intros[$(camo_pick "${seed_num}" 17 3)]}"
    local user_labels=("Employee ID / Username" "Username" "Employee ID" "Company Account")
    local user_label="${user_labels[$(camo_pick "${seed_num}" 18 4)]}"
    local login_btns=("Sign In" "Log In" "Sign in to Portal" "Continue")
    local login_btn="${login_btns[$(camo_pick "${seed_num}" 19 4)]}"
    local lock_mins=(10 15 20 30)
    local lock_min="${lock_mins[$(camo_pick "${seed_num}" 20 4)]}"
    local err_texts=(
        "Incorrect username or password. Please check and try again. Five failed attempts will lock your account for ${lock_min} minutes."
        "The account name or password you entered is incorrect. Repeated failures will lock the account for ${lock_min} minutes."
        "Sign-in failed. Please verify your employee ID and password, then try again."
        "We could not verify your credentials. Check Caps Lock and try again; contact the service desk if the problem persists.")
    local err_text="${err_texts[$(camo_pick "${seed_num}" 21 4)]}"
    local login_words=(auth signin login access sso account)
    local login_path="/${login_words[$(camo_pick "${seed_num}" 22 6)]}-${CFG_CAMO_PAGE_SEED:8:4}"
    local form_bases=(login-form signin-form auth-form portal-login)
    local form_id="${form_bases[$(camo_pick "${seed_num}" 23 4)]}-${CFG_CAMO_PAGE_SEED:8:4}"
    local user_bases=(username employee-id account user-id)
    local user_id="${user_bases[$(camo_pick "${seed_num}" 24 4)]}-${CFG_CAMO_PAGE_SEED:8:4}"
    local pw_id="password-${CFG_CAMO_PAGE_SEED:8:4}"
    local err_bases=(login-error signin-error auth-error)
    local err_id="${err_bases[$(camo_pick "${seed_num}" 25 3)]}-${CFG_CAMO_PAGE_SEED:8:4}"
    local nav_notices=(Announcements Notices "Company News")
    local nav_notice="${nav_notices[$(camo_pick "${seed_num}" 26 3)]}"
    local nav_systems=(Systems Applications "Internal Systems")
    local nav_system="${nav_systems[$(camo_pick "${seed_num}" 27 3)]}"
    local nav_helps=("Help Center" "Help Desk" Support)
    local nav_help="${nav_helps[$(camo_pick "${seed_num}" 28 3)]}"
    local pill_texts=("All systems normal" "Systems operational" "All services available")
    local pill_text="${pill_texts[$(camo_pick "${seed_num}" 29 3)]}"
    local dept_names=("Information Technology Department" "IT Department" "Digital Workplace Team")
    local dept_name="${dept_names[$(camo_pick "${seed_num}" 30 3)]}"
    local mail_locals=(it-helpdesk helpdesk it-support servicedesk)
    local mail_local="${mail_locals[$(camo_pick "${seed_num}" 31 4)]}"
    local desk_hours_list=("weekdays 9:00&ndash;18:00" "Mon&ndash;Fri 08:30&ndash;17:30" "weekdays 9:00&ndash;17:30")
    local desk_hours="${desk_hours_list[$(camo_pick "${seed_num}" 32 3)]}"
    local forgot_texts=(
        "Forgot your password? Contact the service desk to reset it, or see the"
        "Locked out or forgot your password? The service desk can reset it; details in the"
        "Need a password reset? Call the service desk, or check the")
    local forgot_text="${forgot_texts[$(camo_pick "${seed_num}" 33 3)]}"
    local radii=(6 8 10 12 14) gaps=(12 14 16 18 20) pads=(16 18 20 22 24)
    local css_radius="${radii[$(camo_pick "${seed_num}" 34 5)]}"
    local css_gap="${gaps[$(camo_pick "${seed_num}" 35 5)]}"
    local css_pad="${pads[$(camo_pick "${seed_num}" 36 5)]}"
    local font_sizes=(13.5 14 14.5 15) head_sizes=(15 16 17)
    local css_fs="${font_sizes[$(camo_pick "${seed_num}" 37 4)]}"
    local css_fsh="${head_sizes[$(camo_pick "${seed_num}" 38 3)]}"
    local max_widths=(980 1024 1080 1120)
    local css_maxw="${max_widths[$(camo_pick "${seed_num}" 39 4)]}"
    local hero_angle=$((100 + $(camo_pick "${seed_num}" 40 41)))
    local bg_angle=$((140 + $(camo_pick "${seed_num}" 41 41)))
    local fav_rxs=(8 10 12 14 16)
    local fav_rx="${fav_rxs[$(camo_pick "${seed_num}" 42 5)]}"
    local icon_prefixes=(i ic icon glyph)
    local icon_prefix="${icon_prefixes[$(camo_pick "${seed_num}" 43 4)]}"
    local section_order login_first rotate_by
    section_order="$(camo_pick "${seed_num}" 44 3)"
    login_first="$(camo_pick "${seed_num}" 45 2)"
    rotate_by="$(camo_pick "${seed_num}" 46 6)"
    mkdir -p "${root}/assets"
    printf ':root{--ink:#1c2733;--muted:#5b6b7a;--brand:%s;--brand-dark:%s;--tint:%s;--hero-from:%s;--bg-from:%s;--line:#d9e2ec;--radius:%spx;--gap:%spx;--pad:%spx;--fs:%spx;--fs-sm:12.5px;--fs-h:%spx;--maxw:%spx}\n' \
        "${brand}" "${brand_dark}" "${tint}" "${hero_from}" "${bg_from}" \
        "${css_radius}" "${css_gap}" "${css_pad}" "${css_fs}" \
        "${css_fsh}" "${css_maxw}" \
        > "${root}/assets/style.css"
    cat >> "${root}/assets/style.css" <<EOF
*{box-sizing:border-box}
body{margin:0;font-family:"Segoe UI",system-ui,-apple-system,"Helvetica Neue",Arial,sans-serif;color:var(--ink);font-size:var(--fs);min-height:100vh;background:linear-gradient(${bg_angle}deg,var(--bg-from),#eef2f6 45%,var(--bg-from))}
header{position:relative;background:rgba(255,255,255,.95);border-bottom:1px solid var(--line)}
.nav${cls}{max-width:var(--maxw);margin:0 auto;padding:10px 20px;display:flex;gap:24px;align-items:center;flex-wrap:wrap}
.logo${cls}{display:flex;align-items:center;gap:10px;font-weight:700;font-size:17px;color:var(--brand)}
.logo${cls} svg{width:32px;height:32px;flex:none}
.logo${cls} small{display:block;font-weight:500;font-size:10px;color:var(--muted);letter-spacing:1.6px;text-transform:uppercase}
.nav${cls} a{color:var(--ink);text-decoration:none;font-size:var(--fs)}
.nav${cls} a:hover{color:var(--brand)}
.nav${cls} .spacer${cls}{flex:1}
.nav${cls} .pill${cls}{font-size:var(--fs-sm);color:#0b6e4f;background:#e2f4ec;border:1px solid #b7e2cf;border-radius:999px;padding:4px 11px;display:inline-flex;gap:6px;align-items:center}
.dot${cls}{width:8px;height:8px;border-radius:50%;background:#17a673;flex:none}
.wrap${cls}{position:relative;max-width:var(--maxw);margin:24px auto;padding:0 20px}
.ic${cls}{width:40px;height:40px;border-radius:var(--radius);display:inline-flex;align-items:center;justify-content:center;color:var(--brand);background:var(--tint);flex:none}
.ic${cls} svg{width:20px;height:20px;flex:none;display:block}
.ic-sm${cls}{width:32px;height:32px}
.ic-sm${cls} svg{width:16px;height:16px}
.hero${cls}{overflow:hidden;border-radius:var(--radius);color:#fff;margin-bottom:var(--gap);background:linear-gradient(${hero_angle}deg,var(--hero-from),var(--brand))}
.hero-in${cls}{display:grid;grid-template-columns:1.2fr .8fr;gap:var(--gap);align-items:center;padding:24px 28px}
.hero${cls} h1{margin:0 0 8px;font-size:26px;line-height:1.25}
.hero${cls} p{margin:0;color:rgba(255,255,255,.85);line-height:1.6;font-size:var(--fs);max-width:500px}
.hero${cls} .tag${cls}{display:inline-block;font-size:11px;letter-spacing:2px;text-transform:uppercase;color:rgba(255,255,255,.85);border:1px solid rgba(255,255,255,.45);border-radius:999px;padding:3px 10px;margin-bottom:12px}
.hero-art${cls}{width:100%;max-width:300px;height:auto;display:block;margin:0 auto}
@media(max-width:760px){.hero-in${cls}{grid-template-columns:1fr;padding:20px}.hero${cls} h1{font-size:22px}.hero-art${cls}{max-width:220px}}
.grid${cls}{display:grid;grid-template-columns:340px 1fr;gap:var(--gap);align-items:stretch}
@media(max-width:760px){.grid${cls}{grid-template-columns:1fr}}
.card${cls}{background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:var(--pad);height:100%}
.card${cls} h2{margin:0 0 14px;font-size:var(--fs-h);display:flex;align-items:center;gap:10px}
label{display:block;font-size:13px;color:var(--muted);margin:12px 0 5px}
input{width:100%;padding:10px;border:1px solid var(--line);border-radius:6px;font-size:15px;background:#fbfdff}
input:focus{outline:2px solid color-mix(in srgb,var(--brand) 35%,transparent);border-color:var(--brand)}
button{width:100%;margin-top:16px;padding:11px;border:0;border-radius:6px;background:var(--brand);color:#fff;font-size:15px;cursor:pointer}
button:hover{background:var(--brand-dark)}
.err${cls}{display:none;margin-top:12px;padding:9px 12px;background:#fdf0f0;border:1px solid #f0c9c9;border-radius:6px;color:#9c2b2b;font-size:13px}
ul{margin:0;padding-left:18px;line-height:2}
a{color:var(--brand);text-decoration:none}a:hover{text-decoration:underline}
.meta${cls}{color:var(--muted);font-size:13px}
footer{position:relative;max-width:var(--maxw);margin:10px auto 32px;padding:0 20px;color:var(--muted);font-size:13px;line-height:1.9}
table{width:100%;border-collapse:collapse;font-size:var(--fs)}
td,th{border-bottom:1px solid var(--line);padding:9px 6px;text-align:left;vertical-align:top}
.stats${cls}{display:grid;grid-template-columns:repeat(4,1fr);gap:var(--gap);margin:var(--gap) 0}
@media(max-width:760px){.stats${cls}{grid-template-columns:repeat(2,1fr)}}
.stat${cls}{background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:16px;height:100%}
.stat${cls} .num${cls}{font-size:24px;font-weight:700;color:var(--brand-dark);line-height:1.15}
.stat${cls} .num${cls} span{font-size:14px;color:var(--muted)}
.stat${cls} .lbl${cls}{font-size:var(--fs-sm);color:var(--muted);margin-top:5px;display:flex;gap:6px;align-items:center}
.stat${cls} .lbl${cls} svg{width:16px;height:16px;color:var(--brand);flex:none;display:block}
.sysgrid${cls}{display:grid;grid-template-columns:repeat(3,1fr);gap:var(--gap)}
@media(max-width:760px){.sysgrid${cls}{grid-template-columns:repeat(2,1fr)}}
@media(max-width:430px){.sysgrid${cls}{grid-template-columns:1fr}}
.sys${cls}{display:block;border:1px solid var(--line);border-radius:var(--radius);padding:16px;background:#fff;color:var(--ink);height:100%}
.sys${cls}:hover{border-color:var(--brand);text-decoration:none}
.sys${cls} .ic${cls}{margin-bottom:10px}
.sys${cls} b{display:block;font-size:15px;margin-bottom:3px}
.sys${cls} span{font-size:var(--fs-sm);color:var(--muted);line-height:1.5;display:block}
.badge${cls}{display:inline-block;font-size:11px;font-weight:600;letter-spacing:.4px;border-radius:999px;padding:2px 9px;vertical-align:1px;margin-right:7px;background:var(--tint);color:var(--brand-dark)}
.news${cls}{list-style:none;padding:0;line-height:1.55}
.news${cls} li{padding:10px 0;border-bottom:1px solid var(--line)}
.news${cls} li:last-child{border-bottom:0}
.news${cls} .meta${cls}{display:block;margin-top:3px}
.statusbar${cls}{position:relative;max-width:var(--maxw);margin:20px auto 0;padding:0 20px}
.statusbar-in${cls}{display:flex;flex-wrap:wrap;gap:8px 24px;align-items:center;background:#fff;border:1px solid var(--line);border-radius:var(--radius);padding:12px 16px;font-size:13px;color:var(--muted)}
.statusbar${cls} b{color:var(--ink);font-weight:600}
.statusbar${cls} .item${cls}{display:inline-flex;gap:7px;align-items:center}
.pagehead${cls}{display:flex;gap:14px;align-items:center;margin-bottom:var(--gap)}
.pagehead${cls} h1{margin:0;font-size:22px}
.pagehead${cls} p{margin:4px 0 0;color:var(--muted);font-size:var(--fs)}
.helplist${cls}{list-style:none;padding:0;line-height:1.6}
.helplist${cls} li{display:flex;gap:12px;padding:12px 0;border-bottom:1px solid var(--line);align-items:flex-start}
.helplist${cls} li:last-child{border-bottom:0}
.notfound${cls}{text-align:center;padding:20px 10px}
.notfound${cls} svg{width:min(260px,75vw);height:auto}
.notfound${cls} .code${cls}{font-size:48px;font-weight:800;letter-spacing:2px;color:var(--brand-dark);line-height:1.1}
EOF
    cat > "${root}/assets/app.js" <<EOF
document.addEventListener('DOMContentLoaded', function () {
  var form = document.getElementById('${form_id}');
  if (form) {
    form.addEventListener('submit', function (ev) {
      ev.preventDefault();
      var pw = document.getElementById('${pw_id}');
      var err = document.getElementById('${err_id}');
      if (pw) pw.value = '';
      if (err) err.style.display = 'block';
    });
  }
  var months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  document.querySelectorAll('.rel-date${cls}').forEach(function (el) {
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
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="${fav_rx}" fill="${brand}"/><path d="M12 45 L32 15 L52 45 L41 45 L32 29 L23 45 Z" fill="#fff"/><circle cx="32" cy="49" r="3.4" fill="#fff"/></svg>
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
<symbol id=\"${icon_prefix}-logo\" viewBox=\"0 0 64 64\"><rect width=\"64\" height=\"64\" rx=\"${fav_rx}\" fill=\"${brand}\"/><path d=\"M12 45 L32 15 L52 45 L41 45 L32 29 L23 45 Z\" fill=\"#fff\"/><circle cx=\"32\" cy=\"49\" r=\"3.4\" fill=\"#fff\"/></symbol>
<symbol id=\"${icon_prefix}-bell\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9\"/><path d=\"M13.7 21a2 2 0 0 1-3.4 0\"/></symbol>
<symbol id=\"${icon_prefix}-grid\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"3\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/></symbol>
<symbol id=\"${icon_prefix}-mail\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><rect x=\"2\" y=\"4\" width=\"20\" height=\"16\" rx=\"2\"/><path d=\"m22 7-10 6L2 7\"/></symbol>
<symbol id=\"${icon_prefix}-clock\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 7v5l3 2\"/></symbol>
<symbol id=\"${icon_prefix}-receipt\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M4 2v20l2-1 2 1 2-1 2 1 2-1 2 1 2-1 2 1V2l-2 1-2-1-2 1-2-1-2 1-2-1-2 1z\"/><path d=\"M8 7h8M8 11h8M8 15h5\"/></symbol>
<symbol id=\"${icon_prefix}-kanban\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"3\" width=\"5\" height=\"18\" rx=\"1\"/><rect x=\"10\" y=\"3\" width=\"5\" height=\"12\" rx=\"1\"/><rect x=\"17\" y=\"3\" width=\"5\" height=\"15\" rx=\"1\" transform=\"translate(-1 0)\"/></symbol>
<symbol id=\"${icon_prefix}-folder\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z\"/></symbol>
<symbol id=\"${icon_prefix}-shield\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M12 2 4 5v6c0 5 3.4 9.4 8 11 4.6-1.6 8-6 8-11V5z\"/><path d=\"m9 12 2 2 4-4\"/></symbol>
<symbol id=\"${icon_prefix}-key\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"8\" cy=\"15\" r=\"4.5\"/><path d=\"m11.2 11.8 8.3-8.3M17 6l3 3M14 9l2.5 2.5\"/></symbol>
<symbol id=\"${icon_prefix}-user\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"8\" r=\"4\"/><path d=\"M4 21c0-4 3.6-6.5 8-6.5s8 2.5 8 6.5\"/></symbol>
<symbol id=\"${icon_prefix}-users\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"9\" cy=\"8\" r=\"3.5\"/><path d=\"M2.5 20c0-3.4 2.9-5.5 6.5-5.5s6.5 2.1 6.5 5.5\"/><path d=\"M16 5.2a3.5 3.5 0 0 1 0 5.9M18.5 14.9c1.8.8 3 2.4 3 5.1\"/></symbol>
<symbol id=\"${icon_prefix}-globe\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M3 12h18M12 3c2.7 2.6 4 5.7 4 9s-1.3 6.4-4 9c-2.7-2.6-4-5.7-4-9s1.3-6.4 4-9z\"/></symbol>
<symbol id=\"${icon_prefix}-server\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><rect x=\"3\" y=\"4\" width=\"18\" height=\"7\" rx=\"2\"/><rect x=\"3\" y=\"13\" width=\"18\" height=\"7\" rx=\"2\"/><path d=\"M7 7.5h.01M7 16.5h.01\"/></symbol>
<symbol id=\"${icon_prefix}-building\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><path d=\"M4 21V5a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v16\"/><path d=\"M16 9h3a1 1 0 0 1 1 1v11\"/><path d=\"M2 21h20M8 7h2M8 11h2M8 15h2M12 7h0M12 11h0\"/></symbol>
<symbol id=\"${icon_prefix}-help\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M9.5 9.3A2.6 2.6 0 1 1 12 12.5V14\"/><path d=\"M12 17.5h.01\"/></symbol>
<symbol id=\"${icon_prefix}-wifi\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\"><path d=\"M2.5 9a15 15 0 0 1 19 0M5.5 12.5a10.5 10.5 0 0 1 13 0M8.6 16a6 6 0 0 1 6.8 0\"/><path d=\"M12 19.5h.01\"/></symbol>
<symbol id=\"${icon_prefix}-check\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M4 12.5 9.5 18 20 6.5\"/></symbol>
</defs></svg>"
    local nav="<header><div class=\"nav${cls}\"><span class=\"logo${cls}\"><svg aria-hidden=\"true\"><use href=\"#${icon_prefix}-logo\"/></svg><span>${company}<small>${portal_name}</small></span></span>
<a href=\"/\">Home</a><a href=\"/notice.html\">${nav_notice}</a><a href=\"/systems.html\">${nav_system}</a><a href=\"/help.html\">${nav_help}</a><span class=\"spacer${cls}\"></span><span class=\"pill${cls}\"><span class=\"dot${cls}\"></span>${pill_text}</span></div></header>"
    local status_labels=("OA Workspace" "Webmail" "VPN Gateway" "Campus Wi-Fi")
    local status_items="" _si
    for _si in 0 1 2 3; do
        status_items="${status_items}<span class=\"item${cls}\">${status_labels[$(( (_si + rotate_by) % 4 ))]}: Operational</span>
"
    done
    local quick_heads=("Quick Links" "Shortcuts" "Common Systems")
    local quick_head="${quick_heads[$(camo_pick "${seed_num}" 47 3)]}"
    local foot="<div class=\"statusbar${cls}\"><div class=\"statusbar-in${cls}\">
<span class=\"item${cls}\"><span class=\"dot${cls}\"></span><b>Service status</b></span>
${status_items}
</div></div>
<footer>${company} &middot; ${dept_name} &middot; Internal system &mdash; authorized access only<br>
Service desk: ${desk_hours} &middot; ext. ${CFG_CAMO_EXT} &middot; <a href=\"mailto:${mail_local}@${mail_domain}\">${mail_local}@${mail_domain}</a><br>
&copy; <span id=\"year\">${year_now}</span> ${company}. All rights reserved.</footer>
<script src=\"/assets/app.js?v=${asset_ver}\"></script>"
    local login_card news_card stats_block quick_block grid_block index_body
    login_card="$(cat <<EOF_CARD
<section class="card${cls}">
<h2><span class="ic${cls} ic-sm${cls}"><svg><use href="#${icon_prefix}-key"/></svg></span>${login_h2}</h2>
<p class="meta${cls}">${login_intro}</p>
<form id="${form_id}" method="post" action="${login_path}" autocomplete="off">
<label for="${user_id}">${user_label}</label>
<input id="${user_id}" name="${user_id}" type="text" autocomplete="username" placeholder="e.g. jsmith">
<label for="${pw_id}">Password</label>
<input id="${pw_id}" name="${pw_id}" type="password" autocomplete="current-password" placeholder="Enter your password">
<button type="submit">${login_btn}</button>
<div class="err${cls}" id="${err_id}">${err_text}</div>
</form>
<p class="meta${cls}">${forgot_text} <a href="/help.html">${nav_help}</a>.</p>
</section>
EOF_CARD
)"
    news_card="$(cat <<EOF_CARD
<section class="card${cls}">
<h2><span class="ic${cls} ic-sm${cls}"><svg><use href="#${icon_prefix}-bell"/></svg></span>${nav_notice}</h2>
<ul class="news${cls}">
<li><span class="badge${cls}">IT</span><a href="/notice.html">Office network upgrade and maintenance window</a><span class="meta${cls}">IT Department &middot; <span class="rel-date${cls}" data-days="${news1}">${date1}</span></span></li>
<li><span class="badge${cls}">HR</span><a href="/notice.html">Updated onboarding account provisioning process</a><span class="meta${cls}">Human Resources &middot; <span class="rel-date${cls}" data-days="${news2}">${date2}</span></span></li>
<li><span class="badge${cls}">Finance</span><a href="/notice.html">Travel expense submission policy (current edition)</a><span class="meta${cls}">Finance &middot; <span class="rel-date${cls}" data-days="${news3}">${date3}</span></span></li>
<li><span class="badge${cls}">Admin</span><a href="/notice.html">Meeting room booking system user guide</a><span class="meta${cls}">Administration &middot; <span class="rel-date${cls}" data-days="${news4}">${date4}</span></span></li>
<li><span class="badge${cls}">Security</span><a href="/notice.html">Security reminder: watch out for phishing email</a><span class="meta${cls}">IT Department &middot; <span class="rel-date${cls}" data-days="${news5}">${date5}</span></span></li>
</ul>
</section>
EOF_CARD
)"
    stats_block="$(cat <<EOF_CARD
<div class="stats${cls}">
<div class="stat${cls}"><div class="num${cls}">${CFG_CAMO_UPTIME}<span>%</span></div><div class="lbl${cls}"><svg><use href="#${icon_prefix}-server"/></svg>Core systems uptime (90 days)</div></div>
<div class="stat${cls}"><div class="num${cls}">${employees_fmt}<span>+</span></div><div class="lbl${cls}"><svg><use href="#${icon_prefix}-users"/></svg>Employees on the portal</div></div>
<div class="stat${cls}"><div class="num${cls}">${CFG_CAMO_OFFICES}</div><div class="lbl${cls}"><svg><use href="#${icon_prefix}-building"/></svg>Offices connected worldwide</div></div>
<div class="stat${cls}"><div class="num${cls}">24<span>/7</span></div><div class="lbl${cls}"><svg><use href="#${icon_prefix}-shield"/></svg>Security monitoring coverage</div></div>
</div>
EOF_CARD
)"
    quick_block="$(cat <<EOF_CARD
<section class="card${cls}">
<h2><span class="ic${cls} ic-sm${cls}"><svg><use href="#${icon_prefix}-grid"/></svg></span>${quick_head}</h2>
<div class="sysgrid${cls}">
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-grid"/></svg></span><b>OA Workspace</b><span>Approvals, documents and workflows</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-mail"/></svg></span><b>Webmail</b><span>Company email in your browser</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-clock"/></svg></span><b>Attendance</b><span>Clock-in, leave and overtime</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-receipt"/></svg></span><b>Expenses</b><span>Travel and daily expense claims</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-kanban"/></svg></span><b>Project Management</b><span>Tasks, boards and milestones</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-folder"/></svg></span><b>Document Center</b><span>Policies, templates and guides</span></a>
</div>
</section>
EOF_CARD
)"
    # 元素顺序小扰动：登录/公告左右互换、统计/快捷上下互换
    if [ "${login_first}" = "1" ]; then
        grid_block="<div class=\"grid${cls}\">
${news_card}
${login_card}
</div>"
    else
        grid_block="<div class=\"grid${cls}\">
${login_card}
${news_card}
</div>"
    fi
    if [ "${section_order}" = "1" ]; then
        index_body="${grid_block}
${quick_block}
${stats_block}"
    else
        index_body="${grid_block}
${stats_block}
${quick_block}"
    fi
    cat > "${root}/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
${head}
<title>${home_title}</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap${cls}">
<section class="hero${cls}"><div class="hero-in${cls}">
<div>
<span class="tag${cls}">${hero_tag}</span>
<h1>${hero_h1}</h1>
<p>${hero_p}</p>
</div>
<svg class="hero-art${cls}" viewBox="0 0 420 260" role="img" aria-label="Global network illustration">
<circle cx="210" cy="130" r="86" fill="none" stroke="rgba(255,255,255,.55)" stroke-width="1.6"/>
<ellipse cx="210" cy="130" rx="86" ry="34" fill="none" stroke="rgba(255,255,255,.35)" stroke-width="1.3"/>
<ellipse cx="210" cy="130" rx="34" ry="86" fill="none" stroke="rgba(255,255,255,.35)" stroke-width="1.3"/>
<path d="M124 130h172" stroke="rgba(255,255,255,.3)" stroke-width="1.1"/>
<path d="M60 196 Q210 60 360 178" fill="none" stroke="rgba(255,255,255,.75)" stroke-width="2" stroke-dasharray="5 7" stroke-linecap="round"/>
<g fill="#fff"><circle cx="60" cy="196" r="4.5"/><circle cx="360" cy="178" r="4.5"/><circle cx="210" cy="44" r="4"/></g>
</svg>
</div></section>
${index_body}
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
<title>${nav_notice} ${title_suffix}</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap${cls}"><section class="card${cls}">
<div class="pagehead${cls}"><span class="ic${cls}"><svg><use href="#${icon_prefix}-bell"/></svg></span><div><h1>${nav_notice}</h1><p>Company notices from IT, HR, Finance and Administration.</p></div></div>
<table>
<tr><th>Title</th><th>Department</th><th>Date</th></tr>
<tr><td><span class="badge${cls}">IT</span>Office network upgrade and maintenance window</td><td>IT Department</td><td><span class="rel-date${cls}" data-days="${news1}" data-fmt="iso">${iso1}</span></td></tr>
<tr><td><span class="badge${cls}">HR</span>Updated onboarding account provisioning process</td><td>Human Resources</td><td><span class="rel-date${cls}" data-days="${news2}" data-fmt="iso">${iso2}</span></td></tr>
<tr><td><span class="badge${cls}">Finance</span>Travel expense submission policy (current edition)</td><td>Finance</td><td><span class="rel-date${cls}" data-days="${news3}" data-fmt="iso">${iso3}</span></td></tr>
<tr><td><span class="badge${cls}">Admin</span>Meeting room booking system user guide</td><td>Administration</td><td><span class="rel-date${cls}" data-days="${news4}" data-fmt="iso">${iso4}</span></td></tr>
<tr><td><span class="badge${cls}">Security</span>Security reminder: watch out for phishing email</td><td>IT Department</td><td><span class="rel-date${cls}" data-days="${news5}" data-fmt="iso">${iso5}</span></td></tr>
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
<title>${nav_system} ${title_suffix}</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap${cls}"><section class="card${cls}">
<div class="pagehead${cls}"><span class="ic${cls}"><svg><use href="#${icon_prefix}-grid"/></svg></span><div><h1>${nav_system}</h1><p>Every internal system, one sign-in. All entries require your company account.</p></div></div>
<div class="sysgrid${cls}">
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-grid"/></svg></span><b>OA Workspace</b><span>Approvals, documents, workflows<br>Owner: IT Department</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-mail"/></svg></span><b>Webmail</b><span>Company email<br>Owner: IT Department</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-clock"/></svg></span><b>Attendance</b><span>Clock-in, leave, overtime<br>Owner: Human Resources</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-receipt"/></svg></span><b>Expenses</b><span>Travel and daily expense claims<br>Owner: Finance</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-kanban"/></svg></span><b>Project Management</b><span>Tasks and milestones<br>Owner: Engineering Operations</span></a>
<a class="sys${cls}" href="/systems.html"><span class="ic${cls}"><svg><use href="#${icon_prefix}-folder"/></svg></span><b>Document Center</b><span>Policies and templates<br>Owner: Administration</span></a>
</div>
<p class="meta${cls}" style="margin-top:16px">All systems above require sign-in. For access requests, contact the owning department.</p>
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
<title>${nav_help} ${title_suffix}</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap${cls}"><section class="card${cls}">
<div class="pagehead${cls}"><span class="ic${cls}"><svg><use href="#${icon_prefix}-help"/></svg></span><div><h1>${nav_help}</h1><p>Account, access and network questions &mdash; start here before calling the service desk.</p></div></div>
<ul class="helplist${cls}">
<li><span class="ic${cls}"><svg><use href="#${icon_prefix}-user"/></svg></span><div><b>Account setup</b><br>New joiner accounts are provisioned by Human Resources; the initial password is sent by SMS.</div></li>
<li><span class="ic${cls}"><svg><use href="#${icon_prefix}-key"/></svg></span><div><b>Forgot your password</b><br>Bring your employee badge to the IT service desk, or call ext. ${CFG_CAMO_EXT} for identity verification and reset.</div></li>
<li><span class="ic${cls}"><svg><use href="#${icon_prefix}-shield"/></svg></span><div><b>Account lockout</b><br>Five incorrect password attempts lock the account for 15 minutes. Please do not keep retrying while locked.</div></li>
<li><span class="ic${cls}"><svg><use href="#${icon_prefix}-check"/></svg></span><div><b>Access requests</b><br>System access is granted after line-manager approval; submit the request in the OA Workspace.</div></li>
<li><span class="ic${cls}"><svg><use href="#${icon_prefix}-wifi"/></svg></span><div><b>Network issues</b><br>Restart your computer and check the cable connection first. If the problem persists, take a screenshot of the error and contact the service desk.</div></li>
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
<title>Page Not Found ${title_suffix}</title>
</head>
<body>
${sprite}
${nav}
<div class="wrap${cls}"><section class="card${cls}"><div class="notfound${cls}">
<svg viewBox="0 0 340 190" role="img" aria-label="Lost satellite illustration">
<defs><linearGradient id="ng1" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${brand}"/><stop offset="1" stop-color="${brand_dark}"/></linearGradient></defs>
<circle cx="170" cy="150" r="58" fill="none" stroke="${tint}" stroke-width="2"/>
<ellipse cx="170" cy="150" rx="58" ry="20" fill="none" stroke="${tint}" stroke-width="2"/>
<path d="M40 60 Q170 -30 300 60" fill="none" stroke="${brand}" stroke-width="2.4" stroke-dasharray="6 7" stroke-linecap="round"/>
<g transform="rotate(-18 170 52)"><rect x="152" y="38" width="36" height="28" rx="6" fill="${brand}"/><rect x="106" y="44" width="38" height="16" rx="3" fill="${tint}"/><rect x="196" y="44" width="38" height="16" rx="3" fill="${tint}"/><path d="M114 44v16M124 44v16M134 44v16M204 44v16M214 44v16M224 44v16" stroke="rgba(255,255,255,.7)" stroke-width="1.6"/><circle cx="170" cy="52" r="5" fill="#fff"/></g>
<g fill="${brand}"><circle cx="52" cy="120" r="3"/><circle cx="292" cy="112" r="3.4"/><circle cx="262" cy="34" r="2.6"/><circle cx="76" cy="30" r="2.6"/></g>
<g fill="${brand_dark}"><path d="M96 92l2.4 5.6L104 100l-5.6 2.4L96 108l-2.4-5.6L88 100l5.6-2.4z"/><path d="M248 140l2 4.6 4.6 2-4.6 2-2 4.6-2-4.6-4.6-2 4.6-2z"/></g>
</svg>
<div class="code${cls}">404</div>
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
    # 整套重写 units+logrotate：安装、变更 finish_change、
    # repair（cmd_repair -> finish_change，含 daemon-reload
    # 与服务重启）与 cloudflared 更新都走这里，存量升级后
    # repair 一次即让新沙箱项生效。沙箱指令在旧 systemd
    # （如 RestrictSUIDSGID 需 247+）上不认识时只记警告
    # 忽略该项、不阻断启动，其余项照常生效。
    local fail=0
    mkdir -p "${UNIT_DIR}" || fail=1
    cat > "${UNIT_DIR}/${UNIT_SINGBOX}" <<EOF || fail=1
[Unit]
Description=singbox-lite sing-box
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
# 沙箱: 只保留绑低端口能力（Ambient 与 BoundingSet 同限一
# 项）；地址族只放行 TCP/UDP 入出站、本地 Unix 与 NETLINK
# （接口/路由监听，WireGuard/WARP 为 userspace endpoint，
# 无 TUN、无需 NET_ADMIN/AF_PACKET）。不设 SystemCallFilter：
# Go 运行时 + 多协议入站的系统调用面随 sing-box 版本漂移，
# 白名单漏一项即服务起不来，收益不抵可用性风险。
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStart=${BIN_PATH} run -c ${CONFIG_PATH}
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200

[Install]
WantedBy=multi-user.target
EOF
    # nginx/DDNS/续期 unit 只在对应功能需要时写；不需要时
    # 删除旧文件（一档免域名不留无用 unit，升档时再生成）。
    if needs_nginx; then
    cat > "${UNIT_DIR}/${UNIT_NGINX}" <<EOF || fail=1
[Unit]
Description=singbox-lite nginx (SNI stream + camouflage site)
After=network-online.target ${UNIT_SINGBOX}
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
# 沙箱: master 仍 root（绑低端口/读私钥/setuid worker），但文件系统
# 只放行日志/缓存/pid 目录，/etc 与 /home 只读或不可见。
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ReadWritePaths=${LOG_DIR} ${CACHE_DIR} ${PREFIX}/run
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200

[Install]
WantedBy=multi-user.target
EOF
    else
        rm -f "${UNIT_DIR}/${UNIT_NGINX}" || fail=1
    fi
    if needs_cf_cert; then
    cat > "${UNIT_DIR}/${UNIT_DDNS}" <<EOF || fail=1
[Unit]
Description=singbox-lite DDNS update (Cloudflare A/AAAA records)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OPT_DIR}/install.sh ddns
# 沙箱: root 脚本只写自己的 etc/opt/日志/缓存与运行锁目录；
# ProtectHome 隐藏 /root（证书备份不在定时器路径内）。
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ReadWritePaths=${ETC_DIR} ${OPT_DIR} ${LOG_DIR} ${CACHE_DIR} ${WEB_ROOT} ${PREFIX}/run
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
EOF
    cat > "${UNIT_DIR}/${UNIT_DDNS_TIMER}" <<EOF || fail=1
[Unit]
Description=singbox-lite DDNS timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
RandomizedDelaySec=30s

[Install]
WantedBy=timers.target
EOF
    cat > "${UNIT_DIR}/${UNIT_RENEW}" <<EOF || fail=1
[Unit]
Description=singbox-lite certificate renewal (acme.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OPT_DIR}/install.sh renew-cert
# 沙箱: root 脚本只写自己的 etc/opt/日志/缓存与运行锁目录；
# ProtectHome 隐藏 /root（证书备份不在定时器路径内）。
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ReadWritePaths=${ETC_DIR} ${OPT_DIR} ${LOG_DIR} ${CACHE_DIR} ${WEB_ROOT} ${PREFIX}/run
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
EOF
    cat > "${UNIT_DIR}/${UNIT_RENEW_TIMER}" <<EOF || fail=1
[Unit]
Description=singbox-lite certificate renewal timer

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    else
        rm -f "${UNIT_DIR}/${UNIT_DDNS}" "${UNIT_DIR}/${UNIT_DDNS_TIMER}" \
            "${UNIT_DIR}/${UNIT_RENEW}" "${UNIT_DIR}/${UNIT_RENEW_TIMER}" \
            || fail=1
    fi
    if feature_enabled tunnel; then
        cat > "${UNIT_DIR}/${UNIT_CLOUDFLARED}" <<EOF || fail=1
[Unit]
Description=singbox-lite cloudflared (Cloudflare Tunnel)
After=network-online.target ${UNIT_SINGBOX}
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
# 沙箱: 纯外连（连 Cloudflare + 回源本机 WS），不绑低端口，
# 能力集清空；地址族只放行 TCP/UDP 外连与本地 Unix（存量
# 已实机验证，无需 NETLINK）。不设 SystemCallFilter，理由
# 同 sing-box unit（Go 运行时调用面随版本漂移）。
CapabilityBoundingSet=
ExecStart=${CLOUDFLARED_BIN} tunnel --no-autoupdate run --token-file ${TUNNEL_TOKEN_PATH}
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200

[Install]
WantedBy=multi-user.target
EOF
    else
        rm -f "${UNIT_DIR}/${UNIT_CLOUDFLARED}" || fail=1
    fi
    mkdir -p "$(dirname "${LOGROTATE_PATH}")" || fail=1
    cat > "${LOGROTATE_PATH}" <<EOF || fail=1
${LOG_DIR}/*.log {
    weekly
    rotate 4
    maxsize 20M
    compress
    missingok
    notifempty
    copytruncate
    su root www-data
    create 640 root www-data
}
EOF
    [ "${fail}" -eq 0 ]
}

# ---------- 节点输出 ----------

normalize_node_name_prefix() {
    # 去首尾空格与连字符/下划线，避免生成 TEST--Reality 双连字符；
    # 国旗 emoji 后统一一个空格（🇺🇸 US-XTOM，存量无空格前缀
    # 显示时也自动补）；内部其它非法字符原样保留，由调用方校验
    # 报错。空输入（清空）返回空。
    local LC_ALL=C
    local prefix="$1"
    prefix="$(printf '%s' "${prefix}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    local pre=$'\360\237\207' lo=$'\246' hi=$'\277'
    local re="^(${pre}[${lo}-${hi}]${pre}[${lo}-${hi}])[[:space:]]*(.*)$"
    if [[ "${prefix}" =~ ${re} ]] && [ -n "${BASH_REMATCH[2]}" ]; then
        prefix="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    fi
    while :; do
        case "${prefix}" in
            [-_]*) prefix="${prefix#?}" ;;
            *[-_]) prefix="${prefix%?}" ;;
            *) break ;;
        esac
    done
    printf '%s' "${prefix}"
}

country_flag() {
    # $1 两字母国家代码 -> 国旗 emoji（区域指示符 U+1F1E6 起）。
    # 直接拼 UTF-8 字节（F0 9F 87 A6+n），不依赖 locale：
    # POSIX/C locale 下 bash printf 的 \\U 转义不生效。
    local cc="$1" c1 c2 o1 o2 b1 b2 oct1 oct2
    printf '%s' "${cc}" | grep -Eq '^[A-Z]{2}$' || return 0
    c1="${cc:0:1}"; c2="${cc:1:1}"
    printf -v o1 '%d' "'${c1}"; printf -v o2 '%d' "'${c2}"
    b1=$((0xA6 + o1 - 65)); b2=$((0xA6 + o2 - 65))
    printf -v oct1 '\\%03o' "${b1}"; printf -v oct2 '\\%03o' "${b2}"
    printf "\360\237\207${oct1}\360\237\207${oct2}"
}

valid_node_name_prefix() {
    # 合法前缀：空（清空）/ 字母数字连字符下划线 / 国旗 emoji
    # （两区域指示符）+ 空格 + 同上 ASCII 部分，如 🇺🇸 US-XTOM
    # （存量无空格写法也接受，规范化时补空格）。
    # 纯国旗无 ASCII 部分不合法。按字节匹配（LC_ALL=C），
    # 区域指示符 UTF-8 为 F0 9F 87 A6-BF 两组。
    local LC_ALL=C
    local prefix="$1" rest="$1"
    [ -n "${prefix}" ] || return 0
    local pre=$'\360\237\207' lo=$'\246' hi=$'\277'
    local re="^${pre}[${lo}-${hi}]${pre}[${lo}-${hi}](.*)$"
    if [[ "${prefix}" =~ ${re} ]]; then
        rest="${BASH_REMATCH[1]# }"
    fi
    case "${rest}" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    # 长度上限：ASCII 部分至多 32 位（与出站名同口径），
    # 超长前缀会把节点名撑到客户端显示/导入异常。
    [ "${#rest}" -le 32 ]
}

node_name_prefix_pure_separators() {
    # $1 原始输入：非空、非 none，但规范化后为空（纯连字符/
    # 下划线/空格如 ---）返回 0。这类输入三处（非交互预校验/
    # load_input/改前缀命令）统一拒绝并提示，不静默当清空
    # （清空请明确用 none）。
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        ''|none) return 1 ;;
    esac
    [ -z "$(normalize_node_name_prefix "$1")" ]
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
    # 自动生成节点名前缀「国旗 国家代码-公司名首词」（如
    # 🇸🇬 SG-ZENIX），多台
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
        json="$(with_progress_tty "查询 IP 归属" \
            curl -fsS --connect-timeout 3 --max-time 6 \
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
            json="$(with_progress_tty "查询 IP 归属" \
                curl -fsS --connect-timeout 3 --max-time 6 \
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
        prefix="$(country_flag "${country}") ${country}-${tag}"
    elif printf '%s' "${country}" | grep -Eq '^[A-Z]{2}$'; then
        prefix="$(country_flag "${country}") ${country}"
    elif [ -n "${tag}" ]; then
        # 查不到国家不加国旗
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
        printf '自定义节点名前缀（如 HK-01，0 返回）: ' >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        answer="$(normalize_node_name_prefix "${answer}")"
        if [ -z "${answer}" ]; then
            printf '未输入，请重输（无前缀请返回选 3）。\n\n' >&2
        elif ! valid_node_name_prefix "${answer}"; then
            printf '节点名前缀不合法: %s（字母/数字/连字符/下划线，可带国旗 emoji 前缀），请重输。\n\n' \
                "${answer}" >&2
        else
            printf '%s' "${answer}"; return 0
        fi
    done
}

prompt_node_name_prefix_install() {
    # 安装时节点名前缀选项式询问：1 自动生成（显示探测结果）/
    # 2 自定义 / 3 无前缀，回车默认 1。结果写入 CFG_NODE_NAME_PREFIX。
    local suggested choice=""
    suggested="$(auto_node_name_prefix)"
    while :; do
        menu_choose '节点名前缀:' '1' '返回' '选择（回车=1）: ' \
            "1) 自动生成（${suggested:-无}）" \
            '2) 自定义' '3) 无前缀' '0) 返回' || return 1
        choice="${MENU_CHOICE}"
        case "${choice}" in
            ''|1) CFG_NODE_NAME_PREFIX="${suggested}"; break ;;
            2) CFG_NODE_NAME_PREFIX="$(prompt_custom_node_name_prefix)" || return 1; break ;;
            3) CFG_NODE_NAME_PREFIX=""; break ;;
            0) return 1 ;;
            *) invalid_input '请选 1/2/3/0。' ;;
        esac
    done
    CFG_NODE_NAME_PREFIX_SET=1
}

menu_set_node_name_prefix() {
    # 修改菜单改节点名前缀选项式：1 自动生成 / 2 自定义 / 3 无前缀 /
    # 0 返回。选号后走 cmd_set_node_name_prefix（确认与落盘同命令行）。
    local choice="" custom=""
    while :; do
        menu_choose "改节点名前缀（当前 ${CFG_NODE_NAME_PREFIX:-无}）:" \
            '0' '返回' '选择: ' \
            '1) 自动生成（国家-公司名首词）' \
            '2) 自定义' '3) 无前缀' '0) 返回' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) menu_run cmd_set_node_name_prefix auto; return 0 ;;
            2) custom="$(prompt_custom_node_name_prefix)" || continue
               menu_run cmd_set_node_name_prefix "${custom}"; return 0 ;;
            3) menu_run cmd_set_node_name_prefix none; return 0 ;;
            0|'') return 0 ;;
            *) invalid_input '请选 1/2/3/0。' ;;
        esac
    done
}

node_name() {
    # $1 协议显示名, $2 出站名, $3 后缀（v4/v6/空）。
    # direct 是默认出站、节点名不显示；中转出站名保留，
    # 一眼区分落地。例: 前缀-Reality-v4 / 前缀-AnyTLS-relay-vps2-v4。
    local prefix="" outbound=""
    local normalized
    normalized="$(normalize_node_name_prefix "${CFG_NODE_NAME_PREFIX}")"
    [ -n "${normalized}" ] && prefix="${normalized}-"
    [ "$2" != "direct" ] && outbound="-$2"
    if [ -n "$3" ]; then
        printf '%s%s%s-%s' "${prefix}" "$1" "${outbound}" "$3"
    else
        printf '%s%s%s' "${prefix}" "$1" "${outbound}"
    fi
}

print_client_info() {
    # $1: links（默认，只链接）| yaml（只 Clash YAML）|
    #     outbound（只中转 JSON）| all（全部，存 nodes.txt 用）
    feature_enabled hy2 && ensure_hy2_obfs
    local mode
    mode="$(printf '%s' "${1:-links}" | tr 'A-Z' 'a-z')"
    case "${mode}" in
        links|yaml|outbound|all) ;;
        *) die "未知显示模式: ${mode}（可选 links/yaml/outbound/all）。" ;;
    esac
    # 磁盘出站状态异常（非法名/损坏/缺文件）先明示，
    # 节点列表可能不完整，不静默丢弃装作没有该节点。
    validate_disk_outbounds \
        || warn "出站文件状态异常（见上方错误），下方节点列表可能不完整；生成配置会被拒绝，请先修复。"
    # 链接按 IPv4 / IPv6 / CDN / Tunnel 分桶收集，显示时
    # 分组分开（见下方拼接）；YAML 顺序不变。
    local links="" links_v4="" links_v6="" links_cdn="" links_tunnel=""
    local yaml="" group_names="" yaml_omitted_hybrid=0
    local name proto addr suffix display
    # 直连协议：地址用本机 v4/v6，SNI/Host 仍为域名。
    for proto in "${DIRECT_PROTOCOL_LIST[@]}"; do
        feature_enabled "${proto}" || continue
        case "${proto}" in
            reality)
                if reality_inner_anytls; then
                    display="AnyTLS-Reality"
                else
                    display="Reality"
                fi ;;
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
                # 链接 fragment 百分号编码（国旗 emoji 等非 ASCII
                # 客户端解码还原；纯 ASCII 名不变）；YAML 名称双引号
                # 转义（emoji 开头 plain scalar 兼容性不一）。
                local nname_link nname_yaml link_url="" skip_yaml=0
                nname_link="$(url_encode "${nname}")"
                nname_yaml="\"$(yaml_dq_escape "${nname}")\"" 
                case "${proto}" in
                    reality)
                        if reality_inner_anytls; then
                            # 杂交链接：anytls:// 带 Reality 参数。
                            # Clash/mihomo 不支持此组合，YAML 省略
                            # 该节点并在输出标注（见下方）。
                            local rpw
                            rpw="$(cred_field "${name}" reality_anytls_password)"
                            link_url="anytls://$(url_encode "${rpw}")@${link_addr}:${CFG_PORT}/?security=reality&sni=$(url_encode "${CFG_REALITY_TARGET}")&fp=chrome&pbk=$(url_encode "${CFG_REALITY_PUBLIC_KEY}")&sid=$(url_encode "${CFG_REALITY_SHORT_ID}")#${nname_link}"
                            skip_yaml=1
                            yaml_omitted_hybrid=1
                        else
                        local uuid
                        uuid="$(cred_field "${name}" uuid)"
                        link_url="vless://$(url_encode "${uuid}")@${link_addr}:${CFG_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(url_encode "${CFG_REALITY_TARGET}")&fp=chrome&pbk=$(url_encode "${CFG_REALITY_PUBLIC_KEY}")&sid=$(url_encode "${CFG_REALITY_SHORT_ID}")&type=tcp&headerType=none#${nname_link}"
                        yaml="${yaml}
  - name: ${nname_yaml}
    type: vless
    server: $(yaml_scalar "${yaml_addr}")
    port: ${CFG_PORT}
    uuid: $(yaml_scalar "${uuid}")
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: $(yaml_scalar "${CFG_REALITY_TARGET}")
    client-fingerprint: chrome
    reality-opts:
      public-key: $(yaml_scalar "${CFG_REALITY_PUBLIC_KEY}")
      short-id: \"$(yaml_dq_escape "${CFG_REALITY_SHORT_ID}")\""
                        fi
                        ;;
                    anytls)
                        local pw
                        pw="$(cred_field "${name}" anytls_password)"
                        link_url="anytls://$(url_encode "${pw}")@${link_addr}:${CFG_ANYTLS_PORT}/?sni=$(url_encode "${CFG_CAMO_DOMAIN}")&fp=chrome#${nname_link}"
                        yaml="${yaml}
  - name: ${nname_yaml}
    type: anytls
    server: $(yaml_scalar "${yaml_addr}")
    port: ${CFG_ANYTLS_PORT}
    password: \"$(yaml_dq_escape "${pw}")\"
    sni: $(yaml_scalar "${CFG_CAMO_DOMAIN}")
    client-fingerprint: chrome
    udp: true"
                        ;;
                    hy2)
                        local hpw
                        hpw="$(cred_field "${name}" hy2_password)"
                        if [ "${CFG_HY2_OBFS}" = "1" ] && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
                            ensure_hy2_obfs
                            if [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ]; then
                                link_url="hysteria2://$(url_encode "${hpw}")@${link_addr}:${CFG_PORT}/?sni=$(url_encode "${CFG_CAMO_DOMAIN}")&obfs=gecko&obfs-password=$(url_encode "${CFG_HY2_OBFS_PASSWORD}")&minPacketSize=${CFG_HY2_GECKO_MIN}&maxPacketSize=${CFG_HY2_GECKO_MAX}#${nname_link}"
                            else
                                link_url="hysteria2://$(url_encode "${hpw}")@${link_addr}:${CFG_PORT}/?sni=$(url_encode "${CFG_CAMO_DOMAIN}")&obfs=salamander&obfs-password=$(url_encode "${CFG_HY2_OBFS_PASSWORD}")#${nname_link}"
                            fi
                        else
                            link_url="hysteria2://$(url_encode "${hpw}")@${link_addr}:${CFG_PORT}/?sni=$(url_encode "${CFG_CAMO_DOMAIN}")#${nname_link}"
                        fi
                        yaml="${yaml}
  - name: ${nname_yaml}
    type: hysteria2
    server: $(yaml_scalar "${yaml_addr}")
    port: ${CFG_PORT}
    password: \"$(yaml_dq_escape "${hpw}")\"
    sni: $(yaml_scalar "${CFG_CAMO_DOMAIN}")"
                        if [ "${CFG_HY2_OBFS}" = "1" ] && [ -n "${CFG_HY2_OBFS_PASSWORD}" ]; then
                            ensure_hy2_obfs
                            if [ "${CFG_HY2_OBFS_TYPE}" = "gecko" ]; then
                                yaml="${yaml}
    obfs: gecko
    obfs-password: \"$(yaml_dq_escape "${CFG_HY2_OBFS_PASSWORD}")\"
    obfs-min-packet-size: ${CFG_HY2_GECKO_MIN}
    obfs-max-packet-size: ${CFG_HY2_GECKO_MAX}"
                            else
                                yaml="${yaml}
    obfs: salamander
    obfs-password: \"$(yaml_dq_escape "${CFG_HY2_OBFS_PASSWORD}")\""
                            fi
                        fi
                        ;;
                    ss2022)
                        local ss_user ss_userinfo
                        ss_user="$(cred_field "${name}" ss_user_psk)"
                        ss_userinfo="$(printf '%s' \
                            "2022-blake3-aes-128-gcm:${CFG_SS_SERVER_PSK}:${ss_user}" \
                            | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
                        link_url="ss://${ss_userinfo}@${link_addr}:${CFG_SS_PORT}#${nname_link}"
                        yaml="${yaml}
  - name: ${nname_yaml}
    type: ss
    server: $(yaml_scalar "${yaml_addr}")
    port: ${CFG_SS_PORT}
    cipher: 2022-blake3-aes-128-gcm
    password: \"$(yaml_dq_escape "${CFG_SS_SERVER_PSK}:${ss_user}")\"
    udp: true"
                        ;;
                esac
                # 直连链接按地址族入桶，显示时 v4/v6 分组分开。
                if [ "${suffix}" = "v6" ]; then
                    links_v6="${links_v6}

${link_url}"
                else
                    links_v4="${links_v4}

${link_url}"
                fi
                if [ "${skip_yaml}" -ne 1 ]; then
                    group_names="${group_names}
      - ${nname_yaml}"
                fi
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
            local nname_link nname_yaml
            nname_link="$(url_encode "${nname}")"
            nname_yaml="\"$(yaml_dq_escape "${nname}")\""
            links_cdn="${links_cdn}

vless://$(url_encode "${cdn_uuid}")@$(preferred_link_addr):${CFG_CDN_PREFERRED_PORT:-443}?encryption=none&security=tls&sni=$(url_encode "${CFG_CDN_DOMAIN}")&fp=chrome&type=ws&host=$(url_encode "${CFG_CDN_DOMAIN}")&path=${enc_path}#${nname_link}"
            yaml="${yaml}
  - name: ${nname_yaml}
    type: vless
    server: $(yaml_scalar "${CFG_CDN_PREFERRED_DOMAIN}")
    port: ${CFG_CDN_PREFERRED_PORT:-443}
    uuid: $(yaml_scalar "${cdn_uuid}")
    network: ws
    tls: true
    udp: true
    servername: $(yaml_scalar "${CFG_CDN_DOMAIN}")
    client-fingerprint: chrome
    ws-opts:
      path: \"$(yaml_dq_escape "${CFG_CDN_PATH}")\"
      headers:
        Host: $(yaml_scalar "${CFG_CDN_DOMAIN}")"
            group_names="${group_names}
      - ${nname_yaml}"
        done
    fi

    # Tunnel：同 CDN 优选域名:443，SNI/Host 为 Tunnel 域名，
    # 经 cloudflared 隧道回本机（不暴露源站回源端口）。
    if feature_enabled tunnel; then
        for name in $(bound_outbounds_for tunnel); do
            local tunnel_uuid enc_tpath nname
            tunnel_uuid="$(cred_field "${name}" tunnel_uuid)"
            enc_tpath="$(url_encode "${CFG_TUNNEL_PATH}")"
            nname="$(node_name Tunnel "${name}" "")"
            local nname_link nname_yaml
            nname_link="$(url_encode "${nname}")"
            nname_yaml="\"$(yaml_dq_escape "${nname}")\""
            links_tunnel="${links_tunnel}

vless://$(url_encode "${tunnel_uuid}")@$(preferred_link_addr):${CFG_CDN_PREFERRED_PORT:-443}?encryption=none&security=tls&sni=$(url_encode "${CFG_TUNNEL_DOMAIN}")&fp=chrome&type=ws&host=$(url_encode "${CFG_TUNNEL_DOMAIN}")&path=${enc_tpath}#${nname_link}"
            yaml="${yaml}
  - name: ${nname_yaml}
    type: vless
    server: $(yaml_scalar "${CFG_CDN_PREFERRED_DOMAIN}")
    port: ${CFG_CDN_PREFERRED_PORT:-443}
    uuid: $(yaml_scalar "${tunnel_uuid}")
    network: ws
    tls: true
    udp: true
    servername: $(yaml_scalar "${CFG_TUNNEL_DOMAIN}")
    client-fingerprint: chrome
    ws-opts:
      path: \"$(yaml_dq_escape "${CFG_TUNNEL_PATH}")\"
      headers:
        Host: $(yaml_scalar "${CFG_TUNNEL_DOMAIN}")"
            group_names="${group_names}
      - ${nname_yaml}"
        done
    fi

    # 节点链接分组拼接：IPv4 / IPv6 / CDN / Tunnel 分开显示，
    # 组内每条空一行，空组不显示标题（只有 v4 时只出 IPv4
    # 组，只有 CDN/Tunnel 时不出 v4/v6 标题）。
    [ -n "${links_v4}" ] && links="${links}

IPv4 节点:${links_v4}"
    [ -n "${links_v6}" ] && links="${links}

IPv6 节点:${links_v6}"
    [ -n "${links_cdn}" ] && links="${links}

CDN 节点:${links_cdn}"
    [ -n "${links_tunnel}" ] && links="${links}

Tunnel 节点:${links_tunnel}"

    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        cat <<EOF
==================== 节点池 ====================

功能: ${CFG_FEATURES}

出站绑定:
EOF
        for name in $(all_outbound_names); do
            printf '\n  %s -> %s\n' "${name}" "$(bindings_display "${name}")"
        done
        printf '\n只列实际绑定的组合；选哪个节点，流量就从哪个出站出去。\n'
        printf '\n服务器地址为本机 IP（节点链接按 v4/v6 分组显示），SNI/Host 为域名。\n'
        feature_enabled camo && printf '\n伪装站: https://%s/\n' "${CFG_CAMO_DOMAIN}"
        feature_enabled reality && printf '\nReality SNI: %s（内层 %s；域名能不能用请导入节点实测）\n' "${CFG_REALITY_TARGET}" "$(reality_inner_display)"
        reality_inner_anytls && printf '\n提醒: Reality 内层 AnyTLS %s。\n' "${REALITY_ANYTLS_CLIENT_NOTE}"
        if feature_enabled cdn; then
            printf '\nCDN 节点: %s（优选地址，SNI/Host 为 %s；回源端口 %s）\n' \
                "$(preferred_display)" "${CFG_CDN_DOMAIN}" "${CFG_CDN_ORIGIN_PORT}"
        fi
        if feature_enabled tunnel; then
            printf '\nTunnel 节点: %s（优选地址，SNI/Host 为 %s；经 Cloudflare Tunnel 回本机）\n' \
                "$(preferred_display)" "${CFG_TUNNEL_DOMAIN}"
        fi
    fi
    if [ "${mode}" = "links" ] || [ "${mode}" = "all" ]; then
        # 链接按 IPv4/IPv6/CDN/Tunnel 分组、组内每条空一行
        # 便于逐条分辨/复制（show links 与安装/修改完成输出
        # 同走此处）；YAML 不受影响。
        printf '\n--- 节点链接 ---%s\n\n' "${links}"
        if [ -z "${links}" ]; then
            printf '（节点池为空：没有任何出站绑定入站协议。用 singbox set-binding <出站名> <协议列表|all> 绑定后，这里会出现对应节点。）\n\n'
        fi
    fi
    if [ "${mode}" = "yaml" ] || [ "${mode}" = "all" ]; then
        if [ -z "${yaml}" ] && [ "${yaml_omitted_hybrid}" -eq 1 ]; then
            printf -- '--- Clash Verge (Mihomo) YAML 片段 ---\n\nproxies: []\n\n（Reality 内层 AnyTLS 节点未写入 YAML：Clash/mihomo 不支持 AnyTLS+Reality，该节点请用节点链接导入支持的客户端。）\n\n'
        elif [ -z "${yaml}" ]; then
            printf -- '--- Clash Verge (Mihomo) YAML 片段 ---\n\nproxies: []\n\n（节点池为空：先用 singbox set-binding 绑定出站与入站协议。）\n\n'
        else
            cat <<EOF
--- Clash Verge (Mihomo) YAML 片段 ---

proxies:${yaml}
proxy-groups:
  - name: Singbox-Lite
    type: select
    proxies:${group_names}

EOF
            if [ "${yaml_omitted_hybrid}" -eq 1 ]; then
                printf '（Reality 内层 AnyTLS 节点未写入 YAML：Clash/mihomo 不支持 AnyTLS+Reality，该节点请用节点链接导入支持的客户端。）\n\n'
            fi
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
    # 中转 outbound JSON：本机启用 SS2022 即可显示（中转机
    # 同样全功能安装，任选协议作中转；其它协议用节点链接导入）。
    local relay_only=0
    feature_enabled ss2022 && relay_only=1
    if [ "${mode}" = "outbound" ] && [ "${relay_only}" -ne 1 ]; then
        printf '本机未启用 SS2022，不显示中转 outbound JSON（其它协议用节点链接导入入口机）。\n\n'
    fi
    if { [ "${mode}" = "outbound" ] || [ "${mode}" = "all" ]; } \
        && [ "${relay_only}" -eq 1 ]; then
        printf -- '--- 中转 outbound JSON（复制到入口机，add-outbound 时可选绑定节点，不绑则仅存储）---\n\n'
        for name in $(bound_outbounds_for ss2022); do
            local variant addr suffix
            local variants=""
            [ -n "${CFG_PUBLIC_IPV4}" ] && variants="${variants} v4:${CFG_PUBLIC_IPV4}"
            [ -n "${CFG_PUBLIC_IPV6}" ] && variants="${variants} v6:${CFG_PUBLIC_IPV6}"
            [ -n "${variants}" ] || variants=" v4:YOUR_SERVER_IP"
            for variant in ${variants}; do
                suffix="${variant%%:*}"; addr="${variant#*:}"
                printf '# 出站 %s（%s 地址）\n\n' "${name}" "${suffix}"
                cat <<EOF
{
  "type": "shadowsocks",
  "server": "$(json_escape "${addr}")",
  "server_port": ${CFG_SS_PORT},
  "method": "2022-blake3-aes-128-gcm",
  "password": "$(json_escape "${CFG_SS_SERVER_PSK}:$(cred_field "${name}" ss_user_psk)")"
}
EOF
                printf '\n'
            done
        done
    fi
    if [ "${mode}" = "links" ]; then
        printf 'Clash YAML 用 singbox show yaml。\n\n'
    fi
    printf '====================================================\n\n'
}

save_client_info() {
    mkdir -p "${ETC_DIR}" || return 1
    print_client_info all > "${NODES_PATH}.tmp" \
        || { rm -f "${NODES_PATH}.tmp"; return 1; }
    chmod 600 "${NODES_PATH}.tmp" \
        || { rm -f "${NODES_PATH}.tmp"; return 1; }
    mv "${NODES_PATH}.tmp" "${NODES_PATH}" \
        || { rm -f "${NODES_PATH}.tmp"; return 1; }
}

# ---------- 服务重启统一入口 ----------
# 快速连续修改会触发 systemd start-limit（Start request repeated too
# quickly），旧写法 restart 后立即 is-active 判定会误报失败。统一入口：
# 重启前 reset-failed 清限流计数，重启后轮询等待 active（默认约 10 秒），
# unit 另设 StartLimitIntervalSec=0 从源头关限流。

wait_service_active() {
    # $1 服务名；轮询等待 active，超时返回 1
    local svc="$1" tries="${SINGBOX_LITE_RESTART_TRIES:-20}" i=0
    case "${tries}" in ''|*[!0-9]*) tries=20 ;; esac
    tries="$(normalize_number "${tries}")"
    while [ "${i}" -lt "${tries}" ]; do
        systemctl is-active --quiet "${svc}" 2>/dev/null && return 0
        i=$((i + 1))
        [ "${i}" -lt "${tries}" ] && sleep 0.5
    done
    systemctl is-active --quiet "${svc}" 2>/dev/null
}

_restart_service_inner() {
    local svc="$1"
    systemctl reset-failed "${svc}" >/dev/null 2>&1 || true
    systemctl restart "${svc}" || return 1
    wait_service_active "${svc}"
}
restart_service() {
    # $1 服务名；reset-failed + restart + 等待 active
    with_progress_tty "重启服务 $1" _restart_service_inner "$1"
}

reload_or_restart_service() {
    # $1 服务名；优先 reload，失败（未运行/限流）则走 restart 入口
    local svc="$1"
    systemctl reset-failed "${svc}" >/dev/null 2>&1 || true
    if with_progress_tty "重载服务 ${svc}" \
            systemctl reload "${svc}" >/dev/null 2>&1 \
        && wait_service_active "${svc}"; then
        return 0
    fi
    restart_service "${svc}"
}

unit_state() {
    # $1 is-active|is-enabled, $2 unit, $3 兜底值。systemctl 在
    # inactive/disabled 时仍把状态打到 stdout 后以非零退出，
    # "$(systemctl ... || printf 兜底)" 会拼出两行（状态+兜底），
    # 显示成裸「未知」行、unit-state 快照也多出假行。先捕获
    # stdout、忽略退出码，空输出才用兜底。
    local out
    out="$(systemctl "$1" "$2" 2>/dev/null || true)"
    printf '%s' "${out:-$3}"
}

service_state() {
    unit_state is-active "$1" '未知'
}

status_summary_lines() {
    printf 'singbox-lite 脚本 %s / sing-box %s\n' \
        "${SCRIPT_VERSION}" "${CFG_VERSION:-未知}"
    if needs_nginx; then
        local nginx_ver
        nginx_ver="$(nginx_current_version)"
        [ -n "${nginx_ver}" ] && printf 'nginx 版本: %s\n' "${nginx_ver}"
    fi
    printf '已装协议: %s\n' "$(protocols_display)"
    printf '模式: %s\n' "$(install_mode_display)"
    if ! needs_cf; then
        printf '免域名模式: 节点链接用本机 IP，IP 变化后需重新导入；添加 CDN/Tunnel/AnyTLS/Hy2 时再补域名（修改菜单增删协议时会询问）\n'
    fi
    local name
    for name in $(all_outbound_names); do
        printf '出站 %s 绑定: %s\n' "${name}" "$(bindings_display "${name}")"
    done
    printf '节点名前缀: %s\n' "${CFG_NODE_NAME_PREFIX:-（无）}"
    warp_status_text
    if main_port_in_use; then
        printf '主端口: %s  本机 IPv4: %s  IPv6: %s\n' \
            "${CFG_PORT}" "${CFG_PUBLIC_IPV4:-无}" "${CFG_PUBLIC_IPV6:-无}"
    else
        # 纯 SS2022 等不用主端口的形态不显示主端口（会误导放行/连接）。
        printf '本机 IPv4: %s  IPv6: %s\n' \
            "${CFG_PUBLIC_IPV4:-无}" "${CFG_PUBLIC_IPV6:-无}"
    fi
    feature_enabled reality && printf 'Reality 内层: %s（SNI %s）\n' "$(reality_inner_display)" "${CFG_REALITY_TARGET}"
    feature_enabled anytls && printf 'AnyTLS 端口: %s（TLS SNI 为伪装域名）\n' "${CFG_ANYTLS_PORT}"
    feature_enabled hy2 && printf 'Hysteria2: %s/UDP（混淆 %s）\n' "${CFG_PORT}" "$(hy2_obfs_display)"
    feature_enabled ss2022 && printf 'SS2022 端口: %s/TCP+UDP\n' "${CFG_SS_PORT}"
    # 未启用功能的域名不显示（删除即清，旧版本残留也不误导）。
    if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ]; then
        printf '伪装域名: %s\n' "${CFG_CAMO_DOMAIN}"
    fi
    if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
        printf 'CDN 域名: %s（回源端口 %s，优选 %s）\n' \
            "${CFG_CDN_DOMAIN}" "${CFG_CDN_ORIGIN_PORT}" "$(preferred_display)"
    fi
    if feature_enabled tunnel && [ -n "${CFG_TUNNEL_DOMAIN}" ]; then
        printf 'Tunnel: %s（名称 %s，优选 %s，cloudflared %s）\n' \
            "${CFG_TUNNEL_DOMAIN}" "${CFG_TUNNEL_NAME:-未定}" \
            "$(preferred_display)" \
            "$(cloudflared_current_version || printf '未安装')"
    fi
    local svc
    local svc_list="${UNIT_SINGBOX}"
    needs_nginx && svc_list="${svc_list} ${UNIT_NGINX}"
    feature_enabled tunnel && svc_list="${svc_list} ${UNIT_CLOUDFLARED}"
    needs_cf_cert && svc_list="${svc_list} ${UNIT_DDNS_TIMER} ${UNIT_RENEW_TIMER}"
    for svc in ${svc_list}; do
        printf '%s: %s\n' "${svc}" "$(service_state "${svc}")"
    done
    # 只显示当前证书组的证书：分主域名合并回同主域名后残留的
    # 旧 camo-cert.pem（或删除功能后残留的旧证书）不在当前组
    # 里，显示出来会误以为仍在用/仍续期。
    local cert cert_seen=" " _cert_group _cert_domains _cert_key
    while IFS='|' read -r _cert_group _cert_domains cert _cert_key; do
        [ -n "${cert}" ] || continue
        case "${cert_seen}" in *" ${cert} "*) continue ;; esac
        cert_seen="${cert_seen}${cert} "
        if [ -f "${cert}" ]; then
            printf '证书 %s 到期: %s\n' "$(basename "${cert}")" \
                "$(openssl x509 -in "${cert}" -noout -enddate 2>/dev/null | cut -d= -f2)"
        fi
    done <<EOF_CERTS
$(cert_groups)
EOF_CERTS
    if needs_cf_cert; then
        [ -f "${DDNS_STATUS_PATH}" ] \
            && printf 'DDNS 上次结果: %s\n' "$(cat "${DDNS_STATUS_PATH}")"
        [ -f "${RENEW_STATUS_PATH}" ] \
            && printf '证书续期上次结果: %s\n' "$(cat "${RENEW_STATUS_PATH}")"
    fi
    printf '日志: journalctl -u singbox-lite%s%s\n' \
        "$(needs_nginx && printf ' -u singbox-lite-nginx')" \
        "$(feature_enabled tunnel && printf ' -u singbox-lite-cloudflared')"
    # IP 变化提示（探测失败不吵）。detect_public_ipv* 在 CFG 已有
    # 值时直接回显存量值，直接调用永远测不出变化（死代码）；
    # 必须在子 shell 里清掉存量值再真探测。手动指定的 IP 不比
    # （节点地址以手动值为准，公网探测不同不算变化）。
    local now4="" now6="" want4=1 want6=1 _ips=""
    [ "${CFG_PUBLIC_IPV4_SOURCE}" = "manual" ] && want4=0
    [ "${CFG_PUBLIC_IPV6_SOURCE}" = "manual" ] && want6=0
    if [ "${want4}" -eq 1 ] || [ "${want6}" -eq 1 ]; then
        _ips="$(with_progress_tty "探测公网 IP" \
            detect_public_ips_fresh "${want4}" "${want6}" 2>/dev/null || true)"
        now4="${_ips%%$'\t'*}"
        now6="${_ips#*$'\t'}"
        [ "${now6}" = "${_ips}" ] && now6=""
    fi
    if { [ -n "${now4}" ] && [ "${now4}" != "${CFG_PUBLIC_IPV4}" ]; } \
        || { [ -n "${now6}" ] && [ "${now6}" != "${CFG_PUBLIC_IPV6}" ]; }; then
        if needs_cf_cert; then
            warn "公网 IP 已变化（现 IPv4=${now4:-${CFG_PUBLIC_IPV4:-无}} IPv6=${now6:-${CFG_PUBLIC_IPV6:-无}}），DDNS 会更新 DNS，节点链接地址需重新导入（查看现有节点）。"
        else
            warn "公网 IP 已变化（现 IPv4=${now4:-${CFG_PUBLIC_IPV4:-无}} IPv6=${now6:-${CFG_PUBLIC_IPV6:-无}}），节点链接地址需重新导入（查看现有节点）。"
        fi
    fi
}

status_summary() {
    # 状态汇总行间空一行便于阅读（内容不变），末尾也空一行，
    # 与后续节点池/菜单标题统一间隔。
    status_summary_lines | awk 'NR > 1 { print "" } { print }'
    printf '\n'
}

# ---------- 变更事务（备份/回滚） ----------

KNOWN_UNITS="${UNIT_SINGBOX} ${UNIT_NGINX} ${UNIT_CLOUDFLARED} ${UNIT_DDNS} ${UNIT_DDNS_TIMER} ${UNIT_RENEW} ${UNIT_RENEW_TIMER}"

snapshot_system_nginx() {
    SYSTEM_NGINX_WAS_ACTIVE="$(unit_state is-active nginx.service inactive)"
    SYSTEM_NGINX_WAS_ENABLED="$(unit_state is-enabled nginx.service not-found)"
}

restore_system_nginx() {
    # 只恢复「原本启用/运行、被本次操作停掉」的系统 nginx；
    # apt 包本身不卸载（见 README 回滚边界）。恢复失败累计
    # 返回 1，调用方据此报回滚不完整，不无条件宣称已恢复。
    local fail=0
    if [ "${SYSTEM_NGINX_WAS_ENABLED}" = "enabled" ]; then
        systemctl enable nginx.service >/dev/null 2>&1 \
            || { warn "系统 nginx 原本开机自启，未能恢复 enable，请手动 systemctl enable nginx。"; fail=1; }
    fi
    if [ "${SYSTEM_NGINX_WAS_ACTIVE}" = "active" ] \
        && ! systemctl is-active --quiet nginx.service 2>/dev/null; then
        systemctl start nginx.service >/dev/null 2>&1 \
            || { warn "系统 nginx 原本在运行，未能自动恢复启动，请手动 systemctl start nginx。"; fail=1; }
    fi
    [ "${fail}" -eq 0 ]
}

# absent/present 对称快照：每个受管路径要么存 present 副本，
# 要么存 absent 标记；回滚只删本次新建（absent）、恢复预存
# 原文件（present），不误删预存同名文件、不留新建残缺。
snapshot_path() {
    # $1 快照目录 $2 条目名 $3 路径。失败必须返回 1：
    # 快照不完整还继续变更，回滚时会把缺失条目当 absent
    # 删掉预存文件，或恢复出残缺状态。
    case "$3" in ''|/) return 1 ;; esac
    if [ -L "$3" ] || [ -e "$3" ]; then
        cp -a "$3" "$1/$2" || return 1
    else
        : > "$1/$2-absent" || return 1
    fi
}

restore_path() {
    # $1 快照目录 $2 条目名 $3 路径。逐个检查返回值：
    # 调用方在 || 上下文检查本函数时 errexit 在函数内被
    # 抑制，rm/mkdir/cp 失败若不显式 return 1 会一路
    # 执行到末尾 return 0，回滚累计机制形同虚设。
    case "$3" in ''|/) return 1 ;; esac
    if [ -L "$1/$2" ] || [ -e "$1/$2" ]; then
        rm -rf "$3" || return 1
        mkdir -p "$(dirname "$3")" || return 1
        cp -a "$1/$2" "$3" || return 1
    elif [ -e "$1/$2-absent" ]; then
        rm -rf "$3" || return 1
        [ ! -e "$3" ] || return 1
    else
        # 快照既无副本也无 absent 标记：快照异常/不完整，
        # 不能当成功放过（目标可能仍是变更后的状态）。
        return 1
    fi
    return 0
}

snapshot_existence() {
    # 只记存在性（log/cache 内容不回滚：日志追加/缓存残留无害，
    # 但原本不存在的目录回滚时要整删，不留残缺目录）。
    case "$3" in ''|/) return 1 ;; esac
    if [ -e "$3" ] || [ -L "$3" ]; then
        : > "$1/$2-present" || return 1
    else
        : > "$1/$2-absent" || return 1
    fi
}

restore_existence() {
    case "$3" in ''|/) return 1 ;; esac
    if [ -e "$1/$2-absent" ]; then
        rm -rf "$3" || return 1
        [ ! -e "$3" ] || return 1
    elif [ ! -e "$1/$2-present" ]; then
        # 快照无标记：异常，不当成功（同 restore_path）。
        return 1
    fi
    return 0
}

snapshot_managed_tree() {
    # $1 快照目录。变更事务与安装回滚共用的受管文件集：
    # etc/web/acme 内容、units、logrotate、sing-box 二进制、
    # opt 内脚本、快捷命令、目录标记、log/cache 存在性。
    local fail=0 u
    mkdir -p "$1/units" || fail=1
    snapshot_path "$1" etc "${ETC_DIR}" || fail=1
    snapshot_path "$1" web "${WEB_ROOT}" || fail=1
    snapshot_path "$1" acme "${ACME_HOME}" || fail=1
    snapshot_path "$1" logrotate "${LOGROTATE_PATH}" || fail=1
    snapshot_path "$1" sing-box-bin "${BIN_PATH}" || fail=1
    snapshot_path "$1" cloudflared-bin "${CLOUDFLARED_BIN}" || fail=1
    snapshot_path "$1" opt-install.sh "${OPT_DIR}/install.sh" || fail=1
    snapshot_path "$1" shortcut "${SHORTCUT_PATH}" || fail=1
    snapshot_path "$1" opt-marker "${OPT_DIR}/${MANAGED_MARKER}" || fail=1
    snapshot_path "$1" bin-marker "${OPT_DIR}/bin/${MANAGED_MARKER}" || fail=1
    snapshot_existence "$1" log "${LOG_DIR}" || fail=1
    snapshot_existence "$1" cache "${CACHE_DIR}" || fail=1
    for u in ${KNOWN_UNITS}; do
        snapshot_path "$1/units" "${u}" "${UNIT_DIR}/${u}" || fail=1
    done
    [ "${fail}" -eq 0 ]
}

restore_managed_tree() {
    # $1 快照目录：与 snapshot_managed_tree 对称恢复。逐项
    # 累计失败并返回 1，调用方据此报回滚不完整；单项失败
    # 不中断其余恢复（能恢复多少恢复多少）。
    local fail=0 u
    restore_path "$1" etc "${ETC_DIR}" || { warn "回滚恢复 ${ETC_DIR} 失败，请手动检查。"; fail=1; }
    restore_path "$1" web "${WEB_ROOT}" || { warn "回滚恢复 ${WEB_ROOT} 失败，请手动检查。"; fail=1; }
    restore_path "$1" acme "${ACME_HOME}" || { warn "回滚恢复 ${ACME_HOME} 失败，请手动检查。"; fail=1; }
    for u in ${KNOWN_UNITS}; do
        restore_path "$1/units" "${u}" "${UNIT_DIR}/${u}" \
            || { warn "回滚恢复 unit ${u} 失败，请手动检查。"; fail=1; }
    done
    restore_path "$1" logrotate "${LOGROTATE_PATH}" || { warn "回滚恢复 logrotate 配置失败，请手动检查。"; fail=1; }
    restore_path "$1" sing-box-bin "${BIN_PATH}" || { warn "回滚恢复 sing-box 二进制失败，请手动检查。"; fail=1; }
    restore_path "$1" cloudflared-bin "${CLOUDFLARED_BIN}" || { warn "回滚恢复 cloudflared 二进制失败，请手动检查。"; fail=1; }
    restore_path "$1" opt-install.sh "${OPT_DIR}/install.sh" || { warn "回滚恢复 ${OPT_DIR}/install.sh 失败，请手动检查。"; fail=1; }
    restore_path "$1" shortcut "${SHORTCUT_PATH}" || { warn "回滚恢复快捷命令 ${SHORTCUT_PATH} 失败，请手动检查。"; fail=1; }
    restore_path "$1" opt-marker "${OPT_DIR}/${MANAGED_MARKER}" || fail=1
    restore_path "$1" bin-marker "${OPT_DIR}/bin/${MANAGED_MARKER}" || fail=1
    restore_existence "$1" log "${LOG_DIR}" || { warn "回滚清理 ${LOG_DIR} 失败，请手动检查。"; fail=1; }
    restore_existence "$1" cache "${CACHE_DIR}" || { warn "回滚清理 ${CACHE_DIR} 失败，请手动检查。"; fail=1; }
    # opt/bin 目录本身：空了才删（预存外来文件在时 rmdir 失败保留）
    rmdir "${OPT_DIR}/bin" 2>/dev/null || true
    rmdir "${OPT_DIR}" 2>/dev/null || true
    [ "${fail}" -eq 0 ]
}

begin_change() {
    # 事务快照：受管文件集（absent/present 对称）+ units
    # enable/active 状态 + 防火墙记录 + 系统 nginx 状态；
    # CF 补偿日志在此开启。
    make_tmp
    CHANGE_BACKUP="${TMP_DIR}/change-backup"
    rm -rf "${CHANGE_BACKUP}" || die "清理旧事务快照失败，已停止（未做任何变更）。"
    mkdir -p "${CHANGE_BACKUP}" || die "创建事务快照目录失败，已停止（未做任何变更）。"
    if ! snapshot_managed_tree "${CHANGE_BACKUP}"; then
        # 快照不完整就继续变更，回滚会恢复出残缺状态；
        # 清掉备份标记防 trap 拿残缺快照回滚，直接停止。
        CHANGE_BACKUP=""
        die "事务快照失败（磁盘空间/权限？），已停止，未做任何变更。"
    fi
    local u
    for u in ${KNOWN_UNITS}; do
        printf '%s %s %s\n' "${u}" \
            "$(unit_state is-enabled "${u}" not-found)" \
            "$(unit_state is-active "${u}" inactive)" \
            >> "${CHANGE_BACKUP}/unit-state"
    done
    CHANGE_OLD_FIREWALL_RULES="${CFG_FIREWALL_RULES}"
    snapshot_system_nginx
    CF_JOURNAL_FILE="${CHANGE_BACKUP}/cf-journal.jsonl"
    if ! { : > "${CF_JOURNAL_FILE}" && chmod 600 "${CF_JOURNAL_FILE}"; }; then
        CHANGE_BACKUP=""; CF_JOURNAL_FILE=""
        die "创建 Cloudflare 补偿日志失败，已停止，未做任何变更。"
    fi
    return 0
}

preserve_rollback_snapshot() {
    # $1 快照目录或单个备份文件。回滚不完整时把备份复制到
    # 持久路径：原备份在 TMP_DIR，退出清理即删，手动恢复
    # 无据可依。备份可能含凭据，目录 700。复制也失败时置
    # KEEP_TMP，退出不删临时目录，快照留在原地。
    [ -n "$1" ] && { [ -d "$1" ] || [ -f "$1" ]; } || return 1
    local dest="${PREFIX}/root/singbox-lite-rollback-backup-$(date +%Y%m%d%H%M%S)"
    [ -e "${dest}" ] && dest="${dest}-$$"
    if mkdir -p "$(dirname "${dest}")" \
        && { if [ -d "$1" ]; then cp -a "$1" "${dest}";
             else mkdir -p "${dest}" && cp -a "$1" "${dest}/"; fi; } \
        && chmod 700 "${dest}"; then
        warn "回滚快照已保留到 ${dest}（可能含凭据，手动恢复后请删除）。"
        return 0
    fi
    KEEP_TMP=1
    warn "回滚快照持久保存失败，快照留在 ${1}，退出时不清理临时目录（可能含凭据，手动恢复后请删除）。"
    return 1
}

rollback_change() {
    [ -n "${CHANGE_BACKUP}" ] && [ -d "${CHANGE_BACKUP}" ] || return 0
    warn "变更失败，正在回滚旧配置..."
    # 逐项累计失败：任一步没恢复到位最终明示回滚不完整
    # 并返回 1，不无条件宣称已回滚（同 cloudflared 更新
    # 回滚口径）。单项失败不中断其余恢复。
    local fail=0
    # 1) Cloudflare 侧补偿（DNS/规则/SSL 恢复原值）
    cf_journal_rollback || fail=1
    # 2) 防火墙：删本次新增、补回本次删除的脚本规则
    local backend entry rule
    backend="$(firewall_backend)"
    if [ -n "${backend}" ]; then
        local IFS=','
        for entry in ${CFG_FIREWALL_RULES}; do
            [ "${entry%%:*}" = "${backend}" ] || continue
            case ",${CHANGE_OLD_FIREWALL_RULES}," in
                *",${entry},"*) ;;
                *) firewall_remove_one "${backend}" "${entry#*:}" \
                    || { warn "回滚删除防火墙规则失败: ${entry}，请手动检查。"; fail=1; } ;;
            esac
        done
        for entry in ${CHANGE_OLD_FIREWALL_RULES}; do
            [ "${entry%%:*}" = "${backend}" ] || continue
            case ",${CFG_FIREWALL_RULES}," in
                *",${entry},"*) ;;
                *) firewall_add_one "${backend}" "${entry#*:}" \
                    || { warn "回滚恢复防火墙规则失败: ${entry}，请手动检查。"; fail=1; } ;;
            esac
        done
        unset IFS
    fi
    CFG_FIREWALL_RULES="${CHANGE_OLD_FIREWALL_RULES}"
    # 3) 本机文件恢复（absent 只删新建、present 恢复预存）
    restore_managed_tree "${CHANGE_BACKUP}" || fail=1
    # 4) units enable/active 状态恢复
    systemctl daemon-reload >/dev/null 2>&1 \
        || { warn "回滚时 systemctl daemon-reload 失败：磁盘上是旧 unit、systemd 内存里可能仍是新 unit，请手动 systemctl daemon-reload 后确认。"; fail=1; }
    if [ -f "${CHANGE_BACKUP}/unit-state" ]; then
        local unit enabled active
        while read -r unit enabled active; do
            [ -n "${unit}" ] || continue
            if [ "${enabled}" = "enabled" ]; then
                systemctl enable "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚恢复 ${unit} 开机自启失败，请手动确认。"; fail=1; }
            else
                systemctl disable "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚取消 ${unit} 开机自启失败，请手动确认。"; fail=1; }
            fi
            if [ "${active}" = "active" ]; then
                restart_service "${unit}" >/dev/null 2>&1 \
                    || systemctl start "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚恢复 ${unit} 运行状态失败，请手动 systemctl restart ${unit}。"; fail=1; }
            else
                systemctl stop "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚停止 ${unit} 失败，请手动确认服务状态。"; fail=1; }
            fi
        done < "${CHANGE_BACKUP}/unit-state"
    else
        restart_service ${UNIT_SINGBOX} >/dev/null 2>&1 \
            || { warn "回滚重启 ${UNIT_SINGBOX} 失败，请手动确认。"; fail=1; }
        reload_or_restart_service ${UNIT_NGINX} >/dev/null 2>&1 \
            || { warn "回滚重启 ${UNIT_NGINX} 失败，请手动确认。"; fail=1; }
    fi
    restore_system_nginx || fail=1
    # 本次变更新建的系统用户（如 repair 补建）回滚时删除，
    # 不残留；预先存在的用户 CREATED_USER=0 不动。
    if [ "${CREATED_USER}" -eq 1 ]; then
        if id "${SERVICE_USER}" >/dev/null 2>&1; then
            userdel "${SERVICE_USER}" >/dev/null 2>&1 \
                || { warn "回滚删除本次新建服务用户 ${SERVICE_USER} 失败，请手动删除。"; fail=1; }
        fi
        # 只在本次确实新建过用户时清状态标记；普通变更回滚
        # 不能把状态文件读入的 CFG_USER_CREATED 内存值清零
        # （后续落盘会误记用户非脚本创建、卸载漏删）。
        CFG_USER_CREATED=0
    fi
    CREATED_USER=0
    CF_JOURNAL_FILE=""
    if [ "${fail}" -ne 0 ]; then
        preserve_rollback_snapshot "${CHANGE_BACKUP}" || true
        CHANGE_BACKUP=""
        warn "变更回滚不完整（见上方逐项警告），请手动确认旧配置、unit 与服务状态。"
        return 1
    fi
    CHANGE_BACKUP=""
    return 0
}

finish_change() {
    # 重生成配置、校验、重启、防火墙差量、落盘状态与节点信息；
    # 全部成功后才清事务备份，任一步失败回滚并 die。
    migrate_legacy_node_domain
    local ok=1 port_err=""
    prune_stale_bindings || { warn "清理已删除协议残留绑定失败（凭据文件写入失败）。"; ok=0; }
    port_err="$(port_model_error)" || { warn "${port_err}"; ok=0; }
    mkdir -p "${UNIT_DIR}" "${PREFIX}/run" || ok=0
    ensure_dir_perms || ok=0
    # 伪装站/units 先就位，再原子发布配置：config.json 与
    # nginx.conf 都走 mktemp -> check -> mv（publish_*），
    # 校验通过才替换最终路径，失败旧配置原样保留待回滚，
    # 不再原地截断覆写后校验。
    if [ "${ok}" -eq 1 ] && needs_nginx && feature_enabled camo; then
        # 只装 CDN 不生成/服务伪装站（与 nginx 配置一致）。
        write_camo_site "${WEB_ROOT}" || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        write_units || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        publish_singbox_config || ok=0
    fi
    if [ "${ok}" -eq 1 ] && needs_nginx; then
        publish_nginx_config || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        # systemd 操作失败不能吞：daemon-reload/enable/disable/
        # timer 启停任一失败都累计 ok=0 走回滚，不假报成功
        # （旧 unit 继续跑、DDNS/续期 timer 没启用都属此类）。
        systemctl daemon-reload >/dev/null 2>&1 \
            || { warn "systemctl daemon-reload 失败，systemd 未加载新 unit。"; ok=0; }
        if [ "${ok}" -eq 1 ] && ! needs_nginx \
            && [ "$(unit_state is-active ${UNIT_NGINX} inactive)" = "active" ]; then
            # 删 CDN/伪装站后 Reality 回直听主端口：先停旧
            # nginx 释放主端口，否则 sing-box 重启绑不上。
            systemctl stop ${UNIT_NGINX} >/dev/null 2>&1 \
                || { warn "停用旧 ${UNIT_NGINX} 失败，主端口可能仍被占用。"; ok=0; }
        fi
        [ "${ok}" -eq 1 ] && { restart_service ${UNIT_SINGBOX} || ok=0; }
    fi
    if [ "${ok}" -eq 1 ]; then
        if needs_nginx; then
            systemctl enable ${UNIT_NGINX} >/dev/null 2>&1 \
                || { warn "systemctl enable ${UNIT_NGINX} 失败，开机自启未设置。"; ok=0; }
            [ "${ok}" -eq 1 ] && { reload_or_restart_service ${UNIT_NGINX} || ok=0; }
        elif [ -f "${UNIT_DIR}/${UNIT_NGINX}" ] \
            || [ "$(unit_state is-active ${UNIT_NGINX} inactive)" = "active" ] \
            || [ "$(unit_state is-enabled ${UNIT_NGINX} not-found)" = "enabled" ]; then
            systemctl disable --now ${UNIT_NGINX} >/dev/null 2>&1 \
                || { warn "systemctl disable --now ${UNIT_NGINX} 失败，旧 nginx 服务可能仍在运行。"; ok=0; }
        fi
        if feature_enabled tunnel; then
            systemctl enable ${UNIT_CLOUDFLARED} >/dev/null 2>&1 \
                || { warn "systemctl enable ${UNIT_CLOUDFLARED} 失败，开机自启未设置。"; ok=0; }
            [ "${ok}" -eq 1 ] && { restart_service ${UNIT_CLOUDFLARED} || ok=0; }
        elif [ -f "${UNIT_DIR}/${UNIT_CLOUDFLARED}" ] \
            || [ "$(unit_state is-active ${UNIT_CLOUDFLARED} inactive)" = "active" ]; then
            # unit 文件已随 write_units 删除且服务未运行则无可停；
            # 文件在或服务还活着时 disable 失败必须报（隧道还通着）。
            systemctl disable --now ${UNIT_CLOUDFLARED} >/dev/null 2>&1 \
                || { warn "systemctl disable --now ${UNIT_CLOUDFLARED} 失败，旧 cloudflared 可能仍在运行。"; ok=0; }
        fi
        if needs_cf_cert; then
            systemctl enable --now ${UNIT_DDNS_TIMER} \
                ${UNIT_RENEW_TIMER} >/dev/null 2>&1 \
                || { warn "启用 DDNS/证书续期 timer 失败，定时任务可能不运行。"; ok=0; }
        elif [ -f "${UNIT_DIR}/${UNIT_DDNS_TIMER}" ] \
            || [ -f "${UNIT_DIR}/${UNIT_RENEW_TIMER}" ] \
            || [ "$(unit_state is-active ${UNIT_DDNS_TIMER} inactive)" = "active" ] \
            || [ "$(unit_state is-active ${UNIT_RENEW_TIMER} inactive)" = "active" ]; then
            systemctl disable --now ${UNIT_DDNS_TIMER} \
                ${UNIT_RENEW_TIMER} >/dev/null 2>&1 \
                || { warn "停用 DDNS/证书续期 timer 失败，旧定时任务可能仍在运行。"; ok=0; }
        fi
    fi
    if [ "${ok}" -eq 1 ]; then
        # 防火墙差量（改端口/启停协议自动增删脚本规则）
        sync_firewall_rules 0
        write_env_file || ok=0
    fi
    if [ "${ok}" -eq 1 ]; then
        save_client_info || ok=0
    fi
    if [ "${ok}" -ne 1 ]; then
        if rollback_change; then
            die "变更失败，已回滚旧配置。服务状态: singbox-lite=$(service_state ${UNIT_SINGBOX}) singbox-lite-nginx=$(service_state ${UNIT_NGINX}) singbox-lite-cloudflared=$(service_state ${UNIT_CLOUDFLARED})。用 journalctl -u singbox-lite -u singbox-lite-nginx -u singbox-lite-cloudflared 查看原因。"
        fi
        die "变更失败，回滚不完整（见上方逐项警告，请手动确认）。服务状态: singbox-lite=$(service_state ${UNIT_SINGBOX}) singbox-lite-nginx=$(service_state ${UNIT_NGINX}) singbox-lite-cloudflared=$(service_state ${UNIT_CLOUDFLARED})。用 journalctl -u singbox-lite -u singbox-lite-nginx -u singbox-lite-cloudflared 查看原因。"
    fi
    if [ "${1:-}" = "keep_backup" ]; then
        # 调用方还要做可能失败的收尾（如改域名删旧数据）：
        # 保留事务备份与 CF 日志，失败仍可整体回滚。
        return 0
    fi
    CF_JOURNAL_FILE=""
    CHANGE_BACKUP=""
    offer_test_nodes
}

snapshot_install_preexisting() {
    # 安装确认后、任何副作用前快照预存受管文件（absent/present
    # 对称）：回滚只删本次新建、恢复预存同名文件（如预存的
    # logrotate/伪装站 index.html/etc 下文件），不误删预存。
    make_tmp
    INSTALL_BACKUP="${TMP_DIR}/install-backup"
    rm -rf "${INSTALL_BACKUP}" || die "清理旧安装快照失败，已停止（未做任何变更）。"
    mkdir -p "${INSTALL_BACKUP}" || die "创建安装快照目录失败，已停止（未做任何变更）。"
    if ! snapshot_managed_tree "${INSTALL_BACKUP}"; then
        INSTALL_BACKUP=""
        die "安装快照失败（磁盘空间/权限？），已停止，未做任何变更。"
    fi
    # 预存受管 unit 的 enabled/active 一并快照：回滚统一
    # disable --now 后，残留 unit 的原状态靠它还原（同变更
    # 回滚的 unit-state）。
    local u
    for u in ${KNOWN_UNITS}; do
        printf '%s %s %s\n' "${u}" \
            "$(unit_state is-enabled "${u}" not-found)" \
            "$(unit_state is-active "${u}" inactive)" \
            >> "${INSTALL_BACKUP}/unit-state"
    done
}

rollback_install() {
    warn "安装失败，正在清理本次安装写入的本机文件..."
    local fail=0
    # Cloudflare 侧补偿：本次新建/改动的 DNS、规则、SSL 恢复原值
    cf_journal_rollback || fail=1
    systemctl disable --now ${UNIT_SINGBOX} ${UNIT_NGINX} \
        ${UNIT_CLOUDFLARED} \
        ${UNIT_DDNS_TIMER} ${UNIT_RENEW_TIMER} >/dev/null 2>&1 \
        || { warn "回滚停用服务失败，请手动确认服务状态。"; fail=1; }
    remove_firewall_rules || fail=1
    # 证书不随回滚删除：备份到 /root 供重装复用，免重签撞限流。
    # 须在恢复 etc 快照前做（现证书可能正是本次新签的）。
    if [ -f "${CERT_PATH}" ] || [ -f "${CAMO_CERT_PATH}" ]; then
        # 逐对校验后备份：坏证书不覆盖已有好备份
        if [ -f "${CERT_PATH}" ]; then
            backup_cert_pair "${CERT_PATH}" "${KEY_PATH}" cert.pem key.pem \
                || { warn "证书备份失败，重装时可能需要重新签发。"; fail=1; }
        fi
        if [ -f "${CAMO_CERT_PATH}" ]; then
            backup_cert_pair "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" \
                camo-cert.pem camo-key.pem \
                || { warn "伪装站证书备份失败，重装时可能需要重新签发。"; fail=1; }
        fi
    fi
    if [ -n "${INSTALL_BACKUP}" ] && [ -d "${INSTALL_BACKUP}" ]; then
        # 对称恢复：absent 只删本次新建，present 恢复预存原文件。
        # 不在此清 INSTALL_BACKUP：恢复或后续收尾任一步失败，
        # 收尾要靠它把快照保留到持久路径，先清则 preserve
        # 判断恒假、快照随临时目录清理丢失。
        restore_managed_tree "${INSTALL_BACKUP}" || fail=1
    else
        # 无快照兜底（不应发生）：按标记删受管目录，失败不中断收尾
        rm -f "${UNIT_DIR}/${UNIT_SINGBOX}" "${UNIT_DIR}/${UNIT_NGINX}" \
            "${UNIT_DIR}/${UNIT_CLOUDFLARED}" \
            "${UNIT_DIR}/${UNIT_DDNS}" "${UNIT_DIR}/${UNIT_DDNS_TIMER}" \
            "${UNIT_DIR}/${UNIT_RENEW}" "${UNIT_DIR}/${UNIT_RENEW_TIMER}" \
            "${LOGROTATE_PATH}" "${SHORTCUT_PATH}" \
            || { warn "回滚删除 unit/快捷命令失败，请手动检查。"; fail=1; }
        remove_install_dirs || fail=1
    fi
    systemctl daemon-reload >/dev/null 2>&1 \
        || { warn "回滚时 systemctl daemon-reload 失败，请手动 systemctl daemon-reload 后确认。"; fail=1; }
    # 还原预存受管 unit 的 enabled/active（文件已恢复的才
    # 还原；本次新建、回滚已删文件的跳过）。
    if [ -n "${INSTALL_BACKUP}" ] && [ -f "${INSTALL_BACKUP}/unit-state" ]; then
        local unit enabled active
        while read -r unit enabled active; do
            [ -n "${unit}" ] || continue
            [ -f "${UNIT_DIR}/${unit}" ] || continue
            if [ "${enabled}" = "enabled" ]; then
                systemctl enable "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚恢复 ${unit} 开机自启失败，请手动确认。"; fail=1; }
            fi
            if [ "${active}" = "active" ]; then
                systemctl start "${unit}" >/dev/null 2>&1 \
                    || { warn "回滚恢复 ${unit} 运行状态失败，请手动 systemctl start ${unit}。"; fail=1; }
            fi
        done < "${INSTALL_BACKUP}/unit-state"
    fi
    if [ "${CREATED_USER}" -eq 1 ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        userdel "${SERVICE_USER}" >/dev/null 2>&1 \
            || { warn "回滚删除本次新建服务用户 ${SERVICE_USER} 失败，请手动删除。"; fail=1; }
    fi
    restore_system_nginx || fail=1
    if [ "${fail}" -ne 0 ]; then
        if [ -n "${INSTALL_BACKUP}" ] && [ -d "${INSTALL_BACKUP}" ]; then
            preserve_rollback_snapshot "${INSTALL_BACKUP}" || true
        fi
        INSTALL_BACKUP=""
        warn "安装回滚不完整（见上方逐项警告），请手动确认残留文件、服务与 Cloudflare 侧状态。"
        return 1
    fi
    INSTALL_BACKUP=""
    warn "本机已清理（预存同名文件已恢复原样）。Cloudflare DNS/Origin Rule/SSL 已按补偿日志恢复原值（失败项见上方警告，需手动确认）；已签证书计入 LE 限流无法撤销，证书文件已备份保留；apt 安装的软件包不卸载（见 README 回滚边界）。"
}

install_traps() {
    # EXIT 与信号分开注册：信号 handler 必须知道是 INT 还是 TERM，
    # 才能回滚后以 130/143 退出，而不是回滚完继续执行。
    trap on_exit_trap EXIT
    trap 'on_exit_trap INT' INT
    trap 'on_exit_trap TERM' TERM
}

rollback_update_singbox() {
    # cmd_update_singbox 失败/中断收尾（显式调用与 trap 共用
    # 一份逻辑，幂等）：临时新配置/旧配置备份在 ETC_DIR 下
    # 含凭据，任何退出路径都不能残留；已开始换二进制/配置
    # （SWAP_ARMED）后失败，须恢复旧二进制+旧配置并重启
    # 服务，不能留下新旧混搭或服务停摆。先清全局再动手，
    # 防 trap 重入二次回滚。显式回滚失败不解除武装，die
    # 退出时 trap 以 final 再试一次；final 再失败则把旧
    # 二进制备份保留到持久路径，不随 TMP_DIR 清理丢失。
    local armed="${UPDATE_SINGBOX_SWAP_ARMED}"
    local new_cfg="${UPDATE_SINGBOX_NEW_CFG}"
    local old_cfg_bak="${UPDATE_SINGBOX_OLD_CFG_BAK}"
    local old_bin="${UPDATE_SINGBOX_OLD_BIN}"
    UPDATE_SINGBOX_SWAP_ARMED=0
    UPDATE_SINGBOX_NEW_CFG=""
    UPDATE_SINGBOX_OLD_CFG_BAK=""
    UPDATE_SINGBOX_OLD_BIN=""
    local fail=0
    if [ "${armed}" -eq 1 ]; then
        warn "sing-box 更新中断/失败，正在恢复旧二进制与旧配置..."
        # 武装后旧二进制备份必然已生成：缺失（外部清理 TMP/
        # 文件系统异常）是恢复失败，不能跳过假报已恢复旧版。
        # 旧配置备份为空合法（未重写配置），已设路径但文件
        # 缺失同样判失败。
        if [ -n "${old_bin}" ] && [ -f "${old_bin}" ]; then
            install_file_atomic "${old_bin}" "${BIN_PATH}" 0755 \
                || { warn "恢复旧 sing-box 二进制失败，请手动处理 ${BIN_PATH}。"; fail=1; }
        else
            warn "旧 sing-box 二进制备份缺失（${old_bin:-未记录}），无法恢复旧二进制，请手动处理 ${BIN_PATH}。"
            fail=1
        fi
        if [ -n "${old_cfg_bak}" ]; then
            if [ -f "${old_cfg_bak}" ]; then
                # 先对备份 chmod/chown 再 mv（mv 保留权限属主）：
                # 任一步失败备份都还在，显式回滚重新武装后 trap
                # 重试能整段重做；mv 后再修则备份已消费、重试
                # 整段跳过，属主修复不闭合。
                local cfg_perm_fail=0
                chmod 600 "${old_cfg_bak}" \
                    || { warn "恢复旧配置权限失败。"; cfg_perm_fail=1; }
                chown "${SERVICE_USER}:${SERVICE_USER}" "${old_cfg_bak}" \
                    || { warn "恢复旧配置属主失败，服务用户可能读不到配置。"; cfg_perm_fail=1; }
                if [ "${cfg_perm_fail}" -ne 0 ]; then
                    fail=1
                elif mv "${old_cfg_bak}" "${CONFIG_PATH}"; then
                    # 备份已消费：显式回滚失败重新武装时不能
                    # 再登记已不存在的路径，trap 重试会误判缺失
                    old_cfg_bak=""
                else
                    warn "恢复旧配置失败，请手动处理 ${CONFIG_PATH}。"
                    fail=1
                fi
            else
                warn "旧配置备份缺失（${old_cfg_bak}），无法恢复旧配置，请手动处理 ${CONFIG_PATH}。"
                fail=1
            fi
        fi
        if [ -n "${new_cfg}" ]; then
            rm -f "${new_cfg}" && new_cfg="" || fail=1
        fi
        restart_service ${UNIT_SINGBOX} \
            || { warn "旧版 sing-box 服务重启失败，请手动 systemctl restart singbox-lite 并查看 journalctl -u singbox-lite。"; fail=1; }
    else
        [ -n "${new_cfg}" ] && { rm -f "${new_cfg}" || fail=1; }
        [ -n "${old_cfg_bak}" ] && { rm -f "${old_cfg_bak}" || fail=1; }
    fi
    if [ "${fail}" -ne 0 ]; then
        if [ "${armed}" -eq 1 ] && [ "${1:-}" != "final" ]; then
            UPDATE_SINGBOX_SWAP_ARMED=1
            UPDATE_SINGBOX_NEW_CFG="${new_cfg}"
            UPDATE_SINGBOX_OLD_CFG_BAK="${old_cfg_bak}"
            UPDATE_SINGBOX_OLD_BIN="${old_bin}"
        else
            # 旧二进制备份在 TMP_DIR，退出清理即删：回滚不
            # 完整时先保留到持久路径（同变更/安装回滚口径），
            # 手动恢复才有据可依。旧配置备份在 ETC_DIR 本就
            # 持久，报路径。
            [ -n "${old_bin}" ] && [ -f "${old_bin}" ] \
                && preserve_rollback_snapshot "${old_bin}"
            [ -n "${old_cfg_bak}" ] && [ -f "${old_cfg_bak}" ] \
                && warn "旧配置备份保留在 ${old_cfg_bak}。"
        fi
        warn "sing-box 更新回滚不完整（见上方逐项警告），请手动确认旧二进制、配置与服务状态。"
        return 1
    fi
    return 0
}

rollback_update_cloudflared() {
    # cmd_update_cloudflared 失败/中断收尾（显式调用与 trap
    # 共用，幂等）：旧二进制与旧 units/logrotate 同步恢复
    # （absent/present 对称，原本没有的删掉本次新建），
    # daemon-reload 后按更新前 enable/active 状态恢复启停。
    # 先清全局再动手，防 trap 重入二次回滚。任一步恢复失败
    # 累计并返回 1、明示回滚不完整，不无条件宣称已恢复
    # （回滚时 daemon-reload 失败会留磁盘旧 unit/内存新
    # unit 不一致，吞掉就没人知道）。显式回滚失败不解除
    # 武装，die 退出时 trap 再试一次（对齐 sing-box 更新）；
    # trap 的 final 调用再失败则把备份保留到持久路径，
    # 不随 TMP_DIR 清理丢失。
    [ "${UPDATE_CLOUDFLARED_SWAP_ARMED}" -eq 1 ] || return 0
    local backup="${UPDATE_CLOUDFLARED_BACKUP}"
    local was_enabled="${UPDATE_CLOUDFLARED_WAS_ENABLED}"
    local was_active="${UPDATE_CLOUDFLARED_WAS_ACTIVE}"
    local fail=0
    UPDATE_CLOUDFLARED_SWAP_ARMED=0
    UPDATE_CLOUDFLARED_BACKUP=""
    UPDATE_CLOUDFLARED_WAS_ENABLED=""
    UPDATE_CLOUDFLARED_WAS_ACTIVE=""
    warn "cloudflared 更新失败/中断，正在恢复旧二进制与旧 unit..."
    if [ -n "${backup}" ] && [ -d "${backup}" ]; then
        restore_path "${backup}" cloudflared-bin "${CLOUDFLARED_BIN}" \
            || { warn "恢复旧 cloudflared 二进制失败，请手动处理 ${CLOUDFLARED_BIN}。"; fail=1; }
        local u
        for u in ${KNOWN_UNITS}; do
            restore_path "${backup}/units" "${u}" "${UNIT_DIR}/${u}" \
                || { warn "恢复旧 unit ${u} 失败，请手动处理。"; fail=1; }
        done
        restore_path "${backup}" logrotate "${LOGROTATE_PATH}" \
            || { warn "恢复旧 logrotate 配置失败，请手动处理。"; fail=1; }
    else
        # 武装后快照必然已生成：缺失是恢复失败，不能只恢复
        # systemd 状态就假报已恢复旧版。
        warn "cloudflared 更新备份缺失（${backup:-未记录}），无法恢复旧二进制与 unit，请手动处理。"
        fail=1
    fi
    if ! systemctl daemon-reload >/dev/null 2>&1; then
        warn "回滚时 systemctl daemon-reload 失败：磁盘上是旧 unit、systemd 内存里可能仍是新 unit，请手动 systemctl daemon-reload 后确认。"
        fail=1
    fi
    if [ "${was_enabled}" = "enabled" ]; then
        systemctl enable ${UNIT_CLOUDFLARED} >/dev/null 2>&1 \
            || { warn "回滚时 systemctl enable ${UNIT_CLOUDFLARED} 失败，服务开机自启状态未恢复，请手动确认。"; fail=1; }
    else
        systemctl disable ${UNIT_CLOUDFLARED} >/dev/null 2>&1 \
            || { warn "回滚时 systemctl disable ${UNIT_CLOUDFLARED} 失败，服务开机自启状态未恢复，请手动确认。"; fail=1; }
    fi
    if [ "${was_active}" = "active" ]; then
        restart_service ${UNIT_CLOUDFLARED} \
            || { warn "旧版 cloudflared 服务重启失败，请手动 systemctl restart singbox-lite-cloudflared 并查看 journalctl -u singbox-lite-cloudflared。"; fail=1; }
    else
        systemctl stop ${UNIT_CLOUDFLARED} >/dev/null 2>&1 \
            || { warn "回滚时 systemctl stop ${UNIT_CLOUDFLARED} 失败，请手动确认服务状态。"; fail=1; }
    fi
    if [ "${fail}" -ne 0 ]; then
        if [ "${1:-}" = "final" ]; then
            [ -n "${backup}" ] && [ -d "${backup}" ] \
                && preserve_rollback_snapshot "${backup}"
        else
            UPDATE_CLOUDFLARED_SWAP_ARMED=1
            UPDATE_CLOUDFLARED_BACKUP="${backup}"
            UPDATE_CLOUDFLARED_WAS_ENABLED="${was_enabled}"
            UPDATE_CLOUDFLARED_WAS_ACTIVE="${was_active}"
        fi
        warn "cloudflared 回滚不完整（见上方逐项警告），请手动确认旧二进制、unit 与服务状态后重试更新。"
        return 1
    fi
    return 0
}

on_exit_trap() {
    local rc=$? sig="${1:-}"
    # 防重入：先摘掉全部 trap，信号 handler 里的 exit 不再触发
    # EXIT handler 二次回滚；回滚途中再来信号走默认动作直接终止。
    trap - EXIT INT TERM
    if [ "${TRAP_RUNNING}" -eq 1 ]; then
        case "${sig}" in
            INT) exit 130 ;;
            TERM) exit 143 ;;
            *) return 0 ;;
        esac
    fi
    TRAP_RUNNING=1
    # 先停进度 spinner 清行，避免回滚输出与运行中行交错/残留
    progress_stop
    # sing-box 更新事务优先收尾（旧二进制备份在 TMP_DIR，
    # 必须在 cleanup_tmp 之前恢复/清理临时配置）
    if [ "${UPDATE_SINGBOX_SWAP_ARMED}" -eq 1 ] \
        || [ -n "${UPDATE_SINGBOX_NEW_CFG}" ] \
        || [ -n "${UPDATE_SINGBOX_OLD_CFG_BAK}" ]; then
        rollback_update_singbox final
    fi
    # cloudflared 更新事务同理（备份在 TMP_DIR，
    # 必须在 cleanup_tmp 之前恢复）
    if [ "${UPDATE_CLOUDFLARED_SWAP_ARMED}" -eq 1 ]; then
        rollback_update_cloudflared final || true
    fi
    if [ "${INSTALL_ARMED}" -eq 1 ] && [ "${INSTALL_OK}" -ne 1 ]; then
        rollback_install
    elif [ -n "${CHANGE_BACKUP}" ] && { [ "${rc}" -ne 0 ] || [ -n "${sig}" ]; }; then
        rollback_change
    fi
    release_lock
    cleanup_tmp
    case "${sig}" in
        INT) exit 130 ;;
        TERM) exit 143 ;;
    esac
    return 0
}

# ---------- 证书 ----------

cert_key_matches() {
    # $1 证书 $2 私钥：公钥一致才算配对（证书在但 key 被换/损坏
    # 时复用会让 nginx/sing-box 起不来，必须重签）。
    local cert_pub key_pub
    [ -f "$1" ] && [ -f "$2" ] || return 1
    cert_pub="$(openssl x509 -in "$1" -noout -pubkey 2>/dev/null)" || return 1
    key_pub="$(openssl pkey -in "$2" -pubout 2>/dev/null)" || return 1
    [ -n "${cert_pub}" ] && [ "${cert_pub}" = "${key_pub}" ]
}

cert_issuer() {
    openssl x509 -in "$1" -noout -issuer -nameopt RFC2253 2>/dev/null \
        | sed -n 's/^issuer=//p'
}

cert_subject() {
    openssl x509 -in "$1" -noout -subject -nameopt RFC2253 2>/dev/null \
        | sed -n 's/^subject=//p'
}

cert_self_signed() {
    # issuer == subject 判自签：自签证书 SAN 再对也不能复用
    # （客户端不信任、伪装站/AnyTLS/Hy2 全会被拒），必须重签
    # 公共 CA 证书。解析失败也按自签处理（不复用）。
    local issuer subject
    issuer="$(cert_issuer "$1")"
    subject="$(cert_subject "$1")"
    [ -n "${issuer}" ] && [ -n "${subject}" ] || return 0
    [ "${issuer}" = "${subject}" ]
}

cert_reusable() {
    # $1 证书 $2 私钥 $3 域名逗号列表：现有证书 SAN 与所需域名
    # 精确相等（超集不复用：分主域名时伪装证书多带 CDN 域名会
    # 破坏域名/证书隔离）、已生效（notBefore 不在未来）、30 天内
    # 不过期且私钥配对才可复用，避免重复签发撞 Let's Encrypt 限流
    # （重装/测试时把旧证书放回原路径即可）。
    local cert="$1" key="$2" domains="$3" sans want start now
    [ -f "${cert}" ] && [ -f "${key}" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    cert_key_matches "${cert}" "${key}" || return 1
    cert_self_signed "${cert}" && return 1
    openssl x509 -in "${cert}" -noout -checkend 2592000 >/dev/null 2>&1 || return 1
    start="$(cert_epoch "${cert}" -startdate 2>/dev/null)" || return 1
    now="$(date +%s)"
    # 允许 5 分钟时钟偏差；生效期在更远未来视为未生效，不复用。
    [ "${start}" -le $((now + 300)) ] || return 1
    sans="$(cert_sans "${cert}" | sort -u)"
    [ -n "${sans}" ] || return 1
    want="$(printf '%s' "${domains}" | tr ',' '\n' | tr 'A-Z' 'a-z' | sort -u)"
    [ "${sans}" = "${want}" ]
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
    # 意向 glob 在子 shell 局部开启（全局 set -f）；输出经 stdout。
    ( set +f
    for cert in "${CERT_BACKUP_DIR}"/*cert*.pem; do
        [ -f "${cert}" ] || continue
        base="$(basename "${cert}")"
        case "${base}" in
            cert.pem) key="${CERT_BACKUP_DIR}/key.pem" ;;
            *-cert.pem) key="${CERT_BACKUP_DIR}/${base%-cert.pem}-key.pem" ;;
            *) continue ;;
        esac
        [ -f "${key}" ] && printf '%s|%s\n' "${cert}" "${key}"
    done )
}

find_reusable_backup_cert() {
    # $1 域名逗号列表。找到 SAN 精确相等且已生效、30 天内不过期的备份证书时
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
        warn "检测到证书备份 ${cert}（SAN: ${sans:-解析失败}，到期: ${enddate:-未知}），SAN 与所需域名 ${domains} 不精确相等、自签、未生效或 30 天内到期，不复用，正常签发。"
    done <<EOF
$(backup_cert_pairs)
EOF
    return 1
}

backup_zone_for_domain() {
    # $1 域名，$2 可选固定主域名。输出能承载该域名的最长主域名：
    # 交互安装从 Token 已列出的 CF_ZONES_JSON 里匹配（保证之后能
    # 添加 DNS），非交互则只认用户已给定的主域名。
    local domain="$1" fixed="${2:-}" zone best=""
    if [ -n "${fixed}" ]; then
        domain_in_zone "${domain}" "${fixed}" && printf '%s' "${fixed}"
        return 0
    fi
    while IFS= read -r zone; do
        [ -n "${zone}" ] || continue
        zone="$(normalize_domain "${zone}")"
        if domain_in_zone "${domain}" "${zone}" \
            && [ "${#zone}" -gt "${#best}" ]; then
            best="${zone}"
        fi
    done <<EOF
$(printf '%s' "${CF_ZONES_JSON:-[]}" | jq -r '.[].name // empty' 2>/dev/null)
EOF
    [ -n "${best}" ] && printf '%s' "${best}"
    return 0
}

domain_prefix_in_zone() {
    # $1 完整域名 $2 主域名：输出前缀，裸域输出 @。
    if [ "$1" = "$2" ]; then
        printf '@'
    else
        printf '%s' "${1%.$2}"
    fi
}

find_backup_camo_candidate() {
    # 扫描证书备份池，找可直接作伪装域名的备份证书：SAN 1-2 个
    # （单域名，或伪装+CDN 双域名）、证书可复用（非自签、已生效、
    # 30 天内不过期、私钥配对），且首个 SAN 在当前 Token 的某个
    # 主域名之下（$1 给定时只认该主域名）。命中置 BACKUP_CAMO_*
    # 并返回 0。无论命中与否，只要池里有可解析 SAN 的备份就置
    # BACKUP_DETECTED_*，供选域名时明确提醒用户检测到了什么。
    local fixed_zone="${1:-}"
    BACKUP_CAMO_DOMAIN="" BACKUP_CAMO_ZONE="" BACKUP_CAMO_PREFIX=""
    BACKUP_CAMO_SANS="" BACKUP_CAMO_ENDDATE=""
    BACKUP_CAMO_CERT="" BACKUP_CAMO_KEY=""
    BACKUP_DETECTED_DOMAIN="" BACKUP_DETECTED_SANS=""
    BACKUP_DETECTED_ENDDATE="" BACKUP_DETECTED_REASON=""
    local cert key sans sans_csv domain zone prefix enddate count
    local base score end_epoch best_score=-1 best_end_epoch=-1
    while IFS='|' read -r cert key; do
        [ -n "${cert}" ] || continue
        sans="$(cert_sans "${cert}")"
        [ -n "${sans}" ] || continue
        sans_csv="$(printf '%s' "${sans}" | tr '\n' ',' | sed 's/,$//')"
        domain="$(printf '%s' "${sans}" | head -n 1)"
        validate_hostname "${domain}" || continue
        enddate="$(cert_enddate "${cert}")"
        if [ -z "${BACKUP_DETECTED_DOMAIN}" ]; then
            BACKUP_DETECTED_DOMAIN="${domain}"
            BACKUP_DETECTED_SANS="${sans_csv}"
            BACKUP_DETECTED_ENDDATE="${enddate}"
            BACKUP_DETECTED_REASON="证书不可复用（自签、未生效、30 天内到期或私钥不配）"
        fi
        count="$(printf '%s\n' "${sans}" | grep -c .)"
        if [ "${count}" -gt 2 ]; then
            [ "${BACKUP_DETECTED_DOMAIN}" = "${domain}" ] \
                && BACKUP_DETECTED_REASON="证书含 ${count} 个域名，与当前伪装/CDN 证书组不一致"
            continue
        fi
        cert_reusable "${cert}" "${key}" "${sans_csv}" || continue
        zone="$(backup_zone_for_domain "${domain}" "${fixed_zone}")"
        if [ -z "${zone}" ]; then
            if [ "${BACKUP_DETECTED_DOMAIN}" = "${domain}" ]; then
                if [ -n "${fixed_zone}" ]; then
                    BACKUP_DETECTED_REASON="它不在给定主域名 ${fixed_zone} 之下"
                else
                    BACKUP_DETECTED_REASON="当前 Token 下没有它的主域名，无法为它添加 DNS"
                fi
            fi
            continue
        fi
        prefix="$(domain_prefix_in_zone "${domain}" "${zone}")"
        if ! validate_prefix "${prefix}"; then
            [ "${BACKUP_DETECTED_DOMAIN}" = "${domain}" ] \
                && BACKUP_DETECTED_REASON="由它生成的前缀 ${prefix} 不合法"
            continue
        fi
        # 备份池优先级：分主域名的 camo-cert 本就是伪装证书；
        # 其次 cert.pem（无 CDN 时单域名伪装、有 CDN 时双域名）；
        # 其它 *-cert.pem 最后。同级取到期更晚的。
        base="$(basename "${cert}")"
        case "${base}" in
            camo-cert.pem) score=30 ;;
            cert.pem) score=20 ;;
            *) score=10 ;;
        esac
        [ "${count}" -eq 1 ] && score=$((score + 2)) || score=$((score + 1))
        end_epoch="$(cert_epoch "${cert}" -enddate 2>/dev/null || printf '0')"
        if [ "${score}" -gt "${best_score}" ] \
            || { [ "${score}" -eq "${best_score}" ] \
                 && [ "${end_epoch}" -gt "${best_end_epoch}" ]; }; then
            best_score="${score}"; best_end_epoch="${end_epoch}"
            BACKUP_CAMO_DOMAIN="${domain}"
            BACKUP_CAMO_ZONE="${zone}"
            BACKUP_CAMO_PREFIX="${prefix}"
            BACKUP_CAMO_SANS="${sans_csv}"
            BACKUP_CAMO_ENDDATE="${enddate}"
            BACKUP_CAMO_CERT="${cert}"
            BACKUP_CAMO_KEY="${key}"
        fi
    done <<EOF
$(backup_cert_pairs)
EOF
    [ -n "${BACKUP_CAMO_DOMAIN}" ]
}

adopt_backup_camo_identity() {
    # 用备份域名生成伪装站公司名，保持公司/域名一致（如
    # longbridge.example.com -> Longbridge Systems）；前缀太泛
    # （www）或带数字时不硬凑，沿用随机公司名。
    local label="${BACKUP_CAMO_PREFIX%%.*}"
    [ "${label}" = "@" ] && label="${BACKUP_CAMO_ZONE%%.*}"
    label="$(printf '%s' "${label}" | tr -cd 'a-z0-9-' | tr -d '-')"
    case "${label}" in
        ''|www|[0-9]*|*[0-9]*)
            ensure_camo_identity
            return 0 ;;
    esac
    [ "${#label}" -ge 3 ] || { ensure_camo_identity; return 0; }
    local first_word
    first_word="$(printf '%s' "${CFG_CAMO_COMPANY%% *}" \
        | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-')"
    if [ "${first_word}" != "${label}" ]; then
        local cap
        cap="$(printf '%s' "${label:0:1}" | tr 'a-z' 'A-Z')${label:1}"
        CFG_CAMO_COMPANY="${cap} Systems"
    fi
    ensure_camo_identity
}

adopt_backup_camo_candidate() {
    # 把命中的备份域名定为伪装域名：前缀/主域名/完整域名一并
    # 生成，安装主流程随后照常为它添加/更新 DNS，签发阶段复用
    # 备份证书不重签。双 SAN 备份的第二个域名默认预置为 CDN
    # 域名（选 CDN 时回车即用，整张证书才能精确复用）。
    # $1 非交互给定主域名（第二域名匹配用），$2=1 强制预置 CDN
    # （交互改选时覆盖旧 CDN 选择；非交互尊重用户已给的 CDN）。
    local fixed_main_zone="${1:-}" force_cdn="${2:-0}"
    CFG_CAMO_PREFIX="${BACKUP_CAMO_PREFIX}"
    CFG_CAMO_ZONE="${BACKUP_CAMO_ZONE}"
    CFG_CAMO_ZONE_ID=""
    CFG_CAMO_DOMAIN="${BACKUP_CAMO_DOMAIN}"
    CAMO_PREFIX_AUTO=0
    BACKUP_CAMO_REUSE_APPROVED=1
    local second second_zone second_prefix
    second="$(printf '%s' "${BACKUP_CAMO_SANS}" | cut -d, -f2)"
    if [ -n "${second}" ] && [ "${second}" != "${BACKUP_CAMO_DOMAIN}" ] \
        && { [ "${force_cdn}" = "1" ] \
             || { [ -z "${CFG_CDN_PREFIX}" ] && [ -z "${CFG_CDN_DOMAIN}" ]; }; }; then
        second_zone="$(backup_zone_for_domain "${second}" "${fixed_main_zone}")"
        if [ -n "${second_zone}" ]; then
            second_prefix="$(domain_prefix_in_zone "${second}" "${second_zone}")"
            if validate_prefix "${second_prefix}"; then
                CFG_ZONE="${second_zone}"; CFG_ZONE_ID=""
                CFG_CDN_PREFIX="${second_prefix}"
                CFG_CDN_DOMAIN="${second}"
            fi
        fi
    fi
    if [ -z "${second}" ] \
        && { ! feature_enabled cdn || [ -z "${CFG_ZONE}" ]; }; then
        CFG_ZONE="${CFG_CAMO_ZONE}"; CFG_ZONE_ID=""
    fi
    adopt_backup_camo_identity
    derive_domains
}

backup_reuse_will_apply() {
    # 当前证书组每组都有精确可复用的备份（或现有）证书时返回 0，
    # 汇总页才敢明说不重新签发。
    [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -eq 1 ] || return 1
    local group domains cert key bcert bkey ok
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        ok=0
        if cert_reusable "${cert}" "${key}" "${domains}"; then
            ok=1
        else
            while IFS='|' read -r bcert bkey; do
                [ -n "${bcert}" ] || continue
                if cert_reusable "${bcert}" "${bkey}" "${domains}"; then
                    ok=1; break
                fi
            done <<EOF_B
$(backup_cert_pairs)
EOF_B
        fi
        [ "${ok}" -eq 1 ] || return 1
    done <<EOF_G
$(cert_groups)
EOF_G
    return 0
}

prompt_backup_camo_domain() {
    # 选伪装域名前先查证书备份并明确提醒。$1=auto（首次安装
    # 选域名）：一步到位自动设置伪装域名/主域名/公司名并提示，
    # 用户可在确认汇总返回修改域名时改选；$1=ask（汇总返回
    # 修改域名）：问是否继续用备份域名（回车采用，n 改选新）。
    # 返回 0 已采用，1 无可用备份/用户改选，2 EOF 取消。
    local mode="${1:-ask}"
    BACKUP_CAMO_REUSE_APPROVED=0
    if ! find_backup_camo_candidate; then
        if [ -n "${BACKUP_DETECTED_DOMAIN}" ]; then
            warn "检测到备份证书，域名 ${BACKUP_DETECTED_DOMAIN}（SAN: ${BACKUP_DETECTED_SANS}，到期: ${BACKUP_DETECTED_ENDDATE:-未知}），但${BACKUP_DETECTED_REASON}，本次不复用，请选择新伪装域名。"
        fi
        return 1
    fi
    log "检测到备份证书，域名 ${BACKUP_CAMO_DOMAIN}（主域名 ${BACKUP_CAMO_ZONE}，SAN: ${BACKUP_CAMO_SANS}，到期: ${BACKUP_CAMO_ENDDATE}）。"
    local second
    second="$(printf '%s' "${BACKUP_CAMO_SANS}" | cut -d, -f2)"
    if [ -n "${second}" ] && [ "${second}" != "${BACKUP_CAMO_DOMAIN}" ]; then
        log "备份证书还含 ${second}：若选 CDN 将默认用它作 CDN 域名，整张证书可复用；不选 CDN 或改 CDN 域名则按新域名集合重新签发。"
    else
        log "若之后选 CDN 且与伪装同主域名，合并证书需含 CDN 域名，可能需重新签发；不选 CDN 或 CDN 分主域名则复用此证书。"
    fi
    if [ "${mode}" = "auto" ]; then
        adopt_backup_camo_candidate "" 1
        log "已自动设置伪装域名 ${CFG_CAMO_DOMAIN}、主域名 ${CFG_CAMO_ZONE}、伪装站公司 ${CFG_CAMO_COMPANY}（前缀 ${CFG_CAMO_PREFIX}）；安装时同步添加/更新 DNS，复用备份证书不重新签发。如需改选新域名，在确认汇总选返回修改→域名前缀。"
        return 0
    fi
    log "采用后将用它作伪装域名（前缀 ${BACKUP_CAMO_PREFIX}），安装时为它添加/更新 DNS，并复用备份证书不重新签发；选 n 可改选新域名。"
    local yn=0
    ask_yes_no "使用备份证书域名 ${BACKUP_CAMO_DOMAIN} 作为伪装域名？" y || yn=$?
    if [ "${yn}" -eq 2 ]; then
        return 2
    fi
    if [ "${yn}" -ne 0 ]; then
        # 改选新域名：清掉备份生成的前缀/公司默认值，避免随后
        # 回车又默认绕回备份域名；主域名仍可回车保留同 zone。
        local derived_label="${BACKUP_CAMO_PREFIX%%.*}"
        [ "${derived_label}" = "@" ] && derived_label="${BACKUP_CAMO_ZONE%%.*}"
        derived_label="$(printf '%s' "${derived_label}" | tr -cd 'a-z0-9-' | tr -d '-')"
        [ "$(camo_company_prefix)" = "${derived_label}" ] \
            && CFG_CAMO_COMPANY=""
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""
        log "不使用备份证书域名 ${BACKUP_CAMO_DOMAIN}，改选新伪装域名（备份证书保留不动）。"
        return 1
    fi
    adopt_backup_camo_candidate "" 1
    log "已采用备份证书域名 ${CFG_CAMO_DOMAIN}（伪装站公司 ${CFG_CAMO_COMPANY}，前缀 ${CFG_CAMO_PREFIX}）；安装时将添加/更新 DNS，证书复用不重新签发。"
    return 0
}

restore_backup_cert() {
    # $1 备份证书 $2 备份私钥 $3 目标证书 $4 目标私钥 $5 域名 $6 到期
    install -m 644 "$1" "$3" || die "恢复备份证书到 $3 失败。"
    install -m 600 "$2" "$4" || die "恢复备份私钥到 $4 失败。"
    apply_key_owner "$4" || die "备份私钥 $4 属主/权限设置失败。"
    log "已复用证书备份（SAN: $5，到期: $6），跳过 ACME 签发（随后注册 acme 续期），避免撞 Let's Encrypt 上限。"
}


cert_pair_backup_worthy() {
    # $1 证书 $2 私钥：值得备份/复用的好证书对——可解析、
    # 私钥配对、SAN 非空、非自签、已生效且未过期。
    [ -f "$1" ] && [ -f "$2" ] || return 1
    cert_key_matches "$1" "$2" || return 1
    cert_self_signed "$1" && return 1
    [ -n "$(cert_sans "$1")" ] || return 1
    openssl x509 -in "$1" -noout -checkend 0 >/dev/null 2>&1 || return 1
    local start now
    start="$(cert_epoch "$1" -startdate 2>/dev/null)" || return 1
    now="$(date +%s)"
    [ "${start}" -le $((now + 300)) ]
}

backup_cert_pair() {
    # $1 源证书 $2 源私钥 $3 备份证书名 $4 备份私钥名。
    # 写入前校验：源是坏证书（损坏/不配对/自签/过期）时绝不
    # 覆盖已有好备份；无好备份也不存坏证书误导重装复用。
    # 同 SAN 时已有备份到期更晚也保留旧的（不拿临期换长效）。
    local src_cert="$1" src_key="$2" dst_cert="${CERT_BACKUP_DIR}/$3" \
        dst_key="${CERT_BACKUP_DIR}/$4"
    if ! cert_pair_backup_worthy "${src_cert}" "${src_key}"; then
        if cert_pair_backup_worthy "${dst_cert}" "${dst_key}"; then
            warn "当前证书 ${src_cert} 已损坏/自签/过期/私钥不配，不覆盖已有好备份 ${dst_cert}。"
        else
            warn "当前证书 ${src_cert} 已损坏/自签/过期/私钥不配，不备份（重装时正常签发）。"
        fi
        return 1
    fi
    if cert_pair_backup_worthy "${dst_cert}" "${dst_key}"; then
        local src_sans dst_sans src_end dst_end
        src_sans="$(cert_sans "${src_cert}" | sort -u)"
        dst_sans="$(cert_sans "${dst_cert}" | sort -u)"
        src_end="$(cert_epoch "${src_cert}" -enddate 2>/dev/null || printf '0')"
        dst_end="$(cert_epoch "${dst_cert}" -enddate 2>/dev/null || printf '0')"
        if [ "${src_sans}" = "${dst_sans}" ] \
            && [ "${dst_end}" -gt "${src_end}" ]; then
            log "已有证书备份 ${dst_cert} 到期更晚（$(cert_enddate "${dst_cert}")），保留旧备份不覆盖。"
            return 0
        fi
    fi
    # 逐个检查：调用方在 || 上下文时 errexit 被抑制，
    # install/mv 失败吞掉会报「已备份」实际备份残缺，
    # 重装复用时才发现。失败清 tmp、保留旧备份原样。
    ensure_managed_dir "${CERT_BACKUP_DIR}" || return 1
    chmod 700 "${CERT_BACKUP_DIR}" || return 1
    install -m 644 "${src_cert}" "${dst_cert}.tmp" \
        || { rm -f "${dst_cert}.tmp"; return 1; }
    install -m 600 "${src_key}" "${dst_key}.tmp" \
        || { rm -f "${dst_cert}.tmp" "${dst_key}.tmp"; return 1; }
    mv "${dst_cert}.tmp" "${dst_cert}" \
        || { rm -f "${dst_cert}.tmp" "${dst_key}.tmp"; return 1; }
    mv "${dst_key}.tmp" "${dst_key}" \
        || { rm -f "${dst_key}.tmp"; return 1; }
    log "证书已备份到 ${dst_cert}（SAN: $(cert_sans "${src_cert}" | tr '\n' ',' | sed 's/,$//')，到期: $(cert_enddate "${src_cert}")）。"
    return 0
}

refresh_cert_backup() {
    # 把证书备份刷新为当前证书组：改域名/删 CDN 后旧域名
    # 备份不留（重装不会误采用旧域名）；不在当前组的固定对
    # 删除，任意 *-cert.pem 多余对一并修剪，只认固定两对。
    # 备份失败只警告不阻断（现证书本身可用）。
    [ -d "${CERT_BACKUP_DIR}" ] || return 0
    local group domains cert key keep_main=0 keep_camo=0
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        case "${cert}" in
            "${CERT_PATH}")
                keep_main=1
                [ -f "${cert}" ] && { backup_cert_pair "${cert}" "${key}" \
                    cert.pem key.pem || warn "刷新证书备份失败，重装时可能需要重新签发。"; } ;;
            "${CAMO_CERT_PATH}")
                keep_camo=1
                [ -f "${cert}" ] && { backup_cert_pair "${cert}" "${key}" \
                    camo-cert.pem camo-key.pem || warn "刷新伪装证书备份失败，重装时可能需要重新签发。"; } ;;
        esac
    done <<EOF_REFRESH
$(cert_groups)
EOF_REFRESH
    [ "${keep_main}" -eq 1 ] \
        || rm -f "${CERT_BACKUP_DIR}/cert.pem" "${CERT_BACKUP_DIR}/key.pem"
    [ "${keep_camo}" -eq 1 ] \
        || rm -f "${CERT_BACKUP_DIR}/camo-cert.pem" \
                 "${CERT_BACKUP_DIR}/camo-key.pem"
    local extra base
    ( set +f
      for extra in "${CERT_BACKUP_DIR}"/*-cert.pem \
                   "${CERT_BACKUP_DIR}"/*-key.pem; do
          [ -f "${extra}" ] || continue
          base="$(basename "${extra}")"
          case "${base}" in
              camo-cert.pem|camo-key.pem) ;;
              *) rm -f "${extra}" ;;
          esac
      done )
    return 0
}

cert_epoch() {
    # $1 证书 $2 -enddate|-startdate，输出 epoch 秒；解析失败返回 1。
    local v
    v="$(openssl x509 -in "$1" -noout "$2" 2>/dev/null | cut -d= -f2-)"
    [ -n "${v}" ] || return 1
    date -d "${v}" +%s 2>/dev/null
}

cert_days_left() {
    local end now
    end="$(cert_epoch "$1" -enddate)" || return 1
    now="$(date +%s)"
    printf '%s' "$(( (end - now) / 86400 ))"
}

cert_reload_cmd() {
    # $1 私钥路径。续期时 acme 以 root 重写私钥；sing-box 要读的
    # 那把（AnyTLS/Hy2 的伪装私钥）须先改回服务用户属主再重启，
    # 否则 permission denied。后启用 AnyTLS/Hy2 时复用证书也要
    # 用本函数刷新 reloadcmd，否则旧注册里没有 chown。
    # 失败必须有信号：逐项累计 rc，失败写标记文件并以非零
    # 退出（acme 据此报续期失败，cmd_renew_cert 再核对标记
    # 记入续期状态）。unit 尚不存在（安装期 --install-cert
    # 先于 write_units）时跳过对应重启，不误报；unit 在而
    # reload/restart 失败是真失败（内存里仍是旧证书/服务停摆）。
    local owner="root:root" key_q
    key_needs_service_user "$1" && owner="${SERVICE_USER}:${SERVICE_USER}"
    printf -v key_q '%q' "$1"
    local cmd="rc=0; chown ${owner} ${key_q} || rc=1; chmod 600 ${key_q} || rc=1"
    cmd="${cmd}; systemctl reset-failed ${UNIT_SINGBOX} ${UNIT_NGINX} 2>/dev/null || true"
    cmd="${cmd}; if systemctl cat ${UNIT_NGINX} >/dev/null 2>&1; then systemctl reload ${UNIT_NGINX} || systemctl restart ${UNIT_NGINX} || rc=1; fi"
    cmd="${cmd}; if systemctl cat ${UNIT_SINGBOX} >/dev/null 2>&1; then systemctl restart ${UNIT_SINGBOX} || rc=1; fi"
    cmd="${cmd}; if [ \$rc -ne 0 ]; then mkdir -p ${ETC_DIR}; printf '%s 续期后重载失败（私钥属主/权限或 nginx/sing-box 重启失败，内存中可能仍是旧证书）\\n' \"\$(date '+%Y-%m-%d %H:%M:%S')\" > ${RENEW_RELOAD_FAIL_PATH} || true; fi; exit \$rc"
    printf '%s' "${cmd}"
}

acme_domain_dir() {
    printf '%s/%s_ecc' "${ACME_HOME}" "$1"
}


acme_conf_value() {
    # $1 conf $2 键：输出值（去首尾单/双引号）；无此键输出空。
    # 只读解析，绝不 source conf（内容不可信时不执行）。
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | head -n 1 \
        | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//'
}

sorted_domain_set() {
    # $1 逗号域名列表 -> 小写排序后逗号列表（集合比较用）。
    printf '%s' "$1" | tr ',' '\n' | tr 'A-Z' 'a-z' \
        | grep -v '^$' | sort -u | paste -sd, -
}

acme_registration_matches() {
    # $1 域名逗号列表 $2 证书路径 $3 私钥路径：注册 conf 的
    # 首域名/alt 集合与当前证书组一致，且 install-cert 目标
    # （若已记录）指向本组证书/私钥，才算注册健康。alt 残留旧
    # 域名时续期会把旧 SAN 覆盖回现证书，必须判不健康。
    local domains="$1" cert="$2" key="$3" first="${1%%,*}"
    local conf le_domain le_alt target_cert target_key reg_set
    conf="$(acme_domain_dir "${first}")/${first}.conf"
    [ -f "${conf}" ] || return 1
    le_domain="$(acme_conf_value "${conf}" Le_Domain)"
    [ "$(printf '%s' "${le_domain}" | tr 'A-Z' 'a-z')" \
        = "$(printf '%s' "${first}" | tr 'A-Z' 'a-z')" ] || return 1
    le_alt="$(acme_conf_value "${conf}" Le_Alt)"
    reg_set="$(sorted_domain_set "${le_domain}${le_alt:+,${le_alt}}")"
    [ "${reg_set}" = "$(sorted_domain_set "${domains}")" ] || return 1
    target_cert="$(acme_conf_value "${conf}" Le_RealFullChainPath)"
    target_key="$(acme_conf_value "${conf}" Le_RealKeyPath)"
    if [ -n "${target_cert}" ] && [ "${target_cert}" != "${cert}" ]; then
        return 1
    fi
    if [ -n "${target_key}" ] && [ "${target_key}" != "${key}" ]; then
        return 1
    fi
    return 0
}

stale_acme_dirs() {
    # 输出不再属于当前证书组的旧 acme 注册目录（每行一个）。
    # 只认脚本管理形态：位于 ACME_HOME、<域名>_ecc 目录名与
    # conf 的 Le_Domain 一致（conf 可解析）；install-cert 目标
    # 指向别处（用户其它用途）保留，目标为空（只 --issue 未
    # --install-cert 的残留）或指向脚本证书路径才算可清。
    [ -d "${ACME_HOME}" ] || return 0
    local groups group domains cert key current=""
    groups="$(cert_groups)"
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        current="${current}${domains%%,*}|$(sorted_domain_set "${domains}")|${cert}|${key}
"
    done <<EOF_GROUPS
${groups}
EOF_GROUPS
    local dirs dir base domain conf le_domain le_alt reg_set
    local target_cert target_key belongs line c_first c_set c_cert c_key
    dirs="$(set +f; printf '%s\n' "${ACME_HOME}"/*_ecc)"
    while IFS= read -r dir; do
        [ -d "${dir}" ] || continue
        base="$(basename "${dir}")"
        domain="${base%_ecc}"
        validate_hostname "${domain}" || continue
        conf="${dir}/${domain}.conf"
        [ -f "${conf}" ] || continue
        le_domain="$(acme_conf_value "${conf}" Le_Domain)"
        [ "$(printf '%s' "${le_domain}" | tr 'A-Z' 'a-z')" = "${domain}" ] \
            || continue
        target_cert="$(acme_conf_value "${conf}" Le_RealFullChainPath)"
        target_key="$(acme_conf_value "${conf}" Le_RealKeyPath)"
        case "${target_cert}" in
            ""|"${CERT_PATH}"|"${CAMO_CERT_PATH}") ;;
            *) continue ;;
        esac
        case "${target_key}" in
            ""|"${KEY_PATH}"|"${CAMO_KEY_PATH}") ;;
            *) continue ;;
        esac
        le_alt="$(acme_conf_value "${conf}" Le_Alt)"
        reg_set="$(sorted_domain_set "${le_domain}${le_alt:+,${le_alt}}")"
        belongs=0
        while IFS='|' read -r c_first c_set c_cert c_key; do
            [ -n "${c_first}" ] || continue
            if [ "${c_first}" = "${domain}" ] \
                && [ "${c_set}" = "${reg_set}" ] \
                && { [ -z "${target_cert}" ] \
                     || [ "${target_cert}" = "${c_cert}" ]; } \
                && { [ -z "${target_key}" ] \
                     || [ "${target_key}" = "${c_key}" ]; }; then
                belongs=1
                break
            fi
        done <<EOF_CUR
${current}
EOF_CUR
        [ "${belongs}" -eq 0 ] && printf '%s\n' "${dir}"
    done <<EOF_DIRS
${dirs}
EOF_DIRS
    return 0
}

cleanup_stale_acme_registrations() {
    # 清理旧 acme 注册（含无 install-cert 目标的残留目录）：
    # 续期若全量跑会把旧 SAN 证书覆盖回现证书路径，残留
    # 目录也越堆越多。删不掉必须报失败让调用方知道。
    local dir fail=0
    while IFS= read -r dir; do
        [ -n "${dir}" ] || continue
        rm -rf "${dir}" || { warn "清理旧 acme 注册 ${dir} 失败，续期可能覆盖现证书，请手动删除。"; fail=1; }
    done <<EOF_STALE
$(stale_acme_dirs)
EOF_STALE
    [ "${fail}" -eq 0 ]
}

doctor_stale_acme() {
    # doctor 只读检出旧 acme 注册残留（清理在签发/删协议/
    # 改域名/续期时自动做，这里只提示不删）。
    local stale count
    stale="$(stale_acme_dirs)"
    if [ -z "${stale}" ]; then
        doctor_report pass "acme 旧注册" "无残留"
        return 0
    fi
    count="$(printf '%s\n' "${stale}" | grep -c .)"
    doctor_report warn "acme 旧注册" \
        "${count} 个旧域名注册残留（$(printf '%s' "${stale}" | tr '\n' ' ')），下次签发/续期自动清理"
}

acme_conf_set() {
    # $1 conf $2 键 $3 值。有则改（重复键只保留一行）、无则加。
    # 值按 shell 单引号规则转义（' -> '\''），含 & | 等字符
    # 也不被 sed 替换语义改写；含换行的值拒绝。
    local conf="$1" key="$2" value="$3" escaped tmp line written=0
    case "${value}" in
        *$'\n'*|*$'\r'*) return 1 ;;
    esac
    escaped="$(printf '%s' "${value}" | sed "s/'/'\\\\''/g")"
    tmp="${conf}.tmp"
    : > "${tmp}" || return 1
    chmod 600 "${tmp}" || { rm -f "${tmp}"; return 1; }
    if [ -f "${conf}" ]; then
        while IFS= read -r line || [ -n "${line}" ]; do
            case "${line}" in
                "${key}="*)
                    if [ "${written}" -eq 0 ]; then
                        printf "%s='%s'\n" "${key}" "${escaped}" >> "${tmp}" \
                            || { rm -f "${tmp}"; return 1; }
                        written=1
                    fi
                    ;;
                *) printf '%s\n' "${line}" >> "${tmp}" \
                       || { rm -f "${tmp}"; return 1; } ;;
            esac
        done < "${conf}"
    fi
    if [ "${written}" -ne 1 ]; then
        printf "%s='%s'\n" "${key}" "${escaped}" >> "${tmp}" \
            || { rm -f "${tmp}"; return 1; }
    fi
    cat "${tmp}" > "${conf}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}" || return 1
    chmod 600 "${conf}"
}

ensure_acme_registration() {
    # $1 域名逗号列表 $2 证书 $3 私钥 $4 reuse|issued
    # 复用证书（现有/备份恢复）时 acme 数据可能已被普通卸载删掉：
    # 把证书播种回 acme 目录并写注册 conf（DNS-01 + 域名 + 下次
    # 续期时间=到期前30天），之后 --install-cert 记录部署路径与
    # reloadcmd，逐组 --renew 才能真正续期，而不是静默过期。
    # issued（刚签发）时 acme 目录里是新证书，绝不能用目标路径的
    # 旧证书覆盖它，只同步 conf 字段。
    local domains="$1" cert="$2" key="$3" mode="${4:-reuse}"
    local first="${domains%%,*}" alt=""
    case "${domains}" in *,*) alt="${domains#*,}" ;; esac
    local dir conf acme_full acme_key
    dir="$(acme_domain_dir "${first}")"
    conf="${dir}/${first}.conf"
    acme_full="${dir}/fullchain.cer"
    acme_key="${dir}/${first}.key"
    local fail=0
    mkdir -p "${dir}" || return 1
    chmod 700 "${dir}" || fail=1
    local target_end=0 acme_end=0 eff_cert="${cert}"
    target_end="$(cert_epoch "${cert}" -enddate 2>/dev/null || printf '0')"
    if [ -f "${acme_full}" ]; then
        acme_end="$(cert_epoch "${acme_full}" -enddate 2>/dev/null || printf '0')"
    fi
    if [ "${mode}" = "issued" ]; then
        eff_cert="${acme_full}"
    elif [ -f "${acme_full}" ] && [ "${acme_end}" -gt "${target_end}" ] \
        && cert_reusable "${acme_full}" "${acme_key}" "${domains}"; then
        # acme 里有更新且覆盖所需域名的证书：保留它，
        # --install-cert 会把它部署到目标路径。
        eff_cert="${acme_full}"
    else
        install -m 644 "${cert}" "${acme_full}" || fail=1
        awk -v leaf="${dir}/${first}.cer" -v ca="${dir}/ca.cer" \
            '/BEGIN CERTIFICATE/{n++} {print > (n <= 1 ? leaf : ca)}' "${cert}" \
            || fail=1
        [ -f "${dir}/ca.cer" ] || install -m 644 "${dir}/${first}.cer" "${dir}/ca.cer" || fail=1
        chmod 644 "${dir}/${first}.cer" "${dir}/ca.cer" || fail=1
        install -m 600 "${key}" "${acme_key}" || fail=1
        eff_cert="${cert}"
    fi
    [ -f "${conf}" ] || : > "${conf}" || fail=1
    chmod 600 "${conf}" || fail=1
    acme_conf_set "${conf}" Le_Domain "${first}" || fail=1
    acme_conf_set "${conf}" Le_Alt "${alt}" || fail=1
    acme_conf_set "${conf}" Le_Webroot "dns_cf" || fail=1
    acme_conf_set "${conf}" Le_API "https://acme-v02.api.letsencrypt.org/directory" || fail=1
    acme_conf_set "${conf}" Le_Keylength "ec-256" || fail=1
    local create_epoch end_epoch next_renew now
    create_epoch="$(cert_epoch "${eff_cert}" -startdate 2>/dev/null || printf '0')"
    end_epoch="$(cert_epoch "${eff_cert}" -enddate 2>/dev/null || printf '0')"
    now="$(date +%s)"
    if [ "${create_epoch}" -gt 0 ]; then
        acme_conf_set "${conf}" Le_CertCreateTime "${create_epoch}" || fail=1
        acme_conf_set "${conf}" Le_CertCreateTimeStr \
            "$(date -u -d "@${create_epoch}" '+%Y-%m-%dT%H:%M:%SZ')" || fail=1
    fi
    if [ "${end_epoch}" -gt 0 ]; then
        next_renew=$((end_epoch - 2592000))
        [ "${next_renew}" -gt "${now}" ] || next_renew="${now}"
        acme_conf_set "${conf}" Le_NextRenewTime "${next_renew}" || fail=1
        acme_conf_set "${conf}" Le_NextRenewTimeStr \
            "$(date -u -d "@${next_renew}" '+%Y-%m-%dT%H:%M:%SZ')" || fail=1
    fi
    [ "${fail}" -eq 0 ]
}

register_acme_cert() {
    # $1 域名逗号列表 $2 证书 $3 私钥 $4 reuse|issued
    # 确保 acme 注册 + 用当前 reloadcmd（含私钥 chown）--install-cert。
    local domains="$1" cert="$2" key="$3" mode="${4:-reuse}"
    local first="${domains%%,*}"
    [ -x "${ACME_HOME}/acme.sh" ] \
        || die "证书（${domains}）需要 acme.sh 注册续期，但找不到 ${ACME_HOME}/acme.sh。已停止，避免证书静默过期。"
    ensure_acme_registration "${domains}" "${cert}" "${key}" "${mode}" \
        || die "证书（${domains}）acme 注册数据写入失败，无法保证自动续期。已停止，避免静默过期。"
    rm -f "${RENEW_RELOAD_FAIL_PATH}"
    with_progress_tty "注册证书续期" run_quiet 0 "${ACME_HOME}/acme.sh" --install-cert --home "${ACME_HOME}" \
        -d "${first}" \
        --fullchain-file "${cert}" --key-file "${key}" \
        --reloadcmd "$(cert_reload_cmd "${key}")" \
        || die "证书（${domains}）注册到 acme.sh 失败，无法保证自动续期。已停止，避免静默过期；检查 acme.sh 后重试。"
    [ ! -e "${RENEW_RELOAD_FAIL_PATH}" ] \
        || die "证书（${domains}）已注册，但续期后重载命令执行失败（私钥属主/权限或服务重启失败，见 ${RENEW_RELOAD_FAIL_PATH}）。请手动确认服务状态后重试。"
    chmod 644 "${cert}" || die "证书文件 ${cert} 权限设置失败。"
    apply_key_owner "${key}" || die "私钥 ${key} 属主/权限设置失败，服务可能读不到私钥。"
}

issue_certs() {
    # 按 cert_groups 签发（分主域名时两张）。acme.sh 须已装到 ACME_HOME。
    local group domains cert key first d
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        if cert_reusable "${cert}" "${key}" "${domains}"; then
            log "复用现有证书（${group}，SAN: ${domains}，到期: $(cert_enddate "${cert}")），不重新签发；注册 acme 续期并刷新 reloadcmd。"
            # 复用也必须确保 acme 注册（普通卸载删 acme 数据后重装
            # 复用、或后启用 AnyTLS/Hy2 时 reloadcmd 补私钥 chown）。
            register_acme_cert "${domains}" "${cert}" "${key}" reuse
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
            # 选域名时已明确接受备份证书域名则不再重复询问。
            if [ "${ASSUME_YES}" -eq 1 ] \
                || [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -eq 1 ] \
                || { [ ! -t 0 ] && [ ! -t 1 ]; } || [ ! -r /dev/tty ]; then
                if [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -eq 1 ] \
                    && [ "${ASSUME_YES}" -ne 1 ]; then
                    log "检测到 ${domains} 的有效证书备份（到期: ${backup_end}），已在选域名时确认复用，不重新申请。"
                else
                    log "检测到 ${domains} 的有效证书备份（到期: ${backup_end}），非交互模式自动复用，不重新申请。"
                fi
                restore_backup_cert "${backup_cert}" "${backup_key}" \
                    "${cert}" "${key}" "${domains}" "${backup_end}"
                register_acme_cert "${domains}" "${cert}" "${key}" reuse
                continue
            elif { local reuse_answer="" reuse_rc=1
                   while :; do
                       printf '已有 %s 的有效证书备份（到期: %s），复用不重新申请？（回车=y）[Y/n] ' \
                           "${domains}" "${backup_end}"
                       if ! read -r reuse_answer < /dev/tty; then
                           printf '\n\n已取消（输入结束），未做改动。\n\n' >&2
                           reuse_rc=2; break
                       fi
                       local _ra="${reuse_answer,,}"; _ra="${_ra//[[:space:]]/}"
                       case "${_ra}" in
                           ''|y|yes) reuse_rc=0; break ;;
                           n|no) reuse_rc=1; break ;;
                           *) printf '请输入 y 或 n（回车 = y）。\n\n' ;;
                       esac
                   done
                   [ "${reuse_rc}" -eq 2 ] && die "已取消，未做改动。"
                   [ "${reuse_rc}" -eq 0 ]; }; then
                restore_backup_cert "${backup_cert}" "${backup_key}" \
                    "${cert}" "${key}" "${domains}" "${backup_end}"
                register_acme_cert "${domains}" "${cert}" "${key}" reuse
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
        log "提示: Let's Encrypt 同一组域名 7 天最多签 5 张，勿反复重装/增删证书类功能。"
        CF_Token="${CFG_TOKEN}" with_progress "签发证书（${group}，DNS-01，SAN: ${domains}）" \
            run_quiet 0 "${ACME_HOME}/acme.sh" --issue \
            --home "${ACME_HOME}" "${args[@]}" \
            --dns dns_cf --server letsencrypt --keylength ec-256 --force \
            || die "证书签发失败（${group}: ${domains}）。常见原因: Token 权限不足（需 Zone Read + Zone DNS Edit）、域名不在该 zone、Let's Encrypt 限流（同一组域名 168 小时最多 5 张）。"
        register_acme_cert "${domains}" "${cert}" "${key}" issued
        log "证书签发完成（${group}，SAN: ${domains}，到期: $(cert_enddate "${cert}")）。"
    done <<EOF
$(cert_groups)
EOF
    # 当前组注册完成后清理旧组注册（换域名/启停协议残留），
    # 避免旧注册续期时把旧 SAN 覆盖回现证书路径。改域名时
    # 延后到新证书生效、服务正常、旧数据删除后再清。
    if [ "${DEFER_STALE_ACME_CLEANUP:-0}" != "1" ]; then
        cleanup_stale_acme_registrations
        refresh_cert_backup
    fi
}

ensure_acme() {
    ensure_managed_dir "${ACME_HOME}"
    [ -x "${ACME_HOME}/acme.sh" ] && return 0
    make_tmp
    download_acme "${TMP_DIR}/acme-src"
    local src="${TMP_DIR}/acme-src/acme.sh-${ACME_VERSION}/acme.sh"
    # acme.sh --install 按当前目录找 acme.sh 文件，须在源码目录里运行。
    if [ -n "${CFG_ACME_EMAIL}" ]; then
        (cd "$(dirname "${src}")" && with_progress_tty "安装 acme.sh" run_quiet 0 ./acme.sh --install --home "${ACME_HOME}" \
            --nocron --noprofile -m "${CFG_ACME_EMAIL}") \
            || die "acme.sh 安装失败。"
    else
        (cd "$(dirname "${src}")" && with_progress_tty "安装 acme.sh" run_quiet 0 ./acme.sh --install --home "${ACME_HOME}" \
            --nocron --noprofile) \
            || die "acme.sh 安装失败。"
    fi
    chmod 700 "${ACME_HOME}"
    run_quiet 0 "${ACME_HOME}/acme.sh" --set-default-ca --server letsencrypt \
        --home "${ACME_HOME}" || die "acme.sh 设置默认 CA 失败。"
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
    export DEBIAN_FRONTEND=noninteractive
    apt_update_once
    if needs_nginx; then
        with_progress "apt 安装依赖" \
            apt-get install -y -qq nginx libnginx-mod-stream curl ca-certificates \
            openssl jq tar iproute2 logrotate >/dev/null \
            || die "apt 安装依赖失败，检查网络/软件源后重试。"
        if [ "${nginx_preexisting}" -eq 0 ]; then
            CFG_NGINX_BY_US=1
            systemctl stop nginx.service >/dev/null 2>&1 \
                || die "停用系统 nginx.service 失败（本脚本 apt 装的 nginx 不应自启占端口），已停止，请手动 systemctl stop nginx 后重试。"
            systemctl disable nginx.service >/dev/null 2>&1 \
                || die "禁用系统 nginx.service 开机自启失败，已停止，请手动 systemctl disable nginx 后重试。"
        fi
        nginx_stream_module_line >/dev/null \
            || die "nginx stream 模块不可用（libnginx-mod-stream 未正确安装），已停止。"
    else
        with_progress "apt 安装依赖" \
            apt-get install -y -qq curl ca-certificates openssl jq tar iproute2 \
            logrotate >/dev/null \
            || die "apt 安装依赖失败，检查网络/软件源后重试。"
    fi
}

check_install_ports_error() {
    # 确认汇总前查占用（不 die，交互可返回修改端口）。
    local err=""
    err="$(port_model_error)" || { printf '%s' "${err}"; return 1; }
    if needs_nginx; then
        err="$(port_free_error "${CFG_PORT}" tcp "nginx SNI 分流")" \
            || { printf '%s' "${err}"; return 1; }
        if feature_enabled reality; then
            err="$(port_free_error "${INTERNAL_REALITY_PORT}" tcp "Reality 内部入站")" \
                || { printf '%s' "${err}"; return 1; }
        fi
        err="$(port_free_error "${INTERNAL_HTTPS_PORT}" tcp "内部 HTTPS（伪装站/CDN）")" \
            || { printf '%s' "${err}"; return 1; }
        if feature_enabled cdn; then
            err="$(port_free_error "${INTERNAL_CDN_WS_PORT}" tcp "CDN WS 内部入站")" \
                || { printf '%s' "${err}"; return 1; }
        fi
    elif feature_enabled reality; then
        # 一档 Reality 直听主端口，占用须在确认前查。
        err="$(port_free_error "${CFG_PORT}" tcp "Reality 入站")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled anytls; then
        err="$(port_free_error "${CFG_ANYTLS_PORT}" tcp "AnyTLS 入站")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled hy2 || { feature_enabled tunnel && feature_enabled camo; }; then
        err="$(port_free_error "${INTERNAL_HTTP_PORT}" tcp "内部伪装站（Hy2 masquerade/Tunnel 回落）")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled hy2; then
        err="$(port_free_error "${CFG_PORT}" udp "Hysteria2")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled cdn && [ "${CFG_CDN_ORIGIN_PORT}" != "${CFG_PORT}" ]; then
        err="$(port_free_error "${CFG_CDN_ORIGIN_PORT}" tcp "CDN 回源")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled camo; then
        err="$(port_free_error "${HTTP_PORT}" tcp "80 跳转")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    if feature_enabled ss2022 && [ -n "${CFG_SS_PORT}" ]; then
        err="$(port_free_error "${CFG_SS_PORT}" tcp "SS2022 入站")" \
            || { printf '%s' "${err}"; return 1; }
        err="$(port_free_error "${CFG_SS_PORT}" udp "SS2022 入站")" \
            || { printf '%s' "${err}"; return 1; }
    fi
    return 0
}

check_install_ports() {
    local err=""
    err="$(check_install_ports_error)" || die "${err}"
}

prepare_secrets() {
    # $1: sing-box 二进制路径（生成 Reality 密钥用）
    ensure_anytls_padding
    feature_enabled hy2 && ensure_hy2_obfs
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
    if feature_enabled tunnel && [ -z "${CFG_TUNNEL_PATH}" ]; then
        CFG_TUNNEL_PATH="/$(openssl rand -hex 16)"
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
        otype="$(validate_outbound_json "${file}")" \
            || die "出站 ${name} 校验失败，已取消安装。"
        if ! outbound_preadd_check "${file}" "${name}"; then
            log "已跳过出站 ${name}（真连测试不通，用户取消添加）。"
            continue
        fi
        # 残留孤儿凭据不复活：全新安装的出站凭据全新生成
        rm -f "${CREDENTIALS_DIR}/${name}.json" \
            "${CREDENTIALS_DIR}/${name}.json.tmp" \
            "${OUTBOUNDS_DIR}/${name}.json.tmp" \
            || die "清理出站 ${name} 孤儿凭据失败，已取消安装。"
        jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/ob-${name}.json" \
            || die "生成出站 ${name} 文件失败，已取消安装。"
        install -m 0600 "${TMP_DIR}/ob-${name}.json" "${OUTBOUNDS_DIR}/${name}.json" \
            || die "写入出站 ${name} 文件失败，已取消安装。"
        local normalized_bindings
        normalized_bindings="$(normalize_bindings "${bindings}")" \
            || die "绑定协议不合法，已取消。"
        gen_credentials "${name}" "${normalized_bindings}" \
            || die "生成出站 ${name} 凭据失败，已取消安装。"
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
        local existing
        for existing in "${PENDING_OUTBOUND_NAMES[@]:-}"; do
            [ "${existing}" = "${name}" ] \
                && die "--outbound 出站名重复: ${name}（同名后者会覆盖前者，已拒绝；请改名或只留一条）。"
        done
        [ -r "${file}" ] || die "读不到出站文件: ${file}"
        PENDING_OUTBOUND_NAMES+=("${name}")
        PENDING_OUTBOUND_FILES+=("${file}")
        PENDING_OUTBOUND_BINDINGS+=("${bindings}")
    done
}

# ---------- 交互输入 ----------

prompt_token_and_zones() {
    # 输入 CF API：验证 -> 列域名。二/三档（CDN/Tunnel/
    # AnyTLS/Hy2）才问；Token 无效或无可用域名明确提示。
    # 返回: 0 成功, 2 取消
    # （0/EOF/拒绝继续/重试超限），调用方按取消普通返回，不 die。
    local attempt=0
    while [ "${attempt}" -lt 3 ]; do
        attempt=$((attempt + 1))
        local token=""
        printf 'Cloudflare API Token（隐藏输入，0 返回）: '
        if ! prompt_read token silent; then
            printf '\n\n已取消。\n\n'
            return 2
        fi
        token="$(strip_outer_quotes "$(strip_all_whitespace "${token}")")"
        if [ -z "${token}" ]; then
            warn "所选协议需要 Cloudflare 域名：请输入 Cloudflare API Token（0 返回，无法继续安装）。"
            continue
        fi
        if [ "${token}" = "0" ]; then
            CFG_TOKEN=""
            return 2
        fi
        if ! validate_cf_token "${token}"; then
            warn "Token 含非法字符（只允许字母/数字/._~-），请检查是否复制完整。"
            continue
        fi
        CFG_TOKEN="${token}"
        local fail_reason="" vrc=0
        cf_verify_and_list_zones || vrc=$?
        if [ "${vrc}" -eq 1 ]; then
            fail_reason="Cloudflare API Token 无效（或过期/缺 Zone Read 权限），所选协议需要 Cloudflare 域名，无法继续安装。"
        elif [ "${vrc}" -eq 2 ]; then
            fail_reason="列出域名失败：Token 可能缺 Zone Read 权限，无法继续安装。"
        elif [ "$(printf '%s' "${CF_ZONES_JSON}" | jq 'length')" = "0" ]; then
            fail_reason="该 Token 下没有可用域名，所选协议需要 Cloudflare 域名，无法继续安装：请先把域名托管到 Cloudflare 并给 Token Zone Read 权限。"
        else
            return 0
        fi
        warn "${fail_reason}"
        local yn=0
        ask_yes_no "继续尝试？" y || yn=$?
        [ "${yn}" -eq 0 ] || return 2
    done
    warn "Token 验证重试超过 3 次。"
    return 2
}

choose_zone() {
    # $1: 用途说明, $2: 当前已选（回车保留，可空）。输出选中的 zone 名；
    # 0/EOF 返回 1（取消），不无限刷屏。
    local count i name
    count="$(printf '%s' "${CF_ZONES_JSON}" | jq 'length')"
    if [ "${count}" = "1" ]; then
        name="$(printf '%s' "${CF_ZONES_JSON}" | jq -r '.[0].name')"
        log "可用域名只有一个，自动选用: ${name}" >&2
        printf '%s' "${name}"
        return 0
    fi
    local zone_labels=() zone_default='0'
    i=0
    while IFS= read -r name; do
        i=$((i + 1))
        zone_labels+=("${i}) ${name}")
        [ "${name}" = "${2:-}" ] && zone_default="${i}"
    done <<EOF
$(printf '%s' "${CF_ZONES_JSON}" | jq -r '.[].name')
EOF
    zone_labels+=('0) 返回')
    local choice="" zone_prompt='输入编号: '
    [ -n "${2:-}" ] && zone_prompt="输入编号（回车=$2）: "
    while :; do
        menu_choose "选择$1主域名:" "${zone_default}" '返回' \
            "${zone_prompt}" "${zone_labels[@]}" || return 1
        choice="${MENU_CHOICE}"
        case "${choice}" in
            '')
                if [ -n "${2:-}" ]; then
                    printf '%s' "$2"
                    return 0
                fi
                printf '请输入 1-%s 的编号（0 返回）。\n\n' "${count}" >&2 ;;
            0) return 1 ;;
            *[!0-9]*) printf '请输入 1-%s 的编号（0 返回）。\n\n' "${count}" >&2 ;;
            *)
                if [ "${choice}" -ge 1 ] && [ "${choice}" -le "${count}" ]; then
                    printf '%s' "${CF_ZONES_JSON}" \
                        | jq -r --argjson i "$((10#${choice} - 1))" '.[$i].name'
                    return 0
                fi
                printf '请输入 1-%s 的编号（0 返回）。\n\n' "${count}" >&2 ;;
        esac
    done
}

prompt_zones() {
    # 选主域名（不再问是否用不同域名）：先伪装主域名，再
    # CDN 主域名（默认同伪装主域名，回车保留）。只选实际
    # 用到的；取消返回 1。
    if feature_enabled camo; then
        CFG_CAMO_ZONE="$(choose_zone "伪装站 " "${CFG_CAMO_ZONE}")" || return 1
    fi
    if feature_enabled cdn; then
        CFG_ZONE="$(choose_zone "CDN " "${CFG_ZONE:-${CFG_CAMO_ZONE}}")" || return 1
    elif feature_enabled tunnel && ! feature_enabled camo; then
        # tunnel-only：选隧道主域名作主域名（不建伪装站）。
        CFG_TUNNEL_ZONE="$(choose_zone "Tunnel " "${CFG_TUNNEL_ZONE:-${CFG_ZONE}}")" || return 1
        CFG_ZONE="${CFG_TUNNEL_ZONE}"
    elif [ -n "${CFG_CAMO_ZONE}" ]; then
        CFG_ZONE="${CFG_CAMO_ZONE}"
    fi
    if feature_enabled camo; then
        [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
    fi
    if [ -n "${CFG_CAMO_ZONE}" ] && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]; then
        CFG_SEPARATE_CAMO_ZONE=1
    else
        CFG_SEPARATE_CAMO_ZONE=0
    fi
    CFG_ZONE_ID=""; CFG_CAMO_ZONE_ID=""
    return 0
}

probe_selected_zones_or_retry() {
    # 探针所选 zone；必需权限缺失时指出缺哪项并问继续 y/n（上限 3 次）。
    # 取消返回 1。换 Token/zone 后清派生域名与 zone id 重新派生。
    local attempt=0 need_origin=0
    feature_enabled cdn && need_origin=1
    while [ "${attempt}" -lt 3 ]; do
        attempt=$((attempt + 1))
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
            warn "主域名 ${CFG_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}"
            local yn=0
            ask_yes_no "继续？（y=改好权限后重新判断或换 Token；n=返回不留文件）" n || yn=$?
            [ "${yn}" -eq 0 ] || return 1
            local choice=""
            menu_choose '' '0' '返回' '选择: ' \
                '1) 已改好权限，重新判断' '2) 重新输入 Token' \
                '0) 返回' || return 1
            choice="${MENU_CHOICE}"
            case "${choice}" in
                2)
                    local trc=0
                    prompt_token_and_zones || trc=$?
                    [ "${trc}" -eq 0 ] || return 1
                    # 换 Token 后旧 zone/派生域名全部作废，重新选并派生
                    CFG_ZONE=""; CFG_CAMO_ZONE=""
                    CFG_CDN_DOMAIN=""; CFG_CAMO_DOMAIN=""
                    CFG_TUNNEL_DOMAIN=""; CFG_TUNNEL_ZONE=""; CFG_CF_ACCOUNT_ID=""
                    CFG_ZONE_ID=""; CFG_CAMO_ZONE_ID=""; CFG_TUNNEL_ZONE_ID=""
                    prompt_zones || return 1
                    derive_domains
                    ;;
                0) return 1 ;;
            esac
            continue
        fi
        [ -n "${CF_OPTIONAL_MISSING}" ] \
            && warn "可选权限缺失（不阻断）: ${CF_OPTIONAL_MISSING}"
        if separate_camo_zone; then
            CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
            if ! cf_probe_zone "${CFG_CAMO_ZONE_ID}" 0; then
                warn "伪装主域名 ${CFG_CAMO_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}"
                local yn2=0
                ask_yes_no "继续？（改好权限后重新判断）" n || yn2=$?
                [ "${yn2}" -eq 0 ] || return 1
                continue
            fi
        fi
        if feature_enabled tunnel; then
            [ -n "${CFG_TUNNEL_ZONE}" ] || CFG_TUNNEL_ZONE="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
            CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
            if [ "${CFG_TUNNEL_ZONE}" != "${CFG_ZONE}" ] \
                && [ "${CFG_TUNNEL_ZONE}" != "${CFG_CAMO_ZONE}" ]; then
                if ! cf_probe_zone "${CFG_TUNNEL_ZONE_ID}" 0; then
                    warn "Tunnel 主域名 ${CFG_TUNNEL_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}"
                    local yn3=0
                    ask_yes_no "继续？（改好权限后重新判断）" n || yn3=$?
                    [ "${yn3}" -eq 0 ] || return 1
                    continue
                fi
            fi
            CFG_CF_ACCOUNT_ID="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE}" || true)"
            if [ -z "${CFG_CF_ACCOUNT_ID}" ] \
                || ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
                warn "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit（账户 → Cloudflare Tunnel → 编辑）}"
                local yn4=0
                ask_yes_no "继续？（改好权限后重新判断）" n || yn4=$?
                [ "${yn4}" -eq 0 ] || return 1
                continue
            fi
        fi
        return 0
    done
    warn "权限判断重试超过 3 次。"
    return 1
}

prompt_features_interactive() {
    if checkbox_available; then
        local feat_labels=(
            'reality  Reality（免域名；内层 VLESS/AnyTLS 可选，SNI 用你输入的域名，不扫描）'
            'anytls   AnyTLS（需域名+伪装站，正规证书）'
            'hy2      Hysteria2（需域名+伪装站，UDP，正规证书，混淆默认 gecko）'
            'cdn      VLESS+WS 套 Cloudflare CDN 回源（需域名，不建伪装站）'
            'tunnel   VLESS+WS 经 Cloudflare Tunnel（需域名，不建伪装站；选了才装 cloudflared/建隧道）'
            'ss2022   SS2022 入站（免域名，也可作中转入站）'
        )
        local feat_names=("${PROTOCOL_FEATURE_LIST[@]}")
        local preselected="" fi2
        for fi2 in "${!feat_names[@]}"; do
            case ",${CFG_FEATURES}," in
                *",${feat_names[${fi2}]},"*)
                    preselected="${preselected:+${preselected} }$((fi2 + 1))" ;;
            esac
        done
        while :; do
            checkbox_select \
                '选择要安装的节点协议（至少选一个；按最高档决定要不要域名/伪装站，混合勾选按最高档）:' \
                '返回' "${preselected}" "${feat_labels[@]}" || return 1
            if [ -z "${CHECKBOX_RESULT}" ]; then
                printf '至少选一个节点协议，请重新选择。\n\n' >&2
                preselected=""
                continue
            fi
            local picked2="" num2
            for num2 in ${CHECKBOX_RESULT}; do
                picked2="${picked2:+${picked2},}${feat_names[$((num2 - 1))]}"
            done
            CFG_FEATURES="$(normalize_install_features "${picked2}")"
            return 0
        done
    fi
    while :; do
        cat <<'EOF'
选择要安装的节点协议（可多选，逗号或空格分隔；默认一个都不选；按最高档决定要不要域名/伪装站，混合勾选按最高档）:

  1) reality  Reality（免域名；内层 VLESS/AnyTLS 可选，SNI 用你输入的域名，不扫描）

  2) anytls   AnyTLS（需域名+伪装站，正规证书）

  3) hy2      Hysteria2（需域名+伪装站，UDP，正规证书，混淆默认 gecko）

  4) cdn      VLESS+WS 套 Cloudflare CDN 回源（需域名，不建伪装站）

  5) tunnel   VLESS+WS 经 Cloudflare Tunnel（需域名，不建伪装站；选了才装 cloudflared/建隧道）

  6) ss2022   SS2022 入站（免域名，也可作中转入站）

  0) 返回

EOF
        local answer="" picked="" token
        if [ -n "${CFG_FEATURES}" ]; then
            printf '输入编号（如 1 2 3；回车保留当前 %s）: ' "${CFG_FEATURES}"
        else
            printf '输入编号（如 1 2 3）: '
        fi
        prompt_read answer || return 1
        answer="$(normalize_selection_separators "${answer}")"
        case "$(printf '%s' "${answer}" | tr -d '[:space:],')" in
            0) return 1 ;;
            '')
                if [ -n "${CFG_FEATURES}" ]; then
                    return 0
                fi
                printf '至少选一个节点协议，请重新选择。\n\n'
                continue ;;
        esac
        local bad_token=""
        for token in $(printf '%s' "${answer}" | tr ',' ' '); do
            token="$(printf '%s' "${token}" | tr 'A-Z' 'a-z')"
            case "${token}" in
                1|reality) picked="${picked:+${picked},}reality" ;;
                2|anytls) picked="${picked:+${picked},}anytls" ;;
                3|hy2) picked="${picked:+${picked},}hy2" ;;
                4|cdn) picked="${picked:+${picked},}cdn" ;;
                5|tunnel) picked="${picked:+${picked},}tunnel" ;;
                6|ss2022) picked="${picked:+${picked},}ss2022" ;;
                *) bad_token="${bad_token:+${bad_token} }${token}" ;;
            esac
        done
        if [ -n "${bad_token}" ]; then
            # 混入未知编号整组作废重问，不带着半组选择继续。
            printf '不认识的选项: %s。本组选择已作废，请重新输入全部编号。\n\n' "${bad_token}"
            continue
        fi
        if [ -z "${picked}" ]; then
            printf '至少选一个节点协议，请重新选择。\n\n'
            continue
        fi
        CFG_FEATURES="$(normalize_install_features "${picked}")"
        local has_proto=0 f
        for f in ${PROTOCOL_FEATURES}; do
            feature_enabled "${f}" && has_proto=1
        done
        if [ "${has_proto}" -ne 1 ]; then
            printf '至少选一个节点协议，请重新选择。\n\n'
            continue
        fi
        return 0
    done
}

prompt_prefix() {
    # $1 用途, $2 主域名, $3 默认前缀。输出前缀；0/EOF 返回 1。
    local answer=""
    while :; do
        printf '%s名称前缀（只输前缀，回车=%s，完整域名为 %s；@ 表示主域名本身，0 返回）: ' \
            "$1" "$3" "<前缀>.$2" >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="$3"
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            printf '%s' "${answer}"
            return 0
        fi
        printf '前缀不合法（字母/数字/连字符/点），请重输。\n\n' >&2
    done
}

random_cdn_prefix() {
    # $1 主域名。生成随机 CDN 前缀（cdn+8位十六进制，符合
    # 域名规则），与本机已存在域名（伪装/CDN/Reality）比对，
    # 冲突重生成（上限 20 次）。
    local zone="$1" cand domain i
    for i in $(seq 1 20); do
        cand="cdn$(openssl rand -hex 4)"
        domain="$(join_domain "${cand}" "${zone}")"
        case "${domain}" in
            "${CFG_CAMO_DOMAIN:-}"|"${CFG_CDN_DOMAIN:-}"|"${CFG_TUNNEL_DOMAIN:-}"|"${CFG_REALITY_TARGET:-}") continue ;;
        esac
        validate_prefix "${cand}" || continue
        printf '%s' "${cand}"
        return 0
    done
    printf 'cdn%s' "$(openssl rand -hex 6)"
}

prompt_cdn_prefix() {
    # $1 主域名。回车采用随机名（提示体现），也可自输；0 返回。
    local zone="$1" default answer=""
    default="$(random_cdn_prefix "${zone}")"
    while :; do
        printf 'CDN 名称前缀（只输前缀，回车=随机 %s，完整域名为 %s.%s；@ 表示主域名本身，0 返回）: ' \
            "${default}" "${default}" "${zone}" >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="${default}"
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            printf '%s' "${answer}"
            return 0
        fi
        printf '前缀不合法（字母/数字/连字符/点），请重输。\n\n' >&2
    done
}

prompt_camo_prefix() {
    # $1 伪装主域名。先抽取/确定伪装公司（存入 CFG_CAMO_* 待用状态，
    # 随安装 write_env_file 持久化），前缀默认公司名首词小写。
    # 直接写 CFG_CAMO_PREFIX（不用命令替换，避免子 shell 丢公司名）；
    # 用户改前缀不影响公司名。
    ensure_camo_identity
    local zone="$1" default answer="" preset="${CFG_CAMO_PREFIX:-}"
    local was_auto="${CAMO_PREFIX_AUTO:-0}"
    default="${preset:-$(camo_company_prefix)}"
    while :; do
        printf '伪装站公司 %s，伪装域名名字（回车=%s，完整域名 %s.%s；@ 表示主域名本身，0 返回）或输入自定义: ' \
            "${CFG_CAMO_COMPANY}" "${default}" "${default}" "${zone:-<主域名>}" >&2
        prompt_read answer || return 1
        [ "${answer}" = "0" ] && return 1
        if [ -z "${answer}" ]; then
            answer="${default}"
            # 回车采用自动生成的前缀：撞已用域名时自动重抽；
            # 已有手动前缀回车保持手动（汇总页返回修改不误判）。
            if [ -z "${preset}" ] || [ "${was_auto}" -eq 1 ]; then
                CAMO_PREFIX_AUTO=1
            else
                CAMO_PREFIX_AUTO=0
            fi
        else
            # 手动输入的前缀撞域名进冲突菜单，不擅自改。
            CAMO_PREFIX_AUTO=0
        fi
        answer="$(normalize_domain "${answer}")"
        if validate_prefix "${answer}"; then
            CFG_CAMO_PREFIX="${answer}"
            return 0
        fi
        printf '前缀不合法（小写字母/数字/连字符/点），请重输。\n\n' >&2
    done
}

prompt_bindings() {
    # $1: 出站名。问绑定已建的哪些入站协议（编号或协议名，单选/多选；
    # all=全部；直接回车 / none = 不绑定，仅存储出站，之后再绑才生成节点）。
    local answer="" picked="" token
    local protos=() proto
    for proto in $(enabled_protocols); do
        protos+=("${proto}")
    done
    if checkbox_available && [ "${#protos[@]}" -gt 0 ]; then
        # 已有出站预勾当前绑定（改绑定时回车=保持）；新出站不预勾。
        local preselected="" bi current_bindings=""
        if [ -f "${OUTBOUNDS_DIR}/$1.json" ]; then
            current_bindings="$(outbound_bindings_stored "$1")"
        fi
        for bi in "${!protos[@]}"; do
            case ",${current_bindings}," in
                *",${protos[${bi}]},"*)
                    preselected="${preselected:+${preselected} }$((bi + 1))" ;;
            esac
        done
        checkbox_select \
            "出站 $1 绑定哪条入站？（勾选要绑定的；全部取消=不绑定，仅存储这条出站）:" \
            '取消' "${preselected}" "${protos[@]}" || return 1
        if [ -z "${CHECKBOX_RESULT}" ]; then
            printf 'none'
            return 0
        fi
        local sel_count=0 num
        for num in ${CHECKBOX_RESULT}; do
            sel_count=$((sel_count + 1))
            picked="${picked:+${picked},}${protos[$((num - 1))]}"
        done
        if [ "${sel_count}" -eq "${#protos[@]}" ]; then
            printf 'all'
        else
            printf '%s' "${picked}"
        fi
        return 0
    fi
    printf '出站 %s 绑定哪条入站？（单选或多选，编号或协议名，逗号或空格分隔；all=全部已启用协议；直接回车=不绑定，仅存储这条出站）\n\n' "$1" >&2
    local i
    for i in "${!protos[@]}"; do
        printf '  %d) %s\n\n' "$((i + 1))" "${protos[${i}]}" >&2
    done
    while :; do
        printf '输入编号或协议名（如 1 2 或 reality,anytls；回车不绑定，0 取消这条出站）: ' >&2
        prompt_read answer || return 1
        answer="$(normalize_selection_separators "${answer}")"
        [ "$(printf '%s' "${answer}" | tr -d '[:space:]')" = "0" ] && return 1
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
                                printf '协议 %s 未启用，不能绑定。\n\n' "${token}" >&2
                            fi ;;
                        *)
                            ok=0
                            printf '不认识的选项: %s\n\n' "${token}" >&2 ;;
                    esac ;;
                *)
                    if [ "${token}" -ge 1 ] && [ "${token}" -le "${#protos[@]}" ]; then
                        proto="${protos[$((10#${token} - 1))]}"
                        case ",${picked}," in
                            *",${proto},"*) ;;
                            *) picked="${picked:+${picked},}${proto}" ;;
                        esac
                    else
                        ok=0
                        printf '编号 %s 超出范围（1-%s）。\n\n' \
                            "${token}" "${#protos[@]}" >&2
                    fi ;;
            esac
        done
        if [ "${ok}" -eq 1 ] && [ -n "${picked}" ]; then
            printf '%s' "${picked}"
            return 0
        fi
        invalid_input '请重新输入（或直接回车不绑定）。' >&2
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
        printf '节点链接（ss/socks/http/vless/vmess/trojan/hy2/tuic/anytls，如 ss://、vless://、hy2://）、裸格式代理（IP:端口:用户:密码 / 用户:密码@IP:端口 / IP:端口，自动探测 socks5/http）或 outbound JSON 文件路径；直接粘贴 JSON 以 { 开头；回车/0 跳过这条: ' >&2
        prompt_read input || return 1
        case "${input}" in
            '{'*) ;;
            *'://'*|*'@'*|*':'*) input="$(strip_all_whitespace "${input}")" ;;
        esac
        if [ -z "${input}" ] || [ "${input}" = "0" ]; then
            return 1
        fi
        suggested=""
        case "${input}" in
            '{'*)
                file="${TMP_DIR}/prompt-outbound-$$-${PROMPT_OB_SEQ}.json"
                if ! printf '%s\n' "${input}" > "${file}"; then
                    printf '写入临时文件失败，请重输（或回车跳过这条）。\n\n' >&2
                    continue
                fi
                # 单行不完整时继续读到空行（多行粘贴）
                if ! jq -e . "${file}" >/dev/null 2>&1; then
                    printf '继续粘贴 JSON（空行结束）:\n' >&2
                    local line
                    while IFS= read -r line; do
                        [ -n "${line}" ] || break
                        printf '%s\n' "${line}" >> "${file}" || break
                    done
                fi
                ;;
            *://*)
                file="${TMP_DIR}/prompt-outbound-$$-${PROMPT_OB_SEQ}.json"
                if ! parse_outbound_link "${input}" "${file}"; then
                    printf '链接解析失败，请重输（或回车跳过这条）。\n\n' >&2
                    continue
                fi
                suggested="${LINK_OUTBOUND_NAME}"
                ;;
            *)
                if [ -r "${input}" ]; then
                    file="${input}"
                else
                    # 裸格式代理（无 scheme）：真连探测 socks5/http。
                    # 失败不回显输入（内含密码）。
                    file="${TMP_DIR}/prompt-outbound-$$-${PROMPT_OB_SEQ}.json"
                    if ! parse_outbound_link "${input}" "${file}"; then
                        printf '解析失败，请重输（或回车跳过这条）。\n\n' >&2
                        continue
                    fi
                    suggested="${LINK_OUTBOUND_NAME}"
                fi
                ;;
        esac
        # 不捕获 stderr：危险字段清单与 y/n 确认必须直达终端
        # 让用户看清再确认；type 经全局变量回传，stdout 丢弃。
        # 校验失败原因已由 validate_outbound_json 写 stderr。
        if ! validate_outbound_json "${file}" >/dev/null; then
            printf '请重输（或回车跳过这条）。\n\n' >&2
            continue
        fi
        otype="${VALIDATED_OUTBOUND_TYPE}"
        # 定出站名：固定名 > 链接 #名称清洗结果 > 自动 relay-N，均可改。
        if [ -n "${fixed_name}" ]; then
            PROMPT_OB_NAME="${fixed_name}"
        else
            [ -n "${suggested}" ] || suggested="$(auto_outbound_name)"
            local name=""
            while :; do
                printf '出站名（回车=%s，0 取消这条）: ' "${suggested}" >&2
                prompt_read name || return 1
                [ "${name}" = "0" ] && return 1
                [ -n "${name}" ] || name="${suggested}"
                if ! validate_outbound_name "${name}"; then
                    printf '出站名不合法（1-32 位字母/数字/连字符/下划线，不能是 direct），请改名。\n\n' >&2
                    continue
                fi
                if outbound_name_taken "${name}"; then
                    printf '出站名 %s 已存在，请改名。\n\n' "${name}" >&2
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
    local yn=0
    ask_yes_no "是否有自定义出站（中转）？（没有则全部 direct 出站）" n || yn=$?
    if [ "${yn}" -eq 2 ]; then
        return 1
    fi
    if [ "${yn}" -ne 0 ]; then
        log "无自定义出站，全部节点 direct 出站（装好后可在修改菜单添加）。"
        return 0
    fi
    while :; do
        if prompt_one_outbound; then
            local name="${PROMPT_OB_NAME}" file="${PROMPT_OB_FILE}"
            local otype="${PROMPT_OB_TYPE}" bindings=""
            if ! outbound_preadd_check "${file}" "${name}"; then
                ask_yes_no "再添加一条自定义出站？" n || break
                continue
            fi
            if ! bindings="$(prompt_bindings "${name}")"; then
                log "已取消这条出站。"
                bindings=""
                ask_yes_no "再添加一条自定义出站？" n || break
                continue
            fi
            PENDING_OUTBOUND_NAMES+=("${name}")
            PENDING_OUTBOUND_FILES+=("${file}")
            PENDING_OUTBOUND_BINDINGS+=("${bindings}")
            log "已记录出站 ${name}（${otype}，绑定 $([ "${bindings}" = "none" ] && printf '未绑定（仅存储）' || printf '%s' "${bindings}")；$(outbound_udp_note "${otype}")）"
        else
            log "已跳过这条出站。"
        fi
        local yn2=0
        ask_yes_no "再添加一条自定义出站？" n || yn2=$?
        [ "${yn2}" -eq 0 ] || break
    done
    return 0
}

INSTALL_FEATURES_PRESET=0
INSTALL_WARP_PRESET=0

apply_cli_install_defaults() {
    # 终端只给 --port 等参数（没给 --with）时带入交互默认值，
    # 不再进交互后把参数默默忽略。--with 给定则协议预选。
    INSTALL_FEATURES_PRESET=0
    INSTALL_WARP_PRESET=0
    [ -n "${CLI_PORT}" ] && CFG_PORT="$(normalize_port "${CLI_PORT}")"
    if [ -n "${CLI_REALITY_INNER}" ]; then
        case "$(printf '%s' "${CLI_REALITY_INNER}" | tr 'A-Z' 'a-z')" in
            vless|anytls)
                CFG_REALITY_INNER="$(printf '%s' "${CLI_REALITY_INNER}" | tr 'A-Z' 'a-z')" ;;
            *) die "REALITY_INNER 不合法: ${CLI_REALITY_INNER}（可选 vless/anytls，默认 vless）。" ;;
        esac
    fi
    if [ -n "${CLI_ANYTLS_PORT}" ]; then
        case "$(printf '%s' "${CLI_ANYTLS_PORT}" | tr 'A-Z' 'a-z')" in
            random) CFG_ANYTLS_PORT="" ;;
            *) CFG_ANYTLS_PORT="$(normalize_port "${CLI_ANYTLS_PORT}")" ;;
        esac
    fi
    if [ "${CLI_NODE_NAME_PREFIX_SET}" -eq 1 ]; then
        CFG_NODE_NAME_PREFIX_SET=1
        if node_name_prefix_pure_separators "${CLI_NODE_NAME_PREFIX}"; then
            die "NODE_NAME_PREFIX 不合法: ${CLI_NODE_NAME_PREFIX}（纯分隔符不算前缀；无前缀请用 none）"
        fi
        case "$(printf '%s' "${CLI_NODE_NAME_PREFIX}" | tr 'A-Z' 'a-z')" in
            none|'') CFG_NODE_NAME_PREFIX="" ;;
            *) CFG_NODE_NAME_PREFIX="$(normalize_node_name_prefix "${CLI_NODE_NAME_PREFIX}")" ;;
        esac
        # 交互安装同样校验（此前只查纯分隔符，非法字符/超长
        # 前缀绕过校验直达节点名，与非交互/load_input 不一致）
        valid_node_name_prefix "${CFG_NODE_NAME_PREFIX}" \
            || die "NODE_NAME_PREFIX 不合法: ${CLI_NODE_NAME_PREFIX}（字母/数字/连字符/下划线、至多 32 位，可带国旗 emoji 前缀；无前缀请用 none）"
    fi
    if [ -n "${WITH_FEATURES}" ]; then
        local normalized=""
        if normalized="$(normalize_install_features "${WITH_FEATURES}" 2>/dev/null)" \
            && (validate_feature_selection "${normalized}") 2>/dev/null; then
            CFG_FEATURES="${normalized}"
            INSTALL_FEATURES_PRESET=1
        else
            warn "--with ${WITH_FEATURES} 不合法，请在下面重新选择协议。"
        fi
    fi
    if [ -n "${CLI_WARP_MODE}" ]; then
        local wm
        wm="$(printf '%s' "${CLI_WARP_MODE}" | tr 'A-Z' 'a-z')"
        case "${wm}" in
            off|none|0)
                CFG_WARP_ENABLED=0; INSTALL_WARP_PRESET=1 ;;
            free)
                CFG_WARP_ENABLED=1; CFG_WARP_MODE="${wm}"; CFG_WARP_READY=0
                if [ -n "${CLI_WARP_DOMAINS}" ]; then
                    CFG_WARP_DOMAINS="$(normalize_warp_domains "${CLI_WARP_DOMAINS}" 2>/dev/null || printf '')"
                fi
                if [ -n "${CFG_WARP_DOMAINS}" ]; then
                    INSTALL_WARP_PRESET=1
                    log "WARP 已按命令行参数预设（$(warp_mode_display)，分流域名 ${CFG_WARP_DOMAINS}）。"
                else
                    warn "--warp 给定但缺/非法 --warp-domains，将在下面交互补问 WARP。"
                    CFG_WARP_ENABLED=0; CFG_WARP_MODE=""
                fi
                ;;
            zero-trust|zt|teams|manual)
                warn "--warp ${CLI_WARP_MODE}：该模式已在 v2.6.0 取消，只保留免费临时账号，将在下面交互选择 WARP。" ;;
            *) warn "--warp ${CLI_WARP_MODE} 不合法，将在下面交互选择 WARP。" ;;
        esac
    fi
}

validate_pending_outbounds() {
    # $1=1 时连绑定一起校验（协议已定后）。副作用前预校验出站：
    # 名字/文件/JSON/绑定任一不合法 die 并指出哪条。
    local check_bindings="${1:-0}" i name file bindings seen=" "
    for i in "${!PENDING_OUTBOUND_NAMES[@]}"; do
        case "${seen}" in
            *" ${PENDING_OUTBOUND_NAMES[${i}]} "*)
                die "出站名重复: ${PENDING_OUTBOUND_NAMES[${i}]}（同名后者会覆盖前者，已拒绝；请改名或只留一条）。" ;;
        esac
        seen="${seen}${PENDING_OUTBOUND_NAMES[${i}]} "
        name="${PENDING_OUTBOUND_NAMES[${i}]}"
        file="${PENDING_OUTBOUND_FILES[${i}]}"
        bindings="${PENDING_OUTBOUND_BINDINGS[${i}]}"
        validate_outbound_name "${name}" \
            || die "出站名字不合法: ${name}（不能是 direct）。"
        [ -r "${file}" ] || die "读不到出站文件: ${file}（出站 ${name}）"
        validate_outbound_json "${file}" >/dev/null \
            || die "出站 ${name} 校验失败，已取消。"
        if [ "${check_bindings}" = "1" ]; then
            normalize_bindings "${bindings}" >/dev/null \
                || die "出站 ${name} 绑定协议不合法: ${bindings}（已启用: ${CFG_FEATURES}）。"
        fi
    done
    return 0
}

PROMPT_PORT_VALUE=""
prompt_port_value() {
    # $1 标签, $2 默认值（可空）, $3 占用检查 tcp|udp|both|none,
    # $4=1 允许 random/回车随机。字段级即时校验：格式/内部端口/
    # 占用不合法当场重输；0/EOF 返回 1。结果 PROMPT_PORT_VALUE。
    local label="$1" default="$2" occ="${3:-none}" allow_random="${4:-0}"
    local answer="" err=""
    while :; do
        if [ -n "${default}" ]; then
            printf '%s（回车=%s，0 返回）: ' "${label}" "${default}"
        elif [ "${allow_random}" = "1" ]; then
            printf '%s（回车随机，0 返回）: ' "${label}"
        else
            printf '%s（0 返回）: ' "${label}"
        fi
        prompt_read answer || return 1
        answer="$(strip_all_whitespace "${answer}")"
        [ "${answer}" = "0" ] && return 1
        [ -n "${answer}" ] || answer="${default}"
        if [ -z "${answer}" ] || [ "${answer}" = "random" ]; then
            if [ "${allow_random}" = "1" ]; then
                local random_proto="both"
                case "${occ}" in tcp|udp|both) random_proto="${occ}" ;; esac
                answer="$(pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" "${random_proto}")" || {
                    printf '随机端口多次冲突，请手动输入。\n'
                    continue
                }
            else
                printf '请输入端口。\n\n'
                continue
            fi
        fi
        if ! validate_port "${answer}"; then
            printf '端口不合法: %s（应为 1-65535），请重输。\n\n' "${answer}"
            continue
        fi
        answer="$(normalize_port "${answer}")"
        if is_internal_port "${answer}"; then
            printf '端口 %s 与脚本内部端口冲突，请换一个。\n' "${answer}"
            continue
        fi
        err=""
        case "${occ}" in
            tcp) err="$(port_free_error "${answer}" tcp "${label}")" || true ;;
            udp) err="$(port_free_error "${answer}" udp "${label}")" || true ;;
            both)
                err="$(port_free_error "${answer}" tcp "${label}")" || true
                [ -n "${err}" ] \
                    || err="$(port_free_error "${answer}" udp "${label}")" || true
                ;;
        esac
        # CDN 回源与主端口相同是共用 nginx 监听，占用的是自家主端口时放行
        if [ -n "${err}" ] && [ "${label#CDN 回源端口}" != "${label}" ] \
            && [ "${answer}" = "$(normalize_port "${CFG_PORT}")" ]; then
            err=""
        fi
        if [ -n "${err}" ]; then
            printf '%s 请换一个端口。\n' "${err}"
            continue
        fi
        PROMPT_PORT_VALUE="${answer}"
        return 0
    done
}

collect_install_ports() {
    # 只问实际用到的端口：纯 SS2022 不问主端口，纯 Reality 不问
    # AnyTLS/SS 等。全部问完做统一模型校验，冲突回头重问。
    while :; do
        if main_port_in_use; then
            local occ="none"
            { needs_nginx || feature_enabled reality; } && occ="tcp"
            feature_enabled hy2 && [ "${occ}" = "none" ] && occ="udp"
            prompt_port_value "主端口（Reality/伪装站/CDN/Hy2 UDP）" \
                "${CFG_PORT}" "${occ}" 0 || return 1
            CFG_PORT="${PROMPT_PORT_VALUE}"
            if feature_enabled hy2 && needs_nginx; then
                local herr=""
                herr="$(port_free_error "${CFG_PORT}" udp "Hysteria2")" || true
                if [ -n "${herr}" ]; then
                    printf '%s 请换主端口。\n' "${herr}"
                    continue
                fi
            fi
        fi
        if feature_enabled cdn && [ -z "${CFG_CDN_ORIGIN_PORT}" ] \
            && [ -n "${CLI_CDN_ORIGIN_PORT}" ]; then
            # 先定 CDN 回源显式值，AnyTLS 随机选端口时才能避开它。
            CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${CLI_CDN_ORIGIN_PORT}" 2>/dev/null || printf '')"
        fi
        if feature_enabled anytls; then
            if [ -z "${CFG_ANYTLS_PORT}" ]; then
                CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "")" || return 1
            fi
            prompt_port_value "AnyTLS 独立端口（默认随机高位，可自定）" \
                "${CFG_ANYTLS_PORT}" tcp 1 || return 1
            CFG_ANYTLS_PORT="${PROMPT_PORT_VALUE}"
        fi
        if feature_enabled cdn; then
            local cdn_default="${CFG_CDN_ORIGIN_PORT}"
            if [ -n "${CLI_CDN_ORIGIN_PORT}" ] && [ -z "${cdn_default}" ]; then
                cdn_default="$(resolve_cdn_origin_port "${CLI_CDN_ORIGIN_PORT}" 2>/dev/null || printf '')"
            fi
            prompt_port_value "CDN 回源端口（任意未占用端口）" \
                "${cdn_default}" tcp 1 || return 1
            CFG_CDN_ORIGIN_PORT="${PROMPT_PORT_VALUE}"
        fi
        if feature_enabled ss2022; then
            prompt_port_value "SS2022 端口" "${CFG_SS_PORT}" both 1 \
                || return 1
            CFG_SS_PORT="${PROMPT_PORT_VALUE}"
            while :; do
                printf 'SS2022 只允许哪个入口 IP 连接（回车=%s，0 返回）: ' \
                    "${CFG_SS_ALLOW_IP:-不限制}"
                local ip_answer=""
                prompt_read ip_answer || return 1
                ip_answer="$(strip_all_whitespace "${ip_answer}")"
                [ "${ip_answer}" = "0" ] && return 1
                [ -n "${ip_answer}" ] || ip_answer="${CFG_SS_ALLOW_IP}"
                if [ -z "${ip_answer}" ] || validate_ipv4 "${ip_answer}" \
                    || validate_ipv6 "${ip_answer}"; then
                    CFG_SS_ALLOW_IP="${ip_answer}"
                    break
                fi
                printf '入口 IP 不合法，请重输。\n\n'
            done
        fi
        local merr=""
        if merr="$(port_model_error)"; then
            return 0
        fi
        printf '%s 请重新确认各端口。\n' "${merr}"
    done
}

collect_camo_domain() {
    # 三档先定伪装 TLS（伪装站+nginx）：先查证书备份，
    # $1=auto 时有可用备份明确提醒并一步到位自动设置伪装
    # 域名/主域名/公司名（DNS 同步+复用证书，汇总可改）；
    # $1=ask 时问是否继续用备份域名。改选新域名才问伪装
    # 域名名字（默认公司名前缀）→选伪装主域名。
    # 伪装域名同时用作 AnyTLS/Hy2 的 TLS。
    log "所选协议需域名+伪装站；伪装域名同时用作 AnyTLS/Hy2 的 TLS（SNI 与证书），先定伪装 TLS。"
    local brc=0
    prompt_backup_camo_domain "${1:-ask}" || brc=$?
    if [ "${brc}" -eq 0 ]; then
        derive_domains
        return 0
    fi
    [ "${brc}" -eq 2 ] && return 1
    prompt_camo_prefix "${CFG_CAMO_ZONE}" || return 1
    CFG_CAMO_DOMAIN=""
    CFG_CAMO_ZONE="$(choose_zone "伪装站 " "${CFG_CAMO_ZONE}")" || return 1
    CFG_CAMO_ZONE_ID=""
    if ! feature_enabled cdn; then
        # 未选 CDN 时主域名就是伪装主域名：汇总页返回改伪装
        # 主域名须同步 CFG_ZONE，不能残留旧值误判分主域名。
        CFG_ZONE="${CFG_CAMO_ZONE}"; CFG_ZONE_ID=""
    elif [ -z "${CFG_ZONE}" ]; then
        CFG_ZONE="${CFG_CAMO_ZONE}"
    fi
    derive_domains
    return 0
}

collect_selected_domains() {
    # 选完节点协议后按需收集：选了 CDN 才建 CDN 域名+证书
    # （选 CDN 主域名默认同伪装主域名+前缀回车随机），选了
    # Tunnel 才建隧道域名（随机前缀+主域名可自定、隧道名默认
    # 国家+公司名可自定），不选不建、不留垃圾数据；选了
    # Reality 才问 Reality 域名。
    if ! feature_enabled camo; then
        # 一/二档不建伪装站：汇总页降档后伪装残值清掉，
        # 不落盘、不误判分主域名。
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""; CFG_CAMO_ZONE=""
        CFG_CAMO_ZONE_ID=""; CFG_SEPARATE_CAMO_ZONE=0
        BACKUP_CAMO_REUSE_APPROVED=0
    fi
    if ! feature_enabled cdn; then
        # 汇总页返回修改去掉 CDN / 改伪装主域名后，旧 CDN
        # 域名不得残留干扰冲突校验与落盘清理。主域名只在
        # 有伪装站时回落伪装主域名；tunnel-only 保留隧道
        # 主域名，一档已在 ensure_install_domain_inputs 清空。
        CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=""
        CFG_CDN_RETAINED=0
        if feature_enabled camo; then
            CFG_ZONE="${CFG_CAMO_ZONE}"; CFG_ZONE_ID=""
        fi
    fi
    if ! feature_enabled tunnel; then
        CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""; CFG_TUNNEL_ZONE=""
        CFG_TUNNEL_ZONE_ID=""; CFG_TUNNEL_PATH=""; CFG_TUNNEL_ID=""
        CFG_TUNNEL_NAME=""; CFG_CF_ACCOUNT_ID=""
    fi
    while :; do
        if feature_enabled cdn; then
            CFG_ZONE="$(choose_zone "CDN " "${CFG_ZONE:-${CFG_CAMO_ZONE}}")" || return 1
            CFG_ZONE_ID=""
            if [ -n "${CFG_CDN_PREFIX}" ]; then
                CFG_CDN_PREFIX="$(prompt_prefix "CDN" "${CFG_ZONE}" \
                    "${CFG_CDN_PREFIX}")" || return 1
            else
                CFG_CDN_PREFIX="$(prompt_cdn_prefix "${CFG_ZONE}")" || return 1
            fi
            CFG_CDN_DOMAIN=""
        fi
        if feature_enabled tunnel; then
            CFG_TUNNEL_ZONE="$(choose_zone "Tunnel " "${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}")" || return 1
            CFG_TUNNEL_ZONE_ID=""
            CFG_TUNNEL_PREFIX="$(prompt_tunnel_prefix "${CFG_TUNNEL_ZONE}")" || return 1
            CFG_TUNNEL_DOMAIN=""
            prompt_tunnel_name || return 1
        fi
        [ -n "${CFG_ZONE}" ] || CFG_ZONE="${CFG_CAMO_ZONE:-${CFG_TUNNEL_ZONE}}"
        if feature_enabled camo; then
            [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
        fi
        if [ -n "${CFG_CAMO_ZONE}" ] && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]; then
            CFG_SEPARATE_CAMO_ZONE=1
        else
            CFG_SEPARATE_CAMO_ZONE=0
        fi
        derive_domains
        if feature_enabled cdn && [ -n "${CFG_CAMO_DOMAIN}" ] \
            && [ -n "${CFG_CDN_DOMAIN}" ] \
            && [ "${CFG_CAMO_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; then
            printf '伪装域名与 CDN 域名相同（%s），请改其中一个前缀。\n' \
                "${CFG_CAMO_DOMAIN}"
            CFG_CDN_PREFIX=""
            continue
        fi
        if feature_enabled tunnel && [ -n "${CFG_TUNNEL_DOMAIN}" ] \
            && { [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CAMO_DOMAIN}" ] \
                 || [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; }; then
            printf 'Tunnel 域名与伪装/CDN 域名相同（%s），请改 Tunnel 前缀。\n' \
                "${CFG_TUNNEL_DOMAIN}"
            CFG_TUNNEL_PREFIX=""
            continue
        fi
        break
    done
    if feature_enabled reality; then
        # 防回环校验（域名解析到本机 IP）需要公网 IP：交互
        # 输入阶段先探测并存入 CFG，命中当场重输，而不是拖到
        # 后续 validate_cfg_domains 直接 die 中断安装。存入后
        # 主流程 detect_public_ipv* 直接复用 CFG 值、节点名
        # 前缀自动生成也复用，不重复探测。手动给定不覆盖。
        if [ -z "${CFG_PUBLIC_IPV4:-}" ]; then
            CFG_PUBLIC_IPV4="$(detect_public_ipv4 2>/dev/null || true)"
            [ -n "${CFG_PUBLIC_IPV4}" ] \
                && [ -z "${CFG_PUBLIC_IPV4_SOURCE:-}" ] \
                && CFG_PUBLIC_IPV4_SOURCE="auto"
        fi
        if [ -z "${CFG_PUBLIC_IPV6:-}" ]; then
            CFG_PUBLIC_IPV6="$(detect_public_ipv6 2>/dev/null || true)"
            [ -n "${CFG_PUBLIC_IPV6}" ] \
                && [ -z "${CFG_PUBLIC_IPV6_SOURCE:-}" ] \
                && CFG_PUBLIC_IPV6_SOURCE="auto"
        fi
        while :; do
            printf 'Reality 域名（完整域名，你自己选；脚本不扫描、能不能用导入节点实测；回车=%s，0 返回）: ' \
                "${CFG_REALITY_TARGET:-未设置，须输入}"
            local answer="" rerr=""
            prompt_read answer || return 1
            [ "${answer}" = "0" ] && return 1
            [ -n "${answer}" ] || answer="${CFG_REALITY_TARGET}"
            answer="$(normalize_domain "${answer}")"
            if rerr="$(reality_target_error "${answer}")"; then
                CFG_REALITY_TARGET="${answer}"
                break
            fi
            printf '%s 请重输。\n\n' "${rerr}"
        done
    fi
    derive_domains
    ( validate_cfg_domains skip-ports ) || return 1
    return 0
}

collect_install_domains() {
    # 汇总页返回修改域名时按档重问：三档伪装（备份域名可
    # 改选）→CDN/Tunnel（选了才问）→Reality；一档只问
    # Reality 域名。
    if feature_enabled camo; then
        collect_camo_domain ask || return 1
    fi
    collect_selected_domains || return 1
    return 0
}

ensure_install_domain_inputs() {
    # 协议定档后补齐/清理域名输入（交互安装与汇总页改
    # 协议共用）：一档免域名清 Token/域名残值不落盘；
    # 二档清伪装残值；二/三档缺 Token 才问（已验证不重
    # 问）；三档伪装域名未收集才收集。取消返回 1。
    if ! needs_cf; then
        CFG_TOKEN=""; CFG_ZONE=""; CFG_ZONE_ID=""
        CFG_CAMO_ZONE=""; CFG_CAMO_ZONE_ID=""
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""
        CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""; CFG_CAMO_TAGLINE=""
        CFG_CAMO_INDUSTRY=""; CFG_CAMO_EMAIL_DOMAIN=""
        CFG_CAMO_PAGE_SEED=""
        CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""; CFG_CDN_ORIGIN_PORT=""
        CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""
        CFG_TUNNEL_ZONE=""; CFG_TUNNEL_ZONE_ID=""
        CFG_TUNNEL_NAME=""; CFG_CF_ACCOUNT_ID=""
        CFG_SEPARATE_CAMO_ZONE=0
        BACKUP_CAMO_REUSE_APPROVED=0
        CF_ZONES_JSON="[]"
        log "免域名模式（Reality/SS2022）：不输 Cloudflare API、不建伪装站、不装 nginx，节点链接用本机 IP，IP 变化后需重新导入。"
        return 0
    fi
    if ! feature_enabled camo; then
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""; CFG_CAMO_ZONE=""
        CFG_CAMO_ZONE_ID=""; CFG_SEPARATE_CAMO_ZONE=0
        CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""; CFG_CAMO_TAGLINE=""
        CFG_CAMO_INDUSTRY=""; CFG_CAMO_EMAIL_DOMAIN=""
        CFG_CAMO_PAGE_SEED=""
        BACKUP_CAMO_REUSE_APPROVED=0
        log "域名无伪装站模式（CDN/Tunnel）：需 Cloudflare 域名，不建伪装站。"
    fi
    if [ -z "${CFG_TOKEN}" ] \
        || [ "$(printf '%s' "${CF_ZONES_JSON}" | jq 'length' 2>/dev/null)" = "0" ]; then
        local trc=0
        prompt_token_and_zones || trc=$?
        [ "${trc}" -eq 0 ] || return 1
    fi
    if feature_enabled camo && [ -z "${CFG_CAMO_DOMAIN}" ]; then
        collect_camo_domain auto || return 1
    fi
    return 0
}

install_probe_and_dns_check() {
    needs_cf || return 0
    probe_selected_zones_or_retry || return 1
    derive_domains
    ( validate_cfg_domains ) || return 1
    if feature_enabled cdn; then
        cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" \
            || return 1
    fi
    if separate_camo_zone; then
        cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
            || return 1
    elif feature_enabled camo; then
        cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
            || return 1
    fi
    if feature_enabled tunnel; then
        [ -n "${CFG_TUNNEL_ZONE_ID}" ] \
            || CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
        cf_check_dns_conflicts "${CFG_TUNNEL_ZONE_ID}" "${CFG_TUNNEL_DOMAIN}" \
            || return 1
    fi
    return 0
}

interactive_install_input() {
    reset_cfg
    apply_cli_install_defaults
    # 命令行出站先预校验（文件/JSON），绑定等协议定后再校验
    if [ "${#CLI_OUTBOUND_SPECS[@]}" -gt 0 ]; then
        parse_cli_outbound_specs
        validate_pending_outbounds 0
    fi
    # 1) 先选节点协议（默认全不选；--with 预选则跳过），
    #    按最高档决定流程：免域名 / 域名无伪装站 / 伪装站。
    if [ "${INSTALL_FEATURES_PRESET}" -ne 1 ]; then
        prompt_features_interactive || return 1
    fi
    # 2) 按档补齐域名输入：二/三档才输 CF API，三档才定
    #    伪装 TLS；一档不问 Token/域名。
    ensure_install_domain_inputs || return 1
    collect_hy2_obfs_interactive || return 1
    collect_reality_inner_interactive || return 1
    # 3) 选了 CDN/Tunnel 才建其域名，不选不建；Reality 按需问
    collect_selected_domains || return 1
    collect_install_ports || return 1
    # 节点名前缀（--node-name-prefix 已给则跳过）
    if [ "${CFG_NODE_NAME_PREFIX_SET}" -ne 1 ]; then
        prompt_node_name_prefix_install || return 1
    fi
    # 4) 权限探针 + DNS 冲突提前查（确认汇总之前）
    install_probe_and_dns_check || return 1
    # 5) 可选多条中转出站（命令行已给则只校验绑定）
    if [ "${#CLI_OUTBOUND_SPECS[@]}" -gt 0 ]; then
        validate_pending_outbounds 1
    else
        prompt_outbounds_interactive || return 1
    fi
    # 6) 可选 WARP 域名分流（命令行预设则跳过）
    if [ "${INSTALL_WARP_PRESET}" -ne 1 ]; then
        prompt_warp_install || return 1
    fi
    return 0
}

print_install_summary() {
    log "将安装 singbox-lite（全二进制），功能: ${CFG_FEATURES}，模式: $(install_mode_display)"
    log "  节点名前缀: ${CFG_NODE_NAME_PREFIX:-（无）}"
    if feature_enabled reality; then
        log "  Reality: ${CFG_PORT}/TCP，内层 $(reality_inner_display)，SNI=${CFG_REALITY_TARGET}（用户输入）"
        reality_inner_anytls && log "  提醒: Reality 内层 AnyTLS ${REALITY_ANYTLS_CLIENT_NOTE}。"
    fi
    feature_enabled anytls && log "  AnyTLS: TCP ${CFG_ANYTLS_PORT} 独立端口，TLS SNI=${CFG_CAMO_DOMAIN}（伪装域名证书；云安全组需放行 TCP ${CFG_ANYTLS_PORT}）"
    feature_enabled hy2 && log "  Hysteria2: UDP ${CFG_PORT}（正规证书，混淆 $(hy2_obfs_display)）"
    feature_enabled cdn && log "  CDN: ${CFG_CDN_DOMAIN} 橙云回源端口 ${CFG_CDN_ORIGIN_PORT}，客户端 $(preferred_display)"
    feature_enabled tunnel && log "  Tunnel: ${CFG_TUNNEL_DOMAIN}（隧道名 ${CFG_TUNNEL_NAME:-国家+公司名}，将装 cloudflared 并建隧道，客户端 $(preferred_display)）"
    feature_enabled ss2022 && log "  SS2022: TCP+UDP ${CFG_SS_PORT:-随机}（也可作中转入站）"
    feature_enabled camo && log "  伪装站: https://${CFG_CAMO_DOMAIN}/（${CFG_CAMO_COMPANY:-公司}内部门户页，前缀 ${CFG_CAMO_PREFIX}）"
    if feature_enabled camo; then
        log "  主域名: ${CFG_ZONE}；伪装主域名: ${CFG_CAMO_ZONE}$(separate_camo_cert && printf '（证书分开签）')"
    elif needs_cf; then
        log "  主域名: ${CFG_ZONE:-${CFG_TUNNEL_ZONE}}（不建伪装站）"
    else
        log "  免域名：节点链接用本机 IP，IP 变化后需重新导入"
    fi
    if [ "${BACKUP_CAMO_REUSE_APPROVED:-0}" -eq 1 ]; then
        if backup_reuse_will_apply; then
            log "  证书: 复用备份证书（SAN: ${BACKUP_CAMO_SANS}，到期: ${BACKUP_CAMO_ENDDATE}），不重新签发；伪装域名 DNS 将添加/更新。"
        else
            warn "已采用备份证书域名 ${BACKUP_CAMO_DOMAIN}，但当前证书域名集合与备份 SAN（${BACKUP_CAMO_SANS}）不完全一致，安装时可能需重新签发。"
        fi
    fi
    if feature_enabled camo; then
        if [ "$(domain_proxied)" = "true" ]; then
            log "  伪装域名: 橙云（proxied），zone SSL 将设为 Full (Strict)"
        else
            warn "主端口 ${CFG_PORT} 非 443（CF 代理回源端口受限），伪装域名保持灰云。"
        fi
    fi
    if [ "${CFG_WARP_ENABLED}" = "1" ]; then
        log "  WARP: $(warp_mode_display)，direct 用户分流域名 ${CFG_WARP_DOMAINS}（注册失败不阻断，可后补 rebuild）"
    else
        log "  WARP: 不启用"
    fi
    local i
    for i in "${!PENDING_OUTBOUND_NAMES[@]}"; do
        log "  中转出站 ${PENDING_OUTBOUND_NAMES[${i}]} 绑定: $([ "${PENDING_OUTBOUND_BINDINGS[${i}]}" = "none" ] && printf '未绑定（仅存储）' || printf '%s' "${PENDING_OUTBOUND_BINDINGS[${i}]}")"
    done
}

install_summary_modify() {
    # 汇总页返回修改：改协议/端口/域名/出站/WARP 后回汇总重确认。
    # 取消修改返回 1（回汇总页，不取消安装）。
    while :; do
        local choice=""
        menu_choose '修改哪一项？' '0' '返回' '选择: ' \
            '1) 协议' '2) 端口' '3) 域名前缀 / Reality 域名' \
            '4) 自定义出站（重新添加，清空已有）' '5) WARP' \
            '0) 返回汇总' || return 1
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1)
                prompt_features_interactive || continue
                ensure_install_domain_inputs || continue
                collect_hy2_obfs_interactive || continue
                collect_reality_inner_interactive || continue
                collect_selected_domains || continue
                collect_install_ports || continue
                install_probe_and_dns_check || continue
                ;;
            2) collect_install_ports || continue ;;
            3)
                collect_install_domains || continue
                install_probe_and_dns_check || continue
                ;;
            4) prompt_outbounds_interactive || continue ;;
            5) prompt_warp_install || continue ;;
            0|'') return 0 ;;
            *) invalid_input '请选 1-5 或 0。'; continue ;;
        esac
        return 0
    done
}

install_summary_and_confirm() {
    # 非交互/参数模式：汇总 + confirm（--yes 自动确认，选 N 返回 1）。
    # 交互模式：汇总页选项式 1 确认 / 2 返回修改 / 0 取消；
    # 端口占用在确认前查，占用时提示改端口而不是确认后才 die。
    while :; do
        print_install_summary
        local perr=""
        if ! perr="$(check_install_ports_error)"; then
            warn "端口检查未通过: ${perr}"
            if [ "${INSTALL_INTERACTIVE}" -ne 1 ]; then
                die "${perr}"
            fi
            local pchoice=""
            menu_choose '' '0' '取消' '选择: ' \
                '1) 修改端口' '0) 取消安装' || return 1
            pchoice="${MENU_CHOICE}"
            if [ "${pchoice}" = "1" ]; then
                collect_install_ports || return 1
                continue
            fi
            return 1
        fi
        hijack_gate_install || return 1
        if [ "${INSTALL_INTERACTIVE}" -ne 1 ]; then
            confirm "确认安装？" || return 1
            return 0
        fi
        local choice=""
        menu_choose '' '1' '取消' '选择（回车=1）: ' \
            '1) 确认安装' '2) 返回修改' '0) 取消安装' || return 1
        choice="${MENU_CHOICE}"
        case "${choice}" in
            ''|1) return 0 ;;
            2) install_summary_modify || true ;;
            0) log "已取消安装，未写入任何文件。"; return 1 ;;
            *) invalid_input '请选 1/2/0。' ;;
        esac
    done
}

install_prevalidate_noninteractive() {
    # 非交互安装副作用前一次性列全缺失/不合法项（不跑 apt 预检、
    # 不调 CF API）：协议、Token/域名、Reality、WARP、端口模型、
    # 出站文件/JSON/绑定。全部通过返回 0；有问题逐行打印返回 1。
    # 在子 shell 捕获里跑，CFG 暂定值不污染调用方。
    local problems=()
    parse_env_file "${SINGBOX_ENV_FILE:-.env}"
    local features_input
    features_input="${WITH_FEATURES:-$(input_value FEATURES)}"
    local features=""
    if [ -z "${features_input}" ]; then
        problems+=("缺少要安装的节点协议：--with reality,anytls,hy2,cdn,tunnel,ss2022 或 FEATURES（默认全不选，至少选一个；按最高档决定要不要域名/伪装站）")
    elif ! features="$(normalize_install_features "${features_input}" 2>/dev/null)"; then
        problems+=("协议列表不合法: ${features_input}（可选 reality/anytls/hy2/cdn/tunnel/ss2022）")
    elif ! (validate_feature_selection "${features}") 2>/dev/null; then
        problems+=("至少选一个节点协议: ${features_input}")
        features=""
    fi
    CFG_FEATURES="${features}"
    # 与 load_input 同覆盖的字段级校验（副作用前一次性列全，
    # 不等装到一半才逐个 die）：Token 格式/域名/前缀/IP/枚举。
    local token_in zone_in camo_zone_in
    token_in="$(input_value CLOUDFLARE_TOKEN)"
    zone_in="$(normalize_domain "$(input_value ZONE_NAME)")"
    camo_zone_in="$(normalize_domain "$(input_value CAMO_ZONE_NAME)")"
    # 一档免域名不查 Token/域名/前缀（给了也不落盘）；
    # 协议未定（缺失/不合法）时照查，一次性列全。
    if [ -z "${features}" ] || needs_cf; then
        if [ -n "${token_in}" ] && ! validate_cf_token "${token_in}"; then
            problems+=("CLOUDFLARE_TOKEN 含非法字符（只允许字母/数字/._~-）")
        fi
        if [ -n "${zone_in}" ] && ! validate_hostname "${zone_in}"; then
            problems+=("ZONE_NAME 不合法: ${zone_in}")
        fi
        if [ -n "${camo_zone_in}" ] && ! validate_hostname "${camo_zone_in}"; then
            problems+=("CAMO_ZONE_NAME 不合法: ${camo_zone_in}")
        fi
        local prefix_in
        for prefix_in in "$(input_value CAMO_PREFIX)" "$(input_value CDN_PREFIX)" "$(input_value TUNNEL_PREFIX)"; do
            [ -n "${prefix_in}" ] || continue
            validate_prefix "$(normalize_domain "${prefix_in}")" \
                || problems+=("子域名前缀不合法: ${prefix_in}（字母/数字/连字符/点，@ 表示主域名本身）")
        done
    fi
    CFG_ZONE="${zone_in}"
    CFG_CAMO_ZONE="${camo_zone_in}"
    CFG_CAMO_PREFIX="$(normalize_domain "$(input_value CAMO_PREFIX)")"
    CFG_CDN_PREFIX="$(normalize_domain "$(input_value CDN_PREFIX)")"
    CFG_CAMO_DOMAIN="$(normalize_domain "$(input_value CAMO_DOMAIN)")"
    CFG_CDN_DOMAIN="$(normalize_domain "$(input_value CDN_DOMAIN)")"
    CFG_TUNNEL_PREFIX="$(normalize_domain "$(input_value TUNNEL_PREFIX)")"
    CFG_TUNNEL_DOMAIN="$(normalize_domain "$(input_value TUNNEL_DOMAIN)")"
    CFG_TUNNEL_ZONE="$(normalize_domain "$(input_value TUNNEL_ZONE_NAME)")"
    CFG_TUNNEL_NAME="$(input_value TUNNEL_NAME)"
    # 按档清理不相关域名输入（与 load_input 同口径）：
    # 一档不查 Token/域名，二档不查伪装字段。
    if [ -n "${features}" ] && ! needs_cf; then
        CFG_ZONE=""; CFG_CAMO_ZONE=""; CFG_CAMO_PREFIX=""
        CFG_CAMO_DOMAIN=""; CFG_CDN_PREFIX=""; CFG_CDN_DOMAIN=""
        CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""
        CFG_TUNNEL_ZONE=""; CFG_TUNNEL_NAME=""
    elif [ -n "${features}" ] && ! feature_enabled camo; then
        CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""; CFG_CAMO_ZONE=""
    fi
    derive_domains
    if [ -n "${features}" ] && needs_cf; then
        [ -n "${token_in}" ] \
            || problems+=("缺少 CLOUDFLARE_TOKEN（所选协议需要 Cloudflare 域名）")
        if needs_cf_cert; then
            [ -n "${zone_in}" ] \
                || problems+=("缺少 ZONE_NAME（主域名，如 example.com）")
        elif feature_enabled tunnel; then
            [ -n "${zone_in}" ] || [ -n "${CFG_TUNNEL_ZONE}" ] \
                || problems+=("缺少 ZONE_NAME 或 TUNNEL_ZONE_NAME（Tunnel 域名所在主域名）")
        fi
        # CDN 选了才建域名+证书：未给前缀/域名时安装时随机生成
        # （与交互回车随机一致），不选 CDN 不建、不留垃圾数据。
        # camo 前缀可默认公司名首词，不算缺失
        if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ] \
            && [ -n "${CFG_ZONE}" ] \
            && ! domain_in_zone "${CFG_CDN_DOMAIN}" "${CFG_ZONE}"; then
            problems+=("CDN 域名 (${CFG_CDN_DOMAIN}) 不在主域名 (${CFG_ZONE}) 之下")
        fi
        if feature_enabled camo && [ -n "${CFG_CAMO_DOMAIN}" ] \
            && [ -n "${CFG_CAMO_ZONE}" ] \
            && ! domain_in_zone "${CFG_CAMO_DOMAIN}" "${CFG_CAMO_ZONE}"; then
            problems+=("伪装域名 (${CFG_CAMO_DOMAIN}) 不在伪装主域名 (${CFG_CAMO_ZONE}) 之下")
        fi
        if [ -n "${CFG_CAMO_DOMAIN}" ] \
            && [ "${CFG_CAMO_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; then
            problems+=("伪装域名与 CDN 域名不能相同: ${CFG_CAMO_DOMAIN}")
        fi
        if feature_enabled tunnel; then
            local tunnel_zone_in="${CFG_TUNNEL_ZONE:-${camo_zone_in:-${zone_in}}}"
            if [ -n "${CFG_TUNNEL_DOMAIN}" ] && [ -n "${tunnel_zone_in}" ] \
                && ! domain_in_zone "${CFG_TUNNEL_DOMAIN}" "${tunnel_zone_in}"; then
                problems+=("Tunnel 域名 (${CFG_TUNNEL_DOMAIN}) 不在 Tunnel 主域名 (${tunnel_zone_in}) 之下")
            fi
            if [ -n "${CFG_TUNNEL_DOMAIN}" ] \
                && { [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CAMO_DOMAIN}" ] \
                     || [ "${CFG_TUNNEL_DOMAIN}" = "${CFG_CDN_DOMAIN}" ]; }; then
                problems+=("Tunnel 域名不能与伪装/CDN 域名相同: ${CFG_TUNNEL_DOMAIN}")
            fi
            if [ -n "${CFG_TUNNEL_NAME}" ] \
                && ! validate_tunnel_name "${CFG_TUNNEL_NAME}"; then
                problems+=("TUNNEL_NAME 不合法: ${CFG_TUNNEL_NAME}（1-64 位字母/数字/连字符/下划线/点）")
            fi
            if [ -n "${CFG_TUNNEL_ZONE}" ] \
                && ! validate_hostname "${CFG_TUNNEL_ZONE}"; then
                problems+=("TUNNEL_ZONE_NAME 不合法: ${CFG_TUNNEL_ZONE}")
            fi
        fi
    fi
    local reality_in
    reality_in="$(normalize_domain "$(input_value REALITY_DOMAIN)")"
    [ -n "${reality_in}" ] \
        || reality_in="$(normalize_domain "$(input_value REALITY_TARGET)")"
    if [ -n "${features}" ] && feature_enabled reality; then
        if [ -z "${reality_in}" ]; then
            problems+=("reality 缺少 REALITY_DOMAIN（完整域名）")
        elif ! validate_hostname "${reality_in}"; then
            problems+=("REALITY_DOMAIN 不合法: ${reality_in}")
        elif [ "${reality_in}" = "${CFG_CAMO_DOMAIN}" ] \
            || [ "${reality_in}" = "${CFG_CDN_DOMAIN}" ] \
            || [ "${reality_in}" = "${CFG_TUNNEL_DOMAIN}" ]; then
            problems+=("Reality 域名 ${reality_in} 与自有域名冲突，SNI 分流会撞")
        fi
    fi
    case "$(printf '%s' "${CLI_REALITY_INNER:-$(input_value REALITY_INNER)}" | tr 'A-Z' 'a-z')" in
        ''|vless|anytls) ;;
        *) problems+=("REALITY_INNER 不合法: ${CLI_REALITY_INNER:-$(input_value REALITY_INNER)}（可选 vless/anytls，默认 vless）") ;;
    esac
    local pub4 pub6
    pub4="$(input_value PUBLIC_IPV4)"; pub6="$(input_value PUBLIC_IPV6)"
    if [ -n "${pub4}" ] && ! validate_ipv4 "${pub4}"; then
        problems+=("PUBLIC_IPV4 不合法: ${pub4}")
    fi
    if [ -n "${pub6}" ] && ! validate_ipv6 "${pub6}"; then
        problems+=("PUBLIC_IPV6 不合法: ${pub6}")
    fi
    case "$(input_value HY2_OBFS)" in
        ''|0|1) ;;
        *) problems+=("HY2_OBFS 只能是 0 或 1（默认 1 开混淆）") ;;
    esac
    case "$(printf '%s' "$(input_value HY2_OBFS_TYPE)" | tr 'A-Z' 'a-z')" in
        ''|gecko|salamander|off|none) ;;
        *) problems+=("HY2_OBFS_TYPE 不合法: $(input_value HY2_OBFS_TYPE)（可选 gecko/salamander，默认 gecko）") ;;
    esac
    if [ -n "$(input_value SS_PORT)" ] \
        && ! validate_port "$(input_value SS_PORT)"; then
        problems+=("SS_PORT 不合法: $(input_value SS_PORT)（应为 1-65535）")
    fi
    local ss_allow
    ss_allow="$(input_value SS_ALLOW_IP)"
    if [ -n "${ss_allow}" ] && ! validate_ipv4 "${ss_allow}" \
        && ! validate_ipv6 "${ss_allow}"; then
        problems+=("SS_ALLOW_IP 不合法: ${ss_allow}")
    fi
    local pref_in
    pref_in="$(input_value CDN_PREFERRED_DOMAIN)"
    if [ -n "${pref_in}" ] && ! parse_preferred_address "${pref_in}"; then
        problems+=("CDN_PREFERRED_DOMAIN 不合法: ${pref_in}（域名/IP，可带 :端口）")
    fi
    local acme_email_in
    acme_email_in="$(input_value ACME_EMAIL)"
    if [ -n "${acme_email_in}" ] && ! validate_email "${acme_email_in}"; then
        problems+=("ACME_EMAIL 不合法: ${acme_email_in}")
    fi
    case "$(input_value FIREWALL_AUTO)" in
        ''|0|1) ;;
        *) problems+=("FIREWALL_AUTO 只能是 0 或 1") ;;
    esac
    local node_prefix_in=""
    if [ "${CLI_NODE_NAME_PREFIX_SET}" -eq 1 ]; then
        node_prefix_in="${CLI_NODE_NAME_PREFIX}"
    else
        node_prefix_in="$(input_value NODE_NAME_PREFIX)"
    fi
    case "$(printf '%s' "${node_prefix_in}" | tr 'A-Z' 'a-z')" in
        ''|none) ;;
        *)
            valid_node_name_prefix "$(normalize_node_name_prefix "${node_prefix_in}")" \
                && [ -n "$(normalize_node_name_prefix "${node_prefix_in}")" ] \
                || problems+=("NODE_NAME_PREFIX 不合法: ${node_prefix_in}（字母/数字/连字符/下划线，可带国旗 emoji 前缀）")
            ;;
    esac
    # 端口模型暂定校验
    CFG_PORT="${CLI_PORT:-$(input_value SINGBOX_PORT)}"
    [ -n "${CFG_PORT}" ] || CFG_PORT="$(input_value NODE_PORT)"
    [ -n "${CFG_PORT}" ] || CFG_PORT="${DEFAULT_PORT}"
    local anytls_spec
    anytls_spec="${CLI_ANYTLS_PORT:-$(input_value ANYTLS_PORT)}"
    case "$(printf '%s' "${anytls_spec}" | tr 'A-Z' 'a-z')" in
        ''|random) CFG_ANYTLS_PORT="" ;;
        *) CFG_ANYTLS_PORT="${anytls_spec}" ;;
    esac
    CFG_SS_PORT="$(input_value SS_PORT)"
    CFG_CDN_ORIGIN_PORT=""
    if [ -n "${features}" ] && feature_enabled cdn; then
        local origin_spec
        origin_spec="${CLI_CDN_ORIGIN_PORT:-$(input_value CDN_ORIGIN_PORT)}"
        case "$(printf '%s' "${origin_spec}" | tr 'A-Z' 'a-z')" in
            ''|random) CFG_CDN_ORIGIN_PORT="23456" ;;  # 随机占位，仅模型校验
            *) CFG_CDN_ORIGIN_PORT="${origin_spec}" ;;
        esac
    fi
    if [ -n "${features}" ] && feature_enabled anytls \
        && [ -z "${CFG_ANYTLS_PORT}" ]; then
        # 随机占位仅做端口模型校验，避开已知的脚本端口；
        # 真正随机端口在 load_input 里查占用后生成。
        CFG_ANYTLS_PORT="${RANDOM_PORT_MIN}"
        while [ "${CFG_ANYTLS_PORT}" = "$(normalize_port "${CFG_PORT}")" ] \
            || [ "${CFG_ANYTLS_PORT}" = "$(normalize_port "${CFG_CDN_ORIGIN_PORT}")" ] \
            || [ "${CFG_ANYTLS_PORT}" = "$(normalize_port "${CFG_SS_PORT}")" ] \
            || is_internal_port "${CFG_ANYTLS_PORT}"; do
            CFG_ANYTLS_PORT=$((CFG_ANYTLS_PORT + 1))
        done
    fi
    if [ -n "${features}" ]; then
        local perr=""
        perr="$(port_model_error)" || problems+=("${perr}")
    else
        validate_port "${CFG_PORT}" \
            || problems+=("--port/SINGBOX_PORT 不合法: ${CFG_PORT}")
        case "$(printf '%s' "${anytls_spec}" | tr 'A-Z' 'a-z')" in
            ''|random) ;;
            *) validate_port "${CFG_ANYTLS_PORT}" \
                || problems+=("--anytls-port 不合法: ${CFG_ANYTLS_PORT}（应为 1-65535，或 random）") ;;
        esac
    fi
    # WARP
    local warp_mode
    warp_mode="${CLI_WARP_MODE:-$(input_value WARP_MODE)}"
    warp_mode="$(printf '%s' "${warp_mode}" | tr 'A-Z' 'a-z')"
    case "${warp_mode}" in
        ''|off|none|0) ;;
        zero-trust|zt|teams|manual)
            problems+=("WARP 该模式已在 v2.6.0 取消，只保留免费临时账号，请改用 free") ;;
        free)
            local warp_domains_in
            warp_domains_in="${CLI_WARP_DOMAINS:-$(input_value WARP_DOMAINS)}"
            if [ -z "${warp_domains_in}" ]; then
                problems+=("启用 WARP 缺少 --warp-domains / WARP_DOMAINS")
            elif ! (normalize_warp_domains "${warp_domains_in}") >/dev/null 2>&1; then
                problems+=("WARP 分流域名不合法: ${warp_domains_in}（如 *.example.com,example.org）")
            fi
            ;;
        *) problems+=("WARP_MODE 不合法: ${warp_mode}（free/off）") ;;
    esac
    # 出站预校验（名字/文件/JSON/绑定），不等装到一半才发现
    if [ -n "${CLI_OUTBOUND_SPECS+x}" ] && [ "${#CLI_OUTBOUND_SPECS[@]}" -gt 0 ]; then
        local ob_err=""
        ob_err="$(
            parse_cli_outbound_specs 2>&1 \
                && validate_pending_outbounds 1 2>&1
        )" || problems+=("出站参数不合法: $(printf '%s' "${ob_err}" | tail -n 1)")
    fi
    if [ "${#problems[@]}" -gt 0 ]; then
        printf '非交互安装参数不全/不合法（共 %d 项），未做任何改动:\n' "${#problems[@]}" >&2
        local item
        for item in "${problems[@]}"; do
            printf '  - %s\n' "${item}" >&2
        done
        return 1
    fi
    return 0
}

cmd_install() {
    case "$(install_state)" in
        installed)
            die "已经安装过了。运行 singbox 进菜单（1 查看现有节点），或 $0 show / update / uninstall。" ;;
        partial)
            die "检测到残缺安装。运行 singbox 选择修复或卸载清理，或先 $0 uninstall 再 install。" ;;
    esac
    # 交互判定：终端且未 --yes 且未给 --with 时进交互问答，
    # 已给的 --port/--outbound/--warp 等参数带入默认值不忽略；
    # 给了 --with 走参数模式（汇总确认），--yes/非终端走非交互。
    local interactive=0
    if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ] && [ -z "${WITH_FEATURES}" ]; then
        interactive=1
    fi
    INSTALL_INTERACTIVE="${interactive}"
    local arch=""
    if [ "${interactive}" -eq 1 ]; then
        arch="$(preflight)"
        if ! interactive_install_input; then
            log "已取消安装，未写入任何文件。"
            [ "${MENU_MODE}" -eq 1 ] && return 0
            return 1
        fi
    else
        # 非交互先一次性预校验全部参数，再跑预检（apt 副作用）
        ( install_prevalidate_noninteractive ) \
            || die "请补全上面列出的参数后重试（$0 --help 查看用法）。"
        arch="$(preflight)"
        load_input
        parse_cli_outbound_specs
        validate_pending_outbounds 1
        if needs_cf; then
            local vrc=0
            cf_verify_and_list_zones || vrc=$?
            [ "${vrc}" -ne 1 ] \
                || die "Cloudflare API Token 无效（或过期/缺 Zone Read 权限），所选协议需要 Cloudflare 域名，无法继续安装。"
            [ "${vrc}" -ne 2 ] \
                || die "列出 Cloudflare 域名失败，所选协议需要 Cloudflare 域名，无法继续安装。"
            [ "$(printf '%s' "${CF_ZONES_JSON}" | jq 'length')" != "0" ] \
                || die "该 Token 下没有可用域名，所选协议需要 Cloudflare 域名，无法继续安装：请先把域名托管到 Cloudflare 并给 Token Zone Read 权限。"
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
            if feature_enabled cdn; then
                cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" \
                    || die "DNS 冲突未处理，已取消安装（改名/覆盖确认后重试，非交互覆盖请加 --yes）。"
            fi
            if separate_camo_zone; then
                cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                    || die "DNS 冲突未处理，已取消安装（改名/覆盖确认后重试，非交互覆盖请加 --yes）。"
            elif feature_enabled camo; then
                cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                    || die "DNS 冲突未处理，已取消安装（改名/覆盖确认后重试，非交互覆盖请加 --yes）。"
            fi
            if feature_enabled tunnel; then
                [ -n "${CFG_TUNNEL_ZONE}" ] \
                    || CFG_TUNNEL_ZONE="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
                CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
                if [ "${CFG_TUNNEL_ZONE}" != "${CFG_ZONE}" ] \
                    && [ "${CFG_TUNNEL_ZONE}" != "${CFG_CAMO_ZONE}" ]; then
                    cf_probe_zone "${CFG_TUNNEL_ZONE_ID}" 0 \
                        || die "Tunnel 主域名 ${CFG_TUNNEL_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
                fi
                CFG_CF_ACCOUNT_ID="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE}" || true)"
                if [ -z "${CFG_CF_ACCOUNT_ID}" ] \
                    || ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
                    die "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit}。请给 Token 补上该权限后重试。"
                fi
                cf_check_dns_conflicts "${CFG_TUNNEL_ZONE_ID}" "${CFG_TUNNEL_DOMAIN}" \
                    || die "DNS 冲突未处理，已取消安装（改名/覆盖确认后重试，非交互覆盖请加 --yes）。"
            fi
        fi
    fi

    # 公网 IP（节点地址输出 + DNS 记录）。手动给定的记来源 manual，
    # DDNS 定时器不覆盖；探测到的记 auto。
    if [ "${CFG_PUBLIC_IPV4_SOURCE}" != "manual" ]; then
        CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
        [ -n "${CFG_PUBLIC_IPV4}" ] && CFG_PUBLIC_IPV4_SOURCE="auto"
    fi
    if [ "${CFG_PUBLIC_IPV6_SOURCE}" != "manual" ]; then
        CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
        [ -n "${CFG_PUBLIC_IPV6}" ] && CFG_PUBLIC_IPV6_SOURCE="auto"
    fi
    if [ -z "${CFG_PUBLIC_IPV4}" ] && [ -z "${CFG_PUBLIC_IPV6}" ]; then
        if [ "${interactive}" -eq 1 ]; then
            warn "探测不到公网 IP（可能在 NAT 后）。"
            local egress4=""
            egress4="$(detect_egress_ipv4_raw || true)"
            while :; do
                if [ -n "${egress4}" ]; then
                    printf '手动输入公网 IPv4（回车使用探测到的 %s，- 跳过，0 返回）: ' "${egress4}"
                else
                    printf '手动输入公网 IPv4（回车跳过，0 返回）: '
                fi
                prompt_read CFG_PUBLIC_IPV4 || return 1
                CFG_PUBLIC_IPV4="$(strip_all_whitespace "${CFG_PUBLIC_IPV4}")"
                [ -z "${CFG_PUBLIC_IPV4}" ] && CFG_PUBLIC_IPV4="${egress4}"
                [ "${CFG_PUBLIC_IPV4}" = "-" ] && CFG_PUBLIC_IPV4=""
                [ "${CFG_PUBLIC_IPV4}" = "0" ] && return 1
                [ -z "${CFG_PUBLIC_IPV4}" ] || validate_ipv4 "${CFG_PUBLIC_IPV4}" && break
                printf 'IPv4 不合法，请重输。
'
            done
            [ -n "${CFG_PUBLIC_IPV4}" ] && CFG_PUBLIC_IPV4_SOURCE="manual"
            while :; do
                printf '手动输入公网 IPv6（回车跳过，0 返回）: '
                prompt_read CFG_PUBLIC_IPV6 || return 1
                CFG_PUBLIC_IPV6="$(strip_all_whitespace "${CFG_PUBLIC_IPV6}")"
                [ "${CFG_PUBLIC_IPV6}" = "0" ] && return 1
                [ -z "${CFG_PUBLIC_IPV6}" ] || validate_ipv6 "${CFG_PUBLIC_IPV6}" && break
                printf 'IPv6 不合法，请重输。
'
            done
            [ -n "${CFG_PUBLIC_IPV6}" ] && CFG_PUBLIC_IPV6_SOURCE="manual"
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
    if feature_enabled tunnel; then
        ensure_tunnel_name
        log "Tunnel 名称: ${CFG_TUNNEL_NAME}（域名 ${CFG_TUNNEL_DOMAIN}）"
    fi
    [ -n "${CFG_PUBLIC_IPV4}" ] && log "公网 IPv4: ${CFG_PUBLIC_IPV4}"
    [ -n "${CFG_PUBLIC_IPV6}" ] && log "公网 IPv6: ${CFG_PUBLIC_IPV6}"
    validate_cfg_domains

    make_tmp
    install_traps
    prepare_secrets "${BIN_PATH}"
    if ! install_summary_and_confirm; then
        [ "${MENU_MODE}" -eq 1 ] && return 0
        return 1
    fi
    # 确认后、任何副作用（apt/下载/CF/本地文件）之前 arm 回滚：
    # CF 补偿日志开启，失败时 DNS/规则/SSL 恢复原值、本机清理。
    INSTALL_ARMED=1
    CF_JOURNAL_FILE="${TMP_DIR}/cf-journal.jsonl"
    : > "${CF_JOURNAL_FILE}"; chmod 600 "${CF_JOURNAL_FILE}"
    snapshot_install_preexisting
    snapshot_system_nginx
    hijack_clean_for_install
    check_install_ports
    ensure_apt_deps
    download_singbox "${arch}" "${TMP_DIR}/sing-box"
    if feature_enabled tunnel; then
        download_cloudflared "${arch}" "${TMP_DIR}/cloudflared"
    fi
    CFG_VERSION="${DOWNLOADED_VERSION}"
    prepare_secrets "${TMP_DIR}/sing-box"

    # 服务用户先建：Tunnel token 写入要 chown 它，全新机没有
    # 会失败回滚。建用户在 CF 副作用之前，失败不留外部变更。
    ensure_service_user || die "创建系统用户 ${SERVICE_USER} 失败。"

    # Cloudflare 外部副作用（DNS / Origin Rule / SSL 模式 /
    # Tunnel）；一档免域名不碰 Cloudflare。
    if needs_cf; then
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
        needs_cf_cert && cf_ensure_ssl_strict_for_proxied
        if feature_enabled cdn; then
            cf_set_cdn_rules "${CFG_ZONE_ID}"
        fi
        if feature_enabled tunnel; then
            cf_ensure_tunnel
        fi
    fi
    mkdir -p "${UNIT_DIR}" "${PREFIX}/run" "$(dirname "${SHORTCUT_PATH}")"
    ensure_dir_perms || die "目录/文件权限设置失败，已停止（凭据权限未收紧不继续）。"
    install_file_atomic "${TMP_DIR}/sing-box" "${BIN_PATH}" 0755 \
        || die "安装 sing-box 二进制失败，已停止。"
    if feature_enabled tunnel; then
        install_file_atomic "${TMP_DIR}/cloudflared" "${CLOUDFLARED_BIN}" 0755 \
            || die "安装 cloudflared 二进制失败，已停止。"
        if [ -f "${TUNNEL_TOKEN_PATH}" ]; then
            chown "${SERVICE_USER}:${SERVICE_USER}" "${TUNNEL_TOKEN_PATH}" \
                2>/dev/null || die "Tunnel token 属主设置失败，已停止（cloudflared 以服务用户运行读不了 root 所有 token）。"
        fi
    fi
    install_self_script || die "脚本自拷贝到 ${OPT_DIR}/install.sh 失败，已停止。"

    if needs_cf_cert; then
        ensure_acme
        issue_certs
    fi
    gen_credentials direct all || die "生成 direct 凭据失败，已停止。"
    install_pending_outbounds
    # WARP 注册放在二进制就位后（WG 密钥优先 sing-box 生成；ZT token
    # 此时才问，避开 60 秒过期）。失败只标记未就绪，不阻断安装。
    if [ "${CFG_WARP_ENABLED}" = "1" ]; then
        if ! warp_attempt_register; then
            warn "WARP 注册未成功，安装继续：装好后运行 singbox warp rebuild 重试，或 singbox warp disable 关闭。"
        fi
    fi
    ensure_singbox_key_perms || die "私钥属主/权限设置失败，已停止。"
    # 配置原子发布（mktemp -> check -> mv）：校验通过才
    # 落到最终路径，失败回滚且不留截断/非法配置。
    if needs_nginx && feature_enabled camo; then
        write_camo_site "${WEB_ROOT}"
    fi
    publish_singbox_config \
        || die "sing-box 配置生成/校验失败（sing-box check），已回滚。"
    if needs_nginx; then
        publish_nginx_config \
            || die "nginx 配置生成/校验失败（nginx -t），已回滚。"
    fi
    write_units || die "systemd unit 写入失败，已回滚。"
    local fw_auto
    fw_auto="${FIREWALL_AUTO_CLI:-$(input_value FIREWALL_AUTO)}"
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
    local units_to_enable=(${UNIT_SINGBOX})
    needs_nginx && units_to_enable+=(${UNIT_NGINX})
    feature_enabled tunnel && units_to_enable+=(${UNIT_CLOUDFLARED})
    needs_cf_cert && units_to_enable+=(${UNIT_DDNS_TIMER} ${UNIT_RENEW_TIMER})
    systemctl enable "${units_to_enable[@]}" >/dev/null 2>&1 \
        || die "systemctl enable 服务/timer 失败（开机自启与定时任务未设置），已回滚。"
    systemctl reset-failed ${UNIT_SINGBOX} ${UNIT_NGINX} \
        ${UNIT_CLOUDFLARED} >/dev/null 2>&1 || true
    with_progress_tty "启动服务" \
        systemctl start "${units_to_enable[@]}" >/dev/null \
        || die "启动服务失败。服务状态: singbox-lite=$(service_state ${UNIT_SINGBOX})。用 systemctl status singbox-lite 查看原因。"
    wait_service_active ${UNIT_SINGBOX} \
        || die "${UNIT_SINGBOX} 未能保持运行（状态: $(service_state ${UNIT_SINGBOX})）。用 journalctl -u singbox-lite 查看日志。"
    if needs_nginx; then
        wait_service_active ${UNIT_NGINX} \
            || die "${UNIT_NGINX} 未能保持运行（状态: $(service_state ${UNIT_NGINX})）。用 journalctl -u singbox-lite-nginx 查看日志。"
    fi
    if feature_enabled tunnel; then
        wait_service_active ${UNIT_CLOUDFLARED} \
            || die "${UNIT_CLOUDFLARED} 未能保持运行（状态: $(service_state ${UNIT_CLOUDFLARED})）。用 journalctl -u singbox-lite-cloudflared 查看日志。"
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
    save_client_info
    # 安装结束统一清理探针 TXT 残留（探针被 kill -9 时的残留
    # 不等下次探针；失败不阻断已完成的安装，下次探针再清）。
    if needs_cf; then
        [ -n "${CFG_ZONE_ID}" ] \
            && { cf_cleanup_probe_records "${CFG_ZONE_ID}" 1 || true; }
        if separate_camo_zone && [ -n "${CFG_CAMO_ZONE_ID}" ] \
            && [ "${CFG_CAMO_ZONE_ID}" != "${CFG_ZONE_ID}" ]; then
            cf_cleanup_probe_records "${CFG_CAMO_ZONE_ID}" 1 || true
        fi
    fi
    CF_JOURNAL_FILE=""
    INSTALL_OK=1
    log "安装完成。sing-box ${CFG_VERSION}，功能: ${CFG_FEATURES}。以后运行 singbox 进菜单。"
    if [ "${interactive}" -eq 1 ]; then
        # 交互安装完直接进查看节点选项（链接/YAML/返回），
        # 不用再运行 singbox 选择；选链接时含防火墙提醒。
        menu_show_nodes || true
    else
        print_client_info
        firewall_reminder
    fi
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
    local mode
    mode="$(printf '%s' "${1:-links}" | tr 'A-Z' 'a-z')"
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
        pass) DOCTOR_PASS=$((DOCTOR_PASS + 1)); printf '✓ %s：%s\n\n' "$2" "$3" ;;
        warn) DOCTOR_WARN=$((DOCTOR_WARN + 1)); printf '⚠ %s：%s\n\n' "$2" "$3" ;;
        *)    DOCTOR_FAIL=$((DOCTOR_FAIL + 1)); printf '✗ %s：%s\n\n' "$2" "$3" ;;
    esac
}

doctor_service() {
    # $1 unit, $2 显示名, $3 是否必需（1/0）
    local state
    state="$(service_state "$1")"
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
    elif ! command -v ss >/dev/null 2>&1; then
        doctor_report warn "$3" "缺少 ss（iproute2），无法核实端口监听"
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
    # $1 证书路径, $2 显示名, $3 所需域名逗号列表（可空）。
    # 查到期 + SAN 精确覆盖 + issuer（自签判失败：客户端
    # 不信任；非自签报出 issuer 供核对）。
    local end epoch now days
    if [ ! -f "$1" ]; then
        doctor_report fail "$2" "证书文件不存在: $1"
        return 0
    fi
    end="$(cert_enddate "$1")"
    epoch="$(date -d "${end}" +%s 2>/dev/null || printf '')"
    if [ -z "${epoch}" ]; then
        doctor_report fail "$2" "无法解析到期时间（${end:-未知}，证书可能损坏）"
        return 0
    fi
    now="$(date +%s)"
    days=$(( (epoch - now) / 86400 ))
    local issuer sans want problems="" level=pass
    issuer="$(cert_issuer "$1")"
    if cert_self_signed "$1"; then
        problems="${problems}自签证书（issuer=subject=${issuer:-解析失败}，客户端不信任，须重签公共 CA 证书）；"
        level=fail
    fi
    if [ -n "${3:-}" ]; then
        sans="$(cert_sans "$1" | sort -u | paste -sd, -)"
        want="$(printf '%s' "$3" | tr ',' '\n' | tr 'A-Z' 'a-z' \
            | sort -u | paste -sd, -)"
        if [ "${sans}" != "${want}" ]; then
            problems="${problems}SAN 不精确覆盖（证书 ${sans:-无}，需要 ${want}）；"
            level=fail
        fi
    fi
    if [ "${days}" -lt 0 ]; then
        problems="${problems}已过期（${end}）；"
        level=fail
    elif [ "${days}" -le 30 ]; then
        problems="${problems}剩余 ${days} 天（${end}），续期定时器应自动处理；"
        [ "${level}" = "pass" ] && level=warn
    fi
    if [ "${level}" = "pass" ]; then
        doctor_report pass "$2" \
            "剩余 ${days} 天（${end}），SAN ${sans:-$(cert_sans "$1" | paste -sd, -)}，issuer ${issuer:-未知}"
    else
        doctor_report "${level}" "$2" "${problems}issuer ${issuer:-未知}"
    fi
}

doctor_min_cert_days() {
    # 在用证书组里最小剩余天数；无证书组/文件缺失/解析失败返回 1。
    local group domains cert key days min=""
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        [ -f "${cert}" ] || return 1
        days="$(cert_days_left "${cert}")" || return 1
        case "${days}" in ''|*[!0-9-]*) return 1 ;; esac
        if [ -z "${min}" ] || [ "${days}" -lt "${min}" ]; then
            min="${days}"
        fi
    done <<EOF_DMC
$(cert_groups)
EOF_DMC
    [ -n "${min}" ] || return 1
    printf '%s' "${min}"
}

doctor_status_file() {
    # $1 状态文件, $2 显示名, $3 是否必需, $4 定时器 unit（可空）,
    # $5=1 时暂无记录还须证书剩余 >30 天（续期用；DDNS 与证书
    # 无关不传）。新装定时器尚未首跑属正常，不报 ⚠ 假警报：
    # 定时器正常（续期再加证书 >30 天）显示 ✓ 并注明尚未首跑，
    # 只有定时器异常或证书临期/无法核实才 ⚠。
    local content mtime age timer_state min_days
    if [ "$3" != "1" ]; then
        doctor_report pass "$2" "未启用（当前功能不需要）"
        return 0
    fi
    if [ ! -f "$1" ]; then
        if [ -n "${4:-}" ]; then
            timer_state="$(service_state "$4")"
            if [ "${timer_state}" != "active" ]; then
                doctor_report warn "$2" \
                    "暂无记录，且定时器 $4 状态 ${timer_state}，无法自动运行（journalctl -u $4 查看）"
                return 0
            fi
        fi
        if [ "${5:-}" = "1" ]; then
            if ! min_days="$(doctor_min_cert_days)"; then
                doctor_report warn "$2" \
                    "暂无记录，且证书到期无法核实，无法确认续期是否来得及"
                return 0
            fi
            if [ "${min_days}" -le 30 ]; then
                doctor_report warn "$2" \
                    "暂无记录，且证书剩余 ${min_days} 天（≤30 天），请确认续期定时器能跑通"
                return 0
            fi
            doctor_report pass "$2" \
                "暂无记录（定时器尚未首跑，定时器正常，证书剩余 ${min_days} 天，下个周期自动运行）"
            return 0
        fi
        if [ -n "${4:-}" ]; then
            doctor_report pass "$2" \
                "暂无记录（定时器尚未首跑，定时器正常，下个周期自动运行）"
        else
            doctor_report warn "$2" "暂无记录（定时器尚未运行）"
        fi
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
        if feature_enabled tunnel; then
            doctor_report pass "黄云状态" "仅启用 Tunnel（黄云状态见下方 Tunnel 项）"
        else
            doctor_report pass "黄云状态" "免域名模式，不需要"
        fi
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
        ip="$(unset no_proxy NO_PROXY; with_progress_tty "真连测试查出口 IP" \
            curl -fsS --socks5-hostname "127.0.0.1:${port}" \
            --connect-timeout 3 --max-time "${SINGBOX_LITE_TEST_TIMEOUT:-8}" \
            "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if validate_ipv4 "${ip}" || validate_ipv6 "${ip}"; then
            printf '%s' "${ip}"
            return 0
        fi
    done
    return 1
}

kill_wait_timeout() {
    # $1 pid：TERM 后限时等待，超时 KILL 再限时等待，绝不无限
    # wait（临时 sing-box 若忽略 TERM，test-nodes/doctor 会挂死）。
    # 子进程变僵尸时 kill -0 仍成功，靠 /proc 状态 Z 判定已退。
    local pid="$1" tries="${SINGBOX_LITE_KILL_TRIES:-30}" i=0 state=""
    case "${tries}" in ''|*[!0-9]*) tries=30 ;; esac
    tries="$(normalize_number "${tries}")"
    kill "${pid}" 2>/dev/null || true
    while [ "${i}" -lt "${tries}" ]; do
        kill -0 "${pid}" 2>/dev/null || break
        state="$(cat "/proc/${pid}/stat" 2>/dev/null || true)"
        state="${state##*) }"; state="${state%% *}"
        [ "${state}" = "Z" ] && break
        i=$((i + 1)); sleep 0.1
    done
    if kill -0 "${pid}" 2>/dev/null; then
        state="$(cat "/proc/${pid}/stat" 2>/dev/null || true)"
        state="${state##*) }"; state="${state%% *}"
        if [ "${state}" != "Z" ]; then
            kill -9 "${pid}" 2>/dev/null || true
            i=0
            while [ "${i}" -lt "${tries}" ]; do
                kill -0 "${pid}" 2>/dev/null || break
                state="$(cat "/proc/${pid}/stat" 2>/dev/null || true)"
                state="${state##*) }"; state="${state%% *}"
                [ "${state}" = "Z" ] && break
                i=$((i + 1)); sleep 0.1
            done
        fi
    fi
    wait "${pid}" 2>/dev/null || true
    return 0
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
    kill_wait_timeout "${pid}"
    [ -n "${ip}" ] || return 1
    printf '%s' "${ip}"
}

warp_egress_ip() {
    # 经 WARP endpoint 查出口 IP（临时客户端，只读）。输出 IP 或失败。
    make_tmp
    local dir port config
    dir="$(mktemp -d "${TMP_DIR}/warp-doctor.XXXXXX")" || return 1
    chmod 700 "${dir}"
    port="$(pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" tcp)" || { rm -rf "${dir}"; return 1; }
    config="${dir}/client.json"
    local dns_line="" resolver_part=""
    if singbox_supports_modern_dns; then
        dns_line='  "dns": { "servers": [ { "type": "local", "tag": "local" } ], "final": "local" },'
        resolver_part=', "default_domain_resolver": "local"'
    fi
    cat > "${config}" <<EOF
{
  "log": { "level": "error" },${dns_line:+
${dns_line}}
  "inbounds": [
    { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": ${port} }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "endpoints": [
    $(warp_endpoint_json)
  ],
  "route": { "final": "warp"${resolver_part} }
}
EOF
    chmod 600 "${config}"
    local ip
    ip="$(run_temp_singbox_client "${config}" "${port}" || true)"
    rm -rf "${dir}"
    [ -n "${ip}" ] || return 1
    printf '%s' "${ip}"
}

doctor_cdn_preferred() {
    # 优选地址可用性（只读探测）：域名查解析+HTTPS；IP 且
    # 启用 CDN 时拿 CDN 域名验边缘授权（1034）。只警告。
    if ! feature_enabled cdn && ! feature_enabled tunnel; then
        doctor_report pass "优选地址" "未启用 CDN/Tunnel，不需要"
        return 0
    fi
    local addr="${CFG_CDN_PREFERRED_DOMAIN:-${DEFAULT_CDN_PREFERRED_DOMAIN}}"
    local port="${CFG_CDN_PREFERRED_PORT:-443}"
    if preferred_is_ip "${addr}"; then
        if feature_enabled cdn && [ -n "${CFG_CDN_DOMAIN}" ]; then
            local code
            code="$(check_preferred_ip "${addr}" "${port}" "${CFG_CDN_DOMAIN}")"
            case "${code}" in
                2*|3*) doctor_report pass "优选地址" "${addr}:${port} 对 ${CFG_CDN_DOMAIN} 可用（HTTP ${code}）" ;;
                403) doctor_report warn "优选地址" "${addr}:${port} 对 ${CFG_CDN_DOMAIN} 返回 403（疑似 1034 未授权），CDN 节点可能不通；主菜单可检验优选 IP" ;;
                *) doctor_report warn "优选地址" "${addr}:${port} 对 ${CFG_CDN_DOMAIN} 探测异常（HTTP ${code}）" ;;
            esac
        else
            doctor_report pass "优选地址" "${addr}:${port}（仅 Tunnel，不受 1034 影响）"
        fi
        return 0
    fi
    if ! getent ahosts "${addr}" >/dev/null 2>&1; then
        doctor_report warn "优选地址" \
            "${addr} 解析失败，CDN/Tunnel 节点可能连不上；可用 singbox set-cdn-preferred-domain 换优选地址"
  ./install.sh check-preferred-ip <IP[:端口]>   检验优选 IP 对 CDN 域名是否可用（1034）
        return 0
    fi
    local code
    code="$(with_progress_tty "探测优选地址" \
        curl -sS --noproxy '*' --connect-timeout 3 --max-time 8 \
        -o /dev/null -w '%{http_code}' "https://${addr}:${port}/" 2>/dev/null \
        || printf '000')"
    if [ -n "${code}" ] && [ "${code}" != "000" ]; then
        doctor_report pass "优选地址" "${addr}:${port} 解析与 HTTPS 连通（HTTP ${code}）"
    else
        doctor_report warn "优选地址" \
            "${addr}:${port} HTTPS 连不上（本机网络或优选地址失效），CDN/Tunnel 节点可能受影响；可用 singbox set-cdn-preferred-domain 换优选地址"
    fi
    return 0
}

doctor_tunnel() {
    if ! feature_enabled tunnel; then
        doctor_report pass "Tunnel" "未启用（可选功能，不选不装 cloudflared/不建隧道）"
        return 0
    fi
    if [ ! -x "${CLOUDFLARED_BIN}" ]; then
        doctor_report fail "Tunnel" "cloudflared 二进制缺失: ${CLOUDFLARED_BIN}（运行 singbox repair 补装）"
        return 0
    fi
    if [ ! -s "${TUNNEL_TOKEN_PATH}" ]; then
        doctor_report fail "Tunnel" "运行 token 文件缺失/为空: ${TUNNEL_TOKEN_PATH}（运行 singbox repair）"
        return 0
    fi
    local mode
    mode="$(stat -c '%a' "${TUNNEL_TOKEN_PATH}" 2>/dev/null || printf '?')"
    if [ "${mode}" != "600" ]; then
        doctor_report warn "Tunnel" "token 文件权限 ${mode}（应为 600）"
        return 0
    fi
    # CF 侧只读核实：隧道状态 + DNS CNAME 橙云指向本隧道
    if [ -z "${CFG_TOKEN}" ] || [ -z "${CFG_CF_ACCOUNT_ID}" ] || [ -z "${CFG_TUNNEL_ID}" ]; then
        doctor_report warn "Tunnel" "本地 cloudflared $(cloudflared_current_version) 就位，但缺 Token/账户/隧道 ID，无法核实 Cloudflare 侧"
        return 0
    fi
    local resp status
    resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}" 2>/dev/null || true)"
    status="$(printf '%s' "${resp}" | jq -r '.result.status // empty' 2>/dev/null || true)"
    if [ -z "${status}" ]; then
        doctor_report warn "Tunnel" "Cloudflare 隧道状态查不到（Token 权限/网络），本地服务见上"
        return 0
    fi
    local zone_id dns_resp dns_ok=0
    zone_id="$(doctor_cf_zone_id "${CFG_TUNNEL_ZONE:-${CFG_ZONE}}")"
    if [ -n "${zone_id}" ]; then
        dns_resp="$(cf_api_raw GET "/zones/${zone_id}/dns_records?type=CNAME&name=$(url_encode "${CFG_TUNNEL_DOMAIN}")" 2>/dev/null || true)"
        printf '%s' "${dns_resp}" | jq -e --arg t "${CFG_TUNNEL_ID}.cfargotunnel.com" \
            'any(.result[]?; .content == $t and .proxied == true)' >/dev/null 2>&1 \
            && dns_ok=1
    fi
    # ingress 路径分流核实：秘密路径 -> WS 入站、其余 -> 伪装站/404。
    # 旧版 ingress（整域名进 WS 入站，根路径 bad path 掐断）在此
    # 报 warn 并指 repair 同步，存量升级后能发现未迁移。
    local ing_resp ing_ok=0
    ing_resp="$(cf_api_raw GET "/accounts/${CFG_CF_ACCOUNT_ID}/cfd_tunnel/${CFG_TUNNEL_ID}/configurations" 2>/dev/null || true)"
    if printf '%s' "${ing_resp}" | jq -e \
        --argjson want "$(cf_tunnel_ingress_body | jq -c '.config.ingress')" \
        '.result.config.ingress == $want' >/dev/null 2>&1; then
        ing_ok=1
    fi
    if [ "${status}" = "healthy" ] && [ "${dns_ok}" -eq 1 ] && [ "${ing_ok}" -eq 1 ]; then
        doctor_report pass "Tunnel" "${CFG_TUNNEL_NAME} healthy，${CFG_TUNNEL_DOMAIN} CNAME 橙云指向本隧道，秘密路径进节点、其余路径回伪装站，cloudflared $(cloudflared_current_version)"
    elif [ "${dns_ok}" -eq 1 ] && [ "${ing_ok}" -ne 1 ]; then
        doctor_report warn "Tunnel" "隧道状态 ${status}、DNS 正常，但 ingress 不是路径分流（秘密路径进节点、其余回伪装站），多半是旧版 ingress 未同步；运行 singbox repair 同步"
    elif [ "${dns_ok}" -ne 1 ]; then
        doctor_report fail "Tunnel" "隧道状态 ${status}，但 ${CFG_TUNNEL_DOMAIN} CNAME 未橙云指向本隧道（运行 singbox repair 同步）"
    else
        doctor_report warn "Tunnel" "隧道状态 ${status}（期望 healthy），DNS 正常；查 journalctl -u singbox-lite-cloudflared"
    fi
}

doctor_warp() {
    if [ "${CFG_WARP_ENABLED}" != "1" ]; then
        doctor_report pass "WARP" "未启用（可选功能）"
        return 0
    fi
    if ! warp_active; then
        doctor_report fail "WARP" "已启用但实际未生效：$(warp_ready_problem)"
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

doctor_clock() {
    # 时钟同步：SS2022（时间戳 PSK 校验）/Reality/证书对偏差
    # 敏感。timedatectl 报 NTP 同步状态；systemd-timesyncd 时
    # timesync-status 还能报 Offset 偏差，一并提示。
    if ! command -v timedatectl >/dev/null 2>&1; then
        doctor_report warn "时钟同步" "无 timedatectl，无法核实 NTP 同步状态（SS2022/Reality/证书对时钟偏差敏感）"
        return 0
    fi
    local synced offset=""
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    offset="$(timedatectl timesync-status 2>/dev/null \
        | sed -n 's/^[[:space:]]*Offset:[[:space:]]*//p' | head -n 1)"
    case "${synced}" in
        yes)
            doctor_report pass "时钟同步" \
                "NTP 已同步${offset:+，偏差 Offset ${offset}}"
            ;;
        no)
            doctor_report warn "时钟同步" \
                "NTP 未同步${offset:+，偏差 Offset ${offset}}，SS2022/Reality/证书可能异常；可运行 timedatectl set-ntp true 或检查 chrony/systemd-timesyncd"
            ;;
        *)
            doctor_report warn "时钟同步" \
                "无法确认 NTP 同步状态（timedatectl 输出 ${synced:-空}），SS2022/Reality/证书对时钟偏差敏感，请手动核对系统时间"
            ;;
    esac
}

doctor_cdn_origin_exposure() {
    # CDN 回源端口已决定全网开放（不维护 Cloudflare IP 段限制，
    # 网段表过期误伤回源的代价大于收益）；防护靠秘密 WS 路径
    # +UUID 凭据，非秘密路径只返回伪装站/404。doctor 如实说明，
    # 不再警告/提示收紧。
    if ! feature_enabled cdn; then
        doctor_report pass "CDN 回源暴露" "未启用 CDN，不需要"
    elif [ "${CFG_CDN_ORIGIN_PORT}" = "${CFG_PORT}" ]; then
        doctor_report pass "CDN 回源暴露" \
            "回源与主端口 ${CFG_PORT} 共用、全网开放；防护靠秘密 WS 路径+UUID 凭据，非秘密路径只返回伪装站/404"
    else
        doctor_report pass "CDN 回源暴露" \
            "回源端口 ${CFG_CDN_ORIGIN_PORT}/TCP 全网开放（已决定不限制 Cloudflare IP 段）；防护靠秘密 WS 路径+UUID 凭据，非秘密路径只返回伪装站/404"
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

doctor_reality_inner() {
    # Reality 内层核对：状态 REALITY_INNER 与现行配置入站
    # type 一致、绑定出站凭据存在。只读，不回显凭据值。
    feature_enabled reality || return 0
    local inner want_type field name missing=""
    inner="$(reality_inner)"
    case "${inner}" in
        vless) want_type="vless"; field="uuid" ;;
        anytls) want_type="anytls"; field="reality_anytls_password" ;;
        *)
            doctor_report fail "Reality 内层" \
                "REALITY_INNER 不合法: ${inner}（可选 vless/anytls）"
            return 0 ;;
    esac
    for name in $(bound_outbounds_for reality); do
        [ -n "$(cred_field "${name}" "${field}")" ] \
            || missing="${missing:+${missing},}${name}"
    done
    if [ -n "${missing}" ]; then
        doctor_report fail "Reality 内层" \
            "内层 $(reality_inner_display)，出站 ${missing} 缺少凭据字段 ${field}（singbox repair 或 reset-credentials reality 修复）"
        return 0
    fi
    local cfg_type=""
    if [ -f "${CONFIG_PATH}" ]; then
        cfg_type="$(jq -r '[.inbounds[]? | select(.tag == "vless-reality-in")][0].type // ""' \
            "${CONFIG_PATH}" 2>/dev/null || true)"
    fi
    if [ -z "${cfg_type}" ]; then
        doctor_report warn "Reality 内层" \
            "内层 $(reality_inner_display)，现行配置无 vless-reality-in 入站（运行 singbox repair 重生成）"
    elif [ "${cfg_type}" != "${want_type}" ]; then
        doctor_report fail "Reality 内层" \
            "状态内层 $(reality_inner_display) 与现行配置入站 type=${cfg_type} 不一致（运行 singbox repair 重生成）"
    else
        doctor_report pass "Reality 内层" \
            "$(reality_inner_display)（入站 type=${cfg_type}，凭据齐全）"
    fi
}

doctor_run() {
    DOCTOR_PASS=0; DOCTOR_WARN=0; DOCTOR_FAIL=0
    printf 'singbox-lite 健康自检（只读）\n\n'
    doctor_service ${UNIT_SINGBOX} "sing-box 服务" 1
    if needs_nginx; then
        doctor_service ${UNIT_NGINX} "nginx 服务" 1
    else
        doctor_service ${UNIT_NGINX} "nginx 服务" 0
    fi
    if feature_enabled tunnel; then
        doctor_service ${UNIT_CLOUDFLARED} "cloudflared 服务" 1
        doctor_port tcp "${INTERNAL_TUNNEL_WS_PORT}" "Tunnel WS 内部入站"
        if feature_enabled camo && ! feature_enabled hy2; then
            doctor_port tcp "${INTERNAL_HTTP_PORT}" "内部伪装站（Tunnel 回落）"
        fi
    else
        doctor_service ${UNIT_CLOUDFLARED} "cloudflared 服务" 0
    fi
    if needs_cf_cert; then
        doctor_service ${UNIT_DDNS_TIMER} "DDNS 定时器" 1
        doctor_service ${UNIT_RENEW_TIMER} "续期定时器" 1
    else
        doctor_service ${UNIT_DDNS_TIMER} "DDNS 定时器" 0
        doctor_service ${UNIT_RENEW_TIMER} "续期定时器" 0
    fi
    if needs_nginx; then
        doctor_port tcp "${CFG_PORT}" "主端口（SNI 分流）"
    elif feature_enabled reality; then
        doctor_port tcp "${CFG_PORT}" "主端口（Reality 直听）"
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
    doctor_hijack
    if needs_cf_cert; then
        # 按证书组逐组查（分主域名时伪装/CDN 两张，CDN 禁用
        # 时 cert_groups 不含 CDN 组，不查不在用的证书）
        local dc_group dc_domains dc_cert dc_key dc_label
        while IFS='|' read -r dc_group dc_domains dc_cert dc_key; do
            [ -n "${dc_group}" ] || continue
            case "${dc_group}" in
                camo) dc_label="伪装证书" ;;
                cdn) dc_label="CDN 证书" ;;
                *) dc_label="主证书" ;;
            esac
            doctor_cert "${dc_cert}" "${dc_label}" "${dc_domains}"
        done <<EOF_DC
$(cert_groups)
EOF_DC
    elif feature_enabled tunnel; then
        doctor_report pass "证书" "仅 Tunnel（边缘 TLS），不需要本机证书"
    else
        doctor_report pass "证书" "免域名模式，不需要"
    fi
    needs_cf_cert && doctor_stale_acme
    if needs_cf_cert; then
        doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 1 \
            ${UNIT_DDNS_TIMER}
        doctor_status_file "${RENEW_STATUS_PATH}" "续期最近结果" 1 \
            ${UNIT_RENEW_TIMER} 1
        if [ -e "${RENEW_RELOAD_FAIL_PATH}" ]; then
            doctor_report fail "续期后重载" "$(cat "${RENEW_RELOAD_FAIL_PATH}" 2>/dev/null)"
        fi
    else
        doctor_status_file "${DDNS_STATUS_PATH}" "DDNS 最近结果" 0
    fi
    doctor_yellow_cloud
    doctor_cdn_preferred
    if feature_enabled camo; then
        local code
        code="$(with_progress_tty "探测伪装站" \
            curl -sS --noproxy '*' --connect-timeout 3 --max-time 8 \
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
    doctor_reality_inner
    doctor_warp
    doctor_tunnel
    doctor_cdn_origin_exposure
    doctor_clock
    doctor_resources
    printf '汇总: ✓ %d 项，⚠ %d 项，✗ %d 项\n\n' \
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
            if reality_inner_anytls; then
                cat <<EOF
{
  "type": "anytls", "tag": "proxy",
  "server": "$(json_escape "${addr}")", "server_port": ${CFG_PORT},
  "password": "$(json_escape "$(cred_field "${name}" reality_anytls_password)")",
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
            else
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
            fi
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
                obfs="$(hy2_obfs_json),"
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
  "server": "$(json_escape "${CFG_CDN_PREFERRED_DOMAIN}")", "server_port": ${CFG_CDN_PREFERRED_PORT:-443},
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
        tunnel)
            cat <<EOF
{
  "type": "vless", "tag": "proxy",
  "server": "$(json_escape "${CFG_CDN_PREFERRED_DOMAIN}")", "server_port": ${CFG_CDN_PREFERRED_PORT:-443},
  "uuid": "$(json_escape "$(cred_field "${name}" tunnel_uuid)")",
  "tls": {
    "enabled": true,
    "server_name": "$(json_escape "${CFG_TUNNEL_DOMAIN}")",
    "utls": { "enabled": true, "fingerprint": "chrome" }
  },
  "transport": {
    "type": "ws",
    "path": "$(json_escape "${CFG_TUNNEL_PATH}")",
    "headers": { "Host": "$(json_escape "${CFG_TUNNEL_DOMAIN}")" }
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
    port="$(pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" tcp)" || { rm -rf "${dir}"; return 1; }
    config="${dir}/client.json"
    local dns_line="" resolver_part=""
    if singbox_supports_modern_dns; then
        dns_line='  "dns": { "servers": [ { "type": "local", "tag": "local" } ], "final": "local" },'
        resolver_part=', "default_domain_resolver": "local"'
    fi
    {
        printf '{\n  "log": { "level": "error" },\n'
        [ -n "${dns_line}" ] && printf '%s\n' "${dns_line}"
        printf '  "inbounds": [ { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": %s } ],\n' "${port}"
        printf '  "outbounds": [\n'
        node_client_outbound_json "${proto}" "${name}" "${addr}"
        printf '  ],\n  "route": { "final": "proxy"%s }\n}\n' "${resolver_part}"
    } > "${config}"
    chmod 600 "${config}"
    start="$(date +%s)"
    ip="$(with_progress_tty "真连测试节点 ${display}" \
        run_temp_singbox_client "${config}" "${port}" || true)"
    end="$(date +%s)"; elapsed=$((end - start))
    rm -rf "${dir}"
    if [ -n "${ip}" ]; then
        printf '✓ %s：通，出口 IP %s，耗时 %ss\n\n' "${display}" "${ip}" "${elapsed}"
        return 0
    fi
    printf '✗ %s：不通（连接/握手或出口查询失败），耗时 %ss\n\n' "${display}" "${elapsed}"
    return 1
}

ip_region_lookup() {
    # $1 出口 IP。输出国家/地区（尽力而为）；失败输出空，
    # 不算测试失败。SINGBOX_LITE_NO_GEO=1 跳过查询。
    [ "${SINGBOX_LITE_NO_GEO:-0}" = "1" ] && return 0
    local region=""
    region="$(with_progress_tty "查询出口地区" \
        curl -fsS --noproxy '*' --connect-timeout 3 --max-time 5 \
        "https://ipapi.co/$1/country_name/" 2>/dev/null \
        | tr -d '\r' | head -n 1 || true)"
    case "${region}" in
        ''|*[!A-Za-z\ \'-]*)
            # 只接受纯文本地名，HTML/JSON/错误页一律丢弃
            printf ''
            ;;
        *)
            [ "${#region}" -le 60 ] && printf '%s' "${region}" || printf ''
            ;;
    esac
}

outbound_egress_ip() {
    # $1 outbound JSON 文件。添加前真连测试：临时 sing-box 客户端
    # 以该出站为 final 查出口 IP（复用 test-nodes 机制，凭据只进
    # 0600 临时配置，超时有界）。输出出口 IP。
    # 返回: 0 通 / 1 不通 / 2 无法测试（sing-box 二进制未就位且
    # 类型不能用 curl 直测，如安装早期尚未下载二进制）。
    local file="$1" otype bin=""
    otype="$(jq -r '.type // ""' "${file}" 2>/dev/null || true)"
    if [ -x "${BIN_PATH}" ]; then
        bin="${BIN_PATH}"
    else
        bin="$(command -v sing-box 2>/dev/null || true)"
    fi
    if [ -z "${bin}" ]; then
        # 无 sing-box 时 socks/http 可用 curl 直测，其余类型跳过
        case "${otype}" in
            socks|http)
                local host port user pass
                host="$(jq -r '.server // ""' "${file}")"
                port="$(jq -r '.server_port // ""' "${file}")"
                user="$(jq -r '.username // ""' "${file}")"
                pass="$(jq -r '.password // ""' "${file}")"
                curl_via_proxy_ip "${otype}" "${host}" "${port}" \
                    "${user}" "${pass}"
                return $?
                ;;
            *)
                return 2
                ;;
        esac
    fi
    make_tmp
    local dir port config ip="" saved_bin="${BIN_PATH}"
    # 先切到实际找到的二进制，版本检测（modern dns）才读对版本
    BIN_PATH="${bin}"
    dir="$(mktemp -d "${TMP_DIR}/outbound-test.XXXXXX")" \
        || { BIN_PATH="${saved_bin}"; return 1; }
    chmod 700 "${dir}"
    port="$(pick_free_port "${RANDOM_PORT_MIN}" "${RANDOM_PORT_MAX}" tcp)" \
        || { BIN_PATH="${saved_bin}"; rm -rf "${dir}"; return 1; }
    config="${dir}/client.json"
    local dns_line="" resolver_part=""
    if singbox_supports_modern_dns; then
        dns_line='  "dns": { "servers": [ { "type": "local", "tag": "local" } ], "final": "local" },'
        resolver_part=', "default_domain_resolver": "local"'
    fi
    # 出站对象改 tag=proxy、去掉 detour（临时配置里没有链式目标）；
    # wireguard 按 endpoint 注入，与正式配置生成一致。
    if [ "${otype}" = "wireguard" ]; then
        {
            printf '{\n  "log": { "level": "error" },\n'
            [ -n "${dns_line}" ] && printf '%s\n' "${dns_line}"
            printf '  "inbounds": [ { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": %s } ],\n' "${port}"
            printf '  "outbounds": [ { "type": "direct", "tag": "direct" } ],\n'
            printf '  "endpoints": [ '
            jq -c '.tag = "proxy" | del(.detour)' "${file}"
            printf ' ],\n  "route": { "final": "proxy"%s }\n}\n' "${resolver_part}"
        } > "${config}"
    else
        {
            printf '{\n  "log": { "level": "error" },\n'
            [ -n "${dns_line}" ] && printf '%s\n' "${dns_line}"
            printf '  "inbounds": [ { "type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": %s } ],\n' "${port}"
            printf '  "outbounds": [ '
            jq -c '.tag = "proxy" | del(.detour)' "${file}"
            printf ' ],\n  "route": { "final": "proxy"%s }\n}\n' "${resolver_part}"
        } > "${config}"
    fi
    chmod 600 "${config}"
    ip="$(run_temp_singbox_client "${config}" "${port}" || true)"
    BIN_PATH="${saved_bin}"
    rm -rf "${dir}"
    [ -n "${ip}" ] || return 1
    printf '%s' "${ip}"
}

declare -A OUTBOUND_PREADD_TESTED=()
outbound_preadd_check() {
    # $1 outbound JSON 文件, $2 出站名。添加非 direct 出站保存前
    # 真连测试：通则显示出口 IP/地区直接保存；不通时交互编号
    # 询问 1 仍添加 / 2 取消（回车默认取消），非交互只提示不
    # 阻止。同一文件本进程只测一次（安装流程多处调用不重复测）。
    # 返回 0 继续添加 / 1 取消这条。输出不回显凭据。
    [ "${SINGBOX_LITE_NO_OUTBOUND_TEST:-0}" = "1" ] && return 0
    local file="$1" name="$2" hash="" ip="" rc=0 region=""
    hash="$(sha256sum "${file}" 2>/dev/null | cut -d' ' -f1)"
    if [ -n "${hash}" ] && [ -n "${OUTBOUND_PREADD_TESTED[${hash}]:-}" ]; then
        return 0
    fi
    ip="$(with_progress "真连测试出站 ${name}（查出口 IP）" \
        outbound_egress_ip "${file}")" || rc=$?
    if [ "${rc}" -eq 0 ] && [ -n "${ip}" ]; then
        region="$(ip_region_lookup "${ip}")"
        log "✓ 出站 ${name} 真连测试通过：出口 IP ${ip}${region:+（${region}）}"
        [ -n "${hash}" ] && OUTBOUND_PREADD_TESTED["${hash}"]=1
        return 0
    fi
    if [ "${rc}" -eq 2 ]; then
        log "出站 ${name} 暂未真连测试（sing-box 二进制尚未就位；装好后可用 singbox test-nodes 验证）。"
        [ -n "${hash}" ] && OUTBOUND_PREADD_TESTED["${hash}"]=1
        return 0
    fi
    if [ ! -t 0 ] || [ "${ASSUME_YES}" -eq 1 ]; then
        warn "出站 ${name} 真连测试不通（连接/握手或出口查询失败）；非交互模式照常添加，装好后可用 singbox test-nodes 复查。"
        [ -n "${hash}" ] && OUTBOUND_PREADD_TESTED["${hash}"]=1
        return 0
    fi
    local answer=""
    while :; do
        if ! menu_choose \
            "✗ 出站 ${name} 真连测试不通（连接/握手或出口查询失败）。" \
            '2' '取消' '选择（回车=2）: ' \
            '1) 仍添加' '2) 取消这条出站（默认）'; then
            printf '已取消这条出站。\n\n' >&2
            return 1
        fi
        answer="${MENU_CHOICE}"
        case "${answer}" in
            1)
                [ -n "${hash}" ] && OUTBOUND_PREADD_TESTED["${hash}"]=1
                return 0
                ;;
            2|'')
                printf '已取消这条出站。\n\n' >&2
                return 1
                ;;
            *)
                invalid_input '请选 1 或 2（回车=2）。' >&2
                ;;
        esac
    done
}

test_nodes_run() {
    # 逐个测节点池每个绑定组合（含 v4/v6 变体与 CDN 优选域名）。
    [ -x "${BIN_PATH}" ] || die "找不到 sing-box 二进制 ${BIN_PATH}，无法自测。"
    local total=0 passed=0 proto name display variants variant suffix addr nname
    printf '节点连通性自测（本机 sing-box 客户端逐个连接，目标为公网 IP 查询服务）\n\n'
    for proto in "${DIRECT_PROTOCOL_LIST[@]}"; do
        feature_enabled "${proto}" || continue
        case "${proto}" in
            reality)
                if reality_inner_anytls; then
                    display="AnyTLS-Reality"
                else
                    display="Reality"
                fi ;;
            anytls) display="AnyTLS" ;;
            hy2) display="Hy2" ;;
            ss2022) display="SS2022" ;;
        esac
        for name in $(bound_outbounds_for "${proto}"); do
            variants=""
            [ -n "${CFG_PUBLIC_IPV4}" ] && variants="${variants} v4:${CFG_PUBLIC_IPV4}"
            [ -n "${CFG_PUBLIC_IPV6}" ] && variants="${variants} v6:${CFG_PUBLIC_IPV6}"
            if [ -z "${variants}" ]; then
                # 无公网 IP 时不拿 127.0.0.1 冒充节点地址测出假通。
                printf '⚠ %s-%s：无公网 IP 记录，跳过（不测 127.0.0.1；先运行 singbox ddns 或 repair 更新公网 IP）\n\n' \
                    "${display}" "${name}"
                continue
            fi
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
    if feature_enabled tunnel; then
        for name in $(bound_outbounds_for tunnel); do
            nname="$(node_name Tunnel "${name}" "")"
            total=$((total + 1))
            if test_one_node tunnel "${name}" "${CFG_CDN_PREFERRED_DOMAIN}" "${nname}"; then
                passed=$((passed + 1))
            fi
        done
    fi
    if [ "${total}" -eq 0 ]; then
        printf '节点池为空，没有可测节点（先绑定出站与入站协议）。\n\n'
        return 1
    fi
    printf '汇总: %d/%d 个节点通\n\n' "${passed}" "${total}"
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
    local yn=0
    ask_yes_no "现在自测每个节点连通性（singbox test-nodes）？" n || yn=$?
    # EOF(2) 按取消，不自测
    [ "${yn}" -eq 0 ] && { test_nodes_run || true; }
    return 0
}

cmd_logs() {
    # $1 singbox|nginx|cloudflared|timers（默认 singbox）, $2 行数（默认 50）
    local target lines="${2:-50}"
    target="$(printf '%s' "${1:-singbox}" | tr 'A-Z' 'a-z')"
    case "${target}" in
        singbox|nginx|cloudflared|timers) ;;
        *) die "用法: $0 logs [singbox|nginx|cloudflared|timers] [行数]" ;;
    esac
    case "${lines}" in ''|*[!0-9]*) die "行数不合法: ${lines}（1-1000）" ;; esac
    lines="$(normalize_number "${lines}")"
    if [ "${lines}" -lt 1 ] || [ "${lines}" -gt 1000 ]; then
        die "行数不合法: ${lines}（1-1000）"
    fi
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    command -v journalctl >/dev/null 2>&1 \
        || die "找不到 journalctl，无法查看日志。"
    case "${target}" in
        singbox) journalctl --no-pager -n "${lines}" -u ${UNIT_SINGBOX} ;;
        nginx)   journalctl --no-pager -n "${lines}" -u ${UNIT_NGINX} ;;
        cloudflared) journalctl --no-pager -n "${lines}" -u ${UNIT_CLOUDFLARED} ;;
        timers)  journalctl --no-pager -n "${lines}" \
                     -u ${UNIT_DDNS} -u ${UNIT_RENEW} ;;
    esac
}

menu_logs() {
    local choice="" lines=""
    while :; do
        menu_choose '查看日志:' '0' '返回' '选择: ' \
            '1) sing-box' '2) nginx' '3) DDNS / 证书续期' \
            '4) cloudflared（Tunnel）' '0) 返回' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1|2|3|4)
                printf '显示最近多少行 [50]: '
                prompt_read lines || continue
                case "${lines}" in 0|q|Q) continue ;; esac
                [ -n "${lines}" ] || lines=50
                case "${choice}" in
                    1) cmd_logs singbox "${lines}" || true ;;
                    2) cmd_logs nginx "${lines}" || true ;;
                    3) cmd_logs timers "${lines}" || true ;;
                    4) cmd_logs cloudflared "${lines}" || true ;;
                esac
                ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
    done
}

menu_show_nodes() {
    while :; do
        local choice="" show_labels=('1) 节点链接' '2) Clash YAML')
        feature_enabled ss2022 && show_labels+=('3) 中转 outbound JSON')
        show_labels+=('0) 返回')
        menu_choose '查看现有节点:' '0' '返回' '选择: ' \
            "${show_labels[@]}" || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) print_client_info links; firewall_reminder ;;
            2) print_client_info yaml ;;
            3)
                if feature_enabled ss2022; then
                    print_client_info outbound
                else
                    invalid_input '请重选。'
                fi
                ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
    done
}

RESOLVED_OUTBOUND_FILE=""
resolve_outbound_source() {
    # $1: outbound JSON 文件路径、节点链接或裸格式代理
    # （IP:端口:用户:密码 等）。结果写全局
    # RESOLVED_OUTBOUND_FILE（不用命令替换子 shell：
    # 裸格式私网危险确认记入 DANGER_CONFIRMED_HASHES，
    # 子 shell 退出即丢失，validate 阶段会重复询问）。
    # 失败 die（命令行路径，不回显输入，内含凭据）。
    RESOLVED_OUTBOUND_FILE=""
    case "$1" in
        *://*)
            make_tmp
            RESOLVED_OUTBOUND_FILE="${TMP_DIR}/link-outbound-$$.json"
            parse_outbound_link "$1" "${RESOLVED_OUTBOUND_FILE}" \
                || die "节点链接解析失败，已取消。" ;;
        *)
            if [ -r "$1" ]; then
                RESOLVED_OUTBOUND_FILE="$1"
            else
                make_tmp
                RESOLVED_OUTBOUND_FILE="${TMP_DIR}/link-outbound-$$.json"
                parse_outbound_link "$1" "${RESOLVED_OUTBOUND_FILE}" \
                    || die "出站来源解析失败（不是可读文件、节点链接或裸格式代理），已取消。"
            fi
            ;;
    esac
}

cmd_add_outbound() {
    require_installed
    local name="${1:-}" file="${2:-}" bindings="" bindings_given=0
    [ -n "${name}" ] && [ -n "${file}" ] \
        || die "用法: $0 add-outbound <name> <outbound.json|节点链接|裸格式代理 IP:端口:用户:密码> [--bind reality,anytls|all|none]（添加前真连测试出口；新出站不带 --bind 时交互终端问绑定（回车不绑仅存储）、非交互/--yes 默认仅存储；覆盖已有出站不带 --bind = 保留原绑定；--bind none 清空）"
    validate_outbound_name "${name}" \
        || die "出站名字不合法: ${name}（1-32 位字母/数字/连字符/下划线，不能是 direct）。"
    local exists=0 orphan_cred=0
    [ -f "${OUTBOUNDS_DIR}/${name}.json" ] && exists=1
    if [ "${exists}" -eq 0 ] \
        && { [ -f "${CREDENTIALS_DIR}/${name}.json" ] \
             || [ -f "${CREDENTIALS_DIR}/${name}.json.tmp" ]; }; then
        # 孤儿凭据（出站已删/文件丢失只剩凭据）：同名重加
        # 若直接 gen_credentials 会复活旧 uuid/绑定，
        # 已删节点的旧链接重新可用。明示并丢弃，全新生成。
        orphan_cred=1
        warn "发现出站 ${name} 的孤儿凭据文件（出站文件已不存在），添加时将丢弃旧凭据/绑定并全新生成，旧节点链接不会复活。"
    fi
    resolve_outbound_source "${file}"; file="${RESOLVED_OUTBOUND_FILE}"
    local otype
    otype="$(validate_outbound_json "${file}")" \
        || die "出站 ${name} 校验失败，已取消添加。"
    outbound_preadd_check "${file}" "${name}" || return 1
    # 绑定来源：第三参数 > --bind > 交互询问（仅新出站）> 默认。
    # 覆盖已有出站时默认保留原绑定（与 edit 一致），不擅自清；
    # 显式 --bind none 才清空。调整时已禁用协议旧绑定合并保留。
    if [ $# -ge 3 ]; then
        bindings="$3"; bindings_given=1
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"; bindings_given=1
    elif [ "${exists}" -eq 1 ]; then
        bindings_given=0
    elif [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        bindings="$(prompt_bindings "${name}")" || return 1
        bindings_given=1
    else
        bindings="none"; bindings_given=1
    fi
    local stored_bindings=""
    if [ "${bindings_given}" -eq 1 ]; then
        bindings="$(normalize_bindings "${bindings}")" \
            || die "绑定协议不合法，已取消添加。"
        stored_bindings="${bindings}"
    fi
    if [ "${exists}" -eq 1 ]; then
        confirm "出站 ${name} 已存在，覆盖它？（凭据保留$([ "${bindings_given}" -eq 1 ] && printf '，绑定改为 %s' "${bindings:-未绑定（仅存储）}" || printf '，绑定保留 %s' "$(bindings_display "${name}")")）" || return 1
    fi
    log "将添加中转出站 ${name}: ${otype} -> $(outbound_endpoint_display "${file}")，绑定 $([ "${bindings_given}" -eq 1 ] && printf '%s' "${bindings:-未绑定（仅存储）}" || bindings_display "${name}")；$(outbound_udp_note "${otype}")"
    confirm "确认添加？" || return 1
    begin_change
    install_traps
    mkdir -p "${OUTBOUNDS_DIR}" || die "创建出站目录失败，已回滚。"
    if [ "${orphan_cred}" -eq 1 ]; then
        rm -f "${CREDENTIALS_DIR}/${name}.json" \
            "${CREDENTIALS_DIR}/${name}.json.tmp" \
            "${OUTBOUNDS_DIR}/${name}.json.tmp" \
            || die "清理孤儿凭据失败，已回滚。"
    fi
    jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/new-outbound.json" \
        || die "生成出站文件失败，已回滚。"
    install -m 0600 "${TMP_DIR}/new-outbound.json" "${OUTBOUNDS_DIR}/${name}.json" \
        || die "写入出站文件失败，已回滚。"
    if [ "${bindings_given}" -eq 1 ]; then
        gen_credentials "${name}" "${stored_bindings}" \
            || die "生成出站凭据失败，已回滚。"
    else
        gen_credentials "${name}" || die "生成出站凭据失败，已回滚。"
    fi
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
    validate_outbound_name "${name}" \
        || die "出站名字不合法: ${name}（1-32 位字母/数字/连字符/下划线，不能是 direct）。"
    [ -f "${OUTBOUNDS_DIR}/${name}.json" ] \
        || die "没有名为 ${name} 的中转出站。$0 list-outbounds 查看。"
    resolve_outbound_source "${file}"; file="${RESOLVED_OUTBOUND_FILE}"
    local otype
    otype="$(validate_outbound_json "${file}")" \
        || die "出站 ${name} 校验失败，已取消编辑。"
    if [ $# -ge 3 ]; then
        bindings="$3"; bindings_given=1
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"; bindings_given=1
    fi
    # 绑定校验前置到确认前（确认文案展示最终绑定与服务器）
    local normalized_bindings=""
    if [ "${bindings_given}" -eq 1 ]; then
        normalized_bindings="$(normalize_bindings "${bindings}")" \
            || die "绑定协议不合法，已取消。"
        
    fi
    log "将编辑中转出站 ${name}: ${otype} -> $(outbound_endpoint_display "${file}")，绑定 $([ "${bindings_given}" -eq 1 ] && printf '%s' "${normalized_bindings:-未绑定（仅存储）}" || bindings_display "${name}")"
    confirm "确认编辑出站 ${name}？（节点凭据保留，只换出站参数$([ "${bindings_given}" -eq 1 ] && printf '与绑定')）" || return 1
    begin_change
    install_traps
    jq --arg tag "${name}" '.tag = $tag' "${file}" > "${TMP_DIR}/edit-outbound.json" \
        || die "生成出站文件失败，已回滚。"
    install -m 0600 "${TMP_DIR}/edit-outbound.json" "${OUTBOUNDS_DIR}/${name}.json" \
        || die "写入出站文件失败，已回滚。"
    if [ "${bindings_given}" -eq 1 ]; then
        gen_credentials "${name}" "${normalized_bindings}" \
            || die "生成出站凭据失败，已回滚。"
    else
        gen_credentials "${name}" || die "生成出站凭据失败，已回滚。"
    fi
    finish_change
    log "出站 ${name}（${otype}）已更新，绑定: $(bindings_display "${name}")"
    warn_if_node_pool_empty
    print_client_info
}

outbound_rename_error() {
    # $1 旧名 $2 新名。改名校验（菜单重输与 CLI 共用）：只输出
    # 错误原因并返回 1，通过返回 0。重名含仅剩凭据文件的孤儿
    # 名字，避免改名覆盖掉另一条出站的凭据/绑定。
    local old_name="$1" new_name="$2"
    if [ "${old_name}" = "direct" ]; then
        printf 'direct 是内置出站，不能改名。'
        return 1
    fi
    if ! validate_outbound_name "${old_name}"; then
        printf '出站名字不合法: %s（1-32 位字母/数字/连字符/下划线，不能是 direct）。' "${old_name}"
        return 1
    fi
    if [ ! -f "${OUTBOUNDS_DIR}/${old_name}.json" ]; then
        printf '没有名为 %s 的中转出站。list-outbounds 查看。' "${old_name}"
        return 1
    fi
    if [ "${new_name}" = "${old_name}" ]; then
        printf '新出站名与当前相同: %s，请换一个名字。' "${new_name}"
        return 1
    fi
    if ! validate_outbound_name "${new_name}"; then
        printf '新出站名字不合法: %s（1-32 位字母/数字/连字符/下划线，不能是 direct/proxy/warp/reject）。' "${new_name}"
        return 1
    fi
    if outbound_name_taken "${new_name}" \
        || [ -f "${CREDENTIALS_DIR}/${new_name}.json" ] \
        || [ -f "${CREDENTIALS_DIR}/${new_name}.json.tmp" ] \
        || [ -f "${OUTBOUNDS_DIR}/${new_name}.json.tmp" ]; then
        printf '出站名 %s 已存在，请改名。' "${new_name}"
        return 1
    fi
    return 0
}

cmd_rename_outbound() {
    require_installed
    local old_name="${1:-}" new_name="${2:-}" rename_err=""
    [ -n "${old_name}" ] && [ -n "${new_name}" ] \
        || die "用法: $0 rename-outbound <旧名> <新名>（仅中转出站；绑定与节点凭据保留，节点名同步更新）"
    if ! rename_err="$(outbound_rename_error "${old_name}" "${new_name}")"; then
        die "${rename_err}"
    fi
    # 先把改 tag 后的出站 JSON 备好并校验凭据文件可解析，
    # 文件损坏在确认/事务前就报错，不动现有出站。
    make_tmp
    local renamed_json="${TMP_DIR}/rename-outbound.json"
    jq --arg tag "${new_name}" '.tag = $tag' \
        "${OUTBOUNDS_DIR}/${old_name}.json" > "${renamed_json}" \
        || die "出站 ${old_name} 文件损坏（不是合法 JSON），已取消改名，未做改动。"
    if [ -f "${CREDENTIALS_DIR}/${old_name}.json" ] \
        && ! jq -e 'type == "object"' \
            "${CREDENTIALS_DIR}/${old_name}.json" >/dev/null 2>&1; then
        die "出站 ${old_name} 凭据文件损坏（不是合法 JSON 对象），已取消改名，未做改动。"
    fi
    log "将把中转出站 ${old_name} 改名为 ${new_name}（绑定 $(bindings_display "${old_name}")）"
    confirm "确认改名？（绑定与节点凭据保留，只换出站名/节点名；已导入客户端的旧链接凭据不变仍可用，重新导入才更新显示名）" || return 1
    begin_change
    install_traps
    mkdir -p "${OUTBOUNDS_DIR}" "${CREDENTIALS_DIR}" \
        || die "创建出站/凭据目录失败，已回滚。"
    # 出站文件换名并同步 tag（sing-box outbound/endpoint tag、
    # 入站用户名 auth_user、路由与节点名都由名字生成，配置与
    # nodes.txt 在 finish_change 里按新名重生成）；凭据文件
    # 整体改名，绑定与各协议凭据原样保留。凭据文件缺失的
    # 存量出站按零绑定补建，不凭空生成节点。
    install -m 0600 "${renamed_json}" "${OUTBOUNDS_DIR}/${new_name}.json" \
        || die "写入新名出站文件失败，已回滚。"
    if [ -f "${CREDENTIALS_DIR}/${old_name}.json" ]; then
        mv "${CREDENTIALS_DIR}/${old_name}.json" \
            "${CREDENTIALS_DIR}/${new_name}.json" \
            || die "凭据文件改名失败，已回滚。"
        chmod 600 "${CREDENTIALS_DIR}/${new_name}.json" \
            || die "凭据文件权限设置失败，已回滚。"
    else
        gen_credentials "${new_name}" none \
            || die "生成出站凭据失败，已回滚。"
    fi
    rm -f "${OUTBOUNDS_DIR}/${old_name}.json" \
        "${OUTBOUNDS_DIR}/${old_name}.json.tmp" \
        "${CREDENTIALS_DIR}/${old_name}.json.tmp" \
        || die "删除旧名出站文件失败，已回滚。"
    finish_change
    log "中转出站已改名: ${old_name} -> ${new_name}，绑定: $(bindings_display "${new_name}")"
    warn_if_node_pool_empty
    print_client_info
}

cmd_set_binding() {
    require_installed
    local name="${1:-}" bindings="" bindings_given=0
    [ -n "${name}" ] || die "用法: $0 set-binding <name> <reality,anytls|all|none>（none 清空绑定；仅中转出站；不带绑定参数交互询问，非交互报错不擅自清空）"
    [ "${name}" != "direct" ] \
        || die "direct 不参与绑定调整：始终绑全部已启用协议，每个协议的 -direct 节点是常驻基础。绑定只用于中转出站。"
    validate_outbound_name "${name}" \
        || die "出站名字不合法: ${name}（1-32 位字母/数字/连字符/下划线，不能是 direct）。"
    local orphan=0
    if [ ! -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
        # 孤儿凭据（绑定了协议但出站文件丢失）：允许
        # set-binding <name> none 解绑清理（validate 提示
        # 的修复路径必须走得通），其余绑定仍拒绝。
        if [ -f "${CREDENTIALS_DIR}/${name}.json" ]; then
            orphan=1
        else
            die "没有名为 ${name} 的出站。$0 list-outbounds 查看。"
        fi
    fi
    # 区分未传与显式 none：空字符串参数视为未传（main 旧版会传空），
    # 未传时交互询问、非交互报错，绝不默认清成 none。
    if [ $# -ge 2 ] && [ -n "$2" ]; then
        bindings="$2"; bindings_given=1
    elif [ "${CLI_BIND_SET}" -eq 1 ]; then
        bindings="${CLI_BIND_FEATURES}"; bindings_given=1
    elif [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        bindings="$(prompt_bindings "${name}")" || return 1
        bindings_given=1
    else
        die "缺少绑定协议：set-binding ${name} reality,anytls（或 all；none 清空绑定）。"
    fi
    bindings="$(normalize_bindings "${bindings}")" || die "绑定协议不合法，已取消。"
    if [ "${orphan}" -eq 1 ] && [ -n "${bindings}" ]; then
        die "出站 ${name} 缺少出站文件（孤儿凭据），只能 set-binding ${name} none 解绑清理；要恢复节点请先恢复出站文件或重新 add-outbound。"
    fi
    local stored_bindings
    stored_bindings="${bindings}"
    confirm "确认把出站 ${name} 的绑定改为 ${bindings:-未绑定（仅存储）}？（解绑组合节点消失但凭据保留，新绑组合生成凭据；none 清空绑定仅存储）" || return 1
    begin_change
    install_traps
    gen_credentials "${name}" "${stored_bindings}" \
        || die "生成出站凭据失败，已回滚。"
    finish_change
    log "出站 ${name} 绑定已改为: $(bindings_display "${name}")"
    warn_if_node_pool_empty
    print_client_info
}

cmd_list_outbounds() {
    require_root
    is_installed || die "尚未安装。先运行: $0 install"
    read_env_file
    validate_disk_outbounds \
        || warn "出站文件状态异常（见上方错误），下方列表可能不完整。"
    printf 'direct（绑定 %s）\n\n' "$(bindings_display direct)"
    local name
    for name in $(outbound_names); do
        printf '%s\n\n' "$(outbound_label "${name}")"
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
    confirm "确认删除中转出站 ${name}？（其绑定组合节点与凭据一并删除，其他节点不受影响）" || return 1
    begin_change
    install_traps
    # .tmp 一并清：残留 tmp 里是旧出站/凭据内容，
    # 留着会在同名重加/排查时误导甚至复活旧凭据。
    rm -f "${OUTBOUNDS_DIR}/${name}.json" "${OUTBOUNDS_DIR}/${name}.json.tmp" \
        "${CREDENTIALS_DIR}/${name}.json" "${CREDENTIALS_DIR}/${name}.json.tmp" \
        || die "删除出站 ${name} 文件失败，已回滚。"
    # finish_change 失败会回滚并 die；在子 shell 里跑以便报具体原因与
    # 服务状态（旧版只报通用变更失败，偶发失败无从判断）
    if ! ( finish_change ); then
        local restored="未恢复"
        [ -f "${OUTBOUNDS_DIR}/${name}.json" ] && restored="已随回滚恢复"
        # 子 shell 里的 finish_change 已回滚并清了它自己的
        # CHANGE_BACKUP/CF_JOURNAL_FILE，但清不回父 shell：
        # 父 shell 必须同步清，否则 die 触发 on_exit_trap 会
        # 拿同一快照二次回滚。
        CHANGE_BACKUP=""
        CF_JOURNAL_FILE=""
        die "删除中转出站 ${name} 失败：服务状态 singbox-lite=$(service_state ${UNIT_SINGBOX}) singbox-lite-nginx=$(service_state ${UNIT_NGINX})，出站文件${restored}，其他节点不受影响。可稍后重试；用 journalctl -u singbox-lite -u singbox-lite-nginx 查看原因。"
    fi
    # 成功路径同理：子 shell 清理不回传，父 shell 同步清
    # 事务快照与 CF 补偿日志标记（文件在 TMP 内随清理删除）。
    CHANGE_BACKUP=""
    CF_JOURNAL_FILE=""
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
    case "${feature}" in
        anytls|hy2|camo)
            [ -n "${CFG_CAMO_ZONE}" ] \
                || CFG_CAMO_ZONE="$(normalize_domain "$(input_value CAMO_ZONE_NAME)")"
            ;;
    esac
    if [ -z "${CFG_TOKEN}" ] && [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        local trc=0
        prompt_token_and_zones || trc=$?
        if [ "${trc}" -eq 0 ] && [ -z "${CFG_ZONE}" ]; then
            CFG_ZONE="$(choose_zone "")" \
                || die "已取消，未做改动。"
            case "${feature}" in anytls|hy2|camo) CFG_CAMO_ZONE="${CFG_ZONE}" ;; *) feature_enabled camo && CFG_CAMO_ZONE="${CFG_ZONE}" ;; esac
        fi
    fi
    [ -n "${CFG_TOKEN}" ] \
        || die "启用 ${feature} 需要 Cloudflare 域名，请提供 CLOUDFLARE_TOKEN 与 ZONE_NAME，或在交互终端运行。"
    local vrc=0
    cf_verify_and_list_zones || vrc=$?
    [ "${vrc}" -ne 1 ] || die "Cloudflare Token 验证失败：可能无效/过期，或缺 Zone Read 权限。"
    [ "${vrc}" -ne 2 ] || die "列出 Cloudflare 域名失败：Token 可能缺 Zone Read 权限。"
    if [ -z "${CFG_ZONE}" ] && [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        # Token 已存但 zone 被清（如删 camo 后）：交互补选主域名
        CFG_ZONE="$(choose_zone "")" \
            || die "已取消，未做改动。"
        case "${feature}" in
            anytls|hy2|camo)
                [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}" ;;
            *) if feature_enabled camo; then
                   [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
               fi ;;
        esac
    fi
    [ -n "${CFG_ZONE}" ] \
        || die "启用 ${feature} 需要 Cloudflare 域名，请提供 CLOUDFLARE_TOKEN 与 ZONE_NAME，或在交互终端运行。"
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
    if [ "${feature}" = "tunnel" ]; then
        [ -n "${CFG_TUNNEL_ZONE}" ] || CFG_TUNNEL_ZONE="${CFG_CAMO_ZONE:-${CFG_ZONE}}"
        CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
        if [ "${CFG_TUNNEL_ZONE}" != "${CFG_ZONE}" ] \
            && [ "${CFG_TUNNEL_ZONE}" != "${CFG_CAMO_ZONE}" ]; then
            cf_probe_zone "${CFG_TUNNEL_ZONE_ID}" 0 \
                || die "Tunnel 主域名 ${CFG_TUNNEL_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
        fi
        CFG_CF_ACCOUNT_ID="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE}" || true)"
        if [ -z "${CFG_CF_ACCOUNT_ID}" ] \
            || ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
            die "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit}。请给 Token 补上该权限后重试。"
        fi
    fi
}

prompt_new_feature_bindings() {
    # $1: 新协议。direct 始终绑全部（含新协议，生成新凭据）；
    # 中转出站问绑定哪些（删除协议时绑定已清，不自动恢复旧
    # 绑定）；非交互用 --bind 指定中转出站名列表，
    # --bind none / --bind= 表示新协议不绑定任何中转出站。
    local proto="$1" name
    gen_credentials direct || die "生成 direct 凭据失败。"
    if [ "${CLI_BIND_SET}" -eq 1 ]; then
        case "$(printf '%s' "${CLI_BIND_FEATURES}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" in
            ''|none) return 0 ;;
        esac
        local IFS=','
        for name in ${CLI_BIND_FEATURES}; do
            [ "${name}" = "direct" ] && continue
            validate_outbound_name "${name}" \
                || die "--bind 出站名字不合法: ${name}"
            if [ ! -f "${OUTBOUNDS_DIR}/${name}.json" ]; then
                die "--bind 指定的出站不存在: ${name}"
            fi
            local current
            current="$(outbound_bindings_stored "${name}")"
            case ",${current}," in
                *",${proto},"*) gen_credentials "${name}" || die "生成出站 ${name} 凭据失败。" ;;
                *) gen_credentials "${name}" "${current:+${current},}${proto}" || die "生成出站 ${name} 凭据失败。" ;;
            esac
        done
        unset IFS
        return 0
    fi
    if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
        for name in $(outbound_names); do
            local yn=0
            ask_yes_no "新协议 ${proto} 绑定中转出站 ${name}？" n || yn=$?
            if [ "${yn}" -eq 2 ]; then
                # EOF 一律取消后续询问，不按默认逐条刷问
                return 0
            fi
            if [ "${yn}" -eq 0 ]; then
                local current
                current="$(outbound_bindings_stored "${name}")"
                gen_credentials "${name}" "${current:+${current},}${proto}" \
                    || die "生成出站 ${name} 凭据失败。"
            fi
        done
        return 0
    fi
    # 非交互未指定：新协议只绑 direct 与旧绑定恢复的中转出站，
    # 不擅自新绑，之后用 set-binding 再绑。
    return 0
}

enable_new_listener_checks() {
    # $1 旧功能列表, $2 本次启用功能。只查本次新增加的监听
    # 占用（旧监听是自家服务在占，不能误判）：含 enable camo
    # （或 anytls/hy2 自动带 camo）时新增的 80 跳转——旧形态
    # 已有 nginx 时 80 此前并未监听，漏查会装到一半才失败。
    local old_features="$1" feature="$2"
    local old_nginx=0 old_camo=0 old_hy2=0 old_tunnel=0
    local old_reality=0 old_cdn=0
    # 旧 nginx 只看 cdn/camo：旧 reality 一档直听主端口，
    # 升档加 cdn/伪装站时 nginx 新占主端口（自家 sing-box
    # 退到内部端口释放，不能误报占用），内部端口是新监听。
    case ",${old_features}," in
        *",cdn,"*|*",camo,"*) old_nginx=1 ;;
    esac
    case ",${old_features}," in *",camo,"*) old_camo=1 ;; esac
    case ",${old_features}," in *",hy2,"*) old_hy2=1 ;; esac
    case ",${old_features}," in *",tunnel,"*) old_tunnel=1 ;; esac
    case ",${old_features}," in *",reality,"*) old_reality=1 ;; esac
    case ",${old_features}," in *",cdn,"*) old_cdn=1 ;; esac
    case "${feature}" in
        anytls) check_port_free "${CFG_ANYTLS_PORT}" tcp "AnyTLS 入站" ;;
        hy2) check_port_free "${CFG_PORT}" udp "Hysteria2" ;;
        ss2022)
            check_port_free "${CFG_SS_PORT}" tcp "SS2022 入站"
            check_port_free "${CFG_SS_PORT}" udp "SS2022 入站" ;;
        cdn)
            [ "${CFG_CDN_ORIGIN_PORT}" = "${CFG_PORT}" ] \
                || check_port_free "${CFG_CDN_ORIGIN_PORT}" tcp "CDN 回源" ;;
        reality)
            if needs_nginx; then
                check_port_free "${INTERNAL_REALITY_PORT}" tcp "Reality 内部入站"
            else
                check_port_free "${CFG_PORT}" tcp "Reality 入站"
            fi ;;
    esac
    if needs_nginx && [ "${old_nginx}" -eq 0 ]; then
        # 旧 reality 直听占着主端口的是自家 sing-box，升档
        # 重启后释放给 nginx，不查；其余形态查主端口占用。
        [ "${old_reality}" -eq 1 ] \
            || check_port_free "${CFG_PORT}" tcp "nginx SNI 分流"
        if feature_enabled reality && [ "${feature}" != "reality" ]; then
            check_port_free "${INTERNAL_REALITY_PORT}" tcp "Reality 内部入站"
        fi
        check_port_free "${INTERNAL_HTTPS_PORT}" tcp "内部 HTTPS（伪装站/CDN）"
        if feature_enabled cdn; then
            check_port_free "${INTERNAL_CDN_WS_PORT}" tcp "CDN WS 内部入站"
        fi
    elif [ "${feature}" = "cdn" ] && [ "${old_cdn}" -eq 0 ]; then
        check_port_free "${INTERNAL_CDN_WS_PORT}" tcp "CDN WS 内部入站"
    fi
    if feature_enabled camo && [ "${old_camo}" -eq 0 ]; then
        check_port_free "${HTTP_PORT}" tcp "80 跳转"
    fi
    if feature_enabled hy2 && [ "${old_hy2}" -eq 0 ]; then
        check_port_free "${INTERNAL_HTTP_PORT}" tcp "内部伪装站（Hy2 masquerade/Tunnel 回落）"
    elif feature_enabled tunnel && feature_enabled camo && [ "${old_hy2}" -eq 0 ] \
        && { [ "${old_tunnel}" -eq 0 ] || [ "${old_camo}" -eq 0 ]; }; then
        # Tunnel 回落新占内部伪装站端口（旧形态无 Hy2 时此前未监听）
        check_port_free "${INTERNAL_HTTP_PORT}" tcp "内部伪装站（Tunnel 回落）"
    fi
}


purge_feature_credentials() {
    # $1 协议。真删除：清所有出站（含 direct 与孤儿凭据文件）
    # 该协议的凭据字段，并从存储绑定中移除该协议。逐文件
    # 收集错误、全部处理完再返回非零：单个凭据文件损坏不能
    # 让排在后面的文件跳过清理（旧 uuid 残留、重新添加协议
    # 时复活），也不能发布截断的 tmp；调用方必须检查返回值
    # 并回滚整个删除（见 cmd_disable）。
    local feature="$1" field="" field2="" file name rc=0
    case "${feature}" in
        reality) field="uuid"; field2="reality_anytls_password" ;;
        anytls) field="anytls_password" ;;
        hy2) field="hy2_password" ;;
        cdn) field="cdn_uuid" ;;
        tunnel) field="tunnel_uuid" ;;
        ss2022) field="ss_user_psk" ;;
        camo) return 0 ;;
        *) return 0 ;;
    esac
    [ -d "${CREDENTIALS_DIR}" ] || return 0
    # 全局 set -f：glob 须在子 shell 局部开启列文件。
    local files
    files="$(set +f; printf '%s\n' "${CREDENTIALS_DIR}"/*.json)"
    for file in ${files}; do
        [ -e "${file}" ] || continue
        name="$(basename "${file}" .json)"
        jq --arg f "${field}" --arg f2 "${field2}" \
            --arg proto "${feature}" --arg name "${name}" '
            .[$f] = ""
            | if $f2 != "" then .[$f2] = "" else . end
            | if $name == "direct" then .bindings = "all"
              else .bindings = (
                ((.bindings // "") | split(",") | map(select(. != "" and . != $proto and . != "none"))) as $b
                | if ($b | length) == 0 then "none" else ($b | join(",")) end)
              end' "${file}" > "${file}.tmp" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
        chmod 600 "${file}.tmp" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
        mv "${file}.tmp" "${file}" \
            || { rm -f "${file}.tmp"; rc=1; continue; }
    done
    return "${rc}"
}

cleanup_camo_site_files() {
    # 删 camo 时清旧伪装页文件（当前生成集 + 历史遗留
    # login/announcements）：只清状态不清文件，旧公司
    # 页面还留在 WEB_ROOT，nginx 仍可能服务/被扫到。
    # 只删脚本已知文件，目录与外来文件保留（回滚快照
    # 覆盖 WEB_ROOT，事务失败可恢复）。
    [ -n "${WEB_ROOT:-}" ] && [ -d "${WEB_ROOT}" ] || return 0
    rm -f "${WEB_ROOT}/index.html" "${WEB_ROOT}/notice.html" \
        "${WEB_ROOT}/systems.html" "${WEB_ROOT}/help.html" \
        "${WEB_ROOT}/404.html" "${WEB_ROOT}/login.html" \
        "${WEB_ROOT}/announcements.html" \
        "${WEB_ROOT}/favicon.svg" "${WEB_ROOT}/robots.txt" \
        "${WEB_ROOT}/assets/style.css" "${WEB_ROOT}/assets/app.js"
    rmdir "${WEB_ROOT}/assets" 2>/dev/null || true
}

purge_feature_state() {
    # $1 功能。真删除：清该功能在状态文件中的配置/秘密，
    # 重新添加时走全新默认/重新输入/新凭据，不恢复旧节点。
    case "$1" in
        reality)
            CFG_REALITY_TARGET=""; CFG_REALITY_UUID=""
            CFG_REALITY_PRIVATE_KEY=""; CFG_REALITY_PUBLIC_KEY=""
            CFG_REALITY_SHORT_ID=""; CFG_REALITY_INNER=""
            # 填充方案与独立 AnyTLS 共用：独立 AnyTLS 还在
            # 就保留，只剩杂交被删时才清。
            feature_enabled anytls || CFG_ANYTLS_PADDING="" ;;
        anytls)
            # 真删除不保留旧端口：重新添加时默认随机高位，
            # 显式给端口才用给定值。填充方案杂交还在用时保留。
            CFG_ANYTLS_PORT=""
            reality_inner_anytls || CFG_ANYTLS_PADDING="" ;;
        hy2)
            CFG_HY2_OBFS=1; CFG_HY2_OBFS_PASSWORD=""
            CFG_HY2_OBFS_TYPE=""; CFG_HY2_GECKO_MIN=""; CFG_HY2_GECKO_MAX="" ;;
        cdn)
            # 只清节点秘密路径；证书域名/前缀/回源端口/优选
            # 域名保留复用（DNS/Origin/Cache 规则已同步删除，
            # 证书保留），下次添加时提示直接使用该证书域名。
            CFG_CDN_PATH=""; CFG_CDN_RETAINED=1 ;;
        tunnel)
            # 真删除不保留：隧道/DNS 已在 CF 清理删，本地 token/
            # 二进制/域名/名称全清（事务快照可回滚恢复）。
            CFG_TUNNEL_PREFIX=""; CFG_TUNNEL_DOMAIN=""; CFG_TUNNEL_ZONE=""
            CFG_TUNNEL_ZONE_ID=""; CFG_TUNNEL_PATH=""; CFG_TUNNEL_ID=""
            CFG_TUNNEL_NAME=""; CFG_CF_ACCOUNT_ID=""
            rm -f "${TUNNEL_TOKEN_PATH}" "${CLOUDFLARED_BIN}" ;;
        ss2022)
            CFG_SS_PORT=""; CFG_SS_SERVER_PSK=""; CFG_SS_ALLOW_IP="" ;;
        camo)
            cleanup_camo_site_files
            CFG_CAMO_PREFIX=""; CFG_CAMO_DOMAIN=""
            CFG_CAMO_COMPANY=""; CFG_CAMO_THEME=""
            CFG_CAMO_NEWS_DAYS=""; CFG_CAMO_UPTIME=""
            CFG_CAMO_EMPLOYEES=""; CFG_CAMO_OFFICES=""; CFG_CAMO_EXT=""
            CFG_CAMO_PAGE_SEED=""
            if ! feature_enabled cdn && ! cdn_domain_retained; then
                # 无 CDN 且无保留 CDN 证书时主域名只是为伪装站
                # 选的，一并清；有 CDN / 保留证书时主域名归
                # CDN 保留（needs_cf_cert 仍真，DDNS/续期要用，
                # 清空会导致 DDNS 每轮在空 zone 处失败）。
                CFG_ZONE=""; CFG_ZONE_ID=""
            fi
            CFG_CAMO_ZONE=""; CFG_CAMO_ZONE_ID=""
            CFG_SEPARATE_CAMO_ZONE=0 ;;
    esac
}

delete_feature_cf_cleanup() {
    # $1 功能 $2 被删域名 $3 该域名 zone 名 $4 是否恢复主 zone SSL
    # $5 是否恢复伪装 zone SSL。真删除的 Cloudflare 清理：
    # CDN 删 Origin/Cache 规则 + DNS；camo 删 DNS；不再有橙云
    # 域名时恢复 zone SSL 原值。best-effort：失败警告列手动
    # 清理项，不阻断本机删除（与卸载清理同口径）。
    local feature="$1" domain="$2" zone_name="$3"
    local restore_main_ssl="$4" restore_camo_ssl="$5"
    local failures="" zone_id="" main_zone_id="" camo_zone_id=""
    if [ -z "${domain}" ] && [ "${restore_main_ssl}" -ne 1 ] \
        && [ "${restore_camo_ssl}" -ne 1 ]; then
        return 0
    fi
    if [ -z "${CFG_TOKEN}" ]; then
        warn "无 Cloudflare Token，跳过 Cloudflare 清理。请手动清理: ${domain:+DNS 记录 ${domain}；}$([ "${feature}" = "cdn" ] && printf 'Origin/Cache 规则 singbox_lite_cdn_origin_*/singbox_lite_cdn_cache_*；')$([ "${feature}" = "tunnel" ] && printf 'Cloudflare Tunnel %s；' "${CFG_TUNNEL_NAME}")zone SSL 原值 主=${CFG_SSL_ORIGINAL:-未改} 伪装=${CFG_CAMO_SSL_ORIGINAL:-未改}。"
        return 0
    fi
    if [ -n "${zone_name}" ]; then
        zone_id="$( (cf_zone_id_for "${zone_name}") 2>/dev/null )" || zone_id=""
        [ -n "${zone_id}" ] || failures="${failures} 域名${domain}的zone查询"
    fi
    if [ "${feature}" = "cdn" ] && [ -n "${zone_id}" ]; then
        ( cf_remove_cdn_rules "${zone_id}" ) \
            || failures="${failures} Origin/Cache规则删除"
    fi
    if [ "${feature}" = "tunnel" ]; then
        if [ -n "${domain}" ] && [ -n "${zone_id}" ]; then
            ( cf_delete_record_type "${zone_id}" CNAME "${domain}" ) \
                || failures="${failures} DNS记录${domain}"
        elif [ -n "${domain}" ]; then
            failures="${failures} DNS记录${domain}"
        fi
        # 远端隧道 DELETE 不在此做：不可逆且无补偿，事务内
        # 先删后失败回滚恢复本地/DNS 也恢复不了隧道。由
        # cmd_disable 在 finish_change 成功后删（best-effort）。
    elif [ -n "${domain}" ] && [ -n "${zone_id}" ]; then
        ( cf_delete_domain_records "${zone_id}" "${domain}" ) \
            || failures="${failures} DNS记录${domain}"
    elif [ -n "${domain}" ]; then
        failures="${failures} DNS记录${domain}"
    fi
    if [ "${restore_main_ssl}" -eq 1 ] && [ "${CFG_SSL_CHANGED}" = "1" ]; then
        if [ -n "${CFG_ZONE}" ]; then
            main_zone_id="$( (cf_zone_id_for "${CFG_ZONE}") 2>/dev/null )" || main_zone_id=""
        fi
        if [ -n "${main_zone_id}" ] \
            && ( cf_restore_ssl_mode "${main_zone_id}" main ); then
            CFG_SSL_CHANGED=0; CFG_SSL_ORIGINAL=""
        else
            failures="${failures} 主域名SSL恢复(${CFG_SSL_ORIGINAL})"
        fi
    fi
    if [ "${restore_camo_ssl}" -eq 1 ] && [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]; then
        if [ -n "${CFG_CAMO_ZONE}" ]; then
            camo_zone_id="$( (cf_zone_id_for "${CFG_CAMO_ZONE}") 2>/dev/null )" || camo_zone_id=""
        fi
        if [ -n "${camo_zone_id}" ] \
            && ( cf_restore_ssl_mode "${camo_zone_id}" camo ); then
            CFG_CAMO_SSL_CHANGED=0; CFG_CAMO_SSL_ORIGINAL=""
        else
            failures="${failures} 伪装域名SSL恢复(${CFG_CAMO_SSL_ORIGINAL})"
        fi
    fi
    if [ -n "${failures}" ]; then
        warn "Cloudflare 清理部分失败（Token 可能已失效/权限不足/网络不通），本机删除继续。需手动清理:${failures}。${domain:+DNS 域名: ${domain}；}$([ "${feature}" = "cdn" ] && printf '规则 ref: singbox_lite_cdn_origin_*、singbox_lite_cdn_cache_*。')$([ "${feature}" = "tunnel" ] && printf 'Tunnel 名称: %s。' "${CFG_TUNNEL_NAME}")"
    fi
    return 0
}

cmd_enable() {
    require_installed
    # 存量路径不自动重抽伪装身份（同进程刚装完进菜单也一样）；
    # 本次新定伪装前缀时 prompt/非交互自动分支会重新置 1。
    CAMO_PREFIX_AUTO=0
    local feature="${1:-}"
    [ -n "${feature}" ] || die "用法: $0 enable <reality|anytls|hy2|cdn|tunnel|ss2022|camo>"
    feature="$(printf '%s' "${feature}" | tr 'A-Z' 'a-z')"
    valid_feature "${feature}" \
        || die "未知功能: ${feature}（可选 reality/anytls/hy2/cdn/tunnel/ss2022/camo）。"
    if feature_enabled "${feature}"; then
        log "功能 ${feature} 已经启用。当前功能: ${CFG_FEATURES}"
        return 0
    fi
    parse_env_file "${SINGBOX_ENV_FILE:-.env}"
    # 删 CDN 后保留的证书域名（证书复用）：添加 CDN 时提示
    # 直接使用；环境变量给了不同的 CDN_DOMAIN/CDN_PREFIX
    # 则视为改用新域名，不再复用保留域名。
    local retained_cdn_domain="" env_cdn_domain="" env_cdn_prefix=""
    if [ "${feature}" = "cdn" ] && cdn_domain_retained; then
        retained_cdn_domain="${CFG_CDN_DOMAIN}"
        env_cdn_domain="$(normalize_domain "$(input_value CDN_DOMAIN)")"
        env_cdn_prefix="$(normalize_domain "$(input_value CDN_PREFIX)")"
        if { [ -n "${env_cdn_domain}" ] \
                && [ "${env_cdn_domain}" != "${retained_cdn_domain}" ]; } \
            || { [ -n "${env_cdn_prefix}" ] \
                && [ "${env_cdn_prefix}" != "${CFG_CDN_PREFIX}" ]; }; then
            retained_cdn_domain=""
            CFG_CDN_DOMAIN=""; CFG_CDN_PREFIX=""
        fi
    fi
    # 新功能输入：环境变量/.env 优先，交互补问前缀。只读
    # 本次功能相关的域名输入，无关残值不落盘（一档加 ss2022
    # 时 .env 里的伪装/CDN 前缀不进状态）。
    case "${feature}" in
        anytls|hy2|camo)
            [ -n "${CFG_CAMO_PREFIX}" ] \
                || CFG_CAMO_PREFIX="$(normalize_domain "$(input_value CAMO_PREFIX)")"
            [ -n "${CFG_CAMO_DOMAIN}" ] \
                || CFG_CAMO_DOMAIN="$(normalize_domain "$(input_value CAMO_DOMAIN)")"
            ;;
    esac
    if [ "${feature}" = "cdn" ]; then
        [ -n "${CFG_CDN_PREFIX}" ] \
            || CFG_CDN_PREFIX="$(normalize_domain "$(input_value CDN_PREFIX)")"
        [ -n "${CFG_CDN_DOMAIN}" ] \
            || CFG_CDN_DOMAIN="$(normalize_domain "$(input_value CDN_DOMAIN)")"
    fi
    if [ "${feature}" = "tunnel" ]; then
        [ -n "${CFG_TUNNEL_PREFIX}" ] \
            || CFG_TUNNEL_PREFIX="$(normalize_domain "$(input_value TUNNEL_PREFIX)")"
        [ -n "${CFG_TUNNEL_DOMAIN}" ] \
            || CFG_TUNNEL_DOMAIN="$(normalize_domain "$(input_value TUNNEL_DOMAIN)")"
        [ -n "${CFG_TUNNEL_ZONE}" ] \
            || CFG_TUNNEL_ZONE="$(normalize_domain "$(input_value TUNNEL_ZONE_NAME)")"
        [ -n "${CFG_TUNNEL_NAME}" ] \
            || CFG_TUNNEL_NAME="$(input_value TUNNEL_NAME)"
    fi
    if [ "${feature}" = "reality" ] && [ -z "${CFG_REALITY_TARGET}" ]; then
        CFG_REALITY_TARGET="$(normalize_domain "$(input_value REALITY_DOMAIN)")"
        if [ -z "${CFG_REALITY_TARGET}" ] && [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            while :; do
                printf 'Reality 域名（完整域名，你自己选；不扫描，0 返回）: '
                prompt_read CFG_REALITY_TARGET || return 1
                [ "${CFG_REALITY_TARGET}" = "0" ] && return 1
                CFG_REALITY_TARGET="$(normalize_domain "${CFG_REALITY_TARGET}")"
                local rerr=""
                rerr="$(reality_target_error "${CFG_REALITY_TARGET}")" && break
                printf '%s 请重输。\n\n' "${rerr}"
            done
        fi
        [ -n "${CFG_REALITY_TARGET}" ] \
            || die "启用 reality 需要 REALITY_DOMAIN 环境变量。"
    fi
    local old_features="${CFG_FEATURES}" feature_needs_cert=0
    [ "${feature}" = "cdn" ] && CFG_CDN_RETAINED=0
    CFG_FEATURES="$(normalize_features "${CFG_FEATURES},${feature}")"
    # 增删添加 CDN 才建 CDN 域名+证书（有保留证书域名时
    # 提示直接复用）；其余协议不涉及新域名。
    case "${feature}" in anytls|hy2|cdn|camo) feature_needs_cert=1 ;; *) feature_needs_cert=0 ;; esac
    if [ "${feature_needs_cert}" -eq 1 ] || [ "${feature}" = "tunnel" ]; then
        ensure_cf_for_feature "${feature}"
        if [ "${feature}" = "cdn" ] && [ -n "${retained_cdn_domain}" ]; then
            if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
                local use_retained=0
                ask_yes_no "检测到保留的 CDN 证书域名 ${retained_cdn_domain}（证书保留复用），直接使用这个域名？" y \
                    || use_retained=$?
                if [ "${use_retained}" -eq 2 ]; then
                    return 1
                elif [ "${use_retained}" -ne 0 ]; then
                    retained_cdn_domain=""
                    CFG_CDN_DOMAIN=""; CFG_CDN_PREFIX=""
                fi
            else
                log "复用保留的 CDN 证书域名 ${retained_cdn_domain}（证书保留复用，重新建 DNS/规则）。"
            fi
        fi
        if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
            if [ "${feature}" = "cdn" ] && [ -z "${CFG_CDN_DOMAIN}" ] \
                && [ -z "${CFG_CDN_PREFIX}" ]; then
                # 添加 CDN 才问 CDN 域名：选主域名（默认同伪装
                # 主域名）+前缀（回车随机/自输）。
                local old_cdn_zone="${CFG_ZONE}"
                CFG_ZONE="$(choose_zone "CDN " "${CFG_ZONE:-${CFG_CAMO_ZONE}}")" \
                    || return 1
                if [ "${CFG_ZONE}" != "${old_cdn_zone}" ]; then
                    CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
                    cf_probe_zone "${CFG_ZONE_ID}" 1 \
                        || die "主域名 ${CFG_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
                    if [ -n "${CFG_CAMO_ZONE}" ] && [ "${CFG_CAMO_ZONE}" != "${CFG_ZONE}" ]; then
                        CFG_SEPARATE_CAMO_ZONE=1
                    else
                        CFG_SEPARATE_CAMO_ZONE=0
                    fi
                fi
                CFG_CDN_PREFIX="$(prompt_cdn_prefix "${CFG_ZONE}")" \
                    || return 1
            fi
            if feature_enabled camo && [ -z "${CFG_CAMO_DOMAIN}" ] \
                && [ -z "${CFG_CAMO_PREFIX}" ]; then
                case "${feature}" in
                    anytls|hy2) log "伪装域名用作 AnyTLS/Hy2 的 TLS（SNI 与证书），先定伪装 TLS。" ;;
                esac
                [ -n "${CFG_CAMO_ZONE}" ] || CFG_CAMO_ZONE="${CFG_ZONE}"
                prompt_camo_prefix "${CFG_CAMO_ZONE}" || return 1
            fi
            if [ "${feature}" = "tunnel" ] && [ -z "${CFG_TUNNEL_DOMAIN}" ] \
                && [ -z "${CFG_TUNNEL_PREFIX}" ]; then
                CFG_TUNNEL_ZONE="$(choose_zone "Tunnel " "${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}")" \
                    || return 1
                CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
                # ensure_cf_for_feature 只探了 CFG_ZONE/CFG_CAMO_ZONE
                # 与默认 Tunnel zone；交互改选第 3 个主域名时该
                # zone 的 DNS 权限没探过，缺 DNS Edit 会拖到建
                # CNAME 才报错（v2.8.19）。已探过的两个不重复探
                # （探针有同值写回，重复探白增 API 写）。
                if [ "${CFG_TUNNEL_ZONE}" != "${CFG_ZONE}" ] \
                    && [ "${CFG_TUNNEL_ZONE}" != "${CFG_CAMO_ZONE}" ]; then
                    cf_probe_zone "${CFG_TUNNEL_ZONE_ID}" 0 \
                        || die "Tunnel 主域名 ${CFG_TUNNEL_ZONE} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
                fi
                # ensure_cf_for_feature 的探针在选主域名之前，
                # 选的 zone 变了 account id 必须现取重探，否则
                # 旧 account 建隧道报 10000（v2.8.17）。
                CFG_CF_ACCOUNT_ID="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE}" || true)"
                if [ -z "${CFG_CF_ACCOUNT_ID}" ] \
                    || ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
                    die "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit}。请给 Token 补上该权限后重试。"
                fi
                CFG_TUNNEL_PREFIX="$(prompt_tunnel_prefix "${CFG_TUNNEL_ZONE}")" \
                    || return 1
                prompt_tunnel_name || return 1
            fi
        fi
        # 非交互后补启用伪装相关功能且未给前缀：默认公司名首词
        if feature_enabled camo && [ -z "${CFG_CAMO_DOMAIN}" ] \
            && [ -z "${CFG_CAMO_PREFIX}" ]; then
            ensure_camo_identity
            CFG_CAMO_PREFIX="$(camo_company_prefix)"
            CAMO_PREFIX_AUTO=1
            log "伪装站公司 ${CFG_CAMO_COMPANY}，伪装前缀默认 ${CFG_CAMO_PREFIX}（未给 CAMO_PREFIX）。"
        fi
        # 非交互 enable cdn 未给 CDN_PREFIX/CDN_DOMAIN：与
        # install 同口径随机生成前缀，不掉到域名校验报错。
        if [ "${feature}" = "cdn" ] && [ -z "${CFG_CDN_DOMAIN}" ] \
            && [ -z "${CFG_CDN_PREFIX}" ]; then
            CFG_CDN_PREFIX="$(random_cdn_prefix "${CFG_ZONE}")"
            log "CDN 前缀随机生成: ${CFG_CDN_PREFIX}（未给 CDN_PREFIX/CDN_DOMAIN）。"
        fi
        if [ "${feature}" = "tunnel" ] && [ -z "${CFG_TUNNEL_DOMAIN}" ] \
            && [ -z "${CFG_TUNNEL_PREFIX}" ]; then
            CFG_TUNNEL_PREFIX="$(random_tunnel_prefix "${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}")"
            log "Tunnel 前缀随机生成: ${CFG_TUNNEL_PREFIX}（未给 TUNNEL_PREFIX/TUNNEL_DOMAIN）。"
        fi
        [ "${feature}" = "tunnel" ] && ensure_tunnel_name
    fi
    if [ "${feature}" = "anytls" ]; then
        # 新加 AnyTLS 不沿用已删除/存量残留端口：显式给端口
        # 用给定值（含 8443），未给默认随机高位；交互回车
        # 即用随机候选，也可自定或输入 random 重抽。
        local anytls_spec
        anytls_spec="${CLI_ANYTLS_PORT:-$(input_value ANYTLS_PORT)}"
        case "$(printf '%s' "${anytls_spec}" | tr 'A-Z' 'a-z')" in
            '')
                if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
                    while :; do
                        CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "")" \
                            || die "AnyTLS 随机端口生成失败，请用 --anytls-port 手动指定。"
                        prompt_port_value "AnyTLS 独立端口（默认随机高位，可自定）" \
                            "${CFG_ANYTLS_PORT}" tcp 1 || return 1
                        CFG_ANYTLS_PORT="${PROMPT_PORT_VALUE}"
                        local anytls_merr=""
                        if anytls_merr="$(port_model_error)"; then
                            break
                        fi
                        printf '%s 请换一个 AnyTLS 端口。\n' "${anytls_merr}"
                    done
                else
                    CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "")" \
                        || die "AnyTLS 随机端口生成失败，请用 --anytls-port 手动指定。"
                    log "AnyTLS 端口随机生成: ${CFG_ANYTLS_PORT}/TCP（云安全组需放行 TCP ${CFG_ANYTLS_PORT}）。"
                fi ;;
            random)
                CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "random")" \
                    || die "AnyTLS 随机端口生成失败，请用 --anytls-port 手动指定。"
                log "AnyTLS 端口随机生成: ${CFG_ANYTLS_PORT}/TCP（云安全组需放行 TCP ${CFG_ANYTLS_PORT}）。" ;;
            *)
                CFG_ANYTLS_PORT="$(resolve_anytls_port_spec "${anytls_spec}")" \
                    || die "AnyTLS 端口不合法: ${anytls_spec}（应为 1-65535，或 random）" ;;
        esac
    fi
    if [ "${feature}" = "cdn" ]; then
        local cdn_origin_spec
        cdn_origin_spec="${CLI_CDN_ORIGIN_PORT:-$(input_value CDN_ORIGIN_PORT)}"
        if [ -n "${cdn_origin_spec}" ]; then
            CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "${cdn_origin_spec}")" \
                || die "CDN 回源端口不合法，已取消启用。"
        elif [ -z "${CFG_CDN_ORIGIN_PORT}" ]; then
            CFG_CDN_ORIGIN_PORT="$(resolve_cdn_origin_port "")" \
                || die "CDN 回源端口不合法，已取消启用。"
        fi
    fi
    if [ "${feature}" = "ss2022" ]; then
        local ss_spec
        ss_spec="$(input_value SS_PORT)"
        if [ -n "${ss_spec}" ]; then
            validate_port "${ss_spec}" \
                || die "SS_PORT 不合法: ${ss_spec}（应为 1-65535）。"
            CFG_SS_PORT="$(normalize_port "${ss_spec}")"
        elif [ -z "${CFG_SS_PORT}" ]; then
            CFG_SS_PORT="$(pick_free_ss_port)" \
                || die "随机 SS2022 端口多次冲突，请用 SS_PORT 手动指定。"
        fi
    fi
    if [ "${feature}" = "hy2" ]; then
        # 新加 Hy2 混淆默认 gecko；环境变量可指定，交互编号选。
        local hy2_preset
        hy2_preset="$(printf '%s' "$(input_value HY2_OBFS_TYPE)" | tr 'A-Z' 'a-z')"
        case "${hy2_preset}" in
            gecko|salamander) CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="${hy2_preset}" ;;
            off|none) CFG_HY2_OBFS=0; CFG_HY2_OBFS_TYPE="salamander" ;;
            '')
                if [ -t 0 ] && [ "${ASSUME_YES}" -ne 1 ]; then
                    prompt_hy2_obfs_type || return 1
                else
                    CFG_HY2_OBFS=1; CFG_HY2_OBFS_TYPE="gecko"
                fi ;;
            *) die "HY2_OBFS_TYPE 不合法: ${hy2_preset}（可选 gecko/salamander，默认 gecko）。" ;;
        esac
    fi
    if [ "${feature}" = "reality" ]; then
        # 新加 Reality 定内层：预设照用，交互箭头选（默认
        # VLESS+Vision，AnyTLS 选项带客户端兼容提醒），
        # 非交互默认 vless。装好后切换内层走修改菜单
        # 「切换 Reality 内层」原地切换，不用删重加。
        collect_reality_inner_interactive || return 1
    fi
    derive_domains
    validate_cfg_domains
    # 确认前完成全部校验：端口模型（validate_cfg_domains 内）、
    # 新增监听占用（含 camo 的 80）、DNS 冲突（副作用前）
    enable_new_listener_checks "${old_features}" "${feature}"
    if needs_cf; then
        case "${feature}" in
            tunnel)
                [ -n "${CFG_TUNNEL_ZONE_ID}" ] \
                    || CFG_TUNNEL_ZONE_ID="$(cf_zone_id_for "${CFG_TUNNEL_ZONE}")"
                cf_check_dns_conflicts "${CFG_TUNNEL_ZONE_ID}" "${CFG_TUNNEL_DOMAIN}" \
                    || return 1 ;;
            cdn) cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" \
                    || return 1 ;;
            anytls|hy2|camo)
                if separate_camo_zone; then
                    [ -n "${CFG_CAMO_ZONE_ID}" ] \
                        || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                    cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                        || return 1
                else
                    cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                        || return 1
                fi
                ;;
        esac
    fi
    local detail=""
    case "${feature}" in
        reality) detail="Reality ${CFG_PORT}/TCP，内层 $(reality_inner_display)，SNI=${CFG_REALITY_TARGET}$(reality_inner_anytls && printf '；提醒: 内层 AnyTLS %s' "${REALITY_ANYTLS_CLIENT_NOTE}")" ;;
        anytls) detail="AnyTLS ${CFG_ANYTLS_PORT}/TCP，TLS SNI=${CFG_CAMO_DOMAIN}，云安全组需放行 TCP ${CFG_ANYTLS_PORT}" ;;
        hy2) detail="Hysteria2 ${CFG_PORT}/UDP，TLS SNI=${CFG_CAMO_DOMAIN}，混淆 $(hy2_obfs_display)$( [ "$(hy2_obfs_display)" = "gecko" ] && printf '（客户端需 sing-box 1.14+/mihomo 1.19.34+/hysteria 2.9.2+）' )" ;;
        cdn) detail="CDN ${CFG_CDN_DOMAIN} 橙云回源 ${CFG_CDN_ORIGIN_PORT}/TCP，客户端 $(preferred_display)，zone SSL 确保 Full Strict" ;;
        tunnel) detail="Tunnel ${CFG_TUNNEL_DOMAIN}（隧道名 ${CFG_TUNNEL_NAME}，装 cloudflared 并建隧道，客户端 $(preferred_display)）" ;;
        ss2022) detail="SS2022 ${CFG_SS_PORT}/TCP+UDP" ;;
        camo) detail="伪装站 https://${CFG_CAMO_DOMAIN}/（主端口 ${CFG_PORT}）" ;;
    esac
    local cert_note="不涉及证书签发"
    if [ "${feature}" = "tunnel" ]; then
        cert_note="不涉及证书签发（Tunnel 边缘 TLS）"
    elif needs_cf_cert; then
        if cert_reissue_needed; then
            cert_note="现有证书不可复用（SAN 不精确/自签/未生效/临期/私钥不配），将重签证书计入 LE 限流"
        else
            cert_note="复用现有证书，不重签"
        fi
    fi
    confirm "确认启用功能 ${feature}？（当前 ${old_features} -> ${CFG_FEATURES}；${detail}；${cert_note}，防火墙差量同步）" || return 1
    begin_change
    install_traps
    ensure_apt_deps
    prepare_secrets "${BIN_PATH}"
    # apt/确认期间端口可能被占，新增监听复查一遍再动 CF/证书
    enable_new_listener_checks "${old_features}" "${feature}"
    # Tunnel 不用证书/DDNS：启用时不动伪装/CDN 的 DNS 与证书。
    if needs_cf_cert && [ "${feature}" != "tunnel" ]; then
        [ "${CFG_PUBLIC_IPV4_SOURCE}" = "manual" ] \
            || CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
        [ "${CFG_PUBLIC_IPV6_SOURCE}" = "manual" ] \
            || CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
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
    if [ "${feature}" = "tunnel" ]; then
        ensure_cloudflared_binary
        cf_ensure_tunnel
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
    # 真删除协议/功能（v2.6.0 起不再是禁用保留）：确认后彻底
    # 删除其配置/凭据/绑定/节点，DNS/规则清理，证书按剩余
    # 域名精确重签或清理，无反悔；需要时用 enable 重新添加
    # （全新凭据/新节点，客户端须重新导入）。伪装站是 TLS
    # 基础：删 anytls/hy2 等协议不连带删伪装站/证书/DNS，
    # 只在卸载或明确 disable camo 时才清。
    # 多选：$1 可为逗号分隔列表（如 reality,anytls），一次
    # 确认、一个事务删完；不能删光全部协议。
    require_installed
    local input="${1:-}"
    [ -n "${input}" ] || die "用法: $0 disable <reality|anytls|hy2|cdn|tunnel|ss2022|camo>[,<功能>...]（真删除，无反悔；可多选逗号分隔）"
    input="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
    local requested=() features=() feature f
    local IFS=','
    for f in ${input}; do
        [ -n "${f}" ] || continue
        valid_feature "${f}" \
            || die "未知功能: ${f}（可选 reality/anytls/hy2/cdn/tunnel/ss2022/camo）。"
        case " ${requested[*]:-} " in
            *" ${f} "*) ;;
            *) requested+=("${f}") ;;
        esac
    done
    unset IFS
    [ "${#requested[@]}" -gt 0 ] \
        || die "用法: $0 disable <功能>[,<功能>...]（真删除，无反悔；可多选逗号分隔）"
    # 按固定顺序处理（cdn 在 camo 前：删 CDN 保留证书域名后
    # 再清 camo，主域名才不会被误清）。
    for f in "${ALL_FEATURE_LIST[@]}"; do
        case " ${requested[*]} " in
            *" ${f} "*) features+=("${f}") ;;
        esac
    done
    local deleted_display=""
    for feature in "${features[@]}"; do
        feature_enabled "${feature}" \
            || die "功能 ${feature} 当前未启用（已删除或从未添加）。当前功能: ${CFG_FEATURES}"
        deleted_display="${deleted_display:+${deleted_display},}${feature}"
    done
    local remaining="" has_proto=0
    for f in "${ALL_FEATURE_LIST[@]}"; do
        if feature_enabled "${f}"; then
            case ",${deleted_display}," in
                *",${f},"*) ;;
                *) remaining="${remaining:+${remaining},}${f}" ;;
            esac
        fi
    done
    for f in ${PROTOCOL_FEATURES}; do
        case ",${remaining}," in *",${f},"*) has_proto=1 ;; esac
    done
    [ "${has_proto}" -eq 1 ] \
        || die "不能删除全部协议（只剩伪装站不算，至少保留一个协议）。要全部移除请用 uninstall。"
    case ",${deleted_display}," in
        *",camo,"*)
            case ",${remaining}," in
                *",anytls,"*|*",hy2,"*)
                    die "anytls/hy2 的 TLS 用伪装域名，不能单独删除 camo。先删除 anytls 与 hy2（可与 camo 一起多选删除），或用 uninstall。" ;;
            esac
            ;;
    esac
    # 删除前捕获 Cloudflare 清理信息（域名/zone/SSL 恢复口径）：
    # cdn 删其 DNS+Origin/Cache 规则；tunnel 删 CNAME+隧道；
    # camo 删其 DNS；删后该 zone 不再有橙云域名时恢复 SSL 原值。
    local del_features=() del_domains=() del_zones=()
    for feature in "${features[@]}"; do
        case "${feature}" in
            cdn)
                del_features+=(cdn); del_domains+=("${CFG_CDN_DOMAIN}")
                del_zones+=("${CFG_ZONE}") ;;
            tunnel)
                del_features+=(tunnel); del_domains+=("${CFG_TUNNEL_DOMAIN}")
                del_zones+=("${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}") ;;
            camo)
                del_features+=(camo); del_domains+=("${CFG_CAMO_DOMAIN}")
                if separate_camo_zone_retained; then
                    del_zones+=("${CFG_CAMO_ZONE}")
                else
                    del_zones+=("${CFG_ZONE}")
                fi
                ;;
        esac
    done
    local restore_main_ssl=0 restore_camo_ssl=0 main_proxied_remaining=0
    case ",${remaining}," in *",cdn,"*) main_proxied_remaining=1 ;; esac
    case ",${remaining}," in
        *",camo,"*)
            if ! separate_camo_zone_retained \
                && [ "$(domain_proxied)" = "true" ]; then
                main_proxied_remaining=1
            fi
            ;;
    esac
    case ",${deleted_display}," in
        *",cdn,"*) [ "${main_proxied_remaining}" -eq 0 ] && restore_main_ssl=1 ;;
    esac
    case ",${deleted_display}," in
        *",camo,"*)
            if separate_camo_zone_retained; then
                restore_camo_ssl=1
            elif [ "${main_proxied_remaining}" -eq 0 ]; then
                restore_main_ssl=1
            fi
            ;;
    esac
    # 证书组是否随删除变化、剩余组是否需要重签/重新注册：
    # 同主域名 camo+cdn 合并证书删其一后，现有证书 SAN 是
    # 超集，须为剩余域名重签（或复用备份的精确证书）并重新
    # 注册 acme；分主域名删其一时剩余组仍精确，只 cleanup
    # 并删被删组的证书文件；删到无证书功能时清理全部注册
    # 与证书文件（证书备份池保留，避免重复签发计 LE 限流）。
    # 删 CDN 时证书域名保留，证书组按保留口径算。
    local old_groups new_groups saved_features saved_retained need_cert_fix=0
    old_groups="$(cert_groups)"
    saved_features="${CFG_FEATURES}"
    saved_retained="${CFG_CDN_RETAINED:-0}"
    CFG_FEATURES="$(normalize_features "${remaining}")"
    case ",${deleted_display}," in *",cdn,"*) CFG_CDN_RETAINED=1 ;; esac
    new_groups="$(cert_groups)"
    if [ "${old_groups}" != "${new_groups}" ] && needs_cf_cert \
        && { cert_reissue_needed || cert_acme_registration_stale; }; then
        need_cert_fix=1
    fi
    CFG_FEATURES="${saved_features}"
    CFG_CDN_RETAINED="${saved_retained}"
    local cert_note="不涉及证书"
    if [ "${need_cert_fix}" -eq 1 ]; then
        cert_note="剩余域名证书将重签或复用备份精确证书并重新注册续期（可能计入 Let's Encrypt 限流）"
    elif [ "${old_groups}" != "${new_groups}" ]; then
        cert_note="被删功能的证书文件清理（证书备份池保留）"
    fi
    local cf_note="" retain_note="" i
    for i in "${!del_features[@]}"; do
        [ -n "${del_domains[${i}]}" ] || continue
        cf_note="${cf_note}；删除 DNS 记录 ${del_domains[${i}]}"
        [ "${del_features[${i}]}" = "cdn" ] \
            && cf_note="${cf_note} 与 Origin/Cache 规则"
        [ "${del_features[${i}]}" = "tunnel" ] \
            && cf_note="${cf_note} 与 Cloudflare Tunnel ${CFG_TUNNEL_NAME}（cloudflared/token 一并删）"
    done
    case ",${deleted_display}," in
        *",anytls,"*|*",hy2,"*)
            case ",${remaining}," in
                *",camo,"*) retain_note="${retain_note}；伪装站/证书/DNS 保留不连带删除" ;;
            esac
            ;;
    esac
    case ",${deleted_display}," in
        *",cdn,"*)
            retain_note="${retain_note}；证书与证书域名 ${CFG_CDN_DOMAIN} 保留复用，下次添加 CDN 时提示直接使用" ;;
    esac
    confirm "确认彻底删除功能 ${deleted_display}？（其配置/凭据/绑定/节点全部删除、无反悔，重新添加是全新凭据、客户端须重新导入${cf_note}${retain_note}；${cert_note}）" || return 1
    begin_change
    install_traps
    CFG_FEATURES="$(normalize_features "${remaining}")"
    # 删 Tunnel 的远端 DELETE 延后到 finish_change 成功后：
    # 先捕获账户/隧道 ID/名称（purge 会清状态）。
    local del_tunnel_account="" del_tunnel_id="" del_tunnel_name=""
    case ",${deleted_display}," in
        *",tunnel,"*)
            del_tunnel_account="${CFG_CF_ACCOUNT_ID}"
            del_tunnel_id="${CFG_TUNNEL_ID}"
            del_tunnel_name="${CFG_TUNNEL_NAME}" ;;
    esac
    # SSL 恢复只随 cdn/camo 的清理做一次（成功后标记清零，
    # 第二项自动跳过；失败才会在下一项重试）。
    for i in "${!del_features[@]}"; do
        case "${del_features[${i}]}" in
            cdn|camo)
                delete_feature_cf_cleanup "${del_features[${i}]}" \
                    "${del_domains[${i}]}" "${del_zones[${i}]}" \
                    "${restore_main_ssl}" "${restore_camo_ssl}" ;;
            *)
                delete_feature_cf_cleanup "${del_features[${i}]}" \
                    "${del_domains[${i}]}" "${del_zones[${i}]}" 0 0 ;;
        esac
    done
    # 凭据清理失败（文件损坏等）绝不能吞：带着残留旧凭据
    # 继续删，重新添加协议时旧 uuid 会复活。全部协议的
    # purge 都跑完再 die，事务 trap 回滚到删除前状态
    # （含已做的 Cloudflare 清理补偿），功能未被删除。
    local purge_failed=0
    for feature in "${features[@]}"; do
        purge_feature_credentials "${feature}" || purge_failed=1
    done
    if [ "${purge_failed}" -ne 0 ]; then
        die "删除功能 ${deleted_display} 时清理凭据失败（${CREDENTIALS_DIR} 下有凭据文件损坏或不可写），已回滚，未删除任何功能。请先修复损坏的凭据 JSON 后重试。"
    fi
    for feature in "${features[@]}"; do
        purge_feature_state "${feature}"
    done
    if [ "${need_cert_fix}" -eq 1 ]; then
        ensure_acme
        issue_certs
    else
        cleanup_stale_acme_registrations
    fi
    # 删不再属于当前证书组的证书文件（合并证书剩余组共用
    # CERT_PATH 时保留；备份池不在此列）。
    local keep_certs=" " _g _d _cert _key
    while IFS='|' read -r _g _d _cert _key; do
        [ -n "${_cert}" ] && keep_certs="${keep_certs}${_cert} ${_key} "
    done <<EOF_KEEP
$(cert_groups)
EOF_KEEP
    case "${keep_certs}" in *" ${CERT_PATH} "*) ;; *) rm -f "${CERT_PATH}" "${KEY_PATH}" ;; esac
    case "${keep_certs}" in *" ${CAMO_CERT_PATH} "*) ;; *) rm -f "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" ;; esac
    finish_change
    if [ -n "${del_tunnel_id}" ] && [ -n "${CFG_TOKEN}" ]; then
        if [ -n "${del_tunnel_account}" ] \
            && cf_tunnel_delete_api "${del_tunnel_account}" "${del_tunnel_id}"; then
            log "Cloudflare: Tunnel ${del_tunnel_name} 已删除。"
        else
            warn "Cloudflare Tunnel ${del_tunnel_name} 删除失败，请到 Cloudflare Zero Trust 手动删除（本机功能已删除）。"
        fi
    fi
    refresh_cert_backup
    log "功能 ${deleted_display} 已彻底删除。当前功能: ${CFG_FEATURES}（配置/凭据/绑定/节点已清；重新添加用 enable，将生成全新凭据）"
    print_client_info
}

# ---------- 修改类命令 ----------

cmd_set_port() {
    require_installed
    local new_port="${1:-}"
    [ -n "${new_port}" ] || die "用法: $0 set-port <端口>（默认 443）"
    validate_port "${new_port}" || die "端口不合法: ${new_port}"
    new_port="$(normalize_port "${new_port}")"
    [ "${new_port}" != "${CFG_PORT}" ] \
        || { log "当前主端口已经是 ${new_port}。"; return 0; }
    main_port_in_use \
        || die "当前功能 (${CFG_FEATURES}) 不使用主端口（纯 SS2022 用其随机/指定端口，AnyTLS 用 set-anytls-port），无需改主端口。"
    # 统一端口模型校验（内部端口/互斥），副作用前完成
    local old_port="${CFG_PORT}" err=""
    CFG_PORT="${new_port}"
    if ! err="$(port_model_error)"; then
        CFG_PORT="${old_port}"
        die "${err}"
    fi
    CFG_PORT="${old_port}"
    if needs_nginx && ! { feature_enabled cdn \
        && [ "${new_port}" = "${CFG_CDN_ORIGIN_PORT}" ]; }; then
        check_port_free "${new_port}" tcp "nginx SNI 分流"
    elif feature_enabled reality; then
        check_port_free "${new_port}" tcp "Reality 入站"
    fi
    feature_enabled hy2 && check_port_free "${new_port}" udp "Hysteria2"
    local port_note="客户端须重新导入；防火墙差量同步"
    feature_enabled camo \
        && port_note="客户端须重新导入；伪装域名橙云/灰云与 zone SSL Strict 随之同步，防火墙差量同步"
    confirm "确认把主端口从 ${old_port} 改为 ${new_port}？（${port_note}）" || return 1
    begin_change
    install_traps
    CFG_PORT="${new_port}"
    finish_change
    # 端口变化影响伪装域名橙云状态（443 橙云、自定义灰云），立即同步
    # DNS 并确保橙云时 zone SSL 为 Full Strict（cmd_ddns 内含）。
    local ddns_rc=0
    if needs_cf_cert; then
        cmd_ddns || ddns_rc=$?
    fi
    print_client_info
    firewall_reminder
    if [ "${ddns_rc}" -ne 0 ]; then
        # 端口已改且服务已重启，但 DNS 橙云/灰云与 SSL Strict
        # 未同步：如实报部分成功并以非零退出，不假装全成功。
        # 定时 DDNS 会重试，修好 Token/网络后也可手动 singbox ddns。
        warn "主端口已改为 ${CFG_PORT}，但 DNS 橙云状态/SSL Strict 同步失败（退出码 ${ddns_rc}）：伪装域名橙云/灰云可能与新端口不一致。定时 DDNS 会自动重试；也可修好后手动运行 singbox ddns 立即同步。"
        return "${ddns_rc}"
    fi
    log "主端口已改为 ${CFG_PORT}。"
}

cmd_set_anytls_port() {
    require_installed
    feature_enabled anytls || die "anytls 功能未启用。先 $0 enable anytls。"
    local new_port="${1:-}"
    [ -n "${new_port}" ] || die "用法: $0 set-anytls-port <端口|random>（新装/新加默认随机高位 ${RANDOM_PORT_MIN}-${RANDOM_PORT_MAX}）"
    case "$(printf '%s' "${new_port}" | tr 'A-Z' 'a-z')" in
        random)
            new_port="$(resolve_anytls_port_spec "random")" \
                || die "AnyTLS 随机端口生成失败，请手动指定端口。" ;;
        *)
            validate_port "${new_port}" || die "端口不合法: ${new_port}（应为 1-65535，或 random）"
            new_port="$(normalize_port "${new_port}")" ;;
    esac
    [ "${new_port}" != "${CFG_ANYTLS_PORT}" ] \
        || { log "当前 AnyTLS 端口已经是 ${new_port}。"; return 0; }
    local old_port="${CFG_ANYTLS_PORT}" err=""
    CFG_ANYTLS_PORT="${new_port}"
    if ! err="$(port_model_error)"; then
        CFG_ANYTLS_PORT="${old_port}"
        die "${err}"
    fi
    CFG_ANYTLS_PORT="${old_port}"
    check_port_free "${new_port}" tcp "AnyTLS 入站"
    confirm "确认把 AnyTLS 端口从 ${old_port} 改为 ${new_port}？（节点链接变化，客户端须重新导入；云安全组需放行新端口 TCP ${new_port}；防火墙差量同步）" || return 1
    begin_change
    install_traps
    CFG_ANYTLS_PORT="${new_port}"
    finish_change
    log "AnyTLS 端口已改为 ${CFG_ANYTLS_PORT}，节点链接已变化，请重新导入 AnyTLS 节点，并确认云安全组已放行 TCP ${CFG_ANYTLS_PORT}。"
    print_client_info
    firewall_reminder
}


cmd_set_hy2_obfs() {
    require_installed
    feature_enabled hy2 || die "hy2 功能未启用。先 $0 enable hy2。"
    local target
    target="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "${target}" in
        gecko|salamander|off|none) ;;
        *) die "用法: $0 set-hy2-obfs <gecko|salamander|off>（当前 $(hy2_obfs_display)；新装默认 gecko，存量保持原类型不自动迁移）" ;;
    esac
    [ "${target}" = "none" ] && target="off"
    local cur
    cur="$(hy2_obfs_display)"
    if [ "${target}" = "${cur}" ] || { [ "${target}" = "off" ] && [ "${cur}" = "关" ]; }; then
        log "Hy2 混淆已经是 ${cur}。"
        return 0
    fi
    local note="切换混淆类型后 Hy2 节点链接变化，客户端须重新导入。"
    if [ "${target}" = "gecko" ]; then
        note="${note} gecko 客户端需 sing-box 1.14+ / mihomo 1.19.34+ / hysteria 2.9.2+，老客户端可能丢节点；v2rayNG 旧版导入可能握手失败，可换客户端或改用 salamander。"
    fi
    confirm "确认把 Hy2 混淆从 ${cur} 改为 ${target}？（${note}）" || return 1
    begin_change
    install_traps
    if [ "${target}" = "off" ]; then
        CFG_HY2_OBFS=0
    else
        CFG_HY2_OBFS=1
        CFG_HY2_OBFS_TYPE="${target}"
        ensure_hy2_obfs
        # 从关切回开时旧密码已被清，补生成（prepare_secrets 同口径）
        [ -n "${CFG_HY2_OBFS_PASSWORD}" ] \
            || CFG_HY2_OBFS_PASSWORD="$(gen_password)"
    fi
    finish_change
    log "Hy2 混淆已改为 $(hy2_obfs_display)，请重新导入 Hy2 节点。"
    print_client_info
}

cmd_set_cdn_origin_port() {
    require_installed
    feature_enabled cdn || die "cdn 功能未启用。先 $0 enable cdn。"
    local spec="${1:-}" new_port
    [ -n "${spec}" ] || die "用法: $0 set-cdn-origin-port <端口|random>（任意未占用端口）"
    new_port="$(resolve_cdn_origin_port "${spec}")" \
        || die "CDN 回源端口不合法，已取消。"
    [ "${new_port}" != "${CFG_CDN_ORIGIN_PORT}" ] \
        || { log "CDN 回源端口已经是 ${new_port}。"; return 0; }
    local old_port="${CFG_CDN_ORIGIN_PORT}" err=""
    CFG_CDN_ORIGIN_PORT="${new_port}"
    if ! err="$(port_model_error)"; then
        CFG_CDN_ORIGIN_PORT="${old_port}"
        die "${err}"
    fi
    CFG_CDN_ORIGIN_PORT="${old_port}"
    [ "${new_port}" = "${CFG_PORT}" ] \
        || check_port_free "${new_port}" tcp "CDN 回源"
    confirm "确认把 CDN 回源端口从 ${old_port} 改为 ${new_port}？（同步 Origin Rule 与防火墙；客户端地址不变）" || return 1
    begin_change
    install_traps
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
    if ! feature_enabled cdn && ! feature_enabled tunnel; then
        die "cdn/tunnel 功能均未启用。先 $0 enable cdn 或 $0 enable tunnel。"
    fi
    # 空白=默认优选域名；域名/IP 均可，可带 :端口。
    parse_preferred_address "${1:-}" \
        || die "优选地址不合法: ${1:-}（域名/IP，可带 :端口，空白用默认 ${DEFAULT_CDN_PREFERRED_DOMAIN}）"
    local addr="${PREF_ADDR}" port="${PREF_PORT}" is_ip="${PREF_IS_IP}"
    # 填 IP 且启用 CDN：先验边缘授权（Tunnel 不受 1034
    # 影响不用验；只有 Tunnel 时直接用）。
    if [ "${is_ip}" -eq 1 ] && feature_enabled cdn \
        && [ -n "${CFG_CDN_DOMAIN}" ]; then
        if ! preferred_ip_verdict "${addr}" "${port}" "${CFG_CDN_DOMAIN}"; then
            if [ "${ASSUME_YES}" -eq 1 ] || [ ! -t 0 ]; then
                warn "非交互模式：仍按输入使用该 IP。"
            else
                menu_choose '该 IP 可能不通，怎么处理？' '1' '返回' '选择: ' \
                    "1) 用默认优选域名 ${DEFAULT_CDN_PREFERRED_DOMAIN}:443" \
                    "2) 执意用这个 IP ${addr}:${port}" \
                    '0) 返回' || return 1
                case "${MENU_CHOICE}" in
                    1) addr="${DEFAULT_CDN_PREFERRED_DOMAIN}"; port=443 ;;
                    2) ;;
                    *) return 1 ;;
                esac
            fi
        fi
    fi
    local shown="${addr}:${port}"
    validate_ipv6 "${addr}" && shown="[${addr}]:${port}"
    confirm "确认把优选地址改为 ${shown}？（客户端须重新导入 CDN/Tunnel 节点）" || return 1
    begin_change
    install_traps
    CFG_CDN_PREFERRED_DOMAIN="${addr}"
    CFG_CDN_PREFERRED_PORT="${port}"
    finish_change
    log "优选地址已改为 ${shown}（CDN/Tunnel 共用）。"
    print_client_info
}

cmd_set_reality_domain() {
    require_installed
    feature_enabled reality || die "reality 功能未启用。先 $0 enable reality。"
    local domain
    domain="$(normalize_domain "${1:-}")"
    [ -n "${domain}" ] || die "用法: $0 set-reality-domain <完整域名>"
    validate_reality_target "${domain}"
    confirm "确认把 Reality 域名从 ${CFG_REALITY_TARGET} 改为 ${domain}？（客户端须重新导入）" || return 1
    begin_change
    install_traps
    CFG_REALITY_TARGET="${domain}"
    finish_change
    log "Reality 域名已改为 ${domain}。"
    print_client_info
}

cmd_set_reality_inner() {
    # 原地切换 Reality 内层（vless <-> anytls）：只装 Reality
    # 一个协议时删重加被「至少保留一个协议」拦住，必须有
    # 原地切换入口。目标域名/密钥对/short ID/主端口/出站
    # 绑定全保留，只换内层凭据（uuid 与 reality_anytls_password
    # 一并清掉重生成，旧链接不复活）；节点链接变化须重新导入。
    require_installed
    feature_enabled reality || die "reality 功能未启用。先 $0 enable reality。"
    local target cur cur_display target_display
    target="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "${target}" in
        vless|anytls) ;;
        *) die "用法: $0 set-reality-inner <vless|anytls>（当前内层 $(reality_inner_display)；anytls ${REALITY_ANYTLS_CLIENT_NOTE}）" ;;
    esac
    cur="$(reality_inner)"
    cur_display="$(reality_inner_display)"
    if [ "${target}" = "anytls" ]; then
        target_display="AnyTLS"
    else
        target_display="VLESS+Vision"
    fi
    if [ "${target}" = "${cur}" ]; then
        log "Reality 内层已经是 ${cur_display}。"
        return 0
    fi
    local note="目标域名/密钥/short ID/主端口/出站绑定保留，只换内层凭据；节点链接变化须重新导入，旧链接重启后失效。"
    if [ "${target}" = "anytls" ]; then
        note="${note}提醒: AnyTLS 内层${REALITY_ANYTLS_CLIENT_NOTE}。"
    fi
    confirm "确认把 Reality 内层从 ${cur_display} 改为 ${target_display}？（${note}）" || return 1
    begin_change
    install_traps
    CFG_REALITY_INNER="${target}"
    # 切到 AnyTLS 且此前无填充方案（没装过独立 AnyTLS）时
    # 现生成；切回 vless 保留方案（独立 AnyTLS 可能在用，
    # 再切回来沿用同一套）。
    [ "${target}" = "anytls" ] && ensure_anytls_padding
    # 全部出站（含 direct 与未绑 Reality 的中转）的 Reality
    # 内层凭据清掉重生成：绑定不变，绑了 Reality 的按新内层
    # 补凭据，未绑的只清残留、防日后绑定时旧凭据复活。
    # 任一文件失败 die 触发事务回滚，不留新旧混搭。
    local name
    for name in $(all_outbound_names); do
        [ -f "${CREDENTIALS_DIR}/${name}.json" ] || continue
        reset_credential_fields "${name}" reality \
            || die "重置出站 ${name} 的 Reality 内层凭据失败，已回滚。"
    done
    finish_change
    log "Reality 内层已改为 ${target_display}，请重新导入 Reality 节点。"
    print_client_info
}

cmd_set_node_name_prefix() {
    require_installed
    # 无参数/空参数/none = 清空前缀，必须可靠成功（菜单回车清空同理）；
    # auto = 按本机公网 IP 重新探测生成国家-公司名首词前缀。
    local prefix
    if node_name_prefix_pure_separators "${1:-}"; then
        die "节点名前缀不合法: ${1:-}（纯分隔符不算前缀；无前缀请用 none，自动生成用 auto）"
    fi
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        auto) prefix="$(auto_node_name_prefix)" ;;
        none|'') prefix="" ;;
        *) prefix="$(normalize_node_name_prefix "${1:-}")" ;;
    esac
    valid_node_name_prefix "${prefix}" \
        || die "节点名前缀不合法: ${prefix}（字母/数字/连字符/下划线，可带国旗 emoji 前缀）"
    confirm "确认把节点名前缀改为 '${prefix:-（清空）}'？（客户端节点名变化，凭据不变）" || return 1
    begin_change
    install_traps
    CFG_NODE_NAME_PREFIX="${prefix}"
    finish_change
    log "节点名前缀已更新。"
    print_client_info
}

cmd_set_token() {
    require_installed
    needs_cf \
        || die "当前为免域名模式（${CFG_FEATURES}），不需要 Cloudflare Token；添加 CDN/Tunnel/AnyTLS/Hy2 时会再询问，不提前落盘。"
    local new_token="${1:-}"
    if [ -z "${new_token}" ]; then
        [ -t 0 ] || die "用法: $0 set-token（交互隐藏输入）或 CLOUDFLARE_TOKEN=... $0 set-token --yes"
        printf '新 Cloudflare API Token（隐藏输入，0 返回）: '
        prompt_read new_token silent || { printf '\n\n已取消。\n\n'; return 1; }
        new_token="$(strip_outer_quotes "$(strip_all_whitespace "${new_token}")")"
        [ "${new_token}" != "0" ] || { log "已取消，未做改动。"; return 1; }
    fi
    [ -n "${new_token}" ] || die "Token 为空，已取消。"
    validate_cf_token "${new_token}" \
        || die "Token 含非法字符（只允许字母/数字/._~-），请检查是否复制完整。旧 Token 保留未换。"
    local old_token="${CFG_TOKEN}"
    CFG_TOKEN="${new_token}"
    if ! cf_verify_token; then
        CFG_TOKEN="${old_token}"
        die "新 Token 验证失败（无效/过期或缺 Zone Read），旧 Token 保留未换。"
    fi
    if needs_cf; then
        if ! cf_list_zones >/dev/null; then
            CFG_TOKEN="${old_token}"
            die "新 Token 列域名失败，旧 Token 保留未换。"
        fi
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        local need_origin=0
        feature_enabled cdn && need_origin=1
        if ! cf_probe_zone "${CFG_ZONE_ID}" "${need_origin}"; then
            local missing="${CF_MISSING_PERMISSIONS}"
            CFG_TOKEN="${old_token}"
            die "新 Token 在主域名 ${CFG_ZONE} 权限不足，缺: ${missing}。旧 Token 保留未换。"
        fi
        [ -n "${CF_OPTIONAL_MISSING}" ] \
            && warn "可选权限缺失（不阻断）: ${CF_OPTIONAL_MISSING}"
        if feature_enabled tunnel; then
            local t_account=""
            t_account="$(cf_account_id_for_zone "${CFG_TUNNEL_ZONE:-${CFG_ZONE}}" || true)"
            if [ -z "${t_account}" ] || ! cf_probe_tunnel "${t_account}"; then
                local missing3="${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit}"
                CFG_TOKEN="${old_token}"
                die "新 Token Tunnel 权限不足，缺: ${missing3}。旧 Token 保留未换。"
            fi
            CFG_CF_ACCOUNT_ID="${t_account}"
        else
            # Tunnel 未启用时存量 account id 是旧 Token/旧 zone
            # 残留，换 Token 后必须清掉，增 Tunnel 时现取，
            # 否则旧 account + 新 Token 建隧道报 10000。
            CFG_CF_ACCOUNT_ID=""
        fi
        # 分主域名时伪装 zone 也要探，不能换完才发现伪装域名没权限
        if separate_camo_zone; then
            CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
            if ! cf_probe_zone "${CFG_CAMO_ZONE_ID}" 0; then
                local missing2="${CF_MISSING_PERMISSIONS}"
                CFG_TOKEN="${old_token}"
                die "新 Token 在伪装主域名 ${CFG_CAMO_ZONE} 权限不足，缺: ${missing2}。旧 Token 保留未换。"
            fi
        fi
    fi
    # Tunnel 未启用时清存量 account id（needs_cf 为假也清），
    # 增 Tunnel 时现取，避免旧 account + 新 Token 报 10000。
    feature_enabled tunnel || CFG_CF_ACCOUNT_ID=""
    if ! confirm "新 Token 验证通过（主域名 ${CFG_ZONE}$(separate_camo_zone && printf '、伪装主域名 %s' "${CFG_CAMO_ZONE}")权限均已探），确认替换？"; then
        CFG_TOKEN="${old_token}"
        return 1
    fi
    begin_change
    install_traps
    finish_change
    log "Cloudflare Token 已更换。"
}

cmd_reset_credentials() {
    require_installed
    # 用法: reset-credentials [协议|cdn-path|tunnel-path|all] [出站名]
    # 指定出站名 = 只重置该出站的凭据，不连带轮换共享密钥
    # （Reality 密钥对/short_id、Hy2 混淆密码、SS2022 服务器
    # PSK）；共享轮换只在不带出站名时发生，确认文案明示。
    local target="${1:-all}" outbound="${2:-}"
    target="$(printf '%s' "${target}" | tr 'A-Z' 'a-z')"
    case "${target}" in
        reality|anytls|hy2|cdn|tunnel|ss2022|cdn-path|tunnel-path|all) ;;
        *) die "重置范围不合法: ${target}（可选 reality/anytls/hy2/cdn/tunnel/ss2022/cdn-path/tunnel-path/all）。" ;;
    esac
    if [ "${target}" = "cdn-path" ]; then
        feature_enabled cdn || die "cdn 功能未启用，不能重置 CDN 秘密路径。"
        [ -z "${outbound}" ] || die "cdn-path 重置不带出站名参数。"
    elif [ "${target}" = "tunnel-path" ]; then
        feature_enabled tunnel || die "tunnel 功能未启用，不能重置 Tunnel 秘密路径。"
        [ -z "${outbound}" ] || die "tunnel-path 重置不带出站名参数。"
    elif [ "${target}" != "all" ]; then
        feature_enabled "${target}" \
            || die "协议 ${target} 当前未启用（已启用: ${CFG_FEATURES}），无需重置其凭据。"
    fi
    if [ -n "${outbound}" ] && [ "${outbound}" != "direct" ]; then
        validate_outbound_name "${outbound}" \
            || die "出站名字不合法: ${outbound}（1-32 位字母/数字/连字符/下划线）。"
        [ -f "${OUTBOUNDS_DIR}/${outbound}.json" ] \
            || die "没有名为 ${outbound} 的出站。$0 list-outbounds 查看。"
    fi
    if [ -n "${outbound}" ] && [ ! -f "${CREDENTIALS_DIR}/${outbound}.json" ]; then
        die "没有出站 ${outbound} 的凭据文件。"
    fi
    if [ -n "${outbound}" ] && [ "${target}" != "all" ] \
        && ! outbound_bound_to "${outbound}" "${target}"; then
        die "出站 ${outbound} 未绑定协议 ${target}（绑定: $(bindings_display "${outbound}")），没有可重置的凭据。先 set-binding 绑定，或重置 all。"
    fi
    local scope_note=""
    if [ -n "${outbound}" ]; then
        scope_note="只重置出站 ${outbound} 的凭据，不轮换 Reality 密钥对/Hy2 混淆密码/SS2022 服务器 PSK（共享轮换请不带出站名运行；AnyTLS 填充方案随重置一并轮换，服务端下发、链接不变）"
    elif [ "${target}" = "cdn-path" ]; then
        scope_note="只换 CDN 秘密路径并同步 Origin/Cache 规则"
    elif [ "${target}" = "tunnel-path" ]; then
        scope_note="只换 Tunnel 秘密路径（sing-box 入站与隧道 ingress 路径分流同步）"
    else
        scope_note="重置全部出站凭据，并连带轮换共享密钥（Reality 密钥对/short_id、Hy2 混淆密码、SS2022 服务器 PSK、AnyTLS 填充方案，按目标范围）"
    fi
    confirm_numbered "确认重置凭据（${target}${outbound:+，出站 ${outbound}}）？${scope_note}。端口、域名、证书、出站绑定、节点名不变，只换凭据；节点链接将变化、须重新导入，旧链接重启后立即失效。" || return 1
    begin_change
    install_traps
    if [ "${target}" = "cdn-path" ]; then
        feature_enabled cdn || die "cdn 功能未启用。"
        CFG_CDN_PATH="/$(openssl rand -hex 16)"
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        cf_set_cdn_rules "${CFG_ZONE_ID}"
    elif [ "${target}" = "tunnel-path" ]; then
        feature_enabled tunnel || die "tunnel 功能未启用。"
        # ingress 按秘密路径分流，换路径必须同步 ingress，
        # 否则新路径落伪装站、节点不通。先记旧 ingress 补偿
        # 日志，失败回滚恢复旧路径分流。
        [ -n "${CFG_TOKEN}" ] && [ -n "${CFG_CF_ACCOUNT_ID}" ] \
            && [ -n "${CFG_TUNNEL_ID}" ] \
            || die "换 Tunnel 秘密路径需要同步隧道 ingress，但状态里缺 Cloudflare Token/账户/隧道 ID。先运行 singbox repair 同步后再重置。"
        cf_journal_record "tunnel-ingress:${CFG_TUNNEL_ID}" \
            "$(jq -cn --arg a "${CFG_CF_ACCOUNT_ID}" --arg id "${CFG_TUNNEL_ID}" \
                --arg h "${CFG_TUNNEL_DOMAIN}" --arg p "${CFG_TUNNEL_PATH}" \
                '{kind:"tunnel-ingress",account_id:$a,tunnel_id:$id,hostname:$h,path:$p}')"
        CFG_TUNNEL_PATH="/$(openssl rand -hex 16)"
        cf_ensure_tunnel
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
        # AnyTLS 填充方案随密码重置一并轮换（服务端 in-band 下发，
        # 客户端链接不变；单出站重置也换，不影响其它出站链接）。
        if { [ "${target}" = "all" ] || [ "${target}" = "anytls" ] \
                || [ "${target}" = "reality" ]; } \
            && { feature_enabled anytls || reality_inner_anytls; }; then
            local old_padding="${CFG_ANYTLS_PADDING}" tries=0
            CFG_ANYTLS_PADDING="$(random_anytls_padding)"
            while [ "${CFG_ANYTLS_PADDING}" = "${old_padding}" ] \
                && [ "${tries}" -lt 5 ]; do
                CFG_ANYTLS_PADDING="$(random_anytls_padding)"
                tries=$((tries + 1))
            done
        fi
        # 共享密钥轮换只在不指定出站时：指定单出站不连带
        # 让其它出站的 Reality/Hy2/SS2022 节点一起失效。
        if [ -z "${outbound}" ]; then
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
    fi
    finish_change
    log "凭据已重置，请重新导入节点。"
    print_client_info
}


cmd_set_tunnel_domain() {
    # $1 前缀 $2 主域名（可空）。改 Tunnel 域名：新 DNS+ingress
    # 生效、服务正常后才删旧 CNAME；失败回滚旧域名/ingress/DNS。
    # 同账户隧道本身与名称不变；跨 Cloudflare 账户换主域名时
    # 旧隧道在旧账户、新账户须新建（或复用同名）隧道，新隧道
    # 生效后删旧账户旧隧道，删失败只警告手动删、不回滚已生效
    # 的新隧道（v2.8.19）。不涉及证书。
    feature_enabled tunnel || die "tunnel 功能未启用。先 $0 enable tunnel。"
    local prefix zone old_domain old_zone old_prefix new_domain
    local old_tunnel_id old_account_id cross_account=0
    prefix="$(normalize_domain "${1:-}")"
    [ -n "${prefix}" ] || die "缺少新前缀。"
    validate_prefix "${prefix}" || die "前缀不合法: ${prefix}"
    old_domain="${CFG_TUNNEL_DOMAIN}"
    old_zone="${CFG_TUNNEL_ZONE:-${CFG_CAMO_ZONE:-${CFG_ZONE}}}"
    old_prefix="${CFG_TUNNEL_PREFIX}"
    old_tunnel_id="${CFG_TUNNEL_ID}"
    old_account_id="${CFG_CF_ACCOUNT_ID}"
    zone="$(normalize_domain "${2:-}")"
    [ -n "${zone}" ] || zone="${old_zone}"
    validate_hostname "${zone}" || die "主域名不合法: ${zone}"
    new_domain="$(join_domain "${prefix}" "${zone}")"
    if [ "${new_domain}" = "${old_domain}" ]; then
        log "tunnel 域名已经是 ${new_domain}，无需修改。"
        return 0
    fi
    if [ "${new_domain}" = "${CFG_CAMO_DOMAIN}" ] \
        || [ "${new_domain}" = "${CFG_CDN_DOMAIN}" ] \
        || [ "${new_domain}" = "$(normalize_domain "${CFG_REALITY_TARGET:-}")" ]; then
        die "新域名 ${new_domain} 与伪装/CDN/Reality 域名冲突，已拒绝。"
    fi
    [ -n "${CFG_TOKEN}" ] || die "改 Tunnel 域名需要 Cloudflare Token（状态里无 Token）。"
    local vrc=0
    cf_verify_and_list_zones || vrc=$?
    [ "${vrc}" -ne 1 ] || die "Cloudflare Token 验证失败：可能无效/过期，或缺 Zone Read 权限。"
    [ "${vrc}" -ne 2 ] || die "列出 Cloudflare 域名失败：Token 可能缺 Zone Read 权限。"
    local new_zone_id
    new_zone_id="$(cf_zone_id_for "${zone}")"
    cf_probe_zone "${new_zone_id}" 0 \
        || die "Tunnel 主域名 ${zone} 权限不足，缺: ${CF_MISSING_PERMISSIONS}。"
    CFG_CF_ACCOUNT_ID="$(cf_account_id_for_zone "${zone}" || true)"
    if [ -z "${CFG_CF_ACCOUNT_ID}" ] \
        || ! cf_probe_tunnel "${CFG_CF_ACCOUNT_ID}"; then
        die "Tunnel 权限不足，缺: ${CF_MISSING_PERMISSIONS:-Account Cloudflare Tunnel Edit}。"
    fi
    # 旧隧道所属账户：存量 account id 优先（换 Token 时已刷新/
    # 清除，见 v2.8.17），为空时按旧主域名现取。两者都拿不到
    # 则无法判断/删除旧隧道，收尾时明确提示手动确认。
    if [ -z "${old_account_id}" ] && [ -n "${old_tunnel_id}" ]; then
        old_account_id="$(cf_account_id_for_zone "${old_zone}" || true)"
    fi
    if [ -n "${old_tunnel_id}" ] && [ -n "${old_account_id}" ] \
        && [ "${old_account_id}" != "${CFG_CF_ACCOUNT_ID}" ]; then
        cross_account=1
    fi
    # 暂定新值做 DNS 冲突检查（改名选项会同步 CFG_TUNNEL_*）
    CFG_TUNNEL_PREFIX="${prefix}"; CFG_TUNNEL_DOMAIN="${new_domain}"
    CFG_TUNNEL_ZONE="${zone}"; CFG_TUNNEL_ZONE_ID="${new_zone_id}"
    if ! cf_check_dns_conflicts "${new_zone_id}" "${new_domain}"; then
        CFG_TUNNEL_PREFIX="${old_prefix}"; CFG_TUNNEL_DOMAIN="${old_domain}"
        CFG_TUNNEL_ZONE="${old_zone}"; CFG_TUNNEL_ZONE_ID=""
        CFG_CF_ACCOUNT_ID="${old_account_id}"
        return 1
    fi
    prefix="${CFG_TUNNEL_PREFIX}"; new_domain="${CFG_TUNNEL_DOMAIN}"
    local tunnel_note="隧道 ${CFG_TUNNEL_NAME} 不变"
    if [ "${cross_account}" -eq 1 ]; then
        tunnel_note="新主域名属另一 Cloudflare 账户，将在新账户新建隧道 ${CFG_TUNNEL_NAME}，生效后删除旧账户的旧隧道"
    fi
    if ! confirm "确认把 Tunnel 域名从 ${old_domain:-无} 改为 ${new_domain}？（${tunnel_note}；新 DNS+ingress 生效、服务正常后删旧 CNAME、无反悔；客户端须重新导入）"; then
        CFG_TUNNEL_PREFIX="${old_prefix}"; CFG_TUNNEL_DOMAIN="${old_domain}"
        CFG_TUNNEL_ZONE="${old_zone}"; CFG_TUNNEL_ZONE_ID=""
        CFG_CF_ACCOUNT_ID="${old_account_id}"
        return 1
    fi
    begin_change
    install_traps
    if [ "${cross_account}" -eq 1 ]; then
        # 跨账户：旧隧道全程不动（回滚后仍可用），不记其
        # ingress 补偿（旧账户+旧 ID 的 ingress 没被改过）；
        # 清旧 ID 让 cf_ensure_tunnel 在新账户复用同名或新建，
        # 新建的隧道由其 journal 记录、回滚时删除。
        CFG_TUNNEL_ID=""
    else
        cf_journal_record "tunnel-ingress:${CFG_TUNNEL_ID}" \
            "$(jq -cn --arg a "${CFG_CF_ACCOUNT_ID}" --arg id "${CFG_TUNNEL_ID}" \
                --arg h "${old_domain}" --arg p "${CFG_TUNNEL_PATH}" \
                '{kind:"tunnel-ingress",account_id:$a,tunnel_id:$id,hostname:$h,path:$p}')"
    fi
    ensure_cloudflared_binary
    cf_ensure_tunnel
    finish_change keep_backup
    if [ -n "${old_domain}" ] && [ "${old_domain}" != "${new_domain}" ]; then
        local old_zone_id=""
        if [ "${old_zone}" = "${zone}" ]; then
            old_zone_id="${new_zone_id}"
        else
            old_zone_id="$(cf_zone_id_for "${old_zone}")" \
                || die "查询旧 Tunnel 域名 ${old_domain} 所在 zone 失败，改域名已回滚。"
        fi
        cf_delete_record_type "${old_zone_id}" CNAME "${old_domain}" \
            || die "删除旧 Tunnel 域名 ${old_domain} 的 CNAME 失败，改域名已回滚。"
    fi
    # 到这里新隧道 DNS/ingress 已生效、服务已重启正常、旧
    # CNAME 已删：跨账户时删旧账户旧隧道。删失败不回滚已
    # 生效的新隧道，只警告手动删（账户/隧道名/ID 明示）。
    if [ "${cross_account}" -eq 1 ]; then
        if cf_tunnel_delete_api "${old_account_id}" "${old_tunnel_id}"; then
            log "Cloudflare: 已删除旧账户 ${old_account_id} 的旧 Tunnel ${CFG_TUNNEL_NAME}（${old_tunnel_id}）。"
        else
            warn "旧账户 ${old_account_id} 的旧 Tunnel ${CFG_TUNNEL_NAME}（${old_tunnel_id}）删除失败，新隧道已生效不受影响；请到 Cloudflare Zero Trust（账户 ${old_account_id}）手动删除该隧道。"
        fi
    elif [ -n "${old_tunnel_id}" ] && [ -z "${old_account_id}" ] \
        && [ "${CFG_TUNNEL_ID}" != "${old_tunnel_id}" ]; then
        warn "无法确认旧 Tunnel ${CFG_TUNNEL_NAME}（${old_tunnel_id}）所属账户，未自动删除；如它不在当前账户 ${CFG_CF_ACCOUNT_ID}，请到 Cloudflare Zero Trust 手动删除。"
    fi
    CF_JOURNAL_FILE=""
    CHANGE_BACKUP=""
    offer_test_nodes
    log "tunnel 域名已更新为 ${new_domain}。旧域名 ${old_domain} 的 CNAME 已删除。"
    print_client_info
}

cmd_set_domain() {
    # 用法: set-domain <camo|cdn|tunnel> <前缀> [主域名]
    require_installed
    # 存量路径不自动重抽伪装身份（同进程刚装完进菜单也一样）；
    # 本次新定伪装前缀时 prompt/非交互自动分支会重新置 1。
    CAMO_PREFIX_AUTO=0
    local kind prefix="${2:-}" zone="${3:-}"
    kind="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "${kind}" in
        tunnel) cmd_set_tunnel_domain "${prefix}" "${zone}"; return $? ;;
        camo|cdn) ;;
        *) die "用法: $0 set-domain <camo|cdn|tunnel> <前缀> [主域名]（v2.3.0 起无节点域名，AnyTLS/Hy2 用伪装域名）" ;;
    esac
    # 校验前置：功能须已启用（未启用先 enable，不要借改域名偷偷启用）
    if [ "${kind}" = "camo" ] && ! feature_enabled camo; then
        die "camo 功能未启用。先 $0 enable camo（或 anytls/hy2 自动带 camo）。"
    fi
    if [ "${kind}" = "cdn" ] && ! feature_enabled cdn; then
        die "cdn 功能未启用。先 $0 enable cdn。"
    fi
    [ -n "${prefix}" ] || die "缺少新前缀。"
    validate_prefix "$(normalize_domain "${prefix}")" \
        || die "前缀不合法: ${prefix}"
    prefix="$(normalize_domain "${prefix}")"
    local old_domain="" old_zone="" old_camo_zone="${CFG_CAMO_ZONE}" \
        old_main_zone="${CFG_ZONE}" old_sep="${CFG_SEPARATE_CAMO_ZONE}" \
        old_camo_prefix="${CFG_CAMO_PREFIX}" old_cdn_prefix="${CFG_CDN_PREFIX}" \
        old_camo_domain="${CFG_CAMO_DOMAIN}" old_cdn_domain="${CFG_CDN_DOMAIN}" \
        was_separate_retained=0
    separate_camo_zone_retained && was_separate_retained=1
    case "${kind}" in
        camo) old_domain="${CFG_CAMO_DOMAIN}"; old_zone="${CFG_CAMO_ZONE}" ;;
        cdn) old_domain="${CFG_CDN_DOMAIN}"; old_zone="${CFG_ZONE}" ;;
    esac
    if [ -n "${zone}" ]; then
        zone="$(normalize_domain "${zone}")"
        validate_hostname "${zone}" || die "主域名不合法: ${zone}"
    else
        zone="${old_zone}"
    fi
    local new_domain
    new_domain="$(join_domain "${prefix}" "${zone}")"
    if [ "${new_domain}" = "${old_domain}" ]; then
        log "${kind} 域名已经是 ${new_domain}，无需修改。"
        return 0
    fi
    # 与另一域名 / Reality 域名冲突前置校验
    local other_domain=""
    [ "${kind}" = "camo" ] && other_domain="${CFG_CDN_DOMAIN}"
    [ "${kind}" = "cdn" ] && other_domain="${CFG_CAMO_DOMAIN}"
    if [ -n "${other_domain}" ] && [ "${new_domain}" = "${other_domain}" ]; then
        die "新域名 ${new_domain} 与另一域名相同，伪装与 CDN 不能同名。"
    fi
    if feature_enabled reality \
        && [ "$(normalize_domain "${CFG_REALITY_TARGET}")" = "${new_domain}" ]; then
        die "新域名 ${new_domain} 与 Reality 域名相同，SNI 分流会撞，已拒绝。"
    fi
    if [ -n "${CFG_TUNNEL_DOMAIN}" ] && [ "${new_domain}" = "${CFG_TUNNEL_DOMAIN}" ]; then
        die "新域名 ${new_domain} 与 Tunnel 域名相同，已拒绝。"
    fi
    [ "${kind}" = "camo" ] && camo_prefix_sync_hint
    # 暂定新值做完整校验：域名模型、Token 双 zone 探针、DNS 冲突
    case "${kind}" in
        cdn)
            CFG_CDN_PREFIX="${prefix}"; CFG_CDN_DOMAIN=""
            CFG_ZONE="${zone}"; CFG_ZONE_ID=""
            ;;
        camo)
            CFG_CAMO_PREFIX="${prefix}"; CFG_CAMO_DOMAIN=""
            CFG_CAMO_ZONE="${zone}"; CFG_CAMO_ZONE_ID=""
            if ! feature_enabled cdn && ! cdn_domain_retained; then
                # 未启用 CDN 且无保留 CDN 证书时主域名就是伪装
                # 主域名：换主域名须同步 CFG_ZONE，否则误入分
                # 主域名模式（旧 zone 继续被探针/DDNS 查询、新
                # 证书写 camo-cert.pem、旧 cert.pem 残留）。
                CFG_ZONE="${zone}"; CFG_ZONE_ID=""
                CFG_SEPARATE_CAMO_ZONE=0
            elif [ "${zone}" != "${CFG_ZONE}" ]; then
                CFG_SEPARATE_CAMO_ZONE=1
            else
                CFG_SEPARATE_CAMO_ZONE=0
            fi
            ;;
    esac
    derive_domains
    validate_cfg_domains
    ensure_cf_for_feature "${kind}"
    local dns_check_rc=0
    if [ "${kind}" = "cdn" ]; then
        cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" \
            || dns_check_rc=$?
    elif separate_camo_zone; then
        [ -n "${CFG_CAMO_ZONE_ID}" ] \
            || CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
        cf_check_dns_conflicts "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
            || dns_check_rc=$?
    else
        cf_check_dns_conflicts "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
            || dns_check_rc=$?
    fi
    if [ "${dns_check_rc}" -ne 0 ]; then
        CFG_CAMO_ZONE="${old_camo_zone}"; CFG_ZONE="${old_main_zone}"
        CFG_SEPARATE_CAMO_ZONE="${old_sep}"
        CFG_CAMO_PREFIX="${old_camo_prefix}"; CFG_CDN_PREFIX="${old_cdn_prefix}"
        CFG_CAMO_DOMAIN="${old_camo_domain}"; CFG_CDN_DOMAIN="${old_cdn_domain}"
        CFG_ZONE_ID=""; CFG_CAMO_ZONE_ID=""
        return 1
    fi
    # 冲突选项里改了名：同步新前缀/新域名，后续确认与删旧数据
    # 都以改名后的域名为准。
    if [ "${kind}" = "camo" ]; then
        prefix="${CFG_CAMO_PREFIX}"; new_domain="${CFG_CAMO_DOMAIN}"
    else
        prefix="${CFG_CDN_PREFIX}"; new_domain="${CFG_CDN_DOMAIN}"
    fi
    local ssl_note=""
    if [ "${kind}" = "cdn" ] || [ "$(domain_proxied)" = "true" ]; then
        ssl_note="；橙云 zone SSL 确保 Full Strict"
    fi
    # 改域名即删旧站数据：旧 DNS/旧证书登记（CDN 另含旧 zone
    # 规则）一并删除、无反悔，不保留、不提示手动删；确认前明示。
    local confirm_msg=""
    if [ "${kind}" = "camo" ]; then
        confirm_msg="确认把伪装站域名从 ${old_domain:-无} 改为 ${new_domain}？（老站脚本内所有数据及 Cloudflare 上数据（旧 DNS 记录、旧证书登记等）将在新证书签发并生效、服务正常后一并删除、无反悔；建新 DNS、重签证书${ssl_note}；客户端须重新导入）"
    else
        confirm_msg="确认把 CDN 域名从 ${old_domain:-无} 改为 ${new_domain}？（旧 DNS 记录、旧证书登记等 Cloudflare 上旧数据将在新证书签发并生效、服务正常后一并删除、无反悔；建新 DNS、重签证书${ssl_note}；客户端须重新导入）"
    fi
    if ! confirm "${confirm_msg}"; then
        CFG_CAMO_ZONE="${old_camo_zone}"; CFG_ZONE="${old_main_zone}"
        CFG_SEPARATE_CAMO_ZONE="${old_sep}"
        CFG_CAMO_PREFIX="${old_camo_prefix}"; CFG_CDN_PREFIX="${old_cdn_prefix}"
        CFG_CAMO_DOMAIN="${old_camo_domain}"; CFG_CDN_DOMAIN="${old_cdn_domain}"
        CFG_ZONE_ID=""; CFG_CAMO_ZONE_ID=""
        return 1
    fi
    begin_change
    install_traps
    [ "${CFG_PUBLIC_IPV4_SOURCE}" = "manual" ] \
        || CFG_PUBLIC_IPV4="$(detect_public_ipv4 || true)"
    [ "${CFG_PUBLIC_IPV6_SOURCE}" = "manual" ] \
        || CFG_PUBLIC_IPV6="$(detect_public_ipv6 || true)"
    [ -n "${CFG_PUBLIC_IPV4}" ] || [ -n "${CFG_PUBLIC_IPV6}" ] \
        || die "探测不到公网 IP。用 PUBLIC_IPV4/PUBLIC_IPV6 指定后重试。"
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
    cf_ensure_ssl_strict_for_proxied
    ensure_acme
    # 先签新证书并确认生效、服务正常后才删旧数据：旧 acme
    # 登记清理延后，任一步失败事务回滚到旧域名/旧证书/旧 DNS。
    DEFER_STALE_ACME_CLEANUP=1 issue_certs
    DEFER_STALE_ACME_CLEANUP=0
    local _g _d _cert _key
    while IFS='|' read -r _g _d _cert _key; do
        [ -n "${_g}" ] || continue
        cert_reusable "${_cert}" "${_key}" "${_d}" \
            || die "新证书未生效（${_g}: ${_d}），改域名已回滚，旧数据未删。"
    done <<EOF_CERT_OK
$(cert_groups)
EOF_CERT_OK
    finish_change keep_backup
    if ! separate_camo_zone_retained \
        && { feature_enabled camo || [ "${was_separate_retained}" -eq 1 ]; }; then
        rm -f "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" \
            "${CAMO_CERT_PATH}.tmp" "${CAMO_KEY_PATH}.tmp"
    fi
    # 新证书已生效且服务正常，现在才删旧数据（事务内，失败
    # 回滚恢复旧记录与旧配置）：不保留、不提示手动删。CDN
    # 换 zone 时旧 zone 自有 Origin/Cache 规则一并删。
    if [ -n "${old_domain}" ] && [ "${old_domain}" != "${new_domain}" ]; then
        local old_zone_id=""
        if [ "${old_zone}" = "${zone}" ]; then
            if [ "${kind}" = "camo" ] && separate_camo_zone; then
                old_zone_id="${CFG_CAMO_ZONE_ID}"
            else
                old_zone_id="${CFG_ZONE_ID}"
            fi
        fi
        [ -n "${old_zone_id}" ] \
            || old_zone_id="$(cf_zone_id_for "${old_zone}")" \
            || die "查询旧域名 ${old_domain} 所在 zone（${old_zone}）失败，改域名已取消、旧数据未动。"
        [ -n "${old_zone_id}" ] \
            || die "查不到旧域名 ${old_domain} 所在 zone（${old_zone}），改域名已取消、旧数据未动。"
        if [ "${kind}" = "cdn" ] && [ "${old_zone}" != "${zone}" ]; then
            cf_remove_cdn_rules "${old_zone_id}" \
                || die "删除旧 CDN 域名 ${old_domain} 的 Origin/Cache 规则失败，改域名已回滚。"
        fi
        cf_delete_domain_records "${old_zone_id}" "${old_domain}" \
            || die "删除旧域名 ${old_domain} 的 DNS 记录失败，改域名已回滚。"
    fi
    cleanup_stale_acme_registrations
    refresh_cert_backup
    CF_JOURNAL_FILE=""
    CHANGE_BACKUP=""
    offer_test_nodes
    log "${kind} 域名已更新为 ${new_domain}。旧域名 ${old_domain} 的 DNS 记录与旧证书登记已删除。"
    print_client_info
}

# ---------- 更新 / 卸载 / 修复 / 定时任务 ----------

# ---------- 统一更新检查（脚本 / sing-box / nginx） ----------

UPD_SCRIPT_CUR="" UPD_SCRIPT_LATEST="" UPD_SCRIPT_STATE=""
UPD_SINGBOX_CUR="" UPD_SINGBOX_LATEST="" UPD_SINGBOX_STATE=""
UPD_NGINX_CUR="" UPD_NGINX_LATEST="" UPD_NGINX_STATE=""
UPD_ACME_CUR="" UPD_ACME_LATEST="" UPD_ACME_STATE=""
UPD_CLOUDFLARED_CUR="" UPD_CLOUDFLARED_LATEST="" UPD_CLOUDFLARED_STATE=""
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
    # $1 当前版本 $2 最新版本 -> latest|update|ahead|failed。
    # ahead = 当前比源上最新版还新（源回滚/本地更新），版本
    # 单调：不提供降级更新。
    [ -n "$2" ] || { printf 'failed'; return 0; }
    if version_newer "$2" "$1"; then
        printf 'update'
    elif version_newer "$1" "$2"; then
        printf 'ahead'
    else
        printf 'latest'
    fi
}

script_update_url() {
    local url="${SINGBOX_LITE_UPDATE_URL:-${DEFAULT_UPDATE_URL}}"
    # 更新脚本以 root 执行：来源只允许官方仓库 raw 地址、
    # 本机测试地址，或显式 ALLOW_FILE_UPDATE 时的 file://；
    # 任意 https 第三方地址拒绝（环境变量重定向防线）。
    if printf '%s' "${url}" | grep -Eq \
        '^https://raw\.githubusercontent\.com/ahua80-arch/singbox/[A-Za-z0-9._/-]+$|^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'; then
        :
    elif [ "${SINGBOX_LITE_ALLOW_FILE_UPDATE:-0}" = "1" ]; then
        case "${url}" in
            file://*) ;;
            *) die "脚本更新来源不在允许范围（只允许官方仓库 raw 地址或本机测试地址）: ${url}" ;;
        esac
    else
        die "脚本更新来源不在允许范围（只允许官方仓库 raw 地址或本机测试地址）: ${url}"
    fi
    printf '%s' "${url}"
}

check_script_latest() {
    # 只取头部解析版本（range 请求），取不到再全量下载解析
    local url tmp version="" proto_args=""
    url="$(script_update_url)" || return 1
    case "${url}" in
        https://*) proto_args="--proto =https --proto-redir =https" ;;
    esac
    tmp="$(mktemp "${TMPDIR:-/tmp}/singbox-lite-ver.XXXXXX")" || return 1
    if with_progress_tty "查询脚本最新版" \
            curl -fsSL ${proto_args} -r 0-8191 --connect-timeout 10 --max-time 30 \
            -o "${tmp}" "${url}" 2>/dev/null; then
        version="$(script_version_of "${tmp}")"
    fi
    if [ -z "${version}" ] && with_progress_tty "查询脚本最新版" \
            curl -fsSL ${proto_args} --connect-timeout 10 --max-time 120 \
            -o "${tmp}" "${url}" 2>/dev/null; then
        version="$(script_version_of "${tmp}")"
    fi
    rm -f "${tmp}"
    [ -n "${version}" ] || return 1
    printf '%s' "${version}"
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
    DEBIAN_FRONTEND=noninteractive with_progress "${label}" \
        "$@" >"${apt_log}" 2>&1 || rc=$?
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
    # 纯只读：只读本机已有 apt 索引（apt-cache policy），
    # 绝不 apt-get update 改索引——check-update 宣称只查不装，
    # 检查动作本身不能有写副作用。索引可能过期，候选版本
    # 以本机索引为准；真正更新 nginx 时 cmd_update_nginx
    # 会在确认后先 apt-get update 再装。
    local candidate
    candidate="$(apt-cache policy nginx 2>/dev/null | parse_nginx_candidate)"
    [ -n "${candidate}" ] && [ "${candidate}" != "(none)" ] || return 1
    printf '%s' "${candidate}"
}

rebuild_upd_selectable() {
    # 按 UPD_*_STATE 重建可更新编号清单（实查与缓存命中共用）。
    UPD_SELECTABLE=()
    [ "${UPD_SCRIPT_STATE}" = "update" ] && UPD_SELECTABLE+=(script)
    [ "${UPD_SINGBOX_STATE}" = "update" ] && UPD_SELECTABLE+=(singbox)
    case "${UPD_NGINX_STATE}" in
        update|missing|missing-stream) UPD_SELECTABLE+=(nginx) ;;
    esac
    case "${UPD_ACME_STATE}" in
        update|missing) UPD_SELECTABLE+=(acme) ;;
    esac
    case "${UPD_CLOUDFLARED_STATE}" in
        update|missing) UPD_SELECTABLE+=(cloudflared) ;;
    esac
    return 0
}

upd_failed_names() {
    # 检查失败的组件名（、分隔），无失败输出空。
    local names=""
    [ "${UPD_SCRIPT_STATE}" = "failed" ] && names="${names:+${names}、}脚本"
    [ "${UPD_SINGBOX_STATE}" = "failed" ] && names="${names:+${names}、}sing-box"
    [ "${UPD_NGINX_STATE}" = "failed" ] && names="${names:+${names}、}nginx"
    [ "${UPD_ACME_STATE}" = "failed" ] && names="${names:+${names}、}acme.sh"
    [ "${UPD_CLOUDFLARED_STATE}" = "failed" ] && names="${names:+${names}、}cloudflared"
    printf '%s' "${names}"
}

update_cache_save() {
    # 实查后把各组件当前/最新版本与状态落缓存（key=value，
    # checked_at 为 epoch 秒），供 6 小时内自动检查直接复用。
    # 尽力而为：写失败不影响本次检查结果与进菜单。
    local tmp="${UPDATE_CACHE_PATH}.tmp"
    mkdir -p "${ETC_DIR}" 2>/dev/null || return 0
    {
        printf 'checked_at=%s\n' "$(date +%s)"
        printf 'script_cur=%s\nscript_latest=%s\nscript_state=%s\n' \
            "${UPD_SCRIPT_CUR}" "${UPD_SCRIPT_LATEST}" "${UPD_SCRIPT_STATE}"
        printf 'singbox_cur=%s\nsingbox_latest=%s\nsingbox_state=%s\n' \
            "${UPD_SINGBOX_CUR}" "${UPD_SINGBOX_LATEST}" "${UPD_SINGBOX_STATE}"
        printf 'nginx_cur=%s\nnginx_latest=%s\nnginx_state=%s\n' \
            "${UPD_NGINX_CUR}" "${UPD_NGINX_LATEST}" "${UPD_NGINX_STATE}"
        printf 'acme_cur=%s\nacme_latest=%s\nacme_state=%s\n' \
            "${UPD_ACME_CUR}" "${UPD_ACME_LATEST}" "${UPD_ACME_STATE}"
        printf 'cloudflared_cur=%s\ncloudflared_latest=%s\ncloudflared_state=%s\n' \
            "${UPD_CLOUDFLARED_CUR}" "${UPD_CLOUDFLARED_LATEST}" \
            "${UPD_CLOUDFLARED_STATE}"
    } > "${tmp}" 2>/dev/null || { rm -f "${tmp}"; return 0; }
    chmod 600 "${tmp}" 2>/dev/null || true
    mv -f "${tmp}" "${UPDATE_CACHE_PATH}" 2>/dev/null \
        || rm -f "${tmp}"
    return 0
}

update_cache_clear() {
    # 执行更新后失效：下次进菜单实查，不拿旧缓存误报有更新。
    rm -f "${UPDATE_CACHE_PATH}" "${UPDATE_CACHE_PATH}.tmp" 2>/dev/null || true
    return 0
}

update_cache_load() {
    # 缓存存在、未过期（6 小时）且内容合法时填充 UPD_* 并
    # 返回 0；过期/不存在/损坏/与当前形态不符返回 1（走实查）。
    # 脚本版本或协议形态（nginx/acme/cloudflared 是否需要）变了
    # 旧缓存直接作废，不拿旧形态的状态提示更新。
    [ -f "${UPDATE_CACHE_PATH}" ] || return 1
    local checked_at="" script_cur="" script_latest="" script_state=""
    local singbox_cur="" singbox_latest="" singbox_state=""
    local nginx_cur="" nginx_latest="" nginx_state=""
    local acme_cur="" acme_latest="" acme_state=""
    local cloudflared_cur="" cloudflared_latest="" cloudflared_state=""
    local key value
    while IFS='=' read -r key value || [ -n "${key}" ]; do
        case "${value}" in *[!A-Za-z0-9._+~:-]*) return 1 ;; esac
        case "${key}" in
            checked_at) checked_at="${value}" ;;
            script_cur) script_cur="${value}" ;;
            script_latest) script_latest="${value}" ;;
            script_state) script_state="${value}" ;;
            singbox_cur) singbox_cur="${value}" ;;
            singbox_latest) singbox_latest="${value}" ;;
            singbox_state) singbox_state="${value}" ;;
            nginx_cur) nginx_cur="${value}" ;;
            nginx_latest) nginx_latest="${value}" ;;
            nginx_state) nginx_state="${value}" ;;
            acme_cur) acme_cur="${value}" ;;
            acme_latest) acme_latest="${value}" ;;
            acme_state) acme_state="${value}" ;;
            cloudflared_cur) cloudflared_cur="${value}" ;;
            cloudflared_latest) cloudflared_latest="${value}" ;;
            cloudflared_state) cloudflared_state="${value}" ;;
            *) return 1 ;;
        esac
    done < "${UPDATE_CACHE_PATH}"
    case "${checked_at}" in ''|*[!0-9]*) return 1 ;; esac
    local now age
    now="$(date +%s)"
    age=$((now - checked_at))
    [ "${age}" -ge 0 ] && [ "${age}" -lt "${UPDATE_CACHE_TTL}" ] || return 1
    local st
    for st in "${script_state}" "${singbox_state}" "${nginx_state}" \
              "${acme_state}" "${cloudflared_state}"; do
        case "${st}" in
            latest|update|ahead|failed|not-needed|missing|missing-stream) ;;
            *) return 1 ;;
        esac
    done
    [ "${script_cur}" = "${SCRIPT_VERSION}" ] || return 1
    if needs_nginx; then
        [ "${nginx_state}" != "not-needed" ] || return 1
    else
        [ "${nginx_state}" = "not-needed" ] || return 1
    fi
    if needs_cf_cert; then
        [ "${acme_state}" != "not-needed" ] || return 1
    else
        [ "${acme_state}" = "not-needed" ] || return 1
    fi
    if feature_enabled tunnel; then
        [ "${cloudflared_state}" != "not-needed" ] || return 1
    else
        [ "${cloudflared_state}" = "not-needed" ] || return 1
    fi
    UPD_SCRIPT_CUR="${script_cur}" UPD_SCRIPT_LATEST="${script_latest}"
    UPD_SCRIPT_STATE="${script_state}"
    UPD_SINGBOX_CUR="${singbox_cur}" UPD_SINGBOX_LATEST="${singbox_latest}"
    UPD_SINGBOX_STATE="${singbox_state}"
    UPD_NGINX_CUR="${nginx_cur}" UPD_NGINX_LATEST="${nginx_latest}"
    UPD_NGINX_STATE="${nginx_state}"
    UPD_ACME_CUR="${acme_cur}" UPD_ACME_LATEST="${acme_latest}"
    UPD_ACME_STATE="${acme_state}"
    UPD_CLOUDFLARED_CUR="${cloudflared_cur}"
    UPD_CLOUDFLARED_LATEST="${cloudflared_latest}"
    UPD_CLOUDFLARED_STATE="${cloudflared_state}"
    rebuild_upd_selectable
    return 0
}

check_updates() {
    # 统一实查各组件，填充 UPD_* 全局变量并刷新 6 小时缓存；
    # 单项失败不中断其他项
    UPD_SCRIPT_CUR="${SCRIPT_VERSION}"
    log "检查脚本最新版..."
    UPD_SCRIPT_LATEST="$(check_script_latest || true)"
    UPD_SCRIPT_STATE="$(update_state_for "${UPD_SCRIPT_CUR}" "${UPD_SCRIPT_LATEST}")"

    UPD_SINGBOX_CUR="$(singbox_current_version)"
    log "检查 sing-box 最新版..."
    UPD_SINGBOX_LATEST="$(github_latest_tag singbox || true)"
    UPD_SINGBOX_STATE="$(update_state_for "${UPD_SINGBOX_CUR}" "${UPD_SINGBOX_LATEST}")"

    UPD_NGINX_CUR="$(nginx_current_version)"
    if ! needs_nginx; then
        # 纯中转等不用 nginx 的形态：即使系统装有 nginx 也不
        # 更新它（不是本脚本的组件，不擅自升级系统包）。
        UPD_NGINX_LATEST=""
        UPD_NGINX_STATE="not-needed"
    elif [ -z "${UPD_NGINX_CUR}" ]; then
        UPD_NGINX_LATEST="$(check_nginx_latest || true)"
        UPD_NGINX_STATE="missing"
    elif ! nginx_stream_module_line >/dev/null 2>&1; then
        UPD_NGINX_LATEST="$(check_nginx_latest || true)"
        UPD_NGINX_STATE="missing-stream"
    else
        UPD_NGINX_LATEST="$(check_nginx_latest || true)"
        UPD_NGINX_STATE="$(update_state_for "${UPD_NGINX_CUR}" "${UPD_NGINX_LATEST}")"
    fi

    UPD_ACME_CUR="$(acme_current_version)"
    if ! needs_cf_cert; then
        # 无证书功能的形态不用 acme，不擅自更新/补装。
        UPD_ACME_LATEST=""
        UPD_ACME_STATE="not-needed"
    elif [ -z "${UPD_ACME_CUR}" ]; then
        log "检查 acme.sh 最新版..."
        UPD_ACME_LATEST="$(github_latest_tag acme || true)"
        UPD_ACME_STATE="missing"
    else
        log "检查 acme.sh 最新版..."
        UPD_ACME_LATEST="$(github_latest_tag acme || true)"
        UPD_ACME_STATE="$(update_state_for "${UPD_ACME_CUR}" "${UPD_ACME_LATEST}")"
    fi

    UPD_CLOUDFLARED_CUR="$(cloudflared_current_version)"
    if ! feature_enabled tunnel; then
        # 不选 Tunnel 不装 cloudflared，合并更新也不查不更。
        UPD_CLOUDFLARED_LATEST=""
        UPD_CLOUDFLARED_STATE="not-needed"
    elif [ -z "${UPD_CLOUDFLARED_CUR}" ]; then
        log "检查 cloudflared 最新版..."
        UPD_CLOUDFLARED_LATEST="$(github_latest_tag cloudflared || true)"
        UPD_CLOUDFLARED_STATE="missing"
    else
        log "检查 cloudflared 最新版..."
        UPD_CLOUDFLARED_LATEST="$(github_latest_tag cloudflared || true)"
        UPD_CLOUDFLARED_STATE="$(update_state_for "${UPD_CLOUDFLARED_CUR}" "${UPD_CLOUDFLARED_LATEST}")"
    fi

    rebuild_upd_selectable
    update_cache_save
    return 0
}

update_state_cn() {
    case "$1" in
        latest) printf '已最新' ;;
        update) printf '可更新' ;;
        ahead) printf '当前比最新版新（不降级）' ;;
        not-needed) printf '不需要（跳过）' ;;
        missing) printf '未安装（可补装）' ;;
        missing-stream) printf '缺 stream 模块（可补装）' ;;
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
    printf '更新检查（当前版本 -> 最新版本）:\n\n'
    printf '  [%s] %-10s %s -> %s  %s\n\n' "$(update_item_num script)" "脚本" \
        "${UPD_SCRIPT_CUR:-未知}" "${UPD_SCRIPT_LATEST:-未知}" \
        "$(update_state_cn "${UPD_SCRIPT_STATE}")"
    printf '  [%s] %-10s %s -> %s  %s\n\n' "$(update_item_num singbox)" "sing-box" \
        "${UPD_SINGBOX_CUR:-未知}" "${UPD_SINGBOX_LATEST:-未知}" \
        "$(update_state_cn "${UPD_SINGBOX_STATE}")"
    if [ "${UPD_NGINX_STATE}" = "not-needed" ]; then
        printf '  [%s] %-10s %s  %s\n\n' "-" "nginx" \
            "${UPD_NGINX_CUR:-未安装}" \
            "$(update_state_cn "${UPD_NGINX_STATE}")"
    elif [ "${UPD_NGINX_STATE}" = "missing" ]; then
        printf '  [%s] %-10s %s  %s\n\n' "$(update_item_num nginx)" "nginx" \
            "未安装" "$(update_state_cn "${UPD_NGINX_STATE}")"
    else
        printf '  [%s] %-10s %s -> %s  %s\n\n' "$(update_item_num nginx)" "nginx" \
            "${UPD_NGINX_CUR:-未知}" "${UPD_NGINX_LATEST:-未知}" \
            "$(update_state_cn "${UPD_NGINX_STATE}")"
    fi
    if [ "${UPD_ACME_STATE}" = "not-needed" ]; then
        printf '  [%s] %-10s %s  %s\n\n' "-" "acme.sh" \
            "${UPD_ACME_CUR:-未安装}" \
            "$(update_state_cn "${UPD_ACME_STATE}")"
    elif [ "${UPD_ACME_STATE}" = "missing" ]; then
        printf '  [%s] %-10s %s  %s\n\n' "$(update_item_num acme)" "acme.sh" \
            "未安装" "$(update_state_cn "${UPD_ACME_STATE}")"
    else
        printf '  [%s] %-10s %s -> %s  %s\n\n' "$(update_item_num acme)" "acme.sh" \
            "${UPD_ACME_CUR:-未知}" "${UPD_ACME_LATEST:-未知}" \
            "$(update_state_cn "${UPD_ACME_STATE}")"
    fi
    # cloudflared 只在启用 Tunnel 时出现（不选不动、不占一行）
    if [ "${UPD_CLOUDFLARED_STATE}" = "missing" ]; then
        printf '  [%s] %-10s %s  %s\n\n' "$(update_item_num cloudflared)" "cloudflared" \
            "未安装" "$(update_state_cn "${UPD_CLOUDFLARED_STATE}")"
    elif [ "${UPD_CLOUDFLARED_STATE}" != "not-needed" ] \
        && [ -n "${UPD_CLOUDFLARED_STATE}" ]; then
        printf '  [%s] %-10s %s -> %s  %s\n\n' "$(update_item_num cloudflared)" "cloudflared" \
            "${UPD_CLOUDFLARED_CUR:-未知}" "${UPD_CLOUDFLARED_LATEST:-未知}" \
            "$(update_state_cn "${UPD_CLOUDFLARED_STATE}")"
    fi
}

parse_update_selection() {
    # $1 用户输入 $2 可选项总数 -> 输出空格分隔的编号；空输出=取消；非法返回 1
    local input count="$2" tok out="" seen=" "
    input="$(normalize_selection_separators "$1")"
    input="$(printf '%s' "${input}" | tr 'A-Z' 'a-z' | tr ',' ' ')"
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
        tok="$(normalize_number "${tok}")"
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
        acme) printf 'acme.sh' ;;
        cloudflared) printf 'cloudflared' ;;
    esac
}

execute_update_items() {
    # $@ 项名（script/singbox/nginx/acme/cloudflared）。调用前已确认；执行顺序
    # sing-box -> nginx -> acme.sh -> cloudflared -> 脚本（脚本最后换，避免中途
    # 换脚本）。单项失败不中断其余项,
    # 全部跑完汇总；有失败返回 1。
    local items=" $* " item failed="" saved_yes="${ASSUME_YES}"
    # 内部强制 ASSUME_YES=1 免逐项确认；但交互更新跨 repair
    # 界线时仍要询问，标记给 offer_repair_after_update。
    if [ -t 0 ] && [ "${saved_yes}" -eq 0 ]; then
        SINGBOX_LITE_UPDATE_ASK_REPAIR=1
    else
        SINGBOX_LITE_UPDATE_ASK_REPAIR=0
    fi
    export SINGBOX_LITE_UPDATE_ASK_REPAIR
    ASSUME_YES=1
    for item in singbox nginx acme cloudflared script; do
        case "${items}" in *" ${item} "*) ;; *) continue ;; esac
        log "---- 更新$(update_item_cn "${item}") ----"
        local rc=0
        case "${item}" in
            singbox) ( cmd_update_singbox ) || rc=$? ;;
            nginx) ( cmd_update_nginx ) || rc=$? ;;
            acme) ( cmd_update_acme ) || rc=$? ;;
            cloudflared) ( cmd_update_cloudflared ) || rc=$? ;;
            script) ( cmd_update_script ) || rc=$? ;;
        esac
        if [ "${rc}" -eq 0 ]; then
            [ "${item}" = "script" ] && SCRIPT_UPDATED=1
        else
            failed="${failed:+${failed} }$(update_item_cn "${item}")"
        fi
        read_env_file soft 2>/dev/null || true
    done
    ASSUME_YES="${saved_yes}"
    update_cache_clear
    if [ -n "${failed}" ]; then
        warn "以下更新失败: ${failed}（其余所选项已处理，见上方日志）。"
        return 1
    fi
    log "所选更新全部完成。"
    if [ "${SCRIPT_UPDATED}" -eq 1 ]; then
        # repair 询问/说明已在 cmd_update_script 内处理，这里不重复。
        log "脚本已更新，请退出后重新运行 singbox 使用新版菜单。"
    fi
    return 0
}

cmd_check_update() {
    require_installed
    # 手动检查绕过 6 小时缓存强制实查，并刷新缓存；失败项
    # 明细只在这里显示（自动检查失败静默，不刷假警告）。
    log "只读检查（绕过自动检查的 6 小时缓存强制实查；不 apt-get update、不安装任何东西；nginx 候选版本以本机已有 apt 索引为准，索引过期时可能不是最新）。"
    check_updates
    print_update_table
    local failed_names
    failed_names="$(upd_failed_names)"
    if [ -n "${failed_names}" ]; then
        warn "检查失败项: ${failed_names}（网络不通或 GitHub API 限额等原因，其余项结果见上表，可稍后重试）。"
    fi
    if [ "${#UPD_SELECTABLE[@]}" -gt 0 ]; then
        log "有可更新项。运行 singbox 会自动检查并提示多选更新，或: $0 update --all --yes（全部）/ update（sing-box）/ update-nginx / update-acme / update-cloudflared / update-script"
    else
        log "没有可更新项。"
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
    confirm "确认更新全部可更新项（${names}）？" || return 1
    execute_update_items "${UPD_SELECTABLE[@]}" \
        || die "部分更新失败，见上方日志。"
}

cmd_update_singbox() {
    require_installed
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)（仅 amd64/arm64）。"
    # 先查后下：与 check-update 共用 github_latest_tag singbox，已最新不下载
    # 30MB 包。统一更新流程刚查过时复用 UPD_SINGBOX_LATEST，不重复请求。
    local current latest
    current="$(singbox_current_version)"
    latest="${UPD_SINGBOX_LATEST:-}"
    if [ -z "${latest}" ]; then
        log "检查 sing-box 最新版..."
        latest="$(github_latest_tag singbox || true)"
    fi
    if [ -n "${latest}" ] && [ -n "${current}" ] \
        && ! version_newer "${latest}" "${current}"; then
        if version_newer "${current}" "${latest}"; then
            log "sing-box 当前 ${current} 比源上最新版 ${latest} 还新，拒绝降级，未下载。"
        else
            log "sing-box 已是最新版 ${current}，无需更新（未下载）。"
        fi
        return 0
    fi
    [ -n "${latest}" ] \
        || warn "查不到 sing-box 最新版（GitHub API 无响应），改为直接下载校验。"
    make_tmp
    install_traps
    download_singbox "${arch}" "${TMP_DIR}/sing-box"
    if [ -n "${current}" ] && version_newer "${current}" "${DOWNLOADED_VERSION}"; then
        die "下载到的 sing-box ${DOWNLOADED_VERSION} 比当前 ${current} 旧，拒绝降级，已保留旧二进制（确需降级请手动操作）。"
    fi
    if [ "${DOWNLOADED_VERSION}" = "${current}" ]; then
        log "sing-box 已是最新版 ${current}，无需更新。"
        return 0
    fi
    log "sing-box ${current:-${CFG_VERSION}} -> ${DOWNLOADED_VERSION}（官方源下载已校验，换二进制并按新版重写配置）"
    confirm "确认更新 sing-box？" || return 1
    # 跨版本升级须按新版重写 config.json：1.11.x 的旧配置没有
    # dns/default_domain_resolver，只换二进制不会自动补齐。
    # 先以新二进制版本口径生成新配置并用新二进制 check，
    # 全过才换二进制+配置；任一步失败恢复旧二进制+旧配置。
    local cfg_dir new_cfg="" old_cfg_bak=""
    cfg_dir="$(dirname "${CONFIG_PATH}")"
    if [ -f "${CONFIG_PATH}" ]; then
        new_cfg="$(mktemp "${cfg_dir}/.config.XXXXXX")" \
            || die "创建新配置临时文件失败，已保留旧二进制，未做改动。"
        # 临时文件含凭据：登记到更新事务全局，中断 trap 清理
        UPDATE_SINGBOX_NEW_CFG="${new_cfg}"
        old_cfg_bak="$(mktemp "${cfg_dir}/.config-bak.XXXXXX")" \
            || { rm -f "${new_cfg}"; UPDATE_SINGBOX_NEW_CFG="";
                 die "创建旧配置备份失败，已保留旧二进制，未做改动。"; }
        UPDATE_SINGBOX_OLD_CFG_BAK="${old_cfg_bak}"
        cp "${CONFIG_PATH}" "${old_cfg_bak}" \
            || { rm -f "${new_cfg}" "${old_cfg_bak}";
                 UPDATE_SINGBOX_NEW_CFG=""; UPDATE_SINGBOX_OLD_CFG_BAK="";
                 die "备份旧配置失败，已保留旧二进制，未做改动。"; }
        local saved_bin_path="${BIN_PATH}" saved_cfg_version="${CFG_VERSION}"
        BIN_PATH="${TMP_DIR}/sing-box"
        CFG_VERSION="${DOWNLOADED_VERSION}"
        local gen_rc=0
        ( write_singbox_config "${new_cfg}" ) || gen_rc=$?
        BIN_PATH="${saved_bin_path}"
        CFG_VERSION="${saved_cfg_version}"
        if [ "${gen_rc}" -ne 0 ]; then
            rm -f "${new_cfg}" "${old_cfg_bak}"
            UPDATE_SINGBOX_NEW_CFG=""; UPDATE_SINGBOX_OLD_CFG_BAK=""
            die "按新版 sing-box 重写配置失败，已保留旧二进制与旧配置，未做改动。"
        fi
        chmod 600 "${new_cfg}" 2>/dev/null || {
            rm -f "${new_cfg}" "${old_cfg_bak}"
            UPDATE_SINGBOX_NEW_CFG=""; UPDATE_SINGBOX_OLD_CFG_BAK=""
            die "新配置权限设置失败，已保留旧二进制与旧配置，未做改动。"
        }
        if ! "${TMP_DIR}/sing-box" check -c "${new_cfg}"; then
            rm -f "${new_cfg}" "${old_cfg_bak}"
            UPDATE_SINGBOX_NEW_CFG=""; UPDATE_SINGBOX_OLD_CFG_BAK=""
            die "新版 sing-box 校验新配置失败，已保留旧二进制与旧配置，未做改动。"
        fi
    else
        "${TMP_DIR}/sing-box" check -c "${CONFIG_PATH}" \
            || die "新版 sing-box 校验现有配置失败，已保留旧二进制，未做改动。"
    fi
    cp -a "${BIN_PATH}" "${TMP_DIR}/sing-box.old" \
        || die "备份旧 sing-box 二进制失败，已保留旧二进制，未做改动。"
    # 旧二进制备份完成才武装中断回滚：此后任何中断/失败由
    # trap 恢复旧二进制+旧配置并重启、清理 .config.* 临时文件
    UPDATE_SINGBOX_OLD_BIN="${TMP_DIR}/sing-box.old"
    UPDATE_SINGBOX_SWAP_ARMED=1
    # 换二进制/配置裸写失败不能吞：|| 上下文 set -e 抑制时
    # install 干净失败会留旧二进制、重启成功后删备份解除
    # 回滚并写新版本号假报完成。逐项检查，失败走回滚。
    local swap_fail=0
    install_file_atomic "${TMP_DIR}/sing-box" "${BIN_PATH}" 0755 \
        || { warn "安装新 sing-box 二进制失败。"; swap_fail=1; }
    if [ "${swap_fail}" -eq 0 ] && [ -n "${new_cfg}" ]; then
        chown "${SERVICE_USER}:${SERVICE_USER}" "${new_cfg}" \
            || { warn "新配置属主设置失败。"; swap_fail=1; }
        if [ "${swap_fail}" -eq 0 ]; then
            mv "${new_cfg}" "${CONFIG_PATH}" \
                || { warn "发布新配置失败。"; swap_fail=1; }
        fi
        if [ "${swap_fail}" -eq 0 ]; then
            chmod 600 "${CONFIG_PATH}" \
                || { warn "新配置权限设置失败。"; swap_fail=1; }
            chown "${SERVICE_USER}:${SERVICE_USER}" "${CONFIG_PATH}" \
                || { warn "新配置属主设置失败。"; swap_fail=1; }
        fi
    fi
    if [ "${swap_fail}" -eq 0 ] && restart_service ${UNIT_SINGBOX}; then
        [ -n "${old_cfg_bak}" ] && rm -f "${old_cfg_bak}"
        # 更新已成功运行：解除中断回滚（状态写入失败也不回滚）
        UPDATE_SINGBOX_SWAP_ARMED=0
        UPDATE_SINGBOX_NEW_CFG=""
        UPDATE_SINGBOX_OLD_CFG_BAK=""
        UPDATE_SINGBOX_OLD_BIN=""
        CFG_VERSION="${DOWNLOADED_VERSION}"
        write_env_file || die "sing-box 已更新到 ${CFG_VERSION} 并运行，但状态文件写入被拒绝（见上），请用新版脚本确认状态。"
        log "更新完成: sing-box ${CFG_VERSION}，配置已按新版重写，服务运行正常。"
    else
        if [ "${swap_fail}" -ne 0 ]; then
            warn "安装新版 sing-box 失败（见上），正在恢复旧二进制与旧配置..."
        else
            warn "新版启动失败（服务状态: $(service_state ${UNIT_SINGBOX})），正在恢复旧二进制与旧配置..."
        fi
        # 显式回滚与 trap 共用 rollback_update_singbox 一份
        # 逻辑：失败不解除武装，die 退出时 trap 再试一次；
        # 成功已解除武装，不无条件宣称已恢复。
        if rollback_update_singbox; then
            die "更新失败，已恢复旧版 sing-box ${CFG_VERSION} 与旧配置。用 journalctl -u singbox-lite 查看原因。"
        fi
        die "更新失败且回滚不完整（见上方逐项警告），退出时将再试一次恢复；请手动确认旧二进制、配置与服务状态。"
    fi
}

migrate_state() {
    # 状态迁移：由新脚本子进程执行（cmd_update_script 调新脚本
    # 的内部命令 __migrate-state），新字段默认值/废弃字段处理
    # 都按新脚本逻辑，旧进程不写新状态。旧字段缺失时
    # read_env_file 给默认值；v2.3.0 取消节点域名，旧
    # NODE_DOMAIN 在此废弃并提示。
    read_env_file
    local legacy_node_domain="${CFG_LEGACY_NODE_DOMAIN}"
    migrate_legacy_node_domain
    if [ "${CFG_WARP_ENABLED}" = "1" ]; then
        case "${CFG_WARP_MODE}" in
            zero-trust|manual)
                warn "WARP 该模式已在 v2.6.0 取消，存量状态未迁移、WARP 未生效（direct 全部直连）：运行 singbox warp rebuild 改免费临时账号重新注册（分流域名保留），或 singbox warp disable 关闭。" ;;
        esac
    fi
    write_env_file || die "状态迁移写入失败（见上）。"
    # 架构警告只在旧架构（旧节点域名）迁移时提示；普通更新不吵。
    if [ -n "${legacy_node_domain}" ]; then
        warn "脚本已更新：如需应用新架构（AnyTLS 独立端口 ${CFG_ANYTLS_PORT}、TLS 改伪装域名），请运行 singbox repair 或在修改菜单做一次变更，之后重新导入 AnyTLS/Hy2 节点。"
    fi
}

restore_old_script_after_update() {
    # 恢复旧脚本并确认结果；失败时把旧脚本副本留到持久路径
    # （TMP_DIR 退出即清理），报告手动恢复命令。成功返回 0。
    if install_file_atomic "${TMP_DIR}/install.sh.old" "${OPT_DIR}/install.sh" 0700; then
        return 0
    fi
    local keep="${OPT_DIR}/install.sh.old.bak"
    if cp -a "${TMP_DIR}/install.sh.old" "${keep}" 2>/dev/null; then
        warn "恢复旧脚本失败，旧脚本副本保留在 ${keep}；手动恢复: install -m 0700 ${keep} ${OPT_DIR}/install.sh"
    else
        KEEP_TMP=1
        warn "恢复旧脚本失败且副本保存也失败，旧脚本留在 ${TMP_DIR}/install.sh.old，退出时不清理临时目录。"
    fi
    return 1
}

cmd_update_script() {
    require_installed
    make_tmp
    install_traps
    local new_version
    new_version="$(download_script_update "${TMP_DIR}/install.sh.new")"
    if [ "${new_version}" = "${SCRIPT_VERSION}" ]; then
        log "脚本已是最新版 ${SCRIPT_VERSION}，无需更新。"
        return 0
    fi
    log "脚本 ${SCRIPT_VERSION} -> ${new_version}（来源 ${SINGBOX_LITE_UPDATE_URL:-${DEFAULT_UPDATE_URL}}）"
    confirm "确认更新脚本本身？（保留状态与配置，失败保留旧脚本）" || return 1
    cp -a "${OPT_DIR}/install.sh" "${TMP_DIR}/install.sh.old" \
        || die "备份旧脚本失败，未更新，保留旧版 ${SCRIPT_VERSION}。"
    if ! install_file_atomic "${TMP_DIR}/install.sh.new" "${OPT_DIR}/install.sh" 0700; then
        # install 可能已部分覆盖目标文件：立即恢复旧脚本并确认，
        # 恢复也失败时旧副本留持久路径（TMP_DIR 退出即清理）。
        warn "安装新脚本失败，正在恢复旧脚本..."
        restore_old_script_after_update \
            || die "安装新脚本失败且旧脚本恢复失败（见上），请按上方路径手动恢复。"
        die "安装新脚本失败，已恢复旧版 ${SCRIPT_VERSION}。"
    fi
    ln -sfn "${OPT_DIR}/install.sh" "${SHORTCUT_PATH}" \
        || warn "快捷命令 ${SHORTCUT_PATH} 更新失败，请手动确认。"
    if bash "${OPT_DIR}/install.sh" --help >/dev/null 2>&1; then
        # 迁移由新脚本子进程执行（不取运行锁：父进程正持有，
        # 子进程只读写状态文件）；失败恢复旧脚本。
        if SINGBOX_LITE_MIGRATE=1 bash "${OPT_DIR}/install.sh" __migrate-state; then
            log "脚本已更新到 ${new_version}。重新运行 singbox 使用新版菜单。"
            # 界线从下载到的新脚本读；跨界线询问/自动 repair。
            offer_repair_after_update "${SCRIPT_VERSION}" "${new_version}" \
                "$(script_repair_since_of "${TMP_DIR}/install.sh.new")"
        else
            warn "新脚本状态迁移失败，正在恢复旧脚本..."
            restore_old_script_after_update \
                || die "脚本更新失败（状态迁移未完成）且旧脚本恢复失败（见上），请按上方路径手动恢复。"
            die "脚本更新失败（状态迁移未完成），已恢复旧版 ${SCRIPT_VERSION}。"
        fi
    else
        warn "新脚本自检失败，正在恢复旧脚本..."
        restore_old_script_after_update \
            || die "脚本更新失败且旧脚本恢复失败（见上），请按上方路径手动恢复。"
        die "脚本更新失败，已恢复旧版 ${SCRIPT_VERSION}。"
    fi
}

cmd_update_nginx() {
    # $1=skip-apt-update 时跳过 apt-get update（仅供已手动
    # 刷新过索引的调用方；统一检查只读、不再刷新索引）。
    # 纯中转等不用 nginx 的形态不更新系统 nginx；需要 nginx
    # 但未装/缺 stream 模块时补装；候选版本比当前旧拒绝降级。
    require_installed
    if ! needs_nginx; then
        die "当前功能 (${CFG_FEATURES}) 不需要 nginx（免域名/Tunnel 等形态），不更新系统 nginx。启用 cdn/camo 后再更新。"
    fi
    local current candidate new_version stream_missing=0
    current="$(nginx_current_version)"
    nginx_stream_module_line >/dev/null 2>&1 || stream_missing=1
    if [ "${1:-}" != "skip-apt-update" ]; then
        run_apt_logged "正在 apt-get update 检查 nginx 最新版" \
            apt-get update -qq \
            || die "apt-get update 失败，nginx 未更新。检查网络/软件源或等 apt 锁释放后重试。"
    fi
    candidate="$(apt-cache policy nginx 2>/dev/null | parse_nginx_candidate)"
    [ -n "${candidate}" ] && [ "${candidate}" != "(none)" ] \
        || die "查不到 nginx 候选版本（apt-cache policy 无 Candidate），未更新。"
    if [ -n "${current}" ] && version_newer "${current}" "${candidate}"; then
        log "nginx 当前 ${current} 比候选版本 ${candidate} 还新，拒绝降级，未更新。"
        return 0
    fi
    if [ -n "${current}" ] && [ "${stream_missing}" -eq 0 ] \
        && ! version_newer "${candidate}" "${current}"; then
        log "nginx 已是最新版 ${current}，无需更新。"
        return 0
    fi
    if [ -z "${current}" ]; then
        log "nginx 未安装，补装 nginx ${candidate} 与 stream 模块（当前功能需要）"
    elif [ "${stream_missing}" -eq 1 ]; then
        log "nginx ${current} 缺 stream 模块，补装 libnginx-mod-stream 并升级到 ${candidate}"
    else
        log "nginx ${current} -> ${candidate}（apt 只升级 nginx 与 stream 模块，不动其他系统包）"
    fi
    confirm "确认更新 nginx？" || return 1
    if [ -z "${current}" ] || [ "${stream_missing}" -eq 1 ]; then
        run_apt_logged "正在安装/升级 nginx" \
            apt-get install -y nginx libnginx-mod-stream \
            || die "nginx 安装/升级失败（apt 报错见上）。服务状态: $(service_state ${UNIT_NGINX})；可稍后重试或手动 apt-get install nginx libnginx-mod-stream。"
    else
        run_apt_logged "正在升级 nginx" \
            apt-get install -y --only-upgrade nginx libnginx-mod-stream \
            || die "nginx 升级失败（apt 报错见上）。服务状态: $(service_state ${UNIT_NGINX})；可稍后重试或手动 apt-get install --only-upgrade nginx。"
    fi
    new_version="$(nginx_current_version)"
    if [ -n "${current}" ] && [ -n "${new_version}" ] \
        && version_newer "${current}" "${new_version}"; then
        die "nginx 升级后版本 ${new_version} 比升级前 ${current} 旧（apt 源异常），已停止后续操作，请手动确认。"
    fi
    nginx_stream_module_line >/dev/null 2>&1 \
        || die "nginx 已处理到 ${new_version:-未知}，但 stream 模块仍不可用（libnginx-mod-stream 未正确安装），已停止。"
    if [ -f "${NGINX_CONF}" ]; then
        if ! /usr/sbin/nginx -t -c "${NGINX_CONF}" -q; then
            die "nginx 已升级到 ${new_version:-未知}，但用本脚本配置校验失败（nginx -t）。服务状态: $(service_state ${UNIT_NGINX})；请查看上方报错，必要时手动处理（脚本不做 apt 降级）。"
        fi
        if ! restart_service ${UNIT_NGINX}; then
            die "nginx 已升级到 ${new_version:-未知} 且配置校验通过，但服务重启失败。服务状态: $(service_state ${UNIT_NGINX})；用 journalctl -u singbox-lite-nginx 查看原因。"
        fi
    fi
    log "更新完成: nginx ${new_version:-${candidate}}，服务运行正常。"
}

cmd_update_acme() {
    require_installed
    if ! needs_cf_cert; then
        die "当前功能 (${CFG_FEATURES}) 不需要证书/acme.sh，不更新。启用 anytls/hy2/cdn/camo 后再更新。"
    fi
    local current latest
    current="$(acme_current_version)"
    latest="${UPD_ACME_LATEST:-}"
    if [ -z "${latest}" ]; then
        log "检查 acme.sh 最新版..."
        latest="$(github_latest_tag acme || true)"
    fi
    [ -n "${latest}" ] \
        || die "查不到 acme.sh 最新版（GitHub API 无响应），未更新，保留现有 acme.sh ${current:-未安装}。"
    if [ -n "${current}" ] && ! version_newer "${latest}" "${current}"; then
        if version_newer "${current}" "${latest}"; then
            log "acme.sh 当前 ${current} 比官方最新版 ${latest} 还新，拒绝降级，未下载。"
        else
            log "acme.sh 已是最新版 ${current}，无需更新（未下载）。"
        fi
        return 0
    fi
    if [ -z "${current}" ]; then
        log "acme.sh 未安装，补装官方最新版 ${latest}（当前功能需要证书续期）"
    else
        log "acme.sh ${current} -> ${latest}（官方 GitHub tag 下载，sha256 校验/记录，保留账户与证书注册）"
    fi
    confirm "确认更新 acme.sh？" || return 1
    make_tmp
    install_traps
    download_acme "${TMP_DIR}/acme-src" "${latest}"
    local src="${TMP_DIR}/acme-src/acme.sh-${latest}/acme.sh"
    ensure_managed_dir "${ACME_HOME}"
    # 升级前整目录备份（含账户/证书注册）：安装或版本核对失败
    # 恢复旧 acme，避免续期静默失效。备份在临时目录，退出清理。
    local backup=""
    if [ -e "${ACME_HOME}/acme.sh" ]; then
        backup="${TMP_DIR}/acme-home.bak"
        cp -a "${ACME_HOME}" "${backup}" \
            || die "备份现有 acme.sh 失败，未更新，保留旧版 ${current}。"
    fi
    local install_rc=0
    if [ -n "${CFG_ACME_EMAIL}" ]; then
        (cd "$(dirname "${src}")" && with_progress_tty "安装 acme.sh" run_quiet 0 ./acme.sh --install \
            --home "${ACME_HOME}" --nocron --noprofile \
            -m "${CFG_ACME_EMAIL}") || install_rc=$?
    else
        (cd "$(dirname "${src}")" && with_progress_tty "安装 acme.sh" run_quiet 0 ./acme.sh --install \
            --home "${ACME_HOME}" --nocron --noprofile) || install_rc=$?
    fi
    local new_version=""
    [ "${install_rc}" -eq 0 ] && new_version="$(acme_current_version)"
    if [ "${install_rc}" -ne 0 ] || [ "${new_version}" != "${latest}" ]; then
        if [ -n "${backup}" ]; then
            warn "acme.sh 更新失败，正在恢复旧版 ${current}..."
            # rm/cp 逐项检查：恢复失败把备份留到持久路径
            # （TMP_DIR 退出即清理），不假报证书注册未动。
            local acme_rb_fail=0
            rm -rf "${ACME_HOME}" || acme_rb_fail=1
            if [ "${acme_rb_fail}" -eq 0 ]; then
                cp -a "${backup}" "${ACME_HOME}" || acme_rb_fail=1
            fi
            if [ "${acme_rb_fail}" -ne 0 ]; then
                local keep="${ACME_HOME}.bak"
                [ -e "${keep}" ] && keep="${ACME_HOME}.bak.$(date +%Y%m%d%H%M%S)"
                if cp -a "${backup}" "${keep}" 2>/dev/null; then
                    die "acme.sh 更新失败且旧版恢复失败，账户与证书注册备份保留在 ${keep}；手动恢复: rm -rf ${ACME_HOME} && mv ${keep} ${ACME_HOME}"
                fi
                KEEP_TMP=1
                die "acme.sh 更新失败且旧版恢复失败，备份留在 ${backup}，退出时不清理临时目录，请手动保存。"
            fi
            chmod 700 "${ACME_HOME}" 2>/dev/null || true
        fi
        die "acme.sh 更新失败，已保留/恢复旧版 ${current:-未安装}，证书注册未动。"
    fi
    chmod 700 "${ACME_HOME}"
    run_quiet 0 "${ACME_HOME}/acme.sh" --set-default-ca \
        --server letsencrypt --home "${ACME_HOME}" \
        || warn "acme.sh 已更新到 ${latest}，但设置默认 CA 失败，续期时请留意。"
    log "更新完成: acme.sh ${latest}（sha256 ${DOWNLOADED_ACME_SHA256:-未知}），账户与证书注册保留。"
}

cmd_update_cloudflared() {
    require_installed
    if ! feature_enabled tunnel; then
        die "当前功能 (${CFG_FEATURES}) 未启用 Tunnel，不更新 cloudflared（不选不装）。启用 tunnel 后再更新。"
    fi
    local arch current latest
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)（仅 amd64/arm64）。"
    current="$(cloudflared_current_version)"
    latest="${UPD_CLOUDFLARED_LATEST:-}"
    if [ -z "${latest}" ]; then
        log "检查 cloudflared 最新版..."
        latest="$(github_latest_tag cloudflared || true)"
    fi
    if [ -n "${latest}" ] && [ -n "${current}" ] \
        && ! version_newer "${latest}" "${current}"; then
        if version_newer "${current}" "${latest}"; then
            log "cloudflared 当前 ${current} 比源上最新版 ${latest} 还新，拒绝降级，未下载。"
        else
            log "cloudflared 已是最新版 ${current}，无需更新（未下载）。"
        fi
        return 0
    fi
    [ -n "${latest}" ] \
        || warn "查不到 cloudflared 最新版（GitHub API 无响应），改为直接下载校验。"
    if [ -z "${current}" ]; then
        log "cloudflared 未安装，补装官方最新版 ${latest:-（下载时确定）}（Tunnel 需要）"
    else
        log "cloudflared ${current} -> ${latest:-最新版}（官方 GitHub release，sha256 校验）"
    fi
    confirm "确认更新 cloudflared？" || return 1
    make_tmp
    install_traps
    download_cloudflared "${arch}" "${TMP_DIR}/cloudflared"
    if [ -n "${current}" ] && version_newer "${current}" "${DOWNLOADED_CLOUDFLARED_VERSION}"; then
        die "下载到的 cloudflared ${DOWNLOADED_CLOUDFLARED_VERSION} 比当前 ${current} 旧，拒绝降级，已保留旧二进制。"
    fi
    if [ "${DOWNLOADED_CLOUDFLARED_VERSION}" = "${current}" ]; then
        log "cloudflared 已是最新版 ${current}，无需更新。"
        return 0
    fi
    # 事务快照（换二进制前）：旧二进制 + 全部 units/
    # logrotate（write_units 整套重写）+ 服务 enable/active
    # 状态，absent/present 对称。启动失败或中断（trap）时
    # rollback_update_cloudflared 同步恢复，不留新旧混搭。
    local backup="${TMP_DIR}/cloudflared-update-backup" u snap_fail=0
    rm -rf "${backup}" || snap_fail=1
    mkdir -p "${backup}/units" || snap_fail=1
    snapshot_path "${backup}" cloudflared-bin "${CLOUDFLARED_BIN}" || snap_fail=1
    for u in ${KNOWN_UNITS}; do
        snapshot_path "${backup}/units" "${u}" "${UNIT_DIR}/${u}" || snap_fail=1
    done
    snapshot_path "${backup}" logrotate "${LOGROTATE_PATH}" || snap_fail=1
    if [ "${snap_fail}" -ne 0 ]; then
        die "cloudflared 更新快照失败（磁盘空间/权限？），已停止，未替换旧二进制。"
    fi
    UPDATE_CLOUDFLARED_BACKUP="${backup}"
    UPDATE_CLOUDFLARED_WAS_ENABLED="$(unit_state is-enabled ${UNIT_CLOUDFLARED} not-found)"
    UPDATE_CLOUDFLARED_WAS_ACTIVE="$(unit_state is-active ${UNIT_CLOUDFLARED} inactive)"
    UPDATE_CLOUDFLARED_SWAP_ARMED=1
    # 换二进制/write_units 裸写失败不能吞：失败走事务回滚，
    # 不留旧二进制+新 unit 混搭假报更新完成。
    if ! mkdir -p "$(dirname "${CLOUDFLARED_BIN}")" \
        || ! install_file_atomic "${TMP_DIR}/cloudflared" "${CLOUDFLARED_BIN}" 0755 \
        || ! write_units; then
        if rollback_update_cloudflared; then
            die "cloudflared 更新失败：安装新二进制或写入 unit 失败，已恢复旧版 ${current:-未安装}（旧 unit 与服务状态同步恢复）。"
        else
            die "cloudflared 更新失败：安装新二进制或写入 unit 失败，且回滚不完整（见上方警告），请手动确认旧二进制、unit 与服务状态。"
        fi
    fi
    # daemon-reload 失败不能吞：新 unit 已落盘但 systemd
    # 内存里还是旧 unit，restart 成功也会留磁盘/内存不一致，
    # 必须回滚报错。enable 失败同理（原 enabled 状态恢复
    # 不了即更新不完整），走同一回滚路径。
    if ! systemctl daemon-reload >/dev/null 2>&1; then
        if rollback_update_cloudflared; then
            die "cloudflared 更新失败：systemd daemon-reload 失败，已恢复旧版 ${current:-未安装}（旧 unit 与服务状态同步恢复）。"
        else
            die "cloudflared 更新失败：systemd daemon-reload 失败，且回滚不完整（见上方警告），请手动确认旧二进制、unit 与服务状态。"
        fi
    fi
    if ! systemctl enable ${UNIT_CLOUDFLARED} >/dev/null 2>&1; then
        if rollback_update_cloudflared; then
            die "cloudflared 更新失败：systemctl enable ${UNIT_CLOUDFLARED} 失败，已恢复旧版 ${current:-未安装}（旧 unit 与服务状态同步恢复）。"
        else
            die "cloudflared 更新失败：systemctl enable ${UNIT_CLOUDFLARED} 失败，且回滚不完整（见上方警告），请手动确认旧二进制、unit 与服务状态。"
        fi
    fi
    if restart_service ${UNIT_CLOUDFLARED}; then
        UPDATE_CLOUDFLARED_SWAP_ARMED=0
        UPDATE_CLOUDFLARED_BACKUP=""
        UPDATE_CLOUDFLARED_WAS_ENABLED=""
        UPDATE_CLOUDFLARED_WAS_ACTIVE=""
        log "更新完成: cloudflared ${DOWNLOADED_CLOUDFLARED_VERSION}，Tunnel 服务运行正常。"
    else
        if rollback_update_cloudflared; then
            die "cloudflared 更新失败，已恢复旧版 ${current:-未安装}（旧 unit 与服务状态同步恢复）。用 journalctl -u singbox-lite-cloudflared 查看原因。"
        else
            die "cloudflared 更新失败，且回滚不完整（见上方警告），请手动确认旧二进制、unit 与服务状态。用 journalctl -u singbox-lite-cloudflared 查看原因。"
        fi
    fi
}

cf_cleanup_scope_needed() {
    # 卸载 CF 清理范围按保留标记判断，不看当前启用功能：
    # 禁用全部证书功能后域名/DNS/规则/SSL 标记仍在，--delete-dns
    # 仍应能清。
    [ -n "${CFG_CAMO_DOMAIN}" ] || [ -n "${CFG_CDN_DOMAIN}" ] \
        || [ -n "${CFG_TUNNEL_DOMAIN}" ] || [ -n "${CFG_TUNNEL_ID}" ] \
        || [ -n "${CFG_LEGACY_NODE_DOMAIN}" ] \
        || [ "${CFG_SSL_CHANGED}" = "1" ] \
        || [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]
}

CF_CLEANUP_PENDING=""
cf_cleanup_best_effort() {
    # $1 delete_dns $2 remove_rules $3 restore_ssl。
    # Token 失效/网络失败时逐项降级：未删/未恢复项记入
    # CF_CLEANUP_PENDING，由卸载完成提示具体列出；本机卸载
    # 继续，不 die 卡住。全部清干净时 pending 为空，完成
    # 提示不再提手动清理。
    local delete_dns="$1" remove_rules="$2" restore_ssl="$3"
    local failures="" main_zone_id="" camo_zone_id=""
    CF_CLEANUP_PENDING=""
    if [ -z "${CFG_TOKEN}" ]; then
        local domain
        if [ "${delete_dns}" -eq 1 ]; then
            for domain in "${CFG_CAMO_DOMAIN}" "${CFG_CDN_DOMAIN}" \
                    "${CFG_TUNNEL_DOMAIN}" "${CFG_LEGACY_NODE_DOMAIN}"; do
                [ -n "${domain}" ] \
                    && failures="${failures} DNS记录${domain}"
            done
            [ -n "${CFG_TUNNEL_ID}" ] \
                && failures="${failures} Tunnel隧道${CFG_TUNNEL_NAME}"
        fi
        [ "${remove_rules}" -eq 1 ] \
            && failures="${failures} Origin/Cache规则(singbox_lite_cdn_origin_*/singbox_lite_cdn_cache_*)"
        if [ "${restore_ssl}" -eq 1 ]; then
            [ "${CFG_SSL_CHANGED}" = "1" ] \
                && failures="${failures} 主域名SSL恢复(${CFG_SSL_ORIGINAL})"
            [ "${CFG_CAMO_SSL_CHANGED}" = "1" ] \
                && failures="${failures} 伪装域名SSL恢复(${CFG_CAMO_SSL_ORIGINAL})"
        fi
        CF_CLEANUP_PENDING="${failures# }"
        return 0
    fi
    if [ -n "${CFG_ZONE}" ]; then
        main_zone_id="$( (cf_zone_id_for "${CFG_ZONE}") 2>/dev/null )" \
            || main_zone_id=""
        [ -n "${main_zone_id}" ] \
            || failures="${failures} 主域名${CFG_ZONE}的zone查询"
    fi
    # 保留域名清理按原始分主域名关系（camo 已禁用也去旧 zone）
    if separate_camo_zone_retained; then
        camo_zone_id="$( (cf_zone_id_for "${CFG_CAMO_ZONE}") 2>/dev/null )" \
            || camo_zone_id=""
        [ -n "${camo_zone_id}" ] \
            || failures="${failures} 伪装主域名${CFG_CAMO_ZONE}的zone查询"
    else
        camo_zone_id="${main_zone_id}"
    fi
    if [ "${remove_rules}" -eq 1 ]; then
        if [ -n "${main_zone_id}" ]; then
            ( cf_remove_cdn_rules "${main_zone_id}" ) \
                || failures="${failures} Origin/Cache规则删除"
        else
            failures="${failures} Origin/Cache规则删除"
        fi
    fi
    if [ "${restore_ssl}" -eq 1 ]; then
        if [ "${CFG_SSL_CHANGED}" = "1" ]; then
            if [ -n "${main_zone_id}" ]; then
                ( cf_restore_ssl_mode "${main_zone_id}" main ) \
                    || failures="${failures} 主域名SSL恢复(${CFG_SSL_ORIGINAL})"
            else
                failures="${failures} 主域名SSL恢复(${CFG_SSL_ORIGINAL})"
            fi
        fi
        if [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]; then
            if [ -n "${camo_zone_id}" ]; then
                ( cf_restore_ssl_mode "${camo_zone_id}" camo ) \
                    || failures="${failures} 伪装域名SSL恢复(${CFG_CAMO_SSL_ORIGINAL})"
            else
                failures="${failures} 伪装域名SSL恢复(${CFG_CAMO_SSL_ORIGINAL})"
            fi
        fi
    fi
    if [ "${delete_dns}" -eq 1 ]; then
        local domain zone_id
        for domain in "${CFG_LEGACY_NODE_DOMAIN}" "${CFG_CDN_DOMAIN}"; do
            [ -n "${domain}" ] || continue
            if [ -n "${main_zone_id}" ]; then
                ( cf_delete_domain_records "${main_zone_id}" "${domain}" ) \
                    || failures="${failures} DNS记录${domain}"
            else
                failures="${failures} DNS记录${domain}"
            fi
        done
        if [ -n "${CFG_CAMO_DOMAIN}" ]; then
            zone_id="${camo_zone_id}"
            if [ -n "${zone_id}" ]; then
                ( cf_delete_domain_records "${zone_id}" "${CFG_CAMO_DOMAIN}" ) \
                    || failures="${failures} DNS记录${CFG_CAMO_DOMAIN}"
            else
                failures="${failures} DNS记录${CFG_CAMO_DOMAIN}"
            fi
        fi
        if [ -n "${CFG_TUNNEL_DOMAIN}" ]; then
            local tunnel_zone_id=""
            tunnel_zone_id="$( (cf_zone_id_for "${CFG_TUNNEL_ZONE:-${CFG_ZONE}}") 2>/dev/null )" \
                || tunnel_zone_id=""
            if [ -n "${tunnel_zone_id}" ]; then
                ( cf_delete_record_type "${tunnel_zone_id}" CNAME "${CFG_TUNNEL_DOMAIN}" ) \
                    || failures="${failures} DNS记录${CFG_TUNNEL_DOMAIN}"
            else
                failures="${failures} DNS记录${CFG_TUNNEL_DOMAIN}"
            fi
        fi
        if [ -n "${CFG_TUNNEL_ID}" ]; then
            if [ -n "${CFG_CF_ACCOUNT_ID}" ]; then
                cf_tunnel_delete_api "${CFG_CF_ACCOUNT_ID}" "${CFG_TUNNEL_ID}" \
                    || failures="${failures} Tunnel隧道${CFG_TUNNEL_NAME}"
            else
                failures="${failures} Tunnel隧道${CFG_TUNNEL_NAME}"
            fi
        fi
    fi
    CF_CLEANUP_PENDING="${failures# }"
    return 0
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
        # 容错读：状态版本损坏/过高/不可读也不能拦卸载
        # （soft 读，失败不中断，本地清理照常进行）
        read_env_file uninstall || true
        have_env=1
    fi
    # 卸载模式：普通（默认，保留证书备份免重签撞 LE 上限）/ 全量（连证书
    # 与证书备份、acme 数据一起删）。--full 全量；--keep-cert 等价普通。
    local full_uninstall="${UNINSTALL_FULL}"
    if [ "${full_uninstall}" -ne 1 ] && [ "${KEEP_CERT}" -ne 1 ] \
        && [ "${ASSUME_YES}" -ne 1 ] && [ -t 0 ]; then
        while :; do
            local uninstall_choice=""
            menu_choose '卸载方式:' '1' '返回' '请选择（回车=1）: ' \
                "1) 普通卸载（保留证书备份到 /root/singbox-lite-cert-backup，重装同域名复用，免重签撞 Let's Encrypt 上限）" \
                '2) 全量卸载（连证书、证书备份、acme 账户/证书数据一起删；apt 软件包/系统日志等系统残留不删，见下方说明）' \
                '0) 返回' || uninstall_choice="0"
            [ -n "${uninstall_choice}" ] || uninstall_choice="${MENU_CHOICE}"
            case "${uninstall_choice}" in
                ''|1) full_uninstall=0; break ;;
                2) full_uninstall=1; break ;;
                0) log "已取消卸载。"; return 0 ;;
                *) invalid_input '请输入 1、2 或 0。' ;;
            esac
        done
    fi
    if [ "${full_uninstall}" -eq 1 ]; then
        log "全量卸载 singbox-lite: 停服务、删 unit/二进制/配置/证书/证书备份/acme 数据/凭据（含 WARP 凭据）/出站/伪装站/脚本日志/快捷命令 singbox。"
    else
        log "普通卸载 singbox-lite: 停服务、删 unit/二进制/配置/凭据（含 WARP 凭据，凭据不是证书、不保留）/出站/伪装站/日志/快捷命令 singbox；证书备份保留到 /root/singbox-lite-cert-backup，重装同域名可复用。"
    fi
    log "残留说明: apt 软件包（nginx 等）与 apt 索引/缓存保留不卸载；systemd journal 系统日志、shell 历史不删；预存目录里的外来文件保留；已签证书的 LE 记录无法由本机卸载消除。不碰系统 DNS 与其他服务。"
    confirm "确认$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载？" || return 1
    local local_failures=""
    CF_CLEANUP_PENDING=""
    if [ "${have_env}" -ne 1 ]; then
        CF_CLEANUP_PENDING="Cloudflare侧记录（状态文件缺失，无法确认域名/规则/SSL）"
    fi
    if [ "${have_env}" -eq 1 ] && cf_cleanup_scope_needed; then
        local delete_dns="${DELETE_DNS}" remove_rules=0 restore_ssl=0 yn=0
        if [ "${ASSUME_YES}" -ne 1 ] && [ -t 0 ]; then
            if [ "${delete_dns}" -ne 1 ]; then
                ask_yes_no "同时删除 Cloudflare 上伪装/CDN/Tunnel 的 DNS 记录（Tunnel 另删隧道本身）？" n || yn=$?
                [ "${yn}" -eq 2 ] && { log "已取消卸载，未做改动。"; return 1; }
                [ "${yn}" -eq 0 ] && delete_dns=1
            fi
            if [ -n "${CFG_CDN_DOMAIN}" ]; then
                yn=0
                ask_yes_no "同时删除 singbox-lite 的 Origin/Cache 规则（他人规则保留）？" y || yn=$?
                [ "${yn}" -eq 2 ] && { log "已取消卸载，未做改动。"; return 1; }
                [ "${yn}" -eq 0 ] && remove_rules=1
            fi
            if [ "${CFG_SSL_CHANGED}" = "1" ] || [ "${CFG_CAMO_SSL_CHANGED}" = "1" ]; then
                yn=0
                ask_yes_no "把 zone SSL 模式恢复为原值（主域名 ${CFG_SSL_ORIGINAL:-未改}，伪装域名 ${CFG_CAMO_SSL_ORIGINAL:-未改}）？" y || yn=$?
                [ "${yn}" -eq 2 ] && { log "已取消卸载，未做改动。"; return 1; }
                [ "${yn}" -eq 0 ] && restore_ssl=1
            fi
        else
            [ "${DELETE_DNS}" -eq 1 ] && remove_rules=1
            [ "${DELETE_DNS}" -eq 1 ] && restore_ssl=1
        fi
        # 未选删除/恢复的项记入未删清单，完成提示具体列出；
        # 选了的由 cf_cleanup_best_effort 记录失败项。
        local cf_pending=""
        if [ "${delete_dns}" -ne 1 ]; then
            local domain
            for domain in "${CFG_CAMO_DOMAIN}" "${CFG_CDN_DOMAIN}" \
                    "${CFG_TUNNEL_DOMAIN}" "${CFG_LEGACY_NODE_DOMAIN}"; do
                [ -n "${domain}" ] \
                    && cf_pending="${cf_pending} DNS记录${domain}"
            done
            [ -n "${CFG_TUNNEL_ID}" ] \
                && cf_pending="${cf_pending} Tunnel隧道${CFG_TUNNEL_NAME}"
        fi
        if [ "${remove_rules}" -ne 1 ] && [ -n "${CFG_CDN_DOMAIN}" ]; then
            cf_pending="${cf_pending} Origin/Cache规则(singbox_lite_cdn_origin_*/singbox_lite_cdn_cache_*)"
        fi
        if [ "${restore_ssl}" -ne 1 ]; then
            [ "${CFG_SSL_CHANGED}" = "1" ] \
                && cf_pending="${cf_pending} 主域名SSL恢复(${CFG_SSL_ORIGINAL})"
            [ "${CFG_CAMO_SSL_CHANGED}" = "1" ] \
                && cf_pending="${cf_pending} 伪装域名SSL恢复(${CFG_CAMO_SSL_ORIGINAL})"
        fi
        if [ "${delete_dns}" -eq 1 ] || [ "${remove_rules}" -eq 1 ] \
            || [ "${restore_ssl}" -eq 1 ]; then
            cf_cleanup_best_effort "${delete_dns}" "${remove_rules}" "${restore_ssl}"
        else
            CF_CLEANUP_PENDING=""
        fi
        CF_CLEANUP_PENDING="${CF_CLEANUP_PENDING}${cf_pending}"
        CF_CLEANUP_PENDING="${CF_CLEANUP_PENDING# }"
    fi
    if [ "${have_env}" -eq 1 ] && [ -n "${CFG_FIREWALL_RULES}" ]; then
        if [ "${ASSUME_YES}" -eq 1 ]; then
            remove_firewall_rules \
                || local_failures="${local_failures} 防火墙规则"
        elif [ -t 0 ]; then
            local fw_yn=0
            ask_yes_no "删除脚本添加的防火墙规则？" y || fw_yn=$?
            [ "${fw_yn}" -eq 2 ] && { log "已取消卸载（Cloudflare 清理如已执行不回滚）。"; return 1; }
            if [ "${fw_yn}" -eq 0 ]; then
                remove_firewall_rules \
                    || local_failures="${local_failures} 防火墙规则"
            fi
        fi
    fi
    local cert_backup_dir="${CERT_BACKUP_DIR}" cert_backed_up=0
    if [ "${full_uninstall}" -ne 1 ]; then
        # 逐对校验后备份：坏证书不覆盖已有好备份。camo 证书对
        # 只在伪装域名仍在独立主域名时备份（含 camo 已禁用但
        # 域名保留的情形，重装重启用可复用）——合并回同主域名
        # 后残留的旧 camo-cert.pem 不是当前证书，误备份会污染
        # 备份池（重装同域名时可能被当作候选）。
        if [ -f "${CERT_PATH}" ]; then
            if backup_cert_pair "${CERT_PATH}" "${KEY_PATH}" cert.pem key.pem; then
                cert_backed_up=1
            else
                local_failures="${local_failures} 证书备份"
            fi
        fi
        if separate_camo_zone_retained && [ -f "${CAMO_CERT_PATH}" ]; then
            if backup_cert_pair "${CAMO_CERT_PATH}" "${CAMO_KEY_PATH}" \
                    camo-cert.pem camo-key.pem; then
                cert_backed_up=1
            else
                local_failures="${local_failures} 伪装证书备份"
            fi
        fi
    fi
    # 停服务逐个检查：unit 文件在或服务活着时 disable 失败
    # 是真残留（服务还跑着）；unit 本就不存在不误报。
    local _unit
    for _unit in ${UNIT_SINGBOX} ${UNIT_NGINX} ${UNIT_CLOUDFLARED} \
            ${UNIT_DDNS_TIMER} ${UNIT_RENEW_TIMER}; do
        if [ -f "${UNIT_DIR}/${_unit}" ] \
            || [ "$(unit_state is-active "${_unit}" inactive)" = "active" ]; then
            systemctl disable --now "${_unit}" >/dev/null 2>&1 \
                || local_failures="${local_failures} 服务停用(${_unit})"
        fi
    done
    # WARP/Tunnel 凭据普通/全量卸载都删（随 ETC_DIR 一并删，这里显式先删明示）
    rm -f "${WARP_CRED_PATH}" "${TUNNEL_TOKEN_PATH}" \
        || local_failures="${local_failures} WARP/Tunnel凭据文件"
    rm -f "${UNIT_DIR}/${UNIT_SINGBOX}" "${UNIT_DIR}/${UNIT_NGINX}" \
        "${UNIT_DIR}/${UNIT_CLOUDFLARED}" \
        "${UNIT_DIR}/${UNIT_DDNS}" "${UNIT_DIR}/${UNIT_DDNS_TIMER}" \
        "${UNIT_DIR}/${UNIT_RENEW}" "${UNIT_DIR}/${UNIT_RENEW_TIMER}" \
        "${LOGROTATE_PATH}" "${SHORTCUT_PATH}" \
        || local_failures="${local_failures} unit/logrotate/快捷命令文件"
    systemctl daemon-reload >/dev/null 2>&1 \
        || local_failures="${local_failures} systemd-daemon-reload"
    # 目录删除失败不中断卸载收尾（删服务用户等），但累计报告
    remove_install_dirs || local_failures="${local_failures} 受管目录"
    if [ "${full_uninstall}" -eq 1 ]; then
        # acme 账户/证书数据在 ${OPT_DIR}/acme，已随 OPT_DIR 删除；
        # 再删证书备份目录（apt 包/journal 等系统残留见卸载说明）。
        remove_managed_dir "${cert_backup_dir}" \
            cert.pem key.pem camo-cert.pem camo-key.pem \
            || local_failures="${local_failures} 证书备份目录"
        # 运行锁文件在 /run（tmpfs）不删：正持有 flock 时 unlink
        # 会让新实例建新锁文件并发进入；锁随进程退出释放。
    fi
    if [ "${CFG_USER_CREATED}" = "1" ] && id "${SERVICE_USER}" >/dev/null 2>&1; then
        userdel "${SERVICE_USER}" >/dev/null 2>&1 \
            || { warn "删除系统用户 ${SERVICE_USER} 失败，可手动 userdel ${SERVICE_USER}。"; \
                 local_failures="${local_failures} 系统用户${SERVICE_USER}"; }
    fi
    if [ -n "${local_failures}" ]; then
        warn "$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载未完全完成，以下残留需手动清理:${local_failures}。"
        [ -n "${CF_CLEANUP_PENDING}" ] \
            && warn "Cloudflare 侧以下未删除/未恢复，需手动清理: ${CF_CLEANUP_PENDING}。"
    elif [ -n "${CF_CLEANUP_PENDING}" ]; then
        log "$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载完成，脚本文件已删除，回到未安装状态（apt 软件包、systemd journal、shell 历史等系统残留不删）。"
        warn "Cloudflare 侧以下未删除/未恢复，需手动清理: ${CF_CLEANUP_PENDING}。"
    else
        log "$([ "${full_uninstall}" -eq 1 ] && printf '全量' || printf '普通')卸载完成，脚本文件已删除，回到未安装状态（apt 软件包、systemd journal、shell 历史等系统残留不删；Cloudflare 侧已清干净）。"
    fi
    if [ "${full_uninstall}" -ne 1 ]; then
        if [ "${cert_backed_up:-0}" -eq 1 ]; then
            log "证书已保留在备份目录 ${cert_backup_dir}，重装同域名时脚本会检测并提醒复用，不重新申请。"
        fi
        if [ -n "${CFG_TOKEN}" ]; then
            log "注意: Cloudflare Token 随状态文件一并删除，重装二/三档时需重新准备并输入 CF Token。"
        fi
    fi
    if [ "${CFG_NGINX_BY_US}" = "1" ]; then
        log "提示: nginx 是本脚本 apt 装的，软件包保留，系统 nginx.service 保持禁用；需要时 systemctl enable --now nginx。"
    fi
    [ -z "${local_failures}" ]
}

cert_group_needs_repair() {
    # $1 组名 $2 域名 $3 证书 $4 私钥。任一不合格返回 0（需修）：
    # 证书/私钥缺失、SAN 不精确相等、自签、未生效、30 天内到期/已过期、私钥不匹配、
    # acme 未注册。全部健康返回 1。
    local domains="$2" cert="$3" key="$4"
    cert_reusable "${cert}" "${key}" "${domains}" || return 0
    acme_registration_matches "${domains}" "${cert}" "${key}" || return 0
    [ -x "${ACME_HOME}/acme.sh" ] || return 0
    return 1
}

cmd_repair() {
    require_root
    CAMO_PREFIX_AUTO=0
    require_systemd
    [ -f "${ENV_PATH}" ] \
        || die "残缺安装且状态文件缺失，无法自动修复。请选择卸载清理后重新安装。"
    read_env_file
    confirm "按保存的状态修复安装（补二进制/配置/服务/证书）？" || return 1
    hijack_clean_for_repair \
        || die "端口劫持清理失败（见上），已中止修复。"
    local arch
    arch="$(detect_arch "$(uname -m)")" \
        || die "不支持的架构: $(uname -m)。"
    # 写入前先 begin_change 事务快照：建用户/下载/改凭据/签证书
    # 全部在事务内，失败回滚（apt 包与已签证书计入限流除外）。
    make_tmp
    install_traps
    begin_change
    migrate_legacy_node_domain
    ensure_service_user || die "创建系统用户失败。"
    mkdir -p "${UNIT_DIR}" "${PREFIX}/run" "$(dirname "${SHORTCUT_PATH}")"
    ensure_dir_perms || die "目录/文件权限设置失败，已停止（凭据权限未收紧不继续）。"
    if needs_nginx && ! nginx_stream_module_line >/dev/null 2>&1; then
        log "nginx 或 stream 模块缺失，补装依赖..."
        ensure_apt_deps
    fi
    if [ ! -x "${BIN_PATH}" ] \
        || ! "${BIN_PATH}" version >/dev/null 2>&1; then
        download_singbox "${arch}" "${BIN_PATH}"
        CFG_VERSION="${DOWNLOADED_VERSION}"
    fi
    install_self_script || die "脚本自拷贝到 ${OPT_DIR}/install.sh 失败，已停止。"
    prepare_secrets "${BIN_PATH}"
    if needs_cf_cert; then
        # 逐证书组校验（含独立伪装证书）：缺失/过期/SAN 不覆盖/
        # 私钥不匹配/acme 未注册任一不合格才修该组。
        local groups group domains cert key needs_issue=0 needs_register=0
        groups="$(cert_groups)"
        while IFS='|' read -r group domains cert key; do
            [ -n "${group}" ] || continue
            if cert_group_needs_repair "${group}" "${domains}" "${cert}" "${key}"; then
                warn "证书组 ${group}（${domains}）不健康（缺失/过期/SAN/私钥/acme 注册任一不合格），修复中..."
                if cert_reusable "${cert}" "${key}" "${domains}"; then
                    needs_register=1
                else
                    needs_issue=1
                fi
            fi
        done <<EOF_GROUPS
${groups}
EOF_GROUPS
        if [ "${needs_issue}" -eq 1 ]; then
            ensure_cf_for_feature repair
            ensure_acme
            issue_certs
        elif [ "${needs_register}" -eq 1 ]; then
            # 证书本身可复用、只缺 acme 注册/程序：本地注册即可，
            # 不要求 CF Token 有效。
            ensure_acme
            issue_certs
        fi
    fi
    if feature_enabled tunnel; then
        ensure_cloudflared_binary
        if [ -n "${CFG_TOKEN}" ]; then
            ensure_cf_for_feature tunnel
            cf_ensure_tunnel
        else
            warn "Tunnel 已启用但状态里无 Cloudflare Token，cloudflared 二进制已补，隧道/DNS/token 无法同步；补 Token 后运行 singbox repair。"
        fi
    fi
    gen_credentials direct || die "生成 direct 凭据失败，已停止修复。"
    local ob_name
    for ob_name in $(outbound_names); do
        if validate_outbound_name "${ob_name}"; then
            gen_credentials "${ob_name}" || die "生成出站 ${ob_name} 凭据失败，已停止修复。"
        else
            warn "出站文件名不合法，跳过凭据修复: ${ob_name}"
        fi
    done
    if [ "${CFG_WARP_ENABLED}" = "1" ] && ! warp_cred_valid; then
        CFG_WARP_READY=0
        warn "WARP 已启用但凭据缺失/损坏，已标记未就绪；修复后运行 singbox warp rebuild 重建。"
    fi
    SINGBOX_LITE_NO_TEST_NODES_PROMPT=1 finish_change
    log "修复完成。"
    status_summary
    print_client_info
}

record_status() {
    # $1 文件, $2 内容。写失败返回 1（状态文件是 doctor
    # 判断 DDNS/续期健康度的依据，吞掉会留旧的「正常」）。
    mkdir -p "${ETC_DIR}" || return 1
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$2" > "$1" || return 1
    chmod 600 "$1" || return 1
}

refresh_config_for_public_ips() {
    # 公网 IP 变化后重写 sing-box 配置：private_cidrs 里的本机
    # 公网 IP（防经节点回环）必须跟上新地址，否则旧 IP 仍被拦、
    # 新 IP 不在拦截列表。先写临时配置并 check，通过才原子替换；
    # 服务运行中才重启（未运行下次启动自然用新配置）；任一步
    # 失败恢复旧配置并返回 1，由 DDNS 外层记失败状态。
    [ -f "${CONFIG_PATH}" ] || return 0
    local tmp bak cfg_dir stale
    # 临时文件建在目标同目录：mv 同文件系统才是原子替换，
    # /tmp 可能是独立挂载（PrivateTmp），跨文件系统 mv 非原子。
    cfg_dir="$(dirname "${CONFIG_PATH}")"
    # 清上次中断残留的刷新临时文件（含凭据，不能久留）；
    # 本函数在运行锁内执行，不会误删并发刷新正在用的文件。
    local stale_fail=0
    ( set +f
      for stale in "${cfg_dir}"/.config.* "${cfg_dir}"/.config-bak.*; do
          [ -e "${stale}" ] || [ -L "${stale}" ] || continue
          rm -f "${stale}" || exit 1
      done ) || stale_fail=1
    if [ "${stale_fail}" -ne 0 ]; then
        warn "DDNS: 清理旧刷新临时文件失败（含凭据残留），保留旧配置，请手动清理 ${cfg_dir}/.config* 后重试。"
        return 1
    fi
    tmp="$(mktemp "${cfg_dir}/.config.XXXXXX")" || return 1
    bak="$(mktemp "${cfg_dir}/.config-bak.XXXXXX")" \
        || { rm -f "${tmp}"; return 1; }
    cp "${CONFIG_PATH}" "${bak}" 2>/dev/null \
        || { rm -f "${tmp}" "${bak}"; return 1; }
    if ! write_singbox_config "${tmp}"; then
        warn "DDNS: IP 变化后重写 sing-box 配置失败，保留旧配置（防回环列表未刷新）。"
        rm -f "${tmp}" "${bak}"
        return 1
    fi
    # 属主/权限在 mv 前设好并确认：mv 原子替换后原样保留，
    # 失败时旧配置未动、直接放弃（chown 失败留 root 所有
    # 600 配置，服务用户读不了、服务停摆时更无重启暴露）。
    if ! chmod 600 "${tmp}" 2>/dev/null \
        || ! chown "${SERVICE_USER}:${SERVICE_USER}" "${tmp}" 2>/dev/null; then
        warn "DDNS: 新配置属主/权限设置失败，保留旧配置（防回环列表未刷新）。"
        rm -f "${tmp}" "${bak}" \
            || warn "DDNS: 清理刷新临时文件失败，请手动清理 ${cfg_dir}/.config*。"
        return 1
    fi
    if [ -x "${BIN_PATH}" ] && ! "${BIN_PATH}" check -c "${tmp}" >/dev/null 2>&1; then
        warn "DDNS: 新 sing-box 配置校验失败，保留旧配置（防回环列表未刷新）。"
        rm -f "${tmp}" "${bak}"
        return 1
    fi
    if ! mv "${tmp}" "${CONFIG_PATH}"; then
        warn "DDNS: 替换 sing-box 配置失败，保留旧配置。"
        rm -f "${tmp}" "${bak}"
        return 1
    fi
    if [ "$(unit_state is-active ${UNIT_SINGBOX} inactive)" = "active" ]; then
        if ! restart_service ${UNIT_SINGBOX}; then
            warn "DDNS: 新配置重启 sing-box 失败，恢复旧配置并重启。"
            # bak 与目标同目录，mv 原子恢复（cp 中断会损坏配置）；
            # 恢复逐项检查，失败明示不完整、备份不删。
            local rb_fail=0
            # 备份先设属主/权限再 mv（同上，mv 后原样保留）；
            # 设置失败不 mv、备份保留明示，不留 root 所有配置。
            if ! chmod 600 "${bak}" 2>/dev/null \
                || ! chown "${SERVICE_USER}:${SERVICE_USER}" "${bak}" 2>/dev/null; then
                warn "DDNS: 旧配置备份属主/权限设置失败，备份保留在 ${bak}，磁盘上仍是新配置。"
                rb_fail=1
            elif ! mv "${bak}" "${CONFIG_PATH}" 2>/dev/null; then
                warn "DDNS: 恢复旧配置失败，旧配置备份保留在 ${bak}，磁盘上仍是新配置。"
                rb_fail=1
            fi
            restart_service ${UNIT_SINGBOX} >/dev/null 2>&1 \
                || { warn "DDNS: 恢复后重启 sing-box 失败，服务可能停摆，请手动 systemctl restart singbox-lite。"; rb_fail=1; }
            [ "${rb_fail}" -ne 0 ] \
                && warn "DDNS: 配置恢复不完整（见上方逐项警告），请手动确认配置与服务状态。"
            return 1
        fi
    fi
    if ! rm -f "${bak}"; then
        warn "DDNS: 配置已刷新，但删除旧配置备份失败（含凭据残留 ${bak}），请手动删除。"
        return 1
    fi
    log "DDNS: sing-box 配置已按新公网 IP 刷新（防回环列表同步）。"
    return 0
}

cmd_ddns_inner() {
    read_env_file
    local old4="${CFG_PUBLIC_IPV4}" old6="${CFG_PUBLIC_IPV6}"
    local src4="${CFG_PUBLIC_IPV4_SOURCE}" src6="${CFG_PUBLIC_IPV6_SOURCE}"
    local miss4="${CFG_DDNS_MISS_IPV4:-0}" miss6="${CFG_DDNS_MISS_IPV6:-0}"
    # 环境变量显式给的 IP 视为手动指定：记录来源，定时器不再覆盖
    if [ -n "${PUBLIC_IPV4:-}" ]; then
        validate_ipv4 "${PUBLIC_IPV4}" || die "PUBLIC_IPV4 不合法: ${PUBLIC_IPV4}"
        CFG_PUBLIC_IPV4="${PUBLIC_IPV4}"; src4="manual"
    fi
    if [ -n "${PUBLIC_IPV6:-}" ]; then
        validate_ipv6 "${PUBLIC_IPV6}" || die "PUBLIC_IPV6 不合法: ${PUBLIC_IPV6}"
        CFG_PUBLIC_IPV6="${PUBLIC_IPV6}"; src6="manual"
    fi
    local det4="" det6="" ok4=0 ok6=0
    if [ "${src4}" = "manual" ]; then
        det4="${CFG_PUBLIC_IPV4}"; ok4=1
    else
        CFG_PUBLIC_IPV4=""
        det4="$(detect_public_ipv4 || true)"
        if [ -n "${det4}" ]; then ok4=1; src4="auto"; fi
    fi
    if [ "${src6}" = "manual" ]; then
        det6="${CFG_PUBLIC_IPV6}"; ok6=1
    else
        CFG_PUBLIC_IPV6=""
        det6="$(detect_public_ipv6 || true)"
        if [ -n "${det6}" ]; then ok6=1; src6="auto"; fi
    fi
    if [ "${ok4}" -eq 0 ] && [ "${ok6}" -eq 0 ]; then
        # 两族都探测不到多半是本机网络故障，不是地址族消失：
        # 本次跳过、不删 DNS、失败计数不累加。
        die "DDNS: 探测不到公网 IP（且无手动 IP），本次跳过，DNS 与旧 IP 保留。"
    fi
    # 单族探测失败（另一族正常）：不立即当地址族消失删 DNS。
    # 连续失败计数持久化到状态文件，达到阈值才确认消失并删
    # 对应记录；未达阈值保留旧 IP 且该族 DNS 不动（keep）。
    # 探测成功/手动指定清零。手动家族永不被探测覆盖/删除。
    local now4="" now6="" act4=keep act6=keep retain_note=""
    if [ "${ok4}" -eq 1 ]; then
        now4="${det4}"; act4=upsert; miss4=0
    else
        miss4=$((miss4 + 1))
        if [ "${miss4}" -ge "${DDNS_MISS_THRESHOLD}" ]; then
            miss4="${DDNS_MISS_THRESHOLD}"
            now4=""; act4=delete
            warn "DDNS: IPv4 连续 ${miss4} 次探测失败，确认地址族消失，删除 A 记录。"
        else
            now4="${old4}"; act4=keep
            retain_note="${retain_note} IPv4探测失败(${miss4}/${DDNS_MISS_THRESHOLD})保留旧值"
            warn "DDNS: IPv4 探测失败（连续 ${miss4}/${DDNS_MISS_THRESHOLD}），保留旧 IPv4=${old4:-无}，不删 A 记录。"
        fi
    fi
    if [ "${ok6}" -eq 1 ]; then
        now6="${det6}"; act6=upsert; miss6=0
    else
        miss6=$((miss6 + 1))
        if [ "${miss6}" -ge "${DDNS_MISS_THRESHOLD}" ]; then
            miss6="${DDNS_MISS_THRESHOLD}"
            now6=""; act6=delete
            warn "DDNS: IPv6 连续 ${miss6} 次探测失败，确认地址族消失，删除 AAAA 记录。"
        else
            now6="${old6}"; act6=keep
            retain_note="${retain_note} IPv6探测失败(${miss6}/${DDNS_MISS_THRESHOLD})保留旧值"
            warn "DDNS: IPv6 探测失败（连续 ${miss6}/${DDNS_MISS_THRESHOLD}），保留旧 IPv6=${old6:-无}，不删 AAAA 记录。"
        fi
    fi
    CFG_PUBLIC_IPV4="${now4}"
    CFG_PUBLIC_IPV6="${now6}"
    CFG_PUBLIC_IPV4_SOURCE="${src4}"
    CFG_PUBLIC_IPV6_SOURCE="${src6}"
    CFG_DDNS_MISS_IPV4="${miss4}"
    CFG_DDNS_MISS_IPV6="${miss6}"
    if needs_cf_cert; then
        CFG_ZONE_ID="$(cf_zone_id_for "${CFG_ZONE}")"
        if feature_enabled cdn; then
            # 删 CDN 后保留的只是证书域名：DNS 已同步删除，
            # DDNS 不重建（下次添加 CDN 时才重新建记录）。
            cf_sync_domain_ips "${CFG_ZONE_ID}" "${CFG_CDN_DOMAIN}" true \
                "${act4}" "${act6}"
        fi
        if feature_enabled camo; then
            if separate_camo_zone; then
                CFG_CAMO_ZONE_ID="$(cf_zone_id_for "${CFG_CAMO_ZONE}")"
                cf_sync_domain_ips "${CFG_CAMO_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                    "$(domain_proxied)" "${act4}" "${act6}"
            else
                cf_sync_domain_ips "${CFG_ZONE_ID}" "${CFG_CAMO_DOMAIN}" \
                    "$(domain_proxied)" "${act4}" "${act6}"
            fi
        fi
        # 橙云域名确保 zone SSL Full Strict（set-port 回 443 后
        # 伪装域名翻橙云时靠这里补上；已是 Strict 时静默）
        cf_ensure_ssl_strict_for_proxied quiet
    fi
    if [ "${now4}" != "${old4}" ] || [ "${now6}" != "${old6}" ]; then
        # 先刷新 config.json 防回环列表、成功后才落盘 env：
        # 刷新失败时 env 仍是旧 IP，下一轮定时器判定 IP 已变
        # 会重试刷新，不会永久失同步。失败不静默（外层记状态）。
        refresh_config_for_public_ips || return 1
        record_status "${DDNS_STATUS_PATH}" \
            "IP 已更新 IPv4=${CFG_PUBLIC_IPV4:-无} IPv6=${CFG_PUBLIC_IPV6:-无}，节点链接需重新导入${retain_note}" || return 1
        if needs_cf_cert; then
            log "DDNS: 公网 IP 已变化，DNS 已更新；节点链接地址变化，请重新导入。"
        else
            log "公网 IP 已变化（免域名模式无 DNS 可更新）；节点链接地址变化，请重新导入。"
        fi
    elif [ -n "${retain_note}" ]; then
        record_status "${DDNS_STATUS_PATH}" \
            "部分探测失败保留旧值 IPv4=${CFG_PUBLIC_IPV4:-无} IPv6=${CFG_PUBLIC_IPV6:-无}${retain_note}" || return 1
    else
        record_status "${DDNS_STATUS_PATH}" "正常 IPv4=${CFG_PUBLIC_IPV4:-无} IPv6=${CFG_PUBLIC_IPV6:-无}" || return 1
    fi
    # 状态/节点信息落盘失败必须报失败：吞掉的话状态落后于
    # 实际 DNS，timer 还记成功，下一轮判定无变化不重试。
    write_env_file || return 1
    save_client_info || return 1
}

cmd_ddns() {
    require_root
    # 外层捕获 CF/网络失败并写失败状态（定时器失败不能静默）：
    # 内层在子 shell 跑，die 不跳过状态记录。
    local rc=0
    ( cmd_ddns_inner ) || rc=$?
    if [ "${rc}" -ne 0 ]; then
        record_status "${DDNS_STATUS_PATH}" \
            "失败: DDNS 同步未完成（退出码 ${rc}），见 journalctl -u singbox-lite-ddns"
        return "${rc}"
    fi
    return 0
}

verify_cert_group() {
    # $1 组名 $2 域名逗号列表 $3 证书 $4 私钥（可选）：
    # 核对 acme 注册/SAN/私钥配对/剩余天数。任一不合格 warn
    # 并返回 1（续期不能报“正常”掩盖静默过期）。
    local group="$1" domains="$2" cert="$3" key="${4:-}" first="${2%%,*}" d sans days
    if ! acme_registration_matches "${domains}" "${cert}" "${key}"; then
        warn "证书组 ${group}（${domains}）acme 注册缺失或与当前证书组不一致（缺 $(acme_domain_dir "${first}")/${first}.conf，或 alt/部署目标残留旧值），逐组续期不会正确续它。"
        return 1
    fi
    if [ ! -f "${cert}" ]; then
        warn "证书组 ${group}（${domains}）证书文件不存在: ${cert}"
        return 1
    fi
    sans="$(cert_sans "${cert}" | sort -u)"
    if [ "${sans}" != "$(printf '%s' "${domains}" | tr ',' '\n' | tr 'A-Z' 'a-z' | sort -u)" ]; then
        warn "证书组 ${group} 证书 SAN（$(printf '%s' "${sans}" | tr '\n' ',' | sed 's/,$//')）与所需域名 ${domains} 不精确相等。"
        return 1
    fi
    if [ -n "${key}" ] && ! cert_key_matches "${cert}" "${key}"; then
        warn "证书组 ${group}（${domains}）私钥与证书不匹配或私钥损坏: ${key}"
        return 1
    fi
    days="$(cert_days_left "${cert}")" || days=""
    if [ -z "${days}" ] || [ "${days}" -lt 0 ]; then
        warn "证书组 ${group}（${domains}）已过期或到期时间解析失败（到期: $(cert_enddate "${cert}")）。"
        return 1
    fi
    log "证书组 ${group}（${domains}）已注册，剩余 ${days} 天（到期: $(cert_enddate "${cert}")）。"
    return 0
}

cmd_renew_cert() {
    require_root
    read_env_file
    local groups group domains cert key failures=""
    groups="$(cert_groups)"
    # 先清理不再属于当前证书组的旧注册（目标指向脚本证书路径
    # 的才删）：旧注册若被续期会把旧 SAN 覆盖回现证书。
    cleanup_stale_acme_registrations
    if [ -z "${groups}" ]; then
        record_status "${RENEW_STATUS_PATH}" "正常（无域名证书，不需要续期）"
        log "无域名证书，不需要续期。"
        return 0
    fi
    [ -x "${ACME_HOME}/acme.sh" ] \
        || { record_status "${RENEW_STATUS_PATH}" "失败: 找不到 acme.sh"; \
             die "找不到 ${ACME_HOME}/acme.sh，证书续期无法进行。"; }
    # 先逐组核对注册与当前组一致：未注册/alt 残留时续期会
    # 静默跳过或覆盖旧 SAN，直接记失败，不报正常。
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        if ! acme_registration_matches "${domains}" "${cert}" "${key}"; then
            warn "证书组 ${group}（${domains}）acme 注册缺失或与当前证书组不一致，续期不会正确发生。"
            failures="${failures:+${failures}、}${group}(${domains})未注册或注册不一致"
        fi
    done <<EOF
${groups}
EOF
    if [ -n "${failures}" ]; then
        record_status "${RENEW_STATUS_PATH}" "失败: ${failures}，证书不会自动续期"
        die "证书续期检查失败: ${failures}。运行 singbox repair 或重新 enable 相关功能重新注册（复用证书会自动注册 acme 续期）。"
    fi
    # 逐当前证书组显式 --renew（不用 --cron 全量续：旧注册
    # 即使残留也不会被续到）。acme.sh 退出码 2 = 未到期跳过，
    # 属正常；续期成功后经 reloadcmd 自动重载 nginx/sing-box。
    failures=""
    rm -f "${RENEW_RELOAD_FAIL_PATH}"
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        local renew_rc=0
        CF_Token="${CFG_TOKEN}" with_progress "续期证书（${group}，${domains}）" \
            run_quiet "0 2" "${ACME_HOME}/acme.sh" --renew \
            -d "${domains%%,*}" --ecc --home "${ACME_HOME}" \
            || renew_rc=$?
        case "${renew_rc}" in
            0) log "证书组 ${group}（${domains}）续期完成（或已是最新）。" ;;
            2) log "证书组 ${group}（${domains}）未到期，跳过续期。" ;;
            *)
                warn "证书组 ${group}（${domains}）acme --renew 返回错误（退出码 ${renew_rc}）。"
                failures="${failures:+${failures}、}${group}(${domains})续期失败"
                ;;
        esac
    done <<EOF
${groups}
EOF
    if [ -e "${RENEW_RELOAD_FAIL_PATH}" ]; then
        warn "续期后重载失败: $(cat "${RENEW_RELOAD_FAIL_PATH}" 2>/dev/null)"
        failures="${failures:+${failures}、}续期后重载失败（内存中可能仍是旧证书）"
    fi
    if [ -n "${failures}" ]; then
        record_status "${RENEW_STATUS_PATH}" "失败: ${failures}，见 journalctl -u singbox-lite-renew"
        die "证书续期失败: ${failures}。用 journalctl -u singbox-lite-renew 查看原因。"
    fi
    # 续期后逐组核对 SAN 与剩余天数：renew 成功不等于每组都健康。
    failures=""
    while IFS='|' read -r group domains cert key; do
        [ -n "${group}" ] || continue
        verify_cert_group "${group}" "${domains}" "${cert}" "${key}" \
            || failures="${failures:+${failures}、}${group}(${domains})"
    done <<EOF
${groups}
EOF
    if [ -n "${failures}" ]; then
        record_status "${RENEW_STATUS_PATH}" "失败: 证书组 ${failures} 核对不合格（注册/SAN/剩余天数），见 journalctl -u singbox-lite-renew"
        die "证书续期后核对失败: ${failures}。用 journalctl -u singbox-lite-renew 查看原因。"
    fi
    record_status "${RENEW_STATUS_PATH}" "正常（已逐组显式续期并核对注册/SAN/剩余天数，续期后自动重载 nginx/sing-box）"
}

# ---------- 菜单 ----------

menu_run() {
    # 菜单层执行命令：子 shell 隔离 die/取消（confirm 选 N 返回 1、
    # 校验 die 只结束子 shell），菜单捕获后普通返回继续循环；
    # CLI 入口不走这里，非零直接转退出码。子 shell 内装 trap，
    # 变更中途失败仍按事务回滚。执行后重读状态文件同步菜单。
    local rc=0
    # 菜单空闲不持锁（不挡 DDNS/续期定时器），动作时取锁，
    # 动作结束立即释放再回菜单等待输入。
    acquire_lock return || return 0
    ( install_traps; MENU_MODE=1; "$@" ) || rc=$?
    release_lock
    if [ -f "${ENV_PATH}" ]; then
        read_env_file soft 2>/dev/null || true
    fi
    return 0
}

auto_check_updates() {
    # 每次运行 singbox 进入已安装菜单前自动检查更新（菜单里
    # 不再单设「更新」项）：结果缓存 6 小时，缓存内直接用缓存
    # （有可更新项仍出对照表提示、全部最新报一行），不重复打
    # GitHub API；过期/无缓存才实查并刷新缓存。检查失败且无
    # 可更新项时静默直接进菜单（没真问题不报警，失败明细看
    # 手动 singbox check-update）；有可更新项时失败项只在对照
    # 表里标注，不额外 warn。只读检查与执行时持锁，选编号等待
    # 输入时释放。SINGBOX_LITE_NO_UPDATE_CHECK=1 可跳过自动检查。
    [ "${SINGBOX_LITE_NO_UPDATE_CHECK:-0}" = "1" ] && return 0
    if ! update_cache_load; then
        log "自动检查更新..."
        if ! acquire_lock return; then
            log "有其他操作进行中，跳过自动更新检查。"
            return 0
        fi
        check_updates
        release_lock
    fi
    if [ "${#UPD_SELECTABLE[@]}" -eq 0 ]; then
        [ -n "$(upd_failed_names)" ] && return 0
        log "自动检查更新：全部已最新。"
        return 0
    fi
    print_update_table
    local answer="" selection="" num items="" names="" item
    if checkbox_available; then
        local upd_labels=() upd_item upd_cur upd_latest
        for upd_item in "${UPD_SELECTABLE[@]}"; do
            case "${upd_item}" in
                script) upd_cur="${UPD_SCRIPT_CUR:-未知}"; upd_latest="${UPD_SCRIPT_LATEST:-未知}" ;;
                singbox) upd_cur="${UPD_SINGBOX_CUR:-未知}"; upd_latest="${UPD_SINGBOX_LATEST:-未知}" ;;
                nginx) upd_cur="${UPD_NGINX_CUR:-未安装}"; upd_latest="${UPD_NGINX_LATEST:-未知}" ;;
                acme) upd_cur="${UPD_ACME_CUR:-未知}"; upd_latest="${UPD_ACME_LATEST:-未知}" ;;
                cloudflared) upd_cur="${UPD_CLOUDFLARED_CUR:-未知}"; upd_latest="${UPD_CLOUDFLARED_LATEST:-未知}" ;;
            esac
            upd_labels+=("$(update_item_cn "${upd_item}") ${upd_cur} -> ${upd_latest}")
        done
        if ! checkbox_select \
            '选择要更新的项（空选回车=这次不更新）:' \
            '取消' "" "${upd_labels[@]}"; then
            log "已取消，未做更新。"
            return 0
        fi
        selection="${CHECKBOX_RESULT}"
    else
        while :; do
            printf '输入要更新的编号（空格/逗号分隔多选，a=全部，0/回车=取消）: '
            prompt_read answer || { printf '\n\n已取消。\n\n'; return 0; }
            if selection="$(parse_update_selection "${answer}" "${#UPD_SELECTABLE[@]}")"; then
                break
            fi
            invalid_input "$(printf '请重输（编号 1-%d，或 a 全部）。' "${#UPD_SELECTABLE[@]}")"
        done
    fi
    [ -n "${selection}" ] || { log "已取消，未做更新。"; return 0; }
    for num in ${selection}; do
        item="${UPD_SELECTABLE[$((10#${num} - 1))]}"
        items="${items:+${items} }${item}"
        names="${names:+${names}、}$(update_item_cn "${item}")"
    done
    acquire_lock return || return 0
    if confirm "确认更新所选（${names}）？"; then
        # shellcheck disable=SC2086
        execute_update_items ${items} || true
    fi
    release_lock
    read_env_file soft 2>/dev/null || true
}

menu_protocol_label() {
    case "$1" in
        reality) printf 'reality（主端口 %s/TCP）' "${CFG_PORT}" ;;
        anytls)
            if feature_enabled anytls; then
                printf 'anytls（独立端口 %s/TCP）' "${CFG_ANYTLS_PORT}"
            else
                printf 'anytls（独立端口 随机高位/TCP）'
            fi ;;
        hy2) printf 'hy2（主端口 %s/UDP）' "${CFG_PORT}" ;;
        cdn) printf 'cdn（回源端口 %s/TCP，客户端 %s）' \
            "${CFG_CDN_ORIGIN_PORT:-随机}" "$(preferred_display)" ;;
        tunnel) printf 'tunnel（Cloudflare Tunnel，客户端 %s）' "$(preferred_display)" ;;
        ss2022) printf 'ss2022（端口 %s/TCP+UDP）' "${CFG_SS_PORT:-随机}" ;;
    esac
}

menu_add_remove_protocol() {
    # 多级菜单取消统一回上一级：协议选择处 q/0/空选回
    # 本菜单（增加/删除），本菜单选 0 才回修改菜单；
    # 增删完成后也回本菜单，可继续增删。每轮重读状态
    # （menu_run 子 shell 改的状态父进程内存里是旧的）。
    while :; do
        if [ -f "${ENV_PATH}" ]; then
            read_env_file soft 2>/dev/null || return 0
        fi
        # 增删拆开：先选增加/删除；增加只列未安装（并提示已安装），
        # 删除只列已安装。编号为当前列表序号。伪装站 camo 不是
        # 协议、不进增删列表，随 anytls/hy2 自动存在。
        local mode="" answer="" feat="" i
        local all_feats=("${PROTOCOL_FEATURE_LIST[@]}")
        local listed=()
        menu_choose "当前协议: $(protocols_display)" '0' '返回' '选择: ' \
            '1) 增加协议' '2) 删除协议' '0) 返回' || return 0
        mode="${MENU_CHOICE}"
        case "${mode}" in
            1)
                printf '已安装: %s\n\n' "$(protocols_display)"
                for feat in "${all_feats[@]}"; do
                    feature_enabled "${feat}" || listed+=("${feat}")
                done
                if [ "${#listed[@]}" -eq 0 ]; then
                    printf '全部协议都已安装，没有可增加的。\n\n'
                    continue
                fi
                ;;
            2)
                for feat in "${all_feats[@]}"; do
                    feature_enabled "${feat}" && listed+=("${feat}")
                done
                if [ "${#listed[@]}" -eq 0 ]; then
                    printf '没有已安装的协议可删除。\n\n'
                    continue
                fi
                ;;
            0|'') return 0 ;;
            *) invalid_input '请选 1/2/0。'; continue ;;
        esac
        local selected="" tok num valid sel_count
        if checkbox_available; then
            local proto_labels=()
            for i in "${!listed[@]}"; do
                proto_labels+=("$(menu_protocol_label "${listed[${i}]}")")
            done
            while :; do
                if [ "${mode}" = "1" ]; then
                    checkbox_select \
                        '选择要增加的协议（勾选后逐个添加；空选回车返回）:' \
                        '返回' "" "${proto_labels[@]}" || { selected=""; break; }
                else
                    checkbox_select \
                        '选择要删除的协议（彻底删除、无反悔；空选回车返回，至少保留一个）:' \
                        '返回' "" "${proto_labels[@]}" || { selected=""; break; }
                fi
                selected="${CHECKBOX_RESULT}"
                [ -n "${selected}" ] || break
                sel_count=0
                for tok in ${selected}; do sel_count=$((sel_count + 1)); done
                if [ "${mode}" = "2" ] && [ "${sel_count}" -ge "${#listed[@]}" ]; then
                    printf '不能删除全部协议，至少保留一个，请重选。\n\n'
                    continue
                fi
                break
            done
        else
            if [ "${mode}" = "1" ]; then
                printf '可增加:\n\n'
            else
                printf '可删除（彻底删除、无反悔）:\n\n'
            fi
            for i in "${!listed[@]}"; do
                printf '  %d) %s\n\n' "$((i + 1))" "$(menu_protocol_label "${listed[${i}]}")"
            done
            printf '  0) 返回\n\n'
            # 编号回退：增加/删除均可多选（空格/逗号分隔，含全角），
            # 整组校验任一不合法重输；删除不能删光全部协议。
            while :; do
                printf '输入编号（可多选，空格/逗号分隔；0 返回）: '
                prompt_read answer || { selected=""; break; }
                answer="$(normalize_selection_separators "${answer}")"
                answer="$(printf '%s' "${answer}" | tr ',' ' ')"
                case "$(printf '%s' "${answer}" | tr -d '[:space:]')" in
                    0|'') selected=""; break ;;
                esac
                selected=""; valid=1
                for tok in ${answer}; do
                    case "${tok}" in
                        ''|*[!0-9]*) valid=0; break ;;
                    esac
                    num="$((10#${tok}))"
                    if [ "${num}" -lt 1 ] || [ "${num}" -gt "${#listed[@]}" ]; then
                        valid=0; break
                    fi
                    case " ${selected} " in
                        *" ${num} "*) ;;
                        *) selected="${selected:+${selected} }${num}" ;;
                    esac
                done
                if [ "${valid}" -ne 1 ] || [ -z "${selected}" ]; then
                    invalid_input "$(printf '请输入列表编号（1-%d，可多选空格/逗号分隔）。' "${#listed[@]}")"
                    continue
                fi
                sel_count=0
                for tok in ${selected}; do sel_count=$((sel_count + 1)); done
                if [ "${mode}" = "2" ] && [ "${sel_count}" -ge "${#listed[@]}" ]; then
                    printf '不能删除全部协议，至少保留一个，请重选。\n\n'
                    continue
                fi
                break
            done
        fi
        # 子选择取消（q/0/空选/EOF）：回增删菜单，不跳修改菜单
        [ -n "${selected}" ] || continue
        if [ "${mode}" = "1" ]; then
            for num in ${selected}; do
                menu_run cmd_enable "${listed[$((num - 1))]}"
            done
            continue
        fi
        local feats_csv=""
        for i in "${!listed[@]}"; do
            case " ${selected} " in
                *" $((i + 1)) "*) feats_csv="${feats_csv:+${feats_csv},}${listed[${i}]}" ;;
            esac
        done
        menu_run cmd_disable "${feats_csv}"
    done
}
outbound_label() {
    # $1 中转出站名 -> 「名（类型 -> 端点；绑定 X）」摘要，
    # 出站列表与选择菜单共用。
    local f="${OUTBOUNDS_DIR}/$1.json"
    printf '%s（%s -> %s；绑定 %s）' "$1" \
        "$(jq -r '.type // "?"' "${f}" 2>/dev/null || printf '?')" \
        "$(outbound_endpoint_display "${f}")" \
        "$(bindings_display "$1")"
}

prompt_outbound_select() {
    # $1 标题。箭头单选中转出站（编辑/改绑定/改名），
    # 结果 OUTBOUND_SELECT_NAME；q/0/EOF 返回 1。数字直达
    # 与非 tty 编号回退由 menu_choose 统一处理。
    local title="$1" names=() labels=() n i=1
    for n in $(outbound_names); do
        names+=("${n}")
        labels+=("${i}) $(outbound_label "${n}")")
        i=$((i + 1))
    done
    [ "${#names[@]}" -gt 0 ] || return 1
    labels+=('0) 返回')
    menu_choose "${title}" '1' '返回' '选择: ' "${labels[@]}" || return 1
    case "${MENU_CHOICE}" in
        ''|0) return 1 ;;
        *[!0-9]*) invalid_input '请重选。'; return 1 ;;
    esac
    [ "${MENU_CHOICE}" -ge 1 ] && [ "${MENU_CHOICE}" -le "${#names[@]}" ] \
        || { invalid_input '请重选。'; return 1; }
    OUTBOUND_SELECT_NAME="${names[$((10#${MENU_CHOICE} - 1))]}"
    return 0
}

prompt_outbound_multi() {
    # $1 标题。打勾多选中转出站（删除，与删协议一致），
    # 结果 OUTBOUND_SELECT_NAMES（空格分隔）；空选/q/0/EOF
    # 返回 1。非 tty 编号多选回退（空格/逗号分隔，a 全选）。
    local title="$1" names=() labels=() n i=1 selection="" num
    for n in $(outbound_names); do
        names+=("${n}")
        labels+=("$(outbound_label "${n}")")
        i=$((i + 1))
    done
    [ "${#names[@]}" -gt 0 ] || return 1
    OUTBOUND_SELECT_NAMES=""
    if checkbox_available; then
        checkbox_select "${title}" '返回' "" "${labels[@]}" || return 1
        selection="${CHECKBOX_RESULT}"
    else
        printf '%s\n\n' "${title}" >&2
        for i in "${!names[@]}"; do
            printf '  %d) %s\n\n' "$((i + 1))" "${labels[${i}]}" >&2
        done
        local answer=""
        while :; do
            printf '输入要删除的编号（空格/逗号分隔多选，a=全部，0/回车=返回）: ' >&2
            prompt_read answer || return 1
            if selection="$(parse_update_selection "${answer}" "${#names[@]}")"; then
                break
            fi
            invalid_input "$(printf '请重输（编号 1-%d，或 a 全部）。' "${#names[@]}")"
        done
    fi
    [ -n "${selection}" ] || return 1
    for num in ${selection}; do
        OUTBOUND_SELECT_NAMES="${OUTBOUND_SELECT_NAMES:+${OUTBOUND_SELECT_NAMES} }${names[$((10#${num} - 1))]}"
    done
    [ -n "${OUTBOUND_SELECT_NAMES}" ]
}

menu_outbounds() {
    # 出站管理菜单（修改菜单子级）：添加/编辑/删除/改绑定/
    # 改名任一子选择处 q/0/取消都回本菜单，本菜单选 0
    # 才回修改菜单；操作完成后也回本菜单（列表刷新）。
    # 每轮重读状态（menu_run 子 shell 改的状态父进程是旧的）。
    while :; do
        if [ -f "${ENV_PATH}" ]; then
            read_env_file soft 2>/dev/null || return 0
        fi
        cmd_list_outbounds
        local ob_names=() ob_name
        for ob_name in $(outbound_names); do
            ob_names+=("${ob_name}")
        done
        printf '添加/编辑可输入节点链接（ss/socks/http/vless/vmess/trojan/hy2/tuic/anytls）、裸格式代理（IP:端口:用户:密码 等，自动探测 socks5/http）或 outbound JSON 文件路径 / 直接粘贴 JSON。添加前会真连测试出口。中转出站添加时可回车不绑定（仅存储），改绑定回车/none 清空。\n\n'
        menu_choose '' '0' '返回' '选择: ' \
            '1) 添加出站' '2) 编辑出站' '3) 删除出站' \
            '4) 改绑定（仅中转出站）' '5) 改名（仅中转出站）' \
            '0) 返回' || return 0
        local answer="${MENU_CHOICE}"
        local name="" file="" new_name="" rename_err=""
        case "${answer}" in
            1)
                if prompt_one_outbound; then
                    menu_run cmd_add_outbound "${PROMPT_OB_NAME}" \
                        "${PROMPT_OB_FILE}"
                else
                    printf '已跳过添加出站。\n\n'
                fi
                ;;
            2|3|4|5)
                if [ "${#ob_names[@]}" -eq 0 ]; then
                    printf '还没有中转出站，先选 1 添加。\n\n'
                    continue
                fi
                # 选出站一律箭头选择（删除打勾多选），
                # 不再打字选出站（v2.8.18）。
                if [ "${answer}" = "3" ]; then
                    if prompt_outbound_multi \
                        '选择要删除的出站（勾选后逐个删除；空选回车返回）:'; then
                        for name in ${OUTBOUND_SELECT_NAMES}; do
                            menu_run cmd_remove_outbound "${name}"
                        done
                    fi
                    continue
                fi
                local ob_title=""
                case "${answer}" in
                    2) ob_title='选择要编辑的出站:' ;;
                    4) ob_title='选择要改绑定的出站:' ;;
                    5) ob_title='选择要改名的出站:' ;;
                esac
                prompt_outbound_select "${ob_title}" || continue
                name="${OUTBOUND_SELECT_NAME}"
                case "${answer}" in
                    2)
                        if prompt_one_outbound "${name}"; then
                            menu_run cmd_edit_outbound "${name}" "${PROMPT_OB_FILE}"
                        else
                            printf '已跳过编辑出站。\n\n'
                        fi ;;
                    4) menu_run cmd_set_binding "${name}" ;;
                    5)
                        # 新名不合法/重名提示重输，0/回车取消
                        while :; do
                            printf '新出站名（当前 %s，0 返回）: ' "${name}"
                            prompt_read new_name || { new_name=""; break; }
                            case "${new_name}" in ''|0) break ;; esac
                            if rename_err="$(outbound_rename_error "${name}" "${new_name}")"; then
                                menu_run cmd_rename_outbound "${name}" "${new_name}"
                                break
                            fi
                            printf '%s\n\n' "${rename_err}"
                        done ;;
                esac
                ;;
            0|'') return 0 ;;
            *) invalid_input '请输入 1-5。' ;;
        esac
    done
}

menu_modify() {
    while :; do
        if [ -f "${ENV_PATH}" ]; then
            read_env_file soft 2>/dev/null \
                || { log "状态文件已变化/版本不兼容，请退出后重新运行 singbox。"; return 0; }
        fi
        local choice="" answer=""
        menu_choose '修改:' '0' '返回' '选择: ' \
            '1) 增删协议' \
            '2) 出站管理（添加多条/编辑/删除/改绑定/改名）' \
            '3) 改主端口 / AnyTLS 端口' \
            '4) 改 CDN 回源端口 / 优选地址（CDN/Tunnel 共用）' \
            '5) 改 Reality 域名' \
            '6) 改伪装/CDN/Tunnel 名称或主域名' \
            '7) 更换 Cloudflare API Token' \
            '8) 重置凭据（含 CDN/Tunnel 秘密路径）' \
            '9) 改节点名前缀' \
            '10) WARP 域名分流（开关/改域名/重新注册）' \
            '11) Hy2 混淆类型（gecko / salamander / 关）' \
            '12) 切换 Reality 内层（VLESS+Vision / AnyTLS）' \
            '0) 返回' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) menu_add_remove_protocol ;;
            2) menu_outbounds || true ;;
            3)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    menu_choose '' '0' '返回' '选择: ' \
                        "1) 改主端口（当前 ${CFG_PORT}）" \
                        "2) 改 AnyTLS 端口（当前 ${CFG_ANYTLS_PORT:-未启用}）" \
                        '0) 返回' || break
                    answer="${MENU_CHOICE}"
                    case "${answer}" in 0|'') break ;; esac
                    if [ "${answer}" = "1" ]; then
                        printf '新主端口（0 返回）: '
                        prompt_read answer || continue
                        [ -n "${answer}" ] && [ "${answer}" != "0" ] \
                            && menu_run cmd_set_port "${answer}"
                    elif [ "${answer}" = "2" ]; then
                        printf '新 AnyTLS 端口（回车随机高位，可自定，0 返回）: '
                        prompt_read answer || continue
                        if [ "${answer}" != "0" ]; then
                            menu_run cmd_set_anytls_port "${answer:-random}"
                        fi
                    fi
                done
                ;;
            4)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    menu_choose '' '0' '返回' '选择: ' \
                        "1) 改回源端口（当前 ${CFG_CDN_ORIGIN_PORT:-未启用}）" \
                        "2) 改优选地址（当前 $(preferred_display)，域名/IP 可带端口）" \
                        '0) 返回' || break
                    answer="${MENU_CHOICE}"
                    case "${answer}" in 0|'') break ;; esac
                    if [ "${answer}" = "1" ]; then
                        printf '新回源端口（任意未占用，random 随机，0 返回）: '
                        prompt_read answer || continue
                        [ -n "${answer}" ] && [ "${answer}" != "0" ] \
                            && menu_run cmd_set_cdn_origin_port "${answer}"
                    elif [ "${answer}" = "2" ]; then
                        printf '新优选地址（当前 %s，域名/IP 可带 :端口，回车=默认 %s，0 返回）: ' \
                            "$(preferred_display)" "${DEFAULT_CDN_PREFERRED_DOMAIN}"
                        printf '填 IP 会先验 CDN 域名是否通（1034）；Tunnel 不受影响不用验。\n\n'
                        prompt_read answer || continue
                        answer="$(strip_outer_quotes "$(strip_all_whitespace "${answer}")")"
                        [ "${answer}" != "0" ] \
                            && menu_run cmd_set_cdn_preferred_domain "${answer}"
                    fi
                done
                ;;
            5)
                printf '新 Reality 域名（当前 %s，完整域名，0 返回）: ' "${CFG_REALITY_TARGET:-未启用}"
                prompt_read answer || continue
                [ -n "${answer}" ] && [ "${answer}" != "0" ] \
                    && menu_run cmd_set_reality_domain "${answer}"
                ;;
            6)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    menu_choose '改哪个？' '0' '返回' '选择: ' \
                        "1) camo（当前 ${CFG_CAMO_DOMAIN:-无}）" \
                        "2) cdn（当前 ${CFG_CDN_DOMAIN:-无}）" \
                        "3) tunnel（当前 ${CFG_TUNNEL_DOMAIN:-无}）" \
                        '0) 返回' || break
                    answer="${MENU_CHOICE}"
                    case "${answer}" in
                        1|camo) answer="camo" ;;
                        2|cdn) answer="cdn" ;;
                        3|tunnel) answer="tunnel" ;;
                        0|'') break ;;
                        *) printf '输入不合法。\n\n'; continue ;;
                    esac
                    local prefix="" zone="" default_prefix=""
                    if [ "${answer}" = "camo" ]; then
                        camo_prefix_sync_hint
                        [ -n "${CFG_CAMO_COMPANY:-}" ] \
                            && default_prefix="$(camo_company_prefix)"
                    elif [ "${answer}" = "tunnel" ]; then
                        default_prefix="$(random_tunnel_prefix "${CFG_TUNNEL_ZONE:-${CFG_ZONE}}")"
                    else
                        default_prefix="$(random_cdn_prefix "${CFG_ZONE}")"
                    fi
                    if [ -n "${default_prefix}" ]; then
                        if [ "${answer}" = "cdn" ] || [ "${answer}" = "tunnel" ]; then
                            printf '新前缀（只输前缀，回车=随机 %s，0 返回）: ' \
                                "${default_prefix}"
                        else
                            printf '新前缀（只输前缀，回车=%s，0 返回）: ' \
                                "${default_prefix}"
                        fi
                    else
                        printf '新前缀（只输前缀，0 返回）: '
                    fi
                    prompt_read prefix || continue
                    [ -n "${prefix}" ] || prefix="${default_prefix}"
                    [ -n "${prefix}" ] && [ "${prefix}" != "0" ] || continue
                    printf '新主域名（回车不换）: '
                    prompt_read zone || continue
                    menu_run cmd_set_domain "${answer}" "${prefix}" "${zone}"
                done
                ;;
            7) menu_run cmd_set_token ;;
            8)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    # 只列已启用协议（编号选择，少打字）+ 秘密路径
                    # （对应功能启用时）+ 全部重置；回车默认全部。
                    local reset_opts=() reset_proto reset_i
                    for reset_proto in ${PROTOCOL_FEATURES}; do
                        feature_enabled "${reset_proto}" \
                            && reset_opts+=("${reset_proto}")
                    done
                    feature_enabled cdn && reset_opts+=("cdn-path")
                    feature_enabled tunnel && reset_opts+=("tunnel-path")
                    reset_opts+=("all")
                    local reset_labels=()
                    for reset_i in "${!reset_opts[@]}"; do
                        if [ "${reset_opts[${reset_i}]}" = "all" ]; then
                            reset_labels+=("$((reset_i + 1))) all（全部重置，默认）")
                        else
                            reset_labels+=("$((reset_i + 1))) ${reset_opts[${reset_i}]}")
                        fi
                    done
                    reset_labels+=('0) 返回')
                    menu_choose \
                        '重置凭据（只换凭据，端口/域名/绑定/节点名不变；链接变化须重新导入）:' \
                        "${#reset_opts[@]}" '返回' \
                        "选择（回车=${#reset_opts[@]}）: " \
                        "${reset_labels[@]}" || break
                    answer="${MENU_CHOICE}"
                    [ -n "${answer}" ] || answer="${#reset_opts[@]}"
                    if [ "${answer}" = "0" ]; then
                        break
                    elif [ "${answer}" -ge 1 ] 2>/dev/null \
                        && [ "${answer}" -le "${#reset_opts[@]}" ]; then
                        menu_run cmd_reset_credentials \
                            "${reset_opts[$((10#${answer} - 1))]}"
                    else
                        invalid_input "$(printf '请选 1-%d 或 0。' "${#reset_opts[@]}")"
                    fi
                done
                ;;
            9) menu_set_node_name_prefix || true ;;
            10) menu_warp || true ;;
            11)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    if ! feature_enabled hy2; then
                        printf 'Hy2 未启用，先在增删协议里添加。\n\n'
                        break
                    fi
                    menu_choose "Hy2 混淆类型（当前 $(hy2_obfs_display)）:" \
                        '0' '返回' '选择: ' \
                        '1) gecko（客户端需 sing-box 1.14+ / mihomo 1.19.34+ / hysteria 2.9.2+，老客户端可能丢节点）' \
                        '2) salamander（兼容面最广）' '3) 关闭混淆' \
                        '0) 返回' || break
                    answer="${MENU_CHOICE}"
                    case "$(normalize_number "${answer}")" in
                        1) menu_run cmd_set_hy2_obfs gecko ;;
                        2) menu_run cmd_set_hy2_obfs salamander ;;
                        3) menu_run cmd_set_hy2_obfs off ;;
                        0|'') break ;;
                        *) invalid_input '请选 1/2/3/0。' ;;
                    esac
                done
                ;;
            12)
                # 子菜单循环：子输入取消回本子菜单，
                # 本子菜单选 0 才回修改菜单。只装 Reality
                # 也能切（原地切换，不走删重加）。
                while :; do
                    if [ -f "${ENV_PATH}" ]; then
                        read_env_file soft 2>/dev/null || break
                    fi
                    if ! feature_enabled reality; then
                        printf 'Reality 未启用，先在增删协议里添加。\n\n'
                        break
                    fi
                    menu_choose "Reality 内层（当前 $(reality_inner_display)；目标域名/密钥/绑定保留，只换内层凭据，链接须重新导入）:" \
                        '0' '返回' '选择: ' \
                        '1) VLESS+Vision' \
                        "2) AnyTLS（连接复用+填充；${REALITY_ANYTLS_CLIENT_NOTE}）" \
                        '0) 返回' || break
                    answer="${MENU_CHOICE}"
                    case "$(normalize_number "${answer}")" in
                        1) menu_run cmd_set_reality_inner vless ;;
                        2) menu_run cmd_set_reality_inner anytls ;;
                        0|'') break ;;
                        *) invalid_input '请选 1/2/0。' ;;
                    esac
                done
                ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
        [ -f "${ENV_PATH}" ] || return 0
        read_env_file soft 2>/dev/null || return 0
    done
}

menu_repair() {
    # 主菜单修复入口：编号确认后执行 repair（cmd_repair 自带
    # confirm，菜单层已确认故子 shell 内 ASSUME_YES=1 免二次
    # 确认）；完成后回主菜单。
    confirm_numbered "确认执行修复（repair）？将按保存状态重生成配置并短暂重启 sing-box/nginx 服务。" || return 0
    local saved_yes="${ASSUME_YES}"
    ASSUME_YES=1
    menu_run cmd_repair
    ASSUME_YES="${saved_yes}"
    return 0
}

menu_installed() {
    read_env_file
    # 每次运行 singbox 自动检查更新（交互终端才查；菜单里
    # 不再单设更新项）。脚本更新后退出，用新版重新运行。
    if [ -t 0 ]; then
        auto_check_updates || true
        [ "${SCRIPT_UPDATED}" -eq 1 ] && return 0
        [ -f "${ENV_PATH}" ] || return 0
        read_env_file soft 2>/dev/null || return 0
    fi
    while :; do
        # 空闲期间 DDNS/定时器可能已更新状态，每轮重读。
        if [ -f "${ENV_PATH}" ]; then
            read_env_file soft 2>/dev/null \
                || { log "状态文件已变化/版本不兼容，请退出后重新运行 singbox。"; return 0; }
        fi
        # 首页只留简短一行（版本+协议），完整状态汇总点
        # 「查看脚本设置/状态」再显示，不进菜单就刷一大段。
        local choice=""
        menu_choose \
            "singbox-lite ${SCRIPT_VERSION}，协议: $(protocols_display)" \
            '0' '退出' '选择: ' \
            '1) 查看现有节点' '2) 修改' '3) 卸载' \
            '4) 健康自检（doctor）' '5) 节点连通性自测' \
            '6) 查看日志' '7) 查看脚本设置/状态' \
            '8) 修复（repair）' '9) 检验优选 IP' '0) 退出' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) menu_show_nodes || true ;;
            2) menu_modify || true ;;
            3) menu_run cmd_uninstall
               # 卸载取消（选 0/确认 N）回到主菜单；真卸载完才退出
               [ -f "${ENV_PATH}" ] || return 0 ;;
            4) doctor_run || true ;;
            5) test_nodes_run || true ;;
            6) menu_logs || true ;;
            7) status_summary ;;
            8) menu_repair || true ;;
            9) cmd_check_preferred_ip || true ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
        [ -f "${ENV_PATH}" ] || return 0
        read_env_file soft 2>/dev/null || return 0
    done
}

menu_partial() {
    warn "检测到残缺安装（状态文件/二进制/服务缺一部分）。"
    while :; do
        local choice=""
        menu_choose '' '0' '退出' '选择: ' \
            '1) 修复（按保存状态补完）' \
            '2) 卸载清理（清干净后重新安装）' \
            '0) 退出' || return 0
        choice="${MENU_CHOICE}"
        case "${choice}" in
            1) menu_run cmd_repair
               is_installed && return 0 ;;
            2) menu_run cmd_uninstall
               has_partial_install || return 0 ;;
            0|'') return 0 ;;
            *) invalid_input '请重选。' ;;
        esac
    done
}

usage() {
    cat <<EOF
singbox-lite ${SCRIPT_VERSION}: 全二进制轻量版（sing-box，选 CDN/伪装站另加 nginx，选 Tunnel 另装 cloudflared）。安装先选协议、按最高档决定流程：一档免域名 Reality+SS2022；二档 CDN/Tunnel 需 Cloudflare 域名、不建伪装站；三档独立 AnyTLS/Hy2 需 Cloudflare 域名+伪装站。CDN/Tunnel 选了才建，不选不动。
中转出站可绑定任意条入站协议，也可不绑定仅存储。节点地址用本机 IPv4/IPv6（CDN/Tunnel 用优选域名；一档 IP 变化后需重新导入）。
仓库: ${REPO_URL}（安装后快捷命令: singbox）

用法:
  singbox                               交互菜单（三态判断；已安装第一项查看现有节点，运行后自动检查更新）
  ./install.sh install [--with reality,anytls,hy2,cdn,tunnel,ss2022] [--port 主端口]
                       [--reality-inner vless|anytls]
                       [--anytls-port 端口|random] [--cdn-origin-port 端口|random]
                       [--outbound name=file:reality,anytls]
                       [--node-name-prefix 前缀|none]
                       [--warp free|off --warp-domains 域名列表] [--yes]
                                        （--outbound 不写绑定 = 仅存储不绑定）
                                        安装（先选协议，默认全不选、至少选一个；
                                        二/三档才输 CF API，一档免域名；
                                        中转机同样全功能安装、任选协议作中转）
  ./install.sh --version                显示脚本版本（-V / version 同效，不需 root）
  ./install.sh show [links|yaml|outbound|all]
                                        查看节点（默认只链接；yaml/outbound/all 按需）
  ./install.sh status                   状态摘要（版本/协议/出站/端口/服务/证书，非交互）
  ./install.sh doctor                   健康自检（服务/端口/证书/DDNS/黄云/CDN回源暴露/Tunnel/时钟/伪装站/WARP/资源，只读；有 ✗ 退出码非零）
  ./install.sh test-nodes               节点连通性自测（本机逐个连接节点池，报出口 IP/耗时）
  ./install.sh logs [singbox|nginx|cloudflared|timers] [行数]
                                        查看最近日志（默认 singbox，50 行）
  ./install.sh repair [--yes]           按保存状态修复残缺安装
  ./install.sh ddns                     立即同步 Cloudflare DNS 记录（定时器同款；免域名模式只刷新公网 IP/配置）
  ./install.sh renew-cert               立即检查并续期证书（未临期跳过，定时器同款）
  ./install.sh check-update             统一检查脚本/sing-box/nginx/acme.sh 版本（启用 Tunnel 时另含 cloudflared；绕过自动检查 6 小时缓存强制实查并显示失败项；只读：不 apt-get update、不安装）
  ./install.sh update [--yes]           更新 sing-box（官方源校验）
  ./install.sh update --all [--yes]     更新全部可更新项（脚本/sing-box/nginx/acme.sh，启用 Tunnel 时另含 cloudflared）
  ./install.sh update-nginx [--yes]     更新 nginx（apt 只升级 nginx 与 stream 模块；
                                        当前功能不需要 nginx 时不更新系统 nginx；缺失/stream 缺失补装；
                                        脚本/sing-box/nginx/acme.sh/cloudflared 均拒绝降级）
  ./install.sh update-acme [--yes]      更新 acme.sh（官方 tag 下载，sha256 校验/记录；
                                        无证书功能时不更新；拒绝降级，失败恢复旧版）
  ./install.sh update-cloudflared [--yes] 更新 cloudflared（官方 release sha256 校验；未启用 Tunnel 时不更新；拒绝降级，失败恢复旧版）
  ./install.sh update-script [--yes]    更新脚本本身（${DEFAULT_UPDATE_URL}）
  ./install.sh uninstall [--yes] [--delete-dns] [--keep-cert|--full]
                                        默认普通卸载（保留证书备份）；--full 全量卸载连证书备份/acme 数据一起删；
                                        --delete-dns 按保留域名标记清 DNS/规则/SSL（旧版本禁用保留的域名仍有效），
                                        Token 失效时降级只清本地并列手动清理清单
  ./install.sh enable <功能> [--bind 出站名列表|none] [--anytls-port 端口|random]
                       [--reality-inner vless|anytls] [--yes]
                                        新加 AnyTLS 未给端口默认随机高位 ${RANDOM_PORT_MIN}-${RANDOM_PORT_MAX}；
                                        Reality 内层默认 vless，anytls 不是所有客户端都支持
                                        （Clash/mihomo、Anywhere 不支持；小火箭、misub、v2rayN 可正常导入）
  ./install.sh disable <功能>[,<功能>...] [--yes]
                                        真删除：配置/凭据/绑定/节点全清、无反悔（delete 同效）；
                                        可多选逗号分隔一次删多个，不能删光全部协议
  ./install.sh add-outbound <name> <文件|节点链接|裸格式代理> [--bind reality,anytls|all|none] [--yes]
                                        裸格式: IP:端口:用户:密码 / 用户:密码@IP:端口 / IP:端口
                                        （自动探测 socks5/http）；添加前真连测试出口 IP/地区，
                                        不通时交互询问仍添加/取消，非交互只提示不阻止
                                        新出站不带 --bind 时交互问绑定（回车不绑）、--yes 默认仅存储；覆盖已有不带 --bind 保留原绑定
  ./install.sh edit-outbound <name> <文件|节点链接> [--bind ...|none] [--yes]
                                        不带 --bind 保留原绑定；--bind none 清空
  ./install.sh set-binding <name> [reality,anytls|all|none] [--bind ...] [--yes]
                                        仅中转出站；none 清空绑定仅存储；不带绑定参数交互询问，
                                        非交互报错（不擅自清空）；删除协议即清其绑定；
                                        零绑定出站仅存储不进 sing-box 配置
                                        outbound JSON 含 detour/tls.insecure/*_path/私网 server/未知字段时
                                        须确认：交互逐项问，非交互 --yes 视为确认，无 --yes 拒绝
  ./install.sh list-outbounds
  ./install.sh rename-outbound <旧名> <新名> [--yes]
                                        仅中转出站；绑定与节点凭据保留，
                                        出站 tag/入站用户名/节点名同步新名；重名拒绝
  ./install.sh remove-outbound <name> [--yes]
  ./install.sh set-port <主端口> [--yes]
  ./install.sh set-anytls-port <端口|random> [--yes]
                                        改 AnyTLS 端口（random=随机高位；改后须重新导入，
                                        云安全组需放行新端口）
  ./install.sh set-hy2-obfs <gecko|salamander|off> [--yes]
                                        Hy2 混淆类型（新装默认 gecko，存量保持
                                        原类型不迁移；切换后链接变化须重新导入）
  ./install.sh set-cdn-origin-port <端口|random> [--yes]
  ./install.sh set-cdn-preferred-domain <域名/IP[:端口]> [--yes]   默认 ${DEFAULT_CDN_PREFERRED_DOMAIN}
  ./install.sh set-reality-domain <完整域名> [--yes]
  ./install.sh set-reality-inner <vless|anytls> [--yes]
                                        切换 Reality 内层（目标域名/密钥/short ID/绑定保留，
                                        只换内层凭据，链接变化须重新导入；只装 Reality 也能切；
                                        anytls 不是所有客户端都支持
                                        （Clash/mihomo、Anywhere 不支持；小火箭、misub、v2rayN 可正常导入））
  ./install.sh set-domain <camo|cdn|tunnel> <前缀> [主域名] [--yes]
  ./install.sh set-token [--yes]        更换 CF Token（验证通过才替换）
  ./install.sh reset-credentials [协议|cdn-path|tunnel-path|all] [出站名] [--yes]
                                        只换凭据（端口/域名/绑定/节点名不变），链接变化须重新导入、
                                        旧链接重启后立即失效；AnyTLS 填充随重置轮换
                                        带出站名只重置该出站凭据；不带才连带轮换共享密钥
                                        （Reality 密钥对/Hy2 混淆/SS2022 服务器 PSK）
  ./install.sh warp enable [--domains *.example.com,...] [--yes]
                                        启用 WARP（免费临时账号自动注册，傻瓜版唯一模式）
  ./install.sh warp disable [--yes]     关闭 WARP（凭据保留，卸载时删）
  ./install.sh warp set-domains <域名列表> [--yes]
  ./install.sh warp rebuild [--yes]    重新注册 WARP（别名 re-register；新密钥
                                        注册新临时账号；存量 Zero Trust/manual
                                        状态由此迁移为免费版；失败保留旧配置）
  ./install.sh warp status              WARP 开关/模式/域名数/就绪状态
  ./install.sh set-node-name-prefix [前缀|auto|none] [--yes]
                                        不给参数/none = 清空；auto = 按公网 IP
                                        自动生成国家-公司名首词前缀（如 SG-ZENIX）

非交互输入（环境变量优先，其次 .env）:
  CLOUDFLARE_TOKEN / ZONE_NAME / CAMO_ZONE_NAME（二/三档才需要，一档不落盘；伪装分主域名时另给 CAMO_ZONE_NAME）
  CAMO_PREFIX / CDN_PREFIX / TUNNEL_PREFIX（只输前缀；或 CAMO_DOMAIN/CDN_DOMAIN/TUNNEL_DOMAIN 完整域名；
                        CAMO_PREFIX 不给则默认伪装公司名首词小写；CDN/Tunnel 前缀不给则随机生成；
                        TUNNEL_ZONE_NAME 隧道主域名（默认同伪装/主域名）；TUNNEL_NAME 隧道名（默认国家+VPS公司名））
  FEATURES / SINGBOX_PORT / ANYTLS_PORT（未给或 random=随机高位 ${RANDOM_PORT_MIN}-${RANDOM_PORT_MAX}）/ CDN_ORIGIN_PORT / CDN_PREFERRED_DOMAIN
  REALITY_DOMAIN / REALITY_INNER（vless 默认/anytls）/ PUBLIC_IPV4 / PUBLIC_IPV6
  NODE_NAME_PREFIX（未给则安装时自动生成国家-公司名首词；none = 无前缀）
  SS_PORT / SS_ALLOW_IP / HY2_OBFS（默认 1）/ HY2_OBFS_TYPE（gecko 默认/salamander）/ ACME_EMAIL / FIREWALL_AUTO
  WARP_MODE（free|off，默认 off）/ WARP_DOMAINS
EOF
}


# ---------- 命令行解析（严格：单命令、参数按命令校验） ----------
CLI_SEEN_OPTS=" "
CLI_CMD_SEEN=""

cli_set_cmd() {
    # 只能指定一个命令：install --yes uninstall 这类写法以前会
    # 静默以后一个命令为准（实际执行卸载），现在直接报错。
    if [ -n "${CLI_CMD_SEEN}" ]; then
        die "只能指定一个命令：已指定 ${CLI_CMD_SEEN}，又收到 $1。运行 $0 --help 查看用法。"
    fi
    CLI_CMD_SEEN="$1"
}

cli_seen_opt() {
    # $1 参数名；$2=repeatable 时可重复（如 --outbound）。
    case "${CLI_SEEN_OPTS}" in
        *" $1 "*)
            [ "${2:-}" = "repeatable" ] \
                || die "参数 $1 重复指定。运行 $0 --help 查看用法。"
            ;;
        *) CLI_SEEN_OPTS="${CLI_SEEN_OPTS}$1 " ;;
    esac
}

cli_check_value() {
    # $1 参数名 $2 值 $3=allow-empty 时允许空值（--bind= / 前缀清空）。
    # 值以 -- 开头说明漏给了值（--with --yes 以前把 --yes 当功能名）。
    case "$2" in
        --*|-y|-h)
            die "参数 $1 缺少值：下一个参数 $2 是选项，不是 $1 的值。用法见 $0 --help。"
            ;;
        '')
            [ "${3:-}" = "allow-empty" ] \
                || die "参数 $1 的值不能为空。用法见 $0 --help。"
            ;;
    esac
}

cli_check_positional() {
    # $1 用法说明 $2 位置参数值：位置参数不能是选项样子。
    case "$2" in
        --*|-y|-h) die "用法: $1（收到选项 $2，位置参数缺失或顺序不对）" ;;
    esac
}

cli_validate_opts() {
    # $1 有效命令 $2 warp 子命令
    # 参数按命令校验：无关参数以前静默忽略，现在报错。
    local effective="$1" sub="${2:-}" allowed="" opt
    case "${effective}" in
        install)
            allowed=" --with --port --reality-inner --anytls-port --cdn-origin-port --node-name-prefix --outbound --warp --domains --warp-domains --firewall-auto --yes " ;;
        update) allowed=" --all --yes " ;;
        update-all|update-script|update-nginx|update-acme|update-cloudflared|repair) allowed=" --yes " ;;
        uninstall) allowed=" --yes --delete-dns --keep-cert --full " ;;
        enable) allowed=" --bind --anytls-port --cdn-origin-port --reality-inner --yes " ;;
        add-outbound|edit-outbound|set-binding) allowed=" --bind --yes " ;;
        disable|delete|remove-outbound|rename-outbound|set-port|set-anytls-port|\
        set-cdn-origin-port|set-cdn-preferred-domain|set-reality-domain|\
        set-reality-inner|set-hy2-obfs|set-domain|set-token|reset-credentials|set-node-name-prefix|check-preferred-ip)
            allowed=" --yes " ;;
        warp)
            case "${sub}" in
                enable|rebuild|re-register)
                    allowed=" --mode --domains --warp-domains --yes " ;;
                disable|set-domains) allowed=" --yes " ;;
                *) allowed=" " ;;
            esac
            ;;
        show|status|doctor|test-nodes|logs|list-outbounds|check-update|\
        ddns|renew-cert|help|version)
            allowed=" " ;;
        *) allowed=" " ;;
    esac
    for opt in ${CLI_SEEN_OPTS}; do
        case "${allowed}" in
            *" ${opt} "*) ;;
            *) die "参数 ${opt} 不适用于命令 ${effective}。运行 $0 --help 查看用法。" ;;
        esac
    done
}

main() {
    validate_env_overrides
    # 内部命令：脚本更新后由旧进程调新脚本子进程做状态迁移。
    # 不取运行锁（父进程持有），且须带 SINGBOX_LITE_MIGRATE=1，
    # 不出现在 usage 里。
    if [ "${1:-}" = "__migrate-state" ]; then
        [ "${SINGBOX_LITE_MIGRATE:-0}" = "1" ] \
            || die "内部命令，请勿直接运行。"
        require_root
        migrate_state
        return 0
    fi
    local cmd="" cmd_arg="" cmd_arg2="" cmd_arg3="" lock_rc=0
    CLI_SEEN_OPTS=" "
    CLI_CMD_SEEN=""
    while [ $# -gt 0 ]; do
        case "$1" in
            install|update|update-all|update-script|update-nginx|update-acme|update-cloudflared|check-update|uninstall|list-outbounds|ddns|renew-cert|repair|status|doctor|test-nodes)
                cli_set_cmd "$1"
                cmd="$1" ;;
            show)
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi ;;
            add-outbound|edit-outbound)
                cli_set_cmd "$1"
                cmd="$1"; shift
                [ $# -ge 2 ] || die "用法: $0 ${cmd} <name> <outbound.json> [--bind reality,anytls|all|none]"
                cli_check_positional "$0 ${cmd} <name> <outbound.json>" "$1"
                cli_check_positional "$0 ${cmd} <name> <outbound.json>" "$2"
                cmd_arg="$1"; cmd_arg2="$2"; shift ;;
            rename-outbound)
                cli_set_cmd "$1"
                cmd="$1"; shift
                [ $# -ge 2 ] || die "用法: $0 rename-outbound <旧名> <新名> [--yes]"
                cli_check_positional "$0 rename-outbound <旧名> <新名>" "$1"
                cli_check_positional "$0 rename-outbound <旧名> <新名>" "$2"
                cmd_arg="$1"; cmd_arg2="$2"; shift ;;
            set-binding)
                cli_set_cmd "$1"
                cmd="$1"; shift
                [ $# -ge 1 ] || die "用法: $0 set-binding <name> <reality,anytls|all|none>"
                cli_check_positional "$0 set-binding <name> <绑定>" "$1"
                cmd_arg="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) cmd_arg2="$2"; shift ;; esac
                fi ;;
            set-domain)
                cli_set_cmd "$1"
                cmd="$1"; shift
                [ $# -ge 2 ] || die "用法: $0 set-domain <camo|cdn|tunnel> <前缀> [主域名]"
                cli_check_positional "$0 set-domain <camo|cdn|tunnel> <前缀>" "$1"
                cli_check_positional "$0 set-domain <camo|cdn|tunnel> <前缀>" "$2"
                cmd_arg="$1"; cmd_arg2="$2"; shift
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) cmd_arg3="$2"; shift ;; esac
                fi ;;
            reset-credentials)
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                fi ;;
            remove-outbound|enable|disable|delete|set-port|set-anytls-port|set-cdn-origin-port|\
            set-cdn-preferred-domain|set-reality-domain|set-reality-inner|set-hy2-obfs)
                cli_set_cmd "$1"
                cmd="$1"; shift
                [ $# -gt 0 ] || die "用法: $0 ${cmd} <参数>"
                cli_check_positional "$0 ${cmd} <参数>" "$1"
                cmd_arg="$1" ;;
            check-preferred-ip)
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi ;;
            set-node-name-prefix)
                # 参数可选：不给 = 清空前缀
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi ;;
            set-token) cli_set_cmd "$1"; cmd="$1" ;;
            logs)
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg="$1" ;; esac
                fi
                if [ $# -ge 2 ]; then
                    case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                fi ;;
            warp)
                cli_set_cmd "$1"
                cmd="$1"
                if [ $# -ge 2 ]; then
                    case "$2" in
                        [Ee][Nn][Aa][Bb][Ll][Ee]|[Dd][Ii][Ss][Aa][Bb][Ll][Ee]|[Ss][Tt][Aa][Tt][Uu][Ss]|[Rr][Ee][Bb][Uu][Ii][Ll][Dd]|[Rr][Ee]-[Rr][Ee][Gg][Ii][Ss][Tt][Ee][Rr])
                            shift; cmd_arg="$(printf '%s' "$1" | tr 'A-Z' 'a-z')" ;;
                        [Ss][Ee][Tt]-[Dd][Oo][Mm][Aa][Ii][Nn][Ss])
                            shift; cmd_arg="set-domains"
                            if [ $# -ge 2 ]; then
                                case "$2" in --*) ;; *) shift; cmd_arg2="$1" ;; esac
                            fi ;;
                        --*) cmd_arg="status" ;;
                        *) die "用法: $0 warp enable|disable|set-domains|status|rebuild|re-register（见 $0 --help）" ;;
                    esac
                else
                    cmd_arg="status"
                fi ;;
            --with) cli_seen_opt --with; shift
                [ $# -gt 0 ] || die "用法: --with reality,anytls,hy2,cdn,tunnel,ss2022"
                cli_check_value --with "$1"; WITH_FEATURES="$1" ;;
            --with=*) cli_seen_opt --with
                cli_check_value --with "${1#--with=}"
                WITH_FEATURES="${1#--with=}" ;;
            --port) cli_seen_opt --port; shift
                [ $# -gt 0 ] || die "用法: --port <端口>"
                cli_check_value --port "$1"; CLI_PORT="$1" ;;
            --port=*) cli_seen_opt --port
                cli_check_value --port "${1#--port=}"
                CLI_PORT="${1#--port=}" ;;
            --reality-inner) cli_seen_opt --reality-inner; shift
                [ $# -gt 0 ] || die "用法: --reality-inner vless|anytls"
                cli_check_value --reality-inner "$1"; CLI_REALITY_INNER="$1" ;;
            --reality-inner=*) cli_seen_opt --reality-inner
                cli_check_value --reality-inner "${1#--reality-inner=}"
                CLI_REALITY_INNER="${1#--reality-inner=}" ;;
            --anytls-port) cli_seen_opt --anytls-port; shift
                [ $# -gt 0 ] || die "用法: --anytls-port <端口>"
                cli_check_value --anytls-port "$1"; CLI_ANYTLS_PORT="$1" ;;
            --anytls-port=*) cli_seen_opt --anytls-port
                cli_check_value --anytls-port "${1#--anytls-port=}"
                CLI_ANYTLS_PORT="${1#--anytls-port=}" ;;
            --node-name-prefix) cli_seen_opt --node-name-prefix; shift
                [ $# -gt 0 ] || die "用法: --node-name-prefix <前缀|none>"
                cli_check_value --node-name-prefix "$1" allow-empty
                CLI_NODE_NAME_PREFIX="$1"; CLI_NODE_NAME_PREFIX_SET=1 ;;
            --node-name-prefix=*) cli_seen_opt --node-name-prefix
                cli_check_value --node-name-prefix "${1#--node-name-prefix=}" allow-empty
                CLI_NODE_NAME_PREFIX="${1#--node-name-prefix=}"
                CLI_NODE_NAME_PREFIX_SET=1 ;;
            --cdn-origin-port) cli_seen_opt --cdn-origin-port; shift
                [ $# -gt 0 ] || die "用法: --cdn-origin-port <端口|random>"
                cli_check_value --cdn-origin-port "$1"
                CLI_CDN_ORIGIN_PORT="$1" ;;
            --cdn-origin-port=*) cli_seen_opt --cdn-origin-port
                cli_check_value --cdn-origin-port "${1#--cdn-origin-port=}"
                CLI_CDN_ORIGIN_PORT="${1#--cdn-origin-port=}" ;;
            --bind) cli_seen_opt --bind; shift
                [ $# -gt 0 ] || die "用法: --bind reality,anytls|all|none"
                cli_check_value --bind "$1" allow-empty
                CLI_BIND_FEATURES="$1"; CLI_BIND_SET=1 ;;
            --bind=*) cli_seen_opt --bind
                cli_check_value --bind "${1#--bind=}" allow-empty
                CLI_BIND_FEATURES="${1#--bind=}"; CLI_BIND_SET=1 ;;
            --outbound) cli_seen_opt --outbound repeatable; shift
                [ $# -gt 0 ] || die "用法: --outbound name=file:reality,anytls"
                cli_check_value --outbound "$1"
                CLI_OUTBOUND_SPECS+=("$1") ;;
            --outbound=*) cli_seen_opt --outbound repeatable
                cli_check_value --outbound "${1#--outbound=}"
                CLI_OUTBOUND_SPECS+=("${1#--outbound=}") ;;
            --warp) cli_seen_opt --warp; shift
                [ $# -gt 0 ] || die "用法: --warp free|off"
                cli_check_value --warp "$1"; CLI_WARP_MODE="$1" ;;
            --warp=*) cli_seen_opt --warp
                cli_check_value --warp "${1#--warp=}"
                CLI_WARP_MODE="${1#--warp=}" ;;
            --mode) cli_seen_opt --mode; shift
                [ $# -gt 0 ] || die "用法: --mode free"
                cli_check_value --mode "$1"; CLI_WARP_MODE="$1" ;;
            --mode=*) cli_seen_opt --mode
                cli_check_value --mode "${1#--mode=}"
                CLI_WARP_MODE="${1#--mode=}" ;;
            --domains|--warp-domains) cli_seen_opt "$1"; local opt_name="$1"; shift
                [ $# -gt 0 ] || die "用法: --domains '*.example.com,example.org'"
                cli_check_value "${opt_name}" "$1"; CLI_WARP_DOMAINS="$1" ;;
            --domains=*) cli_seen_opt --domains
                cli_check_value --domains "${1#--domains=}"
                CLI_WARP_DOMAINS="${1#--domains=}" ;;
            --warp-domains=*) cli_seen_opt --warp-domains
                cli_check_value --warp-domains "${1#--warp-domains=}"
                CLI_WARP_DOMAINS="${1#--warp-domains=}" ;;

            --firewall-auto) cli_seen_opt --firewall-auto; FIREWALL_AUTO_CLI=1 ;;
            --yes|-y) cli_seen_opt --yes repeatable; ASSUME_YES=1 ;;
            --all) cli_seen_opt --all; UPDATE_ALL=1 ;;
            --delete-dns) cli_seen_opt --delete-dns; DELETE_DNS=1 ;;
            --keep-cert) cli_seen_opt --keep-cert; KEEP_CERT=1 ;;
            --full) cli_seen_opt --full; UNINSTALL_FULL=1 ;;
            -h|--help|help) cli_set_cmd help; cmd="help" ;;
            -V|--version|version) cli_set_cmd version; cmd="version" ;;
            *) die "未知参数: $1。运行 $0 --help 查看用法。" ;;
        esac
        shift
    done

    # 无命令带动作参数（--yes/--full/--with 等）以前会进菜单并
    # 自动确认，现在拒绝：交互菜单请不带任何参数运行。
    if [ -z "${cmd}" ] && [ "${CLI_SEEN_OPTS}" != " " ]; then
        die "未指定命令时不能带参数:${CLI_SEEN_OPTS}。交互菜单请不带参数运行；动作命令如: $0 install --with reality,anytls --yes。$0 --help 查看用法。"
    fi
    if [ -n "${cmd}" ]; then
        cli_validate_opts "${cmd}" "${cmd_arg}"
    fi
    if [ "${cmd}" = "help" ]; then
        usage
        return 0
    fi
    if [ "${cmd}" = "version" ]; then
        printf 'singbox-lite %s\n' "${SCRIPT_VERSION}"
        return 0
    fi
    # 启动清理上次被 kill -9 等留下的凭据临时残留
    # （help/version 纯输出不做副作用，跳过）。
    cleanup_stale_secret_tmpdirs
    cleanup_stale_tmpdirs

    # 无命令：交互三态菜单（非交互终端则报具体用法）
    if [ -z "${cmd}" ]; then
        if [ ! -t 0 ]; then
            die "非交互运行请指定命令与参数，如: $0 install --with reality,anytls --yes（缺参数会逐项报错）。$0 --help 查看用法。"
        fi
        require_root
        install_traps
        MENU_MODE=1
        # 菜单空闲不持运行锁（不挡 DDNS/续期定时器），
        # menu_run/自动更新检查动作时取锁；未安装直接进安装
        # 流程属动作，全程持锁。
        printf '\n'
        case "$(install_state)" in
            installed) menu_installed ;;
            partial) menu_partial ;;
            none) acquire_lock; cmd_install ;;
        esac
        return 0
    fi

    if [ "${UNINSTALL_FULL}" -eq 1 ] && [ "${KEEP_CERT}" -eq 1 ]; then
        die "--full（全量卸载删证书）与 --keep-cert（保留证书）冲突，只能选一个。"
    fi
    if [ "${UNINSTALL_FULL}" -eq 1 ] && [ "${cmd}" != "uninstall" ]; then
        die "--full 只用于 uninstall 命令。"
    fi
    install_traps
    # 写命令先 require_root 再 acquire_lock：非 root 时给统一
    # 权限提示，而不是在加锁阶段报 Permission denied。只读
    # 命令不取锁、不在此拦 root（--version/help 已在前面返回；
    # show/status/doctor 等读凭据状态的命令在函数内仍有
    # require_root，提示同样统一）。
    case "${cmd}" in
        show|list-outbounds|status|doctor|test-nodes|logs|check-update) ;;
        warp)
            if [ "${cmd_arg}" != "status" ]; then
                require_root; acquire_lock
            fi ;;
        repair)
            require_root
            # 更新后自动 repair 的子进程：父进程（更新流程）已
            # 持运行锁，带标记时不再取锁，避免等锁超时。
            [ "${SINGBOX_LITE_PARENT_LOCK:-0}" = "1" ] || acquire_lock
            ;;
        ddns|renew-cert)
            # 定时器入口：撞上安装/修改持锁时跳过本轮、正常
            # 退出（下个周期自动重试），不记 systemd failed。
            require_root
            acquire_lock skip || lock_rc=$?
            [ "${lock_rc}" -eq 2 ] && return 0
            [ "${lock_rc}" -eq 0 ] || return "${lock_rc}"
            ;;
        *) require_root; acquire_lock ;;
    esac
    case "${cmd}" in
        install) cmd_install ;;
        update)
            if [ "${UPDATE_ALL}" -eq 1 ]; then cmd_update_all; else cmd_update_singbox; update_cache_clear; fi ;;
        update-all) cmd_update_all ;;
        update-script) cmd_update_script; update_cache_clear ;;
        update-nginx) cmd_update_nginx; update_cache_clear ;;
        update-acme) cmd_update_acme; update_cache_clear ;;
        update-cloudflared) cmd_update_cloudflared; update_cache_clear ;;
        check-update) cmd_check_update ;;
        uninstall) cmd_uninstall ;;
        repair) cmd_repair ;;
        show) cmd_show "${cmd_arg}" ;;
        status) cmd_status ;;
        doctor) cmd_doctor ;;
        test-nodes) cmd_test_nodes ;;
        logs) cmd_logs "${cmd_arg:-singbox}" "${cmd_arg2:-50}" ;;
        enable) cmd_enable "${cmd_arg}" ;;
        disable|delete) cmd_disable "${cmd_arg}" ;;
        add-outbound) cmd_add_outbound "${cmd_arg}" "${cmd_arg2}" ;;
        edit-outbound) cmd_edit_outbound "${cmd_arg}" "${cmd_arg2}" ;;
        set-binding)
            if [ -n "${cmd_arg2}" ]; then
                cmd_set_binding "${cmd_arg}" "${cmd_arg2}"
            else
                cmd_set_binding "${cmd_arg}"
            fi ;;
        list-outbounds) cmd_list_outbounds ;;
        rename-outbound) cmd_rename_outbound "${cmd_arg}" "${cmd_arg2}" ;;
        remove-outbound) cmd_remove_outbound "${cmd_arg}" ;;
        set-port) cmd_set_port "${cmd_arg}" ;;
        set-anytls-port) cmd_set_anytls_port "${cmd_arg}" ;;
        set-hy2-obfs) cmd_set_hy2_obfs "${cmd_arg}" ;;
        set-cdn-origin-port) cmd_set_cdn_origin_port "${cmd_arg}" ;;
        set-cdn-preferred-domain) cmd_set_cdn_preferred_domain "${cmd_arg}" ;;
        check-preferred-ip) cmd_check_preferred_ip "${cmd_arg}" ;;
        set-reality-domain) cmd_set_reality_domain "${cmd_arg}" ;;
        set-reality-inner) cmd_set_reality_inner "${cmd_arg}" ;;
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
