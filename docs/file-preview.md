# App 内在线附件预览

本次实现按网页实际渲染能力处理附件，不用文件后缀清单代表覆盖范围。代码仍在本地，未提交、未发布；Windows 无 Swift、Xcode 与 iOS SDK，原生部分尚未编译或运行。

| 内容形态 | 当前处理 | 验证边界 |
| --- | --- | --- |
| 文本、源码、Markdown/HTML | 在标记为 preview/viewer/artifact 的内容根内限制宽度、换行；同源预览 iframe 可重排 | WebKit fixture 已验证；不代替真实 Muse DOM 验收 |
| 网页表格、CSV/表格渲染结果 | 外框限宽，表格内容可水平滚动，操作栏保持原字号 | 不负责解码原始 XLS/XLSX 或未渲染数据 |
| DOCX 等固定页面的网页渲染结果 | 对已识别固定页等比缩放并补偿高度；容器变化重新计算，已有 viewer 缩放优先 | 不负责在 App 中新增 Office 解码器 |
| 图片、视频、音频、canvas、SVG | 约束预览外框，保留比例；不缩放整站或工具栏 | 依赖 WebKit/网页本身能解码与播放 |
| PDF | 原生 PDFKit 连续多页、适合宽度、页码、旋转重算、双指缩放、关闭返回原聊天 | 已写 XCTest，尚未执行；真机待验 |
| 跨源或 opaque iframe | 只约束外框；不访问或重排内部文档 | WebKit fixture 验证边界；内部行为由原 viewer 负责 |
| 没有网页 renderer 的原始附件 | 实际点击位置补只读文本/Quick Look 原生阅读区；无明确来源使用补充阅读页 | 原位挂载代码已实现，Quick Look/Office/原生手势尚未运行；不承诺全格式 |

`PreviewLayout.swift` 处理语义内容区域与页面几何。`FilePreviewBridge.swift` 在每个所属 frame 内处理 blob/data、发现明确 PDF 源；不从 canvas 猜测地址。HTTP 导航由 WebKit 按真实 PDF MIME 或下载策略转换为原 `WKDownload`，不重新发送原导航请求。已有 HTTP 嵌入源提供“在 App 内阅读 PDF”按钮，点击后才通过同一 WKWebView 发起显式文件下载。未知来源的 PDF.js/canvas viewer 保持原状。

`FileDownloads.swift` 按 WKDownload 身份隔离目标与结果，PDF 文件交给真实 PDFDocument 解析；空、损坏、加密、HTTP 或读取错误显式展示。普通附件使用沙盒临时缓存的独立 UUID 目录，进入原位阅读或 FIFO 补充阅读队列，同名附件不互相覆盖。阅读与分享共同持有缓存，全部结束后释放；无需用户先保存至文件 App。UTF8 与带 BOM UTF16 文本/源码以只读 UITextView 显示，其他文件用 QLPreviewController.canPreview 预检，预检不等于文件已成功解码。blob/data 桥接上限为 32 MiB，超过时明确失败；HTTP 下载不经过 base64 桥。该上限是当前实现边界，不代表 PDFKit 文件大小限制。

`InlineDocumentPreview.swift` 将真实文本/Quick Look 子控制器加入所属 WKWebView 滚动内容，并按 DOM 位置、frame 变换、可见容器裁剪定位。HTTP 来源按原始 URL/方法/所属 frame 唯一匹配，歧义或缺失时不猜测位置。来源隐藏、换 URL、移除、关闭或 pagehide 取消身份。`FilePresentation.swift` 从当前窗口顶层控制器显示补充阅读、分享和错误，支持网页 popup；阅读页关闭使身份失效并取消对应传输，迟到成功或失败不重新打开旧附件。聊天 WKWebView 保留。

已完成读取的本地 PDF 仍绑定其来源文档；来源移除或 `pagehide` 会使阅读身份失效，重复失效事件只处理一次。该链路包含 WebKit 脚本回归和待 Xcode 执行的原生集成测试。

## 本地验证

浏览器测试需要调用者已提供 Playwright 模块与匹配运行时。本仓库不自动安装依赖，不引用某台机器的归档目录；需要时仅为当前进程配置 `NODE_PATH`、`PLAYWRIGHT_BROWSERS_PATH`。

```powershell
$env:PREVIEW_BROWSER='webkit' # 或 chromium（须已有对应运行时）
node Tests/file-preview-bridge.spec.cjs
node Tests/preview-layout.spec.cjs
node Tests/legacy-auth-fetch.test.cjs
node Tests/session-diagnostics.test.cjs
node Tests/legacy-wake-fetch.test.cjs
git diff --check
```

原有认证 Node 测试的 Swift 字符串提取依赖 LF；Windows CRLF 工作树直接运行会在提取阶段失败。本次通过测试进程内读取时转换 CRLF 验证，未改认证源码。

macOS 安装有 XcodeGen 和 Xcode 时，从仓库根执行：

```bash
xcodegen generate --spec project.yml
xcodebuild -project MuseShell.xcodeproj -scheme MuseShell \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -derivedDataPath tmp/preview-derived-data \
  CODE_SIGNING_ALLOWED=NO test
```

当前原生 XCTest 共 30 项，均未在 Windows 执行。模拟器名称应使用本机实际已安装的设备；`MuseShellTests` 包含真实三页 PDF 解析、混合/旋转页面几何、末页可达、缩放恢复、身份失效、popup 上层呈现、原 POST/307/Cookie 下载、普通同名附件隔离及普通附件嗅探为 PDF 后父 frame 移除测试。它们尚未执行，不能将配置存在当测试通过。

原生验收仍需实际构建与模拟器测试，以及 iOS 16.2 App 中的真实 Muse 附件：多页 PDF 末页、窄屏/横竖屏适宽与双指缩放、关闭回聊天；实际文本/Office/表格/媒体 viewer 与跨源 iframe；获取失败、取消、迟到结果和并发。浏览器 fixture 数量不代表这些线上内容已全部验收。

本轮可执行结果（2026-12-10）：WebKit 桥接 13/13、布局 7/7，三个原有认证 Node 回归各 exit 0（测试进程内 LF 归一化，认证源码未改）。未进行 iOS 编译、Quick Look 实际解码或真实 Muse 验收。子 frame CSS 缩放与父页面滚动有浏览器行为回归；iOS 捏合、遮挡与原生容器协调仍需真机验收。

独立复核补齐了 PDF 嗅探转换后的父 frame 移除路径：父页面几何失效和所属 frame 的取消消息共用一个原生身份失效入口，同时关闭普通阅读或转换后的 PDF。对应真实 WK 回归抑制子 frame 的 pagehide，只验证父页面移除消息，并检查结束一次；该原生回归尚未执行，不能宣称已验证修复行为。
