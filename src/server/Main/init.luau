local ReplicatedStorage = game:GetService("ReplicatedStorage")
local FastECS = require(ReplicatedStorage.Shared.FastECS)

return FastECS.Universe.new().CreateWorld("Main")