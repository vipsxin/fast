#!/usr/bin/env bash
# 模块：系统更新与系统工具箱
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

SB_YG_URL="https://raw.githubusercontent.com/vipsxin/sing-box-yg/main/sb.sh"
# 保留已验证可用的第三方宝塔安装地址，不擅自替换
BT_URL="https://install.baota.sbs/install/install_6.0.sh"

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
ssh_ports(){
  local found
  found=$({
    if has sshd; then sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; fi
    ss -tlnpH 2>/dev/null | awk '/sshd|dropbear/ {n=split($4,a,":"); print a[n]}'
  } | awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -un)
  # 检测不到时才用当前连接的端口
  [[ -n "$found" ]] || found=$(awk '{print $4}' <<< "${SSH_CONNECTION:-}")
  [[ -z "$found" ]] || echo "$found"
}
ufw_active(){ has ufw && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; }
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
run_remote(){
  local url="$1" label="${2:-远程脚本}" dir rc
  shift; (( $# )) && shift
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
  (cd "$dir" && bash setup.sh "$@")
  rc=$?
  rm -rf "$dir"
  return "$rc"
}
install_bt(){
  warn "宝塔脚本来源：$BT_URL"
  warn "按用户要求保留该第三方地址；请确保信任其发布方。脚本将以 root 权限执行。"
  has caddy && warn "本机已安装 Caddy，可能与宝塔争用 80/443 端口"
  run_remote "$BT_URL" "宝塔面板安装脚本" && ok "宝塔安装脚本执行结束" || err "宝塔安装脚本执行失败"
}
install_sb_yg(){
  warn "安装器可能提供修改防火墙的选项；请勿选择关闭 UFW 或清空 iptables。"
  if has sing-box; then warn "检测到已有 sing-box，请确认不会覆盖现有节点"; fi
  run_remote "$SB_YG_URL" "sing-box-yg 安装脚本" && ok "sing-box-yg 脚本执行结束" || err "sing-box-yg 安装脚本执行失败"
}

health_check(){
  local s p left=0
  ui_title "一键体检"
  ui_group "服务"
  for s in sing-box caddy fail2ban ufw filebrowser-quantum; do
    if systemctl is-active --quiet "$s" 2>/dev/null; then echo "   ${CG}●${C0} $s 运行中"
    else echo "   ${CD}○${C0} $s 未运行或未安装"; fi
  done
  ui_group "资源"
  df -h / | awk 'NR==2{print "   磁盘：已用 "$5"，剩余 "$4}'
  free -m | awk '/^Mem/{print "   内存：可用 "$7" MB / "$2" MB"} /^Swap/{print "   Swap："$2" MB"}'
  ui_group "时间同步"
  if has timedatectl; then echo "   NTP 已同步：$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo 未知)"; fi
  ui_group "网络"
  if has curl; then
    for p in 4 6; do
      if curl "-$p" -fsS --max-time 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null
      then echo "   IPv$p 出站：正常"; else echo "   IPv$p 出站：不可用"; fi
    done
  fi
  ui_group "80 / 443 端口占用"
  ss -tulnpH 2>/dev/null | awk '$5 ~ /:(80|443)$/ {print "   "$1" "$5" "$7}' || true
}

ECS_URL="https://raw.githubusercontent.com/oneclickvirt/ecs/master/goecs.sh"
DD_URL="https://raw.githubusercontent.com/leitbogioro/Tools/master/Linux_reinstall/InstallNET.sh"
REALM_URL="https://raw.githubusercontent.com/wcwq98/realm/main/realm.sh"
GOST_URL="https://raw.githubusercontent.com/go-gost/gost/raw/master/install.sh"

run_ecs(){
  if ! has goecs; then
    run_remote "$ECS_URL" "融合怪安装脚本" install || return 1
  fi
  has goecs || return 0
  info "测速会消耗流量；内存 1G 以下请不要选 Geekbench"
  goecs
}
run_dd(){
  local ver pw port
  warn "重装会清空整块硬盘，所有数据和节点都会丢失"
  warn "仅适用于 KVM 等独立虚拟化，LXC/OpenVZ 不支持；请先确认有 VNC 救援"
  ui_item 1 "Debian 12"; ui_item 2 "Debian 13"; ui_item 0 "返回"
  ask " 请选择： " || return 0
  case "$REPLY" in 1) ver=12;; 2) ver=13;; *) return 0;; esac
  read -r -s -p " 新 root 密码(至少8位)： " pw || return 0; echo
  [[ ${#pw} -ge 8 && "$pw" != *[[:space:]]* ]] || { err "密码至少 8 位且不能含空格"; return 1; }
  ask " SSH 端口 [22]： " || return 0; port="${REPLY:-22}"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || { err "端口无效"; return 1; }
  ask " 输入大写 YES 确认清盘重装： " || return 0
  [[ "$REPLY" == YES ]] || { info "已取消"; return 0; }
  run_remote "$DD_URL" "系统重装脚本" -debian "$ver" -pwd "$pw" -port "$port"
}
forward_menu(){
  ui_item 1 "Realm" "推荐"
  ui_item 2 "Gost v3"
  ui_item 0 "返回"
  ask " 请选择： " || return 0
  case "$REPLY" in
    1) run_remote "$REALM_URL" "Realm 转发脚本";;
    2) warn "Gost v2 已停止跟进，脚本从第三方网盘下载程序且不校验证书"
       run_remote "$GOST_URL" "Gost 转发脚本";;
  esac
}
toolbox_menu(){
  while true; do
    clear; ui_title "系统工具箱"
    ui_group "本机"
    ui_item 1 "创建/重建Swap" "1G 或 2G"
    ui_item 2 "查看系统环境"
    ui_item 3 "一键体检" "资源/网络/端口"
    ui_group "第三方脚本（需确认）"
    ui_item 4 "安装宝塔面板"
    ui_item 5 "安装 sing-box-yg" "可能冲突"
    ui_item 6 "融合怪测评" "性能/网络"
    ui_item 7 "一键重装系统" "清空数据"
    ui_item 8 "端口转发" "Realm/Gost"
    echo; ui_item 0 "返回"
    ui_rule
    ask " 请选择： " || return
    case "$REPLY" in
      1) create_swap;; 2) show_env;; 3) health_check;;
      4) install_bt;; 5) install_sb_yg;; 6) run_ecs;; 7) run_dd;; 8) forward_menu;; 0) return;;
      *) err "无效选项";;
    esac
    pause
  done
}

case "${1:-}" in
  update) clear; ui_title "更新系统及依赖"; update_system || err "更新未完成"; pause;;
  toolbox) toolbox_menu;;
  *) echo "用法: system.sh update|toolbox"; exit 1;;
esac
