#!/usr/bin/env bash
# 主菜单各分组入口

# 独立模块在子进程运行，避免与引擎函数重名；不把管理锁传给子进程
run_app() {
    local script="$APP_DIR/$1"; shift
    (
        # 仅在子 shell 中关闭锁描述符，父进程继续持锁
        [[ -n "${MANAGER_LOCK_FD:-}" ]] && exec {MANAGER_LOCK_FD}>&-
        exec bash "$script" "$@"
    )
}

hub_choice() { ui_item 0 "返回主菜单"; ui_rule; read -r -p " 请选择： " HUB_CHOICE || HUB_CHOICE=0; }
bad_choice() { print_error "无效选择"; sleep 1; }

firewall_hub() {
    while true; do
        clear; ui_title "防火墙安装管理"
        ui_item 1 "UFW 安装与规则管理" "安装、放行、启停"
        ui_item 2 "节点端口与端口跳跃" "需要已配置节点"
        hub_choice
        case "$HUB_CHOICE" in
            1) run_app security.sh ufw ;;
            2) firewall_management_menu ;;
            0) return ;;
            *) bad_choice ;;
        esac
    done
}

view_singbox_logs() {
    local c
    print_menu_item 1 "最近 50 行"; print_menu_item 2 "实时跟踪" " (Ctrl+C 结束)"; print_menu_item 3 "仅错误"
    read -r -p " 请选择 [1-3]: " c || return
    case "$c" in
        1) view_logs ;;
        2) trap ':' INT; journalctl -u sing-box -f -n 50; trap - INT ;;
        3) journalctl -u sing-box -p err -n 100 --no-pager ;;
    esac
}

data_reset_menu() {
    local c
    print_menu_item 1 "重置用户数据" " (保留节点)"
    print_menu_item 2 "重置节点数据" " (保留用户)"
    print_menu_item 3 "重置所有数据"
    print_menu_item 0 "返回"
    read -r -p " 请选择： " c || return
    case "$c" in 1) reset_users ;; 2) reset_nodes ;; 3) reset_all_data ;; esac
}

singbox_hub() {
    local info version status
    while true; do
        clear; ui_title "sing-box 安装管理（官方内核）"
        info=$(get_singbox_status); version=${info%%|*}; status=${info#*|}
        echo -e " 版本：${CY}${version}${C0}   状态：${status}"
        ui_group "内核"
        ui_item 1 "安装 sing-box"
        ui_item 2 "更新 / 切换版本"
        ui_item 3 "回退上一版本"
        ui_item 4 "卸载 sing-box"
        ui_group "服务"
        ui_item 5 "启动"
        ui_item 6 "停止"
        ui_item 7 "重启"
        ui_item 8 "查看日志"
        ui_group "配置与数据"
        ui_item 9 "查看配置"
        ui_item 10 "重新生成并应用配置"
        ui_item 11 "出站规则与 IP 优先级"
        ui_item 12 "重置数据"
        echo; hub_choice
        case "$HUB_CHOICE" in
            1) install_sing-box ;;
            2) update_sing-box ;;
            3) rollback_sing-box ;;
            4) uninstall_sing-box ;;
            5) start_sing-box ;;
            6) stop_sing-box ;;
            7) restart_sing-box ;;
            8) view_singbox_logs ;;
            9) if [[ -f "$SINGBOX_CONFIG" ]]; then jq . "$SINGBOX_CONFIG"; else print_error "配置文件不存在"; fi ;;
            10) generate_singbox_config && restart_sing-box ;;
            11) outbound_management_menu; continue ;;
            12) data_reset_menu ;;
            0) return ;;
            *) bad_choice; continue ;;
        esac
        wait_for_input
    done
}

user_node_hub() {
    while true; do
        clear; ui_title "用户与节点管理"
        echo " 用户 $(get_users_count) 个   节点 $(get_nodes_count) 个"
        echo
        ui_item 1 "用户管理"
        ui_item 2 "节点管理" "添加、删除、查看、修改"
        ui_item 3 "快速搭建节点"
        ui_item 4 "用户与节点绑定"
        ui_item 5 "订阅管理"
        ui_item 6 "在线用户"
        hub_choice
        case "$HUB_CHOICE" in
            1) handle_user_menu ;;
            2) handle_node_menu ;;
            3) menu_quick_setup ;;
            4) handle_binding_menu ;;
            5) menu_subscription ;;
            6) show_online_users; wait_for_input ;;
            0) return ;;
            *) bad_choice ;;
        esac
    done
}

domain_cert_hub() {
    while true; do
        clear; ui_title "域名和证书管理"
        command -v caddy >/dev/null 2>&1 && \
            echo " ${CY}提示：本机装有 Caddy，占用 80 端口时 HTTP 方式申请证书会失败，建议用 DNS 方式${C0}"
        ui_item 1 "域名管理"
        ui_item 2 "证书管理"
        hub_choice
        case "$HUB_CHOICE" in
            1) domain_management_menu ;;
            2) certificate_management_menu ;;
            0) return ;;
            *) bad_choice ;;
        esac
    done
}

script_hub() {
    local rc
    while true; do
        clear; ui_title "脚本管理"
        ui_item 1 "更新整个脚本"
        ui_item 2 "卸载管理脚本" "保留 sing-box 与数据"
        ui_item 3 "完全卸载" "脚本 + sing-box + 数据"
        hub_choice
        case "$HUB_CHOICE" in
            1) run_app manage.sh update; rc=$?
               if [[ $rc -eq 10 ]]; then
                   [[ -n "${MANAGER_LOCK_FD:-}" ]] && exec {MANAGER_LOCK_FD}>&-   # 重启前释放锁
                   exec bash "$BASE_DIR/singbox-manager.sh"
               fi ;;
            2) run_app manage.sh uninstall-script; [[ $? -eq 11 ]] && exit 0 ;;
            3) run_app manage.sh uninstall-all; [[ $? -eq 11 ]] && exit 0 ;;
            0) return ;;
            *) bad_choice; continue ;;
        esac
        wait_for_input
    done
}

show_about() {
    clear; ui_title "关于脚本"
    cat <<TXT
 s-singbox 一体化管理脚本  V${APP_VERSION}
 快捷命令：fast（兼容 s-sb / singbox-manager）

 系统：更新依赖、UFW、Fail2ban 与 SSH 安全、系统工具箱
 网站：Caddy + PHP + File Browser
 代理：官方 sing-box、多协议节点、用户与订阅、出站分流
 网络：BBR 加速、Cloudflare 隧道、域名与证书

 说明：官方内核不含 v2ray_api，不支持按用户流量统计与流量配额；
       到期限制仍然有效，在线用户按最近日志估算。
 项目地址：https://github.com/vipsxin/s-singbox
TXT
    ui_rule
    wait_for_input
}

show_main_menu() {
    local info version status online="-" conns="-" n
    info=$(get_singbox_status); version=${info%%|*}; status=${info#*|}
    if refresh_connection_snapshot 2>/dev/null; then
        n=$(get_realtime_online_users_count 2>/dev/null) && [[ "$n" =~ ^[0-9]+$ ]] && online="$n$(online_stats_window_suffix)"
        n=$(get_realtime_connection_count 2>/dev/null) && [[ "$n" =~ ^[0-9]+$ ]] && conns="$n"
    fi
    clear
    ui_title "s-singbox 一体化管理脚本  V${APP_VERSION}        快捷命令 fast"
    echo -e " sing-box ${CY}${version}${C0}  ${status}   用户 ${CC}$(get_users_count)${C0}   节点 ${CC}$(get_nodes_count)${C0}"
    echo -e " 在线用户 ${CG}${online}${C0}   活动连接 ${CG}${conns}${C0}"
    ui_group "系统与安全"
    ui_item 1 "更新系统及依赖"
    ui_item 2 "防火墙安装管理"
    ui_item 3 "Fail2ban 安装管理" "含 SSH 端口与登录方式"
    ui_group "网站与代理"
    ui_item 4 "Caddy 安装管理" "PHP / File Browser"
    ui_item 5 "sing-box 安装管理" "官方内核"
    ui_item 6 "用户与节点管理" "订阅、在线用户"
    ui_item 7 "域名和证书管理"
    ui_group "网络与工具"
    ui_item 8 "系统工具箱" "Swap、体检、第三方面板"
    ui_item 9 "BBR 加速管理"
    ui_item 10 "CF 隧道管理"
    ui_group "脚本"
    ui_item 11 "脚本管理" "更新 / 卸载"
    ui_item 12 "关于脚本"
    ui_item X "退出脚本"
    ui_rule
}

main_loop() {
    local choice
    while true; do
        show_main_menu
        read -r -p " 请选择 [1-12, X]: " choice || exit 0
        case "$choice" in
            1) run_app system.sh update ;;
            2) firewall_hub ;;
            3) run_app security.sh f2b ;;
            4) run_app caddy.sh; hash -r ;;
            5) singbox_hub ;;
            6) user_node_hub ;;
            7) domain_cert_hub ;;
            8) run_app system.sh toolbox ;;
            9) menu_bbr ;;
            10) menu_cf_tunnel ;;
            11) script_hub ;;
            12) show_about ;;
            x|X) echo " 再见！"; exit 0 ;;
            *) bad_choice ;;
        esac
    done
}
