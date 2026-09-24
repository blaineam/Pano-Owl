#!/usr/bin/env python3
"""Exit 0 when two screenshots show the same settled screen, 1 otherwise.

Pano Owl's capture scene animates (pulsing aim dots, the AR reticle), so two
captures are almost never byte-identical even on a finished screen. What must
be identical is the UI: a tab or cover transition, or a list still loading,
moves a large share of the frame; ambient animation moves a sliver.
A frame pair counts as settled when fewer than --max-changed of the pixels
differ by more than --delta in any channel (compared at quarter scale).

Usage: frames_settled.py a.png b.png [--max-changed 0.03] [--delta 24]
       frames_settled.py --island shot.png   (exit 0 = Dynamic Island drawn)
"""
import argparse
import sys

from PIL import Image, ImageChops


def island_visible(path: str) -> bool:
    """True when the top-centre of an iPhone frame holds a solid black pill."""
    im = Image.open(path).convert("RGB")
    w = im.width
    box = im.crop((int(w * 0.36), int(w * 0.02), int(w * 0.64), int(w * 0.11)))
    colors = box.getcolors(box.width * box.height) or []
    black = sum(n for n, c in colors if c == (0, 0, 0))
    return black > box.width * box.height * 0.25


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == "--island":
        seen = island_visible(sys.argv[2])
        print("island visible" if seen else "no island")
        return 0 if seen else 1
    p = argparse.ArgumentParser()
    p.add_argument("a")
    p.add_argument("b")
    p.add_argument("--max-changed", type=float, default=0.03)
    p.add_argument("--delta", type=int, default=24)
    args = p.parse_args()

    a = Image.open(args.a).convert("RGB")
    b = Image.open(args.b).convert("RGB")
    if a.size != b.size:
        print(f"size differs: {a.size} vs {b.size}")
        return 1
    small = (max(1, a.width // 4), max(1, a.height // 4))
    diff = ImageChops.difference(a.resize(small), b.resize(small))
    # Per pixel, the largest channel difference.
    r, g, bl = diff.split()
    peak = ImageChops.lighter(ImageChops.lighter(r, g), bl)
    hist = peak.histogram()
    changed = sum(hist[args.delta + 1:])
    share = changed / (small[0] * small[1])
    print(f"changed {share:.4%}")
    return 0 if share <= args.max_changed else 1


if __name__ == "__main__":
    sys.exit(main())
