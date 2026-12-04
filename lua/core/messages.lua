--- Global NVMessages: app API for notifications and the ui2 pager.
---@diagnostic disable-next-line: lowercase-global
NVMessages = {}

--- @alias MessageLevel "trace" | "debug" | "info" | "warn" | "error"

local ERROR = vim.log.levels.ERROR
local WARN = vim.log.levels.WARN
local INFO = vim.log.levels.INFO
local DEBUG = vim.log.levels.DEBUG
local TRACE = vim.log.levels.TRACE

local level_map = {
  trace = TRACE,
  debug = DEBUG,
  info = INFO,
  warn = WARN,
  error = ERROR,
}

local level_names = {
  [TRACE] = 'trace',
  [DEBUG] = 'debug',
  [INFO] = 'info',
  [WARN] = 'warn',
  [ERROR] = 'error',
}

--- Level gate: default `info` keeps trace/debug call sites silent.
local LEVEL = 'info' ---@type MessageLevel

---@return MessageLevel
function NVMessages.get_level()
  return LEVEL
end

---@param level MessageLevel | integer
---@return boolean
function NVMessages.set_level(level)
  if type(level) == 'number' and level_names[level] then
    LEVEL = level_names[level]
    return true
  end
  if type(level) == 'string' and level_map[level:lower()] then
    LEVEL = level:lower()
    return true
  end
  return false
end

---@alias payload string | number | any

---@param payload payload
---@return string
local function message(payload)
  local t = type(payload)

  if t == 'string' then
    return payload
  elseif t == 'number' then
    return tostring(payload)
  end
  return vim.inspect(payload)
end

local function dispatch(payload, level, opts)
  local threshold = level_map[LEVEL] or INFO
  if level < threshold then
    return
  end

  vim.notify(message(payload), level, opts)
end

--- Notification routed through vim.notify (NVNotify) with level gating.
---@param msg payload
---@param level? integer
---@param opts? table
function NVMessages.notify(msg, level, opts)
  dispatch(msg, level or INFO, opts)
end

---@param payload payload
---@param opts? table
function NVMessages.info(payload, opts)
  dispatch(payload, INFO, opts)
end

---@param payload payload
---@param opts? table
function NVMessages.warn(payload, opts)
  dispatch(payload, WARN, opts)
end

---@param payload payload
---@param opts? table
function NVMessages.error(payload, opts)
  dispatch(payload, ERROR, opts)
end

---@param payload payload
---@param opts? table
function NVMessages.debug(payload, opts)
  dispatch(payload, DEBUG, opts)
end

---@param payload payload
---@param opts? table
function NVMessages.trace(payload, opts)
  dispatch(payload, TRACE, opts)
end

--- Route chunks or a single string to the ui2 pager (same path as :Inspect).
--- String becomes { { text } }; chunk lists pass through ({text, hl_group} ok).
---@param chunks_or_string string | table<number, table>
function NVMessages.pager(chunks_or_string)
  local chunks
  if type(chunks_or_string) == 'string' then
    chunks = { { chunks_or_string } }
  else
    chunks = chunks_or_string
  end
  vim.api.nvim_echo(chunks, false, { kind = 'list_cmd' })
end
