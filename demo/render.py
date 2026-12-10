"""Render asciinema casts to an MP4: replay them through a terminal emulator (pyte),
draw each screen with Pillow in a window frame, and encode with ffmpeg.

  render.py OUT.mp4 SPEC.json

SPEC: {"window": "...", "cards": {...}, "segments": [{"card": [title, subtitle]} | {"cast": path}]}
Idle gaps are capped, and each walkthrough step header gets a hold so its output can be read.
"""
import json
import re
import subprocess
import sys

import pyte
from PIL import Image, ImageDraw, ImageFont

FPS = 10
IDLE_MAX = 1.0       # longest pause kept from the recording, seconds
STEP_HOLD = 8.0      # pause before a new step header, seconds
END_HOLD = 5.0       # pause after a cast ends
CARD_SECONDS = 4.0

FONT_SIZE = 16
LINE_H = 21
PAD = 18
BAR_H = 34

BG = (13, 17, 23)
BAR = (33, 38, 45)
FG = (201, 209, 217)
PALETTE = {
    "black": (72, 79, 88), "red": (255, 123, 114), "green": (63, 185, 80), "brown": (210, 153, 34),
    "yellow": (210, 153, 34), "blue": (88, 166, 255), "magenta": (188, 140, 255), "cyan": (57, 197, 207),
    "white": (177, 186, 196),
    "brightblack": (110, 118, 129), "brightred": (255, 161, 152), "brightgreen": (86, 211, 100),
    "brightbrown": (227, 179, 65), "brightyellow": (227, 179, 65), "brightblue": (121, 192, 255),
    "brightmagenta": (210, 168, 255), "brightcyan": (86, 212, 221), "brightwhite": (240, 246, 252),
}

MENLO = "/System/Library/Fonts/Menlo.ttc"
FALLBACKS = ["/System/Library/Fonts/Apple Symbols.ttf", "/Library/Fonts/Arial Unicode.ttf"]
fonts = {
    False: ImageFont.truetype(MENLO, FONT_SIZE, index=0),
    True: ImageFont.truetype(MENLO, FONT_SIZE, index=1),  # bold
}
fallback_fonts = [ImageFont.truetype(f, FONT_SIZE) for f in FALLBACKS]
CELL_W = fonts[False].getlength("M")
glyph_font = {}


def glyph(f, ch):
    im = Image.new("L", (48, 48))
    ImageDraw.Draw(im).text((4, 4), ch, font=f, fill=255)
    return im.tobytes()


NOTDEF = {id(f): glyph(f, "\U0010fffd") for f in [fonts[False], *fallback_fonts]}


def font_for(ch, bold):
    if ch.isascii():
        return fonts[bold]
    if ch not in glyph_font:
        glyph_font[ch] = None
        for f in [fonts[False], *fallback_fonts]:
            if glyph(f, ch) != NOTDEF[id(f)]:
                glyph_font[ch] = f
                break
    f = glyph_font[ch]
    if f is fonts[False]:
        return fonts[bold]
    return f or fonts[bold]


def color(name, bold, default):
    if name == "default":
        return PALETTE["brightwhite"] if bold and default is FG else default
    if re.fullmatch(r"[0-9a-fA-F]{6}", name):
        return tuple(int(name[i:i + 2], 16) for i in (0, 2, 4))
    if bold and not name.startswith("bright") and "bright" + name in PALETTE:
        return PALETTE["bright" + name]
    return PALETTE.get(name, default)


# Characters no installed font has, drawn as a look-alike.
SUBSTITUTE = {"⏱": "◷"}

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
STEP = re.compile(r"(^|\n)\s?\d+\.\d+  \S|━━")


def retime(events):
    """Cap idle gaps; hold before each step header."""
    out, t, prev = [], 0.0, 0.0
    for when, data in events:
        gap = min(when - prev, IDLE_MAX)
        if STEP.search(ANSI.sub("", data)):
            gap = max(gap, STEP_HOLD)
        t += gap
        prev = when
        out.append((t, data))
    return out, t + END_HOLD


class Canvas:
    def __init__(self, cols, rows, window):
        self.cols, self.rows, self.window = cols, rows, window
        w = int(PAD * 2 + cols * CELL_W)
        h = PAD * 2 + rows * LINE_H + BAR_H
        self.w, self.h = w + w % 2, h + h % 2

    def frame(self):
        img = Image.new("RGB", (self.w, self.h), BG)
        d = ImageDraw.Draw(img)
        d.rectangle([0, 0, self.w, BAR_H], fill=BAR)
        for i, c in enumerate([(255, 95, 86), (255, 189, 46), (39, 201, 63)]):
            d.ellipse([14 + i * 20, 11, 26 + i * 20, 23], fill=c)
        tw = fonts[False].getlength(self.window)
        d.text(((self.w - tw) / 2, 8), self.window, font=fonts[False], fill=(139, 148, 158))
        return img, d

    def screen(self, screen):
        img, d = self.frame()
        for y in range(self.rows):
            line = screen.buffer[y]
            top = BAR_H + PAD + y * LINE_H
            for x in range(self.cols):
                ch = line[x]
                fg = color(ch.fg, ch.bold, FG)
                bg = color(ch.bg, False, BG)
                if ch.reverse:
                    fg, bg = bg, fg
                left = PAD + x * CELL_W
                if bg != BG:
                    d.rectangle([left, top, left + CELL_W, top + LINE_H], fill=bg)
                text = SUBSTITUTE.get(ch.data, ch.data)
                if text.strip():
                    d.text((left, top + 2), text, font=font_for(text, ch.bold), fill=fg)
        return img

    def image(self, path):
        img, d = self.frame()
        pic = Image.open(path).convert("RGB")
        box_w, box_h = self.w - 2 * PAD, self.h - BAR_H - 2 * PAD
        scale = min(box_w / pic.width, box_h / pic.height)
        pic = pic.resize((int(pic.width * scale), int(pic.height * scale)), Image.LANCZOS)
        left, top = (self.w - pic.width) // 2, BAR_H + (self.h - BAR_H - pic.height) // 2
        d.rounded_rectangle([left - 8, top - 8, left + pic.width + 8, top + pic.height + 8], 8, fill=(255, 255, 255))
        img.paste(pic, (left, top))
        return img

    def card(self, title, subtitle):
        img, d = self.frame()
        big = ImageFont.truetype(MENLO, 30, index=1)
        lines = [(title, big, PALETTE["brightwhite"])] + [(s, fonts[False], (139, 148, 158)) for s in subtitle.split("\n")]
        total = sum(44 if f is big else 26 for _, f, _ in lines)
        y = (self.h - total) / 2
        for text, f, c in lines:
            w = f.getlength(text)
            d.text(((self.w - w) / 2, y), text, font=f, fill=c)
            y += 44 if f is big else 26
        return img


def main(out, spec_path):
    spec = json.load(open(spec_path))
    casts = [s for s in spec["segments"] if "cast" in s]
    header = json.loads(open(casts[0]["cast"]).readline())
    canvas = Canvas(header["width"], header["height"], spec["window"])
    ff = subprocess.Popen(
        ["ffmpeg", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
         "-s", f"{canvas.w}x{canvas.h}", "-r", str(FPS), "-i", "-",
         "-c:v", "libx264", "-preset", "slow", "-crf", "20", "-pix_fmt", "yuv420p",
         "-movflags", "+faststart", out],
        stdin=subprocess.PIPE)
    seconds = 0.0
    for seg in spec["segments"]:
        if "card" in seg or "image" in seg:
            raw = (canvas.card(*seg["card"]) if "card" in seg else canvas.image(seg["image"])).tobytes()
            for _ in range(int(seg.get("seconds", CARD_SECONDS) * FPS)):
                ff.stdin.write(raw)
            seconds += seg.get("seconds", CARD_SECONDS)
            continue
        lines = open(seg["cast"]).read().splitlines()
        events = [(e[0], e[2]) for e in map(json.loads, lines[1:]) if e[1] == "o"]
        events, length = retime(events)
        length += seg.get("end_hold", END_HOLD) - END_HOLD
        screen = pyte.Screen(canvas.cols, canvas.rows)
        stream = pyte.Stream(screen)
        i, raw = 0, canvas.screen(screen).tobytes()
        for k in range(int(length * FPS)):
            now = k / FPS
            changed = False
            while i < len(events) and events[i][0] <= now:
                stream.feed(events[i][1])
                i += 1
                changed = True
            if changed:
                raw = canvas.screen(screen).tobytes()
            ff.stdin.write(raw)
        seconds += length
    ff.stdin.close()
    ff.wait()
    print(f"{out}: {canvas.w}x{canvas.h}, {seconds:.0f}s")


if __name__ == "__main__":
    main(*sys.argv[1:])
