--- Global NVLog: scoped file-backed diagnostic loggers built on Neovim 0.13's `vim.log`.
---
--- Separates diagnostic logs (written to `stdpath('log')/<name>.log`) from
--- user-facing `NVNotify` / `NVMessages` toasts. Loggers default to `WARN` so
--- normal sessions stay quiet on disk; raise verbosity at runtime with
--- `:NVLog level debug [scope]` or `NVLog.set_level('debug', scope)`.

NVLog = {}

local LEVELS = vim.log.levels

local NAME_TO_LEVEL = {
  trace = LEVELS.TRACE,
  debug = LEVELS.DEBUG,
  info = LEVELS.INFO,
  warn = LEVELS.WARN,
  error = LEVELS.ERROR,
  off = LEVELS.OFF,
}

local LEVEL_TO_NAME = {
  [LEVELS.TRACE] = 'trace',
  [LEVELS.DEBUG] = 'debug',
  [LEVELS.INFO] = 'info',
  [LEVELS.WARN] = 'warn',
  [LEVELS.ERROR] = 'error',
  [LEVELS.OFF] = 'off',
}

NVLog.SCOPES = {
  'nv-config',
  'nv-opencode',
  'nv-bridge',
  'nv-layout',
}

---@type table<string, vim.Log>
local loggers = {}

local function parse_level(level)
  if type(level) == 'number' and LEVEL_TO_NAME[level] then
    return level, LEVEL_TO_NAME[level]
  end
  if type(level) == 'string' then
    local key = level:lower()
    if NAME_TO_LEVEL[key] then
      return NAME_TO_LEVEL[key], key
    end
  end
  return nil, nil
end

local default_level = LEVELS.WARN
do
  local env = vim.env.NVIM_LOG_LEVEL
  if env and env ~= '' then
    local parsed = parse_level(env)
    if parsed then
      default_level = parsed
    end
  end
end

--- Path of a scoped log file under `stdpath('log')`.
---@param name string
---@return string
function NVLog.path(name)
  return vim.fs.joinpath(vim.fn.stdpath 'log', name:lower() .. '.log')
end

--- Get (or create) a scoped `vim.Log` logger.
---@param name string
---@return vim.Log
function NVLog.get(name)
  local key = name:lower()
  if not loggers[key] then
    loggers[key] = vim.log.new { name = key, level = default_level }
  end
  return loggers[key]
end

-- Pre-register the standard scopes so `:NVLog status` and completion always list them.
for _, scope in ipairs(NVLog.SCOPES) do
  NVLog.get(scope)
end

--- All registered scope names, standard scopes first, then any custom ones sorted.
---@return string[]
function NVLog.names()
  local out, seen = {}, {}
  for _, scope in ipairs(NVLog.SCOPES) do
    if loggers[scope] then
      out[#out + 1] = scope
      seen[scope] = true
    end
  end
  local extra = {}
  for name in pairs(loggers) do
    if not seen[name] then
      extra[#extra + 1] = name
    end
  end
  table.sort(extra)
  vim.list_extend(out, extra)
  return out
end

--- Get the level name and numeric value for `name` (or default if omitted).
---@param name? string
---@return string level_name
---@return integer level_num
function NVLog.get_level(name)
  local lvl = name and vim.log.get_level(NVLog.get(name)) or default_level
  return LEVEL_TO_NAME[lvl] or 'warn', lvl
end

--- Set log level for one scope (or all scopes when `name` is nil or `'all'`).
---@param level string | integer
---@param name? string
---@return boolean
function NVLog.set_level(level, name)
  local num = parse_level(level)
  if not num then
    return false
  end
  if name and name ~= '' and name ~= 'all' then
    vim.log.set_level(NVLog.get(name), num)
    return true
  end
  default_level = num
  for _, log in pairs(loggers) do
    vim.log.set_level(log, num)
  end
  return true
end

--- Clear (truncate) one log file or all registered log files.
---@param name? string
---@return integer cleared
function NVLog.clear(name)
  local targets = (name and name ~= '' and name ~= 'all') and { name:lower() } or NVLog.names()
  local cleared = 0
  for _, scope in ipairs(targets) do
    local log = loggers[scope]
    local path = NVLog.path(scope)
    if log and log.logfile then
      pcall(function()
        log.logfile:close()
      end)
      log.logfile = nil
      log.openerr = nil
    end
    if vim.uv.fs_stat(path) then
      local fd = io.open(path, 'w')
      if fd then
        fd:close()
        cleared = cleared + 1
      end
    end
  end
  return cleared
end

--- Status snapshot of every registered logger.
---@return { name: string, level: string, path: string, size: integer, exists: boolean }[]
function NVLog.status()
  local out = {}
  for _, scope in ipairs(NVLog.names()) do
    local path = NVLog.path(scope)
    local st = vim.uv.fs_stat(path)
    local level_name = NVLog.get_level(scope)
    out[#out + 1] = {
      name = scope,
      level = level_name,
      path = path,
      size = st and st.size or 0,
      exists = st ~= nil,
    }
  end
  return out
end

--- Open a scope's log file in the content window (creating an empty file if needed).
---@param name? string
function NVLog.open(name)
  local function open_scope(scope)
    local path = NVLog.path(scope)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    if not vim.uv.fs_stat(path) then
      local fd = io.open(path, 'a')
      if fd then
        fd:close()
      end
    end
    local win = NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win()
    vim.api.nvim_win_call(win, function()
      vim.cmd.edit(vim.fn.fnameescape(path))
      vim.cmd 'normal! G'
    end)
  end

  if name and name ~= '' then
    open_scope(name:lower())
    return
  end

  local entries = NVLog.status()
  vim.ui.select(entries, {
    prompt = 'Open log file',
    format_item = function(item)
      local sz = item.exists and (('%d B'):format(item.size)) or 'empty'
      return ('%-14s [%-5s]  %s  (%s)'):format(item.name, item.level, sz, vim.fn.fnamemodify(item.path, ':~'))
    end,
  }, function(choice)
    if choice then
      open_scope(choice.name)
    end
  end)
end

local function format_status()
  local lines = {}
  for _, s in ipairs(NVLog.status()) do
    local sz = s.exists and (('%d B'):format(s.size)) or 'not created'
    lines[#lines + 1] = ('%-14s %-5s  %-12s  %s'):format(s.name, s.level, sz, vim.fn.fnamemodify(s.path, ':~'))
  end
  return {
    { 'NVLog status\n', 'Title' },
    { table.concat(lines, '\n') },
  }
end

local SUBCMDS = { 'status', 'level', 'open', 'clear' }
local LEVEL_NAMES = { 'trace', 'debug', 'info', 'warn', 'error', 'off' }

vim.api.nvim_create_user_command('NVLog', function(opts)
  local args = vim.split(vim.trim(opts.args), '%s+', { trimempty = true })
  local sub = args[1] and args[1]:lower() or 'status'

  -- Shorthand: `:NVLog debug [scope]` works like `:NVLog level debug [scope]`.
  if NAME_TO_LEVEL[sub] then
    local scope = args[2]
    NVLog.set_level(sub, scope)
    NVMessages.info(('NVLog %s -> %s'):format(scope or 'all', sub), { title = 'NVLog' })
    return
  end

  if sub == 'status' then
    NVMessages.pager(format_status())
  elseif sub == 'level' then
    local lvl = args[2]
    if not lvl then
      NVMessages.pager(format_status())
      return
    end
    local scope = args[3]
    if not NVLog.set_level(lvl, scope) then
      NVMessages.warn('NVLog: invalid level "' .. tostring(lvl) .. '" (expected trace|debug|info|warn|error|off)')
      return
    end
    NVMessages.info(('NVLog %s -> %s'):format(scope or 'all', lvl:lower()), { title = 'NVLog' })
  elseif sub == 'open' then
    NVLog.open(args[2])
  elseif sub == 'clear' then
    local n = NVLog.clear(args[2])
    NVMessages.info(('NVLog cleared %d file%s'):format(n, n == 1 and '' or 's'), { title = 'NVLog' })
  else
    NVMessages.warn('Usage: :NVLog [status|level <lvl> [scope]|open [scope]|clear [scope]]')
  end
end, {
  nargs = '*',
  desc = 'Inspect or configure NVLog file-backed loggers',
  complete = function(_, line)
    local parts = vim.split(line, '%s+', { trimempty = false })
    local n = #parts
    if n <= 2 then
      return SUBCMDS
    end
    local sub = parts[2]:lower()
    if sub == 'level' then
      if n == 3 then
        return LEVEL_NAMES
      end
      if n == 4 then
        return vim.list_extend({ 'all' }, NVLog.names())
      end
    elseif sub == 'open' and n == 3 then
      return NVLog.names()
    elseif sub == 'clear' and n == 3 then
      return vim.list_extend({ 'all' }, NVLog.names())
    elseif NAME_TO_LEVEL[sub] and n == 3 then
      return vim.list_extend({ 'all' }, NVLog.names())
    end
    return {}
  end,
})

return NVLog
