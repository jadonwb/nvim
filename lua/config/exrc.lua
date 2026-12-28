-- Workspace-only exrc and clean :trust / view lifecycle.
--
-- Neovim's built-in `vim.secure.read()` opens untrusted files with `:sview`
-- (creating a split over the initial unnamed buffer before VimEnter) and
-- lazy.nvim reads project-local `.lazy.lua` specs through it too. Without
-- intervention that leaves `.nvim.lua` / `.lazy.lua` split against the
-- dashboard or an empty startup window, duplicates the prompt when lazy
-- reloads its package cache, and `:trust` alone never applies the file.

local M = {}

local EXRC_NAMES = {
  ['.nvim.lua'] = true,
  ['.nvimrc'] = true,
  ['.exrc'] = true,
}

local LAZY_SPEC_NAME = '.lazy.lua'

local sourced = {}
local installed = false
-- Synchronous duplicate reads happen when lazy.nvim's package cache is cold:
-- Plugin.load() recurses once after Pkg.update() and imports `.lazy.lua`
-- twice. Cache the outcome until the current event-loop turn ends so the user
-- gets one trust prompt, never two back-to-back dialogs.
local recent_reads = {}

local function abs_key(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local abs = vim.fn.fnamemodify(vim.fs.normalize(path), ':p')
  return vim.uv.fs_realpath(abs) or abs
end

local function config_kind(path)
  if type(path) ~= 'string' then
    return nil
  end
  local base = vim.fs.basename(path)
  if EXRC_NAMES[base] then
    return 'exrc'
  end
  if base == LAZY_SPEC_NAME then
    return 'lazy_spec'
  end
  return nil
end

local function is_empty_startup_buf(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return false
  end
  if vim.bo[buf].buftype ~= '' or vim.bo[buf].modified then
    return false
  end
  if vim.api.nvim_buf_get_name(buf) ~= '' then
    return false
  end
  if vim.api.nvim_buf_line_count(buf) > 1 then
    return false
  end
  local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  return first == nil or first == ''
end

local function restore_editor_opts(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  if NVSlots and NVSlots.editor_window then
    NVSlots.editor_window(win)
    return
  end
  vim.wo[win].number = true
  vim.wo[win].relativenumber = true
  vim.wo[win].signcolumn = 'yes'
  vim.wo[win].cursorline = true
end

local function parse_choices(choices)
  local items = {}
  for line in tostring(choices or ''):gmatch('[^\n]+') do
    local label = line:gsub('&', '')
    local key = line:match('&(.)') or label:sub(1, 1)
    local shown
    if #label > 0 and key:lower() == label:sub(1, 1):lower() then
      shown = ('[%s]%s'):format(label:sub(1, 1):lower(), label:sub(2))
    else
      shown = ('[%s] %s'):format(key:lower(), label)
    end
    items[#items + 1] = {
      key = key:lower(),
      label = label,
      shown = shown,
      index = #items + 1,
    }
  end
  return items
end

--- Trusted-config confirm prompt. During init.lua `vim.fn.confirm()` falls
--- back to the legacy bottom prompt where `cmdheight=0` hides the choice row,
--- and ui2's dialog can still be mid-creation. A small centered float works in
--- both phases and always shows the question, path and choices together.
local function prompt_trust(msg, choices, default)
  local items = parse_choices(choices)
  local lines = vim.split(tostring(msg or ''), '\n', { plain = true })
  lines[#lines + 1] = ''
  local parts = {}
  for _, item in ipairs(items) do
    parts[#parts + 1] = item.shown
  end
  if #parts > 0 then
    lines[#lines + 1] = table.concat(parts, '   ')
  end

  local max_w = 0
  for _, line in ipairs(lines) do
    max_w = math.max(max_w, vim.api.nvim_strwidth(line))
  end
  local width = math.min(math.max(max_w + 4, 40), math.max(20, vim.o.columns - 8))
  local max_h = math.max(1, vim.o.lines - 6)
  local row = math.max(1, math.floor((vim.o.lines - #lines) / 2) - 1)
  local col = math.max(1, math.floor((vim.o.columns - width) / 2))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local ok_win, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = 'editor',
    anchor = 'NW',
    row = row,
    col = col,
    width = width,
    height = math.min(#lines, max_h),
    border = 'solid',
    title = { { ' Confirm ', 'NvPopupTitle' } },
    title_pos = 'center',
    zindex = 300,
    style = 'minimal',
    focusable = false,
    noautocmd = true,
  })
  if not ok_win or not win then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return default or 1
  end
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = 'Normal:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,Search:None,IncSearch:None'
  local ok_h, th = pcall(vim.api.nvim_win_text_height, win, { max_height = max_h })
  local height = math.max(1, math.min(ok_h and th.all or #lines, max_h))
  if height ~= #lines then
    pcall(vim.api.nvim_win_set_config, win, {
      row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
      height = height,
    })
  end
  pcall(vim.cmd, 'redraw')
  pcall(vim.api.nvim__redraw, { flush = true })

  local choice
  while true do
    local ok_key, raw = pcall(vim.fn.getcharstr)
    if not ok_key or type(raw) ~= 'string' or raw == '' then
      choice = 0
      break
    end
    local key = vim.fn.keytrans(raw)
    if raw == '\27' or raw == '\3' or key == '<Esc>' or key == '<C-C>' then
      choice = 0
      break
    elseif raw == '\r' or raw == '\n' or key == '<CR>' or key == '<NL>' then
      choice = default or 1
      break
    end
    local lower = raw:sub(1, 1):lower()
    if lower:match '^%d$' then
      local n = tonumber(lower)
      if n and items[n] then
        choice = n
        break
      end
    end
    for _, item in ipairs(items) do
      if lower == item.key then
        choice = item.index
        break
      end
    end
    if choice then
      break
    end
  end

  pcall(vim.api.nvim_win_close, win, true)
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  pcall(vim.cmd, 'redraw')
  return choice or 0
end

local function call_orig_read(orig_read, path)
  -- Respect an explicit confirm override (tests, plugins) and keep headless
  -- runs on the normal code path.
  if rawget(vim.fn, 'confirm') ~= nil or #vim.api.nvim_list_uis() == 0 then
    return orig_read(path)
  end
  local builtin_confirm = vim.fn.confirm
  local wrapper = function(msg, choices, default)
    if type(msg) == 'string' and msg:find('exrc: Found untrusted code', 1, true) then
      return prompt_trust(msg, choices, default)
    end
    return builtin_confirm(msg, choices, default)
  end
  vim.fn.confirm = wrapper
  local ok, result = pcall(orig_read, path)
  if rawget(vim.fn, 'confirm') == wrapper then
    rawset(vim.fn, 'confirm', nil)
  end
  if not ok then
    error(result)
  end
  return result
end

local function handle_viewed(path, sole_empty_win)
  local target = abs_key(path)
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local cur_name = vim.api.nvim_buf_get_name(cur_buf)
  local cur_real = cur_name ~= '' and abs_key(cur_name) or ''
  if not (target and cur_real == target) then
    return
  end

  vim.b[cur_buf].nv_exrc_review = true
  if sole_empty_win and sole_empty_win ~= cur_win and vim.api.nvim_win_is_valid(sole_empty_win) then
    local empty_buf = vim.api.nvim_win_get_buf(sole_empty_win)
    if is_empty_startup_buf(empty_buf) then
      pcall(vim.api.nvim_win_close, sole_empty_win, true)
      if vim.api.nvim_buf_is_valid(empty_buf) and #vim.fn.win_findbuf(empty_buf) == 0 then
        pcall(vim.api.nvim_buf_delete, empty_buf, { force = true })
      end
    end
  end
  restore_editor_opts(cur_win)
end

local function apply_trusted(path)
  local key = abs_key(path)
  if not key then
    return
  end
  if recent_reads[key] then
    recent_reads[key] = nil
  end
  local kind = config_kind(path)
  if not kind or sourced[key] or not vim.uv.fs_stat(key) then
    return
  end

  if kind == 'lazy_spec' then
    -- `.lazy.lua` is a lazy.nvim local spec, not an exrc script: reload the
    -- specs so its imports/opts become active in this session.
    if not package.loaded['lazy.core.plugin'] then
      sourced[key] = true
      vim.schedule(function()
        local ok, err = pcall(vim.cmd.source, vim.fn.fnameescape(key))
        if not ok then
          sourced[key] = nil
          NVMessages.error(('Failed to load local spec %s: %s'):format(vim.fn.fnamemodify(key, ':~:.'), err))
        else
          NVMessages.info('Trusted and loaded local spec ' .. vim.fn.fnamemodify(key, ':~:.'))
        end
      end)
      return
    end
    sourced[key] = true
    vim.schedule(function()
      local ok, err = pcall(function()
        require('lazy.core.plugin').load()
        vim.api.nvim_exec_autocmds('User', { pattern = 'LazyRender', modeline = false })
        vim.api.nvim_exec_autocmds('User', { pattern = 'LazyReload', modeline = false })
      end)
      if not ok then
        sourced[key] = nil
        NVMessages.error(('Failed to load local spec %s: %s'):format(vim.fn.fnamemodify(key, ':~:.'), err))
      else
        NVMessages.info('Trusted and loaded local spec ' .. vim.fn.fnamemodify(key, ':~:.'))
      end
    end)
    return
  end

  sourced[key] = true
  vim.schedule(function()
    local ok, err = pcall(vim.cmd.source, vim.fn.fnameescape(key))
    if not ok then
      sourced[key] = nil
      NVMessages.error(('Failed to source %s: %s'):format(vim.fn.fnamemodify(key, ':~:.'), err))
    else
      NVMessages.info('Trusted and sourced ' .. vim.fn.fnamemodify(key, ':~:.'))
    end
  end)
end

function M.setup(profile)
  local allow = profile and profile.is_workspace and profile.is_workspace() or false
  -- Automatic exrc sourcing stays workspace-only. The secure.read wrapper is
  -- still installed for other profiles because lazy.nvim reads `.lazy.lua`
  -- through vim.secure.read() regardless of the launch profile.
  vim.o.exrc = allow
  if installed then
    return
  end
  installed = true

  local orig_read = vim.secure.read
  vim.secure.read = function(path)
    local key = abs_key(path)
    local cached = key and recent_reads[key]
    if cached then
      return cached.value
    end

    local pre_wins = vim.api.nvim_tabpage_list_wins(0)
    local sole_empty_win
    if #pre_wins == 1 then
      local w = pre_wins[1]
      if is_empty_startup_buf(vim.api.nvim_win_get_buf(w)) then
        sole_empty_win = w
      end
    end

    local result = call_orig_read(orig_read, path)
    if key then
      local entry = { value = result }
      recent_reads[key] = entry
      vim.schedule(function()
        if recent_reads[key] == entry then
          recent_reads[key] = nil
        end
      end)
    end

    if result ~= nil then
      if key then
        sourced[key] = true
      end
      return result
    end

    -- When the user chooses (v)iew on an untrusted file, Neovim runs
    -- `:sview <path>`, leaving a split above/below the empty startup buffer.
    -- Collapse that empty buffer so the file opens cleanly in one full window.
    -- This applies to `.lazy.lua` too, since lazy.nvim reads it with
    -- vim.secure.read().
    if config_kind(path) then
      handle_viewed(path, sole_empty_win)
    end

    return nil
  end

  local orig_trust = vim.secure.trust
  vim.secure.trust = function(opts)
    local ok, msg = orig_trust(opts)
    if not ok then
      return ok, msg
    end

    if opts and opts.action == 'allow' and type(msg) == 'string' and config_kind(msg) then
      local buf = opts.bufnr and (opts.bufnr == 0 and vim.api.nvim_get_current_buf() or opts.bufnr) or nil
      if buf and vim.api.nvim_buf_is_valid(buf) then
        if vim.bo[buf].modified then
          NVMessages.warn 'Trusted unsaved buffer; save it so the disk hash matches on next launch'
        end
        if vim.b[buf].nv_exrc_review then
          vim.b[buf].nv_exrc_review = nil
          if vim.bo[buf].readonly then
            vim.bo[buf].readonly = false
          end
        end
      end

      -- Apply the newly trusted config immediately in this session so
      -- `:trust` does not require a restart.
      apply_trusted(msg)
    end

    return ok, msg
  end
end

return M
