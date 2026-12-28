-- Privileged filesystem & sudoedit helpers for Miller and Neovim.
--
-- Escalation backend order (never blocks Neovim's TTY):
--   1. Direct execution when already uid 0.
--   2. `sudo -n` when cached credentials are already valid (instant, zero prompt).
--   3. `run-as-root` (Omarchy's Quickshell polkit dialog with RUN_AS_ROOT_NOTE).
--   4. `pkexec --keep-cwd` fallback.
--
-- User paths are ALWAYS passed as positional argv items (never interpolated
-- into shell strings) and destructive operations refuse `/` and `$HOME`.

local M = {}

local CACHE_DIR = vim.fn.stdpath 'cache' .. '/nv-sudo'
local TIMEOUT_MS = 120000

local function is_root_uid()
  return vim.uv.getuid and vim.uv.getuid() == 0
end

local function has_cached_sudo()
  if vim.fn.executable 'sudo' ~= 1 then
    return false
  end
  local r = vim.system({ 'sudo', '-n', 'true' }, { timeout = 1500 }):wait()
  return r and r.code == 0
end

---@return string|nil backend
function M.backend()
  if is_root_uid() then
    return 'direct'
  end
  if vim.fn.executable 'run-as-root' == 1 then
    return 'run-as-root'
  end
  if vim.fn.executable 'pkexec' == 1 then
    return 'pkexec'
  end
  if vim.fn.executable 'sudo' == 1 then
    return 'sudo-n'
  end
  return nil
end

--- True when the current user cannot read `path`.
---@param path string
---@return boolean
function M.is_unreadable(path)
  if is_root_uid() or not path or path == '' then
    return false
  end
  return vim.uv.fs_access(path, 'R') ~= true
end

--- True when the current user cannot write `path` (or its parent if `path` doesn't exist yet).
---@param path string
---@return boolean
function M.is_unwritable(path)
  if is_root_uid() or not path or path == '' then
    return false
  end
  local target = vim.uv.fs_lstat(path) and path or vim.fs.dirname(path)
  if not target or target == '' then
    return false
  end
  return vim.uv.fs_access(target, 'W') ~= true
end

local function is_forbidden_destructive(path)
  local norm = vim.fs.normalize(vim.fn.fnamemodify(path, ':p')):gsub('/+$', '')
  if norm == '' or norm == '/' then
    return true
  end
  local home = vim.env.HOME and vim.fs.normalize(vim.env.HOME):gsub('/+$', '') or nil
  if home and norm == home then
    return true
  end
  return false
end

--- Execute `argv` with elevated privileges asynchronously.
---@param argv string[]
---@param opts? { note?: string, cwd?: string, stdin?: string, timeout?: integer }
---@param cb fun(ok: boolean, res: { code: integer, stdout: string, stderr: string, dismissed?: boolean })
function M.exec(argv, opts, cb)
  opts = opts or {}
  local cmd
  local env = vim.tbl_extend('force', vim.fn.environ(), {})
  if opts.note and opts.note ~= '' then
    env.RUN_AS_ROOT_NOTE = opts.note
  end

  if is_root_uid() then
    cmd = argv
  elseif has_cached_sudo() then
    cmd = vim.list_extend({ 'sudo', '-n', '--' }, argv)
  elseif vim.fn.executable 'run-as-root' == 1 then
    cmd = vim.list_extend({ 'run-as-root' }, argv)
  elseif vim.fn.executable 'pkexec' == 1 then
    cmd = vim.list_extend({ 'pkexec', '--keep-cwd' }, argv)
  else
    return vim.schedule(function()
      cb(false, { code = 127, stdout = '', stderr = 'No privilege helper available (install run-as-root or pkexec)' })
    end)
  end

  vim.system(cmd, {
    cwd = opts.cwd,
    env = env,
    stdin = opts.stdin,
    text = false,
    timeout = opts.timeout or TIMEOUT_MS,
  }, function(res)
    vim.schedule(function()
      local out = {
        code = res.code or 1,
        stdout = res.stdout or '',
        stderr = res.stderr or '',
        dismissed = res.code == 126,
      }
      cb(out.code == 0, out)
    end)
  end)
end

--- List immediate entries of a root-owned directory via GNU `find`.
---@param dir string
---@param cb fun(ok: boolean, entries: { name: string, type: string, uid: string, gid: string, size: integer, mtime: integer, mode: string, link?: string }[], err?: string)
function M.list_dir(dir, cb)
  M.exec(
    { 'find', dir, '-mindepth', '1', '-maxdepth', '1', '-printf', '%y\\0%f\\0%u\\0%g\\0%s\\0%T@\\0%m\\0%l\\0' },
    { note = 'list ' .. vim.fn.fnamemodify(dir, ':~') },
    function(ok, res)
      if not ok then
        cb(false, {}, res.dismissed and 'Authentication dismissed' or vim.trim(res.stderr))
        return
      end
      local parts = vim.split(res.stdout or '', '\0', { plain = true })
      local entries = {}
      local type_map = { d = 'directory', f = 'file', l = 'link', p = 'fifo', s = 'socket', b = 'block', c = 'char' }
      local i = 1
      while i + 7 <= #parts do
        local ftype, name = parts[i], parts[i + 1]
        if name and name ~= '' then
          entries[#entries + 1] = {
            type = type_map[ftype] or 'file',
            name = name,
            uid = parts[i + 2] or '0',
            gid = parts[i + 3] or '0',
            size = tonumber(parts[i + 4]) or 0,
            mtime = math.floor(tonumber(parts[i + 5]) or 0),
            mode = parts[i + 6] or '0644',
            link = (parts[i + 7] and parts[i + 7] ~= '') and parts[i + 7] or nil,
          }
        end
        i = i + 8
      end
      cb(true, entries)
    end
  )
end

--- Write a buffer's content to a privileged path atomically (preserving existing
--- inode ownership and permissions when the target already exists).
---@param buf integer
---@param target_path string
---@param cb? fun(ok: boolean, err?: string)
function M.write_buffer(buf, target_path, cb)
  if not vim.api.nvim_buf_is_valid(buf) then
    if cb then
      cb(false, 'Invalid buffer')
    end
    return
  end
  local abs = vim.fs.normalize(vim.fn.fnamemodify(target_path, ':p'))
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local sep = vim.bo[buf].fileformat == 'dos' and '\r\n' or '\n'
  local payload = table.concat(lines, sep)
  if vim.bo[buf].endofline and (#lines > 1 or lines[1] ~= '') then
    payload = payload .. sep
  end

  vim.fn.mkdir(CACHE_DIR, 'p', 448) -- 0700
  local tmp = vim.fs.joinpath(CACHE_DIR, vim.fn.sha256(abs .. ':' .. tostring(vim.uv.hrtime())):sub(1, 16) .. '.tmp')
  local fd = vim.uv.fs_open(tmp, 'w', 384) -- 0600
  if not fd then
    local err = 'Could not create temp file for sudo write'
    NVMessages.error(err)
    if cb then
      cb(false, err)
    end
    return
  end
  vim.uv.fs_write(fd, payload)
  vim.uv.fs_close(fd)

  local script = 'if [ -e "$2" ]; then cat -- "$1" > "$2"; else install -m 0644 -- "$1" "$2"; fi'
  M.exec({ 'sh', '-c', script, 'nv-sudo-write', tmp, abs }, { note = 'write ' .. vim.fn.fnamemodify(abs, ':~') }, function(ok, res)
    pcall(vim.uv.fs_unlink, tmp)
    if ok then
      if vim.api.nvim_buf_is_valid(buf) then
        vim.bo[buf].modified = false
      end
      NVMessages.info('Wrote (sudo): ' .. vim.fn.fnamemodify(abs, ':~'))
      if cb then
        cb(true)
      end
    else
      local err = res.dismissed and 'Authentication dismissed' or vim.trim(res.stderr)
      NVMessages.error('Sudo write failed: ' .. (err ~= '' and err or ('exit ' .. res.code)))
      if cb then
        cb(false, err)
      end
    end
  end)
end

--- Open a privileged file using a `sudoedit`-style user temp buffer that writes
--- back via elevated privileges on `:w` / `<C-s>`.
---@param path string
---@param on_opened? fun(ok: boolean)
function M.edit_file(path, on_opened)
  local abs = vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
  local function open_content(content)
    vim.fn.mkdir(CACHE_DIR, 'p', 448)
    local hash = vim.fn.sha256(abs):sub(1, 16)
    local dir = vim.fs.joinpath(CACHE_DIR, hash)
    vim.fn.mkdir(dir, 'p', 448)
    local tmp = vim.fs.joinpath(dir, vim.fs.basename(abs))
    local fd = vim.uv.fs_open(tmp, 'w', 384) -- 0600
    if not fd then
      NVMessages.error 'Could not create sudoedit temp file'
      if on_opened then
        on_opened(false)
      end
      return
    end
    vim.uv.fs_write(fd, content or '')
    vim.uv.fs_close(fd)

    if NVSlots and NVSlots.open_file then
      NVSlots.open_file(tmp)
    else
      vim.cmd.edit(vim.fn.fnameescape(tmp))
    end
    local buf = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()
    vim.b[buf].nv_sudo_target = abs
    vim.bo[buf].swapfile = false
    vim.bo[buf].undofile = false
    local ft = vim.filetype.match { filename = abs, buf = buf }
    if ft then
      vim.bo[buf].filetype = ft
    end
    if vim.api.nvim_win_is_valid(win) then
      vim.wo[win].winbar = ('%%#NvChipRed# SUDO %%#NvTitle# %s %%='):format(vim.fn.fnamemodify(abs, ':~'):gsub('%%', '%%%%'))
    end
    local grp = vim.api.nvim_create_augroup('NVSudoEdit_' .. buf, { clear = true })
    vim.api.nvim_create_autocmd('BufWritePost', {
      group = grp,
      buffer = buf,
      callback = function()
        M.write_buffer(buf, abs)
      end,
    })
    vim.api.nvim_create_autocmd('BufWipeout', {
      group = grp,
      buffer = buf,
      once = true,
      callback = function()
        pcall(vim.uv.fs_unlink, tmp)
        pcall(vim.api.nvim_del_augroup_by_id, grp)
      end,
    })
    NVMessages.info('Editing with sudo: ' .. vim.fn.fnamemodify(abs, ':~'))
    if on_opened then
      on_opened(true)
    end
  end

  if not M.is_unreadable(abs) and vim.uv.fs_stat(abs) then
    local f = io.open(abs, 'rb')
    local data = f and f:read '*a' or ''
    if f then
      f:close()
    end
    return open_content(data)
  end

  M.exec({ 'cat', '--', abs }, { note = 'read ' .. vim.fn.fnamemodify(abs, ':~') }, function(ok, res)
    if not ok then
      local err = res.dismissed and 'Authentication dismissed' or vim.trim(res.stderr)
      NVMessages.error('Could not read as root: ' .. (err ~= '' and err or ('exit ' .. res.code)))
      if on_opened then
        on_opened(false)
      end
      return
    end
    open_content(res.stdout)
  end)
end

-- ── privileged fs mutations ────────────────────────────────────────────────

function M.mkdir(path, cb)
  M.exec({ 'mkdir', '-p', '--', path }, { note = 'mkdir ' .. vim.fs.basename(path) }, cb)
end

function M.touch(path, cb)
  local parent = vim.fs.dirname(path)
  M.exec(
    { 'sh', '-c', 'mkdir -p -- "$1" && touch -- "$2"', 'nv-sudo-touch', parent, path },
    { note = 'create ' .. vim.fs.basename(path) },
    cb
  )
end

function M.symlink(target, link_path, cb)
  M.exec({ 'ln', '-s', '--', target, link_path }, { note = 'symlink ' .. vim.fs.basename(link_path) }, cb)
end

function M.rename(src, dest, cb)
  local parent = vim.fs.dirname(dest)
  M.exec(
    { 'sh', '-c', 'mkdir -p -- "$1" && mv -f -- "$2" "$3"', 'nv-sudo-mv', parent, src, dest },
    { note = 'move ' .. vim.fs.basename(src) },
    cb
  )
end

function M.copy(src, dest, cb)
  M.exec({ 'cp', '-a', '--', src, dest }, { note = 'copy ' .. vim.fs.basename(src) }, cb)
end

function M.chmod(mode, paths, cb)
  local argv = { 'chmod', mode, '--' }
  for _, p in ipairs(paths) do
    argv[#argv + 1] = p
  end
  M.exec(argv, { note = ('chmod %s (%d item%s)'):format(mode, #paths, #paths == 1 and '' or 's') }, cb)
end

function M.remove(paths, cb)
  local safe = {}
  for _, p in ipairs(paths) do
    if is_forbidden_destructive(p) then
      return vim.schedule(function()
        cb(false, { code = 1, stdout = '', stderr = 'Refusing to delete protected path: ' .. p })
      end)
    end
    safe[#safe + 1] = p
  end
  if #safe == 0 then
    return vim.schedule(function()
      cb(false, { code = 1, stdout = '', stderr = 'No paths to delete' })
    end)
  end
  local argv = { 'rm', '-rf', '--' }
  for _, p in ipairs(safe) do
    argv[#argv + 1] = p
  end
  M.exec(argv, { note = ('delete %d root item%s'):format(#safe, #safe == 1 and '' or 's') }, cb)
end

function M.setup()
  if M._setup then
    return
  end
  M._setup = true
  vim.api.nvim_create_user_command('SudoWrite', function()
    local buf = vim.api.nvim_get_current_buf()
    local target = vim.b[buf].nv_sudo_target or vim.api.nvim_buf_get_name(buf)
    if not target or target == '' then
      return NVMessages.warn 'Current buffer has no file path'
    end
    M.write_buffer(buf, target)
  end, { desc = 'Write current buffer with elevated privileges' })

  vim.api.nvim_create_user_command('SudoEdit', function(args)
    local path = vim.trim(args.args)
    if path == '' then
      path = vim.api.nvim_buf_get_name(0)
    end
    if path == '' then
      return NVMessages.warn 'Specify a file path to edit as root'
    end
    M.edit_file(path)
  end, { nargs = '?', complete = 'file', desc = 'Edit a privileged file via sudoedit workflow' })
end

return M
