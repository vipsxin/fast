#!/usr/bin/env bash
# 独立系统模块的公共环境（移植自 fast 脚本）。仅供 app/system.sh、app/security.sh 使用。
set -Euo pipefail
IFS=$'\n\t'
umask 022

APP_HOME="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$APP_HOME/ui.sh"

LOG_DIR="/var/log/fast"
LOG_FILE="$LOG_DIR/fast-$(date +%F).log"
BACKUP_DIR="/var/backups/fast"
MARK="fast-script-v2"   # 保留旧标识，兼容 fast 时代写入的配置

[[ $EUID -eq 0 ]] || { echo "请使用 root 运行"; exit 1; }
mkdir -p "$LOG_DIR" "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
find "$LOG_DIR" -maxdepth 1 -type f -name 'fast-*.log' -mtime +6 -delete 2>/dev/null || true
exec > >(tee -a "$LOG_FILE") 2>&1

info(){ echo "${CC}[信息]${C0} $*"; }
ok(){ echo "${CG}[完成]${C0} $*"; }
warn(){ echo "${CY}[注意]${C0} $*"; }
err(){ echo "${CR}[错误]${C0} $*"; }
ask(){ read -r -p "$1" REPLY || return 1; }
pause(){ echo; ask "按回车返回..." || true; }
confirm(){ ask "$1 [y/N]: " || return 1; [[ "$REPLY" =~ ^[Yy]$ ]]; }
has(){ command -v "$1" >/dev/null 2>&1; }

[[ -r /etc/os-release ]] || { err "无法识别系统版本"; exit 1; }
. /etc/os-release
OS_ID="${ID:-unknown}"; OS_VERSION="${VERSION_ID:-unknown}"
if has apt-get; then PM=apt
elif has dnf; then PM=dnf
elif has yum; then PM=yum
else err "不支持的包管理器"; exit 1
fi
