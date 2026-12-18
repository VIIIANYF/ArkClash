<p align="center">
  <img src="docs/assets/readme-hero.webp" alt="ArkClash：基于 mihomo 与 ArkUI 的原生 HarmonyOS NEXT 代理客户端，自适应手机、阔折叠、双/三折叠屏与平板" width="100%">
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://github.com/VOD-Studio/ArkClash/actions/workflows/ci.yml"><img src="https://github.com/VOD-Studio/ArkClash/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/VOD-Studio/ArkClash/releases/latest"><img src="https://img.shields.io/github/v/release/VOD-Studio/ArkClash?label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC&color=0a59f7" alt="最新版本"></a>
  <img src="https://img.shields.io/badge/HarmonyOS_NEXT-API_26%2B-111827" alt="HarmonyOS NEXT API 26+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-0a59f7" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <a href="https://github.com/VOD-Studio/ArkClash/releases/latest">下载发布包</a> ·
  <a href="#全形态自适应">多端适配</a> ·
  <a href="#快速上手">快速上手</a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="docs/usage.md">使用指南</a> ·
  <a href="docs/architecture.md">架构文档</a>
</p>

---

**ArkClash** 是面向 **HarmonyOS NEXT** 原生开发的代理客户端：界面使用 **ArkTS / ArkUI**，内核采用 **[mihomo](https://github.com/MetaCubeX/mihomo)**（Go 交叉编译为 `libclash.so`）。一套代码自适应**直板手机、16:10 阔折叠、双折叠、三折叠、平板与 `2in1` 自由多窗**，交互参考 [FlClash](https://github.com/chen08209/FlClash)，目标是在同一台真机上更快、更省电、更稳。

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>全形态自适应</strong><br>
      原生适配手机、阔折叠、双/三折叠屏、平板与 <code>2in1</code> 窗口。导航栏、栅格列数、工具主从分栏与沉浸抽屉均随窗口尺寸、折叠态和横竖屏平滑切换。
    </td>
    <td width="50%" valign="top">
      <strong>原生双进程隔离</strong><br>
      界面进程只负责界面，不加载 <code>libclash.so</code>；内核与 TUN 运行在独立的 VPN 进程中，两者仅通过 mihomo controller 与沙箱文件通信。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>轻量省电</strong><br>
      首屏先用缓存状态渲染，内核状态异步同步；流量、连接和日志走 WebSocket 推送，页面不可见即退订。
    </td>
    <td width="50%" valign="top">
      <strong>功能完整</strong><br>
      订阅、节点链接、本地 YAML、Tailscale 出站、规则与 JS 覆写、应用黑白名单、桌面服务卡片、华为云空间恢复及 ZIP / WebDAV 备份都在应用内完成。
    </td>
  </tr>
</table>

## 全形态自适应

<p align="center">
  <img src="docs/assets/readme-gallery.webp" alt="ArkClash 在手机、阔折叠、双折叠与三折叠/平板上的自适应界面" width="100%">
</p>

<p align="center">
  <sub><strong>01 手机</strong> — 单列紧凑布局与悬浮底栏 · <strong>02 阔折叠</strong> — 16:10 宽比例专属仪表盘 · <strong>03 双折叠</strong> — 横屏双栏首屏与卡片流 · <strong>04 三折叠 / 平板</strong> — 左侧窄导航栏与宽屏多栏布局</sub>
</p>

| 设备形态 / 窗口档位 | 导航与抽屉 | 仪表盘 | 代理与配置 | 工具页 |
| :--- | :--- | :--- | :--- | :--- |
| **手机（紧凑）** | 悬浮底部导航栏 + 底部沉浸抽屉 | 单列卡片流 | 代理单列分组；配置单列 | 列表跳转详情页 |
| **阔折叠 / 双折叠（中等）** | 跟随系统自动旋转 + 居中 / 跟手抽屉 | 四列自适应栅格或横屏双栏 | 节点按组卡宽度排布；配置双列 | 窗口缩放时保留当前详情页 |
| **三折叠 / 平板 / 2in1（宽屏）** | 左侧窄导航栏 + 自由多窗适配 | 首屏核心面板固定在左栏 | 代理分组双栏独立滚动；配置三列 | 左侧列表 + 右侧详情并排分栏 |

## 功能

| 模块 | 说明 |
| :--- | :--- |
| **多端与自适应布局** | 原生适配手机、阔折叠（16:10）、双折/三折叠屏、平板与 `2in1` 自由多窗 · 宽屏切换为左侧窄导航栏，工具页支持左右分栏，代理分组支持双栏独立滚动，配置页在单列 / 两列 / 三列间自适应切换 · 底部、居中、跟手抽屉统一采用沉浸标题栏（`ScrollSheet`），安全区避让与字号随窗口尺寸和显示密度自动调整 |
| **连接与节点** | 内核就绪后即可在连接 VPN 前选节点与测速 · 每份配置独立保存节点选择 · 支持 Tailscale 出站、MagicDNS 与出口节点（在「代理」长按 Tailscale 节点通过浏览器登录） · VPN 进程被系统回收后自动重连，支持「打开应用时连接」与「后台保活」（手机与平板使用数据传输实况窗，PC / 2in1 优先使用计算任务） |
| **配置与规则** | 支持订阅链接、扫码、相册识码、`age` 加密订阅、节点分享链接与本地 Clash / mihomo YAML · 支持直接编辑 YAML 或组装自定义配置 · 支持附加规则、JavaScript 覆写、本地节点库、规则集、筛选预设与代理组图标 |
| **观测与排查** | 仪表盘展示实时速率、连接统计与出口信息（支持隐私脱敏），支持连通性与应用更新检测 · 工具页集中提供实时连接、近期请求、DNS 查询与运行日志 · 在「工具 → 运行」可开启「通知栏实时网速」，下载保活时复用实况窗 · 开启「节点异常提醒」后，首页节点未通过 mihomo 健康检查时接收通知（默认关闭） |
| **系统、备份与外观** | 内置 MMDB 与 GEOSITE，支持自定义下载源与自动更新 · 支持 VPN 网络设置、通过系统应用选择器配置应用黑白名单 · 支持浅色、深色、纯黑背景、配色风格与自定义主题色 · 重装应用或无本地配置时自动检测华为云空间备份并弹出恢复引导（同步前支持云端归档确认），另支持本地 ZIP 与 WebDAV 备份恢复 · 提供桌面服务卡片（VPN 控制、局域网代理、网络流量） |

## 安装

> [!NOTE]
> 需要 **HarmonyOS 7（API 26）及以上的 ARM64 设备**。当前通过 [GitHub Releases](https://github.com/VOD-Studio/ArkClash/releases/latest) 分发。有匹配原包名的调试 Profile 时可直接给发布包签名安装；也可修改包名后用 DevEco Studio 自动签名并从源码构建。

| 文件 | 适用设备 | 说明 |
| :--- | :--- | :--- |
| `ArkClash-<版本>-ohos-arm64-unsigned.hap` | 手机 / 阔折叠 / 双折 / 三折叠（通用） | 需使用匹配包名、证书与设备的调试 Profile（含 `USE_FRAUD_APP_PICKER` 与 `KEEP_BACKGROUND_RUNNING_SYSTEM`）签名后安装 |
| `ArkClash-<版本>-ohos-tablet-2in1-arm64-unsigned.hap` | 平板 / `2in1` | 不含 `phone` 声明与受限 ACL，免受限权限即可自行签名安装 |

下载后可使用同版本的 `SHA256SUMS` 校验完整性。详见 [发布包签名与安装](docs/usage.md#安装发布包)。

## 快速上手

1. **授权 VPN** — 打开 ArkClash 并在系统弹窗中允许 VPN 授权；若此前拒绝，可在「代理」页点「启动内核」重试。
2. **导入配置** — 在「配置」页点右上角「＋」，导入订阅、分享链接或本地 YAML，再点配置卡片选中。
3. **开始连接** — 回到「仪表盘」点击连接按钮，状态变为已连接后，系统流量将按所选出站模式转发。

**桌面服务卡片：** 长按桌面 ArkClash 图标，可添加「VPN 控制」「局域网代理」（显示局域网内其他设备可用的代理地址）或「网络流量」（显示累计上传、下载与合计用量；点刷新更新读数，点标题打开应用查看实时速率）。首次使用前请先在应用内完成授权并选中配置。

更多订阅管理与进阶用法见 [使用指南](docs/usage.md#配置与订阅)。

## 从源码构建

需要 **DevEco Studio** 或 **Command Line Tools**（含 HarmonyOS SDK API 26）、**Go**（版本固定在 [`.go-version`](.go-version)）与 **Python 3**。使用 Command Line Tools 时设置 `HARMONYOS_TOOLS_HOME`；如需单独指定内核编译用的 OpenHarmony SDK，设置 `OHOS_SDK`。

真机安装前，先在 DevEco Studio 中打开项目，通过 *File → Project Structure → Signing Configs* 完成自动签名（首次搭环境见 [配置指南](docs/agents/fork-setup.md)）。

```sh
make geodata   # 下载 Geo 数据并内置进 HAP
make core      # 交叉编译 mihomo 内核（libclash.so）
make hap       # 打包 HAP 到 dist/
make run       # 安装到已连接设备并启动
```

默认构建 ARM64 通用包，常用参数：

| 参数 | 示例 | 用途 |
| :--- | :--- | :--- |
| `VARIANT=tablet-pc` | `make hap VARIANT=tablet-pc` | 构建不含 `phone` 声明与受限 ACL 的平板 / PC（`2in1`）专用包 |
| `ABI=x86_64` | `make core hap run ABI=x86_64` | 针对 x86_64 模拟器编译与运行（[验证与边界](docs/adr/0014-x86-emulator-toolchain.md#验证与边界)） |

执行 `make help` 查看全部命令。

## 真机验证

基础 VPN 连接与代理转发已在 **HUAWEI Pura 70 Ultra（API 26）** 上验证。冷启动到可操作耗时、开代理待机 8 小时耗电、新连接建立延迟与 24 小时内核稳定性暂无公开的同机对照结果。

- [转发验证记录](docs/adr/0013-runtime-host-process-evidence.md#验证)
- [性能测量方法](docs/adr/0017-core-ready-without-vpn.md)

## 文档

| 文档 | 内容 |
| :--- | :--- |
| [使用指南](docs/usage.md) | 安装发布包、配置与订阅、进阶设置 |
| [更新日志](CHANGELOG.md) | 各版本的功能与修复 |
| [架构](docs/architecture.md) | 进程划分、连接流程、目录分层 |
| [决策记录](docs/adr/) | 关键技术取舍与理由 |
| [CI / CD](docs/ci.md) | 流水线、密钥配置、发版流程 |
| [AGENTS.md](AGENTS.md) | 开发规范，人与 AI agent 共用 |

## 参与贡献

欢迎提交 Issue 与 PR，请先阅读 [贡献指南](CONTRIBUTING.md)。安全漏洞请按 [安全策略](SECURITY.md) 私密报告。

## 致谢

- [mihomo](https://github.com/MetaCubeX/mihomo)：代理内核
- [FlClash v0.9.3](https://github.com/chen08209/FlClash/tree/be84736605527034689c95bf27828ff27d912c5e)：交互设计参考
- [sing-tun](https://github.com/SagerNet/sing-tun) 与 [gVisor](https://github.com/google/gvisor)：TUN 协议栈
- [meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)：内置 Geo 数据

## 许可证与免责声明

本项目基于 [GPL-3.0](LICENSE) 许可发布。

本项目仅用于学习和研究网络技术。请遵守你所在地区的法律法规，使用本软件产生的后果由使用者自行承担。
