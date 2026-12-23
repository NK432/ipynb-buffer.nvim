-- Markdown highlighting for "# "-prefixed markdown cells.
--
-- The buffer is Python, so treesitter sees these lines as comments. The cell text is parsed separately
-- (prefix stripped) with the markdown parsers, including injected languages (inline, LaTeX math,
-- fenced code), and the highlights are copied back as extmarks shifted by the prefix width.
local api, ts = vim.api, vim.treesitter
local M = {}
local ns = api.nvim_create_namespace("ipynb_buffer_md")
local cache = {} -- cell text -> { segments, maths }
local cached = 0
local has_parser -- markdown treesitter parser installed?

local MATH -- (latex_block) query; false when the markdown_inline parser is missing
local SKIP = { spell = true, nospell = true, none = true }

--- [{ line, start col, end col, opts }] for a markdown text (0-based, relative to the stripped text)
local function segments(lines)
  local text = table.concat(lines, "\n")
  if cache[text] then return unpack(cache[text]) end
  local segs, maths, taken = {}, {}, {}
  local parser = ts.get_string_parser(text, "markdown")
  parser:parse(true)
  local function walk(ltree, depth)
    local lang = ltree:lang()
    local query = ts.query.get(lang, "highlights")
    for _, tree in pairs(query and ltree:trees() or {}) do
      for id, node, md in query:iter_captures(tree:root(), text) do
        local name = query.captures[id]
        local conceal = md.conceal or (md[id] and md[id].conceal)
        if name == "markup.list" and ts.get_node_text(node, text):match("^%s*[-*+]%s*$") then conceal = "•" end
        if not SKIP[name] and name:sub(1, 1) ~= "_" then
          local r = ts.get_range(node, text, md[id])
          local sr, sc, er, ec = r[1], r[2], r[4], r[5]
          if name:match("^markup%.raw") then taken[#taken + 1] = { r[3], r[6] } end
          for row = sr, math.min(er, #lines - 1) do
            local a = row == sr and sc or 0
            local b = row == er and ec or #lines[row + 1]
            if name == "markup.list" then b = math.min(b, a + #lines[row + 1]:sub(a + 1, b):gsub("%s+$", "")) end
            if b > a then
              segs[#segs + 1] = { row, a, b, {
                hl_group = "@" .. name .. "." .. lang, conceal = conceal, priority = 110 + math.min(depth, 5),
              } }
            end
          end
        end
      end
    end
    if lang == "markdown_inline" and MATH == nil then
      local ok, q = pcall(ts.query.parse, "markdown_inline", "(latex_block) @math")
      MATH = ok and q or false
    end
    if lang == "markdown_inline" and MATH then
      for _, tree in pairs(ltree:trees()) do
        for _, node in MATH:iter_captures(tree:root(), text) do
          local sr, sc, sb, er, ec, eb = node:range(true)
          local t = text:sub(sb + 1, eb)
          taken[#taken + 1] = { sb, eb }
          if t:match("[^%$%s]") then
            maths[#maths + 1] = { sr = sr, sc = sc, er = er, ec = ec, text = t, display = t:sub(1, 2) == "$$" }
          end
        end
      end
    end
    for _, child in pairs(ltree:children()) do walk(child, depth + 1) end
  end
  walk(parser, 0)
  for _, e in ipairs(require("ipynb-buffer.math").bare_envs(text)) do
    local free = true
    for _, t in ipairs(taken) do if e[1] < t[2] and e[2] > t[1] then free = false end end
    if free then
      local function pos(byte)
        local before = text:sub(1, byte)
        return select(2, before:gsub("\n", "")), #before:match("[^\n]*$")
      end
      local sr, sc = pos(e[1]); local er, ec = pos(e[2])
      maths[#maths + 1] = { sr = sr, sc = sc, er = er, ec = ec, text = text:sub(e[1] + 1, e[2]), display = true }
    end
  end
  if cached > 300 then cache, cached = {}, 0 end -- every edit adds an entry
  cache[text] = { segs, maths }; cached = cached + 1
  return segs, maths
end

--- returns the formulas (buffer positions) for ipynb-buffer.math
function M.render(buf, cells)
  local all = {}
  local hl = require("ipynb-buffer").config.markdown
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, c in ipairs(cells) do
    if c.kind == "markdown" and #c.lines > 0 then
      local lines, off = {}, {}
      for i, l in ipairs(c.lines) do
        off[i] = #l:match("^#? ?")
        if l:sub(1, 1) ~= "#" then off[i] = 0 end
        lines[i] = l:sub(off[i] + 1)
        if hl and #l > 0 then -- plain text instead of the comment colour
          api.nvim_buf_set_extmark(buf, ns, c.row + i, 0, { end_col = #l, hl_group = "IpynbMarkdown", priority = 105 })
        end
        if hl and off[i] > 0 then
          api.nvim_buf_set_extmark(buf, ns, c.row + i, 0, { end_col = off[i], hl_group = "IpynbGutter", conceal = "", priority = 120 })
        end
      end
      local ok, segs, maths = false, nil, nil
      if has_parser == nil then
        local loaded, r = pcall(ts.language.add, "markdown")
        has_parser = loaded and r == true
      end
      if has_parser then ok, segs, maths = pcall(segments, lines) end
      for _, s in ipairs(ok and hl and segs or {}) do
        local o = off[s[1] + 1]
        api.nvim_buf_set_extmark(buf, ns, c.row + 1 + s[1], s[2] + o,
          vim.tbl_extend("force", s[4], { end_col = s[3] + o }))
      end
      for _, m in ipairs(ok and maths or {}) do
        all[#all + 1] = { sr = c.row + 1 + m.sr, sc = m.sc + off[m.sr + 1], er = c.row + 1 + m.er, ec = m.ec + off[m.er + 1],
          text = m.text, display = m.display }
      end
    end
  end
  return all
end

return M
