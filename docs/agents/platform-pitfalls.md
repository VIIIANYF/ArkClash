# 平台陷阱

ARM64 的运行问题已在真机（Pura 70 Ultra，API 26）上验证；x86_64 的动态加载补丁另在 API 26 模拟器做原生冒烟，不代表完成应用/VPN 验收。每一条都写了现象、原因、补丁位置和升级复查方法。

## 1. 内核加载失败：initial-exec TLS

- **现象**：`Error relocating .../libclash.so: initial-exec TLS resolves to dynamic definition`，ArkTS 里 `core` 是 `undefined`。
- **原因**：Go 在 linux/arm64 上把当前 g 指针放在 initial-exec TLS 里，鸿蒙的 musl 不允许 dlopen 加载的库这么用。官方还没修（golang/go#54805）。
- **补丁**：`scripts/core/patches/go/ohos-arm64.patch`，由 `scripts/core/build.sh` 打进 `.toolchain/` 里的 Go 副本，关键改动包括：
  - g 改存在 C 定义的线程局部变量里，通过 TLSDESC 访问（`runtime/cgo/gcc_tls_linux_arm64.S`），`load_g`/`save_g` 调用这段汇编。
  - musl 调用 `DT_INIT_ARRAY` 时不传 argc/argv，库入口改用空参数表，auxv 从 `/proc/self/auxv` 读取。因此内核里的环境变量都是空的，配置只能通过 start 的 JSON 参数传进去。
- **试过但不可行**：把 g 放在线程指针后面的固定槽位（Android 的做法）。在 ffrt 等系统线程上 TP+8 已经是 -1，不是空槽位。
- **写汇编时注意**：共享库模式下，Go 汇编读全局变量（`MOVD sym(SB), Rx`）会借用 R27 中转。R27 里存着东西时，先取地址再读：`MOVD $sym(SB), R0; MOVD (R0), R0`。
- **辅助函数不能碰 `[sp-16, sp)`**：`load_g`/`save_g` 是 NOFRAME，直接调用 `x_cgo_load_g`/`x_cgo_save_g`，此时 sp 仍是上层 Go 函数的，而 Go 在 arm64 上把帧指针存在 `[sp-8]`（栈指针下方）。辅助函数先 `sub sp, sp, #32` 留出空隙再保存寄存器。0.6.8 之前直接 `stp x1, x30, [sp, #-16]!`，把返回地址写进了这个槽位，`_cgo_topofstack` 返回后 `x29` 变成代码地址；cgo 包装函数随后按 `x29` 寻址局部变量时 `SIGSEGV(SEGV_ACCERR)`。表现为第一次用到 `system://` DNS（注册默认网络回调）时内核崩溃，崩溃栈落在 `_cgo_*_Cfunc_arkclash_watch_dns_network+40`。
- **复查**：升级 Go 时补丁必须能打上（打不上脚本会失败）；`llvm-readelf -r libclash.so` 里只能有 `R_AARCH64_TLSDESC`，不能有 `TLS_TPREL`；反汇编 `libclash.so` 中读 `TPIDR_EL0` 的两段辅助函数，开头必须是 `sub sp, sp, #32`；真机上内核能启动，打开「追加系统 DNS」后经 controller 的 `/dns/query` 查询不崩溃。Go 官方支持 general-dynamic TLS 之后删掉这个补丁。

### x86_64 模拟器

- `scripts/core/patches/go/ohos-amd64.patch` 修改 linux/amd64 共享模式的 TLS 指令展开，由原生辅助函数通过 TLSDESC 返回线程局部 `g` 的偏移。辅助函数必须保留非目标寄存器与标志位；解析和后续 TLS 读写不能被异步抢占。初始化同样使用空参数表。
- `make core ABI=x86_64` 会重建该私有工具链的 `asm`、`compile`、`link`，只复制源码而沿用旧编译器不生效。产物不能出现 `R_X86_64_TPOFF*` 或 `R_X86_64_GOTTPOFF`。
- `make core-smoke ABI=x86_64` 在已连接模拟器上验证动态加载前已有线程、加载后新线程及 C→Go→C 调用，完成后清理临时文件。不使用 `LD_PRELOAD`，不卸载 Go 共享库。
- Go 升级后两种架构都要重新构建、检查 TLS 和运行冒烟；x86 额外复查编译器生成的辅助调用。详细决定见 [ADR-0014](../adr/0014-x86-emulator-toolchain.md)。

### Go 1.27.4 升级复查（2026-11-16）

- ARM64 与 x86_64 原有补丁无需修改；两种架构均通过 `make core`（含禁止静态 TLS 重定位检查）和 `make hap`。`make test TESTS=core` 通过；`make lint` 无错误，缺少 shellcheck、actionlint，相关检查跳过。
- API 26 x86_64 模拟器通过 `make core-smoke ABI=x86_64`：加载前 4 线程、加载后 16 线程，42,002 次 API 调用，耗时 55.871 ms。该数字仅为原生冒烟耗时，不代表启动或网络性能。
- `make run ABI=x86_64` 因未配置签名而未能安装。ARM64 真机启动、TUN 与代理转发尚未验证；冷启动、8 小时待机耗电、新连接延迟及 24 小时稳定性均无本轮测量值，需签名后在同一真机、同一配置下与升级前版本及同类客户端对比。

### Go 1.27.5 升级复查（2026-12-18）

- ARM64 与 x86_64 原有补丁无需修改；两种架构均通过 `make core`（`libclash.so` 与 `libarkstore_impl.so` 仅保留 `R_AARCH64_TLSDESC` / `R_X86_64_TLSDESC`，无静态 TLS 重定位）与 `make hap`。反汇编确认 ARM64 两段读 `TPIDR_EL0` 辅助函数开头均为 `sub sp, sp, #32`，x86_64 辅助函数保存标志位与非目标寄存器且无静态 `%fs` 偏移访问。
- `CORE_LINUX_FD=1 make test TESTS=core`、CI 同口径 `CORE_RACE=1` 核心回归、`make lint`（缺少 shellcheck、actionlint 跳过）与 `make lint CHECKS=vuln`（升级漏洞依赖后 0 漏洞）全部通过。
- ARM64 真机（Pura 70 Ultra，`HBP-AL00`，API 26）安装签名调试包通过启动、开启「追加系统 DNS」触发解析、VPN/TUN 建连与浏览器代理站点 TCP/UDP 转发验收，VPN 进程全程未重启（Total PSS 约 153 MiB，无 `cppcrash`）。本机仅连接 ARM64 模拟器，未执行 `x86_64` 模拟器 `core-smoke`；冷启动、8 小时待机耗电、新连接延迟与 24 小时稳定性未另行采集。

## 2. 内核自己的流量绕回 VPN

- **现象**：DNS 查询超时、连接不断增加，VPN 进程内存迅速超过 1 GiB。一次真机快照里有 20,284 条指向默认 DoT 上游 853 端口的 TUN 连接、40,695 个 goroutine；GC 仍在运行。
- **原因**：`VpnConnection.protectProcessNet()` 和 `blockedApplications` 不足以保护 Go 直接通过系统调用创建的 socket。内核的 DIRECT 出站再次进入 TUN，gVisor 接受握手后又建立一条 DIRECT 出站，形成递归。
- **做法**：`core/internal/platform/socket.go`（`//go:build ohos`）在初始化时设置 mihomo 的 `dialer.DefaultSocketHook`，在 TCP connect / UDP send 前，通过 `OH_NetConn_GetDefaultNet` 和 `OH_NetConn_BindSocket` 把 socket 绑定当前默认物理网络。为避免每次出站都发起 Binder IPC 或在并发拨号/测速时拉起大量常驻 Go OS 线程，实现通过 `OH_NetConn_RegisterDefaultNetConnCallback` 监听默认网络变更并以 64 位原子 `(gen, netId)` 缓存句柄（回调内无锁失效），绑定失败时强制刷新并重试一次，同时在 Go 侧以 8 槽通道限制并发 Cgo 进入；若回调注册失败则退回逐次查询。任何查询或绑定失败都返回错误，绝不放行未保护的 socket。构建 `libclash.so` 时必须传 `-tags with_gvisor,ohos`；缺 `ohos` 标签会因 `core/cmd/clash/lib.go` 被排除而触发 fail-closed 编译失败（[ADR-0040](../adr/0040-core-build-tags-and-host-tests.md)、[ADR-0044](../adr/0044-core-cmd-and-five-layer-internal-dag.md)、[ADR-0053](../adr/0053-memory-footprint-and-isolated-source-editor.md)）。
- **界面进程**：继续保留 `protectProcessNet()` 和本应用的 `blockedApplications`，供 ArkTS/libc 流量直连；它们不能替代 Go 的逐 socket 保护。决定见 [ADR-0008](../adr/0008-bind-core-sockets-to-physical-network.md)。
- **复查**：同一进程持续连接并通过浏览器访问代理站点；观察 RSS、活动连接和 TUN/853 连接是否持续增长，不能只以一次网页能打开为准。受控实验中仅开启 socket 绑定，goroutine 在约 15 秒内从 40,695 降到 73，未使用定时 GC 或内存上限。

## 3. TUN 启动失败：fstat 被拒

- **现象**：`unix.Fstat(33,...) failed: permission denied`。
- **原因**：gVisor 的 `fdbased.New` 对 fd 做 fstat，只是为了判断它是不是 socket；SELinux 不允许应用读系统给的 TUN 设备属性。
- **补丁**：`scripts/core/patches/gvisor/fdbased.patch`，被拒绝时按"不是 socket"处理。`scripts/core/prepare-deps.sh` 把 gVisor、mihomo、tailscale 模块复制到临时或 `.toolchain/` 目录，按 `scripts/core/patches/<模块>/series` 的顺序打补丁（目录里有补丁没登记进 `series` 时直接报错），再通过临时 go.mod（`-modfile`）replace 过去，供构建、vet、govulncheck、CodeQL 与宿主回归共用，`core/go.mod` 保持原样。（Go 的 `-overlay` 不能替换模块缓存里的文件。）
- **复查**：mihomo 升级带来新的 gVisor 版本时补丁要能打上，真机上 TUN 能启动。

## 4. netlink 被禁用

- **现象**：UDP 直连报 `route ip+net: netlinkrib: permission denied`。
- **原因**：任何需要列网卡的功能都要用 netlink。这里是 mihomo 的回环检测在检查 UDP 目标是不是本机 IP。
- **做法**：`core/internal/platform/loopback.go` 通过 `go:linkname` 关闭回环检测（Clash Meta for Android 也是关掉的）。出站绕过 VPN 依赖第 2 条的逐 socket 物理网络绑定，不能只依赖应用排除名单。
- **影响**：`auto-route`、`auto-detect-interface`、按网卡绑定出站这类依赖网卡列表的功能都用不了，`core/internal/engine/tun.go` 里保持关闭。
- **预期内的警告**：`[TUN] get tun name failed for fd`（ioctl 被拒），无害。

升级 Tailscale 后复查 `scripts/core/patches/tailscale/netmon.patch`。首次使用出站时应读取 Network Kit 的物理网络快照，并从系统回调接收切网事件。真机验收需要实际拨号和 DNS 查询，单独保存节点不会启动 tsnet。[ADR-0035](../adr/0035-tailscale-network-monitor.md)

## 5. 其他约束

- MTU 范围为 576–1500，启用 IPv6 时为 1280–1500。TUN 地址在 `shared/VpnNetwork.ets` 和 `core/internal/engine/tun.go` 中定义，两处需同步。[ADR-0020](../adr/0020-vpn-network-settings.md)
- 内核重启后，其他 App 还缓存着上一轮的 fake-ip，会出现 `fake DNS record ... missing`，等它们的 DNS 缓存过期就好了。要根治，得打开 fake-ip 持久化（还没做）。

## 6. 内嵌请求的取消、DNS 池与自动选路

- `inner.HandleTcp` 会在内部另建后台拨号上下文，关闭本地 pipe 不能证明实际拨号已经停止，而且它经 `handleTCPConn` 会被业务转发代次门禁（`ArkClashSuspendForwarding`）拦截，导致内核预热、热切换或未连接时 HTTP `proxy-provider` / `rule-provider` 首次加载失败。内嵌请求要把取消传入规则解析、DNS 和出站拨号，并等待自己创建的工作结束后再释放执行名额。
- `scripts/core/patches/mihomo/rule-dial.patch` 提供该调用链，并让 `component/http.HttpRequest` 经 `inner.DialContext` → `tunnel.DialInnerContext` 直接按规则拨号并绑定请求取消（同时用读写锁保护 `inner.tunnel` 避免热切换竞态）；`resolver.OwnRequestConn` 包装 UDP 连接时必须保留 `net.PacketConn` 接口（`requestPacketAwareConn`），否则 `miekg/dns` 的 `isPacketConn` 会把 UDP DNS 误判为 TCP 并加上 2 字节长度前缀，导致域名型 `proxy-provider` / `rule-provider` 在纯 UDP 上游 DNS 下全报 `dns resolve failed: couldn't find ip`；`scripts/core/patches/mihomo/urltest-cancel.patch` 使用户取消不写入节点失败健康或测速历史，真实失败和超时保持原语义。`scripts/core/prepare-deps.sh` 为手机构建、宿主回归与 vet 准备同一份模块副本，不改 Go 模块缓存或 `core/go.mod`。
- DoH/H2/H3 和 DoQ 会缓存连接。单次请求若拥有连接关闭权，就必须使用自己的 transport、连接与 TokenStore；不能把普通 DNS 正在共享的连接登记到单次请求的清理列表。
- 自动组的通知回调只做有界原子标记和入队，不取得核心锁、不重入组方法。不能用通用异步分发器冒充同步标记，也不能在每个健康结果完成时重置 URLTest 原有缓存、提前改变真实选择。
- provider 的后台 Fetcher 不能强引用带 finalizer 的包装器，否则热切换后旧下载、健康检查和文件监听无法回收。更新通知使用弱引用，配置退休后同时解除本应用的订阅与定时任务。
- 升级 mihomo 后先确认两个补丁能应用并通过 `make core`，再复查真实拨号取消、普通 DNS 与探测并发、provider 退休、缓存到期选路及同名成员身份。真机转发与长时间待机仍按独立门禁验证。
- `CORE_RACE=1 make test TESTS=core` 揭示 File provider 文件监听与手动更新并发读取/写入 Fetcher hash 的竞态。`scripts/core/patches/mihomo/provider-hash.patch` 在已有 loadBufMutex 下取得 hash 快照，网络读取仍在锁外；不改变更新与通知语义。
- `scripts/core/patches/mihomo/provider-manage.patch` 为运行中 Provider 管理与节点入库补充三组最小钩子：在 `adapter.ParseProxy` 将节点原始配置序列化为紧凑无指针 JSON 字节切片保存，仅在调用 `ArkClashRawDefinition()` 时按需反序列化（直接节点与 provider 成员统一经过该入口），为 `ProxySetProvider` / `RuleSetProvider` 暴露返回变化标记的 `ArkClashUpdate`、`ArkClashReplace`、`ArkClashFormat` 与无锁原子时间戳 `ArkClashUpdatedAt`，并将 `rules/provider.baseProvider.strategy` 改为原子指针以避免替换与并发规则匹配产生数据竞态。升级 mihomo 后需确认该补丁可干净应用并通过 `CORE_RACE=1` 宿主测试。
- `scripts/core/patches/mihomo/provider-reuse.patch` 让热切换复用定义未变、已加载的 Domain/IPCIDR rule-provider：`config.parseRuleProviders` 新建前经 `ArkClashSetRuleProviderReuse` 登记的判断询问内核，`executor.loadProvider` 经 `ArkClashSetProviderLoaded` 登记的判断跳过复用实例的 `Initial`。替换必须发生在解析阶段，DNS 策略、fake-ip 过滤和嗅探此时就拿走了 provider 引用。升级 mihomo 后确认这两处仍是 rule-provider 的唯一构造和初始化入口、`RULE-SET` 仍按名字从 tunnel 取 provider，并跑 `TestRuleProviderReuseAcrossReload`（[ADR-0043](../adr/0043-reuse-unchanged-rule-providers.md)）。
- `scripts/core/patches/mihomo/provider-subscription.patch` 将 HTTP 代理集合的订阅信息按请求来源缓存。用于资源快照的回调独立于节点变更，节点正文相同时也能推送套餐更新。升级 mihomo 后复查下载响应、来源缓存和更新回调的关系，覆盖 `TestProviderSubscriptionInfoEventsWithUnchangedNodes`（[ADR-0057](../adr/0057-proxy-provider-subscription-info.md)）。
- `scripts/core/patches/mihomo/provider-async-init.patch` 让 `executor.ApplyConfig` 仅同步加载本地或已缓存的 provider，把本地尚无非空缓存的远程 HTTP `proxy-provider` / `rule-provider` 延迟到 `tunnel.OnRunning()` 之后在后台按「先 proxy 后 rule」的顺序异步加载，并在 `rule-provider` 中把被 DNS（`nameserver-policy` / `fake-ip-filter` / `fallback-filter`）直接引用的规则集排在最前、其次按规则首现顺序，避免大量无关规则集拖长国内 DNS 策略失效窗口；下次 `ApplyConfig` 或 `executor.Shutdown()` 会取消并关闭上一代未复用的待加载实例。引擎层（`core/internal/engine/dns_rule_cache.go`）在 DNS 依赖的规则集加载或更新后自动清理本代 DNS 查询缓存（不调用 `FlushFakeIP`，避免打断活跃连接）。另因鸿蒙禁用 netlink 会使 mihomo 的 `verifyIP6()` 恒返 `true`，脚本或配置开启 `ipv6: true` 与 `fake-ip-range6` 时会在 IPv4-only TUN 下分配进不了 TUN 的虚拟 IPv6 地址，由引擎层在 `configForApplyLocked` / `applyLiveDNSLocked` / `syncTunFakeIPv6Locked` 中于仅 IPv4 TUN 期间剥离 `FakeIPPool6`（零 mihomo 补丁，保留内核自身 IPv6 出站能力）。升级 mihomo 后确认 `hub/executor/executor.go` 的 `ApplyConfig` / `loadProvider` / `Shutdown` 仍能干净应用补丁，并跑 `TestGistStyleHangingProvidersDoNotBlockStart`、`TestDNSRuleProviderAsyncPriorityAndCacheInvalidation`、`TestIPv4OnlyTunBlocksFakeIPv6WithoutBreakingOutboundIPv6` 与 `CORE_RACE=1` 宿主测试。
- `scripts/core/patches/mihomo/dial-failure.patch` 给首页连接统计补拨号失败通知：`tunnel` 的 TCP、UDP 业务拨号重试用尽后调用 `statistic.NotifyDialFailure`，断开或热切换取消的拨号不计。升级 mihomo 后确认这两处仍是业务拨号的唯一失败出口，并跑 `TestForwardingReportsExhaustedDialAsFailure` 和 `TestForwardingDetachCancelsAndJoinsPreTrackerDial`。它依赖 `observation.patch` 和 `forward-lifecycle.patch`，在 `series` 里排在两者之后。
- `scripts/core/patches/mihomo/rule-test-and-usage.patch` 新增 `tunnel/arkclash_match.go` 暴露干跑规则匹配（`tunnel.ArkClashMatch`，按当前运行规则与模式展开出口链，不建立真实外连），并在 `tunnel/statistic/observation.go` 增加独立于诊断观察者的 `SetUsageCloseObserver` 与 `CountsInManagerTotal`（跳过 `pushToManager=false` 的内部代理/DNS 传输追踪器，避免按出口统计重复计入直连流量）。升级 mihomo 后确认 `resolveMetadataContext`、`getRules`、`notifyTrackerClose` 与 `pushToManager` 字段未变并跑 `CORE_RACE=1 make test TESTS=core`。
- `scripts/core/patches/mihomo/usage-open-observer.patch` 在追踪器加入 `Manager` 前通知用量记录器。升级 mihomo 后复查 `notifyTrackerOpen` 的执行顺序，以及两种 TUN 栈的 `RawSrcAddr`、`RawDstAddr` 是否保留入站原始地址，再用真机验证 TCP 和 UDP 的应用归因。
- `scripts/core/patches/mihomo/health-result.patch` 只在 provider 健康检查结束后上报结果。升级时复查 `HealthCheck.execute`、各组测试地址与 URLTest 选路缓存的有效期。手动测速、已取消的检查和自动切走的旧节点都不应触发提醒。见 [ADR-0060](../adr/0060-proxy-health-alerts.md)。

## 7. 系统与 Go 不能共同关闭同一个 TUN fd

- OpenHarmony `NetworkVpnClient::DestroyVpn()` 会关闭 create 返回的原始 fd。Go 必须在真正获取 TUN 接口时复制，不能把原件直接交给 `os.NewFile`。
- `scripts/core/patches/mihomo/tun-fd.patch` 给 Linux `sing_tun.tunNew` 加 `F_DUPFD_CLOEXEC`；平台只关闭原件，Go listener 只关闭副本。固定版本的外部 fd 分支直接包装文件，没有包装后返回错误的路径。
- `scripts/core/patches/mihomo/mixed-listener.patch` 分别返回混合代理监听的绑定错误和清理错误。升级 mihomo 后复查 TCP 成功、UDP 失败时的清理及 `GetPorts` 快照，并覆盖占用端口时 TUN 继续转发的用例（[ADR-0058](../adr/0058-mixed-port-conflict-does-not-block-vpn.md)）。
- stack 在 Start 前登记到 listener，构造失败走已有 Close 回滚。不能在 `sing_tun.New` 外层出错后再盲目 close；Close 出错后保留不确定性，不能重试关闭可能已被复用的 fd。
- `tun-health.patch` 只包装本次挂载的设备。升级时复查外部 fd 仍返回 `*tun.NativeTun`，Mips 在无 VNET 头时仍走 `Read/Write`，gVisor 仍经 `NewEndpoint` 的 `DeliverNetworkPacket`、`WritePackets` 和 `WritePacket`。队列监测用独立 `poll`（配取消管道）在副本上等可读，不消费数据、不改原件标志，也不把 TUN 副本再挂进 Go 全局 `epoll`（避免在鸿蒙内核上因同文件描述二次 `EPOLL_CTL_ADD/DEL` 破坏 Mips `os.File` 的 `EPOLLET` 读唤醒）；平台不支持时只保留写失败检测。真机验收需分别检查两种栈的空闲、持续下载、切网和主动断开，确认没有误报「VPN 本地转发停滞」或「无法监测 VPN 读取队列」。
- `CORE_LINUX_FD=1 make test TESTS=core` 在 macOS 上交叉编译后用本机 Docker（默认 `alpine:latest`，可设 `CORE_LINUX_IMAGE`）验证原 fd、副本、构造回滚与复用；Linux 主机直接执行。未配置此项的 macOS 回归会明确跳过 Linux fd 用例。
- 升级 mihomo/sing-tun 后复查外部 fd 分支、stack 启动回滚及一次性关闭；Linux 容器通过不能替代手机 TUN 成功转发和至少 20 轮连断的 fd/线程验收。无 TUN 预热和驻留边界见 [ADR-0017](../adr/0017-core-ready-without-vpn.md)。

## 8. 手机端第三方应用禁止独立 UI 子进程

- **现象**：在 API 26 真机（Pura 70 Ultra，`bm dump` 显示 `allowMultiProcess: false`）上，`abilityManager.isEmbeddedUIExtensionSupported()` 返回 `false`；即使为 `UIAbility` 配置 `isolationProcess: true` 与 `AbilityStage.onNewProcessRequest`，系统也不会回调 `onNewProcessRequest`，而是直接将目标 `UIAbility` 运行在与 `EntryAbility` 相同的 PID 中。
- **原因**：HarmonyOS 手机形态不对第三方应用开放多进程 UI（`EmbeddedUIExtensionAbility` 与 `UIAbility` 多进程隔离主要面向平板与 2in1 设备）。
- **做法**：`SourceCodeEditor` 通过 `abilityManager.isEmbeddedUIExtensionSupported()` 动态分流：支持设备上走 `EmbeddedComponent` + `SourceEditorExtensionAbility` 独立进程，关闭即退出进程回收 ArkWeb；手机端自动回退至同进程 `SourceCodeWebView` 并启用 `WebDestroyMode.FAST_MODE`、`deleteJavaScriptRegister`、`removeCache(true)`、`terminateRenderProcess()` 与 `trimMemoryByPressureLevel(CRITICAL)`（[ADR-0053](../adr/0053-memory-footprint-and-isolated-source-editor.md)）。
- **复查**：升级系统或新增多进程 UI 能力时，先在手机真机核对 `isEmbeddedUIExtensionSupported()` 与实际 PID，再确认 `Runtime.ets` 的非核心进程取证逻辑覆盖新增扩展进程。

## 9. TUN `system` / `mixed` 协议栈在鸿蒙上无法转发外部 App TCP

- **现象**：切换协议栈为 `mixed` 或 `system` 并连接 VPN 后，VPN 图标在线、UDP/QUIC（`mixed` 下由 gVisor 处理）有零星流量，但外部应用的所有 TCP 连接均无响应/超时，`ArkClashCore` 日志中看不到任何外部 App 的 `[TCP]` 入站连接；切回 `gVisor` 后立刻恢复。
- **原因**：`sing-tun` 的 `system` 栈（及 `mixed` 栈的 TCP 部分）会在 VPN 进程内监听 `172.19.0.1:<port>`，将 TUN 收到的 TCP SYN 改写为 `172.19.0.2:<natPort> -> 172.19.0.1:<port>` 后写回 TUN，依赖系统内核完成本地 TCP 三次握手。但在鸿蒙上本应用已通过 `protectProcessNet()` 和 `blockedApplications` 排除出 VPN（见第 2 条）且禁用 `netlink`/`SO_BINDTODEVICE`（见第 4 条），系统策略路由不会把本进程的回包送回 TUN，导致 TCP 握手全部丢失。
- **做法**：`shared/VpnNetwork.ets` 与 `NetworkPage.ets` 仅提供纯用户态协议栈 `gVisor` 与 `Mips`（`TUN_STACKS = ['gvisor', 'mips']`），历史已保存的 `system`/`mixed` 在归一化时自动迁移为 `gvisor`；同时 `core/cmd/clash/lib.go` 的 `ArkClashAttachTun` 在 `ohos` 构建下对 `system`/`mixed` 兜底回退为 `gvisor`。
- **复查**：若未来升级鸿蒙系统或 `sing-tun` 拟重新评估 `system`/`mixed`，必须在真机上用浏览器打开 HTTPS 站点，确认 `make log` 中出现外部应用的 `[TCP]` 入站连接并在后台保活与切网后仍不中断。

