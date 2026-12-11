# 预览原生验证与交付设计

状态：用户于 2026-12-11 确认按后续方案执行；本轮准备本地可审阅改动，Git 写操作与远端运行在最终授权后执行。

## 目标与约束

将现有 30 项原生 XCTest、设备构建与 iOS 16.2 真机验收串起来，补齐尚未编译的 Swift 证据。保持当前 UA、认证、Cookie 和已批准的附件原位预览设计。未签名 IPA 需要用户既有签名方式。

## 实现方案

采用独立的 codex/preview-validation 分支触发只读 CI，只上传测试证据和候选 IPA。现有 main CI 会自动发布 Release，不用于试验；直接交付 Windows 静态检查也无法证明 Swift 能编译。该选择来自已确认方案。

新增 .github/workflows/preview-validation.yml，使用固定 Xcode 16.4 与 iOS 18.5 模拟器，明确失败而不自动切换工具链；测试只运行本地夹具，测试编译条件让宿主首页为空。Release 不设置该条件。所有构建中间产物在 tmp/preview-validation，失败保留日志与 xcresult，成功上传 IPA、SHA256 与构建 SHA。

新增 docs/preview-validation.md 记录真机步骤与通过标准；新增 docs/muse-official-consultation.md，如实说明现有认证桥、自定义 UA、Cookie 同步及附件缓存，作为未发送的中英文咨询草稿。官方是否允许此类客户端尚无答复，不把条款缺少专项禁令当作许可。

## 验收

本地解析 YAML、检查 Bash 语法、核对触发器/权限/产物路径，执行可用的 WebKit 夹具与认证脚本回归，检查 diff 与编码。云端运行后核对实际执行测试数、失败数及 SHA；真机再验 Office 解码、PDF 末页/旋转/缩放、滚动/遮挡、来源失效、分享保活与真实 Muse 页面。
