#!/usr/bin/env bash
# 卸载入口；默认仅卸载管理脚本，--all 为完全卸载
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
if [[ "${1:-}" == "--all" ]]; then mode=uninstall-all; else mode=uninstall-script; fi
bash "$here/app/manage.sh" "$mode"
rc=$?; [[ $rc -eq 11 || $rc -eq 0 ]]
