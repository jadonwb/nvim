--- Dialogs: choice (select), text input, and info boxes. Also implements
--- vim.ui.input.
---
--- Every dialog is the same surface as the floating command line
--- (features/ui/ui2.lua): a raised panel with solid padding, a title chip, and the
--- keys it takes as chips in its footer. Dialogs open where the command line
--- does (upper third, centred), so a prompt never jumps around the screen.
---
--- Keys are the same everywhere: <CR> accepts, <Esc> / q / <M-w> cancel, and
--- leaving the dialog cancels. An input starts in insert mode; <Esc> first
--- returns to normal mode (Vim editing), a second <Esc> cancels.

NVDialogs = {}

local ns = vim.api.nvim_create_namespace 'nv-dialog'

local WINHIGHLIGHT = table.concat({
  'Normal:NvRaised',
  'NormalFloat:NvRaised',
  'FloatBorder:NvRaisedBorder',
  'FloatTitle:NvPopupTitle',
  'FloatFooter:NvMuted',
  'CursorLine:NvRaised',
}, ',')

local ICON = {
  input = '\u{f03eb}', -- pencil
  select = '\u{f0349}',
  info = '\u{f02fc}',
}

---@return boolean
local function is_insert()
  return vim.fn.mode():match '^i' ~= nil
end

--- Post-close step shared by every dialog: one schedule boundary that
--- restores insert mode when the dialog was opened from insert mode, then
--- runs the callback.
---@param was_insert boolean
---@return fun(fn?: fun())
local function make_restore_insert(was_insert)
  return function(fn)
    vim.schedule(function()
      if was_insert then
        vim.cmd 'startinsert'
      end
      if fn then
        fn()
      end
    end)
  end
end

--- Footer chips: { { key, label }, … } → ` key  label ` chunks.
--- In Neovim 0.13 FloatFooter combines with the window-local Normal background
--- (NvRaised), so NvMuted works directly without a dedicated highlight group.
---@param keys string[][]
local function footer(keys)
  local chunks = {}
  for i, k in ipairs(keys) do
    if i > 1 then
      chunks[#chunks + 1] = { ' ', 'NvMuted' }
    end
    chunks[#chunks + 1] = { ' ' .. k[1] .. ' ', 'NvKey' }
    chunks[#chunks + 1] = { ' ' .. k[2] .. ' ', 'NvMuted' }
  end
  return chunks
end

--- The command line's rectangle (features/ui/ui2.lua), or the same formula.
local function prompt_rect()
  if NVPromptRect then
    local ok, r = pcall(NVPromptRect)
    if ok and r then
      return r
    end
  end
  local width = math.min(76, vim.o.columns - 8)
  return { row = math.max(1, math.floor((vim.o.lines - 1) * 0.22)), col = math.floor((vim.o.columns - width) / 2), width = width }
end

--- Open the dialog surface for `lines`.
---@param lines string[]
---@param opts { title: string, icon?: string, keys: string[][], width?: integer, height?: integer, center?: boolean, modifiable?: boolean, filetype?: string }
---@return { buf: integer, win: integer }
local function surface(lines, opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = opts.filetype or 'nvdialog'
  vim.bo[buf].modifiable = opts.modifiable or false

  local r = prompt_rect()
  local max_w = math.max(16, vim.o.columns - 6)
  local title = ' ' .. (opts.icon or ICON.select) .. ' ' .. (opts.title or '') .. ' '
  local title_w = vim.fn.strdisplaywidth(title) + 4
  local width = math.max(1, math.min(math.max(opts.width or (r.width - 2), title_w), max_w))
  local max_h = math.max(1, opts.center and (vim.o.lines - 6) or (vim.o.lines - r.row - 4))
  local wrapped_lines = 0
  for _, l in ipairs(lines) do
    local dw = vim.fn.strdisplaywidth(l)
    wrapped_lines = wrapped_lines + math.max(1, math.ceil(dw / math.max(1, width)))
  end
  local height = math.max(1, math.min(opts.height or wrapped_lines, max_h))
  local row = opts.center and math.max(1, math.floor((vim.o.lines - height - 2) / 2)) or r.row

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = row,
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    width = width,
    height = height,
    style = 'minimal',
    border = 'solid',
    title = { { title, 'NvPopupTitle' } },
    title_pos = 'center',
    footer = footer(opts.keys),
    footer_pos = 'right',
    zindex = 250,
  })
  vim.wo[win].winhighlight = WINHIGHLIGHT
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = false
  return { buf = buf, win = win }
end

--- Cancel keys and leave-to-cancel, shared by every dialog.
---@param buf integer
---@param cancel fun()
---@param insert boolean also cancel from insert mode with <M-w>
---@param skip_q? boolean omit `q` when an option shortcut claims it
local function cancel_keys(buf, cancel, insert, skip_q)
  local normal_cancel = skip_q and { '<Esc>', '<C-c>' } or { '<Esc>', 'q', '<C-c>' }
  vim.keymap.set('n', normal_cancel, cancel, { buffer = buf, nowait = true })
  if insert then
    vim.keymap.set('i', '<C-c>', cancel, { buffer = buf, nowait = true })
  end
  vim.keymap.set(insert and { 'n', 'i' } or 'n', NVKeymaps.close, cancel, { buffer = buf, nowait = true })
  vim.api.nvim_create_autocmd('BufLeave', { buffer = buf, once = true, callback = cancel })
end

--- Choice dialog.
---
--- Options are strings or { text, disabled?, reason? }. Each option shows its
--- key: the `shortcuts` key that picks it, else its number. Disabled options
--- are muted and refuse with their `reason`.
---
--- `message` (one or more lines) is centred above the options; `icon` with
--- `icon_hl` prefixes its first line (a file icon from mini.icons).
---
---@param opts { title: string, title_icon?: string, message?: string, icon?: string, icon_hl?: string, options: (string|{text:string,disabled?:boolean,reason?:string})[], shortcuts?: table<string,string>, initial_index?: integer, min_width?: integer }
---@param callback fun(choice: string?)
function NVDialogs.select(opts, callback)
  local options = {}
  for _, raw in ipairs(opts.options or {}) do
    if type(raw) == 'string' then
      options[#options + 1] = { text = raw }
    else
      options[#options + 1] = { text = raw.text, disabled = raw.disabled, reason = raw.reason }
    end
  end
  if #options == 0 then
    return callback(nil)
  end

  -- Collect every shortcut alias for each option while picking a deterministic
  -- display key (preferring the first letter of the option text if mapped).
  local idx_by_text = {}
  for i, o in ipairs(options) do
    idx_by_text[o.text] = i
  end
  local shortcut_keys = {}
  for key in pairs(opts.shortcuts or {}) do
    shortcut_keys[#shortcut_keys + 1] = key
  end
  table.sort(shortcut_keys)

  local key_to_idx = {}
  local display_key = {}
  for _, key in ipairs(shortcut_keys) do
    local value = opts.shortcuts[key]
    local i = idx_by_text[value]
    if i then
      key_to_idx[key] = i
      local first_ch = value:sub(1, 1):lower()
      if not display_key[i] or key:lower() == first_ch then
        display_key[i] = key
      end
    end
  end
  for i, o in ipairs(options) do
    o.key = display_key[i] or tostring(i)
    if not key_to_idx[o.key] then
      key_to_idx[o.key] = i
    end
  end

  local title = opts.title or 'Choose'
  local message = {}
  if opts.message and opts.message ~= '' then
    message = vim.split(opts.message, '\n', { plain = true })
    if opts.icon then
      message[1] = opts.icon .. '  ' .. message[1]
    end
  end

  local items = opts.items or {}
  local badge_w = 0
  for _, item in ipairs(items) do
    if item.badge and item.badge ~= '' then
      badge_w = math.max(badge_w, vim.fn.strdisplaywidth(item.badge))
    end
  end

  local width = math.max(opts.min_width or 36, vim.fn.strdisplaywidth(title) + 8)
  for _, l in ipairs(message) do
    width = math.max(width, vim.fn.strdisplaywidth(l) + 6)
  end
  for _, item in ipairs(items) do
    local row_w = 4 + vim.fn.strdisplaywidth(item.text or '')
    if item.badge and item.badge ~= '' then
      row_w = row_w + badge_w + 4
    end
    width = math.max(width, row_w)
  end
  for _, o in ipairs(options) do
    width = math.max(width, vim.fn.strdisplaywidth(o.text) + #o.key + 10)
  end
  width = math.min(width, vim.o.columns - 8)

  local lines, option_row, item_marks = {}, {}, {}
  for _, l in ipairs(message) do
    local pad = math.max(0, math.floor((width - vim.fn.strdisplaywidth(l)) / 2))
    lines[#lines + 1] = string.rep(' ', pad) .. l
  end
  if #message > 0 then
    lines[#lines + 1] = ''
  end

  if #items > 0 then
    if #lines == 0 then
      lines[#lines + 1] = ''
    end
    for _, item in ipairs(items) do
      local row = #lines
      if item.badge and item.badge ~= '' then
        local chip = ' ' .. item.badge .. ' '
        local pad = string.rep(' ', math.max(0, badge_w - vim.fn.strdisplaywidth(item.badge)))
        local prefix = '  ' .. chip .. pad .. '  '
        local line = prefix .. (item.text or '')
        lines[#lines + 1] = line
        item_marks[#item_marks + 1] = { row, 2, 2 + #chip, item.badge_hl or 'NvChipMutedSoft' }
        if #line > #prefix then
          item_marks[#item_marks + 1] = { row, #prefix, #line, item.text_hl or 'NvTitle' }
        end
      else
        local line = '  ' .. (item.text or '')
        lines[#lines + 1] = line
        item_marks[#item_marks + 1] = { row, 2, #line, item.text_hl or 'NvMuted' }
      end
    end
    lines[#lines + 1] = ''
  end

  for i, o in ipairs(options) do
    lines[#lines + 1] = ('  %s  %s'):format(o.key, o.text)
    option_row[i] = #lines - 1
  end
  -- Room between the options and the footer's key hints.
  lines[#lines + 1] = ''

  local was_insert = is_insert()
  vim.cmd 'stopinsert'
  local restore_insert = make_restore_insert(was_insert)

  local f = surface(lines, {
    title = opts.title or 'Choose',
    icon = opts.title_icon,
    width = width,
    center = opts.center,
    keys = { { 'j k', 'move' }, { 'CR', 'choose' }, { 'Esc', 'cancel' } },
  })
  local buf, win = f.buf, f.win

  -- Message: the first line is the subject (bold), the rest muted.
  for row = 0, #message - 1 do
    local text = lines[row + 1]
    vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { end_col = #text, hl_group = row == 0 and 'NvTitle' or 'NvMuted' })
  end
  if opts.icon and #message > 0 then
    local s0 = lines[1]:find(opts.icon, 1, true)
    if s0 then
      vim.api.nvim_buf_set_extmark(buf, ns, 0, s0 - 1, { end_col = s0 - 1 + #opts.icon, hl_group = opts.icon_hl or 'NvIcon', priority = 300 })
    end
  end
  for _, m in ipairs(item_marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end

  local sel_ns = vim.api.nvim_create_namespace 'nv-dialog-selection'
  local selected = math.max(1, math.min(#options, opts.initial_index or 1))
  while options[selected].disabled and selected < #options do
    selected = selected + 1
  end

  local function draw()
    vim.api.nvim_buf_clear_namespace(buf, sel_ns, 0, -1)
    for i, o in ipairs(options) do
      local row, text = option_row[i], lines[option_row[i] + 1]
      if i == selected then
        vim.api.nvim_buf_set_extmark(buf, sel_ns, row, 0, { line_hl_group = 'NvChipPurple' })
      elseif o.disabled then
        vim.api.nvim_buf_set_extmark(buf, sel_ns, row, 0, { end_col = #text, hl_group = 'NvMuted' })
      else
        vim.api.nvim_buf_set_extmark(buf, sel_ns, row, 1, { end_col = 3 + #o.key, hl_group = 'NvKey' })
      end
    end
    vim.api.nvim_win_set_cursor(win, { option_row[selected] + 1, 0 })
  end
  draw()

  local responded = false
  local function resolve(choice)
    if responded then
      return
    end
    responded = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    restore_insert(function()
      callback(choice)
    end)
  end

  local function pick(i)
    local o = options[i]
    if o.disabled then
      return NVMessages.warn(o.reason or 'This option is not available')
    end
    resolve(o.text)
  end

  local function move(delta)
    local i = selected
    repeat
      i = i + delta
    until i < 1 or i > #options or not options[i].disabled
    if i >= 1 and i <= #options then
      selected = i
      draw()
    end
  end

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true })
  end
  map({ 'j', '<Down>', '<Tab>' }, function()
    move(1)
  end)
  map({ 'k', '<Up>', '<S-Tab>' }, function()
    move(-1)
  end)
  map('<CR>', function()
    pick(selected)
  end)
  for key, i in pairs(key_to_idx) do
    map(key, function()
      pick(i)
    end)
  end
  cancel_keys(buf, function()
    resolve(nil)
  end, false, key_to_idx['q'] ~= nil)
end

-- ── path / custom completion for NVDialogs.input ───────────────────────────

--- Expand filesystem completion candidates for the token before cursor.
---@param mode 'file'|'dir'|'both'
---@param cwd string
---@param prefix string
---@return string[]
local function complete_fs_paths(mode, cwd, prefix)
  local raw = prefix or ''
  local had_tilde = raw:sub(1, 2) == '~/' or raw == '~'
  local expanded = raw
  if raw == '~' then
    expanded = (vim.env.HOME or '') .. '/'
  elseif had_tilde then
    expanded = (vim.env.HOME or '') .. raw:sub(2)
  end

  local dir_part, base_part
  if expanded == '' then
    dir_part, base_part = '', ''
  elseif expanded:sub(-1) == '/' then
    dir_part, base_part = expanded, ''
  else
    dir_part = expanded:match '^(.-/)[^/]*$' or ''
    base_part = expanded:match '([^/]*)$' or expanded
  end

  local scan_dir
  if dir_part == '' then
    scan_dir = cwd
  elseif dir_part:sub(1, 1) == '/' then
    scan_dir = dir_part
  else
    scan_dir = vim.fs.joinpath(cwd, dir_part)
  end

  local show_hidden = base_part:sub(1, 1) == '.'
  local base_lower = base_part:lower()
  local dirs, files = {}, {}
  local handle = vim.uv.fs_scandir(scan_dir)
  if not handle then
    return {}
  end

  local display_dir = dir_part
  if had_tilde then
    local home = (vim.env.HOME or ''):gsub('/+$', '')
    if display_dir == home or display_dir:sub(1, #home + 1) == home .. '/' then
      display_dir = '~' .. display_dir:sub(#home + 1)
    end
  end

  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if show_hidden or name:sub(1, 1) ~= '.' then
      local lower = name:lower()
      local matched = base_lower == '' or lower:sub(1, #base_lower) == base_lower or lower:find(base_lower, 1, true) ~= nil
      if matched then
        local is_dir = ftype == 'directory'
        if not is_dir and (ftype == 'link' or ftype == nil) then
          local st = vim.uv.fs_stat(vim.fs.joinpath(scan_dir, name))
          is_dir = st ~= nil and st.type == 'directory'
        end
        if is_dir then
          dirs[#dirs + 1] = { name = name, prefix_match = lower:sub(1, #base_lower) == base_lower }
        elseif mode ~= 'dir' then
          files[#files + 1] = { name = name, prefix_match = lower:sub(1, #base_lower) == base_lower }
        end
      end
    end
  end

  local function sort_entries(list)
    table.sort(list, function(a, b)
      if a.prefix_match ~= b.prefix_match then
        return a.prefix_match
      end
      return a.name:lower() < b.name:lower()
    end)
  end
  sort_entries(dirs)
  sort_entries(files)

  local out = {}
  for _, d in ipairs(dirs) do
    out[#out + 1] = display_dir .. d.name .. '/'
    if #out >= 80 then
      return out
    end
  end
  for _, f in ipairs(files) do
    out[#out + 1] = display_dir .. f.name
    if #out >= 80 then
      return out
    end
  end
  return out
end

--- Compute completion candidates for `NVDialogs.input` (exposed for tests).
---@param completion string|fun(line: string, col: integer): string[]
---@param line string
---@param col integer 0-based byte col
---@param cwd? string
---@return integer start_col 1-based byte column for `vim.fn.complete`
---@return string[] matches
function NVDialogs.complete_input(completion, line, col, cwd)
  local before = (line or ''):sub(1, col or #(line or ''))
  if type(completion) == 'function' then
    local ok, items = pcall(completion, before, col or #before)
    return 1, (ok and type(items) == 'table') and items or {}
  end
  local base_cwd = cwd or vim.fn.getcwd()
  if completion == 'file' or completion == 'dir' or completion == 'both' or completion == 'file_in_path' then
    -- Support `name -> target` symlink prompts by completing after ` -> `.
    local arrow = before:find(' %-> ')
    if arrow then
      local start = arrow + 4
      local target_prefix = before:sub(start)
      return start, complete_fs_paths(completion == 'dir' and 'dir' or 'both', base_cwd, target_prefix)
    end
    return 1, complete_fs_paths(completion == 'dir' and 'dir' or 'both', base_cwd, before)
  end
  local ok, items = pcall(vim.fn.getcompletion, before, completion)
  return 1, (ok and type(items) == 'table') and items or {}
end

--- Text input.
---
--- Sits exactly where the command line does, at its width. With `multiline`,
--- <CR> inserts a newline and <M-CR> submits (insert and normal mode);
--- `width` / `height` size it (clamped to the screen).
--- Supports `completion = 'file' | 'dir' | 'both' | '<vim complete>' | fun(line, col): string[]`.
---
---@param opts { prompt?: string, default?: string, multiline?: boolean, width?: integer, height?: integer, icon?: string, completion?: string|fun(line: string, col: integer): string[], cwd?: string }
---@param callback fun(value: string?)
function NVDialogs.input(opts, callback)
  opts = opts or {}
  local multiline = opts.multiline == true
  local prompt = type(opts.prompt) == 'string' and opts.prompt or ''
  -- "Rename to: " → "Rename to" (vim.ui.input prompts end in a colon).
  prompt = prompt:gsub(':%s*$', ''):gsub('%s+$', '')
  if prompt == '' then
    prompt = 'Input'
  end

  local default = opts.default ~= nil and tostring(opts.default) or ''
  local lines = default ~= '' and vim.split(default, '\n', { plain = true }) or { '' }

  local completion = opts.completion
  local keys = multiline and { { 'M-CR', 'submit' }, { 'Esc', 'cancel' } } or { { 'CR', 'submit' }, { 'Esc', 'cancel' } }
  if completion then
    table.insert(keys, 1, { 'Tab', 'complete' })
  end

  local was_insert = is_insert()
  local restore_insert = make_restore_insert(was_insert)

  local f = surface(lines, {
    title = prompt,
    icon = opts.icon or ICON.input,
    width = opts.width,
    height = multiline and (opts.height or math.max(#lines, 4)) or 1,
    modifiable = true,
    filetype = 'nvdialog_input',
    keys = keys,
  })
  local buf, win = f.buf, f.win
  vim.wo[win].wrap = multiline
  vim.bo[buf].completeopt = 'menu,menuone,noinsert'

  vim.api.nvim_win_set_cursor(win, { #lines, #lines[#lines] })
  vim.cmd 'startinsert!'

  local responded = false
  local function resolve(value)
    if responded then
      return
    end
    responded = true
    vim.cmd 'stopinsert'
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    restore_insert(function()
      callback(value)
    end)
  end

  local function submit()
    resolve(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
  end

  if completion then
    local function trigger_complete(reverse)
      if vim.fn.pumvisible() == 1 then
        return reverse and '<C-p>' or '<C-n>'
      end
      local cursor = vim.api.nvim_win_get_cursor(win)
      local line = vim.api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1] or ''
      local start_col, matches = NVDialogs.complete_input(completion, line, cursor[2], opts.cwd)
      if #matches == 1 then
        -- Single unambiguous match: insert directly so repeated <Tab> walks directories cleanly.
        vim.schedule(function()
          if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
            return
          end
          local cur_line = vim.api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1] or ''
          local head = cur_line:sub(1, start_col - 1)
          local tail = cur_line:sub(cursor[2] + 1)
          local next_line = head .. matches[1] .. tail
          vim.api.nvim_buf_set_lines(buf, cursor[1] - 1, cursor[1], false, { next_line })
          vim.api.nvim_win_set_cursor(win, { cursor[1], #head + #matches[1] })
        end)
        return ''
      elseif #matches > 1 then
        vim.fn.complete(start_col, matches)
        return reverse and '<C-p>' or '<C-n>'
      end
      return ''
    end
    vim.keymap.set('i', '<Tab>', function()
      return trigger_complete(false)
    end, { buffer = buf, expr = true, nowait = true })
    vim.keymap.set('i', '<S-Tab>', function()
      return trigger_complete(true)
    end, { buffer = buf, expr = true, nowait = true })
  end

  if multiline then
    -- Insert mode keeps its native <CR>; normal mode splits the line.
    vim.keymap.set('n', '<CR>', function()
      local row, col = unpack(vim.api.nvim_win_get_cursor(win))
      local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ''
      vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { line:sub(1, col), line:sub(col + 1) })
      vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
    end, { buffer = buf, nowait = true })
    vim.keymap.set({ 'i', 'n' }, '<A-CR>', submit, { buffer = buf, nowait = true })
    vim.keymap.set({ 'i', 'n' }, '<C-s>', submit, { buffer = buf, nowait = true })
  else
    vim.keymap.set('i', '<CR>', function()
      if vim.fn.pumvisible() == 1 then
        return '<C-y>'
      end
      vim.schedule(submit)
      return ''
    end, { buffer = buf, expr = true, nowait = true })
    vim.keymap.set('n', '<CR>', submit, { buffer = buf, nowait = true })
  end
  cancel_keys(buf, function()
    resolve(nil)
  end, true)
end

-- vim.ui.input is ours (LSP rename, plugins). Live before plugins load
-- (loaded early via editor.lua); snacks' input is disabled separately.
vim.ui.input = function(opts, on_confirm)
  opts = opts or {}
  assert(type(on_confirm) == 'function', 'on_confirm must be a function')
  NVDialogs.input(opts, on_confirm)
end

--- Informational dialog with scrollable static content and optional extmark highlights.
---@param opts { title: string, lines: string[], highlights?: [integer, integer, integer, string][], center?: boolean }
function NVDialogs.info(opts)
  local lines = vim.deepcopy(opts.lines or {})
  if #lines == 0 then
    lines = { '' }
  end
  local width = 40
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l) + 2)
  end

  local was_insert = is_insert()
  vim.cmd 'stopinsert'
  local restore_insert = make_restore_insert(was_insert)

  local f = surface(lines, {
    title = opts.title or 'Info',
    icon = ICON.info,
    width = width,
    center = opts.center,
    keys = { { 'j k', 'scroll' }, { 'Esc', 'close' } },
  })
  local buf, win = f.buf, f.win
  for _, hl in ipairs(opts.highlights or {}) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, hl[1], hl[2], { end_col = hl[3], hl_group = hl[4] })
  end

  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    restore_insert()
  end
  vim.keymap.set('n', '<CR>', close, { buffer = buf, nowait = true })
  cancel_keys(buf, close, false)
end

return NVDialogs
