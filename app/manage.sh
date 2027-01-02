#!/usr/bin/env bash
# 模块：脚本更新与卸载。退出码 10 = 已更新，11 = 已卸载
set -uo pipefail
APP_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
BASE_DIR="$(dirname "$APP_DIR")"
source "$APP_DIR/ui.sh"
REPO_HINT="bash <(wget -qO- https://raw.githubusercontent.com/vipsxin/s-singbox/main/install.sh)"

yes_no(){ local a; read -r -p "$1 [y/N]: " a || return 1; [[ "$a" =~ ^[Yy]$ ]]; }

update_script() {
    local old new f
    if [[ ! -d "$BASE_DIR/.git" ]]; then
        echo "当前不是 git 安装，无法在线更新。请重新执行："; echo "  $REPO_HINT"; return 1
    fi
    cd "$BASE_DIR" || return 1
    old=$(git rev-parse HEAD) || return 1
    if ! git diff --quiet HEAD; then
        yes_no "检测到本地修改，暂存后继续？" || return 1
        git stash || return 1
    fi
    git pull --ff-only || { echo "${CR}拉取失败${C0}；如仓库历史被重写，请重新执行安装命令"; return 1; }
    new=$(git rev-parse HEAD)
    [[ "$old" != "$new" ]] || { echo "${CG}已是最新版本${C0}"; return 0; }
    for f in singbox-manager.sh install.sh app/*.sh modules/*.sh; do
        if ! bash -n "$f"; then
            echo "${CR}新版本语法检查失败，已回退${C0}"; git reset --hard "$old" >/dev/null; return 1
        fi
    done
    echo "${CG}更新完成：${old:0:7} → ${new:0:7}${C0}"
    return 10
}

remove_script_files() {
    local unit link
    for unit in sing-box-user-limits.timer sing-box-user-limits.service sing-box-port-hopping.service; do
        systemctl disable --now "$unit" 2>/dev/null
        rm -f "/etc/systemd/system/$unit"
    done
    systemctl daemon-reload 2>/dev/null
    for link in fast s-sb singbox-manager s-singbox; do
        link="/usr/local/bin/$link"
        [[ -L "$link" && "$(readlink -f "$link")" == "$BASE_DIR/"* ]] && rm -f "$link"
    done
    # 仅删除确认是本项目的安装目录
    if [[ "$BASE_DIR" == /opt/s-singbox ]]; then
        cd /; rm -rf -- "$BASE_DIR"
    else
        echo "${CY}安装目录为 $BASE_DIR（非默认位置），请确认后手动删除${C0}"
    fi
}

uninstall_script() {
    echo "将删除管理脚本与快捷命令；保留 sing-box、配置数据。"
    echo "流量/到期限制定时器和端口跳跃恢复服务依赖本脚本，会一并停用。"
    yes_no "确认卸载管理脚本？" || return 0
    remove_script_files
    echo "${CG}管理脚本已卸载${C0}"; return 11
}

uninstall_all() {
    local a
    echo "${CR}将删除 sing-box 程序、全部节点/用户数据、证书目录内的配置以及管理脚本。${C0}"
    echo "Caddy、UFW、Fail2ban、SSH 设置不会改动。"
    read -r -p "输入 DELETE 确认： " a || return 0
    [[ "$a" == DELETE ]] || { echo "已取消"; return 0; }
    systemctl disable --now sing-box 2>/dev/null
    if command -v apt-get >/dev/null; then apt-get purge -y sing-box 2>/dev/null
    elif command -v dnf >/dev/null; then dnf remove -y sing-box 2>/dev/null
    elif command -v yum >/dev/null; then yum remove -y sing-box 2>/dev/null
    elif command -v pacman >/dev/null; then pacman -R --noconfirm sing-box 2>/dev/null
    fi
    rm -f /usr/local/bin/sing-box /etc/systemd/system/sing-box.service
    rm -rf /etc/sing-box /var/lib/sing-box
    remove_script_files
    echo "${CG}完全卸载完成${C0}"; return 11
}

main() {
    [[ $EUID -eq 0 ]] || { echo "请使用 root 运行"; return 1; }
    case "${1:-}" in
        update) update_script ;;
        uninstall-script) uninstall_script ;;
        uninstall-all) uninstall_all ;;
        *) echo "用法: manage.sh update|uninstall-script|uninstall-all"; return 1 ;;
    esac
}
main "$@"; exit $?
