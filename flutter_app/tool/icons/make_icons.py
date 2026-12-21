"""Launcher icons: the torn-ink star with an eye, 4 styles × 5 accents (+ a monochrome layer).

Writes into the Android project:
  res/drawable-nodpi/ic_star_fg_<style>_<accent>.png   foreground (star, safe-zone sized), 432 px
  res/drawable-nodpi/ic_star_bg_<style>_<accent>.png   background (colour + paper grain), 216 px
  res/drawable-nodpi/ic_star_mono.png                  monochrome (themed icons, Android 13+)
  res/mipmap-anydpi-v26/ic_star_<style>_<accent>.xml   adaptive icon
  res/mipmap-xxxhdpi/ic_star_<style>_<accent>.png      legacy icon (pre-8.0 launchers), 192 px
  assets/icons/<style>_<accent>.png                    preview for the settings, 144 px
Run: python tool/icons/make_icons.py  (needs playwright + Pillow)
"""
import colorsys, math, pathlib, random
from playwright.sync_api import sync_playwright

ROOT = pathlib.Path(__file__).resolve().parents[2]
RES = ROOT / 'android/app/src/main/res'
ASSETS = ROOT / 'assets/icons'

ACCENTS = {
    'mono': '#141416',
    'violet': '#8B6CFF',
    'blue': '#4F8DFF',
    'green': '#3FBF7F',
    'pink': '#FF5C9A',
    'orange': '#FF8A3D',
}
STYLES = 'abcd'

def hsl(h, s, l):
    r, g, b = colorsys.hls_to_rgb(h, l, s)
    return '#%02x%02x%02x' % (round(r * 255), round(g * 255), round(b * 255))

def palette(style, accent, name=''):
    if name == 'mono':
        return {  # (background, ink, eye)
            'a': ('#F4F3EE', '#0A0A0B', '#F4F3EE'),  # black ink on Flow Paper
            'b': ('#0A0A0B', '#FFFFFF', '#0A0A0B'),  # white ink on Flow Matrix black (default)
            'c': ('#232327', '#F5F5F7', '#0A0A0B'),  # white ink on matte graphite
            'd': ('#FFFFFF', '#09090B', '#FFFFFF'),  # high-contrast black on pure white
        }[style]
    r, g, b = (int(accent[i:i + 2], 16) / 255 for i in (1, 3, 5))
    h, _, _ = colorsys.rgb_to_hls(r, g, b)
    return {  # (background, ink, eye)
        'a': (hsl(h, .7, .93), hsl(h, .7, .13), hsl(h, .7, .93)),   # ink on pale paper
        'b': (hsl(h, .55, .15), hsl(h, 1, .87), hsl(h, .55, .15)),  # light ink on deep tone
        'c': (accent, hsl(h, .6, .07), hsl(h, 1, .94)),             # dark ink on the accent
        'd': (hsl(h, 1, .82), hsl(h, .7, .14), hsl(h, 1, .98)),     # duotone
    }[style]

def star(cx, cy, n, r_in, r_out, seed, jitter=.4):
    rnd = random.Random(seed)
    pts = []
    for i in range(n * 2):
        a = math.pi * i / n + rnd.uniform(-.12, .12)
        r = (r_out * rnd.uniform(1 - jitter, 1 + jitter * .4)) if i % 2 == 0 else r_in * rnd.uniform(.85, 1.1)
        pts.append(f"{cx + r * math.cos(a):.1f},{cy + r * math.sin(a):.1f}")
    return "M" + " L".join(pts) + " Z"

ROUGH = '<filter id="r" x="-15%" y="-15%" width="130%" height="130%"><feTurbulence type="fractalNoise" baseFrequency=".75" numOctaves="3" seed="11" result="n"/><feDisplacementMap in="SourceGraphic" in2="n" scale="3.4"/></filter>'
GRAIN = '<filter id="g"><feTurbulence type="fractalNoise" baseFrequency="1.9" numOctaves="2" seed="4"/><feColorMatrix values="0 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 0 .16 0"/><feComposite operator="in" in2="SourceGraphic"/></filter>'
STAR = star(52, 56, 12, 17, 44, 4)

def mark(ink, eye, scale):
    # The drawing, scaled about the centre (adaptive icons show only the middle 72 of 108).
    return f'''<g transform="translate(54 54) scale({scale}) translate(-54 -54)">
  <g filter="url(#r)" fill="{ink}"><path d="{STAR}"/><circle cx="52" cy="56" r="17"/></g>
  <path d="M38 58 Q52 40 66 56 Q52 50 38 58 Z" fill="{eye}" filter="url(#r)"/>
  <circle cx="54" cy="53" r="3" fill="{ink}"/></g>'''

def page(svg, px):
    return f'<html><body style="margin:0;background:transparent"><svg width="{px}" height="{px}" viewBox="0 0 108 108" xmlns="http://www.w3.org/2000/svg"><defs>{ROUGH}{GRAIN}</defs>{svg}</svg></body></html>'

def main():
    (RES / 'drawable-nodpi').mkdir(parents=True, exist_ok=True)
    (RES / 'mipmap-anydpi-v26').mkdir(parents=True, exist_ok=True)
    (RES / 'mipmap-xxxhdpi').mkdir(parents=True, exist_ok=True)
    ASSETS.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as p:
        b = p.chromium.launch()
        pg = b.new_page()
        def shot(svg, px, out):
            pg.set_viewport_size({'width': px, 'height': px})
            pg.set_content(page(svg, px))
            pg.screenshot(path=str(out), omit_background=True, clip={'x': 0, 'y': 0, 'width': px, 'height': px})
        for st in STYLES:
            for name, acc in ACCENTS.items():
                bg, ink, eye = palette(st, acc, name)
                k = f'{st}_{name}'
                grain_fill = '#fff' if name == 'mono' and st in ('b', 'c') else '#000'
                grain_op = '.06' if grain_fill == '#fff' else '.16'
                paper = f'<rect width="108" height="108" fill="{bg}"/><rect width="108" height="108" fill="{grain_fill}" opacity="{grain_op}" filter="url(#g)"/>'
                shot(mark(ink, eye, .62), 432, RES / f'drawable-nodpi/ic_star_fg_{k}.png')
                shot(paper, 216, RES / f'drawable-nodpi/ic_star_bg_{k}.png')
                full = f'<clipPath id="c"><rect width="108" height="108" rx="26"/></clipPath><g clip-path="url(#c)">{paper}{mark(ink, eye, .86)}</g>'
                shot(full, 192, RES / f'mipmap-xxxhdpi/ic_star_{k}.png')
                shot(full, 144, ASSETS / f'{k}.png')
                (RES / f'mipmap-anydpi-v26/ic_star_{k}.xml').write_text(
                    '<?xml version="1.0" encoding="utf-8"?>\n<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
                    f'    <background android:drawable="@drawable/ic_star_bg_{k}"/>\n'
                    f'    <foreground android:drawable="@drawable/ic_star_fg_{k}"/>\n'
                    '    <monochrome android:drawable="@drawable/ic_star_mono"/>\n</adaptive-icon>\n', encoding='utf-8')
        # Monochrome: the star in white with the eye cut out (the system tints it).
        mono = f'''<mask id="m"><rect width="108" height="108" fill="#fff"/><g transform="translate(54 54) scale(.62) translate(-54 -54)">
          <path d="M38 58 Q52 40 66 56 Q52 50 38 58 Z" fill="#000" filter="url(#r)"/></g></mask>
          <g mask="url(#m)">{mark('#ffffff', '#ffffff', .62)}</g>'''
        shot(mono, 432, RES / 'drawable-nodpi/ic_star_mono.png')
        b.close()
    print('ok', len(STYLES) * len(ACCENTS), 'icons')

if __name__ == '__main__':
    main()
