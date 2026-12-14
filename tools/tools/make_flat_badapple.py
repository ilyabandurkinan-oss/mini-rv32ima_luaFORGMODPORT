"""Convert the freestanding RV32 ELF into a Linux bFLT (binfmt_flat) binary."""
import struct, subprocess, pathlib

root = pathlib.Path(__file__).parent
elf_path = root / "badapple_ascii.elf"
bin_path = root / "badapple_ascii.bin"
flat_path = root / "badapple_ascii.flat"
gcc_bin = root / "toolchain" / "bin" / "riscv-none-embed-objcopy.exe"
if not gcc_bin.exists():
    # Local build fallback (same toolchain the DOOM demo was built with).
    gcc_bin = pathlib.Path(
        r"C:\Users\IHATEWIN\Documents\Default Project\rv32doom\toolchain\bin\riscv-none-embed-objcopy.exe")

data = elf_path.read_bytes()
assert data[:4] == b"\x7fELF" and data[4] == 1, "ELF32 required"

(e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags,
 e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(
    "<HHIIIIIHHHHHH", data, 16)


def shdr(i):
    return struct.unpack_from("<IIIIIIIIII", data, e_shoff + i * e_shentsize)


shstr = shdr(e_shstrndx)
strtab = data[shstr[4]:shstr[4] + shstr[5]]

sections = {}
for i in range(e_shnum):
    s = shdr(i)
    end = strtab.find(b"\0", s[0])
    sections[strtab[s[0]:end].decode()] = s

text = sections.get(".text")
data_sec = sections.get(".data")
bss = sections.get(".bss")
if not text:
    raise SystemExit("missing .text")

subprocess.run([str(gcc_bin), "-O", "binary", str(elf_path), str(bin_path)], check=True)
image = bin_path.read_bytes()

base = min(s[3] for n, s in sections.items()
           if n in (".text", ".rodata", ".data") and s[5] > 0)
data_start = data_sec[3] if data_sec else base
data_end = data_start + (data_sec[5] if data_sec else 0)
bss_size = bss[5] if bss else 0

HDR = 68
BE = lambda v: struct.pack(">I", v & 0xFFFFFFFF)
header = bytearray()
header += b"bFLT"
header += BE(4)                               # revision
header += BE(HDR + e_entry - base)            # entry
header += BE(HDR + data_start - base)         # data start
header += BE(HDR + data_end - base)           # data end
header += BE(HDR + data_end - base + bss_size)  # bss end
header += BE(0x4000)                          # stack size (16 KiB)
header += BE(HDR + len(image))                # reloc start (none)
header += BE(0)                               # reloc count
header += BE(0x0001)                          # FLAT_FLAG_RAM
header += BE(0)                               # build date
header += bytes(6 * 4)                        # this kernel's header is 68 bytes
assert len(header) == HDR

flat_path.write_bytes(bytes(header) + image)
print(f"ELF entry=0x{e_entry:x} base=0x{base:x} data=0x{data_start:x}..0x{data_end:x} bss={bss_size}")
print(f"flat: {flat_path} ({len(header) + len(image)} bytes)")
