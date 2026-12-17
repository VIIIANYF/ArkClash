# Changelog

## 未发布

### 构建

* **toolchain:** 将固定 Go 工具链从 1.26.5 升级到 1.27.4，保留现有 ARM64 与 x86_64 鸿蒙 TLS 补丁。

### 功能

* **ui:** 工具页新增主题设置，支持实时预览、深浅色与纯黑、系统及自定义配色、导航样式与动效、沉浸光感、字体和字号。

* **core:** 打开应用自动预热唯一核心，VPN 转发独立连接/断开；首次系统授权提前，批准不自动接管流量。未连接可选择节点并执行真实 URLTest，普通连断保留配置身份、选择和测速结果；手机驻留及功耗待真机验收。
* **profiles:** 首个配置可激活空核心，迟到激活不能覆盖新选择；删除最后一个配置后保留空核心，运行中的配置操作继续走 controller。
* **tools:** 最近请求与 DNS 查询在应用存活时持续记录，离页或退到后台不再漏掉记录。重新打开页面读取最近 2,000 条请求与 3,000 条 DNS 查询，不落盘。
* **geodata:** 新增四类 Geo 资源页，支持本地信息、单项/全部更新、URL 编辑/恢复/复制和自动更新间隔；仅就绪内核下载，串行可取消并安全热生效，安装包升级不覆盖已接管数据。
* **toolchain:** 支持显式选择 x86_64 内核与 HAP，新增模拟器动态加载及多线程 C API 冒烟；默认 ARM64 不变，应用/VPN 验收待签名后完成。

### 修复

* **runtime:** 修复部分鸿蒙固件回收 VPN 授权观察者时导致的 UI 进程闪退；改用系统启动 Promise 处理授权结果。
* **runtime:** 用持久化意图/token 与统一队列隔离迟到 VPN 操作，分别记录系统 VPN、Go TUN 和业务入口，清理失败不伪造停止。
* **core:** 平台与 Go 分别持有原始/复制的 TUN fd；修复构造回滚与重复关闭风险，完整关闭同步退休 DNS、controller 及 hijacked WebSocket。
* **core:** 断开或热切换时取消尚未建立的转发拨号，关闭未完成握手的 TCP 连接并等待旧转发退出；普通断开不打断独立测速。
* **ui:** 代理节点的协议与延迟统一在同一行左右对齐，宽松卡片同步收紧高度，保留独立测速操作。
* **ui:** Geo 资源页恢复系统安全区避让，修复标题、返回及顶部操作按钮与状态栏重叠、点击区域被截断。
* **ui:** Resources 页顶部刷新按钮随原生标题栏高度居中并保留右侧留白，修复圆形边框贴边裁切及与返回按钮错位。
* **ui:** Connections 与 DNS 查询页顶部操作随原生标题栏居中并保留右侧 16vp 留白；诊断底部选择菜单保证至少 56vp 的点击区。
* **ui:** 工具页将连接、DNS 查询和资源归为一组，移除日志和设置的占位入口，保留单独的关于入口。
* **ui:** 连接页「更多」改为锚定按钮的弹出菜单，协议与规则可连续多选；规则筛选按类型合并不同匹配值，分组标记当前选项并默认折叠，无域名时按目标 IP 分组。不新增应用归属或 MITM 采集。
* **ui:** 连接记录按 ID 增量刷新，流量和时长原地更新；连接增删和排名换位用原生过渡，遵循系统减弱动态设置。
* **ui:** 连接和最近请求详情按 FlClash v0.9.3 分为基础信息、地址和代理，支持点按整行复制，代理链按经过顺序显示为可换行标签。
* **ui:** DNS 查询复用连接记录的原生列表过渡；首条结果到来时空态淡出，暂停跟随时新查询不打断当前阅读。
* **ui:** Geo URL 与更新间隔编辑弹窗改为顶部对齐，键盘弹出时压缩滚动区域，避免遮挡恢复默认、取消和保存操作。
* **ui:** Geo 资源页正文从标题栏下方顶部对齐，内容不足一屏时不再垂直居中。
* **core:** Geo MMDB/ASN reader 以原子指针切换，旧查询保持 reader 生命周期；初始化下载错误不再包含来源 URL。
* **tests:** 宿主回归自动准备 OHPM 依赖和编译器，按固定 Go 版本分离内核编译与执行时限，修复探测取消用例的旧接口和依赖加载。
* **profiles:** 显式保留批量任务返回的 Promise 类型，修复静态检查误报，保持对象字面量任务接口和四路并发行为。
* **core:** 逐 socket 绑定当前物理网络，修复 Go 出站回到 TUN 导致连接递归和内存暴涨。
* **runtime:** 用系统进程事实恢复异常退出的 VPN，取消启动时拒绝迟到成功，未知状态保留停止确认入口。
* **ui:** 抽屉和卡片背景直接引用成员 Builder，修复弹出详情时的组件宿主丢失。
* **ui:** 卡片编辑退出时停止原生循环动画，保存后的呈现更新移出 Monitor，页签和出站模式动效遵循减少动态设置。
* **ui:** 仪表盘卡片改用原生柔和阴影，圆角裁剪只作用于内部内容。
* **ui:** 状态卡补齐真实 IP 类型与质量、固定尺寸骨架屏和原生圆形启停动效。
* **ui:** 代理组摘要按显式叠放布局排列头像，为组数保留宽度。
* **ui:** 网络速度折线使用实际采样和明确绘制尺寸，移除主卡中的错误说明文字。
* **ui:** 服务状态按用户选择最多预览四项，管理面板同步标识首页展示项。
* **ui:** 尚未实现的连接、请求与 DNS 统计明确显示开发中，不再代用其他口径。
* **ui:** 修正配置用量波形的绘制尺寸与坐标，避免显示成割裂的色块。
* **ui:** 首页配置卡在当前页打开详情抽屉，编辑和导入继续使用原有表单与保存保护。
* **ui:** 三页标题按钮统一采用原生圆形沉浸光感材质，保留原有图标。
* **ui:** 代理分组以实际布局高度展开和收起，保留连续浅色外层与节点选中标记；吸顶只遮挡本组内容，保留页面沉浸滚动，修正标题圆角漏出和收起轮廓跳变。
* **ui:** 代理分组折叠时保留同一个原生标题，只切换节点区域，避免文字因标题重建而闪烁。
* **ui:** 分组标题整行可展开和收起，定位、测速及禁用工具区域保持独立命中，不再穿透折叠。
* **ui:** 分组标题的原生按压反馈统一为内缩 4vp 的完整圆角形状，展开状态不再出现方形底边，留白仍可点击。
* **ui:** 修正代理分组工具容器的触摸测试模式，恢复定位和测速子按钮的独立点击。
* **ui:** 仪表盘标题直接切换编辑文字，卡片使用独立属性动画轻动，并在退出编辑、页面隐藏或减弱动态时回正。
* **ui:** 状态卡启停按钮改为高对比拨片轮廓和实心图标，保留按压与旋转反馈；忙碌图形淡出后再停，快速反向时隔离旧完成回调。
* **ui:** 编辑配置的未保存退出和自动更新选择改用原生底部操作面板，取消不丢草稿，保存失败继续编辑，真正保存成功后仅提示一次。
* **ui:** 配置卡恢复原生按压反馈，长按菜单使用标准子菜单 Builder 和 Symbol 图标，修复更新与详情文字重叠并隔离长按后的卡片点击。
* **ui:** 配置应用结果改为去重的原生轻提示，移除顶开列表的常驻说明，明确区分已选择与实际运行的配置。
* **ui:** 删除配置改用原生底部确认面板，执行中阻止重复删除，取消、返回与下拉关闭不修改配置。
* **ui:** 代理页的测速、切换和保存错误改为一次性提示，刷新与保存重试移入原生菜单，不再插入提示条挤动列表。
* **ui:** 配置导入、排序、编辑和校验错误改为原生轻提示，失败保留输入，批量结果单独展示，不再挤压表单。
* **ui:** 首页保存、模式切换和出口检测不再插入警告文字；草稿重试与放弃移入原生底部面板，真实检测状态保留在已有信息栏。
* **ui:** 运行拨片恢复主题配色，启停使用连续弹性旋转与按压形变；背景随启停意图旋转变色，取消启动时直接反向过渡，图标不再叠加替换闪动。
* **ui:** 运行中与质量优标签共用正向文字和柔和背景色，移除独占的亮绿底色，风险标签统一使用错误色。
* **ui:** 首页自动检测前四项服务，打开抽屉补测其余服务并复用一分钟内的结果；离页或收起抽屉取消无关请求，切换出口重测，不增加后台轮询。
* **ui:** 服务抽屉改为连续列表与紧凑原生操作栏，移除大按钮、重复卡片和全局出口信息；状态使用固定位置，服务管理保留显隐、排序与首页展示标记。
* **ui:** 服务显隐更新后重新绑定对应管理行，避免开关继续读取旧状态，关闭服务后仍可重新启用。
* **ui:** 配置排序按当前顺序更新首尾圆角，拖动行保留完整圆角与原生落位反馈，修正分割线溢出和标题下方的过大留白。
* **ui:** 代理失败提示按独立操作区分，相同的定位或测速失败再次发生时仍会提示，同一批测速结果不逐帧重复弹出。
* **ui:** 配置批量更新在后台失败时保留结果，返回页面后单项失败提示一次，多项失败打开结果明细，不再丢失失败列表。
* **ui:** 配置编辑器跟随真实前台和面板可见状态消费失败提示；后台失败保留草稿，返回后提示一次，不把组件尚未销毁误当作正在显示。
* **client:** 出口与服务检测共用四个请求名额，旧请求结束后再调度新出口；取消未发出的排队任务，避免启动和切换时相互挤占并长期显示检测繁忙。
* **ui:** 运行拨片通过原生内容修饰器保留禁用语义而不额外变淡；齿轮改为不占布局的实时图形，修复自定义背景快照不随启停刷新。
* **ui:** 连接与断开过程中拨片、背景齿轮持续原生旋转，结束后明确终止循环、恢复静态姿态；仅连接成功后切换齿轮运行色，页面隐藏或减弱动态时停止循环。
* **ui:** 添加配置改用原生底部选择抽屉，收起后再打开文件选择或订阅表单，避免居中菜单和后续面板叠加。
* **home:** 服务检测移植 FlClash 的 13 项专用协议：Claude trace 地区判定、ChatGPT 多步响应校验及流媒体握手，不再统一 HEAD 首页；保留真实受限、地区与失败结果，未知服务的 405 显示方法不支持。
* **client:** 规则探测支持目标请求头、POST、重定向和有界正文扫描；运行与停止时共用判据，保留实际并发限制、取消和跨代结果隔离，修复大网页被误判检测失败。
* **ui:** 代理页只保留分组列表，移除风格切换和旧页签偏好分支；保留排序、布局、尺寸和图标设置，以及首页节点选择器的分组切换。
* **ui:** 代理节点增加触点扩散与松开淡出，拖动时取消反馈，复用时清理旧按压状态；保持浅色卡片、独立选中标记与测速操作，分组标题继续使用原生按压。
* **ui:** 精简仪表盘和抽屉中的重复说明，保留可操作的失败反馈和真实数据状态。
* **ui:** 保留服务品牌图标原色并补齐 ChatGPT，将 AI 集中排列在 Google 后，保留已有显隐设置。
* **ui:** 区分主动滚动与弹簧回弹，避免快速滑动后底部栏误恢复。
* **ui:** 按固定 FlClash v0.9.3 与 Prism 源码调整仪表盘、代理和配置页的布局、卡片、字体及操作入口，保留原生浮动栏图标、出站模式切换组件、模糊和沉浸光感。
* **ui:** 配置失败结果逐行懒加载，为重复无效输入保留独立行，避免批量失败时漏行。

### 性能

* **ui:** 使用系统异步接口采集界面进程内存，避免在 ArkTS 主线程同步读取 smaps。

## [0.7.3](https://github.com/VOD-Studio/ArkClash/compare/v0.7.2...v0.7.3) (2026-12-17)


### 新增功能

* **dashboard:** 与代理页共用节点长按菜单和保存流程 ([df93d30](https://github.com/VOD-Studio/ArkClash/commit/df93d300f2dee15f87074640272ec77cd2d62c7c))
* **mihomo:** 暴露代理集合健康检查结果 ([3e426fd](https://github.com/VOD-Studio/ArkClash/commit/3e426fd52387f43e1feb784c7b37fd74197b3a10))
* **ui:** 在流量统计中显示域名归属 ([90b4f82](https://github.com/VOD-Studio/ArkClash/commit/90b4f82d863c427a1c1df195bdd04fa721a16a74))
* **ui:** 支持手机计算任务保活并默认开启 ([7707327](https://github.com/VOD-Studio/ArkClash/commit/7707327b721cfced69eeebc8a197a673c93668b9))
* **vpn:** 支持首页节点健康检查失败提醒 ([8004724](https://github.com/VOD-Studio/ArkClash/commit/800472497c8facecb5ee95ac9f73d9bb3d7782d8))
* **vpn:** 检测本地 TUN 转发停滞并按会话恢复 ([cb4e85a](https://github.com/VOD-Studio/ArkClash/commit/cb4e85a50e78bab52a2bab09bd6f6712f7d3e3df))
* **vpn:** 监听系统隧道变化并在确认丢失后撤销已连接状态 ([67fe2b0](https://github.com/VOD-Studio/ArkClash/commit/67fe2b005a8953abc9ef33afb85e38ed72e703b9))
* **vpn:** 隧道意外丢失后在原宿主内自动重连一次 ([2e22c13](https://github.com/VOD-Studio/ArkClash/commit/2e22c13b028a6570a49020a5419e3ffa44faac1c))
* 外部控制器可从配置读取地址与密钥 ([35d23aa](https://github.com/VOD-Studio/ArkClash/commit/35d23aa5e2e53a7d7a6319156e2dc9222c5e49f0))
* 按域名记录访问应用 ([a95be38](https://github.com/VOD-Studio/ArkClash/commit/a95be380bc0f2e0b6a82a4a4dac6a029f9f15eb6))
* 显示各代理集合的订阅用量 ([c5df2f7](https://github.com/VOD-Studio/ArkClash/commit/c5df2f7df25cd459c0d310c2d322be5444853b33))


### 体验优化

* **home:** 消除切页重绘级联、高频走势图重算并收口 LTPO 空闲刷新率 ([cf28563](https://github.com/VOD-Studio/ArkClash/commit/cf285637f507494a22df9311b3d274b506136f61))
* **tabs:** 优化代理、配置与工具页滚动重建与摘要批量提交 ([4debde8](https://github.com/VOD-Studio/ArkClash/commit/4debde8bdda657e1bdce27ef446dd015df3bc266))
* **ui:** 拆分页签宿主状态并补齐切页预热与 LTPO 帧率声明 ([f71cffc](https://github.com/VOD-Studio/ArkClash/commit/f71cffc0b7ee3140d6b0ec656d698dbadb2b473a))
* **ui:** 细化页签状态隔离、收口内存轮询并消除代理折叠组离屏通道 ([3cc84d1](https://github.com/VOD-Studio/ArkClash/commit/3cc84d1ef6ceeaf060f67cfe48e5c141b9d6a7a0))
* **ui:** 缓存图标离屏位图与系统资源文本减少绘制通道 ([f75d507](https://github.com/VOD-Studio/ArkClash/commit/f75d507269388a628b1db2ee55425f12644734d9))


### 问题修复

* **core:** 容错处理配置自带 DNS 监听绑定失败 ([3a47d0e](https://github.com/VOD-Studio/ArkClash/commit/3a47d0e31179920b61ca0cf17da79e8d44cf3418))
* **dashboard:** 切换节点后保持代理组抽屉打开 ([af2be44](https://github.com/VOD-Studio/ArkClash/commit/af2be444179c5d33664eaefe582d8191a4b6dd35))
* **profiles:** 修复从链接导入顶部确认按钮始终置灰问题 ([a6cb1f8](https://github.com/VOD-Studio/ArkClash/commit/a6cb1f8e6b6a26dc6c60aee60fdb666bfe623c4d))
* **proxies:** 扩展节点倍率、链路标签与无国旗地区解析 ([33d2ceb](https://github.com/VOD-Studio/ArkClash/commit/33d2ceb6dfc322c6c6a376c0b41ce6cdba9b79ed))
* **ui:** 修复切换图标风格时位图不刷新与串联计算读到旧图层 ([f53212a](https://github.com/VOD-Studio/ArkClash/commit/f53212a70d041c3176255dac08d2ffe75ad02aed))
* **ui:** 修正图标离屏光栅化坐标单位与贴纸阴影合成 ([59260af](https://github.com/VOD-Studio/ArkClash/commit/59260af19359a14510b791a98709eae6818a7655))
* **ui:** 去掉空状态插画背后的径向渐变光晕 ([5f694a7](https://github.com/VOD-Studio/ArkClash/commit/5f694a703541b93d21b45a87f2ca1ab71c9f4603))
* **ui:** 在局域网共享中提示混合端口占用 ([f2c29df](https://github.com/VOD-Studio/ArkClash/commit/f2c29df8cd01335e898444d714572255bd96daa5))
* **ui:** 消除面罩连接中液面半透明重叠横线 ([99dc85b](https://github.com/VOD-Studio/ArkClash/commit/99dc85b424be47c531974a670676b2f5adfcdd4c))
* **ui:** 界面按 beta 格式显示预发布版本号 ([9b80f33](https://github.com/VOD-Studio/ArkClash/commit/9b80f331fe573b812701b74797b433dfe9a64104))
* **ui:** 诊断导出补拉运行中核心的缓冲日志快照 ([daae72b](https://github.com/VOD-Studio/ArkClash/commit/daae72bf64f122445f2440b7ce66bb335e65e4f5))
* **update:** 支持预发布包覆盖升级到正式版 ([c1c97ac](https://github.com/VOD-Studio/ArkClash/commit/c1c97ac41fb2dfb333dec51769c7627b3f2dfeb2))
* **vpn:** 复核停止宿主等待中断判定后重验操作代次 ([9cc54c0](https://github.com/VOD-Studio/ArkClash/commit/9cc54c09053e781f17cf2a72bc29878bf46f91ae))
* **vpn:** 应用归因仅在系统授权后启用 ([45a5bdc](https://github.com/VOD-Studio/ArkClash/commit/45a5bdc32a0353fb8d40b3d85a4db9af6c8b59ee))
* **vpn:** 持久记录应用归因诊断 ([280bf53](https://github.com/VOD-Studio/ArkClash/commit/280bf53aa84221db4ae2d55fcd61b8e918e142e7))
* **vpn:** 明确区分系统已有 VPN 冲突状态 ([6641f45](https://github.com/VOD-Studio/ArkClash/commit/6641f45711c6d7f6828b13670a8abbb785f69bfd))
* **vpn:** 未开启打开应用时连接时冷启动不再凭历史意图自动连接 ([6cdb9d3](https://github.com/VOD-Studio/ArkClash/commit/6cdb9d394bc4a2725fa0961fa1b608a65bd2471b))
* **vpn:** 混合代理端口被占用时保持 VPN 转发 ([95b7de1](https://github.com/VOD-Studio/ArkClash/commit/95b7de1e8206852e5defe5f1ad19e0307606e70c))

## [0.7.2](https://github.com/VOD-Studio/ArkClash/compare/v0.7.1...v0.7.2) (2026-12-11)


### 问题修复

* **tools:** 只看失败只算拨号失败，与工具页失败数一致 ([8d7a25d](https://github.com/VOD-Studio/ArkClash/commit/8d7a25db831a9c1a3ab1758ea2357ef44cd6fb0b))
* **ui:** 记录卡按压光按卡片实测尺寸铺满 ([69cc613](https://github.com/VOD-Studio/ArkClash/commit/69cc613a04220a4e09a97155564054c851bbf32b))

## [0.7.1](https://github.com/VOD-Studio/ArkClash/compare/v0.7.0...v0.7.1) (2026-12-10)


### 新增功能

* **dashboard:** 未连接时出口卡片直连探测并展示当前网络 IP、类型与质量 ([30e3b76](https://github.com/VOD-Studio/ArkClash/commit/30e3b760cc2435533444007cf9fde342e26ff9f9))
* **home:** 将局域网共享卡片合并到内网 IP 卡片 ([0df9163](https://github.com/VOD-Studio/ArkClash/commit/0df916342cf5e6ec160b240b1bfd7f00a651ae57))
* **profiles:** 配置详情展示规则与外部集合并支持刷新 ([422e7db](https://github.com/VOD-Studio/ArkClash/commit/422e7db11eeb10c2ec474ab34756d913b59805d7))
* **resources:** 支持 Geo 更新间隔设置并展示集合自动刷新周期 ([0d866c8](https://github.com/VOD-Studio/ArkClash/commit/0d866c8d33e8d0b78e6d5f7987125db9c27a18f1))
* **resources:** 支持点击 Geo 项弹窗改地址与单独更新，并修复内核就绪态无法点更新 ([7d2be3a](https://github.com/VOD-Studio/ArkClash/commit/7d2be3abb19508ac8ee2896ceab52b8c1b7fe4a5))


### 体验优化

* **geo:** 接入 ETag 304、HTTP/2、Range 断点续传并轻量化无描述 MMDB 校验 ([a2d90e6](https://github.com/VOD-Studio/ArkClash/commit/a2d90e6d83a02b6b988048cf252e9aba271eea03))
* **home:** 优化仪表盘滚动掉帧并替换每帧重排的原生分段组件 ([b7a2e3a](https://github.com/VOD-Studio/ArkClash/commit/b7a2e3ad1b5b4e74bdd93573088645a34ba6ebf7))
* **profiles:** 修复配置详情页滚动与刷新掉帧问题 ([2d1d6b6](https://github.com/VOD-Studio/ArkClash/commit/2d1d6b6bbd475d1017315f6d43629104162dd6f6))


### 问题修复

* 0.7.1 内核 provider 解析修复、动效与交互体验优化 ([a545f99](https://github.com/VOD-Studio/ArkClash/commit/a545f99ec2c9c4befd5c35184c0c8b7c4cd97b3f))
* **about:** 开源许可列表使用实际 SPDX 许可证而非依赖版本号，并补齐生成校验 ([e42c667](https://github.com/VOD-Studio/ArkClash/commit/e42c6677e007577e23066cef58e8a26225395f56))
* **core:** OwnRequestConn 保留 UDP 连接的 PacketConn 接口修复 provider 解析 ([34366bf](https://github.com/VOD-Studio/ArkClash/commit/34366bf9e6e9cef775c420167785fa3836544197))
* **core:** 优化 DNS 规则集异步加载顺序、更新清缓存与 IPv4 TUN 屏蔽 Fake-IPv6 ([48893b8](https://github.com/VOD-Studio/ArkClash/commit/48893b805b3a327c7a321615fc5896bdaa47cd50))
* **core:** 默认启用统一延迟并在测速链接弹窗增加常用预设 ([edef25c](https://github.com/VOD-Studio/ArkClash/commit/edef25c9efaba3e8a8bdbbb46687151ca986d35d))
* **diagnostics:** 拨号失败写入请求历史并在内核侧持久化清空记录 ([638898e](https://github.com/VOD-Studio/ArkClash/commit/638898e438c2df8bc358b0b9511c9033590d24aa))
* **geo:** 断点续传校验 Content-Range 尾端与总字节数，拒绝不完整的 206 响应 ([f241b04](https://github.com/VOD-Studio/ArkClash/commit/f241b04c2d4379f4072a0dffddb9ef5cf3c22ee8))
* **home:** 仪表盘连接失败改为轻提示并移除状态行重试布局 ([7b4e35e](https://github.com/VOD-Studio/ArkClash/commit/7b4e35ec217958cbf55fc7e844eb25e8bb804960))
* **home:** 修复 settings.cards 监听回调同步刷新导致启动闪退 ([7b0b5cf](https://github.com/VOD-Studio/ArkClash/commit/7b0b5cfff80eab305b18711fe100ea30689d46e9))
* **home:** 修复编辑组件拖拽层级遮挡、浮起脱节与摆动重置问题 ([7528b82](https://github.com/VOD-Studio/ArkClash/commit/7528b8293db571727f0e177a6eef5af10bb2fe36))
* **home:** 服务探测按统一延迟剔除握手耗时并支持逐项流式显示 ([fdd7a26](https://github.com/VOD-Studio/ArkClash/commit/fdd7a267b5e3430314d34f74e0b91174da17303c))
* **i18n:** 英文下 select 类型代理组显示为 Selector ([abfe217](https://github.com/VOD-Studio/ArkClash/commit/abfe2178e4b4cb0538bc4d76271698e4f5ec5d64)), closes [#169](https://github.com/VOD-Studio/ArkClash/issues/169)
* **profiles:** 动态注入内核版本号到默认订阅 User-Agent 以兼容 Hysteria2 与 AnyTLS 面板过滤 ([60d5d20](https://github.com/VOD-Studio/ArkClash/commit/60d5d2037dfdb31047973aa70dde036bf19a5461))
* **profiles:** 统一配置详情卡片排版并将外部资源移至底部且全部更新一齐进入刷新态 ([e1bd93d](https://github.com/VOD-Studio/ArkClash/commit/e1bd93dc0ad16aebc6976936359114984d03df78))
* **profiles:** 配置排序卡片圆角与裁切移至 ListItem 消除拖拽四角底影 ([3677433](https://github.com/VOD-Studio/ArkClash/commit/3677433ca2941b36693b8f7611e04183e854dd11))
* **profiles:** 重整配置排序抽屉卡片样式并修复拖拽残留与裁切 ([2c87617](https://github.com/VOD-Studio/ArkClash/commit/2c876178e202a9538c47046a776a9d893179721d))
* **proxies:** 仪表盘与代理页共享节点测速缓存与显示口径 ([61a0ef2](https://github.com/VOD-Studio/ArkClash/commit/61a0ef2feb0fbc217e63f515f0e38f156ad8829e))
* **proxies:** 优化分组折叠动画中途反切与拖动打断的连续性 ([2bc99ce](https://github.com/VOD-Studio/ArkClash/commit/2bc99ce329649380349eb9ca8df9dd3276c2a1fe))
* **proxies:** 修复离屏配置变化切页节点跳变与底部展开立即拖动截断 ([c796b5f](https://github.com/VOD-Studio/ArkClash/commit/c796b5f65ecac10745771354788d764fee215fa8))
* **proxies:** 恢复代理分组展开后自动吸附到页面标题下方 ([74159fb](https://github.com/VOD-Studio/ArkClash/commit/74159fb6b88656aa493845b9bdd9678ac5bb4df8))
* **proxies:** 消除分组展开收起的首帧卡顿、二段跳动与拖动错位 ([e499e0e](https://github.com/VOD-Studio/ArkClash/commit/e499e0e77b8cad6a208e9135d9919ab6ce09a902))
* **resources:** Geo 四项并行更新并修正加载态与更新时间显示 ([22d28d1](https://github.com/VOD-Studio/ArkClash/commit/22d28d1bd08dc77c0c19f8b9fcbba90c10da1271))
* **resources:** 代理集合与规则集合空状态统一复用 EmptyState 组件 ([6ce01ca](https://github.com/VOD-Studio/ArkClash/commit/6ce01ca2cf71f274e00b6719c5dbe30fd8daab94))
* **resources:** 修复集合页作用域、顶部刷新按钮可用性与行刷新布局抖动 ([9897561](https://github.com/VOD-Studio/ArkClash/commit/98975619acaa1a172e1f121e80f26bf7bb394d67))
* **resources:** 兼容无描述 MMDB 校验、改为空闲超时、持久化更新时间并精简 Geo 加载态 ([c81dc1a](https://github.com/VOD-Studio/ArkClash/commit/c81dc1a4c79917444edfca87e95e9f089cbb6929))
* **resources:** 重整内核与资源页 Geo 展开区及更新操作栏排版 ([4d9b789](https://github.com/VOD-Studio/ArkClash/commit/4d9b7894b079d64b386346c8724e3a61845811a3))
* **tools:** 发版构建自动刷新贡献回顾内置数据 ([2149c2b](https://github.com/VOD-Studio/ArkClash/commit/2149c2b35ee65b679578561f08df721f59637c4b))
* **tools:** 短输入抽屉打开即聚焦并完整抬升到软键盘上方 ([f4e5b58](https://github.com/VOD-Studio/ArkClash/commit/f4e5b5859e138fa71b28ad98227f35786cb34c92))
* **traffic:** 修复按出口重复计数与 Repeat 刷新失效，补齐地区徽标、占比与切换动效 ([c10566e](https://github.com/VOD-Studio/ArkClash/commit/c10566e7c71bc2ba0d6fde61070e9224558dffc7))
* **traffic:** 离线回退聚合旧版按天明细时按未覆盖小时流量占比折算，与内核口径一致 ([49084be](https://github.com/VOD-Studio/ArkClash/commit/49084be8d6f0fcee2544b9e90601d41e8937d6a5))
* **ui:** Geo 单项编辑改为精简居中弹窗与多行文本域 ([5d398d8](https://github.com/VOD-Studio/ArkClash/commit/5d398d8659932d7c5899c9d37d64cb5e9f1b4e5c))
* **ui:** 为搜索栏在 systemMaterial 内层补充按钮底色以与相邻操作键一致 ([6d0de7e](https://github.com/VOD-Studio/ArkClash/commit/6d0de7e7cdf9ef1c489524d179e6e71663a1dac3))
* **ui:** 切换系统语言后代理组标题同步刷新翻译 ([f53d016](https://github.com/VOD-Studio/ArkClash/commit/f53d016c59c65969e0544a1742c8a0ca86e9b037))
* **ui:** 增大各筛选栏顶部留白以避开沉浸标题栏渐变模糊层 ([7d3fb38](https://github.com/VOD-Studio/ArkClash/commit/7d3fb38ee0b5ceb8796bd85c56ecd980758ee8e8))
* **ui:** 改用无交互 Scroll 测量自然高度，消除展开面板收起后回弹空白 ([bf225b9](https://github.com/VOD-Studio/ArkClash/commit/bf225b9d48df2dc2c685b59d7b89000b9b143dc5))
* **ui:** 移除配置排序抽屉标题与行左侧的底块图标 ([2c4d614](https://github.com/VOD-Studio/ArkClash/commit/2c4d6146233c99bc7108df40dcf46b01499fdcea))
* **ui:** 筛选栏磨砂底延伸到标题区背后，消除标题与筛选栏之间漏出正文的缝隙 ([b668943](https://github.com/VOD-Studio/ArkClash/commit/b668943af9a6eedbdacd94eefe636b085348044b))
* **ui:** 统一标题栏搜索键与收起键底色与其余操作按钮一致 ([95ec716](https://github.com/VOD-Studio/ArkClash/commit/95ec7169303a0efe921873083ec4147a6b5d4509))
* **ui:** 统一首页编辑键与搜索关闭键底色，消除搜索展开时的微缩关闭图标 ([2fe72ff](https://github.com/VOD-Studio/ArkClash/commit/2fe72ff24215ed32442faf658a9852d37f42d3af))
* **ui:** 网络页协议栈补上 Mips 选项 ([c8c916e](https://github.com/VOD-Studio/ArkClash/commit/c8c916e4ff4a270d577c7a618c6d8b5d664325d3)), closes [#170](https://github.com/VOD-Studio/ArkClash/issues/170)
* **usage:** 合并升级当日旧版按天明细与新增小时明细避免丢失历史流量 ([a1615ae](https://github.com/VOD-Studio/ArkClash/commit/a1615ae1d322c34e1859bfc8e516b3a561c8714e))
* **usage:** 按本地时区小时窗口聚合明细并精简推送负载 ([9172156](https://github.com/VOD-Studio/ArkClash/commit/9172156677ab91fa16821a9199ccac079517d45e))
* **usage:** 离开或重置统计页时复位在途标记以允许立即重拉明细 ([cfc7dc0](https://github.com/VOD-Studio/ArkClash/commit/cfc7dc086c68ae34e6f63774f5827c69603d1ac6))
* **vpn:** 鸿蒙移除不可用的 system/mixed TUN 协议栈并自动回退到 gVisor ([4e62d8b](https://github.com/VOD-Studio/ArkClash/commit/4e62d8bfd09c8572bcef096194c8499b1b4e7511))

## [0.7.0](https://github.com/VOD-Studio/ArkClash/compare/v0.6.9...v0.7.0) (2026-12-08)


### 新增功能

* 0.7 界面与动效升级、多模式后台保活、桌面服务卡片及 CI/CD 优化 ([993e9ab](https://github.com/VOD-Studio/ArkClash/commit/993e9ab7cbe6d09b79440fc9de4d57c9977e98f7))
* **core:** 支持 DNS 覆写总开关并放宽测速超时选项 ([f56a915](https://github.com/VOD-Studio/ArkClash/commit/f56a915dd94ebb58be6a635bcf3cf50b613e4d1e))
* **core:** 新增规则测试接口与 31 天分出口域名流量统计 ([ebafd7f](https://github.com/VOD-Studio/ArkClash/commit/ebafd7f08eb860891abbef8089a3304da06bc068)), closes [#157](https://github.com/VOD-Studio/ArkClash/issues/157)
* **profiles:** 重构配置详情查看源文件为原生高亮虚拟化阅读器 ([817ae0c](https://github.com/VOD-Studio/ArkClash/commit/817ae0c938467eeefb1d1da4a1d72cbeb7831d05))
* **proxies:** 单列节点行对齐节点抽屉排版并响应尺寸档位 ([e89f719](https://github.com/VOD-Studio/ArkClash/commit/e89f7194e271158deec462bf9e249dda5292dc2b))
* **run:** 支持通知、音频、定位、画中画四种后台保活方式 ([e48f290](https://github.com/VOD-Studio/ArkClash/commit/e48f29060d64904374c443cd500b93b186da2624))
* **tools:** 工具页列表行进出二级页改用原位展开转场 ([344220b](https://github.com/VOD-Studio/ArkClash/commit/344220b694a3f01755f330f6de38be810256b3a3))
* **tools:** 贡献回顾头像与方块的交互 ([b3f5c9a](https://github.com/VOD-Studio/ArkClash/commit/b3f5c9a10c672a48fa802ea0f87847ed972a5923))
* **tools:** 贡献回顾拆分动画改为整齐的一道幕，落位带冲击 ([913b4d1](https://github.com/VOD-Studio/ArkClash/commit/913b4d1067f4527dbb1d1eafa6b7bb494f3bbd0a))
* **tools:** 贡献回顾改为头像拼成软件图标 ([1e58d9e](https://github.com/VOD-Studio/ArkClash/commit/1e58d9e87808c12613a67991186c3384c40eb128))
* **tools:** 贡献回顾登场改为螺旋散开，去掉彗尾、圆环与白色光晕 ([a0e00ca](https://github.com/VOD-Studio/ArkClash/commit/a0e00cab9e26a79d53f710ffcf1b900058ee7164))
* **tools:** 贡献回顾的声音资源与播放器 ([f1354eb](https://github.com/VOD-Studio/ArkClash/commit/f1354eb17be5619c7574370cfc10e71aa2096d8b))
* **tools:** 贡献者数据补 GitHub 账号与首次日期，头像按需缓存 ([fdb3c62](https://github.com/VOD-Studio/ArkClash/commit/fdb3c6232843c15c43e108f59e4abcc3c21a7c2a))
* **tools:** 贡献者页入口卡改为合影卡，点开从卡片原位展开 ([6c9364b](https://github.com/VOD-Studio/ArkClash/commit/6c9364b9cf95ae3d5d6e5f08285c2b7070ae6d6c))
* **ui:** 主题色新增自定义，色板末尾一格，抽屉里调色相、饱和度、明度或输十六进制 ([74e36d3](https://github.com/VOD-Studio/ArkClash/commit/74e36d33ca0a86fae0a61cc0745545375e027ef7))
* **ui:** 主题页恢复页签动效选项 ([0ecab4a](https://github.com/VOD-Studio/ArkClash/commit/0ecab4a49bda828653e34f55d93876f0f2c1de90))
* **ui:** 主题页按工具 v3 重做，DNS 行去掉类型徽章 ([77abc2f](https://github.com/VOD-Studio/ArkClash/commit/77abc2feba73e2d3b4c30de2f3f385fd82918351))
* **ui:** 二级页搜索展开收起用逐帧形变，含液体颈部 ([0343f5d](https://github.com/VOD-Studio/ArkClash/commit/0343f5df60741ef743bdeca004d87d2535dd55bd))
* **ui:** 二级页搜索展开时右侧按钮换成独立的 ✕，搜索框长满整行 ([f33dff2](https://github.com/VOD-Studio/ArkClash/commit/f33dff2a58adfea02f60943f52d407f62cc288da))
* **ui:** 代理组卡的节点名也拆出倍率标签，标签抽成共用组件 ([b66a7a9](https://github.com/VOD-Studio/ArkClash/commit/b66a7a990131f215f7a2d4518e42a107a390a2a9))
* **ui:** 代理页下拉菜单对齐标题栏下拉规范 ([6c3744b](https://github.com/VOD-Studio/ArkClash/commit/6c3744bb9799529e93ff1cc8ae3476bbae930ff3))
* **ui:** 代理页节点行和卡、组头链路也把倍率提成标签 ([cb54c52](https://github.com/VOD-Studio/ArkClash/commit/cb54c52c55fe0806373328b9d6b7ff0633413fe9))
* **ui:** 全应用图标改走设计稿「粗线圆润」图标集 ([9ee3f8a](https://github.com/VOD-Studio/ArkClash/commit/9ee3f8a8426a4d4526dec8b473742c06ccf029ea))
* **ui:** 关于页 Hero 重做，联系与社区换成品牌标志，更新卡图标去掉色块底 ([18c1470](https://github.com/VOD-Studio/ArkClash/commit/18c147073f13462993fa996d3105a27da3893a2b))
* **ui:** 出口卡未连接态按设计稿重做，占位说明、虚线叶徽和空心标签 ([8b088e0](https://github.com/VOD-Studio/ArkClash/commit/8b088e07001394ec99ca0a9b584d5c38e74592b0))
* **ui:** 出站模式改回可添加/移除的卡片，选中项圆角对齐卡片 ([574c8b2](https://github.com/VOD-Studio/ArkClash/commit/574c8b239a0ec68003bc5c9f30ee872ffc13d54f))
* **ui:** 列表行按压换成触点扩散，代理页的实现提到公共组件 ([4b58275](https://github.com/VOD-Studio/ArkClash/commit/4b58275fc0e15a0f162ad609ac4e451f5a31085d))
* **ui:** 图标集补全六套，实心 / 玻璃 / 贴纸默认实心形态，并重命名 ([6479887](https://github.com/VOD-Studio/ArkClash/commit/64798872a6effc22caf0a54729e28c753f877ae6))
* **ui:** 悬浮导航栏连接按钮默认关闭 ([3e405a3](https://github.com/VOD-Studio/ArkClash/commit/3e405a30cba3e73120d13ee0a16be7b010acc5c8))
* **ui:** 悬浮栏连接按钮加开关动画，主题页可关闭这个按钮 ([e5d55a7](https://github.com/VOD-Studio/ArkClash/commit/e5d55a79304b5611f533d1aaad618edd0a791a0f))
* **ui:** 按工具 v3 重构一级页、搜索设置与扩展入口 ([fe13a14](https://github.com/VOD-Studio/ArkClash/commit/fe13a147f0535eace05d02717a49dde8150d9b1d)), closes [#155](https://github.com/VOD-Studio/ArkClash/issues/155)
* **ui:** 按工具 v3 重构运行、局域网共享与主题页面 ([d0009bb](https://github.com/VOD-Studio/ArkClash/commit/d0009bb4d8d76e6703c7e0ce50cc55e44d1bc99c))
* **ui:** 按工具 v3 重构连接、请求、DNS 与日志页面 ([9c97ce9](https://github.com/VOD-Studio/ArkClash/commit/9c97ce95b17aff7cb68706e749e0b3a02c66dc6a)), closes [#156](https://github.com/VOD-Studio/ArkClash/issues/156)
* **ui:** 接入设计稿「粗线圆润」图标集，AppGlyph 优先使用 ([042908d](https://github.com/VOD-Studio/ArkClash/commit/042908d15c59fda6129c30e4f126ea5812263a78))
* **ui:** 搜索框收起时向左缩回后渐隐，右端圆键再渐显 ([f5f57f4](https://github.com/VOD-Studio/ArkClash/commit/f5f57f42832d0e20ee6c733cb7c9112818a38af8))
* **ui:** 新增标题栏原地展开的搜索组件 ([7c025f8](https://github.com/VOD-Studio/ArkClash/commit/7c025f8733e0eb9140d8daa48378d48524db7d0c))
* **ui:** 新增规则测试页与流量统计页 ([d78a08c](https://github.com/VOD-Studio/ArkClash/commit/d78a08c2f2368427b19407fe43bcabc625a223ab)), closes [#157](https://github.com/VOD-Studio/ArkClash/issues/157)
* **ui:** 标题栏搜索展开收起按录屏逐帧时序重做 ([a80c184](https://github.com/VOD-Studio/ArkClash/commit/a80c184f83cec47ba543ffc526b73b4edd63975d))
* **ui:** 添加桌面代理服务卡片 ([#162](https://github.com/VOD-Studio/ArkClash/issues/162)) ([62f5afb](https://github.com/VOD-Studio/ArkClash/commit/62f5afbe3591483da59de2db19d51aaf8e69118e))
* **ui:** 眼罩凹槽和未连接态配色对齐设计稿，珍珠蓝白底、冷灰蓝数字和徽章 ([4aecdc1](https://github.com/VOD-Studio/ArkClash/commit/4aecdc1dff116f1b557a8436530b559f6fac7bb2))
* **ui:** 统一仪表盘详情卡片入口指示 ([7268689](https://github.com/VOD-Studio/ArkClash/commit/7268689b920c9f77d575111dc814b6e95150bee4))
* **ui:** 统一全应用源文件查看与编辑器的高亮、视觉与性能体验 ([edd839b](https://github.com/VOD-Studio/ArkClash/commit/edd839b55e005056aec907166080da3963460e78))
* **ui:** 背景色晕漂移加快加大，流动肉眼可见 ([42713ed](https://github.com/VOD-Studio/ArkClash/commit/42713edf3af2d38349bf9ab5103e41edefc8923c))
* **ui:** 节点抽屉每行对齐设计稿，名称独占一行、倍率提成标签、对勾挪到徽章角上 ([bf259e6](https://github.com/VOD-Studio/ArkClash/commit/bf259e638c189081bff3fdc164a9041d26af4efa))
* **ui:** 菜单与剩余图标也走所选图标集 ([84caba1](https://github.com/VOD-Studio/ArkClash/commit/84caba1b14a8bc99febcd7992c93a38675f0d935))
* **ui:** 记录卡按压加点光源，长按弹起到 1.015，新行带缩放落入 ([9d4c670](https://github.com/VOD-Studio/ArkClash/commit/9d4c6708327c530508f4e871435125930e938220))
* **ui:** 调整仪表盘出口内网卡片为整行布局 ([6038303](https://github.com/VOD-Studio/ArkClash/commit/60383031a73a1c86413ad68a928f0eea769aa135))
* **ui:** 连接 / 请求 / DNS 的菜单与确认弹窗按设计稿 ([2393e20](https://github.com/VOD-Studio/ArkClash/commit/2393e209357841da5a6a01f9a6a3090dcb4e52a3))
* **ui:** 重构备份与恢复、关于页及贡献者回顾动效 ([06787c3](https://github.com/VOD-Studio/ArkClash/commit/06787c307e23e1388c0b8f69baf9ed227d6ef238))
* **ui:** 重构网络、DNS 与测速订阅、内核资源整合页 ([c823b49](https://github.com/VOD-Studio/ArkClash/commit/c823b498be82e7b961b50d596c0c7d68d3b6eb95))
* **ui:** 重构附加规则编辑与五类扩展列表页 ([00fd5af](https://github.com/VOD-Studio/ArkClash/commit/00fd5af926198d8ab73739a561590bafc98712ba))
* **ui:** 首页出站模式做成卡片列表里的第一张卡 ([297b297](https://github.com/VOD-Studio/ArkClash/commit/297b297d21ebaca12a7b1394daab55540e84bbd2))
* **ui:** 首页背景改成局部流动晕染，连上时从眼罩位置晕开 ([1dbbc71](https://github.com/VOD-Studio/ArkClash/commit/1dbbc711a832fa9683f9e59e521873143918bd3d))
* **ui:** 首页节点行把倍率提成标签，延迟收成胶囊放到状态行 ([699a466](https://github.com/VOD-Studio/ArkClash/commit/699a466e5d6e1346c6a172a8d7dfdc078ea4485f))


### 体验优化

* **core:** 约束 Go 堆上限、缓存默认网络句柄并补充进程 PSS 采样 ([0e58783](https://github.com/VOD-Studio/ArkClash/commit/0e58783d7a521347ee7fd3ba2ca4ae92f52f0f2f))
* **editor:** 支持源码编辑器独立子进程隔离并补齐 ArkWeb 卸载释放 ([a46596b](https://github.com/VOD-Studio/ArkClash/commit/a46596b562522d105e5f42780e9b9033c86ba6a2))
* **home:** 服务检测没有进行中的项时不换 busyIds ([fa13f7b](https://github.com/VOD-Studio/ArkClash/commit/fa13f7bb7b732e352160ddc0a4b40ff72ed6cdb0))
* **home:** 模式分段用定高容器隔断测量 ([0112bf5](https://github.com/VOD-Studio/ArkClash/commit/0112bf54de0798e86a213907cae337fdd1fc69f4))
* **home:** 眼罩配色按是否随连接状态拆开缓存 ([257441b](https://github.com/VOD-Studio/ArkClash/commit/257441b5beedad44ffe9f9d10881023a93d16831))
* **home:** 眼罩静态图层改用渲染组缓存 ([63998dd](https://github.com/VOD-Studio/ArkClash/commit/63998dd521a8909b6f245892da6b8f0874887cd4))
* **home:** 连接状态切换时首页卡片隔帧跟上 ([3ba0e16](https://github.com/VOD-Studio/ArkClash/commit/3ba0e1661eab51a366e1700be301bc7b8f87f43b))
* **home:** 首页尺寸监听改用 onSizeChange ([56e849d](https://github.com/VOD-Studio/ArkClash/commit/56e849d12d9df7e6a6d5641308c524c221389174))
* **home:** 首页持续动效限制帧率 ([9d59054](https://github.com/VOD-Studio/ArkClash/commit/9d59054d346c9ff29c6b5a11ee5c3ef28919abc6))
* **tools:** 贡献回顾改用 RenderNode 与单图集 120fps 渲染 ([d3585af](https://github.com/VOD-Studio/ArkClash/commit/d3585afcf7d47f7b3f2257664adaefb51e238f48))
* **ui:** 优化切换到代理页的渲染掉帧 ([3360f2d](https://github.com/VOD-Studio/ArkClash/commit/3360f2d35a7d2009513c24ecd93200231d1c29e8))
* **ui:** 离页释放诊断与头像缓存并将首页内存卡改用 PSS 口径 ([64a2222](https://github.com/VOD-Studio/ArkClash/commit/64a22220ec3e4f088204b2908aa46e43ae5dfc2b))


### 问题修复

* **backup:** 修复管理云空间空白跳转并接入真实端云文件同步 ([fe96a9f](https://github.com/VOD-Studio/ArkClash/commit/fe96a9fea508c4a6637d7f42b328c1e6bd084919))
* **backup:** 忽略端云同步粘性完成回调并修正未备份文案 ([96531c5](https://github.com/VOD-Studio/ArkClash/commit/96531c5206c83d49230c8523eef6cbcad521f112))
* **backup:** 覆写云端归档失败时回滚旧备份并清理残留 ([2eff8c1](https://github.com/VOD-Studio/ArkClash/commit/2eff8c139d01862ee86bd2672451a967332e0be4))
* **core:** 停机阶段延后注销用量关闭观察者以计入收尾流量 ([d32845e](https://github.com/VOD-Studio/ArkClash/commit/d32845e9688124f27f8956bbcfd274b74db2b021))
* **home:** 卡片全关时隐藏空面板并铺满短面板底色 ([0825f45](https://github.com/VOD-Studio/ArkClash/commit/0825f452b7c8dbe1c1d8be18a65cf567899a71a3))
* **home:** 已连接路由更新时保留出口结果避免反复回退骨架屏 ([1d2fd81](https://github.com/VOD-Studio/ArkClash/commit/1d2fd81043153ea2ca1251df3ce0a62089aff594))
* **profiles:** 为配置卡长按二级菜单启用堆叠展开动画并统一菜单样式 ([8b06a81](https://github.com/VOD-Studio/ArkClash/commit/8b06a81cfd3614956c918824090c9a4f04b70904))
* **profiles:** 未转发时通过系统网络下载订阅 ([b7f0fbb](https://github.com/VOD-Studio/ArkClash/commit/b7f0fbbc421f7336a0fd811a8633272e2e50c803))
* **proxies:** 代理分组卡高度调整为 64vp 对齐配置页卡片 ([f00c388](https://github.com/VOD-Studio/ArkClash/commit/f00c38834294a061718da927ed02a7b86f6fbe30))
* **proxies:** 代理组吸顶浮起恢复阴影替代细边框 ([f18d54e](https://github.com/VOD-Studio/ArkClash/commit/f18d54e1c1896cf98eaceb683a1b0d4ff89bd7a9))
* **proxies:** 分组卡去阴影并调整间距为 8vp 对齐配置页 ([d324fad](https://github.com/VOD-Studio/ArkClash/commit/d324fad6b595ec452bfda2f9bafac12d5e1adb50))
* **proxies:** 预热选中配置代理快照并消除切页 Empty 与骨架屏闪烁 ([3a210d7](https://github.com/VOD-Studio/ArkClash/commit/3a210d754c78c25fe6ef67d40506895c036e029f))
* **run:** 优化画中画预览文案、小窗排版与回前台自动收起 ([2449349](https://github.com/VOD-Studio/ArkClash/commit/2449349aedfebef69da18288fbd4d87825bfd233))
* **theme:** 修复跟随系统切换睡眠模式时主题调色板反色 ([856f64f](https://github.com/VOD-Studio/ArkClash/commit/856f64f1fb9848064c203724a560a55564f2fa81))
* **theme:** 切换睡眠模式时刷新代理分组标题等自建节点的配色 ([4773002](https://github.com/VOD-Studio/ArkClash/commit/4773002692eb306bc7155b3a7729aafa81f76ae9))
* **theme:** 恢复主题页沉浸光感三档选择 ([a50ea44](https://github.com/VOD-Studio/ArkClash/commit/a50ea4407ed95102e17db185da94e5f38f956277))
* **tools:** 修复规则测试页布局、时间线高度与结果刷新 ([2f5bde7](https://github.com/VOD-Studio/ArkClash/commit/2f5bde723058973c4ba33e7bd143ce5837786fa9))
* **tools:** 修正预发布版本 SemVer 比较、切通道清缓存与夏令时分柱边界 ([1e7cc06](https://github.com/VOD-Studio/ArkClash/commit/1e7cc0654f19e12cebb0eb3c124d3ee0295ad5b0))
* **tools:** 对齐规则测试时间线末项文字左缘 ([698f43b](https://github.com/VOD-Studio/ArkClash/commit/698f43bf77526d17141026450e34ceb679a5dd8f))
* **tools:** 日志入口跟随「记录日志」开关即时显示与隐藏 ([59668eb](https://github.com/VOD-Studio/ArkClash/commit/59668ebcdf01c1ff07654140004561f648781c58))
* **tools:** 流量统计页顶部对齐并修复时间范围切换不刷新 ([2933b76](https://github.com/VOD-Studio/ArkClash/commit/2933b76c2e52459cc2cd16d1f3830c948fc1854b))
* **tools:** 贡献回顾柔光改用径向渐变，去掉叠圆产生的色带 ([ae5c2c1](https://github.com/VOD-Studio/ArkClash/commit/ae5c2c15d1dfa2fdb283bcc1a8e383e8ae294a42))
* **tools:** 贡献者数字按累计显示，回顾声音默认打开，详情卡排版 ([bab3811](https://github.com/VOD-Studio/ArkClash/commit/bab38119a11feff31837d9bce859cbc92e757e48))
* **tools:** 预发布通道按 SemVer 选最高非草稿版本 ([64c9368](https://github.com/VOD-Studio/ArkClash/commit/64c9368819857b071df80097cd13776855a61cec))
* **ui:** 主题页分段选中项不随设置刷新；页签与设置接入可切换的图标集 ([bc5490a](https://github.com/VOD-Studio/ArkClash/commit/bc5490a8c1c15d3cb3875269b4aabae33c40fe70))
* **ui:** 二级页进入时右上角操作键不再延迟淡入 ([78c2297](https://github.com/VOD-Studio/ArkClash/commit/78c22977505fbeef3796f57df2795fd67aeef961))
* **ui:** 代理组吸顶快速回滚不再被剪切 ([d070385](https://github.com/VOD-Studio/ArkClash/commit/d070385be5a59447834b820c7dd5161bed8ef97a))
* **ui:** 代理页搜索改为标题栏原地展开 ([6260fd7](https://github.com/VOD-Studio/ArkClash/commit/6260fd79fa938f2964c16cee5fade4fa64eb1b70))
* **ui:** 保留首页服务状态刷新期间旧读数 ([5807e2a](https://github.com/VOD-Studio/ArkClash/commit/5807e2aebe2e335529c3a39c267eca4c9eee7ee2))
* **ui:** 修复代理页下拉菜单交互并统一全应用更多菜单 ([f25998a](https://github.com/VOD-Studio/ArkClash/commit/f25998a8a6db92a833535fa466b0b5fe13cebc0b))
* **ui:** 修复仪表盘编辑态视觉过渡异常 ([afd6805](https://github.com/VOD-Studio/ArkClash/commit/afd6805d628541edabcbb0791826c633e9e85458))
* **ui:** 修复叶徽章动态切换尺寸后裁切与偏心 ([71e83d1](https://github.com/VOD-Studio/ArkClash/commit/71e83d1c3b81f83fa3824f6877818c4ad74b7187))
* **ui:** 修复带格式参数资源解析导致的连接详情闪退 ([c8367f9](https://github.com/VOD-Studio/ArkClash/commit/c8367f9d35b74180f53af4809e325d5e94b31d40))
* **ui:** 全仓库半模态抽屉统一启用连续滚动高度 ([0dafc06](https://github.com/VOD-Studio/ArkClash/commit/0dafc0648001e300d4e186855aa83804f54337eb))
* **ui:** 共用空状态改为设计规范的插画版，请求菜单勾放右边 ([c5244f0](https://github.com/VOD-Studio/ArkClash/commit/c5244f053542a935931e640e3c8fd59be5cd44f2))
* **ui:** 其余列表页的搜索改为标题栏原地展开 ([b713ae6](https://github.com/VOD-Studio/ArkClash/commit/b713ae6c5cb1b3c548a55913b25653133ab9f5d9))
* **ui:** 其余页面保存或忙碌时不再整块置灰 ([76cb2ea](https://github.com/VOD-Studio/ArkClash/commit/76cb2ea196ee15ea07842a95b32e7a4fafd70eef))
* **ui:** 切换主题色后首页标题栏不再丢失 ([95b1f1a](https://github.com/VOD-Studio/ArkClash/commit/95b1f1af599c92788319a3cbf90fcf249c00a691))
* **ui:** 去掉图标外的着色圆角底块，只留着色图标 ([824bebb](https://github.com/VOD-Studio/ArkClash/commit/824bebb29e2fd76a97669c2464e0e024cced3a67))
* **ui:** 台湾节点与国旗展示回退为中国国旗 ([defec69](https://github.com/VOD-Studio/ArkClash/commit/defec6979c63ce283bd3b90d391aa5c8815eff29))
* **ui:** 固定仪表盘代理组卡状态尺寸 ([add2012](https://github.com/VOD-Studio/ArkClash/commit/add201218f8ac14c5242dd1b60934dbdda236a1a))
* **ui:** 固定仪表盘状态卡片外框尺寸 ([8cf6b6c](https://github.com/VOD-Studio/ArkClash/commit/8cf6b6ca92c18067f8baadf74a9b36bf73b3ce2d))
* **ui:** 复用首页代理组行对象避免切换配置后失联 ([97e39c2](https://github.com/VOD-Studio/ArkClash/commit/97e39c213730d709b1f2183c1e85d5e102b5ea4c))
* **ui:** 多档位半模态抽屉拖动时连续更新内容高度 ([3c7a774](https://github.com/VOD-Studio/ArkClash/commit/3c7a774c00d21158f99b62e24dcabf11ebedb0bc))
* **ui:** 扩展页行名与图标、内核与备份页图标按设计稿 ([2958724](https://github.com/VOD-Studio/ArkClash/commit/29587247c1501dcb912f5c007105ad177fa7bf7a))
* **ui:** 折叠代理组标题改用整行排版 ([d8bc5ad](https://github.com/VOD-Studio/ArkClash/commit/d8bc5ad0b076f7e5b6a71ef16dea2f31521c9ec7))
* **ui:** 按生效配置展示代理组顺序 ([3c3517c](https://github.com/VOD-Studio/ArkClash/commit/3c3517cc3bdfeff38abbe845bd7d69795585beb1))
* **ui:** 搜索展开时 ✕ 落在 ⋯ 原位，其余按钮先淡出，✕ 从框内弹出 ([fc1e3fc](https://github.com/VOD-Studio/ArkClash/commit/fc1e3fc8f825eee3c55e5c91f5ebac03893f66ac))
* **ui:** 替换首页卡片区冷启动转圈为骨架 ([15a57ad](https://github.com/VOD-Studio/ArkClash/commit/15a57ad49994cb45ee06f3909f3dffbf0731c7c9))
* **ui:** 消除代理组展开收起时的闪烁 ([e3e16d1](https://github.com/VOD-Studio/ArkClash/commit/e3e16d1e8307a4ade37fc120afe2fb4beb1ce2e0))
* **ui:** 消除仪表盘首屏状态切换抖动 ([f213411](https://github.com/VOD-Studio/ArkClash/commit/f213411535deaa4cb29272a292e176337f7a81a8))
* **ui:** 消除首页节点抽屉状态切换抖动 ([cfaa18e](https://github.com/VOD-Studio/ArkClash/commit/cfaa18e24f7def9b852cd2f3d8418f29d7169f7d))
* **ui:** 用独立状态提前唤醒代理页，避免打断页签滑动动画 ([2acf8b2](https://github.com/VOD-Studio/ArkClash/commit/2acf8b298a4c809f751518fb4aac78ac532e311b))
* **ui:** 眼罩凹槽内阴影改成分层描边叠出的柔和渐变，去掉内缘一圈硬边 ([2a393f8](https://github.com/VOD-Studio/ArkClash/commit/2a393f85084847434538de8e711c31da6bb60a81))
* **ui:** 网络页按设计稿去掉 VPN 总开关、访问控制入口与 MIPS 栈 ([4fc8810](https://github.com/VOD-Studio/ArkClash/commit/4fc88106d444cb2093702a9732083f423dc0661a))
* **ui:** 菜单图标补全贴纸风格并跟随深浅色主题错误色 ([12d0b28](https://github.com/VOD-Studio/ArkClash/commit/12d0b2896b5c8bf412c9379ad897dd7d5951dfbd))
* **ui:** 记录卡按压缩到 0.97 并用弹簧回弹 ([9f64b69](https://github.com/VOD-Studio/ArkClash/commit/9f64b69b31400a5c3e426f7ab50f969a71d31274))
* **ui:** 记录行与详情抽屉对齐工具 v3 设计稿 ([df83561](https://github.com/VOD-Studio/ArkClash/commit/df8356194e5f3b22e581783aaf0f5847e4d938ac))
* **ui:** 记录行主机名按设计稿 16/600，默认 80、443 端口不显示 ([ccf6e55](https://github.com/VOD-Studio/ArkClash/commit/ccf6e55b78ff5f3e1e658e3b6c0451271482f772))
* **ui:** 设置页保存时不再把所有控件置灰闪动；扩展里的图标集改名图标库 ([82b3bc6](https://github.com/VOD-Studio/ArkClash/commit/82b3bc6e80fb2d3c8dd4e060f356103f77c24367))
* **ui:** 请求页「回到最新」改为悬浮胶囊，与日志、DNS 页一致 ([9945f64](https://github.com/VOD-Studio/ArkClash/commit/9945f64b1a386ba781fc70a29fce053a62a92619))
* **ui:** 连接时背景只淡入不缩放，去掉像方形在扩散的矩形边 ([36f7af2](https://github.com/VOD-Studio/ArkClash/commit/36f7af234c019d5cb69ef15f746ae7e702ccf9f3))
* **ui:** 通过页面主题更新原生菜单配色 ([0b9c4dd](https://github.com/VOD-Studio/ArkClash/commit/0b9c4ddd3b4b80f42ebe3a2cdf23aeeff8a9fc12))
* **ui:** 首页拖动卡片后完成按钮和移除键不再闪 ([514f5dd](https://github.com/VOD-Studio/ArkClash/commit/514f5ddf833ac6f81f2a4178e66b979d25e82919))

## [0.6.9](https://github.com/VOD-Studio/ArkClash/compare/v0.6.8...v0.6.9) (2026-12-04)


### 修复

* **diagnostics:** 诊断头补齐安装包与签名信息，崩溃事件记函数偏移与内核构建号 ([1a61221](https://github.com/VOD-Studio/ArkClash/commit/1a61221f3da4d1b249b04837ad373daa9d747014))
* **profiles:** 直连订阅请求同样写入运行事件并记录系统错误码 ([6b8bb93](https://github.com/VOD-Studio/ArkClash/commit/6b8bb931f3e783529994ed8eec6597d6f0c365a4))
* **toolchain:** TLS 辅助函数不再覆盖调用方存在栈指针下方的帧指针 ([9600aee](https://github.com/VOD-Studio/ArkClash/commit/9600aee54647e402e35f9891cfe930b5626d1bc8))

## [0.6.8](https://github.com/VOD-Studio/ArkClash/compare/v0.6.7...v0.6.8) (2026-12-04)


### 新增

* **core:** Go 崩溃原文另存到沙箱并支持调试包触发崩溃测试 ([8ef420d](https://github.com/VOD-Studio/ArkClash/commit/8ef420d1039869be824c93823e7b30dc775e7af6))
* **core:** 内核启动、热切换与隧道生命周期写入落盘事件日志 ([9946ef4](https://github.com/VOD-Studio/ArkClash/commit/9946ef4207df1954c1fe450d2737b32cfa94ae0e))
* **core:** 日志脱敏改为可开关并保留已知模板参数 ([d366698](https://github.com/VOD-Studio/ArkClash/commit/d3666988f28928820bcdc93c60fb3f260048dc94))
* **ui:** 导出诊断时选择脱敏导出或导出原文 ([cc4aa01](https://github.com/VOD-Studio/ArkClash/commit/cc4aa012c2c7c1603a6356f1c0a1d1287c8d05cd))
* **ui:** 日志页加入脱敏显示开关 ([78bdc58](https://github.com/VOD-Studio/ArkClash/commit/78bdc582ef539234897ae9f419826ad3dbf094b6))
* **ui:** 日志页新增运行事件视图与格式化详情 ([c0fdefd](https://github.com/VOD-Studio/ArkClash/commit/c0fdefd9f0239dc84f7a51f78309d66d90d6bfa3))
* **ui:** 运行事件显示内核与进程崩溃原因 ([e2de980](https://github.com/VOD-Studio/ArkClash/commit/e2de980d150fdbaa6b0fc26bf3d9b5ed879aa675))
* 日志新增落盘运行事件与崩溃原因，修复启动卡住后宿主状态未知 ([802655b](https://github.com/VOD-Studio/ArkClash/commit/802655bfd36dba7ed8d1a07cab194aaf3a53473b))
* 界面与 VPN 扩展写入落盘运行事件 ([d754d6b](https://github.com/VOD-Studio/ArkClash/commit/d754d6b5122bc92edaec4906f3289200463d05d7))


### 修复

* **core:** 开启脱敏时结构化字段同样抹掉 IP ([094012c](https://github.com/VOD-Studio/ArkClash/commit/094012c5bb0cca6752a481b8283624fd12d5d309))
* **ui:** 可切换标题的按压高亮与顶部圆键同高 ([8532a8c](https://github.com/VOD-Studio/ArkClash/commit/8532a8c06589950ca370b392d3836e3aaab074c7))
* **ui:** 开启脱敏后导出诊断和复制详情补做已缓存内核日志脱敏 ([a9cdbbe](https://github.com/VOD-Studio/ArkClash/commit/a9cdbbe5b335224201b49af24dda671a634011a5))
* **ui:** 脱敏开关切换时重建内核日志列表并修正 IPv6 规则误伤符号 ([e0f354d](https://github.com/VOD-Studio/ArkClash/commit/e0f354dbb5634381a6ab927565893b7418da88ad))
* **vpn:** 启动卡住时清理超时即结束宿主进程，避免界面一直无法确认状态 ([1ec787e](https://github.com/VOD-Studio/ArkClash/commit/1ec787eeaecf420fef6f855473555122f76c88dd))

## [0.6.7](https://github.com/VOD-Studio/ArkClash/compare/v0.6.6...v0.6.7) (2026-12-04)


### 修复

* **core:** HttpRequest 返回前汇合在途 DialContext 协程消除竞态 ([3dd177a](https://github.com/VOD-Studio/ArkClash/commit/3dd177a08c8171c6e9b4c10f810423215b10b633))
* **core:** 收紧异步 provider 回调登记顺序并补充 Gist 订阅全链路测试 ([b6d7841](https://github.com/VOD-Studio/ArkClash/commit/b6d7841fcba07420dad7e28892210e1045036ab4))
* **core:** 未缓存的远程 HTTP provider 改为后台异步加载避免启动超时 ([b1351ae](https://github.com/VOD-Studio/ArkClash/commit/b1351ae35f340a91b46b772a677ecc1856cd1710))
* **core:** 本地缓存损坏或截断的 HTTP provider 同样延后至后台加载 ([cbc0248](https://github.com/VOD-Studio/ArkClash/commit/cbc02487e7bb8a1d8a18a0d95d00400df5c37737))
* **core:** 订阅刷新失败在内核日志记录脱敏错误类别便于排查 ([6d4048d](https://github.com/VOD-Studio/ArkClash/commit/6d4048d2527e43726f127183decb5911082fec3f))
* **ui:** 兼容配置 YAML 锚点合并键并在启动超时日志记录卡住阶段 ([4a2f140](https://github.com/VOD-Studio/ArkClash/commit/4a2f14074213b697d7404ccda4ef6c726741d103))
* **ui:** 启动阶段诊断标记改为异步写入避免阻塞 ArkTS 主线程 ([91b643f](https://github.com/VOD-Studio/ArkClash/commit/91b643fbffe3d411e63217d99ddec1e0113161c6))
* 异步加载未缓存远程 provider 避免启动超时，补充诊断与交流群入口 ([b185055](https://github.com/VOD-Studio/ArkClash/commit/b18505527cc4ef85e991fe256588d9d6c0438b1d))

## [0.6.6](https://github.com/VOD-Studio/ArkClash/compare/v0.6.5...v0.6.6) (2026-12-02)


### 修复

* **core:** 代理集合更新时推送界面事件并补充未连接加载测试 ([515e22a](https://github.com/VOD-Studio/ArkClash/commit/515e22a450e9ac1a965779902a8a74b8ba1d8259))
* **core:** 兼容桌面端配置中的不安全 provider 路径与受限字段 ([d4e7b6b](https://github.com/VOD-Studio/ArkClash/commit/d4e7b6bc7285006a2c35aca4db2fe3df63f676dc))
* **core:** 内置 HTTP 请求改走规则拨号避免 provider 首次加载被拦截 ([dbf61b4](https://github.com/VOD-Studio/ArkClash/commit/dbf61b4b15e387ccf13320c87e776833c3b3f488))
* **core:** 启用控制面板时清理配置端口同步预留 9090 ([5465aab](https://github.com/VOD-Studio/ArkClash/commit/5465aab45e9c883fc2dfa81fe578fc67d3483a74))
* **geodata:** 内置全套 Geo 数据库并压缩 HAP 体积 ([0a02b77](https://github.com/VOD-Studio/ArkClash/commit/0a02b77434a920cc1a8429ec305c6048d9767dfc))
* **ui:** 代理集合更新时自动刷新节点页并允许未连接时手动刷新 ([c65b10a](https://github.com/VOD-Studio/ArkClash/commit/c65b10a581f8bcf5309c38b5a53fda383a68c65a))
* **ui:** 内核启动失败时持久化脱敏诊断并在日志页展示导出 ([640ed76](https://github.com/VOD-Studio/ArkClash/commit/640ed76aebc19abb2dd63411c89c868f00cdf7f9))
* **ui:** 去掉无详情错误提示末尾多余的冒号 ([3e126e4](https://github.com/VOD-Studio/ArkClash/commit/3e126e406570fe89f47c165ba540c70f2f98bd74))
* 修复代理集合加载、配置兼容、启动诊断与全量 Geo 打包 ([6bf7e7f](https://github.com/VOD-Studio/ArkClash/commit/6bf7e7fb23dd232dbefbaec8b4f226de3512699d))

## [0.6.5](https://github.com/VOD-Studio/ArkClash/compare/v0.6.4...v0.6.5) (2026-12-02)


### 新增

* **client:** 按安装包能力适配平板/PC 应用选择器与更新源 ([5d42c63](https://github.com/VOD-Studio/ArkClash/commit/5d42c6379488a69a273f5bbc1639be17c80c8d65))
* **client:** 支持设备自适应后台保活、通知栏断开与启动自动连接 ([73ca2f3](https://github.com/VOD-Studio/ArkClash/commit/73ca2f30c7917c0d31070ce083d2922d7c8c9b2c))
* **client:** 新增运行设置页、设备自适应后台保活与平板/PC 兼容 ([cc1a7b5](https://github.com/VOD-Studio/ArkClash/commit/cc1a7b5eae4ba946020f3583789503d4b5aa4252))
* **ui:** 按实机通知样式对齐运行页后台保活预览卡片 ([c455c0c](https://github.com/VOD-Studio/ArkClash/commit/c455c0c0b3ba7e35c9896e1170eb36734310c743))
* **ui:** 按设计稿对齐运行页预览卡片、状态点与工具页入口 ([6edb977](https://github.com/VOD-Studio/ArkClash/commit/6edb9779c93c1a7764309a268491972bd2cc1e87))
* **ui:** 新增运行设置页并从网络页迁出后台保活 ([ca68b8a](https://github.com/VOD-Studio/ArkClash/commit/ca68b8a271b7104d6148f29dfb261014a1b5a170))


### 修复

* **ui:** 兼容平板与 PC 自由多窗布局并懒加载可选系统能力 ([146087c](https://github.com/VOD-Studio/ArkClash/commit/146087c13f6a8f41e40acbedd39ae0afa68ea841))
* **vpn:** 断开遇内核锁存清理失败时升级停止扩展进程以解除死锁 ([c9eae67](https://github.com/VOD-Studio/ArkClash/commit/c9eae6788e575e3da5e284dd699cc31bd6ca214f))


### 重构

* **ui:** 精简运行页并移除系统实况窗不支持的通知栏断开按钮 ([14a1782](https://github.com/VOD-Studio/ArkClash/commit/14a178291c092304a09a2cc115c4f5dd7ea761c1))

## [0.6.4](https://github.com/VOD-Studio/ArkClash/compare/v0.6.3...v0.6.4) (2026-11-28)


### 新增

* improve added rules editor ([77f9a54](https://github.com/VOD-Studio/ArkClash/commit/77f9a54d6953dffab08e736aa64d6b0cb8d42493))
* **profiles:** 订阅支持 Base64 与纯分享链接列表 ([b7a7f5a](https://github.com/VOD-Studio/ArkClash/commit/b7a7f5aaf278e8df996b2d8e9ed771fadee7a632)), closes [#129](https://github.com/VOD-Studio/ArkClash/issues/129)
* **ui:** 应用访问控制支持从已安装应用中选择 ([88e64cb](https://github.com/VOD-Studio/ArkClash/commit/88e64cb76a65ac6d3a82b30d82216f907a3a81d2))
* **ui:** 按新设计重做访问控制页 ([55a54a2](https://github.com/VOD-Studio/ArkClash/commit/55a54a201f7c434b598da1cc2035c16794a085b9))
* **ui:** 按界面范式重新设计脚本页 ([a41a47b](https://github.com/VOD-Studio/ArkClash/commit/a41a47b25e36373c477b90c48fc4298b388de1bf))
* **ui:** 新增独立应用访问控制页、常用目录与批量导入导出 ([9ed1b35](https://github.com/VOD-Studio/ArkClash/commit/9ed1b35432498a85af676c575d70d520e30308a7))
* **ui:** 重新设计应用访问控制的离开确认抽屉 ([d35e1fd](https://github.com/VOD-Studio/ArkClash/commit/d35e1fd3ea07c27e2e500295aa9423f926209703))
* **ui:** 重新设计配置详情抽屉 ([9ddf9c1](https://github.com/VOD-Studio/ArkClash/commit/9ddf9c13ea2ac1b844f7d54fcfc6490035ecbd78))
* **ui:** 重新设计附加规则的删除确认抽屉 ([76e5f31](https://github.com/VOD-Studio/ArkClash/commit/76e5f316e3e7a11c24288f70f4ca5c9a28557330))
* **vpn:** 支持分应用访问控制双名单与白名单模式 ([1c75940](https://github.com/VOD-Studio/ArkClash/commit/1c7594016408200f8b5009345ce23b223f1a8731))
* 应用访问控制双名单、内核分层重构与订阅格式兼容 ([cccc619](https://github.com/VOD-Studio/ArkClash/commit/cccc61992a48ec2d19923ed1a7b60ccfb22c9d96))


### 修复

* **ci:** 修复 lint.sh 子 shell 在 || failed=1 下忽略前置命令失败 ([7693750](https://github.com/VOD-Studio/ArkClash/commit/7693750b408a45c58889b897330f16218271b026))
* **client:** 关闭 controller WebSocket 心跳，消除每分钟断线导致的速度曲线断档 ([ac852d8](https://github.com/VOD-Studio/ArkClash/commit/ac852d81c5dd5858cad9f6148141f00c6e4eb727))
* **client:** 连接确认不再要求业务入口已打开 ([e5395fd](https://github.com/VOD-Studio/ArkClash/commit/e5395fd803256e570e3596a8ccd27d2d5feee1d0)), closes [#131](https://github.com/VOD-Studio/ArkClash/issues/131)
* **client:** 连接途中不再闪回未连接 ([809fb42](https://github.com/VOD-Studio/ArkClash/commit/809fb42d2fb0cb5795bcbaa2e1e1282b3b252c8c))
* **core:** 修复 fetch 与 prefetch 路径检查及预下载的数据竞态 ([d3ed2f3](https://github.com/VOD-Studio/ArkClash/commit/d3ed2f35a85c549b558d74924542b38cd29d2f3c))
* **ui:** 仅代理所选清空后也能保存和返回 ([1e09c6e](https://github.com/VOD-Studio/ArkClash/commit/1e09c6ea15ddac9fa1261f20720c5e1080f3c6ea))
* **ui:** 仪表盘切回后出口 IP 不再停在加载 ([ca4b43f](https://github.com/VOD-Studio/ArkClash/commit/ca4b43f816c84e61a87f31c2086448ebc2bda91c))
* **ui:** 修复应用访问控制页编译错误 ([f0eab17](https://github.com/VOD-Studio/ArkClash/commit/f0eab17e9050679c802f8971c60a0959448f802e))
* **ui:** 按真机反馈修正访问控制页 ([ea77f6e](https://github.com/VOD-Studio/ArkClash/commit/ea77f6eb5e2a0b3559f7593146e374a9c39a82d1))
* **ui:** 按真机验收修正附加规则空状态和两个抽屉 ([b7f8b6c](https://github.com/VOD-Studio/ArkClash/commit/b7f8b6cd3d7b3b6b999b022774ff279d3edf3b57))
* **ui:** 访问控制模式改叫白名单 / 黑名单 ([e24cec4](https://github.com/VOD-Studio/ArkClash/commit/e24cec486d9ed7a097c3fc92f7addb2223c5a4dc))


### 性能

* **core:** reuse unchanged rule providers on reload ([947ba0a](https://github.com/VOD-Studio/ArkClash/commit/947ba0a7f12a8dce3ea629f4aa247fb9dcf68587))


### 重构

* **core:** 为 OHOS 平台文件添加 ohos 构建标签并补全宿主 go vet ([bd7b5f3](https://github.com/VOD-Studio/ArkClash/commit/bd7b5f32bd753a99d1958e515c6aec5cbe0a4bc9))
* **core:** 升格 cmd 入口并扩展全包架构门禁 ([7cba090](https://github.com/VOD-Studio/ArkClash/commit/7cba090bddb69e34e8b74b34e39cf5583a0affbc))
* **core:** 将 lib.go 收口为纯转发入口 ([cdc85fe](https://github.com/VOD-Studio/ArkClash/commit/cdc85fe78a62751371362902d1171e2797b6ed3e))
* **core:** 扩展 internal/ctrl 并抽出 ruletunnel、probe 与 subfetch ([d388f6c](https://github.com/VOD-Studio/ArkClash/commit/d388f6c7692557b34e7a5829ff36799a79a14f50))
* **core:** 抽出纯引擎 internal/proxylink 与 internal/ruleset ([e8e71c3](https://github.com/VOD-Studio/ArkClash/commit/e8e71c380a1475a87cb6f5fa86935891e89439d8))
* **core:** 抽出零 core.mu 子系统 internal/providers 并拆分单测与集成测试 ([1db5cce](https://github.com/VOD-Studio/ArkClash/commit/1db5cce3ce3ff6b794c56a70e79e830ef1992b2f))
* **core:** 抽出零 mihomo 控制面辅助包 internal/ctrl ([a60eb53](https://github.com/VOD-Studio/ArkClash/commit/a60eb538eafb3a6bd03316e7dd9ddcec0d02d508))
* **core:** 拆分 api.go 并收口 C ABI 导出到 lib.go ([50e5b32](https://github.com/VOD-Studio/ArkClash/commit/50e5b3259d0b8cebe825c2e998ed7b295389cbfc))
* **core:** 拆分核心引擎 engine 与控制面 api 包 ([30264ab](https://github.com/VOD-Studio/ArkClash/commit/30264ab56b158a84a0e1192fd6518569bbe09421))
* **core:** 收口 ReloadTx 事务与统一配置回滚失败策略 ([ee7e034](https://github.com/VOD-Studio/ArkClash/commit/ee7e0346beef24e86362e192346d11bed11d2437))
* **core:** 收口核心状态机到 coreEngine 与两层只读快照 ([7dc3eea](https://github.com/VOD-Studio/ArkClash/commit/7dc3eea7ba036c7d239afff8b64e51bf2bf6a40e))
* **core:** 改造 diagnosticsHub 倒置锁方向并修复备份恢复日志开关同步 ([30f0984](https://github.com/VOD-Studio/ArkClash/commit/30f0984c181c09ae1a6a3377342895affba2c1da))
* **core:** 改造 geoHub 倒置锁方向并经 Engine 串行热换提交 ([2fcec78](https://github.com/VOD-Studio/ArkClash/commit/2fcec783065e3cb8e0b5eaf34b64c5324d152880))
* **core:** 改造 TUN 与事件夹具并将宿主回归测试回迁 core ([7daa85a](https://github.com/VOD-Studio/ArkClash/commit/7daa85afd9574f581a9f85eb0eea7099535afae0))
* **core:** 迁出零核心锁 Geo 子系统 internal/geo ([b39a23c](https://github.com/VOD-Studio/ArkClash/commit/b39a23c988421e77ec08b525553c424a90ab3a48))
* **core:** 迁出零核心锁诊断子系统 internal/diagnostics ([d811d4e](https://github.com/VOD-Studio/ArkClash/commit/d811d4e9e02054f98bd599c18658fc4216e3e6d7))
* **core:** 迁出零核心锁配置域 internal/config ([2cdbdcc](https://github.com/VOD-Studio/ArkClash/commit/2cdbdccd809b3f5f0e52a13afda15954a8f785fe))
* **core:** 隔离 OHOS 平台层至 internal/platform ([e582115](https://github.com/VOD-Studio/ArkClash/commit/e58211546443316aecf671b5e79c06d1e409f302))
* **profiles:** 安装链接解析改用 URL.parseURL 和 params ([5035379](https://github.com/VOD-Studio/ArkClash/commit/5035379db2ab325d174120b86fb478512ff85ddd))
* **scripts:** ABI 与安装包命名收口到 env.sh ([9a98d50](https://github.com/VOD-Studio/ArkClash/commit/9a98d50e9c5d255e67a70bd134826973f2249412))
* **scripts:** 依赖补丁按模块 series 应用并合并准备脚本 ([ea87339](https://github.com/VOD-Studio/ArkClash/commit/ea873392bbd100b4e7fa194fc342ce86d9db186c))
* **scripts:** 基准、冒烟与编辑器构建按用途归档 ([4f35e1a](https://github.com/VOD-Studio/ArkClash/commit/4f35e1a3a95be05862a03cd6fdf48c0b614969a7))
* **scripts:** 宿主回归迁入 scripts/tests ([eda4345](https://github.com/VOD-Studio/ArkClash/commit/eda4345ac9815d0ec81344d7d20f725744a0e69a))
* **scripts:** 领域入口移入各自目录，顶层只留跨领域入口 ([709a397](https://github.com/VOD-Studio/ArkClash/commit/709a39762b40dceabf12bd8428deedeae1f08a63))
* **ui:** ScrollControls 用箭头函数初始化工具栏的 @BuilderParam ([5dc63df](https://github.com/VOD-Studio/ArkClash/commit/5dc63df90b52d257da7f65092db5944d003e4cde))
* **ui:** 把抽屉与空状态的共用部件移到 components/ ([f9a8b3c](https://github.com/VOD-Studio/ArkClash/commit/f9a8b3c1bcac845db51d7ec4324cbfe60d91cdf1))

## [0.6.3](https://github.com/VOD-Studio/ArkClash/compare/v0.6.2...v0.6.3) (2026-11-26)


### 新增

* **bridge:** 支持异步归还内核空闲堆页 ([3403a71](https://github.com/VOD-Studio/ArkClash/commit/3403a71e4c3af290e22ac881d062abe210e57b61))
* **client:** VPN 进程被回收后回到前台自动恢复连接 ([8da901c](https://github.com/VOD-Studio/ArkClash/commit/8da901c2a1267d73bf3b14b88389f2166a1aace1))
* **client:** 支持后台保持连接并在后台恢复被回收的 VPN ([dcafcae](https://github.com/VOD-Studio/ArkClash/commit/dcafcaea542a98a8a80e292e9f4da23645547050))
* **core:** 按内核代次持续采集结构化脱敏日志 ([89184bb](https://github.com/VOD-Studio/ArkClash/commit/89184bb336906f7b593ebda0ef714d5b35de1e9c))
* **core:** 提供可本地化的脱敏日志事件 ([63c707e](https://github.com/VOD-Studio/ArkClash/commit/63c707e99c630ed46768094d89e8c014fa40418f))
* **tools:** 支持在后台掉线后查询 VPN 退出记录 ([5275c6e](https://github.com/VOD-Studio/ArkClash/commit/5275c6e85fc72103ec5dbc5d679f232824ce1d35))
* **ui:** 支持查看日志详情与复制单条记录 ([00e3566](https://github.com/VOD-Studio/ArkClash/commit/00e3566fd0f9032d39576983b13b57f7362a62d5))
* **ui:** 日志增量入场并在浏览历史时保持位置 ([9265221](https://github.com/VOD-Studio/ArkClash/commit/92652217ab2d6a6d3e2102d1057dea8a7a64536e))
* **ui:** 重构日志页支持按内核代次浏览结构化日志 ([9e3930d](https://github.com/VOD-Studio/ArkClash/commit/9e3930d6cf8ae8453daf400d30ce0e7b1ce6e116))
* **vpn:** 界面绑定 VPN 扩展以降低回收优先级 ([0724d4f](https://github.com/VOD-Studio/ArkClash/commit/0724d4fa4facae6d85333d8ac8b50657a8cb1122))
* 增强 VPN 后台保活恢复、结构化日志并优化仪表盘体验 ([8097d3e](https://github.com/VOD-Studio/ArkClash/commit/8097d3e3c423ffa5f9dd1c5f81aaabd024de7529))


### 修复

* **client:** 回前台不再误清路由缓存并消除流量与内存闪断 ([1456b84](https://github.com/VOD-Studio/ArkClash/commit/1456b8486ba9deac628989100bb94209e5695b87))
* **client:** 消除回前台预热竞态与多网回调误清路由缓存 ([de162b6](https://github.com/VOD-Studio/ArkClash/commit/de162b69bcb6e32538048fdf49d3a7225c9d5d83))
* **client:** 短暂离开首页恢复订阅时无缝续接测速曲线 ([73839af](https://github.com/VOD-Studio/ArkClash/commit/73839af2b96b99abc7f0320bf17b34dfd44d1ede))
* **client:** 连接途中不误释放后台保持的长时任务 ([770b50e](https://github.com/VOD-Studio/ArkClash/commit/770b50e794c57313b16e13498711846fef21b674))
* **core:** 防止已结束连接的关闭错误阻断配置重载 ([d1fd8ed](https://github.com/VOD-Studio/ArkClash/commit/d1fd8eda6f3ebe51c7090652ecfe58dda4fe7242))
* **scripts:** 构建内核时优先使用补丁 Go 工具链 ([17b7201](https://github.com/VOD-Studio/ArkClash/commit/17b7201c6d118f5d9a1e25344ab212207f416d0c))
* **ui:** 修复网络速度曲线抖动假断档与底边裁切问题 ([6b96cb0](https://github.com/VOD-Studio/ArkClash/commit/6b96cb0fb8d9ce1f9aa368a02502939b76c98966))
* **ui:** 将日志跳帧提示改为轻提示并移除顶部常驻文案 ([78ff855](https://github.com/VOD-Studio/ArkClash/commit/78ff855967306006c31e30bba4648c3dc93ac323))
* **ui:** 暂停浏览时清空日志同步清掉暂停窗口 ([577efdb](https://github.com/VOD-Studio/ArkClash/commit/577efdb612d0be91d75f506e2f8ffed1ff5a9ea0))
* **ui:** 统一四个一级页签列表顶部起始间距 ([cfb4528](https://github.com/VOD-Studio/ArkClash/commit/cfb452833e133e14c7d20c3f522019f1fa91a3f2))
* **vpn:** 降低预热后及内存紧张时的驻留内存 ([95c0c66](https://github.com/VOD-Studio/ArkClash/commit/95c0c6692496061e976b4d047150a8b28af8abbb))


### 性能

* **ui:** 为二级设置与诊断页面补充内存缓存实现秒开 ([218e5cf](https://github.com/VOD-Studio/ArkClash/commit/218e5cfa40fd72f504f78f8853425ab5223676c8))
* **ui:** 减少满载日志刷新时的整表计算 ([261663b](https://github.com/VOD-Studio/ArkClash/commit/261663b9ba1e6aa132ed201360bd68aedab57d2b))

## [0.6.2](https://github.com/VOD-Studio/ArkClash/compare/v0.6.1...v0.6.2) (2026-11-25)


### 新增

* animate appearance mode transitions ([59a6257](https://github.com/VOD-Studio/ArkClash/commit/59a6257fe6b9a0f97a80df2149f1f180c99de085))
* **editor:** 补全 Tailscale 出站配置 ([28fbc31](https://github.com/VOD-Studio/ArkClash/commit/28fbc319c287814ff83ca75a363ba7358b3fe9dc))
* **profiles:** 节点改名时更新 Tailscale DNS 引用 ([aa4f6fb](https://github.com/VOD-Studio/ArkClash/commit/aa4f6fb03b00753749ebf85bbb1e78c3b3ee451e))
* **profiles:** 补齐订阅卡片一级菜单图标 ([3295e2d](https://github.com/VOD-Studio/ArkClash/commit/3295e2d8fcef8870719ed9246c56e5e2216612cb))
* **proxies:** 支持 Tailscale 节点浏览器登录 ([e908e9d](https://github.com/VOD-Studio/ArkClash/commit/e908e9dc7536b2175b7b6c8aedca2e442d6279d1))
* **tools:** 为最近请求的更多菜单添加分层动效 ([0691968](https://github.com/VOD-Studio/ArkClash/commit/069196898a726635a948d22ad2f612e3820b2325))
* **tools:** 重设计 DNS 查询多选筛选面板 ([e302259](https://github.com/VOD-Studio/ArkClash/commit/e302259da0f2ca664aa43d42f5150b00542452cc))
* 完善 Tailscale 代理体验并修复 0.6.2 交互缺陷 ([#118](https://github.com/VOD-Studio/ArkClash/issues/118)) ([1fed9f7](https://github.com/VOD-Studio/ArkClash/commit/1fed9f77a16443336f93974e7aaa779e13978e89))


### 修复

* **core:** 按转发状态选择订阅下载出口 ([a9f9757](https://github.com/VOD-Studio/ArkClash/commit/a9f9757c5d7cd534fb0efce5c0b7c2c5c108f00d))
* **core:** 支持请求指定内置拨号期限 ([5e39617](https://github.com/VOD-Studio/ArkClash/commit/5e39617431c3acfab279d30813a737e0fe07e2cc))
* **core:** 跨 tailnet 切换时保留真实目标 IP ([486d533](https://github.com/VOD-Studio/ArkClash/commit/486d53319e3a1965405cdb088279f30999590d9f))
* **core:** 通过鸿蒙默认网络启动 Tailscale 出站 ([1f34972](https://github.com/VOD-Studio/ArkClash/commit/1f34972445abd5f304ef37cef4e51fc26f837ec6))
* **tools:** 为主题入口使用调色盘图标 ([5234c6c](https://github.com/VOD-Studio/ArkClash/commit/5234c6c1a831689e666347a93f66ef780c7725eb))
* **tools:** 为常规设置操作补充行内加载状态 ([b49da16](https://github.com/VOD-Studio/ArkClash/commit/b49da163dd6032739c104c369cf6da3f8b2818dc))
* **tools:** 修复连接和 DNS 查询页面的过滤标签显示问题 ([3fb77f6](https://github.com/VOD-Studio/ArkClash/commit/3fb77f6efe50edee5598455be9ca70fccc35e954))
* **tools:** 消除更多菜单切层时的文字重影 ([d0f12d7](https://github.com/VOD-Studio/ArkClash/commit/d0f12d751ace979e25dd07905fe81b08520ee02b))
* **tools:** 重构 DNS 添加覆写项面板并修复无法滚动问题 ([0efc5ae](https://github.com/VOD-Studio/ArkClash/commit/0efc5ae141959e5944c381256a2c7dbbc6da106a))
* **ui:** 修复附加规则等页面顶部操作按钮不响应状态更新 ([54752b1](https://github.com/VOD-Studio/ArkClash/commit/54752b1b4cccdad58182079630aba505fbc0e01f))
* **ui:** 正确提示订阅下载超时 ([f797501](https://github.com/VOD-Studio/ArkClash/commit/f79750127b7fcd6f9294f04bd4d6c6a43eab7648))
* **ui:** 消除主题选项保存时的闪烁 ([b05a5fc](https://github.com/VOD-Studio/ArkClash/commit/b05a5fc7684db83fc6c07c2e9ca924a7d1e4dbae))
* **ui:** 消除新建脚本界面的白屏和布局闪烁 ([e2f307b](https://github.com/VOD-Studio/ArkClash/commit/e2f307b8727d3e5d6852f897a99323b2491f8fb3))
* **ui:** 统一主题字体选择器的排版 ([2f900d9](https://github.com/VOD-Studio/ArkClash/commit/2f900d97849f0123bffedb04b96c5420dbb7cae2))
* **ui:** 统一滚动页面的沉浸式标题栏 ([0f5ba48](https://github.com/VOD-Studio/ArkClash/commit/0f5ba4896a1ba53d0f271b83117d2745df015c49))
* **ui:** 让标题栏毛玻璃从首屏生效 ([dacb5ef](https://github.com/VOD-Studio/ArkClash/commit/dacb5ef4afc34214df41b26e39ed499be710ee94))
* **ui:** 让页面转场覆盖状态栏区域 ([c717f33](https://github.com/VOD-Studio/ArkClash/commit/c717f33c1f130d9c7cf0e1f1f9113aa5f5247b16))
* **ui:** 防止主题字号滑块松手时回跳 ([eb38107](https://github.com/VOD-Studio/ArkClash/commit/eb381075ae291bbe2da04d84c756f9fc1a84d7c9))


### 性能

* **core:** 常规请求与内核设置改为原地热更新 ([80db976](https://github.com/VOD-Studio/ArkClash/commit/80db976ca8bc442c58628dfbfad24a6c8616e065))

## [0.6.1](https://github.com/VOD-Studio/ArkClash/compare/v0.6.0...v0.6.1) (2026-11-24)


### 新增

* 扩展代理配置和连接诊断 ([#110](https://github.com/VOD-Studio/ArkClash/issues/110)) ([3da3fc2](https://github.com/VOD-Studio/ArkClash/commit/3da3fc2ce1f0ceb4d3fe1846d926ea136754ed83))

## [0.6.0](https://github.com/VOD-Studio/ArkClash/compare/v0.5.1...v0.6.0) (2026-11-21)

本版本围绕**配置管理、代理工具箱、网络诊断与个性化设置**进行了全面升级，并支持在未开启 VPN 的状态下直接切换节点与测速。

### 新功能

#### 配置与订阅
- **扫码与唤起导入**：支持通过相机扫码、相册识图、浏览器一键导入（`clash://` / `flclash://`）以及单节点分享链接添加配置。
- **订阅分享与加密支持**：支持将现有订阅生成二维码分享，并支持导入和自动更新 `age` 加密订阅。
- **内置代码编辑器与配置预览**：提供带 YAML 语法高亮与自动补全的离线编辑器，支持结构化编辑自定义配置，并可随时查看合并覆写后的最终生效配置。
- **全局覆写与脚本扩展**：支持全局 DNS 覆写、自定义附加分流规则，以及通过 JavaScript 脚本对订阅配置进行预处理。

#### 节点与资源管理
- **未连接状态下预热测速**：打开应用即可查看节点列表、切换代理并执行真实延迟测速，无需先开启 VPN 连接。
- **本地节点库与代理工具**：支持集中维护自定义节点（或从节点卡片一键存入本地库），并提供正则筛选预设与代理组图标集管理。
- **Geo 与 Provider 资源管理**：新增 GeoIP / GeoSite / MMDB / ASN 数据库管理（支持进度显示、自定义下载源与自动更新），并支持在资源页查看、刷新运行中的代理集合（Proxy Providers）与规则集合（Rule Providers）。

#### 诊断、设置与备份
- **连接、DNS 与日志诊断**：新增实时连接、最近请求、DNS 查询记录与运行日志页面，支持按协议或规则类型筛选连接、查看完整代理链并一键复制详情。
- **VPN 与通用设置**：支持配置分应用代理（应用绕过）、TUN 网络参数（协议栈、MTU、IPv6、DNS 劫持）、入站监听端口、局域网认证、外部控制器、自定义 `User-Agent`、自定义 Hosts 及测速超时。
- **外观与主题定制**：新增主题设置，支持深浅色模式、纯黑背景、系统及自定义主题色、沉浸光感效果、导航动效与字号调整，并提供实时预览。
- **备份与恢复**：支持将配置文件或全部应用设置导出为本地 ZIP 备份包，或通过 WebDAV 进行云端备份与恢复。
- **应用内更新与模拟器支持**：仪表盘支持检查应用更新并下载安装包；新增 `x86_64` 架构支持，可在 HarmonyOS 模拟器上原生运行。

### 优化与修复

- **连接稳定性提升**：优化 VPN 启动与断开流程，修复部分机型在授权弹窗关闭后偶发的闪退问题，切换配置或断开时更彻底地清理残留连接。
- **配置与状态同步**：修复 HTTP Upgrade 节点分享链接参数解析异常；修复备份恢复后外部控制器状态未即时同步、修改 `User-Agent` 后需重载才生效的问题。
- **界面交互打磨**：消除仪表盘内网 IP 卡片闪烁，统一加载骨架屏与底部操作弹窗样式，优化代理列表定位滚动、节点卡片排版及键盘弹出时的避让体验。

## [0.5.1](https://github.com/VOD-Studio/ArkClash/compare/v0.5.0...v0.5.1) (2026-11-15)


### 修复

* **client:** 限制跨代出口与服务检测的实际并发 ([a124d80](https://github.com/VOD-Studio/ArkClash/commit/a124d8085b1cd3ba9cd9728db80ccb62e57194df))
* **home:** 仅在启停处理中旋转拨片与背景 ([cf425a1](https://github.com/VOD-Studio/ArkClash/commit/cf425a1a62d69105959751a25ee98aff29b19a64))
* **home:** 修复启停按钮变淡与背景快照停滞 ([d3349fa](https://github.com/VOD-Studio/ArkClash/commit/d3349fad6005a8b65ff3da9236728bcf6b61c57a))
* **home:** 分离编辑标题与卡片动效事务 ([2d472fe](https://github.com/VOD-Studio/ArkClash/commit/2d472fe7888e46363cc128d9b47e14d546d2de0c)), closes [#90](https://github.com/VOD-Studio/ArkClash/issues/90)
* **home:** 对齐运行拨片的主题与启停动效 ([8701631](https://github.com/VOD-Studio/ArkClash/commit/8701631d68fb3669d284a357bfa8b14f2bed7038))
* **home:** 将操作反馈移出卡片布局 ([3c3efa6](https://github.com/VOD-Studio/ArkClash/commit/3c3efa6ca1b287d0c3dc846f8786e2019b67ab5e))
* **home:** 按 FlClash 协议检测服务可用性 ([d202a18](https://github.com/VOD-Studio/ArkClash/commit/d202a18300cf1f661d6c316c430d73fb3448739b))
* **home:** 改用连续反馈的拨片运行按钮 ([cffbbf3](https://github.com/VOD-Studio/ArkClash/commit/cffbbf3cd12cddbef20399083f6daf7ab57501fa)), closes [#90](https://github.com/VOD-Studio/ArkClash/issues/90)
* **home:** 更新服务显隐后的管理行绑定 ([e2a9a3a](https://github.com/VOD-Studio/ArkClash/commit/e2a9a3afff3a9a63b27781d02b6a5deff8f6a29f))
* **home:** 精简服务状态抽屉布局 ([15cf035](https://github.com/VOD-Studio/ArkClash/commit/15cf03587b26d3d22b5f2d2a3c0d0a2e64b7d1c4))
* **home:** 统一正向状态标签配色 ([b94fbbb](https://github.com/VOD-Studio/ArkClash/commit/b94fbbb300337396849ad8f5d3cb6bc282c3a55e))
* **home:** 自动检测可见服务并取消离页请求 ([fba7fe4](https://github.com/VOD-Studio/ArkClash/commit/fba7fe4ea89c43275109edf910eab91fba4b3aea))
* **profiles:** 使用底部选择抽屉添加配置 ([c9fd995](https://github.com/VOD-Studio/ArkClash/commit/c9fd9950fa974239620646b971e35175ec447e08))
* **profiles:** 保留后台完成的批量失败结果 ([5986f43](https://github.com/VOD-Studio/ArkClash/commit/5986f4364bfe01524b24cf9846d5e78d641c3d01))
* **profiles:** 修复原生菜单结构和卡片按压 ([5b5cdd1](https://github.com/VOD-Studio/ArkClash/commit/5b5cdd1ac7b91796b6e202eb4bf3e194f4379b60))
* **profiles:** 修正排序行圆角与拖动反馈 ([15a1a06](https://github.com/VOD-Studio/ArkClash/commit/15a1a0632c6e600bfff4c252f30008a338af8e42))
* **profiles:** 将应用结果移出列表布局 ([1de974b](https://github.com/VOD-Studio/ArkClash/commit/1de974b970c2306a2e46b08dcf184469367ef138))
* **profiles:** 将表单操作反馈改为原生轻提示 ([a326697](https://github.com/VOD-Studio/ArkClash/commit/a326697a9fcee45c0a80ea506da843c2f5a6cea7))
* **profiles:** 延迟消费后台编辑失败提示 ([f71ca2c](https://github.com/VOD-Studio/ArkClash/commit/f71ca2c2464218ac94802745210eff1e708ff621))
* **profiles:** 改用底部面板确认删除 ([f4305b5](https://github.com/VOD-Studio/ArkClash/commit/f4305b5bd1f5114b6a9eef7be5e33a4dba16d3f0))
* **profiles:** 用原生底部面板保护编辑退出 ([8c66f54](https://github.com/VOD-Studio/ArkClash/commit/8c66f54b5288f68c036f43431b062730a72d6fba))
* **proxies:** 保留折叠期间的分组标题实例 ([c1e7985](https://github.com/VOD-Studio/ArkClash/commit/c1e798546b8b6bb2446328e82efbd693cc284354)), closes [#89](https://github.com/VOD-Studio/ArkClash/issues/89)
* **proxies:** 内缩分组标题的原生按压反馈 ([95e7a99](https://github.com/VOD-Studio/ArkClash/commit/95e7a997a3d923b141b751433ffe0f4a2e2d6934))
* **proxies:** 将操作反馈移出列表布局 ([cea9987](https://github.com/VOD-Studio/ArkClash/commit/cea998703477283284ea0ae1e9bcb426f86d5110))
* **proxies:** 恢复分组工具的子按钮命中 ([4e4756a](https://github.com/VOD-Studio/ArkClash/commit/4e4756ae0658931e3c329ecfad838e114811a45a))
* **proxies:** 扩展分组标题的整行点击热区 ([d49d953](https://github.com/VOD-Studio/ArkClash/commit/d49d9530326d90742acf9c359e0329d6b3c552de)), closes [#89](https://github.com/VOD-Studio/ArkClash/issues/89)
* **proxies:** 按独立操作触发失败轻提示 ([30e1437](https://github.com/VOD-Studio/ArkClash/commit/30e1437dd8c66b603d229181af194b1df2d5e7ea))
* 修复日用界面交互与服务检测回归 ([b97c113](https://github.com/VOD-Studio/ArkClash/commit/b97c113d199fa1d8ec4200e9451b7586a9edb419))

## [0.5.0](https://github.com/VOD-Studio/ArkClash/compare/v0.4.0...v0.5.0) (2026-11-15)


### 新增

* **client:** 同步运行会话与节点选择状态 ([19e8fc9](https://github.com/VOD-Studio/ArkClash/commit/19e8fc952c571913404fc8ce5b74bad4c398840d))
* **core:** 提供配置会话的控制事务 ([66b6584](https://github.com/VOD-Studio/ArkClash/commit/66b6584e36dd660bd3310e5a4e3e5f292c4fe50c))
* **profiles:** 实现按配置存储与更新事务 ([1303820](https://github.com/VOD-Studio/ArkClash/commit/1303820a2e7637749b2de0946ce8c6d94d6a6862))
* **proxies:** 接入分组节点页面与选择弹层 ([18bc298](https://github.com/VOD-Studio/ArkClash/commit/18bc2981fbf1466ba2605f2523cd5e2f7f9307a4))
* **ui:** 接通仪表盘与配置页面 ([98bf565](https://github.com/VOD-Studio/ArkClash/commit/98bf565cd67fb5242ecc5c426b1d227465f4ead4))
* **ui:** 接通日用三页并对齐代理交互 ([c9964e2](https://github.com/VOD-Studio/ArkClash/commit/c9964e2520a66b7d4c8b08cf81565f2b376d4169))


### 修复

* **profiles:** 移除批量刷新和导入的重复计数 ([ee62a1c](https://github.com/VOD-Studio/ArkClash/commit/ee62a1c6847f43ab35778f8ddb083ec5e645fcb0))
* **proxies:** 修复分组过渡与滚动器生命周期 ([e01a987](https://github.com/VOD-Studio/ArkClash/commit/e01a9872d7c2e8bd79a4e58ccc95f8b813a664fc))
* **proxies:** 修正分组折叠与吸顶边界 ([41f3f49](https://github.com/VOD-Studio/ArkClash/commit/41f3f4994170faa491a8736758846fc51e9bf1c5))
* **proxies:** 按 FlClash 对齐分组标题与节点卡样式 ([8463698](https://github.com/VOD-Studio/ArkClash/commit/84636981344e1a456edbf563f9a8ad600578d0e0))
* **proxies:** 补齐节点按压扩散与复用清理 ([9fd35d7](https://github.com/VOD-Studio/ArkClash/commit/9fd35d7518c5972264f167720c252295ee87f6f1))
* **runtime:** 恢复异常终止后的代理启停状态 ([59dfca3](https://github.com/VOD-Studio/ArkClash/commit/59dfca3954da1f486280b7cbffd6c85469db37ec))
* **ui:** 使用不被外层裁剪的原生卡片阴影 ([efc0343](https://github.com/VOD-Studio/ArkClash/commit/efc034399b3dd47480ce571bcc053a3ed9baebd9))
* **ui:** 保留详情抽屉的组件宿主 ([f6d7a40](https://github.com/VOD-Studio/ArkClash/commit/f6d7a40a345d0fc83a7a51fadc35cf639887fc70))
* **ui:** 在首页原位打开配置详情抽屉 ([7823523](https://github.com/VOD-Studio/ArkClash/commit/7823523e1ca770afb5941203cb3bbab029dc2b99))
* **ui:** 将未实现的连接统计标为开发中 ([c4ebb2f](https://github.com/VOD-Studio/ArkClash/commit/c4ebb2f12655656f47bb55043b80da4297f8a791))
* **ui:** 展示最多四项服务状态预览 ([58804d4](https://github.com/VOD-Studio/ArkClash/commit/58804d4997c01f5a1ceb4d724f78d0d90fa9ba8b))
* **ui:** 恢复网络速度图表的实际绘制尺寸 ([cf2d8fe](https://github.com/VOD-Studio/ArkClash/commit/cf2d8fe59bc9f6769da5606b7bbab7b36238dd90))
* **ui:** 按 FlClash 调整页面、卡片与节点卡的底色层级 ([2b7fac5](https://github.com/VOD-Studio/ArkClash/commit/2b7fac513400b812164e2f4c7a8d54a296b35f6c))
* **ui:** 收敛卡片编辑与原生动效状态 ([496e493](https://github.com/VOD-Studio/ArkClash/commit/496e4931312d2cd7445501b7a85c9b24696d2685))
* **ui:** 校正代理组摘要头像的叠放布局 ([5bdeb70](https://github.com/VOD-Studio/ArkClash/commit/5bdeb702b1caddc29fb052be57ff93e3a96dadfd))
* **ui:** 校正配置用量波形的绘制坐标 ([a398331](https://github.com/VOD-Studio/ArkClash/commit/a3983318dc9066a241c0765b286cd3796de8a46d))
* **ui:** 稳定状态卡布局并补齐真实出口信息 ([e19cb95](https://github.com/VOD-Studio/ArkClash/commit/e19cb9599aa9c1bc9d72e6e639279e912c92a5ba))
* **ui:** 精简仪表盘与抽屉的重复说明 ([08ce3b1](https://github.com/VOD-Studio/ArkClash/commit/08ce3b1729c0d43781af7fa4dbe2b0cc2f2df9c7))
* **ui:** 纠正三页布局并保留原生交互组件 ([2111bed](https://github.com/VOD-Studio/ArkClash/commit/2111beda251758c5feba39298ce08fe946deeef8))
* **ui:** 统一三页标题按钮的原生材质 ([127f1a8](https://github.com/VOD-Studio/ArkClash/commit/127f1a8d6fb4e0b02d636e654332756d53c7430c))


### 重构

* **proxies:** 移除页签风格并保留分组列表 ([23c214e](https://github.com/VOD-Studio/ArkClash/commit/23c214eb729b51304eaf000c91eaedbcd072d49a))

## [0.4.0](https://github.com/VOD-Studio/ArkClash/compare/v0.3.0...v0.4.0) (2026-11-07)


### 新增

* **core:** 在 controller 上提供 ArkClash 命令和热切换 ([a51aa88](https://github.com/VOD-Studio/ArkClash/commit/a51aa88d5ecf6c93fda9939701f9192b30142845))
* **profiles:** 多订阅配置管理 ([a914028](https://github.com/VOD-Studio/ArkClash/commit/a9140283e1e4cb27713b5ca337f4382b4d102106))
* **profiles:** 多订阅配置管理 ([#48](https://github.com/VOD-Studio/ArkClash/issues/48)) ([f53a689](https://github.com/VOD-Studio/ArkClash/commit/f53a6892d65a758c881db354aa0bc464ea52b206))


### 修复

* **ui:** 修复标题栏菜单不显示 ([6df027a](https://github.com/VOD-Studio/ArkClash/commit/6df027a80567b35866006a0c725654a6c6a165b0))

## [0.3.0](https://github.com/VOD-Studio/ArkClash/compare/v0.2.0...v0.3.0) (2026-11-07)


### 新增

* **ui:** 按 UI Design Kit 重做导航和首页 ([2c5dfa9](https://github.com/VOD-Studio/ArkClash/commit/2c5dfa9044ca52cd7ddedca37612f50bbaa947df))
* **ui:** 新增沉浸光感页面骨架和通用组件 ([cbbc086](https://github.com/VOD-Studio/ArkClash/commit/cbbc086ef4ef4630900f45857247e3cec34c401a))
* **ui:** 新增界面访问内核的连接状态、流量推送和查询 ([5419676](https://github.com/VOD-Studio/ArkClash/commit/541967683cd3bb298920e9f5eb221d979c985caa))
* **ui:** 新增连接统计、内存、服务检测和局域网代理的数据接口 ([62c89e7](https://github.com/VOD-Studio/ArkClash/commit/62c89e7ea52454fb7365def274acfa6eba9a0551))
* **ui:** 服务状态支持更多服务、品牌图标、排序和显隐 ([7f7b943](https://github.com/VOD-Studio/ArkClash/commit/7f7b943989641ae39ba23499655719f3bf707009))
* **ui:** 重做首页与导航 ([c9dead4](https://github.com/VOD-Studio/ArkClash/commit/c9dead4e370bf4b670fca9bf1055927b97eb0db4))
* **ui:** 首页新增内网 IP、服务状态、连接统计和内存四张卡 ([ed809c5](https://github.com/VOD-Studio/ArkClash/commit/ed809c596a8257a3279f86c7d211a58dedd26d01))


### 修复

* **core:** 修复出站回环导致的内存暴涨 ([11f12fe](https://github.com/VOD-Studio/ArkClash/commit/11f12fe49b673e5390119ca38eadf0e4ede0e04a))
* **core:** 绑定出站物理网络以阻止 VPN 回环和内存暴涨 ([57adf32](https://github.com/VOD-Studio/ArkClash/commit/57adf32891037f6c45904e4433e8611a5a478db7))
* **ui:** 修正服务品牌图标与 AI 排序 ([8c21649](https://github.com/VOD-Studio/ArkClash/commit/8c2164935e8075ebf83b298f3cb28babb8332356))
* **ui:** 修正服务展示与底栏滚动交互 ([ef321c2](https://github.com/VOD-Studio/ArkClash/commit/ef321c23d77028a3dc5f3445676aebd1a6f53079))
* **ui:** 忽略回弹引起的底栏方向变化 ([8bc8b18](https://github.com/VOD-Studio/ArkClash/commit/8bc8b18c3d800464307dc934a68551ab908a45d8))
* **ui:** 页面往下滚时收起页签栏、展开连接条 ([1fc9b04](https://github.com/VOD-Studio/ArkClash/commit/1fc9b04deede010d9528c520b3049a5e6849ac8f))


### 性能

* **ui:** 异步采集界面进程内存 ([7d3a71a](https://github.com/VOD-Studio/ArkClash/commit/7d3a71a87a1f17d8d8e08584f65832dfcbc91577))

## [0.2.0](https://github.com/VOD-Studio/ArkClash/compare/v0.1.2...v0.2.0) (2026-11-07)


### 新增

* **ui:** 换用新的应用图标 ([4f9bd78](https://github.com/VOD-Studio/ArkClash/commit/4f9bd78b09d57f4a28ecb6a51c1af475a2e8b7ca))

## [0.1.2](https://github.com/VOD-Studio/ArkClash/compare/v0.1.1...v0.1.2) (2026-11-07)


### 修复

* **ci:** 导出签名包时不带入 macOS 的扩展属性文件 ([6cd46f3](https://github.com/VOD-Studio/ArkClash/commit/6cd46f379c6fc9cfc618f67f0e4f32e41b5188ea))
* **ci:** 导出签名包时不带入 macOS 的扩展属性文件 ([dc4f2b4](https://github.com/VOD-Studio/ArkClash/commit/dc4f2b4204b38a90c9f51f3e40e378fdbd1dee20))
* **scripts:** 修复变量后紧跟中文时被 bash 误读 ([2c25ece](https://github.com/VOD-Studio/ArkClash/commit/2c25ece0c0bdbac484d45223438c9a227f384f0a))

## [0.1.1](https://github.com/VOD-Studio/ArkClash/compare/v0.1.0...v0.1.1) (2026-11-07)


### 修复

* **ci:** 保留 SDK 的 previewer 组件并让缓存随下载脚本失效 ([052e2b7](https://github.com/VOD-Studio/ArkClash/commit/052e2b7837339b7180854b57ced874901023ca3a))
* **core:** 关闭回环检测以恢复 UDP 直连 ([7beaee5](https://github.com/VOD-Studio/ArkClash/commit/7beaee528ed9b8435b0f8654d58fe84625917ffe))
* **core:** 绕过 SELinux 对 TUN fd 的 fstat 限制 ([cea9db6](https://github.com/VOD-Studio/ArkClash/commit/cea9db635b2cc67bc37810d882afcb6fa8bde881))
* **geodata:** 按版本标记判断内置 Geo 数据是否需要更新 ([b2a27b0](https://github.com/VOD-Studio/ArkClash/commit/b2a27b044fd870011d752a87ad3960968149e444))
* **scripts:** make install 只安装本次构建的签名包 ([47e64f8](https://github.com/VOD-Studio/ArkClash/commit/47e64f8072ce00058aec058292dc305b9ee918e8))
* **scripts:** 修复 TLS 重定位检查在命中时反而放行 ([5e19c38](https://github.com/VOD-Studio/ArkClash/commit/5e19c3801ce42c1aa87dc6f9d11771f271258b3e))
* **scripts:** 全新环境下先下载 gVisor 模块再定位目录 ([33275a0](https://github.com/VOD-Studio/ArkClash/commit/33275a036531852acf38558e0c9d14e138bf3da0))
* **toolchain:** 用打补丁的 Go 工具链构建内核 ([6a2110a](https://github.com/VOD-Studio/ArkClash/commit/6a2110aed36235771858490c6111950b1f1b91da))
* **vpn:** 内置 Geo 数据避免启动时现场下载 ([81aa2e5](https://github.com/VOD-Studio/ArkClash/commit/81aa2e5b315dc357da4e52081c3c9049f75b4570))
* **vpn:** 按 UID 把本应用排除在 VPN 之外 ([e88756b](https://github.com/VOD-Studio/ArkClash/commit/e88756bdefa398d2ece7b2f36fe3dba873a894de))
* **vpn:** 显式标注内核启动返回的 Promise 类型 ([4573fd9](https://github.com/VOD-Studio/ArkClash/commit/4573fd928d0666963b0d110c19a7cc0fd5538329))
* 修复鸿蒙真机上的内核加载与连接问题 ([f1fcc1c](https://github.com/VOD-Studio/ArkClash/commit/f1fcc1c0051d58fc6b7deef0d836c7a8e9482e8b))


### 性能

* **vpn:** 异步复制内置的 Geo 数据 ([59deaa0](https://github.com/VOD-Studio/ArkClash/commit/59deaa0053baf2fd46e70886d05f2f8f1ab0406e))


### 重构

* **ui:** 按进程与职责分层整理 ArkTS 目录 ([5e57600](https://github.com/VOD-Studio/ArkClash/commit/5e576001f90b363aae70c80f03d7369185799d1c))
