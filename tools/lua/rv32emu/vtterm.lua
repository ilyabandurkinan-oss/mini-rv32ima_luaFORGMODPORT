--[[
	vtterm.lua -- VT100/ANSI terminal rendered as a Garry's Mod Derma panel.

	This is the Derma replacement for ccterm.lua from mini-rv32ima_lua.
	It consumes bytes produced by the RISC-V UART and renders them into a
	monospaced character grid, and it converts GMod key/char events into
	VT100 byte sequences that are fed back into the emulated UART RX.

	Supported sequences: CR LF TAB BS, ESC[H/f, ESC[A/B/C/D/E/F/G/d,
	ESC[J/K/m/s/u/r/n/P/@/L/M/X/c, ESC[?25/1000/1002/1003/1006/1047/1048/1049,
	ESC7 / ESC8, ESC M, ESC c.
]]

local FONT_NAME = "RV32TermFont"

surface.CreateFont(FONT_NAME, {
	font = "Consolas", -- monospace on Windows; falls back gracefully
	size = 16,
	weight = 500,
	extended = true,
})

-- ANSI palette (index 0..7). Bright variants are 8..15.
local ANSI_COLORS = {
	Color(0, 0, 0),       -- 0 black
	Color(170, 0, 0),     -- 1 red
	Color(0, 170, 0),     -- 2 green
	Color(170, 85, 0),    -- 3 yellow/brown
	Color(85, 85, 255),   -- 4 blue
	Color(170, 0, 170),   -- 5 magenta
	Color(0, 170, 170),   -- 6 cyan
	Color(220, 220, 220), -- 7 white/light gray

	Color(85, 85, 85),    -- 8 bright black (gray)
	Color(255, 85, 85),   -- 9 bright red
	Color(85, 255, 85),   -- 10 bright green
	Color(255, 255, 85),  -- 11 bright yellow
	Color(85, 85, 255),   -- 12 bright blue
	Color(255, 85, 255),  -- 13 bright magenta
	Color(85, 255, 255),  -- 14 bright cyan
	Color(255, 255, 255), -- 15 bright white
}

local FG_DEFAULT = ANSI_COLORS[7]
local BG_DEFAULT = ANSI_COLORS[1]

local function clamp(v, lo, hi)
	if v < lo then return lo end
	if v > hi then return hi end
	return v
end

local function band_byte(b)
	b = math.floor(b) % 256
	if b < 0 then b = b + 256 end
	return b
end

local function parse_int(s, default)
	if s == nil or s == "" then return default end
	return tonumber(s) or default
end

local function parse_params(s, default)
	default = default or 0
	local result = {}
	if s == nil or s == "" then
		result[1] = default
		return result
	end
	local i = 1
	for part in (s .. ";"):gmatch("([^;]*);") do
		result[i] = parse_int(part, default)
		i = i + 1
	end
	return result
end

local function new_cell(ch, fg, bg)
	return { ch = ch or " ", fg = fg or FG_DEFAULT, bg = bg or BG_DEFAULT }
end

local function blank_row(cols, fg, bg)
	local row = {}
	for c = 1, cols do row[c] = new_cell(" ", fg, bg) end
	return row
end

local MAX_SCROLLBACK = 500

local PANEL = {}

-- ---------------------------------------------------------------------------
-- Lifecycle / geometry
-- ---------------------------------------------------------------------------
function PANEL:Init()
	self:SetKeyboardInputEnabled(true)
	self:SetMouseInputEnabled(true)

	surface.SetFont(FONT_NAME)
	local tw, th = surface.GetTextSize("M")
	self.cw = math.max(6, tw)
	self.ch = math.max(10, th + 2)

	self.cols = 80
	self.rows = 24
	self.cell = {}

	self.state = 0 -- 0 normal, 1 ESC, 2 CSI, 3 SS3, 4 discard-next
	self.params = ""
	self.csi_private = nil

	self.cx, self.cy = 1, 1
	self.saved_cx, self.saved_cy = 1, 1
	self.fg, self.bg = FG_DEFAULT, BG_DEFAULT
	self.cursor_blink = true
	self.caps = false
	self.scroll_top, self.scroll_bot = 1, 24

	self.mouse_mode = 0
	self.mouse_sgr = false

	self.alt_screen = false
	self.alt_saved = nil

	self.scrollback = {}
	self.view_offset = 0

	self.kb_buf = {}
	self.kb_head, self.kb_tail = 1, 1

	self.title = "RV32 Linux"

	self:Reset()
end

function PANEL:OnSize(w, h) self:Resize(w, h) end
function PANEL:OnSizeChanged(w, h) self:Resize(w, h) end

function PANEL:Resize(w, h)
	surface.SetFont(FONT_NAME)
	local tw, th = surface.GetTextSize("M")
	self.cw = math.max(6, tw)
	self.ch = math.max(10, th + 2)

	local cols = math.max(20, math.floor((w - 8) / self.cw))
	local rows = math.max(6, math.floor((h - 8) / self.ch))
	if cols == self.cols and rows == self.rows then return end

	-- Preserve old content where possible.
	local old = self.cell
	local old_cols, old_rows = self.cols, self.rows
	self.cols, self.rows = cols, rows

	local new_cell_grid = {}
	for r = 1, rows do
		new_cell_grid[r] = blank_row(cols, self.bg, self.bg)
		if old[r] then
			for c = 1, math.min(cols, old_cols) do
				new_cell_grid[r][c] = old[r][c]
			end
		end
	end
	self.cell = new_cell_grid

	self.scroll_top = 1
	self.scroll_bot = rows
	self.cx = clamp(self.cx, 1, cols)
	self.cy = clamp(self.cy, 1, rows)
	self.saved_cx = clamp(self.saved_cx or 1, 1, cols)
	self.saved_cy = clamp(self.saved_cy or 1, 1, rows)
end

function PANEL:Reset()
	self.state = 0
	self.params = ""
	self.csi_private = nil
	self.cx, self.cy = 1, 1
	self.saved_cx, self.saved_cy = 1, 1
	self.fg, self.bg = FG_DEFAULT, BG_DEFAULT
	self.cursor_blink = true
	self.scroll_top, self.scroll_bot = 1, self.rows
	self.mouse_mode = 0
	self.mouse_sgr = false
	self.alt_screen = false
	self.alt_saved = nil
	self.scrollback = {}
	self.view_offset = 0
	self.cell = {}
	for r = 1, self.rows do
		self.cell[r] = blank_row(self.cols, BG_DEFAULT, BG_DEFAULT)
	end
end

-- ---------------------------------------------------------------------------
-- Keyboard FIFO (used by the emulator's UART RX / CSR keyboard read)
-- ---------------------------------------------------------------------------
function PANEL:PushByte(b)
	if not b then return end
	self.kb_buf[self.kb_tail] = band_byte(b)
	self.kb_tail = self.kb_tail + 1
	-- Keep the FIFO bounded.
	if self.kb_tail > 8192 then
		if self.kb_head > 4096 then
			local n = 1
			for j = self.kb_head, self.kb_tail - 1 do
				self.kb_buf[n] = self.kb_buf[j]
				n = n + 1
			end
			self.kb_head, self.kb_tail = 1, n
		else
			-- Drop everything: user is typing into a stalled guest.
			self.kb_buf = {}
			self.kb_head, self.kb_tail = 1, 1
		end
	end
end

function PANEL:PushSeq(seq)
	for i = 1, #seq do self:PushByte(seq[i]) end
end

function PANEL:HasInput()
	return self.kb_head < self.kb_tail
end

function PANEL:PopByte()
	if self.kb_head >= self.kb_tail then return nil end
	local b = self.kb_buf[self.kb_head]
	self.kb_buf[self.kb_head] = nil
	self.kb_head = self.kb_head + 1
	return b
end

function PANEL:ClearInput()
	self.kb_buf = {}
	self.kb_head, self.kb_tail = 1, 1
end

-- ---------------------------------------------------------------------------
-- Input translation: GMod keys -> VT100 byte sequences
-- ---------------------------------------------------------------------------
local KEY_SEQ = {}
local function kmap(k, seq) if k then KEY_SEQ[k] = seq end end

kmap(KEY_UP, { 27, 91, 65 })
kmap(KEY_DOWN, { 27, 91, 66 })
kmap(KEY_RIGHT, { 27, 91, 67 })
kmap(KEY_LEFT, { 27, 91, 68 })
kmap(KEY_HOME, { 27, 91, 72 })
kmap(KEY_END, { 27, 91, 70 })
kmap(KEY_INSERT, { 27, 91, 50, 126 })
kmap(KEY_DELETE, { 27, 91, 51, 126 })
kmap(KEY_PAGEUP, { 27, 91, 53, 126 })
kmap(KEY_PAGEDOWN, { 27, 91, 54, 126 })
kmap(KEY_F1, { 27, 79, 80 })
kmap(KEY_F2, { 27, 79, 81 })
kmap(KEY_F3, { 27, 79, 82 })
kmap(KEY_F4, { 27, 79, 83 })
kmap(KEY_F5, { 27, 91, 49, 53, 126 })
kmap(KEY_F6, { 27, 91, 49, 55, 126 })
kmap(KEY_F7, { 27, 91, 49, 56, 126 })
kmap(KEY_F8, { 27, 91, 49, 57, 126 })
kmap(KEY_F9, { 27, 91, 50, 48, 126 })
kmap(KEY_F10, { 27, 91, 50, 49, 126 })
kmap(KEY_F11, { 27, 91, 50, 51, 126 })
kmap(KEY_F12, { 27, 91, 50, 52, 126 })
kmap(KEY_ENTER, { 10 })
kmap(KEY_PAD_ENTER, { 10 })
kmap(KEY_BACKSPACE, { 127 })
kmap(KEY_TAB, { 9 })

-- Ctrl + letter/punctuation -> control byte
local CTRL_MAP = {}
do
	local letters = "abcdefghijklmnopqrstuvwxyz"
	for i = 1, 26 do
		local k = _G["KEY_" .. string.upper(letters:sub(i, i))]
		if k then CTRL_MAP[k] = i end
	end
	local extras = {
		{ "KEY_LBRACKET", 0x1B }, { "KEY_RBRACKET", 0x1D },
		{ "KEY_BACKSLASH", 0x1C }, { "KEY_MINUS", 0x1F },
		{ "KEY_6", 0x1E },
	}
	for _, e in ipairs(extras) do
		if _G[e[1]] then CTRL_MAP[_G[e[1]]] = e[2] end
	end
end

-- GMod Derma has no OnChar hook: printable characters must be derived from
-- the key code. Tables map an unshifted and a shifted character (or byte).
local CHAR_MAP, SHIFT_MAP = {}, {}
do
	local function cm(name, normal, shifted)
		local k = _G[name]
		if k then CHAR_MAP[k] = normal; SHIFT_MAP[k] = shifted or normal end
	end
	local letters = "abcdefghijklmnopqrstuvwxyz"
	for i = 1, 26 do
		cm("KEY_" .. string.upper(letters:sub(i, i)), letters:sub(i, i), string.upper(letters:sub(i, i)))
	end
	for i = 0, 9 do cm("KEY_" .. i, tostring(i), nil) end
	for i = 0, 9 do cm("KEY_PAD_" .. i, tostring(i), tostring(i)) end
	local shifted_digits = { ")", "!", "@", "#", "$", "%", "^", "&", "*", "(" }
	for i = 0, 9 do SHIFT_MAP[_G["KEY_" .. i]] = shifted_digits[i + 1] end

	cm("KEY_SPACE", " ")
	cm("KEY_MINUS", "-", "_")
	cm("KEY_EQUAL", "=", "+")
	cm("KEY_LBRACKET", "[", "{")
	cm("KEY_RBRACKET", "]", "}")
	cm("KEY_BACKSLASH", "\\", "|")
	cm("KEY_SEMICOLON", ";", ":")
	cm("KEY_APOSTROPHE", "'", "\"")
	cm("KEY_BACKQUOTE", "`", "~")
	cm("KEY_COMMA", ",", "<")
	cm("KEY_PERIOD", ".", ">")
	cm("KEY_SLASH", "/", "?")
	cm("KEY_PAD_DECIMAL", ".")
	cm("KEY_PAD_DIVIDE", "/")
	cm("KEY_PAD_MULTIPLY", "*")
	cm("KEY_PAD_PLUS", "+")
	cm("KEY_PAD_MINUS", "-")
end

local function ctrl_held()
	return input.IsKeyDown(KEY_LCONTROL) or input.IsKeyDown(KEY_RCONTROL)
end

local function shift_held()
	return input.IsKeyDown(KEY_LSHIFT) or input.IsKeyDown(KEY_RSHIFT)
end

function PANEL:OnKeyCodePressed(key)
	self:ReturnToLive()

	if key == KEY_CAPSLOCK then
		self.caps = not self.caps
		return true
	end
	if key == KEY_LSHIFT or key == KEY_RSHIFT or key == KEY_LCONTROL or key == KEY_RCONTROL then
		return true -- modifiers only
	end

	if ctrl_held() then
		local b = CTRL_MAP[key]
		if b then self:PushByte(b) end
		-- Ctrl+T: quit the emulator (mirrors the CC Ctrl+T terminate shortcut).
		if key == KEY_T then
			if self.OnQuitRequest then self:OnQuitRequest() end
		end
		return true
	end

	local seq = KEY_SEQ[key]
	if seq then
		self:PushSeq(seq)
		return true
	end

	local ch = CHAR_MAP[key]
	if ch then
		local upper = shift_held() ~= self.caps -- XOR: shift xor caps-lock
		local final = upper and SHIFT_MAP[key] or ch
		self:PushByte(string.byte(final, 1))
		return true
	end

	return true -- swallow everything else (chat binds, etc.)
end

function PANEL:OnMousePressed(mcode)
	self:RequestFocus()
	if mcode == MOUSE_LEFT then
		if self.mouse_mode ~= 0 then
			self:PushSeq(self:EncodeMouseEvent(0, false, self:MouseCell()))
		end
	end
end

function PANEL:OnMouseReleased(mcode)
	if self.mouse_mode ~= 0 and mcode == MOUSE_LEFT then
		self:PushSeq(self:EncodeMouseEvent(3, true, self:MouseCell()))
	end
end

function PANEL:MouseCell()
	local sx, sy = gui.MousePos()
	local mx, my = self:ScreenToLocal(sx, sy)
	local x = clamp(math.floor(mx / self.cw) + 1, 1, self.cols)
	local y = clamp(math.floor(my / self.ch) + 1, 1, self.rows)
	return x, y
end

function PANEL:OnMouseWheeled(delta)
	if self.mouse_mode ~= 0 then
		local x, y = self:MouseCell()
		local btn = delta < 0 and 64 or 65
		self:PushSeq(self:EncodeMouseEvent(btn, false, x, y))
		self.view_offset = 0
	else
		self:ScrollView(-delta * 3)
	end
end

function PANEL:EncodeMouseEvent(btn, is_release, x, y)
	x, y = x or 1, y or 1
	if self.mouse_sgr then
		local final = is_release and "m" or "M"
		local s = string.format("\27[<%d;%d;%d%s", btn, x, y, final)
		local t = {}
		for i = 1, #s do t[i] = string.byte(s, i) end
		return t
	end
	return { 27, 91, 77, band_byte(btn + 32), band_byte(math.min(x + 32, 255)), band_byte(math.min(y + 32, 255)) }
end

-- ---------------------------------------------------------------------------
-- Screen buffer helpers
-- ---------------------------------------------------------------------------
function PANEL:SetCell(r, c, ch, fg, bg)
	local row = self.cell[r]
	if not row then return end
	if c < 1 or c > self.cols then return end
	row[c] = new_cell(ch, fg or self.fg, bg or self.bg)
end

function PANEL:SetRange(r, c, text)
	local row = self.cell[r]
	if not row then return end
	for i = 1, #text do
		local cc = c + i - 1
		if cc >= 1 and cc <= self.cols then
			row[cc] = new_cell(text:sub(i, i), self.fg, self.bg)
		end
	end
end

function PANEL:ClearRow(r)
	self.cell[r] = blank_row(self.cols, self.fg, self.bg)
end

local function copy_row(row)
	local out = {}
	for i = 1, #row do out[i] = row[i] end
	return out
end

function PANEL:PushScrollback(row)
	self.scrollback[#self.scrollback + 1] = copy_row(row)
	if #self.scrollback > MAX_SCROLLBACK then
		table.remove(self.scrollback, 1)
	end
	if self.view_offset > 0 then
		self.view_offset = math.min(self.view_offset + 1, #self.scrollback)
	end
end

function PANEL:ScrollUp(n)
	for _ = 1, n do
		if self.scroll_top == 1 and self.scroll_bot == self.rows and not self.alt_screen then
			self:PushScrollback(self.cell[1])
		end
		if self.scroll_top == 1 and self.scroll_bot == self.rows then
			table.remove(self.cell, 1)
			self.cell[self.rows] = blank_row(self.cols, self.fg, self.bg)
		else
			for r = self.scroll_top, self.scroll_bot - 1 do
				self.cell[r] = self.cell[r + 1] or blank_row(self.cols, self.fg, self.bg)
			end
			self:ClearRow(self.scroll_bot)
		end
	end
end

function PANEL:ScrollDown(n)
	for _ = 1, n do
		if self.scroll_top == 1 and self.scroll_bot == self.rows then
			table.remove(self.cell, self.rows)
			table.insert(self.cell, 1, blank_row(self.cols, self.fg, self.bg))
		else
			for r = self.scroll_bot, self.scroll_top + 1, -1 do
				self.cell[r] = self.cell[r - 1] or blank_row(self.cols, self.fg, self.bg)
			end
			self:ClearRow(self.scroll_top)
		end
	end
end

function PANEL:EnterAltScreen()
	if self.alt_screen then return end
	self.alt_screen = true
	self.alt_saved = {
		cell = {},
		cx = self.cx, cy = self.cy,
		fg = self.fg, bg = self.bg,
		top = self.scroll_top, bot = self.scroll_bot,
	}
	for r = 1, self.rows do self.alt_saved.cell[r] = self.cell[r] end
	self.scroll_top, self.scroll_bot = 1, self.rows
	for r = 1, self.rows do self.cell[r] = blank_row(self.cols, self.bg, self.bg) end
	self.cx, self.cy = 1, 1
end

function PANEL:ExitAltScreen()
	if not self.alt_screen then return end
	self.alt_screen = false
	if self.alt_saved then
		for r = 1, self.rows do
			self.cell[r] = self.alt_saved.cell[r] or blank_row(self.cols, self.bg, self.bg)
		end
		self.cx, self.cy = self.alt_saved.cx, self.alt_saved.cy
		self.fg, self.bg = self.alt_saved.fg, self.alt_saved.bg
		self.scroll_top, self.scroll_bot = self.alt_saved.top, self.alt_saved.bot
		self.alt_saved = nil
	end
end

function PANEL:SetCursor(x, y)
	self.cx = clamp(x or 1, 1, self.cols)
	self.cy = clamp(y or 1, 1, self.rows)
end

function PANEL:Newline()
	if self.cy >= self.scroll_bot then
		self:ScrollUp(1)
		self.cy = self.scroll_bot
	else
		self.cy = self.cy + 1
	end
end

function PANEL:PutChar(ch)
	self:SetCell(self.cy, self.cx, ch)
	self.cx = self.cx + 1
	if self.cx > self.cols then
		self.cx = 1
		self:Newline()
	end
end

-- ---------------------------------------------------------------------------
-- SGR / CSI handling
-- ---------------------------------------------------------------------------
function PANEL:ApplySGR(p)
	local i = 1
	while i <= #p do
		local n = p[i]
		if n == 0 then
			self.fg, self.bg = FG_DEFAULT, BG_DEFAULT
		elseif n == 1 or n == 2 or n == 22 then
			-- intensity: ignored (we don't render bold/dim)
		elseif n == 7 then
			self.fg, self.bg = self.bg, self.fg
		elseif n == 27 then
			self.fg, self.bg = FG_DEFAULT, BG_DEFAULT
		elseif n >= 30 and n <= 37 then
			self.fg = ANSI_COLORS[n - 30 + 1]
		elseif n == 38 then
			if p[i + 1] == 5 then i = i + 2
			elseif p[i + 1] == 2 then i = i + 4 end
		elseif n == 39 then
			self.fg = FG_DEFAULT
		elseif n >= 40 and n <= 47 then
			self.bg = ANSI_COLORS[n - 40 + 1]
		elseif n == 48 then
			if p[i + 1] == 5 then i = i + 2
			elseif p[i + 1] == 2 then i = i + 4 end
		elseif n == 49 then
			self.bg = BG_DEFAULT
		elseif n >= 90 and n <= 97 then
			self.fg = ANSI_COLORS[n - 90 + 9]
		elseif n >= 100 and n <= 107 then
			self.bg = ANSI_COLORS[n - 100 + 9]
		end
		i = i + 1
	end
end

function PANEL:HandleCSI(final, params_str, private_prefix)
	if private_prefix == "?" then
		local n = parse_int(params_str, 0)
		if final == "h" then
			if n == 25 then self.cursor_blink = true
			elseif n == 1000 or n == 1002 or n == 1003 then self.mouse_mode = n
			elseif n == 1006 then self.mouse_sgr = true
			elseif n == 1047 then self:EnterAltScreen()
			elseif n == 1048 then self.saved_cx, self.saved_cy = self.cx, self.cy
			elseif n == 1049 then
				self.saved_cx, self.saved_cy = self.cx, self.cy
				self:EnterAltScreen()
			end
		elseif final == "l" then
			if n == 25 then self.cursor_blink = false
			elseif n == 1000 or n == 1002 or n == 1003 then
				if self.mouse_mode == n then self.mouse_mode = 0 end
			elseif n == 1006 then self.mouse_sgr = false
			elseif n == 1047 then self:ExitAltScreen()
			elseif n == 1048 then self:SetCursor(self.saved_cx or 1, self.saved_cy or 1)
			elseif n == 1049 then
				self:ExitAltScreen()
				self:SetCursor(self.saved_cx or self.cx, self.saved_cy or self.cy)
			end
		end
		return
	end

	local p = parse_params(params_str, 0)

	if final == "H" or final == "f" then
		self:SetCursor(p[2] or 1, p[1] or 1)
	elseif final == "A" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(self.cx, self.cy - n)
	elseif final == "B" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(self.cx, self.cy + n)
	elseif final == "C" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(self.cx + n, self.cy)
	elseif final == "D" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(self.cx - n, self.cy)
	elseif final == "E" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(1, self.cy + n)
	elseif final == "F" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(1, self.cy - n)
	elseif final == "G" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(n, self.cy)
	elseif final == "d" then
		local n = p[1] or 0; if n < 1 then n = 1 end
		self:SetCursor(self.cx, n)
	elseif final == "J" then
		local n = p[1] or 0
		if n == 0 then
			-- cursor to end of screen
			self:SetRange(self.cy, self.cx, string.rep(" ", self.cols - self.cx + 1))
			for r = self.cy + 1, self.rows do self:ClearRow(r) end
		elseif n == 1 then
			for r = 1, self.cy - 1 do self:ClearRow(r) end
			self:SetRange(self.cy, 1, string.rep(" ", self.cx))
		else
			for r = 1, self.rows do self:ClearRow(r) end
			self.scrollback = {}
			self.view_offset = 0
		end
	elseif final == "K" then
		local n = p[1] or 0
		if n == 0 then
			self:SetRange(self.cy, self.cx, string.rep(" ", self.cols - self.cx + 1))
		elseif n == 1 then
			self:SetRange(self.cy, 1, string.rep(" ", self.cx))
		else
			self:ClearRow(self.cy)
		end
	elseif final == "m" then
		self:ApplySGR(p)
	elseif final == "s" then
		self.saved_cx, self.saved_cy = self.cx, self.cy
	elseif final == "u" then
		self:SetCursor(self.saved_cx or 1, self.saved_cy or 1)
	elseif final == "r" then
		local top, bot = p[1] or 1, p[2] or self.rows
		if top < 1 then top = 1 end
		if bot > self.rows then bot = self.rows end
		if top < bot then
			self.scroll_top, self.scroll_bot = top, bot
		end
		self:SetCursor(1, 1)
	elseif final == "P" then
		local n = clamp(p[1] or 1, 1, self.cols - self.cx + 1)
		local row = self.cell[self.cy]
		if row then
			for c = self.cx, self.cols - n do row[c] = row[c + n] end
			for c = self.cols - n + 1, self.cols do row[c] = new_cell(" ", self.fg, self.bg) end
		end
	elseif final == "@" then
		local n = clamp(p[1] or 1, 1, self.cols - self.cx + 1)
		local row = self.cell[self.cy]
		if row then
			for c = self.cols, self.cx + n, -1 do row[c] = row[c - n] end
			for c = self.cx, math.min(self.cols, self.cx + n - 1) do
				row[c] = new_cell(" ", self.fg, self.bg)
			end
		end
	elseif final == "L" then
		self:ScrollDown(clamp(p[1] or 1, 1, self.rows))
	elseif final == "M" then
		self:ScrollUp(clamp(p[1] or 1, 1, self.rows))
	elseif final == "X" then
		self:SetRange(self.cy, self.cx, string.rep(" ", clamp(p[1] or 1, 1, self.cols - self.cx + 1)))
	elseif final == "c" or final == "n" then
		-- DA / DSR: ignore
	end
end

-- ---------------------------------------------------------------------------
-- Byte feed (VT100 state machine)
-- ---------------------------------------------------------------------------
function PANEL:WriteByte(b)
	b = band_byte(b)

	if self.state == 0 then
		if b == 27 then
			self.state = 1
		elseif b == 13 then -- CR
			self.cx = 1
		elseif b == 10 then -- LF
			self:Newline()
		elseif b == 9 then -- TAB
			local next_tab = math.floor((self.cx - 1) / 8) * 8 + 9
			if next_tab > self.cols then next_tab = self.cols + 1 end
			local spaces = next_tab - self.cx
			if spaces > 0 then
				self:SetRange(self.cy, self.cx, string.rep(" ", math.min(spaces, self.cols - self.cx + 1)))
				self.cx = self.cx + spaces
			end
			if self.cx > self.cols then self.cx = 1; self:Newline() end
		elseif b == 8 then -- BS
			if self.cx > 1 then self.cx = self.cx - 1 end
		elseif b == 7 or b == 0 then
			-- BEL / NUL ignored
		elseif b >= 32 and b < 127 then
			self:PutChar(string.char(b))
		elseif b >= 128 then
			self:PutChar(string.char(b))
		end

	elseif self.state == 1 then -- after ESC
		if b == 91 then self.state = 2; self.params = ""; self.csi_private = nil
		elseif b == 79 then self.state = 3
		elseif b == 99 then self:Reset()
		elseif b == 55 then self.saved_cx, self.saved_cy = self.cx, self.cy; self.state = 0
		elseif b == 56 then self:SetCursor(self.saved_cx or 1, self.saved_cy or 1); self.state = 0
		elseif b == 77 then -- RI: reverse index
			if self.cy <= self.scroll_top then self:ScrollDown(1)
			else self.cy = self.cy - 1 end
			self.state = 0
		elseif b == 35 or b == 40 or b == 41 or b == 42 or b == 43 then
			self.state = 4 -- discard next byte
		elseif b == 27 then
			-- stay in ESC
		else
			self.state = 0
		end

	elseif self.state == 2 then -- CSI
		local ch = string.char(b)
		if b >= 64 and b <= 126 then
			self:HandleCSI(ch, self.params, self.csi_private)
			self.state = 0
			self.params = ""
			self.csi_private = nil
		elseif b == 63 or b == 60 or b == 61 or b == 62 then
			self.csi_private = ch
		elseif (b >= 48 and b <= 57) or b == 59 then
			self.params = self.params .. ch
		elseif b == 27 then
			self.state = 1
			self.params = ""
			self.csi_private = nil
		elseif b >= 32 and b <= 47 then
			self.params = self.params .. ch
		else
			self.state = 0
			self.params = ""
			self.csi_private = nil
		end

	elseif self.state == 3 then -- SS3: ignore output-side sequences
		self.state = 0

	elseif self.state == 4 then -- discard one byte
		self.state = 0
	end
end

function PANEL:WriteString(s)
	for i = 1, #s do self:WriteByte(string.byte(s, i)) end
end

-- ---------------------------------------------------------------------------
-- Scrollback view
-- ---------------------------------------------------------------------------
function PANEL:ScrollView(delta)
	local max_offset = #self.scrollback
	if delta == 0 then
		self.view_offset = 0
	else
		self.view_offset = clamp(self.view_offset + delta, 0, max_offset + 1)
	end
end

function PANEL:ReturnToLive()
	if self.view_offset ~= 0 then self.view_offset = 0 end
end

function PANEL:IsScrolled()
	return self.view_offset ~= 0
end

-- ---------------------------------------------------------------------------
-- Painting
-- ---------------------------------------------------------------------------
function PANEL:Paint(w, h)
	surface.SetDrawColor(BG_DEFAULT)
	surface.DrawRect(0, 0, w, h)

	surface.SetFont(FONT_NAME)
	local cw, ch = self.cw, self.ch
	local pad = 4
	local max_rows = math.min(self.rows, math.floor((h - pad) / ch))
	local offset = self.view_offset
	local sb = self.scrollback
	local sb_len = #sb

	for r = 1, max_rows do
		local y = pad + (r - 1) * ch
		local row

		if offset == 0 then
			row = self.cell[r]
		else
			-- Build a row from scrollback + live buffer.
			local from_bottom = max_rows - r
			local tfb = from_bottom + offset
			if tfb < self.rows then
				row = self.cell[self.rows - tfb]
			else
				local idx = sb_len - (tfb - self.rows)
				row = (idx >= 1 and idx <= sb_len) and sb[idx] or nil
			end
		end

		if not row then
			surface.SetDrawColor(BG_DEFAULT)
			surface.DrawRect(pad, y, self.cols * cw, ch)
		else
			-- Batch consecutive cells with identical backgrounds.
			local c = 1
			while c <= self.cols do
				local cell = row[c] or new_cell(" ")
				local bg = cell.bg or BG_DEFAULT
				local run_end = c
				while run_end < self.cols and row[run_end + 1] and (row[run_end + 1].bg or BG_DEFAULT) == bg do
					run_end = run_end + 1
				end
				surface.SetDrawColor(bg)
				surface.DrawRect(pad + (c - 1) * cw, y, (run_end - c + 1) * cw, ch)

				-- Batch consecutive cells with identical foreground into one DrawText.
				local tc = c
				while tc <= run_end do
					local tcell = row[tc] or new_cell(" ")
					local fg = tcell.fg or FG_DEFAULT
					local trun = tc
					local text = tcell.ch or " "
					while trun < run_end and row[trun + 1] and (row[trun + 1].fg or FG_DEFAULT) == fg do
						trun = trun + 1
						text = text .. (row[trun].ch or " ")
					end
					surface.SetTextColor(fg)
					surface.SetTextPos(pad + (tc - 1) * cw, y)
					surface.DrawText(text)
					tc = trun + 1
				end

				c = run_end + 1
			end
		end
	end

	-- Cursor (only in live view).
	if offset == 0 and self.cursor_blink and self.cy <= max_rows then
		if (CurTime() % 1) < 0.5 then
			local cell = self.cell[self.cy] and self.cell[self.cy][self.cx]
			local bg = cell and cell.bg or BG_DEFAULT
			local fg = cell and cell.fg or FG_DEFAULT
			local x = pad + (self.cx - 1) * cw
			local y = pad + (self.cy - 1) * ch
			surface.SetDrawColor(fg)
			surface.DrawRect(x, y, cw, ch)
			surface.SetTextColor(bg)
			surface.SetTextPos(x, y)
			surface.DrawText(cell and cell.ch or " ")
		end
	end

	-- Scrollback indicator.
	if offset > 0 then
		local label = offset > #sb and "-- Top of history --" or ("-- " .. offset .. " lines back --")
		surface.SetFont(FONT_NAME)
		surface.SetDrawColor(Color(220, 220, 220))
		surface.SetTextColor(Color(0, 0, 0))
		local lw = select(1, surface.GetTextSize(label))
		surface.DrawRect(w - lw - 12, 2, lw + 8, ch)
		surface.SetTextPos(w - lw - 8, 2)
		surface.DrawText(label)
	end
end

vgui.Register("RV32Terminal", PANEL, "Panel")
