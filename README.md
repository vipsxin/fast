# Fast 一体化管理脚本

在一个菜单里完成 VPS 的系统安全、网站、代理节点和 Cloudflare 隧道管理。

## 安装

使用 root 执行：

```bash
bash <(wget -qO- https://raw.githubusercontent.com/vipsxin/fast/main/install.sh)
```

安装后输入 `fast` 打开菜单。

## 环境要求

- 需要 systemd，不支持 Alpine。
- Caddy 功能支持 Debian 12/13、Ubuntu 22.04/24.04。
- 固定隧道节点和内核备份支持 amd64、arm64。

## 主菜单

| 编号 | 功能 | 说明 |
|---|---|---|
| 1 | 更新系统及依赖 | 新系统首次可更新|
| 2 | 防火墙安装管理 | UFW、节点端口、端口跳跃 |
| 3 | Fail2ban 安装管理 | SSH 端口、登录方式、回滚 |
| 4 | Caddy 安装管理 | PHP、File Browser、检查、更新、卸载 |
| 5 | sing-box 安装管理 | 官方内核、版本切换、出站规则 |
| 6 | 用户与节点管理 | 订阅、绑定、在线用户 |
| 7 | 域名和证书管理 | 可查看 Caddy、宝塔证书（只读） |
| 8 | 系统工具箱 | 见下文常见功能 |
| 9 | BBR 加速管理 |Google 原版BBR |
| 10 | CF 隧道管理 | 固定隧道节点、Argo、WARP |
| 11 | 脚本管理 | 更新、卸载 |
| 12 | 关于脚本 | 采用Claude、GPT、Gemini协作|
| X | 退出 | |

## 系统工具箱

本机功能：创建 Swap、查看系统环境、一键体检。

第三方脚本（以 root 运行，执行前需确认）：

| 功能 | 来源 |
|---|---|
| 宝塔面板 | 脚本执行时显示下载地址 |
| sing-box-yg | 可能与本脚本冲突 |
| 融合怪测评 | [oneclickvirt/ecs](https://github.com/oneclickvirt/ecs) |
| 一键重装 Debian 12/13 | [leitbogioro/Tools](https://github.com/leitbogioro/Tools) |
| Realm 端口转发 | [wcwq98/realm](https://github.com/wcwq98/realm) |
| Gost v2 端口转发（旧版） | [KANIKIG/Multi-EasyGost](https://github.com/KANIKIG/Multi-EasyGost) |

> **警告：** 一键重装会清空整块硬盘。仅用于独立虚拟化（如 KVM），执行前请备份并确认有 VNC 控制台。

## CF 固定隧道节点

1. 在主菜单 5 安装 sing-box。
2. 在 Cloudflare 后台创建隧道，复制 Token。
3. 进入 `10 → 1`，填写 Token、域名、端口和协议。
4. 回到 Cloudflare 添加路由，将域名指向 `http://localhost:端口`，或`HTTP://127.0.0.1:对应singbox节点端口`。

## sing-box 内核与备用源

默认从 [SagerNet/sing-box](https://github.com/SagerNet/sing-box) 官方 Release 下载。版本信息获取失败或下载失败时，改用本仓库 `singbox-backup` Release 中的备份，并校验 SHA256。

- 备份只用于“最新稳定版”或与备份相同的指定版本，测试版不使用。
- 服务器版本比备份新时不会降级。
- 更新备份：`Actions` → “备份 sing-box” → `Run workflow`，填写版本号。

## 已知限制

- 官方内核不含 `v2ray_api`，**按用户流量统计和流量配额不可用**，到期限制仍有效。
- 在线用户按最近几分钟的运行日志估算。

## 目录结构

| 路径 | 内容 |
|---|---|
| `singbox-manager.sh` | 主入口 |
| `app/` | 界面、菜单、Caddy、安全、工具箱、固定隧道 |
| `modules/` | 节点、用户、订阅、域名证书、隧道、BBR 等 |
| `scripts/` | 备份与诊断工具（手动运行） |
| `.github/workflows/` | sing-box 备份等自动任务 |

## 致谢

主代码来源于 s-singbox。sing-box 备份安装包来自 SagerNet 官方发布，多方AI工具协作，遵循其原许可证。
