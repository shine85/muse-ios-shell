# 单一 VM 唤醒请求的兼容范围扩展

## 当前实证

- 用户提供的 `Stream-2026-12-08 13_31_59.har` 共 32 项。`POST /api/auth/check` 四次返回 HTTP 200，解压 JSON 均为 `ok:true`、`outcome:validated` 且存在非空 `access_token`。同一 Cookie 集合用于失败 token 请求，因此不能把这些检查认定为未登录。
- `POST /api/hatch/token` 三次真实 HTTP 401，固定错误码 `hatch_vm_auth_no_match`；三次已有 `Sec-Fetch-Site:same-origin`、`Sec-Fetch-Mode:cors`、`Sec-Fetch-Dest:empty`。相同 VM 地址/名字（只比较相等，不输出值）且 `force_refresh:true`。不能把 401 转成成功，也不能凭现有数据重写 VM 选择。
- `GET /api/session` 的 JSON 为 `status:unavailable`、`vm_resolution_issue.kind:retryable`。之后页面现有 `POST https://muse.ai/api/hatch/vm/wake` 无 query，返回 JSON `Forbidden` / HTTP 403，缺上述三项 metadata。此路径不在当前批准的 10 条固定 POST 路由内。
- 抓包倒序；按时间排序，token401 在 wake403 前后均出现。没有 wake 成功样本，不能证明仅修 wake 即恢复会话。HAR 的 wake `Content-Length:209` 与 `postData.text` 的 7548 字节不符，且该文本不能作为 JSON 解析；不重放、不拷贝该正文，不据此推断请求 schema。
- 没有 JS 响应和实际 wss/Upgrade 握手记录；仅 CONNECT status0 不算 HTTP 握手失败。已有静态片段没有 wake 调用者，不能凭缺失源码另造恢复状态机。

## 已授权的最小实施范围

本轮用户明确要求“分析，然后修复”。主流程确认这覆盖同一个已批准桥内的精确同源唤醒路由补全：无新增 origin、凭据权限、存储或原生联网机制。当前固定 POST 集合由 10 条增至 11 条。

在已批准的 iOS16.0–16.3、Muse 主 WebView 主 frame、严格同源、无 query/redirect 的桥内，**只增加 `POST /api/hatch/vm/wake` 这一条精确路径**，并添加对应的固定诊断标签。沿用现有 request/response 限额、Header 白名单、Cookie store 唯一来源、取消/导航代次及 `LEGACY_AUTH_FETCH_DISABLED` 总关闭条件。

页面必须自行发起唤醒；桥按字节转发现有正文及真实状态。不会主动 wake、重试、选择 VM、更换 token，亦不会接管 WS、跨域、其他 VM 路径或新增持久化。新增边界是该一条唤醒请求及响应经过 App 内存；仅固定路由、状态与耗时进入既有安全诊断。

## 已准备的验证与后继验收

- `Tests/legacy-wake-fetch.test.cjs` 使用实际注入脚本和真实 loopback HTTP。现有生产路由集合得 403，按预期失败；隔离候选副本仅增加该路径后得 200，并验证原始字节、token401 不改、相邻路径/GET 不代理、取消不发出、没有新增重试。它证明受控 metadata 契约，不证明生产服务器的因果。
- 正式源码仅应用上述路由与固定诊断标签差异；真实 WK/native 测试含旧 10 路由的预期失败控制及新 11 路由的字节/401/不重放验证，沿用既有测试/独立审查/artifact-only CI；不新增生产探测。
- 真机验收必须观察：wake 不再403并返回其真实业务响应；后继 `/api/session` 不再 unavailable 或明确记录其结果；token401是否消失；WS是否真正 opened；发送/接收、退出重登及重启恢复。若仍有 no_match 或1006，保留原始失败并继续按新证据定位，不以本地绿测宣称全部修复。
