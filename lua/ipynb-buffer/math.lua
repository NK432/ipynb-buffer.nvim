-- Math in markdown cells, drawn as images over the source.
--
-- Each formula is compiled once (pdflatex -> pdftocairo, async, at most 4 at a time) and cached by content
-- in stdpath("cache")/nb/math. The source is shown instead while the cursor is on its line, while it has
-- not been compiled yet, and when LaTeX rejects it.
local api = vim.api
local image = require("ipynb-buffer.image")
local ns = api.nvim_create_namespace("ipynb_buffer_math")
local M = {}
local DIR = vim.fn.stdpath("cache") .. "/ipynb-buffer/math"
local DPI = 300
local LINE_PT = 12 -- TeX points per text row for display math (10pt font)
local DISPLAY_SCALE = 1.15

local failed, waiting, queue, running = {}, {}, {}, 0

local TEX = [[
\documentclass[border=0.3pt]{standalone}
\usepackage{amsmath,amssymb,amsfonts,mathtools,bm,cancel,xcolor%s}
\begin{document}%s\color[HTML]{%s}%%
%s%s\end{document}
]]
-- environments that are displays by themselves -> what they become inside $...$
local ENVS = { align = "aligned", gather = "gathered", equation = "gathered", multline = "gathered",
  eqnarray = "aligned", alignat = "alignedat", flalign = "aligned" }

--- display environments written without $$ (Jupyter renders them too): { start byte, end byte }
function M.bare_envs(text)
  local out, at = {}, 1
  while true do
    local a, b, name = text:find("\\begin{(%a+)%*?}", at)
    if not a then return out end
    at = b + 1
    if ENVS[name] then
      local _, e = text:find("\\end{" .. name .. "%*?}", at)
      if e then out[#out + 1] = { a - 1, e }; at = e + 1 end
    end
  end
end

local function body(src, display)
  local s = vim.trim(src):gsub("^%$+", ""):gsub("%$+$", "")
  s = s:gsub("\n%s*\n", "\n") -- TeX does not allow blank lines in math
  if not display then return "$\\vphantom{(}" .. s .. "$" end
  for name, inner in pairs(ENVS) do
    s = s:gsub("\\begin{" .. name .. "%*?}", "\\begin{" .. inner .. "}"):gsub("\\end{" .. name .. "%*?}", "\\end{" .. inner .. "}")
  end
  s = s:gsub("\\label{[^}]*}", ""):gsub("\\nonumber", ""):gsub("\\notag", "")
  if s:find("\\\\") and not s:find("\\begin") then s = "\\begin{gathered}" .. s .. "\\end{gathered}" end
  return "$\\displaystyle " .. s .. "$"
end

local function next_job()
  while running < 4 and #queue > 0 do
    local key, tex = unpack(table.remove(queue, 1))
    running = running + 1
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p"); vim.fn.mkdir(DIR, "p")
    vim.fn.writefile(vim.split(tex, "\n"), tmp .. "/f.tex")
    local function done(ok)
      running = running - 1
      failed[key] = not ok or nil
      vim.fs.rm(tmp, { recursive = true, force = true })
      local cbs = waiting[key]; waiting[key] = nil
      for _, cb in pairs(cbs or {}) do cb() end
      next_job()
    end
    local function step(cmd, after)
      local ok = pcall(vim.system, cmd, { cwd = tmp, timeout = 20000, env = { openin_any = "p", openout_any = "p" } },
        vim.schedule_wrap(function(r) if r.code == 0 then after() else done(false) end end))
      if not ok then vim.schedule(function() done(false) end) end -- tool not installed
    end
    step({ "pdflatex", "-no-shell-escape", "-halt-on-error", "-interaction=nonstopmode", "f.tex" }, function()
      step({ "pdftocairo", "-png", "-transp", "-singlefile", "-r", tostring(DPI), "f.pdf", "f" }, function()
        done(vim.uv.fs_copyfile(tmp .. "/f.png", DIR .. "/" .. key .. ".png"))
      end)
    end)
  end
end

--- png path if ready; else nil (and queued unless `peek`)
local function png(m, color, buf, cb, peek)
  local cjk = m.text:find("[\128-\255]")
  local tex = TEX:format(cjk and ",CJKutf8" or "", cjk and ("\\begin{CJK}{UTF8}{%s}"):format(require("ipynb-buffer").config.math.cjk_font) or "", color,
    body(m.text, m.display), cjk and "\\end{CJK}" or "")
  local key = vim.fn.sha256(tex):sub(1, 20)
  local file = DIR .. "/" .. key .. ".png"
  if vim.uv.fs_stat(file) then return file end
  if peek or failed[key] then return end
  if not waiting[key] then waiting[key] = {}; queue[#queue + 1] = { key, tex } end
  waiting[key][buf] = cb
  next_job()
end

--- size in cells, so that the formula's font matches the text around it
local function cells_for(file, m, win)
  local pw, ph = image.dim(file)
  if not pw then return end
  local cw, ch = image.cell_size()
  local w, h = pw * 72.27 / DPI, ph * 72.27 / DPI -- points
  local scale = ch / LINE_PT
  if not m.display and h < 1.7 * LINE_PT then
    return math.max(1, math.ceil(w * ch / h / cw - 0.2)), 1
  end
  scale = scale * (m.display and DISPLAY_SCALE or 1)
  local info = vim.fn.getwininfo(win)[1]
  local max = math.max(10, (info and info.width - info.textoff or 80) - 4)
  scale = math.min(scale, max * cw / w)
  return math.ceil(w * scale / cw), math.max(1, math.ceil(h * scale / ch - 0.15))
end

local function on_cursor(buf, m)
  if api.nvim_get_current_buf() ~= buf then return false end
  local a, b = vim.fn.line("v") - 1, vim.fn.line(".") - 1
  return math.min(a, b) <= m.er and math.max(a, b) >= m.sr
end

local function draw(buf, o)
  for _, id in ipairs(o.marks or {}) do api.nvim_buf_del_extmark(buf, ns, id) end
  o.marks = {}
  local m, img, h = o.m, o.img, o.img.h
  local rows, lines = image.rows(img), api.nvim_buf_get_lines(buf, m.sr, m.er + 1, false)
  local function mark(row, col, opts)
    opts.strict = false; opts.undo_restore = false; opts.invalidate = true
    o.marks[#o.marks + 1] = api.nvim_buf_set_extmark(buf, ns, row, col, opts)
  end
  local function below(from, blank)
    local vl = {}
    for r = from, h do vl[#vl + 1] = blank and { { "" } } or { { (" "):rep(o.over and m.sc or 0) }, { rows[r], img.hl } } end
    if #vl > 0 then mark(m.er, 0, { virt_lines = vl }) end
  end
  if h == 1 and #lines == 1 then
    if not o.hidden then
      mark(m.sr, m.sc, { end_row = m.er, end_col = m.ec, conceal = "", virt_text = { { rows[1], img.hl } }, virt_text_pos = "inline" })
    end
    return
  end
  -- over the source lines, unless there is text after the formula or a line wraps
  local info = vim.fn.getwininfo(vim.fn.bufwinid(buf))[1]
  o.over = not (lines[#lines] or ""):sub(m.ec + 1):find("%S")
  for _, l in ipairs(lines) do
    if info and vim.wo[info.winid].wrap and vim.fn.strdisplaywidth(l) > info.width - info.textoff then o.over = false end
  end
  if o.hidden then return below(o.over and #lines + 1 or 1, true) end -- keeps the text below in place
  mark(m.sr, m.sc, { end_row = m.er, end_col = m.ec, conceal = "" })
  if not o.over then return below(1) end
  for i = 1, math.min(h, #lines) do
    mark(m.sr + i - 1, 0, { virt_text = { { rows[i], img.hl } }, virt_text_pos = "overlay", virt_text_win_col = m.sc })
  end
  if #lines > h then mark(m.sr + h, 0, { end_row = m.er, conceal_lines = "" }) end
  below(#lines + 1)
end

--- maths: { { sr, sc, er, ec (0-based buffer range), text, display } }
function M.update(buf, st, maths)
  st.maths, st.math_skipped = maths or st.maths or {}, false
  local win = vim.fn.bufwinid(buf)
  if win == -1 then return end -- drawn when it is shown again
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  st.math_pool = st.math_pool or image.pool()
  st.math = {}
  local color = ("%06X"):format(api.nvim_get_hl(0, { name = "Normal", link = false }).fg or 0x808080)
  local function again() if api.nvim_buf_is_valid(buf) then M.update(buf, st) end end
  for _, m in ipairs(image.supported() and st.maths or {}) do
    local here = on_cursor(buf, m)
    local file = png(m, color, buf, again, here) -- do not compile a formula that is being typed
    if here and not file then st.math_skipped = true end
    local w, h
    if file then w, h = cells_for(file, m, win) end
    local img = w and st.math_pool:get(file, w, h)
    if img then
      local o = { m = m, img = img, hidden = here }
      st.math[#st.math + 1] = o
      draw(buf, o)
    end
  end
  st.math_pool:commit()
end

--- show the source of the formulas on the cursor line(s)
function M.cursor(buf, st)
  for _, o in ipairs(st.math or {}) do
    local here = on_cursor(buf, o.m)
    if here ~= o.hidden then o.hidden = here; draw(buf, o) end
  end
  if st.math_skipped then
    for _, m in ipairs(st.maths) do if on_cursor(buf, m) then return end end
    M.update(buf, st)
  end
end

function M.close(st)
  if st.math_pool then st.math_pool:clear() end
  st.math, st.math_pool = nil, nil
end

return M
