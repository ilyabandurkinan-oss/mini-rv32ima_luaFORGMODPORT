$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$gcc = Join-Path $root "toolchain\bin\riscv-none-embed-gcc.exe"
if (-not (Test-Path $gcc)) {
	# Local build fallback (same toolchain the DOOM demo was built with).
	$gcc = "C:\Users\IHATEWIN\Documents\Default Project\rv32doom\toolchain\bin\riscv-none-embed-gcc.exe"
}

if (-not (Test-Path $gcc)) { throw "cross gcc not found (expected tools/toolchain/bin/riscv-none-embed-gcc.exe)" }

& $gcc -march=rv32ima -mabi=ilp32 -O2 -fPIC -ffreestanding `
    -fno-stack-protector -nostdlib -static `
    "-Wl,-e,_start" "-Wl,--no-relax" "-Wl,-Ttext=0" `
    (Join-Path $root "badapple_ascii.c") -lgcc -o (Join-Path $root "badapple_ascii.elf")
if ($LASTEXITCODE -ne 0) { throw "compile failed" }

python (Join-Path $root "make_flat_badapple.py")
if ($LASTEXITCODE -ne 0) { throw "flat conversion failed" }

Get-Item (Join-Path $root "badapple_ascii.flat"), (Join-Path $root "badapple.dat") |
    Select-Object Name, Length | Format-Table -AutoSize
