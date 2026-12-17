# FlClash USB Auto-Switch（安卓 USB + 电脑热点无感切换工具）

> 解决 Windows 连接安卓 USB 共享网络 / 手机热点时的双层代理卡顿、插拔 USB 后手动切网以及 FlClash TUN 兼容性痛点。

提供两种独立工作模式，按需二选一即可：

- **模式一（经典模式）**：电脑无独立节点时，通过 `adb forward` 将手机端 Clash `7890` 端口映射给电脑 FlClash 使用。
- **模式二（推荐·零侵入无感切换）**：电脑已有正常运行的 FlClash / 代理客户端，**完全不修改或重启电脑现有 FlClash 配置**，利用 `rndis,adb` 复合 USB 网络共享 + Windows 双网卡 `InterfaceMetric` 优先级实现 **USB 有线 ↔ Wi-Fi 热点毫秒级无感切换**。

---

## 模式二：安卓 USB 有线 ↔ Wi-Fi 热点无感切换（不动 FlClash）

### 核心特性

1. **零侵入 FlClash 与系统代理**：不读写 `%APPDATA%\com.follow\clash`、不重启 FlClash、不改 Windows 系统代理或环境变量；系统默认路由切换后，TUN 自动无感跟随。
2. **插线自动开启 `rndis,adb` 有线共享**：检测到已授权的 Android 设备且无 RNDIS 网卡时，自动执行 `svc usb setFunctions rndis,adb`（开启 USB 有线共享的同时保留 ADB 调试）。
3. **双网卡优先级无感切换**：
   - 有线 USB RNDIS 就绪后自动设为 `InterfaceMetric = 15`（主出口）；
   - Wi-Fi 热点保持连接并设为 `InterfaceMetric = 30`（热备）；
   - 拔掉 USB 线后毫秒级回落 Wi-Fi 热点；若此时 WLAN 断开且配置了本地热点名，自动尝试重连热点。
4. **最高权限开机静默自启**：通过 Windows 计划任务 `AndroidTetherSeamless`（`RunLevel Highest` + `wscript.exe` 无黑框）在登录后自动运行，日常改网卡 Metric 不再弹出 UAC。

### 快速使用（模式二）

1. **配置可选热备 Wi-Fi 热点名称**（不进 Git）：在仓库根目录新建 `tether-config.local.json`：
   ```json
   {
     "HotspotSsid": "你的手机热点名称"
   }
   ```
2. **安装开机静默自启**：右键或直接双击 [安装安卓无感切换自启.bat](./安装安卓无感切换自启.bat)（会请求一次管理员 UAC 授权）。
3. **查看状态与诊断**：双击 [安卓热点状态诊断.bat](./安卓热点状态诊断.bat) 查看当前主出口、RNDIS/WLAN Metric、ADB、FlClash TUN 与连通性延迟。
4. **前台调试 / 卸载还原**：
   - 前台日志调试：[安卓无感切换.bat](./安卓无感切换.bat)
   - 卸载自启并恢复自动 Metric：[卸载安卓无感切换自启.bat](./卸载安卓无感切换自启.bat)

---

## 模式一：ADB 转发手机代理至电脑（经典模式）

1. **按需激活与无感切换（未连手机只跑常规 FlClash）**
   - 开机后通过 `wscript.exe` + `launch-watch-silent.vbs` 全静默后台守护，**无黑框闪烁**；未连接手机或未开启手机代理时，守护进程安静待机，**完全不改动电脑原有 FlClash**。
   - 一旦检测到已授权手机的 `7890` 代理端口，自动建立 ADB 转发并切换至统一本地配置 `手机USB+热点无感切换`（ID `390000000000000001`），内建 `Auto-Exit` 故障转移组。
   - 拔掉 USB 或关掉手机代理时，自动清理 `17890` 转发并切回电脑原有的常规 FlClash 配置（`Base`）。
2. **修复 FlClash 在 USB RNDIS / 移动网络下的关键阻塞**
   - 将 TUN MTU 调整以匹配移动蜂窝网卡 MTU，消除长流分片丢包；添加 QUIC 屏蔽规则强制回落 TCP。
3. **ADB 端到端探活与自动重建**
   - 通过真实 SOCKS5 握手验证 `127.0.0.1:17890` 穿透 ADB 到达手机核心；发现假活自动 `adb forward --remove` 并重建。

## 目录说明

| 文件 | 模式 | 用途 |
| --- | --- | --- |
| [android-tether-seamless.ps1](./android-tether-seamless.ps1) | 模式二 | 零侵入有线/无线无感切换与状态诊断脚本（`Watch`/`Once`/`Status`/`Restore`） |
| [launch-tether-silent.vbs](./launch-tether-silent.vbs) | 模式二 | 无黑框静默拉起 `android-tether-seamless.ps1` |
| [install-tether-autostart.ps1](./install-tether-autostart.ps1) | 模式二 | 注册最高权限计划任务 `AndroidTetherSeamless` |
| [安装安卓无感切换自启.bat](./安装安卓无感切换自启.bat) / [卸载安卓无感切换自启.bat](./卸载安卓无感切换自启.bat) | 模式二 | 一键安装 / 卸载开机自启 |
| [安卓无感切换.bat](./安卓无感切换.bat) / [安卓热点状态诊断.bat](./安卓热点状态诊断.bat) | 模式二 | 前台调试与一键状态诊断 |
| [usb-proxy-auto.ps1](./usb-proxy-auto.ps1) | 模式一 | 经典 ADB 转发主守护与调度脚本 |
| [launch-watch-silent.vbs](./launch-watch-silent.vbs) | 模式一 | 经典模式无黑框静默启动器 |
| [修复FlClash配置.ps1](./修复FlClash配置.ps1) | 模式一 | 自动发现本机 FlClash 配置与节点并写入无感切换配置 |
| [手机USB代理.bat](./手机USB代理.bat) / [切回FlClash模式.bat](./切回FlClash模式.bat) / [USB代理状态诊断.bat](./USB代理状态诊断.bat) | 模式一 | 经典模式手动启动、恢复与诊断 |
| [安装开机自启.bat](./安装开机自启.bat) / [卸载开机自启.bat](./卸载开机自启.bat) | 模式一 | 注册 / 卸载经典模式计划任务 `USBPhoneProxyWatcher` |
| [刷新EdgeCopilot缓存.bat](./刷新EdgeCopilot缓存.bat) | 通用 | 清理 Edge 本地缓存的地区资格记录并刷新（可选工具） |

## 环境要求

- Windows 10 / 11（PowerShell 5.1+）
- Android Platform Tools（`adb.exe`，可通过 `winget install Google.PlatformTools` 安装）
- 手机端开启 **USB 调试**
- 模式一还需 Python 3 与手机端代理监听 `7890`

## 隐私与安全说明

- 仓库内**不包含**任何真实服务器 IP、端口凭据、UUID、订阅链接、账号信息、设备序列号或个人热点名称。
- 本地个性化配置请保存在 `tether-config.local.json`（已被 `.gitignore` 忽略）。
