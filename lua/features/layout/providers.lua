-- Slot providers.
--
-- A provider fills a slot window and returns true when it rendered. Panel
-- providers (changes, session, lsp) draw from cached data (layout/data.lua)
-- with the panel kit; they never shell out while drawing. `E` on any panel
-- expands it into a full dashboard (features/ui/dashboards.lua).

local M = {}

local P = require 'features.ui.panel'
local data = require 'features.layout.data'

local function row_key(payload)
  if type(payload) == 'table' then
    return payload.key or payload.path or payload.id
  end
  return payload
end

--- Common panel setup: buffer, keys, row actions. `rows[i]` is the action
--- payload for line i (or nil for decoration lines).
---@param win WinID
---@param slot string
---@param provider string
---@param lines table[]
---@param rows table<integer, any>
---@param on_open? fun(payload: any)
local function show(win, slot, provider, lines, rows, on_open)
  local buf = P.buffer(win, slot, provider)
  local prev_key, prev_view
  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
    vim.api.nvim_win_call(win, function()
      prev_view = vim.fn.winsaveview()
      local old_rows = vim.b[buf].nv_rows or {}
      prev_key = row_key(old_rows[prev_view.lnum])
    end)
  end

  P.draw(buf, lines)
  vim.b[buf].nv_rows = rows
  -- The <CR> handler is looked up per press, so a provider can change it.
  M.on_open = M.on_open or {}
  M.on_open[buf] = on_open
  vim.wo[win].cursorline = next(rows) ~= nil

  if prev_view and vim.api.nvim_win_is_valid(win) then
    local target_line
    if prev_key ~= nil then
      for lnum, payload in pairs(rows) do
        if row_key(payload) == prev_key then
          target_line = lnum
          break
        end
      end
    end
    local max_line = math.max(1, #lines)
    prev_view.lnum = math.min(target_line or prev_view.lnum, max_line)
    prev_view.col = 0
    vim.api.nvim_win_call(win, function()
      pcall(vim.fn.winrestview, prev_view)
    end)
  end

  if not vim.b[buf].nv_keys then
    vim.b[buf].nv_keys = true
    local function map(lhs, fn, desc)
      vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end
    map('E', function()
      require('features.ui.dashboards').open(provider)
    end, 'Expand panel')
    map('R', function()
      if provider == 'changes' then
        data.watch_git()
        data.refresh_git()
      elseif provider == 'session' then
        data.refresh_opencode()
      elseif provider == 'lsp' then
        data.refresh_actions()
        data.emit 'lsp'
      else
        data.emit(provider)
      end
    end, 'Refresh panel')
    map('q', function()
      local target = NVSlots.content_win()
      if target and not NVSlots.slot_of_win(target) then
        vim.api.nvim_set_current_win(target)
      end
    end, 'Back to editor')
    map('<CR>', function()
      local handler = M.on_open[buf]
      local payload = (vim.b[buf].nv_rows or {})[vim.api.nvim_win_get_cursor(0)[1]]
      if handler and payload ~= nil then
        handler(payload)
      end
    end, 'Open')
    -- Rows are drawn as virtual text over empty lines; keep the cursor at col 0.
    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = buf,
      callback = function()
        local pos = vim.api.nvim_win_get_cursor(0)
        if pos[2] ~= 0 then
          vim.api.nvim_win_set_cursor(0, { pos[1], 0 })
        end
      end,
    })
  end
  return true
end

local function inner(win)
  return math.max(10, vim.api.nvim_win_get_width(win) - 2)
end

-- ── changes ────────────────────────────────────────────────────────────────

local STATUS = {
  M = { '●', 'Yellow' },
  A = { '●', 'Green' },
  D = { '●', 'Red' },
  R = { '➜', 'Yellow' },
  C = { '●', 'Yellow' },
  U = { '\u{f062c}', 'Red' },
  ['?'] = { '★', 'Cyan' },
}

local function run_git_action(root, argv, on_done)
  vim.system(vim.list_extend({ 'git', '-C', root }, argv), { text = true, timeout = 8000 }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local msg = vim.trim((res.stderr or ''):gsub('%s+', ' '))
        NVMessages.error(msg ~= '' and msg or ('git ' .. argv[1] .. ' failed'))
      end
      data.refresh_git()
      if on_done then
        on_done(res.code == 0)
      end
    end)
  end)
end

--- Changed files grouped as staged / changes / untracked, with diff stats.
function M.changes(win, slot)
  if not data._setup then
    data.setup()
  end
  local w = inner(win)
  local git = data.git
  local lines, rows = {}, {}

  local count = #git.files
  lines[#lines + 1] = P.header('󰊢', 'Changes', count > 0 and { P.chip(tostring(count), 'Blue', true) } or {}, w)
  lines[#lines + 1] = P.blank()

  if not git.ready then
    lines[#lines + 1] = { { 'reading git status…', 'NvMuted' } }
  elseif git.repo == false then
    lines[#lines + 1] = { { 'not a git repository', 'NvMuted' } }
  elseif count == 0 then
    lines[#lines + 1] = { { '✓ ', 'NvGreen' }, { 'working tree clean', 'NvMuted' } }
  else
    local groups = {
      {
        'Staged',
        'staged',
        function(f)
          return f.staged
        end,
        'x',
        'staged_stat',
      },
      {
        'Changes',
        'unstaged',
        function(f)
          return f.unstaged and not f.untracked
        end,
        'y',
        'stat',
      },
      {
        'Untracked',
        'untracked',
        function(f)
          return f.untracked
        end,
        'y',
        'stat',
      },
    }
    for _, g in ipairs(groups) do
      local members = vim.tbl_filter(g[3], git.files)
      if #members > 0 then
        lines[#lines + 1] = P.label(g[1], tostring(#members), w)
        for _, f in ipairs(members) do
          local code = f[g[4]] == ' ' and f.x or f[g[4]]
          local st = STATUS[code] or STATUS.M
          local stat = f[g[5]] or {}
          local right = P.diffstat(stat.add, stat.del)
          local left = { { st[1] .. ' ', 'Nv' .. st[2] } }
          vim.list_extend(left, P.path(f.path, w - 2 - P.width(right) - 1))
          lines[#lines + 1] = P.row(left, right, w)
          rows[#lines] = {
            key = g[2] .. ':' .. f.path,
            path = f.path,
            oldpath = f.oldpath,
            x = f.x,
            y = f.y,
            staged = f.staged,
            unstaged = f.unstaged,
            untracked = f.untracked,
            conflict = f.conflict,
            is_dir = f.is_dir,
            group = g[2],
            root = git.root,
          }
        end
        lines[#lines + 1] = P.blank()
      end
    end
  end

  -- <CR> diffs the file (diffview); `o` opens it; `s` stages/unstages; `X` discards.
  local ok = show(win, slot, 'changes', lines, rows, function(item)
    M.diff(item)
  end)
  local buf = vim.api.nvim_win_get_buf(win)
  if not vim.b[buf].nv_changes_keys then
    vim.b[buf].nv_changes_keys = true
    local function hovered()
      return (vim.b[buf].nv_rows or {})[vim.api.nvim_win_get_cursor(0)[1]]
    end
    vim.keymap.set('n', 'o', function()
      local item = hovered()
      if not item then
        return
      end
      local root = item.root or data.git.root or vim.fn.getcwd()
      local abs = vim.fs.joinpath(root, item.path)
      local st = vim.uv.fs_stat(abs)
      if not st then
        return NVMessages.warn('File no longer exists on disk: ' .. item.path)
      end
      if st.type == 'directory' then
        if NVMiller and NVMiller.open then
          NVMiller.open(abs)
        end
        return
      end
      NVSlots.open_file(abs)
    end, { buffer = buf, nowait = true, silent = true, desc = 'Open file' })

    vim.keymap.set('n', 's', function()
      local item = hovered()
      if not item then
        return
      end
      local root = item.root or data.git.root or vim.fn.getcwd()
      if item.group == 'staged' then
        local args = { 'reset', '-q', 'HEAD', '--', item.path }
        if item.oldpath then
          args[#args + 1] = item.oldpath
        end
        run_git_action(root, args)
      else
        run_git_action(root, { 'add', '--', item.path })
      end
    end, { buffer = buf, nowait = true, silent = true, desc = 'Stage / unstage file' })

    vim.keymap.set('n', 'X', function()
      local item = hovered()
      if not item then
        return
      end
      local root = item.root or data.git.root or vim.fn.getcwd()
      local abs = vim.fs.joinpath(root, item.path)
      local label = item.untracked and 'Delete untracked' or 'Discard changes'
      NVDialogs.select({
        title = label .. '?',
        message = item.path,
        options = { label, 'Cancel' },
        shortcuts = { y = label, d = label, n = 'Cancel', c = 'Cancel' },
        initial_index = 2,
      }, function(choice)
        if choice ~= label then
          return
        end
        if item.untracked then
          if vim.fn.executable 'gio' == 1 then
            vim.system({ 'gio', 'trash', '--', abs }, {}, function()
              vim.schedule(data.refresh_git)
            end)
          else
            vim.fn.delete(abs, 'rf')
            data.refresh_git()
          end
        elseif item.group == 'staged' then
          run_git_action(root, { 'checkout', 'HEAD', '--', item.path })
        else
          run_git_action(root, { 'checkout', '--', item.path })
        end
      end)
    end, { buffer = buf, nowait = true, silent = true, desc = 'Discard changes' })
  end
  return ok
end

--- Diffview for one changed path (or structured changes-row payload), optionally
--- at commit `rev`. Moves focus to the editing window before opening Diffview
--- so the new tab never inherits slot panel window options.
function M.diff(item, rev)
  local path = type(item) == 'table' and item.path or item
  if not path or path == '' then
    return
  end
  local oldpath = type(item) == 'table' and item.oldpath or nil
  local group = type(item) == 'table' and item.group or nil
  local is_dir = type(item) == 'table' and item.is_dir or (path:sub(-1) == '/')
  local root = (type(item) == 'table' and item.root) or (data.git and data.git.root) or vim.fn.getcwd()

  if is_dir and not rev then
    if NVMiller and NVMiller.open then
      NVMiller.open(vim.fs.joinpath(root, path))
    end
    return
  end

  -- Record origin tab/win BEFORE shifting focus out of the Changes slot so
  -- closing Diffview returns right where the user came from.
  if NVDiffview and NVDiffview.record_origin then
    NVDiffview.record_origin()
  end

  -- Switch to the content window before `DiffviewOpen` runs `tab split`, so
  -- Diffview panes inherit editor chrome (numbers, signs, cursorline) instead
  -- of panel chrome (`NvPanel`, `nonumber`, `signcolumn=no`).
  local content = NVSlots and NVSlots.content_win and NVSlots.content_win()
  if content and vim.api.nvim_win_is_valid(content) and not (NVSlots and NVSlots.slot_of_win and NVSlots.slot_of_win(content)) then
    pcall(vim.api.nvim_set_current_win, content)
  end

  local res = vim.system(
    { 'git', '-C', root, '--literal-pathspecs', 'ls-files', '-s', '--', path },
    { text = true, timeout = 3000, env = vim.tbl_extend('force', vim.fn.environ(), { GIT_OPTIONAL_LOCKS = '0' }) }
  ):wait()
  local entry = (res and res.code == 0 and res.stdout) and (res.stdout:match '^[^\n]+' or '') or ''
  if entry:match '^160000' then
    if rev then
      return NVMessages.info(path .. ' is a submodule; that commit only moved its pointer')
    end
    return vim.cmd('DiffviewOpen -C' .. vim.fn.fnameescape(vim.fs.joinpath(root, path)))
  end

  local parts = { 'DiffviewOpen', '-C' .. vim.fn.fnameescape(root) }
  if rev then
    parts[#parts + 1] = rev .. '^!'
  elseif group == 'staged' then
    parts[#parts + 1] = '--cached'
  end
  parts[#parts + 1] = '--'
  if oldpath and oldpath ~= '' and oldpath ~= path then
    parts[#parts + 1] = vim.fn.fnameescape(':(literal)' .. oldpath)
  end
  parts[#parts + 1] = vim.fn.fnameescape(':(literal)' .. path)
  vim.cmd(table.concat(parts, ' '))
end

-- ── opencode / project ─────────────────────────────────────────────────────

local function elapsed(ms)
  local s = math.floor(ms / 1000)
  return s < 60 and (s .. 's') or ('%dm%02ds'):format(math.floor(s / 60), s % 60)
end

--- Context fill and the compaction trigger, as percentages of the window.
--- The colour follows the trigger: cyan well below, yellow close, red past.
function M.context_meter(oc)
  local pct = oc.context / oc.context_limit * 100
  local at = data.compaction_at(oc.context_limit)
  local mark = at and at / oc.context_limit * 100 or nil
  local edge = mark or 100
  local color = pct >= edge and 'Red' or (pct >= edge * 0.85 and 'Yellow' or 'Cyan')
  return math.floor(pct + 0.5), color, mark, at
end

--- The followed OpenCode session: what it is, how full, what it's doing.
--- Project and branch live in the statusline; token totals in the dashboard.
function M.session(win, slot)
  local w = inner(win)
  local S = NVOpenCodeSessions
    or {
      busy = {},
      activity = {},
      since = {},
      waiting = function()
        return 0, 0
      end,
      is_internal = function()
        return false
      end,
    }
  local lines = {}

  local running = data.agent_running()
  local oc = data.opencode
  local state_chip = running and P.chip(data.spinner_glyph() .. ' running', 'Orange', true) or P.chip(oc.id and 'idle' or 'no session', 'Muted')
  lines[#lines + 1] = P.header('󰚩', 'OpenCode', { state_chip }, w)
  lines[#lines + 1] = P.blank()

  if not oc.id then
    -- Short rows: the panel is narrow.
    lines[#lines + 1] = { { ' SPC aa ', 'NvKey' }, { ' neovim agent prompt', 'NvMuted' } }
    lines[#lines + 1] = { { ' SPC ap ', 'NvKey' }, { ' preset prompts', 'NvMuted' } }
    lines[#lines + 1] = { { ' SPC as ', 'NvKey' }, { ' attach TUI session', 'NvMuted' } }
    return show(win, slot, 'session', lines, {})
  end

  -- Waiting on you: a permission or a question, until answered anywhere.
  local perms, forms = S.waiting(oc.id)
  if perms + forms > 0 then
    local what = {}
    if perms > 0 then
      what[#what + 1] = perms .. (perms == 1 and ' permission' or ' permissions')
    end
    if forms > 0 then
      what[#what + 1] = forms .. (forms == 1 and ' question' or ' questions')
    end
    lines[#lines + 1] = P.row({ P.chip('󰂞 waiting on you', 'Yellow', true) }, { { table.concat(what, ', '), 'NvYellow' } }, w)
    lines[#lines + 1] = P.blank()
  end

  -- Session: title, then model / effort / agent.
  lines[#lines + 1] = P.label(S.is_internal(oc.id) and 'Session · nvim' or 'Session · external', oc.id:sub(-6), w)
  lines[#lines + 1] = P.row({ { P.trunc(oc.title or 'untitled', w), 'NvValue' } }, {}, w)
  if oc.model then
    local chips = { P.chip(oc.model, 'Purple', true) }
    if oc.variant then
      chips[#chips + 1] = { ' ' }
      chips[#chips + 1] = P.chip(oc.variant, 'Magenta', true)
    end
    lines[#lines + 1] = P.row(chips, { { oc.agent or '', 'NvMuted' } }, w)
    lines[#lines + 1] = P.blank()
  end

  -- Context, with a tick where OpenCode will compact.
  if oc.context and oc.context_limit then
    local pct, color, mark, at = M.context_meter(oc)
    lines[#lines + 1] = P.label('Context', nil, w)
    lines[#lines + 1] = P.row({ { P.num(oc.context), 'Nv' .. color }, { ' / ' .. P.num(oc.context_limit), 'NvMuted' } }, { { pct .. '%', 'Nv' .. color } }, w)
    lines[#lines + 1] = P.meter(w, pct, color, mark)
    if at then
      local left = at - oc.context
      lines[#lines + 1] = P.row(
        { { '┃ ', 'NvMeterRed' }, { 'compacts at ' .. P.num(at), 'NvMuted' } },
        { { left > 0 and (P.num(left) .. ' left') or 'due', left > 0 and 'NvDim' or 'NvRed' } },
        w
      )
    end
    lines[#lines + 1] = P.blank()
  end

  -- Activity.
  if running then
    local what = S.activity[oc.id] and ('  ' .. S.activity[oc.id]) or ''
    local since = S.since[oc.id] and (vim.uv.now() - S.since[oc.id]) or (oc.time_busy and (os.time() * 1000 - oc.time_busy))
    lines[#lines + 1] = P.row(
      { { data.spinner_glyph() .. ' ', 'NvSpinner' }, { 'working' .. what, 'NvAI' } },
      { { since and elapsed(since) or '', 'NvMuted' } },
      w
    )
  elseif oc.idle_outcome then
    local ok = oc.idle_outcome == 'succeeded'
    lines[#lines + 1] = P.row({ { ok and '✓ ' or '✗ ', ok and 'NvGreen' or 'NvRed' }, { 'idle', 'NvMuted' } }, {}, w)
  end
  lines[#lines + 1] = P.row(
    { { tostring(oc.prompts or 0), 'NvValue' }, { ' prompts  ', 'NvMuted' }, { tostring(oc.tools or 0), 'NvValue' }, { ' tools', 'NvMuted' } },
    (oc.cost or 0) > 0 and { { ('$%.2f'):format(oc.cost), 'NvValue' } } or {},
    w
  )

  return show(win, slot, 'session', lines, {}, function()
    require('features.ui.dashboards').open 'session'
  end)
end

-- ── lsp ────────────────────────────────────────────────────────────────────

--- Attached servers, workspace diagnostics, and live progress.
function M.lsp(win, slot)
  local w = inner(win)
  local clients = data.lsp_clients()
  local diag = data.diagnostics()
  local lines, rows = {}, {}

  lines[#lines + 1] = P.header('󰒋', 'LSP', #clients > 0 and { P.chip(tostring(#clients), 'Purple', true) } or {}, w)
  lines[#lines + 1] = P.blank()

  if #clients == 0 then
    lines[#lines + 1] = { { 'no servers attached', 'NvMuted' } }
  end
  local progress = NVProgress and NVProgress.current()
  for _, c in ipairs(clients) do
    local busy = progress and progress.client == c.name
    lines[#lines + 1] = P.row(
      { { (busy and data.spinner_glyph() or '●') .. ' ', busy and 'NvSpinner' or 'NvGreen' }, { c.name, 'NvValue' } },
      { { c.bufs .. (c.bufs == 1 and ' buf' or ' bufs'), 'NvMuted' } },
      w
    )
    rows[#lines] = c.id
  end

  if progress then
    lines[#lines + 1] = P.blank()
    local label = progress.title or 'working'
    if progress.message and progress.message ~= '' then
      label = label .. ' · ' .. progress.message
    end
    lines[#lines + 1] = P.row({ { P.trunc(label, w - 5), 'NvDim' } }, { { progress.percent .. '%', 'NvValue' } }, w)
    lines[#lines + 1] = P.meter(w, progress.percent, 'Purple')
  end

  -- Code actions where the cursor rests (K shows them).
  local acts = data.actions
  if acts.count > 0 then
    lines[#lines + 1] = P.blank()
    lines[#lines + 1] = P.row(
      { { '󰌵 ', 'NvYellow' }, { acts.count .. (acts.count == 1 and ' code action' or ' code actions'), 'NvValue' } },
      { { 'line ' .. acts.line .. '  ', 'NvMuted' }, { ' K ', 'NvKey' } },
      w
    )
  end

  lines[#lines + 1] = P.blank()
  local total = diag.error + diag.warn + diag.info + diag.hint
  lines[#lines + 1] = P.label('Diagnostics', tostring(total), w)
  if total == 0 then
    lines[#lines + 1] = { { '✓ ', 'NvGreen' }, { 'no problems', 'NvMuted' } }
  else
    lines[#lines + 1] = P.row({
      { '󰅚 ' .. diag.error .. '  ', diag.error > 0 and 'NvRed' or 'NvMuted' },
      { '󰀪 ' .. diag.warn .. '  ', diag.warn > 0 and 'NvYellow' or 'NvMuted' },
      { '󰋽 ' .. diag.info .. '  ', diag.info > 0 and 'NvBlue' or 'NvMuted' },
      { '󰌶 ' .. diag.hint, diag.hint > 0 and 'NvCyan' or 'NvMuted' },
    }, {}, w)
  end

  return show(win, slot, 'lsp', lines, rows, function()
    require('features.ui.dashboards').open 'lsp'
  end)
end

-- ── quickfix ───────────────────────────────────────────────────────────────

--- Show a quickfix/location list in the panel.
---@param win WinID
---@param name string
---@return boolean
local function show_qflist(win, name)
  local slot = name or 'bottom'
  local centre = vim.api.nvim_get_current_win()

  local qf_win = vim.fn.getqflist({ winid = 0 }).winid
  if qf_win == 0 then
    vim.cmd 'copen'
    qf_win = vim.fn.getqflist({ winid = 0 }).winid
  end

  if qf_win == 0 or not vim.api.nvim_win_is_valid(qf_win) then
    vim.api.nvim_set_current_win(centre)
    return false
  end

  local buf = vim.api.nvim_win_get_buf(qf_win)
  if qf_win ~= win then
    vim.api.nvim_win_set_buf(win, buf)
    pcall(vim.api.nvim_win_close, qf_win, false)
  end
  vim.api.nvim_set_current_win(centre)

  NVSlots.set_buffer(slot, buf)
  return true
end

--- Quickfix list in the panel.
---@param win WinID
---@param name string
---@return boolean
function M.quickfix(win, name)
  return show_qflist(win, name)
end

-- ── empty ──────────────────────────────────────────────────────────────────

--- A panel with nothing in it. The window keeps the placeholder buffer it was
--- opened with; launches without a layout show this in `left`, so the editor
--- text sits off the screen edge (docs/wiki/layout.md).
function M.empty()
  return true
end

-- Registry keyed by provider name: any slot can show any provider
-- (`NVSlots.set_provider(slot, provider)`).
M.by_name = {
  changes = M.changes,
  session = M.session,
  lsp = M.lsp,
  quickfix = M.quickfix,
  empty = M.empty,
  terminal = function(win, slot)
    return require('features.layout.terminals').provider(win, slot)
  end,
}

return M
