-- 阶段 0 冒烟测试：用桩代替 EEex 引擎侧，验证
--   1) 两个钩子被包装、原函数仍被调用
--   2) 入口压栈 / 出口弹栈的 HP 差
--   3) mode / 伤害类型位 / source 字段的解析
--   4) 闸门函数名的拼装
-- 运行（工作区根目录）：
--   C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage0_smoke.lua
--   dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage0_smoke.lua

local MOD_LUA = "bg-eeex-combat-stats/gsCombatStats/lua/M_GSCS.lua"

------------------------------------------------------------
-- 桩
------------------------------------------------------------
EEex_Active = true

local output = {}
local realPrint = print
print = function(s) output[#output + 1] = tostring(s) end

local origCalls = { start = 0, done = 0 }
EEex_Sprite_Hook_OnDamageEffectStartingCalculations = function(effect, source, target)
	origCalls.start = origCalls.start + 1
end
EEex_Sprite_Hook_OnDamageEffectDone = function(effect, source, target)
	origCalls.done = origCalls.done + 1
end

local listeners = {}
EEex_Menu_AddAfterMainFileLoadedListener = function(fn) listeners[#listeners + 1] = fn end

local gateArg = nil
EEex_Sprite_Hook_OnLoadConcentrationCheckMode = function(value) gateArg = value end

EEex_Sprite_GetPortraitIndex = function(sprite) return sprite.slot or -1 end

------------------------------------------------------------
-- 载入被测脚本并触发 UI 载入回调
------------------------------------------------------------
dofile(MOD_LUA)

assert(#listeners == 1, "应注册 1 个 UI 载入回调")
listeners[1]()
listeners[1]()   -- 幂等：重复回调不应重复包装

local gs = gsCombatStats
assert(gs.installed == true, "钩子未安装")
assert(gs.gateActive == true, "闸门未打开")
assert(gateArg == "EEex-LuaFunction=gsCombatStats_CheckConcentration",
	"闸门参数不对：" .. tostring(gateArg))
assert(origCalls.start == 0 and origCalls.done == 0, "安装阶段不应调用原钩子")

gs.DEBUG_DAMAGE = true   -- 阶段 1 起默认关闭，这里打开以验证日志字段
gs.NERF_ENABLED = false  -- 削弱层 0.23.1 起默认开启；这里要原始数值（削弱另有 stage2）

------------------------------------------------------------
-- 假对象
------------------------------------------------------------
local function resOf(name) return { get = function() return name end } end

local function makeEffect(t)
	return {
		m_dWFlags      = t.flags or 0,
		m_numDice      = t.nd or 0,
		m_diceSize     = t.ds or 0,
		m_effectAmount = t.amt or 0,
		m_sourceType   = t.srcType or 0,
		m_sourceRes    = resOf(t.res or ""),
	}
end

local function makeSprite(slot, hp) return { slot = slot, m_baseStats = { m_hitPoints = hp } } end

local function resolve(effect, src, dst, hpAfter, amountAfter)
	EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effect, src, dst)
	dst.m_baseStats.m_hitPoints = hpAfter
	if amountAfter then effect.m_effectAmount = amountAfter end   -- 模拟引擎把掷骰结果写回
	EEex_Sprite_Hook_OnDamageEffectDone(effect, src, dst)
end

------------------------------------------------------------
-- 用例
------------------------------------------------------------
local failures = {}

local function expect(name, cond, detail)
	if not cond then failures[#failures + 1] = name .. (detail and ("：" .. detail) or "") end
end

-- 1) 普通武器命中：无类型位（= 破碎）、无 source、HP 64 -> 37（25 + 2）
local src1, dst1 = makeSprite(2, 100), makeSprite(4, 64)
resolve(makeEffect({ flags = 0, amt = 25, nd = 2, ds = 1 }), src1, dst1, 37)

-- 2) 法术：火 8d6，有 source（SPPR304 / type=1），HP 64 -> 37
local src2, dst2 = makeSprite(2, 100), makeSprite(4, 64)
resolve(makeEffect({ flags = 8 * 65536, amt = 0, nd = 8, ds = 6, srcType = 1, res = "SPPR304" }), src2, dst2, 37, 25)

-- 3) 百分比模式 3：数值 15（不是血量），类型 0
local src3, dst3 = makeSprite(2, 100), makeSprite(4, 64)
resolve(makeEffect({ flags = 3, amt = 15, srcType = 1, res = "SPPR999" }), src3, dst3, 54)

-- 4) 多类型位：火+穿刺
local src4, dst4 = makeSprite(2, 100), makeSprite(4, 64)
resolve(makeEffect({ flags = (8 + 16) * 65536, amt = 9 }), src4, dst4, 55)

-- 4b) 纯粹伤害：16 位类型字段全 1（m_dWFlags = 0xFFFF0000）
local src4b, dst4b = makeSprite(2, 100), makeSprite(4, 64)
resolve(makeEffect({ flags = 0xFFFF * 65536, amt = 41 }), src4b, dst4b, 23)

-- 5) 负伤害（抗性 >100%）：HP 反向增加
local src5, dst5 = makeSprite(1, 100), makeSprite(0, 50)
resolve(makeEffect({ flags = 0, amt = -10 }), src5, dst5, 60)

-- 6) 嵌套：先入口 A，再入口 B，出口 B，出口 A
local src6, dst6 = makeSprite(3, 100), makeSprite(5, 80)
local effA = makeEffect({ flags = 0, amt = 5 })
local effB = makeEffect({ flags = 0, amt = 7 })
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effA, src6, dst6)
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effB, src6, dst6)
dst6.m_baseStats.m_hitPoints = 73
EEex_Sprite_Hook_OnDamageEffectDone(effB, src6, dst6)
dst6.m_baseStats.m_hitPoints = 68
EEex_Sprite_Hook_OnDamageEffectDone(effA, src6, dst6)

-- 7) 孤儿出口
EEex_Sprite_Hook_OnDamageEffectDone(makeEffect({}), src6, dst6)

-- 8) 坏字段：effect 为 nil 时应打错误日志，而不是静默失败
EEex_Sprite_Hook_OnDamageEffectStartingCalculations(nil, src6, dst6)

------------------------------------------------------------
-- 断言
------------------------------------------------------------
expect("原入口被调用 9 次", origCalls.start == 9, tostring(origCalls.start))
expect("原出口被调用 9 次", origCalls.done == 9, tostring(origCalls.done))
expect("事件计数 8", gs.counters.events == 8, tostring(gs.counters.events))
expect("孤儿计数 1", gs.counters.orphan == 1, tostring(gs.counters.orphan))
expect("负伤计数 1", gs.counters.negative == 1, tostring(gs.counters.negative))
expect("嵌套计数 1", gs.counters.nested == 1, tostring(gs.counters.nested))
expect("错误计数 1", gs.counters.errors == 1, tostring(gs.counters.errors))

local function has(needle)
	for _, line in ipairs(output) do
		if line:find(needle, 1, true) then return true end
	end
	return false
end

expect("普通武器行", has("dtype=0(crushing) srcType=0 srcRes=[] fromEff=0 amtIn=25 dice=2x1 rawIn=27 amtOut=25 hp=64->37 taken=27 src=2 dst=4"))
expect("火球行", has("mode=0 dtype=8(fire) srcType=1 srcRes=[SPPR304] fromEff=1 amtIn=0 dice=8x6 rawIn=48 amtOut=25 hp=64->37 taken=27"))
expect("模式 3 行", has("mode=3 dtype=0(crushing) srcType=1 srcRes=[SPPR999] fromEff=1 amtIn=15"))
expect("多类型行", has("dtype=24(fire+piercing)"))
expect("纯粹伤害行", has("dtype=65535(pure)"))
expect("负伤行", has("taken=-10"))
expect("嵌套 A 行", has("taken=12 src=3 dst=5 depth=1"))
expect("嵌套 B 行", has("taken=7 src=3 dst=5 depth=2"))
expect("孤儿日志", has("ORPHAN"))
expect("错误日志", has("start 出错"))

if #failures > 0 then
	io.stderr:write("FAIL (" .. #failures .. ")\n")
	for _, f in ipairs(failures) do io.stderr:write("  - " .. f .. "\n") end
	io.stderr:write("--- output ---\n")
	for _, line in ipairs(output) do io.stderr:write(line .. "\n") end
	os.exit(1)
end

realPrint("ALL PASS (" .. gs.counters.events .. " events)")