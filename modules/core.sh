#!/bin/bash

#================================================================
# 内核管理模块
# 功能：安装、卸载、更新、启动、停止 sing-box
#================================================================

# 下载后执行官方安装脚本，避免网络响应在管道中被直接交给 shell。



# 安装 sing-box（使用官方安装脚本）

# 卸载 sing-box（使用包管理器）
uninstall_sing-box() {
    print_warning "开始卸载 sing-box..."
    echo ""

    # 检查是否已安装
    if ! command -v sing-box &>/dev/null; then
        print_error "sing-box 未安装"
        return 1
    fi

    # 显示当前版本
    local installed_version=$(get_singbox_version_number || echo 未知)
    print_info "当前安装版本: ${installed_version}"

    # 显示将要删除的内容
    echo ""
    echo -e "${YELLOW}将执行以下操作：${NC}"
    echo "  1. 使用包管理器卸载 sing-box"
    echo "  2. 清理配置和数据目录（可选）"
    echo ""

    read -p "确认卸载 sing-box？[y/N]: " confirm
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        print_info "取消卸载"
        return 0
    fi

    echo ""

    # 1. 停止服务
    if systemctl is-active --quiet sing-box 2>/dev/null; then
        print_info "停止 sing-box 服务..."
        systemctl stop sing-box
        print_success "服务已停止"
    fi

    # 2. 禁用服务
    if systemctl is-enabled --quiet sing-box 2>/dev/null; then
        print_info "禁用 sing-box 服务..."
        systemctl disable sing-box 2>/dev/null
        print_success "服务已禁用"
    fi
    systemctl disable --now sing-box-user-limits.timer 2>/dev/null || true

    # 3. 使用包管理器卸载
    print_info "使用包管理器卸载 sing-box..."
    local uninstall_success=false

    if command -v apt-get &>/dev/null; then
        # Debian/Ubuntu
        print_info "检测到 APT 包管理器"
        if dpkg -l | grep -q sing-box; then
            apt-get remove -y sing-box
            apt-get purge -y sing-box  # 完全删除包括配置文件
            uninstall_success=true
        else
            print_warning "未找到 sing-box 软件包"
        fi
    elif command -v dnf &>/dev/null; then
        # RedHat/CentOS (DNF)
        print_info "检测到 DNF 包管理器"
        if dnf list installed | grep -q sing-box; then
            dnf remove -y sing-box
            uninstall_success=true
        else
            print_warning "未找到 sing-box 软件包"
        fi
    elif command -v yum &>/dev/null; then
        # RedHat/CentOS (YUM)
        print_info "检测到 YUM 包管理器"
        if yum list installed | grep -q sing-box; then
            yum remove -y sing-box
            uninstall_success=true
        else
            print_warning "未找到 sing-box 软件包"
        fi
    elif command -v pacman &>/dev/null; then
        # Arch Linux
        print_info "检测到 Pacman 包管理器"
        if pacman -Q sing-box &>/dev/null; then
            pacman -R --noconfirm sing-box
            uninstall_success=true
        else
            print_warning "未找到 sing-box 软件包"
        fi
    elif command -v opkg &>/dev/null; then
        # OpenWrt
        print_info "检测到 Opkg 包管理器"
        if opkg list-installed | grep -q sing-box; then
            opkg remove sing-box
            uninstall_success=true
        else
            print_warning "未找到 sing-box 软件包"
        fi
    fi

    # 如果包管理器卸载失败，尝试手动删除
    if [[ "$uninstall_success" == "false" ]] && command -v sing-box &>/dev/null; then
        print_warning "包管理器未找到 sing-box，尝试手动删除..."

        # 查找 sing-box 二进制位置
        local singbox_path=$(which sing-box)
        if [[ -n "$singbox_path" ]]; then
            rm -f "$singbox_path"
            print_success "已删除: $singbox_path"
        fi

        # 删除 systemd 服务
        if [[ -f "/etc/systemd/system/sing-box.service" ]]; then
            rm -f /etc/systemd/system/sing-box.service
            print_success "已删除服务文件"
        fi
        rm -f /etc/systemd/system/sing-box-user-limits.service /etc/systemd/system/sing-box-user-limits.timer
        if [[ -f "/lib/systemd/system/sing-box.service" ]]; then
            rm -f /lib/systemd/system/sing-box.service
            print_success "已删除服务文件"
        fi

        systemctl daemon-reload
    fi

    # 清理由本项目源码构建安装的内核，不触碰未受本项目管理的其他文件。
    if [[ -f "${DATA_DIR}/installed_version" && -f "/usr/local/bin/sing-box" ]]; then
        rm -f "/usr/local/bin/sing-box"
        print_success "已删除项目管理的 sing-box 内核: /usr/local/bin/sing-box"
    fi

    # 4. 询问是否删除配置和数据
    echo ""
    read -p "是否删除配置和数据目录？[y/N]: " delete_data
    if [[ "$delete_data" == "y" || "$delete_data" == "Y" ]]; then
        print_info "删除配置和数据目录..."

        # 删除配置目录
        if [[ -d "$SINGBOX_DIR" ]]; then
            rm -rf "$SINGBOX_DIR"
            print_success "已删除: $SINGBOX_DIR"
        fi

        if [[ -d "$DATA_DIR" && "$DATA_DIR" == "/var/lib/sing-box" ]]; then
            rm -rf "$DATA_DIR"
            print_success "已删除: $DATA_DIR"
        fi

        # 删除系统配置（如果存在）
        if [[ -d "/etc/sing-box" ]]; then
            rm -rf /etc/sing-box
            print_success "已删除: /etc/sing-box"
        fi

        # 删除备份文件
        rm -f "${SINGBOX_DIR}.backup"* 2>/dev/null || true
        rm -f /tmp/singbox_* 2>/dev/null || true
    else
        print_info "保留配置和数据目录"
        print_info "配置目录: $SINGBOX_DIR"
    fi

    # 5. 清理 systemd
    print_info "清理 systemd..."
    systemctl daemon-reload
    systemctl reset-failed sing-box 2>/dev/null || true

    echo ""
    # 验证卸载结果
    if command -v sing-box &>/dev/null; then
        print_error "❌ 卸载未完全成功，sing-box 命令仍然存在"
        print_info "可能需要手动删除: $(which sing-box)"
        return 1
    else
        print_success "✅ sing-box 卸载完成"
        return 0
    fi
}

# 更新 sing-box（使用包管理器或官方脚本）

# 启动 sing-box
start_sing-box() {
    if systemctl is-active --quiet sing-box; then
        print_warning "sing-box 已在运行"
        return 0
    fi

    print_info "启动 sing-box..."
    systemctl start sing-box

    sleep 2
    if systemctl is-active --quiet sing-box; then
        print_success "sing-box 启动成功"
    else
        print_error "sing-box 启动失败"
        systemctl status sing-box
        return 1
    fi
}

# 停止 sing-box
stop_sing-box() {
    if ! systemctl is-active --quiet sing-box; then
        print_warning "sing-box 未运行"
        return 0
    fi

    print_info "停止 sing-box..."
    systemctl stop sing-box

    sleep 1
    if ! systemctl is-active --quiet sing-box; then
        print_success "sing-box 停止成功"
    else
        print_error "sing-box 停止失败"
        return 1
    fi
}

# 重启 sing-box
restart_sing-box() {
    print_info "重启 sing-box..."
    systemctl restart sing-box

    sleep 2
    if systemctl is-active --quiet sing-box; then
        print_success "sing-box 重启成功"
    else
        print_error "sing-box 重启失败"
        systemctl status sing-box
        return 1
    fi
}

# 查看版本
show_version() {
    if ! command -v sing-box &>/dev/null; then
        print_error "sing-box 未安装"
        return 1
    fi

    echo -e "${CYAN}sing-box 版本信息：${NC}"
    sing-box version
}

# 创建默认配置
create_default_config() {
    print_info "生成默认配置文件: $SINGBOX_CONFIG"

    cat > "$SINGBOX_CONFIG" <<'EOF'
{
  "log": {
    "disabled": false,
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "https",
        "tag": "dns-remote",
        "server": "1.1.1.1",
        "server_port": 443,
        "path": "/dns-query"
      },
      {
        "type": "local",
        "tag": "dns-local"
      }
    ],
    "rules": [],
    "final": "dns-remote"
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct-out"
    },
    {
      "type": "block",
      "tag": "block-out"
    }
  ],
  "route": {
    "default_domain_resolver": "dns-local",
    "rules": [
      {
        "protocol": "dns",
        "action": "route",
        "outbound": "direct-out"
      }
    ],
    "final": "direct-out",
    "auto_detect_interface": true
  }
}
EOF

    # 验证配置文件
    if [[ ! -f "$SINGBOX_CONFIG" ]]; then
        print_error "配置文件创建失败"
        return 1
    fi

    # 检查文件大小
    local file_size=$(stat -c%s "$SINGBOX_CONFIG" 2>/dev/null || stat -f%z "$SINGBOX_CONFIG" 2>/dev/null)
    if [[ -z "$file_size" || "$file_size" -eq 0 ]]; then
        print_error "配置文件为空"
        return 1
    fi

    # 验证 JSON 格式
    if command -v jq &>/dev/null; then
        if ! jq empty "$SINGBOX_CONFIG" 2>/dev/null; then
            print_error "配置文件 JSON 格式错误"
            cat "$SINGBOX_CONFIG"
            return 1
        fi
    fi

    # 使用 sing-box 验证配置
    if command -v sing-box &>/dev/null; then
        print_info "使用 sing-box 验证配置..."
        if sing-box check -c "$SINGBOX_CONFIG" 2>&1 | tee /tmp/singbox_check.log; then
            print_success "配置文件验证通过"
        else
            print_error "配置文件验证失败"
            cat /tmp/singbox_check.log
            return 1
        fi
    fi

    print_success "配置文件创建成功 (大小: ${file_size} 字节)"
    return 0
}

# 创建 systemd 服务
# 注意：官方安装脚本会自动创建服务，此函数仅用于特殊情况
