-- Standalone: luajit mods/modern_johto/tests/modern_johto_test.lua
--
-- The mod's whole claim is one sentence -- "an exception move is computed
-- off the other stat, and nothing else moves" -- so that is what is driven
-- here, through the same Runtime the battle calls, rather than by reading
-- the mod's table back to itself.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tests.modkit")
local Runtime = require("src.mods.Runtime")
local Damage = require("src.battle.gen2.Damage")
local Data = require("src.core.Data"); Data:load()

local DIR = os.getenv("MODERN_JOHTO_DIR") or "mods/modern_johto"

-- ------- the dataset
--
-- Built rather than borrowed. T.fixtures.fresh() inherits from the Data
-- singleton through __index, and Data:load() has already run above, so the
-- namespaces the fixture does not carry would leak through and the loader
-- would re-register them. Methods only.
local function freshData()
  local D = T.fixtures.fresh()
  setmetatable(D, { __index = function(_, k)
    local v = Data[k]
    if type(v) == "function" then return v end
    return nil
  end })
  return D
end

-- ------- the mod, loaded on GEN 2 and asserted to have RUN
--
-- A gate skip is deliberately not an error, so #errors == 0 passes for a
-- mod that never executed a line. The state is the assertion that matters;
-- the option is forced on the same way, because a toggle left at its
-- shipped default of `false` would make every check below vacuous.
local SaveData = require("src.core.SaveData")
local realLoadOptions = SaveData.loadOptions
SaveData.loadOptions = function(fs)
  local opts = realLoadOptions(fs)
  opts.mods = opts.mods or {}
  opts.mods.modern_johto = true
  opts.modOptions = { modern_johto = { split = true } }
  return opts
end
local run = T.sdk.loadMod(DIR, { data = freshData(), generation = 2 })
SaveData.loadOptions = realLoadOptions

T.eq(run.mod and run.mod.state, "loaded",
  "runs on gen 2 (" .. tostring(run.mod and run.mod.skipReason) .. ")")
T.check(run.mod ~= nil and run.mod.enabled,
  "the mod is ENABLED -- otherwise every assertion below is vacuous")
T.eq(#run.errors, 0, "loads clean (" .. tostring(run.errors[1]) .. ")")

-- ------- the type boundary, read from the engine rather than restated
--
-- Damage.isPhysical reads the category off the type record and throws when
-- there is none. The extractor writes one for every Gold type; the fixture
-- dataset carries no type records, so Gold's are spelled out here.
local TYPES = {}
for category, ids in pairs({
  physical = { "NORMAL", "FIGHTING", "FLYING", "POISON", "GROUND", "ROCK",
               "BUG", "GHOST", "STEEL" },
  special = { "FIRE", "WATER", "GRASS", "ELECTRIC", "PSYCHIC_TYPE", "ICE",
              "DRAGON", "DARK" },
}) do
  for _, id in ipairs(ids) do
    TYPES[id] = { id = id, name = id, category = category }
  end
end
local function typePhysical(t) return Damage.isPhysical(t, TYPES) end

T.check(typePhysical("NORMAL") == true, "the boundary: NORMAL is physical")
T.check(typePhysical("WATER") == false, "the boundary: WATER is special")

-- ------- driving battle.damage
--
-- The attacker's two offensive stats are far apart on purpose: if the split
-- did not land, the two answers would be the same number and the assertion
-- would pass for the wrong reason.
local function ctxFor(moveId, moveType)
  return {
    battle = nil,
    user = {}, target = {},
    move = { id = moveId, type = moveType },
    moveId = moveId,
    opts = {
      moveType = moveType,
      types = TYPES,
      level = 50,
      power = 80,
      attacker = { attack = 200, specialAttack = 20, special = 20,
                   stages = {} },
      defender = { defense = 100, specialDefense = 100, stages = {} },
      -- The damage roll is 85..100 and Damage.calc rolls it when `variation`
      -- is absent (src/battle/gen2/Damage.lua:284-290), so two calls of the
      -- same move would differ by chance alone and "untouched" could never
      -- be asserted. Pinned, not seeded: the number under test is the stat
      -- the formula picked, not the roll on top of it.
      variation = 100,
    },
  }
end

local function damageFor(moveId, moveType)
  return Runtime.call("battle.damage", function(c)
    return Damage.calc(c.opts)
  end, ctxFor(moveId, moveType))
end

-- CRUNCH is Dark, Dark is special by the boundary, and Gen 4 makes it
-- physical. With attack at 200 and specialAttack at 20, the physical answer
-- has to be the bigger number -- and it has to differ from what the same
-- move gets with the mod's hook not applying.
local crunch = damageFor("CRUNCH", "DARK")
local vanillaDark = Damage.calc(ctxFor("CRUNCH", "DARK").opts)
T.check(crunch > vanillaDark,
  "CRUNCH is computed off Attack, not Special Attack (" ..
  tostring(crunch) .. " vs vanilla " .. tostring(vanillaDark) .. ")")

-- SHADOW_BALL is Ghost, Ghost is physical by the boundary, and Gen 4 makes
-- it special -- the opposite direction, so a hook that simply always
-- answered "physical" would fail here.
local shadow = damageFor("SHADOW_BALL", "GHOST")
local vanillaGhost = Damage.calc(ctxFor("SHADOW_BALL", "GHOST").opts)
T.check(shadow < vanillaGhost,
  "SHADOW_BALL is computed off Special Attack, not Attack (" ..
  tostring(shadow) .. " vs vanilla " .. tostring(vanillaGhost) .. ")")

-- A move the table does not name passes through bit for bit.
local tackle = damageFor("TACKLE", "NORMAL")
T.eq(tackle, Damage.calc(ctxFor("TACKLE", "NORMAL").opts),
  "a move outside the table is untouched")

-- ------- the shared type table is never mutated
--
-- The copy is the safety of the whole approach: writing the category onto
-- the real record would move every move of that type for the rest of the
-- battle, which is the coarse per-type change this mod exists not to be.
local darkRecord = TYPES and TYPES.DARK
local categoryBefore = darkRecord and darkRecord.category
damageFor("CRUNCH", "DARK")
T.eq(darkRecord and darkRecord.category, categoryBefore,
  "the shared DARK type record still says what it said")
T.check(typePhysical("DARK") == false,
  "and every other Dark move is still special")

-- ------- the same split through the engine's own hit
--
-- Battle:hitOnce settles the screen and the stat-doubling items from the
-- move's TYPE before the hook runs, so these drive it rather than a ctx
-- written by hand.
local Battle = require("src.battle.gen2.Battle")

local function hit(moveId, moveType, setup)
  setup = setup or {}
  local function mon(species, item)
    return { species = species, item = item, level = 50, hp = 200, maxHp = 200,
             types = { "NORMAL" }, moves = {},
             stats = { hp = 200, attack = 100, defense = 100, speed = 100,
                       specialAttack = 50, specialDefense = 100 } }
  end
  local user, target = mon(setup.species or "TESTMON", setup.item), mon("TESTMON")
  local battle = Battle.new({
    data = {
      type_chart = { types = TYPES, matchups = {},
                     battleRules = require("tests.gen2_battle_rules_fixture")() },
      pokemon = { TESTMON = { types = { "NORMAL" } } },
      items = {}, moves = {},
    },
    party = { user }, wild = target,
    random = function(n) return n - 1 end,   -- no critical, top damage roll
  })
  if setup.preTransform then
    battle:volatile(user).preTransform = { species = setup.preTransform }
  end
  if setup.screen then
    battle.screens = battle.screens or {}
    battle.screens[battle:sideOf(target)] = { [setup.screen] = 5 }
  end
  return (battle:hitOnce(user, target,
    { id = moveId, type = moveType, power = 60, effect = "EFFECT_NORMAL_HIT" },
    { calculateOnly = true }))
end

-- Expected numbers come from moves the table does not name, on the same stats.
local physicalHit, specialHit = hit("TACKLE", "GHOST"), hit("SURF", "DARK")
T.check(physicalHit > specialHit, "the two columns give different numbers")
T.eq(hit("CRUNCH", "DARK"), physicalHit, "CRUNCH lands as a physical hit")
T.eq(hit("SHADOW_BALL", "GHOST"), specialHit, "SHADOW_BALL lands as a special hit")

local behindReflect = hit("TACKLE", "GHOST", { screen = "reflect" })
T.check(behindReflect < physicalHit, "Reflect is up")
T.eq(hit("CRUNCH", "DARK", { screen = "reflect" }), behindReflect,
  "Reflect covers a physical CRUNCH")
T.eq(hit("CRUNCH", "DARK", { screen = "lightScreen" }), physicalHit,
  "Light Screen does not")
T.eq(hit("SHADOW_BALL", "GHOST", { screen = "reflect" }), specialHit,
  "Reflect does not cover a special SHADOW_BALL")
T.check(hit("SHADOW_BALL", "GHOST", { screen = "lightScreen" }) < specialHit,
  "Light Screen does")

local club = { species = "MAROWAK", item = "THICK_CLUB" }
local ball = { species = "PIKACHU", item = "LIGHT_BALL" }
local clubHit, ballHit = hit("TACKLE", "GHOST", club), hit("SURF", "DARK", ball)
T.check(clubHit > physicalHit, "THICK_CLUB doubles Attack")
T.check(ballHit > specialHit, "LIGHT_BALL doubles Special Attack")
T.eq(hit("THIEF", "DARK", club), clubHit, "THICK_CLUB doubles a physical THIEF")
T.eq(hit("ANCIENTPOWER", "ROCK", club), specialHit,
  "THICK_CLUB leaves a special ANCIENTPOWER alone")
T.eq(hit("THUNDERPUNCH", "ELECTRIC", ball), physicalHit,
  "LIGHT_BALL leaves a physical THUNDERPUNCH alone")
T.eq(hit("SLUDGE_BOMB", "POISON", ball), ballHit,
  "LIGHT_BALL doubles a special SLUDGE_BOMB")
T.eq(hit("THIEF", "DARK", { species = "DITTO", item = "THICK_CLUB",
                            preTransform = "CUBONE" }), clubHit,
  "a transformed CUBONE keeps its THICK_CLUB")
T.eq(hit("THIEF", "DARK", { species = "TESTMON", item = "THICK_CLUB" }),
  physicalHit, "THICK_CLUB does nothing for another species")

-- ------- the table itself
--
-- Every entry with its Gen 2 type: it must change the result of a hit, which
-- an entry that agrees with the type rule cannot do.
local ENTRIES = {
  FIRE = { "FIRE_PUNCH", "FLAME_WHEEL", "SACRED_FIRE" },
  WATER = { "CRABHAMMER", "WATERFALL", "CLAMP" },
  GRASS = { "RAZOR_LEAF", "VINE_WHIP" },
  ELECTRIC = { "THUNDERPUNCH", "SPARK" },
  ICE = { "ICE_PUNCH" },
  DRAGON = { "OUTRAGE" },
  DARK = { "CRUNCH", "BITE", "PURSUIT", "THIEF", "FAINT_ATTACK", "BEAT_UP" },
  NORMAL = { "SWIFT", "TRI_ATTACK", "HYPER_BEAM", "RAZOR_WIND", "SNORE",
             "HIDDEN_POWER", "SONICBOOM" },
  FLYING = { "GUST", "AEROBLAST" },
  POISON = { "ACID", "SLUDGE", "SLUDGE_BOMB", "SMOG" },
  GROUND = { "MUD_SLAP" },
  ROCK = { "ANCIENTPOWER" },
  GHOST = { "SHADOW_BALL", "NIGHT_SHADE" },
}

local file = assert(io.open(DIR .. "/main.lua", "r"))
local source = file:read("*a")
file:close()

local listed = {}
for id in assert(source:match("local SPLIT = (%b{})")):gmatch('"([%u_]+)"') do
  listed[id] = true
end
for moveType, ids in pairs(ENTRIES) do
  for _, id in ipairs(ids) do
    T.check(listed[id], id .. " is in the table")
    T.check(hit(id, moveType) ~= hit("UNLISTED", moveType),
      id .. " moves off its type's category")
    listed[id] = nil
  end
end
T.eq(next(listed), nil, "no entry is missing from this list")

-- ------- the category in the move menu
--
-- BattleState:drawScene is the engine's own caller of battle.overlay.
love = love or require("tests.love_stub")
local BattleState = require("src.ui.gen2.BattleState")
local Chrome = require("src.ui.gen2.Chrome")

local MENU_DATA = {
  type_chart = { types = TYPES },
  moves = {
    CRUNCH = { type = "DARK", power = 80 },
    SHADOW_BALL = { type = "GHOST", power = 80 },
    SURF = { type = "WATER", power = 95 },
    TACKLE = { type = "NORMAL", power = 35 },
    GROWL = { type = "NORMAL", power = 0 },
    BIDE = { type = "NORMAL", power = 0, effect = "EFFECT_BIDE" },
    ODD = { type = "NO_SUCH_TYPE", power = 40 },
  },
}

local function overlayFor(moveId, fields)
  local screen = setmetatable({
    phase = "moves", moveIndex = 2, game = { data = MENU_DATA },
    battle = { player = { moves = { { id = "ODD" }, { id = moveId } } },
               moveDisabled = function() return false end },
  }, { __index = BattleState })
  for k, v in pairs(fields or {}) do screen[k] = v end
  local out = {}
  local print, fill = Chrome.printThrough, Chrome.paletteFill
  Chrome.printThrough = function(text, x, y)
    out[#out + 1] = ("%s@%d,%d"):format(text, x, y)
  end
  Chrome.paletteFill = function(x, y, w, h)
    out[#out + 1] = ("fill@%d,%d,%d,%d"):format(x, y, w, h)
  end
  local ok, err = pcall(screen.drawScene, screen, function() end)
  Chrome.printThrough, Chrome.paletteFill = print, fill
  T.check(ok, "the scene draws: " .. tostring(err))
  return table.concat(out, " ")
end

local FILL = "fill@8,72,72,8 "
T.eq(overlayFor("CRUNCH"), FILL .. "PHYSICAL/@1,9", "CRUNCH reads PHYSICAL")
T.eq(overlayFor("SHADOW_BALL"), FILL .. "SPECIAL/@1,9", "SHADOW_BALL reads SPECIAL")
T.eq(overlayFor("SURF"), FILL .. "SPECIAL/@1,9", "an unlisted move reads its type's")
T.eq(overlayFor("GROWL"), FILL .. "STATUS/@1,9", "GROWL reads STATUS")
T.eq(overlayFor("ODD"), "", "an unknown type draws nothing")
T.eq(overlayFor("CRUNCH", { phase = "menu" }), "", "only in the move menu")
T.eq(overlayFor("CRUNCH", { bottomUIVisible = function() return false end }),
  "", "nothing over a hidden box")
T.eq(overlayFor("CRUNCH", { extendedHUD = function() return true end }), "",
  "nothing where the docked HUD has moved the box")
T.eq(overlayFor("CRUNCH", { battle = {
  player = { moves = { { id = "ODD" }, { id = "CRUNCH" } } },
  moveDisabled = function() return true end } }), "",
  "a disabled move keeps the cart's own box")

-- SHOW CATEGORY is on by default; off, the cart's own box is back
local live = run.loader.modOptions.modern_johto
live.category = false
T.eq(overlayFor("CRUNCH"), "", "SHOW CATEGORY off draws nothing")
live.category = true
T.eq(overlayFor("CRUNCH"), FILL .. "PHYSICAL/@1,9", "and on again it is back")
live.category = nil

local category = run.loader.exports.modern_johto.moveCategory
T.eq(category(MENU_DATA, "CRUNCH"), "physical", "exported: CRUNCH")
T.eq(category(MENU_DATA, "TACKLE"), "physical", "exported: TACKLE")
T.eq(category(MENU_DATA, "BIDE"), "physical", "exported: BIDE is not status")
T.eq(category(MENU_DATA, "MISSING"), nil, "exported: unknown move")

-- A mod-relative require does not resolve in game.
for name in source:gmatch("require%s*%(?%s*[\"']([^\"']+)") do
  T.check(name:match("^src%.") ~= nil, "engine module: " .. name)
end

run.release()

-- ------- AI: a class that never carries the TYPES bit
--
-- The real seam is Ai.lua:1570 (Ai.layersFor) and Ai.lua:1606 (Ai.choose),
-- so this drives those, not the mod's own file: the mod's layer only
-- exists once mods:load has folded `ai_classes` into `data.gen2AiClasses`,
-- and Ai.choose is the one thing that ever reads that merge.
local Ai = require("src.battle.gen2.Ai")

-- FIRE beats GRASS 2x and NORMAL has no row at all in the fixture triangle
-- (tests/fixture_data/type_chart.lua), so NORMAL reads neutral -- exactly
-- the "no opinion" case a type-blind class already gives both moves.
local DEFS = {
  NORMAL_MOVE = { id = "NORMAL_MOVE", type = "NORMAL", power = 40 },
  FIRE_MOVE = { id = "FIRE_MOVE", type = "FIRE", power = 40 },
}

-- `random` always answers 0, so a tie is broken by picking the FIRST tied
-- move -- which is why NORMAL_MOVE is listed first: with no type opinion at
-- all both moves tie at the base score and the deterministic roll has to
-- land on the one listed first, not "whichever happens to be super
-- effective". A version of this test that could not tell that apart would
-- pass by accident.
local function chooseWith(data)
  local id = Ai.choose({
    moves = { { id = "NORMAL_MOVE", pp = 10 }, { id = "FIRE_MOVE", pp = 10 } },
    moveDef = function(mid) return DEFS[mid] end,
    attacker = { level = 50, stats = { attack = 50, specialAttack = 50 },
                 types = { "NORMAL" } },
    defender = { stats = { defense = 50, specialDefense = 50 },
                 types = { "GRASS" }, hp = 100 },
    typeChart = { types = TYPES,
                  matchups = Data.type_chart.matchups },
    -- BASIC only: the class runs AI (Ai.choose's flags==0 fast path is
    -- skipped) but never carries the TYPES bit, which is the exact class
    -- of trainer this feature is for.
    flags = Ai.FLAGS.BASIC,
    random = function() return 0 end,
    data = data,
  })
  return id
end

local function loadWithAi(aiOn)
  local data = freshData()
  local restore = SaveData.loadOptions
  SaveData.loadOptions = function(fs)
    local opts = realLoadOptions(fs)
    opts.mods = opts.mods or {}
    opts.mods.modern_johto = true
    opts.modOptions = { modern_johto = { ai = aiOn } }
    return opts
  end
  local r = T.sdk.loadMod(DIR, { data = data, generation = 2 })
  SaveData.loadOptions = restore
  return r, data
end

-- Switched ON: the registry write actually landed, and it changes which
-- move a BASIC-only class picks.
local aiRunOn, aiDataOn = loadWithAi(true)
T.eq(aiRunOn.mod and aiRunOn.mod.state, "loaded",
  "the AI feature's own load runs clean on gen 2 (" ..
  tostring(aiRunOn.mod and aiRunOn.mod.skipReason) .. ")")
T.eq(#aiRunOn.errors, 0, "and reports no errors")
T.check(aiDataOn.gen2AiClasses and aiDataOn.gen2AiClasses.JOHTO_TYPE_AWARE
  ~= nil, "the JOHTO_TYPE_AWARE layer is in the merged ai_classes registry")
T.eq(chooseWith(aiDataOn), "FIRE_MOVE",
  "with AI on, a BASIC-only class still prefers the super effective move")

-- Moves whose hit does not follow their own type's row, scored by Ai.choose
-- against a neutral move at the base score.
local function scoreOf(effect, moveType, defenderTypes, smart)
  local defs = { A = { id = "A", type = moveType, power = 40, effect = effect } }
  local _, scores = Ai.choose({
    moves = { { id = "A", pp = 10 } }, moveDef = function(id) return defs[id] end,
    attacker = { level = 50, stats = { attack = 50, specialAttack = 50 }, types = {} },
    defender = { stats = { defense = 50, specialDefense = 50 },
                 types = defenderTypes, hp = 100 },
    typeChart = { types = TYPES, matchups = {
      { attacker = "GHOST", defender = "PSYCHIC_TYPE", multiplier = 20 },
      { attacker = "GHOST", defender = "NORMAL", multiplier = 0 },
      { attacker = "NORMAL", defender = "ROCK", multiplier = 5 },
      { attacker = "NORMAL", defender = "GHOST", multiplier = 0 },
      { attacker = "PSYCHIC_TYPE", defender = "DARK", multiplier = 0 },
      { attacker = "DARK", defender = "GHOST", multiplier = 20 },
    } },
    flags = Ai.FLAGS.BASIC, smart = smart, data = aiDataOn,
  })
  return scores[1] - Ai.BASE_SCORE
end
local HIT = "EFFECT_NORMAL_HIT"
T.eq(scoreOf(HIT, "GHOST", { "PSYCHIC_TYPE" }), -1, "an ordinary hit is encouraged")
T.eq(scoreOf("EFFECT_LEVEL_DAMAGE", "GHOST", { "PSYCHIC_TYPE" }), 0,
  "NIGHT_SHADE gains nothing from a weakness")
T.eq(scoreOf("EFFECT_LEVEL_DAMAGE", "GHOST", { "NORMAL" }), 10,
  "but an immune target still stops it")
T.eq(scoreOf("EFFECT_STATIC_DAMAGE", "NORMAL", { "ROCK" }), 0,
  "SONICBOOM loses nothing to a resistance")
T.eq(scoreOf("EFFECT_OHKO", "NORMAL", { "ROCK" }), 0,
  "a one-hit KO loses nothing to a resistance")
T.eq(scoreOf("EFFECT_FUTURE_SIGHT", "PSYCHIC_TYPE", { "DARK" }), 0,
  "FUTURE_SIGHT lands on a Dark target")
T.eq(scoreOf("EFFECT_BEAT_UP", "DARK", { "GHOST" }), 0,
  "BEAT_UP has no super effective hit")
T.eq(scoreOf("EFFECT_HIDDEN_POWER", "NORMAL", { "GHOST" },
  { hiddenPowerMatchup = 20 }), -1, "HIDDEN_POWER is read by its rolled type")
aiRunOn.release()

-- At the shipped default (off): the layer is never registered, so the same
-- BASIC-only class is exactly as type-blind as vanilla Gold leaves it.
local aiRunOff, aiDataOff = loadWithAi(false)
T.eq(#aiRunOff.errors, 0, "the default (AI off) load is clean")
T.check(aiDataOff.gen2AiClasses == nil
  or aiDataOff.gen2AiClasses.JOHTO_TYPE_AWARE == nil,
  "and JOHTO_TYPE_AWARE is NOT registered at the shipped default")
T.eq(chooseWith(aiDataOff), "NORMAL_MOVE",
  "at the shipped default, the BASIC-only class has no type opinion and " ..
  "falls to the deterministic tie-break")
T.eq(overlayFor("CRUNCH"), "", "with SPLIT off the move menu is the cart's own")
T.eq(aiRunOff.loader.exports.modern_johto.moveCategory(MENU_DATA, "CRUNCH"),
  "special", "and the export answers by type")
aiRunOff.release()

T.finish("modern_johto")
