---
name: discuss
description: 讨论先谈定（方案审阅委托 discuss-with-plannotator）：表态后能当场改的直接改，否则建件交持锁会话。
disable-model-invocation: true
metadata:
  internal: true
---

# discuss

先谈定再动手，船长表态是唯一的动手条件。
本会话只负责谈定与收口，禁止运行 `bin/fm-session-start.sh`，禁止执行派发、steer、合并与清理。

## 流程

1. **摊开结论并审阅**：多方案取舍、长方案或实施计划加载并执行 `skill://discuss-with-plannotator`（聊天里只给链接和一句摘要）。
   纯信息问答、1-2 个明确是/否确认或船长明说纯文字时留在聊天框回复。
   完成条件：`skill://discuss-with-plannotator` 返回 `decision: "approved"`（附带 `feedback` 作为补充要求带入后续），或船长在聊天中明确表态。
2. **按表态收口**：
   - **当场改完**：`firstmate` 自身文档/技能/私有记录、非项目文档（周报、会议纪要等），以及项目内单文件纯文档改动经船长当场明确同意就地修改时，本会话直接改完、自验并汇报。
     项目内就地修改使用 `ovnfs` 提交 PR；若船长随后指示合并，合并后同步本地 `main` 并在 backlog 记一笔 Done。
   - **交棒持锁会话**：先跑 `bin/fm-inbox.sh ready`，`lock.state` 为 `held` 且 `live_harness` 为 `true` 才算通过（没人持锁请船长先起一个；本会话自己持锁则问船长就地继续还是另开会话）。
     - **新建任务**：调用 `bin/fm-discuss-handoff.sh queue`（详见 `bin/fm-discuss-handoff.sh --help`），正文写明「由 /discuss 会话建件，派发与归档由持锁会话完成」且自包含执行要求。
       审阅底稿通过 `--plan-file` 归档至 `data/<id>/plan.md`，不在待办正文保留 `/tmp` 路径；多任务一次建完只发一条汇总唤醒且不唤醒受阻塞项。
     - **已有任务解阻或补充**：调用 `bin/fm-discuss-handoff.sh notify --id <task-id> -- "<补充结论与指示>"`，不重复建件。
