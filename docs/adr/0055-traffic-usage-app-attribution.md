# 0055 在 VPN 进程异步识别流量来源应用

## 状态

已实现，普通签名包在 HBP-AL00（API 26，7.0.0.111）取得 TCP 连接 UID，系统以 `201` 拒绝 UID 转包名。已确认真实代理转发、流量入账和域名归属显示，应用名称的成功路径、UDP 归因和性能待验收。关联 [#184](https://github.com/VOD-Studio/ArkClash/issues/184)。

## 背景

流量统计按小时记录域名用量。同一域名可以由多个应用访问，连接关闭后需要保留所选时段的应用分布。

## 决定

- 用量记录器在 TUN 追踪器建立时采集原始 TCP 或 UDP 地址和端口，使用现有 NAPI 命令桥在 VPN 进程中调用 Network Kit `getConnectOwnerUid`，再调用 Bundle Manager `getBundleNameByUid`。Go 侧使用 32 槽队列、单 worker 和从入队起 750 毫秒的时限。发包和连接建立可继续执行。ArkTS 限制未完成的查询为两笔，按 UID 有界缓存包名。
- 用量继续按现有小时桶归集。连接先关闭时，待解析的流量增量可在查询返回后补记到原来的桶。每小时至多保留 16 个域名的应用明细，每域名落盘前取流量最高的 8 个应用。只持久化包名与流量，沿用应用沙箱内的 `traffic-usage.json`、31 天保留期及现有明细接口。
- 三方应用调用 UID 转包名接口需要 `GET_BUNDLE_INFO_PRIVILEGED`。本机可用 `ARKCLASH_APP_ATTRIBUTION_ACL=1 make hap` 构建声明此 ACL 的通用包，安装需要企业签名、对应 ACL 和符合条件的设备。仅当 VPN 进程查到实际授权时，Go 才启用连接建立观察钩子和应用归因 worker。[华为企业权限说明](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/permissions-for-enterprise-apps) · [权限申请 FAQ](https://developer.huawei.com/consumer/cn/doc/doccenter-dev-faq/faqs-appgallery-78)

## 后果

- 无授权且所选时段无应用明细时，域名详情显示「系统未授权识别访问应用」。历史应用明细仍可查看，剩余流量与已授权但无法归因的流量显示为「未知应用」。运行中遇到权限拒绝时，本轮采集停止尝试。应用沙箱事件记录识别阶段、协议和错误码。
- 真机使用同一配置分别以两个应用访问同一域名，核对 TCP、UDP、断开后历史和 7 天 / 30 天窗口。沿用 [#25](https://github.com/VOD-Studio/ArkClash/issues/25) 的同机方法测量冷启动、新连接首字节、8 小时待机耗电及 24 小时内核稳定性。
