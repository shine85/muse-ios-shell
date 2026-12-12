# Word、下载与媒体预览诊断实现计划

**目标：** 修复已由真机几何证据复现的 Word 页面布局，并让下一次视频/下载失败报告指出失败阶段。

**架构：** 保留现有 WKWebView 与 Muse 网页请求/播放器行为；仅扩大有界诊断元数据。Word 的布局修复独立验证，媒体状态和 WKDownload 失败分别以浏览器夹具、XCTest/隔离 CI 验收。

**技术栈：** Swift、WKWebView、JavaScript、XCTest、Playwright WebKit/Chromium、现有隔离 GitHub Actions。

## 范围与约束

- 不记录或回传媒体/文档正文、URL、文件名、Cookie、请求头、响应体或任意 toast 文本；只记录固定枚举、整数错误码、媒体状态及布尔属性。
- 媒体事件与诊断历史都有限长；跨源 frame 只记录 WebKit 可见状态，不访问其内部页面。
- 不改变 UA、认证、Cookie、播放请求或实际下载/预览路由。
- 原有 Word 修复只针对可读的 Word 预览 iframe；普通 iframe 与跨源内容保持原行为。

## 文件

- 修改 `MuseShell/PreviewLayout.swift`：修复重写后的 Word iframe 文档重装布局观察器，按页面内容高度更新外框。
- 修改 `MuseShell/FilePreviewDiagnostics.swift`：记录 video/audio 有限播放状态、快照媒体节点及转瞬即逝的固定下载失败标记，并在 document 重写后继续观察。
- 修改 `MuseShell/FileDownloads.swift`：记录 WebKit 下载的 HTTP、缓存和传输失败终态。
- 修改 `Tests/preview-layout.spec.cjs` 与 `MuseShellTests/PreviewLayoutTests.swift`：覆盖 Word 重写、内容全高、窗口宽度变化与同源普通 iframe。
- 修改 `Tests/file-preview-diagnostics.spec.cjs` 与 `MuseShellTests/FilePreviewDiagnosticsTests.swift`：覆盖媒体状态、重写文档后的监听恢复、toast 消失后的安全故障记录及原生白名单。
- 修改 `docs/preview-validation.md` 与 `memory/MEMORY.md`：记录证据、验证与剩余真机验收。

## 验证

先在可用 Chromium/WebKit 夹具看新增用例失败，再实现并重跑 Word 与诊断回归、三套既有认证回归、脚本解析和 `git diff --check`。随后依照既有授权推送仅 `codex/preview-validation` 分支，核对隔离 CI 的 XCTest、Release 构建和 IPA 校验；不向 `main` 发布。新包仍需 iOS 16.2 真机在失败时立即导出报告，确认失败事件和媒体状态，再决定是否需要更改播放或网页下载行为。
