---
name: discuss
description: 讨论先谈定（方案默认用 plannotator 审阅）：表态后能当场改的直接改，否则建件交持锁会话。
disable-model-invocation: true
metadata:
  internal: true
---

# discuss

先谈定再动手：船长表态是唯一的动手条件。本会话专注谈定与收口，派发、steer、合并与归档一律归持锁会话。

## 流程

1. **确认持锁会话**：跑 `bin/fm-inbox.sh ready`，`lock.state` 为 `held` 且 `live_harness` 为 `true` 才算通过。
   - 没人持锁：请船长先起一个，以便第 3 步交棒。
   - 本会话自己持锁：说明本技能只负责谈定，问船长就地继续还是另开会话。
2. **摊开结论并审阅**：需要船长拍板的方案、取舍或评审，直接按文末「Plannotator 审阅」写进临时页面并打开（聊天里只给链接和一句摘要）；纯信息问答或船长明说纯文字时留在聊天框回复。
   - **完成条件**：Plannotator 返回 `decision: "approved"` 且无评论，或船长在聊天中明确表态（如「就按这个搞」「按你的建议来」）。满足后直接进第 3 步。
3. **按表态收口**：
   - **当场能改完**（文档、技能、注释、配置文字等，无需 worker）：本会话直接改完、自验并汇报。
   - **需要派发**（需开隔离副本做项目改动）：用 `bin/fm-tasks-axi.sh add` 建为 Queued（默认，不加 `--start`），正文写到持锁会话可直接开工，并注明「由 /discuss 会话建件，派发与归档由持锁会话完成」；`bin/fm-tasks-axi.sh show <id>` 显示 `state: queued` 即建件完成。
     随后交棒（本会话唯一允许写的舰队状态）：跑 `bin/fm-inbox.sh note --request-id discuss-<task-id> -- "<task-id>：船长已表态，请直接派发"` 追加一条 `check` 唤醒；重复执行回 `replay`；退出码 3 为已存未播，用打印出的 note id 跑 `announce <note-id>` 补播；其他非零退出如实报告。

## Plannotator 审阅

- 把可执行定稿方案写入系统临时目录（`$TMPDIR` 或 `/tmp`），默认自包含 HTML（船长指定格式时按指定格式）。
- 用 `plannotator annotate <文件路径> --gate --json` 启动（带 `--gate` 才会显示 Approve 按钮）。
- 本机有可用 Tailscale 网络时，设 `PLANNOTATOR_REMOTE=1 PLANNOTATOR_PORT=<空闲端口> PLANNOTATOR_URL_HOST=auto` 启动，只把 Tailscale 直连地址发给船长（`share.plannotator.ai` 没有回传通道；不用 `--tailscale`，它依赖 `tailscale serve` 权限与 WhoIs owner / allowlist 校验，在 tagged 设备上容易被拒或 403）。
- 收到 `annotated` 或带 `feedback` 的结果：按批注更新同一份文件并重新打开；收到 `dismissed`：向船长确认继续还是中止。
