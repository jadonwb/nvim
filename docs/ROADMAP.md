# Roadmap & Planned Enhancements

This document tracks larger planned enhancements and TODO items for
`jadonwb/nvim`. `docs/wiki/` documents the configuration as it currently
behaves; this file tracks upcoming work so it can be picked up cleanly across
sessions.

Phases are ordered so each layer is hardened before the next major feature
lands:

1. **Phase 1 — Cleanup, Hardening & Split/UI Consistency** _(completed)_
2. **Phase 2 — Unified File Navigation/Editing & Preview** _(completed)_
3. **Phase 3 — OpenCode Internal vs. External Separation**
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

## Phase 3 — OpenCode Internal vs. External Separation

**Goal:** Further separate internal Neovim-driven OpenCode sessions from
external long-running agentic sessions, give the internal Neovim agent dedicated
control tools and observability, and add fast in-editor AI workflows.

Current integration lives in `lua/features/opencode/` and is documented in
[`docs/wiki/opencode.md`](wiki/opencode.md) (which already tags internal
sessions with `metadata.origin = "nvim"`).

### Agent & Config Separation (Neovim + chezmoi OpenCode config)

- [ ] Define a dedicated custom **internal Neovim agent** in the chezmoi
      OpenCode config:
  - Exclusively granted access to the Neovim RPC control tools (`nvim` tool).
  - System prompt tuned for fast, editor-native tasks.
- [ ] Decouple **external / heavy agentic sessions** from Neovim control tools
      (or make control opt-in), while preserving the existing snippet/context
      sending workflow (`@path:a-b`, `<leader>ai`, `<leader>aI`, `<leader>ad`).
- [ ] Enhance logging, tracing, and debug inspection for the internal agent and
      RPC bridge (`lua/features/opencode/rpc.lua`, `client.lua`,
      `transcript.lua`) so agent-driven Neovim actions are easy to inspect and
      debug.

### Fast In-Editor AI Workflows

- [ ] Separate quick, ephemeral in-editor actions from the long-lived transcript
      panel:
  - _"Find the file that does X"_ (locate & jump).
  - _"Explain this function"_ (ephemeral float/panel).
  - _"Fill in this function body based on expected behavior and comments"_
    (in-place edit / diff preview).
- [ ] Evaluate OpenCode-powered inline autocomplete / next-edit suggestions:
  - Benchmark latency of a dedicated fast model endpoint vs. routing through a
    full OpenCode session before committing to an implementation.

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
