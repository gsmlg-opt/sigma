# 会话行为回归场景

这些场景用来检查 Sigma 在连续对话、重试和恢复时如何保持同一轮次和同一分支。协议字段见 [Protocol V1](../contracts/protocol-v1.md#strict-turn-admission-and-cancellation) 和 [PublicRuntime 集成说明](../contracts/public-runtime-integration.md)。

| 场景 | 应观察到的行为 | 主要回归用例 |
| --- | --- | --- |
| 最新指令很长，历史接近上限 | 根会话和子代理为工具、系统指令、输出预留空间。可以缩短摘要以保留最新用户指令。指令本身超限时停止请求。压缩切点保留完整的工具调用和结果。 | [根会话压缩](../../apps/sigma_agent/test/sigma_agent/context_compaction_functional_test.exs)、[子代理](../../apps/sigma_agent/test/sigma_agent/backplane_native_child_host_test.exs) |
| 请求进行中切换模型或更新 Goal | 当次请求的实测用量保留。下一次请求使用更新后的配置，旧估算标为过期。 | [轮次上下文](../../apps/sigma_agent/test/sigma_agent/turn_context_test.exs)、[Goal](../../apps/sigma_agent/test/sigma_agent/backplane_goal_production_functional_test.exs) |
| 两个页面操作同一会话 | 页面显示一致的引导和后续消息队列长度。旧轮次的 Stop 或引导无法影响新轮次。已入队但过期的定向引导只在发送页面提示。 | [LiveView](../../apps/sigma_web/test/sigma_web/live/session_live_test.exs)、[React 输入框](../../apps/sigma_web/assets/js/hooks/session_chat_test.js) |
| 主会话和子代理分别停止 | 停止子代理的迟到操作不能取消新的主轮次。中断后检查实际进程与关闭记录。自动恢复准备阶段的 Stop 指向待启动轮次。 | [停止操作](../../apps/sigma_web/test/sigma_web/live/session_cancel_functional_test.exs)、[恢复](../../apps/sigma_agent/test/sigma_agent/backplane_lifetime_continuation_test.exs) |
| 两轮复用工具调用 ID 和结果消息 ID | 按轮次与调用 ID 配对。旧记录缺少轮次时按前置调用配对。每个调用只采纳首条匹配结果。根会话和子代理续聊时均保留原始输出顺序。 | [根会话](../../apps/sigma_agent/test/sigma_agent/backplane_engine_test.exs)、[子代理](../../apps/sigma_agent/test/sigma_agent/backplane_child_io_test.exs)、[计划](../../apps/sigma_agent/test/sigma_agent/backplane_plan_projection_test.exs)、[工具卡](../../apps/sigma_web/test/sigma_web/live/session_live_tool_projection_test.exs) |
| 历史含未完成的调用或重复结果 | 展示历史保留未完成调用，模型上下文排除未配对项。Retry 保留已选前缀，普通 Fork 拒绝不完整的切点。诊断指向对应日志条目，原始记录保持不变。 | [分支](../../apps/sigma_session/test/sigma_session/branching_test.exs)、[Retry](../../apps/sigma_agent/test/sigma_agent/runtime_test.exs) |
| 同一轮多次改文件，随后切换分支或 Fork | 净差异只覆盖所选补丁。嵌套补丁关联到外层 Code Mode 消息。缺少完整快照时只列已证实的路径及失败或未知次数。读取历史不访问当前文件内容，不重新执行补丁。 | [差异记录](../../apps/sigma_agent/test/sigma_agent/turn_diff_store_test.exs)、[实际补丁](../../apps/sigma_agent/test/sigma_agent/turn_diff_e2e_test.exs)、[差异面板](../../apps/sigma_web/test/sigma_web/live/session_live_workspace_diff_test.exs) |
| 调用工具后继续请求模型 | 每个逻辑轮次只发送一次 `turn.started`。未订阅指标的客户端跳过指标事件，游标连续。 | [订阅](../../apps/sigma_agent/test/sigma_agent/public_runtime_test.exs)、[工具往返](../../apps/sigma_agent/test/sigma_agent/backplane_patch_functional_test.exs) |
| 长仓库路径和连接恢复 | 保留可用的旧线程 ID。超出协议长度时使用可从注册仓库解析的短标识。重连可以继续读取同一会话。 | [ID 编解码](../../apps/sigma_web/test/sigma_web/samgita_host/thread_id_test.exs)、[WebSocket 回环](../../apps/sigma_web/test/sigma_web/samgita_host/loopback_test.exs) |

## 浏览器复核

在隔离仓库中使用可暂停、可记录请求的测试 Provider。用两个标签页打开同一会话，其中一个使用窄屏视口。

1. 暂停首轮请求，从另一页分别发送 **Steer current turn** 和 **Queue for next turn**。两页的计数应同步减少。另起一轮，在引导被消费前按 **Stop**。仅发送页提示未送达，刷新后保留后来输入的草稿。核对下一次请求没有携带过期引导。
2. 在桌面和窄屏点击 **Diff**、**By turn**、刷新和关闭，检查标题、路径和按钮均可见且能点击。打开 **Review**、`/status` 和 `/ps`，确认页面顶栏不会挡住关闭按钮。
3. 从已有补丁的回复创建 **Fork**，检查请求数不变。修改工作区同一文件，**Workspace (Git)** 应反映新内容，**By turn** 应保留原补丁。执行 **Retry** 后刷新，检查替换回复只出现一次，工作区改动保留。
4. 打开包含重复结果 ID 的历史，分别展开成功、失败和 `unknown_outcome` 的补丁卡。检查标题、错误原因和 **By turn** 的计数。发送一条新消息，核对 Provider 收到的结果顺序和内容，刷新不应再次请求模型。

这些场景可在本地 Chrome 中使用真实 LiveView、Writer 和可控模型复核。原生补丁、QuickBEAM 与 WebSocket 回环另有本地功能测试。远程模型、部署环境及与 Codex 的逐项对照需要单独验收。
