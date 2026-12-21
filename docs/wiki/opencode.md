# OpenCode

Neovim and OpenCode talk in both directions:

- **Editor → agent:** OpenCode's background service API (HTTP plus one event
  stream), through `features/opencode/client.lua`.
- **Agent → editor:** Neovim's RPC socket, driven by the agent's `nvim` tool.

## The service client

OpenCode v2 runs one background service for every client (TUI, desktop, this
editor). It registers itself in `$XDG_STATE_HOME/opencode/service.json` (or
`service-<channel>.json`) with its URL and a password; requests use HTTP basic
auth as `opencode:<password>`.

`features/opencode/client.lua`:

- **Discovery:** registrations newest first, each verified with `GET /api/info`.
  A connection failure forgets the server so the next request re-discovers it (a
  restarted service moves port and password).
- **Requests:** `curl` jobs. The credentials and the JSON body go to curl on
  stdin (`-K -`), never on the command line where `ps` would show them.
- **Events:** one long-lived `GET /api/event` stream, re-emitted as
  `User NVOpenCode:<type>` autocmds with `data = event`. `User NVOpenCodeState`
  fires on connection changes.
- **Heartbeat:** the service sends `: heartbeat` every 15 s. 20 s of silence
  drops the stream, which reconnects with backoff (1 s doubling to 30 s).

The stream is **global** in 2.2.x: it carries every session of every project,
and `x-opencode-directory` does not filter it (verified: identical captures with
and without the header). Every consumer filters by session id
(`client.session_of(event)`).

## Sessions: internal and external

The **target** is the session attached to the current directory
(`features/opencode/attach.lua`, `<leader>as`); the prompt panel sends to it.

- **Internal**: created by Neovim with `agent = "nvim"` (`agents/nvim.md`) and
  tagged `metadata.origin = "nvim"`. Prompted exclusively through the floating
  prompt popup (`<leader>aa`) and preset menu (`<leader>ap`), shows its
  transcript in Neovim (`<M-a>`), and has exclusive access to `nvim_control`.
- **External**: any TUI session (`<leader>as` attaches it for status/waiting
  indicators). Never shares the in-editor prompt float and never receives
  `nvim_control`. Context keys (`<leader>ai`, `<leader>aI`, `<leader>ad`,
  `<leader>ao`, `<leader>ak`, `<leader>ac`) append directly into the external
  OpenCode TUI composer without submitting via the `nvim-bridge` RPC/TUI plugin.

Without a target, the first prompt creates an internal session and attaches it.
`<leader>an` starts a new one, and `<leader>ax` interrupts the target's turn.

`features/opencode/sessions.lua` (`NVOpenCodeSessions`) follows the tracked
sessions from events:

- **Info:** title, model, agent, metadata, cost.
- **Busy:** busy or idle, with the running tool.
- **Waiting on you:** permission requests and forms (questions), until they're
  answered anywhere, the TUI included. Reading `GET …/permission` and `…/form`
  on attach and after every reconnect catches up on missed events.

`User NVOpenCodeSession` (`data = { id }`) fires on every change.

When a followed session starts waiting, one toast appears. The session panel
(`󰂞 waiting on you`) and the prompt strip keep an indicator until it's answered.

## Floating prompt (`NVPrompt`) & presets

The internal Neovim agent prompt (`features/opencode/prompt.lua`) is a floating
popup window (`<leader>aa`, separate from the bottom slot):

| Key                | Action                                                     |
| ------------------ | ---------------------------------------------------------- |
| `<leader>aa`       | open / close floating prompt (visual: pre-fill `@file:a-b`)|
| `<leader>ap`       | pick a preset prompt from `lua/config/opencode_prompts.lua`|
| `<CR>`             | send (queued behind the current turn if the agent is busy) |
| `<M-CR>`           | send now: steer the running turn                           |
| `<S-CR>` / `<C-j>` | new line                                                   |
| `<M-p>`            | pick a preset prompt from inside the float                 |
| `<M-a>`            | toggle internal transcript                                 |
| `q` / `<Esc>`      | hide float (draft is preserved)                            |

## Transcript

`features/opencode/transcript.lua` keeps a model of the conversation: entries
for prompts, answers and notes.

- **Rebuilt from history:** it loads from `GET /api/session/<id>/message`,
  newest 120 messages, with older ones a `<CR>` away.
- **Kept current from events:**
  - `session.inbox.*` add prompts.
  - `session.text.*` / `session.reasoning.*` add text, keyed by message and
    ordinal.
  - `session.tool.*` update tool lines.
  - Execution, retry, compaction and skill events become notes.
- **The buffer is only a view:** one per session, `opencode://session/<id>`,
  read-only markdown. Deleting it (`Alt+w`) loses nothing; `<M-a>` rebuilds it.
- **Cheap redraws:** each entry renders to its own lines and an update redraws
  only that entry, coalesced to one redraw per 40 ms, so streaming stays cheap
  on long sessions.
- **One header per turn:** a turn's steps (several assistant messages) share a
  header.
- **Reasoning:** one dimmed line; `<CR>` expands it.
- **Tools:** one line each: status mark, name, and what the tool touched.
  OpenCode's `execute` wrapper is resolved to the inner tool
  (`nvim.control open`).

The window is a reading surface: no numbers or sign column, wrapped prose, and
render-markdown only at 110 columns or wider (narrow tables clip). The winbar
shows the title, state, waiting chip, model and cost.

## Context in the prompt

References are plain text in the draft, so typed, completed and inserted ones
behave the same. `features/opencode/context.lua` parses them when sending:

| In the draft                       | Sent as                                                                                                                |
| ---------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `@path`, `@path:12`, `@path:12-30` | `files[]`: `file://abs?start=12&end=30` with a mention span; OpenCode inlines that slice (a bare path: the whole file) |
| `$skill`                           | `skills[]` (known skill ids only)                                                                                      |
| `/command args` at the start       | the whole prompt runs that command (`POST …/command`)                                                                  |

Mentions are offsets in UTF-16 code units (JS strings).

| Key                         | Adds to the draft                                                                                                |
| --------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `<leader>ai`                | `@path:line` (normal) or `@path:a-b` (visual)                                                                    |
| `<leader>aI`                | `@path` (the whole file)                                                                                         |
| `<leader>ad`                | diagnostics as a block under `@path:a-b`; with none on the line, the file's, under its plain path (not attached) |
| `<leader>ao{motion}`        | `@path:a-b` for the motion's lines                                                                               |
| `<leader>ak` / `<leader>ac` | `$skill` / `/command ` (pickers)                                                                                 |

`features/opencode/prompt_lsp.lua` is an in-process language server attached to
the prompt buffer (`opencode://prompt`). It needs no process and no JSON-RPC:
`vim.lsp.start` with a Lua `cmd`.

- **Completion** through blink's LSP source:
  - `@` offers files (open buffers first). They're filtered and ranked on the
    whole typed path, because blink's own filter only sees the word after the
    last `/`. The label is the file name followed by its directory.
  - `$` offers skills, and `/` offers commands at the start of the prompt.
- **Hover:** `K` previews a reference's lines, or a skill's or command's
  description.
- **Go to definition:** `gd` opens the file at the line.

Project files come from `rg --files --hidden`, not `git ls-files`, which lists a
submodule as a single entry. The LSP panel leaves this server out.

## Permissions and questions

`features/opencode/requests.lua`:

- **Internal sessions:** a permission request opens a select (allow once, always
  allow, reject, reject with a message). A form (question) is walked field by
  field:
  - free text, number or integer, yes/no, options (with "Something else…" when
    custom answers are allowed), multiselect (Tab marks), external (opens the
    URL);
  - `when` conditions and hidden fields are honoured;
  - cancelling leaves the question open.
- **External sessions:** the "waiting on you" indicator only.
- **`<leader>aw`:** answers or dismisses anything any followed session is
  waiting on.
- **Answered elsewhere** (the TUI): `permission.replied` / `form.replied` /
  `form.cancelled` close the prompt.
- **Edit review**, opt-in: `vim.g.nv_opencode_review_edits = true`. For internal
  sessions, an edit permission carrying a single-file patch opens as a diff in
  its own tab: `da` accept, `dr` reject, `q` decide later. Off by default, since
  edits are reviewed afterwards in the Changes panel.

## Model, variant, agent

`features/opencode/pickers.lua`:

- **`<leader>am` model:** the TUI's favourites (★) and recents (◷) from
  `~/.local/state/opencode/model.json` come first. Choosing a model that has
  variants asks for one.
- **`<leader>av` variant**, **`<leader>ag` agent** (primary, visible).

The choice goes to the target session (`POST …/model`, `…/agent`). With no
session yet, it applies to the next one the prompt creates.

## Agent → editor (`nvim` tool)

An OpenCode plugin runs in the service and does not inherit `$NVIM`, so the
editor publishes its socket:

```
${XDG_RUNTIME_DIR}/nvim-bridge/<pid>.json
{ "server": "/run/user/1000/nvim.123.0", "cwd": "/home/me/project",
  "pid": 123, "profile": "workspace", "updated": 1794442321,
  "sessions": ["ses_…"], "control_sessions": ["ses_…"] }
```

- **Writing it:** `features/bridge/registry.lua` writes the entry and refreshes
  it on directory, buffer and focus changes. `VimLeavePre` removes it, and dead
  entries are pruned.
- **Strict control separation:** `control_sessions` lists ONLY internal Neovim
  sessions. External TUI sessions never appear in `control_sessions` and never
  receive `nvim_control`.
- **Dedicated internal agent:** the plugin
  (`dot_config/opencode/plugins/nvim-bridge/index.ts`) checks `event.agent ===
  "nvim"` and `control_sessions` in its `context` hook.
- **Non-intrusive locate results:** calling `results` stores `{ title, items }`
  and fires an `NVNotify` toast without moving the cursor; press `<leader>ar`
  whenever ready to open the Snacks picker with file preview & jump.
- **Audit trail & observability:** every inbound call flows through
  `NVBridge.call` / `NVBridge.call_json`, which logs `{ action, args, ok, err,
  duration_ms }` to `NVLog.get('nv-bridge')`, records the call in an in-memory
  ring buffer (`NVBridge.history()`), emits `User NVBridgeAction`, and returns
  structured `{ ok, error, data }`. Inspect live state with `:NVAgent status`,
  `:NVAgent bridge`, and `:NVLog [status|level|open|clear]`.

| Action              | Effect (editor function)                                                                      |
| ------------------- | --------------------------------------------------------------------------------------------- |
| `open`              | open a file at a line (`NVBridge.open_file`)                                                  |
| `results`           | push file/line results + notify; `<leader>ar` opens them in a picker (`NVBridge.open_results`)|
| `show`              | read-only text in the editing area (`NVBridge.show_text`)                                     |
| `context`           | active file, cursor, selection, listed buffers, and current-buffer diagnostics                |
| `diagnostics`       | diagnostics for a file (`path`) or the whole workspace                                        |
| `transcript`        | show the internal agent's transcript (`NVBridge.open`)                                        |
| `append`            | a note in the internal transcript (`NVBridge.append`)                                         |
| `slot`              | point a slot at a provider (`NVSlots.set_provider`)                                           |
| `layout` / `status` | layout state as JSON (`NVSlots.state` / `NVSlots.status`)                                     |

All of it goes through `nvim --server … --remote-expr` against the editor API
([editor API](editor-api.md)).

## Tests

`tests/bridge.sh` replaces the client's transport with a fake that answers the
API paths. It asserts:

- credentials and body travel on stdin, never argv;
- SSE framing (split chunks, heartbeats, multi-line data);
- busy and waiting states, with catch-up and replies from elsewhere;
- events from untracked sessions are ignored;
- the transcript built from history, then live deltas, tool lines (including a
  failure) and one header per turn;
- reasoning expands with `<CR>`;
- the transcript is rebuilt after its buffer is deleted;
- the registry file, `open_file` and `show_text` work.

Verified live against OpenCode 2.2.7, with throwaway sessions on a cheap model,
deleted afterwards:

- A prompt typed into the panel streamed into the transcript.
- A tool call showed as one line.
- `Alt+w` and `<M-a>` rebuilt the transcript from history.
- An external session with a shell "ask" rule raised the waiting indicator, and
  answering through the API cleared it.
- Killing the stream reconnected within seconds.
