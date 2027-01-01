#!/usr/bin/env bash
# IP Family Manager V3.0
# sing-box 1.10.7 - 1.14.13
# Changes ONLY dns.strategy. It does not rewrite route rules, DNS servers,
# inbounds, outbounds, Linux routes, firewall rules, or system resolvers.
set -Eeuo pipefail
umask 077

VERSION="3.0"
BIN="${SING_BOX_BIN:-/usr/local/bin/sing-box}"
CONFIG_LIST="${IPF_CONFIGS:-/etc/sing-box/config.json}"
UNIT_OVERRIDE="${IPF_UNIT:-}"
BACKUP_ROOT="${IPF_BACKUP_ROOT:-/root/ip-family-backup}"
STATE_FILE="${IPF_STATE_FILE:-/etc/ip-family.mode}"
KEEP_BACKUPS="${IPF_KEEP_BACKUPS:-10}"

FILES=()
UNITS=()
CANDIDATES=()
BACKUP_DIR=""
COMMIT_STARTED=0

log() { printf '[IPF] %s\n' "$*"; }
die() { printf '[错误] %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

cleanup() {
  local f
  for f in "${CANDIDATES[@]:-}"; do
    [[ -n "$f" ]] && rm -f -- "$f"
  done
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || die "请使用 root 运行。"
[[ -x "$BIN" ]] || BIN="$(command -v sing-box || true)"
[[ -n "$BIN" && -x "$BIN" ]] || die "找不到 sing-box 可执行文件。"
have python3 || die "缺少 python3。"
have systemctl || die "未检测到 systemd；当前版本需要 systemd 服务管理。"

version_string="$("$BIN" version 2>/dev/null | head -n1)"
version="$(printf '%s\n' "$version_string" | sed -nE 's/.*sing-box version ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
[[ -n "$version" ]] || die "无法识别 sing-box 版本：$version_string"

version_ge() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]
}
version_le() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$2" ]]
}
version_ge "$version" "1.10.7" || die "当前版本 $version 低于支持下限 1.10.7。"
version_le "$version" "1.14.13" || die "当前版本 $version 高于支持上限 1.14.13；为避免未知配置变化，拒绝修改。"

unit_has_config() {
  local unit="$1" conf="$2" execstart
  execstart="$(systemctl show "$unit" -p ExecStart --value 2>/dev/null || true)"
  [[ "$execstart" == *"$conf"* ]]
}

find_unit() {
  local conf="$1" pid cg unit
  if [[ -n "$UNIT_OVERRIDE" ]]; then
    systemctl cat "$UNIT_OVERRIDE" >/dev/null 2>&1 || {
      echo "指定服务不存在：$UNIT_OVERRIDE" >&2; return 1;
    }
    echo "$UNIT_OVERRIDE"; return 0
  fi

  # First, identify the running process that actually references this config.
  for proc in /proc/[0-9]*; do
    [[ -r "$proc/cmdline" ]] || continue
    if tr '\0' '\n' < "$proc/cmdline" 2>/dev/null | grep -Fxq -- "$conf"; then
      pid="${proc##*/}"
      cg="$(cat "$proc/cgroup" 2>/dev/null || true)"
      unit="$(printf '%s\n' "$cg" | sed -nE 's#.*\/([^/]+\.service)$#\1#p' | head -n1)"
      if [[ -n "$unit" ]] && unit_has_config "$unit" "$conf"; then
        echo "$unit"; return 0
      fi
    fi
  done

  # Fallback: scan loaded systemd services.
  while read -r unit _; do
    [[ "$unit" == *.service ]] || continue
    if unit_has_config "$unit" "$conf"; then
      echo "$unit"; return 0
    fi
  done < <(systemctl list-units --type=service --all --plain --no-legend --no-pager 2>/dev/null)

  echo "无法确认哪个 systemd 服务使用配置：$conf" >&2
  return 1
}

discover() {
  local conf unit
  FILES=(); UNITS=()
  for conf in $CONFIG_LIST; do
    [[ -f "$conf" ]] || continue
    unit="$(find_unit "$conf")" || return 1
    FILES+=("$conf"); UNITS+=("$unit")
  done
  ((${#FILES[@]} > 0)) || {
    echo "没有找到配置文件：$CONFIG_LIST" >&2; return 1;
  }
}

validate_config() {
  local conf="$1"
  "$BIN" check -c "$conf"
}

render_candidate() {
  local src="$1" dst="$2" strategy="$3"
  python3 - "$src" "$dst" "$strategy" <<'PY'
import json, os, stat, sys
src, dst, strategy = sys.argv[1:]
with open(src, "r", encoding="utf-8") as f:
    cfg = json.load(f)

dns = cfg.get("dns")
if not isinstance(dns, dict):
    raise SystemExit("配置中没有 dns 对象；为避免擅自创建 DNS 架构，停止修改。")
servers = dns.get("servers")
if not isinstance(servers, list) or not servers:
    raise SystemExit("dns.servers 不存在或为空；请先确认 DNS 配置，停止修改。")

valid = {"prefer_ipv4", "prefer_ipv6", "ipv4_only", "ipv6_only"}
if strategy not in valid:
    raise SystemExit("无效的 DNS strategy")

# Deliberately preserve DNS servers, DNS rules, route rules, resolvers,
# inbounds, outbounds, and every other existing field.
dns["strategy"] = strategy

st = os.stat(src)
with open(dst, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(dst, stat.S_IMODE(st.st_mode))
os.chown(dst, st.st_uid, st.st_gid)
PY
}

restart_ok() {
  local unit="$1" oldpid newpid
  oldpid="$(systemctl show "$unit" -p MainPID --value 2>/dev/null || echo 0)"
  systemctl reset-failed "$unit" >/dev/null 2>&1 || true
  systemctl restart "$unit" || return 1
  sleep 2
  systemctl is-active --quiet "$unit" || return 1
  newpid="$(systemctl show "$unit" -p MainPID --value 2>/dev/null || echo 0)"
  [[ "$newpid" != "0" && -n "$newpid" ]]
}

make_backup() {
  local i
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S-%N)"
  mkdir -p "$BACKUP_DIR" || return 1
  : > "$BACKUP_DIR/manifest"
  for i in "${!FILES[@]}"; do
    cp -a -- "${FILES[$i]}" "$BACKUP_DIR/$i.json" || return 1
    printf '%s\n' "${FILES[$i]}" >> "$BACKUP_DIR/manifest"
  done
  printf '%s\n' "$version" > "$BACKUP_DIR/sing-box-version"
}

rollback_backup() {
  local dir="$1" i=0 conf unit j
  [[ -f "$dir/manifest" ]] || return 1
  while IFS= read -r conf; do
    [[ -n "$conf" && -f "$dir/$i.json" ]] || return 1
    cp -a -- "$dir/$i.json" "$conf" || return 1
    i=$((i + 1))
  done < "$dir/manifest"

  # Restart the services associated with current config list.
  for j in "${!UNITS[@]}"; do
    unit="${UNITS[$j]}"
    restart_ok "$unit" || log "警告：恢复后服务 $unit 未能正常启动，请检查 journalctl。"
  done
}

trim_backups() {
  [[ "$KEEP_BACKUPS" =~ ^[0-9]+$ ]] || return 0
  mapfile -t dirs < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort)
  while ((${#dirs[@]} > KEEP_BACKUPS)); do
    rm -rf -- "$BACKUP_ROOT/${dirs[0]}"
    dirs=("${dirs[@]:1}")
  done
}

apply_mode() {
  local strategy="$1" i tmp rc unit
  discover || die "无法安全识别配置及对应服务，未作修改。"
  CANDIDATES=()

  for i in "${!FILES[@]}"; do
    tmp="${FILES[$i]}.ipf-v3.$$"
    CANDIDATES+=("$tmp")
    if ! render_candidate "${FILES[$i]}" "$tmp" "$strategy"; then
      die "生成候选配置失败，原配置未修改。"
    fi
    log "校验候选配置：${FILES[$i]}"
    if ! validate_config "$tmp"; then
      die "sing-box check 未通过，原配置未修改。"
    fi
  done

  mkdir -p "$BACKUP_ROOT"
  make_backup || die "备份失败，停止修改。"
  log "备份已保存：$BACKUP_DIR"

  # Ignore terminal hangups during the short commit/rollback section.
  trap '' HUP INT TERM
  COMMIT_STARTED=1
  for i in "${!FILES[@]}"; do
    # Candidate is in the same directory, so rename is atomic on the filesystem.
    mv -f -- "${CANDIDATES[$i]}" "${FILES[$i]}" || {
      log "替换配置失败，开始回滚。"
      rollback_backup "$BACKUP_DIR" || true
      die "配置替换失败，已尝试恢复备份。"
    }
  done

  for unit in "${UNITS[@]}"; do
    log "重启服务：$unit"
    if ! restart_ok "$unit"; then
      log "服务重启或健康检查失败，开始恢复原配置。"
      rollback_backup "$BACKUP_DIR" || true
      die "应用失败，已尝试回滚。请检查：journalctl -u $unit -n 80 --no-pager"
    fi
  done
  trap - HUP INT TERM

  printf '%s\n' "$strategy" > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  trim_backups
  log "设置完成：$strategy"
  log "注意：该策略只控制 DNS 域名解析的地址族选择，不会锁定公网出口国家或拦截字面 IP。"
}

show_status() {
  discover || die "无法识别配置/服务。"
  printf 'IP Family Manager V%s\n' "$VERSION"
  printf 'sing-box：%s\n' "$version"
  [[ -f "$STATE_FILE" ]] && printf '本脚本上次设置：%s\n' "$(cat "$STATE_FILE")" || true
  for i in "${!FILES[@]}"; do
    printf '\n配置：%s\n服务：%s\n' "${FILES[$i]}" "${UNITS[$i]}"
    python3 - "${FILES[$i]}" <<'PY'
import json, sys
c=json.load(open(sys.argv[1], encoding="utf-8"))
d=c.get("dns", {})
print("dns.strategy:", d.get("strategy", "未设置"))
print("dns.final:", d.get("final", "未设置"))
print("DNS servers:")
for s in d.get("servers", []):
    print("  - tag={tag}, type={type}, server={server}, server_port={port}".format(
        tag=s.get("tag"), type=s.get("type"), server=s.get("server") or s.get("address"),
        port=s.get("server_port")))
print("route.final:", c.get("route", {}).get("final", "未设置"))
print("route.default_domain_resolver:", c.get("route", {}).get("default_domain_resolver", "未设置"))
print("说明：本工具不会判断 DNS 是否泄露，也不会根据 IP 地理库锁定出口国家。")
PY
    systemctl is-active "${UNITS[$i]}" 2>/dev/null || true
  done
}

test_egress() {
  have curl || die "缺少 curl。"
  printf '%s\n' "===== VPS 直连出口检测（不经过 sing-box 代理入站）====="
  for family in 4 6; do
    printf '\nIPv%s ipify：' "$family"
    curl "-$family" -fsS --connect-timeout 5 --max-time 12 "$([[ "$family" == 4 ]] && echo https://api.ipify.org || echo https://api6.ipify.org)" 2>&1 || echo "不可用/连接失败"
    printf '\nIPv%s Cloudflare Trace：\n' "$family"
    curl "-$family" -fsS --connect-timeout 5 --max-time 12 \
      "https://www.cloudflare.com/cdn-cgi/trace" 2>&1 |
      grep -E '^(ip|loc|colo|warp|gateway)=' || echo "不可用/连接失败"
  done
  printf '\n系统 DNS 配置：\n'
  cat /etc/resolv.conf 2>/dev/null || true
  printf '\nDNS 解析快速检查：\n'
  getent ahosts cloudflare.com 2>/dev/null | head -n 6 || true
  printf '\n注意：这是 VPS 自身直连检测，不代表手机代理出口，也不是完整 DNS 泄露测试。\n'
}

undo_last() {
  local dir
  discover || die "无法识别配置/服务。"
  dir="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%p\n' 2>/dev/null | sort | tail -n1)"
  [[ -n "$dir" && -f "$dir/manifest" ]] || die "没有可恢复的备份。"
  printf '将恢复：%s\n' "$dir"
  read -r -p "确认恢复该备份？[y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || return 0
  rollback_backup "$dir" || die "恢复失败，请检查备份目录。"
  rm -f "$STATE_FILE"
  log "已恢复备份：$dir"
}

usage() {
  cat <<EOF
IP Family Manager V$VERSION
sing-box supported: 1.10.7 - 1.14.13

Usage:
  $0                  menu
  $0 prefer4           DNS IPv4 preferred
  $0 prefer6           DNS IPv6 preferred
  $0 only4             DNS IPv4 only (DNS resolution policy only)
  $0 only6             DNS IPv6 only (DNS resolution policy only)
  $0 status            show status
  $0 test              test VPS direct IPv4/IPv6 egress
  $0 undo              restore latest backup
  $0 reapply           reapply saved strategy

Environment:
  SING_BOX_BIN=/path/to/sing-box
  IPF_CONFIGS="/path/config1.json /path/config2.json"
  IPF_UNIT=sing-box.service
EOF
}

menu() {
  while true; do
    echo
    echo "========== IP Family Manager V$VERSION =========="
    echo " 1. IPv4 优先（DNS 解析策略）"
    echo " 2. IPv6 优先（DNS 解析策略）"
    echo " 3. 仅 IPv4（仅限制 DNS 返回地址族）"
    echo " 4. 仅 IPv6（仅限制 DNS 返回地址族）"
    echo " 5. 查看当前策略"
    echo " 6. 实测 VPS 直连出口"
    echo " 7. 撤销最近一次备份"
    echo " 8. 重新应用上次策略"
    echo " 0. 退出"
    echo "================================================"
    read -r -p "请选择 [0-8]：" choice || exit 0
    case "$choice" in
      1) apply_mode prefer_ipv4 ;;
      2) apply_mode prefer_ipv6 ;;
      3) echo "警告：只限制 DNS 解析结果，不阻止客户端连接 IPv6 字面地址。"; read -r -p "继续？[y/N] " yn; [[ "$yn" =~ ^[Yy]$ ]] && apply_mode ipv4_only ;;
      4) echo "警告：只限制 DNS 解析结果，不阻止客户端连接 IPv4 字面地址。"; read -r -p "继续？[y/N] " yn; [[ "$yn" =~ ^[Yy]$ ]] && apply_mode ipv6_only ;;
      5) show_status ;;
      6) test_egress ;;
      7) undo_last ;;
      8) [[ -f "$STATE_FILE" ]] || { log "没有保存过策略。"; continue; }; apply_mode "$(cat "$STATE_FILE")" ;;
      0) exit 0 ;;
      *) echo "无效选项。" ;;
    esac
  done
}

case "${1:-menu}" in
  prefer4) apply_mode prefer_ipv4 ;;
  prefer6) apply_mode prefer_ipv6 ;;
  only4) apply_mode ipv4_only ;;
  only6) apply_mode ipv6_only ;;
  status) show_status ;;
  test) test_egress ;;
  undo) undo_last ;;
  reapply) [[ -f "$STATE_FILE" ]] || die "没有保存过策略。"; apply_mode "$(cat "$STATE_FILE")" ;;
  menu) menu ;;
  -h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
