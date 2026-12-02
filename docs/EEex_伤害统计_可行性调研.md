# EEex 伤害统计 + 超模伤害削弱 —— 可行性调研与设计

> 一句话：**两件事可以共用同一个钩子**。EEex 已经在 `CGameEffectDamage::ApplyEffect()`
> 的入口与出口各挂了一个汇编钩子，入口可写（能削），出口可读（能统计）。难点不在可行性，
> 而在口径、白名单和「百分比模式的数值不是血量」这一层语义。

调研对象：`eeex-v1.3.1/`（本仓库内版本）、`BG2EE/`（干净原版，2.6.6.0，已实测读表/反汇编）。
本文是调研 + 设计，不含实现代码。

> **2026-12-01 追加**：在本机 BG2EE **2.7.3.0**（已装 EEex v1.3.1）上复核了一遍。
> 2.6.6.0 的数字全部保留不动，2.7 的对应地址与差异统一见 **0.1** 以及各节里的「2.7」标注。
> 结论先说：**这套设计对 2.6 / 2.7 都成立，实现上不需要按版本分支。**

---

## 0. 结论速览

| 问题 | 结论 |
|---|---|
| 能不能拿到「谁对谁造成多少伤害」 | 能。钩子在 `ApplyEffect` 入口/出口，参数是 `effect / sourceSprite / targetSprite` |
| 能不能按伤害类型分 | 能。类型在 `Parameter 2`（EEex 字段名 `m_dWFlags`）高 16 位 |
| 能不能在伤害生效前改数值 | 能，**只能在入口钩子**（`-StartingCalculations`，2.6 `0x1401AD03A` / 2.7 `0x1401AD24A`）改；出口已是事后 |
| 百分比伤害能不能识别 | 能。模式在同一个字段的低 16 位（`type & 0xFFFF`），格式 `DAMAGES.IDS<<16 | mode` |
| 百分比能不能改成固定值 | 能。清模式位 + 写平值即可，抗性/豁免随后重新生效 |
| 是不是公开 API | **不是**。要接手 EEex 的两个全局 Lua 入口（`EEex_Sprite_Hook_OnDamageEffect*`） |
| UI 能不能做 | 能，`.menu` + `text lua` + actionbar/热键，本仓库已有两个先例（buffbot、c4Monk） |
| 会不会卡 | 不会。事件驱动（每次伤害一次 Lua 调用，实测 141 ns/事件）；逐帧成本只在面板打开时 |
| 主要风险 | 口径（HP 差/溢出/负伤害）、白名单误伤、抢 EEex 全局入口的兼容性 |

### 0.1 版本适用性：2.6.6.0 与 2.7.3.0

2026-12-01 在本机核对的基线：`Baldur's Gate II Enhanced Edition` 的 `Baldur.exe` 文件版本 **2.7.3.0**，
EEex 为 **v1.3.1**（包里同时带 `loader/v2.6.6.0` 与 `loader/v2.7.3.0`）。核对手段：按
`InfinityLoader.db` 里的模式字节在 `.text` 段里搜（全段唯一命中），再用 `loader/v2.7.3.0/bg2ee/function_names.db`
取函数入口，逐条反汇编对比 2.6 文档里的指令。

| 项 | 2.6.6.0 | 2.7.3.0 | 对实现有影响吗 |
|---|---|---|---|
| EEex 的按版本 dll | `loader/v2.6.6.0` | `loader/v2.7.3.0` | 否，EEex 自己按 exe 版本选 |
| 两个伤害钩子的模式字节 | 有 | 有，`.text` 全段各唯一命中一处 | 否，按模式装钩子 |
| `CGameEffectDamage::ApplyEffect` 入口 | `0x1401ACF40` | `0x1401AD150` | 只影响读反汇编 |
| 入口钩子点（StartingCalculations） | `0x1401AD03A` | `0x1401AD24A` | 否 |
| 出口钩子点（OnDone） | 未逐一记录 | `0x1401AD391` | 否 |
| EFF 字段偏移（0x1C/0x20/0x38/0x3C/0x5C/0x90/0x94/0x9C） | 见 1.4 | 逐条命中，同左（见 0.1.1） | 否，Lua 用命名字段 |
| 模式 0/1/2/3 语义 | 见 1.5 | 指令形状与常量逐条一致（见 1.5） | 否 |
| `m_baseStats.m_hitPoints` / 最大 HP / 幸运修正 | `0x57C` / `0x1DCC` / `0x1E0A` | 同左 | 否，Lua 用命名字段 |
| `CONCENTR.2DA` 的 `CHECK_MODE` | `0` | `0`（本机实测） | 否 |
| `DAMAGES.IDS` 13 项 | 13 项 | 同左（本机实测） | **是**，注意取值是位值不是序号，见 2.1 |

**兼容做法（写实现时必须遵守）**

1. **不要写死任何 VA**。两个钩子是 EEex 拿 `InfinityLoader.db` 的模式字节在内存里搜出来再插桩的，
   2.6/2.7 的地址不同但**标签相同**（`Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations` /
   `-OnDone`）。我们的 Lua 只是重定义 `EEex_Sprite_Hook_OnDamageEffect*`，天然跨版本。
2. **只用 EEex 暴露的命名字段**（`effect.m_dWFlags`、`effect.m_effectAmount`、
   `sprite.m_baseStats.m_hitPoints` 等）。这些偏移由各版本的 `LuaBindings.dll` 提供，Lua 侧不用管。
3. **UI 字符串函数**：2.7 把 `t()` 改名 `getUiString()`，EEex v1.3.1 的 `EEex_Fix.lua:300-312`
   已在运行期给两版互相补别名。写哪个都行，**不要自己再补一份**。
4. **菜单结构偏移**：2.6/2.7 的 `SDL_Rect` 在栈上的位置不同（`EEex_Menu_Patch.lua:495` 的注释），
   EEex 内部按版本动态取。Lua 里别自己算 UI 结构偏移。
5. 安装期不需要按版本分支：WeiDU 侧只有 `GAME_IS ~bg2ee eet~` 与「装了 EEex」两条检查。

### 0.1.1 2.7.3.0 的关键地址（本机核对）

取自 `eeex-v1.3.1/EEex/loader/v2.7.3.0/bg2ee/function_names.db`：

| 函数 / 指令 | 2.6.6.0 | 2.7.3.0 |
|---|---|---|
| `CGameEffectDamage::ApplyEffect` | `0x1401ACF40` | `0x1401AD150` |
| `CGameEffect::ResolveEffect` | `0x1401E81C0` | `0x1401E83D0` |
| `CMessageAddEffect::Run` | `0x14020FBB0` | `0x14020FE10` |
| `CProjectile::AddEffect` | `0x14022A010` | `0x14022A270` |
| `CProjectile::DeliverEffects` | `0x14022ED60` | `0x14022EFC0` |
| `CGameSprite::AddEffect` | `0x140386CD0` | `0x140387310` |
| `CGameSprite::Damage` | `0x14038FBF0` | `0x140390230` |
| `CGameSprite::ProcessEffectList` | `0x1403AB390` | `0x1403AB9D0` |
| 构造 opcode #12（`mov dword ptr [rbx+0x10], 0xC`） | `0x140390E95` | `0x1403914D5` |
| 普通伤害扣血（`sub word ptr [rbx+0x57C], ax`） | `0x1401AD813` | `0x1401ADA23` |
| HP ≤ −10 不再受伤（`cmp word ptr [rbx+0x57C], -0xA`） | `0x1401AD246` | `0x1401AD456` |
| 掷骰循环入口（`cmp dword ptr [r14+0x38], r13d`） | `0x1401AD274` | `0x1401AD484` |
| 掷骰写回（`add dword ptr [r14+0x1C], esi`） | `0x1401AD2A3` | `0x1401AD4B3` |
| 模式 1：`HP = 数值` | `0x1401AD6EE` | `0x1401AD8E0` |
| 模式 2：`HP = 当前HP × 数值 / 100` | `0x1401AD6A7` | `0x1401AD8B7` |
| 模式 3：`HP -= 最大HP × 数值 / 100` | 见 1.5（读 `[rbx+0x1DCC]`） | `0x1401AD88E` |

调用链的形状也一致：2.7 的 `CGameSprite::Damage` 仍只写
`[rbx+0x10]=0xC`（`0x1403914D5`）、`[rbx+0x1C]`（`0x1403914EB`）、`[rbx+0x20]`（`0x1403914E4`）、
`[rbx+0x110]`（`0x140391500`）、`[rbx+0x150]`（`0x140391506`）；`ApplyEffect` 内部附加效果仍走
`call qword ptr [r10+0xE8]`（`0x1401AD37F`）；真正扣血仍是 `sub word ptr [rbx+0x57C], ax`（`0x1401ADA23`）。

> 没核对到的：`Swing` 内部两处 `call CGameSprite::Damage` 的具体 VA（2.6 是 `0x1403B88A4`、
> `0x1403B8C6C`）。这属于「链路说明」，我们的实现不依赖它，先留空。

---

## 1. 共同底座：那个唯一的钩子

### 1.1 EEex 已经把钩子装好了

`CGameEffectDamage::ApplyEffect()`（opcode #12 的结算函数）上有两处钩子：

- `Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations`（入口）
- `Hook-CGameEffectDamage::ApplyEffect()-OnDone`（出口）

安装代码：`eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Sprite_Patch.lua:411-492`
（`EEex_HookAfterRestoreWithLabels`，送的参数依次是 `CGameEffect`、`sourceSprite`、`targetSprite`）。

Lua 入口：`eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Sprite.lua:1499-1527`

```lua
function EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effect, sourceSprite, targetSprite) ... end
function EEex_Sprite_Hook_OnDamageEffectDone(effect, sourceSprite, targetSprite)
    -- damageTaken = 起始 HP - 当前 HP；> 0 时把 {damageTaken, effect, sourceSprite, targetSprite} 记进精灵 UDAux
end
```

⚠️ `EEex.md:151228-151229` 把这两个函数标为「仅源码」，没有 `AddXxxListener` 这种公开注册口，
所以只能「接管道」，不能「挂监听器」。

**2.7.3.0 核对**：两个模式字节在 `Baldur.exe` 的 `.text` 段里各只命中一处：
入口 `3881F81000007407` @ `0x1401AD212`，出口 `448964242041FF92E8000000` @ `0x1401AD37A`。
按 `InfinityLoader.db` 里的 `ADD 56` / `ADD 23` 得到钩子点 `0x1401AD24A` / `0x1401AD391`，
与 2.6 的 `0x1401AD03A` 不是同一地址，但标签同名 —— 所以我们只依赖标签，不依赖 VA。

### 1.2 闸门：不开闸，钩子零成本

两处钩子的第一条指令都是

```asm
cmp byte ptr ss:[<EEex_Sprite_Private_RunCustomConcentrationCheckMem>], 0
jz return
```

（`EEex_Sprite_Patch.lua:431`、`:466`；内存 `:367-368` 初始化为 0）。默认状态下 Lua 一次都不会被调。

开闸只有两条路：`EEex_Sprite_Hook_OnLoadConcentrationCheckMode`（`EEex_Sprite.lua:1463`）
读 `CONCENTR.2DA` 的 CHECK_MODE 看到 `EEex-LuaFunction=<函数名>`；或者直接
`EEex_Write8(EEex_Sprite_Private_RunCustomConcentrationCheckMem, 1)`。

本机 `CONCENTR.2DA` 实测 `CHECK_MODE = 0`（IESDP `concentr.2da`：0 = 任何伤害都打断施法；
2.7.3.0 本机 `ni info CONCENTR.2DA` 同样为 `0`），
所以我们提供的判定函数返回 `damageTaken > 0` 就与原版等价。

**接线方式（推荐 A，不需要汇编）**

| 方式 | 做法 | 代价 |
|---|---|---|
| **A（推荐）** | WeiDU 改 `CONCENTR.2DA` 一格为 `EEex-LuaFunction=<名字>`；`M_*.lua` 重定义两个 `EEex_Sprite_Hook_OnDamageEffect*`；提供判定函数返回 `damageTaken > 0` | 行为等价原版，但 `ConcentrationFailed()` 被整段替换（汇编 `#MANUAL_HOOK_EXIT(1); ret`），需实测打断提示/日志是否照旧 |
| **A′（阶段 0 采用）** | 不碰 2DA：运行期在 `EEex_Menu_AddAfterMainFileLoadedListener` 回调里调 `EEex_Sprite_Hook_OnLoadConcentrationCheckMode("EEex-LuaFunction=<名字>")`，与 A 走同一条代码路径 | 不动 2DA、不直接写私有变量；代价是**读表时机**——若别的 mod 之后把 `CONCENTR.2DA` 设成它自己的 `EEex-LuaFunction`，EEex 会在 `CRuleTables::Construct` 时覆盖函数名（闸门保持开），统计不受影响、打断改由对方判定 |
| B | `EEex_Write8` 直接开闸 + 给 `EEex_Sprite_Private_CustomConcentrationCheckFuncName` 赋值 | 不动 2DA，但改 EEex 私有变量，升级最脆 |
| C | 自己写 x86-64 钩 `CGameSprite::Damage` | 不碰 concentration，但要写汇编、要错开 EEex 已有钩子；不建议首发 |

### 1.3 武器命中、法术、DOT 全部汇到同一个函数（已反汇编确认）

`BG2EE/Baldur.exe` 2.6.6.0 + `eeex-v1.3.1/EEex/loader/v2.6.6.0/function_names.db`：

| 步骤 | 证据（VA，2.6.6.0） | 2.7.3.0 |
|---|---|
| `Swing` 调 `CGameSprite::Damage` 两次 | `0x1403B88A4`、`0x1403B8C6C` | 未核对（不影响实现） |
| `CGameSprite::Damage` 只**构造**效果，不扣血 | 尾部 `0x140390E95: mov dword ptr [rbx+0x10], 0xC`（效果 ID = 12） | `0x1403914D5` |
| 近战封成 `CMessageAddEffect` | 虚表 `0x14058EA28`，`+0x30` = `CMessageAddEffect::Run` | 虚表位置未核对 |
| 远程挂到投射物 | `0x1403B88B3: call CProjectile::AddEffect`；命中后 `CProjectile::DeliverEffects` | `CProjectile::AddEffect` = `0x14022A270`；`DeliverEffects` = `0x14022EFC0` |
| 消息处理器调目标虚表 `+0xE8` | `CMessageAddEffect::Run` @ `0x14020FBB0`，栈上传 `applyNow=1` | `0x14020FE10` |
| `+0xE8` = `CGameSprite::AddEffect` | `0x140386CD0`；`applyNow≠0` 时 `call [rax+0x18]` | `0x140387310` |
| `+0x18` = `CGameEffect::ResolveEffect` | `0x1401E81C0`，末尾**尾调用** `jmp qword ptr [rax+0x10]` | `0x1401E83D0` |
| `+0x10` = `CGameEffectDamage::ApplyEffect` | 虚表 `0x14058E590`（基址 `0x14058E580`，槽 2） | 虚表位置未核对 |
| 真正扣血 | `0x1401AD813: sub word ptr [rbx+0x57C], ax`；`0x57C = m_baseStats(0x560)+0x1C` = `m_hitPoints` | `0x1401ADA23`（偏移仍是 `0x57C`） |

第二条入口同样收敛：`AddEffect` 把效果插进 `[sprite+0x49B0]`/`[sprite+0x4A00]`，
`CGameSprite::ProcessEffectList`（2.6 `0x1403AB390`；2.7 `0x1403AB9D0`）→ `CGameEffectList::HandleList`（`0x1401E4D80`）
→ `ResolveEffect` → `ApplyEffect`。

> 2.7 上只做了「形状」核对（`0.1.1`）：opcode #12 仍在 `CGameSprite::Damage` 尾部构造、
> 仍经目标精灵 `+0xE8` 进效果列表、仍由 `sub word ptr [rbx+0x57C], ax` 扣血。
> 上面 2.6 的虚表地址没有逐个复核，但实现不依赖虚表地址。

> 结论：近战/远程/背刺 + 所有 opcode #12（法术、法杖、DOT、脚本 `Damage()`）都经过这里。
> EEex 的「按伤害打断施法」能覆盖近战，也是依赖这一点。

### 1.4 effect 的关键字段（注意有三个不同的「来源」）

| 字段 | 偏移（=EFF v2.0） | Lua 字段名 | 用途 |
|---|---|---|---|
| 数值 | `+0x1C` | `m_effectAmount` | 固定伤害；武器命中直接写这里 |
| 骰子 | `+0x38` / `+0x3C` | `m_numDice` / `m_diceSize` | 法术的随机伤害（此时数值为 0） |
| **类型 + 模式** | `+0x20` | **`m_dWFlags`** | `DAMAGES.IDS位值 << 16 \| 模式` |
| **资源来源** | `+0x90` / `+0x94` / `+0x9C` | `m_sourceType` / `m_sourceRes` / `m_sourceFlags` | 0=None、1=Spell、2=Item + 父资源名。**只表示「来自哪个 ITM/SPL」**，不是精灵 |
| 抗性/位标志 | `+0x5C` | `m_flags` | bit1 绕过法术抗性、bit2 绕过 199/200/201/259 |
| 对象 ID | `+0x110` / `+0x150` | `m_sourceId` / `m_targetId` | 施法者/目标的**对象 ID**（不是指针） |

> **2.7.3.0 核对**：`ApplyEffect` 里逐条命中 `[r14+0x1C]`、`[r14+0x20]`、`[r14+0x38]`、`[r14+0x3C]`、
> `[r14+0x5C]`、`[r14+0x94]`、`[r14+0x110]`、`[r14+0x150]`，位移与 2.6 完全一致；
> `+0x90`/`+0x9C` 没在 `ApplyEffect` 主路径出现，EFF v2.0 的布局也没变（IESDP 同一份表），
> 需要时用 EEex 的命名字段访问即可。

三种「source」不要混：

1. **资源来源**（`m_sourceType`/`m_sourceRes`/`m_sourceFlags`）：判「这条伤害是不是来自
   ITM/SPL 的 effect 块」。武器基础伤害这三项都为空。
2. **施法者精灵**：钩子的第二个参数 `sourceSprite`（汇编里 `r14` 是 effect、
   `[rbp-0x41]` 是 sourceSprite、`rbx` 是 targetSprite，见 `EEex_Sprite_Patch.lua:434-441`），
   是活的 `CGameSprite` 指针，统计要的就是它。
3. **对象 ID**（`m_sourceId`）：`0x110`，武器命中时 `CGameSprite::Damage` 会写入攻击者的 ID
   （`0x140390EC0`）。`sourceSprite` 为 nil 时可以拿它兜底反查。

> 统计只依赖 2（`sourceSprite` / `targetSprite`），**不依赖 1**；
> 削弱规则才用 1 来区分「基础武器伤害」和「effect 伤害」。

> ⚠️ 常见坑：类型**不在** `m_effectAmount2`（那是 Parameter 3 / `+0x60`）。
> `EEex_Opcode.lua:163` 里 `local param2 = effect.m_dWFlags` 就是 Parameter 2 的读法。

### 1.5 四种模式（`type & 0xFFFF`）

| 模式 | IESDP 名称 | 引擎动作（2.6.6.0 反汇编） |
|---|---|---|
| 0 | 普通伤害 | `HP -= 数值 + 掷骰`（`0x1401AD813`；2.7 `0x1401ADA23`），**走抗性/豁免** |
| 1 | Set to Value | `HP = 数值`（`0x1401AD6EE`；2.7 `0x1401AD8E0`，写回 `0x1401AD8FE`） |
| 2 | Set to Percentage | `HP = 当前HP × 数值 / 100`（`0x1401AD6A7` 读 `[rbx+0x57C]`；2.7 `0x1401AD8B7`） |
| 3 | Reduce by Percentage | `HP -= 最大HP × 数值 / 100`（读 `[rbx+0x1DCC]`=`m_derivedStats+4`；常量 `0xAE147AE1`=`-0x51EB851F`，故为减法），**不查抗性**（2.7 `0x1401AD88E`，常量同为 `0xAE147AE1`） |

2.7.3.0 上把 0/1/2/3 四个分支逐条对过：除以 100 的定点魔数（`0x51EB851F`）、模式 3 的负向魔数
（`0xAE147AE1`）、以及 `mov word` / `add word` / `sub word` 的写法都与 2.6 一致，没有新增模式。

**关键认知**：百分比模式的「数值」只是 15 这种百分数，不是血量。
所以「数值 > 200 就归零」的阈值对模式 2/3 **永远不触发**——必须按模式位单独判。

### 1.6 时机：只有入口能改

`-StartingCalculations` 的钩子点在 `0x1401AD03A`（2.6.6.0；`InfinityLoader.db:2349` 的
`Pattern=3881F81000007407` + `ADD 56`），**早于**类型读取（`0x1401AD2D4`）与掷骰（`0x1401AD280`）。
2.7.3.0 是同一模式命中在 `0x1401AD212`，`+56` 得钩子点 `0x1401AD24A`，仍在类型读取（`0x1401AD4E4`）
与掷骰（`0x1401AD484`）之前 —— 时序关系不变。
`-OnDone` 时血已扣、血花/命中音效/打断/死亡处理都已发生，只能事后补偿。

effect 是 userdata，字段可直接赋值（`EEex_WriteUserDataArgs` 内部就是 `userdata[k] = v`）。

### 1.7 `xdy` 伤害：入口是「未掷」，出口是「已写回」

`CGameEffectDamage::ApplyEffect` 内部的掷骰是**原地修改 effect**：

```asm
0x1401AD274  cmp dword ptr [r14 + 0x38], r13d   ; m_numDice vs 0
0x1401AD278  jbe 0x1401AD2A3                    ; 没有骰子 → 跳过
0x1401AD287  mov ecx, dword ptr [r14 + 0x3C]    ; m_diceSize
0x1401AD28D  call rand                          ; 逐颗掷
0x1401AD297  add esi, eax                       ; 累加
0x1401AD2A3  add dword ptr [r14 + 0x1C], esi    ; ← 把总点数加回 m_effectAmount
0x1401AD2A7  mov r10d, dword ptr [r14 + 0x1C]   ; 读回（此时已是 加值+掷骰）
```

> 2.7.3.0 的同一段（`0x1401AD484`–`0x1401AD4B7`）指令形状相同：
> `cmp dword ptr [r14+0x38], r13d` → `jbe` → `movsx edx, word ptr [rbx+0x1E0A]`（幸运/修正取负）→
> `mov ecx, [r14+0x3C]` → `call 0x140400120`（rand）→ `add dword ptr [r14+0x1C], esi`。
> 所以下面三条纪律对两版都成立。

所以：

| 时点 | `m_effectAmount` | `m_numDice` / `m_diceSize` | 含义 |
|---|---|---|---|
| **入口钩子**（`0x1401AD03A`） | 只有固定加值（火球 = 0，火球+5 = 5） | 仍是 x、y（未掷） | 「定义」 |
| 引擎内部（`0x1401AD280`–`0x1401AD2A3`） | 变成 `加值 + 掷骰总和` | 不变 | 掷骰并写回 |
| **出口钩子** | 已是**最终值**：掷骰 + 抗性/增伤修正（阶段 0 实测与 HP 差逐条相等；抗性 >100% 时为负） | 仍非 0 | 若再算 `amount + 骰数×骰面` 会**重复计数** |

由此得到三条实现纪律：

1. **统计只用 `damageTaken`（HP 差）**。入口的 `m_effectAmount` 是「定义」；出口的 `m_effectAmount`
   已经是抗性/增伤修正后的最终值（阶段 0 实测与 HP 差逐条相等），但它不含
   「HP 见底 / ≤ −10 截断」这一层，所以统一用 HP 差更稳。
2. **想估上限必须在入口**：`rawMax = m_effectAmount + m_numDice × m_diceSize`
   （这是最大可能值，不是实际值）；期望值 ≈ `m_effectAmount + numDice × (diceSize+1)/2`。
3. **削弱只夹上限**：入口把骰数/数值按 cap 缩掉之后，引擎仍会在缩小后的范围内掷骰。
   注意 cap 约束的是「定义值」——引擎内部还会再乘抗性与增伤（实测 +66%），
   所以**落地值不一定 ≤ cap**。要严格限死落地值，只能在出口再截一次（成本更高，阶段 3 再定）。

> **阶段 0 实测（2026-12-01，13 条样本）**：
> - 出口 `m_effectAmount` 与 `HP 差` 每一条都相等，说明抗性/增伤是在 `ApplyEffect` 内部算完并写回 effect 的；
> - 负值来自**火抗 125%** 的目标（`taken=-2..-5`，负伤就是把血加回去）；
>   看似「易伤」的 `rawIn=18 → amtOut=27` 来自**职业技能每轮一次的 +66% 增伤**，不是抗性；
> - 入口 `amtIn` 是**未修正**值：同一把武器 `amtIn=30/31/35/76`，落地只有 `6/4/7/8`。
>   如果 R3 只看入口数值，普通武器会被大面积误判——这就是 3.2 要按 `fromEff` 摘掉基础武器伤害的原因；
> - **负值不做特殊处理**：统计直接按符号累加（负值抵减该来源/该类型的总量），不单列「治疗」。

两个附带边界（影响统计口径）：

- `0x1401AD246 cmp word ptr [rbx+0x57C], -0xA; jle ...`（2.7 同一条在 `0x1401AD456`）：
  **HP ≤ -10 的目标不再接受伤害**，
  所以对尸体的攻击不会产生事件，溢出伤害最多记到 -10。
- 掷骰范围会读 `[rbx+0x1E0A]`（带符号的修正值，`movsx` 后取负）传进随机函数，
  即幸运/修正会挪动区间，所以「最大可能值」只是近似上限。

---

## 2. Part 1：伤害统计

### 2.1 数据模型

```
acc[slot][type]       队员累计（落盘）      slot 0..5 × type 0..13 = 84 个整数（13 类 + 纯粹）
accSummon[type]       召唤物累计（落盘）    14 个整数（可选再按主人拆：accSummonBy[slot][type]）
cur[slot][type]       本场战斗（内存，含 -1 = 召唤物、-2 = 未知/环境）
last[slot][type]      上一场战斗（内存）
meta                   本场开始 tick / 最后事件 tick / 最后区域 resref / schema 版本
```

- `type` 取 `(effect.m_dWFlags & 0xFFFF0000) >> 16`，再映射成 0..12 的序号。

  ⚠️ **2026-12-01 核对**：`DAMAGES.IDS` 里写的是**位值**，不是 0..12 序号 ——
  `ACID=1`、`COLD=2`、`ELECTRICITY=4`、`FIRE=8`、`PIERCING=16`、`POISON=32`、`MAGIC=64`、
  `MISSILE=128`、`SLASHING=256`、`MAGICFIRE=512`、`MAGICCOLD=1024`、`STUNNING=2048`，
  而 **`CRUSHING=0`**（本机 2.7.3.0 读表与 IESDP `bgee_damages` 一致）。

  所以右移之后拿到的是 `0/1/2/4/…/2048`，直接当数组下标会变成 2049 长的稀疏表，
  而且 0 同时像「破碎」和「没类型」。实现里固化一张 **14 项**映射表
  （`[0]=破碎`、`[1]=酸` … `[2048]=震慑`、`[0xFFFF]=纯粹`）。
  不要拿 `ni info` 的显示顺序当字段值（见 1.4）。

- **纯粹伤害**：`type = 0xFFFF`（16 位类型字段全 1，`m_dWFlags = 0xFFFF0000`），统计里单列 `pure` 一类。
  已知用「真实伤害」的 mod 都是这个值，我们**只认这一种**，不枚举别的组合写法。
  - **为什么不掉抗性**（2.7 反汇编确认）：引擎选类型抗性时是一条「精确比较 12 个单一类型位」的链
    （`0x10000`、`0x20000` … `0x8000000`），`0xFFFF0000` 一个都不等 → 跳过该类型的抗性。
    这不是专门的「纯粹伤害类型」，而是「不命中任何已知类型」的副作用。
  - 其它非单一类型的值（包括多位组合）在引擎里也会绕开那条链，但统计**不特殊处理**，
    仍按原规则归看（多类型取最低位），不单独建类别。
  - **不要写 `0xFFFFFFFF`**：低 16 位是模式，`0xFFFF` 不是 0/1/2/3，
    模式分派会直接跳过扣血（反汇编里 `cmp esi,1; jne` 落到出口），等于 0 伤害。
  - IESDP 另列了引擎的 `Soul Eater`（`0x10000000`，type 位 `0x1000`）与 `Disease`（`0x40000000`，type 位 `0x4000`），
    但 BG2EE 的 `DAMAGES.IDS` 没有这两项；它们同样不命中抗性链。我们暂不单列，遇到再说。
- 兵种/类型表在 Lua 里固化（14 个字符串常量），不要每帧查 tlk。
- 召唤物**单独成栏**，不并进队员：面板同时给「队员合计 / 召唤物合计 / 队伍总计」，
  这样法系靠宠物的build 和纯近战 build 都看得出来。要不要再按主人拆，见 2.3。
- 可选扩展：`accTaken[slot][type]`（承受伤害），代码同构。

### 2.2 口径（必须一开始定死，否则数字对不上）

| 情况 | 取法 |
|---|---|
| 伤害数值 | **HP 差**：入口取 `target.m_baseStats.m_hitPoints`，出口再取相减（EEex 自己的做法） |
| 抗性/免疫/减免 | 已包含在 HP 差里（是「实际打进去的血」） |
| 溢出（30 打 5 血目标） | 只记 5。若想记「理论输出」，另外用 1.4 的数值算，但别混进同一个字段 |
| 负伤害（`add word ptr [rbx+0x57C]`；抗性 >100% 时出现） | **按符号直接累加**：负值抵减该来源/该类型的总量，不单列「治疗」桶（玩家视角：对敌人打出负伤就是负输出） |
| 被 Stoneskin/Mirror Image/免疫挡掉 | 不进 ApplyEffect，记 0（符合直觉） |
| `Slay`/`Death`/直接设 HP | 无伤害数值，记不到（见 3.5 覆盖盲区） |

### 2.3 归属（用的是精灵，不是资源来源）

钩子直接给 `sourceSprite` / `targetSprite`（见 1.4 的「三种 source」），统计按精灵走：

- `EEex_Sprite_GetPortraitIndex(sprite)` → `0..5` = 队员槽位，`-1` = 非队员。
  反查用 `EEex_Sprite_GetInPortrait(slot)`（buffbot：`BfBotExe.lua:96`、`:2044`、`:2073`）。
- `target` 是队员时顺手记「承受」。
- **`sourceSprite` 可能为 nil**（环境伤害、陷阱、投射物落地时施法者已消失、
  脚本直接改 HP 的路径）→ 统计要有「环境/未知」一栏，别让 nil 进入表索引。
  需要时用 `effect.m_sourceId`（对象 ID）兜底反查；再查不到就归「未知」。

#### 召唤物：引擎本来就有主人字段，成本几乎为零

`CGameAIBase.m_lSummonedBy`（`+0x170`，`CAIObjectType`，24 字节；`EEex.md:23166`）
就是「被谁召唤」的记录。`+0x170` 是 2.6 的偏移，2.7 的偏移由 EEex 的 `LuaBindings.dll` 提供，
Lua 侧按字段名取、不写死偏移。EEex 自己就在用它——`eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Marshal.lua:33-40`：

```lua
EEex_AIBase_AddScriptingObjectUpdatedListener(function(aiBase, scriptingObject)
    if not aiBase:isSprite(true) then return end
    if scriptingObject == EEex_ScriptingObject.SUMMONED_BY then
        local summoner = EEex_GameObject_Get(aiBase.m_lSummonedBy.m_Instance)
        if EEex_GameObject_IsSprite(summoner, true) then
            EEex_GetUDAux(aiBase)["EEex_SummonerUUID"] = summoner:getUUID()
        end
    end
end)
```

照这个模式做，归属就是：

1. 事件里 `sourceSprite` 非队员 → 读 `sourceSprite.m_lSummonedBy.m_Instance`；
2. 非空就用 `EEex_GameObject_Get(...)` 取召唤者，`EEex_GameObject_IsSprite(x, true)` 校验；
3. 召唤者在队里（`GetPortraitIndex >= 0`）→ 记 `accSummon[type]`（并可选记 `accSummonBy[slot]`）；
4. 召唤者不在队里 / 取不到 → 记「敌方召唤物」，**不计入**玩家统计。

**性能**：每个事件最多 2~3 次字段读 + 1 次对象数组查找，量级与已有的
`GetPortraitIndex` 相同；而且只在「来源不是队员」时才走这条分支。
想再省一点就挂上面那个监听器，在召唤发生/换图时把 `sprite → ownerSlot` 缓存进一张表
（EEex 已经用 UDAux + UUID 做了同样的事，照着抄即可）。

**边界**：

- 只有被**召唤**的才算；`Charm`/`Dominate` 来的敌人 `m_lSummonedBy` 为空，会落到「非队员」，不计入。
- 魔宠（familiar）一般也带 summoner，会自然归到召唤物栏。
- 召唤者死亡/离队后 `EEex_GameObject_Get` 可能返回 nil → 归「召唤物(未知主人)」，不要崩。
- 存档：`m_lSummonedBy` 跨读档可能失效（EEex 就是为这个才存 UUID 再回调重连），
  所以**缓存要能在 `EEex_Sprite_AddLoadedListener` 里重建**，别只信内存里那张表。

### 2.4 持久化：**不要用 GlobalString**（32 字符上限）

`EEex.md:2279` 明确写了：`EEex_GameState_SetGlobalString` 的字符串**最长 32 字符**，超了截断。
6×13 个数字塞不进去。

推荐：**78 个全局整数变量**，命名 `gsdmg_<slot>_<type>`（如 `gsdmg_1_3`），
外加召唤物的 13 个 `gsdmg_sum_<type>`（若按主人拆再加 78 个 `gsdmg_sm<slot>_<type>`），
以及 `gsdmg_ver`（schema 版本，升级时据此清零/迁移）。理由：

- `EEex_GameState_SetGlobalInt/GetGlobalInt`（`EEex.md:2216`/`:2265`）是 GLOBAL 作用域，
  跟随存档（GAM）保存，退出游戏再进也在；
- 整数没有长度限制，读不到时 `GetGlobalInt` 返回 0，天然支持「老档没数据」；
- 不污染脚本命名空间（加前缀）；数据量 78 个整数，对存档体积/读写时间无感。

备选：`EEex_Sprite_AddMarshalHandlers`（`EEex_Sprite.lua:999`）把 13 个数字挂在每个队员精灵上，
更「原生」，但数据随精灵走、读档逻辑更绕。除非要做「角色导出带统计」，否则不必。

> 「上一场战斗」刻意**不落盘**：只放内存 Lua 表。读档后它应该为空——
> 因为读档等于换了一条时间线，保留反而诡异。

**阶段 1 落地（2026-12-03）**：按上面的方案实现，类型桶从 13 扩到 15（+`pure` / `other`），
所以是 **90 + 15 + 90 + 1 = 196 个全局整数**：

| 键 | 数量 | 内容 |
|---|---|---|
| `gsdmg_<slot>_<type>` | 6×15 = 90 | 队员累计（有符号） |
| `gsdmg_sum_<type>` | 15 | 召唤物合计 |
| `gsdmg_sm<slot>_<type>` | 6×15 = 90 | 召唤物按主人拆（面板可选展开） |
| `gsdmg_ver` | 1 | schema 版本（当前 `1`） |

- 只在事件里改内存，**每 5 s（150 tick）或战斗结束时落盘一次**，崩溃/中途存档最多丢 5 秒；
- 首次进入 / `gsdmg_ver` 不匹配 → 内存清零并重写版本；
- 时间倒退超过 2 s 或前进超过 4 h → 视为读档/新局，**先 flush 再重新读表**；
- `EEex_GameState_AddDestroyedListener`（回主菜单/退游戏）→ 清内存，下次事件重新从 GAM 读。

### 2.4.1 阶段 1 的对外接口

- `gsCombatStats_GetStats()`：返回 `acc / accSummon / accSummonBy / cur / curSummon / curSummonBy /
  last / lastSummon / lastSummonBy / meta / battle / types`（给面板用；**每次重新取，表会被换成新表**）。
- `gsCombatStats_Dump()`：往 EEex 控制台打一份累计 / 本场 / 上一场快照；默认绑 **F9**。

### 2.5 「一场战斗」的边界（这是 Part 1 唯一的真设计题）

引擎没有干净的「战斗中」标志，建议规则叠加（下表是最终采用值）：

1. **开场**：出现第一条「队员造成或承受」的伤害事件，且当前无进行中的战斗 → 开新战斗，
   `cur` 清零，记录 `battleStartTick`。
2. **结束**：连续 90 s（游戏时间，2700 ticks）没有新的队员相关伤害事件，
   **且**引擎的战斗计数/附近敌人数都为 0 → 判定结束，`last = cur`，`cur` 清零。
   若引擎说还在打，就继续续场；连续 5 min 没有有效伤害则无视信号强制结束。
3. **强制结束**：区域 resref 变化（换图）、读档 → 直接结束并丢弃。

时间用 `Infinity_GetGameTicks()`（30 ticks/s，**暂停时冻结**），不要用 wall clock——
否则暂停挂着不动也会「结束战斗」。

DPS = `总伤害 / max(1, (结束tick - 开始tick)/30)`；只统计有伤害的成员。

**阶段 1 实现（2026-12-03，2026-12-03 晚修正切场阈值）**：

- 超时 `BATTLE_GAP = 2700` ticks（90 s）、硬上限 `BATTLE_MAX_IDLE = 9000`（5 min）、
  落盘间隔 `150` ticks 都是 `M_GSCS.lua` 顶部常量；
- **切场要同时满足**：无队员相关伤害超过 90 s **且**引擎没有「还在打」的信号。信号读
  `CGameArea` 两个字段（读不到就按 0）：
  - `m_nBattleSongCounter`：`CombatCounter` 触发器读的那个计数（每次攻击刷新、逐渐递减）；
  - `m_nEnemyCountLast` / `m_nEnemyCountWork`：引擎给战斗音乐用的附近敌人数。
  任一个 > 0 就续场；连续 5 min 没有有效伤害则无视信号强制切场，避免有敌对 NPC 在场时永不结束。
- 区域用 `EEex_Area_GetVisible().m_resref:get()` 比较，换图立即 `endBattle(false)`（丢弃）；
- 超时结束是**惰性**的：EEex 没有每 tick 监听器，所以「上一场」会在下一条伤害事件
  （或按 F9 快照）时才正式切换；面板每次打开前也应先跑一次同样的超时检查；
- 读档识别用的是「游戏时间倒退 / 跳进 4 小时」这种启发式：能覆盖「读较早的档」「新游戏」
  「长时间休息」，但**读一份时间更晚的档（<4 h）识别不出来**，此时内存里的累计会短暂偏旧，
  下一次 flush 会把它写回 GAM。要彻底解决得找引擎的读档回调，暂列 TODO。
- ⚠️ `m_nBattleSongCounter` / `m_nEnemyCount*` 是**按 EEex 的结构转储命名读的，尚未游戏内验证**；
  如果字段名不对，`pcall` 会把它当 0（等于退回「只看 90 s」）。F9 快照会打印这两个值，
  下一轮实测就能确认。

> **上次为什么一场打成了两场**：旧阈值是 30 s（900 tick），而一回合里 buff / 走位 / 等 AI
> 超过 30 s 没有新伤害很常见；现在改成 90 s + 引擎信号 + 5 min 硬上限。

### 2.5.1 「每轮」怎么切：没有全局轮计数器，用 6 秒窗口

**引擎没有全局的「第 N 轮」**：攻击轮次是每个精灵自己的计时器（`Swing` 侧按各自攻击节奏推进），
效果持续时间也是每个 effect 自己的计时；IE 里「一轮」只是**6 秒游戏时间**这个约定
（IESDP：施法时间字段以「1/10 轮」为单位，10 = 一轮 = 6 秒）。

所以不要去找「轮计时器」——尤其**不要用 EEex 人物边栏那个计时条**：它跟角色的施法/动作进度绑定，
只有施法或使用能力时才走，空闲时停着，拿它切轮一定错位。

正确做法：`Infinity_GetGameTicks()`（`EEex.md:7541`，= `m_gameTime × TIMER_UPDATES_PER_SECOND`，
后者初始 30）→ **30 ticks/秒，1 轮 = 180 ticks**。暂停时游戏时间冻结，正好排除暂停。

推荐的「峰值 DPR」实现（O(1) 内存，够用）：

```
每秒一个桶：  bucket[slot][secIdx] += damage     secIdx = (tick - battleStartTick) / 30
6 秒滑窗：    peak[slot] = max( 最近 6 个桶之和 )
平均：        avg[slot]  = 本场总伤害 / 本场秒数
```

- 只要「最高值」就维护一个 6 格环形缓冲，每过 1 秒算一次 6 格之和；6 人 × 6 格，开销可忽略。
- 想同时画 DPS 曲线，就保留整场的每秒数组（30 分钟 = 1800 格 × 6 人，仍是很小的扁平数组）。
- 展示用「峰值 6 秒伤害」比「第 X 轮」更诚实：两个队员的轮次本来就不对齐。

口径注意：

- **AoE 会把 DPR 顶得很高**（一个火球命中 8 个敌人）。要么在 UI 上写明这是「总输出/6 秒」，
  要么另外做「单体 DPR」（需要按目标拆，工作量大，第一版不做）。
- 战斗不足 6 秒：报总量或按时长归一，并标注「不足一轮」，别和满 6 秒的峰值放一起比。
- 溢出伤害被 HP 封顶（最低 -10）会略压低估；这是引擎行为，不是统计漏记。
- 攻速变化（加速术）在 6 秒窗里自然体现，不需要额外处理。

### 2.6 UI

三个视图（同一面板内切换，或三个页签）：

1. **累计**（读落盘的 `acc` / `accSummon`）：队员 × 13 类，可排序；显示总量、占比、每人合计，
   底部单独一行「召唤物合计」（可展开成按主人拆）。
2. **上一场**（读 `last`）：同样的表 + 战斗时长 / DPS，同样带召唤物行。
3. **拦截**（Part 2 用，见 3.4）。

实现：`.menu` + `text lua`，`enabled` 里做 4~10 Hz 限频刷新（buffbot 的注释在
`BuffBot.menu:30-40`，限频实现 `BfBotExe.lua:2316-2330`）。打开方式：actionbar 旁按钮
（buffbot 的 companion menu 做法）或热键 `EEex_Key_AddPressedListener`（`EEex.md:2338`）。

**能不能「进战斗自动关闭面板」**：能，但**不建议当默认**。

- 能做的前提是把面板做成**模态菜单**（`Infinity_PushMenu('gsDMG')` 打开），
  关闭用 `Infinity_PopMenu('gsDMG')`（`EEex.md:9086` 支持按名字弹）。
  如果是 buffbot 那种常驻 companion menu，`enabled` 会一直每帧跑，Pop 掉等于把按钮也拆了。
- 收益很小：逐帧成本实测 26.7 µs/帧（0.08%），4 Hz 刷新后 1.5 µs/帧；
  而「战斗开始就关」恰恰掐掉了实时看 DPS 的时刻。
- 更好的替代：① 限频 + 缓存字符串；② **只在数据脏了才重建**（有新伤害事件才拼串）；
  ③ 战斗**结束**时自动弹出「上一场战斗」总结（正向自动化，不打断战斗）。
- 若仍要自动关闭（低配/省电），做成开关 `AUTO_CLOSE_ON_COMBAT`（默认关），
  触发点用钩子 #1 的第一条伤害事件（不是 `enabled` 轮询），并在关闭时置 `panelOpen=false`；
  注意别在玩家正翻页时硬弹，先判断面板是否可见。
- 关键：**面板关不关都不影响统计与削弱**——那是钩子 1/2 的事，与 UI 无关。

### 2.7 性能（实测数据）

- 事件路径：纯 Lua 侧「函数调用 + 两次表读写 + 累加」实测 **141 ns/事件**；
  过一层 `EEex_GenLuaCall` 估 1~3 µs。100 事件/秒 ≈ 0.1~0.3 ms/秒（~0.02% CPU）。
- 逐帧路径：60 行文本每帧重建实测 **26.7 µs/帧**（30 fps 预算 33 333 µs，占 0.08%）。
  改成 4 Hz 刷新后 ≈ 1.5 µs/帧。
- 硬约束：事件里**零分配**（不建表、不拼串、不 copy effect）；面板每行只做「查缓存 + 拼串」。
- 验证工具：EEex 自带 stutter detector（帧内 EEex Lua ≥ 400 µs 才提示，
  `EEex_StutterDetector.lua:69-90`），开 `EEex_StutterDetector_Load = true` 看每个函数的
  count/total/avg。

---

## 3. Part 2：超模伤害削弱

### 3.1 四条规则

| 规则 | 触发 | 动作 | 默认 |
|---|---|---|---|
| **R1 白名单** | `m_sourceRes` 命中白名单 | 完全跳过（不改） | 阳炎爆、剧情必杀等手工录入 |
| **R2 百分比归一** | `mode = type & 0xFFFF` 为 1/2/3 | 清模式位（`type & 0xFFFF0000`）；`m_effectAmount = f(数值)` | `f(x)=x`（15% → 15 点） |
| **R3 数值上限** | `raw = 数值 + 骰数×骰面 > cap`，且该事件「来自 effect」（见 3.2） | 先缩骰数，再夹数值 | `cap = min(200, 3×目标最大HP)` |
| **R4 观察模式** | 全局开关 | 只记录「本会削成什么」，不改 effect | 上线初期默认开 |

**R2 为什么要做**：百分比是绕过抗性的（1.5 表），也是「百分比超模」的根源；
归一成普通伤害后，抗性、豁免、难度全部重新生效——这才是有意义的削弱。

**R3 的两种上限要叠加**：单独 200 的绝对值会在 ToB/高难 mod 里误伤（合法单体法术 250+ 很常见）；
单独「3×最大 HP」又拦不住打 400 血 boss 的 1000 点单体。两个取小更稳。
注意 cap 只约束**入口的定义值**：引擎内部还会乘抗性与增伤（实测职业技能 +66%），
落地值可能超过 cap，别把它当最终伤害上限（见 1.7 第 3 条）。

实现要点：`raw` 用**入口**的上限估（`数值 + 骰数×骰面`，见 1.7——出口的数值已含掷骰），
不要试图复现引擎掷骰；
夹的时候先 `m_numDice = min(骰数, (cap-数值)/骰面)`，再 `m_effectAmount = min(数值, cap)`，
注意 `(cap-数值)` 可能为负，要夹到 0。

### 3.2 白名单，以及「基础武器伤害」怎么摘出去

白名单放 **2DA**（例如 `gsdmg_allow.2da`：一列 resref），安装时 `COPY`，其它 mod 可以 `APPEND`。
Lua 启动时读一次进哈希表，事件里只做 O(1) 查表。

> 阳炎爆的显示名 strref 是 `2664`（`ni tlk-search 阳炎` 实测），但**不要写死 SPL resref**：
> 不同版本/改版可能不同，安装时按已知 resref 或名称表填入 2DA。

**背刺不是一条独立的伤害效果**——它就是武器命中的那个数值（`CGameSprite::Damage` 算完写进
`m_effectAmount`），而且**永远是 mode 0**。所以：

- **R2（百分比归一）天然碰不到背刺**：模式不是 0 才是百分比，基础伤害永远是 0。
- 只有 **R3（数值上限）** 会误伤背刺，需要单独摘出去。

反汇编确认 `CGameSprite::Damage` 只写这几个字段：
`effectId(+0x10)`、`amount(+0x1C)`、`type(+0x20)`、source point(+0x80)、
`sourceId(+0x110)`、`targetId(+0x150)`，**不写** `m_sourceType`(+0x90) /
`m_sourceRes`(+0x94) / `m_sourceFlags`(+0x9C)。

> **2.7.3.0 复核**：`CGameSprite::Damage`（`0x140390230` 起）整段只有 `0x1403914D5`（`+0x10 = 0xC`）、
> `0x1403914E4`（`+0x20`）、`0x1403914EB`（`+0x1C`）、`0x140391500`（`+0x110`）、
> `0x140391506`（`+0x150`）这几处写 effect，没有 `+0x90/+0x94/+0x9C`。与 2.6 结论一致，
> 所以「基础武器伤害（含背刺）资源来源为空」这条判据两版通用。

也就是说基础武器伤害的**资源来源为空**——注意这不等于「没有施法者」：
`sourceSprite` 参数照样是攻击者，`m_sourceId` 也写了攻击者的对象 ID（见 1.4）。
这里只用「资源来源是否为空」来区分「effect 伤害」和「基础武器伤害」。

于是 R3 的判据：

| 判据 | 怎么处理 |
|---|---|
| `mode ~= 0` | 一定来自 effects（百分比）→ 该削 |
| `m_sourceRes ~= ""` 或 `m_sourceType ~= 0` | 来自 ITM/SPL 的 effect → 该削 |
| 两条都不满足 | 视为基础武器伤害（含背刺）→ **跳过 R3** |

**阶段 0 实测（2026-12-01，13 条样本）**：普通武器命中全部是 `srcType=0` + `srcRes=[]`（`fromEff=0`）；
法术（`srcType=1`，样本 `C4EF401`）与物品触发（`srcType=2`，样本 `C4EFJW3A`）都带 resref（`fromEff=1`）。
也就是说**基础武器伤害与 effect 伤害在当前样本里能干净分开**，本节判据成立。
剩下的风险是「某些 SPL 内嵌 effect 的 Parent Resource 为空」——这类样本还没收到；
若真出现，按原方案降级：**只对 `mode ~= 0` 套 R3**，或改成「按 SPL resref 黑名单」，都不会误伤背刺。

### 3.3 判定顺序（伪代码，仅供讨论）

```lua
-- -StartingCalculations
local t    = effect.m_dWFlags
local mode = EEex_BAnd(t, 0xFFFF)
local srcRes   = effect.m_sourceRes
local srcType  = effect.m_sourceType
local fromEffect = (srcRes ~= "") or (srcType ~= 0)

if not shouldFilter(targetSprite) then return end          -- 只对队员/玩家阵营
if allowList[srcRes] then return end                       -- R1
if dryRun then log(...); return end                        -- R4

if mode ~= 0 then                                          -- R2（背刺 mode 恒 0，不会进来）
    effect.m_dWFlags = EEex_BAnd(t, 0xFFFF0000)
    effect.m_effectAmount = flatFromPercent(effect.m_effectAmount)
end

if fromEffect then                                         -- 基础武器伤害（含背刺）跳过 R3
    local cap = math.min(absCap, hpFactor * targetMaxHP(targetSprite))
    local raw = effect.m_effectAmount + effect.m_numDice * effect.m_diceSize
    if raw > cap then clipTo(effect, cap); log(...) end
end
```

### 3.4 与 Part 1 的联动：拦截记录

同一个钩子里把「本应多少 / 实际改成多少 / 来源 resref / 类型 / 模式」记进环形缓冲
（最近 50~200 条，内存，不落盘），面板第三页展示。

这既是调参依据（哪些 mod 在触发），也是「削弱透明度」——玩家能看到不是你偷偷改了数值。

### 3.5 风险与覆盖盲区

1. **模式 1/2 不一定是攻击**：模式 1 有「把 HP 设成 1」的处决脚本，模式 2 可能出现
   `数值=100` 的「设为满血」。一刀切会把治疗改成伤害 → 必须白名单，或只对敌方/只对伤害方向。
2. **抗性落差**：百分比原本不吃抗性，归一后吃。15% 最大 HP 变 `15×(1-抗性)` 点，可能只有 4~5 点。
   如果觉得削过头，给 `f(x)` 加个系数（如 15% → 60 点），别直接改回百分比。
3. **覆盖盲区**（都不经过 ApplyEffect）：`Slay`/`Death`、等级吸取、石化/定身、
   脚本 `Kill()`、`SetCurrentHP` 类效果。这些要另做（另挂 hook 或白名单式检测），成本高。
4. **AoE 共享 effect**：多目标时可能是同一对象（`virtual_Copy` 的时机在 EEex 代码里可见），
   改写会影响所有目标——通常正是想要，但需要实测确认。
5. **`m_effectAmount` 是 int16 语义**（武器路径 `movsx eax, r12w`），平值别超 32767；负值=回血（抗性 >100% 时，统计按符号累加）。
6. **hook 会消耗**：改成 0 也仍是一次「命中」（血花/音效/打断可能照旧），不是「没打中」。
7. **与其它 mod 抢入口**：同样想用「自定义打断」的 mod 会撞车（CONCENTR.2DA 只有一个值）。
8. **版本脆**：闸门是私有内存字节、Lua 函数名写死在汇编里；EEex 升级要重新核对。

---

## 4. 实施顺序（建议按这个顺序落地）

| 阶段 | 内容 | 产出 |
|---|---|---|
| 0 | 只观察：接钩子、把每次伤害打成一行日志（`sourceType` / `sourceRes` / `mode` / raw / HP差） | 确认字段与口径，收集真实数据；**顺带确定 3.2 的「无来源」判据是否成立** |
| 1 | Part 1 统计本体：队员×15 类累计 + 召唤物 + 本场 + 上一场 + 落盘 | 统计可用（面板留到 1.5） |
| 2 | Part 2 **观察模式**：只记录「会削成什么」 | 用真实战斗校准阈值/白名单 |
| 3 | Part 2 真削：R1 白名单 + R2 归一 + R3 上限 | 平衡修正上线 |
| 4 | 拦截页 + 参数外置（2DA/ini） | 可维护性 |

先做 0 再定阈值：没有真实样本，200 这种数字一定会调。

**阶段 0 落地情况（2026-12-01）**：`gsCombatStats/lua/M_GSCS.lua` 已按 **A′** 接线
（包装两个钩子，先调原函数；运行期调 `EEex_Sprite_Hook_OnLoadConcentrationCheckMode` 开闸），
日志格式与开关见仓库 `README.md` 的「阶段 0：观察日志」；桩测在
`tests/stage0_smoke.lua`（Lua 5.2.4 与 LuaJIT 输出一致）。待进游戏收集样本，
重点确认 §3.2 的「法术 effect 的 `m_sourceRes`/`m_sourceType` 是否为空」。

**阶段 1 落地情况（2026-12-03）**：`M_GSCS.lua` 已含队员/召唤物分桶（15 类）、
战斗边界、`gsdmg_*` 落盘与读档重载、F9 快照；桩测 `tests/stage1_smoke.lua`
覆盖队员输出、召唤物归属、敌人打队员、超时切换、换图丢弃、读档重载、pure/other/组合归类，
双运行时 `ALL PASS`。**尚未做**：面板（阶段 1.5）、承受伤害列、读档回调的精确识别、
手动清空本场/进战斗自动清零的开关。

---

## 5. 进游戏必测清单

**Part 1**

1. 木桩对账：武器/背刺/双持副手/暴击，统计数字与战斗日志是否一致。
2. `DOT / 毒 / 陷阱 / 脚本 Damage()` 是否都统计到，归到哪一类。
3. **召唤物归属**：召一只宠物打木桩，确认 `m_lSummonedBy.m_Instance` 有值、
   `EEex_GameObject_Get` 能取到主人、伤害落在「召唤物」栏；再试召唤者死亡/离队、
   换图、读档后是否仍归对（缓存重建）；顺带确认普通 NPC 的该字段是 0 还是 -1。
4. `Charm`/`Dominate` 来的敌人应落「非队员、非召唤物」，不计入玩家统计。
5. 战斗边界：连续两场战斗，「上一场」是否正确切换；暂停 5 分钟不应结束战斗。
6. 换图/休息/读档：上一场是否清空；累计是否保留。
7. 存档：累计数字存→退游戏→读档是否还在；读**旧档**（没有这些变量）是否从 0 开始。

**Part 2**

8. 做一个 mode 3 的测试法术（15% 最大 HP），确认归一后是平值、且开始吃抗性。
9. **来源字段分离度**（决定 3.2 的判据）：同一轮日志里对比 5 类事件——
   ① 普通武器命中 ② 背刺 ③ 法术直伤（火球）④ 物品触发（毒/吸血/法杖）⑤ DOT 跳伤，
   记录各自的 `m_sourceType` / `m_sourceRes` / `mode`，确认 ①② 与 ③④ 能不能分开。
10. 阳炎爆（白名单）不被削；背刺不被削。
11. 目标血量为 5 时打 30：确认统计记 5、削弱按 raw 判定（不是按 final）。
12. 打断行为是否与原版等价（改 CHECK_MODE 之后）。

**通用**

13. 性能：`EEex_StutterDetector_Load = true`，6 人 + 满场召唤 AOE 压测，看 EEex 耗时。
14. 兼容：与其它用 concentration 的 mod 共存（谁先谁后）。
15. **跨版本一致性**：同一份 `M_*.lua` 在 2.6.6.0 与 2.7.3.0 上跑同一套木桩，各类型数字应一致。
16. **2.7 UI**：面板在 2.7 下打开/关闭正常，`t()` 与 `getUiString()` 两条路径都不报错。

---

## 6. 2.6 与 2.7 的差异速查

只列会影响写代码/写文档的；纯地址差异见 0.1.1。

| 差异 | 2.6.6.0 | 2.7.3.0 | 我们怎么办 |
|---|---|---|---|
| 引擎函数 VA | 见 1.3 | 全部平移（0.1.1） | 不写死，靠 EEex 标签与命名字段 |
| 伤害钩子点 | `0x1401AD03A` | `0x1401AD24A` / 出口 `0x1401AD391` | 只重定义 Lua 钩子函数名 |
| UI 字符串函数 | `t()` | `getUiString()` | EEex 互补贴别名，写哪个都行，别自己补 |
| 菜单 `SDL_Rect` 栈位置 | 一种 | 另一种 | EEex 动态取偏移；别自己算 UI 结构 |
| `CONCENTR.2DA` 的 `CHECK_MODE` | 0 | 0 | 同一套开关逻辑 |
| `DAMAGES.IDS` | 13 项、`CRUSHING=0` | 同左 | 做「位值→序号」映射表（见 2.1） |
| EFF v2.0 布局 | `0x1C/0x20/0x38/0x3C/0x5C/0x90/0x94/0x9C` | 同左 | 用 EEex 命名字段 |
| 存档全局整数 | GAM 保存 | 同左 | 无需分支 |

安装期也不按版本分组件：EEex 自己按 `Baldur.exe` 版本挑 `loader/v2.x/`，
TP2 只需要查「装了 EEex」（`M___EEex.lua` / `EEex_Sprite.lua`）。

---

## 附：证据索引

| 内容 | 位置 |
|---|---|
| 钩子安装（含闸门） | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Sprite_Patch.lua:411-492` |
| 钩子 Lua 入口与事件表 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Sprite.lua:1499-1527` |
| CHECK_MODE → Lua 函数名 | `EEex_Sprite.lua:1463` / `EEex_Sprite_Patch.lua:330-380` |
| GenLuaCall 每次按名取全局函数 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Assembly_x86-64.lua:1580-1590` |
| userdata 字段可写 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Assembly.lua:1331-1360` |
| `m_dWFlags` 就是 Parameter 2 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Opcode.lua:163` |
| EFF v2.0 字段偏移（0x1C/0x20/0x38/0x3C/0x5C/0x90/0x94） | `IESDP.md:94886-94940` |
| opcode #12 四种模式 | `IESDP.md:42272`（BG2 变体）；引擎实现见 1.5 |
| DAMAGES.IDS 13 类位值 | `IESDP.md:136798` 起 |
| 全局字符串 32 字符上限 | `EEex.md:2279`（`EEex_GameState_SetGlobalString`） |
| 全局整数（GLOBAL 作用域） | `EEex.md:2216` / `:2265` |
| CONCENTR.2DA 语义 | `IESDP.md:8045`（CHECK_MODE 0 = 任何伤害都打断） |
| 武器命中→ApplyEffect 链路 | 见 1.3；`Baldur.exe` 2.6.6.0 + `function_names.db` |
| 扣血 / 治疗指令 | `0x1401AD813 sub`、`0x1401AD69B add`（`m_baseStats.m_hitPoints`，`0x57C`） |
| 武器基础伤害不写 source 字段 | `CGameSprite::Damage`（`0x14038FBF0-0x140390F40`）全函数无 `+0x90/+0x94/+0x9C` 写入，见 3.2 |
| 召唤物主人字段 | `CGameAIBase.m_lSummonedBy` `+0x170`（`EEex.md:23166`） |
| 召唤物归属现成用法 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Marshal.lua:33-40`（`EEex_AIBase_AddScriptingObjectUpdatedListener` + `SUMMONED_BY`） |
| stutter 阈值 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_StutterDetector.lua:69-90` |
| UI 每帧回调先例 | `bg-eeex-buffbot/buffbot/BuffBot.menu:30-40`、`BfBotExe.lua:2316-2330` |
| 队员槽位判定先例 | `bg-eeex-buffbot/buffbot/BfBotExe.lua:96`、`:2044`、`:2073` |
| 阳炎爆显示名 strref | `ni tlk-search 阳炎` → `2664` |
| **2.7 函数地址** | `eeex-v1.3.1/EEex/loader/v2.7.3.0/bg2ee/function_names.db` + 本机 `Baldur.exe` 2.7.3.0，汇总见 0.1.1 |
| **2.7 钩子模式命中** | `3881F81000007407` @ `0x1401AD212`；`448964242041FF92E8000000` @ `0x1401AD37A`（`.text` 内各唯一） |
| **2.7 `t()`→`getUiString()` 兼容** | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Fix.lua:300-312` |
| **2.7 菜单 `SDL_Rect` 栈位置差异** | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Menu_Patch.lua:495` |
| **2.7 `DAMAGES.IDS`** | 本机 `ni info DAMAGES.IDS`（13 项，`CRUSHING=0`） |
| **2.7 `CONCENTR.2DA`** | 本机 `ni info CONCENTR.2DA` → `CHECK_MODE 0` |