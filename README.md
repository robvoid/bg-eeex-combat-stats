# gsCombatStats

《博德之门 II：增强版》/ EET 的 EEex 插件：**战斗伤害统计** + **超模伤害平衡**。

> 当前状态：**阶段 1（统计本体）**。两个组件安装流程可用；`M_GSCS.lua` 已接上
> `CGameEffectDamage::ApplyEffect()` 的入口/出口两个 Lua 钩子，按 **15 类**（13 类 + `pure` + `other`）
> 统计队员 / 队员召唤物的实际伤害，另外统计**队员承伤**（只分物理 / 非物理两桶）与
> **召唤物承伤**（不分类型，单个总数，归到主人名下），
> 维护「本场 / 上一场」，并**按 EEex UUID 派生的 tag** 把累计写进 GAM 全局整数（schema 3）。
> 治疗另自装 `CGameEffectHeal::ApplyEffect` 的汇编钩子，**0.8.2 起默认入账**
> （`srcId <= 0` 的再生类周期自愈不计）。
> **不改任何伤害数值**；面板已可用（**F8**）：排序、类型下钻、**DPR 峰值/平均**、DPR 曲线。
> Part 2 的**削弱判定层**已实现（0.11.0）：白名单 / 百分比归一 / 数值上限的
> 「该不该改、改成什么」都能算，但 `NERF_ENABLED` 默认 `false`，装上去也不会动数值。

## 组件

| # | 组件 | 内容 |
|---|---|---|
| 1 | 战斗伤害统计 | 1a 队伍累计（按伤害类型分类，召唤物单列，落盘到存档）；1b 本场 / 上一场（纯内存） |
| 2 | 平衡性调整 | 百分比伤害归一、超量伤害上限、资源名白名单（判定层已实现，`NERF_ENABLED` 默认关闭） |

## 依赖

- BG2EE（2.6.6.0 / 2.7.3.0 均验证过引擎侧结构）或 EET
- [EEex](https://github.com/Bubb13/EEex) v1.3.1（验证基线），并以 `InfinityLoader.exe` 启动游戏
- 安装期用 `FILE_EXISTS_IN_GAME ~M___EEex.lua~`（或旧版解包的 `EEex_Sprite.lua`）判断是否装了 EEex

## 安装

1. 把 `gsCombatStats/` 放进游戏目录。
2. 把任意 WeiDU 可执行文件改名为 `setup-gsCombatStats.exe` 放在游戏根目录（本机可直接用 `Setup-EEex.exe` 改名）。
3. 运行 `setup-gsCombatStats.exe`，选择组件。

判定安装成败看 `weidu.log` 里的「成功安装」或 `override/` 产物，不要只看退出码。

## 目录

```
gsCombatStats/
├── gsCombatStats.tp2
├── components/          安装逻辑（component1_stats.tpa / component2_balance.tpa）
├── lang/schinese/       文本（UTF-8）
├── lua/M_GSCS.lua       override 里的运行期脚本
├── menu/gscsui.menu     统计面板（EEex 自定义 UI，运行期 EEex_Menu_LoadFile 注册）
└── 2da/gsdmg_allow.2da  削弱白名单
tests/
├── stage0_smoke.lua     阶段 0 日志桩测
├── stage1_smoke.lua     阶段 1 统计 / 战斗边界 / 落盘 / 面板桩测
└── stage2_smoke.lua     阶段 2 削弱判定（白名单 / 归一 / 上限 / 观察）
docs/
└── EEex_伤害统计_可行性调研.md   调研与设计（含 2.6 / 2.7 双版本核对）
```

## 阶段 1：统计本体

| 项 | 规则 |
|---|---|
| 统计对象 | 队员造成的伤害（来源是队员本人，或队员的召唤物） |
| 记账维度 | **EEex UUID 派生的 tag**（`u` + uuid 后 8 位十六进制）：队员的 `m_resref` 实测恒为 `CHARBASE`，区分不了人；UUID 随精灵存进存档，换位 / 换图 / 读档都不变。无 UUID 时才退到 resref（跳过 `CHARBASE`），再退到 `x<slot>` |
| 数值 | 出口 HP 差，按符号累加（负值抵减，不单列治疗） |
| 类型 | 15 桶：`crushing/acid/…/stunning` + `pure`（`0xFFFF0000`）+ `other`（未知值或未命中） |
| 多类型组合 | 按最低位归档（不做排列组合） |
| 召唤物 | `m_lSummonedBy` → 队员才算；主人不在队里/取不到 → 不计 |
| 战斗边界 | 队员相关伤害开场；90 s 无伤害**且**引擎无战斗信号才结束；换图丢弃；5 min 硬上限（防敌对 NPC 拖住） |
| 本场 / 上一场 | 纯内存；超时结束时本场进上一场 |
| 累计 | 写 GAM 全局整数，每 5 s 或战斗结束落盘 |
| 承伤（队员） | 只分**物理 / 非物理**两桶（省字段）：物理 = 钝/刺/斩/远程，其余全算非物理；混合类型归非物理；只算实际掉的血、负伤害不计 |
| 承伤（召唤物） | 不分类型，单个总数，记在**主人**名下；只算队员的召唤物、只算正的 HP 差（敌方召唤物/主人离队不计） |
| 治疗 | 自装 `CGameEffectHeal::ApplyEffect` 钩子（入口 + 出口），按**提供者**记两桶：给队伍 / 其他；另记每人**实际收到**的治疗。0.8.2 起默认 `HEAL_ACCOUNT=true` 入账；`srcId<=0` 的再生类自愈只计数不入账 |

**落盘键**（schema 3，按 tag 记账；键数随在队人数增长，不固定）：

| 键 | 数量 | 内容 |
|---|---|---|
| `gsdmg_<tag>_<type>` | 15 / 人 | 队员累计（有符号） |
| `gsdmg_sm_<tag>_<type>` | 15 / 人 | 召唤物按主人拆 |
| `gsdmg_tk<tag>_<kind>` | 2 / 人 | 承伤（`1` 物理 / `2` 非物理） |
| `gsdmg_tks<tag>` | 1 / 人 | 召唤物承伤总数（不分类型） |
| `gsdmg_hl<tag>_<kind>` | 2 / 人 | 提供的治疗（`1` 给队伍 / `2` 其他；`HEAL_ACCOUNT` 打开后才写） |
| `gsdmg_hlr<tag>` | 1 / 人 | 该队员实际收到的有效治疗 |
| `gsdmg_sum_<type>` | 15 | 召唤物合计 |
| `gsdmg_ver` | 1 | schema 版本（当前 `3`） |

> `<tag>` 是 EEex UUID 派生的身份键（如 `u00000017`），不再是头像槽位，也不是 resref。
> schema 1（槽位键）与 schema 2（resref 键）都直接弃用（旧键留在 GAM 里不动，新键从 0 起算）；
> 只有当前在队的队员会被写，离队者的键原地保留，回队时接着累加。

**调试**：聊天/游戏界面按 **F9**，EEex 控制台会打印「累计 / 本场 / 上一场」快照，每段按队伍顺序
逐人一行（`slotN tag=…: …`），承伤 / 治疗行是
`slotN tag=…: phys=… magic=… | 召唤物承伤=… | 治疗 队伍=… 其他=… 受到=…`，第一行还会给出
`本次会话 events/battles/sum/heal` 与引擎的 `counter/enemy` 两个信号；紧接着是按头像序的**队伍身份**：

```
[gscs] === 队伍身份 人数=6（pidx 头像序 / cidx 队伍序会变；记账按 tag = EEex UUID）===
[gscs] pidx=0 cidx=0 resref=[CHARBASE] tag=u00000017 name=[jedi] uuid=0x0000000000000017
```

（`gscs.DEBUG_BATTLE` 控制开/结束/续场各一行；`gscs.DEBUG_DAMAGE` 打开后是逐条伤害日志；
`gscs.DEBUG_TAKEN` 打开后只打「目标是队员」的承伤行，带 `kind=phys/magic`。）

> **崩溃排查**：EEex 只把 `print` 写到控制台，进程一崩窗口就没了，所以关键步骤（启动、修复钩子安装、
> 治疗钩子每一步、每条 `HL`）同时追加到游戏根目录的 **`gsCombatStats.log`**（UTF-8，逐行 flush+close）。
> 崩了先看这个文件的最后几行，就能知道崩在哪一步。
> 另一个更省事的办法：`EEex/loader/InfinityLoader.ini` 里有 `LogFile=`（默认空），填一个文件名就能把
> **整个控制台输出**镜像过去，包括 EEex 自己的 `INFO: LPRINT:` 行。

> **字体探针（F11）**：控制台打印块字符 `▁▂▃▄▅▆▇█`、60 个 `█`、ASCII ` .:-=+*#%@`
> 在若干字体名 × 8/10/12/13/14 pt 下的实测宽高，同时让「曲线」视图底部那行显示同样的样例。
> 用途：确认面板字体（思源黑体）有没有这些块字符、是否全角等宽、60 列会不会超出 620px、
> 相邻块之间有没有缝。再按一次 F11 关掉测试行。

> **累计 ≠ 本场 + 上一场**：`累计` 是写进存档的历史总和（跨战斗、跨会话），
> 只有当这份存档里此前一场都没打过时，它才等于「本场 + 上一场」。要核对有没有重复计数，
> 看 F9 第一行的 `battles`/`sum`：`battles` 是本次会话的场次数。

已知限制：

- 读档靠「游戏时间倒退 / 跳进 4 小时」识别；读一份时间更晚（<4 h）的档识别不出来。
  识别为「倒退」时**不 flush**（GAM 已是新档，写进去会污染它）；「前跳」（长休息）才先落盘；
- **队员的 `m_resref` 恒为 `CHARBASE`**（2026-12-03 实测，含主角），所以身份只能靠 UUID；
  EEex 在导出角色 / 克隆时会剥掉 UUID，导入的新角色会拿新 UUID（累计从 0 起算）；
  若某角色连 UUID 都取不到，才退到 resref，再退到 `x<slot>` 并打警告；
- 超时切换是惰性的（EEex 没有 tick 监听），下一条伤害或按 F9 时才落定「上一场」；
- 引擎战斗信号读的是 `CGameArea.m_nBattleSongCounter` / `m_nEnemyCountLast`，**字段名还没在游戏内验证**；
  读不到就退回「只看 90 s」，F9 第一行会显示这两个值方便确认；
- **治疗**：`gsCombatStats_HealStart/HealDone` 由自装钩子驱动（启动时自动装，F10 可手动补装）。装钩子要
  `EEex_DisableCodeProtection()` / `EEex_EnableCodeProtection()` 成对包住（InfinityLoader 默认把代码段设成
  受保护，不关就写不进 `.text`，会直接崩）；日志会按顺序打
  「代码保护 API → 版本指纹 → JIT 自检 → 试写死区 → 核对签名 → 装入口 → 装出口」，崩在哪一步一眼能看出来。
  版本识别先用 EEex 的 label 指纹（伤害钩子的地址，2.6/2.7 不同），认不出再按字节签名试；
  死区探针按版本登记，且写之前要求 16 字节全是 `0xCC`，否则跳过（不会盲写别的版本的代码）。
  装好后 `HEAL_ACCOUNT = true`，治疗开始入账；**但 `srcId <= 0` 的再生类周期自愈不入账**
  （实测每秒一条、满血也触发，进了「受到」就会把数字拉偏），只写日志并计入 F9 首行的 `self=`。
- 面板可用（**F8**）：排序 / 类型下钻 / DPR 峰值与平均 / DPR 曲线，细节见下节；
  自动清零开关还没做。

## 面板（0.11.0：数据层 + 曲线）

**F8** 开关。单页四列：队员 ｜ 输出合计 ｜ 承伤 `物理 / 非物 / 召唤` ｜ 治疗 `队 / 其他 / 被治`。

底部按钮切五个视图：**累计 / 本场 / 上一场 / 类型 / 曲线**。

| 交互 | 行为 |
|---|---|
| 点列头 | 按该列排序（输出 → 承伤 → 治疗 → 名字循环）；名字升序，其余降序 |
| 点队员名（非类型视图） | 聚焦该队员并切到「类型」：Top 6 类型 + footer 里「其余 N 类合计」 |
| 「曲线」 | 60 根柱子，横轴战斗时间、纵轴队伍 **DPR**（每轮 6 秒）；每柱是自适应时间段的每轮伤害 |

**DPR 口径**（0.11.2 起全部按「轮伤」显示，不再用 DPS）：每秒一个桶
（`Infinity_GetGameTicks() / TICKS_PER_SEC`，暂停冻结），本场 / 上一场各自保留，`ROUND_SEC = 6`。
- **峰** = 最猛的**一整轮**（连续 6 个桶的和）打出的伤害；战斗不满一轮时整场当一轮（不做×倍数外推）。
  0.11.0 曾把这个窗口和直接标成「DPS」，虚高 6 倍，桩测 `10f` 已锁死口径。
- **均** = 队伍总输出（**含**记在主人头上的召唤物，与曲线同一口径）÷ 轮数，
  轮数 = 时长 / 6、最少算 1 轮。
- **时长 = 引擎时钟（`m_gameTime`）的跨度**：暂停时 `m_gameTime` 停走，所以引擎级暂停
  （暂停键、任何会让游戏时钟停住的界面）天然不计；**走位、等 AI、追 BOSS、loot 都算**
  —— BOSS 战里绕圈也是战斗的一部分。不要用墙钟：`CTimerWorld` 只有 `m_gameTime`，
  墙钟在暂停时照样走。桩测 `6d` 锁死「60 s 空档 + 3 s 都计入跨度」。
- 曲线横轴也按同一个时钟分桶，暂停不会把曲线拉长。
- 核对暂停是否真被排除：`DEBUG_BATTLE` 的战斗结束行会打 `时长=..s 墙钟=..s`。
  两个数差得越多说明暂停越多；**若长期完全相等**，说明这个引擎的 `m_gameTime` 在暂停时没停走，
  那就得改成隔一段时间采样 `m_bPaused` 自己累加（目前没做，等实测）。
- `TICKS_PER_SEC = 1000`：**`Infinity_GetGameTicks()` 的单位是毫秒**（2026-12-05 用游戏内日志
  `HL-IN t=` 校准：3 秒墙钟涨 2460–2940；启动到第一条 HL 正好 34 分钟 ↔ `t=1977780`）。
  EEex 文档写的 `m_gameTime × TIMER_UPDATES_PER_SECOND(30)` 与实际不符，按 30 除会把时长放大 33 倍
  —— 之前那次「上一场 3100 秒」实际只有约 93 秒。同一批数据里长窗口的 tick/墙钟比值中位只有 234，
  说明**暂停时这个时钟停走**，正好满足「暂停不计、走位计入」。换引擎版本后要用日志的 `t=` 再校准一次。
- 累计视图没有曲线（跨场无法定义时间轴），标题里只显示累计总量。

实现要点（踩过的坑都在这）：

- `.menu`（`gscsui.menu`，menu name `GSCS_Menu`）只 `COPY ~override`，**不会自动加载**；
  运行期在 `EEex_Menu_AddAfterMainFileLoadedListener` 回调里 `EEex_Menu_LoadFile("gscsui")`。
  `M_*.lua` 顶层调引擎函数会崩（`0xC0000005`），所有引擎调用都在回调里。
- `Infinity_PushMenu` 传的是 `.menu` 里的 `name`，不是文件名；判断开关用 `Infinity_IsMenuOnStack`。
- 空位行 / 类型视图多余行让 `gsCombatStats_PanelName/Out/...` 返回空串（不依赖条件 `enabled`）。
- 队伍扫描、排序、类型明细都在 `gsCombatStats_PanelTitle()` 里限 1 秒一次；
  整页约 27 个元素逐帧求值，成本远低于 EEex 的卡顿阈值。
- 矩阵数据由 `gsCombatStats_Panel*` 一组全局函数提供，Lua 侧可单独测
  （桩测已覆盖行文本、排序、下钻、曲线注入）。
- **曲线**：`.menu` 里一个 `template { label { rectangle 1 } name "GSCS_Bar" }`；
  首次进曲线视图时 `EEex_Menu_InjectTemplateInstance(菜单, 模板, i, x, y, w, h)` 注入 60 个实例，
  之后每 0.5 秒用 `EEex_Menu_SetTemplateArea(...)` 改每根柱子的 y/h（h=0 即不可见，
  所以其它视图不用额外隐藏）。会话销毁时只重置本地标志，不回写菜单对象。
  **这条路只能进游戏验**：`ni` 不解析 MENU，桩测只能验证「注入了 60 个 + 每根都调用 SetArea」。
- **退出会话会强制收面板**：三层保险——① 挂 `WORLD_ACTIONBAR` 的 `onClose`（`EEex_Menu_Find` +
  `Get/SetItemFunction`），HUD 一收就跟着收；② `EEex_GameState_AddDestroyedListener` 里 `Infinity_PopMenu`；
  ③ `AddInitializedListener` 清新会话脏栈。引擎不会自动清菜单栈，少了这些会出现
  「面板挂在主菜单上，再进游戏就崩」。

### 多色折线（规划中）与块字符

当前曲线是 60 根**单色**柱，画的是队伍合计。要「每人一条线 + 不同颜色」时走 sparkline 路线：
每人一个 `text lua` 元素（各自 `text color`），输出 60 个块字符，6 行叠在同一区域。

- **字体**：思源黑体（字重待测）。块字符是全角 1em 等宽，逐列严格对齐；
  **不要用 `- | / \` 拼图**——思源黑体是比例字体，ASCII 宽度不一致，必然错位。
- **列数上限**：全角字符 10pt 下约 10–13px/个，620px 曲线区最多 **60 列**
  （3–5 分钟战斗 ≈ 每列 3–5 秒）。
- **对数刻度**：块字符只有 8 级高度，线性轴会把 10 DPR 压成一两级；
  用 `log(1+dpr)` 归一，低于 `max×0.5%`（或 <1）的点不画，避免辅助职业的噪声线。
- **字重**：Light/Thin 下相邻 `█` 之间会露 1px 缝、整行变虚线；至少 Regular，Medium 更稳。
- 先按 **F11** 跑探针：确认字形存在、实测宽高、有没有缝，再定最终列数/字号。

## 阶段 2：削弱判定层（默认关闭）

组件 2 目前只做**判定**：算出「这一条该不该削、削到多少」，但不写回 effect。
开关在 `M_GSCS.lua` 顶部：

| 变量 | 默认 | 作用 |
|---|---|---|
| `gscs.NERF_ENABLED` | `false` | 总开关；关掉时连判定都不调用 |
| `gscs.NERF_DRYRUN` | `true` | R4 观察模式：只累计 `nerfCounters`，不改 effect |
| `gscs.NERF_ABS_CAP` | `200` | R3 绝对值上限 |
| `gscs.NERF_HP_FACTOR` | `3` | R3 相对上限：3 × 目标最大 HP |
| `gscs.NERF_PCT_COEF` | `1` | R2 归一系数：15% → 15×coef 点 |
| `gscs.NERF_DEBUG` | `false` | 每次「会改」打一行 `NERF` 日志（前 50 条） |

判定顺序（`gsCombatStats_NerfClassify`，纯标量入参 + 多返回值，事件里不建表；
白名单未命中时会有一次 resref 规范化 `sub/upper`）：

1. 目标不在队伍里（`slotOf(target) < 0`）→ 放过；
2. **R1** `m_sourceRes` 命中 `gsdmg_allow.2da` → 放过；
3. **R2** `mode ∈ {1,2,3}` → 清模式位，数值当点数（`mode 4+` 不动）；
4. **R3** 只对「来自 effect」（有 `sourceRes` 或 `sourceType`）的伤害：
   `cap = min(NERF_ABS_CAP, NERF_HP_FACTOR × 目标最大HP)`，先缩骰数、再夹数值；
   基础武器伤害（含背刺）没有来源，天然跳过；
5. **R4** `NERF_DRYRUN` → 只记 `why`（`pct` / `cap` / `pct+cap` / `weapon` / `allow`）。

白名单 `gsdmg_allow.2da` 是单列 RESREF，安装时 `COPY`，其它 mod 可以 `APPEND`；
运行期在 `install()` 里读一次（`override/` 优先），读不到就是空表，不阻断安装。

> 想先观察：`NERF_ENABLED=true` + 保持 `NERF_DRYRUN=true`，
> 日志形如 `NERF cap mode=0 amt=500->200 nd=0->0 cap=200 res=[SPPR999]`。
> 阈值确认后再关掉 `NERF_DRYRUN` 才是真削。

桩测：`tests/stage2_smoke.lua`（55 条断言，含 `APPLY` 真改写 effect 的接线）。

## 阶段 0：观察日志

`M_GSCS.lua` 在 UI 载入后做两件事：包装 EEex 的两个伤害钩子（先调原函数，保住「按伤害打断施法」），
然后调 `EEex_Sprite_Hook_OnLoadConcentrationCheckMode` 打开钩子闸门（与改 `CONCENTR.2DA` 走同一条代码路径，
但不动 2DA）。开关在文件顶部：

| 变量 | 默认 | 作用 |
|---|---|---|
| `gscs.DEBUG_DAMAGE` | `false` | 每次伤害打一行日志（阶段 0 的诊断用） |
| `gscs.DEBUG_TAKEN` | `false` | 每次**队员承伤**打一行日志，带 `kind=phys/magic`（承伤归类核对用） |
| `gscs.DEBUG_BATTLE` | `true` | 战斗开始 / 结束各打一行 |
| `gscs.ACTIVATE_GATE` | `true` | 打开钩子闸门；关掉则完全静默、也不接管打断判定 |
| `gscs.HEAL_HOOK` | `true` | 是否在启动（菜单载入回调）时自动装治疗钩子；装的时候会自动关/开代码保护 |
| `gscs.HEAL_EXIT_HOOK` | `true` | 是否同时装出口钩子（读 HP 差）。函数只有一个 `ret`，入口/出口严格 1:1；出问题就先关掉只留入口 |
| `gscs.HEAL_PROBE` | `true` | 装钩子前先往 `.text` 的 `0xCC` 死区写一次 `jmp`，验证 JITAt 真的能写；日志会回读 8 字节 |
| `gscs.HEAL_ACCOUNT` | `true` | 治疗是否入账（写 `gsdmg_hl*`）；关闭时只打日志，不动存档。`srcId <= 0` 的再生类自愈始终不入账 |
| `gscs.DEBUG_HEAL` | `true` | 每次治疗打一行 `HL` 日志（观察期用来核对来源字段） |
| `gscs.LOG_FILE` | `true` | 关键步骤 / 安装结果 / `HL` 行同时写游戏目录的 `gsCombatStats.log`（逐行 flush，崩溃后仍在） |

日志走 `print()` → EEex 控制台（`INFO: LPRINT:`），一行一条，字段固定：

```
[gscs] #12 mode=0 dtype=8(fire) srcType=1 srcRes=[SPPR304] fromEff=1 amtIn=0 dice=8x6 rawIn=48 amtOut=27 hp=64->37 taken=27 src=2 dst=4 depth=0
```

- `mode`：0 普通 / 1 设为值 / 2 设为百分比 / 3 按最大 HP 百分比扣
- `dtype`：`DAMAGES.IDS` 位值 + 名字（`0 = 破碎`；多位写成 `fire+piercing`；`65535` = `pure`，即 `0xFFFF0000` 纯粹伤害）
- `fromEff`：`srcRes` 或 `srcType` 非空即为 1，用来验证「基础武器伤害（含背刺）资源来源为空」
- `amtIn / dice / rawIn`：入口的「定义」（未掷骰），`rawIn = amtIn + dice`
- `amtOut`：出口的数值（引擎已写回：掷骰 + 抗性/增伤修正；实测与 `taken` 逐条相等，抗性 >100% 时为负）
- `taken`：起始 HP − 当前 HP；负数=负贡献（照常累加，不单列「治疗」）
- `src/dst`：队员槽位（`-1` 非队员，`-2` 不是精灵/取不到）

治疗日志（`DEBUG_HEAL`，观察期默认开）：

```
[gscs] HL #3 hp=41->63 healed=22 srcId=1234 srcSlot=0 srcType=1 srcRes=[SPPR101] amtIn=30 dstSlot=2
```

- `healed`：HP 实涨（负值=掉血，不计入治疗；0 = 过量治疗）
- `srcId`：effect 的 `m_sourceId`（钩子拿不到 sourceSprite，只能靠它反查施法者）
- `srcType/srcRes`：用来区分法术（1）/ 物品（2）/ 天生能力；药水与再生也在观察范围内
- `dstSlot`：受益者槽位（`-1` = 非队员，比如召唤物/友军）

桩测（工作区根目录，两个运行时都要跑、输出应一致；LuaJIT 走 `scripts/luajit-host`）：

```
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage0_smoke.lua
dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage0_smoke.lua
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage1_smoke.lua
dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage1_smoke.lua
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage2_smoke.lua
dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage2_smoke.lua
```

预期：`stage0` → `ALL PASS (8 events)`；`stage1` → `ALL PASS (battles=6, events=27)`；
`stage2` → `ALL PASS (55 checks)`。

## 设计要点

调研文档 `docs/EEex_伤害统计_可行性调研.md` 是唯一的事实来源，动手前先读它，尤其是：

- 钩子是 EEex 装好的私有入口（`EEex_Sprite_Hook_OnDamageEffect*`），要用「包装原函数」的方式接，不能直接覆盖；
- 只统计 HP 差，不用 `m_effectAmount`；
- 承伤只分物理（钝/刺/斩/远程）与非物理，混合类型归非物理；负伤害不进承伤；
- 召唤物承伤只记总数并归到主人，不混进队员的 phys/magic；敌方召唤物不计；
- 百分比模式的「数值」是百分数，不是血量；
- `DAMAGES.IDS` 的值是位值且 `CRUSHING = 0`，不能直接当数组下标；
- 纯粹伤害只认 `0xFFFF0000`（类型字段全 1），不吃类型抗性、单列 `pure`；`0xFFFFFFFF` 不可用（低 16 位模式变 `0xFFFF`，等于 0 伤害）；
- 2.6 / 2.7 地址不同但标签相同，代码里不写死 VA。