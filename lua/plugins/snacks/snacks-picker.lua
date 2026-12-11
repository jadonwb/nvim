NVSPickers = {}
NVFffPicker = {}

local grep_preview_ns = vim.api.nvim_create_namespace 'nvfff.grep_preview'

local NVSPickerVerticalLayout = {
  height = 0.68,
  border = NVBorders.none,
}

local NVSPickerHorizontalLayout = {
  height = 0.85,
  border = NVBorders.none,
}

function NVSPickerVerticalLayout.build(opts)
  local defaults = vim.tbl_extend('keep', {
    width = NVScreen.is_large() and 0.35 or 0.4,
    backdrop = NVUi and NVUi.BACKDROP_BLEND or 70,
  }, NVSPickerVerticalLayout)
  local config = vim.tbl_extend('keep', opts or {}, defaults)
  return {
    layout = {
      box = 'vertical',
      width = config.width,
      height = config.height,
      border = config.border,
      backdrop = config.backdrop,
      { win = 'input', height = 1, title = '{title} {live}', title_pos = 'center', border = NVBorders.bottom_hr },
      { win = 'list', border = NVBorders.list },
      { win = 'preview', title = '{preview}', border = NVBorders.top_hr },
    },
  }
end

function NVSPickerHorizontalLayout.build(opts)
  local defaults = vim.tbl_extend('keep', {
    width = NVScreen.is_large() and 0.75 or 0.85,
    backdrop = NVUi and NVUi.BACKDROP_BLEND or 70,
  }, NVSPickerHorizontalLayout)
  local config = vim.tbl_extend('keep', opts or {}, defaults)
  return {
    layout = {
      box = 'horizontal',
      width = config.width,
      height = config.height,
      border = config.border,
      backdrop = config.backdrop,
      {
        box = 'vertical',
        { win = 'input', height = 1, title = '{title} {live}', title_pos = 'center', border = NVBorders.bottom_hr },
        { win = 'list', border = NVBorders.top_none },
      },
      { win = 'preview', title = '{preview}', width = 0.6, border = NVBorders.preview },
    },
  }
end

NVSPickers.keys = {
  ['<M-f>'] = { 'toggle_maximize', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.open_vsplit] = { 'edit_vsplit', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.open_hsplit] = { 'edit_split', mode = { 'n', 'i', 'v' } },
  ['<C-w>'] = { 'cycle_win', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll.up] = { 'list_scroll_up', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll.down] = { 'list_scroll_down', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll_alt.up] = { 'x_list_scroll_up_bit', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll_alt.down] = { 'x_list_scroll_down_bit', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll_ctx.up] = { 'preview_scroll_up', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.scroll_ctx.down] = { 'preview_scroll_down', mode = { 'n', 'i', 'v' } },
  -- ['<C-S-l>'] = { 'focus_list', mode = { 'n', 'i', 'v' } },
  -- ['<C-S-p>'] = { 'focus_preview', mode = { 'n', 'i', 'v' } },
  ['<C-S-p>'] = { 'toggle_preview', mode = { 'n', 'i', 'v' } },
  ['<C-c>'] = { 'x_copy_absolute_path', mode = { 'n', 'i', 'v' } },
  ['<C-y>'] = { 'x_copy_relative_path', mode = { 'n', 'i', 'v' } },
  ['<C-f>'] = { 'x_copy_filename', mode = { 'n', 'i', 'v' } },
  ['<C-S-f>'] = { 'x_copy_filestem', mode = { 'n', 'i', 'v' } },
  [NVKeymaps.close] = { 'close', mode = { 'n', 'i', 'v' } },
}

NVSPickers.actions = {
  x_list_scroll_up_bit = function(picker)
    picker.list:scroll(-2)
  end,
  x_list_scroll_down_bit = function(picker)
    picker.list:scroll(2)
  end,
  x_copy_absolute_path = function(_, item)
    NVSPickers.copy_path(item, 'absolute')
  end,
  x_copy_relative_path = function(_, item)
    NVSPickers.copy_path(item, 'relative')
  end,
  x_copy_filename = function(_, item)
    NVSPickers.copy_path(item, 'filename')
  end,
  x_copy_filestem = function(_, item)
    NVSPickers.copy_path(item, 'filestem')
  end,
  bufdelete = function(picker)
    NVSPickers.bufdelete(picker)
  end,
  jump = function(picker, item, action)
    local path = item and (item.file or (Snacks and Snacks.picker.util.path(item))) or nil
    if path and not item.buf and NVFS and NVFS.is_external_file and NVFS.is_external_file(path) then
      picker:close()
      NVFS.open_external(path)
      return
    end
    return require('snacks.picker.actions').jump(picker, item, action)
  end,
  confirm = function(picker, item, action)
    local path = item and (item.file or (Snacks and Snacks.picker.util.path(item))) or nil
    if path and not item.buf and NVFS and NVFS.is_external_file and NVFS.is_external_file(path) then
      picker:close()
      NVFS.open_external(path)
      return
    end
    return require('snacks.picker.actions').confirm(picker, item, action)
  end,
}

function NVSPickers.bufdelete(picker)
  picker.preview:reset()
  local bufs = {}
  for _, item in ipairs(picker:selected { fallback = true }) do
    if item.buf then
      bufs[#bufs + 1] = item.buf
    end
  end
  NVQuit.delete_buffers(bufs, function()
    if picker.closed then
      -- A modified buffer's Write / Discard review took focus, which closes
      -- the picker; bring it back once the delete is done.
      vim.schedule(NVSPickers.buffers)
    else
      pcall(picker.refresh, picker)
    end
  end)
end

function NVSPickers.copy_path(item, fmt)
  if item == nil then
    vim.notify('No item selected', vim.log.levels.INFO)
    return
  end
  local result = NVFS.format(item.file, fmt)
  if result ~= nil then
    vim.fn.setreg('+', result)
    NVMessages.info('Copied: ' .. result)
  end
end

--- Buffers other than the one you are in, most recently used first.
---
--- The list is built here rather than by snacks' own options, which go
--- wrong once the picker refreshes after a delete: "current" is whatever
--- buffer is current when the finder runs (the picker's input by then), and
--- last-used times move when buffers are previewed or deleted. So the buffer
--- to leave out is captured when the picker opens, and the order is the
--- editor's own recent list (NVBuffers: files you entered, nothing else).
function NVSPickers.buffers()
  NVBuffers.prune_deleted()
  local origin = vim.api.nvim_get_current_buf()
  Snacks.picker.buffers {
    hidden = false,
    unloaded = true,
    current = true,
    sort_lastused = false,
    finder = function(opts, ctx)
      local items = require('snacks.picker.source.buffers').buffers(opts, ctx)
      local rank = {}
      for i, info in ipairs(NVBuffers.get_managed { sort_lastused = true }) do
        rank[info.bufnr] = i
      end
      local out = {}
      for _, item in ipairs(items) do
        if item.buf and item.buf ~= origin and rank[item.buf] then
          out[#out + 1] = item
        end
      end
      table.sort(out, function(a, b)
        return rank[a.buf] < rank[b.buf]
      end)
      return out
    end,
    layout = NVSPickerVerticalLayout.build(),
    win = {
      input = {
        keys = {
          ['<BS>'] = { 'bufdelete', mode = { 'n' } },
        },
      },
      list = {
        keys = {
          ['dd'] = 'bufdelete',
        },
      },
    },
  }
end

--- Files entered recently, the same oldfiles list the dashboard used to show:
--- every directory, data/cache/state excluded, with a preview.
function NVSPickers.recent()
  Snacks.picker.recent {
    layout = NVSPickerHorizontalLayout.build(),
  }
end

function NVSPickers.git_branches()
  Snacks.picker.git_branches {
    layout = NVSPickerVerticalLayout.build(),
  }
end

function NVSPickers.lsp_document_symbols()
  Snacks.picker.lsp_symbols {
    layout = NVSPickerVerticalLayout.build {
      width = NVScreen.is_large() and 0.5 or 0.8,
      height = 0.9,
    },
  }
end

function NVSPickers.lsp_workspace_symbols()
  Snacks.picker.lsp_workspace_symbols {
    layout = NVSPickerVerticalLayout.build {
      width = NVScreen.is_large() and 0.5 or 0.8,
      height = 0.9,
    },
  }
end

function NVSPickers.lsp_references()
  Snacks.picker.lsp_references {
    auto_confirm = false,
    layout = NVSPickerHorizontalLayout.build(),
  }
end

function NVSPickers.lsp_implementations()
  Snacks.picker.lsp_implementations {
    auto_confirm = false,
    layout = NVSPickerHorizontalLayout.build(),
  }
end

function NVSPickers.lsp_definitions()
  Snacks.picker.lsp_definitions {
    auto_confirm = true,
    layout = NVSPickerVerticalLayout.build(),
  }
end

function NVSPickers.lsp_type_definitions()
  Snacks.picker.lsp_type_definitions {
    auto_confirm = true,
    layout = NVSPickerVerticalLayout.build(),
  }
end

function NVSPickers.lsp_declarations()
  Snacks.picker.lsp_declarations {
    auto_confirm = true,
    layout = NVSPickerVerticalLayout.build(),
  }
end

function NVSPickers.highlights()
  Snacks.picker.highlights {
    layout = NVSPickerVerticalLayout.build(),
  }
end

local function fff_defaults(overrides)
  return vim.tbl_extend('keep', overrides or {}, {
    live = true,
    supports_live = true,
    confirm = 'jump',
    preview = 'file',
    layout = NVSPickerHorizontalLayout.build(),
    win = {
      input = { keys = NVSPickers.keys },
      list = { keys = NVSPickers.keys },
      preview = { keys = NVSPickers.keys },
    },
  })
end

local FFF_GIT_STATUS = {
  untracked = '??',
  modified = ' M',
  deleted = ' D',
  renamed = ' R',
  staged_new = 'A ',
  staged_modified = 'M ',
  staged_deleted = 'D ',
  ignored = '!!',
}

local function files_to_items(query)
  local results = require('fff').file_search(query, {
    mode = 'files',
    max_results = 100,
    -- The dashboard can open the picker while the initial scan is still running.
    wait_for_index_ms = 1000,
  })
  local items = {}
  for i, item in ipairs(results.items) do
    local abs = vim.fn.fnamemodify(item.relative_path, ':p')
    -- Map fff git_status to snacks' 2-char porcelain format for the built-in
    -- file formatter (format.lua:156 reads item.status and renders git icons).
    -- fff returns: clean, untracked, modified, deleted, renamed, staged_new,
    -- staged_modified, staged_deleted, ignored, unknown (fff-core/src/git.rs).
    -- Porcelain "xy": x = index (staged), y = worktree. 'clean'/'unknown' -> nil.
    local status = nil
    if item.git_status and item.git_status ~= '' and item.git_status ~= 'clean' and item.git_status ~= 'unknown' then
      status = FFF_GIT_STATUS[item.git_status]
    end
    items[#items + 1] = {
      text = item.relative_path,
      file = abs,
      pos = { 1, 0 },
      status = status,
      idx = i,
      score = results.scores[i] and results.scores[i].total or 0,
      _fff = { item = item, score = results.scores[i] },
    }
  end
  return items
end

local function grep_to_items(query)
  if query == '' then
    return {}
  end
  local results = require('fff').content_search(query, {
    mode = 'plain',
    smart_case = true,
    page_size = 1000,
    max_matches_per_file = 1000,
  })
  local items = {}
  for _, match in ipairs(results.items) do
    local abs = vim.fn.fnamemodify(match.relative_path, ':p')
    -- Compute pos and positions from match_ranges for preview highlighting.
    -- fff match_ranges are {start_byte, end_byte} pairs (0-based, end exclusive).
    -- snacks preview loc() prefers item.positions (one extmark per char) over
    -- item.end_pos (single contiguous span), positions correctly highlights
    -- only matched chars when there are multiple matches on one line.
    local pos = { match.line_number, match.col or 0 }
    local positions = nil
    if #match.match_ranges > 0 then
      pos = { match.line_number, match.match_ranges[1][1] }
      positions = {}
      for _, range in ipairs(match.match_ranges) do
        for byte = range[1], range[2] - 1 do
          positions[#positions + 1] = byte + 1 -- 0-based byte → 1-based col
        end
      end
    end
    local col1 = pos[2] + 1 -- 1-based
    items[#items + 1] = {
      text = string.format('%s:%d:%d: %s', match.relative_path, match.line_number, col1, vim.trim(match.line_content or '')),
      file = abs,
      pos = pos,
      positions = positions,
      _fff = { match = match },
    }
  end
  return items
end

function NVFffPicker.grep_previewer(ctx)
  Snacks.picker.preview.file(ctx)

  local match = ctx.item._fff and ctx.item._fff.match
  local query = vim.trim(ctx.picker:filter().search or '')
  if not match or match.line_number == nil or match.line_number <= 0 or query == '' then
    return
  end

  -- active match = match text only (CurSearch bg), no whole-line cursorline
  vim.api.nvim_set_option_value('cursorline', false, { win = ctx.preview.win.win })

  local buf = ctx.preview.win.buf
  vim.api.nvim_buf_clear_namespace(buf, grep_preview_ns, 0, -1)

  -- fff's own query parser: strips constraint tokens, matches its search
  local ok, parsed = pcall(require('fff.fuzzy').parse_grep_query, query)
  local needle = (ok and parsed.grep_text) or query
  if needle == '' then
    needle = query
  end
  local has_upper = needle:match '[A-Z]'

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for row, line in ipairs(lines) do
    if row ~= match.line_number then -- active line stays CurSearch via snacks loc()
      local hay, pat = line, needle
      if not has_upper then
        hay, pat = line:lower(), needle:lower()
      end
      local from = 1
      while true do
        local s, e = string.find(hay, pat, from, true)
        if not s then
          break
        end
        vim.api.nvim_buf_set_extmark(buf, grep_preview_ns, row - 1, s - 1, {
          end_col = e,
          hl_group = 'Search', -- tan in your theme
        })
        from = e + 1
      end
    end
  end
end

---@param opts table
---@param ctx snacks.picker.finder.ctx
function NVFffPicker.files_finder(opts, ctx)
  return files_to_items(ctx.filter.search or '')
end

---@param opts table
---@param ctx snacks.picker.finder.ctx
function NVFffPicker.grep_finder(opts, ctx)
  return grep_to_items(ctx.filter.search or '')
end

function NVFffPicker.find_files()
  Snacks.picker(fff_defaults { title = 'Find Files (fff)', finder = NVFffPicker.files_finder })
end

function NVFffPicker.live_grep()
  Snacks.picker(fff_defaults { title = 'Live Grep (fff)', finder = NVFffPicker.grep_finder, preview = NVFffPicker.grep_previewer })
end

function NVFffPicker.live_grep_word()
  local word
  local mode = vim.api.nvim_get_mode().mode
  if mode == 'v' or mode == 'V' or mode == '\22' then
    local ok, region = pcall(vim.fn.getregion, vim.fn.getpos 'v', vim.fn.getpos '.', { type = mode })
    if ok and #region > 0 then
      -- FIXME: I think grep might be able to take newlines?
      word = table.concat(region, ' ') -- replace newlines with spaces for grep
    end
  end
  if not word or word == '' then
    word = vim.fn.expand '<cword>'
  end
  if not word or word == '' then
    return
  end
  Snacks.picker(fff_defaults {
    title = 'Grep Word (fff)',
    finder = NVFffPicker.grep_finder,
    search = word, -- pre-fill the input with the word/selection
    preview = NVFffPicker.grep_previewer,
  })
end

function NVFffPicker.resume()
  -- TODO: improve?
  Snacks.picker.resume()
end

return {
  {
    'folke/snacks.nvim',
    opts = {
      picker = {
        prompt = '❯ ',
        ui_select = true,
        icons = {
          diagnostics = {
            Error = NVIcons.diagnostics.error .. ' ',
            Warn = NVIcons.diagnostics.warn .. ' ',
            Hint = NVIcons.diagnostics.hint .. ' ',
            Info = NVIcons.diagnostics.info .. ' ',
          },
          git = NVIcons.git,
        },
        layout = { cycle = false },
        win = {
          input = { keys = NVSPickers.keys },
          list = { keys = NVSPickers.keys },
          preview = { keys = NVSPickers.keys },
        },
        actions = NVSPickers.actions,
        formatters = {
          file = { filename_first = true, truncate = 80 },
        },
        layouts = {
          -- Snacks' own presets, redrawn in this config's style, so a picker
          -- that does not name one of ours (todo, registers, …) still matches.
          default = NVSPickerHorizontalLayout.build(),
          telescope = NVSPickerHorizontalLayout.build(),
          vertical = NVSPickerVerticalLayout.build(),
          dropdown = NVSPickerVerticalLayout.build(),
          select = {
            layout = {
              box = 'vertical',
              backdrop = 70,
              width = 0.5,
              height = 0.5,
              border = NVBorders.none,
              { win = 'input', height = 1, title = '{title}', title_pos = 'center', border = NVBorders.bottom_hr },
              { win = 'list', border = NVBorders.top_none },
            },
          },
          vscode = {
            hidden = { 'preview' },
            layout = {
              backdrop = 70,
              row = 1,
              width = 0.4,
              min_width = 80,
              height = 0.4,
              border = NVBorders.none,
              box = 'vertical',
              { win = 'input', height = 1, border = NVBorders.bottom_hr, title = '{title} {live} {flags}', title_pos = 'center' },
              { win = 'list', border = NVBorders.top_none },
              { win = 'preview', title = '{preview}', border = NVBorders.padded },
            },
          },
        },
      },
    },
    keys = {
      {
        '<leader><space>',
        NVSPickers.buffers,
        desc = 'Buffers',
      },
      {
        '<leader>sH',
        NVSPickers.highlights,
        desc = 'Search Highlights',
      },
      {
        '<leader>ff',
        NVFffPicker.find_files,
        desc = 'Find Files (fff)',
      },
      {
        '<leader>fs',
        NVFffPicker.live_grep,
        desc = 'Live Grep (fff)',
      },
      {
        '<leader>fw',
        NVFffPicker.live_grep_word,
        mode = { 'n', 'x' },
        desc = 'Grep Word (fff)',
      },
      {
        '<leader>fl',
        NVFffPicker.resume,
        desc = 'Resume Last Picker',
      },

      -- The <leader>s group, restored from LazyVim's snacks picker mappings.
      -- The entries the previous config deleted are still absent:
      -- sb, sB (buffer lines / grep buffers), sg, sG (grep) and sw, sW
      -- (grep word). sr is recent files here, not search and replace.
      {
        '<leader>s"',
        function()
          Snacks.picker.registers()
        end,
        desc = 'Registers',
      },
      {
        '<leader>s/',
        function()
          Snacks.picker.search_history()
        end,
        desc = 'Search History',
      },
      {
        '<leader>sa',
        function()
          Snacks.picker.autocmds()
        end,
        desc = 'Autocmds',
      },
      {
        '<leader>sc',
        function()
          Snacks.picker.command_history()
        end,
        desc = 'Command History',
      },
      {
        '<leader>sC',
        function()
          Snacks.picker.commands()
        end,
        desc = 'Commands',
      },
      {
        '<leader>sd',
        function()
          Snacks.picker.diagnostics()
        end,
        desc = 'Diagnostics',
      },
      {
        '<leader>sD',
        function()
          Snacks.picker.diagnostics_buffer()
        end,
        desc = 'Buffer Diagnostics',
      },
      {
        '<leader>sh',
        function()
          Snacks.picker.help()
        end,
        desc = 'Help Pages',
      },
      {
        '<leader>si',
        function()
          Snacks.picker.icons()
        end,
        desc = 'Icons',
      },
      {
        '<leader>sj',
        function()
          Snacks.picker.jumps()
        end,
        desc = 'Jumps',
      },
      {
        '<leader>sk',
        function()
          Snacks.picker.keymaps()
        end,
        desc = 'Keymaps',
      },
      {
        '<leader>sl',
        function()
          Snacks.picker.loclist()
        end,
        desc = 'Location List',
      },
      {
        '<leader>sm',
        function()
          Snacks.picker.marks()
        end,
        desc = 'Marks',
      },
      {
        '<leader>sM',
        function()
          Snacks.picker.man()
        end,
        desc = 'Man Pages',
      },
      {
        '<leader>sp',
        function()
          Snacks.picker.lazy()
        end,
        desc = 'Search for Plugin Spec',
      },
      {
        '<leader>sq',
        function()
          Snacks.picker.qflist()
        end,
        desc = 'Quickfix List',
      },
      {
        '<leader>sr',
        NVSPickers.recent,
        desc = 'Recent Files',
      },
      {
        '<leader>sR',
        function()
          Snacks.picker.resume()
        end,
        desc = 'Resume',
      },
      {
        '<leader>ss',
        function()
          Snacks.picker.lsp_symbols()
        end,
        desc = 'LSP Symbols',
      },
      {
        '<leader>sS',
        function()
          Snacks.picker.lsp_workspace_symbols()
        end,
        desc = 'LSP Workspace Symbols',
      },
      {
        '<leader>st',
        function()
          -- The source is registered by todo-comments, which loads lazily.
          require('lazy').load { plugins = { 'todo-comments.nvim' } }
          Snacks.picker.todo_comments()
        end,
        desc = 'Todo',
      },
      {
        '<leader>sT',
        function()
          require('lazy').load { plugins = { 'todo-comments.nvim' } }
          Snacks.picker.todo_comments { keywords = { 'TODO', 'FIX', 'FIXME' } }
        end,
        desc = 'Todo/Fix/Fixme',
      },
      {
        '<leader>su',
        function()
          Snacks.picker.undo()
        end,
        desc = 'Undotree',
      },
    },
  },
}
