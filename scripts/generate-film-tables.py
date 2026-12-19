"""Bake the 97³ FilmLab-Python 1.0 spectral grids for PhotonsCore.

Run with Python 3.11 and FilmLab's numerical requirements (numpy 1.26.4,
scipy 1.16.2, colour-science 0.4.6, threadpoolctl 3.6.0).

    python3.11 scripts/generate-film-tables.py /path/to/FilmLab-Python
    python3.11 scripts/generate-film-tables.py /path/to/FilmLab-Python --check

The source directory supplies filmlab/spectral.py and filmlab/data/*. No raw
decoder, GUI, photographs or network are used. Regenerate the full set when
changing either scanner anchor (Portra400 and 5207 affect all negatives).
"""

import argparse
from pathlib import Path
import runpy
import zlib

import numpy as np


DEST = Path(__file__).resolve().parents[1] / "Sources/PhotonsCore/FilmData"
MAGIC = b"FL01"


def encode(table):
    if (table.shape != (97, 97, 97, 3) or not np.isfinite(table).all()
            or table.min() < 0 or table.max() > 255):
        raise ValueError("Invalid FilmLab display RGB grid")
    # Keep the display transfer intact. C order [r, g, b, channel] makes blue
    # the innermost index (texture x). Round once when packing normalized RGB.
    grid = np.full((97, 97, 97, 4), 65535, dtype="<u2")
    grid[..., :3] = np.rint(table.astype(np.float64) * 257)
    # Reversible first differences along each grid axis, modulo 65536.
    for axis in range(3):
        lines = np.moveaxis(grid, axis, 0)
        lines[1:] = np.diff(lines, axis=0)
    # Apple's COMPRESSION_ZLIB consumes raw DEFLATE streams.
    return MAGIC + zlib.compress(grid.tobytes(), level=6, wbits=-15)


def check(payload, table):
    if not payload.startswith(MAGIC):
        raise ValueError("Incompatible LUT version")
    raw = zlib.decompress(payload[len(MAGIC):], wbits=-15)
    grid = np.frombuffer(raw, dtype="<u2").reshape(97, 97, 97, 4)
    for axis in range(3):
        grid = np.cumsum(grid, axis=axis, dtype=np.uint16)
    np.testing.assert_array_equal(grid[..., 3], 65535)
    np.testing.assert_array_equal(grid[..., :3], np.rint(table.astype(np.float64) * 257))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="FilmLab-Python project directory")
    parser.add_argument("--check", action="store_true", help="Verify installed grids without writing")
    args = parser.parse_args()
    model = runpy.run_path(str(args.source / "filmlab/spectral.py"))
    if (model["N"], model["RANGE"], model["OFFSET"]) != (97, 8.0, 0.003):
        raise ValueError("Coordinate mapping differs from the Photons film shader")
    if not args.check:
        DEST.mkdir(parents=True, exist_ok=True)
    for key in model["STOCKS"]:
        lut = model["table"](key)
        path = DEST / f"{key}.film"
        data = path.read_bytes() if args.check else encode(lut)
        check(data, lut)
        if not args.check:
            path.write_bytes(data)
        print(f"{path.name:22s} {len(data):9,d} bytes", flush=True)


if __name__ == "__main__":
    main()
