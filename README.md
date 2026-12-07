# gsCombatStats

《博德之门 II：增强版》/ EET 的 EEex 插件：**战斗伤害统计** + **超模伤害平衡**。

> 当前状态：**0.18.0**——统计本体 + 面板（F8，五视图 + 帮助页 / 排序 / 类型下钻 / DPR 峰均 /
> 历史最高 / 分人曲线「上下两幅 + 图例点选」）+ **中英双语** + Part 2 削弱判定层（默认关闭）。两个组件安装流程可用；`M_GSCS.lua` 已接上
> `CGameEffectDamage::ApplyEffect()` 的入口/出口两个 Lua 钩子，按 **15 类**（13 类 + `pure` + `other`）
> 统计队员 / 队员召唤物的实际伤害，另外统计**队员承伤**（只分物理 / 非物理两桶）与
> **召唤物承伤**（不分类型，单个总数，归到主人名下），
> 维护「本场 / 上一场」，并**按 EEex UUID 派生的 tag** 把累计写进 GAM 全局整数（schema 4）。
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
├── lang/
│   ├── ui_keys.tsv      UI 文案契约（id / key / args / maxpx / pt）
│   ├── schinese/        setup.tra（安装器）+ ui.tra（UI）
│   └── english/         setup.tra + ui.tra
├── lua/
│   ├── M_GSCS.lua       运行期脚本
│   ├── M_GSCS_I18N_zh_CN.lua   生成物（勿手改）
│   └── M_GSCS_I18N_en_US.lua   生成物（勿手改）
├── menu/gscsui.menu     统计面板（EEex 自定义 UI，运行期 EEex_Menu_LoadFile 注册）
└── 2da/gsdmg_allow.2da  削弱白名单
tests/
├── stage0_smoke.lua     阶段 0 日志桩测
├── stage1_smoke.lua     阶段 1 统计 / 战斗边界 / 落盘 / 面板桩测
└── stage2_smoke.lua     阶段 2 削弱判定（白名单 / 归一 / 上限 / 观察）
docs/
└── EEex_伤害统计_可行性调研.md   调研与设计（含 2.6 / 2.7 双版本核对）
```

工作区根目录另有 i18n 工具：`scripts/build_gscs_i18n.py`（tra → Lua）与
`scripts/check_gscs_i18n.py`（过期 / 占位符 / key 引用 / 宽度预算）。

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

**落盘键**（schema 4，按 tag 记账；键数随在队人数增长，不固定）：

| 键 | 数量 | 内容 |
|---|---|---|
| `gsdmg_<tag>_<type>` | 15 / 人 | 队员累计（有符号） |
| `gsdmg_sm_<tag>_<type>` | 15 / 人 | 召唤物按主人拆 |
| `gsdmg_tk<tag>_<kind>` | 2 / 人 | 承伤（`1` 物理 / `2` 非物理） |
| `gsdmg_tks<tag>` | 1 / 人 | 召唤物承伤总数（不分类型） |
| `gsdmg_hl<tag>_<kind>` | 2 / 人 | 提供的治疗（`1` 给队伍 / `2` 其他；`HEAL_ACCOUNT` 打开后才写） |
| `gsdmg_hlr<tag>` | 1 / 人 | 该队员实际收到的有效治疗 |
| `gsdmg_pk<tag>` | 1 / 人 | 该队员**历史最高 DPR**（一场里最猛的一整轮） |
| `gsdmg_pk` | 1 | **全队历史最高 DPR**（同一秒先按人求和再看 6 秒窗口） |
| `gsdmg_sum_<type>` | 15 | 召唤物合计 |
| `gsdmg_ver` | 1 | schema 版本（当前 `4`） |

> `<tag>` 是 EEex UUID 派生的身份键（如 `u00000017`），不再是头像槽位，也不是 resref。
> schema 1（槽位键）与 schema 2（resref 键）都直接弃用（旧键留在 GAM 里不动，新键从 0 起算）；
> **3 → 4 只新增最高 DPR 两个键，原有键照常读**，不会丢累计。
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

> **热键**：**F8** 开关面板 / **F9** 控制台快照。
> **F10、F11 都不占**（F10 的手动补装治疗钩子、F11 的字体探针都已删掉；F11 由 buffbot 用来开它自己的面板）。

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
- **治疗**：`gsCombatStats_HealStart/HealDone` 由自装钩子驱动（启动时自动装，失败会写日志）。装钩子要
  `EEex_DisableCodeProtection()` / `EEex_EnableCodeProtection()` 成对包住（InfinityLoader 默认把代码段设成
  受保护，不关就写不进 `.text`，会直接崩）；日志会按顺序打
  「代码保护 API → 版本指纹 → JIT 自检 → 试写死区 → 核对签名 → 装入口 → 装出口」，崩在哪一步一眼能看出来。
  版本识别先用 EEex 的 label 指纹（伤害钩子的地址，2.6/2.7 不同），认不出再按字节签名试；
  死区探针按版本登记，且写之前要求 16 字节全是 `0xCC`，否则跳过（不会盲写别的版本的代码）。
  装好后 `HEAL_ACCOUNT = true`，治疗开始入账；**但 `srcId <= 0` 的再生类周期自愈不入账**
  （实测每秒一条、满血也触发，进了「受到」就会把数字拉偏），只写日志并计入 F9 首行的 `self=`。
- 面板可用（**F8**）：排序 / 类型下钻 / DPR 峰值与平均 / DPR 曲线，细节见下节；
  自动清零开关还没做。

## 面板（0.18.0：五视图 + 帮助页 + 分人曲线上下两幅）

**F8** 开关。表格按固定格子排版：队员 ｜ 输出 ｜ 承伤（`物理 / 非物 / 召唤` 三格）｜ 治疗（`队 / 其他 / 被治` 三格），
数字列一律**右对齐**，逐列对齐（0.15.0 起，之前承伤/治疗是一整串居中文本）。
字号也整体上调：标题 19pt、队员行 16pt、列头 15/13pt、底部按钮 15pt、图例 13pt；曲线那 66 个 label 仍是 10pt（11 行要塞进 140px）。

**大数字**：超过 4 位自动换单位（`gsCombatStats_Num`）——`9999` → `9999`，`12345` → `12.3K`，
`1234567` → `1.2M`，`123456789` → `123M`，`2.5e9` → `2.5B`，负数保留符号。用 **K / M / B**（纯 ASCII）而不是
`万 / 亿`，将来出多语言不用翻译单位。标题里的峰/均/纵轴、footer 合计也走同一套，
这样后期七八位数字不会顶出固定列宽。要改精度或换成科学计数法只需动这一个函数。

底部按钮切**五个视图**：**累计 / 本场 / 上一场 / 类型 / 曲线**。

| 交互 | 行为 |
|---|---|
| 点列头 | 按该列排序（输出 → 承伤 → 治疗 → 名字循环）；名字升序，其余降序 |
| 点队员这一行的**任意位置** | 聚焦该队员并切到「类型」：Top 6 类型 + footer 里「其余 N 类合计」 |
| 「类型」视图里的 `◀ 上一人` / `下一人 ▶` 列头 | 直接换人；标题显示 `名字 (第几人/共几人)`，不用退回列表 |
| 「曲线」 | 6 名队员分上下两幅（每幅 3 人、共用纵轴）；点图例只看该人（再点取消，1 人整幅 / 2 人上下对照），见下节 |
| 「?」（右下角） | 打开/关闭帮助页：五视图说明 + 数据定义 + 操作 + 口径，23 行纯文本；帮助页里按钮变成「◀」 |

**最高 DPR**（0.16.0）：`累计` 标题右边是**全队历史最高 DPR**，`类型` 标题右边是聚焦队员的**个人历史最高 DPR**，
两处都只报 DPR，不带时长 / 事件数。口径与「DPR 峰」一致：一场里最猛的一整轮（6 秒窗口和，不满一轮按整场算）。
每场结束（含换图丢弃）把它并入纪录并写 `gsdmg_pk*`；战斗进行中 / 刚打完还没切场时，按本场实时值一起取最大。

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
  **曲线会自动落到有秒桶的那一份**：选中的是本场但只剩上一场 → 画上一场；选中的是上一场但还没打过 → 画本场；
  选中的是累计 → 优先本场。0.14.1 之前只对「累计」做了这个回落，导致「曲线 → 上一场 → 曲线」时
  （这一局还没打过上一场）图表空白、标题显示「无战斗」，必须点一下「本场」再点「曲线」才恢复——
  关掉 F8 再打开也一样，因为 `typeBase` 还停在 last。

实现要点（踩过的坑都在这）：

- `.menu`（`gscsui.menu`，menu name `GSCS_Menu`）只 `COPY ~override`，**不会自动加载**；
  运行期在 `EEex_Menu_AddAfterMainFileLoadedListener` 回调里 `EEex_Menu_LoadFile("gscsui")`。
  `M_*.lua` 顶层调引擎函数会崩（`0xC0000005`），所有引擎调用都在回调里。
- `Infinity_PushMenu` 传的是 `.menu` 里的 `name`，不是文件名；判断开关用 `Infinity_IsMenuOnStack`。
- 空位行 / 类型视图多余行让 `gsCombatStats_PanelName/Out/...` 返回空串（不依赖条件 `enabled`）。
- **元素顺序决定谁吃到点击**：`.menu` 里后声明的元素画在上面、也优先接收鼠标。曲线的 66 个
  label 因此必须写在「队员行」**之前**——写在后面时它们虽然输出空串不画东西，仍会盖住行的上半截，
  表现为「队员名点不动」。队员名元素也从 170 宽扩到 640 宽并挪到该行最末，整行都能点。
- 队伍扫描、排序、类型明细都在 `gsCombatStats_PanelTitle()` 里限 1 秒一次；
  整页约 179 个元素逐帧求值（其中 66 个曲线 label、54 个表格格、28 个帮助/版本元素），成本仍远低于 EEex 的卡顿阈值。
- **节流值必须按毫秒写**：0.11.5 及以前这两处写成 `15` / `30`（当年按 30 tick/s 算的），
  `TICKS_PER_SEC` 改成 1000 之后它们等于「每帧都刷」——柱子每帧调 60 次 `SetArea`、
  队伍扫描每帧跑一遍。0.12.0 起改成 `TICKS_PER_SEC / 2` 与 `TICKS_PER_SEC`。
- 矩阵数据由 `gsCombatStats_Panel*` 一组全局函数提供，Lua 侧可单独测
  （桩测已覆盖行文本、排序、下钻、曲线）。
- **曲线不再是 template 柱子**（0.14.0 拆掉了）：原来注入 60 个 `GSCS_Bar` 实例、每 0.5 s 调
  60 次 `EEex_Menu_SetTemplateArea`；现在整页静态，运行期零次 `SetArea`，只有字符串在变。
- **退出会话会强制收面板**：三层保险——① 挂 `WORLD_ACTIONBAR` 的 `onClose`（`EEex_Menu_Find` +
  `Get/SetItemFunction`），HUD 一收就跟着收；② `EEex_GameState_AddDestroyedListener` 里 `Infinity_PopMenu`；
  ③ `AddInitializedListener` 清新会话脏栈。引擎不会自动清菜单栈，少了这些会出现
  「面板挂在主菜单上，再进游戏就崩」。

### 多语言与帮助页（0.17.0）

- 翻译源是 `lang/<weidu>/ui.tra` + `lang/ui_keys.tsv`（id ↔ key ↔ 参数 ↔ 像素预算）；构建时由
  `scripts/build_gscs_i18n.py` 编译成 `lua/M_GSCS_I18N_zh_CN.lua` / `_en_US.lua`，**不要手改生成物**。
- 运行期两份表都随包（EEex 自动加载 override 的 `M_*.lua`），用 `Infinity_GetINIString("Language","Text")`
  选 `zh_CN` / `en_US`；缺 key 回退另一语言，再缺显示 `[[key]]` 并只警告一次。
  `EEex_Menu_AddTranslationLoadedListener` 清语言缓存，切语言不用重装。
- 校验：`python scripts/check_gscs_i18n.py --strict` 检查 id/key 对齐、`%s`/`%d` 占位符、
  生成物是否过期、代码/菜单引用是否都存在，以及每个槽位的**宽度预算**（CJK 1.0em / 拉丁 0.7em，
  `maxpx` 写在 tsv 里）。当前最紧的是 `title.type` 英文 94%。
- 帮助页是第六个视图（`view=="help"`，不进 `VIEW_SET`）：右下角 `?` 切换，页面里表格/曲线全部返回空串。
  四段共 23 行（视图 5 / 操作 5 / 数据定义 8 / 口径 5），一行一个 `text` 元素，不依赖引擎换行。
- 几何：五个视图按钮 5×92（140/236/332/428/524），图例两行 3×190（y=174/196，在曲线**上方**），
  `?` 在 `800 434 40 24`；标题区保持 550px。

### 曲线（0.18.0）：上下两幅 + 图例点选

文本 UI 没有画布，一个字符格只能放**一个字形 + 一个颜色**——两个人落在同一格时，后画的会把先画的盖掉。
0.17.0 之前 6 条线叠在一个坐标系里，数值接近时只能看见最上面那条。0.18.0 起分两步解决：

- **上下两幅**：第 0..4 行是上半幅、第 6..10 行是下半幅，第 5 行留空当分隔；每幅 5 行 × 8 档 =
  **40 档**，两幅**共用同一个纵轴**（`axisMax` 取所有可见列值的最大值），所以上下可以直接比高低。
  6 人按颜色号分组：0-2 在上、3-5 在下。
- **图例点选**（图例已挪到曲线**上方** y=174/196，不再和底部按钮重叠）：点一下只看该人（`▶` 打头），
  再点取消；选 1 人时**独占整幅 87 档**，选 2 人时**先选的在上、后选的在下**（自动分开，不会互相盖）。
  纵轴跟着可见的人重算，所以看辅助职业时不会被输出第一的队友拉平。
- **纵轴刻度**变成每幅一组（顶 = axisMax / 底 = 0），整幅模式只留最上和最下两格。

图例的点击**不是**挂在文字上的：6 段文字是 `label`（只画、不吃点击），同位置再压 6 个**不带 `bam` 的
`button`** 当热区（原版 `UI.MENU` 里 232 个 `button` 都这么用，`label` + `button` 的分工与 buffbot 一致）。
这样文字渲染完全不受按钮状态影响，点击又走引擎最标准的按钮路径；顺带把「图例第二行压在底部按钮上」
的老问题一起移走（图例现在在曲线上方）。

排布：`.menu` 里 **66 个单行 `label`**（6 人 × 11 行），全部 `area 196 <y> 614 28`（盒子 28 高、
行距 14，多出来的 14px 是给行盒的余量，否则 10pt 字会被裁掉底边），
`text lua "gsCombatStats_Spark(人, 行)"`，同一人的 11 行写同一个 `text color`。

- **横向** 60 列，每列 `ceil((maxSec+1)/60)` 秒；列值按轮伤归一（与 60 柱曲线同口径）。
- **纵向** 11 行 × 每格 8 档（`▁▂▃▄▅▆▇█` 表示「线穿过这一格的下 1/8…8/8」）= **87 档**。
- **竖向连接**：相邻两列落差大时，把「上一列高度 → 这一列高度」之间的格子用 `█` 补满，
  画出来是连续阶梯而不是一堆孤立的点（0.12.2 之前的版本就是散的，看不出趋势）。
- **一格 ≈ `axisMax / 39` 点 DPR**（半幅 40 档；只看一人时整幅 87 档）：`axisMax` 取**可见**列值的
  最大值再取整到 1 / 1.5 / 2 / 3 / 5 / 7 / 10 × 10ⁿ（避免每次换轴整图跳动），战斗进行中只升不降。
  0.14.0 曾改成 90 分位「削峰」，结果是把 500 以上的值全夹平在顶行、反而看不出高低，0.14.1 已回退。
- **秒桶按真实秒数记**（`BATTLE_MAX_SEC = 3600`，够一场 1 小时）。0.14.4 修掉一个会把纵轴拉爆的 bug：
  以前上限是 300 秒，**5 分钟之后的伤害全被夹进 300 号桶**；那一列又刚好只剩 1 个有效秒，
  归一化时 ×6，于是这一列越堆越高、纵轴一路涨到七千（`niceCeil` 取整后正好是 7000）。
  现在超限/时钟倒退只是**不写桶**，不再往同一秒里堆。
- 诊断：`gscs.DEBUG_SPARK = true` 后曲线页每 2 秒写一行
  `SPARK dbg view=… axis=… max=… col=… span=… sec=…`（峰值出现在第几列、每列几秒、末列到第几秒），
  日志同时进 `gsCombatStats.log`；战斗开始/结束/超时切场也改走同一条日志。
- **6 色用 Okabe-Ito 色盲友好配色**：橙 `230,159,0` / 天蓝 `86,180,233` / 蓝绿 `0,158,115`
  / 黄 `240,228,66` / 紫红 `204,121,167` / 白 `255,255,255`，写死在 `.menu` 的 6 组 label 上。
- **坐标轴与图例**：左边 4 个纵轴刻度（上幅顶/底、下幅顶/底），底部 3 个横轴刻度
  （`0s` / 中段 / 总秒数），曲线**上方**两行 3×190 的 `■ 名字` 图例（可点，见上节）。
  颜色**跟着人走**（`SPARK.colorOfTag`，键是 EEex UUID 派生的 tag），不跟槽位也不跟排序：
  换位、点列头排序、换人之后颜色都不会串到别人头上；队员离队释放颜色，回来若还空着会拿回原色。
  轴线信息（纵轴上限、每列多少秒）放在标题里。
- **必须共用纵轴**，否则每人各自归一后看起来一样高，失去比较意义。
- 行距靠**绝对坐标**给（不是字符串换行），所以完全绕开 CJK 行高 1.2–1.3em
  导致块字符之间露缝的问题。
- **性能**：位置全静态，运行期**零次 `SetArea`**；
  字符串只在数据变化时（≤2 Hz）重建，其余帧返回缓存。每帧真正画出的实字 = 6 × 60 = 360 个。
- 块字符必须与空格**同宽**，否则同一行的列会歪；换字体时进游戏看曲线是否对齐（原来的 F11 探针已删除）。

### 多色曲线与块字符（字体）

**不要用 `- | / \` 拼折线**——中文主字体是比例字体，ASCII 宽度不一致，必然错位；
块字符 `▁▂▃▄▅▆▇█` 在 CJK 字体里是全角 1em、空格也是同样的全角宽度，逐列严格对齐。

- **列数上限**：全角字符 10pt 下约 10–13px/个，620px 曲线区最多 **60 列**
  （3–5 分钟战斗 ≈ 每列 3–5 秒）。
- **对数刻度**：分幅后每幅只有 40 档，10 DPR 和 300 DPR 同时出现时形状还是会被压扁，需要时可换成
  `log(1+dpr)` 归一（代价是每格代表的数值不再相等）。目前是线性 + 1-2-5 取整。
- **字重**：Light/Thin 下相邻 `█` 之间会露 1px 缝、整行变虚线；至少 Regular，Medium 更稳。
- 要换等宽字体时**只给曲线那几个元素**加 `text font "<MONO资源名>"`，中文 label 不动。
  换完进游戏目测列宽是否对齐、相邻块之间有没有缝（`ni` 不校验字体，原来的 F11 探针已删除）。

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
运行期在 `install()` 里读一次：先 `EEex_Resource_Load2DA("gsdmg_allow")`（引擎资源管理器，不依赖 io），
失败再退回 `override/gsdmg_allow.2da` 文本解析；两者都没有就是空表，不阻断安装。
日志会打 `来源=eeex/io/none`。

> 想先观察：`NERF_ENABLED=true` + 保持 `NERF_DRYRUN=true`，
> 日志形如 `NERF cap mode=0 amt=500->200 nd=0->0 cap=200 res=[SPPR999]`。
> 阈值确认后再关掉 `NERF_DRYRUN` 才是真削。

桩测：`tests/stage2_smoke.lua`（63 条断言，含 `APPLY` 真改写 effect 的接线与 2DA API 读取）。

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
C:\Users\robov\miniconda3\python.exe scripts\build_gscs_i18n.py
C:\Users\robov\miniconda3\python.exe scripts\check_gscs_i18n.py --strict
```

预期：`stage0` → `ALL PASS (8 events)`；`stage1` → `ALL PASS (battles=7, events=29)`；
`stage2` → `ALL PASS (63 checks)`；i18n → `i18n OK`（worst width 94%）。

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