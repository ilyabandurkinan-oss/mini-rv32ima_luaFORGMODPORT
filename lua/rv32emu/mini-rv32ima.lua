-- Based on mini-rv32ima by Charles Lohr (https://github.com/cnlohr/mini-rv32ima)
-- Lua port: mini-rv32ima.lua
--

-- Designed to run on any Lua 5.1 compatible interpreter.
-- On CC:Tweaked (Cobalt), uses the built-in bit32 library.
-- On plain Lua 5.1, falls back to LuaJIT's "bit" library or pure-math polyfills.
--
-- Memory model: RAM is stored as a Lua table indexed by (byte_offset / 4),
-- each value is a 32-bit unsigned integer (0 to 4294967295).
-- All addresses used with LOAD/STORE are byte offsets into the RAM image,
-- NOT virtual addresses (the RAM_IMAGE_OFFSET has already been subtracted).

local M = {}

-- ===========================================================================
-- Bitwise compatibility shim
-- Priority: global bit (LuaJIT / Garry's Mod) > bit32 (Cobalt) > require("bit") > polyfill
-- ===========================================================================
-- Capture the global before the local declaration below shadows it.
local _gmod_bit = bit
local bit
do
    if type(_gmod_bit) == "table" and type(_gmod_bit.band) == "function" then
        -- LuaJIT exports `bit` as a global (this is the case in Garry's Mod).
        bit = {
            band    = _gmod_bit.band,
            bor     = _gmod_bit.bor,
            bxor    = _gmod_bit.bxor,
            bnot    = _gmod_bit.bnot,
            lshift  = _gmod_bit.lshift,
            rshift  = _gmod_bit.rshift,
            arshift = _gmod_bit.arshift,
            tobit   = _gmod_bit.tobit,
        }
    elseif type(_G.bit32) == "table" then
        -- Lua 5.2 / CC:Tweaked Cobalt — bit32 library available
        local b32 = _G.bit32
        bit = {
            band   = b32.band,
            bor    = b32.bor,
            bxor   = b32.bxor,
            bnot   = b32.bnot,
            lshift = b32.lshift,
            rshift = b32.rshift,    -- logical right shift
            arshift = b32.arshift,  -- arithmetic right shift
            tobit  = function(n) return b32.band(n, 0xFFFFFFFF) end,
        }
    elseif type(package) == "table" then
        -- Try LuaJIT "bit" library
        local ok, b = pcall(require, "bit")
        if ok and type(b) == "table" and type(b.band) == "function" then
            bit = {
                band    = b.band,
                bor     = b.bor,
                bxor    = b.bxor,
                bnot    = b.bnot,
                lshift  = b.lshift,
                rshift  = b.rshift,
                arshift = b.arshift,
                tobit   = b.tobit,
            }
        end
    end

    if not bit then
        -- Pure-math polyfill for stock Lua 5.1
        -- Uses 32-bit arithmetic, no external dependencies.
        local function toU32(n)
            n = n % 4294967296
            if n < 0 then n = n + 4294967296 end
            return n
        end

        local function band(a, b)
            a = toU32(a); b = toU32(b)
            local result = 0
            local bit_val = 1
            for _ = 1, 32 do
                if (a % 2 >= 1) and (b % 2 >= 1) then
                    result = result + bit_val
                end
                a = math.floor(a / 2)
                b = math.floor(b / 2)
                bit_val = bit_val * 2
            end
            return result
        end

        local function bor(a, b)
            a = toU32(a); b = toU32(b)
            local result = 0
            local bit_val = 1
            for _ = 1, 32 do
                if (a % 2 >= 1) or (b % 2 >= 1) then
                    result = result + bit_val
                end
                a = math.floor(a / 2)
                b = math.floor(b / 2)
                bit_val = bit_val * 2
            end
            return result
        end

        local function bxor(a, b)
            a = toU32(a); b = toU32(b)
            local result = 0
            local bit_val = 1
            for _ = 1, 32 do
                local ba = a % 2
                local bb = b % 2
                if ba ~= bb then
                    result = result + bit_val
                end
                a = math.floor(a / 2)
                b = math.floor(b / 2)
                bit_val = bit_val * 2
            end
            return result
        end

        local function bnot(a)
            return bxor(toU32(a), 0xFFFFFFFF)
        end

        local function lshift(a, n)
            a = toU32(a)
            if n < 0 then return math.floor(a / (2^(-n))) end
            if n >= 32 then return 0 end
            return toU32(a * (2^n))
        end

        local function rshift(a, n)
            a = toU32(a)
            if n < 0 then return toU32(a * (2^(-n))) end
            if n >= 32 then return 0 end
            return math.floor(a / (2^n))
        end

        local function arshift(a, n)
            a = toU32(a)
            if n <= 0 then return toU32(a * (2^(-n))) end
            if n >= 32 then
                -- sign-extend fully
                return (a >= 0x80000000) and 0xFFFFFFFF or 0
            end
            local shifted = math.floor(a / (2^n))
            if a >= 0x80000000 then
                -- Fill sign bits
                local fill = 0xFFFFFFFF - math.floor(0xFFFFFFFF / (2^n))
                shifted = bor(shifted, fill)
            end
            return shifted
        end

        bit = {
            band    = band,
            bor     = bor,
            bxor    = bxor,
            bnot    = bnot,
            lshift  = lshift,
            rshift  = rshift,
            arshift = arshift,
            tobit   = toU32,
        }
    end
end

-- Expose bit module for use within this file
local band    = bit.band
local bor     = bit.bor
local bxor    = bit.bxor
local bnot    = bit.bnot
local lshift  = bit.lshift
local rshift  = bit.rshift
local arshift = bit.arshift

-- ===========================================================================
-- Constants (matching mini-rv32ima.h)
-- ===========================================================================
local MINIRV32_RAM_IMAGE_OFFSET = 0x80000000
M.RAM_IMAGE_OFFSET = MINIRV32_RAM_IMAGE_OFFSET

-- sizeof(struct MiniRV32IMAState) in bytes
-- 32 regs * 4 + 16 additional uint32 fields = 128 + 64 = 192 bytes
local STATE_SIZE_BYTES = 192
M.STATE_SIZE = STATE_SIZE_BYTES

-- Pre-computed timer-interrupt bit constants (avoid lshift() calls in the hot path)
local MIP_MTIP     = 0x80        -- bit 7: machine timer interrupt pending/enabled
local MIP_MTIP_CLR = 0xFFFFFF7F  -- bnot(0x80): mask to clear MTIP

-- ===========================================================================
-- 32-bit helpers
-- ===========================================================================

-- Ensure value is in [0, 0xFFFFFFFF] (unsigned 32-bit).
-- IMPORTANT: LuaJIT's bit.band() returns a SIGNED 32-bit number, unlike
-- ComputerCraft's bit32.band(). Without the sign fix every address above
-- 0x7FFFFFFF becomes negative and the Linux kernel never boots.
local function toU32(v)
    v = band(v, 0xFFFFFFFF)
    if v < 0 then v = v + 4294967296 end
    return v
end

-- Interpret unsigned 32-bit value as signed 32-bit integer
-- Equivalent to C's (int32_t)v cast
-- Optimized: all callers pass uint32 values (from registers or bit ops),
-- so the inner toU32 guard is redundant and can be removed.
local function toS32(v)
    return v >= 0x80000000 and v - 0x100000000 or v
end

-- ===========================================================================
-- Memory operations
-- Memory is stored as a table: mem[word_index] = uint32_value
-- word_index = byte_offset / 4  (must be aligned for word ops)
-- For sub-word ops we read/modify/write the containing word.
-- ===========================================================================

-- LOAD4: load 32-bit word at byte offset ofs (must be 4-aligned)
-- Equivalent to: *(uint32_t*)(image + ofs)
local function LOAD4(mem, ofs)
    return mem[rshift(ofs, 2)] or 0
end

-- LOAD2: load 16-bit unsigned halfword at byte offset ofs
-- Equivalent to: *(uint16_t*)(image + ofs)
local function LOAD2(mem, ofs)
    local word_idx = rshift(ofs, 2)
    local word = mem[word_idx] or 0
    local byte_in_word = band(ofs, 3)  -- 0, 1, or 2 (for 16-bit)
    local shift = byte_in_word * 8
    return band(rshift(word, shift), 0xFFFF)
end

-- LOAD1: load 8-bit unsigned byte at byte offset ofs
-- Equivalent to: *(uint8_t*)(image + ofs)
local function LOAD1(mem, ofs)
    local word_idx = rshift(ofs, 2)
    local word = mem[word_idx] or 0
    local byte_in_word = band(ofs, 3)
    local shift = byte_in_word * 8
    return band(rshift(word, shift), 0xFF)
end

-- LOAD2_SIGNED: load 16-bit signed halfword at byte offset ofs
-- Equivalent to: *(int16_t*)(image + ofs)
local function LOAD2_SIGNED(mem, ofs)
    local v = LOAD2(mem, ofs)
    if v >= 0x8000 then return v - 0x10000 end
    return v
end

-- LOAD1_SIGNED: load 8-bit signed byte at byte offset ofs
-- Equivalent to: *(int8_t*)(image + ofs)
local function LOAD1_SIGNED(mem, ofs)
    local v = LOAD1(mem, ofs)
    if v >= 0x80 then return v - 0x100 end
    return v
end

-- STORE4: store 32-bit word at byte offset ofs
-- Equivalent to: *(uint32_t*)(image + ofs) = val
local function STORE4(mem, ofs, val)
    mem[rshift(ofs, 2)] = toU32(val)
end

-- STORE2: store 16-bit halfword at byte offset ofs
-- Equivalent to: *(uint16_t*)(image + ofs) = val
local function STORE2(mem, ofs, val)
    local word_idx = rshift(ofs, 2)
    local word = mem[word_idx] or 0
    local byte_in_word = band(ofs, 3)
    local shift = byte_in_word * 8
    -- Clear the 16 bits we're writing
    local mask = bnot(lshift(0xFFFF, shift))
    word = band(word, mask)
    word = bor(word, lshift(band(val, 0xFFFF), shift))
    mem[word_idx] = word
end

-- STORE1: store 8-bit byte at byte offset ofs
-- Equivalent to: *(uint8_t*)(image + ofs) = val
local function STORE1(mem, ofs, val)
    local word_idx = rshift(ofs, 2)
    local word = mem[word_idx] or 0
    local byte_in_word = band(ofs, 3)
    local shift = byte_in_word * 8
    -- Clear the byte we're writing
    local mask = bnot(lshift(0xFF, shift))
    word = band(word, mask)
    word = bor(word, lshift(band(val, 0xFF), shift))
    mem[word_idx] = word
end

-- ===========================================================================
-- Default 64MB DTB (from default64mbdtc.h)
-- This is the binary blob of the flattened device tree.
-- ===========================================================================
-- The DTB is 1536 bytes (0x600). We store it as a Lua string.
-- Each \xNN is a hex byte escape — supported by Lua 5.1+, Cobalt, etc.
local default_dtb_str = (
    "\xd0\x0d\xfe\xed\x00\x00\x06\x00\x00\x00\x00\x38\x00\x00\x05\x00" ..
    "\x00\x00\x00\x28\x00\x00\x00\x11\x00\x00\x00\x10\x00\x00\x00\x00" ..
    "\x00\x00\x00\xe3\x00\x00\x04\xc8\x00\x00\x00\x00\x00\x00\x00\x00" ..
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x02" ..
    "\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x0f\x00\x00\x00\x02" ..
    "\x00\x00\x00\x03\x00\x00\x00\x14\x00\x00\x00\x1b\x72\x69\x73\x63" ..
    "\x76\x2d\x6d\x69\x6e\x69\x6d\x61\x6c\x2d\x6e\x6f\x6d\x6d\x75\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x19\x00\x00\x00\x26\x72\x69\x73\x63" ..
    "\x76\x2d\x6d\x69\x6e\x69\x6d\x61\x6c\x2d\x6e\x6f\x6d\x6d\x75\x2c" ..
    "\x71\x65\x6d\x75\x00\x00\x00\x00\x00\x00\x00\x01\x63\x68\x6f\x73" ..
    "\x65\x6e\x00\x00\x00\x00\x00\x03\x00\x00\x00\x38\x00\x00\x00\x2c" ..
    "\x65\x61\x72\x6c\x79\x63\x6f\x6e\x3d\x75\x61\x72\x74\x38\x32\x35" ..
    "\x30\x2c\x6d\x6d\x69\x6f\x2c\x30\x78\x31\x30\x30\x30\x30\x30\x30" ..
    "\x30\x2c\x31\x30\x30\x30\x30\x30\x30\x20\x63\x6f\x6e\x73\x6f\x6c" ..
    "\x65\x3d\x74\x74\x79\x53\x30\x00\x00\x00\x00\x02\x00\x00\x00\x01" ..
    "\x6d\x65\x6d\x6f\x72\x79\x40\x38\x30\x30\x30\x30\x30\x30\x30\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x07\x00\x00\x00\x35\x6d\x65\x6d\x6f" ..
    "\x72\x79\x00\x00\x00\x00\x00\x03\x00\x00\x00\x10\x00\x00\x00\x41" ..
    "\x00\x00\x00\x00\x80\x00\x00\x00\x00\x00\x00\x00\x03\xff\xc0\x00" ..
    "\x00\x00\x00\x02\x00\x00\x00\x01\x63\x70\x75\x73\x00\x00\x00\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x01" ..
    "\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x0f\x00\x00\x00\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x45\x00\x0f\x42\x40" ..
    "\x00\x00\x00\x01\x63\x70\x75\x40\x30\x00\x00\x00\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x58\x00\x00\x00\x01\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x35\x63\x70\x75\x00\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x41\x00\x00\x00\x00\x00\x00\x00\x03" ..
    "\x00\x00\x00\x05\x00\x00\x00\x60\x6f\x6b\x61\x79\x00\x00\x00\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x06\x00\x00\x00\x1b\x72\x69\x73\x63" ..
    "\x76\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x08\x00\x00\x00\x67" ..
    "\x72\x76\x33\x32\x69\x6d\x61\x00\x00\x00\x00\x03\x00\x00\x00\x0b" ..
    "\x00\x00\x00\x71\x72\x69\x73\x63\x76\x2c\x6e\x6f\x6e\x65\x00\x00" ..
    "\x00\x00\x00\x01\x69\x6e\x74\x65\x72\x72\x75\x70\x74\x2d\x63\x6f" ..
    "\x6e\x74\x72\x6f\x6c\x6c\x65\x72\x00\x00\x00\x00\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x7a\x00\x00\x00\x01\x00\x00\x00\x03" ..
    "\x00\x00\x00\x00\x00\x00\x00\x8b\x00\x00\x00\x03\x00\x00\x00\x0f" ..
    "\x00\x00\x00\x1b\x72\x69\x73\x63\x76\x2c\x63\x70\x75\x2d\x69\x6e" ..
    "\x74\x63\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x58" ..
    "\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x01" ..
    "\x63\x70\x75\x2d\x6d\x61\x70\x00\x00\x00\x00\x01\x63\x6c\x75\x73" ..
    "\x74\x65\x72\x30\x00\x00\x00\x00\x00\x00\x00\x01\x63\x6f\x72\x65" ..
    "\x30\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\xa0" ..
    "\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x02" ..
    "\x00\x00\x00\x02\x00\x00\x00\x01\x73\x6f\x63\x00\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x03" ..
    "\x00\x00\x00\x04\x00\x00\x00\x0f\x00\x00\x00\x02\x00\x00\x00\x03" ..
    "\x00\x00\x00\x0b\x00\x00\x00\x1b\x73\x69\x6d\x70\x6c\x65\x2d\x62" ..
    "\x75\x73\x00\x00\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00\xa4" ..
    "\x00\x00\x00\x01\x75\x61\x72\x74\x40\x31\x30\x30\x30\x30\x30\x30" ..
    "\x30\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\xab" ..
    "\x01\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x10\x00\x00\x00\x41" ..
    "\x00\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x08\x00\x00\x00\x1b\x6e\x73\x31\x36" ..
    "\x38\x35\x30\x00\x00\x00\x00\x02\x00\x00\x00\x01\x70\x6f\x77\x65" ..
    "\x72\x6f\x66\x66\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04" ..
    "\x00\x00\x00\xbb\x00\x00\x55\x55\x00\x00\x00\x03\x00\x00\x00\x04" ..
    "\x00\x00\x00\xc1\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04" ..
    "\x00\x00\x00\xc8\x00\x00\x00\x04\x00\x00\x00\x03\x00\x00\x00\x10" ..
    "\x00\x00\x00\x1b\x73\x79\x73\x63\x6f\x6e\x2d\x70\x6f\x77\x65\x72" ..
    "\x6f\x66\x66\x00\x00\x00\x00\x02\x00\x00\x00\x01\x72\x65\x62\x6f" ..
    "\x6f\x74\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\xbb" ..
    "\x00\x00\x77\x77\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\xc1" ..
    "\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\xc8" ..
    "\x00\x00\x00\x04\x00\x00\x00\x03\x00\x00\x00\x0e\x00\x00\x00\x1b" ..
    "\x73\x79\x73\x63\x6f\x6e\x2d\x72\x65\x62\x6f\x6f\x74\x00\x00\x00" ..
    "\x00\x00\x00\x02\x00\x00\x00\x01\x73\x79\x73\x63\x6f\x6e\x40\x31" ..
    "\x31\x31\x30\x30\x30\x30\x30\x00\x00\x00\x00\x03\x00\x00\x00\x04" ..
    "\x00\x00\x00\x58\x00\x00\x00\x04\x00\x00\x00\x03\x00\x00\x00\x10" ..
    "\x00\x00\x00\x41\x00\x00\x00\x00\x11\x10\x00\x00\x00\x00\x00\x00" ..
    "\x00\x00\x10\x00\x00\x00\x00\x03\x00\x00\x00\x07\x00\x00\x00\x1b" ..
    "\x73\x79\x73\x63\x6f\x6e\x00\x00\x00\x00\x00\x02\x00\x00\x00\x01" ..
    "\x63\x6c\x69\x6e\x74\x40\x31\x31\x30\x30\x30\x30\x30\x30\x00\x00" ..
    "\x00\x00\x00\x03\x00\x00\x00\x10\x00\x00\x00\xcf\x00\x00\x00\x02" ..
    "\x00\x00\x00\x03\x00\x00\x00\x02\x00\x00\x00\x07\x00\x00\x00\x03" ..
    "\x00\x00\x00\x10\x00\x00\x00\x41\x00\x00\x00\x00\x11\x00\x00\x00" ..
    "\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x03\x00\x00\x00\x1b" ..
    "\x00\x00\x00\x1b\x73\x69\x66\x69\x76\x65\x2c\x63\x6c\x69\x6e\x74" ..
    "\x30\x00\x72\x69\x73\x63\x76\x2c\x63\x6c\x69\x6e\x74\x30\x00\x00" ..
    "\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x09" ..
    "\x23\x61\x64\x64\x72\x65\x73\x73\x2d\x63\x65\x6c\x6c\x73\x00\x23" ..
    "\x73\x69\x7a\x65\x2d\x63\x65\x6c\x6c\x73\x00\x63\x6f\x6d\x70\x61" ..
    "\x74\x69\x62\x6c\x65\x00\x6d\x6f\x64\x65\x6c\x00\x62\x6f\x6f\x74" ..
    "\x61\x72\x67\x73\x00\x64\x65\x76\x69\x63\x65\x5f\x74\x79\x70\x65" ..
    "\x00\x72\x65\x67\x00\x74\x69\x6d\x65\x62\x61\x73\x65\x2d\x66\x72" ..
    "\x65\x71\x75\x65\x6e\x63\x79\x00\x70\x68\x61\x6e\x64\x6c\x65\x00" ..
    "\x73\x74\x61\x74\x75\x73\x00\x72\x69\x73\x63\x76\x2c\x69\x73\x61" ..
    "\x00\x6d\x6d\x75\x2d\x74\x79\x70\x65\x00\x23\x69\x6e\x74\x65\x72" ..
    "\x72\x75\x70\x74\x2d\x63\x65\x6c\x6c\x73\x00\x69\x6e\x74\x65\x72" ..
    "\x72\x75\x70\x74\x2d\x63\x6f\x6e\x74\x72\x6f\x6c\x6c\x65\x72\x00" ..
    "\x63\x70\x75\x00\x72\x61\x6e\x67\x65\x73\x00\x63\x6c\x6f\x63\x6b" ..
    "\x2d\x66\x72\x65\x71\x75\x65\x6e\x63\x79\x00\x76\x61\x6c\x75\x65" ..
    "\x00\x6f\x66\x66\x73\x65\x74\x00\x72\x65\x67\x6d\x61\x70\x00\x69" ..
    "\x6e\x74\x65\x72\x72\x75\x70\x74\x73\x2d\x65\x78\x74\x65\x6e\x64" ..
    "\x65\x64\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ..
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
)

M.default_dtb = default_dtb_str
M.DTB_SIZE = #default_dtb_str  -- should be 1536

-- ===========================================================================
-- CPU State constructor
-- Mirrors struct MiniRV32IMAState from mini-rv32ima.h
-- ===========================================================================
function M.new_state()
    local state = {
        regs = {},          -- [0..31] = uint32
        pc = 0,
        mstatus = 0,
        cyclel = 0,
        cycleh = 0,
        timerl = 0,
        timerh = 0,
        timermatchl = 0,
        timermatchh = 0,
        mscratch = 0,
        mtvec = 0,
        mie = 0,
        mip = 0,
        mepc = 0,
        mtval = 0,
        mcause = 0,
        extraflags = 0,
    }
    for i = 0, 31 do
        state.regs[i] = 0
    end
    return state
end

-- ===========================================================================
-- load_image: load a binary string into the mem table starting at byte offset
-- (byte offset = 0 corresponds to mem[0] = first word)
-- ===========================================================================
function M.load_image(mem, data, byte_offset)
    byte_offset = byte_offset or 0
    local len = #data
    -- Process 4 bytes at a time for full words
    local i = 1
    local ofs = byte_offset
    while i + 3 <= len do
        local b0 = string.byte(data, i)
        local b1 = string.byte(data, i + 1)
        local b2 = string.byte(data, i + 2)
        local b3 = string.byte(data, i + 3)
        -- Little-endian: b0 is LSB
        local word = bor(bor(b0, lshift(b1, 8)), bor(lshift(b2, 16), lshift(b3, 24)))
        mem[rshift(ofs, 2)] = word
        i = i + 4
        ofs = ofs + 4
    end
    -- Handle remaining bytes (< 4)
    if i <= len then
        local word_idx = rshift(ofs, 2)
        local word = mem[word_idx] or 0
        local byte_in_word = 0
        while i <= len do
            local b = string.byte(data, i)
            local shift = byte_in_word * 8
            local mask = bnot(lshift(0xFF, shift))
            word = bor(band(word, mask), lshift(b, shift))
            i = i + 1
            byte_in_word = byte_in_word + 1
        end
        mem[word_idx] = word
    end
end

-- ===========================================================================
-- MiniRV32IMAStep
--
-- Direct 1:1 port of the MiniRV32IMAStep function from mini-rv32ima.h
--
-- Parameters:
--   state   : CPU state table (from M.new_state())
--   mem     : RAM memory table (word-indexed)
--   env     : environment callbacks table:
--               env.ram_size             (number, bytes)
--               env.HandleControlStore   (function(addy, val) -> bool)
--               env.HandleControlLoad    (function(addy) -> uint32)
--               env.OtherCSRWrite        (function(csrno, value))
--               env.OtherCSRRead         (function(csrno) -> int32)
--               env.PostExec             (function(pc, ir, trap) -> trap) [optional]
--               env.Warn                 (function(msg)) [optional]
--               env.fail_on_all_faults   (bool) [optional]
--   vProcAddress : unused (kept for API compat with C, pass 0)
--   elapsedUs    : microseconds elapsed since last call (uint32)
--   count        : max instructions to execute
--
-- Returns:
--   0        : normal exit (executed `count` instructions)
--   1        : WFI (wait for interrupt) — caller should sleep
--   3        : fault (fail_on_all_faults mode)
--   0x7777   : syscon restart
--   0x5555   : syscon poweroff
-- ===========================================================================
function M.MiniRV32IMAStep(state, mem, env, vProcAddress, elapsedUs, count)
    local ram_size = env.ram_size
    local HandleControlStore = env.HandleControlStore
    local HandleControlLoad  = env.HandleControlLoad
    local OtherCSRWrite      = env.OtherCSRWrite
    local OtherCSRRead       = env.OtherCSRRead
    local PostExec           = env.PostExec
    local fail_on_all_faults = env.fail_on_all_faults or false

    local regs = state.regs

    -- -----------------------------------------------------------------------
    -- Timer update
    -- Mirrors:
    --   uint32_t new_timer = CSR(timerl) + elapsedUs;
    --   if( new_timer < CSR(timerl) ) CSR(timerh)++;
    --   CSR(timerl) = new_timer;
    -- -----------------------------------------------------------------------
    local new_timer = toU32(state.timerl + elapsedUs)
    -- Check for overflow: if new_timer < old timerl, increment timerh
    -- In C, this is unsigned overflow. In Lua we compare with the raw sum.
    if new_timer < state.timerl then
        state.timerh = toU32(state.timerh + 1)
    end
    state.timerl = new_timer

    -- -----------------------------------------------------------------------
    -- Handle Timer interrupt
    -- Mirrors:
    --   if( ( CSR(timerh) > CSR(timermatchh) || (CSR(timerh)==CSR(timermatchh) &&
    --         CSR(timerl) > CSR(timermatchl)) ) && (CSR(timermatchh)||CSR(timermatchl)) )
    --   {
    --       CSR(extraflags) &= ~4;   // Clear WFI
    --       CSR(mip) |= 1<<7;        // Set MTIP
    --   }
    --   else
    --       CSR(mip) &= ~(1<<7);
    -- -----------------------------------------------------------------------
    local timerh       = state.timerh
    local timerl       = state.timerl
    local timermatchh  = state.timermatchh
    local timermatchl  = state.timermatchl

    if (timerh > timermatchh or (timerh == timermatchh and timerl > timermatchl))
       and (timermatchh ~= 0 or timermatchl ~= 0) then
        state.extraflags = band(state.extraflags, bnot(4))  -- Clear WFI bit
        state.mip = bor(state.mip, MIP_MTIP)               -- Set MTIP
    else
        state.mip = band(state.mip, MIP_MTIP_CLR)          -- Clear MTIP
    end

    -- -----------------------------------------------------------------------
    -- If WFI, don't run processor.
    -- Mirrors:
    --   if( CSR(extraflags) & 4 ) return 1;
    -- -----------------------------------------------------------------------
    if band(state.extraflags, 4) ~= 0 then
        return 1
    end

    -- -----------------------------------------------------------------------
    -- Local variables matching C function body
    -- -----------------------------------------------------------------------
    local trap  = 0
    local rval  = 0
    local pc    = state.pc
    local cycle = state.cyclel

    -- -----------------------------------------------------------------------
    -- Timer interrupt check (before instruction loop)
    -- Mirrors:
    --   if( (CSR(mip) & (1<<7)) && (CSR(mie) & (1<<7)) && (CSR(mstatus) & 0x8) )
    --   {
    --       trap = 0x80000007; pc -= 4;
    --   }
    --   else for(...)
    -- -----------------------------------------------------------------------
    if band(state.mip, MIP_MTIP) ~= 0
       and band(state.mie, MIP_MTIP) ~= 0
       and band(state.mstatus, 0x8) ~= 0 then
        -- Timer interrupt
        trap = 0x80000007
        pc = toU32(pc - 4)
    else
        -- ===================================================================
        -- Main instruction execution loop
        -- Mirrors: for( int icount = 0; icount < count; icount++ )
        -- ===================================================================
        for icount = 0, count - 1 do
            local ir = 0
            rval  = 0
            cycle = cycle + 1  -- toU32 mask deferred to write-back, saves band() every instruction

            -- Compute offset into RAM (subtract RAM_IMAGE_OFFSET from PC)
            -- Mirrors: uint32_t ofs_pc = pc - MINIRV32_RAM_IMAGE_OFFSET;
            local ofs_pc = toU32(pc - MINIRV32_RAM_IMAGE_OFFSET)

            if ofs_pc >= ram_size then
                -- Access violation on instruction read
                -- Mirrors: trap = 1 + 1; break;
                trap = 2  -- (1+1)
                break
            elseif band(ofs_pc, 3) ~= 0 then
                -- PC misaligned
                -- Mirrors: trap = 1 + 0; break;
                trap = 1  -- (1+0)
                break
            else
                -- Fetch instruction
                -- Mirrors: ir = MINIRV32_LOAD4(ofs_pc);
                ir = mem[rshift(ofs_pc, 2)] or 0

                -- Decode rd field: bits [11:7]
                -- Mirrors: uint32_t rdid = (ir >> 7) & 0x1f;
                local rdid = band(rshift(ir, 7), 0x1f)

                -- ============================================================
                -- Opcode decode: switch( ir & 0x7f )
                -- ============================================================
                local opcode = band(ir, 0x7f)

                if opcode == 0x37 then
                    -- LUI (0b0110111)
                    -- rval = ( ir & 0xfffff000 );
                    rval = band(ir, 0xfffff000)

                elseif opcode == 0x17 then
                    -- AUIPC (0b0010111)
                    -- rval = pc + ( ir & 0xfffff000 );
                    rval = toU32(pc + band(ir, 0xfffff000))

                elseif opcode == 0x6F then
                    -- JAL (0b1101111)
                    -- int32_t reladdy = ((ir & 0x80000000)>>11) | ((ir & 0x7fe00000)>>20)
                    --                 | ((ir & 0x00100000)>>9)  | ((ir&0x000ff000));
                    -- if( reladdy & 0x00100000 ) reladdy |= 0xffe00000; // Sign extend
                    -- rval = pc + 4;
                    -- pc = pc + reladdy - 4;
                    local reladdy = bor(
                        bor(rshift(band(ir, 0x80000000), 11), rshift(band(ir, 0x7fe00000), 20)),
                        bor(rshift(band(ir, 0x00100000), 9),  band(ir, 0x000ff000))
                    )
                    if band(reladdy, 0x00100000) ~= 0 then
                        reladdy = bor(reladdy, 0xffe00000)
                    end
                    rval = toU32(pc + 4)
                    pc   = toU32(pc + toS32(reladdy) - 4)

                elseif opcode == 0x67 then
                    -- JALR (0b1100111)
                    -- uint32_t imm = ir >> 20;
                    -- int32_t imm_se = imm | (( imm & 0x800 )?0xfffff000:0);
                    -- rval = pc + 4;
                    -- pc = ( (REG((ir>>15)&0x1f) + imm_se) & ~1) - 4;
                    local imm    = rshift(ir, 20)
                    local imm_se = bor(imm, (band(imm, 0x800) ~= 0) and 0xfffff000 or 0)
                    rval = toU32(pc + 4)
                    local rs1val = regs[band(rshift(ir, 15), 0x1f)]
                    -- (~1) = 0xFFFFFFFE
                    pc = toU32(band(toU32(rs1val + toS32(imm_se)), 0xFFFFFFFE) - 4)

                elseif opcode == 0x63 then
                    -- Branch (0b1100011)
                    -- BEQ, BNE, BLT, BGE, BLTU, BGEU
                    -- uint32_t immm4 = ((ir & 0xf00)>>7) | ((ir & 0x7e000000)>>20)
                    --                | ((ir & 0x80) << 4) | ((ir >> 31)<<12);
                    -- if( immm4 & 0x1000 ) immm4 |= 0xffffe000;
                    -- int32_t rs1 = REG((ir >> 15) & 0x1f);
                    -- int32_t rs2 = REG((ir >> 20) & 0x1f);
                    -- immm4 = pc + immm4 - 4;
                    -- rdid = 0;
                    local immm4 = bor(
                        bor(rshift(band(ir, 0xf00), 7), rshift(band(ir, 0x7e000000), 20)),
                        bor(lshift(band(ir, 0x80), 4), lshift(rshift(ir, 31), 12))
                    )
                    if band(immm4, 0x1000) ~= 0 then
                        immm4 = bor(immm4, 0xffffe000)
                    end
                    -- Note: rs1/rs2 read as raw uint32 from registers.
                    -- Signed comparisons use toS32(), unsigned use the raw value.
                    local rs1u = regs[band(rshift(ir, 15), 0x1f)]  -- uint32
                    local rs2u = regs[band(rshift(ir, 20), 0x1f)]  -- uint32
                    local rs1 = toS32(rs1u)  -- signed interpretation
                    local rs2 = toS32(rs2u)  -- signed interpretation
                    immm4 = toU32(pc + toS32(immm4) - 4)
                    rdid  = 0

                    local funct3 = band(rshift(ir, 12), 0x7)
                    if funct3 == 0 then
                        if rs1 == rs2 then pc = immm4 end
                    elseif funct3 == 1 then
                        if rs1 ~= rs2 then pc = immm4 end
                    elseif funct3 == 4 then
                        if rs1 < rs2 then pc = immm4 end
                    elseif funct3 == 5 then
                        if rs1 >= rs2 then pc = immm4 end
                    elseif funct3 == 6 then
                        -- BLTU: unsigned comparison (use raw uint32 values)
                        if rs1u < rs2u then pc = immm4 end
                    elseif funct3 == 7 then
                        -- BGEU: unsigned comparison (use raw uint32 values)
                        if rs1u >= rs2u then pc = immm4 end
                    else
                        trap = 3  -- (2+1) illegal instruction
                    end

                elseif opcode == 0x03 then
                    -- Load (0b0000011): LB, LH, LW, LBU, LHU
                    -- uint32_t rs1 = REG((ir >> 15) & 0x1f);
                    -- uint32_t imm = ir >> 20;
                    -- int32_t imm_se = imm | (( imm & 0x800 )?0xfffff000:0);
                    -- uint32_t rsval = rs1 + imm_se;
                    -- rsval -= MINIRV32_RAM_IMAGE_OFFSET;
                    -- if( rsval >= MINI_RV32_RAM_SIZE-3 ) { ... MMIO ... }
                    -- else { switch ... }
                    local rs1_idx = band(rshift(ir, 15), 0x1f)
                    local rs1val  = regs[rs1_idx]
                    local imm     = rshift(ir, 20)
                    local imm_se  = toS32(bor(imm, (band(imm, 0x800) ~= 0) and 0xfffff000 or 0))
                    local rsval   = toU32(rs1val + imm_se)
                    rsval = toU32(rsval - MINIRV32_RAM_IMAGE_OFFSET)

                    if rsval >= (ram_size - 3) then
                        -- MMIO region
                        rsval = toU32(rsval + MINIRV32_RAM_IMAGE_OFFSET)
                        -- if( MINIRV32_MMIO_RANGE(rsval) ) -- 0x10000000 <= rsval < 0x12000000
                        if rsval >= 0x10000000 and rsval < 0x12000000 then
                            rval = HandleControlLoad(rsval)
                        else
                            trap = 6  -- (5+1) load access fault
                            rval = rsval
                        end
                    else
                        local funct3 = band(rshift(ir, 12), 0x7)
                        if funct3 == 0 then
                            -- LB: signed byte (inlined)
                            local _w = mem[rshift(rsval, 2)] or 0
                            local _b = band(rshift(_w, band(rsval, 3) * 8), 0xFF)
                            rval = _b >= 0x80 and toU32(_b - 0x100) or _b
                        elseif funct3 == 1 then
                            -- LH: signed halfword (inlined)
                            local _w = mem[rshift(rsval, 2)] or 0
                            local _h = band(rshift(_w, band(rsval, 3) * 8), 0xFFFF)
                            rval = _h >= 0x8000 and toU32(_h - 0x10000) or _h
                        elseif funct3 == 2 then
                            -- LW: word (inlined)
                            rval = mem[rshift(rsval, 2)] or 0
                        elseif funct3 == 4 then
                            -- LBU: unsigned byte (inlined)
                            local _w = mem[rshift(rsval, 2)] or 0
                            rval = band(rshift(_w, band(rsval, 3) * 8), 0xFF)
                        elseif funct3 == 5 then
                            -- LHU: unsigned halfword (inlined)
                            local _w = mem[rshift(rsval, 2)] or 0
                            rval = band(rshift(_w, band(rsval, 3) * 8), 0xFFFF)
                        else
                            trap = 3  -- (2+1) illegal instruction
                        end
                    end

                elseif opcode == 0x23 then
                    -- Store (0b0100011): SB, SH, SW
                    -- uint32_t rs1 = REG((ir >> 15) & 0x1f);
                    -- uint32_t rs2 = REG((ir >> 20) & 0x1f);
                    -- uint32_t addy = ( (ir>>7)&0x1f ) | ( (ir&0xfe000000)>>20 );
                    -- if( addy & 0x800 ) addy |= 0xfffff000;
                    -- addy += rs1 - MINIRV32_RAM_IMAGE_OFFSET;
                    -- rdid = 0;
                    local rs1val = regs[band(rshift(ir, 15), 0x1f)]
                    local rs2val = regs[band(rshift(ir, 20), 0x1f)]
                    -- addy = sign-extended immediate (12-bit split: [11:5] from bits 31:25, [4:0] from bits 11:7)
                    local addy   = bor(band(rshift(ir, 7), 0x1f), rshift(band(ir, 0xfe000000), 20))
                    if band(addy, 0x800) ~= 0 then
                        addy = bor(addy, 0xfffff000)
                    end
                    -- addy += rs1 - MINIRV32_RAM_IMAGE_OFFSET (all uint32 arithmetic in C)
                    -- We use toU32 to enforce 32-bit wrap.
                    addy = toU32(toU32(addy) + rs1val - MINIRV32_RAM_IMAGE_OFFSET)
                    rdid = 0

                    if addy >= (ram_size - 3) then
                        -- MMIO
                        addy = toU32(addy + MINIRV32_RAM_IMAGE_OFFSET)
                        if addy >= 0x10000000 and addy < 0x12000000 then
                            -- MINIRV32_HANDLE_MEM_STORE_CONTROL( addy, rs2 )
                            -- In C: if( HandleControlStore( addy, val ) ) return val;
                            if HandleControlStore(addy, rs2val) then
                                -- The C macro returns early with `val` on non-zero return
                                -- meaning it's a syscon command — caller handles this
                                -- We store the addy/val for restart/poweroff detection
                                -- Actually in C: return val; which returns rs2val from MiniRV32IMAStep
                                -- But we need to save pc first
                                state.pc = toU32(pc + 4)
                                local ncl_sc = toU32(cycle)
                                if state.cyclel > ncl_sc then
                                    state.cycleh = toU32(state.cycleh + 1)
                                end
                                state.cyclel = ncl_sc
                                return rs2val
                            end
                        else
                            trap = 8  -- (7+1) store access fault
                            rval = addy
                        end
                    else
                        local funct3 = band(rshift(ir, 12), 0x7)
                        if funct3 == 0 then
                            -- SB (inlined)
                            local _wi = rshift(addy, 2)
                            local _sh = band(addy, 3) * 8
                            local _w  = mem[_wi] or 0
                            mem[_wi]  = bor(band(_w, bnot(lshift(0xFF, _sh))),
                                            lshift(band(rs2val, 0xFF), _sh))
                        elseif funct3 == 1 then
                            -- SH (inlined)
                            local _wi = rshift(addy, 2)
                            local _sh = band(addy, 3) * 8
                            local _w  = mem[_wi] or 0
                            mem[_wi]  = bor(band(_w, bnot(lshift(0xFFFF, _sh))),
                                            lshift(band(rs2val, 0xFFFF), _sh))
                        elseif funct3 == 2 then
                            -- SW (inlined)
                            mem[rshift(addy, 2)] = toU32(rs2val)
                        else
                            trap = 3  -- (2+1) illegal instruction
                        end
                    end

                elseif opcode == 0x13 or opcode == 0x33 then
                    -- Op-immediate (0x13=0b0010011) or Op (0x33=0b0110011)
                    -- uint32_t imm = ir >> 20;
                    -- imm = imm | (( imm & 0x800 )?0xfffff000:0);
                    -- uint32_t rs1 = REG((ir >> 15) & 0x1f);
                    -- uint32_t is_reg = !!( ir & 0x20 );
                    -- uint32_t rs2 = is_reg ? REG(imm & 0x1f) : imm;
                    local imm    = rshift(ir, 20)
                    imm = bor(imm, (band(imm, 0x800) ~= 0) and 0xfffff000 or 0)
                    local rs1val = regs[band(rshift(ir, 15), 0x1f)]
                    local is_reg = (band(ir, 0x20) ~= 0) and 1 or 0
                    local rs2val = (is_reg == 1) and regs[band(imm, 0x1f)] or imm

                    if is_reg == 1 and band(ir, 0x02000000) ~= 0 then
                        -- RV32M extension
                        -- switch( (ir>>12)&7 )
                        local funct3 = band(rshift(ir, 12), 0x7)
                        if funct3 == 0 then
                            -- MUL: lower 32 bits of rs1*rs2
                            rval = toU32(rs1val * rs2val)
                        elseif funct3 == 1 then
                            -- MULH: upper 32 bits of signed*signed
                            -- ((int64_t)((int32_t)rs1) * (int64_t)((int32_t)rs2)) >> 32
                            -- Lua doubles can represent 53-bit integers exactly.
                            -- For full 64-bit result we need special handling.
                            -- We decompose into 32x32->64 multiply.
                            local a = toS32(rs1val)
                            local b = toS32(rs2val)
                            -- Full 64-bit signed multiply via Lua arithmetic
                            -- Since doubles have 53-bit mantissa, we split into halves
                            local a_lo = band(toU32(a), 0xFFFF)
                            local a_hi = rshift(toU32(a), 16)
                            local b_lo = band(toU32(b), 0xFFFF)
                            local b_hi = rshift(toU32(b), 16)
                            -- Note signs: we need signed result
                            -- Use the identity: MULH(a,b) = floor(a*b / 2^32)
                            -- For values fitting in 53-bit, direct multiply works.
                            -- |a| <= 2^31, |b| <= 2^31, so |a*b| <= 2^62 < 2^53? NO.
                            -- 2^31 * 2^31 = 2^62, exceeds 53-bit mantissa.
                            -- We must use the decomposition method.
                            -- MULH signed decomposition:
                            local a_neg = (a < 0)
                            local b_neg = (b < 0)
                            local ua = a_neg and toU32(-a) or toU32(a)
                            local ub = b_neg and toU32(-b) or toU32(b)
                            -- Multiply unsigned halves
                            local ua_lo = band(ua, 0xFFFF)
                            local ua_hi = rshift(ua, 16)
                            local ub_lo = band(ub, 0xFFFF)
                            local ub_hi = rshift(ub, 16)
                            local p0 = ua_lo * ub_lo
                            local p1 = ua_lo * ub_hi
                            local p2 = ua_hi * ub_lo
                            local p3 = ua_hi * ub_hi
                            local mid = p1 + p2 + rshift(p0, 16)
                            -- full 64-bit unsigned result:
                            -- hi32 = p3 + floor(mid / 2^16)
                            local hi32 = p3 + rshift(mid, 16)
                            -- Apply sign correction (two's complement)
                            if a_neg ~= b_neg then
                                -- Result is negative. Negate the 64-bit product.
                                -- lo32 = band(-lo32, 0xFFFFFFFF)... we need lo32 too
                                local lo32 = toU32(p0 + lshift(band(mid, 0xFFFF), 16))
                                if lo32 == 0 then
                                    hi32 = toU32(-hi32)
                                else
                                    hi32 = toU32(bnot(hi32))
                                end
                            end
                            rval = toU32(hi32)
                        elseif funct3 == 2 then
                            -- MULHSU: upper 32 bits of signed*unsigned
                            -- ((int64_t)((int32_t)rs1) * (uint64_t)rs2) >> 32
                            local a = toS32(rs1val)
                            local ub = toU32(rs2val)
                            local a_neg = (a < 0)
                            local ua = a_neg and toU32(-a) or toU32(a)
                            local ua_lo = band(ua, 0xFFFF)
                            local ua_hi = rshift(ua, 16)
                            local ub_lo = band(ub, 0xFFFF)
                            local ub_hi = rshift(ub, 16)
                            local p0 = ua_lo * ub_lo
                            local p1 = ua_lo * ub_hi
                            local p2 = ua_hi * ub_lo
                            local p3 = ua_hi * ub_hi
                            local mid = p1 + p2 + rshift(p0, 16)
                            local hi32 = p3 + rshift(mid, 16)
                            if a_neg then
                                local lo32 = toU32(p0 + lshift(band(mid, 0xFFFF), 16))
                                if lo32 == 0 then
                                    hi32 = toU32(-hi32)
                                else
                                    hi32 = toU32(bnot(hi32))
                                end
                            end
                            rval = toU32(hi32)
                        elseif funct3 == 3 then
                            -- MULHU: upper 32 bits of unsigned*unsigned
                            -- ((uint64_t)rs1 * (uint64_t)rs2) >> 32
                            local ua = toU32(rs1val)
                            local ub = toU32(rs2val)
                            local ua_lo = band(ua, 0xFFFF)
                            local ua_hi = rshift(ua, 16)
                            local ub_lo = band(ub, 0xFFFF)
                            local ub_hi = rshift(ub, 16)
                            local p0 = ua_lo * ub_lo
                            local p1 = ua_lo * ub_hi
                            local p2 = ua_hi * ub_lo
                            local p3 = ua_hi * ub_hi
                            local mid = p1 + p2 + rshift(p0, 16)
                            local hi32 = p3 + rshift(mid, 16)
                            rval = toU32(hi32)
                        elseif funct3 == 4 then
                            -- DIV: signed division
                            -- if(rs2==0) rval=-1
                            -- else if(rs1==INT32_MIN && rs2==-1) rval=rs1
                            -- else rval = (int32_t)rs1 / (int32_t)rs2
                            if rs2val == 0 then
                                rval = 0xFFFFFFFF  -- -1 as uint32
                            else
                                local a = toS32(rs1val)
                                local b = toS32(rs2val)
                                if a == -2147483648 and b == -1 then
                                    rval = rs1val  -- overflow case, return rs1
                                else
                                    -- Truncate toward zero (C behavior)
                                    local q = math.floor(math.abs(a) / math.abs(b))
                                    if (a < 0) ~= (b < 0) then q = -q end
                                    rval = toU32(q)
                                end
                            end
                        elseif funct3 == 5 then
                            -- DIVU: unsigned division
                            -- if(rs2==0) rval=0xffffffff else rval=rs1/rs2
                            if rs2val == 0 then
                                rval = 0xFFFFFFFF
                            else
                                rval = toU32(math.floor(toU32(rs1val) / toU32(rs2val)))
                            end
                        elseif funct3 == 6 then
                            -- REM: signed remainder
                            -- if(rs2==0) rval=rs1
                            -- else if(rs1==INT32_MIN && rs2==-1) rval=0
                            -- else rval=(int32_t)rs1 % (int32_t)rs2 (truncated toward zero)
                            if rs2val == 0 then
                                rval = rs1val
                            else
                                local a = toS32(rs1val)
                                local b = toS32(rs2val)
                                if a == -2147483648 and b == -1 then
                                    rval = 0
                                else
                                    -- C truncated remainder: sign follows dividend
                                    local q = math.floor(math.abs(a) / math.abs(b))
                                    if (a < 0) ~= (b < 0) then q = -q end
                                    local r = a - q * b
                                    rval = toU32(r)
                                end
                            end
                        elseif funct3 == 7 then
                            -- REMU: unsigned remainder
                            if rs2val == 0 then
                                rval = rs1val
                            else
                                rval = toU32(toU32(rs1val) % toU32(rs2val))
                            end
                        end
                    else
                        -- Standard ALU ops (op-immediate or reg-reg)
                        local funct3 = band(rshift(ir, 12), 0x7)
                        if funct3 == 0 then
                            -- ADD/SUB (for reg-reg with bit 30 set = SUB)
                            -- case 0: rval = (is_reg && (ir & 0x40000000)) ? (rs1-rs2) : (rs1+rs2)
                            if is_reg == 1 and band(ir, 0x40000000) ~= 0 then
                                rval = toU32(rs1val - rs2val)
                            else
                                rval = toU32(rs1val + rs2val)
                            end
                        elseif funct3 == 1 then
                            -- SLL: shift left logical
                            -- rval = rs1 << (rs2 & 0x1F)
                            rval = toU32(lshift(rs1val, band(rs2val, 0x1F)))
                        elseif funct3 == 2 then
                            -- SLT: set less than (signed)
                            -- rval = (int32_t)rs1 < (int32_t)rs2
                            rval = (toS32(rs1val) < toS32(rs2val)) and 1 or 0
                        elseif funct3 == 3 then
                            -- SLTU: set less than unsigned
                            -- rval = rs1 < rs2 (unsigned)
                            rval = (toU32(rs1val) < toU32(rs2val)) and 1 or 0
                        elseif funct3 == 4 then
                            -- XOR
                            rval = bxor(rs1val, rs2val)
                        elseif funct3 == 5 then
                            -- SRL/SRA
                            -- rval = (ir & 0x40000000) ? ((int32_t)rs1 >> (rs2&0x1F))
                            --                          : (rs1 >> (rs2&0x1F))
                            local shamt = band(rs2val, 0x1F)
                            if band(ir, 0x40000000) ~= 0 then
                                -- SRA: arithmetic right shift
                                rval = toU32(arshift(rs1val, shamt))
                            else
                                -- SRL: logical right shift
                                rval = rshift(rs1val, shamt)
                            end
                        elseif funct3 == 6 then
                            -- OR
                            rval = bor(rs1val, rs2val)
                        elseif funct3 == 7 then
                            -- AND
                            rval = band(rs1val, rs2val)
                        end
                    end

                elseif opcode == 0x0F then
                    -- FENCE (0b0001111) — ignored in this implementation
                    -- Mirrors: rdid = 0; // fencetype = ... We ignore fences.
                    rdid = 0

                elseif opcode == 0x73 then
                    -- Zifencei+Zicsr (0b1110011)
                    -- uint32_t csrno = ir >> 20;
                    -- uint32_t microop = ( ir >> 12 ) & 0x7;
                    local csrno  = rshift(ir, 20)
                    local microop = band(rshift(ir, 12), 0x7)

                    if band(microop, 3) ~= 0 then
                        -- Zicsr function (microop 1,2,3,5,6,7)
                        -- int rs1imm = (ir >> 15) & 0x1f;
                        -- uint32_t rs1 = REG(rs1imm);
                        -- uint32_t writeval = rs1;
                        local rs1imm = band(rshift(ir, 15), 0x1f)
                        local rs1val2 = regs[rs1imm]
                        local writeval = rs1val2

                        -- CSR read switch
                        if csrno == 0x340 then
                            rval = state.mscratch
                        elseif csrno == 0x305 then
                            rval = state.mtvec
                        elseif csrno == 0x304 then
                            rval = state.mie
                        elseif csrno == 0xC00 then
                            -- cycle (low 32)
                            rval = cycle
                        elseif csrno == 0x344 then
                            rval = state.mip
                        elseif csrno == 0x341 then
                            rval = state.mepc
                        elseif csrno == 0x300 then
                            rval = state.mstatus
                        elseif csrno == 0x342 then
                            rval = state.mcause
                        elseif csrno == 0x343 then
                            rval = state.mtval
                        elseif csrno == 0xf11 then
                            rval = 0xff0ff0ff  -- mvendorid
                        elseif csrno == 0x301 then
                            rval = 0x40401101  -- misa: XLEN=32, IMA+X
                        else
                            -- MINIRV32_OTHERCSR_READ( csrno, rval )
                            rval = toU32(OtherCSRRead(csrno))
                        end

                        -- Compute writeval based on microop
                        -- case 1: writeval = rs1;      // CSRRW
                        -- case 2: writeval = rval|rs1; // CSRRS
                        -- case 3: writeval = rval&~rs1;// CSRRC
                        -- case 5: writeval = rs1imm;   // CSRRWI
                        -- case 6: writeval = rval|rs1imm; // CSRRSI
                        -- case 7: writeval = rval&~rs1imm;// CSRRCI
                        if microop == 1 then
                            writeval = rs1val2
                        elseif microop == 2 then
                            writeval = bor(rval, rs1val2)
                        elseif microop == 3 then
                            writeval = band(rval, bnot(rs1val2))
                        elseif microop == 5 then
                            writeval = rs1imm
                        elseif microop == 6 then
                            writeval = bor(rval, rs1imm)
                        elseif microop == 7 then
                            writeval = band(rval, bnot(rs1imm))
                        end

                        -- CSR write switch
                        if csrno == 0x340 then
                            state.mscratch = writeval
                        elseif csrno == 0x305 then
                            state.mtvec = writeval
                        elseif csrno == 0x304 then
                            state.mie = writeval
                        elseif csrno == 0x344 then
                            state.mip = writeval
                        elseif csrno == 0x341 then
                            state.mepc = writeval
                        elseif csrno == 0x300 then
                            state.mstatus = writeval
                        elseif csrno == 0x342 then
                            state.mcause = writeval
                        elseif csrno == 0x343 then
                            state.mtval = writeval
                        else
                            -- MINIRV32_OTHERCSR_WRITE( csrno, writeval )
                            OtherCSRWrite(csrno, writeval)
                        end

                    elseif microop == 0x0 then
                        -- SYSTEM instructions (0b000)
                        -- rdid = 0;
                        rdid = 0

                        if band(csrno, 0xff) == 0x02 then
                            -- MRET
                            -- https://raw.githubusercontent.com/riscv/virtual-memory/...
                            -- MRET sets: mstatus MPV=0, MPP=0, MIE=MPIE, MPIE=1
                            -- Also updates extraflags.
                            local startmstatus   = state.mstatus
                            local startextraflags = state.extraflags
                            -- SETCSR(mstatus, ((startmstatus & 0x80)>>4) | ((startextraflags&3)<<11) | 0x80)
                            state.mstatus = bor(bor(rshift(band(startmstatus, 0x80), 4),
                                                     lshift(band(startextraflags, 3), 11)), 0x80)
                            -- SETCSR(extraflags, (startextraflags & ~3) | ((startmstatus >> 11) & 3))
                            state.extraflags = bor(band(startextraflags, bnot(3)),
                                                   band(rshift(startmstatus, 11), 3))
                            -- pc = CSR(mepc) - 4
                            pc = toU32(state.mepc - 4)
                        else
                            -- switch(csrno)
                            if csrno == 0 then
                                -- ECALL
                                -- trap = (CSR(extraflags)&3) ? (11+1) : (8+1)
                                trap = (band(state.extraflags, 3) ~= 0) and 12 or 9
                            elseif csrno == 1 then
                                -- EBREAK
                                trap = 4  -- (3+1)
                            elseif csrno == 0x105 then
                                -- WFI
                                -- CSR(mstatus) |= 8;     // Enable interrupts
                                -- CSR(extraflags) |= 4;  // Signal WFI
                                state.mstatus   = bor(state.mstatus, 8)
                                state.extraflags = bor(state.extraflags, 4)

                                -- if( CSR(cyclel) > cycle ) CSR(cycleh)++;
                                local ncl_wfi = toU32(cycle)
                                if state.cyclel > ncl_wfi then
                                    state.cycleh = toU32(state.cycleh + 1)
                                end
                                state.cyclel = ncl_wfi

                                -- MINIRV32_POSTEXEC( pc, ir, trap )
                                if PostExec then
                                    trap = PostExec(pc, ir, trap) or trap
                                end

                                -- SETCSR(pc, pc+4); return 1;
                                state.pc = toU32(pc + 4)
                                return 1
                            else
                                -- Illegal opcode (undefined csrno in SYSTEM)
                                trap = 3  -- (2+1)
                            end
                        end
                    else
                        -- microop 0b100 = undefined
                        trap = 3  -- (2+1)
                    end

                elseif opcode == 0x2F then
                    -- RV32A (0b00101111): atomic operations
                    -- uint32_t rs1 = REG((ir>>15)&0x1f);
                    -- uint32_t rs2 = REG((ir>>20)&0x1f);
                    -- uint32_t irmid = (ir>>27) & 0x1f;
                    -- rs1 -= MINIRV32_RAM_IMAGE_OFFSET;
                    local rs1_a  = toU32(regs[band(rshift(ir, 15), 0x1f)] - MINIRV32_RAM_IMAGE_OFFSET)
                    local rs2_a  = regs[band(rshift(ir, 20), 0x1f)]
                    local irmid  = band(rshift(ir, 27), 0x1f)

                    if rs1_a >= (ram_size - 3) then
                        -- Store/AMO access fault
                        trap = 8  -- (7+1)
                        rval = toU32(rs1_a + MINIRV32_RAM_IMAGE_OFFSET)
                    else
                        -- rval = MINIRV32_LOAD4(rs1) (inlined)
                        rval = mem[rshift(rs1_a, 2)] or 0

                        local dowrite = 1
                        if irmid == 2 then
                            -- LR.W (0b00010)
                            dowrite = 0
                            -- CSR(extraflags) = (CSR(extraflags) & 0x07) | (rs1<<3)
                            state.extraflags = bor(band(state.extraflags, 0x07), lshift(rs1_a, 3))
                        elseif irmid == 3 then
                            -- SC.W (0b00011)
                            -- rval = (CSR(extraflags)>>3 != (rs1 & 0x1fffffff))
                            -- dowrite = !rval
                            local reserved = rshift(state.extraflags, 3)
                            local expected = band(rs1_a, 0x1fffffff)
                            rval = (reserved ~= expected) and 1 or 0
                            dowrite = (rval == 0) and 1 or 0
                        elseif irmid == 1 then
                            -- AMOSWAP.W: rs2 unchanged (swap rval and rs2)
                            dowrite = 1
                        elseif irmid == 0 then
                            -- AMOADD.W
                            rs2_a = toU32(rs2_a + rval)
                        elseif irmid == 4 then
                            -- AMOXOR.W
                            rs2_a = bxor(rs2_a, rval)
                        elseif irmid == 12 then
                            -- AMOAND.W
                            rs2_a = band(rs2_a, rval)
                        elseif irmid == 8 then
                            -- AMOOR.W
                            rs2_a = bor(rs2_a, rval)
                        elseif irmid == 16 then
                            -- AMOMIN.W (signed)
                            rs2_a = (toS32(rs2_a) < toS32(rval)) and rs2_a or rval
                        elseif irmid == 20 then
                            -- AMOMAX.W (signed)
                            rs2_a = (toS32(rs2_a) > toS32(rval)) and rs2_a or rval
                        elseif irmid == 24 then
                            -- AMOMINU.W (unsigned)
                            rs2_a = (toU32(rs2_a) < toU32(rval)) and rs2_a or rval
                        elseif irmid == 28 then
                            -- AMOMAXU.W (unsigned)
                            rs2_a = (toU32(rs2_a) > toU32(rval)) and rs2_a or rval
                        else
                            -- Not supported
                            trap = 3  -- (2+1)
                            dowrite = 0
                        end

                        if dowrite == 1 then
                            mem[rshift(rs1_a, 2)] = toU32(rs2_a)  -- inlined STORE4
                        end
                    end

                else
                    -- Default: Invalid opcode
                    -- trap = (2+1)
                    trap = 3
                end  -- end opcode switch

                -- ============================================================
                -- Post-instruction: trap check and register writeback
                -- Mirrors:
                --   if( trap ) {
                --       SETCSR(pc, pc);
                --       MINIRV32_POSTEXEC(pc, ir, trap);
                --       break;
                --   }
                --   if( rdid ) { REGSET(rdid, rval); }
                -- ============================================================
                if trap ~= 0 then
                    -- Set pc before calling PostExec (mirrors SETCSR(pc, pc))
                    state.pc = pc

                    -- MINIRV32_POSTEXEC(pc, ir, trap)
                    -- In the C code: if( retval > 0 ) {
                    --   if( fail_on_all_faults ) { printf("FAULT\n"); return 3; }
                    --   else retval = HandleException(ir, retval);
                    -- }
                    -- HandleException in mini-rv32ima.c just returns code as-is.
                    if PostExec then
                        local ret = PostExec(pc, ir, trap)
                        if ret then trap = ret end
                    end
                    if trap > 0 then
                        if fail_on_all_faults then
                            -- Save state and return 3
                            state.pc = pc
                            local ncl_fail = toU32(cycle)
                            if state.cyclel > ncl_fail then
                                state.cycleh = toU32(state.cycleh + 1)
                            end
                            state.cyclel = ncl_fail
                            return 3
                        end
                        -- HandleException: just return the code (no-op in default C impl)
                        -- trap stays the same
                    end
                    break  -- Exit instruction loop to handle trap below
                end

                if rdid ~= 0 then
                    -- Write back result to register
                    -- REGSET(rdid, rval)
                    -- Note: regs[0] is always 0 (hardwired), rdid=0 means no writeback
                    regs[rdid] = toU32(rval)
                end

            end  -- end if ofs_pc checks

            -- (PostExec per-instruction hook removed from hot path; unused in CC build. Trap-path hook retained.)

            -- pc += 4 (advance to next instruction)
            pc = toU32(pc + 4)

        end  -- end for icount loop
    end  -- end timer-interrupt else

    -- =========================================================================
    -- Handle traps and interrupts (after instruction loop)
    -- Mirrors:
    --   if( trap )
    --   {
    --       if( trap & 0x80000000 ) // Interrupt
    --       {
    --           SETCSR(mcause, trap);
    --           SETCSR(mtval, 0);
    --           pc += 4;
    --       }
    --       else  // Exception
    --       {
    --           SETCSR(mcause, trap-1);
    --           SETCSR(mtval, (trap>5 && trap<=8)? rval : pc);
    --       }
    --       SETCSR(mepc, pc);
    --       SETCSR(mstatus, ((CSR(mstatus)&0x08)<<4) | ((CSR(extraflags)&3)<<11));
    --       pc = (CSR(mtvec) - 4);
    --       CSR(extraflags) |= 3;   // Enter machine mode
    --       trap = 0;
    --       pc += 4;
    --   }
    -- =========================================================================
    if trap ~= 0 then
        if band(trap, 0x80000000) ~= 0 then
            -- Interrupt (MSB set)
            state.mcause = trap
            state.mtval   = 0
            pc = toU32(pc + 4)
        else
            -- Exception
            state.mcause = toU32(trap - 1)
            -- mtval gets rval for store/load faults (trap codes 6,7,8), else pc
            if trap > 5 and trap <= 8 then
                state.mtval = rval
            else
                state.mtval = pc
            end
        end
        state.mepc = pc
        -- Save MIE into MPIE; save current privilege into MPP
        -- SETCSR(mstatus, ((CSR(mstatus)&0x08)<<4) | ((CSR(extraflags)&3)<<11))
        state.mstatus = bor(lshift(band(state.mstatus, 0x08), 4),
                            lshift(band(state.extraflags, 3), 11))
        -- pc = mtvec - 4 (then +4 below)
        pc = toU32(state.mtvec - 4)
        -- Enter machine mode
        state.extraflags = bor(state.extraflags, 3)
        trap = 0
        pc = toU32(pc + 4)
    end

    -- =========================================================================
    -- Update cycle counter and PC
    -- Mirrors:
    --   if( CSR(cyclel) > cycle ) CSR(cycleh)++;
    --   SETCSR(cyclel, cycle);
    --   SETCSR(pc, pc);
    --   return 0;
    -- =========================================================================
    local ncl = toU32(cycle)
    if state.cyclel > ncl then
        state.cycleh = toU32(state.cycleh + 1)
    end
    state.cyclel = ncl
    state.pc     = pc
    return 0
end

-- ===========================================================================
-- DumpState: print CPU state (mirrors DumpState() in mini-rv32ima.c)
-- ===========================================================================
function M.DumpState(state, mem, print_fn)
    print_fn = print_fn or print
    local pc        = state.pc
    local pc_offset = toU32(pc - MINIRV32_RAM_IMAGE_OFFSET)
    local ir        = 0

    local line = string.format("PC: %08x ", pc)
    -- Check if pc_offset is within RAM (approximate check using mem)
    if pc_offset < 0x10000000 then  -- reasonable upper bound
        ir = LOAD4(mem, pc_offset) or 0
        line = line .. string.format("[0x%08x] ", ir)
    else
        line = line .. "[xxxxxxxxxx] "
    end

    local regs = state.regs
    line = line .. string.format(
        "Z:%08x ra:%08x sp:%08x gp:%08x tp:%08x t0:%08x t1:%08x t2:%08x s0:%08x s1:%08x a0:%08x a1:%08x a2:%08x a3:%08x a4:%08x a5:%08x ",
        regs[0] or 0, regs[1] or 0, regs[2] or 0, regs[3] or 0,
        regs[4] or 0, regs[5] or 0, regs[6] or 0, regs[7] or 0,
        regs[8] or 0, regs[9] or 0, regs[10] or 0, regs[11] or 0,
        regs[12] or 0, regs[13] or 0, regs[14] or 0, regs[15] or 0)
    print_fn(line)
    line = string.format(
        "a6:%08x a7:%08x s2:%08x s3:%08x s4:%08x s5:%08x s6:%08x s7:%08x s8:%08x s9:%08x s10:%08x s11:%08x t3:%08x t4:%08x t5:%08x t6:%08x",
        regs[16] or 0, regs[17] or 0, regs[18] or 0, regs[19] or 0,
        regs[20] or 0, regs[21] or 0, regs[22] or 0, regs[23] or 0,
        regs[24] or 0, regs[25] or 0, regs[26] or 0, regs[27] or 0,
        regs[28] or 0, regs[29] or 0, regs[30] or 0, regs[31] or 0)
    print_fn(line)
end

return M
