---
name: discuss
description: 讨论先谈定：船长表态后，能当场改的直接改；需要派 worker 的落 Queued 并叫醒持锁会话。
disable-model-invocation: true
metadata:
  internal: true
---

# discuss

讨论先谈定再动手：船长表态是唯一的动手条件。

「只读会话」只约束派发这一件事：本会话不负责 firstmate 任务的派发、配发、steer、合并与归档。
读材料、改文档/技能/配置文字这类当场能收口的改动，本会话直接改，不用转交，也不用建件。

1. 确认持锁会话：跑 `bin/fm-inbox.sh ready`，`lock.state` 为 `held` 且 `live_harness` 为 `true` 才算数。
   - 没人持锁：请船长先起一个；没有持锁会话，第 3 步的建件就交不出去。
   - 本会话自己持锁：这个技能也不替你派发——告诉船长它只负责谈定，问他就地继续还是换个会话。
2. 摊开结论：把结论、证据和取舍讲给船长，然后停下等表态。
   完成条件是船长的明确表态，例如「就按这个搞」「按你的建议来」。
3. 按表态分两种收口：
   - **当场能改完**（文档、技能、注释、配置文字等，不需要 worker）：本会话直接改，改完自验并汇报；不建件、不派发。
   - **需要派发**（要开隔离副本做项目改动）：用 `bin/fm-tasks-axi.sh add` 落成 Queued（默认，不加 `--start`），正文写到持锁会话能直接开工，并标明「由 /discuss 会话建件，派发与归档由持锁会话完成」；`bin/fm-tasks-axi.sh show <id>` 显示 `state: queued` 即算建好。
     然后交棒——这是本会话唯一允许写的舰队状态：跑 `bin/fm-inbox.sh note --request-id discuss-<task-id> -- "<task-id>：船长已表态，请直接派发"`，追加一条 `check` 唤醒；重复跑回 `replay`，不会多出第二条；退出码 3 是已存未播，用打印出的 note id 跑 `announce <note-id>` 补播，其它非零退出如实报告。

本技能不派发；spawn、steer、合并、归档一律归持锁会话。
