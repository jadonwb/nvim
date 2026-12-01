local function is_wsl_drvfs()
  if vim.fn.has 'linux' == 0 or not (vim.uv.os_uname().release or ''):lower():find('microsoft', 1, true) then
    return false
  end
  local cwd = vim.fn.getcwd()
  local ok, lines = pcall(vim.fn.readfile, '/proc/mounts')
  if not ok then
    return false
  end
  for _, line in ipairs(lines) do
    local mountpoint, fstype = line:match '^%S+%s+(%S+)%s+(%S+)'
    if mountpoint and (fstype == '9p' or fstype == 'drvfs') and mountpoint ~= '/' then
      if cwd == mountpoint or vim.startswith(cwd, mountpoint .. '/') then
        return true
      end
    end
  end
  return false
end

local NVFff = {
  'dmtrKovalenko/fff.nvim',
  cond = function()
    return require('config.profile').wants 'picker'
  end,
  branch = 'main',
  build = function()
    require('fff.download').download_or_build_binary()
  end,
  event = 'VeryLazy',
  config = function(_, opts)
    require('fff').setup(opts)
    -- Start the background scan before the first search, except on slow WSL
    -- DrvFs/9p mounts where eager indexing saturates CPU and disk I/O.
    if not is_wsl_drvfs() then
      require('fff.core').ensure_initialized()
    end
  end,
  opts = {
    prompt_vim_mode = true,
    file_picker = {
      fuzzy_query_highlighting = true,
    },
    grep = {
      modes = { 'plain', 'regex', 'fuzzy' },
    },
    -- TODO?: not really relevant anymore with snacks as frontend?
    debug = {
      enabled = false,
      show_scores = true,
      show_file_info = { file_info = true, score_breakdown = false, timings = false, full_path = false },
    },
  },
}

return { NVFff }
