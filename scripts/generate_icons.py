"""Export the app's SVG artwork to platform resources with ImageMagick 7."""

import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


APP = Path(__file__).resolve().parents[1] / "app"
ART = APP / "assets/icons"
RES = APP / "android/app/src/main/res"
SVG = "{http://www.w3.org/2000/svg}"
ANDROID = "{http://schemas.android.com/apk/res/android}"
ET.register_namespace("android", ANDROID[1:-1])


def write_xml(relative_path, root):
    destination = RES / relative_path
    destination.parent.mkdir(parents=True, exist_ok=True)
    ET.indent(root, space="    ")
    destination.write_text(ET.tostring(root, encoding="unicode") + "\n", encoding="utf-8")


def android_vector(source, size, adaptive=False):
    vector = ET.Element("vector", {
        ANDROID + "width": f"{size}dp", ANDROID + "height": f"{size}dp",
        ANDROID + "viewportWidth": "128", ANDROID + "viewportHeight": "128",
    })
    parent = vector
    if adaptive:
        # Leave room for the launcher's mask and parallax on the 108dp layer.
        parent = ET.SubElement(vector, "group", {
            ANDROID + "pivotX": "64", ANDROID + "pivotY": "64",
            ANDROID + "scaleX": "0.625", ANDROID + "scaleY": "0.625",
        })
    for path in source.iter(SVG + "path"):
        attrs = {ANDROID + "fillColor": path.attrib["fill"], ANDROID + "pathData": path.attrib["d"]}
        if path.get("fill-rule") == "evenodd":
            attrs[ANDROID + "fillType"] = "evenOdd"
        ET.SubElement(parent, "path", attrs)
    return vector


def export_android_vectors():
    master = ET.parse(ART / "app.svg")
    glyph = master.find(".//*[@id='glyph']")
    background = master.find(".//*[@id='background']").attrib["fill"]
    mono = ET.parse(ART / "mono.svg").getroot()
    legacy = android_vector(glyph, 48)
    legacy.insert(0, ET.Element("path", {
        ANDROID + "fillColor": background,
        ANDROID + "pathData": "M30,4 H98 Q124,4 124,30 V98 Q124,124 98,124 H30 Q4,124 4,98 V30 Q4,4 30,4 Z",
    }))
    write_xml("mipmap-anydpi-v24/ic_launcher.xml", legacy)
    write_xml("drawable/ic_launcher_foreground.xml", android_vector(glyph, 108, adaptive=True))
    write_xml("drawable/ic_notification.xml", android_vector(mono, 24))
    write_xml("drawable/ic_launcher_monochrome.xml", android_vector(mono, 108, adaptive=True))

    colors = ET.Element("resources")
    ET.SubElement(colors, "color", {"name": "ic_launcher_background"}).text = background
    write_xml("values/ic_launcher_background.xml", colors)
    launcher = ET.Element("adaptive-icon")
    ET.SubElement(launcher, "background", {ANDROID + "drawable": "@color/ic_launcher_background"})
    ET.SubElement(launcher, "foreground", {ANDROID + "drawable": "@drawable/ic_launcher_foreground"})
    write_xml("mipmap-anydpi-v26/ic_launcher.xml", launcher)
    ET.SubElement(launcher, "monochrome", {ANDROID + "drawable": "@drawable/ic_launcher_monochrome"})
    write_xml("mipmap-anydpi-v33/ic_launcher.xml", launcher)


def magick(*args):
    subprocess.run(["magick", *args], check=True)


def png(source, destination, size):
    magick(source, "-filter", "Lanczos", "-resize", f"{size}x{size}", "-strip",
           "-define", "png:exclude-chunks=date,time", f"PNG32:{destination}")


def export_bitmaps(temp):
    master = temp / "app.png"
    small = temp / "small.png"
    for source in (master, small):
        magick("-background", "none", "-density", "768", ART / source.with_suffix(".svg").name,
               "-strip", f"PNG32:{source}")
    png(master, APP / "linux/assets/eh2pdf.png", 512)
    for density, size in (("mdpi", 48), ("hdpi", 72), ("xhdpi", 96),
                          ("xxhdpi", 144), ("xxxhdpi", 192)):
        png(master, RES / f"mipmap-{density}/ic_launcher.png", size)
    frames = []
    for size in (16, 20, 24, 32, 40, 48, 64, 128, 256):
        frame = temp / f"{size}.png"
        png(small if size <= 32 else master, frame, size)
        frames.append(frame)
    magick(*frames, APP / "windows/runner/resources/app_icon.ico")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        export_bitmaps(Path(folder))
    export_android_vectors()
