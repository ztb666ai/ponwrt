#!/bin/sh
# /usr/libexec/ponwrt-net-tuning.sh  (v4)
# PonWrt 网络调优主脚本
# 平台对照：
#   040g-mf = 双核 AN7583
#   040g-md = 四核 AN7581
# v4 改动：合并原 99-multicast 的功能——
#   - txqueuelen：pon*/lan1/lan2 = 5000，lan3/lan4 = 1000，br-lan = 5000
#   - 单设备模式下 br-lan 创建时重载 sysctl（对应原 99-multicast 行为）
# 功能清单：
#   - 自适应 CPU 核心数（双核 mf / 四核 md 均适用）
#   - 覆盖动态设备：masq*（WARP/honk TUN）、dae0、ct-iptv-*、oam0/omci0
#   - 拓扑说明：pon0 = 光口(PPPoE+IPTV组播入口)；lan2 = IPTV 专口(不在 br-lan)；
#               lan1 = 2.5G；lan3/lan4 = 千兆
#   - cgroup 内存护栏仅 tailscale（路径动态反查）
#   - 两种调用方式：
#       直接执行             -> 全量初始化
#       xxx.sh netdev <dev>  -> 单设备调优（供 hotplug.d/net 与 iface 调用）

 #############################################
 # 0. 基础探测：CPU 核心数（mf=2核，md=4核，自动区分）
 #############################################
NCPU=$(grep -c ^processor /proc/cpuinfo 2>/dev/null || nproc 2>/dev/null || echo 1)
[ "$NCPU" -ge 1 ] 2>/dev/null || NCPU=1
LASTCPU=$((NCPU - 1))

 #############################################
 # 1. 无线网桥端口优化
 #############################################
tune_wlan_brport() {
    local dev="$1" brif iso_sysfs iso_hostapd
    brif="/sys/devices/virtual/net/br-lan/brif/$dev"
    [ -d "$brif" ] || return 0
    iso_sysfs=$(cat "$brif/isolated" 2>/dev/null || echo 0)
    [ "$iso_sysfs" = "1" ] && return 0
    iso_hostapd=$(awk -v bss="$dev" '
        $0 ~ "^(interface|bss)=" bss "$" { found=1; next }
        /^(interface|bss)=/ { found=0 }
        found && /^(ap_isolate|multicast_to_unicast|proxy_arp)=1$/ { print "1"; exit }
    ' /var/run/hostapd-*.conf 2>/dev/null)
    [ "$iso_hostapd" = "1" ] && return 0
    [ -w "$brif/multicast_to_unicast" ] && echo 0 > "$brif/multicast_to_unicast" 2>/dev/null || true
    [ -w "$brif/hairpin_mode" ] && echo 0 > "$brif/hairpin_mode" 2>/dev/null || true
}

 #############################################
 # 2. 网卡队列调优：RPS 掩码按实际核心数生成
 #############################################
# - 4核（md/AN7581）：5GHz 软包 RPS 分摊到 CPU0/CPU1（掩码 3）
# - 2核（mf/AN7583）：RPS 分摊到 CPU0（掩码 1，CPU1 留给有线中断）
# - 1核：不启用 RPS
gen_rps_mask() {
    if [ "$NCPU" -ge 4 ]; then echo 3
    elif [ "$NCPU" -ge 2 ]; then echo 1
    else echo 0
    fi
}
RPS_MASK=$(gen_rps_mask)

tune_netdev() {
    local dev="$1" q eth_port wlan_port
    [ -n "$dev" ] && [ -d "/sys/class/net/$dev" ] || return 0

    # 第一组：RPS/队列参数
    # 关闭软件 RPS：
    #   - 物理口/WAN/网桥：硬件卸载(PPE/NPU/WED)路径优先，避免跨核破坏缓存亲和性
    #   - TUN 类（dae0/masq*）：用户态代理处理流量，RPS 无收益
    #   - IPTV/PON 管理（ct-iptv-*/oam0/omci0/pon0.*）：低流量虚拟设备
    case "$dev" in
        eth0|pon0|lan1|lan2|lan3|lan4|phy0-ap0|pppoe-wan|dae0|pon0.*|\
        masq*|ct-iptv-mc|ct-iptv-svc|oam0|omci0|br-iptv|tailscale0|br-lan)
            for q in /sys/class/net/"$dev"/queues/rx-*; do
                [ -f "$q/rps_cpus" ] && echo "0" > "$q/rps_cpus" 2>/dev/null || true
                [ -f "$q/rps_flow_cnt" ] && echo 0 > "$q/rps_flow_cnt" 2>/dev/null || true
            done
            ;;
        # 5GHz：专用核独占（见中断分核），未卸载软包 RPS 分摊
        phy1-ap0)
            if [ "$RPS_MASK" != "0" ]; then
                for q in /sys/class/net/"$dev"/queues/rx-*; do
                    [ -f "$q/rps_cpus" ] && echo "$RPS_MASK" > "$q/rps_cpus" 2>/dev/null || true
                    [ -f "$q/rps_flow_cnt" ] && echo 4096 > "$q/rps_flow_cnt" 2>/dev/null || true
                done
            fi
            ;;
    esac

    # 第二组：接口级参数（txqueuelen 等，合并自原 99-multicast）
    # 高压力口 5000：pon*（PPPoE+IPTV组播入口）、lan1（2.5G）、lan2（IPTV 单播大流量）
    # 普通口 1000：lan3/lan4（千兆），显式写覆盖历史残留
    case "$dev" in
        pon*|lan1|lan2)
            ip link set "$dev" txqueuelen 5000 2>/dev/null || true
            ;;
        lan3|lan4)
            ip link set "$dev" txqueuelen 1000 2>/dev/null || true
            ;;
        br-lan)
            ip link set "$dev" txqueuelen 5000 2>/dev/null || true
            ;;
    esac

    # 第三组：网桥/组播参数
    case "$dev" in
        # LAN 成员口：组播路由通告。lan2 若挂 br-iptv 不在 br-lan，写入自动跳过
        eth0|lan1|lan2|lan3|lan4)
            [ -w "/sys/devices/virtual/net/br-lan/brif/$dev/multicast_router" ] && \
                echo 1 > "/sys/devices/virtual/net/br-lan/brif/$dev/multicast_router" 2>/dev/null || true
            ;;
        phy*-ap*)
            tune_wlan_brport "$dev"
            ;;
        br-lan)
            echo 0x4000 > /sys/devices/virtual/net/br-lan/bridge/group_fwd_mask 2>/dev/null || true
            echo 0 > /sys/devices/virtual/net/br-lan/bridge/multicast_snooping 2>/dev/null || true
            echo 0 > /sys/devices/virtual/net/br-lan/bridge/multicast_querier 2>/dev/null || true
            for eth_port in /sys/devices/virtual/net/br-lan/brif/lan* /sys/devices/virtual/net/br-lan/brif/eth*; do
                [ -w "$eth_port/multicast_router" ] && echo 1 > "$eth_port/multicast_router" 2>/dev/null || true
            done
            for wlan_port in /sys/devices/virtual/net/br-lan/brif/phy*-ap*; do
                [ -d "$wlan_port" ] && tune_wlan_brport "$(basename "$wlan_port")"
            done
            ;;
        tailscale0)
            ethtool -K tailscale0 rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
            ;;
    esac
}

# 单设备模式：/etc/hotplug.d/net 与 /etc/hotplug.d/iface 调用
if [ "$1" = "netdev" ] && [ -n "$2" ]; then
    [ "$RPS_MASK" != "0" ] && sysctl -w net.core.rps_sock_flow_entries=4096 >/dev/null 2>&1 || true
    # 合并自原 99-multicast：br-lan 创建时重载自定义 sysctl
    [ "$2" = "br-lan" ] && [ -f /etc/sysctl.d/99-ponwrt-optimized.conf ] && \
        sysctl -p /etc/sysctl.d/99-ponwrt-optimized.conf >/dev/null 2>&1 || true
    tune_netdev "$2"
    exit 0
fi

 #############################################
 # 3. 硬中断分核：按核心数自适应排布
 #############################################
# pin_irq <中断名> <目标cpu>；目标核超出实际核心数则收紧为 0-$LASTCPU
pin_irq() {
    local irq_num want
    irq_num=$(awk -v name="$1" '$NF == name { gsub(":", "", $1); print $1; exit }' /proc/interrupts)
    [ -n "$irq_num" ] || return 0
    want="$2"
    [ "$want" -gt "$LASTCPU" ] 2>/dev/null && want="0-$LASTCPU"
    [ -w "/proc/irq/$irq_num/smp_affinity_list" ] && \
        echo "$want" > "/proc/irq/$irq_num/smp_affinity_list" 2>/dev/null || true
}

# NPU RX 中断按核心数分配
pin_npu_rx() {
    local idx=0 irq_num target
    for irq_num in $(awk '$NF == "mt7915-npu-rx" { gsub(":", "", $1); print $1 }' /proc/interrupts); do
        case "$NCPU" in
            1|2) target="0" ;;
            *)   # 4核（md）：第1路->CPU0，第2路->CPU2，其余 0-$LASTCPU
                 if [ "$idx" -eq 0 ]; then target="0"
                 elif [ "$idx" -eq 1 ]; then target="2"
                 else target="0-$LASTCPU"
                 fi
                 ;;
        esac
        [ -w "/proc/irq/$irq_num/smp_affinity_list" ] && \
            echo "$target" > "/proc/irq/$irq_num/smp_affinity_list" 2>/dev/null || true
        idx=$((idx + 1))
    done
}

if [ "$NCPU" -ge 4 ]; then
    # 四核零冲突排布（md / AN7581）：
    # CPU0 = 2.4G RX + PON；CPU1 = 有线 RX；CPU2 = 5G RX；CPU3 = 无线 TX
    pin_irq "airoha_eth.0" 1
    pin_irq "airoha_eth.4" 1
    pin_irq "mt7915e" 0
    pin_irq "1fb64000.ethernet" 0
    pin_irq "airoha-xpon-phy" 0
    pin_npu_rx
elif [ "$NCPU" -eq 2 ]; then
    # 双核排布（mf / AN7583）：有线->CPU1，无线/PON->CPU0
    pin_irq "airoha_eth.0" 1
    pin_irq "airoha_eth.4" 1
    pin_irq "mt7915e" 0
    pin_irq "airoha-xpon-phy" 0
    pin_npu_rx
fi
# 单核：绑定无意义，跳过

# 官方分核脚本（存在才执行，内部自带平台判断）
[ -x /usr/libexec/mt7916-cpu-affinity.sh ] && /usr/libexec/mt7916-cpu-affinity.sh || true

 #############################################
 # 4. sysctl 与全部现存网卡参数
 #############################################
sysctl -p /etc/sysctl.d/99-ponwrt-optimized.conf >/dev/null 2>&1 || true
[ "$RPS_MASK" != "0" ] && sysctl -w net.core.rps_sock_flow_entries=4096 >/dev/null 2>&1 || true
for d in /sys/class/net/*; do
    tune_netdev "$(basename "$d")"
done

 #############################################
 # 5. CPU performance + 光猫进程 OOM 免疫
 #############################################
for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -w "$g" ] && echo performance > "$g" 2>/dev/null || true
done
for p in $(pgrep airoha-pond 2>/dev/null); do
    echo -1000 > "/proc/$p/oom_score_adj" 2>/dev/null || true
done

 #############################################
 # 6. cgroup 内存护栏：仅 tailscale（路径动态反查）
 #############################################
find_service_cg() {
    local pid rel
    pid=$(pgrep -o "$1" 2>/dev/null) || return 1
    rel=$(awk '$1 == "0::" { sub("^0::/", ""); print; exit }' "/proc/$pid/cgroup" 2>/dev/null)
    [ -n "$rel" ] || return 1
    echo "/sys/fs/cgroup/$rel"
}

apply_mem_limit() {
    local cg="$1" high="$2" max="$3" seg acc="/sys/fs/cgroup"
    [ -d "$cg" ] || return 1
    grep -qsw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null || return 1
    for seg in $(echo "${cg#/sys/fs/cgroup/}" | tr '/' ' '); do
        acc="$acc/$seg"
        [ "$acc" != "$cg" ] && echo +memory > "$acc/cgroup.subtree_control" 2>/dev/null || true
    done
    [ -w "$cg/memory.high" ] && echo "$high" > "$cg/memory.high" 2>/dev/null || true
    [ -w "$cg/memory.max" ] && echo "$max" > "$cg/memory.max" 2>/dev/null || true
}

# tailscale：软高水位 40MiB，硬限放开为 max（保远程接入稳定）
TS_CG=$(find_service_cg tailscaled)
[ -z "$TS_CG" ] && [ -d /sys/fs/cgroup/services/tailscale ] && TS_CG=/sys/fs/cgroup/services/tailscale
if [ -n "$TS_CG" ]; then
    apply_mem_limit "$TS_CG" 41943040 max
    for sub in "$TS_CG"/instance*/; do
        [ -d "$sub" ] && apply_mem_limit "${sub%/}" 41943040 max
    done
fi

tailscale set --accept-routes=false 2>/dev/null || true
exit 0
