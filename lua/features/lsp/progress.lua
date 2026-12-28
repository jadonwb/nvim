-- LSP progress state, shared by the LSP panel and (when that panel is hidden)
-- the statusline.
--
-- Event-driven: every `LspProgress` updates the table; listeners are told at
-- most once per 100 ms (`User NVProgress`). No polling timer, no forced
-- statusline redraws, so nothing repaints while nothing changes.

NVProgress = {
  items = {}, -- client_id.token -> entry
  hl = '',
}

local WIDTH = 10

local function setup_hl()
  vim.api.nvim_set_hl(0, 'MProgressFill', { link = 'NvMeterPurple', default = true })
  vim.api.nvim_set_hl(0, 'MProgressEmpty', { link = 'NvMeterTrack', default = true })
end

local function percent_of(entry)
  if entry.kind == 'end' then
    return 100
  end
  local n, d = tostring(entry.message or ''):match '(%d+)%s*/%s*(%d+)'
  if n and tonumber(d) >= 1 then
    return math.max(0, math.min(100, math.floor(tonumber(n) / tonumber(d) * 100)))
  end
  return math.max(0, math.min(100, math.floor(entry.percent or 0)))
end

--- The running progress worth showing, most recently updated first.
---@return { client: string, title?: string, message?: string, percent: integer }|nil
function NVProgress.current()
  local chosen
  for _, entry in pairs(NVProgress.items) do
    if entry.kind ~= 'end' and (not chosen or entry.updated > chosen.updated) then
      chosen = entry
    end
  end
  if not chosen then
    return nil
  end
  return { client = chosen.name, title = chosen.title, message = chosen.message, percent = percent_of(chosen) }
end

local function rebuild_statusline()
  local p = NVProgress.current()
  if not p then
    NVProgress.hl = ''
    return
  end
  local on = math.floor(WIDTH * p.percent / 100 + 0.5)
  NVProgress.hl = ('%%#NvStMuted#%s %%#MProgressFill#%s%%#MProgressEmpty#%s'):format(
    (p.client or ''):gsub('%%', '%%%%'),
    string.rep('┃', on),
    string.rep('┃', WIDTH - on)
  )
end

-- Throttled notification: one per 100 ms at most, trailing edge included.
local timer = assert(vim.uv.new_timer())
local dirty, waiting = false, false
local function flush()
  waiting = false
  if not dirty then
    return
  end
  dirty = false
  rebuild_statusline()
  pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'NVProgress', modeline = false })
end

function NVProgress.notify()
  dirty = true
  if waiting then
    return
  end
  waiting = true
  timer:start(100, 0, vim.schedule_wrap(flush))
end

function NVProgress.setup()
  if NVProgress._ready then
    return
  end
  NVProgress._ready = true
  setup_hl()
  local group = vim.api.nvim_create_augroup('NV lsp progress', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = setup_hl })

  vim.api.nvim_create_autocmd('LspProgress', {
    group = group,
    callback = function(ev)
      local client_id = ev.data and ev.data.client_id
      local params = ev.data and ev.data.params or {}
      local val = params.value
      local client = client_id and vim.lsp.get_client_by_id(client_id)
      if not client or type(val) ~= 'table' then
        return
      end
      local id = client_id .. '.' .. tostring(params.token)
      local entry = NVProgress.items[id] or { client_id = client_id, name = client.name }
      entry.kind = val.kind
      entry.title = val.title or entry.title
      entry.message = val.message or entry.message
      entry.percent = val.percentage or entry.percent
      entry.updated = vim.uv.hrtime()
      NVProgress.items[id] = entry
      if val.kind == 'end' then
        -- Keep the finished entry briefly so a full bar is visible, then drop it.
        vim.defer_fn(function()
          if NVProgress.items[id] and NVProgress.items[id].kind == 'end' then
            NVProgress.items[id] = nil
            NVProgress.notify()
          end
        end, 1200)
      end
      NVProgress.notify()
    end,
  })

  -- A server that stops mid-progress never sends `end`.
  vim.api.nvim_create_autocmd('LspDetach', {
    group = group,
    callback = function(ev)
      for id, entry in pairs(NVProgress.items) do
        if entry.client_id == ev.data.client_id then
          NVProgress.items[id] = nil
        end
      end
      NVProgress.notify()
    end,
  })
end

return NVProgress
