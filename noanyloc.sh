#!/usr/bin/env bash
#
# ==============================================================================
# 项目名称: NoAnyLoc-Host (宿主机全局防送中系统)
# 适用系统: Debian / Ubuntu 系列 (深度支持 Proxmox VE / PVE 宿主机)
# 适用场景: LXC / KVM 虚拟化宿主机、物理母机出网总闸门
# 核心作用: 在宿主机出网总闸门处，强力阻断流经系统及所有 LXC 容器的定位 API 请求，
#           从根本上防止客户端因开启定位/Google GMS 上报导致宿主机与小鸡 IP 被“送中”。
# 项目主页: https://github.com/livingfree2023/NoAnyLoc (fork 自 0xdabiaoge/NoAnyLoc)
# ==============================================================================

set -o pipefail

# 全局配置常量
SCRIPT_VERSION="v2.4.1"
# 在线更新只从本 fork 的 GitHub 仓库拉取（不再使用第三方加速镜像）
GITHUB_REPO_URL="https://github.com/livingfree2023/NoAnyLoc"
GITHUB_RAW_URL="https://raw.githubusercontent.com/livingfree2023/NoAnyLoc/main/noanyloc.sh"

CONF_DIR="/etc/noanyloc"
DOMAINS_FILE="${CONF_DIR}/domains.conf"
CONFIG_FILE="${CONF_DIR}/noanyloc.conf"
STATE_FILE="${CONF_DIR}/enabled"
LOCK_FILE="/run/noanyloc.lock"
SCRIPT_PATH="/usr/local/bin/noanyloc"
SYSTEMD_SERVICE="/etc/systemd/system/noanyloc.service"
SYSTEMD_TIMER="/etc/systemd/system/noanyloc-update.timer"
SYSTEMD_TIMER_SERVICE="/etc/systemd/system/noanyloc-update.service"
SYSTEMD_HEAL_TIMER="/etc/systemd/system/noanyloc-heal.timer"
SYSTEMD_HEAL_SERVICE="/etc/systemd/system/noanyloc-heal.service"

IPSET4="noanyloc_v4"
IPSET6="noanyloc_v6"
CHAIN_NAME="NOANYLOC"          # 公共规则链（SNI + IPSet）
FWD_CHAIN="NOANYLOC_FWD"       # FORWARD 入口链（小鸡/容器转发流量）
OUT_CHAIN="NOANYLOC_OUT"       # OUTPUT 入口链（宿主机本机进程）

# 终端色彩定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# 专享独立物理 IP 的高精度定位 API（通过四层 IPSet 极速拦截，且绝对不会误杀应用商店）
DEFAULT_DOMAINS="
gs-loc.apple.com
gs-loc-cn.apple.com
gspe1-ssl.ls.apple.com
gsp-ssl.ls.apple.com
configuration.ls.apple.com
maps-api.apple.com
location.services.mozilla.com
location.microsoft.com
inference.location.live.net
api.beacondb.net
api.skyhookwireless.com
"

# 七层 TLS SNI 深度包检测熔断域名（彻底解决 Google 共享 Anycast VIP 难题，保护 Google Play / 安卓核心业务，并为全生态提供双保险）
DEFAULT_SNI_DOMAINS="
geolocation.googleapis.com
geocode.googleapis.com
locationhistory
userlocation.googleapis.com
semanticlocation
gs-loc.apple.com
gs-loc-cn.apple.com
.ls.apple.com
maps-api.apple.com
location.services.mozilla.com
location.microsoft.com
inference.location.live.net
beacondb.net
skyhookwireless.com
"

# 公共 DNS 列表（并发解析，抵御 Anycast 节点局限与 DNS 污染）
DNS_SERVERS="1.1.1.1 8.8.8.8 9.9.9.9 208.67.222.222"

# ==============================================================================
# 基础工具函数
# ==============================================================================

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo -e "${RED}[错误]${NC} 必须使用 root 权限执行此脚本！"
        exit 1
    fi
}

# 人性化数据流量单位转换 (B / KB / MB / GB)
format_bytes() {
    local bytes="$1"
    if [ -z "${bytes}" ] || ! [[ "${bytes}" =~ ^[0-9]+$ ]]; then
        echo "0 B"
        return
    fi
    if [ "${bytes}" -lt 1024 ]; then
        echo "${bytes} B"
    elif [ "${bytes}" -lt 1048576 ]; then
        awk "BEGIN {printf \"%.2f KB\", ${bytes}/1024}"
    elif [ "${bytes}" -lt 1073741824 ]; then
        awk "BEGIN {printf \"%.2f MB\", ${bytes}/1048576}"
    else
        awk "BEGIN {printf \"%.2f GB\", ${bytes}/1073741824}"
    fi
}

check_os() {
    local os_id=""
    local os_like=""
    if [ -f /etc/os-release ]; then
        os_id=$(grep -E '^ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
        os_like=$(grep -E '^ID_LIKE=' /etc/os-release | cut -d'=' -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
    fi

    if [[ "${os_id}" =~ (debian|ubuntu) ]] || [[ "${os_like}" =~ (debian|ubuntu) ]] || [ -f /etc/debian_version ]; then
        return 0
    else
        echo -e "${RED}[错误]${NC} 本脚本专为 Debian / Ubuntu (包含 Proxmox VE) 宿主机环境深度定制。"
        echo -e "${RED}[错误]${NC} 当前系统不支持 (非 Debian/Ubuntu)，脚本已安全终止。"
        exit 1
    fi
}

log_info() {
    echo -e "${GREEN}[信息]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[警告]${NC} $1"
}

log_err() {
    echo -e "${RED}[错误]${NC} $1"
}

# 检测宿主机是否拥有可用的 IPv6 出口
has_ipv6() {
    if [ -f /proc/net/if_inet6 ]; then
        if ip -6 route show default 2>/dev/null | grep -E 'default' >/dev/null; then
            return 0
        elif ip -6 route show 2>/dev/null | grep -E '^[0-9a-fA-F:]+/' >/dev/null; then
            return 0
        fi
    fi
    return 1
}

# 初始化配置目录与默认域名库
init_env() {
    mkdir -p "${CONF_DIR}"
    if [ ! -f "${DOMAINS_FILE}" ]; then
        cat <<EOF > "${DOMAINS_FILE}"
# NoAnyLoc 四层 IPSet 定位拦截域名列表
# 专享独立 IP 的定位服务进入此列表（通过 IPSet 毫秒级极速阻断）：
gs-loc.apple.com
gs-loc-cn.apple.com
gspe1-ssl.ls.apple.com
gsp-ssl.ls.apple.com
configuration.ls.apple.com
maps-api.apple.com
location.services.mozilla.com
location.microsoft.com
inference.location.live.net
api.beacondb.net
api.skyhookwireless.com

# 注意：Google 定位由于与 Google Play 商店共享 Anycast VIP 池，
# 已由系统底层七层 SNI（xt_string）引擎自动精准接管，绝不误伤 Play 商店！
EOF
    fi

    if [ ! -f "${CONFIG_FILE}" ]; then
        cat <<EOF > "${CONFIG_FILE}"
# 自动更新间隔（小时），默认 2 小时
UPDATE_INTERVAL_HOURS=2
# 是否开启高级 SNI 字符串熔断 (0: 关闭, 1: 开启)
ENABLE_SNI_BLOCK=1
# 是否拒绝出站 UDP 443 (QUIC/HTTP3)，迫使客户端回落到 TCP 以便 SNI 规则生效 (0: 关闭, 1: 开启)
# 注意：会影响小鸡出站到 UDP 443 的代理链 (如落地机为 Hysteria2/TUIC 监听 443)
BLOCK_QUIC=1
# SNI 只扫描每条连接上行的前 N 字节 (0 = 扫描全部数据包，CPU 开销大)
SNI_SCAN_BYTES=8192
EOF
    fi

    # 旧版 (v2.3) 升级兼容：旧版没有“已启用”标记。若规则当前已挂载，视为已开启，
    # 并重新生成 systemd 单元（加入规则顺序守护）。
    if [ ! -f "${STATE_FILE}" ] && [ ! -f "${CONF_DIR}/.state_migrated" ]; then
        if command -v iptables >/dev/null 2>&1 && iptables -w -C FORWARD -j "${CHAIN_NAME}" 2>/dev/null; then
            touch "${STATE_FILE}"
            if [ -f "${SYSTEMD_SERVICE}" ] && [ ! -f "${SYSTEMD_HEAL_TIMER}" ]; then
                NEED_UNIT_UPGRADE=1
            fi
        fi
        touch "${CONF_DIR}/.state_migrated"
    fi

    # 软链接自身到 /usr/local/bin/noanyloc
    CURRENT_SCRIPT="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
    if [ -f "${CURRENT_SCRIPT}" ] && [ "${CURRENT_SCRIPT}" != "${SCRIPT_PATH}" ]; then
        cp -f "${CURRENT_SCRIPT}" "${SCRIPT_PATH}"
        chmod +x "${SCRIPT_PATH}"
    fi
}

# ==============================================================================
# 自动依赖安装
# ==============================================================================

install_dependencies() {
    local need_install=0
    command -v ipset >/dev/null 2>&1 || need_install=1
    command -v iptables >/dev/null 2>&1 || need_install=1
    command -v curl >/dev/null 2>&1 || need_install=1
    command -v dig >/dev/null 2>&1 || need_install=1

    if has_ipv6; then
        command -v ip6tables >/dev/null 2>&1 || need_install=1
    fi

    if [ "${need_install}" -eq 0 ]; then
        return 0
    fi

    log_info "正在自动检测并补齐系统必要组件 (ipset, iptables, curl, dnsutils)..."

    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq ipset iptables iproute2 curl dnsutils ca-certificates >/dev/null 2>&1
    else
        log_err "未找到 apt-get 套件管理器，此脚本仅支持 Debian / Ubuntu 系列宿主机！"
        exit 1
    fi

    if ! command -v ipset >/dev/null 2>&1 || ! command -v iptables >/dev/null 2>&1; then
        log_err "关键网络组件 ipset/iptables 安装失败，请检查系统网络与源配置！"
        exit 1
    fi

    log_info "组件安装就绪。"
}

# ==============================================================================
# 宿主机环境与网络拓扑侦测
# ==============================================================================

detect_host_network() {
    # 物理外网接口
    HOST_DEFAULT_IF=$(ip -4 route show default 2>/dev/null | awk '{print $5}' | head -n1)
    [ -z "${HOST_DEFAULT_IF}" ] && HOST_DEFAULT_IF="未知/未检测到"

    # 虚拟网桥接口（常见于 PVE / LXD）
    HOST_BRIDGES=$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | tr '\n' ',' | sed 's/,$//')
    [ -z "${HOST_BRIDGES}" ] && HOST_BRIDGES="无桥接网卡或独立物理网卡直出"

    # 宿主机公网 IPv4
    HOST_IPV4=$(curl -s4m 3 https://api.ipify.org 2>/dev/null || curl -s4m 3 https://ip.sb 2>/dev/null || echo "无法获取")
    
    # 宿主机公网 IPv6
    if has_ipv6; then
        HOST_IPV6=$(curl -s6m 3 https://api64.ipify.org 2>/dev/null || curl -s6m 3 https://ip.sb 2>/dev/null || echo "已启用但获取超时")
    else
        HOST_IPV6="未启用或无路由"
    fi
}

# ==============================================================================
# DNS 并发解析引擎与 IP 汇聚
# ==============================================================================

resolve_targets() {
    # root 运行，使用私有临时目录，避免 /tmp 固定文件名被符号链接攻击
    local work_dir
    work_dir=$(mktemp -d /tmp/noanyloc.XXXXXX) || { log_err "无法创建临时目录"; return 1; }
    local v4_tmp_file="${work_dir}/v4.tmp"
    local v6_tmp_file="${work_dir}/v6.tmp"
    touch "${v4_tmp_file}" "${v6_tmp_file}"

    # 读取域名配置
    local raw_domains
    if [ -f "${DOMAINS_FILE}" ]; then
        raw_domains=$(grep -vE '^\s*#|^\s*$' "${DOMAINS_FILE}")
    else
        raw_domains="${DEFAULT_DOMAINS}"
    fi

    # 智能分离：含有 Google Anycast 共享 VIP 属性的域名坚决不进四层 IPSet，统一由七层 SNI 精准熔断
    local domains=""
    for d in ${raw_domains}; do
        if [[ "${d}" =~ googleapis\.com ]]; then
            log_warn "域名 [${d}] 具有 Google GFE Anycast 共享 VIP 属性，已转入底层七层 SNI 精准熔断引擎，避免误杀 Google Play。"
        else
            domains="${domains} ${d}"
        fi
    done

    log_info "正在利用多路权威 DNS 并发解析独立定位 API IP 资产池..."

    for domain in ${domains}; do
        # 1. 本机 getent / ahostsv4 解析
        getent ahostsv4 "${domain}" 2>/dev/null | awk '{print $1}' >> "${v4_tmp_file}"
        if has_ipv6; then
            getent ahostsv6 "${domain}" 2>/dev/null | awk '{print $1}' >> "${v6_tmp_file}"
        fi

        # 2. 外部公共 DNS 并发深挖 (1.1.1.1, 8.8.8.8 等)
        if command -v dig >/dev/null 2>&1; then
            for dns in ${DNS_SERVERS}; do
                (
                    dig +short +time=2 +tries=1 "@${dns}" "${domain}" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' >> "${v4_tmp_file}"
                    if has_ipv6; then
                        dig +short +time=2 +tries=1 "@${dns}" "${domain}" AAAA 2>/dev/null | grep -E '^[0-9a-fA-F:]+$' >> "${v6_tmp_file}"
                    fi
                ) &
            done
        fi
    done
    wait

    # 排序去重过滤
    local new_v4="${work_dir}/v4_new.txt"
    local new_v6="${work_dir}/v6_new.txt"
    sort -u "${v4_tmp_file}" | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' > "${new_v4}" 2>/dev/null || true
    sort -u "${v6_tmp_file}" | grep -iE '^([0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}$' > "${new_v6}" 2>/dev/null || true
    rm -f "${v4_tmp_file}" "${v6_tmp_file}"

    local count_v4 count_v6
    count_v4=$(wc -l < "${new_v4}" 2>/dev/null || echo 0)
    count_v6=$(wc -l < "${new_v6}" 2>/dev/null || echo 0)

    # 容错防空机制：若本次外部解析因断网为空，且本地存在历史缓存，则平滑沿用历史缓存
    if [ "${count_v4}" -gt 0 ]; then
        mv -f "${new_v4}" "${CONF_DIR}/ips_v4.txt"
    else
        rm -f "${new_v4}"
        if [ -s "${CONF_DIR}/ips_v4.txt" ]; then
            count_v4=$(wc -l < "${CONF_DIR}/ips_v4.txt" 2>/dev/null || echo 0)
            log_warn "外部 DNS 解析 IPv4 暂无响应，已自动平滑沿用本地有效规则缓存 (${count_v4} 个 IP)。"
        fi
    fi

    if [ "${count_v6}" -gt 0 ]; then
        mv -f "${new_v6}" "${CONF_DIR}/ips_v6.txt"
    else
        rm -f "${new_v6}"
        if [ -s "${CONF_DIR}/ips_v6.txt" ]; then
            count_v6=$(wc -l < "${CONF_DIR}/ips_v6.txt" 2>/dev/null || echo 0)
            log_warn "外部 DNS 解析 IPv6 暂无响应，已自动平滑沿用本地有效规则缓存 (${count_v6} 个 IP)。"
        fi
    fi
    rm -rf "${work_dir}"

    log_info "DNS 解析与资产汇聚完毕：有效 IPv4 节点 ${count_v4} 个，IPv6 节点 ${count_v6} 个。"
}

# ==============================================================================
# 运行配置 / 并发锁 / 内核能力探测
# ==============================================================================

# 读取运行配置（先给默认值，兼容旧版配置文件缺少新字段的情况）
load_config() {
    UPDATE_INTERVAL_HOURS=2
    ENABLE_SNI_BLOCK=1
    BLOCK_QUIC=1
    SNI_SCAN_BYTES=8192
    if [ -f "${CONFIG_FILE}" ]; then
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
    fi
    if ! [[ "${UPDATE_INTERVAL_HOURS}" =~ ^[0-9]+$ ]] || [ "${UPDATE_INTERVAL_HOURS}" -le 0 ]; then
        UPDATE_INTERVAL_HOURS=2
    fi
    [[ "${SNI_SCAN_BYTES}" =~ ^[0-9]+$ ]] || SNI_SCAN_BYTES=8192
}

# 注意：脚本启用了 pipefail。管道末尾不要用 grep -q（提前退出会让上游收到 SIGPIPE，
# 整条管道被判为失败）；改用 grep ... >/dev/null 读完全部输入。

# 互斥锁：防止定时刷新、规则守护与手动操作同时改写防火墙
acquire_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"${LOCK_FILE}"
    if ! flock -w 120 9; then
        log_err "等待其他 noanyloc 进程释放锁超时，本次操作已放弃。"
        exit 1
    fi
}

release_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    flock -u 9 2>/dev/null || true
}

# 在临时链里真实插入一条规则来验证内核模块是否可用
# （只看 iptables 帮助信息不可靠：用户态扩展存在不代表内核模块存在）
probe_rule() {
    local tool="$1"
    shift
    local probe="NOANYLOC_PROBE"
    local ok=1
    "${tool}" -w -N "${probe}" 2>/dev/null || "${tool}" -w -F "${probe}" 2>/dev/null
    "${tool}" -w -A "${probe}" "$@" 2>/dev/null && ok=0
    "${tool}" -w -F "${probe}" 2>/dev/null
    "${tool}" -w -X "${probe}" 2>/dev/null
    return "${ok}"
}

# 内核是否支持 xt_string 字符串匹配
has_xt_string() {
    probe_rule "${1:-iptables}" -p tcp -m string --string noanyloc-probe --algo bm -j RETURN
}

# 内核是否支持 xt_connbytes（用于只扫描每条连接的前 N 字节）
has_connbytes() {
    probe_rule "${1:-iptables}" -m connbytes --connbytes 0:1 --connbytes-dir original --connbytes-mode bytes -j RETURN
}

# ==============================================================================
# IPSet 原子化更新与防火墙链条装载
# ==============================================================================

# 从缓存文件原子替换 IPSet: $1=集合名 $2=inet|inet6 $3=IP 列表文件
reload_ipset() {
    local set="$1" family="$2" file="$3"
    local tmp_set="${set}_tmp"
    ipset create "${tmp_set}" hash:ip family "${family}" hashsize 1024 maxelem 65536 -exist
    ipset flush "${tmp_set}"
    if [ -f "${file}" ]; then
        local ip
        while read -r ip; do
            [ -n "${ip}" ] && { ipset add "${tmp_set}" "${ip}" -exist 2>/dev/null || true; }
        done < "${file}"
    fi
    ipset create "${set}" hash:ip family "${family}" hashsize 1024 maxelem 65536 -exist
    # 原子替换：毫秒级热更新，零丢包
    ipset swap "${tmp_set}" "${set}"
    ipset destroy "${tmp_set}" 2>/dev/null || true
}

# 基础链对应的入口链
entry_chain() {
    if [ "$1" = "FORWARD" ]; then echo "${FWD_CHAIN}"; else echo "${OUT_CHAIN}"; fi
}

# 把入口链挂到 FORWARD / OUTPUT 第 1 位。
# 先插入新跳转再删除旧跳转（含旧版直接跳 NOANYLOC 的规则），替换过程中不会出现无保护的空窗。
hook_chain() {
    local tool="$1" base entry n
    for base in FORWARD OUTPUT; do
        entry=$(entry_chain "${base}")
        "${tool}" -w -I "${base}" 1 -j "${entry}"
        # iptables -S 第 1 行是 -P 策略，所以规则序号 = 行号 - 1；保留第 1 条，其余从后往前删
        for n in $("${tool}" -w -S "${base}" 2>/dev/null                 | awk -v a="-A ${base} -j ${entry}" -v b="-A ${base} -j ${CHAIN_NAME}"                       'NR > 2 && ($0 == a || $0 == b) { print NR - 1 }' | sort -rn); do
            "${tool}" -w -D "${base}" "${n}" 2>/dev/null
        done
    done
}

# 构建 FORWARD / OUTPUT 入口链: $1=iptables|ip6tables $2=ICMP 拒绝类型
# QUIC (UDP 443) 拒绝放在入口链里，以便 OUTPUT 方向可以只针对用户态进程：
# 内核 WireGuard 隧道（如 runman 独立 IP，端点端口可能就是 443）的封装包没有用户态 socket，不会被误杀。
build_entry_chains() {
    local tool="$1" icmp_reject="$2" entry
    for entry in "${FWD_CHAIN}" "${OUT_CHAIN}"; do
        "${tool}" -w -N "${entry}" 2>/dev/null || true
        "${tool}" -w -F "${entry}"
    done

    if [ "${BLOCK_QUIC}" = "1" ]; then
        "${tool}" -w -A "${FWD_CHAIN}" -p udp --dport 443 -j REJECT --reject-with "${icmp_reject}"
        if probe_rule "${tool}" -p udp -m owner --socket-exists -j RETURN; then
            "${tool}" -w -A "${OUT_CHAIN}" -p udp --dport 443 -m owner --socket-exists \
                -j REJECT --reject-with "${icmp_reject}"
        else
            log_warn "${tool}: 内核不支持 xt_owner，宿主机本机进程的 QUIC 未拦截（小鸡转发流量不受影响）。"
        fi
    fi

    "${tool}" -w -A "${FWD_CHAIN}" -j "${CHAIN_NAME}"
    "${tool}" -w -A "${OUT_CHAIN}" -j "${CHAIN_NAME}"
}

# 为单个协议族构建 NOANYLOC 链: $1=iptables|ip6tables $2=IPSet 名 $3=ICMP 拒绝类型
build_chain() {
    local tool="$1" set="$2" icmp_reject="$3"

    "${tool}" -w -N "${CHAIN_NAME}" 2>/dev/null || true
    "${tool}" -w -F "${CHAIN_NAME}"

    # 七层 SNI 字符串熔断（置于首部，精准狙击 Google 定位等共享 VIP）
    if [ "${ENABLE_SNI_BLOCK}" = "1" ]; then
        if has_xt_string "${tool}"; then
            # 只扫描每条连接上行方向的前 SNI_SCAN_BYTES 字节（TLS ClientHello 必在其中），
            # 避免对全部大流量逐包做字符串匹配，也减少误伤后续数据。
            local limit=()
            if [ "${SNI_SCAN_BYTES}" -gt 0 ]; then
                if has_connbytes "${tool}"; then
                    limit=(-m connbytes --connbytes "0:${SNI_SCAN_BYTES}" --connbytes-dir original --connbytes-mode bytes)
                else
                    log_warn "${tool}: 内核不支持 xt_connbytes，SNI 匹配将扫描全部 80/443 数据包（CPU 开销较高）。"
                fi
            fi
            local sni_domain port failed=0
            for sni_domain in ${DEFAULT_SNI_DOMAINS}; do
                for port in 443 80; do
                    "${tool}" -w -A "${CHAIN_NAME}" -p tcp --dport "${port}" "${limit[@]}" \
                        -m string --string "${sni_domain}" --algo bm \
                        -j REJECT --reject-with tcp-reset || failed=1
                done
            done
            if [ "${failed}" -eq 1 ]; then
                log_err "${tool}: 部分 SNI 规则加载失败，Google 定位拦截可能不完整！"
            fi
        else
            log_err "${tool}: 内核不支持 xt_string，七层 SNI 拦截未生效（Google 定位将无法拦截）！"
        fi
    fi

    # 四层 REJECT 规则：针对独立定位 IP 回送 RST，针对 UDP/ICMP 回送 unreachable，让客户端瞬间放弃
    "${tool}" -w -A "${CHAIN_NAME}" -m set --match-set "${set}" dst -p tcp -j REJECT --reject-with tcp-reset
    "${tool}" -w -A "${CHAIN_NAME}" -m set --match-set "${set}" dst -j REJECT --reject-with "${icmp_reject}"

    # QUIC / HTTP3 (UDP 443) 的 SNI 处于加密的 Initial 包中，字符串匹配无法识别。
    # 入口链拒绝 UDP 443，迫使客户端回落到 TCP，从而让上面的 SNI 规则生效。
    build_entry_chains "${tool}" "${icmp_reject}"

    # 挂载到 FORWARD（全体小鸡/容器）与 OUTPUT（宿主机自身）
    hook_chain "${tool}"
}

# 只用本地缓存的 IP 重建全部规则（不做 DNS 解析，供守护进程快速自愈）
load_rules() {
    load_config

    reload_ipset "${IPSET4}" inet "${CONF_DIR}/ips_v4.txt"
    build_chain iptables "${IPSET4}" icmp-port-unreachable

    if has_ipv6 && command -v ip6tables >/dev/null 2>&1; then
        reload_ipset "${IPSET6}" inet6 "${CONF_DIR}/ips_v6.txt"
        build_chain ip6tables "${IPSET6}" icmp6-port-unreachable
    fi

    save_system_rules
}

apply_rules() {
    acquire_lock
    install_dependencies
    resolve_targets

    log_info "正在注入宿主机全局 Netfilter 拦截流水线..."
    load_rules
    touch "${STATE_FILE}"
    release_lock

    log_info "宿主机全局防送中规则已成功部署并生效！"
}

# 某个协议族的规则是否完整，且 NOANYLOC 仍位于 FORWARD / OUTPUT 第 1 位
rules_healthy() {
    local tool="$1" set="$2" base
    ipset list -n "${set}" >/dev/null 2>&1 || return 1
    "${tool}" -w -S "${CHAIN_NAME}" 2>/dev/null | grep -- "--match-set ${set} " >/dev/null || return 1
    local entry
    for base in FORWARD OUTPUT; do
        entry=$(entry_chain "${base}")
        "${tool}" -w -S "${entry}" 2>/dev/null | grep -x -- "-A ${entry} -j ${CHAIN_NAME}" >/dev/null || return 1
        [ "$("${tool}" -w -S "${base}" 2>/dev/null | sed -n 2p)" = "-A ${base} -j ${entry}" ] || return 1
    done
    return 0
}

# 规则守护：runman-agent、Docker、ufw 等工具会把自己的 ACCEPT 规则插到 FORWARD 顶部，
# `nft flush ruleset`（如 nftables.service 重载）会清空整个 iptables-nft 规则集。
# 这两种情况都会让小鸡流量绕过 NOANYLOC。守护进程每分钟检查一次，发现异常立即用缓存恢复。
heal_rules() {
    [ -f "${STATE_FILE}" ] || return 0
    command -v iptables >/dev/null 2>&1 && command -v ipset >/dev/null 2>&1 || return 0

    local broken=0
    rules_healthy iptables "${IPSET4}" || broken=1
    if has_ipv6 && command -v ip6tables >/dev/null 2>&1; then
        rules_healthy ip6tables "${IPSET6}" || broken=1
    fi
    [ "${broken}" -eq 0 ] && return 0

    acquire_lock
    # 拿到锁后再确认一次 (可能刚被 apply/stop 处理过)
    if [ -f "${STATE_FILE}" ]; then
        log_warn "检测到 NOANYLOC 规则缺失或已不在 FORWARD/OUTPUT 第 1 位（可能被 runman-agent / Docker / nftables 重载改动），正在从缓存恢复..."
        load_rules
        log_info "规则已恢复。"
    fi
    release_lock
}

# ==============================================================================
# 防火墙卸载与平滑释放（杜绝任何残留与报错）
# ==============================================================================

remove_rules() {
    acquire_lock
    log_info "正在平滑卸载宿主机全局拦截规则..."

    local tool base target chain
    for tool in iptables ip6tables; do
        command -v "${tool}" >/dev/null 2>&1 || continue
        for base in FORWARD OUTPUT; do
            # 同时清理旧版 (v2.3/v2.4) 直接跳转 NOANYLOC 的规则
            for target in "$(entry_chain "${base}")" "${CHAIN_NAME}"; do
                while "${tool}" -w -C "${base}" -j "${target}" 2>/dev/null; do
                    "${tool}" -w -D "${base}" -j "${target}" 2>/dev/null || break
                done
            done
        done
        # 先删入口链（它们引用 NOANYLOC），再删 NOANYLOC
        for chain in "${FWD_CHAIN}" "${OUT_CHAIN}" "${CHAIN_NAME}"; do
            "${tool}" -w -F "${chain}" 2>/dev/null || true
            "${tool}" -w -X "${chain}" 2>/dev/null || true
        done
    done
    ipset destroy "${IPSET4}" 2>/dev/null || true
    ipset destroy "${IPSET6}" 2>/dev/null || true

    release_lock
    log_info "所有防送中规则已安全移除，宿主机已恢复原始网络转发状态。"
}

# 暂停防护：移除规则并清除“已启用”标记，定时器与开机服务随之不再加载规则
pause_protection() {
    # 先清标记再卸载，避免守护进程在两步之间把规则加回来
    rm -f "${STATE_FILE}"
    remove_rules
    log_info "防护已暂停（重启后也保持暂停），重新开启请执行 noanyloc start。"
}

# ==============================================================================
# 持久化与开机自愈服务管理
# ==============================================================================

save_system_rules() {
    mkdir -p "${CONF_DIR}/backup"
    # 严格仅备份本系统专用的 IPSet 集合，绝不扫描或导出宿主机其他软件自建的规则与集合
    if command -v ipset >/dev/null 2>&1; then
        ipset save "${IPSET4}" > "${CONF_DIR}/backup/ipset4.save" 2>/dev/null || true
        if has_ipv6; then
            ipset save "${IPSET6}" > "${CONF_DIR}/backup/ipset6.save" 2>/dev/null || true
        fi
    fi
}

setup_systemd_daemon() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "系统未检测到 Systemd，将使用 Crontab 作为定时备选方案。"
        setup_cron_fallback
        return 0
    fi

    load_config
    local hours="${UPDATE_INTERVAL_HOURS}"

    # 1. 开机自启服务：排在 runman-agent / Docker 之后，确保最后插入、位于 FORWARD 顶部。
    #    ExecStop 使用 unload：关机时只卸载规则，不清除“已启用”标记。
    cat <<EOF > "${SYSTEMD_SERVICE}"
[Unit]
Description=NoAnyLoc Host Level Anti-Relocation Protection
After=network-online.target nftables.service runman-agent.service docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SCRIPT_PATH} boot
ExecStop=${SCRIPT_PATH} unload

[Install]
WantedBy=multi-user.target
EOF

    # 2. 定时保鲜服务与定时器（重新解析 DNS）
    cat <<EOF > "${SYSTEMD_TIMER_SERVICE}"
[Unit]
Description=NoAnyLoc Dynamic IP Resolver Updater
After=network-online.target

[Service]
Type=oneshot
ExecStart=${SCRIPT_PATH} update
EOF

    cat <<EOF > "${SYSTEMD_TIMER}"
[Unit]
Description=Periodically Refresh NoAnyLoc Anti-Relocation IP Sets

[Timer]
OnBootSec=10min
OnUnitActiveSec=${hours}h

[Install]
WantedBy=timers.target
EOF

    # 3. 规则顺序守护（每分钟检查，被挤下顶部或被清空时立即恢复）
    cat <<EOF > "${SYSTEMD_HEAL_SERVICE}"
[Unit]
Description=NoAnyLoc Rule Order Guard

[Service]
Type=oneshot
ExecStart=${SCRIPT_PATH} heal
EOF

    cat <<EOF > "${SYSTEMD_HEAL_TIMER}"
[Unit]
Description=Keep NoAnyLoc rules at the top of FORWARD/OUTPUT

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable noanyloc.service >/dev/null 2>&1
    systemctl enable noanyloc-update.timer noanyloc-heal.timer >/dev/null 2>&1
    systemctl restart noanyloc-update.timer noanyloc-heal.timer >/dev/null 2>&1

    log_info "Systemd 开机服务、定时刷新 (${hours} 小时/次) 与规则顺序守护 (每分钟) 已启用！"
}

disable_systemd_daemon() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now noanyloc-update.timer noanyloc-heal.timer >/dev/null 2>&1 || true
        systemctl disable --now noanyloc.service >/dev/null 2>&1 || true
        rm -f "${SYSTEMD_SERVICE}" "${SYSTEMD_TIMER}" "${SYSTEMD_TIMER_SERVICE}" \
              "${SYSTEMD_HEAL_SERVICE}" "${SYSTEMD_HEAL_TIMER}"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if crontab -l 2>/dev/null | grep "${SCRIPT_PATH}" >/dev/null; then
        crontab -l 2>/dev/null | grep -v "${SCRIPT_PATH}" | crontab - 2>/dev/null || true
    fi
    log_info "后台守护与定时任务已注销。"
}

setup_cron_fallback() {
    load_config
    local hours="${UPDATE_INTERVAL_HOURS}"

    (crontab -l 2>/dev/null | grep -v "${SCRIPT_PATH}"
     echo "0 */${hours} * * * ${SCRIPT_PATH} update >/dev/null 2>&1"
     echo "* * * * * ${SCRIPT_PATH} heal >/dev/null 2>&1"
     echo "@reboot sleep 30 && ${SCRIPT_PATH} boot >/dev/null 2>&1") | crontab -
    log_info "Crontab 定时刷新 (每 ${hours} 小时) 与规则守护 (每分钟) 已设置。"
}

# ==============================================================================
# 全景送中健康体检引擎 (Diagnosis Engine)
# ==============================================================================

diagnose_relocation_status() {
    echo ""
    echo -e "${CYAN}${BOLD}================================================================${NC}"
    echo -e "${CYAN}${BOLD}           宿主机 IP 全景“送中”健康体检报告                     ${NC}"
    echo -e "${CYAN}${BOLD}================================================================${NC}"
    echo -e "正在向海外各大厂检测探针发起穿透测试，请稍候...\n"

    # 1. 基础 IP 与 ASN
    local ip_info
    ip_info=$(curl -s4m 5 https://ipinfo.io/json 2>/dev/null)
    local ip=$(echo "${ip_info}" | grep -o '"ip": *"[^"]*"' | cut -d'"' -f4)
    local country=$(echo "${ip_info}" | grep -o '"country": *"[^"]*"' | cut -d'"' -f4)
    local city=$(echo "${ip_info}" | grep -o '"city": *"[^"]*"' | cut -d'"' -f4)
    local org=$(echo "${ip_info}" | grep -o '"org": *"[^"]*"' | cut -d'"' -f4)

    echo -e "${BOLD}【1. IP 基础档案与机房属性】${NC}"
    echo -e "  * 当前公网 IP : ${GREEN}${ip:-未知}${NC}"
    echo -e "  * 注册归属地  : ${GREEN}${country:-未知} - ${city:-未知}${NC}"
    echo -e "  * 运营商/ASN  : ${GREEN}${org:-未知}${NC}"
    echo ""

    # 2. Google 搜索引擎及位置标签测试
    echo -e "${BOLD}【2. Google 搜索服务与位置标签检测】${NC}"
    local g_res
    g_res=$(curl -s4ILm 5 "https://www.google.com" 2>/dev/null)
    local g_loc=$(echo "${g_res}" | grep -i "^location:" | tr -d '\r' | awk '{print $2}')
    
    if echo "${g_loc}" | grep -qi "google.com.hk"; then
        echo -e "  * 首页跳转检测: ${RED}[送中高危]${NC} 自动重定向至 google.com.hk (香港/大陆特征)"
    else
        echo -e "  * 首页跳转检测: ${GREEN}[正常]${NC} 正常停留在 google.com 国际站"
    fi

    # 探测搜索底栏物理位置 (兼顾中英文返回内容)
    local g_page
    g_page=$(curl -s4m 5 "https://www.google.com/search?q=my+location" -H "User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64)" 2>/dev/null)
    local detected_loc
    detected_loc=$(echo "${g_page}" | grep -oE '(来自您的(互联网地址|IP 地址|设备)|From your (IP address|device|Internet location))' -A 1 | tail -n1 | sed -e 's/<[^>]*>//g' | tr -d '\n\r ')
    if [ -z "${detected_loc}" ]; then
        detected_loc=$(echo "${g_page}" | grep -oE '([A-Z][a-z]+,[ ]*)*(China|Beijing|Shanghai|Guangdong|Shenzhen|Guangzhou|Hangzhou|Chengdu)' | head -n1)
    fi

    if echo "${g_page}" | grep -qiE "(中国|Guangdong|Beijing|Shanghai|Shenzhen|Guangzhou|Hangzhou|Chengdu|China)"; then
        echo -e "  * 底栏地理位置: ${RED}[已被送中]${NC} Google 底栏标注地检测到中国大陆特征: ${detected_loc:-中国}"
    else
        echo -e "  * 底栏地理位置: ${GREEN}[正常/无大陆标记]${NC} 当前标注为海外正常区域"
    fi
    echo ""

    # 3. YouTube 区域归属与功能完整性
    echo -e "${BOLD}【3. YouTube 流媒体区域与高级权限检测】${NC}"
    local yt_trace
    yt_trace=$(curl -s4m 5 "https://www.youtube.com" 2>/dev/null | grep -o '"countryCode":"[A-Z]*"' | head -n1 | cut -d'"' -f4)
    if [ "${yt_trace}" = "CN" ]; then
        echo -e "  * 归属国家代码: ${RED}[已被送中: CN]${NC} (画中画/后台播放将失效，版权库受限)"
    elif [ -n "${yt_trace}" ]; then
        echo -e "  * 归属国家代码: ${GREEN}[正常: ${yt_trace}]${NC} (支持后台播放与 YouTube Premium 完整功能)"
    else
        echo -e "  * 归属国家代码: ${YELLOW}[检测超时或未返回]${NC}"
    fi
    echo ""

    # 4. Cloudflare CDN 边缘识别
    echo -e "${BOLD}【4. Cloudflare 边缘定位检测】${NC}"
    local cf_trace
    cf_trace=$(curl -s4m 5 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null)
    local cf_loc=$(echo "${cf_trace}" | grep "^loc=" | cut -d'=' -f2)
    local cf_warp=$(echo "${cf_trace}" | grep "^warp=" | cut -d'=' -f2)
    if [ "${cf_loc}" = "CN" ]; then
        echo -e "  * Cloudflare 判定: ${RED}[已被送中: CN]${NC}"
    elif [ -n "${cf_loc}" ]; then
        echo -e "  * Cloudflare 判定: ${GREEN}[海外正常: ${cf_loc}]${NC} (WARP状态: ${cf_warp:-off})"
    else
        echo -e "  * Cloudflare 判定: ${YELLOW}[检测超时]${NC}"
    fi
    echo ""

    # 5. 防护体系拦截实测 (验证当前本机是否成功拦截)
    echo -e "${BOLD}【5. 本机当前防护拦截实战测试】${NC}"
    local test_res
    test_res=$(curl -s4m 3 -I "https://geolocation.googleapis.com" 2>&1 || true)
    if echo "${test_res}" | grep -qE "(Connection refused|Failed to connect|timed out|reset)"; then
        echo -e "  * 定位 API 阻断: ${GREEN}[拦截成功 - 流量已被拒绝或切断]${NC}"
    else
        echo -e "  * 定位 API 阻断: ${YELLOW}[未被拦截或规则尚未加载]${NC}"
    fi

    echo -e "${CYAN}================================================================${NC}\n"
    read -r -p "按回车键返回主菜单..."
}

# ==============================================================================
# 状态监控与防火墙命中统计
# ==============================================================================

show_detailed_status() {
    while true; do
        clear
        echo -e "${CYAN}${BOLD}================================================================================${NC}"
        echo -e "${CYAN}${BOLD}           NoAnyLoc-Host 防火墙实时拦截战报与命中统计面板 (Dashboard)           ${NC}"
        echo -e "${CYAN}${BOLD}================================================================================${NC}"

        local count_v4="0"
        local count_v6="0"
        if command -v ipset >/dev/null 2>&1; then
            count_v4=$(ipset list "${IPSET4}" 2>/dev/null | grep -E '^Number of entries:' | awk '{print $4}' || echo "0")
            count_v6=$(ipset list "${IPSET6}" 2>/dev/null | grep -E '^Number of entries:' | awk '{print $4}' || echo "0")
        fi

        # 解析 IPv4 数据包与字节统计
        local v4_lines=""
        local v4_total_pkts=0
        local v4_total_bytes=0
        local v4_active=0

        if iptables -L "${CHAIN_NAME}" -v -n -x >/dev/null 2>&1; then
            v4_active=1
            v4_lines=$(for c in "${FWD_CHAIN}" "${OUT_CHAIN}" "${CHAIN_NAME}"; do
                iptables -L "${c}" -v -n -x 2>/dev/null | tail -n +3
            done | awk -v j="${CHAIN_NAME}" '$3 != j')
            while read -r pkts bytes rest; do
                if [[ "${pkts}" =~ ^[0-9]+$ ]]; then
                    v4_total_pkts=$((v4_total_pkts + pkts))
                    v4_total_bytes=$((v4_total_bytes + bytes))
                fi
            done <<< "${v4_lines}"
        fi

        # 解析 IPv6 数据包与字节统计
        local v6_lines=""
        local v6_total_pkts=0
        local v6_total_bytes=0
        local v6_active=0

        if has_ipv6 && command -v ip6tables >/dev/null 2>&1 && ip6tables -L "${CHAIN_NAME}" -v -n -x >/dev/null 2>&1; then
            v6_active=1
            v6_lines=$(for c in "${FWD_CHAIN}" "${OUT_CHAIN}" "${CHAIN_NAME}"; do
                ip6tables -L "${c}" -v -n -x 2>/dev/null | tail -n +3
            done | awk -v j="${CHAIN_NAME}" '$3 != j')
            while read -r pkts bytes rest; do
                if [[ "${pkts}" =~ ^[0-9]+$ ]]; then
                    v6_total_pkts=$((v6_total_pkts + pkts))
                    v6_total_bytes=$((v6_total_bytes + bytes))
                fi
            done <<< "${v6_lines}"
        fi

        local grand_total_pkts=$((v4_total_pkts + v6_total_pkts))
        local grand_total_bytes=$((v4_total_bytes + v6_total_bytes))
        local fmt_grand_bytes=$(format_bytes "${grand_total_bytes}")
        local fmt_v4_bytes=$(format_bytes "${v4_total_bytes}")
        local fmt_v6_bytes=$(format_bytes "${v6_total_bytes}")

        echo -e " ${BOLD}【核心拦截战报总览】${NC}"
        echo -e "  * 累计成功阻断定位次数 : ${GREEN}${BOLD}${grand_total_pkts} 次${NC} (已为宿主机及全部容器小鸡击落 ${grand_total_pkts} 次潜在定位上报)"
        echo -e "  * 累计物理阻断定位流量 : ${GREEN}${BOLD}${fmt_grand_bytes}${NC}"
        echo -e "  * 防护总闸门实时状态   : $([ "${v4_active}" -eq 1 ] && echo -e "${GREEN}[ 运行中 / ACTIVE - 保护中 ]${NC}" || echo -e "${RED}[ 未激活 / INACTIVE ]${NC}")"
        echo -e "  * 内存拦截规则池规模   : IPv4: ${CYAN}${count_v4:-0}${NC} 个节点 | IPv6: ${CYAN}${count_v6:-0}${NC} 个节点"
        echo -e " --------------------------------------------------------------------------------"

        echo -e " ${BOLD}【IPv4 细分规则拦截战报 (详细命中)】${NC}"
        if [ "${v4_active}" -eq 1 ]; then
            while read -r pkts bytes target prot opt in_if out_if src dst rest; do
                [ -z "${pkts}" ] && continue
                local tag="[扩展规则]"
                local desc="自定义扩展规则"
                if echo "${rest}" | grep -q "udp dpt:443"; then
                    tag="[QUIC-UDP443]"
                    desc="QUIC/HTTP3 拒绝 (迫使回落 TCP 以便 SNI 识别)"
                    echo "${rest}" | grep -q "owner" && desc="${desc} · 宿主机进程"
                elif echo "${rest}" | grep -q "match-set.*tcp-reset"; then
                    tag="[IPSet-TCP]"
                    desc="独立定位目标池 (四层 TCP 握手秒级熔断)"
                elif echo "${rest}" | grep -q "match-set.*icmp"; then
                    tag="[IPSet-UDP]"
                    desc="独立定位目标池 (四层 UDP/ICMP 阻断)"
                elif echo "${rest}" | grep -q "geolocation.googleapis.com"; then
                    tag="[SNI-Google-Geo]"
                    desc="Google 定位 API (七层 SNI 精准熔断 · 保护Play)"
                elif echo "${rest}" | grep -q "geocode.googleapis.com"; then
                    tag="[SNI-Google-Code]"
                    desc="Google 地理编码 (七层 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "locationhistory"; then
                    tag="[SNI-Google-LocHist]"
                    desc="Google 位置历史/时间轴 (七层 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "userlocation.googleapis.com"; then
                    tag="[SNI-Google-UserLoc]"
                    desc="Google 用户实时网络定位 (七层 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "semanticlocation"; then
                    tag="[SNI-Google-Semantic]"
                    desc="Google 语义位置识别 (七层 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "gs-loc-cn.apple.com"; then
                    tag="[SNI-Apple-CN]"
                    desc="Apple 中国专属定位 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "gs-loc.apple.com"; then
                    tag="[SNI-Apple-Global]"
                    desc="Apple 全球定位服务 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "\.ls\.apple\.com"; then
                    tag="[SNI-Apple-LS]"
                    desc="Apple 位置子域全通配 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "maps-api.apple.com"; then
                    tag="[SNI-AppleMap]"
                    desc="Apple 地图定位服务 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "location.services.mozilla.com"; then
                    tag="[SNI-Mozilla]"
                    desc="Mozilla MLS 定位 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "location.microsoft.com"; then
                    tag="[SNI-MS-Location]"
                    desc="Windows 位置服务 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "inference.location.live.net"; then
                    tag="[SNI-MS-Inference]"
                    desc="Windows 位置推断 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "beacondb.net"; then
                    tag="[SNI-BeaconDB]"
                    desc="开源 BeaconDB 定位 (七层 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "skyhookwireless.com"; then
                    tag="[SNI-Skyhook]"
                    desc="高通/Skyhook 定位 (七层 SNI 握手熔断)"
                fi
                local rule_bytes
                rule_bytes=$(format_bytes "${bytes}")
                echo -e "  * ${CYAN}${tag}${NC} ${desc} : 成功拦截 ${GREEN}${BOLD}${pkts} 次${NC} (阻断数据: ${GREEN}${rule_bytes}${NC})"
            done <<< "${v4_lines}"

            echo ""
            echo -e "  * IPv4 统计小计: 累计拦截 ${GREEN}${BOLD}${v4_total_pkts} 次${NC} | 累计丢弃定位流量 ${GREEN}${BOLD}${fmt_v4_bytes}${NC}"
        else
            echo -e "  ${YELLOW}未检测到 IPv4 NOANYLOC 规则链，防护尚未开启。${NC}"
        fi
        echo -e " --------------------------------------------------------------------------------"

        if has_ipv6 && [ "${v6_active}" -eq 1 ]; then
            echo -e " ${BOLD}【IPv6 细分规则拦截战报 (详细命中)】${NC}"
            while read -r pkts bytes target prot opt in_if out_if src dst rest; do
                [ -z "${pkts}" ] && continue
                local tag="[IPv6-扩展]"
                local desc="IPv6 自定义拦截规则"
                if echo "${rest}" | grep -q "udp dpt:443"; then
                    tag="[IPv6-QUIC]"
                    desc="IPv6 QUIC/HTTP3 拒绝 (迫使回落 TCP)"
                elif echo "${rest}" | grep -q "match-set.*tcp-reset"; then
                    tag="[IPv6-TCP]"
                    desc="IPv6 IPSet 独立定位池 (TCP 握手秒级熔断)"
                elif echo "${rest}" | grep -q "match-set.*icmp"; then
                    tag="[IPv6-ICMP]"
                    desc="IPv6 IPSet 独立定位池 (ICMPv6 阻断)"
                elif echo "${rest}" | grep -q "geolocation.googleapis.com"; then
                    tag="[IPv6-Google-Geo]"
                    desc="Google 定位 API (IPv6 SNI 精准熔断 · 保护Play)"
                elif echo "${rest}" | grep -q "geocode.googleapis.com"; then
                    tag="[IPv6-Google-Code]"
                    desc="Google 地理编码 (IPv6 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "locationhistory"; then
                    tag="[IPv6-Google-LocHist]"
                    desc="Google 位置历史/时间轴 (IPv6 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "userlocation.googleapis.com"; then
                    tag="[IPv6-Google-UserLoc]"
                    desc="Google 用户实时网络定位 (IPv6 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "semanticlocation"; then
                    tag="[IPv6-Google-Semantic]"
                    desc="Google 语义位置识别 (IPv6 SNI 精准熔断)"
                elif echo "${rest}" | grep -q "gs-loc-cn.apple.com"; then
                    tag="[IPv6-Apple-CN]"
                    desc="Apple 中国专属定位 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "gs-loc.apple.com"; then
                    tag="[IPv6-Apple-Global]"
                    desc="Apple 全球定位服务 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "\.ls\.apple\.com"; then
                    tag="[IPv6-Apple-LS]"
                    desc="Apple 位置子域全通配 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "maps-api.apple.com"; then
                    tag="[IPv6-AppleMap]"
                    desc="Apple 地图定位服务 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "location.services.mozilla.com"; then
                    tag="[IPv6-Mozilla]"
                    desc="Mozilla MLS 定位 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "location.microsoft.com"; then
                    tag="[IPv6-MS-Location]"
                    desc="Windows 位置服务 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "inference.location.live.net"; then
                    tag="[IPv6-MS-Inference]"
                    desc="Windows 位置推断 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "beacondb.net"; then
                    tag="[IPv6-BeaconDB]"
                    desc="开源 BeaconDB 定位 (IPv6 SNI 握手熔断)"
                elif echo "${rest}" | grep -q "skyhookwireless.com"; then
                    tag="[IPv6-Skyhook]"
                    desc="高通/Skyhook 定位 (IPv6 SNI 握手熔断)"
                fi
                local rule_bytes
                rule_bytes=$(format_bytes "${bytes}")
                echo -e "  * ${CYAN}${tag}${NC} ${desc} : 成功拦截 ${GREEN}${BOLD}${pkts} 次${NC} (阻断数据: ${GREEN}${rule_bytes}${NC})"
            done <<< "${v6_lines}"

            echo ""
            echo -e "  * IPv6 统计小计: 累计拦截 ${GREEN}${BOLD}${v6_total_pkts} 次${NC} | 累计丢弃定位流量 ${GREEN}${BOLD}${fmt_v6_bytes}${NC}"
            echo -e " --------------------------------------------------------------------------------"
        fi

        echo -e "${CYAN}${BOLD}================================================================================${NC}"
        echo -e "  ${BOLD}[C]${NC} 清零统计计数器 (重置数据包统计)   ${BOLD}[R]${NC} 实时刷新   ${BOLD}[回车键]${NC} 返回主菜单"
        echo -e "${CYAN}${BOLD}================================================================================${NC}"
        read -r -p "请选择操作 [c/r/回车]: " op_act
        case "${op_act}" in
            [cC])
                iptables -Z "${CHAIN_NAME}" 2>/dev/null || true
                if has_ipv6 && command -v ip6tables >/dev/null 2>&1; then
                    ip6tables -Z "${CHAIN_NAME}" 2>/dev/null || true
                fi
                log_info "所有拦截计数器已成功清零重置！"
                sleep 1
                ;;
            [rR])
                continue
                ;;
            *)
                break
                ;;
        esac
    done
}

# ==============================================================================
# 在线更新升级功能 (从 GitHub 官方仓库拉取最新版)
# ==============================================================================

update_self() {
    clear
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${CYAN}${BOLD}           NoAnyLoc-Host 在线检查与更新 (GitHub 仓库直连)             ${NC}"
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "  当前本地版本 : ${GREEN}${SCRIPT_VERSION}${NC}"
    echo -e "  开源仓库     : ${CYAN}${GITHUB_REPO_URL}${NC}"
    echo -e "  正在连接 GitHub 检索最新版本，请稍候...\n"

    local tmp_dir tmp_new
    tmp_dir=$(mktemp -d /tmp/noanyloc-update.XXXXXX) || { log_err "无法创建临时目录"; return 1; }
    tmp_new="${tmp_dir}/noanyloc.sh"

    # 只从 GitHub 直连拉取（HTTPS），不使用第三方加速镜像
    if ! curl -fsSL --proto '=https' -m 15 "${GITHUB_RAW_URL}" -o "${tmp_new}" 2>/dev/null || [ ! -s "${tmp_new}" ]; then
        log_err "从 GitHub 获取最新脚本失败，请检查宿主机外网网络连通性！"
        rm -rf "${tmp_dir}"
        read -r -p "按回车键返回主菜单..."
        return 1
    fi

    # 基本格式检查（不是安全校验：真正的校验是下面由你核对 SHA256 与变更）
    if ! head -n1 "${tmp_new}" | grep -q '^#!/usr/bin/env bash' || ! bash -n "${tmp_new}" 2>/dev/null; then
        log_err "下载到的文件不是有效的 Bash 脚本，已终止更新！"
        rm -rf "${tmp_dir}"
        read -r -p "按回车键返回主菜单..."
        return 1
    fi

    echo -e "  下载文件 SHA256 : ${YELLOW}$(sha256sum "${tmp_new}" | awk '{print $1}')${NC}"
    if [ -f "${SCRIPT_PATH}" ] && command -v diff >/dev/null 2>&1; then
        echo -e "  与本地版本差异 : $(diff "${SCRIPT_PATH}" "${tmp_new}" | grep -c '^[<>]') 行"
    fi
    echo -e "  ${YELLOW}更新脚本将以 root 身份运行。请先在 GitHub 上核对该 SHA256 / 提交记录再确认。${NC}"

    # 提取远程版本号
    local remote_version
    remote_version=$(grep -E '^SCRIPT_VERSION=' "${tmp_new}" | head -n1 | cut -d'"' -f2)
    [ -z "${remote_version}" ] && remote_version="最新版"

    echo -e "  最新远程版本 : ${GREEN}${remote_version}${NC}"
    echo ""

    local prompt="确认安装此版本？(y/N): "
    if [ "${remote_version}" = "${SCRIPT_VERSION}" ]; then
        prompt="当前已经是最新版本 (${SCRIPT_VERSION})，是否仍然覆盖安装？(y/N): "
    fi
    read -r -p "${prompt}" confirm_up
    if [[ ! "${confirm_up}" =~ ^[yY]$ ]]; then
        log_info "已取消更新。"
        rm -rf "${tmp_dir}"
        sleep 1
        return 0
    fi

    log_info "正在覆盖安装新版本..."
    # 只覆盖系统全局命令 /usr/local/bin/noanyloc，不改动你手里的源码副本
    install -m 0755 "${tmp_new}" "${SCRIPT_PATH}"
    rm -rf "${tmp_dir}"
    echo ""
    log_info "NoAnyLoc 系统已成功平滑升级至 ${remote_version}！"

    read -r -p "是否立即用新版本重载防送中规则？(Y/n): " reload_rules
    if [[ ! "${reload_rules}" =~ ^[nN]$ ]]; then
        # 用新脚本执行（当前进程里仍是旧代码）
        "${SCRIPT_PATH}" start
    fi

    read -r -p "升级完成！按回车键返回主菜单..."
}

# ==============================================================================
# 配置管理菜单 (修改更新间隔 / 开关 SNI)
# ==============================================================================

# 写入单个配置项（旧版配置文件缺少该字段时自动追加）
set_config() {
    local key="$1" value="$2"
    if grep -q "^${key}=" "${CONFIG_FILE}" 2>/dev/null; then
        sed -i "s/^${key}=.*/${key}=${value}/" "${CONFIG_FILE}"
    else
        echo "${key}=${value}" >> "${CONFIG_FILE}"
    fi
}

# 配置变更后：若防护处于开启状态，则用缓存立即重建规则
reload_if_enabled() {
    if [ -f "${STATE_FILE}" ]; then
        acquire_lock
        load_rules
        release_lock
        log_info "规则已按新配置重新加载。"
    else
        log_info "防护当前处于暂停状态，下次开启时生效。"
    fi
}

on_off() {
    if [ "$1" = "1" ]; then echo -e "${GREEN}开启${NC}"; else echo -e "${RED}关闭${NC}"; fi
}

configure_settings() {
    clear
    echo -e "${CYAN}${BOLD}================================================================${NC}"
    echo -e "${CYAN}${BOLD}               NoAnyLoc 守护参数与更新周期配置                  ${NC}"
    echo -e "${CYAN}${BOLD}================================================================${NC}"

    load_config

    echo -e "当前配置:"
    echo -e "  1. 自动保鲜 IP 池刷新周期: ${GREEN}${UPDATE_INTERVAL_HOURS} 小时${NC}"
    echo -e "  2. 高级 SNI 字符串阻断 (xt_string): $(on_off "${ENABLE_SNI_BLOCK}")"
    echo -e "  3. 拒绝 QUIC / UDP 443 (迫使回落 TCP): $(on_off "${BLOCK_QUIC}")"
    echo -e "     SNI 扫描范围: 每条连接前 ${SNI_SCAN_BYTES} 字节 (在 ${CONFIG_FILE} 中修改 SNI_SCAN_BYTES)"
    echo ""
    echo -e "  [1] 修改刷新周期 (小时)"
    echo -e "  [2] 切换 SNI 字符串过滤开关"
    echo -e "  [3] 切换 QUIC (UDP 443) 拒绝开关"
    echo -e "  [0] 返回主菜单"
    echo ""
    read -r -p "请输入选项 [0-3]: " cfg_opt
    case "${cfg_opt}" in
        1)
            read -r -p "请输入新的刷新间隔小时数 (建议 1-12 小时): " new_h
            if [[ "${new_h}" =~ ^[0-9]+$ ]] && [ "${new_h}" -gt 0 ]; then
                set_config UPDATE_INTERVAL_HOURS "${new_h}"
                setup_systemd_daemon
                log_info "更新周期已修改为 ${new_h} 小时，定时器已重载！"
            else
                log_warn "输入无效，必须是正整数。"
            fi
            sleep 1.5
            ;;
        2)
            if [ "${ENABLE_SNI_BLOCK}" = "1" ]; then
                set_config ENABLE_SNI_BLOCK 0
                log_info "已关闭 SNI 过滤。"
            else
                set_config ENABLE_SNI_BLOCK 1
                log_info "已开启 SNI 过滤。"
            fi
            reload_if_enabled
            sleep 1.5
            ;;
        3)
            if [ "${BLOCK_QUIC}" = "1" ]; then
                set_config BLOCK_QUIC 0
                log_warn "已关闭 QUIC 拒绝：走 QUIC 的 Google 定位请求将无法被 SNI 规则识别。"
            else
                set_config BLOCK_QUIC 1
                log_info "已开启 QUIC 拒绝。"
            fi
            reload_if_enabled
            sleep 1.5
            ;;
        *)
            return 0
            ;;
    esac
}

# ==============================================================================
# 完全卸载清理
# ==============================================================================

uninstall_all() {
    clear
    echo -e "${RED}${BOLD}================================================================${NC}"
    echo -e "${RED}${BOLD}                 NoAnyLoc-Host 系统完全卸载                     ${NC}"
    echo -e "${RED}${BOLD}================================================================${NC}"
    read -r -p "确定要彻底卸载 NoAnyLoc 并清除所有防火墙规则与自启服务吗？(y/N): " confirm
    if [[ ! "${confirm}" =~ ^[yY]$ ]]; then
        log_info "操作已取消。"
        sleep 1
        return 0
    fi

    disable_systemd_daemon
    remove_rules
    rm -rf "${CONF_DIR}"
    rm -rf /tmp/noanyloc.* /tmp/noanyloc-update.* 2>/dev/null || true
    rm -f "${LOCK_FILE}" "${SCRIPT_PATH}"

    echo ""
    log_info "NoAnyLoc 系统、防火墙规则、定时服务、配置文件及 ${SCRIPT_PATH} 已彻底清除。"
    log_info "（你手动下载/克隆的源码副本不会被删除。）"
    exit 0
}

# ==============================================================================
# 交互式主菜单
# ==============================================================================

main_menu() {
    check_root
    check_os
    init_env
    detect_host_network

    while true; do
        clear
        # 实时检测运行状态
        local is_active=0
        if iptables -C FORWARD -j "${FWD_CHAIN}" 2>/dev/null; then
            is_active=1
        fi
        local order_status="${RED}${FWD_CHAIN} 不在 FORWARD 第 1 位，小鸡流量可能被上方 ACCEPT 放行！${NC}"
        if [ "$(iptables -w -S FORWARD 2>/dev/null | sed -n 2p)" = "-A FORWARD -j ${FWD_CHAIN}" ]; then
            order_status="${GREEN}FORWARD 第 1 位 (正常)${NC}"
        fi
        if iptables -w -S FORWARD 2>/dev/null | grep -- '--comment runman' >/dev/null; then
            order_status="${order_status} ${CYAN}[检测到 runman-agent]${NC}"
        fi

        local v4_count="0"
        local v6_count="0"
        if command -v ipset >/dev/null 2>&1; then
            v4_count=$(ipset list "${IPSET4}" 2>/dev/null | grep -E '^Number of entries:' | awk '{print $4}' || echo "0")
            v6_count=$(ipset list "${IPSET6}" 2>/dev/null | grep -E '^Number of entries:' | awk '{print $4}' || echo "0")
        fi

        local timer_status="${RED}未启用${NC}"
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet noanyloc-update.timer 2>/dev/null; then
            timer_status="${GREEN}已启用 (Systemd Timer 自动保鲜)${NC}"
            if systemctl is-active --quiet noanyloc-heal.timer 2>/dev/null; then
                timer_status="${timer_status} ${GREEN}+ 规则顺序守护${NC}"
            else
                timer_status="${timer_status} ${YELLOW}(规则顺序守护未运行，请选 1 重新开启)${NC}"
            fi
        elif crontab -l 2>/dev/null | grep "${SCRIPT_PATH}" >/dev/null; then
            timer_status="${GREEN}已启用 (Crontab 自动保鲜)${NC}"
        fi

        echo -e "${CYAN}${BOLD}======================================================================${NC}"
        echo -e "${CYAN}${BOLD}        NoAnyLoc-Host 宿主机全局防送中系统 (Debian/Ubuntu 专属)       ${NC}"
        echo -e "${CYAN}${BOLD}      专为 Debian / Ubuntu (含 Proxmox VE) 宿主机打造 | 纯 Shell 打造 ${NC}"
        echo -e "${CYAN}${BOLD}======================================================================${NC}"
        echo -e " ${BOLD}【宿主机网络信息】${NC}"
        echo -e "  * 公网 IPv4 地址 : ${GREEN}${HOST_IPV4}${NC}"
        echo -e "  * 公网 IPv6 状态 : ${GREEN}${HOST_IPV6}${NC}"
        echo -e "  * 出网物理网卡   : ${CYAN}${HOST_DEFAULT_IF}${NC}"
        echo -e "  * 容器网桥设备   : ${CYAN}${HOST_BRIDGES}${NC}"
        echo -e " --------------------------------------------------------------------"
        echo -e " ${BOLD}【防护状态监控】${NC}"
        if [ "${is_active}" -eq 1 ]; then
            echo -e "  * 拦截总闸门状态 : ${GREEN}${BOLD}[ 运行中 / ACTIVE - 保护全部小鸡出网 ]${NC}"
        else
            echo -e "  * 拦截总闸门状态 : ${RED}${BOLD}[ 已暂停 / INACTIVE - 未拦截 ]${NC}"
        fi
        echo -e "  * 当前规则条目数 : IPv4: ${GREEN}${v4_count:-0}${NC} 条 | IPv6: ${GREEN}${v6_count:-0}${NC} 条"
        echo -e "  * 动态保鲜守护   : ${timer_status}"
        echo -e "  * 拦截受控链条   : FORWARD (全体容器小鸡) + OUTPUT (宿主机本机)"
        if [ "${is_active}" -eq 1 ]; then
            echo -e "  * 规则优先级     : ${order_status}"
        fi
        echo -e "${CYAN}${BOLD}======================================================================${NC}"
        echo -e "  ${BOLD}1.${NC} 开启 / 重载 宿主机全局防送中 (一键构建双栈拦截规则链)"
        echo -e "  ${BOLD}2.${NC} 暂停 / 解除 全局防护 (安全清退，不残留任何内核规则)"
        echo -e "  ${BOLD}3.${NC} 立即强制刷新 IP 资产池 (多路 DNS 并发解析并原子替换)"
        echo -e "  ${BOLD}4.${NC} 运行【全景送中健康体检】(深度探测 Google/YouTube/Cloudflare)"
        echo -e "  ${BOLD}5.${NC} 配置自动保鲜守护参数 (修改刷新周期 / 调整 SNI 阻断)"
        echo -e "  ${BOLD}6.${NC} 查看【实时拦截战报与命中统计】(详细阻断次数与可视化仪表盘)"
        echo -e "  ${BOLD}7.${NC} 检查并在线更新脚本 (从 GitHub 仓库拉取，需核对后确认)"
        echo -e "  ${BOLD}8.${NC} 彻底卸载此脚本与所有自启服务"
        echo -e "  ${BOLD}0.${NC} 退出控制台"
        echo -e "${CYAN}${BOLD}======================================================================${NC}"
        read -r -p "请选择操作 [0-8]: " choice

        case "${choice}" in
            1)
                apply_rules
                setup_systemd_daemon
                read -r -p "按回车键继续..."
                ;;
            2)
                pause_protection
                read -r -p "按回车键继续..."
                ;;
            3)
                apply_rules
                read -r -p "按回车键继续..."
                ;;
            4)
                diagnose_relocation_status
                ;;
            5)
                configure_settings
                ;;
            6)
                show_detailed_status
                ;;
            7)
                update_self
                ;;
            8)
                uninstall_all
                ;;
            0)
                echo "退出脚本。"
                exit 0
                ;;
            *)
                log_warn "无效选项，请输入 0-8。"
                sleep 1
                ;;
        esac
    done
}

# ==============================================================================
# 命令行参数快捷调用支持 (支持自动化脚本与定时器调用)
# ==============================================================================

check_root
check_os
init_env
if [ "${NEED_UNIT_UPGRADE:-0}" = "1" ]; then
    log_info "检测到旧版安装，正在升级 systemd 单元（加入规则顺序守护）..."
    setup_systemd_daemon
fi

case "${1:-}" in
    start|enable)
        apply_rules
        setup_systemd_daemon
        ;;
    stop|disable)
        pause_protection
        ;;
    restart|reload)
        remove_rules
        apply_rules
        setup_systemd_daemon
        ;;
    update|refresh)
        # 定时器调用：防护处于暂停状态时不做任何事
        if [ -f "${STATE_FILE}" ]; then
            apply_rules
        else
            log_info "防护处于暂停状态，跳过刷新（开启请执行 noanyloc start）。"
        fi
        ;;
    heal)
        # 规则顺序守护（每分钟由定时器调用）
        heal_rules
        ;;
    boot)
        # 开机服务调用：仅在防护处于开启状态时加载规则
        if [ -f "${STATE_FILE}" ]; then
            apply_rules
        fi
        ;;
    unload)
        # 关机服务调用：卸载规则但保留“已启用”标记，开机后自动恢复
        remove_rules
        ;;
    upgrade|update-self)
        update_self
        ;;
    status|stats|log)
        detect_host_network
        show_detailed_status
        ;;
    test|check)
        detect_host_network
        diagnose_relocation_status
        ;;
    uninstall)
        uninstall_all
        ;;
    *)
        main_menu
        ;;
esac
