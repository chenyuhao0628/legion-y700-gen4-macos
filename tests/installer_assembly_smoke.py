# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise the device assembly entry against the same patched upstream tree used in CI."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/installer"))
import elden_on_device_engine as engine


class InstallerAssemblyTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        builder = runpy.run_path(str(ROOT / "scripts/builder/elden-installer-build.py"))
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        builder["stage_assembly_sources"](cls.root, upstream, ROOT)
        cls.src = cls.root / "opt/erhai/src"
        (cls.src.parent / "release.json").write_text(json.dumps({"revision": "7e6ee045c7da", "macos": "27.3 (26C62)"}))
        cls.audit = builder["audit_initramfs_compliance"](cls.root)
        cls.ops = engine.DeviceOps(engine.EngineConfig(mode="install", upstream_repo=cls.src, work_root=cls.root))
        cls.ops.check_assembly()
        import tablet
        cls.tablet = tablet

    def test_factory_uses_embedded_board_and_private_driver_metadata(self):
        import elden_docker

        out = self.root / "factory"
        desc = out / (elden_docker.DRIVER + ".json")
        desc.parent.mkdir(parents=True)
        desc.write_text('{"bundle":"org.erhai.driver.Sm8750Gunyah"}')
        env = dict(os.environ, ELDEN_ALLOW_HAZARD="1")
        elden_docker.link_env(env, out, self.src)
        self.assertNotIn("ELDEN_ALLOW_HAZARD", env)
        with patch.dict(os.environ, env, clear=True):
            board = runpy.run_path(str(self.src / "tools/board.py"))
        self.assertTrue(board["DTS"].is_file())
        self.assertEqual((board["DRIVERS"] / desc.name).read_bytes(), desc.read_bytes())
        self.assertFalse((self.src / "drivers/board/erhai" / desc.name).exists())

    def test_real_assembly_entry(self):
        root, ops, tablet = self.root, self.ops, self.tablet
        self.assertEqual(self.audit, [])
        self.assertEqual(ops.version_record([], 4096, b"project")["project_sha256"], hashlib.sha256(b"project").hexdigest())
        self.assertTrue(Path(tablet.__file__).is_relative_to(self.src))
        recipe = root / "recipe.toml"
        recipe.write_text(engine.render_user_recipe_toml("zh_CN", None))
        hydrated = root / "hydrated"
        (hydrated / "graphics").mkdir(parents=True)
        # Emulate hydrate_prebuilt for a legacy release without the optional factory files.
        (hydrated / "prebuilt-manifest.json").write_text(json.dumps({"profile": ops.cfg.profile}))
        for helper in ("adreno-firmware", "erhai-metal-probe"):
            (hydrated / "graphics" / helper).touch()

        for mode in ("install", "reinstall-macos", "update"):
            with self.subTest(mode=mode), patch.object(tablet, "download_member", side_effect=InterruptedError("offline")) as fetch:
                with self.assertRaisesRegex(InterruptedError, "offline"):
                    ops.build_project_and_system(
                        mode=mode, hydrated_out=hydrated, verified_fw={}, recipe_toml=recipe,
                        downloads_dir=root, work_dir=root / mode, esp_scan_dir=None, progress_cb=None,
                    )
                self.assertEqual(fetch.call_args.args[1]["file"], "kernelcache.release.mac17j")
                self.assertTrue((root / mode / "recipe-work/display-override.plist").is_file())


    def test_preflight_requires_verified_helpers(self):
        with patch.object(self.tablet.system_disk, "write_metadata", None):
            with self.assertRaisesRegex(RuntimeError, "metadata"):
                self.ops.check_assembly()

    def test_header_clear_requires_readback(self):
        page = self.tablet.PAGE
        disk = self.root / "old-store"
        disk.write_bytes(b"x" * (2 * page))
        with patch.object(os, "pread", return_value=b"x" * page), self.assertRaises(OSError):
            self.tablet.clear_store_header(disk)
        self.assertEqual(disk.read_bytes(), bytes(page) + b"x" * page)

    def test_bitmap_is_verified_before_header(self):
        tablet = self.tablet
        page = tablet.PAGE
        pages = 8 * page + 1  # two bitmap pages
        disk = self.root / "store"
        for returned in (b"", bytes(2 * page)):
            disk.write_bytes(bytes(3 * page))
            with self.subTest(length=len(returned)), patch.object(os, "pread", return_value=returned):
                with self.assertRaises(OSError):
                    tablet.store_commit(disk, pages, (1, {pages - 1}))
                self.assertEqual(disk.read_bytes()[:page], bytes(page))
        self.assertEqual(tablet.store_commit(disk, pages, (1, {pages - 1})), 2)
        expected = tablet.system_disk.store_header(pages, 2) + (b"\x01" + bytes(page - 1)) * 2
        self.assertEqual(disk.read_bytes(), expected)

    def test_short_write_or_sync_error_stops_commit(self):
        tablet = self.tablet
        page = tablet.PAGE
        disk = self.root / "short-store"
        pwrite = os.pwrite
        for at in (page, 0):
            def short(fd, data, offset):
                return pwrite(fd, data[:-1] if offset == at else data, offset)

            disk.write_bytes(bytes(2 * page))
            with self.subTest(offset=at), patch.object(os, "pwrite", short), self.assertRaisesRegex(OSError, "short write"):
                tablet.store_commit(disk, 1, (1, set()))
            if at == page:
                self.assertEqual(disk.read_bytes()[:page], bytes(page))
        disk.write_bytes(bytes(2 * page))
        with patch.object(os, "fsync", side_effect=OSError("sync")), self.assertRaisesRegex(OSError, "sync"):
            tablet.store_commit(disk, 1, (1, set()))
        self.assertEqual(disk.read_bytes()[:page], bytes(page))

    def test_bad_ranges_leave_store_untouched(self):
        disk = self.root / "bounds"
        original = bytes(2 * self.tablet.PAGE)
        disk.write_bytes(original)
        for present in ((-1, set()), (2, set()), (0, {-1}), (0, {1})):
            with self.subTest(present=present), self.assertRaises(ValueError):
                self.tablet.store_commit(disk, 1, present)
        with disk.open("r+b") as handle, self.assertRaises(ValueError):
            self.tablet.system_disk.write_metadata(handle.fileno(), {0: b"x" * self.tablet.PAGE, 2: bytes(self.tablet.PAGE)})
        self.assertEqual(disk.read_bytes(), original)

    def test_backup_gpt_readback_mismatch_stops_finish(self):
        system_disk = self.tablet.system_disk
        disk = self.root / "gpt"
        disk.write_bytes(bytes(3 * self.tablet.PAGE))
        with patch.object(system_disk, "volume_tools") as tools, \
             patch.object(system_disk, "geometry", return_value=(None, (0, self.tablet.PAGE))), \
             patch.object(system_disk, "gpt_pages", return_value={2: b"x" * self.tablet.PAGE}), \
             patch.object(os, "pread", return_value=bytes(self.tablet.PAGE)), self.assertRaises(OSError):
            system_disk.finish(disk, None)
        tools.return_value.grow.grow_container.assert_called_once()
        self.assertEqual(disk.read_bytes()[2 * self.tablet.PAGE:], b"x" * self.tablet.PAGE)


if __name__ == "__main__":
    upstream = Path(sys.argv.pop(1)).resolve()
    unittest.main()
