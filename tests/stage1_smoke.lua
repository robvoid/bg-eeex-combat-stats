-- 阶段 1 冒烟测试：用桩代替 EEex 引擎侧，验证
--   1) 队员 / 召唤物 / 未知来源的分桶与归属
--   2) 战斗边界（同场累加、超时进上一场、换图丢弃）
--   3) 落盘（gsdmg_*，按 EEex UUID 派生的 tag）与读档重载
--   4) 类型映射（含 pure / other / 组合取最低位）
--   5) 换位时数字跟 UUID 走、无 UUID 时退到 resref
-- 运行（工作区根目录）：
--   C:\tools\lua-5.2.4_Win64_bin\lua52.exe bg-eeex-combat-stats\tests\stage1_smoke.lua
--   dotnet run --project scripts\luajit-host --no-build -v q -- bg-eeex-combat-stats\tests\stage1_smoke.lua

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
local G_writes = 0                 -- 真正调进 SetGlobalInt 的次数（落盘量）
local G_reads = { ver = 0 }        -- 数一下「从 GAM 读 schema」发生了几次
function EEex_GameState_GetGlobalInt(name)
	if G_fail then error("no game") end
	if name == "gsdmg_ver" then G_reads.ver = G_reads.ver + 1 end
	return GLOBALS[name] or 0
end
function EEex_GameState_SetGlobalInt(name, value)
	G_writes = G_writes + 1
	GLOBALS[name] = value
end

local G_ticks = 1000000            -- Infinity_GetGameTicks 的单位（30 fps 下 900/s，60 fps 下 1800/s）
function Infinity_GetGameTicks() return G_ticks end

-- 帧率选项：时间轴缩放（12e）用。
-- Infinity_GetINIString 的实现在下面「语言」那段（同一个桩要同时答 Language 与 Frame Rate）。
local G_iniFps = "30"

local G_area = "AR0001"
local G_song = 0
local G_enemy = 0
local G_noArea = false            -- 模拟主菜单：拿不到可见区域
function EEex_Area_GetVisible()
	if G_noArea then return nil end
	return {
		m_resref = { get = function() return G_area end },
		m_nBattleSongCounter = G_song,
		m_nEnemyCountLast = G_enemy,
	}
end

function EEex_Sprite_GetPortraitIndex(sprite) return sprite.slot end

local G_members = 0
local G_portraits = {}
function EEex_Sprite_GetNumCharacters() return G_members end
function EEex_Sprite_GetInPortrait(i) return G_portraits[i] end
function EEex_Sprite_GetCharacterIndex(sprite) return sprite.cidx or sprite.slot end
function EEex_Sprite_GetName(sprite) return sprite.name or "?" end
function EEex_ToHex(n, width)
	-- 真 EEex_ToHex 输出不带 0x 前缀；本机 %X 只有 32 位，大地址要拆两半
	if n >= 0x100000000 then
		return string.format("%X%08X", math.floor(n / 0x100000000), n % 0x100000000)
	end
	return string.format("%X", n)
end

local G_objects = {}
function EEex_GameObject_Get(id) return G_objects[id] end
function EEex_GameObject_IsSprite(obj, allowDead) return obj ~= nil and obj.isSprite ~= false end

local origCalls = { start = 0, done = 0 }
EEex_Sprite_Hook_OnDamageEffectStartingCalculations = function() origCalls.start = origCalls.start + 1 end
EEex_Sprite_Hook_OnDamageEffectDone = function() origCalls.done = origCalls.done + 1 end
EEex_Sprite_Hook_OnLoadConcentrationCheckMode = function() end

local listeners = {}
EEex_Menu_AddAfterMainFileLoadedListener = function(fn) listeners.ui = fn end

local G_menusLoaded = {}
function EEex_Menu_LoadFile(resref)
	G_menusLoaded[#G_menusLoaded + 1] = resref
	return true
end
local G_panelStack = {}
function Infinity_PushMenu(name) G_panelStack[name] = true return true end
function Infinity_PopMenu(name) G_panelStack[name] = nil return true end
function Infinity_IsMenuOnStack(name) return G_panelStack[name] == true end

-- WORLD_ACTIONBAR 的 onClose 链（验证「HUD 收起 → 面板跟着收」）
local G_actionbarClosed = 0
local G_actionbarMenu = { reference_onClose = {} }
G_actionbarMenu.reference_onClose.fn = function() G_actionbarClosed = G_actionbarClosed + 1 end
function EEex_Menu_Find(name)
	if name == "WORLD_ACTIONBAR" then return G_actionbarMenu end
	return nil
end
function EEex_Menu_GetItemFunction(ref) return ref.fn end
function EEex_Menu_SetItemFunction(ref, fn) ref.fn = fn end

-- DPS 曲线的 template 注入桩
local G_injected = {}
local G_barCalls = 0
function EEex_Menu_InjectTemplateInstance(menu, tpl, id, x, y, w, h)
	G_injected[#G_injected + 1] = { menu = menu, tpl = tpl, id = id, x = x, y = y, w = w, h = h }
	return { id = id }
end
function EEex_Menu_SetTemplateArea() G_barCalls = G_barCalls + 1 end

-- 字体探针用到的测宽 API（返回值形状与真 EEex 一致）
function EEex_Menu_GetTextWidthHeight(s, font, pt)
	return #tostring(s) * 10, (pt or 10) + 4
end
EEex_Key_AddPressedListener = function(fn) listeners.key = fn end
local G_shift = false   -- Shift 键状态（F9 = 导出事件 / Shift+F9 = 文本快照）
function EEex_Key_IsDown(key) return G_shift == true end
EEex_GameState_AddDestroyedListener = function(fn) listeners.destroyed = fn end
EEex_GameState_AddInitializedListener = function(fn) listeners.initialized = fn end

-- 治疗钩子用到的底层 API：桩只验证「先探死区、再装入口、再装出口」
local jitPatches = {}
local protCalls = { off = 0, on = 0 }
function EEex_JITNear(assemblyT) return 0x10000000 end
function EEex_JITAt(addr, assemblyT) jitPatches[#jitPatches + 1] = addr end
function EEex_HookAfterRestoreWithLabels(addr, restoreDelay, restoreSize, returnDelay, labelPairs, assemblyT)
	jitPatches[#jitPatches + 1] = addr
end
function EEex_DisableCodeProtection() protCalls.off = protCalls.off + 1 end
function EEex_EnableCodeProtection() protCalls.on = protCalls.on + 1 end
function EEex_GenLuaCall(name, meta) return {} end
function EEex_FlattenTable(t) return t end
EEex_HookIntegrityWatchdogRegister = { RAX = 0, RCX = 1, RDX = 2, R8 = 3, R9 = 4, R10 = 5, R11 = 6 }

-- 版本指纹：2.7 的两个伤害钩子 label
function EEex_Label(name)
	if name == "Hook-CGameEffectDamage::ApplyEffect()-StartingCalculations" then
		return 0x1401AD24A
	elseif name == "Hook-CGameEffectDamage::ApplyEffect()-OnDone" then
		return 0x1401AD391
	end
	return 0
end

local HEAL_MEM = {}
local function memSet(addr, bytes)
	for i, b in ipairs(bytes) do HEAL_MEM[addr + i - 1] = b end
end
function EEex_ReadU8(addr) return HEAL_MEM[addr] or 0 end

-- 2.7.3.0 的入口 5 字节（push rbx/rbp/rsi/rdi）/ 出口 10 字节 / 死区 16 字节 0xCC
memSet(0x1401B50E0, { 0x40, 0x53, 0x55, 0x56, 0x57 })
memSet(0x1401B54C4, { 0xC7, 0x85, 0x14, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 })
memSet(0x140020C30, { 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC,
	0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC })

SDL_Keycode = { SDLK_F9 = 0x40000042, SDLK_F10 = 0x40000043 }

-- 语言：默认简体中文；翻译文件重载监听用来清 M_GSCS 的缓存
local G_lang = "zh_CN"
function Infinity_GetINIString(section, key, default)
	if section == "Language" and key == "Text" then return G_lang end
	if section == "Program Options" and key == "Maximum Frame Rate" then return G_iniFps end
	return default
end
local G_translationListeners = {}
function EEex_Menu_AddTranslationLoadedListener(fn)
	G_translationListeners[#G_translationListeners + 1] = fn
end

------------------------------------------------------------
-- 载入被测脚本并触发 UI 载入回调
------------------------------------------------------------
dofile(MOD_LUA)
dofile("bg-eeex-combat-stats/gsCombatStats/lua/M_GSCSZH.lua")
dofile("bg-eeex-combat-stats/gsCombatStats/lua/M_GSCSEN.lua")
gsCombatStats.HEAL_HOOK = true   -- 测试里自动装一次，覆盖安装路径
gsCombatStats.HEAL_EXIT_HOOK = true
gsCombatStats.HEAL_HOOK_EXPERIMENTAL = true
gsCombatStats.LOG_FILE = false   -- 桩测不要往工作区写 gsCombatStats.log

assert(listeners.ui, "应注册 UI 载入回调")
listeners.ui()

local gs = gsCombatStats
-- 现有战斗边界用例默认关闭「干扰场过滤」与「引擎静默窗口」（两者各在 12b / 12d 专段单独打开），
-- 否则 5 s / 30 s 这类早切会改掉老用例里「长空档仍算一场」的前提。
gs.BATTLE_MIN_SEC, gs.BATTLE_MIN_DEALT = 0, 0
gs.BATTLE_QUIET = 0
-- 削弱层 0.23.1 起默认开启；桩测要的是原始伤害数字，这里关掉（它有自己的 stage2）
gs.NERF_ENABLED = false
-- 时间轴：老用例的 tick 数都按「1 秒 = 1000 tick」写的，这里把比例钉死；
-- 比例本身的用例（帧率 60 → 1800、校准只诊断）在 12e 单独把 TICK_SCALE 放回 0 再测。
gs.TICK_SCALE = 1000
gsCombatStats_SetTickScale(1000, "桩测固定 1000")
assert(gs.installed == true, "钩子未安装")
assert(gs.gateActive == true, "闸门未打开")
assert(gs.gameVersion == "2.7", "伤害钩子路径也应识别版本指纹，实际 " .. tostring(gs.gameVersion))
assert(G_menusLoaded[1] == "gscsui", "应在 UI 载入后注册 gscsui.menu")
assert(gs.SCHEMA == 4, "schema 应为 4（UUID 记账 + 历史最高 DPR）")
assert(gs.healHookActive == true, "治疗钩子未安装（签名应匹配 2.7）")
assert(gs.healVersion == "2.7", "版本指纹应识别为 2.7，实际 " .. tostring(gs.healVersion))
assert(#jitPatches == 3, "应 patch 死区 + 入口 + 出口三处（测试里打开了出口开关）：" .. tostring(#jitPatches))
assert(jitPatches[1] == 0x140020C30, "应先试写死区（0x140020C30）")
assert(jitPatches[2] == 0x1401B50E0, "再 patch 入口（0x1401B50E0）")
assert(jitPatches[3] == 0x1401B54C4, "再 patch 出口（0x1401B54C4）")
assert(protCalls.off == 3 and protCalls.on == 3,
	"每次 patch 都要成对关/开代码保护，实际 off=" .. protCalls.off .. " on=" .. protCalls.on)

-- 死区不干净（不是 16 个 0xCC）时必须跳过探针，不能盲写别人的代码
local beforeReinstall = #jitPatches
HEAL_MEM[0x140020C30] = 0x90
gs.healHookActive = false
gs.installHealHook()
assert(#jitPatches == beforeReinstall + 2,
	"死区不干净时应跳过探针、只装入口+出口，实际新增 " .. tostring(#jitPatches - beforeReinstall))
gs.healHookActive = true

gs.HEAL_ACCOUNT = true   -- 测试里直接调 Lua 回调，打开入账
gs.DEBUG_HEAL = false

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

-- 队员的 m_resref 在游戏里恒为 CHARBASE，这里也照真机给同一份 resref，
-- 身份只靠 uuid：hero0=0x11 → tag u11，heroT=0x13 → tag u13
local G_nextObjId = 1000
local function newObjId()
	G_nextObjId = G_nextObjId + 1
	return G_nextObjId
end

local function makeSprite(slot, hp, resref, uuid)
	local s = {
		slot = slot,
		name = resref,
		cidx = slot,
		m_id = newObjId(),
		m_resref = makeRes(resref or "CHARBASE"),
		m_baseStats = { m_hitPoints = hp },
	}
	if uuid then s.getUUID = function() return uuid end end
	return s
end

local function makePortrait(slot, resref, name, uuid)
	local s = {
		slot = slot,
		cidx = slot,
		name = name,
		m_id = newObjId(),
		m_resref = makeRes(resref),
	}
	if uuid then s.getUUID = function() return uuid end end
	return s
end

local function makeSummon(ownerId, hp, resref, uuid)
	local s = {
		slot = -1,
		isSprite = true,
		name = resref,
		m_id = newObjId(),
		m_resref = makeRes(resref or "pet"),
		m_baseStats = { m_hitPoints = hp },
		m_lSummonedBy = { m_Instance = ownerId },
	}
	if uuid then s.getUUID = function() return uuid end end
	return s
end

local function hit(effect, src, dst, hpAfter, amountAfter)
	EEex_Sprite_Hook_OnDamageEffectStartingCalculations(effect, src, dst)
	dst.m_baseStats.m_hitPoints = hpAfter
	if amountAfter then effect.m_effectAmount = amountAfter end
	EEex_Sprite_Hook_OnDamageEffectDone(effect, src, dst)
end

-- 治疗只看 effect 的来源 id（钩子拿不到 sourceSprite），所以这里也给 effect 建桩
local function makeHealEffect(srcId, amt, res, srcType)
	return {
		m_sourceId = srcId,
		m_sourceType = srcType or 1,
		m_effectAmount = amt or 0,
		m_sourceRes = makeRes(res or "SPPR101"),
	}
end

local function heal(srcId, dst, hpBefore, hpAfter, amt)
	dst.m_baseStats.m_hitPoints = hpBefore
	gsCombatStats_HealStart(makeHealEffect(srcId, amt), dst)
	dst.m_baseStats.m_hitPoints = hpAfter
	gsCombatStats_HealDone(dst)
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
-- 1) 队员 0（tag=u11）打敌人：fire 30
------------------------------------------------------------
local enemy1 = makeSprite(-1, 100, "enemy")
local hero0 = makeSprite(0, 100, "CHARBASE", 0x11)
hit(makeEffect({ flags = 8 * 65536, amt = 30 }), hero0, enemy1, 70)

local function S() return gsCombatStats_GetStats() end
expect("u11 fire=30", S().acc["u11"][IDX.fire] == 30, tostring(S().acc["u11"][IDX.fire]))
expect("本场 fire=30", S().cur["u11"][IDX.fire] == 30, tostring(S().cur["u11"][IDX.fire]))
expect("战斗已开始", S().battle.active == true)
expect("战斗事件数 1", S().battle.events == 1, tostring(S().battle.events))
expect("u11 无承伤", S().accTaken["u11"][1] == 0 and S().accTaken["u11"][2] == 0)

------------------------------------------------------------
-- 2) u11 的召唤物打敌人：magic 12（按主人 tag 记）
------------------------------------------------------------
G_ticks = 1000300
local owner0 = makeSprite(0, 100, "CHARBASE", 0x11)
owner0.isSprite = true
G_objects[77] = owner0
local pet = makeSummon(77, 50, "pet", 0x9001)
local enemy2 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 64 * 65536, amt = 12 }), pet, enemy2, 88)

expect("召唤物 magic=12", S().accSummon[IDX.magic] == 12, tostring(S().accSummon[IDX.magic]))
expect("召唤物归属 u11", S().accSummonBy["u11"][IDX.magic] == 12, tostring(S().accSummonBy["u11"][IDX.magic]))
expect("u11 magic 未变", S().acc["u11"][IDX.magic] == 0, tostring(S().acc["u11"][IDX.magic]))

------------------------------------------------------------
-- 3) 敌人打队员 2（tag=u12）：只续战斗，不入队员输出
------------------------------------------------------------
G_ticks = 1000700
local hero2 = makeSprite(2, 80, "CHARBASE", 0x12)
local enemy3 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 0, amt = 5 }), enemy3, hero2, 75)

expect("u12 无输出", (S().acc["u12"][IDX.crushing] or 0) == 0, tostring(S().acc["u12"][IDX.crushing]))
expect("战斗事件数 3", S().battle.events == 3, tostring(S().battle.events))
expect("u12 承伤 phys=5", S().accTaken["u12"][1] == 5, tostring(S().accTaken["u12"][1]))
expect("u12 承伤 magic=0", S().accTaken["u12"][2] == 0, tostring(S().accTaken["u12"][2]))

------------------------------------------------------------
-- 3b) 召唤物承伤：主人是队员才算，不分类型、单个数
------------------------------------------------------------
G_ticks = 1001200
local enemyPet = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 0, amt = 7 }), enemyPet, pet, 43)           -- 物理 7
hit(makeEffect({ flags = 8 * 65536, amt = 5 }), enemyPet, pet, 38)   -- 火焰 5
expect("召唤物承伤合计 12", S().accTakenSummon["u11"] == 12, tostring(S().accTakenSummon["u11"]))
expect("召唤物承伤本场同步", S().curTakenSummon["u11"] == 12, tostring(S().curTakenSummon["u11"]))
expect("主人承伤不受影响", S().accTaken["u11"][1] == 0 and S().accTaken["u11"][2] == 0)

G_objects[88] = enemy2   -- 敌方召唤物：主人不是队员，不计
local foePet = makeSummon(88, 40, "foepet")
hit(makeEffect({ flags = 0, amt = 9 }), enemyPet, foePet, 31)
expect("敌方召唤物承伤不计", S().accTakenSummon["u11"] == 12, tostring(S().accTakenSummon["u11"]))

------------------------------------------------------------
-- 4) 无伤害超过 90 s，且引擎没有「还在打」信号：本场进上一场，再开新场
------------------------------------------------------------
G_ticks = 1100000  -- 距上次事件约 99 s > 90 s
local enemy4 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 11 }), hero0, enemy4, 89)

expect("累计累加 41", S().acc["u11"][IDX.fire] == 41, tostring(S().acc["u11"][IDX.fire]))
expect("上一场 fire=30", S().last["u11"][IDX.fire] == 30, tostring(S().last["u11"][IDX.fire]))
expect("本场重新计数 11", S().cur["u11"][IDX.fire] == 11, tostring(S().cur["u11"][IDX.fire]))
expect("战斗计数 >= 2", gs.counters.battles >= 2, tostring(gs.counters.battles))

------------------------------------------------------------
-- 5) 换图：丢弃本场（不污染上一场）
------------------------------------------------------------
G_ticks = 1101000
G_area = "AR0002"
local enemy5 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 7 }), hero0, enemy5, 93)

expect("换图后上一场仍是 30", S().last["u11"][IDX.fire] == 30, tostring(S().last["u11"][IDX.fire]))
expect("换图后本场只有 7", S().cur["u11"][IDX.fire] == 7, tostring(S().cur["u11"][IDX.fire]))
expect("累计 48", S().acc["u11"][IDX.fire] == 48, tostring(S().acc["u11"][IDX.fire]))

------------------------------------------------------------
-- 6) 落盘 + 读档重载（时间倒退）
------------------------------------------------------------
G_ticks = 1130000
local enemy6 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 3 }), hero0, enemy6, 97)
expect("累计键存在", GLOBALS["gsdmg_u11_" .. IDX.fire] == 51, tostring(GLOBALS["gsdmg_u11_" .. IDX.fire]))
expect("召唤物按主人落盘", GLOBALS["gsdmg_sm_u11_" .. IDX.magic] == 12, tostring(GLOBALS["gsdmg_sm_u11_" .. IDX.magic]))
expect("召唤物合计落盘", GLOBALS["gsdmg_sum_" .. IDX.magic] == 12, tostring(GLOBALS["gsdmg_sum_" .. IDX.magic]))
expect("召唤物承伤落盘", GLOBALS["gsdmg_tksu11"] == 12, tostring(GLOBALS["gsdmg_tksu11"]))
expect("schema 落盘为 4", GLOBALS["gsdmg_ver"] == 4, tostring(GLOBALS["gsdmg_ver"]))

------------------------------------------------------------
-- 6b) 无伤害超过 90 s，但引擎战斗计数 > 0：续场，不切
------------------------------------------------------------
G_ticks = 1300000
G_song = 1
local enemy6b = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), hero0, enemy6b, 96)
expect("续场后上一场仍是 30", S().last["u11"][IDX.fire] == 30, tostring(S().last["u11"][IDX.fire]))
expect("续场后本场累加到 14", S().cur["u11"][IDX.fire] == 14, tostring(S().cur["u11"][IDX.fire]))

------------------------------------------------------------
-- 6c) 计数归零后再超时：这时才切场
------------------------------------------------------------
G_ticks = 1450000
G_song = 0
local enemy6c = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 6 }), hero0, enemy6c, 94)
expect("切场后上一场 14", S().last["u11"][IDX.fire] == 14, tostring(S().last["u11"][IDX.fire]))
expect("切场后本场 6", S().cur["u11"][IDX.fire] == 6, tostring(S().cur["u11"][IDX.fire]))
expect("累计 61", S().acc["u11"][IDX.fire] == 61, tostring(S().acc["u11"][IDX.fire]))

------------------------------------------------------------
-- 6d) 时长 = 引擎时钟跨度：走位 / 等 AI / 追 BOSS 都算，只有引擎暂停（m_gameTime 停走）不算
------------------------------------------------------------
local spanStart = S().battle.startTick
G_ticks = G_ticks + 30000                     -- 30 秒没有伤害（走位、绕圈）——低于 45 s 兜底门槛
local enemy6d = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 2 }), hero0, enemy6d, 98)
G_ticks = G_ticks + 3000                       -- 再 3 秒
hit(makeEffect({ flags = 8 * 65536, amt = 2 }), hero0, enemy6d, 98)
expect("时长按引擎时钟跨度（33 秒全算）",
	S().battle.lastTick - spanStart == 33000, tostring(S().battle.lastTick - spanStart))

GLOBALS["gsdmg_u11_" .. IDX.fire] = 999   -- 模拟“另一份存档”的累计
G_ticks = 0                              -- 时间倒退 → 读档
local enemy7 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 1 }), hero0, enemy7, 99)
expect("读档后从 GAM 重载", S().acc["u11"][IDX.fire] == 1000, tostring(S().acc["u11"][IDX.fire]))
expect("读档清空上一场", S().last["u11"] == nil, tostring(S().last["u11"]))

------------------------------------------------------------
-- 7) 类型映射：pure / other / 组合取最低位
------------------------------------------------------------
G_ticks = 10000
local e8 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 0xFFFF * 65536, amt = 4 }), hero0, e8, 96)
expect("pure=4", S().acc["u11"][IDX.pure] == 4, tostring(S().acc["u11"][IDX.pure]))

G_ticks = 20000
local e9 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 0x1000 * 65536, amt = 2 }), hero0, e9, 98)
expect("other=2", S().acc["u11"][IDX.other] == 2, tostring(S().acc["u11"][IDX.other]))

G_ticks = 30000
local e10 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = (8 + 16) * 65536, amt = 6 }), hero0, e10, 94)
expect("组合按 fire 归档", S().acc["u11"][IDX.fire] == 1006, tostring(S().acc["u11"][IDX.fire]))

G_ticks = 60000
local e11 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 5 }), hero0, e11, 95)
expect("再次落盘", GLOBALS["gsdmg_u11_" .. IDX.fire] == 1011, tostring(GLOBALS["gsdmg_u11_" .. IDX.fire]))
expect("pure 落盘", GLOBALS["gsdmg_u11_" .. IDX.pure] == 4, tostring(GLOBALS["gsdmg_u11_" .. IDX.pure]))

------------------------------------------------------------
-- 7b) 承伤：只分物理 / 非物理，且只记队员为目标
------------------------------------------------------------
G_ticks = 70000
local heroT = makeSprite(4, 100, "CHARBASE", 0x13)
local foe = makeSprite(-1, 100, "enemy")

hit(makeEffect({ flags = 0, amt = 7 }), foe, heroT, 93)                  -- crushing → 物理
hit(makeEffect({ flags = 256 * 65536, amt = 5 }), foe, heroT, 88)        -- slashing → 物理
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), foe, heroT, 84)          -- fire → 非物理
hit(makeEffect({ flags = 0xFFFF * 65536, amt = 3 }), foe, heroT, 81)     -- pure → 非物理
hit(makeEffect({ flags = (16 + 8) * 65536, amt = 2 }), foe, heroT, 79)   -- piercing+fire 混合 → 非物理

expect("承伤 phys=12", S().accTaken["u13"][1] == 12, tostring(S().accTaken["u13"][1]))
expect("承伤 magic=9", S().accTaken["u13"][2] == 9, tostring(S().accTaken["u13"][2]))
expect("承伤本场同步", S().curTaken["u13"][1] == 12 and S().curTaken["u13"][2] == 9)

G_ticks = 80000  -- 距上次落盘 > FLUSH_INTERVAL，顺手验证 tk 键
hit(makeEffect({ flags = 8 * 65536, amt = 1 }), foe, heroT, 90)          -- 负伤害（治疗）→ 不计
expect("负伤害不计入承伤", S().accTaken["u13"][2] == 9, tostring(S().accTaken["u13"][2]))
expect("承伤落盘 phys", GLOBALS["gsdmg_tku13_1"] == 12, tostring(GLOBALS["gsdmg_tku13_1"]))
expect("承伤落盘 magic", GLOBALS["gsdmg_tku13_2"] == 9, tostring(GLOBALS["gsdmg_tku13_2"]))
expect("敌人挨打不算承伤", S().accTaken["u11"][1] == 0 and S().accTaken["u11"][2] == 0)

------------------------------------------------------------
-- 8) 会话销毁：内存清零，取数（F8/F9）或下一次事件都会从 GAM 重载
--    读到 1011 是销毁前落盘的累计：说明没有「等下一次伤害」的空窗
------------------------------------------------------------
assert(listeners.destroyed, "应注册销毁监听")
listeners.destroyed()
local afterDestroy = gsCombatStats_GetStats()
expect("销毁后取数立即补读（不等下一次伤害）",
	afterDestroy.meta.loaded == true and afterDestroy.peakTeam == (GLOBALS["gsdmg_pk"] or 0),
	tostring(afterDestroy.meta.loaded) .. " pk=" .. tostring(afterDestroy.peakTeam))

G_ticks = 85000
local e12 = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 2 }), hero0, e12, 98)
expect("重载后 1013", S().acc["u11"][IDX.fire] == 1013, tostring(S().acc["u11"][IDX.fire]))

------------------------------------------------------------
-- 8b) 换位：u11 与 u13 交换头像位，数字必须跟着 uuid 走
------------------------------------------------------------
local swapHero0 = makeSprite(1, 100, "CHARBASE", 0x11)
local swapHeroT = makeSprite(0, 100, "CHARBASE", 0x13)
G_portraits = { [0] = swapHeroT, [1] = swapHero0 }
G_members = 2

G_ticks = 86000
local enemySwap = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 10 }), swapHero0, enemySwap, 90)
expect("换位后 u11 继续累加", S().acc["u11"][IDX.fire] == 1023, tostring(S().acc["u11"][IDX.fire]))
expect("换位后 u13 未被计入输出", S().acc["u13"][IDX.fire] == 0, tostring(S().acc["u13"][IDX.fire]))

------------------------------------------------------------
-- 8c) 没有 UUID 时退回 resref；同 resref 克隆加 _<slot> 后缀，不并成一行
------------------------------------------------------------
local twin0 = makeSprite(0, 100, "twin")
local twin1 = makeSprite(1, 100, "twin")
G_portraits = { [0] = twin0, [1] = twin1 }
G_members = 2

G_ticks = 87000
local enemyTwin = makeSprite(-1, 100, "enemy")
hit(makeEffect({ flags = 8 * 65536, amt = 3 }), twin1, enemyTwin, 97)
expect("克隆后者按 twin_1 记账", S().acc["twin_1"][IDX.fire] == 3, tostring(S().acc["twin_1"][IDX.fire]))
expect("克隆前者仍为 0", S().acc["twin"][IDX.fire] == 0, tostring(S().acc["twin"][IDX.fire]))
expect("克隆警告已打印", has("两个队员的 resref 相同"))

------------------------------------------------------------
-- 9) 治疗：提供者两桶 + 被治疗
------------------------------------------------------------
G_ticks = 88000
local healTarget = makeSprite(3, 100, "CHARBASE", 0x15)
G_objects[555] = hero0                      -- 提供者 = u11
G_objects[556] = foe                        -- 敌人（非队员、非召唤物）
G_objects[557] = hero2                      -- 另一个队员提供者

heal(555, heroT, 40, 60, 20)                -- u11 治队员 u13：+20 → 给队伍
expect("治疗 给队伍 20", S().accHeal["u11"][1] == 20, tostring(S().accHeal["u11"][1]))
expect("被治疗 u13 20", S().accHealRecv["u13"] == 20, tostring(S().accHealRecv["u13"]))

heal(555, pet, 30, 40, 10)                  -- u11 治召唤物：+10 → 其他
expect("治疗 其他 10", S().accHeal["u11"][2] == 10, tostring(S().accHeal["u11"][2]))
expect("召唤物被治疗不计入队员", S().accHealRecv["u11"] == 0, tostring(S().accHealRecv["u11"]))

heal(556, hero2, 45, 50, 5)                 -- 敌人治队员：不记提供者，只记被治疗
expect("敌人治疗不记提供者", S().accHeal["u11"][1] == 20 and S().accHeal["u11"][2] == 10)
expect("队员 u12 被治疗 5", S().accHealRecv["u12"] == 5, tostring(S().accHealRecv["u12"]))

heal(557, healTarget, 100, 100, 30)         -- 满血再治疗：有效治疗为 0
expect("过量治疗不计", (S().accHeal["u12"] or { 0, 0 })[1] == 0)

heal(555, heroT, 60, 70, 20)                -- 再治 +10（定义值 20，有效只有 10）
expect("有效治疗只算 HP 实涨", S().accHeal["u11"][1] == 30, tostring(S().accHeal["u11"][1]))

G_ticks = 100000                               -- 触发落盘
heal(555, heroT, 70, 75, 20)
expect("治疗落盘 给队伍", GLOBALS["gsdmg_hlu11_1"] == 35, tostring(GLOBALS["gsdmg_hlu11_1"]))
expect("治疗落盘 其他", GLOBALS["gsdmg_hlu11_2"] == 10, tostring(GLOBALS["gsdmg_hlu11_2"]))
expect("被治疗落盘", GLOBALS["gsdmg_hlru13"] == 35, tostring(GLOBALS["gsdmg_hlru13"]))

-- 无来源的再生类自愈（srcId=-1）：两个桶都不记，只计 self
local recvBefore = S().accHealRecv["u12"] or 0
heal(-1, hero2, 50, 60, 1)
expect("无来源治疗不计被治疗", (S().accHealRecv["u12"] or 0) == recvBefore, tostring(S().accHealRecv["u12"]))
expect("无来源治疗单独计数", gs.healCounters.self == 1, tostring(gs.healCounters.self))
expect("无来源治疗不计提供", S().accHeal["u11"][2] == 10, tostring(S().accHeal["u11"][2]))

-- 配对校验：入口的目标和出口的目标不是同一个精灵时丢弃，不污染账目
local eventsBefore = gs.healCounters.events
gsCombatStats_HealStart(makeHealEffect(555, 10), heroT)
gsCombatStats_HealDone(hero2)
expect("配对不一致会计数", gs.healCounters.mismatch == 1, tostring(gs.healCounters.mismatch))
expect("配对不一致不产生事件", gs.healCounters.events == eventsBefore, tostring(gs.healCounters.events))
expect("配对不一致不记账", S().accHeal["u11"][1] == 35, tostring(S().accHeal["u11"][1]))

-- 超过上限的瞬时 HP 要夹住：痊愈术按「上限 100%」加，128 + 145 = 273，实际只该算 17
local clampTarget = makeSprite(0, 128, "CHARBASE", 0x31)
clampTarget.m_derivedStats = { m_nMaxHitPoints = 145 }
G_objects[558] = hero2                       -- 提供者 u12，避免动 u11 的数字
heal(558, clampTarget, 128, 273, 100)
expect("超过上限按上限夹住", S().accHeal["u12"][1] == 17, tostring(S().accHeal["u12"][1]))
expect("被治疗也按上限夹", S().accHealRecv["u31"] == 17, tostring(S().accHealRecv["u31"]))

------------------------------------------------------------
-- 10) F9 快照
------------------------------------------------------------
output = {}
G_portraits = {
	[0] = makePortrait(0, "CHARBASE", "贾希拉", 0x11),
	[1] = makePortrait(1, "CHARBASE", "明斯克", 0x13),
	[4] = makePortrait(4, "CHARBASE", "老队友", 0x14),
}
G_members = 3
G_shift = true
listeners.key(0x40000042)   -- Shift+F9 = 汇总快照（F9 本身改成事件导出，见 18 段）
G_shift = false
expect("快照标题", has("累计（存档"))
expect("快照含会话行", has("本次会话"))
expect("快照含 pure", has("pure=4"))
expect("快照含召唤物", has("召唤物合计"))
expect("快照含队伍人数", has("队伍身份 人数=3"))
expect("快照含第一人 tag 与名字", has("pidx=0 tag=u11 name=[贾希拉]"))
expect("快照含第二人", has("pidx=1 tag=u13"))
expect("快照不再打 cidx/resref/uuid", not has("uuid=") and not has("resref=[CHARBASE]"))
expect("快照含累计行", has("slot0 tag=u11: fire=1023"))
expect("快照含承伤标题", has("承伤（phys=物理"))
expect("快照含承伤数值", has("slot1 tag=u13: phys=12 magic=9"))
expect("快照含召唤物承伤", has("slot0 tag=u11: phys=0 magic=0 | 召唤物承伤=12 | 治疗 队伍=35 其他=10 受到=0"))
expect("快照含治疗提供", has("| 治疗 队伍=35 其他=10 受到=0"))
expect("快照含被治疗", has("slot1 tag=u13: phys=12 magic=9 | 召唤物承伤=0 | 治疗 队伍=0 其他=0 受到=35"))
expect("快照含会话治疗数", has("heal="))

------------------------------------------------------------
-- 10b) 面板（初版）：行数据 / 视图切换 / 开关
------------------------------------------------------------
local st = S()
-- 面板的「输出」是「队员 + 记在他名下的召唤物」——存储上两者分开（gsdmg_sm_*），
-- 显示时才相加；这里按合并口径算期望值，顺带锁住「召唤物归主人」这条。
local sumAcc, sumSelf = 0, 0
for t = 1, 15 do
	sumSelf = sumSelf + (st.acc["u11"][t] or 0)
	sumAcc = sumAcc + (st.acc["u11"][t] or 0) + (st.accSummonBy["u11"][t] or 0)
end
expect("面板：0 号位有行", gsCombatStats_PanelHas(0) == true)
expect("面板：5 号位空", gsCombatStats_PanelHas(5) == false)
expect("面板：名字", gsCombatStats_PanelName(0) == "贾希拉", tostring(gsCombatStats_PanelName(0)))
expect("面板：输出=本人+召唤物（累计）", gsCombatStats_PanelOut(0) == tostring(sumAcc),
	tostring(gsCombatStats_PanelOut(0)) .. " vs " .. tostring(sumAcc))
expect("面板：召唤物确实并进主人", sumAcc == sumSelf + 12, tostring(sumAcc - sumSelf))
expect("面板：承伤", gsCombatStats_PanelTaken(1) == "12 / 9 / 0", tostring(gsCombatStats_PanelTaken(1)))
expect("面板：召唤物承伤", gsCombatStats_PanelTaken(0) == "0 / 0 / 12", tostring(gsCombatStats_PanelTaken(0)))
expect("面板：治疗", gsCombatStats_PanelHeal(0) == "35 / 10 / 0", tostring(gsCombatStats_PanelHeal(0)))
expect("面板：被治疗", gsCombatStats_PanelHeal(1) == "0 / 0 / 35", tostring(gsCombatStats_PanelHeal(1)))
expect("面板：累计标题", gsCombatStats_PanelTitle():find("累计") ~= nil, tostring(gsCombatStats_PanelTitle()))
expect("面板：累计列头不带平均", gsCombatStats_PanelColOut() == "输出", tostring(gsCombatStats_PanelColOut()))

gsCombatStats_SetView("cur")
expect("面板：本场标题", gsCombatStats_PanelTitle():find("本场") ~= nil, tostring(gsCombatStats_PanelTitle()))
expect("面板：本场列头带平均", gsCombatStats_PanelColOut() == "输出 / 均DPR", tostring(gsCombatStats_PanelColOut()))
local sumCur = 0
for t = 1, 15 do
	sumCur = sumCur + (st.cur["u11"][t] or 0) + ((st.curSummonBy["u11"] or {})[t] or 0)
end
local curDur = math.max(1, (st.battle.lastTick - st.battle.startTick) / gs.TICKS_PER_SEC)
local curExp = tostring(sumCur)
if sumCur ~= 0 then curExp = curExp .. " / " .. gsCombatStats_Num(sumCur / math.max(1, curDur / 6)) end
expect("面板：本场输出 / 均DPR（含召唤物）", gsCombatStats_PanelOut(0) == curExp,
	tostring(gsCombatStats_PanelOut(0)) .. " vs " .. curExp)

gsCombatStats_SetView("last")
expect("面板：上一场列头带平均", gsCombatStats_PanelColOut() == "输出 / 均DPR", tostring(gsCombatStats_PanelColOut()))
local sumLast = 0
for t = 1, 15 do
	sumLast = sumLast + ((st.last["u11"] or {})[t] or 0) + ((st.lastSummonBy["u11"] or {})[t] or 0)
end
local lastExp = ""
if (st.lastDuration or 0) > 0 then
	lastExp = tostring(sumLast)
	if sumLast ~= 0 then lastExp = lastExp .. " / " .. gsCombatStats_Num(sumLast / math.max(1, st.lastDuration / 6)) end
end
expect("面板：上一场输出 / 均DPR", gsCombatStats_PanelOut(0) == lastExp,
	tostring(gsCombatStats_PanelOut(0)) .. " vs " .. lastExp)
gsCombatStats_SetView("acc")

------------------------------------------------------------
-- 10c) 排序 / 类型下钻 / DPS 秒桶
------------------------------------------------------------
local u11sec = S().sec["u11"]
local secCount = 0
if u11sec then for _ in pairs(u11sec) do secCount = secCount + 1 end end
expect("DPS：u11 有秒桶", secCount > 0, tostring(secCount))
gsCombatStats_SetView("cur")
expect("DPR：本场标题带峰值/平均", gsCombatStats_PanelTitle():find("最高 DPR") ~= nil,
	tostring(gsCombatStats_PanelTitle()))
gsCombatStats_SetView("acc")

gsCombatStats_SetSort("taken")
expect("排序：按承伤，第一行是 u13", gsCombatStats_PanelTaken(0) == "12 / 9 / 0",
	tostring(gsCombatStats_PanelTaken(0)))
gsCombatStats_SetSort("out")
expect("排序：按输出，第一行是贾希拉", gsCombatStats_PanelName(0) == "贾希拉",
	tostring(gsCombatStats_PanelName(0)))

gsCombatStats_SetView("type")
expect("类型：列头改成类型", gsCombatStats_PanelColMember() == "类型")
expect("类型：输出列头是数值（不带平均）", gsCombatStats_PanelColOut() == "数值", tostring(gsCombatStats_PanelColOut()))
expect("类型：旧承伤/治疗列头隐藏", gsCombatStats_PanelColTaken() == ""
	and gsCombatStats_PanelColHeal() == "",
	tostring(gsCombatStats_PanelColTaken()) .. "|" .. tostring(gsCombatStats_PanelColHeal()))
expect("类型：明细两组表头是类型/数值", gsCombatStats_TypeHead(0) == "类型"
	and gsCombatStats_TypeHead(1) == "数值" and gsCombatStats_TypeVis() == true
	and gsCombatStats_NotTypeVis() == false,
	tostring(gsCombatStats_TypeHead(0)) .. "|" .. tostring(gsCombatStats_TypeHead(1)))
expect("类型：第一行是火", gsCombatStats_PanelName(0) == gsCombatStats_T("type.fire"),
	tostring(gsCombatStats_PanelName(0)))
expect("类型：承伤/治疗列留空", gsCombatStats_PanelTaken(0) == "" and gsCombatStats_PanelHeal(0) == "")
expect("类型：标题带聚焦者", gsCombatStats_PanelTitle():find("贾希拉") ~= nil,
	tostring(gsCombatStats_PanelTitle()))

-- 召唤物整体算一类「召唤」，与穿刺/挥砍同级：类型视图里单独一行，
-- 不把它打出的具体类型（这里是 magic）摊进本人的同名行。
-- 召唤物的 12 点在历史累计里，所以这里用「累计 → 类型」来看。
local function typeOut(name)
	for i = 0, 5 do
		if gsCombatStats_PanelName(i) == name then return gsCombatStats_PanelOut(i) end
	end
	return nil
end
gsCombatStats_SetView("acc")
gsCombatStats_SetView("type")
expect("类型：召唤物单列「召唤」", typeOut(gsCombatStats_T("type.summon")) == "12",
	tostring(typeOut(gsCombatStats_T("type.summon"))))
-- magic 是正常类型（bit 64）。这里本人一战没打过魔法，那 12 点是召唤物打的，
-- 所以「魔法」行不该出现、12 只该在「召唤」行；本人若真打了魔法，这一行照常出现。
expect("类型：召唤物的 magic 没摊进本人「魔法」行", typeOut(gsCombatStats_T("type.magic")) == nil,
	tostring(typeOut(gsCombatStats_T("type.magic"))))
-- 明细页底部换人：▶ 到下一个人，◀ 再换回来
local t0 = gsCombatStats_PanelTitle()
gsCombatStats_TypeNext()
local t1 = gsCombatStats_PanelTitle()
gsCombatStats_TypePrev()
local t2 = gsCombatStats_PanelTitle()
expect("类型：底部 ▶ 换到下一个人", t1 ~= t0, t0 .. " | " .. t1)
expect("类型：底部 ◀ 换回原人", t2 == t0, t0 .. " | " .. t2)
gsCombatStats_HeaderClick("heal")
expect("类型：旧列头点击不再换人", gsCombatStats_PanelTitle() == t0,
	t0 .. " | " .. tostring(gsCombatStats_PanelTitle()))
gsCombatStats_SetView("acc")
expect("类型：退出后列头还原", gsCombatStats_PanelColMember() == "队员")
expect("类型：退出后明细列头/左右格清空", gsCombatStats_TypeHead(0) == ""
	and gsCombatStats_PanelTypeNameR(0) == "" and gsCombatStats_PanelTypeValR(0) == ""
	and gsCombatStats_TypeVis() == false and gsCombatStats_NotTypeVis() == true)

gsCombatStats_Focus(1)
expect("聚焦：点第 1 行切到类型", gsCombatStats_PanelColMember() == "类型")
gsCombatStats_SetView("acc")

------------------------------------------------------------
-- 10d) 曲线 = 6 色叠画（原「分人」已并入），不再注入 template 柱子
------------------------------------------------------------
gsCombatStats_SetView("cur")
gsCombatStats_SetView("graph")
expect("曲线：标题含曲线", gsCombatStats_PanelTitle():find("曲线") ~= nil,
	tostring(gsCombatStats_PanelTitle()))
expect("曲线：不再注入柱子", #G_injected == 0, tostring(#G_injected))
expect("曲线：行数据清空", gsCombatStats_PanelHas(0) == false and gsCombatStats_PanelName(0) == "")
expect("曲线：承伤/治疗列空", gsCombatStats_PanelTaken(0) == "" and gsCombatStats_PanelHeal(0) == "")

------------------------------------------------------------
-- 10e) F11 不归本 mod（buffbot 用它开面板），按了应当什么都不做
------------------------------------------------------------
local okF11 = pcall(listeners.key, 0x40000044)
expect("F11：不再绑定字体探针", okF11 == true)

-- 10e2) F10 也不再手动补装治疗钩子（热键只剩 F8 / F9）
local patchesBeforeF10 = #jitPatches
gs.healHookActive = false
local okF10 = pcall(listeners.key, 0x40000043)
expect("F10：按下不报错", okF10 == true)
expect("F10：不再补装治疗钩子", gs.healHookActive == false and #jitPatches == patchesBeforeF10,
	"active=" .. tostring(gs.healHookActive) .. " patches+" .. tostring(#jitPatches - patchesBeforeF10))
gs.healHookActive = true

gsCombatStats_SetView("acc")
expect("曲线：退出后列头还原", gsCombatStats_PanelColMember() == "队员")

gsCombatStats_PanelOpen()
expect("面板：打开后在栈上", gsCombatStats_PanelIsOpen() == true)
gsCombatStats_PanelToggle()
expect("面板：再切换应关闭", gsCombatStats_PanelIsOpen() == false)

-- 退出会话：**销毁回调里不许碰 UI**（那时界面栈可能已拆，IsMenuOnStack/PopMenu 会落到已释放对象上）。
-- 只清内存 + 置「待收」标志，残留面板留到下一次安全时机（按键）再收。
gsCombatStats_PanelOpen()
expect("退出前：面板在栈上", gsCombatStats_PanelIsOpen() == true)
local uiCalls = 0
local realIsOn, realPop = Infinity_IsMenuOnStack, Infinity_PopMenu
Infinity_IsMenuOnStack = function(n) uiCalls = uiCalls + 1 return realIsOn(n) end
Infinity_PopMenu = function(n) uiCalls = uiCalls + 1 return realPop(n) end
listeners.destroyed()
expect("退出会话：销毁回调里零 UI 调用", uiCalls == 0, tostring(uiCalls) .. " 次")
expect("退出会话：本地标志已复位", gs.panelOpen == false)
listeners.key(0x41)   -- 非 F8：读档后首次按键 → 收残留面板
expect("首次按键：残留面板被收掉", gsCombatStats_PanelIsOpen() == false)
expect("首次按键：清残留时确实调了 PopMenu", uiCalls > 0, tostring(uiCalls))
Infinity_IsMenuOnStack = realIsOn
Infinity_PopMenu = realPop

-- 就算上一局异常退出留了脏栈，新会话初始化也要清掉
G_panelStack["GSCS_Menu"] = true
listeners.initialized()
expect("新会话：清掉遗留面板", gsCombatStats_PanelIsOpen() == false)

-- HUD 的 onClose 必须能连带收起面板，且不能把原回调吃掉
gsCombatStats_PanelOpen()
local closedBefore = G_actionbarClosed
G_actionbarMenu.reference_onClose.fn()
expect("HUD 收起：面板跟着收", gsCombatStats_PanelIsOpen() == false)
expect("HUD 收起：原 onClose 仍执行", G_actionbarClosed == closedBefore + 1,
	tostring(G_actionbarClosed))

-- 重复挂一次不能套娃（原回调只应多执行一次）
gsCombatStats_HookActionbarClose()
local closedBefore2 = G_actionbarClosed
G_actionbarMenu.reference_onClose.fn()
expect("HUD onClose 不套娃", G_actionbarClosed == closedBefore2 + 1,
	tostring(G_actionbarClosed))

------------------------------------------------------------
-- 10f) DPR 口径：峰 = 最猛的一整轮（6 秒窗口和），均 = 总输出 ÷ 轮数
------------------------------------------------------------
S().meta.loaded = true
local battle = S().battle
local tickNow = Infinity_GetGameTicks()
for k in pairs(S().sec) do S().sec[k] = nil end
battle.active = true
battle.startTick = tickNow - 20000           -- 600 tick = 20 秒 = 3.33 轮
battle.lastTick = tickNow
-- 每秒 30 点：前两轮 180/轮，最后 8 秒也算…
S().sec["u11"] = { [0] = 30, [1] = 30, [2] = 30, [3] = 30, [4] = 30, [5] = 30 }
battle.maxSec = 5
gsCombatStats_SetView("cur")
local title = gsCombatStats_PanelTitle()
-- 6 个桶 × 30 = 一轮 180；总 180 ÷ 3.33 轮 ≈ 54
expect("DPR：峰是一整轮（180 而不是每秒 30）", title:find("最高 DPR 180") ~= nil, title)
expect("DPR：均是总量÷轮数", title:find("均 54") ~= nil, title)
gsCombatStats_SetView("acc")
S().meta.loaded = false

------------------------------------------------------------
-- 10g) 分人曲线：6 层 label 叠在同一坐标系，每列只有一个块字符
------------------------------------------------------------
local function blockCount(s)
	local n = 0
	for _, ch in ipairs({ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }) do
		local _, k = s:gsub(ch, "")
		n = n + k
	end
	return n
end

S().meta.loaded = true
battle.active = true
battle.startTick = tickNow - 60000
battle.lastTick = tickNow
S().sec["u11"] = { [0] = 30, [1] = 30, [2] = 30, [3] = 30, [4] = 30, [5] = 30 }
battle.maxSec = 5
gsCombatStats_SetView("cur")
expect("分人曲线：其它视图不出字", gsCombatStats_Spark(0, 0) == "")

gsCombatStats_SetView("graph")
-- 整行都挂着 Focus 回调，但这个视图的行不是队员，点了不能切走
gsCombatStats_Focus(0)
expect("分人曲线：点行不会切走", gsCombatStats_PanelColMember() == "",
	tostring(gsCombatStats_PanelColMember()))
local marks, rowsOk = 0, true
local perRow = {}
for r = 0, 15 do
	local ln = gsCombatStats_Spark(0, r)
	-- 每格都必须是 3 字节的 1em 字符（块字符或 U+2003 空白），60 格 = 180 字节
	if type(ln) ~= "string" or #ln ~= 180 then rowsOk = false end
	perRow[r] = blockCount(ln or "")
	marks = marks + perRow[r]
end
expect("分人曲线：16 行都是 60 列", rowsOk)
-- 0.20.1：空列用 U+3000（1em），不能用 ASCII 空格（中文 TTF 里只有 0.5em，
-- 每行会按空格数各自压缩 → 16 行对不齐，柱子里出现竖向黑缝）。
-- 选 U+3000 而不是 U+2003：SIMSUN 没有 U+2003，块字符字体里 U+3000 都是 1em
local halfSpace = false
for r = 0, 15 do
	if (gsCombatStats_Spark(0, r) or ""):find(" ", 1, true) then halfSpace = true end
end
expect("分人曲线：空列是 1em 宽空白，没有半角空格", not halfSpace)
-- 列值 = 这一列末尾往前 6 秒的伤害和（每秒 30 → 30/60/90/120/150/180），
-- 轴 200、127 档：最高的第 6 列 h=114 到第 1 行，最短的第 1 列只到第 13 行。
-- 柱子从基线填满 → 每行块数自上往下单调不减，最后一行 6 格、第 0 行空。
local monotone = true
for r = 1, 15 do
	if perRow[r] < perRow[r - 1] then monotone = false end
end
expect("分人曲线：从基线填满（第 0 行空、末行 6 格、逐行不减）",
	perRow[0] == 0 and perRow[15] == 6 and monotone,
	("row0=%d row15=%d marks=%d"):format(perRow[0], perRow[15], marks))
local function blank(s) return (s or ""):gsub("\227\128\128", ""):gsub(" ", "") == "" end
-- 纵轴上限不再写进标题（左边 4 个刻度就是 axisMax…0），改成「每列 N 秒 + 最高单次」
expect("分人曲线：标题带每列秒数与单次", gsCombatStats_PanelTitle():find("每列 1 秒") ~= nil
	and gsCombatStats_PanelTitle():find("单次 ") ~= nil,
	gsCombatStats_PanelTitle())
-- 坐标轴：单幅 4 格（axisMax / 2/3 / 1/3 / 0）
expect("分人曲线：纵轴顶格 = axisMax", gsCombatStats_SparkY(0) == "200",
	tostring(gsCombatStats_SparkY(0)))
expect("分人曲线：2/3 刻度", gsCombatStats_SparkY(1) == "133",
	tostring(gsCombatStats_SparkY(1)))
expect("分人曲线：1/3 刻度", gsCombatStats_SparkY(2) == "67",
	tostring(gsCombatStats_SparkY(2)))
expect("分人曲线：底格 = 0", gsCombatStats_SparkY(3) == "0",
	tostring(gsCombatStats_SparkY(3)))
-- 图例点选：只是「只看这几条」，图还是同一幅（0.18.3 起不再分上下两幅）
gsCombatStats_SparkSolo(0)
expect("曲线点选：图例变 ▶", gsCombatStats_SparkLegend(0):find("▶ ") == 1,
	tostring(gsCombatStats_SparkLegend(0)))
expect("曲线点选：仍是单幅四格刻度",
	gsCombatStats_SparkY(0) == "200" and gsCombatStats_SparkY(3) == "0"
		and gsCombatStats_SparkY(1) == "133")
expect("曲线点选：没选中的人不出字", blank(gsCombatStats_Spark(1, 1)),
	tostring(#gsCombatStats_Spark(1, 1)))
gsCombatStats_SparkSolo(1)
expect("曲线点选：两人也画在同一幅",
	gsCombatStats_SparkY(0) == "200" and not blank(gsCombatStats_Spark(0, 1)))
gsCombatStats_SparkSolo(0)
gsCombatStats_SparkSolo(1)
expect("曲线点选：再点恢复全部",
	gsCombatStats_SparkLegend(0):find("■ ") == 1 and gsCombatStats_SparkY(0) == "200",
	tostring(gsCombatStats_SparkLegend(0)))
-- 横轴刻度不靠静态 x，而是用 1em 空白顶到对应的列（lastCol=5 → 中间 1 个、右端 4 个）
local x1, x2 = gsCombatStats_SparkX(1), gsCombatStats_SparkX(2)
expect("分人曲线：横轴从 0s 起", gsCombatStats_SparkX(0) == "0s")
expect("分人曲线：横轴刻度用 1em 空白对齐到列上",
	x1:sub(1, 3) == "\227\128\128" and x1:find("%d+s$") ~= nil
		and x2:sub(1, 12) == string.rep("\227\128\128", 4) and x2:find("%d+s$") ~= nil,
	x1 .. " | " .. x2)
expect("分人曲线：图例有名字", gsCombatStats_SparkLegend(0):find("■") ~= nil,
	tostring(gsCombatStats_SparkLegend(0)))
-- 颜色跟着人（tag）走：改排序不能把颜色换到别人头上
local legBefore = gsCombatStats_SparkLegend(0)
gsCombatStats_SetSort("name")
gsCombatStats_SetSort("out")
local legAfter = gsCombatStats_SparkLegend(0)
expect("分人曲线：排序后颜色仍跟人", legBefore == legAfter and legBefore ~= "",
	legBefore .. " | " .. legAfter)

-- 10g2) 叠放次序：一列按柱高从高到低叠，最矮的压在最上面
--       （柱子从基线填满，最高的那根会占住整列，谁后画谁看得到）
S().sec["u13"] = { [0] = 3, [1] = 3, [2] = 3, [3] = 3, [4] = 3, [5] = 3 }
-- 曲线缓存按「真实时间 500ms / 数据变化」失效；这里直接改 sec 表，显式作废一次
gsCombatStats_SparkInvalidate()
battle.lastTick = G_ticks
local function colorOfName(name)
	for c = 0, 5 do
		if gsCombatStats_SparkLegend(c):find(name, 1, true) then return c end
	end
end
-- 取某一行第 c 格（块字符 3 字节、空格 1 字节，不能按字节下标切）
local function cellAt(line, c)
	local i, n = 1, 0
	while i <= #line do
		local b = line:byte(i)
		local len = (b and b >= 0xE0) and 3 or 1
		if n == c then return line:sub(i, i + len - 1) end
		n = n + 1
		i = i + len
	end
	return nil
end
local cTall, cShort = colorOfName("贾希拉"), colorOfName("明斯克")
expect("叠放：两人各有一色", cTall ~= nil and cShort ~= nil,
	tostring(cTall) .. "/" .. tostring(cShort))
-- 第 5 列：u11 的 6 秒窗口和 180（h=114，露到第 1 行），u13 只有 18（h=11，到第 14 行）
expect("叠放：矮的压住基线，高的那根第 15 行让位",
	cellAt(gsCombatStats_Spark(cTall, 15), 5) == "\227\128\128"
		and cellAt(gsCombatStats_Spark(cShort, 15), 5) == "█",
	tostring(cellAt(gsCombatStats_Spark(cTall, 15), 5)) .. "|" ..
		tostring(cellAt(gsCombatStats_Spark(cShort, 15), 5)))
expect("叠放：矮的柱顶那格画整块，不留黑缝",
	cellAt(gsCombatStats_Spark(cShort, 14), 5) == "█",
	tostring(cellAt(gsCombatStats_Spark(cShort, 14), 5)))
-- 分数块只能出现在某列的柱顶：矮的柱顶（h=11，离第 14 行格顶还差 4 档）以前画成 ▄，
-- 那一格其实被 180 那根整格填满，上半格被抠成黑缝 → 高的柱子看着悬空、底下像空的
local floorBad = false
for c = 0, 5 do
	local ln = gsCombatStats_Spark(c, 15)
	for _, ch in ipairs({ "▁", "▂", "▃", "▄", "▅", "▆", "▇" }) do
		if ln and ln:find(ch, 1, true) then floorBad = true end
	end
end
expect("叠放：基线整行没有分数块", not floorBad)
expect("叠放：高的仍露出上半段", cellAt(gsCombatStats_Spark(cTall, 1), 5) == "▃",
	tostring(cellAt(gsCombatStats_Spark(cTall, 1), 5)))
-- 本场没输出的人不该在基线上铺一排点、把自己那色盖满整行
local cIdle = colorOfName("老队友")
expect("叠放：无输出的人整行空白", cIdle ~= nil and blank(gsCombatStats_Spark(cIdle or 0, 15)),
	tostring(cIdle) .. " " .. tostring(gsCombatStats_Spark(cIdle or 0, 15)))
S().sec["u13"] = nil

gsCombatStats_SetView("acc")
expect("分人曲线：切走后不再出字", gsCombatStats_Spark(0, 0) == "")
S().meta.loaded = false

------------------------------------------------------------
-- 10h) 曲线换 tab 不能丢图：不管从哪一页切过来，只要有一份带秒桶的数据就要画
------------------------------------------------------------
S().meta.loaded = true
gsCombatStats_SetView("cur")
gsCombatStats_SetView("graph")
for _, v in ipairs({ "last", "acc", "cur" }) do
	gsCombatStats_SetView(v)
	gsCombatStats_SetView("graph")
	local t = gsCombatStats_PanelTitle()
	expect("曲线：从「" .. v .. "」切过来仍有图", t:find("无战斗") == nil, t)
end
gsCombatStats_SetView("acc")
S().meta.loaded = false

------------------------------------------------------------
-- 10i) 超过 5 分钟的长时间战斗：秒桶不能被夹进同一秒
--      （0.14.3 及以前 BATTLE_MAX_SEC=300，5 分钟之后的伤害全堆在 300 号桶，
--        该列只有 1 个有效秒 → 归一化 ×6，纵轴会一路涨到几千）
------------------------------------------------------------
S().meta.loaded = true
gsCombatStats_SetView("cur")
-- 稳态：每秒 30 点，跑 400 秒 → 每列 7 秒，180 DPR
battle.active = true
battle.startTick = tickNow - 400000
battle.lastTick = tickNow
for k in pairs(S().sec) do S().sec[k] = nil end
S().sec["u11"] = {}
for k = 0, 399 do S().sec["u11"][k] = 30 end
battle.maxSec = 399
gsCombatStats_SetView("graph")
expect("长战斗：纵轴按稳态 DPR（200，不是几千）", gsCombatStats_SparkY(0) == "200",
	gsCombatStats_SparkY(0))
expect("长战斗：每列 7 秒", gsCombatStats_PanelTitle():find("每列 7 秒") ~= nil,
	gsCombatStats_PanelTitle())

-- 事件路径：第 340 秒的伤害要进 340 号桶，不能落到 300 号桶里
local heroLate = makeSprite(0, 100, "CHARBASE", 0x11)
local enemyLate = makeSprite(-1, 100, "dummy-late")
G_ticks = tickNow + 40000                     -- = startTick + 340 s
battle.startTick = tickNow - 300000
battle.lastTick = G_ticks
battle.lastDamageTick = G_ticks
battle.maxSec = 0
S().sec["u11"] = nil
hit(makeEffect({ flags = 8 * 65536, amt = 30 }), heroLate, enemyLate, 70)
local lateBucket = S().sec["u11"] or {}
expect("长战斗：340 秒的伤害进 340 号桶", lateBucket[340] == 30,
	tostring(lateBucket[340]) .. " @300=" .. tostring(lateBucket[300]))
expect("长战斗：maxSec 跟到 340", battle.maxSec == 340, tostring(battle.maxSec))

------------------------------------------------------------
-- 10j) 数字压缩：四位以内原样，超过换 K / M / B（纯 ASCII，多语言不用翻译单位）
------------------------------------------------------------
expect("数字：9999 原样", gsCombatStats_Num(9999) == "9999", gsCombatStats_Num(9999))
expect("数字：10000 → 10.00K", gsCombatStats_Num(10000) == "10.00K", gsCombatStats_Num(10000))
expect("数字：12345 → 12.35K", gsCombatStats_Num(12345) == "12.35K", gsCombatStats_Num(12345))
expect("数字：30150 → 30.15K", gsCombatStats_Num(30150) == "30.15K", gsCombatStats_Num(30150))
expect("数字：999999 → 1.00M", gsCombatStats_Num(999999) == "1.00M", gsCombatStats_Num(999999))
expect("数字：1234567 → 1.23M", gsCombatStats_Num(1234567) == "1.23M", gsCombatStats_Num(1234567))
expect("数字：123456789 → 123M", gsCombatStats_Num(123456789) == "123M",
	gsCombatStats_Num(123456789))
expect("数字：2.5e9 → 2.50B", gsCombatStats_Num(2.5e9) == "2.50B", gsCombatStats_Num(2.5e9))
expect("数字：负数保留符号", gsCombatStats_Num(-23456) == "-23.46K", gsCombatStats_Num(-23456))
-- 三格拆分与合并串保持同一口径（曲线视图里这三格是空的，先切回累计）
gsCombatStats_SetView("acc")
expect("三格：承伤物理格", gsCombatStats_PanelTakenK(1, 1) == "12", gsCombatStats_PanelTakenK(1, 1))
expect("三格：承伤召唤格", gsCombatStats_PanelTakenK(0, 3) == "12", gsCombatStats_PanelTakenK(0, 3))
expect("三格：治疗被治格", gsCombatStats_PanelHealK(1, 3) == "35", gsCombatStats_PanelHealK(1, 3))

------------------------------------------------------------
-- 10k) 历史最高 DPR：累计 = 全队，类型 = 单人；两处都只报 DPR
------------------------------------------------------------
S().meta.loaded = true
for k in pairs(S().peakTag) do S().peakTag[k] = nil end
for k in pairs(S().lastSec) do S().lastSec[k] = nil end
gsCombatStats_SetView("acc")
battle.active = true
battle.startTick = tickNow - 6000
battle.lastTick = tickNow
battle.lastDamageTick = tickNow
for k in pairs(S().sec) do S().sec[k] = nil end
S().sec["u11"] = { [0] = 30, [1] = 30, [2] = 30, [3] = 30, [4] = 30, [5] = 30 }
battle.maxSec = 5
local expTeam = math.max(S().peakTeam or 0, 180)
local tAcc = gsCombatStats_PanelTitle()
expect("最高 DPR：累计显示全队值",
	tAcc:find("全队最高 DPR " .. gsCombatStats_Num(expTeam), 1, true) ~= nil, tAcc)
expect("最高 DPR：累计不带时长/事件",
	tAcc:find("秒", 1, true) == nil and tAcc:find("事件", 1, true) == nil, tAcc)

gsCombatStats_SetView("cur")
gsCombatStats_Focus(0)
local expMember = math.max(S().peakTag["u11"] or 0, 180)
local tType = gsCombatStats_PanelTitle()
expect("最高 DPR：类型显示单人值",
	("... " .. tType):find("DPR " .. gsCombatStats_Num(expMember), 1, true) ~= nil, tType)
expect("最高 DPR：类型带最高单次",
	("... " .. tType):find("单次 ", 1, true) ~= nil, tType)
expect("最高 DPR：类型不带时长/事件",
	tType:find("秒", 1, true) == nil and tType:find("事件", 1, true) == nil, tType)

------------------------------------------------------------
-- 10l) 切场时把这一场的峰值并进历史纪录，并落盘到 GAM
------------------------------------------------------------
for k in pairs(S().peakTag) do S().peakTag[k] = nil end
for k in pairs(S().sec) do S().sec[k] = nil end
S().sec["u11"] = { [0] = 100, [1] = 100, [2] = 100, [3] = 100, [4] = 100, [5] = 100 }
battle.active = true
battle.startTick = G_ticks - 10000
battle.lastTick = G_ticks - 1000
battle.lastDamageTick = G_ticks - 100000   -- 100 s 没伤害 → 下一条事件触发超时切场
battle.maxSec = 5
G_ticks = G_ticks + 6000                   -- 同时跨过落盘间隔（5 s）
local heroPeak = makeSprite(0, 100, "CHARBASE", 0x11)
local foePeak = makeSprite(-1, 100, "dummy-peak")
hit(makeEffect({ flags = 8 * 65536, amt = 10 }), heroPeak, foePeak, 90)
expect("最高 DPR：切场时并入个人纪录", (S().peakTag["u11"] or 0) >= 600,
	tostring(S().peakTag["u11"]))
expect("最高 DPR：个人纪录落盘", GLOBALS["gsdmg_pku11"] == S().peakTag["u11"],
	tostring(GLOBALS["gsdmg_pku11"]) .. " vs " .. tostring(S().peakTag["u11"]))
expect("最高 DPR：全队纪录落盘", GLOBALS["gsdmg_pk"] == S().peakTeam,
	tostring(GLOBALS["gsdmg_pk"]) .. " vs " .. tostring(S().peakTeam))

G_portraits = {}
G_members = 0

------------------------------------------------------------
-- 10m) 最高单次：同 tick 合一次、双持(60ms)不并、多段法术按 srcRes 串、AoE 单/群双记
--      归组规则来自 2026-12-08 的 400 条实测日志（详见 M_GSCS.lua 的 MX.hit 段注释）
------------------------------------------------------------
S().meta.loaded = true
gsCombatStats_SetView("acc")
local mxEnemyA = makeSprite(-1, 1000000, "enemyA")
local mxEnemyB = makeSprite(-1, 1000000, "enemyB")
local mxHero = makeSprite(0, 10000, "CHARBASE", 0x11)     -- tag u11
local function mxHit(effect, src, dst, amount)
	local hp = dst.m_baseStats.m_hitPoints
	hit(effect, src, dst, hp - amount, amount)
end
-- 下一击开新场（startBattle 会清空 MX.cur 与未结算的那一次）
local function mxNewBattle()
	battle.active = false
	G_ticks = G_ticks + 60000
end
local function mxCur() return S().maxCur["u11"] end

-- ① 同一次挥砍 = 同 tick 的多条 effect（钝击 20 + 火 7 + 魔法 5）
mxNewBattle()
G_ticks = G_ticks + 100
mxHit(makeEffect({ flags = 0, amt = 20 }), mxHero, mxEnemyA, 20)
mxHit(makeEffect({ flags = 8 * 65536, amt = 7 }), mxHero, mxEnemyA, 7)
mxHit(makeEffect({ flags = 64 * 65536, amt = 5 }), mxHero, mxEnemyA, 5)
G_ticks = G_ticks + 60
mxHit(makeEffect({ flags = 16 * 65536, amt = 1 }), mxHero, mxEnemyA, 1)
local mx1 = mxCur()
expect("最高单次：同 tick 多类型合成一次（20+7+5）", mx1 and mx1.s == 32, mx1 and tostring(mx1.s))
expect("最高单次：主类型取占比最大的（钝击）", mx1 and mx1.st == IDX.crushing,
	mx1 and tostring(mx1.st))

-- ② 双持：两次独立攻击只隔 60ms，不能并成一下（124 vs 28）
mxNewBattle()
G_ticks = G_ticks + 100
mxHit(makeEffect({ flags = 16 * 65536, amt = 124 }), mxHero, mxEnemyB, 124)
G_ticks = G_ticks + 60
mxHit(makeEffect({ flags = 16 * 65536, amt = 28 }), mxHero, mxEnemyB, 28)
G_ticks = G_ticks + 60
mxHit(makeEffect({ flags = 16 * 65536, amt = 4 }), mxHero, mxEnemyB, 4)
local mx2 = mxCur()
expect("最高单次：60ms 的两下不并成一下", mx2 and mx2.s == 124, mx2 and tostring(mx2.s))

-- ③ 多段法术：srcType=1 + 同一个 srcRes，60ms 一段也要串成一次施法（3×20=60）
mxNewBattle()
G_ticks = G_ticks + 100
for _ = 1, 3 do
	mxHit(makeEffect({ flags = 64 * 65536, amt = 20, srcType = 1, res = "SPWI112" }),
		mxHero, mxEnemyA, 20)
	G_ticks = G_ticks + 60
end
mxHit(makeEffect({ flags = 16 * 65536, amt = 4 }), mxHero, mxEnemyA, 4)
local mx3 = mxCur()
expect("最高单次：多段法术按 srcRes 串成一次（60 而不是 20）", mx3 and mx3.s == 60,
	mx3 and tostring(mx3.s))

-- ④ AoE：同一 tick 打两个目标，单体取最大目标、群体取两者之和
mxNewBattle()
G_ticks = G_ticks + 100
mxHit(makeEffect({ flags = 8 * 65536, amt = 70 }), mxHero, mxEnemyA, 70)
mxHit(makeEffect({ flags = 8 * 65536, amt = 40 }), mxHero, mxEnemyB, 40)
G_ticks = G_ticks + 1000
mxHit(makeEffect({ flags = 16 * 65536, amt = 4 }), mxHero, mxEnemyA, 4)
local mx4 = mxCur()
expect("最高单次：AoE 单体取最大目标", mx4 and mx4.s == 70, mx4 and tostring(mx4.s))
expect("最高单次：AoE 群体取各目标之和", mx4 and mx4.g == 110, mx4 and tostring(mx4.g))

-- ⑤ 武器触发（srcType=2）60ms 后不该被当成多段法术串起来
mxNewBattle()
G_ticks = G_ticks + 100
mxHit(makeEffect({ flags = 16 * 65536, amt = 10 }), mxHero, mxEnemyA, 10)
mxHit(makeEffect({ flags = 8 * 65536, amt = 1, srcType = 2, res = "BLUN14" }), mxHero, mxEnemyA, 1)
G_ticks = G_ticks + 60
mxHit(makeEffect({ flags = 16 * 65536, amt = 10 }), mxHero, mxEnemyA, 10)
mxHit(makeEffect({ flags = 8 * 65536, amt = 1, srcType = 2, res = "BLUN14" }), mxHero, mxEnemyA, 1)
G_ticks = G_ticks + 1000
mxHit(makeEffect({ flags = 16 * 65536, amt = 4 }), mxHero, mxEnemyA, 4)
local mx5 = mxCur()
expect("最高单次：武器触发(srcType=2)不跨 tick 合并", mx5 and mx5.s == 11 and mx5.g == 11,
	mx5 and (tostring(mx5.s) .. "/" .. tostring(mx5.g)))

-- ⑥ 标题：本场看得到数值与主类型
gsCombatStats_SetView("cur")
local tMx = gsCombatStats_PanelTitle()
expect("最高单次：本场标题带「单次 N(类型)」", tMx:find("单次 11(穿刺)", 1, true) ~= nil, tMx)
gsCombatStats_SetView("acc")

------------------------------------------------------------
-- 11) 多语言：zh / en / 未知语言回退 / 缺表哨兵
------------------------------------------------------------
G_lang = "zh_CN"
for _, fn in ipairs(G_translationListeners) do fn() end
expect("i18n：中文视图名", gsCombatStats_T("view.cur") == "本场", gsCombatStats_T("view.cur"))
expect("i18n：明细视图与类型列头分开", gsCombatStats_T("view.type") == "明细"
	and gsCombatStats_T("col.type") == "类型",
	gsCombatStats_T("view.type") .. " / " .. gsCombatStats_T("col.type"))
expect("i18n：中文类型名", gsCombatStats_T("type.fire") == "火", gsCombatStats_T("type.fire"))
expect("i18n：中文平均列头", gsCombatStats_T("col.out_avg") == "输出 / 均DPR", gsCombatStats_T("col.out_avg"))
expect("i18n：中文标题格式",
	gsCombatStats_TF("title.acc", "累计", "1.2K", "87(火)") == "累计 · 全队最高 DPR 1.2K · 最高单次 87(火)",
	gsCombatStats_TF("title.acc", "累计", "1.2K", "87(火)"))

expect("i18n：中文用标题行左位（240）", gsCombatStats_TitleRowZh() == true
	and gsCombatStats_TitleRowEn() == false)

G_lang = "en_US"
for _, fn in ipairs(G_translationListeners) do fn() end
expect("i18n：英文用标题行右位（352）", gsCombatStats_TitleRowZh() == false
	and gsCombatStats_TitleRowEn() == true)
expect("i18n：英文视图名", gsCombatStats_T("view.cur") == "Current", gsCombatStats_T("view.cur"))
expect("i18n：英文类型名", gsCombatStats_T("type.fire") == "Fire", gsCombatStats_T("type.fire"))
expect("i18n：英文平均列头", gsCombatStats_T("col.out_avg") == "Out / Avg", gsCombatStats_T("col.out_avg"))
expect("i18n：英文标题格式",
	gsCombatStats_TF("title.acc", "Total", "1.2K", "87(Fire)") == "Total · team best DPR 1.2K · best hit 87(Fire)",
	gsCombatStats_TF("title.acc", "Total", "1.2K", "87(Fire)"))

G_lang = "fr_FR"
for _, fn in ipairs(G_translationListeners) do fn() end
expect("i18n：未知语言回退英文", gsCombatStats_T("view.cur") == "Current", gsCombatStats_T("view.cur"))
expect("i18n：未知语言也走英文标题行右位", gsCombatStats_TitleRowEn() == true, gsCombatStats_TitleRowEn())

local savedTables = GSCS_L10N_TABLES
GSCS_L10N_TABLES = nil
expect("i18n：缺表返回哨兵", gsCombatStats_T("view.cur") == "[[view.cur]]", gsCombatStats_T("view.cur"))
GSCS_L10N_TABLES = savedTables

G_lang = "zh_CN"
for _, fn in ipairs(G_translationListeners) do fn() end

------------------------------------------------------------
-- 12) 帮助页：? 切换、四段文本、离开时清空
------------------------------------------------------------
gsCombatStats_SetView("cur")
local titleBeforeHelp = gsCombatStats_PanelTitle()
expect("帮助：默认不在帮助页", gsCombatStats_HelpButton() == "?", gsCombatStats_HelpButton())
gsCombatStats_ToggleHelp()
expect("帮助：进入后按钮变返回", gsCombatStats_HelpButton() == "◀", gsCombatStats_HelpButton())
expect("帮助：标题", gsCombatStats_PanelTitle() == "帮助", gsCombatStats_PanelTitle())
expect("帮助：表格行清空", not gsCombatStats_PanelHas(0))
expect("帮助：队员名清空", gsCombatStats_PanelName(0) == "")
expect("帮助：输出清空", gsCombatStats_PanelOut(0) == "")
expect("帮助：列头清空",
	gsCombatStats_PanelColMember() == "" and gsCombatStats_PanelColTaken() == "")
expect("帮助：四段标题",
	gsCombatStats_HelpHead("views") == "视图" and gsCombatStats_HelpHead("defs") == "数据定义")
expect("帮助：视图 5 条",
	gsCombatStats_HelpText("views",1) ~= "" and gsCombatStats_HelpText("views",5) ~= ""
		and gsCombatStats_HelpText("views",6) == "")
expect("帮助：定义 8 条",
	gsCombatStats_HelpText("defs",8) ~= "" and gsCombatStats_HelpText("defs",9) == "")
expect("帮助：操作 5 条",
	gsCombatStats_HelpText("controls",5) ~= "" and gsCombatStats_HelpText("controls",6) == "")
expect("帮助：版本行", gsCombatStats_HelpVersion():find("gsCombatStats v") == 1,
	gsCombatStats_HelpVersion())
-- 帮助页改成「左侧 4 子项 + 右侧正文」：一页只显示一段，字号才放得大
expect("帮助：左侧 4 项都在、当前项是 ▼",
	gsCombatStats_HelpTab("views"):find("▼ 视图", 1, true) == 1
		and gsCombatStats_HelpTab("defs"):find("▶ 数据定义", 1, true) == 1,
	tostring(gsCombatStats_HelpTab("views")) .. "|" .. tostring(gsCombatStats_HelpTab("defs")))
expect("帮助：右侧默认显示「视图」段",
	gsCombatStats_HelpCatHead() == "视图" and gsCombatStats_HelpRow(1):find("累计") == 1,
	tostring(gsCombatStats_HelpCatHead()) .. "|" .. tostring(gsCombatStats_HelpRow(1)))
expect("帮助：视图段只有 5 行（第 6 行空）",
	gsCombatStats_HelpRow(5) ~= "" and gsCombatStats_HelpRow(6) == "")
gsCombatStats_HelpPick("defs")
expect("帮助：点「数据定义」后右侧换段",
	gsCombatStats_HelpCatHead() == "数据定义"
		and gsCombatStats_HelpTab("defs"):find("▼", 1, true) == 1
		and gsCombatStats_HelpTab("views"):find("▶", 1, true) == 1,
	tostring(gsCombatStats_HelpCatHead()) .. "|" .. tostring(gsCombatStats_HelpTab("defs")))
expect("帮助：数据定义 8 行、第 9 行空",
	gsCombatStats_HelpRow(8) ~= "" and gsCombatStats_HelpRow(9) == "")
gsCombatStats_HelpPick("notes")
expect("帮助：口径 8 条（第 6 条均DPR、第 7/8 条紧凑开关）",
	gsCombatStats_HelpRow(6) ~= "" and gsCombatStats_HelpRow(7) ~= ""
		and gsCombatStats_HelpRow(8) ~= "" and gsCombatStats_HelpRow(9) == ""
		and gsCombatStats_HelpRow(6):find("均DPR", 1, true) ~= nil
		and gsCombatStats_HelpRow(7):find("紧凑", 1, true) ~= nil
		and gsCombatStats_HelpRow(8):find("存档", 1, true) ~= nil,
	tostring(gsCombatStats_HelpRow(6)))
gsCombatStats_HelpPick("views")
expect("帮助：子项只在帮助页可见", gsCombatStats_HelpVis() == true)
expect("帮助：页脚留空", gsCombatStats_PanelFooter() == "")
gsCombatStats_ToggleHelp()
expect("帮助：离开后子项隐藏、不再出字",
	gsCombatStats_HelpVis() == false and gsCombatStats_HelpTab("views") == ""
		and gsCombatStats_HelpRow(1) == "")
expect("帮助：返回原视图",
	gsCombatStats_HelpButton() == "?" and gsCombatStats_PanelTitle() == titleBeforeHelp,
	gsCombatStats_PanelTitle())
gsCombatStats_ToggleHelp()
gsCombatStats_SetView("graph")
expect("帮助：点视图按钮离开", gsCombatStats_HelpButton() == "?"
	and gsCombatStats_PanelTitle():find("曲线") ~= nil, gsCombatStats_PanelTitle())

G_lang = "en_US"
for _, fn in ipairs(G_translationListeners) do fn() end
gsCombatStats_ToggleHelp()
expect("帮助：英文标题", gsCombatStats_PanelTitle() == "Help", gsCombatStats_PanelTitle())
expect("帮助：英文条目", gsCombatStats_HelpText("views",1):find("Total") == 1,
	gsCombatStats_HelpText("views",1))
gsCombatStats_ToggleHelp()
G_lang = "zh_CN"
for _, fn in ipairs(G_translationListeners) do fn() end

------------------------------------------------------------
-- 12b) 干扰场过滤：太短 / 输出太低不覆盖上一场
------------------------------------------------------------
gsCombatStats_SetView("acc")
local eFilter
local function filterHit(amt)
	eFilter = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = amt }), hero0, eFilter, 100 - amt)
end

-- 先把可能还挂着的战斗按原规则收尾（阈值 0），再取「上一场」基线
gs.BATTLE_MIN_SEC, gs.BATTLE_MIN_DEALT = 0, 0
G_ticks = G_ticks + 100 * 1000
filterHit(1)
local prevLast = S().last["u11"] and S().last["u11"][IDX.fire] or nil

-- 两条阈值是「或」：够长 **或** 打得够多，任一条满足就算真战斗；两条都不满足才丢。
-- A) 既太短又几乎没输出：1 秒 31 点 → 丢弃（不覆盖上一场）
gs.BATTLE_MIN_SEC, gs.BATTLE_MIN_DEALT = 5, 50
G_ticks = G_ticks + 1 * 1000
filterHit(30)
G_ticks = G_ticks + 91 * 1000
filterHit(1)
expect("干扰场：既不到 5 秒、输出也不到 50 才丢弃",
	(S().last["u11"] and S().last["u11"][IDX.fire] or nil) == prevLast,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))

-- B) 够长但输出低：6 秒 11 点 → 任一条满足就算真战斗，照常进上一场
G_ticks = G_ticks + 6 * 1000
filterHit(10)
G_ticks = G_ticks + 91 * 1000
filterHit(1)
expect("干扰场：够 5 秒就算真战斗（输出低也进上一场）",
	(S().last["u11"] and S().last["u11"][IDX.fire] or 0) == 11,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))

-- C) 秒杀但够痛：1 秒 61 点 → 输出满足阈值，同样算真战斗
G_ticks = G_ticks + 1 * 1000
filterHit(60)
G_ticks = G_ticks + 91 * 1000
filterHit(1)
expect("干扰场：输出够 50 就算真战斗（不足 5 秒也进上一场）",
	(S().last["u11"] and S().last["u11"][IDX.fire] or 0) == 61,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))

------------------------------------------------------------
-- 12c) 周期自愈当心跳：没有伤害事件时也要能落到 90 s 切场
--     以前 tickBattle 只挂在「队员相关伤害」与 F9 上。实测日志：一条 0 伤害事件开了场，
--     之后 6 分钟只有 srcId=-1 的自愈，战斗状态一直挂着，90 s 与 5 min 两个阈值都没生效。
------------------------------------------------------------
gs.BATTLE_MIN_SEC, gs.BATTLE_MIN_DEALT = 5, 50
G_ticks = G_ticks + 100 * 1000
heal(-1, hero2, 60, 61, 1)               -- 先靠心跳把上一段残留的战斗收掉
filterHit(30)                            -- 一记真伤害开场
G_ticks = G_ticks + 6 * 1000
filterHit(30)                            -- 6 秒后仍在打（本场共 60）
heal(-1, hero2, 60, 61, 1)               -- 刚打完就来的自愈：不该切场
expect("自愈不会提前切场", S().battle.active == true)
G_ticks = G_ticks + 91 * 1000            -- 91 s 无伤害（只有自愈）
heal(-1, hero2, 60, 61, 1)
expect("周期自愈也能触发 90 s 切场", S().battle.active == false,
	tostring(S().battle.active))
expect("这一场照常进上一场",
	(S().last["u11"] and S().last["u11"][IDX.fire] or 0) == 60,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))

------------------------------------------------------------
-- 12d) 引擎说「不在战斗」后只再等 BATTLE_QUIET（10 s），不必干等到 45 s 兜底
------------------------------------------------------------
gs.BATTLE_QUIET = 10
filterHit(40)                            -- 开场
G_ticks = G_ticks + 6 * 1000
filterHit(30)                            -- 本场 70，持续 6 s
G_song = 1                               -- ① 引擎仍说还在打（计数 > 0）
G_ticks = G_ticks + 11 * 1000
heal(-1, hero2, 60, 61, 1)
expect("引擎说还在打：11 s 也不切场", S().battle.active == true)
expect("引擎说还在打：上一场没被覆盖",
	(S().last["u11"] and S().last["u11"][IDX.fire] or 0) == 60,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))
G_song = 0
G_enemy = 2                              -- ② 附近还有敌人
G_ticks = G_ticks + 10 * 1000
heal(-1, hero2, 60, 61, 1)
expect("附近还有敌人：也不提前切场", S().battle.active == true)
-- ③ 引擎清场。真实日志里 m_nBattleSongCounter 读成 **-45**，所以判据必须是「> 0 才算还在打」，
--    写成「== 0 才算结束」会永远等不到提前切场（0.20.5 的 bug）
G_enemy = 0
G_song = -45
G_ticks = G_ticks + 10 * 1000            -- idle = 31 s，仍在 45 s 兜底之前
heal(-1, hero2, 60, 61, 1)
expect("引擎清场（song=-45）后 10 s 就切场", S().battle.active == false,
	tostring(S().battle.active))
expect("提前切场照常进上一场",
	(S().last["u11"] and S().last["u11"][IDX.fire] or 0) == 70,
	tostring(S().last["u11"] and S().last["u11"][IDX.fire]))
G_song, G_enemy = 0, 0

------------------------------------------------------------
-- 12e) 时间轴随帧率缩放：ticks/秒 = 30 × Maximum Frame Rate
--      0.25.x 写死 1000：30 fps（真实 900）时长少算 10%、DPR 多报 11%；
--      60 fps（真实 1800）时长算长 1.8 倍、DPR 掉到 0.56 —— 就是「高帧率 DPR 减半」
------------------------------------------------------------
gs.BATTLE_QUIET = 0
gs.TICK_SCALE = 0                       -- 放开手写比例，测自动判断
G_iniFps = "60"
expect("帧率选项 60 → 1800 ticks/s", gsCombatStats_RefreshTickScale() == 1800,
	tostring(gsCombatStats_TickScale()))
G_iniFps = "30"
expect("帧率选项 30 → 900 ticks/s", gsCombatStats_RefreshTickScale() == 900,
	tostring(gsCombatStats_TickScale()))

local function maxSecOf(map)
	local m = 0
	for _, b in pairs(map or {}) do
		for k in pairs(b) do
			if type(k) == "number" and k > m then m = k end
		end
	end
	return m
end

-- 同一段「6 秒真实时间」：900 下是 5400 tick，1800 下是 10800 tick，
-- 结算出来的时长都该是 6 s，秒桶最后一格也都该落在第 6 桶。
local function oneBattle(tps, spanTicks)
	gs.TICK_SCALE = tps
	gsCombatStats_SetTickScale(tps, "桩测 " .. tps)
	filterHit(30)                                 -- 开场
	G_ticks = G_ticks + spanTicks
	filterHit(30)                                 -- 共 60 点（> 50，干扰场过滤不会丢）
	G_ticks = G_ticks + 46 * tps                  -- 超过 45 s 兜底 → 切场
	heal(-1, hero2, 60, 61, 1)
	return S().lastDuration, maxSecOf(S().lastSec)
end

local d900, s900 = oneBattle(900, 6 * 900)
local d1800, s1800 = oneBattle(1800, 6 * 1800)
expect("6 秒在 900 与 1800 下都算 6 秒",
	math.abs(d900 - 6) < 0.01 and math.abs(d1800 - 6) < 0.01,
	tostring(d900) .. " / " .. tostring(d1800))
expect("秒桶也跟着比例走（两种比例都到第 6 桶）", s900 == 6 and s1800 == 6,
	tostring(s900) .. " / " .. tostring(s1800))

local dHalf, sHalf = oneBattle(1800, 6 * 900)
expect("1800 下只给 5400 tick → 3 秒（写死 1000 会算成 5.4 s）",
	math.abs(dHalf - 3) < 0.01, tostring(dHalf))
expect("1800 下 5400 tick 只到第 3 桶", sHalf == 3, tostring(sHalf))

-- 校准整段删掉（0.90.4）：墙钟量的是真实秒，60 fps 下游戏时钟比真实时间快一倍，
-- 实测值恒等于「帧率²」= 答案 × 帧率/30，无法反过来当输入。这里锁「配置说了算」。
gs.TICK_SCALE = 0
G_iniFps = "60"
gsCombatStats_RefreshTickScale()
expect("60 fps → 1800，且没有校准入口了",
	gsCombatStats_TickScale() == 1800
		and rawget(_G, "gsCombatStats_CalibSample") == nil
		and rawget(_G, "gsCombatStats_ResetCalib") == nil,
	tostring(gsCombatStats_TickScale()))

-- 收尾：恢复老用例的 1000
gs.TICK_SCALE = 1000
gsCombatStats_SetTickScale(1000, "桩测固定 1000")
G_iniFps = "30"

------------------------------------------------------------
-- 13) 没有会话（主菜单/未进游戏）时 F9 不炸、不污染 loaded
------------------------------------------------------------
listeners.destroyed()
G_fail = true
output = {}
gsCombatStats_Dump()
expect("无 GAM 提示", has("没有可读的 GAM"))
expect("仍保持未加载", S().meta.loaded == false)
G_fail = false

------------------------------------------------------------
-- 14) 读档后靠「无来源的周期自愈」补读，不必等下一次真实伤害
--     以前 syncSession 写在 srcId<=0 的早退之后，这类事件（游戏里几秒一条）
--     一次都不会触发重读，读档后按 F8 只能看到一片 0
------------------------------------------------------------
listeners.destroyed()
local verReads = G_reads.ver
heal(-1, hero2, 60, 61, 1)                -- srcId=-1：周期自愈，不记账
expect("无来源自愈也会触发会话重读", G_reads.ver > verReads,
	tostring(G_reads.ver) .. " vs " .. tostring(verReads))
expect("补读后 loaded 复位为 true", S().meta.loaded == true)

------------------------------------------------------------
-- 15) 日志减噪：0 回血的事件（再生自愈 / 满血群疗）不写 HL 行，入口也不再打 HL-IN
------------------------------------------------------------
local function countLog(needle)
	local n = 0
	for _, line in ipairs(output) do
		if line:find(needle, 1, true) then n = n + 1 end
	end
	return n
end
gs.DEBUG_HEAL = true                      -- 前面为了少刷屏关掉了，这一节单独打开
local hlBefore = countLog("HL #")
heal(-1, hero2, 60, 60, 1)                -- 0 回血：不该留日志
expect("0 回血不写 HL 行", countLog("HL #") == hlBefore,
	tostring(countLog("HL #")) .. " vs " .. tostring(hlBefore))
heal(-1, hero2, 60, 65, 1)                -- 有回血：照常一行
expect("有回血照常写 HL 行", countLog("HL #") == hlBefore + 1,
	tostring(countLog("HL #")) .. " vs " .. tostring(hlBefore + 1))
expect("不再打 HL-IN 入口行", countLog("HL-IN") == 0, tostring(countLog("HL-IN")))
gs.DEBUG_HEAL = false

------------------------------------------------------------
-- 16) 落盘安全：没有会话不碰 GAM；落盘只写变过的键
------------------------------------------------------------
-- 16a) 写入口有「会话」门：销毁后即使有人调 PutChanged 也不落盘
listeners.destroyed()
local w0 = G_writes
gsCombatStats_PutChanged({}, 1, "gsdmg_gate_probe", 7)
expect("无会话时不写 GAM", G_writes == w0, tostring(G_writes) .. " vs " .. tostring(w0))
expect("无会话时不留下探测键", GLOBALS["gsdmg_gate_probe"] == nil)

-- 16b) 时间轴比例在无会话时只记账，不写 gsdmg_tps（装钩子发生在主菜单）
local tpsBefore = GLOBALS["gsdmg_tps"]
gsCombatStats_SetTickScale(1200, "桩测：无会话")
expect("无会话时不写 gsdmg_tps", GLOBALS["gsdmg_tps"] == tpsBefore,
	tostring(GLOBALS["gsdmg_tps"]) .. " vs " .. tostring(tpsBefore))
expect("无会话时把比例记成待落盘", gs.tpsPersist == true)
gsCombatStats_SetTickScale(1000, "桩测：恢复 1000")

-- 16c) 主菜单（拿不到可见区域）连读都不读 GAM：F9 不该在这里碰 m_pObjectGame
G_noArea = true
local r0 = G_reads.ver
gsCombatStats_Dump()
expect("无可见区域时不读 GAM", G_reads.ver == r0, tostring(G_reads.ver) .. " vs " .. tostring(r0))
G_noArea = false

-- 16d) 有会话后写入口恢复；同一个值不重写
G_ticks = G_ticks + 300000
S()                                  -- 补读一次，loaded=true
local w1 = G_writes
gsCombatStats_PutChanged({}, 1, "gsdmg_gate_probe", 7)
expect("有会话时正常落盘", G_writes == w1 + 1 and GLOBALS["gsdmg_gate_probe"] == 7,
	tostring(G_writes) .. " vs " .. tostring(w1))
local w2 = G_writes
local probeSent = { [1] = 7 }
gsCombatStats_PutChanged(probeSent, 1, "gsdmg_gate_probe", 7)
expect("同值不重写", G_writes == w2, tostring(G_writes) .. " vs " .. tostring(w2))

-- 16e) 真实战斗：第一次 flush 建基线（全量一次），之后一次 flush 只碰变过的键
local enemyX = makeSprite(-1, 100, "enemy")
local heroX = makeSprite(0, 100, "CHARBASE", 0x11)
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), heroX, enemyX, 96)
G_ticks = G_ticks + 6000
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), heroX, enemyX, 92)   -- flush #1
G_ticks = G_ticks + 6000
local w4 = G_writes
hit(makeEffect({ flags = 8 * 65536, amt = 4 }), heroX, enemyX, 88)   -- flush #2
local dw = G_writes - w4
expect("差量写：一次 flush 只写变过的键", dw > 0 and dw <= 8, tostring(dw))

------------------------------------------------------------
-- 17) 渲染路径不许碰引擎（2026-12-11 读档崩溃的回归测试）
--     .menu 的元素函数每帧都被引擎拉一次，读档时也照样拉；那时
--     Infinity_GetGameTicks / EEex_Area_GetVisible / 精灵指针都不保证有效。
--     这条测试把三类引擎读数全部换成「一调就报错」，渲染入口必须照样跑完。
------------------------------------------------------------
local realTicks, realArea, realPortrait = Infinity_GetGameTicks, EEex_Area_GetVisible, EEex_Sprite_GetInPortrait
local engineCalls = 0
Infinity_GetGameTicks = function() engineCalls = engineCalls + 1 error("引擎时钟不可用") end
EEex_Area_GetVisible = function() engineCalls = engineCalls + 1 error("可见区域不可用") end
EEex_Sprite_GetInPortrait = function() engineCalls = engineCalls + 1 error("精灵不可用") end

local renderOk = true
local renderErr = nil
local function tryRender(fn)
	local ok, err = pcall(fn)
	if not ok then renderOk = false; renderErr = tostring(err) end
end

local views = { "acc", "cur", "last", "type", "graph", "help" }
for _, v in ipairs(views) do
	tryRender(function() gsCombatStats_SetView(v) end)
	tryRender(gsCombatStats_PanelTitle)
	tryRender(gsCombatStats_PanelFooter)
	tryRender(function() return gsCombatStats_PanelHas(0) end)
	tryRender(function() return gsCombatStats_PanelName(0) end)
	tryRender(function() return gsCombatStats_PanelOut(0) end)
	tryRender(function() return gsCombatStats_PanelTaken(0) end)
	tryRender(function() return gsCombatStats_PanelHeal(0) end)
	tryRender(function() return gsCombatStats_Spark(0, 0) end)
	tryRender(function() return gsCombatStats_SparkY(0) end)
	tryRender(function() return gsCombatStats_SparkX(0) end)
	tryRender(function() return gsCombatStats_SparkLegend(0) end)
end

expect("渲染路径：六个视图全部跑通", renderOk, renderErr)
expect("渲染路径：一次引擎读数都没有", engineCalls == 0, tostring(engineCalls) .. " 次")
gsCombatStats_SetView("acc")

Infinity_GetGameTicks = realTicks
EEex_Area_GetVisible = realArea
EEex_Sprite_GetInPortrait = realPortrait

------------------------------------------------------------
-- 18) F9 事件导出（gsCombatStats_events.tsv）
--     每条 effect 出 dmg 行（有队员/召唤物输出时）+ taken 行（目标是队员/召唤物时）；
--     召唤物归主人、dtype=summon；治疗每 6 秒合并一行；cursor 不重复；
--     战斗结束补尾巴；新一场只导最近一场；读档/销毁清空。
------------------------------------------------------------
local function testEventExport()
	local evPath = ".qwen/tmp/_stage1_events.tsv"
	local function readAllEvents()
		local f = io.open(evPath, "r")
		if not f then return nil end
		local text = f:read("*a")
		f:close()
		return text
	end
	local function eventRows()
		local text = readAllEvents()
		local out = {}
		if not text then return out end
		for line in text:gmatch("[^\r\n]+") do
			if line:sub(1, 1) ~= "#" and line:sub(1, 4) ~= "seq\t" then
				local cols = {}
				for c in (line .. "\t"):gmatch("([^\t]*)\t") do cols[#cols + 1] = c end
				out[#out + 1] = cols
			end
		end
		return out
	end

	listeners.destroyed()
	G_ticks = 2000000
	G_song, G_enemy, G_area = 0, 0, "AR0001"
	os.remove(evPath)
	gs.EVENT_PATH = evPath
	G_portraits = {
		[0] = makePortrait(0, "CHARBASE", "贾希拉", 0x11),
		[1] = makePortrait(1, "CHARBASE", "明斯克", 0x13),
	}
	G_members = 2
	S()   -- 补读 GAM（loaded=true）

	local evHero = makeSprite(0, 100, "CHARBASE", 0x11)
	local evHero2 = makeSprite(1, 100, "CHARBASE", 0x13)
	G_objects[evHero.m_id] = evHero
	G_objects[evHero2.m_id] = evHero2

	-- 18a) 还没战斗过：F9 提示无新事件，不建文件
	output = {}
	G_shift = false
	listeners.key(0x40000042)
	expect("导出：没事件时提示无新事件", has("无新事件"), table.concat(output, " | "))
	expect("导出：无新事件不建文件", readAllEvents() == nil)

	-- 18b) 第一场：队员打敌人（fire 30，res=SPPR304）
	local e1 = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 30, res = "SPPR304" }), evHero, e1, 70)
	-- 敌人打明斯克（taken fire 7）
	G_ticks = G_ticks + 1000
	local e1b = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 7 }), e1b, evHero2, 93)
	-- 召唤物打敌人（dmg 归主人、dtype=summon 12）
	G_ticks = G_ticks + 1000
	local pet = makeSummon(evHero.m_id, 50, "pet", 0x9003)
	local e1c = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 64 * 65536, amt = 12 }), pet, e1c, 88)
	-- 召唤物挨打（taken 归主人、dtype=summon 5）
	G_ticks = G_ticks + 1000
	hit(makeEffect({ flags = 0, amt = 5 }), e1b, pet, 45)

	-- 治疗：明斯克给贾希拉 10 + 10（第 0 轮），给召唤物 7（other）
	G_ticks = G_ticks + 1000
	heal(evHero2.m_id, evHero, 70, 80, 10)
	G_ticks = G_ticks + 500
	heal(evHero2.m_id, evHero, 80, 90, 10)
	G_ticks = G_ticks + 500
	heal(evHero2.m_id, pet, 45, 52, 7)
	G_ticks = 2005500   -- 第 0 轮（0..6 s）还没过完
	output = {}
	listeners.key(0x40000042)   -- F9
	local text1 = readAllEvents() or ""
	local rows1 = eventRows()
	expect("导出：表头存在", text1:sub(1, 4) == "seq\t", text1:sub(1, 40))
	expect("导出：写 # session 标记", text1:find("# session ", 1, true) ~= nil)
	expect("导出：首轮只导伤害/承伤 4 条（治疗未满 6 秒不导）", #rows1 == 4, tostring(#rows1))
	expect("导出：控制台一条摘要", has("导出 4 条"), table.concat(output, " | "))
	local r = rows1[1] or {}
	expect("导出 dmg 行：队员=贾希拉 dtype=fire value=30 raw=30 hp 100->70 res=SPPR304",
		r[6] == "dmg" and r[7] == "贾希拉" and r[8] == "enemy" and r[9] == "fire"
			and r[10] == "30" and r[11] == "30" and r[12] == "100" and r[13] == "70"
			and r[14] == "SPPR304",
		table.concat(r, "|"))
	expect("导出 dmg 行：battle=1 round=0 t=0.00 且首条有 wall",
		r[2] == "1" and r[3] == "0" and r[4] == "0.00" and r[15] ~= "",
		table.concat(r, "|"))
	r = rows1[2] or {}
	expect("导出 taken 行：队员=明斯克 dtype=fire value=7 hp 100->93",
		r[6] == "taken" and r[7] == "明斯克" and r[8] == "enemy" and r[9] == "fire"
			and r[10] == "7" and r[12] == "100" and r[13] == "93" and r[15] == "",
		table.concat(r, "|"))
	r = rows1[3] or {}
	expect("导出 summon dmg 行：归主人、dtype=summon value=12",
		r[6] == "dmg" and r[7] == "贾希拉" and r[9] == "summon"
			and r[10] == "12" and r[13] == "88",
		table.concat(r, "|"))
	r = rows1[4] or {}
	expect("导出 summon taken 行：归主人、dtype=summon value=5 hp 50->45",
		r[6] == "taken" and r[7] == "贾希拉" and r[9] == "summon"
			and r[10] == "5" and r[12] == "50" and r[13] == "45",
		table.concat(r, "|"))

	-- 第 1 轮（6 s 边界已过）：再一次治疗 → 第 0 轮两个桶结算（party 20 + other 7）
	G_ticks = 2007000
	heal(evHero2.m_id, evHero, 90, 95, 5)
	output = {}
	listeners.key(0x40000042)
	local rows2 = eventRows()
	expect("导出：第 0 轮两个治疗桶结算成 2 行（共 6 行）", #rows2 == 6, tostring(#rows2))
	local hpParty, hpOther = nil, nil
	for i = 5, 6 do
		local x = rows2[i] or {}
		if x[9] == "party" then hpParty = x elseif x[9] == "other" then hpOther = x end
	end
	hpParty = hpParty or {}
	hpOther = hpOther or {}
	expect("导出 heal party 行：明斯克->贾希拉 sum=20 hp 70->90 res=SPPR101",
		hpParty[6] == "heal" and hpParty[7] == "明斯克" and hpParty[8] == "贾希拉"
			and hpParty[3] == "0" and hpParty[4] == "0.00" and hpParty[10] == "20"
			and hpParty[12] == "70" and hpParty[13] == "90" and hpParty[14] == "SPPR101",
		table.concat(hpParty, "|"))
	expect("导出 heal other 行：目标=pet sum=7 hp 45->52",
		hpOther[6] == "heal" and hpOther[7] == "明斯克" and hpOther[8] == "pet"
			and hpOther[9] == "other" and hpOther[10] == "7"
			and hpOther[12] == "45" and hpOther[13] == "52",
		table.concat(hpOther, "|"))

	-- 第 2 轮：再一次治疗 → 第 1 轮桶（5）结算；F9 只导出它
	G_ticks = 2013000
	heal(evHero2.m_id, evHero, 95, 99, 4)
	output = {}
	listeners.key(0x40000042)
	local rows3 = eventRows()
	expect("导出：第 1 轮桶结算后多 1 行（共 7 行）", #rows3 == 7, tostring(#rows3))
	local h1 = rows3[7] or {}
	expect("导出 heal 行：round=1 t=6.00 sum=5 hp 90->95",
		h1[6] == "heal" and h1[3] == "1" and h1[4] == "6.00" and h1[10] == "5"
			and h1[12] == "90" and h1[13] == "95",
		table.concat(h1, "|"))

	-- 18c) 旧场留一条未导出事件 → 新一场开始（补出旧场尾巴桶 4）→ F9 只导新一场
	G_ticks = 2014000
	local e2x = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 2 }), evHero, e2x, 98)
	G_ticks = 2070000   -- 超 45 s 无伤害且引擎信号 0：先结束第 1 场，再开第 2 场
	local e2 = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 9 }), evHero, e2, 91)
	output = {}
	listeners.key(0x40000042)
	local rows4 = eventRows()
	expect("导出：新一场后只导本场 1 条（共 8 行）", #rows4 == 8, tostring(#rows4))
	local last = rows4[8] or {}
	expect("导出：新一场行 battle=2 dtype=fire value=9 且有 wall",
		last[6] == "dmg" and last[2] == "2" and last[10] == "9"
			and last[12] == "100" and last[13] == "91" and last[15] ~= "",
		table.concat(last, "|"))
	local sawGhost = false
	for i = 1, #rows4 do
		if (rows4[i][6] == "heal" and rows4[i][10] == "4")
			or (rows4[i][6] == "dmg" and rows4[i][10] == "2") then
			sawGhost = true
		end
	end
	expect("导出：旧场未导出的事件（heal 4 / dmg 2）被跳过", not sawGhost)
	expect("导出：导出后内存记录清空", #gs.ev.recs == 0, tostring(#gs.ev.recs))

	-- 18d) 读档（时间倒退）：事件表 / cursor / battleNo 一起清空
	G_ticks = 0
	local e3 = makeSprite(-1, 100, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 3 }), evHero, e3, 97)
	expect("导出：读档后 seq/battleNo/cursor 归零重来",
		gs.ev.seq == 1 and gs.ev.battleNo == 1 and gs.ev.cursor == 1,
		string.format("seq=%s battleNo=%s cursor=%s",
			tostring(gs.ev.seq), tostring(gs.ev.battleNo), tostring(gs.ev.cursor)))

	-- 18e) 销毁会话：内存全清
	listeners.destroyed()
	expect("导出：会话销毁后清空事件表",
		gs.ev.seq == 0 and gs.ev.battleNo == 0 and #gs.ev.recs == 0 and gs.ev.cursor == 1)

	os.remove(evPath)
	gs.EVENT_PATH = "gsCombatStats_events.tsv"
end
testEventExport()

------------------------------------------------------------
-- 19) gsCombatStats.log 轮转：超过 gscs.LOG_MAX 后旧文件改名成 .old 再重建
------------------------------------------------------------
local function testLogRotation()
	local logPath = ".qwen/tmp/_stage1_log.log"
	local oldPath = logPath .. ".old"
	local function readText(p)
		local f = io.open(p, "r")
		if not f then return nil end
		local t = f:read("*a")
		f:close()
		return t
	end
	local function lineCount(t)
		local n = 0
		if t then for _ in t:gmatch("\n") do n = n + 1 end end
		return n
	end

	os.remove(logPath)
	os.remove(oldPath)
	local savedFile, savedPath, savedMax = gs.LOG_FILE, gs.LOG_PATH, gs.LOG_MAX
	gs.LOG_FILE = true
	gs.LOG_PATH = logPath
	gs.LOG_MAX = 500
	local msg = string.rep("x", 100)   -- 时间戳 9 + 100 + 换行 = 110 字节/行
	for i = 1, 10 do gs.fileLog(msg .. i) end
	local cur, oldT = readText(logPath), readText(oldPath)
	expect("日志轮转：超过上限后生成 .old", oldT ~= nil and #oldT >= 500, tostring(oldT and #oldT))
	expect("日志轮转：轮转前后行数相加等于写入总数（10）",
		lineCount(oldT) + lineCount(cur) == 10,
		tostring(lineCount(oldT)) .. "+" .. tostring(lineCount(cur)))
	expect("日志轮转：新文件接住轮转后的最后一行", cur ~= nil and cur:find(msg .. "10\n", 1, true) ~= nil)
	local nBefore = lineCount(cur)
	gs.fileLog(msg .. "11")
	expect("日志轮转：之后继续追加到新文件", lineCount(readText(logPath)) == nBefore + 1, tostring(lineCount(readText(logPath))))

	-- LOG_MAX = 0：不限大小，永远不轮转
	os.remove(logPath)
	os.remove(oldPath)
	gs.LOG_MAX = 0
	for i = 1, 20 do gs.fileLog(msg .. i) end
	expect("日志轮转：LOG_MAX=0 不轮转、不建 .old",
		readText(oldPath) == nil and lineCount(readText(logPath)) == 20,
		tostring(lineCount(readText(logPath))))

	-- 只留一份 .old：继续写会再次轮转并覆盖旧 .old
	os.remove(logPath)
	os.remove(oldPath)
	gs.LOG_MAX = 500
	for i = 1, 21 do gs.fileLog(msg .. i) end
	local cur2, old2 = readText(logPath), readText(oldPath)
	expect("日志轮转：多次轮转后 .old 只留最近一份（不含第 1 行）",
		old2 ~= nil and #old2 >= 500 and old2:find(msg .. "1\n", 1, true) == nil,
		tostring(old2 and #old2))
	expect("日志轮转：当前文件始终收着最后一行且未超上限太多",
		cur2 ~= nil and cur2:find(msg .. "21\n", 1, true) ~= nil and #cur2 < 1000,
		tostring(cur2 and #cur2))

	os.remove(logPath)
	os.remove(oldPath)
	gs.LOG_FILE, gs.LOG_PATH, gs.LOG_MAX = savedFile, savedPath, savedMax
end
testLogRotation()

------------------------------------------------------------
-- 20) 面板「输出 / 均DPR」列（仅本场 / 上一场，纯展示）
------------------------------------------------------------
local function testAvgDprColumn()
	listeners.destroyed()
	G_ticks = 3000000
	G_song, G_enemy, G_area = 0, 0, "AR0001"
	G_portraits = {
		[0] = makePortrait(0, "CHARBASE", "贾希拉", 0x11),
		[1] = makePortrait(1, "CHARBASE", "明斯克", 0x13),
	}
	G_members = 2
	S()
	gsCombatStats_SetView("cur")
	expect("均DPR：没开打时本场整格留空", gsCombatStats_PanelOut(0) == "", tostring(gsCombatStats_PanelOut(0)))
	expect("均DPR：本场列头带平均", gsCombatStats_PanelColOut() == "输出 / 均DPR",
		tostring(gsCombatStats_PanelColOut()))
	gsCombatStats_SetView("last")
	expect("均DPR：没有上一场时整格留空", gsCombatStats_PanelOut(0) == "", tostring(gsCombatStats_PanelOut(0)))
	gsCombatStats_SetView("acc")
	local function u11AccTotal()
		local stt = S()
		local tot = 0
		for t = 1, 15 do
			tot = tot + ((stt.acc["u11"] or {})[t] or 0) + ((stt.accSummonBy["u11"] or {})[t] or 0)
		end
		return tot
	end
	expect("均DPR：累计列头不带平均", gsCombatStats_PanelColOut() == "输出",
		tostring(gsCombatStats_PanelColOut()))
	expect("均DPR：累计输出不带「 / 」",
		gsCombatStats_PanelOut(0) == gsCombatStats_Num(u11AccTotal())
			and gsCombatStats_PanelOut(0):find(" / ", 1, true) == nil,
		tostring(gsCombatStats_PanelOut(0)))

	local heroA = makeSprite(0, 100, "CHARBASE", 0x11)
	local heroB = makeSprite(1, 100, "CHARBASE", 0x13)
	G_objects[heroA.m_id] = heroA
	G_objects[heroB.m_id] = heroB
	local t0 = G_ticks
	local e = makeSprite(-1, 2000, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 600 }), heroA, e, 1400)
	G_ticks = t0 + 6000
	hit(makeEffect({ flags = 8 * 65536, amt = 200 }), heroA, e, 1200)
	G_ticks = t0 + 12000
	hit(makeEffect({ flags = 8 * 65536, amt = 100 }), heroA, e, 1100)
	-- 12 秒 = 2 轮；u11 总输出 900 → 均DPR 450
	gsCombatStats_SetView("cur")
	expect("均DPR：本场行 0 是输出最高的贾希拉", gsCombatStats_PanelName(0) == "贾希拉",
		tostring(gsCombatStats_PanelName(0)))
	expect("均DPR：本场输出 900 / 均DPR 450（12 秒 = 2 轮）", gsCombatStats_PanelOut(0) == "900 / 450",
		tostring(gsCombatStats_PanelOut(0)))
	local zeroOut = nil
	for i = 0, 5 do
		if gsCombatStats_PanelName(i) == "明斯克" then zeroOut = gsCombatStats_PanelOut(i) end
	end
	expect("均DPR：本场 0 输出队员只显示 0", zeroOut == "0", tostring(zeroOut))
	expect("均DPR：标题团队均 DPR 等于个人均值（450）",
		gsCombatStats_PanelTitle():find("均 450", 1, true) ~= nil, gsCombatStats_PanelTitle())
	gsCombatStats_SetView("acc")
	expect("均DPR：累计仍是纯总输出", gsCombatStats_PanelOut(0) == gsCombatStats_Num(u11AccTotal())
		and gsCombatStats_PanelOut(0):find(" / ", 1, true) == nil, tostring(gsCombatStats_PanelOut(0)))
end
testAvgDprColumn()

------------------------------------------------------------
-- 21) 两行表头 + 承伤/治疗紧凑模式（复用前两格，第三格留空）+ 存档键
------------------------------------------------------------
local function testCompactColumns()
	listeners.destroyed()
	G_ticks = 4000000
	G_song, G_enemy, G_area = 0, 0, "AR0001"
	G_portraits = {
		[0] = makePortrait(0, "CHARBASE", "贾希拉", 0x11),
		[1] = makePortrait(1, "CHARBASE", "明斯克", 0x13),
	}
	G_members = 2
	GLOBALS["gsdmg_ver"] = 4
	GLOBALS["gsdmg_ui_tkc"] = 0
	GLOBALS["gsdmg_ui_hlc"] = 0
	GLOBALS["gsdmg_tku11_1"] = 12
	GLOBALS["gsdmg_tku11_2"] = 9
	GLOBALS["gsdmg_tksu11"] = 30
	GLOBALS["gsdmg_hlu11_1"] = 35
	GLOBALS["gsdmg_hlu11_2"] = 10
	GLOBALS["gsdmg_hlru11"] = 7
	GLOBALS["gsdmg_tku13_1"] = 100
	GLOBALS["gsdmg_tku13_2"] = 0
	GLOBALS["gsdmg_tksu13"] = 0
	GLOBALS["gsdmg_hlu13_1"] = 0
	GLOBALS["gsdmg_hlu13_2"] = 0
	GLOBALS["gsdmg_hlru13"] = 200
	S()
	gsCombatStats_SetView("acc")
	local function rowOf(name)
		for i = 0, 5 do
			if gsCombatStats_PanelName(i) == name then return i end
		end
		return nil
	end
	local r11, r13 = rowOf("贾希拉"), rowOf("明斯克")
	expect("紧凑：默认是全量模式", gs.compact.taken == false and gs.compact.heal == false,
		tostring(gs.compact.taken) .. "/" .. tostring(gs.compact.heal))
	expect("两行表头：分组标题",
		gsCombatStats_PanelColTaken() == "承伤" and gsCombatStats_PanelColHeal() == "治疗",
		tostring(gsCombatStats_PanelColTaken()) .. "|" .. tostring(gsCombatStats_PanelColHeal()))
	expect("两行表头：承伤子列（物理/非物理/召唤物）",
		gsCombatStats_PanelSubTaken(1) == "物理"
			and gsCombatStats_PanelSubTaken(2) == "非物理"
			and gsCombatStats_PanelSubTaken(3) == "召唤物",
		tostring(gsCombatStats_PanelSubTaken(1)) .. "/" .. tostring(gsCombatStats_PanelSubTaken(2))
			.. "/" .. tostring(gsCombatStats_PanelSubTaken(3)))
	expect("两行表头：治疗子列（队伍/其他/接受治疗）",
		gsCombatStats_PanelSubHeal(1) == "队伍"
			and gsCombatStats_PanelSubHeal(2) == "其他"
			and gsCombatStats_PanelSubHeal(3) == "接受治疗",
		tostring(gsCombatStats_PanelSubHeal(1)) .. "/" .. tostring(gsCombatStats_PanelSubHeal(2))
			.. "/" .. tostring(gsCombatStats_PanelSubHeal(3)))
	expect("两行表头：全量图标 -",
		gsCombatStats_CompactVis() == true
			and gsCombatStats_CompactIcon("taken") == "-"
			and gsCombatStats_CompactIcon("heal") == "-",
		tostring(gsCombatStats_CompactIcon("taken")) .. "/" .. tostring(gsCombatStats_CompactIcon("heal")))
	expect("全量：u11 承伤三格", r11 and gsCombatStats_PanelTaken(r11) == "12 / 9 / 30",
		tostring(r11) .. "|" .. tostring(r11 and gsCombatStats_PanelTaken(r11)))
	expect("全量：u11 治疗三格", r11 and gsCombatStats_PanelHeal(r11) == "35 / 10 / 7",
		tostring(r11) .. "|" .. tostring(r11 and gsCombatStats_PanelHeal(r11)))
	expect("全量：三格函数", r11 and gsCombatStats_PanelTakenK(r11, 3) == "30"
		and gsCombatStats_PanelHealK(r11, 3) == "7")

	gsCombatStats_ToggleCompact("taken")
	expect("紧凑：切承伤后状态/图标",
		gs.compact.taken == true and gs.compact.heal == false
			and gsCombatStats_CompactIcon("taken") == "+"
			and gsCombatStats_CompactIcon("heal") == "-")
	expect("紧凑：承伤子列变人物/召唤，第三格空",
		gsCombatStats_PanelSubTaken(1) == "人物承伤"
			and gsCombatStats_PanelSubTaken(2) == "召唤承伤"
			and gsCombatStats_PanelSubTaken(3) == "")
	expect("紧凑：治疗子列仍全量", gsCombatStats_PanelSubHeal(3) == "接受治疗")
	expect("紧凑：u11 承伤 = 人物21 / 召唤30",
		r11 and gsCombatStats_PanelTaken(r11) == "21 / 30"
			and gsCombatStats_PanelTakenK(r11, 3) == "",
		tostring(r11 and gsCombatStats_PanelTaken(r11)))
	expect("紧凑：u13 承伤 = 100 / 0", r13 and gsCombatStats_PanelTaken(r13) == "100 / 0",
		tostring(r13 and gsCombatStats_PanelTaken(r13)))
	expect("紧凑：u11 治疗不受影响", r11 and gsCombatStats_PanelHeal(r11) == "35 / 10 / 7")
	gsCombatStats_SetView("cur")
	expect("紧凑：切到本场保持", gsCombatStats_PanelSubTaken(1) == "人物承伤"
		and gsCombatStats_CompactIcon("taken") == "+" and gsCombatStats_CompactVis() == true)
	gsCombatStats_SetView("last")
	expect("紧凑：切到上一场保持", gsCombatStats_PanelSubTaken(1) == "人物承伤")
	gsCombatStats_SetView("type")
	expect("紧凑：明细页隐藏开关/子列", gsCombatStats_CompactVis() == false
		and gsCombatStats_PanelSubTaken(1) == "" and gsCombatStats_PanelSubHeal(1) == "")
	gsCombatStats_ToggleCompact("taken")
	expect("紧凑：隐藏时切换无效", gs.compact.taken == true)
	gsCombatStats_SetView("graph")
	expect("紧凑：曲线页隐藏开关", gsCombatStats_CompactVis() == false
		and gsCombatStats_PanelSubTaken(1) == "")
	gsCombatStats_SetView("acc")

	gsCombatStats_ToggleCompact("heal")
	expect("紧凑：切治疗后状态/图标", gs.compact.heal == true
		and gsCombatStats_CompactIcon("heal") == "+")
	expect("紧凑：治疗子列变提供/接受",
		gsCombatStats_PanelSubHeal(1) == "提供治疗"
			and gsCombatStats_PanelSubHeal(2) == "接受治疗"
			and gsCombatStats_PanelSubHeal(3) == "")
	expect("紧凑：u11 治疗 = 提供45 / 接受7",
		r11 and gsCombatStats_PanelHeal(r11) == "45 / 7"
			and gsCombatStats_PanelHealK(r11, 3) == "",
		tostring(r11 and gsCombatStats_PanelHeal(r11)))
	expect("紧凑：u13 治疗 = 提供0 / 接受200",
		r13 and gsCombatStats_PanelHeal(r13) == "0 / 200",
		tostring(r13 and gsCombatStats_PanelHeal(r13)))

	-- 落盘：跟随现有 flushAcc（不立即写）——打一次伤害触发 flush，两个键应写 1
	local heroA = makeSprite(0, 100, "CHARBASE", 0x11)
	G_objects[heroA.m_id] = heroA
	local e = makeSprite(-1, 2000, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 1 }), heroA, e, 99)
	expect("紧凑：flushAcc 落盘两个开关（1）",
		GLOBALS["gsdmg_ui_tkc"] == 1 and GLOBALS["gsdmg_ui_hlc"] == 1,
		tostring(GLOBALS["gsdmg_ui_tkc"]) .. "/" .. tostring(GLOBALS["gsdmg_ui_hlc"]))

	-- 读档：销毁后从 GAM 读回紧凑开关
	listeners.destroyed()
	S()
	gsCombatStats_SetView("acc")
	expect("紧凑：读档恢复两个开关", gs.compact.taken == true and gs.compact.heal == true,
		tostring(gs.compact.taken) .. "/" .. tostring(gs.compact.heal))
	gsCombatStats_ToggleCompact("taken")
	gsCombatStats_ToggleCompact("heal")
	G_ticks = G_ticks + 6000
	local heroA2 = makeSprite(0, 100, "CHARBASE", 0x11)
	G_objects[heroA2.m_id] = heroA2
	local e2 = makeSprite(-1, 2000, "enemy")
	hit(makeEffect({ flags = 8 * 65536, amt = 1 }), heroA2, e2, 98)
	expect("紧凑：关掉后 flushAcc 写回 0",
		GLOBALS["gsdmg_ui_tkc"] == 0 and GLOBALS["gsdmg_ui_hlc"] == 0,
		tostring(GLOBALS["gsdmg_ui_tkc"]) .. "/" .. tostring(GLOBALS["gsdmg_ui_hlc"]))
end
testCompactColumns()

------------------------------------------------------------
-- 22) 明细左右两列：Top 12 展示、第 13 类起并入页脚「其余」
------------------------------------------------------------
local function testDetailTwoColumns()
	listeners.destroyed()
	G_ticks = 5000000
	G_song, G_enemy, G_area = 0, 0, "AR0001"
	G_portraits = {
		[0] = makePortrait(0, "CHARBASE", "贾希拉", 0x11),
		[1] = makePortrait(1, "CHARBASE", "明斯克", 0x13),
	}
	G_members = 2
	GLOBALS["gsdmg_ver"] = 4
	for t = 1, 15 do GLOBALS["gsdmg_u11_" .. t] = (16 - t) * 100 end
	GLOBALS["gsdmg_sm_u11_8"] = 50
	S()
	gsCombatStats_SetView("acc")
	local row11 = nil
	for i = 0, 5 do
		if gsCombatStats_PanelName(i) == "贾希拉" then row11 = i end
	end
	expect("两列：找到贾希拉行", row11 ~= nil)
	gsCombatStats_Focus(row11 or 0)
	expect("两列：左列 6 行是 1–6 类",
		gsCombatStats_PanelName(0) == gsCombatStats_T("type.crushing")
			and gsCombatStats_PanelOut(0) == "1500"
			and gsCombatStats_PanelName(5) == gsCombatStats_T("type.piercing")
			and gsCombatStats_PanelOut(5) == "1000",
		tostring(gsCombatStats_PanelName(0)) .. "|" .. tostring(gsCombatStats_PanelOut(0))
			.. " / " .. tostring(gsCombatStats_PanelName(5)) .. "|" .. tostring(gsCombatStats_PanelOut(5)))
	expect("两列：右列 6 行是 7–12 类",
		gsCombatStats_PanelTypeNameR(0) == gsCombatStats_T("type.poison")
			and gsCombatStats_PanelTypeValR(0) == "900"
			and gsCombatStats_PanelTypeNameR(5) == gsCombatStats_T("type.magiccold")
			and gsCombatStats_PanelTypeValR(5) == "400",
		tostring(gsCombatStats_PanelTypeNameR(0)) .. "|" .. tostring(gsCombatStats_PanelTypeValR(0))
			.. " / " .. tostring(gsCombatStats_PanelTypeNameR(5)) .. "|" .. tostring(gsCombatStats_PanelTypeValR(5)))
	local shown = 0
	for i = 0, 5 do
		if gsCombatStats_PanelName(i) ~= "" then shown = shown + 1 end
		if gsCombatStats_PanelTypeNameR(i) ~= "" then shown = shown + 1 end
	end
	expect("两列：最多显示 12 类", shown == 12, tostring(shown))
	expect("两列：第 13 类起并入页脚（4 类合计 650）",
		gsCombatStats_PanelFooter():find("其余 4 类合计 650", 1, true) ~= nil,
		tostring(gsCombatStats_PanelFooter()))
	gsCombatStats_SetView("acc")
	expect("两列：非明细视图不渲染左右列", gsCombatStats_TypeVis() == false
		and gsCombatStats_PanelTypeNameR(0) == "" and gsCombatStats_PanelTypeValR(0) == "")
end
testDetailTwoColumns()

------------------------------------------------------------
-- 结果
------------------------------------------------------------
if #failures > 0 then
	io.stderr:write("FAIL (" .. #failures .. ")\n")
	for _, f in ipairs(failures) do io.stderr:write("  - " .. f .. "\n") end
	os.exit(1)
end

realPrint("ALL PASS (battles=" .. gs.counters.battles .. ", events=" .. gs.counters.events .. ")")