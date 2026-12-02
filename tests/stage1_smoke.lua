-- 阶段 1 冒烟测试：用桩代替 EEex 引擎侧，验证
--   1) 队员 / 召唤物 / 未知来源的分桶与归属
--   2) 战斗边界（同场累加、超时进上一场、换图丢弃）
--   3) 落盘（gsdmg_*）与读档重载
--   4) 类型映射（含 pure / other / 组合取最低位）
-- 运行（工作区根目录）：
--   C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage1_smoke.lua
--   C:\ProgramData\anaconda3\python.exe -X utf8 tools\luajit_run.py bg-eeex-combat-stats\tests\stage1_smoke.lua

local MOD_LUA = "bg-eeex-combat-stats/gsCombatStats/lua/M_GSCS.lua"

------------------------------------------------------------
-- 桩
------------------------------------------------------------
EEex_Active = true

local output = {}
local realPrint = print
print = function(s) output[#output + 1] = tostring(s) end

local GLOBALS = {}
local G_fail = false
function EEex_GameState_GetGlobalInt(name)
	if G_fail then error("no game") end
	return GLOBALS[name] or 0
end
function EEex_GameState_SetGlobalInt(name, value)
	GLOBALS[name] = value
end

local G_ticks = 1000
function Infinity_GetGameTicks() return G_ticks end

local G_area = "AR0001"
local G_song = 0
local G_enemy = 0
function EEex_Area_GetVisible()
	return {
		m_resref = { get = function() return G_area end },
		m_nBattleSongCounter = G_song,
		m_nEnemyCountLast = G_enemy,
	}
end

function EEex_Sprite_GetPortraitIndex(sprite) return sprite.slot end

local G_objects = {}
function EEex_GameObject_Get(id) return G_objects[id] end
function EEex_GameObject_IsSprite(obj, allowDead) return obj ~= nil and obj.isSprite ~= false end

local origCalls = { start = 0, done = 0 }
EEex_Sprite_Hook_OnDamageEffectStartingCalculations = function() origCalls.start = origCalls.start + 1 end
EEex_Sprite_Hook_OnDamageEffectDone = function() origCalls.done = origCalls.done + 1 end
EEex_Sprite_Hook_OnLoadConcentrationCheckMode = function() end

local listeners = {}
EEex_Menu_AddAfterMainFileLoadedListener = function(fn) listeners.ui = fn end
EEex_Key_AddPressedListener = function(fn) listeners.key = fn end
EEex_GameState_AddDestroyedListener = function(fn) listeners.destroyed = fn end

SDL_Keycode = { SDLK_F9 = 0x40000042 }

------------------------------------------------------------
-- 载入被测脚本并触发 UI 载入回调
------------------------------------------------------------
dofile(MOD_LUA)

assert(listeners.ui, "应注册 UI 载入回调")
listeners.ui()

local gs = gsCombatStats
assert(gs.installed == true, "钩子未安装")
assert(gs.gateActive == true, "闸门未打开")

------------------------------------------------------------
-- 假对象
------------------------------------------------------------
local IDX = { crushing = 1, acid = 2, cold = 3, electricity = 4, fire = 5, piercing = 6,
	poison = 7, magic = 8, missile = 9, slashing = 10, magicfire = 11, magiccold = 12,
	stunning = 13, pure = 14, other = 15 }

local function makeRes(name) return { get = function() return name end } end

local function makeEffect(t)
	return {
		m_dWFlags      = t.flags or 0,
		m_numDice      = t.nd or 0,
		m_diceSize     = t.ds or 0,
		m_effectAmount = t.amt or 0,
		m_sourceType   = t.srcType or 0,
		m_sourceRes    = makeRes(t.res or ""),
	}
end

local function makeSprite(slot, hp) return { slot = slot, m_baseStats = { m_hitPoints = hp } } end

local function makeSummon(ownerId, hp)
	return {
		slot = -1,
		isSprite = true,
		m_baseStats = { m_hitPoints = hp },
		m_lSummonedBy = { m_Instance = ownerId },
	}
end

local function hit(effect, src, dst, hpAfter, amountAfter)
	EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effect, src, dst)
	dst.m_baseStats.m_hitPoints = hpAfter
	if amountAfter then effect.m_effectAmount = amountAfter end
	EEex_Sprite_Hook_OnDamageEffectDone(effect, src, dst)
end

local failures = {}
local function expect(name, cond, detail)
	if not cond then failures[#failures + 1] = name .. (detail and ("：" .. detail) or "") end
end

local function has(needle)
	for _, line in ipairs(output) do
		if line:find(needle, 1, true) then return true end
	end
	return false
end

------------------------------------------------------------
-- 1) 队员 0 打敌人：fire 30
------------------------------------------------------------
local enemy1 = makeSprite(-1, 100)
local hero0 = makeSprite(0, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 30 }), hero0, enemy1, 70)

local function S() return gsCombatStats_GetStats() end
expect("队员0 fire=30", S().acc[0][IDX.fire] == 30, tostring(S().acc[0][IDX.fire]))
expect("本场 fire=30", S().cur[0][IDX.fire] == 30, tostring(S().cur[0][IDX.fire]))
expect("战斗已开始", S().battle.active == true)
expect("战斗事件数 1", S().battle.events == 1, tostring(S().battle.events))

------------------------------------------------------------
-- 2) 队员 0 的召唤物打敌人：magic 12
------------------------------------------------------------
G_ticks = 1010
local owner0 = makeSprite(0, 100)
owner0.isSprite = true
G_objects[77] = owner0
local pet = makeSummon(77, 50)
local enemy2 = makeSprite(-1, 100)
hit(makeEffect({ flags = 64 * 65536, amt = 12 }), pet, enemy2, 88)

expect("召唤物 magic=12", S().accSummon[IDX.magic] == 12, tostring(S().accSummon[IDX.magic]))
expect("召唤物归属 slot0", S().accSummonBy[0][IDX.magic] == 12, tostring(S().accSummonBy[0][IDX.magic]))
expect("队员0 magic 未变", S().acc[0][IDX.magic] == 0, tostring(S().acc[0][IDX.magic]))

------------------------------------------------------------
-- 3) 敌人打队员 2：只续战斗，不入队员输出
------------------------------------------------------------
G_ticks = 1020
local hero2 = makeSprite(2, 80)
local enemy3 = makeSprite(-1, 100)
hit(makeEffect({ flags = 0, amt = 5 }), enemy3, hero2, 75)

expect("队员2 无输出", S().acc[2][IDX.crushing] == 0, tostring(S().acc[2][IDX.crushing]))
expect("战斗事件数 3", S().battle.events == 3, tostring(S().battle.events))

------------------------------------------------------------
-- 4) 无伤害超过 90 s，且引擎没有「还在打」信号：本场进上一场，再开新场
------------------------------------------------------------
G_ticks = 4000   -- 距上次事件 2980 tick > 2700（90 s）
local enemy4 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 11 }), hero0, enemy4, 89)

expect("累计累加 41", S().acc[0][IDX.fire] == 41, tostring(S().acc[0][IDX.fire]))
expect("上一场 fire=30", S().last[0][IDX.fire] == 30, tostring(S().last[0][IDX.fire]))
expect("本场重新计数 11", S().cur[0][IDX.fire] == 11, tostring(S().cur[0][IDX.fire]))
expect("战斗计数 >= 2", gs.counters.battles >= 2, tostring(gs.counters.battles))

------------------------------------------------------------
-- 5) 换图：丢弃本场（不污染上一场）
------------------------------------------------------------
G_ticks = 4010
G_area = "AR0002"
local enemy5 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 7 }), hero0, enemy5, 93)

expect("换图后上一场仍是 30", S().last[0][IDX.fire] == 30, tostring(S().last[0][IDX.fire]))
expect("换图后本场只有 7", S().cur[0][IDX.fire] == 7, tostring(S().cur[0][IDX.fire]))
expect("累计 48", S().acc[0][IDX.fire] == 48, tostring(S().acc[0][IDX.fire]))

------------------------------------------------------------
-- 6) 落盘 + 读档重载（时间倒退）
------------------------------------------------------------
G_ticks = 4500
local enemy6 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 3 }), hero0, enemy6, 97)
expect("落盘键存在", GLOBALS["gsdmg_0_" .. IDX.fire] == 51, tostring(GLOBALS["gsdmg_0_" .. IDX.fire]))

------------------------------------------------------------
-- 6b) 无伤害超过 90 s，但引擎战斗计数 > 0：续场，不切
------------------------------------------------------------
G_ticks = 7500
G_song = 1
local enemy6b = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), hero0, enemy6b, 96)
expect("续场后上一场仍是 30", S().last[0][IDX.fire] == 30, tostring(S().last[0][IDX.fire]))
expect("续场后本场累加到 14", S().cur[0][IDX.fire] == 14, tostring(S().cur[0][IDX.fire]))

------------------------------------------------------------
-- 6c) 计数归零后再超时：这时才切场
------------------------------------------------------------
G_ticks = 10600
G_song = 0
local enemy6c = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 6 }), hero0, enemy6c, 94)
expect("切场后上一场 14", S().last[0][IDX.fire] == 14, tostring(S().last[0][IDX.fire]))
expect("切场后本场 6", S().cur[0][IDX.fire] == 6, tostring(S().cur[0][IDX.fire]))
expect("累计 61", S().acc[0][IDX.fire] == 61, tostring(S().acc[0][IDX.fire]))

GLOBALS["gsdmg_0_" .. IDX.fire] = 999   -- 模拟“另一份存档”的累计
G_ticks = 0                              -- 时间倒退 → 读档
local enemy7 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 1 }), hero0, enemy7, 99)
expect("读档后从 GAM 重载", S().acc[0][IDX.fire] == 1000, tostring(S().acc[0][IDX.fire]))
expect("读档清空上一场", S().last[0][IDX.fire] == 0, tostring(S().last[0][IDX.fire]))

------------------------------------------------------------
-- 7) 类型映射：pure / other / 组合取最低位
------------------------------------------------------------
G_ticks = 10
local e8 = makeSprite(-1, 100)
hit(makeEffect({ flags = 0xFFFF * 65536, amt = 4 }), hero0, e8, 96)
expect("pure=4", S().acc[0][IDX.pure] == 4, tostring(S().acc[0][IDX.pure]))

G_ticks = 20
local e9 = makeSprite(-1, 100)
hit(makeEffect({ flags = 0x1000 * 65536, amt = 2 }), hero0, e9, 98)
expect("other=2", S().acc[0][IDX.other] == 2, tostring(S().acc[0][IDX.other]))

G_ticks = 30
local e10 = makeSprite(-1, 100)
hit(makeEffect({ flags = (8 + 16) * 65536, amt = 6 }), hero0, e10, 94)
expect("组合按 fire 归档", S().acc[0][IDX.fire] == 1006, tostring(S().acc[0][IDX.fire]))

G_ticks = 200
local e11 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 5 }), hero0, e11, 95)
expect("再次落盘", GLOBALS["gsdmg_0_" .. IDX.fire] == 1011, tostring(GLOBALS["gsdmg_0_" .. IDX.fire]))
expect("pure 落盘", GLOBALS["gsdmg_0_" .. IDX.pure] == 4, tostring(GLOBALS["gsdmg_0_" .. IDX.pure]))

------------------------------------------------------------
-- 8) 会话销毁：内存清零，下次事件从 GAM 重载
------------------------------------------------------------
assert(listeners.destroyed, "应注册销毁监听")
listeners.destroyed()
expect("销毁后 loaded 复位", S().meta.loaded == false)

G_ticks = 210
local e12 = makeSprite(-1, 100)
hit(makeEffect({ flags = 8 * 65536, amt = 2 }), hero0, e12, 98)
expect("重载后 1013", S().acc[0][IDX.fire] == 1013, tostring(S().acc[0][IDX.fire]))

------------------------------------------------------------
-- 9) F9 快照
------------------------------------------------------------
output = {}
listeners.key(0x40000042)
expect("快照标题", has("累计（存档"))
expect("快照含会话行", has("本次会话"))
expect("快照含 pure", has("pure=4"))
expect("快照含召唤物", has("召唤物合计"))

------------------------------------------------------------
-- 10) 没有会话（主菜单/未进游戏）时 F9 不炸、不污染 loaded
------------------------------------------------------------
listeners.destroyed()
G_fail = true
output = {}
gsCombatStats_Dump()
expect("无 GAM 提示", has("没有可读的 GAM"))
expect("仍保持未加载", S().meta.loaded == false)
G_fail = false

------------------------------------------------------------
-- 结果
------------------------------------------------------------
if #failures > 0 then
	io.stderr:write("FAIL (" .. #failures .. ")\n")
	for _, f in ipairs(failures) do io.stderr:write("  - " .. f .. "\n") end
	os.exit(1)
end

realPrint("ALL PASS (battles=" .. gs.counters.battles .. ", events=" .. gs.counters.events .. ")")