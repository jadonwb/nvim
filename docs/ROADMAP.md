# Roadmap & Planned Enhancements

This document tracks larger planned enhancements and TODO items for
`jadonwb/nvim`. `docs/wiki/` documents the configuration as it currently
behaves; this file tracks upcoming work so it can be picked up cleanly across
sessions.

Phases are ordered so each layer is hardened before the next major feature
lands:

1. **Phase 1 — Cleanup, Hardening & Split/UI Consistency** _(completed)_
2. **Phase 2 — Unified File Navigation/Editing & Preview** _(completed)_
3. **Phase 3 — OpenCode Internal vs. External Separation** _(completed)_
4. **Phase 4 — Data Science / R / Jupyter / Plotting**

---

## Phase 2 — Unified File Navigation/Editing & Preview _(completed)_

**Shipped:** Replaced `oil.nvim` and `yazi.nvim` with **`canola.nvim`**
([`lua/plugins/files/canola.lua`](../lua/plugins/files/canola.lua)) + a native
full-screen 3-column **Miller explorer**
([`lua/features/miller.lua`](../lua/features/miller.lua)), kept **`nvim-tree`**
([`lua/plugins/files/nvim-tree.lua`](../lua/plugins/files/nvim-tree.lua)) in the
`left` slot for repo overview, and upgraded
[`lua/features/preview.lua`](../lua/features/preview.lua) as a shared preview
renderer.

### 2a. Explorer Architecture & Native Miller View

- [x] Evaluated `coil.nvim`, `canola.nvim`, `mini.files`, and `fyler.nvim`;
      chose `canola.nvim` (`branch = 'canola'`) + native
      `lua/features/miller.lua` + `nvim-tree` in the `left` slot, and removed
      `oil.nvim` and `yazi.nvim`.
- [x] Built full-screen temporary-tab Miller view (10% Parent / 40% Canola / 50%
      Preview) registered in `NVTabs` & `NVClose`:
  - `<A-e>` toggles Miller preserving dir/tabs/staging; `<A-E>` jumps to the
    active file's directory.
  - `<C-h>` / `<C-l>` navigate directories (`<C-l>` is a no-op on files/images);
    `<M-j>` / `<M-k>` scroll the preview pane.
  - Yazi-style live column filter (`f` / `F`,
    [`lua/features/files/filter.lua`](../lua/features/files/filter.lua))
    displayed as `(filter: <query>)` in lualine bottom-left.
  - Per-tab `<Space>` selection marks (yellow `●`) + cross-tab `gy` copy (green
    `●`), `gx` cut (red `●`), `gp` paste with `NVDialogs` conflict prompt,
    `gu`/`gX` unstage/clear.
  - Yazi-style virtual tabs (`gt`, `gT`, `]t`/`[t`, `g1`–`g9`) shown in lualine
    bottom-left, plus `user:group` + colored Linux/octal permissions in lualine
    bottom-right.
  - Custom `NVDialogs.select` for both Canola `:w`/`<C-s>` confirmations and
    unsaved-changes exit prompts.
- [x] Added regression suite [`tests/files.sh`](../tests/files.sh) covering
      `nvim-tree` slot, Miller nav/tabs/marks/staging, and preview rendering.
- [ ] **Follow-up — Miller git status indicators:** `canola.nvim`'s
      `lua/canola/git.lua` only wraps `git add`/`rm`/`mv` on file mutations and
      does not render git status. Add lightweight async
      `git status --porcelain=v1 -z` rendering in
      [`lua/features/miller.lua`](../lua/features/miller.lua) (separate extmark
      namespace alongside `refresh_stage_marks()`):
  - Right-aligned status badges per entry (`M`, `A`, `D`, `R`, `?`, etc. with
    diagnostic/git highlights) plus directory rollup indicators when a
    subdirectory contains changes.
  - Optional current branch chip in `NVMiller.top_bar()`.

### 2b. Preview Enhancements

- [x] Generalized [`lua/features/preview.lua`](../lua/features/preview.lua)
      (`NVPreview.render_into`) for both `nvim-tree` (`P` inset float) and
      Miller's right column.
- [x] Broadened image support: PNG directly + JPEG/WebP/GIF/SVG/TIFF/BMP
      converted asynchronously via `magick` to cached PNGs rendered with
      `vim.ui.img`.
- [x] Added rich non-image previews:
  - PDF first-page preview via `pdftoppm` → `vim.ui.img`.
  - Archive listings (`.zip` via `unzip -l`, `.tar.*`/`.tgz` via `tar -tf`).
  - eza-style directory preview in `P` mode (permissions, sizes, timestamps,
    symlinks + broken-link detection, full-size icons).
  - Binary-safe metadata detection, markdown `render-markdown` + `spell=false`
    handling, and truncation for large text files.

---

## Phase 3 — OpenCode Internal vs. External Separation _(completed)_

**Goal:** Further separate internal Neovim-driven OpenCode sessions from
external long-running agentic sessions, give the internal Neovim agent dedicated
control tools and observability, and add fast in-editor AI workflows.

Current integration lives in `lua/features/opencode/` and is documented in
[`docs/wiki/opencode.md`](wiki/opencode.md) (which already tags internal
sessions with `metadata.origin = "nvim"`).

### Observability, Logging & Neovim 0.13 `vim.log` Foundation

Completed prep (`511890c`, `2ff1c33`) and Phase 3 implementation:

- [x] Pruned dead/over-abstracted modules (`opencode/rpc.lua`,
      `core/clipboard.lua`, leftover Snacks notifier styles) and decoupled LSP
      progress into standalone `NVProgress`
      ([`lua/features/lsp/progress.lua`](../lua/features/lsp/progress.lua)).
- [x] Audited `NVMessages`, `NVNotify`, and `ui2`: added runtime
      `NVMessages.get_level()` / `set_level()`, `source` metadata and
      `NVNotify.stack_height()` (preventing `ui2` `msg` / toast overlap),
      mirrored `rpc_error` into `NVNotify`, and suppressed routine interactive
      Vim popups (`E21`, `E353`, `E384`/`E385`, `E486`, `E490`, `E553`, search
      wrap).
- [x] **Neovim 0.13 native `vim.log` + `NVLog` registry:**
  - Upgraded to Neovim 0.13.0 and dropped `lua/core/compat.lua` (`NVCompat`),
    calling native 0.13 `vim.log` directly.
  - Added `NVLog` registry ([`lua/core/log.lua`](../lua/core/log.lua)) owning
    scoped file-backed loggers (`nv-config`, `nv-opencode`, `nv-bridge`,
    `nv-layout`) under `stdpath('log')/<name>.log`, separate from user-facing
    `NVNotify` toasts.
  - Added `:NVLog [status|level <lvl> [scope]|open [scope]|clear [scope]]`.
- [x] **Phase 3 observability hooks & inspection commands:**
  - [`lua/features/bridge/init.lua`](../lua/features/bridge/init.lua): wrapped
    inbound `NVBridge.*` entry points and added structured
    `NVBridge.call` / `NVBridge.call_json` (plus `context` and `diagnostics`
    actions) behind an audit dispatcher logging
    `{ action, args, ok, err, duration_ms }` to `nv-bridge`, maintaining an
    in-memory ring buffer (`NVBridge.history()`), and emitting
    `User NVBridgeAction`.
  - [`lua/features/bridge/registry.lua`](../lua/features/bridge/registry.lua):
    logs bound-session and control-session changes at `DEBUG` and write/prune
    failures at `WARN`.
  - [`lua/features/opencode/client.lua`](../lua/features/opencode/client.lua):
    logs discovery attempts, HTTP method/path/latency/errors (never
    credentials), SSE state transitions, heartbeat timeouts, reconnect backoff,
    and malformed SSE JSON frames.
  - [`lua/features/opencode/sessions.lua`](../lua/features/opencode/sessions.lua)
    & [`requests.lua`](../lua/features/opencode/requests.lua): logs
    track/untrack, busy/idle transitions, pending catch-up, control toggles, and
    handled vs. ignored events at `TRACE`.
  - [`lua/core/close.lua`](../lua/core/close.lua) &
    [`lua/features/layout/slots.lua`](../lua/features/layout/slots.lua): logs
    failed close handlers at `WARN`, winning close handler at `DEBUG`, and
    `NVSlots.repair()` / `enforce()` / `check_room()` at `DEBUG`/`TRACE`.
  - Extended `:NVAgent` with `status`, `bridge`, and `control [on|off|toggle]`
    subcommands dumping server state, bound sessions, registry JSON, and recent
    inbound `NVBridge` calls via `NVMessages.pager`.

### Agent & Config Separation (Neovim + chezmoi OpenCode config)

- [x] Defined dedicated custom **internal Neovim agent** (`nvim`) in chezmoi
      OpenCode config (`~/.config/opencode/agents/nvim.md`):
  - Internal Neovim sessions default to `agent = "nvim"` (`NVAgent.DEFAULT_AGENT`).
  - System prompt tuned for fast, editor-native tasks using `nvim_control`.
- [x] Decoupled **external / heavy agentic sessions** from Neovim control tools
      while preserving snippet/context sending (`@path:a-b`, `<leader>ai`,
      `<leader>aI`, `<leader>ad`):
  - `registry.lua` publishes `sessions`, `control_sessions`, and `control_opt_in`.
  - `plugins/nvim-bridge.ts` gates `nvim_control` strictly to the `nvim` agent
    on control-authorized sessions or explicitly opted-in external sessions
    (`:NVAgent control on` / `<leader>at`).

### Fast In-Editor AI Workflows

- [x] Separated quick, ephemeral in-editor actions
      ([`lua/features/opencode/quick.lua`](../lua/features/opencode/quick.lua))
      from the long-lived transcript panel (throwaway `origin = "nvim-quick"`
      sessions deleted on exit):
  - `<leader>af` / `:NVQuick locate [query]`: locate & jump to file/line
    (direct jump on single match, picker on multiple).
  - `<leader>ae` / `:NVQuick explain`: explain enclosing Treesitter function or
    visual selection in a streaming ephemeral float (`NVClose` registered).
  - `<leader>ar` / `:NVQuick fill [instruction]`: generate replacement code and
    review in a side-by-side diff preview tab (`da` accept in-place, `dr`/`q`
    reject).
- [x] Benchmarked OpenCode session latency for inline autocomplete / next-edit
      suggestions (2026-12-17 against local OpenCode v2.6.1):
  - Session creation: `4–9 ms`.
  - `opencode-go/deepseek-v4.1-flash-fast`: cold TTFT `2860 ms` (`2871 ms`
    total), warm TTFT `419 ms` (`428 ms` total).
  - `opencode-go/muse-ember-1.1`: cold TTFT `1303 ms` (`1314 ms` total), warm
    TTFT `538 ms` (`556 ms` total).
  - `opencode-go/claude-haiku-5-5`: cold TTFT `1011 ms` (`1025 ms` total), warm
    TTFT `1059 ms` (`1079 ms` total).
  - **Decision:** Full OpenCode agent sessions work well for on-demand quick
    workflows (`1–3 s`), but are too slow for keystroke-level ghost-text
    autocomplete (`>400 ms` warm TTFT, `>1000 ms` cold). Deferred inline
    ghost-text autocomplete unless backed by a dedicated lightweight FIM
    endpoint without agent/tool overhead.

---

## Phase 4 — Data Science / R / Jupyter / Plotting

**Goal:** Turn Neovim into a comfortable statistics, regression, and
data-analysis environment with notebook/REPL execution, inline or UI-based
plotting, and internal AI assistant integration to sanity-check analysis and
methodology.

### Notebook & Language Execution

- [ ] Evaluate and configure the core execution stack:
  - **`molten-nvim` + `quarto-nvim` + `jupytext.nvim`** — edit plain-text
    `.qmd`/`.py` or `.ipynb` files, run cells against Jupyter kernels (Python &
    R), and render plots inline via Kitty graphics (`vim.ui.img` / terminal
    graphics).
  - **`R.nvim`** — mature pure-R workflow (REPL, object browser, help viewer,
    data frame inspection).
- [ ] Add as a toggleable language extra (`lua/features/extras.lua` /
      `docs/wiki/extras.md`) so machines that don't need data-science tooling
      stay lightweight.

### Plotting & UI Inspection

- [ ] Integrate inline plot rendering (`matplotlib`, `ggplot2`, etc.) with the
      existing `vim.ui.img` / preview infrastructure.
- [ ] Explore evolving our `jadonwb/render-markdown.nvim` fork (`custom` branch
      — currently providing fixed-width wrapped tables, modal cell navigation,
      and anchored float cell editing) into a broader in-buffer rendering /
      notebook engine (potential rename, e.g., `render-stuff.nvim`):
  - Render `.csv` / `.tsv` files through the same interactive wrapped-table
    engine for in-buffer data inspection, editing, and quick analysis in
    statistics/data-science/ML workflows.
  - Add native inline image and plot rendering once Neovim 0.13 image support
    lands, unifying prose, tables, CSVs, and notebook cell outputs in one buffer
    engine.
- [ ] Explore custom **Volt** UI panels
      ([`lua/plugins/ui/volt.lua`](../lua/plugins/ui/volt.lua)) for interactive
      data inspection:
  - Data frame summary / column stats table.
  - Regression output / diagnostics table.
  - Lightweight terminal sparklines or quick-plot viewer.

### AI-Assisted Analysis

- [ ] Connect the Phase 3 internal Neovim agent so it can inspect active
      notebook/REPL cell outputs, tracebacks, and summary tables to help verify
      statistical assumptions, regression specifications, and interpretation.
