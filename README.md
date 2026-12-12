# singbox-lite

轻量二进制部署脚本：sing-box + nginx，配合 Cloudflare API 做 DNS、DDNS、
Origin Rule 与 ACME DNS-01 证书签发。一台入口机可同时跑多个协议，
`direct` 始终绑全部协议；中转出站只有绑定了入站才生成对应节点
（不绑只存储，不做协议 × 出站全展开），用哪个节点就是哪个出站
（直连或经中转 VPS）。

本项目主要由 Muse AI 协助设计、编写与测试，需求与取舍由作者决定。

- 仓库：<https://github.com/ahua80-arch/singbox>，当前版本 v2.5.10
  （RC，Release Candidate）：在 v2.4.3 双机实测基础上完成全脚本
  审查修复（P0–P3：事务回滚、输入校验、证书精确 SAN、权限探针、
  规则 ref 唯一化、unit 沙箱等）与剩余收尾（编号八进制、状态
  规范化、lockdir 竞态、doctor 时钟/CDN 回源暴露检查等），
  本地单元/mock 测试全过；待客户端导入与 Zero Trust WARP
  实连确认后转正式版
- 支持系统：Debian / Ubuntu + systemd，amd64 / arm64，需要 root
- 不使用 Docker，不带面板；装好后用快捷命令 `singbox` 管理
- 模型是要么安装、要么卸载：没有备份/恢复、订阅链接、流量统计、
  多用户管理、二维码与系统调优（BBR 等不在本脚本功能内）

## 流程图

启动先按状态文件 / 二进制 / systemd 服务对照判断三态，再进对应流程：

```mermaid
flowchart TD
    A["运行脚本 / singbox"] --> B{"安装状态?"}
    B -->|"未安装"| C["预检: 系统/架构/root/磁盘/时钟/基础依赖"]
    C --> D["输 CF Token<br/>只装 Reality/SS2022 可跳过"]
    D --> E["列域名选主域名"]
    E --> F{"伪装与 CDN<br/>同主域名?"}
    F --> G["选协议: 默认全不选<br/>AnyTLS/Hy2 自动带伪装站"]
    G --> H["各协议参数: Reality 域名 / 伪装前缀默认公司名<br/>CDN 前缀与回源端口 / AnyTLS 端口 8443 / SS2022 随机端口"]
    H --> I["节点名前缀: 1 自动国家-公司 / 2 自定义 / 3 无"]
    I --> J{"自定义出站?"}
    J -->|"否"| K["全部 direct"]
    J -->|"是"| L["输节点链接或 JSON<br/>选绑定入站, 可不绑只存储"]
    L -->|"再加一条"| L
    K --> W{"WARP 域名分流?<br/>默认不启用"}
    L --> W
    W -->|"免费版 / Zero Trust 邮箱验证码<br/>/ 手动 wg-quick"| W1["只收集模式/组织/分流域名<br/>注册在二进制就位后, 失败不阻断"]
    W -->|"不启用"| M["确认汇总"]
    W1 --> M
    M --> N["执行安装: 下载校验 / DNS 黄云 / Origin Rule<br/>证书复用检测或签发 / 生成配置 / 服务与定时器"]
    N --> O["输出节点池: 只出链接<br/>YAML 用 singbox show yaml"]
    B -->|"已安装"| P["状态摘要 + 主菜单"]
    P --> P1["1 查看节点: 链接 / YAML"]
    P --> P2["2 更新: 脚本/sing-box/nginx 合并检查多选"]
    P --> P3["3 修改: 增删协议 / 出站管理与绑定<br/>改端口/域名/前缀/凭据 / WARP 管理"]
    P --> P4["4 卸载: 普通保留证书 / 全量连证书删"]
    P --> P5["5 健康自检 doctor / 6 节点自测 / 7 查看日志"]
    P --> P6["0 退出"]
    B -->|"残缺"| Q["修复 / 卸载清理"]
```

数据流（装好后流量怎么走）：

```mermaid
flowchart LR
    CL["客户端"] -->|"TCP 主端口(默认 443)"| NG["nginx SNI 分流"]
    NG -->|"Reality 域名"| RE["VLESS + Reality"]
    NG -->|"CDN 域名"| WS["VLESS + WS 秘密路径"]
    NG -->|"伪装/未知 SNI"| CAMO["伪装站"]
    CL -->|"TCP AnyTLS 端口(默认 8443)"| AT["AnyTLS<br/>伪装域名证书"]
    CL -->|"UDP 主端口同号(默认 443)"| HY["Hysteria2<br/>masquerade 伪装站"]
    CL -->|"SS2022 端口(默认随机 20000-59999)"| SS["SS2022 入站<br/>入口可启用/中转只装它"]
    RE --> RT{"auth_user 路由"}
    WS --> RT
    AT --> RT
    HY --> RT
    SS --> RT
    RT -->|"direct + 命中 WARP 域名"| WARP["Cloudflare WARP 出口"]
    RT -->|"direct 其它域名"| OUT1["本机直连"]
    RT -->|"绑定中转（命中域名也走中转）"| OUT2["中转出站"]
```

要点：`direct` 始终绑全部协议；中转出站只有绑定了入站才进节点池，
不绑只存储。AnyTLS 独立端口不经 nginx，Hy2 走 UDP，
443 上靠 SNI 分 Reality / CDN / 伪装站三路。可选 WARP 分流只作用于
`direct` 用户命中的指定域名，中转用户命中同一域名仍走中转。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ahua80-arch/singbox/main/install.sh)
```

交互流程（未安装时）：

1. 预检：系统 / 架构 / root / 磁盘 / 时钟同步，并提前检查基础依赖
   （curl、jq、openssl、tar、gzip、ss、ca-certificates，验证 CF Token
   与下载要用）；缺失时列出并询问是否现在 apt 安装（默认是，`--yes`
   直接装，拒绝则退出不留文件），其余依赖（nginx 等）确认安装后再装。
2. 先输入 Cloudflare API Token（隐藏输入），验证后列出可用域名供选择。
   只装 Reality 或只装 SS2022 时可回车跳过 Token；命令行已明确
   `--with reality` / `--with ss2022` 等不用证书的组合时直接跳过
   Token 与域名问题。各阶段输入 `0` 或 Ctrl-D（EOF）为取消返回，
   不会无限刷屏，也不会写入文件。
3. 询问伪装站与 CDN 是否用同一主域名（默认同一；分开则各自选域名、
   分开签证书，互不出现在对方证书 SAN 里）。分开时若误选同一域名，
   可当场重选或改回同一主域名，不会直接退出。换 Token / 换域名后
   派生域名会清掉重新拼接。v2.3.0 起没有节点域名，
   只剩伪装域名 + CDN 域名（不装 CDN 就一个）。
4. 多选要装的协议：**默认全不选**，至少选一个协议（只选伪装站不算）。
   选 AnyTLS / Hy2 会自动带上伪装站（其 TLS 用伪装域名，网页常开）。
5. 伪装 / CDN 名称只输前缀，脚本自动拼接所选域名。前缀、Reality
   域名、端口都字段级即时校验（格式 / 与自有域名冲突 / 内部端口
   10444、11443、18080、10446 / 端口占用当场重输），只问实际用到
   的端口（如纯 SS2022 不问主端口、SS2022 可用 443）。伪装站先抽取
   伪装公司名（如 Harborlight Technologies），前缀默认公司名首词
   小写（`harborlight`，完整域名 `harborlight.<主域名>`），回车接受
   或输入自定义（改前缀不影响公司名）；CDN 前缀默认 `cdn`。
   Reality 域名由用户完整输入；AnyTLS 独立端口默认 8443。
6. 节点名前缀选项式询问：`1` 自动生成「国家代码-公司名首词」
   （如 `SG-ZENIX`，节点名 `SG-ZENIX-AnyTLS-direct-v4`，显示探测
   结果）、`2` 自定义（如 `HK-01`）、`3` 无前缀，回车默认 `1`。
   多台 VPS 导入同一客户端可区分。
   国家 / 公司用本机公网 IP 查询 ipapi.co / ipinfo.io（常规 IP 信息
   服务，只发本机公网 IP）；公司首词查不到或不合法时回退
   「国家-ASN」（如 `SG-AS209604`），都查不到回退主机名、不阻断安装。
7. 问「是否有自定义出站（中转）？」：没有（回车）则全部 `direct`
   出站跳过；有则逐条输入节点链接（见下「出站与节点池」链接类型表）
   或 outbound JSON（文件路径 / 直接粘贴），出站名默认
   取链接 `#名称`（可改、重名提示改名），回车后问绑定哪条入站
   （编号或协议名，单选 / 多选；回车不选 = 只存储这条出站，之后绑定
   才生成节点），可循环添加多条。只生成绑定的组合，不做全展开。
   `direct` 不参与绑定调整，始终绑全部已启用协议。
8. 问是否启用 WARP 域名分流（选项式，默认不启用）：免费版自动注册；
   Zero Trust 输组织名 + 邮箱，注册时收邮箱验证码；也可手动粘贴已有
   wg-quick 配置。启用后输入分流域名列表（见下「WARP 域名分流」）。
9. 权限与 DNS 冲突复查 → 确认汇总（可返回修改协议 / 端口 / 域名 /
   出站 / WARP 后再确认；端口占用在汇总前已查）→ 确认后才下载
   二进制执行安装，失败自动回滚，不留残缺状态。回滚在确认后、
   任何副作用（apt / 下载 / Cloudflare / 本机文件）之前就已布防。
   WARP 注册在二进制就位后进行，
   注册失败只标记未就绪、不阻断安装，装好后 `singbox warp rebuild`
   重新注册即可。

已安装后运行 `singbox`（或再次运行脚本）先显示状态摘要，菜单为：

```text
1) 查看现有节点
2) 更新
3) 修改
4) 卸载
5) 健康自检（doctor）
6) 节点连通性自测
7) 查看日志
0) 退出
```

残缺安装（状态文件 / 二进制 / systemd unit 对不上）会进入
「修复 / 卸载清理」菜单。同一时间只允许一个实例运行（运行锁）；
菜单空闲等待输入时不持锁（不挡 DDNS / 证书续期定时器），执行
动作时才取锁、动作结束立即释放。菜单里确认选 N、输入不合法、
卸载选返回都只是回到菜单，不会退出脚本；只有命令行入口的取消
才以非零退出码结束。是/否输入只接受回车（取默认）/ y / yes /
n / no，其它输入重问；EOF（Ctrl-D）一律按取消，绝不按默认执行。

终端只给 `--port` 等参数、没给 `--with` 时进交互问答且参数带入
默认值（`--anytls-port` / `--cdn-origin-port` / `--outbound` /
`--warp` 等同样带入，不会被忽略）；给了 `--with` 走参数模式汇总
确认。非交互安装（参数齐全时不进菜单）会先在任何副作用（apt
预检 / Cloudflare 调用）之前一次性列全缺失与不合法项（协议、
Token / 域名、端口模型、出站文件与绑定等），补全后重试。
域名/Token 类输入走环境变量（或同目录 `.env`），协议/端口/出站
走命令行参数：

```bash
export CLOUDFLARE_TOKEN='你的 Cloudflare API Token'
export ZONE_NAME=example.com
export CAMO_PREFIX=www CDN_PREFIX=cdn
export REALITY_DOMAIN=www.microsoft.com
bash install.sh install --yes \
  --with reality,anytls,hy2,cdn,camo \
  --port 443 \
  --outbound 'relay-hk=/root/relay-hk.json:anytls,hy2'
```

`--outbound` 可重复，格式 `名称=outbound JSON 文件:绑定协议列表`
（绑定也可写 `all`；不写绑定、`名称=文件` 或 `:none` = 不绑定，
仅存储出站，之后绑定才生成节点）。其它常用命令行参数：
`--anytls-port`（默认 8443）、`--cdn-origin-port`、
`--node-name-prefix`、`--firewall-auto`。其它常用环境变量：
`CAMO_ZONE_NAME`（伪装分主域名）、`CDN_PREFERRED_DOMAIN`、
`PUBLIC_IPV4` / `PUBLIC_IPV6`、`SS_PORT`、`SS_ALLOW_IP`。
完整列表见 `bash install.sh --help`。非交互未给
`CAMO_PREFIX`（也未给 `CAMO_DOMAIN`）时，伪装前缀同样默认伪装
公司名首词小写；给了则用给定的。

## 协议与端口

| 协议 | 说明 | 对外端口 |
|---|---|---|
| Reality | VLESS + Reality，域名用户自备，脚本不做扫描 | 主端口 TCP（默认 443） |
| AnyTLS | 伪装域名 + 正规证书，独立端口 sing-box 直连 | AnyTLS 端口 TCP（默认 8443） |
| Hysteria2 | UDP，Salamander 混淆默认开，TLS 用伪装域名，带 masquerade | 主端口同号 UDP（默认 443） |
| CDN | VLESS + WebSocket + TLS，经 Cloudflare 橙云回源 | 客户端 443，回源端口任意 |
| SS2022 | 入口机可启用（节点池含 SS2022 节点）；中转站只装它、入口机以出站连接 | 随机 20000–59999，可自定义 |
| 伪装站 | 公司内部门户多页网站 | 主端口 TCP（SNI 分流） |

端口输入先规范化（`0443` 按 `443` 处理，不与 443 误判冲突）；
域名做 label 级校验（每段 1–63、不以连字符开头结尾、完整域名
至少两段），IPv6 做真解析校验（`1::2::3` 这类拒绝）。
主端口默认 443、可自定义；AnyTLS 独立端口默认 8443、可自定义，
不能与主端口 / CDN 回源 / SS2022 冲突。无论默认还是自定义都会查
占用，被占用时显示占用进程并拒绝，不强占。已有的系统 nginx 若占用
所需端口同样拒绝；不占端口则不碰它的配置。脚本自装 nginx 时会
停用系统 `nginx.service`，卸载不删 apt 包。

TCP 主端口由 nginx 做 SNI 分流（`ssl_preread`，不终结 Reality 的
TLS），内部后端只绑 `127.0.0.1`：

| SNI | 去向 |
|---|---|
| Reality 域名 | sing-box VLESS + Reality |
| CDN 域名 | nginx HTTPS，秘密 WS 路径反代 sing-box；其余路径在启用伪装站时是伪装站，未启用（含只装 CDN）返回普通 404，不对外服务伪装站 |
| 伪装域名 / 未知 SNI / 无 SNI | 有伪装站/CDN 时落伪装站（未启用伪装时普通 404）；仅 Reality 无证书功能时进黑洞 `127.0.0.1:9` 直接拒绝，不打入 Reality 入站 |

AnyTLS 不经 nginx 分流：sing-box 直接在独立端口监听，SNI 与证书
都是伪装域名——探测该端口拿到的是伪装站正规证书（官方 sing-box
AnyTLS 无 fallback，浏览器直访该端口为空响应，伪装站本体在主端口
正常打开）。Hy2 未认证 QUIC 探测经 masquerade 拿到伪装网页。
选 AnyTLS / Hy2 自动启用伪装站且不可单独关闭（TLS 依赖伪装域名）；
只装 Reality / CDN / SS2022 时伪装站可选。

Reality 域名扫描不是本脚本功能：域名全部由用户输入，能不能用由用户
自己导入节点实测。脚本只做内部一致性校验（不能与伪装 / CDN
域名重复，不能解析到本机 IP）。

CDN 回源端口可以任意（只要未被占用，默认随机高位端口），脚本通过
Cloudflare Origin Rule 把回源端口改写到该端口（自有规则置于
规则集最前确保首条命中生效、他人规则保留原序；写入做
read-modify-write 重读比对重试，不覆盖并发改动），并尝试加 Cache Bypass
规则；只增删自己的规则，不动 Zone 里已有的其它规则。客户端看到的
CDN 节点统一为优选域名 `cf.877774.xyz:443`，SNI / Host 仍是用户
输入的 CDN 域名；优选域名失效时可在修改菜单里换，优选域名能不能用
由用户导入节点自测。CDN 域名不能与伪装域名合并：两者同在主端口
靠 SNI 分流，SNI 相同 nginx 无法区分，所以保持伪装 / CDN 两个
子域名（可分两个主域名；不装 CDN 时只有一个伪装域名）。

## 域名黄云（橙云）

主端口为 443 时，伪装、CDN 域名建橙云记录：伪装域名只做 SNI /
证书名（AnyTLS / Hy2 客户端直连 IP 并不解析它），橙云可藏起源站
IP，伪装站经 Cloudflare 回源正常打开。改成自定义主端口时伪装域名
自动翻回灰云（橙云回源到自定义端口会断），改端口时立即同步 DNS，
存量安装下次 DDNS 也会自动翻。橙云要求对应 Zone 的 SSL 模式为
Full (Strict)，脚本会自动设置并记录原值（伪装分主域名时两个 Zone
分别记录、卸载分别恢复）；注意这是 Zone 级设置，会影响该域名下其它
子域名的回源方式。证书走 DNS-01，与橙云 / 灰云无关。Hy2 是 UDP，
不经 Cloudflare 代理，只借伪装域名做 SNI / 证书，不受橙云影响。

## 出站与节点池

- 出站池：`direct`（直连，始终存在、不可删）加任意多个具名中转
  出站（如 `relay-hk`），每个中转出站是一份 sing-box outbound JSON。
  安装时先问是否有自定义出站，没有全部 direct；修改菜单「出站管理」
  可随时添加 / 编辑 / 删除中转出站并改绑定（绑定修改就在这里，命令行
  `set-binding` 同效）。添加 / 编辑可输入节点链接或 outbound JSON
  （文件路径 / 直接粘贴）；链接解析失败可重输或跳过，不中断。
  非交互 `--outbound` 仍为 JSON 文件格式不变。支持的链接类型：

  | 链接 | 解析内容 |
  |---|---|
  | `ss://` | SIP002 base64 与明文 method:password 两种；带 plugin 参数报错 |
  | `vless://` | uuid、type=tcp/ws/grpc/httpupgrade、security=tls/reality/none、sni、fp、pbk、sid、flow（含 `xtls-rprx-vision-udp443` 变体自动映射）、path、host、serviceName、alpn、insecure |
  | `vmess://` | base64 JSON（ps/add/port/id/aid/net/host/path/tls/sni/fp/alpn） |
  | `trojan://` | password、sni、type=ws/grpc 等、path/host、fp、alpn、insecure |
  | `hysteria2://` / `hy2://` | password、sni、insecure、obfs/obfs-password、alpn；pinSHA256 与 sing-box 的 SPKI 指纹不是同一物，带此参数报错（改用 insecure=1 或 JSON） |
  | `tuic://` | uuid:password、sni、congestion_control、udp_relay_mode、alpn、insecure |
  | `anytls://` | password、sni、fp、alpn、insecure |
  | `socks5://` / `socks://`、`http://` / `https://` | 代理链接，可带账号密码 |

  wireguard / shadowtls / naive / ssh 等 sing-box 出站没有通用链接
  格式，输入这类链接会明确报错，改用 outbound JSON 即可。
  其中 wireguard JSON 须含 `private_key`、`address[]` 与
  `peers[]`（每项 `address`/`port`/`public_key`/`allowed_ips[]`），
  生成配置时按 sing-box 1.13+ 规范注入 `endpoints`（不再放
  `outbounds`），绑定与路由方式与其它中转出站一致。
- `direct` 不参与绑定调整：始终绑全部已启用协议，每个协议一个
  `-direct` 节点是常驻基础，修改菜单 / `set-binding` 对它不提供
  （拒绝并说明）。
- 绑定只用于中转出站，且不做协议 × 出站全展开：中转出站可绑定
  任意条已建入站协议，只生成绑定组合，如 `AnyTLS-relay-hk`；
  也可以一条不绑——只存储出站数据，不生成节点、不进节点池、
  不生成凭据、不进 sing-box 配置，状态 / 列表里标注
  「未绑定（仅存储）」。之后在修改菜单或用
  `singbox set-binding relay-hk anytls,hy2` 绑定后，对应节点
  组合才出现。解绑全部同样允许（`set-binding relay-hk none`），
  凭据保留，重新绑定可恢复原节点。新出站 `add-outbound` 不带
  `--bind` 时：交互终端会问绑定哪条入站（回车不绑定仅存储），
  非交互/`--yes` 不问、默认不绑定仅存储；覆盖已有出站不带
  `--bind` 保留原绑定（与 `edit-outbound` 一致）；
  `--bind none` 清空绑定。
  `set-binding` 不带绑定参数时交互询问、非交互报错，不擅自
  清空。禁用协议时其绑定保留（列表标注「已禁用保留」），
  禁用期间调整其它绑定不丢禁用绑定，重新启用自动恢复节点；
  只有显式 `none` 连禁用绑定一并清。安装 `--outbound` 同名
  重复直接拒绝，不后者覆盖前者。
  outbound JSON / 节点链接含危险字段（`detour`、`tls.insecure`、
  `*_path` 本机文件路径、bind / routing_mark / domain_resolver
  等本机网络字段、WireGuard `system_interface` / `interface_name` /
  `listen_port`、Shadowsocks `plugin`（执行外部程序）、未知顶层/
  嵌套字段、server 为私网 IP（含 `::ffff:7f00:1` 等 mapped/
  SIIT（`::ffff:0:xxxx:xxxx`）/ 6to4（`2002:xxxx:xxxx::`）内嵌
  私网、展开形式与 `127.1` 等非标准 IPv4；`192.0.0.0/24`
  为协议分配段按私网算，`192.0.1.0/24` 等其余 `192.0.x.x`
  是公网不误报）/ localhost / 内网域名或
  解析到私网）时不默默透传进配置；字段类型错误（如 vmess
  `tls` 非字符串）明确报错拒绝，不静默降级：
  交互逐项列出确认，非交互 `--yes` 视为已确认并日志明示，
  无 `--yes` 拒绝。
- 服务端按入站用户凭据（`auth_user`）路由到同名出站，没有全局切换；
  未匹配用户直接拒绝，内网 / 保留地址段一律拦截（`direct` 流量
  先在本机解析域名再按解析结果拦截，解析到内网的域名也拦得住；
  中转流量不本地解析，域名原样交给中转站）。
- 节点服务器地址用本机公网 IPv4 / IPv6（有哪个出哪个，名称带
  `-v4` / `-v6` 后缀，前带节点名前缀，默认自动生成国家-公司名首词），
  SNI / Host 仍为域名，
  导入 v2rayN 等客户端做链式代理时不会产生 DNS 解析问题。
  CDN 节点例外，用优选域名。公网 IP 变化后节点链接需重新导入，
  状态摘要与 DDNS 状态会提示。

节点输出包含分享链接（v2rayN / Shadowrocket / Anywhere）与
Clash Verge YAML，同时保存到 `/etc/singbox-lite/nodes.txt`（0600）。
查看默认只出链接，避免刷屏：菜单第 1 项可选「节点链接 / Clash YAML」，
命令行 `singbox show` 只链接、`singbox show yaml` 只 YAML、
`singbox show all` 全量。中转 outbound JSON 只在纯中转机（只装
SS2022）上显示，入口机不显示——需要时在中转机上运行脚本查看。

## WARP 域名分流（可选，默认关）

`direct` 节点的用户访问指定域名时，改走 Cloudflare WARP 出口
（sing-box WireGuard endpoint），其余流量仍本机直连；中转节点
（`auth_user` 为中转出站名）命中同一域名仍走中转，不受影响。
路由顺序：`direct` 解析 → 内网/保留地址拦截 → SS2022 来源限制 →
中转 `auth_user` → WARP 域名
（仅 `direct`）→ `direct` → 拒绝。用途典型是给直连节点换一个
Cloudflare 出口 IP 访问某些站点（解锁效果不保证，见下代价）。

分流域名支持通配与精确两种，逗号/空格分隔，小写规范化去重：

- `*.example.com`：只匹配子域（`api.example.com`），不含裸域本身；
- `example.com`：只匹配裸域本身，**不覆盖任何子域名**
  （`api.example.com` 不会命中）。
- `.example.com`（点开头）会被拒绝并提示改写，不会静默当通配。

想让某站点及其子域名都走 WARP，要两个都写：
`example.com,*.example.com`。只写精确域名是最常见的漏配——
网站实际请求多在 `www.`/`api.` 等子域名上，不带 `*.` 前缀
就不会分流。

三种模式（安装时选项式询问，默认不启用；修改菜单第 10 项
「WARP 域名分流」或命令行随时开关/改域名/换模式/重新注册）：

```bash
singbox warp enable --mode free --domains '*.openai.com,example.org'
singbox warp enable --mode zero-trust --org <组织名> --email you@example.com \
  --domains '*.openai.com,example.org'
singbox warp enable --mode manual --wg-file /root/warp.conf --domains '*.example.com'
singbox warp set-domains '*.netflix.com,example.net'
singbox warp rebuild        # 重新注册（别名 re-register）
singbox warp disable        # 关闭（凭据保留，卸载时删）
singbox warp status         # 开关/模式/组织/邮箱/域名数/就绪状态
```

- **免费版**：脚本自动生成 WireGuard 密钥，向 WARP 客户端注册
  接口注册一个免费设备，拿配置。无需账号。
- **Zero Trust**：只输组织名（team name）+ 邮箱，脚本自动拼
  `<组织名>.cloudflareaccess.com`，打开其 WARP 登录页触发邮箱
  验证码，提示输入 6 位验证码完成登录，再注册设备拿 WireGuard
  配置。前提是组织已开启 One-time PIN 且邮箱在设备注册策略内
  （配置教程见下一节）。组织若用 Google/Microsoft 等 IdP 登录、
  或未开启 One-time PIN，验证码流程走不通，脚本会提示改用备选：
  浏览器登录后粘贴 enrollment token（`com.cloudflare.warp://...`
  整串或裸 JWT，约 60 秒过期，粘贴要快）、服务令牌
  （CF-Access-Client-Id/Secret，策略需 Service Auth 规则），或
  粘贴已有 wg-quick 配置。非交互可用环境变量 `WARP_ZT_TOKEN` /
  `WARP_ACCESS_CLIENT_ID`+`WARP_ACCESS_CLIENT_SECRET`（只走环境
  变量，不写 `.env` 状态文件）。
- **手动 wg-quick**：粘贴/导入已有 WireGuard 配置
  （wgcf / wgcf-teams 等工具生成的都行），作为兜底路径。
  逐字段严格校验（私钥/公钥/Address CIDR/Endpoint 公网带端口/
  MTU/Keepalive/Reserved 恰 3 字节/AllowedIPs 须含全量双栈段）；
  重复字段、多 Peer、未知字段与 PostUp 等脚本钩子一律拒绝，
  不静默忽略。READY 标记与凭据模式/组织/域名不一致时
  status/doctor 如实报实际未生效原因。

**重新注册**是明确功能：修改菜单 WARP 管理第 5 项「重新注册」，
或 `singbox warp rebuild`（别名 `re-register`）。免费版重新生成
密钥注册新账号替换旧配置（旧账号被回收/失效时一键重建）；
Zero Trust 重新走组织名 + 邮箱验证码注册新设备；手动模式重新
粘贴/导入。**重新注册失败保留旧配置、服务不中断**，稍后再试。

同模式再次 enable 时复用已有凭据前会核对凭据里的模式与组织名，
换组织/模式不符则重新注册；凭据字段（密钥格式/端点/地址 CIDR
等）损坏时标记未就绪不进配置；分流域名为空时绝不生成 WARP
规则（不会把全部 direct 流量送进 WARP）。
注册失败（网络、接口拒绝、验证码没过等）不阻断安装与其它功能：
WARP 标记未就绪，配置里不含 WARP 分流（`direct` 全部直连），
状态摘要会显示，`singbox warp rebuild` 重试。凭据（WireGuard
私钥等）只存 `/etc/singbox-lite/warp.json`（0600），不回显、
不进日志；普通/全量卸载都删除（凭据不是证书，不保留）。

代价与不确定性，先说清：

- 出口是 Cloudflare 共享 IP，解锁流媒体/AI 站点**不保证**，
  有些站点反而对 WARP IP 更严格；多一跳延迟也更高。
- 免费版与 Zero Trust 注册都走 WARP 客户端的**非官方接口**，
  没有公开的客户端版本查询接口。脚本内置多个已知客户端版本
  候选（新到旧），注册时自动用较新的，被版本相关错误
  （429/404/426 等）拒绝就依次换下一候选重试，成功版本
  存入状态下次优先用。接口本身同样没有公开的发现/版本协商
  机制，路径版本（如 `v0a2158`）与客户端版本头绑定，候选表
  里两者成对切换保持一致；全部候选被拒才报错，提示脚本
  需更新候选版本或粘贴
  wg-quick 配置。Cloudflare 大改接口仍可能失效；免费账号
  可能被回收，失效就
  `warp rebuild` 重新注册。邮箱验证码同样没有公开 API，脚本按
  登录页自身表单流程走，登录页结构变化/加人机验证时会走不通，
  届时用粘贴 token / 服务令牌 / wg-quick 备选。
- Zero Trust 每个注册都占组织里一个设备名额，频繁重新注册会
  累积旧设备，记得在后台删（见教程常见问题）。

非交互安装同样可开：`--warp free|zero-trust|manual|off
--warp-domains <列表> --warp-org <组织名> --warp-email <邮箱>`
（或 `.env` 里 `WARP_MODE/WARP_DOMAINS/WARP_ORG/WARP_EMAIL`）。

## Zero Trust 配置教程（邮箱验证码登录）

用 Zero Trust 模式前，先在 Cloudflare 后台把组织配好。菜单名
按当前后台写，旧版后台位置不同处会注明；后台改版时以实际界面
为准（不确定的地方已标注）。

### 1. 注册 Cloudflare Zero Trust、创建组织

1. 登录 Cloudflare 控制台，左侧进入 **Zero Trust**
   （或直接打开 one.dash.cloudflare.com）。
2. 首次进入会走 onboarding：先起 **team name（组织名）**。
   它是全网唯一的标识，会成为
   `<team-name>.cloudflareaccess.com`，设备注册、登录页都用它。
   起名建议：短、小写字母/数字/连字符（如 `myteam`、
   `home-lab`），不要用公司全称拼写太长的；**定下来别轻易改**
   （改名会释放旧名字、已注册设备要重新登录；改名入口在
   Zero Trust > Settings 里找 team name/domain 相关项，
   具体位置随后台版本可能不同）。
3. 选套餐：个人用选 **Free**（免费版上限 50 个用户）。
   onboarding 会要求选套餐并填支付方式，免费版不扣费
   （是否强制绑卡以注册时页面为准）。
4. 完成后记住 team name，脚本里输的就是它（只输名字，
   不用输完整域名，脚本自动拼）。

### 2. 开启邮箱验证码登录（One-time PIN）

新组织默认登录方式是 Cloudflare 账号 IdP，**One-time PIN 不再
自动添加**，要手动开：

1. Zero Trust > **Integrations** > **Identity providers**。
2. **Add new identity provider**（添加新身份提供商）>
   选 **One-time PIN**，保存即可（无额外表单）。
3. 之后登录页会出现邮箱输入 + Send login code。验证码 6 位、
   10 分钟有效、只能用一次，发件人 `noreply@notify.cloudflare.com`。

### 3. 设备注册/授权策略（谁能注册设备）

光开 One-time PIN 还不够，邮箱必须在设备注册策略的 Allow
规则里，否则 Cloudflare 静默不发验证码（防枚举，页面看起来
一样）或登录后注册被拒：

1. Zero Trust > **Team & Resources** > **Devices** >
   **Management** 页签（旧版后台在 **Settings > WARP Client** >
   Device enrollment permissions）> **Device enrollment
   permissions** 点 **Manage**。
2. **Policies** 页签：新建或编辑策略，Action 选 **Allow**，
   Include 规则加你的邮箱：Selector 选 **Emails**、Value 填
   完整邮箱（或 Emails ending in 填 `@你的域名`）。个人用
   就加自己一个邮箱，别用 Everyone。
3. **Login methods** 页签：勾选 **One-time PIN** 作为允许的
   登录方式（若开了 instant authentication 直跳某个 IdP，
   验证码流程会被跳过，关掉它或确认 One-time PIN 在列表里）。
4. 保存。策略对应的就是 WARP 登录应用（WARP Login App），
   不用再单独建 Access 应用。

用服务令牌备选时：Zero Trust > **Access controls** >
**Service credentials** > **Service Tokens** 建令牌，再在上面
设备注册策略里加一条 Action=**Service Auth**、Include >
Service Token > 该令牌的规则（旧版菜单在 Access > Service
Auth > Service Tokens）。

### 4. 在脚本里输入组织名 + 邮箱验证码

装好后任选一种入口：

- 修改菜单：`singbox` > 3 修改 > 10 WARP 域名分流 >
  2 启用 Zero Trust；
- 命令行：`singbox warp enable --mode zero-trust --org <组织名>
  --email <邮箱> --domains '*.example.com'`；
- 安装时：WARP 询问选 3 Zero Trust，输组织名、邮箱、分流域名。

流程：脚本拼 `<组织名>.cloudflareaccess.com/warp` 打开登录页
→ 提交邮箱触发验证码 → 终端提示输入 6 位验证码（去邮箱查，
含垃圾箱，10 分钟内）→ 登录成功后自动注册设备、保存
WireGuard 配置并生成分流规则。`singbox warp status` 看状态，
之后重新注册（菜单 WARP 管理第 5 项或 `singbox warp rebuild`）
会再走一遍组织名 + 邮箱验证码。

### 5. 常见问题

- **收不到验证码**：先查垃圾箱与发件人
  `noreply@notify.cloudflare.com` 是否被拦；再确认邮箱在第 3 步
  策略的 Allow 规则里（不在规则内 Cloudflare 静默不发码）；
  确认 One-time PIN 已添加且在 Login methods 里勾选。
- **组织用 IdP 登录（Google/Microsoft/Okta 等）走不通验证码**：
  登录页没有邮箱入口或直跳 IdP，脚本会识别并提示备选：
  浏览器打开 `https://<组织名>.cloudflareaccess.com/warp`
  用 IdP 登录，成功页复制 `com.cloudflare.warp://...?token=...`
  整串粘贴给脚本（token 约 60 秒过期，复制完立即粘贴）；
  或按第 3 步末尾配服务令牌；或用 wgcf-teams 等工具生成
  wg-quick 配置后选手动模式导入。也可以在组织里补开
  One-time PIN 并把邮箱加进策略，两种登录方式可并存。
- **设备数限制**：免费版上限 50 个用户；每个注册（包括每次
  重新注册）都是组织里一台新设备，旧设备不会自动消失。
  频繁 rebuild 前先去后台删旧设备，避免累积占名额
  （单用户设备上限以 Cloudflare 当前政策为准）。
- **后台查看/删除设备**：Zero Trust > **Team & Resources** >
  **Devices**（旧版 **My Team > Devices**）看已注册设备、
  最后在线时间；选中设备可删除/吊销（Revoke/Delete），删掉
  后该设备凭据立即失效。脚本卸载/关闭 WARP 不会通知后台，
  设备记录要在这里手动清。
- **验证码输错/过期**：重新运行 `singbox warp rebuild` 再走
  一遍即可，旧配置在成功前一直保留可用。

### 6. 网页端管理（设备/用户/策略）

Zero Trust 模式有完整管理面，日常在 Cloudflare 后台网页操作
（当前菜单 **Zero Trust > Team & Resources**，旧版后台叫
**My Team**，下同）：

- **看注册设备**：Team & Resources > **Devices**（旧 My Team >
  Devices）。脚本每次注册/重新注册都是一台新设备（设备名
  `singbox-lite`），点设备 **View details** 看关联用户、注册
  状态（Active/Revoked）、最后在线时间与虚拟 IP。
- **撤销/删除设备**：Devices 里选中设备 > View details >
  Users 区勾选注册记录 > **Action**：**Revoke**（撤销：公钥
  作废、连不上，记录保留、不释放虚拟 IP）或 **Delete access**
  （删除注册：永久移除并释放虚拟 IP，官方更推荐删而不是撤销）；
  也可以直接删除整台设备记录（连同其全部注册）。
- **看/管用户**：Team & Resources > **Users**（旧 My Team >
  Users）看用户与席位占用；勾选用户 > **Action** 可
  **Revoke**（撤销活跃会话，席位仍占）或 **Remove users**
  （移除用户、释放席位，并删除其全部设备注册）。注意：撤销/
  移除用户本身不阻止再次登录，要彻底踢掉还要把邮箱从设备
  注册策略（第 3 步）或 IdP 里移除。
- **改策略**：谁能注册设备改第 3 步的 Device enrollment
  permissions；登录方式在 Integrations > Identity providers
  与注册策略的 Login methods 页签改；设备行为（分流、模式等）
  在 Devices 的 Device profiles 里改——脚本只用 WireGuard
  配置本身，后台设备配置档对脚本分流的影响以实际为准（未实测）。
- **踢掉后恢复**：设备被撤销/删除、用户被移除后，脚本里旧
  WARP 凭据立即失效（命中域名流量会断或超时，其余 direct/
  中转不受影响）。恢复就是在脚本里重新注册：修改菜单 WARP
  管理 > 重新注册，或 `singbox warp rebuild`，重新走组织名 +
  邮箱验证码（邮箱须仍在策略内）拿新设备配置替换旧的；
  重新注册失败时旧配置保留不中断，但已被后台踢掉的旧凭据
  本身已失效，须修好策略/邮箱后重试成功才恢复。
- **免费模式没有管理面**：没有组织、没有后台设备列表，
  账号被回收/失效只能 `singbox warp rebuild` 重新注册新账号；
  脚本卸载/关闭也不会注销云端设备（免费版无处可注销）。

## 中转站部署

同一脚本，在中转 VPS 上只选 SS2022（无需域名与 Cloudflare API）：

```bash
bash install.sh install-relay --yes
# 或交互运行脚本，只勾选 ss2022
```

端口默认自动选未占用的高位端口（20000–59999，TCP+UDP 都查），
可加环境变量 `SS_ALLOW_IP=入口机IP` 只允许入口机连接
（`SS_ALLOW_IP=入口机IP bash install.sh install-relay --yes`）。装好后
`singbox show outbound` 输出 outbound JSON（地址用本机 IPv4/IPv6），
在入口机上导入：

```bash
singbox add-outbound relay-hk /root/relay-hk.json --bind anytls,hy2 --yes
# 或不带 --bind 先仅存储（交互会问绑定、回车不绑；--yes 不问直接仅存储），之后再绑：
singbox add-outbound relay-hk /root/relay-hk.json --yes
singbox set-binding relay-hk anytls,hy2 --yes
```

## Cloudflare API Token 权限

在 Cloudflare 控制台创建 API Token，至少需要：

- Zone / Zone / Read（列域名）
- Zone / DNS / Edit（伪装、CDN 记录与 DDNS、证书 DNS-01）

装 CDN 时还需要 Zone / Origin Rules / Read+Edit；Zone Settings /
Edit（设置 Full (Strict)）与 Cache Rules / Edit 为可选，缺了不阻断
安装，脚本会提示手动设置。权限判断用分层探针（验证 Token →
列域名 → 读 DNS → 写测试 TXT 再删掉验证 DNS 写权限 → 规则集
分页列表 → Origin/Cache Edit 无副作用写验证：已有 ruleset 时
原样 PUT 回去、无 ruleset 时只提示未核实不误标缺 Edit →
SSL 设置读后原值 PATCH 回去验 Zone Settings Edit）；读失败只标
缺 Read/无法核实，不直接标缺 Edit。权限不足会指出具体缺哪个
权限，并询问继续与否（选否直接退出不留文件，选是可改好权限
重查或换 Token，重试有上限）。Origin/Cache 规则 ref 带机器
标识后缀，同 zone 多台机器各用各的 ref、互不覆盖；旧版固定
ref 不擅自删除，需手动清理时提示会列出。规则集 read-modify-write
的 PUT 前后比对排除 Cloudflare 服务端元数据（`id` / `version` /
`last_updated` 等每次 PUT 必变字段），只比语义字段，不把自己
的写入误判为并发修改。

注意 Zone 级 SSL 模式是全 Zone 生效的设置，会影响该域名下其它
子域名；脚本改之前会记录原值，卸载时询问是否恢复。已有 DNS 记录
冲突会在安装前检查：CNAME 冲突或同名多条 A/AAAA 报错，已有单条
A/AAAA 会被更新。

## 修改、更新与卸载

修改菜单（也可命令行，菜单内能编号就不打关键词：增删协议输协议
编号切换启用/禁用，出站管理先选动作编号、再选出站编号）：
增删协议、增删改出站与绑定、改主端口 /
AnyTLS 端口、改 CDN 回源端口 / 优选域名、改 Reality 域名、改伪装 /
CDN 前缀或主域名、换 Cloudflare Token（验证通过才替换）、重置凭据
（含 CDN 秘密路径）、改节点名前缀、WARP 管理（开关/改域名/换模式/
重新注册）。规则：

- 删除协议保留凭据 / 绑定 / DNS，重新添加恢复原节点信息；
  最后一个协议不能在修改里删，只能卸载。同主域名伪装+CDN
  合并证书时禁用其一，剩余域名证书会重签（或复用备份的精确
  SAN 证书）并重新注册 acme 续期，确认文案会明示可能计入
  LE 限流；分主域名禁用其一时剩余独立证书/注册仍精确，
  不重签。仅启用 CDN 时改 CDN 主域名不会去校验未启用伪装
  的保留旧主域名（分主域名判断只看已启用功能，卸载清理保留
  域名时仍按原主域名处理）。分主域名合并回同主域名后旧
  `camo-cert.pem` / `camo-key.pem` 会被清理，状态摘要只显示
  当前证书组的证书，普通卸载也不再误备份残留的旧伪装证书对。
  启用协议的确认文案只在
  现有证书真不可复用（SAN 不精确/未生效/临期/私钥不配）时才
  警告重签计入 LE 限流，可复用时明示不重签。
- 每次修改都走备份 → 变更 → 校验 → 重启，失败或中断自动回滚：
  本机快照含状态 / 配置 / 凭据 / 证书、伪装站、acme 注册数据、
  systemd unit 文件与 enable / active 状态、sing-box 二进制与
  防火墙记录；快照 absent/present 对称（原本不存在的只删本次
  新建、预存同名文件恢复原样，安装回滚同理，不误删预存）；Cloudflare 侧变更前记补偿日志，回滚时新建的 DNS
  删除、改过的恢复原值、删掉的重建、Origin / Cache 规则恢复旧
  规则、Zone SSL 恢复原模式。回滚边界（无法撤销）：apt 已安装的
  软件包不卸载（系统 nginx 原本在运行被停掉的会恢复启动）、
  Let's Encrypt 已签发证书计入限流、WARP 已注册的外部设备不注销、
  补偿本身因网络 / 权限失败的项会警告提示手动确认。修改类命令的
  校验（启用状态、域名冲突、DNS 冲突、端口模型与占用、绑定、
  双 Zone Token 探针等）都在确认之前完成，确认文案展示最终
  域名 / 端口与副作用。服务重启
  统一走容错入口：重启前 `systemctl reset-failed`、unit 关闭
  start-limit（`StartLimitIntervalSec=0`）、重启后轮询等待 active，
  快速连续修改不再误报失败。删除出站失败会报服务状态与回滚结果。
- 节点名前缀安装时默认自动生成「国家代码-公司名首词」
  （如 `SG-ZENIX`，用本机公网 IP 查 ipapi.co / ipinfo.io；
  公司首词查不到/不合法回退「国家-ASN」，都查不到回退主机名）；
  非交互未给 `--node-name-prefix` / `NODE_NAME_PREFIX` 同样自动生成，
  给 `none` 表示无前缀。存量安装升级不自动改名。修改菜单改前缀
  同样选项式（`1` 自动生成 / `2` 自定义 / `3` 无前缀 / `0` 返回）；
  命令行 `singbox set-node-name-prefix auto|none|自定义` 不变，
  不给参数即清空；首尾连字符/空格自动去掉（不会出现双连字符）。
  状态摘要显示当前前缀，且只显示已启用功能的域名/端口：
  已禁用功能的域名不显示，纯 SS2022 等不用主端口的形态
  不显示主端口；公网 IP 与存量记录不一致时状态摘要会提示
  重新导入节点（手动指定 IP 不比对）。
- 伪装域名前缀默认与伪装公司名同步（公司名首词小写，如
  Harborlight Technologies -> `harborlight`）；存量安装不改域名/公司，
  `set-domain camo` / 修改菜单改伪装前缀时会提示同步前缀，不强制。
- `singbox status` 独立输出状态摘要（与菜单顶部一致，非交互可用）；
  `singbox --version`（`-V` / `version` 同效）显示脚本版本，
  不需要 root；`repair` / `ddns` / `renew-cert` 亦可命令行
  直接跑，见 `--help`。
- 健康自检与节点自测（主菜单 `5` / `6`，也可命令行）：
  `singbox doctor` 只读逐项检查服务（含 DDNS/续期定时器）、监听
  端口（主 / AnyTLS / Hy2 UDP / CDN 回源 / SS2022 / 伪装站
  80 跳转）、证书剩余天数/SAN 精确覆盖/issuer（自签判 ✗）、
  DDNS 与续期最近结果、黄云状态、CDN 优选域名解析/连通
  （失败只警告）、CDN 回源端口暴露（独立回源端口全网放行
  时警告建议只放行 Cloudflare IP 段）、时钟同步（NTP 状态
  与偏差，SS2022/Reality/证书对偏差敏感，未同步警告）、
  伪装站本地 HTTPS、WARP 出口连通、磁盘/内存，
  每项 ✓ / ⚠ / ✗ 并汇总，有 ✗ 时退出码非零。
  `singbox test-nodes` 在本机用 sing-box 客户端逐个连接节点池每个
  绑定组合（含 v4/v6 变体，CDN 经优选域名），经本地 socks 访问公网
  IP 查询服务，报告每节点通/不通、出口 IP 与耗时，不回显凭据；
  无公网 IP 记录时跳过直连节点（不拿 127.0.0.1 测出假通）；
  安装/修改完成时交互询问是否自测，`--yes` 只提示命令不自动跑。
- 查看日志（主菜单 `7` 选项式：sing-box / nginx / DDNS·续期，
  可输行数，默认 50）；命令行
  `singbox logs [singbox|nginx|timers] [行数]`。
- 换域名会建新 DNS 记录并按需重签证书，旧记录保留并提示手动清理。

更新菜单（v2.2.0 起合并）：选「更新」后统一检查脚本、sing-box
内核、nginx 三项，显示当前版本 -> 最新版本对照表（已最新 / 可更新 /
当前比最新版新（不降级）/ 检查失败；纯中转等不用 nginx 的形态
显示不需要跳过，即使系统装有 nginx 也不更新它），有可更新项时输入编号
多选（空格 / 逗号分隔，`a` = 全部，`0` / 回车 = 取消），只更新所选。
执行顺序 sing-box -> nginx -> 脚本（脚本最后换，更新后提示重新运行
`singbox`）；单项失败不中断其余所选项，跑完汇总。状态摘要同时显示
nginx 版本。各单项行为：

- sing-box：先查最新版（与 `check-update` 共用查询），已最新直接
  提示不下载；当前比源上最新版还新时拒绝降级不下载；下载到的
  版本比当前旧同样拒绝替换。有新版才从官方 GitHub Release
  下载并校验发布方 digest，先用新二进制校验现有配置，通过才
  替换重启，失败保留旧版；更新中途被中断（Ctrl-C / SIGTERM）
  时 trap 会恢复旧二进制与旧配置、重启服务并清理含凭据的
  `.config.*` 临时文件，不留下新旧混搭。
- nginx：`apt-get update` 后查候选版本，候选比当前旧拒绝降级；
  升级时只 `--only-upgrade nginx libnginx-mod-stream`，不动其他
  系统包；需要 nginx 但未装或缺 stream 模块时补装。升级后
  用本脚本配置 `nginx -t` 校验并重启服务，失败报错并显示服务状态
  （不做 apt 降级）。apt 锁被占用时提示等系统自动更新结束再试。
- 脚本自身：从目标仓库 raw 地址下载，语法与版本检查，可选 SHA256
  校验，保留状态与配置，失败保留旧脚本；下载到的版本比当前旧
  时拒绝降级（相同版本报已最新）。状态迁移由新脚本子进程执行，
  旧进程不写新状态；状态文件版本 / 写状态的脚本版本比当前新时
  旧脚本拒绝写入，避免丢新字段。sing-box 下载 URL 必须是官方
  仓库对应 tag 的 release 路径且 digest 校验通过；acme.sh 固定
  版本并内置 tarball SHA256 校验（升级 acme 版本时同步更新哈希），
  校验不过不解压。

命令行等价入口：`singbox check-update` 只读查三项版本
（不 `apt-get update`、不安装；nginx 候选版本以本机已有 apt
索引为准，索引过期时可能不是最新，真正更新时才刷新索引）；
`singbox update --all --yes` 非交互更新全部可更新项；单项仍可用
`update`（sing-box）/ `update-nginx` / `update-script`。acme.sh
不自动更新。

卸载分两种，交互时先选（二次确认写清区别）：

- **普通卸载（默认）**：停服务并删除二进制、配置、凭据（含 WARP
  凭据，普通/全量都删）、定时器、
  快捷命令、伪装站文件与日志，回到未安装状态；证书备份保留到
  `/root/singbox-lite-cert-backup/`，重装同域名时脚本自动检测并
  提醒复用，避免反复用同一域名测试重签撞 Let's Encrypt 上限。
  命令行 `singbox uninstall`（`--keep-cert` 等价，兼容旧写法）。
  注意 Cloudflare Token 随状态文件一并删除，重装时需重新准备并
  输入 CF Token（卸载完成时会提示）。
- **全量卸载**：在普通卸载基础上连证书、证书备份目录、acme
  账户/证书数据一起删。命令行
  `singbox uninstall --full`；`--full` 与 `--keep-cert` 冲突报错。

状态文件版本损坏或比当前脚本支持的版本新时，卸载容错读状态
（能解析的字段照常用于清理、未知字段忽略并告警），本地清理
照常进行、不被版本检查拦住；Cloudflare / 防火墙 / 服务用户
清理可能不完整，卸载输出会提示手动核对。两种都可选删除 DNS 记录、脚本的 Origin/Cache 规则、恢复 Zone SSL
原值（含伪装 Zone）、删除脚本加的防火墙规则；不删系统 nginx 包，
不动无关服务。残留如实说明：apt 软件包与 apt 索引/缓存、systemd
journal 系统日志、shell 历史、预存目录里的外来文件不删；
Cloudflare 侧未确认删除的 DNS/规则/SSL 与已签证书的
Let's Encrypt 记录无法由本机卸载消除。Cloudflare 清理范围按状态里保留的域名 / 规则 /
SSL 标记判断，禁用全部证书功能后 `--delete-dns` 仍有效；Token
失效 / 权限不足 / 网络失败时逐项降级，只清本机并列出需手动
清理的 DNS / 规则 / SSL 项，不卡住卸载。`repair` 在写入前先做
事务快照并复核目录/文件权限（etc 710、凭据目录 700、日志 750
等，手改宽的收回来；CDN 私钥收回 root 属主、只有 AnyTLS/Hy2
的伪装私钥归服务用户），逐证书组（含独立伪装证书）校验缺失 / 过期 / SAN 精确相等 / 生效期 /
私钥配对 / acme 注册，不健康才重签或补注册（证书可复用只缺
注册时不要求 Token 有效）。重置凭据带出站名时只重置该出站，
不带才连带轮换共享密钥（Reality 密钥对、Hy2 混淆密码、
SS2022 服务器 PSK）。

证书复用：安装 / 修改时若已有证书 SAN 与所需域名精确相等
（超集不复用，分主域名时伪装证书多带 CDN 域名会破坏隔离）、
非自签（issuer != subject，自签客户端不信任、绝不复用）、
已生效、30 天内不过期且私钥与证书配对，脚本直接复用不重签；
安装回滚/普通卸载备份证书前逐对校验，坏证书（损坏/自签/过期/
私钥不配）不覆盖已有好备份。安装时还会
扫描普通卸载保留的证书备份 `/root/singbox-lite-cert-backup/`，解析
每张备份证书的 SAN 与到期时间：备份 SAN 与所需域名精确相等
（分主域名双证书分别匹配）、已生效且 30 天内不过期时，交互询问「已有 xxx 域名的
有效证书（到期 …），复用不重新申请？[Y/n]」，选 Y 恢复到证书
路径跳过 ACME，选 n 正常签发；非交互模式（`--yes`）默认自动
复用并在日志明示。备份过期、未生效或 SAN 不精确相等时只提示、不阻断，正常
签发。复用证书同样会注册 acme.sh 续期（普通卸载删掉 acme 数据后
重装复用也不会静默过期；后启用 AnyTLS/Hy2 时续期重载命令会补上
私钥属主修正）。续期逐当前证书组显式调用 acme.sh 的 renew 子命令（不用
cron 全量续期模式），并清理不再属于当前证书组的旧 acme 注册
（只清部署目标指向脚本证书路径的注册，目标指向别处的保留），
避免换域名/启停协议后旧注册把旧 SAN 覆盖回现证书；续期检查
逐组核对 acme 注册与当前组一致、SAN、私钥配对与剩余天数，
未注册/注册不一致记为失败而不是报正常，未到期跳过不算失败。DDNS 与证书续期各有 systemd 定时器，
状态在状态摘要里可见。DDNS 记录 IP 来源：手动给定的
`PUBLIC_IPV4` / `PUBLIC_IPV6`（安装时或 `PUBLIC_IPV4=... singbox
ddns`）记为手动，定时器不覆盖；单地址族自动探测失败不立即
删 DNS——保留旧 IP 与记录、连续失败计数持久化，连续 3 次
（定时器 5 分钟一轮）确认地址族消失才删对应 A / AAAA 旧记录，
探测恢复计数清零；两族都探测不到时整轮跳过不删；橙云域名每次同步确保 Zone SSL 为
Full (Strict)（如主端口改回 443 后伪装域名翻橙云；Token 缺
Zone Settings 权限读不到/设不了时，DDNS 定时同步同状态只
警告一次、不每 5 分钟刷日志，确认已是 Strict 后标记清除）；
同步失败
（Cloudflare / 网络）会写 DDNS 失败状态，不静默。分主域名时伪装证书始终独立：禁用 CDN 后
伪装站 / AnyTLS / Hy2 仍用伪装证书，不会切到 CDN 证书。

## 防火墙与安全说明

- 检测到 ufw / firewalld 运行时会询问是否自动放行所需端口
  （TCP 与 UDP 分开列）。之后改端口 / 启用 / 禁用协议会做防火墙
  差量同步（新增放行、删除脚本旧规则）；只记录并删除脚本自己
  新增的规则，用户原有规则不记录、绝不误删。ufw 区分
  ALLOW/DENY（已有 DENY 首条命中时不追加无效 ALLOW、明示手动
  处理）；firewalld 同时看 runtime 与 permanent、双写双删、
  不用 reload 冲掉用户 runtime-only 规则。未同意自动管理时
  只提醒手动放行，不擅自改防火墙。
  云厂商安全组仍需手动放行：主端口 TCP（Reality/伪装/CDN 回源）、
  AnyTLS 端口 TCP（默认 8443）、主端口同号 UDP（Hy2）、
  CDN 回源端口 TCP、SS2022 端口 TCP+UDP。CDN 回源端口独立于
  主端口时只需 Cloudflare 回源 IP 段访问（cloudflare.com/ips），
  安全组/防火墙建议只放行 CF IP 段、不要全网放行（脚本自动
  放行的是全网规则，收紧需手动改，防火墙提醒与 `doctor`
  都会明示警告；脚本不自动维护 Cloudflare 网段表，避免网段
  过期误伤回源）；回源与主端口共用时该端口还要服务直连，
  无法只限 CF IP 段。
- Token 与凭据（含 WARP WireGuard 私钥）只存本机 0600 文件，
  不回显到菜单与日志；凭据传给 jq / curl 时走环境变量或 0600
  配置文件，不出现在进程命令行（argv）；状态文件写入前拒绝含
  换行的字段值，防注入伪造字段；
  节点链接本身含客户端凭据，注意保管。acme.sh 的账号配置里也会
  保存 Cloudflare Token（DNS-01 需要），同样按 0600 处理。
- sing-box 以专用低权限用户 `singboxlite` 运行；nginx 与
  DDNS/续期 unit 带 systemd 沙箱（ProtectSystem=strict +
  ReadWritePaths 只放行脚本目录、PrivateTmp/PrivateDevices、
  ProtectHome、RestrictAddressFamilies 等）。脚本创建的目录
  带标记文件，回滚/卸载只对带标记目录整体删除；预存且含外来
  文件的同名目录只删脚本已知文件、保留目录与外来文件并警告。
  日志有大小限制
  （logrotate 与 journald 上限），nginx 日志目录 750、日志文件
  640（组 www-data），CDN 秘密路径 location 关 access_log，
  秘密路径不落访问日志。nginx stream 不发 PROXY protocol，
  原因：主端口是一个 stream server 按 SNI 分流到多个后端，
  PROXY protocol 是 stream server 级开关、不能按后端区分；
  一旦开启，Reality 后端也会收到 PROXY 头，而 sing-box
  （1.14.9）不支持接收 PROXY protocol，Reality 会直接断。
  因此 HTTPS vhost 侧也不开 `real_ip`/`proxy_protocol`
  listen：伪装站/CDN 经 stream 转发后来源 IP 在 nginx 日志
  与传给 sing-box 的 `X-Real-IP` 里显示为 127.0.0.1（CDN
  请求的终端用户 IP 仍在 Cloudflare 的 `CF-Connecting-IP`
  请求头里透传给 sing-box，只是 nginx 访问日志记不到）。
  只在未启用 Reality 时条件开启 PROXY protocol 技术上可行，
  但收益仅日志来源 IP，且启停 Reality 会让日志语义来回翻转、
  内部直连 HTTPS 后端的探测也要跟着改，故不做；需要真实
  来源审计时看 Cloudflare 侧日志或 sing-box 日志。
- 443 时伪装 / CDN 橙云，DNS 查不到源站 IP；自定义主端口时伪装
  灰云会暴露源站 IP。伪装站与 CDN 分主域名做到域名 / 证书层面不关联，
  但节点链接里写着 IP 本身，直接探测 IP 仍能探到各后端。
- 伪装站是英文公司内部门户页（登录框、公告、常用系统、帮助、404
  多页，内联 SVG 图标插画无外部资源）。每台机器新安装时随机抽
  公司名、配色、公告日期间隔与指标数字并存入状态，之后沿用不重抽，
  避免多台机器同一伪装指纹；公告日期按当天相对生成，永远是最近的。
  登录框不收集、不传输凭据（前端拦截提交，只显示通用错误提示）；
  页脚联系邮箱为 `it-helpdesk@主域名`（只用主域名，不带伪装前缀）。
- 证书由 acme.sh 经 DNS-01 签发并自动续期，续期后重载 nginx 并
  重启 sing-box；续期与 DDNS 状态在状态摘要里可见。注意 Let's
  Encrypt 对同一组域名的签发限流（exact-set 限制），不要短期内
  反复重装或频繁换域名。

## 本地测试

```bash
bash test/run-tests.sh          # 单元 / mock Cloudflare 测试
bash test/integration-local.sh  # 本地 nginx + sing-box 集成（需 sing-box 二进制）
```

集成测试默认用 `/tmp/singbox-lite-work/sing-box`，可用
`SING_BOX_BIN` 指定；找不到二进制时明确跳过。测试凭据只放 /tmp，
不调用真实 Cloudflare 账号。

已在测试机实测：入口机五协议 + 伪装站全功能、SNI 分流、Reality /
AnyTLS / Hy2（含 UDP 与混淆）/ CDN 经优选域名实连（旧架构）、域名黄云、
伪装分主域名双证书、证书复用、中转形态安装与卸载清理、自环
SS2022 出站绑定；v2.2.0 合并更新检查（脚本 / sing-box / nginx 三项
对照）；v2.3.0 存量迁移到独立端口架构（旧节点域名废弃提示、443 /
8443 / UDP 443 监听、伪装站与 CDN 200、8443 证书为伪装域名），
v2.3.1 私钥属主修复已部署；v2.3.4 全功能实测（除全量卸载与改
CF API 外：查看节点/YAML、合并更新、菜单、出站全类型链接与
绑定/解绑/编辑/删除、协议启停、改端口/域名/前缀、DDNS、续期
跳过、repair、伪装站/CDN 200、masquerade、未知 SNI 落伪装站，
证书全程复用未重签，测后恢复原状），v2.3.5–v2.3.9（重启容错、
`singbox status`、节点名前缀国家+公司首词选项式、伪装前缀默认
公司名首词）已部署测试机。v2.4.0 新增可选 WARP 域名分流（免费版/
Zero Trust 邮箱验证码/手动 wg-quick、重新注册），v2.4.1 注册客户端
版本候选自动重试，v2.4.2 健康自检 `doctor`、节点连通性自测
`test-nodes`、日志查看 `logs`，v2.4.3 修复自测 SOCKS 代理绕过
假阳性。v2.5.0 完成全脚本审查 P0–P2 修复（事务/回滚与
Cloudflare 补偿、CLI 严格解析、私网拦截、输入校验规范化、
证书 SAN 精确匹配与生效期、权限探针 Edit 验证、规则 ref
机器唯一化与分页、unit 沙箱、预存目录标记删除、WARP 凭据
校验等），v2.5.1 完成 P3 与外部评审收尾（编号 08/09 八进制、
状态摘要 IP 真探测、服务状态单行、存量状态规范化、lockdir
竞态、菜单子 shell 不删共享临时目录、只装 CDN 不服务伪装站、
临时客户端清理超时、`--version`、DDNS SSL 警告降噪、doctor
时钟与 CDN 回源暴露检查、旧节点域名交互可选删等），v2.5.2
四项小修（已启用协议 users 为空/凭据缺失生成配置前明确报错
定位、仅 Reality 时未知/无 SNI 进黑洞不打入站、vless
`flow=xtls-rprx-vision-udp443` 变体映射、Clash YAML 密码等
双引号字段转义），v2.5.3 九项修复（nginx 缓存目录属主归
worker 用户 www-data、wg-quick AllowedIPs 多行汇总校验、节点
链接端口前导零规范化、卸载/回滚白名单补 assets/favicon/
robots/ssl-quiet 标记、remove-outbound 不二次回滚且清 CF
补偿日志标记、GitHub API JSON 改 jq 解析、DDNS 公网 IP 变化
后重写配置刷新防回环本机 IP 列表并安全重启、SS2022 来源
限制规则排到 direct resolve 之前、sing-box 配置显式声明
dns 本地解析与 route.default_domain_resolver），v2.5.4 十一项
修复（DDNS 先刷新防回环配置成功后才落盘 env、配置临时文件
同目录原子替换、临时测试客户端补 dns/resolver、wg-quick
AllowedIPs 前缀范围校验、节点链接 host 格式统一校验、
WireGuard outbound 必需字段校验并改注入 endpoints、outbound
危险扫描覆盖展开/mapped IPv6 与保留段、repair 回滚清理新建
系统用户、ddns/renew-cert 统一 root 检查、load_input 删无效
空转规范化、中转 outbound JSON 转义），v2.5.5 八项修复
（dns/default_domain_resolver 按已装 sing-box 版本条件输出：
1.12+ 才写、1.11.x 与版本探不到时省略不赌新字段，主配置与
临时测试客户端三处一致；写命令先统一 root 提示再取运行锁，
只读命令不取锁；DDNS 刷新临时文件残留入卸载白名单且刷新前
清理；回滚只在本次新建用户时清用户创建标记；WireGuard
address/allowed_ips CIDR 合法校验、危险扫描补非标准私网且
分词安全、add/edit/list 展示 peers 地址、UDP 原生识别；
wg-quick 与 WARP 凭据拦截 CIDR 前导零；vmess 与普通链接
主机名校验统一；WARP 重新注册失败清 CF 补偿日志标记），
v2.5.6 八项修复（卸载/回滚白名单补 acme 运行期产物
*_ecc/http.header/acme.sh.env；交互安装 Reality 防回环校验
前先探测公网 IP 并复用、命中当场重输；sing-box 跨版本升级
后按新版重写 config 补 dns/default_domain_resolver，check
通过才换二进制+配置、失败恢复旧二进制+旧配置；outbound
危险扫描检出宽网段覆盖私网如 128.0.0.0/1、8000::/1 且
等价全量写法 ::0/0、0000::/0 不误报；WireGuard peers
address 与 private_key/public_key 密钥格式校验、system
字段识别为创建系统 TUN 高危；DDNS 配置刷新回滚恢复改同
目录原子 mv；节点名前缀纯分隔符三处统一拒绝并提示无前缀
用 none；CF 补偿回滚逐条核对删除本次新建 DNS 记录），
v2.5.7 七项修复（同主域名合并证书禁用 CDN/伪装后为剩余
域名重签或复用精确备份证书并重新注册 acme，续期/doctor
不再持续失败；仅启用 CDN 时改域名不误触发未启用伪装的
保留主域名校验；分主域名合并回同主域名清理旧
camo-cert/key、状态不显示、卸载不误备份；规则集 PUT
比对排除服务端元数据 id/version/last_updated 等；
sing-box 更新中断 trap 回滚旧二进制/配置并清理
`.config.*` 临时文件；卸载状态版本损坏/过高容错读；
私网 CIDR 口径收窄 `::ffff:c000:0/120` 与
`192.0.0.0/24` 一致，补 SIIT 与 6to4 内嵌私网重叠），
v2.5.8 小修（规则集比对归一化加 jq 键排序，键序不同不误判并发冲突；归一化异常判不等，不再双 null 误判相等），
v2.5.9 四项收尾（acme conf 值单引号等特殊字符转义往返；
Cloudflare 探针 TXT 改固定名 `_singbox-lite-probe`，探针前与
安装结束统一清理残留、只删探针标记记录不碰用户同名 TXT；
`port_in_use` 无 `ss` 时明确报错拒绝、不回退 `/dev/tcp` 也不当
端口空闲；日志脱敏回归锁定 uuid/密码/token 样值不进日志与提示
输出），v2.5.10 修 Clash YAML 缩进（proxies/proxy-groups 条目恢复两空格、组内成员恢复六空格，生成 YAML 可解析且组内成员非空），本地单元/mock 测试全过（v2.5.10 尚未上测试机）。

v2.4.3（RC）双机实测通过；v2.5.8 已部署入口机，
doctor/test-nodes 正常（v2.5.x 修复未做双机全量复验）：真双机中转（AnyTLS/Hy2 经中转机出口
IP 正确、跨机 UDP 通、两台互绑）、全出站类型流量（脚本建
Reality/SS2022 节点 + 模拟入站 AnyTLS/Hy2/Trojan/VMess/VLESS-WS/
TUIC/SOCKS/HTTP，逐个作上游出站出口 IP 正确）、WARP 免费版真实
注册与出口（warp=on，direct 节点走 WARP、经中转节点不走）、普通
卸载+重装+再卸载清理干净、无域名 Reality+SS2022 入口形态、
`doctor`/`test-nodes`/`logs`。测后入口机恢复原状、第二台卸载干净，
证书全程复用未重签。

仍需验证：四客户端（v2rayN / Clash Verge / Shadowrocket / Anywhere）
导入实连、Zero Trust WARP 邮箱验证码实连、全量卸载、改 CF API、
IPv6 实机、生产部署。客户端导入与 Zero Trust 实连确认后转正式版。

## v2.3.0 迁移说明

旧版（≤v2.2.1）有独立节点域名，AnyTLS / Hy2 的 TLS 用节点域名、
AnyTLS 经主端口 SNI 分流。升级脚本后运行 `singbox repair`（或在
修改菜单做一次变更）即应用新架构：节点域名废弃（旧 DNS 记录默认
不删；交互终端且有 Cloudflare Token 时迁移会询问是否现在删除、
默认否，非交互一律不删，保留的记录如不需要请到 Cloudflare
手动删），AnyTLS 改独立端口
（默认 8443）、AnyTLS / Hy2 的 SNI 改伪装域名，**须重新导入
AnyTLS / Hy2 节点**；Reality / CDN 节点不受影响。防火墙 / 安全组
记得放行 AnyTLS 端口 TCP。

## 关于 Muse

这个脚本从方案讨论、代码编写到测试机验证，都是和 Muse 一起
完成的。如果你也想体验个人 AI 智能体 Muse，可以通过
<https://muse.ai/join> 加入；加入后 48 小时内在「设置」里
兑现邀请码 `HILP3P`，你和我双方各得 10 亿 Muse 词元。
用得顺手的话，欢迎把你的项目也交给它试试。
