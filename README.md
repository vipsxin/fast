# Fast 一体化管理脚本

系统安全、Caddy 网站与官方 sing-box 的一体化管理脚本。

## 安装（root）

```bash
bash <(wget -qO- https://raw.githubusercontent.com/vipsxin/fast/main/install.sh)
```

安装后输入 `fast` 打开菜单。

## 菜单

| 编号 | 功能 |
|---|---|
| 1 | 更新系统及依赖 |
| 2 | 防火墙安装管理（UFW、节点端口、端口跳跃） |
| 3 | Fail2ban 安装管理（SSH 端口、登录方式、回滚） |
| 4 | Caddy 安装管理（PHP、File Browser、检查、更新、卸载） |
| 5 | sing-box 安装管理（仅官方内核） |
| 6 | 用户与节点管理（含订阅、绑定、在线用户） |
| 7 | 域名和证书管理 |
| 8 | 系统工具箱（Swap、体检、第三方面板） |
| 9 | BBR 加速管理 |
| 10 | CF 隧道管理 |
| 11 | 脚本管理 |
| 12 | 关于脚本 |
| X | 退出脚本 |

## 结构

- `singbox-manager.sh`：主入口
- `app/`：界面与新模块
- `modules/`：sing-box 引擎（节点、用户、订阅、域名证书、隧道、BBR 等）

## 与 1.x 的差异

- 只使用 SagerNet 官方内核，自编译相关代码已删除。
- 官方内核不含 `v2ray_api`：**按用户流量统计与流量配额不可用**，到期限制仍有效。
- 在线用户按最近几分钟的运行日志估算。
- Caddy 功能支持 Debian 12/13、Ubuntu 22.04/24.04。
- 整个脚本需要 systemd，不支持 Alpine。
主代码来源于s-singbox
