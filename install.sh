#!/usr/bin/env bash
# fast-script V2.0 - VPS 管理菜单
# 优先支持 Debian 12 / Ubuntu；保留第三方宝塔安装入口（用户已验证）
# 日志保留最近 7 天；旧日志自动清理。
# 不启用 errexit：菜单中需要捕获第三方安装器/服务命令的失败状态
set -Euo pipefail
IFS=$'\n\t'

VERSION="2.0"
MARK="fast-script-v2"
RAW_URL="https://raw.githubusercontent.com/vipsxin/fast/main/install.sh"
SHORTCUT="/usr/local/bin/fast"

SSH_MAXRETRY=5
SSH_FINDTIME="10m"
SSH_BANTIME="10h"
SSH_BANTIME_FACTOR=2
SSH_BANTIME_MAX="30d"

SINGBOX_URL="https://raw.githubusercontent.com/sindricn/s-singbox/main/install.sh"
SB_YG_URL="https://raw.githubusercontent.com/yonggekkk/sing-box-yg/main/sb.sh"
# 按用户要求保留已验证可用的第三方宝塔安装地址，不擅自替换
BT_URL="https://install.baota.sbs/install/install_6.0.sh"
CADDY_URL="https://raw.githubusercontent.com/vipsxin/caddy/main/install.sh"

LOG_DIR="/var/log/fast"
LOG_FILE="$LOG_DIR/fast-$(date +%F).log"
BACKUP_DIR="/var/backups/fast"
mkdir -p "$LOG_DIR" "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"
# 日志文件名按日期；删除 7 天前的日志
find "$LOG_DIR" -maxdepth 1 -type f -name 'fast-*.log' -mtime +6 -delete 2>/dev/null || true
exec > >(tee -a "$LOG_FILE") 2>&1

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info(){ echo -e "${CYAN}[信息]${NC} $*"; }
ok(){ echo -e "${GREEN}[完成]${NC} $*"; }
warn(){ echo -e "${YELLOW}[注意]${NC} $*"; }
err(){ echo -e "${RED}[错误]${NC} $*"; }
ask(){ read -r -p "$1" REPLY || return 1; }
pause(){ echo; ask "按回车返回..." || true; }
confirm(){ ask "$1 [y/N]: " || return 1; [[ "$REPLY" =~ ^[Yy]$ ]]; }
has(){ command -v "$1" >/dev/null 2>&1; }

[[ $EUID -eq 0 ]] || { err "请使用 root 运行：sudo -i"; exit 1; }
[[ -r /etc/os-release ]] || { err "无法识别系统版本"; exit 1; }
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_VERSION="${VERSION_ID:-unknown}"

if has apt-get; then PM=apt
elif has dnf; then PM=dnf
elif has yum; then PM=yum
else err "不支持的包管理器"; exit 1
fi

pkg_install(){
  if [[ $PM == apt ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  else
    "$PM" install -y "$@"
  fi
}

need_cmd(){
  local c
  for c in "$@"; do
    has "$c" || { err "缺少命令：$c"; return 1; }
  done
}

backup_file(){
  local f="$1"
  [[ -e "$f" ]] || return 0
  local dest="$BACKUP_DIR/$(basename "$f").$(date +%Y%m%d-%H%M%S).bak"
  cp -a "$f" "$dest" && info "已备份：$f -> $dest"
}

show_env(){
  echo "========== 系统环境 =========="
  echo "系统：${PRETTY_NAME:-$OS_ID $OS_VERSION}"
  echo "架构：$(uname -m)"
  echo "内核：$(uname -r)"
  echo "虚拟化：$(systemd-detect-virt 2>/dev/null || echo unknown)"
  echo "内存/Swap："; free -h
  echo "磁盘："; df -h /
  echo "IPv4：$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
  echo "IPv6：$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
  echo "SSH 端口候选：$(ssh_ports | paste -sd, -)"
  echo "UFW：$(has ufw && ufw status 2>/dev/null | head -1 || echo 未安装)"
  echo "Fail2ban：$(systemctl is-active fail2ban 2>/dev/null || echo 未运行)"
  echo "Sing-box：$(has sing-box && sing-box version 2>/dev/null | head -1 || echo 未安装)"
  echo "日志：$LOG_FILE（保留 7 天）"
  echo "=============================="
}

# 快捷命令
install_shortcut(){
  local src="${BASH_SOURCE[0]}" tmp other
  [[ "$src" == "$SHORTCUT" ]] && return 0
  other=$(command -v fast 2>/dev/null || true)
  if [[ -n "$other" && "$other" != "$SHORTCUT" ]]; then
    warn "检测到其他 fast 命令：$other；不覆盖"
    return 0
  fi
  if [[ -e "$SHORTCUT" ]] && ! grep -qE 'fast-script|fast-script-v2' "$SHORTCUT" 2>/dev/null; then
    warn "$SHORTCUT 已被其他程序占用，不覆盖"
    return 0
  fi
  tmp=$(mktemp) || return 1
  if [[ -f "$src" ]]; then cp "$src" "$tmp"
  elif has curl && curl -fsSL "$RAW_URL" -o "$tmp"; then :
  else rm -f "$tmp"; warn "无法获取脚本源文件，快捷命令未创建"; return 0
  fi
  if [[ -s "$tmp" ]] && bash -n "$tmp"; then
    install -m 755 "$tmp" "$SHORTCUT" && ok "快捷命令已安装：fast"
  else warn "快捷命令脚本语法检查失败"
  fi
  rm -f "$tmp"
}

update_script(){
  local tmp sum
  tmp=$(mktemp) || return 1
  if ! curl -fL --retry 3 --connect-timeout 15 "$RAW_URL" -o "$tmp"; then
    rm -f "$tmp"; err "下载更新失败"; return 1
  fi
  if ! grep -qE 'fast-script-v2|fast-script' "$tmp" || ! bash -n "$tmp"; then
    rm -f "$tmp"; err "更新文件标识或语法检查失败"; return 1
  fi
  backup_file "$SHORTCUT"
  install -m 755 "$tmp" "$SHORTCUT"
  local rc=$?
  rm -f "$tmp"
  [[ $rc -eq 0 ]] || { err "替换脚本失败"; return 1; }
  ok "更新完成，重新启动"
  exec "$SHORTCUT"
}

# 系统更新
update_system(){
  local deps=(curl wget git unzip tar jq openssl ca-certificates sudo)
  info "检查磁盘空间..."
  local avail
  avail=$(df -Pm / | awk 'NR==2{print $4}')
  (( avail >= 500 )) || { err "根分区可用空间不足 500MB"; return 1; }
  info "更新系统和依赖..."
  if [[ $PM == apt ]]; then
    apt-get update || return 1
    DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::="--force-confold" upgrade || return 1
  else
    "$PM" -y upgrade || return 1
  fi
  pkg_install "${deps[@]}" || return 1
  ok "系统更新完成"
  if [[ -f /var/run/reboot-required ]]; then warn "系统提示需要重启"
  elif has needs-restarting && needs-restarting -r >/dev/null 2>&1; then warn "建议重启服务器"
  fi
}

# Swap
create_swap(){
  need_cmd free df swapon swapoff mkswap || return 1
  free -h
  if has systemd-detect-virt && systemd-detect-virt -cq; then
    warn "检测到容器虚拟化环境，可能不允许创建 Swap"
    confirm "仍然尝试？" || return 0
  fi
  ask "Swap 大小：1) 1G  2) 2G  0) 取消： " || return 0
  local size_mb
  case "$REPLY" in 1) size_mb=1024;; 2) size_mb=2048;; *) return 0;; esac
  local fs avail old_active=0 tmp="/swapfile.fast-new"
  fs=$(findmnt -n -o FSTYPE / 2>/dev/null || true)
  if [[ "$fs" == btrfs ]]; then
    warn "根文件系统为 Btrfs，跳过通用 swapfile 创建；请使用 Btrfs 专用流程"
    return 1
  fi
  avail=$(df -Pm / | awk 'NR==2{print $4}')
  (( avail >= size_mb + 500 )) || { err "磁盘空间不足：需要至少 $((size_mb+500))MB 可用空间"; return 1; }
  if [[ -e /swapfile ]]; then
    warn "已存在 /swapfile。为避免删除正在使用的旧 Swap，本版本不直接覆盖。"
    confirm "先备份旧文件并尝试替换？（失败时尽力恢复）" || return 0
    backup_file /swapfile
    if swapon --noheadings --show=NAME 2>/dev/null | grep -Fxq /swapfile; then
      old_active=1
      swapoff /swapfile || { err "旧 Swap 无法关闭，停止操作"; return 1; }
    fi
    mv /swapfile "/swapfile.fast-old.$(date +%s)" || return 1
  fi
  rm -f "$tmp"
  if ! (umask 077; fallocate -l "${size_mb}M" "$tmp" 2>/dev/null || dd if=/dev/zero of="$tmp" bs=1M count="$size_mb" status=progress) ||
     ! chmod 600 "$tmp" || ! mkswap "$tmp" || ! mv "$tmp" /swapfile || ! swapon /swapfile; then
    err "新 Swap 创建失败，尝试恢复旧 Swap"
    rm -f "$tmp" /swapfile
    local old
    old=$(ls -1t /swapfile.fast-old.* 2>/dev/null | head -1 || true)
    if [[ -n "$old" ]]; then mv "$old" /swapfile; [[ $old_active -eq 1 ]] && swapon /swapfile || true; fi
    return 1
  fi
  backup_file /etc/fstab
  touch /etc/fstab
  sed -i '\#^[[:space:]]*/swapfile[[:space:]]#d' /etc/fstab
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
  if ! grep -qE '^[[:space:]]*vm.swappiness=' /etc/sysctl.conf; then
    echo 'vm.swappiness=10' >> /etc/sysctl.conf
  fi
  sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
  ok "Swap 创建完成"
  free -h
}

# UFW
ssh_ports(){
  {
    [[ -n "${SSH_CONNECTION:-}" ]] && awk '{print $4}' <<< "$SSH_CONNECTION"
    if has sshd; then sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; fi
    ss -tlnpH 2>/dev/null | awk '/sshd|dropbear/ {n=split($4,a,":"); print a[n]}'
  } | awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -un
}
ufw_active(){ has ufw && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; }
need_ufw(){ has ufw || { err "UFW 尚未安装"; return 1; }; }
valid_port(){
  [[ "${1:-}" =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]] || return 1
  local a=$((10#${BASH_REMATCH[1]})) b="${BASH_REMATCH[3]:-}" proto="${BASH_REMATCH[5]:-}"
  (( a>=1 && a<=65535 )) || return 1
  if [[ -n "$b" ]]; then
    (( 10#$b>a && 10#$b<=65535 )) || return 1
    [[ -n "$proto" ]] || return 1
  fi
}
allow_ports(){
  local p failed=0
  for p in "$@"; do
    if valid_port "$p"; then ufw allow "$p" || failed=1
    else err "端口格式错误：$p"; failed=1
    fi
  done
  return "$failed"
}
allow_ssh(){
  local ports p
  ports=$(ssh_ports)
  if [[ -z "$ports" ]]; then
    ask "未检测到 SSH 端口，请输入当前 SSH TCP 端口（例如 22）： " || return 1
    ports="$REPLY"
  fi
  for p in $ports; do
    valid_port "$p" || { err "检测到无效 SSH 端口：$p"; return 1; }
    ufw allow "$p/tcp" || return 1
    info "已放行 SSH TCP $p"
  done
}
ufw_install(){
  if ! has ufw; then
    if [[ $PM == apt ]]; then apt-get update && pkg_install ufw || return 1
    else
      if [[ $OS_ID != fedora ]]; then pkg_install epel-release || warn "EPEL 安装失败，继续尝试安装 UFW"; fi
      pkg_install ufw || return 1
    fi
  fi
  need_ufw || return 1
  backup_file /etc/ufw/ufw.conf
  backup_file /etc/default/ufw
  # 先放行 SSH，再设置默认策略；此时不启用防火墙
  allow_ssh || { err "SSH 放行失败，不会启用 UFW"; return 1; }
  ufw default deny incoming || return 1
  ufw default allow outgoing || return 1
  if [[ -f /etc/default/ufw ]]; then
    if grep -q '^IPV6=' /etc/default/ufw; then
      grep -q '^IPV6=yes' /etc/default/ufw || warn "UFW IPv6 当前未启用，请确认是否需要 IPv6 防护"
    fi
  fi
  ask "额外放行端口（空格分隔，例如 80/tcp 443/tcp 8443/tcp 49201:49206/tcp 49201:49206/udp；回车跳过）： " || true
  local extra=()
  read -r -a extra <<< "${REPLY:-}"
  ((${#extra[@]}==0)) || allow_ports "${extra[@]}" || warn "部分端口规则添加失败"
  ok "UFW 已安装并配置规则，但尚未启用"
  warn "请确认云厂商安全组也已放行 SSH 端口，再执行启用"
}
ufw_show(){
  need_ufw || return
  ufw status numbered
  echo; info "监听端口："; ss -tulnp 2>/dev/null || true
  echo; info "UFW IPv6 配置："; grep -E '^IPV6=' /etc/default/ufw 2>/dev/null || true
}
ufw_add(){
  need_ufw || return
  ask "输入端口规则（空格分隔）： " || return
  local list=(); read -r -a list <<< "$REPLY"
  ((${#list[@]})) && allow_ports "${list[@]}"
}
ufw_del(){
  need_ufw || return
  ufw_active || { warn "UFW 未启用"; return; }
  ufw status numbered
  ask "输入要删除的规则编号： " || return
  local num="$REPLY" line p
  [[ "$num" =~ ^[0-9]+$ ]] || return
  line=$(ufw status numbered | grep -E "^\[ *${num}\]" || true)
  [[ -n "$line" ]] || { err "规则编号不存在"; return; }
  for p in $(ssh_ports); do
    if grep -Eq "\] +${p}(/tcp)?([[:space:]]|$)" <<< "$line"; then
      warn "该规则可能是当前 SSH 端口 $p"
      confirm "仍然删除？" || return
    fi
  done
  ufw --force delete "$num"
}
ufw_start(){
  need_ufw || return
  allow_ssh || { err "SSH 规则检查失败，停止启用"; return 1; }
  if has firewall-cmd && systemctl is-active --quiet firewalld; then
    confirm "检测到 firewalld 正在运行，停用它并启用 UFW？" || return
    systemctl disable --now firewalld || return 1
  fi
  warn "启用前请确认云厂商安全组已允许当前 SSH 端口。"
  confirm "现在启用 UFW？" || return
  if ufw --force enable && ufw reload; then
    systemctl enable ufw >/dev/null 2>&1 || true
    ok "UFW 已启用"
    ufw status verbose
  else err "UFW 启用失败，请检查系统防火墙环境"; return 1
  fi
}
ufw_menu(){
  while true; do
    clear
    echo "====== UFW 防火墙 ======"
    echo "1. 安装 UFW 并配置基础规则"
    echo "2. 查看规则和监听端口"
    echo "3. 添加放行端口"
    echo "4. 删除规则"
    echo "5. 启动/重载 UFW"
    echo "6. 停用 UFW"
    echo "0. 返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) ufw_install;; 2) ufw_show;; 3) ufw_add;; 4) ufw_del;;
      5) ufw_start;; 6) need_ufw && ufw disable;; 0) return;;
      *) err "无效选项";;
    esac
    pause
  done
}

# Fail2ban
install_fail2ban(){
  info "安装 Fail2ban..."
  if [[ $PM == apt ]]; then
    apt-get update && pkg_install fail2ban python3-systemd || return 1
  else
    if [[ $OS_ID != fedora ]]; then pkg_install epel-release || warn "EPEL 安装失败"; fi
    pkg_install fail2ban || return 1
  fi
  need_cmd fail2ban-client systemctl || return 1
  local ports conf="/etc/fail2ban/jail.d/zz-fast.local" myip=""
  ports=$(ssh_ports | paste -sd, -)
  if [[ -z "$ports" ]]; then
    warn "未检测到 SSH 监听端口，将使用 ssh 服务名"
    ports="ssh"
  fi
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    myip=$(awk '{print $1}' <<< "$SSH_CONNECTION")
    if ! confirm "将当前连接来源 IP $myip 加入白名单？"; then myip=""; fi
  fi
  mkdir -p /etc/fail2ban/jail.d
  backup_file "$conf"
  cat > "$conf" <<EOF
# Managed by $MARK
[DEFAULT]
bantime = $SSH_BANTIME
findtime = $SSH_FINDTIME
maxretry = $SSH_MAXRETRY
bantime.increment = true
bantime.factor = $SSH_BANTIME_FACTOR
bantime.maxtime = $SSH_BANTIME_MAX
bantime.rndtime = 10m
ignoreip = 127.0.0.1/8 ::1 ${myip}

[sshd]
enabled = true
port = ${ports}
EOF
  if systemctl is-active --quiet systemd-journald 2>/dev/null && has journalctl; then
    echo "backend = systemd" >> "$conf"
  else
    echo "backend = auto" >> "$conf"
  fi
  if ufw_active; then
    echo "banaction = ufw" >> "$conf"
  fi
  fail2ban-client -t || { err "Fail2ban 配置检查失败：$conf"; return 1; }
  systemctl enable fail2ban || return 1
  systemctl restart fail2ban || return 1
  sleep 2
  fail2ban-client status sshd || { err "SSH Jail 未正常运行；查看 journalctl -u fail2ban"; return 1; }
  ok "Fail2ban 已启动：失败 ${SSH_MAXRETRY} 次 / ${SSH_FINDTIME}，初始封禁 ${SSH_BANTIME}，最高 ${SSH_BANTIME_MAX}"
  ufw_active || warn "UFW 当前未启用；Fail2ban 将使用系统默认封禁动作"
}
fail2ban_status(){
  has fail2ban-client || { err "Fail2ban 未安装"; return; }
  fail2ban-client status
  fail2ban-client status sshd 2>/dev/null || true
  systemctl status fail2ban --no-pager -l 2>/dev/null | tail -20 || true
}

# 下载并执行远程脚本
run_remote(){
  local url="$1" label="${2:-远程脚本}" dir rc
  need_cmd curl || return 1
  dir=$(mktemp -d) || return 1
  if ! curl -fL --retry 3 --connect-timeout 15 "$url" -o "$dir/setup.sh"; then
    err "下载失败：$url"; rm -rf "$dir"; return 1
  fi
  if [[ ! -s "$dir/setup.sh" ]] || ! bash -n "$dir/setup.sh"; then
    err "$label 下载文件为空或 Bash 语法检查失败"; rm -rf "$dir"; return 1
  fi
  info "$label 已下载并通过语法检查。注意：语法检查不等于安全审计。"
  if ! confirm "确认以 root 权限执行 $label？"; then rm -rf "$dir"; return 0; fi
  (cd "$dir" && bash setup.sh)
  rc=$?
  rm -rf "$dir"
  return "$rc"
}
install_singbox(){
  if has sing-box; then
    warn "检测到已有 sing-box。建议先备份配置和服务状态。"
    confirm "仍继续安装 s-singbox？" || return
    backup_file /etc/sing-box/config.json
    backup_file /etc/sing-box
  fi
  run_remote "$SINGBOX_URL" "s-singbox 安装脚本" && ok "s-singbox 脚本执行结束" || err "s-singbox 安装脚本执行失败"
}
install_sb_yg(){
  warn "安装器可能提供修改防火墙的选项；请勿选择关闭 UFW 或清空 iptables。"
  if has sing-box; then warn "检测到已有 sing-box，请确认不会覆盖现有节点"; fi
  run_remote "$SB_YG_URL" "sing-box-yg 安装脚本" && ok "sing-box-yg 脚本执行结束" || err "sing-box-yg 安装脚本执行失败"
}
install_bt(){
  warn "宝塔脚本来源：$BT_URL"
  warn "按用户要求保留该第三方地址；请确保信任其发布方。脚本将以 root 权限执行。"
  has caddy && warn "本机已安装 Caddy，可能与宝塔争用 80/443 端口"
  run_remote "$BT_URL" "宝塔面板安装脚本" && ok "宝塔安装脚本执行结束" || err "宝塔安装脚本执行失败"
}
install_caddy(){
  info "适用于 Debian/Ubuntu；建议提前将域名解析到本机"
  [[ -d /www/server/panel ]] && warn "检测到宝塔，可能与 Caddy 争用 80/443"
  run_remote "$CADDY_URL" "Caddy 安装脚本" && ok "Caddy 安装脚本执行结束" || err "Caddy 安装脚本执行失败"
}

main_menu(){
  install_shortcut
  if [[ "${BASH_SOURCE[0]}" != "$SHORTCUT" ]]; then
    ask "按回车进入菜单..." || true
  fi
  while true; do
    clear
    echo -e "${CYAN}======== fast VPS 管理脚本 V${VERSION} ========${NC}"
    echo "1. 更新系统和依赖"
    echo "2. 创建/重建 Swap"
    echo "3. UFW 防火墙管理"
    echo "4. 安装/修复 Fail2ban"
    echo "5. 查看 Fail2ban 状态"
    echo "6. 安装 s-singbox"
    echo "7. 安装 sing-box-yg"
    echo "8. 安装宝塔面板（保留第三方验证地址）"
    echo "9. 安装 Caddy"
    echo "10. 查看系统环境"
    echo "u. 更新 fast 脚本"
    echo "0. 退出"
    ask "请选择： " || exit 0
    case "$REPLY" in
      1) update_system; pause;;
      2) create_swap; pause;;
      3) ufw_menu;;
      4) install_fail2ban; pause;;
      5) fail2ban_status; pause;;
      6) install_singbox; pause;;
      7) install_sb_yg; pause;;
      8) install_bt; pause;;
      9) install_caddy; pause;;
      10) show_env; pause;;
      u|U) update_script; pause;;
      0) exit 0;;
      *) err "无效选项"; sleep 1;;
    esac
  done
}

main_menu
