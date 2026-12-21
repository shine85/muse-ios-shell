# MuseShell

MuseShell 是一个独立开发的 [Muse 网页版](https://muse.ai) iOS 客户端，使用 SwiftUI 和 WKWebView，支持 **iOS 16.0 及以上**的 iPhone 和 iPad。你可以在对话里查看附件，也可以把原文件保存到「文件」App。

[下载最新未签名 IPA](https://github.com/shine85/muse-ios-shell/releases/latest/download/MuseShell-unsigned.ipa) · [版本记录](https://github.com/shine85/muse-ios-shell/releases) · [反馈问题](https://github.com/shine85/muse-ios-shell/issues)

## 安装与登录

1. 下载 `MuseShell-unsigned.ipa`。安装包未签名，需用自己的证书和侧载工具签名后安装。仓库不包含签名证书或密钥。
2. 在 App 内打开 Muse 登录页，按网页提示登录。如果第三方登录提示 `disallowed_useragent`，可改用网页提供的邮箱登录方式。Safari 的登录状态不会自动同步到 App。
3. 点悬浮齿轮查看版本号。比如 [build-156](https://github.com/shine85/muse-ios-shell/releases/tag/build-156) 对应 App **1.1.14（124）**。前者是 GitHub 发布编号，括号内是 App 构建号。

当前候选版本为 **1.1.42（152）**。本版保留 Muse 原生 `window.WebSocket`，并继续通过固定字段记录 Gateway 错误。修正首次激活时主 WebView 身份尚未登记、页面启动标记晚于导航完成时预热任务未补排，以及同一文档路由变化误取消预热的问题；原生侧会在页面稳定后执行最多 3 次串行预热脉冲，每次等待 WebKit 回调（3 秒超时），页面侧并发调用共享同一轮结果；页面逻辑只做双帧布局读取和一次 `resize`，不会合成点击或重发业务请求。诊断记录每次预热结果和首次可信触摸/点击的事件类别及相对时间，用于区分“没有执行预热”和“执行后仍需要真实交互”。这版的 iOS 16.2 真机效果仍待安装验证，不能据本地测试认定已解决。

此前 **1.1.33（143）** 只针对 Muse“出错了，重试”面板执行单次页面按钮重试，并修正跨导航页面 ID 竞态。

此前 **1.1.30（140）** 在 iOS 16.0–16.3 上，旧 WebKit 兼容桥只接管精确的 Muse 设置 Server Action：同源根路径或 `/thread/<会话>`、POST、正文 `["settings"]`，并带有 Next action/router/deployment 请求头；原生请求补齐 WebKit 缺失的 `Sec-Fetch-*` 元数据。Muse 页面替换 `fetch` 后，App 会保留页面新传输实现，同时继续让精确设置动作经过兼容桥；普通请求仍交给页面传输。针对报告中 Muse 页面替换 `fetch` 后 token 绕过活跃 wake 等待的问题，兼容层只等待当前仍在进行的 `POST /api/hatch/vm/wake`，随后仍由页面原有 `fetch` 发送 token；wake 完成、失败或取消后释放，最多等待 8 秒。不重试请求，不修改 UA、Cookie 或请求体。主页面遇到可恢复的临时导航失败、内容进程终止，或导航完成却没有任何内容时，App 会自动进行最多两次来源重载，仍失败时显示重试提示。

136 针对 build 135 报告中 Muse 返回的 `hatch_vm_auth_no_match`，让旧版 WebKit 不再把 `/api/hatch/token` POST 转交 `URLSession`，保留 WebKit 当前页面传输并继续记录安全状态。此为基于传输差异的候选修复；iOS 27 HAR 只含 Meta HTTPS CONNECT 隧道，不能验证 Muse token 成功请求，本候选是否消除 iOS 16 真机故障仍需安装验证。

137 修复旧版 WebKit 的 VM 唤醒与 token 获取竞态：同一页面已有 `POST /api/hatch/vm/wake` 时，`POST /api/hatch/token` 会等待该唤醒响应结束后再交给页面原始 `fetch`，不重放、不主动唤醒、不修改 UA、Cookie 或请求体。该修复针对异常报告中 token 在 wake 完成前约 1.3 秒提前返回 403 的时序，仍需 iOS 16.2 真机验证。

138 移除 137 引入的全局 wake/token 等待门，恢复旧版 WebKit 的原始页面传输行为；针对根导航完成后出现空白页面或 WebKit 内容进程终止，增加最多两次来源重载，连续无内容时给出可见重试提示。

139 将 wake/token 的等待改为当前页面的有界活跃 wake 门：只等待已开始且尚未结束的 VM 唤醒请求，结束、失败、取消后释放；超过 8 秒自动放行 token，避免全局等待导致白屏。该改动不增加请求重试，不改变 UA、Cookie 或请求体，仍需 iOS 16.2 真机验证后台重开和连续使用。

140 修正 Muse 页面替换 `fetch` 后 token 走页面传输、wake 走兼容桥时的并发缺口：token 在页面传输前等待当前活跃 wake，随后仍只通过页面原有 `fetch` 发送一次；保留取消与 8 秒上限，不改请求、UA 或 Cookie。针对 build 139 报告中 wake 进行期间 token 提前收到 403 的时序，仍需 iOS 16.2 真机验证；wake 开始前已经失败的 token 请求不由此修复覆盖。

MuseShell 使用系统 WebKit 默认的浏览器标识，并保留对旧版 iOS 的登录兼容处理。它是第三方项目，网页行为可能与 Safari 有差异。

## 查看与保存附件

点对话里的附件即可预览，无需先手动保存。能确定附件位置时，App 会在原位置显示支持的文档。网页使用临时下载链接时，App 会打开独立阅读页，关闭后回到对话。

| 文件类型 | 使用方式 |
| --- | --- |
| PDF | 上下滚动阅读多页文档，双指缩放查看细节。 |
| Word、Excel、PowerPoint、CSV | 支持网页预览和系统快速查看（Quick Look），具体格式和排版取决于系统及文件内容。 |
| 文本、Markdown、源码 | 支持 UTF-8 和带 BOM 的 UTF-16，只读显示。超过 32 MiB 的文本可保存原件后打开。 |
| BIN 等无法预览的文件 | 等待下载完成，点「分享或另存」，再选「存储到文件」。 |

**1.1.14 的大附件改进**

网页生成的临时附件改为分块写入，解决了超过 32 MiB 就读取失败的问题，也修复了部分链接在读取前被网页释放导致的偶发失败。每个临时附件上限为 512 MiB，连续 60 秒没有新数据会超时。普通 HTTP 下载由 WebKit 处理，不受这项分块上限限制。

预览使用临时缓存。需要长期保留文件时，请在关闭阅读页前完成另存。阅读和分享都结束后，App 会清理对应的临时文件。

## 反馈问题

遇到页面报错、预览不完整或下载失败时，点悬浮齿轮 →「页面错误（调试）」→「复制」。请记录 App 版本、iOS 版本、操作步骤、文件类型和大小，并注明失败发生在点附件、点下载还是另存时。公开反馈前请移除账号信息、私密链接和文档内容。

## 从源码构建

在装有 Xcode 的 Mac 上，从仓库根目录运行以下命令。

```bash
brew install xcodegen
xcodegen generate --spec project.yml
open MuseShell.xcodeproj
```

工程默认生成未签名的设备包。真机调试时，在 Xcode 中启用签名，选择自己的 Team 和可用的 Bundle ID。

- [工程配置](project.yml) 定义部署目标、Bundle ID 和版本。每次构建新版本前，同时递增 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`。
- [应用入口](MuseShell/ContentView.swift) 中的 `homeURL` 指定首页。[图标脚本](Scripts/make_icon.swift) 在构建时生成图标。
- [预览验证工作流](.github/workflows/preview-validation.yml) 在候选分支运行模拟器测试并生成未签名 IPA。[主分支工作流](.github/workflows/build-ios.yml) 构建成功后将 IPA 发布到 GitHub Releases。

更多实现细节见 [附件预览](docs/file-preview.md) 和 [验证与交付](docs/preview-validation.md)。
