$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$zip = "C:\Users\IHATEWIN\AppData\Local\Temp\opencode\riscv-toolchain.zip"
$out = Join-Path $root "toolchain"

if (-not (Test-Path (Join-Path $out "bin"))) {
    Write-Host "Extracting toolchain..."
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $root "toolchain_tmp"
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
    $inner = Get-ChildItem -Directory $tmp | Select-Object -First 1
    Move-Item $inner.FullName $out -Force
    Remove-Item $tmp -Recurse -Force
}

$gcc = Get-ChildItem -Recurse -Filter "riscv-none-embed-gcc.exe" $out | Select-Object -First 1
if (-not $gcc) { throw "gcc not found in toolchain" }
Write-Host "Using: $($gcc.FullName)"

& $gcc.FullName -march=rv32ima -mabi=ilp32 -O2 -fPIC -ffreestanding -fno-stack-protector -nostdlib -static "-Wl,-e,_start" "-Wl,--no-relax" "-Wl,-Ttext=0" (Join-Path $root "doom_ascii.c") -lgcc -o (Join-Path $root "doom_ascii.elf")

if ($LASTEXITCODE -ne 0) { throw "compile failed" }

python (Join-Path $root "make_flat.py")
if ($LASTEXITCODE -ne 0) { throw "flat conversion failed" }

Get-Item (Join-Path $root "doom_ascii.flat") | Select-Object FullName, Length
