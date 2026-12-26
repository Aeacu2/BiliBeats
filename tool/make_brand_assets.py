"""Regenerates the launcher icons and transparent logo from the Soft Neon art.

Usage: python3 tool/make_brand_assets.py   (from the repo root)
"""
from PIL import Image, ImageDraw
import numpy as np

SRC = 'tool/brand/app_icon_source.png'
MARK_CROP = (147, 113, 1107, 1073)  # Square crop around the glyph and glow.


def cutout(size):
    with Image.open(SRC) as im:
        img = im.convert('RGB').crop(MARK_CROP)
    img = img.resize((size, size), Image.LANCZOS)

    pixels = np.asarray(img).astype(np.float32)
    red, green, blue = pixels[..., 0], pixels[..., 1], pixels[..., 2]

    # Key away the near-black backdrop while retaining the pink edge glow.
    chroma = red - np.maximum(green, blue)
    alpha = np.clip((chroma - 12) / 98.0, 0, 1) ** 0.85
    # Bright highlights on the glyph can have less chroma than the pink fill.
    core = np.clip((pixels.max(axis=2) - 200) / 45.0, 0, 1) * (red > green)
    alpha = np.maximum(alpha, core)

    # Fade the glow at the crop edges and store straight alpha for compositing.
    center = (size - 1) / 2
    yy, xx = np.mgrid[0:size, 0:size]
    edge = np.maximum(np.abs(xx - center), np.abs(yy - center)) / center
    alpha *= np.clip((1 - edge) / 0.15, 0, 1)
    rgb = np.clip(pixels / np.maximum(alpha[..., None], 0.15), 0, 255)
    return Image.fromarray(np.dstack([rgb, alpha * 255]).astype(np.uint8))


def icon(size):
    """Resize the full-bleed launcher art to the platform's icon size."""
    with Image.open(SRC) as im:
        return im.convert('RGB').resize((size, size), Image.LANCZOS)


def main():
    """Regenerates every brand asset from the one source artwork."""
    import glob

    cutout(512).save('assets/logo.png')          # in-app header mark
    print('assets/logo.png')

    def write(path, mode):
        with Image.open(path) as existing:
            size = existing.size[0]
        im = icon(size)
        # iOS rejects alpha in app icons and renders it black on device.
        im.convert(mode).save(path)

    targets = [(p, 'RGB') for p in glob.glob(
                   'ios/Runner/Assets.xcassets/AppIcon.appiconset/*.png')]
    targets += [(p, 'RGBA') for p in glob.glob(
                   'macos/Runner/Assets.xcassets/AppIcon.appiconset/*.png')]
    targets += [(p, 'RGBA') for p in glob.glob(
                   'android/app/src/main/res/mipmap-*/ic_launcher.png')]
    targets += [('web/icons/Icon-192.png', 'RGB'),
                ('web/icons/Icon-512.png', 'RGB'),
                ('web/icons/Icon-maskable-192.png', 'RGBA'),
                ('web/icons/Icon-maskable-512.png', 'RGBA'),
                ('web/favicon.png', 'RGBA')]
    for path, mode in targets:
        write(path, mode)

    # Android's round variant is masked to a circle by us, not by the launcher.
    rounds = glob.glob('android/app/src/main/res/mipmap-*/ic_launcher_round.png')
    for path in rounds:
        with Image.open(path) as existing:
            size = existing.size[0]
        im = icon(size).convert('RGBA')
        mask = Image.new('L', (size * 4, size * 4), 0)
        ImageDraw.Draw(mask).ellipse([0, 0, size * 4 - 1, size * 4 - 1], fill=255)
        out = Image.new('RGBA', (size, size), (0, 0, 0, 0))
        out.paste(im, (0, 0), mask.resize((size, size), Image.LANCZOS))
        out.save(path)

    print('regenerated', len(targets) + len(rounds), 'icons')


if __name__ == '__main__':
    main()
