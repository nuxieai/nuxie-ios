"""Draws assets/hills.png, the picture this page shows: a low sun over three
hills. Ours, made by this script and nothing else. Run: python3 draw-hills.py"""
import math
import os
from PIL import Image, ImageChops, ImageDraw, ImageFilter

W, H, S = 1290, 1080, 2  # drawn at twice the size, then scaled down for smooth edges


def lerp(a, b, t):
    return tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(3))


def main():
    w, h = W * S, H * S
    sky = Image.new("RGB", (w, h))
    px = ImageDraw.Draw(sky)
    top, mid, low = (38, 52, 96), (214, 122, 108), (250, 196, 140)
    for y in range(h):
        t = y / (h * 0.72)
        color = lerp(top, mid, t / 0.6) if t < 0.6 else lerp(mid, low, min(1.0, (t - 0.6) / 0.4))
        px.line([(0, y), (w, y)], fill=color)
    glow = Image.new("RGB", (w, h), (0, 0, 0))
    gd = ImageDraw.Draw(glow)
    cx, cy, r = int(w * 0.64), int(h * 0.52), int(h * 0.11)
    gd.ellipse([cx - r * 3, cy - r * 3, cx + r * 3, cy + r * 3], fill=(70, 44, 24))
    glow = glow.filter(ImageFilter.GaussianBlur(r * 1.4))
    sky = ImageChops.add(sky, glow)
    px = ImageDraw.Draw(sky)
    px.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(255, 236, 196))
    hills = [
        (0.60, 0.050, 1.3, 0.4, (150, 88, 104)),
        (0.70, 0.065, 0.9, 2.1, (92, 64, 96)),
        (0.82, 0.055, 1.7, 4.0, (44, 40, 70)),
    ]
    for base, tall, waves, shift, color in hills:
        points = [(0, h)]
        for x in range(0, w + 8, 8):
            a = x / w * math.pi * 2
            y = base + tall * math.sin(a * waves + shift) + tall * 0.35 * math.sin(a * waves * 2.3 + shift * 1.7)
            points.append((x, int(h * y)))
        points.append((w, h))
        px.polygon(points, fill=color)
    out = sky.resize((W, H), Image.LANCZOS)
    here = os.path.dirname(os.path.abspath(__file__))
    out.save(os.path.join(here, "assets", "hills.png"), optimize=True)


if __name__ == "__main__":
    main()
