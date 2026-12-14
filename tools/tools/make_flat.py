"""Convert a freestanding RV32 ELF into a Linux bFLT (binfmt_flat) binary."""
import struct, subprocess, sys, pathlib

root = pathlib.Path(__file__).parent
elf_path = root / "doom_ascii.elf"
bin_path = root / "doom_ascii.bin"
flat_path = root / "doom_ascii.flat"
gcc_bin = root / "toolchain" / "bin" / "riscv-none-embed-objcopy.exe"

data = elf_path.read_bytes()
assert data[:4] == b"\x7fELF" and data[4] == 1, "ELF32 required"

(e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags,
 e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(
    "<HHIIIIIHHHHHH", data, 16)

def shdr(i):
    off = e_shoff + i * e_shentsize
    return struct.unpack_from("<IIIIIIIIII", data, off)

shstr = shdr(e_shstrndx)
strtab = data[shstr[4]:shstr[4] + shstr[5]]

sections = {}
for i in range(e_shnum):
    s = shdr(i)
    name_off = s[0]
    end = strtab.find(b"\0", name_off)
    name = strtab[name_off:end].decode()
    sections[name] = s

text = sections.get(".text")
data_sec = sections.get(".data")
bss = sections.get(".bss")
if not text or not data_sec:
    raise SystemExit("missing .text/.data")

# objcopy -O binary produces the loadable image starting at the lowest VMA.
subprocess.run([str(gcc_bin), "-O", "binary", str(elf_path), str(bin_path)], check=True)
image = bin_path.read_bytes()

# Lowest loadable VMA (we link with -Ttext=0, so this is normally 0).
base = min(s[3] for n, s in sections.items()
           if n in (".text", ".rodata", ".data") and s[5] > 0)
data_start_vma = data_sec[3]
data_end_vma = data_sec[3] + data_sec[5]
bss_size = bss[5] if bss else 0

HDR = 68
BE = lambda v: struct.pack(">I", v & 0xFFFFFFFF)
header = bytearray()
header += b"bFLT"
header += BE(4)                         # rev
header += BE(HDR + e_entry - base)      # entry
header += BE(HDR + data_start_vma - base)
header += BE(HDR + data_end_vma - base)
header += BE(HDR + data_end_vma - base + bss_size)
header += BE(0x4000)                    # stack size
header += BE(HDR + len(image))          # reloc_start (none)
header += BE(0)                         # reloc_count
header += BE(0x0001)                    # FLAT_FLAG_RAM
header += BE(0)                         # build_date
header += bytes(6 * 4)                  # filler (this kernel's header is 68 bytes)
assert len(header) == HDR

flat_path.write_bytes(bytes(header) + image)
print(f"ELF entry=0x{e_entry:x} base=0x{base:x} data=0x{data_start_vma:x}..0x{data_end_vma:x} bss={bss_size}")
print(f"flat: {flat_path} ({len(header) + len(image)} bytes)")
