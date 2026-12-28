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
| 按「谁」记账用什么字段 | **EEex UUID**（`sprite:getUUID()` → `u` + 后 8 位十六进制 tag）。槽位会错、`m_resref` 队员实测恒为 `CHARBASE`、名字 strref 队员恒为 `0xFFFFFFFF`，都不能用；见 2.3.1 |
| 能不能按伤害类型分 | 能。类型在 `Parameter 2`（EEex 字段名 `m_dWFlags`）高 16 位 |
| 承伤能不能按类型拆 | 能（`typeBits` 在同一条钩子里），但只做**物理 / 非物理**两桶省存档字段；另记**召唤物承伤总数**（归主人），见 2.2.1 |
| 治疗能不能统计 | **只能按「提供者」另做**：治疗是 opcode 17、EEex 没有钩子，要自装 `CGameEffectHeal::ApplyEffect`；每人 2 桶（给队伍/其他）+ 1 个被治疗总量，见 2.2.2 |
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

> ⚠️ **文件版本号不可靠**：工作区里有两份 `Baldur.exe`（`BG2EE/` 与 `BG2EE_2.7/`），
> 文件版本**都报 2.7.3.0**，但不是同一个构建（7,182,336 vs 7,202,696 字节）。
> 例如 `CGameEffectHeal::ApplyEffect` 分别在 `0x1401B4ED0` 与 `0x1401B50E0`。
> 自己装钩子时判断用哪组地址只能靠**字节签名**（见 2.2.2），不要读版本号。

| 项 | 2.6.6.0 | 2.7.3.0 | 对实现有影响吗 |
|---|---|---|---|
| EEex 的按版本 dll | `loader/v2.6.6.0` | `loader/v2.7.3.0` | 否，EEex 自己按 exe 版本选 |
| 两个伤害钩子的模式字节 | 有 | 有，`.text` 全段各唯一命中一处 | 否，按模式装钩子 |
| `CGameEffectDamage::ApplyEffect` 入口 | `0x1401ACF40` | `0x1401AD150` | 只影响读反汇编 |
| 入口钩子点（StartingCalculations） | `0x1401AD03A` | `0x1401AD24A` | 否 |
| 出口钩子点（OnDone） | `0x1401AD181` | `0x1401AD391` | 否 |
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
acc[member][type]     队员累计（落盘）      按身份键，不是槽位（见 2.3.1）× 15 类
accSummon[type]       召唤物累计（落盘）    15 个整数（可选再按主人拆：accSummonBy[member][type]）
accTaken[member][kind] 队员承伤（落盘）     kind = 1 物理 / 2 非物理（见 2.2.1）
accTakenSummon[member] 召唤物承伤（落盘）   单个总数，不分类型，记在主人名下（见 2.2.1）
accHeal[member][kind]  队员提供的治疗（落盘）kind = 1 给队伍 / 2 其他（见 2.2.2）
accHealRecv[member]    队员被治疗总量（落盘）
cur[member][type]     本场战斗（内存）
curTaken[member][kind] 本场承伤（内存）
curTakenSummon[member] 本场召唤物承伤（内存）
curHeal[member][kind]  本场提供的治疗（内存）
curHealRecv[member]    本场被治疗（内存）
last[member][type]    上一场战斗（内存）
lastTaken[member][kind] 上一场承伤（内存）
lastTakenSummon[member] 上一场召唤物承伤（内存）
lastHeal[member][kind] 上一场提供的治疗（内存）
lastHealRecv[member]   上一场被治疗（内存）
meta                   本场开始 tick / 最后事件 tick / 最后区域 resref / schema 版本
```

- `member` = **身份键**（由 EEex UUID 派生的短 tag，规则见 2.3.1），不是 `0..5` 的头像槽位。
- `type` 15 类 = `DAMAGES.IDS` 的 13 个位值 + `pure`（`0xFFFF0000`）+ `other`（未知值/未命中）。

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
- 承伤见 2.2.1：`accTaken[member][kind]` 两桶（物理 / 非物理）+ `accTakenSummon[member]`（召唤物总数）。

### 2.2 口径（必须一开始定死，否则数字对不上）

| 情况 | 取法 |
|---|---|
| 伤害数值 | **HP 差**：入口取 `target.m_baseStats.m_hitPoints`，出口再取相减（EEex 自己的做法） |
| 抗性/免疫/减免 | 已包含在 HP 差里（是「实际打进去的血」） |
| 溢出（30 打 5 血目标） | 只记 5。若想记「理论输出」，另外用 1.4 的数值算，但别混进同一个字段 |
| 负伤害（`add word ptr [rbx+0x57C]`；抗性 >100% 时出现） | **按符号直接累加**：负值抵减该来源/该类型的总量，不单列「治疗」桶（玩家视角：对敌人打出负伤就是负输出）。**opcode 17 的治疗是另一条链**，见 2.2.2 |
| 被 Stoneskin/Mirror Image/免疫挡掉 | 不进 ApplyEffect，记 0（符合直觉） |
| `Slay`/`Death`/直接设 HP | 无伤害数值，记不到（见 3.5 覆盖盲区） |

### 2.2.1 承伤：只分物理 / 非物理（省字段）

承伤不按 15 类拆，只记两个桶。理由：面板要回答的是「谁总被物理集火 / 谁抗法术差」，
输出 × 15 类再叠承伤 × 15 类，会让存档键和 UI 都膨胀一倍；细分留给以后按需展开。

| 桶 | DAMAGES.IDS 位 |
|---|---|
| **物理** `phys` | crushing `0`（位值就是 0，必须单独判）/ piercing `16` / missile `128` / slashing `256` |
| **非物理** `magic` | 其余全部：acid/cold/electricity/fire/poison/magic/magicfire/magiccold/stunning/pure(`0xFFFF`)/other |

规则：

- **混合类型**（同时含物理位与元素位）归**非物理** —— 宁可把物理部分算进非物理，也不把火伤算成物理。
  原版武器的元素附加通常是**独立的第二条 effect**，不会混在一条里，所以实际影响很小。
- 只记**队员为目标**且 `taken > 0`：负伤害（抗性 >100%，或个别 mod 用负 opcode 12 治疗）不进这个桶。
- 被 Stoneskin/Mirror Image/免疫吃掉的部分不进钩子，与输出口径一致（只算实际掉的血）。
- 没打中就没有 opcode 12 效果，自然不计，不需要额外判命中。
- **召唤物承伤**单独记一个**总数**（不分类型、不分物理/非物理），归到**主人**名下：
  `m_lSummonedBy` 解析出主人且主人在队才算；敌方召唤物、主人已离队都不计。
  只记 `taken > 0`，同样排除 Stoneskin 吸收与负伤害。理由：宠物是「资源」，玩家关心的是
  「我的宠物一共掉了多少血」，再按物理/法术拆没有决策价值；单个数还能让存档少 2 个键/人。

> 为什么不顺便记「治疗」：原版治疗走 opcode 17（`CGameEffectHeal::ApplyEffect`），
> 不经过伤害钩子。做法见 2.2.2。

### 2.2.2 治疗：按「提供者」记，每人 2 + 1 个桶

口径（2026-12-03 定）：面板要回答「每个队员提供了多少治疗」，**不是**「谁被治疗了多少」。
所以治疗以**提供者**为主键，每人三个数：

| 字段 | 含义 |
|---|---|
| `hl1` 给队伍 | 该队员（含其召唤物）对**在队队员**造成的有效治疗 |
| `hl2` 其他 | 同上，但受益者不是队员（召唤物、友军 NPC、误伤等） |
| `hlr` 被治疗 | 该队员**实际收到**的有效治疗（不论来源：自己喝药、友军 NPC、再生都算） |

规则：

- **有效治疗 = HP 实涨**：入口取目标 HP、出口再取相减。入口的 `m_effectAmount` 是定义值
  （还要掷骰、还支持按最大 HP 百分比），不能当治疗量。
- **过量治疗天然不计**（满血再奶只涨 0）。
- 召唤物提供的治疗**算主人的**（`m_lSummonedBy` 找 owner，按 owner 记进 `hl1`/`hl2`）。
- 提供者不是队员（敌人自愈、友军 NPC 治疗）：不记 `hl`，但受益者是队员时**照样记 `hlr`**。
- 可对账：`Σ hlr(队员) = Σ hl1 + 外部来源（自身药水/再生/友军）`。

**为什么必须自装钩子**：治疗是 opcode 17、走 `CGameEffectHeal::ApplyEffect`，EEex 没有对应钩子
（`InfinityLoader.db` 里连 `Heal` 字样都没有）。`EEex_Opcode_AddListsResolvedListener` 只给 `sprite`、
拿不到 effect —— 它能算出 `hlr`，但给不出提供者。

**自装钩子的已知条件（2.6.6.0 与 2.7.3.0 都已静态核对）**

| 项目 | 2.6.6.0 | 2.7.3.0 |
|---|---|---|
| 函数入口 | `0x1401B4ED0` | `0x1401B50E0` |
| 入口签名（16 字节） | `40 53 55 56 57 41 54 41 55 41 56 48 83 ec 50 48` | **完全相同** |
| 入口可挂窗口 | **5 字节**（`push rbx/rbp/rsi/rdi`；`push rbx` 带冗余 REX 前缀，占 2 字节） | 相同 |
| 出口挂点 | `0x1401B52B4`（10 字节 `mov dword ptr [rbp+0x114], 1`） | `0x1401B54C4`（同指令） |
| 出口签名 | `c7 85 14 01 00 00 01 00 00 00` | **完全相同** |
| 早退分支（HP≤0 且类型位不含 `0x10`） | `0x1401B4F53 jae 0x1401B52B4` | `0x1401B5163 jae 0x1401B54C4` |
| 最终 HP 写入（三分支汇合） | `0x1401B524B` | `0x1401B545B` |
| 栈 cookie 检查起点 | `0x1401B52C3` | `0x1401B54D3` |

- 两条路径都覆盖：三条加血分支（固定值 / 设为百分比 / 按百分比增加）先汇合到最终写入，再走到出口挂点；
  **提前跳过的分支也直接跳到同一个出口挂点**（见上表），所以「进过一次入口就一定会出一次口」，
  不会出现配对失败。
- 寄存器：入口 `rcx` = effect、`rdx` = target；出口 `rbp` = effect、`rsi` = target（两者全程未复用）。
- 出口之后才做栈 cookie 检查，桩里不能改 `rsp`；出口那一刻 `eax`/`rcx` 还没被赋值，桩里可随意用。
- **版本识别**：两个版本在各自地址上的入口/出口签名**一模一样**（编译产物一致），没法靠签名区分版本；
  做法是先试 2.7 地址（入口 16 字节 + 出口 10 字节都对上就用 2.7），否则再试 2.6。
  实测过：拿错版本的地址去读，两处都是无关代码，第一组字节就不匹配，直接放弃安装。
- 工具链：`EEex_DefineAssemblyLabel` / `EEex_HookAfterRestoreWithLabels` / `EEex_GenLuaCall`；
  字节校验用 `EEex_ReadU8` 自己比 —— **不要用 `EEex_HookAttemptProfile`**，它比对完会装 profiler trace 桩。

风险：要写 x86-64 桩（补回序言、搬参、shadow space、看门狗白名单），两版本各验一次；
写错是进程级崩溃。**没有这条钩子就做不了「提供的治疗」**，只能退回 `hlr`。

> **运行时注意**：`BG2EE_2.7/` 这份安装勾选了 EEex 的「实验性-使用 LuaJIT」组件
> （`WeiDU.log` 里的 `#1 #8`），引擎会按 Lua 5.1 语义解析我们的脚本。
> 所以治疗钩子的 Lua 也必须保持 5.1/5.2 双兼容（不用 `goto`、整除、位运算、`table.unpack`），
> 桩测要在 `lua52` 与 `scripts/luajit-host` 两个宿主下各跑一遍。

**存储**（加法键，不改 schema）：

```
gsdmg_hl<slot>_1    给队伍
gsdmg_hl<slot>_2    其他
gsdmg_hlr<slot>     被治疗
```

每人 3 个键，6 人 18 个。

**待进游戏确认（2026-12-04 已用 0.8.0 的入口钩子实测一部分）**：

1. ~~药水/再生（opcode 98）是否也进 `CGameEffectHeal::ApplyEffect`~~ → **会**。日志里有一批
   `srcId=-1 srcType=0 srcRes=[] amtIn=1` 的行，满血时也在反复触发（`hp=145` 连续三条），
   这是没有来源的周期性自愈（再生类），不是法术；没有 `srcId` 就归不到提供者，只能算「被治疗」。
2. ~~群体治疗是否每个目标各一条 opcode 17~~ → **是**。一次 `C4EF004`（`amtIn=60`）连着 4 条
   （dstSlot 0/1/2/3），一次 `SPPR514`（Mass Cure，`amtIn=20`）同样 4 条。按 effect 累加即可。
3. `m_sourceId` 在施法者还在场时能解析（实测 `135727126` / `135858200`，`srcType=1` = 法术）；
   施法者已死/离场的情况还没测到，解析失败只会退化成「只记被治疗」。
4. `m_sourceType`：法术 = 1；`srcId=-1` 的自愈是 0。药水/物品（可能是 2）**还没有样本**。

**待进游戏确认**（原清单，保留备查）：

1. 药水/再生（opcode 98）是否也进 `CGameEffectHeal::ApplyEffect` —— 会的话 `hl1`/`hlr` 都含自愈，
   要决定是否提供「只算他人治疗」的开关；
2. 群体治疗是否每个目标各一条 opcode 17（是的话按 effect 累加即可，不需要特殊处理）；
3. 施法者已死/已离场时 `m_sourceId` 是否还解析得出来（解析不出 → 只记 `hlr`）；
4. `m_sourceType` 对药水/物品/天生能力的取值，决定要不要把「药水自愈」从 `hl1` 里剥出来。

**落地情况（2026-12-03 起草，2026-12-04 按 StickLuaFunctions 的写法重做）**

- 入口取 **函数第 1 条指令**（5 字节 `push rbx/rbp/rsi/rdi`，2.7 `0x1401B50E0`、
  2.6 `0x1401B4ED0`）：反汇编确认 `rcx` = this（effect）、`rdx` = 目标 sprite，
  第 5 字节之后正好是 `push r12`，是干净的指令边界；此处 `rsp ≡ 8 (mod 16)`，桩里要 `#STACK_MOD(8)`。
- 出口取 `mov dword ptr [rbp+0x114], 1`（10 字节，2.7 `0x1401B54C4` / 2.6 `0x1401B52B4`，
  三条加血分支与早退都汇到这里）：`rbp` = effect、`rsi` = 目标；此处函数已 `sub rsp,0x50`，
  栈已 16 字节对齐，**不要**再加 `#STACK_MOD`。
- 用官方封装 **`EEex_HookAfterRestoreWithLabels(addr, 0, N, N, {}, asm)`**（它自己存原字节、
  拼回跳、管对齐）。早期「它在我们地址上 fastfail」的判断是误判，真因见下一节。
- **必须** `EEex_DisableCodeProtection()` / `EEex_EnableCodeProtection()` 成对包住每次打补丁
  （EEex 的每个 `*_Patch.lua`、第三方 `StickLuaFunctions` 的 `M_Stick.lua` 都是这个写法）。
- 桩内偏移一律用 `#MAKE_SHADOW_SPACE` / `#SHADOW_SPACE_BOTTOM(-k)` 宏算，**不要写死 `[rsp+数字]`**：
  `GenLuaCall` 自己的参数槽（`luaCallArgsTop + i*8`）和手写的保存槽在同一块 shadow space 里，
  2 个参数时参数槽落在 +64/+72，手写的「保存 rcx/rdx」若也放这两个位置，恢复时会**互相覆盖（rcx/rdx 交换）**。
  现在入口给 80 字节、保存槽在 +88/+96/+104，明确避开。
- 版本识别分两层：**先用 EEex 自己的 label 当指纹**（做法借鉴 `StickLuaFunctions` 的
  `EEex_Label("Hook-CAIGroup::IsPartyLeader()-Override")` 比对），我们用的是本来就依赖的
  `Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations`：
  2.6.6.0 = `0x1401AD03A`、2.7.3.0 = `0x1401AD24A`（用 `InfinityLoader.db` 的 pattern + `ADD`
  在两个 exe 上算出来核对过）。认不出来再退回「入口 5 字节 + 出口 10 字节」的签名挨个试；
  **两条路最后都要过签名校验**，所以指纹认错也打不到错地址。
  指纹在 `install()` 里就跑（伤害钩子接管时），日志打
  `版本指纹：2.7（入口=1401AD24A 出口=1401AD391）`；两个伤害钩子 label 都读出来，
  能顺带确认 EEex 的 pattern 表确实按当前 exe 解析（2.6 的出口是 `0x1401AD181`）。
- Lua 侧：`gsCombatStats_HealStart(effect, target)` 记目标起始 HP、`m_id` 与
  `m_sourceId / m_sourceType / m_sourceRes / m_effectAmount`；`gsCombatStats_HealDone(target)`
  读 HP 差、打 `HL` 日志，`HEAL_ACCOUNT` 打开时才入账。
- **口径（2026-12-04 定）**：`srcId <= 0` 的治疗是**无来源**的再生类周期自愈（实测 `srcType=0 / srcRes=[] /
  amtIn=1`，每秒一条，满血也触发），既不算「谁提供的治疗」，也不算「被谁治疗」，只写日志并计入
  `healCounters.self`（F9 首行的 `self=`）。否则「受到」会被每秒 +1 的再生噪声长期拉偏，
  而且永远和「提供者合计」对不上。施法者存在但解析不到队员（敌人给队员加血）仍记「受到」。
- **只认 HP 差，不认 `amtIn`**：`amtIn` 是定义值，甚至不是数值——`SPPR607`（痊愈术）填 `100` 表示
  **100%**（目标上限 145 → 加 145），也可能是 `xdy` 这种随机量，从 `amtIn` 根本推不出来。
  实测 `SPPR607` `amtIn=100`、`healed=145`；群疗 `amtIn=20` 也可能只回 0（目标满血）。
- **出口读数要夹到上限**：痊愈术是把「上限 100%」直接加上去，128 会先变成 273，引擎**下一 tick** 才夹回
  145 —— 出口那一刻读到的是瞬时值，不夹的话这次会多记 128。做法：入口记 `maxHp`（优先
  `m_derivedStats.m_nMaxHitPoints`，即 `CDerivedStatsTemplate` +0x4、含体质/装备加成；取不到退回
  `m_baseStats.m_maxHitPointsBase`），出口 `hpNow = min(hpNow, maxHp)`；两个都读不到（=0）就不夹。

**2026-12-04 启动崩溃与处置**

- 现象：装 0.7.0（启动时自动装钩子）后启动即崩；WER 记录
  `Baldur.exe 2.7.3.0 / 0xC0000409 / 0x4F7B14`。
- 静态核对：`0x1404F77A0` 是 `__security_check_cookie`，`0x4F7B14` 是它内部的 `int 29h`
  （fastfail code 2 = **栈 cookie 校验失败**），不是空指针；同时按 PE 解析 `Baldur.exe`，
  2.7.3.0 的入口 5 字节与出口 10 字节**与文档完全一致**，所以不是挂错地址。
- 0.7.1～0.7.7 的排查路径（留档，别再走一遍）：
  1. `HEAL_HOOK` 默认关、改 F10 手动装、逐步写日志 → 崩在「装入口」；
  2. 换 `EEex_JITNear` + `EEex_JITAt` 自己拼桩 → 崩在「patch 出口」；
  3. 改回函数第 1 条指令 → 崩在「patch 入口」；
  4. 拿 `.text` 里一段永不执行的 `0xCC` 填充（`0x140020C30`，无 `.pdata` 覆盖）当死区，
     只写一个 `jmp` → **同样崩**。
  这四步说明：既不是钩点、也不是 `.pdata`、也不是桩里的汇编内容——**`EEex_JITAt` 根本写不进 `.text`**。
- **2026-12-04 晚找到真因（对照 `StickLuaFunctions_v0.11.0-Alpha`）**：EEex 自己的每个
  `*_Patch.lua` 和第三方 `M_Stick.lua` 在打补丁前都会调 **`EEex_DisableCodeProtection()`**，
  打完再 `EEex_EnableCodeProtection()`。这是 InfinityLoader 提供的 Lua 绑定（在
  `loader/InfinityLoaderDLL.dll` 的绑定表里能查到 `DisableCodeProtection` / `EnableCodeProtection` /
  `SetSegmentProtection`，还有 `setSegmentProtection()` 的报错串与 `[protected] %s` 日志），
  也就是**加载器会把代码段设成受保护状态**。我们前面 0.7.0～0.7.7 一次都没关过它——
  和「写任何 `.text` 地址都崩」的现象正好对上。`EEex.md` 的 API 附录里没有这两个函数，所以当初没查到。
- 0.8.0 的处置：① 每次 `JITAt` / `HookAfterRestoreWithLabels` 都用 `DisableCodeProtection` 包住；
  ② 保留死区探针（`gscs.HEAL_PROBE`）先验证一次写入，成功后回读 8 字节并写日志；
  ③ 装钩子依旧放在菜单载入回调里（与 EEex 自己的补丁同阶段），并保留
  `gsCombatStats_off.txt` 应急开关。
- **0.9.1 修掉探针地址写死**（2026-12-04）：原先把死区写死成 `0x140020C30`，但它在 **2.6 构建上是真实指令**
  （`48 83 7c 0a 48 00 …`，2.7 构建才是 16 个 `CC`），而探针又在版本识别之前执行 —— 在 2.6 上会往活代码里写 `jmp`。
  现在：死区**按版本登记**（2.7 `0x140020C30` / 2.6 `0x140020C10`，都是该构建里第一段 16 字节 `CC` 对齐填充），
  写之前**逐字节确认 16 个全是 `0xCC`**，不满足就只打一行「跳过探针」继续装钩子；探针失败也不再中止安装（它只是诊断）。
  另外版本识别改成「EEex label 指纹优先、签名兜底」，见上一条。

**从 `StickLuaFunctions`（`M_Stick.lua`）借的三样东西**（2026-12-04 对照后采纳）：

| 做法 | 他们的写法 | 我们的用法 |
|---|---|---|
| label 指纹认版本 | `EEex_Label("Hook-CAIGroup::IsPartyLeader()-Override")` = `0x14011ABFA`(2.6) / `0x14011AC1A`(2.7) | 用我们本来就依赖的 `Hook-CGameEffectDamage::…-StartingCalculations`（`0x1401AD03A` / `0x1401AD24A`），少依赖一个无关 label |
| 双版本地址表 | `st_EngineAddress27[address26] = address27`，`ST_RegisterEngineAddress` 冲突时 `error` | 按版本分成两张完整地址表（entry/exit/probe），每条都过字节签名；不做「2.6 为键」的间接映射 |
| 代码保护包裹 | 整个文件只在开头 `DisableCodeProtection()`、结尾 `EnableCodeProtection()`，中间注册全部钩子 | **逐次**包住每个 patch，日志能精确指到「入口 / 出口 / 死区」哪一步失败 |

**没有采纳**：他们在不认识的版本上直接 `error()`，会让整个 `M_*.lua` 加载失败（连累同文件其它功能）；
我们选择「打日志 + 关掉治疗统计」，伤害统计和其它逻辑照常跑。
- **0.8.0 实测（2026-12-04 晚）**：启动不再崩，日志依次走通
  `代码保护开关 API=true → JIT 自检 ok @0x143556078 → 死区写入 ok：E9 44 54 53 03 CC CC CC →
  装入口 BG2EE 2.7.3.0 @0x1401B50E0 → 入口 ok → 治疗钩子已安装，出口=false`，
  随后正常打出 `HL-IN` 行 —— **根因确认就是缺 `DisableCodeProtection`**。
  死区回读的 `E9 rel32` 只有 5 字节（后面是 `CC`），证实 `EEex` 的 `jmp short` 实际是 5 字节 `E9`，
  回跳点按 `addr+5` 成立。
- **0.8.1**：反汇编确认整个函数 `0x1401B50E0–0x1401B54EE` **只有一个 `ret`**、所有分支都汇到
  `0x1401B54C4`，所以入口/出口严格 1:1，可以安全开出口钩子（`HEAL_EXIT_HOOK = true`）；
  另外入口记下目标的 `m_id`，出口再核对一次，不一致就丢弃并计数（防嵌套调用把 LIFO 栈搞乱）。
- **备选方案**（若出口钩子出问题）：用 `EEex_Opcode_AddDeferredListsResolvedListener` 逐 tick 采样队员 HP，
  HP 上涨即算「被治疗」，但**拿不到提供者**（没有 `srcId`），只能做「被治疗总量」。
- **崩溃日志**：EEex 本身不写文件（`EEex_FunctionLog` 只是 `print`，`EEex.ini` 无日志项），但
  ① 游戏 Lua 有 `io`（同工作区的 BuffBot 在游戏内用 `io.open` / `os.date`），`M_GSCS.lua` 用它把
  启动 / 安装步骤 / 每条 `HL` 追加到游戏根目录的 `gsCombatStats.log`，**每行 flush + close**（超过 `gscs.LOG_MAX`
  （默认 10 MB）时轮转为 `gsCombatStats.log.old`，只留一份）；
  ② 另外 `EEex/loader/InfinityLoader.ini` 里有个 `LogFile=`（默认空），填上文件名就能把**整个控制台
  输出**镜像到文件，进程崩了也留得住——比改 Lua 更省事。

### 2.3 归属（用的是精灵，不是资源来源）

钩子直接给 `sourceSprite` / `targetSprite`（见 1.4 的「三种 source」），统计按精灵走：

- `EEex_Sprite_GetPortraitIndex(sprite)` → `0..5` = 队员槽位，`-1` = 非队员。
  **只用来判「是不是队员」，不要拿它当记账的键**（换位/离队会错，见 2.3.1）。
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
3. 召唤者在队里（`GetPortraitIndex >= 0`）→ 记 `accSummon[type]`（并可选记 `accSummonBy[member]`）；
4. 召唤者不在队里 / 取不到 → 记「敌方召唤物」，**不计入**玩家统计。

**性能**：每个事件最多 2~3 次字段读 + 1 次对象数组查找，量级与已有的
`GetPortraitIndex` 相同；而且只在「来源不是队员」时才走这条分支。
想再省一点就挂上面那个监听器，在召唤发生/换图时把 `sprite → ownerTag`（主人的身份键，见 2.3.1）缓存进一张表
（EEex 已经用 UDAux + UUID 做了同样的事，照着抄即可）。

**边界**：

- 只有被**召唤**的才算；`Charm`/`Dominate` 来的敌人 `m_lSummonedBy` 为空，会落到「非队员」，不计入。
- 魔宠（familiar）一般也带 summoner，会自然归到召唤物栏。
- 召唤者死亡/离队后 `EEex_GameObject_Get` 可能返回 nil → 归「召唤物(未知主人)」，不要崩。
- 存档：`m_lSummonedBy` 跨读档可能失效（EEex 就是为这个才存 UUID 再回调重连），
  所以**缓存要能在 `EEex_Sprite_AddLoadedListener` 里重建**，别只信内存里那张表。

### 2.3.1 身份：按 EEex UUID 记账（不再按头像槽位 / resref）

**曾经的问题（schema 1，2026-12-03 之前）**：`slotOf()` 用 `EEex_Sprite_GetPortraitIndex`，
落盘键是 `gsdmg_<slot>_<type>`。它记录的是「第几个头像位」，不是「谁」：

| 操作 | 后果 |
|---|---|
| 拖拽调换头像顺序 | 两人的累计值**互换**，之后继续往错的行累加 |
| 中间某人离队 | 他后面的人整体左移一格，**全员错位** |
| 重新招回 | 落到末尾，接上「末尾那个人」的数字 |

这是**持久化污染**：写进 GAM 后读档也修不回来，所以必须按身份记账。
**2026-12-03 已改成按 UUID 记账（schema 3）并落地**，见本节末尾「实现形态」。

**为什么不能用「名字」**

- `EEex_Sprite_GetNameRef` 的实现（`EEex_Sprite.lua:582`）说明：队员的
  `m_baseStats.m_name` 是 `0xFFFFFFFF`，引擎用 `-characterIndex - 2` 的负 strref 兜底
  —— 那是**位置相关**的，等于又回到槽位。
- 显示名用 `EEex_Sprite_GetName(sprite)`（`sprite.m_sName.m_pchData:get()`，`EEex_Sprite.lua:577`；
  `EEex_Debug.lua:95` 就是拿它拼 `名字 (resref)`）。字符串只适合展示：重名会撞、随语言变。
- `m_id` 是对象实例 id，精灵重建（离队重招、换图重生成）就变，只能当会话内缓存键。
- 死亡变量（CRE `Death Variable`）语义上最像身份证，但运行期读取路径未确认
  （`CGameSprite.m_specificScriptName` 疑似不是它），先不用。

**候选对比**

| 候选 | 换位/离队稳定 | 唯一性 | 结论 |
|---|---|---|---|
| 头像槽位 `GetPortraitIndex` | ❌ | ✅ | 只判「是不是队员」 |
| `m_baseStats.m_name` | ❌ 队员恒为 `0xFFFFFFFF` | — | 不可用 |
| 名字字符串 `m_sName` | ✅ 跟 CRE 走 | 中（重名撞） | 仅显示 |
| `m_id` | ❌ 重建即变 | ✅ | 仅会话内缓存 |
| `m_resref` | ❌ **队员实测恒为 `CHARBASE`** | 无 | 不可用作主键 |
| **`sprite:getUUID()`** | ✅ 随精灵 marshalled 进存档（EEex 靠它跨读档重连召唤物） | ✅ | **主键** |

**2026-12-03 游戏内实测（推翻了原方案）**：4 个队员（含主角）按 F9 打出来的
`resref` **全是 `CHARBASE`**（`tag=charbase` + 后来者 `charba_1/2/3` 后缀），
也就是说队员精灵是从 GAM 记录 + `CHARBASE` 模板重建的，`m_resref` 区分不了人 ——
按 resref 记账等于又退回「按头像位」，换位照样串行。同一份日志里 `uuid` 是
`0x17 / 0x19 / 0x1A / 0x1B`，各不相同。

**采用：EEex UUID**

`sprite:getUUID()`（`EEex_Sprite_GetUUID`，`EEex_Sprite.lua:240`；C 侧 `EEex.GetSpriteFromUUID`）：

- EEex 自己分配（全局计数 `EEEX_NEXTUUID`，随 GLOBAL 变量读回），**随精灵 marshalled 进存档** ——
  `EEex_Marshal.lua` 正是靠召唤者 UUID 在跨读档后重连召唤物，所以读档后不变；
- 换头像位、换图、临时离队/招回都是同一个精灵数据，UUID 跟着走（离队重招是否保持**仍待实测**，
  若变了也只是该成员的累计从 0 重新开始，不会串到别人头上）；
- EEex 在 `CharacterExport` / 克隆时会把 UUID 剥掉（`EEex::bStripUUID`），
  所以导出/导入的角色会拿新 UUID，符合「新角色重新计数」的直觉；
- 键名安全：`u` + 至多 8 位十六进制，`gsdmg_sm_u00000017_13` 只有 23 字符（上限 32）。

**tag 规则（落盘键里的 `member` 段）**

```
uuid 可用 → tag = "u" .. uuid 十六进制的后 8 位（小写）
uuid 取不到 → resref 非空且不是 CHARBASE → tag = 小写、非 [a-z0-9_] 换 _、最多 8 字符
再取不到 → tag = "x<slot>"（并打警告）
两个在队成员 tag 相同（无 UUID 的克隆）→ 后来者加 "_<slot>" 后缀，打一行警告
```

**怎么枚举队伍**

- 人数：`EEex_Sprite_GetNumCharacters()`（= `m_nCharacters`，`EEex_Sprite.lua:183`）；
- 第 i 位：`EEex_Sprite_GetInPortrait(i)`（= `m_charactersPortrait[i]` → `EEex_GameObject_Get`，
  `EEex_Sprite.lua:195`），空位返回 `nil`；
- 展示顺序就用 `i = 0..n-1`，天然和左侧头像一致。

**实现形态（2026-12-03，schema 3）**

- 内存表按 tag 索引：`acc[tag] / accSummonBy[tag] / accTaken[tag]`，本场 / 上一场同理；
  全局只有 `accSummon`（召唤物合计）还是单行；
- `ensureTag(tag)` 在「首次见到该 tag」时一次性读齐 32 个键（15 累计 + 15 召唤物按主人 + 2 承伤），
  之后内存为准，避免回队时重复叠加；
- 脏集合 `dirtyTags`（tag → true）+ `sumDirty`（召唤物合计），只写变化的 tag；
- **队伍扫描** `refreshTeam()`：每 5 s（和落盘同频）以及 F9 时跑一次，按头像序取 6 个
  `GetInPortrait`，算 `baseTag` 并处理同名后缀；与上一轮 `teamTags` 比对，
  **离队的人当场 flush**（最多丢 0 秒），键留在 GAM 里等回队；
- 事件路径用 `tagForSlot(slot, sprite)`：先信 `slotInfo[slot]` 的缓存，
  只有 UUID / resref 派生的 base 与缓存不一致（换人 / 精灵重建）才重扫；
- schema 升到 **3**：schema 1（槽位键）与 2（resref 键）都直接弃用 ——
  读到 `gsdmg_ver ~= 3` 时内存清零并写回 `3`。

**F9 自检**：`gsCombatStats_Dump()` 会按头像序打印队伍身份，并在每段里按 tag 出行：

```
[gscs] === 队伍身份 人数=2（pidx 头像序 / cidx 队伍序会变；记账按 tag = EEex UUID）===
[gscs] pidx=0 cidx=0 resref=[CHARBASE] tag=u00000017 name=[jedi] uuid=0x...17
[gscs] slot0 tag=u00000017: fire=123
```

进游戏要核对的是：① 拖头像后 `tag/uuid` 不变、`pidx/cidx` 变；② 存盘→读档后 `uuid` 仍相同
（这是 UUID 当主键的前提）；③ 踢人再招回 `tag` 是否相同（不同则累计从 0 起算，可接受）。

### 2.4 持久化：**不要用 GlobalString**（32 字符上限）

`EEex.md:2279` 明确写了：`EEex_GameState_SetGlobalString` 的字符串**最长 32 字符**，超了截断。
6×13 个数字塞不进去。

推荐：**按身份键的全局整数**，命名 `gsdmg_<tag>_<type>`（如 `gsdmg_jaheira_13`），
外加召唤物合计 `gsdmg_sum_<type>`（按主人拆再加 `gsdmg_sm_<tag>_<type>`），
以及 `gsdmg_ver`（schema 版本，升级时据此清零/迁移）。`tag` 规则见 2.3.1。理由：

- `EEex_GameState_SetGlobalInt/GetGlobalInt`（`EEex.md:2216`/`:2265`）是 GLOBAL 作用域，
  跟随存档（GAM）保存，退出游戏再进也在；
- 整数没有长度限制，读不到时 `GetGlobalInt` 返回 0，天然支持「老档没数据」；
- 不污染脚本命名空间（加前缀）；数据量约 270 个整数（6 人满编 = 6×41 + 全队键 + 版本 + 时间轴比例；
  2026-12-09 按 GAM 解析实测某个存档正好 267 个 `gsdmg_*` 键），对存档体积/读写时间无感。

备选：`EEex_Sprite_AddMarshalHandlers`（`EEex_Sprite.lua:999`）把 13 个数字挂在每个队员精灵上，
更「原生」，但数据随精灵走、读档逻辑更绕。除非要做「角色导出带统计」，否则不必。

> 「上一场战斗」刻意**不落盘**：只放内存 Lua 表。读档后它应该为空——
> 因为读档等于换了一条时间线，保留反而诡异。

**阶段 1 落地（2026-12-03，schema 3；0.19.0 / schema 4 续加）**：类型桶 15，每个在队队员最多写 41 个整数：

| 键 | 数量 | 内容 |
|---|---|---|
| `gsdmg_<tag>_<type>` | 15 / 队员 | 队员累计（有符号） |
| `gsdmg_sm_<tag>_<type>` | 15 / 队员 | 召唤物按主人拆（面板可选展开） |
| `gsdmg_tk<tag>_<kind>` | 2 / 队员 | 承伤（`1` 物理 / `2` 非物理，见 2.2.1） |
| `gsdmg_tks<tag>` | 1 / 队员 | 召唤物承伤总数（不分类型，见 2.2.1） |
| `gsdmg_hl<tag>_<kind>` | 2 / 队员 | 提供的治疗（`1` 给队伍 / `2` 其他，见 2.2.2） |
| `gsdmg_hlr<tag>` | 1 / 队员 | 被治疗总量（见 2.2.2） |
| `gsdmg_sum_<type>` | 15 | 召唤物合计 |
| `gsdmg_ms/mt/mg/gt<tag>` | 4 / 队员 | 最高单次：单体值 / 单体主类型 / 群体值 / 群体主类型（见 2.6 的「最高单次」） |
| `gsdmg_ms/mt/mg/gt` | 4 | 全队最高单次（同一套四个值） |
| `gsdmg_pk<tag>` / `gsdmg_pk` | 1 / 队员 + 1 | 历史最高 DPR（schema 4 起） |
| `gsdmg_tps` | 1 | 上次采用的时间轴比例（ticks/秒，0.26.0 起；ini 读不到时用它起步） |
| `gsdmg_ver` | 1 | schema 版本（当前 `4`；3→4 只加了最高 DPR 两个键，4→0.19.0 没动 schema） |

- 承伤/治疗的键都是**加法键**：老档没有这些键时 `GetGlobalInt` 返回 0，已有累计不受影响。
- 只写**当前在队**的队员；离队者的键原地保留（回队继续累加），不主动删、不建花名册；
- 键名不绑队伍规模：现在是「每人 41 个 + 全队键（召唤物合计 15、最高单次 4、最高 DPR 1）+ 版本 1 +
  时间轴比例 1」，按需增长；
- 只在事件里改内存，**每 5 s（`FLUSH_INTERVAL = 5 × TICKS_PER_SEC`，30 fps 下 4500 tick）或战斗结束时
  落盘一次**，崩溃/中途存档最多丢 5 秒；
- 落盘只写「会话内」、只写「变过的键」（0.90.3）：`safeSetInt` 先判 `meta.loaded`（主菜单装钩子、
  会话销毁后的迟到 flush 都不碰 GAM，`gsdmg_tps` 也只记账、等第一次 flush 才落）；`gsCombatStats_PutChanged`
  做差量写，战斗中一次 flush 通常只 `setInt` 2~4 个键（旧写法每次把满编 6 人的 ~250 个键全重写）；
  读也加了门——`loadAcc` 先看 `EEex_Area_GetVisible()`，主菜单按 F9 不会解引用空指针。
  排查「存盘时崩溃」时打开 `gscs.DEBUG_FLUSH` 可看每次落盘键数；
- 首次进入 / `gsdmg_ver < 3` → 不读旧 schema 的键、累计从 0 起算并重写版本
  （schema 1 的槽位键、schema 2 的 resref 键都弃用）；**`3 → 4` 照常读**，只多两个最高 DPR 键，不丢累计；
- **时间倒退**（读更早的档 / 新游戏）→ **不 flush**，直接丢内存并重读 GAM：
  此时 GAM 已经是新档的，把旧时间线写进去会污染新档；
- **时间前跳**（长休息 > 4 h）→ 先 flush 再重读，最多丢 5 秒；
- `EEex_GameState_AddDestroyedListener`（回主菜单 / **读档** / 退游戏）→ 清内存；
  下一次伤害、**任何治疗事件（含 `srcId=-1` 的周期自愈）**、或 F8/F9 取数时重新从 GAM 读。
  0.20.2 之前重读只挂在「伤害 + 有来源的治疗」上，而周期自愈在 `srcId<=0` 处早退、
  根本走不到同步逻辑 → 读档后按 F8 会看到一片 0（用户实测报「累计都清零了」）。
  已把 `syncSession()` 提到治疗早退之前，并让面板取数在 `meta.loaded == false` 时补读一次。
- 实测核对方法（不用进游戏）：存档里的 `save\\<槽>\\BALDUR.gam` 就是 GAM 变量表——
  头 `0x38` = 表偏移、`0x3C` = 条数，**v2.1 的记录步长是 `0x54`**（v2.2 才是 `0x50`），
  名字 32 字节、`0x28` 处是 int 值；引擎把变量名**统一存成大写**（`GSDMG_VER`），
  但 IE 的变量名本身大小写不敏感，`GetGlobalInt("gsdmg_ver")` 照样能查到。
  2026-12-09 按此法确认某个 `Quick-Save-4-TOB` 里有 267 个 `gsdmg_*` 键、`GSDMG_VER=4`、
  `GSDMG_U0000002E_6=5412` —— 说明落盘一直是好的，丢的是「读档后没人去读」。

### 2.4.1 阶段 1 的对外接口

- `gsCombatStats_GetStats()`：返回 `acc / accSummon / accSummonBy / accTaken / cur / curSummon /
  curSummonBy / curTaken / last / lastSummon / lastSummonBy / lastTaken / meta / battle / types /
  kinds / party`（给面板用；**每次重新取，表会被换成新表**）。除 `accSummon` 外，
  各表都是 `tag → 行` 的映射；`party` 是按头像序的 `{ slot, tag, resref, name, uuid }` 列表，
  面板照它出行即可（离队者自动不显示）。另含 `accTakenSummon / curTakenSummon / lastTakenSummon`
  （召唤物承伤，`tag → 数字`，见 2.2.1）与 `accHeal / accHealRecv / curHeal / curHealRecv /
  lastHeal / lastHealRecv`（见 2.2.2）。
- `gsCombatStats_GetParty()`：只返回当前队伍的身份列表（面板需要时单独调）。
- `gsCombatStats_Dump()`：往 EEex 控制台打一份累计 / 本场 / 上一场快照；默认绑 **Shift+F9**
  （0.90.7 之后 F9 改成下面的事件导出）。
  每段按 tag 出行（`slotN tag=…: …`），并带一行「承伤」：
  `slotN tag=…: phys=… magic=… | 召唤物承伤=… | 治疗 队伍=… 其他=… 受到=…`；
  第一行之后还会按头像序打印**队伍身份**（`pidx / cidx / resref / tag / name / uuid`），
  用于核对「按谁记账」（见 2.3.1）。
- `gsCombatStats_Export()`（**F9**）：把最近一场（进行中算本场，否则上一场）的逐事件记录追加到游戏根目录
  `gsCombatStats_events.tsv`（15 列 TSV，英文表头：`seq battle round t tick kind member target dtype value
  raw hp_before hp_after res wall`）。一条伤害 effect 出 `dmg` 行，目标是队员 / 队员召唤物时再出 `taken` 行；
  治疗按（成员 + `party`/`other` 桶）每 6 秒合并一行，未满 6 秒的桶 F9 时不导出（战斗结束补一条）；
  召唤物归主人、`dtype=summon`；资源只记 resref。起点 `max(cursor, 最近一场的 startSeq)`，
  `cursor` / 事件表全在内存（销毁 / 读档清空），重复按 F9 只追加新事件。完整规则见 `docs/开发说明.md`「F9 事件导出」。

### 2.5 「一场战斗」的边界（这是 Part 1 唯一的真设计题）

引擎没有干净的「战斗中」标志，建议规则叠加（下表是最终采用值）：

1. **开场**：出现第一条「队员造成或承受」的伤害事件，且当前无进行中的战斗 → 开新战斗，
   `cur` 清零，记录 `battleStartTick`。
2. **结束**：连续 45 s（游戏时间）没有新的队员相关伤害事件，
   **且**引擎的战斗计数/附近敌人数都为 0 → 判定结束，`last = cur`，`cur` 清零。
   若引擎说还在打，就继续续场；连续 5 min 没有有效伤害则无视信号强制结束。
3. **强制结束**：区域 resref 变化（换图）、读档 → 直接结束并丢弃。

时间用 `Infinity_GetGameTicks()`（**单位跟帧率走**，`TICKS_PER_SEC = 30 × 帧率`：30 fps → 900、
60 fps → 1800；暂停时冻结——2026-12-05 用游戏日志的 `t=` 校准，见 2.6）不要用 wall clock——否则暂停挂着不动也会「结束战斗」。
⚠️ 这里要的是**游戏秒**的刻度：游戏时钟本身在 60 fps 下比真实时间快一倍（`m_gameTime` 每秒涨 帧率/2），
所以 SDL 毫秒量到的「真实 ticks/s ≈ 帧率²」（30 → 900、60 → 3600），**不能拿它反推这个常量**
（0.90.3 就是这样把 1800 抬成 3600 的；0.90.4 把校准代码整段删了，只按配置值算）。

DPS = `总伤害 / max(1, (结束tick - 开始tick)/TICKS_PER_SEC)`；**0.11.2 起面板改报 DPR**
（6 秒一轮，见 2.6）；只统计有伤害的成员。

**阶段 1 实现（2026-12-03，2026-12-03 晚修正切场阈值）**：

- 超时 `BATTLE_GAP = 45 * TICKS_PER_SEC`（45 s）、硬上限 `BATTLE_MAX_IDLE = 300 * TICKS_PER_SEC`（5 min）、
  落盘间隔 `FLUSH_INTERVAL = 5 * TICKS_PER_SEC`（5 s）都是 `M_GSCS.lua` 顶部常量，
  0.26.0 起随 `TICKS_PER_SEC` 一起按帧率重算；
- **切场要同时满足**：无队员相关伤害超过 45 s **且**引擎没有「还在打」的信号。信号读
  `CGameArea` 两个字段（读不到就按 0）：
  - `m_nBattleSongCounter`：`CombatCounter` 触发器读的那个计数（每次攻击刷新、逐渐递减）；
  - `m_nEnemyCountLast` / `m_nEnemyCountWork`：引擎给战斗音乐用的附近敌人数。
  任一个 > 0 就续场；连续 5 min 没有有效伤害则无视信号强制切场，避免有敌对 NPC 在场时永不结束。
- **干扰场过滤**（2026-12-09，0.20.7 改成「或」）：切场时只有「本场**持续 < 5 s** **且** **队伍总输出 < 50**」
  （含召唤物，只算输出、不算承伤/治疗）两条都不满足，才按「丢场」处理、不覆盖上一场——典型是 1 秒 0 伤害的误报。
  够长、或者打得够多，任一条满足就当真战斗：秒杀小怪（1 秒 60 点）以前会被误丢。
  阈值是 `gscs.BATTLE_MIN_SEC` / `gscs.BATTLE_MIN_DEALT`，DEBUG 日志会打
  `丢弃干扰场：时长=… 输出=…`；桩测 `stage1_smoke` 的 12b 段覆盖三条路径。
- **引擎静默窗口**（0.20.5）：引擎报「不在战斗」后只再等 `gscs.BATTLE_QUIET`（默认 10 s）就切场。
  依据 IESDP：`ActuallyInCombat()` = 「combat counter > 0」，与这里读的 `m_nBattleSongCounter` 同源，
  引擎清场后几秒就为假；45 s 退化为「引擎信号读不到」时的兜底。代价是长时间纯走位/上 buff
  （> 10 s 且引擎清空计数）会被判成结束——与引擎自己的口径一致，嫌早可把 `BATTLE_QUIET` 调大或设 0。
- ⚠️ **`m_nBattleSongCounter` 会读成负数**（2026-12-09 实测 `超时切场 idle=91140 song=-45 enemy=0`）。
  判据必须写成「`song > 0 or enemy > 0` 才算还在打」，写成「`== 0` 才算结束」会永远等不到（0.20.5 的 bug，
  0.20.6 已修）。这也顺带说明这两个字段确实读得到值，不是一直为 0。
- 区域用 `EEex_Area_GetVisible().m_resref:get()` 比较，换图立即 `endBattle(false)`（丢弃）；
- 超时结束是**惰性**的：EEex 没有每 tick 监听器，所以判定只发生在三个时机——**队员相关伤害**、
  **`srcId<=0` 的周期自愈**（0.20.4 起当心跳，实测 1–2 秒一条）、**按 F9**。
  0.20.4 之前只有前两者里的「真实伤害」与 F9 会调 `tickBattle`，于是「一条 0 伤害事件开场、
  之后再没有伤害」的场面会一直挂着战斗状态（实测日志：开局后引擎时钟走了 371 秒，
  既没有 `战斗结束` 也没有 `丢弃干扰场`，直到关游戏）；
- 读档识别用的是「游戏时间倒退 / 跳进 4 小时」这种启发式：能覆盖「读较早的档」「新游戏」
  「长时间休息」，但**读一份时间更晚的档（<4 h）识别不出来**，此时内存里的累计会短暂偏旧，
  下一次 flush 会把它写回 GAM。要彻底解决得找引擎的读档回调，暂列 TODO。
- ⚠️ `m_nBattleSongCounter` / `m_nEnemyCount*` 是**按 EEex 的结构转储命名读的，尚未游戏内验证**；
  如果字段名不对，`pcall` 会把它当 0（等于退回「只看 45 s」）。F9 快照会打印这两个值，
  下一轮实测就能确认。

> **上次为什么一场打成了两场**：旧阈值是 30 s（900 tick），而一回合里 buff / 走位 / 等 AI
> 超过 30 s 没有新伤害很常见；现在的口径是 45 s 兜底 + 引擎信号 + 10 s 静默窗口 + 5 min 硬上限。

### 2.5.1 「每轮」怎么切：没有全局轮计数器，用 6 秒窗口

**引擎没有全局的「第 N 轮」**：攻击轮次是每个精灵自己的计时器（`Swing` 侧按各自攻击节奏推进），
效果持续时间也是每个 effect 自己的计时；IE 里「一轮」只是**6 秒游戏时间**这个约定
（IESDP：施法时间字段以「1/10 轮」为单位，10 = 一轮 = 6 秒）。

所以不要去找「轮计时器」——尤其**不要用 EEex 人物边栏那个计时条**：它跟角色的施法/动作进度绑定，
只有施法或使用能力时才走，空闲时停着，拿它切轮一定错位。

正确做法：`Infinity_GetGameTicks()`（`EEex.md:7541`，= `2 × TIMER_UPDATES_PER_SECOND × m_gameTime`）。
注意它的单位**不是固定毫秒**：`m_gameTime` 固定 15 Hz（IESDP：1 tick = 1/15 秒），
`TIMER_UPDATES_PER_SECOND` 跟「`Program Options / Maximum Frame Rate`」走
→ **ticks/秒 = 30 × 帧率**（30 fps = 900，60 fps = 1800），1 轮 = 6 秒 = `6 × TICKS_PER_SEC`。
暂停时游戏时间冻结，正好排除暂停。

推荐的「峰值 DPR」实现（O(1) 内存，够用）：

```
每秒一个桶：  bucket[member][secIdx] += damage   secIdx = (tick - battleStartTick) / TICKS_PER_SEC
6 秒滑窗：    peak[member] = max( 最近 6 个桶之和 )
平均：        avg[member]  = 本场总伤害 / 本场秒数
```

- 只要「最高值」就维护一个 6 格环形缓冲，每过 1 秒算一次 6 格之和；每个队员 6 格，开销可忽略。
- 想同时画曲线，就保留整场的每秒数组（30 分钟 = 1800 格/人，仍是很小的扁平数组）。
- 展示用「峰值 6 秒伤害」比「第 X 轮」更诚实：两个队员的轮次本来就不对齐。

口径注意：

- **AoE 会把 DPR 顶得很高**（一个火球命中 8 个敌人）。要么在 UI 上写明这是「总输出/6 秒」，
  要么另外做「单体 DPR」（需要按目标拆，工作量大，第一版不做）。
- 战斗不足 6 秒：报总量或按时长归一，并标注「不足一轮」，别和满 6 秒的峰值放一起比。
- 溢出伤害被 HP 封顶（最低 -10）会略压低估；这是引擎行为，不是统计漏记。
- 攻速变化（加速术）在 6 秒窗里自然体现，不需要额外处理。

### 2.6 UI

三个视图（同一面板内切换，或三个页签）：

1. **累计**（读落盘的 `acc` / `accSummon` / `accTaken` / `accTakenSummon`）：队员 × 15 类，
   可排序；显示总量、占比、每人合计，右侧附承伤：物理 / 非物理两列 + **召唤物承伤**（单个数），
   底部单独一行「召唤物合计」（可展开成按主人拆）。
2. **上一场**（读 `last`）：同样的表 + 战斗时长 / DPR 峰·均 / 历史最高 DPR，同样带召唤物与承伤行。
3. **拦截**（Part 2 用，见 3.4）。

**输出和承伤分开展示**：15 类输出 + 3 个承伤数并排还能看；治疗再加一列「提供治疗」
（tooltip 拆「给队伍 / 其他」），一屏放不下就切成「输出 / 承受 / 治疗」三个页签，不要硬塞。

**展示只列当前在队的队员**（按队伍顺序遍历 `EEex_Sprite_GetInPortrait(0..n-1)`）：
离队者的行仍然留在内存/GAM 里（回队继续累加），只是不显示。
「上一场」也做同样的过滤——累加按身份，展示才按队伍，两件事分开。

**已落地（0.10.0 初版 → 0.18.3 五视图 + 帮助页 + 中英双语 + 分人曲线单幅 127 档）**：单页 + 五个视图按钮
（累计 / 本场 / 上一场 / 类型 / 曲线）+ 右下角 `?` 帮助页，**F8** 开关。

| 项 | 做法 |
|---|---|
| `.menu` | `gsCombatStats/menu/gscsui.menu`，menu name `GSCS_Menu`；安装只做 `COPY ~override` |
| 注册 | 运行期在 `EEex_Menu_AddAfterMainFileLoadedListener` 回调里 `EEex_Menu_LoadFile("gscsui")`；**`.menu` 放进 override 不会自动加载**，`M_*.lua` 顶层也不能调引擎函数 |
| 打开 | `Infinity_PushMenu("GSCS_Menu")`（参数是 .menu 里的 `name`，不是文件名）；关闭用 `Infinity_PopMenu`，右上角按钮 |
| 布局 | 840×366（`120 130` 起）：队员 ｜ 输出（本场/上一场显示 `总输出 / 均DPR`，列宽 160；累计只显示总输出）｜ 两行表头：承伤（组标题 + `物理 / 非物理 / 召唤物`）/ 治疗（组标题 + `队伍 / 其他 / 接受治疗`），组标题右侧 `-`/`+` 切换紧凑模式（承伤 `人物承伤 / 召唤承伤`、治疗 `提供治疗 / 接受治疗`，第三列留空）；底部显示队伍/召唤物输出合计 |
| 数据 | `gsCombatStats_PanelName/Out/TakenK/HealK(i)` 由 `text lua` 逐帧求值；空位返回空串（不用 `enabled lua`，避开未验证语法） |
| 频率 | **渲染路径零引擎调用（0.90.5）**：`.menu` 元素每帧被拉，读档窗口里也照样拉，所以 `Panel*` / `Spark*` 只读内存。队伍扫描与 GAM 补读只在事件路径和按 F8（`PanelOpen`）里做；队员名在 `refreshTeam()` 时缓存（`slotInfo[i].name`）；排序 / 类型下钻在 1 秒节流内只做纯 Lua 重排（`gsCombatStats_UiMs()` = `os.clock` 毫秒）；曲线字符串 0.5 秒重建、数据一变由 `gsCombatStats_SparkInvalidate()` 立即作废。整页 228 个元素（`check_gscs_menu.py` 统计），其中 219 个走 `text lua` 逐帧求值，远低于卡顿阈值。桩测第 17 节把三类引擎读数换成「一调就报错」来锁这条规则 |
| 状态判断 | `Infinity_IsMenuOnStack` 优先，本地 `gscs.panelOpen` 只做回退 |
| 排序 | 点列头循环（输出 → 承伤 → 治疗 → 名字）；`order[i]` 只改显示顺序，记账仍按 tag；名字升序，其余降序。「输出」口径 = 本人 + 记在他名下的召唤物（显示层合并，存储仍分 `gsdmg_sm_*`） |
| 类型下钻 | 点队员名 → 类型视图：左右两列各 6 行（Top 12 类型）+ footer「其余 N 类合计」（第 13 类起并入）；换人按钮在页脚右侧。数据源是 `acc/cur/last`（`gscs.typeBase`，0.18.3 起累计不再被回落到 cur/last）。每行是**本人**按类型记的数，另加一个伪类型 **`召唤`（`IDX_SUMMON=16`）**把记在该队员名下的召唤物整体算一类，不摊进它自己打出的类型 |
| DPR | 每秒一个桶（`Infinity_GetGameTicks()`，`TICKS_PER_SEC = 30 × 帧率`（30 fps = 900、60 fps = 1800），暂停停走）；峰 = 6 秒窗口（`ROUND_SEC=6`）和，不满一轮按整场算；均 = 总输出 ÷ 轮数；累计不显示。0.90.7 之后：本场/上一场每人输出列显示 `总输出 / 均DPR`（个人总输出 ÷ 轮数，含召唤物；无战斗整格空、0 输出只显 0），累计/明细不显示平均（列头分别是 `输出` / `数值`） |
| 最高单次 | 0.19.0：一次攻击 / 一次施法的最大伤害，标题行 `单次 247(穿刺)`。**同 tick 的 effect = 一次**（2026-12-08 用 400 条日志校准：一次挥砍的钝击 29 + 酸/火/冷各 1 全在同一 tick，206 组正好装下 400 条）；多段法术再按 `srcType==1` + 同 `srcRes` + 间隔 ≤300ms 串联（魔法飞弹 8×3 = 24）。**不能用 250ms 时间窗口**——双持两下只隔 60ms，并起来会把峰值从 247 抬到 275。数值取出口 `m_effectAmount`（含溢出），与总量口径（HP 差）有意不同；AoE 记单体最大 + 群体合计两个；主类型 = 这一次里绝对值最大的类型。键是来源生物 `m_id`（主人与召唤物不并），落盘 `gsdmg_ms/mt/mg/gt<tag>` + 同名全队键 |
| 曲线 | 0.14.0 起不再注入 template 柱：`.menu` 里 **96 个单行 label**（6 人 × 16 行，行距 9px 贴着 10pt 块字符的实际字高），各自 `text lua` + `text color`；60 列自适应秒数，共用纵轴 + X/Y 刻度 + 图例。运行期零 `SetArea`。**0.18.0 曾分上下两幅各 3 人，2026-12-07 用户否掉，0.18.3 回到单幅（16 行 × 8 档 = 127 档共用一套坐标系）；图例点选 = 只画选中的那几条，纵轴按可见集合重算。0.18.4 起每列从基线（0）填到数值（柱状，柱顶=值）；0.18.5 起列值 = 这一列末尾往前 6 秒的伤害和，与「峰/均」同口径，曲线最高点就是峰；**0.18.6 起一列按柱高从高到低叠（先算 `owner[r][c]`，同格归这一列最矮的那个系列），最矮的压在最上面，不再被最高的整列吃掉；本场 0 输出的人不参与绘制**；0.19.1 起字形改由「这一列最高的那根填到这一格哪儿」决定——整格填满画 `█`、分数块只留在某列柱顶（以前矮的柱顶用 `▄`/`▁` 会把别人整格抠成黑缝，最矮那条只到 0–6 档时正好抢走基线那格，整行成一条细线，看着像下方空着）；**0.20.1 起空列从 ASCII 空格换成 `U+3000` 全角空格**（中文 TTF 里空格只有 0.5em、块字符 1em，每行会按空格数各自压缩 → 行间错位、柱子中间出现竖向黑缝，这才是「黑色空洞」的主因），横轴 3 个刻度也改成「共用一个 `area 196 391 660 18` + 左对齐 + 1em 空白顶到列上」，曲线 label 宽 614 → 660 防折行 |
| 多语言 | `lang/*/ui.tra` + `lang/ui_keys.tsv` 是翻译源；构建期由 `scripts/build_gscs_i18n.py` 编成 `lua/M_GSCSZH.lua`（zh_CN）/ `M_GSCSEN.lua`（en_US），即 `M_GSCS` + 2 位语言代码。文件名必须 ≤8 字符——引擎的 M_ 自动加载是 `Infinity_GetFilesOfType("lua")` + `Infinity_DoFile`，按 resref 走，长名字会被截断。运行期两份表都随包，按 `Infinity_GetINIString("Language","Text")` 选，缺 key 回退另一语言；不依赖 io |
| 帮助页 | `view == "help"` 的第六视图（不进 `VIEW_SET`），右下 `?` 开关；help 下表格/曲线函数返回空串。**0.20.0 起一页一段**：左侧 4 个可点子项（视图/操作/数据定义/口径，15pt，选中 `▼` 其余 `▶`，`enabled "gsCombatStats_HelpVis()"` 只在帮助页存在、因此必须声明在队员行之后）、右侧段标题 17pt + 正文 16pt 共 8 行（最长的一段），`?` 放大到 20pt / `800 432 44 28`。正文元素仍写在列头之前，否则会挡表格 |
| **会话结束** | 三层：① 挂 `WORLD_ACTIONBAR` 的 `onClose`（`EEex_Menu_Find` + `Get/SetItemFunction`，先收面板再调原回调）——HUD 一收就跟着收，最早，**这一层可以调 UI**（界面还活着）；② `EEex_GameState_AddDestroyedListener` **只清内存、不调任何 UI**（回调时机是「引擎已清理完会话」，`IsMenuOnStack`/`PopMenu` 可能落到已拆的界面栈上，0.90.6 的崩溃就出在这里），置 `pendingPop`，留到读档后第一次按键再收；③ `EEex_GameState_AddInitializedListener` 清新会话脏栈。另：**快速读档不走「回主菜单」那条路**，面板会跨读档存活到新会话，所以 0.90.5 起渲染路径彻底不碰引擎（见「频率」一行） |

**曲线方案演变（2026-12-04 核对源码；2026-12-06 改版）**：下面这组依据对应 0.11–0.13 的
60 柱 template 方案；0.14.0 已拆掉实例注入，改成字符分层（见 `开发说明.md` 的曲线小节）。
保留这段是为了记住当时核对过的 API 面：

- `EEex_Menu_InjectTemplateInstance(menuName, templateName, instanceId, x, y, w, h)`（`EEex_Menu.lua:374`）
  与 `EEex_Menu_SetTemplateArea(...)`（`:394`，内部 `Infinity_SetArea`）就是运行时改几何的入口。
- template 内的 `enabled` / `frame` 表达式求值时，引擎提供全局 `instanceId`，
  所以每个实例可以取到自己的状态（范例 `B3Timer.lua:241` 的
  `B3Timer_Private_TemplateInstances[...].instanceData[instanceId].enabled`）。
- 我们不需要按实例求值：柱高直接编码进 `area` 的 `h`，`h=0` 即不可见，
  因此其它视图不用加条件 `enabled`。
- 限制：`SetTemplateArea` 每次要遍历 `menu.items` 找 `templateName + instanceId`，
  60 根 × 0.5 s 的量级可以接受；**渲染效果只能进游戏看**，桩测只能验证注入次数与 `SetArea` 调用次数。

**尚未做**：tooltip 明细、拦截页、面板内清空本场、进战斗自动清零开关；
曲线目前是**线性轴** + 1-2-5 取整（`niceCeil`），**对数轴与低 DPR 阈值**（见 2.6.1）尚未实现。

### 2.6.1 图表形态与字体（2026-12-04）

当前曲线已实现当初的目标形态：**每人一条柱 + 6 色**叠加在同一坐标系
（96 个单行 label 分层、60 列、共用纵轴；0.18.4 起由折线改柱状），下面是设计取舍与**尚未落实的两点**。

- **字体**：思源黑体（Source Han Sans，字重待测）。块字符 `▁▂▃▄▅▆▇█` 是全角 1em 等宽，逐列严格对齐；
  ASCII 字符在思源黑体里是**比例宽度**，所以**不能**用 `- | / \` 拼折线（必然错位）。
  **空列不能用 ASCII 空格**（2026-12-08 用 fontTools 量 `HANBOLD.ttf` 的 hmtx 确认 `U+0020` = 500/1000、
  块字符 = 1000/1000）：一行里每多一个空格，后面的字形就左移 0.5em，16 行的空格数不同 → 列对不齐，
  柱子中间出现 1 格宽的黑缝。空列改用 `U+3000` 全角空格（advance 1000、无墨；SIMSUN 没有 U+2003，只有它）。
- **采样**：60 列；10pt 块字符实测 **≈8.7px/个**（960 宽截图上量到列距 11px、块字符 11px，换算回 1024 设计坐标），
  60 列 ≈ 524px，614/660px 的绘图区还有余量（想要画满得加列数，另开一版）；
  3–5 分钟战斗 ≈ 每列 3–5 秒；列值 = 这一列末尾往前 **6 秒的伤害和**（0.18.5 起，与标题「峰」同口径；
  更早是「这一段平均 DPR」再 ×6 外推，爆发会被放大）；「峰值 6 秒」也仍用文字显示。
- **刻度（待做）**：块字符只有 8 级高度，线性轴会把 10 DPR 压成一两级，需要 `log(1+dpr)`；
  低于 `max×0.5%`（或 <1）的点不画，避免辅助职业的噪声线。**当前仍是线性 + `niceCeil`**。
- **接缝**：Light/Thin 字重下相邻 `█` 会露 1px 亮缝、整行变虚线；至少 Regular，Medium 更稳。
- **验证（已删）**：曾用 F11 探针打印 `EEex_Menu_GetTextWidthHeight` 的实测宽高与样例串，
  确认字形/宽度/接缝后已移除；换字体时要重新加回这一段再测。

> 为什么不用 BAM 细线：旧的 60 柱 template 方案每 0.5 s 刷新都要 `SetTemplateArea` 遍历 `menu.items`
> （约 500 项），量级偏重；sparkline 只有 96 个静态 `text` 元素，零注入、零 `SetArea`。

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

### 2.6.2 多语言与帮助页（2026-12-07）

- 翻译源：`lang/ui_keys.tsv`（id / key / args / maxpx / pt）+ `lang/<weidu>/ui.tra`
  （`@id = ~文本~`，单行）。构建脚本 `scripts/build_gscs_i18n.py` 生成
  `lua/M_GSCSZH.lua` / `M_GSCSEN.lua`（`GSCS_L10N_TABLES[lang] = {key=text}`）。
  文件名必须 ≤8 字符（resref），否则 `Infinity_DoFile` 加载不到；两个长名字还会撞成同一个 resref。
  生成物提交进仓库、**不要手改**；`scripts/check_gscs_i18n.py` 校验过期、key 对齐、
  `%s`/`%d` 占位符、代码/菜单引用与宽度预算（CJK 1.0em / 拉丁 0.7em）。
- 运行期：EEex 自动加载 override 里的 `M_*.lua`，两份表都随包；`gsCombatStats_T/TF`
  在第一次 UI 求值时用 `Infinity_GetINIString("Language","Text")` 选 `zh_CN`/`en_US`，
  缺 key 回退另一语言，再缺返回 `[[key]]` 并只警告一次；`EEex_Menu_AddTranslationLoadedListener`
  清缓存，切语言不用重装。**不依赖 io**，也没有加 LuaJIT 组件。
- 为什么不用运行期 tra：buffbot 那条路要 io（无 LuaJIT 只能英文）；安装期生成又要处理
  Lua 转义与卸载残留。构建期生成是「翻译者仍只改 tra」与「运行期零解析」的交点。
- 帮助页：`view == "help"` 的第六视图，右下 `?` 开关；四段 23 行（视图 5 / 操作 5 / 数据定义 8 / 口径 5），
  一行一个 `text`，不依赖引擎换行；`PanelTitle` 显示「帮助 / Help」，表格与曲线在 help 下返回空串。
- 宽度：视图按钮 5×92、图例一行 6×116（`y=410`，在曲线横轴刻度下方、视图按钮上方，声明在文件最末）、
  `?` 在 `800 434`；
  `title.*` 把视图名作为第一个 `%s` 收进格式串，校验器能算整行。当前最紧 `help.controls.5` 英文 94%。
- 帮助页 23 行文本声明在**列头之前**：`.menu` 的声明顺序 = z 序 = 谁先吃到点击，它们在任何视图都占着
  自己的 area（返回空串也占位）。0.17 曾把它们写在文件末尾，列头与队员行被整片压住，
  表现为「点谁都没反应」（0.18.2 修，`scripts/check_gscs_menu.py` 盯这类回归）。
- 召唤物输出：存储按主人单列（`gsdmg_sm_<tag>_<type>`），**面板显示时并进主人**——列、排序、
  类型明细、页脚都用「本人 + 他的召唤物」，与曲线 / DPR（秒桶按 `contribTag` 记）同一口径。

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
| **R1 白名单** | `m_sourceRes` 命中白名单的名字列；或「伤害类型/固定值/骰数/骰面」命中签名列 | 完全跳过（不改） | 阳炎爆、剧情必杀等手工录入 |
| **R2 百分比归一** | `mode = type & 0xFFFF`（1 设值 / 2 设为百分比 / 3 扣百分比） | 清模式位（`type & 0xFFFF0000`）；mode 2/3 数值当点数，mode 1 改成固定点数、骰数归零 | `f(x)=x`（15% → 15 点）；设值类 → 200 点 |
| **R3 数值上限** | `raw = 数值 + 骰数×骰面 > cap`，且该事件「来自 effect」（见 3.2） | 先缩骰数，再夹数值 | `cap = 上限`，安装期选 300/400/500 |
| **R4 观察模式** | 全局开关 | 只记录「本会削成什么」，不改 effect | 0.23.1 起默认**关**（真削） |

> **实现状态（2026-12-04，0.11.0；2026-12-09，0.23.1 起默认真削）**：判定层已落地在 `M_GSCS.lua` 的
> `gsCombatStats_NerfClassify`（纯标量入参 + 多返回值，事件里不建表、不拼日志串），
> 调用点在 `onDamageStart`，由 `gscs.NERF_ENABLED` 控制。0.11.0–0.23.0 默认 `false`（只判定）；
> **0.23.1 起 `NERF_ENABLED=true` + `NERF_DRYRUN=false`**，装上就写回 effect。
> **0.27.0 起再加一道安装门**：组件 2 只 `COPY` 两个 2DA、不改 Lua，所以 `install()` 在读完上限后
> 调 `gsCombatStats_NerfGate()`——`nerfCapVia == "default"`（`gsnerf.2da` 读不到，说明没装组件 2）
> 就把 `NERF_ENABLED` 置 false 并打日志「组件 2 未装 → 只统计」；`gscs.NERF_NEED_CAP2DA = false`
> 可关掉这道门。tp2 三个档位都要求 `FILE_EXISTS_IN_GAME ~M_GSCS.lua~`（先装组件 1）。
> 具体实现：
>
> - R1：resref 截 8 字符 + 转大写后查哈希表；`gsCombatStats_NerfParseAllow` 只认「行首数字 + 单元格」，
>   所以表头/默认值行自动跳过，行内 `//` 注释不影响。
>   0.25.0 起同一个 2DA 还支持**伤害签名**列（`RESREF DTYPE AMOUNT NDICE DSIZE`，`*` = 通配）：
>   `RESREF` 是 `*`、签名列至少填一项才当签名规则（全 `*` 行丢弃），
>   匹配上 `why=sig`；签名检查排在「基础武器伤害豁免」之后，背刺的 `why` 仍是 `weapon`。
> - R2：只对 `mode ∈ {1,2,3}`（未知的 4+ 不动）；清 `flags` 低 16 位。
>   mode 2/3 是「百分比」，`f(x)=x×NERF_PCT_COEF`（默认 1）；mode 1 是「Set to Value」
>   （处决设 1、设血，也常被拿来当回血），原值没有可比意义（1 → 1 点伤害等于没削），
>   所以统一成 `NERF_SETVAL_DAMAGE`（默认 200）点伤害、骰数归零，之后照样过 R3。
> - R3：`cap = NERF_ABS_CAP`，先缩 `m_numDice = floor(max(0, cap-数值)/骰面)`，
>   再 `m_effectAmount = min(数值, cap)`。
>   **豁免只在「基础武器伤害签名」上生效**（0.24.0，判据见 §3.2）：
>   无 resref/srcType + 无骰子 + `m_slotNum < 0`——即 `CGameSprite::Damage` 现场拼的
>   那个 effect；背刺/暴击多大都不削，其余（含 EFF 里丢 resref 的伤害）一律夹。
>   **「3×目标最大HP」的相对上限已于 2026-12-09 去掉**（0.23.0）：它只在目标最大 HP
>   低于 100~167 时比绝对值更小（打 boss 本来就被绝对值压住），却要求每个伤害事件读一次
>   目标最大 HP（`m_derivedStats` 走 EEex 的 C `__index`，0.3–1 µs），收益为零。
>   **`NERF_ABS_CAP` 是安装期选的**（0.22.0）：组件 2 是 `SUBCOMPONENT` 组，
>   三档 `gsnerf300/400/500.2da` 投到 `override/gsnerf.2da`，`install()` 读它覆盖常量
>   （EEex 2DA API → io 文本 → 常量默认 400），日志打 `上限=…（来源=eeex/io/default）`。
>   读不到（`default`）时 0.27.0 起整层关闭，不再拿 400 硬削。
> - R4：`NERF_DRYRUN` 时返回「会改成什么」但只累加计数（`gscs.nerfCounters`），不写 effect。
> - 白名单在 `install()` 里读一次：优先 `EEex_Resource_Load2DA("GSDMG_OK")` +
>   `getAtPoint(x,y)`（不依赖 io，走引擎的 override 优先级）；API 不可用才退回读
>   `override/gsdmg_ok.2da` 文本；两者都没有就是空表（不阻断安装）。`gscs.allowVia` 记录来源，
>   `gscs.allowSig` 放签名规则（数组）。列超出范围时 `getAtPoint` 返回默认值，所以老的单列写法照样能读。
>   文件名必须 ≤8 字符（resref 上限），所以用 `gsdmg_ok` 而不是 `gsdmg_allow`。
>
> **适用范围（2026-12-09 修正方向）**：原实现把 `inScope` 写成「目标是队员」
> （`slotOf(targetSprite) >= 0`），那等于只削**敌人打过来**的伤害，跟组件 2 的目的相反。
> 现在 `gsCombatStats_NerfInScope` 判**来源**：队员本人或其召唤物（`m_lSummonedBy` 指回队员）
> 打出去、且目标不是队伍一方（队员或其召唤物）——压的是队伍的输出。
> 基础武器伤害仍然碰不到（R3 只认带 `sourceRes`/`sourceType` 的 effect 伤害），
> 纯武器数值超模要另做（出口钩子或按 ITM resref）。
>
> 桩测 `tests/stage2_smoke.lua`（137 条断言）覆盖：白名单大小写/截断、范围外、来源/目标范围判定
> （队员·召唤物·敌人·友伤）、基础武器跳过 R3、上限夹取（与目标最大 HP 无关）、缩骰数、`room` 为负、
> 百分比归一与系数、mode 1 固定伤害与可配置、`mode 4` 不归一、纯骰子伤害、
> 2DA 文本解析 + EEex API 读取（假 C2DArray，单列与 5 列各一）、API/io 都缺、
> 上限 2DA（`gsnerf.2da`）的解析与读取、名字规则与签名规则的命中/不命中/全通配丢弃，
> 以及 `APPLY` 真改写 effect 的接线。双运行时 `ALL PASS (137 checks)`。

**R2 为什么要做**：百分比是绕过抗性的（1.5 表），也是「百分比超模」的根源；
归一成普通伤害后，抗性、豁免、难度全部重新生效——这才是有意义的削弱。

**R3 只保留一个绝对上限**：早先设计是 `min(200, 3×最大HP)` 两个取小，
但实测下来「3×最大 HP」只在目标最大 HP 低于 100~167 时才有意义（打 boss 时绝对值更小），
而每个伤害事件都要为此读一次目标最大 HP。0.23.0 改成单纯的绝对值 300/400/500 三档
（安装期选），代价是打小怪时的过量伤害数字会变大（怪照样死）。
注意 cap 只约束**入口的定义值**：引擎内部还会乘抗性与增伤（实测职业技能 +66%），
落地值可能超过 cap，别把它当最终伤害上限（见 1.7 第 3 条）。

实现要点：`raw` 用**入口**的上限估（`数值 + 骰数×骰面`，见 1.7——出口的数值已含掷骰），
不要试图复现引擎掷骰；
夹的时候先 `m_numDice = min(骰数, (cap-数值)/骰面)`，再 `m_effectAmount = min(数值, cap)`，
注意 `(cap-数值)` 可能为负，要夹到 0。

### 3.2 白名单，以及「基础武器伤害」怎么摘出去

白名单放 **2DA**（`gsdmg_ok.2da`：5 列 `RESREF DTYPE AMOUNT NDICE DSIZE`；名字必须 ≤8 字符），
安装时 `COPY`，其它 mod 可以 `APPEND`。前四列之外的写法见下面「伤害签名」一节。
Lua 启动时读一次进哈希表（名字列）与数组（签名列），事件里只做 O(1) 查表 / 几条标量比较。
读取顺序：`EEex_Resource_Load2DA`（引擎资源管理器，override 优先、不依赖 io）→
io 文本解析（老 EEex 兜底）→ 空表 + 警告；日志里会打来源（`来源=eeex/io/none`）。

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

于是 R3 的豁免判据（2026-12-10 用「两条背刺 + 一条阳炎爆」的原始字段定稿）：

| 签名 | 怎么处理 |
|---|---|
| `m_sourceRes ~= ""` 或 `m_sourceType ~= 0` | 来自 ITM/SPL 的 effect → 该削 |
| 无 resref、无骰子（`numDice=0` 且 `diceSize=0`）、**`m_slotNum < 0`** | 基础武器伤害（含背刺）→ **豁免** |
| 其余（含无 resref 但有骰子、或 `m_slotNum >= 0` 的 EFF 伤害） | 该削 |

**判据从哪来（2026-12-10 实测）**：两条背刺与一条阳炎爆的 `CGameEffect` 字段对比——

| 字段 | 背刺（`taken=107/121`） | 阳炎爆 1000（`taken=1046`） |
|---|---|---|
| `dtype` | `16(piercing)` | `64(magic)` |
| `dice` | `0x0` | `14x6` |
| **`m_slotNum`** | **`-1`** | **`0`** |
| `m_savingThrow` | `0` | `16777216`（bit24，EFF 里写的 bypass mirror image） |
| 其余（school / secondaryType / sourceFlags / res2/3 …） | 全 0 / 空 | 全 0 / 空 |

`m_slotNum=-1` 是 `CGameSprite::Damage` 现场拼 effect 留下的签名（不挂任何物品槽）；
EFF/ITM 带来的效果会继承来源槽位（`UNDDEATH.EFF` 的 `Source item slot` 是 `SLOT_AMULET=0`）。
所以「无 resref + 无骰 + slotNum<0」三条件同时成立才豁免——背刺再大也不削，
而 EFF 里没有 resref 的固定/带骰伤害照样进 cap。

早先（2026-12-01）的样本结论仍然成立：普通武器命中 `srcType=0 + srcRes=[]`，
法术 `srcType=1`、物品触发 `srcType=2` 都带 resref；只是**只靠 resref 区分不够**，
`177 → EFF` 这条链会把 resref 丢掉，所以补上 `m_slotNum` 这一维。

**想让 EFF 伤害进白名单（2026-12-10 实测可行）**：`177` 引用的 EFF 只是把伤害定义搬进来，
`m_sourceRes` 是空的；但引擎会**把 EFF 自己的字段复制进 `CGameEffect`**（`school` /
`secondaryType` / `savingThrow` / `slotNum` 都与 EFF 对得上），其中 `m_res` 对应 EFF v2 偏移
`0x30` 的 `Resource`。把那个 8 字节回填成来源法术名（例如 `SPPR707`），白名单的
`m_res`/`m_res2`/`m_res3` 匹配就能命中——实测阳炎爆的 1000 点从 `cap(500)` 变成 `allow`。
注意这是**改游戏资源**（`override\UNDDEATH.EFF`），不属于本 mod 的产物，清 override 就失效。

**可发布的做法：伤害签名（0.25.0）**。上一条路子不适合随 mod 分发（覆盖别的 mod 也在用的
游戏资源）。既然 `m_sourceRes` 永远为空、EFF 里也没有名字可查，就只能按**伤害本身的指纹**认：

| 列 | 含义 | 例子（阳炎爆对不死） |
|---|---|---|
| `RESREF` | 名字规则用；写 `*` 表示这行是签名规则 | `*` |
| `DTYPE` | `DAMAGES.IDS` 位值（`0` 钝 / `1` 酸 / `2` 冰 / `4` 电 / `8` 火 / `16` 刺 / `32` 毒 / `64` 魔法 / `128` 远程 / `256` 斩 / `512` 魔法火 / `1024` 魔法冰 / `2048` 震慑） | `64` |
| `AMOUNT` | `m_effectAmount`（固定值） | `1000` |
| `NDICE` | `m_numDice` | `14` |
| `DSIZE` | `m_diceSize` | `6` |

没填的列写 `*` = 通配（至少填一项，全 `*` 的行会被丢弃）；四个字段都是**入口定义值**，
不是掷骰结果（1046 / 1049 / 1060 那些是出口值，别拿它当签名）。签名规则的代价是按数值指纹认：
mod 改版把 1000 调成 1200 就失效，所以能用 resref 名字就别用签名。

### 3.3 判定顺序（伪代码，仅供讨论）

```lua
-- -StartingCalculations
local t    = effect.m_dWFlags
local mode = EEex_BAnd(t, 0xFFFF)
local srcRes   = effect.m_sourceRes
local srcType  = effect.m_sourceType
local fromEffect = (srcRes ~= "") or (srcType ~= 0)

-- 只削队伍打出去的：来源是队员本人或其召唤物，目标不是队伍一方
if not srcIsPartySide(sourceSprite) or dstIsPartySide(targetSprite) then return end
if allowList[srcRes] then return end                       -- R1（名字列）
if dryRun then log(...); return end                        -- R4

-- 基础武器伤害（含背刺）豁免：无 resref + 无骰子 + 不挂物品槽
local weaponBase = (not fromEffect) and slotNum < 0
                   and effect.m_numDice == 0 and effect.m_diceSize == 0
if weaponBase then return end

-- R1（签名列）：EFF 伤害没有名字，按类型/固定值/骰数/骰面认
if sigHit(allowSig, typeBits, effect.m_effectAmount,
          effect.m_numDice, effect.m_diceSize) then return end

if mode ~= 0 then                                          -- R2（背刺 mode 恒 0，不会进来）
    effect.m_dWFlags = EEex_BAnd(t, 0xFFFF0000)
    effect.m_effectAmount = flatFromPercent(effect.m_effectAmount)
end

local cap = absCap                                         -- 安装期选的 300/400/500，不看目标 HP
local raw = effect.m_effectAmount + effect.m_numDice * effect.m_diceSize
if raw > cap then clipTo(effect, cap); log(...) end
```

### 3.4 与 Part 1 的联动：拦截记录

同一个钩子里把「本应多少 / 实际改成多少 / 来源 resref / 类型 / 模式」记进环形缓冲
（最近 50~200 条，内存，不落盘），面板第三页展示。

这既是调参依据（哪些 mod 在触发），也是「削弱透明度」——玩家能看到不是你偷偷改了数值。

### 3.5 风险与覆盖盲区

1. **模式 1/2 不一定是攻击**：模式 1 有「把 HP 设成 1」的处决脚本（现在是固定 200 点伤害，
   比处决弱、但打到队友的治疗/设血效果上就会变成一次伤害），模式 2 可能出现
   `数值=100` 的「设为满血」。一刀切仍会把这类辅助效果改成伤害 → 必须白名单兜底。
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
| 1 | Part 1 统计本体：队员×15 类累计 + 承伤两桶 + 召唤物 + 本场 + 上一场 + 落盘 | 统计可用（面板留到 1.5） |
| 1.5 | 面板（累计 / 上一场 / 拦截三页） | 0.18.3 单页**五视图 + 帮助页**：排序 / 类型下钻 / DPR 峰值·平均 / 历史最高 DPR / **分人曲线（单幅 127 档 + 图例点选）** / 中英双语（F8）；tooltip / 拦截页未做 |
| 1.6 | 治疗（提供者 2 桶 + 被治疗，见 2.2.2） | 汇编钩子已装；0.8.2 起默认入账（`HEAL_ACCOUNT=true`），无来源的再生类自愈只计数不入账 |
| 2 | Part 2 **观察模式**：只记录「会削成什么」 | 0.11.0 出**判定层**（`gsCombatStats_NerfClassify` + `gsdmg_ok.2da`）；0.21.0 范围修正为「来源是队伍一方」（`gsCombatStats_NerfInScope`）；桩测 `stage2_smoke` 覆盖 |
| 3 | Part 2 真削：R1 白名单 + R2 归一（mode 2/3 百分比、mode 1 固定 200）+ R3 上限 | **0.23.1 起默认真削**（`NERF_ENABLED=true` + `DRYRUN=false`）→ **0.27.0 起加安装门**（读不到 `gsnerf.2da` 就整层关掉，只装组件 1 = 纯统计）；`NERF` 日志进 `gsCombatStats.log` 供继续校准 |
| 4 | 拦截页 + 参数外置（2DA/ini） | 可维护性；上限已外置到 `override/gsnerf.2da`（0.22.0） |

先做 0 再定阈值：没有真实样本，200 这种数字一定会调。

**阶段 0 落地情况（2026-12-01）**：`gsCombatStats/lua/M_GSCS.lua` 已按 **A′** 接线
（包装两个钩子，先调原函数；运行期调 `EEex_Sprite_Hook_OnLoadConcentrationCheckMode` 开闸），
日志格式与开关见 `docs/开发说明.md` 的「阶段 0：观察日志」；桩测在
`tests/stage0_smoke.lua`（Lua 5.2.4 与 LuaJIT 输出一致）。待进游戏收集样本，
重点确认 §3.2 的「法术 effect 的 `m_sourceRes`/`m_sourceType` 是否为空」。

**承伤的阶段 0（2026-12-03）**：`gscs.DEBUG_TAKEN`（默认 `false`）打开后，每条「目标是队员」的
伤害事件打一行：

```
[gscs] TK #12 dst=2 kind=phys dtype=0(crushing) mode=0 srcType=0 srcRes=[] amtIn=7 taken=7 hp=100->93
```

它比普通伤害日志多 `kind`（`phys` / `magic`）和 `dst`，用来核对 §2.2.1 的两桶归类
（尤其：多重类型、`pure`、带元素附加的武器是不是独立 effect）。

**阶段 1 落地情况（2026-12-03）**：`M_GSCS.lua` 已含队员/召唤物分桶（15 类）、
**队员承伤两桶（物理 / 非物理）+ 召唤物承伤总数（归主人）**、战斗边界、`gsdmg_*` 落盘与读档重载、
**按 EEex UUID 派生的 tag 记账（schema 3）**、F9 快照（含承伤行与队伍身份自检 `pidx/cidx/resref/tag/name/uuid`）；
桩测 `tests/stage1_smoke.lua` 覆盖队员输出、召唤物归属、敌人打队员、超时切换、换图丢弃、
读档重载、pure/other/组合归类、承伤分类与负值剔除、**召唤物承伤归主人（敌方召唤物不计）**、
**换位后数字跟 tag 走**、**同 tag 冲突加后缀**、F9 身份行与承伤行，双运行时 `ALL PASS`。
**尚未做**：tooltip 明细 / 拦截页、进战斗自动清零的开关、曲线的对数轴与低 DPR 阈值；
读档回调仍是「时间倒退 / 前跳 4 小时」启发式，不是精确识别；
Part 2 的**削弱默认开启（0.23.1：`NERF_ENABLED=true` + `DRYRUN=false`），但要装了组件 2**——
0.27.0 起 `install()` 读不到 `override/gsnerf.2da` 就把 `NERF_ENABLED` 关掉（只装组件 1 = 纯统计）；
想只观察就 `gscs.NERF_DRYRUN = true`，`NERF` 行会落 `gsCombatStats.log`。
治疗入账自 0.8.2 起默认开启（见 2.2.2）；面板五视图 / 排序 / 下钻 / 分人曲线单幅 + 图例点选（0.18.3）
与中英双语 + 帮助页（0.17.0）均已落地，见 §2.6 / §2.6.2。

> **Panel 生命周期（2026-12-04）**：面板现在是三层收法——`WORLD_ACTIONBAR.onClose`
> 主路径（HUD 一收就跟着收）+ `EEex_GameState_AddDestroyedListener` 兜底 +
> `AddInitializedListener` 清新会话脏栈。原因见 §2.6。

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
7a. **身份字段**（按 F9 的「队伍身份」行核对，schema 3 的验收项）：① 拖拽调换头像后 `pidx/cidx` 变、
   `tag/uuid` 不变；② **存盘 → 读档**后 `uuid` 仍相同（UUID 当主键的前提）；③ 踢一个人再招回来，
   `tag` 是否仍是同一个（不同则他从 0 重新计数，不会串到别人）；④ 队员的 `m_resref` 预期恒为
   `CHARBASE`（已实测），若某个角色不是，说明它没走 GAM 重建路径。
7b. **换位/离队后的归属**：A 打一场 → 把 A 和 B 换位 → 再打一场，两人累计应各归各位；
   踢掉 B 再招回，B 的累计应还在、并能继续加。
7c. **只显示在队**：B 离队时面板不显示 B 的行；招回后行恢复、数字连续。
7d. **同 tag 冲突**（UUID 缺失才会发生）：确认碰撞检测打警告并加 `_<slot>` 后缀，不能把两人的伤害并成一行。
7e. **承伤两桶 + 召唤物承伤**：木桩战里分别吃 ①四种物理武器（钝/刺/斩/远程）②火球 ③纯粹伤害
   ④带元素附加的武器，核对 F9 的 `phys` / `magic` 两列；再让一只**队员的召唤物**挨打，
   确认它的伤害只进「召唤物承伤」总数、**不**进主人的 phys/magic，也不进队员承伤；
   同时确认 Stoneskin 吃掉的不计、负伤害（治疗/抗性 >100%）不进承伤；敌方召唤物挨打不计。
7f. **治疗**（`HEAL_ACCOUNT` 自 0.8.2 起默认开；要复核就先临时改 `false` 只看 `HL` 日志）：
   ①A 治疗自己/队友 → 记在 A 的「给队伍」，B 的「被治疗」同步涨；
   ②A 的召唤物治疗队友 → 记在 A 名下；③治疗友军 NPC/召唤物 → 进 A 的「其他」；
   ④满血再治疗 → 只记有效部分（0 或不足）；⑤喝药水/再生 → 确认 `srcType` 与 `srcId` 指向谁
   （决定要不要把「药水自愈」从「给队伍」里剥出来）；⑥群体治疗多个队友 → 每个目标各记一次，
   不重复也不漏；⑦施法者中途死亡/离场 → 不崩、`srcId` 反查不到时只落到 `hlr`。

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
17. **帧率无关性**（0.26.0 的时间轴缩放）：把 `Program Options / Maximum Frame Rate` 分别设成
   30 与 60，各打一场同样的木桩——日志里的 `时钟比例 … ticks/s` 应分别约 900 / 1800，
   `DEBUG_BATTLE` 的 `时长=…s 墙钟=…s` 与 DPR 两条应当一致（改帧率后重开游戏，别只改选项）。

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
| 治疗不走伤害钩子 | `ni info SPPR103.SPL` / `POTN52.ITM` → opcode 17；`CGameEffectHeal::ApplyEffect`（2.6.6.0 `0x1401B4ED0` / 2.7.3.0 `0x1401B50E0`）`add word ptr [rsi+0x57C], dx` |
| 治疗钩子两版本挂点 | 入口签名 `40 53 55 56 57 …`（5 字节窗口）；出口 `mov dword ptr [rbp+0x114], 1`（2.6 `0x1401B52B4` / 2.7 `0x1401B54C4`），字节 `c7 85 14 01 00 00 01 00 00 00` |
| 治疗钩子的入口参数 | `0x1401B4F04 mov rsi, rdx`（`rcx` = effect、`rdx` = 目标 sprite）；来源字段 `+0x110 / +0x90 / +0x94` |
| EEex 没有治疗钩子 | `InfinityLoader.db` 全表无 `Heal`；只有 `OnDamageEffect*` 两条 Lua 钩子 |
| 替代（仅接收端） | `EEex_Opcode_AddListsResolvedListener`（`EEex_Opcode.lua:19`）只回传 `sprite`，拿不到 effect |
| 召唤物归属现成用法 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Marshal.lua:33-40`（`EEex_AIBase_AddScriptingObjectUpdatedListener` + `SUMMONED_BY`） |
| stutter 阈值 | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_StutterDetector.lua:69-90` |
| UI 每帧回调先例 | `bg-eeex-buffbot/buffbot/BuffBot.menu:30-40`、`BfBotExe.lua:2316-2330` |
| 队员槽位判定先例 | `bg-eeex-buffbot/buffbot/BfBotExe.lua:96`、`:2044`、`:2073` |
| 身份键：`sprite:getUUID()` | `EEex_Sprite.lua:240`（`EEex_Sprite_GetUUID`）；键名如 `u00000017`，30 字符以内 |
| 身份键不能用 `m_resref` | 队员（含主角）实测恒为 `CHARBASE`，见 2.3.1 |
| 队员没有名字 strref | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Sprite.lua:582`（`GetNameRef` 的 `0xFFFFFFFF` 兜底） |
| 显示名取法 | `EEex_Sprite.lua:577`（`m_sName.m_pchData:get()`） |
| 枚举队伍 | `EEex_Sprite.lua:183`（`GetNumCharacters`）、`:195`（`GetInPortrait`） |
| 阳炎爆显示名 strref | `ni tlk-search 阳炎` → `2664` |
| **2.7 函数地址** | `eeex-v1.3.1/EEex/loader/v2.7.3.0/bg2ee/function_names.db` + 本机 `Baldur.exe` 2.7.3.0，汇总见 0.1.1 |
| **2.7 钩子模式命中** | `3881F81000007407` @ `0x1401AD212`；`448964242041FF92E8000000` @ `0x1401AD37A`（`.text` 内各唯一） |
| **2.7 `t()`→`getUiString()` 兼容** | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Fix.lua:300-312` |
| **2.7 菜单 `SDL_Rect` 栈位置差异** | `eeex-v1.3.1/EEex/copy/EEex_scripts/EEex_Menu_Patch.lua:495` |
| **2.7 `DAMAGES.IDS`** | 本机 `ni info DAMAGES.IDS`（13 项，`CRUSHING=0`） |
| **2.7 `CONCENTR.2DA`** | 本机 `ni info CONCENTR.2DA` → `CHECK_MODE 0` |