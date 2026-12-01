# gsCombatStats

《博德之门 II：增强版》/ EET 的 EEex 插件：**战斗伤害统计** + **超模伤害平衡**。

> 当前状态：**阶段 0（只观察）**。两个组件的安装流程可用；`M_GSCS.lua` 已接上
> `CGameEffectDamage::ApplyEffect()` 的入口/出口两个 Lua 钩子，把每次伤害打成一行日志，
> **不改任何伤害数值**。统计分桶、召唤物归属、面板都还没做。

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
└── stage0_smoke.lua     阶段 0 桩测（不依赖游戏，两个 Lua 运行时都能跑）
docs/
└── EEex_伤害统计_可行性调研.md   调研与设计（含 2.6 / 2.7 双版本核对）
```

## 阶段 0：观察日志

`M_GSCS.lua` 在 UI 载入后做两件事：包装 EEex 的两个伤害钩子（先调原函数，保住「按伤害打断施法」），
然后调 `EEex_Sprite_Hook_OnLoadConcentrationCheckMode` 打开钩子闸门（与改 `CONCENTR.2DA` 走同一条代码路径，
但不动 2DA）。开关在文件顶部：

| 变量 | 默认 | 作用 |
|---|---|---|
| `gscs.DEBUG_DAMAGE` | `true` | 每次伤害打一行日志 |
| `gscs.ACTIVATE_GATE` | `true` | 打开钩子闸门；关掉则完全静默、也不接管打断判定 |

日志走 `print()` → EEex 控制台（`INFO: LPRINT:`），一行一条，字段固定：

```
[gscs] #12 mode=0 dtype=8(fire) srcType=1 srcRes=[SPPR304] fromEff=1 amtIn=0 dice=8x6 rawIn=48 amtOut=27 hp=64->37 taken=27 src=2 dst=4 depth=0
```

- `mode`：0 普通 / 1 设为值 / 2 设为百分比 / 3 按最大 HP 百分比扣
- `dtype`：`DAMAGES.IDS` 位值 + 名字（`0 = 破碎`；多位会写成 `fire+piercing`）
- `fromEff`：`srcRes` 或 `srcType` 非空即为 1，用来验证「基础武器伤害（含背刺）资源来源为空」
- `amtIn / dice / rawIn`：入口的「定义」（未掷骰），`rawIn = amtIn + dice`
- `amtOut`：出口的数值（引擎已写回：掷骰 + 抗性/易伤修正；负值=治疗，实测与 `taken` 逐条相等）
- `taken`：起始 HP − 当前 HP；负数=治疗
- `src/dst`：队员槽位（`-1` 非队员，`-2` 不是精灵/取不到）

桩测（工作区根目录）：

```
C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage0_smoke.lua
C:\ProgramData\anaconda3\python.exe -X utf8 tools\luajit_run.py bg-eeex-combat-stats\tests\stage0_smoke.lua
```

两边都应输出 `ALL PASS (7 events)`。

## 设计要点

调研文档 `docs/EEex_伤害统计_可行性调研.md` 是唯一的事实来源，动手前先读它，尤其是：

- 钩子是 EEex 装好的私有入口（`EEex_Sprite_Hook_OnDamageEffect*`），要用「包装原函数」的方式接，不能直接覆盖；
- 只统计 HP 差，不用 `m_effectAmount`；
- 百分比模式的「数值」是百分数，不是血量；
- `DAMAGES.IDS` 的值是位值且 `CRUSHING = 0`，不能直接当数组下标；
- 2.6 / 2.7 地址不同但标签相同，代码里不写死 VA。