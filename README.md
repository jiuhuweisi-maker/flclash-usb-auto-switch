# FlClash USB Auto-Switch（安卓 USB + 电脑热点无感切换工具）

> 解决 Windows 连接安卓 USB 共享网络时，电脑端 FlClash TUN 导致 Gemini / Antigravity / Edge Copilot 失败、双层代理卡顿，以及插拔 USB 后必须手动关开代理的痛点。

## 核心特性

1. **按需激活与无感切换（未连手机只跑常规 FlClash）**
   - 开机后通过 `wscript.exe` + `launch-watch-silent.vbs` 全静默后台守护，**无黑框闪烁**；未连接手机或未开启手机代理时，守护进程安静待机，**完全不改动电脑原有 FlClash**。
   - 一旦检测到已授权手机的 `7890` 代理端口，自动建立 ADB 转发并切换至统一本地配置 `手机USB+热点无感切换`（ID `390000000000000001`），内建 `Auto-Exit` 故障转移组：
     - **优先级 1**：`Phone-USB-SOCKS5`（`127.0.0.1:17890` → ADB 转发至手机 Clash/FlClash `7890`）
     - **优先级 2**：自动从你现有的 FlClash 配置里读取当前选中节点作为热点/WLAN 回落节点
   - 所有公网流量（含国内分流）与加密 DoH/DoT DNS 均经 `Phone-USB`（`ADB 17890`）交给手机端处理，**仅插一根开启 USB 调试的数据线即可全网通用，不依赖电脑连 Wi-Fi 热点或开启手机 USB 网络共享**。
   - 拔掉 USB 或关掉手机代理时，自动清理 `17890` 转发并切回电脑原有的常规 FlClash 配置（`Base`）。
2. **修复 FlClash 在 USB RNDIS / 移动网络下的关键阻塞**
   - 将 TUN MTU 从 `9000` 调整为 `1500`（匹配 RNDIS 与 WLAN 网卡 MTU，消除 HTTP/2 / gRPC 长流分片丢包）。
   - 添加 `AND,((NETWORK,UDP),(DST-PORT,443)),REJECT` 屏蔽 QUIC 强制回落 TCP。
   - 补全 `fallback-filter` 与 Google / Gemini / Antigravity / Microsoft Copilot / Edge 相关域名规则。
   - 对统一配置关闭 `sniffer.override-destination` 并配置 `skip-domain`，避免手机端 Clash 重复命中直连规则。
3. **ADB 端到端探活与自动重建**
   - 通过真实 SOCKS5 握手验证 `127.0.0.1:17890` 穿透 ADB 到达手机核心（而非仅测本地 TCP 端口）；发现假活自动 `adb forward --remove` 并重建。
   - 异常断电或强制关闭残留的 `127.0.0.1:17890` 系统代理与环境变量会在启动时自动清洗，不污染后续开机。

## 目录说明

| 文件 | 用途 |
| --- | --- |
| [usb-proxy-auto.ps1](./usb-proxy-auto.ps1) | 主守护与调度脚本（支持 `Watch` / `Once` / `Restore` / `SwitchToFlClash` / `Status`） |
| [launch-watch-silent.vbs](./launch-watch-silent.vbs) | 通过 `wscript.exe` 无黑框静默拉起后台 `Watch` 守护的启动器 |
| [修复FlClash配置.ps1](./修复FlClash配置.ps1) | 自动发现本机 FlClash 配置与节点并写入无感切换配置、MTU/QUIC/规则修复 |
| [手机USB代理.bat](./手机USB代理.bat) | 手动启动前台监听窗口 |
| [切回FlClash模式.bat](./切回FlClash模式.bat) | 停止后台守护任务并切回原始独立 FlClash 配置 |
| [USB代理状态诊断.bat](./USB代理状态诊断.bat) | 一键检查 ADB、手机端口、SOCKS5 探活、TUN 与系统代理状态 |
| [安装开机自启.bat](./安装开机自启.bat) / [卸载开机自启.bat](./卸载开机自启.bat) | 一键注册 / 卸载 Windows 登录后隐藏后台守护计划任务 `USBPhoneProxyWatcher` |
| [刷新EdgeCopilot缓存.bat](./刷新EdgeCopilot缓存.bat) | 清理 Edge 本地缓存的地区资格记录并刷新（可选工具） |

## 环境要求

- Windows 10 / 11（PowerShell 5.1+）
- Python 3（用于读写 FlClash JSON/SQLite 配置）
- Android Platform Tools（`adb.exe`，可通过 `winget install Google.PlatformTools` 安装）
- 手机端开启 **USB 调试** 并在 Clash / FlClash 中启用本地混合端口 `7890`
- 电脑端安装 **FlClash**（如未安装 FlClash 或传入 `-DisableTun`，脚本会自动退化为纯 WinInet + 环境变量 `17890` 模式）

## 快速上手

1. **首次配置与开启开机后台守护**：
   - 双击 [安装开机自启.bat](./安装开机自启.bat) 注册 `USBPhoneProxyWatcher`（登录后自动在后台静默运行，日志位于 `%LOCALAPPDATA%\usb-proxy-watch.log`）。
   - 或直接双击 [手机USB代理.bat](./手机USB代理.bat) 前台运行。
2. **日常使用**：
   - 未连手机开机：只正常运行电脑原本的 FlClash，后台静默监听、无黑窗。
   - 插上手机 USB 并打开手机代理：约 2～5 秒自动切入手机 USB-TUN 隧道。
   - 拔掉 USB 或关掉手机代理：自动清理 `17890` 转发并切回电脑常规 FlClash 配置。
3. **诊断与回退**：
   - 双击 [USB代理状态诊断.bat](./USB代理状态诊断.bat) 查看全部链路状态。
   - 双击 [切回FlClash模式.bat](./切回FlClash模式.bat) 可停止自动守护并恢复原始 FlClash 配置。
   - 首次修改 FlClash 配置前会在 `%APPDATA%\com.follow\clash\backup_YYYYMMDD\` 自动生成备份。

## 隐私与安全说明

- 仓库内**不包含**任何真实服务器 IP、端口凭据、UUID、订阅链接、账号信息或设备序列号。
- `修复FlClash配置.ps1` 仅在用户本机运行时动态读取本地配置中的节点 IP（加入防 TUN 自环直连规则）与当前选中节点。
