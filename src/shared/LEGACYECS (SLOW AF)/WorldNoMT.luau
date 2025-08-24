--!strict
-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)

-- === Module Table (no metatable OOP; pointer-based) ===
local World = {}
export type World = Types.World

-- Forward-declare method function pointers (Luau type hints optional)
local RegisterEntity: (self: World, entity: Instance) -> Instance
local DestroyEntity: (self: World, entity: Instance) -> ()
local HasEntity: (self: World, entity: Instance) -> boolean
local RegisterComponent: (self: World, name: string) -> string
local SetComponent: (self: World, name: string, entity: Instance, data: any) -> ()
local RemoveComponent: (self: World, name: string, entity: Instance) -> ()
local GetComponentData: (self: World, name: string, entity: Instance) -> any
local HasComponent: (self: World, name: string, entity: Instance) -> boolean
local RegisterSystem: (self: World, name: string, cb: (number)->(), priority: number?) -> ()
local RemoveSystem: (self: World, name: string) -> ()
local UpdateSystems: (self: World, dt: number) -> ()
local QueryWith: (self: World, requiredComponents: {string}) -> (() -> ...any)

-- === Constructor (bind function pointers directly on the instance) ===
function World.new(): Types.World
	local self = {
		-- Entities
		alive = {},                    -- [entity] = true
		entityArchetypes = {},        -- [entity] = archetype
		entityRowsInArchetype = {},   -- [entity] = integer row

		-- Components
		componentIds = {},           -- [componentName] = numeric id (0..)
		componentNames = {},         -- [id] = name
		currComponentId = 0,         -- next id to assign

		-- Archetypes
		-- key = sorted compIds string (e.g. "0:3:12")
		archetypes = {},             -- [key] = archetype
		archetypeEdges = {},         -- [archKey] = { [compId] = destArchetype } (bidirectional)

		-- Queries
		queryCache = {},             -- [reqKey] = { archetypeKey, ... }
		queryReqComponentIds = {},   -- [reqKey] = { compId, ... }

		-- Systems
		systems = {},
	} :: any

	-- Bind methods as function pointers (pointer-based OOP)
	self.RegisterEntity = RegisterEntity
	self.DestroyEntity = DestroyEntity
	self.HasEntity = HasEntity
	self.RegisterComponent = RegisterComponent
	self.SetComponent = SetComponent
	self.RemoveComponent = RemoveComponent
	self.GetComponentData = GetComponentData
	self.HasComponent = HasComponent
	self.RegisterSystem = RegisterSystem
	self.RemoveSystem = RemoveSystem
	self.UpdateSystems = UpdateSystems
	self.QueryWith = QueryWith

	return self
end

-- === Helpers ===
local function buildArchetypeKey(compIds: {number}): string
	if #compIds == 0 then return "" end
	local tbl = table.create(#compIds)
	for i = 1, #compIds do tbl[i] = tostring(compIds[i]) end
	return table.concat(tbl, ":")
end

local function sortedInsert(oldCompIds: {number}, idToAdd: number): {number}
	local N = #oldCompIds
	local res = table.create(N + 1)
	local inserted = false
	local j = 1
	for i = 1, N do
		local v = oldCompIds[i]
		if not inserted and idToAdd < v then
			res[j] = idToAdd; j += 1; inserted = true
		end
		res[j] = v; j += 1
	end
	if not inserted then res[j] = idToAdd end
	return res
end

local function sortedRemove(oldCompIds: {number}, idToRemove: number): {number}
	local N = #oldCompIds
	if N == 0 then return oldCompIds end
	local res = table.create(math.max(0, N - 1))
	local j = 1
	for i = 1, N do
		local v = oldCompIds[i]
		if v ~= idToRemove then res[j] = v; j += 1 end
	end
	return res
end

-- Edge helpers (cached transitions)
local function getEdgeTable(world: World, archKey: string)
	local t = world.archetypeEdges[archKey]
	if not t then
		t = {}
		world.archetypeEdges[archKey] = t
	end
	return t
end

-- === Archetypes ===
local function getArchetype(world: World, compIds: {number})
	local archetypeKey = buildArchetypeKey(compIds)
	local archetype = world.archetypes[archetypeKey]
	if archetype then return archetype, archetypeKey end

	-- Create new archetype
	local hasComp = {}
	for i = 1, #compIds do hasComp[compIds[i]] = true end

	archetype = {
		key = archetypeKey,
		entities = {},              -- dense entity array
		entityRows = {},            -- [entity] = row
		compIds = compIds,          -- sorted ids
		hasComp = hasComp,          -- set
		compCols = {},              -- [compId] = column (dense data)
	}

	world.archetypes[archetypeKey] = archetype
	-- Ensure edge table exists for this node
	getEdgeTable(world, archetypeKey)

	-- Register in existing query caches
	for reqKey, reqComponentIds in pairs(world.queryReqComponentIds) do
		local ok = true
		for i = 1, #reqComponentIds do
			if not hasComp[reqComponentIds[i]] then ok = false; break end
		end
		if ok then table.insert(world.queryCache[reqKey], archetypeKey) end
	end

	return archetype, archetypeKey
end

local function appendEntityToArchetype(world: World, entity: Instance, archetype): number
	local row = #archetype.entities + 1
	archetype.entities[row] = entity
	archetype.entityRows[entity] = row
	world.entityArchetypes[entity] = archetype
	world.entityRowsInArchetype[entity] = row
	return row
end

local function removeEntityFromArchetype(world: World, entity: Instance, archetype)
	local rowToSwap = archetype.entityRows[entity]
	local last = #archetype.entities
	if rowToSwap ~= last then
		local toMove = archetype.entities[last]
		archetype.entities[rowToSwap] = toMove
		archetype.entities[last] = nil
		archetype.entityRows[toMove] = rowToSwap
		for _, col in pairs(archetype.compCols) do
			col[rowToSwap] = col[last]
			col[last] = nil
		end
		world.entityRowsInArchetype[toMove] = rowToSwap
	else
		archetype.entities[last] = nil
		for _, col in pairs(archetype.compCols) do col[last] = nil end
	end
	archetype.entityRows[entity] = nil
end

local function migrateEntity(
	world: World,
	entity: Instance,
	from,
	to,
	newId: number?,
	newData: any?
)
	local oldRow = world.entityRowsInArchetype[entity]
	local newRow = appendEntityToArchetype(world, entity, to)
	-- Copy columns that exist in both
	for oldCompId, oldCol in pairs(from.compCols) do
		if to.hasComp[oldCompId] then
			local dst = to.compCols[oldCompId]
			if not dst then dst = {}; to.compCols[oldCompId] = dst end
			dst[newRow] = oldCol[oldRow]
		end
	end
	-- Remove from source (swap-remove)
	removeEntityFromArchetype(world, entity, from)
	-- If we just added a new component, set its data now
	if newId and newData ~= nil then
		local col = to.compCols[newId]
		if not col then col = {}; to.compCols[newId] = col end
		col[newRow] = newData
	end
end

-- Traverse + cache: add component -> destination archetype
local function traverseAdd(world: World, from, id: number)
	local fromKey = from.key
	local edge = getEdgeTable(world, fromKey)
	local to = edge[id]
	if to then return to end
	local dstIds = sortedInsert(from.compIds, id)
	to = (getArchetype(world, dstIds))
	edge[id] = to
	-- Create reverse edge for remove on destination
	getEdgeTable(world, to.key)[id] = from
	return to
end

-- Traverse + cache: remove component -> destination archetype
local function traverseRemove(world: World, from, id: number)
	local fromKey = from.key
	local edge = getEdgeTable(world, fromKey)
	local to = edge[id]
	if to then return to end
	local dstIds = sortedRemove(from.compIds, id)
	to = (getArchetype(world, dstIds))
	edge[id] = to
	-- Reverse edge
	getEdgeTable(world, to.key)[id] = from
	return to
end

-- === Entities ===
function RegisterEntity(self: World, entity: Instance): Instance
	if self.alive[entity] then
		Logger:Warn(`Entity: {entity} already registered. Cannot register!`)
		return
	end
	self.alive[entity] = true
	local emptyArch = (getArchetype(self, select(1, {})))  -- ensure empty archetype
	appendEntityToArchetype(self, entity, emptyArch)
	Logger:Info(`Entity: {entity} successfully registered!`)
	return entity
end

function DestroyEntity(self: World, entity: Instance)
	if not self.alive[entity] then
		Logger:Warn(`Entity: {entity} not found. Cannot destroy!`)
		return
	end
	self.alive[entity] = nil
	local archetype = self.entityArchetypes[entity]
	removeEntityFromArchetype(self, entity, archetype)
	self.entityArchetypes[entity] = nil
	self.entityRowsInArchetype[entity] = nil
	Logger:Info(`Entity: {entity} successfully destroyed!`)
end

function HasEntity(self: World, entity: Instance): boolean
	return self.alive[entity] == true
end

-- === Components ===
function RegisterComponent(self: World, name: string): string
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

function SetComponent(self: World, name: string, entity: Instance, data: any)
	if not self.alive[entity] then
		Logger:Warn(`Cannot set component to a non-registered entity: {entity}!`)
		return
	end
	local id = self.componentIds[name]
	if id == nil then
		Logger:Warn(`Cannot set component: {name} because it hasn't been registered. Please register first!`)
		return
	end
	if data == nil then
		Logger:Warn(`Cannot set component: {name} because it has no data to assign to. Please add one.`)
		return
	end
	local from = self.entityArchetypes[entity]
	-- Fast path: rewrite in-place if component already exists
	if from.hasComp[id] then
		local col = from.compCols[id]
		if not col then col = {}; from.compCols[id] = col end
		col[self.entityRowsInArchetype[entity]] = data
		Logger:Info(`Component: {name} updated on entity: {entity}!`)
		return
	end
	-- Transition to new archetype via cached edge
	local to = traverseAdd(self, from, id)
	migrateEntity(self, entity, from, to, id, data)
	Logger:Info(`Component: {name} successfully added to entity: {entity}!`)
end

function RemoveComponent(self: World, name: string, entity: Instance)
	if not self.alive[entity] then
		Logger:Warn(`Cannot remove component from a non-registered entity: {entity}!`)
		return
	end
	local id = self.componentIds[name]
	if id == nil then
		Logger:Warn(`cannot remove component: {name} because it hasn't been registered. Please register first!`)
		return
	end
	local from = self.entityArchetypes[entity]
	if not from.hasComp[id] then
		Logger:Warn(`Component: {name} is not owned by entity: {entity}. Cannot remove!`)
		return
	end
	local to = traverseRemove(self, from, id)
	migrateEntity(self, entity, from, to, nil, nil)
	Logger:Info(`Component: {name} successfully removed from entity {entity}!`)
end

function GetComponentData(self: World, name: string, entity: Instance): any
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

function HasComponent(self: World, name: string, entity: Instance): boolean
	if not self.alive[entity] then
		Logger:Warn(`Cannot check component's ownership from a non-registered entity: {entity}!`)
		return false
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
function RegisterSystem(self: World, name: string, callback: (dt: number) -> (), priority: number?)
	for _, sys in ipairs(self.systems) do
		if sys.name == name then
			Logger:Warn(`System: {name} already exists. Cannot register!`)
			return
		end
	end
	priority = priority or 0
	table.insert(self.systems, { name = name, callback = callback, priority = priority })
	table.sort(self.systems, function(x, y) return x.priority > y.priority end)
	Logger:Info(`System: {name} successfully registered!`)
end

function RemoveSystem(self: World, name: string)
	for i, sys in ipairs(self.systems) do
		if sys.name == name then
			table.remove(self.systems, i)
			Logger:Info(`System: {name} successfully removed!`)
			return
		end
	end
	Logger:Warn(`System: {name} does not exist. Cannot remove!`)
end

function UpdateSystems(self: World, dt: number)
	for _, sys in ipairs(self.systems) do sys.callback(dt) end
end

-- === Queries ===
-- QueryWith({ "A","B" }) -> iterator yielding (entity, A[row], B[row], ...)
function QueryWith(self: World, requiredComponents: {})
	if not requiredComponents then
		Logger:Warn("Cannot query with a nil components table. If you want to query entities with no component, please do: {} instead!")
		return
	end
	-- Convert to sorted IDs
	local compIds = table.create(#requiredComponents)
	for i = 1, #requiredComponents do
		local id = self.componentIds[requiredComponents[i]]
		if id == nil then
			Logger:Warn(`Component: {requiredComponents[i]} is not registered. Cannot use QueryWith!`)
			return function () return nil end
		end
		compIds[i] = id
	end
	table.sort(compIds)
	local reqKey = buildArchetypeKey(compIds)
	if not self.queryCache[reqKey] then
		self.queryCache[reqKey] = {}
		self.queryReqComponentIds[reqKey] = table.clone(compIds)
		for archKey, archetype in pairs(self.archetypes) do
			local ok = true
			for i = 1, #compIds do if not archetype.hasComp[compIds[i]] then ok = false; break end end
			if ok then table.insert(self.queryCache[reqKey], archKey) end
		end
	end
	local arcKeys = self.queryCache[reqKey]
	local arcKeysSize = #arcKeys
	if arcKeysSize == 0 then return function () return nil end end
	local k = 1
	local row = 0
	local archetype = self.archetypes[arcKeys[k]]
	if not archetype then return function () return nil end end
	local compN = #compIds
	local cols = table.create(compN)
	for i = 1, compN do cols[i] = archetype.compCols[compIds[i]] end
	local A,B,C,D
	if compN <= 4 then A,B,C,D = cols[1], cols[2], cols[3], cols[4] end
	return function ()
		while k <= arcKeysSize do
			row += 1
			local e = archetype.entities[row]
			if e then
				if compN == 1 then return e, A[row]
				elseif compN == 2 then return e, A[row], B[row]
				elseif compN == 3 then return e, A[row], B[row], C[row]
				elseif compN == 4 then return e, A[row], B[row], C[row], D[row]
				else
					local outN = compN + 1
					local out = table.create(outN); out[1] = e
					for i = 1, compN do local c = cols[i]; out[i+1] = c and c[row] or nil end
					return table.unpack(out, 1, outN)
				end
			else
				k += 1; row = 0
				if k <= arcKeysSize then
					archetype = self.archetypes[arcKeys[k]]; if not archetype then return nil end
					for i = 1, compN do cols[i] = archetype.compCols[compIds[i]] end
					if compN <= 4 then A,B,C,D = cols[1], cols[2], cols[3], cols[4] end
				end
			end
		end
		return nil
	end
end

return World
