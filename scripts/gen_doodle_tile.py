#!/usr/bin/env python3
"""Generates the doodle tile behind the built-in chat backgrounds.

One seeded run writes three files that every app draws from:

  Resources/chat-doodles/tile.json            the source: doodle kinds as path commands on a unit box, then the placements
  Sources/IronPetKit/ChatDoodleTile.swift     the same data as a Swift table (the Mac and the iPhone app)
  desktop/shell-core/src/doodle_tile.rs       the same data as a Rust table (the desktop app)

A kind is a list of path commands in a unit box centred on the origin (x right, y down, -0.5 to 0.5): ["M", x, y], ["L", x, y],
["C", x1, y1, x2, y2, x, y] and ["Z"]. A placement draws a kind at (x, y) in a 512 by 512 pt tile, `scale` pt per unit and
`rotation` degrees clockwise. Placements are spread over a torus, so the tile repeats without a seam. A doodle that crosses an
edge also has a copy on the opposite side (`wrap` is true for those). An app that draws the tile many times draws the originals
only, because the neighbouring tile's original already reaches over the edge. An app that draws one tile into an image draws both.

Run from the repository root: python3 scripts/gen_doodle_tile.py
"""
import json
import math
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SEED = 1377
TILE = 512.0
LINE_WIDTH = 1.5
MIN_GAP = 4.0       # pt between the bounds of two doodles, at the least
MAX_GAP = 22.0      # pt from a doodle to its nearest neighbour, at the most (a test checks both)
KAPPA = 0.5522847498


# ---- path helpers -------------------------------------------------------------------------------------------------

def ellipse(cx, cy, rx, ry):
    k = KAPPA
    return [
        ["M", cx + rx, cy],
        ["C", cx + rx, cy + k * ry, cx + k * rx, cy + ry, cx, cy + ry],
        ["C", cx - k * rx, cy + ry, cx - rx, cy + k * ry, cx - rx, cy],
        ["C", cx - rx, cy - k * ry, cx - k * rx, cy - ry, cx, cy - ry],
        ["C", cx + k * rx, cy - ry, cx + rx, cy - k * ry, cx + rx, cy],
        ["Z"],
    ]


def circle(cx, cy, r):
    return ellipse(cx, cy, r, r)


def line(x1, y1, x2, y2):
    return [["M", x1, y1], ["L", x2, y2]]


def poly(points, closed=True):
    cmds = [["M", *points[0]]] + [["L", *p] for p in points[1:]]
    return cmds + ([["Z"]] if closed else [])


def rrect(x, y, w, h, r):
    k = r * (1 - KAPPA)
    return [
        ["M", x + r, y],
        ["L", x + w - r, y],
        ["C", x + w - k, y, x + w, y + k, x + w, y + r],
        ["L", x + w, y + h - r],
        ["C", x + w, y + h - k, x + w - k, y + h, x + w - r, y + h],
        ["L", x + r, y + h],
        ["C", x + k, y + h, x, y + h - k, x, y + h - r],
        ["L", x, y + r],
        ["C", x, y + k, x + k, y, x + r, y],
        ["Z"],
    ]


def star(points, outer, inner):
    pts = []
    for i in range(points * 2):
        a = i * math.pi / points - math.pi / 2
        r = outer if i % 2 == 0 else inner
        pts.append((r * math.cos(a), r * math.sin(a)))
    return poly(pts)


# ---- the doodles: IronPet's own, simple line drawings --------------------------------------------------------------
# name -> (size class, commands). "filler" kinds are drawn small, "mid" kinds mid-sized, "large" kinds up to the largest.

KINDS = {
    "dot": ("filler", circle(0, 0, 0.14)),
    "ring": ("filler", circle(0, 0, 0.4)),
    "star": ("filler", star(5, 0.5, 0.21)),
    "sparkle": ("filler", [
        ["M", 0, -0.5], ["C", 0.02, -0.12, 0.12, -0.02, 0.5, 0],
        ["C", 0.12, 0.02, 0.02, 0.12, 0, 0.5], ["C", -0.02, 0.12, -0.12, 0.02, -0.5, 0],
        ["C", -0.12, -0.02, -0.02, -0.12, 0, -0.5], ["Z"]]),
    "plus": ("filler", line(0, -0.4, 0, 0.4) + line(-0.4, 0, 0.4, 0)),
    "heart": ("filler", [
        ["M", 0, 0.42], ["C", -0.62, -0.02, -0.34, -0.5, 0, -0.14],
        ["C", 0.34, -0.5, 0.62, -0.02, 0, 0.42], ["Z"]]),
    "squiggle": ("filler", [
        ["M", -0.5, 0.05], ["C", -0.38, -0.3, -0.2, -0.3, -0.1, 0.0],
        ["C", 0.0, 0.3, 0.2, 0.3, 0.3, 0.0], ["C", 0.36, -0.15, 0.44, -0.18, 0.5, -0.1]]),
    "paw": ("large",
            ellipse(0, 0.2, 0.27, 0.21)
            + ellipse(-0.37, -0.07, 0.1, 0.14) + ellipse(-0.14, -0.3, 0.1, 0.14)
            + ellipse(0.14, -0.3, 0.1, 0.14) + ellipse(0.37, -0.07, 0.1, 0.14)),
    "ears": ("large", [
        ["M", -0.38, 0.4], ["C", -0.55, 0.15, -0.52, -0.1, -0.4, -0.46], ["L", -0.12, -0.26],
        ["C", -0.04, -0.29, 0.04, -0.29, 0.12, -0.26], ["L", 0.4, -0.46],
        ["C", 0.52, -0.1, 0.55, 0.15, 0.38, 0.4], ["C", 0.2, 0.5, -0.2, 0.5, -0.38, 0.4], ["Z"]]
         + circle(-0.17, 0.02, 0.04) + circle(0.17, 0.02, 0.04)
         + [["M", -0.05, 0.16], ["L", 0.05, 0.16], ["L", 0, 0.22], ["Z"]]),
    "bowl": ("mid", line(-0.5, -0.08, 0.5, -0.08) + [
        ["M", -0.44, -0.08], ["C", -0.4, 0.32, -0.2, 0.4, 0, 0.4], ["C", 0.2, 0.4, 0.4, 0.32, 0.44, -0.08]]
         + line(-0.2, 0.43, -0.25, 0.5) + line(0.2, 0.43, 0.25, 0.5)
         + circle(-0.12, -0.2, 0.07) + circle(0.1, -0.24, 0.07) + circle(0.28, -0.18, 0.06)),
    "ball": ("mid", circle(0, 0, 0.45)
             + [["M", -0.4, -0.2], ["C", -0.12, -0.05, -0.12, 0.1, -0.4, 0.22]]
             + [["M", 0.4, -0.2], ["C", 0.12, -0.05, 0.12, 0.1, 0.4, 0.22]]),
    "bone": ("large", [
        ["M", -0.25, -0.1], ["L", 0.25, -0.1], ["C", 0.25, -0.35, 0.5, -0.3, 0.5, -0.08],
        ["C", 0.5, 0.05, 0.42, 0.1, 0.38, 0.1], ["C", 0.5, 0.12, 0.5, 0.38, 0.3, 0.35],
        ["C", 0.22, 0.34, 0.25, 0.2, 0.25, 0.1], ["L", -0.25, 0.1], ["C", -0.25, 0.2, -0.22, 0.34, -0.3, 0.35],
        ["C", -0.5, 0.38, -0.5, 0.12, -0.38, 0.1], ["C", -0.42, 0.1, -0.5, 0.05, -0.5, -0.08],
        ["C", -0.5, -0.3, -0.25, -0.35, -0.25, -0.1], ["Z"]]),
    "fish": ("large", [
        ["M", -0.5, 0], ["C", -0.35, -0.3, 0.0, -0.3, 0.22, 0], ["C", 0.0, 0.3, -0.35, 0.3, -0.5, 0], ["Z"],
        ["M", 0.22, 0], ["L", 0.5, -0.24], ["L", 0.5, 0.24], ["Z"]] + circle(-0.3, -0.04, 0.035)),
    "laptop": ("large",
               poly([(-0.34, -0.4), (0.34, -0.4), (0.34, 0.12), (-0.34, 0.12)])
               + poly([(-0.5, 0.12), (0.5, 0.12), (0.5, 0.28), (-0.5, 0.28)])
               + [["M", -0.14, 0.2], ["L", 0.14, 0.2]]
               + [["M", -0.18, -0.2], ["L", -0.06, -0.12], ["L", -0.18, -0.04]]),
    "cup": ("mid", [
        ["M", -0.3, -0.18], ["L", -0.24, 0.34], ["C", -0.23, 0.42, 0.23, 0.42, 0.24, 0.34], ["L", 0.3, -0.18], ["Z"],
        ["M", 0.3, -0.06], ["C", 0.56, -0.06, 0.56, 0.22, 0.27, 0.22],
        ["M", -0.1, -0.3], ["C", -0.2, -0.38, 0.0, -0.42, -0.1, -0.5],
        ["M", 0.08, -0.3], ["C", -0.02, -0.38, 0.18, -0.42, 0.08, -0.5]]),
    "bubble": ("large", rrect(-0.5, -0.38, 1.0, 0.62, 0.16)
               + [["M", -0.22, 0.24], ["L", -0.3, 0.46], ["L", 0.0, 0.24]]
               + circle(-0.24, -0.07, 0.04) + circle(0, -0.07, 0.04) + circle(0.24, -0.07, 0.04)),
    "prompt": ("large", rrect(-0.5, -0.38, 1.0, 0.76, 0.1)
               + [["M", -0.3, -0.14], ["L", -0.12, 0.0], ["L", -0.3, 0.14]] + line(0.0, 0.16, 0.24, 0.16)),
    "calendar": ("large", rrect(-0.42, -0.36, 0.84, 0.8, 0.08) + line(-0.42, -0.12, 0.42, -0.12)
                 + line(-0.2, -0.48, -0.2, -0.26) + line(0.2, -0.48, 0.2, -0.26)
                 + circle(-0.2, 0.04, 0.035) + circle(0, 0.04, 0.035) + circle(0.2, 0.04, 0.035)
                 + circle(-0.2, 0.24, 0.035) + circle(0, 0.24, 0.035)),
    "mic": ("large", rrect(-0.16, -0.5, 0.32, 0.54, 0.16)
            + [["M", -0.32, -0.06], ["C", -0.32, 0.34, 0.32, 0.34, 0.32, -0.06]]
            + line(0, 0.26, 0, 0.44) + line(-0.17, 0.46, 0.17, 0.46)),
    "ghost": ("mid", [
        ["M", -0.36, 0.42], ["L", -0.36, -0.04], ["C", -0.36, -0.58, 0.36, -0.58, 0.36, -0.04], ["L", 0.36, 0.42],
        ["L", 0.18, 0.3], ["L", 0, 0.42], ["L", -0.18, 0.3], ["Z"]]
              + ellipse(-0.13, -0.08, 0.04, 0.06) + ellipse(0.13, -0.08, 0.04, 0.06)),
}
NAMES = list(KINDS)
SIZE = {"filler": (10, 16), "mid": (28, 40), "large": (46, 64)}
COUNT = {"large": 22, "mid": 40}
MAX_DOTS = 18


def bounding_radius(cmds):
    """The radius of a circle around the origin that holds every point of the doodle, control points included."""
    r = 0.0
    for c in cmds:
        for i in range(1, len(c), 2):
            r = max(r, math.hypot(c[i], c[i + 1]))
    return round(r, 3)


def torus_gap(a, b):
    dx = abs(a["x"] - b["x"])
    dy = abs(a["y"] - b["y"])
    dx = min(dx, TILE - dx)
    dy = min(dy, TILE - dy)
    return math.hypot(dx, dy) - a["r"] - b["r"]


def nearest_gap(item, others):
    return min((torus_gap(item, o) for o in others), default=1e9)


def build():
    rng = random.Random(SEED)
    radius = {n: bounding_radius(KINDS[n][1]) for n in NAMES}
    placed = []

    def bag(cls):
        names = [n for n in NAMES if KINDS[n][0] == cls]
        while True:
            rng.shuffle(names)
            yield from names

    bags = {c: bag(c) for c in ("large", "mid", "filler")}

    def candidate(cls):
        name = next(bags[cls])
        lo, hi = SIZE[cls]
        scale = round(rng.uniform(lo, hi), 1)
        return {"kind": name, "scale": scale, "rotation": round(rng.uniform(-50, 50), 1), "r": scale * radius[name]}

    def best_position(item, tries):
        best = None
        for _ in range(tries):
            item["x"], item["y"] = rng.uniform(0, TILE), rng.uniform(0, TILE)
            gap = nearest_gap(item, placed)
            if best is None or gap > best[0]:
                best = (gap, item["x"], item["y"])
        return best

    for cls in ("large", "mid"):
        for _ in range(COUNT[cls]):
            item = candidate(cls)
            gap, item["x"], item["y"] = best_position(item, 600)
            placed.append(item)
    # Fillers go into the widest hole each time, until no hole takes one. Dots are only for the last small holes, so they stay few.
    misses = 0
    dots = 0
    while misses < 60:
        item = candidate("filler")
        if item["kind"] == "dot" and dots >= MAX_DOTS:
            continue
        gap, x, y = best_position(item, 500)
        if gap < MIN_GAP:
            misses += 1
            continue
        item["x"], item["y"] = x, y
        placed.append(item)
        dots += item["kind"] == "dot"
        misses = 0
    return radius, placed


def with_copies(placed, radius):
    out = []
    for p in placed:
        out.append({"kind": p["kind"], "x": round(p["x"], 1), "y": round(p["y"], 1), "scale": p["scale"],
                    "rotation": p["rotation"], "wrap": False})
    originals = list(out)
    for p in originals:
        r = p["scale"] * radius[p["kind"]]
        for dx in (-TILE, 0.0, TILE):
            for dy in (-TILE, 0.0, TILE):
                if dx == 0 and dy == 0:
                    continue
                x, y = p["x"] + dx, p["y"] + dy
                if -r < x < TILE + r and -r < y < TILE + r:
                    out.append({**p, "x": round(x, 1), "y": round(y, 1), "wrap": True})
    return out


def num(v):
    return repr(round(v, 3)) if isinstance(v, float) else repr(v)


OPS = {"M": 0, "L": 1, "C": 2, "Z": 3}


def swift_table(data):
    kinds = []
    for k in data["kinds"]:
        cmds = ", ".join("[" + ", ".join([str(OPS[c[0]])] + [num(float(v)) for v in c[1:]]) + "]" for c in k["path"])
        kinds.append(f'        Kind(name: "{k["name"]}", radius: {num(k["radius"])}, path: [{cmds}]),')
    index = {k["name"]: i for i, k in enumerate(data["kinds"])}
    places = [
        f'        Placement({index[p["kind"]]}, {num(p["x"])}, {num(p["y"])}, {num(p["scale"])}, {num(p["rotation"])}, {"true" if p["wrap"] else "false"}),'
        for p in data["placements"]]
    return f"""// Generated by scripts/gen_doodle_tile.py from Resources/chat-doodles/tile.json. Do not edit by hand.
import Foundation

/// The doodle tile behind the built-in chat backgrounds: path commands for each doodle on a unit box, and where the doodles go in a
/// {int(TILE)} by {int(TILE)} pt tile. The Mac and the iPhone app draw it through `ChatBackgrounds`, and the desktop app has the same table in Rust.
public enum ChatDoodleTile {{
    public static let size: Double = {num(TILE)}
    public static let lineWidth: Double = {num(LINE_WIDTH)}

    /// A doodle. A path command is `[op, numbers...]`: 0 move to (x, y), 1 line to (x, y), 2 curve to (x1, y1, x2, y2, x, y), 3 close.
    public struct Kind: Sendable {{
        public let name: String
        public let radius: Double
        public let path: [[Double]]
    }}

    /// One doodle in the tile. `wrap` marks the copy of a doodle that crosses an edge, drawn again on the opposite side.
    public struct Placement: Sendable {{
        public let kind: Int
        public let x: Double
        public let y: Double
        public let scale: Double
        public let rotation: Double
        public let wrap: Bool

        init(_ kind: Int, _ x: Double, _ y: Double, _ scale: Double, _ rotation: Double, _ wrap: Bool) {{
            self.kind = kind; self.x = x; self.y = y; self.scale = scale; self.rotation = rotation; self.wrap = wrap
        }}
    }}

    public static let kinds: [Kind] = [
{chr(10).join(kinds)}
    ]

    public static let placements: [Placement] = [
{chr(10).join(places)}
    ]
}}
"""


def rust_table(data):
    kinds = []
    for k in data["kinds"]:
        cmds = ", ".join("&[" + ", ".join([num(float(OPS[c[0]]))] + [num(float(v)) for v in c[1:]]) + "]" for c in k["path"])
        kinds.append(f'    Kind {{ name: "{k["name"]}", radius: {num(k["radius"])}, path: &[{cmds}] }},')
    index = {k["name"]: i for i, k in enumerate(data["kinds"])}
    places = [
        f'    Placement {{ kind: {index[p["kind"]]}, x: {num(p["x"])}, y: {num(p["y"])}, scale: {num(p["scale"])}, rotation: {num(p["rotation"])}, wrap: {"true" if p["wrap"] else "false"} }},'
        for p in data["placements"]]
    return f"""// Generated by scripts/gen_doodle_tile.py from Resources/chat-doodles/tile.json. Do not edit by hand.
//! The doodle tile behind the built-in chat backgrounds: path commands for each doodle on a unit box, and where the doodles go in a
//! {int(TILE)} by {int(TILE)} pt tile. The Mac and the iPhone app have the same table in Swift (`ChatDoodleTile` in IronPetKit).

pub const SIZE: f32 = {num(TILE)};
pub const LINE_WIDTH: f32 = {num(LINE_WIDTH)};

/// A doodle. A path command is `[op, numbers...]`: 0 move to (x, y), 1 line to (x, y), 2 curve to (x1, y1, x2, y2, x, y), 3 close.
pub struct Kind {{
    pub name: &'static str,
    pub radius: f32,
    pub path: &'static [&'static [f32]],
}}

/// One doodle in the tile. `wrap` marks the copy of a doodle that crosses an edge, drawn again on the opposite side.
#[derive(Debug, Clone, Copy)]
pub struct Placement {{
    pub kind: usize,
    pub x: f32,
    pub y: f32,
    pub scale: f32,
    pub rotation: f32,
    pub wrap: bool,
}}

pub const KINDS: [Kind; {len(data["kinds"])}] = [
{chr(10).join(kinds)}
];

pub const PLACEMENTS: [Placement; {len(data["placements"])}] = [
{chr(10).join(places)}
];
"""


def main():
    radius, placed = build()
    placements = with_copies(placed, radius)
    data = {
        "size": TILE,
        "lineWidth": LINE_WIDTH,
        "minGap": MIN_GAP,
        "maxGap": MAX_GAP,
        "kinds": [{"name": n, "radius": radius[n],
                   "path": [[c[0]] + [round(float(v), 3) for v in c[1:]] for c in KINDS[n][1]]} for n in NAMES],
        "placements": placements,
    }
    originals = [p for p in placements if not p["wrap"]]
    gaps = []
    for i, p in enumerate(placed):
        gaps.append(nearest_gap(p, placed[:i] + placed[i + 1:]))
    print(f"{len(originals)} doodles, {len(placements) - len(originals)} wrap copies, "
          f"nearest gap {min(gaps):.1f} to {max(gaps):.1f} pt")
    assert min(gaps) >= MIN_GAP - 0.01 and max(gaps) <= MAX_GAP, "the gaps are outside the limits: change the seed or the counts"
    out = ROOT / "Resources/chat-doodles"
    out.mkdir(parents=True, exist_ok=True)
    (out / "tile.json").write_text(json.dumps(data, indent=1) + "\n")
    (ROOT / "Sources/IronPetKit/ChatDoodleTile.swift").write_text(swift_table(data))
    (ROOT / "desktop/shell-core/src/doodle_tile.rs").write_text(rust_table(data))


if __name__ == "__main__":
    main()
