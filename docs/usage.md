# ArkClash 使用指南

## 安装发布包

安装需要 HarmonyOS 7（API 26）及以上的 ARM64 设备。电脑需安装带 HarmonyOS SDK API 26 的 DevEco Studio 或 Command Line Tools。`hdc` 位于安装目录下的 `sdk/default/openharmony/toolchains/`，macOS 的 DevEco Studio 从应用包的 `Contents/` 目录开始找。将 `hdc` 所在目录加入 `PATH`，也可在命令中填写其完整路径。[华为 HDC 文档](https://developer.huawei.com/consumer/cn/doc/harmonyos-Guides/hdc)

从同一个发布页下载 HAP 和 `SHA256SUMS`，保留下载时的文件名。在 Linux 上可在下载目录运行 `sha256sum -c SHA256SUMS --ignore-missing`，确认下载的 HAP 显示 `OK`。其他平台可计算 HAP 的 SHA-256，并与校验文件中同名条目的值核对。[GitHub Releases](https://github.com/VOD-Studio/ArkClash/releases)

### 安装已签名 HAP

Release 仅提供未签名包，按下一节完成签名后即可通过 `hdc` 安装。

1. 在设备上开启开发者模式和 USB 调试，用数据线连接电脑并同意调试授权。运行 `hdc list targets` 确认设备已连接。
2. 在电脑的下载目录运行 `hdc install -r "ArkClash-<版本>-signed.hap"`，将文件名替换为签名后的输出路径。

如果已解压同版本源码，也可将签名包保存为 `dist/ArkClash-<版本>-release-signed.hap`（平板/PC 专用包为 `dist/ArkClash-<版本>-release-tablet-pc-signed.hap`），在项目根目录运行 `make install MODE=release`（或附加 `VARIANT=tablet-pc`）。

### 给未签名 HAP 签名

校验 `ArkClash-<版本>-ohos-arm64-unsigned.hap`（平板或 `2in1` 推荐下载不含 `phone` 声明与受限 ACL 的 `ArkClash-<版本>-ohos-tablet-2in1-arm64-unsigned.hap`）后，准备调试密钥库（`.p12`）、签名证书（`.cer`）和调试 Profile（`.p7b`）。Profile 需匹配包名 `com.vodstudio.arkclash` 与签名证书，并包含目标设备的 UDID。仅通用包需要在受限权限中勾选 `ohos.permission.USE_FRAUD_APP_PICKER`（「从已安装应用选择」用到）与 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM`（手机计算任务保活用到，缺少任一项安装会报 `9568289`）；平板/`2in1` 专用包无需勾选受限权限，可在 `2in1` 与平板上直接自签。[华为调试 Profile 指南](https://developer.huawei.com/consumer/cn/doc/App/agc-help-debug-profile-0000002248181278/)

`hap-sign-tool.jar` 位于 `hdc` 同目录下的 `lib/` 中。将示例路径、版本和密钥别名换成实际值，在终端执行并按提示输入密码。[华为命令行签名指南](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ide-hmos-command-line-building-app/)

```sh
java -jar "/path/to/hap-sign-tool.jar" sign-app \
  -mode localSign -signAlg SHA256withECDSA -compatibleVersion 26 -pwdInputMode 1 \
  -keystoreFile "/path/to/debug.p12" -keyAlias "debugKey" \
  -appCertFile "/path/to/debug.cer" -profileFile "/path/to/debug.p7b" \
  -inFile "/path/to/ArkClash-<版本>-ohos-arm64-unsigned.hap" \
  -outFile "ArkClash-<版本>-signed.hap"
```

用 `hdc install -r "ArkClash-<版本>-signed.hap"` 安装签名输出的 HAP。

如果账号无法为原包名申请调试 Profile，在源码的 `AppScope/app.json5` 中把 `bundleName` 改成自己的包名，再用 DevEco Studio 自动签名并构建。[从源码构建](../README.zh-CN.md#从源码构建)

### 其他安装与测试方式

- 小白调试助手提供图形化的 HAP 签名和安装操作。ArkClash 在 HarmonyOS 7 上通过该工具安装的流程尚待真机验证。[小白调试助手](https://github.com/likuai2010/auto-installer/releases/tag/3.1.0)
- 华为应用市场支持邀请测试和公开测试。维护者发布的测试版本上架后，用户可从邀请链接或应用市场测试专区获取。[邀请测试](https://developer.huawei.com/consumer/cn/doc/App/agc-help-appgallery-invite-test-guide-0000002292711373) · [公开测试](https://developer.huawei.com/consumer/cn/doc/App/agc-help-public-test-guide-0000002293706429)

## 首次连接

1. 首次打开 ArkClash 时允许系统 VPN 授权。曾拒绝授权可到「代理」点「启动内核」重试。
2. 在「配置」页导入并启用一份配置。内核就绪后，可在「代理」页选择节点和测速。
3. 回到「仪表盘」，选择出站模式，点按护目镜连接。再次点按可断开 VPN。

<img src="assets/screenshot-dashboard.webp" width="320" alt="仪表盘顶部的护目镜连接控件、上传下载速率与出站模式卡片">

右上角编辑按钮可添加、移除或调整仪表盘卡片。系统桌面可通过长按应用图标添加 VPN 控制、局域网代理或网络流量卡片。

## 配置与订阅

- 在「配置」点右上角「＋」打开「添加」。可选择「从链接导入」「文件」「扫码导入」或「从相册识码」。批量导入的节点分享链接会合成一份配置。

  <img src="assets/screenshot-profile-add.webp" width="320" alt="配置页的添加菜单，包含文件、从链接导入、扫码导入、从相册识码和新建自定义配置">

- 选择「新建自定义配置」可从空白组装，也可通过「导入配置结构」打开已有 YAML。自定义配置可编辑代理组、成员、拨号链和规则。
- 网页可以用 `clash://install-config?url=<经过 URL 编码的订阅地址>` 打开导入表单。`clashmeta` 和 `flclash` 协议也受支持，确认保存后开始下载。订阅卡片的「更多 → 订阅二维码」可展示订阅地址供扫码分享。
- 导入 age 加密订阅时，在单条链接表单填写 age 私钥。解密需要内核就绪，可先在「代理」点「启动内核」。手动或自动更新会使用已保存的私钥，可从配置编辑页更换。
- 添加和更新订阅时，转发已启动就按当前出站规则下载，暂停或未启动时通过系统网络直连。
- 当前订阅更新后，内核在线时会尝试热切换。切换沿用已建立的 VPN 隧道，部分旧连接可能需要重建。应用失败时保留原运行配置并显示错误。
- 内核就绪后可在「代理」选择节点，也可在连接 VPN 前对单个节点或整组执行延迟测试。普通断开会保留内核、节点选择和测试结果。
- 对于 `type: tailscale` 的节点，可在配置中提供 `auth-key`，也可在「代理」长按节点，点「登录 Tailscale」并在浏览器中授权。若 tailnet 要求管理员批准设备，批准后即可使用。在 `dns.nameserver-policy` 中用 `ts://节点名` 解析 tailnet 域名，用节点的 `exit-node` 指定已获批准的出口节点。

- 点仪表盘的「配置」卡片，或通过配置卡片菜单打开详情。详情显示订阅用量、节点、规则与外部资源，连接后可以刷新运行中的远程集合。

## 资源与诊断

- 在「工具 → 内核与资源」管理安装包内置的 MMDB、ASN、GEOIP 和 GEOSITE。点资源行可编辑下载地址，连接后可按项或全部更新。自动更新默认开启，间隔默认 24 小时，可在同一分组修改。离开页面后下载会继续。
- 同一页面还可查看正在运行的代理集合和规则集合。连接 VPN 后可手动更新远程 Provider。内核就绪后可为支持本地替换的项目选择文件。
- 在「工具 → 连接」查看活跃连接，在「工具 → 请求」查看近期请求，可搜索、筛选、分组或关闭活跃连接。「工具 → DNS 查询」可查看查询、缓存命中和上游结果。采集通道保持连接时，离开页面或退到后台后仍会记录活动。列表在前台可见时更新，记录只保存在内存，热切换会清除旧记录。清理 DNS 缓存会保留诊断记录和 Fake-IP 映射。
- 在「工具 → 内核与资源」打开「记录日志」，选择需要的内核日志等级。进入「工具 → 日志」后，新记录显示在顶部。翻看旧记录或点「暂停」会保留阅读位置，点「继续」或新增条数可回到最新。搜索支持中文摘要和脱敏正文。
- 点一条日志可查看毫秒时间和完整脱敏正文，也可复制这一条。右上角导出当前保留的全部实时记录，包含被搜索或等级筛选隐藏的记录。离开日志页后停止采集。
- 在「工具 → 流量统计」按今天、7 天或 30 天查看趋势、出站与域名用量。点域名可查看业务归属和 CDN 服务商。访问应用的识别需要系统授予企业权限，普通签名包可查看域名用量。[应用归因与权限](adr/0055-traffic-usage-app-attribution.md)
- 在「工具 → 内核与资源 → 运行事件」查看 App、VPN、内核的启动和异常。导出时可选择脱敏。
- 在仪表盘顶部点「运行状态」，可查看内核和 Geo 下载进度，并检查、下载、校验及保存 GitHub 发布的 HAP。应用启动后会自动检查一次更新，可在「工具 → 关于」关闭。
- 状态栏没有 VPN 图标或速率为 0 B/s，不一定是断线。系统报告 VPN 网络变化时，ArkClash 会核对本次连接中已见过的隧道。如果间隔 1.5 秒两次确认没有 VPN，ArkClash 会用当前配置自动重连一次，每分钟最多尝试一次。主动停止、发现其他 VPN 或无法确认网络状态时不会自动重连。可在「运行事件」查看恢复结果；未恢复时请手动停止后重连。检测到隧道不代表节点或网站可达。

- 转发检测只观察本机 TUN，不定时访问网站。隧道有数据等待读取却持续 8 秒没有进展，或写入反复失败、间隔至少 8 秒且期间没有成功写入时，会记录「VPN 本地转发停滞」。能确认当前隧道仍在时，尝试重建一次，与隧道丢失共用一分钟冷却。网络空闲、单个节点超时不会触发重连。

## 进阶配置

「通知栏实时网速」默认关闭。在「工具 → 运行」开启并允许通知后，连接期间可查看经过 ArkClash 的上传和下载速度。使用下载保活时，网速显示在原实况窗里，关闭网速后恢复累计流量。其他情况下使用普通通知，无需开启后台保活。亮屏时每秒接收速率，熄屏时暂停，断开后移除。持续刷新会增加耗电。

- 在「工具 → 扩展 → 脚本」新建或导入 JavaScript，再从订阅或普通本地配置的「更多 → 覆写」选中脚本。`main(config)` 接收配置对象，返回结果会继续应用附加规则。结构化自定义配置在编辑器里管理自身的规则。
- 在「配置 → 更多 → 覆写 → 配置附加规则」管理单份配置的规则、选择 MATCH 目标和停用指定全局规则。添加规则时可选用或新建命名出口，再到配置的「命名出口」为它指定节点或代理组。当前配置可在覆写页立即应用，退出该页时也会应用已保存的更改。
- 在「工具 → DNS」逐项覆写上游策略、Fallback 筛选、Fake-IP 和缓存设置。移除覆写项并保存后恢复配置值。在「工具 → 访问控制」打开开关，选择「白名单」（只有选中的应用走代理）或「黑名单」（选中的应用不走代理），从内置目录勾选，或点「添加应用」从已安装应用选择（仅含该权限的通用包支持）、输入包名，保存并重连后生效。在「工具 → 运行」可开启「打开应用时连接」与「后台保活」，并在通知、音频、定位、画中画之间选择。系统可能因锁屏、静音或静止暂停对应方式，运行页会显示当前状态。按需运行可在连上信任的 Wi-Fi 后断开 VPN，开启这一选项时应用也会开启后台保活。
- 「工具 → 局域网共享」管理入站端口、认证和局域网代理。「内核与资源」管理外部控制器，打开「从配置读取」后优先使用配置里的 `external-controller` 与 `secret`，配置没写的项沿用软件设置。「测速与订阅」管理测速与订阅参数。「DNS」管理全局 Hosts 和「追加系统 DNS」。

- 在「工具 → 网络」选择 gVisor（默认）或 Mips。旧配置的 `system` 和 `mixed` 会自动迁移到 gVisor。修改协议栈、MTU、路由或访问控制后需重连。

### 自定义资源

打开「工具 → 扩展」选择相应入口。

- 在「本地节点」维护节点库，支持协议表单和批量编辑分享链接。
- 在「规则集」新建规则集，或从文件和 URL 导入 YAML、Text、MRS。保存后在「附加规则」选择 `RULE-SET`、规则集和出站策略。远程规则集可手动同步。
- 在「代理过滤器」管理正则预设。编辑配置内容时点「插入筛选」，选中代理组或代理集合，再选包含或排除匹配项，最后保存配置。
- 在「图标库」从文件或 URL 导入图标集 JSON。编辑配置文件时点「选择图标」，可给代理组选图标、输入图标 URL 或移除图标。

## 主题与备份

- 在「工具 → 主题」实时预览深浅色、纯黑、系统和自定义配色，还可调整导航栏、页签动效、沉浸光感、字体与字号。

  <img src="assets/screenshot-theme.webp" width="320" alt="深色主题页，顶部显示实时预览，下方可切换显示模式、深色背景和主题色">

- 在「工具 → 备份与恢复」导出本地 ZIP，或绑定 WebDAV 后手动上传与恢复。恢复时可选「仅配置及资源」或「全部数据」，并选择合并或覆盖。ZIP 未加密，请按敏感文件保存。
