#!/usr/bin/env bash
# 模块：Caddy（移植自 caddy-main，Caddy Manager V2.4 (fixed: static site root returned "File not found."; fixed: umask broke /etc/caddy permissions; menu exit on error)
# Debian 12/13, Ubuntu 22.04/24.04; separate website and File Browser domains.
# PHP uses the newest stable version available from the configured OS APT repositories.
set -Eeuo pipefail
IFS=$'\n\t'
umask 022

VERSION="2.4"
APP="caddy-manager"
BASE="/var/lib/${APP}"
LOG_DIR="/var/log/${APP}"
BACKUP_DIR="/var/backups/${APP}"
SITES_DIR="/etc/caddy/sites"
CADDYFILE="/etc/caddy/Caddyfile"
PASS_FILE="/root/filebrowser-password.txt"
FB_APP="filebrowser-quantum"
FB_USER="fbquantum"
FB_GROUP="www-data"
FB_DIR="/opt/${FB_APP}"
FB_STATE="/var/lib/${FB_APP}"
FB_CONFIG="${FB_DIR}/config.yaml"
FB_DB="${FB_STATE}/filebrowser.sqlite"
FB_BIN="/usr/local/bin/${FB_APP}"
FB_PORT_DEFAULT="8081"
FB_VERSION="${FB_VERSION:-2.1.0-stable}"
PHP_UPLOAD_MB="${PHP_UPLOAD_MB:-64}"

[[ $EUID -eq 0 ]] || { echo "请使用 root 运行"; exit 1; }
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/ui.sh"
mkdir -p "$BASE" "$LOG_DIR" "$BACKUP_DIR" "$SITES_DIR"
chmod 700 "$BACKUP_DIR"
# Repair directories left unreadable by earlier versions (umask 027).
for d in /etc/caddy /var/www /etc/php; do
  [[ ! -d "$d" ]] || chmod a+rX "$d"
done
[[ ! -d /etc/php ]] || chmod -R a+rX /etc/php
LOG_FILE="$LOG_DIR/caddy-manager-$(date +%F).log"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
# Keep the last seven calendar days of logs (today plus six previous dates).
find "$LOG_DIR" -maxdepth 1 -type f -name 'caddy-manager-*.log' -mtime +6 -delete 2>/dev/null || true
exec > >(tee -a "$LOG_FILE") 2>&1

C_CYAN='\033[0;36m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'; C_RED='\033[0;31m'; C_RESET='\033[0m'
info(){ printf "${C_CYAN}[信息]${C_RESET} %s\n" "$*"; }
ok(){ printf "${C_GREEN}[完成]${C_RESET} %s\n" "$*"; }
warn(){ printf "${C_YELLOW}[注意]${C_RESET} %s\n" "$*"; }
err(){ printf "${C_RED}[错误]${C_RESET} %s\n" "$*" >&2; }
has(){ command -v "$1" >/dev/null 2>&1; }
run(){ set +e; ( set -e; "$@" ); local rc=$?; set -e; (( rc == 0 )) || warn "操作未完成（退出码 $rc）"; }
ask(){ read -r -p "$1" REPLY || return 1; }
confirm(){ ask "$1 [y/N]: " || return 1; [[ "$REPLY" =~ ^[Yy]$ ]]; }
pause(){ echo; ask "按回车返回..." || true; }
need_root(){ [[ $EUID -eq 0 ]] || { err "请使用 root 运行"; exit 1; }; }
backup(){ local f="$1"; [[ -e "$f" ]] || return 0; cp -a "$f" "$BACKUP_DIR/$(basename "$f").$(date +%Y%m%d-%H%M%S).bak"; }
valid_domain(){ [[ "${1,,}" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
normalize_domain(){ printf '%s' "${1,,}" | sed 's/\.$//'; }

need_root
[[ -r /etc/os-release ]] || { err "无法读取 /etc/os-release"; exit 1; }
. /etc/os-release
case "${ID:-}" in
  debian) [[ "${VERSION_ID%%.*}" == "12" || "${VERSION_ID%%.*}" == "13" ]] || { err "支持 Debian 12/13"; exit 1; } ;;
  ubuntu) [[ "${VERSION_ID:-}" == "22.04" || "${VERSION_ID:-}" == "24.04" ]] || { err "支持 Ubuntu 22.04/24.04"; exit 1; } ;;
  *) err "当前支持 Debian 12/13、Ubuntu 22.04/24.04"; exit 1 ;;
esac
has apt-get || { err "需要 APT"; exit 1; }
export DEBIAN_FRONTEND=noninteractive

apt_install(){ apt-get -o DPkg::Lock::Timeout=300 install -y "$@"; }
ensure_base(){ apt-get update && apt_install curl ca-certificates gnupg dnsutils openssl acl iproute2; }

public_ipv4(){
  curl -4fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || true
}
public_ipv6(){
  curl -6fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true
}
dns_report(){
  local domain="${1:?dns_report 缺少域名参数}" pub4 pub6 resolved4 resolved6
  pub4="$(public_ipv4)"; pub6="$(public_ipv6)"
  resolved4="$(dig +short A "$domain" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+$' | sort -u || true)"
  resolved6="$(dig +short AAAA "$domain" @1.1.1.1 2>/dev/null | grep ':' | sort -u || true)"
  echo
  echo "========== DNS 检测：$domain =========="
  echo "公网 IPv4：${pub4:-获取失败}"
  echo "A 记录：${resolved4:-无}"
  echo "公网 IPv6：${pub6:-未检测到/不可用}"
  echo "AAAA 记录：${resolved6:-无}"
  if [[ -n "$resolved4" && -n "$pub4" ]] && grep -Fxq "$pub4" <<< "$resolved4"; then
    ok "A 记录包含本机公网 IPv4"
  else
    warn "A 记录未匹配本机公网 IPv4"
  fi
  if [[ -n "$resolved6" ]]; then
    if [[ -n "$pub6" ]] && grep -Fxq "$pub6" <<< "$resolved6"; then
      ok "AAAA 记录包含本机公网 IPv6"
    else
      warn "存在 AAAA 记录，但未匹配本机检测到的公网 IPv6；可能导致部分访问失败"
    fi
  else
    info "没有 AAAA 记录；若服务器不使用公网 IPv6，这是正常的"
  fi
  if [[ -z "$resolved4" ]]; then
    return 1
  fi
  if [[ -z "$pub4" ]] || ! grep -Fxq "$pub4" <<< "$resolved4"; then
    return 2
  fi
  if [[ -n "$resolved6" ]] && { [[ -z "$pub6" ]] || ! grep -Fxq "$pub6" <<< "$resolved6"; }; then
    return 3
  fi
  return 0
}
check_ports(){
  local p
  for p in 80 443; do
    if ss -H -ltn "( sport = :$p )" 2>/dev/null | grep -q .; then
      info "TCP $p 已有监听："
      ss -ltnp "( sport = :$p )" 2>/dev/null || true
    else info "TCP $p 当前没有监听"; fi
  done
  if has ufw; then ufw status verbose || true; else info "未安装 UFW"; fi
  info "请同时检查 VPS 云安全组：TCP 80、443 入站必须放行。"
}
check_domain_ready(){
  local d="$1" rc=0
  dns_report "$d" || rc=$?
  check_ports
  if (( rc == 1 )); then
    err "没有检测到 A 记录。请先创建 A 记录，暂不申请证书。"
    return 1
  elif (( rc == 2 )); then
    warn "A 记录未匹配本机公网 IPv4。若使用 Cloudflare 橙云代理，公共 DNS 返回的是 Cloudflare IP，而不是源站 IP。"
    confirm "你是否已确认 Cloudflare 代理/转发指向本 VPS，并允许继续申请证书？" || return 1
  elif (( rc == 3 )); then
    err "AAAA 记录未匹配本机公网 IPv6。建议删除错误 AAAA 记录，或先修复 IPv6 后再继续。"
    return 1
  fi
  return 0
}

ensure_caddy(){
  if has caddy; then
    info "检测到 Caddy：$(caddy version 2>/dev/null | head -1)"
    return 0
  fi
  info "添加 Caddy 官方 APT 软件源"
  install -d -m 0755 /usr/share/keyrings
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    -o /etc/apt/sources.list.d/caddy-stable.list
  chmod 0644 /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
  apt-get update
  apt_install caddy
}
start_caddy(){
  local busy
  busy="$(ss -H -ltnup '( sport = :80 or sport = :443 )' 2>/dev/null | grep -v '"caddy"' || true)"
  if [[ -n "$busy" ]]; then
    err "80/443 端口被其他程序占用，Caddy 无法启动："
    printf '%s\n' "$busy"
    return 1
  fi
  if ! runuser -u caddy -- test -r "$CADDYFILE"; then
    err "caddy 用户无法读取 $CADDYFILE，请检查目录权限"
    namei -l "$CADDYFILE" || true
    return 1
  fi
  systemctl enable caddy || return 1
  systemctl reset-failed caddy 2>/dev/null || true
  if ! { systemctl reload-or-restart caddy && systemctl is-active --quiet caddy; }; then
    err "Caddy 启动失败，最近日志如下："
    journalctl -u caddy -n 30 --no-pager || true
    return 1
  fi
}
ensure_caddy_import(){
  install -d -o root -g caddy -m 0750 "$SITES_DIR" 2>/dev/null || install -d -m 0755 "$SITES_DIR"
  touch "$CADDYFILE"
  if ! grep -Eq '^[[:space:]]*import[[:space:]]+/etc/caddy/sites/\*\.caddy' "$CADDYFILE"; then
    backup "$CADDYFILE"
    printf '\n# Caddy Manager: managed site snippets\nimport %s/*.caddy\n' "$SITES_DIR" >> "$CADDYFILE"
  fi
}
php_fpm_info(){
  local unit sock ver
  unit="$(systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null | awk '$1 ~ /^php[0-9.]+-fpm.service$/ {print $1}' | sort -V | tail -1)"
  [[ -n "$unit" ]] || return 1
  ver="${unit#php}"; ver="${ver%-fpm.service}"
  sock="/run/php/php${ver}-fpm.sock"
  printf '%s|%s|%s\n' "$unit" "$ver" "$sock"
}
install_caddy_php(){
  local domain site root info_php unit ver sock snippet tmp
  ask "输入网站域名（例如 as.wwee.top）： " || return
  domain="$(normalize_domain "$REPLY")"
  valid_domain "$domain" || { err "域名格式不正确"; return 1; }
  ensure_base || return 1
  check_domain_ready "$domain" || return 1
  ask "网站目录名称（默认 site）： " || return
  site="${REPLY:-site}"
  [[ "$site" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$site" != "." && "$site" != ".." ]] || { err "目录名称不合法"; return 1; }
  root="/var/www/$site"
  [[ ! -e "$root" || -d "$root" ]] || { err "$root 已存在且不是目录"; return 1; }
  if [[ -f "$SITES_DIR/$domain.caddy" ]]; then
    warn "站点配置已存在：$SITES_DIR/$domain.caddy"
    confirm "备份并替换这个域名的配置？" || return
    backup "$SITES_DIR/$domain.caddy"
  fi
  ensure_caddy || return 1
  info "安装系统 APT 源提供的最新稳定 PHP-FPM 及常用扩展"
  apt-get update
  apt_install php-fpm php-cli php-curl php-gd php-mbstring php-xml php-zip php-intl php-bcmath php-mysql || return 1
  info_php="$(php_fpm_info)" || { err "未找到 PHP-FPM systemd 服务"; return 1; }
  IFS='|' read -r unit ver sock <<< "$info_php"
  [[ "$PHP_UPLOAD_MB" =~ ^[1-9][0-9]*$ ]] || { err "PHP_UPLOAD_MB 必须是正整数"; return 1; }
  printf 'upload_max_filesize=%sM\npost_max_size=%sM\n' "$PHP_UPLOAD_MB" "$PHP_UPLOAD_MB" > "/etc/php/$ver/fpm/conf.d/99-caddy-manager.ini"
  systemctl enable --now "$unit" || return 1
  systemctl restart "$unit" || return 1
  id caddy >/dev/null 2>&1 && usermod -aG www-data caddy
  install -d -m 0755 /var/www
  install -d -o www-data -g www-data -m 0755 "$root"
  if ! find "$root" -maxdepth 1 -type f \( -name index.html -o -name index.htm -o -name index.php \) -print -quit | grep -q .; then
    cat > "$root/index.html" <<HTML
<!doctype html>
<html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${domain}</title>
<body style="font:17px/1.7 Inter,-apple-system,'Segoe UI','PingFang SC','Microsoft YaHei',sans-serif;text-align:left;max-width:760px;margin:12vh auto;padding:24px">
<h1>网站部署成功</h1><p>域名：${domain}</p><p>Caddy + PHP-FPM 已安装。</p>
<p>这是默认测试首页，可以替换为你自己的网站程序。</p>
</body></html>
HTML
    chown www-data:www-data "$root/index.html"; chmod 0644 "$root/index.html"
  fi
  # PHP smoke-test endpoint; remove after successful local test.
  cat > "$root/.caddy-php-test.php" <<'PHP'
<?php header('Content-Type: text/plain; charset=utf-8'); echo "PHP-FPM OK: " . PHP_VERSION . PHP_EOL;
PHP
  chown www-data:www-data "$root/.caddy-php-test.php"; chmod 0644 "$root/.caddy-php-test.php"
  ensure_caddy_import || return 1
  snippet="$SITES_DIR/$domain.caddy"
  tmp="$(mktemp "$SITES_DIR/.${domain}.XXXXXX")"
  # 静态站点（没有 index.php）只把 *.php 交给 PHP-FPM，首页直接由 file_server 提供。
  local php_block="    php_fastcgi unix/${sock}"
  if [[ ! -f "$root/index.php" ]]; then
    php_block="    @php path *.php"$'\n'"    php_fastcgi @php unix/${sock}"
  fi
  cat > "$tmp" <<CADDY
${domain} {
    root * ${root}
    encode zstd gzip
${php_block}
    file_server
}
CADDY
  caddy fmt --overwrite "$tmp"
  install -o root -g caddy -m 0640 "$tmp" "$snippet"
  rm -f "$tmp"
  if ! caddy validate --adapter caddyfile --config "$CADDYFILE"; then
    err "Caddy 配置验证失败。保留备份并恢复刚才的站点片段。"
    rm -f "$snippet"
    return 1
  fi
  start_caddy || return 1
  sleep 2
  if curl -kfsSL --connect-timeout 5 --max-time 20 \
      --resolve "${domain}:80:127.0.0.1" --resolve "${domain}:443:127.0.0.1" \
      "http://${domain}/.caddy-php-test.php" | grep -q 'PHP-FPM OK'; then
    rm -f "$root/.caddy-php-test.php"
    ok "PHP-FPM 本机测试成功，临时测试文件已删除"
  else
    warn "PHP-FPM 本机测试未通过；临时测试文件保留在 $root/.caddy-php-test.php 供排查，排查后请删除"
  fi
  ok "Caddy + PHP 安装完成"
  echo "网站域名：https://$domain"
  echo "网站目录：$root"
  echo "PHP 版本：$ver（APT 当前稳定仓库版本）"
  echo "站点配置：$snippet"
  echo "证书申请由 Caddy 自动进行；请稍后在「Caddy 管理中心」查看证书状态。"
}

install_filebrowser(){
  local domain root port arch asset tmp fbkey fbpass snippet conf_tmp
  ask "输入 File Browser 独立域名（例如 fb.wwee.top）： " || return
  domain="$(normalize_domain "$REPLY")"
  valid_domain "$domain" || { err "域名格式不正确"; return 1; }
  ensure_base || return 1
  check_domain_ready "$domain" || return 1
  if ! has caddy; then
    err "尚未安装 Caddy。请先执行「安装 Caddy + PHP」，或先安装 Caddy。"
    return 1
  fi
  if systemctl is-active --quiet "$FB_APP" 2>/dev/null; then
    warn "File Browser 已在运行；为避免覆盖现有数据库，取消重复安装。"
    return 1
  fi
  if [[ -e "$SITES_DIR/$domain.caddy" ]]; then
    err "域名站点片段已存在：$SITES_DIR/$domain.caddy。为避免覆盖现有网站，停止安装。"
    return 1
  fi
  ask "File Browser 本机端口（默认 ${FB_PORT_DEFAULT}）： " || return
  port="${REPLY:-$FB_PORT_DEFAULT}"
  [[ "$port" =~ ^[0-9]+$ ]] && ((port>=1024 && port<=65535)) || { err "端口必须为 1024-65535"; return 1; }
  if ss -H -ltn "( sport = :$port )" 2>/dev/null | grep -q .; then err "端口 $port 已被占用"; return 1; fi
  case "$(uname -m)" in
    x86_64|amd64) asset="linux-amd64-filebrowser" ;;
    aarch64|arm64) asset="linux-arm64-filebrowser" ;;
    armv7l) asset="linux-armv7-filebrowser" ;;
    *) err "不支持的 CPU 架构：$(uname -m)"; return 1 ;;
  esac
  if [[ -e "$FB_CONFIG" || -e "$FB_DB" ]]; then
    err "检测到已有 File Browser 数据/配置。为防止覆盖，停止安装；请使用现有管理功能或先手动备份。"
    return 1
  fi
  info "下载 File Browser Quantum ${FB_VERSION}"
  tmp="$(mktemp)"
  if ! curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "https://github.com/gtsteffaniak/filebrowser/releases/download/v${FB_VERSION}/${asset}"; then
    rm -f "$tmp"; err "下载 File Browser 失败"; return 1
  fi
  [[ "$(head -c 4 "$tmp")" == $'\x7fELF' ]] || { rm -f "$tmp"; err "下载文件不是有效 ELF"; return 1; }
  getent group "$FB_GROUP" >/dev/null || { rm -f "$tmp"; err "缺少 www-data 用户组"; return 1; }
  id "$FB_USER" >/dev/null 2>&1 || useradd --system --no-create-home --home-dir "$FB_STATE" --shell /usr/sbin/nologin --gid "$FB_GROUP" "$FB_USER"
  install -d -o root -g "$FB_GROUP" -m 0750 "$FB_DIR"
  install -d -o "$FB_USER" -g "$FB_GROUP" -m 2770 "$FB_STATE" "$FB_STATE/cache"
  install -o root -g root -m 0755 "$tmp" "$FB_BIN"; rm -f "$tmp"
  fbkey="$(openssl rand -hex 32)"
  fbpass="$(openssl rand -hex 16)"
  root="/var/www"
  install -d -m 0755 "$root"
  # Store app config and a private initial credential record.
  cat > "$FB_CONFIG" <<YAML
http:
  listen: "127.0.0.1"
  port: ${port}
  baseURL: "/"
  trustProxyHeaders: true
  trustedProxies:
    - "127.0.0.1"
server:
  database:
    path: "${FB_DB}"
  cacheDir: "${FB_STATE}/cache"
  sources:
    - name: "服务器网站文件"
      path: "${root}"
      config:
        defaultEnabled: true
        defaultPermissions:
          view: true
          download: true
          modify: true
          create: true
          delete: true
auth:
  adminUsername: "admin"
  key: "${fbkey}"
  methods:
    password:
      enabled: true
frontend:
  name: "服务器文件管理"
YAML
  chown root:"$FB_GROUP" "$FB_CONFIG"; chmod 0640 "$FB_CONFIG"
  cat > "/etc/systemd/system/${FB_APP}.service" <<UNIT
[Unit]
Description=File Browser Quantum
After=network.target
Wants=network.target
[Service]
User=${FB_USER}
Group=${FB_GROUP}
UMask=0002
WorkingDirectory=${FB_DIR}
ExecStart=${FB_BIN} -c ${FB_CONFIG}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${root} ${FB_STATE}
[Install]
WantedBy=multi-user.target
UNIT
  chmod 0644 "/etc/systemd/system/${FB_APP}.service"
  # Set the chosen initial password for the first start only. Remove the drop-in
  # immediately afterwards so later UI password changes are not overwritten.
  install -d -m 0755 "/etc/systemd/system/${FB_APP}.service.d"
  printf '[Service]\nEnvironment=FILEBROWSER_ADMIN_PASSWORD=%s\n' "$fbpass" > "/etc/systemd/system/${FB_APP}.service.d/10-initial-password.conf"
  chmod 0600 "/etc/systemd/system/${FB_APP}.service.d/10-initial-password.conf"
  systemctl daemon-reload
  systemctl enable --now "$FB_APP" || { err "File Browser 服务启动失败"; journalctl -u "$FB_APP" -n 40 --no-pager || true; return 1; }
  local healthy=0
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then healthy=1; break; fi
    sleep 1
  done
  if (( ! healthy )); then
    err "File Browser 本机健康检查失败。请查看 journalctl -u $FB_APP"
    journalctl -u "$FB_APP" -n 40 --no-pager || true
    return 1
  fi
  rm -f "/etc/systemd/system/${FB_APP}.service.d/10-initial-password.conf"
  rmdir --ignore-fail-on-non-empty "/etc/systemd/system/${FB_APP}.service.d" 2>/dev/null || true
  systemctl daemon-reload
  systemctl restart "$FB_APP" || { err "移除临时密码环境变量后服务重启失败"; return 1; }
  # Shared web-root ACL policy:
  # - File Browser (fbquantum): read/write/create/delete in managed website files.
  # - Caddy: read files and traverse directories, never write website content.
  # - PHP-FPM (www-data): read files and traverse directories; its group ACL
  #   is inherited by every new upload so PHP sites can serve uploaded assets.
  # Default ACLs are applied to every existing directory to cover future uploads.
  if [[ -d "$root" ]]; then
    setfacl -m "u:${FB_USER}:rwx,u:caddy:rx,g:www-data:rx" "$root"
    setfacl -m "d:u:${FB_USER}:rwx,d:u:caddy:rx,d:g:www-data:rx" "$root"
    setfacl -R -P -m "u:${FB_USER}:rwX,u:caddy:r-X,g:www-data:r-X" "$root"
    find "$root" -type d -exec setfacl -m "d:u:${FB_USER}:rwx,d:u:caddy:rx,d:g:www-data:rx" {} +
    # Verify the two web-serving identities can traverse the web root.
    runuser -u caddy -- test -x "$root" || { err "Caddy 无法进入网站目录 $root，权限设置失败"; return 1; }
    runuser -u www-data -- test -x "$root" || { err "PHP-FPM(www-data) 无法进入网站目录 $root，权限设置失败"; return 1; }
    ok "网站权限已设置：File Browser 可写；Caddy/PHP-FPM 可读；新上传文件自动继承权限"
  fi
  ensure_caddy_import || return 1
  snippet="$SITES_DIR/$domain.caddy"
  conf_tmp="$(mktemp "$SITES_DIR/.${domain}.XXXXXX")"
  cat > "$conf_tmp" <<CADDY
${domain} {
    encode zstd gzip
    reverse_proxy 127.0.0.1:${port}
}
CADDY
  caddy fmt --overwrite "$conf_tmp"
  install -o root -g caddy -m 0640 "$conf_tmp" "$snippet"
  rm -f "$conf_tmp"
  if ! caddy validate --adapter caddyfile --config "$CADDYFILE"; then
    rm -f "$snippet"
    err "Caddy 配置验证失败；File Browser 服务已安装但未配置域名代理"
    return 1
  fi
  start_caddy || return 1
  install -m 0600 /dev/null "$PASS_FILE"
  cat > "$PASS_FILE" <<PASS
File Browser 初始登录信息
网址：https://${domain}
用户名：admin
初始密码：${fbpass}
本机监听：127.0.0.1:${port}
配置文件：${FB_CONFIG}
数据库：${FB_DB}
注意：首次登录后请立即修改密码。此文件仅 root 可读。
PASS
  chmod 0600 "$PASS_FILE"
  ok "File Browser 安装完成"
  echo "登录地址：https://${domain}"
  echo "用户名：admin"
  echo "初始密码已保存至：${PASS_FILE}"
  info "初始密码通过首次启动环境变量设置；随后已移除临时环境配置，避免每次重启覆盖你在网页中修改的密码。首次登录后仍建议立即更换密码。"
}

caddy_status(){
  echo "========== Caddy 服务 =========="
  systemctl status caddy --no-pager -l || true
  echo; echo "========== Caddy 版本 =========="
  caddy version 2>/dev/null || true
  echo; echo "========== Caddyfile 语法 =========="
  caddy validate --adapter caddyfile --config "$CADDYFILE" || true
  echo; echo "========== 站点片段 =========="
  find "$SITES_DIR" -maxdepth 1 -type f -name '*.caddy' -printf '%f\n' 2>/dev/null | sort || true
  echo; echo "========== 监听端口 =========="
  ss -tulnp 2>/dev/null | grep -E ':(80|443)\b' || true
}
caddy_reload(){
  caddy validate --adapter caddyfile --config "$CADDYFILE" || { err "语法检查失败，拒绝重载"; return 1; }
  systemctl reload caddy && ok "Caddy 已重载" || { err "重载失败"; return 1; }
}
caddy_certificates(){
  echo "========== Caddy 证书目录 =========="
  local certdir="/var/lib/caddy/.local/share/caddy/certificates"
  if [[ -d "$certdir" ]]; then
    find "$certdir" -type f \( -name '*.crt' -o -name '*.pem' \) -print 2>/dev/null
    while IFS= read -r f; do
      [[ -f "$f" ]] || continue
      echo "--- $f"
      openssl x509 -in "$f" -noout -subject -issuer -dates 2>/dev/null || true
    done < <(find "$certdir" -type f \( -name '*.crt' -o -name '*.pem' \) 2>/dev/null)
  else
    warn "尚未发现 Caddy 证书目录"
  fi
  echo; echo "========== 域名 HTTPS 探测 =========="
  find "$SITES_DIR" -maxdepth 1 -type f -name '*.caddy' -print0 2>/dev/null |
  while IFS= read -r -d '' f; do
    local d
    d="$(grep -E '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}[[:space:]]*\{' "$f" | head -1 | awk '{print $1}')"
    [[ -n "$d" ]] || continue
    echo "--- $d"
    curl -kIsS --connect-timeout 5 "https://$d/" | head -5 || true
    echo | openssl s_client -servername "$d" -connect "$d:443" </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates 2>/dev/null || true
  done
}
caddy_menu(){
  while true; do
    clear || true
    ui_title "Caddy 管理中心"
    ui_item 1 "查看状态/版本/语法/监听端口"
    ui_item 2 "验证 Caddyfile 语法"
    ui_item 3 "重载 Caddy"
    ui_item 4 "重启 Caddy"
    ui_item 5 "查看域名证书及有效期"
    ui_item 6 "查看最近 80 条日志"
    ui_item 0 "返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) run caddy_status;; 2) run caddy validate --adapter caddyfile --config "$CADDYFILE";;
      3) run caddy_reload;; 4) run systemctl restart caddy;;
      5) run caddy_certificates;; 6) run journalctl -u caddy -n 80 --no-pager;;
      0) return;; *) err "无效选项";;
    esac
    pause
  done
}

filebrowser_status(){
  echo "========== File Browser 服务 =========="
  systemctl status "$FB_APP" --no-pager -l || true
  echo; echo "========== 版本 =========="
  "$FB_BIN" version 2>/dev/null || "$FB_BIN" --version 2>/dev/null || true
  echo; echo "========== 配置 =========="
  if [[ -f "$FB_CONFIG" ]]; then
    # Hide the auth key; show only safe configuration values.
    sed -E '/^[[:space:]]*key:/s/:.*/: "[已隐藏]"/' "$FB_CONFIG"
  else warn "配置文件不存在：$FB_CONFIG"; fi
  echo; echo "========== 监听 =========="
  local current_port
  current_port="$(sed -n 's/^  port: \([0-9][0-9]*\)$/\1/p' "$FB_CONFIG" 2>/dev/null | head -1)"
  current_port="${current_port:-$FB_PORT_DEFAULT}"
  ss -ltnp 2>/dev/null | grep -E ":${current_port}\\b|filebrowser" || true
  echo; echo "========== 登录信息存档 =========="
  if [[ -f "$PASS_FILE" ]]; then
    ls -l "$PASS_FILE"
    cat "$PASS_FILE" > /dev/tty 2>/dev/null || true   # 密码只显示在屏幕，不写入日志
  else warn "未找到密码存档：$PASS_FILE"; fi
}
filebrowser_menu(){
  while true; do
    clear || true
    ui_title "File Browser 管理中心"
    ui_item 1 "查看状态/版本/配置/密码"
    ui_item 2 "查看最近 80 条日志"
    ui_item 3 "重启 File Browser"
    ui_item 4 "检查本机 HTTP 接口"
    ui_item 5 "显示密码存档文件路径及权限"
    ui_item 0 "返回"
    ask "请选择： " || return
    case "$REPLY" in
      1) run filebrowser_status;;
      2) run journalctl -u "$FB_APP" -n 80 --no-pager;;
      3) run systemctl restart "$FB_APP"; run systemctl status "$FB_APP" --no-pager -l;;
      4) if [[ -f "$FB_CONFIG" ]]; then
           local port; port="$(sed -n 's/^  port: \([0-9][0-9]*\)$/\1/p' "$FB_CONFIG" | head -1)"
           port="${port:-$FB_PORT_DEFAULT}"
           curl -i --max-time 5 "http://127.0.0.1:${port}/" || true
         else err "配置文件不存在"; fi;;
      5) if [[ -f "$PASS_FILE" ]]; then stat -c '%A %U:%G %n' "$PASS_FILE"; else warn "密码文件不存在"; fi;;
      0) return;; *) err "无效选项";;
    esac
    pause
  done
}


caddy_check(){
  local fail=0 s v port
  svc(){ if systemctl is-active --quiet "$1"; then ok "$1 正在运行"; else err "$1 未运行"; fail=1; fi; }
  if has caddy; then caddy version; caddy validate --adapter caddyfile --config "$CADDYFILE" || fail=1
  else err "未安装 Caddy"; fail=1; fi
  if has php; then php -v | head -n1; else err "未安装 PHP"; fail=1; fi
  svc caddy
  for s in /etc/php/*/fpm; do
    [[ -d "$s" ]] || continue
    v="${s#/etc/php/}"; v="${v%/fpm}"; svc "php${v}-fpm"
  done
  if [[ -f "$FB_CONFIG" ]]; then
    svc "$FB_APP"
    port="$(sed -n 's/^  port: \([0-9][0-9]*\)$/\1/p' "$FB_CONFIG" | head -n1)"; port="${port:-$FB_PORT_DEFAULT}"
    if curl -fsS "http://127.0.0.1:${port}/" >/dev/null; then ok "File Browser 本机 HTTP 可访问（端口 $port）"
    else err "File Browser 本机访问失败（端口 $port）"; fail=1; fi
  else info "未安装 File Browser Quantum"; fi
  return "$fail"
}
caddy_update(){
  local asset tmp
  has caddy || { err "尚未安装 Caddy"; return 1; }
  apt-get update && apt-get install -y --only-upgrade caddy php-fpm || return 1
  if [[ -x "$FB_BIN" ]]; then
    [[ "$FB_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]] || { err "FB_VERSION 格式不正确"; return 1; }
    case "$(uname -m)" in
      x86_64|amd64) asset="linux-amd64-filebrowser";;
      aarch64|arm64) asset="linux-arm64-filebrowser";;
      armv7l) asset="linux-armv7-filebrowser";;
      *) err "不支持的架构"; return 1;;
    esac
    tmp="$(mktemp)"
    curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "https://github.com/gtsteffaniak/filebrowser/releases/download/v${FB_VERSION}/${asset}" || { rm -f "$tmp"; return 1; }
    [[ "$(head -c 4 "$tmp")" == $'\x7fELF' ]] || { rm -f "$tmp"; err "下载文件不是 ELF"; return 1; }
    backup "$FB_BIN"
    install -o root -g root -m 0755 "$tmp" "$FB_BIN"; rm -f "$tmp"
    systemctl restart "$FB_APP" || return 1
  fi
  systemctl restart caddy || return 1
  ok "更新完成（File Browser 目标版本 $FB_VERSION）"
}
caddy_uninstall(){
  local purge=0
  confirm "卸载 File Browser（保留 Caddy、PHP、网站文件）？" || return 0
  confirm "同时删除 File Browser 数据库、配置和密码存档？" && purge=1
  systemctl disable --now "$FB_APP" 2>/dev/null || true
  rm -f "/etc/systemd/system/${FB_APP}.service" "$FB_BIN"
  rm -rf "/etc/systemd/system/${FB_APP}.service.d"
  systemctl daemon-reload
  if (( purge )); then rm -rf "$FB_STATE" "$FB_DIR" "$PASS_FILE"; ok "数据已删除"; else ok "数据已保留"; fi
  info "指向 File Browser 的站点片段仍在 $SITES_DIR，如不再使用请删除后重载 Caddy"
  if confirm "进一步卸载 Caddy 和 PHP-FPM 软件包？（网站文件与 Caddyfile 保留）"; then
    apt-get remove -y caddy 'php*-fpm' && ok "Caddy 与 PHP-FPM 已卸载"
  fi
}

# 状态行：active 深绿色，其余为红色
status_line(){
  local color="$CR"
  [[ "$2" == active ]] && color="${C0:+$'\033[38;5;34m'}"
  printf ' %s：%s%s%s%s\n' "$1" "$color" "$2" "$C0" "${3:+  $3}"
}
show_status(){
  local state unit ver=""
  state="未安装"; has caddy && state="$(systemctl is-active caddy 2>/dev/null || true)"
  status_line Caddy "${state:-未启用}"
  unit="$(systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null | awk '$1 ~ /^php[0-9.]+-fpm.service$/ {print $1}' | sort -V | tail -1)"
  state="未安装"
  if [[ -n "$unit" ]]; then
    state="$(systemctl is-active "$unit" 2>/dev/null || true)"
    ver="${unit#php}"; ver="${ver%-fpm.service}"
    has php && ver="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION.".".PHP_RELEASE_VERSION;' 2>/dev/null || echo "$ver")"
  fi
  status_line PHP "${state:-未启用}" "$ver"
  state="未安装"; [[ -x "$FB_BIN" ]] && state="$(systemctl is-active "$FB_APP" 2>/dev/null || true)"
  status_line Filebrowser "${state:-未启用}"
  printf ' 系统：%s%s%s\n' "$CR" "${PRETTY_NAME:-$ID}" "$C0"
}

main(){
  local state
  while true; do
    clear || true; ui_title "Caddy 安装与管理"
    show_status
    ui_group "安装"
    ui_item 1 "安装 Caddy+PHP" "网站域名"
    ui_item 2 "安装 File Browser" "独立域名"
    ui_group "管理"
    ui_item 3 "Caddy 管理中心"
    ui_item 4 "File Browser 管理中心"
    ui_item 5 "一键检查"
    ui_item 6 "更新Caddy/PHP/FileBrowser"
    ui_item 7 "卸载"
    echo; ui_item 0 "返回"
    ui_rule
    ask " 请选择： " || return 0
    case "$REPLY" in
      1) run install_caddy_php; pause;;
      2) run install_filebrowser; pause;;
      3) caddy_menu;;
      4) filebrowser_menu;;
      5) run caddy_check; pause;;
      6) run caddy_update; pause;;
      7) run caddy_uninstall; pause;;
      0) return 0;;
      *) err "无效选项"; sleep 1;;
    esac
  done
}
main
