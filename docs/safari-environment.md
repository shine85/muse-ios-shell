# 浏览器环境与账号风险核对

核对日期：2026-12-10。本文是工程调查，不能代替 Muse 对客户端的授权或账号风险承诺。未修改现有 UA、认证或容器。

## 当前实现

- `WebView.swift` 为 WKWebView，主窗口设置固定 iPhone / iOS 17 / Safari 17 UA，popup 复制该值。
- `AuthClient.swift` 使用相同的固定 UA；`LegacyWebKitAuthBridge.swift` 从主 WebView 接收 UA 后设置原生请求头。仅改变其中一处会使请求身份不一致。
- UA 是身份字符串，不能升级设备 WebKit，不能获得 Safari 的完整浏览器能力、Cookie 容器、扩展或系统集成。版本串与设备运行时不一致是兼容性隐患；没有证据可据此计算封号概率。

## 三种容器的取舍

| 路径 | 能力与代价 | 对本项目的含义 |
| --- | --- | --- |
| WKWebView | 可控制网页、注入脚本、接管下载和原生阅读；属于应用内 WebView | 能保留当前登录、网页适配、PDFKit 和文件桥接，但不能承诺与 Safari 不可区分 |
| SFSafariViewController | Apple 提供 Safari 浏览界面与部分 Safari 功能；App 无法访问浏览历史、网站数据或控制网页交互 | 不能直接移植当前脚本、Cookie 交接与附件下载代理，必须重新评估登录及预览；不等同于嵌入完整 Safari App |
| 实际 Safari | 直接在 Safari 浏览官方网站；主屏幕网页应用又有自身运行方式 | 真正使用 Safari 要交给 Safari 打开，不能同时保留当前 WKWebView 原生桥；此前用户要求 App 内预览，因此不以此替代 |

## Muse 公开条款的证据边界

2026-12-10 直接读取 `muse.ai/terms`，页面为 Meta 的 Muse Supplemental Terms of Service，标示生效日期 2026-11-17。不得沿用域名旧产品的条款推断当前服务。

该页未列出专门针对 WKWebView、自定义 UA 或 Safari 的封禁规则，也没有给予本项目授权。条款第 17 节允许针对违规、安全风险等限制、暂停或停用访问，并纳入其他 Meta 条款；本轮已请求页面所链接的 Meta Terms 与 Meta AI Terms；两页均 HTTP 200，但可提取正文仅标题/页面壳，不能据此核对具体限制。完整关联条款核对仍未完成。没有发现专门规则，不等于允许第三方壳或保证不触发风控。服务实际检测方式与触发阈值未公开，不能据此断言一定封号或一定安全。

技术建议：不要继续做“不可识别 Safari”的指纹伪装。若后续调整固定 UA，应统一检查网页、popup、AuthClient 和旧 WebKit 桥，先验证登录、跨日恢复与附件下载，不在本次预览改动中顺手切换容器或认证。

## 用户补充：遵循条款优先

用户明确要求以遵循官方条款降低可避免的风险。工程目标应据此调整为遵循官方允许的访问与登录方式，而非隐藏 WebView 身份。不能把“未发现针对 UA 的专门规则”写成合规验收通过。

本轮源码确认：`AuthClient.swift` 在原生 URLSession 中重放网页登录请求，并与 WebView 同步 Cookie；`LegacyWebKitAuthBridge.swift` 在 iOS 16.0–16.3 将限定网页认证 POST 转交原生请求，同时设置 UA、Origin、Referer 及 Sec-Fetch 请求头。这些是既有兼容实现的事实，不是已确认的违规证据，也不是官方授权证据。需要与当前全部适用条款及官方允许的集成方式逐项核对；仅将 UA 改成真实系统版本不能完成这项审查。

具体约束：不新增验证码、访问控制或服务端拒绝的绕过；不能以持续重试或身份伪装对抗明确拒绝。优先使用官方网页提供的交互登录或官方明确允许的接口。若官方没有认可第三方原生认证方式，则不能宣称现有认证桥已符合条款。当前尚未改动这些链路，避免把未经验证的调整当成问题已解决。

## 本轮追加核对

Muse 正文第 4 节禁止绕过第三方条款、安全、访问控制、技术保护、付费墙或 CAPTCHA，并禁止未获授权的数据/账户访问及某些隐藏自动化行为；第 17 节允许对违规或风险限制、暂停访问。这些具体限制不是对本壳或原生认证重放的授权。正文仍纳入 Meta Terms 与 Meta AI Terms，关联正文缺失意味着目前无法给出现有桥的合规结论。仅凭 UA 字符串也无法判断官方认可或封号概率。

Apple 文档再次确认 SFSafariViewController 是独立网页界面，App 看不到网页交互与网站数据，要求 modal 呈现而非 child 嵌入；不能用它同时保持当前脚本/下载桥并声称完整 Safari。本次保持稳定链路，没有新增规避拒绝的行为。

## 官方来源

本轮 `web.run` 未返回可用正文，改用只读 HTTP 请求读取以下官方页面及 Apple 文档 JSON；未使用账户 Cookie、未调用 Muse 生产业务 API。

- Meta Terms（HTTP 200，正文未取得）：https://www.facebook.com/terms/
- Meta AI Terms（HTTP 200，正文未取得）：https://www.facebook.com/legal/ai-terms
- Muse 条款：`https://muse.ai/terms`
- Apple customUserAgent：`https://developer.apple.com/documentation/webkit/wkwebview/customuseragent`
- Apple SFSafariViewController：`https://developer.apple.com/documentation/safariservices/sfsafariviewcontroller`
- 对应 Apple 可读 JSON：`https://developer.apple.com/tutorials/data/documentation/safariservices/sfsafariviewcontroller.json`

限制：未取得 Muse 对此壳应用的官方认可；未测试 Safari 容器替换；不作账号风险概率或零风险保证。
