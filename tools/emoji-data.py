"""Extracts what the emoji picker shows from Unicode, CLDR and the emoji font.

Writes two files: `list`, a line of tab-separated text, name, keywords, image
offset and image length for each emoji, and `images`, the PNGs back to back.
"""

import io
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

import uharfbuzz as hb
from fontTools.ttLib import TTFont
from PIL import Image

SIZE = 64
VARIATION = "️"

emoji_test, font_path, out = sys.argv[1:4]
keywords = {}
for path in sys.argv[4:]:
    for node in ET.parse(path).iter("annotation"):
        if node.get("type") is None:
            keywords[node.get("cp").replace(VARIATION, "")] = node.text

bitmaps = TTFont(font_path)["CBDT"].strikeData[0]
glyph_names = TTFont(font_path).getGlyphOrder()
font = hb.Font(hb.Face(hb.Blob.from_file_path(font_path)))


def bitmap(text):
    buffer = hb.Buffer()
    buffer.add_str(text)
    buffer.guess_segment_properties()
    hb.shape(font, buffer)
    drawn = [bitmaps.get(glyph_names[info.codepoint]) for info in buffer.glyph_infos]
    drawn = [glyph for glyph in drawn if glyph is not None]
    return drawn[0].imageData if len(drawn) == 1 else None


lines = []
images = bytearray()
skipped = []
for line in Path(emoji_test).read_text(encoding="utf-8").splitlines():
    fields, _, comment = line.partition("#")
    codes, _, status = fields.partition(";")
    if status.strip() != "fully-qualified":
        continue
    points = [int(code, 16) for code in codes.split()]
    if any(0x1F3FB <= point <= 0x1F3FF for point in points):
        continue
    text = "".join(map(chr, points))
    # The comment is the emoji, the version that added it and its name.
    name = comment.split(maxsplit=2)[2].lower()
    data = bitmap(text)
    if data is None:
        skipped.append(name)
        continue
    picture = Image.open(io.BytesIO(data)).convert("RGBA")
    picture.thumbnail((SIZE, SIZE), Image.Resampling.LANCZOS)
    square = Image.new("RGBA", (SIZE, SIZE))
    square.paste(picture, ((SIZE - picture.width) // 2, (SIZE - picture.height) // 2))
    encoded = io.BytesIO()
    square.save(encoded, "PNG")
    words = keywords.get(text.replace(VARIATION, ""), "").lower().replace(" | ", " ")
    lines.append(f"{text}\t{name}\t{words}\t{len(images)}\t{encoded.tell()}\n")
    images += encoded.getvalue()

print(f"{len(lines)} emoji, {len(images)} bytes; not in the font: {skipped}")
assert len(lines) > 1500 and len(skipped) < 50
Path(out).mkdir(parents=True)
Path(out, "list").write_text("".join(lines), encoding="utf-8")
Path(out, "images").write_bytes(images)
