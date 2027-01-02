#!/usr/bin/env bash
# 模块：sing-box 安装管理（仅使用 SagerNet 官方 Release，不做任何自定义编译）
SINGBOX_PREV_DIR="${DATA_DIR}/kernel-previous"

# 官方内核的连接数据不含用户名：在线用户一律按运行日志估算
singbox_has_online_user_capability() { return 1; }

resolve_official_release() {
    local requested=${1:-latest} base="https://api.github.com/repos/SagerNet/sing-box/releases" url release
    case "$requested" in
        latest) url="$base/latest" ;;
        beta)   url="$base?per_page=15" ;;
        *) [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || return 1
           url="$base/tags/v${requested}" ;;
    esac
    release=$(curl -fsSL --retry 3 --connect-timeout 15 -H 'Accept: application/vnd.github+json' "$url") || return 1
    [[ "$requested" == beta ]] && release=$(jq -c '[.[] | select(.draft == false and .prerelease == true)][0] // empty' <<< "$release")
    jq -e '.draft == false and (.tag_name | type == "string")' <<< "$release" >/dev/null 2>&1 || return 1
    printf '%s\n' "$release"
}

# 事务式切换内核：任一步失败即还原二进制、服务文件与配置
install_kernel_candidate_transaction() {
    local candidate=$1 version=$2 start=${4:-true}
    local target="${SINGBOX_INSTALL_BIN:-/usr/local/bin/sing-box}" tx current was_active=false
    [[ -x "$candidate" ]] || return 1
    validate_official_kernel_candidate "$candidate" "$version" || return 1
    tx=$(mktemp -d "${SINGBOX_BUILD_DIR}/tx.XXXXXX") || return 1
    current=$(get_singbox_bin)
    if [[ -x "$current" ]]; then cp -a "$current" "$tx/sing-box" || { rm -rf "$tx"; return 1; }; fi
    if [[ -f "$SINGBOX_SERVICE" ]]; then cp -a "$SINGBOX_SERVICE" "$tx/service" || { rm -rf "$tx"; return 1; }; fi
    if [[ -f "$SINGBOX_CONFIG" ]]; then cp -a "$SINGBOX_CONFIG" "$tx/config.json" || { rm -rf "$tx"; return 1; }; fi
    systemctl is-active --quiet sing-box 2>/dev/null && was_active=true

    _kernel_rollback() {
        print_error "切换失败，正在恢复原内核"
        systemctl stop sing-box 2>/dev/null || true
        if [[ -f "$tx/sing-box" ]]; then install -m 0755 "$tx/sing-box" "$target"; else rm -f "$target"; fi
        if [[ -f "$tx/service" ]]; then cp -a "$tx/service" "$SINGBOX_SERVICE"; else rm -f "$SINGBOX_SERVICE"; fi
        [[ -f "$tx/config.json" ]] && cp -a "$tx/config.json" "$SINGBOX_CONFIG"
        systemctl daemon-reload
        [[ "$was_active" == true ]] && systemctl restart sing-box 2>/dev/null
        rm -rf "$tx"
    }

    install -m 0755 "$candidate" "${target}.new" && mv -f "${target}.new" "$target" || { _kernel_rollback; return 1; }
    SINGBOX_BIN="$target"; hash -r
    if [[ -f "$tx/config.json" ]]; then
        adapt_config_for_binary "$target" "$tx/config.json" "$tx/adapted.json" \
            && install -m 0600 "$tx/adapted.json" "$SINGBOX_CONFIG" || { _kernel_rollback; return 1; }
    fi
    create_systemd_service "$target" && systemctl daemon-reload || { _kernel_rollback; return 1; }
    systemctl enable sing-box >/dev/null 2>&1 || true
    systemctl enable --now sing-box-user-limits.timer >/dev/null 2>&1 || print_warning "用户限制定时器启用失败"
    if [[ "$start" == true ]]; then
        systemctl restart sing-box && sleep 2 && systemctl is-active --quiet sing-box || { _kernel_rollback; return 1; }
    fi
    if [[ -f "$tx/sing-box" ]]; then
        mkdir -p "$SINGBOX_PREV_DIR" && install -m 0755 "$tx/sing-box" "$SINGBOX_PREV_DIR/sing-box"
    fi
    printf '%s\n' "$version" > "${DATA_DIR}/installed_version"
    rm -f "${DATA_DIR}/project_kernel.json"
    rm -rf "$tx"
    print_success "sing-box 官方内核 v${version} 已就绪"
}

# 选择版本，结果写入 SB_REQUESTED
choose_official_version() {
    local c
    print_menu_item 1 "最新稳定版" " （推荐）"
    print_menu_item 2 "指定版本"
    print_menu_item 3 "最新测试版"
    print_menu_item 0 "返回"
    read -r -p " 请选择 [默认 1]: " c || return 1
    case "${c:-1}" in
        1) SB_REQUESTED=latest ;;
        2) read -r -p " 版本号（例如 1.13.0）: " SB_REQUESTED || return 1
           [[ "$SB_REQUESTED" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { print_error "版本号格式无效"; return 1; } ;;
        3) SB_REQUESTED=beta ;;
        *) return 1 ;;
    esac
}

install_sing-box() {
    prepare_singbox_storage || return 1
    local SB_REQUESTED start=true
    choose_official_version || return 0
    [[ -f "$SINGBOX_CONFIG" ]] || start=false
    download_and_install_official_singbox "$SB_REQUESTED" "$start" || { print_error "安装失败，原内核未改动或已回滚"; return 1; }
    [[ -f "$SINGBOX_CONFIG" ]] || create_default_config || return 1
    generate_singbox_config && restart_sing-box
}

update_sing-box() {
    prepare_singbox_storage || return 1
    local SB_REQUESTED
    choose_official_version || return 0
    download_and_install_official_singbox "$SB_REQUESTED" true || { print_error "更新失败，原内核已保留或回滚"; return 1; }
    { generate_singbox_config && restart_sing-box; } || print_warning "内核已切换，但配置未能重新生成，请查看日志"
}

rollback_sing-box() {
    local prev="$SINGBOX_PREV_DIR/sing-box" version tmp
    [[ -x "$prev" ]] || { print_warning "没有可回退的上一版本"; return 1; }
    version=$("$prev" version 2>/dev/null | awk 'NR==1{print $3}')
    confirm "回退到 sing-box v${version}？" || return 0
    mkdir -p "$SINGBOX_BUILD_DIR"
    tmp=$(mktemp "${SINGBOX_BUILD_DIR}/rollback.XXXXXX") || return 1
    install -m 0755 "$prev" "$tmp"
    install_kernel_candidate_transaction "$tmp" "$version" official true
    local rc=$?
    rm -f "$tmp"
    return $rc
}
