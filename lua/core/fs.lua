NVFS = {}

local format = vim.fn.fnamemodify

--- Path relative to the cwd when inside it, otherwise `~`-shortened.
---@param loc string
---@return string
function NVFS.display_path(loc)
  local abs = vim.fs.normalize(format(loc, ':p'))
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  if cwd == '/' then
    return abs
  end
  cwd = cwd:gsub('/+$', '')
  if abs == cwd then
    return '.'
  end
  if abs:sub(1, #cwd + 1) == cwd .. '/' then
    return abs:sub(#cwd + 2)
  end
  return format(abs, ':~')
end

---@param loc string
---@param fmt "absolute" | "relative" | "filename" | "filestem"
---@return string | nil
function NVFS.format(loc, fmt)
  if type(loc) ~= 'string' or loc == '' then
    return nil
  end
  if fmt == 'absolute' then
    return vim.fs.normalize(format(loc, ':p'))
  elseif fmt == 'relative' then
    return format(loc, ':.')
  elseif fmt == 'filename' then
    return format(loc, ':t')
  elseif fmt == 'filestem' then
    return format(loc, ':t:r')
  else
    NVMessages.error('Invalid path format: ' .. fmt)
    return nil
  end
end

-- Extensions that should always open inside Neovim even if they contain stray
-- NUL or control bytes (e.g. UART/serial capture logs).
local TEXT_EXTS = {
  log = true, txt = true, md = true, markdown = true, rst = true, adoc = true,
  csv = true, tsv = true, json = true, jsonc = true, jsonl = true, ndjson = true,
  yaml = true, yml = true, toml = true, ini = true, cfg = true, conf = true,
  xml = true, html = true, htm = true, css = true, scss = true, svg = true,
  lua = true, py = true, js = true, ts = true, jsx = true, tsx = true,
  c = true, h = true, cpp = true, hpp = true, cc = true, cxx = true,
  rs = true, go = true, zig = true, java = true, kt = true, rb = true,
  sh = true, bash = true, zsh = true, fish = true, ps1 = true,
  sql = true, tex = true, typ = true, qmd = true, r = true,
  diff = true, patch = true, env = true, vim = true, cmake = true,
}

-- Extensions that should open in an external desktop app rather than as text
-- buffers inside Neovim.
local EXTERNAL_EXTS = {
  -- Documents & office
  pdf = true, doc = true, docx = true, xls = true, xlsx = true,
  ppt = true, pptx = true, odt = true, ods = true, odp = true,
  rtf = true, epub = true,
  -- Raster images
  png = true, jpg = true, jpeg = true, webp = true, gif = true,
  bmp = true, tif = true, tiff = true, ico = true, avif = true, heic = true,
  -- Audio & video
  mp3 = true, wav = true, flac = true, ogg = true, m4a = true, aac = true,
  mp4 = true, mkv = true, avi = true, mov = true, webm = true, wmv = true,
  -- Archives, binaries & fonts
  zip = true, tar = true, gz = true, xz = true, bz2 = true, zst = true,
  ['7z'] = true, rar = true, deb = true, rpm = true, appimage = true,
  exe = true, dll = true, so = true, o = true, a = true, bin = true,
  elf = true, out = true, wasm = true, pyc = true, class = true, jar = true,
  db = true, sqlite = true, sqlite3 = true,
  ttf = true, otf = true, woff = true, woff2 = true,
}

local BINARY_MAGIC = {
  '\127ELF',
  '\137PNG\r\n\26\n',
  '%PDF-',
  'PK\3\4',
  '\255\216\255',
  'GIF87a',
  'GIF89a',
  'SQLite format 3\0',
  '\31\139', -- gzip
  '\2537zXZ\0', -- xz
  '\0asm', -- wasm
}

--- Heuristic check on the first chunk of a file for unknown/extensionless files.
--- Tolerates occasional stray NUL/control bytes in otherwise plain text (such as
--- serial logs or ANSI output) while still catching real binary payloads.
---@param head string
---@return boolean
local function looks_binary(head)
  local len = #head
  if len == 0 then
    return false
  end
  for _, magic in ipairs(BINARY_MAGIC) do
    if head:sub(1, #magic) == magic then
      return true
    end
  end
  local nuls, ctrl = 0, 0
  for i = 1, len do
    local b = head:byte(i)
    if b == 0 then
      nuls = nuls + 1
      ctrl = ctrl + 1
    elseif b < 32 and b ~= 9 and b ~= 10 and b ~= 12 and b ~= 13 and b ~= 27 then
      ctrl = ctrl + 1
    end
  end
  if nuls == 0 then
    return (ctrl / len) > 0.30
  end
  return (nuls / len) > 0.02 or (ctrl / len) > 0.10
end

local binary_cache = {}
local binary_cache_size = 0

--- True when `path` is a non-text document, media, archive, or binary file
--- that should open externally instead of being loaded into a Neovim buffer.
---@param path string?
---@return boolean
function NVFS.is_external_file(path)
  if type(path) ~= 'string' or path == '' then
    return false
  end
  local st = vim.uv.fs_stat(path)
  if st and st.type ~= 'file' then
    return false
  end
  local ext = (path:match '%.([^./\\]+)$' or ''):lower()
  if ext ~= '' then
    if TEXT_EXTS[ext] then
      return false
    end
    if EXTERNAL_EXTS[ext] then
      return true
    end
  end
  if not st or st.size == 0 then
    return false
  end
  local key = ('%s:%d:%d:%d'):format(path, st.mtime and st.mtime.sec or 0, st.mtime and st.mtime.nsec or 0, st.size)
  local cached = binary_cache[key]
  if cached ~= nil then
    return cached
  end
  local fd = io.open(path, 'rb')
  if not fd then
    return false
  end
  local head = fd:read(4096) or ''
  fd:close()
  local is_bin = looks_binary(head)
  if binary_cache_size > 256 then
    binary_cache = {}
    binary_cache_size = 0
  end
  binary_cache[key] = is_bin
  binary_cache_size = binary_cache_size + 1
  return is_bin
end

--- Open `path` detached in the system's default application (`xdg-open`).
---@param path string
---@return boolean
function NVFS.open_external(path)
  if type(path) ~= 'string' or path == '' then
    return false
  end
  local abs = vim.fn.fnamemodify(path, ':p')
  if vim.fn.executable 'xdg-open' == 1 then
    local ok = pcall(vim.system, { 'xdg-open', abs }, { detach = true })
    if ok then
      NVMessages.info('Opened externally: ' .. vim.fn.fnamemodify(abs, ':t'))
      return true
    end
  end
  local ok, cmd, err = pcall(vim.ui.open, abs)
  if ok and cmd ~= nil and not err then
    NVMessages.info('Opened externally: ' .. vim.fn.fnamemodify(abs, ':t'))
    return true
  end
  NVMessages.error('Could not open externally: ' .. vim.fn.fnamemodify(abs, ':t'))
  return false
end

--- Read the current git branch from `.git/HEAD` without spawning a process.
--- Handles regular repositories and linked worktrees/submodules (where `.git`
--- is a file pointing to `gitdir: ...`).
---@param dir? string
---@return boolean in_repo
---@return string|nil branch
function NVFS.git_branch(dir)
  local start = dir or vim.fn.getcwd()
  local dotgit = vim.fs.find('.git', { path = start, upward = true })[1]
  if not dotgit then
    return false, nil
  end
  local stat = vim.uv.fs_stat(dotgit)
  if not stat then
    return false, nil
  end
  local gitdir = dotgit
  if stat.type == 'file' then
    local fd = io.open(dotgit, 'r')
    local line = fd and fd:read '*l'
    if fd then
      fd:close()
    end
    local rel = line and line:match '^gitdir:%s*(.-)%s*$'
    if not rel or rel == '' then
      return false, nil
    end
    gitdir = rel:sub(1, 1) == '/' and rel or vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(dotgit), rel))
  end
  local fd = io.open(vim.fs.joinpath(gitdir, 'HEAD'), 'r')
  if not fd then
    return false, nil
  end
  local head = fd:read '*l'
  fd:close()
  if not head then
    return true, nil
  end
  local branch = head:match '^ref:%s*refs/heads/(.+)%s*$'
  return true, branch and vim.trim(branch) or nil
end
