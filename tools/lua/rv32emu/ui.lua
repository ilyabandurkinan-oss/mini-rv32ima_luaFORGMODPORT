--[[
	ui.lua -- Derma window and frame-paced execution loop for the RV32 emulator.
]]

include("rv32emu/vtterm.lua") -- registers the RV32Terminal panel

local emulator = include("rv32emu/emulator.lua")
local upload   = include("rv32emu/upload.lua")

local M = {}

M.ActiveFrame = nil

-- Runtime-tunable execution budget. `budget_ms` is the maximum amount of CPU
-- time the emulator may use per game frame; set it from the Speed button or
-- `rv32budget <ms>`. Higher values run Linux faster but can lower game FPS.
M.FrameBudgetMs = 0        -- 0 = uncapped by default
M.MaxChunk = 20000000      -- 20M instructions per frame in MAX mode (5700X: go wild)
local MIN_CHUNK = 1000

local function log(msg)
	Msg("[rv32emu] " .. tostring(msg) .. "\n")
end

local function clamp(v, lo, hi)
	if v < lo then return lo end
	if v > hi then return hi end
	return v
end

local PANEL = {}

function PANEL:Init()
	self:SetSize(1000, 660)
	self:SetTitle("mini-rv32ima -- Linux on RV32 (Garry's Mod)")
	self:SetDraggable(true)
	self:SetSizable(true)
	self:Center()
	self:MakePopup()

	self.emu = nil
	self.running = false
	self.budget_ms = M.FrameBudgetMs
	self.chunk = 20000
	self.mips = 0
	self.last_time = SysTime()
	self.exit_reason = ""

	-- Toolbar ---------------------------------------------------------------
	local bar = vgui.Create("DPanel", self)
	bar:Dock(TOP)
	bar:SetTall(34)
	bar.Paint = function(_, w, h)
		surface.SetDrawColor(40, 40, 46, 255)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(70, 70, 78, 255)
		surface.DrawRect(0, h - 1, w, 1)
	end

	local function add_button(text, wide, callback)
		local b = vgui.Create("DButton", bar)
		b:Dock(LEFT)
		b:SetWide(wide)
		b:DockMargin(6, 5, 0, 5)
		b:SetText(text)
		b.DoClick = callback
		return b
	end

	self.btn_boot = add_button("Boot", 56, function() self:Boot() end)
	self.btn_pause = add_button("Pause", 58, function() self:TogglePause() end)
	add_button("Reset", 58, function() self:Reset() end)
	add_button("Get URL", 70, function()
		Derma_StringRequest("Download into guest", "URL of a raw file:", "https://", function(url)
			self:Get(url)
		end)
	end)
	add_button("Upload...", 76, function()
		Derma_StringRequest("Upload local file", "Path in data/ or GAME:", "", function(path)
			self:Upload(path)
		end)
	end)
	add_button("Neofetch", 78, function() self:Neofetch() end)
	add_button("DOOM", 58, function() self:Doom() end)
	add_button("BAD APPLE", 82, function() self:BadApple() end)
	self.btn_speed = add_button("Speed: MAX", 88, function()
		Derma_StringRequest("CPU budget", "Max CPU time per game frame (ms).\n2 = gentle, 8 = default, 30 = fast but may drop FPS.\n0 = uncapped (MAX_CHUNK per frame).",
			tostring(self.budget_ms or M.FrameBudgetMs), function(v) self:SetBudget(tonumber(v)) end)
	end)
	add_button("Close", 56, function() self:Close() end)

	-- Status has its own full-width row: the button row is too wide to also
	-- hold a long "RUN MIPS ... PC ..." string without clipping it.
	local statusbar = vgui.Create("DPanel", self)
	statusbar:Dock(TOP)
	statusbar:SetTall(24)
	statusbar.Paint = function(_, w, h)
		surface.SetDrawColor(30, 30, 35, 255)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(70, 70, 78, 255)
		surface.DrawRect(0, h - 1, w, 1)
	end

	self.status = vgui.Create("DLabel", statusbar)
	self.status:Dock(FILL)
	self.status:DockMargin(10, 0, 8, 0)
	self.status:SetTextColor(Color(220, 220, 220))
	self.status:SetFont("DermaDefaultBold")
	self.status:SetText("Idle. Press Boot Linux to start the kernel.")

	-- Terminal ---------------------------------------------------------------
	self.term = vgui.Create("RV32Terminal", self)
	self.term:Dock(FILL)
	self.term:DockMargin(4, 4, 4, 4)
	self.term.OnQuitRequest = function()
		self:Shutdown("Stopped by user (Ctrl+T)")
	end

	-- Help strip -------------------------------------------------------------
	local help = vgui.Create("DLabel", self)
	help:Dock(BOTTOM)
	help:SetTall(20)
	help:DockMargin(8, 0, 8, 4)
	help:SetTextColor(Color(160, 160, 170))
	help:SetText("Type into the terminal. Arrows/F-keys work. Mouse wheel scrolls history when the guest has no mouse mode. Ctrl+T stops.")

	self.term:RequestFocus()
end

-- Set the per-frame CPU budget in milliseconds. 0 disables the time-based
-- adaptive limit and runs M.MaxChunk instructions every frame (may freeze).
function PANEL:SetBudget(ms)
	if not ms or ms < 0 or ms > 500 then return end
	self.budget_ms = ms
	if ms == 0 then
		self.btn_speed:SetText("Speed: MAX")
	else
		M.MaxChunk = 400000
		self.btn_speed:SetText("Speed: " .. math.floor(ms) .. "ms")
	end
	self.status:SetText(ms == 0 and "CPU budget: UNCAPPED (may drop FPS)"
		or ("CPU budget: " .. ms .. " ms per frame"))
end

function PANEL:Boot(options)
	options = options or {}

	local image, source = emulator.FindImage()
	if not image then
		self.status:SetText("ERROR: kernel image not found (expected rv32_data/Image in the addon)")
		log("kernel image not found")
		self.term:WriteString("\r\nERROR: kernel image not found. Expected addon/rv32_data/Image\r\n")
		return
	end

	self.term:Reset()
	self.term:ClearInput()
	self.term:WriteString("\r\n== mini-rv32ima (Garry's Mod / Derma) ==\r\n")
	self.term:WriteString("Loading " .. source .. " (" .. math.floor(#image / 1024) .. " KiB)...\r\n")

	local ok, emu = pcall(emulator.New, self.term, image, {
		ram_size = options.ram_size,
		cmdline = options.cmdline,
		dtb_file = options.dtb_file,
	})
	if not ok then
		self.status:SetText("ERROR: " .. tostring(emu))
		log("failed to create emulator: " .. tostring(emu))
		self.term:WriteString("\r\nERROR: " .. tostring(emu) .. "\r\n")
		return
	end

	self.emu = emu
	self.running = true
	self.exit_reason = ""
	self.chunk = 20000
	self.last_time = SysTime()
	self.btn_pause:SetText("Pause")
	self.btn_boot:SetText("Reboot")
	self.status:SetText(string.format("Booting... image=%d KiB RAM=%d MiB",
		math.floor(emu.image_bytes / 1024), math.floor(emu.ram_size / 1048576)))
	log("booted from " .. source)
	self.term:RequestFocus()
end

function PANEL:TogglePause()
	if not self.emu then self:Boot() return end
	self.running = not self.running
	self.btn_pause:SetText(self.running and "Pause" or "Resume")
	self.last_time = SysTime()
end

function PANEL:Reset()
	if not self.emu then self:Boot() return end
	self:Boot()
end

function PANEL:Shutdown(reason)
	self.running = false
	self.exit_reason = reason or ""
	self.btn_pause:SetText("Resume")
	self.status:SetText("Stopped: " .. self.exit_reason)
	log("stopped: " .. self.exit_reason)
	if self.emu then
		self.emu:DumpState(function(s) log(s) end)
	end
end

-- Download / upload helpers ---------------------------------------------------
local function guest_name(name)
	return "/tmp/" .. tostring(name or "download.bin"):gsub("[^%w%.%-_]", "_")
end

function PANEL:Get(url)
	if not url or url == "" then return end
	local name = url:match("([^/]+)$") or "download.bin"
	local path = guest_name(name)
	self.status:SetText("Downloading " .. url .. " ...")
	upload.Download(self.term, url, path, true, function(ok, res)
		self.status:SetText(ok and ("Downloaded " .. res .. " -- run: " .. path)
			or ("Download failed: " .. tostring(res)))
		self.term:RequestFocus()
	end)
end

function PANEL:Upload(path)
	if not path or path == "" then return end
	local data = upload.ReadFile(path)
	if not data then
		self.status:SetText("File not found: " .. path)
		return
	end
	local name = path:match("([^/\\]+)$") or "upload.bin"
	local dest = guest_name(name)
	self.status:SetText("Uploading " .. path .. " (" .. #data .. " bytes) ...")
	upload.Upload(self.term, data, dest, true, function(ok, res)
		self.status:SetText(ok and ("Uploaded " .. res .. " -- run: " .. dest)
			or ("Upload failed: " .. tostring(res)))
		self.term:RequestFocus()
	end)
end

-- Upload and run the bundled neofetch-style script.
function PANEL:Neofetch()
	local script = upload.ReadFile("rv32_data/rv32fetch.sh")
	if not script then
		self.status:SetText("rv32_data/rv32fetch.sh not found")
		return
	end
	self.status:SetText("Uploading rv32fetch ...")
	upload.Upload(self.term, script, "/tmp/rv32fetch", true, function(ok, res)
		if not ok then
			self.status:SetText("Upload failed: " .. tostring(res))
			return
		end
		local run = "sh /tmp/rv32fetch\n"
		for i = 1, #run do self.term:PushByte(string.byte(run, i)) end
		self.status:SetText("rv32fetch running in guest")
		self.term:RequestFocus()
	end)
end

-- Upload and run the RV32 bFLT raycaster built from doom_ascii.c.
function PANEL:Doom()
	local data = upload.ReadFile("rv32_data/doom_ascii")
	if not data then
		self.status:SetText("rv32_data/doom_ascii not found")
		return
	end
	self.status:SetText("Uploading DOOM (bFLT, " .. math.floor(#data / 1024) .. " KiB)...")
	upload.Upload(self.term, data, "/tmp/doom", true, function(ok, res)
		if not ok then
			self.status:SetText("Upload failed: " .. tostring(res))
			return
		end
		local cmd = "/tmp/doom\n"
		for i = 1, #cmd do self.term:PushByte(string.byte(cmd, i)) end
		self.status:SetText("DOOM running in guest (q = quit)")
		self.term:RequestFocus()
	end)
end

-- Upload and run the tiny RV32 player; the frame stream itself is already in
-- guest RAM at 0x81000000 (loaded by emulator.lua at boot).
function PANEL:BadApple()
	local data = upload.ReadFile("rv32_data/badapple_ascii")
	if not data then
		self.status:SetText("rv32_data/badapple_ascii not found")
		return
	end
	self.status:SetText("Uploading BAD APPLE player (" .. #data .. " bytes)...")
	upload.Upload(self.term, data, "/tmp/badapple", true, function(ok, res)
		if not ok then
			self.status:SetText("Upload failed: " .. tostring(res))
			return
		end
		local cmd = "/tmp/badapple\n"
		for i = 1, #cmd do self.term:PushByte(string.byte(cmd, i)) end
		self.status:SetText("BAD APPLE playing (80x28, 15 fps, ~3m52s)")
		self.term:RequestFocus()
	end)
end

function PANEL:OnClose()
	if M.ActiveFrame == self then M.ActiveFrame = nil end
end

-- Frame-paced stepping -------------------------------------------------------
local function think()
	local f = M.ActiveFrame
	if not IsValid(f) or not f.running or not f.emu then return end

	local now = SysTime()
	local elapsed_us = (now - f.last_time) * 1000000
	f.last_time = now
	if elapsed_us < 0 then elapsed_us = 0 end
	if elapsed_us > 1000000 then elapsed_us = 1000000 end

	local t0 = SysTime()
	local ret = f.emu:Step(f.chunk, elapsed_us)
	local dur = SysTime() - t0

	-- Adapt the batch size using the measured instruction rate. Do not grow
	-- it while the guest is in WFI (0 instructions): otherwise the first busy
	-- frame after an idle period would run a huge batch and freeze the game.
	local executed = f.emu.last_executed or 0
	local budget = f.budget_ms or M.FrameBudgetMs
	if budget == 0 then
		-- Truly uncapped: always run the maximum batch. The adaptive formula
		-- would otherwise compute 0 * rate = 0 and clamp down to MIN_CHUNK.
		f.chunk = M.MaxChunk
		if executed > 0 then f.mips = executed / math.max(dur, 0.00005) / 1000000 end
	elseif executed > 0 then
		local rate = executed / math.max(dur, 0.00005)
		f.chunk = clamp(math.floor(budget / 1000 * rate), MIN_CHUNK, M.MaxChunk)
		f.mips = rate / 1000000
	else
		f.mips = 0
	end

	if ret == 0 or ret == 1 then
		-- Normal completion or WFI (the guest sleeps until the next timer tick).
	elseif ret == 3 then
		f:Shutdown("FAULT -- execution terminated")
		return
	elseif ret == 0x5555 then
		f.term:WriteString("\r\n[guest requested poweroff]\r\n")
		f:Shutdown("Poweroff")
		return
	elseif ret == 0x7777 then
		f.term:WriteString("\r\n[guest requested reboot]\r\n")
		f:Shutdown("Restart requested")
		return
	else
		f:Shutdown(string.format("Unknown failure: %d", ret))
		return
	end

	f.status:SetText(string.format(
		"RUN  MIPS %.2f | instr %d | %s",
		f.mips, f.emu.instructions, f.emu:Summary()))
end

hook.Add("Think", "RV32EMU_Think", think)

-- Keep the chat window from stealing keystrokes while the VM panel is open.
hook.Add("StartChat", "RV32EMU_BlockChat", function()
	if IsValid(M.ActiveFrame) then return true end
end)

vgui.Register("RV32Frame", PANEL, "DFrame")

function M.Open(opts)
	if IsValid(M.ActiveFrame) then
		M.ActiveFrame:MakePopup()
		M.ActiveFrame:RequestFocus()
		return M.ActiveFrame
	end
	local f = vgui.Create("RV32Frame")
	M.ActiveFrame = f
	if not opts or opts.boot ~= false then f:Boot(opts) end
	return f
end

function M.Close()
	if IsValid(M.ActiveFrame) then M.ActiveFrame:Close() end
	M.ActiveFrame = nil
end

function M.Get(url)
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:Get(url) end
end

function M.Upload(path)
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:Upload(path) end
end

function M.Neofetch()
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:Neofetch() end
end

function M.Doom()
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:Doom() end
end

function M.BadApple()
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:BadApple() end
end

function M.SetBudget(ms)
	if not IsValid(M.ActiveFrame) then M.Open() end
	if IsValid(M.ActiveFrame) then M.ActiveFrame:SetBudget(ms) end
end

-- Set the hard cap used in uncapped (MAX) mode. Any value from 1k to 200M.
function M.SetMaxChunk(n)
	n = tonumber(n)
	if not n then return end
	M.MaxChunk = math.floor(clamp(n, 1000, 200000000))
end

return M
