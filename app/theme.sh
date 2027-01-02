#!/usr/bin/env bash
# 统一外观：覆盖原有 print_* 函数，让所有子菜单使用同一套样式
source "$(dirname "${BASH_SOURCE[0]}")/ui.sh"
print_header()        { ui_title "$1"; }
print_section_start() { :; }
print_section_end()   { ui_rule; }
print_divider()       { echo; }
print_menu_item()     { printf '   %b%3s%b  %b%b\n' "$CG" "$1" "$C0" "$2" "${3:-}"; }
print_menu_info()     { if [[ -n "$2" ]]; then printf '   %b: %b\n' "$1" "$2"; else printf ' %b▌%b %b\n' "$CM" "$C0" "${1#  }"; fi; }
print_nav_options() {
    local tip=""
    [[ "${1:-true}" == true ]] && tip="b 返回上级  "
    [[ "${2:-true}" == true ]] && tip+="m 返回上层菜单"
    [[ -n "$tip" ]] && printf ' %s%s%s\n' "$CD" "$tip" "$C0"
    return 0
}
