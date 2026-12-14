# singbox-lite

轻量二进制部署脚本：sing-box + nginx（Tunnel 选了另装 cloudflared），
配合 Cloudflare API 做 DNS、DDNS、
Origin Rule 与 ACME DNS-01 证书。一台入口机可同时跑多个协议；
`direct` 始终绑全部协议，中转出站绑定了入站才生成对应节点
（不绑只存储，不做协议 × 出站全展开），用哪个节点就是哪个出站。

能做的都尽量做，只为降低 VPS 被封的概率：默认 443 端口对外
提供内容完整的伪装站，域名、证书与站内公司身份彼此一致，
主动探测看到的只是一个正常的企业内部门户；AnyTLS 独立端口
也用伪装域名证书，像公司网站的其他服务；即使 IP 被封，
启用 CDN 或 Tunnel 节点还能兜底。

本项目主要由 Muse AI 协助设计、编写与测试，需求与取舍由作者决定。

- 仓库：<https://github.com/ahua80-arch/singbox>，当前版本 v2.8.1（稳定版）
- 支持：Debian / Ubuntu + systemd，amd64 / arm64，需要 root
- **必须有域名**（Cloudflare 托管）：无域名无法使用本脚本，
  没有无域名中转入口；中转机同样全功能安装、任选协议作中转
- 不使用 Docker、不带面板；装好后用快捷命令 `singbox` 管理
- 脚本会安装系统 nginx；原系统已有二进制 nginx 可直接共用
  （需 stream 模块）。Docker 版 nginx 无法共用、易与脚本端口
  冲突，已有 Docker nginx 的机器不建议使用本脚本
- 模型是要么安装、要么卸载：没有备份/恢复、订阅、流量统计、
  多用户、二维码与系统调优（BBR 等不在本脚本功能内）

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh)
```

交互流程（未安装时）：

1. 预检系统 / 架构 / root / 磁盘 / 时钟 / 基础依赖（缺失询问 apt 安装）。
2. 先输 Cloudflare API Token（隐藏输入）：Token 无效或 Token
   下没有可用域名直接提示无法继续。各阶段输 `0` 或 Ctrl-D 取消。
3. 统一建伪装站 + nginx：先定伪装 TLS。选域名时先查证书
   备份，检测到可用备份会明确提醒其域名，并一步到位自动
   设置伪装域名/主域名/公司名（由证书域名生成前缀与公司名，
   安装时同步添加/更新 DNS 并复用证书不重新签发；确认汇总
   返回修改域名时可改选新域名）。无可用备份时，问伪装域名名字（回车默认
   公司名首词小写，如 `harborlight`，也可自输，提示同时
   用作 AnyTLS/Hy2 的 TLS）→选伪装主域名。
4. 再选节点协议：多选，**默认全不选**，至少选一个。选了
   CDN 才建 CDN 域名+证书（选 CDN 主域名，默认同伪装主域名，
   +前缀回车随机生成且不与本机已有域名重复，也可自输），
   不选不建、不留垃圾数据；增删协议添加 CDN 时同理。
   不再问是否用不同域名；分开主域名则分开签证书，互不
   出现在对方 SAN 里。只有伪装、CDN、Tunnel 三个子域名，
   没有节点域名。选了 Tunnel 才建隧道：选 Tunnel 主域名
   （默认同伪装主域名）+域名前缀（回车随机生成，也可自输）
   +隧道名称（回车默认「国家+VPS 公司名」如 `US-XTOM`，
   也可自定），并装 cloudflared；不选不装、不建隧道、
   不留垃圾数据。增删协议添加/删除 Tunnel 同理。
5. Reality 域名完整输入；端口即时查占用/冲突。
6. 节点名前缀选项式：`1` 自动「国旗+国家-公司首词」
   （如 `🇸🇬 SG-ZENIX`，国旗后带空格，查不到国家不加国旗；
   用公网 IP 查 ipapi.co / ipinfo.io，查不到回退 ASN/主机名）、
   `2` 自定义、`3` 无前缀，回车默认 `1`。
7. 问是否有自定义出站：没有全部 `direct`；有则逐条输节点链接或
   outbound JSON，选绑定入站（可不绑只存储），可循环添加。
8. 问是否启用 WARP 分流（默认不启用，见下）。
9. 确认汇总（可返回修改）→ 执行安装，失败自动回滚。
   非交互安装用 env 文件传参，如 `CLOUDFLARE_TOKEN=<token>`、
   `ZONE_NAME=example.com`、`FEATURES=reality,tunnel`、
   `TUNNEL_PREFIX=tun`、`TUNNEL_NAME=US-XTOM`（Tunnel 名称/前缀
   不给则默认国家+公司名/随机前缀）。
   WARP 注册在二进制就位后，失败不阻断，`singbox warp rebuild` 重试。
   安装过程只显示关键步骤与结果（acme 签发详情、下载进度收起，
   失败时才显示错误详情）；交互安装完成后直接进入查看节点
   选项（链接 / Clash YAML / 返回），不用再运行 `singbox` 选择。

## 菜单

已安装后运行 `singbox`，首页只一行版本+协议：

```text
1) 查看现有节点
2) 更新
3) 修改
4) 卸载
5) 健康自检（doctor）
6) 节点连通性自测
7) 查看日志
8) 查看脚本设置/状态
0) 退出
```

- 查看节点默认只出链接（每条空一行）；YAML 用 `singbox show yaml`，
  全量 `singbox show all`。中转 outbound JSON 在启用 SS2022 时显示。
- 修改：增删协议（先选增加/删除，增加只列未安装并提示已安装、
  删除只列已安装；伪装站不是协议、不进增删列表，随 AnyTLS/Hy2
  自动存在，协议行只注明「含伪装站」）、出站管理与绑定、
  改端口/域名/前缀/凭据、
  换 Token、WARP 管理。能编号就不打关键词；无效序号提示重输。
- `singbox doctor` 只读自检服务/端口/证书/DDNS/黄云/时钟/伪装站/
  WARP/资源，逐项 ✓/⚠/✗（新装 DDNS/续期定时器尚未首跑、
  暂无记录时，定时器正常且证书剩余 >30 天显示 ✓ 并注明尚未
  首跑，不报假警报；定时器异常或证书临期才 ⚠）；
  `singbox test-nodes` 逐个实连节点池
  报出口 IP；`singbox logs` 看日志；`singbox status` 状态摘要。
- 更新合并检查脚本 / sing-box / nginx / acme.sh（启用 Tunnel
  时另含 cloudflared，不选不查不更），编号多选，顺序
  sing-box → nginx → acme.sh → cloudflared → 脚本；拒绝降级，
  失败保留旧版。cloudflared 从官方 GitHub release 下载并做
  SHA256 digest 校验，也可单独 `singbox update-cloudflared`。
  acme.sh 从官方 GitHub tag 下载：与脚本内置版本相同时强制
  内置 SHA256 校验，更新的官方版计算并记录 SHA256（上游未
  发布校验和，可用 `SINGBOX_LITE_ACME_SHA256` 强制校验）并核对
  包内版本与结构，账户与证书注册保留，失败恢复旧版；
  也可单独 `singbox update-acme`。无证书功能时不更新 acme.sh。
- 残缺安装进「修复 / 卸载清理」菜单。菜单空闲不持运行锁，
  不挡 DDNS/续期定时器。

## 协议与端口

| 协议 | 说明 | 对外端口 |
|---|---|---|
| Reality | VLESS + Reality，域名用户自备，脚本不扫描 | 主端口 TCP（默认 443） |
| AnyTLS | 伪装域名正规证书，sing-box 直连 | AnyTLS 端口 TCP（默认 8443） |
| Hysteria2 | UDP，Salamander 混淆默认开，masquerade 伪装站 | 主端口同号 UDP（默认 443） |
| CDN | VLESS + WS + TLS，经 Cloudflare 橙云回源 | 客户端 443，回源端口任意 |
| Tunnel | VLESS + WS，经 Cloudflare Tunnel（可选） | 客户端 443，本机无对外端口 |
| SS2022 | 入口机可启用；也可作中转入站 | 随机 20000–59999，可自定义 |
| 伪装站 | 英文公司内部门户多页网站 | 主端口 TCP（SNI 分流） |

主端口(默认 443)由 nginx SNI 分流：Reality 域名 → Reality；
CDN 域名 → 秘密 WS 路径反代 sing-box、其余路径伪装站/404；
伪装/未知/无 SNI → 伪装站（仅 Reality 时进黑洞拒绝）。
AnyTLS 独立端口不经 nginx，SNI/证书为伪装域名。
端口默认/自定义都查占用，被占显示进程并拒绝，不强占系统 nginx。
80 跳转伪装站。Reality 域名不能与伪装/CDN 重复、不能解析到本机 IP，
能不能用由用户导入节点实测。

Tunnel 为可选节点：cloudflared 主动连 Cloudflare，客户端连
优选域名 `cf.877774.xyz:443`、SNI/Host 为 Tunnel 域名，边缘经
隧道转发到本机内部 WS 入站，不暴露源站回源端口、不用放行新
端口，VPS IP 变化也不受影响。普通 CDN 的优选 IP 可能被
Cloudflare 按 zone 限制（403/1034）时，Tunnel 走隧道连接、
不受同一限制，可作兜底。代价：多一个 cloudflared 进程与
二进制、多一跳延迟，Token 需另加 Tunnel 权限（见下）。
删除 Tunnel 同步删隧道、DNS、cloudflared 与 token，不保留。

CDN 回源端口任意未占用即可，靠 Origin Rule 改写（只增删自己的
规则、他人规则保留）；客户端统一优选域名 `cf.877774.xyz:443`，
SNI/Host 为 CDN 域名，优选域名可在修改菜单换。回源端口全网开放，
防护靠秘密 WS 路径+UUID，非秘密路径只返回伪装站/404。

主端口 443 时伪装/CDN 域名橙云（藏源站 IP，Zone SSL 自动设
Full (Strict) 并记录原值、卸载可恢复；这是 Zone 级设置）；
自定义主端口自动翻灰云。证书 DNS-01 与橙云无关。

## 出站与节点池

- `direct` 始终存在、不可删、绑全部已启用协议，不参与绑定调整。
- 中转出站任意多条，可绑任意条入站（只生成绑定组合，如
  `AnyTLS-relay-hk`），也可零绑定只存储（不进节点池/配置，
  绑定后才生成节点；解绑凭据保留、重绑恢复）。
- 添加/编辑可输节点链接（ss/socks/http/vless/vmess/trojan/hy2/
  tuic/anytls）或 outbound JSON（文件/粘贴）；wireguard 等无通用
  链接格式的用 JSON（注入 sing-box `endpoints`）。
- outbound 含危险字段（detour、tls.insecure、本机路径、私网
  server、未知字段等）须确认：交互逐项问，非交互 `--yes` 视为确认。
- 按入站用户 `auth_user` 路由到同名出站；内网/保留地址拦截。
- 非交互添加示例：`singbox add-outbound relay-hk /root/relay-hk.json --yes`。
- 节点地址用本机 IPv4/IPv6（名称带 `-v4`/`-v6`），SNI/Host 为域名，
  链式代理无 DNS 问题；CDN/Tunnel 例外用优选域名。IP 变化后
  重新导入（CDN/Tunnel 不受影响）。

## WARP 域名分流（可选，默认关）

`direct` 节点访问指定域名改走 Cloudflare WARP 出口，其余直连；
中转节点命中同一域名仍走中转。域名写法：`*.example.com` 只匹配
子域，`example.com` 只匹配裸域，两者都要就都写；`.example.com`
会被拒绝提示改写。

傻瓜版只有免费临时账号（Zero Trust 与手动 wg-quick 已于 v2.6.0
取消；存量状态提示 `warp rebuild` 迁移）：

```bash
singbox warp enable --domains '*.openai.com,example.org'
singbox warp set-domains '*.netflix.com,example.net'
singbox warp rebuild     # 重新注册（别名 re-register，失效重置）
singbox warp disable
singbox warp status
```

自动生成密钥注册临时账号，无需组织/邮箱；注册失败不阻断、
标记未就绪，`warp rebuild` 重试，失败保留旧配置。凭据 0600
不回显，卸载删除。代价：共享出口 IP 解锁不保证、多一跳延迟；
注册走非官方客户端接口，脚本内置多版本候选自动重试，
接口大改或账号被回收时重新注册。非交互：`--warp free --warp-domains <列表>`。

## Cloudflare Token 权限

创建 Token 时在 Permissions（权限）里逐项添加，英文界面照
下表英文搜索选择，中文为对照；Zone Resources（区域资源）
选 Include（包含）→ All zones（所有区域），或只包含要用的域名。

必需：

| 英文选择 | 中文对照 | 用途 |
|---|---|---|
| Zone → Zone → Read | 区域 → 区域 → 读取 | 列域名 |
| Zone → DNS → Edit | 区域 → DNS → 编辑 | 建/删记录、DDNS、证书 DNS-01 |

装 Tunnel 另需（Account Resources 选包含该账户）：

| 英文选择 | 中文对照 | 用途 |
|---|---|---|
| Account → Cloudflare Tunnel → Edit | 账户 → Cloudflare Tunnel → 编辑 | 建/删隧道、ingress、取运行 token |

装 CDN 另需：

| 英文选择 | 中文对照 | 用途 |
|---|---|---|
| Zone → Origin Rules → Read | 区域 → 源站规则 → 读取 | 读回源规则 |
| Zone → Origin Rules → Edit | 区域 → 源站规则 → 编辑 | 改回源端口 |

可选（缺了不阻断，真设置失败时才提示手动设置）：

| 英文选择 | 中文对照 | 用途 |
|---|---|---|
| Zone → Zone Settings → Read + Edit | 区域 → 区域设置 → 读取 + 编辑 | 自动设 SSL Full (Strict) |
| Zone → Cache Rules → Read + Edit | 区域 → 缓存规则 → 读取 + 编辑 | CDN 秘密路径绕过缓存 |

权限用分层探针判断，必需权限缺哪个明确指出，可改好重查或
换 Token；可选权限无法无副作用验证时不提示（避免误以为权限
有问题），只有验证确认缺失或真设置失败时才提示。
伪装/CDN/Tunnel 域名已有 DNS 冲突在安装（含备份证书自动设置域名）、
增协议、修改改域名时统一检查：现有记录指向本机直接使用；
指向别的 IP（或 CNAME/多条记录）提示冲突，选项改名（换前缀
重新检查）/覆盖确认（执行时改指向本机）/取消，不会直接改掉
另一台机器的记录。非交互 `--yes` 视为已确认覆盖并警告。

## 修改、卸载与证书

- 增删协议真增删：删除即清配置/凭据/绑定/节点、无反悔，
  重新添加全新凭据须重新导入；伪装站随 AnyTLS/Hy2 自动存在、
  不单独增删，删 AnyTLS/Hy2 等协议不连带删伪装站/证书/DNS
  （只在卸载或明确操作时才清）；最后一个协议只能卸载。
  删 CDN 节点同步删 CDN 域名 DNS 与 Origin/Cache 规则，
  但证书与证书域名保留复用；下次添加 CDN 时提示直接
  使用该证书域名（也可改用新域名）。
- 改 Tunnel 域名：`set-domain tunnel <前缀> [主域名]`，隧道与
  名称不变；新 DNS+ingress 生效、服务正常后才删旧 CNAME，
  失败回滚旧域名。改伪装/CDN 域名：确认前明示老站脚本内数据及 Cloudflare
  上旧数据（旧 DNS 记录、旧证书登记，CDN 换 zone 另含旧规则）
  一并删除、无反悔；先建新 DNS、签新证书并确认生效、
  服务正常后才删旧数据，不保留、不提示手动删，旧站页面
  按新域名重写。任一步失败回滚到旧域名/旧证书/旧 DNS。
- 每次修改备份 → 变更 → 校验 → 重启，失败/中断自动回滚
  （含 Cloudflare 补偿；apt 包、已签证书限流等无法撤销项会明示）。
- 卸载两种：普通（默认，保留证书备份到
  `/root/singbox-lite-cert-backup/`，重装同域名复用免撞 LE 限流；
  Token 随状态删除、重装需重新准备）与全量 `--full`（连证书/
  备份/acme 数据一起删）。可选删 DNS/规则、恢复 Zone SSL、
  删脚本防火墙规则；不删系统 nginx 包。状态版本损坏也能容错卸载。
  Cloudflare 侧清干净时完成提示不再提手动清理；确有未删/未恢复
  项时才具体列出需手动清理的项。
- 证书 SAN 精确相等、非自签、30 天内不过期则复用不重签；
  重装选伪装域名时扫描备份池并明确提醒检测到的备份域名，
  有效备份自动设置伪装域名/主域名/公司名，同步添加/更新
  DNS、复用证书且签发阶段不再重复询问，汇总返回改域名
  时可改选新域名（双 SAN 备份的第二域名默认预置为 CDN
  域名；之后改 CDN/同主域名新增 CDN 使域名集合变化时
  可能需重签，汇总页会明示）。非交互未给
  `CAMO_PREFIX`/`CAMO_DOMAIN` 时自动采用给定主域名下的
  可用备份域名。DDNS/续期定时器自动运行，
  状态摘要可见；续期逐组核对注册/SAN/剩余天数。定时任务撞上
  安装/修改等操作持有运行锁时，本轮跳过、正常退出，下个周期
  自动重试，不记 systemd failed。
- DDNS：定时器每 5 分钟检查一次公网 IP（开机后约 2 分钟
  首跑，另有最多 30 秒随机延迟），IP 变化时自动更新伪装/CDN
  域名的 Cloudflare A/AAAA 记录，伪装站与 CDN 回源随之恢复。
  但直连节点链接里写的是本机 IP（为链式代理不走 DNS），
  IP 变化后旧链接里的地址已失效：节点不通时先等一个 DDNS
  周期，再运行 `singbox` 查看现有节点、重新导入新链接；
  CDN/Tunnel 节点用优选域名 + SNI，不受本机 IP 变化影响
  （Tunnel 域名是 CNAME 指向隧道，DDNS 不动它）。

## 安全说明

- ufw/firewalld 运行时询问自动放行（只删脚本自己的规则）；
  云安全组手动放行主端口 TCP、AnyTLS TCP、Hy2 UDP、CDN 回源
  TCP、SS2022 TCP+UDP；Tunnel 无对外端口、不用放行。
- Token/凭据只存本机 0600，不回显、不进日志/argv
  （cloudflared 运行 token 存 0600 文件，unit 用 `--token-file`）；
  节点链接含客户端凭据注意保管。
- sing-box 低权限用户运行，unit 带 systemd 沙箱；日志限大小，
  CDN 秘密路径不落访问日志。nginx 不发 PROXY protocol
  （会打断 Reality），日志来源 IP 显示 127.0.0.1，
  CDN 终端 IP 在 `CF-Connecting-IP` 头里。
- 伪装站每台随机公司名/配色/公告并存状态沿用；登录框不收集凭据；
  页脚邮箱 `it-helpdesk@主域名`。

## 验证状态

v2.8.1 修节点链接输出：CDN 与 Tunnel 链接之间空一行
（Tunnel 链接/YAML 此前误用字面 \n）。
v2.8.0 新增可选 Tunnel 节点（VLESS+WS 经 Cloudflare Tunnel，
安装/增删协议列表可选，不选不装 cloudflared/不建隧道；域名
随机前缀+主域名可自定，隧道名默认国家+VPS 公司名可自定；
合并更新含 cloudflared）。本地 mock/单元测试覆盖建隧道、
ingress、DNS、节点池、删除/卸载清理与更新；真实 Cloudflare
Tunnel 与 cloudflared 实机连通尚待验证。
已实机测试，v2.7.8 稳定版：双机节点（入口全节点 + 中转 SS2022，
AnyTLS 经中转出口正确）、客户端导入五协议可用、misub 导入可用、
免费 WARP 分流出口正确（direct 走 WARP、中转不走）、
doctor/test-nodes 正常、普通卸载+重装清理干净。
v2.7.0 定版（必须有域名、删 install-relay、CDN 选了才建、
删 CDN 同步删 DNS/规则留证书复用）已双机实机验证：两台更新
v2.7.0 后 doctor/test-nodes 全过、增加 SS2022 成功、菜单增删
拆分/出站列表/空行正常。
v2.7.1 双机测试小修：更新架构警告只在旧架构迁移时提示、
菜单/出站页/doctor 空行与文案统一、存量无域名安装状态注明。
v2.7.2 状态机小修：改伪装主域名同步主域名、安装返回修改清旧
CDN 残留、删 CDN 留证书后再删伪装不误清主域名、非交互
enable cdn 随机前缀。
v2.7.3 修 bash <(curl ...) 进程替换安装自拷贝失败（pipe 无法 stat，改重新下载），本地测试全过。
v2.7.4 输出美观：提示/菜单/节点池空行统一，交互安装完成直达
查看节点，自动前缀带国旗（链接 fragment 百分号编码、YAML 名称
双引号转义），acme/下载详细输出收起、失败才显示；卸载 CF 清干净不提手动清理。
v2.7.5 重装证书备份配合域名选择：选域名时明确提醒检测到的
备份域名，有效备份自动设置伪装域名/主域名/公司名并同步 DNS、
复用证书不重签，汇总返回改域名可改选新域名。
v2.7.6 修两个假警报：doctor 对 DDNS/续期暂无记录（定时器
尚未首跑）在定时器正常、证书 >30 天时显示 ✓，定时任务抢不到
运行锁时跳过本轮正常退出、不记 failed；伪装/CDN 域名 DNS
冲突统一提示改名/覆盖/取消；节点名前缀国旗后加空格
（如 `🇺🇸 US-XTOM`，存量无空格前缀显示时自动补）。
v2.7.7 可选权限提示收敛：Cache Rules / Zone Settings 等
无法无副作用验证时不再警告，只在验证确认缺失或真设置
失败时提示。
v2.7.8 合并更新加入 acme.sh：统一检查四项、编号多选可选
更新，官方 tag 下载 + SHA256 校验/记录 + 包内版本核对，
失败恢复旧版，账户与证书注册保留；节点名 direct 不显示
（如 `🇺🇸 US-XTOM-Reality-v4`），中转节点保留出站名
（如 `🇺🇸 US-XTOM-AnyTLS-relay-vps2-v4`）。本地测试：`bash test/run-tests.sh`（单元/mock）、
`bash test/integration-local.sh`（本地 nginx + sing-box 集成）。
仍需验证：全量卸载、改 CF API、IPv6 实机、生产部署。

旧版（≤v2.2.1）升级：运行 `singbox repair` 应用独立端口架构，
节点域名废弃，AnyTLS/Hy2 须重新导入，防火墙放行 AnyTLS 端口。

## 关于 Muse

这个脚本从方案讨论、代码编写到测试机验证，都是和 Muse 一起
完成的。如果你也想体验个人 AI 智能体 Muse，可以通过
<https://muse.ai/join> 加入；加入后 48 小时内在「设置」里
兑现邀请码 `HILP3P`，你和我双方各得 10 亿 Muse 词元。
用得顺手的话，欢迎把你的项目也交给它试试。
