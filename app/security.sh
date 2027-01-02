#!/usr/bin/env bash
# 模块：防火墙与 Fail2ban / SSH 安全（移植自 fast V2.6，逻辑保持不变）
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

SSH_MAXRETRY=5
SSH_FINDTIME="10m"
SSH_BANTIME="10h"
SSH_BANTIME_FACTOR=2
SSH_BANTIME_MAX="30d"

SNAP="$BACKUP_DIR/last-change"
SSHD_MAIN="/etc/ssh/sshd_config"
SSHD_DIR="/etc/ssh/sshd_config.d"
F2B_CONF="/etc/fail2ban/jail.d/zz-fast.local"
F2B_DB_CONF="/etc/fail2ban/fail2ban.d/zz-fast.local"

PENDING_PORT="$BACKUP_DIR/pending-port"
PENDING_AUTH="$BACKUP_DIR/pending-auth"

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
  IFS=' ' read -r -a extra <<< "${REPLY:-}"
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
  local list=(); IFS=' ' read -r -a list <<< "$REPLY"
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
    clear; ui_title "UFW 防火墙"
    if ufw_active; then echo " 状态：${CG}已启用${C0}"; elif has ufw; then echo " 状态：${CY}已安装，未启用${C0}"; else echo " 状态：${CR}未安装${C0}"; fi
    echo
    ui_item 1 "安装 UFW 并配置基础规则"
    ui_item 2 "查看规则和监听端口"
    ui_item 3 "添加放行端口"
    ui_item 4 "删除规则"
    ui_item 5 "启动 / 重载 UFW"
    ui_item 6 "停用 UFW"
    ui_item 0 "返回"
    ui_rule
    ask " 请选择： " || return
    case "$REPLY" in
      1) ufw_install;; 2) ufw_show;; 3) ufw_add;; 4) ufw_del;;
      5) ufw_start;; 6) need_ufw && ufw disable;; 0) return;;
      *) err "无效选项";;
    esac
    pause
  done
}
ask_value(){ # 变量名 提示 正则
  local cur="${!1}"
  while true; do
    ask "$2 [$cur]： " || return 1
    [[ -z "$REPLY" ]] && return 0
    [[ "$REPLY" =~ $3 ]] && { printf -v "$1" '%s' "$REPLY"; return 0; }
    err "格式错误"
  done
}
validate_ip_list(){
  local value="${1:-}"
  python3 - "$value" <<'PY'
import ipaddress, sys
value = sys.argv[1].strip()
if not value:
    raise SystemExit(0)
for item in value.split():
    try:
        ipaddress.ip_network(item, strict=False)
    except ValueError:
        print(f"无效 IP/CIDR：{item}", file=sys.stderr)
        raise SystemExit(1)
    if ipaddress.ip_network(item, strict=False).prefixlen == 0:
        print(f"不允许把全部地址加入白名单：{item}", file=sys.stderr)
        raise SystemExit(1)
PY
}
f2b_wait(){
  local i
  for i in {1..20}; do
    fail2ban-client status sshd >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
fail2ban_ssh_ports(){
  local ports=""
  if has sshd; then
    ports=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' |
      awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -un | paste -sd, -)
  fi
  if [[ -z "$ports" && -n "${SSH_CONNECTION:-}" ]]; then
    ports=$(awk '{print $4}' <<< "$SSH_CONNECTION" |
      awk '/^[0-9]+$/ && $1>0 && $1<=65535')
  fi
  printf '%s' "$ports"
}
install_fail2ban(){
  auth_pending && return 1
  local t='^[1-9][0-9]*[smhdw]?$'
  local extra_ip="" myip="" was_active=0 was_enabled=0
  local ports conf="/etc/fail2ban/jail.d/zz-fast.local"
  local tmp="" backend="auto"

  info "设置参数（回车使用默认值；时间如 10m、10h、30d）"
  ask_value SSH_MAXRETRY "失败几次后封禁" '^[1-9][0-9]*$' || return
  ask_value SSH_FINDTIME "统计时间窗口" "$t" || return
  ask_value SSH_BANTIME "首次封禁时长" "$t" || return
  ask_value SSH_BANTIME_MAX "最长封禁时长" "$t" || return

  ask "额外白名单 IP/CIDR（空格分隔，支持 IPv4/IPv6，回车跳过）： " || return
  extra_ip="$REPLY"
  if has python3; then validate_ip_list "$extra_ip" || { err "白名单验证失败，未做任何修改"; return 1; }; fi
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    myip=$(awk '{print $1}' <<< "$SSH_CONNECTION")
    if [[ -n "$myip" ]] && confirm "将当前连接来源 IP $myip 加入白名单？"; then
      :
    else
      myip=""
    fi
  fi

  systemctl is-active --quiet fail2ban && was_active=1
  systemctl is-enabled --quiet fail2ban 2>/dev/null && was_enabled=1

  info "安装 Fail2ban..."
  if [[ $PM == apt ]]; then
    apt-get update && pkg_install fail2ban python3-systemd || return 1
  else
    if [[ $OS_ID != fedora ]]; then
      pkg_install epel-release || warn "EPEL 安装失败，继续尝试安装 Fail2ban"
    fi
    pkg_install fail2ban || return 1
  fi
  need_cmd fail2ban-client systemctl python3 || return 1
  validate_ip_list "$extra_ip" || { err "白名单 IP/CIDR 验证失败，未修改配置"; return 1; }
  if [[ -n "$myip" ]]; then
    validate_ip_list "$myip" || { err "当前连接 IP 无法验证"; return 1; }
  fi

  ports=$(fail2ban_ssh_ports)
  if [[ -z "$ports" ]]; then
    warn "无法可靠识别 OpenSSH 端口，将使用 ssh 服务别名"
    ports="ssh"
  fi

  mkdir -p /etc/fail2ban/jail.d || return 1
  backup_file "$conf"

  # 只有 journald 和 Python systemd 绑定均可用时才选择 systemd 后端
  if has journalctl && systemctl is-active --quiet systemd-journald 2>/dev/null &&
     python3 -c 'from systemd import journal' >/dev/null 2>&1; then
    backend="systemd"
  else
    backend="auto"
  fi

  # 先生成临时文件，再用 mv 原子替换；验证/启动失败时按快照恢复
  tmp=$(mktemp /etc/fail2ban/jail.d/.zz-fast.XXXXXX) || return 1
  cat > "$tmp" <<EOF
# Managed by $MARK
[DEFAULT]
bantime = $SSH_BANTIME
findtime = $SSH_FINDTIME
maxretry = $SSH_MAXRETRY
bantime.increment = true
bantime.factor = $SSH_BANTIME_FACTOR
bantime.maxtime = $SSH_BANTIME_MAX
ignoreip = 127.0.0.1/8 ::1 ${myip} ${extra_ip}

[sshd]
enabled = true
port = ${ports}
backend = ${backend}
EOF
  if ufw_active; then
    printf '%s\n' 'banaction = ufw' >> "$tmp"
  fi
  chmod 600 "$tmp"

  snap_begin "自定义 Fail2ban" || { rm -f "$tmp"; return 1; }
  snap_file "$conf" && snap_file "$F2B_DB_CONF" || { rm -f "$tmp"; return 1; }
  # 开机自启和运行状态分别还原
  if [[ $was_enabled -eq 1 ]]; then snap_cmd reload systemctl enable fail2ban
  else snap_cmd reload systemctl disable fail2ban
  fi
  if [[ $was_active -eq 1 ]]; then snap_cmd reload systemctl restart fail2ban
  else snap_cmd reload systemctl stop fail2ban
  fi
  snap_finish

  # dbpurgeage 是服务端全局设置，只能放在 fail2ban.d，写在 jail 里不生效
  mkdir -p /etc/fail2ban/fail2ban.d &&
    printf '# Managed by %s\n[Definition]\ndbpurgeage = 90d\n' "$MARK" > "$F2B_DB_CONF" &&
    mv -f "$tmp" "$conf" || { rm -f "$tmp"; err "写入 Fail2ban 配置失败"; run_restore; return 1; }

  if ! fail2ban-client -t || ! systemctl enable fail2ban ||
     ! systemctl restart fail2ban || ! f2b_wait; then
    err "Fail2ban 未正常运行，正在恢复旧配置；查看 journalctl -u fail2ban"
    run_restore
    return 1
  fi
  fail2ban-client status sshd

  ok "Fail2ban 已启动：失败 ${SSH_MAXRETRY} 次 / ${SSH_FINDTIME}，初始封禁 ${SSH_BANTIME}，最高 ${SSH_BANTIME_MAX}"
  info "SSH 端口：$ports；日志后端：$backend；封禁历史保留：90天"
  ufw_active || warn "UFW 当前未启用；Fail2ban 将使用系统默认封禁动作"
}
fail2ban_status(){
  has fail2ban-client || { err "Fail2ban 未安装"; return; }
  echo "========== Fail2ban 状态 =========="
  fail2ban-client status || true
  fail2ban-client status sshd 2>/dev/null || true
  echo
  systemctl status fail2ban --no-pager -l 2>/dev/null | tail -20 || true
  echo
  info "最近 Fail2ban 日志："
  journalctl -u fail2ban -n 30 --no-pager 2>/dev/null || true
}
snap_begin(){
  rm -rf "$SNAP"; mkdir -p "$SNAP/files" || return 1
  : > "$SNAP/before.sh"; : > "$SNAP/files.sh"; : > "$SNAP/reload.sh"; : > "$SNAP/after.sh"
  echo "$1（$(date '+%F %T')）" > "$SNAP/label"
  SNAP_N=0
}
snap_file(){
  if [[ -e "$1" ]]; then
    SNAP_N=$((SNAP_N+1))
    cp -a "$1" "$SNAP/files/$SNAP_N" || return 1
    printf 'cp -a -- %q %q\n' "$SNAP/files/$SNAP_N" "$1" >> "$SNAP/files.sh"
  else
    printf 'rm -f -- %q\n' "$1" >> "$SNAP/files.sh"
  fi
}
snap_cmd(){ # 用法：snap_cmd before|reload|after 命令...
  local f="$SNAP/$1.sh"; shift
  { printf '%q ' "$@"; echo; } >> "$f"
}
snap_finish(){
  {
    echo '#!/usr/bin/env bash'
    echo 'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    cat "$SNAP/before.sh" "$SNAP/files.sh" "$SNAP/reload.sh" "$SNAP/after.sh"
    printf 'touch %q\n' "$SNAP/restored"
  } > "$SNAP/restore.sh"
}
run_restore(){
  if bash "$SNAP/restore.sh"; then ok "已回滚"; else err "回滚出错，请检查：$SNAP/restore.sh"; return 1; fi
}
arm_rollback(){ # 参数：分钟
  local min="${1:-5}"
  disarm_rollback
  if has systemd-run; then
    systemd-run --unit=fast-rollback --on-active="${min}min" --timer-property=AccuracySec=1s \
      bash "$SNAP/restore.sh" >/dev/null 2>&1 || return 1
  else
    need_cmd setsid || return 1
    setsid bash -c 'sleep "$1"; bash "$0"' "$SNAP/restore.sh" "$((min*60))" >/dev/null 2>&1 &
    echo $! > "$SNAP/timer.pid"
  fi
  info "已启动保护（${min} 分钟）"
}
disarm_rollback(){
  systemctl stop fast-rollback.timer >/dev/null 2>&1 || true
  systemctl reset-failed fast-rollback.service >/dev/null 2>&1 || true
  if [[ -f "$SNAP/timer.pid" ]]; then
    kill -- "-$(cat "$SNAP/timer.pid")" 2>/dev/null || true
    rm -f "$SNAP/timer.pid"
  fi
}
rollback_last(){
  [[ -f "$SNAP/restore.sh" ]] || { warn "没有可回滚的记录"; return; }
  [[ -f "$SNAP/restored" ]] && { warn "上次设定已经回滚过了"; return; }
  info "上次设定：$(cat "$SNAP/label")"
  warn "只回滚这一次修改；已安装的软件和改过的登录密码不会还原。"
  confirm "确认回滚？" || return
  run_restore && disarm_rollback   # 回滚成功后才取消定时器
}
ssh_unit(){ if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh; else echo sshd; fi; }
ssh_ready(){
  need_cmd sshd systemctl ss || return 1
  [[ -f "$SSHD_MAIN" ]] || { err "找不到 $SSHD_MAIN"; return 1; }
  mkdir -p /run/sshd
  sshd -t || { err "当前 SSH 配置本身有错误，请先修复"; return 1; }
}
sshd_value(){ sshd -T 2>/dev/null | awk -v k="$1" '$1==k{print $2}'; }
sshd_ports_now(){ sshd_value port | sort -un | paste -sd' ' -; }
listening(){ ss -tlnH | awk -v p=":$1" '$4 ~ p"$"{f=1} END{exit !f}'; }
ensure_include(){
  mkdir -p "$SSHD_DIR"
  grep -qiE '^[[:space:]]*Include[[:space:]]+(/etc/ssh/)?sshd_config\.d/' "$SSHD_MAIN" ||
    sed -i "1i Include $SSHD_DIR/*.conf" "$SSHD_MAIN"
}
set_ssh_ports(){ # 参数：要监听的全部端口
  local conf="$SSHD_DIR/00-fast-port.conf" f p want
  ensure_include
  for f in "$SSHD_MAIN" "$SSHD_DIR"/*.conf; do
    [[ -f "$f" && "$f" != "$conf" ]] || continue
    sed -i -E 's/^([[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=]+[0-9]+)/#fast-disabled# \1/' "$f"
  done
  { echo "# Managed by $MARK"; for p in "$@"; do echo "Port $p"; done; } > "$conf"
  sshd -t || return 1
  want=$(printf '%s\n' "$@" | sort -un | paste -sd' ' -)
  [[ "$(sshd_ports_now)" == "$want" ]] || { err "生效端口与预期不符：$(sshd_ports_now)"; return 1; }
  # Ubuntu 的 ssh.socket 会接管端口，切换为常规 ssh 服务
  if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket || return 1
    rm -f /etc/systemd/system/ssh.service.d/00-socket.conf
  fi
  systemctl daemon-reload
  systemctl enable "$(ssh_unit)" >/dev/null 2>&1 || true
  systemctl restart "$(ssh_unit)" || return 1
  sleep 2
  for p in "$@"; do listening "$p" || { err "端口 $p 没有监听"; return 1; }; done
}
open_new_port(){ # 放行防火墙 / SELinux，并记录撤销命令
  local new="$1"
  if has ufw; then
    if ! ufw show added 2>/dev/null | grep -qE "^ufw allow ${new}(/tcp)?( |$)"; then
      snap_cmd after ufw delete allow "$new/tcp"
    fi
    ufw allow "$new/tcp" || return 1
  fi
  if has firewall-cmd && systemctl is-active --quiet firewalld; then
    if ! firewall-cmd --permanent --query-port="$new/tcp" >/dev/null 2>&1; then
      snap_cmd after firewall-cmd --permanent --remove-port="$new/tcp"
      snap_cmd after firewall-cmd --reload
    fi
    firewall-cmd --permanent --add-port="$new/tcp" && firewall-cmd --reload || return 1
  fi
  if has getenforce && [[ $(getenforce) != Disabled ]]; then
    has semanage || pkg_install policycoreutils-python-utils || return 1
    if semanage port -a -t ssh_port_t -p tcp "$new" 2>/dev/null; then
      snap_cmd after semanage port -d -t ssh_port_t -p tcp "$new"
    else
      semanage port -m -t ssh_port_t -p tcp "$new" || return 1
    fi
  fi
}
session_conn(){
  local p=$$ v
  while [[ "$p" =~ ^[0-9]+$ ]] && (( p > 1 )); do
    v=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p')
    [[ -n "$v" ]] && { echo "$v"; return 0; }
    p=$(awk '/^PPid:/{print $2}' "/proc/$p/status" 2>/dev/null)
  done
  return 1
}
auth_pending(){
  [[ -f "$PENDING_AUTH" ]] || return 1
  if [[ -f "$SNAP/restored" ]]; then rm -f "$PENDING_AUTH"; return 1; fi
  warn "登录方式的修改还没确认：请重新登录后选 5 确认，或选 4 回滚"
}
f2b_set_port(){ # 参数：逗号分隔的端口
  local ports="$1"
  [[ -f "$F2B_CONF" ]] || return 0
  backup_file "$F2B_CONF"
  if grep -qE '^[[:space:]]*port[[:space:]]*=' "$F2B_CONF"; then
    sed -i -E "s/^[[:space:]]*port[[:space:]]*=.*/port = $ports/" "$F2B_CONF"
  elif grep -qiE '^[[:space:]]*\[sshd\][[:space:]]*$' "$F2B_CONF"; then
    sed -i -E "/^[[:space:]]*\[[Ss][Ss][Hh][Dd]\][[:space:]]*$/a port = $ports" "$F2B_CONF"
  else
    printf '\n[sshd]\nport = %s\n' "$ports" >> "$F2B_CONF"
  fi
  # Fail2ban 原本没运行或已卸载时，只改配置
  if has fail2ban-client && systemctl is-active --quiet fail2ban; then
    fail2ban-client -t && systemctl restart fail2ban && f2b_wait || return 1
    ok "Fail2ban 端口已同步：$ports"
  else
    warn "Fail2ban 未运行，仅更新了配置文件"
  fi
}
snap_ssh_port(){ # 参数：说明 当前端口...
  local label="$1" f p; shift
  snap_begin "$label" || return 1
  for f in "$SSHD_MAIN" "$SSHD_DIR"/*.conf "$SSHD_DIR/00-fast-port.conf" \
           /etc/systemd/system/ssh.service.d/00-socket.conf "$F2B_CONF"; do
    if [[ -f "$f" || "$f" == "$SSHD_DIR/00-fast-port.conf" ]]; then snap_file "$f" || return 1; fi
  done
  if has ufw; then
    for p in "$@"; do snap_cmd before ufw allow "$p/tcp"; done
  fi
  snap_cmd reload mkdir -p /run/sshd
  snap_cmd reload systemctl daemon-reload
  if systemctl is-active --quiet ssh.socket; then
    snap_cmd reload systemctl disable --now "$(ssh_unit)"
    snap_cmd reload systemctl enable --now ssh.socket
  else
    snap_cmd reload systemctl restart "$(ssh_unit)"
  fi
  snap_cmd reload systemctl try-restart fail2ban
}
change_ssh_port(){
  ssh_ready || return 1
  auth_pending && return 1
  local ports new p olds=() all=()
  ports=$(sshd_ports_now)
  IFS=' ' read -r -a olds <<< "$ports"
  info "当前配置的 SSH 端口：$ports"
  ask "输入新端口（建议 10000-65535，回车取消）： " || return
  new="$REPLY"
  [[ -n "$new" ]] || return 0
  [[ "$new" =~ ^[1-9][0-9]{0,4}$ ]] && (( new <= 65535 )) || { err "端口无效"; return 1; }
  all=("${olds[@]}")
  if [[ " $ports " == *" $new "* ]]; then
    (( ${#olds[@]} > 1 )) || { err "与当前端口相同"; return 1; }
    warn "配置里已经有 $new，将重启 SSH 让它生效"
  else
    ! listening "$new" || { err "端口 $new 已被占用"; return 1; }
    all+=("$new")
  fi
  if grep -qiE '^[[:space:]]*ListenAddress[[:space:]]+(\[[^]]+\]|[^:[:space:]]+):[0-9]+' "$SSHD_MAIN" "$SSHD_DIR"/*.conf 2>/dev/null; then
    err "ListenAddress 中写死了端口，请手动修改后再试"; return 1
  fi
  warn "请先在商家面板/安全组放行 TCP $new。NAT VPS 要确认外部端口转发到内部的 $new。"
  confirm "已经确认，继续？" || return 0

  snap_ssh_port "开启 SSH 新端口 $new" "${olds[@]}" || return 1
  snap_cmd after rm -f "$PENDING_PORT"
  open_new_port "$new" || { err "放行新端口失败"; snap_finish; run_restore; return 1; }
  snap_finish
  arm_rollback 5 || { err "无法启动自动回滚保护，取消修改"; run_restore; return 1; }
  set_ssh_ports "${all[@]}" || { run_restore && disarm_rollback; return 1; }
  echo "$new" > "$PENDING_PORT"
  disarm_rollback   # 旧端口仍开着，不会锁在外面，不需要限时
  f2b_set_port "$(IFS=,; echo "${all[*]}")" || warn "Fail2ban 端口同步失败，请检查 journalctl -u fail2ban"
  ok "已同时监听：${all[*]}"
  echo
  warn "下一步：断开连接 → 用端口 $new 重新登录 → 运行 fast → 3 → 5 确认。"
  warn "新端口连不上时，仍可用原端口登录，选 4 回滚。"
}
confirm_ssh(){
  ssh_ready || return 1
  local conn cur ports p olds=() others=()
  if [[ -f "$PENDING_AUTH" && -f "$SNAP/restored" ]]; then
    rm -f "$PENDING_AUTH"; warn "确认超时，登录方式已经自动回滚"; return 1
  fi
  conn=$(session_conn) || { err "识别不到当前 SSH 连接，请通过 SSH 登录后确认（VNC 控制台不行）"; return 1; }
  cur=$(awk '{print $4}' <<< "$conn")

  if [[ -f "$PENDING_AUTH" ]]; then
    [[ "$conn" != "$(cat "$PENDING_AUTH")" ]] || { err "这还是修改前的连接。请断开，重新登录后再确认"; return 1; }
    disarm_rollback
    [[ -f "$SNAP/restored" ]] && { rm -f "$PENDING_AUTH"; warn "确认超时，已经自动回滚"; return 1; }
    rm -f "$PENDING_AUTH"; ok "新的登录方式已确认保留"
    return 0
  fi

  ports=$(sshd_ports_now)
  IFS=' ' read -r -a olds <<< "$ports"
  if (( ${#olds[@]} < 2 )); then rm -f "$PENDING_PORT"; info "当前只有端口 $ports，没有需要确认的设置"; return 0; fi
  [[ " $ports " == *" $cur "* ]] || { err "当前连接端口 $cur 不在配置中（$ports）"; return 1; }
  if [[ -f "$PENDING_PORT" && "$cur" != "$(cat "$PENDING_PORT")" ]]; then
    err "当前连接走的是端口 $cur。请断开，改用端口 $(cat "$PENDING_PORT") 登录后再确认"; return 1
  fi
  for p in "${olds[@]}"; do [[ "$p" == "$cur" ]] || others+=("$p"); done
  info "当前连接走的是端口 $cur，确认后只保留它，关闭：${others[*]}"
  confirm "继续？" || return 0

  snap_ssh_port "关闭旧 SSH 端口，保留 $cur" "${olds[@]}" || return 1
  snap_finish
  arm_rollback 5 || { err "无法启动自动回滚保护，取消修改"; return 1; }
  if ! set_ssh_ports "$cur" || ! f2b_set_port "$cur"; then
    err "设置失败，恢复为修改前的状态"
    run_restore && disarm_rollback
    return 1
  fi
  disarm_rollback
  [[ -f "$SNAP/restored" ]] && { warn "操作超时，已经自动回滚"; return 1; }
  rm -f "$PENDING_PORT"
  ok "现在只使用端口 $cur"
  if has ufw && confirm "删除旧端口（${others[*]}）的 UFW 放行规则？"; then
    for p in "${others[@]}"; do
      ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
      ufw delete allow "$p" >/dev/null 2>&1 || true
    done
    ufw status numbered
  fi
}
ssh_auth(){
  ssh_ready || return 1
  auth_pending && return 1
  echo "1. 仅密钥登录（禁用密码，推荐）"
  echo "2. 密码登录（密钥仍可用）"
  echo "0. 取消"
  ask "请选择： " || return
  local mode="$REPLY" user home group keyfile tmp key="" want
  [[ "$mode" == 1 || "$mode" == 2 ]] || return 0
  ask "登录用户名 [root]： " || return
  user="${REPLY:-root}"
  id "$user" >/dev/null 2>&1 || { err "用户不存在"; return 1; }
  home=$(getent passwd "$user" | cut -d: -f6)
  group=$(id -gn "$user")
  keyfile="$home/.ssh/authorized_keys"

  if [[ "$mode" == 1 ]]; then
    info "在你自己的电脑上生成密钥：ssh-keygen -t ed25519"
    info "然后复制 .pub 文件里的整行内容（不要粘贴私钥）"
    ask "粘贴公钥（已添加过可直接回车）： " || return
    key="${REPLY%$'\r'}"
    if [[ -n "$key" ]]; then
      tmp=$(mktemp) || return 1
      echo "$key" > "$tmp"
      if ! ssh-keygen -l -f "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; err "公钥格式错误"; return 1; fi
      rm -f "$tmp"
    elif ! ssh-keygen -l -f "$keyfile" >/dev/null 2>&1; then
      err "$user 还没有可用公钥，不能禁用密码"; return 1
    fi
  fi

  snap_begin "SSH 登录方式（$([[ $mode == 1 ]] && echo 仅密钥 || echo 密码)，用户 $user）" || return 1
  snap_file "$SSHD_MAIN"
  snap_file "$SSHD_DIR/00-fast-auth.conf"
  [[ -n "$key" ]] && snap_file "$keyfile"
  snap_cmd reload mkdir -p /run/sshd
  snap_cmd reload systemctl try-restart "$(ssh_unit)"
  snap_cmd after rm -f "$PENDING_AUTH"
  snap_finish

  if [[ "$mode" == 2 ]] && confirm "现在为 $user 设置新密码？（密码无法回滚）"; then
    passwd "$user" || { err "设置密码失败"; return 1; }
  fi
  arm_rollback 10 || { err "无法启动自动回滚保护，取消修改"; return 1; }

  if [[ -n "$key" ]]; then
    install -d -m 700 -o "$user" -g "$group" "$home/.ssh"
    touch "$keyfile"
    if ! grep -qxF -- "$key" "$keyfile"; then
      # 原文件末尾没有换行时先补一个，避免两把公钥粘在一行
      [[ -s "$keyfile" && -n "$(tail -c1 "$keyfile")" ]] && echo >> "$keyfile"
      echo "$key" >> "$keyfile"
    fi
    chown "$user:$group" "$keyfile"; chmod 600 "$keyfile"
  fi

  ensure_include
  {
    echo "# Managed by $MARK"
    echo "PubkeyAuthentication yes"
    if [[ "$mode" == 1 ]]; then
      echo "PasswordAuthentication no"
      echo "KbdInteractiveAuthentication no"
      [[ "$user" == root ]] && echo "PermitRootLogin prohibit-password"
    else
      echo "PasswordAuthentication yes"
      [[ "$user" == root ]] && echo "PermitRootLogin yes"
    fi
  } > "$SSHD_DIR/00-fast-auth.conf"
  [[ "$mode" == 1 ]] && want=no || want=yes
  if ! sshd -t || [[ "$(sshd_value passwordauthentication)" != "$want" ]] ||
     ! systemctl try-restart "$(ssh_unit)"; then
    err "配置未生效"; run_restore && disarm_rollback; return 1
  fi
  { session_conn || true; } > "$PENDING_AUTH"
  ok "登录方式已修改，等待确认"
  warn "下一步：10 分钟内断开 → 用新方式重新登录 → 运行 fast → 3 → 5 确认。"
  warn "登录不了就等 10 分钟，设置会自动还原。"
}
f2b_menu(){
  while true; do
    clear; ui_title "Fail2ban 与 SSH 安全"
    echo " 服务状态：$(systemctl is-active fail2ban 2>/dev/null || echo 未运行)"
    [[ -f "$PENDING_PORT" || -f "$PENDING_AUTH" ]] && warn "有尚未确认的设置"
    echo
    ui_item 1 "安装自定义 Fail2ban"
    ui_item 2 "更改 SSH 端口" "第 1 步：开启新端口"
    ui_item 3 "选择 SSH 密码或密钥登录"
    ui_item 4 "回滚上次设定"
    ui_item 5 "重新登录后确认" "第 2 步"
    ui_item 6 "查看 Fail2ban 状态与日志"
    ui_item 0 "返回"
    ui_rule
    ask " 请选择： " || return
    case "$REPLY" in
      1) install_fail2ban;; 2) change_ssh_port;; 3) ssh_auth;;
      4) rollback_last;; 5) confirm_ssh;; 6) fail2ban_status;; 0) return;;
      *) err "无效选项";;
    esac
    pause
  done
}

case "${1:-}" in
  ufw) ufw_menu;;
  f2b) f2b_menu;;
  *) echo "用法: security.sh ufw|f2b"; exit 1;;
esac
