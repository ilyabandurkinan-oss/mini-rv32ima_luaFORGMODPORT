#!/usr/bin/env python3
"""
make_badapple.py -- turn badapple.mp4 into a tiny 1-bit frame stream for the
freestanding RV32 ASCII player.

Pipeline:
  ffmpeg -> grayscale W x H frames at FPS fps -> threshold to 1 bit/pixel
  -> XOR delta against previous frame -> byte RLE -> badapple.dat

Output header (32 bytes, little endian):
  "BAASCII1" | u32 w | u32 h | u32 frames | u32 delay_us
            | u32 payload_bytes | u32 flags
Then `frames` blocks: u16 tokenstream_len | token bytes.

Token byte:
  t < 128        -> run of (t+1) zero bytes in the XOR plane
  t >= 128       -> run of (t&127)+1 literal bytes follows
"""
import pathlib
import struct
import subprocess
import sys

import imageio_ffmpeg

ROOT = pathlib.Path(__file__).resolve().parent
SRC = pathlib.Path(r"C:\Users\IHATEWIN\Downloads\badapple.mp4")
OUT = ROOT / "badapple.dat"
PREVIEW = ROOT / "preview.txt"

W = 80
H = 28
FPS = 15
DELAY_US = 1000000 // FPS
ROW_BYTES = (W + 7) // 8
PLANE = ROW_BYTES * H
THRESHOLD = 128


def extract():
    ff = imageio_ffmpeg.get_ffmpeg_exe()
    vf = f"fps={FPS},scale={W}:{H}:flags=area,format=gray"
    cmd = [ff, "-v", "error", "-i", str(SRC), "-an",
           "-vf", vf, "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    print(f"ffmpeg: {' '.join(cmd)}", file=sys.stderr)
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    frame_bytes = W * H
    frames = []
    while True:
        buf = bytearray()
        while len(buf) < frame_bytes:
            chunk = p.stdout.read(frame_bytes - len(buf))
            if not chunk:
                break
            buf += chunk
        if len(buf) < frame_bytes:
            break
        # 1 = bright/white pixel (the apple), 0 = black background.
        plane = bytearray(PLANE)
        for y in range(H):
            row = buf[y * W:(y + 1) * W]
            for x, v in enumerate(row):
                if v >= THRESHOLD:
                    plane[y * ROW_BYTES + (x >> 3)] |= 0x80 >> (x & 7)
        frames.append(bytes(plane))
    p.stdout.close()
    err = p.stderr.read().decode("utf-8", "replace")
    p.wait()
    if err.strip():
        print(f"ffmpeg stderr: {err.strip()}", file=sys.stderr)
    if not frames:
        raise SystemExit("no frames extracted")
    return frames


def encode_xor(prev, cur):
    x = bytes(a ^ b for a, b in zip(prev, cur))
    out = bytearray()
    i = 0
    n = len(x)
    while i < n:
        if x[i] == 0:
            j = i
            while j < n and x[j] == 0 and (j - i) < 128:
                j += 1
            out.append(j - i - 1)          # 0..127 => run 1..128
            i = j
        else:
            j = i
            while j < n and x[j] != 0 and (j - i) < 128:
                j += 1
            out.append(0x80 | (j - i - 1))  # 0x80..0xff => run 1..128
            out += x[i:j]
            i = j
    return bytes(out)


def main():
    frames = extract()
    print(f"extracted {len(frames)} frames, plane={PLANE} bytes", file=sys.stderr)

    blobs = []
    prev = bytes(PLANE)
    total = 0
    for f in frames:
        tok = encode_xor(prev, f)
        prev = f
        if len(tok) > 0xFFFF:
            raise SystemExit("frame token stream too large")
        blobs.append(struct.pack("<H", len(tok)) + tok)
        total += len(blobs[-1])

    header = struct.pack("<8sIIIIII", b"BAASCII1", W, H, len(frames),
                         DELAY_US, total, 0)
    assert len(header) == 32
    OUT.write_bytes(header + b"".join(blobs))

    # A human-readable preview of a few frames, to sanity-check the threshold.
    def ascii_frame(plane):
        lines = []
        for y in range(H):
            row = plane[y * ROW_BYTES:(y + 1) * ROW_BYTES]
            lines.append("".join("#" if row[x >> 3] & (0x80 >> (x & 7)) else " "
                                 for x in range(W)))
        return "\n".join(lines)

    with PREVIEW.open("w", encoding="utf-8") as fh:
        for idx in (0, len(frames) // 4, len(frames) // 2, len(frames) - 1):
            fh.write(f"--- frame {idx} ---\n")
            fh.write(ascii_frame(frames[idx]) + "\n")

    print(f"wrote {OUT} ({OUT.stat().st_size} bytes)", file=sys.stderr)
    print(f"raw would be {len(frames) * PLANE} bytes, ratio "
          f"{OUT.stat().st_size / (len(frames) * PLANE):.1%}", file=sys.stderr)
    print(f"preview: {PREVIEW}", file=sys.stderr)


if __name__ == "__main__":
    main()
