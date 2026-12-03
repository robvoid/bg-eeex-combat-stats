# gsCombatStats

《博德之门 II：增强版》/ EET 的 EEex 插件：**战斗伤害统计** + **超模伤害平衡**。

> 当前状态：**阶段 1（统计本体）**。两个组件安装流程可用；`M_GSCS.lua` 已接上
> `CGameEffectDamage::ApplyEffect()` 的入口/出口两个 Lua 钩子，按 **15 类**（13 类 + `pure` + `other`）
> 统计队员 / 队员召唤物的实际伤害，另外统计**队员承伤**（只分物理 / 非物理两桶），
> 维护「本场 / 上一场」，并把累计写进 GAM 全局整数。**不改任何伤害数值**；面板还没做（阶段 1.5）。

## 组件

| # | 组件 | 内容 |
|---|---|---|
| 1 | 战斗伤害统计 | 1a 队伍累计（按伤害类型分类，召唤物单列，落盘到存档）；1b 本场 / 上一场（纯内存） |
| 2 | 平衡性调整 | 百分比伤害归一、超量伤害上限、资源名白名单（默认观察模式） |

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
└── 2da/gsdmg_allow.2da  削弱白名单
tests/
├── stage0_smoke.lua     阶段 0 日志桩测
└── stage1_smoke.lua     阶段 1 统计 / 战斗边界 / 落盘桩测
docs/
└── EEex_伤害统计_可行性调研.md   调研与设计（含 2.6 / 2.7 双版本核对）
```

## 阶段 1：统计本体

| 项 | 规则 |
|---|---|
| 统计对象 | 队员造成的伤害（来源是队员本人，或队员的召唤物） |
| 数值 | 出口 HP 差，按符号累加（负值抵减，不单列治疗） |
| 类型 | 15 桶：`crushing/acid/…/stunning` + `pure`（`0xFFFF0000`）+ `other`（未知值或未命中） |
| 多类型组合 | 按最低位归档（不做排列组合） |
| 召唤物 | `m_lSummonedBy` → 队员才算；主人不在队里/取不到 → 不计 |
| 战斗边界 | 队员相关伤害开场；90 s 无伤害**且**引擎无战斗信号才结束；换图丢弃；5 min 硬上限（防敌对 NPC 拖住） |
| 本场 / 上一场 | 纯内存；超时结束时本场进上一场 |
| 累计 | 写 GAM 全局整数，每 5 s 或战斗结束落盘 |
| 承伤（队员） | 只分**物理 / 非物理**两桶（省字段）：物理 = 钝/刺/斩/远程，其余全算非物理；混合类型归非物理；只算实际掉的血、负伤害不计 |

**落盘键**（当前 208 个）：`gsdmg_<slot>_<type>`、`gsdmg_sum_<type>`、`gsdmg_sm<slot>_<type>`、
`gsdmg_tk<slot>_<kind>`（`1` 物理 / `2` 非物理）、`gsdmg_ver`。
> ⚠️ 这里的 `<slot>` 是**头像槽位**：拖拽换位、中间有人离队都会让统计错位（而且是写进存档的错位）。
> 目标形态是改成按 **CRE resref** 派生的身份键（`gsdmg_<tag>_<type>`，schema 2），见设计文档 2.3.1。

**调试**：聊天/游戏界面按 **F9**，EEex 控制台会打印「累计 / 本场 / 上一场」快照，每段带一行承伤
（`slotN: phys=… magic=…`），第一行还会给出 `本次会话 events/battles/sum` 与引擎的
`counter/enemy` 两个信号；紧接着是按头像序的**队伍身份**：

```
[gscs] === 队伍身份 人数=6（pidx 是头像序、cidx 是队伍序，换位/离队时这两列会变；resref 不该变）===
[gscs] pidx=0 cidx=0 resref=[jaheira] name=[贾希拉] uuid=0x...
```

（`gscs.DEBUG_BATTLE` 控制开/结束/续场各一行；`gscs.DEBUG_DAMAGE` 打开后是逐条伤害日志；
`gscs.DEBUG_TAKEN` 打开后只打「目标是队员」的承伤行，带 `kind=phys/magic`。）

> **累计 ≠ 本场 + 上一场**：`累计` 是写进存档的历史总和（跨战斗、跨会话），
> 只有当这份存档里此前一场都没打过时，它才等于「本场 + 上一场」。要核对有没有重复计数，
> 看 F9 第一行的 `battles`/`sum`：`battles` 是本次会话的场次数。

已知限制：

- **记账维度是头像槽位**：换位/中间有人离队会让累计值错位（且会写进存档）。F9 的「队伍身份」
  行已经能核对候选身份字段（resref/name/uuid），改成按 resref 记账的方案见设计文档 2.3.1；
- 读档靠「游戏时间倒退 / 跳进 4 小时」识别；读一份时间更晚（<4 h）的档识别不出来；
- 超时切换是惰性的（EEex 没有 tick 监听），下一条伤害或按 F9 时才落定「上一场」；
- 引擎战斗信号读的是 `CGameArea.m_nBattleSongCounter` / `m_nEnemyCountLast`，**字段名还没在游戏内验证**；
  读不到就退回「只看 90 s」，F9 第一行会显示这两个值方便确认；
- **治疗未实现**：原版治疗走 opcode 17（`CGameEffectHeal::ApplyEffect`），EEex 没有对应钩子。
  已定口径与方案（每人 2 桶：给队伍/其他，外加被治疗总量；需要自装汇编钩），见设计文档 **2.2.2**，
  排在阶段 1.6（风险最高，最后做）；
- 召唤物承伤暂不统计；面板、自动清零开关留到下一阶段。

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

桩测（工作区根目录，两个运行时都要跑、输出应一致）：

```
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage0_smoke.lua
C:\ProgramData\anaconda3\python.exe -X utf8 tools\luajit_run.py bg-eeex-combat-stats\tests\stage0_smoke.lua
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage1_smoke.lua
C:\ProgramData\anaconda3\python.exe -X utf8 tools\luajit_run.py bg-eeex-combat-stats\tests\stage1_smoke.lua
```

预期：`stage0` → `ALL PASS (8 events)`；`stage1` → `ALL PASS (battles=6, events=20)`。

## 设计要点

调研文档 `docs/EEex_伤害统计_可行性调研.md` 是唯一的事实来源，动手前先读它，尤其是：

- 钩子是 EEex 装好的私有入口（`EEex_Sprite_Hook_OnDamageEffect*`），要用「包装原函数」的方式接，不能直接覆盖；
- 只统计 HP 差，不用 `m_effectAmount`；
- 承伤只分物理（钝/刺/斩/远程）与非物理，混合类型归非物理；负伤害不进承伤；
- 百分比模式的「数值」是百分数，不是血量；
- `DAMAGES.IDS` 的值是位值且 `CRUSHING = 0`，不能直接当数组下标；
- 纯粹伤害只认 `0xFFFF0000`（类型字段全 1），不吃类型抗性、单列 `pure`；`0xFFFFFFFF` 不可用（低 16 位模式变 `0xFFFF`，等于 0 伤害）；
- 2.6 / 2.7 地址不同但标签相同，代码里不写死 VA。