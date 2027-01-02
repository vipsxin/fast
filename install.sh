#!/usr/bin/env bash
# s-singbox 一体化脚本安装程序
# bash <(wget -qO- https://raw.githubusercontent.com/vipsxin/s-singbox/main/install.sh)
set -Eeuo pipefail
umask 022

REPO_URL="${S_SINGBOX_REPO:-https://github.com/vipsxin/s-singbox.git}"
BRANCH="${1:-${S_SINGBOX_BRANCH:-main}}"
DIR="/opt/s-singbox"

say()  { printf '\033[38;5;80m[安装]\033[0m %s\n' "$*"; }
die()  { printf '\033[38;5;203m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请使用 root 运行"
command -v systemctl >/dev/null || die "需要 systemd（不支持 Alpine）"

say "安装依赖..."
if command -v apt-get >/dev/null; then
    apt-get update && apt-get install -y curl wget git jq openssl ca-certificates tar gzip unzip util-linux python3 iptables iproute2
elif command -v dnf >/dev/null; then
    dnf install -y curl wget git jq openssl ca-certificates tar gzip unzip util-linux python3 iptables iproute
elif command -v yum >/dev/null; then
    yum install -y curl wget git jq openssl ca-certificates tar gzip unzip util-linux python3 iptables iproute
elif command -v pacman >/dev/null; then
    pacman -Sy --needed --noconfirm curl wget git jq openssl ca-certificates tar gzip unzip util-linux python iptables iproute2
else
    die "不支持的包管理器"
fi

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
rm -rf -- "$DIR.new"
if [[ -f "$SRC/singbox-manager.sh" && -d "$SRC/app" && "$SRC" != "$DIR" ]]; then
    say "使用本地文件安装"
    cp -a "$SRC" "$DIR.new"
elif [[ "$SRC" != "$DIR" ]]; then
    say "下载项目（分支 $BRANCH）..."
    git clone --depth=1 --branch "$BRANCH" "$REPO_URL" "$DIR.new" || die "下载失败"
fi

if [[ -d "$DIR.new" ]]; then
    [[ -f "$DIR.new/app/menus.sh" ]] || die "下载到的仓库还是旧版本，请先把新版文件推送到仓库"
    for f in "$DIR.new"/*.sh "$DIR.new"/app/*.sh "$DIR.new"/modules/*.sh; do
        bash -n "$f" || die "语法检查失败：$f"
    done
    rm -rf -- "$DIR.old"
    [[ -e "$DIR" ]] && mv -- "$DIR" "$DIR.old"
    mv -- "$DIR.new" "$DIR" || { [[ -e "$DIR.old" ]] && mv -- "$DIR.old" "$DIR"; die "替换安装目录失败"; }
    rm -rf -- "$DIR.old"
fi
chmod 755 "$DIR"/*.sh "$DIR"/app/*.sh
[[ -d "$DIR/.git" ]] && git -C "$DIR" config core.fileMode false

# 快捷命令：旧版 fast 脚本会备份后替换，其他同名程序不覆盖
link_cmd() {
    local path="/usr/local/bin/$1"
    if [[ -e "$path" && ! -L "$path" ]]; then
        if grep -q 'fast-script' "$path" 2>/dev/null; then
            mkdir -p /var/backups/fast && mv "$path" "/var/backups/fast/$1.$(date +%s).bak"
        else
            say "$path 已被其他程序占用，跳过"; return 0
        fi
    fi
    ln -sfn "$DIR/singbox-manager.sh" "$path"
}
for c in fast s-sb singbox-manager; do link_cmd "$c"; done

say "安装完成，输入 fast 打开菜单"
if [[ -t 0 ]]; then exec bash "$DIR/singbox-manager.sh"; fi
