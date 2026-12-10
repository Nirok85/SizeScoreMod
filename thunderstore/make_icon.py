from PIL import Image, ImageDraw, ImageFont
import os

S = 256
img = Image.new("RGBA", (S, S), (0, 0, 0, 255))
d = ImageDraw.Draw(img)

# vertical gradient background
for y in range(S):
    t = y / (S - 1)
    r = int(14 + 18 * t)
    g = int(17 + 22 * t)
    b = int(22 + 28 * t)
    d.line([(0, y), (S, y)], fill=(r, g, b, 255))

# subtle vignette-ish bottom glow
glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
gd = ImageDraw.Draw(glow)
gd.ellipse([-40, 150, S + 40, S + 90], fill=(60, 200, 140, 26))
img = Image.alpha_composite(img, glow)
d = ImageDraw.Draw(img)


def font(name, size):
    for candidate in (
        os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts", name),
        name,
    ):
        try:
            return ImageFont.truetype(candidate, size)
        except Exception:
            continue
    return ImageFont.load_default()


f_small = font("segoeuib.ttf", 13)
f_big = font("segoeuib.ttf", 20)

# three ascending "score" bars: small hider -> large hider
bars = [
    (44, 132, (61, 220, 132)),   # 0.5x
    (106, 100, (77, 163, 255)),  # 1.0x
    (168, 62, (255, 169, 77)),   # 1.7x
]
w = 44
base = 196
for x, top, color in bars:
    d.rounded_rectangle([x, top, x + w, base], radius=9, fill=color + (255,))

# baseline
d.line([(36, base + 4), (S - 36, base + 4)], fill=(120, 130, 145, 200), width=2)

# small multiplier marks above the bars
labels = ["x0.5", "x1.0", "x1.7"]
for (x, top, _), text in zip(bars, labels):
    tw = d.textlength(text, font=f_small)
    d.text((x + (w - tw) / 2, top - 22), text, font=f_small, fill=(190, 200, 214, 235))

title = "SizeScore"
tw = d.textlength(title, font=f_big)
d.text(((S - tw) / 2, 12), title, font=f_big, fill=(236, 240, 246, 255))

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "icon.png")
img.convert("RGB").save(out, "PNG", optimize=True)
print(out, os.path.getsize(out), img.size)
