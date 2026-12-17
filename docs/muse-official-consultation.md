# Muse 官方咨询草稿（尚未发送）

供项目维护者通过 Muse 网站内可见的官方支持入口发送。草稿不包含账号、Cookie、令牌、会话标识、HAR 或用户附件；不会自动发送。发送前请由账号持有人登录 Muse 官方网站，在其当前提供的支持入口提交。

## 中文草稿

您好，我们维护一个供个人使用的第三方 iOS 客户端 MuseShell，希望按 Muse 允许的方式访问服务。请明确告知受支持的客户端方式与以下请求的处理建议。

### 客户端与兼容行为

- App 使用 `WKWebView` 加载 `https://muse.ai`，保留 WebKit 实际生成的 User-Agent；没有把它改写为 Safari，也不声称 WKWebView 等同于 Safari。
- App 注入本地脚本适配手机布局，并在用户主动点击附件时使用 Muse 网页原本的附件流程，在本机临时缓存并只读预览；不会把附件上传到第三方转换服务。
- 为兼容 iOS 16.0–16.3 的旧 WebKit 登录流程，App 有一个受限桥接：只将代码白名单内的同源认证及会话唤醒 POST 交由 `URLSession` 发送，并从当前 WebKit Cookie 存储读取匹配 Cookie，同时转发页面 UA、Origin、Referer 及代码允许的认证字段。1.1.22（132）候选在 iOS 16.0–16.3 对精确的设置用量 Server Action 增加了受限兼容路径：仅匹配同源根路径或 `/thread/<会话>`、正文 `["settings"]`、Next Server Action 必需请求头的 POST，沿用当前 WebKit UA、Cookie、Action 与路由状态，由原生请求补齐 `Sec-Fetch-*`。普通根路径 POST 仍由网页发送；该候选尚未在 iPhone 真机确认是否解除 403。
- 用户在 iOS 16 上无法通过 Safari 完成 Muse 登录，因此“改用 Safari”目前不是可执行的解决办法。我们希望得到 Muse 对 iOS 16 用户的正式建议。

### 观察到的问题

在 2026-12-16 的一次用户授权抓包中，12 个发往 `/thread/<会话>` 的 POST 都收到 HTTP 403；其中 5 个请求正文为 `["settings"]`，另外 7 个为 `[{"includeAgreement":true}]`。2026-12-17 的后续 HAR 中，2 个正文为 `["settings"]` 的站点根路径 `/` POST 均收到 HTTP 403；3 个 `includeAgreement` 动作中有 2 个 HTTP 403、1 个网络失败（状态 0）。该抓包中的 `/api/session` GET 也为 403。根路径 Server Action 请求含 `next-action`、`next-router-state-tree`、`x-deployment-id` 等头，但未观察到 `Sec-Fetch-*`；同一 HAR 内其他 Server Action 也失败，因此现有证据不能证明缺少这些字段就是拒绝原因。抓包未保留可安全公开的账号/会话信息；我们不会在此附上 HAR 或 Cookie。它们能证明当时客户端收到拒绝，不能单独说明 Muse/Vercel 的具体策略原因。

1.1.19（129）的页面诊断报告显示主页面已经加载完成、兼容桥已安装，但 `fetchObserverActive=false`；该报告没有记录到设置动作的具体状态。1.1.20（130）修复观察器重挂接，但其设置动作匹配条件仍限定 `/thread/<UUID>`，会漏记 2026-12-17 HAR 中发往 `/` 的请求。1.1.21（131）将精确诊断匹配扩展到根路径，不改变请求发送方式；真实服务端拒绝原因仍未知。

### 希望 Muse 官方明确答复

1. Muse 是否允许个人维护的 iOS `WKWebView` 客户端加载官方网页版、注入本地布局/附件预览脚本？是否需事先批准、专用 UA 或客户端标识？
2. 对 iOS 16 的用户，Muse 推荐哪种受支持的登录和日常使用入口？已知本项目的用户无法在 iOS 16 Safari 完成登录；`SFSafariViewController` 也无法供 App 读取页面 DOM、复用页面 Cookie 或继续现有附件交互。
3. 旧版 WebKit 登录桥上述 `URLSession` 转发和 Cookie 同步是否符合要求？若不符合，请指出应停止的具体行为及获准替代方式。我们不会为设置请求重放 403、伪造浏览器请求头或绕开访问控制。
4. 设置用量的页面 Server Action 返回 HTTP 403，是否是服务端预期拒绝？该功能是否支持 iOS 16/WKWebView？是否存在正式 API、SDK、OAuth 或可联系的技术支持渠道？如果有，请提供公开文档或授权流程。
5. 用户主动附件下载、App 私有临时缓存和本地只读预览是否有额外限制？

我们愿意根据书面答复调整或移除不受支持的功能。请勿通过邮件要求发送密码、Cookie、访问令牌或含私密会话信息的抓包；如需进一步诊断，请提供安全的官方上传渠道。谢谢。

## English draft

Hello, we maintain MuseShell, a personal third-party iOS client, and want to use Muse only through methods Muse permits. Please clarify the supported client and access methods below.

### Client and compatibility behavior

- The app loads `https://muse.ai` in `WKWebView` and keeps WebKit's generated User-Agent. It does not rewrite the UA to claim Safari or represent WKWebView as Safari.
- It injects local scripts for mobile layout and, only after a user taps an attachment, follows the website's existing attachment flow to temporary local caching and read-only preview. Files are not uploaded to third-party conversion services.
- For the legacy login flow on iOS 16.0–16.3, the app has a restricted bridge that sends only allowlisted same-origin authentication and session-wake POST requests through `URLSession`. It reads matching cookies from the active WebKit cookie store and forwards the page UA, Origin, Referer, and permitted authentication fields. Candidate 1.1.22 (132) adds a restricted compatibility path on iOS 16.0–16.3 for only the same-origin root or `/thread/<conversation>` POST whose body is `["settings"]` and carries the required Next Server Action headers. It keeps the current WebKit UA, cookies, action, and router state, while the native request supplies `Sec-Fetch-*`; ordinary root POSTs remain in page WebKit. The candidate still needs iPhone validation to determine whether the 403 is removed.
- The user cannot complete Muse login in Safari on iOS 16, so “use Safari instead” is not a workable answer for this user. We need Muse's supported recommendation for iOS 16.

### Observed issue

In one user-authorized capture on 2026-12-16, all 12 POST requests to `/thread/<conversation>` returned HTTP 403. Five request bodies were `["settings"]`; the other seven were `[{"includeAgreement":true}]`. A follow-up HAR on 2026-12-17 showed both exact `["settings"]` POSTs to the site root `/` returning HTTP 403; among three `includeAgreement` actions, two returned HTTP 403 and one failed at the network layer (status 0). A `GET /api/session` also returned 403. The root Server Action requests included `next-action`, `next-router-state-tree`, and `x-deployment-id`, but no `Sec-Fetch-*` fields were observed. Other Server Actions also failed in that capture, so this does not establish that the missing fields caused the rejection. These captures establish observed client responses, not Muse/Vercel's policy reason. We will not attach the HAR, cookies, account identifiers, or private conversation identifiers to this request.

The 1.1.19 (129) page diagnostic showed the main page complete and the compatibility bridge installed, but `fetchObserverActive=false`. Version 1.1.20 (130) repaired observer reattachment, but its settings-action matcher only recognized `/thread/<UUID>` and missed the root-path request in the 2026-12-17 HAR. Version 1.1.21 (131) extends exact diagnostic recognition to `/` without changing request transport. The actual service-side rejection reason remains unknown.

### Questions for Muse

1. Does Muse permit a personal iOS `WKWebView` client to load the official website and inject local layout/attachment-preview scripts? Is prior approval or a specific UA/client identifier required?
2. What supported login and regular-use path do you recommend for iOS 16? The user cannot sign in to Muse in Safari on iOS 16. `SFSafariViewController` also does not let the app inspect page DOM, reuse the page's cookies, or continue its existing attachment interaction.
3. Is the described legacy-WebKit login bridge (allowlisted `URLSession` forwarding and cookie synchronization) permitted? If not, please identify the behavior that must stop and the authorized replacement. We will not replay the settings request after a 403, forge browser headers, or bypass access controls.
4. Is HTTP 403 for the usage-settings Server Action an expected server-side rejection? Is this feature supported in iOS 16/WKWebView? Is there an official API, SDK, OAuth flow, or technical-support channel? Please provide public documentation or an authorization process if available.
5. Are there additional restrictions on user-initiated attachment downloads, temporary private-app caching, or local read-only previews?

We will adjust or remove any behavior Muse does not support. Please do not request passwords, cookies, access tokens, or captures containing private session data by email. If additional diagnostics are needed, please provide a secure official upload method. Thank you.
