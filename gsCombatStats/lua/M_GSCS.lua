-- gsCombatStats —— 战斗伤害统计 / 超模伤害削弱
-- 阶段 0：只观察。接上 EEex 的两个伤害钩子，把每次伤害打一行日志，不改任何数值。
--
-- 目标版本：BG2EE 2.6.6.0 / 2.7.3.0（验证基线 EEex v1.3.1）
--
-- 加载时机：UI 初始化时由引擎加载 override 里的 M_*.lua，
--           所以本文件顶层只能放纯 Lua；引擎函数一律推迟到
--           EEex_Menu_AddAfterMainFileLoadedListener 的回调里调。

if EEex_Active == false then return end

gsCombatStats = gsCombatStats or {}
local gscs = gsCombatStats

gscs.VERSION = "0.2.0-stage0"

-- 阶段 0 开关
gscs.DEBUG_DAMAGE = true    -- 每条伤害打一行（阶段 0 全开；样本够了关掉）
gscs.ACTIVATE_GATE = true   -- 运行期开闸：等价于把 CONCENTR.2DA 的 CHECK_MODE 写成 EEex-LuaFunction=...
gscs.GATE_FUNC = "gsCombatStats_CheckConcentration"

-- DAMAGES.IDS 是位值不是序号（CRUSHING = 0），见调研文档 2.1
gscs.TYPE_NAMES = {
	[0]    = "crushing",
	[1]    = "acid",
	[2]    = "cold",
	[4]    = "electricity",
	[8]    = "fire",
	[16]   = "piercing",
	[32]   = "poison",
	[64]   = "magic",
	[128]  = "missile",
	[256]  = "slashing",
	[512]  = "magicfire",
	[1024] = "magiccold",
	[2048] = "stunning",
}

local stack = {}   -- 入口压栈、出口弹栈（LIFO，能容忍嵌套结算）
local counters = { events = 0, orphan = 0, nested = 0, heal = 0, errors = 0 }
gscs.counters = counters

-- EEex 的字段名/环境不对时，userdata 索引会抛 Lua 错；而 EEex 的 GenLuaCall
-- 自己会把错误吞掉。阶段 0 唯一的观察通道就是这行日志，所以这里显式兜一下，
-- 让「字段名写错」以日志的形式暴露出来，而不是安静地什么都不打。
local function reportError(tag, err)
	if counters.errors >= 5 then return end
	counters.errors = counters.errors + 1
	print("[gscs] " .. tag .. " 出错：" .. tostring(err))
end

local function slotOf(sprite)
	if not sprite then return -1 end
	local ok, idx = pcall(EEex_Sprite_GetPortraitIndex, sprite)
	if ok and type(idx) == "number" then return idx end
	return -2
end

local function resOf(effect)
	local res = effect.m_sourceRes
	if not res then return "" end
	res = res:get()
	return res or ""
end

local bitValues = { 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048 }

local function nameOf(bits)
	local single = gscs.TYPE_NAMES[bits]
	if single then return single end
	local parts = {}
	for _, b in ipairs(bitValues) do
		if bits % (b * 2) >= b then table.insert(parts, gscs.TYPE_NAMES[b]) end
	end
	if #parts == 0 then return "?" end
	return table.concat(parts, "+")
end

------------------------------------------------------------
-- 入口：记下目标起始 HP 与 effect 的「定义」字段
------------------------------------------------------------
local function onDamageStart(effect, sourceSprite, targetSprite)
	local hp = targetSprite and targetSprite.m_baseStats.m_hitPoints or 0

	local flags    = effect.m_dWFlags or 0
	local mode     = flags % 65536
	local typeBits = (flags - mode) / 65536
	local nd       = effect.m_numDice or 0
	local ds       = effect.m_diceSize or 0
	local amt      = effect.m_effectAmount or 0
	local res      = resOf(effect)
	local srcType  = effect.m_sourceType or 0

	if #stack > 0 then counters.nested = counters.nested + 1 end

	table.insert(stack, {
		hp       = hp,
		mode     = mode,
		typeBits = typeBits,
		nd       = nd,
		ds       = ds,
		amtIn    = amt,
		res      = res,
		srcType  = srcType,
		fromEff  = ((res ~= "") or (srcType ~= 0)) and 1 or 0,
		srcSlot  = slotOf(sourceSprite),
		dstSlot  = slotOf(targetSprite),
		depth    = #stack + 1,
	})
end

------------------------------------------------------------
-- 出口：用 HP 差拿「实际打进去的血」，和入口的「定义」对账
------------------------------------------------------------
local function onDamageDone(effect, sourceSprite, targetSprite)
	local rec = table.remove(stack)
	if not rec then
		counters.orphan = counters.orphan + 1
		print("[gscs] ORPHAN 出口没有配对的入口（effect 直接结算？）")
		return
	end

	local hpNow = targetSprite and targetSprite.m_baseStats.m_hitPoints or 0
	local taken = rec.hp - hpNow
	if taken < 0 then counters.heal = counters.heal + 1 end

	counters.events = counters.events + 1

	if gscs.DEBUG_DAMAGE then
		print(string.format(
			"[gscs] #%d mode=%d dtype=%d(%s) srcType=%d srcRes=[%s] fromEff=%d amtIn=%d dice=%dx%d rawIn=%d amtOut=%d hp=%d->%d taken=%d src=%d dst=%d depth=%d",
			counters.events, rec.mode, rec.typeBits, nameOf(rec.typeBits), rec.srcType, rec.res,
			rec.fromEff, rec.amtIn, rec.nd, rec.ds, rec.amtIn + rec.nd * rec.ds,
			effect.m_effectAmount or 0, rec.hp, hpNow, taken, rec.srcSlot, rec.dstSlot, rec.depth))
	end

	-- 阶段 1 起：taken > 0 才计入伤害；召唤物归属与类型分桶在下一步接
end

------------------------------------------------------------
-- 打断判定：与原版 CHECK_MODE=0 等价（受伤即打断）
-- 由 EEex_Sprite_Hook_OnCheckConcentration 逐个伤害条目调用
------------------------------------------------------------
function gsCombatStats_CheckConcentration(sprite, damageData)
	if not damageData then return false end
	return (damageData.damageTaken or 0) > 0
end

------------------------------------------------------------
-- 安装：先存原函数再包装。EEex 自己的 OnDamageEffectDone 负责给
-- 「按伤害打断施法」记账，覆盖掉它会让打断失效。
------------------------------------------------------------
local function install()
	if gscs.installed then return end

	local origStart = EEex_Sprite_Hook_OnDamageEffectStartingCalculations
	local origDone  = EEex_Sprite_Hook_OnDamageEffectDone
	if type(origStart) ~= "function" or type(origDone) ~= "function" then
		print("[gscs] 没找到 EEex 的伤害钩子，阶段 0 未安装（EEex 版本不符？）")
		return
	end

	EEex_Sprite_Hook_OnDamageEffectStartingCalculations = function(effect, sourceSprite, targetSprite)
		local ok, err = pcall(origStart, effect, sourceSprite, targetSprite)
		if not ok then reportError("origStart", err) end
		local ok2, err2 = pcall(onDamageStart, effect, sourceSprite, targetSprite)
		if not ok2 then reportError("start", err2) end
	end

	EEex_Sprite_Hook_OnDamageEffectDone = function(effect, sourceSprite, targetSprite)
		local ok, err = pcall(origDone, effect, sourceSprite, targetSprite)
		if not ok then reportError("origDone", err) end
		local ok2, err2 = pcall(onDamageDone, effect, sourceSprite, targetSprite)
		if not ok2 then reportError("done", err2) end
	end

	gscs.installed = true
	print("[gscs] 阶段0：伤害钩子已接管（先调原函数，再记日志）")
end

------------------------------------------------------------
-- 开闸：EEex 的两个钩子默认不跑，闸门字节要打开。
-- 这里调 EEex 自己的 OnLoadConcentrationCheckMode（与 CONCENTR.2DA 走同一条路），
-- 不动 2DA、也不直接写 EEex 私有变量。
------------------------------------------------------------
local function activateGate()
	if not gscs.ACTIVATE_GATE or gscs.gateActive then return end
	if type(EEex_Sprite_Hook_OnLoadConcentrationCheckMode) ~= "function" then
		print("[gscs] 缺少 OnLoadConcentrationCheckMode，闸门没开，统计不会触发")
		return
	end

	EEex_Sprite_Hook_OnLoadConcentrationCheckMode("EEex-LuaFunction=" .. gscs.GATE_FUNC)
	gscs.gateActive = true
	print("[gscs] 阶段0：闸门已开，判定函数 " .. gscs.GATE_FUNC)
end

if type(EEex_Menu_AddAfterMainFileLoadedListener) == "function" then
	EEex_Menu_AddAfterMainFileLoadedListener(function()
		install()
		activateGate()
	end)
else
	print("[gscs] 缺少 EEex_Menu_AddAfterMainFileLoadedListener，未安装阶段 0")
end

-- TODO（阶段 1）
--   * 只统计 taken > 0，按 typeBits 映射到 0..12 分桶
--   * 召唤物归属：sourceSprite.m_lSummonedBy → EEex_GameObject_Get
--   * 战斗边界（30 s 无事件结束）、tick 计时
--   * 持久化：gsdmg_<slot>_<type> / gsdmg_sum_<type> / gsdmg_ver
--   * 面板：.menu + text lua，运行期 EEex_Menu_LoadFile 注册