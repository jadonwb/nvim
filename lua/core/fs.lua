NVFS = {}

local format = vim.fn.fnamemodify

---@param options {capitalize: boolean}
---@return string
function NVFS.root(options)
  local opts = options or { capitalize = false }

  local cwd = vim.fn.getcwd()
  local root = format(cwd, ':t')

  if opts.capitalize then
    return root:upper()
  else
    return root
  end
end

---@param loc string
---@return string
function NVFS.relative_path(loc)
  return format(loc, ':.')
end

---@param loc string
---@return string
function NVFS.dirname(loc)
  return format(loc, ':h')
end

---@param loc string
---@return string
function NVFS.filename(loc)
  return format(loc, ':t')
end

---@param loc string
---@return string
function NVFS.filestem(loc)
  return format(loc, ':t:r')
end

---@param loc string
---@param fmt "absolute" | "relative" | "filename" | "filestem"
---@return string | nil
function NVFS.format(loc, fmt)
  if fmt == 'absolute' then
    return loc
  elseif fmt == 'relative' then
    return NVFS.relative_path(loc)
  elseif fmt == 'filename' then
    return NVFS.filename(loc)
  elseif fmt == 'filestem' then
    return NVFS.filestem(loc)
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

--- True when `path` is a non-text document, media, archive, or binary file
--- that should open externally instead of being loaded into a Neovim buffer.
---@param path string?
---@return boolean
function NVFS.is_external_file(path)
  if type(path) ~= 'string' or path == '' then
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
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= 'file' or st.size == 0 then
    return false
  end
  local fd = io.open(path, 'rb')
  if not fd then
    return false
  end
  local head = fd:read(4096) or ''
  fd:close()
  return looks_binary(head)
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
  local ok = pcall(vim.ui.open, abs)
  if ok then
    NVMessages.info('Opened externally: ' .. vim.fn.fnamemodify(abs, ':t'))
    return true
  end
  NVMessages.error('Could not open externally: ' .. vim.fn.fnamemodify(abs, ':t'))
  return false
end
