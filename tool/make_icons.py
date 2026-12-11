"""生成应用图标：深色底 + 白色文档 + 折角。

一次性脚本，产出：
  - tool/app_icon_1024.png                 母版（预览用）
  - android/.../mipmap-*/ic_launcher.png   传统图标（Android 7 及以下兜底）
  - android/.../drawable-*/ic_launcher_foreground.png  自适应图标前景
  - ios/.../AppIcon.appiconset/            iOS 全套（按 Contents.json 的尺寸）

绘制用 4 倍超采样再缩小，边缘抗锯齿交给 PIL 的 LANCZOS。
前景图形占 1024 画布约 41% 宽 / 48% 高，正好落在自适应图标 66dp 安全区内。
"""

import json
import os
import re

from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

BG = (22, 35, 59)
PAPER = (246, 248, 251)
FOLD = (206, 216, 232)
LINE = (188, 199, 218)
ACCENT = (90, 158, 214)

S = 4  # 超采样倍数


def paint_document(d: ImageDraw.ImageDraw, scale: int) -> None:
    """在 1024 基准坐标系里画前景，`scale` 是实际像素与基准的比例。"""

    def px(v: float) -> float:
        return v / 1024 * scale

    left, top, right, bottom = px(300), px(264), px(724), px(760)
    d.rounded_rectangle([left, top, right, bottom], radius=px(30), fill=PAPER)

    # 右上折角：把角切掉，再用略深的纸色画折痕
    fold = px(114)
    d.polygon([(right - fold, top), (right, top), (right, top + fold)], fill=BG)
    d.polygon(
        [(right - fold, top), (right - fold, top + fold), (right, top + fold)],
        fill=FOLD,
    )

    # 标题条 + 三行正文，整组在纸张内垂直居中
    x0, x1 = left + px(60), right - px(60)
    d.rounded_rectangle([x0, px(368), x1, px(398)], radius=px(15), fill=ACCENT)
    for y, end in ((px(460), x1), (px(522), x1), (px(584), x1 - px(76))):
        d.rounded_rectangle([x0, y, end, y + px(24)], radius=px(12), fill=LINE)


def draw_icon(size: int) -> Image.Image:
    """传统图标：满幅背景 + 前景（不含透明，iOS 与旧版 Android 都能用）。"""
    n = size * S
    img = Image.new("RGB", (n, n), BG)
    paint_document(ImageDraw.Draw(img), n)
    return img.resize((size, size), Image.LANCZOS)


def draw_foreground(size: int) -> Image.Image:
    """自适应图标前景：透明底，只画文档；108dp 画布内图形自动居中留白。"""
    n = 1024 * S
    layer = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    paint_document(ImageDraw.Draw(layer), n)
    return layer.resize((size, size), Image.LANCZOS)


def draw_round(size: int) -> Image.Image:
    """圆形图标：给声明了 roundIcon 的 launcher 用，避免被二次裁剪。"""
    n = size * S
    img = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.ellipse([0, 0, n, n], fill=BG)
    paint_document(d, n)
    return img.resize((size, size), Image.LANCZOS)


def draw_ios(size: int) -> Image.Image:
    """iOS 图标不需要安全区留白（系统自己加圆角），把前景放大 1.25 倍。"""
    big = draw_icon(1024)
    inset = int(1024 * 0.11)
    return big.crop((inset, inset, 1024 - inset, 1024 - inset)).resize(
        (size, size), Image.LANCZOS
    )


def main() -> None:
    draw_icon(1024).save(os.path.join(ROOT, "tool", "app_icon_1024.png"))

    res = os.path.join(ROOT, "android", "app", "src", "main", "res")
    # 传统图标：48dp 基准
    for density, size in (
        ("mdpi", 48),
        ("hdpi", 72),
        ("xhdpi", 96),
        ("xxhdpi", 144),
        ("xxxhdpi", 192),
    ):
        draw_icon(size).save(os.path.join(res, f"mipmap-{density}", "ic_launcher.png"))
        draw_round(size).save(
            os.path.join(res, f"mipmap-{density}", "ic_launcher_round.png")
        )
        print("mipmap", density, size)

    # 自适应图标前景：108dp 基准
    for density, size in (
        ("mdpi", 108),
        ("hdpi", 162),
        ("xhdpi", 216),
        ("xxhdpi", 324),
        ("xxxhdpi", 432),
    ):
        os.makedirs(os.path.join(res, f"drawable-{density}"), exist_ok=True)
        draw_foreground(size).save(
            os.path.join(res, f"drawable-{density}", "ic_launcher_foreground.png")
        )
        print("foreground", density, size)

    ios_dir = os.path.join(
        ROOT, "ios", "Runner", "Assets.xcassets", "AppIcon.appiconset"
    )
    manifest = os.path.join(ios_dir, "Contents.json")
    if os.path.exists(manifest):
        with open(manifest, encoding="utf-8") as f:
            data = json.load(f)
        done = set()
        for entry in data.get("images", []):
            name = entry.get("filename")
            if not name or name in done:
                continue
            m = re.match(r"Icon-App-(\d+)x(\d+)@(\d+)x\.png", name)
            if not m:
                continue
            base, scale = int(m.group(1)), int(m.group(3))
            draw_ios(base * scale).save(os.path.join(ios_dir, name))
            done.add(name)
        print("ios", len(done))


if __name__ == "__main__":
    main()
