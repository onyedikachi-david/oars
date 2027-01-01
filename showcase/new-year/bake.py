# Depth of field, baked once per screenshot: sharp at the shot's focus, softer with screen distance from it.
# Same rule as the engine's lens (pitch 30, yaw -10), which has no usable speed without a GPU.
import sys, math, os
import numpy as np
from PIL import Image, ImageFilter
from multiprocessing import Pool
os.makedirs("dof", exist_ok=True)
# state: (focus x, focus y in app window px, zoom, sharp half-band in film px)
S = {**{f"t{i}": (420, 300, 3.0, 300) for i in range(6)}, "over6": (690,370,1.85,290), "mon1": (690,470,1.75,320),
 "files0": (850,430,1.55,330), "files1": (850,430,1.55,330), "logs0": (920,420,1.95,290), "logs1": (920,420,1.95,290),
 **{f"ai{i}": (760,850,2.5,260) for i in range(5)}, "ai5": (850,590,1.85,300), "ai6": (850,590,1.85,300),
 "auto0": (900,530,1.72,330), "auto1": (900,530,1.72,330), "deploy": (860,610,1.8,310), "bak1": (930,420,1.65,300),
 "keys1": (650,605,1.8,300), "vnc1": (820,620,1.5,330), "site-dark": (720,340,1.65,300), "site-light": (720,340,1.65,300)}
tip, sg, cg = math.cos(math.radians(30)), math.sin(math.radians(-10)), math.cos(math.radians(-10))
def bake(n):
    fx, fy, z, d0 = S[n]
    im = Image.open(f"src/{n}.webp").convert("RGB").resize((4302, 2712)) if "site" in n else Image.open(f"src/{n}.webp").convert("RGB")
    w, h = im.size
    x = (np.arange(w, dtype=np.float32) / 3 + 5 - fx)[None, :]; y = (np.arange(h, dtype=np.float32) / 3 + 57 - fy)[:, None]
    r = np.clip((np.abs(z * tip * (sg * x + cg * y)) - d0) * 0.032, 0, 13) * 3 / z
    levels = [0, 2, 5, 11, 26]
    out = np.asarray(im, dtype=np.float32).copy()
    for a, b in zip(levels, levels[1:]):
        m = np.clip((r - a) / (b - a), 0, 1)[..., None]
        out += (np.asarray(im.filter(ImageFilter.GaussianBlur(b * 0.6)), dtype=np.float32) - out) * m
    Image.fromarray(out.round().astype(np.uint8)).save(f"dof/{n}.webp", quality=96, method=2)
    return n
if __name__ == "__main__":
    with Pool(4) as p: print(*p.imap_unordered(bake, sys.argv[1:] or S))
