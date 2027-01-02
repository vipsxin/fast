#!/bin/bash

#================================================================
# sing-box Manager - 主入口脚本
# 功能：系统安全 / Caddy / sing-box 一体化管理（快捷命令 fast）
# 版本：由 APP_VERSION 统一管理
# 项目地址：https://github.com/vipsxin/s-singbox
#================================================================

# 严格模式
set -uo pipefail
umask 077

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
GRAY='\033[0;90m'
BOLD='\033[1m'
NC='\033[0m' # No Color

readonly APP_VERSION="2.0.0"

# 全局变量（使用官方标准路径）
# 官方标准路径参考: https://sing-box.sagernet.org/
readonly SINGBOX_DIR="/etc/sing-box"                    # 配置目录（官方标准）
readonly SINGBOX_CONFIG="${SINGBOX_DIR}/config.json"   # 配置文件（官方标准）
readonly SINGBOX_SERVICE="/etc/systemd/system/sing-box.service"
readonly DATA_DIR="/var/lib/sing-box"                  # 数据目录（官方标准）
readonly USERS_FILE="${DATA_DIR}/users.json"
readonly NODES_FILE="${DATA_DIR}/nodes.json"
readonly NODE_USERS_FILE="${DATA_DIR}/node_users.json"
readonly SUBSCRIPTION_DIR="${DATA_DIR}/subscriptions"

# 动态查找 sing-box 二进制文件位置
# 优先使用系统中实际安装的位置，而不是固定路径
if command -v sing-box &>/dev/null; then
    # sing-box 已安装，获取实际路径
    SINGBOX_BIN="$(command -v sing-box)"
else
    # 未安装，使用默认路径（用于安装过程）
    SINGBOX_BIN="/usr/local/bin/sing-box"
fi

# 日志配置
export LOG_FILE="/var/log/singbox-manager.log"
export LOG_LEVEL=${LOG_LEVEL:-1}  # 默认 INFO 级别

# 加载模块
source_modules() {
    # 解析真实脚本路径（处理软链接）
    local script_path="${BASH_SOURCE[0]}"

    # 如果是软链接，解析真实路径
    if [[ -L "$script_path" ]]; then
        script_path="$(readlink -f "$script_path")"
    fi

    local script_dir="$(cd "$(dirname "$script_path")" && pwd)"

    # 导出 MODULES_DIR 为全局变量
    export MODULES_DIR="${script_dir}/modules"

    if [[ ! -d "$MODULES_DIR" ]]; then
        echo -e "${RED}[ERROR]${NC} 模块目录不存在: $MODULES_DIR"
        echo -e "${RED}[ERROR]${NC} 脚本路径: $script_path"
        echo -e "${RED}[ERROR]${NC} 脚本目录: $script_dir"
        exit 1
    fi

    # 优先加载公共库
    if [[ -f "${MODULES_DIR}/common.sh" ]]; then
        source "${MODULES_DIR}/common.sh"
    else
        echo -e "${RED}[ERROR]${NC} 公共库不存在: ${MODULES_DIR}/common.sh"
        exit 1
    fi

    # 加载输入验证模块
    if [[ -f "${MODULES_DIR}/input-validation.sh" ]]; then
        source "${MODULES_DIR}/input-validation.sh"
    fi

    # 加载安全JSON模块
    if [[ -f "${MODULES_DIR}/safe_json.sh" ]]; then
        source "${MODULES_DIR}/safe_json.sh"
    fi

    # 加载其他模块
    for module in "${MODULES_DIR}"/*.sh; do
        if [[ -f "$module" ]] && \
           [[ "$module" != */common.sh ]] && \
           [[ "$module" != */input-validation.sh ]] && \
           [[ "$module" != */safe_json.sh ]]; then
            source "$module"
        fi
    done

    # 新版模块最后加载，覆盖旧的界面与内核管理实现
    export BASE_DIR="$script_dir" APP_DIR="${script_dir}/app"
    local part
    for part in theme core_official menus; do
        source "${APP_DIR}/${part}.sh" || { echo "模块加载失败: $part"; exit 1; }
    done

    log_info "所有模块加载完成"
}

# 初始化数据目录 (数据结构规范)
init_data_dir() {
    mkdir -p "$DATA_DIR"
    mkdir -p "$SUBSCRIPTION_DIR"

    # 核心数据文件初始化，缺失时写入空结构
    ensure_json_file "$USERS_FILE" '{"users":[]}'
    ensure_json_file "$NODES_FILE" '{"nodes":[]}'
    ensure_json_file "$NODE_USERS_FILE" '{"bindings":[]}'
    ensure_json_file "${DATA_DIR}/subscriptions.json" '{"subscriptions":[]}'
    ensure_json_file "${DATA_DIR}/subscription_metadata.json" '{"subscriptions":[]}'
    ensure_json_file "${DATA_DIR}/outbounds.json" '{"outbounds":[],"endpoints":[]}'
    ensure_json_file "${DATA_DIR}/traffic_counters.json" '{"users":{}}'
    chmod 700 "$DATA_DIR" "$SUBSCRIPTION_DIR"
    chmod 600 "$DATA_DIR"/*.json 2>/dev/null || true
}

# =============================================================================
# sing-box 服务控制
# =============================================================================

start_singbox() {
    print_info "启动 sing-box 服务..."

    if ! systemctl is-active --quiet sing-box; then
        systemctl start sing-box

        if systemctl is-active --quiet sing-box; then
            print_success "sing-box 服务已启动"
        else
            print_error "sing-box 服务启动失败"
            print_info "查看日志: journalctl -u sing-box -n 50"
            return 1
        fi
    else
        print_warning "sing-box 服务已在运行"
    fi
}

stop_singbox() {
    print_info "停止 sing-box 服务..."

    if systemctl is-active --quiet sing-box; then
        systemctl stop sing-box

        if ! systemctl is-active --quiet sing-box; then
            print_success "sing-box 服务已停止"
        else
            print_error "sing-box 服务停止失败"
            return 1
        fi
    else
        print_warning "sing-box 服务未运行"
    fi
}

restart_singbox() {
    print_info "重启 sing-box 服务..."

    systemctl restart sing-box

    if systemctl is-active --quiet sing-box; then
        print_success "sing-box 服务已重启"
    else
        print_error "sing-box 服务重启失败"
        print_info "查看日志: journalctl -u sing-box -n 50"
        return 1
    fi
}

reload_singbox() {
    print_info "重载 sing-box 配置..."

    if systemctl is-active --quiet sing-box; then
        systemctl reload sing-box

        if [[ $? -eq 0 ]]; then
            print_success "sing-box 配置已重载"
        else
            print_error "sing-box 配置重载失败"
            return 1
        fi
    else
        print_warning "sing-box 服务未运行，无法重载"
        return 1
    fi
}

status_singbox() {
    print_info "sing-box 服务状态:"
    systemctl status sing-box --no-pager
}

view_logs() {
    print_info "sing-box 服务日志 (最近 50 行):"
    journalctl -u sing-box -n 50 --no-pager
}

# =============================================================================
# 状态信息获取函数
# =============================================================================

# 获取 sing-box 状态信息
get_singbox_status() {
    local version="未安装"
    local status="${RED}未运行${NC}"

    # 动态查找 sing-box 二进制位置（而不是只检查固定路径）
    if command -v sing-box &>/dev/null; then
        # 获取版本信息
        version=$(sing-box version 2>/dev/null | head -1 | awk '{print $3}')
        [[ -z "$version" ]] && version="unknown"

        # 检查服务运行状态
        if systemctl is-active --quiet sing-box; then
            status="${GREEN}运行中${NC}"
        else
            status="${RED}已停止${NC}"
        fi
    fi

    echo "$version|$status"
}

# 获取节点数量
get_nodes_count() {
    local count=0
    if [[ -f "${DATA_DIR}/nodes.json" ]]; then
        count=$(jq -r '.nodes | length' "${DATA_DIR}/nodes.json" 2>/dev/null || echo "0")
        if [[ -z "$count" || ! "$count" =~ ^[0-9]+$ ]]; then
            count=0
        fi
    fi
    echo "$count"
}

# 获取用户数量
get_users_count() {
    local count=0
    if [[ -f "${DATA_DIR}/users.json" ]]; then
        count=$(jq -r '.users | length' "${DATA_DIR}/users.json" 2>/dev/null || echo "0")
        if [[ -z "$count" || ! "$count" =~ ^[0-9]+$ ]]; then
            count=0
        fi
    fi
    echo "$count"
}

# 获取启用的用户数量
get_enabled_users_count() {
    local count=0
    if [[ -f "${DATA_DIR}/users.json" ]]; then
        count=$(jq -r '[.users[] | select(.enabled == true)] | length' "${DATA_DIR}/users.json" 2>/dev/null || echo "0")
        if [[ -z "$count" || ! "$count" =~ ^[0-9]+$ ]]; then
            count=0
        fi
    fi
    echo "$count"
}

# =============================================================================
# 主菜单
# =============================================================================

# sing-box 管理菜单

# 节点管理菜单
show_node_menu() {
    clear
    local nodes_count=$(get_nodes_count 2>/dev/null || echo "0")

    print_header "节点管理"
    echo ""
    print_section_start
    print_menu_info "  当前节点数" "${YELLOW}${nodes_count}${NC} 个"
    print_divider
    print_menu_item "1" "添加节点"
    print_menu_item "2" "删除节点"
    print_menu_item "3" "查看节点"
    print_menu_item "4" "修改节点"
    print_section_end
    print_nav_options "false" "true"
}

# 用户管理菜单
show_user_menu() {
    clear
    local users_count=$(get_users_count 2>/dev/null || echo "0")
    local enabled_count=$(get_enabled_users_count 2>/dev/null || echo "0")

    print_header "用户管理"
    echo ""
    print_section_start
    print_menu_info "  当前用户数" "${YELLOW}${users_count}${NC} 个 ${CYAN}(启用: ${GREEN}${enabled_count}${NC}${CYAN})${NC}"
    print_divider
    print_menu_item "1" "查看用户"
    print_menu_item "2" "添加用户"
    print_menu_item "3" "修改用户"
    print_menu_item "4" "删除用户"
    print_menu_item "5" "当前在线用户"
    print_section_end
    print_nav_options "false" "true"
}

# 获取绑定数量
get_bindings_count() {
    local count=0
    if [[ -f "${DATA_DIR}/node_users.json" ]]; then
        count=$(jq -r '.bindings | length' "${DATA_DIR}/node_users.json" 2>/dev/null || echo "0")
        if [[ -z "$count" || ! "$count" =~ ^[0-9]+$ ]]; then
            count=0
        fi
    fi
    echo "$count"
}

# 绑定管理菜单
show_binding_menu() {
    clear
    local bindings_count=$(get_bindings_count 2>/dev/null || echo "0")

    print_header "绑定管理"
    echo ""
    print_section_start
    print_menu_info "  当前绑定数" "${YELLOW}${bindings_count}${NC} 个"
    print_divider
    print_menu_item "1" "绑定用户到节点"
    print_menu_item "2" "解绑用户与节点"
    print_menu_item "3" "批量绑定用户"
    print_menu_item "4" "列出所有绑定"
    print_menu_item "5" "列出用户的绑定"
    print_menu_item "6" "列出节点的用户"
    print_menu_item "7" "清理空绑定"
    print_menu_item "8" "验证绑定完整性"
    print_section_end
    print_nav_options "false" "true"
}

# 配置管理菜单（已废弃，功能移至singbox管理）

# 获取服务状态显示

# 服务控制菜单

# =============================================================================
# 菜单处理函数
# =============================================================================

handle_node_menu() {
    while true; do
        show_node_menu
        choice=$(read_menu_choice "请选择")
        local ret=$?

        # 处理导航
        [[ $ret -eq 98 ]] && return  # 返回主菜单

        case "$choice" in
            1)
                menu_node_add
                [[ $? -eq 98 ]] && return  # 传播返回主菜单
                ;;
            2) delete_node; wait_for_input ;;
            3)
                # 合并列出节点和查看节点详情
                list_nodes true
                echo ""
                read -p "请输入要查看的节点序号 (直接按Enter返回): " node_idx
                if [[ -n "$node_idx" && "$node_idx" != "0" ]]; then
                    local port=$(get_node_port_by_index "$node_idx")
                    if [[ -n "$port" && "$port" != "null" ]]; then
                        show_node_detail "$port"
                    else
                        print_error "无效的节点序号"
                    fi
                    wait_for_input
                fi
                ;;
            4) modify_node_config; wait_for_input ;;
            *)
                print_error "无效选择"
                sleep 1
                ;;
        esac
    done
}

# 添加节点菜单（协议选择）
menu_node_add() {
    while true; do
        clear
        print_header "添加节点"
        echo ""

        print_section_start
        print_menu_info "  ${YELLOW}🚀 快速搭建（推荐）${NC}" ""
        print_menu_item "Q" "快速搭建" " - 一键配置常用节点"
        print_divider
        print_menu_info "  ${YELLOW}主流代理协议${NC}" ""
        print_menu_item "1" "VLESS" " - 通用代理（支持 XTLS）"
        print_menu_item "2" "VMess" " - V2Ray 经典协议"
        print_menu_item "3" "Trojan" " - TLS 伪装代理"
        print_menu_item "4" "Shadowsocks" " - 轻量级代理"
        print_divider
        print_menu_info "  ${YELLOW}高性能协议${NC}" ""
        print_menu_item "5" "Hysteria2" " - 基于 QUIC 高性能（推荐）"
        print_menu_item "6" "TUIC" " - QUIC 协议代理"
        print_divider
        print_menu_info "  ${YELLOW}抗审查/本地代理${NC}" ""
        print_menu_item "7" "Naive" " - 强抗审查代理"
        print_menu_item "8" "Mixed" " - HTTP + SOCKS5 混合"
        print_menu_item "9" "HTTP" " - HTTP 代理"
        print_menu_item "10" "SOCKS" " - SOCKS5 代理"
        print_menu_item "11" "AnyTLS" " - 流量填充混淆（sing-box 1.12.0+）"
        print_menu_item "12" "Hysteria v1" " - QUIC 高性能经典版"
        print_menu_item "13" "ShadowTLS v3" " - TLS 流量伪装"
        print_section_end

        print_nav_options "true" "true"
        choice=$(read_menu_choice "请选择协议")
        local ret=$?

        # 处理导航
        [[ $ret -eq 99 ]] && return 0  # 返回上级
        [[ $ret -eq 98 ]] && return 98  # 返回主菜单

        case $choice in
            q|Q)
                menu_quick_setup
                [[ $? -eq 98 ]] && return 98  # 传播返回主菜单
                continue
                ;;
            1) add_vless_node ;;
            2) add_vmess_node ;;
            3) add_trojan_node ;;
            4) add_shadowsocks_node ;;
            5) add_hysteria2_node ;;
            6) add_tuic_node ;;
            7) add_naive_node ;;
            8) add_mixed_node ;;
            9) add_http_inbound_node ;;
            10) add_socks_inbound_node ;;
            11) add_anytls_node ;;
            12) add_hysteria_node ;;
            13) add_shadowtls_node ;;
            *) print_error "无效选择" ;;
        esac

        read -p "按 Enter 键继续..."
    done
}

handle_user_menu() {
    while true; do
        show_user_menu
        choice=$(read_menu_choice "请选择")
        local ret=$?

        # 处理导航
        [[ $ret -eq 98 ]] && return  # 返回主菜单

        case "$choice" in
            1)
                view_users_menu
                [[ $? -eq 98 ]] && return  # 传播返回主菜单
                ;;
            2) add_global_user; wait_for_input ;;
            3)
                modify_user_menu
                [[ $? -eq 98 ]] && return  # 传播返回主菜单
                ;;
            4) delete_users_batch; wait_for_input ;;
            5) show_online_users; wait_for_input ;;
            *)
                print_error "无效选择"
                sleep 1
                ;;
        esac
    done
}

handle_binding_menu() {
    while true; do
        show_binding_menu
        choice=$(read_menu_choice "请选择")
        local ret=$?

        # 处理导航
        [[ $ret -eq 98 ]] && return  # 返回主菜单

        case "$choice" in
            1) bind_users_to_node_smart; wait_for_input ;;
            2) unbind_user_from_node; wait_for_input ;;
            3) batch_bind_users_to_node; wait_for_input ;;
            4) show_user_node_bindings all; wait_for_input ;;
            5) show_user_node_bindings user; wait_for_input ;;
            6) show_user_node_bindings node; wait_for_input ;;
            7) clean_empty_bindings; wait_for_input ;;
            8) validate_binding_integrity; wait_for_input ;;
            *)
                print_error "无效选择"
                sleep 1
                ;;
        esac
    done
}

# =============================================================================
# 脚本管理和关于信息
# =============================================================================

# 关于脚本

# =============================================================================
# 主程序
# =============================================================================

main() {
    local run_mode="${1:-}"
    source_modules
    require_root
    init_data_dir

    # 防止交互管理和定时任务并发覆盖数据文件
    if command -v flock >/dev/null 2>&1; then
        exec {MANAGER_LOCK_FD}>"${DATA_DIR}/manager.lock"
        flock -n "$MANAGER_LOCK_FD" || { print_error "已有管理或用户限制任务正在运行，请稍后重试"; return 1; }
    fi

    if command -v recover_interrupted_transaction >/dev/null 2>&1; then
        recover_interrupted_transaction || return 1
        init_data_dir
    fi

    if [[ "$run_mode" == "--restore-port-hopping" ]]; then
        restore_port_hopping_rules_from_nodes_file "$NODES_FILE"
        return $?
    fi

    init_admin_user
    initialize_runtime_state

    if [[ "$run_mode" == "--enforce-limits" ]]; then
        check_all_user_limits
        return $?
    fi

    [[ -f "$SINGBOX_SERVICE" ]] && { ensure_user_limits_timer || print_warning "用户限制定时器初始化失败"; }
    ensure_subscription_server_runtime || print_warning "订阅服务自动恢复失败，请在订阅管理中手动重启"

    main_loop
}

main "$@"
