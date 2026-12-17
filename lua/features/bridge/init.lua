-- Bridge between Neovim and OpenCode.
--
-- Outbound (prompt panel → agent): features/opencode/agent.lua sends through
-- the service API (features/opencode/client.lua); transcripts of internal
-- sessions are features/opencode/transcript.lua.
--
-- Inbound (agent → editor): the agent's `nvim` tool (opencode plugin
-- nvim-bridge.ts) finds this editor in the registry (registry.lua) and calls
-- `NVBridge.call_json(action, params_json)` (or the legacy `NVBridge.*`
-- functions) over its RPC socket with `--remote-expr`.
--
-- Every inbound action flows through the audit dispatcher, which logs
-- `{ action, args, ok, err, duration_ms }` to the `nv-bridge` logger, keeps an
-- in-memory ring buffer of recent actions (`NVBridge.history()`), emits
-- `User NVBridgeAction`, and returns `{ ok, error, data }`.

NVBridge = {}

local HISTORY_MAX = 50

---@class NVBridgeActionRecord
---@field time string
---@field action string
---@field args table
---@field ok boolean
---@field err? string
---@field duration_ms number

---@type NVBridgeActionRecord[]
local history = {}

local function log()
  return NVLog and NVLog.get 'nv-bridge' or nil
end

local function agent()
  return require 'features.opencode.agent'
end

local function sanitize_args(args)
  if type(args) ~= 'table' then
    return {}
  end
  local out = {}
  for k, v in pairs(args) do
    if type(v) == 'string' and #v > 120 then
      out[k] = v:sub(1, 117) .. '...'
    elseif type(v) == 'table' then
      out[k] = '<table:' .. vim.tbl_count(v) .. '>'
    else
      out[k] = v
    end
  end
  return out
end

local function record_action(rec)
  history[#history + 1] = rec
  if #history > HISTORY_MAX then
    table.remove(history, 1)
  end
  local l = log()
  if l then
    if rec.ok then
      l.info('action', rec)
    else
      l.warn('action failed', rec)
    end
  end
  pcall(vim.api.nvim_exec_autocmds, 'User', {
    pattern = 'NVBridgeAction',
    data = rec,
    modeline = false,
  })
end

--- Recent audited bridge actions (oldest to newest, optionally limited to the last `limit`).
---@param limit? integer
---@return NVBridgeActionRecord[]
function NVBridge.history(limit)
  if not limit or limit >= #history then
    return vim.deepcopy(history)
  end
  local out = {}
  for i = math.max(1, #history - limit + 1), #history do
    out[#out + 1] = vim.deepcopy(history[i])
  end
  return out
end

function NVBridge.clear_history()
  history = {}
end

-- ── action implementations ──────────────────────────────────────────────────

local function open_file_impl(params)
  local path, line = params.path, params.line
  if type(path) ~= 'string' or path == '' then
    return false, 'path is required'
  end

  local target = vim.fn.fnamemodify(vim.fn.expand(path), ':p')
  if vim.fn.filereadable(target) == 0 and vim.fn.isdirectory(target) == 0 then
    return false, 'file not readable: ' .. path
  end

  local win = NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win()
  local landed_row = 1
  local landed_buf = nil
  vim.api.nvim_win_call(win, function()
    vim.cmd.edit(vim.fn.fnameescape(target))
    landed_buf = vim.api.nvim_get_current_buf()
    if line and tonumber(line) then
      local row = math.max(1, math.min(tonumber(line), vim.api.nvim_buf_line_count(0)))
      vim.api.nvim_win_set_cursor(win, { row, 0 })
      vim.cmd 'normal! zz'
      landed_row = row
    else
      landed_row = vim.api.nvim_win_get_cursor(win)[1]
    end
  end)
  return true, nil, { path = target, line = landed_row, buf = landed_buf }
end

local function show_text_impl(params)
  local title, text = params.title, params.text
  if type(text) ~= 'string' or text == '' then
    return false, 'text is required'
  end

  local label = tostring(title or 'Text')
  local buf = vim.api.nvim_create_buf(true, false)
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = 'markdown'
  pcall(vim.api.nvim_buf_set_name, buf, 'text://' .. label)

  local win = NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  if NVUi and NVUi.winbar then
    NVUi.winbar(win, { icon = '󰈙', title = label, hints = { { 'q', 'back' } } })
  end
  vim.w[win].nv_text_bar = true
  vim.api.nvim_create_autocmd('BufWinLeave', {
    buffer = buf,
    callback = function()
      local cur = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(cur) and vim.w[cur].nv_text_bar then
        vim.w[cur].nv_text_bar = nil
        pcall(vim.api.nvim_set_option_value, 'winbar', '', { win = cur })
      end
    end,
  })
  vim.keymap.set('n', 'q', function()
    pcall(vim.cmd, 'bprevious')
  end, { buffer = buf, nowait = true, desc = 'Back' })
  vim.keymap.set('n', '<Esc>', function()
    pcall(vim.cmd, 'bprevious')
  end, { buffer = buf, nowait = true, desc = 'Back' })
  return true, nil, { buf = buf, title = label }
end

local function append_impl(params)
  local text = params.text
  if type(text) ~= 'string' or text == '' then
    return false, 'text is required'
  end
  local S = require 'features.opencode.sessions'
  local id = S.target_id()
  if id and S.is_internal(id) then
    require('features.opencode.transcript').note(id, text)
    return true, nil, { target = 'transcript', session = id }
  end
  NVMessages.info(text, { title = 'OpenCode' })
  return true, nil, { target = 'toast', session = id }
end

local function context_impl()
  local win = NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  local cursor = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
  local buffers = {}
  for _, info in ipairs(vim.fn.getbufinfo { buflisted = 1 }) do
    if info.name ~= '' and vim.bo[info.bufnr].buftype == '' then
      buffers[#buffers + 1] = {
        path = NVFS.display_path(info.name),
        modified = vim.bo[info.bufnr].modified,
        current = info.bufnr == buf,
      }
    end
  end
  local diags = {}
  local sev_names = { 'error', 'warn', 'info', 'hint' }
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    diags[#diags + 1] = {
      line = d.lnum + 1,
      col = d.col + 1,
      severity = sev_names[d.severity] or 'unknown',
      source = d.source,
      message = d.message,
    }
  end
  return true, nil, {
    cwd = vim.fn.getcwd(),
    file = name ~= '' and NVFS.display_path(name) or nil,
    abs_file = name ~= '' and name or nil,
    line = cursor[1],
    col = cursor[2] + 1,
    filetype = vim.bo[buf].filetype,
    modified = vim.bo[buf].modified,
    buffers = buffers,
    diagnostics = diags,
  }
end

local function diagnostics_impl(params)
  local target_buf = nil
  if type(params.path) == 'string' and params.path ~= '' then
    local abs = vim.fn.fnamemodify(vim.fn.expand(params.path), ':p')
    local bufnr = vim.fn.bufnr(abs)
    if bufnr == -1 then
      return true, nil, { items = {} }
    end
    target_buf = bufnr
  end
  local sev_names = { 'error', 'warn', 'info', 'hint' }
  local items = {}
  for _, d in ipairs(vim.diagnostic.get(target_buf)) do
    local bname = vim.api.nvim_buf_is_valid(d.bufnr) and vim.api.nvim_buf_get_name(d.bufnr) or ''
    items[#items + 1] = {
      file = bname ~= '' and NVFS.display_path(bname) or nil,
      line = d.lnum + 1,
      col = d.col + 1,
      severity = sev_names[d.severity] or 'unknown',
      source = d.source,
      message = d.message,
    }
  end
  return true, nil, { items = items }
end

local ACTIONS = {
  transcript = function()
    agent().open()
    return true, nil, nil
  end,
  open = open_file_impl,
  open_file = open_file_impl,
  show = show_text_impl,
  show_text = show_text_impl,
  append = append_impl,
  submit = function(params)
    if type(params.text) ~= 'string' or vim.trim(params.text) == '' then
      return false, 'text is required'
    end
    agent().send(params.text, params.opts or (params.delivery and { delivery = params.delivery } or nil))
    return true, nil, nil
  end,
  slot = function(params)
    if not (params.slot and params.provider) then
      return false, 'slot and provider are required'
    end
    if not (NVSlots and NVSlots.set_provider) then
      return false, 'layout slots unavailable'
    end
    local ok = NVSlots.set_provider(params.slot, params.provider)
    if not ok then
      return false, ('rejected provider %s for slot %s'):format(tostring(params.provider), tostring(params.slot))
    end
    return true, nil, { slot = params.slot, provider = params.provider }
  end,
  layout = function()
    if not (NVSlots and NVSlots.state) then
      return false, 'layout slots unavailable'
    end
    return true, nil, NVSlots.state()
  end,
  status = function()
    if not (NVSlots and NVSlots.status) then
      return false, 'layout slots unavailable'
    end
    return true, nil, NVSlots.status()
  end,
  context = context_impl,
  diagnostics = diagnostics_impl,
}

--- Structured, audited inbound dispatcher.
---@param action string
---@param params? table
---@return { ok: boolean, error?: string, data?: any }
function NVBridge.call(action, params)
  params = type(params) == 'table' and params or {}
  local t0 = vim.uv.hrtime()
  local fn = ACTIONS[action]
  local ok, err, data
  if not fn then
    ok, err = false, 'unknown action: ' .. tostring(action)
  else
    local call_ok, r_ok, r_err, r_data = pcall(fn, params)
    if not call_ok then
      ok, err = false, tostring(r_ok)
    else
      ok, err, data = r_ok == true, r_err, r_data
    end
  end
  local duration_ms = math.floor(((vim.uv.hrtime() - t0) / 1e6) * 100 + 0.5) / 100
  record_action {
    time = os.date '%H:%M:%S',
    action = tostring(action),
    args = sanitize_args(params),
    ok = ok,
    err = err,
    duration_ms = duration_ms,
  }
  return { ok = ok, error = err, data = data }
end

--- JSON-encoded wrapper for `--remote-expr`.
---@param action string
---@param params_json? string
---@return string
function NVBridge.call_json(action, params_json)
  local params = {}
  if type(params_json) == 'string' and params_json ~= '' then
    local ok, decoded = pcall(vim.json.decode, params_json)
    if not ok or type(decoded) ~= 'table' then
      local res = { ok = false, error = 'invalid JSON params' }
      record_action {
        time = os.date '%H:%M:%S',
        action = tostring(action),
        args = { raw = params_json:sub(1, 80) },
        ok = false,
        err = res.error,
        duration_ms = 0,
      }
      return vim.json.encode(res)
    end
    params = decoded
  end
  return vim.json.encode(NVBridge.call(action, params))
end

-- ── direct entry points (legacy contracts, routed through the audit layer) ─

--- Show the target session's transcript.
function NVBridge.open()
  return NVBridge.call('transcript').ok
end

--- Send a prompt to the target session.
---@param text string
---@param opts? table see NVAgent.send
function NVBridge.submit(text, opts)
  NVBridge.call('submit', { text = text, opts = opts })
end

--- A note in the target's transcript (internal sessions), else a toast.
---@param text string
function NVBridge.append(text)
  return NVBridge.call('append', { text = text }).ok
end

--- Open a file in the editing area, optionally at a line. Used by the agent's
--- `nvim` tool through `--remote-expr`.
---@param path string
---@param line integer|nil
---@return boolean
function NVBridge.open_file(path, line)
  return NVBridge.call('open', { path = path, line = line }).ok
end

--- Show read-only text in the editing area: a report or anything an agent
--- wants the user to read. Real buffer lines, so it is selectable.
---@param title string
---@param text string
---@return boolean
function NVBridge.show_text(title, text)
  return NVBridge.call('show', { title = title, text = text }).ok
end

--- <M-a>: the transcript, or back to the file from it.
function NVBridge.toggle()
  if vim.b.nv_transcript then
    local back = vim.w.nv_before_transcript
    if not (back and vim.api.nvim_buf_is_valid(back)) then
      back = vim.fn.bufnr '#'
    end
    if back > 0 and vim.api.nvim_buf_is_valid(back) and not vim.b[back].nv_transcript then
      vim.api.nvim_set_current_buf(back)
    else
      pcall(vim.cmd, 'bprevious')
    end
    return
  end
  NVBridge.open()
end

-- ── inspection dumps (:NVAgent status / bridge) ─────────────────────────────

--- Formatted OpenCode client + session status report.
---@return string
function NVBridge.status_report()
  local C = require 'features.opencode.client'
  local S = require 'features.opencode.sessions'
  local target = S.target_id()
  local bound = S.bound()
  local lines = {
    'Service',
    '  state:   ' .. tostring(C.state),
    '  url:     ' .. tostring(C.server and C.server.url or '(none)'),
    '  version: ' .. tostring(C.server and C.server.version or '(unknown)'),
  }
  if C.last_error then
    lines[#lines + 1] = '  error:   ' .. tostring(C.last_error)
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'Target: ' .. (target or '(none)')
  lines[#lines + 1] = ('Bound sessions (%d):'):format(#bound)
  if #bound == 0 then
    lines[#lines + 1] = '  (none)'
  else
    for _, id in ipairs(bound) do
      local info = S.info[id] or {}
      local kind = S.is_internal(id) and 'internal' or 'external'
      local state = S.busy[id] and 'busy' or 'idle'
      local perms, forms = S.waiting(id)
      local waiting = (perms + forms > 0) and (' waiting=' .. perms .. 'p/' .. forms .. 'f') or ''
      local agent_name = info.agent and (' agent=' .. tostring(info.agent)) or ''
      local control = ' control=' .. (S.control_enabled(id) and 'on' or 'off')
      local mark = (id == target) and '* ' or '  '
      lines[#lines + 1] = ('%s%s [%s, %s%s%s%s] %s'):format(mark, id, kind, state, control, agent_name, waiting, info.title or '(untitled)')
    end
  end
  if NVLog then
    lines[#lines + 1] = ''
    lines[#lines + 1] = ('Logs: nv-opencode=%s  nv-bridge=%s'):format(NVLog.get_level 'nv-opencode', NVLog.get_level 'nv-bridge')
  end
  return table.concat(lines, '\n')
end

--- Formatted bridge registry + recent audited actions report.
---@return string
function NVBridge.bridge_report()
  local reg = require 'features.bridge.registry'
  local entry, path = reg.read_self()
  local lines = {
    'Registry',
    '  file: ' .. tostring(path),
    '  json: ' .. (entry and vim.json.encode(entry) or '(not written)'),
    '',
    ('Recent NVBridge actions (%d / %d):'):format(#history, HISTORY_MAX),
  }
  if #history == 0 then
    lines[#lines + 1] = '  (none)'
  else
    for i = #history, 1, -1 do
      local r = history[i]
      local status = r.ok and 'ok' or ('ERR: ' .. tostring(r.err or 'failed'))
      lines[#lines + 1] = ('  [%s] %-12s %6.2fms  %s  %s'):format(
        r.time,
        r.action,
        r.duration_ms,
        status,
        vim.inspect(r.args, { newline = ' ', indent = '' })
      )
    end
  end
  return table.concat(lines, '\n')
end

function NVBridge.setup()
  require('features.bridge.registry').setup()
  require('features.opencode.sessions').setup()
  require('features.opencode.transcript').setup()
  require('features.opencode.requests').setup()

  --- Toggle or set Neovim RPC control authorization for the target session.
  local function toggle_control(mode)
    local S = require 'features.opencode.sessions'
    local id = S.target_id()
    if not id then
      NVMessages.info 'No OpenCode session attached'
      return
    end
    local next_state
    if mode == 'on' then
      next_state = true
    elseif mode == 'off' then
      next_state = false
    else
      next_state = not S.control_enabled(id)
    end
    S.set_control(id, next_state)
    require('features.bridge.registry').write()
    NVMessages.info(('Editor RPC control %s for %s'):format(next_state and 'enabled' or 'disabled', id:sub(1, 12)), { title = 'OpenCode' })
  end

  NVBridge.toggle_control = toggle_control

  vim.api.nvim_create_user_command('NVAgent', function(args)
    local arg = vim.trim(args.args)
    local parts = vim.split(arg, '%s+', { trimempty = true })
    if arg == '' then
      NVBridge.open()
    elseif arg == 'stop' then
      agent().stop()
    elseif arg == 'new' then
      agent().new()
    elseif arg == 'reconnect' then
      require('features.opencode.client').reconnect()
    elseif arg == 'status' then
      NVMessages.pager { { 'NVAgent status\n', 'Title' }, { NVBridge.status_report() } }
    elseif arg == 'bridge' then
      NVMessages.pager { { 'NVAgent bridge\n', 'Title' }, { NVBridge.bridge_report() } }
    elseif parts[1] == 'control' then
      toggle_control(parts[2] or 'toggle')
    else
      agent().send(arg)
    end
  end, {
    nargs = '*',
    desc = 'Open the agent transcript, prompt it, inspect status/bridge, toggle RPC control, stop, new, or reconnect',
    complete = function(_, line)
      local parts = vim.split(line, '%s+', { trimempty = false })
      if #parts <= 2 then
        return { 'new', 'stop', 'reconnect', 'status', 'bridge', 'control' }
      end
      if parts[2] == 'control' and #parts == 3 then
        return { 'toggle', 'on', 'off' }
      end
      return {}
    end,
  })

  K.map { NVKeymaps.agent, 'Agent transcript', NVBridge.toggle, mode = 'n' }
  K.map { '<leader>at', 'Toggle OpenCode editor RPC control', function() toggle_control 'toggle' end, mode = 'n' }
end

return NVBridge
