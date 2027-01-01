#!/usr/bin/env python3
"""Compose docs/yap-ui.png, the README's screenshot, from `--uishot` renders.

    cd app && "$(swift build --show-bin-path)/Yap" --uishot /tmp/yap-ui --2x
    python3 scripts/make_readme_art.py /tmp/yap-ui

The Settings window (Voices, Pocket), the menu popover (Ears) and the dictation
window, side by side on the marker yellow from Views/Theme.swift. Needs Pillow.
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

MARKER = (0xFF, 0xD9, 0x2E, 255)  # Brand.marker
W, H = 2240, 1200
SIDEBAR = (0, 0, 284, 1130)       # of a 2x Settings render, above the version


def window(path):
    """A 2x Settings render as it looks on screen: its title bar back on, and the
    sidebar's icons light again (off screen, macOS draws them black)."""
    im = Image.open(path).convert("RGB")
    side = im.crop(SIDEBAR).convert("L")
    bg = side.getpixel((6, 6))
    px = im.load()
    for i, v in enumerate(side.getdata()):
        if v < bg - 3:
            lum = min(200, bg + int((bg - v) * 2.4))
            px[i % side.width, i // side.width] = (lum, lum, lum)
    out = Image.new("RGB", (im.width, im.height + 56), px[6, 6])
    out.paste(im, (0, 56))
    d = ImageDraw.Draw(out)
    d.rectangle([289, 0, im.width, 56], fill=px[im.width - 40, 6])
    d.line([288, 0, 288, 56], fill=(0, 0, 0), width=2)
    for x, c in ((40, "#ff5f57"), (80, "#febc2e"), (120, "#28c840")):
        d.ellipse([x - 12, 28 - 12, x + 12, 28 + 12], fill=c)
    return out


def scaled(im, width):
    return im.resize((width, round(im.height * width / im.width)), Image.LANCZOS)


def place(bg, img, xy, radius, blur=34):
    k = 4   # draw the corners big and shrink them, so they are smooth
    mask = Image.new("L", (img.width * k, img.height * k), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, img.width * k - 1, img.height * k - 1], radius * k, fill=255)
    shadow = Image.new("RGBA", (img.width + blur * 4, img.height + blur * 4), (20, 21, 24, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        [blur * 2, blur * 2 + blur // 2, blur * 2 + img.width, blur * 2 + blur // 2 + img.height],
        radius, fill=(20, 21, 24, 90))
    bg.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(blur)), (xy[0] - blur * 2, xy[1] - blur * 2))
    im = img.convert("RGBA")
    im.putalpha(mask.resize(img.size, Image.LANCZOS))
    bg.alpha_composite(im, xy)


def main(shots: Path):
    bg = Image.new("RGBA", (W, H), MARKER)
    settings = scaled(window(shots / "settings-voice-pocket-dark.png"), 1370)
    menu = scaled(Image.open(shots / "menu-ears-dark.png"), 620)
    hud = scaled(Image.open(shots / "hud-dark.png").crop((40, 40, 960, 211)), 620)
    gap = 48
    x = 80 + settings.width + 90
    y = (H - menu.height - gap - hud.height) // 2
    place(bg, settings, (80, (H - settings.height) // 2), 22)
    place(bg, menu, (x, y), 26)
    place(bg, hud, (x, y + menu.height + gap), 22)
    out = Path(__file__).resolve().parent.parent / "docs" / "yap-ui.png"
    corners = Image.new("L", (W * 2, H * 2), 0)
    ImageDraw.Draw(corners).rounded_rectangle([0, 0, W * 2 - 1, H * 2 - 1], 72, fill=255)
    bg.putalpha(corners.resize((W, H), Image.LANCZOS))
    bg.save(out, optimize=True)
    print(f"wrote {out}")


if __name__ == "__main__":
    main(Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/yap-ui"))
