# ADR-0061：用纯 Rust 内核 Mahoro 替代 Go mihomo 实现 `libclash.so`

## 状态

提议（尚未切换构建或完成真机验收；拟经 Stage 0 最小验证与分阶段迁移达标后，取代 [ADR-0002](0002-patched-go-toolchain.md)、[ADR-0005](0005-gvisor-default-stack.md)、[ADR-0014](0014-x86-emulator-toolchain.md)、[ADR-0040](0040-core-build-tags-and-host-tests.md)、[ADR-0044](0044-core-cmd-and-five-layer-internal-dag.md) 的 Go 实现约束，并更新 [ADR-0008](0008-bind-core-sockets-to-physical-network.md)、[ADR-0034](0034-harmonyos-system-dns.md)、[ADR-0035](0035-tailscale-network-monitor.md)、[ADR-0053](0053-memory-footprint-and-isolated-source-editor.md) 的内核侧实现方式）。

详细实施蓝图见 `docs/plans/mahoro-rust-core.md`。

## 背景

ArkClash 当前使用交叉编译的 Go 版 `metacubex/mihomo v1.19.34` 作为 VPN 扩展进程内的 `libclash.so`，并在此基础上叠加了 15 个 Go 内部包、35 余条 `/arkclash/*` 控制面路由、16 个 C ABI 导出符号，以及 27 个上游源码补丁（22 个 mihomo 补丁、1 个 gVisor 补丁、2 个 Tailscale 补丁与 2 个 Go 编译器 TLS 补丁）。这套结构带来四类长期成本：

1. **鸿蒙平台工具链债**：Go 在 Linux 上使用 initial-exec TLS 存放 `g`，鸿蒙 musl 拒绝 `dlopen` 加载，导致每个 Go 小版本升级都必须维护 `ohos-arm64.patch` / `ohos-amd64.patch` 私有工具链副本（[ADR-0002](0002-patched-go-toolchain.md)、[ADR-0014](0014-x86-emulator-toolchain.md)）。相比之下，ArkClash 已稳定通过标准 `cargo --target aarch64-unknown-linux-ohos` / `x86_64-unknown-linux-ohos` 产出纯 Rust `cdylib`（`libarkstore_impl.so`）并通过 `llvm-readelf -r` 静态 TLS 重定位门禁。
2. **手机端内存与线程开销**：Go 运行时堆冗余、GC 扫描以及 Cgo 阻塞调用引发的常驻 OS 线程膨胀，迫使 ArkClash 额外维护 `GOGC=40`、`GOMEMLIMIT=80 MiB`、延后 `FreeOSMemory`、节点定义紧凑序列化与 8 槽 Cgo 限流（[ADR-0053](0053-memory-footprint-and-isolated-source-editor.md)）。
3. **补丁漂移维护成本**：ArkClash 需要的运行态观测、转发代次回收、规则集复用、异步加载、节点健康提醒与 TUN 停滞监测，只能通过 22 个侵入式补丁挂在 mihomo 内部私有路径上，每次同步上游都需要逐一复核与回归。
4. **同组织 Rust 替代内核已成型**：同属 VOD-Studio 的 `mahoro` 已对齐同一 `mihomo v1.19.34` 基线（同为 GPL-3.0），具备纯 Rust 用户态 TUN（`tcpip 0.2` + `xtun 0.2.1`，且 `xtun` 已原生处理 `target_env = "ohos"` 的 `TUNGETIFF` `EACCES`）、纯 Rust uTLS（`shaped-rustls` + `ring`，零 BoringSSL C 依赖）、逐 socket 保护回调与可合并扩展的 `axum::Router`。其在 Linux x86_64 同基线基准中相比 Go mihomo 展现更低的空闲 RSS（-60.5%）、更小的二进制体积（-32.7%）与更低的规则穿透延迟和 CPU 耗时（鸿蒙真机表现仍待实测）。

当前 `exp/rust-core` 分支内的 9 个 `core/rust/*-rs` crate 仅以 `rust-anything` 迁移了少量纯函数且未接入构建，不构成替代内核。

## 考虑过的方案

1. **方案 A（采用）：纯 Rust `libclash.so` 直接嵌入式集成**
   - 在 `core/rust/` 构建新的 Rust `cdylib` 工作区，直接依赖 `mahoro-*` 库 crate（不依赖 `mahoro-cli`），承载 ArkClash 全部控制面与 OHOS 平台层，严格保持现有 `core/arkclash.h` 16 个 C ABI 符号与 `/arkclash/*` + `/configs` + `/traffic` + `/connections` HTTP/WS 契约不变。
   - **优点**：彻底移除 VPN 进程内的 Go 运行时、GC 与私有 Go TLS 补丁；ArkTS 层与 C++ NAPI 桥（`libarkclash.so`）近乎零改动；内核级钩子沉淀为 `mahoro` 上游一等接口，消除 25 个第三方下游补丁；可完整兑现冷启动、内存、体积与待机耗电收益。
   - **代价**：需将 `core/internal/*` 全部业务子系统迁移为 Rust，并在 `mahoro` 上游补齐嵌入式特性与约 12 项运行期钩子。
2. **方案 B（否决）：保留 Go `core/internal/*`，仅通过 FFI 或子进程桥接 Mahoro**
   - Go 运行时、GC、私有 TLS 补丁与双份内存/体积全部保留，还新增跨语言状态同步与序列化开销；鸿蒙手机端也不支持第三方应用拉起独立守护子进程。投入产出比不成立。
3. **方案 C（否决）：继续以 `rust-anything` 逐包把 Go `core/internal/*` 桥接为零散 Rust cgo 库**
   - 无法去掉底层 Go mihomo 与 Go 运行时，反而持续叠加 Cgo 边界与维护复杂度。

## 决定

1. **采用方案 A，分阶段（Stage 0–Stage 4）构建纯 Rust `libclash.so`**：
   - 保持 `entry/src/main/ets/*`、`entry/src/main/cpp/napi_init.cpp`、`core/arkclash.h`、应用沙箱文件格式与 `.profile-storage.lock` 跨进程锁契约不变（[ADR-0001](0001-core-in-vpn-extension.md)、[ADR-0003](0003-ui-core-via-external-controller.md)、[ADR-0009](0009-arkclash-commands-on-controller.md)、[ADR-0031](0031-portable-backup.md) 继续生效）。
   - 通过 **Git Submodule（`third_party/mahoro`）** 引入 `VOD-Studio/mahoro` 的 `main` 分支并锁定不可变 tag（gitlink 自动固化 40 位 SHA），再由 `core/rust/Cargo.toml` 以相对 `path` 引用 `mahoro-{core,api,inbound,tun,dns,net,outbound,rules,common,crypto,tls,transport}` 及 `mahoro` 自带的 20 个 `vendor/*` `[patch]`（避免 Cargo 忽略依赖库 `[patch]` 导致重复维护 30 余条 `git + rev`）；**不依赖 `mahoro-cli`**（避免拉入 `jni`、`crabtables`、`libloading`、`firewall` 等桌面/Android CLI 依赖）。
   - **Tag 与版本锁定约定**：所有嵌入式接口 PR 直接合入 `mahoro` 的 `main`（不维护长期分叉分支）。同一 Mihomo 基线下的嵌入修订使用**非 `v*` 前缀的不可变 tag**（如 `embed/v1.19.35-1`、`embed/v1.19.35-2`），既遵守 `mahoro` ADR-011（基线不变不涨版本号），又避开 `mahoro/.github/workflows/release.yml` 对 `v*` tag 的公开发版触发器；稳定后对齐正式版本时也可直接指向 `v<mihomo>` 正式 tag。构建统一配合入库 `Cargo.lock` 与 `--locked`。
   - 关闭移动端无权限使用的 `proto-faketcp`（原始套接字与 `iptables`）与依赖 OpenSSL 4.0 的 `controller-ech`；其余重型 VPN 协议按体积预算与 ArkClash 实际功能边界通过 Cargo feature 裁剪。
2. **延续 5 层单向无环架构与单向锁序**：
   - Rust 控制面沿用 [ADR-0044](0044-core-cmd-and-five-layer-internal-dag.md) 的分层思路（L0 C ABI 入口 → L1 控制面路由 → L2 核心状态机 `Engine`/`ReloadTx` → L3 配置域 → L4 独立业务子系统 → L5 基础与 OHOS 平台层），由静态检查脚本在 `make lint CHECKS=rust` 强制校验。
   - QuickJS 配置覆写脚本沙箱（[ADR-0023](0023-profile-scripts-in-vpn.md)）直接复用现有 `core/internal/script/` C 源码经 `cc` crate 静态编入，不重写 JS 引擎；备份与离线 WebDAV 逻辑与 `core/rust/arkstore` 共享基础 crate，保持 UI 进程不加载 `libclash.so`。
3. **在上游 `mahoro` 沉淀一等嵌入式接口，消灭 25 个第三方下游补丁**：
   - 将 `android-cmfa` 泛化为平台无关的 `embed` 特性，覆盖 `target_env = "ohos"` 的系统 DNS 注入、socket 保护与回环检测关闭。
   - 修复 `mahoro-core/src/resource/http.rs` 在无 tunnel 路径绕过 `Dialer` 直连的问题，确保全部出站 socket 严格走 `OH_NetConn_BindSocket` fail-closed 保护。
   - 在 `mahoro-tun`（及 `xtun`）提供显式禁用 `io_uring` 探测的构造选项，规避鸿蒙内核 seccomp 风险，并补充读计数、连续写失败与独立 dup fd 的队列停滞监测能力。
   - 在 `mahoro-core`/`mahoro-dns`/`mahoro-outbound` 补齐连接/拨号失败/DNS 查询/日志/健康检查观察者、转发代次与监听器所有权回收、Provider 原始定义/变更更新/替换/订阅用量/规则集复用/异步初始化、Geo 原子热换、仅 IPv4 TUN 剥离 FakeIPv6，以及 Tailscale 交互登录（含授权 URL 域名与协议校验）与 `LinkMonitor` 注入。
4. **保持崩溃取证与安全边界**：
   - ArkClash 的 Rust `libclash.so` 采用 `panic = "unwind"` 并在全部 16 个 `extern "C"` 入口用 `std::panic::catch_unwind` 兜底，配合自定义 `panic::set_hook` 写入 `logs/core-crash.txt`，延续 [ADR-0047](0047-persistent-run-events-and-log-redaction-switch.md) 与 [ADR-0054](0054-munin-crash-reporting.md) 的崩溃归档与脱敏上报（Stage 0 实测 ARM64 全协议 `unwind` 仅增 6.64 MiB、总计 39.27 MiB，且已在 API 26 模拟器验证 `catch_unwind` 跨 C ABI 生效）。
   - `libohhidebug.so`（HiDebug PSS+SwapPss）改用运行期 `dlopen(..., RTLD_LAZY)` 懒加载，避免 `DT_NEEDED` 传递引入 `libark_jsruntime.so` 破坏裸 `hdc shell` 原生冒烟。
   - 保持每配置节点选择存储在 `profiles/<id>.selected.json`（关闭 `mahoro-core` 全局 `store_selected`），避免历史全局缓存跨配置污染（[ADR-0012](0012-profile-state-and-runtime-separation.md)）。
5. **双内核并行门禁与先 PoC 后全量迁移**：
   - 必须先通过 **Stage 0**（OHOS 双 ABI 最小 `cdylib` 交叉编译、TLS 检查与真机 TUN/保护/20 轮连断实测）再启动 Stage 2 全量迁移。
   - 过渡期 `Makefile` 支持 `CORE_IMPL=go|mahoro` 双实现切换，在同一真机、同一配置下对照全部产品底线达标后再移除 Go 工具链与全部 27 个补丁。

## 与既有 ADR 的关系

- **和 [ADR-0005](0005-gvisor-default-stack.md) 矛盾，但拟重新收敛**：Mahoro 仅提供单一纯 Rust 用户态协议栈 `tcpip`（支持 `Reno`/`Cubic`/`Bbr`/`BbrV1` 拥塞控制），不再区分 `gVisor` 与 `Mips`。切流后配置与网络页中的历史 `gvisor`/`mips` 栈值需向单一用户态栈平滑归一化，同时保留拥塞控制设置。
- **延续而非推翻**：[ADR-0001](0001-core-in-vpn-extension.md)（VPN 扩展承载内核）、[ADR-0003](0003-ui-core-via-external-controller.md)/[ADR-0009](0009-arkclash-commands-on-controller.md)（controller + 文件双通道）、[ADR-0010](0010-hot-switch-reload-in-vpn.md)/[ADR-0017](0017-core-ready-without-vpn.md)（无 TUN 预热与无重建 TUN 热切换）、[ADR-0015](0015-geo-resource-management.md)（Geo 原子热换）、[ADR-0019](0019-app-diagnostics-capture.md)/[ADR-0039](0039-boot-scoped-structured-logs.md)/[ADR-0047](0047-persistent-run-events-and-log-redaction-switch.md)（诊断与日志）、[ADR-0048](0048-hourly-traffic-usage-in-core.md)/[ADR-0055](0055-traffic-usage-app-attribution.md)（小时流量与应用归因）、[ADR-0056](0056-panel-controller-from-profile.md)–[ADR-0060](0060-proxy-health-alerts.md) 的全部产品语义契约均完整保留。
- **切流完成后将标记为「已被 0061 取代」**：[ADR-0002](0002-patched-go-toolchain.md)、[ADR-0005](0005-gvisor-default-stack.md)、[ADR-0014](0014-x86-emulator-toolchain.md)、[ADR-0040](0040-core-build-tags-and-host-tests.md)、[ADR-0044](0044-core-cmd-and-five-layer-internal-dag.md)。在 Stage 4 真正退役 Go 实现之前，这些旧 ADR 保持现行有效。

## 后果

- **正面**：彻底移除私有 Go 工具链与 27 个跨仓库补丁；显著降低 VPN 进程常驻内存、二进制体积与高规则数下的建连 CPU 开销；全栈（备份库 + 代理内核）统一至 Rust 生态与 OHOS NDK 工具链。
- **风险与代价**：
  - 迁移周期内需要同时维护 `mahoro` 上游嵌入式接口与 ArkClash 控制面重写，前期投入高于维持现有 Go 补丁；
  - `mahoro` 在复杂真实订阅、长尾协议与移动端弱网/切网长时间驻留上的边缘缺陷需要在 Stage 0 与 Stage 3 真机长测中暴露并闭环；
  - 仓库克隆与 CI 需要初始化 Git Submodule（`git clone --recursive` / `actions/checkout` 配置 `submodules: true`）。
  - 尽管 Stage 0 已确认双 ABI 交叉编译零阻碍、全协议 `unwind` 体积在预算内且 API 26 x86_64 模拟器原生冒烟通过，ARM64 真机内核的 `io_uring`、逐 socket 绑定与 24 小时驻留表现仍需在真机门禁最终确认。

## 真机验收

最终切流前，须在同一台 HarmonyOS 7（API 26+）ARM64 真机、同一订阅配置与同一节点下对比 Go 版与 Mahoro 版：

1. **四项产品底线**：冷启动到可操作耗时（< 500 ms 且不劣于 Go 版）、开启代理待机 8 小时耗电、新连接建立首字节延迟、24 小时连续运行内核不重启且无 RSS/fd/线程持续泄漏。
2. **鸿蒙专项门禁**：`llvm-readelf -r` 零静态 TLS 重定位；外部应用经 TUN 的 TCP/UDP/QUIC/DNS 转发；Wi-Fi 与蜂窝切换下逐 socket 物理网络绑定与 `system://` DNS 刷新无连接风暴；连续 20 轮连接/断开与配置热切换的 fd、线程与 PSS+SwapPss 曲线稳定；Tailscale 登录与切网恢复；TUN 停滞检测与节点健康提醒；崩溃写入 `logs/core-crash.txt` 与脱敏上报。
