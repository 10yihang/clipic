# Clipic 产品体验与 UI 调研

建议保留紧凑单栏和按需预览。下一轮先验收「找对记录、执行正确动作、回到原输入目标」，同时把贴图复位、解除穿透、暂停记录放到能直接找到的入口。搜索排序和预览布局可以用同一组任务比较，再决定是否增加界面面积。

## 证据范围

- **第一方资料**引用 Apple HIG 具体章节、Maccy 2.8.0 官方 README 与固定提交 `7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295` 的实现，以及 Snipaste 官方操作章节。HIG 和 Snipaste 操作页会更新，Snipaste 2.11.3 的发行记录单独引用。源码所示默认值适用于该版本和默认配置，运行路径仍受状态与用户设置影响。[Maccy 2.8.0](https://github.com/p0deje/Maccy/releases/tag/2.8.0) · [Snipaste v2.11.3](https://docs.snipaste.com/zh-cn/changelog?id=v2113)
- **竞品本机实证**仅沿用仓库已有的 Maccy 2.6.1 和 Snipaste Mac 2.11.3 记录。本轮仅访问公开资料，未运行竞品，未读取真实剪贴板，未向外部发送仓库内容。**Clipic 设计推断**是待选择、待验收的建议。Clipic 已有合成数据测试见交付报告，下文补充本轮截图与代码观察。[竞品实测](../BASELINE.md#参考产品实测与证据边界) · [Clipic 已有测试](Delivery.md#第二阶段--历史面板)

## 第一方资料

| 主题 | 已查证的行为和指引 |
| --- | --- |
| 搜索结果 | Apple 建议边输边搜、优先显示最相关结果，可用占位文字说明搜索范围。Maccy 2.8.0 默认用忽略大小写的字面匹配，按已有顺序筛选标题。可选模糊模式按分数排序，混合模式只在上一级无结果时才从字面匹配递进到正则、模糊。收藏与普通历史各自搜索，结果携带匹配范围用于高亮。 [HIG Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields#Best-practices) · [Maccy 默认值](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Extensions/Defaults.Keys%2BNames.swift#L60-L73) · [匹配实现](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Search.swift#L39-L132) · [结果分组与高亮](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Observables/History.swift#L525-L543) |
| 信息层级与视觉 | Apple 建议列表正文简短，大段内容放入详情，窄列表可保留长字符串的首尾。Liquid Glass 用于区分控件与内容，系统材质要在不同背景和辅助功能设置下测试。Maccy 行实现可显示应用图标，再放缩略图或标题，右端放键位与选择序号，选中时整行着色。 [HIG Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables#Content) · [HIG Materials](https://developer.apple.com/design/human-interface-guidelines/materials#Liquid-Glass) · [HIG Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility#Vision) · [Maccy 行布局](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Views/ListItemView.swift#L56-L132) |
| 焦点与提交 | Apple 建议用系统焦点样式，避免无用户操作的焦点转移，列表宜整行高亮。Maccy README 公开的默认动作是 Return 复制、Option–Return 粘贴。2.8.0 源码进入面板时聚焦搜索框，搜索框存在输入法标记文本时将按键交还给输入系统。 [HIG Focus and selection](https://developer.apple.com/design/human-interface-guidelines/focus-and-selection#Best-practices) · [Maccy Usage](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/README.md#usage) · [搜索焦点](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Views/ContentView.swift#L17-L49) · [输入法保护](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Views/KeyHandlingView.swift#L12-L31) |
| 预览 | Maccy README 仍写等待提示框查看全文。同版本源码提供侧边详情，随主选中项变化，图片异步取得，详情还可显示来源、尺寸、大小和复制时间等。默认预览键为 Control–Space，自动打开默认开启且延迟 1.5 秒，控制器另有启用、抑制及取消条件。右侧放不下时计算改放左侧。 [Maccy Usage](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/README.md#usage) · [预览键](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Extensions/KeyboardShortcuts.Name%2BShortcuts.swift#L4-L8) · [选择跟随](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Views/SlideoutContentView.swift#L6-L17) · [预览内容](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Views/PreviewItemView.swift#L17-L114) · [默认值](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Extensions/Defaults.Keys%2BNames.swift#L58-L63) · [侧边位置](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Observables/SlideoutController.swift#L127-L145) · [自动打开条件](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Observables/SlideoutController.swift#L223-L244) |
| 贴图手势 | Snipaste 文档列出 F3 贴当前内容，滚轮、加减键及拖边缩放，中键复位尺寸与透明度。可设置穿透快捷键，指针下无贴图时解除全部穿透。隐藏全部、关闭单张和销毁各有语义，关闭可以进入恢复槽，销毁不进入。内置键位页说明 Mac 将其所列的 Ctrl 替换为 Cmd。Apple 要求提供手势以外的操作入口和即时反馈，macOS 可用标准指针表达交互状态。 [Snipaste 贴图](https://docs.snipaste.com/zh-cn/getting-started?id=贴图) · [内置快捷键](https://docs.snipaste.com/zh-cn/key-bindings?id=只对贴图有效) · [HIG Gestures](https://developer.apple.com/design/human-interface-guidelines/gestures#Custom-gestures) · [HIG Pointing devices](https://developer.apple.com/design/human-interface-guidelines/pointing-devices#Pointers) |
| 菜单栏、设置和隐私 | Apple 指出状态项会被系统挤出菜单栏，简单命令适合用菜单，macOS 设置有 `⌘,` 入口。权限尽量在用户使用相关功能时请求。Maccy 提供暂停及跳过下一次复制、普通与全部清除、应用和类型过滤。源码的来源应用取自当前前台应用，暂停分支之前已检查剪贴板条目类型。过滤和暂停可以作为体验参考，适用边界应由 Clipic 自己确认。 [HIG Menu bar extras](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar#Menu-bar-extras) · [HIG Settings](https://developer.apple.com/design/human-interface-guidelines/settings#macOS) · [HIG Privacy](https://developer.apple.com/design/human-interface-guidelines/privacy#Requesting-permission) · [Maccy Usage](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/README.md#usage) · [忽略类型](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/README.md#ignore-custom-copy-types) · [来源判断](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Clipboard.swift#L27-L40) · [暂停与过滤顺序](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Clipboard.swift#L159-L191) |

## 竞品本机实证

- **Snipaste Mac 2.11.3**。824 px 的 2× 图以 412 pt 显示。同一组记录中，824 pt 宽的贴图在距左边 25% 与 75% 处滚一档，左边约移 −21 与 −62 pt。右外侧 3 pt 向内拖 40 pt 缩小，右内侧 3 pt 拖动则移动，部分路径命中不稳定。可以用来定义 Clipic 的指针反馈和边缘命中任务。外框宽度、吸附阈值、缩略组合键、重叠穿透及实体触控板行为仍有待验证。[仓库对照记录](../BASELINE.md#参考产品实测与证据边界)
- **Maccy 2.6.1**。仓库记录了 0.5 秒轮询、普通历史默认 200 条，以及有负载的进程快照。仓库未记录该版本的搜索、预览或焦点对比任务，以上 UI 结论来自 2.8.0 的文档或源码。[仓库对照记录](../BASELINE.md#参考产品实测与证据边界)

## Clipic 设计推断与优先级

| 优先级 | 决定与可观察结果 |
| --- | --- |
| P0 · 动作与焦点 | 搜索框接收文字、空格与输入法候选操作，方向键显式进入结果。整行表示当前记录，键盘焦点另外可辨。预览关闭后按进入来源恢复焦点，异步刷新按记录 ID 保留仍存在的选中项，已消失的选中项需重新确认后才能执行。底栏写出实际默认动作，修改键和自动粘贴设置变化时同步更新。贴图及预览保持剪贴板版本，直接贴图、悬停、滚轮保持外部输入目标。若后续实现显式粘贴，仅在请求粘贴时处理权限，授权或目标确认失败时仅复制并提示手动粘贴。 [Clipic 三条主要路径](../PRD.md#2-三条主要路径) · [HIG Focus and selection](https://developer.apple.com/design/human-interface-guidelines/focus-and-selection#Best-practices) |
| P0 · 记录控制与恢复 | 菜单栏主点按进入历史，给历史面板提供有名称且可键盘到达的菜单入口，容纳暂停或恢复、显示所有贴图、解除全部穿透和设置。菜单栏图标和历史面板能辨认暂停状态，状态文字及 VoiceOver 名称不包含剪贴板内容。设置放快捷键、历史保留、过滤和清除，支持 `⌘,`。首次写盘前说明本地保存、清除和暂停。普通清除保留收藏，全部清除确认中列出普通、收藏及贴图恢复状态的影响。明确来源过滤的边界，避免作出能识别全部密码的承诺。 [Clipic 内容与隐私](../PRD.md#4-内容与隐私) · [HIG Menu bar extras](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar#Menu-bar-extras) · [HIG Settings](https://developer.apple.com/design/human-interface-guidelines/settings#macOS) |
| P1 · 搜索与扫描 | 空查询保留「收藏／最近」，限制收藏首屏占用。给用户一个能看见搜索范围的入口说明，支持已实现的内容类型，图片尺寸命中应能解释，文件名随文件引用功能验收。选中项首先显示能辨认内容的标题或缩略图，其次是尺寸或命中位置，贴图动作预留固定位置并有文字名称。高亮只标有意义的可见匹配，正文独有命中目前用「正文匹配」。若找错同前缀长文本，再用实验验证短命中片段。空历史、无结果、暂停各有对应文案，暂停状态可同时存在于有历史和无结果的界面。 [Clipic 面板与键盘](../PRD.md#3-面板与键盘) · [HIG Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields#Best-practices) |
| P1 · 预览与贴图提示 | 预览保持独立、可返回，文字能滚到有区别的末段，图片保留比例并明确加载失败。列表标签优先于材质，检查高反差桌面、深浅色、降低透明度和增强对比度。贴图悬停边缘显示方向合适的缩放指针，缩放时短暂显示倍率。选中浮窗或打开其菜单可找到「缩放」「复位」「鼠标穿透」「关闭」，穿透状态由菜单栏提供恢复。文字正文保留滚动与选字，顶部承担移动。 [Clipic 贴图](../PRD.md#5-贴图) · [HIG Gestures](https://developer.apple.com/design/human-interface-guidelines/gestures#Best-practices) · [HIG Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility#Vision) |

## 候选方案和取舍

| 方案 | 行为 | 收益与代价 |
| --- | --- | --- |
| A · 紧凑单栏，按需预览（推荐先验收） | 保留当前玻璃质感紧凑列表，按可预测的现有顺序搜索并显示标题高亮或「正文匹配」。预览按钮始终可达，列表焦点时可用空格。宽处可侧开，窄处在原面板内切换。退出按进入来源恢复查询、选中项和滚动位置。 | 打开即输入，例行取回操作短，屏幕边角也可用。遇到标题相同的图片或长文本，用户可能需要多次打开预览辨认。 |
| B · 搜索结果与详情并列 | 空查询仍紧凑。查询后按字面标题命中优先，正文独有命中其次，同级按最近顺序，正文命中显示一小段上下文。宽屏由明确操作打开详情，打开后持续跟随选中项。窄屏沿用面板内返回。 | 适合逐条核对相同标题的图片与文字，减少反复开关预览。需要管理更宽的窗口、快速浏览时的图片请求，以及查询改变后结果重排。剪贴板正文片段会更显眼，需另测肩窥和屏幕共享下的可接受性。 |

先按 A 走通 P0 和主路径。若同前缀文本或同尺寸图片任务中，至少两位参与者误选或反复开关预览，再用同一份素材做 B 的局部对照。比较时先单独切换排序及命中片段，再单独切换预览保持策略，便于看清差异来自哪里。模糊搜索、自动弹预览与额外遍历键位等到具体任务显示需求再评估。[Clipic 已选面板方向](../PRD.md#1-产品边界) · [Maccy 侧边预览实现](https://github.com/p0deje/Maccy/blob/7c1644bfbed1dd0d703ecdbaf4a1b9a3a1d0b295/Maccy/Observables/SlideoutController.swift#L127-L150)

## 可执行验收任务

以下为待执行任务。准备隔离剪贴板、临时历史库和合成素材。焦点与误粘贴用两扇测试宿主文本窗口观察，输入法用实际 macOS 拼音候选窗，手势用实体鼠标和触控板。建议找五位未看说明的使用者做发现性任务。记录首次成功、误操作、从呼出到完成的用时和求助点。A/B 使用相同任务和等价素材，交替出场顺序。任何误粘贴、内容泄露或无法退出穿透都阻止发布。发现性任务以至少四人无提示成功为本轮设计目标。[现有窗口测试与未覆盖项](Delivery.md#第四阶段--找回记录与预览返回) · [PRD 首版验收](../PRD.md#6-首版验收顺序)

| 任务 | 合成准备与通过条件 |
| --- | --- |
| 1 · 找回一条旧文字 | 放入 200 条记录、50 条收藏及两条开头相同、末尾不同的长文本。任务为取回末段带 `hello world` 的旧项，再用 `⌘F` 换一个查询。搜索接受空格，能区分可见匹配和正文独有命中，被折叠的收藏也能搜到。「清除」保留历史。分别记录首次正确命中位置、预览打开次数和复制错误数。 |
| 2 · 中文组词与选择延续 | 拼音组词期间按方向、空格、回车选候选，候选正常提交，未触发复制、预览和贴图。从非首行依次执行预览、Esc、方向键，继续到相邻记录。刷新插入新内容时保持当前记录，旧查询和旧预览的迟到结果不覆盖新状态。检查 VoiceOver 能读出当前行、预览按钮和返回目标。 |
| 3 · 旧图对照与粘贴安全 | 用两张同尺寸不同角标的旧图 A 和 A′，当前隔离剪贴板写合成文字 B。把指定 A 预览后贴到屏幕，回到原窗口继续输入并手动粘贴，仍得到 B，版本未变。单测两窗口快速切换和点外部。若后续接入显式粘贴，再验收拒绝辅助功能权限和粘贴目标失效时仅复制。 |
| 4 · 看清并操作窄面板 | 在四角和窄屏查看长标题结果与预览，覆盖深浅色、高反差背景、增强对比度、降低透明度和全键盘控制。「贴图」与「预览」在打开或选中后能找到，关键文本不被截掉，窄处返回恢复行和查询。文件引用若已接入，加入一个失效文件并检查禁用动作和失败提示。 |
| 5 · 第一次调整浮窗 | 交给参与者一张合成图，要求放大右侧局部、复位、让鼠标点到下方窗口、再恢复贴图交互。分别用鼠标和实体触控板走一遍，观察倍率和边缘指针。对照右内外 3 pt 的拖动、两窗重叠、没有中键及实体功能键冲突等场景。测试者能从菜单恢复穿透和隐藏状态。文字便签追加滚到底并拖选末段，位置与字号保持。 |
| 6 · 暂停和清理 | 合成普通项、收藏、隐私标记项、一个在途记录和一张隐藏贴图。用户从菜单暂停，恢复后没有补录，标记项未入库，暂停期间经显式请求临时贴出的合成项不进入恢复槽。重启检查记录与保留策略。普通清除保留收藏，全部清除的确认范围与最终状态一致，两者均保留独立剪贴板的 B。核对设置中的内容用量、磁盘占用和日志无素材正文。 |

现有 `make panel-shots` 和 `make panel-speed` 可复用为回归入口。已有 P95 计至应用绘制和可编辑，全局热键分发和系统上屏需用实际呼出路径另测。先用纯合成历史确认任务质量，再用相同数据回归热打开 P95 < 50 ms、搜索 P95 < 20 ms。[既有测量口径](Delivery.md#第三阶段--响应和后台资源) · [性能目标](../DESIGN.md#性能验收)

## Clipic 本机走查

走查使用已有的合成素材窗口截图和当前代码，未重新操作竞品。截图在 `.build/panel.PsEneD/`，可通过 `make panel-shots` 生成新的同场景截图。当前性能读数来自既有隔离测试。 [交付记录](Delivery.md#第四阶段--找回记录与预览返回)

| 观察 | 实际代价 | 优先验证 |
|---|---|---|
| 深浅色搜索各显示两行，零结果也使用 352 × 462 pt。空历史是 352 × 238 pt。输入期间保持搜索栏和底栏位置。 | 短结果占空间，但随结果逐字缩放也会改变鼠标目标及预览空间。 | 对照固定紧凑高度与有边界的收缩。后者固定搜索栏锚点，候选词组合、连续选行、悬停操作及预览打开时保持高度。 |
| 浅色搜索中同一行同时有选中底色、黄色命中、行尾「贴图」和 `⌘1`，底栏另有贴图。深色依旧可辨识。 | 文字截断时，多个提示竞争视觉注意力。行尾按钮长度又直接影响标题可读宽度。 | 让标题和命中优先，键位用次要色保留。比较选中行和底栏两处贴图入口的视觉权重。鼠标仍可从选中行直接贴出，底栏仍提示快捷键。 |
| 五十条收藏折叠后，首屏能看见最近复制。搜索画面把收藏命中与其他命中分成两组。 | 空查询的分组有价值，两个命中时两级标题仍占两行空间。 | 保留空查询分区，对照查询时用一个结果区并用星形标记收藏，专项检查原排序、数字快捷键和语音朗读是否更容易预测。 |
| 图片预览点击内容区立即收起。贴图窄边可缩放，当前代码未提供对应的缩放光标。 | 用户可能在检查图片时提前退出，也可能把边缘拖动误认成移动。 | 分别比较显式关闭、Esc 与内容点击的分工，以及边缘光标和仅在手势期间出现的倍率反馈。滚轮、精确滚动和捏合各自测量。 |
| 左击菜单栏与热键目前共享指针入口。管理菜单需要右键，且清除项出现在前部。 | 菜单栏入口和快捷键入口缺少各自的定位和引导，低频管理动作比日常动作先出现。 | 左击按状态项几何定位，热键按指针和屏幕定位。试验把暂停、恢复穿透与设置等管理入口按任务排列，清除单独成组并保留确认。 |

代码入口：[面板定位](../Panel.swift#L204)、[缩略图与快速动作](../Panel.swift#L412)、[图片预览点击](../Float.swift#L653)、[贴图边缘](../PinGeometry.swift#L46)、[缩放事件](../Float.swift#L741)、[状态栏菜单](../main.swift#L112)。表格后两列为待验证判断。

补测优先从原生编辑器和浏览器两个输入目标开始。面板紧凑方案用同一份 0、2、9 条命中的数据做对照，记录查找耗时、搜索栏位移和误点。试验高度策略时核对候选窗、选中项 ID 和屏内预览。点击缩放边缘的测试按输入设备分列，混合倍率跨屏单列。
