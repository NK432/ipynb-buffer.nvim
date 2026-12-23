-- :Ipynb format. Every cell goes through the user's own formatter for its language.
--
-- Formatters are configured per filetype and look at the file name, so each cell is put into a
-- hidden buffer called .ipynb-buffer.py / .md (never written to disk, but in the notebook's folder,
-- so pyproject.toml, .prettierrc ... are found), formatted there, and copied back.
local api = vim.api
local M = {}
local EXT = { python = "py", markdown = "md" }

local function lsp_clients(b) return vim.lsp.get_clients({ bufnr = b, method = "textDocument/formatting" }) end

local function has_conform(b)
  local ok, conform = pcall(require, "conform")
  return ok and #conform.list_formatters(b) > 0 and conform or nil
end

local function scratch(lang, dir)
  local b = api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "" -- formatters and LSP clients skip special buffers
  vim.bo[b].bufhidden = "hide"
  api.nvim_buf_set_name(b, ("%s/.ipynb-buffer.%s"):format(dir, EXT[lang]))
  api.nvim_buf_call(b, function() vim.bo[b].filetype = lang end)
  return b
end

--- a function that formats buffer b, or nil when nothing is configured for its filetype
local function formatter(b, lang)
  local custom = require("ipynb-buffer").config.format.fn
  if custom then return function() custom(b, lang) end end
  local conform = has_conform(b)
  if conform then return function() conform.format({ bufnr = b, async = false, timeout_ms = 5000, quiet = true }) end end
  vim.wait(2000, function() return #lsp_clients(b) > 0 end, 20) -- clients attach asynchronously
  if #lsp_clients(b) > 0 then
    return function() vim.lsp.buf.format({ bufnr = b, async = false, timeout_ms = 5000 }) end
  end
end

-- IPython syntax is not Python: "%magic" and "!shell" lines are swapped for a comment while formatting
local MARK = "# ipynb-buffer-line-"
local function mask(lines)
  local out, kept = {}, {}
  for i, l in ipairs(lines) do
    local indent, rest = l:match("^(%s*)([%%!].*)$")
    if rest then
      kept[#kept + 1] = rest
      out[i] = ("%spass  %s%d"):format(indent, MARK, #kept)
    else
      out[i] = l
    end
  end
  return out, kept
end
local function unmask(lines, kept)
  local out, found = {}, 0
  for i, l in ipairs(lines) do
    local indent, n = l:match("^(%s*)pass%s+" .. vim.pesc(MARK) .. "(%d+)$")
    if n then found = found + 1 end
    out[i] = n and indent .. kept[tonumber(n)] or l
  end
  return found == #kept and out or nil
end

local function rtrim(lines)
  while #lines > 0 and not lines[#lines]:match("%S") do table.remove(lines) end
  return lines
end

--- new lines for a cell, or nil to leave it alone
local function format_cell(c, b, fmt)
  local code = c.kind == "code"
  local src, kept = {}, {}
  if code then
    if c.lines[1]:match("^%%%%") then return end -- %%bash, %%html ...: another language
    src, kept = mask(c.lines)
  else
    for i, l in ipairs(c.lines) do src[i] = (l:gsub("^# ?", "")) end
  end
  api.nvim_buf_set_lines(b, 0, -1, false, src)
  local ok, err = pcall(fmt)
  if not ok then return nil, err end
  local out = rtrim(api.nvim_buf_get_lines(b, 0, -1, false))
  if #out == 0 then return end
  if code then
    out = unmask(out, kept)
    if not out then return end
    -- a trailing ";" hides the cell's output in Jupyter; formatters drop it
    if c.lines[#c.lines]:match(";%s*$") and not out[#out]:match(";%s*$") then out[#out] = out[#out] .. ";" end
  else
    for i, l in ipairs(out) do out[i] = l == "" and "#" or "# " .. l end
  end
  if not vim.deep_equal(out, c.lines) then return out end
end

function M.run(buf, path, cells, quiet)
  local dir = vim.fn.fnamemodify(path, ":p:h")
  local work, missing, edits, err = {}, {}, {}, nil
  for _, c in ipairs(cells) do
    local lang = c.kind == "code" and "python" or c.kind == "markdown" and "markdown" or nil
    if lang and #c.lines > 0 then
      if not work[lang] then
        local b = scratch(lang, dir)
        -- formatters may look at the current buffer (none-ls does), so everything runs inside it
        local fmt = api.nvim_buf_call(b, function() return formatter(b, lang) end)
        work[lang] = { b = b, fmt = fmt and function() api.nvim_buf_call(b, fmt) end }
        if not work[lang].fmt then missing[#missing + 1] = lang end
      end
      if work[lang].fmt then
        local out, e = format_cell(c, work[lang].b, work[lang].fmt)
        err = err or e
        if out then edits[#edits + 1] = { at = c.hdr and c.row + 1 or c.row, n = #c.lines, lines = out } end
      end
    end
  end
  for _, w in pairs(work) do pcall(api.nvim_buf_delete, w.b, { force = true }) end
  -- applied bottom up, in one go: a single undo step
  local win = vim.fn.bufwinid(buf)
  local view = win ~= -1 and api.nvim_win_call(win, vim.fn.winsaveview)
  for i = #edits, 1, -1 do
    local e = edits[i]
    api.nvim_buf_set_lines(buf, e.at, e.at + e.n, false, e.lines)
  end
  if view then api.nvim_win_call(win, function() vim.fn.winrestview(view) end) end
  if err then vim.notify("ipynb: format: " .. tostring(err), vim.log.levels.WARN) end
  if quiet then return end
  local msg = ("ipynb: %d cell(s) formatted"):format(#edits)
  if #missing > 0 then msg = msg .. " · no formatter set up for " .. table.concat(missing, ", ") end
  vim.notify(msg)
end

return M
