-- 阶段 2 冒烟测试：验证削弱判定层（不依赖游戏，纯标量）
--   R1 白名单 / R2 百分比归一 / R3 数值上限 / R4 观察模式
--   以及「APPLY 时真的改写 effect」的接线
-- 运行（工作区根目录）：
--   C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage2_smoke.lua
--   dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage2_smoke.lua

local MOD_LUA = "bg-eeex-combat-stats/gsCombatStats/lua/M_GSCS.lua"

------------------------------------------------------------
-- 桩（只覆盖 dofile 与 install 所需，不装治疗钩子）
------------------------------------------------------------
EEex_Active = true

local output = {}
local realPrint = print
print = function(s) output[#output + 1] = tostring(s) end

local GLOBALS = {}
function EEex_GameState_GetGlobalInt(name) return GLOBALS[name] or 0 end
function EEex_GameState_SetGlobalInt(name, value) GLOBALS[name] = value end

function Infinity_GetGameTicks() return 1000 end
function EEex_Area_GetVisible()
	return { m_resref = { get = function() return "AR0001" end },
		m_nBattleSongCounter = 0, m_nEnemyCountLast = 0 }
end

function EEex_Sprite_GetPortraitIndex(sprite) return sprite.slot end
function EEex_Sprite_GetNumCharacters() return 0 end
function EEex_Sprite_GetInPortrait() return nil end
function EEex_Sprite_GetCharacterIndex(sprite) return sprite.slot end
function EEex_Sprite_GetName(sprite) return sprite.name or "?" end
function EEex_ToHex(n) return string.format("%X", n % 0x100000000) end

local objects = {}
function EEex_GameObject_Get(id) return objects[id] end
function EEex_GameObject_IsSprite(o) return o ~= nil and o.isSprite == true end

EEex_Sprite_Hook_OnDamageEffectStartingCalculations = function() end
EEex_Sprite_Hook_OnDamageEffectDone = function() end
EEex_Sprite_Hook_OnLoadConcentrationCheckMode = function() end

local listeners = {}
EEex_Menu_AddAfterMainFileLoadedListener = function(fn) listeners.ui = fn end
function EEex_Menu_LoadFile() return true end
function Infinity_PushMenu() return true end
function Infinity_PopMenu() return true end
function Infinity_IsMenuOnStack() return false end
function EEex_Menu_Find() return nil end
function EEex_Menu_GetItemFunction() return nil end
function EEex_Menu_SetItemFunction() end
function EEex_Key_AddPressedListener() end
function EEex_GameState_AddDestroyedListener() end
function EEex_GameState_AddInitializedListener() end

function EEex_Label(name)
	if name == "Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations" then return 0x1401AD24A end
	if name == "Hook-CGameEffectDamage::ApplyEffect()-OnDone" then return 0x1401AD391 end
	return 0
end
function EEex_ReadU8() return 0xCC end

SDL_Keycode = { SDLK_F8 = 0x40000041, SDLK_F9 = 0x40000042, SDLK_F10 = 0x40000043 }

------------------------------------------------------------
-- 载入被测脚本（不触发 ui()，先测纯函数）
------------------------------------------------------------
dofile(MOD_LUA)

local gs = gsCombatStats
gs.LOG_FILE = false
gs.HEAL_HOOK = false
gs.HEAL_EXIT_HOOK = false
-- R3 的绝对值固定成 200，方便算 cap；「安装期读 gsnerf.2da」另有用例
gs.NERF_ABS_CAP = 200

------------------------------------------------------------
-- 断言
------------------------------------------------------------
local failures, checks = 0, 0
local function eq(actual, expected, label)
	checks = checks + 1
	if actual ~= expected then
		failures = failures + 1
		realPrint(string.format("FAIL %s: got %s want %s", label, tostring(actual), tostring(expected)))
	end
end

local NOOP, OBSERVE, APPLY = gs.NERF_NOOP, gs.NERF_OBSERVE, gs.NERF_APPLY
-- 第 8 个参数 hp 保留在调用形式里（历史断言都带它），但判定层 0.23.0 起不再读目标最大 HP。
-- slotNum：0 = 物品/法术/EFF 带来的效果；-1 = CGameSprite::Damage 现场拼的基础武器伤害。
local function call(mode, typeBits, amt, nd, ds, res, srcType, hp, inScope, allow, dry)
	return gsCombatStats_NerfClassify(mode, typeBits, amt, nd, ds, res, srcType, 0, inScope, allow, dry)
end
-- 只用于「基础武器伤害签名」的用例：slotNum 显式传
local function callWeapon(mode, typeBits, amt, nd, ds, res, srcType, slotNum, inScope, allow, dry)
	return gsCombatStats_NerfClassify(mode, typeBits, amt, nd, ds, res, srcType, slotNum, inScope, allow, dry)
end

------------------------------------------------------------
-- R1 白名单
------------------------------------------------------------
local allow = { SPPR101 = true }
local act, flags, amt, nd, why, cap, raw

act, _, _, _, why = call(2, 8, 500, 0, 0, "SPPR101", 1, 100, true, allow)
eq(act, NOOP, "白名单：不动")
eq(why, "allow", "白名单：reason")

act = call(2, 8, 500, 0, 0, "sppr101", 1, 100, true, allow)
eq(act, NOOP, "白名单：大小写不敏感")

act, _, _, _, why = call(2, 8, 500, 0, 0, "SPPR101", 1, 100, false)
eq(act, NOOP, "范围外优先于白名单")
eq(why, "outside", "范围外 reason")

-- 白名单补充匹配 m_res/m_res2/m_res3：EFF 伤害没有 m_sourceRes 时靠它命中
act, _, _, _, why = gsCombatStats_NerfClassify(0, 5, 1000, 0, 0, "", 0, 0, true, allow, true, "SPPR101")
eq(act, NOOP, "白名单 m_res：不动")
eq(why, "allow", "白名单 m_res reason")

act, _, _, _, why = gsCombatStats_NerfClassify(0, 5, 1000, 0, 0, "", 0, 0, true, allow, true, "sppr101")
eq(act, NOOP, "白名单 m_res：大小写不敏感")

------------------------------------------------------------
-- R1b 伤害签名白名单：EFF 伤害没有 resref，按 (类型/固定值/骰数/骰面) 认
--   实测样本：阳炎爆对不死 amt=1000 dice=14x6 dtype=64(magic)，随机一条 EFF 伤害
------------------------------------------------------------
local _, sig = gsCombatStats_NerfAddRow(nil, nil, "*", "64", "1000", "14", "6")
eq(#sig, 1, "签名：一行 → 一条规则")
eq(sig[1].t, 64, "签名：DTYPE")
eq(sig[1].a, 1000, "签名：AMOUNT")
eq(sig[1].n, 14, "签名：NDICE")
eq(sig[1].d, 6, "签名：DSIZE")

act, _, _, _, why = gsCombatStats_NerfClassify(0, 64, 1000, 14, 6, "", 0, 0, true, allow, false, "", sig)
eq(act, NOOP, "签名：命中 → 不动")
eq(why, "sig", "签名：reason")

-- 通配：只写类型 → 所有魔法伤害都放行
local _, sigT = gsCombatStats_NerfAddRow(nil, nil, "*", "64", "*", "*", "*")
act, _, _, _, why = gsCombatStats_NerfClassify(0, 64, 777, 0, 0, "", 0, 0, true, allow, false, "", sigT)
eq(why, "sig", "签名：单字段通配命中")

-- 没写 DTYPE 的规则只认数值（类型不参与）
local _, sigA = gsCombatStats_NerfAddRow(nil, nil, "*", "*", "1000", "14", "6")
act, _, _, _, why = gsCombatStats_NerfClassify(0, 8, 1000, 14, 6, "", 0, 0, true, allow, false, "", sigA)
eq(why, "sig", "签名：不写 DTYPE 时类型通配")

-- 不命中：数值/类型差一点就照削
act, _, _, _, why = gsCombatStats_NerfClassify(0, 64, 999, 14, 6, "", 0, 0, true, allow, false, "", sig)
eq(why, "cap", "签名：AMOUNT 差 1 不命中")
act, _, _, _, why = gsCombatStats_NerfClassify(0, 32, 1000, 14, 6, "", 0, 0, true, allow, false, "", sig)
eq(why, "cap", "签名：DTYPE 不同不命中")

-- 全 * 的行不算规则（否则等于全都放行）
local _, sigEmpty = gsCombatStats_NerfAddRow(nil, nil, "*", "*", "*", "*", "*")
eq(#sigEmpty, 0, "签名：全通配行被丢弃")
-- 名字规则优先：写了 resref 就只当名字规则
local _, sigBoth = gsCombatStats_NerfAddRow(nil, nil, "SPPR707", "64", "1000", "14", "6")
eq(#sigBoth, 0, "签名：同时写了 resref → 只算名字规则")

-- 文本解析（io 兜底）也能拆出签名，且行内注释不影响
local tsig = {}
local tset = gsCombatStats_NerfParseAllow("2DA V1.0\n*\n        RESREF   DTYPE   AMOUNT   NDICE   DSIZE\n" ..
	"0       SPPR707  *       *        *       *\n" ..
	"1       *        64      1000     14      6\n" ..
	"2       *        *       *        *       *\n", tsig)
eq(tset.SPPR707, true, "签名文本：名字列")
eq(#tsig, 1, "签名文本：一条签名规则")
eq(tsig[1].a, 1000, "签名文本：AMOUNT")

eq(gsCombatStats_NerfParseAllow(nil, nil) ~= nil, true, "签名文本：非字符串返回空表")

------------------------------------------------------------
-- 基础武器伤害（含背刺）豁免：无 resref + 无骰 + slotNum<0
--   2026-12-10 实测签名：背刺 slotNum=-1 / dice=0x0；UNDDEATH.EFF 的 1000 点是 slotNum=0 / 14x6
------------------------------------------------------------
act, _, amt, _, why = callWeapon(0, 5, 500, 0, 0, "", 0, -1, true, nil, true)
eq(act, NOOP, "背刺签名：豁免")
eq(why, "weapon", "背刺签名 reason")
eq(amt, 500, "背刺签名：数值原样")

-- 无 resref，但带骰子 → 不是基础武器伤害，照削
act, _, amt, nd, why, cap = callWeapon(0, 5, 0, 50, 10, "", 0, -1, true, nil, true)
eq(act, OBSERVE, "无 resref 有骰：照削")
eq(nd, 20, "无 resref 有骰：缩骰到 cap")
eq(why, "cap", "无 resref 有骰 reason")

-- 无 resref、无骰，但 slotNum=0（EFF 带来的）→ 照削
act, _, amt, _, why = callWeapon(0, 5, 1000, 0, 0, "", 0, 0, true, nil, true)
eq(act, OBSERVE, "slotNum=0：照削")
eq(amt, 200, "slotNum=0：夹到 cap")

-- 带 resref 的物理伤害（法术）→ 照削，不看 slotNum
act, _, amt, _ = callWeapon(0, 5, 1000, 0, 0, "SPPR999", 0, -1, true, nil, true)
eq(amt, 200, "有 resref：照削")

act, _, amt, _, why = call(0, 5, 50, 0, 0, "", 0, 100, true)
eq(act, NOOP, "无来源未超：不动")
eq(why, "ok", "无来源未超 reason")

------------------------------------------------------------
-- R3 数值上限
------------------------------------------------------------
act, flags, amt, _, why, cap = call(0, 5, 100, 0, 0, "SPPR201", 1, 100, true)
eq(act, NOOP, "普通不超：不动")
eq(why, "ok", "普通不超 reason")
eq(amt, 100, "普通不超：数值不变")

-- 绝对值 200 小于 3×100=300
act, _, amt, _, why, cap = call(0, 5, 500, 0, 0, "SPPR201", 1, 100, true, nil, false)
eq(act, APPLY, "夹数值：APPLY")
eq(amt, 200, "夹数值：绝对上限 200")
eq(cap, 200, "夹数值：cap")
eq(why, "cap", "夹数值 reason")

-- 上限与目标最大 HP 无关（「3×最大 HP」的相对上限 0.23.0 已去掉）
act, _, amt, _, why, cap = call(0, 5, 500, 0, 0, "SPPR201", 1, 20, true, nil, true)
eq(act, OBSERVE, "低 HP 目标：OBSERVE")
eq(amt, 200, "低 HP 目标：仍按绝对上限")
eq(cap, 200, "低 HP 目标：cap")

-- 先缩骰数：100 + 20×10 = 300 > 200 → 骰数 10
act, _, amt, nd = call(0, 5, 100, 20, 10, "SPPR201", 1, 100, true, nil, true)
eq(amt, 100, "缩骰数：数值保留")
eq(nd, 10, "缩骰数：20→10")
eq(amt + nd * 10, 200, "缩骰数：raw 正好等于 cap")

-- (cap - 数值) 为负：先把骰数归零，再把数值夹到 cap
act, _, amt, nd = call(0, 5, 500, 10, 10, "SPPR201", 1, 100, true, nil, true)
eq(amt, 200, "数值已超上限：夹到 cap")
eq(nd, 0, "数值已超上限：骰数归零")

-- 目标最大 HP 传 0 也不影响：cap 只看绝对上限
act, _, amt, _, _, cap = call(0, 5, 500, 0, 0, "SPPR201", 1, 0, true, nil, true)
eq(cap, 200, "上限不看目标 HP")

-- sourceType 非 0 也算「来自 effect」
act, _, _, _, why = call(0, 5, 500, 0, 0, "", 2, 100, true, nil, true)
eq(why, "cap", "sourceType 非 0：进 R3")

------------------------------------------------------------
-- R2 百分比归一
------------------------------------------------------------
act, flags, amt, nd, why = call(2, 8, 15, 0, 0, "SPPR301", 1, 100, true, nil, true)
eq(act, OBSERVE, "百分比：OBSERVE")
eq(flags, 8 * 65536, "百分比：清掉模式位")
eq(amt, 15, "百分比：15% → 15 点")
eq(why, "pct", "百分比 reason")

-- 归一后仍超上限
act, flags, amt, _, why = call(3, 5, 500, 0, 0, "SPPR301", 1, 100, true, nil, true)
eq(why, "pct+cap", "百分比+上限 reason")
eq(flags, 5 * 65536, "百分比+上限：模式位已清")
eq(amt, 200, "百分比+上限：夹到 cap")

-- 系数
gs.NERF_PCT_COEF = 2
act, _, amt = call(2, 8, 15, 0, 0, "SPPR301", 1, 100, true, nil, true)
eq(amt, 30, "百分比系数 2：15→30")
gs.NERF_PCT_COEF = 1

-- mode 4 不是百分比语义：不归一，只走 R3
act, flags, amt, _, why = call(4, 5, 500, 0, 0, "SPPR301", 1, 100, true, nil, true)
eq(flags, 5 * 65536 + 4, "mode 4：flags 原样")
eq(why, "cap", "mode 4：只走 R3")
eq(amt, 200, "mode 4：仍夹数值")

-- mode 1（Set to Value，处决/设血）：不换算原值，统一成固定伤害
act, flags, amt, nd, why = call(1, 5, 1, 3, 6, "SPPR401", 1, 100, true, nil, true)
eq(act, OBSERVE, "mode 1：OBSERVE")
eq(flags, 5 * 65536, "mode 1：模式位被清")
eq(amt, 200, "mode 1：固定 200 点伤害")
eq(nd, 0, "mode 1：骰数归零")
eq(why, "setval", "mode 1 reason")

-- mode 1 也受 R3 约束：把绝对上限临时压到 120
gs.NERF_ABS_CAP = 120
act, _, amt, _, why, cap = call(1, 5, 1, 0, 0, "SPPR401", 1, 100, true, nil, true)
eq(act, OBSERVE, "mode 1 + 低上限：OBSERVE")
eq(amt, 120, "mode 1 + 低上限：夹到 cap")
eq(cap, 120, "mode 1 + 低上限：cap")
eq(why, "setval+cap", "mode 1 + 低上限 reason")
gs.NERF_ABS_CAP = 200

-- 可通过 NERF_SETVAL_DAMAGE 改固定值
gs.NERF_SETVAL_DAMAGE = 120
act, _, amt = call(1, 5, 1, 0, 0, "SPPR401", 1, 100, true, nil, true)
eq(amt, 120, "mode 1：固定值可配置")
gs.NERF_SETVAL_DAMAGE = 200

-- 纯骰子伤害：amt=0，30×10=300 → 骰数 20
act, _, amt, nd = call(0, 5, 0, 30, 10, "SPPR201", 1, 100, true, nil, true)
eq(amt, 0, "纯骰子：数值 0")
eq(nd, 20, "纯骰子：骰数 30→20")

------------------------------------------------------------
-- 白名单 2DA 解析
------------------------------------------------------------
local set = gsCombatStats_NerfParseAllow(
	"2DA V1.0\n*\n        RESREF\n0       SPPR101\n1       sppr102  // 阳炎爆\n2       -1\n3       A\n4       TOOLONGXX\n")
eq(set.SPPR101, true, "2DA：正常行")
eq(set.SPPR102, true, "2DA：小写转大写 + 行内注释")
eq(set.A, true, "2DA：短名")
eq(set.TOOLONGX, true, "2DA：截到 8 字符")
eq(set["*"], nil, "2DA：默认值行跳过")
eq(set["-1"], nil, "2DA：-1 跳过")
eq(set.RESREF, nil, "2DA：列头跳过")

eq(gsCombatStats_NerfParseAllow(nil) ~= nil, true, "2DA：非字符串返回空表")

------------------------------------------------------------
-- 白名单读取：EEex API 优先 / 两者都没有
------------------------------------------------------------
local fakeRows = { "SPPR101", " sppr102 ", "*", "-1", "TOOLONGXX" }
EEex_Resource_Load2DA = function(resref)
	if resref ~= "GSDMG_OK" then return nil end
	return {
		getDimensions = function() return 2, #fakeRows end,
		getAtPoint = function(_, col, row) return fakeRows[row + 1] end,
	}
end
local apiList = gsCombatStats_NerfLoadAllow()
eq(apiList.SPPR101, true, "白名单 API：正常行")
eq(apiList.SPPR102, true, "白名单 API：去空白 + 转大写")
eq(apiList.TOOLONGX, true, "白名单 API：截到 8 字符")
eq(apiList["*"], nil, "白名单 API：跳过 *")
eq(apiList["-1"], nil, "白名单 API：跳过 -1")
eq(gs.allowVia, "eeex", "白名单 API：来源 eeex")

-- 5 列写法（RESREF + 签名列）：EEex API 读到的签名规则也要进 gs.allowSig
local fakeCols = {
	{ "GSDUMMY0", "*", "*", "*", "*" },
	{ "SPPR707", "*", "*", "*", "*" },
	{ "*", "64", "1000", "14", "6" },
}
EEex_Resource_Load2DA = function(resref)
	if resref ~= "GSDMG_OK" then return nil end
	return {
		getDimensions = function() return 6, #fakeCols end,   -- 6 = 5 列 + 行标签
		getAtPoint = function(_, col, row) return fakeCols[row + 1][col + 1] end,
	}
end
local apiList2 = gsCombatStats_NerfLoadAllow()
eq(apiList2.SPPR707, true, "白名单 API 5 列：名字列")
eq(#gs.allowSig, 1, "白名单 API 5 列：签名列")
eq(gs.allowSig[1].t, 64, "白名单 API 5 列：DTYPE")
eq(gs.allowSig[1].d, 6, "白名单 API 5 列：DSIZE")

EEex_Resource_Load2DA = nil
local savedIO = io
io = nil
local noneList = gsCombatStats_NerfLoadAllow()
eq(next(noneList), nil, "白名单：API/io 都没有 → 空表")
eq(gs.allowVia, "none", "白名单：来源 none")
io = savedIO

------------------------------------------------------------
-- 适用范围：来源是队伍一方、目标不是
------------------------------------------------------------
local heroSprite = { slot = 2, name = "hero" }            -- 队员本人
local foeSprite  = { slot = -1, name = "goblin" }         -- 敌人
local wolfSprite = { slot = -1, name = "wolf", m_lSummonedBy = { m_Instance = 77 } }
local impSprite  = { slot = -1, name = "imp", m_lSummonedBy = { m_Instance = 88 } }
objects[77] = { slot = 2, name = "hero", isSprite = true }      -- 队员的召唤物
objects[88] = { slot = -1, name = "boss", isSprite = true }     -- 敌人的召唤物

eq(gsCombatStats_NerfInScope(heroSprite, foeSprite), true, "范围：队员打敌人")
eq(gsCombatStats_NerfInScope(heroSprite, heroSprite), false, "范围：队员打队员（友伤）不削")
eq(gsCombatStats_NerfInScope(foeSprite, heroSprite), false, "范围：敌人打队员不削")
eq(gsCombatStats_NerfInScope(foeSprite, foeSprite), false, "范围：敌人打敌人不削")
eq(gsCombatStats_NerfInScope(wolfSprite, foeSprite), true, "范围：队员召唤物打敌人")
eq(gsCombatStats_NerfInScope(impSprite, foeSprite), false, "范围：敌人召唤物不算")
eq(gsCombatStats_NerfInScope(nil, foeSprite), false, "范围：无来源不算")
eq(gsCombatStats_NerfInScope(heroSprite, nil), true, "范围：目标未知按敌对待")

------------------------------------------------------------
-- R4 与接线：APPLY 才写 effect
------------------------------------------------------------
gs.NERF_ENABLED = true
gs.NERF_DRYRUN = false
listeners.ui()

-- 组件 2 的安装标记是 gsnerf.2da：桩里没有，install() 应该把削弱关掉
-- （「只装组件 1 = 纯统计」）。下面的接线用例要真削，显式再打开。
eq(gs.nerfCapVia, "default", "安装：桩里没有 gsnerf.2da → 上限来源 default")
eq(gs.NERF_ENABLED, false, "安装：没装组件 2 → 削弱关闭")
gs.NERF_ENABLED = true

local function makeTarget(hp, slot)
	return { slot = slot or -1, name = "goblin",
		m_baseStats = { m_hitPoints = hp, m_maxHitPointsBase = hp } }
end
local function makeEffect(mode, typeBits, amt)
	return {
		m_dWFlags = typeBits * 65536 + mode,
		m_numDice = 0,
		m_diceSize = 0,
		m_effectAmount = amt,
		m_sourceType = 1,
		m_sourceRes = { get = function() return "SPPR999" end },
		m_slotNum = 0,
	}
end

local foe = makeTarget(100, -1)

local eff = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(eff, heroSprite, foe)
eq(eff.m_dWFlags, 8 * 65536, "接线 APPLY：模式位被清")
eq(eff.m_effectAmount, 200, "接线 APPLY：数值被夹")

gs.NERF_DRYRUN = true
local eff2 = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(eff2, heroSprite, foe)
eq(eff2.m_dWFlags, 8 * 65536 + 2, "接线 OBSERVE：不动 flags")
eq(eff2.m_effectAmount, 500, "接线 OBSERVE：不动数值")

-- 敌人打出来的（这里以前会被削，方向修正后不该动）
local eff3 = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(eff3, foeSprite, heroSprite)
eq(eff3.m_dWFlags, 8 * 65536 + 2, "接线：敌人来源不动 flags")
eq(eff3.m_effectAmount, 500, "接线：敌人来源不动数值")

------------------------------------------------------------
-- 计数器
------------------------------------------------------------
eq(gs.nerfCounters.allow >= 2, true, "计数器：白名单命中")
eq(gs.nerfCounters.sig >= 3, true, "计数器：签名命中")
eq(gs.nerfCounters.pct >= 4, true, "计数器：百分比")
eq(gs.nerfCounters.setval >= 3, true, "计数器：设值类")
eq(gs.nerfCounters.cap >= 6, true, "计数器：上限")
eq(gs.nerfCounters.applied >= 1, true, "计数器：应用次数")
eq(gs.nerfCounters.would >= 2, true, "计数器：会改次数")

------------------------------------------------------------
-- R3 上限的安装期配置（override/gsnerf.2da，安装时选 300/400/500）
------------------------------------------------------------
eq(gsCombatStats_NerfParseCap("2DA V1.0\n400\n        CAP\n0       400\n"), 400, "上限 2DA：数据行")
eq(gsCombatStats_NerfParseCap("2DA V1.0\n300\n        CAP\n"), nil, "上限 2DA：只有默认值行 → nil")
eq(gsCombatStats_NerfParseCap(nil), nil, "上限 2DA：非字符串")

EEex_Resource_Load2DA = function(resref)
	if resref ~= "GSNERF" then return nil end
	return { getAtPoint = function() return "500" end }
end
eq(gsCombatStats_NerfLoadCap(), 500, "上限：EEex API 读 500")
eq(gs.NERF_ABS_CAP, 500, "上限：覆盖常量")
eq(gs.nerfCapVia, "eeex", "上限：来源 eeex")

EEex_Resource_Load2DA = nil
io = nil
eq(gsCombatStats_NerfLoadCap(), nil, "上限：API/io 都没有 → nil")
eq(gs.nerfCapVia, "default", "上限：来源 default")
eq(gs.NERF_ABS_CAP, 500, "上限：读不到时保留原值")

io = { open = function()
	return {
		read = function() return "2DA V1.0\n300\n        CAP\n0       300\n" end,
		close = function() end,
	}
end }
eq(gsCombatStats_NerfLoadCap(), 300, "上限：io 文本兜底")
eq(gs.nerfCapVia, "io", "上限：来源 io")
io = savedIO
gs.NERF_ABS_CAP = 200

-- 组件 2 的安装标记：读不到 gsnerf.2da 就关掉削弱（卸掉组件 2 也自动回到纯统计）
gs.NERF_NEED_CAP2DA = true
gs.nerfCapVia, gs.NERF_ENABLED = "default", true
eq(gsCombatStats_NerfGate(), false, "门：没有 gsnerf.2da → 关闭削弱")
eq(gs.NERF_ENABLED, false, "门：NERF_ENABLED 被置 false")
gs.nerfCapVia, gs.NERF_ENABLED = "eeex", true
eq(gsCombatStats_NerfGate(), true, "门：有 gsnerf.2da（eeex）→ 保持开启")
gs.nerfCapVia, gs.NERF_ENABLED = "io", true
eq(gsCombatStats_NerfGate(), true, "门：io 读到也算装了组件 2")
gs.NERF_NEED_CAP2DA = false
gs.nerfCapVia, gs.NERF_ENABLED = "default", true
eq(gsCombatStats_NerfGate(), true, "门：NERF_NEED_CAP2DA=false 时不动开关")
gs.NERF_NEED_CAP2DA = true
gs.NERF_ENABLED = true

------------------------------------------------------------
-- 总开关：关掉后接线完全不碰 effect
------------------------------------------------------------
gs.NERF_ENABLED = false
local effOff = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effOff, heroSprite, foe)
eq(effOff.m_dWFlags, 8 * 65536 + 2, "开关关：flags 不动")
eq(effOff.m_effectAmount, 500, "开关关：数值不动")
gs.NERF_ENABLED = true

------------------------------------------------------------
if failures == 0 then
	realPrint(string.format("ALL PASS (%d checks)", checks))
else
	realPrint(string.format("%d FAIL / %d checks", failures, checks))
	os.exit(1)
end