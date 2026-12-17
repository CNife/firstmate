# HTML 纪要版式参考

生成自包含单文件 HTML（零外部 CDN、脚本或字体依赖），兼顾屏幕阅读与打印归档（`@media print` 去掉阴影并设置 `break-inside: avoid`）。

## 页面结构与视觉组织

1. **Hero 元信息头**（`<header class="hero">`）
   - 顶部类别徽标（如 `会议纪要 · YYYY-MM-DD`）与大标题。
   - 4 列自适应网格（`.meta-grid`）：时间与来源（时长、发起人/日程）、现场参会人、线上连麦（未确认身份用醒目琥珀色徽标标出）、会中提及人员。
2. **核心结论速览**（`section.card` + `.summary-grid`）
   - 将拍板结论拆为 3-4 张浅色语义卡片（蓝=架构定位、红=边界/红线、绿=技术选型、琥珀=合规/审批路径），每张含小标签、加粗短标题与 1-2 句结论。
3. **当前进展与链路图**（`section.card` + `.flow`）
   - 列表说明现状后，用横向 flex 流程条（`.flow-step` + `.flow-arrow`）直观呈现核心数据流或审批流，避免依赖外部图表库。
4. **核心议题讨论详情**（`section.card`）
   - 按「议题一 / 议题二 / ...」分节，每节用要点列出各方关切、技术约束与达成共识。
   - 含关键节点或链路时补一条流程条。
5. **行动分工与待确认事项**（`section.card`）
   - 表格列：负责人（含角色备注或待确认徽标）、具体分工（编号条目）、前置依赖与交付物。
   - 表格下方放琥珀色左侧边框提示条（`.callout`），集中列出全部待确认事项。

## 配色与基础 CSS 令牌

```css
:root {
  --bg: #f6f8fb;
  --surface: #ffffff;
  --surface-muted: #f1f5f9;
  --text: #0f172a;
  --text-secondary: #475569;
  --border: #e2e8f0;
  --accent: #2563eb;
  --accent-soft: #eff6ff;
  --green: #0f766e;
  --green-soft: #f0fdfa;
  --amber: #b45309;
  --amber-soft: #fffbeb;
  --red: #b91c1c;
  --red-soft: #fef2f2;
  --radius: 12px;
}
```

- 正文容器 `max-width: 1040px; margin: 0 auto;`，中文字体栈优先 `-apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", sans-serif`。
- 专有名词、字段名、端口与命令用等宽 `<code>` 标签轻量高亮。
