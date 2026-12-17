-- Editor registry for external agents.
--
-- `opencode` runs as a separate process (usually against a shared background
-- server), so it does not inherit this editor's `$NVIM`. Instead each editor
-- publishes a small file describing its RPC socket, and the opencode plugin
-- picks the best match for the session's directory.
--
-- Files live in `${XDG_RUNTIME_DIR}/nvim-bridge/<pid>.json` (falling back to the
-- Neovim cache directory when the variable is unset) and are removed on exit;
-- a reader also ignores stale entries.

local M = {}

local function log()
  return NVLog and NVLog.get 'nv-bridge' or nil
end

---@type string|nil
local last_sessions_key = nil

---@return string
local function dir()
  local runtime = vim.env.XDG_RUNTIME_DIR
  if runtime and runtime ~= '' then
    return runtime .. '/nvim-bridge'
  end
  return vim.fn.stdpath 'cache' .. '/nvim-bridge'
end

---@return string
local function file()
  return dir() .. '/' .. vim.fn.getpid() .. '.json'
end

M.dir = dir
M.path = file

--- Read this editor's current registry JSON (or nil if absent/unreadable).
---@return table|nil, string|nil
function M.read_self()
  local path = file()
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= 'table' or #lines == 0 then
    return nil, path
  end
  local okd, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  return okd and decoded or nil, path
end

--- Publish (or refresh) this editor's entry.
function M.write()
  local server = vim.v.servername
  if not server or server == '' then
    return
  end

  local profile = require('config.profile').kind() or 'unknown'
  -- `sessions` lists every session this editor tracks (including external
  -- sessions for snippet/context sending). `control_sessions` lists only those
  -- authorized for Neovim RPC control (`nvim` internal sessions + opt-ins).
  local sessions = {}
  local control_sessions = {}
  local control_opt_in = {}
  if NVOpenCodeSessions then
    if NVOpenCodeSessions.bound then
      sessions = NVOpenCodeSessions.bound()
    end
    if NVOpenCodeSessions.control_bound then
      control_sessions = NVOpenCodeSessions.control_bound()
    end
    if NVOpenCodeSessions.control_opt_in_ids then
      control_opt_in = NVOpenCodeSessions.control_opt_in_ids()
    end
  end
  local sessions_key = table.concat(sessions, ',') .. '|' .. table.concat(control_sessions, ',') .. '|' .. table.concat(control_opt_in, ',')
  if sessions_key ~= last_sessions_key then
    last_sessions_key = sessions_key
    local l = log()
    if l then
      l.debug('registry bound sessions updated', {
        sessions = sessions,
        control_sessions = control_sessions,
        control_opt_in = control_opt_in,
        cwd = vim.fn.getcwd(),
      })
    end
  end
  local data = {
    server = server,
    cwd = vim.fn.getcwd(),
    pid = vim.fn.getpid(),
    profile = profile,
    updated = os.time(),
    sessions = #sessions > 0 and sessions or vim.empty_dict(),
    control_sessions = #control_sessions > 0 and control_sessions or vim.empty_dict(),
    control_opt_in = #control_opt_in > 0 and control_opt_in or vim.empty_dict(),
  }

  local ok, err = pcall(function()
    vim.fn.mkdir(dir(), 'p')
    vim.fn.writefile({ vim.json.encode(data) }, file())
  end)
  if not ok then
    local l = log()
    if l then
      l.warn('registry write failed', { path = file(), err = tostring(err) })
    end
  end
end

--- Remove this editor's entry.
function M.remove()
  local ok, err = pcall(vim.fn.delete, file())
  if not ok then
    local l = log()
    if l then
      l.warn('registry remove failed', { path = file(), err = tostring(err) })
    end
  end
end

--- Is a pid still running? Killing with signal 0 only checks.
---@param pid integer
---@return boolean
local function alive(pid)
  if not pid or pid <= 0 then
    return false
  end
  local ok, err = pcall(vim.uv.kill, pid, 0)
  -- EPERM means the process exists but belongs to someone else.
  return ok or (type(err) == 'string' and err:find('EPERM', 1, true) ~= nil)
end

--- Remove registry entries whose process is gone. Killed terminals and
--- crashed editors never run VimLeavePre.
function M.prune()
  local self = vim.fn.getpid()
  local l = log()
  for _, path in ipairs(vim.fn.glob(dir() .. '/*.json', false, true)) do
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
      if l then
        l.warn('registry prune read failed', { path = path, err = tostring(lines) })
      end
    else
      local okd, entry = pcall(vim.json.decode, lines[1] or '')
      if not okd or type(entry) ~= 'table' then
        if l then
          l.warn('registry prune malformed entry', { path = path })
        end
      else
        local pid = tonumber(entry.pid)
        if pid and pid ~= self and not alive(pid) then
          local dok, derr = pcall(vim.fn.delete, path)
          if not dok then
            if l then
              l.warn('registry prune delete failed', { path = path, pid = pid, err = tostring(derr) })
            end
          elseif l then
            l.debug('registry pruned stale entry', { path = path, pid = pid })
          end
        end
      end
    end
  end
end

function M.setup()
  M.prune()
  M.write()

  local group = vim.api.nvim_create_augroup('NV bridge registry', { clear = true })

  -- `cwd` matters for matching, so refresh when it changes. Focus events keep
  -- `updated` honest for readers; both cost one small write.
  vim.api.nvim_create_autocmd({ 'DirChanged', 'FocusGained', 'BufEnter' }, {
    group = group,
    callback = function()
      M.write()
    end,
  })

  -- Connecting to or leaving a session changes what the agent may reach.
  local pending = false
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'NVOpenCodeSession',
    callback = function()
      if pending then
        return
      end
      pending = true
      vim.defer_fn(function()
        pending = false
        M.write()
      end, 200)
    end,
  })

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      M.remove()
    end,
  })
end

return M
