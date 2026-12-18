# CI/CD

任务使用 GitHub 托管的 Ubuntu runner。应用构建与静态检查通过 `Makefile` 运行，官网流水线使用 `website/package.json` 中与本地 Makefile 对应的 Bun 脚本。设计取舍见 [ADR-0006](adr/0006-layered-ci.md) 与 [ADR-0052](adr/0052-streamlined-cicd-and-release-notes.md)。

## 脚本目录

CI 和本机都只经 `Makefile` 进入 `scripts/`。脚本按领域组织：一个领域的入口和它的材料放在同一个子目录。顶层只留跨领域的入口（`build-hap.sh`、`device.sh`、`lint.sh`、`test.sh`）和共用的 `env.sh`、`check-arch.py`。`make lint CHECKS=arch` 按这份名单拒绝顶层的其他文件，并检查 Makefile 引用的脚本都存在。

| 目录 | 入口（make 目标） | 放什么 |
|---|---|---|
| `scripts/core/` | `build.sh`（`core`）、`rust.sh`（`mahoro-check`、`mahoro-smoke`）、`smoke.sh`（`core-smoke`） | 内核构建材料：`prepare-deps.sh` 准备补丁依赖、临时 `go.mod` 与 QuickJS；`rust.sh` 统一 Rust 工作区入口；`smoke.sh` 在设备运行动态库冒烟或 Mahoro 嵌入测试 |
| `scripts/core/patches/<模块>/` | — | Go 工具链（`go/ohos-<arch>.patch`）与 gVisor、mihomo、tailscale 的补丁。依赖补丁按同目录 `series` 的顺序应用，没登记的补丁会让准备失败 |
| `scripts/geodata/` | `fetch.sh`（`geodata`）、`update.sh`（`geodata-update`） | 按 `geodata.lock` 下载内置 Geo 数据；每周镜像上游并重写锁文件 |
| `scripts/tests/` | 由 `test.sh` 调用 | 宿主用例 `<名字>.test.mjs`，`TESTS=<名字>` 选择；`mihomo/` 下按包路径镜像的白盒测试，运行时叠加到打过补丁的 mihomo 副本 |
| `scripts/bench/` | `run.sh`（`bench`） | 基准实现与设备端辅助程序 |
| `scripts/script-editor/` | 由 `build-hap.sh` 调用 | 离线脚本编辑器源码与 `build.sh`，构建进 rawfile |
| `scripts/tools/` | `gen-about-data.mjs`（`about-data`）、`gen-replay-audio.py` | 关于页贡献者与开源组件清单生成脚本（发版构建时自动执行）及贡献回顾音频生成脚本 |
| `scripts/ci/` | 由 workflow / action 调用 | 只在 GitHub Actions 里用的脚本（`changes.py`、`format-release-notes.py`、`notify-telegram.py`、`ohpm-install.sh`、`publish-release.sh`、`check-hap.py`、`check-commits.py` 等）与 Go 架构门禁 |

新增 Makefile 目标时，属于某个领域就把入口放进该领域目录；确实跨领域才放顶层，并同时更新 `lint.sh` 里的名单。新增补丁时把文件放进对应模块目录并登记到 `series`。

## Mahoro 嵌入验证

先按[首次准备](agents/fork-setup.md)初始化 `third_party/mahoro` 并安装 Rust 目标和 `protoc`。内核测试和构建任务检出锁定的子模块提交。升级子模块时，须同步其工作区根清单的 `[patch]` 到 `core/rust/Cargo.toml`，再刷新 `core/rust/Cargo.lock`。常规构建、测试与 Clippy 均用 `--locked`。

- `make test TESTS=rust`：只跑 Rust 宿主回归，包括共享契约、备份、脚本限额、分享链接与规则集差分、控制面背压、规则拨号、平台监听和 Mahoro 嵌入；`make test TESTS=core` 包含这些用例。
- `make lint CHECKS=rust`：检查格式、工作区依赖方向、原生符号与 OHOS 系统库边界，再执行 Clippy。Rust 脚本库用 `prepare-quickjs.sh` 校验并缓存与 Go 相同的 QuickJS 源码；单独编译 `arkstore` 不需要它。
- `make mahoro-check`：交叉编译并链接 ARM64 嵌入测试；`ABI=x86_64` 选择模拟器。CI 在内核检查时构建 ARM64 版本。
- `make mahoro-smoke ABI=x86_64`：编译后通过 hdc 在匹配架构的设备运行测试，可传 `HDC_TARGET`。测试用本地 `SOCK_SEQPACKET` 队列驱动真实用户态栈，检查 ICMP 收发与 fd 释放；用内建 REJECT、REJECT-DROP 和 FakeIP 验证连接生命周期、DNS 观察、FakeIPv6 开关、规则试匹配、暂停回收已退出统计的 TCP 任务与内部规则拨号取消。Provider 用临时目录离线检查节点定义、文件替换、主动取消测速和热重载复用；不请求订阅站点。无网络权限的 shell 可验证 Network Kit 拒绝出站与 DNS 查询，不能证明物理网络绑定或系统 VPN 转发成功。

这两个 Mahoro 目标均不写 `entry/libs/`。`make core-smoke` 仍验证应用所用的 Go 动态库。

## 流水线（4 个 Workflow + 4 个 Composite Actions）

仓库内只保留 4 个顶层 workflow，避免 Actions 侧边栏冗长与单次 PR 推送刷出多条运行记录（GitHub 托管的 `Dependabot Updates` 与 `Dependency Graph` 属于内置动态项）。内核编译与未签名 HAP 打包下沉为 `.github/actions/build-core` 与 `.github/actions/build-hap` 供多条流水线复用。

| workflow | 什么时候跑 | 做什么 |
|---|---|---|
| `ci.yml`（`CI`） | PR（`opened` / `reopened` / `synchronize`，不监听 `edited`）、推送到 `main` / `release/**`、机器人手动触发 | 细粒度分层检查、内核宿主测试、同机免 artifact 倒手的内核与未签名 HAP 构建及官网预检，最后由「CI 通过」汇总 |
| `release.yml`（`Release`） | 默认手动触发（`workflow_dispatch`）；合并发版 PR 改动 `.release-please-manifest.json` 时自动触发构建；点击 Publish release 公开 `v*` 版本后触发 Telegram 通知 | `action=prepare` 维护正式发版 PR 并触发 CI，`action=prerelease` 从候选分支生成预发布草稿；两条路径共用干净构建、双层更新说明、校验和及来源证明，公开后可推送 Telegram 通知 |
| `pages.yml`（`Pages`） | 合并到 `main`（命中官网/文档路径）、手动触发 | 缓存 Bun 依赖，同步文档、执行 `astro check`、构建并部署到 GitHub Pages |
| `maintenance.yml`（`Maintenance`） | 每周一 10:00（北京时间），可手动 | 镜像 Geo 数据开 PR、CodeQL 扫描 Go、依赖漏洞报告（`continue-on-error`）、全无缓存（`fresh-tools` + `fresh-build`）完整构建；核心任务失败时开 issue |

### ci.yml 的分层

```
变更范围 ─┬─ 快速检查（含提交规范、ci.test.mjs、PR 标题提示）─┐
          ├─ 内核宿主测试（core=true）────────────────────────┤
          ├─ 构建与检查 HAP（内部 PR/main 单机直通，免倒手）──┼─ CI 通过
          ├─ 内核（无 CLT：外部 fork 或未配工具链时）─────────┤
          ├─ 官网校验（非 push 且 website=true，含 Bun 缓存）─┤
          └─ 依赖漏洞（不计入汇总，deps=true）                │
```

| 任务 | 内容 | 跳过条件 |
|---|---|---|
| 变更范围 | `scripts/ci/changes.py` 输出 `core` / `ui` / `build` / `website` / `deps` | — |
| 快速检查 | `shellcheck`、`actionlint`、`zizmor`、ArkTS 分层规则、`ci.test.mjs`；PR 另查提交信息格式，并对不符合规范的 PR 标题发出非阻断 warning | — |
| 内核宿主测试 | `make test TESTS=core`（全量宿主回归、mihomo 白盒回归与 Linux TUN fd 回归）与 `CORE_RACE=1` 竞态回归 | `core=false`（纯 UI、文档或发版提交） |
| 构建与检查 HAP | 单机连续执行 `build-core`（缓存 `.so`、`.toolchain` 补丁 Go/QuickJS 与 `~/.cache/go-build`）+ `build-hap`（缓存 Geo、`ohpm` 精确命中跳过联网、`script-editor` 产物、`hvigor`/`entry/.cxx`；`codelinter`；`ui=true` 跑 14 个宿主单测；打包 `default` 与 `tablet-pc` **未签名** HAP 并校验体积），省去 73 MB artifact 倒手 | `build=false`、未配置工具链仓库，或 PR 来自外部 fork |
| 内核（无 CLT） | 仅使用公开 OpenHarmony NDK 执行 `build-core` 并上传 `libclash` artifact，不接触私有 secret | `build=false`，或已由「构建与检查 HAP」覆盖 |
| 官网校验 | 缓存 `~/.bun/install/cache`，执行 `bun install --frozen-lockfile`、`bun run check`、`bun run build` | `main` 上的 `push` 事件（由 `pages.yml` 部署）或 `website=false` |
| 依赖漏洞 | `govulncheck`（`continue-on-error: true`），只报告代码真正调用到的漏洞 | 非 PR 或 `deps=false` |
| CI 通过 | 汇总以上（依赖漏洞除外）：有失败或取消就失败，跳过不算失败 | — |

- **合并规则只要求「CI 通过」**。以后增减任务只改 `ci.yml` 里它的 `needs`，不用改仓库设置。
- **不监听 PR `edited`**：修改 PR 正文或标题不会重复触发运行。
- **依赖漏洞暂不计入**：现有依赖还有已知漏洞（见 `#8`），修完后去掉 `continue-on-error` 并把 `vuln` 加进「CI 通过」的 `needs`。
- **发版提交去重**：`changes.py` 同时识别 merge commit 与 squash 合并的发版提交（`chore(main): release x.y.z`），避免与 `release.yml` 重复构建。
- **PR 上新的推送会取消旧的运行**；`main` 上每个提交按 `before..head` 增量检查并完整跑完。
- **CI 不再产出 `debug-signed.hap`**：CI 与 Release 均只产出未签名 HAP；本机 `make hap` / `make run` 仍继续读取本机未提交的 `build-profile.json5` 自动签名。

### 机器人 PR

发版 PR 和 Geo 数据 PR 用 `GITHUB_TOKEN` 创建。GitHub 只会为它们生成一个停在「需要批准」的 `pull_request` 运行，不会自己跑。所以由创建它们的 workflow 用 `workflow_dispatch` 手动触发 `ci.yml`（`scripts/ci/dispatch-bot-ci.sh`），「CI 通过」照样挂在 PR 的最新提交上，满足合并规则，不需要个人 token。那个等待批准的运行和它重复，脚本会顺手删掉。

如果机器人 PR 上看不到「CI 通过」，在 Actions 里对它的分支手动运行一次 `CI`。看到「需要批准」的运行不用点，直接删掉即可。

## 合并规则与仓库设置

仓库是公开的，`main` 用 ruleset「main 保护」：

- 只能通过 PR 合并，merge commit、squash、rebase 都可以，怎么选见 `docs/agents/git.md`「合并」。squash 合并的提交只用 PR 标题、正文为空，发版说明里不会重复。
- 评审意见全部处理（resolve）后才能合并。
- 必须通过「CI 通过」。
- 禁止强推和删除。仓库管理员可以在合并 PR 时绕过，用于紧急情况。

发版 tag（`v*`）用 ruleset「发版 tag 保护」：不能删除，也不能移动。

其他设置：外部贡献者的 PR 首次运行 CI 需要维护者批准；合并后自动删除分支；开启了 Dependabot 告警、secret 扫描和推送拦截、私密漏洞报告。

## Geo 数据

上游 meta-rules-dat 的 latest Release 和 `release` 分支每天都被覆盖，没有可以长期引用的版本。所以：

1. `geodata.lock` 记录每个文件的 sha256 和下载地址，`make geodata` 按它下载并校验。
2. 下载地址是本仓库的预发布 `geodata`，文件名带内容哈希，旧文件保留，历史版本可以重新构建。
3. 每周任务运行 `scripts/geodata/update.sh`：下载上游最新数据、核对上游公布的 sha256、镜像到 `geodata` 预发布、更新锁文件，再开 PR（`bot/geodata` 分支）。合并后，下一个版本的安装包带上新数据。

本机想立刻更新：`make geodata-update`，需要能写本仓库的 `gh` 登录。

## 体积上限

`scripts/ci/check-hap.py` 分别限制 HAP、`libclash.so` 和独立备份库的体积，超出时 HAP 任务失败。内核体积直接影响加载耗时，所以增长要有意识地决定：确实需要时，在 PR 里说明原因，再调高脚本里的 `BUDGET`。

## 变量与密钥

在仓库的 Settings → Secrets and variables 里配置：

| 名称 | 位置 | 必需 | 内容 |
|---|---|---|---|
| `HARMONYOS_TOOLS_REPO` | Actions variable | 打 HAP 时 | 存放 Command Line Tools 的私有仓库，如 `VOD-Studio/arkclash-toolchain` |
| `HARMONYOS_TOOLS_TAG` | Actions variable | 打 HAP 时 | 该仓库里的 Release tag，如 `clt-26.0.0.865` |
| `HARMONYOS_TOOLS_TOKEN` | Actions secret | 打 HAP 时 | fine-grained token，只授予上面那个仓库的 Contents: Read |
| `HARMONYOS_TOOLS_TOKEN` | **Dependabot** secret | 依赖 PR 打 HAP 时 | 同一个 token 再配一份：dependabot 的 PR 读不到 Actions secrets，缺了 HAP 任务会报错提示 |
| `TELEGRAM_BOT_TOKEN` | Actions secret | 可选，发版群通知 | Telegram 机器人 Token（`@BotFather` 获取）；未配置时自动跳过 |
| `TELEGRAM_CHAT_ID` | Actions secret 或 variable | 可选，发版群通知 | 目标群组/频道 ID（超级群通常为 `-100...`，公开频道可填 `@channel`） |
| `TELEGRAM_TOPIC_ID` | Actions variable（或 secret） | 可选，话题群通知 | Forum 话题群的目标 `message_thread_id`（正整数），留空发到主对话 |
| `TELEGRAM_NOTIFY_PRERELEASE` | Actions variable | 可选，发版群通知 | 设为 `false` 时跳过预发布通知（默认同时通知正式版与 `v*` 预发布版） |

没有配置 `HARMONYOS_TOOLS_REPO` 时，HAP 任务跳过，其余照常。CI 不再需要任何签名私钥（如仓库中仍残留旧的 `HARMONYOS_SIGNING_BUNDLE`，可在 Secrets 中直接删除）。

## 一次性准备

### Command Line Tools

1. 登录 [developer.huawei.com](https://developer.huawei.com/consumer/cn/download/) 的下载中心，下载 **Command Line Tools** 的 **Linux (64-bit)** 版，记下页面上的 SHA-256。不要下 Linux (ARM64)，GitHub 官方机器是 x86_64。
2. 新建一个**私有**仓库（华为 SDK 不允许公开分发），创建一个 Release，tag 用 `clt-<版本号>`：
   ```sh
   Z=commandline-tools-linux-x64-26.0.0.865.zip
   echo "<页面上的 SHA-256>  $Z" > SHA256
   # 单个附件不能超过 2GB，超过就分卷，CI 会按文件名顺序拼回去
   split -b 1900m "$Z" "$Z.part-"
   gh repo create VOD-Studio/arkclash-toolchain --private
   gh release create clt-26.0.0.865 -R VOD-Studio/arkclash-toolchain --title "Command Line Tools 26.0.0.865" \
     --notes "华为 SDK，仅供 ArkClash CI 使用，禁止公开" "$Z".part-* SHA256
   ```
3. 在 GitHub 的 Settings → Developer settings → Fine-grained tokens 新建 token：Resource owner 选仓库所在的组织，只选这个私有仓库，权限 Contents: Read-only。
4. 在 ArkClash 仓库设置：
   ```sh
   gh variable set HARMONYOS_TOOLS_REPO -b VOD-Studio/arkclash-toolchain
   gh variable set HARMONYOS_TOOLS_TAG -b clt-26.0.0.865
   gh secret set HARMONYOS_TOOLS_TOKEN                 # 粘贴上一步的 token
   gh secret set HARMONYOS_TOOLS_TOKEN --app dependabot  # 同一个 token 再给 dependabot 一份
   ```

## 拿到最新的测试包

`main` 的常规 CI 在配置了工具链时产出未签名调试包（`default` 与 `tablet-pc`），保留 14 天。选择一条 HAP 任务成功的 CI 运行并用运行编号下载后自行签名：

```sh
gh run list -R VOD-Studio/ArkClash -w CI -b main -s success
gh run download <运行编号> -R VOD-Studio/ArkClash -n hap-debug
```

## 升级工具链

- **Command Line Tools**：按「一次性准备」第 1、2 步上传新版本，然后更新 `HARMONYOS_TOOLS_TAG`。缓存按 tag 区分，会自动重建。
- **OpenHarmony NDK**：改 `.github/actions/setup-core-toolchain/action.yml` 里的 `release`、`member` 和 `path`。文件名可以这样查：
  ```sh
  curl -s https://repo.huaweicloud.com/openharmony/os/<发行版>/ohos-sdk-windows_linux-public.tar.gz | tar -tzf - | grep linux/native
  ```
- **Go**：改 `.go-version`，本机 `make core` 确认 `scripts/core/patches/go/` 下的补丁能打上，再按 `docs/agents/platform-pitfalls.md` 第 1 条在真机上复查。
- **CI 里的检查工具**：actionlint 的版本和哈希在 `scripts/ci/install-actionlint.sh`，zizmor、govulncheck 的版本在 `scripts/lint.sh`。GitHub Actions 的版本由 dependabot 更新。

## 发版与更新说明（默认手动触发 + Draft Release）

1. 平时按 Conventional Commits 将功能与修复合并到 `main`。**普通 PR 合并不会触发 `Release`**，也不会产生常驻机器人 PR 或额外 CI。
2. 准备发版时，先确认上一版 Draft Release 已点击 **Publish release**（`v<版本>` tag 已生成；公开后又撤回成草稿的版本 tag 仍在，可以直接发下一版），再在 Actions → `Release` 手动点击 **Run workflow**，保持默认 `action = prepare`（如需覆盖自动推导的版本号，可在可选字段 `version` 中填写如 `0.7.1`，留空则按提交自动推导）。`release-please` 会创建（或更新）唯一的发版 PR（含新版本号、`AppScope/app.json5` 的 `versionName`、`.release-please-manifest.json` 和 `CHANGELOG.md`），并在填写了 `version` 时将其同步改写为指定版本号，随后自动触发发版 PR 的 `CI`。默认规则下（`0.x` 阶段开启 `bump-patch-for-minor-pre-major`），`feat`、`fix` 和 `perf` 默认升修订号，仅破坏性变更或手动指定 `version` 才升次版本号；`refactor`、`docs`、`ci`、`build`、`chore` 不进更新日志也不触发发版。
3. （可选）合入发版 PR 前，在 `docs/releases/v<版本>.md` 写入面向用户的纯文本商店级更新说明（见 `docs/releases/README.md`，不使用表情）。
4. 审核并合并发版 PR。该提交改动了 `.release-please-manifest.json`，自动触发 `release.yml`：
   - 构建任务以 `fetch-depth: 0` 拉取完整历史并执行 `node scripts/tools/gen-about-data.mjs --strict` 刷新贡献者与开源组件清单，再复用经 SHA-256 校验的 NDK / CLT 工具链下载缓存（`fresh-tools: false`），但**不复用任何编译产物缓存**（`fresh-build: true`），同机干净构建一次 release 模式的未签名包；
   - 生成 **Draft Release**（`draft: true`），上传 `ArkClash-<版本>-ohos-arm64-unsigned.hap`、`ArkClash-<版本>-ohos-tablet-2in1-arm64-unsigned.hap`、`SHA256SUMS` 与来源证明；
   - 发布说明由 `scripts/ci/format-release-notes.py` 自动排版为双层结构：顶部为纯文本「新增功能 / 体验优化 / 问题修复」（优先采用 `docs/releases/v<版本>.md`，否则自动去除英文 scope、commit SHA 链接与内部项），底部以 `<details>` 折叠保留原始技术变更与校验命令；
   - 维护者在 GitHub Releases 页面预览草稿确认无误后，点击 **Publish release** 正式公开并创建 `v<版本>` tag。
5. 补传或演练：
   - 已有正式 tag 补传：Actions → `Release` →「Use workflow from」选该 tag 本身，`action = publish`，填入同一个 `tag`。
   - 草稿上传中途失败：直接在该次 `Release` 运行上点击 **Re-run failed jobs**。
   - 流程演练：任意分支选择 `action = dry-run` 并填 `tag`，只构建和生成校验和，不上传。

### GitHub 预发布

1. 在 Actions → `Release` 选择候选分支，例如 `0.7.3`，填写 `action=prerelease`、`tag=v0.7.3-beta.1`。同一组参数使用 `action=dry-run` 可以先构建并生成校验和。可在候选分支通过 `docs/releases/v0.7.3-beta.1.md` 补充测试重点、已知问题和反馈入口。
2. CI 以该次运行的提交 SHA 构建通用包与平板/PC 包，创建 **Pre-release** 草稿并附上 `SHA256SUMS` 和来源证明。从同次运行重试会核对已上传文件的 SHA-256，再补传缺失文件。预览草稿和完成覆盖安装验收后点击 **Publish release**。若测试只在小群组织，可设置 `TELEGRAM_NOTIFY_PRERELEASE=false` 关闭预发布通知。
3. GitHub 侧载用户可以在「关于 → 更新通道 → 预发布」加入。若候选包需要修复，从修复后的提交发 `beta.2` 等后续编号。遇到安装失败、配置丢失、崩溃或 VPN 回归时暂停转正，修复后重测。
4. 验收通过后合入已测试的功能与修复，在 `main` 走前面的正式发布流程。预发布只写 GitHub Release，正式发版 PR 会统一更新 manifest 和 `CHANGELOG.md`。公开前用正式草稿的包验证上一正式版和最新 beta 都能覆盖升级。

覆盖安装沿用同一包名和签名。用通用包和平板/PC 包分别验证安装、订阅和节点选择保留、VPN 重连及代理连接。也要确认正式通道在测试期间仍指向上一正式版，转正后两条通道都能发现新正式版。

从 `0.7.3` 起，`versionCode` 由 `hvigorfile.ts` 按 `major × 10000000 + minor × 100000 + patch × 100 + slot` 计算，beta 使用 `01–98`，正式版使用 `99`。平台包内的 `versionName` 使用数字形式。构建参数、HAP 文件名和 GitHub tag 使用 SemVer。旧版本 `0.7.2` 及以前沿用原有编号。

| GitHub tag | 包内 `versionName` | 包内 `versionCode` |
|---|---|---:|
| `v0.7.2` | `0.7.2` | `7002` |
| `v0.7.3-beta.1` | `0.7.3.1` | `700301` |
| `v0.7.3-beta.2` | `0.7.3.2` | `700302` |
| `v0.7.3` | `0.7.3` | `700399` |

本机可用 `ARKCLASH_RELEASE_VERSION=0.7.3-beta.1 make hap MODE=release` 演练打包。有本机签名时，用相同参数运行 `make run` 安装。应用市场版沿用 AppGallery 的更新服务，可通过 AppGallery 公开测试分发，上传前确认包的 `versionCode` 大于在架版本。

## 排错

- **常规 CI 的 HAP 任务被跳过**：没配置 `HARMONYOS_TOOLS_REPO`，或者是外部 fork 发起的 PR（拿不到 secret）。
- **自动发版显示成功，但 Release 没有 HAP**：检查各任务结果，不能只看 workflow 总状态。自动发版会跳过仅供手动补传的 `check`；GitHub Actions 的隐式 `success()` 会把跳过沿依赖链传播，所以 `core`、`hap`、`publish` 都要用 `!cancelled()` 加直接上游 `result == 'success'` 显式放行。旧 tag 的 workflow 不随 `main` 更新；已有版本缺包时，按「发版与更新说明」第 5 步手动补传。
- **撤回已公开的版本**：在 Releases 页面把它改回草稿。`v<版本>` tag 受保护，不能删除或移动，所以这个版本号不能重发；修好后按「发版与更新说明」第 2 步直接发下一版，并在下一版的 `docs/releases/v<版本>.md` 里带上撤回版本的内容。
- **CodeQL 构建缺少 `tunnel.DialContext` 等符号**：分析同样依赖 mihomo 补丁，不能直接在 `core/` 执行裸 `go build`。统一用 `make core-codeql`，它保持 CodeQL 能跟踪的标准 Go，通过 `scripts/core/prepare-deps.sh` 准备 mihomo/tailscale/gVisor 补丁和临时 modfile，并以 `-tags with_gvisor,ohos -a` 强制提取；分析产物随后删除，不用于装机或分发。
- **ohpm 仓库偶发 503**：`build-hap` 已缓存 `~/.ohpm` / `oh_modules` 并通过 `scripts/ci/ohpm-install.sh` 自动退避重试 3 次；若上游长时间不可用，待恢复后重跑失败任务即可。
- **dependabot 的 PR 上 HAP 报「没有 HARMONYOS_TOOLS_TOKEN」**：在 Dependabot secrets 里补配，见「变量与密钥」。
- **机器人 PR 上没有「CI 通过」**：见「机器人 PR」。
- **下载 Command Line Tools 报 404 或 403**：token 过期，或者没有授予那个私有仓库的权限。
- **`Command Line Tools 校验失败`**：分卷不全，或者 `SHA256` 文件里的值和上传的包对不上。
- **`SDK 包里没有 ohos-sdk/linux/native-...`**：OpenHarmony 发行版里 NDK 的文件名变了，按「升级工具链」更新。
- **`<文件> 校验失败`（Geo 数据）**：`geodata` 预发布里的文件和锁文件对不上，不要手改锁文件，重新运行 `make geodata-update`。
- **HAP 检查报超过上限**：见「体积上限」。
- **磁盘不够**：没有缓存时下载加解压峰值约 10GB，`setup-harmonyos-tools` 会先删掉 Android SDK 等预装软件腾出空间。
- **每周维护开了 issue**：打开 issue 里的链接，看是哪一项失败；修好后关闭 issue。
