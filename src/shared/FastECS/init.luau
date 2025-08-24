-- === Dependencies ===
local Types = require(script.Types)

-- === Types ===
export type Universe = Types.Universe
export type World = Types.World
export type IdBlocks  = Types.IdBlocks
export type ArchetypeId = Types.ArchetypeId
export type Archetype = Types.Archetype
export type ArchetypeEdge = Types.ArchetypeEdge
export type EntityId = Types.EntityId
export type EntityRecord = Types.EntityRecord
export type ComponentId = Types.ComponentId
export type ComponentRecord = Types.ComponentRecord
export type ComponentData = Types.ComponentData
export type QueryId = Types.QueryId
export type Query = Types.Query
export type Column = Types.Column
export type System = Types.System
export type SystemCallback = Types.SystemCallback

-- === Constants ===
local MAX_ENTITIES = 1e6

-- === Helpers ===
local function build_archetype_id(blocks: IdBlocks): ArchetypeId
  return table.concat(blocks, ":")
end

local function build_query_id(with: IdBlocks, without: IdBlocks): QueryId
  return `{build_archetype_id(with)}|{build_archetype_id(without)}`
end

local function is_compatible(query: Query, archetype: Archetype): boolean
  local with_id_blocks = query.with_id_blocks
  local without_id_blocks = query.without_id_blocks
  local archetype_id_blocks = archetype.id_blocks

  for i, query_bits in with_id_blocks do
    local archetype_bits = archetype_id_blocks[i]
    if not archetype_bits then return false end

    if bit32.band(query_bits, archetype_bits) ~= query_bits then
      return false
    end
  end

  for i, query_bits in without_id_blocks do
    local archetype_bits = archetype_id_blocks[i]
    if not archetype_bits then return true end

    if bit32.band(query_bits, archetype_bits) ~= 0 then
      return false
    end
  end

  return true
end

-- === World ===
local function new_world(): World
  local archetypes = {} :: {[ArchetypeId]: Archetype}
  local entities = {} :: {[EntityId]: EntityRecord} -- Entities can only be located in one archetype at a time
  local component_binaries = {} :: {[ComponentId]: number}
  local queries = {} :: {[QueryId]: Query}
  local systems = {} :: {System}

  local curr_component_id = 0
  local curr_entity_id = 0

  local ROOT_ARCHETYPE: Archetype

  -- === Helpers ===
  local function build_id_blocks(component_ids: {ComponentId}): IdBlocks
    local blocks = {}

    -- Order of iteration doesn't matter...
    local highest = 0
    for _, compId in component_ids do
      local block = math.floor((compId - 1) / 32) + 1
      highest = math.max(highest, block)

      blocks[block] = bit32.bor((blocks[block] or 0), component_binaries[compId])
    end

    -- Fill the empty block with zeros
    for i = 1, highest - 1 do
      if not blocks[i] then
        blocks[i] = 0
      end
    end

    return blocks
  end

  -- === Archetype ===
  local function new_archetype(id: ArchetypeId, id_blocks: IdBlocks, component_ids: {ComponentId}): Archetype
    local archetype: Archetype = {
      id = id,
      id_blocks = id_blocks,
      entity_ids = {},
      component_ids = component_ids,
      row_len = 0, -- Default (no entity added yet)
      col_len = #component_ids,
      columns = {},
      component_col_idx = {},
      next_edges = {},
      prev_edges = {}
    }

    for i, compId in component_ids do
      archetype.columns[i] = {}
      archetype.component_col_idx[compId] = i
    end

    -- Register in query caches
    for _, query in queries do
      if is_compatible(query, archetype) then
        table.insert(query.compatible_archetypes, archetype)
      end
    end

    return archetype
  end

  local function get_archetype(component_ids: {ComponentId}): Archetype
    local archetype_id_blocks = build_id_blocks(component_ids)
    local archetype_id = build_archetype_id(archetype_id_blocks)
    local archetype = archetypes[archetype_id]

    if archetype then return archetype end

    -- If doesn't exist, create one
    archetype = new_archetype(archetype_id, archetype_id_blocks, component_ids)
    archetypes[archetype_id] = archetype

    return archetype
  end

  -- === Queries ===
  local function new_query(
    id: ArchetypeId, 
    with_id_blocks: IdBlocks,
    without_id_blocks: IdBlocks,
    with: {ComponentId}, 
    without: {ComponentId}
  ): Query

    local query = {
      id = id,
      with_id_blocks = with_id_blocks,
      without_id_blocks = without_id_blocks,
      filter_with = with,
      filter_without = without,
      compatible_archetypes = {}
    }

    local compatibles = query.compatible_archetypes
    local i = #compatibles + 1
    for _, archetype in archetypes do
      if is_compatible(query, archetype) then
        compatibles[i] = archetype
        i += 1
      end
    end

    return query
  end

  local function get_query(with: {ComponentId}, without: {ComponentId}): Query
    local with_id_blocks = build_id_blocks(with)
    local without_id_blocks = build_id_blocks(without)
    local query_id = build_query_id(with_id_blocks, without_id_blocks)
    local query = queries[query_id]

    if query then return query end

    query = new_query(query_id, with_id_blocks, without_id_blocks, with, without)
    queries[query_id] = query

    return query
  end

  local function append_entity_to_archetype(entity: EntityId, archetype: Archetype, row_data: {ComponentData})
    local row_to_append_to = archetype.row_len + 1
    local cols = archetype.columns

    for i, col in cols do
      col[row_to_append_to] = row_data[i]
    end

    local entity_record = entities[entity]
    entity_record.row = row_to_append_to
    entity_record.archetype = archetype

    archetype.entity_ids[row_to_append_to] = entity
    archetype.row_len = row_to_append_to
  end

  local function move_entity(entity: EntityId, from: Archetype, edge: ArchetypeEdge, new_data: ComponentData?)
    local entity_record = entities[entity]

    local to = edge.destination
    local old_row = entity_record.row
    local old_cols = from.columns
    local new_cols = to.columns

    local remap = edge.remap
    local row_to_append_to = to.row_len + 1

    -- Append new row by carrying old columns' data
    for i, col in new_cols do
      local old_col_idx = remap[i]

      if old_col_idx then
        col[row_to_append_to] = old_cols[old_col_idx][old_row]
      else
        col[row_to_append_to] = new_data
      end
    end

    -- Entity changes
    entity_record.row = row_to_append_to
    entity_record.archetype = to

    to.entity_ids[row_to_append_to] = entity
    to.row_len = row_to_append_to

    -- Swap remove row (entity) from old archetype
    local old_entity_ids = from.entity_ids
    local last_row = from.row_len

    if old_row ~= last_row then
      for _, col in old_cols do
        col[old_row] = col[last_row]
      end

      -- Find the entity that was swapped
      local moved_id = old_entity_ids[last_row]
      
      entities[moved_id].row = old_row
      old_entity_ids[old_row] = moved_id
    end

    -- Remove last row
    for _, col in old_cols do
      col[last_row] = nil
    end
    old_entity_ids[last_row] = nil
    from.row_len = last_row - 1
  end

  ROOT_ARCHETYPE = get_archetype({})

  -- === APIs ===
  local function register_entity(): EntityId
    curr_entity_id += 1

    entities[curr_entity_id] = {}

    append_entity_to_archetype(curr_entity_id, ROOT_ARCHETYPE)

    return curr_entity_id
  end

  local function register_component(): ComponentId
    curr_component_id += 1

    component_binaries[curr_component_id] = bit32.lshift(1, (curr_component_id - 1) % 32)

    return curr_component_id
  end

  local function set_component(component: ComponentId, entity: EntityId, data: ComponentData?)
    local entity_record = entities[entity]
    local entity_archetype = entity_record.archetype or ROOT_ARCHETYPE

    -- Check whether this entity already has this compoennt, if so, just modify the data
    local curr_component_col_idx = entity_archetype.component_col_idx
    local idx = curr_component_col_idx[component]
    if idx then
      entity_archetype.columns[idx][entity_record.row] = data
      return
    end

    -- Get the edge for this specific component
    local next_edges = entity_archetype.next_edges
    local next_edge = next_edges[component]

    -- No cache yet, cache the next edge
    if not next_edge then
      next_edge = {}

      local component_ids = table.clone(entity_archetype.component_ids)
      component_ids[entity_archetype.col_len + 1] = component

      local next_archetype = get_archetype(component_ids)
      local next_component_col_idx = next_archetype.component_col_idx

      -- Cache a remap for fast lookup from curr --> next
      local next_remap = {}
      for compId, next_col in next_component_col_idx do
        local curr_col = curr_component_col_idx[compId]
        next_remap[next_col] = curr_col
      end

      next_edge.destination = next_archetype
      next_edge.remap = next_remap

      next_edges[component] = next_edge

      -- Cache a remap for fast lookup from next --> curr
      local curr_remap = {}
      for compId, curr_col in curr_component_col_idx do
        local next_col = next_component_col_idx[compId]
        curr_remap[curr_col] = next_col
      end

      local prev_edges = next_archetype.prev_edges
      local curr_edge = prev_edges[component]

      if not curr_edge then
        curr_edge = {}
        prev_edges[component] = curr_edge
      end
      
      curr_edge.destination = entity_archetype
      curr_edge.remap = curr_remap
    end

    move_entity(entity, entity_archetype, next_edge, data)
  end

  local function get_component(component: ComponentId, entity: EntityId): ComponentData
    local entity_record = entities[entity]
    local entity_archetype = entity_record.archetype

    -- Entity does not own the component
    local colIdx = entity_archetype.component_col_idx[component]
    if not colIdx then
      return
    end
    
    return entity_archetype.columns[colIdx][entity_record.row]
  end

  local function remove_component(component: ComponentId, entity: EntityId)
    local entity_record = entities[entity]
    local entity_archetype = entity_record.archetype

    -- Check whether the entity has this component or not
    local curr_component_col_idx = entity_archetype.component_col_idx
    local idx = curr_component_col_idx[component]
    if not idx then return end

    -- Get the prev edge for this specific component
    local prev_edges = entity_archetype.prev_edges
    local prev_edge = prev_edges[component]

    -- No cache yet, cache the prev edge
    if not prev_edge then
      prev_edge = {}

      local component_ids = table.clone(entity_archetype.component_ids)

      -- Swap remove (ORDER DOESN'T MATTER USING BITMASK)
      local last = entity_archetype.col_len
      component_ids[idx] = component_ids[last]
      component_ids[last] = nil

      local prev_archetype = get_archetype(component_ids)

      local curr_component_col_idx = entity_archetype.component_col_idx
      local prev_component_col_idx = prev_archetype.component_col_idx

      -- Cache curr --> prev
      local prev_remap = {}
      for compId, prev_col in prev_component_col_idx do
        local curr_col = curr_component_col_idx[compId]
        prev_remap[prev_col] = curr_col
      end

      prev_edge.destination = prev_archetype
      prev_edge.remap = prev_remap

      prev_edges[component] = prev_edge

      -- Cache prev --> curr
      local curr_remap = {}
      for compId, curr_col in curr_component_col_idx do
        local prev_col = prev_component_col_idx[compId]
        curr_remap[curr_col] = prev_col
      end

      local next_edges = prev_archetype.next_edges
      local curr_edge = next_edges[component]

      if not curr_edge then
        curr_edge = {}
        next_edges[component] = curr_edge
      end
      
      curr_edge.destination = entity_archetype
      curr_edge.remap = curr_remap
    end

    move_entity(entity, entity_archetype, prev_edge)
  end

  local function query_entities(with: {ComponentId}?, without: {ComponentId}?)
    -- Get query (build new or get cached one)
    local query = get_query(with or {}, without or {})

    -- Get current archetype
    local compatible_archetypes = query.compatible_archetypes
    local arch_idx = 0
    local arch

    -- Local state for the current archetype
    local entity_ids
    local row_idx
    local component_col_idx
    local cols

    -- Bind requested component ids and prebind their columns for this archetype
    local A, B, C, D, E, F, G, H, I = table.unpack(with or {}, 1, math.min(9, #with)) -- Preallocate component ids (8 components MAX)
    local c1, c2, c3, c4, c5, c6, c7, c8 -- The columns associated with above A, B, C, ... (8 components MAX)
    local tail_cols: {} -- Array of columns for component 9, 10, 11, ... to prevent hash lookup (>= 9 components)
    local out_tail: {}
    local tail_len: number

    -- One-time (per non-empty archetype) binding of column tables for fast lookup
    local function rebind_cols_for_archetype()
      if not A then
        return
      elseif not B then
        c1 = cols[component_col_idx[A]]
      elseif not C then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
      elseif not D then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
      elseif not E then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
      elseif not F then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
        c5 = cols[component_col_idx[E]]
      elseif not G then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
        c5 = cols[component_col_idx[E]]
        c6 = cols[component_col_idx[F]]
      elseif not H then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
        c5 = cols[component_col_idx[E]]
        c6 = cols[component_col_idx[F]]
        c7 = cols[component_col_idx[G]]
      elseif not I then
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
        c5 = cols[component_col_idx[E]]
        c6 = cols[component_col_idx[F]]
        c7 = cols[component_col_idx[G]]
        c8 = cols[component_col_idx[H]]
      else
        c1 = cols[component_col_idx[A]]
        c2 = cols[component_col_idx[B]]
        c3 = cols[component_col_idx[C]]
        c4 = cols[component_col_idx[D]]
        c5 = cols[component_col_idx[E]]
        c6 = cols[component_col_idx[F]]
        c7 = cols[component_col_idx[G]]
        c8 = cols[component_col_idx[H]]

        tail_len = #with - 8

        -- Preallocate the table in memory (if not already)
        if not tail_cols then
          tail_cols = table.create(tail_len)
          out_tail = table.create(tail_len)
        end

        -- Populate it
        for j = 1, tail_len do
          tail_cols[j] = cols[component_col_idx[with[j + 8]]]
        end
      end
    end

    -- Archetype-hop + skipping empty ones
    local function hop_archetype(): boolean
      -- Repeat until archetype is non-empty
      repeat
        -- Try to get a valid archetype
        arch_idx += 1
        arch = compatible_archetypes[arch_idx]

        if not arch then return false end

        entity_ids = arch.entity_ids
        row_idx = #entity_ids
        component_col_idx = arch.component_col_idx
        cols = arch.columns
      until row_idx > 0

      rebind_cols_for_archetype()

      return true
    end

    -- Get the first valid archetype, if not found then just return
    if not hop_archetype() then
      return function () return nil end
    end

    -- Iterator function returns
    if not A then
      return function ()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id -- No need to return the component data here for no component query
      end
    elseif not B then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row]
      end
    elseif not C then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row]
      end
    elseif not D then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row]
      end
    elseif not E then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row], c4[row]
      end
    elseif not F then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row], c4[row], c5[row]
      end
    elseif not G then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row], c4[row], c5[row], c6[row]
      end
    elseif not H then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row], c4[row], c5[row], c6[row], c7[row]
      end
    elseif not I then
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        return id, c1[row], c2[row], c3[row], c4[row], c5[row], c6[row], c7[row], c8[row]
      end
    else
      -- ≥ 9 components: Slow approach
      return function()
        -- If no more entity to be found in the current archetype, we hop archetype if found (+ skip empty ones)
        if row_idx == 0 then
          if not hop_archetype() then return nil end
        end

        local row = row_idx -- Return the latest added entity
        row_idx -= 1 -- Go to the next entity
        
        local id = entity_ids[row]

        -- Build up tail
        for j = 1, tail_len do
          out_tail[j] = tail_cols[j][row]
        end

        return id, c1[row], c2[row], c3[row], c4[row], c5[row], c6[row], c7[row], c8[row], table.unpack(out_tail, 1, tail_len)
      end
    end
  end

  local function add_system(name: string, callback: SystemCallback, priority: number?)
    for _, sys in ipairs(systems) do
      if sys.name == name then
        return
      end
    end

    priority = priority or 0 -- Defaults to the lowest priority

    systems[#systems+1] = {
      name = name,
      callback = callback,
      priority = priority
    }

    table.sort(systems, function(x, y)
      return x.priority > y.priority
    end)
  end

  local function remove_system(name: string)
    for i, sys in ipairs(systems) do
      if sys.name == name then
        table.remove(systems, i)

        return
      end
    end
  end

  local function update_systems(dt: number)
    for _, sys in ipairs(systems) do
      sys.callback(dt)
    end
  end

  local function destroy_world()
    warn("Destroying WORLD")
  end

  local world = {}

  -- Public APIs
  -- === Entities ===
  world.RegisterEntity = register_entity

  -- === Components ===
  world.RegisterComponent = register_component
  world.SetComponent = set_component
  world.GetComponent = get_component
  world.RemoveComponent = remove_component

  -- === Queries ===
  world.QueryEntities = query_entities

  -- === Systems ===
  world.AddSystem = add_system
  world.RemoveSystem = remove_system
  world.UpdateSystems = update_systems

  -- === Self ===
  world.Destroy = destroy_world

  return world
end

-- === Universe ===
-- TODO: add debug logs
local function new_universe(): Universe
  local worlds = {} :: {[string]: World}

  local function create_world(name: string): World
    if worlds[name] then
      return
    end

    worlds[name] = new_world()

    return worlds[name]
  end

  local function remove_world(name: string)
    if not worlds[name] then
      return
    end
    
    worlds[name] = nil
  end

  local function destroy_world(name: string)
    if not worlds[name] then
      return
    end

    worlds[name]:Destroy()
    worlds[name] = nil
  end

  local function get_world(name: string): World
    if not worlds[name] then
      return
    end

    return worlds[name]
  end

  local function update_worlds(dt: number)
    for _, world in worlds do
      world.UpdateSystems(dt)
    end
  end

  local function universe_destroy()
    warn("DESTROYING UNIVERSE...")
  end

  local universe = {}

  -- Public APIs (Use . NOT :)
  universe.CreateWorld = create_world
  universe.RemoveWorld = remove_world
  universe.DestroyWorld = destroy_world
  universe.GetWorld = get_world
  universe.UpdateWorlds = update_worlds

  universe.Destroy = universe_destroy

  return universe
end

-- === Returns ===
return {
  Universe = {
    new = new_universe :: () -> Universe
  },
}