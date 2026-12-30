#!/usr/bin/env bash
# IP Family Manager v2 - s-singbox + CF-node
# 切换 sing-box 1.13.x 服务端的出口 IPv4 / IPv6 策略
# 用法: ip-family.sh [prefer4|prefer6|only4|only6|status|test|undo|reapply]
set -uo pipefail
umask 077

BIN="${SING_BOX_BIN:-/usr/local/bin/sing-box}"
[[ -x "$BIN" ]] || BIN="$(command -v sing-box || true)"
CONFIG_LIST="${IPF_CONFIGS:-/etc/sing-box/config.json /etc/cf-node/config.json}"
BACKUP_ROOT="${IPF_BACKUP_ROOT:-/root/ip-family-backup}"
STATE_FILE="${IPF_STATE_FILE:-/etc/ip-family.mode}"
KEEP_BACKUPS=10

FILES=() UNITS=()          # 全部配置及对应服务
NEW_F=() NEW_C=() NEW_U=() # 待修改的配置 / 候选文件 / 服务
TEST_PID="" TEST_DIR=""

cleanup() {
  [[ -n "$TEST_PID" ]] && kill "$TEST_PID" 2>/dev/null
  [[ -n "$TEST_DIR" ]] && rm -rf "$TEST_DIR"
  local c
  for c in "${NEW_C[@]}"; do rm -f "$c"; done
  TEST_PID="" TEST_DIR=""
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || { echo "请使用 root 运行"; exit 1; }
[[ -n "$BIN" && -x "$BIN" ]] || { echo "错误：找不到 sing-box"; exit 1; }
command -v python3 >/dev/null || { echo "缺少 python3"; exit 1; }
command -v systemctl >/dev/null || { echo "缺少 systemd"; exit 1; }

# ---------- 服务识别 ----------
main_pid() { systemctl show "$1" -p MainPID --value 2>/dev/null; }

unit_has_config() {
  systemctl show "$1" -p ExecStart --value 2>/dev/null | tr ' ' '\n' | grep -qxF -- "$2"
}

pids_for_config() {
  local d comm
  for d in /proc/[0-9]*; do
    { read -r comm < "$d/comm"; } 2>/dev/null || continue
    [[ "$comm" == sing-box ]] || continue
    tr '\0' '\n' 2>/dev/null < "$d/cmdline" | grep -qxF -- "$1" && echo "${d#/proc/}"
  done
}

# 优先按正在运行的进程反查服务，查不到再扫描 ExecStart
find_unit() {
  local conf="$1" pid unit pids=()
  mapfile -t pids < <(pids_for_config "$conf")
  for pid in "${pids[@]}"; do
    unit="$(sed -n 's#.*/\([^/]*\.service\)$#\1#p' "/proc/$pid/cgroup" 2>/dev/null | head -n1)"
    [[ -n "$unit" ]] || continue
    if [[ "$(main_pid "$unit")" == "$pid" ]] || unit_has_config "$unit" "$conf"; then
      echo "$unit"; return 0
    fi
  done
  if ((${#pids[@]})); then
    echo "错误：$conf 的进程 (PID ${pids[*]}) 不归对应的 systemd 服务管理" >&2
    return 1
  fi
  while read -r unit _; do
    [[ "$unit" == *.service ]] && unit_has_config "$unit" "$conf" && { echo "$unit"; return 0; }
  done < <(systemctl list-units --type=service --all --plain --no-legend --no-pager 2>/dev/null)
  echo "错误：找不到运行 $conf 的 systemd 服务" >&2
  return 1
}

discover() {
  local conf unit
  FILES=() UNITS=()
  for conf in $CONFIG_LIST; do
    [[ -f "$conf" ]] || continue
    unit="$(find_unit "$conf")" || return 1
    FILES+=("$conf"); UNITS+=("$unit")
  done
  ((${#FILES[@]})) || { echo "没有找到配置文件"; return 1; }
}

# ---------- 生成候选配置 ----------
# 返回 0=已生成  3=无需修改  其他=出错
render() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, stat, sys
src, dst, mode = sys.argv[1:]
with open(src, encoding="utf-8") as f:
    c = json.load(f)
before = json.dumps(c, sort_keys=True)

dns = c.setdefault("dns", {})
if not dns.get("servers"):
    dns["servers"] = [{"type": "local", "tag": "dns-local"}]
tags = [s["tag"] for s in dns["servers"] if s.get("tag")]
dns["strategy"] = mode
for r in dns.get("rules", []):
    if "strategy" in r:
        r["strategy"] = mode

def resolver(cur):
    r = {"server": cur} if isinstance(cur, str) else dict(cur or {})
    if not r.get("server"):
        r["server"] = dns.get("final") or (tags[0] if tags else None)
    if not r["server"]:
        sys.exit("dns.servers 缺少 tag")
    r["strategy"] = mode
    return r

route = c.setdefault("route", {})
# direct 出站解析目标域名时使用的策略
route["default_domain_resolver"] = resolver(route.get("default_domain_resolver"))
for o in c.get("outbounds", []):
    if o.get("type") == "direct" and ("domain_resolver" in o or "domain_strategy" in o):
        o.pop("domain_strategy", None)
        o["domain_resolver"] = resolver(o.get("domain_resolver"))

# 先去掉本脚本之前加的拦截规则
rules = [r for r in route.get("rules", [])
         if not (set(r) == {"ip_version", "action"} and r["action"] == "reject")]

def walk(x):
    if isinstance(x, dict):
        if x.get("action") == "resolve":
            x["strategy"] = mode
        for v in x.values():
            walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
walk(rules)

# “仅”模式：客户端直接发来的另一族 IP 也要拦截
blocked = {"ipv4_only": 6, "ipv6_only": 4}.get(mode)
if blocked:
    i = 0
    while i < len(rules) and rules[i].get("action") in ("sniff", "hijack-dns"):
        i += 1
    rules.insert(i, {"ip_version": blocked, "action": "reject"})
if rules or "rules" in route:
    route["rules"] = rules

if json.dumps(c, sort_keys=True) == before:
    sys.exit(3)
with open(dst, "w", encoding="utf-8") as f:
    json.dump(c, f, ensure_ascii=False, indent=2)
    f.write("\n")
st = os.stat(src)
os.chmod(dst, stat.S_IMODE(st.st_mode))
os.chown(dst, st.st_uid, st.st_gid)
PY
}

# ---------- 校验、备份、替换、重启、回滚 ----------
restart_ok() {
  local unit="$1" pid
  systemctl reset-failed "$unit" 2>/dev/null
  systemctl restart "$unit" || return 1
  pid="$(main_pid "$unit")"
  sleep 3   # 防止“刚启动是 active，一秒后崩溃”
  systemctl is-active --quiet "$unit" && [[ "$pid" != 0 && "$(main_pid "$unit")" == "$pid" ]]
}

commit() {
  local i dir ok=1
  for i in "${!NEW_C[@]}"; do
    echo "校验：${NEW_F[$i]}"
    "$BIN" check -c "${NEW_C[$i]}" || { echo "校验失败，原配置未修改"; return 1; }
  done

  dir="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S-%N)"
  mkdir -p "$dir" || return 1
  for i in "${!NEW_F[@]}"; do
    cp -a "${NEW_F[$i]}" "$dir/$i.json" && echo "${NEW_F[$i]}" >> "$dir/manifest" \
      || { echo "备份失败，停止操作"; rm -rf "$dir"; return 1; }
  done

  # SSH 断开也要把替换和回滚做完
  trap '' HUP INT TERM
  for i in "${!NEW_F[@]}"; do
    mv -f "${NEW_C[$i]}" "${NEW_F[$i]}" || { ok=0; break; }
  done
  if ((ok)); then
    for i in "${!NEW_U[@]}"; do
      echo "重启：${NEW_U[$i]}"
      restart_ok "${NEW_U[$i]}" || { ok=0; journalctl -u "${NEW_U[$i]}" -n 15 --no-pager 2>/dev/null; break; }
    done
  fi
  if ((!ok)); then
    echo "操作失败，正在恢复原配置..."
    for i in "${!NEW_F[@]}"; do cp -a "$dir/$i.json" "${NEW_F[$i]}"; done
    for i in "${!NEW_U[@]}"; do
      restart_ok "${NEW_U[$i]}" || echo "警告：${NEW_U[$i]} 未能恢复，请检查 systemctl status"
    done
  fi
  trap - HUP INT TERM

  ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | head -n "-$KEEP_BACKUPS" | xargs -r rm -rf
  ((ok)) && echo "完成。备份目录：$dir"
  ((ok))
}

apply_mode() {
  local mode="$1" i tmp rc result=0
  discover || return 1
  NEW_F=() NEW_C=() NEW_U=()
  for i in "${!FILES[@]}"; do
    tmp="${FILES[$i]}.ipf.$$"
    render "${FILES[$i]}" "$tmp" "$mode"; rc=$?
    case $rc in
      0) NEW_F+=("${FILES[$i]}"); NEW_C+=("$tmp"); NEW_U+=("${UNITS[$i]}") ;;
      3) echo "无需修改：${FILES[$i]}" ;;
      *) echo "生成配置失败：${FILES[$i]}，未做任何修改"; rm -f "$tmp"; cleanup; return 1 ;;
    esac
  done
  if ((${#NEW_F[@]})); then commit || result=1; fi
  cleanup; NEW_C=()
  ((result == 0)) && echo "$mode" > "$STATE_FILE" && echo "当前策略：$mode"
  return $result
}

undo_last() {
  local dir i=0 file result=0
  dir="$(ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -n1)"
  [[ -n "$dir" && -f "$dir/manifest" ]] || { echo "没有可恢复的备份"; return 1; }
  discover || return 1
  NEW_F=() NEW_C=() NEW_U=()
  while read -r file; do
    for j in "${!FILES[@]}"; do
      [[ "${FILES[$j]}" == "$file" ]] || continue
      cp -a "$dir/$i.json" "$file.ipf.$$" || return 1
      NEW_F+=("$file"); NEW_C+=("$file.ipf.$$"); NEW_U+=("${UNITS[$j]}")
    done
    i=$((i + 1))
  done < "$dir/manifest"
  ((${#NEW_F[@]})) || { echo "备份与现有配置不匹配"; return 1; }
  commit || result=1
  cleanup; NEW_C=()
  ((result == 0)) && rm -f "$STATE_FILE"
  return $result
}

# ---------- 查看与实测 ----------
show_status() {
  discover || return 1
  local i
  [[ -f "$STATE_FILE" ]] && echo "上次设置：$(cat "$STATE_FILE")"
  for i in "${!FILES[@]}"; do
    echo
    echo "配置：${FILES[$i]}"
    echo "服务：${UNITS[$i]} (PID $(main_pid "${UNITS[$i]}"))"
    python3 - "${FILES[$i]}" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
route = c.get("route", {})
rules = route.get("rules", [])
d = route.get("default_domain_resolver")
print("  dns.strategy           :", c.get("dns", {}).get("strategy", "未设置"))
print("  default_domain_resolver:", json.dumps(d, ensure_ascii=False) if d else "未设置")
print("  resolve 规则           :", [r.get("strategy", "默认") for r in rules if r.get("action") == "resolve"] or "无")
blk = [r["ip_version"] for r in rules if set(r) == {"ip_version", "action"} and r["action"] == "reject"]
print("  拦截的 IP 版本         :", blk or "无")
PY
  done
}

# 用同一套出站和 DNS 起一个临时本地代理，测真实出口
test_egress() {
  discover || return 1
  command -v curl >/dev/null || { echo "缺少 curl"; return 1; }
  local conf port url ip n
  for conf in "${FILES[@]}"; do
    echo; echo "实测：$conf"
    TEST_DIR="$(mktemp -d)" || return 1
    port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
    python3 - "$conf" "$TEST_DIR/test.json" "$port" <<'PY' || { cleanup; continue; }
import json, sys
src, dst, port = sys.argv[1:]
c = json.load(open(src, encoding="utf-8"))
c["inbounds"] = [{"type": "mixed", "tag": "ipf-test", "listen": "127.0.0.1", "listen_port": int(port)}]
c["log"] = {"level": "warn"}
c.pop("experimental", None)
c.pop("services", None)
json.dump(c, open(dst, "w", encoding="utf-8"))
PY
    "$BIN" run -c "$TEST_DIR/test.json" -D "$TEST_DIR" >"$TEST_DIR/log" 2>&1 &
    TEST_PID=$!
    for n in {1..20}; do
      (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
      sleep 0.5
    done
    if ! kill -0 "$TEST_PID" 2>/dev/null; then
      echo "  临时实例启动失败："; tail -n 5 "$TEST_DIR/log"; cleanup; continue
    fi
    for url in "双栈站点|https://api64.ipify.org" "IPv4 站点|https://api.ipify.org" "IPv6 站点|https://api6.ipify.org"; do
      ip="$(curl -sS -m 10 -x "socks5h://127.0.0.1:$port" "${url#*|}" 2>/dev/null)" || ip="连接失败"
      echo "  ${url%%|*}：$ip"
    done
    cleanup
  done
}

reapply() {
  [[ -f "$STATE_FILE" ]] || { echo "还没有保存过策略"; return 1; }
  apply_mode "$(cat "$STATE_FILE")"
}

confirm() {
  local yn
  read -rp "$1 [y/N] " yn || return 1
  [[ "$yn" =~ ^[Yy]$ ]]
}

case "${1:-menu}" in
  prefer4) apply_mode prefer_ipv4; exit ;;
  prefer6) apply_mode prefer_ipv6; exit ;;
  only4)   apply_mode ipv4_only; exit ;;
  only6)   apply_mode ipv6_only; exit ;;
  status)  show_status; exit ;;
  test)    test_egress; exit ;;
  undo)    undo_last; exit ;;
  reapply) reapply; exit ;;
  menu)    ;;
  *) echo "用法: $0 [prefer4|prefer6|only4|only6|status|test|undo|reapply]"; exit 2 ;;
esac

while true; do
  echo
  echo "========== IP Family Manager =========="
  echo " 1. IPv4 优先        2. IPv6 优先"
  echo " 3. 仅 IPv4          4. 仅 IPv6"
  echo " 5. 查看当前策略     6. 实测出口 IP"
  echo " 7. 撤销上次修改     8. 重新应用上次策略"
  echo " 0. 退出"
  echo "======================================="
  read -rp "请选择 [0-8]：" choice || exit 0
  case "$choice" in
    1) apply_mode prefer_ipv4 ;;
    2) apply_mode prefer_ipv6 ;;
    3) confirm "仅 IPv4：IPv6 目标将无法访问，确认？" && apply_mode ipv4_only ;;
    4) confirm "仅 IPv6：IPv4 目标将无法访问，确认？" && apply_mode ipv6_only ;;
    5) show_status ;;
    6) test_egress ;;
    7) confirm "会覆盖上次修改之后对配置的改动（含节点/用户），确认？" && undo_last ;;
    8) reapply ;;
    0) exit 0 ;;
    *) echo "无效选项" ;;
  esac
done
