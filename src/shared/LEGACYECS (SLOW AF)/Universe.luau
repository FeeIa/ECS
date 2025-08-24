-- === Dependencies ===
local Types = require(script.Parent.Types)
local Logger = require(script.Parent.Logger)
local World = require(script.Parent.World)

-- === Constructor ===
local Universe = {}
Universe.__index = Universe

function Universe.new(): Types.Universe
  return setmetatable({
    worlds = {}
  }, Universe)
end

-- === APIs ===

function Universe.CreateWorld(self: Types.Universe, name: string): Types.World
  if self.worlds[name] then
    Logger:Warn(`World: {name} already exists. Cannot create!`)
    return
  end
  
  self.worlds[name] = World.new()

  return self.worlds[name]
end

function Universe.RemoveWorld(self: Types.Universe, name: string)
  if not self.worlds[name] then
    Logger:Warn(`World: {name} does not exist. Cannot remove!`)
    return
  end

  self.worlds[name] = nil
end

function Universe.GetWorld(self: Types.Universe, name: string): Types.World
  return self.worlds[name]
end

function Universe.UpdateWorlds(self: Types.Universe, dt: number)
  for _, world in pairs(self.worlds) do
    world:UpdateSystems(dt)
  end  
end

return Universe