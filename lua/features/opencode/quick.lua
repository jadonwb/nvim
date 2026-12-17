-- Fast, ephemeral in-editor AI workflows, separate from the long-lived
-- transcript panel (`features/opencode/transcript.lua`).
--
-- Each action creates a throwaway OpenCode session (`metadata.origin =
-- "nvim-quick"`, `agent = "nvim"`, fast model by default), streams directly
-- into an ephemeral UI surface or diff preview, and deletes the session when
-- done — never touching the attached target session or transcript buffer.
--
--   <leader>af  Locate & jump ("Find the file that does X")
--   <leader>ae  Explain enclosing function / visual selection (ephemeral float)
--   <leader>ar  Fill / rewrite enclosing function / selection (diff preview)
--
-- Override the model via `vim.g.nv_opencode_quick_model` (table `{ providerID,
-- id }`, or `false` to inherit the server default).

NVQuick = {}
local M = NVQuick

local C = require 'features.opencode.client'

M.ORIGIN = 'nvim-quick'
M.DEFAULT_MODEL = { providerID = 'opencode-go', id = 'deepseek-v4.1-flash-fast' }
M.TIMEOUT_MS = 60000

local active_cancel = nil
local float_state = nil ---@type { buf: integer, win: integer, title: string, cancel?: fun() }|nil

local function log()
  return NVLog and NVLog.get 'nv-opencode' or nil
end

local function quick_model()
  if vim.g.nv_opencode_quick_model == false then
    return nil
  end
  if type(vim.g.nv_opencode_quick_model) == 'table' then
    return vim.g.nv_opencode_quick_model
  end
  return M.DEFAULT_MODEL
end

-- ── pure helpers (unit-tested) ──────────────────────────────────────────────

local DEFINITION_PATTERNS = {
  'function',
  'method',
  'class',
  'struct',
  'impl',
  'interface',
  'enum',
  'closure',
  'lambda',
}

local function is_definition_node(node_type)
  if type(node_type) ~= 'string' then
    return false
  end
  local lower = node_type:lower()
  for _, pat in ipairs(DEFINITION_PATTERNS) do
    if lower:find(pat, 1, true) then
      return true
    end
  end
  return false
end

--- Resolve the target 1-based line range `[from, to]` for `buf` / `win`.
--- In visual mode, uses the selection. In normal mode, expands to the nearest
--- enclosing Treesitter definition node, falling back to cursor ± 15 lines.
---@param buf integer
---@param win integer
---@param visual boolean
---@return integer from, integer to, string kind
function M.target_range(buf, win, visual)
  local total = math.max(1, vim.api.nvim_buf_line_count(buf))
  if visual then
    local mode = vim.fn.mode()
    local a, b
    if mode:match '[vV\22]' then
      a, b = vim.fn.line 'v', vim.fn.line '.'
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)
    else
      a, b = vim.fn.line "'<", vim.fn.line "'>"
    end
    if a > b then
      a, b = b, a
    end
    return math.max(1, a), math.min(total, b), 'selection'
  end

  local cursor = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
  local row, col = cursor[1], cursor[2]

  local ok_node, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { row - 1, col } })
  if ok_node and node then
    local cur = node
    while cur do
      local t = cur:type()
      if is_definition_node(t) then
        local sr, _, er, ec = cur:range()
        local from = math.max(1, sr + 1)
        local to = math.min(total, ec == 0 and er > sr and er or (er + 1))
        if to >= from then
          return from, to, t
        end
      end
      cur = cur:parent()
    end
  end

  local from = math.max(1, row - 15)
  local to = math.min(total, row + 15)
  return from, to, 'context'
end

--- Parse `path[:line] [—|-|:] reason` lines from a locate response, resolving
--- against `cwd` and filtering to readable files on disk.
---@param text string
---@param cwd? string
---@return { path: string, abs: string, line: integer, reason: string }[]
function M.parse_locations(text, cwd)
  cwd = vim.fs.normalize(cwd or vim.fn.getcwd())
  local out, seen = {}, {}
  for raw in (text or ''):gmatch '[^\r\n]+' do
    local line = vim.trim(raw)
    -- Strip list prefixes (`- `, `* `, `1. `) and markdown inline code ticks.
    line = line:gsub('^[-*•]%s+', ''):gsub('^%d+[%.%)]%s+', ''):gsub('`', '')
    if line ~= '' then
      local file, lnum, rest = line:match '^([^%s:]+):(%d+):?%d*%s*(.*)$'
      if not file then
        file, rest = line:match '^([^%s]+)%s+[—–%-:]%s+(.+)$'
      end
      if file then
        file = file:gsub('^@', ''):gsub('[%.,;:%)]+$', '')
        local abs = file:sub(1, 1) == '/' and vim.fs.normalize(file) or vim.fs.normalize(vim.fs.joinpath(cwd, file))
        local st = vim.uv.fs_stat(abs)
        if st and st.type == 'file' then
          local target_line = math.max(1, tonumber(lnum) or 1)
          local key = abs .. ':' .. target_line
          if not seen[key] then
            seen[key] = true
            local reason = vim.trim((rest or ''):gsub('^[—–%-:|]+%s*', ''))
            local rel = abs:sub(1, #cwd + 1) == (cwd .. '/') and abs:sub(#cwd + 2) or file
            out[#out + 1] = { path = rel, abs = abs, line = target_line, reason = reason }
          end
        end
      end
    end
  end
  return out
end

--- Extract the first fenced code block from an LLM response (or trimmed raw text).
---@param text string
---@return string[]
function M.extract_code_block(text)
  local normalized = (text or ''):gsub('\r\n', '\n')
  local fenced = normalized:match '```[^\n]*\n(.-)\n```' or normalized:match '```[^\n]*\n(.-)```'
  local body = fenced or vim.trim(normalized)
  if body == '' then
    return {}
  end
  return vim.split(body, '\n', { plain = true })
end

-- ── ephemeral session runner ────────────────────────────────────────────────

--- Run a one-shot prompt on a throwaway session (never attached, deleted on exit).
---@param prompt_text string
---@param opts? { cwd?: string, files?: table[], on_delta?: fun(chunk: string, full: string), on_done: fun(err: string|nil, text: string|nil) }
---@return fun() cancel
function M.run_ephemeral(prompt_text, opts)
  opts = opts or {}
  local cwd = opts.cwd or vim.fn.getcwd()
  local l = log()
  local cancelled = false
  local finished = false
  local sid = nil
  local full_text = ''
  local group = nil
  local timer = nil

  local function cleanup()
    if timer then
      timer:stop()
      if not timer:is_closing() then
        timer:close()
      end
      timer = nil
    end
    if group then
      pcall(vim.api.nvim_del_augroup_by_id, group)
      group = nil
    end
    if sid then
      local del_id = sid
      sid = nil
      C.delete_session(del_id, function() end)
    end
  end

  local function finish(err, text)
    if finished then
      return
    end
    finished = true
    if active_cancel then
      active_cancel = nil
    end
    cleanup()
    if l then
      if err then
        l.warn('quick action failed', { err = err })
      else
        l.debug('quick action done', { bytes = #(text or '') })
      end
    end
    if opts.on_done then
      vim.schedule(function()
        opts.on_done(err, text)
      end)
    end
  end

  local function cancel()
    if finished then
      return
    end
    cancelled = true
    if l then
      l.debug('quick action cancelled', { id = sid })
    end
    if sid then
      C.interrupt(sid, function() end)
    end
    finish('cancelled', nil)
  end

  active_cancel = cancel

  timer = vim.uv.new_timer()
  timer:start(
    M.TIMEOUT_MS,
    0,
    vim.schedule_wrap(function()
      if not finished then
        if sid then
          C.interrupt(sid, function() end)
        end
        finish('quick action timed out', nil)
      end
    end)
  )

  C.connect()
  local create_opts = {
    agent = require('features.opencode.agent').DEFAULT_AGENT,
    model = quick_model(),
    metadata = { origin = M.ORIGIN, ephemeral = true },
  }
  if l then
    l.debug('quick action start', { cwd = cwd, model = create_opts.model and create_opts.model.id })
  end

  C.create_session(cwd, create_opts, function(err, info)
    if cancelled or finished then
      if info and info.id then
        C.delete_session(info.id, function() end)
      end
      return
    end
    if err or type(info) ~= 'table' or not info.id then
      return finish(err or 'failed to create ephemeral session', nil)
    end
    sid = info.id
    group = vim.api.nvim_create_augroup('NVQuick_' .. sid, { clear = true })

    vim.api.nvim_create_autocmd('User', {
      group = group,
      pattern = 'NVOpenCode:session.text.delta',
      callback = function(ev)
        local event = ev.data
        if C.session_of(event) ~= sid then
          return
        end
        local delta = event.data and event.data.delta
        if type(delta) == 'string' and delta ~= '' then
          full_text = full_text .. delta
          if opts.on_delta then
            opts.on_delta(delta, full_text)
          end
        end
      end,
    })

    vim.api.nvim_create_autocmd('User', {
      group = group,
      pattern = {
        'NVOpenCode:session.execution.succeeded',
        'NVOpenCode:session.idle',
      },
      callback = function(ev)
        if C.session_of(ev.data) ~= sid then
          return
        end
        if full_text ~= '' or ev.match == 'NVOpenCode:session.execution.succeeded' then
          finish(nil, full_text)
        end
      end,
    })

    vim.api.nvim_create_autocmd('User', {
      group = group,
      pattern = {
        'NVOpenCode:session.execution.failed',
        'NVOpenCode:session.execution.interrupted',
      },
      callback = function(ev)
        if C.session_of(ev.data) ~= sid then
          return
        end
        local d = ev.data and ev.data.data or {}
        local msg = type(d.error) == 'table' and d.error.message or 'interrupted'
        finish(msg, nil)
      end,
    })

    local input = { text = prompt_text }
    if opts.files and #opts.files > 0 then
      input.files = opts.files
    end
    C.prompt(sid, input, function(perr)
      if perr then
        finish(perr, nil)
      end
    end)
  end)

  return cancel
end

function M.cancel()
  if active_cancel then
    active_cancel()
    return true
  end
  return false
end

-- ── ephemeral float surface (Explain / Locate fallback) ─────────────────────

function M.close_float()
  local st = float_state
  if not st then
    return false
  end
  float_state = nil
  if st.cancel then
    st.cancel()
  end
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
  return true
end

---@param title string
---@param initial_lines string[]
---@return { buf: integer, win: integer, set_text: fun(text: string), set_cancel: fun(fn: fun()) }
function M.open_float(title, initial_lines)
  M.close_float()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'markdown'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial_lines)
  vim.bo[buf].modifiable = false

  local width = math.min(92, math.max(50, math.floor(vim.o.columns * 0.65)))
  local height = math.min(28, math.max(8, math.floor(vim.o.lines * 0.55)))
  local row = math.max(1, math.floor((vim.o.lines - height - 2) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = row,
    col = col,
    width = width,
    height = height,
    style = 'minimal',
    border = 'solid',
    title = { { ' 󰚩 ' .. title .. ' ', 'NvPopupTitle' } },
    title_pos = 'center',
    footer = {
      { ' q ', 'NvKey' },
      { ' close  ', 'NvMuted' },
      { ' y ', 'NvKey' },
      { ' yank ', 'NvMuted' },
    },
    footer_pos = 'right',
    zindex = 200,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = 'Normal:NvRaised,NormalFloat:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,FloatFooter:NvMuted'

  float_state = { buf = buf, win = win, title = title }

  vim.keymap.set('n', { 'q', '<Esc>', NVKeymaps.close }, function()
    M.close_float()
  end, { buffer = buf, nowait = true, silent = true, desc = 'Close quick AI float' })

  vim.keymap.set('n', 'y', function()
    if vim.api.nvim_buf_is_valid(buf) then
      local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      vim.fn.setreg('+', content)
      vim.fn.setreg('"', content)
      NVMessages.info('Copied explanation to clipboard', { title = 'Quick AI' })
    end
  end, { buffer = buf, nowait = true, silent = true, desc = 'Yank quick AI response' })

  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win),
    once = true,
    callback = function()
      if float_state and float_state.win == win then
        local cancel = float_state.cancel
        float_state = nil
        if cancel then
          cancel()
        end
      end
    end,
  })

  return {
    buf = buf,
    win = win,
    set_cancel = function(fn)
      if float_state and float_state.win == win then
        float_state.cancel = fn
      end
    end,
    set_text = function(text)
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      vim.bo[buf].modifiable = true
      local lines = vim.split(text, '\n', { plain = true })
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable = false
    end,
  }
end

-- ── diff preview tab (Fill / Rewrite) ───────────────────────────────────────

--- Preview replacing `[from, to]` (1-based inclusive) in `src_buf` with `new_lines`.
--- Opens a side-by-side diff in a temporary tab: `da` accepts & applies in-place,
--- `dr` / `q` rejects without modifying `src_buf`.
---@param src_buf integer
---@param from integer
---@param to integer
---@param new_lines string[]
---@return { tab: integer, accept: fun(), reject: fun() }|nil
function M.preview_diff(src_buf, from, to, new_lines)
  if not vim.api.nvim_buf_is_valid(src_buf) then
    return nil
  end
  local orig_lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  local proposed = {}
  for i = 1, from - 1 do
    proposed[#proposed + 1] = orig_lines[i]
  end
  for _, line in ipairs(new_lines) do
    proposed[#proposed + 1] = line
  end
  for i = to + 1, #orig_lines do
    proposed[#proposed + 1] = orig_lines[i]
  end

  local ft = vim.bo[src_buf].filetype
  local name = vim.api.nvim_buf_get_name(src_buf)
  local label = name ~= '' and NVFS.display_path(name) or '[No Name]'

  vim.cmd 'tabnew'
  vim.t.nv_compare = true
  local tab = vim.api.nvim_get_current_tabpage()

  local left_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[left_buf].buftype = 'nofile'
  vim.bo[left_buf].bufhidden = 'wipe'
  vim.bo[left_buf].filetype = ft
  vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, orig_lines)
  vim.bo[left_buf].modifiable = false

  local right_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[right_buf].buftype = 'nofile'
  vim.bo[right_buf].bufhidden = 'wipe'
  vim.bo[right_buf].filetype = ft
  vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, proposed)
  vim.bo[right_buf].modifiable = false

  local left_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(left_win, left_buf)
  vim.cmd 'vert split'
  local right_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(right_win, right_buf)

  vim.api.nvim_win_call(left_win, function()
    vim.cmd 'diffthis'
    pcall(vim.api.nvim_win_set_cursor, left_win, { math.min(from, #orig_lines), 0 })
    vim.cmd 'normal! zz'
  end)
  vim.api.nvim_win_call(right_win, function()
    vim.cmd 'diffthis'
    pcall(vim.api.nvim_win_set_cursor, right_win, { math.min(from, math.max(1, #proposed)), 0 })
    vim.cmd 'normal! zz'
  end)

  local done = false
  local function close_tab()
    if vim.api.nvim_tabpage_is_valid(tab) then
      vim.api.nvim_set_current_tabpage(tab)
      pcall(vim.cmd, 'diffoff!')
      pcall(vim.cmd, 'tabclose!')
    end
  end

  local function accept()
    if done then
      return
    end
    done = true
    close_tab()
    if vim.api.nvim_buf_is_valid(src_buf) then
      vim.api.nvim_buf_set_lines(src_buf, from - 1, to, false, new_lines)
      NVMessages.info(('Applied edit to %s:%d-%d'):format(label, from, to), { title = 'Quick AI' })
    end
  end

  local function reject()
    if done then
      return
    end
    done = true
    close_tab()
    NVMessages.info('Discarded proposed edit', { title = 'Quick AI' })
  end

  local bar = ('%%#NvTabStrip# %%#NvTitle#Quick Fill %s:%d-%d %%=%%#NvKey# da %%#NvMuted# accept  %%#NvKey# dr %%#NvMuted# reject  %%#NvKey# q %%#NvMuted# close '):format(
    (label:gsub('%%', '%%%%')),
    from,
    to
  )

  for _, pair in ipairs { { left_win, left_buf }, { right_win, right_buf } } do
    local w, b = pair[1], pair[2]
    pcall(vim.api.nvim_set_option_value, 'winbar', bar, { win = w })
    vim.keymap.set('n', 'da', accept, { buffer = b, nowait = true, desc = 'Accept proposed edit' })
    vim.keymap.set('n', { 'dr', 'q', '<Esc>' }, reject, { buffer = b, nowait = true, desc = 'Reject proposed edit' })
  end

  return { tab = tab, accept = accept, reject = reject }
end

-- ── user workflows ──────────────────────────────────────────────────────────

local function snacks_select(items, opts, on_choice)
  local ok, Snacks = pcall(require, 'snacks')
  if ok and Snacks.picker and Snacks.picker.select then
    return Snacks.picker.select(items, opts, on_choice)
  end
  vim.ui.select(items, opts, on_choice)
end

--- Workflow 1: "Find the file that does X" (locate & jump).
---@param query? string
function M.locate(query)
  local function run(q)
    q = vim.trim(q or '')
    if q == '' then
      return
    end
    local cwd = vim.fn.getcwd()
    NVMessages.info('Locating: ' .. q, { title = 'Quick AI' })
    local prompt = table.concat({
      'Find the file(s) and line number(s) in this repository that answer the query below.',
      'Return ONLY 1 to 8 lines in the exact format:',
      'relative/path/to/file:LINE — concise reason',
      'No prose, no markdown fences, no extra commentary.',
      '',
      'Query: ' .. q,
    }, '\n')

    M.run_ephemeral(prompt, {
      cwd = cwd,
      on_done = function(err, text)
        if err then
          if err ~= 'cancelled' then
            NVMessages.warn('Quick locate: ' .. tostring(err))
          end
          return
        end
        local locs = M.parse_locations(text or '', cwd)
        if #locs == 0 then
          local fl = M.open_float('Locate: ' .. q, vim.split(vim.trim(text or '(no response)'), '\n', { plain = true }))
          fl.set_cancel(function() end)
          return
        end
        if #locs == 1 then
          NVBridge.open_file(locs[1].abs, locs[1].line)
          local detail = locs[1].reason ~= '' and (' — ' .. locs[1].reason) or ''
          NVMessages.info(('%s:%d%s'):format(locs[1].path, locs[1].line, detail), { title = 'Locate' })
          return
        end
        snacks_select(locs, {
          prompt = 'Locate · ' .. q,
          format_item = function(loc)
            return ('%s:%d%s'):format(loc.path, loc.line, loc.reason ~= '' and ('  — ' .. loc.reason) or '')
          end,
        }, function(choice)
          if choice then
            NVBridge.open_file(choice.abs, choice.line)
          end
        end)
      end,
    })
  end

  if query and vim.trim(query) ~= '' then
    return run(query)
  end
  vim.ui.input({ prompt = 'Find file / code that does: ' }, function(val)
    if val and vim.trim(val) ~= '' then
      run(val)
    end
  end)
end

--- Workflow 2: "Explain this function" (ephemeral streaming float).
---@param opts? { visual?: boolean }
function M.explain(opts)
  opts = opts or {}
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  local from, to, kind = M.target_range(buf, win, opts.visual == true)
  local name = vim.api.nvim_buf_get_name(buf)
  local rel = name ~= '' and NVFS.display_path(name) or '[buffer]'
  local ft = vim.bo[buf].filetype
  local snippet = table.concat(vim.api.nvim_buf_get_lines(buf, from - 1, to, false), '\n')

  local fl = M.open_float(('Explain %s:%d-%d (%s)'):format(rel, from, to, kind), { '_Thinking…_' })
  local prompt = table.concat({
    ('Explain the %s in `%s` (lines %d–%d) concisely and clearly:'):format(kind, rel, from, to),
    '- Purpose and key inputs/outputs',
    '- Notable edge cases, side effects, or invariants',
    'Keep it brief and scannable in Markdown.',
    '',
    '```' .. ft,
    snippet,
    '```',
  }, '\n')

  local cancel = M.run_ephemeral(prompt, {
    on_delta = function(_, full)
      fl.set_text(full)
    end,
    on_done = function(err, text)
      fl.set_cancel(function() end)
      if err then
        if err ~= 'cancelled' then
          fl.set_text('Error: ' .. tostring(err))
        end
        return
      end
      if text and text ~= '' then
        fl.set_text(text)
      end
    end,
  })
  fl.set_cancel(cancel)
end

--- Workflow 3: "Fill in this function body / inline edit" (diff preview tab).
---@param instruction? string
---@param opts? { visual?: boolean }
function M.fill(instruction, opts)
  opts = opts or {}
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  if not vim.bo[buf].modifiable then
    return NVMessages.warn 'Current buffer is not modifiable'
  end
  local from, to, kind = M.target_range(buf, win, opts.visual == true)
  local total = vim.api.nvim_buf_line_count(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local rel = name ~= '' and NVFS.display_path(name) or '[buffer]'
  local ft = vim.bo[buf].filetype

  local function run(goal)
    local ctx_before = table.concat(vim.api.nvim_buf_get_lines(buf, math.max(0, from - 31), from - 1, false), '\n')
    local target = table.concat(vim.api.nvim_buf_get_lines(buf, from - 1, to, false), '\n')
    local ctx_after = table.concat(vim.api.nvim_buf_get_lines(buf, to, math.min(total, to + 30), false), '\n')

    local task = (goal and vim.trim(goal) ~= '') and vim.trim(goal)
      or 'Fill in or complete this implementation based on its signature, comments, and surrounding code.'

    local prompt = table.concat({
      ('Edit `%s` lines %d–%d (%s).'):format(rel, from, to, kind),
      'Instruction: ' .. task,
      '',
      'Return ONLY the complete replacement for lines ' .. from .. '–' .. to .. ' inside a single fenced code block.',
      'Preserve indentation and style. Do not include lines outside ' .. from .. '–' .. to .. ' or surrounding prose.',
      '',
      'Context before:',
      '```' .. ft,
      ctx_before,
      '```',
      '',
      ('Target lines (%d–%d) to replace:'):format(from, to),
      '```' .. ft,
      target,
      '```',
      '',
      'Context after:',
      '```' .. ft,
      ctx_after,
      '```',
    }, '\n')

    NVMessages.info(('Generating edit for %s:%d-%d…'):format(rel, from, to), { title = 'Quick AI' })
    M.run_ephemeral(prompt, {
      on_done = function(err, text)
        if err then
          if err ~= 'cancelled' then
            NVMessages.warn('Quick fill: ' .. tostring(err))
          end
          return
        end
        local lines = M.extract_code_block(text or '')
        if #lines == 0 then
          NVMessages.warn 'Quick fill returned an empty edit'
          return
        end
        M.preview_diff(buf, from, to, lines)
      end,
    })
  end

  if instruction ~= nil then
    return run(instruction)
  end
  vim.ui.input({ prompt = ('Fill/edit %s:%d-%d (blank = infer): '):format(rel, from, to) }, function(val)
    if val ~= nil then
      run(val)
    end
  end)
end

-- ── setup & keymaps ─────────────────────────────────────────────────────────

function M.setup()
  if NVClose and NVClose.register then
    NVClose.register('quick_ai', M.close_float)
  end

  pcall(vim.api.nvim_del_user_command, 'NVQuick')
  vim.api.nvim_create_user_command('NVQuick', function(args)
    local raw = vim.trim(args.args)
    local sub, rest = raw:match '^(%S+)%s*(.*)$'
    sub = sub and sub:lower() or ''
    if sub == 'locate' or sub == 'find' then
      M.locate(rest ~= '' and rest or nil)
    elseif sub == 'explain' then
      M.explain { visual = args.range > 0 }
    elseif sub == 'fill' or sub == 'edit' then
      M.fill(rest ~= '' and rest or nil, { visual = args.range > 0 })
    elseif sub == 'cancel' then
      M.cancel()
      M.close_float()
    else
      NVMessages.warn 'Usage: :NVQuick <locate [query]|explain|fill [instruction]|cancel>'
    end
  end, {
    nargs = '+',
    range = true,
    desc = 'Fast ephemeral in-editor AI workflows (locate, explain, fill)',
    complete = function(_, line)
      local parts = vim.split(line, '%s+', { trimempty = false })
      if #parts <= 2 then
        return { 'locate', 'explain', 'fill', 'cancel' }
      end
      return {}
    end,
  })
end

-- stylua: ignore
function M.keymaps()
  K.map { '<leader>af', 'Quick AI: locate file / symbol & jump', function() M.locate() end, mode = 'n' }
  K.map { '<leader>ae', 'Quick AI: explain function / context', function() M.explain { visual = false } end, mode = 'n' }
  K.map { '<leader>ae', 'Quick AI: explain selection', function() M.explain { visual = true } end, mode = 'x' }
  K.map { '<leader>ar', 'Quick AI: fill / rewrite function (diff preview)', function() M.fill(nil, { visual = false }) end, mode = 'n' }
  K.map { '<leader>ar', 'Quick AI: fill / rewrite selection (diff preview)', function() M.fill(nil, { visual = true }) end, mode = 'x' }
end

return M
