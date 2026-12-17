# ADR-0059：手机端计算任务保活（ACL）与通知子方式选择

## 状态

已采纳（扩展 [ADR-0046](0046-adaptive-background-keepalive-and-run-settings.md) 与 [ADR-0051](0051-multi-mode-background-keepalive.md)）。

## 背景

HarmonyOS 7（API 26）对常见免 ACL 长时任务全面加强了业务一致性校验：`dataTransfer` 在待机或低流量时触发 `SYSTEM_SUSPEND_DATA_TRANSFER_LOW_SPEED`（4），静音音频触发 `SYSTEM_SUSPEND_AUDIO_PLAYBACK_MUTE`（16），静止定位触发 `SYSTEM_SUSPEND_POSITION_NOT_MOVED`（15），画中画锁屏后失效。一旦长时任务进入 `suspended`，UI 进程被冻结、优先级退回普通后台（`380`），绑定的 VPN 进程随之升至 `480`，更容易在内存紧张或 `SwapFull` 时被回收。

核对 API 26 SDK（`@ohos.resourceschedule.backgroundTaskManager.d.ts`）与 Pura 70 Ultra（`HBP-AL00`，HarmonyOS `7.0.0.111`）真机实测确认：

1. 自 API 21 起，非 `2in1` 设备（手机 / 平板）只要具备受限 ACL 权限 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM`（`system_basic`），即可通过 API 21 `ContinuousTaskRequest` 重载申请 `MODE_TASK_KEEPING`（计算任务）。
2. `MODE_TASK_KEEPING` 不存在低速、静音或静止一致性暂停校验，不需要每 5 分钟刷新实况窗进度，也不产生音频/定位额外待机耗电。
3. DevEco Studio 自动签名已实测向 AGC 自动签出 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM` 到调试 Profile 的 `acls.allowed-acls`（与 [ADR-0045](0045-installed-app-picker-acl.md) 的 `USE_FRAUD_APP_PICKER` 一致）；真机退后台实测 UI `oom_score_adj` 稳定在 `200`、绑定 VPN 稳定在 `300`，无暂停事件。
4. 同时，部分用户仍希望在「通知」保活下切回原有的「下载」实况窗（`dataTransfer` + 实时流量进度通知）以便直观查看累计流量或在特定场景下对比效果。

## 决定

1. **在 `default` 包声明 `KEEP_BACKGROUND_RUNNING_SYSTEM`，`tablet-pc` 专用包保持零受限 ACL**：
   - `entry/src/main/module.json5` 新增 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM`。
   - `entry/hvigorfile.ts` 在 `VARIANT=tablet-pc` 打包期一并剔除 `USE_FRAUD_APP_PICKER` 与 `KEEP_BACKGROUND_RUNNING_SYSTEM`（`2in1` 本身免 ACL 支持 `MODE_TASK_KEEPING`）；`scripts/ci/check-hap.py` 按 `--variant` 同步校验两项受限权限。
2. **默认开启后台保活，使用 API 21 `ContinuousTaskRequest` 重载启动计算任务并支持用户切换通知子方式**：
   - `BackgroundKeep` 将 `backgroundKeep` 偏好默认值调整为 `true`（默认开启，显式关闭过的设备仍保留 `false`），默认模式为 `notice`，支持 `MODE_TASK_KEEPING` 时默认通知子方式为 `taskKeeping`（计算任务），首次安装连上即自动生效且不额外索要通知权限。
   - `BackgroundKeep.startNotice()` 启动 `taskKeeping` 改为构造 `ContinuousTaskRequest`（`MODE_TASK_KEEPING` + `SUBMODE_NORMAL_NOTIFICATION` + `wantAgent`）调用 `startBackgroundRunning(context, request)`；若运行期被系统拒绝，立即将 `taskKeepingSupported` 置为 `false` 并回退 `dataTransfer`。
   - `BackgroundKeep` 新增 `taskKeepingSupported`、`noticeChannel` 与设备本地偏好键 `backgroundKeepNoticeChannel`（不进跨设备备份）：可通过 `setNoticeChannel()` 在 `taskKeeping` 与 `dataTransfer` 间无缝切换（先停旧长时任务与实况窗定时器，再按新通道重建）；不支持计算任务的设备始终保持 `dataTransfer`。
3. **「运行」页在「通知」保活下提供「通知类型」切换**：
   - 在 `RunPage` 的「后台保活」展开区内，当保活方式为「通知」且 `taskKeepingSupported` 为 `true` 时，在「保活方式」下方提供「通知类型」二段胶囊选择（`计算任务 | 下载`），下方等高预览卡随选项切换展示「计算任务」或「下载实况窗」卡片。

## 后果

- 手机用户安装带调试签名的 `default` 包即可默认使用低耗电且免低速暂停的计算任务保活，同时保留一键切回原有下载实况窗的能力。
- 自行签名 `default` `-unsigned.hap` 的用户需确保签名 Profile 的 `allowed-acls` 同时包含 `USE_FRAUD_APP_PICKER` 与 `KEEP_BACKGROUND_RUNNING_SYSTEM`（DevEco 自动签名会自动包含）；平板/PC 专用包（`tablet-pc`）仍保持零受限 ACL。
- `MODE_TASK_KEEPING` 下独立 VPN 进程受系统绑定加权约束仍位于 `oom_score_adj = 300`，极端内存压力或 `SwapFull` 仍依赖 [ADR-0053](0053-memory-footprint-and-isolated-source-editor.md) 的内存约束与 [ADR-0038](0038-bind-vpn-host-and-background-keep.md) 的后台自动恢复兜底。
