-- ui2: enable native 0.13 ui2 with conservative patches.
-- msg target default cmd; specific kinds routed; skip some noise; pin msg location + rounded borders.

local message_filters = {
  kinds = {
    search_count = true,
    undo = true,
  },
  ids = {
    ['nvim.indent'] = true,
  },
  text = {
    '%d+L, %d+B',
    '%d+ fewer lines',
    '%d+ more lines',
    '%d+ lines? yanked',
    '%d+ lines? [<>]ed %d+ times?',
    'Already at newest change',
    'Already at oldest change',
    -- Routine interactive Vim feedback (non-modifiable, search wraps,
    -- empty register, no folds, end of quickfix): suppress popups completely.
    'E21:',
    'E353:',
    'E384:',
    'E385:',
    'E490:',
    'E553:',
    'search hit BOTTOM, continuing at TOP',
    'search hit TOP, continuing at BOTTOM',
  },
}

local function should_filter_message(kind, content, id)
  if kind == 'confirm' then
    return false
  end
  if message_filters.kinds[kind] or message_filters.ids[id] then
    return true
  end

  local text = {}
  for _, chunk in ipairs(content or {}) do
    -- msg_show content is {attr_id, text_chunk, hl_id}.
    text[#text + 1] = chunk[2] or ''
  end
  text = table.concat(text)

  for _, pattern in ipairs(message_filters.text) do
    if text:match(pattern) then
      return true
    end
  end

  return false
end

local function setup()
  local ui2 = require 'vim._core.ui2'
  -- Messages stay 4 s; the expanded cmdline takes at most half the screen.
  vim.opt.messagesopt:append { 'timeout:4000', 'maxheight:50' }
  ui2.enable {
    msg = {
      -- With 'cmdheight' 0 the cmd target draws over the statusline; plain
      -- messages go to the corner popup instead.
      targets = {
        default = 'msg',
        echo = 'msg',
        echomsg = 'msg',
        echoerr = 'msg',
        emsg = 'msg',
        wmsg = 'msg',
        lua_error = 'msg',
        lua_print = 'msg',
        progress = 'msg',
        rpc_error = 'msg',
        undo = 'msg',
        quickfix = 'msg',
        shell_ret = 'msg',

        confirm = 'dialog',
        wildlist = 'dialog',

        list_cmd = 'pager',
        verbose = 'pager',
        shell_cmd = 'pager',
        shell_err = 'pager',
        shell_out = 'pager',

        search_cmd = 'msg',
        search_count = 'cmd',
        empty = 'msg',
      },
      dialog = { height = 0.5 },
      msg = { height = 0.3 },
      pager = { height = 0.5 },
    },
  }

  local messages = require 'vim._core.ui2.messages'

  -- Filter live messages before ui2 routes or renders them.
  local orig_msg_show = messages.msg_show
  -- Warnings and errors are mirrored into the notification centre; command
  -- output stays in the message area.
  local mirrored = {
    wmsg = { level = vim.log.levels.WARN },
    emsg = { level = vim.log.levels.ERROR },
    lua_error = { level = vim.log.levels.ERROR, title = 'Lua' },
    echoerr = { level = vim.log.levels.ERROR },
    rpc_error = { level = vim.log.levels.ERROR, title = 'RPC' },
  }

  messages.msg_show = function(kind, content, replace_last, history, append, id, trigger)
    if should_filter_message(kind, content, id) then
      return
    end
    local route = mirrored[kind]
    if route then
      local text = {}
      for _, chunk in ipairs(content or {}) do
        text[#text + 1] = chunk[2] or ''
      end
      local joined = table.concat(text)
      local level, title, source = route.level, route.title, 'ui2.' .. kind
      local search_miss = kind == 'emsg' and joined:match '^E486:%s*(.+)$'
      if search_miss then
        joined, level, title, source = search_miss, vim.log.levels.INFO, 'Search', 'ui2.search'
      end
      -- Errors and warnings become notifications (toast + centre) instead of
      -- ui2's own message window; :messages still has them. When a prompt is
      -- active, still pass through so ui2's dialog shows the prompt context.
      local ok = pcall(function()
        require('features.ui.notify').add(level, joined, {
          title = title,
          source = source,
        })
      end)
      if ok and not (ui2.cmd and ui2.cmd.prompt) then
        return
      end
    end
    local res = orig_msg_show(kind, content, replace_last, history, append, id, trigger)
    if kind == 'confirm' and ui2.cmd then
      -- Ensure cmdline_hide clears and hides the dialog even when confirm
      -- arrived via targets.confirm before cmdline_show set ui2.cmd.dialog.
      ui2.cmd.dialog = true
    end
    return res
  end

  -- Filter the same messages when :messages or g< replays message history.
  local orig_msg_history_show = messages.msg_history_show
  messages.msg_history_show = function(entries, prev_cmd)
    local filtered = {}
    for _, entry in ipairs(entries) do
      if not should_filter_message(entry[1], entry[2]) then
        filtered[#filtered + 1] = entry
      end
    end
    return orig_msg_history_show(filtered, prev_cmd)
  end

  -- Wrap set_pos AFTER original: pin msg top-right, style & stack dialog
  -- above the floating prompt so native confirm() questions stay attached to
  -- their choice buttons, and keep pager clean.
  local orig_set_pos = messages.set_pos
  messages.set_pos = function(tgt, ...)
    local res = orig_set_pos(tgt, ...)
    local wins = ui2.wins
    if not tgt or tgt == 'msg' then
      local win = wins and wins.msg
      if win and vim.api.nvim_win_is_valid(win) then
        local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
        if ok and cfg and not cfg.hide then
          local row, col = 0, vim.o.columns
          local toast_offset = 0
          if NVNotify and NVNotify.anchor then
            row, col = NVNotify.anchor()
          end
          if NVNotify and NVNotify.stack_height then
            toast_offset = NVNotify.stack_height()
          end
          local width = math.min(cfg.width, math.floor(vim.o.columns * 0.5))
          cfg.relative = 'editor'
          cfg.anchor = 'NE'
          cfg.row = row + 1 + toast_offset
          cfg.col = col - 1
          cfg.border = 'solid'
          cfg.width = width
          pcall(vim.api.nvim_win_set_config, win, cfg)
          messages.msg.width = width
          vim.wo[win].wrap = true
          vim.wo[win].winhighlight = 'Normal:NvRaised,FloatBorder:NvRaisedBorder,Search:None,IncSearch:None'
          local ok_h, th = pcall(vim.api.nvim_win_text_height, win, {})
          if ok_h then
            pcall(vim.api.nvim_win_resize, win, -1, math.min(th.all, math.floor(vim.o.lines * 0.3)), {})
          end
        end
      end
    end
    if not tgt or tgt == 'dialog' then
      if NVDialogPin and NVDialogPin() and ui2.cmd and ui2.cmd.level and ui2.cmd.level > 0 then
        NVCmdlinePin()
      end
    end
    if not tgt or tgt == 'pager' then
      local win = wins and wins.pager
      if win and vim.api.nvim_win_is_valid(win) then
        local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
        if ok and cfg and not cfg.hide then
          cfg.border = 'none'
          pcall(vim.api.nvim_win_set_config, win, cfg)
        end
      end
    end
    return res
  end
end

-- Floating command line.
--
-- ui2's cmd window is a float; it is moved to a centred prompt in the upper
-- part of the screen (noice's cmdline popup), on the raised surface with a
-- title chip naming the kind of line. 'cmdheight' stays 0, so the statusline
-- never moves, and blink's completion menu opens below the prompt.

local KINDS = {
  [':'] = ' \u{f0633} Cmdline ',
  ['/'] = ' \u{f0349} Search ',
  ['?'] = ' \u{f0349} Search ',
  ['='] = ' \u{e620} Lua ',
  ['@'] = ' \u{f0a7c} Input ',
}

--- Floats whose own search would be lost under a centred prompt (same
--- surface): the prompt goes to their bottom-right corner instead.
local CORNER_FT = { lazy = true, mason = true }

--- Screen rectangle of the floating prompt (outer, including the padding).
local function prompt_rect()
  local win = vim.api.nvim_get_current_win()
  local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
  if ok and cfg.relative ~= '' and CORNER_FT[vim.bo[vim.api.nvim_win_get_buf(win)].filetype] then
    local pos = vim.api.nvim_win_get_position(win)
    local fw, fh = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
    local width = math.min(48, fw - 4)
    return {
      -- Inside the float's last rows, flush with its right edge.
      row = math.max(1, pos[1] + fh - 3),
      col = pos[2] + fw - width,
      width = width,
    }
  end
  local width = math.min(76, vim.o.columns - 8)
  return {
    row = math.max(1, math.floor((vim.o.lines - 1) * 0.22)),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
  }
end

--- The prompt's screen rectangle, shared with dialogs (features/ui/dialogs.lua) so
--- an input box sits exactly where the command line does.
NVPromptRect = prompt_rect

--- 0-indexed screen position of the cmdline cursor, for blink's menu.
function NVCmdlinePos()
  local ui2 = require 'vim._core.ui2'
  local cmd = ui2.wins and ui2.wins.cmd
  if not (cmd and vim.api.nvim_win_is_valid(cmd)) then
    return nil
  end
  local r = prompt_rect()
  local ok, line = pcall(vim.fn.getcmdline)
  local typed = ok and vim.fn.strdisplaywidth(line or '') or 0
  local height = vim.api.nvim_win_get_height(cmd)
  -- Row: the prompt's last text row plus its bottom padding (the menu opens
  -- on the next row). Col: +1 padding, +1 prompt character.
  return { r.row + height + 1, r.col + 2 + math.min(typed, r.width - 4) }
end

--- Pin ui2's dialog window as a raised modal panel at the prompt rectangle so
--- confirm() questions sit directly above their choice buttons instead of
--- hiding borderless at the bottom of the screen. Returns its height or nil.
---@return integer?
function NVDialogPin()
  local ui2 = require 'vim._core.ui2'
  local win = ui2.wins and ui2.wins.dialog
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
  if not ok_cfg or not cfg or cfg.hide then
    return nil
  end
  local buf = ui2.bufs and ui2.bufs.dialog
  if buf and vim.api.nvim_buf_is_valid(buf) then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    -- Strip leading blank line produced when show_msg appends into an empty dialog buffer.
    if #lines > 1 and lines[1] == '' then
      pcall(vim.api.nvim_buf_set_lines, buf, 0, 1, false, {})
    end
  end
  local r = prompt_rect()
  local width = math.max(24, r.width - 2)
  local max_h = math.max(1, math.floor(vim.o.lines * 0.45))
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = 'Normal:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,Search:None,IncSearch:None'
  pcall(vim.api.nvim_win_set_config, win, {
    relative = 'editor',
    anchor = 'NW',
    row = r.row,
    col = r.col,
    width = width,
    height = 1,
    border = 'solid',
    title = { { ' \u{f0026} Confirm ', 'NvPopupTitle' } },
    title_pos = 'center',
    zindex = 250,
  })
  local ok_h, th = pcall(vim.api.nvim_win_text_height, win, { max_height = max_h })
  local height = math.max(1, math.min(ok_h and th.all or 1, max_h))
  pcall(vim.api.nvim_win_set_config, win, { height = height })
  pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
  return height
end

--- Move the ui2 cmd window to the floating prompt. Returns true when moved.
function NVCmdlinePin()
  local ui2 = require 'vim._core.ui2'
  local cmd = ui2.wins and ui2.wins.cmd
  if not (cmd and vim.api.nvim_win_is_valid(cmd)) then
    return false
  end
  local ok_cmd, cmd_cfg = pcall(vim.api.nvim_win_get_config, cmd)
  if not ok_cmd or not cmd_cfg or cmd_cfg.hide then
    return false
  end
  local r = prompt_rect()
  local dialog_h = NVDialogPin()
  local is_prompt = ui2.cmd and ui2.cmd.prompt == true
  local cmdtype = vim.fn.getcmdtype()
  local title = KINDS[cmdtype]
  if not title then
    if dialog_h then
      title = ' \u{f0a7c} Choice '
    elseif is_prompt then
      title = ' \u{f0026} Confirm '
    else
      title = ' \u{f0633} Cmdline '
    end
  end
  local row = dialog_h and math.min(r.row + dialog_h + 2, math.max(1, vim.o.lines - 4)) or r.row
  pcall(vim.api.nvim_win_set_config, cmd, {
    relative = 'editor',
    anchor = 'NW',
    row = row,
    col = r.col,
    width = math.max(24, r.width - 2),
    height = math.max(1, vim.api.nvim_win_get_height(cmd)),
    border = 'solid',
    title = { { title, 'NvPopupTitle' } },
    title_pos = 'center',
    zindex = 251,
  })
  vim.wo[cmd].winhighlight = 'Normal:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,Search:None,IncSearch:None'
  -- ui2 raises 'cmdheight' to fit the cmdline; floating, it needs no rows.
  if vim.o.cmdheight ~= 0 then
    vim._with({ noautocmd = true, o = { splitkeep = 'screen' } }, function()
      vim.o.cmdheight = 0
    end)
  end
  return true
end

local function pin_cmdline()
  local cmdline = require 'vim._core.ui2.cmdline'
  if cmdline.__nv_pinned then
    return
  end
  cmdline.__nv_pinned = true
  local orig_show = cmdline.cmdline_show
  cmdline.cmdline_show = function(...)
    local args = { ... }
    local level = args[6]
    -- A new prompt starting while the previous prompt's scheduled
    -- cmdline_hide cleanup is still pending: clear and hide the old dialog
    -- first so ui2 replaces its text instead of appending a duplicate, and
    -- NVDialogPin starts from a visible fresh window.
    if (level or 0) > 0 and cmdline.level == 0 and cmdline.dialog then
      local ui2 = require 'vim._core.ui2'
      local dbuf = ui2.bufs and ui2.bufs.dialog
      local dwin = ui2.wins and ui2.wins.dialog
      if dbuf and vim.api.nvim_buf_is_valid(dbuf) then
        pcall(vim.api.nvim_buf_set_lines, dbuf, 0, -1, false, {})
      end
      if dwin and vim.api.nvim_win_is_valid(dwin) then
        local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, dwin)
        if ok_cfg and cfg and not cfg.hide then
          pcall(vim.api.nvim_win_set_config, dwin, { hide = true })
        end
      end
      cmdline.dialog = false
    end
    local result = orig_show(...)
    NVCmdlinePin()
    return result
  end
end

-- blink's menu height is a plain number it re-reads on every update: while
-- the prompt is up, cap it to the rows below the prompt so the menu opens
-- downward instead of flipping above it.
local saved_max_height
local function fit_completion(on)
  local ok, cfg = pcall(require, 'blink.cmp.config')
  if not ok then
    return
  end
  local menu = cfg.completion.menu
  if on then
    local r = prompt_rect()
    local free = vim.o.lines - 1 - (r.row + 3) - 2 -- prompt + padding, menu padding
    saved_max_height = saved_max_height or menu.max_height
    menu.max_height = math.max(3, math.min(saved_max_height, free))
  elseif saved_max_height then
    menu.max_height = saved_max_height
    saved_max_height = nil
  end
end

local cmdline_active = false
vim.api.nvim_create_autocmd('CmdlineEnter', {
  callback = function()
    cmdline_active = true
    vim.schedule(function()
      if cmdline_active then
        fit_completion(true)
      end
    end)
  end,
})

vim.api.nvim_create_autocmd('CmdlineLeave', {
  callback = function()
    cmdline_active = false
    fit_completion(false)
  end,
})

-- Pager buffer keymaps for close (keep q from ui2; add <M-w> and <Esc> equiv)
vim.api.nvim_create_autocmd('FileType', {
  pattern = 'pager',
  callback = function(ev)
    local buf = ev.buf
    local close_cmd = '<Cmd>wincmd c<CR>'
    vim.keymap.set('n', NVKeymaps.close, close_cmd, { buffer = buf, silent = true, nowait = true })
    vim.keymap.set('n', NVKeymaps.close_esc, close_cmd, { buffer = buf, silent = true, nowait = true })
  end,
})

if #vim.api.nvim_list_uis() == 0 then
  vim.api.nvim_create_autocmd('UIEnter', {
    once = true,
    callback = function()
      setup()
      pin_cmdline()
    end,
  })
else
  setup()
  pin_cmdline()
end
