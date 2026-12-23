-- Keeps the "# " prefix on markdown/raw cells: lines that arrive without it (paste, multi-line
-- snippets) get it when insert mode ends, or right after a normal-mode change.
--
-- Only lines that were just added or changed are touched. Cutting a "# %%" line to move it
-- elsewhere must not turn the code below it into comments.
local api = vim.api
local M = {}
local range = {} -- buf -> { a, b (0-based, end exclusive), ins = pure insertion of whole lines }

function M.attach(buf)
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, last, new_last)
      local r = range[buf]
      if not r then
        range[buf] = { a = first, b = new_last, ins = first == last }
      else
        local b = r.b >= last and r.b + new_last - last or r.b
        range[buf] = { a = math.min(r.a, first), b = math.max(b, new_last), ins = false }
      end
    end,
    on_reload = function() range[buf] = nil end,
    on_detach = function() range[buf] = nil end,
  })
end

function M.reset(buf) range[buf] = nil end

local function conforms(l) return l == "#" or l:match("^#[^#]") ~= nil end

function M.fix(buf, cells)
  local r = range[buf]
  range[buf] = nil
  if not r or r.a >= r.b then return end
  local t = vim.fn.undotree(buf)
  if t.seq_cur < t.seq_last then return end -- after an undo: leave the text as it was
  local lines = api.nvim_buf_get_lines(buf, r.a, r.b, false)
  -- Whole lines pasted from a markdown file: "# Title" there is a heading, not a prefix. They count
  -- as already prefixed only when every line is.
  local raw = false
  if r.ins and #lines > 1 then
    for _, l in ipairs(lines) do
      if l:match("^# %%%%") then raw = false; break end
      if l ~= "" and not conforms(l) then raw = true end
    end
  end
  local todo, ci = {}, 1
  for i, l in ipairs(lines) do
    local row = r.a + i - 1
    while cells[ci + 1] and cells[ci + 1].row <= row do ci = ci + 1 end
    local c = cells[ci]
    if c and c.kind ~= "code" and row > c.row and l:match("%S") and (raw or not conforms(l)) then
      todo[#todo + 1] = row
    end
  end
  if #todo == 0 then return end
  pcall(vim.cmd, "undojoin") -- one undo takes back the paste and the prefix
  for _, row in ipairs(todo) do api.nvim_buf_set_text(buf, row, 0, row, 0, { "# " }) end
  range[buf] = nil
end

return M
