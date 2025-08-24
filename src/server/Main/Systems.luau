local World = require(script.Parent)
local Components = require(script.Parent.Components)

World.AddSystem("FireEffect", function(dt)
  for e, renderable, fire in World.QueryEntities({Components.Renderable, Components.Fire}) do
    if workspace:GetServerTimeNow() - fire.start >= fire.duration then
      World.RemoveComponent(Components.Fire, e)
      continue
    end

    renderable.character.Humanoid.Health -= fire.dmg_per_second * dt

    -- Make some effects?
    renderable.character.Humanoid.Jump = true
  end
end)

World.AddSystem("HealthRegen", function(dt)
  for e, renderable, regen in World.QueryEntities({Components.Renderable, Components.Regen}, {Components.RegenBlock}) do
    if workspace:GetServerTimeNow() - regen.start >= regen.duration then
      World.RemoveComponent(Components.Regen, e)
      continue
    end

    renderable.character.Humanoid.Health += regen.hps * dt

    -- Make some effects?
  end
end)

return {
  Update = World.UpdateSystems
}