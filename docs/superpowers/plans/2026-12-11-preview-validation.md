# 预览原生验证与交付实现计划

**目标：** 为已实现候选建立不自动发布的原生验证入口。
**架构：** 独立分支 push 触发只读 CI；本地夹具测试与生产网页交互分开验收。
**技术栈：** GitHub Actions、XcodeGen、Xcode 16.4、XCTest、Node。
**规格：** docs/superpowers/specs/2026-12-11-preview-validation-design.md。

## 任务

- [x] 新建 .github/workflows/preview-validation.yml：codex/preview-validation push 或手动触发，contents: read，不发布 Release/tag；模拟器跑全部测试，设备版构建 iOS 16.0，上传 xcresult/log/IPA/hash/SHA。
- [x] 修改 MuseShell/MuseShellApp.swift：PREVIEW_TEST_HOST 编译条件下仅显示空白宿主，避免 XCTest 自动启动官网；Release 命令不传该条件。修改前备份。
- [x] 新建 docs/preview-validation.md：列出 CI、iOS 16.2 真机验收、失败处理及未签名安装边界。
- [x] 新建 docs/muse-official-consultation.md：如实描述 UA、认证 POST 桥、请求头和 Cookie 同步；仅草稿，不发送。
- [x] 解析 YAML、逐段 bash -n，执行已有桥接/布局及认证 Node 回归，复核 git diff --check、UTF-8 与发布工作流未变。
- [x] 备份并追加项目 memory/MEMORY.md；记录本轮新增文件无旧版可备份。
- [x] 用户已确认按方案执行；后续在独立分支提交/推送并核对CI结果；不向 main 推送，不自动发布，不联系官方。

## 审查重点

CI 失败必须传播退出码，日志不得被 tee 掩盖；固定工具链缺失要显式失败；空白宿主仅用于测试；未实跑 XCTest 不报通过；咨询草稿不隐瞒现有原生转发与固定 UA。
