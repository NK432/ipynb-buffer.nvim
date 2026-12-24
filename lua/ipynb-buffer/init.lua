-- ipynb-buffer.nvim — Jupyter notebooks as plain Python buffers.
--
-- A .ipynb opens as Python with `# %%` cell markers (markdown cells are `# %% [markdown]`
-- with `# `-prefixed lines), so LSP, completion and every normal Vim motion just work.
-- :w writes a regular .ipynb (outputs included). See :help ipynb-buffer.
--
-- Kernels run in a normal Jupyter server (127.0.0.1 + token),
-- started on the first run and reused; see python/bridge.py.
local api = vim.api
local image = require("ipynb-buffer.image")
local M = {}

local ns_cell = api.nvim_create_namespace("ipynb_buffer_cell") -- one mark per cell header (identity)
local ns_out = api.nvim_create_namespace("ipynb_buffer_out") -- output virt_lines, header decorations
local ROOT = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
local BRIDGE = ROOT .. "/python/bridge.py"
local CACHE = vim.fn.stdpath("cache") .. "/ipynb-buffer"

M.defaults = {
  -- buffer-local keys, one per :Ipynb action (see `actions` below); false = not mapped
  keys = {
    run_and_next = "<S-CR>",
    run = "<C-CR>",
    interrupt = "<C-c>",
    next_cell = "]]",
    prev_cell = "[[",
    -- everything else is up to you; docs/keymaps.md has a complete example
    run_all = false,
    output = false,
    restart = false,
    shutdown = false,
    stop = false,
    browser = false,
    json = false,
    env = false,
    format = false,
    add_below = false,
    add_above = false,
    add_markdown_below = false,
    add_markdown_above = false,
  },
  -- Python that runs the kernel. nil: the active environment ($VIRTUAL_ENV, $CONDA_PREFIX), else
  -- python3 on $PATH. Or a path, or function(notebook_path) -> path. :Ipynb env switches it.
  python = nil,
  format = {
    on_save = false,
    fn = nil, -- function(bufnr, lang): own formatter; default: conform.nvim if set up, else LSP / none-ls
  },
  max_output_lines = 12, -- inline output lines per cell (the output pane shows everything)
  highlights = {},       -- e.g. { IpynbHeader = { bg = "#2d3f76", fg = "#ffffff", bold = true } }
  image = { enabled = "auto", scale = 1, max_width = 80, max_height = 18 }, -- plots; sizes in cells
  markdown = true,       -- highlight markdown cells (treesitter markdown parsers)
  math = {               -- LaTeX in markdown cells as images (needs pdflatex + pdftocairo)
    enabled = true,
    cjk_font = "ipxm",   -- CJKutf8 font for non-ASCII text in formulas
  },
}
M.config = vim.deepcopy(M.defaults)

local S = {} -- buf -> state
M._state = S

-- ----------------------------------------------------------------------------- helpers
local function strip_ansi(s) return (s:gsub("\27%[[%d;]*[A-Za-z]", "")) end
local function src_text(s) return type(s) == "table" and table.concat(s) or (s or "") end
local function split(s) return vim.split(s, "\n", { plain = true }) end
local function empty_dict(t) return (type(t) ~= "table" or vim.tbl_isempty(t)) and vim.empty_dict() or t end

--- venvs in the notebook's folder and its parents, nearest first (offered by :Ipynb env)
function M.venvs(path)
  local dir = vim.fn.fnamemodify(path, ":p")
  if vim.fn.isdirectory(dir) == 0 then dir = vim.fn.fnamemodify(dir, ":h") end
  local out = {}
  while dir ~= "/" and dir ~= "" and dir ~= "." do
    local cfgs = { dir .. "/pyvenv.cfg", dir .. "/.venv/pyvenv.cfg" } -- "*" skips dot folders
    vim.list_extend(cfgs, vim.fn.glob(vim.fn.escape(dir, "[]*?{}\\") .. "/*/pyvenv.cfg", true, true))
    for _, cfg in ipairs(cfgs) do
      local py = vim.fn.fnamemodify(cfg, ":h") .. "/bin/python"
      if vim.uv.fs_stat(cfg) and vim.fn.executable(py) == 1 then out[#out + 1] = py end
    end
    dir = vim.fn.fnamemodify(dir, ":h")
  end
  return out
end

--- nearest venv, or nil. The kernel does not use this; it is handy in LSP configs.
function M.venv_python(path) return M.venvs(path)[1] end

--- the environment Neovim was started in
local function active_python()
  for _, env in ipairs({ vim.env.VIRTUAL_ENV or false, vim.env.CONDA_PREFIX or false }) do
    if env and vim.fn.executable(env .. "/bin/python") == 1 then return env .. "/bin/python" end
  end
end

function M.python_for(path)
  local p = M.config.python
  if type(p) == "function" then p = p(path) end
  if p then return vim.fn.expand(p) end
  return active_python() or vim.fn.exepath("python3")
end

local function has_module(py, mod)
  local ok, p = pcall(vim.system, { py, "-c",
    "import importlib.util as u, sys; sys.exit(u.find_spec(sys.argv[1]) is None)", mod })
  return ok and p:wait(10000).code == 0
end

--- Python that runs the Jupyter server: the kernel's own if it has jupyter_server, else the one
--- behind the jupyter-server command on $PATH. The kernel's environment only needs ipykernel.
function M.server_python(py)
  if has_module(py, "jupyter_server") then return py end
  local exe = vim.fn.exepath("jupyter-server")
  if exe == "" then return end
  local bin = vim.fn.fnamemodify(vim.uv.fs_realpath(exe) or exe, ":h")
  local shebang = (vim.fn.readfile(exe, "", 1)[1] or ""):match("^#!(%S*python%S*)")
  for _, p in ipairs({ shebang or bin .. "/python3", bin .. "/python3" }) do
    if vim.fn.executable(p) == 1 and has_module(p, "jupyter_server") then return p end
  end
end

-- ----------------------------------------------------------------------------- cells
--- Parse the buffer into cells: { row (header, 0-based), last (last non-blank row), kind, lines, hdr }
local function parse(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local cells, cur = {}, nil
  for i, l in ipairs(lines) do
    if l:match("^# %%%%") then
      cur = { row = i - 1, hdr = true, lines = {},
              kind = l:match("%[markdown%]") and "markdown" or l:match("%[raw%]") and "raw" or "code" }
      cells[#cells + 1] = cur
    elseif cur then
      cur.lines[#cur.lines + 1] = l
    elseif l:match("%S") then -- code before the first marker
      cur = { row = i - 1, hdr = false, lines = { l }, kind = "code" }
      cells[#cells + 1] = cur
    end
  end
  for _, c in ipairs(cells) do
    while #c.lines > 0 and not c.lines[#c.lines]:match("%S") do table.remove(c.lines) end
    c.last = c.row + #c.lines - (c.hdr and 0 or 1)
  end
  return cells
end

--- per-cell data (outputs, count, id, metadata), keyed by the extmark on the header row
local function data(buf, c)
  local st = S[buf]
  -- a deleted cell's mark collapses onto the next line (often the next header): those are
  -- flagged invalid (invalidate = true) and dropped together with their outputs
  local id
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns_cell, { c.row, 0 }, { c.row, -1 }, { details = true })) do
    if m[4].invalid then
      api.nvim_buf_del_extmark(buf, ns_cell, m[1]); st.cells[m[1]] = nil
    elseif not id then
      id = m[1]
    end
  end
  id = id or api.nvim_buf_set_extmark(buf, ns_cell, c.row, 0, { right_gravity = false, invalidate = true })
  st.cells[id] = st.cells[id] or { outputs = {}, metadata = vim.empty_dict() }
  c.mark = id
  return st.cells[id]
end

--- language of the cell at a row (0-based; default: the cursor): "python", "markdown" or "text"
--- (raw cells). nil outside notebooks. For snippet, completion ... plugins that choose by filetype.
function M.lang(buf, row)
  buf = (buf and buf ~= 0) and buf or api.nvim_get_current_buf()
  if not S[buf] then return end
  row = row or api.nvim_win_get_cursor(0)[1] - 1
  for r = row, 0, -1 do
    local l = api.nvim_buf_get_lines(buf, r, r + 1, false)[1] or ""
    if l:match("^# %%%%") then
      return l:match("%[markdown%]") and "markdown" or l:match("%[raw%]") and "text" or "python"
    end
  end
  return "python"
end

local function cell_at(buf, row)
  local found
  for _, c in ipairs(parse(buf)) do
    if c.row <= row then found = c else break end
  end
  return found
end

-- ----------------------------------------------------------------------------- read / write
local KNOWN = { cell_type = 1, id = 1, metadata = 1, source = 1, outputs = 1, execution_count = 1 }

--- cell source as buffer lines. A line that would read as a cell marker is changed slightly; save()
--- writes the original source back as long as the cell is not edited.
local function to_lines(kind, source)
  return vim.tbl_map(function(l)
    if kind ~= "code" then l = l == "" and "#" or "# " .. l end
    return (l:gsub("^# %%%%", kind == "code" and "#%%%%" or "#  %%%%"))
  end, split(source))
end
local function trimmed(lines) return (table.concat(lines, "\n"):gsub("\n%s*$", "")) end

local function disk_stamp(path)
  local f = vim.uv.fs_stat(path)
  return f and ("%d.%d.%d"):format(f.mtime.sec, f.mtime.nsec, f.size) or nil
end

--- false if the file is not a notebook this plugin can write back; it is then shown as plain text
local function load(buf, path)
  local st = { path = path, cells = {}, nb = nil, pending = {}, seq = 0, imgs = image.pool(), pane_imgs = image.pool(), attachments = {} }
  st.stamp = disk_stamp(path)
  local raw_lines = st.stamp and vim.fn.readfile(path, "b") or {}
  local raw = table.concat(raw_lines, "\n")
  local ok, nb = pcall(vim.json.decode, raw:match("%S") and raw or '{"cells":[]}')
  local why = not ok and "not valid JSON"
    or (type(nb) ~= "table" or type(nb.cells) ~= "table") and "no notebook cells (nbformat 4) in it"
  if why then
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split((raw:gsub("\n$", "")), "\n"))
    vim.notify(("ipynb: %s: %s; opened as plain text"):format(vim.fn.fnamemodify(path, ":~:."), why), vim.log.levels.ERROR)
    return false
  end
  S[buf] = st
  if #nb.cells == 0 then nb.cells = { { cell_type = "code", source = "" } } end
  st.nb = nb

  local lines, heads = {}, {}
  for i, cell in ipairs(nb.cells) do
    if i > 1 then lines[#lines + 1] = "" end
    local kind = cell.cell_type or "code"
    heads[#heads + 1] = { row = #lines, cell = cell }
    lines[#lines + 1] = kind == "code" and "# %%" or ("# %% [" .. kind .. "]")
    vim.list_extend(lines, to_lines(kind, src_text(cell.source)))
  end
  local ul = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1 -- loading is not an undoable change (u must not empty the buffer)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = ul
  for _, h in ipairs(heads) do
    local id = api.nvim_buf_set_extmark(buf, ns_cell, h.row, 0, { right_gravity = false, invalidate = true })
    local cell = h.cell
    local extra = {} -- fields this plugin does not use, e.g. attachments (images pasted into markdown)
    for k, v in pairs(cell) do if not KNOWN[k] then extra[k] = v end end
    local kind, source = cell.cell_type or "code", src_text(cell.source)
    local shown = trimmed(to_lines(kind, source))
    for name, v in pairs(type(cell.attachments) == "table" and cell.attachments or {}) do
      st.attachments[#st.attachments + 1] = { name = name, data = v, shown = shown }
    end
    st.cells[id] = {
      kind = kind, source = source, shown = shown, extra = extra,
      id = cell.id,
      metadata = cell.metadata or vim.empty_dict(),
      outputs = cell.outputs or {},
      count = cell.execution_count ~= vim.NIL and cell.execution_count or nil,
    }
  end
  return true
end

--- a markdown cell that was cut and pasted lost its data: find the images it refers to
local function find_attachments(st, text, have, quiet)
  local out = type(have) == "table" and vim.deepcopy(have) or {}
  for name in text:gmatch("attachment:([^%s%)\"'>]+)") do
    if not out[name] then
      local same, any, n = nil, nil, 0
      for _, a in ipairs(st.attachments) do
        if a.name == name then
          n = n + 1; any = a.data
          if a.shown == text then same = a.data end
        end
      end
      if same or n == 1 then
        out[name] = same or any
      elseif n > 1 and not quiet then
        vim.notify(("ipynb: cannot tell which image %q a moved markdown cell refers to"):format(name), vim.log.levels.WARN)
      end
    end
  end
  return next(out) and out or nil
end

--- target: full path given to :w; bang: :w!
local function save(buf, target, bang)
  local st = S[buf]
  if api.nvim_buf_get_name(buf) == target then st.path = target end -- also after :saveas / :file
  local function done(modified)
    if target == st.path then vim.bo[buf].modified = modified or false end
    api.nvim_echo({ { ('"%s" written'):format(vim.fn.fnamemodify(target, ":~:.")) } }, false, {})
  end
  if target ~= st.path and vim.uv.fs_stat(target) and not bang then
    return vim.notify("ipynb: file exists (add ! to override): " .. target, vim.log.levels.ERROR)
  end
  if not target:match("%.ipynb$") then -- :w script.py
    local ok, err = pcall(vim.fn.writefile, api.nvim_buf_get_lines(buf, 0, -1, false), target)
    if not ok then return vim.notify("ipynb: write failed: " .. err, vim.log.levels.ERROR) end
    return done()
  end
  if target == st.path and st.stamp and not bang then
    local now = disk_stamp(target)
    if now and now ~= st.stamp then
      return vim.notify("ipynb: the file was changed by another program since it was opened. Not written "
        .. "(:w! overwrites it, :e! loads it)", vim.log.levels.ERROR)
    end
  end
  if M.config.format.on_save then require("ipynb-buffer.format").run(buf, st.path, parse(buf), true) end
  local nb = st.nb
  local out, seen = {}, {}
  local cells = parse(buf)
  for i, c in ipairs(cells) do
    local d = data(buf, c)
    local src = {}
    for _, l in ipairs(c.lines) do
      src[#src + 1] = c.kind == "code" and l or (l:gsub("^# ?", ""))
    end
    local s = {}
    for i, l in ipairs(src) do s[i] = i < #src and l .. "\n" or l end
    if d.id and seen[d.id] then d.id = nil end -- ids must be unique (copied cells share them)
    local text = trimmed(c.lines)
    if d.shown == text and d.kind == c.kind then -- not edited: byte for byte what it was
      s = {}
      local orig = split(d.source)
      for j, l in ipairs(orig) do s[j] = j < #orig and l .. "\n" or l end
      if s[#s] == "" then s[#s] = nil end
    end
    local cell = {
      cell_type = c.kind,
      metadata = empty_dict(d.metadata),
      source = s,
    }
    if (nb.nbformat_minor or 5) >= 5 then -- older formats do not allow ids
      d.id = d.id or string.format("%08x", math.random(0, 0x7fffffff))
    end
    cell.id = d.id
    if d.id then seen[d.id] = true end
    if d.kind == c.kind then
      for k, v in pairs(d.extra or {}) do cell[k] = v end
    end
    if c.kind ~= "code" then cell.attachments = find_attachments(st, text, cell.attachments) end
    if c.kind == "code" then
      cell.execution_count = d.count or vim.NIL
      cell.outputs = vim.tbl_map(function(o)
        o = vim.deepcopy(o)
        if o.data then o.data = empty_dict(o.data) end
        if o.output_type ~= "stream" and o.output_type ~= "error" then o.metadata = empty_dict(o.metadata) end
        return o
      end, d.outputs)
    end
    out[#out + 1] = cell
  end
  nb.cells = out
  nb.metadata = empty_dict(nb.metadata)
  nb.nbformat = nb.nbformat or 4
  nb.nbformat_minor = nb.nbformat_minor or 5
  if vim.tbl_isempty(nb.metadata) then
    nb.metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" },
                    language_info = { name = "python" } }
  end
  local ok, err = pcall(vim.fn.writefile, split(vim.json.encode(nb, { indent = " ", sort_keys = true })), target)
  if not ok then vim.notify("ipynb: write failed: " .. err, vim.log.levels.ERROR); return end
  if target == st.path then st.stamp = disk_stamp(target) end
  done()
end

-- ----------------------------------------------------------------------------- rendering
local function out_lines(o)
  -- returns list of {text, hl} lines and an optional png path
  local t = o.output_type
  if t == "stream" then
    return vim.tbl_map(function(l) return { l, o.name == "stderr" and "IpynbStderr" or "IpynbOut" } end,
      split((strip_ansi(src_text(o.text)):gsub("\n$", ""))))
  elseif t == "error" then
    local r = { { o.ename .. ": " .. o.evalue, "IpynbError" } }
    local tb = o.traceback or {}
    for i = math.max(1, #tb - 2), #tb - 1 do
      for _, l in ipairs(split(strip_ansi(tb[i]))) do r[#r + 1] = { l, "IpynbErrorDim" } end
    end
    return r
  else
    local d = o.data or {}
    if d["image/png"] then
      local b64 = src_text(d["image/png"]):gsub("%s", "")
      vim.fn.mkdir(CACHE, "p")
      local f = ("%s/%s.png"):format(CACHE, vim.fn.sha256(b64):sub(1, 16))
      if not vim.uv.fs_stat(f) then
        local fd = assert(io.open(f, "wb")); fd:write(vim.base64.decode(b64)); fd:close()
      end
      return {}, f
    end
    local txt = d["text/plain"] and strip_ansi(src_text(d["text/plain"])) or ("<" .. table.concat(vim.tbl_keys(d), ", ") .. ">")
    return vim.tbl_map(function(l) return { l, "IpynbOut" } end, split(txt))
  end
end

local render_pane

--- widest image that fits next to the sign and number columns
local function image_width(buf)
  local info = vim.fn.getwininfo(vim.fn.bufwinid(buf))[1]
  return math.max(1, math.min(M.config.image.max_width, info and info.width - info.textoff or 80))
end

local STATUS_HL = { running = "IpynbRunning", queued = "IpynbQueued", ok = "IpynbOk", error = "IpynbError", stopped = "IpynbQueued" }
--- running | queued | ok | error | stopped (interrupted / kernel died) | nil (not run this session)
local function status(d)
  if d.running then return "running" elseif d.queued then return "queued" end
  for _, o in ipairs(d.outputs or {}) do
    if o.output_type == "error" then return o.ename == "KeyboardInterrupt" and "stopped" or "error" end
  end
  return d.result
end
local function fmt_dur(t)
  if t < 60 then return ("%.1fs"):format(t) end
  return ("%dm%02ds"):format(math.floor(t / 60), math.floor(t % 60))
end

local function render(buf)
  local st = S[buf]
  if not st or not api.nvim_buf_is_valid(buf) then return end
  api.nvim_buf_clear_namespace(buf, ns_out, 0, -1)
  local images = image.supported()
  local cells = parse(buf)
  if M.config.markdown or M.config.math.enabled then
    local maths = require("ipynb-buffer.markdown").render(buf, cells)
    if M.config.math.enabled then require("ipynb-buffer.math").update(buf, st, maths) end
  end
  for i, c in ipairs(cells) do
    local d = data(buf, c)
    if not d.kind then -- new or just pasted: take over its images now, before the text is edited
      d.kind = c.kind
      if c.kind ~= "code" then d.extra = { attachments = find_attachments(st, trimmed(c.lines), nil, true) } end
    end
    -- status bar down the left edge of the whole cell (VS Code style)
    local bar = c.kind == "code" and STATUS_HL[status(d)] or "IpynbBarIdle"
    for r = c.row, c.last do
      api.nvim_buf_set_extmark(buf, ns_out, r, 0, { sign_text = "▎", sign_hl_group = bar or "IpynbBarIdle", priority = 5 })
    end
    -- header: subtle line + execution state at the end
    if c.hdr then
      local tag = {}
      if c.kind ~= "code" then
        tag = { { " " .. c.kind .. " ", "IpynbCount" } }
      else  -- like VS Code: status icon + duration, then [n]
        local s = status(d)
        local t = d.running and d.t0 and (vim.uv.hrtime() - d.t0) / 1e9 or d.dur
        local icon = ({ running = "◐ ", queued = "○ queued", ok = "✓ ", error = "✗ ", stopped = "■ " })[s]
        if icon then tag[#tag + 1] = { " " .. icon .. (t and fmt_dur(t) or ""), STATUS_HL[s] } end
        if d.count then tag[#tag + 1] = { (" [%d] "):format(d.count), "IpynbCount" } end
        if #tag == 0 then tag = nil end
      end
      local band = c.kind == "markdown" and "IpynbHeaderMarkdown" or "IpynbHeader"
      api.nvim_buf_set_extmark(buf, ns_out, c.row, 0, {
        line_hl_group = band, virt_text = tag, virt_text_pos = "right_align", hl_mode = "combine",
      })
      -- the text itself: over the comment colour and italics of the Python highlighting
      api.nvim_buf_set_extmark(buf, ns_out, c.row, 0, { end_row = c.row + 1, hl_group = band, priority = 200, strict = false })
      api.nvim_buf_set_extmark(buf, ns_out, c.row, 0, {  -- cell number after "# %%"
        virt_text = { { ("  %d/%d"):format(i, #cells), "IpynbCount" } }, virt_text_pos = "eol", hl_mode = "combine",
      })
    end
    if c.kind == "code" and #d.outputs > 0 then
      local vl, n, total = {}, 0, 0
      for _, o in ipairs(d.outputs) do
        local ls, png = out_lines(o)
        local w, h
        if png and images then w, h = image.fit(png, image_width(buf), M.config.image.max_height) end
        local img = w and st.imgs:get(png, w, h)
        if img then
          for _, row in ipairs(image.rows(img)) do vl[#vl + 1] = { { row, img.hl } } end
        elseif png then
          ls = { { "[image]", "IpynbGutter" } }
        end
        for _, l in ipairs(ls) do
          total = total + 1
          if n < M.config.max_output_lines then
            n = n + 1
            vl[#vl + 1] = { { n == 1 and "  ╰─ " or "     ", "IpynbGutter" }, { l[1], l[2] } }
          end
        end
      end
      if total > n then
        vl[#vl + 1] = { { "     ", "IpynbGutter" }, { ("… %d more lines  (%s)"):format(total - n, M.config.keys.output or ":Ipynb output"), "IpynbGutter" } }
      end
      if #vl > 0 then
        api.nvim_buf_set_extmark(buf, ns_out, c.last, 0, { virt_lines = vl })
      end
    end
  end
  st.imgs:commit()
  render_pane(buf)
end

-- output pane: a normal (read-only) buffer with every cell's full output
render_pane = function(buf)
  local st = S[buf]
  if not st.pane or not api.nvim_buf_is_valid(st.pane) or vim.fn.bufwinid(st.pane) == -1 then return end
  local images = image.supported()
  local pane = vim.fn.getwininfo(vim.fn.bufwinid(st.pane))[1]
  local lines, marks, pics = {}, {}, {}
  local cells = parse(buf)
  for i, c in ipairs(cells) do
    local d = data(buf, c)
    if c.kind == "code" and #d.outputs > 0 then
      local first = vim.fn.strcharpart(c.lines[1] or "", 0, 40)
      marks[#marks + 1] = { row = #lines, cell_row = c.row, count = d.count }
      lines[#lines + 1] = ("%d/%d  %s"):format(i, #cells, first) -- numbered like the notebook
      for _, o in ipairs(d.outputs) do
        local ls, png = out_lines(o)
        local w, h
        if png and images then w, h = image.fit(png, pane.width - pane.textoff, math.max(5, pane.height - 2)) end
        if w then -- drawn below the last line so far
          pics[#pics + 1] = { png = png, row = #lines - 1, w = w, h = h }
        elseif png then
          lines[#lines + 1] = "[image] " .. png
        end
        for _, l in ipairs(ls) do lines[#lines + 1] = l[1] end
      end
      lines[#lines + 1] = ""
    end
  end
  if #lines == 0 then lines = { "(no output yet)" } end
  st.pane_marks = marks
  -- called on every redraw (once a second while a cell runs): leave the pane alone if nothing changed
  if vim.deep_equal({ lines, pics, marks }, st.pane_shown) then return end
  st.pane_shown = { lines, pics, marks }
  vim.bo[st.pane].modifiable = true
  api.nvim_buf_set_lines(st.pane, 0, -1, false, lines)
  vim.bo[st.pane].modifiable = false
  api.nvim_buf_clear_namespace(st.pane, ns_out, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(st.pane, ns_out, m.row, 0, {
      line_hl_group = "IpynbHeader", hl_mode = "combine", virt_text_pos = "right_align",
      virt_text = m.count and { { (" [%d] "):format(m.count), "IpynbCount" } } or nil,
    })
  end
  local below = {} -- row -> virtual lines
  for _, pic in ipairs(pics) do
    local img = st.pane_imgs:get(pic.png, pic.w, pic.h)
    local vl = below[pic.row] or {}
    for _, row in ipairs(img and image.rows(img) or {}) do vl[#vl + 1] = { { row, img.hl } } end
    below[pic.row] = vl
  end
  for row, vl in pairs(below) do api.nvim_buf_set_extmark(st.pane, ns_out, row, 0, { virt_lines = vl }) end
  st.pane_imgs:commit()
end

local function follow_pane(buf)
  local st = S[buf]
  if not (st.pane and st.pane_marks) then return end
  local win = vim.fn.bufwinid(st.pane)
  if win == -1 then return end
  local c = cell_at(buf, api.nvim_win_get_cursor(0)[1] - 1)
  if not c then return end
  for _, m in ipairs(st.pane_marks) do
    if m.cell_row == c.row then
      api.nvim_win_set_cursor(win, { m.row + 1, 0 })
      api.nvim_win_call(win, function() vim.cmd("normal! zt") end)
      return
    end
  end
end

function M.toggle_pane()
  local buf = api.nvim_get_current_buf()
  local st = S[buf]; if not st then return end
  if st.pane and vim.fn.bufwinid(st.pane) ~= -1 then
    api.nvim_win_close(vim.fn.bufwinid(st.pane), true)
    st.pane_imgs:clear(); st.pane_shown = nil
    return
  end
  if not (st.pane and api.nvim_buf_is_valid(st.pane)) then
    st.pane = api.nvim_create_buf(false, true)
    api.nvim_buf_set_name(st.pane, "ipynb-output://" .. vim.fn.fnamemodify(st.path, ":t"))
    vim.bo[st.pane].filetype = "ipynb-output"
  end
  local cur = api.nvim_get_current_win()
  vim.cmd("botright vsplit"); api.nvim_win_set_buf(0, st.pane)
  api.nvim_win_set_width(0, math.floor(vim.o.columns * 0.38))
  vim.wo.number, vim.wo.relativenumber, vim.wo.wrap, vim.wo.signcolumn = false, false, true, "no"
  api.nvim_set_current_win(cur)
  render_pane(buf); follow_pane(buf)
end

-- ----------------------------------------------------------------------------- kernel
local function on_msg(buf, msg)
  local st = S[buf]
  if not st then return end
  if msg.ev == "ready" then
    st.ready = true
    if msg.url then st.url = msg.url end
    vim.notify("ipynb: kernel ready (" .. vim.fn.fnamemodify(st.python, ":~") .. ") · :Ipynb browser opens it in JupyterLab")
    return
  elseif msg.ev == "stopped" then
    vim.notify("ipynb: " .. (msg.msg or "kernel shut down")); return
  elseif msg.ev == "fatal" then
    vim.notify("ipynb: " .. msg.msg, vim.log.levels.ERROR); return
  end
  local d = st.pending[msg.id]
  if not d then return end
  if msg.ev == "count" then
    d.count = msg.n; d.queued = nil; d.running = true; d.t0 = vim.uv.hrtime(); d.result = nil
  elseif msg.ev == "clear" then
    d.outputs = {}
  elseif msg.ev == "out" then
    local o, last = msg.output, d.outputs[#d.outputs]
    if o.output_type == "stream" and last and last.output_type == "stream" and last.name == o.name then
      last.text = src_text(last.text) .. o.text
    else
      d.outputs[#d.outputs + 1] = o
    end
  elseif msg.ev == "done" then
    if d.t0 then d.dur = (vim.uv.hrtime() - d.t0) / 1e9 end
    d.running, d.queued, d.result = nil, nil, "ok"
    st.pending[msg.id] = nil
  end
  vim.bo[buf].modified = true
  render(buf)
end

local function start(buf)
  local st = S[buf]
  if st.job then return true end
  st.python = st.python or M.python_for(st.path)
  local where = vim.fn.fnamemodify(st.python, ":~")
  local function fail(msg)
    for _, d in pairs(st.pending) do d.queued = nil end
    st.pending = {}
    vim.notify("ipynb: " .. msg, vim.log.levels.ERROR)
    return false
  end
  if st.python == "" then return fail("no python3 found") end
  if not has_module(st.python, "ipykernel") then
    return fail(("no ipykernel in %s\nactivate the right environment before starting Neovim, choose one with :Ipynb env, or install it: %s -m pip install ipykernel"):format(where, st.python))
  end
  local server = M.server_python(st.python)
  if not server then
    return fail(("no Jupyter server: neither %s nor $PATH has jupyter-server (install jupyterlab in one of them)"):format(where))
  end
  st.server_python = server
  local dir = vim.fn.fnamemodify(st.path, ":p:h")
  local partial = ""
  st.job = vim.fn.jobstart({ server, BRIDGE, st.path, st.python }, {
    cwd = dir,
    on_stdout = function(_, chunk)
      chunk[1] = partial .. chunk[1]
      partial = table.remove(chunk)
      for _, line in ipairs(chunk) do
        local ok, msg = pcall(vim.json.decode, line)
        if ok then vim.schedule(function() on_msg(buf, msg) end) end
      end
    end,
    on_stderr = function(_, chunk)
      local s = table.concat(chunk, "\n")
      if s:match("Traceback") or s:match("Error") then
        vim.schedule(function() vim.notify("ipynb bridge: " .. s, vim.log.levels.WARN) end)
      end
    end,
    on_exit = function(id)
      vim.schedule(function()
        if not S[buf] or st.job ~= id then return end -- replaced after :Ipynb env
        st.job, st.ready = nil, nil
        for _, d in pairs(st.pending) do d.result = d.running and "stopped" or nil; d.running, d.queued = nil, nil end
        st.pending = {}
        if api.nvim_buf_is_valid(buf) then render(buf) end
      end)
    end,
  })
  if st.job <= 0 then
    st.job = nil; vim.notify("ipynb: could not start " .. server, vim.log.levels.ERROR); return false
  end
  vim.notify("ipynb: connecting to Jupyter server…")
  return true
end

local function send(buf, obj)
  local st = S[buf]
  if not start(buf) then return end
  vim.fn.chansend(st.job, vim.json.encode(obj) .. "\n")
end

-- redraw once a second while something runs, so the elapsed time counts up
local function ensure_ticker(buf)
  local st = S[buf]
  if st.ticker then return end
  st.ticker = vim.uv.new_timer()
  st.ticker:start(1000, 1000, vim.schedule_wrap(function()
    if S[buf] and api.nvim_buf_is_valid(buf) and next(st.pending) then return render(buf) end
    if st.ticker then st.ticker:stop(); st.ticker:close(); st.ticker = nil end
  end))
end

local function run(buf, c)
  if c.kind ~= "code" then return end
  local d = data(buf, c)
  local code = table.concat(c.lines, "\n")
  d.outputs = {}
  if not code:match("%S") then d.count = nil; render(buf); return end
  local st = S[buf]
  st.seq = st.seq + 1
  st.pending[st.seq] = d
  d.queued = true; d.result, d.dur, d.t0 = nil, nil, nil
  ensure_ticker(buf)
  send(buf, { op = "exec", id = st.seq, code = code })
  render(buf)
end

-- ----------------------------------------------------------------------------- actions
function M.run_cell(advance)
  local buf = api.nvim_get_current_buf()
  if vim.fn.mode():match("^i") then vim.cmd("stopinsert") end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local c = cell_at(buf, row); if not c then return end
  run(buf, c)
  if not advance then return end
  for _, n in ipairs(parse(buf)) do
    if n.row > c.row then api.nvim_win_set_cursor(0, { n.row + 2 > api.nvim_buf_line_count(buf) and n.row + 1 or n.row + 2, 0 }); return end
  end
  local last = api.nvim_buf_line_count(buf)
  api.nvim_buf_set_lines(buf, last, last, false, { "", "# %%", "" })
  api.nvim_win_set_cursor(0, { last + 3, 0 })
end

--- insert an empty cell next to the one under the cursor and move into it
--- @param where "below"|"above"
--- @param kind? "code"|"markdown"
function M.add_cell(where, kind)
  local buf = api.nvim_get_current_buf()
  if not S[buf] then return end
  if vim.fn.mode():match("^i") then vim.cmd("stopinsert") end
  local hdr = kind == "markdown" and "# %% [markdown]" or "# %%"
  local body = kind == "markdown" and "# " or ""
  local c = cell_at(buf, api.nvim_win_get_cursor(0)[1] - 1)
  local at, lines, cur
  if not c then -- empty buffer, or above the first cell
    at, lines, cur = 0, { hdr, body, "" }, 2
  elseif where == "above" then
    -- code before the first marker needs its own marker, or it would join the new cell
    at, lines, cur = c.row, { hdr, body, "", not c.hdr and "# %%" or nil }, c.row + 2
  else
    at, lines, cur = c.last + 1, { "", hdr, body }, c.last + 4
  end
  api.nvim_buf_set_lines(buf, at, at, false, lines)
  api.nvim_win_set_cursor(0, { cur, #body })
end

function M.run_all()
  local buf = api.nvim_get_current_buf()
  if not (S[buf] and start(buf)) then return end
  for _, c in ipairs(parse(buf)) do run(buf, c) end
end

function M.restart()
  local buf = api.nvim_get_current_buf(); local st = S[buf]
  if not st.job then return start(buf) end
  for _, d in pairs(st.pending) do d.result = d.running and "stopped" or nil; d.running, d.queued = nil, nil end
  st.pending = {}
  send(buf, { op = "restart" }); vim.notify("ipynb: restarting kernel…"); render(buf)
end

function M.browser()
  local st = S[api.nvim_get_current_buf()]
  if not (st and st.url) then return vim.notify("ipynb: run a cell first (the kernel is not started)") end
  vim.ui.open(st.url)
end

--- shut down this notebook's kernel (the server keeps running for other notebooks)
function M.shutdown()
  local buf = api.nvim_get_current_buf(); local st = S[buf]
  if not (st and st.job) then return vim.notify("ipynb: no kernel running for this notebook") end
  send(buf, { op = "shutdown" })
end

--- stop this venv's Jupyter server (every kernel on it)
function M.stop_server()
  local buf = api.nvim_get_current_buf(); local st = S[buf]
  if not st then return end
  local py = st.server_python or M.server_python(st.python or M.python_for(st.path))
  if not py then return vim.notify("ipynb: no server running") end
  for _, o in pairs(S) do if o.job then pcall(vim.fn.jobstop, o.job) end end
  vim.fn.jobstart({ py, BRIDGE, "--stop", st.path }, {
    on_stdout = function(_, chunk)
      for _, l in ipairs(chunk) do
        local ok, m = pcall(vim.json.decode, l)
        if ok and m.ev == "stopped" then
          vim.schedule(function() vim.notify("ipynb: " .. (m.msg or "Jupyter server stopped")) end)
        end
      end
    end,
  })
end

--- run this notebook with another Python (a running kernel is replaced; not remembered)
function M.set_python(py)
  local buf = api.nvim_get_current_buf(); local st = S[buf]
  if not st then return end
  py = vim.fn.expand(py)
  if vim.fn.isdirectory(py) == 1 then py = py .. "/bin/python" end
  if vim.fn.executable(py) == 0 then return vim.notify("ipynb: not a Python: " .. py, vim.log.levels.ERROR) end
  local old = st.job
  if old and py == st.python then return end
  st.python = py
  if not old then return vim.notify("ipynb: using " .. vim.fn.fnamemodify(py, ":~")) end
  for _, d in pairs(st.pending) do d.result = d.running and "stopped" or nil; d.running, d.queued = nil, nil end
  st.pending, st.job, st.ready = {}, nil, nil
  pcall(vim.fn.jobstop, old)
  start(buf) -- the bridge switches the session to the new kernel, which shuts the old one down
  render(buf)
end

--- every environment a kernel was started in so far, latest first. The bridge writes a kernelspec for
--- each one at every start, so those files are the history.
local function used_pythons()
  local state = vim.env.XDG_STATE_HOME
  local dir = (state and state ~= "" and state or vim.fn.expand("~/.local/state")) .. "/ipynb-buffer.nvim/jupyter/kernels"
  local found = {}
  for name in vim.fs.dir(dir) do
    local file = dir .. "/" .. name .. "/kernel.json"
    local stat = vim.uv.fs_stat(file)
    local ok, spec = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(file), "\n")) end)
    local py = stat and ok and type(spec) == "table" and type(spec.argv) == "table" and spec.argv[1]
    if type(py) == "string" and vim.fn.executable(py) == 1 then found[#found + 1] = { py = py, time = stat.mtime.sec } end
  end
  table.sort(found, function(a, b) return a.time > b.time end)
  return vim.tbl_map(function(f) return f.py end, found)
end

--- popup: choose the environment for this notebook
function M.select_env()
  local st = S[api.nvim_get_current_buf()]
  if not st then return end
  local current = st.python or M.python_for(st.path)
  local items, seen = {}, {}
  local function add(py, note)
    if py and py ~= "" and not seen[py] then
      seen[py] = true; items[#items + 1] = { py = py, note = note }
    end
  end
  add(current, "current")
  add(active_python(), "active")
  for _, py in ipairs(used_pythons()) do add(py, "used before") end
  for _, py in ipairs(M.venvs(st.path)) do add(py) end
  add(vim.fn.exepath("python3"), "$PATH")
  items[#items + 1] = { other = true }
  vim.ui.select(items, {
    prompt = "Python environment",
    format_item = function(i)
      if i.other then return "Enter a path…" end
      return vim.fn.fnamemodify(i.py:gsub("/bin/python$", ""), ":~") .. (i.note and "  (" .. i.note .. ")" or "")
    end,
  }, function(i)
    if not i then return end
    if i.py then return M.set_python(i.py) end
    vim.ui.input({ prompt = "venv folder or python: ", completion = "file" }, function(p)
      if p and p ~= "" then M.set_python(p) end
    end)
  end)
end

function M.format()
  local buf = api.nvim_get_current_buf()
  if S[buf] then require("ipynb-buffer.format").run(buf, S[buf].path, parse(buf)) end
end

function M.interrupt()
  local buf = api.nvim_get_current_buf()
  if S[buf] and S[buf].job then send(buf, { op = "interrupt" }) end
end

function M.jump(dir)
  local buf = api.nvim_get_current_buf()
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local cells = parse(buf)
  if dir > 0 then
    for _, c in ipairs(cells) do if c.row > row then return api.nvim_win_set_cursor(0, { c.row + 1, 0 }) end end
  else
    for i = #cells, 1, -1 do if cells[i].row < row then return api.nvim_win_set_cursor(0, { cells[i].row + 1, 0 }) end end
  end
end

-- ----------------------------------------------------------------------------- the file as JSON
local function to_json_row(lines, n) -- line of the n-th cell in indented JSON (as Jupyter and this plugin write it)
  for i, l in ipairs(lines) do
    if l:match('^%s*"cell_type":') then
      n = n - 1
      if n == 0 then return i end
    end
  end
end

local kept = {} -- path -> the environment in use, while the file is shown as JSON
--- switch between the notebook and the file itself, as JSON with Neovim's own reading and writing
function M.toggle_json()
  local buf = api.nvim_get_current_buf()
  local st, path = S[buf], api.nvim_buf_get_name(buf)
  local function no(msg) vim.notify("ipynb: " .. msg, vim.log.levels.WARN) end
  if vim.bo[buf].modified or not vim.uv.fs_stat(path) then return no("save first (:w), then switch") end
  local row, nth = api.nvim_win_get_cursor(0)[1], 0
  if st then
    for _, d in pairs(st.cells) do if d.running or d.queued then return no("cells are still running") end end
    for _, c in ipairs(parse(buf)) do if c.row < row then nth = nth + 1 end end
  else
    local ok, nb = pcall(vim.json.decode, table.concat(vim.fn.readfile(path, "b"), "\n"))
    if not ok then return no("not valid JSON: " .. nb) end
    if type(nb) ~= "table" or type(nb.cells) ~= "table" then return no("no notebook cells (nbformat 4) in it") end
    for _, l in ipairs(api.nvim_buf_get_lines(buf, 0, row, false)) do
      if l:match('^%s*"cell_type":') then nth = nth + 1 end
    end
  end
  if st then kept[path] = { python = st.python, server_python = st.server_python } end
  -- a new buffer: keys, decorations and language servers of the other view go with the old one
  local wins, tmp = vim.fn.win_findbuf(buf), api.nvim_create_buf(false, true)
  for _, w in ipairs(wins) do api.nvim_win_set_buf(w, tmp) end
  api.nvim_buf_delete(buf, { force = true })
  M._as_json = st ~= nil
  vim.cmd("keepalt edit " .. vim.fn.fnameescape(path))
  M._as_json = nil
  local new = api.nvim_get_current_buf()
  for _, w in ipairs(wins) do if api.nvim_win_is_valid(w) then api.nvim_win_set_buf(w, new) end end
  if api.nvim_buf_is_valid(tmp) and tmp ~= new then api.nvim_buf_delete(tmp, { force = true }) end
  local to
  if st then
    to = to_json_row(api.nvim_buf_get_lines(new, 0, -1, false), nth)
  else
    if S[new] and kept[path] then
      S[new].python, S[new].server_python = kept[path].python, kept[path].server_python
      kept[path] = nil
    end
    local c = parse(new)[math.max(1, nth)]
    to = c and c.row + 1
  end
  if to then api.nvim_win_set_cursor(0, { to, 0 }); vim.cmd("normal! zz") end
end

-- ----------------------------------------------------------------------------- setup
local ours = {} -- highlight group -> definition we gave it
local function hl()
  local function get(n) return api.nvim_get_hl(0, { name = n, link = false }) end
  local dark = vim.o.background == "dark"
  local normal = get("Normal")
  local fg = normal.fg or (dark and 0xd0d0d0 or 0x303030)
  local bg = normal.bg or (dark and 0x1a1b26 or 0xf5f5f5) -- none with a transparent background
  local function blend(a, b, t) -- t of a over b
    local c = 0
    for _, m in ipairs({ 0x10000, 0x100, 1 }) do
      local x, y = math.floor(a / m) % 256, math.floor(b / m) % 256
      c = c + math.floor(x * t + y * (1 - t) + 0.5) * m
    end
    return c
  end
  -- Own colours for the cell headers. CursorLine would be the obvious one to link to, but themes and
  -- transparency plugins often clear it.
  local function band(from)
    local accent = get(from).fg or fg
    return { bg = blend(accent, bg, 0.25), fg = blend(accent, fg, 0.6), bold = true, nocombine = true }
  end
  local groups = {
    IpynbHeader = band("Function"),
    IpynbHeaderMarkdown = band("String"),
    IpynbCount = { fg = blend(fg, bg, 0.7) },
    IpynbMarkdown = { fg = normal.fg, nocombine = true }, -- drop the comment colour / italics underneath
    IpynbOut = { link = "Normal" },
    IpynbGutter = { link = "Comment" },
    IpynbStderr = { link = "DiagnosticWarn" },
    IpynbError = { link = "DiagnosticError" },
    IpynbErrorDim = { link = "Comment" },
    IpynbRunning = { link = "DiagnosticWarn" },
    IpynbQueued = { link = "DiagnosticHint" },
    IpynbOk = { link = "DiagnosticOk" },
    IpynbBarIdle = { link = "NonText" },
  }
  for name, def in pairs(groups) do
    local user = M.config.highlights[name]
    local cur = api.nvim_get_hl(0, { name = name })
    -- leave a group alone when the colour scheme or the user's config defined it
    if user or vim.tbl_isempty(cur) or vim.deep_equal(cur, ours[name]) then
      api.nvim_set_hl(0, name, user or def)
      ours[name] = api.nvim_get_hl(0, { name = name })
    end
  end
end

-- every action: :Ipynb <name>, and a key when keys.<name> is set
local actions = {
  { "run_and_next", "run cell, go to next", function() M.run_cell(true) end, mode = { "n", "i" } },
  { "run", "run cell", function() M.run_cell(false) end, mode = { "n", "i" } },
  { "run_all", "run all cells", function() M.run_all() end },
  { "interrupt", "interrupt", function() M.interrupt() end },
  { "next_cell", "next cell", function() M.jump(1) end, mode = { "n", "x", "o" } },
  { "prev_cell", "previous cell", function() M.jump(-1) end, mode = { "n", "x", "o" } },
  { "output", "toggle output pane", function() M.toggle_pane() end },
  { "add_below", "add cell below", function() M.add_cell("below") end },
  { "add_above", "add cell above", function() M.add_cell("above") end },
  { "add_markdown_below", "add markdown cell below", function() M.add_cell("below", "markdown") end },
  { "add_markdown_above", "add markdown cell above", function() M.add_cell("above", "markdown") end },
  { "format", "format cells", function() M.format() end },
  { "env", "choose environment", function() M.select_env() end },
  { "restart", "restart kernel", function() M.restart() end },
  { "shutdown", "shut down this notebook's kernel", function() M.shutdown() end },
  { "stop", "stop the Jupyter server (all kernels)", function() M.stop_server() end },
  { "browser", "open in JupyterLab", function() M.browser() end },
  { "json", "switch between notebook and JSON", function() M.toggle_json() end },
}
local commands = {}
for _, a in ipairs(actions) do commands[a[1]] = a[3] end

local function teardown(buf)
  local st = S[buf]
  S[buf] = nil
  if not st then return end
  if st.job then pcall(vim.fn.jobstop, st.job) end
  st.imgs:clear(); st.pane_imgs:clear()
  require("ipynb-buffer.math").close(st)
  if st.pane and api.nvim_buf_is_valid(st.pane) then pcall(api.nvim_buf_delete, st.pane, { force = true }) end
  if st.ticker then st.ticker:stop(); st.ticker:close() end
end

local function attach(buf)
  for _, a in ipairs(actions) do
    local key = M.config.keys[a[1]]
    if key then vim.keymap.set(a.mode or "n", key, a[3], { buffer = buf, silent = true, desc = "ipynb: " .. a[2] }) end
  end

  local g = api.nvim_create_augroup("ipynb_buffer_" .. buf, { clear = true })
  local timer = vim.uv.new_timer()
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { group = g, buffer = buf, callback = function()
    timer:stop()
    timer:start(120, 0, vim.schedule_wrap(function() if api.nvim_buf_is_valid(buf) then render(buf) end end))
  end })
  api.nvim_create_autocmd("CursorHold", { group = g, buffer = buf, callback = function() follow_pane(buf) end })
  -- image sizes depend on the window
  api.nvim_create_autocmd("WinResized", { group = g, callback = function() if S[buf] then render(buf) end end })
  -- markdown cells hide "# " and markup except on the cursor line
  local function conceal() vim.opt_local.conceallevel = 2; vim.opt_local.concealcursor = "" end
  api.nvim_create_autocmd("BufWinEnter", { group = g, buffer = buf, callback = conceal })
  if api.nvim_get_current_buf() == buf then conceal() end
  -- in markdown cells <CR> / o / O continue the "# " prefix; code cells keep the normal formatoptions
  local fo = vim.bo[buf].formatoptions
  api.nvim_create_autocmd({ "BufEnter", "CursorMoved", "CursorMovedI" }, { group = g, buffer = buf, callback = function()
    local l = vim.fn.search("^# %%", "bcnW")
    local md = l > 0 and vim.fn.getline(l):match("%[markdown%]")
    local want = md and (fo:gsub("[ro]", "") .. "ro") or fo
    if vim.bo[buf].formatoptions ~= want then vim.bo[buf].formatoptions = want end
    -- gq wraps markdown with the built-in formatter; an LSP formatexpr would format it as Python
    if not S[buf] then return end
    local fex = vim.bo[buf].formatexpr
    if md and fex ~= "" then
      S[buf].fex = fex; vim.bo[buf].formatexpr = ""
    elseif not md and fex == "" and S[buf].fex then
      vim.bo[buf].formatexpr = S[buf].fex; S[buf].fex = nil
    end
  end })
  local prefix = require("ipynb-buffer.prefix")
  prefix.attach(buf)
  api.nvim_create_autocmd({ "InsertLeave", "TextChanged" }, { group = g, buffer = buf, callback = function()
    if S[buf] then prefix.fix(buf, parse(buf)) end
  end })
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "ModeChanged" }, { group = g, buffer = buf, callback = function()
    if S[buf] and M.config.math.enabled then require("ipynb-buffer.math").cursor(buf, S[buf]) end
  end })
  api.nvim_create_autocmd("BufWinEnter", { group = g, buffer = buf, callback = vim.schedule_wrap(function()
    if S[buf] then render(buf) end
  end) })
  api.nvim_create_autocmd("BufWriteCmd", { group = g, buffer = buf, callback = function(ev)
    save(buf, vim.fn.fnamemodify(ev.file, ":p"), vim.v.cmdbang == 1)
  end })
  api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, { group = g, buffer = buf, callback = function()
    teardown(buf); timer:stop()
  end })
  render(buf)
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  hl()
  local g = api.nvim_create_augroup("ipynb-buffer", { clear = true })
  api.nvim_create_autocmd("ColorScheme", { group = g, callback = hl })
  api.nvim_create_autocmd("BufReadCmd", { group = g, pattern = "*.ipynb", callback = function(ev)
    local buf = ev.buf
    if M._as_json or vim.b[buf].ipynb_json then return end -- read below
    teardown(buf) -- :e on an open notebook
    pcall(api.nvim_del_augroup_by_name, "ipynb_buffer_" .. buf)
    if not load(buf, vim.fn.fnamemodify(ev.file, ":p")) then
      vim.bo[buf].filetype = "json"; vim.bo[buf].modified = false
      vim.bo[buf].readonly = true -- not utf-8 or damaged: only :w! writes
      return
    end
    -- buftype stays "" (LSP skips special buffers); BufWriteCmd still handles :w
    -- BufReadCmd replaces the normal read, so fire BufReadPost ourselves (lazy-loaded LSP etc.)
    api.nvim_exec_autocmds("BufReadPost", { buffer = buf, modeline = false })
    vim.bo[buf].filetype = "python"
    vim.bo[buf].modified = false
    attach(buf)
  end })
  api.nvim_create_autocmd("BufReadCmd", { group = g, pattern = "*.ipynb", nested = true, callback = function(ev)
    if not (M._as_json or vim.b[ev.buf].ipynb_json) then return end
    vim.b[ev.buf].ipynb_json = true -- so that :e stays JSON
    local ignore = vim.o.eventignore
    vim.opt.eventignore:append("BufReadCmd")
    local ok, err = pcall(vim.cmd, "edit" .. (vim.v.cmdbang == 1 and "!" or ""))
    vim.o.eventignore = ignore
    if not ok then return vim.notify("ipynb: " .. err, vim.log.levels.ERROR) end
    if vim.bo[ev.buf].filetype == "" then vim.bo[ev.buf].filetype = "json" end
    local key = M.config.keys.json
    if key then vim.keymap.set("n", key, M.toggle_json, { buffer = ev.buf, silent = true, desc = "ipynb: back to the notebook" }) end
  end })
  api.nvim_create_autocmd("BufNewFile", { group = g, pattern = "*.ipynb", callback = function(ev)
    load(ev.buf, vim.fn.fnamemodify(ev.file, ":p"))
    -- buftype stays "" (LSP skips special buffers); BufWriteCmd still handles :w
    vim.bo[ev.buf].filetype = "python"
    attach(ev.buf)
  end })
  api.nvim_create_user_command("Ipynb", function(a)
    local f = commands[a.args]
    if not f then return vim.notify("ipynb: unknown command: " .. a.args, vim.log.levels.ERROR) end
    local json = a.args == "json" and api.nvim_buf_get_name(0):match("%.ipynb$") -- also the way back
    if not S[api.nvim_get_current_buf()] and not json then return vim.notify("ipynb: not a notebook buffer", vim.log.levels.WARN) end
    f()
  end, {
    nargs = 1, desc = "ipynb-buffer.nvim",
    complete = function(lead)
      local r = vim.tbl_filter(function(c) return c:find(lead, 1, true) == 1 end, vim.tbl_keys(commands))
      table.sort(r); return r
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", { group = g, callback = function()
    for _, st in pairs(S) do if st.job then pcall(vim.fn.jobstop, st.job) end end
  end })
end

return M
