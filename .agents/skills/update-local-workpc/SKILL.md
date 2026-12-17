---
name: update-local-workpc
description: 更新本机与 ssh://cnife.work-pc 的 firstmate，并让两边和 cnife fork 的 main 对齐到同一提交与文件树。
user-invocable: true
disable-model-invocation: true
metadata:
  internal: true
---

# update-local-workpc

手动触发的版本对齐流程：把本地、`ssh://cnife.work-pc` 和 `cnife` fork 的 `main` 同步到同一提交、同一文件树，不丢任何已有工作。

开工前读 `data/learnings.md` 的「本机踩坑」，对照当前环境核对本地、work-pc、`origin/main`、`cnife/main` 的实际状态，并先运行 `bin/fm-update.sh` 取得当前受保护更新流程的结论；它若能完成收敛就按它执行，只有它因分叉线跳过时才走下面的手动流程。

## 步骤

1. 盘点三方状态与 work-pc 工作区。
   检查本地、work-pc、`origin/main`、`cnife/main` 的 SHA、分支和 ahead/behind；查看 work-pc 的 `state/.lock` 与对应进程、未提交/未跟踪文件和独有提交。有活跃会话或锁状态不明时停下问潭渊。记录 work-pc 的全部工作区改动和独有提交，后续全程保留。
   完成标准：清楚两边相对上游和 fork 的差集，以及 work-pc 需要保留的文件与提交清单。

2. 建回滚点并吸收 work-pc 独有提交。
   本地和 work-pc 各建 `backup/main-pre-<日期>`，推到 fork；记下 `cnife/main` 旧 SHA。把 work-pc 独有提交抓回本地并合入本地历史（cherry-pick/重放，内容保持一致）。
   完成标准：两边都有备份分支，work-pc 的独有提交全部进入本地历史。

3. rebase 到最新上游。
   fetch `origin` 后 `git rebase origin/main`。冲突按保留两边语义处理；已被上游取代的本地补丁按 `data/learnings.md` 处理。遇到设计取舍或需要改本地补丁语义时停下问潭渊。
   完成标准：`HEAD..origin/main` 计数为 0，本地补丁按预期保留，没有冲突标记残留。

4. 检查并推送 fork。
   只跑与冲突文件相关的语法和受影响测试；用备份提交对照区分既有失败，既有失败记入汇报而不修。检查结束确认版本文件没有临时改动，测试产物和临时提交不进入推送；确认 HEAD 与工作区只有预期内容后，向潭渊列出旧 SHA、目标 SHA、备份分支和推送目标，取得当前明确授权再执行 `git push --force-with-lease=main:<旧cnife/main SHA> cnife main`（本次指令已明确授权该强推时可直接执行），随后推备份分支。
   完成标准：`cnife/main` 指向本地 HEAD，推送只包含预期内容。

5. 让 work-pc 收敛到同一提交。
   确认 work-pc 独有提交已并入目标并有补丁或树一致性证明后，向潭渊说明 work-pc 将移动到的目标提交并取得当前明确授权（可与上一步推送一并请示；本次指令已明确授权时可直接执行），再在 work-pc 上 `git fetch cnife` 并 `git reset --keep cnife/main`；原有未跟踪文件保持不变。
   完成标准：work-pc HEAD 与本地一致，原有未跟踪文件逐项完整且内容未变。

6. 收尾核验与汇报。
   核对本地 HEAD、`cnife/main`、work-pc HEAD 相同且文件树哈希一致；两边已跟踪文件均无 `git diff`/`git diff --cached` 改动，且工作区没有新增未预期文件；work-pc 原有未跟踪文件逐项仍在。指令面（`AGENTS.md`、`bin/`、`.agents/skills/`）有变化时，按 `.agents/skills/updatefirstmate/SKILL.md` 的生效契约说明哪些运行中会话需要重启；重读不算生效。汇报提交号、并入的上游提交、保留的本地补丁数、备份分支、冲突处理、work-pc 原有未跟踪文件状态和会话重启需求。

## 边界

- 锁被拒时遵守 `AGENTS.md` 的只读契约并汇报诊断，等潭渊指示。
- 一次性只做版本对齐：不顺手修既有 bug，不派发其他任务，不改 `projects/`，不创建或修改 `config/self-update-source`。
- 只推 `cnife` fork，`origin` 只拉不推。
- 网络临时 TLS 错误重试一次；锁、权限或冲突没有把握时停下问潭渊。
