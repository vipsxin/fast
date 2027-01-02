#!/usr/bin/env bash
# 统一界面样式（主程序与独立模块共用；只放 ui_* 函数，避免重名）
C0=$'\033[0m'; CB=$'\033[1m'; CD=$'\033[2m'
CR=$'\033[38;5;203m'; CG=$'\033[38;5;114m'; CY=$'\033[38;5;221m'; CC=$'\033[38;5;80m'; CM=$'\033[38;5;141m'
[[ -n "${NO_COLOR:-}" ]] && { C0=''; CB=''; CD=''; CR=''; CG=''; CY=''; CC=''; CM=''; }

UI_RULE='──────────────────────────────────────────────────'
# 不对 UI_RULE 做切片：C/POSIX 语言环境下按字节切割会产生乱码
UI_EDGE='─────────────────────────────────────────────────'
ui_rule(){ printf '%s%s%s\n' "$CD" "$UI_RULE" "$C0"; }
ui_title(){
  printf '\n%s╭%s%s\n' "$CC" "$UI_EDGE" "$C0"
  printf '%s│%s  %s%s%s\n' "$CC" "$C0" "$CB" "$1" "$C0"
  printf '%s╰%s%s\n' "$CC" "$UI_EDGE" "$C0"
}
ui_group(){ printf '\n %s▌%s %s%s%s\n' "$CM" "$C0" "$CB" "$1" "$C0"; }
ui_item(){ printf '   %s%3s%s  %s  %s%s%s\n' "$CG" "$1" "$C0" "$2" "$CD" "${3:-}" "$C0"; }
