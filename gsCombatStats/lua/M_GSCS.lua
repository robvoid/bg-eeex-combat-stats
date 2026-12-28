-- gsCombatStats —— 战斗伤害统计 / 超模伤害削弱
-- 组成：统计本体（队员 × 伤害类型、队员承伤、召唤物归属、本场 / 上一场、落盘）
--       + 面板（F8：五视图 / 排序 / 类型下钻 / DPR 峰均 / 历史最高 / 分人曲线）
--       + 削弱层（0.23.1 起默认开启：NERF_ENABLED=true / DRYRUN=false，真的写回 effect）。
-- 记账维度：EEex UUID（队员的 m_resref 恒为 CHARBASE，区分不了人），落盘 schema 4，见设计文档 2.3.1。
--
-- 目标版本：BG2EE 2.6.6.0 / 2.7.3.0（验证基线 EEex v1.3.1）
--
-- 加载时机：UI 初始化时由引擎加载 override 里的 M_*.lua，
--           所以本文件顶层只能放纯 Lua；引擎函数一律推迟到
--           EEex_Menu_AddAfterMainFileLoadedListener 的回调里调。
--
-- F9 导出逐事件数据到 gsCombatStats_events.tsv；Shift+F9 在 EEex 控制台打印汇总快照（调试用）。

if EEex_Active == false then return end

gsCombatStats = gsCombatStats or {}
local gscs = gsCombatStats

gscs.VERSION = "0.91.1"

------------------------------------------------------------
-- 多语言取词
--   语言表由 override/M_GSCSZH.lua、M_GSCSEN.lua 注册进 GSCS_L10N_TABLES；
--   文件名必须 ≤8 字符（resref），引擎的 M_ 自动加载走 Infinity_DoFile。
--   EEex 会加载 override 里所有 M_*.lua，所以不需要 io / DoFile。
--   本文件顶层不调引擎函数：语言在第一次取词时才读，菜单求值时引擎已就绪。
------------------------------------------------------------
local L10N_FALLBACK = { "en_US", "zh_CN" }
local langCache = nil
local missingWarned = {}

local function langNow()
	if langCache then return langCache end
	local lang = ""
	if type(Infinity_GetINIString) == "function" then
		local ok, v = pcall(Infinity_GetINIString, "Language", "Text", "")
		if ok and type(v) == "string" then lang = v end
	end
	langCache = lang
	return lang
end

function gsCombatStats_T(key)
	local tables = GSCS_L10N_TABLES
	if type(tables) == "table" then
		local t = tables[langNow()]
		if t and t[key] then return t[key] end
		for i = 1, #L10N_FALLBACK do
			t = tables[L10N_FALLBACK[i]]
			if t and t[key] then return t[key] end
		end
	end
	if not missingWarned[key] then
		missingWarned[key] = true
		print("[gscs] missing i18n key: " .. tostring(key))
	end
	return "[[" .. tostring(key) .. "]]"
end

function gsCombatStats_TF(key, ...)
	return string.format(gsCombatStats_T(key), ...)
end

-- 标题行右半（视图名 + 战斗信息）在 .menu 里有两块标签按语言二选一：
-- 中文「战斗统计」19pt 约 66px 宽（到 210），从 240 起留 ~30px 间隔；
-- 英文 "Combat Stats" 同字号实测约 180px 宽（142→322），从 240 起会压住标题，
-- 所以英文块右移到 352、留同样的间隔。未知语言回退英文表，版式也跟着走英文。
function gsCombatStats_TitleRowZh()
	return langNow() == "zh_CN"
end

function gsCombatStats_TitleRowEn()
	return langNow() ~= "zh_CN"
end

-- 开关
gscs.DEBUG_DAMAGE = false   -- 每条伤害打一行（含 tick/sid/did + CGameEffect 字段）
gscs.DEBUG_TAKEN = false    -- 每条「队员承伤」打一行（承伤归类核对用）
gscs.DEBUG_BATTLE = true    -- 战斗开始/结束各打一行
-- 干扰场过滤：1 秒 0 伤害这类「假战斗」不覆盖上一场（单位：秒 / 队伍总输出点数）。
-- 两条阈值是「或」的关系：**任一条满足就算真战斗**，两条都不满足才丢（2026-12-09 用户定）。
gscs.BATTLE_MIN_SEC = 5
gscs.BATTLE_MIN_DEALT = 50
-- 引擎说「不在战斗」后，再静默这么多秒就切场，不必干等 90 s（0 = 关闭，退回只看 90 s）。
-- 依据：IESDP 的 ActuallyInCombat() 就是「战斗计数 > 0」，引擎一清场它就立刻为假。
gscs.BATTLE_QUIET = 10
gscs.DEBUG_SPARK = false    -- 曲线诊断：true 时每 2 秒记一行「纵轴/最大值/峰值列/每列秒数/末列秒数」
gscs.DEBUG_FLUSH = false    -- 每次真正写 GAM 时记一行「落盘 N 键（tick=…）」——排查「存档崩溃」时打开
gscs.ACTIVATE_GATE = true   -- 运行期开闸：等价于把 CONCENTR.2DA 的 CHECK_MODE 写成 EEex-LuaFunction=...
gscs.GATE_FUNC = "gsCombatStats_CheckConcentration"
gscs.HEAL_HOOK = true       -- 启动时自动装治疗钩子（走菜单载入回调）
gscs.HEAL_EXIT_HOOK = true  -- 出口钩子：读 HP 差（入口→出口严格 1:1，已反汇编确认单出口）
gscs.HEAL_HOOK_EXPERIMENTAL = true -- 实验开关：false 时完全不碰汇编
gscs.HEAL_PROBE = true      -- 装钩子前先往 .text 的 0xCC 死区写一次，验证 JITAt 可用
gscs.HEAL_ACCOUNT = true    -- 治疗入账（0.8.2 起默认开）：无来源的再生类自愈不入账
gscs.DEBUG_HEAL = false      -- 有实际回血的治疗打一行（含来源 id / sourceType / resref）；0 回血的噪声不写
gscs.DEBUG_HOOK = false     -- 装治疗钩子的每一步细节（自检 / 签名 / 死区探针 / 入口出口地址）——默认只留「已安装」一行
gscs.LOG_FILE = true        -- 关键步骤与 HL 同时写游戏目录的 gsCombatStats.log（崩溃后还在）
gscs.LOG_PATH = "gsCombatStats.log"
gscs.LOG_MAX = 10 * 1024 * 1024  -- 日志上限（字节）：超了就把旧文件轮转成 <名>.old（只留一份）；0 = 不限

------------------------------------------------------------
-- 崩溃安全的步骤日志
--   EEex 只往控制台 print，进程一崩窗口就跟着没了；所以关键步骤同时写文件，
--   每行 flush + close（不依赖缓冲），崩在哪一步看最后一行即可。
--   路径相对游戏根目录（和 BuffBot 的 log 同一写法）。
--   轮转：文件达到 LOG_MAX 后，下一条日志之前先把旧文件改名成 .old 再重建；
--   每次写都量大小太浪费，写满 256 KB（上限很小时按上限的一半）才量一次。
------------------------------------------------------------
local LOG = { usable = nil, checked = false, bytes = 0 }

function LOG.size(path)
	local ok, f = pcall(io.open, path, "r")
	if not ok or not f then return 0 end
	local okS, sz = false, 0
	if type(f.seek) == "function" then okS, sz = pcall(f.seek, f, "end") end
	pcall(f.close, f)
	if okS and type(sz) == "number" then return sz end
	return 0
end

function LOG.rotate(path)
	local old = path .. ".old"
	if type(os) == "table" and type(os.rename) == "function" then
		if type(os.remove) == "function" then pcall(os.remove, old) end
		if pcall(os.rename, path, old) then return end
	end
	-- 改名失败（被占用 / 没有 os.rename）：退而求其次，清空当前文件
	local ok, f = pcall(io.open, path, "w")
	if ok and f then pcall(f.close, f) end
end

local function fileLog(msg)
	if gscs.LOG_FILE == false then return end
	if LOG.usable == nil then
		LOG.usable = (type(io) == "table" and type(io.open) == "function")
	end
	if not LOG.usable then return end

	local path = gscs.LOG_PATH or "gsCombatStats.log"
	local ts = ""
	if type(os) == "table" and type(os.date) == "function" then
		local okD, d = pcall(os.date, "%H:%M:%S ")
		if okD and type(d) == "string" then ts = d end
	end
	local line = ts .. msg .. "\n"

	local maxLog = tonumber(gscs.LOG_MAX) or 0
	if maxLog > 0 then
		LOG.bytes = LOG.bytes + #line
		local every = 262144
		if maxLog < every * 2 then every = math.max(1, math.floor(maxLog / 2)) end
		if (not LOG.checked) or LOG.bytes >= every then
			LOG.checked = true
			LOG.bytes = 0
			if LOG.size(path) >= maxLog then LOG.rotate(path) end
		end
	end

	local ok, f = pcall(io.open, path, "a")
	if not ok or not f then return end

	pcall(f.write, f, line)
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
-- 只给面板用的伪类型：召唤物的伤害在类型视图里整体算一类「召唤」（和穿刺/挥砍同级），
-- 不再摊到召唤物打出的具体类型上。不落盘、不占 TYPE_COUNT，存储仍是 gsdmg_sm_* 那套。
gscs.IDX_SUMMON = IDX_OTHER + 1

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
--     gsdmg_pk<tag>           个人历史最高 DPR（一场里的最高一轮）
--     gsdmg_pk                全队历史最高 DPR（同一秒先按人求和再取 6 秒窗口）
--     gsdmg_ms/mt/mg/gt<tag>  个人最高单次：单体值 / 单体主类型 / 群体合计 / 群体主类型
--     gsdmg_ms/mt/mg/gt       全队最高单次（同一套四个值）
--     gsdmg_sum_<type>        召唤物合计
--     gsdmg_ver               schema 版本（4）
--   累计落盘；本场 / 上一场只在内存，按 tag 索引。
------------------------------------------------------------
local SLOT_COUNT = 6
local SCHEMA = 4
local MAX_TAG = 8
-- Infinity_GetGameTicks() 的单位**不是固定毫秒**，它跟游戏帧率走：
--   ticks = 2 × TIMER_UPDATES_PER_SECOND × m_gameTime
--   - m_gameTime 是引擎 gametime，固定 15 Hz（IESDP：1 tick = 1/15 秒）；
--   - TIMER_UPDATES_PER_SECOND 跟「Program Options / Maximum Frame Rate」走（初始 30；
--     EEex 的 UncapFPS 组件在 onChange 里也是把同一个选项值写进这个变量）。
--   所以 ticks/秒 = 2 × 15 × 帧率 = 30 × 帧率：30 fps → 900，60 fps → 1800。
-- 2026-12-05 的实测（3 秒墙钟涨 2460–2940 ≈ 900/s）正好对上 30 fps 的 900。
-- 0.25.x 及以前写死 1000：30 fps 下时长少算 10%、DPR 多报 11%；
-- 60 fps 下时长算长 1.8 倍、DPR 掉到 0.56 —— 就是「高帧率 DPR 减半」那个 bug。
-- 暂停时 m_gameTime 停走，所以时间轴仍然只用这个时钟（暂停不计、走位计入）。
-- 真实值由 gsCombatStats_RefreshTickScale() 在 install / 每场开始时按帧率设置。
--
-- ⚠️ 不要用 SDL 毫秒（Infinity_GetClockTicks）反推这个比例：游戏时钟本身随帧率加速
--   （m_gameTime 每秒涨 帧率/2），60 fps 下 ticks/真实秒 ≈ 3600 而 ticks/游戏秒 = 1800；
--   实测值恒等于「帧率²」= 答案 × 帧率/30，还原它要先知道帧率，那不如直接读配置。
--   （0.26.0–0.90.3 试过「差 15% 以实测为准」，把 1800 抬成 3600，0.90.4 整段删掉。）
local TICKS_PER_SEC = 900               -- 30 fps 的引擎默认值；见上面的推导
local BATTLE_GAP = 45 * TICKS_PER_SEC   -- 45 s 无伤害且引擎也说结束，才考虑切场（兜底阈值）
local BATTLE_MAX_IDLE = 300 * TICKS_PER_SEC -- 5 min：引擎一直说「还在打」时的硬上限
local BATTLE_MAX_SEC = 3600   -- 曲线秒桶的上限（1 秒 1 桶，够一场 1 小时）
                              -- 0.14.3 及以前是 300：超过 5 分钟的伤害全被夹进同一秒，
                              -- 那一列又刚好只有 1 个有效桶（×ROUND_SEC），纵轴会一路涨到几千
local ROUND_SEC = 6           -- 一轮 = 6 秒 = 6 个 1 秒桶（DPR 的窗口）
local FLUSH_INTERVAL = 5 * TICKS_PER_SEC -- 累计值最多丢 5 秒
local LOAD_JUMP = 2 * TICKS_PER_SEC -- 时间倒退超过 2 s 视为读档/新游戏
local LONG_JUMP = 4 * 3600 * TICKS_PER_SEC -- 4 h：读档到更晚的时间也按重新载入处理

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

-- 曲线秒桶：tag -> { [sec] = 该秒输出 }，只保留本场 / 上一场（纯内存）
local lastSec, lastMaxSec, lastDuration = {}, 0, 0

-- 历史最高 DPR（写 GAM）：全队一个数，队员各一个数
local peakTeam = 0
local peakTag = {}
local peakDirty = false

-- 最高单次（一次攻击 / 一次施法）：每个 tag 4 个值——单体最高 + 主类型、群体合计最高 + 主类型
-- 累计口径落盘（gsdmg_ms/mt/mg/gt<tag>），本场 / 上一场只在内存
-- 分组状态与两个最大值都塞进这一个表：主 chunk 的 local 上限是 200（已经踩过两次）
local MX = {
	acc = {},     -- 累计（落盘，gsdmg_ms/mt/mg/gt<tag>）
	cur = {},     -- 本场（只在内存）
	last = {},    -- 上一场（只在内存）
	team = { s = 0, st = 0, g = 0, gt = 0 },   -- 全队累计最高（落盘，单调取大）
	dirty = false,
	hit = { open = {}, GAP = 300 },   -- 正在累积的那一次：hit.open[sid]（见下面 MX.hit 段）
}

local meta = { loaded = false, seen = false, lastTick = 0, lastFlush = 0 }
local dirtyTags = {}
local sumDirty = false
-- 差量写状态（主 chunk 的 local 名额已满，放 gscs 表上）：
--   tpsPersist  需要写 gsdmg_tps 时先记账，等有会话再落（主菜单不碰 GAM）
--   sent*       上次落盘的值，只写变过的键（见 gsCombatStats_PutChanged）
--   flushWrites 本次 flush 真正写进 GAM 的键数（DEBUG_FLUSH 用）
gscs.tpsPersist = false
gscs.sent = {}
gscs.sentSum = {}
gscs.sentTeam = {}
gscs.flushWrites = 0
local battle = { active = false, startTick = 0, lastTick = 0, lastDamageTick = 0,
	wallStart = 0, area = "", events = 0 }

local function resetMemory()
	acc, accSummonBy, accTaken = {}, {}, {}
	cur, curSummonBy, curTaken = {}, {}, {}
	last, lastSummonBy, lastTaken = {}, {}, {}
	accHeal, accHealRecv = {}, {}
	curHeal, curHealRecv = {}, {}
	lastHeal, lastHealRecv = {}, {}
	accTakenSummon, curTakenSummon, lastTakenSummon = {}, {}, {}
	accSummon, curSummon, lastSummon = newRow(), newRow(), newRow()
	lastSec, lastMaxSec, lastDuration = {}, 0, 0
	peakTeam, peakTag, peakDirty = 0, {}, false
	MX.acc, MX.cur, MX.last = {}, {}, {}
	MX.team, MX.dirty = { s = 0, st = 0, g = 0, gt = 0 }, false
	MX.hit.open = {}
	dirtyTags = {}
	sumDirty = false
	gscs.compact = { taken = false, heal = false }
	gscs.uiDirty = false
	gscs.sent, gscs.sentSum, gscs.sentTeam = {}, {}, {}   -- 差量基线随会话丢；tpsPersist 保留
	meta.loaded = false
	meta.seen = false
	meta.lastTick = 0
	battle.active = false
	battle.events = 0
	battle.area = ""
	gsCombatStats_EvReset()
end

local function keyAcc(tag, t)    return "gsdmg_" .. tag .. "_" .. t end
local function keySum(t)         return "gsdmg_sum_" .. t end
local function keySumBy(tag, t)  return "gsdmg_sm_" .. tag .. "_" .. t end
local function keyTaken(tag, k)  return "gsdmg_tk" .. tag .. "_" .. k end
local function keyTakenSummon(tag) return "gsdmg_tks" .. tag end
local function keyHeal(tag, k)   return "gsdmg_hl" .. tag .. "_" .. k end
local function keyHealRecv(tag)  return "gsdmg_hlr" .. tag end
local function keyPeak(tag)      return "gsdmg_pk" .. tag end

local function safeGetInt(name)
	local ok, v = pcall(EEex_GameState_GetGlobalInt, name)
	if ok and type(v) == "number" then return v end
	return nil
end

-- 只在「会话已加载」时写：装钩子发生在主菜单（那时 m_pObjectGame 可能还没建好），
-- 会话销毁后也可能有迟到的 flush；这两个时刻碰 GAM 变量容器没有任何好处。
-- （pcall 只挡 Lua 错误，挡不住 C++ 里的空指针，所以入口先自己判。）
local function safeSetInt(name, v)
	if not meta.loaded then return false end
	local ok = pcall(EEex_GameState_SetGlobalInt, name, v)
	if ok then gscs.flushWrites = gscs.flushWrites + 1 end
	return ok
end

-- 落盘只写「变过」的键：一场战斗里每人通常只有 1~3 个键在动，
-- 旧写法每 5 秒把 41 个键全重写一遍（满编 6 人 ≈ 250 次 setInt），没必要。
-- （写成全局：主 chunk 的 local 名额已满；它闭包引用上面的 safeSetInt。）
function gsCombatStats_PutChanged(sentTbl, k, name, v)
	if sentTbl[k] == v then return end
	if safeSetInt(name, v) then sentTbl[k] = v end
end

------------------------------------------------------------
-- 时间轴：ticks → 秒（比例随帧率变，见文件顶部 TICKS_PER_SEC 那段）
--   一次改比例要把所有「以秒表达、以 tick 存储」的阈值一起重算，
--   否则 60 fps 下 45 s 会变成 25 s 真实时间。
--   helper 写成全局：主 chunk 的 local 名额已经用满 200。
------------------------------------------------------------
gscs.TICK_SCALE = 0   -- > 0 = 手写比例（ticks/秒），跳过「30×帧率」
gscs.iniFps = 30      -- 上次从 Baldur.lua 读到的 Maximum Frame Rate

function gsCombatStats_SetTickScale(tps, why)
	tps = math.floor((tonumber(tps) or 0) + 0.5)
	if tps < 100 or tps > 30000 then return false end
	if tps == TICKS_PER_SEC then
		gscs.TICKS_PER_SEC = tps
		gscs.tickScaleWhy = why
		return true
	end
	-- 换比例前先把旧比例下已经过完的 6 秒治疗桶结算掉；还没满的桶直接丢
	-- （round 是按 ticks 算的，比例一变几何就不对了）
	if battle and battle.active and gscs.ev then
		if type(Infinity_GetGameTicks) == "function" then
			local okT, tnow = pcall(Infinity_GetGameTicks)
			if okT and type(tnow) == "number" then gsCombatStats_EvFlushHeal(false, tnow) end
		end
		gscs.ev.heal = {}
	end
	local old = TICKS_PER_SEC
	TICKS_PER_SEC = tps
	BATTLE_GAP = 45 * TICKS_PER_SEC
	BATTLE_MAX_IDLE = 300 * TICKS_PER_SEC
	FLUSH_INTERVAL = 5 * TICKS_PER_SEC
	LOAD_JUMP = 2 * TICKS_PER_SEC
	LONG_JUMP = 4 * 3600 * TICKS_PER_SEC
	MX.hit.GAP = math.floor(0.3 * TICKS_PER_SEC + 0.5)   -- 单次伤害分组窗口 = 0.3 s
	gscs.TICKS_PER_SEC = tps
	gscs.tickScaleWhy = why
	gscs.tpsPersist = true   -- 交给 flushAcc 写：主菜单 / 没有会话时先只记在内存里
	-- 秒桶是按旧比例分的，换比例后本场曲线重来（累计 / 最高单次在别处，不受影响）
	local rebound = false
	if battle and battle.active then
		battle.sec = {}
		battle.maxSec = 0
		rebound = true
	end
	note(string.format("[gscs] 时钟比例 %d → %d ticks/s（%s）%s",
		old, tps, tostring(why), rebound and "；本场曲线重算" or ""))
	return true
end

function gsCombatStats_TickScale() return TICKS_PER_SEC end

-- 按「帧率选项」定比例：ticks/游戏秒 = 30 × 帧率。
-- 不做任何「实测校准」：SDL 毫秒量的是真实秒，游戏时钟在 60 fps 下比真实时间快一倍，
-- 实测值恒等于「帧率²」= 答案 × 帧率/30，无法反过来当输入。
-- 读不到帧率选项时按 30（900）；手写 gscs.TICK_SCALE 仍然优先。
function gsCombatStats_RefreshTickScale()
	local fps, iniOk
	if type(Infinity_GetINIString) == "function" then
		local ok, v = pcall(Infinity_GetINIString, "Program Options", "Maximum Frame Rate", "30")
		if ok then fps, iniOk = tonumber(v), true end
	end
	if not fps or fps < 1 or fps > 500 then fps, iniOk = 30, false end
	gscs.iniFps = fps
	local base = 30 * fps
	local tps, why
	if (gscs.TICK_SCALE or 0) > 0 then
		tps, why = gscs.TICK_SCALE, "手写 TICK_SCALE"
	elseif iniOk then
		tps, why = base, string.format("30×帧率 %d", fps)
	else
		tps, why = base, "帧率选项读不到，按 30 fps"
	end
	gsCombatStats_SetTickScale(tps, why)
	return TICKS_PER_SEC
end

-- 有没有「正在进行的世界会话」：主菜单/读档中取不到可见区域。
-- 读 GAM 变量和写 GAM 变量都要先过这一关（F9 在主菜单按下去时尤其重要）。
-- （不单独开 local 函数：主 chunk 的 local 名额已满。）
local function loadAcc()
	-- API 不存在时按「有会话」处理（老 EEex / 桩测），只有 API 明确回 nil 才判定没进游戏
	if type(EEex_Area_GetVisible) == "function" then
		local okArea, area = pcall(EEex_Area_GetVisible)
		if okArea and area == nil then
			meta.loaded = false
			return
		end
	end
	acc, accSummonBy, accTaken = {}, {}, {}
	accHeal, accHealRecv = {}, {}
	accTakenSummon = {}
	accSummon = newRow()
	-- 换档 / 重进游戏时清掉上一份存档的最高 DPR，等 ensureTag 按 tag 重新读
	peakTeam, peakTag, peakDirty = 0, {}, false
	-- 最高单次同理：每个 tag 在 ensureTag 里读自己的 4 个键
	MX.acc = {}
	MX.team, MX.dirty = { s = 0, st = 0, g = 0, gt = 0 }, false
	-- 差量写的基线作废：下一次 flush 按实际值重写一遍
	gscs.sent, gscs.sentSum, gscs.sentTeam = {}, {}, {}

	local ver = safeGetInt("gsdmg_ver")
	if ver == nil then
		-- 没有可读的 GAM（主菜单 / 会话未就绪）：保持未加载，等第一次进游戏再读
		meta.loaded = false
		gscs.compact.taken, gscs.compact.heal = false, false
		gscs.uiDirty = false
		return
	end
	if ver ~= SCHEMA then
		-- schema 1（头像槽位）/ 2（resref，实测恒为 CHARBASE）直接弃用：键的含义变了，
		-- 旧键留在 GAM 里不动（没有删除接口），新键从 0 起算。
		-- 3 → 4 只是多了「历史最高 DPR」两个键，原有键不变，照常读（不丢累计）。
		if not ver or ver < 3 then
			meta.loaded = true
			safeSetInt("gsdmg_ver", SCHEMA)
			gscs.compact.taken = (safeGetInt("gsdmg_ui_tkc") == 1)
			gscs.compact.heal = (safeGetInt("gsdmg_ui_hlc") == 1)
			gscs.uiDirty = false
			note(string.format("[gscs] 会话数据：schema=%s，本档没有历史，累计从 0 起算",
				tostring(ver)))
			return
		end
	end

	peakTeam = safeGetInt("gsdmg_pk") or 0
	MX.team.s = safeGetInt("gsdmg_ms") or 0
	MX.team.st = safeGetInt("gsdmg_mt") or 0
	MX.team.g = safeGetInt("gsdmg_mg") or 0
	MX.team.gt = safeGetInt("gsdmg_gt") or 0
	for t = 1, TYPE_COUNT do
		accSummon[t] = safeGetInt(keySum(t)) or 0
	end
	meta.loaded = true
	dirtyTags = {}
	sumDirty = false
	gscs.compact.taken = (safeGetInt("gsdmg_ui_tkc") == 1)
	gscs.compact.heal = (safeGetInt("gsdmg_ui_hlc") == 1)
	gscs.uiDirty = false
	if ver ~= SCHEMA then safeSetInt("gsdmg_ver", SCHEMA) end
	note(string.format("[gscs] 会话数据：schema=%d，历史累计已从 GAM 读回（全队最高 DPR=%d）",
		SCHEMA, peakTeam))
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
		peakTag[tag] = safeGetInt(keyPeak(tag)) or 0
		MX.acc[tag] = {
			s = safeGetInt(MX.hit.key("ms", tag)) or 0,
			st = safeGetInt(MX.hit.key("mt", tag)) or 0,
			g = safeGetInt(MX.hit.key("mg", tag)) or 0,
			gt = safeGetInt(MX.hit.key("gt", tag)) or 0,
		}
	end
	if not MX.acc[tag] then
		MX.acc[tag] = { s = 0, st = 0, g = 0, gt = 0 }
	end
	return a
end

local function flushTag(tag)
	local a = acc[tag]
	if not a then return end
	local by = accSummonBy[tag] or newRow()
	local tk = accTaken[tag] or newKinds()
	local hl = accHeal[tag] or newKinds()
	local s = gscs.sent[tag]
	if not s then
		s = { acc = {}, sm = {}, tk = {}, hl = {}, mx = {} }
		gscs.sent[tag] = s
	end
	for t = 1, TYPE_COUNT do
		gsCombatStats_PutChanged(s.acc, t, keyAcc(tag, t), a[t])
		gsCombatStats_PutChanged(s.sm, t, keySumBy(tag, t), by[t])
	end
	for k = 1, KIND_COUNT do
		gsCombatStats_PutChanged(s.tk, k, keyTaken(tag, k), tk[k])
		gsCombatStats_PutChanged(s.hl, k, keyHeal(tag, k), hl[k] or 0)
	end
	gsCombatStats_PutChanged(s, "hlr", keyHealRecv(tag), accHealRecv[tag] or 0)
	gsCombatStats_PutChanged(s, "tks", keyTakenSummon(tag), accTakenSummon[tag] or 0)
	gsCombatStats_PutChanged(s, "pk", keyPeak(tag), peakTag[tag] or 0)
	local mx = MX.acc[tag]
	if mx then
		gsCombatStats_PutChanged(s.mx, 1, MX.hit.key("ms", tag), mx.s or 0)
		gsCombatStats_PutChanged(s.mx, 2, MX.hit.key("mt", tag), mx.st or 0)
		gsCombatStats_PutChanged(s.mx, 3, MX.hit.key("mg", tag), mx.g or 0)
		gsCombatStats_PutChanged(s.mx, 4, MX.hit.key("gt", tag), mx.gt or 0)
	end
	dirtyTags[tag] = nil
end

local function flushAcc()
	if not meta.loaded then return end
	gscs.flushWrites = 0
	for tag in pairs(dirtyTags) do
		flushTag(tag)
	end
	if sumDirty then
		for t = 1, TYPE_COUNT do
			gsCombatStats_PutChanged(gscs.sentSum, t, keySum(t), accSummon[t])
		end
		sumDirty = false
	end
	if gscs.tpsPersist then
		local ok = safeSetInt("gsdmg_tps", TICKS_PER_SEC)
		if ok then gscs.tpsPersist = false end
	end
	if peakDirty then
		gsCombatStats_PutChanged(gscs.sentTeam, "pk", "gsdmg_pk", peakTeam)
		peakDirty = false
	end
	if MX.dirty then
		gsCombatStats_PutChanged(gscs.sentTeam, "ms", "gsdmg_ms", MX.team.s)
		gsCombatStats_PutChanged(gscs.sentTeam, "mt", "gsdmg_mt", MX.team.st)
		gsCombatStats_PutChanged(gscs.sentTeam, "mg", "gsdmg_mg", MX.team.g)
		gsCombatStats_PutChanged(gscs.sentTeam, "gt", "gsdmg_gt", MX.team.gt)
		MX.dirty = false
	end
	if gscs.uiDirty then
		gsCombatStats_PutChanged(gscs.sentTeam, "tkc", "gsdmg_ui_tkc", gscs.compact.taken and 1 or 0)
		gsCombatStats_PutChanged(gscs.sentTeam, "hlc", "gsdmg_ui_hlc", gscs.compact.heal and 1 or 0)
		gscs.uiDirty = false
	end
	gsCombatStats_PutChanged(gscs.sentTeam, "ver", "gsdmg_ver", SCHEMA)
	meta.lastFlush = meta.lastTick
	if gscs.DEBUG_FLUSH and gscs.flushWrites > 0 then
		note(string.format("[gscs] 落盘 %d 键（tick=%d）", gscs.flushWrites, math.floor(meta.lastTick)))
	end
	gscs.flushWrites = 0
end

------------------------------------------------------------
-- 引擎读数
------------------------------------------------------------
local function nowTicks()
	local ok, t = pcall(Infinity_GetGameTicks)
	if ok and type(t) == "number" then
		gscs.lastEngineTick = t   -- 缓存一份给渲染路径用（见下面的 UiMs）
		return t
	end
	return gscs.lastEngineTick or 0
end

-- 渲染节流用的时钟：os.clock 是 Lua 自己的，**不碰引擎**。
-- .menu 的元素函数每帧都会被引擎拉一次，读档/换会话期间也照样拉；
-- 那段窗口里 Infinity_GetGameTicks / EEex_Area_GetVisible / 精灵指针都不保证有效，
-- 所以渲染路径只许用它，不许用 nowTicks()。单位毫秒。
function gsCombatStats_UiMs()
	local ok, v = pcall(os.clock)
	if ok and type(v) == "number" then return math.floor(v * 1000) end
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

------------------------------------------------------------
-- 最高 DPR（一场里最猛的一整轮）
--   单人：只看自己的秒桶；全队：同一秒先按在队成员求和，再看 6 秒窗口。
--   不满一轮的小战斗按整场算一轮（与面板「DPR 峰」同口径）。
------------------------------------------------------------
local function peakOfTag(map, maxSec, tag)
	if not map then return 0 end
	local b = map[tag]
	if not b then return 0 end
	local win, best, total = 0, 0, 0
	for s = 0, maxSec or 0 do
		local v = b[s] or 0
		total = total + v
		win = win + v
		if s >= ROUND_SEC then win = win - (b[s - ROUND_SEC] or 0) end
		if s >= ROUND_SEC - 1 and win > best then best = win end
	end
	if best <= 0 then best = total end
	return best
end

local function teamPeakOf(map, maxSec)
	if not map then return 0 end
	local win, best, total = 0, 0, 0
	for s = 0, maxSec or 0 do
		local sum, old = 0, 0
		for i = 0, SLOT_COUNT - 1 do
			local info = slotInfo[i]
			local b = info and map[info.tag]
			if b then
				sum = sum + (b[s] or 0)
				if s >= ROUND_SEC then old = old + (b[s - ROUND_SEC] or 0) end
			end
		end
		total = total + sum
		win = win + sum - old
		if s >= ROUND_SEC - 1 and win > best then best = win end
	end
	if best <= 0 then best = total end
	return best
end

-- 一场结束时把这一场的峰值并进历史最高（换图丢弃也算：伤害已经记进累计了）
local function absorbPeaks(map, maxSec)
	if not map then return end
	local tp = teamPeakOf(map, maxSec)
	if tp > peakTeam then
		peakTeam = tp
		peakDirty = true
	end
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		if info then
			local p = peakOfTag(map, maxSec, info.tag)
			if p > (peakTag[info.tag] or 0) then
				peakTag[info.tag] = p
				dirtyTags[info.tag] = true
			end
		end
	end
end

local function refreshTeam()
	if type(EEex_Sprite_GetInPortrait) ~= "function" then return {} end

	local infos = {}
	for i = 0, SLOT_COUNT - 1 do
		local sprite
		pcall(function() sprite = EEex_Sprite_GetInPortrait(i) end)
		if sprite then
			-- 名字在这里取一次存下来：面板是每帧求值的，渲染时再去读精灵
			-- 就会在读档窗口里碰到正在释放的对象。
			infos[#infos + 1] = { slot = i, sprite = sprite, base = baseTag(sprite),
				name = displayNameOf(sprite) }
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
		MX.last = {}
		battle.active = false
		gsCombatStats_EvReset()   -- 读档 / 换档：事件表与 cursor 一起清空（不跨档串数据）
	end
	meta.seen = true
	meta.lastTick = now
end

------------------------------------------------------------
-- 战斗边界
------------------------------------------------------------
local function startBattle(now, area)
	-- 每场开始校一次时钟：玩家可能在选项里改了帧率（EEex UncapFPS 运行期可改）
	gsCombatStats_RefreshTickScale()
	cur, curSummonBy, curTaken = {}, {}, {}
	curHeal, curHealRecv = {}, {}
	curTakenSummon = {}
	curSummon = newRow()
	MX.cur = {}
	MX.hit.open = {}   -- 上一场没结算干净的一次不能并进新的一场的
	battle.active = true
	battle.startTick = now
	battle.lastTick = now
	battle.lastDamageTick = now
	battle.wallStart = (type(os) == "table" and type(os.time) == "function") and os.time() or 0
	battle.area = area
	battle.events = 0
	battle.sec = {}
	battle.maxSec = 0
	gsCombatStats_EvBattleStart(now)   -- 事件导出：新的一场（序号 + 起始 seq + wall 时间）
	if gscs.DEBUG_BATTLE then
		note(string.format("[gscs] 战斗开始 tick=%d area=%s", now, area))
	end
end

-- 干扰场过滤用的求和：只算输出行（不含承伤/治疗）。
local function sumRows(map)
	local total = 0
	if map then
		for _, row in pairs(map) do
			for i = 1, TYPE_COUNT do total = total + (row[i] or 0) end
		end
	end
	return total
end

local function endBattle(promote)
	-- 事件导出：先把本场未满 6 秒的治疗桶补一条（有多少算多少），再记下本场起始 seq
	gsCombatStats_EvBattleEnd()
	if battle.active then absorbPeaks(battle.sec, battle.maxSec) end
	-- 最高单次：先把还开着的那一次结算掉；本场的记录也要并进累计
	-- （换图丢弃时同样并：伤害本来就记进累计了）
	if battle.active then
		MX.hit.flushAll()
		for tag, r in pairs(MX.cur) do
			local a = MX.acc[tag]
			if not a then a = { s = 0, st = 0, g = 0, gt = 0 }; MX.acc[tag] = a end
			if r.s > a.s then a.s, a.st = r.s, r.st end
			if r.g > a.g then a.g, a.gt = r.g, r.gt end
			dirtyTags[tag] = true
		end
	end
	-- 干扰场过滤：两条阈值是「或」的关系——够长 **或** 打得够多，任一条满足就算真战斗；
	-- 只有「既太短又几乎没输出」（如 1 秒 0 伤害）才丢，不覆盖上一场。
	if promote and battle.active then
		local secs = math.max(0, battle.lastTick - battle.startTick) / TICKS_PER_SEC
		local dealt = sumRows(cur) + sumRows(curSummonBy)
		local minSec = gscs.BATTLE_MIN_SEC or 0
		local minDealt = gscs.BATTLE_MIN_DEALT or 0
		if secs < minSec and dealt < minDealt then
			promote = false
			if gscs.DEBUG_BATTLE then
				note(string.format("[gscs] 丢弃干扰场：时长=%.1fs 输出=%d（阈值 %.0fs / %d）",
					secs, dealt, minSec, minDealt))
			end
		end
	end
	if gscs.DEBUG_BATTLE and battle.active then
		-- 时长用「引擎时钟跨度」（m_gameTime）：引擎暂停时它停走，所以暂停天然不算；
		-- 走位 / 等 AI / 追 BOSS 这些照样计时。墙钟只作对照，用来确认差异全部来自暂停。
		local wall = 0
		if battle.wallStart > 0 and type(os) == "table" and type(os.time) == "function" then
			wall = os.time() - battle.wallStart
		end
		note(string.format("[gscs] 战斗结束 tick=%d events=%d 时长=%.0fs 墙钟=%.0fs %s",
			battle.lastTick, battle.events,
			math.max(0, battle.lastTick - battle.startTick) / TICKS_PER_SEC,
			wall,
			promote and "（记入上一场）" or "（丢弃）"))
	end
	if promote then
		last, lastSummonBy, lastTaken = cur, curSummonBy, curTaken
		lastHeal, lastHealRecv = curHeal, curHealRecv
		lastTakenSummon = curTakenSummon
		lastSummon = curSummon
		lastSec = battle.sec or {}
		lastMaxSec = battle.maxSec or 0
		lastDuration = math.max(1, (battle.lastTick - battle.startTick) / TICKS_PER_SEC)
		MX.last = MX.cur
	end
	cur, curSummonBy, curTaken = {}, {}, {}
	curHeal, curHealRecv = {}, {}
	curTakenSummon = {}
	curSummon = newRow()
	MX.cur = {}
	battle.active = false
	battle.events = 0
	battle.sec = {}
	battle.maxSec = 0
	flushAcc()
end

local function tickBattle(now, area)
	if not battle.active then return end
	if area ~= "" and battle.area ~= "" and area ~= battle.area then
		endBattle(false)   -- 换图：丢弃本场
		return
	end

	local idle = now - battle.lastDamageTick
	if idle <= BATTLE_GAP then
		-- 引擎自己的战斗状态比「干等 45 秒」准（IESDP：ActuallyInCombat() = 战斗计数 > 0）：
		-- 它已经说结束，就只再等一个短静默窗口，够收尾、又不会把撤退再打拆成两场。
		local quiet = (gscs.BATTLE_QUIET or 0) * TICKS_PER_SEC
		if quiet > 0 and idle >= quiet then
			local song, enemy = engineCombatSignals()
			-- 用「> 0 才算还在打」而不是「== 0 才算结束」：m_nBattleSongCounter 实测会读成负数
			-- （日志里 `超时切场 idle=91140 song=-45 enemy=0`），引擎语义也是「计数 > 0」
			-- （IESDP：ActuallyInCombat() = combat counter > 0）。写成 == 0 会永远等不到。
			if song <= 0 and enemy <= 0 then
				if gscs.DEBUG_BATTLE then
					note(string.format(
						"[gscs] 引擎已判定战斗结束 idle=%.0fs（静默窗口 %.0fs）song=%d enemy=%d → 提前切场",
						idle / TICKS_PER_SEC, quiet / TICKS_PER_SEC, song, enemy))
				end
				endBattle(true)
			end
		end
		return
	end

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
		note(string.format("[gscs] 超时切场 idle=%d song=%d enemy=%d", idle, song, enemy))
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

------------------------------------------------------------
-- 阶段 2：超模伤害削弱（判定层）
--
-- 这一段只回答「该不该改、改成什么」，不碰 effect。调用点在
-- onDamageStart；NERF_ENABLED=false 时连判定都不会被调用。
-- 规则见 docs/EEex_伤害统计_可行性调研.md §3.1（R1–R4）。
-- 范围（2026-12-09 修正）：来源是队员本人或其召唤物、目标是队伍以外——
-- 压的是队伍打出去的超模伤害，不是敌人打过来的。
-- R3 不再区分「有没有 resref」（0.24.0）：EFF 里的伤害引擎不给 resref，
-- 按来源/目标判范围就够了。
-- R1 除了按 resref 放行（gsdmg_ok.2da 的名字列），0.25.0 起还能按
-- 「伤害类型 + 固定值 + 骰数 + 骰面」放行（签名列）——EFF 伤害没有名字，只能这样认。
--
-- 事件里零分配：全标量入参 + 多返回值，不建表、不拼串。
------------------------------------------------------------
gscs.NERF_ENABLED   = true    -- 总开关；关掉时判定函数根本不会跑
gscs.NERF_DRYRUN    = false   -- R4 观察模式：true 只记录「会削成什么」，不改 effect
gscs.NERF_ABS_CAP   = 400     -- R3 上限；装了组件 2 时由 override/gsnerf.2da 覆盖（安装期选 300/400/500）
gscs.NERF_PCT_COEF  = 1       -- R2 归一系数：15% → 15×coef 点
gscs.NERF_SETVAL_DAMAGE = 200 -- R2 mode 1（Set to Value，处决/设血/当回血）→ 固定这么多点伤害
gscs.NERF_DEBUG     = true    -- 每次「会改」打一行 NERF 日志（每局前 50 条，进 gsCombatStats.log）
-- 组件 2 的「安装标记」就是 override/gsnerf.2da。这道门开着时，install() 读不到它
-- 就把 NERF_ENABLED 关掉（只装组件 1 = 纯统计）。想不装组件 2 也削（自己写上限），改成 false。
gscs.NERF_NEED_CAP2DA = true

local NERF_NOOP, NERF_OBSERVE, NERF_APPLY = 0, 1, 2
gscs.NERF_NOOP, gscs.NERF_OBSERVE, gscs.NERF_APPLY = NERF_NOOP, NERF_OBSERVE, NERF_APPLY

local nerfCounters = { seen = 0, would = 0, applied = 0, allow = 0, sig = 0, weapon = 0,
	pct = 0, setval = 0, cap = 0 }
gscs.nerfCounters = nerfCounters

local allowList = {}
gscs.allowList = allowList
-- 签名规则表：数组，每项 { t=DTYPE, a=AMOUNT, n=NDICE, d=DSIZE }，nil = 通配。
-- 不放 local 里（主 chunk 的 local 名额已满 200），统一从 gscs.allowSig 读。
gscs.allowSig = {}

-- 适用范围：**来源**属于队伍一方（队员本人 / 队员的召唤物），且目标不属于队伍一方。
-- 方向很关键：组件 2 的目的是压超模 mod 的「输出」，所以要判攻击者；
-- 早先判的是「目标是队员」，那等于只削敌人打过来的伤害（只会变成防秒人）。
local function nerfPartySide(sprite)
	if not sprite then return false end
	if slotOf(sprite) >= 0 then return true end
	local owner = summonOwnerSprite(sprite)
	if not owner then return false end
	return slotOf(owner) >= 0
end

function gsCombatStats_NerfInScope(sourceSprite, targetSprite)
	return nerfPartySide(sourceSprite) and not nerfPartySide(targetSprite)
end

-- 白名单表（gsdmg_ok.2da）一行 = 一条放行规则，两种写法：
--   ① 名字规则：RESREF 填 resref（其余列写 * 或留空）→ 这个来源打出的伤害不削；
--   ② 签名规则：RESREF 写 *，DTYPE/AMOUNT/NDICE/DSIZE 至少填一项 →
--      按「伤害类型 + 固定值 + 骰数 + 骰面」放行。SPL 把伤害放进外部 EFF 时引擎不给
--      resref（阳炎爆对不死的 1000 点来自 UNDDEATH.EFF，`srcRes=[]`），名字规则认不出来，
--      只能靠签名（0.25.0）。没填的列写 * = 通配。
-- 只认「行首数字 + 单元格」的行，所以 `2DA V1.0`、默认值行、列头都会被自然跳过。
-- （helper 写成全局：主 chunk 的 local 名额已经用满 200，加 local 会直接编译不过。）
function gsCombatStats_NerfCellNum(v)
	if type(v) ~= "string" then return nil end
	v = v:gsub("^%s+", ""):gsub("%s+$", "")
	if v == "" or v == "*" or v == "-1" then return nil end
	local n = tonumber(v)
	if not n or n < 0 then return nil end
	return math.floor(n)
end

-- 一行拆好的单元格 → 写进 set（名字规则）或 sig（签名规则）。
-- 名字规则优先：两个都写了就只当名字规则用。
function gsCombatStats_NerfAddRow(set, sig, c1, c2, c3, c4, c5)
	set = set or {}
	sig = sig or {}
	local name = ""
	if type(c1) == "string" then
		name = c1:gsub("^%s+", ""):gsub("%s+$", "")
	end
	if name ~= "" and name ~= "*" and name ~= "-1" then
		set[name:sub(1, 8):upper()] = true
		return set, sig
	end
	local t = gsCombatStats_NerfCellNum(c2)
	local a = gsCombatStats_NerfCellNum(c3)
	local n = gsCombatStats_NerfCellNum(c4)
	local d = gsCombatStats_NerfCellNum(c5)
	-- 四项全空的行（只有 * 或空单元格）不算签名规则，否则等于「全都放行」
	if t or a or n or d then
		sig[#sig + 1] = { t = t, a = a, n = n, d = d }
	end
	return set, sig
end

function gsCombatStats_NerfParseAllow(text, sig)
	local set = {}
	if type(text) ~= "string" then return set end
	for line in text:gmatch("[^\r\n]+") do
		local rest = line:match("^%s*%d+%s+(.*)$")
		if rest then
			local c = {}
			for cell in rest:gmatch("%S+") do c[#c + 1] = cell end
			gsCombatStats_NerfAddRow(set, sig, c[1], c[2], c[3], c[4], c[5])
		end
	end
	return set
end

-- 优先用 EEex 的资源 API 读 2DA（不依赖 io、走引擎的 override 优先级）；
-- 读不到再退回文本解析。空表只会让更多伤害进入削弱，不会让 mod 崩。
-- 注意：2DA 文件名必须 ≤8 字符（resref），所以叫 gsdmg_ok 而不是 gsdmg_allow。
local function nerfAllowFrom2DA(sig)
	if type(EEex_Resource_Load2DA) ~= "function" then return nil end
	local ok, arr = pcall(EEex_Resource_Load2DA, "GSDMG_OK")
	if not ok or not arr then return nil end
	local okDim, _, sizeY = pcall(function() return arr:getDimensions() end)
	if not okDim or type(sizeY) ~= "number" or sizeY <= 0 then return nil end
	-- 5 列：RESREF / DTYPE / AMOUNT / NDICE / DSIZE。列超出范围时 EEex 返回默认值，
	-- 老的单列写法照样能读（后四列都当空）。
	local list = {}
	for y = 0, sizeY - 1 do
		local c = {}
		for x = 0, 4 do
			local okCell, v = pcall(function() return arr:getAtPoint(x, y) end)
			if okCell and type(v) == "string" then c[x + 1] = v end
		end
		gsCombatStats_NerfAddRow(list, sig, c[1], c[2], c[3], c[4], c[5])
	end
	return list
end

function gsCombatStats_NerfLoadAllow()
	local sig = {}
	local list = nerfAllowFrom2DA(sig)
	local via = "eeex"
	if not list then
		list = {}
		via = "none"
		if type(io) == "table" and type(io.open) == "function" then
			local paths = { "override/gsdmg_ok.2da", "gsdmg_ok.2da" }
			for i = 1, 2 do
				local ok, f = pcall(io.open, paths[i], "r")
				if ok and f then
					local okRead, text = pcall(f.read, f, "*a")
					pcall(f.close, f)
					if okRead and type(text) == "string" and #text > 0 then
						list = gsCombatStats_NerfParseAllow(text, sig)
						via = "io"
						break
					end
				end
			end
		end
	end
	allowList = list
	gscs.allowList = list
	gscs.allowSig = sig
	gscs.allowVia = via
	return list
end

-- R3 上限：组件 2 安装时选的档（300/400/500）落到 override/gsnerf.2da，
-- 这里读一次覆盖常量。读不到就保留代码里的默认值（常量默认 400）。
-- 2DA 形状：默认值行 + `CAP` 列头 + 数据行 `0   400`，所以只认「索引 + 值」那种行。
function gsCombatStats_NerfParseCap(text)
	if type(text) ~= "string" then return nil end
	for line in text:gmatch("[^\r\n]+") do
		local v = line:match("^%s*%d+%s+(%d+)%s*$")
		if v then
			local n = tonumber(v)
			if n and n > 0 then return n end
		end
	end
	return nil
end

local function nerfCapFrom2DA()
	if type(EEex_Resource_Load2DA) ~= "function" then return nil end
	local ok, arr = pcall(EEex_Resource_Load2DA, "GSNERF")
	if not ok or not arr then return nil end
	local okCell, v = pcall(function() return arr:getAtPoint(0, 0) end)
	if not okCell then return nil end
	local n = tonumber(v)
	if n and n > 0 then return n end
	return nil
end

function gsCombatStats_NerfLoadCap()
	local n = nerfCapFrom2DA()
	local via = "eeex"
	if not n then
		via = "default"
		if type(io) == "table" and type(io.open) == "function" then
			local paths = { "override/gsnerf.2da", "gsnerf.2da" }
			for i = 1, 2 do
				local ok, f = pcall(io.open, paths[i], "r")
				if ok and f then
					local okRead, text = pcall(f.read, f, "*a")
					pcall(f.close, f)
					local parsed = okRead and gsCombatStats_NerfParseCap(text) or nil
					if parsed then n = parsed; via = "io"; break end
				end
			end
		end
	end
	gscs.nerfCapVia = via
	if n then gscs.NERF_ABS_CAP = n end
	return n
end

-- 组件 2 的安装标记 = override/gsnerf.2da。读不到（EEex 2DA API 与 io 文本都没有）
-- 说明玩家没装组件 2，这时把削弱关掉：
--   只装组件 1 → 纯统计（否则白名单也没装，阳炎爆一类会被削到默认 400）；
--   卸载组件 2 → 自动回到纯统计，而不是「无白名单 + 400」。
-- 返回最终是否开启削弱。想不装组件 2 也削，把 NERF_NEED_CAP2DA 设成 false。
function gsCombatStats_NerfGate()
	if not gscs.NERF_NEED_CAP2DA then return gscs.NERF_ENABLED end
	if gscs.nerfCapVia ~= "default" then return gscs.NERF_ENABLED end
	gscs.NERF_ENABLED = false
	return false
end

-- 签名规则匹配：四个字段各自 nil = 通配。入参全是标量，规则数一般只有几条。
-- 全局函数：classify 里要调，主 chunk 的 local 名额已经用满。
function gsCombatStats_NerfSigHit(sig, typeBits, amt, nd, ds)
	for i = 1, #sig do
		local r = sig[i]
		if (r.t == nil or r.t == typeBits) and (r.a == nil or r.a == amt)
			and (r.n == nil or r.n == nd) and (r.d == nil or r.d == ds) then
			return true
		end
	end
	return false
end

-- 返回 act, flags, amt, nd, why, cap, raw
--   act: NERF_NOOP / NERF_OBSERVE（值仅供日志）/ NERF_APPLY（写回 effect）
--   flags/amt/nd: act > 0 时是判定后的完整值（含未改动的字段）
--   why: outside / allow / sig / weapon / ok / pct / setval / cap / pct+cap / setval+cap
--   cap: 本次使用的上限（0 = 没参与）
--   raw: 入口定义值（numDice × diceSize + amount，夹之前）
--   slotNum: effect.m_slotNum；-1 = CGameSprite::Damage 现场拼的基础武器伤害（豁免）
--   altRes: m_res/m_res2/m_res3 里找到的第一个非空 resref（白名单补充匹配）
--   sig: 签名规则表（nil = 用 install 时读到的 gsdmg_ok 签名规则）
function gsCombatStats_NerfClassify(mode, typeBits, amt, nd, ds, srcRes, srcType,
                                    slotNum, inScope, allow, dryRun, altRes, sig)
	mode     = mode or 0
	typeBits = typeBits or 0
	amt      = amt or 0
	nd       = nd or 0
	ds       = ds or 0

	if not inScope then
		return NERF_NOOP, 0, 0, 0, "outside", 0, 0
	end

	-- R1 白名单：resref 命中就完全跳过（阳炎爆、剧情必杀等）
	local list = allow or allowList
	local res  = srcRes
	if res and res ~= "" and list then
		if list[res] then
			nerfCounters.allow = nerfCounters.allow + 1
			return NERF_NOOP, 0, 0, 0, "allow", 0, 0
		end
		local up = res:sub(1, 8):upper()
		if up ~= res and list[up] then
			nerfCounters.allow = nerfCounters.allow + 1
			return NERF_NOOP, 0, 0, 0, "allow", 0, 0
		end
	end
	-- EFF 带进来的伤害常常没有 m_sourceRes，但可能把来源留在 m_res/m_res2/m_res3；
	-- 白名单也按这几个值再查一次（0.24.1）
	local alt = altRes
	if alt and alt ~= "" and list then
		if list[alt] then
			nerfCounters.allow = nerfCounters.allow + 1
			return NERF_NOOP, 0, 0, 0, "allow", 0, 0
		end
		local up = alt:sub(1, 8):upper()
		if up ~= alt and list[up] then
			nerfCounters.allow = nerfCounters.allow + 1
			return NERF_NOOP, 0, 0, 0, "allow", 0, 0
		end
	end

	local rawBefore  = amt + nd * ds
	local fromEffect = (res ~= nil and res ~= "") or (srcType or 0) ~= 0

	-- 基础武器伤害（含背刺）豁免。判据来自 2026-12-10 的实测对比：
	--   游戏里 `CGameSprite::Damage` 是现场拼一个 effect，不挂任何物品槽 → `m_slotNum = -1`；
	--   而 EFF/ITM 带进来的效果会继承来源槽位（`UNDDEATH.EFF` 的 `Source item slot`
	--   是 SLOT_AMULET = 0，实测 `slotNum=0`）。所以「无 resref + 无骰子 + slotNum<0」
	--   就是基础武器伤害的签名，只豁免这种——背刺再大也不削。
	if (not fromEffect) and (slotNum or -1) < 0 and nd == 0 and ds == 0 then
		return NERF_NOOP, typeBits * 65536 + mode, amt, nd, "weapon", 0, rawBefore
	end

	-- R1b 伤害签名白名单（0.25.0）：名字查不到（EFF 伤害没有 resref）时按
	-- 「类型 + 固定值 + 骰数 + 骰面」认。放在武器豁免之后，背刺的 why 仍然是 weapon。
	local sl = sig or gscs.allowSig
	if sl and #sl > 0 and gsCombatStats_NerfSigHit(sl, typeBits, amt, nd, ds) then
		nerfCounters.sig = nerfCounters.sig + 1
		return NERF_NOOP, 0, 0, 0, "sig", 0, 0
	end

	local newFlags   = typeBits * 65536 + mode
	local newAmt     = amt
	local newNd      = nd
	local changed    = false
	local why        = "ok"

	nerfCounters.seen = nerfCounters.seen + 1

	-- R2 百分比 / 设值归一：清掉模式位，数值改成「点」
	--   mode 2/3（设为最大 HP 的 X% / 扣当前 HP 的 X%）：原数值就是百分比 → 直接当点数
	--   mode 1（Set to Value：把 HP 设成 X）：处决（设 1）、设血、当回血用的都走这里，
	--   不换算原值（1 点伤害等于没削、100 点伤害又可能误伤回血），统一成一次固定伤害
	if mode >= 1 and mode <= 3 then
		local flat
		if mode == 1 then
			flat = gscs.NERF_SETVAL_DAMAGE or 200
			newNd = 0
			why = "setval"
			nerfCounters.setval = nerfCounters.setval + 1
		else
			local coef = gscs.NERF_PCT_COEF or 1
			flat = amt
			if coef ~= 1 then flat = math.floor(amt * coef + 0.5) end
			if flat < 0 then flat = 0 end
			why = "pct"
			nerfCounters.pct = nerfCounters.pct + 1
		end
		newFlags = typeBits * 65536
		newAmt   = flat
		changed  = true
	end

	-- R3 数值上限：**不再要求「来自 effect」**（0.24.0）。
	-- 原因：很多 SPL 的伤害在外部 EFF 里（`177 → XxxEFF`），引擎应用时不给
	-- srcRes/srcType，比如阳炎爆对不死的 1000 点（UNDDEATH.EFF）。按「来自 effect」
	-- 过滤会把这类超模伤害整条放过。现在只要进了范围（队伍打出、目标非队伍）就夹。
	-- 代价：基础武器伤害（含背刺）也进 cap，500 以上的暴击会被削到 500。
	-- 上限就是安装期选的绝对值（300/400/500）。
	local cap = gscs.NERF_ABS_CAP or 0
	if cap > 0 then
		local raw = newAmt + newNd * ds
		if raw > cap then
			-- 先缩骰数，再夹数值（(cap-数值) 可能为负，要夹到 0）
			if ds > 0 then
				local room = cap - newAmt
				if room < 0 then room = 0 end
				local maxNd = math.floor(room / ds)
				if maxNd < newNd then newNd = maxNd end
			end
			if newAmt > cap then newAmt = cap end
			changed = true
			why = (why == "pct") and "pct+cap"
				or ((why == "setval") and "setval+cap" or "cap")
			nerfCounters.cap = nerfCounters.cap + 1
		end
	end

	if not changed then
		return NERF_NOOP, newFlags, newAmt, newNd, why, cap, rawBefore
	end

	if dryRun == nil then dryRun = gscs.NERF_DRYRUN end
	local act
	if dryRun then
		act = NERF_OBSERVE
	else
		act = NERF_APPLY
		nerfCounters.applied = nerfCounters.applied + 1
	end
	nerfCounters.would = nerfCounters.would + 1

	return act, newFlags, newAmt, newNd, why, cap, rawBefore
end

local function resOf(effect)
	local res = effect.m_sourceRes
	if not res then return "" end
	res = res:get()
	return res or ""
end

-- 任意 CResRef 字段（m_res / m_res2 / m_res3）。EFF 带进来的伤害常常没有
-- m_sourceRes，但可能把来源塞在这几个字段里；白名单也按它们匹配。
local function resFieldOf(effect, key)
	local r = effect[key]
	if not r then return "" end
	local ok, s = pcall(function() return r:get() end)
	if ok and type(s) == "string" then return s end
	return ""
end

-- DEBUG_DAMAGE 用：把 CGameEffect 里「来源相关」的字段掏出来（字段表见 EEex.md 的 CGameEffect）。
-- 目的：区分「基础武器伤害」和「EFF 里的定义伤害」——前者是 CGameSprite::Damage 现搭的 effect，
-- 只写 amount/type/sourceId 一类；后者会带着源头（school / secondaryType / sourceFlags / res2 …）。
local DIAG_FIELDS = {
	"m_sourceFlags", "m_slotNum", "m_school", "m_secondaryType", "m_projectileType",
	"m_savingThrow", "m_casterLevel", "m_minLevel", "m_maxLevel",
	"m_effectAmount2", "m_effectAmount3", "m_effectAmount4", "m_effectAmount5",
	"m_targetType", "m_spellLevel", "m_special", "m_flags",
}

local function diagFields(effect)
	local out = {}
	for i = 1, #DIAG_FIELDS do
		local k = DIAG_FIELDS[i]
		local ok, v = pcall(function() return effect[k] end)
		if ok and type(v) == "number" then
			out[#out + 1] = k:sub(3) .. "=" .. string.format("%d", v)
		else
			out[#out + 1] = k:sub(3) .. "=?"
		end
	end
	local ok2, r2 = pcall(function() return effect.m_res:get() end)
	out[#out + 1] = "res=" .. ((ok2 and type(r2) == "string") and r2 or "")
	local ok5, r5 = pcall(function() return effect.m_res2:get() end)
	out[#out + 1] = "res2=" .. ((ok5 and type(r5) == "string") and r5 or "")
	local ok3, r3 = pcall(function() return effect.m_res3:get() end)
	out[#out + 1] = "res3=" .. ((ok3 and type(r3) == "string") and r3 or "")
	return table.concat(out, " ")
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
	local slotNum  = effect.m_slotNum or -1

	-- 白名单补充匹配：EFF 伤害没有 m_sourceRes 时，来源可能留在 m_res/m_res2/m_res3
	local altRes = ""
	if gscs.NERF_ENABLED then
		altRes = resFieldOf(effect, "m_res")
		if altRes == "" then altRes = resFieldOf(effect, "m_res2") end
		if altRes == "" then altRes = resFieldOf(effect, "m_res3") end
	end

	-- 只在调试时掏这些字段（每事件一次，正常关闭）
	local diag = nil
	if gscs.DEBUG_DAMAGE then diag = diagFields(effect) end

	-- 削弱层：NERF_ENABLED 关掉时完全跳过（0.23.1 起默认开启 = 真削）
	local nerfAct, nerfWhy, nerfAmt = NERF_NOOP, nil, nil
	if gscs.NERF_ENABLED then
		local nFlags, nAmt, nNd, nCap
		nerfAct, nFlags, nAmt, nNd, nerfWhy, nCap =
			gsCombatStats_NerfClassify(mode, typeBits, amt, nd, ds, res, srcType,
				slotNum, gsCombatStats_NerfInScope(sourceSprite, targetSprite), nil, nil, altRes)
		if nerfAct == NERF_APPLY then
			effect.m_dWFlags      = nFlags
			effect.m_effectAmount = nAmt
			effect.m_numDice      = nNd
			nerfAmt = nAmt
		elseif nerfAct == NERF_OBSERVE then
			nerfAmt = nAmt
		end
		if nerfAct ~= NERF_NOOP and gscs.NERF_DEBUG and nerfCounters.would <= 50 then
			-- 走 note()：同一行也落到 gsCombatStats.log，便于「真削」后核对削到了什么
			note(string.format("[gscs] NERF %s mode=%d amt=%d->%d nd=%d->%d cap=%d res=[%s]",
				nerfWhy, mode, amt, nAmt, nd, nNd, nCap, res))
		end
	end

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
		nerf     = nerfWhy,
		nerfAmt  = nerfAmt,
		srcSlot  = slotOf(sourceSprite),
		dstSlot  = slotOf(targetSprite),
		depth    = #stack + 1,
		diag     = diag,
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
-- 最高单次：把「一次攻击 / 一次施法」的多条 effect 合成一个数
--
-- 2026-12-08 用一场 400 条伤害的日志校准（每条记录带 tick / sid / did）：
--   * 同一次挥砍的多条 effect 全落在**同一个 tick**（钝击 29 + 酸/火/冷各 1），
--     206 个同 tick 组正好装下 400 条，没有一条被拆到相邻 tick；
--   * 同一来源的两次独立攻击最短只隔 **60ms**（双持 124 + 28），
--     所以不能用 250ms 之类的时间窗口去凑——会把两下并成一下（峰值 247 → 275 假高）；
--   * 唯一跨 tick 的是多段法术：魔法飞弹一次施法 8 条、每条 3 点，间隔 60–180ms。
-- 规则：**同 tick = 一次**；`srcType == 1` 且同一个 `srcRes` 且间隔 ≤ GAP 的再串成一次。
-- 键是实际来源生物的 m_id（不是 tag）：主人和他的召唤物不能并到一起。
-- 数值取出口 `m_effectAmount`（含溢出）；总量口径用的是 HP 差，两者会不同。
------------------------------------------------------------
function MX.hit.key(suffix, tag) return "gsdmg_" .. suffix .. tag end

-- 这一次里占比最大的类型（按绝对值），用于标题上的「主类型」
function MX.hit.dom(byType)
	local bt, bv = 0, -1
	for t, v in pairs(byType) do
		local a = v < 0 and -v or v
		if a > bv then bv, bt = a, t end
	end
	return bt
end

function MX.hit.close(c)
	if not c then return end
	MX.hit.open[c.sid] = nil
	if c.total == 0 then return end
	-- 单体：这一次里单个目标的最大值（AoE 时每个目标各算一次）
	local bestV, bestT = 0, 0
	for _, r in pairs(c.byDid) do
		if r.total > bestV then bestV, bestT = r.total, MX.hit.dom(r.byType) end
	end
	local gv, gt = c.total, MX.hit.dom(c.byType)
	local tag = c.tag
	local r = MX.cur[tag]
	if not r then r = { s = 0, st = 0, g = 0, gt = 0 }; MX.cur[tag] = r end
	if bestV > r.s then r.s, r.st = bestV, bestT end
	if gv > r.g then r.g, r.gt = gv, gt end
	-- 全队累计是单调最大值，实时更新（读档时从 GAM 重读）
	if bestV > MX.team.s then MX.team.s, MX.team.st, MX.dirty = bestV, bestT, true end
	if gv > MX.team.g then MX.team.g, MX.team.gt, MX.dirty = gv, gt, true end
end

function MX.hit.feed(tag, sid, did, now, amt, t, srcType, res)
	local c = MX.hit.open[sid]
	if c then
		local sameTick = (now == c.last)
		local chain = (srcType == 1 and res ~= "" and c.srcType == 1 and c.res == res
			and now - c.last <= MX.hit.GAP)
		if not (sameTick or chain) then
			MX.hit.close(c)
			c = nil
		end
	end
	if not c then
		c = { sid = sid, tag = tag, last = now, total = 0, byType = {}, byDid = {},
			srcType = srcType, res = res }
		MX.hit.open[sid] = c
	end
	c.tag = tag            -- 召唤物打出来的也记在主人名下的 tag 上
	c.last = now
	c.srcType = srcType
	c.res = res
	c.total = c.total + amt
	c.byType[t] = (c.byType[t] or 0) + amt
	local r = c.byDid[did]
	if not r then r = { total = 0, byType = {} }; c.byDid[did] = r end
	r.total = r.total + amt
	r.byType[t] = (r.byType[t] or 0) + amt
end

-- 切场 / 换图时把还开着的那一次结算掉，免得跨场合并
function MX.hit.flushAll()
	local list = {}
	for _, c in pairs(MX.hit.open) do list[#list + 1] = c end
	for i = 1, #list do MX.hit.close(list[i]) end
	MX.hit.open = {}
end

-- 读取时结算「已经静了超过 GAP 的那一次」：面板上的最高单次不必等下一次攻击才更新。
-- 不能用「同 tick」判断——AoE 的几条 effect 本来就分散在同一 tick 的多次回调里。
function MX.hit.settle(now)
	local list = {}
	for _, c in pairs(MX.hit.open) do
		if now - c.last > MX.hit.GAP then list[#list + 1] = c end
	end
	for i = 1, #list do MX.hit.close(list[i]) end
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
		-- tick / sid / did 是「把一次攻击的多条 effect 归成一组」要用的三个键：
		-- 同一来源（sid）同一目标（did）在极短时间内的多条 effect 属于同一次攻击，
		-- 光看 amtOut 分不出来（一次挥砍本身就带挥砍+火焰+魔法三条）。
		local nw = nowTicks()
		note(string.format(
			"[gscs] #%d tick=%d sid=%d did=%d mode=%d dtype=%d(%s) srcType=%d srcRes=[%s] fromEff=%d amtIn=%d dice=%dx%d rawIn=%d amtOut=%d hp=%d->%d taken=%d src=%d dst=%d depth=%d%s",
			counters.events, nw,
			sourceSprite and sourceSprite.m_id or -1, targetSprite and targetSprite.m_id or -1,
			rec.mode, rec.typeBits, nameOf(rec.typeBits), rec.srcType, rec.res,
			rec.fromEff, rec.amtIn, rec.nd, rec.ds, rec.amtIn + rec.nd * rec.ds,
			effect.m_effectAmount or 0, rec.hp, hpNow, taken, rec.srcSlot, rec.dstSlot, rec.depth,
			(rec.nerf and (" nerf=" .. rec.nerf .. "(" .. tostring(rec.nerfAmt) .. ")") or "")
				.. (rec.diag and (" " .. rec.diag) or "")))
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

		-- 事件导出（F9）：每条 effect 记一行 dmg（有队员/队员召唤物作输出者时），
		-- 目标/来源是队员（或其召唤物）时再记一行 taken。数值用 HP 差（taken），
		-- raw 另记出口的 m_effectAmount；hp_before/after 是承受侧的入口/出口 HP。
		local evRes = rec.res or ""
		if evRes == "" then evRes = resFieldOf(effect, "m_res") end
		if evRes == "" then evRes = resFieldOf(effect, "m_res2") end
		if evRes == "" then evRes = resFieldOf(effect, "m_res3") end
		local evRaw = effect.m_effectAmount or 0
		if taken ~= 0 then
			local tgtName = (dstSlot >= 0) and gsCombatStats_EvMemberName(dstSlot, targetSprite)
				or gsCombatStats_EvSpriteName(targetSprite)
			if srcTag then
				gsCombatStats_EvAddHit("dmg", gsCombatStats_EvMemberName(srcSlot, sourceSprite),
					tgtName, nameOf(rec.typeBits), taken, evRaw,
					rec.hp, hpNow, evRes, now)
			elseif ownerTag then
				local ov = summonOwnerSprite(sourceSprite)
				gsCombatStats_EvAddHit("dmg", gsCombatStats_EvMemberName(ownerSlot, ov),
					tgtName, "summon", taken, evRaw,
					rec.hp, hpNow, evRes, now)
			end
		end
		if taken > 0 then
			local srcName = (srcSlot >= 0) and gsCombatStats_EvMemberName(srcSlot, sourceSprite)
				or gsCombatStats_EvSpriteName(sourceSprite)
			if dstTag then
				gsCombatStats_EvAddHit("taken", gsCombatStats_EvMemberName(dstSlot, targetSprite),
					srcName, nameOf(rec.typeBits), taken, evRaw,
					rec.hp, hpNow, evRes, now)
			elseif dstOwnerTag then
				local ov = summonOwnerSprite(targetSprite)
				gsCombatStats_EvAddHit("taken", gsCombatStats_EvMemberName(dstOwnerSlot, ov),
					srcName, "summon", taken, evRaw,
					rec.hp, hpNow, evRes, now)
			end
		end

		if taken ~= 0 then
			local idx = typeIndex(rec.typeBits)
			-- 曲线秒桶：按引擎时钟（m_gameTime）分桶，暂停不占时间，走位照占
			local contribTag = srcTag or ownerTag
			if contribTag then
				local sec = math.floor((now - battle.startTick) / TICKS_PER_SEC)
				-- 只记 [0, BATTLE_MAX_SEC] 这一段的单独秒桶。
				-- 时钟倒退（读档）或超过上限时**不写桶**：夹到 0 / 上限会让整段时间的
				-- 伤害堆进同一列，而末尾那列的有效秒数很少，归一化后就是一个越涨越高的假峰。
				if sec >= 0 and sec <= BATTLE_MAX_SEC then
					local bucket = battle.sec[contribTag]
					if not bucket then bucket = {}; battle.sec[contribTag] = bucket end
					bucket[sec] = (bucket[sec] or 0) + taken
					if sec > battle.maxSec then battle.maxSec = sec end
					gsCombatStats_SparkInvalidate()   -- 曲线缓存作废，下一次性求值重画
				end
				-- 最高单次：用出口值（含溢出），不是 HP 差
				local outAmt = effect.m_effectAmount or 0
				if outAmt ~= 0 then
					MX.hit.feed(contribTag,
						sourceSprite and sourceSprite.m_id or 0,
						targetSprite and targetSprite.m_id or 0,
						now, outAmt, idx, rec.srcType, rec.res)
				end
			end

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
			-- 战斗进行中也把当前峰值并进纪录：中途存档/退游戏最多丢 5 秒
			if battle.active then absorbPeaks(battle.sec, battle.maxSec) end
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
-- 同时返回显示名（给事件导出用；名字取 slotInfo 缓存，取不到现读精灵）
local function healProviderTag(rec)
	local sp = spriteById(rec.srcId)
	if not sp then return nil end
	local slot = slotOf(sp)
	if slot >= 0 then
		return tagForSlot(slot, sp), gsCombatStats_EvMemberName(slot, sp)
	end
	local owner = summonOwnerSprite(sp)
	if owner then
		local oslot = slotOf(owner)
		if oslot >= 0 then
			return tagForSlot(oslot, owner), gsCombatStats_EvMemberName(oslot, owner)
		end
	end
	return nil
end

local function recordHeal(rec, healed, targetSprite, hpNow, now)
	local dstSlot = slotOf(targetSprite)
	local dstTag = nil
	if dstSlot >= 0 then dstTag = tagForSlot(dstSlot, targetSprite) end

	local srcTag, srcName = healProviderTag(rec)
	if not srcTag and not dstTag then return end

	-- 事件导出（F9）：只记有队员（或其召唤物）作为提供者的治疗；6 秒内的累加由 EvHealAdd 合并。
	-- 目标是队员 → party；目标是召唤物 / 其他人 → other。
	if srcTag and battle.active then
		local bucket = (dstSlot >= 0) and "party" or "other"
		local tname = "?"
		if dstSlot >= 0 then
			tname = gsCombatStats_EvMemberName(dstSlot, targetSprite)
		else
			tname = gsCombatStats_EvSpriteName(targetSprite)
		end
		gsCombatStats_EvHealAdd(srcTag, srcName, bucket, tname, healed, rec.hp,
			hpNow or (rec.hp + healed), rec.res, now or nowTicks())
	end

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
	-- 事件导出用：m_sourceRes 为空时依次看 m_res/m_res2/m_res3（EFF 伤害/治疗常见）
	if res == "" and effect then
		res = resFieldOf(effect, "m_res")
		if res == "" then res = resFieldOf(effect, "m_res2") end
		if res == "" then res = resFieldOf(effect, "m_res3") end
	end

	healStack[#healStack + 1] = { hp = hp, tid = tid, maxHp = maxHp,
		srcId = srcId, srcType = srcType, res = res, amt = amt }
	-- 只装入口时没有出口来配对，这里限个长度防止无限增长
	if #healStack > 64 then healStack = {} end
	-- 入口不再单独打一行（HL-IN）：出口那行已经带 hp 前→后 / 来源 / tid，信息更全。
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

	-- 0 回血的（再生类周期自愈、满血时的群疗）不写日志：这类事件场上 1–2 秒一条，
	-- 只会在文件里刷噪声；真正入账的 healed ~= 0 才留一行。
	if gscs.DEBUG_HEAL and healed ~= 0 then
		local sp = spriteById(rec.srcId)
		local line = string.format(
			"[gscs] HL #%d hp=%d->%d max=%d healed=%d srcId=%d srcSlot=%d srcType=%d srcRes=[%s] amtIn=%d dstSlot=%d tid=%d",
			healCounters.events, rec.hp, hpNow, rec.maxHp or 0, healed, rec.srcId,
			sp and slotOf(sp) or -1, rec.srcType, rec.res, rec.amt,
			slotOf(targetSprite), tid)
		print(line)
		fileLog(line)
	end

	-- 会话同步（读档 / 长休息）跟「这次治疗算不算数」无关，必须放在下面的早退之前：
	-- 场上最常见的治疗事件正是 srcId=-1 的周期自愈（日志里几秒一条），放在早退之后
	-- 就只能等「下一次真实伤害」才发现换了档 —— 读档后按 F8 会看到一片 0。
	local now = nowTicks()
	syncSession(now)
	-- 切场判定也在这里跑一次当心跳：场上周期自愈每 1–2 秒一条（实测日志如此），
	-- 以前 tickBattle 只挂在「队员相关伤害」和 F9 上，一旦打完后再没有伤害事件，
	-- 战斗状态就一直挂着（实测挂了 6 分钟、直到关游戏），90 s / 5 min 两个阈值都形同虚设。
	tickBattle(now, areaResref())

	-- srcId <= 0 = effect 根本没有来源（再生类周期自愈，实测 srcType=0/srcRes=[]/amtIn=1）。
	-- 它既不是「谁提供的治疗」，也不该算「被谁治疗」，单独计数，只写日志。
	if rec.srcId <= 0 then
		if healed > 0 then healCounters.self = healCounters.self + 1 end
		return
	end

	if gscs.HEAL_ACCOUNT and healed > 0 and targetSprite then
		local ok, err = pcall(recordHeal, rec, healed, targetSprite, hpNow, now)
		if not ok then
			healCounters.errors = healCounters.errors + 1
			if healCounters.errors <= 3 then print("[gscs] 治疗入账出错：" .. tostring(err)) end
		end
		if now - meta.lastFlush >= FLUSH_INTERVAL then
			refreshTeam()
			if battle.active then absorbPeaks(battle.sec, battle.maxSec) end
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
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：装入口桩…") end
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
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：入口 ok @" .. healAddrText(addr)) end
end

local function installHealExit(addr)
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：装出口桩…") end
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
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：出口 ok @" .. healAddrText(addr)) end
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

	if gscs.DEBUG_HOOK then
		note("[gscs] 治疗钩子：代码保护开关 API="
			.. tostring(type(EEex_DisableCodeProtection) == "function" and type(EEex_EnableCodeProtection) == "function"))

		note("[gscs] 治疗钩子：JIT 自检…")
	end
	-- 注意：EEex_FlattenTable 只拍平一层，JITNear/JITAt 都只吃「字符串/数字」元素；
	-- 多套一层 {{...}} 会报 "Unexpected type encountered during JIT at index N: table"。
	local okJ, probe = pcall(EEex_JITNear, { "ret #ENDL" })
	if not okJ or type(probe) ~= "number" then
		note("[gscs] 治疗钩子：JIT 自检失败：" .. tostring(probe))
		return
	end
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：JIT 自检 ok @" .. healAddrText(probe)) end

	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：核对字节签名…") end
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
	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：版本指纹=" .. tostring(ver or "未识别")) end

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
	-- 探针本身照常跑（失败也只提示、不阻断），过程日志受 DEBUG_HOOK 控制。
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
			if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：该版本没登记死区，跳过探针") end
		elseif not clean then
			if gscs.DEBUG_HOOK then
				note(string.format("[gscs] 治疗钩子：跳过探针（死区 +%d 不是 0xCC），继续装钩子", badAt))
			end
		else
			if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：试写死区 @" .. healAddrText(zone) .. "…") end
			local okP, errP = pcall(withCodeProtection, "死区", function()
				EEex_JITAt(zone, { "jmp short " .. EEex_JITNear({ "ret #ENDL" }) })
			end)
			if okP then
				if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：死区写入 ok：" .. bytesHex(zone, 8)) end
			else
				note("[gscs] 治疗钩子：死区写入失败（继续装钩子）：" .. tostring(errP))
			end
		end
	end

	if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：装入口 " .. target.name .. " @" .. healAddrText(target.entry)) end
	local ok1, err1 = pcall(installHealEntry, target.entry)
	if not ok1 then
		note("[gscs] 治疗入口钩子安装失败：" .. tostring(err1))
		return
	end

	if gscs.HEAL_EXIT_HOOK then
		if gscs.DEBUG_HOOK then note("[gscs] 治疗钩子：装出口 @" .. healAddrText(target.exit)) end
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
	-- 读档后引擎会自动销毁旧会话（EEex_GameState_AddDestroyedListener），内存当场清空；
	-- 重新读 GAM 只在 syncSession 里做。面板要是先于下一次伤害打开，这里补读一次。
	if not meta.loaded then loadAcc() end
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
	if not meta.loaded then loadAcc() end   -- F9 快照同理：读档后先补读一次
	return {
		acc = acc, accSummon = accSummon, accSummonBy = accSummonBy, accTaken = accTaken,
		accHeal = accHeal, accHealRecv = accHealRecv, accTakenSummon = accTakenSummon,
		cur = cur, curSummon = curSummon, curSummonBy = curSummonBy, curTaken = curTaken,
		curHeal = curHeal, curHealRecv = curHealRecv, curTakenSummon = curTakenSummon,
		last = last, lastSummon = lastSummon, lastSummonBy = lastSummonBy, lastTaken = lastTaken,
		lastHeal = lastHeal, lastHealRecv = lastHealRecv, lastTakenSummon = lastTakenSummon,
		meta = meta, battle = battle, types = TYPE_NAMES, kinds = KIND_KEYS,
		sec = battle.sec, lastSec = lastSec, lastDuration = lastDuration,
		peakTeam = peakTeam, peakTag = peakTag,
		maxAcc = MX.acc, maxCur = MX.cur, maxLast = MX.last, maxTeam = MX.team,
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
local VIEW_SET = { acc = true, cur = true, last = true, type = true, graph = true }
local SORT_SET = { out = true, taken = true, heal = true, name = true }
local TYPENAME_KEYS = {
	"type.crushing", "type.acid", "type.cold", "type.electricity", "type.fire",
	"type.piercing", "type.poison", "type.magic", "type.missile", "type.slashing",
	"type.magicfire", "type.magiccold", "type.stunning", "type.pure", "type.other",
	"type.summon",   -- IDX_SUMMON：召唤物整体算一类
}
local function viewLabel(v)
	if v == "help" then return gsCombatStats_T("help.title") end
	return gsCombatStats_T("view." .. tostring(v))
end
local function typeName(t)
	local key = TYPENAME_KEYS[t]
	return key and gsCombatStats_T(key) or "?"
end
gscs.view = "acc"
gscs.typeBase = "cur"    -- type 视图看哪份数据（acc / cur / last）
gscs.focus = nil         -- type 视图聚焦的 tag
gscs.sortKey = "out"     -- out / taken / heal / name
gscs.compact = { taken = false, heal = false }   -- 承伤/治疗紧凑模式（随存档保存）
gscs.uiDirty = false
gscs.panelOpen = false
local PTIME = { panel = 0, order = 0, type = 0 }
local typeList = {}
local typeRest, typeRestCount = 0, 0

local function dataView()
	-- 类型视图只看类型桶、不需要「按秒的桶」，所以累计就真的看累计
	-- （曲线不同：累计没有时间轴，才需要回落到 cur/last，见下面那段）
	if gscs.view == "type" then
		local base = gscs.typeBase
		if base == "acc" then return "acc" end
		-- 本场还没开打时退回上一场，免得点开类型看到一张空表
		if base == "cur" and not battle.active and (lastDuration or 0) > 0 then return "last" end
		return base
	end
	if gscs.view == "graph" then
		local base = gscs.typeBase
		local hasCur = battle.active == true
		local hasLast = (lastDuration or 0) > 0
		-- 曲线要有「按秒的桶」才有东西画：选中那份没有就换另一份。
		-- 只对 acc 特判是不够的——「曲线 → 上一场 → 曲线」时 typeBase 会是 last，
		-- 而这一局还没打过上一场，就会出现「图表空白 / 无战斗」。
		if base == "last" then
			if hasLast then return "last" end
			if hasCur then return "cur" end
			return "last"
		end
		if base == "cur" then
			if hasCur then return "cur" end
			if hasLast then return "last" end
			return "cur"
		end
		if hasCur then return "cur" end
		if hasLast then return "last" end
		return "cur"
	end
	return gscs.view
end

local function viewSet()
	local v = dataView()
	if v == "cur" then
		return cur, curTaken, curTakenSummon, curHeal, curHealRecv, curSummon
	elseif v == "last" then
		return last, lastTaken, lastTakenSummon, lastHeal, lastHealRecv, lastSummon
	end
	return acc, accTaken, accTakenSummon, accHeal, accHealRecv, accSummon
end

-- 本场 / 上一场的每秒桶 + 时长（累计没有曲线）
local function secSet()
	local v = dataView()
	if v == "cur" then
		if not battle.active then return nil, 0, 0 end
		return battle.sec, battle.maxSec, math.max(1, (battle.lastTick - battle.startTick) / TICKS_PER_SEC)
	elseif v == "last" then
		return lastSec, lastMaxSec, lastDuration
	end
	return nil, 0, 0
end

-- 召唤物输出在存储上单独记（gsdmg_sm_<tag>_*，键是主人），显示时才并进主人本人：
-- 面板口径是「队员与其召唤物造成的伤害」。累计视图读档时 accSummonBy 也会回填，
-- 所以旧存档里的召唤物伤害同样能归到主人头上。
-- 主 chunk 的 local 上限是 200，这几个辅助函数收进一个表，别再一个一个开 local。
local OUT = {}

local function summonByView()
	local v = dataView()
	if v == "cur" then return curSummonBy end
	if v == "last" then return lastSummonBy end
	return accSummonBy
end

function OUT.rowSum(row)
	local t = 0
	if row then
		for i = 1, TYPE_COUNT do t = t + (row[i] or 0) end
	end
	return t
end

-- 某人某类型的输出：本人按类型记的桶；IDX_SUMMON 这个伪类型把记在他名下的召唤物
-- 全部类型合在一起（召唤物整体算一类，不再按它打出的火/酸/…摊开）
function OUT.of(tag, t)
	if t == gscs.IDX_SUMMON then
		local by = summonByView()
		return OUT.rowSum(by and by[tag])
	end
	local rows = select(1, viewSet())
	local r = rows[tag]
	return r and (r[t] or 0) or 0
end

function OUT.total(tag)
	local rows = select(1, viewSet())
	local by = summonByView()
	return OUT.rowSum(rows[tag]) + OUT.rowSum(by and by[tag])
end

-- 队伍输出合计（含召唤物）：页脚「队伍输出」和没有秒桶时的均伤都用它
-- 只统计「当前在队」的人：离队者的行还在内存里，但不该出现在面板
function OUT.party()
	local total = 0
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		if info then total = total + OUT.total(info.tag) end
	end
	return total
end

-- 面板不缓存 tag：只按槽位查 slotInfo（tag 在 refreshTeam 时已经算好）
-- 排序只影响显示顺序：order[i] 是「第 i 行显示哪个头像位」
local order = { 0, 1, 2, 3, 4, 5 }

local function panelInfo(i)
	return slotInfo[order[i + 1]]
end

local function sortValue(info)
	local key = gscs.sortKey
	if key == "name" then return info.name or "" end
	if key == "taken" then
		local _, taken = viewSet()
		local k = taken[info.tag]
		return k and (k[1] + k[2]) or 0
	end
	if key == "heal" then
		local _, _, _, heal = viewSet()
		local h = heal[info.tag]
		return h and (h[1] + h[2]) or 0
	end
	return OUT.total(info.tag)
end

local function rebuildOrder()
	local list = {}
	for i = 0, SLOT_COUNT - 1 do
		if slotInfo[i] then list[#list + 1] = i end
	end
	local desc = gscs.sortKey ~= "name"
	table.sort(list, function(a, b)
		local va, vb = sortValue(slotInfo[a]), sortValue(slotInfo[b])
		if va == vb then return a < b end
		if desc then return va > vb end
		return va < vb
	end)
	for i = 1, SLOT_COUNT do order[i] = list[i] end
	PTIME.order = gsCombatStats_UiMs()
end

-- 轮伤（DPR）：一轮 = 6 秒 = ROUND_SEC 个 1 秒桶。
-- 用 DPR 而不是 DPS 是因为秒级波动太大，一轮才是一击/一轮动作的实际节拍。
-- 「峰」= 最猛的完整一轮打出的伤害（不满一轮时整场当一轮）；
-- 「均」= 总输出 ÷ 轮数，轮数 = 时长/6，最少算 1 轮（不打折扣外推）。
local function roundsOf(dur)
	if not dur or dur <= 0 then return 0 end
	local r = dur / ROUND_SEC
	if r < 1 then r = 1 end
	return r
end

-- 队伍合计的桶总量：与曲线 / 峰值同一口径（含「记在主人头上」的召唤物输出）
local function teamSecTotal()
	local map, maxSec = secSet()
	if not map then return 0 end
	local t = 0
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		local b = info and map[info.tag]
		if b then
			for s = 0, maxSec do t = t + (b[s] or 0) end
		end
	end
	return t
end

-- 队伍最猛的一轮：先把所有队员同一秒加起来，再看完整 6 秒窗口的和
local function teamPeakDpr()
	local map, maxSec = secSet()
	return teamPeakOf(map, maxSec)
end

-- 面板用：历史最高 = 落盘的旧纪录 vs 本场 vs 上一场，取最大。
-- 战斗结束才 absorb，但进行中/刚结束还没走到切场时也要能显示出来。
local function allTimePeakTeam()
	local p = peakTeam or 0
	if battle.active then p = math.max(p, teamPeakOf(battle.sec, battle.maxSec)) end
	p = math.max(p, teamPeakOf(lastSec, lastMaxSec))
	return p
end

local function allTimePeakTag(tag)
	if not tag then return 0 end
	local p = peakTag[tag] or 0
	if battle.active then p = math.max(p, peakOfTag(battle.sec, battle.maxSec, tag)) end
	p = math.max(p, peakOfTag(lastSec, lastMaxSec, tag))
	return p
end

-- 最高单次：scope 与视图口径一致
--   累计 → MX.team（实时含本场，单调取大）；本场 / 上一场 → 各自的表
--   类型视图（best）→ 三档取大，与 allTimePeakTag 同口径
function MX.hit.pick(scope, tag)
	-- 渲染路径会调这里：settle 只用手头缓存的引擎 tick，不现读（见 nowTicks / UiMs）
	MX.hit.settle(gscs.lastEngineTick or 0)
	local s, st, g, gt = 0, 0, 0, 0
	local function take(r)
		if not r then return end
		if (r.s or 0) > s then s, st = r.s, r.st or 0 end
		if (r.g or 0) > g then g, gt = r.g, r.gt or 0 end
	end
	if tag then
		if scope == "cur" then take(MX.cur[tag])
		elseif scope == "last" then take(MX.last[tag])
		elseif scope == "best" then
			take(MX.acc[tag]); take(MX.cur[tag]); take(MX.last[tag])
		else take(MX.acc[tag]) end
		return s, st, g, gt
	end
	if scope == "acc" then return MX.team.s, MX.team.st, MX.team.g, MX.team.gt end
	local maps
	if scope == "last" then maps = { MX.last }
	elseif scope == "best" then maps = { MX.acc, MX.cur, MX.last }
	else maps = { MX.cur } end
	for i = 1, #maps do
		for _, r in pairs(maps[i]) do take(r) end
	end
	return s, st, g, gt
end

-- 「247(穿刺)」；还没有记录时给「—」，标题里不会出现「单次 0(?)」
function MX.hit.text(v, t)
	if not v or v <= 0 then return "—" end
	return gsCombatStats_Num(v) .. "(" .. typeName(t) .. ")"
end

-- 队伍平均每轮输出：优先用桶总量（含召唤物），没有曲线时退回成员行合计
local function teamAvgDpr()
	local _, _, dur = secSet()
	local r = roundsOf(dur)
	if r <= 0 then return 0 end
	local total = teamSecTotal()
	if total <= 0 then total = OUT.party() end
	return total / r
end

local function focusInfo()
	local f = gscs.focus
	if f then
		for i = 0, SLOT_COUNT - 1 do
			local info = slotInfo[i]
			if info and info.tag == f then return info end
		end
	end
	local first = panelInfo(0)
	if not first then first = panelInfo(1) end
	return first
end

-- type 视图：左右两列各 6 行（Top 12 类型，按数值降序），第 13 类起合计放 footer
-- 范围到 IDX_SUMMON：召唤物整体是一类「召唤」，与穿刺/挥砍等同级
local function rebuildTypes()
	typeList = {}
	typeRest, typeRestCount = 0, 0
	local info = focusInfo()
	if not info then return end
	local vals = {}
	for t = 1, gscs.IDX_SUMMON do
		vals[t] = OUT.of(info.tag, t)
		if vals[t] ~= 0 then typeList[#typeList + 1] = t end
	end
	table.sort(typeList, function(a, b) return vals[a] > vals[b] end)
	for i = 13, #typeList do
		typeRest = typeRest + vals[typeList[i]]
		typeRestCount = typeRestCount + 1
	end
	PTIME.type = gsCombatStats_UiMs()
end

------------------------------------------------------------
-- 分人曲线：6 个人画在同一坐标系里（分层块字符）
-- .menu 里每人 ROWS 个单行 label，全部叠在同一块矩形上；
-- 每层只在自己的格子落一个块字符，其余输出空格（空格不产生像素），
-- 6 层就是 6 条不同颜色的线。颜色是元素属性，所以同一人的 ROWS 行同色。
-- 但元素顺序（= z 序）是 .menu 里写死的，跟谁高谁矮无关，所以「矮的压在上面」
-- 不是靠元素顺序做，而是在 build 里按列算：一列里高度低的那个占这一格。
-- 纵向 = ROWS × SUB 档（16 行 × 8 档 = 127 档）
-- 常量全塞进一个表：主 chunk 的 local 上限是 200，别再一个一个开
------------------------------------------------------------
local SPARK = {
	-- 16 行 × 每行 8 档 = 127 档，6 条线共用这一个坐标系。
	-- 行距 9px：10pt 的块字符实际只有 8–9px 高，行距压到 9 才不会出现横向细缝
	-- （14px 行距时每行之间空 5–6px，看着像被切成横条）。
	ROWS = 16, SUB = 8, COLS = 60,
	BLOCKS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" },
	-- 空列必须用 1em 宽的空白，不能用 ASCII 空格：中文 TTF（HANBOLD）里 U+0020
	-- 只有 0.5em，而块字符是 1em。一行里每多一个空格，后面的字形就左移半格，
	-- 于是 16 行各自压缩的比例不一样、列对不齐 → 柱子里出现竖向黑缝/空洞
	-- （2026-12-08 用户第二次报「黑色空洞」，截图量出单空列只占 4–5px、块字符 11px）。
	-- 用 U+3000 全角空格而不是 U+2003：两者在 HANBOLD / NOTOSANS 里都是 1em，
	-- 但 SIMSUN（另一支常见中文 UI 字体）**没有 U+2003**、只有 U+3000；
	-- 块字符本身是 1em 的字体里，U+3000 一律也是 1em。
	BLANK = "\227\128\128",
	cache = {}, axis = 1, axisKey = nil, at = 0, lastCol = 0,
	colorOfTag = {},   -- tag -> 颜色号 0..5（跟着人走，不跟槽位）
	colorTag = {},     -- 颜色号 -> tag（每个 refreshTeam 重建）
	sel = {}, selOrder = {},   -- 图例点选：空 = 全部；选了就只画这几条
	-- 纵轴 4 个刻度的位置（占轴上限的比例），.menu 里 4 个 label 的 y 与之一一对应
	TICKS = { 1, 2 / 3, 1 / 3, 0 },
}
SPARK.LEVELS = SPARK.ROWS * SPARK.SUB - 1     -- 127

-- 纵轴上限取 1 / 1.5 / 2 / 3 / 5 / 7 / 10 × 10^n，避免每帧换轴导致整图跳动
function SPARK.niceCeil(v)
	if v <= 0 then return 1 end
	local p = 1
	while v / p >= 10 do p = p * 10 end
	local n = v / p
	if n <= 1 then return p end
	if n <= 1.5 then return 1.5 * p end
	if n <= 2 then return 2 * p end
	if n <= 3 then return 3 * p end
	if n <= 5 then return 5 * p end
	if n <= 7 then return 7 * p end
	return 10 * p
end

-- 颜色跟着「人」（tag / UUID），不跟槽位：换位、排序、换人都不串色。
-- 队员离队后颜色释放，新人拿空闲色；重新入队的人若颜色还空着会拿回原来的。
function SPARK.assignColors()
	local used, cur = {}, {}
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		if info then
			cur[#cur + 1] = info.tag
			local c = SPARK.colorOfTag[info.tag]
			if c then used[c] = true end
		end
	end
	local nextFree = 0
	for idx = 1, #cur do
		local tag = cur[idx]
		if not SPARK.colorOfTag[tag] then
			while used[nextFree] do nextFree = nextFree + 1 end
			local c = nextFree % 6
			SPARK.colorOfTag[tag] = c
			used[c] = true
		end
	end
	SPARK.colorTag = {}
	for idx = 1, #cur do
		local tag = cur[idx]
		SPARK.colorTag[SPARK.colorOfTag[tag]] = tag
	end
end

-- 选中状态 → 分层表：0 上半幅 / 1 下半幅 / 2 整幅；没被选中的不放进表（整条不出字）。
-- 空选 = 全部可见的人；选中的也只画在整幅（127 档）里，不再拆上下两幅。
function SPARK.layout()
	-- 颜色号空了（人离队）就把旧选择一起清掉，免得新人拿到这个颜色时被误选
	for i = #SPARK.selOrder, 1, -1 do
		local c = SPARK.selOrder[i]
		if not SPARK.colorTag[c] then
			SPARK.sel[c] = nil
			table.remove(SPARK.selOrder, i)
		end
	end
	-- 单幅：6 条线全画在同一个坐标系里。图例点选只是「只看这几条」，
	-- 不再把 2 个人拆成上下两幅（2026-12-07 用户否掉了分幅）。
	local out, n = {}, 0
	if #SPARK.selOrder == 0 then
		for c = 0, 5 do
			if SPARK.colorTag[c] then out[c] = 2; n = n + 1 end
		end
		return out, n
	end
	for i = 1, #SPARK.selOrder do
		local c = SPARK.selOrder[i]
		if SPARK.colorTag[c] then out[c] = 2; n = n + 1 end
	end
	return out, n
end

function SPARK.selKey()
	if #SPARK.selOrder == 0 then return "-" end
	return table.concat(SPARK.selOrder, ",")
end

-- 图例点击：加入 / 移出「只看这几人」；改完立刻重算（清掉轴缓存，纵轴按新集合重取）
function gsCombatStats_SparkSolo(c)
	if gscs.view ~= "graph" or not meta.loaded or type(c) ~= "number" then return end
	SPARK.refresh()
	if not SPARK.colorTag[c] then return end   -- 空图例格（那个颜色没人）不响应
	if SPARK.sel[c] then
		SPARK.sel[c] = nil
		for i = #SPARK.selOrder, 1, -1 do
			if SPARK.selOrder[i] == c then table.remove(SPARK.selOrder, i) end
		end
	else
		SPARK.sel[c] = true
		SPARK.selOrder[#SPARK.selOrder + 1] = c
	end
	SPARK.axisKey = nil
	SPARK.at = 0
	SPARK.refresh()
end

local function infoOfTag(tag)
	if not tag then return nil end
	for i = 0, SLOT_COUNT - 1 do
		local info = slotInfo[i]
		if info and info.tag == tag then return info end
	end
	return nil
end

-- 每列 = span 秒；列值 = 「这一列末尾往前 ROUND_SEC 秒（一轮）的伤害和」。
-- 与标题里的「峰 / 均」同一个口径（峰 = 6 个连续秒桶之和的最大值），所以曲线的最高点
-- 就是峰、纵轴与峰可比。0.18.4 之前是 sum*6/n（把 1 秒的伤害外推成一整轮），
-- 一次爆发就被放大 6 倍，最高点能到峰的 6 倍（用户：最高的点位看着不对）。
function SPARK.build()
	local ROWS, SUB, COLS, LEVELS = SPARK.ROWS, SPARK.SUB, SPARK.COLS, SPARK.LEVELS
	local map, maxSec = secSet()
	local span = 1
	if maxSec and maxSec > 0 then
		span = math.ceil((maxSec + 1) / COLS)
		if span < 1 then span = 1 end
	end

	local valid = {}
	for c = 0, COLS - 1 do
		valid[c] = map ~= nil and maxSec ~= nil and (c * span) <= maxSec
	end
	-- 最后一列有数据的列号：横轴刻度用它对齐（刻度是带 1em 空白的字符串，见 SparkX）
	SPARK.lastCol = (maxSec and maxSec > 0) and math.min(COLS - 1, math.floor(maxSec / span)) or 0

	SPARK.assignColors()
	local panel, nSel = SPARK.layout()
	local vals, rawMax, rawCol = {}, 0, -1
	for s = 0, SLOT_COUNT - 1 do
		local tag = SPARK.colorTag[s]
		local buckets = (map and tag) and map[tag] or nil
		local row = {}
		for c = 0, COLS - 1 do
			local v = 0
			if buckets and valid[c] then
				local hi = c * span + span - 1
				if hi > maxSec then hi = maxSec end
				local lo = hi - ROUND_SEC + 1
				if lo < 0 then lo = 0 end
				for k = lo, hi do v = v + (buckets[k] or 0) end
			end
			row[c] = v
			if panel[s] and v > rawMax then rawMax = v; rawCol = c end
		end
		vals[s] = row
	end

	-- 纵轴取「画面里看得见的那几条」的最大值（只选一个人时就是这个人的最大值）；
	-- 打的过程中只升不降，换场 / 换视图 / 换选中集合才重置
	local axis = SPARK.niceCeil(rawMax)
	local key = gscs.view .. ":" .. tostring(battle.startTick) .. ":" .. SPARK.selKey()
	if key == SPARK.axisKey and axis < SPARK.axis then axis = SPARK.axis end
	SPARK.axisKey = key
	SPARK.axis = axis
	SPARK.dbgMax = rawMax
	SPARK.dbgPick = rawMax
	SPARK.dbgCol = rawCol
	SPARK.dbgSec = maxSec or 0
	SPARK.dbgSpan = span

	-- 柱子是从基线填满的，一列里最高的那根会占住整列；谁后画谁看得到。
	-- 所以每一列都按「柱高从高到低」叠：最高的先画（最底层），最矮的最后画（压在最上面）。
	-- 这样一列里每个人都能露出自己那一截（矮的在下半部、高的只剩上半段），
	-- 而不是整列被最高的那个颜色吃掉（2026-12-07 用户：最高的把别人都盖住了）。
	-- 一个格子只属于一个人，所以先记账 owner[r][c]，最后再按系列拆回字符串。
	local owner, glyph = {}, {}
	for r = 0, ROWS - 1 do owner[r] = {}; glyph[r] = {} end
	for c = 0, COLS - 1 do
		if valid[c] then
			-- 这一列所有可见柱子的高度，插入排序（最多 6 个）：高的在前，同高按色号
			local ordS, ordH, n = {}, {}, 0
			for s = 0, SLOT_COUNT - 1 do
				local v = vals[s][c]
				if panel[s] and SPARK.colorTag[s] and v > 0 and axis > 0 then
					local h = math.floor(v / axis * LEVELS + 0.5)
					if h < 0 then h = 0 end
					if h > LEVELS then h = LEVELS end
					n = n + 1
					local pos = n
					while pos > 1 and ordH[pos - 1] < h do
						ordS[pos] = ordS[pos - 1]
						ordH[pos] = ordH[pos - 1]
						pos = pos - 1
					end
					ordS[pos] = s
					ordH[pos] = h
				end
			end
			-- 从高到低往上盖：先画的在下，后画的（矮的）盖住基线那几格
			-- 字形只看「这一列最高的那根填到这一格哪儿」，跟谁占这一格无关：
			-- 分数块（▁▂▃…）是从格子**底部**往上长的，矮的柱顶用它画会把别人填满的
			-- 那一格抠掉 1/8–7/8，高的柱子看着就像悬在基线上方、底下空一条缝
			-- （用户：「下方是空的」，截图里基线那条贯穿全宽的细线就是这么来的）。
			-- 整格被填满（最高的那根越过格子顶）就画整块；矮的柱顶只是被画高了不到一格。
			local hMax = ordH[1] or 0
			for i = 1, n do
				local s, h = ordS[i], ordH[i]
				for lvl = 0, h do
					local k = math.floor(lvl / SUB)
					local r = ROWS - 1 - k
					local lo = k * SUB
					owner[r][c] = s
					glyph[r][c] = (hMax >= lo + SUB - 1) and "█" or SPARK.BLOCKS[hMax - lo + 1]
				end
			end
		end
	end

	local cache = {}
	for s = 0, SLOT_COUNT - 1 do
		local out = {}
		for r = 0, ROWS - 1 do
			-- 注意：table.concat 只认 1..n，列下标从 0 开始会丢掉第一列
			local buf = {}
			for c = 0, COLS - 1 do
				buf[c + 1] = (owner[r][c] == s) and glyph[r][c] or SPARK.BLANK
			end
			out[r] = table.concat(buf)
		end
		cache[s] = out
	end
	SPARK.cache = cache
end

function SPARK.refresh()
	if gscs.view ~= "graph" then return end
	-- 渲染路径：只用 UiMs，不碰引擎时钟（原因见 gsCombatStats_UiMs）
	local now = gsCombatStats_UiMs()
	if now - SPARK.at < 500 and SPARK.at ~= 0 then return end
	SPARK.at = now
	SPARK.build()
end

-- 曲线缓存作废：数据一变就调（秒桶写入处），下一次性求值立刻重画。
-- 渲染路径的 500 ms 节流只是「没人改数据时也别每帧重建」，不是数据可见性上限。
function gsCombatStats_SparkInvalidate()
	SPARK.at = 0
end

-- .menu 里 96 个 label（6 人 × 16 行）都调这一个：gsCombatStats_Spark(series, row)
-- 另有 4 个纵轴刻度、3 个横轴刻度、6 个图例，走下面的 SparkY/SparkX/SparkLegend。
function gsCombatStats_Spark(s, row)
	if gscs.view ~= "graph" or not meta.loaded then return "" end
	SPARK.refresh()
	local lines = SPARK.cache[s]
	local out = (lines and lines[row]) or ""
	if gscs.DEBUG_SPARK and s == 0 and row == 0 then
		local now = gsCombatStats_UiMs()
		if now - SPARK.dbgAt >= 2000 then
			SPARK.dbgAt = now
			local marks = 0
			for _, ch in ipairs(SPARK.BLOCKS) do
				local _, k = out:gsub(ch, "")
				marks = marks + k
			end
			note(string.format("[gscs] SPARK dbg view=%s base=%s axis=%.0f max=%.0f col=%d span=%d sec=%d len=%d marks=%d",
				tostring(gscs.view), tostring(gscs.typeBase), SPARK.axis,
				SPARK.dbgMax or 0, SPARK.dbgCol or -1, SPARK.dbgSpan or 0, SPARK.dbgSec or 0,
				#out, marks))
		end
	end
	return out
end

-- 纵轴刻度：单幅 4 格，位置与 .menu 里 4 个 label 的 y 一一对应（顶 / 2/3 / 1/3 / 0）
function gsCombatStats_SparkY(k)
	if gscs.view ~= "graph" or not meta.loaded then return "" end
	SPARK.refresh()
	local f = SPARK.TICKS[k + 1]
	if not f then return "" end
	if f <= 0 then return "0" end
	return gsCombatStats_Num(math.floor(SPARK.axis * f + 0.5))
end

-- 横轴刻度：0 = 左 / 1 = 中 / 2 = 右，单位秒。
-- 位置不靠 .menu 里的静态 x，而是用 1em 空白把文字顶到对应的那一列上：
-- 曲线一行就是一列一个字符，刻度用同一套排版（同为 point 10、同为左对齐、
-- 同一个起点 x=196），所以字宽怎么变都不会和柱子错位。
-- 注意：刻度元素的 text point 必须和曲线行一致，否则 1em 不等于一列。
function gsCombatStats_SparkX(k)
	if gscs.view ~= "graph" or not meta.loaded then return "" end
	local _, _, dur = secSet()
	if not dur or dur <= 0 then return "" end
	SPARK.refresh()
	local total = math.max(1, math.floor(dur + 0.5))
	local last = SPARK.lastCol or (SPARK.COLS - 1)
	local txt, pad
	if k == 0 then
		txt, pad = "0s", 0                                  -- 第 0 列左边缘
	elseif k == 1 then
		txt, pad = string.format("%ds", math.floor(total / 2)), math.floor(last / 2) - 1
	else
		txt, pad = string.format("%ds", total), last - 1    -- 右端那列
	end
	if pad < 0 then pad = 0 end
	if pad > SPARK.COLS - 4 then pad = SPARK.COLS - 4 end  -- 「105s」约 2em，别顶出画布
	return string.rep(SPARK.BLANK, pad) .. txt
end

-- 图例：色块 + 名字（颜色号 → 那个人；颜色在 .menu 里按颜色号静态写好）
-- 点一下 = 只看这几人（▶ 打头），再点取消；空选就是全部 6 人
function gsCombatStats_SparkLegend(c)
	if gscs.view ~= "graph" or not meta.loaded then return "" end
	SPARK.refresh()
	local info = infoOfTag(SPARK.colorTag[c])
	if not info then return "" end
	local pick = SPARK.sel[c] and "▶ " or "■ "
	return pick .. (info.name or "?")
end

function gsCombatStats_PanelHas(i)
	if gscs.view == "type" then return typeList[i + 1] ~= nil end
	-- 曲线 / 分人曲线都不画表格行
	if gscs.view == "graph" or gscs.view == "help" then return false end
	return panelInfo(i) ~= nil
end

-- 列头随视图变：type 视图把「队员 / 输出」换成「类型 / 数值」
function gsCombatStats_PanelColMember()
	if gscs.view == "graph" or gscs.view == "help" then return "" end
	return (gscs.view == "type") and gsCombatStats_T("col.type") or gsCombatStats_T("col.member")
end

-- 列头按视图分开：只有本场 / 上一场带平均（输出 / 均DPR）；累计没有平均用 col.out，
-- 明细是类型数值用 col.value。三页共用带平均的列头会让玩家以为那两页缺了数据。
function gsCombatStats_PanelColOut()
	if gscs.view == "graph" or gscs.view == "help" then return "" end
	if gscs.view == "type" then return gsCombatStats_T("col.value") end
	if gscs.view == "cur" or gscs.view == "last" then return gsCombatStats_T("col.out_avg") end
	return gsCombatStats_T("col.out")
end

function gsCombatStats_PanelColTaken()
	if gscs.view == "graph" or gscs.view == "help" or gscs.view == "type" then return "" end
	return gsCombatStats_T("col.taken")
end

function gsCombatStats_PanelColHeal()
	if gscs.view == "graph" or gscs.view == "help" or gscs.view == "type" then return "" end
	return gsCombatStats_T("col.heal")
end

-- 明细页左右两列互斥的旧/新元素靠 enabled 切换（旧表头/旧输出格只在非明细存在）
function gsCombatStats_TypeVis()
	return gscs.view == "type"
end

function gsCombatStats_NotTypeVis()
	return gscs.view ~= "type"
end

-- 明细页左右两列各四个表头：k=0 类型 / k=1 数值
function gsCombatStats_TypeHead(k)
	if gscs.view ~= "type" then return "" end
	return gsCombatStats_T((k == 1) and "col.value" or "col.type")
end

-- 表格视图（累计 / 本场 / 上一场）才有承伤/治疗列；明细/曲线/帮助里隐藏开关
function gsCombatStats_CompactVis()
	local v = gscs.view
	return v == "acc" or v == "cur" or v == "last"
end

-- 全量模式显示「-」（点击收起），紧凑模式显示「+」（点击展开）
function gsCombatStats_CompactIcon(kind)
	local compact
	if kind == "heal" then compact = gscs.compact.heal else compact = gscs.compact.taken end
	return compact and "+" or "-"
end

function gsCombatStats_ToggleCompact(kind)
	if not gsCombatStats_CompactVis() then return "" end
	if kind == "taken" or kind == "heal" then
		gscs.compact[kind] = not gscs.compact[kind]
		gscs.uiDirty = true
	end
	return ""
end

-- 第二行子列标题：全量 3 列（物理/非物理/召唤物 或 队伍/其他/接受治疗）；
-- 紧凑 2 列（人物承伤/召唤承伤 或 提供治疗/接受治疗），第 3 列留空。
function gsCombatStats_PanelSubTaken(k)
	if not gsCombatStats_CompactVis() then return "" end
	if gscs.compact.taken then
		if k == 1 then return gsCombatStats_T("col.taken.own") end
		if k == 2 then return gsCombatStats_T("col.taken.csummon") end
		return ""
	end
	if k == 1 then return gsCombatStats_T("col.taken.phys") end
	if k == 2 then return gsCombatStats_T("col.taken.magic") end
	if k == 3 then return gsCombatStats_T("col.taken.summon") end
	return ""
end

function gsCombatStats_PanelSubHeal(k)
	if not gsCombatStats_CompactVis() then return "" end
	if gscs.compact.heal then
		if k == 1 then return gsCombatStats_T("col.heal.provide") end
		if k == 2 then return gsCombatStats_T("col.heal.recv") end
		return ""
	end
	if k == 1 then return gsCombatStats_T("col.heal.party") end
	if k == 2 then return gsCombatStats_T("col.heal.other") end
	if k == 3 then return gsCombatStats_T("col.heal.recv") end
	return ""
end

function gsCombatStats_PanelName(i)
	if gscs.view == "graph" or gscs.view == "help" then return "" end
	if gscs.view == "type" then
		local t = typeList[i + 1]
		return t and typeName(t) or ""
	end
	local info = panelInfo(i)
	if not info then return "" end
	return info.name or ""
end

-- 面板数字：四位以内直接显示，再大换 K / M / B（纯 ASCII，出多语言不用翻译单位）。
-- 后期累计动辄七八位，列宽是固定的，不压缩就会顶出格子。
function gsCombatStats_Num(v)
	local x = tonumber(v) or 0
	local a = math.abs(x)
	local s
	if a < 9999.5 then
		s = tostring(math.floor(a + 0.5))
	else
		local unit, div = "K", 1e3
		if a >= 999.5e6 then
			unit, div = "B", 1e9
		elseif a >= 999.5e3 then
			unit, div = "M", 1e6
		end
		local w = a / div
		if w < 100 then
			s = string.format("%.2f", w) .. unit   -- 12.35K / 10.00K
		else
			s = string.format("%.0f", w) .. unit
		end
	end
	if x < 0 and s ~= "0" then s = "-" .. s end
	return s
end

-- 明细右列（第 7–12 类）；左列的名字/数值继续走 PanelName / PanelOut
function gsCombatStats_PanelTypeNameR(i)
	if gscs.view ~= "type" then return "" end
	local t = typeList[i + 7]
	return t and typeName(t) or ""
end

function gsCombatStats_PanelTypeValR(i)
	if gscs.view ~= "type" then return "" end
	local t = typeList[i + 7]
	local info = focusInfo()
	if not t or not info then return "" end
	return gsCombatStats_Num(OUT.of(info.tag, t))
end

function gsCombatStats_PanelOut(i)
	if gscs.view == "graph" or gscs.view == "help" then return "" end
	if gscs.view == "type" then
		local t = typeList[i + 1]
		local info = focusInfo()
		if not t or not info then return "" end
		return gsCombatStats_Num(OUT.of(info.tag, t))
	end
	local info = panelInfo(i)
	if not info then return "" end
	local total = OUT.total(info.tag)
	if gscs.view == "cur" or gscs.view == "last" then
		-- 本场 / 上一场：「总输出 / 均DPR」。均DPR = 个人总输出 ÷ 轮数（同标题「均」的 roundsOf）；
		-- 没有战斗（没有时长）整格留空；该队员 0 输出只显示 0（不打「/ 0」）。
		local _, _, dur = secSet()
		if not dur or dur <= 0 then return "" end
		local txt = gsCombatStats_Num(total)
		if total == 0 then return txt end
		return txt .. " / " .. gsCombatStats_Num(total / roundsOf(dur))
	end
	return gsCombatStats_Num(total)
end

-- 承伤 / 治疗各拆成三格（物理·非物理·召唤物 / 队伍·其他·接受治疗）；
-- 紧凑模式复用前两格（人物承伤·召唤承伤 / 提供治疗·接受治疗），第三格留空。
-- .menu 里是三个固定右对齐的格子，数字才能像表格一样对齐。
function gsCombatStats_PanelTakenK(i, k)
	if gscs.view == "type" or gscs.view == "graph" or gscs.view == "help" then return "" end
	local info = panelInfo(i)
	if not info then return "" end
	local _, taken, takenSummon = viewSet()
	if gscs.compact.taken then
		if k == 1 then
			local t = taken[info.tag]
			return gsCombatStats_Num(((t and t[1]) or 0) + ((t and t[2]) or 0))
		end
		if k == 2 then return gsCombatStats_Num(takenSummon[info.tag] or 0) end
		return ""
	end
	if k == 3 then return gsCombatStats_Num(takenSummon[info.tag] or 0) end
	local t = taken[info.tag]
	return gsCombatStats_Num((t and t[k]) or 0)
end

function gsCombatStats_PanelHealK(i, k)
	if gscs.view == "type" or gscs.view == "graph" or gscs.view == "help" then return "" end
	local info = panelInfo(i)
	if not info then return "" end
	local _, _, _, heal, recv = viewSet()
	if gscs.compact.heal then
		if k == 1 then
			local h = heal[info.tag]
			return gsCombatStats_Num(((h and h[1]) or 0) + ((h and h[2]) or 0))
		end
		if k == 2 then return gsCombatStats_Num(recv[info.tag] or 0) end
		return ""
	end
	if k == 3 then return gsCombatStats_Num(recv[info.tag] or 0) end
	local h = heal[info.tag]
	return gsCombatStats_Num((h and h[k]) or 0)
end

function gsCombatStats_PanelTaken(i)
	if gscs.view == "type" or gscs.view == "graph" or gscs.view == "help" then return "" end
	if not panelInfo(i) then return "" end
	if gscs.compact.taken then
		return gsCombatStats_PanelTakenK(i, 1) .. " / " .. gsCombatStats_PanelTakenK(i, 2)
	end
	return gsCombatStats_PanelTakenK(i, 1) .. " / " .. gsCombatStats_PanelTakenK(i, 2)
		.. " / " .. gsCombatStats_PanelTakenK(i, 3)
end

function gsCombatStats_PanelHeal(i)
	if gscs.view == "type" or gscs.view == "graph" or gscs.view == "help" then return "" end
	if not panelInfo(i) then return "" end
	if gscs.compact.heal then
		return gsCombatStats_PanelHealK(i, 1) .. " / " .. gsCombatStats_PanelHealK(i, 2)
	end
	return gsCombatStats_PanelHealK(i, 1) .. " / " .. gsCombatStats_PanelHealK(i, 2)
		.. " / " .. gsCombatStats_PanelHealK(i, 3)
end

function gsCombatStats_PanelTitle()
	local view = gscs.view
	local label = viewLabel(view)
	-- 渲染路径（.menu 每帧求值）**禁止碰引擎**：读档/换会话期间这里照样被拉，
	-- 那时 Infinity_GetGameTicks / EEex_Area_GetVisible / 精灵指针都不保证有效。
	-- 所以：① 不在这里补读 GAM（改由事件路径和按 F8 时读）；② 时间只用 UiMs。
	-- 队伍扫描（refreshTeam）与读档补读都已经挪到事件路径 / gsCombatStats_PanelOpen。
	if not meta.loaded then return label end
	-- 只做纯 Lua 的重排：数据变了（事件路径刷新过 slotInfo）这里才跟着换顺序
	local now = gsCombatStats_UiMs()
	if now - PTIME.panel >= 1000 then
		PTIME.panel = now
		rebuildOrder()
		if view == "type" then rebuildTypes() end
	end

	if view == "help" then return gsCombatStats_T("help.title") end

	if view == "type" then
		local info = focusInfo()
		if not info then return label end
		-- 带上「第几人 / 共几人」，配合底部的 ◀ ▶ 换人
		local n, pos = 0, 0
		for i = 0, SLOT_COUNT - 1 do
			local it = panelInfo(i)
			if it then
				n = n + 1
				if it.tag == info.tag then pos = n end
			end
		end
		local sv, st = MX.hit.pick("best", info.tag)
		return gsCombatStats_TF("title.type", label, info.name or "?",
			pos, n, gsCombatStats_Num(allTimePeakTag(info.tag)), MX.hit.text(sv, st))
	end

	if view == "graph" then
		SPARK.refresh()
		local _, maxSec, dur = secSet()
		if not dur or dur <= 0 then
			return gsCombatStats_TF("title.no_battle", label)
		end
		-- 纵轴上限不再写进标题：左边 4 个刻度就是 axisMax / 2⁄3 / 1⁄3 / 0
		local sv, st = MX.hit.pick((dataView() == "last") and "last" or "cur")
		return gsCombatStats_TF("title.graph", label,
			gsCombatStats_Num(teamPeakDpr()),
			gsCombatStats_Num(teamAvgDpr()),
			math.max(1, math.ceil(((maxSec or 0) + 1) / SPARK.COLS)),
			MX.hit.text(sv, st))
	end

	if view == "cur" then
		if not battle.active then
			return gsCombatStats_TF("title.no_battle", label)
		end
		local secs = math.floor(math.max(0, battle.lastTick - battle.startTick) / TICKS_PER_SEC)
		local sv, st = MX.hit.pick("cur")
		return gsCombatStats_TF("title.cur", label, secs,
			gsCombatStats_Num(teamPeakDpr()),
			gsCombatStats_Num(teamAvgDpr()), MX.hit.text(sv, st))
	end
	if view == "last" then
		local _, _, dur = secSet()
		local secs = math.max(1, math.floor(dur + 0.5))
		local sv, st = MX.hit.pick("last")
		return gsCombatStats_TF("title.last", label, secs,
			gsCombatStats_Num(teamPeakDpr()),
			gsCombatStats_Num(teamAvgDpr()), MX.hit.text(sv, st))
	end
	-- 累计：只报全队历史最高一轮与最高单次，不带时长 / 事件数
	local sv, st = MX.hit.pick("acc")
	return gsCombatStats_TF("title.acc", label,
		gsCombatStats_Num(allTimePeakTeam()), MX.hit.text(sv, st))
end

function gsCombatStats_PanelFooter()
	if gscs.view == "graph" or gscs.view == "help" then
		-- 曲线页这一行留给图例；帮助页不用页脚
		return ""
	end
	if gscs.view == "type" then
		local info = focusInfo()
		if not info then return gsCombatStats_T("misc.no_member") end
		if typeRestCount == 0 then
			return gsCombatStats_TF("footer.type.all", info.name or "?", #typeList)
		end
		return gsCombatStats_TF("footer.type.rest", info.name or "?",
			typeRestCount, gsCombatStats_Num(typeRest))
	end
	local _, _, _, _, _, sum = viewSet()
	local summon = 0
	if sum then
		for t = 1, TYPE_COUNT do summon = summon + (sum[t] or 0) end
	end
	return gsCombatStats_TF("footer.party",
		gsCombatStats_Num(OUT.party()), gsCombatStats_Num(summon))
end

------------------------------------------------------------
-- 帮助页：第六个视图，? 按钮开关
-- 一页只显示一段（左侧 4 个子项切换），所以正文从 11pt 放大到 15pt，
-- 字号够大才读得下去；8 行是四段里最长的一段（数据定义）。
------------------------------------------------------------
gscs.helpBack = "cur"
gscs.helpPage = "views"      -- 左侧选中的子页：views / controls / defs / notes

local HELP_HEADS = {
	views = "help.h.views",
	controls = "help.h.controls",
	defs = "help.h.defs",
	notes = "help.h.notes",
}
local HELP_VIEW_KEYS = {
	"help.views.1", "help.views.2", "help.views.3", "help.views.4", "help.views.5",
}
local HELP_CONTROL_KEYS = {
	"help.controls.1", "help.controls.2", "help.controls.3", "help.controls.4",
	"help.controls.5",
}
local HELP_DEF_KEYS = {
	"help.defs.1", "help.defs.2", "help.defs.3", "help.defs.4",
	"help.defs.5", "help.defs.6", "help.defs.7", "help.defs.8",
}
local HELP_NOTE_KEYS = {
	"help.notes.1", "help.notes.2", "help.notes.3", "help.notes.4", "help.notes.5",
	"help.notes.6", "help.notes.7", "help.notes.8",
}
local HELP_LINES = {
	views = HELP_VIEW_KEYS,
	controls = HELP_CONTROL_KEYS,
	defs = HELP_DEF_KEYS,
	notes = HELP_NOTE_KEYS,
}

function gsCombatStats_HelpHead(group)
	if gscs.view ~= "help" then return "" end
	local key = HELP_HEADS[group]
	return key and gsCombatStats_T(key) or ""
end

function gsCombatStats_HelpText(group, i)
	if gscs.view ~= "help" then return "" end
	local keys = HELP_LINES[group]
	local key = keys and keys[i]
	return key and gsCombatStats_T(key) or ""
end

-- 左侧子项列表：选中的那只用 ▼（展开），其余 ▶，让人一眼看出能点
-- 只用 ▼/▶（U+25BC/U+25B6）：中文常用字体都有；▸(U+25B8) 在有些 CJK 字体里缺字形。
function gsCombatStats_HelpTab(id)
	local head = HELP_HEADS[id]
	if gscs.view ~= "help" or not head then return "" end
	return ((gscs.helpPage == id) and "▼ " or "▶ ") .. gsCombatStats_T(head)
end

-- 点左侧子项：只切页，不离开帮助页
function gsCombatStats_HelpPick(id)
	if gscs.view == "help" and HELP_LINES[id] then gscs.helpPage = id end
	return ""
end

-- 子项只在帮助页存在（.menu 里当 enabled 用）：表格页里它们排在队员行之后，
-- 若一直占位会把队员名的点击吃掉。
function gsCombatStats_HelpVis()
	return gscs.view == "help"
end

-- 右侧正文：标题取当前子页，行号从 1 数到 8（最长的一段）
function gsCombatStats_HelpCatHead()
	return gsCombatStats_HelpHead(gscs.helpPage)
end

function gsCombatStats_HelpRow(i)
	return gsCombatStats_HelpText(gscs.helpPage, i)
end

function gsCombatStats_HelpButton()
	return (gscs.view == "help") and "◀" or "?"
end

function gsCombatStats_HelpVersion()
	if gscs.view ~= "help" then return "" end
	return "gsCombatStats v" .. tostring(gscs.VERSION)
end

function gsCombatStats_ToggleHelp()
	if gscs.view == "help" then
		local back = gscs.helpBack
		if back ~= "acc" and back ~= "cur" and back ~= "last"
			and back ~= "type" and back ~= "graph" then
			back = "cur"
		end
		gscs.view = back
		if back == "type" then
			rebuildTypes()
		elseif back == "graph" then
			SPARK.at = 0
			SPARK.refresh()
		end
	else
		gscs.helpBack = gscs.view
		gscs.view = "help"
	end
	return ""
end

function gsCombatStats_SetView(v)
	local origin = gscs.view
	if origin == "help" then origin = gscs.helpBack end
	if v == "type" then
		if origin == "acc" or origin == "cur" or origin == "last" then
			gscs.typeBase = origin
		end
		gscs.view = "type"
		rebuildTypes()
	elseif v == "graph" then
		if origin == "acc" or origin == "cur" or origin == "last" then
			gscs.typeBase = origin
		end
		gscs.view = "graph"
		SPARK.at = 0
		SPARK.refresh()
	elseif VIEW_SET[v] then
		gscs.view = v
		rebuildOrder()
	end
	return ""
end

-- 点列头循环：输出 → 承伤 → 治疗 → 名字 → 输出
-- 帮助页里列头是空串，但仍占着 area（在帮助文本之上），点上去要当没点
function gsCombatStats_SetSort(key)
	if gscs.view == "type" or gscs.view == "help" then return "" end
	if SORT_SET[key] then
		gscs.sortKey = key
		rebuildOrder()
	end
	return ""
end

-- 点队员名：聚焦该队员并切到类型明细
-- （类型 / 分人视图里整行都挂着这个回调，但那两个视图的行不是队员，直接忽略）
function gsCombatStats_Focus(i)
	if gscs.view == "type" or gscs.view == "graph" or gscs.view == "help" then return "" end
	local info = panelInfo(i)
	if info then
		gscs.focus = info.tag
		if gscs.view ~= "type" then gscs.typeBase = gscs.view end
		gscs.view = "type"
		rebuildTypes()
	end
	return ""
end

-- 类型视图里换人（按面板显示顺序循环）
local function cycleFocus(step)
	if gscs.view ~= "type" then return "" end
	refreshTeam()
	rebuildOrder()
	local list = {}
	for i = 0, SLOT_COUNT - 1 do
		local info = panelInfo(i)
		if info then list[#list + 1] = info end
	end
	if #list == 0 then return "" end
	local cur = focusInfo()
	local pos = 1
	for idx = 1, #list do
		if cur and list[idx].tag == cur.tag then
			pos = idx
			break
		end
	end
	local target = pos + (step or 1)
	if target < 1 then target = #list end
	if target > #list then target = 1 end
	gscs.focus = list[target].tag
	rebuildTypes()
	return ""
end

-- 明细页底部换人按钮
function gsCombatStats_TypePrev()
	return cycleFocus(-1)
end

function gsCombatStats_TypeNext()
	return cycleFocus(1)
end

-- 列头点击：明细页的旧列头已隐藏，只保留表格视图排序
function gsCombatStats_HeaderClick(key)
	if gscs.view == "type" then return "" end
	return gsCombatStats_SetSort(key)
end

function gsCombatStats_CycleView()
	if gscs.view == "acc" then
		gscs.view = "cur"
	elseif gscs.view == "cur" then
		gscs.view = "last"
	elseif gscs.view == "last" then
		gscs.typeBase = "last"
		gscs.view = "type"
		rebuildTypes()
	elseif gscs.view == "type" then
		gscs.view = "graph"
		SPARK.at = 0
	else
		gscs.view = "acc"
	end
	rebuildOrder()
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
	-- 按 F8 是「安全时机」：补读 GAM、扫队伍都在这里做。
	-- 渲染路径（每帧）不许碰引擎，所以它只读这里留下的内存快照。
	if not meta.loaded then loadAcc() end
	if meta.loaded then
		refreshTeam()
		rebuildOrder()
		if gscs.view == "type" then rebuildTypes() end
	end
	PTIME.panel = 0        -- 打开后第一帧再按新数据重排一次
	SPARK.at = 0           -- 曲线也立刻重画一次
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

-- HUD 收起（回主菜单 / 读档 / 关界面）时收面板。
-- ⚠️ 只在「会话还活着」时调（HUD 的 onClose 那条路）。会话销毁回调里一律不碰 UI：
-- 那时界面栈可能已经拆了，Infinity_IsMenuOnStack / Infinity_PopMenu 都可能落到已释放的对象上。
function gsCombatStats_PanelForceClose(reason)
	local onStack = panelOnStack()
	local popped = false
	if onStack and type(Infinity_PopMenu) == "function" then
		local ok, err = pcall(Infinity_PopMenu, PANEL_NAME)
		popped = ok
		if not ok then print("[gscs] 强制收起面板失败：" .. tostring(err)) end
	end
	gscs.panelOpen = false
	PTIME.panel = 0
	-- 无条件记一行：崩溃后靠它判断「收面板这一步到底有没有跑到、有没有弹」
	note(string.format("[gscs] 收面板（%s）：onStack=%s popped=%s",
		tostring(reason), tostring(onStack), tostring(popped)))
	return onStack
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

-- 最高单次（F9 快照）：单体与群体各一个，带主类型下标（类型名在面板标题里才翻）
function MX.hit.fmtRows(infos, maxMap)
	MX.hit.settle(nowTicks())
	local out = {}
	for _, info in ipairs(infos) do
		local r = maxMap[info.tag]
		if r then
			out[#out + 1] = string.format("slot%d tag=%s: 单次=%d(类型%d) 群体=%d(类型%d)",
				info.slot, info.tag, r.s or 0, r.st or 0, r.g or 0, r.gt or 0)
		end
	end
	if #out == 0 then out[1] = "（队伍为空）" end
	return out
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

------------------------------------------------------------
-- F9 事件导出
--   F9       = 把「最近一场（进行中算本场，否则上一场）」以来的逐事件记录追加到
--              gsCombatStats_events.tsv（首次写表头；每次会话第一条写一行 # session）
--   Shift+F9 = 原来的文本汇总快照 gsCombatStats_Dump()
--
--   事件表 / seq / cursor 全部只在内存：回主菜单（resetMemory）、读档/换档（syncSession）
--   一律清空，避免跨档重复或串数据。
--
--   TSV 列（英文表头）：
--     seq battle round t tick kind member target dtype value raw hp_before hp_after res wall
--   kind:   dmg（输出，含召唤物归主人、dtype=summon）/ taken（承伤）/ heal（治疗合并行）
--   heal:   每（成员 + 桶 party/other）每 6 秒（一轮，6×TICKS_PER_SEC）合并一条；
--           未满 6 秒的桶 F9 时不导出（留在内存继续累加），满了或战斗结束时才结算。
--   召唤物: dmg/taken 归到主人名下、dtype 写 summon；治疗目标为召唤物算 other。
--   资源:   只记 resref（不查 tlk 显示名）；m_sourceRes 为空时依次看 m_res/m_res2/m_res3。
--   wall:   仅每场第一条记录填 %Y-%m-%d %H:%M:%S（开战时取一次 os.date）。
------------------------------------------------------------
gscs.EVENT_PATH = "gsCombatStats_events.tsv"
gscs.EV_EVENT_CAP = 20000   -- 内存里最多留多少条事件（超了丢最旧的）

-- 状态全放 gscs.ev（主 chunk 的 local 名额已满 200）
function gsCombatStats_EvReset()
	gscs.ev = {
		seq = 0,            -- 已分配的最大 seq
		cursor = 1,         -- 下一条待导出的 seq
		battleNo = 0,       -- 会话内战斗序号（1 起）
		startSeq = 0,       -- 当前（进行中）战斗的起始 seq
		lastStartSeq = 0,   -- 最近一场已结束战斗的起始 seq
		recs = {},          -- 已结算事件，按 seq 升序
		heal = {},          -- 未结算的治疗累加桶（key = tag|bucket）
		wall = "",          -- 本场第一条记录要带的墙钟时间
		wallPending = false,
		sessionMarked = false,   -- 本次会话是否已往文件写过 # session
	}
end
gsCombatStats_EvReset()

-- 6 秒治疗桶的轮号（对齐战斗开始；比例随帧率变，所以每次现算）
function gsCombatStats_EvRound(now)
	if not battle.active then return 0 end
	local span = 6 * TICKS_PER_SEC
	if span <= 0 then return 0 end
	local r = math.floor(((now or 0) - battle.startTick) / span)
	if r < 0 then r = 0 end
	return r
end

-- 任意精灵的显示名（nil 安全；给事件导出用）
function gsCombatStats_EvSpriteName(sprite)
	if not sprite then return "?" end
	return displayNameOf(sprite)
end

-- 队员显示名：优先用 refreshTeam 缓存的 slotInfo[slot].name，没有就现读精灵
function gsCombatStats_EvMemberName(slot, sprite)
	if slot and slot >= 0 then
		local info = slotInfo[slot]
		if info and info.name and info.name ~= "" then return info.name end
	end
	if sprite then return displayNameOf(sprite) end
	return "?"
end

-- 追加一条已结算事件（分配 seq；每场第一条补 wall）
function gsCombatStats_EvAdd(rec)
	local ev = gscs.ev
	if not ev then gsCombatStats_EvReset(); ev = gscs.ev end
	if ev.wallPending then
		if ev.wall and ev.wall ~= "" then rec.wall = ev.wall end
		ev.wallPending = false
	end
	ev.seq = ev.seq + 1
	rec.seq = ev.seq
	ev.recs[#ev.recs + 1] = rec
	local cap = gscs.EV_EVENT_CAP or 20000
	if #ev.recs > cap then table.remove(ev.recs, 1) end
	return rec
end

-- 记一条伤害 / 承伤（一次 effect 调两次：一条 dmg，有队员目标时再一条 taken）
function gsCombatStats_EvAddHit(kind, member, target, dtype, value, raw, hpBefore, hpAfter, res, now)
	local ev = gscs.ev
	if not ev or not battle.active then return nil end
	local secs = (now - battle.startTick) / TICKS_PER_SEC
	if secs < 0 then secs = 0 end
	return gsCombatStats_EvAdd({
		battle = ev.battleNo,
		round = gsCombatStats_EvRound(now),
		t = secs,
		tick = now,
		kind = kind,
		member = member or "?",
		target = target or "?",
		dtype = dtype or "",
		value = value or 0,
		raw = raw,
		hp_before = hpBefore,
		hp_after = hpAfter,
		res = res or "",
	})
end

-- 治疗累加桶 → 一条 heal 记录。
--   all=true  全部结算（战斗结束、换比例前）
--   all=false 只结算已经过完的桶（b.round < 当前 round），当前未满 6 秒的留着（F9 时忽略）
function gsCombatStats_EvFlushHeal(all, now)
	local ev = gscs.ev
	if not ev or not ev.heal then return 0 end
	local curRound
	if not all then
		if not battle.active then
			all = true
		else
			curRound = gsCombatStats_EvRound(now or nowTicks())
		end
	end
	local keys = {}
	for k, b in pairs(ev.heal) do
		if all or b.round < curRound then keys[#keys + 1] = k end
	end
	local n = 0
	for i = 1, #keys do
		local b = ev.heal[keys[i]]
		ev.heal[keys[i]] = nil
		if b and b.n > 0 then
			gsCombatStats_EvAdd({
				battle = b.battle, round = b.round, t = b.round * 6, tick = b.lastTick or 0,
				kind = "heal", member = b.member or "?", target = b.target or "",
				dtype = b.bucket or "other", value = b.sum, raw = "",
				hp_before = b.hpBefore, hp_after = b.hpAfter, res = b.res or "",
			})
			n = n + 1
		end
	end
	return n
end

-- 治疗事件入桶（每成员 + 桶每 6 秒一条；不同 res 混进同一桶时 res 留空）
function gsCombatStats_EvHealAdd(tag, memberName, bucket, targetName, healed, hpBefore, hpAfter, res, now)
	if not battle.active then return end
	local ev = gscs.ev
	if not ev then return end
	now = now or 0
	local round = gsCombatStats_EvRound(now)
	local key = tostring(tag) .. "|" .. tostring(bucket)
	local b = ev.heal[key]
	if b and b.round ~= round then
		gsCombatStats_EvFlushHeal(false, now)   -- 过轮了：把旧桶结算成记录
		b = ev.heal[key]
	end
	if not b then
		b = { battle = ev.battleNo, round = round, member = memberName or "?",
			bucket = bucket or "other", target = targetName or "", sum = 0,
			hpBefore = hpBefore, hpAfter = hpAfter, res = res or "", n = 0, lastTick = now }
		ev.heal[key] = b
	end
	b.sum = b.sum + (healed or 0)
	b.hpAfter = hpAfter
	b.lastTick = now
	b.n = b.n + 1
	if b.n > 1 and b.res ~= (res or "") then b.res = "" end
end

-- 新的一场：序号 +1、记起始 seq、取一次墙钟时间；顺手裁掉更早的场次
function gsCombatStats_EvBattleStart(now)
	local ev = gscs.ev
	if not ev then gsCombatStats_EvReset(); ev = gscs.ev end
	gsCombatStats_EvFlushHeal(true)   -- 保险：上一场若有残留未结算桶
	ev.battleNo = ev.battleNo + 1
	ev.startSeq = ev.seq + 1
	ev.wallPending = true
	ev.wall = ""
	if type(os) == "table" and type(os.date) == "function" then
		local ok, d = pcall(os.date, "%Y-%m-%d %H:%M:%S")
		if ok and type(d) == "string" then ev.wall = d end
	end
	-- 只保留上一场 + 本场（更早的已经不在「最近一场」的导出窗口里）
	local keepFrom = ev.battleNo - 1
	local recs = ev.recs
	local n = 0
	for i = 1, #recs do
		local r = recs[i]
		if (r.battle or 0) >= keepFrom then n = n + 1; recs[n] = r end
	end
	for i = n + 1, #recs do recs[i] = nil end
end

-- 一场结束：把未满 6 秒的治疗桶补一条（R3：有多少算多少），记下起始 seq
function gsCombatStats_EvBattleEnd()
	gsCombatStats_EvFlushHeal(true)
	local ev = gscs.ev
	if not ev then return end
	if ev.startSeq and ev.startSeq > 0 then ev.lastStartSeq = ev.startSeq end
	ev.startSeq = 0
	ev.wallPending = false
end

-- 下一次导出的起点：max(cursor, 最近一场战斗的起始 seq)
--   「最近一场」= 进行中算本场，否则算上一场
function gsCombatStats_EvStartSeq()
	local ev = gscs.ev
	if not ev then return 1 end
	local start = ev.cursor or 1
	local recent = 0
	if battle.active then
		recent = ev.startSeq or 0
	else
		recent = ev.lastStartSeq or 0
	end
	if recent > start then start = recent end
	if start < 1 then start = 1 end
	return start
end

-- 一条事件 → TSV 行（15 列；空值留空）
function gsCombatStats_EvRow(r)
	local function clean(v)
		if v == nil then return "" end
		local s = tostring(v)
		s = s:gsub("[\t\r\n]", " ")
		return s
	end
	local function num(v)
		if v == nil then return "" end
		if type(v) == "number" then return string.format("%d", math.floor(v + 0.5)) end
		local s = tostring(v)
		if s == "" then return "" end
		return clean(s)
	end
	local t = tonumber(r.t) or 0
	return table.concat({
		num(r.seq), num(r.battle), num(r.round), string.format("%.2f", t), num(r.tick),
		clean(r.kind), clean(r.member), clean(r.target), clean(r.dtype),
		num(r.value), num(r.raw), num(r.hp_before), num(r.hp_after),
		clean(r.res), clean(r.wall),
	}, "\t")
end

-- F9：把上次导出之后、最近一场范围内的事件追加进 gsCombatStats_events.tsv
function gsCombatStats_Export()
	if not meta.loaded then loadAcc() end
	if not meta.loaded then
		print("[gscs] 没有可读的 GAM 变量（先进游戏再按 F9）")
		return 0
	end
	pcall(function() tickBattle(nowTicks(), areaResref()) end)
	-- 已过完的 6 秒治疗桶先结算；当前这一轮未满的留在内存（F9 时忽略）
	gsCombatStats_EvFlushHeal(false, nowTicks())
	local ev = gscs.ev
	if not ev then gsCombatStats_EvReset(); ev = gscs.ev end
	local startSeq = gsCombatStats_EvStartSeq()
	local rows, lastSeq = {}, 0
	for i = 1, #ev.recs do
		local r = ev.recs[i]
		if (r.seq or 0) >= startSeq then
			rows[#rows + 1] = gsCombatStats_EvRow(r)
			lastSeq = r.seq
		end
	end
	if #rows == 0 then
		print(string.format("[gscs] 导出：无新事件（seq 起点 %d，内存 %d 条，cursor=%d）",
			startSeq, #ev.recs, ev.cursor or 1))
		return 0
	end
	if type(io) ~= "table" or type(io.open) ~= "function" then
		print("[gscs] 导出失败：当前环境没有 io.open")
		return 0
	end
	local path = gscs.EVENT_PATH or "gsCombatStats_events.tsv"
	local needHeader = true
	local okR, fr = pcall(io.open, path, "r")
	if okR and fr then
		local first = nil
		pcall(function() first = fr:read("*l") end)
		pcall(function() fr:close() end)
		if first and first ~= "" then needHeader = false end
	end
	local okO, f = pcall(io.open, path, "a")
	if not okO or not f then
		print("[gscs] 导出失败：无法写 " .. path .. "（" .. tostring(f) .. "）")
		return 0
	end
	local okW = true
	if needHeader then
		okW = pcall(f.write, f,
			"seq\tbattle\tround\tt\ttick\tkind\tmember\ttarget\tdtype\tvalue\traw\thp_before\thp_after\tres\twall\n")
	end
	if okW and not ev.sessionMarked then
		local stamp = ""
		if type(os) == "table" and type(os.date) == "function" then
			local okD, d = pcall(os.date, "%Y-%m-%d %H:%M:%S")
			if okD and type(d) == "string" then stamp = d end
		end
		okW = pcall(f.write, f, "# session " .. stamp .. "\n")
	end
	if okW then
		for i = 1, #rows do
			if not pcall(f.write, f, rows[i] .. "\n") then okW = false; break end
		end
	end
	pcall(f.flush, f)
	pcall(function() f:close() end)
	if not okW then
		print("[gscs] 导出失败：写文件出错（" .. path .. "）")
		return 0
	end
	ev.sessionMarked = true
	ev.cursor = lastSeq + 1
	-- 已导出（或早于最近一场窗口、以后也不会再导）的记录顺手清掉，长会话不涨内存
	do
		local recs = ev.recs
		local n = 0
		for i = 1, #recs do
			local r = recs[i]
			if (r.seq or 0) >= ev.cursor then n = n + 1; recs[n] = r end
		end
		for i = n + 1, #recs do recs[i] = nil end
	end
	print(string.format("[gscs] 导出 %d 条（seq %d..%d）→ %s", #rows, startSeq, lastSeq, path))
	return #rows
end

-- Shift 是否按着（区分 F9 事件导出 / Shift+F9 文本快照）
function gsCombatStats_ShiftDown()
	if type(EEex_Key_IsDown) ~= "function" then return false end
	local l, r = 0x400000E1, 0x400000E6   -- SDLK_LSHIFT / SDLK_RSHIFT
	if type(SDL_Keycode) == "table" then
		l = SDL_Keycode.SDLK_LSHIFT or l
		r = SDL_Keycode.SDLK_RSHIFT or r
	end
	local ok, v = pcall(EEex_Key_IsDown, l)
	if ok and v then return true end
	ok, v = pcall(EEex_Key_IsDown, r)
	return ok and v == true
end

------------------------------------------------------------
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

	-- 队伍身份：tag 是记账维度（EEex UUID）。cidx / resref / uuid 原值只用于排查换位问题，
	-- 面板与日志都用不到，这里只留 pidx + tag + 名字（一行一个人）。
	print(string.format(
		"[gscs] === 队伍身份 人数=%d（pidx 头像序；记账按 tag = EEex UUID）===",
		#infos))
	for _, info in ipairs(infos) do
		print(string.format("[gscs] pidx=%d tag=%s name=[%s]",
			info.slot, info.tag, displayNameOf(info.sprite)))
	end

	print("[gscs] === 累计（存档，含此前所有战斗）type_count=" .. TYPE_COUNT .. " ===")
	for _, line in ipairs(fmtMemberRows(acc, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(accSummon, accSummonBy, infos))
	print("[gscs] 最高单次: " .. string.format("单次=%d(类型%d) 群体=%d(类型%d)",
		MX.team.s, MX.team.st, MX.team.g, MX.team.gt))
	for _, line in ipairs(MX.hit.fmtRows(infos, MX.acc)) do print("[gscs] " .. line) end
	print("[gscs] 承伤（phys=物理 / magic=非物理）:")
	for _, line in ipairs(fmtDefenseRows(infos, accTaken, accHeal, accHealRecv, accTakenSummon)) do print("[gscs] " .. line) end

	print("[gscs] === 本场 tick=" .. battle.lastTick .. " events=" .. battle.events .. " ===")
	for _, line in ipairs(fmtMemberRows(cur, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(curSummon, curSummonBy, infos))
	-- 本场 / 上一场只打输出明细；最高单次与承伤明细看累计那段就够了（省一半篇幅）

	print("[gscs] === 上一场 ===")
	for _, line in ipairs(fmtMemberRows(last, infos)) do print("[gscs] " .. line) end
	print("[gscs] " .. fmtSummonLine(lastSummon, lastSummonBy, infos))
end

------------------------------------------------------------
-- 安装：先存原函数再包装。EEex 自己的 OnDamageEffectDone 负责给
-- 「按伤害打断施法」记账，覆盖掉它会让打断失效。
------------------------------------------------------------
local function install()
	if gscs.installed then return end

	-- 时间轴先定下来：ticks/秒 = 30 × 帧率（60 fps 下是 1800，不是 900）
	gsCombatStats_RefreshTickScale()
	note(string.format("[gscs] 时间轴 %d ticks/s（%s；帧率选项 %d，45 s 兜底 = %d ticks）",
		gsCombatStats_TickScale(), tostring(gscs.tickScaleWhy),
		gscs.iniFps or 30, 45 * gsCombatStats_TickScale()))

	-- 先认版本（两个 EEex label 当地址指纹），日志里能看到当前跑的是哪套地址
	probeVersion()

	-- 削弱白名单（Part 2）：Part 1 不依赖它，读不到就是空表
	local allow = gsCombatStats_NerfLoadAllow()
	local allowCount = 0
	for _ in pairs(allow) do allowCount = allowCount + 1 end
	gscs.allowCount = allowCount
	local sigCount = #(gscs.allowSig or {})
	gscs.sigCount = sigCount
	-- R3 上限：组件 2 安装时选的 300/400/500（gsnerf.2da），读不到用常量默认值
	gsCombatStats_NerfLoadCap()
	-- 读不到 gsnerf.2da = 没装组件 2 → 关掉削弱（只装组件 1 就该是纯统计）
	local comp2 = gsCombatStats_NerfGate()
	note("[gscs] 削弱白名单 " .. allowCount .. " 条 + 伤害签名 " .. sigCount
		.. " 条（来源=" .. tostring(gscs.allowVia)
		.. "）；NERF_ENABLED=" .. tostring(gscs.NERF_ENABLED)
		.. (comp2 and "" or "（组件 2 未装 → 只统计）")
		.. " DRYRUN=" .. tostring(gscs.NERF_DRYRUN)
		.. " 上限=" .. tostring(gscs.NERF_ABS_CAP)
		.. "（来源=" .. tostring(gscs.nerfCapVia) .. "）")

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
	print("[gscs] 阶段1：伤害钩子已接管（统计已开启，F9 导出事件 / Shift+F9 打印快照）")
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
-- 这里**只清内存，不碰 UI/引擎**——回调时机是「引擎已经清理完会话」，
-- 界面栈可能已经拆掉，Infinity_IsMenuOnStack / Infinity_PopMenu 都会落到已释放对象上
-- （2026-12-11 快速读档必崩就是这一步：先调 UI 再清内存）。
-- 残留面板留到下一次安全时机收：读档后第一次按键，或用户按 F8（PanelToggle 会先关）。
------------------------------------------------------------
if type(EEex_GameState_AddDestroyedListener) == "function" then
	EEex_GameState_AddDestroyedListener(function()
		note("[gscs] 会话销毁：清内存（面板待收）")
		gscs.pendingPop = true
		gscs.panelOpen = false
		PTIME.panel = 0
		resetMemory()
		SPARK.cache = {}
		SPARK.at = 0
		SPARK.colorOfTag = {}
		SPARK.colorTag = {}
		SPARK.sel = {}
		SPARK.selOrder = {}
		slotInfo = {}
		teamTags = {}
		note("[gscs] 会话销毁：内存已清")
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
		PTIME.panel = 0
		SPARK.at = 0
		if not ok then print("[gscs] 初始化清面板栈失败（忽略）") end
	end)
end

-- F8 面板 / F9 打印快照
------------------------------------------------------------
local F8 = (SDL_Keycode and SDL_Keycode.SDLK_F8) or 0x40000041
local F9 = (SDL_Keycode and SDL_Keycode.SDLK_F9) or 0x40000042
if type(EEex_Key_AddPressedListener) == "function" then
	EEex_Key_AddPressedListener(function(key)
		-- 读档后第一次按键：把可能残留的旧面板收掉（会话销毁回调里不能做的 UI 调用挪到这里）。
		-- 先问引擎在不在栈上：面板一般随世界界面一起销毁，没事就别盲弹。
		if gscs.pendingPop then
			gscs.pendingPop = false
			if type(Infinity_IsMenuOnStack) == "function" and type(Infinity_PopMenu) == "function" then
				local ok, on = pcall(Infinity_IsMenuOnStack, PANEL_NAME)
				if ok and (on == true or on == 1) then
					pcall(Infinity_PopMenu, PANEL_NAME)
					note("[gscs] 清残留面板（读档后首次按键）")
				end
			end
		end
		if key == F8 then
			local ok, err = pcall(gsCombatStats_PanelToggle)
			if not ok then print("[gscs] 面板开关出错：" .. tostring(err)) end
		elseif key == F9 then
			if gsCombatStats_ShiftDown() then
				local ok, err = pcall(gsCombatStats_Dump)
				if not ok then print("[gscs] Dump 出错：" .. tostring(err)) end
			else
				local ok, err = pcall(gsCombatStats_Export)
				if not ok then print("[gscs] 导出出错：" .. tostring(err)) end
			end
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

		-- 语言表由 override/M_GSCSZH.lua、M_GSCSEN.lua 自动加载；切语言时清缓存
		if type(EEex_Menu_AddTranslationLoadedListener) == "function" then
			EEex_Menu_AddTranslationLoadedListener(function() langCache = nil end)
		end
		local langName = langNow()
		local tables = GSCS_L10N_TABLES
		note("[gscs] 语言=" .. tostring(langName) .. " 语言表="
			.. tostring(type(tables) == "table"
				and (tables[langName] and "命中" or "缺失") or "未加载"))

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
--   * 面板：tooltip 明细 / 拦截页 / 面板内清空本场（排序、下钻、DPR、曲线已做）
--   * 进战斗自动清零的开关
--   * Part 2：判定层 + 真削都已开（NERF_ENABLED=true / DRYRUN=false）；
--     只在装了组件 2（override/gsnerf.2da）时生效，只装组件 1 = 纯统计