#!/usr/bin/env bash
# 模块：CF 固定隧道节点（源自 vipsxin/CFTUN V2.1，适配 fast；仅 systemd）
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/ui.sh"
set -Eeuo pipefail
umask 077
DIR=/etc/cf-node
SB=cfnode-sb
CF=cfnode-tunnel
die(){ printf '%s[错误] %s%s\n' "$CR" "$*" "$C0" >&2; exit 1; }
info(){ echo "[信息] $*"; }
[[ $EUID -eq 0 ]] || die "请使用 root 运行"

check_os(){
  [[ -d /run/systemd/system ]] || die "需要 systemd 环境"
  case "$(uname -m)" in
    x86_64|amd64) BIN_ARCH=amd64 ;;
    aarch64|arm64) BIN_ARCH=arm64 ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
}
active(){ systemctl is-active --quiet "$1" 2>/dev/null; }
svc_stop(){ systemctl stop "$1" >/dev/null 2>&1 || true; }
svc_restart(){ systemctl restart "$1"; }
svc_enable(){ systemctl enable "$1" >/dev/null 2>&1; }
svc_disable(){ systemctl disable "$1" >/dev/null 2>&1 || true; }

show_link(){ [[ -s $DIR/link.txt ]] || die "尚未安装"; cat "$DIR/link.txt"; }
logs(){ journalctl -u "$SB" -u "$CF" -n 100 --no-pager; }

# 内核沿用 fast 安装的 sing-box，不另行下载
install_deps(){
  local c missing=()
  for c in curl jq ss; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  if (( ${#missing[@]} )); then apt-get update && apt-get install -y curl jq ca-certificates iproute2; fi
  SB_BIN="$(command -v sing-box || true)"
  [[ -n $SB_BIN ]] || die "请先在主菜单 5 安装 sing-box"
  CF_BIN="$(command -v cloudflared || true)"
  if [[ -z $CF_BIN ]]; then
    CF_BIN=/usr/local/bin/cloudflared
    curl -fL --retry 3 --connect-timeout 15 -o "$CF_BIN.tmp" \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${BIN_ARCH}" || die "cloudflared 下载失败"
    chmod 0755 "$CF_BIN.tmp"
    "$CF_BIN.tmp" --version >/dev/null 2>&1 || die "cloudflared 文件验证失败"
    mv -f "$CF_BIN.tmp" "$CF_BIN"
  fi
}

valid_domain(){
  local d=$1 x
  [[ ${#d} -le 253 && $d == *.* && $d =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  IFS=. read -ra parts <<< "$d"
  for x in "${parts[@]}"; do
    [[ -n $x && ${#x} -le 63 && $x =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
}

install_node(){
  check_os
  mkdir -p "$DIR"; chmod 700 "$DIR"
  old_token= old_domain= old_port= old_uuid= old_proto=1 old_v6=n
  [[ -s $DIR/tunnel.env ]] && old_token=$(sed -n 's/^TUNNEL_TOKEN=//p' "$DIR/tunnel.env" | head -n1)
  [[ -s $DIR/domain ]] && old_domain=$(head -n1 "$DIR/domain")
  if [[ -s $DIR/config.json ]] && command -v jq >/dev/null; then
    old_port=$(jq -r '.inbounds[0].listen_port // empty' "$DIR/config.json" 2>/dev/null || true)
    old_uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$DIR/config.json" 2>/dev/null || true)
    [[ $(jq -r '.inbounds[0].type // "vless"' "$DIR/config.json") == vmess ]] && old_proto=2
    jq -e '.route.rules[]? | select(.strategy=="prefer_ipv6")' "$DIR/config.json" >/dev/null 2>&1 && old_v6=y
  fi

  read -rsp "Cloudflare Tunnel Token（不显示，回车沿用已有值）: " input; echo
  token=${input:-$old_token}; unset input
  [[ $token =~ ^eyJ[A-Za-z0-9+/_=-]+$ ]] || die "Token 格式不正确，旧节点未修改"
  read -rp "节点域名 [${old_domain:-node.example.com}]: " input
  domain=${input:-$old_domain}
  valid_domain "$domain" || die "域名格式无效"
  read -rp "本地端口 [${old_port:-49210}]: " input
  port=${input:-${old_port:-49210}}
  [[ $port =~ ^[0-9]{1,5}$ ]] || die "端口格式无效"
  port=$((10#$port)); ((port>=1 && port<=65535)) || die "端口范围必须为 1-65535"
  read -rp "协议 1)VLESS  2)VMess [${old_proto}]: " input
  case ${input:-$old_proto} in 1) type=vless ;; 2) type=vmess ;; *) die "只能选择 1 或 2" ;; esac
  read -rp "出口优先 IPv6？ y/n [${old_v6}]: " input
  v6=${input:-$old_v6}; [[ $v6 =~ ^[YyNn]$ ]] || die "请输入 y 或 n"

  install_deps
  # 原端口若由当前 CFTUN 服务占用，允许原位更新；其他占用一律退出。
  listeners=$(ss -H -lnt "sport = :$port" 2>/dev/null || true)
  if [[ -n $listeners ]] && ! { active "$SB" && [[ $port == "$old_port" ]]; }; then
    echo "$listeners" >&2
    die "TCP 端口 $port 已被占用，旧服务未停止"
  fi

  WORK_DIR=$(mktemp -d)
  work=$WORK_DIR
  backup=$work/backup; mkdir -p "$backup"

  uuid=$old_uuid
  [[ $uuid =~ ^[0-9a-fA-F-]{36}$ ]] || uuid=$(cat /proc/sys/kernel/random/uuid)
  cfg=$work/config.json
  jq -n --arg type "$type" --arg uuid "$uuid" --argjson port "$port" \
    '{log:{level:"warn"},inbounds:[{type:$type,tag:"ws-in",listen:"127.0.0.1",listen_port:$port,users:[{uuid:$uuid}],transport:{type:"ws",path:"/ws"}}],outbounds:[{type:"direct",tag:"direct"}],route:{final:"direct"}}' > "$cfg"
  if [[ $v6 =~ ^[Yy]$ ]]; then
    ver=$("$SB_BIN" version | awk 'NR==1{print $3}')
    [[ $(printf '%s\n' 1.12.0 "$ver" | sort -V | head -n1) == 1.12.0 ]] || die "IPv6 优先需要 sing-box >=1.12.0，当前 $ver"
    jq '.dns={servers:[{type:"local",tag:"local"}]} | .route.default_domain_resolver={server:"local",strategy:"prefer_ipv6"} | .route.rules=[{action:"sniff"},{action:"resolve",strategy:"prefer_ipv6"}]' "$cfg" > "$work/cfg2"
    mv "$work/cfg2" "$cfg"
  fi
  "$SB_BIN" check -c "$cfg" || die "配置校验失败，旧配置未覆盖"

    cat > "$work/$SB.service" <<UNIT
[Unit]
Description=CFTUN sing-box Node
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStart=$SB_BIN run -c $DIR/config.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
UNIT
    cat > "$work/$CF.service" <<UNIT
[Unit]
Description=CFTUN Cloudflare Tunnel
After=network-online.target $SB.service
Wants=network-online.target
Requires=$SB.service
[Service]
Type=simple
EnvironmentFile=$DIR/tunnel.env
ExecStart=$CF_BIN tunnel --no-autoupdate run
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT
  
  # 备份旧配置及服务文件，用于启动验证失败时回滚。
  for f in config.json tunnel.env domain uuid link.txt; do [[ -e $DIR/$f ]] && cp -a "$DIR/$f" "$backup/$f"; done
  for f in "$SB" "$CF"; do [[ -e /etc/systemd/system/$f.service ]] && cp -a "/etc/systemd/system/$f.service" "$backup/$f.service"; done
  had_old=no; [[ -s $backup/config.json ]] && had_old=yes

  rollback(){
    warn_msg="新节点启动/隧道验证失败，恢复旧配置"
    echo "[回滚] $warn_msg" >&2
    svc_stop "$CF"; svc_stop "$SB"
    for f in config.json tunnel.env domain uuid link.txt; do
      if [[ -e $backup/$f ]]; then install -m 600 "$backup/$f" "$DIR/$f"; else rm -f "$DIR/$f"; fi
    done
    for f in "$SB" "$CF"; do
      if [[ -e $backup/$f.service ]]; then install -m 644 "$backup/$f.service" "/etc/systemd/system/$f.service"; else rm -f "/etc/systemd/system/$f.service"; fi
    done
    systemctl daemon-reload
    if [[ $had_old == yes ]]; then
      svc_enable "$SB" || true; svc_enable "$CF" || true
      svc_restart "$SB" >/dev/null 2>&1 || true
      svc_restart "$CF" >/dev/null 2>&1 || true
    else
      svc_disable "$SB"; svc_disable "$CF"
    fi
  }

  install -m 600 "$cfg" "$DIR/config.new"
  printf 'TUNNEL_TOKEN=%s\n' "$token" > "$work/tunnel.env"
  printf '%s\n' "$domain" > "$work/domain"
  printf '%s\n' "$uuid" > "$work/uuid"
  mv -f "$DIR/config.new" "$DIR/config.json"
  install -m 600 "$work/tunnel.env" "$DIR/tunnel.env"
  install -m 600 "$work/domain" "$DIR/domain"
  install -m 600 "$work/uuid" "$DIR/uuid"
  install -m 644 "$work/$SB.service" "/etc/systemd/system/$SB.service"
  install -m 644 "$work/$CF.service" "/etc/systemd/system/$CF.service"
  systemctl daemon-reload

  if ! svc_enable "$SB" || ! svc_enable "$CF" || ! svc_restart "$SB"; then rollback; die "Sing-box 启动失败，已执行回滚"; fi
  listening=no
  for _ in $(seq 1 20); do
    if ss -H -lnt "sport = :$port" 2>/dev/null | grep -q .; then listening=yes; break; fi
    sleep 1
  done
  if [[ $listening != yes ]]; then rollback; die "Sing-box 未监听端口，已执行回滚"; fi
  if ! svc_restart "$CF"; then rollback; die "Cloudflared 启动失败，已执行回滚"; fi
  connected=no
  for _ in $(seq 1 45); do
    tunnel_log="$(journalctl -u "$CF" --since "2 minutes ago" --no-pager 2>/dev/null || true)"
    if grep -q "Registered tunnel connection" <<< "$tunnel_log"; then connected=yes; break; fi
    active "$CF" || break
    sleep 1
  done
  if [[ $connected != yes ]]; then rollback; die "45 秒内隧道未连接，已执行回滚；请检查 Token 和日志"; fi

  if [[ $type == vless ]]; then
    link="vless://${uuid}@${domain}:443?encryption=none&security=tls&sni=${domain}&type=ws&host=${domain}&path=%2Fws#${domain}"
  else
    data=$(jq -nc --arg d "$domain" --arg id "$uuid" '{v:"2",ps:$d,add:$d,port:"443",id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$d,path:"/ws",tls:"tls",sni:$d}')
    link="vmess://$(printf %s "$data" | base64 -w0)"
  fi
  printf '%s\n' "$link" > "$DIR/link.txt"
  chmod 600 "$DIR/"{config.json,tunnel.env,domain,uuid,link.txt}
  info "安装/更新成功"
  echo "Cloudflare Public Hostname：$domain  ->  HTTP://localhost:$port"
  echo "节点链接："; echo "$link"
  echo "链接已保存：$DIR/link.txt"
}

uninstall_node(){
  read -rp "确定卸载 CFTUN 服务和配置？输入 YES 确认: " answer
  [[ $answer == YES ]] || { echo "已取消"; return; }
  svc_stop "$CF"; svc_stop "$SB"
  svc_disable "$CF"; svc_disable "$SB"
  rm -f "/etc/systemd/system/$CF.service" "/etc/systemd/system/$SB.service"
  systemctl daemon-reload
  rm -rf "$DIR"
  info "CFTUN 服务和配置已卸载；sing-box/cloudflared 程序保留，Cloudflare 后台隧道需自行删除"
}
state_line(){
  local st="未安装"
  [[ -f /etc/systemd/system/$2.service ]] && st="$(systemctl is-active "$2" 2>/dev/null || true)"
  local color="$CR"; [[ $st == active ]] && color="$CG"
  printf ' %s：%s%s%s\n' "$1" "$color" "$st" "$C0"
}
# 在子 shell 中执行，失败时回到菜单而不是退出
act(){
  set +e
  ( set -e; trap '[[ -n "${WORK_DIR:-}" ]] && rm -rf "$WORK_DIR"' EXIT; "$@" )
  set -e
  read -r -p " 按回车键继续..." _ || true
}
menu(){
  local n
  while true; do
    clear || true; ui_title "CF 固定隧道节点"
    state_line "节点" "$SB"; state_line "隧道" "$CF"
    [[ -s $DIR/domain ]] && echo " 域名：$(head -n1 "$DIR/domain")"
    echo
    ui_item 1 "安装/修改配置"
    ui_item 2 "查看节点链接"
    ui_item 3 "查看日志"
    ui_item 4 "重启服务"
    ui_item 5 "卸载"
    ui_item 0 "返回"
    ui_rule
    read -r -p " 请选择： " n || return 0
    case $n in
      1) act install_node ;; 2) act show_link ;; 3) act logs ;;
      4) act systemctl restart "$SB" "$CF" ;; 5) act uninstall_node ;; 0) return 0 ;;
    esac
  done
}
check_os
menu
