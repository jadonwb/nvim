-- Autocmds that LazyVim installed and this config relies on.
--
-- Kept deliberately small: each entry has a visible effect. Anything that only
-- made LazyVim's own plugins behave is gone with LazyVim.

-- Files changed on disk reload by themselves: 'autoread' watches them
-- (Neovim 0.13), so there is no checktime autocmd here.

-- Yanked and put text flash briefly.
vim.api.nvim_create_autocmd({ 'TextYankPost', 'TextPutPost' }, {
  group = vim.api.nvim_create_augroup('NV highlight_yank', { clear = true }),
  callback = function()
    vim.hl.hl_op()
  end,
})

vim.api.nvim_create_autocmd('VimResized', {
  group = vim.api.nvim_create_augroup('NV resize_splits', { clear = true }),
  callback = function()
    local current_tab = vim.fn.tabpagenr()
    vim.cmd 'tabdo wincmd ='
    vim.cmd('tabnext ' .. current_tab)
  end,
})

-- Reopen a buffer at its last cursor position.
vim.api.nvim_create_autocmd('BufReadPost', {
  group = vim.api.nvim_create_augroup('NV last_loc', { clear = true }),
  callback = function(event)
    local buf = event.buf
    if vim.bo[buf].filetype == 'gitcommit' or vim.b[buf].nv_last_loc then
      return
    end
    vim.b[buf].nv_last_loc = true
    local win = vim.fn.bufwinid(buf)
    if win == -1 then
      return
    end
    local mark = vim.api.nvim_buf_get_mark(buf, '"')
    if mark[1] > 0 and mark[1] <= vim.api.nvim_buf_line_count(buf) then
      pcall(vim.api.nvim_win_set_cursor, win, mark)
    end
  end,
})

-- Read-only scratch filetypes close with q (quickfix and grug-far own their own q maps).
vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV close_with_q', { clear = true }),
  pattern = {
    'PlenaryTestPopup',
    'checkhealth',
    'dbout',
    'gitsigns-blame',
    'lspinfo',
    'startuptime',
    'tsplayground',
  },
  callback = function(event)
    vim.bo[event.buf].buflisted = false
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(event.buf) then
        return
      end
      vim.keymap.set('n', 'q', function()
        pcall(vim.cmd, 'close')
        pcall(vim.api.nvim_buf_delete, event.buf, { force = true })
      end, { buffer = event.buf, silent = true, desc = 'Quit buffer' })
    end)
  end,
})

vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV man_unlisted', { clear = true }),
  pattern = { 'man' },
  callback = function(event)
    vim.bo[event.buf].buflisted = false
  end,
})

-- Prose filetypes wrap and spell-check.
vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV wrap_spell', { clear = true }),
  pattern = { 'text', 'plaintex', 'typst', 'gitcommit' },
  callback = function()
    vim.opt_local.wrap = true
    vim.opt_local.spell = true
  end,
})

-- json/jsonc honour conceallevel 0 so quotes and braces stay visible.
vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV json_conceal', { clear = true }),
  pattern = { 'json', 'jsonc', 'json5' },
  callback = function()
    vim.opt_local.conceallevel = 0
  end,
})

-- Create intermediate directories on write.
vim.api.nvim_create_autocmd('BufWritePre', {
  group = vim.api.nvim_create_augroup('NV auto_create_dir', { clear = true }),
  callback = function(event)
    if event.match:match '^%w%w+:[\\/][\\/]' then
      return
    end
    local file = vim.uv.fs_realpath(event.match) or event.match
    vim.fn.mkdir(vim.fn.fnamemodify(file, ':p:h'), 'p')
  end,
})

vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV markdown_opts', { clear = true }),
  pattern = { 'markdown' },
  callback = function()
    vim.opt_local.wrap = false
    vim.opt_local.linebreak = true
    vim.opt_local.spell = true
  end,
})

vim.api.nvim_create_autocmd('FileType', {
  group = vim.api.nvim_create_augroup('NV gitcommit_opts', { clear = true }),
  pattern = { 'gitcommit' },
  callback = function()
    vim.b.completion = false
  end,
})
