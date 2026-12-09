#!/bin/bash
# VNet 节点机一键调优：配置只写 /etc/sysctl.d、/etc/modules-load.d、/etc/modprobe.d、
# /etc/systemd/system/vnet.service.d 四处，全都由本文件生成，重跑覆盖，--rollback 一键删掉；
# 另在 /var/lib/vnet-tune 存状态与旧值快照（只读体检/回滚用）。
# 不动 sshd、不动防火墙、不自动重启 vnet（除非加 -r）。
#
# 默认按本机内存/核数/虚拟化选 profile（auto），默认 role=proxy（VNet 是代理程序）。
# 显式覆盖：--profile container|small|standard|large，--role proxy|web|forward。
# 只读体检：--status；只看计划不落盘：--dry-run；退回：--rollback。

CONF='/etc/sysctl.d/99-vnet-tune.conf'
MODLOAD='/etc/modules-load.d/vnet-bbr.conf'
MODLOAD_CONNTRACK='/etc/modules-load.d/vnet-conntrack.conf'
CONNTRACK='/etc/modprobe.d/vnet-conntrack.conf'
DROPIN='/etc/systemd/system/vnet.service.d/99-tune.conf'

STATE_DIR='/var/lib/vnet-tune'
STATE_FILE="$STATE_DIR/state.env"
SNAPSHOT="$STATE_DIR/snapshot.sysctl"
LAST_APPLY="$STATE_DIR/last-apply.log"

PROFILE="${TUNE_PROFILE:-auto}"
ROLE="${TUNE_ROLE:-proxy}"
MODE='apply'
DRY_RUN=0
RESTART=0
SWAP=0
NO_METRICS_SAVE=0
ECN=0
LOWLAT=0
FORCE=0

# 运行期计算值
MEM_MB=2048
CORES=1
VIRT='none'
SOCK_BUF_MAX=33554432
SOMAXCONN=65535
CONNTRACK_MAX=262144
FILE_MAX=1048576
NR_OPEN=2097152
NETDEV_MAX_BACKLOG=32768
NETDEV_BUDGET=300
SYN_BACKLOG=16384
TCP_AUTOCORKING=0
IP_FORWARD=0
SWAPPINESS=''
SWAP_CREATED=0
BBR=0
BBR_ALREADY=0
QD=0

RED=31m
GREEN=32m
YELLOW=33m
BLUE=36m
colorEcho() { echo -e "\033[${1}${@:2}\033[0m" 1>&2; }

die() {
  colorEcho ${RED} "$*"
  exit 2
}

usage() {
  cat - 1>&2 <<EOF
VNet 节点机系统调优（只写本脚本自己的配置，可 --rollback）

用法：
  bash tune.sh [--profile auto|container|small|standard|large] [--role proxy|web|forward]
  bash tune.sh --status
  bash tune.sh --dry-run [--profile ...] [--role ...]
  bash tune.sh --rollback

默认值：
  --profile auto   按内存/核数/虚拟化自动选档；container 只写可写项，不碰内核/队列
  --role proxy     VNet 代理节点默认；web 开启合包；forward 才开 ip_forward 并放大 conntrack

可选：
  -r, --restart        写完后重启 vnet，让 LimitNOFILE 立刻生效（会断当前连接）
  --swap               小内存 KVM 且无 swap 时创建 1GB /swapfile（默认不做）
  --no-metrics-save    写 tcp_no_metrics_save=1（目的地分散的代理可试）
  --ecn                写 tcp_ecn=1 + tcp_ecn_fallback=1（线路干净时再试）
  --lowlat             写 tcp_notsent_lowat=16384（低延迟优先，可能压吞吐）
  --force              发现其它调优文件时不再提示
  -h, --help           本帮助
EOF
}

detect_virt() {
  local v=''
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    v=$(systemd-detect-virt 2>/dev/null || true)
  fi
  if [[ -z "$v" || "$v" == 'none' ]]; then
    if [[ -f /proc/user_beancounters ]]; then
      v='openvz'
    elif grep -qaE '(lxc|docker|containerd|podman)' /proc/1/cgroup 2>/dev/null; then
      v='container'
    fi
  fi
  printf '%s\n' "${v:-none}"
}

is_container_virt() {
  case "$1" in
  openvz | lxc | lxc-libvirt | docker | podman | rkt | wsl | systemd-nspawn) return 0 ;;
  *) return 1 ;;
  esac
}

detect_all() {
  MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [[ "$MEM_MB" =~ ^[0-9]+$ ]] && ((MEM_MB > 0)) || MEM_MB=2048

  CORES=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null)
  [[ "$CORES" =~ ^[0-9]+$ ]] && ((CORES > 0)) || CORES=1

  VIRT=$(detect_virt)
}

resolve_profile() {
  [[ "$PROFILE" == 'auto' ]] || return 0
  if is_container_virt "$VIRT"; then
    PROFILE='container'
  elif ((MEM_MB < 2048)); then
    PROFILE='small'
  elif ((MEM_MB < 8192)); then
    PROFILE='standard'
  else
    PROFILE='large'
  fi
}

profile_values() {
  case "$PROFILE" in
  small)
    SOCK_BUF_MAX=16777216
    SOMAXCONN=32768
    CONNTRACK_MAX=131072
    FILE_MAX=524288
    ;;
  standard)
    SOCK_BUF_MAX=33554432
    SOMAXCONN=65535
    CONNTRACK_MAX=262144
    FILE_MAX=1048576
    ;;
  large)
    SOCK_BUF_MAX=67108864
    SOMAXCONN=131072
    CONNTRACK_MAX=524288
    FILE_MAX=2097152
    ;;
  container)
    # 共享内核：不写 cc/qdisc/conntrack；socket/backlog 尽量写，失败在 apply 后报告
    SOCK_BUF_MAX=16777216
    SOMAXCONN=32768
    CONNTRACK_MAX=0
    FILE_MAX=524288
    ;;
  esac

  [[ "$ROLE" == 'forward' ]] && ((CONNTRACK_MAX > 0)) && CONNTRACK_MAX=$((CONNTRACK_MAX * 2))
  ((CONNTRACK_MAX > 1048576)) && CONNTRACK_MAX=1048576

  NR_OPEN=$((FILE_MAX * 2))
  ((NR_OPEN < 2097152)) && NR_OPEN=2097152

  NETDEV_MAX_BACKLOG=$((10000 * CORES))
  ((NETDEV_MAX_BACKLOG < 32768)) && NETDEV_MAX_BACKLOG=32768
  ((NETDEV_MAX_BACKLOG > 100000)) && NETDEV_MAX_BACKLOG=100000

  NETDEV_BUDGET=$((300 + 20 * CORES))
  ((NETDEV_BUDGET > 2000)) && NETDEV_BUDGET=2000

  SYN_BACKLOG=$((SOMAXCONN / 4))
  ((SYN_BACKLOG < 8192)) && SYN_BACKLOG=8192
  ((SYN_BACKLOG > 65535)) && SYN_BACKLOG=65535

  TCP_AUTOCORKING=0
  [[ "$ROLE" == 'web' ]] && TCP_AUTOCORKING=1
  IP_FORWARD=0
  [[ "$ROLE" == 'forward' ]] && IP_FORWARD=1
}

default_iface() {
  local iface
  iface=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n "$iface" ]] && { printf '%s\n' "$iface"; return 0; }
  ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

qdisc_of() {
  local iface="$1"
  [[ -n "$iface" ]] || return 0
  tc qdisc show dev "$iface" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="qdisc"){print $(i+1); exit}}'
}

state_get() {
  local key="$1"
  [[ -f "$STATE_FILE" ]] || return 0
  sed -n "s/^${key}=//p" "$STATE_FILE" 2>/dev/null | head -n 1
}

check_other_tuning() {
  ((FORCE)) && return 0
  local f base
  for f in /etc/sysctl.d/*.conf; do
    [[ -e "$f" ]] || continue
    base=${f##*/}
    [[ "$base" == '99-vnet-tune.conf' ]] && continue
    if [[ "$base" > '99-vnet-tune.conf' ]]; then
      colorEcho ${YELLOW} "注意：${f} 在 99-vnet-tune.conf 之后加载，可能覆盖本脚本的同名键。"
    elif [[ "$base" == '99-tcpfit.conf' || "$base" == '99-bbr-tune.conf' ]]; then
      colorEcho ${YELLOW} "注意：检测到 ${f}，本脚本会覆盖同名键；确认这是你要的组合。"
    fi
  done
}

write_base_config() {
  {
    echo '# 由 release/tune.sh 生成，删掉这个文件即可还原'
    echo "# profile=${PROFILE} role=${ROLE} virt=${VIRT} generated=$(date -Is 2>/dev/null)"
    cat <<EOF
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 4
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_autocorking = ${TCP_AUTOCORKING}
net.core.netdev_max_backlog = ${NETDEV_MAX_BACKLOG}
net.core.netdev_budget = ${NETDEV_BUDGET}
net.core.somaxconn = ${SOMAXCONN}
net.core.optmem_max = 65536
net.core.rmem_max = ${SOCK_BUF_MAX}
net.core.wmem_max = ${SOCK_BUF_MAX}
net.ipv4.tcp_rmem = 4096 131072 ${SOCK_BUF_MAX}
net.ipv4.tcp_wmem = 4096 65536 ${SOCK_BUF_MAX}
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.ipv4.tcp_max_syn_backlog = ${SYN_BACKLOG}
net.ipv4.ip_local_port_range = 20000 60999
fs.nr_open = ${NR_OPEN}
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.log_martians = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
fs.protected_symlinks = 1
fs.protected_hardlinks = 1
EOF
    ((NO_METRICS_SAVE)) && echo 'net.ipv4.tcp_no_metrics_save = 1'
    ((ECN)) && {
      echo 'net.ipv4.tcp_ecn = 1'
      echo 'net.ipv4.tcp_ecn_fallback = 1'
    }
    ((LOWLAT)) && echo 'net.ipv4.tcp_notsent_lowat = 16384'
    [[ -n "$SWAPPINESS" ]] && echo "vm.swappiness = ${SWAPPINESS}"
    ((IP_FORWARD)) && echo 'net.ipv4.ip_forward = 1'
    if ((CONNTRACK_MAX > 0)); then
      cat <<EOF
net.netfilter.nf_conntrack_max = ${CONNTRACK_MAX}
net.netfilter.nf_conntrack_tcp_timeout_established = 1800
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_udp_timeout = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 120
EOF
    fi
  } >"$CONF"
}

snapshot_add() {
  local key="$1" val
  val=$(sysctl -n "$key" 2>/dev/null) || return 0
  [[ -n "$val" ]] || return 0
  printf '%s\t%s\n' "$key" "$val" >>"$SNAPSHOT"
}

snapshot_values() {
  : >"$SNAPSHOT"
  chmod 600 "$SNAPSHOT" 2>/dev/null
  local key
  while IFS= read -r key; do
    [[ -n "$key" ]] && snapshot_add "$key"
  done < <(sed -n 's/^[[:space:]]*\([a-zA-Z0-9_.]*\)[[:space:]]*=.*/\1/p' "$CONF")
  # cc/qdisc 在 apply_bbr 里单独改，必须在改前记录
  snapshot_add net.ipv4.tcp_congestion_control
  snapshot_add net.core.default_qdisc
}

# nf_conntrack 未加载时，上面的 snapshot 读不到 net.netfilter.*；
# ensure_conntrack 只加载模块/改 hashsize，不改 max/timeout，这时再补一次旧值。
snapshot_conntrack() {
  ((CONNTRACK_MAX > 0)) || return 0
  snapshot_add net.netfilter.nf_conntrack_max
  snapshot_add net.netfilter.nf_conntrack_tcp_timeout_established
  snapshot_add net.netfilter.nf_conntrack_tcp_timeout_time_wait
  snapshot_add net.netfilter.nf_conntrack_udp_timeout
  snapshot_add net.netfilter.nf_conntrack_udp_timeout_stream
}

apply_bbr() {
  BBR=0
  BBR_ALREADY=0
  QD=0
  [[ "$PROFILE" == 'container' ]] && return 0

  local cc
  cc=$(sysctl -qn net.ipv4.tcp_congestion_control 2>/dev/null)
  case "$cc" in
  bbr*)
    BBR_ALREADY=1
    return 0
    ;;
  esac

  if ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    colorEcho ${YELLOW} "这台机的内核改不了拥塞控制（多半是 OpenVZ 共享内核），BBR 两行不写。"
    return 0
  fi
  BBR=1
  modprobe tcp_bbr 2>/dev/null || true
  if sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1; then
    QD=1
  else
    colorEcho ${YELLOW} "BBR 已生效但 fq 挂不上（内核没带或已被别的 qdisc 占住），qdisc 行不写。"
  fi
}

append_accel() {
  if ((BBR)); then
    echo 'net.ipv4.tcp_congestion_control = bbr' >>"$CONF"
    mkdir -p /etc/modules-load.d
    echo tcp_bbr >"$MODLOAD"
  elif ((!BBR_ALREADY)); then
    rm -f "$MODLOAD"
  fi
  ((QD)) && echo 'net.core.default_qdisc = fq' >>"$CONF"
}

ensure_conntrack() {
  if ((CONNTRACK_MAX > 0)); then
    mkdir -p /etc/modules-load.d /etc/modprobe.d
    modprobe nf_conntrack 2>/dev/null || true
    echo nf_conntrack >"$MODLOAD_CONNTRACK"
    echo "options nf_conntrack hashsize=$((CONNTRACK_MAX / 4))" >"$CONNTRACK"
    if [[ -w /sys/module/nf_conntrack/parameters/hashsize ]]; then
      echo $((CONNTRACK_MAX / 4)) >/sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
    fi
  else
    rm -f "$CONNTRACK" "$MODLOAD_CONNTRACK"
  fi
}

apply_sysctl() {
  local err
  err=$(sysctl -e --system 2>&1 >/dev/null || true)
  printf '%s\n' "$err" >"$LAST_APPLY"
  chmod 600 "$LAST_APPLY" 2>/dev/null
  if [[ -n "$err" ]]; then
    colorEcho ${YELLOW} "部分 sysctl 未生效（已记录 ${LAST_APPLY}）："
    printf '%s\n' "$err" | sed -n '1,8p' >&2
  fi
}

apply_qdisc() {
  local iface="$1" cur
  command -v tc >/dev/null 2>&1 || return 0
  [[ -n "$iface" ]] || return 0
  cur=$(qdisc_of "$iface")
  case "$cur" in
  fq | fq_codel | cake) return 0 ;;
  esac
  if ! tc qdisc replace dev "$iface" root fq >/dev/null 2>&1; then
    colorEcho ${YELLOW} "当前网卡 ${iface} 的 qdisc 没换成 fq（原：${cur:-取不到}），重启或手工 tc 处理。"
    return 1
  fi
  # 当前口换了 fq，但 cc 已经是 bbr* 时 append_accel 不会写 qdisc 行；
  # 补一行持久化，避免重启后新 qdisc 又回到 pfifo_fast。
  grep -q '^net\.core\.default_qdisc' "$CONF" 2>/dev/null || echo 'net.core.default_qdisc = fq' >>"$CONF"
}

ensure_swap() {
  SWAPPINESS=''
  ((SWAP)) || return 0

  local swap_mb avail_kb fstype
  swap_mb=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [[ "$swap_mb" =~ ^[0-9]+$ ]] || swap_mb=0
  if ((swap_mb >= 512)); then
    SWAPPINESS=10
    colorEcho ${GREEN} "已有 swap ${swap_mb}MB，不新建；vm.swappiness=10。"
    return 0
  fi
  if ((MEM_MB > 1536)); then
    colorEcho ${BLUE} "内存 ${MEM_MB}MB > 1536MB，不建 swap。"
    return 0
  fi
  if is_container_virt "$VIRT"; then
    colorEcho ${YELLOW} "容器环境（${VIRT}）不建 swap。"
    return 0
  fi
  fstype=$(df -T / 2>/dev/null | awk 'NR==2{print $2}')
  case "$fstype" in
  ext2 | ext3 | ext4 | xfs) ;;
  *)
    colorEcho ${YELLOW} "根文件系统 ${fstype:-未知} 不支持自动建 swap，跳过。"
    return 0
    ;;
  esac
  avail_kb=$(df -Pk / 2>/dev/null | awk 'NR==2{print $4}')
  [[ "$avail_kb" =~ ^[0-9]+$ ]] || avail_kb=0
  if ((avail_kb < 2097152)); then
    colorEcho ${YELLOW} "根分区剩余 $((avail_kb / 1024))MB < 2GB，不建 swap。"
    return 0
  fi
  if [[ -e /swapfile ]]; then
    colorEcho ${YELLOW} "已存在 /swapfile，未自动处理（避免覆盖未知文件）。"
    return 0
  fi

  if ! fallocate -l 1G /swapfile 2>/dev/null; then
    dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none 2>/dev/null || {
      rm -f /swapfile
      colorEcho ${YELLOW} "创建 /swapfile 失败，跳过。"
      return 0
    }
  fi
  chmod 600 /swapfile
  if ! mkswap /swapfile >/dev/null 2>&1 || ! swapon /swapfile >/dev/null 2>&1; then
    rm -f /swapfile
    colorEcho ${YELLOW} "mkswap/swapon 失败，跳过。"
    return 0
  fi
  if [[ -f /etc/fstab ]] && ! grep -q '^/swapfile[[:space:]]' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  fi
  SWAP_CREATED=1
  SWAPPINESS=10
  colorEcho ${GREEN} "已创建 1GB /swapfile 并写入 fstab；vm.swappiness=10。"
}

write_state() {
  local iface="$1" qdisc="$2"
  {
    printf 'PROFILE=%s\n' "$PROFILE"
    printf 'ROLE=%s\n' "$ROLE"
    printf 'VIRT=%s\n' "$VIRT"
    printf 'IFACE=%s\n' "$iface"
    printf 'QDISC_BEFORE=%s\n' "$qdisc"
    printf 'SWAP_CREATED=%s\n' "${SWAP_CREATED:-0}"
    printf 'APPLIED_AT=%s\n' "$(date -Is 2>/dev/null)"
  } >"$STATE_FILE"
  chmod 600 "$STATE_FILE" 2>/dev/null
}

print_summary() {
  colorEcho ${BLUE} "调优完成：profile=${PROFILE} role=${ROLE} virt=${VIRT} mem=${MEM_MB}MB cores=${CORES}"
  colorEcho ${BLUE} "  buffer=${SOCK_BUF_MAX} somaxconn=${SOMAXCONN} conntrack=${CONNTRACK_MAX:-跳过} fd=${FILE_MAX}"
  colorEcho ${BLUE} "  配置文件：${CONF}"
  colorEcho ${BLUE} "  一键还原：bash tune.sh --rollback"
  if ((RESTART)); then
    colorEcho ${GREEN} "  已按 -r 重启 vnet，fd 上限已生效。"
  else
    colorEcho ${YELLOW} "  fd 上限要重启 vnet 才回到新值：systemctl restart vnet"
  fi
}

do_dry_run() {
  detect_all
  resolve_profile
  profile_values

  local iface cc cur_qdisc bbr_plan qdisc_plan files
  iface=$(default_iface)
  cur_qdisc=$(qdisc_of "$iface")
  cc=$(sysctl -qn net.ipv4.tcp_congestion_control 2>/dev/null)
  if [[ "$PROFILE" == 'container' ]]; then
    bbr_plan='跳过（容器共享内核）'
    qdisc_plan='跳过（容器共享内核）'
    files="${CONF}、${DROPIN}（不写 bbr/conntrack）"
  else
    if [[ "$cc" == bbr* ]]; then
      bbr_plan="保持 ${cc}"
    elif [[ -d /sys/module/tcp_bbr ]] || modinfo tcp_bbr >/dev/null 2>&1; then
      bbr_plan='尝试切 bbr + fq'
    else
      bbr_plan='跳过（内核无 tcp_bbr）'
    fi
    qdisc_plan="当前 ${cur_qdisc:-取不到} -> fq（仅非 fq/fq_codel/cake）"
    files="${CONF}、${MODLOAD}、${MODLOAD_CONNTRACK}、${CONNTRACK}、${DROPIN}"
  fi

  echo "profile=${PROFILE} role=${ROLE} virt=${VIRT} mem=${MEM_MB}MB cores=${CORES} iface=${iface:-取不到}"
  echo "buffer=${SOCK_BUF_MAX} somaxconn=${SOMAXCONN} conntrack=${CONNTRACK_MAX:-跳过} fd=${FILE_MAX} nr_open=${NR_OPEN}"
  echo "autocorking=${TCP_AUTOCORKING} ip_forward=${IP_FORWARD} netdev_backlog=${NETDEV_MAX_BACKLOG} budget=${NETDEV_BUDGET}"
  echo "bbr=${bbr_plan} qdisc=${qdisc_plan}"
  if ((SWAP)); then
    echo "swap=按 --swap 条件判断（仅小内存 KVM、无 swap、根分区 ≥2GB、ext4/xfs）"
  else
    echo "swap=不动"
  fi
  echo "写入：${files}"
  echo "（dry-run 未写任何文件）"
}

do_status() {
  local profile role virt iface cc qd cur_qdisc ts rmem wmem somaxconn nr ct_count ct_max pct
  local pid fd lim
  profile=$(state_get PROFILE)
  role=$(state_get ROLE)
  virt=$(state_get VIRT)
  iface=$(state_get IFACE)
  [[ -n "$iface" ]] || iface=$(default_iface)

  echo "记录：profile=${profile:-未记录} role=${role:-未记录} virt=${virt:-未记录} iface=${iface:-取不到}"
  if ! command -v sysctl >/dev/null 2>&1; then
    echo "sysctl 不可用，无法读取内核参数。"
    return 0
  fi

  cc=$(sysctl -qn net.ipv4.tcp_congestion_control 2>/dev/null)
  qd=$(sysctl -qn net.core.default_qdisc 2>/dev/null)
  cur_qdisc=$(qdisc_of "$iface")
  ts=$(sysctl -qn net.ipv4.tcp_timestamps 2>/dev/null)
  rmem=$(sysctl -qn net.ipv4.tcp_rmem 2>/dev/null)
  wmem=$(sysctl -qn net.ipv4.tcp_wmem 2>/dev/null)
  somaxconn=$(sysctl -qn net.core.somaxconn 2>/dev/null)
  nr=$(sysctl -qn fs.nr_open 2>/dev/null)

  echo "拥塞：cc=${cc:-取不到} qdisc(sysctl)=${qd:-取不到} qdisc(实际)=${cur_qdisc:-取不到}"
  echo "缓冲：tcp_rmem=${rmem:-取不到} tcp_wmem=${wmem:-取不到} somaxconn=${somaxconn:-取不到} nr_open=${nr:-取不到}"

  if [[ -r /proc/sys/net/netfilter/nf_conntrack_count && -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then
    ct_count=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
    ct_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
    [[ "$ct_count" =~ ^[0-9]+$ ]] || ct_count=0
    if [[ "$ct_max" =~ ^[0-9]+$ ]] && ((ct_max > 0)); then
      pct=$((ct_count * 100 / ct_max))
      echo "conntrack：${ct_count}/${ct_max}（${pct}%）"
      ((pct >= 80)) && echo "警告：conntrack 已用 ${pct}%，接近上限会丢新连接。"
    fi
  else
    echo "conntrack：未加载"
  fi

  pid=$(systemctl show -p MainPID --value vnet 2>/dev/null)
  lim=$(systemctl show vnet -p LimitNOFILE --value 2>/dev/null)
  if [[ "$pid" =~ ^[0-9]+$ ]] && ((pid > 0)); then
    fd=$(awk '/Max open files/{print $4"/"$5}' "/proc/${pid}/limits" 2>/dev/null)
    echo "fd：vnet 实际=${fd:-取不到} 配置=${lim:-取不到}"
    [[ -n "$fd" && -n "$lim" && "${fd%%/*}" != "$lim" ]] && echo "警告：进程 fd 上限与 unit 配置不一致，需重启 vnet。"
  else
    echo "fd：vnet 未运行（配置=${lim:-取不到}）"
  fi

  [[ "$ts" == '0' ]] && echo "警告：tcp_timestamps=0，tcp_tw_reuse 不生效（查 /etc/sysctl.d 里是谁关的）。"
  [[ -n "$cc" && "$cc" != bbr* ]] && echo "警告：当前拥塞控制不是 bbr（${cc}）。"
  [[ -n "$qd" && -n "$cur_qdisc" && "$qd" != "$cur_qdisc" ]] && echo "警告：default_qdisc=${qd} 与网卡实际 ${cur_qdisc} 不一致，重启网卡或 tc replace 后才生效。"

  if [[ -s "$LAST_APPLY" ]]; then
    echo "上次 apply 有未生效项（${LAST_APPLY}）："
    sed -n '1,6p' "$LAST_APPLY"
  fi
}

do_rollback() {
  local iface qdisc swap_created
  iface=$(state_get IFACE)
  qdisc=$(state_get QDISC_BEFORE)
  swap_created=$(state_get SWAP_CREATED)

  rm -f "$CONF" "$MODLOAD" "$MODLOAD_CONNTRACK" "$CONNTRACK" "$DROPIN"
  rmdir /etc/systemd/system/vnet.service.d 2>/dev/null || true
  systemctl daemon-reload 2>/dev/null || true
  sysctl --system >/dev/null 2>&1 || true

  if [[ -f "$SNAPSHOT" ]]; then
    while IFS=$'\t' read -r k v; do
      [[ -n "$k" ]] || continue
      sysctl -w "$k=$v" >/dev/null 2>&1 || true
    done <"$SNAPSHOT"
  fi

  if [[ -n "$iface" && -n "$qdisc" && "$qdisc" != 'noqueue' ]] && command -v tc >/dev/null 2>&1; then
    tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1 || true
  fi

  rm -f "$STATE_FILE" "$SNAPSHOT" "$LAST_APPLY"
  colorEcho ${GREEN} "已删除本脚本写的配置并重新加载；快照值已尽量恢复。"
  [[ "$swap_created" == '1' ]] && colorEcho ${YELLOW} "swap 未自动删除：要退就 swapoff /swapfile、删 /etc/fstab 的 /swapfile 行、rm /swapfile。"
  colorEcho ${YELLOW} "文件描述符上限要重启 vnet 才回到原值：systemctl restart vnet"
}

do_apply() {
  detect_all
  resolve_profile
  profile_values
  check_other_tuning

  if ((DRY_RUN)); then
    do_dry_run
    return 0
  fi

  if ! command -v sysctl >/dev/null 2>&1; then
    colorEcho ${RED} "没有 sysctl，本脚本只在 Linux 上运行。"
    return 1
  fi

  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null

  ensure_swap

  local iface qdisc_before
  iface=$(default_iface)
  qdisc_before=$(qdisc_of "$iface")

  if ! write_base_config; then
    colorEcho ${RED} "写不了 ${CONF}：不动系统参数。"
    return 1
  fi
  snapshot_values
  apply_bbr
  append_accel
  ensure_conntrack
  snapshot_conntrack
  [[ "$PROFILE" == 'container' ]] || apply_qdisc "$iface"
  apply_sysctl
  write_state "$iface" "$qdisc_before"
  if ((RESTART)); then
    if systemctl restart vnet 2>/dev/null; then
      colorEcho ${GREEN} "已重启 vnet。"
    else
      colorEcho ${YELLOW} "重启 vnet 失败，fd 上限仍要手工 systemctl restart vnet。"
      RESTART=0
    fi
  fi
  print_summary
  return 0
}

parse_args() {
  while (($#)); do
    case "$1" in
    --profile)
      [[ -n "${2:-}" ]] || die "--profile 需要值：auto|container|small|standard|large"
      PROFILE="$2"
      shift 2
      ;;
    --profile=*)
      PROFILE="${1#*=}"
      shift
      ;;
    --role)
      [[ -n "${2:-}" ]] || die "--role 需要值：proxy|web|forward"
      ROLE="$2"
      shift 2
      ;;
    --role=*)
      ROLE="${1#*=}"
      shift
      ;;
    --status) MODE='status'; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --rollback) MODE='rollback'; shift ;;
    -r | --restart) RESTART=1; shift ;;
    --swap) SWAP=1; shift ;;
    --no-metrics-save) NO_METRICS_SAVE=1; shift ;;
    --ecn) ECN=1; shift ;;
    --lowlat) LOWLAT=1; shift ;;
    --force) FORCE=1; shift ;;
    -h | --help) MODE='help'; shift ;;
    *)
      colorEcho ${YELLOW} "忽略认不出的参数：$1"
      shift
      ;;
    esac
  done

  case "$PROFILE" in
  auto | container | small | standard | large) ;;
  *) die "--profile 只支持 auto|container|small|standard|large（当前：${PROFILE}）" ;;
  esac
  case "$ROLE" in
  proxy | web | forward) ;;
  *) die "--role 只支持 proxy|web|forward（当前：${ROLE}）" ;;
  esac
}

main() {
  parse_args "$@"

  [[ "$MODE" == 'help' ]] && { usage; return 0; }
  [[ "$MODE" == 'status' ]] && { do_status; return 0; }
  if [[ "$MODE" == 'rollback' ]]; then
    if [[ ${EUID} -ne 0 ]]; then
      colorEcho ${YELLOW} "不是 root，--rollback 什么都没改。"
      return 0
    fi
    do_rollback
    return 0
  fi

  # dry-run 只读，非 root 也允许
  if ((DRY_RUN)); then
    do_apply
    return 0
  fi

  if [[ ${EUID} -ne 0 ]]; then
    colorEcho ${YELLOW} "不是 root，这次什么都没改（写 sysctl、modprobe.d 与 unit 都要 root）。"
    return 0
  fi

  do_apply
}

# 被源进做纯函数测试时不跑 main；直接执行与 curl|bash -s 都要跑。
if [[ -z "${BASH_SOURCE[0]}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
