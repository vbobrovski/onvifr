#!/usr/bin/env python3
"""Генерация иконки приложения Onvifr.

Знак: «O» — первая буква имени и одновременно кольцо объектива.
Одна форма, два смысла, поэтому значок читается и как буква, и как камера.

Рисуем в 4× разрешении и уменьшаем с LANCZOS: у мелких размеров (16, 32 px)
края кольца иначе получаются рваными.

Запуск: python3 scripts/make-icon.py
Результат: Resources/AppIcon.icns
"""
import os
import shutil
import subprocess

from PIL import Image, ImageDraw

S = 4096                 # рабочий холст
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RES = os.path.join(ROOT, "Resources")

BG_TOP = (38, 44, 58)        # графит, чуть синеватый
BG_BOTTOM = (10, 13, 18)
RING = (233, 228, 217)       # тёплый белый, не чистый — меньше блика
APERTURE = (10, 13, 18)      # зрачок объектива: темнее фона
PUPIL = (232, 146, 61)       # янтарный, как индикатор записи
GLINT = (255, 220, 180)      # блик на линзе


def gradient(size, top, bottom):
    """Вертикальный градиент один к одному по размеру."""
    img = Image.new("RGB", (1, size))
    draw = ImageDraw.Draw(img)
    for y in range(size):
        t = y / max(1, size - 1)
        draw.point(
            (0, y),
            fill=tuple(round(top[i] + (bottom[i] - top[i]) * t) for i in range(3)),
        )
    return img.resize((size, size), Image.BILINEAR)


def main():
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # Скруглённый квадрат в стиле macOS: поле по краям и радиус ~22.5 %.
    side = int(S * 0.82)
    inset = (S - side) // 2
    radius = int(side * 0.225)

    body_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(body_mask).rounded_rectangle(
        (inset, inset, inset + side, inset + side), radius=radius, fill=255
    )

    body = gradient(side, BG_TOP, BG_BOTTOM).convert("RGBA")
    canvas.paste(body, (inset, inset), body_mask.crop((inset, inset, inset + side, inset + side)))

    draw = ImageDraw.Draw(canvas)
    cx = cy = S // 2

    ring_r = int(side * 0.245)          # радиус «O»
    ring_w = int(side * 0.072)          # толщина штриха буквы

    # 1. Само «O» — кольцо.
    draw.ellipse(
        (cx - ring_r, cy - ring_r, cx + ring_r, cy + ring_r),
        outline=RING,
        width=ring_w,
    )

    # 2. Внутри кольца — тёмный зрачок: буква становится объективом.
    inner_r = ring_r - int(ring_w * 0.62)
    draw.ellipse(
        (cx - inner_r, cy - inner_r, cx + inner_r, cy + inner_r),
        fill=APERTURE,
    )

    # 3. Янтарная линза — единственное цветное пятно, читается на 16 px.
    pupil_r = int(inner_r * 0.52)
    draw.ellipse(
        (cx - pupil_r, cy - pupil_r, cx + pupil_r, cy + pupil_r),
        fill=PUPIL,
    )

    # 4. Блик: сдвинут влево-вверх, как свет в комнате. Без него линза — плоский круг.
    glint_r = int(pupil_r * 0.34)
    gx = cx - int(pupil_r * 0.42)
    gy = cy - int(pupil_r * 0.42)
    draw.ellipse(
        (gx - glint_r, gy - glint_r, gx + glint_r, gy + glint_r),
        fill=GLINT,
    )

    # Обрезаем по контуру скруглённого квадрата.
    canvas.putalpha(Image.composite(canvas.getchannel("A"), Image.new("L", (S, S), 0), body_mask))

    # — Сборка iconset —
    iconset = os.path.join(ROOT, "build", "AppIcon.iconset")
    shutil.rmtree(iconset, ignore_errors=True)
    os.makedirs(iconset)

    for size in (16, 32, 128, 256, 512):
        canvas.resize((size, size), Image.LANCZOS).save(
            os.path.join(iconset, f"icon_{size}x{size}.png")
        )
        canvas.resize((size * 2, size * 2), Image.LANCZOS).save(
            os.path.join(iconset, f"icon_{size}x{size}@2x.png")
        )

    icns = os.path.join(RES, "AppIcon.icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    print(f"Готово: {icns}")


if __name__ == "__main__":
    main()
