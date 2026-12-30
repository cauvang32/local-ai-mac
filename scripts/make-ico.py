#!/usr/bin/env python3
"""Zero-dependency multi-resolution Windows .ico generator matching icon.svg."""

from __future__ import annotations

import math
import struct
import sys
import zlib
from pathlib import Path


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def _encode_rgba_png(width: int, height: int, rgba: bytes) -> bytes:
    stride = width * 4
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        raw.extend(rgba[y * stride : (y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )


def _rounded_rect_sdf(x: float, y: float, x0: float, y0: float, x1: float, y1: float, r: float) -> float:
    cx = (x0 + x1) * 0.5
    cy = (y0 + y1) * 0.5
    hx = (x1 - x0) * 0.5 - r
    hy = (y1 - y0) * 0.5 - r
    dx = abs(x - cx) - hx
    dy = abs(y - cy) - hy
    outside = math.hypot(max(dx, 0.0), max(dy, 0.0))
    inside = min(max(dx, dy), 0.0)
    return outside + inside - r


def _in_rect(x: float, y: float, x0: float, y0: float, x1: float, y1: float) -> bool:
    return x0 <= x <= x1 and y0 <= y <= y1


def _sample_icon(u: float, v: float) -> tuple[float, float, float, float]:
    """Sample icon.svg coordinate space [0, 128] x [0, 128] -> RGBA floats in [0, 1]."""
    sdf = _rounded_rect_sdf(u, v, 8.0, 8.0, 120.0, 120.0, 28.0)
    if sdf > 1.0:
        return (0.0, 0.0, 0.0, 0.0)
    bg_alpha = max(0.0, min(1.0, 0.5 - sdf))

    # Diagonal linear gradient from #0a84ff -> #30d158
    t = max(0.0, min(1.0, ((u - 8.0) + (v - 8.0)) / 224.0))
    r = (10.0 + (48.0 - 10.0) * t) / 255.0
    g = (132.0 + (209.0 - 132.0) * t) / 255.0
    b = (255.0 + (88.0 - 255.0) * t) / 255.0

    # Left bracket '[': x in [40, 60], y in [44, 84], thickness 8
    left_bracket = (
        _in_rect(u, v, 40.0, 44.0, 60.0, 52.0)
        or _in_rect(u, v, 40.0, 44.0, 48.0, 84.0)
        or _in_rect(u, v, 40.0, 76.0, 60.0, 84.0)
    )
    # Right bracket ']': x in [68, 88], y in [44, 84], thickness 8
    right_bracket = (
        _in_rect(u, v, 68.0, 44.0, 88.0, 52.0)
        or _in_rect(u, v, 80.0, 44.0, 88.0, 84.0)
        or _in_rect(u, v, 68.0, 76.0, 88.0, 84.0)
    )
    # Center circle at (64, 64), radius 9
    dist_dot = math.hypot(u - 64.0, v - 64.0)
    dot_cov = max(0.0, min(1.0, 9.5 - dist_dot))

    fg = 0.95 if (left_bracket or right_bracket) else 0.0
    fg = max(fg, dot_cov)

    if fg > 0.0:
        r = r * (1.0 - fg) + 1.0 * fg
        g = g * (1.0 - fg) + 1.0 * fg
        b = b * (1.0 - fg) + 1.0 * fg

    return (r, g, b, bg_alpha)


def render_icon_png(size: int) -> bytes:
    ss = 2 if size >= 128 else 4
    inv = 1.0 / (ss * ss)
    out = bytearray(size * size * 4)
    idx = 0
    for py in range(size):
        for px in range(size):
            ar = ag = ab = aa = 0.0
            for sy in range(ss):
                v = ((py + (sy + 0.5) / ss) / size) * 128.0
                for sx in range(ss):
                    u = ((px + (sx + 0.5) / ss) / size) * 128.0
                    r, g, b, a = _sample_icon(u, v)
                    ar += r * a
                    ag += g * a
                    ab += b * a
                    aa += a
            aa *= inv
            if aa > 1e-6:
                r = min(1.0, (ar * inv) / aa)
                g = min(1.0, (ag * inv) / aa)
                b = min(1.0, (ab * inv) / aa)
            else:
                r = g = b = 0.0
            out[idx] = int(round(r * 255))
            out[idx + 1] = int(round(g * 255))
            out[idx + 2] = int(round(b * 255))
            out[idx + 3] = int(round(min(1.0, aa) * 255))
            idx += 4
    return _encode_rgba_png(size, size, bytes(out))


def build_ico(out_path: Path, sizes: tuple[int, ...] = (16, 24, 32, 48, 64, 128, 256)) -> None:
    pngs = [(sz, render_icon_png(sz)) for sz in sizes]
    header = struct.pack("<HHH", 0, 1, len(pngs))
    entries = bytearray()
    offset = 6 + 16 * len(pngs)
    blobs = bytearray()
    for sz, png in pngs:
        dim = 0 if sz >= 256 else sz
        entries.extend(struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(png), offset))
        offset += len(png)
        blobs.extend(png)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(header + bytes(entries) + bytes(blobs))


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: make-ico.py <output.ico>", file=sys.stderr)
        return 1
    out_path = Path(sys.argv[1])
    build_ico(out_path)
    print(f"Generated {out_path} ({out_path.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
