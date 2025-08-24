local World = require(script.Parent.Main)
local Components = require(script.Parent.Main.Components)
local Systems = require(script.Parent.Main.Systems)
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

local playersEntity = {}

Players.PlayerAdded:Connect(function(player)
  local e = World.RegisterEntity()
  playersEntity[player] = e

  player.CharacterAdded:Connect(function(char)
    World.SetComponent(Components.Renderable, e, {character = char})
    char:WaitForChild("Health"):Destroy()
  end)
end)

local FirePart: BasePart = workspace.FirePart
FirePart.Touched:Connect(function(otherPart)
  local player = Players:GetPlayerFromCharacter(otherPart.Parent)
  if not player then return end

  World.SetComponent(Components.Fire, playersEntity[player], {dmg_per_second = 10, duration = 10, start = workspace:GetServerTimeNow()})
end)

local HealingPart: BasePart = workspace.HealingPart
HealingPart.Touched:Connect(function(otherPart)
  local player = Players:GetPlayerFromCharacter(otherPart.Parent)
  if not player then return end

  -- World.RemoveComponent(Components.Fire, playersEntity[player])
  World.SetComponent(Components.Regen, playersEntity[player], {hps = 5, duration = 5, start = workspace:GetServerTimeNow()})
end)

local RegenBlock: BasePart = workspace.RegenBlock
RegenBlock.Touched:Connect(function(otherPart)
  local player = Players:GetPlayerFromCharacter(otherPart.Parent)
  if not player then return end

  World.SetComponent(Components.RegenBlock, playersEntity[player], {})
end)

local RemoveRegenBlock: BasePart = workspace.RemoveRegenBlock
RemoveRegenBlock.Touched:Connect(function(otherPart)
  local player = Players:GetPlayerFromCharacter(otherPart.Parent)
  if not player then return end

  World.RemoveComponent(Components.RegenBlock, playersEntity[player])
end)

-- Run the system per heartbeat
RunService.Heartbeat:Connect(function(deltaTime)
  Systems.Update(deltaTime)
end)