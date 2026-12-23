-- Images as text cells: the kitty graphics protocol with Unicode placeholders.
-- https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders
--
-- A PNG is sent to the terminal once, with a size in cells. Neovim then draws ordinary characters that
-- the terminal replaces with pieces of the image, so scrolling, splits and folds need no extra work.
--
-- Living next to other image plugins (snacks.nvim, image.nvim ...): the top byte of our image ids is
-- always ID_BYTE, which they leave at 0, we only ever delete our own ids, and highlight groups, autocmds
-- and C declarations have names of their own.
local api = vim.api
local M = {}
local ID_BYTE = 0x49
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
local MAX_CELLS = 297

-- The protocol's row/column numbers: the n-th combining character of this list means n - 1.
local DIACRITICS = [[
  305 30D-30E 310 312 33D-33F 346 34A-34C 350-352 357 35B 363-36F 483-487 592-595 597-599 59C-5A1
  5A8-5A9 5AB-5AC 5AF 5C4 610-617 657-65B 65D-65E 6D6-6DC 6DF-6E2 6E4 6E7-6E8 6EB-6EC 730 732-733
  735-736 73A 73D 73F-741 743 745 747 749-74A 7EB-7F1 7F3 816-819 81B-823 825-827 829-82D 951
  953-954 F82-F83 F86-F87 135D-135F 17DD 193A 1A17 1A75-1A7C 1B6B 1B6D-1B73 1CD0-1CD2 1CDA-1CDB
  1CE0 1DC0-1DC1 1DC3-1DC9 1DCB-1DCC 1DD1-1DE6 1DFE 20D0-20D1 20D4-20D7 20DB-20DC 20E1 20E7 20E9
  20F0 2CEF-2CF1 2DE0-2DFF A66F A67C-A67D A6F0-A6F1 A8E0-A8F1 AAB0 AAB2-AAB3 AAB7-AAB8 AABE-AABF
  AAC1 FE20-FE26 10A0F 10A38 1D185-1D189 1D1AA-1D1AD 1D242-1D244
]]
local number = {} ---@type string[]
for a, b in DIACRITICS:gmatch("(%x+)%-?(%x*)") do
  for c = tonumber(a, 16), tonumber(b ~= "" and b or a, 16) do number[#number + 1] = vim.fn.nr2char(c) end
end

-- ----------------------------------------------------------------------------- terminal
local function tmux(...)
  local ok, p = pcall(vim.system, { "tmux", ... }, { text = true })
  local r = ok and p:wait(1000)
  return r and r.code == 0 and vim.trim(r.stdout) or ""
end

local in_tmux = (vim.env.TMUX or "") ~= ""
local terminal -- { ok, why }
local function detect()
  local term = in_tmux and tmux("display-message", "-p", "#{client_termname}") or vim.env.TERM or ""
  local program = not in_tmux and vim.env.TERM_PROGRAM or nil
  local known = term:find("kitty") or term:find("ghostty") or program == "ghostty"
    or (not in_tmux and vim.env.KITTY_WINDOW_ID and not program)
  if not known then
    return { ok = false, why = ("terminal %q has no kitty graphics placeholders (kitty and ghostty do)"):format(term) }
  end
  if in_tmux and not tmux("show-options", "-Apv", "allow-passthrough"):match("^[oa][nl]") then
    return { ok = false, why = "tmux blocks images: add `set -g allow-passthrough on` to tmux.conf" }
  end
  return { ok = true }
end

--- can images be drawn? otherwise also the reason
function M.supported()
  local enabled = require("ipynb-buffer").config.image.enabled
  if enabled == false then return false, "disabled (image.enabled = false)" end
  local tty = false
  for _, ui in ipairs(api.nvim_list_uis()) do tty = tty or ui.stdout_tty end
  if not tty then return false, "Neovim is not running in a terminal" end
  if not vim.o.termguicolors then return false, "'termguicolors' is off" end
  if enabled == true then return true end
  terminal = terminal or detect()
  return terminal.ok, terminal.why
end

local cell
--- size of a character cell in pixels
function M.cell_size()
  if cell then return cell.w, cell.h end
  cell = { w = 9, h = 18 }
  pcall(function()
    local ffi = require("ffi")
    if not M._cdef then
      M._cdef = true
      ffi.cdef([[
        typedef struct { unsigned short row, col, x, y; } ipynb_buffer_winsize;
        int ipynb_buffer_ioctl(int, unsigned long, ...) __asm__("ioctl");
      ]])
    end
    local request = vim.fn.has("linux") == 1 and 0x5413 or 0x40087468
    local ws = ffi.new("ipynb_buffer_winsize")
    local tty = vim.uv.fs_open("/dev/tty", "r", 0)
    for _, fd in ipairs({ 1, 0, 2, tty }) do
      if ffi.C.ipynb_buffer_ioctl(fd, request, ws) == 0 and ws.x > 0 and ws.y > 0 and ws.col > 0 and ws.row > 0 then
        cell = { w = ws.x / ws.col, h = ws.y / ws.row }
        break
      end
    end
    if tty then vim.uv.fs_close(tty) end
  end)
  return cell.w, cell.h
end

local function send(control, payload)
  local s = "\27_G" .. control .. (payload and ";" .. payload or "") .. "\27\\"
  if in_tmux then s = "\27Ptmux;" .. s:gsub("\27", "\27\27") .. "\27\\" end
  api.nvim_ui_send(s)
end

-- ----------------------------------------------------------------------------- files
local dims = {}
--- pixel size and resolution of a PNG, nil if it is not one
function M.dim(file)
  if dims[file] then return unpack(dims[file]) end
  local f = io.open(file, "rb")
  if not f then return end
  local head = f:read(24) or ""
  local function u32(s, i) local a, b, c, d = s:byte(i, i + 3); return ((a * 256 + b) * 256 + c) * 256 + d end
  if #head < 24 or head:sub(1, 8) ~= "\137PNG\r\n\26\n" then f:close(); return end
  local w, h, dpi = u32(head, 17), u32(head, 21), 96
  f:seek("set", 33) -- after IHDR
  while true do
    local c = f:read(8)
    if not c or #c < 8 or c:sub(5) == "IDAT" then break end
    if c:sub(5) == "pHYs" then
      local d = f:read(9)
      if d and #d == 9 and d:byte(9) == 1 then dpi = math.max(1, u32(d, 1) * 0.0254) end
      break
    end
    f:seek("cur", u32(c, 1) + 4)
  end
  f:close()
  if w == 0 or h == 0 then return end
  dims[file] = { w, h, dpi }
  return w, h, dpi
end

--- size in cells: natural size, scaled down to fit
function M.fit(file, max_w, max_h)
  local w, h, dpi = M.dim(file)
  if not w then return end
  local cw, ch = M.cell_size()
  local zoom = require("ipynb-buffer").config.image.scale * 96 / dpi * math.max(1, cw / 8) -- bigger cells: a high-dpi screen or a large font
  local wc, hc = w * zoom / cw, h * zoom / ch
  local s = math.min(1, max_w / wc, max_h / hc)
  return math.max(1, math.floor(wc * s + 0.5)), math.max(1, math.floor(hc * s + 0.5))
end

-- ----------------------------------------------------------------------------- images
local live = {} -- number -> { id, file, w, h, hl }
local bit = require("bit")
local base = bit.lshift(bit.band(vim.fn.getpid(), 0xfff), 12) -- Neovims sharing a terminal

local function set_hl(img) api.nvim_set_hl(0, img.hl, { fg = img.low, nocombine = true }) end

local function transmit(img)
  local f = io.open(img.file, "rb")
  if not f then return end
  local data = vim.base64.encode(f:read("*a")); f:close()
  local n = math.max(1, math.ceil(#data / 4096))
  for i = 1, n do
    local more = i < n and 1 or 0
    send(i == 1 and ("a=T,U=1,f=100,t=d,i=%.0f,p=1,c=%d,r=%d,q=2,m=%d"):format(img.id, img.w, img.h, more)
      or ("q=2,m=%d"):format(more), data:sub((i - 1) * 4096 + 1, i * 4096))
  end
end

local function setup_once()
  if M._ready then return end
  M._ready = true
  local g = api.nvim_create_augroup("ipynb-buffer-image", { clear = true })
  api.nvim_create_autocmd("ColorScheme", { group = g, callback = function()
    for _, img in pairs(live) do set_hl(img) end
  end })
  api.nvim_create_autocmd("VimResized", { group = g, callback = function() cell = nil end })
  -- a terminal that was left (Ctrl-Z) or newly attached does not have the images
  api.nvim_create_autocmd({ "VimResume", "UIEnter" }, { group = g, callback = function()
    if M.supported() then for _, img in pairs(live) do transmit(img) end end
  end })
  api.nvim_create_autocmd("VimLeavePre", { group = g, callback = function()
    for _, img in pairs(live) do send(("a=d,d=I,i=%.0f,q=2"):format(img.id)) end
  end })
end

local function create(file, w, h)
  setup_once()
  local n = 1
  while live[n] do n = n + 1 end
  if n > 0xfff then return end
  local low = base + n
  local img = { n = n, low = low, id = ID_BYTE * 0x1000000 + low, file = file, w = w, h = h, hl = "IpynbImage" .. n }
  live[n] = img
  set_hl(img)
  transmit(img)
  return img
end

local grids = {}
--- the image as rows of text, to be drawn with img.hl
function M.rows(img)
  local key = img.w .. "x" .. img.h
  if not grids[key] then
    local rows = {}
    for r = 1, img.h do
      local row = {}
      for c = 1, img.w do row[c] = PLACEHOLDER .. number[r] .. number[c] .. number[ID_BYTE + 1] end
      rows[r] = table.concat(row)
    end
    grids[key] = rows
  end
  return grids[key]
end

-- A pool holds the images of one view. Ask for every image of a redraw with get(), then commit():
-- images already in the terminal are reused, the ones no longer asked for are deleted.
local Pool = {}
Pool.__index = Pool
function M.pool() return setmetatable({ shown = {}, next = {} }, Pool) end

function Pool:get(file, w, h)
  w, h = math.min(w, MAX_CELLS), math.min(h, MAX_CELLS)
  local at
  for i, img in ipairs(self.shown) do
    if img.file == file then
      at = at or i
      if img.w == w and img.h == h then at = i; break end
    end
  end
  local img = at and table.remove(self.shown, at)
  if not img then
    img = create(file, w, h)
  elseif img.w ~= w or img.h ~= h then
    img.w, img.h = w, h
    send(("a=p,U=1,i=%.0f,p=1,c=%d,r=%d,q=2"):format(img.id, w, h))
  end
  self.next[#self.next + 1] = img
  return img
end

function Pool:commit()
  for _, img in ipairs(self.shown) do
    send(("a=d,d=I,i=%.0f,q=2"):format(img.id))
    live[img.n] = nil
  end
  self.shown, self.next = self.next, {}
end

function Pool:clear() self:commit(); self:commit() end

return M
