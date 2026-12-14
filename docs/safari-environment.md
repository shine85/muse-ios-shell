# 浏览器环境与账号风险核对

2026-12-14 核对。1.1.10（120）是已确认可用的回滚基线。1.1.11（121）是本地候选，尚未构建或安装。

## 1.1.11（121）如何减少版本错配

主窗口与弹窗使用 WebKit 默认 UA。iOS 16.0–16.3 的兼容桥在原生端通过 `WKContentWorld.defaultClient` 读取主框架的 `navigator.userAgent`，不接受网页消息提供的 UA。读取失败、空值、超过 1024 字节或出现不可打印 ASCII 字节时，当前请求失败并记录固定的 `user-agent` 原因，不记录 UA 内容。读取后会复核取消状态、页面代次和来源，避免把请求发到已切换的页面。兼容桥只处理原有 11 条同源 POST 路径。

`LoginView` 中的独立 `AuthClient` 沿用 URLSession 默认身份。未发现主界面创建 `LoginView` 的调用。用户的 iOS 16.2 设备上独立 Safari 登录不可用，候选保留现有 App 内网页登录和附件预览路径。

能确认的收益是去掉了错误的 iOS 17 和 Safari 17 声明。服务端仍可能根据默认 UA 下发不同网页，兼容桥仍使用原生网络传输。此次改动不能让 WKWebView 变成完整 Safari，也不能证明官方批准、登录一定成功或账号风险下降了多少。

## 独立验证范围

- 本地 Node 认证、唤醒、诊断三套测试和版本检查通过。Windows WebKit 2388 布局 20/20，附件桥 25/25，诊断首次 9/10，视频状态用例未捕获事件，整套独立重跑 10/10。布局与附件脚本和 `a550e2a` 一致。浏览器夹具没有访问 Muse 账号。
- macOS 的 `Scripts/run-legacy-auth-bridge-tests.sh` 使用本地 HTTP 服务，核对导航、首个页面请求、唤醒和认证请求的 UA，并验证页面修改自身 `navigator` 不影响原生读取、取值失败时不发请求。`Scripts/run-postlogin-tests.sh` 检查独立原生客户端。两套尚未执行，Windows 缺少 Xcode。
- 候选仍需原生构建、模拟器回归与 iOS 16.2 实际登录、恢复、Word、PDF、视频和下载验证。保留 `build/preview-validation-a550e2a/` 中的 1.1.10 未签名 IPA，已核对文件摘要。

## 1.1.10（120）稳定基线实现（候选变更前）

- 1.1.10 的 `WebView.swift` 使用 WKWebView；主窗口设置固定 iPhone / iOS 17 / Safari 17 UA，popup 复制该值。
- 1.1.10 的 `AuthClient.swift` 使用相同的固定 UA；`LegacyWebKitAuthBridge.swift` 从主 WebView 接收 UA 后设置原生请求头。只改其中一处会使请求身份不一致。
- UA 是身份字符串，不能升级设备 WebKit，不能获得 Safari 的完整浏览器能力、Cookie 容器、扩展或系统集成。版本串与设备运行时不一致是兼容性隐患；没有证据可据此计算封号概率。

## 三种容器的取舍

| 路径 | 能力与代价 | 对本项目的含义 |
| --- | --- | --- |
| WKWebView | 可控制网页、注入脚本、接管下载和原生阅读；属于应用内 WebView | 能保留当前登录、网页适配、PDFKit 和文件桥接，但不能承诺与 Safari 不可区分 |
| SFSafariViewController | Apple 提供 Safari 浏览界面与部分 Safari 功能；App 无法访问浏览历史、网站数据或控制网页交互 | 不能直接移植当前脚本、Cookie 交接与附件下载代理，必须重新评估登录及预览；不等同于嵌入完整 Safari App |
| 实际 Safari | 直接在 Safari 浏览官方网站；主屏幕网页应用又有自身运行方式 | 真正使用 Safari 要交给 Safari 打开，不能同时保留当前 WKWebView 原生桥；此前用户要求 App 内预览，因此不以此替代 |

## Muse 公开条款的证据边界

2026-12-14 只读获取 Muse 补充条款，页面标示生效日期为 2026-11-17。第 4 节禁止绕过第三方条款、安全、访问控制、技术保护和 CAPTCHA，禁止未获授权的访问以及为掩盖自动化而串联跨系统操作。第 17 节允许针对违规或风险限制、暂停或停用访问。正文也纳入 Meta Terms 与 Meta AI Terms，两个关联页面此次只返回可提取标题，未取得完整正文。

未在核对的补充条款中找到专门规定 WKWebView 或 UA 的条文。无法据此判断现有客户端、认证桥及原生登录代码已获准。官方咨询草稿位于 `docs/muse-official-consultation.md`，尚未发送。

## 官方来源

本轮 `web.run` 未返回可用正文，改用只读 HTTP 请求读取以下官方页面及 Apple 文档 JSON；未使用账户 Cookie、未调用 Muse 生产业务 API。

- Meta Terms（HTTP 200，正文未取得）：https://www.facebook.com/terms/
- Meta AI Terms（HTTP 200，正文未取得）：https://www.facebook.com/legal/ai-terms
- Muse 条款：`https://muse.ai/terms`
- Apple WKContentWorld.defaultClient：`https://developer.apple.com/documentation/webkit/wkcontentworld/defaultclient`
- Apple customUserAgent：`https://developer.apple.com/documentation/webkit/wkwebview/customuseragent`
- Apple SFSafariViewController：`https://developer.apple.com/documentation/safariservices/sfsafariviewcontroller`
- 对应 Apple 可读 JSON：`https://developer.apple.com/tutorials/data/documentation/safariservices/sfsafariviewcontroller.json`

限制：未取得 Muse 对此壳应用的官方认可；未测试 Safari 容器替换；不作账号风险概率或零风险保证。
