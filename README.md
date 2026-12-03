<p align="center">
  <img src="assets/icons/app_icon.png" width="96" height="96" alt="NekoProxy">
</p>

<h1 align="center">NekoProxy</h1>

<p align="center">
  面向 Android、Windows 与 Linux 的 <a href="https://github.com/SagerNet/sing-box">sing-box</a> 跨平台客户端。
</p>

<p align="center">
  <a href="https://github.com/Sh1rokoDev/NekoProxy/releases"><img src="https://img.shields.io/github/v/release/Sh1rokoDev/NekoProxy?style=flat-square" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Sh1rokoDev/NekoProxy?style=flat-square" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-Android%20%7C%20Windows%20%7C%20Linux-blue?style=flat-square" alt="Platforms">
  <img src="https://img.shields.io/badge/core-sing--box-informational?style=flat-square" alt="sing-box">
</p>

## 特性

- **配置管理**：支持 sing-box JSON、Base64 订阅、分享链接及二维码导入，内置分组管理、测速自动选点与订阅流量统计。
- **分流引擎**：规则 / 全局 / 直连模式，支持域名、IP、进程名与包名规则；内置 v2fly GeoSite / GeoIP 并支持应用内校验更新。
- **链式代理**：支持独立 WireGuard 出站，或作为前置跳点与 sing-box 节点组成双跳链式代理（`WireGuard -> sing-box`）。
- **可观测性**：实时速率、活动连接、运行日志、完整配置预览、加密备份，以及基于 [IPQuery](https://ipquery.io/developers/api) 等服务的连通性与出口归属检测。

## 支持协议

- **代理协议**：Shadowsocks、VMess、VLESS (REALITY)、Trojan、Hysteria 2 (`hysteria2://` / `hy2://` / `hy://`)、TUIC、AnyTLS、SOCKS5、HTTP / HTTPS
- **WireGuard**：支持 `.conf`、表单及二维码导入，支持完整 `.conf` 导出

## 安装

从 [GitHub Releases](https://github.com/Sh1rokoDev/NekoProxy/releases) 获取对应平台产物：

| 平台 | 构建产物 | 环境要求 |
| :--- | :--- | :--- |
| **Android (ARM64)** | `*-android-arm64.apk` | Android 7.0 (API 24)+ |
| **Windows (x64)** | `*-windows-x64-setup.exe` / `*-windows-x64.zip` | 需管理员权限运行 |
| **Linux (x64)** | `*-linux-x64.deb` | Ubuntu 24.04 LTS+ |

## 平台与路由说明

- **接管行为**：系统代理支持热切换，TUN / VPN 切换需重启核心；规则模式内置可编辑私网直连规则。
- **Android**：单 VPN 实例接管，支持分应用代理；关闭 VPN 时保留本地代理端口。双栈 WireGuard 的 IPv6 接管由「启用 IPv6」控制（纯 IPv6 配置自动接管）。
- **Windows**：系统代理与 TUN 独立控制；仅启用系统代理时仅回环绕过，分流交由规则引擎。独立 WireGuard TUN 单对端 `/0` 自动启用会话断网保护。
- **Linux**：默认提供回环混合端口（系统代理支持 GNOME 与 KDE Plasma 5/6）。启用 TUN 需加入 `nekoproxy-tun` 组并重新登录，使用 `systemd-resolved` 时需确保 `polkitd` 运行：
  ```bash
  sudo usermod -aG nekoproxy-tun "$(id -un)"
  ```
- **WireGuard 链式路由**：WireGuard 独立分组，不参与 sing-box 自动选点。链式模式下，直连目标 IP 与第二跳服务端 IP 均按 `AllowedIPs` 决定是否入隧道，命中地址在隧道异常时不回退物理网络；TUN 局域网直连仅排除未被 `AllowedIPs` 覆盖的网段，且不启用 Windows 断网保护。

## 从源码构建

### 环境要求

- Flutter `3.50.1` · Go `1.26.11+` · PowerShell `7`

```bash
flutter pub get
pwsh ./scripts/go-runtime.ps1 test -tags with_gvisor,with_quic,with_wireguard,with_utls ./...
```

### 平台打包

| 目标平台 | 脚本目录 | 构建环境与依赖 |
| :--- | :--- | :--- |
| **Windows x64** | `scripts/windows/` | Windows（开发者模式）、Visual Studio C++ 桌面开发、Windows SDK、NSIS 3.x |
| **Android ARM64** | `scripts/android/` | Windows（开发者模式）、JDK 21+（CI 使用 25）、Android SDK 37.0、Build Tools `37.0.0`、NDK `30.0.16248370` |
| **Linux x64** | `scripts/linux/` | x86_64 Linux (Ubuntu 24.04 LTS)、Clang、CMake、Ninja、pkg-config、`libgtk-3-dev`、`libsecret-1-dev`、`libstdc++-12-dev`、`dpkg-deb` |

在目标平台依次执行 `build.ps1`、`package.ps1`、`verify.ps1`（以 Windows 为例）：

```powershell
pwsh ./scripts/windows/build.ps1
pwsh ./scripts/windows/package.ps1
pwsh ./scripts/windows/verify.ps1
```

- `go-runtime.ps1` 与构建脚本自动解析最新稳定版 `sing-box` 模块并同步 GeoSite / GeoIP；`runtime/go.mod` 作为 IDE 基线。
- 打包产物、SHA-256 与规则清单默认输出至 `dist/`（支持 `-OutputDir`）；Linux `verify.ps1` 支持 `-InstallAndTest` 执行安装与运行测试。
- 本地 Android Release 默认使用调试签名；正式签名与多端统一规则集由 [GitHub Actions 发布工作流](.github/workflows/release.yml) 完成。

## 反馈与许可

提交 Issue 请附带应用与系统版本、接管方式（VPN / 系统代理 / TUN）、复现步骤及脱敏后的运行日志。

本项目按 [GPL-3.0-or-later](LICENSE) 开源，第三方组件与规则集许可见 [第三方许可声明](third_party/THIRD_PARTY_NOTICES.md)。
