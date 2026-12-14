--[[
	emulator.lua -- Garry's Mod glue around mini-rv32ima.lua.

	Handles image loading, DTB setup, CPU state initialization, the MMIO
	callbacks (UART / CLINT / SYSCON) and stepping the emulator.
]]

local rv32 = include("rv32emu/mini-rv32ima.lua")

local M = {}

local RAM_DEFAULT = 64 * 1024 * 1024

-- Try several locations for the kernel image.
function M.FindImage()
	local candidates = {
		{ "rv32_data/Image", "GAME" },
		{ "rv32_data/Image", "MOD" },
		{ "rv32emu/Image", "DATA" },
		{ "rv32_data/Image", "DATA" },
	}
	for _, c in ipairs(candidates) do
		local data = file.Read(c[1], c[2])
		if data and #data > 1024 then
			return data, c[1] .. " (" .. c[2] .. ")"
		end
	end
	return nil
end

-- Parse a path option: decimal, 0x hex or 0-prefixed octal.
local function parse_number(s, default)
	if not s or s == "" then return default end
	local n
	if s:sub(1, 2) == "0x" or s:sub(1, 2) == "0X" then
		n = tonumber(s:sub(3), 16)
	elseif s:sub(1, 1) == "0" and #s > 1 then
		n = tonumber(s:sub(2), 8)
	else
		n = tonumber(s)
	end
	return n or default
end

--[[
	M.New(term, image_data, options) -> emulator object

	options (all optional):
		ram_size       - bytes (default 64 MiB)
		dtb_file       - string data to use instead of the built-in DTB, or false to disable
		cmdline        - kernel command line override
		fail_on_faults - stop on the first trap
]]
function M.New(term, image_data, options)
	options = options or {}

	local ram_amt = parse_number(options.ram_size, RAM_DEFAULT)
	if ram_amt < 4 * 1024 * 1024 then ram_amt = RAM_DEFAULT end

	local mem = {}
	local word_idx = 0
	local len = #image_data

	-- Little-endian 32-bit words. string.byte(s, i, i+3) returns four bytes
	-- in a single call, which keeps the 2.5 MiB load reasonably quick.
	local i = 1
	while i + 3 <= len do
		local b0, b1, b2, b3 = string.byte(image_data, i, i + 3)
		mem[word_idx] = b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
		word_idx = word_idx + 1
		i = i + 4
	end
	-- Tail bytes (< 4), if the image is not word-aligned.
	if i <= len then
		local b0, b1, b2 = string.byte(image_data, i, len)
		mem[word_idx] = (b0 or 0) + (b1 or 0) * 256 + (b2 or 0) * 65536
		word_idx = word_idx + 1
	end

	local image_bytes = word_idx * 4
	if image_bytes > ram_amt then
		error(string.format("Kernel image (%d bytes) does not fit into %d bytes of RAM", image_bytes, ram_amt))
	end

	-- Bad Apple frame stream. Dropping it straight into guest RAM avoids
	-- pushing ~350 KiB through the (very slow) emulated UART. The tiny
	-- freestanding player reads it from guest address 0x81000000.
	local BADAPPLE_OFFSET = 0x01000000
	local badapple = file.Read("rv32_data/badapple.dat", "GAME")
	if badapple and #badapple > 32 and ram_amt >= BADAPPLE_OFFSET + #badapple then
		rv32.load_image(mem, badapple, BADAPPLE_OFFSET)
	end

	-- -----------------------------------------------------------------------
	-- DTB setup
	-- -----------------------------------------------------------------------
	local dtb_ptr = 0
	local use_dtb = options.dtb_file ~= false

	if use_dtb then
		local dtb_str = options.dtb_file or rv32.default_dtb
		local dtb_len = #dtb_str
		if dtb_len > 0 then
			dtb_ptr = ram_amt - dtb_len - rv32.STATE_SIZE
			rv32.load_image(mem, dtb_str, dtb_ptr)

			-- Kernel command line override at dtb+0xc0 (54 bytes max).
			if options.cmdline and options.cmdline ~= "" then
				rv32.load_image(mem, options.cmdline:sub(1, 54) .. "\0", dtb_ptr + 0xc0)
			end

			-- Patch the RAM size encoded in the DTB (big-endian word at +0x13c).
			local idx = math.floor(dtb_ptr / 4) + math.floor(0x13c / 4)
			if (mem[idx] or 0) == 0x00c0ff03 then
				local v = dtb_ptr
				local b0 = math.floor(v / 16777216) % 256
				local b1 = math.floor(v / 65536) % 256
				local b2 = math.floor(v / 256) % 256
				local b3 = v % 256
				mem[idx] = b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
			end
		end
	end

	-- -----------------------------------------------------------------------
	-- CPU state
	-- -----------------------------------------------------------------------
	local state = rv32.new_state()
	state.pc = rv32.RAM_IMAGE_OFFSET
	state.regs[10] = 0 -- hart id
	state.regs[11] = (dtb_ptr ~= 0) and (dtb_ptr + rv32.RAM_IMAGE_OFFSET) or 0
	state.extraflags = 3 -- machine mode

	local obj = {
		state = state,
		mem = mem,
		ram_size = ram_amt,
		image_bytes = image_bytes,
		dtb_ptr = dtb_ptr,
		term = term,
		exit_code = 0,
		instructions = 0,
		start_time = SysTime(),
	}

	-- -----------------------------------------------------------------------
	-- MMIO environment
	-- -----------------------------------------------------------------------
	local env = {
		ram_size = ram_amt,
		fail_on_all_faults = options.fail_on_faults and true or false,
	}

	function env.HandleControlStore(addy, val)
		if addy == 0x10000000 then
			-- 8250/16550 UART data buffer: guest TX -> terminal
			term:WriteByte(val)
		elseif addy == 0x11004004 then
			state.timermatchh = val
		elseif addy == 0x11004000 then
			state.timermatchl = val
		elseif addy == 0x11100000 then
			-- SYSCON: reboot / poweroff / shutdown
			return true
		end
		return false
	end

	function env.HandleControlLoad(addy)
		if addy == 0x10000005 then
			-- UART line status: TX empty/ready + RX data-ready bit
			return 0x60 + (term:HasInput() and 1 or 0)
		elseif addy == 0x10000000 then
			return term:PopByte() or 0
		elseif addy == 0x1100bffc then
			return state.timerh
		elseif addy == 0x1100bff8 then
			return state.timerl
		end
		return 0
	end

	function env.OtherCSRWrite(csrno, value)
		if csrno == 0x136 then
			term:WriteString(tostring(value))
		elseif csrno == 0x137 then
			term:WriteString(string.format("%08x", value))
		elseif csrno == 0x138 then
			local ptr = value - rv32.RAM_IMAGE_OFFSET
			if ptr >= 0 and ptr < ram_amt then
				local s = {}
				local ofs = ptr
				while ofs < ram_amt and #s < 4096 do
					local word = mem[bit.rshift(ofs, 2)] or 0
					local b = bit.band(bit.rshift(word, bit.band(ofs, 3) * 8), 0xFF)
					if b == 0 then break end
					s[#s + 1] = string.char(b)
					ofs = ofs + 1
				end
				if #s > 0 then term:WriteString(table.concat(s)) end
			end
		elseif csrno == 0x139 then
			term:WriteByte(value)
		end
	end

	function env.OtherCSRRead(csrno)
		if csrno == 0x140 then
			if not term:HasInput() then return -1 end
			return term:PopByte()
		end
		return 0
	end

	obj.env = env

	-- Step the CPU. Returns the raw code from MiniRV32IMAStep.
	function obj:Step(count, elapsed_us)
		elapsed_us = elapsed_us or 0
		if elapsed_us < 0 then elapsed_us = 0 end
		if elapsed_us > 0xFFFFFFFF then elapsed_us = 0xFFFFFFFF end
		local cycle_before = self.state.cyclel
		local ret = rv32.MiniRV32IMAStep(self.state, self.mem, self.env, 0, elapsed_us, count)
		-- Count real executed instructions (WFI returns without executing any).
		self.last_executed = (self.state.cyclel - cycle_before) % 4294967296
		self.instructions = self.instructions + self.last_executed
		return ret
	end

	function obj:DumpState(print_fn)
		rv32.DumpState(self.state, self.mem, print_fn)
	end

	function obj:Summary()
		local s = self.state
		-- Keep it short: the status bar is a single line.
		return string.format("PC=%08x cyc=%08x%08x a0=%08x a1=%08x",
			s.pc, s.cycleh, s.cyclel, s.regs[10] or 0, s.regs[11] or 0)
	end

	return obj
end

M.RAM_DEFAULT = RAM_DEFAULT
M.core = rv32

return M
