-- gsCombatStats —— 战斗伤害统计 / 超模伤害削弱
-- 阶段 1：统计本体（队员 × 伤害类型、队员承伤、召唤物归属、本场 / 上一场、落盘），暂不含面板。
--
-- 目标版本：BG2EE 2.6.6.0 / 2.7.3.0（验证基线 EEex v1.3.1）
--
-- 加载时机：UI 初始化时由引擎加载 override 里的 M_*.lua，
--           所以本文件顶层只能放纯 Lua；引擎函数一律推迟到
--           EEex_Menu_AddAfterMainFileLoadedListener 的回调里调。
--
-- 调试：F9 在 EEex 控制台打印一份快照（累计 / 本场 / 上一场）。

if EEex_Active == false then return end

gsCombatStats = gsCombatStats or {}
local gscs = gsCombatStats

gscs.VERSION = "0.4.0-stage1"

-- 开关
gscs.DEBUG_DAMAGE = false   -- 每条伤害打一行（阶段 0 的诊断用，平时关）
gscs.DEBUG_TAKEN = false    -- 每条「队员承伤」打一行（承伤归类核对用）
gscs.DEBUG_BATTLE = true    -- 战斗开始/结束各打一行
gscs.ACTIVATE_GATE = true   -- 运行期开闸：等价于把 CONCENTR.2DA 的 CHECK_MODE 写成 EEex-LuaFunction=...
gscs.GATE_FUNC = "gsCombatStats_CheckConcentration"

------------------------------------------------------------
-- 伤害类型
--   DAMAGES.IDS 是位值不是序号（CRUSHING = 0）；统计里折成 1..15 的桶：
--   1 crushing / 2 acid / 3 cold / 4 electricity / 5 fire / 6 piercing / 7 poison /
--   8 magic / 9 missile / 10 slashing / 11 magicfire / 12 magiccold / 13 stunning /
--   14 pure（类型字段全 1，0xFFFF0000，不吃类型抗性）/ 15 other（未知值）
------------------------------------------------------------
local TYPE_NAMES = {
	"crushing", "acid", "cold", "electricity", "fire", "piercing", "poison",
	"magic", "missile", "slashing", "magicfire", "magiccold", "stunning", "pure", "other",
}
local TYPE_COUNT = #TYPE_NAMES
local IDX_PURE = 14
local IDX_OTHER = 15

local BIT_NAMES = {
	[0]     = "crushing",
	[1]     = "acid",
	[2]     = "cold",
	[4]     = "electricity",
	[8]     = "fire",
	[16]    = "piercing",
	[32]    = "poison",
	[64]    = "magic",
	[128]   = "missile",
	[256]   = "slashing",
	[512]   = "magicfire",
	[1024]  = "magiccold",
	[2048]  = "stunning",
	[65535] = "pure",
}

local BIT_TO_IDX = {
	[0] = 1, [1] = 2, [2] = 3, [4] = 4, [8] = 5, [16] = 6, [32] = 7,
	[64] = 8, [128] = 9, [256] = 10, [512] = 11, [1024] = 12, [2048] = 13,
	[65535] = IDX_PURE,
}

local BIT_ORDER = { 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048 }

gscs.TYPE_NAMES = TYPE_NAMES
gscs.TYPE_COUNT = TYPE_COUNT
gscs.BIT_TO_IDX = BIT_TO_IDX
gscs.IDX_PURE = IDX_PURE
gscs.IDX_OTHER = IDX_OTHER

-- 多类型组合按最低位归档（文档 2.1）；0xFFFF 单独算 pure
local function typeIndex(typeBits)
	local direct = BIT_TO_IDX[typeBits]
	if direct then return direct end
	for i = 1, #BIT_ORDER do
		local b = BIT_ORDER[i]
		if typeBits % (b * 2) >= b then return BIT_TO_IDX[b] end
	end
	return IDX_OTHER
end

local function nameOf(bits)
	local single = BIT_NAMES[bits]
	if single then return single end
	local parts = {}
	for _, b in ipairs(BIT_ORDER) do
		if bits % (b * 2) >= b then table.insert(parts, BIT_NAMES[b]) end
	end
	if #parts == 0 then return "?" end
	return table.concat(parts, "+")
end

------------------------------------------------------------
-- 承伤：只分两类，省存档字段
--   物理  = crushing(0) / piercing(16) / missile(128) / slashing(256)
--   非物理 = 其余（acid/cold/electricity/fire/poison/magic/magicfire/magiccold/stunning/pure/other）
--   混合类型（同时含物理位与元素位）归非物理：宁可把物理部分算进非物理，
--   也不把火伤算成物理（典型武器上的元素附加本来就是独立 effect，极少混合）。
------------------------------------------------------------
local KIND_COUNT = 2
local KIND_PHYS, KIND_MAGIC = 1, 2
local KIND_KEYS = { "phys", "magic" }
local KIND_NAMES = { "物理", "非物理" }
local PHYS_BITS = { [16] = true, [128] = true, [256] = true }

local function damageKind(typeBits)
	if typeBits == 0 then return KIND_PHYS end          -- crushing 的位值是 0，没有位可测
	if typeBits == 0xFFFF then return KIND_MAGIC end    -- pure

	local phys, other = false, false
	for _, b in ipairs(BIT_ORDER) do
		if typeBits % (b * 2) >= b then
			if PHYS_BITS[b] then phys = true else other = true end
		end
	end
	if phys and not other then return KIND_PHYS end
	return KIND_MAGIC
end

gscs.KIND_KEYS = KIND_KEYS
gscs.KIND_NAMES = KIND_NAMES
gscs.KIND_PHYS = KIND_PHYS
gscs.KIND_MAGIC = KIND_MAGIC
gscs.damageKind = damageKind

------------------------------------------------------------
-- 存储
--   累计（落盘）:  gsdmg_<slot>_<type> / gsdmg_sum_<type> / gsdmg_sm<slot>_<type>
--                  / gsdmg_tk<slot>_<kind>（承伤：1 物理 / 2 非物理） / gsdmg_ver
--   本场（内存）:  cur / curSummon / curSummonBy / curTaken
--   上一场（内存）: last / lastSummon / lastSummonBy / lastTaken
------------------------------------------------------------
local SLOT_COUNT = 6
local SCHEMA = 1
local BATTLE_GAP = 2700       -- 90 s × 30 tick/s：无伤害超时才考虑结束
local BATTLE_MAX_IDLE = 9000  -- 5 min：引擎一直说「还在打」时的硬上限
local FLUSH_INTERVAL = 150    -- 5 s：累计值最多丢 5 秒
local LOAD_JUMP = 60          -- 时间倒退超过 2 s 视为读档/新游戏
local LONG_JUMP = 432000      -- 4 h：读档到更晚的时间也按重新载入处理

local function newRow()
	local r = {}
	for i = 1, TYPE_COUNT do r[i] = 0 end
	return r
end

local function newRows()
	local r = {}
	for s = 0, SLOT_COUNT - 1 do r[s] = newRow() end
	return r
end

local function newKinds()
	local r = {}
	for i = 1, KIND_COUNT do r[i] = 0 end
	return r
end

local function newKindRows()
	local r = {}
	for s = 0, SLOT_COUNT - 1 do r[s] = newKinds() end
	return r
end

local acc, accSummon, accSummonBy, accTaken
local cur, curSummon, curSummonBy, curTaken
local last, lastSummon, lastSummonBy, lastTaken

local meta = { loaded = false, seen = false, lastTick = 0, lastFlush = 0, dirty = false }
local battle = { active = false, startTick = 0, lastTick = 0, lastDamageTick = 0, area = "", events = 0 }

local function resetMemory()
	acc, accSummon, accSummonBy = newRows(), newRow(), newRows()
	cur, curSummon, curSummonBy = newRows(), newRow(), newRows()
	last, lastSummon, lastSummonBy = newRows(), newRow(), newRows()
	accTaken, curTaken, lastTaken = newKindRows(), newKindRows(), newKindRows()
	meta.loaded = false
	meta.seen = false
	meta.lastTick = 0
	meta.dirty = false
	battle.active = false
	battle.events = 0
	battle.area = ""
end
resetMemory()

local function keyAcc(slot, t)  return "gsdmg_" .. slot .. "_" .. t end
local function keySum(t)        return "gsdmg_sum_" .. t end
local function keySumBy(slot, t) return "gsdmg_sm" .. slot .. "_" .. t end
local function keyTaken(slot, k) return "gsdmg_tk" .. slot .. "_" .. k end

local function safeGetInt(name)
	local ok, v = pcall(EEex_GameState_GetGlobalInt, name)
	if ok and type(v) == "number" then return v end
	return nil
end

local function safeSetInt(name, v)
	pcall(EEex_GameState_SetGlobalInt, name, v)
end

local function loadAcc()
	acc, accSummon, accSummonBy = newRows(), newRow(), newRows()
	accTaken = newKindRows()

	local ver = safeGetInt("gsdmg_ver")
	if ver == nil then
		-- 没有可读的 GAM（主菜单 / 会话未就绪）：保持未加载，等第一次进游戏再读
		meta.loaded = false
		return
	end
	if ver ~= SCHEMA then
		-- 首次安装 / 旧 schema：内存清零，等下一次 flush 覆盖旧键
		meta.loaded = true
		meta.dirty = true
		safeSetInt("gsdmg_ver", SCHEMA)
		return
	end

	for s = 0, SLOT_COUNT - 1 do
		for t = 1, TYPE_COUNT do
			acc[s][t] = safeGetInt(keyAcc(s, t)) or 0
			accSummonBy[s][t] = safeGetInt(keySumBy(s, t)) or 0
		end
		for k = 1, KIND_COUNT do
			accTaken[s][k] = safeGetInt(keyTaken(s, k)) or 0
		end
	end
	for t = 1, TYPE_COUNT do
		accSummon[t] = safeGetInt(keySum(t)) or 0
	end

	meta.loaded = true
	meta.dirty = false
end

local function flushAcc()
	if not meta.loaded or not meta.dirty then return end
	for s = 0, SLOT_COUNT - 1 do
		for t = 1, TYPE_COUNT do
			safeSetInt(keyAcc(s, t), acc[s][t])
			safeSetInt(keySumBy(s, t), accSummonBy[s][t])
		end
		for k = 1, KIND_COUNT do
			safeSetInt(keyTaken(s, k), accTaken[s][k])
		end
	end
	for t = 1, TYPE_COUNT do
		safeSetInt(keySum(t), accSummon[t])
	end
	safeSetInt("gsdmg_ver", SCHEMA)
	meta.dirty = false
	meta.lastFlush = meta.lastTick
end

------------------------------------------------------------
-- 引擎读数
------------------------------------------------------------
local function nowTicks()
	local ok, t = pcall(Infinity_GetGameTicks)
	if ok and type(t) == "number" then return t end
	return 0
end

local function areaResref()
	local ok, area = pcall(EEex_Area_GetVisible)
	if not ok or not area then return "" end
	local ok2, name = pcall(function() return area.m_resref:get() end)
	if ok2 and type(name) == "string" then return name end
	return ""
end

local function slotOf(sprite)
	if not sprite then return -1 end
	local ok, idx = pcall(EEex_Sprite_GetPortraitIndex, sprite)
	if ok and type(idx) == "number" then return idx end
	return -2
end

-- 身份核对（F9）：槽位会随换位/离队变化，CRE resref 不会；名字只用于展示。
-- 这几个只给调试用，事件路径上不调用（每事件多一次字段读没必要）。
local function resrefOf(sprite)
	local ok, res = pcall(function() return sprite.m_resref:get() end)
	if ok and type(res) == "string" then return res end
	return "?"
end

local function displayNameOf(sprite)
	local ok, name = pcall(EEex_Sprite_GetName, sprite)
	if ok and type(name) == "string" then return name end
	return "?"
end

local function uuidOf(sprite)
	local ok, u = pcall(function() return sprite:getUUID() end)
	if ok and type(u) == "number" then return u end
	return nil
end

-- 引擎自己的「还在打」信号（CGameArea 字段，读不到就当 0）：
--   m_nBattleSongCounter：CombatCounter 触发器读的那个计数（每次攻击刷新，逐渐递减）
--   m_nEnemyCountLast / Work：引擎统计的附近敌人数（战斗音乐用）
local function engineCombatSignals()
	local song, enemy = 0, 0
	local ok, area = pcall(EEex_Area_GetVisible)
	if not ok or not area then return 0, 0 end

	local ok2, v = pcall(function() return area.m_nBattleSongCounter end)
	if ok2 and type(v) == "number" then song = v end

	local ok3, w = pcall(function() return area.m_nEnemyCountLast end)
	if ok3 and type(w) == "number" then enemy = w end
	if enemy == 0 then
		local ok4, w2 = pcall(function() return area.m_nEnemyCountWork end)
		if ok4 and type(w2) == "number" then enemy = w2 end
	end

	return song, enemy
end

-- 非队员来源：看 m_lSummonedBy 是不是队员（召唤物归属）
local function summonOwnerSlot(sprite)
	if not sprite then return -1 end

	local ok, id = pcall(function() return sprite.m_lSummonedBy.m_Instance end)
	if not ok or type(id) ~= "number" or id == 0 or id == -1 then return -1 end

	local ok2, owner = pcall(EEex_GameObject_Get, id)
	if not ok2 or not owner then return -1 end

	local ok3, isSprite = pcall(EEex_GameObject_IsSprite, owner, true)
	if not ok3 or not isSprite then return -1 end

	return slotOf(owner)
end

------------------------------------------------------------
-- 战斗边界
------------------------------------------------------------
local function startBattle(now, area)
	cur, curSummon, curSummonBy = newRows(), newRow(), newRows()
	battle.active = true
	battle.startTick = now
	battle.lastTick = now
	battle.lastDamageTick = now
	battle.area = area
	battle.events = 0
	if gscs.DEBUG_BATTLE then
		print(string.format("[gscs] 战斗开始 tick=%d area=%s", now, area))
	end
end

local function endBattle(promote)
	if gscs.DEBUG_BATTLE and battle.active then
		print(string.format("[gscs] 战斗结束 tick=%d events=%d %s",
			battle.lastTick, battle.events, promote and "（记入上一场）" or "（丢弃）"))
	end
	if promote then
		last, lastSummon, lastSummonBy, lastTaken = cur, curSummon, curSummonBy, curTaken
	end
	cur, curSummon, curSummonBy = newRows(), newRow(), newRows()
	curTaken = newKindRows()
	battle.active = false
	battle.events = 0
	flushAcc()
end

local function tickBattle(now, area)
	if not battle.active then return end
	if area ~= "" and battle.area ~= "" and area ~= battle.area then
		endBattle(false)   -- 换图：丢弃本场
		return
	end

	local idle = now - battle.lastDamageTick
	if idle <= BATTLE_GAP then return end

	if idle > BATTLE_MAX_IDLE then
		endBattle(true)    -- 硬上限：不管引擎怎么说，都切场
		return
	end

	local song, enemy = engineCombatSignals()
	if song > 0 or enemy > 0 then
		-- 引擎认为还在打（附近还有敌人 / 战斗计数没归零）：不切场
		if gscs.DEBUG_BATTLE then
			print(string.format("[gscs] 续场 idle=%d song=%d enemy=%d", idle, song, enemy))
		end
		return
	end

	if gscs.DEBUG_BATTLE then
		print(string.format("[gscs] 超时切场 idle=%d song=%d enemy=%d", idle, song, enemy))
	end
	endBattle(true)
end

------------------------------------------------------------
-- 入口：记下目标起始 HP 与 effect 的「定义」字段
------------------------------------------------------------
local stack = {}
local counters = { events = 0, orphan = 0, nested = 0, negative = 0, errors = 0, battles = 0, sessionTotal = 0 }
gscs.counters = counters

local function reportError(tag, err)
	if counters.errors >= 5 then return end
	counters.errors = counters.errors + 1
	print("[gscs] " .. tag .. " 出错：" .. tostring(err))
end

local function resOf(effect)
	local res = effect.m_sourceRes
	if not res then return "" end
	res = res:get()
	return res or ""
end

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
-- 出口：HP 差 = 实际伤害（可为负），按符号累加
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
	if taken < 0 then counters.negative = counters.negative + 1 end
	counters.events = counters.events + 1

	if gscs.DEBUG_DAMAGE then
		print(string.format(
			"[gscs] #%d mode=%d dtype=%d(%s) srcType=%d srcRes=[%s] fromEff=%d amtIn=%d dice=%dx%d rawIn=%d amtOut=%d hp=%d->%d taken=%d src=%d dst=%d depth=%d",
			counters.events, rec.mode, rec.typeBits, nameOf(rec.typeBits), rec.srcType, rec.res,
			rec.fromEff, rec.amtIn, rec.nd, rec.ds, rec.amtIn + rec.nd * rec.ds,
			effect.m_effectAmount or 0, rec.hp, hpNow, taken, rec.srcSlot, rec.dstSlot, rec.depth))
	end

	if gscs.DEBUG_TAKEN and rec.dstSlot >= 0 then
		local k = damageKind(rec.typeBits)
		print(string.format(
			"[gscs] TK #%d dst=%d kind=%s dtype=%d(%s) mode=%d srcType=%d srcRes=[%s] amtIn=%d taken=%d hp=%d->%d",
			counters.events, rec.dstSlot, KIND_KEYS[k], rec.typeBits, nameOf(rec.typeBits),
			rec.mode, rec.srcType, rec.res, rec.amtIn, taken, rec.hp, hpNow))
	end

	local now = nowTicks()
	local area = areaResref()

	-- 读档 / 新游戏：时间大幅倒退或跳过很久 → 重新读累计
	if not meta.loaded or (meta.seen and (now < meta.lastTick - LOAD_JUMP or now > meta.lastTick + LONG_JUMP)) then
		if meta.dirty then flushAcc() end
		loadAcc()
		meta.lastFlush = now
		last, lastSummon, lastSummonBy = newRows(), newRow(), newRows()
		lastTaken = newKindRows()
		battle.active = false
	end
	meta.seen = true
	meta.lastTick = now

	tickBattle(now, area)

	local srcSlot = rec.srcSlot
	local dstSlot = rec.dstSlot
	local ownerSlot = -1
	if srcSlot < 0 and sourceSprite then
		ownerSlot = summonOwnerSlot(sourceSprite)
	end

	-- 只有「队员造成 / 队员召唤物造成 / 队员承受」才续战斗、才入账
	if srcSlot >= 0 or ownerSlot >= 0 or dstSlot >= 0 then
		if not battle.active then
			startBattle(now, area)
			counters.battles = counters.battles + 1
		end
		battle.lastTick = now
		battle.lastDamageTick = now
		battle.events = battle.events + 1

		if taken ~= 0 then
			local idx = typeIndex(rec.typeBits)
			if srcSlot >= 0 then
				acc[srcSlot][idx] = acc[srcSlot][idx] + taken
				cur[srcSlot][idx] = cur[srcSlot][idx] + taken
				counters.sessionTotal = counters.sessionTotal + taken
				meta.dirty = true
			elseif ownerSlot >= 0 then
				accSummon[idx] = accSummon[idx] + taken
				accSummonBy[ownerSlot][idx] = accSummonBy[ownerSlot][idx] + taken
				curSummon[idx] = curSummon[idx] + taken
				curSummonBy[ownerSlot][idx] = curSummonBy[ownerSlot][idx] + taken
				counters.sessionTotal = counters.sessionTotal + taken
				meta.dirty = true
			end
		end

		-- 承伤：只记队员为目标、只记正的 HP 差（负的是治疗/抗性>100%，不进这个桶）
		if dstSlot >= 0 and taken > 0 then
			local k = damageKind(rec.typeBits)
			accTaken[dstSlot][k] = accTaken[dstSlot][k] + taken
			curTaken[dstSlot][k] = curTaken[dstSlot][k] + taken
			meta.dirty = true
		end

		if now - meta.lastFlush >= FLUSH_INTERVAL then
			flushAcc()
		end
	end
end

------------------------------------------------------------
-- 打断判定：与原版 CHECK_MODE=0 等价（受伤即打断）
------------------------------------------------------------
function gsCombatStats_CheckConcentration(sprite, damageData)
	if not damageData then return false end
	return (damageData.damageTaken or 0) > 0
end

------------------------------------------------------------
-- 对外：给面板/调试用
------------------------------------------------------------
function gsCombatStats_GetStats()
	return {
		acc = acc, accSummon = accSummon, accSummonBy = accSummonBy, accTaken = accTaken,
		cur = cur, curSummon = curSummon, curSummonBy = curSummonBy, curTaken = curTaken,
		last = last, lastSummon = lastSummon, lastSummonBy = lastSummonBy, lastTaken = lastTaken,
		meta = meta, battle = battle, types = TYPE_NAMES, kinds = KIND_KEYS,
	}
end

local function fmtRow(row)
	local parts = {}
	for t = 1, TYPE_COUNT do
		if row[t] ~= 0 then parts[#parts + 1] = TYPE_NAMES[t] .. "=" .. row[t] end
	end
	if #parts == 0 then return "-" end
	return table.concat(parts, " ")
end

local function fmtRows(rows)
	local out = {}
	for s = 0, SLOT_COUNT - 1 do
		out[#out + 1] = "slot" .. s .. ": " .. fmtRow(rows[s])
	end
	return out
end

local function fmtKindRow(row)
	return KIND_KEYS[1] .. "=" .. row[1] .. " " .. KIND_KEYS[2] .. "=" .. row[2]
end

local function fmtKindRows(rows)
	local out = {}
	for s = 0, SLOT_COUNT - 1 do
		out[#out + 1] = "slot" .. s .. ": " .. fmtKindRow(rows[s])
	end
	return out
end

function gsCombatStats_Dump()
	if not meta.loaded then loadAcc() end
	if not meta.loaded then
		print("[gscs] 没有可读的 GAM 变量（先进游戏再按 F9）")
		return
	end
	pcall(function() tickBattle(nowTicks(), areaResref()) end)

	local song, enemy = engineCombatSignals()
	print(string.format(
		"[gscs] === 本次会话 events=%d battles=%d sum=%d | 引擎 counter=%d enemy=%d 战斗=%s ===",
		counters.events, counters.battles, counters.sessionTotal, song, enemy,
		battle.active and "进行中" or "无"))

	-- 队伍身份：用来核对「换位 / 离队重招」时哪个字段不该变。
	-- pidx = 头像序（= 现在的记账维度），cidx = 队伍序，resref = 候选主键。
	local members = 0
	local okN, n = pcall(EEex_Sprite_GetNumCharacters)
	if okN and type(n) == "number" then members = n end
	print(string.format(
		"[gscs] === 队伍身份 人数=%d（pidx 是头像序、cidx 是队伍序，换位/离队时这两列会变；resref 不该变）===",
		members))
	for i = 0, SLOT_COUNT - 1 do
		local sprite
		pcall(function() sprite = EEex_Sprite_GetInPortrait(i) end)
		if sprite then
			local cidx = -2
			local okC, c = pcall(EEex_Sprite_GetCharacterIndex, sprite)
			if okC and type(c) == "number" then cidx = c end

			local uuid = uuidOf(sprite)
			local uuidText = "-"
			if uuid then
				local okH, hex = pcall(EEex_ToHex, uuid, 16)
				if okH and type(hex) == "string" then
					uuidText = hex
				else
					uuidText = string.format("%.0f", uuid)
				end
			end

			print(string.format("[gscs] pidx=%d cidx=%d resref=[%s] name=[%s] uuid=%s",
				i, cidx, resrefOf(sprite), displayNameOf(sprite), uuidText))
		end
	end

	print("[gscs] === 累计（存档，含此前所有战斗）type_count=" .. TYPE_COUNT .. " ===")
	for _, line in ipairs(fmtRows(acc)) do print("[gscs] " .. line) end
	local summonLine = "召唤物合计: " .. fmtRow(accSummon)
	for s = 0, SLOT_COUNT - 1 do
		local r = fmtRow(accSummonBy[s])
		if r ~= "-" then summonLine = summonLine .. " | slot" .. s .. ": " .. r end
	end
	print("[gscs] " .. summonLine)
	print("[gscs] 承伤（phys=物理 / magic=非物理）:")
	for _, line in ipairs(fmtKindRows(accTaken)) do print("[gscs] " .. line) end

	print("[gscs] === 本场 tick=" .. battle.lastTick .. " events=" .. battle.events .. " ===")
	for _, line in ipairs(fmtRows(cur)) do print("[gscs] " .. line) end
	print("[gscs] 召唤物: " .. fmtRow(curSummon))
	print("[gscs] 承伤:")
	for _, line in ipairs(fmtKindRows(curTaken)) do print("[gscs] " .. line) end

	print("[gscs] === 上一场 ===")
	for _, line in ipairs(fmtRows(last)) do print("[gscs] " .. line) end
	print("[gscs] 召唤物: " .. fmtRow(lastSummon))
	print("[gscs] 承伤:")
	for _, line in ipairs(fmtKindRows(lastTaken)) do print("[gscs] " .. line) end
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
		print("[gscs] 没找到 EEex 的伤害钩子，阶段 1 未安装（EEex 版本不符？）")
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
	print("[gscs] 阶段1：伤害钩子已接管（统计已开启，F9 打印快照）")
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
	print("[gscs] 阶段1：闸门已开，判定函数 " .. gscs.GATE_FUNC)
end

------------------------------------------------------------
-- 会话销毁（回主菜单/退游戏）：内存里的累计清空，下次进游戏重新从 GAM 读
------------------------------------------------------------
if type(EEex_GameState_AddDestroyedListener) == "function" then
	EEex_GameState_AddDestroyedListener(function()
		resetMemory()
	end)
end

------------------------------------------------------------
-- F9 打印快照
------------------------------------------------------------
local F9 = (SDL_Keycode and SDL_Keycode.SDLK_F9) or 0x40000042
if type(EEex_Key_AddPressedListener) == "function" then
	EEex_Key_AddPressedListener(function(key)
		if key ~= F9 then return end
		local ok, err = pcall(gsCombatStats_Dump)
		if not ok then print("[gscs] Dump 出错：" .. tostring(err)) end
	end)
end

if type(EEex_Menu_AddAfterMainFileLoadedListener) == "function" then
	EEex_Menu_AddAfterMainFileLoadedListener(function()
		install()
		activateGate()
	end)
else
	print("[gscs] 缺少 EEex_Menu_AddAfterMainFileLoadedListener，未安装阶段 1")
end

-- TODO（阶段 2/3）
--   * 面板：.menu + text lua，运行期 EEex_Menu_LoadFile 注册（不透明背景、右上角关闭）
--   * 手动清空「本场」/ 进战斗自动清零的开关
--   * Part 2 观察模式：记录「会削成什么」，不改数值