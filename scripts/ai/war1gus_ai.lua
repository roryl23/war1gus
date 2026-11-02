local STATE_REWARD_ENEMY_PROGRESS = 19
local STATE_REWARD_OWN_LOSS = 20
local STATE_REWARD_TIME = 21
local STATE_REWARD_TERMINAL = 22

local UINT32_MODULUS = 4294967296
local INT32_SIGN = 2147483648
local MAX_ASYNC_RESPONSE_AGE = 499
local MAX_PAGE_CHOICES = 509 -- wait plus up to two navigation choices
local MAX_STATE_WORDS = 1048576 -- shared state frame cap with engine and server
local REJECTION_REWARD = -5
local VERBOSE_LOGGING = os.getenv("WAR1GUS_AI_VERBOSE_LOG") == "1"
local COLLECT_DEMONSTRATIONS = os.getenv("WAR1GUS_AI_COLLECT_DEMONSTRATIONS") == "1"
local PREFIX_CYCLES = tonumber(os.getenv("WAR1GUS_AI_PREFIX_CYCLES") or "0")
assert(PREFIX_CYCLES and PREFIX_CYCLES >= 0 and PREFIX_CYCLES == math.floor(PREFIX_CYCLES) and
   (PREFIX_CYCLES == 0 or COLLECT_DEMONSTRATIONS),
   "model prefix requires collect mode and a nonnegative integer cycle threshold")
local SEMANTIC_VERBS = {
   ["stop"] = 1, ["stand-ground"] = 2, ["explore"] = 3,
   ["cancel-build"] = 4, ["cancel-research"] = 5,
   ["cancel-upgrade-to"] = 6, ["cancel-training"] = 7,
   ["move"] = 8, ["patrol"] = 9, ["attack-ground"] = 10,
   ["resource-location"] = 11, ["unload"] = 12,
   ["attack"] = 13, ["follow"] = 14, ["resource"] = 15,
   ["repair"] = 16, ["board"] = 17, ["return-goods"] = 18,
   ["build-at"] = 19, ["cast-position"] = 20, ["cast-unit"] = 21,
   ["cast-self"] = 22, ["train"] = 23, ["research"] = 24,
   ["upgrade-to"] = 25, ["cast-auto"] = 26, ["unit-mode"] = 27
}


local KIND_WAIT = 0
local KIND_ACTOR = 13
local KIND_ACTION = 14
local KIND_ENTITY = 15
local KIND_X = 16
local KIND_Y = 17
local KIND_PAGE = 18

local RELATION_OWN = 0
local RELATION_ENEMY = 1
local RELATION_NEUTRAL = 2
local RESOURCE_NONE = 0
local RESOURCE_GOLD = 1
local RESOURCE_WOOD = 2
local OPENING_MINE_RADIUS = 12 -- legal town-hall sites near a mine, never a substitute for the build rule
local OPENING_BUILD_TIMEOUT = 1800 -- release a worker whose hall order never finishes
local UNIT_ACTION_TRAIN = 10 -- Stratagus UnitAction::Train
local UNIT_ACTION_UPGRADE_TO = 11 -- Stratagus UnitAction::UpgradeTo
local UNIT_ACTION_RESEARCH = 12 -- Stratagus UnitAction::Research
local UNIT_ACTION_BUILT = 13 -- Stratagus UnitAction::Built
local UNIT_ACTION_RESOURCE = 20 -- Stratagus UnitAction::Resource


-- Roles describe observations and select worker-specific economy choices.
local UNIT_ROLES = {
   ["unit-peasant"] = 1, ["unit-peon"] = 1,
   ["unit-human-town-hall"] = 2, ["unit-human-first-town-hall"] = 2,
   ["unit-human-stormwind-keep"] = 2, ["unit-orc-town-hall"] = 2,
   ["unit-orc-first-town-hall"] = 2, ["unit-orc-blackrock-spire"] = 2,
   ["unit-human-farm"] = 3, ["unit-orc-farm"] = 3,
   ["unit-human-barracks"] = 4, ["unit-orc-barracks"] = 4,
   ["unit-human-lumber-mill"] = 5, ["unit-orc-lumber-mill"] = 5,
   ["unit-human-blacksmith"] = 6, ["unit-orc-blacksmith"] = 6,
   ["unit-human-stable"] = 7, ["unit-orc-kennel"] = 7,
   ["unit-footman"] = 8, ["unit-grunt"] = 8,
   ["unit-archer"] = 9, ["unit-spearman"] = 9,
   ["unit-knight"] = 10, ["unit-raider"] = 10,
   ["unit-human-catapult"] = 11, ["unit-orc-catapult"] = 11,
   ["unit-human-church"] = 12, ["unit-orc-temple"] = 12,
   ["unit-human-tower"] = 13, ["unit-orc-tower"] = 13,
   ["unit-road"] = 14,
   ["unit-cleric"] = 15, ["unit-necrolyte"] = 15,
   ["unit-conjurer"] = 16, ["unit-warlock"] = 16,
   ["unit-sorceress"] = 16
}

local RETURN_GOODS_ACTION = {verb = "return-goods", target = "entity"}

-- Primitive orders are shared across actor types; the engine validates each
-- complete order before presenting it to the policy.
local PRIMITIVE_ACTIONS = {
   {verb = "stop", target = "none"},
   {verb = "stand-ground", target = "none"},
   {verb = "explore", target = "position"},
   {verb = "cancel-build", target = "none"},
   {verb = "cancel-research", target = "none"},
   {verb = "cancel-upgrade-to", target = "none"},
   {verb = "cancel-training", target = "none"},
   {verb = "move", target = "position"},
   {verb = "patrol", target = "position"},
   {verb = "attack-ground", target = "position"},
   {verb = "resource-location", target = "position"},
   {verb = "unload", target = "position"},
   {verb = "attack", target = "entity"},
   {verb = "follow", target = "entity"},
   {verb = "resource", target = "entity"},
   {verb = "repair", target = "entity"},
   {verb = "board", target = "entity"},
   RETURN_GOODS_ACTION
}
local CATALOG_TARGETS = {
   ["build-at"] = "position", ["cast-position"] = "position",
   ["cast-unit"] = "entity", ["cast-self"] = "none", ["cast-auto"] = "none",
   ["train"] = "none", ["research"] = "none",
   ["upgrade-to"] = "none", ["unit-mode"] = "none"
}
local UNIT_METADATA = {}

local function Number(value)
   value = tonumber(value)
   if value == nil or value ~= value then return 0 end
   return value
end

local function UInt32(value)
   value = math.floor(Number(value)) % UINT32_MODULUS
   if value < 0 then value = value + UINT32_MODULUS end
   return value
end

local function NonNegativeWord(value)
   return UInt32(math.max(0, Number(value)))
end

local function Signed32(word)
   word = UInt32(word)
   if word >= INT32_SIGN then return word - UINT32_MODULUS end
   return word
end

local function Round(value)
   if value < 0 then return math.ceil(value - 0.5) end
   return math.floor(value + 0.5)
end

local function ClampReward(value)
   return math.max(-1000, math.min(1000, value))
end

local function JsonString(value)
   value = tostring(value)
   value = string.gsub(value, "\\", "\\\\")
   value = string.gsub(value, "\"", "\\\"")
   value = string.gsub(value, "\n", "\\n")
   value = string.gsub(value, "\r", "\\r")
   return "\"" .. value .. "\""
end

function War1gusAiLog(eventType, fields)
   local output = {"{\"type\":" .. JsonString(eventType)}
   for _, field in ipairs(fields or {}) do
      table.insert(output, ",\"" .. field.name .. "\":" .. field.value)
   end
   table.insert(output, "}")
   print(table.concat(output))
end

local function Xor32(left, right)
   left, right = UInt32(left), UInt32(right)
   local result, bit = 0, 1
   for _ = 1, 32 do
      if left % 2 ~= right % 2 then result = result + bit end
      left, right, bit = math.floor(left / 2), math.floor(right / 2), bit * 2
   end
   return result
end

local function StableHash32(value)
   local hash = 2166136261
   for index = 1, string.len(value) do
      hash = Xor32(hash, string.byte(value, index))
      local low = hash % 65536
      local high = math.floor(hash / 65536)
      local product = low * 403
      hash = product % 65536 +
         (math.floor(product / 65536) + low * 256 + high * 403) % 65536 * 65536
   end
   return hash
end

local function TypeMetadata(ident)
   local metadata = UNIT_METADATA[ident]
   if metadata == nil then
      metadata = {
         hash = StableHash32(ident),
         building = GetUnitTypeData(ident, "Building"),
         canAttack = GetUnitTypeData(ident, "CanAttack"),
         selectable = not GetUnitTypeData(ident, "IsNotSelectable"),
         canStoreGold = GetUnitTypeData(ident, "CanStore", "gold"),
         canStoreWood = GetUnitTypeData(ident, "CanStore", "wood"),
         resource = GetUnitTypeData(ident, "GivesResource"),
         goldCost = Number(GetUnitTypeData(ident, "Costs", "gold")),
         woodCost = Number(GetUnitTypeData(ident, "Costs", "wood")),
         attackRange = Number(GetUnitTypeData(ident, "MaxAttackRange"))
      }
      UNIT_METADATA[ident] = metadata
   end
   return metadata
end

local function ResourceKind(resource)
   if resource == "gold" then return RESOURCE_GOLD end
   if resource == "wood" or resource == "lumber" then return RESOURCE_WOOD end
   return RESOURCE_NONE
end

local function ReadUnit(slot, playerIndex)
   local ident = GetUnitVariable(slot, "Ident")
   if ident == nil then return nil end
   local hp = Number(GetUnitVariable(slot, "HitPoints"))
   local metadata = TypeMetadata(ident)
   local attackRange = Number(GetUnitVariable(slot, "AttackRange"))
   if attackRange <= 0 then attackRange = metadata.attackRange end
   local owner = Number(GetUnitVariable(slot, "Player"))
   local role = UNIT_ROLES[ident] or 0
   local currentAction = owner == playerIndex and
      math.min(255, math.floor(math.max(0,
         Number(GetUnitVariable(slot, "CurrentAction"))))) or 0
   local orderResource, orderArgument, orderGoal, orderX, orderY = 0, "", -1, -1, -1
   if owner == playerIndex then
      orderResource = Number(GetUnitVariable(slot, "CurrentOrderResource"))
      orderArgument = GetUnitVariable(slot, "CurrentOrderArgument") or ""
      orderGoal = Number(GetUnitVariable(slot, "CurrentOrderGoal"))
      orderX = Number(GetUnitVariable(slot, "CurrentOrderPosX"))
      orderY = Number(GetUnitVariable(slot, "CurrentOrderPosY"))
   end
   local resourcePhase, carriedResourceId, resourcesHeld
   if owner == playerIndex and role == 1 then
      resourcePhase = math.min(255, math.floor(math.max(0,
         Number(GetUnitVariable(slot, "ResourcePhase")))))
      resourcesHeld = math.min(65535, math.floor(math.max(0,
         Number(GetUnitVariable(slot, "ResourcesHeld")))))
      carriedResourceId = 0
      if resourcesHeld > 0 then
         carriedResourceId = math.min(268435455, math.floor(math.max(0,
            Number(GetUnitVariable(slot, "CurrentResource")))))
      end
   end
   return {
      slot = slot, ident = ident,
      owner = owner,
      x = Number(GetUnitVariable(slot, "PosX")),
      y = Number(GetUnitVariable(slot, "PosY")),
      hp = hp,
      maxHp = math.max(Number(GetUnitVariable(slot, "HitPoints", "Max")), 1),
      idle = GetUnitVariable(slot, "Idle"),
      ready = hp > 0 and GetUnitVariable(slot, "Active") and
         currentAction ~= UNIT_ACTION_BUILT,
      building = metadata.building,
      selectable = metadata.selectable,
      depotReady = metadata.building and hp > 0 and
         GetUnitVariable(slot, "Active") and
         currentAction ~= UNIT_ACTION_BUILT,
      canStoreGold = metadata.canStoreGold, canStoreWood = metadata.canStoreWood,
      wall = GetUnitBoolFlag(slot, "Wall"),
      canAttack = metadata.canAttack,
      resourceKind = ResourceKind(metadata.resource),
      goldCost = metadata.goldCost, woodCost = metadata.woodCost,
      hash = metadata.hash, attackRange = attackRange,
      sightRange = Number(GetUnitVariable(slot, "SightRange")),
      role = role, currentAction = currentAction, resourcePhase = resourcePhase,
      carriedResourceId = carriedResourceId, resourcesHeld = resourcesHeld,
      orderResource = orderResource, orderArgument = orderArgument,
      orderGoal = orderGoal, orderX = orderX, orderY = orderY
   }
end

local function NewWorldSnapshot(playerIndex)
   local world = {
      playerIndex = playerIndex,
      gold = Number(GetPlayerData(playerIndex, "Resources", "gold")),
      wood = Number(GetPlayerData(playerIndex, "Resources", "wood")),
      supply = Number(GetPlayerData(playerIndex, "Supply")),
      demand = Number(GetPlayerData(playerIndex, "Demand")),
      width = Number(Map.Info.MapWidth), height = Number(Map.Info.MapHeight),
      entities = {}, own = {}, enemy = {}, bySlot = {}, readyCounts = {},
      ownAssets = {}, enemyAssets = {}, hasHall = false,
      hasReadyDepot = false, activeHarvesters = 0
   }
   for _, slot in ipairs(GetUnits("any")) do
      local unit = ReadUnit(slot, playerIndex)
      if unit ~= nil then
         if unit.owner == playerIndex then
            if unit.role == 2 then world.hasHall = true end
            if unit.ready then
               world.readyCounts[unit.ident] = (world.readyCounts[unit.ident] or 0) + 1
            end
            if unit.role == 1 and unit.currentAction == UNIT_ACTION_RESOURCE then
               world.activeHarvesters = world.activeHarvesters + 1
            end
            if unit.depotReady and (unit.canStoreGold or unit.canStoreWood) then
               world.hasReadyDepot = true
            end
            unit.relation = RELATION_OWN
            world.ownAssets[#world.ownAssets + 1] = unit
         elseif Players[playerIndex] ~= nil and Players[unit.owner] ~= nil and
            Players[playerIndex]:IsEnemy(Players[unit.owner]) then
            unit.relation = RELATION_ENEMY
            world.enemyAssets[#world.enemyAssets + 1] = unit
         else
            unit.relation = RELATION_NEUTRAL
         end
         -- Units inside a resource host remain observations, but cannot be
         -- selected as actors or targets until the host puts them on the map.
         -- Unselectable owned units remain observations but cannot act.
         if unit.x >= 0 and unit.y >= 0 and
            unit.x < world.width and unit.y < world.height then
            local onMap = AiUnitOnMap(slot)
            if onMap then
               if unit.relation == RELATION_OWN then
                  if unit.selectable then
                     world.own[#world.own + 1] = unit
                  end
               elseif unit.relation == RELATION_ENEMY then
                  world.enemy[#world.enemy + 1] = unit
               end
               world.entities[#world.entities + 1] = unit
               world.bySlot[unit.slot] = unit
            elseif unit.relation == RELATION_OWN and unit.role == 1 and
               unit.currentAction == 20 then
               world.entities[#world.entities + 1] = unit
               world.offMapBySlot = world.offMapBySlot or {}
               world.offMapBySlot[unit.slot] = unit
            end
         end
      end
   end
   table.sort(world.entities, function(a, b) return a.slot < b.slot end)
   table.sort(world.own, function(a, b) return a.slot < b.slot end)
   for index, unit in ipairs(world.entities) do unit.entityIndex = index end
   local locks = stratagus.gameData.AIState.war1gusOpeningBuilders
   local lock = locks and locks[playerIndex]
   if lock ~= nil then
      local builder = world.bySlot[lock.slot]
      local owned = false
      for _, unit in ipairs(world.ownAssets) do
         if unit.slot == lock.slot then owned = true; break end
      end
      local hall = "unit-" .. GetPlayerData(playerIndex, "RaceName") .. "-town-hall"
      local completed = GetPlayerData(playerIndex, "UnitTypesAiActiveCount", lock.type) > 0 or
         GetPlayerData(playerIndex, "UnitTypesAiActiveCount", hall) > 0
      if completed or not owned or (builder ~= nil and builder.idle and not world.hasHall) or
         GameCycle - lock.cycle >= OPENING_BUILD_TIMEOUT then
         locks[playerIndex] = nil
      else
         world.openingBuilder = lock.slot
      end
   end
   return world
end

local function AssetValue(units)
   local total = 0
   for _, unit in ipairs(units) do
      if not unit.wall then
         total = total + (unit.goldCost + unit.woodCost) * unit.hp / unit.maxHp
      end
   end
   return total
end

local function RewardBooks()
   return stratagus.gameData.AIState.war1gusRewardBookkeeping
end

local function RewardComponents(playerIndex, world, terminal)
   local enemyAsset, ownAsset = AssetValue(world.enemyAssets), AssetValue(world.ownAssets)
   local gold = math.max(0, Number(GetPlayerData(playerIndex, "TotalResources", "gold")))
   local wood = math.max(0, Number(GetPlayerData(playerIndex, "TotalResources", "wood")))
   local kills = math.max(0, Number(GetPlayerData(playerIndex, "TotalKills")))
   local razings = math.max(0, Number(GetPlayerData(playerIndex, "TotalRazings")))
   local damage = math.max(0, Number(GetPlayerData(playerIndex, "TotalEnemyAssetDamage")))
   local trained = math.max(0, Number(GetPlayerData(playerIndex, "TrainedUnits")))
   local completed = math.max(0, Number(GetPlayerData(playerIndex, "CompletedBuildings")))
   local books = RewardBooks()
   local book = books[playerIndex]
   local components = {enemyProgress = 0, ownLoss = 0, time = 0, terminal = 0}
   local canStart = GetNumOpponents(playerIndex) > 0 or enemyAsset > 0
   if book == nil or not book.started then
      if canStart then
         book = {
            started = true, hadOpponent = true,
            initialEnemy = math.max(enemyAsset, 1), maxOwn = math.max(ownAsset, 1),
            previousDamage = damage, previousOwn = ownAsset,
            previousTimeBucket = math.floor(GameCycle / 300),
            initialGold = gold, initialWood = wood,
            previousGold = gold, previousWood = wood,
            previousKills = kills, previousRazings = razings,
            previousTrained = trained, previousCompleted = completed
         }
         books[playerIndex] = book
      end
   else
      -- Older saved books begin damage tracking without rewarding earlier hits.
      local previousDamage = book.previousDamage or damage
      components.enemyProgress = Round(
         600 * math.max(damage - previousDamage, 0) / math.max(book.initialEnemy, 1))
      book.previousDamage = damage
      book.maxOwn = math.max(book.maxOwn, ownAsset, 1)
      components.ownLoss = -Round(
         150 * math.max(book.previousOwn - ownAsset, 0) / book.maxOwn)
      local bucket = math.floor(GameCycle / 300)
      components.time = -math.max(bucket - book.previousTimeBucket, 0)
      book.previousOwn, book.previousTimeBucket = ownAsset, bucket

      -- Older saved reward books begin tracking these counters at this observation.
      if book.previousGold == nil then
         book.initialGold, book.initialWood = gold, wood
         book.previousGold, book.previousWood = gold, wood
         book.previousKills, book.previousRazings = kills, razings
      end
      local previousResourceScore = math.floor(
         (book.previousGold - book.initialGold + book.previousWood - book.initialWood) / 100)
      -- Rebase drops without erasing previously earned whole or fractional progress.
      if gold < book.previousGold then
         book.initialGold = book.initialGold - (book.previousGold - gold)
      end
      if wood < book.previousWood then
         book.initialWood = book.initialWood - (book.previousWood - wood)
      end
      local resourceScore = math.floor(
         (gold - book.initialGold + wood - book.initialWood) / 100)
      -- Completion counters, not issued orders, give production credit once.
      -- Saved books without these fields start from the current totals.
      local previousTrained = book.previousTrained or trained
      local previousCompleted = book.previousCompleted or completed
      -- The four-word reward header bundles positive events with enemy progress.
      components.enemyProgress = components.enemyProgress + resourceScore - previousResourceScore +
         10 * math.max(kills - book.previousKills, 0) +
         50 * math.max(razings - book.previousRazings, 0) +
         8 * math.max(trained - previousTrained, 0) +
         20 * math.max(completed - previousCompleted, 0)
      book.previousGold, book.previousWood = gold, wood
      book.previousKills, book.previousRazings = kills, razings
      book.previousTrained, book.previousCompleted = trained, completed
   end
   if terminal == "defeat" then components.terminal = -1000 end
   if terminal == "victory" then components.terminal = 1000 end
   components.total = ClampReward(
      components.enemyProgress + components.ownLoss + components.time + components.terminal)
   return components, ownAsset, enemyAsset
end

local function HasNonWallUnits(playerIndex)
   for _, unit in ipairs(GetUnits(playerIndex)) do
      if not GetUnitBoolFlag(unit, "Wall") then return true end
   end
   return false
end

local function TerminalOutcome(playerIndex)
   if not HasNonWallUnits(playerIndex) then return "defeat" end
   local book = RewardBooks()[playerIndex]
   if book ~= nil and book.started and book.hadOpponent and GetNumOpponents(playerIndex) == 0 then
      return "victory"
   end
   return nil
end

local function EntityWords(unit, world)
   local flags = 0
   if unit.canAttack then flags = flags + 1 end
   if unit.building then flags = flags + 2 end
   if unit.wall then flags = flags + 4 end
   if unit.idle then flags = flags + 8 end
   local resourceKind, attackRange, sightRange =
      unit.resourceKind, unit.attackRange, unit.sightRange
   if unit.relation == RELATION_OWN then
      flags = flags + 16 * unit.currentAction
   end
   if unit.role == 1 and unit.relation == RELATION_OWN then
      sightRange = math.min(255, math.floor(math.max(0, sightRange))) +
         256 * unit.resourcePhase
      resourceKind = resourceKind + 16 * unit.carriedResourceId
      attackRange = math.min(255, math.floor(math.max(0, attackRange))) +
         256 * unit.resourcesHeld
   end
   local goal = world.bySlot[unit.orderGoal] or
      (world.offMapBySlot and world.offMapBySlot[unit.orderGoal])
   local goalIndex = goal and goal.entityIndex or 0
   local targetX, targetY = 0, 0
   if unit.orderX >= 0 and unit.orderY >= 0 and
      unit.orderX < world.width and unit.orderY < world.height then
      targetX, targetY = unit.orderX + 1, unit.orderY + 1
   end
   return {
      NonNegativeWord(unit.slot), UInt32(unit.hash), NonNegativeWord(unit.relation),
      NonNegativeWord(unit.role), NonNegativeWord(unit.x), NonNegativeWord(unit.y),
      NonNegativeWord(unit.hp), NonNegativeWord(unit.maxHp),
      NonNegativeWord(unit.goldCost), NonNegativeWord(unit.woodCost),
      NonNegativeWord(flags), NonNegativeWord(resourceKind),
      NonNegativeWord(attackRange), NonNegativeWord(sightRange),
      NonNegativeWord(unit.orderResource),
      unit.orderArgument ~= "" and StableHash32(unit.orderArgument) or 0,
      NonNegativeWord(goalIndex), NonNegativeWord(targetX), NonNegativeWord(targetY)
   }
end

local function AppendWords(destination, source)
   for _, word in ipairs(source) do destination[#destination + 1] = word end
end

local function ActionIdentity(action)
   return StableHash32(action.verb .. ":" .. (action.argument or ""))
end
local function ActionCosts(action)
   if action == nil then return 0, 0 end
   if action.verb == "train" or action.verb == "build-at" or
      action.verb == "upgrade-to" then
      local metadata = TypeMetadata(action.argument)
      return metadata.goldCost, metadata.woodCost
   end
   if action.verb == "research" then
      local upgrade = Upgrades[action.argument]
      if upgrade ~= nil then
         return Number(upgrade.Costs[1]), Number(upgrade.Costs[2])
      end
   end
   return 0, 0
end

local function ActionMetadata(world, action)
   if action == nil then return 0, 0, 0, 0 end
   local gold, wood = ActionCosts(action)
   local count = 0
   if action.verb == "train" or action.verb == "build-at" or
      action.verb == "upgrade-to" or action.verb == "unit-mode" then
      count = world.readyCounts[action.argument] or 0
   end
   return SEMANTIC_VERBS[action.verb] or 0, gold, wood, count
end


local function CompatibleDepot(worker, depot, playerIndex)
   return worker.role == 1 and worker.resourcesHeld > 0 and
      depot.owner == playerIndex and depot.depotReady and
      ((worker.carriedResourceId == RESOURCE_GOLD and depot.canStoreGold) or
       (worker.carriedResourceId == RESOURCE_WOOD and depot.canStoreWood))
end

local function HasCompatibleDepot(world, worker)
   for _, depot in ipairs(world.own) do
      if CompatibleDepot(worker, depot, world.playerIndex) then return true end
   end
   return false
end

local function ReturningOnResource(world, worker)
   return worker.role == 1 and worker.resourcesHeld > 0 and
      worker.currentAction == UNIT_ACTION_RESOURCE and HasCompatibleDepot(world, worker)
end

local function BusyProduction(actor)
   return actor.building and
      (actor.currentAction == UNIT_ACTION_BUILT or
       actor.currentAction == UNIT_ACTION_TRAIN or
       actor.currentAction == UNIT_ACTION_UPGRADE_TO or
       actor.currentAction == UNIT_ACTION_RESEARCH)
end

local function ProtectedHarvester(world, actor)
   return world.hasReadyDepot and world.activeHarvesters <= 1 and
      actor.role == 1 and actor.currentAction == UNIT_ACTION_RESOURCE
end

local function ActionsForActor(playerIndex, world, actor)
   local actions = {}
   local carrying = actor.role == 1 and actor.resourcesHeld > 0
   local canReturn = carrying and HasCompatibleDepot(world, actor)
   local harvesting = actor.role == 1 and actor.currentAction == UNIT_ACTION_RESOURCE
   if not harvesting then
      for _, action in ipairs(PRIMITIVE_ACTIONS) do
         local cancel = string.sub(action.verb, 1, 7) == "cancel-"
         if (not BusyProduction(actor) or cancel) and
            (actor.role == 1 or
             (action.verb ~= "resource" and action.verb ~= "resource-location")) and
            (action.verb ~= "stop" or not actor.idle) and
            (action.verb ~= "return-goods" or canReturn) then
            actions[#actions + 1] = action
         end
      end
   end
   if BusyProduction(actor) then return actions end
   world.catalog = world.catalog or AiActionCatalog(playerIndex)
   for _, entry in ipairs(world.catalog) do
      if entry.actor == actor.ident then
         local target = CATALOG_TARGETS[entry.verb]
         if target ~= nil and
            (not harvesting or
             (entry.verb == "build-at" and not ProtectedHarvester(world, actor))) and
            (entry.verb ~= "build-at" or actor.idle or harvesting) and
            (entry.verb ~= "train" or actor.idle) and
            ((entry.verb ~= "build-at" and entry.verb ~= "train") or
             AiCanProduceType(playerIndex, entry.argument)) then
            actions[#actions + 1] = {
               verb = entry.verb, argument = entry.argument, target = target
            }
         end
      end
   end
   return actions
end

local function ActorStillPresent(world, original)
   local actor = original and world.bySlot[original.slot]
   if actor ~= nil and actor.owner == world.playerIndex and
      actor.ident == original.ident then
      return actor
   end
   return nil
end

local function TargetStillPresent(world, original)
   local target = original and world.bySlot[original.slot]
   if target ~= nil and target.owner == original.owner and
      target.ident == original.ident then
      return target
   end
   return nil
end
local function OpeningWorker(world, actor)
   return actor ~= nil and actor.owner == world.playerIndex and
      actor.role == 1 and not world.hasHall
end

local function OpeningHallAction(action)
   return action ~= nil and action.verb == "build-at" and
      (action.argument == "unit-human-first-town-hall" or
       action.argument == "unit-orc-first-town-hall" or
       action.argument == "unit-human-town-hall" or
       action.argument == "unit-orc-town-hall")
end

local function GoldMines(world)
   local mines = {}
   for _, unit in ipairs(world.entities) do
      if unit.resourceKind == RESOURCE_GOLD then mines[#mines + 1] = unit end
   end
   return mines
end

local function HarvestableMine(unit)
   return unit.resourceKind == RESOURCE_GOLD and unit.hp > 0 and
      Number(GetUnitVariable(unit.slot, "ResourcesHeld")) > 0
end

local function NearGoldMine(mines, x, y)
   for _, mine in ipairs(mines) do
      if math.abs(x - mine.x) <= OPENING_MINE_RADIUS and
         math.abs(y - mine.y) <= OPENING_MINE_RADIUS then
         return true
      end
   end
   return false
end

local function NearestGoldMineDistance(mines, actor)
   local nearest
   for _, mine in ipairs(mines) do
      local distance = math.max(math.abs(actor.x - mine.x), math.abs(actor.y - mine.y))
      if nearest == nil or distance < nearest then nearest = distance end
   end
   return nearest
end

local function LocalOpeningSite(mines, actor, nearestMineDistance, x, y)
   return nearestMineDistance ~= nil and
      math.max(math.abs(actor.x - x), math.abs(actor.y - y)) <= nearestMineDistance + 8 and
      NearGoldMine(mines, x, y)
end

local function BuildSites(playerIndex, world, stage)
   local sites = stage.buildSites
   if sites ~= nil and sites.width == world.width and sites.height == world.height then
      return sites
   end
   sites = {width = world.width, height = world.height, xs = {}, byX = {}}
   for x = 0, world.width - 1 do
      local ys = {}
      for y = 0, world.height - 1 do
         if AiCanBuildAt(playerIndex, stage.actor.slot, stage.action.argument, {x, y}) then
            ys[#ys + 1] = y
         end
      end
      if #ys > 0 then
         sites.xs[#sites.xs + 1] = x
         sites.byX[x] = ys
      end
   end
   stage.buildSites = sites
   return sites
end

local function BuildSiteLegal(playerIndex, stage, x, y)
   return AiCanBuildAt(playerIndex, stage.actor.slot, stage.action.argument, {x, y})
end

local function ForestSites(world, stage)
   local sites = stage.forestSites
   if sites ~= nil and sites.width == world.width and sites.height == world.height then
      return sites, false
   end
   sites = {width = world.width, height = world.height, xs = {}, byX = {}}
   for x = 0, world.width - 1 do
      local ys = {}
      for y = 0, world.height - 1 do
         if GetTileTerrainHasFlag(x, y, "forest") then
            ys[#ys + 1] = y
         end
      end
      if #ys > 0 then
         sites.xs[#sites.xs + 1] = x
         sites.byX[x] = ys
      end
   end
   stage.forestSites = sites
   return sites, true
end

local function NewStage(stage, world)
   if stage == nil or stage.kind == "actor" then
      return {kind = "actor", page = stage and stage.page or 0}
   end
   if stage.openingBuild and world.hasHall then
      return {kind = "actor", page = 0}
   end
   local actor = ActorStillPresent(world, stage.actor)
   if actor == nil or ReturningOnResource(world, actor) or
      ProtectedHarvester(world, actor) then
      return {kind = "actor", page = 0}
   end
   stage.actor = actor
   if stage.kind ~= "action" and stage.action == nil then
      return {kind = "actor", page = 0}
   end
   return stage
end

local function PreferredCombatProducer(playerIndex, world, actor, catalog)
   if not world.hasHall or not actor.idle or not actor.depotReady then return false end
   for _, entry in ipairs(catalog) do
      if entry.actor == actor.ident and entry.verb == "train" and
         TypeMetadata(entry.argument).canAttack and
         AiCanProduceType(playerIndex, entry.argument) then
         return true
      end
   end
   return false
end

local function CommandArgument(action, target, scratch)
   if action.target == "entity" then
      if action.verb == "cast-unit" then
         scratch = scratch or {}
         scratch.spell, scratch.target = action.argument, target
         return scratch
      end
      return target
   end
   if action.target == "position" then
      if action.verb == "build-at" then
         scratch = scratch or {}
         scratch.type, scratch.x, scratch.y = action.argument, target[1], target[2]
         return scratch
      elseif action.verb == "cast-position" then
         scratch = scratch or {}
         scratch.spell, scratch.x, scratch.y = action.argument, target[1], target[2]
         return scratch
      end
      return target
   end
   return action.argument
end

-- A complete, single-command preview; publication still rechecks live state.
local function CanOfferCommand(playerIndex, probe, batch, action, target)
   probe.verb = action.verb
   probe.argument = CommandArgument(action, target, probe.argument)
   return AiCanPublishCommandBatch(playerIndex, batch)
end

-- Forest rows are sorted; test the closest row first but retain every legal
-- column. The Y here is context for X, never the Y chosen at the next stage.
local function NearestLegalForestY(playerIndex, stage, x, ys, fresh, probe, batch, position)
   local lo, hi = 1, #ys + 1
   while lo < hi do
      local mid = math.floor((lo + hi) / 2)
      if ys[mid] < stage.actor.y then lo = mid + 1 else hi = mid end
   end
   local below, above = lo - 1, lo
   while below >= 1 or above <= #ys do
      local useBelow = above > #ys or
         (below >= 1 and stage.actor.y - ys[below] <= ys[above] - stage.actor.y)
      local y
      if useBelow then y = ys[below]; below = below - 1
      else y = ys[above]; above = above + 1 end
      position[1], position[2] = x, y
      if (fresh or GetTileTerrainHasFlag(x, y, "forest")) and
         CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
         return y
      end
   end
end

local function EntityTargetAllowed(playerIndex, world, actor, action, entity)
   return world.bySlot[entity.slot] == entity and
      (action.verb ~= "resource" or
       (actor.role == 1 and HarvestableMine(entity))) and
      (action.verb ~= "return-goods" or CompatibleDepot(actor, entity, playerIndex))
end

local function ActionAvailable(playerIndex, world, actor, action, probe, batch, position)
   probe.verb, probe.argument = action.verb, nil
   if action.target == "none" then
      return CanOfferCommand(playerIndex, probe, batch, action, nil)
   end
   if action.target == "entity" then
      for _, entity in ipairs(world.entities) do
         if EntityTargetAllowed(playerIndex, world, actor, action, entity) and
            CanOfferCommand(playerIndex, probe, batch, action, entity.slot) then
            return true
         end
      end
      return false
   end
   -- Coordinate-sensitive build and spell actions are generated by engine
   -- metadata. The x stage checks actual positions; scanning every map tile
   -- here for every catalog entry duplicates that expensive search.
   if action.verb == "build-at" then
      return (actor.idle or actor.currentAction == UNIT_ACTION_RESOURCE) and
         AiCanProduceType(playerIndex, action.argument)
   end
   if action.verb == "cast-position" then return true end
   if action.verb == "resource-location" then
      if world.firstForest == nil then
         world.firstForest = false
         for x = 0, world.width - 1 do
            if world.firstForest then break end
            for y = 0, world.height - 1 do
               if GetTileTerrainHasFlag(x, y, "forest") then
                  world.firstForest = {x, y}
                  break
               end
            end
         end
      end
      if not world.firstForest then return false end
      position[1], position[2] = world.firstForest[1], world.firstForest[2]
      return CanOfferCommand(playerIndex, probe, batch, action, position)
   end
   -- Movement, patrol, explore, attack-ground, and unload depend on actor
   -- capability rather than which on-map coordinate is supplied.
   position[1], position[2] = actor.x, actor.y
   return CanOfferCommand(playerIndex, probe, batch, action, position)
end
-- Both actor eligibility and the next action menu use the same preflight.
-- The mask records verbs offered at the action stage (before target selection).
local function OfferedActionsForActor(playerIndex, world, actor, keepActions)
   local actions = ActionsForActor(playerIndex, world, actor)
   local probe = {actor = actor.slot}
   local batch, position = {probe}, {actor.x, actor.y}
   local mask, count = 0, 0
   for _, action in ipairs(actions) do
      if ActionAvailable(playerIndex, world, actor, action, probe, batch, position) then
         local verbId = assert(SEMANTIC_VERBS[action.verb], "unknown offered action verb")
         local bit = 2 ^ (verbId - 1)
         if mask % (2 * bit) < bit then mask = mask + bit end
         if keepActions then
            count = count + 1
            actions[count] = action
         end
      end
   end
   if keepActions then
      for index = count + 1, #actions do actions[index] = nil end
   end
   return mask, actions
end


local function StageOptions(playerIndex, world, stage)
   local options = {}
   local actorIndex = stage.actor and stage.actor.entityIndex or 0
   local actionHash = stage.action and ActionIdentity(stage.action) or 0
   local probe, batch, position
   if stage.kind ~= "actor" and stage.kind ~= "action" then
      probe = {actor = stage.actor.slot}
      batch = {probe}
      if stage.kind ~= "entity" then position = {0, 0} end
   end
   if stage.kind == "actor" then
      world.catalog = AiActionCatalog(playerIndex)
      local catalog = world.hasHall and world.catalog
      for _, actor in ipairs(world.own) do
         if actor.slot ~= world.openingBuilder and
            not ReturningOnResource(world, actor) and
            not ProtectedHarvester(world, actor) then
            local verbMask = OfferedActionsForActor(playerIndex, world, actor, false)
            if verbMask ~= 0 then
               options[#options + 1] = {
                  kind = KIND_ACTOR, actor = actor.entityIndex, value = actor,
                  hash = actor.hash, offeredVerbMask = verbMask, preferred =
                     (OpeningWorker(world, actor) or
                      (actor.role == 1 and actor.idle and world.hasReadyDepot and
                       world.activeHarvesters < 2) or
                      (catalog and PreferredCombatProducer(playerIndex, world, actor, catalog))) and 1 or 0
               }
            end
         end
      end
   elseif stage.kind == "action" then
      local _, actions = OfferedActionsForActor(playerIndex, world, stage.actor, true)
      for _, action in ipairs(actions) do
         options[#options + 1] = {
            kind = KIND_ACTION, actor = actorIndex, value = action,
            hash = ActionIdentity(action),
            preferred = (OpeningWorker(world, stage.actor) and OpeningHallAction(action) or
               (stage.actor.role == 1 and stage.actor.idle and world.hasReadyDepot and
                world.activeHarvesters < 2 and
                (action.verb == "resource" or action.verb == "resource-location")) or
               (world.hasHall and action.verb == "train" and stage.actor.idle and
                stage.actor.depotReady and TypeMetadata(action.argument).canAttack)) and 1 or 0
         }
      end
   elseif stage.kind == "entity" then
      for _, entity in ipairs(world.entities) do
         if EntityTargetAllowed(playerIndex, world, stage.actor, stage.action, entity) and
            CanOfferCommand(playerIndex, probe, batch, stage.action, entity.slot) then
            options[#options + 1] = {
               kind = KIND_ENTITY, actor = actorIndex, target = entity.entityIndex,
               hash = actionHash, value = entity
            }
         end
      end
   elseif stage.kind == "x" then
      if stage.action.verb == "build-at" then
         local sites = BuildSites(playerIndex, world, stage)
         local mines = stage.openingBuild and GoldMines(world) or nil
         local nearestMineDistance = mines and NearestGoldMineDistance(mines, stage.actor)
         for _, x in ipairs(sites.xs) do
            local legal, preferred = false, false
            for _, y in ipairs(sites.byX[x]) do
               position[1], position[2] = x, y
               if BuildSiteLegal(playerIndex, stage, x, y) and
                  CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
                  legal = true
                  if mines and LocalOpeningSite(mines, stage.actor, nearestMineDistance, x, y) then
                     preferred = true
                  end
                  if not mines or preferred then break end
               end
            end
            if legal then
               options[#options + 1] = {
                  kind = KIND_X, actor = actorIndex, hash = actionHash,
                  x = x, value = x, preferred = preferred and 2 or 0
               }
            end
         end
      elseif stage.action.verb == "resource-location" then
         if stage.actor.role == 1 then
            local sites, fresh = ForestSites(world, stage)
            for _, x in ipairs(sites.xs) do
               local y = NearestLegalForestY(playerIndex, stage, x, sites.byX[x],
                  fresh, probe, batch, position)
               if y ~= nil then
                  options[#options + 1] = {
                     kind = KIND_X, actor = actorIndex, hash = actionHash,
                     x = x, y = y, value = x
                  }
               end
            end
         end
      elseif stage.action.verb == "cast-position" then
         for x = 0, world.width - 1 do
            position[1] = x
            local legal = false
            for y = 0, world.height - 1 do
               position[2] = y
               if CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
                  legal = true
                  break
               end
            end
            if legal then
               options[#options + 1] = {
                  kind = KIND_X, actor = actorIndex, hash = actionHash,
                  x = x, value = x
               }
            end
         end
      else
         for x = 0, world.width - 1 do
            options[#options + 1] = {
               kind = KIND_X, actor = actorIndex, hash = actionHash,
               x = x, value = x
            }
         end
      end
   elseif stage.kind == "y" then
      position[1] = stage.x
      if stage.action.verb == "build-at" then
         local ys = BuildSites(playerIndex, world, stage).byX[stage.x] or {}
         local mines = stage.openingBuild and GoldMines(world) or nil
         local nearestMineDistance = mines and NearestGoldMineDistance(mines, stage.actor)
         for _, y in ipairs(ys) do
            position[2] = y
            if BuildSiteLegal(playerIndex, stage, stage.x, y) and
               CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
               options[#options + 1] = {
                  kind = KIND_Y, actor = actorIndex, hash = actionHash,
                  x = stage.x, y = y, value = y,
                  preferred = mines and
                     LocalOpeningSite(mines, stage.actor, nearestMineDistance, stage.x, y)
                     and 2 or 0
               }
            end
         end
      elseif stage.action.verb == "resource-location" then
         if stage.actor.role == 1 then
            for _, y in ipairs(ForestSites(world, stage).byX[stage.x] or {}) do
               position[2] = y
               if GetTileTerrainHasFlag(stage.x, y, "forest") and
                  CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
                  options[#options + 1] = {
                     kind = KIND_Y, actor = actorIndex, hash = actionHash,
                     x = stage.x, y = y, value = y
                  }
               end
            end
         end
      else
         for y = 0, world.height - 1 do
            position[2] = y
            if CanOfferCommand(playerIndex, probe, batch, stage.action, position) then
               options[#options + 1] = {
                  kind = KIND_Y, actor = actorIndex, hash = actionHash,
                  x = stage.x, y = y, value = y
               }
            end
         end
      end
   end
   local verb, gold, wood, count = ActionMetadata(world, stage.action)
   if stage.kind ~= "actor" then
      for _, option in ipairs(options) do
         option.verbId, option.goldCost, option.woodCost, option.ownedCount =
            verb, gold, wood, count
         if stage.kind == "action" then
            option.verbId, option.goldCost, option.woodCost, option.ownedCount =
               ActionMetadata(world, option.value)
         end
      end
   end
   return options
end

-- Word 13 is the action-menu verb bitset only for root actor choices;
-- wait, page, and every downstream-stage candidate publish zero.
local function CandidateWords(option)
   return {
      NonNegativeWord(option.kind), NonNegativeWord(option.actor),
      NonNegativeWord(option.target), UInt32(option.hash),
      NonNegativeWord(option.x), NonNegativeWord(option.y),
      option.preferred or 0, NonNegativeWord(option.verbId),
      NonNegativeWord(option.goldCost), NonNegativeWord(option.woodCost),
      NonNegativeWord(option.ownedCount), 0,
      NonNegativeWord(option.offeredVerbMask)
   }
end

local function StageCandidates(playerIndex, world, stage)
   local options = StageOptions(playerIndex, world, stage)
   local maxCandidates = math.floor((MAX_STATE_WORDS - 22 - 19 * #world.entities) / 13)
   if maxCandidates < 1 or (maxCandidates == 1 and #options > 0) or
      (maxCandidates == 2 and #options > 1) then
      error("v5 observation cannot represent all entities and paged choices")
   end
   local pageSize = math.max(1, math.min(MAX_PAGE_CHOICES, maxCandidates - 3))
   local forwardOnly = maxCandidates == 3
   local lastPage = math.max(0, math.ceil(#options / pageSize) - 1)
   stage.page = math.max(0, math.min(stage.page or 0, lastPage))
   local plans = {{kind = KIND_WAIT}}
   local records = {CandidateWords(plans[1])}
   local first = stage.page * pageSize + 1
   for index = first, math.min(first + pageSize - 1, #options) do
      local option = options[index]
      plans[#plans + 1], records[#records + 1] = option, CandidateWords(option)
   end
   if stage.page > 0 and not forwardOnly then
      local previous = {kind = KIND_PAGE, actor = stage.actor and stage.actor.entityIndex,
         hash = stage.action and ActionIdentity(stage.action),
         x = stage.page, value = stage.page - 1}
      plans[#plans + 1], records[#records + 1] = previous, CandidateWords(previous)
   end
   if stage.page < lastPage or (forwardOnly and lastPage > 0) then
      local destination = stage.page < lastPage and stage.page + 1 or 0
      local nextPage = {kind = KIND_PAGE, actor = stage.actor and stage.actor.entityIndex,
         hash = stage.action and ActionIdentity(stage.action),
         x = destination + 1, value = destination}
      plans[#plans + 1], records[#records + 1] = nextPage, CandidateWords(nextPage)
   end
   return records, plans
end

local function PlayerTotals(playerIndex, name, resource)
   if resource ~= nil then
      return NonNegativeWord(GetPlayerData(playerIndex, name, resource))
   end
   return NonNegativeWord(GetPlayerData(playerIndex, name))
end

local function AccrueReward(playerIndex, components)
   local deferred = stratagus.gameData.AIState.war1gusDeferredReward
   local accrued = deferred[playerIndex] or {
      enemyProgress = 0, ownLoss = 0, time = 0, terminal = 0
   }
   accrued.enemyProgress = accrued.enemyProgress + components.enemyProgress
   accrued.ownLoss = accrued.ownLoss + components.ownLoss
   accrued.time = accrued.time + components.time
   accrued.terminal = accrued.terminal + components.terminal
   deferred[playerIndex] = accrued
end

local function BuildObservation(playerIndex, world, stage, terminal)
   local components, ownAsset, enemyAsset = RewardComponents(playerIndex, world, terminal)
   local aiState = stratagus.gameData.AIState
   local deferred = aiState.war1gusDeferredReward
   if deferred == nil then
      deferred = {}
      aiState.war1gusDeferredReward = deferred
   end
   local records, plans = {}, {}
   if stage ~= nil then
      records, plans = StageCandidates(playerIndex, world, stage)
   end
   if stage ~= nil and stage.kind ~= "actor" then
      AccrueReward(playerIndex, components)
      components.enemyProgress, components.ownLoss = 0, 0
      components.time, components.terminal, components.total = 0, 0, 0
   else
      local accrued = deferred[playerIndex]
      if accrued ~= nil then
         components.enemyProgress = components.enemyProgress + accrued.enemyProgress
         components.ownLoss = components.ownLoss + accrued.ownLoss
         components.time = components.time + accrued.time
         components.terminal = components.terminal + accrued.terminal
      end
      deferred[playerIndex] = nil
      local penalties = aiState.war1gusRejectionPenalty
      if penalties ~= nil then
         components.time = components.time + (penalties[playerIndex] or 0)
         penalties[playerIndex] = nil
      end
      components.total = ClampReward(components.enemyProgress + components.ownLoss +
         components.time + components.terminal)
   end
   local raceId = GetPlayerData(playerIndex, "RaceName") == race1 and 0 or 1
   local state = {
      5, NonNegativeWord(playerIndex), NonNegativeWord(raceId),
      NonNegativeWord(GameCycle), NonNegativeWord(world.gold), NonNegativeWord(world.wood),
      NonNegativeWord(world.supply), NonNegativeWord(world.demand),
      NonNegativeWord(world.width), NonNegativeWord(world.height),
      NonNegativeWord(#world.entities), NonNegativeWord(#records),
      NonNegativeWord(Round(ownAsset)), NonNegativeWord(Round(enemyAsset)),
      PlayerTotals(playerIndex, "TotalResources", "gold"),
      PlayerTotals(playerIndex, "TotalResources", "wood"),
      PlayerTotals(playerIndex, "TotalKills"), PlayerTotals(playerIndex, "TotalRazings"),
      UInt32(components.enemyProgress), UInt32(components.ownLoss),
      UInt32(components.time), UInt32(components.terminal)
   }
   if VERBOSE_LOGGING and stage ~= nil and stage.kind == "actor" then
      War1gusAiLog("war1gus-ai.outcomes", {
         {name = "player", value = tostring(playerIndex)},
         {name = "observation_cycle", value = tostring(GameCycle)},
         {name = "total_resources_gold", value = tostring(GetPlayerData(playerIndex, "TotalResources", "gold"))},
         {name = "total_resources_wood", value = tostring(GetPlayerData(playerIndex, "TotalResources", "wood"))},
         {name = "trained_units", value = tostring(GetPlayerData(playerIndex, "TrainedUnits"))},
         {name = "completed_buildings", value = tostring(GetPlayerData(playerIndex, "CompletedBuildings"))},
         {name = "total_kills", value = tostring(GetPlayerData(playerIndex, "TotalKills"))},
         {name = "total_razings", value = tostring(GetPlayerData(playerIndex, "TotalRazings"))},
         {name = "total_enemy_asset_damage", value = tostring(GetPlayerData(playerIndex, "TotalEnemyAssetDamage"))}
      })
   end
   for _, entity in ipairs(world.entities) do AppendWords(state, EntityWords(entity, world)) end
   for _, record in ipairs(records) do AppendWords(state, record) end
   return state, plans, components
end

-- CurrentAction is the engine's current order ordinal; no Lua order-target
-- inspection API exists, so pair it with position over successive actor stages.
local function LogWorkerOrders(playerIndex, sequence, world)
   if not VERBOSE_LOGGING then return end
   for _, worker in ipairs(world.ownAssets) do
      if worker.role == 1 then
         War1gusAiLog("war1gus-ai.worker-order", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(sequence)},
            {name = "cycle", value = tostring(GameCycle)},
            {name = "actor", value = tostring(worker.slot)},
            {name = "actor_ident", value = JsonString(worker.ident)},
            {name = "current_action", value = tostring(worker.currentAction)},
            {name = "idle", value = tostring(worker.idle)},
            {name = "x", value = tostring(worker.x)},
            {name = "y", value = tostring(worker.y)},
            {name = "hp", value = tostring(worker.hp)},
            {name = "resource_phase", value = tostring(worker.resourcePhase)},
            {name = "resources_held", value = tostring(worker.resourcesHeld)},
            {name = "carried_resource_id", value = tostring(worker.carriedResourceId)},
            {name = "gold", value = tostring(world.gold)},
            {name = "wood", value = tostring(world.wood)},
            {name = "supply", value = tostring(world.supply)},
            {name = "demand", value = tostring(world.demand)}
         })
      end
   end
   for _, building in ipairs(world.ownAssets) do
      if building.building then
         War1gusAiLog("war1gus-ai.construction", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(sequence)},
            {name = "cycle", value = tostring(GameCycle)},
            {name = "actor", value = tostring(building.slot)},
            {name = "actor_ident", value = JsonString(building.ident)},
            {name = "current_action", value = tostring(Number(GetUnitVariable(building.slot, "CurrentAction")))},
            {name = "x", value = tostring(building.x)},
            {name = "y", value = tostring(building.y)},
            {name = "hp", value = tostring(building.hp)},
            {name = "max_hp", value = tostring(building.maxHp)}
         })
      end
   end
end

function War1gusAiFinalState(playerIndex, terminal)
   local world = NewWorldSnapshot(playerIndex)
   return BuildObservation(playerIndex, world, nil, terminal or TerminalOutcome(playerIndex))
end

function War1gusAiTerminalReward(playerIndex, state)
   if type(state) ~= "table" then state = War1gusAiFinalState(playerIndex) end
   return ClampReward(Signed32(state[STATE_REWARD_ENEMY_PROGRESS]) +
      Signed32(state[STATE_REWARD_OWN_LOSS]) + Signed32(state[STATE_REWARD_TIME]) +
      Signed32(state[STATE_REWARD_TERMINAL]))
end

local function IsEnded(playerIndex)
   return stratagus.gameData.AIState.war1gusAiEnded[playerIndex] == true
end

local function EndPlayer(playerIndex, terminal)
   if IsEnded(playerIndex) then return end
   local server = stratagus.gameData.War1gusAiServer
   local pending = server and server.pending[playerIndex]
   if pending ~= nil then
      War1gusAiLog("war1gus-ai.discard", {
         {name = "player", value = tostring(playerIndex)},
         {name = "sequence", value = tostring(pending.sequence)},
         {name = "observation_cycle", value = tostring(pending.cycle)},
         {name = "response_cycle", value = tostring(GameCycle)},
         {name = "reason", value = JsonString("terminal")}
      })
   end
   local state = War1gusAiFinalState(playerIndex, terminal)
   local reward = War1gusAiTerminalReward(playerIndex, state)
   War1gusAiLog("war1gus-ai.reward", {
      {name = "player", value = tostring(playerIndex)},
      {name = "enemy_progress", value = tostring(Signed32(state[STATE_REWARD_ENEMY_PROGRESS]))},
      {name = "own_loss", value = tostring(Signed32(state[STATE_REWARD_OWN_LOSS]))},
      {name = "time", value = tostring(Signed32(state[STATE_REWARD_TIME]))},
      {name = "terminal", value = tostring(Signed32(state[STATE_REWARD_TERMINAL]))},
      {name = "total", value = tostring(reward)}
   })
   EndWar1gusAiProcessor(playerIndex, reward, state)
   War1gusAiLog("war1gus-ai.lifecycle", {
      {name = "player", value = tostring(playerIndex)},
      {name = "event", value = JsonString(terminal)},
      {name = "reward", value = tostring(reward)}
   })
end
-- The curriculum terminal trigger can fire after teacher takeover, when this
-- callback no longer runs the model branch. Reuse the idempotent reward/end path.
function War1gusAiFinishPlayer(playerIndex, outcome)
   EndPlayer(playerIndex, outcome)
end

local function FinalizeEndedPlayers()
   local server = stratagus.gameData.War1gusAiServer
   if server == nil then return end
   local playerIndexes = {}
   for playerIndex, _ in pairs(server.handles) do
      playerIndexes[#playerIndexes + 1] = playerIndex
   end
   for _, playerIndex in ipairs(playerIndexes) do
      local terminal = TerminalOutcome(playerIndex)
      if terminal ~= nil then EndPlayer(playerIndex, terminal) end
   end
end


local function PublishSelection(playerIndex, sequence, stage, target, world)
   local actor = ActorStillPresent(world, stage.actor)
   if actor == nil or (BusyProduction(actor) and
      string.sub(stage.action.verb, 1, 7) ~= "cancel-") then
      return false, "stale-actor"
   end
   if actor.role == 1 and actor.resourcesHeld > 0 and
      actor.currentAction == UNIT_ACTION_RESOURCE and
      HasCompatibleDepot(world, actor) then
      return false, "stale-actor"
   end
   if actor.role == 1 and actor.currentAction == UNIT_ACTION_RESOURCE and
      (stage.action.verb ~= "build-at" or ProtectedHarvester(world, actor)) then
      return false, "stale-actor"
   end
   if (stage.action.verb == "build-at" or stage.action.verb == "train") and
      not AiCanProduceType(playerIndex, stage.action.argument) then
      return false, "stale-action"
   end
   if stage.action.verb == "build-at" then
      if not (actor.idle or actor.currentAction == UNIT_ACTION_RESOURCE) then
         return false, "stale-actor"
      end
      if not BuildSiteLegal(playerIndex, stage, target[1], target[2]) then
         return false, "stale-target"
      end
   elseif stage.action.verb == "train" and not actor.idle then
      return false, "stale-actor"
   elseif stage.action.verb == "return-goods" and
      (actor.role ~= 1 or actor.resourcesHeld == 0) then
      return false, "stale-actor"
   end
   if (stage.action.verb == "resource" or stage.action.verb == "resource-location")
      and actor.role ~= 1 then
      return false, "invalid-harvester"
   end
   if stage.action.verb == "resource-location" and
      not GetTileTerrainHasFlag(target[1], target[2], "forest") then
      return false, "stale-target"
   end
   if stage.action.target == "entity" then
      local entity = TargetStillPresent(world, target)
      if entity == nil then return false, "stale-target" end
      if stage.action.verb == "resource" and not HarvestableMine(entity) then
         return false, "stale-target"
      end
      if stage.action.verb == "return-goods" and
         not CompatibleDepot(actor, entity, playerIndex) then
         return false, "stale-target"
      end
      target = entity.slot
   end
   local command = {
      actor = actor.slot, verb = stage.action.verb,
      argument = CommandArgument(stage.action, target)
   }
   local actorAction, actorIdle, actorX, actorY
   if VERBOSE_LOGGING then
      actorAction = Number(GetUnitVariable(actor.slot, "CurrentAction"))
      actorIdle = GetUnitVariable(actor.slot, "Idle")
      actorX = Number(GetUnitVariable(actor.slot, "PosX"))
      actorY = Number(GetUnitVariable(actor.slot, "PosY"))
   end
   local published = AiPublishCommandBatch(playerIndex, sequence, {command})
   if VERBOSE_LOGGING then
      local argument = command.argument
      local argumentKind = type(argument)
      local product = command.verb == "build-at" or command.verb == "train"
         or command.verb == "upgrade-to"
      local metadata = product and TypeMetadata(stage.action.argument) or nil
      local fields = {
         {name = "player", value = tostring(playerIndex)},
         {name = "sequence", value = tostring(sequence)},
         {name = "cycle", value = tostring(GameCycle)},
         {name = "actor", value = tostring(actor.slot)},
         {name = "actor_ident", value = JsonString(actor.ident)},
         {name = "actor_current_action", value = tostring(actorAction)},
         {name = "actor_idle", value = tostring(actorIdle)},
         {name = "actor_x", value = tostring(actorX)},
         {name = "actor_y", value = tostring(actorY)},
         {name = "actor_resources_held", value = tostring(actor.resourcesHeld or 0)},
         {name = "verb", value = JsonString(command.verb)},
         {name = "argument_kind", value = JsonString(argumentKind)},
         {name = "argument_value", value = argumentKind == "string" and JsonString(argument) or
            argumentKind == "number" and tostring(argument) or "null"},
         {name = "argument_type", value = argumentKind == "table" and argument.type and JsonString(argument.type) or
            product and JsonString(stage.action.argument) or "null"},
         {name = "argument_spell", value = argumentKind == "table" and argument.spell and JsonString(argument.spell) or
            (command.verb == "cast-self" and JsonString(stage.action.argument) or "null")},
         {name = "argument_target", value = argumentKind == "table" and argument.target and tostring(argument.target) or
            (stage.action.target == "entity" and tostring(argument) or "null")},
         {name = "argument_x", value = argumentKind == "table" and tostring(argument.x or argument[1] or "null") or "null"},
         {name = "argument_y", value = argumentKind == "table" and tostring(argument.y or argument[2] or "null") or "null"},
         {name = "gold", value = tostring(world.gold)},
         {name = "wood", value = tostring(world.wood)},
         {name = "supply", value = tostring(world.supply)},
         {name = "demand", value = tostring(world.demand)},
         {name = "cost_gold", value = metadata and tostring(metadata.goldCost) or "null"},
         {name = "cost_wood", value = metadata and tostring(metadata.woodCost) or "null"},
         {name = "production_preflight", value = (command.verb == "build-at" or command.verb == "train") and "true" or "null"},
         {name = "build_site_preflight", value = command.verb == "build-at" and "true" or "null"},
         {name = "published", value = tostring(published)}
      }
      War1gusAiLog("war1gus-ai.publish", fields)
   end
   if published then
      if stage.openingBuild then
         local mines = GoldMines(world)
         if LocalOpeningSite(mines, actor,
            NearestGoldMineDistance(mines, actor), target[1], target[2]) then
            local aiState = stratagus.gameData.AIState
            aiState.war1gusOpeningBuilders = aiState.war1gusOpeningBuilders or {}
            aiState.war1gusOpeningBuilders[playerIndex] = {
               slot = actor.slot, type = stage.action.argument, cycle = GameCycle
            }
         end
      end
      return true
   end
   return false, "publication-rejected"
end

local function NextStage(playerIndex, stage, choice, sequence, world)
   if choice.kind == KIND_WAIT then return nil, true, true end
   if choice.kind == KIND_PAGE then
      stage.page = choice.value
      return stage, false, true
   end
   if stage.kind == "actor" and choice.kind == KIND_ACTOR then
      local actor = ActorStillPresent(world, choice.value)
      if actor == nil or actor.slot == world.openingBuilder or
         ReturningOnResource(world, actor) or ProtectedHarvester(world, actor) then
         return nil, false, false
      end
      -- Synchronous selection retains the just-enumerated mask; an async reply
      -- must preflight the actor against its new world snapshot.
      local verbMask = (actor == choice.value and choice.offeredVerbMask)
         or OfferedActionsForActor(playerIndex, world, actor, false)
      if verbMask == 0 then return nil, false, false end
      return {kind = "action", actor = actor, page = 0}, false, true
   end
   if stage.kind == "action" and choice.kind == KIND_ACTION then
      local action = choice.value
      local nextStage = {
         kind = action.target, actor = stage.actor, action = action, page = 0,
         openingBuild = OpeningWorker(world, stage.actor) and OpeningHallAction(action)
      }
      if action.target == "position" then nextStage.kind = "x" end
      if action.target == "none" then
         local accepted, reason = PublishSelection(playerIndex, sequence, nextStage, nil, world)
         return nil, true, accepted, reason
      end
      return nextStage, false, true
   end
   if stage.kind == "entity" and choice.kind == KIND_ENTITY then
      local accepted, reason = PublishSelection(playerIndex, sequence, stage, choice.value, world)
      return nil, true, accepted, reason
   end
   if stage.kind == "x" and choice.kind == KIND_X then
      if stage.action.verb == "build-at" then
         local ys = BuildSites(playerIndex, world, stage).byX[choice.value] or {}
         local legal = false
         for _, y in ipairs(ys) do
            if BuildSiteLegal(playerIndex, stage, choice.value, y) then
               legal = true
               break
            end
         end
         if not legal then return nil, false, false end
      end
      if stage.action.verb == "resource-location" then
         local legal = false
         for _, y in ipairs(ForestSites(world, stage).byX[choice.value] or {}) do
            if GetTileTerrainHasFlag(choice.value, y, "forest") then
               legal = true
               break
            end
         end
         if not legal then return nil, false, false end
      end
      return {kind = "y", actor = stage.actor, action = stage.action,
         openingBuild = stage.openingBuild, buildSites = stage.buildSites,
         forestSites = stage.forestSites,
         x = choice.value, page = 0}, false, true
   end
   if stage.kind == "y" and choice.kind == KIND_Y then
      local accepted, reason = PublishSelection(playerIndex, sequence, stage,
         {stage.x, choice.value}, world)
      return nil, true, accepted, reason
   end
   return nil, false, false
end

local function LogReward(playerIndex, components)
   if not VERBOSE_LOGGING then return end
   War1gusAiLog("war1gus-ai.reward", {
      {name = "player", value = tostring(playerIndex)},
      {name = "enemy_progress", value = tostring(components.enemyProgress)},
      {name = "own_loss", value = tostring(components.ownLoss)},
      {name = "time", value = tostring(components.time)},
      {name = "terminal", value = tostring(components.terminal)},
      {name = "total", value = tostring(components.total)}
   })
end


local function DemonstrationArgument(action, argument)
   if action.verb == "build-at" then
      return type(argument) == "table" and argument.type
   end
   if action.verb == "cast-position" or action.verb == "cast-unit" then
      return type(argument) == "table" and argument.spell
   end
   if action.target == "none" then return argument end
   return nil
end

local function DemonstrationCoordinates(action, argument)
   if type(argument) ~= "table" then return nil, nil end
   if action.verb == "build-at" or action.verb == "cast-position" then
      return argument.x, argument.y
   end
   return argument[1], argument[2]
end

local function DemonstrationChoice(stage, option, command)
   if stage.kind == "actor" then
      return option.kind == KIND_ACTOR and option.value.slot == command.actor
   end
   if stage.kind == "action" then
      return option.kind == KIND_ACTION and option.value.verb == command.verb and
         option.value.argument == DemonstrationArgument(option.value, command.argument)
   end
   if stage.kind == "entity" then
      local target = stage.action.verb == "cast-unit" and
         type(command.argument) == "table" and command.argument.target or command.argument
      return option.kind == KIND_ENTITY and option.value.slot == target
   end
   local x, y = DemonstrationCoordinates(stage.action, command.argument)
   if stage.kind == "x" then return option.kind == KIND_X and option.value == x end
   if stage.kind == "y" then return option.kind == KIND_Y and option.value == y end
   return false
end

local function DemonstrationCommandJson(command)
   if command.verb == "wait" then return "{\"verb\":\"wait\"}" end
   local fields = {"\"actor\":" .. tostring(command.actor),
      "\"verb\":" .. JsonString(command.verb)}
   local argument = command.argument
   if type(argument) == "string" then
      fields[#fields + 1] = "\"argument\":" .. JsonString(argument)
   elseif type(argument) == "number" then
      fields[#fields + 1] = "\"argument\":" .. tostring(argument)
   elseif type(argument) == "table" then
      if argument[1] ~= nil and argument[2] ~= nil then
         fields[#fields + 1] = "\"argument\":[" ..
            tostring(argument[1]) .. "," .. tostring(argument[2]) .. "]"
      else
         local parts = {}
         for _, key in ipairs({"type", "spell", "target", "x", "y"}) do
            local value = argument[key]
            if value ~= nil then
               parts[#parts + 1] = JsonString(key) .. ":" ..
                  (type(value) == "string" and JsonString(value) or tostring(value))
            end
         end
         fields[#fields + 1] = "\"argument\":{" .. table.concat(parts, ",") .. "}"
      end
   end
   return "{" .. table.concat(fields, ",") .. "}"
end

local function NextDemonstrationSequence(playerIndex)
   local aiState = stratagus.gameData.AIState
   aiState.war1gusDemonstrationSequence = aiState.war1gusDemonstrationSequence or {}
   local sequences = aiState.war1gusDemonstrationSequence
   local sequence = sequences[playerIndex] or 0
   sequences[playerIndex] = (sequence + 1) % UINT32_MODULUS
   return sequence
end

local function LogDemonstrationLabel(label, cycle, commandJson, demonstrationId)
   War1gusAiLog("war1gus-ai.demonstration", {
      {name = "state", value = "[" .. table.concat(label.state, ",") .. "]"},
      {name = "selected", value = tostring(label.selected)},
      {name = "stage", value = JsonString(label.stage)},
      {name = "cycle", value = tostring(cycle)},
      {name = "command", value = commandJson},
      {name = "demonstration_id", value = JsonString(demonstrationId)}
   })
end

-- Called by the same DefineAi callback as inference, once per decision tick.
-- A teacher intention survives between stages; labels only become evidence
-- after the final stage actually publishes the command.
local function TeacherStep(playerIndex)
   local propose, notify = War1gusAiTeacherProposal, War1gusAiTeacherEvent
   if type(propose) ~= "function" or type(notify) ~= "function" then return end
   local aiState = stratagus.gameData.AIState
   aiState.war1gusTeacherSelections = aiState.war1gusTeacherSelections or {}
   local selections = aiState.war1gusTeacherSelections
   local selection = selections[playerIndex]
   local world = NewWorldSnapshot(playerIndex)
   local previousStage = selection and selection.stage
   local stage = NewStage(previousStage, world)
   local function abort(reason)
      if selection then
         notify("publication", playerIndex, selection.command, selection.cycle,
            selection.id, false, reason)
      end
      selections[playerIndex] = nil
   end
   if TerminalOutcome(playerIndex) ~= nil then
      abort("terminal")
      return
   end
   if previousStage and previousStage.kind ~= "actor" and stage.kind == "actor" then
      abort("stale-selection")
      return
   end
   if selection == nil then
      local command = propose(playerIndex)
      if command == nil then
         local state = BuildObservation(playerIndex, world, stage, nil)
         local cycle, sequence = GameCycle, NextDemonstrationSequence(playerIndex)
         local id = tostring(playerIndex) .. ":" .. tostring(cycle) .. ":" .. tostring(sequence)
         local wait = {verb = "wait"}
         if notify("wait", playerIndex, wait, cycle, id, true, "pending", id) then
            LogDemonstrationLabel({state = state, selected = 0, stage = "actor"},
               cycle, DemonstrationCommandJson(wait), id)
         end
         return
      end
      local cycle, sequence = GameCycle, NextDemonstrationSequence(playerIndex)
      selection = {command = command, stage = stage, cycle = cycle,
         sequence = sequence, id = tostring(playerIndex) .. ":" ..
            tostring(cycle) .. ":" .. tostring(sequence),
         labels = {}, visitedPages = {}}
      selections[playerIndex] = selection
      notify("attempt", playerIndex, command, cycle, selection.id, true, "selected")
   end
   local state, plans = BuildObservation(playerIndex, world, stage, nil)
   local selected
   for index = 2, #plans do
      if DemonstrationChoice(stage, plans[index], selection.command) then
         selected = index
         break
      end
   end
   if selected == nil then
      local pageKey = stage.kind .. ":" .. tostring(stage.page)
      if selection.visitedPages[pageKey] then
         abort("command-not-in-catalog")
         return
      end
      selection.visitedPages[pageKey] = true
      for index = 2, #plans do
         if plans[index].kind == KIND_PAGE and
            plans[index].value == stage.page + 1 then
            selected = index
            break
         end
      end
      if selected == nil then
         abort("command-not-in-catalog")
         return
      end
   end
   selection.labels[#selection.labels + 1] = {
      state = state, selected = selected - 1, stage = stage.kind, cycle = GameCycle
   }
   local nextStage, completed, accepted, reason =
      NextStage(playerIndex, stage, plans[selected], selection.sequence, world)
   if not accepted then
      abort(reason or "stale-selection")
      return
   end
   if completed then
      notify("publication", playerIndex, selection.command, selection.cycle,
         selection.id, true, "published", selection.id)
      local commandJson = DemonstrationCommandJson(selection.command)
      for _, label in ipairs(selection.labels) do
         LogDemonstrationLabel(label, label.cycle, commandJson, selection.id)
      end
      selections[playerIndex] = nil
   else
      selection.stage = nextStage
   end
end

function War1gusAI()
   if not AiExternalDecisionAuthority() then return end
   local playerIndex = AiPlayer()
   local prefix, prefixWorld, prefixStage
   if COLLECT_DEMONSTRATIONS then
      if PREFIX_CYCLES == 0 then TeacherStep(playerIndex); return end
      local aiState = stratagus.gameData.AIState
      aiState.war1gusPrefixReceipts = aiState.war1gusPrefixReceipts or {}
      prefix = aiState.war1gusPrefixReceipts[playerIndex]
      if prefix == nil then
         prefix = {steps = 0, handedOff = false}
         aiState.war1gusPrefixReceipts[playerIndex] = prefix
      end
      if prefix.handedOff then TeacherStep(playerIndex); return end
      local stages = aiState.war1gusSelectionStages
      local stage = stages and stages[playerIndex]
      local server = stratagus.gameData.War1gusAiServer
      if GameCycle >= PREFIX_CYCLES and prefix.steps > 0 and
         (server == nil or server.pending[playerIndex] == nil) and
         TerminalOutcome(playerIndex) == nil then
         if stage ~= nil and stage.kind ~= "actor" then
            prefixWorld = NewWorldSnapshot(playerIndex)
            prefixStage = NewStage(stage, prefixWorld)
            stage = prefixStage
         end
         if stage == nil or stage.kind == "actor" then
            prefix.handedOff = true
            aiState.war1gusDemonstrationSequence =
               aiState.war1gusDemonstrationSequence or {}
            aiState.war1gusDemonstrationSequence[playerIndex] =
               (prefix.lastSequence + 1) % UINT32_MODULUS
            War1gusAiLog("war1gus-ai.prefix-handoff", {
               {name = "cycle", value = tostring(GameCycle)},
               {name = "player", value = tostring(playerIndex)},
               {name = "model_steps", value = tostring(prefix.steps)},
               {name = "stage", value = JsonString("actor")},
               {name = "root", value = "true"},
               {name = "last_sequence", value = tostring(prefix.lastSequence)},
               {name = "threshold", value = tostring(PREFIX_CYCLES)},
               {name = "pending_free", value = "true"},
               {name = "origin", value = JsonString("model-to-teacher")}
            })
            TeacherStep(playerIndex)
            return
         end
      end
   end
   FinalizeEndedPlayers()
   if IsEnded(playerIndex) then return end
   local terminal = TerminalOutcome(playerIndex)
   if terminal ~= nil then
      EndPlayer(playerIndex, terminal)
      return
   end

   local aiState = stratagus.gameData.AIState
   local stages = aiState.war1gusSelectionStages
   if stages == nil then
      stages = {}
      aiState.war1gusSelectionStages = stages
   end
   local async = War1gusAiAsyncMode()
   local server = stratagus.gameData.War1gusAiServer
   local pending = async and server and server.pending[playerIndex] or nil
   local selected, plans, sequence, stage, world
   if pending ~= nil then
      if pending.server ~= server or pending.epoch ~= server.epoch or
         server.handles[playerIndex] ~= pending.handle then
         War1gusAiLog("war1gus-ai.discard", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(pending.sequence)},
            {name = "observation_cycle", value = tostring(pending.cycle)},
            {name = "response_cycle", value = tostring(GameCycle)},
            {name = "reason", value = JsonString("epoch-changed")}
         })
         server.pending[playerIndex] = nil
         stages[playerIndex] = nil
         return
      end
      if (GameCycle < pending.cycle or GameCycle - pending.cycle > MAX_ASYNC_RESPONSE_AGE)
         and not pending.expired then
         pending.expired = true
         War1gusAiLog("war1gus-ai.discard", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(pending.sequence)},
            {name = "observation_cycle", value = tostring(pending.cycle)},
            {name = "response_cycle", value = tostring(GameCycle)},
            {name = "reason", value = JsonString("response-expired")}
         })
         -- Drain the old response before requesting another sequence.
      end
      if pending.failed then
         local restarted = AiProcessorBegin(
            pending.handle, pending.reward, pending.state, #pending.plans)
         if restarted == nil then return end
         if restarted ~= pending.sequence then
            War1gusAiLog("war1gus-ai.discard", {
               {name = "player", value = tostring(playerIndex)},
               {name = "sequence", value = tostring(pending.sequence)},
               {name = "observation_cycle", value = tostring(pending.cycle)},
               {name = "response_cycle", value = tostring(GameCycle)},
               {name = "reason", value = JsonString("retry-sequence-mismatch")}
            })
            stages[playerIndex] = nil
            EndWar1gusAiProcessor(playerIndex)
            return
         end
         pending.failed = false
         return
      end
      local status
      status, sequence, selected = AiProcessorPoll(pending.handle)
      if status == "pending" then return end
      if status == "failed" then
         pending.failed = true
         return
      end
      if status ~= "ready" or sequence ~= pending.sequence then
         War1gusAiLog("war1gus-ai.discard", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(pending.sequence)},
            {name = "observation_cycle", value = tostring(pending.cycle)},
            {name = "response_cycle", value = tostring(GameCycle)},
            {name = "reason", value = JsonString(status ~= "ready" and "poll-status" or "sequence-mismatch")}
         })
         stages[playerIndex] = nil
         EndWar1gusAiProcessor(playerIndex)
         return
      end
      server.pending[playerIndex] = nil
      if pending.expired then
         stages[playerIndex] = nil
         return
      end
      plans, stage = pending.plans, pending.stage
      War1gusAiLog("war1gus-ai.response", {
         {name = "player", value = tostring(playerIndex)},
         {name = "sequence", value = tostring(sequence)},
         {name = "observation_cycle", value = tostring(pending.cycle)},
         {name = "response_cycle", value = tostring(GameCycle)},
         {name = "latency", value = tostring(GameCycle - pending.cycle)},
         {name = "selection", value = JsonString(tostring(selected))}
      })
   else
      world = prefixWorld or NewWorldSnapshot(playerIndex)
      stage = prefixStage or NewStage(stages[playerIndex], world)
      stages[playerIndex] = stage
      local state, components
      state, plans, components = BuildObservation(playerIndex, world, stage, nil)
      LogReward(playerIndex, components)
      local handle = GetWar1gusAiProcessor(playerIndex, state)
      if handle == nil then
         if stage.kind == "actor" then AccrueReward(playerIndex, components) end
         War1gusAiLog("war1gus-ai.lifecycle", {
            {name = "player", value = tostring(playerIndex)},
            {name = "event", value = JsonString("processor-unavailable")}
         })
         return
      end
      if async then
         sequence = AiProcessorBegin(handle, components.total, state, #plans)
         if type(sequence) ~= "number" or sequence ~= math.floor(sequence) or
            sequence < 0 or sequence >= UINT32_MODULUS then
            if stage.kind == "actor" then AccrueReward(playerIndex, components) end
            return
         end
         server = stratagus.gameData.War1gusAiServer
         server.pending[playerIndex] = {
            server = server, epoch = server.epoch, handle = handle,
            reward = components.total, state = state, plans = plans,
            stage = stage, sequence = sequence, cycle = GameCycle
         }
         War1gusAiLog("war1gus-ai.request", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(sequence)},
            {name = "observation_cycle", value = tostring(GameCycle)},
            {name = "candidate_count", value = tostring(#plans)}
         })
         return
      end
      selected, sequence = AiProcessorStep(handle, components.total, state, #plans)
   end

   if type(selected) ~= "number" or selected ~= math.floor(selected) or
      selected < 1 or selected > #plans then
      if async then
         War1gusAiLog("war1gus-ai.discard", {
            {name = "player", value = tostring(playerIndex)},
            {name = "sequence", value = tostring(sequence)},
            {name = "observation_cycle", value = tostring(pending.cycle)},
            {name = "response_cycle", value = tostring(GameCycle)},
            {name = "reason", value = JsonString("invalid-selection")}
         })
      end
      War1gusAiLog("war1gus-ai.action", {
         {name = "player", value = tostring(playerIndex)},
         {name = "event", value = JsonString("invalid-selection")},
         {name = "selection", value = JsonString(tostring(selected))},
         {name = "candidate_count", value = tostring(#plans)}
      })
      stages[playerIndex] = nil
      return
   end
   if prefix and not async and type(sequence) == "number" and
      sequence == math.floor(sequence) and sequence >= 0 and sequence < UINT32_MODULUS then
      prefix.steps = prefix.steps + 1
      prefix.lastSequence = sequence
      War1gusAiLog("war1gus-ai.prefix-step", {
         {name = "cycle", value = tostring(GameCycle)},
         {name = "player", value = tostring(playerIndex)},
         {name = "sequence", value = tostring(sequence)},
         {name = "stage", value = JsonString(stage.kind)},
         {name = "selection", value = tostring(selected - 1)},
         {name = "origin", value = JsonString("model")}
      })
   end

   -- A pending reply needs the live world only after its index is valid.
   -- This also releases expired opening-builder locks before any selection.
   if world == nil then world = NewWorldSnapshot(playerIndex) end
   if stage.kind == "actor" then LogWorkerOrders(playerIndex, sequence, world) end
   local nextStage, completed, accepted, reason =
      NextStage(playerIndex, stage, plans[selected], sequence, world)
   stages[playerIndex] = nextStage
   if completed and reason == "publication-rejected" then
      local penalties = aiState.war1gusRejectionPenalty
      if penalties == nil then
         penalties = {}
         aiState.war1gusRejectionPenalty = penalties
      end
      penalties[playerIndex] = math.max(-1000, (penalties[playerIndex] or 0) + REJECTION_REWARD)
   end
   if async and not accepted then
      War1gusAiLog("war1gus-ai.discard", {
         {name = "player", value = tostring(playerIndex)},
         {name = "sequence", value = tostring(sequence)},
         {name = "observation_cycle", value = tostring(pending.cycle)},
         {name = "response_cycle", value = tostring(GameCycle)},
         {name = "reason", value = JsonString(reason or "stale-selection")}
      })
   end
   if VERBOSE_LOGGING then
      War1gusAiLog("war1gus-ai.action", {
         {name = "player", value = tostring(playerIndex)},
         {name = "candidate", value = tostring(selected - 1)},
         {name = "kind", value = tostring(plans[selected].kind)},
         {name = "accepted", value = tostring(accepted)}
      })
   end
end

DefineAi("war1gus-ai", "*", "war1gus-ai", War1gusAI, 5)
