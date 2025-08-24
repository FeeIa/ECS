local Types = {}

export type Universe = {
  CreateWorld: (name: string) -> World,
  RemoveWorld: (name: string) -> (),
  DestroyWorld: (name: string) -> (),
  GetWorld: (name: string) -> World,
  UpdateWorlds: (dt: number) -> (),

  Destroy: () -> (),
}

export type World = {
  RegisterEntity: () -> EntityId,

  RegisterComponent: () -> ComponentId,

  SetComponent: (component: ComponentId, entity: EntityId, data: {}?) -> (),
  GetComponent: (component: ComponentId, entity: EntityId) -> ComponentData,
  RemoveComponent: (component: ComponentId, entity: EntityId) -> (),

  QueryEntities: (with: {ComponentId}, without: {ComponentId}) -> (),

  AddSystem: (name: string, callback: SystemCallback, priority: number?) -> (),
  RemoveSystem: (name: string) -> (),
  UpdateSystems: (dt: number) -> (),

  Destroy: () -> (),
}

export type IdBlocks = {number}

export type ArchetypeId = string

export type ArchetypeEdge = {
  destination: Archetype,
  remap: {[number]: number} -- The index movement from the 'from archetype' to the 'to archetype'
}

export type Archetype = {
  id: ArchetypeId,
  id_blocks: IdBlocks,
  columns: {Column}, -- Row represents the entity index in the archetype, column represents its component data across entities
  entity_ids: {EntityId}, -- The entity that is in this archetype, aligned with rows in columns
  component_ids: {ComponentId},
  component_col_idx: {[ComponentId]: number},
  row_len: number,
  col_len: number,
  -- Ex:
  --[[
      A  B  C ---> not indexed by component name, but by ordered numbers
  1   A1 B1 C1
  2   A2 B2 C2
  3   ...
  4   ...
  5   ...
  ]]

  next_edges: {[ComponentId]: ArchetypeEdge}, -- 'next' is for the next archetype when you add specific ComponentId
  prev_edges: {[ComponentId]: ArchetypeEdge} -- 'prev' is for the previous archetype when you remove specific ComponentId
}

export type Column = {ComponentData}

export type EntityId = number

export type EntityRecord = {
  archetype: Archetype,
  row: number, -- Used to tell where the entity is in its archetype
}

export type ComponentId = number

export type ComponentRecord = {
  column: number, -- Used to tell where the component is located in its archetype
}

export type ComponentData = {} -- The component data each entity has

export type QueryId = string

export type Query = {
  id: ArchetypeId,
  with_id_blocks: IdBlocks,
  without_id_blocks: IdBlocks,
  filter_with: {ComponentId},
  filter_without: {ComponentId},
  compatible_archetypes: {Archetype}
}

export type SystemCallback = (dt: number?) -> ()

export type System = {
  name: string,
  callback: SystemCallback,
  priority: number
}

return Types