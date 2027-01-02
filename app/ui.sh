#!/usr/bin/env bash
# 统一界面样式（主程序与独立模块共用；只放 ui_* 函数，避免重名）
C0=$'\033[0m'; CB=$'\033[1m'; CD=$'\033[2m'
CR=$'\033[38;5;203m'; CG=$'\033[38;5;114m'; CY=$'\033[38;5;221m'; CC=$'\033[38;5;80m'; CM=$'\033[38;5;141m'
CS=$'\033[38;5;245m'   # 右侧说明：灰色淡字
[[ -n "${NO_COLOR:-}" ]] && { C0=''; CB=''; CD=''; CR=''; CG=''; CY=''; CC=''; CM=''; CS=''; }

UI_RULE='────────────────────────────────'
UI_EDGE='───────────────────────────────'

ui_rule(){ printf '%s%s%s\n' "$CD" "$UI_RULE" "$C0"; }
UI_BOX=30   # 标题框内宽（含边框共 32 列，适配手机）
ui_title(){
  local line left right
  printf -v line '%*s' "$UI_BOX" ''; line=${line// /═}
  ui_width "$1"
  left=$(( (UI_BOX - UI_W) / 2 )); (( left < 1 )) && left=1
  right=$(( UI_BOX - UI_W - left )); (( right < 0 )) && right=0
  printf '%s╔%s╗%s\n' "$CC" "$line" "$C0"
  printf '%s║%*s%b%*s║%s\n' "$CC" "$left" '' "$1" "$right" '' "$C0"
  printf '%s╚%s╝%s\n' "$CC" "$line" "$C0"
}
ui_group(){ printf '\n%s━━━━ %s ━━━━%s\n' "$CY" "$1" "$C0"; }
# 菜单项：编号左对齐，说明统一对齐到同一列（中文按 2 个字符宽计算）
UI_COL=16
ui_width(){
  local s="$1" e=$'\033' chars bytes
  s=${s//\\033/$e}
  while [[ "$s" =~ $e\[[0-9\;]*m ]]; do s=${s//"${BASH_REMATCH[0]}"/}; done
  chars=${#s}
  local LC_ALL=C
  bytes=${#s}
  UI_W=$(( (chars + bytes) / 2 ))
}
ui_item(){
  local desc="${3:-}" pad=0
  desc="${desc#"${desc%%[![:space:]]*}"}"
  if [[ -n "$desc" ]]; then
    ui_width "$2"; pad=$(( UI_COL - UI_W )); (( pad < 1 )) && pad=1
  fi
  printf '%s%-3s%s %b%*s%s%b%s\n' "$CG" "$1." "$C0" "$2" "$pad" '' "$CS" "$desc" "$C0"
}
# UFW 状态行：启用为绿色，未启用或未安装为红色
ui_ufw_status(){
  if ! command -v ufw >/dev/null 2>&1; then
    printf ' 服务状态：%s未安装%s\n' "$CR" "$C0"
  elif LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
    printf ' 服务状态：%s已启用%s\n' "$CG" "$C0"
  else
    printf ' 服务状态：%s未启用%s\n' "$CR" "$C0"
  fi
}
