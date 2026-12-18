# 方案 A 实施规划：以 Mahoro 纯 Rust 内核替代 Go mihomo 实现 `libclash.so`

关联决策：[ADR-0061](../adr/0061-mahoro-rust-core.md) · 现行架构：[架构文档](../architecture.md) · 平台约束：[平台陷阱](../agents/platform-pitfalls.md)

> **状态**：Stage 1 进行中。Stage 0 交叉编译、ELF/TLS 审计与 API 26 x86_64 模拟器原生冒烟已通过；生产内核仍为 Go。ARM64 真机 TUN 转发、物理网络绑定与四项产品底线仍待真机验收。本规划基于 ArkClash（`exp/rust-core` @ `e11195f`，mihomo `v1.19.34`）与 `/run/media/xfy/Plextor512/Developer/mahoro`（`v1.19.34`–`v1.19.35`）编写。

---

## 0. 目标、边界与硬性约束

### 0.1 目标

用纯 Rust 编写的单一共享库 `libclash.so`（基于 `VOD-Studio/mahoro` 库 crate + ArkClash Rust 控制面）完整替代现有 Go mihomo `libclash.so`，同时满足：

1. **对外零破坏性变更**：UI 进程（`entry/src/main/ets/*`）与 C++ NAPI 桥（`entry/src/main/cpp/napi_init.cpp`、`core/arkclash.h`）保持接口契约不变；应用沙箱文件格式、跨进程锁（`.profile-storage.lock`）与备份归档格式完全向后兼容，用户覆盖升级无损迁移。
2. **消除 Go 鸿蒙工具链债**：移除私有 Go TLS 补丁工具链（2 个 Go 编译器补丁，`scripts/core/patches/go/`）与 25 个第三方模块补丁（22 个 mihomo + 1 个 gVisor + 2 个 Tailscale，合计 27 个），全部内核扩展沉淀为 `mahoro` 上游显式接口。
3. **兑现产品底线**：在同一台 HarmonyOS 7+ ARM64 真机上，冷启动到可操作 < 500 ms、新连接建立延迟、8 小时代理待机耗电、24 小时内核不重启四项指标均优于或持平现行 Go 内核，并严守 `scripts/ci/check-hap.py` 体积红线（`libclash.so` ≤ 70 MB，HAP ≤ 105 MB，目标较 Go 版明显收窄）。

### 0.2 非目标（本规划不改动）

- 不改变 UI 与 VPN 扩展的双进程边界（UI 进程依然不加载 `libclash.so`）。
- 不合并独立备份库 `libarkstore_impl.so` 到 `libclash.so`（两者仅在源码层共享基础 Rust crate，运行时仍独立 `dlopen`）。
- 不在过渡期删除 `core/internal/*` Go 代码；Go 与 Mahoro 通过构建开关并行验收至 Stage 3 全绿。
- 不依赖 `mahoro-cli`（避免引入 `jni`、`crabtables`、`libloading`、`firewall`、`nftables` 与 CLI 信号处理）。

---

## 1. 目标架构与 Rust 目录分层

### 1.1 运行时拓扑

```mermaid
flowchart LR
  subgraph UI["UI 进程（EntryAbility，不改动）"]
    CoreClient["client/CoreClient"]
  end
  subgraph VPN["VPN 进程（ClashVpnAbility）"]
    VpnTS["vpn/ClashVpnAbility（ArkTS，不变）"]
    NAPI["libarkclash.so（C++ NAPI，不变）"]
    subgraph LibClash["新 libclash.so（纯 Rust cdylib）"]
      L0["L0: clash-ffi<br/>16 个 ArkClash* C ABI + panic 捕获"]
      L1["L1: clash-api<br/>35+ /arkclash/* axum 路由 + 存储锁"]
      L2["L2: clash-engine<br/>Engine / ReloadTx / TUN / 面板 / 延迟测试"]
      L3["L3: clash-config<br/>ApplyOverrides / 规则 / DNS / 覆写合成"]
      L4["L4: 子系统 crates<br/>diagnostics / usage / providers / geo / probe / subfetch"]
      L5["L5: 基础与平台 crates<br/>ctrl / proxylink / ruleset / ruletunnel / script(QuickJS) / platform-ohos / backup-core"]
      Mahoro["mahoro-* 库 crates<br/>core / api / inbound / tun / dns / net / outbound / rules"]
      L0 --> L1 --> L2 --> L3 --> L4 --> L5
      L1 --> Mahoro
      L2 --> Mahoro
      L4 --> Mahoro
      L5 --> Mahoro
    end
    VpnTS --> NAPI --> L0
    L5 -- "反向命令桥（TSFN）" --> VpnTS
  end
  CoreClient -- "127.0.0.1:19090 + secret<br/>axum::Router.merge(/arkclash/*)" --> L1
  CoreClient -- "filesDir / .profile-storage.lock" --> VPN
```

### 1.2 Rust Workspace 分层与单向依赖（对应 ADR-0044）

在 `core/rust/` 下建立统一 Cargo Workspace（`core/rust/Cargo.toml`），与现有 `core/rust/arkstore` 共用锁文件与工具链约束。各成员严格按 6 层（L0–L5）无环 DAG 组织，通过 `Cargo.toml` 依赖边在编译期直接锁死分层（不再仅靠外部 AST 检查）：

| 层级              | Crate                                 | 允许依赖的内部 Crate                                                                                                                                | 职责                                                                                                                                                                                                                                                                                                                                                                                                                           |
| ----------------- | ------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **L5 基础与平台** | `ark-backup-core`                     | 无                                                                                                                                                  | 从 `arkstore` 抽离的 ZIP 快照、原子目录交换（`RENAME_EXCHANGE`）、WebDAV 客户端；供 `arkstore` 与 `libclash.so` 共用，零 `mahoro` 依赖                                                                                                                                                                                                                                                                                         |
| **L5 基础与平台** | `ark-script`                          | 无                                                                                                                                                  | 通过 `cc` crate 静态编译现有 `core/internal/script/` QuickJS C 源码，提供带内存与执行步数上限的配置覆写脚本沙箱，零 `mahoro` 依赖                                                                                                                                                                                                                                                                                              |
| **L5 基础与平台** | `ark-ctrl`                            | 无                                                                                                                                                  | 统一错误信封、WebSocket 帧/背压辅助、运行时事件总线与反向命令分发桥（`Commands`），零 `mahoro` 依赖                                                                                                                                                                                                                                                                                                                            |
| **L5 基础与平台** | `ark-proxylink`                       | 无                                                                                                                                                  | 分享链接（vmess/vless/ss/trojan/hy2/tuic 等）与节点定义编解码，零磁盘、零网络，脱敏日志                                                                                                                                                                                                                                                                                                                                        |
| **L5 基础与平台** | `ark-ruleset`                         | `mahoro-rules`                                                                                                                                      | 规则集标识校验、格式识别（yaml/text/mrs）、MRS 校验与可移植性检查                                                                                                                                                                                                                                                                                                                                                              |
| **L5 基础与平台** | `ark-ruletunnel`                      | `mahoro-core`, `mahoro-tls`                                                                                                                         | 基于 `mahoro_core::inner` 封装按当前规则与自定义证书信任拨号的 `RuleTransport`，强制透传 `CancellationToken` 且在转发门禁暂停期间允许控制面按规则拨号                                                                                                                                                                                                                                                                          |
| **L5 基础与平台** | `ark-platform`                        | `mahoro-net`, `mahoro-dns`, `mahoro-outbound`                                                                                                       | `#[cfg(target_env = "ohos")]` 平台适配：出站逐 socket 物理网络绑定（`libnet_connection.so`）、系统 DNS 读取与变更订阅、HiDebug PSS+SwapPss 读取（`libohhidebug.so`）、hilog 脱敏输出（回调注入，不依赖 `ark-diagnostics`）、Tailscale `LinkMonitor` 与本地地址快照、进程内存归还（`malloc_trim` / allocator purge）                                                                                                            |
| **L4 独立子系统** | `ark-providers`                       | `ark-ctrl`, `ark-ruleset`, `mahoro-core`                                                                                                            | 运行中代理集合/规则集快照、单飞更新、本地校验替换、订阅用量事件与 WS 推送                                                                                                                                                                                                                                                                                                                                                      |
| **L4 独立子系统** | `ark-probe`                           | `ark-ctrl`, `ark-ruletunnel`, `mahoro-core`                                                                                                         | 出口与服务探测（4 槽并发、单步 10 s / 整批 60 s、正文窗口扫描 8 MiB、跨源 `Authorization` 与 307/308 正文隔离）与规则干跑测试                                                                                                                                                                                                                                                                                                  |
| **L4 独立子系统** | `ark-subfetch`                        | `ark-proxylink`, `ark-ruletunnel`, `mahoro-crypto`                                                                                                  | 经内核规则下载订阅、age 解密（复用 `mahoro-crypto::age`）、分享链接订阅转配置、后台 `rule-provider` 预下载                                                                                                                                                                                                                                                                                                                     |
| **L4 独立子系统** | `ark-diagnostics`                     | `ark-ctrl`, `mahoro-core`, `mahoro-dns`                                                                                                             | 应用级采集通道、连接 ring（2000）、DNS ring（3000）、boot 级结构化日志（5000）与脱敏、仪表盘轻量统计（≤ 1 Hz）、WS 增量与有界 reset、动作事务、Munin 崩溃上报转发                                                                                                                                                                                                                                                              |
| **L4 独立子系统** | `ark-usage`                           | `ark-ctrl`, `mahoro-core`                                                                                                                           | 按小时流量聚合、低频落盘 `traffic-usage.json`（31 天）、在线 `/arkclash/usage` 推送与按需明细查询、经反向命令 `usage/connection-app` 异步识别应用归因（32 槽、750 ms 超时）                                                                                                                                                                                                                                                    |
| **L4 独立子系统** | `ark-geo`                             | `ark-backup-core`, `ark-ctrl`, `ark-ruletunnel`, `mahoro-core`                                                                                      | Geo 设置契约（`geo-settings.json`）、串行可取消下载与断点续传、候选校验与 `GeoRuntime` 原子热换、最新快照 WS 流                                                                                                                                                                                                                                                                                                                |
| **L3 配置域**     | `ark-config`                          | `ark-backup-core`, `ark-geo`, `ark-proxylink`, `ark-ruleset`, `ark-ruletunnel`, `ark-script`, `mahoro-core`                                         | `StartOptions`、`ApplyOverrides` 与只读预览组装、常规/DNS/附加规则/规则集/QuickJS 脚本设置、自定义节点校验与 Go 兼容正则校验（复用 `mahoro-core::go_regexp`）                                                                                                                                                                                                                                                                  |
| **L2 核心引擎**   | `ark-engine`                          | `ark-backup-core`, `ark-config`, `ark-ctrl`, `ark-diagnostics`, `ark-geo`, `ark-providers`, `ark-ruletunnel`, `ark-usage`, `mahoro-*`               | 唯一持有核心锁（`lifecycle` 与 `state`）的状态机：`Start`（无 TUN 预热）、`ReloadTx`（热切换与回滚）、`AttachTun`/`DetachTun`（含队列停滞监测）、混合代理端口冲突容错、外置面板控制器（`127.0.0.1:9090` 或配置地址）、代理身份表与节点原始定义提取、幂等选节点与 `profiles/<id>.selected.json`、8 槽可取消延迟测试、未变 `rule-provider` 复用、主节点健康异常提醒、Tailscale 交互登录、`WithPortableMutation` 跨进程文件锁守卫 |
| **L1 控制面**     | `ark-api`                             | `ark-backup-core`, `ark-config`, `ark-ctrl`, `ark-diagnostics`, `ark-engine`, `ark-geo`, `ark-probe`, `ark-providers`, `ark-subfetch`, `mahoro-api` | 显式构造 `mahoro_api::Controller::with_embed_mode(true)` 的 `axum::Router`，`.merge()` 挂载全部 `/arkclash/*` 路由与跨进程存储锁中间件；零全局隐式初始化                                                                                                                                                                                                                                                                       |
| **L0 动态库入口** | `arkclash-core`（产出 `libclash.so`） | `ark-api`, `ark-engine`, `ark-platform`, `ark-diagnostics`, `ark-ctrl`, `ark-subfetch`                                                              | 唯一导出 `core/arkclash.h` 16 个 `extern "C"` 符号；负责 Tokio 运行时生命周期、OHOS 平台钩子装配、`panic::set_hook` 写 `logs/core-crash.txt` 与 FFI `catch_unwind` 边界                                                                                                                                                                                                                                                        |

**严格单向锁序（继承 ADR-0042/0044，全项目禁止违反）**：
`lifecycle (tokio::sync::Mutex)` → `engine.state (std::sync::Mutex，持锁内禁止 `.await` 或阻塞 I/O)` → `{providers.mu, geo.mu, usage.mu, diag.mu -> collector.mu -> stats_mu}`；所有热路径只读视图通过 `arc_swap::ArcSwap<RuntimeView>` 无锁读取；异步收尾与网络拨号一律在释放 `engine.state` 后的 `post_unlock` 阶段执行。

**对现有 `core/rust/*-rs` 9 个 crate 的处置**：

- 其中已通过差分门禁的纯逻辑（如 `config-rs`、`diagnostics-rs`、`ruleset-rs`、`proxylink-rs` 的路径/脱敏/校验函数）在 Stage 2 按需吸收进对应 `ark-*` crate，连同其 `cases.jsonl` 转为原生 Rust 单元测试；
- `go/`、`go/shadow/`、`rust-anything.json` 与桥接桩代码在 Stage 4 清理，不再维护 cgo 差分桥。

---

## 2. 必须 100% 保持不变的外部契约清单

### 2.1 C ABI（`core/arkclash.h`，16 个导出符号）

| 符号                                                                  | 行为与 Rust 侧实现要点                                                                                                                                                                                                                                                      |
| --------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ArkClashStart(optionsJSON)`                                          | 校验并写入崩溃日志钩子，拉起单实例 Tokio 多线程运行时（限制 worker 线程数，例如 `min(available_parallelism, 4)` 控制手机端待机线程数），初始化 `Engine`（detached 无 TUN 模式，屏蔽业务入口），启动内部 controller（`127.0.0.1:19090` + secret）；返回 `NULL` 或错误 C 串。 |
| `ArkClashStop()`                                                      | 串行持有 `lifecycle`：取消后台任务、关闭业务入口与 TUN、退休内部与外置 controller 全部 HTTP/WS 连接、等待异步 worker 与诊断/用量落盘收尾、释放 Tokio 运行时。                                                                                                               |
| `ArkClashReclaimMemory()`                                             | 释放瞬时解析缓存、触发 `mahoro-dns` 空闲缓存收缩并在 OHOS musl/jemalloc 允许时归还闲置页（无 Go GC，可按需返回是否执行过实际回收）。                                                                                                                                        |
| `ArkClashAttachTun(fd, optionsJSON, bootId, profile, configRevision)` | 校验 `(bootId, profile, configRevision)` 原子一致；使用 `F_DUPFD_CLOEXEC` 复制 `fd`（绝不关闭原始 `fd`）；构造纯用户态 `TunDevice`（禁用 `io_uring` 探测）并包装停滞监测；再放开业务入口与转发门禁。                                                                        |
| `ArkClashDetachTun()`                                                 | 先关闭业务入口与当前代次转发任务、等待取消中的拨号收尾，再关闭 Rust 持有的 dup TUN fd；若 `Close` 失败保留不确定态且禁止重试关闭（防误关复用 fd）；保留 controller、resolver、fake-IP、节点选择与测速结果。                                                                 |
| `ArkClashUpdateVpnState(intent, forward, vpnCreated)`                 | 更新运行快照并推送运行事件。                                                                                                                                                                                                                                                |
| `ArkClashRuntimeStatus()`                                             | 无锁读取 `ArcSwap<RuntimeView>` 序列化 JSON。                                                                                                                                                                                                                               |
| `ArkClashReload(path, profile, expectedProfile)`                      | 执行 `ReloadTx`：读配置 → QuickJS 覆写与附加规则合成 → `ApplyOverrides` → 复用未变 `rule-provider` → 原子切换 `Tunnel`（保留 TUN 与 controller）→ 恢复 `profiles/<id>.selected.json` → 失败完整回滚。                                                                       |
| `ArkClashPrefetch(path)`                                              | 在后台运行时按当前规则预下载未缓存的 `rule-provider`，返回 `{"downloaded":n}` 或 `{"error":"..."}`。                                                                                                                                                                        |
| `ArkClashFetch(requestJSON)`                                          | 经内核当前规则（或无转发时直连）下载并处理订阅（含 age 解密、分享链接转换），返回 JSON。                                                                                                                                                                                    |
| `ArkClashSetCommandHandler(handler)`                                  | 注册 C 回调指针（由 `entry/src/main/cpp/napi_init.cpp` 经 NAPI TSFN 转给 ArkTS）。                                                                                                                                                                                          |
| `ArkClashReply(id, status, body)`                                     | 唤醒对应挂起命令的 `oneshot::Sender`；超时或断开直接丢弃。                                                                                                                                                                                                                  |
| `ArkClashEmit(eventJSON)`                                             | 向 `/arkclash/events` 订阅者广播 JSON 原始帧。                                                                                                                                                                                                                              |
| `ArkClashRunningProfile()`                                            | 返回当前运行配置 ID（空时返回 `""`）。                                                                                                                                                                                                                                      |
| `ArkClashVersion()`                                                   | 返回内核版本串（建议格式 `mahoro-1.19.34`，前端展示与诊断日志兼容核对）。                                                                                                                                                                                                   |
| `ArkClashFree(p)`                                                     | 释放由 `CString::into_raw` 分配的内存（空指针安全 no-op）。                                                                                                                                                                                                                 |

:::important FFI 内存与 Panic 约束

- 全部 16 个符号入口必须包裹 `std::panic::catch_unwind`，**严禁** Rust panic 跨越 `extern "C"` 边界。
- 必须使用 `panic = "unwind"`（覆盖 `mahoro` workspace 根默认的 `panic = "abort"`），并在 `ArkClashStart` 首次执行时注册 `std::panic::set_hook`，将 panic 位置、线程名与精简回溯原子写入 `filesDir/logs/core-crash.txt`（脱敏且不记录订阅/节点内容），确保即使后台 Tokio 任务崩溃也能被 UI 侧 `GoCrashReports.ets` 识别并归档（ADR-0047/0054）。
  :::

### 2.2 HTTP / WebSocket 控制面契约（`127.0.0.1:19090` + Bearer Secret）

- **标准 Mihomo 路由（由 `mahoro-api` 原生提供，`embed_mode = true` 禁用 `PUT/PATCH /configs`、`/restart`、`/upgrade`）**：
  - `GET /configs`、`WS /traffic`、`WS /connections?interval=1000`、`GET /version`、外置面板启用时独立监听 `127.0.0.1:9090`（或配置指定地址与密钥，ADR-0056）。
- **ArkClash 自定义路由（挂载于 `axum::Router::nest("/arkclash", ...)`，全部沿用现有 JSON 字段与 HTTP 错误码）**：
  - **状态与运行控制**：`GET /status`、`WS /memory`、`WS /events`、`PATCH /configs`、`POST /reload`、`POST /prefetch`、`POST /vpn/connect`、`POST /vpn/disconnect`、`POST /profiles/{name}`
  - **节点与选择**：`GET /proxies`、`POST /proxies/definition`、`POST /proxies/tailscale-login`、`GET /selections`、`POST /selection`（存储锁）、`GET /delay`、`POST /local-proxies/{operation}`、`POST /proxy-filters/validate`
  - **Provider 管理**：`GET /providers`、`WS /providers/events`、`POST /providers/update`、`POST /providers/replace`
  - **探测与规则测试**：`POST /probe`、`POST /rule-test`
  - **配置覆写与设置**：`POST /dns/settings`（存储锁）、`POST /general/settings`（存储锁）、`POST /rules/settings`（存储锁）、`POST /rule-sets`、`POST /scripts/apply`、`GET /scripts/outbounds`、`GET /profiles/preview`
  - **Geo 资源**：`GET /geo`、`POST /geo/settings`、`POST /geo/update`、`WS /geo/events`
  - **诊断与日志**：`WS /diagnostics/capture`、`WS /diagnostics/stats`、`WS /diagnostics/connections`、`WS /diagnostics/dns`、`WS /diagnostics/logs`、`POST /diagnostics/logs/clear`、`POST /diagnostics/connections/close`、`POST /diagnostics/connections/clear`、`POST /diagnostics/dns/clear-cache`、`POST /diagnostics/crash-report`
  - **流量统计**：`WS /usage`、`GET /usage/breakdown`
  - **备份与同步**：`POST /backup/dav`、`POST /backup/apply`（恢复级存储锁）

### 2.3 反向命令桥契约（内核 → NAPI TSFN → `vpn/ClashVpnAbility`）

全部 6 类命令名称、载荷与超时保持一致：

- UI 经 controller 透传：`profiles/{name}`、`vpn/connect`、`vpn/disconnect`
- 内核主动发起：`vpn/stalled`（TUN 队列停滞，3 s 超时）、`vpn/proxy-health`（主节点异常提醒，带单调序号）、`usage/connection-app`（应用归因查询，750 ms 超时）

### 2.4 TUN 协议栈与 UI 兼容策略

- ArkClash 当前 `shared/VpnNetwork.ets` 与 `core/internal/engine/tun.go:53-55` 暴露 `gvisor` 与 `mips` 两套用户态栈及 Mips 拥塞控制。
- Mahoro 使用单一纯用户态 `tcpip` 栈，但原生支持 `Reno` / `Cubic` / `Bbr` / `BbrV1` 拥塞控制（`mahoro-tun/src/device.rs:212-222`）。
- **兼容策略**：Stage 2–3 过渡期内核侧将 `gvisor`/`mips`/`tcpip` 均映射至 `tcpip` 并始终应用 `CongestionController` 设置（零破坏兼容旧 `runtime.json`）；Stage 4 正式切流后在 UI 网络设置页收敛「协议栈」项，保留拥塞控制、MTU、IPv6 与 DNS 劫持设置。

---

## 3. 上游 Mahoro 改造与 27 个补丁的 1-to-1 映射

### 3.1 现有 27 个补丁逐项处置表

| 现行补丁 / 平台钩子                                                                                                     | 归属                | 处置方式                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| ----------------------------------------------------------------------------------------------------------------------- | ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `go/ohos-arm64.patch`、`go/ohos-amd64.patch`                                                                            | 自动消灭            | Rust `cdylib` 在 OHOS NDK 下默认产出合法动态 TLS，由 `llvm-readelf -r` 持续门禁                                                                                                                                                                                                                                                                                                                                                                                                 |
| `gvisor/fdbased.patch`                                                                                                  | 自动消灭            | `xtun 0.2.1`（`sys/linux/mod.rs:50-51,180-220`）已原生处理 `target_env = "ohos"` `EACCES`，不调 `fstat`/netlink                                                                                                                                                                                                                                                                                                                                                                 |
| `mihomo/tun-fd.patch`                                                                                                   | 自动消灭            | `ark-engine` 在 `AttachTun` 时用 `F_DUPFD_CLOEXEC` 复制 fd 后转交 `OwnedFd` 给 `TunDevice::from_fd`                                                                                                                                                                                                                                                                                                                                                                             |
| `mihomo/provider-hash.patch`                                                                                            | 自动消灭            | Mahoro `ProxyProvider`/`RuleProvider` 已在 `RwLock` + `Mutex` 下串行更新 hash                                                                                                                                                                                                                                                                                                                                                                                                   |
| `mihomo/share-link-privacy.patch`                                                                                       | 自动消灭            | `ark-proxylink` 由 ArkClash 自主实现，绝不向日志输出明文分享链接                                                                                                                                                                                                                                                                                                                                                                                                                |
| `platform/loopback.go`                                                                                                  | 上游小改            | `mahoro-net/src/loopback.rs:112` 在 `embed` 特性下默认关闭 `LoopbackDetector`                                                                                                                                                                                                                                                                                                                                                                                                   |
| `platform/socket.go`                                                                                                    | 上游小改 + 漏洞修复 | 复用 `mahoro_net::dialer::set_socket_protector` 接入 OHOS `OH_NetConn_BindSocket` 缓存实现；**修复 `mahoro-core/src/resource/http.rs:645` 绕过 `Dialer` 直连**并全量审计各协议出站                                                                                                                                                                                                                                                                                              |
| `mihomo/system-dns.patch`                                                                                               | 上游小改            | `mahoro-dns/src/system.rs:20-29,123` 放开 `target_env = "ohos"`，由 `ark-platform` 通过 `OH_NetConn_GetConnectionProperties` 回调刷新                                                                                                                                                                                                                                                                                                                                           |
| `mihomo/tun-health.patch`                                                                                               | 上游新增接口        | `mahoro-tun/src/device.rs` 暴露轻量 `TunHealthCounters`（原子读包计数、连续写失败通知）并支持向 `xtun` 传 `uring = false`；队列非阻塞可读检测在 `ark-engine` 使用独立 dup fd 实现                                                                                                                                                                                                                                                                                               |
| `mihomo/observation.patch`、`usage-open-observer.patch`、`dial-failure.patch`、`rule-test-and-usage.patch`              | 上游新增接口        | ① `ConnectionManager`（`mahoro-core/src/stats.rs`）增无锁 `ArcSwapOption` 观察者（`on_open` / `on_close` / `on_dial_failure`，暴露 `push_to_manager` 与 `Metadata.raw_src_addr`/`raw_dst_addr`）；② `DnsResolver`（`mahoro-dns/src/resolver.rs`）增 `QueryObserver`（记录 initiator、实际命中上游、是否缓存、耗时、错误）；③ `Tunnel` 暴露 `dry_run_match`（返回规则索引、总数、命中类型/载荷与展开出口链）                                                                     |
| `mihomo/inbound-lifecycle.patch`、`forward-lifecycle.patch`、`mixed-listener.patch`                                     | 上游新增接口        | ① 业务监听器支持显式跟踪并同步取消/关闭已 accept 连接；② `Tunnel` 扩展 `ForwardingGeneration` 代次门禁，挂起时能取消并 join 全部活跃连接与未进 tracker 的预拨号；③ Mixed 监听区分绑定错与清理错；④ 全局结构化日志观察者回调（带级别与原始格式字段）                                                                                                                                                                                                                             |
| `mihomo/rule-dial.patch`                                                                                                | 上游增强            | `mahoro-core/src/inner.rs` 暴露带 `CancellationToken` 且绕过业务转发暂停门禁的 `dial_inner_tcp` / `dial_inner_udp`，取消直达底层 DNS 与出站拨号，确保单次探测/下载不复用共享 DoH/DoQ 连接池                                                                                                                                                                                                                                                                                     |
| `mihomo/urltest-cancel.patch`                                                                                           | 上游小改            | `mahoro-outbound` `url_test_delay_expected` 区分主动取消（Future drop / cancel token）与超时/真实失败，主动取消不写入节点健康失败历史                                                                                                                                                                                                                                                                                                                                           |
| `mihomo/health-result.patch`                                                                                            | 上游新增接口        | `ProxyProvider` 后台健康检查完成后发出 `HealthCheckEvent { proxy_id, url, started, alive }`（与手动延迟测试隔离）；代理组暴露 `health_check_url()`                                                                                                                                                                                                                                                                                                                              |
| `mihomo/provider-manage.patch`、`provider-subscription.patch`、`provider-reuse.patch`、`provider-async-init.patch`      | 上游新增接口        | ① 解析节点时可选保留紧凑原始 JSON 字节切片供节点入库；② `ProxyProvider`/`RuleProvider` 暴露 `update_with_changed()`、`replace_from_bytes()`、独立订阅用量更新广播；③ `Tunnel::reload` 支持传入可复用的未变 Domain/IPCIDR `RuleProvider` 表；④ 支持本地缓存优先同步加载 + 远端 HTTP provider 按 DNS 引用优先级在后台异步初始化（并在下次重载/停核时取消上一代任务）                                                                                                              |
| `mihomo/geo-reader.patch`                                                                                               | 上游新增接口        | `GeoRuntime`（`mahoro-core/src/geo_runtime.rs`）暴露候选文件校验与基于 `ArcSwap` 的 MMDB/DAT 原子热替换接口（清空对应 matcher 缓存，不重建 TUN）                                                                                                                                                                                                                                                                                                                                |
| `mihomo/tailscale-login.patch`、`tailscale-mapped-address.patch`、`tailscale/netmon.patch`、`tailscale/login-url.patch` | 上游新增接口        | ① `mahoro-outbound/src/outbound/tailscale.rs` 向上透出 `vendor/geiserx-tailscale` 既有的 `DeviceState` 与 `browse_to_url` 交互登录流，按配置控制端域名与协议规则校验 `AuthURL`/`BrowseToURL` 合法性（防止畸形或越域/非安全协议跳转），并禁止把节点身份与授权链接打进普通日志；② 处理 `DnsMode::Mapping` 下按真实 IP 拨号；③ 为 `vendor/geiserx-ts-runtime` 注入自定义 `LinkMonitor`（接入 OHOS Network Kit 切网回调）与本地地址快照提供者，避免 `get_if_addrs` netlink `EACCES` |

### 3.2 上游 `VOD-Studio/mahoro` 建议拆分的 7 个 PR

为降低评审与回归风险，上游改动拆为 7 个边界清晰、带宿主单测的独立 PR：

1. **PR-1（平台嵌入基础）**：新增平台无关 `embed` Cargo feature（替代硬编码 `all(target_os = "android", feature = "android-cmfa")`）；放开 `mahoro-dns/src/system.rs` 与 `mahoro-net` 对 `target_env = "ohos"` 的支持；修复 `mahoro-core/src/resource/http.rs:645` 绕过 `Dialer` 直连；审计 `easytier` / `wireguard` / `masque` / `doq` / `doh3` 全部出站 socket 均经过 `protect::apply`。
2. **PR-2（TUN 嵌入式安全与健康监测）**：给 `mahoro-tun` 增加 `from_fd_with_options`（支持关闭 `io_uring` 探测，必要时给 `xtun` 提 upstream/patch 选项）以及原子读计数与写失败通知回调。
3. **PR-3（可观测性钩子）**：`ConnectionManager` 增 open/close/dial-failure 观察者、`DnsResolver` 增查询观察者与可选禁用 FakeIPv6 池开关、全局结构化日志观察者、`Tunnel::dry_run_match`。
4. **PR-4（转发代次与监听器所有权）**：`ForwardingGeneration` 取消并回收在途连接与预拨号；监听器关闭同步回收已 accept 连接；Mixed 端口绑定/清理错误分离；`inner` 规则拨号支持取消直达底层且独立于业务转发暂停门禁。
5. **PR-5（Provider 嵌入式管理与性能）**：节点紧凑原始定义缓存、变更标记更新、字节流校验替换、订阅用量独立事件、健康检查独立事件、`urltest` 主动取消不污染健康历史、未变 `rule-provider` 复用与远端 provider 按 DNS 优先级后台异步加载。
6. **PR-6（Geo 原子热换与缓存隔离）**：`GeoRuntime` 候选校验 + `ArcSwap` 热替换接口；支持完全禁用 `redb` `store_selected`（乃至按需以内存模式运行 `CacheStore` 避免移动端多余磁盘写）。
7. **PR-7（Tailscale 移动端支持）**：暴露交互登录状态机与授权 URL，并在返回前执行控制端同源/域名与安全协议校验（对齐 `tailscale/login-url.patch`）；支持 `DnsMode::Mapping` 地址选择；允许外部注入 `ts_netmon::LinkMonitor` 与本地地址快照。

### 3.3 Cargo Feature 裁剪矩阵（移动端体积与安全控制）

| Feature                                                                                                                                               | 策略         | 理由                                                                                                                                                     |
| ----------------------------------------------------------------------------------------------------------------------------------------------------- | ------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `tun-userspace`                                                                                                                                       | **开启**     | 鸿蒙唯一可用纯用户态 TUN 栈                                                                                                                              |
| `embed`（新增）                                                                                                                                       | **开启**     | 启用 socket 保护、系统 DNS 注入、关闭 netlink 回环检测与只读内置 controller                                                                              |
| `proto-wireguard`, `proto-masque`, `proto-openvpn`, `proto-mieru`, `proto-sudoku`, `proto-ssh`, `proto-tailscale`, `proto-easytier`, `proto-zerotier` | **分档评估** | 优先对齐现行 Go 版 ArkClash 已支持协议；Stage 0 实测各 feature 对 ARM64 stripped `libclash.so` 体积与 `protoc` 构建链的影响，确保总包显著低于 70 MB 预算 |
| `proto-faketcp`                                                                                                                                       | **关闭**     | 需 `SOCK_RAW` 与 `iptables`，鸿蒙应用沙箱不可用                                                                                                          |
| `controller-ech`                                                                                                                                      | **关闭**     | 依赖 OpenSSL 4.0 C 库，移动端无必要                                                                                                                      |
| `android-cmfa`（`mahoro-cli`）                                                                                                                        | **不引入**   | 不依赖 `mahoro-cli`，零 `jni`/`crabtables`/`libloading` 依赖                                                                                             |

---

## 4. 分阶段实施路线与 Go/No-Go 门禁

```mermaid
flowchart LR
  S0["Stage 0（1–2 天）<br/>OHOS 最小 PoC 与真机摸底"] --> G0{"Go/No-Go<br/>编译 + TLS + 真机转发"}
  G0 -- 通过 --> S1["Stage 1<br/>Mahoro 上游 7 个 PR 落稳"]
  G0 -- 阻断 --> Abort["止损：记录障碍<br/>暂缓全量迁移"]
  S1 --> S2["Stage 2<br/>ArkClash Rust 控制面 L5→L0 迁移"]
  S2 --> S3["Stage 3<br/>CORE_IMPL 双内核对照与真机底线验收"]
  S3 --> S4["Stage 4<br/>默认切流与退役 Go 工具链"]
```

### Stage 0：鸿蒙最小交叉编译与真机 PoC（硬性 Go/No-Go 门禁）

**目标**：零业务迁移成本，1–2 天内打掉全部未知底层阻塞。

- **交付物**：
  - 临时 PoC crate（不合入 `main`），仅依赖 `mahoro-{core,api,inbound,tun,dns,net,outbound,rules}`，导出极简 `start/attach_tun/stop` 与 `OH_NetConn_BindSocket` 保护回调；
  - 跑通 `aarch64-unknown-linux-ohos` 与 `x86_64-unknown-linux-ohos` 交叉编译，记录全部存在 `target_env = "ohos"` 兼容性问题的第三方 crate 清单（重点排查 `nix`、`netlink-sys`、`getifs`、`redb`、`notify`、`xtun`、`easytier`、`russh`）；
  - 记录不同 Cargo feature 组合下 `libclash.so` stripped 体积（对比 `panic = "unwind"` vs `panic = "abort"` 增量）。
- **必须通过的门禁**：
  1. 双 ABI 产物通过 `llvm-readelf -r` 零静态 TLS 重定位检查；
  2. API 26 x86_64 模拟器通过原生 `dlopen` + 多线程冒烟测试（参考 `scripts/core/smoke.sh`）；
  3. **ARM64 真机实测**：确认 `xtun::Device::from_fd` 不会因 `io_uring_setup` 触发 seccomp `SIGSYS`；接入 `OH_NetConn_BindSocket` 后浏览器访问被墙站点命中代理，持续 10 分钟观察无 TUN/853 递归连接风暴；连续 20 轮连接/断开后 fd 数、线程数与 PSS+SwapPss 回归稳态；采集空闲 RSS、冷启动加载与新连接首字节基线数据。

#### Stage 0 实测结果（2026-12-18，独立临时 PoC，已清理）

- **交叉编译（`rustc 1.100.1` + OHOS API 26 NDK，`aarch64-unknown-linux-ohos` 与 `x86_64-unknown-linux-ohos`）**：`mahoro-{core,api,inbound,tun,dns,net,outbound,rules,common,crypto,tls,transport}` 连同全部 450+ 传递依赖（含 `ring`、`nix 0.31.4`、`netlink-sys 0.9.0`、`getifs 0.8.0`、`socket2 0.6.7`、`redb 5.0.1`、`notify 8.2.2`、`xtun 0.2.1`、`tcpip 0.2.0`、`gotatun`、`boringtun`、`russh 0.66.1`、`easytier-core/proto`、`geiserx-tailscale`）**零源码修改一次编过**。
- **体积与 `panic = "unwind"` 实测矩阵（`lto = "fat"` + `strip = "symbols"`）**：
  - ARM64 `default`（`tun-userspace` + WireGuard/MASQUE/OpenVPN）：`abort` **20.02 MiB**（gzip 9.76 MiB） / `unwind` **23.36 MiB**（gzip 11.40 MiB，增量仅 +3.34 MiB）；
  - ARM64 `full-vpn`（叠加 EasyTier/Tailscale/ZeroTier/Mieru/Sudoku/SSH）：`abort` **32.64 MiB**（gzip 15.29 MiB） / `unwind` **39.27 MiB**（gzip 18.49 MiB，对比现行 Go ARM64 `62.96 MiB` 缩小 **37.6%**）；
  - x86_64 `full-vpn`（`unwind`）：**43.96 MiB**（gzip 19.56 MiB，对比现行 Go x86_64 `67.68 MiB` 缩小 **35.0%**）。
- **ELF / TLS / 依赖库门禁**：双 ABI 全部产物 `llvm-readelf -r` **零** `R_AARCH64_TLS_TPREL` 与 `R_X86_64_TPOFF*`/`GOTTPOFF`；`SONAME` 为 `libclash.so`。
- **新发现的鸿蒙平台坑（`libohhidebug.so` 懒加载）**：直接链接 `-lohhidebug` 会引入 `DT_NEEDED: libohhidebug.so` → `libruntime.z.so` → `libark_jsruntime.so`，导致在裸 `hdc shell` 下 `dlopen("libclash.so")` 失败（对现行 Go `entry/libs/x86_64/libclash.so` 同样复现）。改为运行期 `dlopen("libohhidebug.so", RTLD_LAZY)` 后，`DT_NEEDED` 仅剩 `libnet_connection.so`、`libtime_service_ndk.so`、`libc.so` 三项，裸 `hdc shell` 冒烟零配置直过，且应用进程内仍可获取真实 PSS+SwapPss。
- **API 26 x86_64 模拟器（`ArkClash_Pura90`，HarmonyOS 7.0.0.107，Linux 5.10.210）原生实测**：
  - 逐字运行 `scripts/core/smoke.c`（4 加载前线程 + 16 加载后线程、42,002 次 C API 调用）：**PASS，`25.053 ms`**（对比 Go 1.27.4 记录 `55.871 ms`）；
  - `dlopen(..., RTLD_NOW)` 耗时 `3.71–28.19 ms`（0 新增线程、0 新增 fd）；`ArkClashStart` 装配 Tokio + `Tunnel` + `mahoro_api::Controller::with_embed_mode(true)` 并合并 `/arkclash/status`（通过 401/200/405 路由校验）耗时 `28.37 ms`，常驻 `VmRSS = 21.0 MiB`、`Threads = 3`；
  - `panic = "unwind"` + `catch_unwind` 跨 `extern "C"` 实测通过（`PANIC_UNWIND_CHECK: caught_unwind_ok`，不触发 `SIGABRT`）；
  - 连续 5 轮 `ArkClashStart`/`ArkClashStop` 后重启耗时 `0.75–1.59 ms`，线程数与 fd 数完整回落基线（`Threads: 1→3→1`、`FDs: 9→12→9`，零泄漏）；
  - `io_uring_setup` 系统调用在模拟器返回 `ENOSYS (38)`，未触发 `SIGSYS`。
- **Stage 0 剩余未覆盖项（需真机）**：无连接 ARM64 手机，且裸 `hdc shell` 无 `GET_NETWORK_INFO` 权限与系统 VPN TUN fd（`OH_NetConn_GetDefaultNet` 返 `2100208`、绑定监听端口返 `EACCES`），因此 ARM64 鸿蒙内核 `io_uring` 探测、真机 `OH_NetConn_BindSocket`、外部应用 TUN 转发与 20 轮 VPN 连断待签入应用后在 ARM64 真机补齐。

### Stage 1：上游 `VOD-Studio/mahoro` 嵌入式接口落稳与 Submodule 接入

**目标**：合入第 3.2 节的 7 个上游 PR，所有新增钩子均带宿主单测与并发/取消测试，并在 ArkClash 侧以 Git Submodule + 不可变 tag 固化依赖（不在 ArkClash 仓库内再维护补丁集）。

- **上游分支与 Tag 锁定策略（已确定）**：
  - **来源分支**：全部 7 个 PR 经短期特性分支（如 `feat/embed-hooks`）合入 `VOD-Studio/mahoro` 的 `main` 分支，不维护长期分叉分支。
  - **引入方式**：在 ArkClash 根目录添加 Git Submodule `third_party/mahoro`；`core/rust/Cargo.toml` 通过相对 `path` 引用 `third_party/mahoro/crates/mahoro-*` 与 `third_party/mahoro/vendor/*` 的 20 个 `[patch]`（规避 Cargo 忽略依赖库 `[patch]` 的限制），配合入库 `Cargo.lock` 与 `--locked` 构建。
  - **Tag 命名约定**：同一 Mihomo 基线下的嵌入接口迭代或紧急修补，在 `mahoro` 的 `main` 上打**非 `v*` 前缀的不可变 tag**，格式为 `embed/v<mihomo版本>-<递增序号>`（如 `embed/v1.19.35-1`），既遵守 `mahoro` ADR-011 不单独涨基线版本号，又避免触发 `mahoro/.github/workflows/release.yml` 对 `v*` tag 的全平台公开发版流水线；后续遇到无需附加修补的正式基线版本时，也可直接切到 `v<mihomo版本>` 正式 tag。
  - **升级流程**：`git -C third_party/mahoro fetch --tags && git -C third_party/mahoro checkout <tag>` → 刷新 `core/rust/Cargo.lock` → 跑宿主回归与双 ABI 构建 → 单独提交 gitlink 与 lockfile 变更。
- **门禁**：`mahoro` 工作区 `cargo test --workspace` 全绿 + OHOS 双 ABI `cargo check` 全绿 + 零绕过 `SocketProtector` 的出站路径审计记录。

#### PR-1 / PR-2 的出站与 fd 边界

| 当前库入口 | 物理出站路径 |
| --- | --- |
| 资源预下载、重定向、DNS bootstrap | 无 `Tunnel` 时域名经 `lookup_system_host`，TCP 经 `Dialer`；已有 `Tunnel` 时沿用内部规则拨号。 |
| `system://`、UDP、TCP、DoT、DoH、DoQ、DoH3、DHCP | 普通 DNS 经 `Dialer`，QUIC 直接端点用 `bind_udp_for`，路由端点使用隧道数据报。DHCP 在 bind 前单独保护。 |
| EasyTier、WireGuard/Amnezia、MASQUE、OpenVPN、Mieru、KCP | 宿主适配器经 `Dialer`、已保护的 QUIC socket 或委托代理；协议栈内的虚拟 IP 包不是物理 socket。FakeTCP 的握手与 RAW 各保护一次。 |
| ZeroTier、Tailscale | ZeroTier 的独立 `NetDialer` 由 Mahoro underlay 替换；Tailscale 注入 TCP/UDP，重绑复用 binder，Tailnet Lock 的引导和后台 RPC 共用设备拨号配置。 |

该范围不含独立调用 vendor、未启用的端口映射或出口转发。FakeTCP 的特权 RAW fd、Tailscale 实际联网和 OHOS 真机出站仍需专项验证；Tailscale 的实验性运行门禁不因编译了 feature 而解除。`TunListener::start_from_fd_with_options` 使用宿主提供的单队列副本；本地队列收发、写故障与回收测试不能替代真机 VPN 验收。

#### PR-3 的观测边界

- `embed` 下按 `ConnectionManager` 注册连接观察者。先订阅再读存量快照；关闭通知按连接 ID 去重，用最终累计字节收尾。只将 `push_to_manager` 的业务连接计入总量，TCP/UDP 重试耗尽才上报一次最终失败，取消不算失败。
- `DnsResolver` 按逻辑问题报告发起方、原问题与应答、实际胜出的上游、缓存命中、起始时间、耗时与错误类别。关掉 FakeIPv6 只让合成 AAAA 返回空的 NOERROR，不禁真实 IPv6、不丢已有映射。
- `set_log_observer` 按级别接收模板与格式化正文，不再从 controller 转发队列重复采集。观察者同步执行，只在回调内借用数据；替换或注销会等正在执行的旧回调退出，不在回调内注销。日志与连接原文只供沙箱内诊断使用。
- `Tunnel::dry_run_match` 复用路由决策，返回实际规则位置、组到叶子的链路和解析结果；允许规则所需的 DNS 查询，不发业务连接、不改命中与未命中统计。ArkClash 的有界历史、诊断推送与控制面仍属 Stage 2。

#### PR-4 的转发与监听器所有权

- 嵌入模式在 accept 后、UDP 排队前用 `Tunnel::admit_forwarding` 取得代次凭据。`suspend_forwarding()` 同步关闭准入并发出取消；在不持有转发所需锁的情况下 `pause.wait().await`，再替换配置或释放资源。最后一个暂停凭据释放才恢复，旧代次任务不能借恢复重新进入。
- HTTP、SOCKS 和 Mixed 监听器先 `bind`，再 `start()`，由宿主持有句柄并 `close().await`。Mixed 的 TCP、UDP 绑定失败与运行、清理失败分开处理；仅端口绑定失败可作为端口冲突处理。监听器关闭不应影响同一 Tunnel 的其他入口。
- `inner::dial_inner_tcp` / `dial_inner_udp` 按规则或指定出口拨号，独立于业务转发开关。连接阶段由调用方的 `CancellationToken` 控制；取消返回 `Interrupted`，不复用业务的在途 DNS 或加密 DNS 连接池。成功后流或数据报套接字由调用方持有，结束请求时释放。

#### PR-5 的 Provider 管理

- `embed` 下从 `ProxyAdapter::raw_definition()` 借用覆盖生效后的节点 JSON，可能含凭据，仅用于沙箱内入库。内建出口和策略组没有原始定义。`update_with_changed` / `replace_from_bytes` 的布尔值表示内容变化，更新时间和订阅用量不计入。字节替换只支持文件和 HTTP 来源，校验通过后才原子换文件、发布快照。
- 用量用 `subscription_updates()` 订阅后重读 `snapshot()`，缓存按请求来源隔离。自动探测用 `subscribe_health_checks()`，按节点实例、URL 和探测开始时间判定结果是否过期；接收方落后可检测丢失。手动测速不发自动事件，`url_test_delay_expected_cancellable` 主动取消不计失败。
- `reload_validated_config_at` 构建候选不打断活动代次，同目录、同名、定义未变且已加载非空文件的 Domain/IPCIDR 集合可复用。选定候选后才调用 `initialize_providers()`：先回收上一代，再读取本地文件与包；缺失或过期的 HTTP 缓存在后台更新，先代理后规则，规则优先 DNS、再按路由引用顺序，最多八路。停核调用 `shutdown_providers().await`，宿主另行取消自己发起的手动操作。

#### PR-6 的 Geo 热替换与缓存隔离

- `Tunnel::geo_runtime()` 取得本代运行时；`prepare_update` 接受最多 64 MiB 的四类数据库，在后台暂存并校验。候选持有同目录同资源的更新锁，取消时直接丢弃，不跨配置锁等下一次准备。提交前重新从当前隧道取得运行时并调用 `install`；旧代候选或重命名失败不发布。已开始的查询继续持有旧读者，后续查询使用新 MMDB 或对应 DAT 的新匹配器缓存。
- 宿主用 `CacheStore::open_without_selections` 保留其他磁盘缓存，或用 `CacheStore::in_memory` 完全不落盘。两种模式都不读写全局选择，配置中的 `profile.store-selected` 和热重载不能重新启用它。每份配置的节点选择由 ArkClash 恢复，恢复完成后才开放转发。

#### PR-7 的 Tailscale 登录与物理网络

- `ProxyAdapter::watch_tailscale_login` 订阅当前状态和后续授权通知；`tailscale_login` 最多等待 8 秒，返回 `Pending` 不取消注册。登录与拨号共用设备。仅在用户发起授权时交付 `Authorize` 链接，不记录链接或节点身份。官方控制端只允许 HTTPS 的 `tailscale.com` 及其子域；自定义控制端要求协议、主机和有效端口一致。
- `DnsMode::Mapping` 下 TCP 和 UDP 使用原始目标 IP，不让旧域名将流量送到另一台同伴。其他模式保留按名称解析的行为。
- `set_tailscale_network_provider` 为每台新设备提供独立的 `LinkMonitor` 和物理地址快照。OHOS 缺少工厂或监听启动失败时拒绝启动，快照为空或读取失败时不回退到系统网卡枚举。`TS_RS_EXPERIMENT` 仍须显式启用；Network Kit 监听实现与登录路由属于 Stage 2。

### Stage 2：ArkClash Rust 控制面自底向上构建（L5 → L0）

**目标**：在 `core/rust/` 完整构建第 1.2 节的 16 个分层 crate，保持对外 C ABI、HTTP/WS 与文件契约 100% 兼容。建议按 4 个独立可验收里程碑提交：

1. **M2.1（L5 基础与平台层）**：
   - 从 `arkstore` 抽离 `ark-backup-core`（保证 `arkstore` 既有测试与 8 MB 体积上限不变）；
   - 实现 `ark-script`（QuickJS C 桥）、`ark-ctrl`、`ark-proxylink`、`ark-ruleset`、`ark-ruletunnel`、`ark-platform`（OHOS `net_connection`/`hidebug`/`hilog`/Tailscale `LinkMonitor`）；
   - 将 `core/internal/testdata/contracts.json` 接入 Rust 契约测试。
2. **M2.2（L3 配置域与 L4 子系统）**：
   - 实现 `ark-config`（`ApplyOverrides`、全局 DNS、附加规则、规则集、只读预览、正则校验）；
   - 依次实现 `ark-geo`、`ark-providers`、`ark-probe`、`ark-subfetch`、`ark-diagnostics`、`ark-usage`；
   - 每个子系统对齐对应 Go 测试用例（含竞态/取消/溢出/背压边界）。
3. **M2.3（L2 核心引擎 `ark-engine`）**：
   - 实现 `Engine` 单一状态机、无 TUN 预热、`ReloadTx` 事务回滚、代理身份表、幂等选节点、`profiles/<id>.selected.json` 读写、8 槽可取消延迟测试、外置面板控制器、`AttachTun`/`DetachTun` + 队列停滞监测、主节点健康异常提醒、Tailscale 登录与 `WithPortableMutation` 跨进程文件锁。
4. **M2.4（L1 控制面 `ark-api` 与 L0 动态库 `arkclash-core`）**：
   - 在 `axum::Router` 上完整挂载 35+ `/arkclash/*` 路由，对接 `mahoro-api`；
   - 实现 16 个 `ArkClash*` 符号、`panic = "unwind"` + `catch_unwind` + `logs/core-crash.txt` 崩溃落盘。

### Stage 3：双内核并行切换、全量契约与真机底线验收

**目标**：不移除 Go 代码，在 `Makefile` 与 `scripts/core/build.sh` 引入 `CORE_IMPL ?= go`（可选 `mahoro`），让同一套 ArkTS UI、NAPI 桥、宿主契约测试与真机基准脚本同时验证两个内核：

- **构建与检查**：
  - `CORE_IMPL=mahoro make core` 与 `CORE_IMPL=mahoro make core ABI=x86_64` 产出 `libclash.so` 通过 `llvm-readelf -r` 与导出符号全量比对（与 Go 版 16 个 `ArkClash*` 符号完全一致）；
  - `CORE_IMPL=mahoro make hap` 通过 `scripts/ci/check-hap.py` 清单与体积门禁；
  - `make test` 中 ArkTS 契约测试、Rust workspace 测试与 Linux TUN fd 生命周期测试全绿。
- **真机功能与四项产品底线对照**：
  - 按第 6 节真机验收矩阵完成全部功能与异常恢复验收；
  - 同一真机、同一订阅下输出 Go vs Mahoro 四项底线对比数据，并补齐 8 小时待机耗电与 24 小时稳定性实测记录。

### Stage 4：默认切换与 Go 内核退役

**前提**：Stage 3 全部功能与四项产品底线均通过真机验收且在 beta 版本稳定运行。

- 将 `CORE_IMPL` 默认值切为 `mahoro`，随后在独立提交中移除：
  - `core/go.mod`、`core/cmd/`、`core/internal/`（保留或迁移 `testdata/contracts.json` 与 QuickJS C 源码）；
  - `scripts/core/prepare-deps.sh`、`scripts/core/patches/`、`.go-version`、Go 工具链构建与 `check-core-arch` Go 门禁；
  - `core/rust/*-rs` 过渡目录与 `audit.jsonl`；
- 同步更新：
  - `docs/architecture.md`、`docs/agents/platform-pitfalls.md`、`docs/ci.md`、`docs/agents/fork-setup.md`；
  - [ADR-0061](../adr/0061-mahoro-rust-core.md) 状态改为「已采纳」，并按关系清单将旧 Go ADR 状态改为「已被 0061 取代」；
  - 重新生成 `oss-licenses.json`（`make about-data`），补齐 Rust 侧新增直接依赖的开源许可登记；
  - 收敛 UI 网络页中的 `gvisor`/`mips` 协议栈选择（兼容旧偏好字段自动迁移）。

---

## 5. 构建、测试、静态门禁与 CI 适配计划

| 现有脚本 / 门禁                                   | 适配方式                                                                                                                                                                                                                                                                                                                                                                                                                              |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Makefile`                                        | 增加 `CORE_IMPL ?= go`（Stage 3）并在 Stage 4 切默认；`make core`、`make core-smoke`、`make lint`、`make test` 入口名与调用方式保持不变。                                                                                                                                                                                                                                                                                             |
| `scripts/core/build.sh`                           | `CORE_IMPL=mahoro` 分支直接复用已有的 OHOS NDK `CARGO_TARGET_<TRIPLE>_LINKER` + `CC`/`AR` 配置，附加 `-C link-arg=-Wl,-soname,libclash.so` 编译 `arkclash-core` 与 `arkstore`，两者统一经过 `llvm-readelf -r` 静态 TLS 重定位校验。                                                                                                                                                                                                   |
| `scripts/lint.sh`                                 | `lint_rust` 扩展至整个 `core/rust/Cargo.toml` workspace（`cargo fmt --check`、`cargo clippy --all-targets -- -D warnings`）；新增 `scripts/ci/check-rust-core-arch.py`（或 Rust 检查工具）校验：① workspace DAG 无环且不越层依赖；② `#[unsafe(no_mangle)]` 仅限 `arkclash-core`、`arkstore` 与必要平台回调；③ `ark-platform` 之外禁止直接链接 OHOS 系统库；④ 全 workspace `unsafe` 须带 `// SAFETY:` 注释且 `ark-engine` 锁访问收口。 |
| `scripts/test.sh` & `scripts/tests/core.test.mjs` | `make test TESTS=core` 覆盖全部 `ark-*` crate 宿主测试、`contracts.json` 跨语言契约用例，以及 Linux 下的外部 TUN fd 复制/关闭回滚/队列停滞测试（沿用 `CORE_LINUX_FD=1`）。                                                                                                                                                                                                                                                            |
| `scripts/ci/check-hap.py`                         | 保持 `libclash.so` ≤ 70 MB、`libarkstore_impl.so` ≤ 8 MB、HAP ≤ 105 MB 红线；Stage 4 按实测体积极限下调 `libclash.so` 预算。                                                                                                                                                                                                                                                                                                          |
| `.github/workflows/`                              | CI 的 `actions/checkout` 开启 `submodules: true`（拉取 `third_party/mahoro`）；构建节点预装匹配 `rust-toolchain.toml` 的 Rust 工具链、`aarch64-unknown-linux-ohos`/`x86_64-unknown-linux-ohos` target 与 `protoc`（若启用 `proto-easytier`）；同时补齐 `cargo-audit` / `cargo-deny` 替代 `govulncheck` 作为 `make lint CHECKS=vuln`。                                                                                                 |

---

## 6. 风险登记表、回退策略与真机验收矩阵

### 6.1 风险登记表

| 风险                                                              | 概率  | 影响  | 提前探测手段                                           | 缓解与回退策略                                                                                                                                                                      |
| ----------------------------------------------------------------- | ----- | ----- | ------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `xtun` 的 `io_uring_setup` 探测在鸿蒙内核触发 `SIGSYS`            | 中    | 致命  | Stage 0 真机 `AttachTun` 实测                          | 在 `xtun` / `mahoro-tun` 暴露 `uring = false` 构造选项，鸿蒙目标默认关闭 `io_uring`                                                                                                 |
| 部分 Rust crate 不兼容 `target_env = "ohos"`（`libc`/ioctl 差异） | 高    | 中–高 | Stage 0 首次双 ABI `cargo build`                       | 优先通过关闭非必要 feature 规避（如 `mahoro-cli`/`crabtables`）；必要时向对应 crate 或 `mahoro` workspace 补最小 `[patch]`                                                          |
| 出站路径遗漏 `SocketProtector` 导致 TUN 递归风暴                  | 中    | 致命  | 代码审计 + 真机 10 分钟抓连接/RSS + 阻断未保护回归测试 | Stage 1 强制修复 `resource/http.rs:645` 并审查全协议 socket 创建；保持 `OH_NetConn_BindSocket` fail-closed                                                                          |
| `panic = "unwind"` 导致 `libclash.so` 体积显著膨胀                | 中    | 中    | Stage 0 实测对比 `unwind` vs `abort` 体积              | 结合分层 `opt-level`（热路径 `3`、控制面 `z`）、`lto = "fat"` 与按需裁剪重型协议；若仍逼近 70 MB，评估自定义信号/abort 钩子方案                                                     |
| `mahoro` 在真实复杂机场订阅、长尾协议或弱网 24h 驻留存在行为差异  | 中    | 高    | Stage 3 真实订阅集对照 + 24h 持续运行                  | 过渡期保留 `CORE_IMPL=go` 随时回退；发现任何协议/规则偏差均按 `mahoro` ADR-002 补差分回归用例                                                                                       |
| Tokio 多线程运行时在手机熄屏待机场景耗电高于预期                  | 低–中 | 高    | Stage 3 同机 8 小时代理待机耗电对比                    | 限制 Tokio worker 线程数、避免无订阅时的周期 timer（延续推送制与无可见订阅不采样原则）、排查空闲唤醒                                                                                |
| `mahoro` 与 ArkClash 跨仓库版本耦合导致升级摩擦                   | 中    | 中    | Stage 1 接口评审                                       | 通过 `third_party/mahoro` Submodule 锁定不可变 `embed/v<mihomo>-<N>`（或正式 `v<mihomo>`）tag + `--locked` 构建，把 ArkClash 需要的钩子抽象成稳定通用嵌入式 Trait，避免散落私有耦合 |

### 6.2 回退触发条件

出现以下任一情况即暂停切流并保持 Go 内核作为默认发布实现：

1. Stage 0 出现无法在合理成本内解决的 OHOS NDK/musl/seccomp 底层死结；
2. Stage 3 真机四项产品底线中任意一项（冷启动、新连接延迟、8 小时待机耗电、24 小时稳定性）明显劣于现行 Go 内核且调优后仍未达标；
3. `libclash.so` 体积超过 70 MB 预算或出现无法闭环的高危内存/fd 泄漏。

### 6.3 Stage 3 真机验收矩阵（ARM64 真机，API 26+）

| 验收维度             | 验收项与通过标准                                                                                                                                                                                                                                                                                                                                                                                            |
| -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **静态与加载**       | `llvm-readelf -r libclash.so` 零 `R_AARCH64_TLS_TPREL`；16 个 `ArkClash*` 导出符号与 `core/arkclash.h` 一致；UI 进程 `maps` 不含 `libclash.so`                                                                                                                                                                                                                                                              |
| **核心转发链路**     | 首次授权预热（无 TUN）→ 点击连接 → 浏览器打开被墙 HTTPS 站点命中代理节点；TCP / UDP / QUIC / FakeIP / Sniffer 均正常                                                                                                                                                                                                                                                                                        |
| **鸿蒙平台陷阱复验** | 持续转发 10 分钟无 TUN/853 连接风暴；Wi-Fi ↔ 蜂窝切换后物理网络绑定与 `system://` DNS 自动刷新；连续 20 轮连接/断开与配置热切换后 fd、线程、PSS+SwapPss 回归稳态                                                                                                                                                                                                                                            |
| **控制面全功能**     | 35+ `/arkclash/*` 路由全覆盖：订阅更新/age 解密/分享链接转换、热切换（含未变 `rule-provider` 复用与远端异步加载）、QuickJS 覆写脚本与附加规则、节点入库与筛选正则、Provider 更新/替换/用量展示、Geo 原子热换、连接/DNS/日志诊断流与脱敏开关、小时流量与应用归因、节点健康异常提醒、TUN 停滞检测恢复、Tailscale 交互登录与切网、外置面板 `127.0.0.1:9090`、WebDAV 与原子恢复、崩溃落盘 `logs/core-crash.txt` |
| **产品底线同机基准** | 同一真机、同一订阅、同一节点对照 Go vs Mahoro：① 冷启动到可操作 < 500 ms；② 新连接建立延迟（p50/p95）；③ 开代理待机 8 小时耗电；④ 24 小时内核 `bootId` 不变且无 OOM/SwapFull 退出                                                                                                                                                                                                                           |
