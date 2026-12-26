"""Physically-inspired vinyl render (top-down, orthographic).

Writes two layers so the app can spin the record under a light that stays put:
  disc.png  — the record itself (albedo + groove texture, label hole transparent); rotates
  sheen.png — anisotropic groove highlights for a fixed studio light; does NOT rotate
"""
import numpy as np
from PIL import Image, ImageFilter

N = 1024
LABEL = .345   # label radius (fraction of disc radius) — the cover goes here
rng = np.random.default_rng(3)

y, x = np.mgrid[0:N, 0:N].astype(np.float64)
x = (x + .5) / N * 2 - 1
y = (y + .5) / N * 2 - 1
r = np.hypot(x, y)
th = np.arctan2(y, x)
inside = r <= 1.0

# ── zones: lead-in rim, grooved music area with a few track gaps, run-out, label
rim = (r > .975)
leadin = (r > .955) & (r <= .975)
runout = (r > LABEL + .02) & (r <= .40)
gaps = np.zeros_like(r, bool)
for g in (.52, .63, .76, .86):          # quiet bands between songs
    gaps |= np.abs(r - g) < .0022
music = inside & ~rim & ~leadin & ~runout & ~gaps & (r > .40)

# ── groove micro-relief: very fine rings with slowly varying pitch/depth (what you see as texture)
rings = np.sin(r * 2 * np.pi * 260 + 2.5 * np.sin(r * 37)) * .5 + .5
depth = .8 + .2 * np.sin(r * 91 + 1.3) * np.sin(r * 23)  # loud/quiet passages
groove = np.where(music, rings * depth, 0)

# ── base colour: deep black PVC, slightly lighter in grooves (they scatter light)
base = np.full(r.shape, .018)
base += np.where(music, .010 * groove, 0)
base += np.where(gaps | runout | leadin, .004, 0)
# a few dust specks and a faint scratch so the spin reads
dust = np.zeros_like(r)
for _ in range(60):
    rr = rng.uniform(.42, .97); a = rng.uniform(0, 2 * np.pi)
    cx, cy = rr * np.cos(a), rr * np.sin(a)
    dust += np.exp(-((x - cx) ** 2 + (y - cy) ** 2) / (2 * (rng.uniform(.6, 1.6) / N * 2) ** 2)) * rng.uniform(.1, .35)
a0 = rng.uniform(0, 2 * np.pi)
scratch = np.exp(-(((th - a0 + np.pi) % (2 * np.pi) - np.pi) * r / .0012) ** 2) * ((r > .55) & (r < .7)) * .025
# Turning cues (a perfect record looks still while it spins): the pressing is a little
# uneven around the circle, a few hairline arcs and brighter dust ride along with it.
swirl = (np.sin(th + 1.1) * .6 + np.sin(2 * th + .4 + r * 3) * .4) * .5 + .5
base += np.where(music, .03 * swirl * (.4 + .6 * groove), 0)
arcs = np.zeros_like(r)
for _ in range(7):
    rr = rng.uniform(.45, .93); a1 = rng.uniform(0, 2 * np.pi); span = rng.uniform(.25, .9)
    d_ang = ((th - a1 + np.pi) % (2 * np.pi)) - np.pi
    on = (d_ang > 0) & (d_ang < span)
    arcs += on * np.exp(-((r - rr) * N / 2 / .7) ** 2) * rng.uniform(.05, .11) * np.sin(np.clip(d_ang / span, 0, 1) * np.pi)
base = base + dust * .6 + scratch * 2 + arcs

alpha = np.clip((1.0 - r) * N / 2, 0, 1)                          # antialiased outer edge
hole = np.clip((r - LABEL) * N / 2, 0, 1)                         # label area stays empty
rgb = np.stack([base, base * .98, base * 1.03], -1)
# the rim bevel catches a little light
rgb += (np.clip(1 - np.abs(r - .988) / .012, 0, 1) * .05)[..., None]
disc = np.dstack([np.clip(rgb, 0, 1), (alpha * hole)[..., None]])
Image.fromarray((disc * 255).astype(np.uint8), 'RGBA').save('disc.png')

# ── sheen: Kajiya-Kay anisotropic specular on tangential grooves, two soft lights
T = np.stack([-np.sin(th), np.cos(th), np.zeros_like(th)], -1)    # groove tangent
V = np.array([0, 0, 1.0])
def light(direction, power, exp_):
    L = np.array(direction, float); L /= np.linalg.norm(L)
    H = L + V; H /= np.linalg.norm(H)
    th_ = T @ H
    s = np.sqrt(np.clip(1 - th_ ** 2, 0, 1)) ** exp_
    return s * power
spec = light([-.55, -.75, .55], 1.0, 90) + light([.6, .7, .9], .35, 40)
# grooved area: broad wedge highlight, textured by the groove relief
s_music = spec * (.35 + .65 * groove) * music
# smooth bands (gaps, run-out, lead-in) reflect sharper and brighter
s_smooth = (light([-.55, -.75, .55], 1.0, 300) + light([.6, .7, .9], .3, 150)) * (gaps | runout | leadin) * .9
sheen = np.clip(s_music * .55 + s_smooth * .8, 0, 1)
sheen = sheen * alpha * hole
img = Image.fromarray((np.clip(sheen, 0, 1) * 255).astype(np.uint8), 'L').filter(ImageFilter.GaussianBlur(.6))
white = Image.new('RGBA', (N, N), (255, 255, 255, 0)); white.putalpha(img)
white.save('sheen.png')

# ── preview: disc + sheen + a stand-in cover label, on the tile colour
bg = Image.new('RGBA', (N, N), (30, 28, 38, 255))
cov = Image.open('cover.png').convert('RGBA').resize((int(N * LABEL), int(N * LABEL)))
mask = Image.new('L', cov.size, 0)
from PIL import ImageDraw
ImageDraw.Draw(mask).ellipse([0, 0, cov.size[0] - 1, cov.size[1] - 1], fill=255)
o = (N - cov.size[0]) // 2
bg.paste(cov, (o, o), mask)
bg.alpha_composite(Image.open('disc.png'))
bg.alpha_composite(white)
bg.convert('RGB').resize((512, 512), Image.LANCZOS).save('preview_disc.png')
print('ok')
