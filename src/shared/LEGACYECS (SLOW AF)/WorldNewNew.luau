-- DenseECS.lua
-- A compact, fast ECS with dense archetype chunks and swap-remove.

local DenseECS = {}
DenseECS.__index = DenseECS

-- Helpers
local function buildKeyFromSig(sigChunks)
	-- Build "a:b:c" from numeric chunks; avoids tostring(nil) by 0 fallback.
	local t = table.create(#sigChunks)
	for i = 1, #sigChunks do
		t[i] = tostring(sigChunks[i] or 0)
	end
	return table.concat(t, ":")
end

local function setBit(chunks, compId)
	local chunkIdx = math.floor(compId / 32) + 1
	local bit = compId % 32
	chunks[chunkIdx] = bit32.bor(chunks[chunkIdx] or 0, bit32.lshift(1, bit))
end

local function clearBit(chunks, compId)
	local chunkIdx = math.floor(compId / 32) + 1
	local bit = compId % 32
	local cur = chunks[chunkIdx] or 0
	chunks[chunkIdx] = bit32.band(cur, bit32.bnot(bit32.lshift(1, bit)))
end

local function hasAllBits(hay, needle)
	for i = 1, math.max(#hay, #needle) do
		local hb = hay[i] or 0
		local nb = needle[i] or 0
		if bit32.band(hb, nb) ~= nb then return false end
	end
	return true
end

-- ctor
function DenseECS.new()
	return setmetatable({
		-- entity bookkeeping
		alive = {},                -- [entity] = true
		entitySig = {},            -- [entity] = sigChunks (array of uint32)
		entityChunk = {},          -- [entity] = chunk table
		entityRow = {},            -- [entity] = integer row within chunk

		-- components
		compId = {},               -- [name] = numeric id (0..)
		compName = {},             -- [id+1] = name
		compCount = 0,

		-- archetypes / chunks by signature key
		chunks = {},               -- [sigKey] = { entities, entityIdx, sig, cols = { [compId] = {} } }

		-- query cache
		queryKeys = {},            -- [reqKey] = array of sigKeys that satisfy it
		queryReqMask = {},         -- [reqKey] = reqMaskChunks
	}, DenseECS)
end

-- == Components ==

function DenseECS:RegisterComponent(name: string)
	if self.compId[name] then return name end
	local id = self.compCount
	self.compId[name] = id
	self.compName[id + 1] = name
	self.compCount += 1
	return name
end

-- == Entities ==

function DenseECS:RegisterEntity(entity: Instance)
	if self.alive[entity] then return entity end
	self.alive[entity] = true

	-- empty signature []
	local sig = {}
	self.entitySig[entity] = sig

	-- ensure empty chunk exists
	local key = buildKeyFromSig(sig)
	local chunk = self.chunks[key]
	if not chunk then
		chunk = {
			entities = {},
			entityIdx = {}, -- [entity] = row
			sig = table.clone(sig),
			cols = {},      -- [compId] = dense array
		}
		self.chunks[key] = chunk
		-- also register in existing query caches
		for reqKey, reqMask in pairs(self.queryReqMask) do
			if hasAllBits(chunk.sig, reqMask) then
				table.insert(self.queryKeys[reqKey], key)
			end
		end
	end

	-- append
	local row = #chunk.entities + 1
	chunk.entities[row] = entity
	chunk.entityIdx[entity] = row
	self.entityChunk[entity] = chunk
	self.entityRow[entity] = row
	return entity
end

local function swapRemoveRow(chunk, row, entityChunk, entityRow)
	local last = #chunk.entities
	if row ~= last then
		local moved = chunk.entities[last]
		chunk.entities[row] = moved
		chunk.entities[last] = nil

		chunk.entityIdx[moved] = row
		-- move all component columns
		for _, col in pairs(chunk.cols) do
			col[row] = col[last]
			col[last] = nil
		end

		entityRow[moved] = row
	else
		-- removing the last row
		chunk.entities[last] = nil
		for _, col in pairs(chunk.cols) do
			col[last] = nil
		end
	end
end

function DenseECS:DestroyEntity(entity: Instance)
	if not self.alive[entity] then return end
	self.alive[entity] = nil

	local chunk = self.entityChunk[entity]
	if chunk then
		local row = self.entityRow[entity]
		chunk.entityIdx[entity] = nil
		swapRemoveRow(chunk, row, self.entityChunk, self.entityRow)
	end

	self.entitySig[entity] = nil
	self.entityChunk[entity] = nil
	self.entityRow[entity] = nil
end

-- == Component ops ==

local function ensureChunk(self, sigChunks)
	local key = buildKeyFromSig(sigChunks)
	local chunk = self.chunks[key]
	if chunk then return chunk end

	-- create new chunk; allocate only the columns we need lazily
	chunk = {
		entities = {},
		entityIdx = {},
		sig = table.clone(sigChunks),
		cols = {}, -- created on demand when a comp appears here
	}
	self.chunks[key] = chunk

	-- register in cached queries that the new sig satisfies
	for reqKey, reqMask in pairs(self.queryReqMask) do
		if hasAllBits(chunk.sig, reqMask) then
			table.insert(self.queryKeys[reqKey], key)
		end
	end

	return chunk
end

local function moveEntity(self, entity, newSig, newCompIdOrNil, newDataOrNil)
	-- old placement
	local oldChunk = self.entityChunk[entity]
	local oldRow = self.entityRow[entity]

	-- remove from old chunk (swap-remove O(1))
	oldChunk.entityIdx[entity] = nil
	swapRemoveRow(oldChunk, oldRow, self.entityChunk, self.entityRow)

	-- ensure target chunk exists
	local target = ensureChunk(self, newSig)

	-- append to target
	local row = #target.entities + 1
	target.entities[row] = entity
	target.entityIdx[entity] = row
	self.entityChunk[entity] = target
	self.entityRow[entity] = row
	self.entitySig[entity] = table.clone(newSig) -- keep per-entity copy (tiny table)

	-- if this move was an AddComponent, set its column data
	if newCompIdOrNil ~= nil and newDataOrNil ~= nil then
		local col = target.cols[newCompIdOrNil]
		if not col then
			col = {}
			target.cols[newCompIdOrNil] = col
		end
		col[row] = newDataOrNil
	end
end

function DenseECS:AddComponent(name: string, entity: Instance, data: {}?)
	if not self.alive[entity] then return end
	local id = self.compId[name]
	if id == nil then return end
	if data == nil then return end

	-- compute new signature
	local sig = table.clone(self.entitySig[entity])
	setBit(sig, id)

	-- fast path: if already present, just overwrite column value
	local chunk = self.entityChunk[entity]
	if chunk then
		local col = chunk.cols[id]
		if col and hasAllBits(chunk.sig, sig) then
			col[self.entityRow[entity]] = data
			return
		end
	end

	-- otherwise move to the new chunk and write the new column value
	moveEntity(self, entity, sig, id, data)
end

function DenseECS:RemoveComponent(name: string, entity: Instance)
	if not self.alive[entity] then return end
	local id = self.compId[name]
	if id == nil then return end

	local oldChunk = self.entityChunk[entity]
	if not oldChunk then return end

	-- if it doesn't have this component in this chunk, nothing to do
	if not oldChunk.cols[id] then return end
	-- compute new signature
	local sig = table.clone(self.entitySig[entity])
	clearBit(sig, id)

	-- move to the new chunk; data for other columns migrates implicitly by position
	moveEntity(self, entity, sig, nil, nil)
end

function DenseECS:GetComponent(name: string, entity: Instance)
	local id = self.compId[name]
	if id == nil then return nil end
	local chunk = self.entityChunk[entity]
	if not chunk then return nil end
	local col = chunk.cols[id]
	if not col then return nil end
	return col[self.entityRow[entity]]
end

function DenseECS:HasComponent(name: string, entity: Instance): boolean
	local id = self.compId[name]
	if id == nil then return false end
	local chunk = self.entityChunk[entity]
	if not chunk then return false end
	local col = chunk.cols[id]
	if not col then return false end
	return col[self.entityRow[entity]] ~= nil
end

function DenseECS:HasEntity(entity: Instance): boolean
	return self.alive[entity] == true
end

-- == Queries ==
-- QueryWith({ "A","B" }) returns iterator over entities that have all required components,
-- yielding (entity, compA, compB, ...) with columns read directly by row index.
function DenseECS:QueryWith(requiredComponents: {string})
	-- resolve IDs + build mask
	local reqIds = table.create(#requiredComponents)
	local reqMask = {}
	for i = 1, #requiredComponents do
		local id = self.compId[requiredComponents[i]]
		if id == nil then
			-- unknown comp -> empty iterator
			return function() return nil end
		end
		reqIds[i] = id
		setBit(reqMask, id)
	end

	local reqKey = buildKeyFromSig(reqMask)

	-- warm cache: list of signature keys that satisfy req
	if not self.queryKeys[reqKey] then
		self.queryKeys[reqKey] = {}
		self.queryReqMask[reqKey] = table.clone(reqMask)
		for sigKey, chunk in pairs(self.chunks) do
			if hasAllBits(chunk.sig, reqMask) then
				table.insert(self.queryKeys[reqKey], sigKey)
			end
		end
	end

	local keys = self.queryKeys[reqKey]
	if #keys == 0 then
		return function() return nil end
	end

	-- iteration state
	local k = 1
	local row = 0
	local chunk = self.chunks[keys[k]]
	if not chunk then return function() return nil end end

	-- prebind columns for this chunk
	local cols = table.create(#reqIds)
	for i = 1, #reqIds do
		cols[i] = chunk.cols[reqIds[i]] -- may be nil if column created lazily
	end

	return function()
		while k <= #keys do
			row += 1
			local e = chunk.entities[row]
			if e then
				-- fast returns for <= 4 comps
				if #reqIds == 0 then
					return e
				elseif #reqIds == 1 then
					return e, (cols[1] and cols[1][row] or nil)
				elseif #reqIds == 2 then
					return e, (cols[1] and cols[1][row] or nil), (cols[2] and cols[2][row] or nil)
				elseif #reqIds == 3 then
					return e,
						(cols[1] and cols[1][row] or nil),
						(cols[2] and cols[2][row] or nil),
						(cols[3] and cols[3][row] or nil)
				elseif #reqIds == 4 then
					return e,
						(cols[1] and cols[1][row] or nil),
						(cols[2] and cols[2][row] or nil),
						(cols[3] and cols[3][row] or nil),
						(cols[4] and cols[4][row] or nil)
				else
					local out = table.create(#reqIds + 1)
					out[1] = e
					for i = 1, #reqIds do
						local c = cols[i]
						out[i + 1] = c and c[row] or nil
					end
					return table.unpack(out, 1, #reqIds + 1)
				end
			else
				-- advance chunk
				k += 1
				row = 0
				if k <= #keys then
					chunk = self.chunks[keys[k]]
					if not chunk then return nil end
					-- rebind columns for this chunk
					for i = 1, #reqIds do
						cols[i] = chunk.cols[reqIds[i]]
					end
				end
			end
		end
		return nil
	end
end

return DenseECS
