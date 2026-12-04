#!/usr/bin/env python3
"""Desk Gateway: draw the app's own icons (replacing RustDesk's) from a few shapes.

    python3 desk/branding/make_icons.py        # needs Pillow (pip install pillow)

Writes:
  flutter/macos/Runner/AppIcon.icns   the macOS app icon (16-1024 px)
  flutter/assets/icon.svg             the small icon inside the app (title bar, server page)
  res/mac-tray-dark-x2.png            the menu-bar icon (a template: only its shape counts)
  res/mac-tray-light-x2.png           the same, white
  res/icon.ico                        Windows: the Rust binary and the self-extracting installer
  flutter/windows/runner/resources/app_icon.ico   Windows: the app window and taskbar
  res/tray-icon.ico                   Windows: the notification-area icon
  desk/branding/icon-1024.png         a preview

Change the colours or shapes below and run it again; nothing else needs editing.
"""
import os
import sys

from PIL import Image, ImageDraw

PAPER = (237, 234, 227, 255)  # warm off-white
INK = (22, 21, 20, 255)  # near-black
ACCENT = (255, 90, 31, 255)  # the one orange
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

# One drawing, in a 1024 grid (macOS icon: an 824 rounded square with 100 margin).
BODY = (100, 92, 916, 908)
BODY_R = 180
SHADOW = 22  # hard offset shadow, down-right
BORDER = 26
SCREEN = (248, 280, 776, 632)
SCREEN_R = 40
NECK = (474, 632, 550, 706)
BASE = (356, 706, 668, 744)
CURSOR = (318, 520, 394, 572)  # an orange block where the text cursor would be
LINE = (318, 360, 596, 392)  # one line of "text" on the screen


def draw_icon(px):
    s = 4  # draw 4x, then shrink: smooth edges
    k = px * s / 1024

    def box(b):
        return [round(v * k) for v in b]

    im = Image.new("RGBA", (px * s, px * s), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    sh = round(SHADOW * k)
    b = box(BODY)
    d.rounded_rectangle([b[0] + sh, b[1] + sh, b[2] + sh, b[3] + sh], radius=round(BODY_R * k), fill=INK)
    d.rounded_rectangle(b, radius=round(BODY_R * k), fill=PAPER, outline=INK, width=max(1, round(BORDER * k)))
    d.rounded_rectangle(box(SCREEN), radius=round(SCREEN_R * k), fill=INK)
    d.rounded_rectangle(box(LINE), radius=round(16 * k), fill=PAPER)
    d.rectangle(box(CURSOR), fill=ACCENT)
    d.rectangle(box(NECK), fill=INK)
    d.rounded_rectangle(box(BASE), radius=round(18 * k), fill=INK)
    return im.resize((px, px), Image.LANCZOS)


def draw_tray(px, color):
    """Menu-bar template: the monitor outline, cursor block cut out."""
    s = 8
    W = px * s
    im = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    u = W / 60
    d.rounded_rectangle([5 * u, 9 * u, 55 * u, 41 * u], radius=6 * u, outline=color, width=round(5 * u))
    d.rectangle([13 * u, 29 * u, 21 * u, 34 * u], fill=color)
    d.rectangle([26 * u, 41 * u, 34 * u, 48 * u], fill=color)
    d.rounded_rectangle([17 * u, 47 * u, 43 * u, 52 * u], radius=2 * u, fill=color)
    return im.resize((px, px), Image.LANCZOS)


SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
<rect x="{bx2}" y="{by2}" width="{bw}" height="{bh}" rx="{br}" fill="{ink}"/>
<rect x="{bx}" y="{by}" width="{bw}" height="{bh}" rx="{br}" fill="{paper}" stroke="{ink}" stroke-width="{bo}"/>
<rect x="{sx}" y="{sy}" width="{sw}" height="{sh}" rx="{sr}" fill="{ink}"/>
<rect x="{lx}" y="{ly}" width="{lw}" height="{lh}" rx="16" fill="{paper}"/>
<rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" fill="{accent}"/>
<rect x="{nx}" y="{ny}" width="{nw}" height="{nh}" fill="{ink}"/>
<rect x="{ax}" y="{ay}" width="{aw}" height="{ah}" rx="18" fill="{ink}"/>
</svg>
"""


def hexc(c):
    return "#%02x%02x%02x" % c[:3]


def main():
    out = lambda *p: os.path.join(ROOT, *p)
    big = draw_icon(1024)
    big.save(out("desk", "branding", "icon-1024.png"))
    big.save(out("flutter", "macos", "Runner", "AppIcon.icns"),
             sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
    draw_tray(60, INK).save(out("res", "mac-tray-dark-x2.png"))
    draw_tray(48, (255, 255, 255, 255)).save(out("res", "mac-tray-light-x2.png"))
    ico = [(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)]
    big.save(out("res", "icon.ico"), sizes=ico)
    big.save(out("flutter", "windows", "runner", "resources", "app_icon.ico"), sizes=ico)
    draw_icon(256).save(out("res", "tray-icon.ico"), sizes=[(16, 16), (20, 20), (24, 24), (32, 32), (48, 48), (64, 64)])
    w = lambda b: b[2] - b[0]
    h = lambda b: b[3] - b[1]
    svg = SVG.format(
        bx=BODY[0], by=BODY[1], bx2=BODY[0] + SHADOW, by2=BODY[1] + SHADOW, bw=w(BODY), bh=h(BODY), br=BODY_R, bo=BORDER,
        sx=SCREEN[0], sy=SCREEN[1], sw=w(SCREEN), sh=h(SCREEN), sr=SCREEN_R,
        lx=LINE[0], ly=LINE[1], lw=w(LINE), lh=h(LINE),
        cx=CURSOR[0], cy=CURSOR[1], cw=w(CURSOR), ch=h(CURSOR),
        nx=NECK[0], ny=NECK[1], nw=w(NECK), nh=h(NECK),
        ax=BASE[0], ay=BASE[1], aw=w(BASE), ah=h(BASE),
        ink=hexc(INK), paper=hexc(PAPER), accent=hexc(ACCENT))
    open(out("flutter", "assets", "icon.svg"), "w").write(svg)
    print("icons written")


if __name__ == "__main__":
    sys.exit(main())
