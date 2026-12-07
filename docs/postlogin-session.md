# 原生登录浏览器交接

目标：保持严格 build148 页面布局，修复原生验证完成后跳过官网 bootstrap 文档执行的收尾契约，并停止以 HTML/HTTP 200 宣称已登录。

实现：AuthClient 只完成账号凭据验证，返回短命 token/return path；当前 WKWebView 等待最终 Cookie 同步后，通过参数化 JavaScript 建立官网 hidden form，在 Muse 源的 sessionStorage 保存官网规定返回路径，顶层 POST 到固定 auth.meta bootstrap。原生仅报告已交接；浏览器继续执行文档、重定向和会话建立。

- [ ] macOS localhost 运行旧148客户端，证明 bootstrap HTML200及session HTML200会产生假成功且遗漏脚本/回跳。
- [ ] 新 helper 在真实WK执行form，验证token编码、脚本cookie、return path、回跳和同store重建WK后的会话。
- [ ] 处理取消、来源失效和重复提交；Token不进入JS源码、URL或诊断；交接后不再旧Cookie回写或reload。
- [ ] 原生验证码/密码/2FA共用交接；CI iOS16构建与独立审查；验证IPA来源、架构、签名和最低版本。

限制：没有已证实Gateway认证探针schema；fixture证明交接契约，真实手机原生登录后的网页可用与重启持久会话仍须用户复测。导入Cookie仅排查对照，不能替代App内登录。用户实测B电脑登录导出后不退出，仅关闭浏览器，手机导入并重启约10分钟仍可用；电脑明确退出后的旧Cookie不可复用，符合服务端会话注销。
