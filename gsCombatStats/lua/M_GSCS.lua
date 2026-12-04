-- gsCombatStats —— 战斗伤害统计 / 超模伤害削弱
-- 阶段 1：统计本体（队员 × 伤害类型、队员承伤、召唤物归属、本场 / 上一场、落盘），暂不含面板。
-- 记账维度：EEex UUID（队员的 m_resref 恒为 CHARBASE，区分不了人），落盘 schema 3，见设计文档 2.3.1。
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

gscs.VERSION = "0.10.0-stage1"

-- 开关
gscs.DEBUG_DAMAGE = false   -- 每条伤害打一行（阶段 0 的诊断用，平时关）
gscs.DEBUG_TAKEN = false    -- 每条「队员承伤」打一行（承伤归类核对用）
gscs.DEBUG_BATTLE = true    -- 战斗开始/结束各打一行
gscs.ACTIVATE_GATE = true   -- 运行期开闸：等价于把 CONCENTR.2DA 的 CHECK_MODE 写成 EEex-LuaFunction=...
gscs.GATE_FUNC = "gsCombatStats_CheckConcentration"
gscs.HEAL_HOOK = true       -- 启动时自动装治疗钩子（走菜单载入回调）
gscs.HEAL_EXIT_HOOK = true  -- 出口钩子：读 HP 差（入口→出口严格 1:1，已反汇编确认单出口）
gscs.HEAL_HOOK_EXPERIMENTAL = true -- 实验开关：false 时完全不碰汇编
gscs.HEAL_PROBE = true      -- 装钩子前先往 .text 的 0xCC 死区写一次，验证 JITAt 可用
gscs.HEAL_ACCOUNT = true    -- 治疗入账（0.8.2 起默认开）：无来源的再生类自愈不入账
gscs.DEBUG_HEAL = true      -- 每条治疗打一行（含来源 id / sourceType / resref）
gscs.LOG_FILE = true        -- 关键步骤与 HL 同时写游戏目录的 gsCombatStats.log（崩溃后还在）

------------------------------------------------------------
-- 崩溃安全的步骤日志
--   EEex 只往控制台 print，进程一崩窗口就跟着没了；所以关键步骤同时写文件，
--   每行 flush + close（不依赖缓冲），崩在哪一步看最后一行即可。
--   路径相对游戏根目录（和 BuffBot 的 log 同一写法）。
------------------------------------------------------------
local LOG_PATH = "gsCombatStats.log"
local logUsable = nil

local function fileLog(msg)
	if gscs.LOG_FILE == false then return end
	if logUsable == nil then
		logUsable = (type(io) == "table" and type(io.open) == "function")
	end
	if not logUsable then return end

	local ok, f = pcall(io.open, LOG_PATH, "a")
	if not ok or not f then return end

	local ts = ""
	if type(os) == "table" and type(os.date) == "function" then
		local okD, d = pcall(os.date, "%H:%M:%S ")
		if okD and type(d) == "string" then ts = d end
	end

	pcall(f.write, f, ts .. msg .. "\n")
	pcall(f.flush, f)
	pcall(f.close, f)
end

gscs.fileLog = fileLog

local function note(msg)
	print(msg)
	fileLog(msg)
end

-- 应急开关：游戏目录里存在这个文件时，跳过所有治疗钩子相关代码（启动崩了也能救回来）
local HEAL_KILL_SWITCH = "gsCombatStats_off.txt"
local function healDisabledByFile()
	if type(io) ~= "table" or type(io.open) ~= "function" then return false end
	local ok, f = pcall(io.open, HEAL_KILL_SWITCH, "r")
	if ok and f then
		pcall(f.close, f)
		return true
	end
	return false
end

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
--   键里的 <tag> 是 EEex UUID 派生值（u + 十六进制，见下），不再用头像槽位：
--     gsdmg_<tag>_<type>      队员累计（有符号）
--     gsdmg_sm_<tag>_<type>   召唤物按主人拆
--     gsdmg_tk<tag>_<kind>    承伤（1 物理 / 2 非物理）
--     gsdmg_tks<tag>          召唤物承伤（总数，记在主人名下）
--     gsdmg_sum_<type>        召唤物合计
--     gsdmg_ver               schema 版本（3）
--   累计落盘；本场 / 上一场只在内存，按 tag 索引。
------------------------------------------------------------
local SLOT_COUNT = 6
local SCHEMA = 3
local MAX_TAG = 8
local BATTLE_GAP = 2700       -- 90 s × 30 tick/s：无伤害超时才考虑结束
local BATTLE_MAX_IDLE = 9000  -- 5 min：引擎一直说「还在打」时的硬上限
local FLUSH_INTERVAL = 150    -- 5 s：累计值最多丢 5 秒
local LOAD_JUMP = 60          -- 时间倒退超过 2 s 视为读档/新游戏
local LONG_JUMP = 432000      -- 4 h：读档到更晚的时间也按重新载入处理

gscs.SCHEMA = SCHEMA

local function newRow()
	local r = {}
	for i = 1, TYPE_COUNT do r[i] = 0 end
	return r
end

local function newKinds()
	local r = {}
	for i = 1, KIND_COUNT do r[i] = 0 end
	return r
end

local acc, accSummon, accSummonBy, accTaken
local cur, curSummon, curSummonBy, curTaken
local last, lastSummon, lastSummonBy, lastTaken
-- 治疗：按「提供者」记（1 给队伍 / 2 其他），外加该队员实际收到的治疗量
local accHeal, accHealRecv
local curHeal, curHealRecv
local lastHeal, lastHealRecv
-- 召唤物承伤：不分类型，单个总数，记在主人名下
local accTakenSummon, curTakenSummon, lastTakenSummon

local meta = { loaded = false, seen = false, lastTick = 0, lastFlush = 0 }
local dirtyTags = {}
local sumDirty = false
local battle = { active = false, startTick = 0, lastTick = 0, lastDamageTick = 0, area = "", events = 0 }

local function resetMemory()
	acc, accSummonBy, accTaken = {}, {}, {}
	cur, curSummonBy, curTaken = {}, {}, {}
	last, lastSummonBy, lastTaken = {}, {}, {}
	accHeal, accHealRecv = {}, {}
	curHeal, curHealRecv = {}, {}
	lastHeal, lastHealRecv = {}, {}
	accTakenSummon, curTakenSummon, lastTakenSummon = {}, {}, {}
	accSummon, curSummon, lastSummon = newRow(), newRow(), newRow()
	dirtyTags = {}
	sumDirty = false
	meta.loaded = false
	meta.seen = false
	meta.lastTick = 0
	battle.active = false
	battle.events = 0
	battle.area = ""
end

local function keyAcc(tag, t)    return "gsdmg_" .. tag .. "_" .. t end
local function keySum(t)         return "gsdmg_sum_" .. t end
local function keySumBy(tag, t)  return "gsdmg_sm_" .. tag .. "_" .. t end
local function keyTaken(tag, k)  return "gsdmg_tk" .. tag .. "_" .. k end
local function keyTakenSummon(tag) return "gsdmg_tks" .. tag end
local function keyHeal(tag, k)   return "gsdmg_hl" .. tag .. "_" .. k end
local function keyHealRecv(tag)  return "gsdmg_hlr" .. tag end

local function safeGetInt(name)
	local ok, v = pcall(EEex_GameState_GetGlobalInt, name)
	if ok and type(v) == "number" then return v end
	return nil
end

local function safeSetInt(name, v)
	pcall(EEex_GameState_SetGlobalInt, name, v)
end

local function loadAcc()
	acc, accSummonBy, accTaken = {}, {}, {}
	accHeal, accHealRecv = {}, {}
	accTakenSummon = {}
	accSummon = newRow()

	local ver = safeGetInt("gsdmg_ver")
	if ver == nil then
		-- 没有可读的 GAM（主菜单 / 会话未就绪）：保持未加载，等第一次进游戏再读
		meta.loaded = false
		return
	end
	if ver ~= SCHEMA then
		-- 旧 schema（1 = 头像槽位；2 = resref，实测恒为 CHARBASE）直接弃用；
		-- 旧键留在 GAM 里不动（没有删除接口），新键从 0 起算。
		meta.loaded = true
		safeSetInt("gsdmg_ver", SCHEMA)
		return
	end

	for t = 1, TYPE_COUNT do
		accSummon[t] = safeGetInt(keySum(t)) or 0
	end
	meta.loaded = true
	dirtyTags = {}
	sumDirty = false
end

-- 首次见到某个 tag 时从 GAM 读一次；之后内存为准
local function ensureTag(tag)
	local a = acc[tag]
	if a then return a end
	a = newRow()
	acc[tag] = a
	accSummonBy[tag], accTaken[tag] = newRow(), newKinds()
	accHeal[tag] = newKinds()
	accHealRecv[tag] = 0
	accTakenSummon[tag] = 0
	if meta.loaded then
		for t = 1, TYPE_COUNT do
			a[t] = safeGetInt(keyAcc(tag, t)) or 0
			accSummonBy[tag][t] = safeGetInt(keySumBy(tag, t)) or 0
		end
		for k = 1, KIND_COUNT do
			accTaken[tag][k] = safeGetInt(keyTaken(tag, k)) or 0
			accHeal[tag][k] = safeGetInt(keyHeal(tag, k)) or 0
		end
		accHealRecv[tag] = safeGetInt(keyHealRecv(tag)) or 0
		accTakenSummon[tag] = safeGetInt(keyTakenSummon(tag)) or 0
	end
	return a
end

local function flushTag(tag)
	local a = acc[tag]
	if not a then return end
	local by = accSummonBy[tag] or newRow()
	local tk = accTaken[tag] or newKinds()
	for t = 1, TYPE_COUNT do
		safeSetInt(keyAcc(tag, t), a[t])
		safeSetInt(keySumBy(tag, t), by[t])
	end
	for k = 1, KIND_COUNT do
		safeSetInt(keyTaken(tag, k), tk[k])
		safeSetInt(keyHeal(tag, k), (accHeal[tag] or tk)[k] or 0)
	end
	safeSetInt(keyHealRecv(tag), accHealRecv[tag] or 0)
	safeSetInt(keyTakenSummon(tag), accTakenSummon[tag] or 0)
	dirtyTags[tag] = nil
end

local function flushAcc()
	if not meta.loaded then return end
	for tag in pairs(dirtyTags) do
		flushTag(tag)
	end
	if sumDirty then
		for t = 1, TYPE_COUNT do
			safeSetInt(keySum(t), accSummon[t])
		end
		sumDirty = false
	end
	safeSetInt("gsdmg_ver", SCHEMA)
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

------------------------------------------------------------
-- 身份：tag = EEex UUID
--   为什么不用 CRE resref：2026-12-03 游戏内实测，4 个队员（含主角）的 m_resref
--   全是 CHARBASE —— 队员精灵是从 GAM 记录 + CHARBASE 模板重建的，resref 区分不了人。
--   EEex UUID 由 EEex 分配、随精灵 marshalled 进存档（EEex_Marshal 靠它跨读档重连召唤物），
--   换头像位 / 换图 / 读档都不变；导出角色时会被 EEex 剥掉，所以导入的新角色会拿新 UUID。
--   取不到 UUID 时才退到 resref（跳过 CHARBASE），再退到 x<slot>。
------------------------------------------------------------
local function resrefOf(sprite)
	local ok, res = pcall(function() return sprite.m_resref:get() end)
	if ok and type(res) == "string" then return res end
	return ""
end

local function displayNameOf(sprite)
	local ok, name = pcall(EEex_Sprite_GetName, sprite)
	if ok and type(name) == "string" then return name end
	return "?"
end

local function uuidOf(sprite)
	local ok, u = pcall(function() return sprite:getUUID() end)
	if ok and type(u) == "number" and u ~= 0 then return u end
	return nil
end

local function uuidTag(sprite)
	local uuid = uuidOf(sprite)
	if not uuid then return nil end
	local ok, hex = pcall(EEex_ToHex, uuid, 16)
	if not ok or type(hex) ~= "string" then return nil end
	hex = hex:lower():gsub("[^0-9a-f]", "")
	if hex == "" then return nil end
	if #hex > 8 then hex = hex:sub(-8) end
	return "u" .. hex
end

local function baseTag(sprite)
	local t = uuidTag(sprite)
	if t then return t end

	local res = resrefOf(sprite)
	if res ~= "" then
		local s = (res:lower():gsub("[^a-z0-9_]", "_")):sub(1, MAX_TAG)
		if s ~= "" and s ~= "charbase" then return s end
	end

	local slot = slotOf(sprite)
	if slot >= 0 then return "x" .. slot end
	return "x"
end

-- [slot] = { slot, sprite, base, tag }；teamTags[tag] = slot（上一轮扫描结果）
local slotInfo = {}
local teamTags = {}
local warnedTags = {}

local function refreshTeam()
	if type(EEex_Sprite_GetInPortrait) ~= "function" then return {} end

	local infos = {}
	for i = 0, SLOT_COUNT - 1 do
		local sprite
		pcall(function() sprite = EEex_Sprite_GetInPortrait(i) end)
		if sprite then
			infos[#infos + 1] = { slot = i, sprite = sprite, base = baseTag(sprite) }
		end
	end

	local used = {}
	for _, info in ipairs(infos) do
		local tag = info.base
		if used[tag] then
			local suffix = "_" .. info.slot
			tag = info.base:sub(1, MAX_TAG - #suffix) .. suffix
			if not warnedTags[tag] then
				warnedTags[tag] = true
				print("[gscs] 警告：两个队员的 resref 相同（" .. info.base .. "），后来者按 " .. tag .. " 记账")
			end
		end
		used[tag] = true
		info.tag = tag
	end

	local newTeam = {}
	for _, info in ipairs(infos) do newTeam[info.tag] = info.slot end
	for tag in pairs(teamTags) do
		if not newTeam[tag] then
			-- 离队：把最后不到 5 秒的增量立刻写掉，键留在 GAM 里等回队
			flushTag(tag)
		end
	end
	teamTags = newTeam

	slotInfo = {}
	for _, info in ipairs(infos) do
		slotInfo[info.slot] = info
		ensureTag(info.tag)
	end
	return infos
end

-- 事件路径：缓存命中就用缓存；resref 变了（换人 / 重建精灵）才重扫
local function tagForSlot(slot, sprite)
	local info = slotInfo[slot]
	if info and baseTag(sprite) == info.base then return info.tag end
	refreshTeam()
	info = slotInfo[slot]
	if info and baseTag(sprite) == info.base then return info.tag end
	return baseTag(sprite)
end

-- 非队员来源：看 m_lSummonedBy 是不是队员（召唤物归属）
local function summonOwnerSprite(sprite)
	if not sprite then return nil end

	local ok, id = pcall(function() return sprite.m_lSummonedBy.m_Instance end)
	if not ok or type(id) ~= "number" or id == 0 or id == -1 then return nil end

	local ok2, owner = pcall(EEex_GameObject_Get, id)
	if not ok2 or not owner then return nil end

	local ok3, isSprite = pcall(EEex_GameObject_IsSprite, owner, true)
	if not ok3 or not isSprite then return nil end

	return owner
end

-- 会话/读档同步：伤害与治疗事件都走这里
local function syncSession(now)
	-- 时间倒退 = 换了一份存档 / 新游戏：此时 GAM 已经是新档的，
	-- 把旧时间线的内存值写进去等于污染新档，所以只丢不写。
	-- 时间前跳（长休息）= 同一档：先落盘再读回来，最多丢 5 秒。
	if not meta.loaded or (meta.seen and (now < meta.lastTick - LOAD_JUMP or now > meta.lastTick + LONG_JUMP)) then
		if meta.loaded and now >= meta.lastTick then flushAcc() end
		loadAcc()
		dirtyTags = {}
		sumDirty = false
		meta.lastFlush = now
		last, lastSummonBy, lastTaken = {}, {}, {}
		lastHeal, lastHealRecv = {}, {}
		lastTakenSummon = {}
		lastSummon = newRow()
		battle.active = false
	end
	meta.seen = true
	meta.lastTick = now
end

------------------------------------------------------------
-- 战斗边界
------------------------------------------------------------
local function startBattle(now, area)
	cur, curSummonBy, curTaken = {}, {}, {}
	curHeal, curHealRecv = {}, {}
	curTakenSummon = {}
	curSummon = newRow()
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
		last, lastSummonBy, lastTaken = cur, curSummonBy, curTaken
		lastHeal, lastHealRecv = curHeal, curHealRecv
		lastTakenSummon = curTakenSummon
		lastSummon = curSummon
	end
	cur, curSummonBy, curTaken = {}, {}, {}
	curHeal, curHealRecv = {}, {}
	curTakenSummon = {}
	curSummon = newRow()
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

local function rowIn(map, tag)
	local r = map[tag]
	if not r then r = newRow(); map[tag] = r end
	return r
end

local function kindsIn(map, tag)
	local r = map[tag]
	if not r then r = newKinds(); map[tag] = r end
	return r
end

------------------------------------------------------------
-- 出口：HP 差 = 实际伤害（可为负），按符号累加到 tag 上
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

	syncSession(now)

	tickBattle(now, area)

	local srcSlot = rec.srcSlot
	local dstSlot = rec.dstSlot
	local srcTag, ownerTag, ownerSlot = nil, nil, -1

	if srcSlot >= 0 and sourceSprite then
		srcTag = tagForSlot(srcSlot, sourceSprite)
	elseif sourceSprite then
		local owner = summonOwnerSprite(sourceSprite)
		if owner then
			ownerSlot = slotOf(owner)
			if ownerSlot >= 0 then ownerTag = tagForSlot(ownerSlot, owner) end
		end
	end

	local dstTag = nil
	if dstSlot >= 0 and targetSprite then
		dstTag = tagForSlot(dstSlot, targetSprite)
	end

	-- 目标不是队员：看它是不是队员的召唤物（承伤不分类型，只记总数到主人名下）
	local dstOwnerSlot, dstOwnerTag = -1, nil
	if not dstTag and taken > 0 and targetSprite then
		local owner = summonOwnerSprite(targetSprite)
		if owner then
			dstOwnerSlot = slotOf(owner)
			if dstOwnerSlot >= 0 then dstOwnerTag = tagForSlot(dstOwnerSlot, owner) end
		end
	end

	-- 只有「队员造成 / 队员召唤物造成 / 队员承受 / 队员召唤物承受」才续战斗、才入账
	if srcSlot >= 0 or ownerSlot >= 0 or dstSlot >= 0 or dstOwnerSlot >= 0 then
		if not battle.active then
			startBattle(now, area)
			counters.battles = counters.battles + 1
		end
		battle.lastTick = now
		battle.lastDamageTick = now
		battle.events = battle.events + 1

		if taken ~= 0 then
			local idx = typeIndex(rec.typeBits)
			if srcTag then
				local row = ensureTag(srcTag)
				row[idx] = row[idx] + taken
				local c = rowIn(cur, srcTag)
				c[idx] = c[idx] + taken
				counters.sessionTotal = counters.sessionTotal + taken
				dirtyTags[srcTag] = true
			elseif ownerTag then
				ensureTag(ownerTag)
				accSummon[idx] = accSummon[idx] + taken
				accSummonBy[ownerTag][idx] = accSummonBy[ownerTag][idx] + taken
				curSummon[idx] = curSummon[idx] + taken
				local cb = rowIn(curSummonBy, ownerTag)
				cb[idx] = cb[idx] + taken
				counters.sessionTotal = counters.sessionTotal + taken
				dirtyTags[ownerTag] = true
				sumDirty = true
			end
		end

		-- 承伤：只记队员为目标、只记正的 HP 差（负的是治疗/抗性>100%，不进这个桶）
		if dstTag and taken > 0 then
			ensureTag(dstTag)
			local k = damageKind(rec.typeBits)
			accTaken[dstTag][k] = accTaken[dstTag][k] + taken
			local tk = kindsIn(curTaken, dstTag)
			tk[k] = tk[k] + taken
			dirtyTags[dstTag] = true
		end

		-- 召唤物承伤：主人是队员才算，不分类型，单个数
		if dstOwnerTag and taken > 0 then
			ensureTag(dstOwnerTag)
			accTakenSummon[dstOwnerTag] = (accTakenSummon[dstOwnerTag] or 0) + taken
			curTakenSummon[dstOwnerTag] = (curTakenSummon[dstOwnerTag] or 0) + taken
			dirtyTags[dstOwnerTag] = true
		end

		if now - meta.lastFlush >= FLUSH_INTERVAL then
			refreshTeam()   -- 顺带发现换人/离队，先把离队者的增量写掉
			flushAcc()
		end
	end
end

------------------------------------------------------------
-- 治疗：CGameEffectHeal::ApplyEffect（opcode 17）
--   EEex 没有现成钩子，这里自装。写法照 EEex 自己的 *_Patch.lua 和
--   StickLuaFunctions（M_Stick.lua）——两者都是同一个套路：
--     ① 先 EEex_DisableCodeProtection()，打完补丁再 EEex_EnableCodeProtection()。
--        InfinityLoader 会把 .text 设成 protected（DLL 里能查到 setSegmentProtection），
--        不关就写不进去。EEex 每个 Patch 脚本都成对包着，这是必做动作。
--     ② 用 EEex_HookAfterRestoreWithLabels 生成桩：它自己存原字节、拼回跳、管对齐；
--        不要手搓 JITNear + JITAt。
--     ③ 桩里的临时空间用 #MAKE_SHADOW_SPACE / #SHADOW_SPACE_BOTTOM 宏算，
--        不要写死 [rsp+数字]——GenLuaCall 自己的参数槽也在同一块空间里，容易撞车。
--     ④ 入口是函数第 1 条指令（4 条 push，共 5 字节），此时 rsp ≡ 8 mod 16，要 #STACK_MOD(8)；
--        出口在函数体内（已 sub rsp,0x50），rsp 已对齐，不加。
------------------------------------------------------------
local HEAL_ENTRY_SIG = { 0x40, 0x53, 0x55, 0x56, 0x57 }   -- push rbx/rbp/rsi/rdi（函数开头 5 字节）
local HEAL_EXIT_SIG  = { 0xC7, 0x85, 0x14, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }
local HEAL_ENTRY_SIZE = 5
local HEAL_EXIT_SIZE = 10

-- 每个版本一套地址。`probe` 是 .text 里一段 16 字节 0xCC 对齐填充
-- （写探针用；每个构建的地址不同，写之前还要再确认一次全是 0xCC）。
local HEAL_TARGETS = {
	-- 入口 = 函数起点（rcx = this/effect，rdx = 目标 sprite，已按 Baldur.exe 反汇编核对）
	-- 出口 = mov dword ptr [rbp+0x114], 1（rbp = effect，rsi = sprite，所有分支都汇到这里）
	["2.7"] = { name = "BG2EE 2.7.3.0", entry = 0x1401B50E0, exit = 0x1401B54C4, probe = 0x140020C30 },
	["2.6"] = { name = "BG2EE 2.6.6.0", entry = 0x1401B4ED0, exit = 0x1401B52B4, probe = 0x140020C10 },
}

-- 版本识别（做法借鉴 StickLuaFunctions）：EEex 的 pattern 表已经按 exe 版本解析出地址，
-- 拿一个我们本来就依赖的 hook label 当指纹，比逐字节猜更直接。
-- 两个值由 InfinityLoader.db 的 pattern + ADD 在两个构建上算出来并核对过。
local VERSION_LABEL = "Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations"
local VERSION_LABEL_DONE = "Hook-CGameEffectDamage::ApplyEffect()-OnDone"
local VERSION_FINGERPRINT = {
	[0x1401AD03A] = "2.6",
	[0x1401AD24A] = "2.7",
}

local function detectVersionByLabel()
	local ok, v = pcall(EEex_Label, VERSION_LABEL)
	if not ok or type(v) ~= "number" then return nil end
	return VERSION_FINGERPRINT[v]
end

-- 伤害钩子路径也做一次指纹：EEex 的 pattern 表按 exe 版本解析地址，
-- 两个 label 都在才是已知构建；认不出来只警告，不拦伤害统计（那条路按函数名接管）。
local function probeVersion()
	local ver = detectVersionByLabel()
	gscs.gameVersion = ver
	local okS, startAddr = pcall(EEex_Label, VERSION_LABEL)
	local okD, doneAddr = pcall(EEex_Label, VERSION_LABEL_DONE)
	-- Lua 5.2 的 %X 装不下 0x1401AD24A 这种大于 2^31 的地址，交给 EEex 转
local function verHex(v)
	local ok, h = pcall(EEex_ToHex, v, 8)
	if ok and type(h) == "string" then return h end
	return tostring(v)
end

local function fmt(v, ok)
		if ok and type(v) == "number" and v > 0 then return verHex(v) end
		return "?"
	end
	if ver then
		print(string.format("[gscs] 版本指纹：%s（入口=%s 出口=%s）",
			ver, fmt(startAddr, okS), fmt(doneAddr, okD)))
	else
		print(string.format("[gscs] 版本指纹未识别（入口=%s 出口=%s）：伤害统计照常，治疗钩子按签名兜底",
			fmt(startAddr, okS), fmt(doneAddr, okD)))
	end
	return ver
end

local healStack = {}
local healCounters = { events = 0, orphan = 0, mismatch = 0, errors = 0, self = 0 }
gscs.healCounters = healCounters

local function healSigMatch(addr, sig)
	for i = 1, #sig do
		local ok, b = pcall(EEex_ReadU8, addr + i - 1)
		if not ok or b ~= sig[i] then return false end
	end
	return true
end

local function spriteById(id)
	if type(id) ~= "number" or id <= 0 then return nil end
	local ok, obj = pcall(EEex_GameObject_Get, id)
	if not ok or not obj then return nil end
	local ok2, isSprite = pcall(EEex_GameObject_IsSprite, obj, true)
	if not ok2 or not isSprite then return nil end
	return obj
end

-- 提供者：队员本人 → 该队员；队员的召唤物 → 主人；其余（敌人/友军 NPC/未知）不算
local function healProviderTag(rec)
	local sp = spriteById(rec.srcId)
	if not sp then return nil end
	local slot = slotOf(sp)
	if slot >= 0 then return tagForSlot(slot, sp) end
	local owner = summonOwnerSprite(sp)
	if owner then
		local oslot = slotOf(owner)
		if oslot >= 0 then return tagForSlot(oslot, owner) end
	end
	return nil
end

local function recordHeal(rec, healed, targetSprite)
	local dstSlot = slotOf(targetSprite)
	local dstTag = nil
	if dstSlot >= 0 then dstTag = tagForSlot(dstSlot, targetSprite) end

	local srcTag = healProviderTag(rec)
	if not srcTag and not dstTag then return end

	if srcTag then
		-- 1 = 给队伍（受益者是队员），2 = 其他（召唤物 / 友军 / 误伤）
		local k = (dstSlot >= 0) and 1 or 2
		ensureTag(srcTag)
		accHeal[srcTag][k] = accHeal[srcTag][k] + healed
		local ch = curHeal[srcTag]
		if not ch then ch = newKinds(); curHeal[srcTag] = ch end
		ch[k] = ch[k] + healed
		dirtyTags[srcTag] = true
	end
	if dstTag then
		ensureTag(dstTag)
		accHealRecv[dstTag] = accHealRecv[dstTag] + healed
		curHealRecv[dstTag] = (curHealRecv[dstTag] or 0) + healed
		dirtyTags[dstTag] = true
	end
end

-- 血量上限：优先 derived（含体质/装备加成，CDerivedStatsTemplate 0x4），取不到退回 CRE 头里的 base。
-- 用途：痊愈术这类「按上限百分比加」的效果会把 HP 加到上限之上（128 + 145 = 273），
-- 引擎下一 tick 才夹回 145，出口那一刻读到的是瞬时值 → 必须夹一次，否则提供量会多算。
local function maxHpOf(sprite)
	if not sprite then return 0 end
	local ok, v = pcall(function() return sprite.m_derivedStats.m_nMaxHitPoints end)
	if ok and type(v) == "number" and v > 0 then return v end
	ok, v = pcall(function() return sprite.m_baseStats.m_maxHitPointsBase end)
	if ok and type(v) == "number" and v > 0 then return v end
	return 0
end

function gsCombatStats_HealStart(effect, targetSprite)
	local hp, tid, maxHp = 0, -1, 0
	if targetSprite then
		hp = targetSprite.m_baseStats.m_hitPoints or 0
		tid = targetSprite.m_id or -1
		maxHp = maxHpOf(targetSprite)
	end

	local srcId, srcType, amt = -1, 0, 0
	if effect then
		local v = effect.m_sourceId
		if type(v) == "number" then srcId = v end
		v = effect.m_sourceType
		if type(v) == "number" then srcType = v end
		v = effect.m_effectAmount
		if type(v) == "number" then amt = v end
	end
	local res = effect and resOf(effect) or ""

	healStack[#healStack + 1] = { hp = hp, tid = tid, maxHp = maxHp,
		srcId = srcId, srcType = srcType, res = res, amt = amt }
	-- 只装入口时没有出口来配对，这里限个长度防止无限增长
	if #healStack > 64 then healStack = {} end

	if gscs.DEBUG_HEAL then
		local line = string.format(
			"[gscs] HL-IN hp=%d max=%d srcId=%d srcType=%d srcRes=[%s] amtIn=%d dstSlot=%d tid=%d",
			hp, maxHp, srcId, srcType, res, amt, slotOf(targetSprite), tid)
		print(line)
		fileLog(line)
	end
end

function gsCombatStats_HealDone(targetSprite)
	local rec = table.remove(healStack)
	if not rec then
		healCounters.orphan = healCounters.orphan + 1
		if healCounters.orphan <= 3 then print("[gscs] HEAL ORPHAN 出口没有配对的入口") end
		return
	end

	-- 配对校验：入口记的是目标 m_id，出口给的也应是同一个精灵。
	-- 函数只有一个出口、不会漏配；这里只防「中途又嵌套了一次治疗」把栈搞乱。
	local tid = targetSprite and targetSprite.m_id or -1
	if rec.tid ~= -1 and tid ~= -1 and rec.tid ~= tid then
		healCounters.mismatch = healCounters.mismatch + 1
		if healCounters.mismatch <= 3 then
			print(string.format("[gscs] HEAL PAIR-MISMATCH 入口 tid=%d 出口 tid=%d（丢弃）", rec.tid, tid))
		end
		return
	end

	local hpNow = targetSprite and targetSprite.m_baseStats.m_hitPoints or 0
	-- 夹到上限：痊愈术按「上限的 100%」加，128 会先变成 273，下一 tick 才夹回 145，
	-- 出口那一刻的差值虚高（多算 128）。上限读不到（=0）就不夹。
	if rec.maxHp and rec.maxHp > 0 and hpNow > rec.maxHp then hpNow = rec.maxHp end
	local healed = hpNow - rec.hp
	healCounters.events = healCounters.events + 1

	if gscs.DEBUG_HEAL then
		local sp = spriteById(rec.srcId)
		local line = string.format(
			"[gscs] HL #%d hp=%d->%d max=%d healed=%d srcId=%d srcSlot=%d srcType=%d srcRes=[%s] amtIn=%d dstSlot=%d tid=%d",
			healCounters.events, rec.hp, hpNow, rec.maxHp or 0, healed, rec.srcId,
			sp and slotOf(sp) or -1, rec.srcType, rec.res, rec.amt,
			slotOf(targetSprite), tid)
		print(line)
		fileLog(line)
	end

	-- srcId <= 0 = effect 根本没有来源（再生类周期自愈，实测 srcType=0/srcRes=[]/amtIn=1）。
	-- 它既不是「谁提供的治疗」，也不该算「被谁治疗」，单独计数，只写日志。
	if rec.srcId <= 0 then
		if healed > 0 then healCounters.self = healCounters.self + 1 end
		return
	end

	local now = nowTicks()
	syncSession(now)

	if gscs.HEAL_ACCOUNT and healed > 0 and targetSprite then
		local ok, err = pcall(recordHeal, rec, healed, targetSprite)
		if not ok then
			healCounters.errors = healCounters.errors + 1
			if healCounters.errors <= 3 then print("[gscs] 治疗入账出错：" .. tostring(err)) end
		end
		if now - meta.lastFlush >= FLUSH_INTERVAL then
			refreshTeam()
			flushAcc()
		end
	end
end

local function healAddrText(addr)
	-- Lua 5.2 的 %X 装不下 0x1401B50E0 这种大于 2^31 的地址，交给 EEex 转
	local ok, h = pcall(EEex_ToHex, addr, 8)
	if ok and type(h) == "string" then return h end
	return tostring(addr)
end

-- 打补丁前后关/开 InfinityLoader 的代码保护（EEex 的每个 *_Patch.lua 都这么包）
local function withCodeProtection(what, fn)
	local hasOff = type(EEex_DisableCodeProtection) == "function"
	local hasOn = type(EEex_EnableCodeProtection) == "function"
	if hasOff then
		local ok, err = pcall(EEex_DisableCodeProtection)
		if not ok then note("[gscs] " .. what .. "：关代码保护失败：" .. tostring(err)) end
	end
	local ok, err = pcall(fn)
	if hasOn then pcall(EEex_EnableCodeProtection) end
	if not ok then error(err, 0) end
	return hasOff, hasOn
end

local function installHealEntry(addr)
	note("[gscs] 治疗钩子：装入口桩…")
	withCodeProtection("入口", function()
		EEex_HookAfterRestoreWithLabels(addr, 0, HEAL_ENTRY_SIZE, HEAL_ENTRY_SIZE, {},
			EEex_FlattenTable({
				{[[
					#STACK_MOD(8)
					#MAKE_SHADOW_SPACE(80)
					mov qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-8)], rax
					mov qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-16)], rcx
					mov qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-24)], rdx
				]]},
				EEex_GenLuaCall("gsCombatStats_HealStart", {
					["args"] = {
						function(off) return {"mov qword ptr ss:[rsp+#$(1)], rcx #ENDL", {off}}, "CGameEffect" end,
						function(off) return {"mov qword ptr ss:[rsp+#$(1)], rdx #ENDL", {off}}, "CGameSprite" end,
					},
				}),
				{[[
					call_error:
					mov rdx, qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-24)]
					mov rcx, qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-16)]
					mov rax, qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-8)]
					#DESTROY_SHADOW_SPACE
				]]},
			}))
	end)
	note("[gscs] 治疗钩子：入口 ok @" .. healAddrText(addr))
end

local function installHealExit(addr)
	note("[gscs] 治疗钩子：装出口桩…")
	withCodeProtection("出口", function()
		EEex_HookAfterRestoreWithLabels(addr, 0, HEAL_EXIT_SIZE, HEAL_EXIT_SIZE, {},
			EEex_FlattenTable({
				{[[
					#MAKE_SHADOW_SPACE(56)
					mov qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-8)], rax
				]]},
				EEex_GenLuaCall("gsCombatStats_HealDone", {
					["args"] = {
						function(off) return {"mov qword ptr ss:[rsp+#$(1)], rsi #ENDL", {off}}, "CGameSprite" end,
					},
				}),
				{[[
					call_error:
					mov rax, qword ptr ss:[rsp+#SHADOW_SPACE_BOTTOM(-8)]
					#DESTROY_SHADOW_SPACE
				]]},
			}))
	end)
	note("[gscs] 治疗钩子：出口 ok @" .. healAddrText(addr))
end

local function bytesHex(addr, count)
	local out = {}
	for i = 0, count - 1 do
		local ok, b = pcall(EEex_ReadU8, addr + i)
		out[#out + 1] = ok and string.format("%02X", b) or "??"
	end
	return table.concat(out, " ")
end

local function installHealHook()
	if gscs.healHookActive then return end
	if not gscs.HEAL_HOOK_EXPERIMENTAL then
		note("[gscs] 治疗钩子：已停用（gscs.HEAL_HOOK_EXPERIMENTAL=false），要试请改回 true。")
		return
	end
	if type(EEex_HookAfterRestoreWithLabels) ~= "function"
		or type(EEex_GenLuaCall) ~= "function"
		or type(EEex_ReadU8) ~= "function" then
		note("[gscs] 缺少钩子 API，治疗统计未安装")
		return
	end

	note("[gscs] 治疗钩子：代码保护开关 API="
		.. tostring(type(EEex_DisableCodeProtection) == "function" and type(EEex_EnableCodeProtection) == "function"))

	note("[gscs] 治疗钩子：JIT 自检…")
	-- 注意：EEex_FlattenTable 只拍平一层，JITNear/JITAt 都只吃「字符串/数字」元素；
	-- 多套一层 {{...}} 会报 "Unexpected type encountered during JIT at index N: table"。
	local okJ, probe = pcall(EEex_JITNear, { "ret #ENDL" })
	if not okJ or type(probe) ~= "number" then
		note("[gscs] 治疗钩子：JIT 自检失败：" .. tostring(probe))
		return
	end
	note("[gscs] 治疗钩子：JIT 自检 ok @" .. healAddrText(probe))

	note("[gscs] 治疗钩子：核对字节签名…")
	-- 先用 EEex 的 label 指纹认版本，认不出来再按签名挨个试。
	-- 两条路最后都要过签名校验，所以认错版本也不会打错地址。
	local ver = gscs.gameVersion or detectVersionByLabel()
	gscs.healVersion = ver
	local candidates = {}
	if ver and HEAL_TARGETS[ver] then
		candidates[1] = HEAL_TARGETS[ver]
	else
		candidates = { HEAL_TARGETS["2.7"], HEAL_TARGETS["2.6"] }
	end
	note("[gscs] 治疗钩子：版本指纹=" .. tostring(ver or "未识别"))

	local target
	for _, t in ipairs(candidates) do
		if healSigMatch(t.entry, HEAL_ENTRY_SIG) and healSigMatch(t.exit, HEAL_EXIT_SIG) then
			target = t
			break
		end
	end
	if not target then
		note("[gscs] 没找到 CGameEffectHeal::ApplyEffect 的签名（2.6 / 2.7 都不匹配），治疗统计未安装")
		return
	end

	-- 诊断：往该版本登记的死区（16 字节 0xCC）写一次，验证「关掉代码保护后 JITAt 能不能写 .text」。
	-- 先逐字节确认是 0xCC 再写：地址表只覆盖已知构建，别的版本不能盲写。
	if gscs.HEAL_PROBE then
		local zone = target.probe
		local clean, badAt = zone ~= nil, -1
		if zone then
			for i = 0, 15 do
				local okB, b = pcall(EEex_ReadU8, zone + i)
				if not okB or b ~= 0xCC then
					clean, badAt = false, i
					break
				end
			end
		end
		if not zone then
			note("[gscs] 治疗钩子：该版本没登记死区，跳过探针")
		elseif not clean then
			note(string.format("[gscs] 治疗钩子：跳过探针（死区 +%d 不是 0xCC），继续装钩子", badAt))
		else
			note("[gscs] 治疗钩子：试写死区 @" .. healAddrText(zone) .. "…")
			local okP, errP = pcall(withCodeProtection, "死区", function()
				EEex_JITAt(zone, { "jmp short " .. EEex_JITNear({ "ret #ENDL" }) })
			end)
			if okP then
				note("[gscs] 治疗钩子：死区写入 ok：" .. bytesHex(zone, 8))
			else
				note("[gscs] 治疗钩子：死区写入失败（继续装钩子）：" .. tostring(errP))
			end
		end
	end

	note("[gscs] 治疗钩子：装入口 " .. target.name .. " @" .. healAddrText(target.entry))
	local ok1, err1 = pcall(installHealEntry, target.entry)
	if not ok1 then
		note("[gscs] 治疗入口钩子安装失败：" .. tostring(err1))
		return
	end

	if gscs.HEAL_EXIT_HOOK then
		note("[gscs] 治疗钩子：装出口 @" .. healAddrText(target.exit))
		local ok2, err2 = pcall(installHealExit, target.exit)
		if not ok2 then
			note("[gscs] 治疗出口钩子安装失败：" .. tostring(err2))
			return
		end
		gscs.healExitActive = true
	end

	gscs.healHookActive = true
	note(string.format("[gscs] 治疗钩子已安装（%s），出口=%s，入账=%s",
		target.name, tostring(gscs.healExitActive == true), tostring(gscs.HEAL_ACCOUNT)))
end

gscs.installHealHook = installHealHook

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
function gsCombatStats_GetParty()
	local out = {}
	if not meta.loaded then return out end
	local infos = refreshTeam()
	for _, info in ipairs(infos) do
		out[#out + 1] = {
			slot   = info.slot,
			tag    = info.tag,
			resref = resrefOf(info.sprite),
			name   = displayNameOf(info.sprite),
			uuid   = uuidOf(info.sprite),
		}
	end
	return out
end

function gsCombatStats_GetStats()
	return {
		acc = acc, accSummon = accSummon, accSummonBy = accSummonBy, accTaken = accTaken,
		accHeal = accHeal, accHealRecv = accHealRecv, accTakenSummon = accTakenSummon,
		cur = cur, curSummon = curSummon, curSummonBy = curSummonBy, curTaken = curTaken,
		curHeal = curHeal, curHealRecv = curHealRecv, curTakenSummon = curTakenSummon,
		last = last, lastSummon = lastSummon, lastSummonBy = lastSummonBy, lastTaken = lastTaken,
		lastHeal = lastHeal, lastHealRecv = lastHealRecv, lastTakenSummon = lastTakenSummon,
		meta = meta, battle = battle, types = TYPE_NAMES, kinds = KIND_KEYS,
		party = gsCombatStats_GetParty(),
	}
end

------------------------------------------------------------
-- 面板（.menu）：一个页面 + 三个视图（累计 / 本场 / 上一场）
-- 加载：EEex_Menu_LoadFile("gscsui") 必须在 UI 主文件加载完成后调；
-- 显示：Infinity_PushMenu 传的是 .menu 里的 name，不是文件名。
------------------------------------------------------------
local PANEL_NAME = "GSCS_Menu"
local PANEL_RESREF = "gscsui"
local VIEW_LABEL = { acc = "累计", cur = "本场", last = "上一场" }
gscs.view = "acc"
gscs.panelOpen = false
local panelRefreshedAt = 0

local function viewSet()
	if gscs.view == "cur" then
		return cur, curTaken, curTakenSummon, curHeal, curHealRecv, curSummon
	elseif gscs.view == "last" then
		return last, lastTaken, lastTakenSummon, lastHeal, lastHealRecv, lastSummon
	end
	return acc, accTaken, accTakenSummon, accHeal, accHealRecv, accSummon
end

-- 只统计「当前在队」的人：离队者的行还在内存里，但不该出现在面板
local function partyRowTotal(rows)
	local total = 0
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		local row = info and rows[info.tag]
		if row then
			for t = 1, TYPE_COUNT do total = total + row[t] end
		end
	end
	return total
end

-- 面板不缓存 tag：只按槽位查 slotInfo（tag 在 refreshTeam 时已经算好）
local function panelInfo(i)
	return slotInfo[i]
end

function gsCombatStats_PanelHas(i)
	return panelInfo(i) ~= nil
end

function gsCombatStats_PanelName(i)
	local info = panelInfo(i)
	if not info then return "" end
	return displayNameOf(info.sprite)
end

function gsCombatStats_PanelOut(i)
	local info = panelInfo(i)
	if not info then return "" end
	local rows = select(1, viewSet())
	local row = rows[info.tag]
	if not row then return "0" end
	local total = 0
	for t = 1, TYPE_COUNT do total = total + row[t] end
	return tostring(total)
end

function gsCombatStats_PanelTaken(i)
	local info = panelInfo(i)
	if not info then return "" end
	local _, taken, takenSummon = viewSet()
	local k = taken[info.tag]
	local p = k and k[1] or 0
	local m = k and k[2] or 0
	local s = takenSummon[info.tag] or 0
	return p .. " / " .. m .. " / " .. s
end

function gsCombatStats_PanelHeal(i)
	local info = panelInfo(i)
	if not info then return "" end
	local _, _, _, heal, recv = viewSet()
	local h = heal[info.tag]
	return (h and h[1] or 0) .. " / " .. (h and h[2] or 0) .. " / " .. (recv[info.tag] or 0)
end

function gsCombatStats_PanelTitle()
	local label = VIEW_LABEL[gscs.view] or "?"
	-- 会话已销毁（退出到主菜单）时不能碰引擎对象，否则面板还会被画一帧就崩
	if not meta.loaded then return label end
	-- 每帧都会求值：队伍扫描限到 1 秒一次，避免 24 个 text lua 各扫一遍
	local now = nowTicks()
	if now - panelRefreshedAt >= 30 then
		panelRefreshedAt = now
		refreshTeam()
	end
	if gscs.view == "cur" then
		if not battle.active then return label .. " · 无战斗" end
		local secs = math.floor(math.max(0, battle.lastTick - battle.startTick) / 30)
		return string.format("%s · %d 秒 · %d 事件", label, secs, battle.events)
	end
	return label
end

function gsCombatStats_PanelFooter()
	local rows, _, _, _, _, sum = viewSet()
	local summon = 0
	if sum then
		for t = 1, TYPE_COUNT do summon = summon + (sum[t] or 0) end
	end
	return string.format("队伍输出 %d · 召唤物 %d", partyRowTotal(rows), summon)
end

function gsCombatStats_SetView(v)
	if VIEW_LABEL[v] then gscs.view = v end
	return ""
end

function gsCombatStats_CycleView()
	if gscs.view == "acc" then
		gscs.view = "cur"
	elseif gscs.view == "cur" then
		gscs.view = "last"
	else
		gscs.view = "acc"
	end
	return ""
end

local function panelOnStack()
	if type(Infinity_IsMenuOnStack) == "function" then
		local ok, on = pcall(Infinity_IsMenuOnStack, PANEL_NAME)
		if ok then return on == true or on == 1 end
	end
	return gscs.panelOpen
end

function gsCombatStats_PanelIsOpen()
	return panelOnStack()
end

function gsCombatStats_PanelOpen()
	if not gscs.menuLoaded then
		print("[gscs] 面板未加载（EEex_Menu_LoadFile 失败？），F8 无效")
		return ""
	end
	if type(Infinity_PushMenu) ~= "function" then return "" end
	if panelOnStack() then return "" end
	panelRefreshedAt = 0   -- 下一次求值立刻刷新队伍
	pcall(Infinity_PushMenu, PANEL_NAME)
	gscs.panelOpen = true
	return ""
end

function gsCombatStats_PanelClose()
	gscs.panelOpen = false
	if type(Infinity_PopMenu) == "function" then
		pcall(Infinity_PopMenu, PANEL_NAME)
	end
	return ""
end

-- 退出到主菜单 / 读档 / 关游戏时调用：引擎已经清掉会话，但菜单栈还留着，
-- 面板会挂在主菜单上，下次进游戏点一下就崩。所以先把它弹掉再放掉状态。
function gsCombatStats_PanelForceClose(reason)
	local wasOpen = panelOnStack()
	if wasOpen and type(Infinity_PopMenu) == "function" then
		local ok, err = pcall(Infinity_PopMenu, PANEL_NAME)
		if not ok then print("[gscs] 强制收起面板失败：" .. tostring(err)) end
	end
	gscs.panelOpen = false
	panelRefreshedAt = 0
	if wasOpen then
		note("[gscs] 会话结束：收起面板（" .. tostring(reason) .. "）")
	end
	return wasOpen
end

function gsCombatStats_PanelToggle()
	if panelOnStack() then return gsCombatStats_PanelClose() end
	return gsCombatStats_PanelOpen()
end

-- 把面板绑到父 HUD 的 onClose（EEex 自己的 B3EffMen / buffbot 都是这个写法）：
-- HUD 一收（回主菜单、换界面）就立刻收面板，比 AddDestroyedListener 早，
-- 也不会把残栈留给下一次进游戏。onOpen 不自动开面板（仍由 F8 决定）。
local actionbarOnCloseWrapper = nil

function gsCombatStats_HookActionbarClose()
	if type(EEex_Menu_Find) ~= "function"
		or type(EEex_Menu_GetItemFunction) ~= "function"
		or type(EEex_Menu_SetItemFunction) ~= "function" then
		return false
	end
	local menu = EEex_Menu_Find("WORLD_ACTIONBAR")
	if not menu or not menu.reference_onClose then return false end

	local current = EEex_Menu_GetItemFunction(menu.reference_onClose)
	-- 同一次 UI 载入里被调用两次时不要重复包（链会越套越长）
	if actionbarOnCloseWrapper and current == actionbarOnCloseWrapper then return true end

	local old = type(current) == "function" and current or function() end
	actionbarOnCloseWrapper = function()
		-- 先收自己的，再让 HUD 走原逻辑（顺序与 buffbot 一致）
		pcall(gsCombatStats_PanelForceClose, "actionbar close")
		return old()
	end
	EEex_Menu_SetItemFunction(menu.reference_onClose, actionbarOnCloseWrapper)
	return true
end

local function fmtRow(row)
	if not row then return "-" end
	local parts = {}
	for t = 1, TYPE_COUNT do
		if row[t] ~= 0 then parts[#parts + 1] = TYPE_NAMES[t] .. "=" .. row[t] end
	end
	if #parts == 0 then return "-" end
	return table.concat(parts, " ")
end

local function fmtMemberRows(map, infos)
	local out = {}
	for _, info in ipairs(infos) do
		out[#out + 1] = "slot" .. info.slot .. " tag=" .. info.tag .. ": " .. fmtRow(map[info.tag])
	end
	if #out == 0 then out[1] = "（队伍为空）" end
	return out
end

local function fmtSummonLine(sumRow, byMap, infos)
	local line = "召唤物合计: " .. fmtRow(sumRow)
	for _, info in ipairs(infos) do
		local r = fmtRow(byMap[info.tag])
		if r ~= "-" then line = line .. " | " .. info.tag .. ": " .. r end
	end
	return line
end

local function fmtKindRow(row)
	if not row then return KIND_KEYS[1] .. "=0 " .. KIND_KEYS[2] .. "=0" end
	return KIND_KEYS[1] .. "=" .. row[1] .. " " .. KIND_KEYS[2] .. "=" .. row[2]
end

local function fmtDefenseRows(infos, takenMap, healMap, recvMap, summonTakenMap)
	local out = {}
	for _, info in ipairs(infos) do
		local hl = healMap[info.tag]
		out[#out + 1] = string.format(
			"slot%d tag=%s: %s | 召唤物承伤=%d | 治疗 队伍=%d 其他=%d 受到=%d",
			info.slot, info.tag, fmtKindRow(takenMap[info.tag]), summonTakenMap[info.tag] or 0,
			hl and hl[1] or 0, hl and hl[2] or 0, recvMap[info.tag] or 0)
	end
	if #out == 0 then out[1] = "（队伍为空）" end
	return out
end

function gsCombatStats_Dump()
	if not meta.loaded then loadAcc() end
	if not meta.loaded then
		print("[gscs] 没有可读的 GAM 变量（先进游戏再按 F9）")
		return
	end
	pcall(function() tickBattle(nowTicks(), areaResref()) end)
	local infos = refreshTeam()

	local song, enemy = engineCombatSignals()
	print(string.format(
		"[gscs] === 本次会话 events=%d heal=%d self=%d battles=%d sum=%d | 引擎 counter=%d enemy=%d 战斗=%s ===",
		counters.events, healCounters.events, healCounters.self, counters.battles, counters.sessionTotal, song, enemy,
		battle.active and "进行中" or "无"))

	-- 队伍身份：tag 是记账维度（EEex UUID），pidx/cidx 都会随换位变化。
	print(string.format(
		"[gscs] === 队伍身份 人数=%d（pidx 头像序 / cidx 队伍序会变；记账按 tag = EEex UUID）===",
		#infos))
	for _, info in ipairs(infos) do
		local cidx = -2
		local okC, c = pcall(EEex_Sprite_GetCharacterIndex, info.sprite)
		if okC and type(c) == "number" then cidx = c end

		local uuid = uuidOf(info.sprite)
		local uuidText = "-"
		if uuid then
			local okH, hex = pcall(EEex_ToHex, uuid, 16)
			if okH and type(hex) == "string" then
				uuidText = hex
			else
				uuidText = string.format("%.0f", uuid)
			end
		end

		print(string.format("[gscs] pidx=%d cidx=%d resref=[%s] tag=%s name=[%s] uuid=%s",
			info.slot, cidx, resrefOf(info.sprite), info.tag, displayNameOf(info.sprite), uuidText))
	end

	print("[gscs] === 累计（存档，含此前所有战斗）type_count=" .. TYPE_COUNT .. " ===")
	for _, line in ipairs(fmtMemberRows(acc, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(accSummon, accSummonBy, infos))
	print("[gscs] 承伤（phys=物理 / magic=非物理）:")
	for _, line in ipairs(fmtDefenseRows(infos, accTaken, accHeal, accHealRecv, accTakenSummon)) do print("[gscs] " .. line) end

	print("[gscs] === 本场 tick=" .. battle.lastTick .. " events=" .. battle.events .. " ===")
	for _, line in ipairs(fmtMemberRows(cur, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(curSummon, curSummonBy, infos))
	print("[gscs] 承伤:")
	for _, line in ipairs(fmtDefenseRows(infos, curTaken, curHeal, curHealRecv, curTakenSummon)) do print("[gscs] " .. line) end

	print("[gscs] === 上一场 ===")
	for _, line in ipairs(fmtMemberRows(last, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(lastSummon, lastSummonBy, infos))
	print("[gscs] 承伤:")
	for _, line in ipairs(fmtDefenseRows(infos, lastTaken, lastHeal, lastHealRecv, lastTakenSummon)) do print("[gscs] " .. line) end
end

------------------------------------------------------------
-- 安装：先存原函数再包装。EEex 自己的 OnDamageEffectDone 负责给
-- 「按伤害打断施法」记账，覆盖掉它会让打断失效。
------------------------------------------------------------
local function install()
	if gscs.installed then return end

	-- 先认版本（两个 EEex label 当地址指纹），日志里能看到当前跑的是哪套地址
	probeVersion()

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
-- 会话销毁（回主菜单/退游戏/读档）：
-- 先把面板从菜单栈上摘下来（否则会挂在主菜单上，下次进游戏点一下就崩），
-- 再清内存；下次进游戏重新从 GAM 读。
------------------------------------------------------------
if type(EEex_GameState_AddDestroyedListener) == "function" then
	EEex_GameState_AddDestroyedListener(function()
		local ok, err = pcall(gsCombatStats_PanelForceClose, "destroyed")
		if not ok then print("[gscs] 会话销毁收面板出错：" .. tostring(err)) end
		resetMemory()
		slotInfo = {}
		teamTags = {}
	end)
end

-- 新会话初始化：上一次如果异常退出、面板还挂在栈上，这里再兜一次
if type(EEex_GameState_AddInitializedListener) == "function" then
	EEex_GameState_AddInitializedListener(function()
		local ok = pcall(function()
			if type(Infinity_IsMenuOnStack) == "function"
				and type(Infinity_PopMenu) == "function" then
				local on = Infinity_IsMenuOnStack(PANEL_NAME)
				if on == true or on == 1 then Infinity_PopMenu(PANEL_NAME) end
			end
		end)
		gscs.panelOpen = false
		panelRefreshedAt = 0
		if not ok then print("[gscs] 初始化清面板栈失败（忽略）") end
	end)
end

------------------------------------------------------------
-- F9 打印快照 / F10 手动安装治疗钩子
------------------------------------------------------------
local F8 = (SDL_Keycode and SDL_Keycode.SDLK_F8) or 0x40000041
local F9 = (SDL_Keycode and SDL_Keycode.SDLK_F9) or 0x40000042
local F10 = (SDL_Keycode and SDL_Keycode.SDLK_F10) or 0x40000043
if type(EEex_Key_AddPressedListener) == "function" then
	EEex_Key_AddPressedListener(function(key)
		if key == F8 then
			local ok, err = pcall(gsCombatStats_PanelToggle)
			if not ok then print("[gscs] 面板开关出错：" .. tostring(err)) end
		elseif key == F9 then
			local ok, err = pcall(gsCombatStats_Dump)
			if not ok then print("[gscs] Dump 出错：" .. tostring(err)) end
		elseif key == F10 then
			if healDisabledByFile() then
				note("[gscs] 看到 " .. HEAL_KILL_SWITCH .. "：跳过治疗钩子")
				return
			end
			print("[gscs] F10：安装治疗钩子…")
			local ok, err = pcall(installHealHook)
			if not ok then print("[gscs] 治疗钩子安装异常：" .. tostring(err)) end
		end
	end)
end

if type(EEex_Menu_AddAfterMainFileLoadedListener) == "function" then
	EEex_Menu_AddAfterMainFileLoadedListener(function()
		note("[gscs] 启动 v" .. gscs.VERSION .. "：装伤害钩子…")
		install()
		activateGate()
		note(string.format("[gscs] 伤害钩子 installed=%s gate=%s | 治疗钩子 自动装=%s",
			tostring(gscs.installed), tostring(gscs.gateActive), tostring(gscs.HEAL_HOOK)))
		if gscs.HEAL_HOOK then
			if healDisabledByFile() then
				note("[gscs] 看到 " .. HEAL_KILL_SWITCH .. "：跳过治疗钩子")
			else
				installHealHook()
			end
		end

		-- 面板：.menu 放进 override 不会自动加载，必须在这里交给引擎
		if type(EEex_Menu_LoadFile) == "function" then
			local ok, err = pcall(EEex_Menu_LoadFile, PANEL_RESREF)
			gscs.menuLoaded = ok == true
			note("[gscs] 面板注册 " .. PANEL_RESREF .. " -> " .. tostring(ok)
				.. (ok and "" or ("：" .. tostring(err))))
		else
			gscs.menuLoaded = false
			note("[gscs] 缺少 EEex_Menu_LoadFile，面板不可用")
		end

		-- 挂 WORLD_ACTIONBAR 的 onClose：HUD 收起时同步收面板
		if gsCombatStats_HookActionbarClose() then
			note("[gscs] 已挂 WORLD_ACTIONBAR.onClose")
		else
			note("[gscs] 未挂上 WORLD_ACTIONBAR.onClose（菜单 API 不可用）")
		end
	end)
else
	print("[gscs] 缺少 EEex_Menu_AddAfterMainFileLoadedListener，未安装阶段 1")
end

-- TODO（阶段 2/3）
--   * 面板：.menu + text lua，运行期 EEex_Menu_LoadFile 注册（不透明背景、右上角关闭）
--   * 手动清空「本场」/ 进战斗自动清零的开关
--   * Part 2 观察模式：记录「会削成什么」，不改数值