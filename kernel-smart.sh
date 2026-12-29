#!/usr/bin/env bash

# stdin 处理（安全版，原 `exec </dev/tty` 在 curl|bash 下是灾难）：
# - curl|bash 时脚本本身从 stdin 读取，此时绝不能 exec </dev/tty，
#   否则 bash 会从键盘继续读"脚本剩余部分"：后面 1500 行永不执行，且用户击键会被当成命令执行
# - 文件运行但 stdin 非 tty 时，重定向到 /dev/tty 保证 read 正常
# 注意：[ -c /dev/tty ] 只检查设备节点是否存在（Linux 上永远存在），不能判断 open() 是否成功；
#       必须在子 shell 里试探 open，失败才走报错分支（exec 重定向失败默认不会终止脚本）
if [ ! -t 0 ]; then
    if [ -z "${BASH_SOURCE[0]}" ]; then
        echo "错误：检测到通过管道运行（如 curl | bash），本脚本需要交互式输入，无法继续。" >&2
        echo "请改用：curl -fsSL <脚本URL> -o yw.sh && bash yw.sh" >&2
        exit 1
    fi
    if (exec </dev/tty) 2>/dev/null; then
        exec </dev/tty
    else
        echo "错误：需要交互式终端（无 /dev/tty），请在终端中运行。" >&2
        exit 1
    fi
fi

gl_bai=$'\033[0m'; gl_lv=$'\033[32m'; gl_huang=$'\033[33m'; gl_hui=$'\033[90m'; gl_red=$'\033[31m'; gl_kjlan=$'\033[36m'
# stdout 非 tty 时禁用颜色码，避免日志污染（\033[32m 等转义出现在日志文件中）
if [ ! -t 1 ]; then
    gl_bai=""; gl_lv=""; gl_huang=""; gl_hui=""; gl_red=""; gl_kjlan=""
fi
# IFS 兜底：防止外部环境修改 IFS 影响 for 循环分词
IFS=$' \t\n'
R="${gl_bai}"; G="${gl_lv}"; Y="${gl_huang}"; H="${gl_hui}"; RED="${gl_red}"; C="${gl_kjlan}"
SB_CONF_LOCK="/var/lock/sing-box-config.lock"
SB_BIN="/usr/local/bin/sing-box"
SB_CONF="/etc/sing-box/config.json"
META_DIR="/etc/sing-box/meta"
SYSCTL_CONF="/etc/sysctl.d/99-yw-optimize.conf"
MODE_FILE="/etc/yw_sysctl_mode"

# ================= Sing-Box 版本管理常量 =================
# GitHub API 不可达/限流时，"最新版"分支的兜底版本（取最近一次同步到的稳定版）
SB_LATEST_FALLBACK="1.14.4"
# 输入版本号校验用的正则：x.y.z 三段数字，禁止 v 前缀和后缀
SB_VER_REGEX='^[0-9]+\.[0-9]+\.[0-9]+$'
# 出厂快照（标准/高级模式共用一份，模式切换不删除）
FACTORY_SNAPSHOT="/etc/sysctl.d/.yw_factory_snapshot"

# 高级调优独立配置 (互不干扰)
ADV_SYSCTL_CONF="/etc/sysctl.d/99-yw-adv-optimize.conf"
ADV_MODE_FILE="/etc/yw_adv_sysctl_mode"

mkdir -p /var/lock 2>/dev/null
mkdir -p "$META_DIR" 2>/dev/null && chmod 700 "$META_DIR" 2>/dev/null

# 校验日志用 mktemp，避免固定 /tmp 路径的 symlink 攻击与并发互踩（禁止回退到可预测路径）
CHECK_LOG="$(mktemp /tmp/.yw_checklog.XXXXXX 2>/dev/null)" || {
    echo -e "${RED}错误：无法在 /tmp 创建临时日志文件（可能磁盘满或只读）${R}" >&2
    exit 1
}

# 统一全局临时文件清理登记机制：避免子函数反复覆盖 trap 或丢失 CHECK_LOG 清理
_YW_CLEANUP_PATHS=()
_yw_cleanup_add() {
    local p
    for p in "$@"; do
        [ -n "$p" ] && _YW_CLEANUP_PATHS+=("$p")
    done
}
_yw_cleanup_remove() {
    local target="$1" item
    local -a next=()
    for item in "${_YW_CLEANUP_PATHS[@]}"; do
        [ "$item" = "$target" ] || next+=("$item")
    done
    _YW_CLEANUP_PATHS=("${next[@]}")
}
_yw_on_exit() {
    local rc="${1:-$?}"
    trap - EXIT INT TERM HUP
    local p
    for p in "${_YW_CLEANUP_PATHS[@]}"; do
        [ -n "$p" ] && rm -rf "$p" 2>/dev/null
    done
    [ -n "${CHECK_LOG:-}" ] && rm -f "$CHECK_LOG" 2>/dev/null
    exit "$rc"
}
trap '_yw_on_exit $?' EXIT
trap '_yw_on_exit 130' INT
trap '_yw_on_exit 143' TERM
trap '_yw_on_exit 129' HUP

# URL 编码（节点名拼链接时用，字节级处理，兼容中文）
urlencode() {
    local s=$1 i c o="" hex
    local LC_ALL=C
    for (( i=0; i<${#s}; i++ )); do
        c="${s:$i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) o+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; o+="$hex" ;;
        esac
    done
    printf '%s' "$o"
}

# URL 解码（分享链接解析用，仅解码合法 %XX，不误解析字面量反斜杠）
urldecode() {
    local s="$1" out="" ch hex
    local LC_ALL=C
    local i=0 len=${#s}
    while [ "$i" -lt "$len" ]; do
        ch="${s:$i:1}"
        if [ "$ch" = "%" ] && [ $((i + 2)) -lt "$len" ]; then
            hex="${s:$((i + 1)):2}"
            if [[ "$hex" =~ ^[0-9A-Fa-f]{2}$ ]]; then
                local byte
                printf -v byte '%b' "\\x${hex}"
                out+="$byte"
                i=$((i + 3))
                continue
            fi
        fi
        out+="$ch"
        i=$((i + 1))
    done
    printf '%s' "$out"
}

# Base64 解码（兼容标准与 URL-safe 无填充格式）
_b64_decode() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s//$'\n'/}"
    s="${s// /}"
    s="${s//-/+}"
    s="${s//_//}"
    case $(( ${#s} % 4 )) in
        2) s="${s}==" ;;
        3) s="${s}=" ;;
        1) return 1 ;;
    esac
    if command -v openssl >/dev/null 2>&1; then
        printf '%s' "$s" | openssl base64 -d -A 2>/dev/null && return 0
    fi
    if command -v base64 >/dev/null 2>&1; then
        printf '%s' "$s" | base64 -d 2>/dev/null && return 0
    fi
    return 1
}

# 容器环境（OpenVZ/LXC）下 /proc/sys 可能只读，提前说明，避免用户误以为脚本坏了
warn_container_ro() {
    local virt
    virt=$(systemd-detect-virt 2>/dev/null)
    case "$virt" in
        lxc|openvz)
            echo -e "${Y}提示：检测到容器环境(${virt})，部分内核参数可能只读，写入失败属正常现象${R}"
            ;;
    esac
}
# 纯 bash 去除首尾空白并将内部连续制表符/空白折叠为单空格（避免 xargs 子进程风暴与引号解析异常）
_trim_ws() {
    local s="${1//$'\t'/ }"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    while [[ "$s" == *"  "* ]]; do
        s="${s//  / }"
    done
    printf '%s' "$s"
}

# 获取物理内存 MB（固定英文 locale，兼容中文系统并回退 /proc/meminfo）
_get_mem_mb() {
    local m=""
    m=$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/{print $2; exit}')
    if ! [[ "$m" =~ ^[0-9]+$ ]]; then
        m=$(awk '/^MemTotal:/{printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null)
    fi
    printf '%s' "$m"
}

# 把出厂快照中有、但本次配置没写的 key 恢复为出厂值，避免模式切换后旧值残留
restore_unmanaged_keys() {
    local conf=$1 key val
    [ -f "$FACTORY_SNAPSHOT" ] || return 0
    local managed
    managed=$(sed -e 's/#.*//' "$conf" | grep '=' | cut -d= -f1 | awk '{$1=$1; print}' | sort -u)
    while IFS='=' read -r key val || [ -n "$key" ]; do
        [[ "$key" =~ ^[[:space:]]*# ]] && continue
        key=$(_trim_ws "$key"); val=$(_trim_ws "$val")
        [ -z "$key" ] || [ -z "$val" ] && continue
        printf '%s\n' "$managed" | grep -Fxq -- "$key" && continue
        sysctl -w "$key=$val" >/dev/null 2>&1
    done < "$FACTORY_SNAPSHOT"
}

# 通用暂停提示（仅在交互式终端中等待按键，提示输出到 stderr 避免污染命令替换）
_pause_key() {
    [ -t 0 ] || return 0
    read -r -s -n 1 -p "${1:-按任意键继续...}" >&2
    echo "" >&2
}

# 禁用 IPv6 的机器上 listen :: 会 bind 失败，自动降级为 0.0.0.0
sb_listen_addr() {
    [ -f /proc/net/if_inet6 ] || { echo "0.0.0.0"; return; }
    if ! command -v ip >/dev/null 2>&1; then
        echo "0.0.0.0"
    elif ip -6 addr show scope global 2>/dev/null | grep -q 'inet6'; then
        echo "::"
    else
        echo "0.0.0.0"
    fi
}

root_use() { [ "$(id -u)" -ne 0 ] && { echo -e "${RED}错误：请使用 root 用户运行此脚本${R}"; exit 1; }; }

check_env() {
    root_use
    local need_update=0
    # 依赖检查覆盖主流程全部外部命令（含 flock、awk、sed）
    for cmd in curl wget jq openssl iptables ip6tables tar ip ss shuf sed flock awk; do
        command -v "$cmd" >/dev/null 2>&1 || need_update=1
    done
    if [ "$need_update" -eq 1 ]; then
        echo -e "${Y}正在准备基础环境...${R}"
        export DEBIAN_FRONTEND=noninteractive
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y
            apt-get install -y curl wget jq openssl iptables tar iproute2 procps coreutils util-linux gawk gnupg ca-certificates sed
            # 仅在未检测到 ufw / firewalld 时尽力安装 iptables-persistent，避免冲突或拖垮核心依赖安装
            if ! command -v ufw >/dev/null 2>&1 && ! command -v firewall-cmd >/dev/null 2>&1; then
                apt-get install -y iptables-persistent >/dev/null 2>&1 || true
            fi
        elif command -v yum >/dev/null 2>&1; then
            # 仅刷新元数据缓存，不执行全系统包升级
            yum makecache -y >/dev/null 2>&1 || true
            yum install -y curl wget jq openssl iptables tar iproute procps-ng coreutils util-linux gawk sed
            if ! (command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null); then
                yum install -y iptables-services >/dev/null 2>&1 || true
            fi
        elif command -v dnf >/dev/null 2>&1; then
            # 仅刷新元数据缓存，不执行全系统包升级
            dnf makecache -y >/dev/null 2>&1 || true
            dnf install -y curl wget jq openssl iptables tar iproute procps-ng coreutils util-linux gawk sed
            if ! (command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null); then
                dnf install -y iptables-services >/dev/null 2>&1 || true
            fi
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache curl wget jq openssl iptables ip6tables tar iproute2 procps coreutils util-linux gawk sed bash
        fi
        
        # 安装后全量校验：清单与上方触发清单完全一致
        local missing=""
        for cmd in curl wget jq openssl iptables ip6tables tar ip ss shuf sed flock awk; do
            command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
        done
        if [ -n "$missing" ]; then
            echo -e "${RED}错误：以下依赖安装失败：${missing}，请手动安装后重试。${R}"
            exit 1
        fi
        echo -e "${G}✅ 基础环境准备完毕！${R}"
    fi
    # 仅在系统没有任何活跃时间同步服务时才启用 systemd-timesyncd，避免干扰 chrony/ntp 或每次启动白等 2 秒
    if command -v systemctl >/dev/null 2>&1; then
        local _ts_active=0 _ts_svc
        for _ts_svc in systemd-timesyncd chrony chronyd ntp ntpd; do
            if systemctl is-active --quiet "$_ts_svc" 2>/dev/null; then
                _ts_active=1
                break
            fi
        done
        if [ "$_ts_active" -eq 0 ]; then
            echo -e "${Y}正在同步系统时间...${R}"
            systemctl enable systemd-timesyncd >/dev/null 2>&1
            systemctl restart systemd-timesyncd >/dev/null 2>&1
            timedatectl set-ntp true >/dev/null 2>&1
            sleep 2
        fi
    fi
}

# 内网 IP 段：NAT 机器上 ip route get 拿到的是内网 IP，生成的节点链接不可用，直接丢弃
is_private_ip() {
    local ip=$1
    [[ "$ip" =~ ^10\. ]] && return 0
    [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && return 0
    [[ "$ip" =~ ^192\.168\. ]] && return 0
    [[ "$ip" =~ ^100\.(6[4-9]|[78][0-9]|9[0-9]|1[0-1][0-9]|12[0-7])\. ]] && return 0  # CGNAT 100.64.0.0/10
    [[ "$ip" =~ ^169\.254\. ]] && return 0  # 链路本地 169.254.0.0/16
    [[ "$ip" =~ ^127\. ]] && return 0
    [[ "$ip" =~ ^0\. ]] && return 0
    [[ "$ip" =~ ^2(2[4-9]|[34][0-9]|5[0-5])\. ]] && return 0  # 组播/保留地址 224.0.0.0/4 - 255.255.255.255
    return 1
}
# 严格校验单行合法 IPv4：每段 0-255、拒绝前导零（010 等）
_is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    local -a segs
    IFS=. read -ra segs <<< "$ip"
    [ ${#segs[@]} -eq 4 ] || return 1
    local s
    for s in "${segs[@]}"; do
        # 拒绝前导零（010 等，与标准 inet_aton 不同，避免歧义）
        [[ "$s" =~ ^0[0-9]+$ ]] && return 1
        [ "$s" -ge 0 ] 2>/dev/null && [ "$s" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}
get_my_ip() {
    local server_ip=""
    server_ip=$(curl -q -s4 --connect-timeout 4 --max-time 6 https://api4.ipify.org 2>/dev/null | tr -d '\r\n')
    if ! _is_valid_ipv4 "$server_ip"; then
        server_ip=$(curl -q -s4 --connect-timeout 4 --max-time 6 https://icanhazip.com 2>/dev/null | tr -d '\r\n')
    fi
    if ! _is_valid_ipv4 "$server_ip"; then
        server_ip=""
    fi
    if [ -z "$server_ip" ]; then
        server_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1); exit}}')
        if ! _is_valid_ipv4 "$server_ip"; then
            server_ip=""
        fi
    fi
    is_private_ip "$server_ip" && server_ip=""
    echo "$server_ip"
}

ask_reboot() {
    # read 失败（EOF/Ctrl+D）时直接走默认"不重启"分支，不当作"是"
    if ! read -r -e -p "是否立即重启服务器以应用新内核？[Y/n]: " rb; then
        echo -e "${Y}已跳过重启（输入 EOF），请稍后手动执行 reboot 命令。${R}"
        return
    fi
    if [[ "$rb" =~ ^[Yy]$|^$ ]]; then
        echo -e "${Y}系统将在 3 秒后重启...${R}"
        sleep 3
        reboot
    else
        echo -e "${Y}已跳过重启，请稍后手动执行 reboot 命令。${R}"
    fi
}

# ================= 标准网络与内核优化 =================
take_factory_snapshot() {
    if [ -f "$FACTORY_SNAPSHOT" ]; then
        return 0
    fi
    # 升级兼容：旧版（v1）的标准/高级快照若存在则迁移，避免把旧调优值误拍成"出厂"
    local legacy=""
    for f in /etc/sysctl.d/.yw_std_snapshot /etc/sysctl.d/.yw_adv_snapshot; do
        if [ -f "$f" ]; then legacy="$f"; break; fi
    done
    if [ -n "$legacy" ]; then
        # cp 检测退出码：失败时不能 rm legacy（唯一来源被毁），且要清掉半成品快照
        if ! cp -f "$legacy" "$FACTORY_SNAPSHOT" 2>/dev/null; then
            echo -e "${RED}❌ 旧快照迁移失败：cp $legacy → $FACTORY_SNAPSHOT（磁盘满/权限）${R}" >&2
            echo -e "${RED}   legacy 已保留在 $legacy，请手动迁移后重试${R}" >&2
            rm -f "$FACTORY_SNAPSHOT" 2>/dev/null
            return 1
        fi
        # 回读校验：快照必须非空且含 = 行
        if [ ! -s "$FACTORY_SNAPSHOT" ] || ! grep -q '=' "$FACTORY_SNAPSHOT" 2>/dev/null; then
            echo -e "${RED}❌ 迁移后 $FACTORY_SNAPSHOT 回读异常${R}" >&2
            rm -f "$FACTORY_SNAPSHOT" 2>/dev/null
            return 1
        fi
        rm -f /etc/sysctl.d/.yw_std_snapshot /etc/sysctl.d/.yw_adv_snapshot
        echo -e "${Y}检测到旧版快照，已迁移为统一出厂快照：${legacy}${R}"
        echo -e "${Y}注意：若旧快照拍摄于调优之后，还原值可能并非真正的出厂值${R}"
        return 0
    fi
    echo -e "${Y}首次使用网络优化，正在备份出厂网络参数...${R}"
    echo -e "${Y}注意：若此前运行过其他调优脚本（如 teddysun bbr.sh），当前值可能已非真正出厂值，快照将据此还原${R}"
    mkdir -p /etc/sysctl.d 2>/dev/null || {
        echo -e "${RED}❌ 无法创建目录 /etc/sysctl.d（权限/只读）${R}" >&2
        return 1
    }
    local snap_tmp
    snap_tmp=$(mktemp /etc/sysctl.d/.yw_factory_snapshot.XXXXXX 2>/dev/null) || {
        echo -e "${RED}❌ 无法创建出厂快照临时文件（磁盘满/权限/只读）${R}" >&2
        return 1
    }
    _yw_cleanup_add "$snap_tmp"
    {
        echo "# YW 出厂快照 $(date)"
        local _v
        for k in net.ipv4.ip_forward net.ipv6.conf.all.forwarding \
                 net.core.default_qdisc net.ipv4.tcp_congestion_control \
                 net.ipv4.tcp_fastopen net.ipv4.tcp_mtu_probing net.ipv4.tcp_ecn \
                 fs.file-max net.core.somaxconn \
                 net.core.rmem_max net.core.wmem_max \
                 net.ipv4.tcp_rmem net.ipv4.tcp_wmem \
                 net.ipv4.tcp_syncookies net.ipv4.tcp_tw_reuse net.ipv4.tcp_fin_timeout \
                 net.ipv4.udp_rmem_min net.ipv4.udp_wmem_min net.ipv4.udp_mem \
                 net.core.netdev_max_backlog; do
            _v=$(sysctl -n "$k" 2>/dev/null) || continue
            [ -n "$_v" ] || continue
            echo "$k = $_v"
        done
    } > "$snap_tmp"
    # 回读校验：与迁移分支对称，防止半截快照成为永久快照
    if [ ! -s "$snap_tmp" ] || ! grep -q '=' "$snap_tmp" 2>/dev/null; then
        echo -e "${RED}❌ 出厂快照写入失败（磁盘满/权限）${R}" >&2
        rm -f "$snap_tmp" 2>/dev/null
        _yw_cleanup_remove "$snap_tmp"
        return 1
    fi
    if ! mv -f "$snap_tmp" "$FACTORY_SNAPSHOT" 2>/dev/null; then
        echo -e "${RED}❌ 出厂快照落盘失败：无法 mv 到 ${FACTORY_SNAPSHOT}${R}" >&2
        rm -f "$snap_tmp" 2>/dev/null
        _yw_cleanup_remove "$snap_tmp"
        return 1
    fi
    _yw_cleanup_remove "$snap_tmp"
    echo -e "${G}出厂快照已保存至 ${FACTORY_SNAPSHOT}${R}"
}

apply_optimize() {
    local mode=$1
    warn_container_ro
    local mode_name=$2
    echo -e "${Y}切换到${mode_name}...${R}"
    echo -e "${Y}写入优化配置...${R}"

    # 优化前先备份出厂状态，用于还原
    if ! take_factory_snapshot; then
        echo -e "${Y}⚠️  出厂快照备份失败，后续可能无法精准还原出厂值${R}" >&2
    fi

    # 直播模式的 UDP 内存阈值按物理内存等比推导（原写死值约为 4GB 机器的量级）
    local mem_kb
    mem_kb=$(awk '/MemTotal:/{print $2}' /proc/meminfo 2>/dev/null) || mem_kb=""
    [[ "$mem_kb" =~ ^[0-9]+$ ]] && [ "$mem_kb" -gt 0 ] || mem_kb=1048576
    local pages_total
    pages_total=$(( mem_kb / 4 ))
    local u_min
    u_min=$(( pages_total * 379008 / 1048576 ))
    [ "$u_min" -lt 16384 ] && u_min=16384
    [ "$u_min" -gt 1048576 ] && u_min=1048576
    local u_pressure
    u_pressure=$(( u_min * 4 / 3 ))
    local u_max
    u_max=$(( u_min * 2 ))

    # BBR/fq 可用性探测（与高级模式一致）：不支持的内核回退，避免写死值导致每行写入失败
    modprobe tcp_bbr 2>/dev/null
    local new_cc="bbr"
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${Y}内核不支持 BBR，回退到 cubic${R}"
        new_cc="cubic"
    fi
    local new_qd="fq"
    local orig_qd
    orig_qd=$(sysctl -n net.core.default_qdisc 2>/dev/null) || orig_qd=""
    if ! sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1; then
        if sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1; then
            echo -e "${Y}内核不支持 fq，回退到 fq_codel${R}"
            new_qd="fq_codel"
        else
            echo -e "${Y}内核不支持 fq / fq_codel，保留原队列 (${orig_qd:-unknown})${R}"
            new_qd="${orig_qd:-pfifo_fast}"
        fi
    fi
    # 探测本身是一次内核写入，恢复原值以保无副作用，后续由统一应用流程写入
    [ -n "$orig_qd" ] && sysctl -w net.core.default_qdisc="$orig_qd" >/dev/null 2>&1

    # 原子化写入：mktemp 防 symlink 竞态，先在 tmp_conf 上逐 key 应用并剔除失败项，确认有效后才落盘
    local tmp_conf
    tmp_conf=$(mktemp /tmp/.yw_sysctl.XXXXXX) || { echo -e "${RED}❌ mktemp 失败（/tmp 满/只读）${R}" >&2; return 1; }
    _yw_cleanup_add "$tmp_conf"
    if [ "$mode" == "balance" ]; then
        cat > "$tmp_conf" << EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.default_qdisc = $new_qd
net.ipv4.tcp_congestion_control = $new_cc
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_ecn = 0
fs.file-max = 1000000
net.core.somaxconn = 32768
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
EOF
    elif [ "$mode" == "live" ]; then
        cat > "$tmp_conf" << EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.default_qdisc = $new_qd
net.ipv4.tcp_congestion_control = $new_cc
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_ecn = 0
fs.file-max = 1000000
net.core.somaxconn = 32768
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.ipv4.udp_mem = $u_min $u_pressure $u_max
net.core.netdev_max_backlog = 32768
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
EOF
    fi

    # 检查临时文件是否真写进去
    if [ ! -s "$tmp_conf" ] || ! grep -q '=' "$tmp_conf" 2>/dev/null; then
        echo -e "${RED}❌ 写入 sysctl 临时配置失败（可能磁盘满或权限不足）${R}" >&2
        echo -e "${RED}   参数未落盘，重启后不会生效。请检查后重试${R}" >&2
        rm -f "$tmp_conf"
        _yw_cleanup_remove "$tmp_conf"
        return 1
    fi

    echo -e "${Y}应用优化参数...${R}"
    # 逐 key 在独立 good_conf 中收集成功项，避免在读取同一文件时执行 sed -i
    local good_conf
    good_conf=$(mktemp /tmp/.yw_sysctl_good.XXXXXX) || {
        echo -e "${RED}❌ mktemp 失败（/tmp 满/只读）${R}" >&2
        rm -f "$tmp_conf"
        _yw_cleanup_remove "$tmp_conf"
        return 1
    }
    _yw_cleanup_add "$good_conf"
    local applied=0 failed=0 skipped=0
    while IFS='=' read -r k v || [ -n "$k" ]; do
        [[ "$k" =~ ^[[:space:]]*# ]] && continue
        k=$(_trim_ws "$k"); v=$(_trim_ws "$v")
        [ -z "$k" ] && continue
        if [ ! -f "/proc/sys/${k//.//}" ]; then
            ((skipped++))
            continue
        fi
        if LC_ALL=C sysctl -w "$k=$v" >/dev/null 2>&1; then
            ((applied++))
            printf '%s = %s\n' "$k" "$v" >> "$good_conf"
        else
            ((failed++))
        fi
    done < "$tmp_conf"
    rm -f "$tmp_conf" 2>/dev/null
    _yw_cleanup_remove "$tmp_conf"

    if [ ! -s "$good_conf" ] || [ "$applied" -eq 0 ]; then
        echo -e "${RED}❌ 生成 $SYSCTL_CONF 失败：有效参数应用 ${applied} 项${R}" >&2
        echo -e "${RED}   参数未落盘，重启后不会生效（可能是只读容器或所有 key 写入失败）${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    fi
    mkdir -p /etc/sysctl.d 2>/dev/null || {
        echo -e "${RED}❌ 无法创建目录 /etc/sysctl.d（权限/只读）${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    }
    if ! mv -f "$good_conf" "$SYSCTL_CONF" 2>/dev/null; then
        echo -e "${RED}❌ 持久化失败：无法 mv 到 $SYSCTL_CONF（磁盘满/权限/SELinux），临时文件已清理${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    fi
    _yw_cleanup_remove "$good_conf"
    chmod 644 "$SYSCTL_CONF" 2>/dev/null || true   # 权限非关键，失败不致命

    # 新配置落盘成功后再清理高级调优的配置，防止冲突（出厂快照保留，跨模式共用）
    rm -f "$ADV_SYSCTL_CONF" "$ADV_MODE_FILE" 2>/dev/null

    # 模式标记在应用且落盘之后写，准确检查写入退出码
    if ! printf '%s\n' "$mode_name" > "$MODE_FILE" 2>/dev/null; then
        echo -e "${Y}⚠️  模式标记写入失败，菜单显示可能不准${R}" >&2
    fi

    echo -e "${G}已应用 ${applied} 项参数${R}"
    [ "$skipped" -gt 0 ] && echo -e "${Y}跳过 ${skipped} 项本内核不存在的参数${R}"
    [ "$failed" -gt 0 ] && echo -e "${Y}失败 ${failed} 项只读/不支持的参数（已从持久化配置中剔除）${R}"
    
    # 本次配置没覆盖的 key 恢复出厂值，避免从其他模式切换后旧值残留
    restore_unmanaged_keys "$SYSCTL_CONF"
    
    local mem
    mem=$(_get_mem_mb) || mem=""
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || cc=""
    local qdisc
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || qdisc=""
    
    echo -e "内存: ${mem}MB | 拥塞算法: ${cc} | 队列: ${qdisc}"
    echo -e "${Y}提示：网络参数已变更，若出现终端卡顿或断开，请重新连接 SSH 即可。${R}"
    if [ "$failed" -gt 0 ]; then
        echo -e "${RED}${mode_name} 未完全应用（${failed} 项参数失败）${R}"
        return 1
    fi
    echo -e "${G}${mode_name} 优化完成！配置已持久化到 ${SYSCTL_CONF}${R}"
}

restore_default() {
    echo -e "${Y}还原默认设置...${R}"
    rm -f "$SYSCTL_CONF" "$MODE_FILE"
    rm -f "$ADV_SYSCTL_CONF" "$ADV_MODE_FILE" # 同时清理高级调优（出厂快照保留用于还原）
    
    # 优先从快照精准还原 (内核即时生效，无需重启)
    if [ -f "$FACTORY_SNAPSHOT" ]; then
        echo -e "${Y}检测到出厂快照，正在精准还原...${R}"
        local _restored=0
        while IFS='=' read -r key val || [ -n "$key" ]; do
            [[ "$key" =~ ^[[:space:]]*# ]] && continue
            key=$(_trim_ws "$key"); val=$(_trim_ws "$val")
            [ -z "$key" ] || [ -z "$val" ] && continue
            if sysctl -w "$key=$val" >/dev/null 2>&1; then
                ((_restored++))
            fi
        done < "$FACTORY_SNAPSHOT"
        if [ "$_restored" -gt 0 ]; then
            rm -f "$FACTORY_SNAPSHOT"
            echo -e "${G}✅ 已按出厂快照精准还原 ${_restored} 项网络配置${R}"
        else
            echo -e "${Y}⚠️  未能写入任何内核参数（可能是只读容器），已保留出厂快照 ${FACTORY_SNAPSHOT}${R}" >&2
        fi
    else
        # 无快照时的兜底策略（即时写入内核 + 持久化）
        echo -e "${Y}未找到出厂快照，应用系统默认配置...${R}"
        if [ -f /etc/sysctl.conf ]; then
            sed -i '/tcp_congestion_control/d' /etc/sysctl.conf
            sed -i '/default_qdisc/d' /etc/sysctl.conf
        fi
        echo "net.ipv4.tcp_congestion_control = cubic" >> /etc/sysctl.conf
        echo "net.core.default_qdisc = fq_codel" >> /etc/sysctl.conf
        sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1
        sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
        sysctl -p >/dev/null 2>&1
    fi
    
    local mem
    mem=$(_get_mem_mb) || mem=""
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || cc=""
    local qdisc
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || qdisc=""
    
    echo -e "${G}已还原系统默认网络配置${R}"
    echo -e "内存: ${mem}MB | 拥塞算法: ${cc} | 队列: ${qdisc}"
    echo -e "${Y}提示：网络参数已变更，若出现终端卡顿或断开，请重新连接 SSH 即可。${R}"
}

# ================= 高级动态调优 (防OOM/精准回滚) =================
apply_advanced_optimize() {
    local mode=$1
    warn_container_ro
    local mode_name=$2
    echo -e "${Y}执行${mode_name}...${R}"

    # 1. 调优前先备份出厂状态（与标准模式共用一份快照）
    if ! take_factory_snapshot; then
        echo -e "${Y}⚠️  出厂快照备份失败，后续可能无法精准还原出厂值${R}" >&2
    fi

    # 2. 动态推导 TCP 缓冲区上限 (防止小内存机 OOM)
    local mem_total_kb
    mem_total_kb=$(awk '/MemTotal:/{print $2}' /proc/meminfo 2>/dev/null) || mem_total_kb=""
    [[ "$mem_total_kb" =~ ^[0-9]+$ ]] && [ "$mem_total_kb" -gt 0 ] || mem_total_kb=1048576
    local mem_mb
    mem_mb=$((mem_total_kb / 1024))
    # 核心逻辑: 取内存的 1/32，上限 64MB (67108864)，下限 4MB (4194304)
    local buf_max
    buf_max=$(( mem_mb * 1024 * 1024 / 32 ))
    [ "$buf_max" -gt 67108864 ] && buf_max=67108864
    [ "$buf_max" -lt 4194304 ] && buf_max=4194304

    # UDP 内存阈值同样按物理内存等比推导（单位：页）
    local pages_total
    pages_total=$(( mem_total_kb / 4 ))
    local u_min
    u_min=$(( pages_total * 379008 / 1048576 ))
    [ "$u_min" -lt 16384 ] && u_min=16384
    [ "$u_min" -gt 1048576 ] && u_min=1048576
    local u_pressure
    u_pressure=$(( u_min * 4 / 3 ))
    local u_max
    u_max=$(( u_min * 2 ))
    
    echo -e "${C}物理内存: ${mem_mb} MB | 推导 TCP 缓冲区上限: $(( buf_max / 1024 / 1024 )) MB${R}"
    
    # 3. 尝试加载 BBR 模块
    modprobe tcp_bbr 2>/dev/null
    local cc="bbr"
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}警告：内核不支持 BBR，回退到 cubic${R}"
        cc="cubic"
    fi
    # fq 探测与标准模式同步：不支持则回退 fq_codel（通常编译进内核，必然可用）
    local qd="fq"
    local orig_qd_adv
    orig_qd_adv=$(sysctl -n net.core.default_qdisc 2>/dev/null) || orig_qd_adv=""
    if ! sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1; then
        if sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1; then
            echo -e "${RED}警告：内核不支持 fq，回退到 fq_codel${R}"
            qd="fq_codel"
        else
            echo -e "${RED}警告：内核不支持 fq / fq_codel，保留原队列 (${orig_qd_adv:-unknown})${R}"
            qd="${orig_qd_adv:-pfifo_fast}"
        fi
    fi
    # 探测本身是一次内核写入，恢复原值以保无副作用，后续由统一应用流程写入
    [ -n "$orig_qd_adv" ] && sysctl -w net.core.default_qdisc="$orig_qd_adv" >/dev/null 2>&1

    # 4. 生成配置到临时文件 (原子化写入，mktemp 防 symlink 竞态)
    local tmp_conf
    tmp_conf=$(mktemp /tmp/.yw_adv_sysctl.XXXXXX) || { echo -e "${RED}❌ mktemp 失败（/tmp 满/只读）${R}" >&2; return 1; }
    _yw_cleanup_add "$tmp_conf"
    cat > "$tmp_conf" << EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.default_qdisc = $qd
net.ipv4.tcp_congestion_control = $cc
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
fs.file-max = 1000000
net.core.somaxconn = 32768

# 动态 TCP 缓冲区调优 (由 YW 工具箱计算生成)
net.core.rmem_max = $buf_max
net.core.wmem_max = $buf_max
net.ipv4.tcp_rmem = 4096 87380 $buf_max
net.ipv4.tcp_wmem = 4096 65536 $buf_max

net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
EOF

    # 根据模式追加参数
    if [ "$mode" == "live" ]; then
        echo -e "${C}已融合直播推流 UDP 大缓冲优化参数${R}"
        cat >> "$tmp_conf" << EOF
# 直播推流 UDP 专属优化 (减少丢包与花屏，阈值按内存推导)
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.ipv4.udp_mem = $u_min $u_pressure $u_max
net.core.netdev_max_backlog = 32768
EOF
    else
        # 日常代理模式，使用温和的 backlog
        echo "net.core.netdev_max_backlog = 16384" >> "$tmp_conf"
    fi

    # 5. 逐 key 在独立 good_conf 中收集成功项，避免在读取同一文件时执行 sed -i
    echo -e "${Y}应用优化参数...${R}"
    local good_conf
    good_conf=$(mktemp /tmp/.yw_adv_sysctl_good.XXXXXX) || {
        echo -e "${RED}❌ mktemp 失败（/tmp 满/只读）${R}" >&2
        rm -f "$tmp_conf"
        _yw_cleanup_remove "$tmp_conf"
        return 1
    }
    _yw_cleanup_add "$good_conf"
    local applied=0 failed=0 skipped=0
    while IFS='=' read -r k v || [ -n "$k" ]; do
        [[ "$k" =~ ^[[:space:]]*# ]] && continue
        k=$(_trim_ws "$k"); v=$(_trim_ws "$v")
        [ -z "$k" ] && continue
        if [ ! -f "/proc/sys/${k//.//}" ]; then
            ((skipped++))
            continue
        fi
        if LC_ALL=C sysctl -w "$k=$v" >/dev/null 2>&1; then
            ((applied++))
            printf '%s = %s\n' "$k" "$v" >> "$good_conf"
        else
            ((failed++))
        fi
    done < "$tmp_conf"
    rm -f "$tmp_conf" 2>/dev/null
    _yw_cleanup_remove "$tmp_conf"

    if [ ! -s "$good_conf" ] || [ "$applied" -eq 0 ]; then
        echo -e "${RED}❌ 生成 $ADV_SYSCTL_CONF 失败：有效参数应用 ${applied} 项${R}" >&2
        echo -e "${RED}   参数未落盘，重启后不会生效（可能是只读容器或所有 key 写入失败）${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    fi
    mkdir -p /etc/sysctl.d 2>/dev/null || {
        echo -e "${RED}❌ 无法创建目录 /etc/sysctl.d（权限/只读）${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    }
    if ! mv -f "$good_conf" "$ADV_SYSCTL_CONF" 2>/dev/null; then
        echo -e "${RED}❌ 持久化失败：无法 mv 到 $ADV_SYSCTL_CONF（磁盘满/权限/SELinux），临时文件已清理${R}" >&2
        rm -f "$good_conf" 2>/dev/null
        _yw_cleanup_remove "$good_conf"
        return 1
    fi
    _yw_cleanup_remove "$good_conf"
    chmod 644 "$ADV_SYSCTL_CONF" 2>/dev/null || true   # 权限非关键，失败不致命

    # 新配置落盘成功后再清理标准模式的配置，防止冲突
    rm -f "$SYSCTL_CONF" "$MODE_FILE" 2>/dev/null

    echo -e "${G}已应用 ${applied} 项参数${R}"
    [ "$skipped" -gt 0 ] && echo -e "${Y}跳过 ${skipped} 项本内核不存在的参数${R}"
    [ "$failed" -gt 0 ] && echo -e "${Y}失败 ${failed} 项只读/不支持的参数（已从持久化配置中剔除）${R}"
    # 本次配置没覆盖的 key 恢复出厂值，避免从其他模式切换后旧值残留
    restore_unmanaged_keys "$ADV_SYSCTL_CONF"
    # 模式标记在应用且落盘之后写，准确检查写入退出码
    if ! printf '%s\n' "$mode_name" > "$ADV_MODE_FILE" 2>/dev/null; then
        echo -e "${Y}⚠️  模式标记写入失败，菜单显示可能不准${R}" >&2
    fi
    
    local current_mem
    current_mem=$(_get_mem_mb) || current_mem=""
    local current_cc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || current_cc=""
    local current_qdisc
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || current_qdisc=""
    
    echo -e "内存: ${current_mem}MB | 拥塞算法: ${current_cc} | 队列: ${current_qdisc}"
    echo -e "${Y}提示：网络参数已变更，若出现终端卡顿或断开，请重新连接 SSH 即可。${R}"
    if [ "$failed" -gt 0 ]; then
        echo -e "${RED}${mode_name} 未完全应用（${failed} 项参数失败）${R}"
        return 1
    fi
    echo -e "${G}✅ ${mode_name}完成！配置已持久化到 ${ADV_SYSCTL_CONF}${R}"
}

restore_advanced_default() {
    # 若当前并非高级调优模式：无事可做直接返回。
    # 否则会误删标准模式共用的出厂快照，且只还原内核不清理标准模式配置文件，重启后调优被"复活"。
    if [ ! -f "$ADV_MODE_FILE" ]; then
        echo -e "${Y}当前未启用高级调优，无需还原（如需还原标准模式请使用菜单 3）${R}"
        return 0
    fi
    echo -e "${Y}还原高级调优设置...${R}"
    
    # 1. 移除持久化配置文件
    rm -f "$ADV_SYSCTL_CONF"
    rm -f "$ADV_MODE_FILE"
    
    # 2. 优先从快照恢复 (精准还原)
    if [ -f "$FACTORY_SNAPSHOT" ]; then
        echo -e "${Y}检测到出厂快照，正在精准还原...${R}"
        local _restored=0
        while IFS='=' read -r key val || [ -n "$key" ]; do
            [[ "$key" =~ ^[[:space:]]*# ]] && continue
            key=$(_trim_ws "$key"); val=$(_trim_ws "$val")
            [ -z "$key" ] || [ -z "$val" ] && continue
            if sysctl -w "$key=$val" >/dev/null 2>&1; then
                ((_restored++))
            fi
        done < "$FACTORY_SNAPSHOT"
        if [ "$_restored" -gt 0 ]; then
            rm -f "$FACTORY_SNAPSHOT"
            echo -e "${G}✅ 已按出厂快照精准还原 ${_restored} 项网络配置${R}"
        else
            echo -e "${Y}⚠️  未能写入任何内核参数（可能是只读容器），已保留出厂快照 ${FACTORY_SNAPSHOT}${R}" >&2
        fi
    else
        # 3. 无快照时的兜底策略（即时写入内核 + 持久化）
        echo -e "${Y}未找到出厂快照，应用系统默认配置...${R}"
        if [ -f /etc/sysctl.conf ]; then
            sed -i '/tcp_congestion_control/d' /etc/sysctl.conf
            sed -i '/default_qdisc/d' /etc/sysctl.conf
        fi
        echo "net.ipv4.tcp_congestion_control = cubic" >> /etc/sysctl.conf
        echo "net.core.default_qdisc = fq_codel" >> /etc/sysctl.conf
        sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1
        sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
        sysctl -p >/dev/null 2>&1
    fi
    
    local current_mem
    current_mem=$(_get_mem_mb) || current_mem=""
    local current_cc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || current_cc=""
    local current_qdisc
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || current_qdisc=""
    
    echo -e "${G}✅ 还原完毕${R}"
    echo -e "内存: ${current_mem}MB | 拥塞算法: ${current_cc} | 队列: ${current_qdisc}"
    echo -e "${Y}提示：网络参数已变更，若出现终端卡顿或断开，请重新连接 SSH 即可。${R}"
}

bbr_kernel_manage() {
    local vi
    vi=$(systemd-detect-virt 2>/dev/null) || vi=""
    if [[ "$vi" =~ lxc|openvz ]]; then
        echo -e "${RED}当前VPS的架构为 $vi，不支持开启原版BBR加速${R}"
        _pause_key; return
    fi

    echo -e "${Y}点击任意键，即可开启原版BBR加速，ctrl+c退出${R}"
    [ -t 0 ] && read -r -s -n 1
    local bbr_url="https://raw.githubusercontent.com/teddysun/across/master/bbr.sh"
    local bbr_tmp
    bbr_tmp=$(mktemp /tmp/.yw_bbr.XXXXXX 2>/dev/null) || {
        echo -e "${RED}❌ 无法创建临时文件（/tmp 满或只读）${R}" >&2
        _pause_key "按任意键返回..."
        return 1
    }
    _yw_cleanup_add "$bbr_tmp"
    echo -e "${Y}正在下载并校验 BBR 安装脚本...${R}"
    if ! curl -q -fsSL --connect-timeout 10 --max-time 30 -o "$bbr_tmp" "$bbr_url"; then
        echo -e "${RED}❌ BBR 脚本下载失败：${bbr_url}${R}" >&2
        rm -f "$bbr_tmp" 2>/dev/null
        _yw_cleanup_remove "$bbr_tmp"
        _pause_key "按任意键返回..."
        return 1
    fi
    if [ ! -s "$bbr_tmp" ] || ! head -1 "$bbr_tmp" | grep -qE '^#!.*(bash|sh)'; then
        echo -e "${RED}❌ 下载内容非有效 shell 脚本（疑似错误页），已取消执行${R}" >&2
        rm -f "$bbr_tmp" 2>/dev/null
        _yw_cleanup_remove "$bbr_tmp"
        _pause_key "按任意键返回..."
        return 1
    fi
    if ! bash -n "$bbr_tmp" 2>/dev/null; then
        echo -e "${RED}❌ BBR 脚本语法校验失败，已取消执行${R}" >&2
        rm -f "$bbr_tmp" 2>/dev/null
        _yw_cleanup_remove "$bbr_tmp"
        _pause_key "按任意键返回..."
        return 1
    fi
    bash "$bbr_tmp"
    local bbr_rc=$?
    rm -f "$bbr_tmp" 2>/dev/null
    _yw_cleanup_remove "$bbr_tmp"
    return "$bbr_rc"
}

# ================= Swap 虚拟内存管理 =================
SWAP_FILE="/swapfile"
SWAP_SYSCTL_CONF="/etc/sysctl.d/99-yw-swap.conf"

_swap_recommended_mb() {
    local mem_mb="${1:-}"
    if [[ "$mem_mb" =~ ^[0-9]+$ ]] && [ "$mem_mb" -gt 0 ]; then
        if [ "$mem_mb" -lt 1500 ]; then
            echo 1024
        else
            echo 2048
        fi
    else
        echo 1024
    fi
}

_swap_check_env() {
    local vi
    vi=$(systemd-detect-virt 2>/dev/null) || vi=""
    if [[ "$vi" =~ ^(lxc|openvz|docker|podman|systemd-nspawn)$ ]]; then
        echo -e "${RED}❌ 检测到容器环境 (${vi})，通常不支持自行挂载 Swap 文件${R}" >&2
        return 1
    fi
    if ! command -v mkswap >/dev/null 2>&1 || ! command -v swapon >/dev/null 2>&1 || ! command -v swapoff >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少 mkswap / swapon / swapoff 工具（请先安装 util-linux）${R}" >&2
        return 1
    fi
    return 0
}

_swap_set_swappiness() {
    local raw_val="$1"
    local conf_path="${2:-$SWAP_SYSCTL_CONF}"
    if ! [[ "$raw_val" =~ ^[0-9]{1,3}$ ]]; then
        echo -e "${RED}❌ swappiness 必须是 0-100 之间的整数${R}" >&2
        return 1
    fi
    local val=$((10#$raw_val))
    if [ "$val" -lt 0 ] || [ "$val" -gt 100 ]; then
        echo -e "${RED}❌ swappiness 必须在 0-100 之间${R}" >&2
        return 1
    fi
    if ! sysctl -w "vm.swappiness=${val}" >/dev/null 2>&1; then
        echo -e "${Y}⚠️  当前内核拒绝即时修改 vm.swappiness（可能为只读环境）${R}" >&2
    fi
    local conf_dir
    conf_dir=$(dirname "$conf_path")
    if ! mkdir -p "$conf_dir" 2>/dev/null; then
        echo -e "${RED}❌ 无法创建目录 ${conf_dir}${R}" >&2
        return 1
    fi
    local tmp_conf
    tmp_conf=$(mktemp "${conf_dir}/.yw_swap_sysctl.XXXXXX" 2>/dev/null) || {
        echo -e "${RED}❌ 创建临时配置失败（磁盘满或权限不足）${R}" >&2
        return 1
    }
    _yw_cleanup_add "$tmp_conf"
    if ! printf 'vm.swappiness = %s\n' "$val" > "$tmp_conf" 2>/dev/null || [ ! -s "$tmp_conf" ]; then
        rm -f "$tmp_conf" 2>/dev/null
        _yw_cleanup_remove "$tmp_conf"
        echo -e "${RED}❌ 写入 swappiness 临时配置失败${R}" >&2
        return 1
    fi
    chmod 644 "$tmp_conf" 2>/dev/null || true
    if ! mv -f "$tmp_conf" "$conf_path" 2>/dev/null; then
        rm -f "$tmp_conf" 2>/dev/null
        _yw_cleanup_remove "$tmp_conf"
        echo -e "${RED}❌ 持久化 swappiness 失败：无法写入 ${conf_path}${R}" >&2
        return 1
    fi
    _yw_cleanup_remove "$tmp_conf"
    return 0
}

_swap_fstab_remove() {
    local swap_path="$1"
    local fstab="${2:-/etc/fstab}"
    [ -f "$fstab" ] || return 0
    if ! awk -v p="$swap_path" '$1 == p {found=1} END{exit !found}' "$fstab" 2>/dev/null; then
        return 0
    fi
    local fstab_dir orig_mode tmp_fstab
    fstab_dir=$(dirname "$fstab")
    orig_mode=$(stat -c '%a' "$fstab" 2>/dev/null) || orig_mode="644"
    [[ "$orig_mode" =~ ^[0-7]{3,4}$ ]] || orig_mode="644"
    tmp_fstab=$(mktemp "${fstab_dir}/.fstab.yw.XXXXXX" 2>/dev/null) || {
        echo -e "${RED}❌ 无法创建临时 fstab 文件，${fstab} 未改动${R}" >&2
        return 1
    }
    _yw_cleanup_add "$tmp_fstab"
    if ! awk -v p="$swap_path" '$1 != p {print}' "$fstab" > "$tmp_fstab" 2>/dev/null; then
        rm -f "$tmp_fstab" 2>/dev/null
        _yw_cleanup_remove "$tmp_fstab"
        echo -e "${RED}❌ 过滤 ${fstab} 失败，原文件未改动${R}" >&2
        return 1
    fi
    chmod "$orig_mode" "$tmp_fstab" 2>/dev/null || true
    if ! mv -f "$tmp_fstab" "$fstab" 2>/dev/null; then
        rm -f "$tmp_fstab" 2>/dev/null
        _yw_cleanup_remove "$tmp_fstab"
        echo -e "${RED}❌ 原子更新 ${fstab} 失败，原文件未改动${R}" >&2
        return 1
    fi
    _yw_cleanup_remove "$tmp_fstab"
    return 0
}

_swap_fstab_ensure() {
    local swap_path="$1"
    local fstab="${2:-/etc/fstab}"
    if [ -f "$fstab" ] && awk -v p="$swap_path" '$1 == p {found=1} END{exit !found}' "$fstab" 2>/dev/null; then
        return 0
    fi
    local fstab_dir
    fstab_dir=$(dirname "$fstab")
    mkdir -p "$fstab_dir" 2>/dev/null || return 1
    if [ -s "$fstab" ] && [ -n "$(tail -c 1 "$fstab" 2>/dev/null)" ]; then
        printf '\n' >> "$fstab" || return 1
    fi
    printf '%s none swap sw 0 0\n' "$swap_path" >> "$fstab" || return 1
    return 0
}

_swap_is_active() {
    local swap_path="$1"
    if [ -r /proc/swaps ] && awk -v p="$swap_path" 'NR>1 && $1 == p {found=1} END{exit !found}' /proc/swaps 2>/dev/null; then
        return 0
    fi
    if command -v swapon >/dev/null 2>&1 && swapon --show=NAME --noheadings 2>/dev/null | grep -Fxq "$swap_path"; then
        return 0
    fi
    return 1
}

_swap_can_safely_disable() {
    local swap_path="$1"
    local used_kb avail_kb
    used_kb=$(awk -v p="$swap_path" 'NR>1 && $1 == p {print $4; exit}' /proc/swaps 2>/dev/null) || used_kb=""
    avail_kb=$(awk '/^MemAvailable:/{print $2; exit}' /proc/meminfo 2>/dev/null) || avail_kb=""
    if [[ "$used_kb" =~ ^[0-9]+$ ]] && [[ "$avail_kb" =~ ^[0-9]+$ ]] && [ "$used_kb" -gt 0 ]; then
        if [ "$avail_kb" -le $((used_kb + 65536)) ]; then
            echo -e "${RED}❌ 当前 Swap 已使用 $((used_kb / 1024))MB，但可用物理内存仅 $((avail_kb / 1024))MB，关闭 Swap 可能触发 OOM，已取消${R}" >&2
            return 1
        fi
    fi
    return 0
}

swap_create_or_resize() {
    local raw_size="$1"
    local swappiness="${2:-10}"
    _swap_check_env || return 1
    if ! [[ "$raw_size" =~ ^[0-9]{3,5}$ ]]; then
        echo -e "${RED}❌ Swap 大小必须是 128-16384 之间的整数（MB）${R}" >&2
        return 1
    fi
    local size_mb=$((10#$raw_size))
    if [ "$size_mb" -lt 128 ] || [ "$size_mb" -gt 16384 ]; then
        echo -e "${RED}❌ Swap 大小必须在 128MB - 16384MB 之间${R}" >&2
        return 1
    fi
    if [ -L "$SWAP_FILE" ] || [ -d "$SWAP_FILE" ]; then
        echo -e "${RED}❌ ${SWAP_FILE} 是软链或目录，拒绝操作${R}" >&2
        return 1
    fi

    local avail_mb old_bytes old_mb=0
    avail_mb=$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}') || avail_mb=""
    if [ -f "$SWAP_FILE" ]; then
        old_bytes=$(stat -c '%s' "$SWAP_FILE" 2>/dev/null) || old_bytes=""
        [[ "$old_bytes" =~ ^[0-9]+$ ]] && old_mb=$((old_bytes / 1048576))
    fi
    if [[ "$avail_mb" =~ ^[0-9]+$ ]] && [ $((avail_mb + old_mb - size_mb)) -lt 512 ]; then
        echo -e "${RED}❌ 根目录可用空间不足：当前可用 ${avail_mb}MB（旧 Swap ${old_mb}MB），创建 ${size_mb}MB 后剩余不足 512MB${R}" >&2
        return 1
    fi

    if _swap_is_active "$SWAP_FILE"; then
        _swap_can_safely_disable "$SWAP_FILE" || return 1
        echo -e "${Y}正在关闭现有 ${SWAP_FILE}...${R}"
        if ! swapoff "$SWAP_FILE" 2>/dev/null; then
            echo -e "${RED}❌ swapoff ${SWAP_FILE} 失败，原 Swap 保留未改动${R}" >&2
            return 1
        fi
    fi

    local fs_type
    fs_type=$(df -T / 2>/dev/null | awk 'NR==2 {print $2}') || fs_type=""
    echo -e "${Y}正在创建 ${size_mb}MB Swap 文件 (${SWAP_FILE})...${R}"
    rm -f "$SWAP_FILE" 2>/dev/null || true

    local used_dd=0
    if [ "$fs_type" = "btrfs" ]; then
        used_dd=1
        if ! (umask 077; : > "$SWAP_FILE"); then
            echo -e "${RED}❌ 无法创建 ${SWAP_FILE}${R}" >&2
            return 1
        fi
        chattr +C "$SWAP_FILE" 2>/dev/null || true
        if ! (umask 077; dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size_mb" status=none 2>/dev/null); then
            rm -f "$SWAP_FILE" 2>/dev/null
            echo -e "${RED}❌ btrfs Swap 文件写入失败${R}" >&2
            return 1
        fi
    else
        if command -v fallocate >/dev/null 2>&1 && (umask 077; fallocate -l "${size_mb}M" "$SWAP_FILE" 2>/dev/null); then
            used_dd=0
        else
            used_dd=1
            if ! (umask 077; dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size_mb" status=none 2>/dev/null); then
                rm -f "$SWAP_FILE" 2>/dev/null
                echo -e "${RED}❌ Swap 文件创建失败${R}" >&2
                return 1
            fi
        fi
    fi

    if ! chmod 600 "$SWAP_FILE" 2>/dev/null || ! mkswap "$SWAP_FILE" >/dev/null 2>&1; then
        rm -f "$SWAP_FILE" 2>/dev/null
        echo -e "${RED}❌ 初始化 Swap 失败（chmod 或 mkswap 异常）${R}" >&2
        return 1
    fi

    if ! swapon "$SWAP_FILE" 2>/dev/null; then
        if [ "$used_dd" -eq 0 ]; then
            echo -e "${Y}fallocate 分配的文件无法直接启用，改用 dd 重试...${R}"
            rm -f "$SWAP_FILE" 2>/dev/null
            if ! (umask 077; dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size_mb" status=none 2>/dev/null) \
                || ! chmod 600 "$SWAP_FILE" 2>/dev/null \
                || ! mkswap "$SWAP_FILE" >/dev/null 2>&1 \
                || ! swapon "$SWAP_FILE" 2>/dev/null; then
                rm -f "$SWAP_FILE" 2>/dev/null
                echo -e "${RED}❌ 启用 Swap 失败（当前文件系统或虚拟化平台可能不支持 swapfile）${R}" >&2
                return 1
            fi
        else
            rm -f "$SWAP_FILE" 2>/dev/null
            echo -e "${RED}❌ swapon ${SWAP_FILE} 失败${R}" >&2
            return 1
        fi
    fi

    if ! _swap_fstab_ensure "$SWAP_FILE" /etc/fstab; then
        echo -e "${Y}⚠️  写入 /etc/fstab 失败，当前已生效但重启后不会自动挂载${R}" >&2
    fi
    if [ -n "$swappiness" ]; then
        if ! _swap_set_swappiness "$swappiness"; then
            echo -e "${Y}⚠️  vm.swappiness 持久化失败，Swap 本身已启用${R}" >&2
        fi
    fi
    echo -e "${G}✅ ${size_mb}MB Swap 已启用并持久化！${R}"
    LC_ALL=C free -h 2>/dev/null || true
    return 0
}

swap_remove() {
    local in_fstab=0
    [ -f /etc/fstab ] && awk -v p="$SWAP_FILE" '$1 == p {found=1} END{exit !found}' /etc/fstab 2>/dev/null && in_fstab=1
    if ! _swap_is_active "$SWAP_FILE" && [ ! -e "$SWAP_FILE" ] && [ "$in_fstab" -eq 0 ]; then
        echo -e "${Y}未检测到 ${SWAP_FILE}${R}"
        return 0
    fi
    if _swap_is_active "$SWAP_FILE"; then
        _swap_can_safely_disable "$SWAP_FILE" || return 1
        echo -e "${Y}正在关闭 ${SWAP_FILE}...${R}"
        if ! swapoff "$SWAP_FILE" 2>/dev/null; then
            echo -e "${RED}❌ swapoff ${SWAP_FILE} 失败，已取消删除${R}" >&2
            return 1
        fi
    fi
    if [ -f "$SWAP_FILE" ] && [ ! -L "$SWAP_FILE" ]; then
        rm -f "$SWAP_FILE" 2>/dev/null || {
            echo -e "${RED}❌ 删除 ${SWAP_FILE} 失败${R}" >&2
            return 1
        }
    fi
    _swap_fstab_remove "$SWAP_FILE" /etc/fstab || echo -e "${Y}⚠️  清理 /etc/fstab 失败，请手动检查${R}" >&2
    rm -f "$SWAP_SYSCTL_CONF" 2>/dev/null || true
    echo -e "${G}✅ 已关闭并移除 ${SWAP_FILE}${R}"
    LC_ALL=C free -h 2>/dev/null || true
    return 0
}

swap_manage() {
    while true; do
        clear 2>/dev/null
        local mem_mb rec_mb swap_info disk_avail cur_swappiness
        mem_mb=$(_get_mem_mb) || mem_mb=""
        rec_mb=$(_swap_recommended_mb "$mem_mb")
        swap_info=$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2 " (已用 " $3 ")"; exit}') || swap_info="未知"
        disk_avail=$(df -h / 2>/dev/null | awk 'NR==2{print $4}') || disk_avail="未知"
        cur_swappiness=$(sysctl -n vm.swappiness 2>/dev/null) || cur_swappiness="未知"

        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║          💾 Swap 虚拟内存管理              ║${R}"
        echo -e "${G}╚═══════════════════════════════════════════╝${R}"
        echo -e "物理内存: ${C}${mem_mb:-未知}MB${R} | 当前 Swap: ${C}${swap_info}${R}"
        echo -e "根分区可用: ${C}${disk_avail}${R} | vm.swappiness: ${C}${cur_swappiness}${R}"
        echo -e "--------------------"
        echo -e "${G}1. 智能一键配置 Swap${R}   ${H}(推荐 ${rec_mb}MB + vm.swappiness=10)${R}"
        echo -e "${Y}2. 自定义大小添加/调整 Swap${R} ${H}(128 - 16384 MB)${R}"
        echo -e "${C}3. 调整 vm.swappiness${R}  ${H}(0-100，小内存 VPS 推荐 10)${R}"
        echo -e "${RED}4. 关闭并删除 /swapfile${R}"
        echo -e "--------------------"
        echo -e "${H}0. 返回上一级选单${R}"
        local sc=""
        if ! read -r -e -p "请输入你的选择: " sc; then
            echo "" >&2
            break
        fi
        case "$sc" in
            1)
                swap_create_or_resize "$rec_mb" 10
                _pause_key
                ;;
            2)
                local sz=""
                if ! read -r -e -p "请输入 Swap 大小 (MB，回车默认 ${rec_mb}): " sz; then
                    echo "" >&2; break
                fi
                sz=$(_trim_ws "$sz")
                [ -z "$sz" ] && sz="$rec_mb"
                swap_create_or_resize "$sz" 10
                _pause_key
                ;;
            3)
                local sw=""
                if ! read -r -e -p "请输入 vm.swappiness (0-100，回车默认 10): " sw; then
                    echo "" >&2; break
                fi
                sw=$(_trim_ws "$sw")
                [ -z "$sw" ] && sw="10"
                if _swap_set_swappiness "$sw"; then
                    echo -e "${G}✅ vm.swappiness 已设为 ${sw} 并持久化到 ${SWAP_SYSCTL_CONF}${R}"
                fi
                _pause_key
                ;;
            4)
                local cf=""
                if ! read -r -e -p "确认关闭并删除 ${SWAP_FILE}？[y/N]: " cf; then
                    echo "" >&2; break
                fi
                if [[ "$cf" =~ ^[Yy]$ ]]; then
                    swap_remove
                else
                    echo -e "${Y}已取消${R}"
                fi
                _pause_key
                ;;
            0|"") break ;;
        esac
    done
}

smart_auto_optimize() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║          🚀 网络与内核优化中心             ║${R}"
        echo -e "╚═══════════════════════════════════════════╝${R}"
        
        local current_kernel
        current_kernel=$(uname -r) || current_kernel="unknown"
        local current_cc
        current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || current_cc=""
        local current_mode="默认设置"
        if [ -f "$MODE_FILE" ]; then
            current_mode=$(cat "$MODE_FILE")
        elif [ -f "$ADV_MODE_FILE" ]; then
            current_mode=$(cat "$ADV_MODE_FILE")
        elif [ "$current_cc" = "bbr" ]; then
            current_mode="原版 BBR"
        elif [ "$current_cc" = "cubic" ]; then
            current_mode="默认设置"
        fi
        
        echo -e "当前内核: ${C}$current_kernel${R}"
        echo -e "当前模式: ${Y}$current_mode${R}\n"
        echo -e "Linux系统内核参数优化"
        echo -e "--------------------"
        echo -e "${Y}1 均衡优化模式：       ${R}在性能与资源消耗之间取得平衡，适合日常使用。"
        echo -e "${Y}2 直播优化模式：       ${R}针对直播推流优化，UDP 缓冲区加大，减少延迟。"
        echo -e "${Y}3 还原默认设置：       ${R}将系统设置还原为默认配置。"
        echo -e "${C}4 XanMod BBRv3 内核管理${R}"
        echo -e "${C}5 开启原版 BBR 加速 (teddysun)${R}"
        echo -e "${G}6 高级代理调优：       ${R}动态推导TCP防OOM，带快照精准回滚，适合日常。"
        echo -e "${G}7 高级直播调优：       ${R}动态TCP+加大UDP缓冲防OOM防花屏，适合TikTok。"
        echo -e "${G}8 还原高级调优：       ${R}从快照精准还原出厂网络参数。"
        echo -e "${C}9 Swap 虚拟内存管理：  ${R}一键添加/调整/关闭 Swap 并优化 swappiness 防 OOM。"
        echo -e "--------------------"
        echo -e "${H}0. 返回上一级选单${R}"
        echo -e "--------------------"
        if ! read -r -e -p "请输入你的选择: " c; then
            echo "" >&2
            break
        fi
        
        case "$c" in
            1) clear 2>/dev/null; if apply_optimize balance "均衡优化模式"; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            2) clear 2>/dev/null; if apply_optimize live "直播优化模式"; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            3) clear 2>/dev/null; if restore_default; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            4) clear 2>/dev/null; xanmod_manage ;;
            5) clear 2>/dev/null; bbr_kernel_manage ;;
            6) clear 2>/dev/null; if apply_advanced_optimize proxy "高级代理调优"; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            7) clear 2>/dev/null; if apply_advanced_optimize live "高级直播调优"; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            8) clear 2>/dev/null; if restore_advanced_default; then echo -e "${G}操作完成${R}"; else echo -e "${RED}操作未完成${R}"; fi; _pause_key ;;
            9) clear 2>/dev/null; swap_manage ;;
            0|"") break ;;
        esac
    done
}

# ================= 融合科技佬的 XanMod 核心逻辑 =================
xanmod_add_repo() {
    local keyring="/usr/share/keyrings/xanmod-archive-keyring.gpg"
    local list_file="/etc/apt/sources.list.d/xanmod-release.list"
    local key_url="https://dl.xanmod.org/archive.key"
    local os_codename=""

    if command -v lsb_release >/dev/null 2>&1; then
        os_codename=$(lsb_release -sc 2>/dev/null | tr -d '\r')
        os_codename="${os_codename#"${os_codename%%[![:space:]]*}"}"
        os_codename="${os_codename%"${os_codename##*[![:space:]]}"}"
    elif [ -r /etc/os-release ]; then
        os_codename=$(awk -F= '/^VERSION_CODENAME=/{gsub(/["'\''\r[:space:]]/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null)
    fi

    if [ -z "$os_codename" ]; then
        echo -e "${RED}无法获取系统代号，无法配置XanMod源${R}"
        return 1
    fi
    local orig_codename="$os_codename"

    case "$os_codename" in
        bookworm|trixie|forky|sid|noble|plucky|questing|resolute) ;;
        *)
            echo -e "${RED}XanMod 官方已停止对当前系统($orig_codename)的 APT 源支持，请升级至 Debian12 / Ubuntu24 或更高版本。${R}"
            return 1
            ;;
    esac

    echo -e "${Y}正在安装依赖并下载密钥...${R}"
    apt-get update -y >/dev/null 2>&1 || true
    if ! apt-get install -y wget gnupg ca-certificates curl >/dev/null 2>&1; then
        if ! command -v gpg >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
            echo -e "${RED}依赖安装失败（缺少 gpg 或 curl），无法配置 XanMod 源${R}"
            return 1
        fi
    fi
    if ! command -v gpg >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        echo -e "${RED}缺少 gpg 或 curl，无法配置 XanMod 源${R}"
        return 1
    fi
    mkdir -p /usr/share/keyrings /etc/apt/sources.list.d || {
        echo -e "${RED}无法创建 APT 源或密钥目录${R}"
        return 1
    }
    local key_tmp keyring_tmp list_tmp
    key_tmp=$(mktemp /tmp/.yw_xanmod_key.XXXXXX 2>/dev/null) || {
        echo -e "${RED}无法创建临时密钥文件（/tmp 满或只读）${R}"
        return 1
    }
    _yw_cleanup_add "$key_tmp"
    if ! curl -q -fsSL --connect-timeout 10 --max-time 30 -o "$key_tmp" "$key_url" || [ ! -s "$key_tmp" ]; then
        echo -e "${RED}官方密钥下载失败${R}"
        rm -f "$key_tmp" 2>/dev/null
        _yw_cleanup_remove "$key_tmp"
        return 1
    fi
    keyring_tmp=$(mktemp /usr/share/keyrings/.xanmod-keyring.XXXXXX 2>/dev/null) || {
        echo -e "${RED}无法在 /usr/share/keyrings 创建临时密钥环文件${R}"
        rm -f "$key_tmp" 2>/dev/null
        _yw_cleanup_remove "$key_tmp"
        return 1
    }
    _yw_cleanup_add "$keyring_tmp"
    if ! gpg --dearmor --yes -o "$keyring_tmp" < "$key_tmp" || [ ! -s "$keyring_tmp" ]; then
        echo -e "${RED}官方密钥导入失败${R}"
        rm -f "$key_tmp" "$keyring_tmp" 2>/dev/null
        _yw_cleanup_remove "$key_tmp"
        _yw_cleanup_remove "$keyring_tmp"
        return 1
    fi
    rm -f "$key_tmp" 2>/dev/null
    _yw_cleanup_remove "$key_tmp"
    chmod 644 "$keyring_tmp" 2>/dev/null || true
    if ! mv -f "$keyring_tmp" "$keyring" 2>/dev/null; then
        echo -e "${RED}无法写入密钥环文件 $keyring${R}"
        rm -f "$keyring_tmp" 2>/dev/null
        _yw_cleanup_remove "$keyring_tmp"
        return 1
    fi
    _yw_cleanup_remove "$keyring_tmp"

    list_tmp=$(mktemp /etc/apt/sources.list.d/.xanmod-release.XXXXXX 2>/dev/null) || {
        echo -e "${RED}无法创建临时源配置文件${R}"
        return 1
    }
    _yw_cleanup_add "$list_tmp"
    if ! printf 'deb [signed-by=%s] http://deb.xanmod.org %s main\n' "$keyring" "$os_codename" > "$list_tmp" 2>/dev/null || [ ! -s "$list_tmp" ]; then
        echo -e "${RED}写入 XanMod 源临时文件失败${R}"
        rm -f "$list_tmp" 2>/dev/null
        _yw_cleanup_remove "$list_tmp"
        return 1
    fi
    chmod 644 "$list_tmp" 2>/dev/null || true
    if ! mv -f "$list_tmp" "$list_file" 2>/dev/null; then
        echo -e "${RED}无法写入 XanMod 源配置 $list_file${R}"
        rm -f "$list_tmp" 2>/dev/null
        _yw_cleanup_remove "$list_tmp"
        return 1
    fi
    _yw_cleanup_remove "$list_tmp"
    echo -e "${G}XanMod 源配置完成 (系统代号: $os_codename)${R}"
}

xanmod_detect_psabi_level() {
    local psabi_output=""
    # 使用单词边界匹配并严格锚定 ^flags\s*: 行，避免误匹配 vmx flags 或子串
    # 注：x86-64-v2 对应 /proc/cpuinfo 中的 flag 名为 lahf_lm（并非 lahf）
    psabi_output=$(awk '
        function has(f) { return $0 ~ "(^|[[:space:]])" f "([[:space:]]|$)" }
        /^flags[[:space:]]*:/ {
            found = 1
            if (has("lm") && has("cmov") && has("cx8") && has("fpu") && has("fxsr") && has("mmx") && has("syscall") && has("sse2")) level = 1
            if (level == 1 && has("cx16") && has("lahf_lm") && has("popcnt") && has("sse4_1") && has("sse4_2") && has("ssse3")) level = 2
            if (level == 2 && has("avx") && has("avx2") && has("bmi1") && has("bmi2") && has("f16c") && has("fma") && (has("abm") || has("lzcnt")) && has("movbe") && has("xsave")) level = 3
            if (level == 3 && has("avx512f") && has("avx512bw") && has("avx512cd") && has("avx512dq") && has("avx512vl")) level = 4
            if (level > 0) { print level; exit 0 }
            exit 1
        }
        END { if (!found) exit 1 }
    ' /proc/cpuinfo 2>/dev/null) || return 1
    printf '%s' "$psabi_output" | tr -dc '0-9' | head -c 1
}

xanmod_package_available() {
    local package="$1"
    # Candidate: (none) 表示包存在但无候选版本，必须排除；版本号恒以数字开头
    # LC_ALL=C：apt 输出走 gettext，中文 locale 下是"候选："而非"Candidate:"，必须固定英文再 grep
    LC_ALL=C apt-cache policy "$package" 2>/dev/null | grep -q 'Candidate: [0-9]'
}

xanmod_check_env() {
    local arch vi
    arch=$(uname -m 2>/dev/null) || arch=""
    if [ "$arch" != "x86_64" ]; then
        echo -e "${RED}❌ 当前系统架构为 ${arch:-unknown}，XanMod 内核仅支持 x86_64 (amd64)${R}" >&2
        return 1
    fi
    vi=$(systemd-detect-virt 2>/dev/null) || vi=""
    if [[ "$vi" =~ ^(lxc|openvz|docker|podman|systemd-nspawn)$ ]]; then
        echo -e "${RED}❌ 检测到容器环境 (${vi})，无法更换内核（容器与宿主机共享内核）${R}" >&2
        return 1
    fi
    return 0
}

xanmod_check_boot_space() {
    local avail_mb
    avail_mb=$(df -Pm /boot 2>/dev/null | awk 'NR==2 {print $4}')
    if [[ "$avail_mb" =~ ^[0-9]+$ ]] && [ "$avail_mb" -gt 0 ] && [ "$avail_mb" -lt 150 ]; then
        echo -e "${RED}❌ /boot 分区剩余空间仅 ${avail_mb}MB（至少需要 150MB）${R}" >&2
        echo -e "${Y}空间不足会导致 initramfs 生成不完整，重启后无法引导。请先清理旧内核（如 apt-get autoremove --purge）后重试。${R}" >&2
        return 1
    fi
    return 0
}

xanmod_verify_boot_artifacts() {
    local boot_dir="${1:-/boot}"
    local f size
    local has_vmlinuz=0
    local has_initrd=0

    for f in "${boot_dir}"/vmlinuz-*xanmod*; do
        if [ -e "$f" ] && [ -s "$f" ]; then
            has_vmlinuz=1
            break
        fi
    done

    for f in "${boot_dir}"/initrd.img-*xanmod* "${boot_dir}"/initramfs-*xanmod*; do
        if [ -e "$f" ]; then
            size=$(stat -c '%s' "$f" 2>/dev/null) || size=""
            if [[ "$size" =~ ^[0-9]+$ ]]; then
                if [ "$size" -ge 1048576 ]; then
                    has_initrd=1
                    break
                fi
            elif [ -s "$f" ]; then
                has_initrd=1
                break
            fi
        fi
    done

    local grub_cfg="${boot_dir}/grub/grub.cfg"
    local grub_ok=1
    if [ -f "$grub_cfg" ] && ! grep -q 'xanmod' "$grub_cfg" 2>/dev/null; then
        grub_ok=0
        if [ "$boot_dir" = "/boot" ] && command -v update-grub >/dev/null 2>&1; then
            echo -e "${Y}GRUB 配置中暂未检测到 xanmod 条目，正在尝试重新执行 update-grub...${R}" >&2
            update-grub >/dev/null 2>&1 || true
            if grep -q 'xanmod' "$grub_cfg" 2>/dev/null; then
                grub_ok=1
            fi
        fi
    fi

    if [ "$has_vmlinuz" -ne 1 ] || [ "$has_initrd" -ne 1 ] || [ "$grub_ok" -ne 1 ]; then
        echo -e "${RED}❌ 引导文件校验失败！请绝对不要现在重启服务器！${R}" >&2
        [ "$has_vmlinuz" -ne 1 ] && echo -e "${RED}   - 缺失或空的内核镜像: ${boot_dir}/vmlinuz-*xanmod*${R}" >&2
        [ "$has_initrd" -ne 1 ] && echo -e "${RED}   - 缺失或异常过小(<1MB)的 initramfs: ${boot_dir}/initrd.img-*xanmod*${R}" >&2
        [ "$grub_ok" -ne 1 ] && echo -e "${RED}   - ${grub_cfg} 中未找到 xanmod 启动项${R}" >&2
        echo -e "${Y}   请先手动修复并确认无误后再重启：${R}" >&2
        echo -e "${C}   dpkg --configure -a && update-initramfs -u -k all && update-grub${R}" >&2
        return 1
    fi
    return 0
}

xanmod_detect_package() {
    local mode="${1:-safe}"
    local psabi_level=""
    local level=""
    local package=""
    local prefix_list=""

    psabi_level=$(xanmod_detect_psabi_level) || return 1
    [ -n "$psabi_level" ] || return 1
    [ "$psabi_level" -gt 3 ] && psabi_level=3

    apt-get update -y >/dev/null 2>&1

    case "$mode" in
        lts_auto)
            prefix_list="linux-xanmod-lts linux-xanmod"
            for prefix in $prefix_list; do
                level="$psabi_level"
                while [ "$level" -ge 1 ]; do
                    package="${prefix}-x64v${level}"
                    if xanmod_package_available "$package"; then
                        echo -e "${G}已自动匹配合适安装包: $package${R}" >&2
                        printf '%s\n' "$package"
                        return 0
                    fi
                    level=$((level - 1))
                done
            done
            ;;
        main_auto)
            prefix_list="linux-xanmod linux-xanmod-lts"
            for prefix in $prefix_list; do
                level="$psabi_level"
                while [ "$level" -ge 1 ]; do
                    package="${prefix}-x64v${level}"
                    if xanmod_package_available "$package"; then
                        echo -e "${G}已自动匹配合适安装包: $package${R}" >&2
                        printf '%s\n' "$package"
                        return 0
                    fi
                    level=$((level - 1))
                done
            done
            ;;
        safe|*)
            if xanmod_package_available "linux-xanmod-lts-x64v1"; then
                echo -e "${G}已选择稳定兼容安装包: linux-xanmod-lts-x64v1 (LTS + 通用 x64v1，与原版一致，含完整 BBRv3)${R}" >&2
                printf '%s\n' "linux-xanmod-lts-x64v1"
                return 0
            fi
            prefix_list="linux-xanmod-lts linux-xanmod"
            for prefix in $prefix_list; do
                level=1
                while [ "$level" -le "$psabi_level" ]; do
                    package="${prefix}-x64v${level}"
                    if xanmod_package_available "$package"; then
                        echo -e "${G}已自动匹配兼容安装包: $package${R}" >&2
                        printf '%s\n' "$package"
                        return 0
                    fi
                    level=$((level + 1))
                done
            done
            ;;
    esac

    echo -e "${RED}软件源中未找到适配此CPU的XanMod内核包${R}" >&2
    return 1
}

xanmod_installed() {
    dpkg-query -W -f='${Package}\n' 'linux-*xanmod*' 2>/dev/null | grep -q '^linux-.*xanmod'
}

xanmod_detect_installed_meta() {
    dpkg-query -W -f='${Status}\t${Package}\n' 'linux-xanmod*' 2>/dev/null \
        | awk -F'\t' '$1 == "install ok installed" && $2 ~ /^linux-xanmod(-(lts|edge|rt))?-x64v[1-4]$/ {print $2; exit}'
}

xanmod_install_or_update() {
    local action="$1"
    local profile="${2:-safe}"
    local package=""

    xanmod_check_env || return 1
    xanmod_check_boot_space || return 1

    xanmod_add_repo || {
        echo -e "${RED}XanMod官方仓库配置失败，请稍后重试${R}"
        return 1
    }

    if [ "$action" = "update" ]; then
        package=$(xanmod_detect_installed_meta)
        if [ -n "$package" ]; then
            echo -e "${G}检测到已安装内核轨道，保持同轨道更新: $package${R}"
        else
            package=$(xanmod_detect_package "$profile") || {
                echo -e "${RED}无法识别当前CPU或找不到匹配内核包，已取消安装${R}"
                return 1
            }
        fi
    else
        package=$(xanmod_detect_package "$profile") || {
            echo -e "${RED}无法识别当前CPU或找不到匹配内核包，已取消安装${R}"
            return 1
        }
    fi

    echo -e "${Y}正在更新软件源并安装内核 ($package，包大小约100MB，请耐心等待)...${R}"
    apt-get update -y
    if [ "$action" = "update" ]; then
        apt-get install -y --only-upgrade "$package" || apt-get install -y "$package" || {
            echo -e "${RED}XanMod内核更新失败，请检查软件源或稍后重试${R}"
            return 1
        }
    else
        apt-get install -y "$package" || {
            echo -e "${RED}XanMod内核安装失败，请检查软件源或稍后重试${R}"
            return 1
        }
    fi

    # 重启前校验 vmlinuz / initramfs / grub.cfg 是否完整生成
    xanmod_verify_boot_artifacts || return 1

    # 安装新内核后：保留用户已有调优模式（仅在无任何调优配置时才应用均衡模式），不再静默删除高级调优
    if [ -f "$ADV_MODE_FILE" ] || [ -f "$MODE_FILE" ]; then
        echo -e "${Y}已保留现有网络调优配置（更换内核后如需重新调优，可再次运行对应模式）${R}"
    else
        apply_optimize balance "均衡优化模式"
    fi
    
    echo -e "${G}XanMod BBRv3内核 ($package) 处理完成。重启后生效${R}"
    ask_reboot
}

xanmod_uninstall() {
    echo -e "${Y}正在卸载 XanMod 内核...${R}"
    # 卸载前确认存在其他已安装的非 XanMod 内核，防止误删唯一内核导致无法引导
    local other_kernels
    other_kernels=$(dpkg-query -W -f='${Status}\t${Package}\n' 'linux-image-*' 2>/dev/null \
        | awk -F'\t' '$1 == "install ok installed" && $2 ~ /^linux-image-[0-9]/ && $2 !~ /xanmod/ {print $2}')
    if [ -z "$other_kernels" ]; then
        echo -e "${RED}❌ 检测到系统中没有其他可用的非 XanMod 内核，拒绝卸载（防止重启后无法引导）${R}" >&2
        echo -e "${Y}请先安装系统默认内核（如 apt-get install -y linux-image-amd64 或 linux-image-generic）后再卸载 XanMod${R}" >&2
        _pause_key
        return 1
    fi
    # purge 检测退出码：失败时不能继续删源/keyring/grub，否则进入半卸载状态
    if ! apt-get purge -y 'linux-*xanmod*' 2>/dev/null; then
        echo -e "${RED}❌ apt-get purge 失败（dpkg 中断/锁/磁盘满），后续步骤已跳过${R}" >&2
        echo -e "${RED}   请手动执行：dpkg --configure -a && apt-get purge 'linux-*xanmod*'${R}" >&2
        _pause_key
        return 1
    fi
    apt-get autoremove -y 2>/dev/null || true   # 清理非关键，失败不致命
    if command -v update-grub >/dev/null 2>&1; then
        # 改 grub 前先备份：用户可能设置过 GRUB_DEFAULT=saved 或指定内核序号，静默丢失后无法还原
        local _grub_backup_ok=0
        local _grub_bak=""
        if [ -f /etc/default/grub ]; then
            _grub_bak="/etc/default/grub.bak.$(date +%s)"
            if cp -a /etc/default/grub "$_grub_bak" 2>/dev/null; then
                echo -e "${Y}已备份 GRUB 配置到 $_grub_bak${R}"
                echo -e "${Y}如需还原：cp -a $_grub_bak /etc/default/grub && update-grub${R}"
                _grub_backup_ok=1
            else
                echo -e "${RED}❌ GRUB 配置备份失败（可能磁盘满或权限不足），未改动 GRUB_DEFAULT${R}" >&2
                echo -e "${RED}   原配置保留，请手动备份后重试卸载${R}" >&2
            fi
        else
            echo -e "${Y}/etc/default/grub 不存在，跳过 GRUB_DEFAULT 修改${R}"
        fi
        # 只在备份成功时才改 GRUB_DEFAULT，否则保留原值（仅 update-grub 让卸载后内核列表生效）
        if [ "$_grub_backup_ok" -eq 1 ]; then
            if ! sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=0/g' /etc/default/grub 2>/dev/null; then
                echo -e "${RED}❌ 修改 /etc/default/grub 失败，请手动检查 GRUB_DEFAULT${R}" >&2
            fi
        fi
        if ! update-grub; then
            echo -e "${RED}❌ update-grub 失败：GRUB_DEFAULT 已改为 0，但 grub.cfg 未重新生成${R}" >&2
            echo -e "${RED}   请手动执行：update-grub 或 grub2-mkconfig -o /boot/grub2/grub.cfg${R}" >&2
            echo -e "${RED}   如需还原原 GRUB_DEFAULT：cp -a ${_grub_bak:-/etc/default/grub.bak} /etc/default/grub && update-grub${R}" >&2
        fi
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        if [ -d /boot/grub2 ]; then
            if ! grub2-mkconfig -o /boot/grub2/grub.cfg; then
                echo -e "${RED}❌ grub2-mkconfig 失败：grub.cfg 未重新生成，请手动执行${R}" >&2
            fi
        else
            echo -e "${Y}未检测到 /boot/grub2 目录，跳过 grub2-mkconfig${R}"
        fi
    else
        echo -e "${Y}未检测到 GRUB 工具，跳过引导配置更新${R}"
    fi
    rm -f /etc/apt/sources.list.d/xanmod-release.list
    rm -f /usr/share/keyrings/xanmod-archive-keyring.gpg
    echo -e "${G}XanMod内核已卸载。重启后生效${R}"
    ask_reboot
}

xanmod_manage() {
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${RED}仅支持 Debian/Ubuntu 系统安装 XanMod 内核${R}"
        _pause_key; return
    fi

    xanmod_check_env || { _pause_key; return 1; }

    if xanmod_installed; then
        while true; do
            clear 2>/dev/null
            local kernel_version
            kernel_version=$(uname -r) || kernel_version="unknown"
            echo -e "${G}您已安装xanmod的BBRv3内核${R}"
            echo -e "当前内核版本: ${C}$kernel_version${R}\n"
            echo -e "${Y}内核管理${R}"
            echo -e "------------------------"
            echo -e "${Y}1. 更新BBRv3内核              2. 卸载BBRv3内核${R}"
            echo -e "------------------------"
            echo -e "${H}0. 返回上一级选单${R}"
            if ! read -r -e -p "请输入你的选择: " sub_choice; then
                echo "" >&2
                break
            fi
            case $sub_choice in
                1) xanmod_install_or_update update ;;
                2) xanmod_uninstall ;;
                *) break ;;
            esac
        done
    else
        clear 2>/dev/null
        echo -e "${Y}设置BBR3加速${R}"
        echo -e "------------------------------------------------"
        echo -e "仅支持 Debian/Ubuntu (x86_64)"
        echo -e "请备份数据，将为你升级 Linux 内核开启 BBRv3"
        echo -e "------------------------------------------------"
        echo -e "${G}1. LTS 通用兼容版${R} (推荐/默认，linux-xanmod-lts-x64v1，与原版实装一致，VPS 最稳且含完整 BBRv3)"
        echo -e "${Y}2. LTS 本机指令集版${R} (按 CPU 自动选 x64v2/v3，物理机或确认宿主机兼容时选用)"
        echo -e "${RED}3. 主线最新版${R} (linux-xanmod MAIN，激进内核，不推荐用于云 VPS)"
        echo -e "${H}0. 取消返回${R}"
        echo -e "------------------------------------------------"
        local choice=""
        # EOF（如管道答案耗尽）不应默认放行安装内核——这是高风险操作
        if ! read -r -e -p "请选择内核分支 [默认 1]: " choice; then
            echo "" >&2
            echo -e "${RED}错误：输入 EOF，已取消（内核安装不会默认放行）${R}" >&2
            return 1
        fi
        case "$choice" in
            1|"") xanmod_install_or_update install safe ;;
            2) xanmod_install_or_update install lts_auto ;;
            3) xanmod_install_or_update install main_auto ;;
            *) echo -e "${Y}已取消${R}" ;;
        esac
    fi
}

# ================= Sing-Box 核心 =================
sb_init_conf() {
    # 重构：用 mktemp + sb_write_conf_atomic 替代裸 cat >
    # 解决三个问题：
    #   1. cat > 失败（磁盘满/RO/SELinux）被静默吞 → 配置为空但调用方误以为成功
    #   2. cat > 破坏软链（$SB_CONF 是软链时被替换成普通文件，与 sb_check 的原子写模式一致）
    #   3. 非原子写入：cat > 期间被中断留下半截配置
    mkdir -p /etc/sing-box || { echo -e "${RED}❌ mkdir /etc/sing-box 失败（权限/只读 fs）${R}" >&2; return 1; }
    chmod 750 /etc/sing-box 2>/dev/null || true
    mkdir -p "$META_DIR" 2>/dev/null && chmod 700 "$META_DIR" 2>/dev/null || true
    local _init_tmp
    _init_tmp=$(mktemp /tmp/.yw_sb_init.XXXXXX) || { echo -e "${RED}❌ mktemp 失败（/tmp 满/只读）${R}" >&2; return 1; }
    _yw_cleanup_add "$_init_tmp"
    if ! cat > "$_init_tmp" <<'EOF'
{
  "log": {"disabled": false, "level": "info", "timestamp": true},
  "inbounds": [],
  "outbounds": [
    {"type": "selector", "tag": "proxy", "outbounds": ["direct"], "default": "direct"},
    {"type": "direct", "tag": "direct"}
  ],
  "route": {
    "final": "proxy",
    "auto_detect_interface": true
  }
}
EOF
    then
        rm -f "$_init_tmp" 2>/dev/null
        _yw_cleanup_remove "$_init_tmp"
        echo -e "${RED}❌ 配置写入失败（cat 异常退出，可能磁盘满/权限）${R}" >&2
        return 1
    fi
    # 校验写入非空（cat 可能因磁盘满写一半）
    if [ ! -s "$_init_tmp" ]; then
        rm -f "$_init_tmp" 2>/dev/null
        _yw_cleanup_remove "$_init_tmp"
        echo -e "${RED}❌ 配置写入失败（cat > 临时文件为空，可能磁盘满/权限）${R}" >&2
        return 1
    fi
    if ! sb_write_conf_atomic "$_init_tmp" "$SB_CONF"; then
        rm -f "$_init_tmp" 2>/dev/null
        _yw_cleanup_remove "$_init_tmp"
        return 1
    fi
    rm -f "$_init_tmp" 2>/dev/null
    _yw_cleanup_remove "$_init_tmp"
    return 0
}

# 校验节点 tag 是否安全（防止 meta 文件路径穿越、隐藏文件或换行注入）
_sb_is_safe_tag() {
    local t="$1"
    [ -n "$t" ] || return 1
    case "$t" in
        .*|*/*|*\\*|*..*) return 1 ;;
        *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    esac
    return 0
}

# 校验 SNI / Host 域名格式（防止 OpenSSL -subj "/CN=..." 注入或非法字符）
_sb_is_valid_sni() {
    local sni="$1"
    [ -n "$sni" ] || return 1
    [ "${#sni}" -le 253 ] || return 1
    [[ "$sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$sni" != *..* ]] || return 1
    return 0
}

# 生成 EC P-256 自签证书（key.pem 严格 0600，父目录/子目录 0700）
_sb_gen_self_signed_cert() {
    local cert_dir="$1" sni="$2"
    if ! _sb_is_valid_sni "$sni"; then
        echo -e "${RED}❌ SNI/域名格式非法：${sni}${R}" >&2
        return 1
    fi
    if ! mkdir -p /etc/sing-box/certs || ! chmod 700 /etc/sing-box/certs 2>/dev/null; then
        echo -e "${RED}❌ 创建/收紧 /etc/sing-box/certs 失败${R}" >&2
        return 1
    fi
    if ! mkdir -p "$cert_dir"; then
        echo -e "${RED}❌ mkdir ${cert_dir} 失败（权限/只读 fs）${R}" >&2
        return 1
    fi
    if ! chmod 700 "$cert_dir" 2>/dev/null; then
        echo -e "${RED}❌ 证书目录权限收紧失败，已中止${R}" >&2
        rm -rf "$cert_dir"
        return 1
    fi
    rm -f "${cert_dir}/key.pem" "${cert_dir}/cert.pem" 2>/dev/null
    if ! (umask 077; openssl ecparam -genkey -name prime256v1 -out "${cert_dir}/key.pem" 2>/dev/null); then
        echo -e "${RED}❌ openssl ecparam 失败（/dev/urandom 不可用/磁盘满）${R}" >&2
        rm -rf "$cert_dir"
        return 1
    fi
    if ! openssl req -new -x509 -days 3650 -key "${cert_dir}/key.pem" -out "${cert_dir}/cert.pem" -subj "/CN=${sni}" 2>/dev/null; then
        echo -e "${RED}❌ openssl req 失败（key.pem 异常）${R}" >&2
        rm -rf "$cert_dir"
        return 1
    fi
    if [ ! -s "${cert_dir}/key.pem" ] || [ ! -s "${cert_dir}/cert.pem" ]; then
        echo -e "${RED}❌ 证书文件生成不完整${R}" >&2
        rm -rf "$cert_dir"
        return 1
    fi
    if ! chmod 600 "${cert_dir}/key.pem" 2>/dev/null; then
        echo -e "${RED}❌ 私钥权限收紧失败，${cert_dir}/key.pem 可能仍为 0644，已中止${R}" >&2
        rm -rf "$cert_dir"
        return 1
    fi
    return 0
}

# 等待 sing-box 服务进入 active 状态（先等待 1s 以暴露瞬时启动失败如端口冲突/配置错误）
_wait_singbox_active() {
    local max_tries="${1:-10}"
    local _tries=0
    sleep 1
    while [ "$_tries" -lt "$max_tries" ]; do
        systemctl is-active --quiet sing-box 2>/dev/null && return 0
        sleep 1
        _tries=$((_tries + 1))
    done
    return 1
}

# 原子写配置：统一处理普通文件与软链目标，同目录 mktemp + rename(2)，保留原文件权限（新文件默认 600）
# 用法：sb_write_conf_atomic <src_file> <target_file>
sb_write_conf_atomic() {
    local src="$1" dst="$2"
    if [ ! -s "$src" ]; then
        echo -e "${RED}❌ 配置生成失败：临时文件为空（jq 可能异常退出）${R}" >&2
        return 1
    fi
    local _target="$dst"
    if [ -L "$dst" ]; then
        _target=$(readlink -f "$dst" 2>/dev/null)
        if [ -z "$_target" ]; then
            echo -e "${RED}❌ 配置文件 $dst 是软链但无法解析目标${R}" >&2
            return 1
        fi
    fi
    local _orig_mode="600"
    if [ -e "$_target" ]; then
        local _m
        _m=$(stat -c '%a' "$_target" 2>/dev/null)
        [ -n "$_m" ] && _orig_mode="$_m"
    fi
    local _dst_dir _stage
    _dst_dir=$(dirname "$_target")
    mkdir -p "$_dst_dir" 2>/dev/null || {
        echo -e "${RED}❌ 无法创建配置目录 $_dst_dir${R}" >&2
        return 1
    }
    _stage=$(mktemp "${_dst_dir}/.yw_conf.XXXXXX" 2>/dev/null) || {
        echo -e "${RED}❌ 无法在 $_dst_dir 创建临时配置文件（磁盘满/权限）${R}" >&2
        return 1
    }
    if ! cp -f "$src" "$_stage" 2>/dev/null; then
        rm -f "$_stage" 2>/dev/null
        echo -e "${RED}❌ 写入临时配置文件 $_stage 失败（磁盘满/权限）${R}" >&2
        return 1
    fi
    chmod "$_orig_mode" "$_stage" 2>/dev/null || true
    if ! mv -f "$_stage" "$_target" 2>/dev/null; then
        rm -f "$_stage" 2>/dev/null
        echo -e "${RED}❌ 原子替换 $_target 失败（可能磁盘满或权限不足）${R}" >&2
        return 1
    fi
    [ "$src" != "$_target" ] && rm -f "$src" 2>/dev/null
    return 0
}

# 从备份文件原子回滚配置（保留软链语义与原权限）
sb_restore_conf_atomic() {
    local bak="$1" dst="$2"
    if [ ! -s "$bak" ]; then
        echo -e "${RED}❌ 回滚失败：备份文件缺失或为空 ($bak)${R}" >&2
        return 1
    fi
    local _rb_tmp
    _rb_tmp=$(mktemp /tmp/.yw_sb_rb.XXXXXX 2>/dev/null) || {
        echo -e "${RED}❌ 回滚失败：无法创建临时文件，请手动 cp -a $bak $dst${R}" >&2
        return 1
    }
    if ! cp -f "$bak" "$_rb_tmp" 2>/dev/null; then
        rm -f "$_rb_tmp" 2>/dev/null
        echo -e "${RED}❌ 回滚失败：无法读取备份 $bak，请手动 cp -a $bak $dst${R}" >&2
        return 1
    fi
    if ! sb_write_conf_atomic "$_rb_tmp" "$dst"; then
        rm -f "$_rb_tmp" 2>/dev/null
        echo -e "${RED}❌ 回滚失败：无法恢复配置，请手动 cp -a $bak $dst${R}" >&2
        return 1
    fi
    return 0
}

# 判断 sing-box 版本是否为 1.11+（1.11+ route.rules 要求显式 "action": "route"）
_sb_ver_is_111_plus() {
    command -v "$SB_BIN" >/dev/null 2>&1 || return 0
    local ver_line ver maj min
    ver_line=$("$SB_BIN" version 2>/dev/null | head -1)
    ver=$(printf '%s\n' "$ver_line" | grep -oE '[0-9]+\.[0-9]+' | head -1)
    [ -z "$ver" ] && return 0
    maj="${ver%%.*}"
    min="${ver#*.}"
    if ! [[ "$maj" =~ ^[0-9]+$ ]] || ! [[ "$min" =~ ^[0-9]+$ ]]; then
        return 0
    fi
    if [ "$maj" -gt 1 ] || { [ "$maj" -eq 1 ] && [ "$min" -ge 11 ]; }; then
        return 0
    fi
    return 1
}

# 判断 sing-box 版本是否 >= req_maj.req_min（缺失或无法解析时返回 1）
_sb_ver_at_least() {
    local req_maj="$1" req_min="$2"
    command -v "$SB_BIN" >/dev/null 2>&1 || return 1
    local ver_line ver maj min
    ver_line=$("$SB_BIN" version 2>/dev/null | head -1)
    ver=$(printf '%s\n' "$ver_line" | grep -oE '[0-9]+\.[0-9]+' | head -1)
    [ -z "$ver" ] && return 1
    maj="${ver%%.*}"
    min="${ver#*.}"
    if ! [[ "$maj" =~ ^[0-9]+$ ]] || ! [[ "$min" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    if [ "$maj" -gt "$req_maj" ] || { [ "$maj" -eq "$req_maj" ] && [ "$min" -ge "$req_min" ]; }; then
        return 0
    fi
    return 1
}

# 共享配置提交事务（要求调用方已持有 flock -x 200 且已生成 ${SB_CONF}.bak）
# 用法：_sb_commit_conf_tmp <tmp_file> <success_msg>
_sb_commit_conf_tmp() {
    local tmp_file="$1" success_msg="$2"
    if ! "$SB_BIN" check -c "$tmp_file" > "$CHECK_LOG" 2>&1; then
        echo -e "${RED}❌ 配置校验失败，原配置未改动，错误详情：${R}" >&2
        cat "$CHECK_LOG" >&2
        rm -f "$tmp_file" "${SB_CONF}.bak"
        return 1
    fi
    if ! sb_write_conf_atomic "$tmp_file" "$SB_CONF"; then
        rm -f "$tmp_file" "${SB_CONF}.bak"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        rm -f "${SB_CONF}.bak"
        echo -e "${G}✅ ${success_msg}（当前无 systemd，请手动重启 sing-box 生效）${R}"
        return 0
    fi
    echo -e "${Y}配置已写入，正在重启服务...${R}"
    _sb_commit_rollback_on_int() {
        echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
        if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
            rm -f "${SB_CONF}.bak"
        fi
        systemctl restart sing-box >/dev/null 2>&1
        exit 130
    }
    trap '_sb_commit_rollback_on_int' INT TERM HUP
    systemctl restart sing-box >/dev/null 2>&1
    local _active=0
    _wait_singbox_active 10 && _active=1
    trap - INT TERM HUP
    if [ "$_active" -eq 1 ]; then
        rm -f "${SB_CONF}.bak"
        echo -e "${G}✅ ${success_msg}${R}"
        return 0
    else
        echo -e "${RED}❌ Sing-Box 启动失败，正在回滚配置...${R}" >&2
        journalctl -u sing-box -n 10 --no-pager >&2
        if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
            rm -f "${SB_CONF}.bak"
        fi
        systemctl restart sing-box >/dev/null 2>&1
        if _wait_singbox_active 5; then
            echo -e "${RED}❌ 配置已回滚，原服务已恢复${R}" >&2
        else
            echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
        fi
        return 1
    fi
}

# 共享新入站节点提交事务（含 flock、重名/端口冲突复查、可选自签证书生成、原子落盘、防火墙、回滚）
# 用法：_sb_commit_new_inbound <node_tag> <port> <node_json> <proto_label> <link> [cert_dir] [cert_sni] [meta_json] [extra_hint]
_sb_commit_new_inbound() {
    local node_tag="$1"
    local port="$2"
    local node_json="$3"
    local proto_label="$4"
    local link="$5"
    local cert_dir="${6:-}"
    local cert_sni="${7:-}"
    local meta_json="${8:-}"
    local extra_hint="${9:-}"

    if [ -z "$node_json" ]; then
        echo -e "${RED}❌ 节点配置 JSON 为空，已取消${R}" >&2
        _pause_key
        return 1
    fi
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}" >&2
        _pause_key
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，并发保护失效，已取消${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi
        if jq -e --arg t "$node_tag" '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}节点名 $node_tag 已存在（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if jq -e --argjson p "$port" '(.inbounds // [] | map(select(.listen_port==$p)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}端口 $port 已被其他节点配置占用（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if [ -n "$cert_dir" ]; then
            if ! _sb_gen_self_signed_cert "$cert_dir" "$cert_sni"; then
                rm -f "${SB_CONF}.bak"
                exit 1
            fi
        fi

        if ! (umask 077; jq --argjson node "$node_json" '.inbounds = ((.inbounds // []) + [$node])' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成新配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            [ -n "$cert_dir" ] && rm -rf "$cert_dir"
            exit 1
        fi

        if "$SB_BIN" check -c "$SB_CONF.tmp" > "$CHECK_LOG" 2>&1; then
            if ! sb_write_conf_atomic "$SB_CONF.tmp" "$SB_CONF"; then
                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                [ -n "$cert_dir" ] && rm -rf "$cert_dir"
                exit 1
            fi
            if ! open_port "$port"; then
                echo -e "${Y}⚠️  端口 ${port} 防火墙放行未确认成功，请手动检查防火墙规则${R}" >&2
            fi
            if [ -n "$meta_json" ]; then
                if ! _sb_write_meta_atomic "${META_DIR}/${node_tag}.json" "$meta_json"; then
                    echo -e "${RED}⚠️  meta 文件写入失败，请手动保存下方节点链接${R}" >&2
                fi
            fi

            if ! command -v systemctl >/dev/null 2>&1; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ ${proto_label} 配置已写入！（当前无 systemd，请手动重启 sing-box 生效）${R}"
                echo -e "${C}节点链接: ${link}${R}"
                [ -n "$extra_hint" ] && echo -e "${C}${extra_hint}${R}"
                exit 0
            fi

            echo -e "${Y}节点配置已写入，正在重启服务...${R}"

            _new_inbound_rollback_on_int() {
                echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                [ -n "$cert_dir" ] && rm -rf "$cert_dir"
                [ -n "$meta_json" ] && rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                exit 130
            }
            trap '_new_inbound_rollback_on_int' INT TERM HUP
            systemctl restart sing-box >/dev/null 2>&1
            local _active=0
            _wait_singbox_active 10 && _active=1
            trap - INT TERM HUP
            if [ "$_active" -eq 1 ]; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ ${proto_label} 部署成功！${R}"
                echo -e "${C}节点链接: ${link}${R}"
                [ -n "$extra_hint" ] && echo -e "${C}${extra_hint}${R}"
            else
                echo -e "${RED}❌ Sing-Box 启动失败！可能是端口冲突或当前版本不支持该协议，正在回滚配置...${R}" >&2
                journalctl -u sing-box -n 10 --no-pager >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                [ -n "$cert_dir" ] && rm -rf "$cert_dir"
                [ -n "$meta_json" ] && rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                if _wait_singbox_active 5; then
                    echo -e "${RED}❌ 节点已回滚，链接暂不可用${R}" >&2
                else
                    echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
                fi
                exit 1
            fi
        else
            echo -e "${RED}❌ 校验失败，错误详情：${R}"
            cat "$CHECK_LOG"
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            [ -n "$cert_dir" ] && rm -rf "$cert_dir"
            exit 1
        fi
    ) 200>"$SB_CONF_LOCK"
    local _sub_rc=$?
    _pause_key
    return $_sub_rc
}

# 以 0600 权限原子写入 meta JSON 文件
_sb_write_meta_atomic() {
    local meta_path="$1" content="$2"
    mkdir -p "$META_DIR" 2>/dev/null && chmod 700 "$META_DIR" 2>/dev/null || return 1
    local _meta_tmp
    _meta_tmp=$(mktemp "${META_DIR}/.meta.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$content" > "$_meta_tmp" 2>/dev/null || [ ! -s "$_meta_tmp" ]; then
        rm -f "$_meta_tmp" 2>/dev/null
        return 1
    fi
    chmod 600 "$_meta_tmp" 2>/dev/null || { rm -f "$_meta_tmp" 2>/dev/null; return 1; }
    if ! mv -f "$_meta_tmp" "$meta_path" 2>/dev/null; then
        rm -f "$_meta_tmp" 2>/dev/null
        return 1
    fi
    return 0
}

# 原子写入 systemd service 文件
_sb_install_systemd_service() {
    local svc_path="/etc/systemd/system/sing-box.service"
    local svc_tmp
    svc_tmp=$(mktemp /etc/systemd/system/.sing-box.service.XXXXXX 2>/dev/null) || {
        echo -e "${RED}❌ 无法写入 systemd service 临时文件（/etc/systemd/system 不可写）${R}" >&2
        return 1
    }
    _yw_cleanup_add "$svc_tmp"
    if ! cat > "$svc_tmp" <<EOF
[Unit]
Description=Sing-Box Service
After=network.target nss-lookup.target
Wants=network-online.target
[Service]
Type=simple
User=root
ExecStart=$SB_BIN run -c $SB_CONF
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
# 安全加固
ProtectSystem=strict
ReadWritePaths=/etc/sing-box
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
RestrictSUIDSGID=true
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictNamespaces=true
RestrictRealtime=true
LockPersonality=true
MemoryDenyWriteExecute=true
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @resources
SystemCallErrorNumber=EPERM
[Install]
WantedBy=multi-user.target
EOF
    then
        rm -f "$svc_tmp" 2>/dev/null
        _yw_cleanup_remove "$svc_tmp"
        echo -e "${RED}❌ 写入 systemd service 临时文件失败${R}" >&2
        return 1
    fi
    if [ ! -s "$svc_tmp" ]; then
        rm -f "$svc_tmp" 2>/dev/null
        _yw_cleanup_remove "$svc_tmp"
        echo -e "${RED}❌ systemd service 临时文件为空（可能磁盘满）${R}" >&2
        return 1
    fi
    chmod 644 "$svc_tmp" 2>/dev/null || true
    if ! mv -f "$svc_tmp" "$svc_path" 2>/dev/null; then
        rm -f "$svc_tmp" 2>/dev/null
        _yw_cleanup_remove "$svc_tmp"
        echo -e "${RED}❌ 原子替换 $svc_path 失败${R}" >&2
        return 1
    fi
    _yw_cleanup_remove "$svc_tmp"
    return 0
}

sb_check() {
    if ! command -v "$SB_BIN" >/dev/null 2>&1; then
        echo -e "${RED}请先安装 Sing-Box${R}"; _pause_key; return 1;
    fi

    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，可能权限不足${R}" >&2
        return 1
    fi

    local _need_restart=0
    local _check_rc=0
    # 第一阶段：短锁检查/初始化（绝不在持锁状态下等待用户交互输入）
    (
        if [ ! -e "$SB_CONF" ]; then
            flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
            if [ ! -e "$SB_CONF" ]; then
                echo -e "${Y}未检测到配置文件，正在初始化基础配置...${R}"
                if ! sb_init_conf; then
                    echo -e "${RED}❌ 配置初始化失败（sb_init_conf 异常）${R}" >&2
                    exit 1
                fi
                exit 10
            fi
            exit 0
        fi
        flock -s 200 || { echo -e "${RED}❌ flock 获取共享锁失败${R}" >&2; exit 1; }
        if ! "$SB_BIN" check -c "$SB_CONF" > "$CHECK_LOG" 2>&1; then
            exit 20
        fi
        exit 0
    ) 200>"$SB_CONF_LOCK"
    _check_rc=$?

    if [ "$_check_rc" -eq 10 ]; then
        _need_restart=1
    elif [ "$_check_rc" -eq 20 ]; then
        # 在锁外输出错误详情并等待用户确认，避免持锁阻塞其他进程
        echo -e "${RED}❌ 检测到配置文件语法错误：${R}" >&2
        cat "$CHECK_LOG" >&2
        local _reset_ans=""
        if ! read -r -e -p "是否备份原配置并重置为基础配置（会清空现有节点）？[y/N]: " _reset_ans; then
            echo "" >&2
            echo -e "${Y}输入 EOF，已取消重置（原配置未改动）${R}" >&2
            _pause_key
            return 1
        fi
        if [[ ! "$_reset_ans" =~ ^[Yy]$ ]]; then
            echo -e "${Y}已取消重置（原配置未改动），请手动修复 $SB_CONF 后重试${R}" >&2
            _pause_key
            return 1
        fi
        # 第二阶段：重新获取独占锁并复检（防止等待期间已被其他终端修复）
        (
            flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
            if "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
                echo -e "${G}检测到配置文件已被其他进程修复，无需重置${R}"
                exit 0
            fi
            local _bak_file
            _bak_file="${SB_CONF}.bak.$(date +%s).$$"
            if ! cp -a "$SB_CONF" "$_bak_file" 2>/dev/null; then
                echo -e "${RED}❌ 备份失败：无法复制 $SB_CONF 到 $_bak_file（可能磁盘满或权限不足）${R}" >&2
                echo -e "${RED}   原配置未改动，请手动备份后重试：cp -a $SB_CONF ${SB_CONF}.manual_bak${R}" >&2
                exit 1
            fi
            if [ -L "$_bak_file" ] || [ ! -s "$_bak_file" ]; then
                rm -f "$_bak_file" 2>/dev/null
                if ! cp -aL "$SB_CONF" "$_bak_file" 2>/dev/null; then
                    echo -e "${RED}❌ 备份失败：无法复制 $SB_CONF 内容（软链解析失败或磁盘满）${R}" >&2
                    echo -e "${RED}   原配置未改动，请手动备份后重试${R}" >&2
                    exit 1
                fi
            fi
            touch "$_bak_file" 2>/dev/null
            # 备份只保留最近 5 份（兼容 GNU 与 BusyBox，不使用 head -n -5）
            ls -1 "${SB_CONF}.bak."* 2>/dev/null | sort -t. -k4,4nr -k5,5nr | awk 'NR>5' | xargs -r rm -f
            if ! sb_init_conf; then
                echo -e "${RED}❌ 配置重置失败（sb_init_conf 异常）${R}" >&2
                exit 1
            fi
            exit 10
        ) 200>"$SB_CONF_LOCK"
        _check_rc=$?
        if [ "$_check_rc" -eq 10 ]; then
            _need_restart=1
        elif [ "$_check_rc" -ne 0 ]; then
            _pause_key
            return 1
        fi
    elif [ "$_check_rc" -ne 0 ]; then
        _pause_key
        return 1
    fi

    # 无 systemd 环境（Alpine/精简容器）跳过 systemctl 校验，不阻断节点管理操作
    if ! command -v systemctl >/dev/null 2>&1; then
        echo -e "${Y}提示：当前系统无 systemd，已跳过服务状态检查（变更配置后请手动重启 sing-box）${R}" >&2
        return 0
    fi

    if [ "$_need_restart" -eq 1 ] || ! systemctl is-active --quiet sing-box 2>/dev/null; then
        systemctl restart sing-box >/dev/null 2>&1
        if ! _wait_singbox_active 10; then
            echo -e "${RED}❌ Sing-Box 服务无法启动（配置语法正常），请检查端口占用或执行 journalctl -u sing-box 排查${R}"
            _pause_key
            return 1
        fi
    fi
    return 0
}

# 从 GitHub API 获取 Sing-Box 最新稳定版本号
# 成功输出 x.y.z 格式版本号到 stdout 并返回 0；失败返回 1（不输出任何内容）
# jq 用 // empty：API 限流返回错误 JSON 时 .tag_name 是字面量 "null"，必须过滤掉否则拼出 sing-box-null-*.tar.gz
sb_fetch_latest_version() {
    local ver
    ver=$(curl -q -sL --connect-timeout 5 --max-time 15 https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null \
          | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^[vV]//')
    # 二次校验：必须是 x.y.z 格式，防止 API 返回异常字符串被当作版本号拼进下载 URL
    if [[ "$ver" =~ $SB_VER_REGEX ]]; then
        printf '%s' "$ver"
        return 0
    fi
    return 1
}

# 校验用户输入的版本号合法性（x.y.z 三段数字）
# 自动去除 v 前缀和空白；合法则输出归一化后的版本号，非法返回 1
# 不做 GitHub release 存在性校验——存在性由下载阶段负责（下载 404 时会显式报错）
sb_validate_version_input() {
    local ver="$1"
    # 先去除首尾空白（含空格、tab、CR），再去除可能的 v/V 前缀
    ver="${ver#"${ver%%[![:space:]]*}"}"
    ver="${ver%"${ver##*[![:space:]]}"}"
    ver="${ver#[vV]}"
    if [[ "$ver" =~ $SB_VER_REGEX ]]; then
        printf '%s' "$ver"
        return 0
    fi
    return 1
}

# 显示当前版本与服务详情
sb_show_current_version() {
    echo -e "${G}╔═══════════════════════════════════════════╗${R}"
    echo -e "║       Sing-Box 当前版本与服务状态          ║${R}"
    echo -e "${G}╚═══════════════════════════════════════════╝${R}"
    if ! command -v "$SB_BIN" >/dev/null 2>&1; then
        echo -e "  ${Y}Sing-Box 尚未安装${R}\n"
        echo -e "  GitHub 最新版本: ${H}请运行 [1] 安装最新版 获取${R}"
        _pause_key
        return 0
    fi
    local cur_ver cur_ver_num
    cur_ver=$("$SB_BIN" version 2>/dev/null | head -1)
    cur_ver_num=$(printf '%s\n' "$cur_ver" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?' | head -1)
    echo -e "  二进制路径: ${C}$SB_BIN${R}"
    # cur_ver 为空时二进制可能损坏（架构不匹配/截断/依赖缺失），显示诊断信息
    if [ -z "$cur_ver_num" ]; then
        echo -e "  当前版本:   ${RED}无法获取（二进制可能损坏）${R}"
        echo -e "  诊断:       ${H}file $SB_BIN; ldd $SB_BIN 2>&1 | head -3${R}"
    else
        echo -e "  当前版本:   ${Y}v${cur_ver_num}${R}"
    fi
    local svc_status
    if ! command -v systemctl >/dev/null 2>&1; then
        svc_status="${H}无 systemd（请手动管理）${R}"
    elif systemctl is-active --quiet sing-box 2>/dev/null; then
        svc_status="${G}运行中 (active)${R}"
    elif systemctl is-enabled --quiet sing-box 2>/dev/null; then
        svc_status="${Y}已停止 (inactive)${R}"
    else
        svc_status="${H}未启用开机自启${R}"
    fi
    echo -e "  服务状态:   $svc_status"
    # 节点数量统计
    if [ -f "$SB_CONF" ]; then
        local inbound_cnt outbound_cnt
        inbound_cnt=$(jq -r '.inbounds | length' "$SB_CONF" 2>/dev/null)
        outbound_cnt=$(jq -r '.outbounds | length' "$SB_CONF" 2>/dev/null)
        echo -e "  节点数量:   ${C}${inbound_cnt:-0}${R} 个 inbound / ${C}${outbound_cnt:-0}${R} 个 outbound"
    fi
    # 配置语法校验：区分"二进制不可执行"与"配置损坏"
    if [ -z "$cur_ver_num" ]; then
        echo -e "  配置校验:   ${H}跳过（二进制不可执行）${R}"
    elif [ -f "$SB_CONF" ] && "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
        echo -e "  配置校验:   ${G}通过${R}"
    elif [ -f "$SB_CONF" ]; then
        echo -e "  配置校验:   ${RED}失败（请运行节点菜单排查）${R}"
    fi
    _pause_key
    return 0
}

# ================= 核心安装/切换版本函数 =================
# 用法：sb_install_version <target_version> <source_label>
#   <target_version>:  目标版本号，必须为 x.y.z 格式（不带 v 前缀）
#   <source_label>:    来源说明，用于日志（如 "最新版" / "公认稳定版" / "指定版本 v1.10.7"）
# 完整保留原 sb_install 的所有安全机制：
#   - 升级前备份旧二进制（同目录），失败可回滚
#   - 临时文件 + mv 原子替换
#   - 升级前用新二进制 check 现有配置，不兼容则回滚
#   - 升级失败自动回滚 + 服务重启校验
sb_install_version() {
    local target_ver="$1"
    local source_label="${2:-指定版本}"

    # 版本号二次校验（防御编程：上层应已校验过）
    if ! [[ "$target_ver" =~ $SB_VER_REGEX ]]; then
        echo -e "${RED}❌ 版本号格式非法：'$target_ver'，应为 x.y.z（如 1.11.4）${R}" >&2
        return 1
    fi

    local fresh=1
    local old_binary_backup=""
    if command -v "$SB_BIN" >/dev/null 2>&1; then
        fresh=0
        local cur_ver
        cur_ver=$("$SB_BIN" version 2>/dev/null | head -1)
        echo -e "${Y}Sing-Box 已安装 (${cur_ver})，即将切换到 ${source_label} v${target_ver}${R}"
        local cur_ver_num
        # 提取完整版本号（含预发布后缀），避免 pre-release → stable 切换被误判为同版本
        cur_ver_num=$(printf '%s\n' "$cur_ver" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?' | head -1)
        if [ -n "$cur_ver_num" ] && [ "$cur_ver_num" = "$target_ver" ]; then
            local confirm
            if ! read -r -e -p "检测到当前已是 v${target_ver}，是否仍然重新下载覆盖？[y/N]: " confirm; then
                echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
            fi
            [[ "$confirm" =~ ^[Yy]$ ]] || { _pause_key; return 0; }
        fi
    else
        echo -e "${Y}正在安装 Sing-Box ${source_label} v${target_ver}...${R}"
    fi
    local arch
    arch=$(uname -m) || { echo -e "${RED}❌ 无法获取系统架构${R}" >&2; return 1; }
    case "$arch" in
        x86_64) arch="amd64";;
        aarch64|arm64) arch="arm64";;
        armv7l) arch="armv7";;
        armv6l) arch="armv6";;
        riscv64) arch="riscv64";;
        ppc64le) arch="ppc64le";;
        *) echo -e "${RED}❌ 不支持 ${arch}，请到 GitHub 手动下载对应架构包${R}" >&2; return 1;;
    esac

    # SB_BIN 路径类型检测：若已存在且是目录，mv 会把文件移入目录而非替换，静默"成功"实则损坏
    if [ -e "$SB_BIN" ] && [ ! -f "$SB_BIN" ] && [ ! -L "$SB_BIN" ]; then
        echo -e "${RED}❌ $SB_BIN 已存在且不是常规文件/符号链接（可能是目录），已取消${R}" >&2
        echo -e "${RED}   请手动处理：ls -la $SB_BIN 确认类型后删除或重命名${R}" >&2
        return 1
    fi

    # 全新安装前预检 $SB_CONF 路径类型，避免先下载并替换二进制后再失败
    if [ "$fresh" -eq 1 ] && [ -e "$SB_CONF" ] && [ ! -f "$SB_CONF" ] && [ ! -L "$SB_CONF" ]; then
        echo -e "${RED}❌ $SB_CONF 已存在且不是常规文件/符号链接（可能是目录），已取消${R}" >&2
        return 1
    fi

    # 提前解析真实目标路径（软链安全），确保空间检查、临时文件与备份均位于同一文件系统
    local _real_bin="$SB_BIN"
    if [ -L "$SB_BIN" ]; then
        _real_bin=$(readlink -f "$SB_BIN" 2>/dev/null)
        if [ -z "$_real_bin" ]; then
            echo -e "${RED}❌ $SB_BIN 是软链但无法解析目标，已取消${R}" >&2
            return 1
        fi
    fi

    # 磁盘空间预检查：tarball ~20MB + 解压 ~60MB ≈ 80MB，留 100MB 余量
    # /tmp 通常是 tmpfs，小内存 VPS 上可能远小于根分区
    local _tmp_free_kb; _tmp_free_kb=$(df -P /tmp 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$_tmp_free_kb" ] && [ "$_tmp_free_kb" -lt 102400 ] 2>/dev/null; then
        echo -e "${RED}❌ /tmp 可用空间不足：当前 $((_tmp_free_kb/1024))MB，需 ≥100MB（下载+解压）${R}" >&2
        return 1
    fi
    local _bin_dir; _bin_dir=$(dirname "$_real_bin")
    local _bin_free_kb; _bin_free_kb=$(df -P "$_bin_dir" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$_bin_free_kb" ] && [ "$_bin_free_kb" -lt 51200 ] 2>/dev/null; then
        echo -e "${RED}❌ $_bin_dir 可用空间不足：当前 $((_bin_free_kb/1024))MB，需 ≥50MB${R}" >&2
        return 1
    fi
    if [ ! -w "$_bin_dir" ]; then
        echo -e "${RED}❌ $_bin_dir 不可写（可能是只读 fs），已取消${R}" >&2
        return 1
    fi

    echo -e "${Y}正在下载 Sing-Box v${target_ver} (linux-${arch})...${R}"
    mkdir -p /etc/sing-box || { echo -e "${RED}❌ mkdir /etc/sing-box 失败（权限/只读 fs）${R}" >&2; return 1; }
    local workdir
    workdir=$(mktemp -d /tmp/.yw_sbdl.XXXXXX) || {
        echo -e "${RED}❌ 无法创建临时目录（/tmp 满/只读/异常），已取消${R}" >&2
        return 1
    }
    _yw_cleanup_add "$workdir"
    local _staged_bin="${_real_bin}.new.$$"

    # -fL 让 HTTP 404 直接失败（curl 默认 404 仍返回 0）
    local dl_url="https://github.com/SagerNet/sing-box/releases/download/v${target_ver}/sing-box-${target_ver}-linux-${arch}.tar.gz"
    if ! curl -q -fL --connect-timeout 10 --max-time 120 -o "${workdir}/sb.tar.gz" "$dl_url" 2>/dev/null; then
        echo -e "${RED}❌ 下载失败：${dl_url}${R}" >&2
        echo -e "${RED}   可能原因：版本号不存在 / 该架构未发布 / GitHub 不可达${R}" >&2
        echo -e "${RED}   可访问 https://github.com/SagerNet/sing-box/releases 查看可用版本${R}" >&2
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        return 1
    fi
    local -a _tar_opts=()
    if tar --version 2>/dev/null | grep -qi 'GNU tar'; then
        _tar_opts=(--no-same-owner --no-same-permissions)
    fi
    tar "${_tar_opts[@]}" -xzf "${workdir}/sb.tar.gz" -C "$workdir" 2>/dev/null || {
        echo -e "${RED}❌ 解压失败${R}"
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        return 1
    }
    # [ -f ] 跟随符号链接：加 [ ! -L ] 拒绝符号链接
    [ -f "${workdir}/sing-box-${target_ver}-linux-${arch}/sing-box" ] && [ ! -L "${workdir}/sing-box-${target_ver}-linux-${arch}/sing-box" ] || {
        echo -e "${RED}❌ 二进制文件缺失或为符号链接（包结构异常）${R}"
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        return 1
    }

    # 升级前备份旧二进制（与 $_real_bin 同目录，保证回滚走同文件系统 rename(2)）
    if [ "$fresh" -eq 0 ] && [ -f "$_real_bin" ]; then
        old_binary_backup="${_real_bin}.old.$(date +%s).$$"
        if ! cp -aL "$_real_bin" "$old_binary_backup" 2>/dev/null; then
            echo -e "${RED}❌ 旧二进制备份失败（可能磁盘满或权限不足），无法回滚，已取消升级${R}" >&2
            rm -rf "$workdir" 2>/dev/null
            _yw_cleanup_remove "$workdir"
            return 1
        fi
        _yw_cleanup_add "$old_binary_backup"
    fi

    # 同目录临时文件 + mv 原子替换二进制，避免跨文件系统半截写入
    local _new_bin="${workdir}/sing-box-${target_ver}-linux-${arch}/sing-box"
    if ! chmod +x "$_new_bin" 2>/dev/null; then
        echo -e "${RED}❌ 无法设置执行位（可能是只读 fs 或 SELinux 拒绝），已取消${R}" >&2
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        [ -n "$old_binary_backup" ] && { rm -f "$old_binary_backup" 2>/dev/null; _yw_cleanup_remove "$old_binary_backup"; }
        return 1
    fi
    # 覆盖线上二进制之前先预检新二进制可执行性（架构不匹配/文件损坏时零破坏直接退出）
    if ! "$_new_bin" version >/dev/null 2>&1; then
        echo -e "${RED}❌ 新下载的二进制无法执行（架构不匹配、缺少动态库或文件损坏），已取消（原二进制未改动）${R}" >&2
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        [ -n "$old_binary_backup" ] && { rm -f "$old_binary_backup" 2>/dev/null; _yw_cleanup_remove "$old_binary_backup"; }
        return 1
    fi
    _yw_cleanup_add "$_staged_bin"
    if ! cp -f "$_new_bin" "$_staged_bin" 2>/dev/null; then
        echo -e "${RED}❌ 写入临时文件 $_staged_bin 失败（磁盘满/权限）${R}" >&2
        rm -f "$_staged_bin" 2>/dev/null
        _yw_cleanup_remove "$_staged_bin"
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        [ -n "$old_binary_backup" ] && { rm -f "$old_binary_backup" 2>/dev/null; _yw_cleanup_remove "$old_binary_backup"; }
        return 1
    fi
    chmod +x "$_staged_bin" 2>/dev/null
    if ! mv -f "$_staged_bin" "$_real_bin" 2>/dev/null; then
        echo -e "${RED}❌ 写入 $_real_bin 失败${R}" >&2
        rm -f "$_staged_bin" 2>/dev/null
        _yw_cleanup_remove "$_staged_bin"
        if [ -n "$old_binary_backup" ] && [ -f "$old_binary_backup" ]; then
            if mv -f "$old_binary_backup" "$_real_bin" 2>/dev/null; then
                _yw_cleanup_remove "$old_binary_backup"
                echo -e "${Y}已回滚旧二进制${R}"
            else
                # 回滚失败时从清理列表移除备份，避免退出脚本误删救命备份
                _yw_cleanup_remove "$old_binary_backup"
                echo -e "${RED}❌ 旧二进制回滚失败，备份保留在 $old_binary_backup，请手动 mv 救回${R}" >&2
            fi
        fi
        rm -rf "$workdir" 2>/dev/null
        _yw_cleanup_remove "$workdir"
        return 1
    fi
    _yw_cleanup_remove "$_staged_bin"
    rm -rf "$workdir" 2>/dev/null
    _yw_cleanup_remove "$workdir"

    if [ "$fresh" -eq 1 ]; then
        # fresh 路径：仅当现有配置非空时备份再重置（0 字节空文件不再误判备份失败）
        if [ -s "$SB_CONF" ]; then
            local _conf_bak
            _conf_bak="${SB_CONF}.bak.$(date +%s).$$"
            if ! cp -aL "$SB_CONF" "$_conf_bak" 2>/dev/null || [ ! -s "$_conf_bak" ]; then
                echo -e "${RED}❌ 配置备份失败（磁盘满/权限/SELinux），已回滚二进制安装${R}" >&2
                echo -e "${RED}   原配置未改动，请手动备份后重试：cp -aL $SB_CONF ${SB_CONF}.manual_bak${R}" >&2
                rm -f "$_conf_bak" 2>/dev/null
                rm -f "$_real_bin" 2>/dev/null
                if [ -L "$SB_BIN" ] && [ ! -e "$SB_BIN" ]; then
                    rm -f "$SB_BIN" 2>/dev/null
                fi
                return 1
            fi
            echo -e "${Y}检测到现有配置，已备份到 ${_conf_bak}${R}"
            echo -e "${Y}如需恢复节点：cp -aL ${_conf_bak} ${SB_CONF} && systemctl restart sing-box${R}"
        fi
        if ! sb_init_conf; then
            echo -e "${RED}❌ 配置初始化失败，二进制已就位但配置未写入${R}" >&2
            echo -e "${RED}   请手动检查 $SB_CONF 路径后重试${R}" >&2
            return 1
        fi
        # fresh 重置配置后清理 META_DIR 孤儿 meta 文件，避免重建同名节点时静默覆盖残留
        rm -f "$META_DIR"/*.json 2>/dev/null
        # systemd 环境检测：Alpine/OpenRC/无 systemd 容器下 systemctl 不存在
        if ! command -v systemctl >/dev/null 2>&1; then
            echo -e "${Y}⚠️  当前系统无 systemd（Alpine/OpenRC/精简容器），服务文件未安装${R}"
            echo -e "${Y}   二进制已就位 $SB_BIN，配置已写入 $SB_CONF${R}"
            echo -e "${Y}   请手动启动（断开 SSH 仍存活）：${R}"
            echo -e "${C}   setsid $SB_BIN run -c $SB_CONF > /var/log/sing-box.log 2>&1 &${R}"
            echo -e "${G}✅ Sing-Box ${source_label} v${target_ver} 安装成功（服务未自动启动）${R}"
            _pause_key
            return 0
        fi
        if ! _sb_install_systemd_service; then
            echo -e "${RED}   二进制与配置已就位，请手动创建 service 或用 setsid 启动${R}" >&2
            return 1
        fi
        if ! systemctl daemon-reload 2>/dev/null; then
            echo -e "${Y}⚠️  systemctl daemon-reload 失败（systemd 可能未运行），继续尝试 enable${R}" >&2
        fi
        systemctl enable sing-box --now >/dev/null 2>&1
        if ! _wait_singbox_active 10; then
            echo -e "${RED}❌ 安装完成但服务未启动（等待 10s 后仍未 active），最近日志：${R}" >&2
            journalctl -u sing-box -n 5 --no-pager 2>&1 | sed 's/^/  /' >&2
            return 1
        fi
        [ -n "$old_binary_backup" ] && { rm -f "$old_binary_backup" 2>/dev/null; _yw_cleanup_remove "$old_binary_backup"; }
    else
        # 升级：保留现有配置，重启服务并校验结果
        if ! command -v systemctl >/dev/null 2>&1; then
            echo -e "${Y}⚠️  当前系统无 systemd，二进制已替换为 v${target_ver}，请手动重启 sing-box${R}"
            [ -n "$old_binary_backup" ] && { rm -f "$old_binary_backup" 2>/dev/null; _yw_cleanup_remove "$old_binary_backup"; }
            _pause_key
            return 0
        fi
        _sb_upgrade_rollback() {
            if [ -n "$old_binary_backup" ] && [ -f "$old_binary_backup" ]; then
                if mv -f "$old_binary_backup" "$_real_bin" 2>/dev/null; then
                    chmod +x "$_real_bin" 2>/dev/null
                    _yw_cleanup_remove "$old_binary_backup"
                    echo -e "${G}已回滚到旧版本${R}"
                    return 0
                else
                    _yw_cleanup_remove "$old_binary_backup"
                    echo -e "${RED}❌ 旧二进制回滚失败，备份保留在 $old_binary_backup，请手动 mv 救回${R}" >&2
                    return 1
                fi
            else
                echo -e "${RED}无旧二进制备份可回滚，请手动处理${R}" >&2
                return 1
            fi
        }
        # 若可打开锁文件，则对配置初始化/校验/重启加独占锁，避免与节点增删并发冲突
        local _upg_rc=0
        if (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
            (
                flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，跳过并发保护继续升级${R}" >&2; }
                # 若升级时配置文件缺失，先初始化基础配置再校验
                if [ ! -f "$SB_CONF" ]; then
                    echo -e "${Y}未检测到配置文件，正在初始化基础配置...${R}"
                    if ! sb_init_conf; then
                        echo -e "${RED}❌ 配置初始化失败，正在回滚旧二进制...${R}" >&2
                        _sb_upgrade_rollback
                        exit 1
                    fi
                fi
                # 若 systemd unit 文件缺失，自动补装
                if [ ! -f /etc/systemd/system/sing-box.service ] && [ ! -f /lib/systemd/system/sing-box.service ] && [ ! -f /usr/lib/systemd/system/sing-box.service ]; then
                    echo -e "${Y}未检测到 sing-box.service，正在自动补装...${R}"
                    if _sb_install_systemd_service; then
                        systemctl daemon-reload 2>/dev/null || true
                        systemctl enable sing-box >/dev/null 2>&1 || true
                    else
                        echo -e "${Y}⚠️  自动补装 sing-box.service 失败，重启可能无法生效，请手动检查 /etc/systemd/system/sing-box.service${R}" >&2
                    fi
                fi
                # 先校验新二进制是否能解析现有配置，避免重启后服务挂
                if ! "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
                    echo -e "${RED}❌ 新二进制无法解析现有配置（可能版本不兼容），正在回滚旧二进制...${R}" >&2
                    _sb_upgrade_rollback
                    exit 1
                fi
                if ! systemctl restart sing-box >/dev/null 2>&1; then
                    echo -e "${Y}⚠️  systemctl restart 返回非 0，继续验证...${R}" >&2
                fi
                if ! _wait_singbox_active 10; then
                    echo -e "${RED}❌ 升级后服务未启动，正在回滚旧二进制...${R}" >&2
                    journalctl -u sing-box -n 5 --no-pager 2>&1 | sed 's/^/  /' >&2
                    if _sb_upgrade_rollback; then
                        systemctl restart sing-box >/dev/null 2>&1
                        if _wait_singbox_active 10; then
                            echo -e "${G}已回滚到旧版本，服务恢复正常${R}"
                        else
                            echo -e "${RED}回滚后服务仍未恢复，请手动检查（systemctl status sing-box）${R}" >&2
                        fi
                    fi
                    exit 1
                fi
                exit 0
            ) 200>"$SB_CONF_LOCK"
            _upg_rc=$?
        else
            if [ ! -f "$SB_CONF" ]; then
                echo -e "${Y}未检测到配置文件，正在初始化基础配置...${R}"
                if ! sb_init_conf; then
                    echo -e "${RED}❌ 配置初始化失败，正在回滚旧二进制...${R}" >&2
                    _sb_upgrade_rollback
                    return 1
                fi
            fi
            if [ ! -f /etc/systemd/system/sing-box.service ] && [ ! -f /lib/systemd/system/sing-box.service ] && [ ! -f /usr/lib/systemd/system/sing-box.service ]; then
                echo -e "${Y}未检测到 sing-box.service，正在自动补装...${R}"
                if _sb_install_systemd_service; then
                    systemctl daemon-reload 2>/dev/null || true
                    systemctl enable sing-box >/dev/null 2>&1 || true
                else
                    echo -e "${Y}⚠️  自动补装 sing-box.service 失败，重启可能无法生效，请手动检查 /etc/systemd/system/sing-box.service${R}" >&2
                fi
            fi
            if ! "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
                echo -e "${RED}❌ 新二进制无法解析现有配置（可能版本不兼容），正在回滚旧二进制...${R}" >&2
                _sb_upgrade_rollback
                return 1
            fi
            if ! systemctl restart sing-box >/dev/null 2>&1; then
                echo -e "${Y}⚠️  systemctl restart 返回非 0，继续验证...${R}" >&2
            fi
            if ! _wait_singbox_active 10; then
                echo -e "${RED}❌ 升级后服务未启动，正在回滚旧二进制...${R}" >&2
                journalctl -u sing-box -n 5 --no-pager 2>&1 | sed 's/^/  /' >&2
                if _sb_upgrade_rollback; then
                    systemctl restart sing-box >/dev/null 2>&1
                    if _wait_singbox_active 10; then
                        echo -e "${G}已回滚到旧版本，服务恢复正常${R}"
                    else
                        echo -e "${RED}回滚后服务仍未恢复，请手动检查（systemctl status sing-box）${R}" >&2
                    fi
                fi
                return 1
            fi
        fi
        # 子 shell 内若已完成回滚清理，同步从父 shell 清理队列移除
        [ -n "$old_binary_backup" ] && _yw_cleanup_remove "$old_binary_backup"
        [ "$_upg_rc" -ne 0 ] && return "$_upg_rc"
        [ -n "$old_binary_backup" ] && rm -f "$old_binary_backup" 2>/dev/null
    fi
    echo -e "${G}✅ Sing-Box ${source_label} v${target_ver} 安装成功！${R}"
    _pause_key
    return 0
}

# ================= 版本管理上层封装 =================
# 安装最新版本（GitHub API 拉取）
sb_install_latest() {
    local latest_ver
    local _label="最新版"
    if latest_ver=$(sb_fetch_latest_version); then
        echo -e "${G}已获取最新版本: v${latest_ver}${R}"
    else
        latest_ver="$SB_LATEST_FALLBACK"
        _label="兜底最新版（API 不可达）"
        echo -e "${Y}无法获取最新版本（GitHub API 不可达/限流），将安装兜底版本 v${latest_ver}${R}" >&2
        echo -e "${H}提示：可手动检查 https://github.com/SagerNet/sing-box/releases/latest 确认真实最新版${R}" >&2
    fi
    sb_install_version "$latest_ver" "$_label"
}

# 安装用户手动指定的版本
sb_install_specific() {
    local input ver
    echo -e "${Y}请输入要安装的 Sing-Box 版本号${R}"
    echo -e "${H}格式: x.y.z（如 1.11.4 / 1.10.7），可带或不带 v 前缀${R}"
    echo -e "${H}可用版本列表参考: https://github.com/SagerNet/sing-box/releases${R}"
    if ! read -r -e -p "版本号 (回车取消): " input; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    [ -z "$input" ] && { echo -e "${Y}已取消${R}"; return 0; }
    if ! ver=$(sb_validate_version_input "$input"); then
        echo -e "${RED}❌ 版本号格式不合法：'$input'，应为 x.y.z 三段数字（如 1.11.4）${R}"
        _pause_key
        return 1
    fi
    # 同版本检测由 sb_install_version 内部统一处理（含 override 选项），此处不再重复
    # 删除原冗余检查：原代码直接 return 0 无 override，用户想强制重装当前版本时被堵死
    sb_install_version "$ver" "指定版本"
}

# Sing-Box 版本管理子菜单
sb_version_manage() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║       Sing-Box 版本管理                   ║${R}"
        echo -e "╚═══════════════════════════════════════════╝${R}"

        # 显示当前版本与服务状态
        if command -v "$SB_BIN" >/dev/null 2>&1; then
            local cur_ver
            cur_ver=$("$SB_BIN" version 2>/dev/null | head -1)
            local svc_status
            if ! command -v systemctl >/dev/null 2>&1; then
                svc_status="${H}无 systemd（请手动管理）${R}"
            elif systemctl is-active --quiet sing-box 2>/dev/null; then
                svc_status="${G}运行中${R}"
            else
                svc_status="${Y}已停止${R}"
            fi
            echo -e "  当前版本: ${Y}$cur_ver${R}  服务: $svc_status"
        else
            echo -e "  当前状态: ${H}未安装${R}"
        fi
        echo -e "--------------------"
        echo -e "${Y}[1]${R} 安装最新版本        ${H}(GitHub API 拉取，含最新特性)${R}"
        echo -e "${C}[2]${R} 安装指定版本        ${H}(手动输入版本号)${R}"
        echo -e "${H}[3]${R} 查看当前版本与服务详情"
        echo -e "--------------------"
        echo -e "${H}[0] 返回上一级${R}"
        local c
        if ! read -r -e -p "  请选择: " c; then
            echo "" >&2; echo -e "${RED}错误：输入 EOF${R}" >&2; return 1
        fi
        case "$c" in
            1) clear 2>/dev/null; sb_install_latest || _pause_key ;;
            2) clear 2>/dev/null; sb_install_specific || _pause_key ;;
            3) clear 2>/dev/null; sb_show_current_version ;;
            0|"") break ;;
        esac
    done
}

# 兼容旧调用方：sb_install 仍作为入口保留，等价于 sb_version_manage
sb_install() {
    sb_version_manage
}

save_iptables() {
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1
    elif [ -f /usr/lib/systemd/system/iptables.service ] || [ -x /etc/init.d/iptables ]; then
        # RHEL/CentOS 系：经由 iptables-services 持久化，开机自动加载
        service iptables save >/dev/null 2>&1
        service ip6tables save >/dev/null 2>&1
    elif command -v iptables-save >/dev/null 2>&1; then
        mkdir -p /etc/iptables || return 1
        # 原子写入：> 会先截断目标文件，iptables-save 失败时原规则丢失
        local _ipt_tmp; _ipt_tmp=$(mktemp /etc/iptables/rules.v4.XXXXXX 2>/dev/null) || return 1
        if iptables-save >"$_ipt_tmp" 2>/dev/null; then
            if ! mv -f "$_ipt_tmp" /etc/iptables/rules.v4 2>/dev/null; then
                rm -f "$_ipt_tmp"
                return 1
            fi
        else
            rm -f "$_ipt_tmp"; return 1
        fi
        if command -v ip6tables-save >/dev/null 2>&1; then
            local _ip6_tmp; _ip6_tmp=$(mktemp /etc/iptables/rules.v6.XXXXXX 2>/dev/null) || return 1
            if ip6tables-save >"$_ip6_tmp" 2>/dev/null; then
                if ! mv -f "$_ip6_tmp" /etc/iptables/rules.v6 2>/dev/null; then
                    rm -f "$_ip6_tmp"
                fi
            else
                rm -f "$_ip6_tmp"
            fi
        fi
    fi
}

# 识别当前活跃的防火墙后端：firewalld / ufw / iptables / none
_fw_active_manager() {
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "firewalld"
    elif command -v ufw >/dev/null 2>&1 && LANG=C LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; then
        echo "ufw"
    elif command -v iptables >/dev/null 2>&1; then
        echo "iptables"
    else
        echo "none"
    fi
}

# firewalld / ufw 同步函数（保留接口、校验端口并真实返回退出码）
fw_sync_open() {
    local port=$1 _rc=0
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "${#port}" -gt 5 ]; then return 1; fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then return 1; fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --add-port="${port}"/tcp >/dev/null 2>&1 || _rc=1
        firewall-cmd --add-port="${port}"/udp >/dev/null 2>&1 || _rc=1
        firewall-cmd --permanent --add-port="${port}"/tcp >/dev/null 2>&1 || _rc=1
        firewall-cmd --permanent --add-port="${port}"/udp >/dev/null 2>&1 || _rc=1
    fi
    if command -v ufw >/dev/null 2>&1 && LANG=C LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; then
        ufw allow "${port}"/tcp >/dev/null 2>&1 || _rc=1
        ufw allow "${port}"/udp >/dev/null 2>&1 || _rc=1
    fi
    return $_rc
}
fw_sync_close() {
    local port=$1 _rc=0
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "${#port}" -gt 5 ]; then return 1; fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then return 1; fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --remove-port="${port}"/tcp >/dev/null 2>&1 || _rc=1
        firewall-cmd --remove-port="${port}"/udp >/dev/null 2>&1 || _rc=1
        firewall-cmd --permanent --remove-port="${port}"/tcp >/dev/null 2>&1 || _rc=1
        firewall-cmd --permanent --remove-port="${port}"/udp >/dev/null 2>&1 || _rc=1
    fi
    if command -v ufw >/dev/null 2>&1 && LANG=C LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; then
        ufw delete allow "${port}"/tcp >/dev/null 2>&1 || _rc=1
        ufw delete allow "${port}"/udp >/dev/null 2>&1 || _rc=1
    fi
    return $_rc
}

open_port() {
    local port=$1
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "${#port}" -gt 5 ]; then
        echo -e "${RED}警告：无效端口号 '${port}'，跳过放行${R}" >&2
        return 1
    fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo -e "${RED}警告：端口号 '${port}' 超出范围 (1-65535)，跳过放行${R}" >&2
        return 1
    fi
    local fw_mgr
    fw_mgr=$(_fw_active_manager)
    case "$fw_mgr" in
        firewalld|ufw)
            fw_sync_open "$port"
            return $?
            ;;
        iptables)
            local _ok=0
            iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || _ok=1
            iptables -C INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || _ok=1
            if command -v ip6tables >/dev/null 2>&1; then
                ip6tables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || true
                ip6tables -C INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || true
            fi
            [ "$_ok" -eq 0 ] && save_iptables
            return $_ok
            ;;
        *)
            echo -e "${RED}警告：未检测到 iptables/firewalld/ufw，端口 ${port} 可能未实际放行（nft 等环境请手动放行）${R}" >&2
            return 1
            ;;
    esac
}
close_port() {
    local port=$1
    [ -z "$port" ] && return 0
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "${#port}" -gt 5 ]; then
        echo -e "${Y}警告：无效端口号 '${port}'，跳过关闭${R}" >&2
        return 1
    fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo -e "${Y}警告：端口号 '${port}' 超出范围 (1-65535)，跳过关闭${R}" >&2
        return 1
    fi
    local fw_mgr
    fw_mgr=$(_fw_active_manager)
    case "$fw_mgr" in
        firewalld|ufw)
            fw_sync_close "$port"
            return $?
            ;;
        iptables)
            # 先确认拥有 iptables 操作权限，避免无 CAP_NET_ADMIN 时误报关闭成功
            iptables -L INPUT -n >/dev/null 2>&1 || return 1
            local _n
            for _n in $(seq 1 20); do iptables -D INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || break; done
            for _n in $(seq 1 20); do iptables -D INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || break; done
            if command -v ip6tables >/dev/null 2>&1 && ip6tables -L INPUT -n >/dev/null 2>&1; then
                for _n in $(seq 1 20); do ip6tables -D INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || break; done
                for _n in $(seq 1 20); do ip6tables -D INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || break; done
            fi
            save_iptables
            return 0
            ;;
        *)
            echo -e "${Y}未检测到 iptables/firewalld/ufw，跳过端口 $port 的防火墙关闭${R}"
            return 1
            ;;
    esac
}

_is_port_in_use() {
    local p="$1"
    ss -tuln 2>/dev/null | awk -v p=":$p" 'NR>1 && $5 ~ (p "$") {found=1; exit} END {exit !found}'
}

input_custom_port() {
    local port
    while true; do
        # read 失败（EOF）时退出而非走默认（管道答案耗尽时不应继续随机建节点）
        if ! read -r -e -p "请输入端口 (1-65535，回车随机生成): " port; then
            echo "" >&2
            echo -e "${RED}错误：输入 EOF，已取消${R}" >&2
            return 1
        fi
        if [ -z "$port" ]; then
            # 随机端口同样检测占用，并限制最大尝试次数防止极端情况死循环
            local _rand_tries=0
            while true; do
                _rand_tries=$((_rand_tries + 1))
                if [ "$_rand_tries" -gt 100 ]; then
                    echo -e "${RED}错误：连续 100 次未找到空闲随机端口，请手动指定${R}" >&2
                    return 1
                fi
                port=$(shuf -i 443-65535 -n 1) || { echo -e "${RED}错误：随机端口生成失败${R}" >&2; return 1; }
                [ -n "$port" ] || continue
                _is_port_in_use "$port" || break
            done
            echo -e "${Y}已随机生成端口: $port${R}" >&2
            break
        fi
        if ! [[ "$port" =~ ^[0-9]+$ ]]; then
            echo -e "${RED}端口必须在 1-65535 之间，请重新输入${R}" >&2
            continue
        fi
        # 长度闸门：超长纯数字（如 20+ 位）通过正则但 $(( )) 会溢出报错
        if [ "${#port}" -gt 5 ]; then
            echo -e "${RED}端口必须在 1-65535 之间，请重新输入${R}" >&2
            continue
        fi
        # 先归一化前导零再做范围/占用检查
        port=$((10#$port))
        if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
            echo -e "${RED}端口必须在 1-65535 之间，请重新输入${R}" >&2
        elif _is_port_in_use "$port"; then
            echo -e "${RED}端口 $port 已被占用，请重新输入${R}" >&2
        else
            break
        fi
    done
    echo "$port"
}

input_custom_tag() {
    local default_tag=$1
    local custom_tag
    while true; do
        # read 失败（EOF）时退出而非走默认名
        if ! read -r -e -p "请输入节点名称 (回车使用默认: $default_tag): " custom_tag; then
            echo "" >&2
            echo -e "${RED}错误：输入 EOF，已取消${R}" >&2
            return 1
        fi
        # 去除首尾空白
        custom_tag="${custom_tag#"${custom_tag%%[![:space:]]*}"}"
        custom_tag="${custom_tag%"${custom_tag##*[![:space:]]}"}"
        if [ -z "$custom_tag" ]; then
            custom_tag="$default_tag"
        else
            # 过滤路径分隔符，防止 meta 文件路径穿越
            custom_tag="${custom_tag//\//_}"
            custom_tag="${custom_tag//\\/_}"
        fi
        if ! _sb_is_safe_tag "$custom_tag"; then
            echo -e "${RED}名称不合法（不能以 '.' 开头，不能包含 '..'、斜杠或控制字符），请重新输入${R}" >&2
            continue
        fi
        # 重名校验：inbound/outbound tag 必须唯一，否则 meta 文件互相覆盖、删除时误删同名节点
        if [ -f "$SB_CONF" ] && jq -e --arg t "$custom_tag" \
            '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' \
            "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}名称 \"$custom_tag\" 已存在，请换一个${R}" >&2
            continue
        fi
        echo "$custom_tag"
        return
    done
}

sb_add_reality() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 VLESS-Reality 端口${R}"
    local port
    port=$(input_custom_port) || return 1   # EOF 时 input 返回 1
    # generate 系列退出码 + 非空双检查：
    # `$SB_BIN generate` 失败（二进制损坏/参数错误/源码 panic）时输出可能为空但 bash 不报错，
    # 写入空 uuid/private_key 会让 sing-box 校验失败或上线后节点不可用
    local uuid
    uuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$uuid" ] && { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    local sni="apple.com"
    local keys_output
    keys_output=$("$SB_BIN" generate reality-keypair) || { echo -e "${RED}❌ reality-keypair 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$keys_output" ] && { echo -e "${RED}❌ reality-keypair 生成失败${R}" >&2; _pause_key; return 1; }
    local priv_key pub_key
    priv_key=$(echo "$keys_output" | awk '/PrivateKey/{print $2}') || priv_key=""
    pub_key=$(echo "$keys_output" | awk '/PublicKey/{print $2}') || pub_key=""
    [ -z "$priv_key" ] && { echo -e "${RED}❌ PrivateKey 解析失败${R}" >&2; _pause_key; return 1; }
    [ -z "$pub_key" ] && { echo -e "${RED}❌ PublicKey 解析失败${R}" >&2; _pause_key; return 1; }
    local short_id
    short_id=$("$SB_BIN" generate rand --hex 4) || { echo -e "${RED}❌ short_id 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$short_id" ] && { echo -e "${RED}❌ short_id 生成失败${R}" >&2; _pause_key; return 1; }

    local default_tag="vless-reality-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1   # EOF 时 input 返回 1

    local enable_vision=""
    if ! read -r -e -p "是否开启 xtls-rprx-vision 流控？[Y/n]: " enable_vision; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    local flow=""
    if [[ "$enable_vision" =~ ^[Yy]$|^$ ]]; then
        flow="xtls-rprx-vision"
    fi

    # flock 检测：锁文件无法打开时显式警告，不能静默失效让并发保护名存实亡
    # 用 `exec 200>"$lock"` 先试打开，失败则不进锁块
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，可能权限不足，已取消${R}"
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，并发保护失效，已取消${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi
        # 锁内复查：重名与端口冲突复查（消除并发窗口）
        if jq -e --arg t "$node_tag" '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}节点名 $node_tag 已存在（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if jq -e --argjson p "$port" '(.inbounds // [] | map(select(.listen_port==$p)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}端口 $port 已被其他节点配置占用（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi

        local node_json
        node_json=$(jq -n \
          --arg tag "$node_tag" \
          --argjson port "$port" \
          --arg uuid "$uuid" \
          --arg sni "$sni" \
          --arg priv_key "$priv_key" \
          --arg short_id "$short_id" \
          --arg flow "$flow" \
          --arg listen "$listen_addr" \
          '{
            tag: $tag,
            type: "vless",
            listen: $listen,
            listen_port: $port,
            users: (if $flow == "" then [{uuid: $uuid}] else [{uuid: $uuid, flow: $flow}] end),
            tls: {
              enabled: true,
              server_name: $sni,
              reality: {
                enabled: true,
                handshake: {server: $sni, server_port: 443},
                private_key: $priv_key,
                short_id: [$short_id]
              }
            }
          }') || { echo -e "${RED}❌ jq -n 失败（生成 node_json 失败），已取消${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }
        [ -z "$node_json" ] && { echo -e "${RED}❌ jq -n 失败（node_json 为空），已取消${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }

        if ! (umask 077; jq --argjson node "$node_json" '.inbounds = ((.inbounds // []) + [$node])' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成新配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi

        if "$SB_BIN" check -c "$SB_CONF.tmp" > "$CHECK_LOG" 2>&1; then
            if ! sb_write_conf_atomic "$SB_CONF.tmp" "$SB_CONF"; then
                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                exit 1
            fi
            if ! open_port "$port"; then
                echo -e "${Y}⚠️  端口 ${port} 防火墙放行未确认成功，请手动检查防火墙规则${R}" >&2
            fi

            local meta_json
            meta_json=$(jq -n \
              --arg pub_key "$pub_key" \
              --arg short_id "$short_id" \
              --arg sni "$sni" \
              --arg uuid "$uuid" \
              --argjson port "$port" \
              --arg flow "$flow" \
              '{public_key: $pub_key, short_id: $short_id, sni: $sni, uuid: $uuid, port: $port, flow: $flow}')
            if [ -z "$meta_json" ] || ! _sb_write_meta_atomic "${META_DIR}/${node_tag}.json" "$meta_json"; then
                echo -e "${RED}⚠️  meta 文件写入失败，请手动保存下方节点链接（sb_show_links 将无法重新生成）${R}" >&2
            fi

            local flow_param=""
            [ -n "$flow" ] && flow_param="&flow=${flow}"
            local link="vless://${uuid}@${server_ip}:${port}?encryption=none${flow_param}&security=reality&sni=${sni}&fp=chrome&pbk=${pub_key}&sid=${short_id}&type=tcp&headerType=none#$(urlencode "$node_tag")"

            if ! command -v systemctl >/dev/null 2>&1; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ VLESS-Reality 配置已写入！（当前无 systemd，请手动重启 sing-box 生效）${R}"
                echo -e "${C}节点链接: ${link}${R}"
                exit 0
            fi

            echo -e "${Y}节点配置已写入，正在重启服务...${R}"

            _reality_rollback_on_int() {
                echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                exit 130
            }
            trap '_reality_rollback_on_int' INT TERM HUP
            systemctl restart sing-box >/dev/null 2>&1
            local _active=0
            _wait_singbox_active 10 && _active=1
            trap - INT TERM HUP
            if [ "$_active" -eq 1 ]; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ VLESS-Reality 部署成功！${R}"
                echo -e "${C}节点链接: ${link}${R}"
            else
                echo -e "${RED}❌ Sing-Box 启动失败！可能是端口冲突，正在回滚配置...${R}" >&2
                journalctl -u sing-box -n 10 --no-pager >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                if _wait_singbox_active 5; then
                    echo -e "${RED}❌ 节点已回滚，链接暂不可用${R}" >&2
                else
                    echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
                fi
                exit 1
            fi
        else
            echo -e "${RED}❌ 校验失败，错误详情：${R}"
            cat "$CHECK_LOG"
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
    ) 200>"$SB_CONF_LOCK"
    local _sub_rc=$?
    _pause_key
    return $_sub_rc
}

sb_add_vless_tcp() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 VLESS-TCP 端口${R}"
    local port
    port=$(input_custom_port) || return 1
    # generate 退出码 + 非空双检查（避免空 uuid 写入配置导致节点不可用）
    local uuid
    uuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$uuid" ] && { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }

    local default_tag="vless-tcp-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1

    # flock 检测
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}"
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，并发保护失效，已取消${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi
        # 锁内复查：重名与端口冲突复查（消除并发窗口）
        if jq -e --arg t "$node_tag" '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}节点名 $node_tag 已存在（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if jq -e --argjson p "$port" '(.inbounds // [] | map(select(.listen_port==$p)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}端口 $port 已被其他节点配置占用（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi

        local node_json
        node_json=$(jq -n \
          --arg tag "$node_tag" \
          --argjson port "$port" \
          --arg uuid "$uuid" \
          --arg listen "$listen_addr" \
          '{
            tag: $tag,
            type: "vless",
            listen: $listen,
            listen_port: $port,
            users: [{uuid: $uuid}]
          }') || { echo -e "${RED}❌ jq -n 失败（生成 node_json 失败），已取消${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }
        [ -z "$node_json" ] && { echo -e "${RED}❌ jq -n 失败（node_json 为空），已取消${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }

        if ! (umask 077; jq --argjson node "$node_json" '.inbounds = ((.inbounds // []) + [$node])' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成新配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi

        if "$SB_BIN" check -c "$SB_CONF.tmp" > "$CHECK_LOG" 2>&1; then
            if ! sb_write_conf_atomic "$SB_CONF.tmp" "$SB_CONF"; then
                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                exit 1
            fi
            if ! open_port "$port"; then
                echo -e "${Y}⚠️  端口 ${port} 防火墙放行未确认成功，请手动检查防火墙规则${R}" >&2
            fi

            local meta_json
            meta_json=$(jq -n --arg uuid "$uuid" --argjson port "$port" '{uuid: $uuid, port: $port}')
            if [ -z "$meta_json" ] || ! _sb_write_meta_atomic "${META_DIR}/${node_tag}.json" "$meta_json"; then
                echo -e "${RED}⚠️  meta 文件写入失败，请手动保存下方节点链接${R}" >&2
            fi

            local link="vless://${uuid}@${server_ip}:${port}?encryption=none&security=none&type=tcp&headerType=none#$(urlencode "$node_tag")"

            if ! command -v systemctl >/dev/null 2>&1; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ VLESS-TCP 配置已写入！（当前无 systemd，请手动重启 sing-box 生效）${R}"
                echo -e "${C}节点链接: ${link}${R}"
                exit 0
            fi

            echo -e "${Y}节点配置已写入，正在重启服务...${R}"

            _vless_tcp_rollback_on_int() {
                echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                exit 130
            }
            trap '_vless_tcp_rollback_on_int' INT TERM HUP
            systemctl restart sing-box >/dev/null 2>&1
            local _active=0
            _wait_singbox_active 10 && _active=1
            trap - INT TERM HUP
            if [ "$_active" -eq 1 ]; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ VLESS-TCP 部署成功！${R}"
                echo -e "${C}节点链接: ${link}${R}"
            else
                echo -e "${RED}❌ Sing-Box 启动失败！可能是端口冲突，正在回滚配置...${R}" >&2
                journalctl -u sing-box -n 10 --no-pager >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -f "${META_DIR}/${node_tag}.json"
                systemctl restart sing-box >/dev/null 2>&1
                if _wait_singbox_active 5; then
                    echo -e "${RED}❌ 节点已回滚，链接暂不可用${R}" >&2
                else
                    echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
                fi
                exit 1
            fi
        else
            echo -e "${RED}❌ 校验失败，错误详情：${R}"
            cat "$CHECK_LOG"
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
    ) 200>"$SB_CONF_LOCK"
    local _sub_rc=$?
    _pause_key
    return $_sub_rc
}

sb_add_hysteria2() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 Hysteria2 端口${R}"
    local port
    port=$(input_custom_port) || return 1
    # generate 退出码 + 非空双检查（空 pass 会让 hysteria2 节点变成无密码可任意接入）
    local pass
    pass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ pass 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$pass" ] && { echo -e "${RED}❌ pass 生成失败${R}" >&2; _pause_key; return 1; }
    local sni="www.bing.com"
    local cert_dir="/etc/sing-box/certs/hy2-${port}"
    local default_tag="hysteria2-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1

    # flock 检测
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}"
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，并发保护失效，已取消${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi
        # 锁内复查：重名与端口冲突复查（消除并发窗口）
        if jq -e --arg t "$node_tag" '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}节点名 $node_tag 已存在（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if jq -e --argjson p "$port" '(.inbounds // [] | map(select(.listen_port==$p)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}端口 $port 已被其他节点配置占用（并发冲突），本次添加已取消${R}"
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        # 证书在锁内、重名检查通过后生成，收紧父目录/子目录并清理旧文件（防止旧 0644 私钥绕过 umask 077）
        mkdir -p /etc/sing-box/certs && chmod 700 /etc/sing-box/certs 2>/dev/null || { echo -e "${RED}❌ 创建/收紧 /etc/sing-box/certs 失败${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }
        mkdir -p "$cert_dir" || { echo -e "${RED}❌ mkdir $cert_dir 失败（权限/只读 fs）${R}" >&2; rm -f "${SB_CONF}.bak"; exit 1; }
        chmod 700 "$cert_dir" 2>/dev/null || { echo -e "${RED}❌ 证书目录权限收紧失败，已中止${R}" >&2; rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1; }
        rm -f "${cert_dir}/key.pem" "${cert_dir}/cert.pem" 2>/dev/null
        if ! (umask 077; openssl ecparam -genkey -name prime256v1 -out "${cert_dir}/key.pem" 2>/dev/null); then
            echo -e "${RED}❌ openssl ecparam 失败（/dev/urandom 不可用/磁盘满）${R}" >&2
            rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1
        fi
        if ! openssl req -new -x509 -days 3650 -key "${cert_dir}/key.pem" -out "${cert_dir}/cert.pem" -subj "/CN=${sni}" 2>/dev/null; then
            echo -e "${RED}❌ openssl req 失败（key.pem 异常）${R}" >&2
            rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1
        fi
        [ -s "${cert_dir}/key.pem" ] && [ -s "${cert_dir}/cert.pem" ] || { echo -e "${RED}❌ 证书文件生成不完整${R}" >&2; rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1; }
        if ! chmod 600 "${cert_dir}/key.pem" 2>/dev/null; then
            echo -e "${RED}❌ 私钥权限收紧失败，${cert_dir}/key.pem 可能仍为 0644（其他用户可读），已中止${R}" >&2
            rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1
        fi

        local node_json
        node_json=$(jq -n \
          --arg tag "$node_tag" \
          --argjson port "$port" \
          --arg pass "$pass" \
          --arg cert "${cert_dir}/cert.pem" \
          --arg key "${cert_dir}/key.pem" \
          --arg listen "$listen_addr" \
          --arg sni "$sni" \
          '{
            tag: $tag,
            type: "hysteria2",
            listen: $listen,
            listen_port: $port,
            users: [{password: $pass}],
            tls: {
              enabled: true,
              server_name: $sni,
              alpn: ["h3"],
              certificate_path: $cert,
              key_path: $key
            },
            ignore_client_bandwidth: false
          }') || { echo -e "${RED}❌ jq -n 失败（生成 node_json 失败），已取消${R}" >&2; rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1; }
        [ -z "$node_json" ] && { echo -e "${RED}❌ jq -n 失败（node_json 为空），已取消${R}" >&2; rm -rf "$cert_dir"; rm -f "${SB_CONF}.bak"; exit 1; }

        if ! (umask 077; jq --argjson node "$node_json" '.inbounds = ((.inbounds // []) + [$node])' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成新配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            rm -rf "$cert_dir"
            exit 1
        fi

        if "$SB_BIN" check -c "$SB_CONF.tmp" > "$CHECK_LOG" 2>&1; then
            if ! sb_write_conf_atomic "$SB_CONF.tmp" "$SB_CONF"; then
                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                rm -rf "$cert_dir"
                exit 1
            fi
            if ! open_port "$port"; then
                echo -e "${Y}⚠️  端口 ${port} 防火墙放行未确认成功，请手动检查防火墙规则${R}" >&2
            fi

            local link="hysteria2://${pass}@${server_ip}:${port}?security=tls&sni=${sni}&alpn=h3&insecure=1#$(urlencode "$node_tag")"

            if ! command -v systemctl >/dev/null 2>&1; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ Hysteria2 配置已写入！（当前无 systemd，请手动重启 sing-box 生效）${R}"
                echo -e "${C}节点链接: ${link}${R}"
                exit 0
            fi

            echo -e "${Y}节点配置已写入，正在重启服务...${R}"

            _hysteria2_rollback_on_int() {
                echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -rf "$cert_dir"
                systemctl restart sing-box >/dev/null 2>&1
                exit 130
            }
            trap '_hysteria2_rollback_on_int' INT TERM HUP
            systemctl restart sing-box >/dev/null 2>&1
            local _active=0
            _wait_singbox_active 10 && _active=1
            trap - INT TERM HUP
            if [ "$_active" -eq 1 ]; then
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ Hysteria2 部署成功！${R}"
                echo -e "${C}节点链接: ${link}${R}"
            else
                echo -e "${RED}❌ Sing-Box 启动失败！正在回滚配置...${R}" >&2
                journalctl -u sing-box -n 10 --no-pager >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                close_port "$port"
                rm -rf "$cert_dir"
                systemctl restart sing-box >/dev/null 2>&1
                if _wait_singbox_active 5; then
                    echo -e "${RED}❌ 节点已回滚，链接暂不可用${R}" >&2
                else
                    echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
                fi
                exit 1
            fi
        else
            echo -e "${RED}❌ 校验失败，错误详情：${R}"
            cat "$CHECK_LOG"
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            rm -rf "$cert_dir"
            exit 1
        fi
    ) 200>"$SB_CONF_LOCK"
    local _sub_rc=$?
    _pause_key
    return $_sub_rc
}

sb_add_tuic() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 TUIC v5 端口 (QUIC/UDP，支持 BBR 拥塞控制)${R}"
    local port
    port=$(input_custom_port) || return 1
    local uuid pass
    uuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$uuid" ] && { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    pass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$pass" ] && { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }

    local sni=""
    if ! read -r -e -p "请输入伪装 SNI 域名 (回车默认 www.bing.com): " sni; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    sni=$(_trim_ws "$sni")
    [ -z "$sni" ] && sni="www.bing.com"
    if ! _sb_is_valid_sni "$sni"; then
        echo -e "${RED}❌ SNI 域名格式非法：${sni}${R}" >&2
        _pause_key
        return 1
    fi

    local default_tag="tuic-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1
    local cert_dir="/etc/sing-box/certs/tuic-${port}"

    local node_json
    node_json=$(jq -n \
        --arg tag "$node_tag" \
        --argjson port "$port" \
        --arg uuid "$uuid" \
        --arg pass "$pass" \
        --arg cert "${cert_dir}/cert.pem" \
        --arg key "${cert_dir}/key.pem" \
        --arg listen "$listen_addr" \
        --arg sni "$sni" \
        '{
            tag: $tag,
            type: "tuic",
            listen: $listen,
            listen_port: $port,
            users: [{uuid: $uuid, password: $pass}],
            congestion_control: "bbr",
            zero_rtt_handshake: false,
            tls: {
                enabled: true,
                server_name: $sni,
                alpn: ["h3"],
                certificate_path: $cert,
                key_path: $key
            }
        }') || { echo -e "${RED}❌ jq -n 失败（生成 tuic node_json 失败），已取消${R}" >&2; _pause_key; return 1; }

    local link="tuic://${uuid}:${pass}@${server_ip}:${port}?congestion_control=bbr&alpn=h3&sni=${sni}&udp_relay_mode=native&allow_insecure=1#$(urlencode "$node_tag")"
    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "TUIC v5" "$link" "$cert_dir" "$sni"
}

sb_add_anytls() {
    sb_check || return
    if ! _sb_ver_at_least 1 12; then
        local cur_ver
        cur_ver=$("$SB_BIN" version 2>/dev/null | head -1)
        echo -e "${RED}❌ AnyTLS 协议需要 Sing-Box >= 1.12.0${R}" >&2
        echo -e "${Y}   当前版本: ${cur_ver:-未知}${R}" >&2
        echo -e "${Y}   请先在 Sing-Box 面板选择 [1] 安装/切换 Sing-Box 版本 升级至 1.12.0+ 后再试。${R}" >&2
        _pause_key
        return 1
    fi
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 AnyTLS 端口 (防 TLS-in-TLS 指纹特征，需 Sing-Box >= 1.12.0)${R}"
    local port
    port=$(input_custom_port) || return 1
    local pass
    pass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$pass" ] && { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }

    local sni=""
    if ! read -r -e -p "请输入伪装 SNI 域名 (回车默认 www.bing.com): " sni; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    sni=$(_trim_ws "$sni")
    [ -z "$sni" ] && sni="www.bing.com"
    if ! _sb_is_valid_sni "$sni"; then
        echo -e "${RED}❌ SNI 域名格式非法：${sni}${R}" >&2
        _pause_key
        return 1
    fi

    local default_tag="anytls-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1
    local cert_dir="/etc/sing-box/certs/anytls-${port}"

    local node_json
    node_json=$(jq -n \
        --arg tag "$node_tag" \
        --argjson port "$port" \
        --arg pass "$pass" \
        --arg cert "${cert_dir}/cert.pem" \
        --arg key "${cert_dir}/key.pem" \
        --arg listen "$listen_addr" \
        --arg sni "$sni" \
        '{
            tag: $tag,
            type: "anytls",
            listen: $listen,
            listen_port: $port,
            users: [{name: "default", password: $pass}],
            tls: {
                enabled: true,
                server_name: $sni,
                certificate_path: $cert,
                key_path: $key
            }
        }') || { echo -e "${RED}❌ jq -n 失败（生成 anytls node_json 失败），已取消${R}" >&2; _pause_key; return 1; }

    local link="anytls://${pass}@${server_ip}:${port}?sni=${sni}&insecure=1#$(urlencode "$node_tag")"
    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "AnyTLS" "$link" "$cert_dir" "$sni"
}

sb_add_ss2022() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 Shadowsocks-2022 端口 (轻量高性能，抗重放)${R}"
    local port
    port=$(input_custom_port) || return 1

    echo -e "请选择加密方式："
    echo -e "  ${G}[1]${R} 2022-blake3-aes-128-gcm      ${H}(推荐/默认，16字节密钥)${R}"
    echo -e "  ${Y}[2]${R} 2022-blake3-aes-256-gcm      ${H}(32字节密钥)${R}"
    echo -e "  ${Y}[3]${R} 2022-blake3-chacha20-poly1305 ${H}(32字节密钥，无 AES-NI 机器优选)${R}"
    local cipher_choice=""
    if ! read -r -e -p "选择 [默认 1]: " cipher_choice; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    local method="2022-blake3-aes-128-gcm" key_bytes=16
    case "$cipher_choice" in
        1|"") method="2022-blake3-aes-128-gcm"; key_bytes=16 ;;
        2) method="2022-blake3-aes-256-gcm"; key_bytes=32 ;;
        3) method="2022-blake3-chacha20-poly1305"; key_bytes=32 ;;
        *) echo -e "${RED}无效选项，已取消${R}" >&2; _pause_key; return 1 ;;
    esac

    local pass
    pass=$("$SB_BIN" generate rand --base64 "$key_bytes") || { echo -e "${RED}❌ SS-2022 密钥生成失败${R}" >&2; _pause_key; return 1; }
    pass=$(_trim_ws "$pass")
    [ -z "$pass" ] && { echo -e "${RED}❌ SS-2022 密钥为空${R}" >&2; _pause_key; return 1; }

    local default_tag="ss2022-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1

    local node_json
    node_json=$(jq -n \
        --arg tag "$node_tag" \
        --argjson port "$port" \
        --arg method "$method" \
        --arg pass "$pass" \
        --arg listen "$listen_addr" \
        '{
            tag: $tag,
            type: "shadowsocks",
            listen: $listen,
            listen_port: $port,
            method: $method,
            password: $pass
        }') || { echo -e "${RED}❌ jq -n 失败（生成 ss2022 node_json 失败），已取消${R}" >&2; _pause_key; return 1; }

    local uinfo_b64
    uinfo_b64=$(printf '%s:%s' "$method" "$pass" | base64 | tr -d '\r\n')
    local link="ss://${uinfo_b64}@${server_ip}:${port}#$(urlencode "$node_tag")"
    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "Shadowsocks-2022 (${method})" "$link"
}

sb_add_trojan() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 Trojan 端口 (经典 TLS 协议，客户端兼容性极佳)${R}"
    local port
    port=$(input_custom_port) || return 1
    local pass
    pass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$pass" ] && { echo -e "${RED}❌ password 生成失败${R}" >&2; _pause_key; return 1; }

    local sni=""
    if ! read -r -e -p "请输入伪装 SNI 域名 (回车默认 www.bing.com): " sni; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    sni=$(_trim_ws "$sni")
    [ -z "$sni" ] && sni="www.bing.com"
    if ! _sb_is_valid_sni "$sni"; then
        echo -e "${RED}❌ SNI 域名格式非法：${sni}${R}" >&2
        _pause_key
        return 1
    fi

    local default_tag="trojan-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1
    local cert_dir="/etc/sing-box/certs/trojan-${port}"

    local node_json
    node_json=$(jq -n \
        --arg tag "$node_tag" \
        --argjson port "$port" \
        --arg pass "$pass" \
        --arg cert "${cert_dir}/cert.pem" \
        --arg key "${cert_dir}/key.pem" \
        --arg listen "$listen_addr" \
        --arg sni "$sni" \
        '{
            tag: $tag,
            type: "trojan",
            listen: $listen,
            listen_port: $port,
            users: [{password: $pass}],
            tls: {
                enabled: true,
                server_name: $sni,
                certificate_path: $cert,
                key_path: $key
            }
        }') || { echo -e "${RED}❌ jq -n 失败（生成 trojan node_json 失败），已取消${R}" >&2; _pause_key; return 1; }

    local link="trojan://${pass}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1&type=tcp#$(urlencode "$node_tag")"
    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "Trojan" "$link" "$cert_dir" "$sni"
}

sb_add_vless_ws() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 VLESS-WS / WS-TLS 端口 (适合 Cloudflare CDN 中转或反代)${R}"
    local port
    port=$(input_custom_port) || return 1
    local uuid
    uuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }
    [ -z "$uuid" ] && { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; return 1; }

    local ws_path=""
    if ! read -r -e -p "请输入 WebSocket 路径 (回车默认 /ws): " ws_path; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    ws_path=$(_trim_ws "$ws_path")
    [ -z "$ws_path" ] && ws_path="/ws"
    [[ "$ws_path" != /* ]] && ws_path="/${ws_path}"
    if [[ "$ws_path" =~ [[:space:]\"\'\\] ]]; then
        echo -e "${RED}❌ WebSocket 路径包含非法字符${R}" >&2
        _pause_key
        return 1
    fi

    local use_tls_ans="" use_tls=0
    if ! read -r -e -p "是否启用 TLS (自签证书，适用于 CF HTTPS 回源)? [y/N]: " use_tls_ans; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    [[ "$use_tls_ans" =~ ^[Yy]$ ]] && use_tls=1

    local default_host="$server_ip"
    [ "$use_tls" -eq 1 ] && default_host="www.bing.com"
    local host=""
    if ! read -r -e -p "请输入 Host/SNI 域名 (回车默认 ${default_host}): " host; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    host=$(_trim_ws "$host")
    [ -z "$host" ] && host="$default_host"
    if ! _sb_is_valid_sni "$host"; then
        echo -e "${RED}❌ Host/SNI 格式非法：${host}${R}" >&2
        _pause_key
        return 1
    fi

    local default_tag="vless-ws-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1

    local cert_dir="" cert_sni="" node_json="" link="" proto_label="VLESS-WS"
    if [ "$use_tls" -eq 1 ]; then
        cert_dir="/etc/sing-box/certs/vless-ws-${port}"
        cert_sni="$host"
        proto_label="VLESS-WS-TLS"
        node_json=$(jq -n \
            --arg tag "$node_tag" \
            --argjson port "$port" \
            --arg uuid "$uuid" \
            --arg ws_path "$ws_path" \
            --arg cert "${cert_dir}/cert.pem" \
            --arg key "${cert_dir}/key.pem" \
            --arg listen "$listen_addr" \
            --arg sni "$host" \
            '{
                tag: $tag,
                type: "vless",
                listen: $listen,
                listen_port: $port,
                users: [{uuid: $uuid}],
                transport: {type: "ws", path: $ws_path},
                tls: {
                    enabled: true,
                    server_name: $sni,
                    certificate_path: $cert,
                    key_path: $key
                }
            }') || { echo -e "${RED}❌ jq -n 失败（生成 vless-ws-tls node_json 失败），已取消${R}" >&2; _pause_key; return 1; }
        link="vless://${uuid}@${server_ip}:${port}?encryption=none&security=tls&sni=${host}&fp=chrome&allowInsecure=1&type=ws&path=$(urlencode "$ws_path")&host=$(urlencode "$host")#$(urlencode "$node_tag")"
    else
        node_json=$(jq -n \
            --arg tag "$node_tag" \
            --argjson port "$port" \
            --arg uuid "$uuid" \
            --arg ws_path "$ws_path" \
            --arg listen "$listen_addr" \
            '{
                tag: $tag,
                type: "vless",
                listen: $listen,
                listen_port: $port,
                users: [{uuid: $uuid}],
                transport: {type: "ws", path: $ws_path}
            }') || { echo -e "${RED}❌ jq -n 失败（生成 vless-ws node_json 失败），已取消${R}" >&2; _pause_key; return 1; }
        link="vless://${uuid}@${server_ip}:${port}?encryption=none&security=none&type=ws&path=$(urlencode "$ws_path")&host=$(urlencode "$host")#$(urlencode "$node_tag")"
    fi

    local meta_json
    meta_json=$(jq -n \
        --arg uuid "$uuid" \
        --argjson port "$port" \
        --arg ws_path "$ws_path" \
        --arg host "$host" \
        --argjson tls "$([ "$use_tls" -eq 1 ] && echo true || echo false)" \
        '{uuid: $uuid, port: $port, ws_path: $ws_path, host: $host, tls: $tls}') || meta_json=""

    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "$proto_label" "$link" "$cert_dir" "$cert_sni" "$meta_json"
}

sb_add_socks_mixed() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}❌ 无法获取服务器 IP（网络不可达），请检查网络后重试${R}"
        _pause_key
        return 1
    fi
    local listen_addr
    listen_addr=$(sb_listen_addr)
    echo -e "${Y}设置 SOCKS5 / Mixed 代理端口 (带认证，防开放代理滥用)${R}"
    local port
    port=$(input_custom_port) || return 1

    echo -e "请选择入站类型："
    echo -e "  ${G}[1]${R} Mixed (SOCKS5 + HTTP 双协议，推荐/默认)"
    echo -e "  ${Y}[2]${R} 纯 SOCKS5"
    local t_choice=""
    if ! read -r -e -p "选择 [默认 1]: " t_choice; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    local proto_type="mixed" proto_label="Mixed (SOCKS5+HTTP)"
    case "$t_choice" in
        1|"") proto_type="mixed"; proto_label="Mixed (SOCKS5+HTTP)" ;;
        2) proto_type="socks"; proto_label="SOCKS5" ;;
        *) echo -e "${RED}无效选项，已取消${R}" >&2; _pause_key; return 1 ;;
    esac

    local user="" pass=""
    if ! read -r -e -p "用户名 (回车随机生成): " user; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    user=$(_trim_ws "$user")
    if [ -z "$user" ]; then
        local _urand
        _urand=$("$SB_BIN" generate rand --hex 4) || { echo -e "${RED}❌ 随机用户名生成失败${R}" >&2; _pause_key; return 1; }
        [ -z "$_urand" ] && { echo -e "${RED}❌ 随机用户名生成失败${R}" >&2; _pause_key; return 1; }
        user="u_${_urand}"
    fi
    if ! read -r -e -p "密码 (回车随机生成): " pass; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    pass=$(_trim_ws "$pass")
    if [ -z "$pass" ]; then
        pass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ 随机密码生成失败${R}" >&2; _pause_key; return 1; }
        [ -z "$pass" ] && { echo -e "${RED}❌ 随机密码生成失败${R}" >&2; _pause_key; return 1; }
    fi

    local default_tag="${proto_type}-${port}"
    local node_tag
    node_tag=$(input_custom_tag "$default_tag") || return 1

    local node_json
    node_json=$(jq -n \
        --arg tag "$node_tag" \
        --arg type "$proto_type" \
        --argjson port "$port" \
        --arg user "$user" \
        --arg pass "$pass" \
        --arg listen "$listen_addr" \
        '{
            tag: $tag,
            type: $type,
            listen: $listen,
            listen_port: $port,
            users: [{username: $user, password: $pass}]
        }') || { echo -e "${RED}❌ jq -n 失败（生成 ${proto_type} node_json 失败），已取消${R}" >&2; _pause_key; return 1; }

    local enc_user enc_pass
    enc_user=$(urlencode "$user")
    enc_pass=$(urlencode "$pass")
    local link="socks5://${enc_user}:${enc_pass}@${server_ip}:${port}#$(urlencode "$node_tag")"
    local extra_hint=""
    if [ "$proto_type" = "mixed" ]; then
        extra_hint="HTTP 代理地址: http://${enc_user}:${enc_pass}@${server_ip}:${port}"
    fi
    _sb_commit_new_inbound "$node_tag" "$port" "$node_json" "$proto_label" "$link" "" "" "" "$extra_hint"
}

sb_add_more_protocols_menu() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║          添加更多流行协议节点              ║${R}"
        echo -e "${G}╚═══════════════════════════════════════════╝${R}"
        echo -e "    ${Y}[1] TUIC v5${R}           ${H}(QUIC/UDP + BBR，低延迟高吞吐)${R}"
        echo -e "    ${Y}[2] AnyTLS${R}            ${H}(防 TLS-in-TLS，需 Sing-Box >= 1.12.0)${R}"
        echo -e "    ${Y}[3] Shadowsocks-2022${R}  ${H}(轻量高性能，抗重放)${R}"
        echo -e "    ${Y}[4] Trojan${R}            ${H}(经典 TLS 协议，兼容性极佳)${R}"
        echo -e "    ${Y}[5] VLESS-WS / WS-TLS${R} ${H}(适合 Cloudflare CDN / 反代)${R}"
        echo -e "    ${Y}[6] SOCKS5 / Mixed${R}    ${H}(带认证 SOCKS5+HTTP 代理)${R}"
        echo -e "    ${H}[0] 返回 Sing-Box 面板${R}"
        local pc=""
        if ! read -r -e -p "  选择: " pc; then
            echo "" >&2
            break
        fi
        case "$pc" in
            1) clear 2>/dev/null; sb_add_tuic ;;
            2) clear 2>/dev/null; sb_add_anytls ;;
            3) clear 2>/dev/null; sb_add_ss2022 ;;
            4) clear 2>/dev/null; sb_add_trojan ;;
            5) clear 2>/dev/null; sb_add_vless_ws ;;
            6) clear 2>/dev/null; sb_add_socks_mixed ;;
            0|"") break ;;
        esac
    done
}

sb_del_node() {
    sb_check || return

    local tags=()
    mapfile -t tags < <(jq -r '(.inbounds // [])[] | .tag // empty' "$SB_CONF" 2>/dev/null)
    if [ ${#tags[@]} -eq 0 ]; then
        echo -e "${Y}当前没有任何节点可删除。${R}"
        _pause_key
        return
    fi

    echo -e "${Y}当前已有节点，请选择要删除的节点序号，或直接输入端口号删除：${R}"
    local i=1
    for tag in "${tags[@]}"; do
        echo -e "  ${G}[$i]${R} $tag"
        ((i++))
    done
    echo -e "  ${H}[0] 返回${R}"

    local c=""
    if ! read -r -e -p "请选择: " c; then
        echo "" >&2; echo -e "${RED}错误：输入 EOF，已取消${R}" >&2; return 1
    fi
    if [ "$c" == "0" ] || [ -z "$c" ]; then return; fi

    local tag=""
    if [[ "$c" =~ ^[0-9]+$ ]] && [ "${#c}" -le 9 ] && [ "${c#0}" = "$c" ] && [ "$c" -ge 1 ] && [ "$c" -le ${#tags[@]} ]; then
        tag="${tags[$((c-1))]}"
    elif [[ "$c" =~ ^[0-9]+$ ]] && [ "${#c}" -le 5 ]; then
        local _p_num=$((10#$c))
        if [ "$_p_num" -ge 1 ] && [ "$_p_num" -le 65535 ]; then
            tag=$(jq -r --argjson p "$_p_num" '(.inbounds // [])[] | select(.listen_port==$p) | .tag // empty' "$SB_CONF" 2>/dev/null | head -1)
        fi
    fi

    if [ -z "$tag" ]; then
        echo -e "${RED}未找到对应的节点${R}"
        _pause_key
        return
    fi

    # flock 检测
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}"
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，并发保护失效，已取消${R}" >&2; exit 1; }
        # 在锁内读取节点属性，消除锁外读取导致的竞态窗口
        local port type cert_path
        port=$(jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag==$t) | .listen_port // empty' "$SB_CONF" 2>/dev/null | head -1) \
            || { echo -e "${RED}❌ jq 读取 listen_port 失败${R}" >&2; exit 1; }
        type=$(jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag==$t) | .type // empty' "$SB_CONF" 2>/dev/null | head -1) \
            || { echo -e "${RED}❌ jq 读取 type 失败${R}" >&2; exit 1; }
        cert_path=$(jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag==$t) | ((.tls | if type=="object" then .certificate_path else null end) // empty)' "$SB_CONF" 2>/dev/null | head -1) || cert_path=""
        if [ -z "$type" ]; then
            echo -e "${RED}❌ 节点 $tag 已不存在或 type 为空，已中止${R}" >&2
            exit 1
        fi

        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi

        # 用 jq 生成新配置；同步清理 .route.rules 中引用该入站的链式路由规则（兼容 jq 1.5+）
        if ! (umask 077; jq --arg t "$tag" '
            .inbounds = ((.inbounds // []) | map(select(.tag != $t))) |
            if ((.route // null) | type) == "object" and ((.route.rules // null) | type) == "array" then
                .route.rules = (.route.rules | map(
                    if (.inbound | type) == "string" then
                        select(.inbound != $t)
                    elif (.inbound | type) == "array" then
                        (.inbound = (.inbound | map(select(. != $t)))) | select((.inbound | length) > 0)
                    else
                        .
                    end
                ))
            else
                .
            end
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成删除后的配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi

        if "$SB_BIN" check -c "$SB_CONF.tmp" > "$CHECK_LOG" 2>&1; then
            if ! sb_write_conf_atomic "$SB_CONF.tmp" "$SB_CONF"; then
                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                exit 1
            fi

            _del_cleanup_resources() {
                # 仅当剩余配置中没有其他 inbound 复用该端口时才关闭防火墙端口
                if [[ "$port" =~ ^[0-9]+$ ]] && ! jq -e --argjson p "$port" '(.inbounds // [] | map(select(.listen_port==$p)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
                    close_port "$port"
                fi
                if _sb_is_safe_tag "$tag"; then
                    rm -f "${META_DIR}/${tag}.json"
                fi
                # 严格限定仅删除 /etc/sing-box/certs/ 下的单层独立子目录且未被其他节点引用（兼容所有带 TLS 证书的协议）
                if [ -n "$cert_path" ]; then
                    local _cdir
                    _cdir=$(dirname "$cert_path")
                    if [[ "$_cdir" =~ ^/etc/sing-box/certs/[^/]+$ ]] && [[ "$_cdir" != *..* ]]; then
                        if ! jq -e --arg d "${_cdir}/" '(.inbounds // [] | map(select(((.tls | if type=="object" then .certificate_path else null end) // "") | startswith($d))) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
                            rm -rf "$_cdir"
                        fi
                    fi
                fi
            }

            if ! command -v systemctl >/dev/null 2>&1; then
                _del_cleanup_resources
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ 节点 $tag 已删除并清理（当前无 systemd，请手动重启 sing-box 生效）${R}"
                exit 0
            fi

            echo -e "${G}✅ 节点 $tag 已从配置删除！正在重启服务...${R}"
            _del_rollback_on_int() {
                echo -e "${RED}❌ 收到中断信号，正在回滚配置...${R}" >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                systemctl restart sing-box >/dev/null 2>&1
                exit 130
            }
            trap '_del_rollback_on_int' INT TERM HUP
            systemctl restart sing-box >/dev/null 2>&1
            local _active=0
            _wait_singbox_active 10 && _active=1
            trap - INT TERM HUP
            if [ "$_active" -eq 1 ]; then
                _del_cleanup_resources
                rm -f "${SB_CONF}.bak"
                echo -e "${G}✅ 节点清理完成${R}"
            else
                echo -e "${RED}❌ Sing-Box 启动失败，正在回滚配置...${R}" >&2
                journalctl -u sing-box -n 10 --no-pager >&2
                if sb_restore_conf_atomic "${SB_CONF}.bak" "$SB_CONF"; then
                    rm -f "${SB_CONF}.bak"
                fi
                systemctl restart sing-box >/dev/null 2>&1
                if _wait_singbox_active 5; then
                    echo -e "${RED}❌ 节点已回滚（未删除）${R}" >&2
                else
                    echo -e "${RED}❌ 回滚后服务仍未启动，请手动检查：systemctl status sing-box${R}" >&2
                fi
                exit 1
            fi
        else
            echo -e "${RED}❌ 删除节点失败，错误详情：${R}"
            cat "$CHECK_LOG"
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
    ) 200>"$SB_CONF_LOCK"
    local _sub_rc=$?
    _pause_key
    return $_sub_rc
}

sb_manage_ports() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║          🔥 端口防火墙管理 (TCP+UDP)       ║${R}"
        echo -e "╚═══════════════════════════════════════════╝${R}"
        echo -e "    ${Y}[1] 放行指定端口${R}"
        echo -e "    ${Y}[2] 关闭指定端口${R}"
        echo -e "    ${H}[0] 返回上一级${R}"
        # EOF 处理：管道答案耗尽或 Ctrl+D 时 read 失败，$c 保持上一轮值会导致死循环
        # （如 c="1" 时反复进 case 1 询问端口但端口 read 也 EOF），故 read 失败必须 break
        if ! read -r -e -p "  请选择: " c; then
            echo "" >&2
            break
        fi
        case "$c" in
            1) 
                if ! read -r -e -p "请输入要放行的端口号: " p; then
                    echo "" >&2
                    break
                fi
                if [[ "$p" =~ ^[0-9]+$ ]] && [ "${#p}" -le 5 ] && p=$((10#$p)) && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; then
                    if open_port "$p"; then
                        echo -e "${G}✅ 端口 $p 已放行 (TCP+UDP)${R}"
                    else
                        echo -e "${RED}端口 $p 放行未完成${R}"
                    fi
                else
                    echo -e "${RED}端口号无效${R}"
                fi
                _pause_key
                ;;
            2) 
                if ! read -r -e -p "请输入要关闭的端口号: " p; then
                    echo "" >&2
                    break
                fi
                if [[ "$p" =~ ^[0-9]+$ ]] && [ "${#p}" -le 5 ] && p=$((10#$p)) && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; then
                    if close_port "$p"; then
                        echo -e "${G}✅ 端口 $p 已关闭 (TCP+UDP)${R}"
                    else
                        echo -e "${RED}端口 $p 关闭未完成${R}"
                    fi
                else
                    echo -e "${RED}端口号无效${R}"
                fi
                _pause_key
                ;;
            0|"") break ;;
        esac
    done
}

# 校验多用户用户名是否合法（禁止空白、路径分隔符与 URL/JSON 特殊字符）
_sb_is_valid_username() {
    local u="$1"
    [ -n "$u" ] || return 1
    [ "${#u}" -le 64 ] || return 1
    case "$u" in
        *[[:space:]]*|*$'\t'*|*$'\r'*|*$'\n'*) return 1 ;;
        */*|*\\*|*\"*|*\'*|*@*|*:*|*\#*|*\?*|*\&*) return 1 ;;
    esac
    return 0
}

# 判断入站协议是否支持 Sing-Box 单入站多用户 (auth_user) 分流
_sb_inbound_supports_multiuser() {
    case "$1" in
        vless|hysteria2|tuic|anytls|trojan|socks|mixed) return 0 ;;
        *) return 1 ;;
    esac
}

# 获取入站协议 .users[] 中用于 auth_user 匹配的字段名
_sb_user_key_for_type() {
    case "$1" in
        socks|mixed) printf 'username' ;;
        *) printf 'name' ;;
    esac
}

# 按用户输出指定入站的分享链接（兼容单用户与多用户，jq 1.5+ 安全）
# 用法：_sb_print_inbound_user_links <server_ip> <inbound_tag> [show_route_hint]
_sb_print_inbound_user_links() {
    local server_ip="$1" itag="$2" show_route_hint="${3:-0}"
    if ! _sb_is_safe_tag "$itag"; then
        echo "# 警告：跳过非法节点名 '$itag'" >&2
        return 1
    fi
    local itype iport ucount
    itype=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | .type // empty' "$SB_CONF" 2>/dev/null | head -1) || itype=""
    iport=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | .listen_port // empty' "$SB_CONF" 2>/dev/null | head -1) || iport=""
    ucount=$(jq -r --arg t "$itag" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | length' "$SB_CONF" 2>/dev/null | head -1) || ucount="0"
    if [ -z "$itype" ] || [ -z "$iport" ] || ! [[ "$ucount" =~ ^[0-9]+$ ]] || [ "$ucount" -eq 0 ]; then
        return 0
    fi
    local ukey
    ukey=$(_sb_user_key_for_type "$itype")

    # 预先读取协议公共参数
    local tls_enabled="0" is_reality="0" sni="" ws_flag="0" ws_path="/ws" ws_host=""
    local pub_key="" short_id="" tuic_cc="bbr"
    if [ "$itype" = "vless" ]; then
        tls_enabled=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | (if ((.tls // null) | type=="object" and .enabled==true) then "1" else "0" end)' "$SB_CONF" 2>/dev/null | head -1) || tls_enabled="0"
        is_reality=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | (if ((.tls // null) | type=="object" and ((.reality // null) | type=="object" and .enabled==true)) then "1" else "0" end)' "$SB_CONF" 2>/dev/null | head -1) || is_reality="0"
        sni=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | ((.tls | if type=="object" then .server_name else null end) // empty)' "$SB_CONF" 2>/dev/null | head -1) || sni=""
        ws_flag=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | (if ((.transport // null) | type=="object" and .type=="ws") then "1" else "0" end)' "$SB_CONF" 2>/dev/null | head -1) || ws_flag="0"
        if [ "$ws_flag" = "1" ]; then
            ws_path=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | ((.transport | if type=="object" then .path else null end) // "/ws")' "$SB_CONF" 2>/dev/null | head -1) || ws_path="/ws"
            if [ -f "${META_DIR}/${itag}.json" ]; then
                ws_host=$(jq -r '.host // empty' "${META_DIR}/${itag}.json" 2>/dev/null) || ws_host=""
            fi
            [ -z "$ws_host" ] && ws_host="${sni:-$server_ip}"
            [ -z "$sni" ] && sni="$ws_host"
        fi
        if [ "$is_reality" = "1" ]; then
            if [ ! -f "${META_DIR}/${itag}.json" ]; then
                echo "# 警告：节点 $itag 的 meta 文件缺失，无法生成 Reality 链接" >&2
                return 1
            fi
            local meta="${META_DIR}/${itag}.json"
            pub_key=$(jq -r '.public_key // empty' "$meta" 2>/dev/null) || pub_key=""
            short_id=$(jq -r '.short_id // empty' "$meta" 2>/dev/null) || short_id=""
            [ -z "$sni" ] && sni=$(jq -r '.sni // empty' "$meta" 2>/dev/null)
            if [ -z "$pub_key" ]; then
                echo "# 警告：节点 $itag 的 meta 缺少 public_key，已跳过" >&2
                return 1
            fi
        fi
    elif [ "$itype" = "hysteria2" ] || [ "$itype" = "tuic" ] || [ "$itype" = "anytls" ] || [ "$itype" = "trojan" ]; then
        sni=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | ((.tls | if type=="object" then .server_name else null end) // "www.bing.com")' "$SB_CONF" 2>/dev/null | head -1) || sni="www.bing.com"
        [ -z "$sni" ] && sni="www.bing.com"
        if [ "$itype" = "tuic" ]; then
            tuic_cc=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | .congestion_control // "bbr"' "$SB_CONF" 2>/dev/null | head -1) || tuic_cc="bbr"
        fi
    fi

    local idx=0
    while [ "$idx" -lt "$ucount" ]; do
        local uname uuid pass flow display_tag hint=""
        uname=$(jq -r --arg t "$itag" --argjson i "$idx" --arg k "$ukey" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i][$k] // empty)' "$SB_CONF" 2>/dev/null | head -1) || uname=""
        uuid=$(jq -r --arg t "$itag" --argjson i "$idx" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i].uuid // empty)' "$SB_CONF" 2>/dev/null | head -1) || uuid=""
        pass=$(jq -r --arg t "$itag" --argjson i "$idx" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i].password // empty)' "$SB_CONF" 2>/dev/null | head -1) || pass=""
        flow=$(jq -r --arg t "$itag" --argjson i "$idx" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i].flow // empty)' "$SB_CONF" 2>/dev/null | head -1) || flow=""

        if [ "$ucount" -eq 1 ] && { [ -z "$uname" ] || [ "$uname" = "default" ]; }; then
            display_tag="$itag"
        else
            display_tag="${itag}-${uname:-u$((idx + 1))}"
        fi

        if [ "$show_route_hint" = "1" ]; then
            local u_out=""
            if [ -n "$uname" ]; then
                u_out=$(jq -r --arg t "$itag" --arg u "$uname" '
                    ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                    select(
                        (
                            ((.inbound | type) == "string" and .inbound == $t) or
                            ((.inbound | type) == "array" and (.inbound | index($t) != null))
                        ) and (
                            ((.auth_user | type) == "string" and .auth_user == $u) or
                            ((.auth_user | type) == "array" and (.auth_user | index($u) != null))
                        )
                    ) | (.outbound // empty)
                ' "$SB_CONF" 2>/dev/null | head -1)
            fi
            if [ -n "$u_out" ]; then
                hint="  [用户: ${uname} → 专属出口: ${u_out}]"
            else
                hint="  [用户: ${uname:-未命名} → 跟随入站/全局默认]"
            fi
            echo "$hint"
        fi

        local enc_tag
        enc_tag=$(urlencode "$display_tag")
        case "$itype" in
            vless)
                if [ -z "$uuid" ]; then
                    echo "# 警告：节点 $itag 用户[$idx] 缺少 uuid，已跳过" >&2
                elif [ "$is_reality" = "1" ]; then
                    local flow_param=""
                    [ -n "$flow" ] && flow_param="&flow=${flow}"
                    echo "vless://${uuid}@${server_ip}:${iport}?encryption=none${flow_param}&security=reality&sni=${sni}&fp=chrome&pbk=${pub_key}&sid=${short_id}&type=tcp&headerType=none#${enc_tag}"
                elif [ "$ws_flag" = "1" ]; then
                    if [ "$tls_enabled" = "1" ]; then
                        echo "vless://${uuid}@${server_ip}:${iport}?encryption=none&security=tls&sni=${sni}&fp=chrome&allowInsecure=1&type=ws&path=$(urlencode "$ws_path")&host=$(urlencode "$ws_host")#${enc_tag}"
                    else
                        echo "vless://${uuid}@${server_ip}:${iport}?encryption=none&security=none&type=ws&path=$(urlencode "$ws_path")&host=$(urlencode "$ws_host")#${enc_tag}"
                    fi
                else
                    echo "vless://${uuid}@${server_ip}:${iport}?encryption=none&security=none&type=tcp&headerType=none#${enc_tag}"
                fi
                ;;
            hysteria2)
                echo "hysteria2://$(urlencode "$pass")@${server_ip}:${iport}?security=tls&sni=$(urlencode "$sni")&alpn=h3&insecure=1#${enc_tag}"
                ;;
            tuic)
                echo "tuic://$(urlencode "$uuid"):$(urlencode "$pass")@${server_ip}:${iport}?congestion_control=$(urlencode "$tuic_cc")&alpn=h3&sni=$(urlencode "$sni")&udp_relay_mode=native&allow_insecure=1#${enc_tag}"
                ;;
            anytls)
                echo "anytls://$(urlencode "$pass")@${server_ip}:${iport}?sni=$(urlencode "$sni")&insecure=1#${enc_tag}"
                ;;
            trojan)
                echo "trojan://$(urlencode "$pass")@${server_ip}:${iport}?security=tls&sni=$(urlencode "$sni")&allowInsecure=1&type=tcp#${enc_tag}"
                ;;
            socks|mixed)
                if [ -n "$uname" ] && [ -n "$pass" ]; then
                    local px_eu px_ep
                    px_eu=$(urlencode "$uname")
                    px_ep=$(urlencode "$pass")
                    echo "socks5://${px_eu}:${px_ep}@${server_ip}:${iport}#${enc_tag}"
                    [ "$itype" = "mixed" ] && echo "  (HTTP 代理: http://${px_eu}:${px_ep}@${server_ip}:${iport})"
                else
                    echo "socks5://${server_ip}:${iport}#${enc_tag}"
                    [ "$itype" = "mixed" ] && echo "  (HTTP 代理: http://${server_ip}:${iport})"
                fi
                ;;
        esac
        idx=$((idx + 1))
    done
    return 0
}

sb_show_links() {
    sb_check || return
    local server_ip
    server_ip=$(get_my_ip) || server_ip=""
    if [ -z "$server_ip" ]; then
        echo -e "${RED}警告：无法获取服务器公网 IP，生成的链接中地址为空，请手动替换为你的公网 IP 后再使用${R}"
    fi
    echo -e "\n${Y}===== 节点链接 =====${R}"

    # flock 检测：用共享锁避免读到正在被修改的配置
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}"
        return 1
    fi
    (
        flock -s 200 || { echo -e "${RED}❌ flock 获取共享锁失败，已取消${R}" >&2; exit 1; }

        local _shown=0

        # 支持单/多用户的全部主流协议
        while IFS= read -r tag; do
            [ -z "$tag" ] && continue
            local _ib_out
            _ib_out=$(_sb_print_inbound_user_links "$server_ip" "$tag" 0)
            if [ -n "$_ib_out" ]; then
                printf '%s\n' "$_ib_out"
                _shown=$((_shown + 1))
            fi
        done < <(jq -r '(.inbounds // [])[] | select(.type=="vless" or .type=="hysteria2" or .type=="tuic" or .type=="anytls" or .type=="trojan" or .type=="socks" or .type=="mixed") | .tag // empty' "$SB_CONF" 2>/dev/null)

        # Shadowsocks / SS-2022（单用户协议）
        while IFS= read -r ss_tag; do
            [ -z "$ss_tag" ] && continue
            local ss_method ss_pass ss_port ss_b64
            ss_method=$(jq -r --arg t "$ss_tag" '(.inbounds // [])[] | select(.tag==$t) | .method // empty' "$SB_CONF" 2>/dev/null | head -1) || ss_method=""
            ss_pass=$(jq -r --arg t "$ss_tag" '(.inbounds // [])[] | select(.tag==$t) | .password // empty' "$SB_CONF" 2>/dev/null | head -1) || ss_pass=""
            ss_port=$(jq -r --arg t "$ss_tag" '(.inbounds // [])[] | select(.tag==$t) | .listen_port // empty' "$SB_CONF" 2>/dev/null | head -1) || ss_port=""
            if [ -z "$ss_method" ] || [ -z "$ss_pass" ] || [ -z "$ss_port" ]; then
                echo "# 警告：SS 节点 $ss_tag 配置不完整，已跳过" >&2
                continue
            fi
            ss_b64=$(printf '%s:%s' "$ss_method" "$ss_pass" | base64 | tr -d '\r\n')
            echo "ss://${ss_b64}@${server_ip}:${ss_port}#$(urlencode "$ss_tag")"
            _shown=$((_shown + 1))
        done < <(jq -r '(.inbounds // [])[] | select(.type=="shadowsocks") | .tag // empty' "$SB_CONF" 2>/dev/null)

        if [ "$_shown" -eq 0 ]; then
            echo -e "${Y}当前没有任何已配置节点${R}"
        fi

    ) 200>"$SB_CONF_LOCK"

    _pause_key "按任意键返回..."
}

# ================= Sing-Box 链式代理（s-ui / 3x-ui 风格） =================

# 校验并输入出站节点 tag（禁止保留名、路径穿越及与入站/出站重名）
_sb_input_outbound_tag() {
    local default_tag="$1" custom_tag
    # 清洗默认名
    default_tag=$(_trim_ws "$default_tag")
    default_tag="${default_tag//\//_}"
    default_tag="${default_tag//\\/_}"
    default_tag="${default_tag// /_}"
    while [[ "$default_tag" == .* ]]; do default_tag="${default_tag#.}"; done
    default_tag="${default_tag//../_}"
    if ! _sb_is_safe_tag "$default_tag" || [[ "$default_tag" =~ ^(direct|proxy|block|dns|dns-out)$ ]]; then
        default_tag="chain-out-$(date +%s | tail -c 5)"
    fi
    while true; do
        if ! read -r -e -p "请输入出站节点名称 (回车使用默认: $default_tag): " custom_tag; then
            echo "" >&2
            echo -e "${RED}错误：输入 EOF，已取消${R}" >&2
            return 1
        fi
        custom_tag=$(_trim_ws "$custom_tag")
        if [ -z "$custom_tag" ]; then
            custom_tag="$default_tag"
        else
            custom_tag="${custom_tag//\//_}"
            custom_tag="${custom_tag//\\/_}"
        fi
        if ! _sb_is_safe_tag "$custom_tag"; then
            echo -e "${RED}名称不合法（不能以 '.' 开头，不能包含 '..'、斜杠或控制字符），请重新输入${R}" >&2
            continue
        fi
        case "$custom_tag" in
            direct|proxy|block|dns|dns-out)
                echo -e "${RED}名称 \"$custom_tag\" 为系统保留名称，请换一个${R}" >&2
                continue
                ;;
        esac
        if [ -f "$SB_CONF" ] && jq -e --arg t "$custom_tag" \
            '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' \
            "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}名称 \"$custom_tag\" 已存在，请换一个${R}" >&2
            continue
        fi
        printf '%s' "$custom_tag"
        return 0
    done
}

# 拆分 host:port 或 [IPv6]:port，结果写入全局变量 _PARSED_HOST / _PARSED_PORT
_sb_parse_host_port() {
    local hp="$1" host="" port=""
    _PARSED_HOST=""
    _PARSED_PORT=""
    [ -n "$hp" ] || return 1
    if [[ "$hp" == \[* ]]; then
        # [IPv6]:port
        if [[ "$hp" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        else
            return 1
        fi
    else
        # host:port（取最后一个冒号，避免无括号 IPv6 被误拆）
        if [[ "$hp" == *:*:* ]]; then
            return 1
        fi
        host="${hp%:*}"
        port="${hp##*:}"
        [ "$host" = "$hp" ] && return 1
    fi
    host=$(_trim_ws "$host")
    [ -n "$host" ] || return 1
    if [[ "$host" =~ [[:space:]] ]]; then
        return 1
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "${#port}" -gt 5 ]; then
        return 1
    fi
    port=$((10#$port))
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        return 1
    fi
    _PARSED_HOST="$host"
    _PARSED_PORT="$port"
    return 0
}

# 从 URL query string 提取指定参数值并 URL 解码
_sb_parse_query_param() {
    local query="$1" key="$2" pair k v
    [ -n "$query" ] || return 0
    local IFS='&'
    local -a pairs
    IFS='&' read -ra pairs <<< "$query"
    for pair in "${pairs[@]}"; do
        [ -n "$pair" ] || continue
        k="${pair%%=*}"
        if [ "$k" = "$key" ]; then
            if [[ "$pair" == *=* ]]; then
                v="${pair#*=}"
                urldecode "$v"
            fi
            return 0
        fi
    done
}

# 解析分享链接并输出合法的 Sing-Box outbound JSON（兼容 jq 1.5+）
# 支持：vless://, hysteria2://, hy2://, tuic://, trojan://, anytls://, socks5://, socks://, http://, https://, ss://
# 同时将建议标签写入全局变量 _PARSED_OUT_DEFAULT_TAG
_sb_parse_outbound_uri() {
    local uri
    uri=$(_trim_ws "$1")
    _PARSED_OUT_DEFAULT_TAG=""
    if [ -z "$uri" ] || [[ "$uri" != *"://"* ]]; then
        echo -e "${RED}❌ 链接格式非法（缺少协议头如 vless:// / hy2:// / tuic:// / trojan:// / anytls:// / socks5:// / ss:// / http://）${R}" >&2
        return 1
    fi

    local scheme="${uri%%://*}"
    scheme="${scheme,,}"
    local rest="${uri#*://}"

    # 分离 fragment (#节点名)
    local frag=""
    if [[ "$rest" == *#* ]]; then
        frag=$(urldecode "${rest#*#}")
        rest="${rest%%#*}"
    fi

    # 分离 query (?k=v&...)
    local query=""
    if [[ "$rest" == *\?* ]]; then
        query="${rest#*\?}"
        rest="${rest%%\?*}"
    fi

    # 去除主机后的路径部分（如 socks5://host:port/）
    rest="${rest%%/*}"

    local out_json=""
    case "$scheme" in
        vless)
            if [[ "$rest" != *@* ]]; then
                echo -e "${RED}❌ VLESS 链接缺少 uuid@${R}" >&2
                return 1
            fi
            local uuid="${rest%@*}"
            local hostport="${rest##*@}"
            uuid=$(urldecode "$uuid")
            if [ -z "$uuid" ]; then
                echo -e "${RED}❌ VLESS 链接 UUID 为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ VLESS 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local security sni pbk sid fp flow ttype ws_path ws_host grpc_svc insecure_raw insecure="false"
            security=$(_sb_parse_query_param "$query" "security")
            security="${security,,}"
            [ -z "$security" ] && security="none"
            sni=$(_sb_parse_query_param "$query" "sni")
            [ -z "$sni" ] && sni="$_PARSED_HOST"
            pbk=$(_sb_parse_query_param "$query" "pbk")
            sid=$(_sb_parse_query_param "$query" "sid")
            fp=$(_sb_parse_query_param "$query" "fp")
            [ -z "$fp" ] && fp="chrome"
            flow=$(_sb_parse_query_param "$query" "flow")
            ttype=$(_sb_parse_query_param "$query" "type")
            ttype="${ttype,,}"
            ws_path=$(_sb_parse_query_param "$query" "path")
            ws_host=$(_sb_parse_query_param "$query" "host")
            grpc_svc=$(_sb_parse_query_param "$query" "serviceName")
            insecure_raw=$(_sb_parse_query_param "$query" "insecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allowInsecure")
            if [ "$insecure_raw" = "1" ] || [ "${insecure_raw,,}" = "true" ]; then
                insecure="true"
            fi
            if [ "$security" = "reality" ] && [ -z "$pbk" ]; then
                echo -e "${RED}❌ VLESS-Reality 链接缺少 pbk（公钥）参数${R}" >&2
                return 1
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-vless-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg uuid "$uuid" \
                --arg flow "$flow" \
                --arg security "$security" \
                --arg sni "$sni" \
                --arg fp "$fp" \
                --arg pbk "$pbk" \
                --arg sid "$sid" \
                --argjson insecure "$insecure" \
                --arg ttype "$ttype" \
                --arg ws_path "$ws_path" \
                --arg ws_host "$ws_host" \
                --arg grpc_svc "$grpc_svc" \
                '{
                    tag: $tag,
                    type: "vless",
                    server: $server,
                    server_port: $port,
                    uuid: $uuid
                }
                + (if $flow != "" then {flow: $flow} else {} end)
                + (if $security == "reality" then {
                    tls: {
                        enabled: true,
                        server_name: $sni,
                        utls: {enabled: true, fingerprint: $fp},
                        reality: ({enabled: true, public_key: $pbk} + (if $sid != "" then {short_id: $sid} else {} end))
                    }
                  } elif $security == "tls" then {
                    tls: ({
                        enabled: true,
                        server_name: $sni,
                        utls: {enabled: true, fingerprint: $fp}
                    } + (if $insecure then {insecure: true} else {} end))
                  } else {} end)
                + (if $ttype == "ws" then {
                    transport: ({type: "ws"}
                        + (if $ws_path != "" then {path: $ws_path} else {} end)
                        + (if $ws_host != "" then {headers: {Host: $ws_host}} else {} end))
                  } elif $ttype == "grpc" and $grpc_svc != "" then {
                    transport: {type: "grpc", service_name: $grpc_svc}
                  } else {} end)') || return 1
            ;;

        hysteria2|hy2)
            if [[ "$rest" != *@* ]]; then
                echo -e "${RED}❌ Hysteria2 链接缺少 password@${R}" >&2
                return 1
            fi
            local pass="${rest%@*}"
            local hostport="${rest##*@}"
            pass=$(urldecode "$pass")
            if [ -z "$pass" ]; then
                echo -e "${RED}❌ Hysteria2 链接密码为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ Hysteria2 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local sni insecure_raw insecure="false" alpn_raw alpn_json='["h3"]'
            sni=$(_sb_parse_query_param "$query" "sni")
            [ -z "$sni" ] && sni="$_PARSED_HOST"
            insecure_raw=$(_sb_parse_query_param "$query" "insecure")
            if [ "$insecure_raw" = "1" ] || [ "${insecure_raw,,}" = "true" ]; then
                insecure="true"
            fi
            alpn_raw=$(_sb_parse_query_param "$query" "alpn")
            if [ -n "$alpn_raw" ]; then
                alpn_json=$(printf '%s' "$alpn_raw" | jq -R 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))' 2>/dev/null) || alpn_json='["h3"]'
                [ -z "$alpn_json" ] || [ "$alpn_json" = "[]" ] && alpn_json='["h3"]'
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-hy2-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg pass "$pass" \
                --arg sni "$sni" \
                --argjson insecure "$insecure" \
                --argjson alpn "$alpn_json" \
                '{
                    tag: $tag,
                    type: "hysteria2",
                    server: $server,
                    server_port: $port,
                    password: $pass,
                    tls: ({
                        enabled: true,
                        server_name: $sni,
                        alpn: $alpn
                    } + (if $insecure then {insecure: true} else {} end))
                }') || return 1
            ;;

        socks5|socks)
            local user="" pass="" hostport="$rest"
            if [[ "$rest" == *@* ]]; then
                local uinfo="${rest%@*}"
                hostport="${rest##*@}"
                if [[ "$uinfo" == *:* ]]; then
                    user=$(urldecode "${uinfo%%:*}")
                    pass=$(urldecode "${uinfo#*:}")
                else
                    local dec
                    if dec=$(_b64_decode "$uinfo") && [[ "$dec" == *:* ]]; then
                        user="${dec%%:*}"
                        pass="${dec#*:}"
                    else
                        user=$(urldecode "$uinfo")
                    fi
                fi
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ SOCKS5 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-socks5-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg user "$user" \
                --arg pass "$pass" \
                '{
                    tag: $tag,
                    type: "socks",
                    version: "5",
                    server: $server,
                    server_port: $port
                }
                + (if $user != "" then {username: $user} else {} end)
                + (if $pass != "" then {password: $pass} else {} end)') || return 1
            ;;

        http|https)
            local user="" pass="" hostport="$rest"
            if [[ "$rest" == *@* ]]; then
                local uinfo="${rest%@*}"
                hostport="${rest##*@}"
                if [[ "$uinfo" == *:* ]]; then
                    user=$(urldecode "${uinfo%%:*}")
                    pass=$(urldecode "${uinfo#*:}")
                else
                    user=$(urldecode "$uinfo")
                fi
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ HTTP(S) 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local use_tls="false"
            [ "$scheme" = "https" ] && use_tls="true"
            _PARSED_OUT_DEFAULT_TAG="${frag:-${scheme}-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg user "$user" \
                --arg pass "$pass" \
                --argjson use_tls "$use_tls" \
                '{
                    tag: $tag,
                    type: "http",
                    server: $server,
                    server_port: $port
                }
                + (if $user != "" then {username: $user} else {} end)
                + (if $pass != "" then {password: $pass} else {} end)
                + (if $use_tls then {tls: {enabled: true, server_name: $server}} else {} end)') || return 1
            ;;

        ss)
            local method="" pass="" hostport=""
            if [[ "$rest" == *@* ]]; then
                # SIP002: ss://base64(method:pass)@host:port 或明文 method:pass@host:port
                local uinfo="${rest%@*}"
                hostport="${rest##*@}"
                local creds=""
                if [[ "$uinfo" == *:* ]]; then
                    creds=$(urldecode "$uinfo")
                else
                    creds=$(_b64_decode "$uinfo") || { echo -e "${RED}❌ SS 链接 userinfo Base64 解码失败${R}" >&2; return 1; }
                fi
                if [[ "$creds" != *:* ]]; then
                    echo -e "${RED}❌ SS 链接缺少 method:password${R}" >&2
                    return 1
                fi
                method="${creds%%:*}"
                pass="${creds#*:}"
            else
                # Legacy: ss://base64(method:pass@host:port)
                local decoded
                decoded=$(_b64_decode "$rest") || { echo -e "${RED}❌ SS 链接 Base64 解码失败${R}" >&2; return 1; }
                if [[ "$decoded" != *@* ]]; then
                    echo -e "${RED}❌ SS 链接解码后格式非法（缺少 @）${R}" >&2
                    return 1
                fi
                local creds="${decoded%@*}"
                hostport="${decoded##*@}"
                if [[ "$creds" != *:* ]]; then
                    echo -e "${RED}❌ SS 链接解码后缺少 method:password${R}" >&2
                    return 1
                fi
                method="${creds%%:*}"
                pass="${creds#*:}"
            fi
            if [ -z "$method" ] || [ -z "$pass" ]; then
                echo -e "${RED}❌ SS 链接加密方式或密码为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ SS 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-ss-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg method "$method" \
                --arg pass "$pass" \
                '{
                    tag: $tag,
                    type: "shadowsocks",
                    server: $server,
                    server_port: $port,
                    method: $method,
                    password: $pass
                }') || return 1
            ;;

        tuic)
            if [[ "$rest" != *@* ]]; then
                echo -e "${RED}❌ TUIC 链接缺少 uuid:password@${R}" >&2
                return 1
            fi
            local uinfo="${rest%@*}"
            local hostport="${rest##*@}"
            if [[ "$uinfo" != *:* ]]; then
                echo -e "${RED}❌ TUIC 链接缺少 password（格式：tuic://uuid:password@host:port）${R}" >&2
                return 1
            fi
            local uuid pass
            uuid=$(urldecode "${uinfo%%:*}")
            pass=$(urldecode "${uinfo#*:}")
            if [ -z "$uuid" ] || [ -z "$pass" ]; then
                echo -e "${RED}❌ TUIC 链接 UUID 或密码为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ TUIC 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local sni cc udp_mode alpn_raw alpn_json='["h3"]' insecure_raw insecure="false"
            sni=$(_sb_parse_query_param "$query" "sni")
            [ -z "$sni" ] && sni="$_PARSED_HOST"
            cc=$(_sb_parse_query_param "$query" "congestion_control")
            [ -z "$cc" ] && cc="bbr"
            udp_mode=$(_sb_parse_query_param "$query" "udp_relay_mode")
            [ -z "$udp_mode" ] && udp_mode="native"
            insecure_raw=$(_sb_parse_query_param "$query" "allow_insecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "insecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allowInsecure")
            if [ "$insecure_raw" = "1" ] || [ "${insecure_raw,,}" = "true" ]; then
                insecure="true"
            fi
            alpn_raw=$(_sb_parse_query_param "$query" "alpn")
            if [ -n "$alpn_raw" ]; then
                alpn_json=$(printf '%s' "$alpn_raw" | jq -R 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))' 2>/dev/null) || alpn_json='["h3"]'
                [ -z "$alpn_json" ] || [ "$alpn_json" = "[]" ] && alpn_json='["h3"]'
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-tuic-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg uuid "$uuid" \
                --arg pass "$pass" \
                --arg cc "$cc" \
                --arg udp_mode "$udp_mode" \
                --arg sni "$sni" \
                --argjson insecure "$insecure" \
                --argjson alpn "$alpn_json" \
                '{
                    tag: $tag,
                    type: "tuic",
                    server: $server,
                    server_port: $port,
                    uuid: $uuid,
                    password: $pass,
                    congestion_control: $cc,
                    udp_relay_mode: $udp_mode,
                    tls: ({
                        enabled: true,
                        server_name: $sni,
                        alpn: $alpn
                    } + (if $insecure then {insecure: true} else {} end))
                }') || return 1
            ;;

        trojan)
            if [[ "$rest" != *@* ]]; then
                echo -e "${RED}❌ Trojan 链接缺少 password@${R}" >&2
                return 1
            fi
            local pass="${rest%@*}"
            local hostport="${rest##*@}"
            pass=$(urldecode "$pass")
            if [ -z "$pass" ]; then
                echo -e "${RED}❌ Trojan 链接密码为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ Trojan 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local sni fp ttype ws_path ws_host grpc_svc insecure_raw insecure="false"
            sni=$(_sb_parse_query_param "$query" "sni")
            [ -z "$sni" ] && sni="$_PARSED_HOST"
            fp=$(_sb_parse_query_param "$query" "fp")
            [ -z "$fp" ] && fp="chrome"
            ttype=$(_sb_parse_query_param "$query" "type")
            ttype="${ttype,,}"
            ws_path=$(_sb_parse_query_param "$query" "path")
            ws_host=$(_sb_parse_query_param "$query" "host")
            grpc_svc=$(_sb_parse_query_param "$query" "serviceName")
            insecure_raw=$(_sb_parse_query_param "$query" "insecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allowInsecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allow_insecure")
            if [ "$insecure_raw" = "1" ] || [ "${insecure_raw,,}" = "true" ]; then
                insecure="true"
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-trojan-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg pass "$pass" \
                --arg sni "$sni" \
                --arg fp "$fp" \
                --argjson insecure "$insecure" \
                --arg ttype "$ttype" \
                --arg ws_path "$ws_path" \
                --arg ws_host "$ws_host" \
                --arg grpc_svc "$grpc_svc" \
                '{
                    tag: $tag,
                    type: "trojan",
                    server: $server,
                    server_port: $port,
                    password: $pass,
                    tls: ({
                        enabled: true,
                        server_name: $sni,
                        utls: {enabled: true, fingerprint: $fp}
                    } + (if $insecure then {insecure: true} else {} end))
                }
                + (if $ttype == "ws" then {
                    transport: ({type: "ws"}
                        + (if $ws_path != "" then {path: $ws_path} else {} end)
                        + (if $ws_host != "" then {headers: {Host: $ws_host}} else {} end))
                  } elif $ttype == "grpc" and $grpc_svc != "" then {
                    transport: {type: "grpc", service_name: $grpc_svc}
                  } else {} end)') || return 1
            ;;

        anytls)
            if [[ "$rest" != *@* ]]; then
                echo -e "${RED}❌ AnyTLS 链接缺少 password@${R}" >&2
                return 1
            fi
            local pass="${rest%@*}"
            local hostport="${rest##*@}"
            pass=$(urldecode "$pass")
            if [ -z "$pass" ]; then
                echo -e "${RED}❌ AnyTLS 链接密码为空${R}" >&2
                return 1
            fi
            if ! _sb_parse_host_port "$hostport"; then
                echo -e "${RED}❌ AnyTLS 链接服务器地址或端口非法：$hostport${R}" >&2
                return 1
            fi
            local sni insecure_raw insecure="false"
            sni=$(_sb_parse_query_param "$query" "sni")
            [ -z "$sni" ] && sni="$_PARSED_HOST"
            insecure_raw=$(_sb_parse_query_param "$query" "insecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allowInsecure")
            [ -z "$insecure_raw" ] && insecure_raw=$(_sb_parse_query_param "$query" "allow_insecure")
            if [ "$insecure_raw" = "1" ] || [ "${insecure_raw,,}" = "true" ]; then
                insecure="true"
            fi
            _PARSED_OUT_DEFAULT_TAG="${frag:-anytls-${_PARSED_HOST}-${_PARSED_PORT}}"
            out_json=$(jq -n \
                --arg tag "$_PARSED_OUT_DEFAULT_TAG" \
                --arg server "$_PARSED_HOST" \
                --argjson port "$_PARSED_PORT" \
                --arg pass "$pass" \
                --arg sni "$sni" \
                --argjson insecure "$insecure" \
                '{
                    tag: $tag,
                    type: "anytls",
                    server: $server,
                    server_port: $port,
                    password: $pass,
                    tls: ({
                        enabled: true,
                        server_name: $sni
                    } + (if $insecure then {insecure: true} else {} end))
                }') || return 1
            ;;

        *)
            echo -e "${RED}❌ 不支持的协议：${scheme}://（支持：vless / hysteria2 / hy2 / tuic / trojan / anytls / socks5 / socks / http / https / ss）${R}" >&2
            return 1
            ;;
    esac

    if [ -z "$out_json" ]; then
        echo -e "${RED}❌ 生成出站 JSON 失败${R}" >&2
        return 1
    fi
    printf '%s\n' "$out_json"
    return 0
}

# 检测将 child_tag 的 detour 设为 parent_tag 是否形成环路（返回 0=会成环，1=安全）
_sb_chain_would_cycle() {
    local child="$1" parent="$2" cur="$2" steps=0 next
    [ "$child" = "$parent" ] && return 0
    while [ -n "$cur" ] && [ "$steps" -lt 32 ]; do
        [ "$cur" = "$child" ] && return 0
        next=$(jq -r --arg t "$cur" '(.outbounds // [])[] | select(.tag==$t) | (.detour // empty)' "$SB_CONF" 2>/dev/null | head -1)
        [ -z "$next" ] && return 1
        cur="$next"
        steps=$((steps + 1))
    done
    [ "$steps" -ge 32 ] && return 0
    return 1
}

# 在独占锁内新增落地出站并加入 proxy selector（如存在），校验原子提交并重启
_sb_add_outbound_commit() {
    local out_json="$1" out_tag="$2"
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}" >&2
        return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败，已取消${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败（磁盘满/权限），未改动配置${R}" >&2
            exit 1
        fi
        if jq -e --arg t "$out_tag" '((.inbounds // []) + (.outbounds // []) | map(select(.tag==$t)) | length) > 0' "$SB_CONF" >/dev/null 2>&1; then
            echo -e "${RED}名称 $out_tag 已存在（并发冲突），已取消${R}" >&2
            rm -f "${SB_CONF}.bak"
            exit 1
        fi
        if ! (umask 077; jq --argjson out "$out_json" --arg t "$out_tag" '
            .outbounds = ((.outbounds // []) + [$out]) |
            .outbounds = (.outbounds | map(
                if .type == "selector" and .tag == "proxy" then
                    .outbounds = (((.outbounds // []) | map(select(. != $t))) + [$t])
                else
                    .
                end
            ))
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 生成新配置失败，原配置未改动${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        _sb_commit_conf_tmp "$SB_CONF.tmp" "落地出站 ${out_tag} 添加成功！"
    ) 200>"$SB_CONF_LOCK"
}

# 交互式选择可选的前置代理（detour）；成功时向 stdout 输出前置 tag（为空表示直连该落地）
_sb_select_optional_detour() {
    local exclude_tag="$1"
    local -a ext_tags=()
    mapfile -t ext_tags < <(jq -r --arg ex "$exclude_tag" '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns" and .tag != $ex) | .tag // empty' "$SB_CONF" 2>/dev/null)
    if [ ${#ext_tags[@]} -eq 0 ]; then
        return 0
    fi
    echo -e "${Y}是否为此落地配置前置代理（多跳串联 / detour）？${R}" >&2
    echo -e "  ${H}[0] 不设置（由本机直连该落地，回车默认）${R}" >&2
    local i=1 t
    for t in "${ext_tags[@]}"; do
        echo -e "  ${G}[$i]${R} 经由: $t" >&2
        ((i++))
    done
    local sel=""
    if ! read -r -e -p "请选择前置代理: " sel; then
        echo "" >&2
        return 1
    fi
    if [ -z "$sel" ] || [ "$sel" = "0" ]; then
        return 0
    fi
    if [[ "$sel" =~ ^[0-9]+$ ]] && [ "${#sel}" -le 9 ] && [ "${sel#0}" = "$sel" ] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#ext_tags[@]} ]; then
        printf '%s' "${ext_tags[$((sel-1))]}"
        return 0
    fi
    echo -e "${RED}序号无效，默认不设置前置代理${R}" >&2
    return 0
}

# 展开某个出站 tag 的多跳 detour 链路（用于拓扑展示）
_sb_format_detour_chain() {
    local start="$1" chain="" cur="$1" steps=0 next
    while [ -n "$cur" ] && [ "$steps" -lt 16 ]; do
        if [ -z "$chain" ]; then
            chain="$cur"
        else
            chain="${chain} ──(经由)──▶ ${cur}"
        fi
        [ "$cur" = "direct" ] && break
        next=$(jq -r --arg t "$cur" '(.outbounds // [])[] | select(.tag==$t) | (.detour // empty)' "$SB_CONF" 2>/dev/null | head -1)
        if [ -z "$next" ]; then
            chain="${chain} ──▶ direct"
            break
        fi
        cur="$next"
        steps=$((steps + 1))
    done
    printf '%s' "$chain"
}

# 1. 查看链式代理拓扑与所有落地出站
sb_chain_show_status() {
    sb_check || return
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK，已取消${R}" >&2
        _pause_key
        return 1
    fi
    (
        flock -s 200 || { echo -e "${RED}❌ flock 获取共享锁失败${R}" >&2; exit 1; }
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║         链式代理拓扑与落地出站一览         ║${R}"
        echo -e "${G}╚═══════════════════════════════════════════╝${R}"

        local global_def
        global_def=$(jq -r '(((.outbounds // [])[] | select(.type=="selector" and .tag=="proxy") | .default) // .route.final // "direct")' "$SB_CONF" 2>/dev/null | head -1)
        [ -z "$global_def" ] && global_def="direct"
        echo -e "\n${Y}▶ 全局默认出口:${R} ${C}${global_def}${R}"

        echo -e "\n${Y}▶ 落地出站列表:${R}"
        local ext_cnt=0
        while IFS=$'\t' read -r otag otype osrv oport odetour; do
            [ -z "$otag" ] && continue
            ext_cnt=$((ext_cnt + 1))
            local info="${otag} (${otype} ${osrv}:${oport})"
            if [ -n "$odetour" ]; then
                echo -e "  ${G}[$ext_cnt]${R} ${info} ${C}──▶ 前置: ${odetour}${R}"
            else
                echo -e "  ${G}[$ext_cnt]${R} ${info}"
            fi
        done < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | [(.tag // ""), (.type // ""), (.server // ""), ((.server_port // "") | tostring), (.detour // "")] | @tsv' "$SB_CONF" 2>/dev/null)
        [ "$ext_cnt" -eq 0 ] && echo -e "  ${H}（暂无外部落地出站，可通过 [2] 或 [3] 添加）${R}"

        echo -e "\n${Y}▶ 本机入站转发链路:${R}"
        local in_cnt=0
        while IFS=$'\t' read -r itag itype iport; do
            [ -z "$itag" ] && continue
            in_cnt=$((in_cnt + 1))
            local bound_out
            bound_out=$(jq -r --arg t "$itag" '
                ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                select(
                    (.auth_user == null) and (
                        ((.inbound | type) == "string" and .inbound == $t) or
                        ((.inbound | type) == "array" and (.inbound | index($t) != null))
                    )
                ) | (.outbound // empty)
            ' "$SB_CONF" 2>/dev/null | head -1)
            local target_out label
            if [ -n "$bound_out" ]; then
                target_out="$bound_out"
                label="[专属]"
            else
                target_out="$global_def"
                label="[默认]"
            fi
            local chain_str
            chain_str=$(_sb_format_detour_chain "$target_out")
            echo -e "  ${G}[入站]${R} ${itag} (${itype} :${iport}) ${H}${label}${R} ──▶ ${C}${chain_str}${R}"
            # 展示该入站下的用户级专属分流 (auth_user)
            while IFS=$'\t' read -r uname uout; do
                [ -z "$uname" ] || [ -z "$uout" ] && continue
                local uchain
                uchain=$(_sb_format_detour_chain "$uout")
                echo -e "      ${H}└─${R} ${Y}[用户]${R} ${uname} ${H}[用户专属]${R} ──▶ ${C}${uchain}${R}"
            done < <(jq -r --arg t "$itag" '
                ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                select(
                    (.auth_user != null) and (
                        ((.inbound | type) == "string" and .inbound == $t) or
                        ((.inbound | type) == "array" and (.inbound | index($t) != null))
                    )
                ) |
                (.outbound // "") as $o |
                (if (.auth_user | type) == "array" then .auth_user[] else .auth_user end) |
                [., $o] | @tsv
            ' "$SB_CONF" 2>/dev/null)
        done < <(jq -r '(.inbounds // [])[] | [(.tag // ""), (.type // ""), ((.listen_port // "") | tostring)] | @tsv' "$SB_CONF" 2>/dev/null)
        [ "$in_cnt" -eq 0 ] && echo -e "  ${H}（本机暂无入站节点）${R}"
        echo ""
    ) 200>"$SB_CONF_LOCK"
    _pause_key "按任意键返回..."
}

# 内部：新增落地出站后引导选择要绑定的现有入站（或全局默认/跳过）
_sb_chain_post_add_bind() {
    local out_tag="$1"
    local -a in_tags=()
    mapfile -t in_tags < <(jq -r '(.inbounds // [])[] | .tag // empty' "$SB_CONF" 2>/dev/null)
    echo -e "\n${Y}是否立即为新落地 ${C}${out_tag}${Y} 绑定到现有入站节点？${R}"
    local i=1 t itype iport cur_bound
    for t in "${in_tags[@]}"; do
        itype=$(jq -r --arg t "$t" '(.inbounds // [])[] | select(.tag==$t) | .type // empty' "$SB_CONF" 2>/dev/null | head -1)
        iport=$(jq -r --arg t "$t" '(.inbounds // [])[] | select(.tag==$t) | .listen_port // empty' "$SB_CONF" 2>/dev/null | head -1)
        cur_bound=$(jq -r --arg t "$t" '
            ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
            select(
                (.auth_user == null) and (
                    ((.inbound | type) == "string" and .inbound == $t) or
                    ((.inbound | type) == "array" and (.inbound | index($t) != null))
                )
            ) | (.outbound // empty)
        ' "$SB_CONF" 2>/dev/null | head -1)
        if [ -n "$cur_bound" ]; then
            echo -e "  ${G}[$i]${R} ${t} ${H}(${itype} :${iport})${R}  ${C}(当前: ${cur_bound})${R}"
        else
            echo -e "  ${G}[$i]${R} ${t} ${H}(${itype} :${iport})${R}  ${H}(当前: 跟随全局默认)${R}"
        fi
        ((i++))
    done
    [ "${#in_tags[@]}" -ge 2 ] && echo -e "  ${Y}[A]${R} 全部现有入站统一绑定到 ${out_tag}"
    echo -e "  ${C}[G]${R} 设为全局默认出口"
    echo -e "  ${H}[0] 暂不绑定（直接回车跳过）${R}"
    local sel=""
    if ! read -r -e -p "请选择 [默认 0]: " sel; then
        echo "" >&2
        return 0
    fi
    [ -z "$sel" ] || [ "$sel" = "0" ] && return 0
    if [[ "$sel" =~ ^[Gg]$ ]]; then
        _sb_apply_global_default "$out_tag"
    elif [[ "$sel" =~ ^[Aa]$ ]] && [ "${#in_tags[@]}" -ge 1 ]; then
        local inbounds_json
        inbounds_json=$(printf '%s\n' "${in_tags[@]}" | jq -R . | jq -s .)
        _sb_chain_apply_inbound_route "$inbounds_json" "$out_tag"
    elif [[ "$sel" =~ ^[0-9]+$ ]] && [ "${#sel}" -le 9 ] && [ "${sel#0}" = "$sel" ] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#in_tags[@]} ]; then
        local picked_tag="${in_tags[$((sel-1))]}"
        local one_json
        one_json=$(jq -n --arg t "$picked_tag" '[$t]')
        _sb_chain_apply_inbound_route "$one_json" "$out_tag"
    else
        echo -e "${RED}序号无效，已跳过绑定${R}" >&2
        return 1
    fi
    return 0
}

# 2. 从分享链接一键导入落地出站
sb_chain_import_uri() {
    sb_check || return
    echo -e "${G}╔═══════════════════════════════════════════╗${R}"
    echo -e "║          从分享链接导入落地出站            ║${R}"
    echo -e "${G}╚═══════════════════════════════════════════╝${R}"
    echo -e "${H}支持协议: vless://、hy2://、hysteria2://、tuic://、trojan://、anytls://、socks5://、http(s)://、ss://${R}\n"
    local uri
    if ! read -r -e -p "请粘贴分享链接 (回车取消): " uri; then
        echo "" >&2; return 1
    fi
    uri=$(_trim_ws "$uri")
    [ -z "$uri" ] && { echo -e "${Y}已取消${R}"; return 0; }

    local out_json
    if ! out_json=$(_sb_parse_outbound_uri "$uri"); then
        _pause_key
        return 1
    fi
    local ptype psrv pport ptag
    ptype=$(printf '%s' "$out_json" | jq -r '.type // empty' 2>/dev/null)
    psrv=$(printf '%s' "$out_json" | jq -r '.server // empty' 2>/dev/null)
    pport=$(printf '%s' "$out_json" | jq -r '.server_port // empty' 2>/dev/null)
    ptag=$(printf '%s' "$out_json" | jq -r '.tag // empty' 2>/dev/null)
    echo -e "${G}解析成功:${R} 类型=${C}${ptype}${R} | 服务器=${C}${psrv}:${pport}${R}"
    if [ "$ptype" = "anytls" ] && ! _sb_ver_at_least 1 12; then
        echo -e "${Y}⚠️  提示：AnyTLS 需要 Sing-Box >= 1.12.0，当前版本可能校验失败，建议先升级内核。${R}" >&2
    fi

    local out_tag
    out_tag=$(_sb_input_outbound_tag "$ptag") || return 1

    local detour=""
    detour=$(_sb_select_optional_detour "$out_tag") || return 1

    out_json=$(jq -n --argjson base "$out_json" --arg t "$out_tag" --arg d "$detour" '$base + {tag: $t} + (if $d != "" then {detour: $d} else {} end)' 2>/dev/null)
    if [ -z "$out_json" ]; then
        echo -e "${RED}❌ 生成最终出站配置失败${R}" >&2
        _pause_key
        return 1
    fi

    if _sb_add_outbound_commit "$out_json" "$out_tag"; then
        _sb_chain_post_add_bind "$out_tag"
    fi
    _pause_key
}

# 3. 手动向导添加落地出站
sb_chain_add_manual() {
    sb_check || return
    echo -e "${G}╔═══════════════════════════════════════════╗${R}"
    echo -e "║           手动添加落地出站节点             ║${R}"
    echo -e "${G}╚═══════════════════════════════════════════╝${R}"
    echo -e "  ${Y}[1]${R} SOCKS5 代理       ${H}(住宅 IP / ISP 静态代理常用)${R}"
    echo -e "  ${Y}[2]${R} HTTP / HTTPS 代理"
    echo -e "  ${Y}[3]${R} VLESS-Reality 节点"
    echo -e "  ${Y}[4]${R} VLESS-TCP 节点"
    echo -e "  ${Y}[5]${R} Hysteria2 节点"
    echo -e "  ${Y}[6]${R} Shadowsocks 节点"
    echo -e "  ${Y}[7]${R} TUIC v5 节点"
    echo -e "  ${Y}[8]${R} Trojan 节点"
    echo -e "  ${Y}[9]${R} AnyTLS 节点       ${H}(需 Sing-Box >= 1.12.0)${R}"
    echo -e "  ${H}[0] 返回${R}"
    local kind
    if ! read -r -e -p "请选择协议类型: " kind; then
        echo "" >&2; return 1
    fi
    [ -z "$kind" ] || [ "$kind" = "0" ] && return 0

    if [ "$kind" = "9" ] && ! _sb_ver_at_least 1 12; then
        local cur_ver
        cur_ver=$("$SB_BIN" version 2>/dev/null | head -1)
        echo -e "${RED}❌ AnyTLS 需要 Sing-Box >= 1.12.0（当前: ${cur_ver:-未知}），请先升级 Sing-Box 版本。${R}" >&2
        _pause_key
        return 1
    fi

    local server port_raw port out_json="" def_tag=""
    case "$kind" in
        1|2|3|4|5|6|7|8|9)
            if ! read -r -e -p "服务器地址 (IP 或域名): " server; then echo "" >&2; return 1; fi
            server=$(_trim_ws "$server")
            if [ -z "$server" ] || [[ "$server" =~ [[:space:]] ]]; then
                echo -e "${RED}❌ 服务器地址无效${R}" >&2; _pause_key; return 1
            fi
            if ! read -r -e -p "端口 (1-65535): " port_raw; then echo "" >&2; return 1; fi
            if ! [[ "$port_raw" =~ ^[0-9]+$ ]] || [ "${#port_raw}" -gt 5 ]; then
                echo -e "${RED}❌ 端口号无效${R}" >&2; _pause_key; return 1
            fi
            port=$((10#$port_raw))
            if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须在 1-65535 之间${R}" >&2; _pause_key; return 1
            fi
            ;;
        *)
            echo -e "${RED}无效选项${R}"; _pause_key; return 1 ;;
    esac

    case "$kind" in
        1)
            local user="" pass=""
            read -r -e -p "用户名 (无鉴权直接回车): " user || return 1
            [ -n "$user" ] && { read -r -e -p "密码: " pass || return 1; }
            def_tag="socks5-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg u "$user" --arg pw "$pass" '
                {type: "socks", version: "5", server: $s, server_port: $p}
                + (if $u != "" then {username: $u} else {} end)
                + (if $pw != "" then {password: $pw} else {} end)')
            ;;
        2)
            local user="" pass="" use_tls_ans="" use_tls="false"
            read -r -e -p "用户名 (无鉴权直接回车): " user || return 1
            [ -n "$user" ] && { read -r -e -p "密码: " pass || return 1; }
            read -r -e -p "是否启用 TLS (HTTPS 代理)? [y/N]: " use_tls_ans || return 1
            [[ "$use_tls_ans" =~ ^[Yy]$ ]] && use_tls="true"
            def_tag="http-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg u "$user" --arg pw "$pass" --argjson tls "$use_tls" '
                {type: "http", server: $s, server_port: $p}
                + (if $u != "" then {username: $u} else {} end)
                + (if $pw != "" then {password: $pw} else {} end)
                + (if $tls then {tls: {enabled: true, server_name: $s}} else {} end)')
            ;;
        3)
            local uuid sni pbk sid fp flow
            read -r -e -p "UUID: " uuid || return 1
            uuid=$(_trim_ws "$uuid")
            [ -z "$uuid" ] && { echo -e "${RED}❌ UUID 不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "SNI (如 apple.com): " sni || return 1
            sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="apple.com"
            read -r -e -p "Reality PublicKey (pbk): " pbk || return 1
            pbk=$(_trim_ws "$pbk")
            [ -z "$pbk" ] && { echo -e "${RED}❌ PublicKey 不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "ShortID (sid，可留空): " sid || return 1
            sid=$(_trim_ws "$sid")
            read -r -e -p "Fingerprint (回车默认 chrome): " fp || return 1
            fp=$(_trim_ws "$fp"); [ -z "$fp" ] && fp="chrome"
            read -r -e -p "Flow (如 xtls-rprx-vision，回车默认空): " flow || return 1
            flow=$(_trim_ws "$flow")
            def_tag="vless-reality-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg u "$uuid" --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg fp "$fp" --arg flow "$flow" '
                {
                    type: "vless", server: $s, server_port: $p, uuid: $u,
                    tls: {
                        enabled: true, server_name: $sni,
                        utls: {enabled: true, fingerprint: $fp},
                        reality: ({enabled: true, public_key: $pbk} + (if $sid != "" then {short_id: $sid} else {} end))
                    }
                } + (if $flow != "" then {flow: $flow} else {} end)')
            ;;
        4)
            local uuid use_tls_ans="" sni=""
            read -r -e -p "UUID: " uuid || return 1
            uuid=$(_trim_ws "$uuid")
            [ -z "$uuid" ] && { echo -e "${RED}❌ UUID 不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "是否启用 TLS? [y/N]: " use_tls_ans || return 1
            if [[ "$use_tls_ans" =~ ^[Yy]$ ]]; then
                read -r -e -p "SNI (回车默认服务器地址): " sni || return 1
                sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="$server"
            fi
            def_tag="vless-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg u "$uuid" --arg sni "$sni" '
                {type: "vless", server: $s, server_port: $p, uuid: $u}
                + (if $sni != "" then {tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: "chrome"}}} else {} end)')
            ;;
        5)
            local pass sni insec_ans="" insec="false"
            read -r -e -p "密码: " pass || return 1
            [ -z "$pass" ] && { echo -e "${RED}❌ 密码不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "SNI (回车默认服务器地址): " sni || return 1
            sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="$server"
            read -r -e -p "跳过证书校验 (insecure，自签证书选 Y)? [Y/n]: " insec_ans || return 1
            [[ "$insec_ans" =~ ^[Yy]$|^$ ]] && insec="true"
            def_tag="hy2-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg pw "$pass" --arg sni "$sni" --argjson insec "$insec" '
                {
                    type: "hysteria2", server: $s, server_port: $p, password: $pw,
                    tls: ({enabled: true, server_name: $sni, alpn: ["h3"]} + (if $insec then {insecure: true} else {} end))
                }')
            ;;
        6)
            local method pass
            read -r -e -p "加密方式 (回车默认 aes-256-gcm): " method || return 1
            method=$(_trim_ws "$method"); [ -z "$method" ] && method="aes-256-gcm"
            read -r -e -p "密码: " pass || return 1
            [ -z "$pass" ] && { echo -e "${RED}❌ 密码不能为空${R}" >&2; _pause_key; return 1; }
            def_tag="ss-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg m "$method" --arg pw "$pass" '
                {type: "shadowsocks", server: $s, server_port: $p, method: $m, password: $pw}')
            ;;
        7)
            local uuid pass sni insec_ans="" insec="false"
            read -r -e -p "UUID: " uuid || return 1
            uuid=$(_trim_ws "$uuid")
            [ -z "$uuid" ] && { echo -e "${RED}❌ UUID 不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "密码: " pass || return 1
            [ -z "$pass" ] && { echo -e "${RED}❌ 密码不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "SNI (回车默认服务器地址): " sni || return 1
            sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="$server"
            read -r -e -p "跳过证书校验 (insecure，自签证书选 Y)? [Y/n]: " insec_ans || return 1
            [[ "$insec_ans" =~ ^[Yy]$|^$ ]] && insec="true"
            def_tag="tuic-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg u "$uuid" --arg pw "$pass" --arg sni "$sni" --argjson insec "$insec" '
                {
                    type: "tuic", server: $s, server_port: $p, uuid: $u, password: $pw,
                    congestion_control: "bbr", udp_relay_mode: "native",
                    tls: ({enabled: true, server_name: $sni, alpn: ["h3"]} + (if $insec then {insecure: true} else {} end))
                }')
            ;;
        8)
            local pass sni insec_ans="" insec="false"
            read -r -e -p "密码: " pass || return 1
            [ -z "$pass" ] && { echo -e "${RED}❌ 密码不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "SNI (回车默认服务器地址): " sni || return 1
            sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="$server"
            read -r -e -p "跳过证书校验 (insecure，自签证书选 Y)? [Y/n]: " insec_ans || return 1
            [[ "$insec_ans" =~ ^[Yy]$|^$ ]] && insec="true"
            def_tag="trojan-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg pw "$pass" --arg sni "$sni" --argjson insec "$insec" '
                {
                    type: "trojan", server: $s, server_port: $p, password: $pw,
                    tls: ({enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: "chrome"}} + (if $insec then {insecure: true} else {} end))
                }')
            ;;
        9)
            local pass sni insec_ans="" insec="false"
            read -r -e -p "密码: " pass || return 1
            [ -z "$pass" ] && { echo -e "${RED}❌ 密码不能为空${R}" >&2; _pause_key; return 1; }
            read -r -e -p "SNI (回车默认服务器地址): " sni || return 1
            sni=$(_trim_ws "$sni"); [ -z "$sni" ] && sni="$server"
            read -r -e -p "跳过证书校验 (insecure，自签证书选 Y)? [Y/n]: " insec_ans || return 1
            [[ "$insec_ans" =~ ^[Yy]$|^$ ]] && insec="true"
            def_tag="anytls-${server}-${port}"
            out_json=$(jq -n --arg s "$server" --argjson p "$port" --arg pw "$pass" --arg sni "$sni" --argjson insec "$insec" '
                {
                    type: "anytls", server: $s, server_port: $p, password: $pw,
                    tls: ({enabled: true, server_name: $sni} + (if $insec then {insecure: true} else {} end))
                }')
            ;;
    esac

    if [ -z "$out_json" ]; then
        echo -e "${RED}❌ 生成出站 JSON 失败${R}" >&2; _pause_key; return 1
    fi
    local out_tag
    out_tag=$(_sb_input_outbound_tag "$def_tag") || return 1
    local detour=""
    detour=$(_sb_select_optional_detour "$out_tag") || return 1
    out_json=$(jq -n --argjson base "$out_json" --arg t "$out_tag" --arg d "$detour" '$base + {tag: $t} + (if $d != "" then {detour: $d} else {} end)' 2>/dev/null)
    if [ -z "$out_json" ]; then
        echo -e "${RED}❌ 合并出站标签失败${R}" >&2; _pause_key; return 1
    fi
    if _sb_add_outbound_commit "$out_json" "$out_tag"; then
        _sb_chain_post_add_bind "$out_tag"
    fi
    _pause_key
}

# 内部：通用出口选择器（设置全局变量 _PICKED_OUTBOUND）
# 返回 0=已选择，2=用户取消/返回，1=EOF或输入无效
_sb_chain_pick_outbound() {
    local title="$1"
    local clear_label="${2:-恢复跟随默认（清除专属绑定）}"
    _PICKED_OUTBOUND=""
    local -a ext_tags=()
    mapfile -t ext_tags < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | .tag // empty' "$SB_CONF" 2>/dev/null)
    echo -e "\n${Y}${title}${R}"
    echo -e "  ${H}[1] ${clear_label}${R}"
    echo -e "  ${C}[2] 强制本机直连 (direct)${R}"
    local j=3 ot
    for ot in "${ext_tags[@]}"; do
        echo -e "  ${G}[$j]${R} 落地出站: $ot"
        ((j++))
    done
    echo -e "  ${H}[0] 取消${R}"
    local osel=""
    if ! read -r -e -p "请选择: " osel; then
        echo "" >&2
        return 1
    fi
    [ -z "$osel" ] || [ "$osel" = "0" ] && return 2
    if [ "$osel" = "1" ]; then
        _PICKED_OUTBOUND="__CLEAR__"
    elif [ "$osel" = "2" ]; then
        _PICKED_OUTBOUND="direct"
    elif [[ "$osel" =~ ^[0-9]+$ ]] && [ "${#osel}" -le 9 ] && [ "${osel#0}" = "$osel" ] && [ "$osel" -ge 3 ] && [ "$osel" -le $((2 + ${#ext_tags[@]})) ]; then
        _PICKED_OUTBOUND="${ext_tags[$((osel-3))]}"
    else
        echo -e "${RED}序号无效${R}" >&2
        return 1
    fi
    return 0
}

# 内部：原子更新入站级默认路由规则（保留并置顶所有 auth_user 用户级规则）
_sb_chain_apply_inbound_route() {
    local inbounds_json="$1" target_out="$2"
    local use_action="false"
    _sb_ver_is_111_plus && use_action="true"
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
        fi
        # 分区处理：始终保留 auth_user 用户级规则并放在入站级规则之前（首匹配生效）
        if ! (umask 077; jq --argjson ins "$inbounds_json" --arg out "$target_out" --argjson act "$use_action" '
            .route = (if ((.route // null) | type) == "object" then .route else {final: "proxy", auto_detect_interface: true} end) |
            (.route.rules // []) as $all_rules |
            ([$all_rules[] | select(.auth_user != null)]) as $user_rules |
            ([$all_rules[] | select(.auth_user == null) |
                if (.inbound | type) == "string" then
                    select((.inbound as $ib | ($ins | index($ib))) == null)
                elif (.inbound | type) == "array" then
                    (.inbound = (.inbound | map(select((. as $ib | ($ins | index($ib))) == null)))) |
                    select((.inbound | length) > 0)
                else
                    .
                end
            ]) as $inbound_rules |
            .route.rules = ($user_rules + $inbound_rules + (if $out == "__CLEAR__" then [] else [
                ({inbound: $ins, outbound: $out} + (if $act then {action: "route"} else {} end))
            ] end))
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 更新路由规则失败${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        local msg="入站默认落地已更新！"
        [ "$target_out" = "__CLEAR__" ] && msg="已清除专属绑定，恢复跟随全局默认！"
        _sb_commit_conf_tmp "$SB_CONF.tmp" "$msg"
    ) 200>"$SB_CONF_LOCK"
}

# 内部：原子更新某入站下指定用户的 auth_user 专属路由规则（始终置顶于入站级规则之前）
_sb_chain_apply_user_route() {
    local itag="$1" uname="$2" target_out="$3"
    local use_action="false"
    _sb_ver_is_111_plus && use_action="true"
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
        fi
        if ! (umask 077; jq --arg it "$itag" --arg u "$uname" --arg out "$target_out" --argjson act "$use_action" '
            .route = (if ((.route // null) | type) == "object" then .route else {final: "proxy", auto_detect_interface: true} end) |
            (.route.rules // []) as $all_rules |
            ([$all_rules[] | select(.auth_user != null) |
                (if (((.inbound | type) == "string" and .inbound == $it) or ((.inbound | type) == "array" and (.inbound | index($it) != null))) then
                    if (.auth_user | type) == "string" then
                        select(.auth_user != $u)
                    elif (.auth_user | type) == "array" then
                        (.auth_user = (.auth_user | map(select(. != $u)))) | select((.auth_user | length) > 0)
                    else . end
                else . end)
            ]) as $user_rules |
            ([$all_rules[] | select(.auth_user == null)]) as $inbound_rules |
            .route.rules = (
                $user_rules
                + (if $out == "__CLEAR__" then [] else [
                    ({inbound: [$it], auth_user: [$u], outbound: $out} + (if $act then {action: "route"} else {} end))
                  ] end)
                + $inbound_rules
            )
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 更新用户路由规则失败${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        local msg="已绑定用户 ${uname} ──▶ ${target_out}！"
        [ "$target_out" = "__CLEAR__" ] && msg="已清除用户 ${uname} 的专属落地，恢复跟随入站默认！"
        _sb_commit_conf_tmp "$SB_CONF.tmp" "$msg"
    ) 200>"$SB_CONF_LOCK"
}

# 4. 统一傻瓜式入口：分配落地出口（支持按节点绑定 + 单节点多用户多落地）
sb_chain_bind_inbound() {
    sb_check || return
    while true; do
        clear 2>/dev/null
        local -a in_tags=()
        mapfile -t in_tags < <(jq -r '(.inbounds // [])[] | .tag // empty' "$SB_CONF" 2>/dev/null)
        if [ ${#in_tags[@]} -eq 0 ]; then
            echo -e "${Y}本机暂无入站节点，请先在 Sing-Box 面板添加节点${R}"
            _pause_key; return 0
        fi
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║   分配落地出口 (选节点即可设整节点或子用户) ║${R}"
        echo -e "${G}╚═══════════════════════════════════════════╝${R}"
        local i=1 t itype iport cur_bound ucnt u_rcnt
        for t in "${in_tags[@]}"; do
            itype=$(jq -r --arg t "$t" '(.inbounds // [])[] | select(.tag==$t) | .type // empty' "$SB_CONF" 2>/dev/null | head -1)
            iport=$(jq -r --arg t "$t" '(.inbounds // [])[] | select(.tag==$t) | .listen_port // empty' "$SB_CONF" 2>/dev/null | head -1)
            ucnt=$(jq -r --arg t "$t" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | length' "$SB_CONF" 2>/dev/null | head -1)
            cur_bound=$(jq -r --arg t "$t" '
                ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                select(
                    (.auth_user == null) and (
                        ((.inbound | type) == "string" and .inbound == $t) or
                        ((.inbound | type) == "array" and (.inbound | index($t) != null))
                    )
                ) | (.outbound // empty)
            ' "$SB_CONF" 2>/dev/null | head -1)
            u_rcnt=$(jq -r --arg t "$t" '
                [
                    ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                    select(
                        (.auth_user != null) and (
                            ((.inbound | type) == "string" and .inbound == $t) or
                            ((.inbound | type) == "array" and (.inbound | index($t) != null))
                        )
                    )
                ] | length
            ' "$SB_CONF" 2>/dev/null | head -1)
            local def_txt u_txt=""
            if [ -n "$cur_bound" ]; then
                def_txt="${C}${cur_bound}${R}"
            else
                def_txt="${H}跟随全局默认${R}"
            fi
            if _sb_inbound_supports_multiuser "$itype"; then
                u_txt=" | 用户: ${C}${ucnt:-0}${R}"
                [[ "$u_rcnt" =~ ^[0-9]+$ ]] && [ "$u_rcnt" -gt 0 ] && u_txt+=" ${Y}(专属分流: ${u_rcnt})${R}"
            fi
            echo -e "  ${G}[$i]${R} ${t} ${H}(${itype} :${iport})${R}  默认出口: ${def_txt}${u_txt}"
            ((i++))
        done
        echo -e "  ${Y}[A]${R} 全部节点统一绑定同一个落地"
        echo -e "  ${H}[0] 返回${R}"
        local in_sel=""
        if ! read -r -e -p "请选择要配置的节点: " in_sel; then echo "" >&2; return 1; fi
        [ -z "$in_sel" ] || [ "$in_sel" = "0" ] && return 0

        if [[ "$in_sel" =~ ^[Aa]$ ]]; then
            local prc=0
            _sb_chain_pick_outbound "选择全部节点的统一落地出口：" "恢复跟随全局默认（清除节点专属绑定）" || prc=$?
            if [ "$prc" -eq 0 ]; then
                local inbounds_json
                inbounds_json=$(printf '%s\n' "${in_tags[@]}" | jq -R . | jq -s .)
                _sb_chain_apply_inbound_route "$inbounds_json" "$_PICKED_OUTBOUND"
                _pause_key
            elif [ "$prc" -eq 1 ]; then
                _pause_key
            fi
            continue
        fi

        if ! [[ "$in_sel" =~ ^[0-9]+$ ]] || [ "${#in_sel}" -gt 9 ] || [ "${in_sel#0}" != "$in_sel" ] || [ "$in_sel" -lt 1 ] || [ "$in_sel" -gt ${#in_tags[@]} ]; then
            echo -e "${RED}序号无效${R}"; _pause_key; continue
        fi
        local itag="${in_tags[$((in_sel-1))]}"
        local sel_type
        sel_type=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | .type // empty' "$SB_CONF" 2>/dev/null | head -1)

        # 单用户协议（如 shadowsocks）：直接选择出口一步完成
        if ! _sb_inbound_supports_multiuser "$sel_type"; then
            local prc=0
            _sb_chain_pick_outbound "为 ${itag} (${sel_type}) 选择落地出口：" "恢复跟随全局默认（清除专属绑定）" || prc=$?
            if [ "$prc" -eq 0 ]; then
                local one_json
                one_json=$(jq -n --arg t "$itag" '[$t]')
                _sb_chain_apply_inbound_route "$one_json" "$_PICKED_OUTBOUND"
                _pause_key
            elif [ "$prc" -eq 1 ]; then
                _pause_key
            fi
            continue
        fi

        local ukey
        ukey=$(_sb_user_key_for_type "$sel_type")

        # 支持多用户的协议：统一面板（整节点绑定 + 子用户多落地）
        while true; do
            clear 2>/dev/null
            local ib_def ucount
            ib_def=$(jq -r --arg t "$itag" '
                ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                select(
                    (.auth_user == null) and (
                        ((.inbound | type) == "string" and .inbound == $t) or
                        ((.inbound | type) == "array" and (.inbound | index($t) != null))
                    )
                ) | (.outbound // empty)
            ' "$SB_CONF" 2>/dev/null | head -1)
            ucount=$(jq -r --arg t "$itag" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | length' "$SB_CONF" 2>/dev/null | head -1)
            [[ "$ucount" =~ ^[0-9]+$ ]] || ucount=0

            echo -e "${G}╔═══════════════════════════════════════════╗${R}"
            echo -e "║  配置节点: ${C}${itag}${G} (${sel_type})               ║${R}"
            echo -e "${G}╚═══════════════════════════════════════════╝${R}"
            echo -e "  节点默认出口: $([ -n "$ib_def" ] && echo -e "${C}${ib_def}${R}" || echo -e "${H}跟随全局默认${R}")"
            echo -e "  当前用户列表 (${ucount} 个):"
            local idx=0
            while [ "$idx" -lt "$ucount" ]; do
                local uname uout
                uname=$(jq -r --arg t "$itag" --argjson i "$idx" --arg k "$ukey" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i][$k] // empty)' "$SB_CONF" 2>/dev/null | head -1)
                uout=""
                if [ -n "$uname" ]; then
                    uout=$(jq -r --arg t "$itag" --arg u "$uname" '
                        ((.route // null) | if type=="object" then (.rules // []) else [] end)[] |
                        select(
                            (
                                ((.inbound | type) == "string" and .inbound == $t) or
                                ((.inbound | type) == "array" and (.inbound | index($t) != null))
                            ) and (
                                ((.auth_user | type) == "string" and .auth_user == $u) or
                                ((.auth_user | type) == "array" and (.auth_user | index($u) != null))
                            )
                        ) | (.outbound // empty)
                    ' "$SB_CONF" 2>/dev/null | head -1)
                fi
                if [ -n "$uout" ]; then
                    echo -e "    ${G}[$((idx+1))]${R} ${uname:-<未命名用户>}  ${C}──▶ 专属落地: ${uout}${R}"
                else
                    echo -e "    ${G}[$((idx+1))]${R} ${uname:-<未命名用户>}  ${H}──▶ 跟随节点默认${R}"
                fi
                idx=$((idx + 1))
            done
            echo -e "--------------------"
            echo -e "  ${Y}[1]${R} 绑定整个节点的默认落地出口 ${H}(最常用)${R}"
            echo -e "  ${G}[2]${R} 新增一个子用户并选它的落地 ${H}(同端口多用户多落地)${R}"
            echo -e "  ${C}[3]${R} 修改某个子用户的专属落地"
            echo -e "  ${Y}[4]${R} 查看本节点全部用户分享链接"
            echo -e "  ${RED}[5]${R} 删除某个子用户"
            echo -e "  ${H}[0] 返回节点列表${R}"
            local act=""
            if ! read -r -e -p "请选择: " act; then echo "" >&2; return 1; fi
            case "$act" in
                1)
                    local prc=0
                    _sb_chain_pick_outbound "为整个节点 ${itag} 选择默认落地出口：" "恢复跟随全局默认（清除节点专属绑定）" || prc=$?
                    if [ "$prc" -eq 0 ]; then
                        local one_json
                        one_json=$(jq -n --arg t "$itag" '[$t]')
                        _sb_chain_apply_inbound_route "$one_json" "$_PICKED_OUTBOUND"
                        _pause_key
                    elif [ "$prc" -eq 1 ]; then
                        _pause_key
                    fi
                    ;;
                2)
                    local new_user=""
                    if ! read -r -e -p "请输入新用户名 (如 user2 / 日本用户): " new_user; then echo "" >&2; return 1; fi
                    new_user=$(_trim_ws "$new_user")
                    if ! _sb_is_valid_username "$new_user"; then
                        echo -e "${RED}❌ 用户名非法（不可为空，最长 64 字符，禁止空格和 / \\ \" ' @ : # ? &）${R}" >&2
                        _pause_key; continue
                    fi
                    if jq -e --arg t "$itag" --arg k "$ukey" --arg u "$new_user" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | map(select(.[$k] == $u)) | length > 0' "$SB_CONF" >/dev/null 2>&1; then
                        echo -e "${RED}❌ 用户名 ${new_user} 在该节点已存在${R}" >&2
                        _pause_key; continue
                    fi
                    local user_obj=""
                    case "$sel_type" in
                        vless)
                            local nuuid nflow
                            nuuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; continue; }
                            [ -z "$nuuid" ] && { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; continue; }
                            nflow=$(jq -r --arg t "$itag" '(.inbounds // [])[] | select(.tag==$t) | (.users[0].flow // empty)' "$SB_CONF" 2>/dev/null | head -1)
                            user_obj=$(jq -n --arg n "$new_user" --arg u "$nuuid" --arg f "$nflow" '{name: $n, uuid: $u} + (if $f != "" then {flow: $f} else {} end)')
                            ;;
                        tuic)
                            local nuuid npass
                            nuuid=$("$SB_BIN" generate uuid) || { echo -e "${RED}❌ uuid 生成失败${R}" >&2; _pause_key; continue; }
                            npass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ 密码生成失败${R}" >&2; _pause_key; continue; }
                            [ -z "$nuuid" ] || [ -z "$npass" ] && { echo -e "${RED}❌ 凭据生成失败${R}" >&2; _pause_key; continue; }
                            user_obj=$(jq -n --arg n "$new_user" --arg u "$nuuid" --arg pw "$npass" '{name: $n, uuid: $u, password: $pw}')
                            ;;
                        hysteria2|anytls|trojan)
                            local npass
                            npass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ 密码生成失败${R}" >&2; _pause_key; continue; }
                            [ -z "$npass" ] && { echo -e "${RED}❌ 密码生成失败${R}" >&2; _pause_key; continue; }
                            user_obj=$(jq -n --arg n "$new_user" --arg pw "$npass" '{name: $n, password: $pw}')
                            ;;
                        socks|mixed)
                            local npass
                            npass=$("$SB_BIN" generate rand --hex 16) || { echo -e "${RED}❌ 密码生成失败${R}" >&2; _pause_key; continue; }
                            [ -z "$npass" ] && { echo -e "${RED}❌ 密码生成失败${R}" >&2; _pause_key; continue; }
                            user_obj=$(jq -n --arg n "$new_user" --arg pw "$npass" '{username: $n, password: $pw}')
                            ;;
                    esac
                    if [ -z "$user_obj" ]; then
                        echo -e "${RED}❌ 生成用户配置失败${R}" >&2; _pause_key; continue
                    fi
                    local prc=0
                    _sb_chain_pick_outbound "为新用户 ${new_user} 选择专属落地出口：" "跟随节点默认出口" || prc=$?
                    if [ "$prc" -ne 0 ]; then
                        [ "$prc" -eq 1 ] && _pause_key
                        continue
                    fi
                    local target_out="$_PICKED_OUTBOUND"
                    local use_action="false"
                    _sb_ver_is_111_plus && use_action="true"
                    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
                        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; _pause_key; return 1
                    fi
                    (
                        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
                        if jq -e --arg t "$itag" --arg k "$ukey" --arg u "$new_user" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | map(select(.[$k] == $u)) | length > 0' "$SB_CONF" >/dev/null 2>&1; then
                            echo -e "${RED}❌ 用户名 ${new_user} 已存在（并发冲突）${R}" >&2; exit 1
                        fi
                        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
                            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
                        fi
                        if ! (umask 077; jq --arg it "$itag" --argjson uobj "$user_obj" --arg u "$new_user" --arg out "$target_out" --argjson act "$use_action" '
                            .inbounds = ((.inbounds // []) | map(
                                if .tag == $it then .users = ((.users // []) + [$uobj]) else . end
                            )) |
                            if $out != "__CLEAR__" then
                                .route = (if ((.route // null) | type) == "object" then .route else {final: "proxy", auto_detect_interface: true} end) |
                                (.route.rules // []) as $all_rules |
                                ([$all_rules[] | select(.auth_user != null)]) as $user_rules |
                                ([$all_rules[] | select(.auth_user == null)]) as $inbound_rules |
                                .route.rules = (
                                    $user_rules
                                    + [({inbound: [$it], auth_user: [$u], outbound: $out} + (if $act then {action: "route"} else {} end))]
                                    + $inbound_rules
                                )
                            else . end
                        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
                            echo -e "${RED}❌ jq 添加用户失败${R}" >&2
                            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                            exit 1
                        fi
                        local msg="已新增用户 ${new_user}！"
                        [ "$target_out" != "__CLEAR__" ] && msg="已新增用户 ${new_user} 并绑定专属出口 ${target_out}！"
                        _sb_commit_conf_tmp "$SB_CONF.tmp" "$msg"
                    ) 200>"$SB_CONF_LOCK"
                    if [ "$?" -eq 0 ]; then
                        local sip
                        sip=$(get_my_ip) || sip=""
                        echo -e "\n${Y}本节点最新用户链接：${R}"
                        _sb_print_inbound_user_links "$sip" "$itag" 1
                    fi
                    _pause_key
                    ;;
                3)
                    local usel=""
                    if ! read -r -e -p "请输入要修改的子用户序号 [1-${ucount}]: " usel; then echo "" >&2; return 1; fi
                    if ! [[ "$usel" =~ ^[0-9]+$ ]] || [ "${#usel}" -gt 9 ] || [ "${usel#0}" != "$usel" ] || [ "$usel" -lt 1 ] || [ "$usel" -gt "$ucount" ]; then
                        echo -e "${RED}序号无效${R}"; _pause_key; continue
                    fi
                    local uidx=$((usel - 1))
                    local cur_uname="" assign_name=""
                    cur_uname=$(jq -r --arg t "$itag" --argjson i "$uidx" --arg k "$ukey" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i][$k] // empty)' "$SB_CONF" 2>/dev/null | head -1)
                    if [ -z "$cur_uname" ]; then
                        echo -e "${Y}检测到该用户尚未命名，按用户分流需要先为其命名${R}"
                        if ! read -r -e -p "请输入用户名 (回车默认 user${usel}): " assign_name; then echo "" >&2; return 1; fi
                        assign_name=$(_trim_ws "$assign_name")
                        [ -z "$assign_name" ] && assign_name="user${usel}"
                        if ! _sb_is_valid_username "$assign_name"; then
                            echo -e "${RED}❌ 用户名非法${R}" >&2; _pause_key; continue
                        fi
                        if jq -e --arg t "$itag" --arg k "$ukey" --arg u "$assign_name" '((.inbounds // [])[] | select(.tag==$t) | (.users // [])) | map(select(.[$k] == $u)) | length > 0' "$SB_CONF" >/dev/null 2>&1; then
                            echo -e "${RED}❌ 用户名 ${assign_name} 已存在${R}" >&2; _pause_key; continue
                        fi
                        cur_uname="$assign_name"
                    fi
                    local prc=0
                    _sb_chain_pick_outbound "为用户 ${cur_uname} 选择专属落地出口：" "恢复跟随节点默认出口" || prc=$?
                    if [ "$prc" -ne 0 ]; then
                        [ "$prc" -eq 1 ] && _pause_key
                        continue
                    fi
                    local target_out="$_PICKED_OUTBOUND"
                    if [ -n "$assign_name" ]; then
                        local use_action="false"
                        _sb_ver_is_111_plus && use_action="true"
                        if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
                            echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; _pause_key; return 1
                        fi
                        (
                            flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
                            if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
                                echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
                            fi
                            if ! (umask 077; jq --arg it "$itag" --argjson i "$uidx" --arg k "$ukey" --arg u "$cur_uname" --arg out "$target_out" --argjson act "$use_action" '
                                .inbounds = ((.inbounds // []) | map(
                                    if .tag == $it then .users[$i][$k] = $u else . end
                                )) |
                                .route = (if ((.route // null) | type) == "object" then .route else {final: "proxy", auto_detect_interface: true} end) |
                                (.route.rules // []) as $all_rules |
                                ([$all_rules[] | select(.auth_user != null)]) as $user_rules |
                                ([$all_rules[] | select(.auth_user == null)]) as $inbound_rules |
                                .route.rules = (
                                    $user_rules
                                    + (if $out == "__CLEAR__" then [] else [
                                        ({inbound: [$it], auth_user: [$u], outbound: $out} + (if $act then {action: "route"} else {} end))
                                      ] end)
                                    + $inbound_rules
                                )
                            ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
                                echo -e "${RED}❌ jq 更新用户名与路由失败${R}" >&2
                                rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                                exit 1
                            fi
                            local msg="已命名用户 ${cur_uname} 并绑定至 ${target_out}！"
                            [ "$target_out" = "__CLEAR__" ] && msg="已命名用户 ${cur_uname}（跟随节点默认出口）！"
                            _sb_commit_conf_tmp "$SB_CONF.tmp" "$msg"
                        ) 200>"$SB_CONF_LOCK"
                    else
                        _sb_chain_apply_user_route "$itag" "$cur_uname" "$target_out"
                    fi
                    _pause_key
                    ;;
                4)
                    local sip
                    sip=$(get_my_ip) || sip=""
                    echo -e "\n${Y}===== 节点 ${itag} 全部用户分享链接 =====${R}"
                    _sb_print_inbound_user_links "$sip" "$itag" 1
                    _pause_key "按任意键返回..."
                    ;;
                5)
                    if [ "$ucount" -le 1 ]; then
                        echo -e "${Y}节点至少需要保留 1 个用户；如需删除整个节点请返回 Sing-Box 面板选择 [6]${R}"
                        _pause_key; continue
                    fi
                    local dsel=""
                    if ! read -r -e -p "请输入要删除的子用户序号 [1-${ucount}]: " dsel; then echo "" >&2; return 1; fi
                    if ! [[ "$dsel" =~ ^[0-9]+$ ]] || [ "${#dsel}" -gt 9 ] || [ "${dsel#0}" != "$dsel" ] || [ "$dsel" -lt 1 ] || [ "$dsel" -gt "$ucount" ]; then
                        echo -e "${RED}序号无效${R}"; _pause_key; continue
                    fi
                    local didx=$((dsel - 1))
                    local duname=""
                    duname=$(jq -r --arg t "$itag" --argjson i "$didx" --arg k "$ukey" '(.inbounds // [])[] | select(.tag==$t) | (.users[$i][$k] // empty)' "$SB_CONF" 2>/dev/null | head -1)
                    local cf=""
                    if ! read -r -e -p "确认删除用户 ${duname:-#$dsel} 及其专属路由规则？[y/N]: " cf; then echo "" >&2; return 1; fi
                    if ! [[ "$cf" =~ ^[Yy]$ ]]; then
                        echo -e "${Y}已取消${R}"; _pause_key; continue
                    fi
                    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
                        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; _pause_key; return 1
                    fi
                    (
                        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
                        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
                            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
                        fi
                        if ! (umask 077; jq --arg it "$itag" --argjson i "$didx" --arg u "$duname" '
                            .inbounds = ((.inbounds // []) | map(
                                if .tag == $it then del(.users[$i]) else . end
                            )) |
                            if $u != "" and ((.route // null) | type) == "object" and ((.route.rules // null) | type) == "array" then
                                .route.rules = (.route.rules | map(
                                    if (.auth_user != null) and (((.inbound | type) == "string" and .inbound == $it) or ((.inbound | type) == "array" and (.inbound | index($it) != null))) then
                                        if (.auth_user | type) == "string" then
                                            select(.auth_user != $u)
                                        elif (.auth_user | type) == "array" then
                                            (.auth_user = (.auth_user | map(select(. != $u)))) | select((.auth_user | length) > 0)
                                        else . end
                                    else . end
                                ))
                            else . end
                        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
                            echo -e "${RED}❌ jq 删除用户失败${R}" >&2
                            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
                            exit 1
                        fi
                        _sb_commit_conf_tmp "$SB_CONF.tmp" "已删除用户 ${duname:-#$dsel} 并清理关联路由规则！"
                    ) 200>"$SB_CONF_LOCK"
                    _pause_key
                    ;;
                0|"") break ;;
            esac
        done
    done
}

# 5. 多跳串联：设置/清除落地出站的前置代理（detour）
sb_chain_set_detour() {
    sb_check || return
    local -a ext_tags=()
    mapfile -t ext_tags < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | .tag // empty' "$SB_CONF" 2>/dev/null)
    if [ ${#ext_tags[@]} -eq 0 ]; then
        echo -e "${Y}暂无外部落地出站${R}"; _pause_key; return 0
    fi
    echo -e "${Y}请选择要设置前置代理（detour）的目标落地出站：${R}"
    local i=1 t cur_d
    for t in "${ext_tags[@]}"; do
        cur_d=$(jq -r --arg t "$t" '(.outbounds // [])[] | select(.tag==$t) | (.detour // empty)' "$SB_CONF" 2>/dev/null | head -1)
        if [ -n "$cur_d" ]; then
            echo -e "  ${G}[$i]${R} $t  ${C}(当前前置: $cur_d)${R}"
        else
            echo -e "  ${G}[$i]${R} $t  ${H}(当前: 本机直连)${R}"
        fi
        ((i++))
    done
    echo -e "  ${H}[0] 返回${R}"
    local c_sel=""
    if ! read -r -e -p "请选择: " c_sel; then echo "" >&2; return 1; fi
    [ -z "$c_sel" ] || [ "$c_sel" = "0" ] && return 0
    if ! [[ "$c_sel" =~ ^[0-9]+$ ]] || [ "${#c_sel}" -gt 9 ] || [ "${c_sel#0}" != "$c_sel" ] || [ "$c_sel" -lt 1 ] || [ "$c_sel" -gt ${#ext_tags[@]} ]; then
        echo -e "${RED}序号无效${R}"; _pause_key; return 1
    fi
    local child="${ext_tags[$((c_sel-1))]}"

    local -a cand_tags=()
    for t in "${ext_tags[@]}"; do
        [ "$t" != "$child" ] && cand_tags+=("$t")
    done
    echo -e "\n${Y}为 ${C}${child}${Y} 选择前置代理（流量路径: 本机 → 前置 → ${child}）：${R}"
    echo -e "  ${H}[1] 清除前置代理（本机直连 ${child}）${R}"
    local j=2
    for t in "${cand_tags[@]}"; do
        echo -e "  ${G}[$j]${R} 经由: $t"
        ((j++))
    done
    echo -e "  ${H}[0] 取消${R}"
    local p_sel=""
    if ! read -r -e -p "请选择: " p_sel; then echo "" >&2; return 1; fi
    [ -z "$p_sel" ] || [ "$p_sel" = "0" ] && return 0

    local parent=""
    if [ "$p_sel" = "1" ]; then
        parent=""
    elif [[ "$p_sel" =~ ^[0-9]+$ ]] && [ "${#p_sel}" -le 9 ] && [ "${p_sel#0}" = "$p_sel" ] && [ "$p_sel" -ge 2 ] && [ "$p_sel" -le $((1 + ${#cand_tags[@]})) ]; then
        parent="${cand_tags[$((p_sel-2))]}"
    else
        echo -e "${RED}序号无效${R}"; _pause_key; return 1
    fi

    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; _pause_key; return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
        if [ -n "$parent" ] && _sb_chain_would_cycle "$child" "$parent"; then
            echo -e "${RED}❌ 检测到循环依赖：${child} → ${parent} 会形成闭环，已拒绝${R}" >&2
            exit 1
        fi
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
        fi
        if ! (umask 077; jq --arg c "$child" --arg p "$parent" '
            .outbounds = ((.outbounds // []) | map(
                if .tag == $c then
                    if $p == "" then del(.detour) else .detour = $p end
                else . end
            ))
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 更新 detour 失败${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        local msg="已清除 ${child} 的前置代理！"
        [ -n "$parent" ] && msg="已设置 ${child} 经由 ${parent} 转发！"
        _sb_commit_conf_tmp "$SB_CONF.tmp" "$msg"
    ) 200>"$SB_CONF_LOCK"
    _pause_key
}

# 内部：原子更新全局默认出口
_sb_apply_global_default() {
    local target="$1"
    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
        fi
        if ! (umask 077; jq --arg t "$target" '
            if ((.outbounds // []) | map(select(.type == "selector" and .tag == "proxy")) | length) > 0 then
                .outbounds = (.outbounds | map(
                    if .type == "selector" and .tag == "proxy" then
                        .outbounds = (((.outbounds // []) | map(select(. != $t))) + [$t]) |
                        .default = $t
                    else . end
                ))
            else
                .route = (if ((.route // null) | type) == "object" then .route else {auto_detect_interface: true} end) |
                .route.final = $t
            end
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 更新全局默认出口失败${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        _sb_commit_conf_tmp "$SB_CONF.tmp" "全局默认出口已切换为 ${target}！"
    ) 200>"$SB_CONF_LOCK"
}

# 6. 设置全局默认出口
sb_chain_set_global() {
    sb_check || return
    local -a ext_tags=()
    mapfile -t ext_tags < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | .tag // empty' "$SB_CONF" 2>/dev/null)
    local cur_def
    cur_def=$(jq -r '(((.outbounds // [])[] | select(.type=="selector" and .tag=="proxy") | .default) // .route.final // "direct")' "$SB_CONF" 2>/dev/null | head -1)
    echo -e "${Y}当前全局默认出口: ${C}${cur_def:-direct}${R}"
    echo -e "  ${G}[1]${R} direct (本机直连)"
    local i=2 t
    for t in "${ext_tags[@]}"; do
        echo -e "  ${G}[$i]${R} $t"
        ((i++))
    done
    echo -e "  ${H}[0] 返回${R}"
    local sel=""
    if ! read -r -e -p "请选择: " sel; then echo "" >&2; return 1; fi
    [ -z "$sel" ] || [ "$sel" = "0" ] && return 0
    local target=""
    if [ "$sel" = "1" ]; then
        target="direct"
    elif [[ "$sel" =~ ^[0-9]+$ ]] && [ "${#sel}" -le 9 ] && [ "${sel#0}" = "$sel" ] && [ "$sel" -ge 2 ] && [ "$sel" -le $((1 + ${#ext_tags[@]})) ]; then
        target="${ext_tags[$((sel-2))]}"
    else
        echo -e "${RED}序号无效${R}"; _pause_key; return 1
    fi
    _sb_apply_global_default "$target"
    _pause_key
}

# 7. 删除落地出站（全量联动清理 selector / route.final / route.rules / detour）
sb_chain_del_outbound() {
    sb_check || return
    local -a ext_tags=()
    mapfile -t ext_tags < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | .tag // empty' "$SB_CONF" 2>/dev/null)
    if [ ${#ext_tags[@]} -eq 0 ]; then
        echo -e "${Y}当前没有可删除的落地出站${R}"; _pause_key; return 0
    fi
    echo -e "${Y}请选择要删除的落地出站（将自动清理关联的默认项/路由规则/前置引用）：${R}"
    local i=1 t
    for t in "${ext_tags[@]}"; do
        echo -e "  ${G}[$i]${R} $t"
        ((i++))
    done
    echo -e "  ${H}[0] 返回${R}"
    local sel=""
    if ! read -r -e -p "请选择: " sel; then echo "" >&2; return 1; fi
    [ -z "$sel" ] || [ "$sel" = "0" ] && return 0
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "${#sel}" -gt 9 ] || [ "${sel#0}" != "$sel" ] || [ "$sel" -lt 1 ] || [ "$sel" -gt ${#ext_tags[@]} ]; then
        echo -e "${RED}序号无效${R}"; _pause_key; return 1
    fi
    local out_tag="${ext_tags[$((sel-1))]}"

    if ! (exec 200>"$SB_CONF_LOCK") 2>/dev/null; then
        echo -e "${RED}❌ 无法创建锁文件 $SB_CONF_LOCK${R}" >&2; _pause_key; return 1
    fi
    (
        flock -x 200 || { echo -e "${RED}❌ flock 获取锁失败${R}" >&2; exit 1; }
        if ! cp -aL "$SB_CONF" "${SB_CONF}.bak" 2>/dev/null; then
            echo -e "${RED}❌ 配置备份失败${R}" >&2; exit 1
        fi
        if ! (umask 077; jq --arg t "$out_tag" '
            .outbounds = ((.outbounds // []) | map(select(.tag != $t)) | map(
                if .type == "selector" and .tag == "proxy" then
                    .outbounds = ((.outbounds // []) | map(select(. != $t))) |
                    (if (.outbounds | length) == 0 then .outbounds = ["direct"] else . end) |
                    (if .default == $t then .default = "direct" else . end)
                elif (type == "object") and (.detour == $t) then
                    del(.detour)
                else . end
            )) |
            (if ((.route // null) | type) == "object" then
                (if .route.final == $t then
                    .route.final = (if ((.outbounds // []) | map(select(.tag=="proxy")) | length) > 0 then "proxy" else "direct" end)
                else . end) |
                (if ((.route.rules // null) | type) == "array" then
                    .route.rules = (.route.rules | map(select(.outbound != $t)))
                else . end)
            else . end)
        ' "$SB_CONF" > "$SB_CONF.tmp" 2>/dev/null); then
            echo -e "${RED}❌ jq 清理出站失败${R}" >&2
            rm -f "$SB_CONF.tmp" "${SB_CONF}.bak"
            exit 1
        fi
        _sb_commit_conf_tmp "$SB_CONF.tmp" "已删除落地出站 ${out_tag} 并清理所有关联引用！"
    ) 200>"$SB_CONF_LOCK"
    _pause_key
}

# 8. 落地出站 TCP 连通性测试
sb_chain_test_outbound() {
    sb_check || return
    local -a rows=()
    mapfile -t rows < <(jq -r '(.outbounds // [])[] | select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns") | [(.tag // ""), (.type // ""), (.server // ""), ((.server_port // "") | tostring)] | @tsv' "$SB_CONF" 2>/dev/null)
    if [ ${#rows[@]} -eq 0 ]; then
        echo -e "${Y}暂无外部落地出站可测试${R}"; _pause_key; return 0
    fi
    echo -e "${Y}正在测试落地出站连通性 (TCP 超时 5s)...${R}\n"
    local row otag otype osrv oport
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r otag otype osrv oport <<< "$row"
        [ -z "$otag" ] && continue
        if [ "$otype" = "hysteria2" ] || [ "$otype" = "tuic" ]; then
            echo -e "  ${C}${otag}${R} (${otype} ${osrv}:${oport}) → ${Y}基于 UDP/QUIC，跳过 TCP 握手（仅作提示）${R}"
            continue
        fi
        if ! [[ "$oport" =~ ^[0-9]+$ ]] || [ -z "$osrv" ]; then
            echo -e "  ${RED}❌ ${otag}${R} (${otype}) → 地址或端口配置异常"
            continue
        fi
        local t0 t1 ms
        t0=$(date +%s%3N 2>/dev/null || date +%s)
        if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$osrv" "$oport" 2>/dev/null; then
            t1=$(date +%s%3N 2>/dev/null || date +%s)
            if [[ "$t0" =~ ^[0-9]{13}$ ]] && [[ "$t1" =~ ^[0-9]{13}$ ]]; then
                ms="$((t1 - t0))ms"
            else
                ms="可达"
            fi
            echo -e "  ${G}✅ ${otag}${R} (${otype} ${osrv}:${oport}) → TCP 连通 (${ms})"
        else
            echo -e "  ${RED}❌ ${otag}${R} (${otype} ${osrv}:${oport}) → TCP 连接失败/超时"
        fi
    done
    echo ""
    _pause_key "按任意键返回..."
}

# 链式代理管理子菜单
sb_chain_menu() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║      链式代理管理 (s-ui / 3x-ui 风格)     ║${R}"
        echo -e "${G}╚═══════════════════════════════════════════╝${R}"
        if [ -f "$SB_CONF" ] && command -v jq >/dev/null 2>&1; then
            local _gdef _ocnt _rcnt
            _gdef=$(jq -r '(((.outbounds // [])[] | select(.type=="selector" and .tag=="proxy") | .default) // .route.final // "direct")' "$SB_CONF" 2>/dev/null | head -1)
            _ocnt=$(jq -r '(.outbounds // []) | map(select(.type != "direct" and .type != "selector" and .type != "urltest" and .type != "block" and .type != "dns")) | length' "$SB_CONF" 2>/dev/null)
            _rcnt=$(jq -r '((.route // null) | if type=="object" then (.rules // []) else [] end) | length' "$SB_CONF" 2>/dev/null)
            echo -e "  全局默认: ${C}${_gdef:-direct}${R} | 落地出站: ${G}${_ocnt:-0}${R} | 路由规则: ${Y}${_rcnt:-0}${R}"
            echo -e "--------------------"
        fi
        echo -e "    ${Y}[1] 查看链式代理拓扑与所有落地出站${R}"
        echo -e "    ${G}[2] 一键导入落地出站 (分享链接)${R}"
        echo -e "    ${G}[3] 手动添加落地出站 (SOCKS5/HTTP/VLESS/Hy2/SS/TUIC/Trojan/AnyTLS)${R}"
        echo -e "    ${C}[4] 分配落地出口 (按节点 / 多用户多落地)${R}"
        echo -e "    ${C}[5] 多跳串联 (设置/清除前置代理 detour)${R}"
        echo -e "    ${Y}[6] 设置全局默认出口${R}"
        echo -e "    ${RED}[7] 删除落地出站 (自动清理关联引用)${R}"
        echo -e "    ${H}[8] 测试落地出站 TCP 连通性${R}"
        echo -e "    ${H}[0] 返回 Sing-Box 面板${R}"
        local c=""
        if ! read -r -e -p "  选择: " c; then
            echo "" >&2
            break
        fi
        case "$c" in
            1) clear 2>/dev/null; sb_chain_show_status ;;
            2) clear 2>/dev/null; sb_chain_import_uri ;;
            3) clear 2>/dev/null; sb_chain_add_manual ;;
            4) clear 2>/dev/null; sb_chain_bind_inbound ;;
            5) clear 2>/dev/null; sb_chain_set_detour ;;
            6) clear 2>/dev/null; sb_chain_set_global ;;
            7) clear 2>/dev/null; sb_chain_del_outbound ;;
            8) clear 2>/dev/null; sb_chain_test_outbound ;;
            0|"") break ;;
        esac
    done
}

sb_menu() {
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║       Sing-Box 管理面板                   ║${R}"
        echo -e "╚═══════════════════════════════════════════╝${R}"
        echo -e "    ${Y}[1] 安装/切换 Sing-Box 版本${R}"
        echo -e "    ${Y}[2] 添加 VLESS-Reality 节点${R}"
        echo -e "    ${Y}[3] 添加 VLESS-TCP 节点${R}"
        echo -e "    ${Y}[4] 添加 Hysteria2 节点${R}"
        echo -e "    ${Y}[5] 查看所有节点链接${R}"
        echo -e "    ${RED}[6] 删除已添加节点 (支持按端口删除)${R}"
        echo -e "    ${C}[7] 手动管理端口放行 (TCP+UDP)${R}"
        echo -e "    ${G}[8] 链式代理管理 (落地出站/入站分流/多跳串联)${R}"
        echo -e "    ${C}[9] 添加更多流行协议节点 (TUIC / AnyTLS / SS-2022 / Trojan / VLESS-WS / SOCKS5)${R}"
        echo -e "    ${H}[0] 返回主菜单${R}"
        if ! read -r -e -p "  选择: " c; then
            echo "" >&2
            break
        fi
        case "$c" in
            1) clear 2>/dev/null; sb_install ;;
            2) clear 2>/dev/null; sb_add_reality ;;
            3) clear 2>/dev/null; sb_add_vless_tcp ;;
            4) clear 2>/dev/null; sb_add_hysteria2 ;;
            5) clear 2>/dev/null; sb_show_links ;;
            6) clear 2>/dev/null; sb_del_node ;;
            7) clear 2>/dev/null; sb_manage_ports ;;
            8) clear 2>/dev/null; sb_chain_menu ;;
            9) clear 2>/dev/null; sb_add_more_protocols_menu ;;
            0|"") break ;;
        esac
    done
}

main_menu() {
    check_env
    while true; do
        clear 2>/dev/null
        echo -e "${G}╔═══════════════════════════════════════════╗${R}"
        echo -e "║          🎉 YW 服务器优化工具箱             ║${R}"
        echo -e "╚═══════════════════════════════════════════╝${R}"
        echo -e "    ${Y}[1] 🚀 网络与内核优化 (BBR/XanMod)${R}"
        echo -e "    ${Y}[2] 📦 Sing-Box 管理面板${R}"
        echo -e "    ${H}[0] 退出${R}"
        if ! read -r -e -p "  请选择: " c; then
            echo "" >&2
            exit 0
        fi
        case "$c" in
            1) clear 2>/dev/null; smart_auto_optimize ;;
            2) clear 2>/dev/null; sb_menu ;;
            0|"") exit 0 ;;
        esac
    done
}

# ================= 自动创建快捷指令 =================

auto_shortcut() {
    local target="/usr/local/bin/yw"
    local src="${BASH_SOURCE[0]:-$0}"
    # 兜底下载源（仅当本地源文件找不到时用；curl|bash 在脚本开头已被 exit 1，到不了这里）
    local script_url="https://raw.githubusercontent.com/wuy62380-ship-it/yw/main/kernel-smart.sh"
    local tmp_install="" install_source=""
    local install_ok=0
    local src_real=""

    [ "$(id -u)" -ne 0 ] && return 0     # 非 root 跳过

    # 用 realpath 解析 src，做路径等价比较（而非字符串比对）
    # 防止"自身运行 yw"被误装：bash ./yw、symlink 别名、相对路径等都解析为同一绝对路径
    if [ -n "$src" ] && [ "$src" != "/dev/fd/0" ] && [ "$src" != "/dev/stdin" ] && [ -f "$src" ]; then
        src_real=$(realpath "$src" 2>/dev/null || readlink -f "$src" 2>/dev/null || echo "$src")
    fi
    # 正在运行的就是 yw 本身（含软链等价路径），无需安装，直接返回
    local target_real
    target_real=$(realpath "$target" 2>/dev/null || readlink -f "$target" 2>/dev/null || echo "$target")
    if [ -n "$src_real" ] && { [ "$src_real" = "$target" ] || [ "$src_real" = "$target_real" ]; }; then
        return 0
    fi

    # 目标已是目录：拒绝，避免把文件塞进去后 chmod 目录假成功
    if [ -d "$target" ]; then
        echo -e "${RED}错误：${target} 是目录而非可执行文件，请手动检查后重试${R}" >&2
        return 1
    fi

    # 临时文件用 PID 标记：本进程只动自己的文件，绝不扫别人的"残留"
    #
    # 历史教训：上一版做了"启动时扫描清理 .yw_install.*"，但实例 A 正在下载时实例 B
    # 启动会把 A 的临时文件当残留删了（A 的数据继续写到已 unlink 的 inode，最终误报
    # "下载为空"）。改用 PID 命名后，本进程只动 .yw_install.<pid>.<XXXXXX>，绝不碰
    # 其他实例的文件——并发安全。
    #
    # 残留清理：本进程的 EXIT trap 会清理自己的临时文件，但 trap 不能捕获 SIGKILL
    # 和断电。这两种情况下会留下一个 .yw_install.<pid>.<XXXXXX> 垃圾文件，本工具
    # 不会自动清理（自动清理必然涉及扫描，扫描就有并发误删风险，两害相权取其轻）。
    # 启动时只做"被动提示"——发现疑似残留就告知用户，绝不主动删除。
    local _tmp_dir _tmp_prefix
    _tmp_dir="$(dirname "$target")"
    mkdir -p "$_tmp_dir" 2>/dev/null || {
        echo -e "${RED}错误：无法创建目录 ${_tmp_dir}${R}" >&2
        return 1
    }
    _tmp_prefix="${_tmp_dir}/.yw_install.$$"

    tmp_install="$(mktemp "${_tmp_prefix}.XXXXXX")" || {
        echo -e "${RED}错误：无法创建临时文件${R}" >&2
        return 1
    }

    # 立即登记到全局清理列表（由脚本顶层统一 EXIT/INT/TERM/HUP trap 处理）
    _yw_cleanup_add "$tmp_install"

    # 被动检测疑似残留（本进程自己的临时文件已受保护）
    local -a _stale=()
    local _now _f _mtime _age _name
    _now=$(date +%s)
    for _f in "${_tmp_dir}"/.yw_install.*.*; do
        [ -f "$_f" ] || continue
        [ "$_f" = "$tmp_install" ] && continue   # 跳过本进程刚创建的（精确路径比对）
        _name="${_f##*/}"
        # 严格正则：.yw_install.<纯数字 pid>.<恰好 6 个字母数字>
        [[ "$_name" =~ ^\.yw_install\.[0-9]+\.[A-Za-z0-9]{6}$ ]] || continue
        # mtime 在 60 秒内的可能是其他实例正在使用，跳过（避免并发误报）
        _mtime=$(stat -c %Y "$_f" 2>/dev/null) || continue
        _age=$((_now - _mtime))
        [ "$_age" -lt 60 ] && continue
        _stale+=("$_f")
    done
    if [ "${#_stale[@]}" -gt 0 ]; then
        echo -e "${Y}提示：检测到 ${#_stale[@]} 个疑似残留的临时文件（已存在超过 60 秒）：${R}" >&2
        printf '  %s\n' "${_stale[@]}" >&2
        echo -e "${Y}  这些可能是上次异常退出（kill -9 / 断电）留下的，也可能是其他实例正在使用。${R}" >&2
        echo -e "${Y}  本工具不自动删除（避免并发误删）。如确认这些具体文件是残留，可逐个手动删除：${R}" >&2
        echo -e "${C}  rm <上方列出的具体文件路径>${R}" >&2
    fi

    # 1) 优先本地文件运行：装的就是用户正在跑的版本（保证一致）
    if [ -n "$src_real" ] && [ -f "$src_real" ]; then
        if cp -f "$src_real" "$tmp_install" 2>/dev/null; then
            # 末尾换行符：源若缺，补一个，避免后续 cat 拼接粘行
            [ -n "$(tail -c1 "$tmp_install" 2>/dev/null)" ] && printf '\n' >> "$tmp_install"
            # 本地副本也做语法校验，避免装到坏版本
            if bash -n "$tmp_install" 2>/dev/null; then
                install_ok=1
                install_source="本地脚本"
            else
                echo -e "${RED}错误：源脚本语法校验失败，未覆盖现有 yw${R}" >&2
                rm -f "$tmp_install"
                _yw_cleanup_remove "$tmp_install"
                return 1
            fi
        else
            # 本地 cp 失败不静默：明确告知用户改走下载，避免装的不是正在跑的版本还看似成功
            echo -e "${Y}提示：本地源读取失败（$src_real），改走 GitHub 下载兜底${R}" >&2
        fi
    fi

    # 2) 兜底：从 GitHub 下载到临时文件 → 校验 → 原子安装
    if [ "$install_ok" -ne 1 ]; then
        local http_code curl_rc
        http_code=$(curl -q -sSL -w '%{http_code}' --connect-timeout 10 --max-time 20 -o "$tmp_install" "$script_url" 2>/dev/null)
        curl_rc=$?

        if [ "$curl_rc" -ne 0 ]; then
            case "$curl_rc" in
                6|7)  echo -e "${Y}提示：GitHub 不可达（curl 退出码 $curl_rc，DNS 或连接失败），跳过 yw 快捷指令创建${R}" >&2 ;;
                18)   echo -e "${Y}提示：GitHub 传输中断（已连接但中途断开），跳过 yw 快捷指令创建${R}" >&2 ;;
                28)   echo -e "${Y}提示：从 GitHub 拉取超时（>20s），跳过 yw 快捷指令创建${R}" >&2 ;;
                *)    echo -e "${Y}提示：GitHub 下载失败（curl 退出码 $curl_rc），跳过 yw 快捷指令创建${R}" >&2 ;;
            esac
            echo -e "    手动安装：curl -fsSL $script_url -o /usr/local/bin/yw && chmod 755 /usr/local/bin/yw" >&2
            rm -f "$tmp_install"
            _yw_cleanup_remove "$tmp_install"
            return 1
        fi
        if [ "$http_code" != "200" ]; then
            echo -e "${Y}提示：GitHub 返回 HTTP $http_code（非 200），跳过 yw 快捷指令创建${R}" >&2
            rm -f "$tmp_install"
            _yw_cleanup_remove "$tmp_install"
            return 1
        fi
        if [ ! -s "$tmp_install" ]; then
            echo -e "${Y}提示：下载内容为空，跳过 yw 快捷指令创建${R}" >&2
            rm -f "$tmp_install"
            _yw_cleanup_remove "$tmp_install"
            return 1
        fi

        [ -n "$(tail -c1 "$tmp_install" 2>/dev/null)" ] && printf '\n' >> "$tmp_install"

        if ! head -1 "$tmp_install" | grep -q '^#!.*bash'; then
            echo -e "${RED}错误：下载内容非 bash 脚本（疑似错误页），未安装${R}" >&2
            rm -f "$tmp_install"
            _yw_cleanup_remove "$tmp_install"
            return 1
        fi
        if ! bash -n "$tmp_install" 2>/dev/null; then
            echo -e "${RED}错误：下载脚本语法校验失败（疑似内容损坏），未安装${R}" >&2
            rm -f "$tmp_install"
            _yw_cleanup_remove "$tmp_install"
            return 1
        fi
        install_ok=1
        install_source="GitHub 仓库当前版本（可能与正在运行的版本不一致）"
    fi

    # 3) 原子安装：chmod + mv -f 替换 target
    if ! chmod 755 "$tmp_install" 2>/dev/null; then
        echo -e "${RED}错误：设置可执行权限失败（$tmp_install），未安装 yw${R}" >&2
        rm -f "$tmp_install"
        _yw_cleanup_remove "$tmp_install"
        return 1
    fi
    if mv -f "$tmp_install" "$target" 2>/dev/null; then
        _yw_cleanup_remove "$tmp_install"
        echo -e "${G}✅ yw 快捷指令已创建（/usr/local/bin/yw，来源：${install_source}）${R}"
        return 0
    else
        echo -e "${RED}错误：安装到 $target 失败（原 yw 未被修改）${R}" >&2
        rm -f "$tmp_install"
        _yw_cleanup_remove "$tmp_install"
        return 1
    fi
}

auto_shortcut
main_menu
