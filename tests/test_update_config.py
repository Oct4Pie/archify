import base64
import json
import os
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ElementTree
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def version_number(version):
    return tuple(int(part) for part in version.split("."))


class UpdateConfigurationTests(unittest.TestCase):
    def test_sparkle_info_plist_is_securely_configured(self):
        with (ROOT / "archify" / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)

        self.assertEqual(
            info["SUFeedURL"],
            "https://raw.githubusercontent.com/Oct4Pie/archify/main/appcast.xml",
        )
        self.assertTrue(info["SUEnableAutomaticChecks"])
        self.assertFalse(info["SUAutomaticallyUpdate"])
        self.assertTrue(info["SUVerifyUpdateBeforeExtraction"])
        self.assertTrue(info["SURequireSignedFeed"])

        public_key = base64.b64decode(
            info["SUPublicEDKey"],
            validate=True,
        )
        self.assertEqual(len(public_key), 32)

    def test_bootstrap_appcast_is_signed_and_valid_xml_shape(self):
        appcast = (ROOT / "appcast.xml").read_text(encoding="utf-8")
        self.assertIn("<rss", appcast)
        self.assertIn("<channel>", appcast)
        self.assertIn("sparkle-signatures:", appcast)
        self.assertIn("edSignature:", appcast)

    def test_sparkle_package_is_pinned(self):
        resolved = (
            ROOT
            / "archify.xcodeproj"
            / "project.xcworkspace"
            / "xcshareddata"
            / "swiftpm"
            / "Package.resolved"
        )
        data = json.loads(resolved.read_text(encoding="utf-8"))
        sparkle = next(
            pin
            for pin in data["pins"]
            if pin["identity"] == "sparkle"
        )
        self.assertEqual(sparkle["state"]["version"], "2.10.0")

    def test_old_installed_helper_is_checked_before_ping(self):
        # On macOS 12 even a ping starts the installed helper's recovery.
        source = (ROOT / "archify" / "HelperToolManager.swift").read_text()
        ping = source.split("private func helperResponds(", 1)[1]
        before_ping = ping.split("askHelper(", 1)[0]
        self.assertIn("HelperVersionUtilities.needsRefresh(", before_ping)
        self.assertIn("helperVersion(atPath: installedHelperPath)", before_ping)
        self.assertIn("bundledHelperVersion()", before_ping)
        self.assertIn("return false", before_ping)

    def test_privileged_helper_trust_defaults_remain_team_bound(self):
        with (ROOT / "archify" / "Info.plist").open("rb") as handle:
            app_info = plistlib.load(handle)
        with (
            ROOT / "archify" / "archifyhelper" / "Info.plist"
        ).open("rb") as handle:
            helper_info = plistlib.load(handle)

        self.assertEqual(
            app_info["SMPrivilegedExecutables"][
                "com.oct4pie.archifyhelper"
            ],
            "$(ARCHIFY_HELPER_CODE_REQUIREMENT)",
        )
        self.assertEqual(
            helper_info["SMAuthorizedClients"][0],
            "$(ARCHIFY_CLIENT_CODE_REQUIREMENT)",
        )

        project = (
            ROOT / "archify.xcodeproj" / "project.pbxproj"
        ).read_text(encoding="utf-8")
        client_requirement = (
            'ARCHIFY_CLIENT_CODE_REQUIREMENT = '
            '"anchor apple generic and identifier '
            '\\"com.oct4pie.archify\\" and certificate '
            'leaf[subject.OU] = \\"9827C97648\\"";'
        )
        helper_requirement = (
            'ARCHIFY_HELPER_CODE_REQUIREMENT = '
            '"anchor apple generic and identifier '
            '\\"com.oct4pie.archifyhelper\\" and certificate '
            'leaf[subject.OU] = \\"9827C97648\\"";'
        )

        helper_dir = ROOT / "archify" / "archifyhelper"
        with (helper_dir / "com.oct4pie.archify.helper.plist").open("rb") as handle:
            daemon = plistlib.load(handle)
        with (helper_dir / "com.oct4pie.archifyhelper.legacy.plist").open("rb") as handle:
            legacy = plistlib.load(handle)
        # Distinct labels let the SMAppService helper run while a legacy
        # SMJobBless helper is still loaded, so migration needs no restart.
        self.assertEqual(daemon["Label"], "com.oct4pie.archify.helper")
        self.assertEqual(list(daemon["MachServices"]), ["com.oct4pie.archify.helper"])
        self.assertEqual(legacy["Label"], "com.oct4pie.archifyhelper")
        self.assertNotEqual(daemon["Label"], legacy["Label"])
        self.assertEqual(daemon["AssociatedBundleIdentifiers"], ["com.oct4pie.archify"])

        self.assertEqual(project.count(client_requirement), 2)
        self.assertEqual(project.count(helper_requirement), 2)
        self.assertNotIn(
            'ARCHIFY_CLIENT_CODE_REQUIREMENT = "identifier',
            project,
        )
        self.assertNotIn(
            'ARCHIFY_HELPER_CODE_REQUIREMENT = "identifier',
            project,
        )

    def test_release_version_and_signing_configuration(self):
        result = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts" / "project-version.py"),
                "--format",
                "json",
            ],
            # It finds the project from any folder.
            cwd="/",
            check=True,
            capture_output=True,
            text=True,
        )
        # This also fails if the app and its helper disagree.
        version = json.loads(result.stdout)

        # The build number has to grow for Sparkle to offer an update.
        latest = max(
            ElementTree.parse(ROOT / "appcast.xml").getroot().iter("item"),
            key=lambda item: int(item.findtext(f"{SPARKLE}version")),
        )
        published_build = int(latest.findtext(f"{SPARKLE}version"))
        published = latest.findtext(f"{SPARKLE}shortVersionString")
        if int(version["build"]) == published_build:
            self.assertEqual(version["version"], published)
        else:
            self.assertGreater(int(version["build"]), published_build)
            # A small fix can keep the version and only raise the build.
            self.assertGreaterEqual(
                version_number(version["version"]), version_number(published)
            )

        # A published file is never replaced by another build.
        name = subprocess.run(
            [str(ROOT / "scripts" / "archive-name.sh")],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        taken = {
            item.find("enclosure").get("url").rpartition("/")[2]
            for item in ElementTree.parse(ROOT / "appcast.xml").getroot().iter("item")
            if item.findtext(f"{SPARKLE}version") != version["build"]
        }
        self.assertNotIn(name, taken)
        self.assertTrue(name.startswith(f"Archify-{version['version']}"), name)

        project = (
            ROOT / "archify.xcodeproj" / "project.pbxproj"
        ).read_text(encoding="utf-8")
        self.assertEqual(
            project.count('CODE_SIGN_IDENTITY = "Developer ID Application";'),
            2,
        )
        self.assertEqual(
            project.count(
                '"CODE_SIGN_IDENTITY[sdk=macosx*]" = '
                '"Developer ID Application";'
            ),
            2,
        )
        self.assertNotIn("3rd Party Mac Developer Application", project)
        self.assertEqual(
            project.count("CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO;"),
            2,
        )

        release_marker = (
            "B2C0EC122C1AB05400132B38 /* Release */"
        )
        release_block = project.split(release_marker, 1)[1].split(
            "name = Release;",
            1,
        )[0]
        self.assertIn("ONLY_ACTIVE_ARCH = NO;", release_block)
        for key, value in (
            ("MARKETING_VERSION", version["version"]),
            ("CURRENT_PROJECT_VERSION", version["build"]),
        ):
            self.assertIn(f"{key} = {value};", release_block)

        with (
            ROOT
            / "archify"
            / "archifyhelper"
            / "archifyhelper.entitlements"
        ).open("rb") as handle:
            helper_entitlements = plistlib.load(handle)
        self.assertEqual(helper_entitlements, {})

        release_script = (
            ROOT / "scripts" / "build-release.sh"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO",
            release_script,
        )
        self.assertIn("--timestamp", release_script)
        self.assertIn("SPARKLE_UPDATER", release_script)
        self.assertIn("SPARKLE_DOWNLOADER", release_script)
        self.assertIn("SPARKLE_INSTALLER", release_script)
        self.assertIn("notary-result.json", release_script)
        self.assertIn('NOTARY_STATUS', release_script)
        # Another team's build has to trust that team, not the usual one.
        self.assertIn(
            'ARCHIFY_CLIENT_CODE_REQUIREMENT="$CLIENT_REQUIREMENT"',
            release_script,
        )
        self.assertIn(
            'ARCHIFY_HELPER_CODE_REQUIREMENT="$HELPER_REQUIREMENT"',
            release_script,
        )
        self.assertIn("scripts/qualify-release.sh", release_script)

    def test_debug_and_release_have_the_same_version(self):
        project = (
            ROOT / "archify.xcodeproj" / "project.pbxproj"
        ).read_text(encoding="utf-8")
        versions = set()
        for settings in re.findall(
            r"buildSettings = \{(.*?)\n\t\t\t\};", project, re.DOTALL
        ):
            if re.search(
                r"PRODUCT_BUNDLE_IDENTIFIER = com\.oct4pie\.archify(helper)?;",
                settings,
            ):
                versions.add(
                    tuple(
                        re.search(rf"\b{key} = ([^;]+);", settings).group(1)
                        for key in (
                            "MARKETING_VERSION", "CURRENT_PROJECT_VERSION"
                        )
                    )
                )
        self.assertEqual(len(versions), 1, versions)

    def test_licenses_are_in_the_app(self):
        result = subprocess.run(
            [
                "/usr/bin/plutil",
                "-convert",
                "json",
                "-o",
                "-",
                str(ROOT / "archify.xcodeproj" / "project.pbxproj"),
            ],
            check=True,
            capture_output=True,
        )
        objects = json.loads(result.stdout)["objects"]
        (app,) = (
            item
            for item in objects.values()
            if item["isa"] == "PBXNativeTarget" and item["name"] == "archify"
        )
        resources = {
            objects[objects[file]["fileRef"]]["path"]
            for phase in app["buildPhases"]
            if objects[phase]["isa"] == "PBXResourcesBuildPhase"
            for file in objects[phase]["files"]
        }
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
            self.assertIn(name, resources)
            self.assertTrue((ROOT / name).is_file())
        # The project lists nothing from the LDID source it once included.
        paths = {item.get("path", "") for item in objects.values()}
        self.assertFalse(
            paths & {"ldid", "ldid.cpp", "ldid.hpp", "machine.h", "Makefile"}
        )

    def test_ci_checks_committed_changes_for_whitespace(self):
        workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn('git diff --check "$BASE_SHA" HEAD', workflow)

    def test_ci_limits_swift_tests_on_both_macs(self):
        workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(
            encoding="utf-8"
        )
        steps = workflow.split("- name: Swift tests")[1:]
        self.assertEqual(len(steps), 2)
        for step in steps:
            command = step.split("\n            test", 1)[0]
            self.assertIn("-test-timeouts-enabled YES", command)
            self.assertIn("-default-test-execution-time-allowance 180", command)
            self.assertIn("-parallel-testing-enabled NO", command)

    def test_every_change_builds_the_whole_app(self):
        workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(
            encoding="utf-8"
        )
        job = workflow.split("  release-build:\n", 1)[1]
        self.assertIn("scripts/build-release.sh --unsigned", job)
        self.assertNotIn("\n    if:", job)


class ReleaseScriptTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="archify-release-tests-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def run_script(self, name, *arguments, **environment):
        # A build that fails right away, without starting Xcode.
        tools = self.root / "tools"
        tools.mkdir(exist_ok=True)
        xcodebuild = tools / "xcodebuild"
        xcodebuild.write_text("#!/bin/sh\nexit 65\n", encoding="utf-8")
        xcodebuild.chmod(0o755)
        return subprocess.run(
            [str(ROOT / "scripts" / name), *map(str, arguments)],
            cwd=self.root,
            env={
                **os.environ,
                "PATH": f"{tools}:{os.environ['PATH']}",
                **environment,
            },
            capture_output=True,
            text=True,
        )

    def test_builds_never_delete_what_was_in_the_folder(self):
        output = self.root / "Documents"
        output.mkdir()
        (output / "sentinel").write_text("keep", encoding="utf-8")
        for _ in range(2):
            result = self.run_script(
                "build-release.sh", "--unsigned", "--output", "Documents"
            )
            self.assertEqual(result.returncode, 65, result.stderr)
        result = self.run_script(
            "build-privileged-debug.sh",
            ARCHIFY_DEBUG_DERIVED_DATA=str(output),
            ARCHIFY_DEBUG_SIGNING_IDENTITY="-",
        )
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(
            (output / "sentinel").read_text(encoding="utf-8"), "keep"
        )
        # A new folder for each of the three builds.
        self.assertEqual(len(list(output.iterdir())), 4)

    def test_only_notarized_builds_go_in_the_feed(self):
        for option in ("--unsigned", "--skip-notarization"):
            result = self.run_script(
                "build-release.sh",
                option,
                "--generate-appcast",
                "--output",
                "Output",
            )
            self.assertEqual(result.returncode, 65)
            self.assertIn("notarized", result.stderr)
        self.assertFalse((self.root / "Output").exists())

    def check_feed(self, *items, build="18", published=None, title="Updates"):
        namespace = SPARKLE.strip("{}")
        feeds = {}
        for name, entries, name_shown in (
            ("published", published or items[:1], "Updates"),
            ("feed", items, title),
        ):
            feeds[name] = self.root / f"{name}.xml"
            feeds[name].write_text(
                f'<rss xmlns:sparkle="{namespace}"><channel>'
                + f"<title>{name_shown}</title>"
                + "".join(entries)
                + "</channel></rss>",
                encoding="utf-8",
            )
        archive = self.root / "Archify-9.0.0.zip"
        archive.write_bytes(b"archive")
        return subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts" / "check-appcast.py"),
                "--feed", str(feeds["feed"]),
                "--published", str(feeds["published"]),
                "--archive", str(archive),
                "--version", "9.0.0",
                "--build", build,
                "--url", "https://example.com/v9.0.0/Archify-9.0.0.zip",
                "--link", "https://example.com/tag/v9.0.0",
            ],
            capture_output=True,
            text=True,
        )

    @staticmethod
    def item(
        build, version="9.0.0", length=7, tag="v9.0.0", signature="abc=",
        link="v9.0.0", more="",
    ):
        return (
            f"<item><sparkle:version>{build}</sparkle:version>"
            f"<link>https://example.com/tag/{link}</link>{more}"
            f"<sparkle:shortVersionString>{version}"
            "</sparkle:shortVersionString><sparkle:minimumSystemVersion>12.0"
            "</sparkle:minimumSystemVersion><enclosure "
            f'url="https://example.com/{tag}/Archify-{version}.zip" '
            f'length="{length}" sparkle:edSignature="{signature}"/></item>'
        )

    def test_feed_must_add_exactly_the_expected_release(self):
        def notes(tag, kind="releaseNotesLink"):
            return (
                f"<sparkle:{kind}>https://example.com/{tag}/notes.html"
                f"</sparkle:{kind}>"
            )

        old = self.item(
            17, "8.0.0", tag="v8.0.0", link="v8.0.0", more=notes("v8.0.0")
        )
        for new in (self.item(18), self.item(18, more=notes("v9.0.0"))):
            result = self.check_feed(old, new)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "abc=")

        # Nothing about a published release may change.
        for changed in (
            old.replace("tag/v8.0.0", "tag/v9.0.0"),
            old.replace("v8.0.0/notes", "v9.0.0/notes"),
            old.replace(notes("v8.0.0"), ""),
            old.replace("<item>", "<item><description>New</description>"),
        ):
            self.assertNotEqual(changed, old)
            result = self.check_feed(changed, self.item(18), published=[old])
            self.assertIn("changes published build 17", result.stderr)
        result = self.check_feed(old, self.item(18), title="Other")
        self.assertNotEqual(result.returncode, 0)

        for items in (
            [old],
            [old, self.item(19)],
            [old, self.item(18), self.item(19)],
            [old, self.item(18), self.item(18)],
            [old, self.item(18, version="9.0.1")],
            [old, self.item(18, length=8)],
            [old, self.item(18, tag="v8.0.0")],
            [old, self.item(18, signature="")],
            [old, self.item(18, link="v8.0.0")],
            [old, self.item(18, more=notes("v8.0.0"))],
            [old, self.item(18, more=notes("v8.0.0", "fullReleaseNotesLink"))],
        ):
            self.assertNotEqual(self.check_feed(*items).returncode, 0, items)
        # A build that was published before can't be published again.
        self.assertNotEqual(
            self.check_feed(self.item(17), build="17").returncode, 0
        )


    HELPER = "Contents/Library/LaunchServices/com.oct4pie.archifyhelper"

    @staticmethod
    def macho(processor, minimum=(12, 0), platform=1, info=None):
        """The start of a 64-bit program: only what the check reads."""
        version = minimum[0] << 16 | minimum[1] << 8
        commands = struct.pack("<IIIIII", 0x32, 24, platform, version, 0, 0)
        content = plistlib.dumps(info) if info else b""
        if info:
            segment = struct.pack(
                "<II16sQQQQiiII", 0x19, 152, b"__TEXT", 0, 0, 0, 0, 0, 0, 1, 0
            )
            section = struct.pack(
                "<16s16sQQI28x",
                b"__info_plist", b"__TEXT", 0, len(content),
                32 + len(commands) + 152,
            )
            commands += segment + section
        return (
            struct.pack(
                "<IIIIIIII", 0xFEEDFACF, processor, 3, 2,
                2 if info else 1, len(commands), 0, 0,
            )
            + commands
            + content
        )

    def check_app(self, **changes):
        """Checks a made-up app that is right except for the changes."""
        with (ROOT / "archify" / "Info.plist").open("rb") as handle:
            key = plistlib.load(handle)["SUPublicEDKey"]
        app = self.root / "archify.app"
        built = {
            "key": key, "helper_build": "18", "minimum": (12, 0),
            "platform": 1, "processors": (0x01000007, 0x0100000C), **changes,
        }
        updater = "Contents/Frameworks/Sparkle.framework/Updater"
        for name, nested in (
            ("Contents/MacOS/archify", False),
            (self.HELPER, False),
            (updater, True),
        ):
            processors = (0x01000007, 0x0100000C)
            options = {}
            if nested:
                processors = built["processors"]
                options = {
                    "minimum": built["minimum"],
                    "platform": built["platform"],
                }
            if name == self.HELPER:
                options["info"] = {
                    "CFBundleShortVersionString": "9.0.0",
                    "CFBundleVersion": built["helper_build"],
                }
            slices = [
                self.macho(processor, **options).ljust(4096, b"\0")
                for processor in processors
            ]
            if built.get("debug_paths") and name == self.HELPER:
                slices[0] = slices[0][:-64] + b"/Build/Intermediates.noindex/Objects-normal/tool.o".ljust(64, b"\0")
            data = struct.pack(">II", 0xCAFEBABE, len(slices))
            for index, processor in enumerate(processors):
                data += struct.pack(
                    ">IIIII", processor, 3 if processor == 0x01000007 else 0,
                    4096 * (index + 1), 4096, 12,
                )
            path = app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data.ljust(4096, b"\0") + b"".join(slices))
        (app / "Contents" / "Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "SUPublicEDKey": built["key"],
                    "LSMinimumSystemVersion": built.get("minimum_system", "12.0"),
                }
            )
        )
        if built.get("missing_main"):
            (app / "Contents/MacOS/archify").unlink()
        return subprocess.run(
            [
                sys.executable, str(ROOT / "scripts" / "check-app.py"),
                str(app), "--version", "9.0.0", "--build", "18",
            ],
            capture_output=True,
            text=True,
        )

    def test_release_rejects_local_build_paths(self):
        result = self.check_app(debug_paths=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("local build path", result.stderr)

    def test_release_requires_the_main_program_and_macos_12(self):
        for change, problem in (
            ({"missing_main": True}, "main executable"),
            ({"minimum_system": "13.0"}, "LSMinimumSystemVersion"),
        ):
            with self.subTest(change=change):
                result = self.check_app(**change)
                self.assertEqual(result.returncode, 1, change)
                self.assertIn(problem, result.stderr)

    def test_built_app_has_to_match_the_project(self):
        for fine in ({}, {"minimum": (11, 0)}):
            result = self.check_app(**fine)
            self.assertEqual(result.returncode, 0, result.stderr)
        for change, problem in (
            ({"key": "b3RoZXI="}, "another key"),
            ({"helper_build": "17"}, "CFBundleVersion '17'"),
            ({"minimum": (14, 3)}, "needs macOS 14.3"),
            ({"platform": 2}, "not macOS"),
            ({"processors": (0x0100000C,)}, "no code for x86_64"),
            ({"processors": (0x01000007,)}, "no code for arm64"),
        ):
            result = self.check_app(**change)
            self.assertEqual(result.returncode, 1, change)
            self.assertIn(problem, result.stderr)
        for script in ("build-release.sh", "qualify-release.sh"):
            self.assertIn(
                "scripts/check-app.py",
                (ROOT / "scripts" / script).read_text(encoding="utf-8"),
            )


if __name__ == "__main__":
    unittest.main()
