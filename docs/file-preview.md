# App 内在线附件预览

2026-12-12 19:29 现场后续：用户确认视频目前不黑屏；Word 直接预览仍在第二节后截断，点击下载后的原生阅读页完整。新报告的 27 段内容仍存在，Word 内容高 538.83px，而子 iframe viewport 高仅 248px；父外框 884×508.97px。真实 WebKit 中使用 248px 高的 column flex 容器和已有 viewer 缩放，复现了 iframe 已设 539px 高却被收缩到 248px 的同组几何。当前仅让已识别、可读取的 Word iframe 保留内容高度，不再被 flex 收缩；同一 iframe 切回普通内容时恢复原样式及优先级，已有 viewer 缩放和工具栏保持。回归先红后绿，WebKit 布局 13/13、桥接 25/25、诊断 10/10、认证 Node 三套通过；新增真实 WK 回归待隔离 CI，不代表 iOS 16.2 现场已验收。

同份报告的 token 两次返回 200，WebSocket 先有 4008/1006 关闭，随后重新 opened；报告不含关闭原因正文及完整请求上下文，不能据此断言间歇“出错了，重试”的根因或已修复。本轮不猜测更换认证、节点或添加重试。报告只标 build=1，没有源码 SHA，无法独立确认对应哪个候选包。

2026-12-12 最新候选 `8b039985d12d968a35472bb4bc678a18948ae5b8` 已通过隔离 CI run `48963090887`：37 项 XCTest、认证回归及设备构建全部通过。隐藏临时下载链接不再创建依赖其生命周期的原位阅读区，移除辅助链接不会因此取消文件读取；自动缓存后进入已有补充阅读页。来源是否可挂载由同一判断供 blob/data、HTTP 来源认领和阅读区布局使用，覆盖 CSS 隐藏、祖先透明和零尺寸来源；正常离屏附件仍保留原位。真实 WebKit 桥接 25/25、布局 11/11、诊断 10/10，新增七种来源的 WKWebView 实际读取与清理用例已通过。IPA 与校验见 [验证与交付记录](preview-validation.md)。候选含 Word 布局修复；即时 revokeObjectURL 不在此次修复范围，真实 Muse 下载、视频及服务端 token 401 仍待真机现场验收。

2026-12-12 上一候选 `3978489e3fc37a50bef92d2df5184a886ceb06b6` 已通过隔离 CI run `48950450863`，含 Word iframe 重排修复及媒体/WKDownload 现场诊断。可安装 IPA 和 SHA256 见 [验证与交付记录](preview-validation.md)。下载失败和视频黑屏的原现场报告没有关联到对应文件或媒体请求，所以它们尚未行为修复；安装该候选后，在问题发生时立刻导出页面错误报告，需包含 `filePreviewDiagnostics`，再按 `wk-download` 的 response/status/终态或媒体节点状态与错误码定位。token 401 错误码现在只在失败响应中安全分类，服务端拒绝仍如实传递。

2026-12-12：build155 的 13:56 报告确认页面错误与文件预览不是同一问题：`/api/auth/check` 为 200，`/api/hatch/token` 多次为 401；原生桥接和页面观察到相同 HTTP 状态，因此目前没有证据表明 App 把服务端成功改成了失败。该报告没带响应错误码，不能把别次抓包里的 `hatch_vm_auth_no_match` 直接当成本次根因。新诊断仅放行已有抓包真实观测到的该错误码，且仅对 HTTP 失败响应记录，其他码不导出；它只补充下一次故障分类，不改变认证请求。在拿到同一故障的错误码及服务端会话证据前，不盲目改 UA、节点或重试。

同日 13:45 附件诊断中视频两次到达 `loadeddata` / `canplay` / `playing`，随后暂停；没有 `waiting`、`stalled` 或媒体 `error`。其中通用 fetch 403 / TypeError 没有请求地址，不能确定与视频或下载有关。13:56 报告附件事件仅有 8 条 fetch 401，没有 WKDownload、点击或媒体事件。因此下载与黑屏的失败层仍未证实，不更换原 WKDownload 或播放器请求路由；下一步应由带当前 Word 布局代码的候选，在用户再次遇到下载失败或视频黑屏时立即导出包含 `filePreviewDiagnostics` 的页面错误报告。若下载失败，需观察 `wk-download` response/status 与终态；若视频问题复现，需观察 media snapshot / errorCode，以及当时相邻的 fetch/XHR 失败数量和时序。`diagnosticsVersion: 1` 且无这些事件的报告不足以支持行为修复。

2026-12-12：最新验证候选 `a79a5a0` 已通过隔离 CI 的 36 项原生 XCTest、认证回归和设备包构建；未签名 IPA 与校验文件见 `build/preview-validation-a79a5a0/`。

本次实现按网页实际渲染能力处理附件，不用文件后缀清单代表覆盖范围。`codex/preview-validation` 的候选 `03c9f8a` 已通过完整 macOS CI 与安装包核验，未发布；32 项 XCTest、三套 Node 与三套原生认证回归全部通过。Windows 本机无 Xcode，iOS 16.2 真机与真实 Muse 附件尚待验收，安装包、校验值和清单见 [预览验证与交付](preview-validation.md)。

2026-12-11 用户已报告 PDF、TXT、XLSX 可预览，Muse 生成的 Word 示例仅显示标题，点击下载提示“下载文件失败”；报告没有源码 SHA，不代填全部真机验收。现有认证诊断没有附件结构和失败请求，普通 Word iframe 夹具未复现。新增 `FilePreviewDiagnostics` 仅补取证：保留 fetch/XHR 原调用和返回，不重放、不读响应正文；记录失败状态与下载点击后短时间内的响应 MIME、耗时，以及 WKDownload/本地桥阶段。导出时读取有界同源预览几何（含固定页、标题、段落、裁剪、zoom），跨源/opaque 明确标记不可读。记录不含正文、文件名、地址、请求头或凭据，原生再次白名单清理，内存仅保留 64 条；“下载文件失败”只导出是否可见。此诊断候选不宣称已修复 Word。

fetch 观察器返回观察链，成功仍交付原 Response，拒绝仍传播原错误；不承诺与底层 fetch 的 Promise 身份相等。新增 7 项真实 WebKit 回归先红后绿，覆盖单次 POST/正文/403、XHR、Word MIME、DOM 几何脱敏、认证观察器注入顺序和未处理拒绝通知；既有桥接 13/13、布局 7/7、三套认证回归仍通过。诊断候选 `04e2ee6` 已在 run `48761547139` 通过全部 34 项 XCTest（含新增导出/清理两测）、认证回归与设备构建；安装包与证据已核验，详见交付文档。Word 根因与真机诊断仍待用户复现。

| 内容形态 | 当前处理 | 验证边界 |
| --- | --- | --- |
| 文本、源码、Markdown/HTML | 在标记为 preview/viewer/artifact 的内容根内限制宽度、换行；同源预览 iframe 可重排 | WebKit fixture 已验证；不代替真实 Muse DOM 验收 |
| 网页表格、CSV/表格渲染结果 | 外框限宽，表格内容可水平滚动，操作栏保持原字号 | 不负责解码原始 XLS/XLSX 或未渲染数据 |
| DOCX 等固定页面的网页渲染结果 | 对已识别固定页等比缩放并补偿高度；容器变化重新计算，已有 viewer 缩放优先 | 不负责在 App 中新增 Office 解码器 |
| 图片、视频、音频、canvas、SVG | 约束预览外框，保留比例；不缩放整站或工具栏 | 依赖 WebKit/网页本身能解码与播放 |
| PDF | 原生 PDFKit 连续多页、适合宽度、页码、旋转重算、双指缩放、关闭返回原聊天 | 14 项 PDF XCTest 已在 CI 执行通过；真机待验 |
| 跨源或 opaque iframe | 只约束外框；不访问或重排内部文档 | WebKit fixture 验证边界；内部行为由原 viewer 负责 |
| 没有网页 renderer 的原始附件 | 实际点击位置补只读文本/Quick Look 原生阅读区；无明确来源使用补充阅读页 | 真实 WK 原位文本已验证；Office 解码与真机手势待验，不承诺全格式 |

`PreviewLayout.swift` 处理语义内容区域与页面几何。`FilePreviewBridge.swift` 在每个所属 frame 内处理 blob/data、发现明确 PDF 源；不从 canvas 猜测地址。HTTP 导航由 WebKit 按真实 PDF MIME 或下载策略转换为原 `WKDownload`，不重新发送原导航请求。已有 HTTP 嵌入源提供“在 App 内阅读 PDF”按钮，点击后才通过同一 WKWebView 发起显式文件下载。未知来源的 PDF.js/canvas viewer 保持原状。

`FileDownloads.swift` 按 WKDownload 身份隔离目标与结果，PDF 文件交给真实 PDFDocument 解析；空、损坏、加密、HTTP 或读取错误显式展示。普通附件使用沙盒临时缓存的独立 UUID 目录，进入原位阅读或 FIFO 补充阅读队列，同名附件不互相覆盖。阅读与分享共同持有缓存，全部结束后释放；无需用户先保存至文件 App。UTF8 与带 BOM UTF16 文本/源码以只读 UITextView 显示，其他文件用 QLPreviewController.canPreview 预检，预检不等于文件已成功解码。1.1.14 起，blob/data 通过 384 KiB 分块传输，原生逐块校验偏移、总长和内容长度，写入成功才允许继续。WebKit 提供响应流和长度时直接读取，缺少长度时按 Blob 切片。临时链接若在读取中请求撤销，延后到结束或取消时释放。单文件最多 512 MiB，连续 60 秒没有新块则终止，取消、超时和失败会清理未完成文件。超过 32 MiB 的纯文本保留完整原件供分享或另存，避免将大文本整体载入阅读器。HTTP 下载继续使用 WKDownload。

`InlineDocumentPreview.swift` 将真实文本/Quick Look 子控制器加入所属 WKWebView 滚动内容，并按 DOM 位置、frame 变换、可见容器裁剪定位。主 frame 的 HTTP 来源保留整条导航最初的 URL/方法以处理重定向；其他 frame 按 URL/方法唯一匹配，歧义或缺失时不猜测位置。来源隐藏、换 URL、移除、关闭或 pagehide 取消身份。`FilePresentation.swift` 从当前窗口顶层控制器显示补充阅读、分享和错误，支持网页 popup；阅读页关闭使身份失效并取消对应传输，迟到成功或失败不重新打开旧附件。聊天 WKWebView 保留。

已完成读取的本地 PDF 仍绑定其来源文档；来源移除或 `pagehide` 会使阅读身份失效，重复失效事件只处理一次。该链路的 WebKit 脚本回归与原生集成测试已执行通过。

## 本地验证

浏览器测试需要调用者已提供 Playwright 模块与匹配运行时。本仓库不自动安装依赖，不引用某台机器的归档目录；需要时仅为当前进程配置 `NODE_PATH`、`PLAYWRIGHT_BROWSERS_PATH`。

```powershell
$env:PREVIEW_BROWSER='webkit' # 或 chromium（须已有对应运行时）
node Tests/file-preview-bridge.spec.cjs
node Tests/preview-layout.spec.cjs
node Tests/file-preview-diagnostics.spec.cjs
node Tests/legacy-auth-fetch.test.cjs
node Tests/session-diagnostics.test.cjs
node Tests/legacy-wake-fetch.test.cjs
git diff --check
```

原有认证 Node 测试的 Swift 字符串提取依赖 LF；Windows CRLF 工作树直接运行会在提取阶段失败。本次通过测试进程内读取时转换 CRLF 验证，未改认证源码。

macOS 安装有 XcodeGen 和 Xcode 时，从仓库根执行。`PREVIEW_TEST_HOST` 保证测试宿主不加载 Muse 官网；iOS 18.5 模拟器所需的 WebKit Swift 库路径配置见隔离工作流的对应步骤：

```bash
xcodegen generate --spec project.yml
xcodebuild -project MuseShell.xcodeproj -scheme MuseShell \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -derivedDataPath tmp/preview-derived-data \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG PREVIEW_TEST_HOST' \
  CODE_SIGNING_ALLOWED=NO test
```

当前原生 XCTest 共 36 项；上一轮隔离 CI 在 36 项中执行到 35 项通过，唯一失败来自 `PreviewLayoutTests` 测试表达式把 DOM 节点作为 `evaluateJavaScript` 结果返回，已改为返回布尔值，待新 CI 复验。模拟器名称应使用本机实际已安装的设备；`MuseShellTests` 包含真实三页 PDF 解析、混合/旋转页面几何、末页可达、缩放恢复、身份失效、popup 上层呈现和失败导航后关闭释放、原 POST/307/Cookie 下载、普通同名附件隔离、普通附件嗅探为 PDF 后父 frame 移除，以及诊断脱敏和真实网页导出测试。完整日志和验收状态见 `preview-validation.md`。

剩余验收为 iOS 16.2 App 中的真实 Muse 附件：多页 PDF 末页、窄屏/横竖屏适宽与双指缩放、关闭回聊天；实际文本/Office/表格/媒体 viewer 与跨源 iframe；获取失败、取消、迟到结果和并发。浏览器与原生 fixture 结果不代表这些线上内容已全部验收。

浏览器验证结果（2026-12-10）：WebKit 桥接 13/13、布局 7/7，三个原有认证 Node 回归各 exit 0（测试进程内 LF 归一化，认证源码未改）。2026-12-11 已在 CI 编译并执行原生测试；Quick Look Office 实际解码或真实 Muse 尚未验收。子 frame CSS 缩放与父页面滚动有浏览器行为回归；iOS 捏合、遮挡与原生容器协调仍需真机验收。

独立复核补齐了 PDF 嗅探转换后的父 frame 移除路径：父页面几何失效和所属 frame 的取消消息共用一个原生身份失效入口，同时关闭普通阅读或转换后的 PDF。对应真实 WK 回归抑制子 frame 的 pagehide，只验证父页面移除消息，并检查结束一次；该原生回归已在 CI 执行通过。
