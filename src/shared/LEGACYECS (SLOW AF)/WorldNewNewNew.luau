-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)

-- === Constructor ===
local World = {}
World.__index = World

function World.new(): Types.World
  return setmetatable({
    -- entities
    alive = {},                 -- [entity] = true
    entityChunk = {},           -- [entity] = chunk
    entityRow = {},             -- [entity] = integer row within chunk

    -- components
    componentIds = {},          -- [componentName] = numeric id (0..)
    componentNames = {},        -- [id+1] = name (optional, kept for debug)
    currComponentId = 0,

    -- archetypes (no bitmasks) — keyed by sorted compId list string, e.g. "1,3,7" or "" for empty
    archetypes = {},            -- [key] = { entities, map, comps, compSet, columns }

    -- queries (cache archetype keys that satisfy a required component set)
    queryCache = {},            -- [reqKey] = { archetypeKey, ... }
    queryReqIds = {},           -- [reqKey] = { compId, ... }  -- sorted, for quick reuse

    -- systems
    systems = {},
  }, World)
end

-- === Helpers ===

local function buildKeyFromIds(ids)
  -- ids must be sorted ascending
  if #ids == 0 then return "" end
  local t = table.create(#ids)
  for i = 1, #ids do t[i] = tostring(ids[i]) end
  return table.concat(t, ",")
end

local function sortedInsertUnique(ids, addId)
  -- return a new sorted array with addId inserted if not present
  local n = #ids
  local out = table.create(n + 1)
  local inserted = false
  local j = 1
  for i = 1, n do
    local v = ids[i]
    if not inserted and addId < v then
      out[j] = addId; j += 1
      inserted = true
    elseif v == addId then
      inserted = true
    end
    out[j] = v; j += 1
  end
  if not inserted then
    out[j] = addId; j += 1
  end
  -- shrink if we skipped duplicate
  if inserted and j == n + 1 then
    -- same size
  end
  -- trim any nil tail (Luau okay)
  return out
end

local function sortedRemoveIfPresent(ids, remId)
  -- return a new sorted array without remId (if present)
  local n = #ids
  if n == 0 then return ids end
  local out = table.create(n)
  local j = 1
  for i = 1, n do
    local v = ids[i]
    if v ~= remId then
      out[j] = v; j += 1
    end
  end
  return out
end

local function ensureArchetype(self, ids)
  -- ids must be sorted ascending
  local key = buildKeyFromIds(ids)
  local chunk = self.archetypes[key]
  if chunk then return chunk, key end

  -- build compSet for O(1) "has comp" checks
  local compSet = {}
  for i = 1, #ids do compSet[ids[i]] = true end

  chunk = {
    key = key,
    comps = table.clone(ids),   -- sorted array of compIds in this archetype
    compSet = compSet,          -- [compId] = true
    entities = {},              -- dense
    map = {},                   -- [entity] = row
    columns = {},               -- [compId] = dense array of data aligned with entities
  }
  self.archetypes[key] = chunk

  -- register in existing query caches this chunk satisfies
  for reqKey, reqIds in pairs(self.queryReqIds) do
    local ok = true
    for i = 1, #reqIds do
      if not compSet[reqIds[i]] then ok = false break end
    end
    if ok then
      table.insert(self.queryCache[reqKey], key)
    end
  end

  return chunk, key
end

local function appendToChunk(self, chunk, entity)
  local row = #chunk.entities + 1
  chunk.entities[row] = entity
  chunk.map[entity] = row
  self.entityChunk[entity] = chunk
  self.entityRow[entity] = row
  return row
end

local function swapRemoveRow(self, chunk, row)
  local last = #chunk.entities
  if last == 0 then return end

  if row ~= last then
    local moved = chunk.entities[last]
    chunk.entities[row] = moved
    chunk.entities[last] = nil
    chunk.map[moved] = row

    -- move all component columns
    for _, col in pairs(chunk.columns) do
      col[row] = col[last]
      col[last] = nil
    end

    self.entityRow[moved] = row
  else
    -- removing the last row
    chunk.entities[last] = nil
    for _, col in pairs(chunk.columns) do
      col[last] = nil
    end
  end
end

local function moveEntityBetweenArchetypes(self, entity, oldChunk, newChunk, newCompId, newData)
  -- remove from old
  local row = self.entityRow[entity]
  oldChunk.map[entity] = nil
  swapRemoveRow(self, oldChunk, row)

  -- add to new
  local newRow = appendToChunk(self, newChunk, entity)

  -- copy existing component data columns that exist in both chunks
  -- (for comps still present after add/remove)
  for compId, _ in pairs(oldChunk.compSet) do
    if newChunk.compSet[compId] then
      local oldCol = oldChunk.columns[compId]
      if oldCol then
        local col = newChunk.columns[compId]
        if not col then
          col = {}
          newChunk.columns[compId] = col
        end
        -- NOTE: oldRow may have changed after swapRemove; we used original 'row' before swap
        -- But we removed first; moved entity’s data was already copied or dropped above.
        -- We must read from 'row' BEFORE removal. So capture values prior to removal if needed.

        -- Since we removed first, we need the data before mutating.
        -- Fix: capture before calling swapRemoveRow.
      end
    end
  end
end

-- Slightly revised move with pre-capture to avoid reading after removal:
local function moveEntity(self, entity, newIds, newCompIdOrNil, newDataOrNil)
  local oldChunk = self.entityChunk[entity]
  local oldRow = self.entityRow[entity]

  -- capture existing values BEFORE removal
  local carry = {} -- [compId] = value
  for compId, _ in pairs(oldChunk.compSet) do
    local col = oldChunk.columns[compId]
    if col then
      carry[compId] = col[oldRow]
    end
  end

  -- ensure target
  local newChunk = ensureArchetype(self, newIds)

  -- remove from old
  oldChunk.map[entity] = nil
  swapRemoveRow(self, oldChunk, oldRow)

  -- add to new
  local newRow = appendToChunk(self, newChunk, entity)

  -- move carried data (only for comps still present)
  for compId, v in pairs(carry) do
    if newChunk.compSet[compId] then
      local col = newChunk.columns[compId]
      if not col then
        col = {}
        newChunk.columns[compId] = col
      end
      col[newRow] = v
    end
  end

  -- if this was an AddComponent, set its new data
  if newCompIdOrNil ~= nil and newDataOrNil ~= nil then
    local col = newChunk.columns[newCompIdOrNil]
    if not col then
      col = {}
      newChunk.columns[newCompIdOrNil] = col
    end
    col[newRow] = newDataOrNil
  end
end

-- === Entities ===

function World:RegisterEntity(entity: Instance): Instance
  if self.alive[entity] then
    Logger:Warn(`Entity: {entity} already registered. Cannot register!`)
    return
  end

  self.alive[entity] = true

  -- place into empty archetype ("")
  local emptyChunk = ensureArchetype(self, {}) -- empty comps
  appendToChunk(self, emptyChunk, entity)

  Logger:Info(`Entity: {entity} successfully registered!`)
  return entity
end

function World:DestroyEntity(entity: Instance)
  if not self.alive[entity] then
    Logger:Warn(`Entity: {entity} not found. Cannot destroy!`)
    return
  end

  self.alive[entity] = nil

  local chunk = self.entityChunk[entity]
  if chunk then
    local row = self.entityRow[entity]
    chunk.map[entity] = nil
    swapRemoveRow(self, chunk, row)
  end

  self.entityChunk[entity] = nil
  self.entityRow[entity] = nil

  Logger:Info(`Entity: {entity} successfully destroyed!`)
end

function World:HasEntity(entity: Instance): boolean
  return self.alive[entity] == true
end

-- === Components ===

function World:RegisterComponent(name: string, defaultData: {}?): string
  if self.componentIds[name] ~= nil then
    Logger:Warn(`Component: {name} already exists. Cannot register!`)
    return
  end

  local id = self.currComponentId
  self.componentIds[name] = id
  self.componentNames[id + 1] = name
  self.currComponentId += 1

  Logger:Info(`Component: {name} successfully registered!`)
  return name
end

function World:AddComponent(name: string, entity: Instance, data: {}?)
  if not self.alive[entity] then
    Logger:Warn(`Cannot add component to a non-registered entity: {entity}!`)
    return
  end
  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot add component: {name} because it hasn't been registered. Please register first!`)
    return
  end
  if data == nil then
    Logger:Warn(`Cannot add component: {name} because it has no data to assign to. Please add one.`)
    return
  end

  local chunk = self.entityChunk[entity]
  -- already has this component in this archetype? just write/overwrite value
  if chunk.compSet[id] then
    local col = chunk.columns[id]
    if not col then
      col = {}; chunk.columns[id] = col
    end
    col[self.entityRow[entity]] = data
    Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
    return
  end

  -- build new comp set (sorted) = old + id
  local newIds = sortedInsertUnique(chunk.comps, id)
  moveEntity(self, entity, newIds, id, data)

  Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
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

  local chunk = self.entityChunk[entity]
  if not chunk.compSet[id] then
    Logger:Warn(`Component: {name} is not owned by entity: {entity}. Cannot remove!`)
    return
  end

  local newIds = sortedRemoveIfPresent(chunk.comps, id)
  moveEntity(self, entity, newIds, nil, nil)

  Logger:Info(`Component: {name} successfully removed from entity {entity}!`)
end

function World:GetComponent(name: string, entity: Instance)
  if not self.alive[entity] then
    Logger:Warn(`Cannot get component's properties from a non-registered entity: {entity}!`)
    return
  end
  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot get component: {name} because it hasn't been registered. Please register first!`)
    return
  end

  local chunk = self.entityChunk[entity]
  if not chunk or not chunk.compSet[id] then return nil end
  local col = chunk.columns[id]
  if not col then return nil end
  return col[self.entityRow[entity]]
end

function World:HasComponent(name: string, entity: Instance): boolean
  if not self.alive[entity] then
    Logger:Warn(`Cannot check component's ownership from a non-registered entity of entity: {entity}!`)
    return
  end
  local id = self.componentIds[name]
  if id == nil then
    Logger:Warn(`cannot check component: {name} because it hasn't been registered. Please register first!`)
    return false
  end

  local chunk = self.entityChunk[entity]
  if not chunk then return false end
  if not chunk.compSet[id] then return false end
  local col = chunk.columns[id]
  return col ~= nil and col[self.entityRow[entity]] ~= nil
end

-- === Systems ===

function World:RegisterSystem(name: string, callback: (dt: number) -> (), priority: number?)
  for _, sys in ipairs(self.systems) do
    if sys.name == name then
      Logger:Warn(`System: {name} already exists. Cannot register!`)
      return
    end
  end

  priority = priority or 0
  table.insert(self.systems, { name = name, callback = callback, priority = priority })
  table.sort(self.systems, function(a, b) return a.priority > b.priority end)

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
-- QueryWith({ "A","B" }) -> iterator over matching archetypes; yields (entity, colA[row], colB[row], ...)
function World:QueryWith(requiredComponents: {string})
  -- resolve to IDs (sorted)
  local ids = table.create(#requiredComponents)
  for i = 1, #requiredComponents do
    local id = self.componentIds[requiredComponents[i]]
    if id == nil then
      Logger:Warn(`Component: {requiredComponents[i]} is not registered. Cannot use QueryWith!`)
      return function () return nil end
    end
    ids[i] = id
  end
  table.sort(ids)

  local reqKey = buildKeyFromIds(ids)

  if not self.queryCache[reqKey] then
    self.queryCache[reqKey] = {}
    self.queryReqIds[reqKey] = table.clone(ids)

    -- populate from existing archetypes
    for akey, chunk in pairs(self.archetypes) do
      local ok = true
      for i = 1, #ids do
        if not chunk.compSet[ids[i]] then ok = false break end
      end
      if ok then
        table.insert(self.queryCache[reqKey], akey)
      end
    end
  end

  local keys = self.queryCache[reqKey]
  if #keys == 0 then
    return function () return nil end
  end

  -- iteration state
  local k = 1
  local row = 0
  local chunk = self.archetypes[keys[k]]
  if not chunk then return function () return nil end end

  -- bind columns for this chunk
  local cols = table.create(#ids)
  for i = 1, #ids do
    cols[i] = chunk.columns[ids[i]]
  end

  return function ()
    while k <= #keys do
      row += 1
      local e = chunk.entities[row]
      if e then
        if #ids == 1 then
          return e, (cols[1] and cols[1][row] or nil)
        elseif #ids == 2 then
          return e,
            (cols[1] and cols[1][row] or nil),
            (cols[2] and cols[2][row] or nil)
        elseif #ids == 3 then
          return e,
            (cols[1] and cols[1][row] or nil),
            (cols[2] and cols[2][row] or nil),
            (cols[3] and cols[3][row] or nil)
        elseif #ids == 4 then
          return e,
            (cols[1] and cols[1][row] or nil),
            (cols[2] and cols[2][row] or nil),
            (cols[3] and cols[3][row] or nil),
            (cols[4] and cols[4][row] or nil)
        else
          local outN = #ids + 1
          local out = table.create(outN)
          out[1] = e
          for i = 1, #ids do
            local c = cols[i]
            out[i + 1] = c and c[row] or nil
          end
          return table.unpack(out, 1, outN)
        end
      else
        -- advance to next archetype
        k += 1
        row = 0
        if k <= #keys then
          chunk = self.archetypes[keys[k]]
          if not chunk then return nil end
          for i = 1, #ids do
            cols[i] = chunk.columns[ids[i]]
          end
        end
      end
    end
    return nil
  end
end

return World
