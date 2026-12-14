# 预览候选的验证与交付

2026-12-14 大附件候选 **1.1.14（124）**。原有临时附件超过 32 MiB 会直接失败。WebKit 对照实验中，50 MiB 链接点击后立即撤销，两次都在首块之前读取失败，保留链接的两次都读完。候选延后正在读取的链接撤销，使用逐块确认和临时文件写入，交付前核对实际文件大小。Windows WebKit 附件 33/33 和诊断 11/11 通过，覆盖 25、30、50、100、200 MiB 各加 3 字节的完整性比对。iOS 16.2 真机仍需验证，尤其是下载后的分享和另存。

1.1.13（123）的隔离 CI 49307284061 未分配到 macOS 主机，未执行构建，也未生成 IPA。1.1.12 现场抓包 `Stream-2026-12-14 20_49_21.har` 含 3 次附件下载点击（2 次 DOCX、1 次 BIN）；脱敏页面诊断记录过一次“下载文件失败”，并出现一次临时读取启动，但旧诊断没有读取/写缓存终态，无法仅凭该包断言每次失败的同一原因。真实 WebKit 复现了网页同一调用栈立即移除并 `revokeObjectURL` 的临时下载链接会读失败或被取消。桥接现在先用 `new Request(url)` 启动读取，再在微任务中决定是否原位挂载；普通 HTTP 导航仍由 WebKit 原生下载接管。诊断新增菜单动作、local/http link、read/decode/save 及毫秒时间戳，保存成功和失败可以与抓包对齐。

本地验证：认证 Node 三套、版本单测 5/5、WebKit 诊断 11/11、即时撤销下载 2/2、现有桥接回归已跑到 26 项通过，最后一项导航回归单独通过；组合注入旧系统认证桥、文件诊断和文件桥，100/100 个二进制临时文件逐一校验通过。Windows 无 Xcode，Swift XCTest、Release IPA 和 iOS 16.2 真机未验证，等待隔离 macOS CI。

2026-12-14 当前交付候选为 **1.1.10（120）**，提交 `a550e2a023331339555a15dffac3782d4fa73897`。[隔离 CI 49183996097](https://github.com/shine85/muse-ios-shell/actions/runs/49183996097) 成功。已核对 [未签名 IPA](../build/preview-validation-a550e2a/MuseShell-preview-validation-unsigned.ipa) 与[验证记录](../build/preview-validation-a550e2a/verification.json)，文件 587304 字节，arm64，最低 iOS 16.0，SHA256 `d72eff0622e15df73cf25ea566cd6385ea7f47ed4210c56226507cf913692280`。两个 ZIP 的摘要均匹配 GitHub 记录。

1.1.5 真机的 Word 阅读区高度仅 241px。1.1.6 增至 498px，截图可见表格与结尾，但纸宽仅 362px，文档高约 528px，底边仍被裁切。本次缩小纸张外侧留白，按缩放前的末页间距计算总高度，重新排版时也为网页自带滚动条的阅读区保留位置。直接点对话中的 Word 即可预览。

本地 WebKit 布局 20/20，覆盖手机宽度、桌面缩放及三种滚动样式。附件桥 25/25，诊断并行首跑 9/10，短暂下载失败提示用例未捕获事件，单独重跑整套 10/10。1.1.7 与 1.1.8 的缩放测试无法通过外框换算断言，1.1.9 单次截图只出现纸张上部。1.1.10 在 5 秒内检查实际画面，要求纸张、表格、结尾、底边同时可见，并保留点击命中测试。

iOS 18.5 模拟器的 41 项 XCTest 全部通过，跳过 0 项，认证回归及 Release 设备构建成功。[模拟器测试截图](../build/preview-validation-a550e2a/ios-word.png) 中 422 点阅读区内纸宽 406 点，左右各 8 点，下方留白 30 点。颜色标记仅用于测试。2026-12-14，用户确认 1.1.10（120）真机直接预览 Word 显示正常。

另查 1.1.6（116）的 iOS 16.2 能耗报告。系统在 245 秒内记录 45,001 次唤醒，平均每秒 184 次，超过每秒 150 次的阈值。系统未采取终止操作。同一时段的页面诊断包含 Word 预览，但采样未定位到具体的唤醒来源。本地 WebKit 对比两个版本，在手机宽度及桌面缩放场景下，静置 5 秒内主页面最多重排 1 次、Word 子页面最多重排 3 次。该测试只统计预览脚本执行次数，1.1.10 真机唤醒频率仍未知。

2026-12-13 历史交付候选：**1.1.5（115）**，提交 d2edb1828d0dce46b61fafd6f67e8c265110afd5，隔离 CI 49002808314 全部成功。IPA：[MuseShell-preview-validation-unsigned.ipa](../build/preview-validation-d2edb18/MuseShell-preview-validation-unsigned.ipa)，586263 字节，SHA256 210f5fe638338d1f05ab03ee01a1f4caa120db4d19252dd2ae7262e757b455b9。已核对 Bundle 版本/build、arm64、最低 iOS16.0、无签名；需按用户既有方式签名安装。candidate/evidence 两 ZIP 摘要均与 GitHub digest 一致，原始日志和 xcresult 均已保存；[verification.json](../build/preview-validation-d2edb18/verification.json) 记录完整交付核验。

39 个唯一 XCTest 与该版本源码逐项一致，失败0、跳过0；新增完整生产 WebView 的 Word 适宽与末段可达用例耗时0.600秒通过，三套原生认证及 Release 设备构建通过。前轮新增UIHosting夹具为0×0，已通过scene、显式尺寸及宿主尺寸断言修正；原Word断言保留。用户确认上一包de067fa的Word没有改善，本候选实际iPhone效果仍待验收。视频、下载正常，当前无“出错了，重试”；本轮不改这些请求链路及UA/认证。

本轮用两段生产脚本组合复现：仅带 docx-container 的父容器没有被 PreviewLayout 顶层根选择器识别，iframe 高度停在 248px；补齐识别后，旧菜单兼容 CSS 又把 iframe 强制为视口宽度，覆盖布局脚本按容器算出的 390px。现将 docx-container 纳入布局根，删除旧菜单脚本的 Word 尺寸 CSS 和子 iframe 泛化 zoom，让 PreviewLayout 统一负责预览布局。已有 Word 高度、flex 恢复和文档重写处理继续保留。

新回归已观察两阶段失败后通过，完整 WebKit 布局 14/14、桥接 25/25、诊断 10/10、认证 Node 三套、版本单测 5/5 通过，独立只读复核无阻塞。菜单和错误报告直接读取 Bundle 版本与 build；三套构建工作流拒绝相对父提交复用或降低任一版本字段，同 SHA 的失败重跑仍属同一候选。构建保留既有警告，不等于零警告；iOS18.5模拟器结果不代替iOS16.2真机Word验收。

2026-12-12 历史候选：`8b039985d12d968a35472bb4bc678a18948ae5b8`，隔离 CI run `48963090887` 全部成功。IPA：[MuseShell-preview-validation-unsigned.ipa](../build/preview-validation-8b03998/MuseShell-preview-validation-unsigned.ipa)，585214 字节，SHA256 `73a1dc265430e76eeca3f0033ff687f624853633230ab6c74b01f86cd9589492`；arm64、最低 iOS 16.0、未签名，需用用户既有签名方式安装。37 个唯一 XCTest 与源码逐项相等，失败 0、跳过 0；三套 Node/三套原生认证及 Release 设备构建通过。两个原始 artifact ZIP 摘要与 GitHub digest 一致；IPA 与包内 SHA256SUMS 及 candidate.txt 匹配。证据：[verification.json](../build/preview-validation-8b03998/verification.json)、同目录 CI/模拟器/设备日志、原始 ZIP 与 xcresult。构建仍有既有警告，不等于零警告；iOS 16.2 真机未验收。

本次下载修复：真实 WebKit 复现隐藏临时 `<a download>` 被当成原位来源、移除后取消 blob 读取。现在来源判断由 `canMount` 统一用于读取、HTTP 来源认领和已有阅读区布局：隐藏、透明或零尺寸来源使用已有补充阅读页，正常离屏附件与重新设为可见的子容器仍原位展示；离开来源页面仍清理对应预览。新增 WKWebView 集成用例已实际读取七种临时链接文件并验证 pagehide 清理；本地完整 WebKit 桥接 25/25、布局 11/11、诊断 10/10 与认证三套通过，独立复审通过。该修复不等于已证明用户每次下载失败都由此引起；即时释放 blob URL、真实 Muse 下载、视频黑屏和 token 401 仍需分别验收。候选继续包含下述 Word 布局修复，UA、认证和 HTTP 请求路由未改。

2026-12-12 上一可安装候选：提交 `3978489e3fc37a50bef92d2df5184a886ceb06b6` 的隔离 CI run `48950450863` 成功（36 项 XCTest、认证 Node/原生回归及 iOS 16.0 arm64 设备构建）。候选包含 Word 布局修复、媒体/下载故障诊断，以及仅从 HTTP 失败响应导出已观测白名单错误码的修正。IPA：[MuseShell-preview-validation-unsigned.ipa](../build/preview-validation-3978489/MuseShell-preview-validation-3978489e3fc37a50bef92d2df5184a886ceb06b6-1/MuseShell-preview-validation-unsigned.ipa)，585011 字节，SHA256 `e5f43affbdb2c6eb4b18e124a523c31938f6332f3c93e35e9548df7c48d3b330`；Mach-O 为 arm64、最低 iOS 16.0、无代码签名和 provisioning profile。须用用户现有签名方式签名后安装。此候选尚无 iOS 16.2 真机验收；下载和视频仅补齐可关联诊断，不能据 CI 声称真实 Muse 资源已修复。认证日志里的 token HTTP 401 仍是服务端真实拒绝，白名单分类不会把失败转成成功，也不改 UA、请求或重试行为。下载完整 XCTest 和设备构建日志见同目录 `preview-validation-results-.../`；工作流上传记录确认 run 成功。

2026-12-12 15:00 认证故障复核：`诊断/museshell-debug-1797054988.txt` 的页面错误报告显示 `/api/auth/check` 返回 200，而 `/api/hatch/token` 多次返回 401；同一报告的原生桥接事件也记录该 token 请求从收到响应头到结束均为 401，页面收到相同状态。现有证据证明客户端桥接没有把成功响应改成失败，但请求是否缺少服务端所需上下文、服务端 VM/session 绑定状态，以及网络出口因素均未证明。该报告没有导出响应错误码；`hatch_vm_auth_no_match` 是其他抓包中见过的服务端码，不能移植认定为这次错误原因。截图里的换节点建议只是个案，不据此改节点、UA、认证请求或添加重试。


2026-12-12 媒体 / 下载报告审查：`诊断/museshell-debug-1797054133.txt` 的视频两次到达 `loadeddata`、`canplay` 与 `playing` 后暂停，没有 `waiting`、`stalled` 或 `error`；报告里 8 个无 URL 的 fetch TypeError 与 4 个 JSON 403 不能关联到媒体或文件。`诊断/museshell-debug-1797054988.txt` 的附件事件仅有 8 个 token fetch 401，未包含 click、WKDownload 或 media 事件。HAR 未在当前诊断目录，已有内容也无视频/附件资源请求。因此目前没有证据可以判定下载或视频在哪一层失败。现有下载按 WebKit 原始 `WKDownload` 接管，记录响应状态和 `finished`/`failed` 终态（`MuseShell/FileDownloads.swift`）；不要因页面提示直接改为 JS 二次 fetch 或播放器路由。

下一次现场收集：安装含 Word 布局修复候选后，Word 下载失败时立即导出报告，检查 `filePreviewDiagnostics.events` 中 click、`wk-download` response/status 与终态；视频黑屏时导出 `frames[].nodes[].mediaErrorCode/readyState/networkState/paused` 及 `source: media` 状态，并将同一报告里的 fetch/XHR 网络事件按时间与计数对照。若这些失败状态仍未出现，记录报告 `diagnosticsVersion`、候选 SHA 与复现步骤；不要从无资源事件的 HAR 外推。

2026-12-12 交付：提交 `a79a5a0022cb90f63458fab75f9c3cd6ae8fb284` 的隔离 CI run `48933678090` 已全绿。36 项 XCTest、三套 Node/三套原生认证、iOS 16.0 arm64 未签名设备构建、打包和证据上传全部成功；上一轮唯一的 `evaluateJavaScript` 测试夹具类型错误已修正。新 IPA 位于 `build/preview-validation-a79a5a0/MuseShell-preview-validation-a79a5a0-unsigned.ipa`，584562 字节，SHA256 `dc665d06e017f928fdcffd066b46bef9ba075ed8ee77e58ab072adf3c980bd4a`。

2026-12-12 进展：用户确认安装的是 `04e2ee6` 附件诊断 IPA，PDF 正常；两份新报告显示 Word 的 27 段已渲染，但 816×1056 的纸张在 430 像素 frame 内左移至 x=-193，frame 高度仅 71/147。离线 WebKit 复现了同源 iframe 通过 `document.open/write` 替换文档后，旧安装标记保留而监听失效的问题。当前修改按实际文档根重建布局观察，Word frame 按适配后的内容高度更新，并限制外框不超过预览根；网页自有缩放与沙盒内部布局继续保留。布局 11/11、附件桥 13/13、诊断 10/10 和三套认证 Node 回归通过；隔离 CI 首轮已执行 36 项原生测试，其中 35 项通过，唯一失败是测试表达式把 `appendChild` 返回的 DOM 节点交给 `evaluateJavaScript`，不是应用断言失败，已改为显式返回布尔值。

本轮新增媒体/下载取证：诊断记录 video/audio 的固定播放阶段、readyState/networkState、媒体错误码，以及短暂“下载文件失败”提示；页面结构快照记录媒体节点的尺寸和布尔状态，但不记录地址、正文、文件名或响应内容。监听在动态 document.open/write 后重新挂载；WKDownload 缺失传输或未生成目标文件时记录失败。该改动只扩大诊断，不改变 UA、认证、Cookie、播放请求或下载路由。

新抓包 `Stream-2026-12-12 09_35_25.har` 只有 5 条 auth/token/wake 记录，没有文件或视频资源请求。auth-check 为 `ok=true`，三次 wake 为 `wake_requested`；token 条目标记状态 0，但 Brotli 解压后实际包含 token/notary_token 字段，不能将该标记解释为认证失败。未重放请求或输出凭据。用户同时反馈文件下载与视频预览失败，这两项仍待确定具体失败环节，不能用 Word 布局修复代替验收。

版本关系：`04e2ee6` 包含 build 155 基础及后续附件预览/诊断。当前仍为 WKWebView，认证核心与固定 UA 未变；Safari 环境和官方许可并未完成切换或确认，相关咨询草稿未发送。

状态：2026-12-11 候选 `03c9f8ac9083e02bcc87db881d690242aa98f335` 已在隔离分支通过完整 CI，安装包与测试证据已下载核验。32 项 XCTest 全部通过，失败 0、跳过 0；三套 Node 与三套原生认证回归、Release 设备构建、打包及上传均成功。iOS 16.2 真机与真实 Muse 附件仍未验收。

用户随后反馈 PDF、TXT、XLSX 可预览，Word 示例仅标题；App 内 Muse 下载提示“下载文件失败”，原文件无法取得。原诊断只含认证数据，尚不能判定网页 renderer、文件生成或下载哪一层失败。新增附件诊断候选 `04e2ee6` 已通过全部 34 项 XCTest（含新增两项）、三套 Node/三套原生认证回归、设备构建和 IPA 校验；原候选仍供对照，Word 未修复。

诊断候选的真机步骤：打开同一个 Word 示例并保持预览，点击一次下载，立即用齿轮中的原有“页面错误”入口导出。新报告必须包含 `filePreviewDiagnostics` 与 `fileSnapshotAvailable: true`；它只记录固定状态/MIME标签和几何，不需要手动保存原文件。失败 toast 即使消失，网络事件仍会留在有界内存记录中。拿到该报告后再按实际失败环节修复，不用认证日志或截图猜缩放。

## 当前 Word 诊断候选

| 项目 | 结果 |
| --- | --- |
| 构建提交 | `04e2ee6835be8dba13ee0a44cd84b2d7b29e833c` |
| CI | run `48761547139` / attempt 1，全部 success |
| 原生测试 | 34 个唯一测试，失败 0、跳过 0；日志逐项与源码比对 |
| 本地 WebKit | 新诊断 7/7、既有桥接 13/13、布局 7/7 |
| IPA | [MuseShell-word-diagnostics-unsigned.ipa](../build/word-diagnostics-04e2ee6/MuseShell-word-diagnostics-unsigned.ipa)，582078 字节 |
| IPA SHA256 | `f84e5a80373fb0119c46fc92811e03ead6a07835acbece1d4bbe9fca44c1475d` |
| 二进制 | arm64、最低 iOS 16.0、未签名 |
| 证据 | [verification.json](../build/word-diagnostics-04e2ee6/verification.json)、原始 artifact ZIP、candidate.txt、SHA256SUMS.txt、CI/模拟器/设备日志 |

两个 artifact ZIP 的 SHA256 与 GitHub digest 一致，IPA 与包内清单及本地交付副本一致。本地交付为同一 IPA 重命名；`original-SHA256SUMS.txt` 保留下载时的原始文件名。独立复核发现并已回归修正诊断注入顺序活性误报和吞未处理 fetch 拒绝的问题；未改认证/UA/预览渲染实现。已推送范围仍仅验证分支，main 保持 `1de5038`，未发布 Release/tag。真机实际故障未复现于夹具，候选目的仅为补齐证据。

## 已核验候选

| 项目 | 结果 |
| --- | --- |
| CI | [48731504758 / attempt 1](https://github.com/shine85/muse-ios-shell/actions/runs/48731504758)，success |
| 构建提交 | `03c9f8ac9083e02bcc87db881d690242aa98f335` |
| 原生测试 | Document 6、Download 6、Presentation 4、Loopback 1、PDF 14、Popup 1，共 32 项 |
| IPA | [MuseShell-preview-validation-unsigned.ipa](../build/preview-03c9f8a/MuseShell-preview-validation-unsigned.ipa)，569515 字节 |
| IPA SHA256 | `f9253c7d59b2e747d16fe524e1f9ada8edd7dd0467524ea751f3c4f2ab23d595` |
| 二进制 | arm64；Info.plist 与 Mach-O 均为最低 iOS 16.0；无代码签名或描述文件 |
| 证据 | [verification.json](../build/preview-03c9f8a/verification.json)、candidate.txt、SHA256SUMS.txt、CI/模拟器/设备构建日志，以及两个原始 artifact ZIP |

候选与证据 ZIP 的 SHA256 均与 GitHub artifact digest 一致；IPA SHA256 与包内清单一致，candidate.txt 的提交、run、attempt 和最低系统版本均匹配。32 个唯一测试名与候选源码逐项相等，未将重复执行计为新增测试。构建日志仍有既有警告；通过不代表零警告。

本轮补齐失败导航后关闭 popup 的来源清理：旧实现由真实 WKWebView 弱引用释放回归测出失败，修复后同一回归通过；关闭 popup 仍保留聊天。HTTP 下载继续沿用原 WKDownload，POST、重定向与 Cookie 回归通过。文档后续提交不改变上述构建提交，验收以 candidate.txt 的 SHA 为准。

## 自动验证

`.github/workflows/preview-validation.yml` 由 `codex/preview-validation` 分支 push 或手动触发，权限为 `contents: read`，不创建 Release/tag、不修改远端文件。固定 Xcode 16.4 与 iPhone 16 / iOS 18.5 模拟器；工具链或设备缺失会明确失败，不能把现代模拟器结果当 iOS 16.2 验收。

1. 执行现有三套认证 Node 回归。
2. 执行三套共享 HTTP 夹具的原生认证回归，再由 XcodeGen 生成项目，串行执行全部 `MuseShellTests`（当前 43 项），单测最长 60 秒，保存 `.xcresult` 与日志。模拟器使用 `PREVIEW_TEST_HOST` 编译条件，宿主不加载 Muse 官网；测试仅使用本地夹具。
3. 不设置该条件，构建最低 iOS 16.0 的 Release arm64 设备包。
4. 上传未签名 IPA、SHA256SUMS、构建 SHA/运行编号与测试证据，保留 14 天；任一步失败不会交付 IPA。

本地候选位于 `codex/preview-validation`。用户已明确授权提交、推送该分支并跟进隔离 CI；候选仅包含应用预览代码、测试、项目配置、本工作流和关联文档。BK、tmp、memory、旧代理交接和其他无关文件不纳入提交。远端 main 的发布工作流不用于此次试验。

## iOS 16.2 真机验收

上述自动校验已完成；未签名 IPA 需使用用户既有签名方式，不能直接安装。使用无隐私测试附件在实际 Muse 对话逐项记录“通过/失败/未测”、设备/iOS/构建 SHA。

| 项目 | 验收操作与标准 |
| --- | --- |
| PDF | 至少三页且包含宽页/旋转页；末页可达，窄屏适宽，横竖屏切换后保留位置，双指缩放可用，关闭回原聊天 |
| 文本 | UTF-8 中文、长行、长文档、源码/Markdown 只读，内容不执行，阅读区可滚动 |
| Office/CSV | 分别实际打开 DOCX、XLSX、PPTX、CSV；记录系统能否解码、分页/表格显示及触摸行为，不能只用 canPreview 判定成功 |
| 现有 viewer | 网页图片/媒体、表格和已有 Office viewer 仍可操作，跨源内容只限制外框 |
| 原位与补充页 | 有明确来源在原附件旁显示；无来源明确使用补充阅读页，关闭后保留对话和 popup |
| 并发与失效 | 同名附件隔离；不同 frame/同 URL/POST 来源不串；取消、关闭、来源移除和切换对话后迟到结果不复活 |
| 生命周期 | 分享期间文件保持可读；阅读与分享结束后释放模块持有的临时缓存；不要求先保存到“文件”App |
| 大文件 | 下载 25、30、50、100、200 MiB 附件，确认“分享或另存”可用、保存后字节与电脑一致，取消后无残留或误分享 |
| 错误 | 损坏/加密/空文档、下载失败和超出 512 MiB 的 blob/data 明确失败；Office 系统错误真实可见 |
| 登录回归 | 官方网页交互登录、刷新、切后台、强退重开、跨日恢复与对话可用；不靠导入旧 Cookie 判为登录成功 |

Quick Look 文件字节会自动临时缓存，原位展示不等于不发生网络传输。Office 原始文件的完整显示通常要等缓存可用；网页已有 renderer 可按自身行为加载。HTTP 不经过 base64 桥。

验收记录使用以下格式；未操作的项目保持“未测”，不能用 CI 结果代填真机结果：

| 设备 / iOS | 候选提交 / IPA SHA256 | 附件类型 / 操作 | 结果 | 现象与复现步骤 |
| --- | --- | --- | --- | --- |
| 待填写 | 待填写 | 待填写 | 未测 | 待填写 |

任何“串附件、关闭后复活、分享时缓存被清理、PDF 末页不可达或手势冲突”失败都先修复再跑 CI；本轮不自动发布。修复问题后只重跑受影响检查与必要回归，不重复扩大范围。

## 条款确认

咨询草稿见 `docs/muse-official-consultation.md`，尚未发送。须由官方确认旧 WebKit POST 转发、请求头与 Cookie 同步等现有行为是否允许；得到答复前保持现有稳定链路，不宣称获得授权。若官方不允许某条链路，按明确要求移除/替换后重新验证；只有官方提供正式集成契约时才接 OAuth/SDK，不能猜测接口。
