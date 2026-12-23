-- Modern Johto
--
--   SPLIT   physical/special per move, not per type   (Gen 4)
--   AI      type effectiveness for trainer classes Gold left without it
--
-- Both are off by default: they change the balance.

local Damage = require("src.battle.gen2.Damage")
local Ai = require("src.battle.gen2.Ai")

-- Only the moves whose Gen 4 category differs from what their Gen 2 type
-- implies; the suite rejects an entry that agrees with its type. An id this
-- cart does not carry is never looked up, so it is harmless.
local SPLIT = {
  -- Special types whose move is PHYSICAL in Gen 4.
  physical = {
    "FIRE_PUNCH",     -- Fire
    "FLAME_WHEEL",    -- Fire
    "SACRED_FIRE",    -- Fire
    "CRABHAMMER",     -- Water
    "WATERFALL",      -- Water
    "CLAMP",          -- Water
    "RAZOR_LEAF",     -- Grass
    "VINE_WHIP",      -- Grass
    "THUNDERPUNCH",   -- Electric
    "SPARK",          -- Electric
    "ICE_PUNCH",      -- Ice
    "OUTRAGE",        -- Dragon
    "CRUNCH",         -- Dark
    "BITE",           -- Dark (Normal in Gen 1)
    "PURSUIT",        -- Dark
    "THIEF",          -- Dark
    "FAINT_ATTACK",   -- Dark
    "BEAT_UP",        -- Dark
  },

  -- Physical types whose move is SPECIAL in Gen 4.
  special = {
    "SWIFT",          -- Normal
    "TRI_ATTACK",     -- Normal
    "HYPER_BEAM",     -- Normal
    "RAZOR_WIND",     -- Normal
    "SNORE",          -- Normal
    "HIDDEN_POWER",   -- Normal on paper; the battle passes the rolled type
    "SONICBOOM",      -- Normal; fixed damage, categorised for consistency
    "GUST",           -- Flying (Normal in Gen 1)
    "AEROBLAST",      -- Flying
    "ACID",           -- Poison
    "SLUDGE",         -- Poison
    "SLUDGE_BOMB",    -- Poison
    "SMOG",           -- Poison
    "MUD_SLAP",       -- Ground
    "ANCIENTPOWER",   -- Rock
    "SHADOW_BALL",    -- Ghost
    "NIGHT_SHADE",    -- Ghost; fixed damage, categorised for consistency
  },
}

local CATEGORY_OF = {}
for category, ids in pairs(SPLIT) do
  for _, id in ipairs(ids) do CATEGORY_OF[id] = category end
end

-- Held items that double one attacking stat, for these species only.
local STAT_DOUBLERS = {
  THICK_CLUB = { category = "physical",
                 species = { CUBONE = true, MAROWAK = true } },
  LIGHT_BALL = { category = "special", species = { PIKACHU = true } },
}

local AI_LAYER_ID = "JOHTO_TYPE_AWARE"

local function shallow(t)
  local out = {}
  for k, v in pairs(t or {}) do out[k] = v end
  return out
end

-- ------- the split
--
-- Patching a move's `category` does nothing on Gold: Damage.isPhysical takes
-- a TYPE id and reads the type record. So the one damage call gets a `types`
-- table that answers for this move. Always a copy: the shared record belongs
-- to every other move of that type.

local function typesWithCategory(types, moveType, category)
  local out = shallow(types)
  out[moveType] = shallow(out[moveType])
  out[moveType].category = category
  return out
end

-- The engine settles the screen and the item doubling from the move's type
-- before the hook runs, so both are answered again for the new category.
-- Without what it takes to answer, the engine's value stands.

local function correctScreen(opts, ctx, category)
  local battle = ctx.battle
  if type(battle) ~= "table" or not battle.screenActive or not ctx.target then
    return
  end
  local ok, screen = pcall(battle.screenActive, battle, ctx.target,
    category == "physical")
  if ok then opts.screen = screen end
end

local function correctStatDoubling(opts, ctx, category)
  local user = ctx.user
  local doubler = user and STAT_DOUBLERS[user.item]
  if not doubler or opts.attackDoubled == nil then return end
  local original = user.volatile and user.volatile.preTransform or user
  opts.attackDoubled = doubler.category == category
    and doubler.species[original.species] == true
end

-- The ctx to compute this hit with, or nil when the type rule already agrees.
local function splitContext(ctx)
  local opts = ctx.opts
  local category = CATEGORY_OF[ctx.moveId or ctx.move.id]
  if not category then return nil end
  if Damage.isPhysical(opts.moveType, opts.types) == (category == "physical") then
    return nil
  end

  local newOpts = shallow(opts)
  newOpts.types = typesWithCategory(opts.types, opts.moveType, category)
  correctScreen(newOpts, ctx, category)
  correctStatDoubling(newOpts, ctx, category)

  local newCtx = shallow(ctx)
  newCtx.opts = newOpts
  return newCtx
end

-- ------- AI

-- Damage without a type multiplier: the target's type can only block it.
local FLAT_DAMAGE = {
  EFFECT_STATIC_DAMAGE = true, EFFECT_LEVEL_DAMAGE = true,
  EFFECT_SUPER_FANG = true, EFFECT_PSYWAVE = true,
  EFFECT_COUNTER = true, EFFECT_MIRROR_COAT = true, EFFECT_OHKO = true,
}

-- These two never read the type chart, immunities included.
local TYPELESS = { EFFECT_FUTURE_SIGHT = true, EFFECT_BEAT_UP = true }

-- The x10 multiplier the hit will really get, which for these effects is not
-- the one the move's own type gives.
local function matchupFor(view, def)
  if TYPELESS[def.effect] then return 10 end
  local context = view.context or {}
  if def.effect == "EFFECT_HIDDEN_POWER" then
    local rolled = (context.smart or {}).hiddenPowerMatchup
    if rolled then return rolled end
  end
  local matchup = Damage.typeMultiplier(def.type,
    (view.defender or {}).types or {}, (context.typeChart or {}).matchups)
  if FLAT_DAMAGE[def.effect] and matchup ~= 0 then return 10 end
  return matchup
end

-- A new layer rather than a patch of Gold's TYPES pass, which is correct but
-- only runs for classes whose AI word has the TYPES bit. A layer without a
-- `flag` runs for every class that has any AI; this one steps aside where
-- TYPES already scored. Lower is more encouraged, and the numbers are TYPES'.
local function aiScore(view, def, score)
  if not def or (def.power or 0) <= 0 then return score end
  if Ai.has(view.flags, "TYPES") then return score end

  local matchup = matchupFor(view, def)
  if matchup == 0 then return score + 10 end   -- immune
  if matchup > 10 then return score - 1 end    -- super effective
  if matchup < 10 then return score + 1 end    -- resisted
  return score
end

-- A throw in here, or in the damage hook below, would take the turn down.
local function aiScoreGuarded(view, def, score)
  local ok, result = pcall(aiScore, view, def, score)
  return ok and result or score
end

return function(mod)
  mod.options:define({
    { key = "split", label = "SPLIT", type = "toggle", default = false },
    { key = "ai", label = "AI", type = "toggle", default = false },
  })

  local function opt(key)
    local ok, value = pcall(function() return mod.options:get(key) end)
    if not ok then return nil end
    return value
  end

  -- Read per hit, so SPLIT applies without a restart.
  mod.hooks:wrap("battle.damage", function(next, ctx)
    if not opt("split") then return next(ctx) end
    local ok, corrected = pcall(splitContext, ctx)
    return next(ok and corrected or ctx)
  end)

  -- A registry write, so AI applies on the next launch.
  if opt("ai") then
    pcall(function()
      mod.content.ai_classes:register(AI_LAYER_ID,
        { kind = "layer", score = aiScoreGuarded })
    end)
  end
end
