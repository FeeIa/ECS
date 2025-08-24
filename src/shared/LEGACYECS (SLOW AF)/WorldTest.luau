local World = {}
World.__index = World

function World.new()
  return setmetatable({
    archetypes = {}
  }, World)  
end

function World:RegisterEntity(entity: Instance): Instance
  return entity
end

return World