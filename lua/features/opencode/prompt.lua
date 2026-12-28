-- Floating prompt popup for the internal Neovim agent (`NVPrompt`).
--
-- Strictly scoped to the internal Neovim agent (`metadata.origin = "nvim"`,
-- `agent = "nvim"`). External TUI sessions never share this window: context
-- keys (`<leader>ai`, `<leader>aI`, `<leader>ad`, `<leader>ao`, `<leader>ak`,
-- `<leader>ac`) append directly into the OpenCode TUI composer instead.
--
--   <leader>aa  open / close floating internal agent prompt (visual: prefill @file:a-b)
--   <leader>ap  pick a preset prompt/template from `lua/config/opencode_prompts.lua`

NVPrompt = {}
local M = NVPrompt

local state = {
  buf = nil, ---@type integer|nil
  win = nil, ---@type integer|nil
  origin_win = nil, ---@type integer|nil
}

local function valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function valid_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function prompt_title()
  local S = NVOpenCodeSessions
  local id = S and S.internal_id and S.internal_id() or nil
  local chunks = { { ' 󰚩 Neovim Agent ', 'NvPopupTitle' } }
  if not id then
    chunks[#chunks + 1] = { ' new session ', 'NvMuted' }
    return chunks
  end
  local info = S.info[id] or {}
  local title = info.title or id:sub(1, 12)
  if vim.fn.strchars(title) > 28 then
    title = vim.fn.strcharpart(title, 0, 27) .. '…'
  end
  chunks[#chunks + 1] = { ' ' .. title .. ' ', 'NvDim' }
  local perms, forms = S.waiting(id)
  if perms + forms > 0 then
    chunks[#chunks + 1] = { ' 󰂞 waiting ', 'NvChipYellow' }
  elseif S.busy[id] then
    chunks[#chunks + 1] = { ' ● working ', 'NvAI' }
  end
  local C = package.loaded['features.opencode.client']
  if C and C.state == 'disconnected' and C.last_error then
    chunks[#chunks + 1] = { ' offline ', 'NvRed' }
  end
  return chunks
end

local function refresh_chrome()
  if not valid_win(state.win) then
    return
  end
  pcall(vim.api.nvim_win_set_config, state.win, {
    title = prompt_title(),
    title_pos = 'center',
  })
end

local function ensure_buf()
  if valid_buf(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  state.buf = buf
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'nvprompt'
  pcall(vim.api.nvim_buf_set_name, buf, 'opencode://prompt')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '' })
  vim.bo[buf].modifiable = true

  -- Placeholder hint while the draft is empty.
  local hint_ns = vim.api.nvim_create_namespace('nvprompt-float-' .. buf)
  local hint_id
  local function sync_hint()
    if not valid_buf(buf) then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
    local empty = #lines <= 1 and vim.trim(lines[1] or '') == ''
    if empty and not hint_id then
      hint_id = vim.api.nvim_buf_set_extmark(buf, hint_ns, 0, 0, {
        virt_text = { { 'Ask the Neovim agent… (@file, $skill, /cmd, M-p presets)', 'NvMuted' } },
        virt_text_pos = 'overlay',
      })
    elseif not empty and hint_id then
      pcall(vim.api.nvim_buf_del_extmark, buf, hint_ns, hint_id)
      hint_id = nil
    end
  end
  vim.b[buf].nv_sync_hint = sync_hint
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufEnter' }, {
    buffer = buf,
    callback = sync_hint,
  })
  sync_hint()

  ---@param delivery? 'queue'|'steer'
  local function submit(delivery)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = vim.trim(table.concat(lines, '\n'))
    if text == '' then
      return
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '' })
    M.close()
    require('features.opencode.agent').send(text, {
      delivery = delivery,
      on_error = function()
        if valid_buf(buf) and vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '')) == '' then
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        end
      end,
    })
  end

  vim.keymap.set({ 'n', 'i' }, '<CR>', function()
    local ok, blink = pcall(require, 'blink.cmp')
    if ok and vim.fn.mode() == 'i' and blink.is_visible() and blink.get_selected_item() then
      blink.accept()
      return
    end
    submit 'queue'
  end, { buffer = buf, nowait = true, desc = 'Send prompt (or accept completion)' })

  vim.keymap.set({ 'n', 'i' }, '<M-CR>', function()
    submit 'steer'
  end, { buffer = buf, nowait = true, desc = 'Send prompt now (steer running turn)' })

  vim.keymap.set('i', '<S-CR>', '<CR>', { buffer = buf, desc = 'New line' })
  vim.keymap.set('i', '<C-j>', '<CR>', { buffer = buf, desc = 'New line' })

  vim.keymap.set({ 'n', 'i' }, '<M-p>', function()
    vim.cmd 'stopinsert'
    M.pick_preset()
  end, { buffer = buf, nowait = true, desc = 'Pick preset prompt' })

  vim.keymap.set('n', '<M-a>', function()
    M.close()
    if NVBridge and NVBridge.toggle then
      NVBridge.toggle()
    end
  end, { buffer = buf, nowait = true, desc = 'Open internal agent transcript' })

  vim.keymap.set('n', { 'q', '<Esc>', NVKeymaps.close }, function()
    M.close()
  end, { buffer = buf, nowait = true, silent = true, desc = 'Close prompt popup' })

  vim.keymap.set('i', NVKeymaps.close, function()
    vim.cmd 'stopinsert'
    M.close()
  end, { buffer = buf, nowait = true, silent = true, desc = 'Close prompt popup' })

  pcall(function()
    require('features.opencode.context').setup_buffer(buf)
  end)

  return buf
end

--- Append text or lines into the internal prompt draft buffer.
---@param what string|string[]
---@param opts? { replace?: boolean }
function M.set_draft(what, opts)
  opts = opts or {}
  local buf = ensure_buf()
  local lines = type(what) == 'table' and vim.deepcopy(what) or vim.split(tostring(what), '\n', { plain = true })
  if opts.replace then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  else
    local existing = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local is_empty = #existing == 1 and vim.trim(existing[1] or '') == ''
    if is_empty then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    elseif #lines == 1 then
      local last = existing[#existing] or ''
      local sep = (last == '' or last:match '%s$') and '' or ' '
      vim.api.nvim_buf_set_lines(buf, #existing - 1, #existing, false, { last .. sep .. lines[1] })
    else
      vim.api.nvim_buf_set_lines(buf, #existing, #existing, false, lines)
    end
  end
  pcall(function()
    require('features.opencode.context').decorate(buf)
  end)
  if type(vim.b[buf].nv_sync_hint) == 'function' then
    pcall(vim.b[buf].nv_sync_hint)
  end
  if valid_win(state.win) then
    local last_row = vim.api.nvim_buf_line_count(buf)
    local last_line = vim.api.nvim_buf_get_lines(buf, last_row - 1, last_row, false)[1] or ''
    pcall(vim.api.nvim_win_set_cursor, state.win, { last_row, #last_line })
  end
end

function M.is_open()
  return valid_win(state.win)
end

function M.buf()
  return valid_buf(state.buf) and state.buf or nil
end

function M.close()
  if not valid_win(state.win) then
    state.win = nil
    return false
  end
  local win = state.win
  state.win = nil
  pcall(vim.cmd, 'stopinsert')
  pcall(vim.api.nvim_win_close, win, true)
  if valid_win(state.origin_win) then
    pcall(vim.api.nvim_set_current_win, state.origin_win)
  end
  state.origin_win = nil
  return true
end

--- Open the floating internal agent prompt.
---@param opts? { prefill?: string|string[], replace?: boolean, insert?: boolean }
function M.open(opts)
  opts = opts or {}
  local buf = ensure_buf()

  if opts.prefill then
    M.set_draft(opts.prefill, { replace = opts.replace })
  end

  if valid_win(state.win) then
    vim.api.nvim_set_current_win(state.win)
    refresh_chrome()
  else
    local cur = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_config(cur).relative == '' then
      state.origin_win = cur
    end
    local width = math.min(86, math.max(48, vim.o.columns - 10))
    local height = math.min(10, math.max(5, math.floor(vim.o.lines * 0.22)))
    local row = math.max(2, math.floor((vim.o.lines - height) * 0.65))
    local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))

    local win = vim.api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = row,
      col = col,
      width = width,
      height = height,
      style = 'minimal',
      border = 'solid',
      title = prompt_title(),
      title_pos = 'center',
      footer = {
        { ' CR ', 'NvKey' },
        { ' send  ', 'NvMuted' },
        { ' M-CR ', 'NvKey' },
        { ' steer  ', 'NvMuted' },
        { ' M-p ', 'NvKey' },
        { ' presets  ', 'NvMuted' },
        { ' M-a ', 'NvKey' },
        { ' transcript  ', 'NvMuted' },
        { ' q ', 'NvKey' },
        { ' close ', 'NvMuted' },
      },
      footer_pos = 'center',
      zindex = 210,
    })
    state.win = win
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].winhighlight = 'Normal:NvRaised,NormalFloat:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,FloatFooter:NvMuted'

    vim.api.nvim_create_autocmd('WinClosed', {
      pattern = tostring(win),
      once = true,
      callback = function()
        if state.win == win then
          state.win = nil
        end
      end,
    })
  end

  local last_row = vim.api.nvim_buf_line_count(buf)
  local last_line = vim.api.nvim_buf_get_lines(buf, last_row - 1, last_row, false)[1] or ''
  pcall(vim.api.nvim_win_set_cursor, state.win, { last_row, #last_line })
  if opts.insert ~= false then
    vim.cmd 'startinsert!'
  end
  return state.win
end

--- Toggle the floating internal agent prompt. In visual mode, pre-fills `@file:a-b `.
---@param opts? { visual?: boolean }
function M.toggle(opts)
  opts = opts or {}
  if M.is_open() and not opts.visual then
    M.close()
    return
  end
  local prefill
  if opts.visual then
    local ctx = require 'features.opencode.context'
    local buf = vim.api.nvim_get_current_buf()
    local a, b = ctx.visual_range()
    local ref = ctx.reference(buf, a, b)
    if ref then
      prefill = ref .. ' '
    end
  end
  M.open { prefill = prefill }
end

--- Load preset prompts from `lua/config/opencode_prompts.lua` (re-read live so
--- edits take effect without restarting).
---@return { name: string, desc?: string, text: string, include_context?: boolean, include_diagnostics?: boolean, submit?: boolean }[]
function M.presets()
  package.loaded['config.opencode_prompts'] = nil
  local ok, list = pcall(require, 'config.opencode_prompts')
  return ok and type(list) == 'table' and list or {}
end

--- Build the prompt text for a preset given the source buffer/range.
---@param preset table
---@param src { buf: integer, from: integer, to: integer, visual: boolean }
---@return string
function M.render_preset(preset, src)
  local ctx = require 'features.opencode.context'
  local parts = {}
  if preset.include_context and src and vim.api.nvim_buf_is_valid(src.buf) then
    local ref = ctx.reference(src.buf, src.from, src.to)
    if ref then
      parts[#parts + 1] = ref
    end
  end
  if preset.include_diagnostics and src and vim.api.nvim_buf_is_valid(src.buf) then
    local diag = ctx.diagnostics(src.buf, src.from, src.to)
    if not diag and not src.visual then
      diag = ctx.diagnostics(src.buf, 1, vim.api.nvim_buf_line_count(src.buf), true)
    end
    if diag then
      parts[#parts + 1] = table.concat(diag, '\n')
    end
  end
  if type(preset.text) == 'string' and preset.text ~= '' then
    parts[#parts + 1] = preset.text
  end
  return table.concat(parts, '\n')
end

--- Open the preset-prompt selection picker.
---@param opts? { visual?: boolean }
function M.pick_preset(opts)
  opts = opts or {}
  local ctx = require 'features.opencode.context'
  local src_win = valid_win(state.origin_win) and state.origin_win or (NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win())
  local src_buf = valid_win(src_win) and vim.api.nvim_win_get_buf(src_win) or vim.api.nvim_get_current_buf()
  local from, to
  if opts.visual then
    from, to = ctx.visual_range()
  else
    local row = valid_win(src_win) and vim.api.nvim_win_get_cursor(src_win)[1] or 1
    from, to = row, row
  end
  local src = { buf = src_buf, from = from, to = to, visual = opts.visual == true }

  local items = M.presets()
  if #items == 0 then
    return NVMessages.info 'No preset prompts defined in lua/config/opencode_prompts.lua'
  end

  local function choose(preset)
    if not preset then
      return
    end
    local text = M.render_preset(preset, src)
    if preset.submit then
      M.close()
      require('features.opencode.agent').send(text)
    else
      M.open { prefill = text, replace = true, insert = true }
    end
  end

  local ok, Snacks = pcall(require, 'snacks')
  if ok and Snacks.picker and Snacks.picker.select then
    Snacks.picker.select(items, {
      prompt = 'Neovim Agent · Presets',
      format_item = function(item)
        return item.name .. (item.desc and ('  — ' .. item.desc) or '')
      end,
    }, choose)
  else
    vim.ui.select(items, {
      prompt = 'Neovim Agent · Presets',
      format_item = function(item)
        return item.name .. (item.desc and ('  — ' .. item.desc) or '')
      end,
    }, choose)
  end
end

function M.setup()
  if NVClose and NVClose.register then
    NVClose.register('opencode_prompt', M.close)
  end
  local group = vim.api.nvim_create_augroup('NV opencode prompt float', { clear = true })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = { 'NVOpenCodeSession', 'NVOpenCodeState' },
    callback = refresh_chrome,
  })
end

-- stylua: ignore
function M.keymaps()
  K.map { '<leader>aa', 'Neovim agent prompt (float)', function() M.toggle { visual = false } end, mode = 'n' }
  K.map { '<leader>aa', 'Neovim agent prompt with selection', function() M.toggle { visual = true } end, mode = 'x' }
  K.map { '<leader>ap', 'Neovim agent preset prompts', function() M.pick_preset { visual = false } end, mode = 'n' }
  K.map { '<leader>ap', 'Neovim agent preset prompts (selection)', function() M.pick_preset { visual = true } end, mode = 'x' }
end

return M
