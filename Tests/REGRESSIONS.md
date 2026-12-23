# 历史回归清单

按可观察的行为合并重复记录，保留每个原编号以便回查。最早的审计包含 122 条程序与测试记录，另有 1 条发布内容核对（`P3-A4-HYG`）。一条记录可能涉及多个缺陷，同一缺陷也可能多次出现。表中编号只用于追溯，不能据此计算缺陷修复率或代码覆盖率。

全量入口为 [run.sh](run.sh)。构建后可用 `bash Tests/test-controller.sh` 或 `bash Tests/test-imk-bridge.sh` 单独复现输入问题。表中列出测试组和主要断言所在函数。真实桌面、外设和跨应用验收见 [INVARIANTS.md](INVARIANTS.md)。

下面 64 行历史记录按行为分组，按原始记录计数；表中另有 155 行以 `V2-` 开头的 2.0 回归点和 6 行以 `V2.1-` 开头的 2.1 回归点，不计入这些统计。每个反引号内的编号算一条，包含斜线、逗号或范围的合并编号也只算一条。每条只归入一类。同一行保留了固定复现用例与性质测试时，按性质计。表后列举的后续变更单独追踪。

| 证据 | 原始记录数 | 判定方式 |
| --- | ---: | --- |
| 性质 | 119 | 对组合输入、事件序列或边界值检验同一约束。范围以表中描述及测试实际构造的输入为准 |
| 替代 | 2 | 旧实现已移除，检查相邻的现有行为 |
| 编译 | 1 | 编译器直接拒绝已知错误写法 |
| 合计 | 122 | 仅汇总历史记录 |

原先需要补测的 28 条记录已按可控输入补充事件顺序、故障注入和恢复断言。系统服务或设备使用替身时，性质只约束小飞鼠收到事件后的行为。[实机验收步骤](INVARIANTS.md#跨应用与外设验收)单独检查事件投递、系统焦点及硬件表现。

新问题应补充可复现的最小事件序列、违反的约束和测试入口。保留触发过错误的具体输入，扩展其相邻边界。涉及时间时同时测试过期操作和恢复路径。

## 输入控制器、候选窗与输入源

| 历史编号 | 证据 | 触发条件与预期行为 | 测试入口 |
| --- | --- | --- | --- |
| `R0-A1-P0-1`、`R0-A1-P0-2` | 性质 | 空组合接收删除、方向键或空刷新时，保留选区，不写入标记 | controller · checkInput |
| `V2-BS-1` | 性质 | 用退格删空拼音后，万象 18.4.1 的退格限制要等按键松开才放行，macOS 不向输入法发送松开事件，此后空组合的退格一直被吞，网页只剩选中删除可用。空组合且无候选时，退格及其 Shift、Control、Option 组合交给应用 | controller · checkBackspaceWithoutComposition |
| `R0-A1-P0-3`、`R0-A1-P0-4`、`P1-A-P1-5`、`P1-F1-P0-5 / F2-2` | 性质 | 客户端换绑后旧提交、失活和面板回调交错，只有新客户端拥有组合与面板 | controller · checkLateSequences、checkCompositionOwnership、checkHandoffs |
| `R0-A1-P0-5`、`SMOKE-P0-PANEL` | 性质 | 16 组候选、提示、展开、关闭再显示的真实 AppKit 窗口切换。旧定时器不能隐藏新面板，窗口不得激活应用 | controller · runPanelChecks、checkStatus |
| `R0-A1-P0-6`、`P1-A-P0-1`、`P1-D-P0-1`、`R0-LIVE-P1-TIS` | 性质 | 父源、简繁模式分别缺失、关闭、启用时，读取属性后释放，禁用父源不能报告就绪 | input-sources · SourceProperties、ActivationTests |
| `R0-A1-P0-7` | 性质 | 窗口、行或时间变化后不得复用过期光标锚点 | controller · checkPlacement、checkInlineAnchors |
| `R0-A1-P1-1`、`R0-A1-P1-2` | 性质 | 同应用替换代理保留英文模式，空标识可恢复，活跃输入不反复查标识 | controller · checkInput、checkClients |
| `R0-A1-P1-3` | 性质 | 128 种设备和修饰键组合从相反的残留位再激活，下一次相同修饰键事件透传，不创建组合或写入文本 | controller · checkClients，capsule · checkModifiers |
| `R0-A1-P1-4`、`R0-A1-P1-5` | 性质 | 翻页、缩放与重复刷新不重复查询光标或调前窗口，隐藏后释放显示状态 | controller · checkInput、checkPaging、checkStatus |
| `R0-A1-P1-6`、`P1-A-P1-1`、`P3-A1-P1-1` | 性质 | 数字不提交不可见词，跨行标点翻页后上屏词与高亮一致 | controller · checkPaging |
| `R0-A1-P1-7`、`P2-A1-P2-12` | 性质 | 预览时按 Command 组合键，先中断再清除，原快捷键透传 | controller · checkInput、checkIntegrated |
| `R0-A1-P1-8`、`P1-A-P1-2`、`P1-A-P1-6` | 性质 | 普通与安全启动各自交叉隐藏与可见状态，检查过期重试、错误事务号、超时及退出。放锁后两次实际隔离重部署 | controller · checkStartup、checkMaintenance |
| `R0-A1-P1-9`、`P2-A1-P2-11` | 替代 | 旧排版和候选注释渲染路径已经移除。现测长文本、UTF-16 命中及深浅色对比 | controller · checkTextLayout，capsule · checkColorsAndShapes |
| `R0-A1-P2-1..7`、`P1-A-P2-1..8` | 性质 | 无字符按键、组合键和再激活保留组合，16 种无效坐标恢复后只提交一次。检查中英文通知、配置关闭及同步互斥 | controller · checkClients、checkHandoffs、checkMaintenance，sync · gates |
| `R0-A4-TEST` | 性质 | 合成清单忽略顺序和无关输入源，能检出 ID、重数、启用位和图标 URL 变化。全量测试还比较运行前后清单，无法检测中间瞬态 | run.sh · InputInventory.checkInventory |
| `P1-A-P0-2`、`P1-A-P1-4` | 性质 | 短函数表不得越界，Rime 接口结构体声明的长度与内存布局一致 | capsule · checkAPITable、checkSize |
| `P1-A-MENU` | 性质 | 切换语言与听写状态时设置独占首组，个人词典位于听写记录之后 | controller · checkMenu |
| `R0-LIVE-P1-TIS-DUP` | 性质 | 27 种目录状态及 192 组重复记录历史，反转目录顺序、延迟注册、切换简繁时不得重注或覆盖手选 | input-sources · SourceProperties、ActivationTests |
| macOS 27.0.1 输入法安装确认 | 独立安装器实测与隔离回归 | 键盘设置收到旧面板文件时可能只打开页面。安装器只传入启用参数，由系统弹框。用户允许后重查父源和模式，超时不得重复请求或报告成功 | input-sources · KeyboardApprovalTests、ActivationTests |
| 启用迟到、无弹窗、撤销与重试 | 性质 | 没有确认时提供重试和其他方式。恢复后按实际状态更新。撤销父源不能再次请求。旧结果不能覆盖新操作 | input-sources · ActivationTests，core · SetupProperties.systemApproval |

## 听写、焦点与会话交接

| 历史编号 | 证据 | 触发条件与预期行为 | 测试入口 |
| --- | --- | --- | --- |
| `R0-A2-P0-1`、`P1-F1-P0-4 / F3-P0-4,5` | 性质 | 无标记、无选区且矩形只有原点时禁止插入。仅有有效光标矩形时可写一次。普通客户端核对 UTF-16 长度增量，WebKit 缺少范围时保留草稿 | controller · checkReentry、checkClients，imk-bridge · async-not-found-caret、zero-size-origin-rect-not-editable、no-double-insert-on-unverified-outer |
| `R0-A2-P0-2`、`P2-A1-P2-9`、`P3-A1-P2-1`、`P3-A1-P2-2` | 性质 | 旧会话取消、超时、被替代或提交时，接手会话继承原输入源。延迟切回不得覆盖手选来源 | controller · checkIntegrated，imk-bridge · back-to-back-restore |
| `R0-A2-P0-3`、`P1-A-P1-3`、`P2-A1-P1-5` | 性质 | 清预览、失活、旧包和换代理交错，最后可见版本只通知丢失一次，整理回包不能复活标记 | controller · checkIntegrated，core · verifyDictationPreview |
| `R0-A2-P0-4` | 性质 | 回复晚于 3 秒且仍在截止时间内可接收。按帧前缀、截止时间及取消状态，区分读完、超时和取消 | imk-bridge · socket-wait-over-3s、BridgeProperties.checkReadDeadline |
| `R0-A2-P0-5`、`P1-F1-P0-3 / F3-P0-2,3` | 性质 | 查询应用标识期间换代理、改变进程或进入安全输入，不向旧目标写入 | controller · checkReentry、checkIntegrated，imk-bridge · helper-xpc-bundle-match |
| `R0-A2-P0-6`、`P3-A1-P1-2` | 性质 | 准备或插入时失焦、安全输入、断连与超时组合，禁止误插，保留错误原因 | controller · checkFollowUp、checkClients，imk-bridge · BridgeProperties |
| `R0-A2-P1-1..7` | 性质 | 锁竞争跨过重试上限后恢复、旧回调重入、20 组延迟恢复中手选或禁用。真实套接字写满后取消、超时再恢复 | controller · checkIntegrated，imk-bridge · checkSendBackpressure，core · previews、coldBoot |
| `P1-F1-P0-1`、`P2-A1-P2-8` | 性质 | 等待重绑的激活栈内不插字，空标识代理获得检查期，回调后再决定目标 | controller · checkFollowUp |
| `P1-F1-P0-2 / F3-P0-1`、`P2-A1-P1-1`、`P3-A1-P1-3` | 性质 | 准备、预览、插入前换代理，嵌套终稿等待预览返回，取消或换进程时不提交 | imk-bridge · BridgeProperties、same-app-recycle-switch-first |
| `P1-F1-P0-6`、`P2-A1-P1-2` | 性质 | 已在小飞鼠时等待原编辑器恢复或新编辑器激活，禁止借切换 ABC 恢复焦点 | controller · checkIntegrated，imk-bridge · non-editable-handoff、same-proxy-becomes-editable |
| `P1-F1-P0-7`、`P2-A1-P1-3` | 性质 | 所有编辑器失活后均须等新的激活或明确的客户端输入事件。旧选区和光标矩形不能证明仍有焦点 | controller · checkIntegrated、checkReentry，imk-bridge · withdrawn-then-reactivated、lost-focus-after-prepare |
| `P1-F3-P0-6,7`、`P2-A1-P2-6` | 性质 | 冷启动唤醒后重试，失败或取消时归还之前输入源，不重发可能已提交的正文 | core · coldBoot、retryTiming |
| `P1-F2-P0-1`、`P2-A3-P2-3` | 性质 | 32 种关窗条件与 32,768 条五步序列涵盖重开、失活、模态与超时回调。离屏 AppKit 关闭两个窗口后，原编辑器仍能响应换行 | core · windowEvents、deferredCloseSequences、editorAfterClose、hudEvents |
| `P2-A1-P1-4` | 性质 | 外部切换后残留的 Spotlight 代理不能覆盖前台目标 | controller · checkIntegrated，imk-bridge · spotlight-overlay-rejected |
| `P2-A1-P2-7` | 性质 | 从实际写入至确认结束标记正在插入，期间更换代理不重复提交 | controller · checkReentry、checkIntegrated，core · commitOwnership、unconfirmedInsertion |
| `P2-A1-P2-10` | 性质 | 还原前手选 ABC、其他中文模式或第三方输入源，立即及延迟恢复均不得覆盖用户选择 | controller · checkIntegrated，imk-bridge · manual-abc-before-restore、manual-abc-before-commit |
| `V2-T2-1` | 性质 | 听写套接字放在共享的 /tmp 时，另一个账户可先建同名文件夹，本账户的输入法从此无法监听。套接字移到本账户的临时文件夹，只有本账户可写，原有的双向签名校验不变 | imk-bridge · BridgeProperties.checkSocketLocation、wrong-server |
| `V2-T2-2` | 性质 | Raycast、Alfred 等不激活的面板不会成为前台应用，终稿因此送不进面板。已在小飞鼠时，绑定开始录音前小飞鼠正在服务的那个输入框，且它须晚于前台应用的激活。早于前台激活的旧面板客户端仍被拒绝 | imk-bridge · panel-client、spotlight-overlay-rejected |
| `V2-T2-3` | 性质 | 录音中切到别的应用，一次切换就让本轮不再自动填入。输入法记住开始时的输入框，回到同一输入框照常写入一次。回到别的输入框或停止时仍在别处，不写入，保留可复制的草稿，不自动重试。从其他键盘开始且填入时才切换时，输入法没见过该输入框，同样给草稿。切走前显示过预览时仍按可能残留处理 | imk-bridge · return-same-field、return-same-field-switch-first、return-other-field、away-at-commit、return-from-abc、BridgeProperties，core · workspaceRoundTrip、workspaceWithDraft |
| `V2-T2-4` | 性质 | 其他应用长期开着系统安全输入时，普通输入框也被拦下并提示安全输入保护。小飞鼠为当前输入源且服务目标输入框时，开始前已开启的标志不再拦截。没有可用客户端、换成其他键盘或录音中新开启时，仍按系统标志拦截，不写入并保留错误原因 | imk-bridge · secure-held-elsewhere、secure、reentrant、activation-masks-secure，core · secureInputElsewhere、secureInput、secureDuringFlush |
| `V2-T2-5` | 性质 | Chrome、VS Code、终端等编辑器回读滞后、把光标移走或不回报时，文字已写入却提示核对输入框。只有编辑器给出相反证据才提醒：光标没动、标记残留、Safari 读回别的文字。无从确认时照常算送达，打开“填入后保留听写结果”时保留 5 秒可复制结果。终稿仍只提交一次 | controller · IntegratedProperties 的 late、elsewhere、unsupported、ignored 及 Safari 终稿结果，core · unverifiedDelivery |
| `V2-204-SRC-1` | 复现（真机） | 从 ABC 等其他输入法开始听写时，小飞鼠用 TISSelectInputSource 切过去，macOS 常常要等一次按键、点按或换焦点才把输入框交给它，结果什么都没填（no_client / activation_timeout，文本编辑和 Safari 网页 10 次里 9 次）。之后又切回原输入法，下一次照样失败。现在只要切到过小飞鼠，听写结束后就停在小飞鼠：填入、失败、取消、太短、超时都一样。“听写 › 高级 › 听写后切回原来的输入法”默认关，打开时同以前。这个选择随每次准备请求交给输入法；应用冷启动时自己切换的地方用同一规则。人在听写中或之后自己切换，两种设置下都以人为准。嵌套会话由最后结束的会话决定是否切回，关闭时不留下待恢复的记录 | controller · IntegratedProperties（从 ABC 开始的五种结束方式 × 两种设置；嵌套会话加五种设置组合），core · CoreTests（默认关，恢复备份不覆盖本机的选择） |
| `V2-204-SRC-2` | 复现（真机） | 填不进时卡片只写“未能填入”，不说该怎么办。现在原因是 no_client，或激活超时（activation_timeout）的 non_editable / focus_changed，且听写从其他输入法开始时，标题不变，下面一行写：停在小飞鼠时「已切换到小飞鼠。点一下输入框，再按「重新填入」。」，切回时「先切换到小飞鼠，点一下输入框，再按「重新填入」。」。只有卡片上有“重新填入”按钮时才显示，从不叫人再说一遍。点输入框或切换输入法都不会关掉卡片；重新填入会重新准备，写进此刻同一应用里有焦点的输入框。小飞鼠不是当前输入法时（比如人已经切走）不说“已切换”，改用后一句。Fn 提示适用时仍显示 Fn 提示。输入法的失败回复带上开始时的输入法，开启“光标处实时显示”时也能判断 | core · AudioLifecycleTests.borrowedSourceHint，controller · IntegratedProperties（no_client 回复带 ABC） |
| `V2-204-SRC-3` | 复现（真机） | 文字已经填入，浮窗仍显示整段结果和复制按钮：从其他输入法开始时每次都显示。现在填入成功后不显示，不论从哪个输入法开始；只有编辑器回执是 inserted_unverified 且打开“填入后保留听写结果”时才显示 5 秒。这个开关存为新的 keepUnconfirmedTranscript，默认关；2.0.3 存下的 keepTranscriptAfterSwitch = true 不再起作用，不做迁移 | core · AudioLifecycleTests.switchedTranscript（含旧设置文件）、CoreTests |
| `V2-204-HIST-1` | 复现（真机） | 听写记录里点一条（如标着“未填入”的）什么都没复制，也不显示“已复制”。文字用 `.textSelection(.enabled)`，SwiftUI 把它放进 NSTextView；在能成为主窗口的设置窗口里，这个视图按下时自己跟踪鼠标、吞掉松开，叠在上面的点按手势从不触发；元数据那一行和空白处根本没有点按处理。2.0.3 的测试用不能成为主窗口的面板，文本视图不跟踪，手势照常触发，所以测试通过而真机失败。现在文字由一个可选中的文本视图显示，由它自己判断：跟踪结束后单击且没有选中文字就复制整条，拖动只选中部分文字不复制，空格和回车也复制；元数据那一行和空白处点一下同样复制，按钮照常。不加复制按钮 | core · UIProperties.historyCopy（能成为主窗口的面板，真实按下、拖动、松开事件：文字、元数据行、拖动选中） |
| `V2-210-END-1` | 读代码发现 | 从 ABC 开始听写，填入失败后浮窗不显示“点一下输入框，再按「重新填入」”的提示：提交失败后会自动再准备一次，这时已经停在小飞鼠，浮窗按这次准备的输入法判断，以为不是从其他输入法开始。现在按听写自己那次准备时的输入法判断。原测试里自动重试从不运行（目标应用不在前台），所以没发现 | core · AudioLifecycleTests.borrowedSourceAfterAutomaticRetry（自动重试真正运行：两次提交） |
| `V2-210-END-2` | 复现（真机） | 从 ABC 或别的输入法开始听写常常不填入：macOS 选中小飞鼠后只把输入框交出约 1.5 毫秒（0–13 毫秒）就收回，而小飞鼠要等激活稳定 28 毫秒才写，所以总错过；从微信输入法开始在 Safari 里 10 次全失败。原型在测试 Mac 上 180 次：照旧 49/60，收回时写 60/60，没有重复、错位或半句。现在激活还在等稳定时被收回，终稿当场写进这次激活给的输入框，写前重新核对安全输入、前台应用、是否离开或换输入法、请求是否还在。一次听写最多写一次；结果无法确认，回执为 inserted_unverified | controller · checkIntegrated（替身按 0.3/1.5/5 毫秒收回，另含没有激活、两次激活、别的应用、中途安全输入、换输入法、离开、新请求、连接断开、切回后重新填入） |
| `V2-210-END-3` | 复现（真机） | 2.0.9 打开“听写后切回”301 次里 4 次没填入：macOS 把激活保持 35–51 毫秒才收回，比 28 毫秒的稳定等待长，这时等待已结束、普通路径还没写到，收回找不到等待中的激活，结果 focus_changed / activation_timeout（从 ABC 连续听写 18 次里 5 次）。现在从选中小飞鼠到某一条路径占用写入之前，这次输入框被收回都当场写入，核对项同前；普通路径随后停下，不报失败。一次听写最多写一次 | controller · checkIntegrated（替身在 27/28/29/35/50 毫秒收回且读取选区很慢；在普通路径开始、读选区时、写入前、写入当中收回；光标查询中再激活又收回） |
| `V2-210-END-4` | 复现（真机） | 从 ABC 开始听写没填入，卡片有“重新填入”的提示；按“重新填入”又失败（no_client / activation_timeout，这次根本没有激活），新卡片却没有提示：重新填入失败后的卡片没算提示，而卡片保存的准备结果是自动重试的那次，已停在小飞鼠。现在卡片记着听写开始时的输入法，重新填入再失败时照同一规则显示提示；提示文字待定 | core · AudioLifecycleTests.borrowedSourceAfterAutomaticRetry（重新填入再失败） |

## 快捷键、语音服务和本地模型

| 历史编号 | 证据 | 触发条件与预期行为 | 测试入口 |
| --- | --- | --- | --- |
| `R0-A3-P0-1`、`P2-A2-P2-1`、`P2-A2-P2-2` | 性质 | 无关滚轮、松键和媒体事件不启动或结束听写。Fn 在等待期间失活不产生幽灵按下 | core · verifyRegressions、verifyFnBoundaries、verifyGestureTraces |
| `R0-A3-P0-2` | 性质 | 录音启动延迟不改变松键时间对应的轻按或长按判定 | core · verifyDelayedReleaseAndSleep、verifyOwnership |
| `R0-A3-P0-3`、`P1-B-P0-1,2` | 性质 | 设备重绑前后采样率为零时禁止安装音频回调，在采集队列销毁不自锁 | audio-devices · checkDevices、checkLevels |
| `R0-A3-P0-4`、`P2-A2-P2-6` | 性质 | 原先静音、设备短暂断开、音量量化或渐变被取消时，保留原路由和用户音量 | audio-devices · checkLevels |
| `R0-A3-P0-5`、`P1-C-P1-2` | 性质 | Apple 听写替身在 8 个启动点分别超时和取消，检查资源释放、重启后音频顺序及收尾取消。子进程绑定前取消不泄漏 | local-asr · SpeechProbe.checkStartup、checkSubprocessCancellation，core · verifyTimeoutAndProviders |
| `R0-A3-P0-6` | 性质 | 握手超时、终包截断、迟到的文本或时长都不能覆盖最终结果或无限等待 | core · streaming、verifyStreamingProperties、verifyFinalResults |
| `R0-A3-P0-7`、`P1-C-P1-1` | 性质 | 真实隔离子进程在握手和转录期间分别取消、立即卸载、等待卸载和退出。用进程锁排除重叠加载，区分重启与退出后拒绝 | local-asr · checkReplacements、checkShutdown、checkSubprocessCancellation |
| `R0-A3-P1-1..6` | 性质 | 跨轮 Esc 所有权、事件监听恢复、音频改道重启、迟到通知和重复通知。144 组标签清理及 HTTP 失败优先级 | core · verifyEscapeRelease、verifyFirstGlobalEvent、verifyPolish、downloadResponses，audio-devices · checkDevices |
| `P1-B-P1-1,6,7 / F2-3,4,5,6,7`、`P1-B-P2-1..6 / F3-P1..P2` | 性质 | 72 组逐包发送中进入安全输入的顺序、19 个取消重试边界，旧会话回包不得覆盖新预览。交叉检查浮窗命中、按键和同步互斥 | core · secureDuringFlush、previews、retryTiming、hudEvents，controller · checkIntegrated，sync · gates |
| `P1-C-P1-3`、`P2-A2-P2-5`、`P3-A2-P2-2` | 性质 | 组合状态码、错误码及说明字段，区分令牌失效与暂时错误，换账号时旧请求不可跨账号重试 | core · verifyTimeoutAndProviders、oauthRetry |
| `P1-C-P1-4`、`P2-A2-P2-8` | 性质 | 下载、卸载和重装交错时，迟到回调不得写入新目录或覆盖新进度 | local-asr · checkInstallIsolation |
| `P1-C-P1-5` | 性质 | 模型与服务组合只发送适用的推理参数，区分默认与延长时限 | core · configuration |
| `P1-C-P1-6` | 性质 | 两类引擎在成功、请求损坏和推理失败后都调用缓存清理。检查调用次数，显存占用需真机测量 | local-asr · WorkerProperties |
| `P1-C-P2-1..10` | 性质 | 两家流式服务 162 组收尾次序、压缩帧截断、迟到回复和并发取消。回环登录服务错误后重试、拒绝授权及转义解码 | core · verifyStreamingCancellation、verifyStreamingProperties、streaming、callbackSocket |
| `P2-A2-P2-3` | 性质 | Fn 偏好不存在时使用缺省值，已有配置按原值读取 | core · configuration |
| `P2-A2-P2-4`、`P3-A2-P2-1` | 性质 | 浏览器预连接、连接重置、超时或用户退出时，回环回调能够继续处理或释放监听描述符 | core · callbackSocket |
| `P2-A2-P2-7`、`P3-A2-P2-3` | 性质 | 不同通道数、交错方式、字节序和 24 位对齐下，末通道信号参与音量计与混音 | core · verifyPCMLayouts |
| `SMOKE-P2-1` | 编译 | 测试缓冲区写入遵守 Swift 独占访问规则 | core · 编译 ProviderTests.swift |

## 更新、安装、同步与设置

| 历史编号 | 证据 | 触发条件与预期行为 | 测试入口 |
| --- | --- | --- | --- |
| `R0-A4-P0-1` | 性质 | 旧进程收到 TERM 或 KILL 后，新进程组内的子进程存活，且不持有旧锁。2.0 起登录启动改用系统登录项，旧版写入的启动配置被删除 | instances · checkGroups、checkLockRecovery，lifecycle · LoginItemChecks.migration |
| `R0-A4-P0-2`、`P1-D-P1-3,4,5,6` | 性质 | 旧进程迟退、四次移包、注册、启动、回执和健康检查共 12 个故障位置。每条失败路径用新事务重试，校验两套应用及锁恢复 | updates · check_swap_recovery，instances · checkRaces、checkForwarding、checkLockRecovery |
| `R0-A4-P0-3`、`SMOKE-P1-1` | 性质 | 重复回滚后配置时间严格晚于旧文件与编译产物，确保重建 | core · rollback、verifyRime |
| `R0-A4-P0-4` | 性质 | 并发写入、异常和锁竞争时只允许一个写入者，静默更新须在获得锁后重新检查空闲 | core · concurrentMutations、silentUpdates、DeploymentProperties，sync · gates |
| `R0-A4-P1-1..8`、`P1-D-P2-7..11 / F-P2-6..9` | 性质 | 16 组配置映射往返和重复写入，18 组子进程回执核对事务、状态与 PID。拒绝无效转发参数，保留备份恢复路径 | updates · checkSchemaRoundTrips，instances · checkLaunchReceipts、checkForwarding，core · verifyBackup |
| `P1-D-P0-2 / F-P0-1`、`P2-A3-P1-1`、`P2-A3-P1-2`、`R0-LIVE-P0-PKG` | 性质 | 分别核对原始压缩包、解包、内嵌输入法和权限门禁。各种文件模式归一化不应掩盖原始错误 | release · ReleaseProperties，core · installation，updates、bundles |
| `P1-F-P1-2,3,4,5` | 性质 | 主应用、独立和内嵌输入法分别破坏权限、移走签名资源再恢复。比较输入源快照，检查连续会话恢复及发布包身份 | release · checkBundleRecovery，bundles，run.sh · InputInventory，imk-bridge · back-to-back-restore |
| `P1-E-P1-1..6`、`P1-E-P2-7..18` | 性质 | 全模型选择与卸载组合，分别检查延迟下载、服务草稿、麦克风通知退订再订阅。中英文窄宽布局覆盖进度、删除、忙碌、大字、明暗和减少动态效果策略 | core · localModels、endpointEvents、microphoneNotifications、renderedControls，local-asr · checkUpgrade、checkInstallIsolation |
| `P2-A4-P1-1` | 性质 | 快速编辑、粘贴、清空和切换字段时合并写入，只更新正确账号 | core · secretWrites、secretEdits |
| `P2-A4-P1-2`、`P2-A4-P2-6`、`P3-A4-P2-1`、`P3-A4-P2-2` | 性质 | 编辑地址后立即测试、开始整理或切换预设，最新草稿被提交，路径变化作废旧结果 | core · endpointEvents、endpoints |
| `P2-A4-P2-3` | 性质 | 卸载中模型行保持不可重装，观察者收到状态变化 | core · updateGates |
| `P2-A4-P2-4`、`P2-A4-P2-5`、`P2-A4-P2-7`、`P3-A4-P1-1` | 性质 | 更新、检查和下载期间，恢复、导入、悬停和引导退出状态一致。首次探测前不误报离线 | core · updateGates、routes |
| `P2-A3-P2-4` | 性质 | 手工操作可抢占静默任务，已取消任务不能覆盖新结果 | core · silentUpdates |
| `V2-T7-1` | 复现（9b36800 失败） | 另一版本写入的同步文件含本机不认识的设置、字段或顶层键时，同步不再整体停止。认识的设置照常应用，其余留在文件夹里，状态如实说明 | sync · ProfileSyncTests.versionSkew、ProfilePreferencesTests.invalidProfiles、compatibility |
| `V2-T7-2` | 复现（9b36800 失败） | 某台 Mac 的同步文件损坏、无法读取或仍在下载时，只跳过并报告这个文件，其余照常合并 | sync · ProfileSyncTests.corruptPeer、threeMacs，ProfileFilesTests |
| `V2-T7-3` | 复现（9b36800 失败） | 恢复默认和导入备份默认只作用于本机，其他 Mac 不跟随。之后两边的新改动照常同步，选择全部 Mac 时才共享 | sync · ProfileSyncTests.localReset |
| `V2-T7-4` | 复现（9b36800 失败） | 一台 Mac 保持不了收到的值（例如缺少字体）时，不再把本机的值发回去，两台 Mac 不再来回改写。共享值再变时重新尝试 | sync · ProfileSyncTests.valueThatDoesNotStick |
| `V2-T7-5` | 复现（9b36800 失败） | 迁移助理或克隆磁盘复制了设备 ID。本机记录到了其他硬件上，或自己的文件里出现没见过的内容时换新 ID，同一项的不同改动列为冲突，同步不再永久停止 | sync · ProfileSyncTests.copiedDevice、statusAndIdentity，ProfileMergeTests |
| `V2-T7-6` | 复现（9b36800 失败） | 一台 Mac 删除词条后，另一台 Mac 更晚明确添加同一个词时保留它。延迟到达的旧副本仍不能恢复已删除的词 | sync · ProfileSyncTests.laterReAdd、threeMacs，ProfileMergeTests |
| `V2-T7-7` | 复现（9b36800 失败） | 冲突未决时在本机直接修改该项，修改会同步出去并结束冲突，不再被悄悄丢弃 | sync · ProfileSyncTests.changeDuringConflict |
| `V2-T7-8` | 审阅 9b36800 代码 | 同步连续出错时从 30 秒起倍增，最长 30 分钟再试。状态文字只在权限被拒时提到权限，其他错误说明实际原因和下一步 | sync · ProfileSyncServiceTests |
| `V2-T7-9` | 复现（9b36800 失败） | 自动分享已删除。1.x 保存的同意在启动时撤回，并通知输入法停止记录。之后出错只记在本机，不再自动上传，只有用户预览并发送的报告会离开这台 Mac | core · DiagnosticsTests.withdrawnConsent |
| `V2-T7-10` | 复现（9b36800 失败） | 词频同步每次都会重写本机导出的词库。另一台 Mac 收到内容没变、只是日期更新的文件时，不再因此同步，两台 Mac 不再轮流触发同步。内容变了照常同步，即使大小和日期没变 | sync · SyncTests.peerRewrites |
| `V2-T7-11` | 复现（9b36800 失败） | 迁移助理或克隆磁盘连同词库目录一起复制时，两台 Mac 用同一个编号导出常用词，各自把这份导出当成自己的而跳过，词频从不互相合并。设置同步发现复制后，这台 Mac 换用新的常用词编号，同步确认随之更新，设置照常同步 | sync · ProfileSyncServiceTests.copiedRimeFolder、SyncTests.configuration |
| `V2-T3-1` | 性质 | 锁屏时登录窗口持有安全输入，听写结果条的复制保护直接读系统状态，core 在锁屏的 Mac 上失败。复制保护和音频闸门共用一个可注入的安全输入探针，测试显式打开它：打开时复制被拒、剪贴板不变 | core · switchedTranscript |
| `V2-T3-2` | 性质 | 在“语音快捷键”的预设里选一个键，会追加到已有的键后面而不是替换。预设替换全部开始键，追加另一个键仍用“添加快捷键”。预设菜单后来换成「恢复默认」，同样替换全部快捷键 | core · verifyRestoreDefault |
| `V2-T3-3` | 性质 | 勾选“仅存内存”、带着它启动或导入设置时，本机已保存的听写记录被立即删除，没有询问。切换和重新读取设置都不再删除文件；已保存的记录照常载入并可删除单条（删除会写回文件），只有确认删除才移除文件和恢复副本；仅存内存期间的新记录即使重新开启保存也不写入 | core · historyRetention |
| `V2-T3-4` | 性质 | Fn 也是修饰键：Fn+方向键、Fn+Delete、Fn+F 键时，45 ms 确认的按下早于另一个键，听写先响提示音、弹出 HUD 再被取消。录音照常立即开始，但提示音、HUD 和输入法要等到 Fn 按下后 150 ms；这段时间内的组合键取消不留任何痕迹，单独按住或轻点仍在 150 ms 内出现 HUD，按下、轻点和取消的判定不变 | core · fnChords |
| `V2-T3-5` | 性质 | 松开快捷键后，识别和整理期间按 Esc 不起作用（Esc 只在录音时注册），文字稍后照常填入。处理期间用新的注册持有 Esc：按下即取消识别、整理和网络请求，之后不填入、不记账；处理结束后 Esc 立即还给前台应用 | core · escapeWhileProcessing |
| `V2-T3-6` | 性质 | 录音或处理中遇到睡眠、锁屏、显示器休眠或切换用户，这段话被直接丢弃。现在停录并照常识别、整理，结果作为未填入的草稿存进记录，可复制卡片留到用户回来；不向输入框提交、不写剪贴板、不保留音频。录音期间（且仅在录音期间）阻止显示器空闲休眠 | core · systemInterruptions、fnChords |
| `V2-T3-7` | 性质 | 所选麦克风不在时直接报错停止；没有内建麦克风（Mac mini、Studio、Pro，或合盖接外接显示器）而系统默认是虚拟输入时，“优先内建”也无法听写；合盖后仍会选中已断开的内建麦克风。现在改用并绑定系统默认输入（默认就是合盖的内建麦克风时取其余最优的输入），录音提示上方写明“改用某某”，同一替代设备只提示一次、换了才再提示；绑定失败或读回不符仍然停止 | audio-devices · checkSelectionOwnership；core · microphoneStandIn |
| `V2-T3-8` | 性质 | 失败卡片不能点按，部分提示只说发生了什么（如安全输入、无可用麦克风、无法初始化 16kHz PCM 转换器、设备断开），需要改设置时用户得自己找页面。现在所有失败都经同一个函数显示，写明下一步；麦克风权限、麦克风、识别服务和本地模型这类需要改设置的失败多一行“点按打开…”，点按当前卡片才打开对应位置并关闭卡片，旧卡片和重复点按无效，其余失败卡片仍让点按穿透 | core · failureCards |
| `V2-T3-9` | 性质 | 另一个 App 持有安全输入（如终端的“安全键盘输入”，或锁屏时的登录窗口）时，快捷键轮询在按住 Fn 或右侧修饰键后的第一个采样就放弃这次按住，即使小飞鼠服务的普通输入框允许听写，Fn 也开始不了。轮询改读可注入的安全输入探针（默认读系统状态）：探针报告未受保护时按住照常确认，按住期间报告受保护仍立即放弃，Fn 不会卡住 | core · verifySecureInputHold |
| `V2-T6-1` | 性质 | 把新版拖到 1.3.8、1.3.9 或 1.4.1 上覆盖后，旧输入法留在原处，听写报“无法验证输入法”。每次启动比较内置与已安装输入法的版本、构建号和签名，旧版、新版、重建或损坏的副本在空闲时替换，运行中的输入法退出后立即重启，去掉隔离属性，不重新注册输入源。缺失时留给向导安装，开发版不动 | lifecycle · InstallerChecks |
| `V2-T6-2` | 性质 | 在“更新源”里点“清除”后，自动和手动检查都静默跳过小飞鼠自身的更新。更新源设置已删除，检查固定使用发布仓库，小飞鼠总在检查目标内 | core · SetupProperties.componentChecks |
| `V2-T6-3` | 性质 | 更新回滚后，应用旁和支持目录里的两个暂存文件夹各留一份完整副本，恢复的旧版也不提示失败。交换脚本记下失败前的步骤，下次启动只由发起更新的版本报告一次“更新失败，已恢复 x.y.z”及原因，随后删除两边的暂存。成功提交后新版显示“已更新到 x.y.z”。进行中的交换与本次启动所属的事务保留，超过 10 分钟的残留下载、安装与交换目录清除 | lifecycle · UpdateChecks，updates · check_swap_recovery |
| `V2-T6-4` | 性质 | 标准账户、从磁盘映像或下载文件夹直接打开、他人安装的副本和开发版点“更新”，都只提示“请先安装签名正式版”。现在分别说明原因和下一步：拖到“应用程序”后再开、用管理员账户更新或下载新版替换、检查“输入法”文件夹权限、下载正式版、重开以修复输入法 | lifecycle · UpdateChecks.blockers |
| `V2-T6-5` | 性质 | 1.3.9 到 1.4.1 写入的 LaunchAgent 在升级后仍在，登录时不论听写是否开启都启动小飞鼠。现在登录启动改用系统登录项并跟随听写开关，旧配置只在标签相符时删除，其他文件和链接不动。用户在系统设置里改过的选择在再次开关听写前保持，注册失败下次重试，被系统转移（AppTranslocation）或在只读磁盘映像中运行的副本不注册 | lifecycle · LoginItemChecks |
| `V2-T6-6` | 性质 | 听写关闭时关上窗口，小飞鼠仍在后台运行，菜单栏也没有图标。现在只有听写开启时留在后台（2.0.1 起菜单栏不显示图标，见 `V2-W13-1`），否则关窗口即退出；下载、未提交的更新、输入法修复和启动任务先完成，回到小飞鼠时重新读取登录项状态。通用页原有一句说明原因（登录项被关闭或待批准时不说“随登录启动”），2.0.1 起整行删除，见 `V2-W16-2` | lifecycle · ResidencyChecks |
| `V2-T6-7` | 性质 | 没有卸载途径，手动删除应用后输入法、输入源、登录项、旧 LaunchAgent、钥匙串、偏好设置、缓存和更新残留都留在系统里。卸载先切换并停用输入源，再退出输入法，依次清除上述内容并把应用移到废纸篓。1.3.9 与 1.4.1 的安装同样清除；`~/Library/Rime` 默认只删以 momonga 命名的文件，也可保留或整个删除；iCloud 同步文件夹、鼠须管和其他应用的文件不动。某步失败时其余步骤照常执行，并逐条说明怎么处理 | lifecycle · UninstallChecks |
| `V2-T6-8` | 性质 | 在向导或输入页启用小飞鼠后，当前输入法仍是原来的键盘，打字进不了小飞鼠。现在由用户自己的启用请求或随后的系统批准变为可用时选中一次；已选中的简体或繁体保持不变，父输入源未启用时不选，启用前已可用的不动，选择失败不影响向导 | input-sources · testSelection，core · SetupProperties |
| `V2-T6-9` | 性质 | 1.4.1 用自带的交换脚本更新到新版：新版应用写入回执后不到一秒就退出，或新输入法不再接受 `--register-input-source`、`--health-check`、`--quit`，更新都会被回滚。用冻结的 1.4.1 脚本运行本版的启动回执，检查提交；回执后立即退出的应用必须被回滚。新版在更新事务提交前不因“听写关闭、无窗口”而退出 | updates · 1.4.1 swapper |
| `V2-T6-10` | 性质 | 在 1.4.x 开启过听写面板的用户，更新后 `~/Library/Input Methods/MomongaDictation.app` 仍安装并启用，新版却不再使用它。现在每次启动检查输入法时（更新事务提交之后）先取消选中并停用面板输入源、退出它的进程，再用一次改名把它移出“输入法”文件夹并删除；只处理本账户且标识相符的文件夹，链接和其他文件不动，某一步失败时其余照常执行，下次启动再试。卸载同样删除。应用里为 1.3.9 到 1.4.1 的更新器保留的空壳 MomongaDictation.app 从不安装 | lifecycle · PaletteChecks |
| `V2-T5-1` | 性质 | 旧版本可能留下没有内容的 `patch:`，输入法会拒绝这个文件。它不能挡住其他文件的保存。删掉最后一项后仍写成有效的空表，替换的键连同下面的嵌套值一起替换 | core · verifyRime |
| `V2-T5-2` | 性质 | 输入法已安装但没有运行时修改设置，曾被当成部署失败而回滚。应保留改动，输入法启动时按文件时间自动部署 | core · verifyRime，schemes · launch |
| `V2-T5-3` | 性质 | 去掉每页候选、翻页键和记住新词后，旧版本或其他 Mac 的同步资料仍带这些设置。应忽略它们，其余设置照常同步 | core · ProfilePreferencesTests、ProfileSyncTests |
| `V2-T5-4` | 性质 | 新装后按反引号，万象曾进入反查，内置拼音曾进入笔画反查。三个词库都应直接打出「·」，已有的选择保留 | core · verifyNewInstall，schemes · defaults（真实方案） |
| `V2-T5-5` | 性质 | 新装默认在三个词库一致：左右 Shift 与 Caps Lock 输入字母并切到英文，每页 9 个候选，万象和雾凇显示 Emoji。只补文件里还没有的设置，用过的 Rime 文件夹保持原样，下载中的万象预先显示首次安装后的设置，恢复默认给出同样的设置 | core · verifyNewInstall、SetupProperties.defaultsAndReset，schemes · defaults（真实方案） |
| `V2-T5-6` | 性质 | 万象把 Shift+空格绑定为“下一个方案”，什么都没打时也吞掉这个键，而小飞鼠只列一个方案。安装和启动时按方案自带的按键列表关掉这一项，方案更新挪动位置时跟着改，用户自己写的同一设置不动 | core · verifyNewInstall，schemes · defaults（真实万象） |
| `V2-T5-7` | 性质 | 个人词典给多音词逐字取读音，银行写成 yin xing、音乐写成 yin le。应先在词库里查整个词，查不到再按最长的词组拆开，剩下的字才逐字取读音。词库晚到时已存的词重新查，撤销安装也还原个人词典。用户改过的拼音在同步后保留，留空恢复自动，格式不对时不保存并说明原因 | core · verifyPersonalReadings，updates，schemes（真实万象和雾凇词库） |
| `V2-T5-8` | 性质 | 首次装万象时除了固定版本的方案，还要向 GitHub 查询并下载每日词库，多一个会失败的环节，也装了未经核对的版本。首次安装只用固定地址、大小和校验值的基础包，它自带词库；每日词库仍是用户手动选择的更新，自动更新默认关闭 | updates，core · PinyinPackageDownloadsProperties、SchemeArchiveCacheProperties |
| `V2-W4-1` | 复现（cc700e3 失败） | 雾凇自带的纠错规则把「sih 似乎」「zuh 组合」这类全拼后跟简拼读成 shi、zhu，首选变成“是”“主”。这些规则改由“按键与选项”里的「拼音容错」开关控制，两个词库都默认关闭。早期版本装的雾凇方案在首次启动时重建为新装的样子并部署一次；打开时这些规则按原顺序回到模糊拼音之前，模糊拼音照常可用，重装或更新雾凇后保留选择 | schemes · spelling（真实雾凇和万象），core · verifyCorrection、Properties.pinyinPreferences |
| `V2-W5-1` | 复现（4ef36d6 失败） | 「拼音容错」关闭时，万象自带的全拼规则仍把「sih 似乎」「zuh 组合」读成打反的 shi、zhu，首选变成“是”“祝”，`hoa` 也打出“好”。现在关闭时小飞鼠写入的拼写规则让这些规则不再生效，打开时照万象原样。早期版本的设置在首次启动时补上一次，1.4.1 明确打开的保持打开；万象更新后按新版本重写，规则与已知的不同时保留万象原样。全拼且繁体字关闭时，新装写入的文件与之前逐字节相同，只多这一行 | schemes · spelling（真实万象）、新装逐字节比较，core · verifyPinyinLayout |
| `V2-W6-1` | 复现（0819fe8 失败） | 用 ditto 解压的 1.4.0 保留隔离属性，macOS 从 `/private/var/folders/…/T/AppTranslocation/<UUID>/d/Momonga.app` 运行它。启动检查只认安装路径，既不等待、退出也不重启这个副本，旧输入法一直运行到注销，启动输入法时提示无法验证。现在这个副本算作已安装、正在运行：启动检查在安静时退出它，放好去掉隔离属性的输入法，再从“输入法”文件夹启动，安装的版本已经相符时也一样；启动输入法时先交给这次修复再继续，修复后仍从 AppTranslocation 运行时提示重试 | lifecycle · InstallerChecks，core · InputMethodStartupProperties |
| `V2-W6-2` | 复现（0819fe8 失败） | 在“通用”切换界面语言后，「导出诊断日志」「同步」等行仍是原来的语言，输入、外观和听写页也有几十处。`L()` 读的是普通单例，SwiftUI 只重算观察语言对象的视图，输入没变的子视图被跳过。现在每次 `L()` 都是可观察的读取，切换后每个显示文字的视图都重算，各页面不再各自观察语言 | core · UIProperties.languageSwitch |
| `V2-W6-3` | 复现（0819fe8 失败） | 百炼 Qwen3-ASR 调用 qwen3-asr-flash，却按 Paraformer 实时版的 0.864 元/小时标价。改为 qwen3-asr-flash 的中国内地价 0.00022 元/秒（0.792 元/小时，约 ¥0.013/分钟），百炼 Paraformer 仍为 0.00024 元/秒。2.0.1 起两者合并为一个「阿里云百炼」，按所选模型计价，见 `V2-W19-1` | core · ProviderTests.verifyCatalog、verifyDashScope |
| `V2-W6-4` | 复现（0819fe8 失败） | `MOMONGA_SIGN_ID=-` 的测试版本也带加固运行时签名。临时签名没有 Team ID，库验证拒绝输入法自带的 librime，输入法一启动就退出（134），启用和修复都提示无法验证输入法。现在只有正式签名才加运行时；临时签名只在允许开发版的检查里通过，身份是没有团队的开发版。正式版应用按自己的身份检查输入法，下载的更新从不允许开发版，都不会接受临时签名的副本 | bundles（运行时检查、真实 sign_code 签名的小程序和库、临时签名身份），lifecycle · InstallerChecks |
| `V2-W9-1` | 替代 | 2.0.0 在 macOS 27 上、小飞鼠由应用自己的请求在本次登录之后启用时，把向导和“输入”页的“按 ⌃空格 切换输入法”换成“重启 Mac 后会出现在菜单栏和 ⌃空格 切换里”。“新装的输入法要等下次登录才进输入法菜单”只是推测，从没在新装的 Mac 上证实，其他输入法装好就能切换。2.0.1 去掉这句，以及只为它记录的启用时间和读取的登录记录：小飞鼠一启用，向导和“输入”页就写本机真正可用的切换快捷键，没有快捷键时指向菜单栏的输入法菜单，两种语言都不提重启 | core · SetupProperties.switchLine、test-core.sh 源码检查，lifecycle · SwitchShortcutChecks.plainLine |
| `V2-W10-1` | 复现（fd987aa 失败） | 测试程序在临时 HOME 里运行，默认设置却不看 HOME：命名套件和测试程序自己的 `UserDefaults.standard`（以可执行文件命名）都由 cfprefsd 写进真实的 ~/Library/Preferences。每跑一次测试都留下几个空的 `app.momonga.test*`、`app.momonga.bench.*` 文件，一台开发机上已积累三百多个。现在测试的默认设置都来自 Tests/TestDefaults.swift：以临时文件夹内绝对路径命名的套件，文件就写在那个路径，随测试文件夹删除。macOS 27 的 NSTemporaryDirectory() 不看 TMPDIR，所以直接读 TMPDIR。core 和页面渲染里的 `@AppStorage` 也改用它。run.sh 在测试前后各记一次 ~/Library/Preferences/app.momonga.* 的文件名（不读内容），多出文件就列出文件名并判失败 | run.sh 收尾检查（所有测试组），core · DiagnosticsTests、InputIconInstallerTests、AudioLifecycleTests、UIProperties.diagnosticFeedback，benchmark · SpeechProbe |
| `V2-W12-1` | 性质 | 2.0 把应用与输入法之间的桥接从 `/tmp/app.momonga.imk-<uid>` 移到本账户的临时文件夹（4aa9535），1.x 输入法仍在旧路径监听，从不回答。1.4.x 输入法从 `~/Library/Input Methods` 运行时手动用签名的 2.0 替换“应用程序”里的小飞鼠，启动检查每 2 秒问它是否空闲，10 分钟后放弃，每次回到小飞鼠又从头等，旧输入法一直不被替换，等待中的词库也一直停在「正在安装…」。现在只有已安装副本的版本不低于 2.0.0（按数字比较）时才经桥接询问；更旧或读不出版本的副本只看键盘停手满一秒，听写等不能中断的工作和正在写入的 Rime 设置照样挡住重启，也不回退到旧路径。2.x 副本照旧要回答；词库的等待和提交不变，换入 2.0 后同一次安装继续完成 | lifecycle · InstallerChecks（运行中的 1.4.0 和读不出版本的副本一次替换，2.0.0 的另一构建不回答时保持 busy，版本按数字比较），core · UIProperties.silentUpdates（不经桥接时不询问输入法，其余条件照旧）、SetupProperties.waitsForNewInputMethod |
| `V2-W11-1` | 性质 | 听写快捷键可以是任意键或组合：单键（Home、F13、小键盘键、⇧+键）、分左右的修饰键单独或一起（最多 3 个）、Fn+键、鼠标中键和侧键。三种触发方式对每一种都有效，右 ⌥、右 ⌘ 不再只能按住。修饰键单独按住 0.3 秒才算按下（Fn 仍是 45 毫秒），按下时间记在键按下的那一刻，智能模式的 0.35 秒按实际按住时间算；另一侧的同名键、其他修饰键、按键或点击都算组合键，不开始听写。Caps Lock 开着或按住时切换都不算组合，存下的 Caps Lock 快捷键也不会注册 | core · HotKeyManagerTests.verifySideSpecificModifiers、verifyEveryTriggerMode、verifyOwnership、verifyStandaloneKeys，ProviderTests.verifyRightModifiers |
| `V2-W11-2` | 性质 | ⌫ 和其他打字键不能单独录成快捷键：字母、数字、`、空格、↩、小键盘 Enter、⌫、⇥、Caps Lock、F1–F12 单独按下时拒绝并说明原因，录制继续；含 Esc 的组合、⌘ 和 ⌃ 的常用组合（⌘C、⌘V、⌘Tab、⌘空格、⌘, 、⌃Tab、⌥Tab、⌥F4 等）和超过 3 个键也拒绝，只拒绝完全相同的组合（⌘⇧C 可以）。录制时按 Esc 仍是取消。拒绝只管录制：已保存或导入的设置（例如旧版本的 F5、⌃⌥⇧⌘D）照常保留 | core · HotKeyManagerTests.verifyCapture、verifyRefusals，CoreTests.verifyShortcutSettings |
| `V2-W11-3` | 性质 | Fn+键只在 Fn 按住时注册那个键，Fn 松开就还给打字，单按 J 照常打出 j。Fn 已确认按下（45 毫秒）后再按 J，Fn 自己的听写先取消、再开始 Fn+J；45 毫秒内按 J，Fn 不会按下；Fn 先松开时，仍按着的 Fn+J 随之结束 | core · HotKeyManagerTests.verifyFnKeys、verifyFnKeyRegistration |
| `V2-W11-4` | 性质 | 鼠标中键和侧键只观察、不拦截，原来的功能照常。按下时修饰键必须完全一致，松开不看修饰键；漏掉松开时，0.35 秒后再按可恢复。按住某个修饰键快捷键时用鼠标快捷键，修饰键那一个取消 | core · HotKeyManagerTests.verifyMouseButtons |
| `V2-W11-5` | 性质 | 任意快捷键都不需要新权限：全局监听只看修饰键和鼠标键，从不监听其他应用的按键；应用和输入法源码里没有辅助功能、输入监控、事件监听（event tap）、HID 或发送事件的调用 | core · HotKeyManagerTests（全局监听的事件类型断言），test-core.sh 源码检查 |
| `V2-W11-6` | 性质 | 快捷键卡片最多一行提醒，按顺序取第一条：已被占用（写在说明文字里）、系统快捷键、单按会失去原功能的键、单按 ⇧ 切换中/英（输入法里这一侧的 Shift 设为不切换时不提醒）、🌐 键、鼠标键原功能照常。F13–F20、修饰键组合和 Fn+键不提醒 | core · UIProperties.shortcutWarnings |
| `V2-W11-7` | 性质 | 设置文件兼容：旧版的 ⌃⌥D、Fn、右 ⌥、右 ⌘ 和多个快捷键照常载入。新字段（fn、modifierKeys、mouseButton）可选，每项仍写 keyCode 和 carbonModifiers，鼠标键的 keyCode 不是任何键，旧版本会跳过它；未知或残缺的一项只丢弃这一项。输入法菜单的「听写」项用同样的名字 | core · CoreTests.verifyShortcutSettings，controller · checkMenu |
| `V2-W13-1` | 性质 | 2.0.1 去掉听写开启时菜单栏里的波形图标和它的菜单。听写仍让小飞鼠留在后台、随登录启动，关闭听写且没有窗口时退出；打开设置窗口后可用 ⌘Q 或“小飞鼠 › 退出小飞鼠”退出。听写页的一次性提示和“登录时启动”一行都不再提菜单栏图标（通用页的说明后来整行删除，见 `V2-W16-2`），不能随登录启动时这条提示不出现 | core · test-core.sh 源码检查（应用不建菜单栏项）、UIProperties.dictationStatus，lifecycle · ResidencyChecks |
| `V2-W13-2` | 性质 | 输入法自己的「中/英」菜单栏项默认开启，只在左 Shift、右 Shift 或 Caps Lock 至少一个切换中英文时显示。按 librime 的读法取部署后的配置：方案自己有 `ascii_composer/switch_key` 时用方案的，否则用 default.yaml 的；设为 noop、未知值或没写都不算切换。每次部署后重新读取，外观设置保存后重新判断；测试从不在本机菜单栏放这一项 | controller · checkModeItem、checkStartup |
| `V2-W13-3` | 性质 | 新装时「菜单栏显示中/英」和「切换中英文时显示提示」都开启，从旧主题导入外观时没写 `status_icon` 也按开启。“外观 › 提示”的这一行显示实际状态：三个键都不切换时关闭、不可点，下面一行写「Shift 和 Caps Lock 都不切换中英文」。应用和输入法用同一条规则，对“输入”页每种按键设置都与「Shift 切换中英文」「Caps Lock 切换中英文」两个开关一致 | core · UIProperties.modeItem |
| `V2-W15-1` | 性质 | 显示器变化之后（接着外接显示器时合上 MacBook、拔插显示器），在全屏的 T3 Code 等应用里按听写快捷键，录音、识别和填入照常，浮窗却不出现。浮窗一直复用启动时建好的同一个窗口，显示器或空间变化后它可能在已有的全屏空间里失去位置，之后再显示也不上屏。现在浮窗每次出现都用新建的窗口：显示期间的录音、整理、结果和失败卡片，以及结果还在时开始的新录音都沿用它，收起后关闭并释放。外观和点击是否穿过照旧带到新窗口，窗口设置、收起与自动消失的计时和动画不变 | core · UIProperties.hudWindows、hudEvents、deliveredPill |
| `V2-W16-1` | 性质 | 选了云端识别引擎或 AI 整理服务，却不知道去哪里拿密钥，页面上也没有指引。现在每个需要密钥的云端服务，“密钥”一行标题下方都有强调色的“获取密钥”（Get API Key），点按后在默认浏览器打开该服务创建密钥的页面。地址和账单页一起写在服务目录里，同一服务商在识别和整理中指向同一页。豆包的 App Key 与 Access Key、自定义服务、本机引擎、Ollama、Apple 智能、豆包内置和 ChatGPT 登录都没有这个链接。链接一直显示，换密钥时也能用；在最小窗口宽度下，中文和英文都排在一行，不压住输入框 | core · ProviderTests.verifyCatalog（需要密钥的云端服务都有 https 密钥页，其余都没有；同一服务商同一页），UIProperties.keyLinks（逐个服务读识别和 AI 整理两段的无障碍树，只有需要密钥的行有一个链接，地址与目录一致；中英文、浅深色下链接为强调色，位于标题下方一行内，不越过输入框，最小宽度与最宽时行高相同） |
| `V2-W16-2` | 性质 | 通用页的“后台运行”一行只是说明（2.0.0 还写着“菜单栏显示图标”），看起来能点，点了却没有反应。现在删除这一行。登录项等待批准时，听写页的一次性提示和“听写 › 高级 › 登录时启动”仍提供“打开登录项”。听写开启时留在后台、随登录启动，关闭听写且没有窗口时退出，这些行为不变 | core · UIProperties.languageSwitch（通用页中英文都不再出现这一行），lifecycle · ResidencyChecks（何时留在后台） |
| `V2-W19-1` | 性质 | 引擎菜单里有「阿里云百炼」和「百炼 Qwen3-ASR」两项，各有一行密钥和一个地址（默认地址下两行其实读同一个钥匙串项，改了地址就各存各的），实时通道还提示去选另一项。现在只有一项「阿里云百炼」：「识别」卡片上一个「模型」（paraformer-realtime-v2、fun-asr-realtime、qwen3-asr-flash）和一个「密钥」，用量行按所选模型计价（2026-12-22 中国内地列表价每秒 ¥0.00024、¥0.00033、¥0.00022），「高级」不再有模型选项。前两个模型经实时 WebSocket 边说边出字；qwen3-asr-flash 在说完后经兼容接口上传，「光标处实时显示」随之不可用。两种连接读同一个密钥，跟随「高级 › 服务地址」这一个地址：qwen3-asr-flash 发往同一主机和端口的 compatible-mode 路径，换成国际站地址时一起换区，代理的路径前缀保留；脚注都写「音频会发送到阿里云百炼（dashscope.aliyuncs.com）」。2.0.0 存下的百炼 Qwen3-ASR 设置照常读成阿里云百炼 qwen3-asr-flash，听写保持开启，旧密钥照用；旧的菜单编号不再选中任何引擎，旧用量不计价，都不会崩溃 | core · ProviderTests.verifyDashScope（三个模型各自的连接、会话类型、读到的密钥、价格、脚注和名称；国际站、代理前缀、局域网和无效地址下两种连接的地址与密钥；本地替身服务上同一地址和密钥跑通两种连接；2.0.0 的设置与旧编号），verifyCatalog（按模型计价），UIProperties.keyLinks（逐个模型读「识别」卡片的模型、说明、价格、获取密钥和脚注，「高级」只有服务地址），UIProperties.endpoints（服务地址的编辑对两种连接都有效） |
| `V2-W18-2` | 性质 | 错误和状态文字用的是 Rime 的叫法：“万象拼音方案”“切换拼音方案”“请先切换至其他拼音方案”“请先检查自定义的方案列表”，下载失败时显示“操作失败：下载失败（403）”“文件长度或 SHA-256 校验失败”这类原文。现在一律用设置里的叫法：词库、万象拼音、长句增强、切换词库，“通用 › 更新”的名字和所有提示共用一份。下载或下载前的查询失败（断网以外的网络错误、服务器错误、文件不完整）都说“没能下载…，可能是网络问题，请稍后再试”，断网时说联网后再试，检查更新失败也提网络；小飞鼠自己的整句提示不再加“操作失败：” | core · UIProperties.renderedControls（failureMessage、CloudUpdateKind.title）、test-core.sh 源码检查 |
| `V2-W18-3` | 性质 | 向导最后一步“试一试”只用来打字，2.0.0 却在下面放了“在多台 Mac 上同步？设置同步…”卡片，刚装好就问多台 Mac。2.0.1 去掉这张卡片，同步只在“通用 › 同步与备份 › 同步”里开启，向导里不再出现同步 | core · test-core.sh 源码检查（OnboardingView 不用同步行） |
| `V2-W18-4` | 性质 | 长句增强有两处移除、两个英文名：“输入 › 高级”的开关关掉时移除（Better Long Sentences），“通用 › 更新 › 管理组件”又列出它可卸载（Long Sentence Boost），错误和更新列表还叫它“万象语法模型”。现在只在打开它的“输入 › 高级”里关掉移除，和本机听写模型在自己那一行下载、删除一样；管理组件只列没在用的词库，卸载万象时提示长句增强一起移除。中文一律叫长句增强，英文一律叫 Long Sentence Boost | core · UIProperties.updateList（GeneralPage.unusedSchemes、uninstallMessage）、test-core.sh 源码检查 |
| `V2-W18-5` | 性质 | “输入 › 高级 › 万象”的联想建议写的是 librime 的 `translator/contextual_suggestions`，按前面上屏的字用长句增强的数据给候选调序。没装长句增强时小飞鼠写 `grammar/language: null`，librime 对每个候选都只加同一个惩罚分，开关没有作用。现在没装长句增强时这一行关着、不能打开，下面写“需要先打开长句增强”，并排在长句增强下面；保存的选择不变，装好后照旧生效 | core · UIProperties.updateList（InputMethodPage.suggestionsReason） |
| `V2-W18-6` | 性质 | “输入”页和同步设置里叫“模糊音”，别的输入法和英文界面（Fuzzy Pinyin）都叫模糊拼音。中文改叫模糊拼音：“输入”页那一行、同步里各项的名字（如“万象 · 模糊拼音 z”）、README 和文档都一样 | core · ProfilePreferencesTests.globals、test-core.sh 源码检查 |
| `V2-W18-7` | 性质 | 2.0.1 新增“全角字符”开关，在“中文时使用英文标点”下面，默认关闭，恢复默认关闭。它写 librime 的 full_shape：万象 `switches/@2/reset`、雾凇 `@4`、内置拼音 `@1`，三个词库各记一份，向导保留它的改动，不跟着同步（1.x 不认识新键）。真实 librime 里中文时：全角开时数字和回车上屏的字母变成全角（１２３、ａ）；没开英文标点时 `,.` 仍是“，。”；两项都开时英文标点也是全角的“，．”；英文时也打成全角（１ ａ ， ．） | core · Properties.pinyinPreferences、SetupProperties.defaultsAndReset、CoreTests.verifyTypingGuide、ProfilePreferencesTests.schemes，schemes · shape.c |
| `V2-203-GUIDE` | 性质 | 向导最后一步“试一试”让人在输入框里打字，却没帮人把语音输入设置好；第一步在小飞鼠还没出现在输入法菜单里时就说已启用。2.0.3 的第一步画出右上角的输入法菜单并选中小飞鼠，macOS 只留着旧记录时不说“已在输入法菜单里”，而是请人先移除（见 V2-203-2），不提重启或注销。第二步万象随应用附带，只显示“正在设置”或“使用中”，不显示下载；雾凇照旧显示下载进度和重试。第三步“语音输入”取代“试一试”：画出要按的快捷键，主按钮先是“打开语音输入”，点了才打开并请求麦克风，之后变成“完成”。下面一次只说一件事：还缺什么和解决它的按钮，或者“准备好了，按住…说话”；打开语音后多一步“选择识别方式”：Qwen 本机模型（Intel 不显示）、Apple 本机听写和云端识别各写一句区别，云端用菜单选服务、当场填密钥并写明音频发到哪里。只有按钮写着“下载并完成”时才下载。右上角“不用语音”一键跳过。旧版停在第 3 步的向导恢复到这一页 | core · UIProperties.routes（GuideEnableState 的 listed、旧编号 2 恢复到语音输入）、UIProperties.guideLines（万象不显示下载、麦克风、引擎、最下面一行）、test-core.sh 源码检查（向导没有输入框，不提重启、注销） |
| `V2-203-1` | 复现 | 刚装好时万象还在后台下载，内置的小词库连“机械迷城”都打不出。万象装好后也没有这个词，它只在雾凇里。2.0.3 把万象和它缺的 148,099 个雾凇长词放进应用，输入法第一次启动前就装好并编译完。2.0.2 上已装的万象在启动时补上这些词 | schemes · 首次启动（机械迷城、小飞鼠、你好排第一，启动后没有要编译的），core · SetupProperties.systemApproval（词库先于启用） |
| `V2-203-2` | 复现（真机） | macOS 27 上删掉小飞鼠再装，系统仍记着“已启用”，不弹确认，也不更新输入法菜单：能打字，右上角却没有小飞鼠。应用改不了这条记录，系统设置里的“−”可以。现在新装时若 macOS 已把它当作启用，向导和“输入”页请人先点“−”，看到移除后自动请求启用。记录一直留到真正请求启用为止，中途退出也不会误报“已在菜单里”。向导的“菜单里没有？”可手动走同一流程 | core · SetupProperties.leftoverRecord、UIProperties.routes、pinyinAvailability |
| `V2-203-3` | 复现（真机） | macOS 已启用小飞鼠时，向导不把它设为当前输入法，装完打出来是英文。现在只要在向导或“输入”页启用，不论系统是否早已启用，都选中小飞鼠一次 | core · SetupProperties.systemApproval（selections） |
| `V2-203-4` | 复现（真机） | 向导开着时 ⌘Q 和“退出小飞鼠”都没反应：向导是一张附在窗口上的面板，macOS 默认不退出这样的应用。现在向导的窗口允许退出，下次打开回到原来那一步 | core · UIProperties.guideAllowsQuit |
| `V2-203-5` | 性质 | 听写的默认快捷键是 ⌃⌥D，听写应用通常默认用 Fn。2.0.3 起新装默认 Fn，“恢复默认”也是 Fn，输入法菜单读不到设置时同样写 Fn。已经保存的快捷键（包括 ⌃⌥D）不变。系统也在用 🌐 键时，向导在语音准备好之后用小字提示并打开键盘设置 | core · CoreTests.verifyShortcutSettings、verifyRestoreDefault、UIProperties（GuideVoice.lines） |

## 后续改动的回归点

| 改动 | 检查 | 仍需验收 |
| --- | --- | --- |
| `75c4829`、`95976fc`、`f7bb31e` 词典和方案 | `Properties.dictionaries`、`schemes`、`schemeRemoval`、`wanxiangReceipt` 检查导入幂等、切换往返、卸载保留自定义文件。`dictionary` 检查删除示例词后重启 | 任意用户 YAML 及不同云盘行为 |
| `7cbc25f`、`fc4bec5` 引导和隐私 | `UIProperties.routes` 遍历前进、返回、跳过，`ProviderTests.verifyDestinations` 核对文本去向 | 授权弹窗和翻译排版 |
| `9ce86ed`、`c4985d7` 未上屏拼音与听写争用 | `checkDictationKeyboard`、`checkLateSequences` 检查旧代理、输入键和维护回调不能覆盖新组合 | 真实客户端的 XPC 顺序 |
| `ca7645b`、`c82699c`、`73345dd` 外观、定位和备份 | `checkGlassSurface`、`checkInlineAnchors`、`appearanceFormats`、`appearanceReset` 检查玻璃、换色、换行、备份与重置 | 系统合成折射和实际浏览器地址栏 |
| `fdea5fb`、`35338f2`、`b68731b` 长句与首次卡顿 | `checkSentence`、`continuous-input` 比较逐键输入、回退、一次提交与诊断开关两侧结果。`checkWanxiangReadAhead` 检查预读边界 | 第 17 键等计时随缓存、负载及温度变化 |
| `17d0ea6` 更新列表 | `UIProperties.updateList`、`updateGates` 对照可用组件组合、进行中任务和禁用状态 | 线上升级及真实服务错误 |
| `b68731b` 图标、预览与诊断 | `InputIconInstallerTests`、`verifyDictationPreview`、`DiagnosticsTests` 检查图标包、最新预览接续和授权失效 | 重启后的系统图标缓存、实际通知投递、外网接收 |
| 本地模型升级后占用空间但列表显示未安装 | `local-asr` 的 `checkUpgrade` 组合旧标记、缺失或损坏的权重与运行环境。保留已下载文件的可见性，未就绪模型不能参与识别 | 实际大模型加载与音频识别 |
| 复用外观文件路径，内容、大小或文件类型变化 | `core` 中的 `Properties.snapshots` 交叉验证 72 组变更与 32 组编译默认值与显式覆盖组合 | 不涵盖跨文件的同时修改 |
| 多次等待同一个流式听写结果 | `ProviderTests` 与 `AudioLifecycleTests.streaming` 检查两家服务的并发收尾、退出、超时与迟到回复 | 本地模拟服务，真实服务网络时序仍需实测 |
| 更新详情的箭头与操作方向相反 | `UIProperties.updateList`、`renderedControls` 检查中英文、更新组合及展开收起后的符号 | 系统字体和缩放 |
| 取消下载后其他可用模型变成需要修复 | `checkUpgrade` 在已取消的任务中扫描旧版标记和可用模型，核对路径与可用性 | 真实推理 |
| 修复或删除时遇到与模型文件同名的目录 | `checkInstallIsolation`、`checkUpgrade` 在下载中插入目录，并测试权重、标记和说明文件的同名目录及链接 | 外部进程并发修改文件系统 |
| 预览中听写比拼音晚结束 | `verifyDictationPreview` 检查十个拼音阶段、完整听写序列、同步完成、尾帧停留 15 秒、重播及减少动态效果时的终帧 | 实际屏幕刷新时间 |
| Safari 输入框空白却报告已送达 | `checkIntegrated` 覆盖 130 组 WebKit 终稿组合及 6 组不可写状态与恢复，`WebEditorTests` 在离屏网页核实五种编辑结果，包括光标位置未变的等长替换，`unconfirmedInsertion` 验证草稿与剪贴板 | 真实 Safari 和 ChatGPT 的编辑器行为 |
| Safari 撤掉已显示的草稿后，听写写到其他位置 | `checkIntegrated` 交叉验证组字失效、移动、替换及外部组字，禁止继续改动旧目标。无组字时验证光标相对索引 | 同网页多个编辑器共用一个代理时须实测 |
| 从其他输入法开始听写，编辑器报告成功但实际未见文字 | `switchedTranscript` 交叉测试 6 种起始来源、切换时机、成功浮窗与失败拷贝开关。只在点按时复制完整终稿，失败草稿独立保留 | [终稿浮窗](INVARIANTS.md#听写终稿浮窗) |
| 两次终稿同宽时第二条点不动，复制后也无法再点 | `UIProperties.deliveredPill` 用真实窗口内的鼠标事件覆盖整行、长句、换行、表情、拒写、重试、复点、到期与下一次录音 | 多屏间的指针移动需实测 |
| 查询旧客户的选区或光标时，新的输入连接被旧结果覆盖 | `CaretEvent` 交叉检查 64 组重入激活时序。有效客户只写一次，切源、撤销、跨应用、系统面板和安全输入不写入 | 系统是否交付新连接仍取决于宿主 |
| Safari 的首条组字或同长修正尚未返回就收到终稿，造成漏填或误清空 | `PreviewRace` 验证 48 组抢占、断线、撤销、安全输入、组字移动与过期次序 | 同一代理内无任何焦点信号的等长替换无法单靠范围区分 |
| 更新时同一路径仍读到旧包版本，已启用的旧面板可能继续接收文字 | 2.0 已删除听写面板，输入法不再监听面板套接字 | 不适用 |
| ABC 下听写面板重试误绑定第二个编辑器，等长旧草稿被判定为新预览 | 2.0 已删除听写面板 | 不适用 |
| ABC 下网页已清空，面板仍报告正在组字，之后连续两轮无法写入 | 2.0 已删除听写面板 | 不适用 |
| 预览后切换应用或键盘，输入框已保留半句，浮窗仍允许重新填入整句 | `workspaceWithDraft`、`imk-bridge` 检查首次预览中断、切走再返回、回执丢失和安全输入。可能残留时保留手动拷贝，禁用重填和自动复制 | 失焦时网页怎样处理未完成的组字 |
| 听写已取消，排队中的面板仍写入文字 | 2.0 已删除听写面板。`imk-bridge` 的 `cancel` 仍检查取消待处理提交后零写入 | 编辑器已执行的修改不能由取消操作撤销 |
| 从 ABC 连续听写时，第二句及手动重试均未填入 | `checkIntegrated` 对照持续连接、撤销、迟到激活及重试。断开时保留草稿，恢复连接后只插入一次 | 真实切换没有激活事件时，自动填入仍可能失败。按 [Safari 验收步骤](INVARIANTS.md#safari-富文本听写) 核对实际新增内容 |
| 录音启动或自动重试期间弹出文件面板或 Spotlight | `PanelArrival` 检查 84 组次序，拒绝新弹出的面板和已被复用的客户端 | 真实系统面板的激活顺序 |
| 手动重试时进入安全输入或丢失回执 | `manualRetry` 覆盖 7 种顺序，检查隐藏原文、历史结果与迟到回执隔离 | 宿主触发安全输入的时机 |
| 旧浮窗按钮影响新草稿，复制失败仍提示成功 | `failedInsertion`、`UIProperties` 检查草稿身份、延迟关闭、复制失败和整行复制 | 窗口层级和剪贴板被其他应用改写 |
| 麦克风启动阻塞或设备中途断开 | `audio-devices` 检查响应、单次探测、取消和恢复。`interruptedDrafts` 核对未完成的文字及存储偏好变更 | 真实麦克风驱动、蓝牙和识别服务 |
| 听写期间切应用、手动切换输入源或回执丢失 | `workspaceRoundTrip`、`checkIntegrated`、`commitOwnership` 验证切走再切回、强制标记、延迟恢复与迟到终稿。`DictationPerformance` 限制逐帧查询次数 | 跨进程时延与系统通知顺序 |
| 设备重配失败后再次停止录音，同一监听被移除两次 | `audio-devices` 检查监听安装、重配失败、再次停止和恢复 | 蓝牙设备和驱动的真实回调 |
| 取消拼音下载后显示迟到的断网提示，相同提示连续触发时过早消失 | `UIProperties.silentUpdates` 和 `UIProperties.run` 检查取消、重新开始以及提示的归属 | 网络断开与恢复，连续点击同一操作 |
| 自定义同步目录带引号时两个进程解析结果不同，重新启用后可能新增设备 ID | `SyncTests.configuration` 检查读写往返、重复键、注释、换行和幂等，`CoreTests.verifyDataSafety` 检查已有配置 | 真实 iCloud 传播及多设备同步 |
| 安装报错未随语言切换，英文卡片高度不一、浮窗位置标签被截断 | `SetupProperties.systemApproval` 和 `UIProperties.choiceLayout` 检查语言切换及长短说明的同排布局 | [中英、深浅色窄窗口复核](INVARIANTS.md#重复操作与迟到回调) |
| V2-T4-1 设置文件里一项值损坏就整份作废，听写与整理服务被换掉 | `ProviderTests.verifyDestinations` 检查坏值只重置该项、其余保留；识别或整理服务读不出时分别关闭听写或改为原文，不改用任何云端服务 | — |
| V2-T4-2 改用本地识别（设置页、向导或导入备份）会悄悄关掉已选的云端 AI 整理 | `ProviderTests.verifyChoicesStayPut` 检查设置页与向导保留整理模式和服务；`CoreTests.verifyBackup` 检查导入后保留整理选择、听写保持关闭；`Properties` 检查向导各组合 | — |
| V2-T4-3 换掉豆包识别后，豆包内置整理被悄悄换成别的服务并关闭 | `ProviderTests.verifyChoicesStayPut` 与 `verifyDestinations` 检查选择保留、不启用豆包内置处理，整理时保留原文并说明原因 | — |
| V2-T4-4 换整理服务或 OpenAI 兼容预设再换回，自定义地址被清空 | `ProviderTests.verifyChoicesStayPut` 检查每个服务各自记住地址和模型，`UIProperties` 检查切换时丢弃未保存的旧地址 | — |
| V2-T4-5 离开「语音识别」页后从本地切回云端，总是落到豆包语音 | `ProviderTests.verifyChoicesStayPut` 检查上一个云端服务写入设置并在重新读取后保留 | — |
| V2-T4-6 经 OpenRouter 或自定义服务使用 o 系列、GPT-5 模型整理时仍发送温度，请求被拒 | `ProviderTests.verifyAuditFixes` 检查各服务的推理模型不带温度、其他模型带上固定的 0.2，旧版本保存的温度不再生效 | 真实 OpenRouter 与自定义服务 |
| V2-T4-7 局域网里的 Ollama 或自建服务只能用 http，地址被拒绝 | `ProviderTests.verifyAuditFixes` 检查私有地址和 .local 可用 http/ws，不经代理，且显示为另一台设备而非本机；公网 http 仍被拒绝 | [局域网服务与本地网络权限](INVARIANTS.md#语音服务与本地模型) |
| V2-T4-8 整段上传遇到连接中断或网关繁忙就直接失败 | `ProviderTests.verifyAuditFixes` 用本机测试服务检查断开一次、503 一次各重试一次成功，401 不重试 | — |
| V2-T4-9 豆包最终结果为空文本时丢掉已识别的内容 | `ProviderTests.verifyAuditFixes` 检查空的最终结果保留最后一次识别文字和音频时长 | 真实豆包二遍识别 |
| V2-T4-10 本机 Whisper 不知道说话语言，短句可能识别成别的语言 | 已撤回：告诉 Whisper 的语言总是中文，英文也被识别成中文。见 `V2-W3F-1` | — |
| V2-T4-11 新用户没走引导就开听写，落在需要密钥的豆包上，侧栏却显示「听写已就绪」 | `core` 的 `ProviderTests.verifyReadiness` 检查新设置默认用本机引擎、侧栏和首页按 `DictationReadiness` 显示缺密钥、缺登录、需下载和下载进度，模型下载完成前由 Apple 本地听写接手 | 真机侧栏随保存密钥、下载进度即时更新（见 `INVARIANTS.md#语音服务与本地模型`） |
| V2-T4-12 本机模型下载中途断网就整体失败、要从头重下，下载超过一小时也会被强行中止 | `local-asr` 的 `LocalModelProperties.checkDownloads` 用本机测试服务器断开连接，检查从已下载的位置续传、服务器不支持续传时整段重下、连不上时立即报错，失败或完成后不留 `.part` 文件 | 真实网络下断开 Wi-Fi、合盖睡眠后继续下载；限速网络下下载超过一小时不中止 |
| V2-T4-13 连不上 Hugging Face 时无法下载本机模型 | 同一测试检查 Hugging Face 连不上或过慢时改从 ModelScope 下载并沿用到其余文件，两处都失败时提示两个来源并清理暂存 | ModelScope 是否提供同样的文件（哈希不符会拒绝安装） |
| V2-T4-14 下载或配置途中退出，暂存文件一直占用空间 | 同一测试检查下次启动时只删除以运行编号命名的暂存文件夹，其他文件夹保留 | — |
| V2-L-1 从 1.x 升级、从没开过听写也没存豆包密钥的用户，升级后仍停在 1.x 默认的豆包上，一开听写就要密钥 | `core` 的 `ProviderTests.verifyReadiness` 检查 1.x 设置只在听写未开且没有豆包密钥时改用本机引擎，只做一次，之后再选豆包不会被改回；导入 1.x 备份时按备份自己的听写开关判断 | 从 1.4.1 真机升级后查看识别引擎 |
| `V2-T1-1` 候选栏显示时，数字、`-`、`=`、`+` 先被候选栏处理，雾凇 `v1` 符号、万象 `V` 算式、`R` 金额、`U` 编码和 `/` 符号打不出来，大写英文后的 `+` 也被吞掉 | `checkRimeOwnedKeys` 在探针方案中用识别模式检查数字归 Rime。`continuous-input` 在两种万象和雾凇的真实方案中输入 `V1+2=`、`R123`、`U4e00`、`/1`、`v1` 后按 3、`C++`，核对原始输入和上屏结果。纯拼音中 `=`、`-` 仍逐行移动 | 用户自写方案中的其他识别模式 |
| `V2-T1-2` 小键盘数字不按可见行选词：万象把它接在拼音后面，雾凇按 Rime 的整页选词，行移动后上屏的词与高亮不一致 | `checkRimeOwnedKeys` 和 `continuous-input` 检查超出可见行的小键盘数字不提交，`=` 移到下一行后小键盘 2 提交高亮行的第 2 个词 | 实体小键盘和不同键盘布局 |
| `V2-T1-3` 新装默认强调色改为跟随系统。已保存的选择保持不变；没有写强调色的旧文件和旧自定义色块缺少色值时，继续显示原来的蓝色 | `appearance` 的 `checkPreferences` 检查无文件时跟随系统、缺少强调色的文件读成蓝色。`core` 的 `appearanceFormats` 检查旧八字段文件读成蓝色，每种强调色保存后原样读回 | 升级后已有用户的候选栏颜色不变 |
| `V2-T1-4` 中英切换提示开启时，激活输入法、切换应用和应用规则都会弹出「中」或「英」，与系统在光标旁的输入源提示同时出现。现改为默认开启，只在按 Shift、Caps Lock 或明确请求切换且模式确实改变时显示；系统的大写锁定提示开启时，Caps Lock 交给系统提示 | `controller` 的 `checkAppLanguage` 经真实 Rime 通知检查激活、切换应用和应用规则不出提示，Shift 切换显示「中」或「英」。`checkModeSwitches` 检查 Caps Lock 与系统提示设置一致，重复请求同一模式不提示。`PanelProperties.checkStatus` 检查切换以外的报告被丢弃 | 真机上系统大写锁定提示与本提示不同时出现 |
| `V2-L-2` 按 Shift 切到英文时，提示和菜单栏的中/英随词库变：万象显示「英」，雾凇和内置拼音显示「Ａ」。现在输入法自己给出「中」「英」，三个词库一致；其他开关的提示仍用词库自己的字 | `controller` 的 `checkAppLanguage` 让探针方案用内置拼音的标签（中文/西文，缩写 中/Ａ），检查 Shift 切换后提示和菜单栏的中/英仍是「中」「英」 | 真机分别用万象、雾凇和内置拼音按 Shift，提示都是「中」「英」 |
| `V2-L-3` 本机的 Qwen3-ASR 0.6B 从来加载不了：下载完成后每次听写都失败，提示「Failed to load local model: Missing 96 parameters」。固定的 qwen3-asr-mlx 0.1.0 只在 config.json 最外层找模型尺寸，找不到就按 1.7B 的尺寸搭建，而这些模型把尺寸写在 `thinker_config` 里。2.1 起固定的 0.3.0 自己到 `thinker_config` 里读尺寸，worker 照旧用它的 `ModelConfig.from_pretrained` | `local-asr` 的 `WorkerProperties.py` 用量化模型的配置（0.6B 的尺寸）和按 0.3.0 读法的配置替身，检查加载时用的是模型自己的尺寸 | 2026-12-22 在 M4 上用真实的 0.6B 和 1.7B 模型各识别一句中英混合的话，结果正确；真机应用里仍需选 0.6B 听写一次 |
| `V2-L-4` 用本机的 Qwen3-ASR 听写，说得越久标点越少，几百字连成一片；重复出现的词还会变成同音字，如「候选」写成「后选」、「万象」写成「万向」。固定的 qwen3-asr-mlx 默认压低最近 100 个词再次出现的机会（`repetition_penalty` 1.2），标点和重复的词也跟着被压低。现在关掉它。没有它时模型偶尔会把同一句写个不停，这时才用默认值再识别一次 | `local-asr` 的 `WorkerProperties.py` 让替身默认带惩罚：平常的识别不带，结果陷入循环时换成带惩罚的那次 | 2026-12-22 在 M4 上用真实的 1.7B 核对六段共 15 分钟的合成语音，按 30 秒切段：对上的标点从 70% 升到 92%，错字从 2.8% 降到 2.3%；安静、噪声和真正重复的话没有变成不停重复 |
| `V2-L-5` 「报告问题」的预览里展开「完整内容」，窗口高度不变，标题和「取消」「发送报告」被裁掉。窗口原来按打开时的大小固定，现在随内容变高 | `core` 的 `UIProperties.diagnosticFeedback` 在屏幕外打开真实的面板，填写、预览、出错三步都核对窗口和内容一样高 | 真机预览一份报告，展开「完整内容」，标题和按钮都在 |
| `V2-L-6` 连续听写时一直没人说话，30 秒后自动停止，浮窗却显示「听写未完成」，像是出了错。现在只写「30 秒没有声音，已停止」，几秒后消失；录满时长仍没有文字才算失败 | `core` 的 `AudioLifecycleTests.recordingTimers` 用环境噪声和空的识别结果，分别走安静停止和录满停止 | 真机连续听写时保持安静 30 秒 |
| `V2-T1-5` 系统开启减少动态效果时，候选栏展开后逐行移动仍上下滑动，选中块也滑到新位置 | `PanelProperties.checkReducedMotion` 在允许动态效果时确认行会滑动，开启减少动态效果后同样的移动不再添加滑动动画 | 真机开启减少动态效果后的展开与翻行 |
| `V2-W3F-1` 本机 Whisper 总被告知说的是中文（取自只在选 Apple 引擎时才显示的语言），说英文也识别成中文 | `local-asr` 的 `WorkerProperties.py` 检查请求里写了语言时 Whisper 也不收到语言、由它自己判断，`test-local-asr.swift` 检查发给本机模型的请求只有音频和个人词。取代 `V2-T4-10` | 真实 Whisper 模型分别说英文、中文和中英混说 |
| `V2-W3F-2` 选 Apple 引擎且缺语言包时，开关下的状态行写成「需下载模型（约 1.7 GB）」，报的是本机模型的大小 | `core` 的 `UIProperties.dictationStatus` 检查缺语言包时显示「需要语言包」，缺本机模型时仍显示模型加运行环境的大小，且状态行不重复按钮上的动词、与侧栏的说法不同 | — |
| `V2-W3F-3` 改「空闲释放内存」后，已加载的本机模型仍按旧时间释放，改成「永不」也照样到点释放，要等下一次听写才用上新设置。2.0.1 删除这项设置，本机模型固定在空闲 5 分钟后释放 | `local-asr` 的 `LocalModelProperties.checkIdleTime` 用测试脚本加载模型，检查释放时间固定为 5 分钟、每次听写重新计时、到点释放模型并保留模型文件 | 真机空闲 5 分钟后模型进程退出 |
| `V2-W3F-4` 万象词库每晚发布，用万象的人几乎每天都看到侧栏「通用」上的更新圆点 | `core` 的 `UIProperties.updateList` 检查每种更新组合下，只有小飞鼠新版本才显示圆点，万象词库、万象拼音和长句增强的更新只列在「通用 › 更新」中 | — |
| `V2-W3F-5` 引擎菜单和听写页写「Apple 本机听写」「本机模型」，听写记录、浮窗和本机模型的提示却写「Apple 本地听写」「本地模型」 | `core` 的 `ProviderTests.verifyCatalog` 检查中英文下听写记录和浮窗里的 Apple 引擎名与引擎菜单一致 | 真机本机模型加载、超时和出错时的提示用词 |
| `V2-W3F-6` 卸载只认两个固定位置的 Squirrel.app：改了名的鼠须管不算共用输入文件夹，卸载不询问就把整个文件夹连同鼠须管的设置和学习记录移到废纸篓；名叫 Squirrel.app 的其他应用反倒算 | `lifecycle` 的 `UninstallChecks` 用测试文件夹代替 /Library，检查按套件标识找到改名的鼠须管（用户和系统的输入法文件夹都找），同名的其他应用不算 | 真机装有改名的鼠须管时，卸载界面询问如何处理输入设置和词库 |
| `V2-W3F-7` 导入带设置的备份后，个人词条换成了备份里的，打字用的个人词典却还是旧词条，要等下次改词条才更新 | `core` 的 `CoreTests.verifyImportedWords` 导入只含设置的备份，检查个人词典换成备份里的词、旧词不再出现 | — |
| `V2-W3F-8` 用量估算每个服务只用一个价：Groq 的 whisper-large-v3 按 turbo 的价算，OpenAI 的 gpt-4o-transcribe 和价目表上已没有的 whisper-1 都按 mini 的价算 | `core` 的 `ProviderTests.verifyCatalog` 检查 Groq、OpenAI 按模型取价，价目表上没有的模型没有价，其他服务不变；`UIProperties.dictationStatus` 检查用量行按模型估算、没有价的模型只显示分钟；`Properties` 检查月度估算按模型 | 各服务价目表是否变动（2026-12-21 核对） |
| `V2-W7-1` 复现（0819fe8 失败），1.4.1 起的线上缺陷：个人词典里有词时（默认示例「小飞鼠」「Momonga」也算），本机 Qwen 每次识别都报「Qwen3ASR.transcribe() got an unexpected keyword argument 'context'」，不填入文字，也不写听写记录。固定版本 qwen3-asr-mlx 0.1.0 的 transcribe() 没有 context 参数。现在模型加载时检查一次：transcribe() 自己写明 context 参数才把个人词交给它，否则不传；Whisper 照旧把个人词作为 initial_prompt。2.1 起固定的 0.3.0 写明了 context，个人词才真正交给 Qwen，见 `V2.1-R1-1` | `local-asr` 的 `WorkerProperties.py` 用三种 Qwen3ASR 替身运行真实 worker：没有 context 参数（同 0.1.0）和只有 `**options` 时，带个人词的请求照常返回文字；写明 context 参数时收到个人词 | 真机下载本机 Qwen 模型，个人词典保留默认示例，麦克风选系统默认，分别说中英混合和纯中文，都能填入文字并写入听写记录 |
| `V2-W7-2` 复现（0819fe8 失败）：2.0 默认的「优先内建麦克风」在 MacBook Pro（M4 Pro）上让两种本机引擎都在识别前报「com.apple.coreaudio.avaudio error -10868」，改选「系统默认」后同一个内建麦克风却能录音。内建麦克风本来就是系统默认输入，仍被绑定到音频引擎；绑定后输入节点的输出格式可能还是绑定前的，与设备格式不符时引擎拒绝启动（-10868 即格式不支持）。现在目标已是系统默认输入时不绑定；需要绑定时（如默认输入是 AirPods 而优先内建）按所绑设备自己的格式录音；仍启动失败就改用一次系统默认输入，用原有的「改用某某」提示说明，不再循环。失败卡片写明设备名和错误码，设备 UID 和输入节点两侧的格式写进错误详情和系统日志 | `audio-devices` 的 `checkFallback` 检查目标是默认输入时不绑定；所绑设备与默认输入采样率不同时按设备格式启动；所绑设备启动失败时只改用一次系统默认并把它交给提示；两者都失败时只启动两次，错误写明设备、UID 和两侧格式；合盖时不改用合盖的内建麦克风。`checkSelectionOwnership` 改为默认输入不绑定，绑定失败只挡住需要绑定的设备 | 真机见 [本机听写的麦克风与 Qwen 个人词](INVARIANTS.md#本机听写的麦克风与-qwen-个人词) |
| `V2-RM7-1` 首次启用：系统的确认提示还开着，向导过 6 秒就改说「没看到系统提示？」并让人重试，像是已经失败。现在过 15 秒才加上「没看到提示？」和「重试」，在系统提示中点什么一直写着；「输入」页同样 | `lifecycle`、`core` 的 `SetupProperties` 检查等待、提醒和重试的状态；文案和时间由真机确认 | 真机见 [安装时只发起一次系统确认](INVARIANTS.md#安装时只发起一次系统确认) |
| `V2-RM8-1` 清空后在同一次登录里重装：输入法已经能打字，应用却一直说未启用，词库停在等待安装，在小飞鼠自己的窗口里也打不出小飞鼠，要退出重开才好。macOS 留着原来的启用状态，不弹确认，也不通知在组件缺席时启动的进程更新输入源目录。现在先问一个新进程，它读到已启用时，应用自己重新打开一次再继续 | `input-sources` 的 `testOutdated`、`testProbe`，`core` 的 `SetupProperties`，`instances` 的 `checkReopening` | 真机见 [安装时只发起一次系统确认](INVARIANTS.md#安装时只发起一次系统确认) |
| `V2-RM8-2` 系统设置已经开着时点“启用小飞鼠”或“重试”，只跳到“键盘”页，不弹确认，关掉系统设置再点才行。第一次没点“允许”的人，重试时也会这样。macOS 27 只在请求启动系统设置时弹确认。现在请求前先让它退出，不肯退出就结束它 | `input-sources` 的 `testSession`、`testOutdated`（先关再请求，已启用时不关，询问变慢不影响请求）和 `testClosing` | 真机见 [安装时只发起一次系统确认](INVARIANTS.md#安装时只发起一次系统确认) |
| `V2-RM8-3` 开发者版的打字记录：有的输入框激活时还报不出应用，到第一个按键才报得出。记录只在激活时取一次，这个输入框里的每一行 `app` 就都是空的；下一个输入框已经激活时才写下的听写改动，记成了下一个应用；激活时恢复中英文的那一行，记成了上一个应用。现在每次都向当前输入框取，报不出时用最前面的应用，听写改动用听写时的应用 | `controller` 的 `checkTypingRecord`（`app-names`、`app-dictation`、`app-mode`） | 真机见 [打字记录和输入法日志](INVARIANTS.md#打字记录和输入法日志) |
| `V2-W21-1` 开发者版：公开版整个听写过程不建任何开发者文件、文件夹或默认值，开关也不生效；开发者版留下的 recording.json 在公开版启动时删除 | `core` 的 `DeveloperArchiveTests.publicEditionWritesNothing` | 无 |
| `V2-W21-2` 开发者版：说明回答之前、选「先不保存」之后都不保存；同意后 recording.json 写成 `{"typing":true,"logs":true}`（0600），文件夹 0700，含 README.txt 和 .metadata_never_index；两个开关都关时删掉 recording.json | `core` 的 `DeveloperArchiveTests.noticeGatesSaving` | 真机见 [开发者版](INVARIANTS.md#开发者版) |
| `V2-W21-3` 开发者版：填入成功的听写留下 audio.wav（16 kHz、16 位、单声道，即识别引擎收到的内容）和 dictation.json（时间线、引擎、设置、结果），听写记录的条目与它同一个 id，事后操作补记进去 | `core` 的 `DeveloperArchiveTests.deliveredDictation` | 真机见 [开发者版](INVARIANTS.md#开发者版) |
| `V2-W21-4` 开发者版：识别失败和按 Esc 取消的听写也保存并标明；什么都没录到的按键只留一行日志 | `core` 的 `DeveloperArchiveTests.failedAndCancelled` | 无 |
| `V2-W21-5` 开发者版：遇到安全输入（密码框）时删掉这次听写的文件夹，日志只写因安全输入停止 | `core` 的 `DeveloperArchiveTests.secureInputDeletes` | 真机见 [开发者版](INVARIANTS.md#开发者版) |
| `V2-W21-6` 开发者版：录音边录边写，每段之后都更新 WAV 头；中途退出也留下能播放的文件和松开时写的 dictation.json | `core` 的 `DeveloperArchiveTests.crashLeavesPlayableAudio` | 无 |
| `V2-W21-7` 开发者版：带已知假密钥的整理请求，所有写下的文件里都没有这个密钥，也没有 Authorization 头；网络日志只记主机、路径、状态和大小 | `core` 的 `DeveloperArchiveTests.fakeKeyNeverWritten` | 无 |
| `V2-W21-8` 开发者版：删除一条听写记录同时删除它的录音和 dictation.json；清空记录删除全部；「删除全部」也删日志和打字记录 | `core` 的 `DeveloperArchiveTests.deleting` | 无 |
| `V2-W21-9` 开发者版：文件夹只读（或磁盘已满）时听写照常填入，失败只报告一次 | `core` 的 `DeveloperArchiveTests.brokenDiskChangesNothing` | 无 |
| `V2-W22-1` 开发者版的打字记录：没有对应汉字的字母后面跟标点、中间又移动过光标时，上屏「naaht；iafsa」会记成用 naaht 选了「；」。选中的各段拼不出上屏的文字时，现在只按上屏的整段记 | `controller` 的 `checkTypingRecordRandom` 固定用当时失败的种子跑一遍，再随机跑一遍 | — |
| `V2-E1-1` 复现（82e20d5 失败）：拼音容错打开时，把按键当作相邻键误按的猜测太容易排到前面。用 `kandian` 选过一次「看点」，`kanduan` 就给「看点」而不是「砍断」；`zgr` 给 zgrep；有长句增强时 `jitituchenghongse` 给「具体日程红色」。猜测的扣分是 librime 写死的 log(0.01)（`syllabifier.cc` 的 `kCorrectionCredibility`）。现在构建时把固定版本 librime 两种芯片代码里的这个值改成 log(0.0001)，改前改后逐字节核对，不符就停止构建 | `schemes` 用真实万象：选三次「看点」后 `kanduan` 仍以「砍断」为首并给出「看点」，`nihap` 仍给出「你好」，`zgr` 以「中国人」为首；带长句增强时 `jitituchenghongse` 以「集体涂成红色」为首；原有的 `sih` 以「是」为首、小鹤双拼容错等检查不变。Intel 代码无法在本机运行，修改点由反汇编核对（`scripts/patch-librime.sh` 注释） | Intel Mac 上打开拼音容错，选过「看点」后 `kanduan` 仍以「砍断」为首 |
| `V2-E1-2` 复现（82e20d5 失败）：两个以上大写字母被万象和雾凇当作英文单词的开头补全。`EA` 只给 EAR、EAT、EACH，没有 EA，空格上屏「EAR」；`jiaogeiEA` 上屏「交给ear」；雾凇甚至给小写的 ear。现在输入法自带一个 Lua 过滤器（放在 Rime 文件夹里，见 `V2-E1-4`，词库更新不动它），把打的字母放在第一位，补全跟在后面，已经排第一的（如 AI）不重复。万象由 `wanxiang.custom.yaml` 里一行带 `# Momonga` 的设置列出它，安装、更新和启动时补上，用户自己改过的过滤器列表不动；雾凇的方案由小飞鼠生成，直接列出它；内置拼音本来就把大写字母照打上屏 | `schemes` 用真实词库：万象、雾凇在全拼、七种双拼和繁体字下 `EA`、`AI` 第一且 AI 只出现一次，全拼下 `HR`、`VR`、`CEO` 第一，`jiaogeiEA` 按空格上屏「交给EA」，`ea`、`Ea`、`U4E00` 第一个不变；内置拼音 `EA`、`jiaogeiEA` 照打上屏；新装的万象设置和雾凇方案只多出这一处。`core` 的 `verifyNewInstall` 检查这一行只加一次、去掉后文件与原来逐字相同、用户自己的过滤器或 engine 设置不动，启动修复一次写入并部署 | 真机见 [2.1：打字](INVARIANTS.md#21打字) 第 2 条 |
| `V2-E1-3` 复现（82e20d5 失败）：在万象里对学过的词按 ⌃⇧⌫，有长句增强时这个词马上又排第一。librime 删掉了这个词，但打它时顺带学会的片段（如「异轨征途」的「异轨征」）还在，长句增强用片段把它重新拼成整句。另外万象的 auto_phrase 自己也有一份用户词典，也收到删除，它删的是删除后排第一的词，于是对「誓言」按 ⌃⇧⌫ 连「试验」也一起删了。现在删除统一走输入法的 `LearnedWords.forget`（⌃⇧⌫ 和以后“词典”页的删除按钮共用）：它把候选的序号放进 context 属性 `momonga_forget` 再让 librime 删除。小飞鼠的过滤器收到这个属性，把词库给出的原文（繁体字等转换之前，过滤器排在最前面看到的就是它）的哈希记进 Rime 文件夹的 `momonga_forgotten.list`；删除期间第一个候选换成删不掉的副本。之后过滤器让记下的词不排第一，直到再次选它上屏重新学会，那时这一行也去掉。片段和别的词都不删。列表只有哈希（FNV-1a 64 位），不含词本身，也不是 `.txt`，librime 的同步不会把它复制到同步文件夹；备份只含列出的设置文件，问题报告和开发者导出都不含 Rime 文件夹里的文件 | `schemes` 的 `Tests/Dictionary/Forget.swift` 用真实词库和 `LearnedWords.forget`：万象有无长句增强、万象和雾凇有无繁体字，共六次。分几次选字学会「异轨征途」；有长句增强时先确认只删词它仍排第一；删除时繁体字显示「異軌征途」，之后简繁两种写法都不排第一，「异轨征」「征途」照旧；列表只有一行 16 位十六进制；还在候选里时再删不多记一行；再选它上屏后又排第一，列表文件消失；对简繁同形的「誓言」删除后「试验」仍排第一。旧做法（只调用 librime 删除）在长句增强和「试验」两处失败；184356b 在长句增强加繁体字时失败（「異軌征途」仍排第一） | 真机见 [2.1：打字](INVARIANTS.md#21打字) 第 3 条 |
| `V2-E1-4` 复现（64a34ee 失败）：小飞鼠的过滤器只在输入法的共享数据里，列出它的那一行却在 Rime 文件夹（万象的 `wanxiang.custom.yaml`、雾凇的方案）。同时装着鼠须管的人和它共用 ~/Library/Rime，鼠须管的共享数据里没有这个 Lua 文件，librime-lua 找不到列出的过滤器时候选栏整个是空的。现在过滤器的内容在伙伴程序里（`MomongaFilter`），写进 Rime 文件夹的 `lua/momonga_filter.lua`，与列出它的文件在同一次写入里（安装和更新词库、启动修补、保存设置、恢复默认、导入备份都经过这两处）；启动时内容不同就更新；卸载雾凇或只删小飞鼠的文件时，万象的文件还列着它就留下，否则一起删。输入法的共享数据里不再有 Lua 文件 | `schemes`：新装的万象、雾凇和长句增强文件夹里有过滤器，内置拼音没有；所有用例的共享数据里都没有 Lua 文件，候选照常（同一文件夹去掉 `lua/momonga_filter.lua` 后 `nihao` 一个候选都没有）。`core`：启动修补连同那一行写出过滤器，内容不同时更新且不部署，没列出时不写；卸载雾凇时按万象的文件决定去留。`lifecycle`：只删小飞鼠的文件时同样按万象的文件决定 | 真机见 [2.1：打字](INVARIANTS.md#21打字) 第 4 条 |
| `V2-C1-1` 光标前的文字：应用读得到时用应用的文字；读不到、长度不对、没有光标、答得太慢或读回里没有刚上屏的字时，这个输入框不再去读，改用自己记的，并先清空 | `controller` 的 `checkTextBeforeCursor` | 真机见 [光标前的文字](INVARIANTS.md#21光标前的文字) |
| `V2-C1-2` 光标前的文字：自己记的只跟上屏、听写、退格、回车、英文字符和单步 ← →；⌘ ⌥ ⌃ 组合键、↑ ↓ Home End、Tab、Esc、点击、换输入框、离开和一分钟不打字都清空；随机键序下留着的永远是输入框里光标前真有的末尾一段 | `controller` 的 `checkTextBeforeCursor`、`checkTextBeforeCursorRandom` | 同上 |
| `V2-C1-3` 光标前的文字：安全输入开着时不读、不记、已记的立刻清空，听写准备的回复里也不带 | `controller` 的 `checkTextBeforeCursor`，`imk-bridge` 的 `secure-held-elsewhere` | 同上 |
| `V2-C1-4` 光标前的文字最多 150 个字，截断不切开表情或组合字符；读回从半个字开始时丢掉那半个 | `controller` 的 `checkTextBeforeCursor` | 无 |
| `V2-C1-5` 光标前的文字：处理按键时从不询问客户端；跟随的开销每键中位数小于 0.05 毫秒；万象在下一段的第一个字母之前拿到它，雾凇不设 | `continuous-input` 的 `measureTextBeforeCursor`（测法见 `V2-N3-23`） | 无 |
| `V2-C1-6` 听写准备的回复带可选的 `context`；旧回复没有它也能解析，超过 150 个字的值伴侣应用丢弃 | `imk-bridge` 的 `checkContextField` 和 `normal` | 无 |
| `V2-D4-1` 光标前的文字给听写：默认关；同意后接在词典词后面发给 OpenAI 兼容识别（`prompt`，Whisper 只给末尾 60 个字）、千问3-ASR（系统消息）和豆包（`corpus.context` 的 `dialog_ctx`，与词典词二选一，共享了词典词就只发词）；硅基流动、百炼实时、本机引擎和连接测试不给；本机 AI 整理直接用，云端整理要同意；换服务或地址收回同意，正在进行的听写随之停发，新同意只管下一次；重试发同样的请求 | `core` 的 `ProviderTests.verifyCursorContext` | 真机见 [光标前的文字给听写](INVARIANTS.md#21光标前的文字给听写) |
| `V2-D4-2` 光标前的文字不回到输入框：录音里没人说话时，识别结果开头或结尾 8 个字以上与它相同的部分去掉，整句都是它时什么都不填；有人说话时结果照常填入，只有字数超过录音每秒 8 个字能装下的，才去掉重复的开头或结尾，且不会去成空的；同一句再说一遍、新句子开头 9 个字与它相同都照常填入；光标处实时显示不去掉；整理结果多出 8 个字以上它有、原文没有的连续文字时改用识别原文；听写记录和开发者版日志里没有这段文字 | `core` 的 `ProviderTests.verifyCursorContext`、`DeveloperArchiveTests.cursorContextNeverReturns` | 同上 |
| `V2-D4-3` 导入备份时关掉「参考光标前的文字」 | `core` 的 `CoreTests` 备份恢复 | 无 |
| `V2-N3-1` 长句增强的语言模型（原型）越用越占内存，从 125 MB 涨到 215–240 MB：前缀树满了以后一次重算全部句子，ggml 的计算缓冲按最大的那次一直留着。现在前缀树的格数固定（全部用上时 36 MB），满了就从头再来，模型每次最多算 32 个节点 | `lm-rerank` 不限时地打很长的输入，把前缀树填满一次，检查内存只多出前缀树那部分（至多 50 MB），从头再来以后不再增长 | 真机打字一小时后看输入法占用的内存（见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型)） |
| `V2-N3-2` 长句增强的语言模型可能把拼音容错猜的读音排回到真正打的前面：把 jin 打成 jing 时，猜出来的“今天天气很好”比照打的“经天…”通顺 | `lm-rerank` 用带 correction 标记的拼写规则造出猜测的句子，检查模型只在照打的读音里挑；同一规则去掉标记作对照，“今天天气很好”就排第一 | — |
| `V2-N3-3` 最后一个会话关闭时（应用退出、重新部署）模型随即卸载，下一个会话要重新载入 116 MB，期间只有万象自己的句子 | `lm-rerank` 关掉会话再开一个，检查新会话马上用上模型 | — |
| `V2-C1-7` 听写上屏后用小飞鼠改的字交给伴侣应用：选中重打和从末尾删再打都认；粘贴、撤销、再次听写之后的改动、改写（超过三处或三分之一）、离开输入框、两分钟后和安全输入都不认；输入法不写盘 | `controller` 的 `checkDictationCorrections` | 无 |
| `V2-C1-8` 改动随听写准备回复交出一次，最多 20 条，每条前后各最多 4 个字；超出的整批丢弃；回复被丢弃时伴侣应用照样收下 | `imk-bridge` 的 `checkContextField` 和 `normal`，`core` 的 `CorrectedWordsTests.coordinator` | 无 |
| `V2-C1-9` 伴侣应用只留听错的改动：读音相同或相近（不计声调和模糊拼音）或一边是英文；记的是词库里包住改动的最长词，没有时是打的字（至少两个字） | `core` 的 `CorrectedWordsTests.choosing`、`soundingAlike` | 无 |
| `V2-C1-10` 改过的词最多 200 个，最旧的先出；文件 0600，坏文件从空开始；历史只存内存时不写文件，清除历史时删掉，删除已存历史时只删文件 | `core` 的 `CorrectedWordsTests.store`、`coordinator` | 无 |
| `V2-L1-1` 复现（开发中的早期版本失败）：“词典”页列出和删除打字学到的词。删除一个已经不在用户词典里的词时，输入法删掉了当时排第一的另一个词。现在输入法在自己的会话里读用户词典（每轮主线程只读一个字母开头的词条），删除前由小飞鼠的过滤器确认词条存在、把它放在第一个，再核对候选文字后才走 `LearnedWords.forget`；正在打字的会话不动。内置拼音的设置文件也列出过滤器（新装时和启动修补时写入，过滤器文件一起写），所以三个词库都能用 | `schemes` 的 `Tests/Dictionary/Learned.swift` 用真实词库：万象有无长句增强、雾凇、内置拼音，及万象和雾凇的小鹤双拼。学会「异轨征途」「试验」「誓言」后列表有它们；另一个会话打着 `nihao` 时删除「异轨征途」（含繁体写法），那个会话的候选栏不变；之后列表里没有它、别的词不变，它不排第一，「誓言」仍在「试验」前；删不存在的词返回失败且什么都不变。再填入两万条词条，读完全部时最长一次等待小于 0.1 秒，回复不超过 256 KB。`core`：新装时内置拼音的文件列出过滤器、过滤器在旁边；更早的文件夹启动时补一次。`lifecycle`：内置拼音的文件还列着它时，只删小飞鼠的文件也留下过滤器 | 真机见 [2.1：打字学到的词](INVARIANTS.md#21打字学到的词) |
| `V2-L1-2` 列出和删除打字学到的词的桥接操作（`learnedWords`、`forgetLearned`）：词太多时只回最常用的、不超过一帧；输入法不回答时伙伴程序按超时放弃；不受信任的对方拿不到 | `imk-bridge` 的 learned-words、learned-large（四万条，回复按使用多少截断）、learned-slow（4 秒才回，按读取超时失败）、learned-untrusted（探测客户端得到空，服务端不会被调用） | — |
| `V2-L1-3` 只列词库没有的词：去掉只选过一次的、别的词的片段（「异轨征途」的「轨征」「异轨征」）、词库里已有的词，以及由词库词拼成的普通短语和句子 | `core` 的 `LearnedTermsTests.choosing` 用编造的词条：留下「火花科技」「异轨征途」「蓝鲸灵」「林晓棠」，片段、词库词、拼成的短语和手写的词都不出现；`model` 检查删除先从页面上去掉、失败后重新读取 | — |
| `V2-L1-4` 听写把打字学到的词当提示：本机模型自动使用；云端服务要另外同意（「听写时发送给云端服务」下的第二个开关，默认关），关掉第一个开关时第二个也关；服务只收少量词时，手写的词在前，学到的词按最近使用排在后面 | `core` 的 `LearnedTermsTests.dictation` 检查本机、云端未同意、只同意手写词、两个都同意时各收到哪些词和顺序；撤销同意后都清空 | — |
| `V2-L1-5` 「拼音方式」「繁体字」「全角字符」、雾凇的「拼音容错」和「模糊拼音 r ↔ l」不在 Mac 之间同步（当初为了不让 1.x 停止同步）。现在都同步，两边都能改；拼音方式和繁体字按“输入”页的同一条路径保存并重新生成词库，“输入”页显示同样的“已保存，下次使用小飞鼠时生效”或“更改没有保存”；还没装万象或雾凇的 Mac 先留着，装上后用上；自己写的拼写规则（自定义）不被替换也不分享；两台同时改时按原有规则问选哪个，问题里写设置名和两个选项的名字 | `core` 的 `ProfileSyncTests.typingSettings` 用四台 Mac：万象和雾凇来回改、内置拼音没有词库文件时先只收繁体字、装上万象后收到拼音方式、自定义规则保持、冲突问「拼音方式」和两个双拼的名字并按选择收敛；`ProfilePreferencesTests.typing` 和 `schemes` 检查新键在三个词库的往返、r ↔ l 与其他模糊拼音一样同步、坏值跳过 | 真机见 [2.1：打字学到的词](INVARIANTS.md#21打字学到的词) 第 10 条 |
| `V2-L1-6` 听写后改正过的词和打字学到的词合成一个列表「学到的词」：改正过的在前（最近的先），同一个词只出现一次，删除时两处都删，词典里已有的不出现。听写提示的顺序是手写的词、改正过的词、打字学到的词，每个词一次；云端服务收改正过的词和打字学到的词都要第二个同意（「也发送学到的词」），每个服务只取自己的上限 | `core` 的 `LearnedTermsTests.merging` 检查合并顺序、去重和来源；`engines` 用三种来源各 30 个词（含跨来源重复）检查本机识别和整理各取 100、Apple 智能整理取 30、豆包取 50、OpenAI 兼容服务和百炼取 40，没有第二个同意时云端只收手写的词，有了按顺序接上改正过的词 | 真机见 [2.1：打字学到的词](INVARIANTS.md#21打字学到的词) 第 1、7 条 |
| `V2-L1-7` 复现（开发中的早期版本失败）：读学到的词时，一个字母的词条正好填满缓冲区，`RimeGetProperty` 的 `strncpy` 不留结尾的 NUL，`String(cString:)` 读过界，伙伴程序可能崩溃。现在只给 `buffer.count - 1`，最后一个字节一直是 NUL；被截断的最后一行丢掉 | `schemes` 的 `Tests/Dictionary/Learned.swift` 用真实万象把缓冲区缩到 4096 字节再列一次：得到完整词条的一部分，比全部少，不崩溃 | — |
| `V2-L1-8` 其他 Mac 上改的输入设置在这台 Mac 存不下时（`applyProfile` 结果为 `.failed`），同步当作成功，不再重试，也不提示。现在当作错误：提示「其他 Mac 上改的输入设置没能存到这台 Mac」和「小飞鼠会自动重试。」，30 秒后重试，每次加倍到 30 分钟；正在打字时仍按原样稍后再存 | `core` 的 `verifySyncedSaveFailure`：拒绝写入的配置收到另一台 Mac 改的繁体字，抛出 `notSaved`，快照不变，“输入”页显示没有保存，提示文字和重试间隔 30 秒、60 秒、最多 30 分钟 | 真机见 [2.1：打字学到的词](INVARIANTS.md#21打字学到的词) 第 12 条 |
| `V2-L1-9` 刷新列表的同时删除一个词，刷新结果把它又显示出来，也留在听写提示里。现在刷新期间删掉的词不进那次刷新的结果；下一次刷新照常读 | `core` 的 `LearnedTermsTests.model`：读取要 0.3 秒，读取中删除「异轨征途」，结果列表和提示只有「星河长歌」 | — |
| `V2-L1-10` 日常短句的片段（「我去了」「你好啊」「那行吧」「不太行」「给我看」）被当成学到的词列出：词库把它们拆成一个词和单字，旧规则只看拆出几个词。现在含语气词或代词的不算，虚词（「一」「在」「给」「上」等）在开头、结尾或单独剩下的也不算；名字里常见的「小」「老」「会」「能」不在其内。用万象和雾凇的真实词典、1500 句日常对话和评论切成的片段量：选 2 次时列出的片段从 15.5%/20.3% 降到 4.0%/5.8%，选 5 次时从 52.4%/53.5% 降到 12.1%/12.9%；150 个词库没有的名字选 5 次时仍留下 119/121、125/129 | `core` 的 `LearnedTermsTests.choosing`：上面五个和「上午试验」「与海豚」「一组创意」选 5 次也不列出，「小满读书会」「云栖智能」「老猫同学」「傅砚之」列出 | — |
| `V2-L1-11` 学到的词有上千个时，“词典”页一次画出全部（1500 个时打开约 1.4 秒，搜索框每打一个字最多 1.2 秒），每次刷新都重读词库的词典（输入法最多回约三千条，读词典约 0.2 秒，加上列出约 0.13 秒）。现在先显示 100 个和「显示全部 N 个」，搜索和「全部删除…」仍覆盖列出的全部（输入法只列出最常用的约三千个）、问的是真实数目，换搜索词时回到前 100 个；词条和手写的词都没变时不再读词典。1500 个时打开约 0.11 秒，每个字 20–35 毫秒 | `core` 的 `LearnedTermsTests.model`：词条和手写的词不变时刷新不再查词典，任一变了才查；`render-pages.sh` 的 `learned-many`（1500 个，中英、浅深）看前 100 个和链接 | 真机见 [2.1：打字学到的词](INVARIANTS.md#21打字学到的词) 第 11 条 |
| `V2-N3-4` 长句增强的语言模型在同一段输入里先选了前一部分，剩下的部分排序时不看已选的字：先选“政策”，剩下的 shishihenzhongyao 仍按没有上文时排 | `lm-rerank` 先选“政策”，检查剩下的第一个是“实施很重要”（光标前有“政策”时也是它，没有上文时不是）；已选的字接在每个句子前面，不换上文，所以选完马上就是模型的选择，不用等下一个键 | — |
| `V2-N3-5` 长句增强的语言模型在 Mac 很忙时拖慢打字：十个核都占满时，一个键最长 158 ms，其中模型算分最长 133 ms。现在模型算分超过 50 ms，接下来一秒就不用模型，候选和没有模型时一样，过后再选 | `lm-rerank` 把门槛设成 0，检查算过一次后一秒内是没有模型时的候选，过一秒多模型重新选 | 真机让别的程序占满 CPU 再打长句（见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型)） |
| `V2-N3-6` 长句增强的语言模型补丁（过滤器排第一、在小飞鼠自己的过滤器前面、模型路径，开发者版另开报告）只在 Apple 芯片上、语法模型和语言模型都装好时写进 `wanxiang.custom.yaml`；关掉长句增强、卸载万象、恢复备份或重置设置时跟着去掉，万象词库更新不动它。只改补丁里自己的几行，别处同名的键不动 | `core` 的 `Properties.schemes` 检查补丁开、再开、换报告开关、关的往返；`CoreTests` 装上两个文件后补丁在，`removeGrammar` 后补丁、两个文件和 `lm_rerank` 文件夹都不在；`schemeRemoval` 卸载万象时删掉模型；`bundles` 检查 Apple 芯片的输入法里一定有过滤器插件，Intel 的没有 | 真机开关长句增强，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) |
| `V2-N3-7` 长句增强的下载在中途失败、取消或小飞鼠退出后要从头再下，加上语言模型约 500 MB。现在两个文件下到应用支持文件夹的 `GrammarDownloads`，下次从断点续传，校验通过才装，装好或关掉长句增强时删掉。语言模型只用改名换成校验过的新文件，删除用 unlink，从不在输入法映射着的文件上写 | `local-asr` 的 `checkSources` 检查 `keep` 时失败的下载留下 `.part`，下次接着下完；`updates` 的 `keptFile` 检查留下的部分下次接着下，已完整的文件不再下；`core` 的 `independentDownloads` 在 Apple 芯片上数到语法模型和语言模型两个下载 | 真机下载中途断网、退出小飞鼠后再打开，进度从断开处继续 |
| `V2-N3-8` 开发者版的打字记录看不出长句增强的语言模型做了什么。现在开发者版打开过滤器的报告，输入法把上屏那一键的报告记在 commit 行每次选词的 `lm` 里：用时、整句个数、算了几个、是否换了首选，或没算的原因，不含句子原文 | `controller` 的 `TypingRecordProperties` 设好 `lm_rerank` 属性后上屏，检查选词带着同一份报告，没有报告时没有 `lm`，报告填满缓冲区时取前 255 个字节，不再因为缺少结尾的 NUL 崩溃；`lm-rerank` 检查报告和“no choice” | 开发者版真机打几句长句，看 commit 行的 `lm` |
| `V2-N3-9` 长句增强的语言模型和小飞鼠自己的过滤器（`V2-E1-2`）都在 `wanxiang.custom.yaml` 里用 `'engine/filters/@before 0'` 排到最前：两行同名只剩一行，关掉语言模型时它的补丁会把小飞鼠那行当成自己的一起删掉；合并后新装带语言模型的万象，小飞鼠那行根本没写进去，因为 `listingFilter` 把语言模型那行当成了用户自己的过滤器列表。现在语言模型那行用 `@before 00`：librime 按键名排序应用补丁、按数字读位置，它后应用，排到小飞鼠的过滤器前面，两行谁也不用知道对方；`listingFilter` 不把语言模型那行算作用户自己的 | `core` 的 `CoreTests` 两行先写哪行都一样，各自的函数不动对方的行，关掉模型只剩小飞鼠那行；`schemes` 加 `MOMONGA_TEST_LM=1` 用固定版本的 librime 部署，`build/wanxiang.schema.yaml` 的过滤器依次是语言模型的、小飞鼠的、万象自己的，关掉长句增强后小飞鼠的排第一，再打开、更新词库后又和刚装好时一样；`lm-rerank` 在语言模型后面挂上小飞鼠的过滤器，删掉的整句即使模型排第一也只在第二 | 真机开着长句增强删词、打大写，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) |
| `V2-N3-10` 开着长句增强的语言模型和拼音容错，打 nihap 既没有“你好”也没有“你号”。补丁让 librime 每次造 15 个整句给模型挑：用猜的读音拼成的整句“你好”排在词“你好”前面，同字去重时把词挡掉，过滤器再把多出来的整句去掉；这些整句还占着拼音容错的四个名额，“你号”也进不来。Squirrel 和旧版小飞鼠共用这个文件却没有过滤器，会列出全部 15 个整句。现在 librime 照旧只造一个整句，过滤器用第二个只造整句的翻译器另造至多 15 个（不用拼音容错的纠错，不听按键，不学词），模型挑中的放在 librime 的整句前面。librime 的整句里有人选过的两个字以上的词时，别的整句要在同样的音节上有同一个词才能排到前面；选过的单字不算。librime 自己的整句没用上选过的词时不管：选过“实施”后 shishihenzhongyao 的整句仍是“事实很重要”，模型照样把“事是很重要”排前，这是已知的限制。测试版写过的 `translator/max_sentences` 两行在下次写补丁时去掉 | `schemes` 加 `MOMONGA_TEST_LM=1`：在真实万象上先选四个词各一次、“在”30 次，再打 `lm-menu-inputs.txt` 的全部输入，拼音容错关和开各一遍，有模型的候选与去掉过滤器那行时一样，只多一个模型排前或新放进来的整句；nihap 有“你好”和“你号”；选过“看点”“誓言”后 zhegekandian、shiyanhenzhongyao 的首选仍有这两个词，选了 30 次的“在”也不挡“这个方案我们再讨论一下”；没有这个插件的 librime（如 Squirrel、旧版）跳过过滤器、记下错误，候选与去掉那行时一样；选词、退格、⌃⇧⌫ 后学到的词与没有模型时一样，模型的整句选一次记一次；第二个翻译器多占的内存，以及 20 次重新部署后不再增长。`lm-rerank` 在小词典上检查选了模型的整句后马上退格会忘掉它，⌃⇧⌫ 只删它。`core` 的 `CoreTests` 检查写补丁时去掉那两行 | 真机开着拼音容错打 nihap、选过的词，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) |
| `V2-N3-11` 长句增强的语言模型（116 MB）只从 GitHub 下载，国内很慢或下不来 | `updates` 检查它和语法模型一样是固定文件，先从魔搭 `files/b72e0c8728e05454/` 下载，魔搭失败时改用 GitHub，两处都失败时已下的部分留到下次接着下 | 真机上见 INVARIANTS「2.1：先从魔搭下载」第 1、4 步 |
| `V2-N3-12` nova-eval 回放 2.1 时只设了 `LM_RERANK_SYNC=1`。它只让模型在第一个键之前载入、在按键时算前文，15 ms 的预算和刹车（一次打分超过 50 ms 就歇 1 秒）照旧：Mac 一忙，模型多半歇着，答案退回万象自己的整句，分数却照常写出来。负载 18–20 时，400 句日常句子里 2.1 加前文从 94.8% 掉到 85.5% | `lm-rerank` 用一个假的 rime_replay 跑 `Tests/NovaEval/harness.py replay`：没设时回放拿到的预算和刹车都是 100000 ms，设了的照用，`meta.json` 记下这两个值；计时（`harness.py timing`）照旧用输入法的限制 | — |
| `V2-N3-13` 长句增强的语言模型在通繁里按繁体读已选的字：打 xinwenshishihenzhongyao，整句是“新聞時事很重要”，先选“新聞”以后剩下的却排成“事實很重要”，因为模型读到的是转成繁体以后的“新聞”，和它给整句打分时读的简体不同。现在已选的字只把繁体转换还原（librime 的简繁转换把汉字换成汉字，字数不变）；表情和别的过滤器换上的字照提交的读：原来连表情也还原成它下面的词，选了“📰”模型读到的却是“新闻” | `lm-rerank` 在小词典后面挂上 s2t 的简繁转换：整句的首选是“新聞時事很重要”，选了“新聞”以后剩下的第一个是“時事很重要”；挂上表情转换（新闻→📰）选了“📰”以后，模型读到的已选文字是一个字，不是两个 | — |
| `V2-N3-14` 长句增强的模型自己写整句（C15）：万象的整句和第二个翻译器的 15 个整句都不对时，模型沿着 librime 整句的音节逐字写一句，每个音节取万象字表里的字（读音占该字用量 0.5% 以上），比挑出来的最好整句高出 1 nat 以上才排第一；其余候选与没有模型时一样。写整句只在 15 个整句算完后、同一个键的时间里做，新键接着用前面音节已算好的部分，写不完时仍是挑出来的整句 | `lm-rerank` 在小词典上加一个小字表、不用第二个翻译器：写出的“今天天气很好”排在 librime 的“金田田七很好”前面，其余候选不变；librime 的更好时不动，有音节在字表里没有字时不写，没有字表时不写 | 真机打长句，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 9 项 |
| `V2-N3-15` 选写出的整句要像选 librime 的整句一样学词：它是一个真正的 librime 整句，每个词的读音取打的键在词典里对应的那一条，词典里没有的字就不给这句；学到的是整句本身，没有零碎的字。再打同样的键时它排第一，关掉长句增强也一样；⌃⇧⌫ 能删掉它。没选过就删掉的写出整句，模型再写出来也只排第二 | `lm-rerank` 选写出的“今天天气很好”：学到的词里只有它这一整条，再打排第一，去掉过滤器重新部署后仍排第一，⌃⇧⌫ 后不在学到的词里；先删再打，模型写出它（`beam=won`）也排在“金田田七很好”后面，新会话也是 | 同上 |
| `V2-N3-16` 写整句时，人选过的两个字以上的词留在原处，和挑整句时一样（`V2-N3-10`） | `lm-rerank` 选过“金田”后写出的是“金田天气很好”，再选“今天”后是“今天天气很好” | — |
| `V2-N3-17` librime 的整句用了拼音容错猜的读音时不写整句，否则写出的字会把猜测当成打的读音 | `lm-rerank` 词典里去掉“经”，jing… 只能读成猜的 jin：报告 `beam=off`，首选不动 | 真机开着拼音容错打 nihap，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 8 项 |
| `V2-N3-18` 写整句用的前缀树节点比挑整句多得多。G1 的原型在树满以后从头再来，长输入上一个键约 190 ms。现在 1024 格的树满了只去掉不再用的旧前缀，留下的节点连同 KV 一起挪到前面，得分不变；还不够时这句先停下（报告 `beam=full`），首选照旧，下一个键在时间预算里接着写 | `lm-rerank` 同样七个长输入，以 2048 格为准（从不去掉前缀）：1024 格和 256 格的候选一样，模型挑中的句子和写出的句子的得分都相差不到 0.001，256 格至少三个输入去掉过前缀；128 格写不下，报告 `full`，首选是 librime 的 | 真机打 40 个音节左右的长句，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 1、9 项 |
| `V2-N3-19` 长句增强会换掉个人词典里手加的词：个人词典有一个人名，万象的整句用了它，模型却挑出或写出同音的另几个字。现在个人词典（personal.dict.yaml）里两个字以上的词和选过的词一样（`V2-N3-10`、`V2-N3-16`）：librime 的整句在哪几个音节用了它，别的整句要在同样的音节上有它才能排在前面，写出的整句也留着它；librime 的整句那里用的是别的词时它不起作用。文件在载入方案时读，改过以后重新部署时再读；没有文件、文件坏了或很大都照常打字，超过 1 MB 只读前 1 MB | `lm-rerank` 小词典导入个人词典里的人名「金田」：挑出和写出的都是「金田天气很好」，不再是「今天天气很好」（459ab3c 失败）；选过「今天」后是「今天天气很好」；输入法运行时从文件删掉它，重新部署后不再保留；文件头没有结束、有坏行、自己定了列、超过 1 MB（词在前 1 MB 里和后面）各查一次 | 真机个人词典加人名后打长句，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 10 项 |
| `V2-N3-20` 长句增强把模型的整句排在万象的整句前面时，⌃⇧⌫ 删掉万象的整句，下次它还排第二：小飞鼠的过滤器只看第一个候选，看到的是模型的整句；没有模型时下一个候选排第一、删掉的排第二。再删掉模型的整句，删掉的万象整句反而排第一。现在模型在会话属性 `_lm_rerank_front` 里写明它排在前面的整句（起点、终点和文字），每出一个新菜单先清空，没排时为空，切换方案时 librime 也清掉它。小飞鼠的过滤器越过这句，检查没有模型时的第一个候选，模型的整句仍在最前；模型的整句自己删掉过时，排到下一个候选后面。没有这个属性时（旧插件、没有插件、Intel、雾凇、内置拼音、共用 Rime 文件夹的鼠须管）照旧 | `lm-rerank` 小词典上模型排出「今天天气很好 金田田七很好…」：删掉「金田田七很好」后是「今天天气很好 金田 金田田七很好…」，去掉模型的整句就和没有模型时删掉它一样（459ab3c 失败：「今天天气很好 金田田七很好 金田…」，只换插件或只换过滤器也一样）；再删掉「今天天气很好」后是「金田 金田田七很好 今天天气很好…」（459ab3c 首选是删掉的「金田田七很好」）；属性在模型排了整句时是「0 19 今天天气很好」，打不动菜单的 tushuguan 后为空 | 真机开着长句增强删词，见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 11 项 |
| `V2-N3-21` 模型写出的整句和排在万象整句前面的候选同字时（如人自己加的短语），写出的那句又排到万象的整句前面，菜单里有两个一样的词。现在这时什么也不动 | `lm-rerank` 自定义短语里加「今天天气很好」：菜单和没有模型时一样，只有一个「今天天气很好」，报告 `moved=0`、`beam=won`（1bb625e 失败） | — |
| `V2-N3-22` 长句增强的语言模型只学过简体，光标前的文字是繁体时，它读到的多是没见过的字：eval0 带前文的一半里，C15 用简体前文对 1,207 句，同样的前文换成繁体只对 1,146 句。现在输入法交给模型的那一份把繁体写成简体，光标前的文字本身、听写拿到的和应用里的都不变。只有含简体从不写的字的文字才转，也只转这些字。这些字取自 librime 带的 OpenCC 1.1.9：繁简表 TSCharacters 总把它换成别的字（换成它给的第一个）、简繁表 STCharacters 不把它列为简体、万象的词典 jichu 也不写，不靠系统的 ICU。原先用 ICU 的 Hant-Hans 判断，它改了两张名单以外的一个字就算繁体，整段都按 ICU 转：jichu 的 1,555,344 个简体词里有 174 个会变（毕昇→毕升、份子→分子、哪吒→哪咤、沈沈→沉沉）。万象只在描写字形的词里写的 22 个常用繁体字（两个車、三个龍）单独不算繁体，和别的繁体在一起才转。简体原样不动，俱乐部、大阪、显著、乾隆、慰藉、哪吒、毕昇也不动，瞭、藉、乾在繁体里也不转；有假名或谚文的日文、韩文不动；表情和截断处的半个字不动。转换在按键、上屏或读回之后做，从不在按键里：来不及时这个键先拿原文，转好的那份另有版本号，下一段输入就拿到它 | `controller` 的 `checkSimplifiedContext`：简体（含 ICU 会改的那些词）、混排、字形描写、日文、韩文、表情、截断处的半个字和半个代理对；刚上屏马上取到的是原文，转好后版本号不同，到 150 字上限时一样长。`continuous-input` 的 `checkTraditionalContext`：万象在第一个字母前拿到简体，光标前的文字和听写仍是繁体，简体和日文原样，刚上屏后的那个键拿原文、下一段拿简体（03d7a2a 失败）；`checkSimplifiedDictionary`：万象 jichu 的 1,555,344 个词一个也不变（ICU 的规则下变 174 个） | — |
| `V2-N3-23` `V2-C1-5` 的 0.05 毫秒原来取 12 轮里所有按键开、关两边差值的中位数。Mac 忙时（如同时跑着虚拟机），有几轮只在一边变慢，这个中位数就越过线：什么也没多做的代码测出 60、89、131 微秒，2.1 的一次全量测试里雾凇测出 85 微秒，安静时同样的代码只有 4 微秒。开着长句增强的语言模型（`MOMONGA_TEST_LM=1`）时，打开跟随也就把前文交给了模型，模型像在应用里那样在后台读它，多出的 88–239 微秒是模型的活，不是跟随的。现在每轮是一对：同样的键开一遍、关一遍，轮流谁先，开销取 12 对各自差值的中位数，只在一边变慢的几轮不再把它推过线；0.05 毫秒的线只管万象和雾凇。有语言模型时改查模型自己承诺的时间，看它报告里自己的钟和计数，不看测试的钟：一个键只在下一批或第二个翻译器的整句预计 15 毫秒内算不完时才留下活（`V2-N3-24`）；只有打分超过 50 毫秒后模型才歇着；`LM_RERANK_SLOW_MS=0` 时打分后的下一个键歇着，一秒后的键又打分 | `continuous-input` 的 `measureTextBeforeCursor`：每键多花 100 微秒时，10 个忙进程下（101–116 微秒）和平时（102、109 微秒）都失败，原样的代码在同样的忙里通过（−3 到 12 微秒）；`checkLanguageModelTime`：前文之后的三句长句里打分的键、被预算截住的键、歇着的键，和强制的歇一秒 | — |
| `V2-N3-24` 长句增强的语言模型每键 15 毫秒的预算原来只管下一批能不能开始：14 毫秒开始的一批照样算完。librime 第二个翻译器的 15 个整句在计时之前造，长输入上每键多出十几毫秒，既不算进预算，也不算进 50 毫秒的刹车。开着 10 个忙进程打 60 句日常句子，模型自己写整句（C15）时有 55 个键超过 50 毫秒、6 个超过 100 毫秒，同一时段的 2.1 是 23 个和 2 个。现在从第二个翻译器之前开始计时；一批只在预计 15 毫秒内算完时才开始，一批的用时估成固定的一段加每个节点一段，按最近几批的节点数和实测时间拟合，越近的批越重；第二个翻译器也只在按它最近每个字母的用时预计来得及时才造整句，来不及时模型只写整句。第一批也来不及时，这个键交给挑出的整句，和时间用完一样。负载过去以后，旧的慢估计不会一直挡着模型：一秒里一批也没算过时，下一个要算的整句照样算（试探），它的实测时间取代旧的估计。50 毫秒的刹车照旧，从计时开始算。同样 10 个忙进程（另有别的程序占着三四个核）下现在 9 个键超过 50 毫秒、没有超过 100 毫秒的，同一时段的 2.1 是 27 个和 1 个；对的句子 48/60，2.1 是 46/60。60 到 200 个字母的长输入上 10 个键超过 50 毫秒（2.1 是 67 个），唯一超过 100 毫秒的是一句开头的试探（110 毫秒）。第二个翻译器的估计在长输入上仍会偏低：Mac 忙时，60 个字母以上每七到十个字母有一个键它比预计多花 10 到 40 毫秒 | `lm-rerank` 把预算设为 0，什么都来不及：只有试探在算，一秒至多一次，每次一句。16 句里先算 1 句，马上再打什么也不算、照 librime 的顺序，一秒后算第 2 句，树里还留着第 1 句。`continuous-input` 的 `checkLanguageModelTime`：前文之后三句长句里留下活的键，报告里下一批或第二个翻译器预计的结束都在 15 毫秒之后 | 真机见 [INVARIANTS.md](INVARIANTS.md#长句增强的语言模型) 第 1 项 |
| `V2-N3-25` 长句增强的语言模型的两项检查打开输入框后固定等 0.07 秒就打字。输入法在输入框打开 0.05 秒后才向应用要光标前的文字，先来的键让这次读取作废，直到下次上屏；Mac 忙时读取晚到 0.08 秒，模型一直没拿到前文，全量测试里 `continuous-input` 停在“never chose after the text”。现在先等读到文字（最多 5 秒）再打字 | `continuous-input` 的 `checkLanguageModelContext` 和 `checkLanguageModelTime` 用 `awaitRead`。原来的检查在别的程序占着六七个核时失败；改后读到文字用了 0.07–0.08 秒，原来到这时已经开始打字 | — |
| `V2-REV-4` 用户词典学到的词多到编成一帧要 12.8 MB 以上时，输入法裁剪列表时一次要删的比列表还多，输入法崩溃。现在最多删到空；列表照旧只留最常用的约三千个，注释和说明不再说“覆盖全部” | `imk-bridge` 的 `learned-large`：200 个各 4 万字的词（约 48 MB）裁剪后为空，不崩溃 | — |
| `V2-REV-9` 卸载万象时，筛选器只由万象自己的文件列着，筛选器文件和 `lua` 文件夹却留下了。现在除非雾凇或内置拼音还列着它，筛选器随万象一起删除 | `core`：卸载万象后 `lua/momonga_filter.lua` 不在了 | — |
| `V2-REV-7` 导入 2.0 的备份（或任何没列小飞鼠筛选器的万象、内置拼音文件）时，备份里的旧文件盖掉了列筛选器的那一行，要等下次启动才补回：大写字母不再排第一，“学到的词”是空的，删学到的词失败。现在导入的这两个文件都补上这一行，筛选器文件在同一次写入里写好 | `core`：备份里两个文件只有 `menu/page_size: 7`，导入后都列出筛选器、原来的设置还在，`lua/momonga_filter.lua` 也在 | — |
| `V2-REV-2` 共享词典时豆包只收到词，“参考光标前的文字”的说明里只有 AI 整理。开启后再关掉词典共享，豆包开始收到前文，开关却没有收回。现在这个开关有自己的接收方，就是说明里列出的服务，规则和词典一样：没有接收方或多了新的就收回 | `core` 的 `ProviderTests`：豆包加共享的词、DeepSeek 整理时开启，说明里没有豆包；关掉词典共享后开关关了；只改词条时不变 | 真机见 [2.1：光标前的文字给听写](INVARIANTS.md#21光标前的文字给听写) 第 11 条 |
| `V2-REV-1` 豆包等云端识别把光标前的文字重复出来时，只有最终结果去掉了重复：实时结果照样显示在输入框和浮窗里、算作说话、原样写进开发者版记录；没人说话或识别中断时，这段实时结果还被当成草稿存进听写记录。现在实时结果先过同样的检查（发出去的前文、到此为止有没有人说话、已录的秒数），整段都在前文里、不到 8 个字的开头先不显示；检查后为空的不显示、不算说话、不当草稿；去掉过一次重复后，引擎的原始消息也不再保存 | `core` 的 `DeveloperArchiveTests.cursorContextNeverReturns`：没人说话、实时结果是前文时听写记录为空；实时结果重复前文、最终结果没有时，开发者版的文件里找不到前文；「下周和青隼」先不显示，「林砚说好」照常 | 真机见 [2.1：光标前的文字给听写](INVARIANTS.md#21光标前的文字给听写) 第 3 条 |
| `V2-REV-3` 读不到文字的应用里，记下的光标前的文字包括直接打进应用的键，终端里不显示的密码也在内，回车后还留着，一分钟内听写就会作为前文交给整理（开启后也给云端识别）。现在只用普通键打的一行在回车时忘掉，只忘这一行；上屏和听写的文字连同换行留着。读得到的应用回车后再读一次，发出去的聊天消息不再留作前文 | `controller` 的 `checkTextBeforeCursor`：上屏、回车、打 PW、回车后只剩「一\n」，再上屏接着记；读得到的输入框回车后被清空，记下的也是空；随机序列的检查允许少掉整行普通键打的字 | 真机见 [2.1：光标前的文字](INVARIANTS.md#21光标前的文字) 第 5、7 条 |
| `V2-REV-5` 听写后跟踪改字时，离开输入框、下一次听写和两分钟到时才向应用读回那段文字，问的是已经不在前台、可能正忙或正在退出的应用，输入法要等它回答。现在每次改动后稍等片刻、趁输入框还在前台时读，结束时只用最后一次读到的；读完又改过的，用自己的记录，没有就不算 | `controller` 的 `checkDictationCorrections`：选中重打后离开输入框，离开时不问应用（`length`、`readback` 0 次）并得到改动；读完又打了一个词再离开，没有改动 | 真机见 [2.1：听写后改过的字](INVARIANTS.md#21听写后改过的字) 第 7 条 |
| `V2-210-KEYS` 有几组听写快捷键时，移除藏在按键下方的“移除”菜单里：看着像移除整行，点开才发现要再选一组。现在每组按键右上角有自己的 ×，点哪个移除哪个，只剩一组时没有 | 渲染 `shortcut-several`、`shortcut-guide-two` 肉眼检查 | — |
| `V2-KR-1` 识别失败时录音被扔掉：Groq、OpenAI、硅基流动、自定义服务和 qwen3-asr-flash 自己重试一次后丢掉整段录音；开始时连不上识别服务会立刻停止录音；边说边出字的引擎断开后只留下已出的字；「录音未完整接收」、有人说话却没有结果、麦克风中途断开也都丢掉录音。现在有说话声的听写没拿到全部文字时，录音和一条「没能识别这段录音」的记录（或已出的字）一起留下，浮窗写明原因和「再试一次」；识别连接断了时录音继续，说完再保留。按 Esc、关闭听写、退出、遇到安全输入或没有说话声时都不保留 | `core` 的 `KeptRecordingTests.failures`：连接断开、只存内存、录音中关掉保存、空结果、断开时已有草稿、麦克风断开（有无草稿）都保留，文件和保存的记录一一对应；无说话声、安全输入、Esc、关闭听写都不保留 | 真机见 [2.1：没识别出来的录音](INVARIANTS.md#21没识别出来的录音) |
| `V2-KR-2` 保留的录音没法再识别。现在浮窗和听写记录都有「再试一次」，用当时选的引擎、密钥和同意：录音超过该引擎的上限就说明并不发送；豆包和百炼实时模型按说话的速度发送并显示进度；Esc 停止且录音保留；从浮窗再试成功后按「重新填入」的规则填入，从记录再试只列出文字；再试时开始新的听写，这次再试在记录里做完、不填入；再试中更新会等它结束；用量只按识别出来的引擎记一次 | `core` 的 `KeptRecordingTests.retries`：本机替身服务先拒绝再成功（记录变成普通的一条、录音删除、分钟数只加一次）、换成 3 分钟上限的引擎时不发请求、浮窗再试后填入、2 秒录音至少发 1.8 秒且中途 Esc 不丢录音、再试时按听写键开始新录音 | 同上 |
| `V2-KR-3` 保留的录音要和记录同进退。录音文件只给自己读写（文件夹 700、文件 600），只在这条记录存在记录文件里时落盘，先写录音再写记录、先改记录再删录音；删除这一条、全部清空、超出条数时一起删除；关掉「保存最近 100 条」时录音离开磁盘、留到退出；启动时删掉没有对应记录的文件和写到一半的临时文件，没有文件的记录不显示「再试一次」；2.0.2 的记录照常读取 | `core` 的 `KeptRecordingTests.store`、`startup` 和 `retries` 末段 | — |
| `V2-RM9-1` 通用 › 更新 列出待更新的项目（比如万象词库）时，Momonga 那一行只剩「全部更新」，「检查更新」要等列表清空才回来。现在不在检查或更新时「检查更新」一直在，有更新时变成不抢眼的无边框按钮放在「全部更新」旁边 | `core` 的 `UIProperties.updateList`：不忙时总有「检查更新」，「全部更新」只在不忙、待更新多于一项且都没在进行时出现 | — |
| `V2-DL-1` 下载只认一个来源：GitHub 慢或连不上时，雾凇、长句增强、应用更新都下不来 | `local-asr` 的 `LocalModelProperties.checkSources` 用本机测试服务器检查第一个来源 404、500、内容不全、字节不对、极慢、重定向到不认可的主机时自动改用下一个来源，最后留下的文件一定是固定的字节 | 真机上见 INVARIANTS「2.1：先从魔搭下载」 |
| `V2-DL-2` 换来源时前一个来源下了一半的文件要么丢掉重下，要么被不对的前半段污染 | 同一测试检查前一个来源断掉后由下一个来源用 Range 接着下；前半段字节不对时，拼起来的文件校验失败，由同一来源从头重下，不对的字节从不保留 | — |
| `V2-DL-3` 一个来源迟迟不给第一个字节时一直干等；断网时两个来源各等一遍 | 同一测试检查不给第一个字节约 10 秒就换下一个来源；断网（`notConnectedToInternet`）时第一次失败就报错，不再问第二个来源；`keep` 时失败保留已下部分，下次从另一来源接着下；发布列表超过上限（有无长度声明）或被重定向时拒绝 | — |
| `V2-DL-4` 本机模型先连 Hugging Face，国内要先等它失败 | `local-asr` 的 `checkDownloads` 检查先问 ModelScope、失败后改问 Hugging Face 并沿用到其余文件、两处都失败时提示两个来源；只有后面还有来源时才因太慢放弃 | — |
| `V2-DL-5` 检查应用更新只问 GitHub | `updates` 检查魔搭 `app/latest.json` 只取本版本（公开版或开发者版、本机芯片）的安装包和签名，地址由小飞鼠自己拼出，和 GitHub 列表给出的一致；下载先问魔搭的副本再问 GitHub | — |
| `V2-DL-6` 魔搭的发布列表是不受信任的输入 | 同一测试用 22 份恶意或损坏的列表（越界路径、绝对路径、外部地址、未知文件名、重复项、大小为 0 或负数或过大、校验值格式不对、版本和标签不一致、超过 64 KB）检查整份列表被拒绝，改问 GitHub | — |
| `V2-DL-7` 魔搭的副本晚到时找不到新版本；GitHub 连不上时检查更新失败 | 同一测试检查魔搭列出新版本时不问 GitHub；魔搭不可用或没有更新的版本时再问 GitHub，取较新的；GitHub 连不上时按魔搭的结果显示已是最新；两处都连不上才报错。签名、发布者和版本检查与来源无关，换了校验值或换成另一版本的签名都会被拒绝 | — |
| `V2-DL-8` 下载允许跳转到任意 HTTPS 主机 | 同一测试检查应用和词库下载只认 GitHub 的发布主机、`www.modelscope.cn` 和 `cdn-lfs-cn-*.modelscope.cn`，必须是 HTTPS、无端口、无用户名，相似域名一律拒绝 | — |
| `V2-DL-9` 万象、长句增强和雾凇的固定文件只从 GitHub 下载 | 同一测试检查固定文件先从魔搭 `files/<SHA-256 前 16 位>/` 下载再回到 GitHub；不固定的文件（万象每日词库）只问 GitHub，除非它的校验值正好是某个固定文件 | — |
| `V2-DL-10` GitHub 连不上时，每天的自动检查也报「没能检查万象词库的更新」 | `core` 的 `SetupProperties.componentChecks` 检查自动检查在万象词库不自动更新时不报这一项，打开自动更新或手动检查时照常报 | — |
| `V2-DL-11` GitHub 的长句增强（LTS 语法模型）已换成另一个文件，开启长句增强必然失败，已开启的用户还会看到一个永远装不上的更新 | `updates` 检查长句增强按固定条目安装，不需要 GitHub 给出日期；检查更新时不再问 GitHub，也就不会提示装不上的更新 | 真机上开启长句增强，从魔搭下载约 384 MB 后生效 |
| `V2-DL-12` 服务器在下载中途断开（魔搭曾在 384 MB 的长句增强下到 156 MB 时以正常结束的方式断开），下载换了来源或从头重下 | `local-asr` 的 `checkSources` 检查断开后先用 Range 从同一来源接着下，声明了长度和没声明长度的断开都算；只有一次没带来新字节才换来源 | 真机上见 INVARIANTS「2.1：先从魔搭下载」第 4 步 |
| `V2-DL-13` 速度规则只看 100 KB/s：国内弱网的人被送到更慢的 GitHub 且不再回来，国外的人在 1 MB/s 以下的魔搭上下几百 MB | 同一测试检查 5 MB 以上的文件第一个来源 10 秒内低于 1 MB/s 时，下一个来源有约 5 秒接着同一个部分文件下，两者谁快谁下完，只比较一次；小文件不比较；大小头与固定大小不符的来源在正文到达前就停下 | — |
| `V2-DL-14` 魔搭没有更新版本时顺带问 GitHub，GitHub 在国内只给几十 KB/s，检查更新的结果跟着等；万象词库的检查也一样 | `updates` 检查此时 GitHub 只有几秒，到时按魔搭的结果显示；万象词库的检查最多等 15 秒 | — |
| `V2-DL-15` 本机模型的运行环境让 uv 自己从 GitHub 下载 Python、从 PyPI 下载组件，在国内很慢或下不来 | `local-asr` 的 `checkUVMirrors` 检查第一次用魔搭的 Python 和阿里云的 PyPI 镜像（15 秒没反应就放弃），失败后用原来的来源再试一次，锁文件的哈希两次都要求；取消时不再试第二次 | 真机上见 INVARIANTS「2.1：先从魔搭下载」第 1 步 |
| `V2.1-R1-1` 个人词典从来没交给本机 Qwen：固定的 qwen3-asr-mlx 0.1.0 的 transcribe() 没有 context 参数，worker 按 `V2-W7-1` 不传，加了词照样认错。改为固定 qwen3-asr-mlx 0.3.0（mlx、mlx-metal 0.33.0，其余包不变），它写明 context，个人词随每次识别送达。锁文件仍用带哈希的 `uv pip compile` 生成，按同样参数重新生成旧文件逐字节一致。已装 0.1.0 运行环境的标记与新锁文件不符，模型只算已下载、显示「完成安装」；点按后在旁边装好新环境再整体换入，模型文件不重下。macOS 26 起 MLX 的 Metal 包更大，运行组件估计从约 90 MB 改为约 140 MB | `local-asr` 的锁文件格式检查；`WorkerProperties.py` 检查写明 context 时收到个人词；`checkUpgrade` 检查别的锁文件装出的运行环境不算装好 | 从 2.0.x 升级后点一次「完成安装」，只下载运行组件；真实语音见 [本机听写的麦克风与 Qwen 个人词](INVARIANTS.md#本机听写的麦克风与-qwen-个人词) |
| `V2.1-R1-2` 交给 Qwen 的个人词太多：旧代码用「Vocabulary: …」送最早的 100 个词（每个截到 128 字），新加的词轮不到，列表一长认对的反而少，每次识别也更慢。1.7B 4-bit 实测 13 个生僻词共 15 处：英文列表约 90 字时认对 6 处、约 200 字时 2 处；中文一句约 80 字和约 145 字时都认对 8 处；不带词 0 处。关掉重复惩罚重测，结果逐字相同。现在用一句中文「以下是可能出现的词：……。」，整句不超过 150 字，放不下的长词跳过、后面的短词照放。1.7B（4-bit、8-bit）只在词典里有默认两个词以外的手写词、或有听写后改正过的词时才带这句，而且不放打字学到的词；0.6B 手写、改正过和学到的词都放。先放手写的词（最近添加的先），再放改正过的（最近的先），最后是学到的（最常用的先），每个词一次。长录音切成 30 秒左右的几段，每段都带词。36 分钟没有这些生僻词的合成语音上，带一句 150 字的词时 1.7B 错字 2.6%、不带 2.7%，对上的标点从 82% 降到 78%，识别慢约 8% | `local-asr` 的 `QwenVocabulary.check` 用随机词典检查最新优先、保持顺序、整句不超过 150 字、轮到时放得下的词不漏；再查四种组合：1.7B 只有默认两个词（大小写不论）和学到的词时不带，有自己的手写词时带手写的词、不带学到的，有改正过的词时带上它，0.6B 三种都带、每词一次；放不下时按手写、改正过、学到的先后 | 真机说含生僻人名和自造产品名的话，按词典的写法填入 |
| `V2.1-R1-3` 带个人词时，没有说话的录音（轻点、呼吸、环境声）Qwen 常把词表念出来，如「Momonga, Momonga.」或整句「以下是可能出现的词：小飞鼠、Momonga。」，只有默认两个词也会；1.7B 还把「嗯」认成「N.」。现在结果像在念词表时（含引导语、含词典里的词、只由提示里相邻的两个字组成，或词典有中文而结果只是三个以内的英文词），不带词再识别一遍，两次读成拼音后不像就用第二次；含 8 个以上提示里没有的汉字的句子直接采用，不多识别。关掉重复惩罚后用真实模型重测 20 段安静、噪声、「嗯」和真正重复的话，以及 19 句正常说话，各带默认两个词和 150 字一句：1.7B 念出词表 11 次、0.6B 29 次，全部拦下；正常说话只有「Okay.」多识别一遍，结果不变 | `local-asr` 的 `QwenVocabulary.check` 用真实模型念词表和正常说话的输出逐条检查，`soundAlike` 检查同音字相像、词表和空结果不像；`checkVocabularyEcho` 用替身 Qwen 检查念词表时返回空、同音时保留词典写法、短词保留、整句只识别一次 | 真机轻点快捷键不说话、只说「嗯」「好的」，不应填入词典里的词 |
| `V2.1-R1-4` 本机 Qwen 偶尔把同一句写个不停（见 `V2-L-4`），要写到上限才停：每秒录音 50 个词元，30 秒一段在 M4 上要 40 到 60 秒，M1 上更久，之后才带重复惩罚再识别一次。现在第一次识别最多每秒 30 个词元（至少 64 个），用满了就像陷入循环一样再识别一次，循环提前约四成结束。用 macOS 的语音朗读 Qwen3-ASR 支持的 27 种语言（另外 3 种没有语音），正常和最快语速下，最多的希腊语每秒 23 个词元、印地语 21 个，其余不超过 11 个，中文、粤语和英文不超过 7 个；36 分钟的合成语音按 30 秒切段，没有一段用满 | `local-asr` 的 `WorkerProperties.py` 用 1 秒和 4 秒的录音检查第一次的上限正好是 64 和 120 个词元，用满时再识别一次并拿到完整结果，读不出时长的录音保留默认上限 | 真机用最快的语速念 30 秒以上的中文和英文，文字完整、末尾不缺 |
| `V2.1-R1-5` 没人说话时（安静、底噪、风扇、呼吸），本机 Qwen 不带个人词也会写出一个词：1.7B 写「I.」或「porque.」，0.6B 写「The.」，轻点快捷键就填进文档。0.3.0 能判断语言，可这些结果标的是英语或西班牙语，标成没有语言的都已是空结果。现在一段录音里没有哪个 0.1 秒达到说话的音量（连续听写 30 秒无声自动停止用的同一个标准）时，三个词以内的结果不填入，一个汉字算一个词。测试中这些录音都没达到这个音量，最轻的说话「嗯」也有 3 个 0.1 秒超过；键盘声和较响的噪声会超过，仍可能写出字，如 1.7B 把键盘声写成「I'm in the bathroom.」 | `local-asr` 的 `checkQuietPieces` 用静音、底噪和说话检查只在没达到说话音量时丢掉三个词以内的结果、四个词以上照留，并检查词数：汉字一字一个，英文和数字一词一个 | 真机在安静的房间里轻点快捷键不说话，或按住几秒只呼吸，不填入任何字；轻声说「嗯」「好的」照常填入 |
| `V2.1-R1-6` 本机 Qwen 识别时内存越占越多，2.0.x 起就这样：MLX 默认把用完的显存块留着备用，占满 GPU 工作集的 95%（16 GB 的 Mac 上是 11.25 GiB）才开始归还；Qwen3-ASR 每读一个词元就新建一块稍大的缓存，旧块太小再也用不上，一段读完才清掉。实测 1.7B 4-bit 的 worker 读英文朗读到 5.3 GiB，读 41.5 秒语速很快的中文到 6.2 GiB，一段读到循环（同几个字反复）时到 11.4 GiB；held-out 实验里 worker 最高 12 到 13 GB。现在 worker 载入 Qwen 后、第一次识别前把 MLX 的缓存上限设为 0，用完的块立刻归还；Whisper 没有测过，保持默认。实测时每种设置用一个新 worker，每次识别的文字都与改动前相同。两段共 18 分钟的英文朗读和一段 11 秒的中文：worker 最高内存 1.7B 4-bit 从 5.3 GiB 降到 2.9 GiB，0.6B 从 4.1 降到 2.0，1.7B 8-bit 从 6.0 降到 3.7，2.0.4 用的 qwen3-asr-mlx 0.1.0 从 5.7 降到 2.9。41.5 秒的快中文从 6.2 降到 2.8，一段 5 分钟、第一段读到循环的中文对话从 11.4 降到 2.8。不循环时读的时间有快有慢，从快 6% 到慢 6%，11 秒那段从快 0.15 秒到慢 0.07 秒；读到循环的那一段快了 20% 到 36% | `local-asr` 的 `WorkerProperties.py` 用替身 MLX 记下缓存上限：Qwen 每次识别时检查上限是 0，载入后最先设好、只设一次；Whisper 不设 | 见 [本机 Qwen 的内存](INVARIANTS.md#本机-qwen-的内存) |
| `V2.1-FI-1` 首次点「启用小飞鼠」后要等约 17 秒才出现系统提示：先用约 10 秒编译万象词库，之后才向 macOS 申请。现在词库在申请的同时编译，编好之前「正在启用…」不变、也不选中小飞鼠；被拒绝、超时、重试或关掉向导都不打断编译，也不会编第二次；重新打开应用前先等它编完。编好的文件先放在一旁，再逐个整体换入 `Rime/build`，macOS 若提前启动了输入法，它只会读到完整的旧文件或新文件，编好后再请它重新部署 | `core` 的 `SetupProperties.dictionaryWhileAsking` 用可控的词库检查申请不等词库、允许后编好前不选中、迟到的允许、失败、重试和重新打开，以及整体换入时读着旧文件的进程读完旧文件 | 真机全新安装：点「启用小飞鼠」后约 3 到 5 秒出现系统提示；允许后不久小飞鼠成为当前输入法，打字有万象的候选 |
| `V2.1-FI-2` 首次设置时点「打开语音输入」，macOS 的麦克风提示和「登录项已添加」通知同时出现，通知一直留在右上角 | `lifecycle` 的 `LoginItem.target` 检查：在向导里打开语音输入时登录项等向导关闭再添加；关闭语音输入、在设置里打开都立刻生效；启动时照常跟随 | 真机全新安装：麦克风那一步没有「登录项已添加」，点「完成」后才出现 |
| `V2.1-RM15-1` 听写填入后马上切到别的软件，输入法崩溃一次（真机 40 次里 1 次）。询问输入框长度时 macOS 会先处理「离开输入框」，而 `x?.length = 询问()` 这种写法在询问期间一直占着 `x`，两边同时使用就退出。2.0.3 只有开发者版的打字记录有，2.1 的听写更正也有 | `controller` 的打字记录和听写更正检查：在询问长度的当中离开输入框，或离开后立刻开始下一次听写，不崩溃，也不把长度记到下一次上。询问一律先存到局部变量，再写回 | 真机：说完马上切换软件至少 100 次，没有新的崩溃报告 |

## 输入源恢复的反例与局部证明

在模拟环境中从 ABC 临时切到小飞鼠。听写 A 已写出标记，B 请求替换 A。清除旧标记时，编辑器回调又发起 C。原先 B 把 ABC 存在局部变量里，C 只看到当前的小飞鼠。B 随即因过期返回，取消 C 后用户停留在错误输入源。原版在这个顺序下返回了简体小飞鼠的标识，违反了 C 应继承 ABC 的断言。

设恢复权指「一个会话可决定何时把临时输入源切回去」。在主队列串行处理请求、只允许在外部回调处重入、读取当前输入源不触发新的准备请求的条件下，可对以下转移归纳。

1. 初始状态没有活动会话和待恢复会话。
2. 结束 A 先移除活动会话。需要恢复时，在回复或清理标记之前把 A 放进唯一的 `pendingRestore` 槽。没有待恢复来源时槽为空。
3. 仅当当前来源仍为原会话借用的输入源时，新会话才继承恢复权。期间若嵌套准备 C，外层 B 会发现 `latestPrepare` 已更新并返回。旧会话恢复前必须核对对象身份，因此不能取走 C 的恢复权。
4. 立即恢复和提交后的延迟恢复共用同一操作。只有当前无活动会话且槽仍由目标会话占有时，才能先清空该槽，再核对当前输入源仍与借用的标识完全一致。过期回调无法重复消费该槽。清空后再看该会话是否切回：关闭“听写后切回原来的输入法”时不切换，原来是小飞鼠的另一种模式时除外。
5. 收到其他输入源的切换通知时，撤销尚未执行的恢复。已请求系统切回时，只有仍报告原借用模式、未观察到其他来源和新激活、距请求不足 250 毫秒时，才可将恢复目标交给下一轮。此记录本身不能发起切换。

每个转移都保持恢复权至多一份。该结论只约束应用内的所有权交接。系统可能拒绝选源。用户重新选择同一标识且没有可观察的切换通知时，无法仅凭最终标识辨别用户意图。

`IntegratedProperties.checkIntegrated` 用 3 种原输入源、4 种结束时机、两种行内预览设置及是否另选第三方来源验证 48 个组合，再乘以前后两个会话是否切回的 5 种设置组合，共 240 个。另从草稿、刷新、重放、清除、失活与换代理中选取连续 3 步，逐步比对两端的标记、丢失通知和是否有误提交，共 216 条短序列。`BridgeProperties` 交叉检验 4 种代理更换时机和 4 种终稿结果。均使用隔离的输入源和编辑器替身。
