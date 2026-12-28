-- File & directory preview renderer + inset float over the editing area.
--
-- Shared by two surfaces:
--   1. The inset float over `content_win` (toggled with `P` in the Fyler tree).
--   2. The right-hand preview pane in the Miller column explorer (`features/miller.lua`).
--
-- Supports text/code (syntax-highlighted, binary-safe), directories (iconized
-- listing), PNG/JPEG/WebP/GIF/SVG/TIFF/BMP images via `vim.ui.img` (Kitty
-- graphics protocol, converting non-PNG formats asynchronously via `magick`),
-- PDF first-page previews via `pdftoppm`, and `.zip`/`.tar.*` archive listings.

NVPreview = {
  enabled = false,
  buf = nil,
  win = nil,
  backdrop = nil,
  backdrop_buf = nil,
  path = nil,
}

local MAX_LINES = 400
local PREVIEW_NS = vim.api.nvim_create_namespace 'nvpreview_extmarks'
local CACHE_DIR = vim.fn.stdpath 'cache' .. '/nvpreview'

local IMAGE_EXTS = {
  png = 'png',
  jpg = 'convert',
  jpeg = 'convert',
  webp = 'convert',
  gif = 'convert',
  svg = 'convert',
  bmp = 'convert',
  tif = 'convert',
  tiff = 'convert',
}

local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function format_bytes(n)
  if n < 1024 then
    return ('%d B'):format(n)
  elseif n < 1024 * 1024 then
    return ('%.1f KB'):format(n / 1024)
  end
  return ('%.1f MB'):format(n / (1024 * 1024))
end

-- ── images (per-window state) ──────────────────────────────────────────────

local images = {} ---@type table<integer, { id: integer, w: integer, h: integer }>
local generations = {} ---@type table<integer, integer>
local image_ok = nil ---@type boolean? terminal support, probed once

local function has_ui_img()
  return vim.ui ~= nil and type(vim.ui.img) == 'table'
end

---@return boolean
local function images_supported()
  if image_ok == nil then
    if not (has_ui_img() and type(vim.ui.img._supported) == 'function') then
      image_ok = false
    else
      local ok, supported = pcall(vim.ui.img._supported, { timeout = 300 })
      image_ok = ok and supported == true
    end
  end
  return image_ok
end

--- Pixel size from a PNG header (IHDR), or nil when `data` is not a PNG.
---@param data string
---@return integer?, integer?
local function png_size(data)
  if data:sub(1, 8) ~= '\137PNG\r\n\26\n' or #data < 24 then
    return nil
  end
  local function u32(i)
    local a, b, c, d = data:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

---@param win WinID?
function NVPreview.clear_image(win)
  if not win then
    return
  end
  local img = images[win]
  if img then
    if has_ui_img() and type(vim.ui.img.del) == 'function' then
      pcall(vim.ui.img.del, img.id)
    end
    images[win] = nil
  end
end

--- Place `images[win]` inside `win` below its caption line, preserving aspect.
---@param win WinID
---@param zindex? integer
local function place_image(win, zindex)
  local img = images[win]
  if not (img and valid(win)) then
    return
  end
  local cfg = vim.api.nvim_win_get_config(win)
  local row0, col0
  if cfg.relative == 'win' and cfg.win and valid(cfg.win) then
    local base = vim.api.nvim_win_get_position(cfg.win)
    row0 = base[1] + (type(cfg.row) == 'number' and cfg.row or 0)
    col0 = base[2] + (type(cfg.col) == 'number' and cfg.col or 0)
  elseif cfg.relative == 'editor' then
    row0 = type(cfg.row) == 'number' and cfg.row or 0
    col0 = type(cfg.col) == 'number' and cfg.col or 0
  else
    local pos = vim.api.nvim_win_get_position(win)
    row0, col0 = pos[1], pos[2]
  end
  local border_off = (cfg.border and cfg.border ~= 'none' and cfg.border ~= '') and 1 or 0
  local W = vim.api.nvim_win_get_width(win)
  local H = math.max(1, vim.api.nvim_win_get_height(win) - 1)
  local ratio = (img.w / img.h) * 2
  local w, h = W, math.floor(W / ratio)
  if h > H then
    w, h = math.floor(H * ratio), H
  end
  w, h = math.max(1, w), math.max(1, h)
  if not (has_ui_img() and type(vim.ui.img.set) == 'function') then
    return
  end
  pcall(vim.ui.img.set, img.id, {
    row = row0 + border_off + 2,
    col = col0 + border_off + 1 + math.floor((W - w) / 2),
    width = w,
    height = h,
    zindex = zindex or ((cfg.zindex or 50) + 10),
  })
end

---@param win WinID
---@param data string
---@param zindex? integer
---@return boolean
local function show_image_in(win, data, zindex)
  local pw, ph = png_size(data)
  if not (pw and images_supported() and has_ui_img() and type(vim.ui.img.set) == 'function') then
    return false
  end
  NVPreview.clear_image(win)
  local ok, id = pcall(vim.ui.img.set, data, { row = 1, col = 1, width = 1, height = 1, zindex = zindex or 60 })
  if not ok then
    return false
  end
  images[win] = { id = id, w = pw, h = ph }
  place_image(win, zindex)
  return true
end

-- ── buffer writing helpers ─────────────────────────────────────────────────

local function clear_render_markdown(buf)
  if not package.loaded['render-markdown.core.manager'] then
    return
  end
  pcall(function()
    local mgr = require 'render-markdown.core.manager'
    if mgr.attached(buf) then
      mgr.set_buf(buf, false)
    end
    local ui = require 'render-markdown.core.ui'
    vim.api.nvim_buf_clear_namespace(buf, ui.ns, 0, -1)
  end)
end

local function render_markdown(buf, win)
  local ok = pcall(require, 'render-markdown')
  if not ok then
    return
  end
  pcall(function()
    -- Preview buffers are read-only; disable interactive table navigation so
    -- scrolling the preview pane never enters modal table mode or steals focus.
    local rm_state = require 'render-markdown.state'
    local cfg = rm_state.get(buf, { pipe_table = { interactive = false } })
    if cfg and cfg.pipe_table and cfg.pipe_table.interactive then
      cfg.pipe_table = vim.tbl_extend('force', {}, cfg.pipe_table, { interactive = false })
    end
    local mgr = require 'render-markdown.core.manager'
    if not mgr.attached(buf) then
      mgr.attach(buf)
    else
      cfg.enabled = true
      if valid(win) then
        require('render-markdown.core.ui').update(buf, win, 'Preview', true)
      end
    end
  end)
end

local function set_buf_lines(buf, win, lines, ft, highlights)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- Guarantee no item contains embedded newlines (e.g. from NUL bytes in binary files).
  local clean = {}
  for i, l in ipairs(lines) do
    clean[i] = type(l) == 'string' and l:gsub('[\r\n]', ' ') or ''
  end
  -- Detach/clear render-markdown and treesitter before replacing lines so
  -- switching from a markdown file to another file leaves no stale extmarks.
  clear_render_markdown(buf)
  pcall(vim.treesitter.stop, buf)
  vim.api.nvim_buf_clear_namespace(buf, PREVIEW_NS, 0, -1)
  vim.bo[buf].undolevels = -1
  vim.bo[buf].filetype = ''
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, clean)
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = ft or 'text'
  if valid(win) then
    vim.wo[win].spell = false
    vim.wo[win].conceallevel = 2
    vim.wo[win].concealcursor = 'nvic'
    vim.api.nvim_win_call(win, function()
      pcall(vim.fn.winrestview, { topline = 1, lnum = 1, col = 0, leftcol = 0 })
    end)
  end
  if highlights then
    for _, h in ipairs(highlights) do
      pcall(vim.api.nvim_buf_set_extmark, buf, PREVIEW_NS, h[1], h[2], { end_col = h[3], hl_group = h[4] })
    end
  end
end

--- Clear a preview buffer cleanly (images, markdown extmarks, treesitter, scroll).
function NVPreview.clear_buffer(buf, win, lines)
  if win then
    generations[win] = (generations[win] or 0) + 1
    NVPreview.clear_image(win)
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then
    set_buf_lines(buf, win, lines or { '' }, 'text')
  end
end

local function cache_key(path, st)
  local sec = st and st.mtime and st.mtime.sec or 0
  local nsec = st and st.mtime and st.mtime.nsec or 0
  local size = st and st.size or 0
  return vim.fn.sha256(('%s:%d.%d:%d'):format(path, sec, nsec, size)):sub(1, 20)
end

local MAX_IMAGE_BYTES = 25 * 1024 * 1024 -- 25 MiB guard against freezing on giant PNGs

local function read_file_bytes(path, max_bytes)
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= 'file' then
    return nil
  end
  if max_bytes and st.size and st.size > max_bytes then
    return nil, 'too_large'
  end
  local fd = io.open(path, 'rb')
  if not fd then
    return nil
  end
  local data = fd:read '*a'
  fd:close()
  return data
end

-- ── directory preview ──────────────────────────────────────────────────────

local function format_short_size(n, is_dir)
  if is_dir or not n then
    return '-'
  elseif n < 1024 then
    return tostring(n)
  elseif n < 1024 * 1024 then
    return ('%dk'):format(math.floor(n / 1024 + 0.5))
  elseif n < 1024 * 1024 * 1024 then
    return ('%.1fM'):format(n / (1024 * 1024))
  end
  return ('%.1fG'):format(n / (1024 * 1024 * 1024))
end

local function format_perms_cells(mode, ftype)
  local bit = require 'bit'
  local perms = bit.band(mode or 0, 0x1ff)
  local chars = {}
  local hls = {}
  if ftype == 'directory' then
    chars[1], hls[1] = 'd', 'NvBlue'
  elseif ftype == 'link' then
    chars[1], hls[1] = 'l', 'NvCyan'
  else
    chars[1], hls[1] = '.', 'NvMuted'
  end
  local spec = {
    { 0x100, 'r', 'NvYellow' },
    { 0x080, 'w', 'NvRed' },
    { 0x040, 'x', 'NvGreen' },
    { 0x020, 'r', 'NvYellow' },
    { 0x010, 'w', 'NvRed' },
    { 0x008, 'x', 'NvGreen' },
    { 0x004, 'r', 'NvYellow' },
    { 0x002, 'w', 'NvRed' },
    { 0x001, 'x', 'NvGreen' },
  }
  for i, b in ipairs(spec) do
    if bit.band(perms, b[1]) ~= 0 then
      chars[i + 1], hls[i + 1] = b[2], b[3]
    else
      chars[i + 1], hls[i + 1] = '-', 'NvMuted'
    end
  end
  return table.concat(chars), hls
end

local function render_directory(buf, win, path, detailed)
  local entries = {}
  local iter = vim.fs.dir(path)
  if not iter then
    set_buf_lines(buf, win, { '  (unreadable directory)' }, 'nvpreview_dir')
    return
  end
  for name, ftype in iter do
    local full = path .. '/' .. name
    local st = detailed and vim.uv.fs_lstat(full) or nil
    local is_link = (st and st.type == 'link') or ftype == 'link'
    local link_target, link_broken, link_is_dir
    if is_link then
      link_target = vim.uv.fs_readlink(full)
      local tgt_st = vim.uv.fs_stat(full)
      link_broken = tgt_st == nil
      link_is_dir = tgt_st ~= nil and tgt_st.type == 'directory'
    end
    entries[#entries + 1] = {
      name = name,
      is_dir = ftype == 'directory' or link_is_dir == true,
      ftype = st and st.type or ftype,
      is_link = is_link,
      link_target = link_target,
      link_broken = link_broken,
      size = st and st.size or nil,
      mode = st and st.mode or 0,
      mtime = st and st.mtime and st.mtime.sec or 0,
    }
  end
  table.sort(entries, function(a, b)
    if a.is_dir ~= b.is_dir then
      return a.is_dir
    end
    return a.name:lower() < b.name:lower()
  end)

  if #entries == 0 then
    set_buf_lines(buf, win, { '  (empty directory)' }, 'nvpreview_dir')
    return
  end

  local ok_icons, mini_icons = pcall(require, 'mini.icons')
  local lines, hls = {}, {}
  local limit = math.min(#entries, MAX_LINES)

  if detailed then
    local header = ' Permissions   Size  Date Modified  Name'
    lines[1] = header
    hls[#hls + 1] = { 0, 1, 12, 'Underlined' }
    hls[#hls + 1] = { 0, 15, 19, 'Underlined' }
    hls[#hls + 1] = { 0, 21, 34, 'Underlined' }
    hls[#hls + 1] = { 0, 36, 40, 'Underlined' }
  end

  for i = 1, limit do
    local e = entries[i]
    local icon, hl = e.is_dir and '󰉋' or '󰈔', e.is_dir and 'Directory' or 'Normal'
    if ok_icons then
      local ic, ihl = mini_icons.get(e.is_dir and 'directory' or 'file', e.name)
      if ic then
        icon, hl = ic, ihl or hl
      end
    end
    local suffix = (e.is_dir and not e.is_link) and '/' or ''
    local link_suffix = ''
    if e.is_link and e.link_target then
      link_suffix = ' → ' .. vim.fn.fnamemodify(e.link_target, ':~')
    end
    if detailed then
      local perm_str, perm_hls = format_perms_cells(e.mode, e.ftype)
      local size_str = ('%6s'):format(format_short_size(e.size, e.is_dir and not e.is_link))
      local date_str = e.mtime > 0 and os.date('%d %b %H:%M', e.mtime) or '            '
      local prefix = (' %s %s  %s   '):format(perm_str, size_str, date_str)
      local name_part = e.name .. suffix
      local line = ('%s%s  %s%s'):format(prefix, icon, name_part, link_suffix)
      lines[#lines + 1] = line
      local row = #lines - 1
      for p = 1, #perm_hls do
        hls[#hls + 1] = { row, p, p + 1, perm_hls[p] }
      end
      hls[#hls + 1] = { row, 12, 18, (e.is_dir and not e.is_link) and 'NvMuted' or 'NvGreen' }
      hls[#hls + 1] = { row, 20, 20 + #date_str, 'NvBlue' }
      local icon_start = #prefix
      hls[#hls + 1] = { row, icon_start, icon_start + #icon + 1, hl }
      local name_start = icon_start + #icon + 2
      local name_end = name_start + #name_part
      if e.is_link then
        hls[#hls + 1] = { row, name_start, name_end, e.link_broken and 'NvRed' or 'NvCyan' }
        if link_suffix ~= '' then
          hls[#hls + 1] = { row, name_end, #line, e.link_broken and 'NvRed' or 'NvMuted' }
        end
      elseif e.is_dir then
        hls[#hls + 1] = { row, name_start, name_end, 'CanolaDir' }
      end
    else
      local name_part = e.name .. suffix
      local line = (' %s  %s%s'):format(icon, name_part, link_suffix)
      lines[#lines + 1] = line
      local row = #lines - 1
      -- Include 1 trailing space in the icon hl so Nerd Font PUA glyphs expand to 2 cells.
      hls[#hls + 1] = { row, 1, 1 + #icon + 1, hl }
      local name_start = 3 + #icon
      local name_end = name_start + #name_part
      if e.is_link then
        hls[#hls + 1] = { row, name_start, name_end, e.link_broken and 'NvRed' or 'NvCyan' }
        if link_suffix ~= '' then
          hls[#hls + 1] = { row, name_end, #line, e.link_broken and 'NvRed' or 'NvMuted' }
        end
      elseif e.is_dir then
        hls[#hls + 1] = { row, name_start, name_end, 'CanolaDir' }
      end
    end
  end
  if #entries > limit then
    lines[#lines + 1] = ('  … (%d more entries)'):format(#entries - limit)
  end
  set_buf_lines(buf, win, lines, 'nvpreview_dir', hls)
end

-- ── archive preview ────────────────────────────────────────────────────────

local function archive_cmd(path)
  local lower = path:lower()
  if lower:match '%.zip$' and vim.fn.executable 'unzip' == 1 then
    return { 'unzip', '-l', path }
  elseif (lower:match '%.tar$' or lower:match '%.tar%.%w+$' or lower:match '%.tgz$') and vim.fn.executable 'tar' == 1 then
    return { 'tar', '-tf', path }
  end
  return nil
end

-- ── shared renderer ────────────────────────────────────────────────────────

--- Render `path` (file or directory) into `buf`/`win`.
---@param buf BufID
---@param win WinID
---@param path string
---@param opts? { zindex?: integer }
function NVPreview.render_into(buf, win, path, opts)
  if not (vim.api.nvim_buf_is_valid(buf) and valid(win)) then
    return false
  end
  generations[win] = (generations[win] or 0) + 1
  local gen = generations[win]
  NVPreview.clear_image(win)

  local lst = vim.uv.fs_lstat(path)
  local st = vim.uv.fs_stat(path)
  if not st then
    if lst and lst.type == 'link' then
      local target = vim.uv.fs_readlink(path) or '?'
      set_buf_lines(buf, win, {
        '  Broken symlink',
        '',
        '  → ' .. target,
      }, 'text')
      return true
    end
    set_buf_lines(buf, win, { '  (not found)' }, 'text')
    return false
  end

  if st.type == 'directory' then
    render_directory(buf, win, path, opts and opts.detailed)
    return true
  end

  if st.type ~= 'file' then
    set_buf_lines(buf, win, {
      ('  Special file (%s)'):format(st.type),
      '',
      '  ' .. vim.fn.fnamemodify(path, ':~:.'),
    }, 'text')
    return true
  end

  local ext = (path:match '%.([^./]+)$' or ''):lower()
  local zindex = opts and opts.zindex

  -- 1. Direct PNG image
  if IMAGE_EXTS[ext] == 'png' then
    local data, reason = read_file_bytes(path, MAX_IMAGE_BYTES)
    if reason == 'too_large' then
      set_buf_lines(buf, win, { ('  PNG · %s (too large to preview inline)'):format(format_bytes(st.size)) }, 'nvpreview_image')
      return true
    end
    if data then
      local shown = show_image_in(win, data, zindex)
      local pw, ph = png_size(data)
      local lines = { pw and ('  %d × %d px · %s'):format(pw, ph, format_bytes(#data)) or '  not a PNG file' }
      if not shown and pw then
        lines[#lines + 1] = ''
        lines[#lines + 1] = '  Images need a terminal with the Kitty graphics protocol.'
      end
      set_buf_lines(buf, win, lines, 'nvpreview_image')
      return true
    end
  end

  -- 2. Convertible images (JPEG/WebP/GIF/SVG/BMP/TIFF) & PDFs → cached PNG
  local is_pdf = ext == 'pdf' and vim.fn.executable 'pdftoppm' == 1
  local is_conv_img = IMAGE_EXTS[ext] == 'convert' and vim.fn.executable 'magick' == 1
  if (is_pdf or is_conv_img) and images_supported() then
    vim.fn.mkdir(CACHE_DIR, 'p')
    local key = cache_key(path, st)
    local cached_png = CACHE_DIR .. '/' .. key .. '.png'
    local function display_cached()
      if generations[win] ~= gen or not (valid(win) and vim.api.nvim_buf_is_valid(buf)) then
        return
      end
      local data = read_file_bytes(cached_png, MAX_IMAGE_BYTES)
      if not data then
        set_buf_lines(buf, win, { ('  %s · %s'):format(ext:upper(), format_bytes(st.size)) }, 'nvpreview_image')
        return
      end
      local shown = show_image_in(win, data, zindex)
      local pw, ph = png_size(data)
      local label = is_pdf and 'PDF page 1' or ext:upper()
      local lines = { pw and ('  %s · %d × %d px · %s'):format(label, pw, ph, format_bytes(st.size)) or ('  ' .. label) }
      if not shown then
        lines[#lines + 1] = '  (image rendering unavailable)'
      end
      set_buf_lines(buf, win, lines, 'nvpreview_image')
    end

    if vim.uv.fs_stat(cached_png) then
      display_cached()
      return true
    end

    set_buf_lines(buf, win, { ('  Rendering %s preview…'):format(ext:upper()) }, 'nvpreview_image')
    local cmd = is_pdf
        and { 'pdftoppm', '-png', '-singlefile', '-f', '1', '-l', '1', '-scale-to', '1200', path, CACHE_DIR .. '/' .. key }
      or { 'magick', path .. '[0]', '-auto-orient', '-thumbnail', '1200x1200>', 'png:' .. cached_png }
    vim.system(cmd, { text = true, timeout = 8000 }, vim.schedule_wrap(function()
      display_cached()
    end))
    return true
  end

  -- 3. Archives (.zip, .tar.*)
  local acmd = archive_cmd(path)
  if acmd then
    set_buf_lines(buf, win, { ('  Reading archive (%s)…'):format(format_bytes(st.size)) }, 'nvpreview_dir')
    vim.system(acmd, { text = true, timeout = 5000 }, vim.schedule_wrap(function(res)
      if generations[win] ~= gen or not (valid(win) and vim.api.nvim_buf_is_valid(buf)) then
        return
      end
      if res.code ~= 0 then
        local msg = vim.trim((res.stderr or ''):gsub('%s+', ' '))
        set_buf_lines(buf, win, { '  (archive unreadable)', msg ~= '' and ('  ' .. msg) or '' }, 'text')
        return
      end
      local out = vim.split(res.stdout or '', '\n', { plain = true })
      if #out > MAX_LINES then
        local trimmed = { unpack(out, 1, MAX_LINES) }
        trimmed[#trimmed + 1] = ('  … (%d more lines)'):format(#out - MAX_LINES)
        out = trimmed
      end
      set_buf_lines(buf, win, #out > 0 and out or { '  (empty archive)' }, 'text')
    end))
    return true
  end

  -- 4. Binary / non-text check (catches PDFs/office docs/media even when image rendering is unavailable)
  if NVFS and NVFS.is_external_file and NVFS.is_external_file(path) then
    local label = ext ~= '' and (ext:upper() .. ' file') or 'Binary file'
    set_buf_lines(buf, win, {
      ('  %s · %s'):format(label, format_bytes(st.size)),
      '',
      '  ' .. vim.fn.fnamemodify(path, ':~:.'),
      '',
      '  Press <CR> to open externally.',
    }, 'text')
    return true
  end

  -- 5. Text / code (bounded byte read so giant single-line/minified files never hang Neovim)
  local fd = io.open(path, 'rb')
  if not fd then
    set_buf_lines(buf, win, { '  (unreadable file — press gS to edit with sudo)' }, 'text')
    return false
  end
  local chunk = fd:read(512 * 1024) or ''
  local more_bytes = fd:read(1) ~= nil
  fd:close()
  local lines = vim.split(chunk, '\n', { plain = true })
  local truncated = more_bytes or #lines > MAX_LINES
  if #lines > MAX_LINES then
    lines = { unpack(lines, 1, MAX_LINES) }
  end
  for i, l in ipairs(lines) do
    if #l > 2000 then
      lines[i] = l:sub(1, 2000) .. ' …'
    end
  end
  if truncated then
    lines[#lines + 1] = ('… truncated (%s)'):format(format_bytes(st.size))
  end
  local ft = vim.filetype.match { filename = path, contents = lines } or 'text'
  set_buf_lines(buf, win, lines, ft)
  if st.size <= 512 * 1024 then
    pcall(vim.treesitter.start, buf)
  end
  if ft == 'markdown' then
    render_markdown(buf, win)
  end
  return true
end

-- ── inset float over content_win (used by left tree sidebar) ───────────────

---@return boolean
function NVPreview.is_open()
  return valid(NVPreview.win)
end

function NVPreview.hide()
  if NVPreview.win then
    NVPreview.clear_image(NVPreview.win)
  end
  if valid(NVPreview.win) then
    pcall(vim.api.nvim_win_close, NVPreview.win, true)
  end
  if valid(NVPreview.backdrop) then
    pcall(vim.api.nvim_win_close, NVPreview.backdrop, true)
  end
  NVPreview.win = nil
  NVPreview.buf = nil
  NVPreview.backdrop = nil
  NVPreview.backdrop_buf = nil
  NVPreview.path = nil
end

---@param target WinID
local function geometry(target)
  local w = vim.api.nvim_win_get_width(target)
  local h = vim.api.nvim_win_get_height(target)
  local pad_x = math.min(4, math.max(1, math.floor(w * 0.04)))
  local pad_y = math.min(2, math.max(1, math.floor(h * 0.04)))
  return {
    row = pad_y,
    col = pad_x,
    width = math.max(20, w - pad_x * 2 - 2),
    height = math.max(8, h - pad_y * 2 - 2),
  }
end

---@param target WinID
local function draw(target)
  local geo = geometry(target)

  if not valid(NVPreview.win) then
    local dim = vim.api.nvim_create_buf(false, true)
    vim.bo[dim].bufhidden = 'wipe'
    NVPreview.backdrop_buf = dim
    NVPreview.backdrop = vim.api.nvim_open_win(dim, false, {
      relative = 'win',
      win = target,
      row = 0,
      col = 0,
      width = vim.api.nvim_win_get_width(target),
      height = vim.api.nvim_win_get_height(target),
      focusable = false,
      style = 'minimal',
      border = 'none',
      zindex = 40,
    })
    vim.wo[NVPreview.backdrop].winblend = NVUi and NVUi.BACKDROP_BLEND or 70
    vim.wo[NVPreview.backdrop].winhighlight = 'Normal:NvBackdrop'

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false
    NVPreview.buf = buf

    vim.keymap.set('n', 'q', NVPreview.hide, { buffer = buf, nowait = true })
    vim.keymap.set('n', '<Esc>', NVPreview.hide, { buffer = buf, nowait = true })

    NVPreview.win = vim.api.nvim_open_win(buf, false, {
      relative = 'win',
      win = target,
      row = geo.row,
      col = geo.col,
      width = geo.width,
      height = geo.height,
      style = 'minimal',
      border = 'solid',
      focusable = false,
      zindex = 41,
      title = { { ' preview ', 'NvPopupTitle' } },
      title_pos = 'center',
    })
    vim.wo[NVPreview.win].winhighlight = 'Normal:NvRaised,NormalNC:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle'
    vim.wo[NVPreview.win].wrap = false
  else
    vim.api.nvim_win_set_config(NVPreview.win, {
      relative = 'win',
      win = target,
      row = geo.row,
      col = geo.col,
      width = geo.width,
      height = geo.height,
    })
    if valid(NVPreview.backdrop) then
      vim.api.nvim_win_set_config(NVPreview.backdrop, {
        relative = 'win',
        win = target,
        row = 0,
        col = 0,
        width = vim.api.nvim_win_get_width(target),
        height = vim.api.nvim_win_get_height(target),
      })
    end
  end
end

--- Show `path` in the inset preview float. No-op while preview is disabled.
---@param path string
---@return boolean
function NVPreview.show(path)
  if not NVPreview.enabled or type(path) ~= 'string' or path == '' then
    return false
  end
  if not vim.uv.fs_stat(path) then
    NVPreview.hide()
    return false
  end

  local target = NVSlots and NVSlots.content_win and NVSlots.content_win() or vim.api.nvim_get_current_win()
  if not valid(target) then
    return false
  end

  draw(target)
  NVPreview.render_into(NVPreview.buf, NVPreview.win, path, { zindex = 60, detailed = true })
  NVPreview.path = path

  pcall(vim.api.nvim_win_set_config, NVPreview.win, {
    relative = 'win',
    win = target,
    title = { { (' %s '):format(vim.fn.fnamemodify(path, ':~:.')), 'NvPopupTitle' } },
    title_pos = 'center',
  })
  return true
end

--- Preview the entry under the explorer cursor, if preview is on.
function NVPreview.from_cursor()
  if not NVPreview.enabled then
    return
  end
  local providers = require 'features.layout.providers'
  if type(providers.explorer_entry) ~= 'function' then
    NVPreview.hide()
    return
  end
  local entry, dir = providers.explorer_entry()
  if not entry then
    NVPreview.hide()
    return
  end
  local path = entry.name
  if path:sub(1, 1) ~= '/' and dir then
    path = vim.fs.joinpath(dir, entry.name)
  end
  NVPreview.show(path)
end

--- Toggle preview mode. Turning it off closes the float.
---@return boolean enabled
function NVPreview.toggle()
  NVPreview.enabled = not NVPreview.enabled
  if NVPreview.enabled then
    NVPreview.from_cursor()
  else
    NVPreview.hide()
  end
  NVMessages.debug(NVPreview.enabled and 'Preview on' or 'Preview off')
  return NVPreview.enabled
end

function NVPreview.setup()
  local group = vim.api.nvim_create_augroup('NV preview', { clear = true })
  vim.api.nvim_create_autocmd({ 'VimResized', 'WinResized' }, {
    group = group,
    callback = function()
      if NVPreview.is_open() then
        local target = NVSlots and NVSlots.content_win and NVSlots.content_win()
        if target then
          draw(target)
          place_image(NVPreview.win, 60)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      if NVPreview.win and ev.win == NVPreview.win then
        NVPreview.hide()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TabLeave', 'BufLeave' }, {
    group = group,
    callback = function()
      vim.schedule(function()
        local target = NVSlots and NVSlots.content_win and NVSlots.content_win()
        if not target then
          NVPreview.hide()
        end
      end)
    end,
  })
end

return NVPreview
