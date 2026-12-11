# 常见原始附件在 App 内预览

状态：用户已确认；本地实现候选已落地，尚未原生编译或验收。

## 行为与边界

已有网页 renderer 保留原位预览，PDF 沿用已批准的 PDFKit 阅读页。普通原始附件只有触发真实下载或明确 blob/data 附件点击时才补原生阅读器，不接管网页已有 Office viewer。

普通附件在实际点击位置后建立 DOM 阅读区；通过 UIKit 子控制器 containment 将只读 UITextView 或 Quick Look 内容挂在所属 WKWebView 的滚动内容中。DOM 提供标题、状态、关闭和分享按钮，原生视图显示真实内容，几何消息提供位置、frame 转换及容器裁剪。没有可证明的 DOM 来源、请求来源有歧义或来源失效时使用明确的补充阅读页，不能称为对话内嵌。

HTTP 继续由原 WKDownload 获取，不重新 GET 原 POST。来源以原始 URL、方法及所属 WebView/frame 关联，重复同请求来源不猜测归属。blob/data 在所属 frame 读取，保持 32 MiB 边界。来源移除、隐藏、换 URL、pagehide 或关闭使身份失效；迟到回调不可重新打开。

Quick Look 要本地 file URL，因此 App 自动缓存到沙盒 temporaryDirectory/MuseAttachmentPreviews/UUID，不要求用户先下载至文件 App。阅读与分享共同持有文件，全部结束才释放；同名目录隔离。只清理该模块拥有的 UUID 目录。系统不可预览、空文件、无法读取或文本编码不支持时明确提示，分享由用户选择。编辑写回禁用。

明确文本/源码以 UTF8 或带 BOM UTF16 只读显示，HTML/JS 不执行。其他文件先经过 QLPreviewController.canPreview 能力预检；预检不证明损坏、加密或特定 Office 内容已成功解码。Apple 的类型支持随系统版本变化，不承诺全格式、流式 Office 或零网络传输。

## 验证边界

WebKit fixture 检查真实 blob 字节、原位 DOM、HTTP 请求不重放、URL/方法并发归属、关闭与来源生命周期、滚动裁剪及子 frame 几何。原生 XCTest 包括文本编码、MIME 补后缀、缓存保活与 FIFO、同名文件、POST/307/Cookie 与真实 UITextView 原位挂载；Windows 无 Swift/Xcode，原生测试未执行。

最低 iOS 16.2 仍需验证 Quick Look 的 iOS 子控制器显示、Office 实际解码、捏合/滚动冲突、旋转、popup、损坏/加密文档系统错误，以及真实 Muse DOM。公开 UIKit containment API 的存在不能替代这项验收。Apple 明确 Mac Catalyst 内嵌 Quick Look 只显示缩略图，本项目不承诺 Catalyst。

## 已核对来源

2026-12-10 只读 HTTP 核对以下 Apple 官方 JSON，未读取账号数据：

- https://developer.apple.com/tutorials/data/documentation/quicklook/qlpreviewcontroller.json
- https://developer.apple.com/tutorials/data/documentation/quicklook/qlpreviewitem/previewitemurl.json
- https://developer.apple.com/tutorials/data/documentation/uikit/uiviewcontroller/addchild(_:).json
- https://developer.apple.com/tutorials/data/documentation/webkit/wkdownload/originalrequest.json

未修改 UA、认证、Cookie、容器或生产 API；条款核对边界见 docs/safari-environment.md。
