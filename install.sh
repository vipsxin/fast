#!/usr/bin/env bash
# fast-script : VPS 自定义选择安装脚本
# 支持: Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Fedora

# ====== 按需修改 ======
RAW_URL="https://raw.githubusercontent.com/vipsxin/fast/main/install.sh"
SHORTCUT="/usr/local/bin/fast"
SSH_MAXRETRY=5       # 失败几次封禁
SSH_FINDTIME="10m"   # 统计时间窗口
SSH_BANTIME="10d"     # 封禁时长
# ======================

MARK="fast-script"
SINGBOX_URL="https://raw.githubusercontent.com/sindricn/s-singbox/main/install.sh"
SB_YG_URL="https://raw.githubusercontent.com/yonggekkk/sing-box-yg/main/sb.sh"
# 宝塔: 此地址不是官方域名，官方安装命令见 https://www.bt.cn
BT_URL="https://install.baota.sbs/install/install_6.0.sh"
CADDY_URL="https://raw.githubusercontent.com/vipsxin/caddy/main/install.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${CYAN}[信息]${NC} $*"; }
ok()   { echo -e "${GREEN}[完成]${NC} $*"; }
warn() { echo -e "${YELLOW}[注意]${NC} $*"; }
err()  { echo -e "${RED}[错误]${NC} $*"; }

ask()     { read -rp "$1" REPLY || exit 0; }
pause()   { echo; ask "按回车返回..."; }
confirm() { ask "$1 [y/N]: "; [[ $REPLY =~ ^[Yy]$ ]]; }
has()     { command -v "$1" >/dev/null 2>&1; }

[[ $EUID -eq 0 ]] || { err "请用 root 运行 (先执行 sudo -i)"; exit 1; }

if   has apt-get; then PM=apt
elif has dnf;     then PM=dnf
elif has yum;     then PM=yum
else err "不支持的系统 (需要 apt / dnf / yum)"; exit 1
fi

pkg_install() {
  if [[ $PM == apt ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  else
    $PM install -y "$@"
  fi
}

# ---------- 快捷命令 ----------
install_shortcut() {
  local src="${BASH_SOURCE[0]}" other tmp
  [[ $src == "$SHORTCUT" ]] && return

  # 避免覆盖系统里已有的同名命令
  other=$(command -v fast 2>/dev/null)
  if [[ -n $other && $other != "$SHORTCUT" ]]; then
    warn "已存在同名命令 $other，未创建快捷方式 (可修改脚本里的 SHORTCUT)"
    return
  fi
  if [[ -e $SHORTCUT ]] && ! grep -qE "$MARK|go-script" "$SHORTCUT" 2>/dev/null; then
    warn "$SHORTCUT 已被其他程序占用，未覆盖"
    return
  fi

  tmp=$(mktemp) || return
  if [[ -f $src ]]; then
    cat "$src" > "$tmp"
  else
    curl -fsSL "$RAW_URL" -o "$tmp"
  fi
  if [[ -s $tmp ]] && bash -n "$tmp"; then
    install -m 755 "$tmp" "$SHORTCUT" && ok "以后输入 fast 即可打开菜单"
  else
    warn "快捷方式创建失败，请检查 RAW_URL: $RAW_URL"
  fi
  rm -f "$tmp"
}

update_script() {
  local tmp
  if [[ -e $SHORTCUT ]] && ! grep -qE "$MARK|go-script" "$SHORTCUT"; then
    err "$SHORTCUT 是其他程序，已取消更新"; return
  fi
  tmp=$(mktemp) || return
  if curl -fsSL "$RAW_URL" -o "$tmp" && grep -q "$MARK" "$tmp" && bash -n "$tmp"; then
    install -m 755 "$tmp" "$SHORTCUT"
    rm -f "$tmp"
    ok "更新成功，正在重新启动"
    exec "$SHORTCUT"
  fi
  rm -f "$tmp"
  err "更新失败，请检查 RAW_URL 和网络"
}

# ---------- 1. 系统更新 ----------
update_system() {
  local deps=(curl wget git unzip tar jq openssl ca-certificates)
  info "更新系统和依赖包..."
  if [[ $PM == apt ]]; then
    apt-get update &&
    DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::="--force-confold" upgrade &&
    pkg_install "${deps[@]}"
  else
    $PM -y upgrade && pkg_install "${deps[@]}"
  fi && ok "系统更新完成" || err "更新失败，请查看上面的报错"
}

# ---------- 2. Swap ----------
create_swap() {
  local size free old=0
  info "当前内存和 Swap:"
  free -h
  if has systemd-detect-virt && systemd-detect-virt -cq; then
    warn "容器型 VPS (LXC/OpenVZ) 通常不允许创建 Swap"
    confirm "仍要尝试?" || return
  fi
  ask "选择大小: 1) 1G  2) 2G  0) 取消: "
  case $REPLY in
    1) size=1024 ;;
    2) size=2048 ;;
    *) return ;;
  esac

  [[ -f /swapfile ]] && old=$(( $(stat -c %s /swapfile) / 1048576 ))
  free=$(df -Pm / | awk 'NR==2{print $4}')
  if (( free + old < size + 500 )); then
    err "磁盘空间不足 (需要保留至少 500MB 余量)"
    return
  fi

  if [[ -e /swapfile ]]; then
    confirm "/swapfile 已存在，删除并重建?" || return
    if swapon --noheadings --show=NAME | grep -qx /swapfile; then
      swapoff /swapfile || { err "关闭旧 Swap 失败 (可能内存不足)"; return; }
    fi
    rm -f /swapfile
  elif [[ -n $(swapon --noheadings --show=NAME 2>/dev/null) ]]; then
    confirm "系统已有其他 Swap，仍要再添加?" || return
  fi

  info "正在创建，请稍等..."
  if (umask 077; dd if=/dev/zero of=/swapfile bs=1M count="$size" status=progress) &&
     mkswap /swapfile && swapon /swapfile; then
    grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    ok "Swap 创建完成"
    free -h
  else
    rm -f /swapfile
    sed -i '\#^/swapfile[[:space:]]#d' /etc/fstab
    err "Swap 创建失败 (这台机器可能不支持)"
  fi
}

# ---------- 3. UFW ----------
ssh_ports() {
  {
    # 当前 SSH 连接实际使用的服务器端口
    [[ -n $SSH_CONNECTION ]] && awk '{print $4}' <<< "$SSH_CONNECTION"
    has sshd && sshd -T 2>/dev/null | awk '$1=="port"{print $2}'
    ss -tlnpH 2>/dev/null | awk '/"(sshd|dropbear)"/{n=split($4,a,":"); print a[n]}'
  } | sort -un
}

ufw_active() { has ufw && LC_ALL=C ufw status | grep -q "Status: active"; }
need_ufw()   { has ufw || { err "请先安装 UFW"; return 1; }; }

valid_port() {
  [[ $1 =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]] || return 1
  local a=$((10#${BASH_REMATCH[1]})) b=${BASH_REMATCH[3]}
  (( a >= 1 && a <= 65535 )) || return 1
  if [[ -n $b ]]; then
    (( 10#$b > a && 10#$b <= 65535 )) || return 1
    [[ -n ${BASH_REMATCH[5]} ]] || return 1   # 端口范围必须带协议
  fi
}

allow_ports() {
  local p
  for p in "$@"; do
    if valid_port "$p"; then ufw allow "$p"; else err "端口格式错误: $p"; fi
  done
}

allow_ssh() {
  local ports p
  ports=$(ssh_ports)
  if [[ -z $ports ]]; then
    ask "未检测到 SSH 端口，请手动输入: "
    ports=$REPLY
  fi
  for p in $ports; do
    valid_port "$p" && ufw allow "$p/tcp" || return 1
    info "已放行 SSH 端口 $p"
  done
  [[ -n $ports ]]
}

ufw_install() {
  if ! has ufw; then
    if [[ $PM == apt ]]; then
      apt-get update && pkg_install ufw
    else
      pkg_install epel-release
      pkg_install ufw
    fi
  fi
  has ufw || { err "UFW 安装失败"; return; }

  ufw default deny incoming
  ufw default allow outgoing
  allow_ssh || { err "SSH 端口放行失败，为防止失联，请勿启用 UFW"; return; }

  ask "还要放行哪些端口? (如 80/tcp 443，空格分隔，回车跳过): "
  local extra
  read -ra extra <<< "$REPLY"
  allow_ports "${extra[@]}"
  ok "安装和基础规则配置完成，请继续执行「启动/重载」"
}

ufw_show() {
  need_ufw || return
  LC_ALL=C ufw status numbered
  if ! ufw_active; then
    info "UFW 未启用，已添加的规则如下:"
    ufw show added
  fi
  echo
  info "当前系统监听中的端口:"
  ss -tulnp 2>/dev/null
}

ufw_add() {
  need_ufw || return
  local list
  ask "输入要放行的端口 (如 8080、443/tcp、20000:30000/udp): "
  read -ra list <<< "$REPLY"
  allow_ports "${list[@]}"
}

ufw_del() {
  need_ufw || return
  ufw_active || { warn "请先启用 UFW，才能按编号删除"; return; }
  LC_ALL=C ufw status numbered
  ask "输入要删除的规则编号 (回车取消): "
  local num=$REPLY line p
  [[ $num =~ ^[0-9]+$ ]] || return
  line=$(LC_ALL=C ufw status numbered | grep -E "^\[ *${num}\]")
  [[ -n $line ]] || { err "编号不存在"; return; }
  for p in $(ssh_ports); do
    if grep -Eq "\] +(${p}(/tcp)?|OpenSSH)( |$)" <<< "$line"; then
      warn "这条是 SSH 规则，删除后可能无法连接服务器!"
      confirm "仍要删除?" || return
      break
    fi
  done
  ufw --force delete "$num"
}

ufw_start() {
  need_ufw || return
  allow_ssh || { err "SSH 端口放行失败，已中止"; return; }
  if has firewall-cmd && systemctl is-active --quiet firewalld; then
    confirm "检测到 firewalld 正在运行，需停用后才能用 UFW，继续?" || return
    systemctl disable --now firewalld
  fi
  if ufw --force enable && ufw reload; then
    systemctl enable ufw >/dev/null 2>&1
    ok "UFW 已启动并重载"
    LC_ALL=C ufw status
  else
    err "启动失败 (部分 LXC/OpenVZ 小鸡不支持 iptables)"
  fi
}

ufw_menu() {
  while true; do
    clear
    echo -e "${CYAN}====== UFW 防火墙 ======${NC}"
    echo "1. 安装 UFW"
    echo "2. 查看端口"
    echo "3. 放行端口"
    echo "4. 删除规则"
    echo "5. 启动/重载"
    echo "6. 停用 UFW"
    echo "0. 返回"
    ask "请选择: "
    case $REPLY in
      1) ufw_install ;;
      2) ufw_show ;;
      3) ufw_add ;;
      4) ufw_del ;;
      5) ufw_start ;;
      6) need_ufw && ufw disable ;;
      0) return ;;
      *) err "无效选项" ;;
    esac
    pause
  done
}

# ---------- 4. Fail2ban ----------
install_fail2ban() {
  info "安装 Fail2ban..."
  if [[ $PM == apt ]]; then
    apt-get update && pkg_install fail2ban python3-systemd
  else
    [[ $(. /etc/os-release; echo "$ID") == fedora ]] || pkg_install epel-release
    pkg_install fail2ban
  fi
  has fail2ban-client || { err "Fail2ban 安装失败"; return; }

  local ports myip conf=/etc/fail2ban/jail.d/zz-fast.local
  ports=$(ssh_ports | paste -sd, -)
  ports=${ports:-ssh}

  myip=${SSH_CONNECTION%% *}
  if [[ -n $myip ]]; then
    confirm "把你当前的 IP ($myip) 加入白名单?" || myip=""
  fi

  rm -f /etc/fail2ban/jail.d/zz-go.local   # 清理旧版配置
  {
    echo "# 由 $MARK 生成"
    echo "[sshd]"
    echo "enabled  = true"
    echo "port     = $ports"
    echo "maxretry = $SSH_MAXRETRY"
    echo "findtime = $SSH_FINDTIME"
    echo "bantime  = $SSH_BANTIME"
    echo "ignoreip = 127.0.0.1/8 ::1 $myip"
    has journalctl && echo "backend  = systemd"
    ufw_active && echo "banaction = ufw"
  } > "$conf"

  fail2ban-client -t || { err "配置检查失败: $conf"; return; }
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
  sleep 3
  if fail2ban-client status sshd; then
    ok "Fail2ban 已启动 (SSH 端口: $ports)"
  else
    err "启动异常，请查看: journalctl -u fail2ban -n 50"
  fi
  ufw_active || warn "UFW 未启用；启用后重新执行本项，封禁规则才会走 UFW"
}

# ---------- 5. s-singbox ----------
install_singbox() {
  if has sing-box; then
    warn "本机已有 sing-box，安装/更换内核可能影响现有节点配置，建议先备份"
    confirm "继续安装 s-singbox?" || return
  fi
  has curl || pkg_install curl
  bash <(curl -fsSL "$SINGBOX_URL") && ok "安装完成，输入 s-singbox 进入管理菜单" || err "安装失败"
}

# ---------- 6-8. 其他安装脚本 ----------
# 下载到临时目录再执行，避免覆盖当前目录里的 install.sh
run_remote() {
  local dir rc
  has curl || pkg_install curl
  dir=$(mktemp -d) || return 1
  if curl -fsSL "$1" -o "$dir/setup.sh"; then
    ( cd "$dir" && bash setup.sh )
    rc=$?
  else
    err "下载失败: $1"
    rc=1
  fi
  rm -rf "$dir"
  return $rc
}

install_sb_yg() {
  warn "安装中问「是否开放端口，关闭防火墙」时请选 2，默认回车会停用 UFW 并清空 iptables"
  if has sing-box; then
    warn "本机已有 sing-box，继续安装可能影响现有节点"
  fi
  confirm "继续安装 sing-box-yg?" || return
  run_remote "$SB_YG_URL" || err "脚本执行失败"
}

install_bt() {
  warn "宝塔脚本来源: $BT_URL"
  warn "这不是宝塔官方域名，脚本以 root 运行，请确认你信任它"
  has caddy && warn "本机已装 Caddy，宝塔的 Web 服务可能和它抢占 80/443 端口"
  confirm "继续安装?" || return
  run_remote "$BT_URL" || err "脚本执行失败"
}

install_caddy() {
  info "适用于全新的 Debian 12 / Ubuntu 22.04+，需要提前把域名解析到本机"
  [[ -d /www/server/panel ]] && warn "本机已装宝塔，80/443 端口可能冲突"
  confirm "继续安装 Caddy?" || return
  run_remote "$CADDY_URL" || err "脚本执行失败"
}

# ---------- 主菜单 ----------
install_shortcut
# 首次运行时暂停，避免快捷方式的提示被清屏盖掉
[[ ${BASH_SOURCE[0]} == "$SHORTCUT" ]] || ask "按回车进入菜单..."

while true; do
  clear
  echo -e "${CYAN}======== fast 一键脚本 ========${NC}"
  echo "1. 更新系统和依赖包"
  echo "2. 创建 Swap (1G/2G)"
  echo "3. UFW 防火墙 (安装/端口/启动)"
  echo "4. 安装自定义 Fail2ban"
  echo "5. 一键安装 s-singbox"
  echo "6. 一键安装 sing-box-yg"
  echo "7. 一键安装宝塔面板"
  echo "8. 一键安装 Caddy"
  echo "u. 更新本脚本"
  echo "0. 退出"
  ask "请选择: "
  case $REPLY in
    1) update_system; pause ;;
    2) create_swap; pause ;;
    3) ufw_menu ;;
    4) install_fail2ban; pause ;;
    5) install_singbox; pause ;;
    6) install_sb_yg; pause ;;
    7) install_bt; pause ;;
    8) install_caddy; pause ;;
    u|U) update_script; pause ;;
    0) exit 0 ;;
    *) err "无效选项"; sleep 1 ;;
  esac
done
