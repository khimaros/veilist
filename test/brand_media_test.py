#!/usr/bin/env python3
"""static checks for brand-identity icons, tokens, Android adaptive icon, and docs/media/hero."""

import pathlib
import re
import struct
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
MEDIA_DIR = ROOT / "docs/media"
ICON_SVG = MEDIA_DIR / "icon.svg"
ICON_MONO_SVG = MEDIA_DIR / "icon-mono.svg"
HERO_PNG = MEDIA_DIR / "hero.png"
HERO_WEBP = MEDIA_DIR / "hero.webp"
ANDROID_RES = ROOT / "android/app/src/main/res"
WEB_DIR = ROOT / "web"
BRAND_THEME = ROOT / "lib/ui/brand_theme.dart"
MAIN_DART = ROOT / "lib/main.dart"
MAKEFILE = ROOT / "Makefile"

MAX_SVG_BYTES = 10 * 1024
MAX_HERO_BYTES = 500 * 1024
HERO_WIDTH = 1280
HERO_HEIGHT = 800


def png_dimensions(data: bytes) -> tuple[int, int]:
    """read width and height from a PNG IHDR chunk."""
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a valid PNG")
    return struct.unpack(">II", data[16:24])


class BrandMediaTest(unittest.TestCase):
    def test_dual_svgs_exist_and_follow_craft_rules(self):
        for path in (ICON_SVG, ICON_MONO_SVG):
            self.assertTrue(path.is_file(), f"missing {path}")
            raw = path.read_bytes()
            self.assertLessEqual(len(raw), MAX_SVG_BYTES, f"{path} exceeds 10 KB")
            text = raw.decode("utf-8")
            self.assertTrue(text.isascii(), f"{path} must be ASCII only")
            self.assertIn('viewBox="0 0 48 48"', text)
            self.assertNotIn("<text", text)
            self.assertNotIn("<rect", text, "icon svg must have transparent background")
            self.assertNotIn("<filter", text)
            self.assertNotIn("data:image/", text)
        mono = ICON_MONO_SVG.read_text(encoding="utf-8")
        self.assertIn('fill="none"', mono)
        self.assertIn('stroke="currentColor"', mono)

    def test_android_adaptive_icon_wiring(self):
        bg_xml = (ANDROID_RES / "values/ic_launcher_background.xml").read_text(
            encoding="utf-8"
        )
        self.assertIn("#09090b", bg_xml.lower())

        adaptive = (ANDROID_RES / "mipmap-anydpi-v26/ic_launcher.xml").read_text(
            encoding="utf-8"
        )
        self.assertIn("@color/ic_launcher_background", adaptive)
        self.assertIn("@drawable/ic_launcher_foreground", adaptive)
        self.assertIn("@drawable/ic_launcher_monochrome", adaptive)

        fg_path = ANDROID_RES / "drawable/ic_launcher_foreground.xml"
        self.assertTrue(fg_path.is_file(), f"missing {fg_path}")
        fg_text = fg_path.read_text(encoding="utf-8")
        self.assertIn('android:viewportWidth="108"', fg_text)
        self.assertIn('android:viewportHeight="108"', fg_text)
        self.assertIn('android:scaleX="1.3905"', fg_text)
        self.assertIn('android:translateX="20.628"', fg_text)

        mono_path = ANDROID_RES / "drawable/ic_launcher_monochrome.xml"
        self.assertTrue(mono_path.is_file(), f"missing {mono_path}")
        mono_text = mono_path.read_text(encoding="utf-8")
        self.assertIn('android:viewportWidth="108"', mono_text)
        self.assertIn('android:viewportHeight="108"', mono_text)
        self.assertIn('android:translateX="30"', mono_text)
        self.assertIn('android:translateY="30"', mono_text)
        self.assertNotIn("android:scaleX", mono_text)
        self.assertNotIn("android:scaleY", mono_text)
        widths = re.findall(r'android:strokeWidth="([^"]+)"', mono_text)
        self.assertTrue(widths, "expected stroked paths in ic_launcher_monochrome.xml")
        self.assertTrue(
            all(w == "1.2" for w in widths),
            f"expected uniform 1.2 strokeWidth, got {widths}",
        )

    def test_web_and_desktop_icons_wired(self):
        web_svg = WEB_DIR / "favicon.svg"
        self.assertTrue(web_svg.is_file(), "missing web/favicon.svg")
        self.assertEqual(
            web_svg.read_text(encoding="utf-8"),
            ICON_SVG.read_text(encoding="utf-8"),
        )
        index_html = (WEB_DIR / "index.html").read_text(encoding="utf-8")
        self.assertIn('href="favicon.svg"', index_html)
        self.assertIn("#09090b", index_html.lower())
        manifest = (WEB_DIR / "manifest.json").read_text(encoding="utf-8")
        self.assertIn("#09090b", manifest.lower())
        self.assertIn("#38bdf8", manifest.lower())

        hicolor_svg = ROOT / "linux/packaging/icons/hicolor/scalable/apps/com.khimaros.veilist.svg"
        self.assertTrue(hicolor_svg.is_file())
        self.assertEqual(
            hicolor_svg.read_text(encoding="utf-8"),
            ICON_SVG.read_text(encoding="utf-8"),
        )

    def test_brand_theme_tokens_and_main_wiring(self):
        self.assertTrue(BRAND_THEME.is_file(), "expected lib/ui/brand_theme.dart")
        theme = BRAND_THEME.read_text(encoding="utf-8")
        for token in ("0xFF09090B", "0xFF121215", "0xFF232329", "0xFF38BDF8"):
            self.assertIn(token, theme)
        main_src = MAIN_DART.read_text(encoding="utf-8")
        self.assertIn("buildBrandTheme", main_src)
        self.assertIn("BrandTokens.accent", main_src)

    def test_hero_media_and_makefile_target(self):
        makefile = MAKEFILE.read_text(encoding="utf-8")
        self.assertRegex(makefile, r"(?m)^media:")

        hero = HERO_PNG if HERO_PNG.is_file() else HERO_WEBP
        self.assertTrue(hero.is_file(), "expected docs/media/hero.png or hero.webp")
        raw = hero.read_bytes()
        self.assertLessEqual(len(raw), MAX_HERO_BYTES, "hero exceeds 500 KB budget")
        if hero.suffix == ".png":
            w, h = png_dimensions(raw)
            self.assertEqual((w, h), (HERO_WIDTH, HERO_HEIGHT))


if __name__ == "__main__":
    unittest.main()
