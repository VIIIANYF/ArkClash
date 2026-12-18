# 界面范式：抽屉、空状态与动效

以「附加规则」页为样板，整理重构其他页面时可直接沿用的版式、尺寸和动效。数值都取自现有实现，改动时先对照样板代码，再按本页复用。通用约束仍以 [ui.md](ui.md) 为准，本页只补充具体做法。

共用部件（`entry/src/main/ets/components/`）：

| 文件 | 内容 |
|---|---|
| `SheetParts.ets` | 共用部件与动效参数：抽屉标题区 `SheetHeader`、主/次按钮 `PrimaryButton` / `SecondaryButton`、提示卡 `NoteCard`、可选胶囊 `ChoiceChip`，入场与过渡函数 `enterMotion` / `sectionTransition` / `pressEffect` |
| `IllustratedEmpty.ets` | 整页加载、空状态、搜索无结果与读取失败的占位 `IllustratedEmpty`，占位按钮 `EmptyAction`（可在按钮上弹菜单） |
| `MascotView.ets` | 占位里的浣熊吉祥物，按阶段原地换表情 |
| `PageLoad.ets` | 整页加载计时：200ms 内不画、至少停 480ms、3 秒犯困、读到内容先笑一下 |

样板代码（`entry/src/main/ets/features/tools/`）：

| 文件 | 内容 |
|---|---|
| `AddedRulesEmpty.ets` | 空状态：提供标题、说明和操作按钮 |
| `AddedRuleEditor.ets` | 表单抽屉：分组菜单、横滑胶囊、按需出现的区块、内联放弃确认 |
| `AddedRulePresets.ets` | 多选卡片列表抽屉，固定标题与底部按钮 |
| `AddedRuleDeleteSheet.ets` | 删除确认抽屉，带待删内容预览 |
| `AddedRulesPage.ets` | 三个抽屉的 `bindSheet` 选项、快照式打开、脏数据保护 |

第二个样板是脚本页（`features/profiles/`）：`ScriptUrlSheet.ets` 是单输入框表单抽屉，`ScriptDeleteSheet.ets` 是单项删除确认，`ScriptRow.ets` 是带图标块、可切换排序把手的列表行，`ScriptsEmpty.ets` 演示在占位按钮上弹出来源菜单。

## 复用方式

- 共用部件只依赖 `components/`，各 feature 直接 import。`ruleTargetTone`（`features/tools/AddedRuleTone.ets`）这类业务判断留在各自 feature。
- 同一处只保留一份定义，不在新页面里复制一套常量；缺少的通用部件补进 `components/`。

## 抽屉

### 选项

- 自绘标题区用 `showClose: false`，不传 `title`，材质用 `appStyle.sheetMaterial()`。用 `adaptiveSheet` 包住原生选项。窗口小于 600vp 时从底部打开，600–839vp 时居中，840vp 起普通抽屉跟随触点。编辑器、源码和运行时预览等长内容在宽屏居中。
- 高度按内容量选：
  - 内容一屏以内（表单、确认）：`SheetSize.FIT_CONTENT`。根节点用不设高度的 `Scroll`，内容超出时自动滚动。
  - 列表超过一屏：`SheetSize.LARGE`，标题区固定在顶部、主按钮固定在底部，中间 `Scroll` 设 `layoutWeight(1)` 并开 `fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })`。`FIT_CONTENT` 下 Column 没有主轴尺寸，`flexShrink` 不生效，做不出固定底栏。
- 含输入框的抽屉设 `keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE`：整个抽屉抬到键盘上方并压缩，保存按钮滚动可达。
- 有脏数据时，`onWillDismiss` 不直接关闭，改为在抽屉内显示放弃确认；进行中禁止下滑关闭。标题区的关闭按钮走同一个判断。
- 打开前取一次快照（如预设页的已有规则、删除页的预览），抽屉是模态的，开着时数据不会变。

### 版式

- **可纵向滚动抽屉（详情/列表类）统一复用 `components/ScrollSheet.ets`**：配合 `adaptiveSheet({ showClose: false, dragBar: false, ... })` 使用，不传系统 `title`；多档位窄屏抽屉由 `ScrollSheet` 在顶部 `8vp` 处叠绘 `36×4vp` 指示条，避免系统原生 `dragBar` 在 `16vp` 处裁切按钮与模糊层。标题栏顶距统一 `SHEET_HEADER_TOP`（`16vp`，与原生标题栏齐平），单双行主标题均按 40vp 按钮居中基线（`+7vp`）对齐；标题栏与首项正文统一间距 `SHEET_CONTENT_GAP`（`12vp`），由 `ScrollSheet` 通过 `safeAreaPadding` 下推，内部 `Scroll`/`List` 需加 `.clipContent(ContentClipMode.SAFE_AREA)` 且不再额外叠加顶部 `padding` / `contentStartOffset` / `fadingEdge`。
- 静态单屏抽屉（`FIT_CONTENT` 表单、确认）：内容左右 `PAGE_GUTTER`（16），顶部 `16vp`（无 `dragBar`，确认类 `24vp`），底部 `24vp`；区块间距 `12vp`（确认类 `14vp`）。
- 标题区（`SheetHeader`）：48 圆角 16 的图标块，底色 `palette.profileExpiryTonal`，图标 24、品牌色；标题 20fp / 行高 26 / 600；可选副标题 13 / 18、次要色、最多两行；右侧关闭按钮复用 `HEADER_ACTION` 与 `headerMaterial()`，图标 `sys.symbol.xmark` 20。标题区与第一个区块相距约 18（确认类 14）。
- 删除类标题区图标块换成 `profile_expiry_error_tonal` 底、`status_error` 图标。

### 卡片与行

- 卡片圆角 `SHEET_CARD_RADIUS`（20），底色 `palette.cardBackground`，`clip(true)`。
- 带图标的行高 72：左侧 40 的圆形图标块（`palette.brandSoft` 底、品牌色图标 20），间距 12；文字区上为 13 / 18 次要色的说明，下为 17 / 24 / 600 的值。分隔线从文字左缘起（`SHEET_TEXT_INSET` = 68），右侧留 16。
- 开关行高 64，同样带图标块；纯说明行可去掉图标块。
- 整行可点的选择行用 `Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL })` 包住，`borderRadius(0)`、`padding(0)`，借系统按压态；右侧放分组名（13 次要色）和 `sys.symbol.chevron_down`（14）。
- 输入行把 `TextInput` 放在说明下方：透明底、`padding(0)`、高 26、光标品牌色；整行 `onClick` 用 `getFocusController().requestFocus(id)` 聚焦，不必瞄准那一行字。占位文字给该字段的真实写法（如 `192.168.0.0/16`），比「请输入…」更能说明格式。

### 选择控件

- 选项多且能分组：在整行上 `bindMenu`，菜单里用 `MenuItemGroup({ header })` 分组，`MenuItem(...).selected(...).selectIcon(true)` 标出当前项。不用样式难调的 `Select`。
- 选项少、需要一眼可见：用横滑胶囊（`ChoiceChip` + 横向 `List`）：
  - 胶囊高 36、圆角 18，左右内边距 12 / 14，前导 7 的语义色圆点或 14 的图标，文字 14；业务标识用等宽 600，普通文字用应用字体 500。
  - 选中只换底色和字色（品牌底、`onBrand` 字），宽度不变，换行或滚动布局不会跳。
  - `List` 横向、高 36、间距 8，`contentStartOffset` / `contentEndOffset` 16 与卡片内边距对齐，`fadingEdge` 20 提示可滑动；`initialIndex` 取当前项前一项，打开时让选中项和半个邻居都在视野里。
  - 语义色：直连类 `status_connected`，拒绝类 `status_error`，跟随品牌的用 `palette.brand`，其余 `font_tertiary`。
- 多选卡片（预设页）：卡片内边距 14 / 16，左侧 44 圆形图标块，右侧 24 的 `circle` / `checkmark_circle_fill`。选中时图标块从 `brandSoft` 变为品牌底反色图标，卡片底从 `cardBackground` 变为 `palette.selectionTonal`。已生效、不可再选的项整卡 `opacity(0.6)`，右侧换成「已添加」胶囊（高 24、圆角 12、`profileExpiryTonal` 底、品牌色 12 / 600）。
- 卡片里的元信息胶囊：高 20、圆角 10、内边距 7，等宽 11 / 600；按语义取 `success_soft` + `success_foreground`、`error_soft` + `status_error` 或 `brandSoft` + 品牌色。

### 操作区

- 主按钮（`PrimaryButton`）：通栏胶囊，高 48，品牌底、`onBrand` 字 16 / 600。没准备好时禁用；进行中按钮里转圈、文字换成「保存中」，保持实色不变灰，只是不响应点击。
- 危险操作用 `danger` 样式：`profile_expiry_error_tonal` 底、`status_error` 字，进行中文字不变。不用整块红底。
- 次按钮（`SecondaryButton`）：`ButtonStyleMode.NORMAL` 胶囊，高 48，文字着色（普通用主色，放弃类用 `status_error`）。
- 「取消 / 确认」并排时 `Row({ space: 10 })` 各占 `layoutWeight(1)`，取消在左。标题区已有关闭按钮的表单不再放「取消」。
- 进行中只锁表单区（各卡片 `enabled(!saving)`），不锁操作区，否则按钮会被一起置灰。

### 提示与确认

- 提示卡（`NoteCard`）：内边距 14、圆角 20，18 的图标 + 14 / 20 文字。错误用 `profile_expiry_error_tonal` 底和 `status_error`；普通提示用卡片底和次要色。
- 不用 Alert。放弃确认放在抽屉内：操作区换成提示卡 +「继续编辑 / 放弃修改」。两套操作叠在同一个 `Stack({ alignContent: Alignment.Bottom })` 里交替出现，切换时不会先把高度撑成两份。
- 删除确认列出将被删除的内容：最多 3 行（类型等宽 14 / 600、内容等宽 12 次要色、右侧策略 13 / 600 语义色），更多的用一行「以及另外 N 条」收尾，抽屉高度不随选择数量增长。

## 空状态与整页加载

整页加载、空列表和搜索无结果是同一只浣熊（`MascotView`，设计稿「加载与空状态」扁平款），由 `IllustratedEmpty` 按 `kind` 切换表情；读取失败沿用图标块。

- 浣熊身体是扁平款图标的渲染图 `mascot_head.webp`（面罩笔触已抹掉），眼睛、z、文件夹、爪子、放大镜是 `mascot_*.svg` 矢量图层。舞台按设计稿 280 × 234 排版，SVG 画布 1120 × 936 正好是舞台的 4 倍，铺满舞台即对齐。浣熊保持图标原色；文件夹前片用主题色，后片和 z 用主题色压深（62% 主题色 + `#0B1026`），放大镜框用 70%。
- 表情：`loading` 张望（瞳孔左右看、轻轻弹、地面阴影）；`loadSlow` 读了 3 秒还没好，闭眼、冒 z，文字区顶部提示「仍在读取，内核响应较慢」；`loadReady` 读到内容，笑成 ^ ^ 再下移缩小淡出；`empty` 头回原大不下沉，文件夹从下方弹上来、两只爪子依次弹出扒住沿口，眼睛往下看；`noMatch` 举着放大镜从左眼扫到右眼，瞳孔跟着看、头跟着歪 4°。小动作播 3 趟后停；减弱动态或页面不在前台时直接摆出终态。
- 版式：根节点占满、内容居中，左右 32、底部 64。舞台下方 16 是文字区，最小高 136，加载和空状态切换时浣熊不跳。高度放不下时舞台按可用高度等比缩小（最小 160 宽）。
- 文字：标题 20 / 26 / 600；说明 14 / 21 次要色，`maxWidth` 300，与标题间距 6。加载阶段文字区只留提示行；变成空状态或无结果后标题、说明、按钮依次浮现（晚 160ms，每行再错开 40ms，`cubic-bezier(.2,.9,.25,1)`，上移 8）。
- 操作：间距 12 的胶囊按钮，高 44、内边距 18 / 20，图标 18 + 文字 15 / 600，与文字间距 24。主操作品牌底，次操作 `brandSoft` 底品牌色字。搜索无结果默认不放按钮。
- 读取失败：72、圆角 24 的 `error_soft` 底警告图标块，只放「重试」。
- 放在滚动容器里（工具页搜索）时百分比高度撑不开，按窗口高度减去状态栏、标题栏和底部留白给定高度，大小和位置与代理页一致。

整页加载的计时由 `PageLoad` 管（设计稿的时间规则）：

- 有缓存的页面不调用 `begin`，不出加载；200ms 内读完什么都不画；出现后至少停 480ms；3 秒换成犯困；读到内容时 `loadReady` 停 460ms 再交还列表。
- 页面把加载和空列表放在同一个分支，`kind` 取 `pageLoad.holding ? pageLoad.kind : 'empty' | 'noMatch'`，读完为空时同一只浣熊原地扒住文件夹；读取失败放在另一个分支。读取开始调 `begin()`，结束（含失败）调 `end(有内容, motion)`，`aboutToDisappear` 调 `dispose()`。
- 有固定行结构、预计有内容的列表（代理组）用等高骨架，不放浣熊；不知道有没有内容的列表、或整块内容（运行时配置）用整页加载。

## 动效

所有参数集中在共用部件里，新页面引用常量，不另写数字。

| 用途 | 参数 |
|---|---|
| 区块入场 | `curves.springMotion(0.5, 0.92)`，从下方 16 上浮并淡入，按出现顺序每块延迟 40ms |
| 即时反馈（选中、展开、换色） | `curves.responsiveSpringMotion(0.36, 0.86)` |
| 区块出现 | 不透明度 + 上移 8 + 缩放 0.98，晚 70ms 开始，先让下方内容让出位置 |
| 区块消失 | 只淡出，120ms，`Curve.Sharp` |
| 读取失败图标块弹出 | `curves.springMotion(0.62, 0.8)`，到位时带一点惯性 |
| 按压 | `clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })` |
| 图标切换 | `SymbolGlyph.symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), trigger)` |

- 入场：组件持有 `entered`，`aboutToAppear` 里设为 `!motion`，根节点 `onAppear` 里设为 `true`；每个区块包一层 `Column`，依次写 `opacity`、`translate`，再 `.animation(enterMotion(motion, index))`。区块随抽屉上滑同时浮现，整体在抽屉停稳前后结束。
- 会因选择而出现或消失的区块，在 `animateTo({ curve: SETTLE_SPRING }, ...)` 里改状态，并给区块加 `.transition(sectionTransition(motion))`；同一位置的两套内容用 `Stack` 叠放交替。
- 列表行的右侧附件（更多按钮、排序把手、转圈）叠在同一格里各挂 `sectionTransition`。要让它们有过渡，行不能因状态重建：长按菜单挂在文字区按钮上，排序时把该按钮设为 `HitTestMode.None`，长按交给列表拖动，不用 if/else 切换两套带或不带 `bindContextMenu` 的行；数据项用 `@ObservedV2` 对象并按 id 复用，`@Trace` 字段换新值时行原地刷新。
- 拖拽排序时 `LazyForEach.onMove` 触发前 List 已经挪好界面，用 `KeyedListSource.moveQuietly` 只同步数据，之后再用 `replace` 换成保存结果；保存失败时 `replace` 回原顺序，列表会动画挪回。
- 颜色过渡只对支持属性动画的属性生效：圆点用带 `backgroundColor` 的 `Row` 画，`Circle.fill` 不参与动画、会跳色。
- 减弱动态：页面把系统设置作为 `motion` 参数传入；关闭时入场首帧即终态（`entered` 初值为 `true`），`enterMotion` 返回零时长，过渡用 `TransitionEffect.IDENTITY`，`clickEffect` 传 `null`，`symbolEffect` 的触发值固定不变。空状态在页面不在前台时也按关闭处理。

## 易错点

- `@Builder` 按值传参不随状态刷新。会变的内容（如随类型切换的图标）直接在调用处读状态，或改成组件参数，不要经 `@Builder` 参数转一手。
- 不能在 `@Builder` 调用后面链式加属性；需要偏移、透明度时，把属性写进 builder 内部或外包一层容器。
- 自定义组件可以直接接 `layoutWeight`、`margin` 等通用属性；需要转场时包一层容器，把 `transition` 挂在容器上。
- 选中态不要改变元素宽度（例如选中才出现对勾），换行布局会整体跳动。
- 文案按最窄的常见屏宽检查换行，出现单字掉行就缩短，不靠缩小字号。

## 验收

- 截图覆盖首屏、每个抽屉、键盘弹起、进行中、错误和放弃确认等状态；颜色、换行和遮挡问题以真机截图为准。
- 中间帧：截图耗时比动画长，抓不到过程。临时把入场和反馈弹簧的 response 与延迟放大约 6 倍，单独打一个慢放包装机截图，看完把源码改回再出正式包；慢放改动不提交。
- 动效还要看快速反向（连续点选、展开又收起）和结束状态，减弱动态下确认没有残留动画。
