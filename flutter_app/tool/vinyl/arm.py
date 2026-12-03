"""Tonearm render: SDF ray-marching in numpy, chrome + satin parts, top-down orthographic.

Output arm.png (RGBA, the arm with its soft shadow baked in). Pivot is at PIVOT_PX in the
image, which is where the app rotates it around. Units: 1.0 = disc radius.
"""
import numpy as np
from PIL import Image, ImageFilter

W, H = 520, 900            # pixels
S = 300.0                  # pixels per unit (disc radius = 300 px → disc image 600 px wide)
PIVOT = np.array([.0, .0])  # arm pivot in scene units; the image is laid out around it
X0, Y0 = -1.05, -.45       # scene coords of the image's top-left corner

yy, xx = np.mgrid[0:H, 0:W].astype(np.float64)
px = X0 + (xx + .5) / S
py = Y0 + (yy + .5) / S

def length(v):
    return np.sqrt(np.sum(v * v, axis=-1))

def sd_capsule(p, a, b, r):
    pa, ba = p - a, b - a
    h = np.clip(np.sum(pa * ba, -1) / np.dot(ba, ba), 0, 1)
    return length(pa - ba * h[..., None]) - r

def sd_cyl_z(p, c, r, h0, h1):        # vertical cylinder
    d = np.stack([length(p[..., :2] - c) - r, np.maximum(h0 - p[..., 2], p[..., 2] - h1)], -1)
    return np.minimum(np.maximum(d[..., 0], d[..., 1]), 0) + length(np.maximum(d, 0))

def sd_box(p, c, half, ang, rad):     # rounded box, rotated about z
    q = p - c
    ca, sa = np.cos(-ang), np.sin(-ang)
    q = np.stack([q[..., 0] * ca - q[..., 1] * sa, q[..., 0] * sa + q[..., 1] * ca, q[..., 2]], -1)
    d = np.abs(q) - (np.array(half) - rad)
    return length(np.maximum(d, 0)) + np.minimum(np.max(d, -1), 0) - rad

# the arm: S-curve from the pivot down to the headshell (points in x, y, z)
ARM = [(0, 0), (-.02, .25), (-.03, .62), (-.10, .95), (-.26, 1.20), (-.44, 1.38)]
ARM = [np.array([a, b, .10]) for a, b in ARM]
HEAD = np.array([-.52, 1.46, .085])
HEAD_ANG = np.deg2rad(-45 - 90)

def scene(p):
    """Returns (distance, material id): 0 chrome, 1 satin black, 2 dark rubber."""
    d_base = sd_cyl_z(p, PIVOT, .19, .0, .05)                       # plinth disc
    d_ring = sd_cyl_z(p, PIVOT, .13, .05, .08)
    d_gimbal = sd_cyl_z(p, PIVOT, .07, .08, .16)
    d_tube = np.min([sd_capsule(p, ARM[i], ARM[i + 1], .028) for i in range(len(ARM) - 1)], 0)
    d_tube = np.minimum(d_tube, sd_capsule(p, np.array([0, 0, .13]), ARM[0], .03))
    d_back = sd_capsule(p, np.array([0, 0, .11]), np.array([.0, -.26, .11]), .022)
    d_weight = np.maximum(np.abs(length(p[..., [0, 2]] - np.array([0, .11])) ) - .075,
                          np.abs(p[..., 1] + .30) - .07)
    d_head = sd_box(p, HEAD, (.06, .11, .022), HEAD_ANG, .02)
    d_cart = sd_box(p, HEAD + np.array([.0, .0, -.03]), (.045, .06, .025), HEAD_ANG, .008)
    d_lift = sd_capsule(p, HEAD + np.array([.07, -.05, .0]), HEAD + np.array([.13, -.02, .02]), .008)
    chrome = np.minimum.reduce([d_ring, d_gimbal, d_tube, d_back, d_lift, d_head])
    satin = np.minimum(d_base, d_weight)
    rubber = d_cart
    d = np.minimum.reduce([chrome, satin, rubber])
    mat = np.where(d == chrome, 0, np.where(d == satin, 1, 2))
    return d, mat

# orthographic rays straight down
ro = np.stack([px, py, np.full_like(px, .5)], -1)
t = np.zeros(px.shape)
hit = np.zeros(px.shape, bool)
for _ in range(90):
    p = ro + np.array([0, 0, -1.0]) * t[..., None]
    d, _ = scene(p)
    hit |= d < 4e-4
    t = np.where(hit, t, t + np.maximum(d, 2e-4))
    if (t > .6).all():
        break
p = ro + np.array([0, 0, -1.0]) * t[..., None]
_, mat = scene(p)
hit &= t < .55

e = 1.5e-3
def grad(p):
    n = np.stack([
        scene(p + np.array([e, 0, 0]))[0] - scene(p - np.array([e, 0, 0]))[0],
        scene(p + np.array([0, e, 0]))[0] - scene(p - np.array([0, e, 0]))[0],
        scene(p + np.array([0, 0, e]))[0] - scene(p - np.array([0, 0, e]))[0]], -1)
    return n / (length(n)[..., None] + 1e-9)
n = grad(p)

# studio environment: big softbox up-left, a strip light right, dark room below
def env(d):
    # dark studio; one tall softbox slightly up-left of straight above, a warm rim from the right,
    # and a faint horizon glow — tubes seen from above sweep through all of it
    x, y, z = d[..., 0], d[..., 1], d[..., 2]
    base = .03 + .05 * np.clip(z, 0, 1)
    soft = np.exp(-((x + .22) ** 2 / .012 + (y + .18) ** 2 / .09)) * 3.2
    soft2 = np.exp(-((x - .30) ** 2 / .004 + (y - .1) ** 2 / .2)) * 1.1
    rim = np.exp(-((z - .15) ** 2) / .02) * (.35 + .5 * np.clip(x, 0, 1))
    return (base + soft + soft2 + rim) * (z > -.05)

V = np.array([0, 0, 1.0])
refl = 2 * np.sum(n * V, -1)[..., None] * n - V
L = np.array([-.45, -.55, .7]); L /= np.linalg.norm(L)
ndl = np.clip(np.sum(n * L, -1), 0, 1)
fres = .04 + .96 * (1 - np.clip(np.sum(n * V, -1), 0, 1)) ** 5

chrome_c = env(refl) * (.75 + .25 * fres)
chrome_rgb = np.stack([chrome_c * .97, chrome_c * .98, chrome_c * 1.02], -1)
satin_c = .035 + .05 * ndl + .25 * env(refl) * .18
satin_rgb = np.stack([satin_c] * 3, -1) * np.array([1, 1, 1.04])
rub_c = .02 + .03 * ndl
rub_rgb = np.stack([rub_c] * 3, -1)
# flat tops: brushed aluminium — concentric brushing around the pivot catches the light as a wedge
rel = p[..., :2] - PIVOT
ang = np.arctan2(rel[..., 1], rel[..., 0])
Tb = np.stack([-np.sin(ang), np.cos(ang), np.zeros_like(ang)], -1)
Hh = L + V; Hh /= np.linalg.norm(Hh)
brush = np.sqrt(np.clip(1 - np.sum(Tb * Hh, -1) ** 2, 0, 1)) ** 30
flat = n[..., 2] > .97
grain = np.sin(length(rel) * 2400) * .015
alu = .16 + .55 * brush + grain
alu_rgb = np.stack([alu, alu, alu * 1.03], -1)
chrome_rgb = np.where((flat & (mat == 0))[..., None], alu_rgb, chrome_rgb)
# headshell top: a soft gradient along its length, like a curved stamped plate
hd = p[..., :2] - HEAD[:2]
along = (hd[..., 0] * np.cos(HEAD_ANG) + hd[..., 1] * np.sin(HEAD_ANG)) / .11
on_head = (length(hd) < .14) & flat
chrome_rgb = np.where(on_head[..., None], np.stack([.25 + .35 * np.clip(.5 - along * .5, 0, 1)] * 3, -1), chrome_rgb)
satin_c = np.where(n[..., 2] > .97, .05 + .12 * brush, satin_c)
satin_rgb = np.stack([satin_c] * 3, -1) * np.array([1, 1, 1.04])
rgb = np.where((mat == 0)[..., None], chrome_rgb, np.where((mat == 1)[..., None], satin_rgb, rub_rgb))
# red accent on the gimbal top, like Nothing's dot
red = (length(p[..., :2] - PIVOT) < .025) & (p[..., 2] > .155)
rgb = np.where(red[..., None], np.array([.85, .12, .1]) * (.5 + .7 * ndl[..., None]), rgb)
rgb = np.clip(rgb ** (1 / 2.2), 0, 1)       # display gamma

# antialias by supersampled alpha (cheap: blur the hit mask slightly)
alpha = Image.fromarray((hit * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(.5))
arm = Image.fromarray((rgb * 255).astype(np.uint8)).convert('RGBA'); arm.putalpha(alpha)

# soft shadow: the silhouette, pushed away from the light, blurred, by height
sil = Image.fromarray((hit * 255).astype(np.uint8))
shadow = Image.new('L', (W, H), 0); shadow.paste(sil, (int(.10 * S), int(.13 * S)))
shadow = shadow.filter(ImageFilter.GaussianBlur(9)).point(lambda v: int(v * .55))
out = Image.new('RGBA', (W, H), (0, 0, 0, 0))
out.paste((0, 0, 0, 255), (0, 0), shadow)
out.putalpha(shadow)
out.alpha_composite(arm)
out.save('arm.png')
pivot_px = ((PIVOT[0] - X0) * S, (PIVOT[1] - Y0) * S)
print('pivot px', pivot_px, 'size', out.size)
