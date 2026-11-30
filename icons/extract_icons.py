#!/usr/bin/env python3
"""Crop icon drawings from the MK mobile layout screenshot and turn them
into white-silhouette RGBA PNGs (alpha = normalized luminance) for the
MK9TouchEditor v5 button art."""
from PIL import Image, ImageFilter
import os

SRC = "/home/hatch/workspace/user/files/7548FD11-7135-4BDD-AAC4-79DFAF5C3D87-photo-71652355-E35B-4A5C-868B-352F242CA16E.jpg"
OUT = os.path.dirname(os.path.abspath(__file__))

# centers in file pixels (1125x633), from visual grounding (0-1000 -> px)
ICONS = {
    "swirl":  (803, 193, 76),   # HIGH ATTACK gold swirl -> HAND buttons
    "fist":   (991, 193, 76),   # BLOCK white fist -> RT Block
    "kick":   (803, 360, 76),   # LOW ATTACK purple kick figure -> LEG buttons
    "dragon": (991, 360, 76),   # SPECIAL MOVE red dragon -> X-RAY
    "throw":  (358, 520, 76),   # THROW figure -> RB Throw
    "tag":    (770, 521, 76),   # TAG SWITCH tag -> LB Tag
    "chevron":(1006, 521, 76),  # INTERACT chevron -> LT Flip Stance
    "pause":  (562, 58, 56),    # PAUSE bars -> Start
}

im = Image.open(SRC).convert("RGB")
W, H = im.size
print("source", W, H)

for name, (cx, cy, size) in ICONS.items():
    half = size // 2
    crop = im.crop((cx - half, cy - half, cx + half, cy + half))
    # luminance as alpha; normalize so the brightest pixel is fully opaque
    lum = crop.convert("L")
    # slight blur to soften JPEG artifacts
    lum = lum.filter(ImageFilter.GaussianBlur(0.6))
    lo, hi = lum.getextrema()
    # lift the floor a little to drop the dark background, stretch to full range
    scale = 255.0 / max(1, hi - lo)
    alpha = lum.point(lambda p: max(0, min(255, int((p - lo) * scale))))
    out = Image.new("RGBA", crop.size, (255, 255, 255, 0))
    out.putalpha(alpha)
    out.save(os.path.join(OUT, f"icon_{name}.png"))
    print(f"{name}: crop {size}x{size} at ({cx},{cy}) lum range {lo}..{hi}")

# contact sheet for visual check
sheet = Image.new("RGB", (76 * 4, 76 * 2 + 8), (24, 24, 24))
for i, name in enumerate(["swirl", "fist", "kick", "dragon", "throw", "tag", "chevron", "pause"]):
    p = Image.open(os.path.join(OUT, f"icon_{name}.png")).convert("RGBA")
    bg = Image.new("RGBA", p.size, (40, 40, 40, 255))
    bg.alpha_composite(p)
    sheet.paste(bg.convert("RGB"), ((i % 4) * 76, (i // 4) * (76 + 8)))
sheet.save(os.path.join(OUT, "contact.png"))
print("contact sheet saved")
