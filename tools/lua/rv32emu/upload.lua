--[[
	upload.lua -- send files into the guest over the emulated UART.

	The guest has no network device, but it has base64 and a shell. GMod fetches
	the data (http.Fetch) or reads it from disk, base64-encodes it here and types
	`base64 -d > /tmp/file` + payload + Ctrl+D into the guest UART. Binary-safe
	and no kernel/driver changes needed.
]]

local M = {}

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function b64encode(data)
	local out = {}
	local i = 1
	local col = 0
	while i <= #data do
		local b0 = string.byte(data, i)
		local b1 = string.byte(data, i + 1)
		local b2 = string.byte(data, i + 2)
		local n = b0 * 65536 + (b1 or 0) * 256 + (b2 or 0)
		local c1 = math.floor(n / 262144) % 64
		local c2 = math.floor(n / 4096) % 64
		local c3 = b1 and (math.floor(n / 64) % 64) or 64
		local c4 = b2 and (n % 64) or 64
		out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1) ..
			(c3 == 64 and "=" or B64:sub(c3 + 1, c3 + 1)) ..
			(c4 == 64 and "=" or B64:sub(c4 + 1, c4 + 1))
		col = col + 4
		if col >= 76 then
			out[#out + 1] = "\n"
			col = 0
		end
		i = i + 3
	end
	if col > 0 then out[#out + 1] = "\n" end
	return table.concat(out)
end

local transfers = {}
-- The guest runs only a few milliseconds of CPU per game frame. Feeding the
-- UART faster than the guest drains it overflows the tty input queue and loses
-- bytes, so send tiny chunks and wait until the FIFO is almost empty.
local BYTES_PER_FRAME = 32
local FIFO_PAUSE = 96

local function pump()
	if #transfers == 0 then return end
	local t = transfers[1]
	if not IsValid(t.term) then
		table.remove(transfers, 1)
		if t.cb then t.cb(false, "terminal closed") end
		return
	end
	-- Wait for the guest to drain what we already sent.
	if t.term.kb_tail - t.term.kb_head > FIFO_PAUSE then return end

	local n = math.min(BYTES_PER_FRAME, #t.bytes - t.pos + 1)
	for i = 0, n - 1 do
		t.term:PushByte(t.bytes[t.pos + i])
	end
	t.pos = t.pos + n

	if t.pos > #t.bytes then
		table.remove(transfers, 1)
		t.term:WriteString("\r\n[upload] " .. t.path .. " (" .. t.size .. " bytes)\r\n")
		if t.exec then t.term:WriteString("[upload] chmod +x done\r\n") end
		if t.cb then t.cb(true, t.path) end
	end
end

hook.Add("Think", "RV32EMU_UploadPump", pump)

--[[
	M.Upload(term, data, guest_path, exec, callback)
		term       - RV32Terminal panel
		data       - binary string
		guest_path - destination in the guest (default /tmp/upload.bin)
		exec       - chmod +x afterwards
		callback   - function(ok, path_or_error)
]]
function M.Upload(term, data, guest_path, exec, callback)
	if not IsValid(term) or type(data) ~= "string" then
		if callback then callback(false, "bad arguments") end
		return
	end
	guest_path = guest_path or "/tmp/upload.bin"
	local payload = b64encode(data)
	local prefix = "\nbase64 -d > " .. guest_path .. "\n"
	local suffix = "\n" .. (exec and ("chmod +x " .. guest_path .. "\n") or "")
	local bytes = {}
	for i = 1, #prefix do bytes[#bytes + 1] = string.byte(prefix, i) end
	for i = 1, #payload do bytes[#bytes + 1] = string.byte(payload, i) end
	-- EOF must come BEFORE the chmod command, otherwise base64 -d swallows it.
	bytes[#bytes + 1] = 4 -- Ctrl+D: end of input for base64 -d
	for i = 1, #suffix do bytes[#bytes + 1] = string.byte(suffix, i) end

	transfers[#transfers + 1] = {
		term = term,
		bytes = bytes,
		pos = 1,
		path = guest_path,
		size = #data,
		exec = exec and true or false,
		cb = callback,
	}
	term:RequestFocus()
end

--[[
	M.Download(term, url, guest_path, exec, callback)
	Uses Garry's Mod's http.Fetch on the host side.
]]
function M.Download(term, url, guest_path, exec, callback)
	http.Fetch(url,
		function(body, len, headers, code)
			if code ~= 200 then
				if callback then callback(false, "HTTP " .. tostring(code)) end
				return
			end
			M.Upload(term, body, guest_path, exec, callback)
		end,
		function(err)
			if callback then callback(false, err) end
		end)
end

-- Read a local file through the GMod virtual filesystem.
function M.ReadFile(path)
	local data = file.Read(path, "DATA") or file.Read(path, "GAME")
	return data
end

M.b64encode = b64encode

return M
