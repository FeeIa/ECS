-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)

-- === Constructor ===
local World = {}
World.__index = World

export type World = Types.World

function World.new(): Types.World
  return setmetatable({
    -- Entities
    alive = {},                 -- [entity] = true
    entityArchetypes = {},       -- [entity] = archetype
    entityRowsInArchetype = {}, -- [entity] = integer row in its archetype (for quick lookup)

    -- Components
    componentIds = {},          -- [componentName] = numeric id (0..)
    componentNames = {},        -- [id] = name
    currComponentId = 0,        -- the id to be assigned when new component is created

    -- Archetypes               -- key is a concatenated sorted componentIds (e.g. "0:3:12")
    archetypes = {},            -- [key] = { entities = {entity}, entityRows = {[entity] = i}, compIds = {compId}, hasComp = {[compId]: true}, compCols = {[compId]: {data}} }

    -- Queries                  -- cache archetype keys that satisfy a required component set (reqKey)
    queryCache = {},            -- [reqKey] = { archetypeKey, ... }
    queryReqComponentIds = {},  -- [reqKey] = { compId, ... }  -- sorted, for quick reuse

    -- Systems
    systems = {},
  }, World)
end

-- === Helpers ===
local function buildArchetypeKey(compIds: {number}): string
  if #compIds == 0 then return "" end -- Empty archetype

  local tbl = table.create(#compIds)
  
  for i = 1, #compIds do
    tbl[i] = tostring(compIds[i])
  end

  return table.concat(tbl, ":")
end

local function sortedInsert(oldCompIds: {number}, idToAdd: number): {number}
  -- oldCompIds is already sorted, so no need for resortion, O(N)
  local N = #oldCompIds
  local res = table.create(N + 1)
  local inserted = false

  -- Two pointers
  local j = 1
  for i = 1, N do
    local v = oldCompIds[i]

    if not inserted and idToAdd < v then
      res[j] = idToAdd;
      j += 1 -- Shift the res index by 1 to account for the new id insertion
      inserted = true
    end

    res[j] = v; j += 1
  end

  -- Add to the last index if wasn't interested in between
  if not inserted then
    res[j] = idToAdd
  end
  
  return res
end

local function sortedRemove(oldCompIds: {number}, idToRemove: number): {number}
  local N = #oldCompIds

  if N == 0 then return oldCompIds end

  local res = table.create(N - 1)

  -- Two pointers
  local j = 1
  for i = 1, N do
    local v = oldCompIds[i]

    if v ~= idToRemove then
      res[j] = v
      j += 1
    end
  end

  return res
end

-- === Archetypes ===
local function getArchetype(world: World, compIds: {number}): (Types.Archetype, string)
  local archetypeKey = buildArchetypeKey(compIds)
  local archetype = world.archetypes[archetypeKey]

  if archetype then return archetype, archetypeKey end

  -- Create new one if doesn't exist
  local hasComp = {} -- Build a hasComp map for quick check of HasComponent
  for i = 1, #compIds do
    hasComp[compIds[i]] = true
  end

  archetype = {
    key = archetypeKey,
    entities = {}, -- Array of entities (dense)
    entityRows = {}, -- [entity] = row (index) in entities
    compIds = compIds,
    hasComp = hasComp, -- [compId] = true
    compCols = {} -- [compId] = {dense component data aligned with entities}, only build when entity has the component
  }

  world.archetypes[archetypeKey] = archetype

  -- Register in query caches
  for reqKey, reqComponentIds in pairs(world.queryReqComponentIds) do
    local ok = true

    for i = 1, #reqComponentIds do
      if not hasComp[reqComponentIds[i]] then
        ok = false
        break
      end

      if ok then
        table.insert(world.queryCache[reqKey], archetypeKey)
      end
    end
  end

  return archetype, archetypeKey
end

local function appendEntityToArchetype(world: World, entity: Instance, archetype: Types.Archetype): number
  local row = #archetype.entities + 1
  archetype.entities[row] = entity
  archetype.entityRows[entity] = row

  world.entityArchetypes[entity] = archetype
  world.entityRowsInArchetype[entity] = row

  return row
end

local function removeEntityFromArchetype(world: World, entity: Instance, archetype: Types.Archetype)
  local rowToSwap = archetype.entityRows[entity]
  local last = #archetype.entities

  -- Move last component to the row we want to swap, then remove the last row instead
  if rowToSwap ~= last then
    local toMove = archetype.entities[last]

    archetype.entities[rowToSwap] = toMove
    archetype.entities[last] = nil
    archetype.entityRows[toMove] = rowToSwap

    -- Move all component columns
    for _, col in pairs(archetype.compCols) do
      col[rowToSwap] = col[last]
      col[last] = nil
    end

    world.entityRowsInArchetype[toMove] = rowToSwap
  else
    -- Just remove the last row
    archetype.entities[last] = nil

    for _, col in pairs(archetype.compCols) do
      col[last] = nil
    end
  end

  archetype.entityRows[entity] = nil
end

local function processNewEntityArchetype(world: World, entity: Instance, compIds: {number}, newId: number?, data: {}?)
  local oldArchetype = world.entityArchetypes[entity]
  local oldRow = world.entityRowsInArchetype[entity]

  local newArchetype = getArchetype(world, compIds)
  local newRow = appendEntityToArchetype(world, entity, newArchetype)

  -- Carry component data
  for oldCompId, oldData in pairs(oldArchetype.compCols) do
    if newArchetype.hasComp[oldCompId] then
      local oldCol = oldData[oldRow]
      local newCol = newArchetype.compCols[oldCompId]
      
      if not newCol then
        newCol = {}
        newArchetype.compCols[oldCompId] = newCol
      end

      newCol[newRow] = oldCol
    end
  end

  -- Remove from old
  removeEntityFromArchetype(world, entity, oldArchetype)

  -- Adding new component, set its new data in the new archetype
  if newId and data then
    local col = newArchetype.compCols[newId]

    if not col then
      col = {}
      newArchetype.compCols[newId] = col
    end

    col[newRow] = data
  end
end

-- === Entities ===
function World:RegisterEntity(entity: Instance): Instance
  if self.alive[entity] then
    Logger:Warn(`Entity: {entity} already registered. Cannot register!`)
    return
  end

  self.alive[entity] = true

  -- Append entity to empty archetype
  local emptyArch = getArchetype(self, {}) -- Empty components
  appendEntityToArchetype(self, entity, emptyArch)

  Logger:Info(`Entity: {entity} successfully registered!`)
  return entity
end

function World:DestroyEntity(entity: Instance)
  if not self.alive[entity] then
    Logger:Warn(`Entity: {entity} not found. Cannot destroy!`)
    return
  end

  self.alive[entity] = nil

  -- Remove from archetype
  local archetype = self.entityArchetypes[entity]
  removeEntityFromArchetype(self, entity, archetype)
  
  self.entityArchetypes[entity] = nil
  self.entityRowsInArchetype[entity] = nil

  Logger:Info(`Entity: {entity} successfully destroyed!`)
end

function World:HasEntity(entity: Instance): boolean
  return self.alive[entity] == true
end

-- === Components ===
function World:RegisterComponent(name: string): string
  if self.componentIds[name] then
    Logger:Warn(`Component: {name} already exists. Cannot register!`)
    return
  end

  local id = self.currComponentId

  self.componentIds[name] = id
  self.componentNames[id] = name
  self.currComponentId += 1

  Logger:Info(`Component: {name} successfully registered!`)
  return name
end

function World:SetComponent(name: string, entity: Instance, data: {})
  if not self.alive[entity] then
    Logger:Warn(`Cannot set component to a non-registered entity: {entity}!`)
    return
  end

  local id = self.componentIds[name]
  if not id then
    Logger:Warn(`Cannot set component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  if not data then
    Logger:Warn(`Cannot set component: {name} because it has no data to assign to. Please add one.`)
    return
  end

  local archetype = self.entityArchetypes[entity]

  -- Rewrite existing component
  if archetype.hasComp[id] then
    local col = archetype.compCols[id]

    if not col then
      col = {}
      archetype.compCols[id] = col
    end

    col[self.entityRowsInArchetype[entity]] = data

  -- Add new component
  else
    -- Build new compIds
    local newCompIds = sortedInsert(archetype.compIds, id)
    processNewEntityArchetype(self, entity, newCompIds, id, data)
  end

  Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
  return
end

function World:RemoveComponent(name: string, entity: Instance)
  if not self.alive[entity] then
    Logger:Warn(`Cannot remove component from a non-registered entity: {entity}!`)
    return
  end

  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot remove component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  local archetype = self.entityArchetypes[entity]
  if not archetype.hasComp[id] then
    Logger:Warn(`Component: {name} is not owned by entity: {entity}. Cannot remove!`)
    return
  end

  local newIds = sortedRemove(archetype.compIds, id)
  processNewEntityArchetype(self, entity, newIds, nil, nil)

  Logger:Info(`Component: {name} successfully removed from entity {entity}!`)
end

function World:GetComponentData(name: string, entity: Instance): {}
  if not self.alive[entity] then
    Logger:Warn(`Cannot get component's data from a non-registered entity: {entity}!`)
    return
  end

  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot get component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  local archetype = self.entityArchetypes[entity]
  if not archetype or not archetype.hasComp[id] then return end

  local col = archetype.compCols[id]
  if not col then return end

  return col[self.entityRowsInArchetype[entity]]
end

function World:HasComponent(name: string, entity: Instance): boolean
  if not self.alive[entity] then
    Logger:Warn(`Cannot check component's ownership from a non-registered entity: {entity}!`)
    return
  end

  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot check component: {name} because it hasn't been registered. Please register first!`)
    return false
  end
  
  local archetype = self.entityArchetypes[entity]
  if not archetype then return false end
  if not archetype.hasComp[id] then return false end

  local col = archetype.compCols[id]
  return col ~= nil and col[self.entityRowsInArchetype[entity]] ~= nil
end

-- === Systems ===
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

function World:UpdateSystems(dt: number)
  for _, sys in ipairs(self.systems) do
    sys.callback(dt)
  end
end

-- === Queries ===
-- QueryWith({ "A","B" }) -> iterator over matching archetypes; yields (entity, compA[row], compB[row], ...)
function World:QueryWith(requiredComponents: {})
  if not requiredComponents then
    Logger:Warn("Cannot query with a nil components table. If you want to query entities with no component, please do: {} instead!")
    return
  end

  -- Convert to sorted IDs
  local compIds = table.create(#requiredComponents)
  for i = 1, #requiredComponents do
    local id = self.componentIds[requiredComponents[i]]

    if not id then
      Logger:Warn(`Component: {requiredComponents[i]} is not registered. Cannot use QueryWith!`)
      return function () return nil end
    end

    compIds[i] = id
  end

  table.sort(compIds)
  local compIdsSize = #compIds

  local reqKey = buildArchetypeKey(compIds)

  -- Build the cache if not already
  if not self.queryCache[reqKey] then
    self.queryCache[reqKey] = {}
    self.queryReqComponentIds[reqKey] = table.clone(compIds)

    -- Populate from existing archetypes
    for archKey, archetype in pairs(self.archetypes) do
      local ok = true

      for i = 1, compIdsSize do
        if not archetype.hasComp[compIds[i]] then
          ok = false
          break
        end
      end

      if ok then
        table.insert(self.queryCache[reqKey], archKey)
      end
    end
  end

  -- Get the archetype keys that match the query
  local arcKeys = self.queryCache[reqKey]
  local arcKeysSize = #arcKeys
  if arcKeysSize == 0 then
    return function () return nil end
  end

  -- Iteration
  local k = 1 -- The index of arcKeys
  local row = 0
  local archetype = self.archetypes[arcKeys[k]]
  if not archetype then return function () return nil end end

  -- Prebuild the component data for this archetype
  local cols = table.create(compIdsSize)
  for i = 1, #compIds do
    cols[i] = archetype.compCols[compIds[i]]
  end

  local A, B, C, D
  if compIdsSize <= 4 then
    A = cols[1]
    B = cols[2]
    C = cols[3]
    D = cols[4]
  end

  return function ()
    while k <= arcKeysSize do
      row += 1
      
      local e = archetype.entities[row]

      if e then
        if compIdsSize == 1 then
          return e, A[row]
        elseif compIdsSize == 2 then
          return e, A[row], B[row]
        elseif compIdsSize == 3 then
          return e, A[row], B[row], C[row]
        elseif compIdsSize == 4 then
          return e, A[row], B[row], C[row], D[row]
        else
          local outN = compIdsSize + 1
          local out = table.create(outN)
          out[1] = e -- First return is the entity

          -- The component data that were queried
          for i = 1, compIdsSize do
            local c = cols[i]
            out[i + 1] = c and c[row] or nil
          end

          return table.unpack(out, 1, outN)
        end
      else
        -- Move to the next archetype
        k += 1
        row = 0

        if k <= arcKeysSize then
          archetype = self.archetypes[arcKeys[k]]
          if not archetype then return nil end

          for i = 1, #compIds do
            cols[i] = archetype.compCols[compIds[i]]
          end 

          if compIdsSize <= 4 then
            A = cols[1]
            B = cols[2]
            C = cols[3]
            D = cols[4]
          end
        end
      end
    end

    return nil
  end
end

return World