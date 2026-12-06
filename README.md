# MuseShell — muse.ai iOS 套壳（iOS 16）

把 https://muse.ai 用 WKWebView 套壳成 iOS App，最低系统 **iOS 16.0**，SwiftUI 写法。

## 结构

- `project.yml` — XcodeGen 工程定义（Bundle ID `com.fei.museshell`，部署目标 16.0，未签名构建）
- `MuseShell/` — App 源码
  - `MuseShellApp.swift` — 入口
  - `ContentView.swift` — 进度条 + 失败重试
  - `WebView.swift` — WKWebView：持久 Cookie、下拉刷新、左右滑前进后退、JS 弹窗、外链跳 Safari、内联媒体播放
  - `Info.plist` — 显示名 Muse，相机/麦克风/相册权限文案
- `.github/workflows/build-ios.yml` — GitHub Actions 云编译：macos-15 + Xcode 16.4（镜像默认），生成未签名 IPA 并上传为 Artifact。注意：macos-14 已于 2026-11-02 退役，不要改回；部署目标仍是 iOS 16.0，换 Xcode 只换工具链、不抬最低系统

## 云编译（GitHub Actions）

推送到 `main` 分支或在 Actions 页手动运行 **Build iOS (unsigned IPA)**，完成后在该次运行的 Artifacts 里下载 `MuseShell-unsigned-ipa`（`MuseShell-unsigned.ipa`）。

未签名 IPA 不能直接装，需用自己的证书/工具重签后侧载（如 AltStore、Sideloadly、巨魔/越狱环境按各自方式处理）。本工程不含任何证书与密钥。

## 本地打开（Mac）

```bash
brew install xcodegen
xcodegen generate --spec project.yml
open MuseShell.xcodeproj
```

在 Xcode 里选自己的 Team 后即可真机调试；仓库默认 `CODE_SIGNING_ALLOWED=NO` 是给云编译未签名包用的。

## 改参数

- 改网址：`MuseShell/ContentView.swift` 里的 `homeURL`
- 改 Bundle ID / 版本：`project.yml`
- 改图标：把 PNG 放进 `MuseShell/Assets.xcassets/AppIcon.appiconset/` 并在 `Contents.json` 里填 `filename`（当前为空图标集，构建只有警告、不报错；为保证经连接器推送时全是文本文件，仓库里不放二进制图标）

## 说明

- 官方已有 Muse iOS App（App Store）。本套壳是网页版的独立外壳，登录态走 WKWebView 持久 Cookie，和官方 App 互不共享。
- 语音/视频、上传等网页能力依赖 muse.ai 网页端在 WKWebView 里的实际支持，装好后以真机实测为准。
- 登录提醒：Google 官方禁止在 WKWebView 里走 OAuth（会报 `disallowed_useragent`）。若 muse.ai 用 Google 登录进不去，改用邮箱验证码登录（在壳内完成、Cookie 才能留在壳里）；在 Safari 里登录不会把登录态带回本壳。不要靠改 User-Agent 绕过，那违反 Google 条款。
