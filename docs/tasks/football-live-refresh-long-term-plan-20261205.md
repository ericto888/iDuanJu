# 足球赛事首页刷新长期方案

- 日期：2026-12-05
- 仓库：`ericto888/iDuanJu`
- 基准分支：`fix/espn-live-refresh-partial-results`
- 当前工作分支：`fix/espn-live-refresh-partial-results`
- 性质：长期设计基准 + 实现进度 + 验收记录；后续代码修改必须继续满足本文的目标与非目标
- 验证原则：不自动触发 XCTest、编译或 IPA；仅在用户明确授权后手动执行
- 关联文档：`docs/tasks/football-live-data-refresh-audit-20261204.md`

## 1. 结论

当前分支已经完成从“逐场 Snapshot 为主”到“联赛 Scoreboard 为主、单场 Snapshot 只做纠偏”的关键转向。这是正确的长期方向，应继续保持。

但当前实现仍不能视为完成：

- `STVTests` 目标存在编译阻塞，新增测试无法运行；
- 单场纠偏失败状态会粘滞，可能让 `isStale` 长期为真；
- 新鲜度仍然只有一个 `isStale` 混合开关，未区分“赛程失败 / 单场失败 / 内容未推进”；
- 请求量仍缺少全局预算与抖动，20 秒整批 Scoreboard 在多联赛下可能触发 429；
- 首页 1 秒 ticker 会持续重算整页；
- 缺少条件请求、内容指纹、per-event 调度和 CI 编译门禁。

长期目标不是“用更多请求换实时”，而是：

> 用联赛 Scoreboard 保证赛程与状态的权威性，用单场 Snapshot 纠正个别异常，用明确的新鲜度和时间驱动展示保证用户可理解，用请求预算和可观测性保证长期可运行。

## 2. 当前实现盘点（f978236）

### 2.1 已经正确的部分

| 能力 | 当前实现 | 评价 |
|---|---|---|
| 静态赛程/动态比分分离 | 赛程缓存 + Scoreboard 分区刷新 | 方向正确 |
| 联赛 Scoreboard 为主 | 每个到期联赛先刷新完整分区 | 正确 |
| 单场 Snapshot 纠偏 | 只处理开球后仍 scheduled、或直播时钟/比分停滞的比赛 | 正确 |
| 按联赛独立调度 | `nextDueAt`、失败退避、429 截止时间 | 正确 |
| 部分失败保护 | 只替换成功联赛，失败联赛保留旧数据 | 正确 |
| 旧响应保护 | revision + `isStale` 拒绝状态/period/clock 回退 | 正确，需补测试 |
| 展示态统一 | 分类、计数、徽章、卡片共用 `displayState` | 正确 |
| 时间驱动展示 | 首页 1 秒 tick 驱动 `displayNow` | 方向正确，频率需调整 |
| 手动刷新 | 全量 Scoreboard + 纠偏 | 正确 |
| 激活刷新 | 进入赛事中心强制刷新全部选中联赛 | 正确 |
| 429 处理 | 遵守 `Retry-After` 并持久化截止时间 | 正确 |
| 跨 DST 日期 | 本地日按日历展开 UTC 日期 | 已修复 |
| 跨本地午夜/时区切换 | 首页日期跟随“今天”，并强制刷新新查询 | 已修复 |
| Scoreboard 失败退避 | 联赛调度保留失败退避与 Retry-After 截止时间 | 已修复 |

### 2.2 仍然不足的部分

| 问题 | 影响 |
|---|---|
| 测试目标编译失败 | 所有新增回归测试无法运行 |
| 单场失败集合粘滞 | `isStale` 可能长期为真，缓存 TTL 长期为 0 |
| `isStale` 语义混用 | 赛程失败、单场失败、内容未推进无法区分 |
| 无请求预算与抖动 | 多联赛 20 秒整批刷新可能触发 429 |
| 无 per-event 调度 | 所有异常 event 共用统一冷却，无法按优先级/失败次数退避 |
| 无内容指纹 | “请求成功”和“数据推进”仍可能混淆 |
| 无条件请求 | 已采集 ETag/Last-Modified，但未用于 304 校验 |
| 1 秒全页重绘 | 长列表持续计算，后台/详情页仍运行 |
| 24 小时赛程缓存 | 激活时已强制刷新，但其他读取路径仍可能复用旧赛程 |
| 无 CI 编译门禁 | 签名变更可以进入分支而不被发现 |

## 3. 设计目标与非目标

### 3.1 目标

1. **正确性**：比分、状态、阶段、时钟不因旧响应回退；失败不丢数据；详情与首页一致。
2. **有界性**：任意时刻请求量可计算、可封顶，不随直播场次数线性增长。
3. **可降级**：超时、429、解析失败、部分日期失败时保留旧数据，并明确展示数据时间。
4. **可观测**：每轮刷新能回答“哪个联赛、哪个 event、哪一层、为什么没有更新”。
5. **可验证**：单元、集成、UI、真机回归均覆盖 5 联赛 10+ 场直播场景。

### 3.2 非目标

- 不做每秒级实时；
- 不通过绕过 ESPN 限流来提升刷新；
- 不在客户端伪造比分、阶段或比赛时钟；
- 不把详情 Summary 作为首页比分的第二写入源。

## 4. 领域模型

### 4.1 三层数据分离

| 数据 | 变化频率 | 建议存储 | 刷新来源 |
|---|---|---|---|
| 联赛/日期/对阵/开球时间 | 很低 | 赛程分区缓存 | Scoreboard |
| 状态/比分/period/clock | 高 | 事件状态 + 短时观测 | Scoreboard 为主，Snapshot 纠偏 |
| 详情统计/事件时间线 | 中 | 详情独立缓存 | Summary |
| 联赛目录/赛季元数据 | 极低 | 长期缓存 | 目录接口 |

### 4.2 每条比赛建议记录的时间

- `lastObservedAt`：最近一次收到该 event 响应的时间；
- `lastChangedAt`：状态/比分/period/clock 真正变化的时间；
- `sourceUpdatedAt`：响应头 `Date`、`Last-Modified` 或可信上游时间，没有则为 nil；
- `lastSource`：Scoreboard / Snapshot / Summary；
- `failureStreak`、`nextDueAt`、`cooldown`：调度状态。

### 4.3 三种“直播”概念

1. **上游确认直播**：ESPN 明确返回进行中；
2. **已到开球时间、数据待确认**：本地时间已过开球，但上游仍为 scheduled；
3. **数据陈旧**：最近一次成功确认超过阈值。

展示层必须区分 1 和 2。把 2 直接写成“直播中”并显示空比分，会把上游问题伪装成正常直播；更合适的是“已开球 / 等待数据”或“直播中（数据更新于 12:03）”。

## 5. 目标架构

### 5.1 Transport

- 统一请求预算：全局并发上限 + 令牌桶，而不是只限制联赛任务数。
- 结构化错误：`timeout / 400 / 404 / 408 / 429 / 5xx / decode / incomplete / cancelled`。
- 条件请求：保存并发送 `ETag`、`If-None-Match`、`Last-Modified`；304 视为“请求成功、内容未变”。
- 429 只按 `Retry-After` 退避，不通过切换 Host 绕限流。
- 每个请求携带 `refreshID`，贯穿 Service、Store、Scheduler 日志。

### 5.2 Provider

- 保留联赛/日期分区结果，不把部分失败折叠为整批成功。
- 输出结构化结果：成功、合法空、部分成功、失败、解析不完整。
- 对 `events=[]`、`events 非空但映射为 0`、`部分日期失败`分别标记。
- 记录响应头元数据，供新鲜度判断与诊断使用。

### 5.3 Service

- 联赛级滚动队列，最多 2–3 个并发；每个联赛完成即回调。
- per-league in-flight 去重：同一联赛同一时刻只允许一个 Scoreboard 请求。
- 手动刷新遇到 in-flight 请求时最多排一个 follow-up，不创建第二套请求风暴。

### 5.4 Store

- 单一写入口，保留 revision、generation、旧响应保护。
- 增加 `LeagueRefreshState`、`EventRefreshState`，替代布尔失败集合。
- 成功/失败清理按作用域进行：
  - 单场成功只清该 event；
  - 联赛 Scoreboard 成功清该联赛所有 event 失败；
  - 查询切换不继承其他日期的失败状态。
- `isStale` 拆分为 `scheduleStale`、`liveSnapshotStale`、`contentFreshness`，不再共用一个布尔值。

### 5.5 Scheduler

两层调度：

1. **League Scheduler**：负责赛程分区、发现、一致性检查。
2. **Event Scheduler**：只选择异常 event，按事件独立退避和冷却。

统一请求队列优先级：

1. 用户手动刷新；
2. 正在直播且异常的比赛；
3. 开球窗口内仍为 scheduled 的比赛；
4. 普通直播联赛的整批刷新；
5. 普通赛程兜底；
6. 完场低频校验。

### 5.6 Presentation

- 分类、标签、卡片主体、详情读取同一份规范化状态。
- 展示时间只来自一个 `displayNow` tick。
- 本地时钟只在确认直播且 period 明确时插值，半场/加时边界停止。
- 明确展示“数据更新于 HH:mm:ss”，失败时显示对应作用域的提示。

## 6. 刷新策略

### 6.1 分层刷新

| 层级 | 触发条件 | 目标频率 | 说明 |
|---|---|---|---|
| L0 Scoreboard | 联赛分区到期 | 有直播：30–60 秒；仅赛程：5–10 分钟；完场：低频 | 主真相源，负责发现新增/改期/缺失 |
| L1 Snapshot | 仅异常 event | 事件级 120 秒起；加时/点球可更短 | 只纠正开球未切换、直播停滞 |
| L2 手动刷新 | 用户下拉 | 立即 | 全量 Scoreboard + 异常事件纠偏，遵守 429 |
| L3 激活/冷启动 | 进入赛事中心/回前台 | 立即 | 先展示缓存并标明时间，再刷新 |
| L4 Detail/Summary | 详情页 | 按状态 60/120 秒 | 不写回首页比分 |

### 6.2 每轮决策树

1. 联赛分区到期 → 拉完整 Scoreboard，更新全量赛程与状态。
2. Scoreboard 合并完成后，识别异常 event：
   - 原始 scheduled 且开球超过展示宽限；
   - live 且时钟/比分/period 长时间无推进。
3. 只对异常 event 发 Snapshot；每个 event 有独立冷却与失败退避。
4. 同一 event 连续失败 N 次 → 停止频繁重试，等待下一轮 Scoreboard 纠正。
5. 内容无变化 → 只更新 `lastObservedAt`；有变化 → 更新 `lastChangedAt`。
6. 失败 → 保留旧数据，按联赛/event 作用域退避，不影响其他分区。

### 6.3 请求预算

- `R_total = Σ 联赛分区请求 + Σ 异常事件请求 ≤ R_budget`
- 建议初始预算：20–30 请求/分钟；遇到 429 自动降速。
- 5 个联赛、每联赛 1–2 个 UTC 日、每 30–60 秒一次：约 10–20 请求/分钟。
- 异常事件通常个位数：约 5–10 请求/分钟。
- 加入确定性抖动，避免所有联赛在同一秒发起请求。
- 手动刷新可临时提升优先级，但不能突破全局预算。

## 7. 新鲜度与展示

### 7.1 新鲜度字段

每个联赛记录：

- `lastFullSuccessAt`、`lastChangedAt`、`completeness`、`failureStreak`、`nextDueAt`、`etag`、`age`。

每个 event 记录：

- `lastObservedAt`、`lastChangedAt`、`lastSource`、`failureStreak`、`nextDueAt`。

### 7.2 展示规则

- 上游确认直播：显示“直播中”、比分、时钟。
- 已到开球但未确认：显示“已开球 / 等待数据”，不得显示“直播中 + 空比分”作为已确认事实。
- 数据陈旧：显示“数据更新于 HH:mm:ss”，不隐藏旧数据。
- 手动刷新失败：显示对应作用域的错误，不展示“刷新成功”。

### 7.3 时钟插值

- 仅在确认 live 且 period 明确时，按本地经过时间推进显示分钟数。
- 半场、加时、点球边界停止或重置。
- 每次 Scoreboard/Snapshot 返回时校准。
- 不根据本地时间补比分、不推断比赛状态。

## 8. 失败与降级矩阵

| 失败类型 | 处理 |
|---|---|
| 超时/网络错误 | 该作用域短暂退避；保留旧数据；不影响其他联赛/event |
| 408/5xx | 有限指数退避 + 抖动 |
| 429 | 遵守 `Retry-After`；全局共享截止时间；手动刷新也不提前突破 |
| 400 | 不重试；记录参数/联赛/日期问题 |
| 404 | 允许一次备用 Host；仍失败则按联赛退避 |
| JSON/DTO 解析失败 | 标记解析失败；短延迟重试一次；不把部分结果当完整 |
| 部分日期失败 | 只更新成功日期；失败日期保留旧数据 |
| 部分联赛失败 | 只替换成功联赛；失败联赛保留旧数据并标记 |
| 单场连续失败 | 该 event 冷却；下一轮依赖 Scoreboard 纠正 |
| 内容不变 | 记录“请求成功但数据未推进”，不伪造 `lastChangedAt` |

## 9. 一致性与竞态

保留并强化：

- 单场与整批共用 revision；
- `isStale` 拒绝状态/period/clock 回退；
- 单场更新在整批请求期间完成时优先保留；
- 查询切换用 generation 拒绝旧回调；
- Summary 只写详情，不写首页比分。

长期补充：

- per-league in-flight 去重 + 单 follow-up；
- event 级 `lastObservedAt` 作为合并依据；
- 对“状态相同、内容不变”的响应只更新观测时间；
- 比分下降不单独作为旧响应判据，保留 VAR/官方修正场景。

## 10. 可观测性

每次刷新至少记录：

- `refreshID`、触发来源；
- 联赛、日期、eventID、请求类型、Host；
- HTTP 状态、耗时、重试次数、`Retry-After`；
- `Date`、`Age`、`ETag`、`Cache-Control`、CDN 命中信息；
- 原始 event 数、映射数、丢弃数、incomplete 原因；
- 内容指纹是否变化、变化字段；
- Store 接受/拒绝原因；
- 最终发布到 UI 的比赛数。

这些日志用于回答两个关键问题：

1. Scoreboard 是否系统性陈旧？
2. 单场纠偏是否真的比 Scoreboard 更新？

## 11. 测试与 CI

### 11.1 测试矩阵

- Provider：日期分区、DST、部分失败、解析不完整。
- Store：分区合并、失败保留、revision、`isStale`、失败清理、内容变化。
- Scheduler：per-league 到期、抖动、退避、429 截止时间、纠偏候选选择。
- Service：并发、去重、follow-up、快速联赛先发布。
- UI：开球 30 秒切换、无网络时时间驱动、stale 文案、手动刷新。
- 真机：5 联赛 10+ 场直播、弱网、切后台、连续下拉、切日期/联赛。

### 11.2 验证与构建门禁

- 不启用每次 push 自动 XCTest；避免无必要的 GitHub Actions 消耗。
- XCTest、Swift 编译和 IPA 构建由用户明确授权后手动执行。
- 手动验证前，先完成静态审查并确认本轮改动范围；未经授权不得触发 workflow。
- 真机回归结果记录在文档中；没有运行的测试不得标记为通过。

## 12. 分阶段路线图

| 阶段 | 内容 | 当前状态 |
|---|---|---|
| Phase 0 稳定化 | 测试签名源码修复、失败状态清理、失败作用域隔离、UI stale 语义 | 源码修改已完成；编译/测试未验证 |
| Phase 1 新鲜度模型 | per-event 观测/变化时间、来源、ETag/304、响应完整性 | 基础能力已实现；持久化/指标与结构化错误待完善 |
| Phase 2 刷新架构 | Scoreboard 主链路、EventRefreshState、令牌桶、抖动、in-flight 去重 | 主体已实现；仍需静态复核与真机观测 |
| Phase 3 展示正确性 | ticker 降频、时钟插值、分级 stale、延迟开球文案 | 首页展示 ticker 已从 1 秒降至 5 秒；时钟插值仍待评估，未伪造上游比赛时钟 |
| Phase 4 度量与决策 | 全链路 refreshID、HTTP/缓存/耗时日志、赛事变化与 P50/P95 | 主链路源码已实现；失败响应结构化入库、全辅助端点覆盖和运行验证仍待完成 |
| Phase 5 规模化 | 服务端聚合 + WebSocket/SSE，或商业实时数据源 | 可选 |

## 13. 待修 Bug 清单

### P0：阻塞验证/合并

1. **测试目标编译失败**
   - 位置：`STVTests/FootballLiveMapperTests.swift` 原第 632、647、660、676 行。
   - 当前状态：原四处旧签名调用已补齐；本轮又增加日期分区、缓存兼容、Coalescer 取消等回归测试源码。由于用户要求手动控制验证，尚未运行编译/测试，测试 target 是否可编译仍未验证。
   - 原因：`FootballLiveStore.isStale` 已新增 `periodNumber:` 参数，但这些调用仍使用旧签名。
   - 影响：`STVTests` 整个 target 无法编译，新增测试全部无法运行。
   - 修复方向：静态审查完成后，由用户授权手动编译/运行相关测试；不增加每次 push 自动 XCTest。

### P1：正确性/状态管理

2. **单场失败状态粘滞**
   - 位置：`FootballLiveStore.liveSnapshotFailures`、`applyLeagueRefresh`、`apply(.batch)` 清理逻辑。
   - 原因：只在单场成功或整批成功时清理；逐联赛分区成功不清理；已完场/不再异常的 event 也不清理。
   - 影响：`isStale` 可能长期为真，缓存 TTL 长期为 0，用户持续看到陈旧提示。
   - 当前状态：逐联赛 Scoreboard 成功按联赛清理 Snapshot 失败 key；失败提示仅针对当前查询中的 event，并在 15 分钟后过期。EventRefreshState 的失败退避独立保留，不会因一次健康 Scoreboard 轮询被清零。

3. **`isStale` 语义混用**
   - 位置：Store 多处 `isStale = ...`，Views 中的失败提示与缓存提示。
   - 原因：一个布尔值同时表示赛程失败、单场失败、内容陈旧。
   - 影响：提示文案、重试动作、缓存策略无法分别处理。
   - 当前状态：已拆为 `scheduleStale`、`liveSnapshotStale`，并以 `isStale` 作为兼容聚合值；内容时间戳已记录，完整 freshness enum/分级策略仍待完善。

4. **`activate` 与 `load` 的 stale 计算不一致**
   - 位置：`FootballLiveStore.activate`。
   - 原因：切回内存快照时只考虑联赛失败，未考虑单场失败。
   - 当前状态：`load`、`activate`、分区刷新和单场刷新统一调用 `updateFreshnessState()` 派生聚合状态。

### P2：扩展性/性能/体验

5. **无请求预算与确定性抖动**
   - 原因：每个到期联赛 20 秒整批刷新，多联赛时请求集中。
   - 当前状态：已加入 24 请求/分钟、4 个突发令牌、并发 3 的全局令牌桶；429 自动降速并逐步恢复，预算速率持久化；联赛稳定抖动只提前不延后截止时间。

6. **纠偏层缺 per-event 调度**
   - 原因：所有异常 event 共用 120 秒冷却，没有按失败次数、优先级独立退避。
   - 当前状态：已加入 EventRefreshState 的 `nextDueAt`、`failureStreak`，按 120/240/480/900 秒退避；自动/手动每轮分别最多 2/5 场。

7. **开球 mismatch 窗口仍为 4 小时**
   - 原因：长期 scheduled 的异常比赛会持续进入纠偏候选。
   - 当前状态：Snapshot mismatch 窗口已收窄至开球后 15 分钟，并限制每轮纠偏数量。

8. **1 秒全页 ticker**
   - 原因：`displayNow` 每秒变化，整个首页与所有可见卡片重算。
   - 修复方向：5–10 秒 tick、`TimelineView` 或按开球点一次性定时；非 active/不可见时暂停。

9. **缺少条件请求与内容指纹**
   - 原因：虽然采集了 ETag/Age，但没有 304 校验；`sourceUpdatedAt` 仍为 nil。
   - 当前状态：已加入 ETag/Last-Modified 条件 GET、304 响应体复用与不完整响应失效；EventRefreshState 区分 `lastObservedAt`、`lastChangedAt`、`lastSource`。条件响应体目前仅进程内缓存。

10. **赛程缓存策略仍偏粗**
    - 原因：非空赛程 24 小时 TTL。
    - 修复方向：分区 TTL 分级；激活时条件请求；不要把“赛程缓存”和“直播状态”共用一个 TTL。

11. **延迟开球可能被展示为直播**
    - 原因：`displayState` 在开球 30 秒后把 scheduled 提升为 live。
    - 当前状态：首页与详情页已区分“已开球 · 等待数据”和上游确认直播；分类仍按开球时间自动进入直播分组。

### P3：清理与一致性

12. `lastScheduledCorrectionAt` 已无使用，建议删除。
13. `lastError` 可能为空但 `isStale` 为 true，建议从结构化失败状态生成。
14. DEBUG UI 测试 fixture 未实现 Snapshot provider，长时间运行/开球窗口场景可能进入失败状态。
15. 失败信息会互相覆盖，建议按“赛程/直播”作用域分组展示。
16. 当前已在 Service 层按实例/联赛/日期合并重叠 Scoreboard 请求；仍需验证取消语义和快速下拉的单 follow-up 上限。

### 已由本轮远端提交解决/缓解的问题

- 单场 Snapshot 从主链路改为纠偏层；
- 到期联赛先刷新完整 Scoreboard；
- 首页下拉刷新覆盖全部选中联赛；
- 单场失败不再触发联赛级退避（Scheduler 不再使用 `failedLiveSnapshotLeagueSlugs`）；
- 重试提示改为“部分比赛数据更新失败”并走完整 Scoreboard；
- 本地日跨 DST 的 UTC 日期展开修复；
- 首页跨本地午夜/时区切换自动切到“今天”并强制刷新；
- 联赛调度重新保留 Scoreboard 失败退避。

## 14. 验收矩阵

| 场景 | 通过标准 |
|---|---|
| 冷启动首次加载 | 赛程立即展示；直播比赛在首次刷新后带比分/时钟 |
| 常驻首页跨过开球 | 30 秒内分类切换到直播；若上游未确认，显示“等待数据”而非矛盾状态 |
| 5 联赛 10+ 场直播 | 每个 event 在合理周期内更新；无单场请求风暴；429 可恢复 |
| 单联赛失败，其他成功 | 成功联赛更新；失败联赛保留旧数据；提示明确 |
| 单场连续失败 | 该 event 冷却；Scoreboard 仍持续纠正；不影响同联赛其他比赛 |
| 连续 HTTP 200 但内容相同 | `lastObservedAt` 更新，`lastChangedAt` 不更新 |
| 详情已更新、首页仍旧 | 日志能定位断点在请求、解析、Store 还是 UI |
| 切后台再回前台 | 轮询恢复；不出现重复请求风暴 |
| 连续快速下拉 | 复用 in-flight；最多一个 follow-up |
| 弱网/超时/429/主站不可用 | 不闪空、不丢比赛；提示准确；恢复后自动继续 |

## 15. 决策门：Scoreboard 还是 Snapshot

不要先假设哪一种更快，先用日志量化：

1. 同一 league/date，同时记录 Scoreboard 与 Snapshot 的 `lastObservedAt`、`lastChangedAt`、`sourceUpdatedAt`。
2. 计算 Scoreboard 相对 Snapshot 的内容变化延迟。
3. 若 Scoreboard 在大多数 live event 上延迟明显更大，保留“Scoreboard 为主 + 异常纠偏”，并适当增加纠偏权重。
4. 若 Scoreboard 足够新鲜，则把 Snapshot 严格限制在异常场景，降低请求量。
5. 指标包括：每联赛 P50/P95 延迟、429 率、内容变化率、stale 时长、请求/分钟。

## 16. 附录：已核实的 ESPN 行为与预算示例

### 16.1 已核实的接口行为

- `/apis/site/v2/sports/soccer/{league}/scoreboard/{eventID}` 返回裸 `Event` 对象，字段与整批 Scoreboard 中的 event 一致，包含 `status.clock`、`displayClock`、`period`、`type.state`、比分。
- 批量 Scoreboard 响应头观察到 `Cache-Control: max-age=7`；逐场接口未观察到更长缓存。
- Provider 已发送 `Cache-Control: no-cache` / `Pragma: no-cache`，但 CDN 仍可能返回旧快照，必须通过内容指纹和日志验证。

### 16.2 请求预算示例

- 当前：5 联赛 × 1–2 个 UTC 日 × 每 20 秒 ≈ 15–30 请求/分钟。
- 目标：5 联赛 × 1–2 个 UTC 日 × 每 30–60 秒 ≈ 10–20 请求/分钟，加异常纠偏 5–10 请求/分钟。
- 10 联赛时优先提高间隔、增加抖动，而不是提高并发。

## 17. 总结

- **架构方向已正确**：Scoreboard 为主、Snapshot 纠偏。
- **当前重点应从“增加刷新”转为“把状态、失败、新鲜度、预算做对”。**
- 先修 P0 编译与 P1 失败状态，再补 Phase 1/4 的新鲜度与可观测性，最后按真机数据决定 Snapshot 权重。
- 不建议在测试无法编译、失败状态不可清理的情况下继续扩展刷新策略。


## 18. 实施记录（2026-12-05）

### 第一轮：Phase 0 / P1 状态正确性

实施分支：`fix/espn-live-refresh-partial-results`

本轮代码基准：`4fa9463e24d3e201ac658c6b280097574e6c6df4`

已完成的源码修改：

1. 修复 `STVTests/FootballLiveMapperTests.swift` 中四处 `FootballLiveStore.isStale` 调用，补齐 `periodNumber:`，使测试调用与当前生产接口签名一致。
2. 将 `scheduleStale` 与 `liveSnapshotStale` 拆分为独立发布状态；保留 `isStale` 作为兼容聚合值，避免一次性破坏现有 UI 调用。
3. 统一通过 `updateFreshnessState()` 派生聚合状态，覆盖查询切换、缓存恢复、联赛分区刷新、单场纠偏和内存快照激活路径。
4. 完整成功的联赛 Scoreboard 按联赛作用域清除该联赛全部 Snapshot 失败 key；单场 Snapshot 成功仍只清除当前 event。
5. 缓存 TTL 改为依据 `scheduleStale` 决定，单场纠偏失败不再单独把仍有效的联赛赛程缓存 TTL 压为 0。
6. 增加联赛作用域 Snapshot 失败清理的回归测试源码。
7. 删除已无调用的 `lastScheduledCorrectionAt`。

尚未完成/验收限制：

- 本轮未运行 XCTest、Xcode 编译、模拟器、IPA 或 GitHub Actions；测试 target 是否已可编译仍待后续获准验证，不能标记为测试通过。
- Event 失败状态目前仍未完全升级为方案中的 `EventRefreshState`，失败次数、独立 `nextDueAt` 和过期策略仍待实现。
- `isStale` 已拆分为两个失败作用域，但完整的内容新鲜度（`lastObservedAt / lastChangedAt / sourceUpdatedAt`）尚未完成。
- 全局令牌桶、确定性抖动、per-league in-flight 去重、条件请求和 304 仍待实施。

下一步严格按本方案推进：先完成 Phase 0/P1 的静态复核和失败状态完整性，再实施 Phase 1 新鲜度模型与 Phase 2 全局请求预算 / Event Scheduler。验收标准仍以第 14 节验收矩阵为准，不降低目标。


### 第二轮：Phase 2 请求治理与 Event Scheduler 基础

本轮在第一轮状态修复基础上继续实施：

1. ESPN 所有接口共用全局 token bucket：初始持续预算 24 请求/分钟、突发容量 4、并发仍限制为 3；收到 429 后降低预算，随后无新 429 时逐步恢复；当前预算速率与 `Retry-After` 截止时间均持久化。
2. League Scheduler 增加基于联赛 slug 的稳定确定性抖动，且抖动只提前、不延后计划截止时间，避免多个联赛在同一秒集中请求。
3. 普通直播 Scoreboard 周期调整为 45 秒；半场 60 秒；加时/点球 30 秒。赛程兜底保持低频，开球边界仍由单独截止时间唤醒。
4. Store 引入 `EventRefreshState`，分别记录最近有意义推进、最近尝试、失败次数和下一次允许纠偏时间。
5. Snapshot 失败退避按 120 / 240 / 480 / 900 秒增长；成功联赛 Scoreboard 会清除该联赛 event 的可见失败标记；若该 event 仍无进展，则保留其失败次数和 nextDueAt，直到单场成功或数据实际推进；单轮自动纠偏最多处理 2 场，用户主动刷新最多 5 场。
6. 开球 mismatch 单场纠偏窗口从 4 小时收窄到开球后 15 分钟，超出窗口后依赖联赛 Scoreboard，不再持续对长期 scheduled 比赛发单场请求。
7. 增加 per-event 退避和联赛 jitter 的回归测试源码。

当前仍未完成：

- per-league in-flight 去重和单 follow-up 的完整 Service 级实现；
- `lastObservedAt / lastChangedAt / sourceUpdatedAt` 持久化模型、内容指纹和条件请求/304；
- 结构化错误、refreshID 全链路日志、完整内容新鲜度分级；
- 首页 1 秒全页 ticker 的局部化/降频与后台暂停；
- 赛程缓存按联赛/状态分级 TTL；
- “已到开球、上游尚未确认”与“上游确认直播”的展示态彻底分离。

验收限制不变：本轮仅进行源码静态审查，未运行任何测试、编译、模拟器、IPA 或 GitHub Actions。上述测试只表示源码已补充，不代表执行通过。


### 第三轮：Phase 1 新鲜度与 Service 去重基础

1. `EventRefreshState` 增加 `lastObservedAt`、`lastChangedAt`、`lastSource`；Scoreboard 内容不变时只推进观测时间，只有状态/比分/period/clock 有意义变化时才推进变更时间。Snapshot 成功也单独记录观测来源与时间。
2. Scoreboard 与单场 Snapshot 均使用 HTTP 响应接收时间作为 `receivedAt`，仅将 `Last-Modified` 写入 `sourceUpdatedAt`；HTTP `Date` 保留在响应元数据中，不误当成上游内容更新时间。
3. Provider 增加 ETag / Last-Modified 条件请求；收到 304 时复用对应 URL 的最近成功响应体，并刷新观测元数据。若 JSON 解码失败或事件结构不完整，会主动使该 URL 的条件缓存失效，避免反复复用坏响应。当前条件响应体缓存为进程内、有 128 项上限；尚未持久化原始响应体，冷启动首次请求仍走 200。
4. Service 增加按 service 实例、联赛和日期键控的 in-flight 请求合并，重叠请求共享同一结果；各调用方仍分别收到自己的联赛回调。
5. 新增 Service 重叠请求合并回归测试源码。

本轮实现边界：

- 条件请求的响应体缓存目前仅驻留内存，后续可结合现有磁盘赛程缓存评估是否值得持久化原始 JSON；不为追求 304 而额外增加大体积 UserDefaults 存储。
- `sourceUpdatedAt` 当前只使用可信的 `Last-Modified`，没有该响应头时保持 nil；HTTP `Date` 仅作为响应时间元数据。
- Service in-flight 合并按 service 实例隔离，避免不同测试 Provider 或不同配置实例误共享响应。
- 尚未完成的内容仍以本方案第 18 节前两轮清单及第 14 节验收矩阵为准，尤其是完整错误分类、refreshID、日志指标、UI ticker、分级赛程缓存和延迟开球展示态。

验证状态：仅静态检查源码和调用关系；没有运行测试、编译、模拟器、IPA 或 GitHub Actions。新增测试均未执行。


### 第四轮：Phase 3 延迟开球展示正确性

1. 增加 `isAwaitingUpstreamConfirmation(now:)`，明确区分本地开球时间已过、但 ESPN 仍返回 scheduled 的比赛。
2. 首页仍按原展示态规则把这类比赛移入直播分组，保持“开球后自动切换分类”的体验；但卡片徽标显示“已开球 · 等待数据”，中心显示“等待数据”，不再显示“直播中 + 空比分”。
3. 首页统计将“直播中”与“已开球待确认”分开计数；直播分组标题按是否包含待确认比赛调整。
4. 详情页比分头部采用相同的等待数据语义，避免首页与详情口径不一致。
5. 下拉刷新调用 Snapshot 纠偏时标记为用户主动请求，最多处理 5 场；自动轮询仍最多处理 2 场。

本轮没有改变上游事实状态：scheduled 仍保持 scheduled，不把本地时间推断写回比赛状态；仅展示层增加待确认状态。


### 第三轮：展示刷新成本优化（2026-12-05）

- 文件：`STV/FootballLive/Views/FootballLiveViews.swift`
- 首页 `displayNow` ticker 从每 1 秒更新调整为每 5 秒更新，减少整个赛事首页及可见比赛卡片的重复计算。
- App 进入后台时停止发布 `displayNow` 更新，轮询间隔降为 30 秒；回到前台由 `scenePhase` 变化立即校准显示时间，并恢复 Scheduler。
- 该 ticker 同时负责本地开球展示态过渡、跨本地午夜日期检测和设备时区变化检测；5 秒粒度将这些展示/日期检测的最大轮询延迟控制在约 5 秒，不改变 ESPN 网络刷新周期。
- 不通过本地插值伪造比赛时钟；比分、period、clock 仍以 ESPN Scoreboard / Snapshot 返回为准。
- 未运行 XCTest、Xcode 编译、模拟器、IPA 或 GitHub Actions；本轮仅完成源码静态修改，需后续静态审查及真机观察。

### 第五轮：部分联赛结果回归覆盖与剩余缺口确认

**本轮提交：** `d8cc57cca87f50177eec6e43bd5aa1daf32f3a18`

1. 测试构造器增加明确的 `leagueSlug`，避免测试比赛都落入同一个默认联赛身份。
2. 新增 Service 回归测试：一个联赛完整成功、另一个联赛返回不完整响应时，只把完整联赛纳入 `matches`，并保留成功/失败联赛集合与失败原因。
3. 新增 Store 分区合并测试：成功联赛使用新赛程替换旧分区，失败联赛保留上次有效比赛。
4. 静态复核确认 MapperTests 中四处 `isStale` 调用和 StoreTests 中两处调用均已传入 `periodNumber:`。

**明确的验证边界：** 只提交测试源码并完成文本静态检查；未运行 XCTest、Xcode 编译、模拟器、IPA 或 GitHub Actions。不能将新增测试描述为已通过。

**本轮确认的后续缺口：**

- Provider 目前按 UTC 日期顺序请求，但 `FootballLeagueScoreboardResult` 仍以整个联赛为完整性单位。一个 UTC 日期成功、另一个失败时，成功日期的映射结果会被 Service 当作不完整联赛结果整体排除。这样能保护旧数据不被部分结果清空，但尚未达到第 8 节“只更新成功日期、失败日期保留旧数据”的目标。下一轮需要补充 league/date 结果模型及 Store 的日期分区合并，不能简单把部分响应标记为完整。
- Phase 4 可观测性仍未完成：尚无贯穿 Transport / Service / Store / Scheduler 的统一 `refreshID`，也没有稳定输出请求耗时、响应缓存头、内容指纹、接受/拒绝原因及 P50/P95 汇总的诊断记录。
- EventRefreshState 仍为进程内状态；冷启动后事件级观测时间、纠偏失败次数和 nextDueAt 不保留。是否持久化应在明确数据保留期限和清理规则后实施。
- 目前仍没有构建或真机证据。继续静态开发不代表刷新时效、ESPN CDN 行为或 10+ 场直播负载已经验收。

**下一步顺序：** 先完成 league/date 分区结果及对应 Store 合并测试，再完成 refreshID 与最小诊断日志；随后静态审查请求取消、in-flight 合并和状态清理。所有原有验收矩阵保持不变。

### 第六轮：联赛内 UTC 日期分区的部分成功处理

**本轮主要提交：**
- `46593a8f7a3a54c274bb31bc6133738b81546d9c` — Scoreboard 结果增加成功/失败 UTC 日期集合；Service 保留部分成功日期的赛事。
- `a23a991912ec1865adf44ceab28b864ea23e0880` — Provider 按每个 UTC 日期记录解析、映射成功或失败。
- `aa3b0759a202acac599a646161c96370dfe10307` — Store 仅替换成功日期分区，失败日期及无开球时间的旧数据继续保留。
- `038496f1742a39b17edc4044efd5ccf7322e6fd3` — 移除整批回写，避免聚合结果把失败日期的旧赛事重新混入成功日期。
- `47644c3a2962d97d2c23f14c0c50e2238f69c77` — 两次重试若分别成功于不同 UTC 日期，合并成功日期与赛事结果。
- `9c94d872eb3639051b6fee19fbb03cbdbce9ede0` — 增加跨重试互补日期成功的回归测试。
- `db445c6d4e6bc7759d883151a80112bce5630e77` — 分区恢复后清理已过期的联赛重试截止时间。

**实现规则：**
1. 单个本地日查询涉及多个 UTC 日期时，每个 UTC 日期独立判定完整性。
2. 只有完整解析、映射的日期才进入成功集合；某个日期出现 HTTP/解码/赛事映射异常时，该日期保留旧分区。
3. 有成功日期时仍发布其数据；失败日期不清空、不覆盖。
4. 重试两次的成功日期取并集，持续失败日期取交集；不能因第二次恰好失败于另一个日期而丢掉第一次已经成功的数据。
5. 整批聚合结果不再二次覆盖 Store，避免把失败日期的旧数据混回成功日期。
6. 已从当前赛程移除的赛事同步清理对应的 revision 与事件轮询状态。

**静态验收覆盖新增：**
- 部分联赛成功、部分联赛失败。
- 成功联赛替换旧分区、失败联赛保留旧快照。
- 单个 UTC 日期成功时只替换该日期。
- 成功日期为空赛事时仍能清理该日期旧赛事（由分区合并规则保证）。
- 两次重试分别成功于不同 UTC 日期时合并两次有效结果。

**尚未完成：**
- 以上测试仍未执行；必须后续在手动测试窗口运行 XCTest 和 iOS 构建。
- Scheduler 目前仍以联赛为退避单位；某个 UTC 日期失败会让该联赛整体进入退避，尚未做到按 UTC 日期独立调度。
- 日期分区的失败原因目前仍以联赛级汇总文本显示，缺少每个 UTC 日期的独立错误详情。
- Phase 4 的统一 refreshID、耗时/缓存命中诊断、请求取消与 coalescer 生命周期审查仍待完成。

### 第七轮：请求取消与 in-flight 合并生命周期

**提交：** `175c496d4bef6956560789e95eee7540bae7cd2d`

- Scoreboard coalescer 为每个等待者登记独立 token；某个调用取消时只移除自己的等待关系。
- 同一请求已无等待者时，取消底层共享 Task 并清理 in-flight 状态；其他仍在等待的调用不会被误取消。
- TaskGroup 子任务在取消后不再调用 Store 回调，避免把用户切页/切查询造成的取消记录成真实联赛失败。
- 保留原有同联赛、同日期请求合并行为。

**静态限制：** 尚未执行并发取消 XCTest。一个等待者取消但仍有其他等待者时，取消者目前仍会等待共享请求结束后返回；底层请求不会被错误取消，但还没有实现单个等待者的即时脱离。

**下一步：** 为 coalescer 增加取消与多等待者回归测试；再完成 TaskLocal refreshID、HTTP/日期分区耗时与错误日志，以及按日期维度的错误诊断。仍不运行自动构建。

### 第八轮：混合日期错误的重试判定

**提交：** `98ae61ef0ece4d9a4aa7200ae5e64dc4581054a5`、`3520cd14505d232722a30af1267915e3798adf3b`

- 修正重试判定：一个 UTC 日期返回永久 HTTP 错误（如 400），不能因此屏蔽另一个 UTC 日期的临时网络错误。
- 现在先排除 429/限流，再扫描整条失败信息中的 HTTP 状态；只要存在 408/5xx 或明确的网络/连接/超时错误，就允许一次 Service 级重试。
- 新增回归测试覆盖“400 + 临时网络失败”混合错误后应触发重试并恢复完整结果。

**验证边界仍不变：** 只做源码静态检查，未运行新增 XCTest。

**静态复核补充：** `2ac8f197c3c5d66cb24d0d5120f6fd1b7cb6d6a3` 修正了日期分区合并代码中的 Swift KeyPath 转义；`831e73c3c61f7abc295d4255a5e3ba8cae00a191` 为新增 Store 分区测试显式标注 MainActor。仍未编译，后续必须以 XCTest/编译结果确认。

### 第九轮：按当前设备时区确定本地日，ESPN 查询仍使用 UTC 分区

**用户确认的时区规则：** 赛事日期、今日边界和本地日历行为跟随 iPhone 当前系统时区；不得固定使用东京、北京时间或 UTC。ESPN 请求仍使用 UTC YYYYMMDD 参数，这是上游接口分区，不等于把用户的“今天”定义为 UTC 日。

**提交：**
- `8d1220081ced82546cedee296b2d5dd0a0c3bf79` — 将本地日到 UTC 查询日期的展开 helper 改为可注入时区，默认 `TimeZone.autoupdatingCurrent`；按本地午夜到次日本地午夜的真实区间枚举 UTC 日期，不用固定 24 小时。
- `636fbe7451a414688202eb6845a4041e4bcfaa05` — Store 内存/持久化快照 cache key 增加时区标识，防止同一日期标签在时区切换后复用另一时区的赛程快照。
- `bdb6beb3dcbc1ee4246861849aee8aa640cba796` — 增加 UTC、东京、洛杉矶及纽约 DST 春/秋切换的日期展开测试。
- `5ec5ece509782a21e345e2a6f58b81db942dc171`、`576da2b01dbd80855e6d5252284980e0da473fb2` — 增加时区隔离 cache key 测试并更新原有缓存键断言。

**静态复核：**
- 首页已有 `TimeZone.autoupdatingCurrent.identifier` 监测；检测到时区变化或“今天”跨日时，会重新计算本地日期、重配 Scheduler 并强制刷新。
- Provider 的日期展开默认读取当前设备时区；日期分区键继续保持 UTC，与 ESPN API 的查询语义一致。
- 未运行 XCTest/编译，DST 与时区用例目前只是新增测试源码，不能宣称通过。

**仍待完成：**
- Scheduler 的失败退避仍以联赛为单位；需要把失败 UTC 日期集合、每个日期的 retry deadline 与单日期补拉接口打通。这里的 UTC 是 ESPN 请求分区；本地日跨越哪些 UTC 分区必须在当前设备时区下动态计算。
- refreshID 与结构化耗时/错误诊断尚未完成。

### 第十轮：单 UTC 日期分区请求入口（独立调度基础）

**提交：**
- `bc78a6a3b1ec69f193d372b1f18aee7e11a442e6` — Provider 增加只请求一个 UTC YYYYMMDD 分区的接口，不再把单日期重试扩展成设备本地日覆盖的全部 UTC 日期。
- `135cbea3a095142fcabb840fc8bbc1f954316783` — Service 增加单日期分区调用入口，并按 service 实例、联赛和 UTC 日期键合并完全相同的 in-flight 请求。
- `df7f005155381a18b57359123a6a4f112d09a427` — ESPN Provider 声明实现单日期分区能力。

**本轮行为：**
1. 单日期入口严格校验 UTC 日期键为有效的八位 `YYYYMMDD`，并校验日期 round-trip，拒绝非法日期。
2. Provider 只请求该 UTC 日期对应的 ESPN scoreboard URL；不调用 `utcDaysCovering(localDate:)`，因此不会顺带重拉相邻日期。
3. 单日期结果仍走既有 JSON 解码、赛事映射完整性诊断、条件响应缓存失效与响应元数据路径。
4. 成功结果的 `successfulDateKeys` 只包含本次 UTC 日期；失败结果的 `failedDateKeys` 只包含本次 UTC 日期。
5. Service 以 `service scope + league slug + UTC date key` 为去重键；不同 UTC 日期互不合并，同一日期并发请求共享结果。
6. 该入口目前是 Provider/Service 层基础能力，**尚未接入 Store 的日期级失败状态与 Scheduler 的日期级 due 队列**。在接线完成前，现有首页轮询行为仍然是联赛级，不能宣称已经实现日期独立退避。

**下一步必须继续完成（不可跳过）：**
- Store 增加按 `leagueSlug + UTC dateKey` 索引的失败次数、错误详情、retryNotBefore 与最后成功时间；成功日期只清除自己的失败状态。
- Store 增加单日期分区刷新写入路径：只替换该 UTC 日期的旧比赛，其他日期及其他联赛完全不动；空成功结果也必须清理该日期旧赛事。
- Scheduler 根据设备当前时区把所选本地日映射到 UTC 日期集合；每个日期独立计算正常刷新周期与退避，失败日期到期时调用 Service 单日期入口。
- 首次加载/用户主动刷新仍可请求所选本地日覆盖的全部 UTC 日期；后续自动刷新仅请求 due 日期，不能每次退回整日全量请求。
- 加入 UTC 日期独立失败、互不阻塞、成功清理、空结果清理、日期时区/DST 映射、取消与并发合并回归测试。
- 随后完成统一 refreshID 和请求耗时/缓存命中/响应大小/结果变化诊断。

**验证边界：** 本轮只完成源码修改与文本级静态检查；未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。不得将该入口描述为已编译或已运行验证。

### 第十一轮：Store 与 Scheduler 接入 UTC 日期级刷新

**提交：**
- `b1c5bf5064dc599fc1797ade7dafd2fe8d0d0583` — Store 增加 `leagueSlug + UTC dateKey` 失败状态、错误详情、独立重试截止时间及单日期写入路径。
- `037e93da2d70a6595025cb13b1afdcbadde40e0e` — 初次整日/整批加载时，把 Provider 返回的成功/失败 UTC 日期写入日期级状态。
- `42538502759538839773961036ef5c897a9966d8` — Scheduler 改为按 `leagueSlug + UTC dateKey` 建立 due 队列，到期时调用 Service 单日期接口。
- `38ae056eb6f8f33e6460e1ccfead50e0901c0f74` — 修正旧联赛失败状态回退逻辑，只影响自身联赛。
- `7c6d49110753212f0ee42c47b0aa97c14107eb2d` — 防止过期 generation 的日期请求回写新查询。
- `b2f1fce37f57ee501c99e1c379066160ff4248b6` — 日期分区合并时同步更新直播进度观测。
- `a9d46c4b06240475f9e35e225ef11267676502c8` — 设备本地日到 UTC 分区展开函数可注入时区，便于确定性回归测试。
- `7447cfd7956c171dbc3e4dd291d0ebb90516a4c9` — 新增日期级退避和 Tokyo/Los Angeles/New York（含 DST）分区展开测试源码。

**本轮实现：**
1. Store 以 `leagueSlug|YYYYMMDD` 保存失败次数、失败原因、retryNotBefore；成功只清除自己的日期状态，失败只更新自己的日期状态。
2. 单日期成功仅替换该联赛、该 UTC 日期的赛事；成功返回空赛事也会删除该日期旧赛事。其他日期、其他联赛和无开球时间赛事保持不动。
3. 日期级退避为 30s、60s、120s、240s、300s 封顶，并尊重 Provider 给出的更晚 retryNotBefore。
4. 初次整日加载返回的 successfulDateKeys/failedDateKeys 会同步到 Store 日期状态。
5. Scheduler 对设备本地选中日期展开 UTC 分区，每个联赛/日期独立计算刷新间隔和退避；自动轮询只请求到期日期，不再对整个联赛重拉本地日覆盖的所有 UTC 日期。
6. 日期分区刷新仍经过共享 ESPN Service/Provider 请求路径；直播单场纠偏仍在比分分区刷新后执行，不改变其数据职责。
7. 日期计算采用 Calendar 本地日历边界，再枚举相交 UTC 日，避免把 DST 的 23/25 小时日期错误当作固定 24 小时。

**尚需处理的边界：**
- 首次整批请求若在 Provider 层直接抛错、没有返回具体 failedDateKeys，当前 Scheduler 以联赛级失败作为该联赛当前本地日 UTC 分区的兼容回退；下一次单日期请求成功后逐个解除。后续可将网络级失败明确分配到每个被请求日期。
- 当前日期级失败状态保存在 Store 内存中；跨 App 重启后，赛程快照可恢复，但失败 streak/deadline 尚未持久化。需结合诊断/缓存方案决定是否持久化，不能误把缓存时间当作失败状态。
- 目前日期请求是逐个 await，遵守现有 Provider 全局并发限流；后续可在保留限流的前提下增加受控的日期级并发，不能让多个日期刷新挤占 ESPN 请求预算。
- 统一 refreshID、每日期请求耗时/响应大小/缓存命中/结果变化诊断仍未完成。

**验证边界：** 只提交源码和回归测试源码，未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。当前不能宣称日期级刷新已通过运行验证。

**第十一轮后续静态审查补充：**
- `b2f1fce37f57ee501c99e1c379066160ff4248b6` — 单日期成功合并时同步更新直播进度观测。
- `9451668b30354e593f7a20d38501940bfc20625f` — Scheduler 的日期展开与 Provider 保持同一输入契约：UI 传入的是“本地年月日编码为 UTC 午夜”的日期值，先按 UTC 取年月日，再在设备时区重建本地午夜；不能直接对 UTC 午夜调用设备时区 startOfDay（洛杉矶等 UTC 负时区会错一天）。
- `f9f2f5bc3d9a92fd67a706bafb0be6be59050440` — 日期筛选改用显式闭包，降低 Swift 函数引用推断风险。
- `fb3b2a4e27a2859eaaa56ac3e473cda4ac3c302c` — 增加“成功但空赛事”必须删除该 UTC 日期旧赛事的回归断言。
- `3f6a804d97bbb01085b991f93bf83924cf83ad44` — 时区回归测试改用与 UI 一致的 UTC 午夜日期编码。
- `1511466c0a1dc010d096e05e9d1c0c01e81ab38e` — 单日期重试失败时也将旧快照以 stale 状态写入缓存，防止失败导致已确认赛程在重启后丢失。

上述补充仍未改变验证边界：只做源码/差异静态审查，未运行任何 XCTest、编译或构建。

**第十一轮并发与加载状态补充：**
- `3fa5c85dd2bd532572a406000734b6934a22b8cd`、`6d31dfc38c6278fbb05a6636e8c656f282475a08` — Store 日期刷新加载态改为引用计数，避免多个日期并发时第一个完成的请求提前关闭加载态；旧 generation 的任务结束也会释放计数，但不能清除新 generation 的加载态。
- `3b7a58ab099137188109a149d9dc908c56aa099d` — Scheduler 对到期 UTC 日期按最多 3 个一组并发刷新，与 ESPN Service 现有三路并发预算对齐；日期刷新结束后再统一更新各自的调度状态。
- `28bb3580dd09dae4b67be68f5ffd3455fdc8ce32` — 移除单个日期完成时提前清空共享加载态的路径，统一由引用计数收尾。

**第十一轮最终收敛补充：**
- `c266d8563ba5aa23c4db267725f38bd2e1030397`、`f2b7cd821db905fe9bec6f26e3eb56fc27f0c28d` — 新增 Service 单 UTC 日期调用契约测试源码，并避免 XCTest async autoclosure 用法。
- `dae70c90370faa816acc6f8a90c885e359f9ed6f` — Scheduler 使用日期级 30/60/120/240/300 秒退避，不再误用原联赛级 60 秒起步策略。
- `ec0976b60d69cf3cf3b7f0804983f37cad12453e` — 旧联赛级 retry deadline 汇总日期级最晚截止时间，保持兼容状态与日期级调度一致。
- `808b295bf2434f5e1812cebb8f2c4f55a867d516` — 补记前述日期级并发、缓存保留及日期编码审查结论。

**第十一轮最终静态复核追加：**
- `c266d8563ba5aa23c4db267725f38bd2e1030397` — 增加 Service 精确单 UTC 日期请求的契约测试。
- `f2b7cd821db905fe9bec6f26e3eb56fc27f0c28d` — XCTest 异步断言改为先 await 再断言。
- `3f6a804d97bbb01085b991f93bf83924cf83ad44` — 日期展开测试改为模拟 UI 传入的 UTC 午夜日期编码。
- `3fa5c85dd2bd532572a406000734b6934a22b8cd`、`6d31dfc38c6278fbb05a6636e8c656f282475a08`、`28bb3580dd09dae4b67be68f5ffd3455fdc8ce32` — 并发日期刷新采用引用计数管理共享 loading 状态，避免单个日期先完成就提前结束 loading；被新 generation 淘汰的旧任务仍会释放计数。
- `3b7a58ab099137188109a149d9dc908c56aa099d` — 到期日期最多三路并发，保持与 ESPN 请求预算一致。
- `dae70c90370faa816acc6f8a90c885e359f9ed6f` — 日期级调度实际使用 30/60/120/240/300 秒退避，与 Store 状态一致。
- `ec0976b60d69cf3cf3b7f0804983f37cad12453e` — 兼容联赛级 retry deadline 汇总对应联赛的日期级最晚截止时间。

**下一阶段仍按原方案推进：** refreshID 全链路贯通；日期级请求诊断（耗时、HTTP 状态、响应大小、缓存命中、结果变化）；日期失败状态跨重启策略；Coalescer 多 waiter 独立取消回归覆盖；最后做完整静态审查。未运行 XCTest/编译/构建。

### 第十二轮：refreshID、ESPN 诊断、失败状态持久化与并发回归

**本轮主要提交：**
- `f9c188ffc3a6dbaad052da15aa7359e9f1ed5993` — 修复日期分区并发刷新最后一个请求结束后没有清除 `isLoading` 的问题。
- `6fe31bdfe690bd4a9d2232ca865e0f4508deac60` — 日期刷新计数改为按 generation 隔离，旧查询退出不会影响新查询的 loading 状态。
- `89261ed3b05163eb90e97bd98ab27f0f1c70901b`、`70a94d0e2e6c78ed28fb22d48f345ac4b648f027`、`423de21186c167f5323309b583fe83fc6c0584f6`、`6ecd1b98538e45356b8617b5d73c05cdc4a6bd03` — refreshID 从 Store/Scheduler 传入 Service 和 Provider，覆盖首次联赛/日期请求及单 UTC 日期重试，并写入 HTTP 请求头 `X-iDuanJu-Refresh-ID`。
- `660bf9b465a71dcce57466adb6123b9b4bed28e0`、`d972b957f97905a54b83e0e31c5d86145ade379c`、`90b4371b3b65a5c72be752938ed36dc15179652e` — 响应元数据增加 refreshID、耗时、HTTP 状态、响应/复用 payload 字节数和缓存处理方式；请求日志记录成功/失败及 UTC 日期；304 重新验证识别为使用缓存 payload。
- `ad0c4b9e043c5b9d8927d2bb1f3cc9af9e0ffbdf`、`7582e1d3c32ac083c18fad048d2fe7b2c26b739b`、`5388f615a0c22524dfeca790f3719ac0101cc7ac` — Store 记录每次成功合并的赛事新增/更新/移除数量，并按联赛最近 50 个响应统计 P50/P95 延迟和 cache-backed 数量；共用请求时以真实物理响应的 refreshID 关联诊断。
- `eeba52b0a72bdb824390aac2b85fa8e2a2e7a90a`、`127e3644e0ffbbf046226c466fa059be6210a7b9`、`934188d20978ca445dbf2f1be6cd261813f90879` — 增加 Coalescer waiter 计数测试入口，以及一个等待者取消不应取消共享请求、最后一个等待者离开应取消底层请求的回归测试源码。
- `1e5351b2d05c20835f2e9feaec03bd11e64c0373`、`b354768925c2d5c299f7d5127139023e200d4f46`、`5ffbcecd7165408a64209648e56a46259eb5531c`、`c4e86641a5172d303cd8db5d26535ed63f7345dd`、`558b3029c65ab1d97e19d2ec32e449fc982403d4`、`a9d92ede7dcb9e87a0f0621f1b569e4833f6d1dc`、`95513930270f9291b721623183a34e617c147f93`、`226e0409269a5723e7f1454e878fda2c2278d54e` — 日期级失败 streak、错误详情和 retryNotBefore 随比分缓存快照持久化；从磁盘恢复时只恢复当前本地日期覆盖的 UTC 分区，并保留旧缓存 schema 兼容；增加缓存往返测试源码。

**本轮设计约束与审查说明：**
1. Coalescer 仍按 Service scope + 联赛 + 日期合并重叠请求，不把 refreshID 加入去重键，避免牺牲已有的并发请求合并能力。若多个逻辑刷新共享同一个物理请求，诊断使用实际发出 HTTP 请求的 refreshID。
2. 最近 50 条诊断记录有界保留；P50/P95 仅统计成功获得响应元数据的请求，失败请求单独记录错误和耗时。
3. 304 的 `responseBytes` 表示交给解码层的缓存 payload 大小，不代表 304 网络响应体字节数；`cacheDisposition=revalidated-304` 明确区分网络 200 与条件缓存重新验证。
4. 日期级失败状态随 scoreboard snapshot 写入磁盘；旧 schema 没有该字段时按空状态解码。过期但仍在保留期内的 snapshot 可以恢复失败状态，避免重启后立刻忘记退避窗口。
5. 日期刷新 loading 计数按 generation 独立，防止旧任务结束时影响新查询；最后一个当前 generation 的日期请求才关闭共享 loading。
6. 日志只包含随机 refreshID、联赛 slug、UTC 日期、耗时、HTTP/缓存指标及赛事变化计数，不输出球队个人信息或请求认证信息。

**尚未完成：**
- 首次整批请求在 Provider 层直接抛错时，失败仍可能只能按联赛级兼容状态处理，尚未把无法返回 `failedDateKeys` 的网络异常精确归属到所有预期 UTC 日期。
- 失败日志目前在 Provider 请求层记录错误和耗时；HTTP 非 2xx 错误的结构化状态码/响应体大小尚未统一写入 `ESPNResponseMetadata`。
- refreshID 当前覆盖 ESPN scoreboard 首次加载和日期分区重试链；详情、单场 snapshot 纠偏及其他 ESPN 辅助端点尚未全部纳入同一个上下文。
- Coalescer 测试源码已补，但尚未运行；仍需完整静态审查测试隔离、取消时序和 actor 隔离。
- 仍需复核日期失败恢复时与过期缓存、时区切换、跨日期查询切换的组合行为。

**验证边界：** 本轮仍只提交源码和测试源码，未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。不得宣称编译或运行通过。

**第十二轮后续收敛：**
- `ec42fb16c39bb00af8f6e3717cd821eb365e6eae` — 首次整批加载若 Provider 直接返回错误且没有日期级结果，将失败归属到设备本地选中日期覆盖的每个 UTC 日期分区，避免只留下无法精确调度的联赛级失败。
- `d8407b80b0087e999d4fb4bfd23dc77f4e228226` — 日期失败恢复路径使用显式闭包转换 UTC 日期键。
- `7084f68432395584cf9cbe48c073ce22d3618d1e` — 过期缓存且没有当前日期的已持久化失败记录时，为当前日期 UTC 分区建立 stale fallback；不把其他日期的失败错误泄漏到当前日期的调度判断。
- `2492b9cd30d10c3a0130033376ba852ab0ae2463` — Provider 移除从 traceable protocol 继承而来的重复协议声明。
- `b373eefee07961c08b87609adc648f9273757a0e` — Coalescer 单等待者取消测试改为 Gate 控制底层请求完成，避免依赖固定 sleep 时长。

**当前验收进度更新：**
- UTC 日期级 Store/Scheduler：源码接线完成，待运行验证。
- refreshID：比分 scoreboard 的首次加载、日期重试已贯通；物理请求共用时保留 coalescer 合并，响应元数据关联真实物理请求 ID。
- 请求诊断：成功/失败耗时、成功响应 HTTP 状态、payload 字节数、304/200 缓存处理、Age/缓存标头、赛事新增/更新/移除、最近 50 个成功响应的 P50/P95 已有源码实现。
- 日期失败状态持久化：已加入 scoreboard cache snapshot，且增加磁盘往返测试源码。
- Coalescer：独立 waiter 与最后 waiter 取消测试源码已增加，尚未执行。
- 仍未覆盖所有 ESPN 辅助端点的 refreshID，也未将失败 HTTP 响应全部标准化为结构化元数据；完整静态审查仍在继续。

**重要：** 上述“完成”均指源码实现，不代表 Swift 编译或 XCTest 通过。用户要求的手动构建控制保持不变；本轮没有触发 Actions、XCTest、模拟器或 IPA。

**第十二轮追加静态审查修正：**
- `911712f2b881cbe73ae41a401e5cd5e8ade316f7` — 修正 Scheduler 对已持久化 `retryNotBefore` 再次叠加本地退避的问题。Store 已将本地退避与 Provider Retry-After 合并成最终截止时间，Scheduler 现在直接尊重该截止时间；若截止时间在 App 休眠期间已过，则恢复后立即 due，不再额外等待第二轮退避。
- `cc553544cd532e56da0a733927777b41ae776d01` — 增加未来截止、已过期截止及缺少截止时间三种调度日期测试源码。
- `35d5de3ca028b8b404418837a2efb2847bd2e482` — 修正两次不完整请求的失败日期合并：最终失败日期 = 两次失败日期并集 - 任一尝试已成功的日期；不再用失败日期交集，避免第一次失败 Dec 04、第二次失败 Dec 05 时错误地把两天都当成成功。
- `eab83f87b3814a394f5753f39c314ad22c7b85d8` — 增加“不同尝试失败日期互不覆盖”和“任一尝试确认成功即可清除对应日期失败”两项回归测试源码。

这些修正属于原长期方案的必要边界，不改变 ESPN 请求预算、设备本地时区规则或直播单场纠偏职责。仍未运行任何测试或构建。

**诊断统计口径补充：**
- `15d55df9d9adcc30c70df592cfc358d561801bd8` — 成功响应耗时改为覆盖完整 scoreboard fetch，包括备用 Host 切换和 429 等待/重试，而不是只统计最终 Host 的单次请求。
- `fd0b87854191e14b05df8007c20053f447bd8a37` — Store 合并多次尝试返回的响应元数据时按 Equatable 去重，避免首次不完整响应在 retry 聚合回调中重复计入 P50/P95 样本。

**refreshID 覆盖范围继续扩展：**
- `bd7b0503845bfe0a8a5cb7d5a3aa45b190e6178c`、`7b54fc0688913ded443f140c70dc420793cede54` — Service/Provider 增加详情和单场 snapshot 的 traceable 接口。
- `2c0a2da2ec37cf89160c2dc98bab7b1b9884471e` — Store 将详情加载 token 及直播单场纠偏 refreshID 传入 Service。
- `ae95ffcbdf2eeed8f2c0e45af498bedd4d79d4bf` — Scheduler 的初次刷新复用 Store 当前 refreshID；周期性日期刷新将同一 refreshID 继续传给单场纠偏层。
- `a9fc4a60e037ef9f1b4470c5f9237aa314df9ba8` — Provider 将 scoreboard、detail、snapshot 统一经过带 refreshID 的 HTTP 诊断出口，记录成功/失败、host、耗时、HTTP 状态、payload 字节数和缓存处理。
- `3f9e426c0c73255d737f6245b2f56c38d274b0e1` — 清理日期请求诊断代码缩进。

因此当前 refreshID 已覆盖赛事比分首页的首次 Scoreboard、UTC 日期重试、单场 snapshot 纠偏，以及赛事详情加载；非刷新型诊断/探测接口不纳入首页刷新 ID 生命周期。

### 第十三轮：诊断链路与缓存兼容静态审查

- `a9fc4a60e037ef9f1b4470c5f9237aa314df9ba8` — Service 增加可追踪的详情和单场 snapshot Provider 协议；Store 将同一逻辑 refreshID 传入详情和单场纠偏请求，覆盖 ESPN 的三个主要数据通道。
- `957ec269e9cd30c4a08c6f6397a2909a4652e1c7` — 修复 Service 并发调度中首批三个联赛与后续联赛使用不同 coalescer key 的问题；统一为 Service scope + league + date，且不把 refreshID 放入去重键，避免同一 scoreboard 物理请求被拆分。
- `e6fb5d14f19ca8b97ce213c5c71fb1392e9ef06d` — HTTP 非 2xx 响应在 Provider 层记录 refreshID、端点标签、Host、耗时、HTTP 状态和响应字节数；429 的每次尝试也纳入诊断。
- `c9e444f8c46107a24398d797d7265f32473795f1` — 日期失败状态加入缓存快照后，仍允许读取 schema v1 的旧比分和详情缓存；写入继续使用当前 schema v2。
- `c729da6c2d5a8817947bfb98473b0762296883ea` — 增加 schema v1 缓存读取回归测试源码。

**当前静态审查发现与边界：**
1. scoreboard 首次整批、UTC 日期分区、match detail、单场 snapshot 均可沿用同一个逻辑 refreshID；Coalescer 合并时以真正发起网络请求的物理请求 refreshID 为准。
2. Coalescer key 已统一，refreshID 不参与 key；不同逻辑刷新对同一 league/date 的重叠请求可复用同一个物理请求。
3. HTTP 非 2xx 已有结构化日志字段，但失败响应尚未统一保存为 `ESPNResponseMetadata` 样本，因此 Store 的 P50/P95 仍只基于成功响应；失败耗时通过 Provider 日志单独观察。
4. schema v1 旧缓存兼容已补读路径与测试源码；需要运行 XCTest 才能确认旧 JSON 的 Codable 解码和清理路径。
5. ESPN 辅助端点（如联赛目录/诊断探测）并非全部纳入 Store 的 refreshID 生命周期；它们不参与首页 scoreboard 日期调度。若后续要求所有 ESPN 流量统一追踪，再单独扩展。

**验证状态不变：** 本轮仍未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。以上均为代码静态修改和审查结果，不代表构建通过。

- `03492a2435f371c52492af93134ae8230e2dbb4a` — 将旧缓存兼容测试改为从 JSON 中真正移除 `datePartitionFailures` 字段，验证历史 schema v1 文件没有新增字段时仍可解码，而不是仅验证该字段为 null。

- `e3640582cf0665e8e87f8db605c1af9877147ce9` — 增加 Store 级回归测试源码：首次整批 Provider 网络异常且没有返回日期结果时，确认所选设备本地日覆盖的每个 UTC 日期分区都会建立失败 streak，供 Scheduler 独立退避。

**日期失败归属再收敛：**
- `c45e7a27b2a2485d7aa72be18b49c1a7613289f7` — 将 Provider 返回的 `failedDateKeys=["all"]` 或不完整结果但失败日期集合为空的情况，统一展开为当前设备本地日期覆盖的 UTC 分区，并扣除同一结果中已确认成功的日期；避免空失败集合被误判成无日期失败。
- `7093111285dee8277f96feee5a3d7e8ad357964b` — 增加 unpartitioned incomplete、部分成功和完整成功三种日期展开回归测试源码。

### 第十三轮：完整日期成功与日期级失败状态隔离

- `7d9686554c260fc0a2ad94c09a55f902b8429630` — 修复一个重要状态聚合边界：某个本地日请求即使 `result.isComplete == true`，也只代表本次请求覆盖的 UTC 日期分区完整；不能因此清除同一联赛此前另一个 UTC 日期的失败状态。现在 Store 以剩余日期失败记录决定联赛级 stale/retry 汇总，并只清除本次成功日期对应的单场纠偏失败。
- `3fdbbc22cc301c421219a3efa46355504b11a77b`、`1bfed4c80d579c9fed0ecf2be3e5f2c1bf054d86` — 明确只有 `successfulDateKeys` 含 `all` 才能执行整联赛替换；本地日期展开后的完整响应仍然只替换它实际成功的 UTC 日期分区，并补充回归测试源码。
- 同轮静态检查确认：日期失败记录独立写入 scoreboard 缓存；缓存读取时按当前设备时区和所选日期恢复；日期请求失败保留旧赛事快照；Coalescer 的单 waiter 取消与最后 waiter 取消测试已存在。
- 本轮新增/调整的 XCTest 仍未运行，不能据此宣称测试通过。没有执行编译、模拟器、IPA 或 GitHub Actions。

**当前剩余重点：**
1. 完成 Store/Scheduler/Service/Provider 的最终静态交叉审查，特别是首次批量刷新回调与聚合结果之间是否存在状态覆盖。
2. 检查取消与 generation 切换时所有 loading 引用计数、失败状态及缓存写入路径。
3. 补齐诊断验收字段与错误分类；当前主要请求日志已覆盖 HTTP 状态、耗时、字节数、Host、条件缓存处理，仍需确认所有失败响应均有一致结构化记录。
4. 用户授权前不运行 XCTest、编译或任何打包 workflow。

### 第十四轮：重试结果回调时序与 Store 汇总修正

- `61f78bcb7a05429efc8dd4aad1063c7af37b532c`、`323df651d0bddc927af7f3260ca5d67ce6642159` — Service 不再把首次请求和重试的中间结果分别回调 Store；先完成 retry 合并，再将每个联赛的最终结果回调一次。这样两个尝试分别成功不同 UTC 日期时，Store 不会把两次中间失败状态错误叠加。
- `01dbfe07c5b9a9b46b4ef260214dfd4af7be13a6` — 将最终回调放在“全部联赛均失败并抛错”的判断之后，避免 Store 先记录一次回调失败、随后 catch 再记录一次，造成 failure streak 双增。
- `ab255c5b9d2a44cf945432b12056cf872bfc6508` — 增加回归测试源码，验证两个互补日期重试合并后，Store callback 只收到一次完整结果。
- `69e2cfa338b95d58411a7abe01f89d9a970e82ab`、`c1def63b9405a18b005a0b6c32e5b0d31d7a9c8a`、`7668c050eab24d45353c2c4aa9c6f2e10bd06c6a`、`b74f293c42f3ca0bf5e70dc4cd9846b395c40ce5` — 增加按当前所选本地日过滤的日期失败状态汇总；在批量结果聚合后重新合并日期失败状态，避免最终批量结果的联赛级成功标记覆盖仍存在的日期失败记录，并保留对应错误提示。
- 本轮发现并修正了日期失败状态汇总调用缺少实现的问题；方法改名以避免与同名状态字典产生声明冲突。

**静态审查边界：** 以上修改尚未经过 Swift 编译或 XCTest 验证。后续仍需审查所有请求取消/generation 变化时的状态写入顺序，并完成整条数据路径的最终静态检查。


### 第十二轮：缓存恢复、日期状态隔离与完整本地日合并修正

- `d1b05826e63ac9c1ecea9213bc7f712a13831eb1` — `forceRefresh=true` 时也先从磁盘恢复旧比分快照，再继续网络请求，实现 stale-while-revalidate；强制刷新不再意味着丢弃可用旧数据。
- `54bc3ec9a769c41d35edd577bf759ffd81090a61`、`16bd99e90271163a6a4c41fc0cde2bf9ec1b38d8`、`5cc5d9f71f6c3b807b060bb6d53f3e35811778c2` — Cache TTL 反映数据保存年龄，不再因某一个联赛/日期失败而把整个缓存文件立即标成过期；首次整批请求抛错时也会将失败归属到当前本地日覆盖的 UTC 日期并持久化。
- `69e2cfa338b95d58411a7abe01f89d9a970e82ab`、`a09ec613d5a2d99d22b7058dd12c6f707e67e484`、`ca2bd2c294b74968cef50214dab4ed7b0ec51734`、`77bc5f19c17803db41d948178633977b177bd390` — 联赛级错误标记、错误文案和 retry deadline 只按当前设备本地日覆盖的 UTC 日期分区汇总；其他日期失败状态保留，但不污染当前日期的调度判断。
- `3fdbbc22cc301c421219a3efa46355504b11a77b`、`387aa22069853f6a435a88b0b8489208ea8c0249`、`1bfed4c80d579c9fed0ecf2be3e5f2c1bf054d86`、`ef6625cff9c12bb8122e95821f8c19ec6b4afbb8` — 只有明确的 `successfulDateKeys=["all"]` 才允许整联赛替换；一个本地日完整成功（例如东京时区涉及两个 UTC 日期）也只能替换这两个成功分区，不能删除其他 UTC 日期赛程。增加回归测试验证未选中日期旧赛事保留。
- `c45e7a27b2a2485d7aa72be18b49c1a7613289f7`、`f9ae2f06aa2b70155f6192e29a8f5923b2d2f02c`、`1801381b05fd6dbf960fcc2784a0d12f6c747fc1`、`7093111285dee8277f96feee5a3d7e8ad357964b` — 将未分区失败展开成当前本地日对应的 UTC 日期失败集合，并避免把已确认成功的日期重新标记为失败；增加确定性测试源码。
- `397b0ed8aaa22dc3ae63360e76d96afdab17eb2c`、`3e76ac70bc96761241b78ae98e63d437eceefa9a`、`41b71e418246579cf6fffef066a16dc38d570b12` — 修复 Swift 字典过滤闭包写法和日期失败汇总辅助方法调用。

**缓存语义现在明确为：** 缓存 TTL 表示快照数据年龄；每个 `leagueSlug|UTC dateKey` 失败记录表示对应分区需要重试。一个分区失败不再把同一缓存文件里的其他成功分区全部判为过期。强制刷新先展示缓存，再用网络结果按成功日期替换。

**本轮仍未运行 XCTest、Swift 编译、模拟器或 IPA；没有触发 GitHub Actions。**

### 第十五轮：过期缓存与部分失败元数据恢复

- `8a1c160a4284195b855930217d4fe87159bba316` — 修正缓存恢复边界：如果磁盘赛程缓存整体已过期，即使其中已有某些 UTC 日期的失败记录，也必须将当前本地日覆盖的其他日期分区标记为需要刷新；原有失败日期保留自己的 failure streak/retry deadline，不再因只存在一条失败记录而误认为其他过期分区仍新鲜。
- `b74f293c42f3ca0bf5e70dc4cd9846b395c40ce5`、`7668c050eab24d45353c2c4aa9c6f2e10bd06c6a` — 批量回调后以当前选中本地日范围内的日期失败状态重新汇总联赛 stale 状态与错误提示；旧日期的失败不会污染当前日期。
- 当前仍未执行 XCTest/编译；本轮变更仅完成源码和方案文档更新。

### 第十六轮：按 UTC 日期分区统计响应诊断

- `17adfa84381ecbe13d5d717821925baaa5936b80` — ESPN 响应元数据增加 `requestLabel`，在响应完成后保留 endpoint 标签；scoreboard 标签包含 league slug 和实际请求 UTC 日期。详情与单场 snapshot 使用独立标签，不会误归到比分日期分区。
- `b449a529d8eeda72bc582b8da5903f7081136455` — Store 新增 `responseMetadataByDatePartition`，按 `leagueSlug|UTC dateKey` 分别保留最近 50 条响应，并输出日期分区 P50/P95、cache-backed 样本数和 refreshID；原联赛聚合统计保留兼容。
- `bb52dbe3ce0a0b3188ab8fbf55eb538968fb80a2`、`417966df6d9629223976b552df1e567f6f80b02c` — 增加日期诊断 key 映射测试源码，并更新响应元数据测试构造。
- `8b634efd2f1dbf49ee35ec2f9fcf0d64f52880ab` — 仅整理 Service worker 代码缩进。
  
**诊断剩余项：** 成功响应的日期级 P50/P95、响应大小、HTTP 状态和缓存处理现在可由每条元数据追溯；非 2xx 失败仍主要通过 Provider 结构化日志输出，尚未统一进入可持久化的失败响应元数据样本。

### 第十七轮：联赛结果增量发布恢复

- `540d39c290816f27fab47b23957e20703aafa876`、`e98957b53ff63960965802d1bc2587cdfa9c5db9` — 调整 Service 的并发与重试粒度：每个联赛由自己的 worker 执行“首次请求 → 必要时重试 → 合并最终结果”，完成后立即向 Store 回调；不再等待其他较慢联赛全部结束才发布已经完成的联赛结果。仍维持最多三路联赛并发。
- 保留“单联赛只回调最终合并结果”的约束，避免首次失败和重试中间结果重复写入日期失败状态。若所有联赛失败且调用方提供回调，则由逐联赛回调负责记录失败，不再额外抛出同一批失败，避免 Store catch 重复记账；无回调调用仍保留原有全失败抛错行为。
- `5c0ef45071dd090b6cef21dc48684820302afc94`、`879d47162958c643a6cc34f96b748722f16e998b` — 新增“快联赛应在慢联赛完成前先回调”的测试源码，并修正 XCTest async autoclosure 写法。
- 复核 Scheduler 定时路径：日期分区请求之后的 `refreshLiveMatches` 是单场异常纠偏层，只探测开球状态滞后或直播进度停滞的候选赛事，并非重复拉取整联赛 scoreboard；因此保留该调用，不为减少请求而误删直播纠偏。

**本轮未运行测试或构建。** Service 并发回调调整仍需在最终静态审查后通过 XCTest 验证，尤其关注 cancellation、Coalescer waiter 生命周期及所有联赛失败时的 Store 记账次数。


### 第十八轮：取消生命周期、缓存写入顺序与 Store 失败记账验收

本轮继续只在 `fix/espn-live-refresh-partial-results` 修改，未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。

**并发取消修正：**
- `b8d28c69` — Coalescer 从共享 `Task.value` 等待改为每个 waiter 独立 continuation。单个 waiter 取消后立即返回 `cancelled`，不再等待共享网络请求完成；只有最后一个 waiter 离开才取消底层任务。
- `74c70253`、`88795a91` — 增加两 waiter 取消时序源码测试：验证首个 waiter 立即结束但不取消共享请求；最后 waiter 取消后立即结束并取消底层请求；token 防止旧任务完成时清理新请求。
- `dc1b07ad` — ESPN 全局并发许可队列改为可取消 waiter。等待许可期间取消会立即移除队列项；许可交付与取消竞态由单一 actor 顺序决定，已获得许可的任务在取消时归还许可。
- `bd5dd0cd`、`b057b038`、`742d1e80` — 为 limiter 注入隔离的 UserDefaults key，并增加排队 waiter 取消及许可不泄漏测试源码。

**日期 generation 与 loading：**
- `b6eb3266` — 查询 generation 递增、空查询和 `cancelPendingRefresh` 时清理旧 generation 的日期 loading 引用；旧请求即使晚返回，也只能清理自己的旧计数，不能关闭新 generation 的 loading。
- 日期请求本身仍在 defer 中按 generation 递减计数；只有当前 generation、当前 query 的最后一个日期请求结束才关闭 `isLoading`。

**缓存与失败状态：**
- `19c6135f` — Scoreboard cache 写入按 `savedAt` 做单调保护，迟到的旧快照不能覆盖已落盘的新快照。
- `bb137c95`、`8ee1d472` — 增加乱序缓存写入测试源码，并让日期失败状态测试通过新建 Cache actor、复用同一磁盘目录验证跨实例恢复。
- `af1d77bb` — retry 合并后的 Retry-After 只保留在最终仍失败的 UTC 日期上；某个日期已恢复时，不再把它的退避截止时间错误传给另一个失败日期。
- `3a180977`、`b7d6ec81` — 增加 Store 级失败记账测试源码：整批最终失败只增加一次；部分成功只增加失败日期的 streak；中间失败但 retry 完整成功时不增加 Store failure streak。

**当前静态判断：**
1. Coalescer 的取消返回与底层任务生命周期已拆开；单 waiter 取消不会破坏其他 waiter，最后 waiter 取消会移除 key/token 并取消底层任务。旧 token 的迟到完成不会触碰新请求。
2. 请求许可队列的等待 continuation 明确区分“获得许可”和“因取消退出”；许可转交后若发生取消，由持有许可的调用路径归还一次，不会由取消队列路径重复归还。
3. 日期刷新计数按 generation 隔离；generation 切换会清理旧引用，迟到 defer 不会更改新 generation 的 loading。
4. 日期失败记录与比分快照同文件持久化；新 Cache actor 从相同目录可以恢复失败 streak、错误信息与 retry deadline。旧 schema v1 仍按空日期失败元数据兼容读取。
5. Scoreboard 缓存写入增加时间单调保护；条件请求的 ETag/304 payload cache 仍为进程内缓存，不应误称跨重启持久化。跨重启依赖磁盘 scoreboard snapshot，重启后如无条件缓存条目则重新发起普通请求。
6. Service 的 retry 中间结果不会直接写 Store；每个联赛只回调最终合并结果。全失败通过 callback 记账，不再由 Service 抛错触发 Store 第二次记账。部分成功按最终 failedDateKeys 记账；重试完整成功不留下中间失败 streak。

**尚未通过的验收项：**
- 本轮新增和既有 XCTest 仍未运行，Swift 编译与 STVTests target 可编译性仍未验证。
- 日期切换期间两个旧请求与两个新请求交错的完整时序，仍需 XCTest/真机验证；本轮完成 generation 与计数静态保护，但不能将其标记为运行通过。
- 非 2xx 失败目前可在 Provider 日志中记录 refreshID、endpoint、Host、耗时、HTTP 状态和响应字节数；尚未全部纳入可持久化的统一失败响应元数据样本，因此 Store P50/P95 不能声称覆盖失败响应。
- Coalescer 与 limiter 的取消测试源码已补，仍需运行确认 actor/continuation 行为与编译兼容性。

**本轮没有改变长期方案的刷新职责、设备本地时区日期展开、ESPN UTC 请求分区、24 请求/分钟预算、最多三路并发、Scoreboard 主链路与 Snapshot 纠偏职责。**


### 最终静态审查与验收清单（2026-12-05）

本清单区分“源码静态审查完成”与“运行验收通过”，不得混为一谈。

| 验收项 | 静态审查结果 | 运行验收 |
|---|---|---|
| Coalescer 单 waiter 取消立即返回 | 已完成 | 待 XCTest |
| 多 waiter 中首个取消不影响共享请求 | 已完成 | 待 XCTest |
| 最后 waiter 取消底层请求 | 已完成 | 待 XCTest |
| Coalescer 旧 token 不清理新请求 | 已完成 | 待竞态测试 |
| ESPN limiter 排队 waiter 可取消 | 已完成 | 待 XCTest |
| limiter 许可交付/取消只归还一次 | 已完成 | 待 XCTest |
| 日期 generation 切换拒绝旧响应 | 已完成 | 待 XCTest/真机 |
| 日期 loading 引用计数按 generation 隔离 | 已完成 | 待并发 XCTest |
| 旧 generation defer 不关闭新 loading | 已完成 | 待并发 XCTest |
| 失败日期保留旧比分，成功日期独立替换 | 已完成 | 待 XCTest |
| 全部失败的 Store failure streak 只增加一次 | 已完成，测试源码已补 | 待 XCTest |
| 部分成功仅增加最终失败日期 streak | 已完成，测试源码已补 | 待 XCTest |
| 中间失败、重试完整成功不留下失败 streak | 已完成，测试源码已补 | 待 XCTest |
| 两次部分结果合并后每个失败日期只记一次 | 已完成，既有 Service 测试源码覆盖 | 待 XCTest |
| 失败日期 Retry-After 不污染已恢复日期/其他失败日期 | 已完成 | 待 XCTest |
| Scoreboard 缓存旧写入不能覆盖新快照 | 已完成，测试源码已补 | 待 XCTest |
| 日期失败 streak/error/retry deadline 磁盘恢复 | 已完成，跨 Cache 实例测试源码已补 | 待 XCTest |
| schema v1 旧缓存兼容 | 已完成，测试源码已补 | 待 XCTest |
| ETag/304 条件响应体跨重启持久化 | 未实现；当前为进程内缓存，磁盘 scoreboard snapshot 独立持久化 | 不作为当前验收通过项 |
| 非 2xx 失败响应统一进入持久化 P50/P95 | 未完成；Provider 结构化日志已有状态/耗时/字节数 | 后续诊断增强项 |
| XCTest target 编译、Swift 编译、真机行为 | 未验证 | 需要用户明确授权 |

**静态审查结论：**
- 本轮用户列出的五项源码检查已完成必要修正与测试源码补充。
- 未发现需要回退 Scoreboard 主链路、日期分区模型或 Snapshot 纠偏职责的理由。
- 当前可以进入“授权后手动运行验证”阶段，但不能标记为最终运行验收通过，也不能据此合并 `main`。
- 手动运行顺序建议为：先编译 `STVTests` target → 执行 Coalescer/limiter/Store/Cache 定向 XCTest → 执行日期 generation 并发测试 → 最后进行设备时区、切日期、后台恢复、重启恢复及 429 降速真机验收。
- 在用户授权之前，不运行任何 XCTest、编译、模拟器、IPA 或 GitHub Actions。

### 第十九轮：冷启动优先级、行级观察与刷新生命周期收敛

**基准：** `c9564e242542e2350d120e249edeedc931c36d57`。本轮仍在 `fix/espn-live-refresh-partial-results`，不合并 `main`。

#### 1. 冷启动请求调度

- ESPN 请求增加四级优先级：
  1. `scoreboard`：完整联赛/UTC 日期赛程分区；
  2. `liveCorrection`：直播状态/比分/时钟异常的单场纠偏；
  3. `matchDetail`：详情 Summary；
  4. `background`：目录与非紧急辅助请求。
- 优先级同时进入全局预算等待队列和并发许可队列；同优先级保持 FIFO。新到达的高优先级请求可以越过已排队的低优先级请求，但不能越过同级或更高优先级 waiter。
- 并发许可仍为 3；非 Scoreboard 请求最多占用 2 个许可，为完整赛程分区保留 1 个许可。即使两个详情/纠偏请求正在运行，Scoreboard 仍可立即取得预留许可。
- 全局令牌桶仍为 24 请求/分钟、4 个突发令牌；没有提高请求预算或并发上限。预算等待发生在取得并发许可之前；在真正发起 HTTP 前被取消的请求会退还已预留令牌和许可。
- Scoreboard、Snapshot、Detail 的请求重试会保留原始优先级；429 仍遵守共享 Retry-After 截止时间。

#### 2. 刷新生命周期

- Scheduler 的查询、可见性或前后台状态切换会先取消上一代刷新，再启动新循环。
- `cancelPendingRefresh()` 在推进 generation 前先发布已确认的首次分批结果，避免切后台时把已成功数据留在 staging 中；随后取消旧 Scoreboard task 和所有未结束的单场纠偏 task。
- 详情 Summary 在详情页离开或 App 进入非 active 状态时取消；取消不写入失败状态。
- 取消后旧 generation 的迟到回调仍受 generation/cache key 校验保护，不能污染新查询的 loading 或数据状态。
- 并发请求的取消发生在预算等待、许可等待或 HTTP 阶段时，分别处理令牌退还、许可归还和实际请求取消，避免资源泄漏。

#### 3. 行级观察与渲染性能

- 首页比赛列表使用单次日期状态预计算：每场比赛的 displayState/等待确认状态只计算一次，再用于筛选、计数和分组；可见赛事只做一次稳定排序，ID 作为最终 tie-break。
- `FootballMatchCard` 实现显式 Equatable，仅比较实际展示字段；忽略 `receivedAt` / `sourceUpdatedAt` 等纯传输时间，也忽略同一展示状态内的 5 秒 tick；跨开球展示阈值、本地日期或设备时区变化时仍会触发行更新。
- 详情页不再观察整个 `FootballLiveStore`；Store 通过弱引用登记当前详情页的单场 `FootballLiveMatchObservation`，只在该比赛的展示内容变化时发布更新。纯接收时间和详情页未展示的原始时钟字段变化不触发详情页重绘。
- 详情数据、详情 loading 和详情错误迁移到独立 `FootballLiveDetailState`，不再让详情 Summary 每次更新都使首页 Store 失效。
- 响应诊断历史改为非 Published 状态；`isLoading` 和 `isUserLoading` 增加状态变化判断，避免并发分区重复写入相同 loading 值而产生多余的 ObservableObject 通知。

#### 4. 新增回归测试源码

- 请求优先级排序与同优先级 FIFO。
- 两个详情请求运行时，Scoreboard 能取得预留的第三个并发许可。
- 预算 token 在 HTTP 前取消时可以退还。
- 单场观察对象对相同内容、纯传输时间和未展示时钟字段变化不发布；比分变化才发布。
- Store 对同一活动比赛复用同一个观察对象。
- 首页比分卡 Equatable 忽略传输时间和同状态 5 秒 tick，但会识别比分变化、开球展示阈值和本地日期变化。

#### 5. 静态审查结论与剩余验收

- 静态交叉检查确认：Scoreboard/Snapshot/Detail 请求优先级已接入预算和许可两层；并发上限 3、预算 24/min 未改变；重试保留优先级；取消前置请求会退还预算令牌和已取得的许可。
- 静态交叉检查确认：Store 的详情状态与单场观察已从首页 Store 发布链路分离；首页列表筛选/计数/分组复用预计算状态；卡片 Equatable 排除传输时间和无可见影响的时间 tick。
- 静态交叉检查确认：Scheduler 状态切换取消旧 generation，Store 会取消遗留单场纠偏任务；详情页离开/后台时取消详情请求。
- **未运行 XCTest、Swift 编译、模拟器、IPA 或 GitHub Actions。** 新增测试只代表测试源码已补，不能标记为通过；STVTests target 编译状态仍未验证。
- **Instruments 性能验证和真机验收尚未进行。** 静态审查不能替代 SwiftUI/Time Profiler/Allocations 实测，也不能替代 5 联赛、10+ 场直播、切日期、弱网、前后台和时区切换的真机回归。
- 非 2xx 失败响应统一进入持久化 P50/P95 元数据样本仍是诊断增强项；当前 Provider 失败日志已有 HTTP 状态、耗时和响应字节信息。
- ETag/304 条件响应缓存仍为进程内缓存；跨重启仍依赖持久化 Scoreboard snapshot，未宣称条件响应体已跨重启持久化。

**本轮结论：** 冷启动优先级、请求预算/并发许可协调、行级观察和刷新取消生命周期的源码实现已完成静态收敛；整体目标尚不能标记为最终验收完成，必须保留运行测试、Instruments 和真机验收状态为待完成。继续遵守用户手动控制验证的约束。
