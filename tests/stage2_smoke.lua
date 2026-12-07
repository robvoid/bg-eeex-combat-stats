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

function EEex_GameObject_Get() return nil end
function EEex_GameObject_IsSprite() return false end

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
local function call(mode, typeBits, amt, nd, ds, res, srcType, hp, inScope, allow, dry)
	return gsCombatStats_NerfClassify(mode, typeBits, amt, nd, ds, res, srcType, hp, inScope, allow, dry)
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

------------------------------------------------------------
-- 基础武器伤害（无 sourceRes / sourceType）跳过 R3
------------------------------------------------------------
act, flags, amt, _, why = call(0, 5, 500, 0, 0, "", 0, 100, true)
eq(act, NOOP, "武器：超上限也不削")
eq(why, "weapon", "武器 reason")
eq(amt, 500, "武器：数值原样返回")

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

-- 相对上限更小：3×20=60
act, _, amt, _, why, cap = call(0, 5, 500, 0, 0, "SPPR201", 1, 20, true, nil, true)
eq(act, OBSERVE, "相对上限：OBSERVE")
eq(amt, 60, "相对上限：3×HP")
eq(cap, 60, "相对上限：cap")

-- 先缩骰数：100 + 20×10 = 300 > 200 → 骰数 10
act, _, amt, nd = call(0, 5, 100, 20, 10, "SPPR201", 1, 100, true, nil, true)
eq(amt, 100, "缩骰数：数值保留")
eq(nd, 10, "缩骰数：20→10")
eq(amt + nd * 10, 200, "缩骰数：raw 正好等于 cap")

-- (cap - 数值) 为负：先把骰数归零，再把数值夹到 cap
act, _, amt, nd = call(0, 5, 500, 10, 10, "SPPR201", 1, 100, true, nil, true)
eq(amt, 200, "数值已超上限：夹到 cap")
eq(nd, 0, "数值已超上限：骰数归零")

-- 没有最大 HP 时只用绝对值
act, _, amt, _, _, cap = call(0, 5, 500, 0, 0, "SPPR201", 1, 0, true, nil, true)
eq(cap, 200, "无最大 HP：仍用绝对上限")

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
	if resref ~= "gsdmg_allow" then return nil end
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

EEex_Resource_Load2DA = nil
local savedIO = io
io = nil
local noneList = gsCombatStats_NerfLoadAllow()
eq(next(noneList), nil, "白名单：API/io 都没有 → 空表")
eq(gs.allowVia, "none", "白名单：来源 none")
io = savedIO

------------------------------------------------------------
-- R4 与接线：APPLY 才写 effect
------------------------------------------------------------
gs.NERF_ENABLED = true
gs.NERF_DRYRUN = false
listeners.ui()

local function makeTarget(hp)
	return { slot = 0, name = "hero", m_baseStats = { m_hitPoints = hp, m_maxHitPointsBase = hp } }
end
local function makeEffect(mode, typeBits, amt)
	return {
		m_dWFlags = typeBits * 65536 + mode,
		m_numDice = 0,
		m_diceSize = 0,
		m_effectAmount = amt,
		m_sourceType = 1,
		m_sourceRes = { get = function() return "SPPR999" end },
	}
end

local dst = makeTarget(100)

local eff = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(eff, nil, dst)
eq(eff.m_dWFlags, 8 * 65536, "接线 APPLY：模式位被清")
eq(eff.m_effectAmount, 200, "接线 APPLY：数值被夹")

gs.NERF_DRYRUN = true
local eff2 = makeEffect(2, 8, 500)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(eff2, nil, dst)
eq(eff2.m_dWFlags, 8 * 65536 + 2, "接线 OBSERVE：不动 flags")
eq(eff2.m_effectAmount, 500, "接线 OBSERVE：不动数值")

------------------------------------------------------------
-- 计数器
------------------------------------------------------------
eq(gs.nerfCounters.allow >= 2, true, "计数器：白名单命中")
eq(gs.nerfCounters.pct >= 4, true, "计数器：百分比")
eq(gs.nerfCounters.cap >= 6, true, "计数器：上限")
eq(gs.nerfCounters.applied >= 1, true, "计数器：应用次数")
eq(gs.nerfCounters.would >= 2, true, "计数器：会改次数")

------------------------------------------------------------
if failures == 0 then
	realPrint(string.format("ALL PASS (%d checks)", checks))
else
	realPrint(string.format("%d FAIL / %d checks", failures, checks))
	os.exit(1)
end