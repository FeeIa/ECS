local Logger = {}
Logger.Enabled = false

local function formatMsg(type: string, msg: string)
  return `[{os.date("%H:%M:%S")}][{type}][ECS] {msg}`
end

function Logger:Info(msg: string)
  if self.Enabled then
    print(formatMsg("INFO", msg))
  end
end

function Logger:Warn(msg: string)
  if self.Enabled then
    warn(formatMsg("WARN", msg))
  end
end

function Logger:Error(msg: string)
  if self.Enabled then
    error(formatMsg("ERROR", msg))
  end
end

return Logger