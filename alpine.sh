#!/usr/bin/env bash
# alpine.sh - Alpine Linux VPS 管理脚本
# 仅支持 Alpine Linux；使用 apk + OpenRC，不依赖 systemd / apt / UFW。
# 防火墙采用原生 nftables；启用前先备份现有规则并要求确认。
set -Eeuo pipefail
IFS=$'\n\t'

VERSION="1.1"
MARK="alpine-vps-manager"
SHORTCUT="/usr/local/bin/fast"
SCRIPT_URL="https://raw.githubusercontent.com/vipsxin/fast/main/alpine.sh"
SCRIPT_DIR="/usr/local/lib/alpine-manager"
SCRIPT_FILE="$SCRIPT_DIR/alpine.sh"
LOG_DIR="/var/log/alpine-manager"
BACKUP_DIR="/var/backups/alpine-manager"
LOG_FILE="$LOG_DIR/alpine-$(date +%F).log"

SSH_MAXRETRY=5
SSH_FINDTIME="10m"
SSH_BANTIME="10h"
SSH_BANTIME_FACTOR=2
SSH_BANTIME_MAX="30d"

SINGBOX_URL="https://raw.githubusercontent.com/sindricn/s-singbox/main/install.sh"
SB_YG_URL="https://raw.githubusercontent.com/yonggekkk/sing-box-yg/main/sb.sh"
CADDY_URL="https://raw.githubusercontent.com/vipsxin/caddy/main/install.sh"
CFTUN_URL="https://raw.githubusercontent.com/vipsxin/CFTUN/main/install.sh"
BACKUP_URL_FILE="/etc/alpine-manager/backup.url"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info(){ echo -e "${CYAN}[信息]${NC} $*"; }
ok(){ echo -e "${GREEN}[完成]${NC} $*"; }
warn(){ echo -e "${YELLOW}[注意]${NC} $*"; }
err(){ echo -e "${RED}[错误]${NC} $*"; }
ask(){ read -r -p "$1" REPLY || return 1; }
pause(){ echo; ask "按回车返回..." || true; }
confirm(){ ask "$1 [y/N]: " || return 1; [[ "$REPLY" =~ ^[Yy]$ ]]; }
has(){ command -v "$1" >/dev/null 2>&1; }

[[ $EUID -eq 0 ]] || { err "请使用 root 运行：su -"; exit 1; }
[[ -r /etc/os-release ]] || { err "无法读取 /etc/os-release"; exit 1; }
. /etc/os-release
[[ "${ID:-}" == "alpine" ]] || {
  err "本脚本仅允许在 Alpine Linux 上运行，当前系统：${PRETTY_NAME:-unknown}"
  exit 1
}
[[ -d /run/openrc ]] || warn "未检测到 /run/openrc；部分服务管理功能可能不可用。"

mkdir -p "$LOG_DIR" "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
find "$LOG_DIR" -maxdepth 1 -type f -name 'alpine-*.log' -mtime +6 -delete 2>/dev/null || true
exec > >(tee -a "$LOG_FILE") 2>&1

backup_file(){
  local f="$1" dest
  [[ -e "$f" ]] || return 0
  dest="$BACKUP_DIR/$(basename "$f").$(date +%Y%m%d-%H%M%S).bak"
  cp -a "$f" "$dest" && info "已备份：$f -> $dest"
}
pkg_install(){
  apk add --no-cache "$@"
}
need_cmd(){
  local c
  for c in "$@"; do has "$c" || { err "缺少命令：$c"; return 1; }; done
}
service_exists(){ rc-service -e "$1" >/dev/null 2>&1; }
service_active(){ rc-service "$1" status >/dev/null 2>&1; }

install_shortcut(){
  local src="${BASH_SOURCE[0]}" tmp launcher_tmp

  # 不覆盖其他软件安装的 fast；旧版本脚本生成的 fast 含有 MARK，可安全升级。
  if [[ -e "$SHORTCUT" ]] && ! grep -qF "$MARK" "$SHORTCUT" 2>/dev/null; then
    warn "$SHORTCUT 已被其他程序占用，不覆盖"
    return 0
  fi

  mkdir -p "$SCRIPT_DIR" || { err "无法创建快捷脚本目录：$SCRIPT_DIR"; return 1; }
  tmp=$(mktemp "$SCRIPT_DIR/.alpine.sh.XXXXXX") || return 1

  # 普通本地文件启动时复制自身；bash <(wget ...) 启动时从固定 GitHub 地址下载。
  if [[ "$src" == "$SCRIPT_FILE" && -s "$SCRIPT_FILE" ]]; then
    rm -f "$tmp"
  elif [[ -f "$src" ]]; then
    if ! cp "$src" "$tmp"; then
      rm -f "$tmp"; err "复制当前脚本失败"; return 1
    fi
  else
    info "检测到在线/临时执行入口，正在下载本脚本以安装 fast..."
    if has wget; then
      wget -qO "$tmp" "$SCRIPT_URL" || true
    elif has curl; then
      curl -fsSL "$SCRIPT_URL" -o "$tmp" || true
    fi

    if [[ ! -s "$tmp" || ! "$(grep -F -m1 "$MARK" "$tmp" 2>/dev/null || true)" ]]; then
      rm -f "$tmp"
      if [[ -s "$SCRIPT_FILE" ]] && grep -qF "$MARK" "$SCRIPT_FILE"; then
        warn "GitHub 下载失败，保留已有本地版本并继续安装快捷入口"
      else
        err "无法下载有效的 Alpine 管理脚本，未创建 fast 快捷命令"
        return 1
      fi
    fi
  fi

  if [[ -s "$tmp" ]]; then
    if ! bash -n "$tmp" || ! grep -qF "$MARK" "$tmp"; then
      rm -f "$tmp"; err "脚本语法或完整性检查失败，未替换现有版本"; return 1
    fi
    chmod 755 "$tmp"
    mv -f "$tmp" "$SCRIPT_FILE" || { rm -f "$tmp"; err "安装本地脚本失败"; return 1; }
  fi

  # fast 只作为稳定启动器；主脚本单独保存，避免复制 /dev/fd 临时入口。
  launcher_tmp=$(mktemp "${SHORTCUT}.XXXXXX") || return 1
  cat > "$launcher_tmp" <<EOF
#!/bin/sh
# $MARK launcher
exec /bin/bash "$SCRIPT_FILE" "\$@"
EOF
  chmod 755 "$launcher_tmp"
  mv -f "$launcher_tmp" "$SHORTCUT" || { rm -f "$launcher_tmp"; err "安装 fast 快捷命令失败"; return 1; }
  ok "快捷命令已安装：fast（主脚本：$SCRIPT_FILE）"
}

show_env(){
  echo "========== Alpine 系统环境 =========="
  echo "系统：${PRETTY_NAME:-Alpine Linux}"
  echo "版本：${VERSION_ID:-unknown}"
  echo "架构：$(uname -m)"
  echo "内核：$(uname -r)"
  echo "初始化系统：$(rc-status 2>/dev/null | head -1 || echo OpenRC)"
  echo "内存/Swap："; free -h 2>/dev/null || true
  echo "磁盘："; df -h /
  echo "IPv4：$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
  echo "IPv6：$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
  echo "SSH：$(service_active sshd && echo 运行中 || echo 未运行/未安装)"
  echo "nftables：$(service_active nftables && echo 运行中 || echo 未运行/未安装)"
  echo "Fail2ban：$(service_active fail2ban && echo 运行中 || echo 未运行/未安装)"
  echo "Sing-box：$(has sing-box && sing-box version 2>/dev/null | head -1 || echo 未安装)"
  echo "日志：$LOG_FILE（保留约 7 天）"
  echo "====================================="
}

update_system(){
  local avail
  avail=$(df -Pm / | awk 'NR==2{print $4}')
  (( avail >= 300 )) || { err "根分区可用空间不足 300MB"; return 1; }
  info "更新 Alpine 软件索引并升级系统..."
  apk update && apk upgrade || { err "系统升级失败"; return 1; }
  pkg_install bash curl wget ca-certificates openssl tar gzip unzip jq coreutils findutils iproute2 procps util-linux python3 nftables
  update-ca-certificates >/dev/null 2>&1 || true
  ok "系统更新完成"
}

create_swap(){
  need_cmd free df swapon swapoff mkswap || return 1
  free -h
  if [[ -e /swapfile ]]; then
    warn "已存在 /swapfile；为避免覆盖正在使用的 Swap，本脚本不自动替换。"
    swapon --show 2>/dev/null || true
    return 1
  fi
  ask "Swap 大小：1) 512M  2) 1G  3) 2G  0) 取消： " || return 0
  local size_mb
  case "$REPLY" in 1) size_mb=512;; 2) size_mb=1024;; 3) size_mb=2048;; *) return 0;; esac
  local avail tmp="/swapfile.alpine-new"
  avail=$(df -Pm / | awk 'NR==2{print $4}')
  (( avail >= size_mb + 300 )) || { err "磁盘空间不足，至少需要 $((size_mb+300))MB 可用空间"; return 1; }
  rm -f "$tmp"
  if ! (umask 077; dd if=/dev/zero of="$tmp" bs=1M count="$size_mb" conv=fsync status=progress) ||
     ! chmod 600 "$tmp" || ! mkswap "$tmp" || ! mv "$tmp" /swapfile || ! swapon /swapfile; then
    rm -f "$tmp"; err "Swap 创建失败"; return 1
  fi
  backup_file /etc/fstab
  touch /etc/fstab
  sed -i '\#^[[:space:]]*/swapfile[[:space:]]#d' /etc/fstab
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
  if ! grep -qE '^[[:space:]]*vm.swappiness=' /etc/sysctl.conf 2>/dev/null; then
    echo 'vm.swappiness=10' >> /etc/sysctl.conf
  fi
  sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
  ok "Swap 创建完成"; free -h
}

ssh_ports(){
  local p=""
  if has sshd; then p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | paste -sd, - || true); fi
  if [[ -z "$p" ]] && has ss; then
    p=$(ss -tlnp 2>/dev/null | awk '/sshd|dropbear/ {n=split($4,a,":"); print a[n]}' | sort -un | paste -sd, - || true)
  fi
  [[ -n "$p" ]] || p="22"
  printf '%s' "$p"
}
valid_port(){
  [[ "${1:-}" =~ ^[0-9]{1,5}(/(tcp|udp))?$ ]] || return 1
  local p="${1%%/*}"
  (( 10#$p >= 1 && 10#$p <= 65535 ))
}

# Alpine 原生 nftables 管理。只管理本脚本自己的 inet alpine_manager 表，
# 不 flush 整个 ruleset，避免误删 Docker/其他软件创建的规则。
NFT_CONF="/etc/nftables.d/alpine-manager.nft"
NFT_MAIN="/etc/nftables.nft"
nft_install(){
  pkg_install nftables iproute2 || return 1
  mkdir -p /etc/nftables.d
  if [[ ! -f "$NFT_MAIN" ]]; then
    printf 'include "%s/*.nft"\n' /etc/nftables.d > "$NFT_MAIN"
  elif ! grep -qF '/etc/nftables.d/*.nft' "$NFT_MAIN"; then
    warn "$NFT_MAIN 未包含 /etc/nftables.d/*.nft；不会自动改写现有主配置。"
  fi
  rc-update add nftables default >/dev/null 2>&1 || true
}
nft_write_rules(){
  local sshp="$1" extras="$2" tmp
  tmp=$(mktemp) || return 1
  cat > "$tmp" <<EOF
# Managed by $MARK
table inet alpine_manager {
  chain input {
    type filter hook input priority 0; policy drop;
    iifname "lo" accept
    ct state established,related accept
    ct state invalid drop
    ip protocol icmp accept
    ip6 nexthdr ipv6-icmp accept
    tcp dport { $sshp } ct state new accept
EOF
  local item port proto
  for item in $extras; do
    port="${item%%/*}"; proto="${item##*/}"
    [[ "$proto" == "$item" ]] && proto="tcp"
    if [[ "$proto" == tcp || "$proto" == udp ]]; then
      printf '    %s dport %s ct state new accept\n' "$proto" "$port" >> "$tmp"
    fi
  done
  cat >> "$tmp" <<'EOF'
  }
  chain forward {
    type filter hook forward priority 0; policy accept;
  }
  chain output {
    type filter hook output priority 0; policy accept;
  }
}
EOF
  if ! nft -c -f "$tmp"; then rm -f "$tmp"; err "nftables 规则验证失败"; return 1; fi
  backup_file "$NFT_CONF"
  install -m 600 "$tmp" "$NFT_CONF"
  rm -f "$tmp"
}
nft_menu(){
  while true; do
    clear
    echo "====== Alpine nftables 防火墙 ======"
    echo "提示：仅使用本脚本管理 nftables，不要同时启用其他防火墙管理器。"
    echo "1. 安装 nftables"
    echo "2. 查看防火墙规则/监听端口"
    echo "3. 配置并启用基础防火墙"
    echo "4. 停用本脚本防火墙规则"
    echo "5. 删除本脚本防火墙配置"
    echo "0. 返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) nft_install; pause;;
      2) nft list ruleset 2>/dev/null || true; echo; ss -tulnp 2>/dev/null || true; pause;;
      3)
        nft_install || { pause; continue; }
        local ports extra
        ports=$(ssh_ports)
        info "检测到 SSH 端口：$ports"
        ask "额外放行端口（空格分隔，例如 80/tcp 443/tcp 8443/tcp 49201/udp；回车跳过）： " || { pause; continue; }
        extra="$REPLY"
        local bad=0 x
        for x in $extra; do valid_port "$x" || { err "端口格式错误：$x"; bad=1; }; done
        if (( bad )); then pause; continue; fi
        warn "该配置会对入站流量默认 DROP。请确认 SSH 端口及云厂商安全组均正确。"
        if confirm "备份现有规则并写入本脚本专用规则？"; then
          backup_file <(nft list ruleset) 2>/dev/null || true
          nft_write_rules "$(echo "$ports" | tr ',' ' ' | tr ' ' ',')" "$extra" &&
            confirm "规则验证通过。现在加载并设置开机启动？" &&
            nft -f "$NFT_CONF" && rc-service nftables restart && rc-update add nftables default &&
            ok "nftables 规则已加载" || warn "未完成启用；请检查 nft list ruleset"
        fi
        pause;;
      4)
        if has nft; then nft delete table inet alpine_manager 2>/dev/null || true; ok "本脚本管理的规则表已删除"; fi
        pause;;
      5)
        if confirm "确认删除 $NFT_CONF？（不会清理其他 nftables 规则）"; then rm -f "$NFT_CONF"; ok "配置文件已删除"; fi
        pause;;
      0) return;;
      *) err "无效选项"; pause;;
    esac
  done
}

validate_ip_list(){
  python3 - "$1" <<'PY'
import ipaddress,sys
for item in sys.argv[1].split():
    try: net=ipaddress.ip_network(item, strict=False)
    except ValueError:
        print(f"无效 IP/CIDR：{item}", file=sys.stderr); raise SystemExit(1)
    if net.prefixlen == 0:
        print(f"不允许将全部地址加入白名单：{item}", file=sys.stderr); raise SystemExit(1)
PY
}
# Fail2ban on Alpine: OpenRC + syslog file + nftables action.
# Prefer Alpine's common syslog file; refuse to claim protection if no SSH log exists.
fail2ban_log_file(){
  local f
  for f in /var/log/messages /var/log/auth.log /var/log/secure; do
    if [[ -f "$f" ]]; then printf '%s' "$f"; return 0; fi
  done
  return 1
}

fail2ban_status(){
  if ! has fail2ban-client; then warn "Fail2ban 未安装"; return 1; fi
  echo "========== Fail2ban 完整检查 =========="
  echo "[1] 软件版本"; fail2ban-client -V 2>&1 || true
  echo; echo "[2] 配置语法"; fail2ban-client -t 2>&1 || true
  echo; echo "[3] OpenRC 服务"; rc-service fail2ban status 2>&1 || true
  echo; echo "[4] 开机启动"
  rc-update show default 2>/dev/null | grep -E '(^|[[:space:]])fail2ban([[:space:]]|$)' || echo "未发现 default 运行级别启动项"
  echo; echo "[5] Fail2ban 总体状态"; fail2ban-client status 2>&1 || true
  echo; echo "[6] SSH jail 状态"; fail2ban-client status sshd 2>&1 || true
  echo; echo "[7] SSH 日志文件"; fail2ban_log_file || echo "未找到常见 SSH 系统日志文件"
  echo; echo "[8] nftables 中的 Fail2ban 规则"
  if has nft; then nft list ruleset 2>/dev/null | grep -i -A3 -B2 'f2b\|fail2ban' || echo "未发现明显的 Fail2ban 规则（尚无封禁时可能正常）"; else echo "nft 命令未安装"; fi
  echo; echo "[9] 最近日志"; tail -n 30 /var/log/fail2ban.log 2>/dev/null || echo "暂未发现 /var/log/fail2ban.log"
  echo "======================================"
}

install_fail2ban(){
  local extra myip="" ports log_file conf="/etc/fail2ban/jail.d/alpine-manager.local"
  local old_conf="" tmp_conf
  info "默认参数：失败 5 次/10 分钟，首次封禁 10 小时，递增封禁最长 30 天。"
  ask "失败次数 [5]： " || return; [[ -n "$REPLY" ]] && SSH_MAXRETRY="$REPLY"
  ask "统计窗口 [10m]： " || return; [[ -n "$REPLY" ]] && SSH_FINDTIME="$REPLY"
  ask "首次封禁 [10h]： " || return; [[ -n "$REPLY" ]] && SSH_BANTIME="$REPLY"
  ask "最长封禁 [30d]： " || return; [[ -n "$REPLY" ]] && SSH_BANTIME_MAX="$REPLY"
  [[ "$SSH_MAXRETRY" =~ ^[1-9][0-9]*$ && "$SSH_FINDTIME" =~ ^[1-9][0-9]*[smhdw]?$ &&
     "$SSH_BANTIME" =~ ^[1-9][0-9]*[smhdw]?$ && "$SSH_BANTIME_MAX" =~ ^[1-9][0-9]*[smhdw]?$ ]] ||
    { err "参数格式错误"; return 1; }
  ask "额外白名单 IP/CIDR（空格分隔，回车跳过）： " || return
  extra="$REPLY"

  pkg_install python3 nftables fail2ban fail2ban-openrc || {
    err "Fail2ban / nftables 软件包安装失败，请检查 Alpine 软件仓库和版本"; return 1;
  }
  validate_ip_list "$extra" || return 1

  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    myip=$(awk '{print $1}' <<< "$SSH_CONNECTION")
    if ! confirm "将当前连接来源 $myip 加入 Fail2ban 白名单？"; then myip=""; fi
  fi

  log_file=$(fail2ban_log_file) || {
    warn "未发现 /var/log/messages、/var/log/auth.log 或 /var/log/secure。"
    warn "请先确认 Alpine syslog/OpenSSH 日志已写入文件；否则 Fail2ban 可能启动但无法监控 SSH。"
    return 1
  }

  ports=$(ssh_ports)
  mkdir -p /etc/fail2ban/jail.d
  [[ -f "$conf" ]] && backup_file "$conf"
  tmp_conf=$(mktemp /etc/fail2ban/jail.d/.alpine-manager.XXXXXX) || return 1
  cat > "$tmp_conf" <<EOF
# Managed by $MARK
[DEFAULT]
bantime = $SSH_BANTIME
findtime = $SSH_FINDTIME
maxretry = $SSH_MAXRETRY
bantime.increment = true
bantime.factor = $SSH_BANTIME_FACTOR
bantime.maxtime = $SSH_BANTIME_MAX
ignoreip = 127.0.0.1/8 ::1 $myip $extra
banaction = nftables-multiport

[sshd]
enabled = true
port = $ports
backend = polling
logpath = $log_file
EOF
  chmod 600 "$tmp_conf"
  if ! install -m 600 "$tmp_conf" "$conf"; then rm -f "$tmp_conf"; err "写入 Fail2ban 配置失败"; return 1; fi
  rm -f "$tmp_conf"

  if ! fail2ban-client -t; then
    err "Fail2ban 配置验证失败，恢复原配置"
    old_conf=$(ls -1t "$BACKUP_DIR/$(basename "$conf")."*.bak 2>/dev/null | head -1 || true)
    if [[ -n "$old_conf" && -f "$old_conf" ]]; then cp -a "$old_conf" "$conf"; else rm -f "$conf"; fi
    return 1
  fi

  rc-update add fail2ban default || { err "Fail2ban 开机启动设置失败"; return 1; }
  if ! rc-service fail2ban restart; then
    warn "Fail2ban 重启失败，尝试启动"
    rc-service fail2ban start || { err "Fail2ban 服务启动失败；请检查 /var/log/fail2ban.log"; return 1; }
  fi
  sleep 2
  fail2ban-client ping >/dev/null 2>&1 || { err "Fail2ban 服务未通过 ping 检查"; return 1; }
  fail2ban-client status sshd >/dev/null 2>&1 || {
    err "Fail2ban 已启动，但 sshd jail 未正常加载"; fail2ban-client status 2>&1 || true; return 1;
  }
  ok "Fail2ban 已配置并启动"
  fail2ban-client status sshd
}
fail2ban_menu(){
  while true; do
    clear
    echo "====== Alpine Fail2ban / SSH 安全 ======"
    echo "1. 安装并配置 Fail2ban"
    echo "2. 查看 Fail2ban 状态/完整检测"
    echo "3. 重启 Fail2ban"
    echo "4. 停止 Fail2ban"
    echo "5. 设置 Fail2ban 开机启动"
    echo "0. 返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) install_fail2ban; pause;;
      2) fail2ban_status; pause;;
      3) rc-service fail2ban restart; pause;;
      4) rc-service fail2ban stop; pause;;
      5) rc-update add fail2ban default; pause;;
      0) return;;
      *) err "无效选项"; pause;;
    esac
  done
}

ssh_menu(){
  while true; do
    clear
    echo "====== SSH 检查 ======"
    echo "当前 SSH 端口：$(ssh_ports)"
    echo "1. 查看 SSH 服务与监听端口"
    echo "2. 检查 sshd 配置语法"
    echo "3. 重启 SSH 服务"
    echo "4. 显示 SSH 配置文件位置"
    echo "0. 返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) rc-service sshd status 2>/dev/null || true; ss -tlnp 2>/dev/null | grep -E 'ssh|:22' || true; pause;;
      2) if has sshd; then sshd -t && ok "sshd 配置语法正常" || err "sshd 配置存在错误"; else warn "未安装 OpenSSH"; fi; pause;;
      3) rc-service sshd restart; pause;;
      4) echo "/etc/ssh/sshd_config"; echo "/etc/ssh/sshd_config.d/（若自行启用 Include）"; pause;;
      0) return;;
      *) err "无效选项"; pause;;
    esac
  done
}

run_remote(){
  local url="$1" label="$2" dir rc
  need_cmd curl bash || return 1
  dir=$(mktemp -d) || return 1
  if ! curl -fL --retry 3 --connect-timeout 15 "$url" -o "$dir/setup.sh"; then
    err "下载失败：$url"; rm -rf "$dir"; return 1
  fi
  if [[ ! -s "$dir/setup.sh" ]] || ! bash -n "$dir/setup.sh"; then
    err "$label 下载文件为空或 Bash 语法检查失败"; rm -rf "$dir"; return 1
  fi
  info "$label 已下载并通过 Bash 语法检查；这不代表已完成安全审计。"
  confirm "确认以 root 权限执行？" || { rm -rf "$dir"; return 0; }
  (cd "$dir" && bash setup.sh); rc=$?
  rm -rf "$dir"
  return "$rc"
}
install_singbox(){
  has sing-box && { warn "已检测到 sing-box，请先备份现有配置"; confirm "仍继续？" || return; backup_file /etc/sing-box/config.json; }
  run_remote "$SINGBOX_URL" "s-singbox 安装脚本" && ok "执行结束" || err "执行失败"
}
install_sb_yg(){
  warn "第三方安装器可能不支持 Alpine/OpenRC；执行前请核实其 Alpine 兼容性。"
  run_remote "$SB_YG_URL" "sing-box-yg 安装脚本" && ok "执行结束" || err "执行失败"
}
install_caddy(){
  warn "当前 Caddy 安装地址可能面向 Debian/Ubuntu；本脚本只负责下载与语法检查，不保证其支持 Alpine。"
  run_remote "$CADDY_URL" "Caddy 安装脚本" && ok "执行结束" || err "执行失败"
}
install_cftun(){
  warn "Cloudflare Tunnel 安装脚本可能依赖 systemd；请先核实 Alpine/OpenRC 兼容性。"
  run_remote "$CFTUN_URL" "Cloudflare Tunnel 安装脚本" && ok "执行结束" || err "执行失败"
}
run_backup(){
  local url=""
  [[ -s "$BACKUP_URL_FILE" ]] && url=$(head -n1 "$BACKUP_URL_FILE")
  echo "当前备用地址：${url:-未设置}"
  echo "1. 运行  2. 设置/更换地址  0. 返回"
  ask "请选择： " || return
  case "$REPLY" in
    1) [[ -n "$url" ]] || { warn "请先设置地址"; return; }; run_remote "$url" "备用脚本";;
    2) ask "输入 HTTPS 脚本地址（回车取消）： " || return
       [[ "$REPLY" =~ ^https://[^[:space:]]+$ ]] || { err "地址格式错误"; return 1; }
       mkdir -p "$(dirname "$BACKUP_URL_FILE")"; printf '%s\n' "$REPLY" > "$BACKUP_URL_FILE"; chmod 600 "$BACKUP_URL_FILE"; ok "已保存";;
    0) return;;
    *) err "无效选项";;
  esac
}

main_menu(){
  install_shortcut
  while true; do
    clear
    echo -e "${CYAN}======= Alpine VPS 管理脚本 V${VERSION} =======${NC}"
    echo "1. 更新 Alpine 系统和依赖"
    echo "2. 创建 Swap"
    echo "3. nftables 防火墙管理"
    echo "4. Fail2ban 管理"
    echo "5. SSH 检查与服务管理"
    echo "6. 查看系统环境"
    echo "7. 安装 s-singbox（第三方）"
    echo "8. 安装 sing-box-yg（第三方）"
    echo "9. 安装 Caddy（需核实 Alpine 兼容性）"
    echo "10. 安装 Cloudflare Tunnel（需核实 OpenRC 兼容性）"
    echo "11. 备用一键脚本"
    echo "0. 退出"
    ask "请选择： " || exit 0
    case "$REPLY" in
      1) update_system; pause;;
      2) create_swap; pause;;
      3) nft_menu;;
      4) fail2ban_menu;;
      5) ssh_menu;;
      6) show_env; pause;;
      7) install_singbox; pause;;
      8) install_sb_yg; pause;;
      9) install_caddy; pause;;
      10) install_cftun; pause;;
      11) run_backup; pause;;
      0) exit 0;;
      *) err "无效选项"; pause;;
    esac
  done
}
main_menu
