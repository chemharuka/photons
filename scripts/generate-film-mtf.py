"""Bake FilmLab-Python 1.0's per-channel spatial filters for PhotonsCore.

    python3.11 scripts/generate-film-mtf.py /path/to/FilmLab-Python [--check]

Use the numerical requirements of generate-film-tables.py plus OpenCV 4.11.
The original filters(stock, long_edge) fits both the square kernel and
the coefficient of the separate low-frequency image, assuming a 36 mm frame.
"""

import argparse
from pathlib import Path
import struct
import sys
from types import ModuleType

import numpy as np
from threadpoolctl import threadpool_limits


DEST = Path(__file__).resolve().parents[1] / "Sources/PhotonsCore/FilmData"

# Separate the two filter sizes at FilmLab's 60 pixels/mm transition. The
# frequency samples are coarse relative to the Nyquist frequency of tiny
# images, so sample every integer there. Also include common export sizes.
SMALL = sorted({
    *range(1, 129), *range(136, 513, 8), *range(544, 2161, 32), 1080, 1200, 2160
})
LARGE = sorted({
    2161, *range(2176, 8193, 64), *range(8320, 16385, 128), *range(16640, 32769, 256),
    # APS can exceed 32768 equivalent pixels even on a 21K panorama.
    # Cover the 36 mm equivalents of 60K APS images down to -3 EV.
    *range(33280, 65537, 512), *range(66560, 131073, 1024),
    3000, 4000, 5976, 6000, 8000, 10000, 12000, 14204, 16000, 20000, 24000, 30000
})


def record(model, stock, edge, radius):
    kernel, wide = model.filters(stock, edge)
    # One octant is sufficient because FilmLab fits a symmetric 2-D filter.
    # h = max(|x|, |y|), w = min(|x|, |y|). The centre is the first sample.
    y, x = np.tril_indices(radius + 1)
    octant = kernel[:, radius + y, radius + x].T
    a, b = np.abs(np.mgrid[-radius:radius+1, -radius:radius+1])
    h = np.maximum(a, b)
    restored = octant[h * (h + 1) // 2 + np.minimum(a, b)]
    np.testing.assert_array_equal(restored, kernel.transpose(1, 2, 0))
    # Some tiny frames have large cancelling coefficients, rounded by the
    # original model to Float32. Test the sum with room for that rounding.
    np.testing.assert_allclose(restored.sum((0, 1), dtype=float) + wide, 1, atol=5e-6)
    # MTF1 record: edge, three wide coefficients, then RGB triples.
    return np.concatenate(([edge], wide, octant.ravel())).astype("<f4").tobytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="FilmLab-Python project directory")
    parser.add_argument("--check", action="store_true", help="Verify resources without writing")
    args = parser.parse_args()

    # Import mtf.py with its original relative imports without loading the
    # viewer or the RAW decoder via filmlab/__init__.py.
    sys.dont_write_bytecode = True
    package = ModuleType("filmlab")
    package.__path__ = [str(args.source.resolve() / "filmlab")]
    sys.modules["filmlab"] = package
    import filmlab.mtf as model

    if not args.check:
        DEST.mkdir(parents=True, exist_ok=True)
    header = struct.pack("<4sHH", b"MTF1", len(SMALL), len(LARGE))
    with threadpool_limits(limits=1, user_api="blas"):
        for stock in model.MTF_STOCKS:
            path = DEST / f"{stock}.mtf"
            data = b"".join(record(model, stock, edge, radius)
                            for edges, radius in [(SMALL, 4), (LARGE, 9)] for edge in edges)
            if args.check:
                saved = path.read_bytes()
                if not saved.startswith(header):
                    raise ValueError(f"Incompatible grid in {path}")
                np.testing.assert_allclose(np.frombuffer(saved[len(header):], "<f4"),
                                           np.frombuffer(data, "<f4"), rtol=0, atol=1e-6)
            else:
                path.write_bytes(header + data)
            print(f"{path.name:22s} {len(SMALL)} small and {len(LARGE)} large filters", flush=True)


if __name__ == "__main__":
    main()
