import json
import re
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DOCS = ROOT / "docs"


class WebsiteTests(unittest.TestCase):
    def setUp(self):
        self.page = (DOCS / "index.html").read_text(encoding="utf-8")

    def test_it_offers_this_version(self):
        project = (ROOT / "archify.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
        version = re.search(r"MARKETING_VERSION = ([\d.]+);", project).group(1)
        # A newer build of the same version has a file name of its own.
        archive = subprocess.run([ROOT / "scripts" / "archive-name.sh"], check=True, capture_output=True, text=True).stdout.strip()
        downloads = re.findall(r'href="([^"]+\.zip)"', self.page)
        self.assertTrue(downloads)
        self.assertEqual(
            set(downloads),
            {f"https://github.com/Oct4Pie/archify/releases/download/v{version}/{archive}"},
        )
        self.assertIn(f"Download Archify {version}<", self.page)
        # What search engines read says the same.
        facts = json.loads(re.search(r'<script type="application/ld\+json">(.*?)</script>', self.page, re.S).group(1))
        self.assertEqual(facts["softwareVersion"], version)
        self.assertEqual({facts["downloadUrl"]}, set(downloads))

    def test_its_files_and_sections_exist(self):
        ids = set(re.findall(r'\bid="([^"]+)"', self.page))
        for link in re.findall(r'\b(?:href|src)="([^"]+)"', self.page):
            if link.startswith("#"):
                self.assertIn(link[1:], ids)
            elif not link.startswith("https://"):
                self.assertTrue((DOCS / link).is_file(), link)

    def test_it_loads_nothing_from_other_sites(self):
        self.assertEqual(re.findall(r'\bsrc="(?:https?:)?//[^"]*"', self.page), [])
        self.assertIn("default-src 'none'", self.page)
        for file in (DOCS / "site").rglob("*.*"):
            if file.suffix in {".js", ".css"}:
                self.assertNotRegex(file.read_text(encoding="utf-8"), r"https?://", str(file))


if __name__ == "__main__":
    unittest.main()
