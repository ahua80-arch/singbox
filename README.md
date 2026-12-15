# singbox-lite

轻量二进制部署脚本：sing-box + nginx（选 Tunnel 另装 cloudflared），
配合 Cloudflare API 做 DNS、DDNS、Origin Rule 与 ACME DNS-01 证书。
一台入口机可同时跑多个协议；`direct` 始终绑全部协议，中转出站
绑定了入站才生成对应节点，不绑只存储。

本项目主要由 Muse AI 协助设计、编写与测试，需求与取舍由作者决定。

- 仓库：<https://github.com/ahua80-arch/singbox>，当前版本 v2.8.12（稳定版）
- 支持 Debian / Ubuntu + systemd、amd64 / arm64，需要 root；
  **必须有 Cloudflare 托管域名**，无域名无法使用，也没有无域名
  中转入口；中转机同样全功能安装、任选协议作中转。
- 不使用 Docker、不带面板，装好后用快捷命令 `singbox` 管理。
  脚本会安装系统 nginx；已有二进制 nginx 可共用（需 stream 模块），
  已有 Docker nginx 的机器不建议使用本脚本。
- 模型是要么安装、要么卸载：没有备份/恢复、订阅、流量统计、
  多用户、二维码与系统调优（BBR 等不在本脚本功能内）。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh)
```

交互流程：

1. 预检系统/架构/root/磁盘/时钟/基础依赖；先输 Cloudflare API
   Token（隐藏输入），Token 无效或没有可用域名直接提示无法继续。
   各阶段输 `0` 或 Ctrl-D 取消。
2. 统一建伪装站 + nginx。检测到可用证书备份时明确提醒其域名，
   并自动设置伪装域名/主域名/公司名、同步 DNS、复用证书；
   无备份时定公司名与伪装域名（前缀回车默认公司名首词小写，
   也可自输）并选伪装主域名。
3. 选节点协议：多选、**默认全不选**、至少选一个。选 CDN 才建
   CDN 域名+证书，选 Tunnel 才建隧道并装 cloudflared；不选不建、
   不留垃圾数据，增删协议时同理。分开主域名则分开签证书，
   互不出现在对方 SAN 里；只有伪装、CDN、Tunnel 三个子域名，
   没有节点域名。
4. Reality 域名完整输入，端口即时查占用/冲突。AnyTLS 端口默认
   随机高位（20000–59999），回车即用，也可自定（包括 8443）
   或输入 `random` 重抽。Hy2 编号选混淆：回车默认 gecko，
   也可改选 salamander 或关闭（兼容要求见下）。
5. 节点名前缀选项式：`1` 自动「国旗+国家-公司首词」（如
   `🇸🇬 SG-ZENIX`，查不到国家不加国旗，探测失败回退 ASN/主机名）、
   `2` 自定义、`3` 无前缀，回车默认 `1`；再问自定义出站与
   WARP（默认不启用），确认汇总后执行，失败自动回滚。

非交互安装用 env 文件传参，如 `CLOUDFLARE_TOKEN=<token>`、
`ZONE_NAME=example.com`、`FEATURES=reality,tunnel`、
`TUNNEL_PREFIX=tun`、`TUNNEL_NAME=US-XTOM`（不给则默认随机前缀/
国家+公司名）、`HY2_OBFS_TYPE=gecko|salamander`（不给默认 gecko）、
`ANYTLS_PORT`（不给或 `random` 默认随机高位，也可自定）。
WARP 注册在二进制就位后，失败不阻断，`singbox warp rebuild` 重试。
安装只显示关键步骤与结果，交互安装完成后直接进入查看节点。

## 菜单与常用命令

已安装后运行 `singbox`：

```text
1) 查看现有节点
2) 修改
3) 卸载
4) 健康自检（doctor）
5) 节点连通性自测
6) 查看日志
7) 查看脚本设置/状态
8) 修复（repair）
0) 退出
```

- 查看节点默认只出链接，按 IPv4 / IPv6 / CDN / Tunnel 分组，
  组内每条空一行；`singbox show yaml` 出 Clash YAML，
  `singbox show all` 出全量，启用 SS2022 时另显示中转 outbound JSON。
- 修改：增删协议（增加只列未安装、删除只列已安装且可多选，
  不能删光全部协议；伪装站不是协议、不进增删列表）、出站管理
  （添加/编辑/删除/改绑定/改名）、改端口/域名/前缀/凭据、
  Hy2 混淆类型、换 Token、WARP 管理。改 AnyTLS 端口可回车
  随机高位或自定，改后节点链接变化须重新导入，云安全组需
  放行新端口；切换 Hy2 混淆同样须重新导入。
- `singbox doctor` 只读自检服务/端口/证书/DDNS/黄云/时钟/伪装站/
  WARP/资源；新装定时器尚未首跑且证书剩余 >30 天时显示 ✓ 并注明，
  不报假警报。`singbox test-nodes` 逐个实连节点池报出口 IP；
  `singbox logs` 看日志，`singbox status` 看状态摘要，
  `singbox repair` 按保存状态修复。
- 交互选择均为上下键：多选打勾（空格勾选/取消、`a` 全选），
  单选与确认回车选定，数字键/`y`/`n` 直达，`q` 返回。
- 菜单不设更新项：每次运行 `singbox` 进入菜单前自动检查更新
  （`SINGBOX_LITE_NO_UPDATE_CHECK=1` 可跳过），结果缓存 6 小时；
  全部已最新只报一行，有可更新项才出对照表并打勾多选确认。
  自动检查失败且无可更新项时静默直接进菜单、不报警；手动
  `singbox check-update` 绕过缓存强制实查并显示失败项。
  合并检查脚本 / sing-box / nginx / acme.sh（启用 Tunnel 时另含
  cloudflared），拒绝降级、失败保留旧版；cloudflared 与 acme.sh
  从官方发布下载并校验，也可单独 `singbox update-cloudflared` /
  `singbox update-acme`。更新内容需要 repair 才生效的版本，
  更新完成后会询问是否立即 repair（会短暂重启服务，`--yes`
  自动执行）；选稍后或更新后节点不能使用时，先运行
  `singbox repair`（或主菜单 8) 修复）一次，再重新导入
  节点。残缺安装进「修复 / 卸载清理」菜单。

## 协议与端口

| 协议 | 说明 | 对外端口 |
|---|---|---|
| Reality | VLESS + Reality，域名用户自备，脚本不扫描 | 主端口 TCP（默认 443） |
| AnyTLS | 伪装域名正规证书，sing-box 直连，填充方案每台随机 | AnyTLS 端口 TCP（默认随机 20000–59999，可自定） |
| Hysteria2 | UDP，混淆默认 gecko（Salamander 可选），masquerade 伪装站 | 主端口同号 UDP（默认 443） |
| CDN | VLESS + WS + TLS，经 Cloudflare 橙云回源 | 客户端 443，回源端口任意 |
| Tunnel | VLESS + WS，经 Cloudflare Tunnel（可选） | 客户端 443，本机无对外端口 |
| SS2022 | 入口机可启用；也可作中转入站 | 随机 20000–59999，可自定义 |
| 伪装站 | 英文公司内部门户多页网站，每台随机身份/文案/结构 | 主端口 TCP（SNI 分流） |

主端口(默认 443)由 nginx SNI 分流：Reality 域名进 Reality；
CDN 域名只有秘密 WS 路径反代 sing-box、其余路径伪装站/404；
伪装/未知/无 SNI 进伪装站（仅 Reality 时黑洞拒绝）。80 跳转伪装站。
端口默认/自定义都查占用，被占显示进程并拒绝，不强占系统 nginx。
主端口 443 时伪装/CDN 域名橙云，Zone SSL 自动设 Full (Strict)
并记录原值、卸载可恢复；自定义主端口自动翻灰云。

AnyTLS 端口新装/新加默认随机高位（20000–59999，查占用并避开
脚本已用端口），也可自定；存量安装保持现有 AnyTLS
端口不迁移，更新/`repair` 不改端口。改 AnyTLS 端口后节点
链接变化、须重新导入，云安全组需放行新端口；安装汇总、
状态与节点链接均显示实际端口。

## 为抗封锁所做的设计

以下是脚本实际采用的做法，只为降低被识别与封锁的概率，
不保证不被封；边界如实写明，不做假防护。

- **Reality 为主力**：目标用第三方大站，Vision 流控 + chrome
  指纹，与自有域名解耦。Reality 也不能「偷自己」（拿自有
  伪装/CDN 域名当目标）：伪装/CDN 域名是黄云（Cloudflare 代理），
  域名公开可达、证书在 CT 日志中可见，等于把自有域名与节点
  公开绑定，容易被扫描摸到并被当作 ProxyIP 中转偷流量。
  因此必须用第三方大站、与自有域名解耦；脚本校验目标不能与
  伪装/CDN 重复、不能解析到本机 IP，能否用由用户导入实测。
- **伪装站**：黄云 + 真证书，内容完整的公司内部门户页，域名、
  证书与站内公司身份彼此一致；标题/文案/配色/登录接口/页面
  结构每台机器随机生成并存状态沿用，各台互不相同、身份稳定。
  登录框不收集、不传输凭据。
- **AnyTLS 为备用**：独立随机高位端口，SNI/证书用伪装域名，
  padding 填充方案每台随机扰动并存状态，由服务端下发，
  客户端零改动。诚实边界：官方 sing-box 的
  AnyTLS 入站没有 fallback（回落），未带正确凭据的连接完成
  TLS 握手后认证失败会被直接断开，日志会出现
  `unknown user password: fallback disabled` 与扫描噪音，
  这是协议固有特征、不是故障。给 AnyTLS 端口前置
  nginx SNI 分流也挡不住主动探测：它只能挡无 SNI/错 SNI，
  带正确 SNI 连过来仍会进 AnyTLS 并被断开，fail2ban 同理
  只能减少扫描噪音。AnyTLS 定位备用协议，抗主动探测以
  Reality 为主力。
- **Hysteria2**：UDP 443，gecko 混淆默认（握手包按每台随机的
  min/max packet size 分片），salamander 为可选项，也可关闭；
  masquerade 指向伪装站。gecko 客户端需 sing-box 1.14+ /
  mihomo 1.19.34+ / 官方 hysteria 2.9.2+（以新版为准）；
  老客户端导入可能丢节点或订阅报错；v2rayNG 旧版（如 2.3.15）会按
  salamander 处理 gecko 链接、可能握手失败，可换客户端或改用
  salamander。
  存量安装保持现有混淆类型不强制迁移，切换在修改菜单或
  `singbox set-hy2-obfs <gecko|salamander|off>`。
- **CDN / Tunnel 备用通道**：CDN 经黄云回源，客户端连优选域名
  `cf.877774.xyz:443`、SNI/Host 为 CDN 域名，靠秘密 WS 路径 +
  UUID，回源端口全网开放、非秘密路径只返回伪装站/404；
  Origin Rule 只增删自己的规则，优选域名可在修改菜单换。
  Tunnel 由 cloudflared 主动连 Cloudflare，客户端同样连优选
  域名、SNI/Host 为 Tunnel 域名，秘密 WS 路径进本机内部 WS 入站，根路径等
  其余路径返回伪装站，不暴露源站回源端口，IP 被封或变化时
  仍有路。存量 Tunnel 升级后运行一次 `singbox
  repair` 同步 ingress 分流；删除 Tunnel 同步删隧道、DNS、
  cloudflared 与 token。代价是多一个进程与一跳延迟。
- **证书与 DDNS**：证书 ACME DNS-01 自动签发续期，SAN 精确
  相等、非自签、30 天内不过期则复用不重签；DDNS 自动跟随
  公网 IP 变化更新伪装/CDN 的 A/AAAA（细节见下）。

## 出站与 WARP

- `direct` 始终存在、不可删、绑全部已启用协议。中转出站可任意
  多条，可绑任意条入站（只生成绑定组合），也可零绑定只存储；
  解绑凭据保留、重绑恢复。添加/编辑可输节点链接（ss/socks/http/
  vless/vmess/trojan/hy2/tuic/anytls）、裸格式代理
  （`IP:端口:用户:密码` / `用户:密码@IP:端口` / `IP:端口`，
  自动真连探测 socks5/http）或 outbound JSON，
  wireguard 等无通用链接格式的用 JSON。添加前先真连测试并显示
  出口 IP/地区；不通时交互询问仍添加/取消，非交互只提示不阻止。
- outbound 含危险字段（detour、tls.insecure、本机路径、私网
  server、未知字段等）须确认。按入站用户 `auth_user` 路由到
  同名出站，内网/保留地址拦截。非交互示例：
  `singbox add-outbound relay-hk /root/relay-hk.json --yes`。
- 已存中转可改名：修改菜单「出站管理 → 改名」，或
  `singbox rename-outbound <旧名> <新名> --yes`；绑定与凭据
  保留，重名与保留名拒绝，旧链接凭据不变、重新导入更新显示名。
- 节点地址用本机 IPv4/IPv6、SNI/Host 为域名，CDN/Tunnel 例外
  用优选域名；IP 变化后直连链接须重新导入。
- WARP 域名分流可选、默认关：`direct` 访问指定域名改走
  Cloudflare WARP 免费临时账号，中转命中仍走中转。
  `*.example.com` 只匹配子域，`example.com` 只匹配裸域。
  命令：`singbox warp enable --domains '*.openai.com,example.org'`、
  `set-domains`、`rebuild`（重新注册）、`disable`、`status`；
  非交互 `--warp free --warp-domains <列表>`。注册失败不阻断、
  标记未就绪，凭据 0600 不回显；共享出口解锁不保证、多一跳延迟。

## Cloudflare Token 权限

创建 Token 时在 Permissions 里逐项添加，英文界面照下表英文
搜索选择，中文为对照；Zone Resources 选 Include → All zones，
或只包含要用的域名。Tunnel 另需 Account Resources 包含该账户。

| 类别 | 英文选择 | 中文对照 | 用途 |
|---|---|---|---|
| 必需 | Zone → Zone → Read | 区域 → 区域 → 读取 | 列域名 |
| 必需 | Zone → DNS → Edit | 区域 → DNS → 编辑 | 建/删记录、DDNS、证书 DNS-01 |
| Tunnel | Account → Cloudflare Tunnel → Edit | 账户 → Cloudflare Tunnel → 编辑 | 建/删隧道、ingress、取运行 token |
| CDN | Zone → Origin Rules → Read | 区域 → 源站规则 → 读取 | 读回源规则 |
| CDN | Zone → Origin Rules → Edit | 区域 → 源站规则 → 编辑 | 改回源端口 |
| 可选 | Zone → Zone Settings → Read + Edit | 区域 → 区域设置 → 读取 + 编辑 | 自动设 SSL Full (Strict) |
| 可选 | Zone → Cache Rules → Read + Edit | 区域 → 缓存规则 → 读取 + 编辑 | CDN 秘密路径绕过缓存 |

必需权限缺哪个明确指出，可改好重查或换 Token；可选权限无法
无副作用验证时不提示，真设置失败时才提示手动设置。
伪装/CDN/Tunnel 域名已有 DNS 冲突时统一检查：指向本机直接使用；
指向别的 IP 或 CNAME/多条记录时可选改名、覆盖确认或取消，
不会直接改掉另一台机器的记录；非交互 `--yes` 视为确认覆盖。

## 修改、卸载与证书

- 增删协议真增删：删除即清配置/凭据/绑定/节点、无反悔，重新
  添加全新凭据须重新导入；增删均可多选（菜单打勾选择，
  或 `singbox disable hy2,cdn --yes`），不能删光全部协议。
  删 AnyTLS/Hy2 不连带删伪装站/证书/DNS；删 CDN 同步删其域名
  DNS 与 Origin/Cache 规则，但证书与证书域名保留复用。
- 重置凭据：修改菜单「重置凭据」编号选单个已启用协议或全部，
  或 `singbox reset-credentials <协议|all> [--yes]`。只换凭据
  （AnyTLS 填充一并轮换），端口/域名/证书/绑定/节点名不变；
  链接变化须重新导入，旧链接重启后立即失效。
- 改伪装/CDN/Tunnel 域名先建新 DNS/证书或 ingress 并确认生效、
  服务正常后才删旧数据，失败回滚；确认前明示旧数据一并删除、
  无反悔。每次修改备份 → 变更 → 校验 → 重启，失败/中断自动
  回滚，无法撤销项（apt 包、已签证书限流等）会明示。
- 卸载两种：普通（默认，保留证书备份到
  `/root/singbox-lite-cert-backup/`，重装同域名复用免撞 LE 限流，
  Token 随状态删除）与全量 `--full`（连证书/备份/acme 数据
  一起删）。可选删 DNS/规则、恢复 Zone SSL、删脚本防火墙规则；
  不删系统 nginx 包。确有未清项时才列出需手动清理的内容。
- 证书与 DDNS/续期定时器自动运行，状态摘要可见；续期逐组核对
  注册/SAN/剩余天数。定时任务撞上操作锁时本轮跳过、下个周期重试。
- DDNS：定时器每 5 分钟检查一次公网 IP（开机后约 2 分钟首跑，
  另有最多 30 秒随机延迟），IP 变化时自动更新伪装/CDN 域名的
  Cloudflare A/AAAA 记录，伪装站与 CDN 回源随之恢复。但直连
  节点链接里写的是本机 IP，IP 变化后旧链接失效：先等一个
  DDNS 周期，再运行 `singbox` 查看现有节点、重新导入新链接；
  CDN/Tunnel 节点用优选域名 + SNI，不受本机 IP 变化影响。

## 安全说明

- ufw/firewalld 运行时询问自动放行（只删脚本自己的规则）；
  云安全组手动放行主端口 TCP、AnyTLS 实际端口 TCP、Hy2 UDP、
  CDN 回源 TCP、SS2022 TCP+UDP；Tunnel 无对外端口、不用放行。
- Token/凭据只存本机 0600，不回显、不进日志/argv；节点链接
  含客户端凭据注意保管。sing-box 低权限用户运行，unit 带
  systemd 沙箱，日志限大小，CDN 秘密路径不落访问日志。
- 伪装站随机参数存状态沿用，repair/更新/改域名不重刷；存量
  无随机参数时生成一次存下。登录框不收集、不传输凭据。

## 关于 Muse

这个脚本从方案讨论、代码编写到测试机验证，都是和 Muse 一起
完成的。如果你也想体验个人 AI 智能体 Muse，可以通过
<https://muse.ai/join> 加入；加入后 48 小时内在「设置」里
兑现邀请码 `HILP3P`，你和我双方各得 10 亿 Muse 词元。
用得顺手的话，欢迎把你的项目也交给它试试。
