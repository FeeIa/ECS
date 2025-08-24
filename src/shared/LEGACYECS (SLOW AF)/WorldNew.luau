-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)

-- === Constructor ===
local World = {}
World.__index = World

function World.new(): Types.World
  return setmetatable({
    archetypes = {}, -- [archetypeKey] = {}
    systems = {}, -- [systemName] = callback

    queryCache = {},
    queryCacheMaskChunks = {},

    entitiesArchetypeKey = {}, -- [entity] = archetypeKey
    entitiesArchetypeKeyMaskChunks = {}, -- [entity] = maskChunks of the archetypeKey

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

    for chunkIdx, bits in ipairs(maskChunks) do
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

  -- Remove component data from archetype
  for _, compData in pairs(archetype.components) do
    table.remove(compData, idx)
  end
  
  -- Remove entitity from archetype
  table.remove(archetype.entities, idx)
  archetype.entityIdx[entity] = nil

  -- Propagates forward
  for i = idx, #archetype.entities do
    local e = archetype.entities[i]
    archetype.entityIdx[e] = i
  end
end

local function moveEntityToArchetype(world: Types.World, entity: Instance, maskChunks: {}, data: {}?)
  local oldKey = world.entitiesArchetypeKey[entity]
  local newKey = buildArchetypeKey(maskChunks)

  -- Intialize new archetype if needed
  if not world.archetypes[newKey] then
    local newArchetype = {
      entities = {},
      components = {}, -- [componentName][i] = componentData for entity in entities where i is the indexing of entities
      entityIdx = {}, -- [entity] = index in entities and also for components
      maskChunks = table.clone(maskChunks)
    }

    -- Create the components list (indexed by the component id)
    for chunkIdx, bits in ipairs(maskChunks) do
      for bit = 0, 31 do
        if bit32.band(bits, bit32.lshift(1, bit)) ~= 0 then
          local compId = (chunkIdx - 1) * 32 + bit

          newArchetype.components[compId] = {}
        end
      end
    end

    world.archetypes[newKey] = newArchetype

    registerArchetypeInQueryCache(world, newKey, maskChunks)
  end

  local newArchetype = world.archetypes[newKey]

  -- Add entity
  table.insert(newArchetype.entities, entity)
  newArchetype.entityIdx[entity] = #newArchetype.entities
  world.entitiesArchetypeKey[entity] = newKey
  world.entitiesArchetypeKeyMaskChunks[entity] = maskChunks

  -- Old archetype handling
  if oldKey and world.archetypes[oldKey] then
    -- Add previous archetype component data to new one
    local oldArchetype = world.archetypes[oldKey]
    local oldIdx = oldArchetype.entityIdx[entity]

    for compId, newCompData in pairs(newArchetype.components) do
      if oldArchetype.components[compId] then
        -- Add to new archetype component data
        table.insert(newCompData, oldArchetype.components[compId][oldIdx])
      else
        -- Add the newest component data if it was :AddComponent() 
        -- We expect the new archetype components to have one additional component
        if not data then
          Logger:Error(`Unexpected behaviour: data is nil on :AddComponent() call?`)
        end

        table.insert(newCompData, data)
      end
    end

    removeEntityFromArchetype(entity, oldArchetype)

    -- Delete archetype if empty
    if #oldArchetype.entities == 0 then
      world.archetypes[oldKey] = nil
    end
  end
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
  if self.entitiesArchetypeKey[entity] then
    Logger:Warn(`Entity: {entity} already registered. Cannot register!`)
    return
  end

  -- Bitmask purposes for archetype
  local maskChunks = {}
  maskChunks[1] = 0 -- No components yet

  -- Archetype update
  moveEntityToArchetype(self, entity, maskChunks)

  Logger:Info(`Entity: {entity} successfully registered!`)

  return entity
end

-- Destroys a registered entity using Roblox's entity.
function World:DestroyEntity(entity: Instance)
  if not self.entitiesArchetypeKey[entity] then
    Logger:Warn(`Entity: {entity} not found. Cannot destroy!`)
    return
  end

  local archetypeKey = self.entitiesArchetypeKey[entity]
  local archetype = self.archetypes[archetypeKey]

  removeEntityFromArchetype(entity, archetype)

  -- Delete archetype if empty
  if #archetype.entities == 0 then
    self.archetypes[archetypeKey] = nil
  end

  -- It doesn't belong to any archetype anymore
  self.entitiesArchetypeKey[entity] = nil
  self.entitiesArchetypeKeyMaskChunks[entity] = nil

  Logger:Info(`Entity: {entity} successfully destroyed!`)
end

-- Checks whether the world has the given entity as an entity.
function World:HasEntity(entity: Instance): boolean
  local archetypeKey = self.entitiesArchetypeKey[entity]
  if not archetypeKey then return false end

  local archetype = self.archetypes[archetypeKey]
  if not archetype then return false end

  return archetype.entityIdx[entity] ~= nil
end
-- === Entities ===

-- === Components ===
-- Registers a component
function World:RegisterComponent(name: string): string
  if self.componentIds[name] then
    Logger:Warn(`Component: {name} already exists. Cannot register!`)
    return
  end

  -- Bitmask purposes for archetype
  self.componentIds[name] = self.currComponentId
  self.currComponentId += 1

  Logger:Info(`Component: {name} successfully registered!`)

  return name
end

-- Adds a component to the given entity
function World:AddComponent(name: string, entity: Instance, data: {})
  if not self.entitiesArchetypeKey[entity] then
    Logger:Warn(`Cannot add component to a non-registered entity: {entity}!`)
    return
  end

  if not self.componentIds[name] then
    Logger:Warn(`cannot add component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  if not data then
    Logger:Warn(`Cannot add component: {name} because it has no data to assign to. Please add one.`)
    return
  end

  -- Bitmask purposes for archetype
  local compId = self.componentIds[name]
  local chunkIdx = math.floor(compId / 32) + 1
  local bitShift = compId % 32

  local maskChunks = self.entitiesArchetypeKeyMaskChunks[entity]
  maskChunks[chunkIdx] = bit32.bor(maskChunks[chunkIdx] or 0, bit32.lshift(1, bitShift))

  -- Archetype update
  moveEntityToArchetype(self, entity, maskChunks, data)

  Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
end

-- Removes a component from the given entity
function World:RemoveComponent(name: string, entity: Instance)
  if not self.entitiesArchetypeKey[entity] then
    Logger:Warn(`Cannot remove component from a non-registered entity: {entity}!`)
    return
  end

  if not self.componentIds[name] then
    Logger:Warn(`cannot remove component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  -- Bitmask purposes for archetype
  local compId = self.componentIds[name]
  local chunkIdx = math.floor(compId / 32) + 1
  local bitShift = compId % 32

  local maskChunks = self.entitiesArchetypeKeyMaskChunks[entity]

  if bit32.band(maskChunks[chunkIdx], bit32.lshift(1, bitShift)) == 0 then
    Logger:Warn(`Component: {name} is not owned by entity: {entity}. Cannot remove!`)
    return
  end

  maskChunks[chunkIdx] = bit32.band(maskChunks[chunkIdx], bit32.bnot(bit32.lshift(1, bitShift)))

  -- Archetype update
  moveEntityToArchetype(self, entity, maskChunks)

  Logger:Info(`Component: {name} successfully removed from entity {entity}!`)
end

-- Gets the component properties of an entity
-- TODO: UPDATE TO MATCH NEW ARCHETYPE STRUCT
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
-- TODO: UPDATE TO MATCH NEW ARCHETYPE STRUCT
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
  for _, name in ipairs(requiredComponents) do
    if not self.componentIds[name] then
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

  -- Get componentIds that need to be returned
  local reqCompIds = {}
  for _, name in ipairs(requiredComponents) do
    table.insert(reqCompIds, self.componentIds[name])
  end

  -- Iteration state
  local keysIdx = 1
  local entityIdx = 0
  local reqCompIdsSize = #reqCompIds

  local archetypeKey = archetypeKeys[keysIdx]
  local archetype = self.archetypes[archetypeKey]
  local entitiesList = archetype.entities
  local componentsData = archetype.components

  -- Prebuild data to return
  local compsData = {}
  for i = 1, reqCompIdsSize do
    compsData[i] = componentsData[reqCompIds[i]]
  end

  local A, B, C, D, E, F: {}
  if reqCompIdsSize <= 6 then
      A = compsData[1]
      B = compsData[2]
      C = compsData[3]
      D = compsData[4]
      E = compsData[5]
      F = compsData[6]
  end

  local compValues = {}

  -- Return iterator function over matching archetypes
  return function ()
    while keysIdx <= archetypeKeysAmount do
      entityIdx += 1

      local entity = entitiesList[entityIdx]

      if entity then
        if reqCompIdsSize == 1 then
          return entity, A[entityIdx]
        elseif reqCompIdsSize == 2 then
          return entity, A[entityIdx], B[entityIdx]
        elseif reqCompIdsSize == 3 then
          return entity, A[entityIdx], B[entityIdx], C[entityIdx]
        elseif reqCompIdsSize == 4 then
          return entity, A[entityIdx], B[entityIdx], C[entityIdx], D[entityIdx]
        elseif reqCompIdsSize == 5 then
          return entity, A[entityIdx], B[entityIdx], C[entityIdx], D[entityIdx], E[entityIdx]
        elseif reqCompIdsSize == 6 then
          return entity, A[entityIdx], B[entityIdx], C[entityIdx], D[entityIdx], E[entityIdx], F[entityIdx]
        else
          for i = 1, reqCompIdsSize do
              compValues[i] = compsData[i][entityIdx]
          end

          return entity, table.unpack(compValues, 1, reqCompIdsSize)
        end
      else
        keysIdx += 1
        entityIdx = 0

        if keysIdx <= archetypeKeysAmount then
          archetypeKey = archetypeKeys[keysIdx]
          entitiesList = self.archetypes[archetypeKey].entities
          componentsData = self.archetypes[archetypeKey].components

          for i = 1, reqCompIdsSize do
            compsData[i] = componentsData[reqCompIds[i]]
          end

          if reqCompIdsSize <= 6 then
              A = compsData[1]
              B = compsData[2]
              C = compsData[3]
              D = compsData[4]
              E = compsData[5]
              F = compsData[6]
          end
        end
      end
    end
  end
end

return World
