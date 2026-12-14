# Muse 官方咨询草稿（尚未发送）

供项目维护者通过已确认的官方渠道发送；草稿不含账号信息，也不自动发送。以下说明如实描述当前技术行为，不能只说“普通浏览器访问”而省略兼容桥。

## 中文草稿

您好，我们维护一个第三方 iOS 客户端项目，希望核实官方允许的访问与登录方式，并按要求调整。以下是截至 2026-12-14 的本地候选方案。

- 使用 WKWebView 打开 Muse 官方网页，注入本地脚本进行手机布局适配、附件点击与原位预览；没有自动批量发送消息或采集账号数据的功能。
- 当前使用的 1.1.10（120）在主窗口和弹窗固定声明 iPhone / iOS 17 / Safari 17。本地候选 1.1.11（121）改用 WebKit 默认 UA，认证兼容桥从 WebKit 隔离环境读取主框架 UA，独立原生客户端使用 URLSession 默认身份。候选尚未进行原生构建验证。
- 当前主 WebView 提供网页登录。针对 iOS 16.0–16.3 的兼容桥会把限定同源认证/会话唤醒 POST 交给 URLSession，使用 WebView Cookie 数据存储同步会话，并设置页面 UA、Origin、Referer 和部分 Sec-Fetch 请求头。代码中另有 AuthClient / LoginView 原生认证实现；目前未发现应用界面创建 LoginView 的调用点。
- 用户主动打开已有附件时，沿原 WebKit 下载链获取内容，自动缓存在 App 私有临时目录，使用 PDFKit/Quick Look 或只读文本在 App 内显示；不发给第三方文档转换服务。

请帮助确认：

1. 是否允许第三方 WKWebView 客户端及上述布局/附件脚本？是否需要事先批准或客户端标识？
2. 上述旧 WebKit POST 转发、请求头设置和 Cookie 同步是否允许？哪些步骤应删除或改用官方认可方式？
3. 是否要求使用设备真实 WebKit UA，或有官方规定的 UA 标识？
4. 是否提供正式 OAuth、SDK、回调或 ASWebAuthenticationSession 支持？若没有，应使用哪种登录/浏览环境？
5. 用户主动附件下载、本机临时缓存和只读预览是否有额外限制？
6. 请提供适用的第三方访问、频率/并发和技术保护要求，以及推荐支持渠道。

我们希望避免绕过安全、访问控制、CAPTCHA 或第三方条款；请明确告知现有兼容链路是否触及限制。我们不会发送 Cookie、密码、token、HAR 或用户文件。感谢提供官方文档或书面指导。

## English draft

Hello, we maintain a third-party iOS client project and would like to confirm permitted access and login methods, then adjust accordingly. Our currently installed version and local candidate differ as described below.

- Opens the official Muse website in WKWebView, injecting local scripts for mobile layout, attachment clicks, and inline previews. It has no feature for bulk automated messaging or account-data collection.
- Version 1.1.10 (120) identifies the main and popup WebViews as iPhone / iOS 17 / Safari 17. Our local 1.1.11 (121) candidate keeps the default WebKit UA and reads it from the main frame in an isolated WebKit content world for the compatibility bridge. The separate native client uses URLSession defaults. Native build validation is pending.
- Exposes the official web login. On iOS 16.0–16.3, a compatibility bridge forwards an allowlist of same-origin authentication/session-wake POST requests via URLSession, synchronizes cookies with the WebView data store, and sets UA, Origin, Referer, and certain Sec-Fetch headers. A native AuthClient / LoginView implementation also remains in source; no app UI call site constructing LoginView was found.
- Retrieves attachments the user chooses to open through the original WebKit download flow, temporarily caches them in the private app sandbox, and displays them using PDFKit, Quick Look, or read-only text. It does not send them to third-party document-conversion services.

Could you clarify:

1. Are third-party WKWebView clients and these layout/attachment scripts permitted? Is prior approval or a specific client identifier required?
2. Are the described legacy-WebKit POST forwarding, headers, and cookie synchronization permitted? Which steps should be removed or replaced by an officially supported flow?
3. Should we use the device real WebKit UA, or a prescribed client UA?
4. Is there an official OAuth flow, SDK, callback, or ASWebAuthenticationSession integration? Otherwise, which login/browser environment should we use?
5. Are there additional restrictions on user-initiated attachment downloads, local temporary caching, or read-only previews?
6. Please provide applicable third-party access, rate/concurrency, technical-protection requirements, and the recommended support channel.

We want to avoid bypassing security, access controls, CAPTCHA, or third-party terms. Please explicitly advise whether any current compatibility behavior conflicts with those requirements. We will not send cookies, passwords, tokens, HAR files, or user documents. Thank you for official documentation or written guidance.
