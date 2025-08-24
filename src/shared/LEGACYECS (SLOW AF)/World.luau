-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)

-- === Constructor ===
local World = {}
World.__index = World

function World.new(): Types.World
  return setmetatable({
    archetypes = {},
    entities = {},
    components = {},
    systems = {},

    queryCache = {},
    queryCacheMaskChunks = {},

    entityMaskChunks = {}, -- [entity] = {[maskChunk] = number}
    entitiesArchetypeKey = {}, -- [entity] = key

    componentIds = {}, -- [componentName] = number --> number represents the lshift needed in the bitmask
    currComponentId = 0,
  }, World)
end

-- === Archetypes ===
local function buildArchetypeKey(maskChunks)
  local masks = {}

  for i = 1, #maskChunks do
    masks[i] = tostring(maskChunks[i] or 0)
  end

  return table.concat(masks, ":")
end

local function registerArchetypeInQueryCache(world, archetypeKey, archetypeMaskChunks)
  for queryKey, maskChunks in pairs(world.queryCacheMaskChunks) do
    local valid = true

    for chunkIdx, bits in pairs(maskChunks) do
      if bit32.band(bits, archetypeMaskChunks[chunkIdx] or 0) ~= bits then
        valid = false
        break
      end
    end

    if valid then
      table.insert(world.queryCache[queryKey], archetypeKey)
    end
  end
end

local function removeEntityFromArchetype(entity: Instance, archetype)
  local idx = archetype.entityIdx[entity]
  
  -- Remove entitity from archetype
  table.remove(archetype.entities, idx)
  archetype.entityIdx[entity] = nil

  -- Propagates forward
  for i = idx, #archetype.entities do
    local e = archetype.entities[i]
    archetype.entityIdx[e] = i
  end
end

local function moveEntityToArchetype(world: Types.World, entity: Instance, maskChunks)
  local oldKey = world.entitiesArchetypeKey[entity]
  local newKey = buildArchetypeKey(maskChunks)

  -- Remove from old archetype
  if oldKey and world.archetypes[oldKey] then
    removeEntityFromArchetype(entity, world.archetypes[oldKey])

    -- Delete archetype if empty
    if #world.archetypes[oldKey].entities == 0 then
      world.archetypes[oldKey] = nil
    end
  end

  -- Intialize new archetype if needed
  if not world.archetypes[newKey] then
    world.archetypes[newKey] = {
      entities = {},
      entityIdx = {}, -- [entity] = index in entities
      maskChunks = table.clone(maskChunks)
    }

    registerArchetypeInQueryCache(world, newKey, maskChunks)
  end

  -- Add to archetype
  table.insert(world.archetypes[newKey].entities, entity)
  world.archetypes[newKey].entityIdx[entity] = #world.archetypes[newKey].entities
  world.entitiesArchetypeKey[entity] = newKey
end

local function buildMaskChunksFromComponentNames(world: Types.World, compNames)
  local maskChunks = {}

  for _, name in pairs(compNames) do
    local compId = world.componentIds[name]
    local chunkIdx = math.floor(compId / 32) + 1
    local bitShift = compId % 32
    
    maskChunks[chunkIdx] = bit32.bor(maskChunks[chunkIdx] or 0, bit32.lshift(1, bitShift))
  end

  return maskChunks
end
-- === Archetypes ===

-- === Entities ===
-- Register an entity using Roblox's entity.
function World:RegisterEntity(entity: Instance): Instance
  if self.entities[entity] then
    Logger:Warn(`Entity: {entity} already registered. Cannot register!`)
    return
  end

  self.entities[entity] = true

  -- Bitmask purposes for archetype
  self.entityMaskChunks[entity] = {} -- No components yet
  self.entitiesArchetypeKey[entity] = "" -- No components yet

  Logger:Info(`Entity: {entity} successfully registered!`)

  return entity
end

-- Destroys a registered entity using Roblox's entity.
function World:DestroyEntity(entity: Instance)
  if not self.entities[entity] then
    Logger:Warn(`Entity: {entity} not found. Cannot destroy!`)
    return
  end

  self.entities[entity] = nil

  for _, compOwners in pairs(self.components) do
    compOwners[entity] = nil
  end

  Logger:Info(`Entity: {entity} successfully destroyed!`)
end

-- Checks whether the world has the given entity as an entity.
function World:HasEntity(entity: Instance): boolean
  return self.entities[entity] ~= nil
end
-- === Entities ===

-- === Components ===
-- Registers a component
function World:RegisterComponent(name: string, defaultData: {}?): string
  if self.components[name] then
    Logger:Warn(`Component: {name} already exists. Cannot register!`)
    return
  end

  self.components[name] = {} -- Initialiaze the owners table

  -- Bitmask purposes for archetype
  self.componentIds[name] = self.currComponentId
  self.currComponentId += 1

  Logger:Info(`Component: {name} successfully registered!`)

  return name
end

-- Adds a component to the given entity
function World:AddComponent(name: string, entity: Instance, data: {})
  if not self.entities[entity] then
    Logger:Warn(`Cannot add component to a non-registered entity: {entity}!`)
    return
  end

  if not self.components[name] then
    Logger:Warn(`cannot add component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  if not data then
    Logger:Warn(`Cannot add component: {name} because it has no data to assign to. Please add one.`)
    return
  end

  self.components[name][entity] = data

  -- Bitmask purposes for archetype
  local compId = self.componentIds[name]
  local chunkIdx = math.floor(compId / 32) + 1
  local bitShift = compId % 32

  local maskChunks = self.entityMaskChunks[entity]
  maskChunks[chunkIdx] = bit32.bor(maskChunks[chunkIdx] or 0, bit32.lshift(1, bitShift))

  -- Archetype update
  moveEntityToArchetype(self, entity, maskChunks)

  Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
end

-- Removes a component from the given entity
function World:RemoveComponent(name: string, entity: Instance)
  if not self.entities[entity] then
    Logger:Warn(`Cannot remove component from a non-registered entity: {entity}!`)
    return
  end

  if not self.components[name] then
    Logger:Warn(`cannot remove component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  if not self.components[name][entity] then
    Logger:Warn(`Component: {name} is not owned by entity: {entity}. Cannot remove!`)
    return
  end

  self.components[name][entity] = nil

  -- Bitmask purposes for archetype
  local compId = self.componentIds[name]
  local chunkIdx = math.floor(compId / 32) + 1
  local bitShift = compId % 32

  local maskChunks = self.entityMaskChunks[entity]
  maskChunks[chunkIdx] = bit32.band(maskChunks[chunkIdx], bit32.bnot(bit32.lshift(1, bitShift)))

  -- Archetype update
  moveEntityToArchetype(self, entity, maskChunks)

  Logger:Info(`Component: {name} successfully removed from entity {entity}!`)
end

-- Gets the component properties of an entity
function World:GetComponent(name: string, entity: Instance)
  if not self.entities[entity] then
    Logger:Warn(`Cannot get component's properties from a non-registered entity: {entity}!`)
    return
  end

  if not self.components[name] then
    Logger:Warn(`cannot get component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  return self.components[name][entity]
end

-- Checks whether a component is owned by an entity
function World:HasComponent(name: string, entity: Instance): boolean
  if not self.entities[entity] then
    Logger:Warn(`Cannot check component's ownership from a non-registered entity of entity: {entity}!`)
    return
  end

  if not self.components[name] then
    Logger:Warn(`cannot check component: {name} because it hasn't been registered. Please register first!`)
    return false
  end

  return self.components[name][entity] ~= nil
end
-- === Components ===

-- === Systems ===
-- Registers a system with an optional priority
function World:RegisterSystem(name: string, callback: (dt: number) -> (), priority: number?)
  for _, sys in ipairs(self.systems) do
    if sys.name == name then
      Logger:Warn(`System: {name} already exists. Cannot register!`)
      return
    end
  end

  priority = priority or 0 -- Defaults to the lowest priority

  -- Insert the new system
  table.insert(self.systems, {
    name = name,
    callback = callback,
    priority = priority
  })

  -- Sort according to priority (descending)
  table.sort(self.systems, function(x, y)
    return x.priority > y.priority
  end)

  Logger:Info(`System: {name} successfully registered!`)
end

-- Removes a system with given name
function World:RemoveSystem(name: string)
  for i, sys in ipairs(self.systems) do
    if sys.name == name then
      table.remove(self.systems, i)

      Logger:Info(`System: {name} successfully removed!`)

      return
    end
  end

  Logger:Warn(`System: {name} does not exist. Cannot remove!`)
end

-- Fires systems' callbacks according to their priority
function World:UpdateSystems(dt: number)
  for _, sys in ipairs(self.systems) do
    sys.callback(dt)
  end
end
-- === Systems ===

-- === Queries ===
-- Returns an iterator function of entity and its properties with the given requiredComponents
function World:QueryWith(requiredComponents: {string})
  -- Checks
  for _, name in pairs(requiredComponents) do
    if not self.components[name] then
      Logger:Warn(`Component: {name} is not registered. Cannot use QueryWith!`)
      return function () return nil end
    end
  end

  -- Build mask
  local reqMaskChunks = buildMaskChunksFromComponentNames(self, requiredComponents)
  local queryKey = buildArchetypeKey(reqMaskChunks)

  -- Initialize cache
  if not self.queryCache[queryKey] then
    -- Cache it
    self.queryCache[queryKey] = {}
    self.queryCacheMaskChunks[queryKey] = reqMaskChunks

    -- Populate with existing archetypes
    for archetypeKey, archetypeData in pairs(self.archetypes) do
      local valid = true

      for chunkIdx, bits in pairs(reqMaskChunks) do
        if bit32.band(bits, archetypeData.maskChunks[chunkIdx] or 0) ~= bits then
          valid = false
          break
        end
      end

      if valid then
        table.insert(self.queryCache[queryKey], archetypeKey)
      end
    end
  end

  -- Get cached archetype keys
  local archetypeKeys = self.queryCache[queryKey]
  local archetypeKeysAmount = #archetypeKeys
  if archetypeKeysAmount == 0 then
    return function () return nil end
  end

  -- Prebuild return values
  local compsData = {}
  for i, name in ipairs(requiredComponents) do
    compsData[i] = self.components[name]
  end

  -- Iteration state
  local keysIdx = 1
  local entityIdx = 0
  local compsSize = #compsData

  local archetypeKey = archetypeKeys[keysIdx]
  local entitiesList = self.archetypes[archetypeKey].entities

  local A, B, C, D
  if compsSize <= 4 then
    A = compsData[1]
    B = compsData[2]
    C = compsData[3]
    D = compsData[4]
  end

  -- Return iterator function over matching archetypes
  return function ()
    while keysIdx <= archetypeKeysAmount do
      entityIdx += 1

      local entity = entitiesList[entityIdx]

      if entity then
        if compsSize == 1 then
          return entity, A[entity]
        elseif compsSize == 2 then
          return entity, A[entity], B[entity]
        elseif compsSize == 3 then
          return entity, A[entity], B[entity], C[entity]
        elseif compsSize == 4 then
          return entity, A[entity], B[entity], C[entity], D[entity]
        end
      else
        keysIdx += 1
        entityIdx = 0

        if keysIdx <= archetypeKeysAmount then
          archetypeKey = archetypeKeys[keysIdx]
          entitiesList = self.archetypes[archetypeKey].entities

          if compsSize <= 4 then
            A = compsData[1]
            B = compsData[2]
            C = compsData[3]
            D = compsData[4]
          end
        end
      end
    end
  end
end

return World
