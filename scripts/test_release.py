import importlib.util
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("release", Path(__file__).with_name("package-release.py"))
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseValidation(unittest.TestCase):
    def test_versions_reject_unsafe_or_ambiguous_tags(self):
        self.assertEqual(release.version_tag("1.2.3-rc.1"), "v1.2.3-rc.1")
        for value in ("../1.2.3", "1.2", "01.2.3", "1.2.3-01", "1.2.3;echo injected"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                release.version_tag(value)

    def test_linux_machine_loader_and_glibc_floor(self):
        header = "ELF64 AArch64 [Requesting program interpreter: /lib/ld-linux-aarch64.so.1]"
        with patch.object(release, "output", side_effect=[header, "GLIBC_2.34 GLIBC_2.17"]):
            self.assertEqual(release.inspect_elf(Path("vela"), "aarch64"), {"required_glibc": "2.34"})
        for headers, versions, arch in ((header, "GLIBC_2.34", "x86_64"),
                                        (header, "GLIBC_2.36", "aarch64"),
                                        (header + " (RUNPATH) /tmp/build", "GLIBC_2.34", "aarch64")):
            with patch.object(release, "output", side_effect=[headers, versions]), self.assertRaises(ValueError):
                release.inspect_elf(Path("vela"), arch)

    def test_pe_machine_and_unbundled_dll_rejection(self):
        data = bytearray(1024)
        data[:2] = b"MZ"
        struct.pack_into("<I", data, 60, 128)
        data[128:132] = b"PE\0\0"
        struct.pack_into("<HH", data, 132, 0xAA64, 1)
        struct.pack_into("<H", data, 148, 240)
        struct.pack_into("<H", data, 152, 0x20B)
        struct.pack_into("<I", data, 272, 0x1000)
        struct.pack_into("<IIII", data, 400, 512, 0x1000, 512, 512)
        struct.pack_into("<I", data, 524, 0x1040)
        with tempfile.TemporaryDirectory() as root:
            binary = Path(root) / "vela.exe"
            data[576:589] = b"KERNEL32.dll\0"
            binary.write_bytes(data)
            self.assertEqual(release.inspect_pe(binary, "aarch64")["dll_dependencies"], ["kernel32.dll"])
            with self.assertRaises(ValueError):
                release.inspect_pe(binary, "x86_64")
            data[576:589] = b"missing1.dll\0"
            binary.write_bytes(data)
            with self.assertRaisesRegex(ValueError, "Non-system DLL"):
                release.inspect_pe(binary, "aarch64")

    def test_macos_rejects_wrong_arch_and_build_machine_libraries(self):
        with patch.object(release, "output", return_value="arm64\n"), self.assertRaises(ValueError):
            release.inspect_macho(Path("vela"), "x86_64")
        with patch.object(release, "output", side_effect=["arm64\n", "vela:\n /opt/homebrew/lib/libfoo.dylib (version 1)\n"]), self.assertRaises(ValueError):
            release.inspect_macho(Path("vela"), "aarch64")
        with patch.object(release, "output", side_effect=["arm64\n", "vela:\n /usr/lib/libSystem.B.dylib (version 1)\n", "cmd LC_BUILD_VERSION\n minos 12.0\n"]):
            self.assertEqual(release.inspect_macho(Path("vela"), "aarch64")["minimum_macos"], "12.0")

    def test_staged_release_workflow_multilang_draft_preview_abort_finalize(self):
        prep_spec = importlib.util.spec_from_file_location("release_prep", Path(__file__).with_name("release.py"))
        prep = importlib.util.module_from_spec(prep_spec)
        prep_spec.loader.exec_module(prep)
        with tempfile.TemporaryDirectory() as root:
            root_path = Path(root)
            zon = root_path / "build.zig.zon"
            zon.write_text('.{\n    .version = "0.2.0",\n}\n', encoding="utf-8")
            index_path = root_path / "releases" / "index.json"
            notes_dir = root_path / "releases" / "notes"
            i18n_dir = root_path / "src" / "ui" / "i18n"
            i18n_dir.mkdir(parents=True)
            for lang in ("zh_cn", "en_us", "ja_jp"):
                (i18n_dir / f"{lang}.zig").write_text("// lang\n", encoding="utf-8")

            langs = prep.discover_languages(i18n_dir)
            self.assertEqual(set(langs), {"zh_cn", "en_us", "ja_jp"})

            # 1. Create dev draft without touching build.zig.zon or latest.
            e1 = prep.create_draft(
                channel="dev",
                date_str="20261213",
                published_at="2026-12-13T10:00:00Z",
                index_path=index_path,
                zon_path=zon,
            )
            self.assertEqual(e1["tag"], "v0.2.0-dev.20261213.1")
            self.assertEqual(e1["version"], "0.2.0-dev.20261213.1")
            self.assertEqual(prep.read_zon_version(zon), "0.2.0")
            self.assertIsNone(prep.load_index(index_path)["latest"]["dev"])
            self.assertIsNotNone(prep.find_draft(prep.load_index(index_path), zon))

            # Duplicate draft creation is rejected while a draft exists.
            with self.assertRaises(ValueError):
                prep.create_draft(channel="dev", date_str="20261213", index_path=index_path, zon_path=zon)

            # 2. Submit notes incrementally across languages.
            _, p_zh, missing_after_zh = prep.write_notes(
                lang="zh_cn",
                summary="测试开发版",
                body="## 变更\n- 第一条",
                published_at="2026-12-13T10:05:00Z",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertEqual(p_zh.name, "v0.2.0-dev.20261213.1_zh_cn.json")
            self.assertEqual(set(missing_after_zh), {"en_us", "ja_jp"})

            # Finalize without all languages fails unless allow_partial=True.
            with self.assertRaises(ValueError):
                prep.finalize_draft(
                    allow_partial=False,
                    commit_sha="0123456789abcdef",
                    index_path=index_path,
                    zon_path=zon,
                    i18n_dir=i18n_dir,
                )

            prep.write_notes(
                lang="en_us",
                summary="Dev test build",
                body="## Changes\n- First item",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            prep.write_notes(
                lang="ja_jp",
                summary="開発テスト版",
                body="## 変更\n- 最初の項目",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )

            # 3. Preview single language, all languages, and CI merged output.
            preview_en = prep.format_preview(
                lang="en_us",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertIn("Dev test build", preview_en)
            preview_all = prep.format_preview(
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertIn("開発テスト版", preview_all)
            preview_ci = prep.format_preview(
                ci=True,
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertIn("第一条", preview_ci)
            self.assertIn("First item", preview_ci)
            self.assertNotIn("最初の項目", preview_ci)

            # 4. Finalize updates build.zig.zon and latest.
            fin1 = prep.finalize_draft(
                commit_sha="0123456789abcdef",
                published_at="2026-12-13T10:10:00Z",
                index_path=index_path,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertEqual(fin1["tag"], "v0.2.0-dev.20261213.1")
            self.assertEqual(prep.read_zon_version(zon), "0.2.0-dev.20261213.1")
            self.assertIsNone(prep.find_draft(prep.load_index(index_path), zon))
            self.assertEqual(prep.load_index(index_path)["latest"]["dev"], "v0.2.0-dev.20261213.1")

            # 5. Next dev draft increments same-day sequence; abort rolls back cleanly.
            e2 = prep.create_draft(
                channel="dev",
                date_str="20261213",
                index_path=index_path,
                zon_path=zon,
            )
            self.assertEqual(e2["tag"], "v0.2.0-dev.20261213.2")
            _, p_abort, _ = prep.write_notes(
                lang="zh_cn",
                summary="待回滚草稿",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertTrue(p_abort.exists())
            aborted_tag, removed_files = prep.abort_draft(index_path=index_path, notes_dir=notes_dir, zon_path=zon)
            self.assertEqual(aborted_tag, "v0.2.0-dev.20261213.2")
            self.assertEqual([f.name for f in removed_files], ["v0.2.0-dev.20261213.2_zh_cn.json"])
            self.assertFalse(p_abort.exists())
            self.assertEqual(prep.read_zon_version(zon), "0.2.0-dev.20261213.1")

            # 6. Stable draft with allow_partial=True updates both latest.stable and latest.dev.
            e3 = prep.create_draft(
                channel="stable",
                version="0.2.0",
                published_at="2026-12-14T00:00:00Z",
                index_path=index_path,
                zon_path=zon,
            )
            self.assertEqual(e3["tag"], "v0.2.0")
            prep.write_notes(
                lang="en_us",
                summary="Stable release",
                body="## Highlights\n- Shipped",
                index_path=index_path,
                notes_dir=notes_dir,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            prep.finalize_draft(
                allow_partial=True,
                commit_sha="aaaaaaaaaaaaaaaa",
                index_path=index_path,
                zon_path=zon,
                i18n_dir=i18n_dir,
            )
            self.assertEqual(prep.read_zon_version(zon), "0.2.0")
            idx = prep.load_index(index_path)
            self.assertEqual(idx["latest"]["stable"], "v0.2.0")
            self.assertEqual(idx["latest"]["dev"], "v0.2.0")
            self.assertIn("Shipped", prep.format_ci_notes("v0.2.0", notes_dir))


if __name__ == "__main__":
    unittest.main()
