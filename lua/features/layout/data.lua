-- Data behind the IDE panels.
--
-- Panels never shell out while drawing. Git state is refreshed asynchronously
-- on events and cached here; LSP and agent state are read from Neovim/the
-- bridge directly. A change fires `User NVPanelData { provider = … }`, which
-- re-renders only the panel showing that provider.

local M = {
  git = { files = {}, branch = nil, ahead = 0, behind = 0, ready = false },
  spinner = { frame = 1, timer = nil },
}

M.SPINNER = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

local function emit(provider)
  vim.api.nvim_exec_autocmds('User', { pattern = 'NVPanelData', data = { provider = provider }, modeline = false })
end
M.emit = emit

--- Coalesce bursts of events into one call after `ms`.
local function debounce(ms, fn)
  local timer = assert(vim.uv.new_timer())
  return function()
    timer:stop()
    timer:start(ms, 0, vim.schedule_wrap(fn))
  end
end

-- ── git ────────────────────────────────────────────────────────────────────

--- Parse `git diff -z --numstat` output into `into[path]`.
--- With `-z`, normal entries are `<add>\t<del>\t<path>\0`, and renames are
--- `<add>\t<del>\t\0<old>\0<new>\0`.
local function parse_numstat_z(out, into, staged)
  if not out or out == '' then
    return
  end
  local fields = vim.split(out, '\0', { plain = true })
  local i = 1
  local key = staged and 'staged_stat' or 'stat'
  while i <= #fields do
    local f = fields[i]
    if f ~= '' then
      local add, del, path = f:match '^(%S+)\t(%S+)\t(.*)$'
      if add then
        if path == '' then
          -- Rename format: next two NUL fields are old, new.
          path = fields[i + 2]
          i = i + 2
        end
        if path and path ~= '' then
          local entry = into[path] or {}
          entry[key] = { add = tonumber(add) or 0, del = tonumber(del) or 0 }
          into[path] = entry
        end
      end
    end
    i = i + 1
  end
end

--- Run commands at once and wait for all of them (inside a vim.async task).
--- Returns each one's vim.system result under its key, back on the main loop.
---@param cmds table<string, string[]>
---@param opts? vim.SystemOpts
---@return table<string, vim.SystemCompleted>
local function system_all(cmds, opts)
  local tasks = {}
  for key, cmd in pairs(cmds) do
    tasks[key] = vim.async.run(function()
      return vim.async.await(3, vim.system, cmd, opts)
    end)
  end
  local results = {}
  for key, task in pairs(tasks) do
    results[key] = vim.async.await(task)
  end
  vim.async.await(1, vim.schedule)
  return results
end

-- ── worktree watchers ──────────────────────────────────────────────────────
--
-- git reports nothing by itself: a file created or edited outside Neovim (an
-- agent, another terminal) leaves the panel stale until an unrelated event
-- fires. Watch the directories git reports on, plus the git directory and its
-- refs, and refresh when any of them changes. libuv watches one directory at a
-- time, so newly created subdirectories are also added live from fs events.

--- Read-only git calls. `GIT_OPTIONAL_LOCKS=0` keeps status from refreshing
--- the index (a write the watcher below would see as a change).
---@param cwd string
---@return vim.SystemOpts
local function git_opts(cwd)
  return {
    cwd = cwd,
    text = true,
    timeout = 8000,
    env = vim.tbl_extend('force', vim.fn.environ(), { GIT_OPTIONAL_LOCKS = '0' }),
  }
end

local WATCH_LIMIT = 2048
local watchers = {} ---@type table<string, uv.uv_fs_event_t>
local watch_count = 0
local watch_overflow = false
local watch_root ---@type string|nil
local watch_gen = 0
local watch_event = debounce(80, function()
  M.refresh_git()
end)

local function norm_watch_path(path)
  if not path or path == '' then
    return nil
  end
  local p = vim.fs.normalize(path)
  if #p > 1 then
    p = p:gsub('/+$', '')
  end
  return p
end

---@param path string
local function unwatch(path)
  local key = norm_watch_path(path)
  if not key then
    return
  end
  local handle = watchers[key]
  if not handle then
    return
  end
  watchers[key] = nil
  watch_count = watch_count - 1
  pcall(handle.stop, handle)
  pcall(handle.close, handle)
end

local function unwatch_all()
  for path in pairs(watchers) do
    unwatch(path)
  end
  watch_root = nil
  watch_overflow = false
end

local watch_tree

---@param path string
local function watch(path)
  local key = norm_watch_path(path)
  if not key or watchers[key] or not watch_event then
    return
  end
  if watch_count >= WATCH_LIMIT then
    watch_overflow = true
    return
  end
  local handle = vim.uv.new_fs_event()
  if not handle then
    watch_overflow = true
    return
  end
  local ok = pcall(handle.start, handle, key, {}, function(err, filename)
    -- A watched file/dir can be removed or replaced.
    if err then
      vim.schedule(function()
        unwatch(key)
        watch_event()
      end)
      return
    end
    vim.schedule(function()
      -- If a new subdirectory appeared (e.g. `mkdir foo`), start watching it
      -- immediately so files later created inside it also fire live updates.
      if type(filename) == 'string' and filename ~= '' and filename ~= '.git' then
        local child = vim.fs.joinpath(key, filename)
        local st = vim.uv.fs_lstat(child)
        if st and st.type == 'directory' then
          watch_tree(child)
        end
      end
      watch_event()
    end)
  end)
  if ok then
    watchers[key] = handle
    watch_count = watch_count + 1
  else
    watch_overflow = true
    pcall(handle.close, handle)
  end
end

--- Watch every directory under `path`, up to the limit.
---@param path string
watch_tree = function(path)
  local stack = { path }
  while #stack > 0 and watch_count < WATCH_LIMIT do
    local dir = table.remove(stack)
    watch(dir)
    local handle = vim.uv.fs_scandir(dir)
    if handle then
      while true do
        local name, kind = vim.uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if name ~= '.git' then
          local child = vim.fs.joinpath(dir, name)
          if kind == 'directory' or (kind == nil and vim.fn.isdirectory(child) == 1) then
            stack[#stack + 1] = child
          end
        end
      end
    end
  end
  if #stack > 0 then
    watch_overflow = true
  end
end

local function prune_dead_watchers()
  for path in pairs(watchers) do
    if not vim.uv.fs_stat(path) then
      unwatch(path)
    end
  end
end

--- Watch the working tree and the git directory. Cheap to call again.
function M.watch_git()
  watch_gen = watch_gen + 1
  local gen = watch_gen
  local cwd = vim.fn.getcwd()
  local task = vim.async.run(function()
    local top = vim.async.await(3, vim.system, {
      'git', 'rev-parse', '--show-toplevel', '--absolute-git-dir', '--git-common-dir',
    }, git_opts(cwd))
    vim.async.await(1, vim.schedule)
    if gen ~= watch_gen then
      return
    end
    local lines = vim.split(vim.trim((top and top.stdout) or ''), '\n', { plain = true })
    local root = lines[1] and norm_watch_path(lines[1]) or nil
    local gitdir = lines[2] and norm_watch_path(lines[2]) or nil
    local commondir = lines[3] and norm_watch_path(vim.fs.abspath(lines[3])) or nil
    if not top or top.code ~= 0 or not root or root == '' then
      unwatch_all()
      return
    end
    if root ~= watch_root then
      unwatch_all()
      watch_root = root
    else
      prune_dead_watchers()
    end
    watch(root)
    -- Index, HEAD and refs are replaced by rename; watch gitdir, common dir
    -- (for linked worktrees), and nested refs trees (e.g. refs/heads/feat/*).
    for _, gdir in ipairs { gitdir, commondir } do
      if gdir and gdir ~= '' then
        watch(gdir)
        local refs = vim.fs.joinpath(gdir, 'refs')
        if vim.uv.fs_stat(refs) then
          watch_tree(refs)
        end
      end
    end
    local r = system_all({
      tracked = { 'git', 'ls-files', '-z' },
      others = { 'git', 'ls-files', '-z', '--others', '--exclude-standard' },
    }, git_opts(root))
    if gen ~= watch_gen then
      return
    end
    for _, result in ipairs { r.tracked, r.others } do
      for file in ((result and result.stdout) or ''):gmatch '[^%z]+' do
        local dir = vim.fs.dirname(file)
        watch(dir == '.' and root or vim.fs.joinpath(root, dir))
      end
    end
  end)
  if task and task.on_complete then
    task:on_complete(function() end)
  end
end

local running = false
local queued = false

local function parse_branch_header(head)
  local branch = head:match '^No commits yet on (.+)$'
  if branch then
    return branch, nil, 0, 0
  end
  branch = head:match '^(.-)%.%.%.' or head:match '^(%S+)'
  local upstream = head:match '%.%.%.(%S+)'
  local ahead = tonumber(head:match 'ahead (%d+)') or 0
  local behind = tonumber(head:match 'behind (%d+)') or 0
  return branch, upstream, ahead, behind
end

function M.refresh_git()
  -- An event that lands while git is running is not dropped: run once more
  -- with the state it produced, so the panel ends on the latest status.
  if running then
    queued = true
    return
  end
  running = true
  local cwd = vim.fn.getcwd()
  local task = vim.async.run(function()
    local top = vim.async.await(3, vim.system, { 'git', 'rev-parse', '--show-toplevel' }, git_opts(cwd))
    vim.async.await(1, vim.schedule)
    if not top or top.code ~= 0 then
      M.git = { files = {}, ready = true, repo = false, root = nil }
      emit 'changes'
      return
    end
    local root = norm_watch_path(vim.trim(top.stdout or '')) or cwd
    local results = system_all({
      status = { 'git', 'status', '--porcelain=v1', '-b', '-z', '--untracked-files=normal' },
      unstaged = { 'git', 'diff', '-z', '--numstat' },
      staged = { 'git', 'diff', '-z', '--cached', '--numstat' },
    }, git_opts(root))

    local status = results.status
    if not status or status.code ~= 0 then
      M.git = { files = {}, ready = true, repo = false, root = nil }
      emit 'changes'
      return
    end

    local stats = {}
    parse_numstat_z(results.unstaged and results.unstaged.stdout, stats, false)
    parse_numstat_z(results.staged and results.staged.stdout, stats, true)

    local git = { files = {}, ready = true, repo = true, root = root, ahead = 0, behind = 0 }
    local entries = vim.split(status.stdout or '', '\0', { plain = true })
    local i = 1
    while i <= #entries do
      local rec = entries[i]
      if rec ~= '' then
        if rec:sub(1, 2) == '##' then
          git.branch, git.upstream, git.ahead, git.behind = parse_branch_header(rec:sub(4))
        elseif #rec >= 4 then
          local x, y, path = rec:sub(1, 1), rec:sub(2, 2), rec:sub(4)
          local oldpath
          if x == 'R' or x == 'C' or y == 'R' or y == 'C' then
            -- With porcelain `-z`, the next NUL record is the original path.
            oldpath = entries[i + 1]
            i = i + 1
          end
          local stat = stats[path] or {}
          local conflict = x == 'U' or y == 'U' or (x == 'A' and y == 'A') or (x == 'D' and y == 'D')
          git.files[#git.files + 1] = {
            path = path,
            oldpath = oldpath,
            x = x,
            y = y,
            staged = not conflict and x ~= ' ' and x ~= '?',
            unstaged = conflict or y ~= ' ' or x == '?',
            untracked = x == '?',
            conflict = conflict,
            is_dir = path:sub(-1) == '/',
            stat = stat.stat,
            staged_stat = stat.staged_stat,
          }
        end
      end
      i = i + 1
    end
    table.sort(git.files, function(a, b)
      return a.path < b.path
    end)
    M.git = git
    if watch_root ~= root then
      M.watch_git()
    else
      for _, f in ipairs(git.files) do
        local dir = vim.fs.dirname(f.path)
        local full_dir = dir == '.' and root or vim.fs.joinpath(root, dir)
        watch(full_dir)
        if f.is_dir then
          watch_tree(vim.fs.joinpath(root, f.path))
        end
      end
    end
    emit 'changes'
  end)

  local function finish()
    running = false
    if queued then
      queued = false
      vim.schedule(M.refresh_git)
    end
  end
  if task and task.on_complete then
    task:on_complete(finish)
  else
    finish()
  end
end

--- Extra git facts for the dashboard, fetched on demand.
---@param cb fun(info: { log: string[], stashes: integer, remote?: string })
function M.git_details(cb)
  local root = (M.git and M.git.root) or vim.fn.getcwd()
  local done = false
  local task = vim.async.run(function()
    local r = system_all({
      log = { 'git', 'log', '-n', '12', '--format=%h%x09%cr%x09%an%x09%s' },
      stashes = { 'git', 'stash', 'list' },
      remote = { 'git', 'remote', 'get-url', 'origin' },
    }, git_opts(root))
    local info = { log = {}, stashes = 0 }
    for line in ((r.log and r.log.stdout) or ''):gmatch '[^\n]+' do
      local hash, when, author, subject = line:match '^(%S+)\t([^\t]*)\t([^\t]*)\t(.*)$'
      if hash then
        info.log[#info.log + 1] = { hash = hash, when = when, author = author, subject = subject }
      end
    end
    for _ in ((r.stashes and r.stashes.stdout) or ''):gmatch '[^\n]+' do
      info.stashes = info.stashes + 1
    end
    local remote = vim.trim((r.remote and r.remote.stdout) or '')
    info.remote = remote ~= '' and remote or nil
    done = true
    cb(info)
  end)
  if task and task.on_complete then
    task:on_complete(function()
      if not done then
        vim.schedule(function()
          cb { log = {}, stashes = 0 }
        end)
      end
    end)
  end
end

-- ── lsp ────────────────────────────────────────────────────────────────────

--- Attached clients with what the panel needs.
function M.lsp_clients()
  local out = {}
  for _, client in ipairs(vim.lsp.get_clients()) do
    -- The prompt panel's in-process server is not a language server to list.
    if client.name ~= 'opencode_prompt' then
      local bufs = vim.tbl_keys(client.attached_buffers or {})
      out[#out + 1] = {
        id = client.id,
        name = client.name,
        root = client.root_dir or (client.config and client.config.root_dir),
        filetypes = client.config and client.config.filetypes or {},
        cmd = client.config and client.config.cmd,
        settings = client.config and client.config.settings,
        init_options = client.config and client.config.init_options,
        bufs = #bufs,
        offset = client.offset_encoding,
        caps = client.server_capabilities or {},
      }
    end
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

-- ── code actions at the cursor (for the LSP panel) ─────────────────────────
--
-- Asked on CursorHold in the content window only, so moving around costs
-- nothing; `actions = { count, line }`.

M.actions = { count = 0, line = nil }

function M.refresh_actions()
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(win).relative ~= '' or (NVSlots and NVSlots.slot_of_win(win)) then
    return
  end
  local line = vim.api.nvim_win_get_cursor(win)[1]
  require('features.lsp.sections').request_actions(function(section)
    local n = section and #section.items or 0
    if n ~= M.actions.count or line ~= M.actions.line then
      M.actions = { count = n, line = line }
      emit 'lsp'
    end
  end)
end

--- Workspace diagnostic counts by severity, and the noisiest files.
function M.diagnostics()
  local sev = vim.diagnostic.severity
  local counts = { [sev.ERROR] = 0, [sev.WARN] = 0, [sev.INFO] = 0, [sev.HINT] = 0 }
  local per_file = {}
  for _, d in ipairs(vim.diagnostic.get()) do
    counts[d.severity] = (counts[d.severity] or 0) + 1
    local name = vim.api.nvim_buf_is_valid(d.bufnr) and vim.api.nvim_buf_get_name(d.bufnr) or '?'
    local f = per_file[name] or { name = name, total = 0, [sev.ERROR] = 0, [sev.WARN] = 0 }
    f.total = f.total + 1
    f[d.severity] = (f[d.severity] or 0) + 1
    per_file[name] = f
  end
  local files = vim.tbl_values(per_file)
  table.sort(files, function(a, b)
    return a.total > b.total
  end)
  return { error = counts[sev.ERROR], warn = counts[sev.WARN], info = counts[sev.INFO], hint = counts[sev.HINT], files = files }
end

-- ── opencode session (read-only, from OpenCode's local database) ───────────

M.opencode = { id = nil, ready = false }

local DB = (vim.env.XDG_DATA_HOME or (vim.env.HOME .. '/.local/share')) .. '/opencode/opencode.db'

--- The session this editor follows: the one attached for this directory
--- (the prompt panel's target).
function M.session_id()
  local ok, id = pcall(function()
    local a = require 'features.opencode.attach'
    local cwd = vim.fn.getcwd()
    return a.external_id(cwd) or a.internal_id(cwd)
  end)
  return ok and id or nil
end

local reading = false

-- Context window per model, from OpenCode's models.dev cache (read with jq,
-- off the main thread, once per model).
local MODELS = (vim.env.XDG_CACHE_HOME or (vim.env.HOME .. '/.cache')) .. '/opencode/models.json'
local limits = {}

--- OpenCode's compaction settings: global config, then the project's.
--- `buffer` is the room kept free ("30%" or a token count); compaction
--- triggers at `limit - buffer`. Comments and trailing commas are stripped
--- so the jsonc parses.
local compaction_cache = { key = nil, value = nil }

local function read_jsonc(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read '*a'
  fd:close()
  local out = {}
  for line in (text .. '\n'):gmatch '(.-)\n' do
    if not line:match '^%s*//' then
      out[#out + 1] = line
    end
  end
  text = table.concat(out, '\n'):gsub(',(%s*[}%]])', '%1')
  local ok, decoded = pcall(vim.json.decode, text)
  return ok and decoded or nil
end

local function compaction()
  local cwd = vim.fn.getcwd()
  if compaction_cache.key == cwd then
    return compaction_cache.value
  end
  local conf = (vim.env.XDG_CONFIG_HOME or (vim.env.HOME .. '/.config')) .. '/opencode/'
  local merged = { auto = true }
  for _, path in ipairs { conf .. 'opencode.json', conf .. 'opencode.jsonc', cwd .. '/opencode.json', cwd .. '/opencode.jsonc' } do
    local c = read_jsonc(path)
    if type(c) == 'table' and type(c.compaction) == 'table' then
      merged = vim.tbl_extend('force', merged, c.compaction)
    end
  end
  compaction_cache = { key = cwd, value = merged }
  return merged
end

--- Token count at which OpenCode compacts, or nil when auto-compaction is off
--- or no buffer is configured.
function M.compaction_at(limit)
  local c = compaction()
  if c.auto == false or not limit then
    return nil
  end
  local buffer = c.buffer or c.reserved
  if type(buffer) == 'string' and buffer:match '%%$' then
    return math.floor(limit * (1 - tonumber(buffer:sub(1, -2)) / 100))
  elseif tonumber(buffer) then
    return limit - tonumber(buffer)
  end
end

local function context_limit(provider, model, used)
  local key = (provider or '') .. '/' .. (model or '')
  if limits[key] == nil and model and vim.fn.executable 'jq' == 1 and vim.uv.fs_stat(MODELS) then
    limits[key] = false -- pending
    local filter = [[(.[$p].models[$m].limit.context) // ([.[] | .models // {} | to_entries[]
      | select(.key == $m or (.key | test("^claude-" + $m + "($|-)"))) | .value.limit.context] | first) // empty]]
    vim.system({ 'jq', '-r', '--arg', 'p', provider or '', '--arg', 'm', model, filter, MODELS }, { text = true }, function(res)
      vim.schedule(function()
        limits[key] = tonumber(vim.trim(res.stdout or '')) or 0
        emit 'session'
      end)
    end)
  end
  local known = limits[key]
  if type(known) == 'number' and known > 0 then
    return known
  end
  return (used or 0) > 200000 and 1000000 or 200000
end

--- Recent assistant turns: per-turn tokens, effort level, current context.
local function read_turns(id, into)
  local sql = ([[select json_extract(data, '$.tokens.input') as input, json_extract(data, '$.tokens.output') as output,
    json_extract(data, '$.tokens.reasoning') as reasoning, json_extract(data, '$.tokens.cache.read') as cache_read,
    json_extract(data, '$.tokens.cache.write') as cache_write, json_extract(data, '$.model.variant') as variant,
    json_extract(data, '$.time.created') as created
    from session_message where session_id = '%s' and type = 'assistant' order by seq desc limit 24]]):format(id:gsub("'", "''"))
  vim.system({ 'sqlite3', '-readonly', '-json', DB, sql }, { text = true, timeout = 3000 }, function(res)
    vim.schedule(function()
      local ok, rows = pcall(vim.json.decode, res.stdout or '')
      if not ok or type(rows) ~= 'table' then
        return
      end
      -- JSON null decodes to vim.NIL (truthy); a turn still streaming has none.
      local function n(v)
        return type(v) == 'number' and v or 0
      end
      local turns = {}
      for i = #rows, 1, -1 do
        local r = rows[i]
        if type(r.output) == 'number' then
          turns[#turns + 1] = {
            input = n(r.input),
            output = n(r.output),
            reasoning = n(r.reasoning),
            cache_read = n(r.cache_read),
            cache_write = n(r.cache_write),
          }
        end
      end
      into.turns = turns
      into.variant = rows[1] and type(rows[1].variant) == 'string' and rows[1].variant or into.variant
      local last = turns[#turns]
      if last then
        into.context = (last.input or 0) + (last.cache_read or 0) + (last.cache_write or 0)
        into.context_limit = context_limit(into.provider, into.model, into.context)
      end
      emit 'session'
    end)
  end)
end

-- ── OpenCode usage (all sessions, last 7 days) ─────────────────────────────
--
-- `opencode stats --json`: steps per day and usage per provider. Remaining
-- provider balances are not exposed by OpenCode, so this is usage only.
-- Read at most once a minute, off the main thread.

M.usage = nil
local usage_at = 0

function M.refresh_usage(force)
  if vim.fn.executable 'opencode' == 0 then
    return
  end
  local now = vim.uv.now()
  if not force and now - usage_at < 60000 then
    return
  end
  usage_at = now
  vim.system({ 'opencode', 'stats', '--days', '6', '--models', '--json' }, { text = true, timeout = 15000 }, function(res)
    vim.schedule(function()
      local ok, d = pcall(vim.json.decode, res.stdout or '')
      if not ok or type(d) ~= 'table' then
        return
      end
      local providers, by = {}, {}
      for _, m in ipairs(d.models or {}) do
        local id = m.model and m.model.providerID or '?'
        local t = m.tokens or {}
        local p = by[id]
        if not p then
          p = { id = id, steps = 0, tokens = 0, cost = 0, models = {} }
          by[id] = p
          providers[#providers + 1] = p
        end
        p.steps = p.steps + (m.steps or 0)
        p.tokens = p.tokens + (t.input or 0) + (t.output or 0) + (t.reasoning or 0)
        p.cost = p.cost + (m.cost or 0)
        p.models[m.model and m.model.id or '?'] = true
      end
      table.sort(providers, function(a, b)
        return a.steps > b.steps
      end)
      M.usage = {
        days = d.activity or {},
        providers = providers,
        cost = d.cost or 0,
        steps = d.steps or 0,
        sessions = d.sessions or 0,
      }
      emit 'session'
    end)
  end)
end

--- Refresh the followed session's title, model, usage and busy state.
function M.refresh_opencode()
  local id = M.session_id()
  if not id then
    if M.opencode.id then
      M.opencode = { id = nil, ready = true }
      emit 'session'
    end
    return
  end
  if reading or vim.fn.executable 'sqlite3' == 0 or vim.uv.fs_stat(DB) == nil then
    return
  end
  reading = true
  local sql = ([[select id, title, model, agent, cost, tokens_input, tokens_output, tokens_reasoning,
    tokens_cache_read, tokens_cache_write, time_busy, time_idle, idle_outcome, time_updated, time_created,
    (select count(*) from session_message m where m.session_id = s.id and m.type = 'user') as prompts,
    (select count(*) from session_message m, json_each(m.data, '$.content') c
      where m.session_id = s.id and m.type = 'assistant' and json_extract(c.value, '$.type') = 'tool') as tools
    from session_v2 s where id = '%s']]):format(id:gsub("'", "''"))
  vim.system({ 'sqlite3', '-readonly', '-json', DB, sql }, { text = true, timeout = 3000 }, function(res)
    vim.schedule(function()
      reading = false
      local ok, rows = pcall(vim.json.decode, res.stdout or '')
      local row = ok and type(rows) == 'table' and rows[1] or nil
      if not row then
        M.opencode = { id = id, ready = true, missing = true }
      else
        for k, v in pairs(row) do
          if v == vim.NIL then
            row[k] = nil
          end
        end
        local model = row.model
        local okm, m = pcall(vim.json.decode, model or '')
        row.model = okm and type(m) == 'table' and m.id or model
        row.provider = okm and type(m) == 'table' and m.providerID or nil
        row.busy = (row.time_busy or 0) > (row.time_idle or 0)
        row.ready = true
        -- Keep the previous turn data until the new read lands.
        local prev = M.opencode
        if prev.id == row.id then
          row.turns, row.variant, row.context, row.context_limit = prev.turns, prev.variant, prev.context, prev.context_limit
        end
        M.opencode = row
        read_turns(id, row)
      end
      if M.opencode.busy then
        M.start_spinner()
      end
      emit 'session'
    end)
  end)
end

-- ── agent spinner ──────────────────────────────────────────────────────────

--- The followed session is working. Live from the event stream when
--- connected, else from the last database read.
function M.agent_running()
  local S, C = NVOpenCodeSessions, package.loaded['features.opencode.client']
  local id = M.session_id()
  if S and C and C.state == 'connected' and id and S.busy[id] ~= nil then
    return S.busy[id] == true
  end
  return M.opencode.busy == true
end

local function spin()
  if not M.agent_running() then
    if M.spinner.timer then
      M.spinner.timer:stop()
      M.spinner.timer:close()
      M.spinner.timer = nil
    end
    emit 'session'
    return
  end
  M.spinner.frame = M.spinner.frame % #M.SPINNER + 1
  emit 'session'
end

function M.spinner_glyph()
  return M.SPINNER[M.spinner.frame]
end

function M.start_spinner()
  if M.spinner.timer or not M.agent_running() then
    return
  end
  M.spinner.timer = vim.uv.new_timer()
  M.spinner.timer:start(0, 120, vim.schedule_wrap(spin))
end

-- ── wiring ─────────────────────────────────────────────────────────────────

function M.setup()
  if M._setup then
    return
  end
  M._setup = true
  local group = vim.api.nvim_create_augroup('NV panel data', { clear = true })
  -- gitsigns already coalesces edits for 100 ms; keep the extra wait short so
  -- the changes panel follows a save, stage, or external edit closely.
  local git_soon = debounce(80, M.refresh_git)
  watch_event = git_soon
  vim.api.nvim_create_autocmd({ 'FocusGained', 'BufWritePost', 'FileChangedShellPost', 'DirChanged', 'ShellCmdPost' }, { group = group, callback = git_soon })
  vim.api.nvim_create_autocmd('DirChanged', { group = group, callback = M.watch_git })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = { 'GitSignsUpdate', 'GitSignsChanged', 'DiffviewFilesStaged', 'DiffviewViewClosed' },
    callback = git_soon,
  })
  vim.api.nvim_create_autocmd('TermClose', { group = group, callback = git_soon })

  local lsp_soon = debounce(150, function()
    emit 'lsp'
  end)
  vim.api.nvim_create_autocmd({ 'LspAttach', 'LspDetach', 'DiagnosticChanged' }, { group = group, callback = lsp_soon })
  vim.api.nvim_create_autocmd('CursorHold', {
    group = group,
    callback = function()
      if #vim.lsp.get_clients { bufnr = 0, method = 'textDocument/codeAction' } > 0 then
        M.refresh_actions()
      end
    end,
  })
  -- Progress is already coalesced by features/lsp/progress.lua.
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'NVProgress',
    callback = function()
      emit 'lsp'
    end,
  })

  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = { 'NVOpenCodeSession', 'NVOpenCodeState' },
    callback = function()
      M.start_spinner()
      emit 'session'
    end,
  })
  -- Usage and context change at the end of each step: re-read then, instead
  -- of polling (the poll below stays as the fallback when disconnected).
  local opencode_soon = debounce(400, function()
    M.refresh_opencode()
  end)
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = {
      'NVOpenCode:session.step.ended',
      'NVOpenCode:session.renamed',
      'NVOpenCode:session.model.selected',
      'NVOpenCode:session.agent.selected',
      'NVOpenCode:session.execution.succeeded',
      'NVOpenCode:session.execution.failed',
    },
    callback = function(ev)
      if require('features.opencode.client').session_of(ev.data) == M.session_id() then
        opencode_soon()
      end
    end,
  })

  M.refresh_git()
  M.watch_git()

  -- The followed session changes outside Neovim; poll it cheaply (one
  -- read-only query) every 2 s while busy, every 15 s otherwise.
  local poll = assert(vim.uv.new_timer())
  local elapsed = 0
  poll:start(
    2000,
    2000,
    vim.schedule_wrap(function()
      elapsed = elapsed + 2000
      local live = package.loaded['features.opencode.client'] and require('features.opencode.client').state == 'connected'
      if (M.opencode.busy and not live) or elapsed >= 15000 then
        elapsed = 0
        M.refresh_opencode()
      end
      -- Fallback poll when inotify watch limit was exceeded and a changes panel is open.
      if watch_overflow and NVSlots and NVSlots.slot_with_provider and NVSlots.slot_with_provider 'changes' then
        M.refresh_git()
      end
    end)
  )
  vim.api.nvim_create_autocmd('FocusGained', { group = group, callback = M.refresh_opencode })
  M.refresh_opencode()
end

return M
