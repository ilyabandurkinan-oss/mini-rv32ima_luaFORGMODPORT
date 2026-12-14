--[[
	mini-rv32ima for Garry's Mod -- client-side entry point.

	Console command: rv32emu
	Chat command:    !rv32 / !rv32emu
]]

if CLIENT then
	local ui

	local function open()
		ui = ui or include("rv32emu/ui.lua")
		ui.Open()
	end

	concommand.Add("rv32emu", function(ply, cmd, args)
		open()
	end)

	-- Download a raw URL into the guest's /tmp over the emulated UART.
	concommand.Add("rv32get", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.Get(args[1])
	end)

	-- Upload a local file (from data/ or the GAME path) into the guest.
	concommand.Add("rv32upload", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.Upload(args[1])
	end)

	-- Upload and run the bundled neofetch-style script.
	concommand.Add("rv32fetch", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.Neofetch()
	end)

	-- Upload and run the RV32 bFLT ASCII raycaster.
	concommand.Add("rv32doom", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.Doom()
	end)

	-- Upload and run the Bad Apple!! ASCII player (frame stream lives in RAM).
	concommand.Add("rv32badapple", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.BadApple()
	end)

	-- CPU budget per game frame in milliseconds (0 = uncapped).
	concommand.Add("rv32budget", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.SetBudget(tonumber(args[1]))
	end)

	-- Instruction cap used in uncapped MAX mode (1000 .. 200000000).
	concommand.Add("rv32max", function(ply, cmd, args)
		ui = ui or include("rv32emu/ui.lua")
		ui.SetMaxChunk(args[1])
		Msg("[rv32emu] MAX chunk = " .. ui.MaxChunk .. " instructions/frame\n")
	end)

	hook.Add("OnPlayerChat", "RV32EMU_ChatCommand", function(ply, text, team_only, dead)
		if ply ~= LocalPlayer() then return end
		local t = text:lower():gsub("^%s+", ""):gsub("%s+$", "")
		if t == "!rv32" or t == "!rv32emu" then
			open()
			return true
		end
	end)

	Msg("[rv32emu] loaded. Type 'rv32emu' in the console (or !rv32 in chat) to open the emulator.\n")
end
