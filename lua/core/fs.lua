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

--- True when `path` is a non-text document, media, archive, or binary file
--- that should open externally instead of being loaded into a Neovim buffer.
---@param path string?
---@return boolean
function NVFS.is_external_file(path)
  if type(path) ~= 'string' or path == '' then
    return false
  end
  local ext = (path:match '%.([^./\\]+)$' or ''):lower()
  if ext ~= '' and EXTERNAL_EXTS[ext] then
    return true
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
  return head:find('\0', 1, true) ~= nil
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
