# 对话内原始附件预览实现计划

用户已确认方向，沿用当前工作树执行；不提交、不推送、不修改认证与 UA。

1. `FilePreviewBridge.swift` 在实际被点击的附件旁创建阅读位置，普通 blob/data 绑定读取身份；HTTP 点击/表单只记录来源，原 WKDownload 确认后领取来源。用真实浏览器测试验证来源关联、布局上报、关闭和来源失效，先红后绿。已有网页 renderer 不被接管，PDFKit 不变。
2. 新增 `DocumentPreview.swift`：只读附件状态、FIFO 补充阅读队列、UTF 文本和 Quick Look 能力预检；缓存放沙盒 temporaryDirectory 下独立 UUID 目录。分享持有缓存引用，阅读和分享全部结束后释放，未知/损坏/不支持文件显式失败，不自动跳到其他 App。
3. 新增 `InlineDocumentPreview.swift`：通过公开 UIViewController containment 把真实文本或 Quick Look 子控制器视图放在所属 WKWebView 的 scrollView 中，按 DOM 阅读位置和可见裁剪区布局；关闭/移除/pagehide 取消传输并移除原生视图。跨 frame 只传递几何，不访问跨源文档。
4. `FileDownloads.swift` 采用原 WKDownload，非 PDF 进入阅读状态；`WebView.swift` 负责领取原附件来源、桥接身份、原生挂载和分享租约。无法定位 DOM 来源的下载进入明确的补充阅读页，不能称其对话内嵌。`FilePresentation.swift` 仅补无来源阅读页。
5. 原生 XCTest 覆盖真实 HTTP POST/307/Cookie、同名缓存、关闭与分享保活、文本内容、无扩展名 MIME、Quick Look 子控制器布局/销毁和 popup。Windows 执行实际脚本 WebKit 回归及认证 Node 回归；没有 Swift/Xcode，明确原生未编译/未运行。
6. 核对公开 Apple API、Muse 及所纳入的 Meta 条款，更新设计/范围/KB/项目记忆；不将缺少专项禁令当授权，不追加访问限制绕过。最终逐项审计当前证据，交给独立复核。

审查重点：迟到下载不可复活已关闭身份；原 iframe 溢出区不出现原生阅读器；同名附件不覆盖；分享期间不能清除文件；页面没有来源时不伪造对话位置；Quick Look 能力预检不等于文档解码成功。
