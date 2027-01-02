# singbox-lite

轻量二进制部署脚本：sing-box 为主，选 CDN/伪装站另加 nginx，选 Tunnel 另装 cloudflared；需要域名时配合 Cloudflare API 做 DNS、DDNS 与 ACME DNS-01 证书。中转出站绑定入站才生成节点，不绑只存储。

- 仓库：<https://github.com/ahua80-arch/singbox>，当前版本 v3.3.13（稳定版）
- Debian / Ubuntu + systemd、amd64 / arm64、root。**按协议分三档**（混合勾选按最高档，中转机同样全功能安装）：

  | 档 | 协议 | 域名/伪装站 |
  |---|---|---|
  | 一档 免域名 | Reality、SS2022 | 不输 CF API、不建伪装站、不装 nginx，Reality 直听主端口 |
  | 二档 域名无伪装站 | CDN、Tunnel | 需 Cloudflare 域名，不建伪装站 |
  | 三档 域名+伪装站 | 独立 AnyTLS、Hysteria2 | 需 Cloudflare 域名并建伪装站（SNI/证书载体） |

- 不用 Docker、不带面板，快捷命令 `singbox` 管理。已有二进制 nginx 可共用（需 stream），有 Docker nginx 的机器不建议用。
- 要么安装、要么卸载：没有备份/恢复、订阅、流量统计、多用户、二维码、BBR。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh)
```

1. 先选协议：多选、**默认全不选**、至少选一个，按最高档决定后续流程。各阶段输 `0` 或 Ctrl-D 取消。
2. 一档（Reality/SS2022）不问域名直接装，节点链接用本机 IP，**IP 变化后需重新导入**。二/三档输 Cloudflare API Token（隐藏输入），无效或无可用域名直接提示无法继续；三档再建伪装站 + nginx（有可用证书备份时自动设置域名/公司名、同步 DNS、复用证书；无备份时定公司名与伪装域名，前缀默认公司名首词小写，并选主域名）。
3. 选 CDN 才建 CDN 域名+证书（证书只含 CDN 域名），选 Tunnel 才建隧道，不选不建。只有伪装、CDN、Tunnel 三个子域名，没有节点域名。
4. Reality 域名完整输入，内层可选 VLESS+Vision（默认）或 AnyTLS（连接复用+填充；不是所有客户端都支持，Clash/mihomo、Anywhere 不支持，小火箭、misub、v2rayN 可正常导入）；AnyTLS 端口默认随机高位（20000–59999），回车即用，可自定或输 `random` 重抽；Hy2 混淆默认 gecko，可选 salamander 或关闭。
5. 节点名前缀默认自动「国旗+国家-公司首词」（如 `🇸🇬 SG-ZENIX`），可自定义或无前缀；再问自定义出站与 WARP（默认关），确认后执行，失败自动回滚。装完直接进入查看节点。

## 菜单与常用命令

运行 `singbox`：查看节点 / 修改 / 卸载 / 健康自检（doctor）/ 节点连通性自测 / 查看日志 / 查看脚本设置/状态 / 修复（repair）。

- 查看节点按 IPv4 / IPv6 / CDN / Tunnel 分组；`singbox show yaml` 出 Clash YAML，`show all` 出全量。
- 修改：增删协议（可多选，不能删光；伪装站不是协议）、出站管理、改端口/域名/前缀/凭据、Hy2 混淆、切换 Reality 内层、换 Token、WARP。后加协议自动升档（免域名加 CDN/Tunnel 时才要求 CF API 并建 nginx，Reality 退到 nginx 后但链接不变；加 AnyTLS/Hy2 时才建伪装站），删协议不反向迁移、伪装站/nginx/证书保留。改 AnyTLS 端口、Hy2 混淆或 Reality 内层后须重新导入节点。
- `doctor` 只读自检不报假警报；`test-nodes` 实连报出口 IP；`logs`/`status`/`repair` 看日志、状态、按保存状态修复。存量 Tunnel 升级后运行一次 `singbox repair` 同步 ingress 分流。
- 选择均为上下键：多选打勾（空格勾选、`a` 全选），单选与确认回车选定，数字键/`y`/`n` 直达，`q` 返回。
- 菜单不设更新项：每次运行自动检查更新（脚本/sing-box/nginx/acme.sh，Tunnel 另含 cloudflared），缓存 6 小时，有更新才打勾多选，失败静默；`singbox check-update` 强制实查。需要 repair 才生效的版本，更新后会询问是否立即 repair；节点不能使用时先 `singbox repair` 再重新导入。

## 协议与端口

| 协议 | 说明 | 对外端口 |
|---|---|---|
| Reality | 内层 VLESS+Vision（默认）或 AnyTLS，域名用户自备 | 主端口 TCP（默认 443） |
| AnyTLS | 伪装域名正规证书，填充每台随机 | AnyTLS 端口 TCP（默认随机 20000–59999） |
| Hysteria2 | UDP，混淆默认 gecko，masquerade 伪装站 | 主端口同号 UDP（默认 443） |
| CDN | VLESS + WS + TLS，经橙云回源 | 客户端 443 |
| Tunnel | VLESS + WS，经 Cloudflare Tunnel | 客户端 443，本机无对外端口 |
| SS2022 | 入口或中转入站 | 随机 20000–59999 |
| 伪装站 | 公司内部门户页，每台随机身份（三档才建） | 主端口 TCP（SNI 分流） |

一档无 nginx，Reality 入站直听主端口。装了 CDN 或伪装站时主端口（默认 443）由 nginx SNI 分流：Reality 域名进 Reality，CDN 域名只有秘密 WS 路径进 sing-box、其余返回伪装站（无伪装站时 404），伪装 SNI 进伪装站，未知/无 SNI 有伪装站时进伪装站、无伪装站时黑洞拒绝；有伪装站时 80 跳转伪装站。Tunnel 秘密路径进 WS、其余有伪装站回伪装站、无伪装站 404。端口被占拒绝、不强占。主端口 443 时伪装/CDN 橙云、Zone SSL 设 Full (Strict)（卸载可恢复）；自定义主端口伪装域名翻灰云。存量 AnyTLS 端口不迁移，改端口后须重新导入、云安全组放行新端口。

**NAT 机**：分两种。网卡只有私网地址（10/172.16/192.168 段）、公网 IPv4 经 1:1 NAT 映射直达的（AWS EIP 类），脚本探测到就直接用作公网 IPv4，不用手动输入。网卡是 100.64 段、公网 IPv4 为商家共享出口的（IPv6 独享 + IPv4 共享），脚本按共享 NAT 处理：不建 A 记录、不生成 IPv4 节点，伪装/CDN 域名只建 AAAA，Cloudflare 橙云回源走 IPv6；直连节点只有 IPv6 链接（客户端须有 IPv6），Tunnel 不受影响、照常可用。DDNS 同口径，不会把 A 记录补回来。两种都探测不到时安装会提示手动输入，探测到的出口 IPv4 作默认值、回车即用。

## 为抗封锁所做的设计

只降低被识别与封锁的概率，不保证不被封，不做假防护。

- **Reality 为主力**：目标用第三方大站，Vision + chrome 指纹。内层默认 VLESS+Vision；可选 AnyTLS 内层（连接复用+填充，节点名标 AnyTLS-Reality），但不是所有客户端都支持：小火箭、misub、v2rayN 可正常导入，Clash/mihomo 明确不支持（YAML 省略该节点）、Anywhere 不支持。切换内层在修改菜单原地切换（只装 Reality 也能切）：目标域名、密钥、short ID、出站绑定保留，只换内层凭据，链接变化须重新导入、旧链接失效。**目标域名绝不能偷自己的域名，也不要用套了 CDN 的域名**：伪装/CDN 域名是黄云、公开可达且证书在 CT 日志可见，偷自己等于把自有域名与节点公开绑定，易被扫描并被当 ProxyIP 盗刷流量。目标能否用由用户导入实测。
- **伪装站按需建**：只在三档（独立 AnyTLS/Hy2 需要 SNI/证书载体）才建；只用 Reality/SS2022 免域名，只用 CDN/Tunnel 不建伪装站——这两条路本身抗封锁强，不需要伪装站。伪装站是黄云 + 真证书的公司内部门户页，域名、证书、站内身份一致；文案/配色/登录接口/结构每台随机生成并沿用。登录框不收集凭据。
- **AnyTLS 为备用**：随机高位端口，SNI/证书用伪装域名，padding 每台随机。官方入站无 fallback，认证失败直接断开，nginx SNI 前置也挡不住带正确 SNI 的主动探测，抗探测以 Reality 为主力。
- **Reality 不通先对照排查**：Reality 节点不通不一定是 VPS 问题，可能是目标域名失效。同时装独立 AnyTLS 时用它对照（连 IP 字面量、SNI 只作证书校验，伪装域名 DNS 失效不影响）：独立 AnyTLS 通而 Reality 不通，优先怀疑目标域名失效或 443 被针对；两者都不通才是 VPS/IP/商家网络问题。
- **Hysteria2**：UDP 443，默认 gecko 混淆（分片大小每台随机），可换 salamander 或关闭，masquerade 指向伪装站。gecko 需客户端 sing-box 1.14+ / mihomo 1.19.34+ / hysteria 2.9.2+，v2rayNG 旧版（如 2.3.15）可能握手失败，可换客户端或改 salamander。
- **CDN / Tunnel 备用，二选一优先 Tunnel**：客户端连优选地址（默认域名 `cf.090227.xyz:443`，可改域名/IP 与端口，修改菜单或空白回车恢复默认），靠秘密 WS 路径 + UUID，根路径等其余路径有伪装站回伪装站、无伪装站 404。CDN 性能好只是理论上：实际优选 IP 经常被 Cloudflare error 1034 限制（分段授权，部分 IP 段对普通橙云域名返回 403），就优选 IP 而言不如 Tunnel——Tunnel 优选不受 1034 限制，且 cloudflared 主动外连、不暴露回源端口，IP 被封仍有路。CDN 保留作不想装 cloudflared 时的备选。两者代价都是多一跳延迟，且只有 TCP，UDP/游戏仍靠直连协议。
- **优选 IP 检验**：填优选 IP 时脚本自动拿 CDN 域名验一遍 1034，不通会提示改用默认域名或执意使用；主菜单「检验优选 IP」可单独验（`IP` 或 `IP:端口`）。检验只判通不通，延迟好坏仍以本地测速为准。
- **证书与 DDNS**：二/三档才有。ACME DNS-01 自动签发续期、30 天内不过期复用（CDN 无伪装站时证书只含 CDN 域名）；改域名/删协议自动清旧 acme 注册并刷新证书备份，不堆残留；DDNS 跟随公网 IP 更新记录。一档无证书/DDNS，IP 变化后重新导入链接。

## 出站与 WARP

- 中转可多条、可绑任意入站或零绑定只存储，解绑保留凭据。添加可输节点链接、裸格式代理（`IP:端口:用户:密码` 等，自动探测 socks5/http）或 outbound JSON；添加前真连测试并显示出口 IP/地区，不通时询问仍添加/取消。危险字段须确认，内网/保留地址拦截。已存中转可在出站管理改名。
- 节点地址用本机 IP、SNI/Host 为域名，CDN/Tunnel 用优选地址；IP 变化后直连链接须重新导入。
- WARP 域名分流可选、默认关：`direct` 访问指定域名走免费临时账号，中转命中仍走中转。注册失败不阻断，凭据 0600 不回显。

## Cloudflare Token 权限

一档免域名不需要 Token。二/三档在 Permissions 里逐项添加，英文界面照英文列搜索；Zone Resources 选 Include → All zones 或只含要用的域名，Tunnel 另需 Account Resources 包含该账户。

| 类别 | 英文选择 | 中文对照 | 用途 |
|---|---|---|---|
| 必需 | Zone → Zone → Read | 区域 → 区域 → 读取 | 列域名 |
| 必需 | Zone → DNS → Edit | 区域 → DNS → 编辑 | 建/删记录、DDNS、证书 DNS-01 |
| Tunnel | Account → Cloudflare Tunnel → Edit | 账户 → Cloudflare Tunnel → 编辑 | 建/删隧道、ingress、取 token |
| CDN | Zone → Origin Rules → Read | 区域 → 源站规则 → 读取 | 读回源规则 |
| CDN | Zone → Origin Rules → Edit | 区域 → 源站规则 → 编辑 | 改回源端口 |
| 可选 | Zone → Zone Settings → Read + Edit | 区域 → 区域设置 → 读取 + 编辑 | 自动设 SSL Full (Strict) |
| 可选 | Zone → Cache Rules → Read + Edit | 区域 → 缓存规则 → 读取 + 编辑 | CDN 秘密路径绕缓存 |

必需权限缺哪个明确指出；可选权限无法无副作用验证时不提示。域名 DNS 冲突时：指向本机直接用，指向别处可选改名、覆盖确认或取消。

## 修改、卸载与证书

- 增删协议真增删：删除清配置/凭据/绑定/节点、无反悔，重加全新凭据须重新导入。删 AnyTLS/Hy2 不连带伪装站/证书；删 CDN 同步删域名 DNS 与规则，证书保留复用。
- 重置凭据选单个已启用协议或全部，只换凭据（AnyTLS 填充一并轮换），旧链接重启后失效。
- 改域名先建新 DNS/证书并确认生效才删旧数据，失败回滚；每次修改失败自动回滚。
- 卸载两种：普通（有证书时保留证书备份到 `/root/singbox-lite-cert-backup/`，重装同域名复用）与全量（连证书/acme 一起删）。可选删 DNS/规则、恢复 Zone SSL；不删系统 nginx 包。免域名模式无证书/Token 可保留，卸载只清本机。
- DDNS：定时器每 5 分钟（二/三档）检查一次公网 IP，变化时自动更新伪装/CDN 的 A/AAAA；直连链接 IP 变后等一个周期再重新导入，CDN/Tunnel 不受影响。续期定时器自动运行，撞锁本轮跳过。一档无定时器，IP 变化后重新导入链接。

## 安全说明

- ufw/firewalld 运行时询问自动放行（只删脚本自己的规则）；云安全组按所选协议手动放行：Reality/伪装站/CDN 主端口 TCP、AnyTLS TCP、Hy2 UDP、CDN 回源 TCP、SS2022 TCP+UDP；Tunnel 无对外端口。
- Token/凭据只存本机 0600，不回显、不进日志/argv；sing-box 低权限运行，unit 带 systemd 沙箱，CDN 秘密路径不落访问日志。
- 端口劫持清理：旧 Docker 等残留的 DNAT/REDIRECT 规则会把 80/主端口流量转发到已不存在的容器，监听看似正常、节点却不通。安装与 repair 时自动清理指向已死服务的残留规则（含 Docker 残留链与 rules.v4 同步清理、原文件备份），指向活服务的转发先询问是否由脚本接管；doctor 只报告不删。老安装更新后跑一次 repair 即可。
