# 🛡️ NoAnyLoc-Host (宿主机全局防送中系统)

<p align="center">
  <img src="https://img.shields.io/badge/Language-Bash%20Shell-4EAA25.svg" alt="Bash">
  <img src="https://img.shields.io/badge/Platform-Debian%20%7C%20Ubuntu%20%7C%20PVE-E95420.svg" alt="Platform">
  <img src="https://img.shields.io/badge/Kernel-IPSet%20%7C%20Netfilter-0078D7.svg" alt="Netfilter">
  <img src="https://img.shields.io/badge/Status-Production%20Ready-brightgreen.svg" alt="Status">
  <img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License">
</p>

> **专为 PVE / Proxmox / LXD / Incus / KVM 虚拟化宿主机打造的母机级出网流量总闸门。**  
> 在宿主机出网最底层，强力阻断流经系统及所有容器小鸡的 Wi-Fi 与基站定位 API 请求，从根源上彻底解决海外优质原生 IP 被国内翻墙买家手机“送中”的行业顽疾！

---

## 📌 痛点背景：为什么刚广播的优质 IP 几天就“送中”？

很多 IDC 商家、合租站长常常遇到令人抓狂的问题：
> *“明明买的是干净的美西/欧洲/新加坡原生双 ISP IP，开成 LXC 小鸡卖给买家搭建 Xray / Sing-box 翻墙。才过了三四天，Google 搜索直接跳转香港，底栏显示‘中国xx省xx市’，YouTube Premium 画中画直接失效，买家开始集体轰炸工单要求退款换 IP……”*

### 罪魁祸首：客户端 Wi-Fi BSSID 与蜂窝基站众包逆向定位
国内用户的手机（Android / iOS / Windows）通常默认开启了系统定位权限并授权给 Google Play 服务（GMS）。在手机连接节点翻墙的同时，后台系统会静默扫描**周围邻居的 Wi-Fi MAC 地址（BSSID）和周边基站 ID（Cell Towers）**，并打包发往海外定位 API（如 `geolocation.googleapis.com`）。  
Google 和各大厂的大数据中枢收到请求后，会发现：**“这个请求来自海外 VPS 的公网 IP，但附带的 Wi-Fi 全是中国大陆某小区的 MAC 地址！”**，随后自动将该 VPS 的公网 IP 与大陆经纬度强行绑定，完成“送中污染”。

传统在小鸡内装脚本的方式极易被买家重装系统绕过，且单次 DNS 解析无法应对 CDN IP 漂移，甚至因误杀 `www.googleapis.com` 导致用户连 Google 账号都登不上。**NoAnyLoc-Host 专为宿主机母机设计，在流量出母机物理网卡前执行一票否决！**

---

## ✨ 核心特性

- 🏰 **母机总闸门防护（无法绕过）**：
  规则前置注入宿主机的 `FORWARD` 链（保护该母机下所有现有及未来新建的 LXC 容器与 KVM 虚拟机）和 `OUTPUT` 链（保护母机自身）。小鸡买家即使拥有 root 权限并不慎清空防火墙，也绝不可能突破母机内核的拦截！
- ⚡ **$O(1)$ 高性能内核哈希（不卡网速）**：
  基于 Linux 内核原生 `IPSet (hash:ip)`，查询复杂度为常数级 $O(1)$。哪怕宿主机切出上百个实例批量跑满 10Gbps 带宽，CPU 软中断损耗微乎其微，**吞吐量零损耗**。
- 🎯 **分级防御架构（彻底解决 Google Anycast 共享 VIP 难题）**：
  谷歌定位与 Google Play 商店共享同一组 Anycast 前端 IP。NoAnyLoc-Host 独创**四层与七层协同防御体系**：对 Google 定位采用 **七层 TLS SNI 深度包检测** 精准狙击，放行 Google Play 商店与安卓系统核心，**绝对零误杀**；对苹果、微软等独立 IP 定位采用 **四层 IPSet + 七层 SNI 双保险**，兼具极致性能与 100% 阻断率。
- 🔄 **原子化动态保鲜（告别 Anycast IP 漂移）**：
  内置多路权威海外公共 DNS 并发深挖，采用 `ipset swap` 实现**毫秒级零丢包原子热替换**。配合独立的 Systemd Timer（默认每 2 小时静默保鲜一次），永不失效。
- 🛡️ **双重保险：TLS SNI 字符串熔断**：
  利用内核 `xt_string` 模块，在 443/80 端口的 TLS Client Hello 握手阶段精准识别定位域名并直接回送 **TCP RST 瞬间切断**，包含 Wi-Fi 与基站特征的数据包哪怕 1 个字节都无法离开母机。
- 📦 **安全沙盒隔离（绝不污染宿主机）**：
  独立自定义链与专属集合，**绝对不触碰宿主机原有的 PVEFW 防火墙、Docker 规则、NAT 端口映射或 SSH 白名单**。卸载时支持物理级自毁与 100% 零残留。
- 🩺 **全景送中健康体检仪**：
  内置开箱即用的一键全景体检引擎，深度穿透测试 Google 重定向与底栏坐标、YouTube 归属国家、Cloudflare 边缘定位，秒级评估 IP 真实健康度。

---

## 🏗️ 架构与数据包拦截拓扑

```text
[LXC 小鸡 101]   [LXC 小鸡 102]   ...   [LXC 小鸡 N]   [宿主机本机]
      │                │                      │            │
      └────────────────┴──────────┬───────────┘            │
                                  ▼                        ▼
                        虚拟网桥 (vmbr0 / lxcbr0)          │
                                  │                        │
                                  ▼                        ▼
                          [FORWARD 链顶层]           [OUTPUT 链顶层]
                                  │                        │
                                  └───────────┬────────────┘
                                              ▼
                                 +-------------------------+
                                 |  自定义链: NOANYLOC     |
                                 +-------------------------+
                                              │
                      +-----------------------+-----------------------+
                      ▼                                               ▼
     【第一梯队：七层 TLS SNI 精准熔断】             【第二梯队：四层 IPSet 高速哈希】
     针对 Google 定位 / Apple / 微软 / 开源          针对具有独立物理 IP 的高精度定位池
     TLS Client Hello 命中定位域名特征串              发往独立定位目标 IP 的 TCP/UDP 报文
     ──> 立即回送 TCP RST 掐死 (保护 Play 商店)       ──> 硬件级秒杀 + 回送 TCP RST 拒连
                      │                                               │
                      +-----------------------+-----------------------+
                                              │ (放行 Google Play / YouTube / 正常流量)
                                              ▼
                                 宿主机物理网卡出口 (eth0 / eno1)
                                              │
                                              ▼
                                     公网 Internet (100% 纯净)
```

---

## 🚀 快速开始

### 系统要求
* **操作系统**：Debian 11 / 12、Ubuntu 20.04 / 22.04 / 24.04、Proxmox VE (PVE 7 / 8) 等 Debian / Ubuntu 系列宿主机。
* **权限要求**：`root` 权限。

### ⚡ 极速一键安装命令

在宿主机母机终端中复制并执行以下任一命令即可：

> ⚠️ 脚本以 root 运行并改写防火墙。建议先下载、阅读、核对后再执行（方案 C），不要通过第三方加速镜像获取。

#### 方案 A：一键运行控制台
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/livingfree2023/NoAnyLoc/main/noanyloc.sh)
```

#### 方案 B：一键静默安装并立即开启全局防护（适合批量脚本编排）
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/livingfree2023/NoAnyLoc/main/noanyloc.sh) start
```

#### 方案 C：安装为系统全局命令 `noanyloc`
```bash
curl -fsSL https://raw.githubusercontent.com/livingfree2023/NoAnyLoc/main/noanyloc.sh -o /usr/local/bin/noanyloc && chmod +x /usr/local/bin/noanyloc
```
安装后，随时在终端直接输入 `noanyloc` 即可调出管理控制台！

---

## 🧩 与 runman-agent / Docker / ufw 共存（v2.4 新增）

[runman-agent](https://github.com/narwhal-cloud/runman-agent-rs) 用自己的 nftables 表（`inet runman` / `bridge runman`）做 NAT 与隔离，同时**每 30 秒**检查一次 iptables `FORWARD`，缺了就在**第 1 位**插入两条放行规则：

```text
-A FORWARD -i rmbr0 -m comment --comment runman -j ACCEPT
-A FORWARD -o rmbr0 -m comment --comment runman -j ACCEPT
```

这两条 ACCEPT 一旦排在 NoAnyLoc 的跳转规则前面，**所有小鸡的出站流量都会直接放行，NOANYLOC 完全失效**。Docker（`DOCKER-USER` / `DOCKER-FORWARD`）、ufw 也有类似行为；另外 `nftables.service` 重载会执行 `flush ruleset`，把 iptables-nft 规则一起清空。

v2.4 的处理方式：

- **规则顺序守护** `noanyloc-heal.timer`：每分钟检查入口链 `NOANYLOC_FWD` / `NOANYLOC_OUT` 是否仍在 `FORWARD` / `OUTPUT` 第 1 位、规则与 IPSet 是否完整，不满足就用本地缓存（不做 DNS）立即重建。runman 只在自己的规则**缺失**时才插入，所以 NOANYLOC 回到顶部之后会一直保持在上面。最坏情况下的无保护窗口约 1 分钟。
- **开机顺序**：`noanyloc.service` 排在 `runman-agent.service`、`docker.service`、`nftables.service` 之后启动。
- **先插入再删除**旧跳转，重建过程中不会出现空窗。
- 两者互不修改对方的表 / 链：NoAnyLoc 只管 `NOANYLOC`、`NOANYLOC_FWD`、`NOANYLOC_OUT` 三条链和 `noanyloc_v4/v6` 集合；runman 的 `inet runman` 表不受影响，runman 卸载时也只删除它自己的两条规则。
- WireGuard 独立 IP（`rw*` 网卡）的实例流量同样经过宿主机 `FORWARD`，一样受到拦截。runman 的 rfw（XDP）只处理入站，与本脚本无关。
- **不会误杀 WireGuard 隧道本身**：runman 独立 IP 的隧道端点端口由平台下发，可能就是 UDP 443。隧道封装包由内核发出、经过 `OUTPUT`，所以 `OUTPUT` 方向的 QUIC 拒绝只针对有用户态 socket 的进程（`-m owner --socket-exists`），内核 WireGuard 封装包不受影响；宿主机上直接运行的 xray / sing-box 等进程仍会被拦截。

检查方法：

```bash
iptables -L FORWARD -n --line-numbers | head -5
```

### Podman / netavark（nftables 驱动）与 Alpine 小鸡

已在 Debian 13 KVM 宿主机（Podman 5.4 + netavark，nftables 驱动，Alpine 容器）上实测：

- netavark 的放行规则在它自己的 `inet netavark` 表里，**不会**插入 iptables `FORWARD`，因此不存在顺序冲突；NoAnyLoc 的 REJECT 在另一张表里，任何一处拒绝都会生效。
- **脚本装在宿主机上，不要装进 Alpine 小鸡里**。小鸡没有 `CAP_NET_ADMIN`，无法也不需要改防火墙；`check_os` 也只接受 Debian / Ubuntu。宿主机上的规则对所有小鸡的转发流量统一生效，小鸡里装什么系统都无所谓。
- 实测结果（从 Alpine 小鸡发起）：`geolocation.googleapis.com`（IPv4 + IPv6）、`gs-loc.apple.com`、`*.ls.apple.com` 被 RST；UDP 443 被拒绝、UDP 53 正常；`www.google.com`、`play.googleapis.com`、YouTube、Apple、GitHub 正常。在 FORWARD 顶部人为插入放行规则后，小鸡可以访问定位 API，约 1 分钟内被守护恢复。

第 1 行必须是 `NOANYLOC_FWD`。控制台主菜单的「规则优先级」一栏也会显示这一状态。

---

## ⚙️ 配置项 `/etc/noanyloc/noanyloc.conf`

| 配置 | 默认 | 说明 |
| :--- | :---: | :--- |
| `UPDATE_INTERVAL_HOURS` | `2` | DNS 重新解析、刷新 IPSet 的间隔 |
| `ENABLE_SNI_BLOCK` | `1` | 七层 SNI 字符串拦截（Google 定位只能靠这一层） |
| `BLOCK_QUIC` | `1` | 拒绝出站 UDP 443。QUIC/HTTP3 的 SNI 在加密的 Initial 包里，字符串匹配看不到，安卓 GMS 大量使用 QUIC。拒绝后客户端会回落到 TCP，SNI 规则才能生效。**副作用**：小鸡出站到 UDP 443 的代理链（例如落地机的 Hysteria2 / TUIC 监听 443）会断，需要时设为 `0` |
| `SNI_SCAN_BYTES` | `8192` | 只扫描每条连接上行前 N 字节（需 `xt_connbytes`）。ClientHello 一定在里面，大流量不再逐包匹配，CPU 开销大幅降低。设为 `0` 则扫描全部数据包 |

修改后执行 `noanyloc restart`，或在菜单 5 中切换。

---

## ⚠️ 已知局限

- **SNI 字符串匹配按单个数据包进行**：启用后量子密钥交换的 ClientHello 可能超过 1 个 TCP 包，而 Chrome 会随机打乱扩展顺序，SNI 偶尔会落在第 2 个包里。这种情况下仍可命中（第 2 个包同样会被扫描），但域名恰好被包边界切开时会漏掉。
- **ECH（加密 ClientHello）** 普及后，SNI 拦截会逐步失效。
- **字符串匹配不只看 SNI**：80/443 上行前 8 KB 中出现 `locationhistory`、`semanticlocation`、`.ls.apple.com` 等字样的请求都会被重置（包括 Apple 地图）。
- **`www.googleapis.com/geolocation/v1/geolocate` 有意不拦截**：Google 定位 API 也挂在共享域名 `www.googleapis.com` 下，路径在 TLS 加密内容里，SNI 和 IP 都无法区分，拦截它会连带拦掉大量 Google 服务（含 Play 登录）。它主要在**用户在浏览器里允许网站获取位置**时才会被调用（如 Chrome / Firefox 的网页定位、Google 搜索“使用精确位置”），以及少数自带 API Key 的应用 / 设备；安卓系统后台定位走的是已拦截的专用域名。这部分只能靠用户侧配合，见下方「给小鸡用户的提示」。
- **IPSet 层依赖本机 DNS 结果**：小鸡用 DoH 或其他解析器可能拿到不同的 CDN 节点 IP，因此这一层只是辅助，主力是 SNI 层。
- **隧道内的流量**（小鸡自己再套 WireGuard / 代理）无法识别。
- 本脚本会检查小鸡流量内容（字符串匹配）并拒绝部分服务，**请告知你的用户**。
- 内核缺少 `xt_string` 时（部分精简云内核，如 Ubuntu `linux-kvm`），SNI 层无法加载，脚本会明确报错，而不是静默跳过。可以用 `iptables -S NOANYLOC | grep -c string` 确认。

---

## 📢 给小鸡用户的提示（可直接转发）

> **【重要】请勿在代理环境下授权网页 / 应用获取位置**
>
> 本机已在宿主机层面拦截 Google、Apple、Microsoft 等系统级定位上报，但以下情况仍会把你手机 / 电脑周围的 Wi-Fi 信息经由本机 IP 发给 Google，可能导致 IP 被识别为中国大陆（“送中”），影响所有用户：
>
> 1. **浏览器弹出“xx 网站想要获取你的位置”时，请点“拒绝 / 阻止”。** 尤其不要在 Google 搜索里点击“使用精确位置 / 更新位置”。
> 2. **建议直接关闭浏览器定位：**
>    - Chrome / Edge：设置 → 隐私和安全 → 网站设置 → 位置信息 → 选择“不允许网站查看你的位置信息”
>    - Firefox：地址栏输入 `about:config`，将 `geo.enabled` 设为 `false`
>    - Safari / iOS：设置 → 隐私与安全性 → 定位服务 → Safari 网站 → 永不
> 3. **安卓手机：** 设置 → 位置信息 → 位置信息服务 → **Google 位置信息精确度** → 关闭；并关闭“WLAN 扫描”和“蓝牙扫描”。
> 4. 不要通过代理使用需要定位的地图、外卖、打车类应用。
>
> 因个人授权定位导致 IP 被送中的，可能影响同机所有用户，感谢配合。

---

## 🖥️ 交互控制台预览

启动后将显示精美的彩色状态面板与网卡监控：

```text
======================================================================
        NoAnyLoc-Host 宿主机全局防送中系统 (Debian/Ubuntu 专属)       
      专为 Debian / Ubuntu (含 Proxmox VE) 宿主机打造 | 纯 Shell 打造 
======================================================================
 【宿主机网络信息】
  * 公网 IPv4 地址 : 198.51.100.88
  * 公网 IPv6 状态 : 2001:db8::1 [已启用]
  * 出网物理网卡   : eth0
  * 容器网桥设备   : vmbr0, lxcbr0
 --------------------------------------------------------------------
 【防护状态监控】
  * 拦截总闸门状态 : [ 运行中 / ACTIVE - 保护全部小鸡出网 ]
  * 当前规则条目数 : IPv4: 40 条 | IPv6: 32 条
  * 动态保鲜守护   : 已启用 (Systemd Timer 自动保鲜)
  * 拦截受控链条   : FORWARD (全体容器小鸡) + OUTPUT (宿主机本机)
======================================================================
  1. 开启 / 重载 宿主机全局防送中 (一键构建双栈拦截规则链)
  2. 暂停 / 解除 全局防护 (安全清退，不残留任何内核规则)
  3. 立即强制刷新 IP 资产池 (多路 DNS 并发解析并原子替换)
  4. 运行【全景送中健康体检】(深度探测 Google/YouTube/Cloudflare)
  5. 配置自动保鲜守护参数 (修改刷新周期 / 调整 SNI 阻断)
  6. 查看【实时拦截战报与命中统计】(详细阻断次数与可视化仪表盘)
  7. 检查并在线更新脚本 (从 GitHub 官方源拉取最新版)
  8. 彻底卸载此脚本与所有自启服务
  0. 退出控制台
======================================================================
```

---

## 📊 实时拦截战报与命中统计面板 (Dashboard)

执行 `noanyloc stats` 或在菜单选择 `6`，即可查看按防护维度精准汇总的**可视化拦截战报**：

```text
================================================================================
           NoAnyLoc-Host 防火墙实时拦截战报与命中统计面板 (Dashboard)           
================================================================================
 【核心拦截战报总览】
  * 累计成功阻断定位次数 : 842 次 (已为宿主机及全部容器小鸡击落 842 次潜在定位上报)
  * 累计物理阻断定位流量 : 48.62 KB
  * 防护总闸门实时状态   : [ 运行中 / ACTIVE - 保护中 ]
  * 内存拦截规则池规模   : IPv4: 40 个节点 | IPv6: 32 个节点
 --------------------------------------------------------------------------------
 【IPv4 细分规则拦截战报 (详细命中)】
  * [SNI-Google-Geo] Google 定位 API (七层 SNI 精准熔断 · 保护Play) : 成功拦截 12 次 (阻断数据: 6.84 KB)
  * [SNI-Google-Code] Google 地理编码 (七层 SNI 精准熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-Apple-Global] Apple 全球定位服务 (七层 SNI 握手熔断) : 成功拦截 25 次 (阻断数据: 14.22 KB)
  * [SNI-Apple-CN] Apple 中国专属定位 (七层 SNI 握手熔断) : 成功拦截 8 次 (阻断数据: 4.55 KB)
  * [SNI-Apple-LS] Apple 位置子域全通配 (七层 SNI 握手熔断) : 成功拦截 19 次 (阻断数据: 10.81 KB)
  * [SNI-AppleMap] Apple 地图定位服务 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-Mozilla] Mozilla MLS 定位 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-MS-Location] Windows 位置服务 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-MS-Inference] Windows 位置推断 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-BeaconDB] 开源 BeaconDB 定位 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [SNI-Skyhook] 高通/Skyhook 定位 (七层 SNI 握手熔断) : 成功拦截 0 次 (阻断数据: 0 B)
  * [IPSet-TCP] 独立定位目标池 (四层 TCP 握手秒级熔断) : 成功拦截 778 次 (阻断数据: 46.68 KB)
  * [IPSet-UDP] 独立定位目标池 (四层 UDP/ICMP 阻断) : 成功拦截 0 次 (阻断数据: 0 B)

  * IPv4 统计小计: 累计拦截 842 次 | 累计丢弃定位流量 48.62 KB
 --------------------------------------------------------------------------------
================================================================================
  [C] 清零统计计数器 (重置数据包统计)   [R] 实时刷新   [回车键] 返回主菜单
================================================================================
```

---

## ⚙️ 命令行快捷指令（适合自动化批量运维）

| 快捷命令 | 功能说明 |
| :--- | :--- |
| `noanyloc` | **呼出交互主菜单**：可视化查看宿主机网络参数、启停防护与诊断 |
| `noanyloc start` | **启动/加载防护**：注入 `FORWARD` 与 `OUTPUT` 拦截链条并自启定时保鲜 |
| `noanyloc stop` | **暂停/撤销防护**：清空并卸载自定义规则链，重启后也保持暂停 |
| `noanyloc restart` | **平滑重载系统**：重新构建 IPSet 内存集合与 Netfilter 流水线 |
| `noanyloc update` | **强制刷新 IP 资产池**：多路并发解析定位端点并毫秒级热替换（暂停状态下不执行） |
| `noanyloc heal` | **规则顺序守护**：检查并恢复 NOANYLOC_FWD / NOANYLOC_OUT 在 FORWARD/OUTPUT 顶部（定时器每分钟自动执行） |
| `noanyloc upgrade` | **在线升级脚本**：从本仓库 GitHub 直连下载，显示 SHA256 与差异行数，确认后才安装 |
| `noanyloc stats` | **查看可视化拦截战报**：直观展示拦截次数、阻断数据量及各维度命中明细 |
| `noanyloc test` | **一键全景体检**：发起对 Google/YouTube/Cloudflare 的穿透诊断并输出报告 |
| `noanyloc uninstall` | **彻底卸载**：清除防火墙规则、Systemd 服务、配置目录与 `/usr/local/bin/noanyloc`（不删除你的源码副本） |

---

## 🎯 全生态高精拦截靶点矩阵

通过 **七层 TLS SNI 深度包检测** 与 **四层 IPSet 硬件加速** 分级协作，兼顾极致拦截率与业务零误杀：

| 生态厂商 | 拦截域名 / 靶点 | 靶点功能与送中威胁 | 防御层级 | 业务安全性 |
| :--- | :--- | :--- | :---: | :---: |
| **Google** | `geolocation.googleapis.com` | 谷歌核心 Wi-Fi / 基站众包定位 API（送中头号元凶） | 七层 SNI 熔断 | **100% 保护 Google Play / 安卓系统** |
| | `geocode.googleapis.com` | 谷歌地理编码与逆地址推断 API | 七层 SNI 熔断 | **100% 保护 Google 业务** |
| | `locationhistory-pa.googleapis.com` | **谷歌安卓系统级时间轴与位置轨迹上报接口** | 七层 SNI 熔断 | **100% 保护 Google 业务** |
| | `userlocation.googleapis.com` | **谷歌安卓底层用户实时基站/Wi-Fi网络定位** | 七层 SNI 熔断 | **100% 保护 Google 业务** |
| | `semanticlocation-pa.googleapis.com` | **谷歌语义化位置与停留地点识别服务** | 七层 SNI 熔断 | **100% 保护 Google 业务** |
| **Apple** | `gs-loc.apple.com` | 苹果全球全局定位守护进程（locationd） | 四层 IPSet + 七层 SNI | 独立物理 IP，绝对零误杀 |
| | `gs-loc-cn.apple.com` | **苹果中国大陆专属定位网关（国内苹果用户核心死角）** | 四层 IPSet + 七层 SNI | 独立物理 IP，绝对零误杀 |
| | `*.ls.apple.com` *(通配)* | **全通配苹果 gspe1~99 动态定位与国家代码 (GCC) 探针** | 七层 SNI 匹配 `.ls.apple.com` | 苹果业务顶级域名隔离，零误杀 |
| | `maps-api.apple.com` | 苹果地图定位校验与逆地理请求 | 四层 IPSet + 七层 SNI | 独立物理 IP，绝对零误杀 |
| **Microsoft** | `location.microsoft.com` | Windows 10/11 系统位置服务接口 | 四层 IPSet + 七层 SNI | 独立物理 IP，零误杀 |
| | `inference.location.live.net` | 微软全球 Wi-Fi / 蜂窝网络位置推断平台 | 四层 IPSet + 七层 SNI | 独立物理 IP，零误杀 |
| **Mozilla / 开源** | `location.services.mozilla.com` | Mozilla MLS 定位网络（经典 Linux / Firefox） | 四层 IPSet + 七层 SNI | 独立物理 IP，零误杀 |
| | `api.beacondb.net` | **新一代开源定位数据库（microG、类原生安卓、Fedora）** | 四层 IPSet + 七层 SNI | 独立物理 IP，零误杀 |
| **高通 / 芯片级** | `api.skyhookwireless.com` | 高通骁龙基带 / Skyhook 陆基 Wi-Fi 定位网关 | 四层 IPSet + 七层 SNI | 独立物理 IP，零误杀 |

> 🛡️ **绝对安全保证**：本系统**绝不包含** `www.googleapis.com`、`google.com`、`googlevideo.com`、`captive.apple.com`、`connectivitycheck.android.com` 等基础业务与连通性探测域名，群友刷 YouTube、下载 Google Play 游戏、使用 Google Drive、苹果 iCloud 同步毫秒级畅通无阻！

---

## 🩺 全景体检报告样例

执行 `noanyloc test` 时输出的实机诊断样例：

```text
================================================================
           宿主机 IP 全景“送中”健康体检报告                     
================================================================
【1. IP 基础档案与机房属性】
  * 当前公网 IP : 198.51.100.88
  * 注册归属地  : US - Los Angeles
  * 运营商/ASN  : AS64512 Example Datacenter

【2. Google 搜索服务与位置标签检测】
  * 首页跳转检测: [正常] 正常停留在 google.com 国际站
  * 底栏地理位置: [正常/无大陆标记] 当前标注为海外正常区域

【3. YouTube 流媒体区域与高级权限检测】
  * 归属国家代码: [正常: US] (支持后台播放与 YouTube Premium 完整功能)

【4. Cloudflare 边缘定位检测】
  * Cloudflare 判定: [海外正常: US] (WARP状态: off)

【5. 本机当前防护拦截实战测试】
  * 定位 API 阻断: [拦截成功 - 流量已被拒绝或切断 (TCP RST)]
================================================================
```

---

## ⚠️ 免责声明 / Disclaimer

1. **效果不作绝对保证**：本项目旨在通过宿主机底层防火墙（Netfilter）针对已知主流厂商（Google、Apple、Microsoft、Mozilla、高通等）的网络定位 API、系统位置历史上报与众包扫描接口进行阻断，以**最大程度降低宿主机及下属容器 IP 被“送中”的概率**。
2. **定位判定维度的复杂性**：各大厂商（尤其是 Google）的 IP 地理位置推断机制属于高度复杂的黑盒风控体系，除了 Wi-Fi 与基站众包扫描之外，还可能融合用户在浏览器端主动授权的手机硬件 GPS 经纬度、历史 IP 数据库漂移、BGP Anycast 广播路由、WebRTC 本地探测、Google 账号历史行为关联等多重维度。
3. **免责与风险自担**：**本项目按“现状”（AS-IS）提供，不承诺亦无法保证 100% 免疫“送中”或恢复已送中的 IP**。请使用者理性看待网络技术对抗，并在日常使用中保持良好的科学上网安全习惯（如不在代理节点下主动授权浏览器物理 GPS 定位）。作者不对使用本项目产生的任何直接或间接后果承担连带责任。

---

## 📝 本 fork 相对上游的改动 (v2.4)

- 新增规则顺序守护，解决与 runman-agent / Docker / ufw 的 FORWARD 顺序冲突以及 `nft flush ruleset` 清空问题
- 新增 QUIC (UDP 443) 拒绝，堵住 Google 定位走 HTTP/3 绕过 SNI 的缺口
- SNI 匹配限定在每条连接前 8 KB（`xt_connbytes`），降低 CPU 开销与误伤
- `xt_string` / `xt_connbytes` 改为真实插入规则探测内核支持，加载失败时明确报错
- 在线更新：移除第三方加速镜像，显示 SHA256 并需人工确认，只覆盖 `/usr/local/bin/noanyloc`
- 暂停状态持久化（定时器、开机服务、cron 不会再悄悄重新开启）
- 临时文件改用 `mktemp` 私有目录；加入 `flock` 防止并发改写防火墙
- 卸载不再删除你运行的源码文件
- 入口链拆分为 `NOANYLOC_FWD` / `NOANYLOC_OUT`：`OUTPUT` 方向的 QUIC 拒绝不误杀内核 WireGuard 隧道（runman 独立 IP）
- 修复 `pipefail` 下 `… | grep -q` 偶发误判（runman IPv6 subnet 模式路由很多时，IPv6 规则可能被跳过）
- 从 v2.3 升级自动识别“已启用”状态并补装规则顺序守护

上游项目：[0xdabiaoge/NoAnyLoc](https://github.com/0xdabiaoge/NoAnyLoc)

---

## 🙏 鸣谢 / Acknowledgements

本项目灵感来源于并基于 [@edmond1294](https://github.com/edmond1294) 的开源项目 [edmond1294/NoAnyLocationCheck](https://github.com/edmond1294/NoAnyLocationCheck) 进行了工业级宿主机架构重构、IPv4/IPv6 双栈支持以及七层 TLS SNI 深度包检测熔断升级。

特此感谢原作者在防送中定位拦截领域的开创性探索与无私开源贡献！

---

## 📄 开源许可证

本项目基于 [MIT License](LICENSE) 开源发布。
欢迎提交 Issue 与 Pull Request 共同改进！
