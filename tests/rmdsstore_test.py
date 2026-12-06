#!/usr/bin/env python3
"""Behavioural tests for the metadata cleaner."""

from __future__ import annotations

import errno
import importlib.util
import io
import os
import pathlib
import stat
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("rmdsstore", ROOT / "util" / "rmdsstore.py")
assert SPEC and SPEC.loader
rmdsstore = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = rmdsstore
SPEC.loader.exec_module(rmdsstore)


class RmdsstoreTest(unittest.TestCase):
    def test_dry_run_does_not_delete_and_real_run_does(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            nested = root / "nested"
            nested.mkdir()
            for path in (root / ".DS_Store", nested / "Thumbs.db", nested / "desktop.ini"):
                path.write_text("metadata", encoding="utf-8")
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            (recycle / "item").write_text("metadata", encoding="utf-8")

            dry_result = rmdsstore.scan(str(root), dry_run=True)
            self.assertEqual(dry_result.removed, 3)
            self.assertTrue((root / ".DS_Store").exists())
            self.assertTrue(recycle.exists())

            result = rmdsstore.scan(str(root), dry_run=False)
            self.assertEqual(result.removed, 3)
            self.assertFalse((root / ".DS_Store").exists())
            self.assertFalse((nested / "Thumbs.db").exists())
            self.assertFalse((nested / "desktop.ini").exists())
            self.assertTrue(recycle.exists())

            purge = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)
            self.assertEqual(purge.removed, 1)
            self.assertFalse(recycle.exists())

    def test_symlink_root_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = pathlib.Path(directory) / "target"
            target.mkdir()
            link = pathlib.Path(directory) / "link"
            link.symlink_to(target, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "symbolic link"):
                rmdsstore.scan(str(link), dry_run=True)
            with self.assertRaisesRegex(ValueError, "symbolic link"):
                rmdsstore.scan(f"{link}/", dry_run=True)

    def test_recycle_purge_preserves_nested_mount_and_ancestors(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            ancestor = recycle / "nested"
            mounted = ancestor / "mounted"
            mounted.mkdir(parents=True)
            protected = mounted / "important.txt"
            protected.write_text("keep", encoding="utf-8")
            ordinary = ancestor / "ordinary.txt"
            ordinary.write_text("remove", encoding="utf-8")
            sibling = recycle / "ordinary-tree"
            sibling.mkdir()
            (sibling / "item").write_text("remove", encoding="utf-8")

            mounted_ino = mounted.stat().st_ino
            mounted_dev = mounted.stat().st_dev + 1
            real_scandir = rmdsstore.os.scandir
            real_stat = rmdsstore.os.stat

            def with_foreign_dev(st_res: os.stat_result) -> os.stat_result:
                if st_res.st_ino == mounted_ino:
                    vals = list(st_res)
                    vals[stat.ST_DEV] = mounted_dev
                    return os.stat_result(vals)
                return st_res

            class ForeignEntry:
                def __init__(self, inner: os.DirEntry[str]) -> None:
                    self._inner = inner
                    self.name = inner.name
                    self.path = inner.path

                def stat(self, *, follow_symlinks: bool = True) -> os.stat_result:
                    return with_foreign_dev(self._inner.stat(follow_symlinks=follow_symlinks))

                def __getattr__(self, attr: str):
                    return getattr(self._inner, attr)

            class ScopedScandir:
                def __init__(self, target) -> None:
                    self._cm = real_scandir(target)
                    self._it = None

                def __iter__(self):
                    if self._it is None:
                        self._it = iter([ForeignEntry(e) for e in self._cm.__enter__()])
                    return self._it

                def __next__(self):
                    return next(self.__iter__())

                def __enter__(self):
                    self.__iter__()
                    return self

                def __exit__(self, *exc):
                    return self._cm.__exit__(*exc)

            def guarded_scandir(path):
                if isinstance(path, int):
                    self.assertNotEqual(rmdsstore.os.fstat(path).st_ino, mounted_ino,
                                        "entered nested mount")
                else:
                    self.assertNotEqual(pathlib.Path(path), mounted, "entered nested mount")
                return ScopedScandir(path)

            def foreign_stat(path, *, dir_fd=None, follow_symlinks: bool = True):
                return with_foreign_dev(real_stat(path, dir_fd=dir_fd, follow_symlinks=follow_symlinks))

            with mock.patch.object(rmdsstore.os, "stat", side_effect=foreign_stat), \
                    mock.patch.object(rmdsstore.os, "scandir", side_effect=guarded_scandir):
                dry = rmdsstore.scan(str(root), dry_run=True, purge_recycle_bins=True)
                self.assertTrue(ordinary.exists())
                self.assertTrue(sibling.exists())
                actual = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(dry, actual)
            self.assertEqual(actual.removed, 2)
            self.assertEqual(actual.skipped_mounts, 1)
            self.assertEqual(actual.failures, 0)
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")
            self.assertTrue(ancestor.exists())
            self.assertTrue(recycle.exists())
            self.assertFalse(ordinary.exists())
            self.assertFalse(sibling.exists())

    def test_recycle_purge_unlinks_symlinks_without_entering_targets(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            target = root / "target"
            target.mkdir()
            protected = target / "important.txt"
            protected.write_text("keep", encoding="utf-8")
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            (recycle / "link").symlink_to(target, target_is_directory=True)
            (recycle / "dangling").symlink_to(root / "absent")
            (recycle / "cycle").symlink_to(recycle, target_is_directory=True)

            dry = rmdsstore.scan(str(root), dry_run=True, purge_recycle_bins=True)
            self.assertTrue((recycle / "link").is_symlink())
            actual = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(dry, actual)
            self.assertEqual(actual.removed, 1)
            self.assertFalse(recycle.exists())
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")

    def test_recycle_purge_deletion_error_is_failure_and_keeps_ancestors(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            blocked = recycle / "{blocked}"
            blocked.write_text("keep", encoding="utf-8")
            ordinary = recycle / "ordinary"
            ordinary.write_text("remove", encoding="utf-8")
            real_unlink = rmdsstore.os.unlink

            def unlink(path: str, *, dir_fd=None) -> None:
                if path == blocked.name:
                    raise PermissionError(errno.EACCES, "denied {oops}", path)
                real_unlink(path, dir_fd=dir_fd)

            with mock.patch.object(rmdsstore.os, "unlink", side_effect=unlink):
                result = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(result.failures, 1)
            self.assertEqual(result.skipped_unreadable, 0)
            self.assertEqual(result.removed, 1)
            self.assertTrue(blocked.exists())
            self.assertFalse(ordinary.exists())

    def test_recycle_purge_scan_error_has_dry_run_parity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            real_scandir = rmdsstore.os.scandir

            def scandir(path):
                if isinstance(path, int) and rmdsstore.os.fstat(path).st_ino == recycle.stat().st_ino:
                    raise OSError(errno.EIO, "I/O error", str(recycle))
                return real_scandir(path)

            with mock.patch.object(rmdsstore.os, "scandir", side_effect=scandir):
                dry = rmdsstore.scan(str(root), dry_run=True, purge_recycle_bins=True)
                actual = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(dry, actual)
            self.assertEqual(actual.failures, 1)
            self.assertEqual(actual.removed, 0)
            self.assertTrue(recycle.exists())

    def test_recycle_bin_symlink_is_unlinked_without_purging_target(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            target = root / "target"
            target.mkdir()
            protected = target / "important.txt"
            protected.write_text("keep", encoding="utf-8")
            recycle = root / "$RECYCLE.BIN"
            recycle.symlink_to(target, target_is_directory=True)

            result = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(result.removed, 1)
            self.assertEqual(result.failures, 0)
            self.assertFalse(recycle.is_symlink())
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")

    def test_recycle_purge_rmdir_failure_reports_partial_removals(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            ordinary = recycle / "ordinary"
            ordinary.write_text("remove", encoding="utf-8")

            with mock.patch.object(
                rmdsstore.os, "rmdir", side_effect=PermissionError(errno.EACCES, "denied")
            ):
                result = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(result.failures, 1)
            self.assertEqual(result.removed, 1)
            self.assertTrue(recycle.exists())
            self.assertFalse(ordinary.exists())

    def test_invalid_root_is_an_error(self) -> None:
        self.assertEqual(rmdsstore.main(["/definitely-not-a-real-leos-root"]), 2)

    def test_recycle_purge_directory_swap_never_enters_symlink_target(self) -> None:
        for dry_run in (True, False):
            with self.subTest(dry_run=dry_run), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                recycle = root / "$RECYCLE.BIN"
                victim = recycle / "nested"
                victim.mkdir(parents=True)
                outside = root / "outside"
                outside.mkdir()
                protected = outside / "important.txt"
                protected.write_text("keep", encoding="utf-8")
                real_open = rmdsstore.os.open
                swapped = False

                # The closure is only called inside this iteration's mock.patch
                # block, so reading the loop variables late is intended (B023).
                def swapping_open(path, flags, mode=0o777, *, dir_fd=None):
                    nonlocal swapped
                    if path == "nested" and dir_fd is not None and not swapped:
                        swapped = True
                        victim.rename(recycle / "moved")  # noqa: B023
                        victim.symlink_to(outside, target_is_directory=True)  # noqa: B023
                    return real_open(path, flags, mode, dir_fd=dir_fd)  # noqa: B023

                with mock.patch.object(rmdsstore.os, "open", side_effect=swapping_open):
                    result = rmdsstore.scan(str(root), dry_run=dry_run, purge_recycle_bins=True)

                self.assertTrue(swapped)
                self.assertEqual(result.failures, 1)
                self.assertEqual(result.removed, 0)
                self.assertEqual(protected.read_text(encoding="utf-8"), "keep")
                self.assertTrue(recycle.exists())

    def test_recycle_purge_without_descriptor_support_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            protected = recycle / "item"
            protected.write_text("keep", encoding="utf-8")
            with mock.patch.object(rmdsstore, "_FD_PURGE_SUPPORTED", False):
                result = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)
            self.assertEqual(result.failures, 1)
            self.assertEqual(result.removed, 0)
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")

    def test_recycle_purge_rejects_different_directory_inode_after_open(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            victim = recycle / "nested"
            victim.mkdir(parents=True)
            real_open = rmdsstore.os.open
            swapped = False

            def swapping_open(path, flags, mode=0o777, *, dir_fd=None):
                nonlocal swapped
                if path == "nested" and dir_fd is not None and not swapped:
                    swapped = True
                    victim.rename(recycle / "moved")
                    victim.mkdir()
                    (victim / "replacement").write_text("keep", encoding="utf-8")
                return real_open(path, flags, mode, dir_fd=dir_fd)

            with mock.patch.object(rmdsstore.os, "open", side_effect=swapping_open):
                result = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertTrue(swapped)
            self.assertEqual(result.failures, 1)
            self.assertEqual(result.removed, 0)
            self.assertEqual((victim / "replacement").read_text(encoding="utf-8"), "keep")

    def test_linux_same_device_bind_mount_with_escaped_path_is_preserved(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            mounted = recycle / "nested" / "bound space\ttab\nline\\040"
            mounted.mkdir(parents=True)
            protected = mounted / "important.txt"
            protected.write_text("keep", encoding="utf-8")
            ordinary = recycle / "ordinary"
            ordinary.write_text("remove", encoding="utf-8")
            self.assertEqual(mounted.stat().st_dev, recycle.stat().st_dev)
            escaped = str(mounted.resolve()).replace("\\", r"\134").replace(" ", r"\040")
            escaped = escaped.replace("\t", r"\011").replace("\n", r"\012")
            table = f"41 20 8:1 /source {escaped} rw,relatime shared:1 - ext4 /dev/sda rw\n"

            with mock.patch.object(rmdsstore.sys, "platform", "linux"), mock.patch.object(
                rmdsstore, "open", mock.mock_open(read_data=table), create=True
            ), mock.patch.object(rmdsstore.os.path, "ismount", return_value=False):
                dry = rmdsstore.scan(str(root), dry_run=True, purge_recycle_bins=True)
                self.assertTrue(ordinary.exists())
                actual = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(dry, actual)
            self.assertEqual(actual.skipped_mounts, 1)
            self.assertEqual(actual.removed, 1)
            self.assertEqual(actual.failures, 0)
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")
            self.assertTrue(mounted.parent.exists())
            self.assertTrue(recycle.exists())
            self.assertFalse(ordinary.exists())

    def test_linux_bind_mount_pruned_in_normal_scan_and_explicit_root_allowed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            mounted = root / "bound"
            mounted.mkdir()
            metadata = mounted / ".DS_Store"
            metadata.write_text("metadata", encoding="utf-8")
            table = f"41 20 8:1 /source {mounted.resolve()} rw - ext4 /dev/sda rw\n"
            with mock.patch.object(rmdsstore.sys, "platform", "linux"), mock.patch.object(
                rmdsstore, "open", mock.mock_open(read_data=table), create=True
            ), mock.patch.object(rmdsstore.os.path, "ismount", return_value=False):
                skipped = rmdsstore.scan(str(root), dry_run=False)
                self.assertTrue(metadata.exists())
                explicit = rmdsstore.scan(str(mounted), dry_run=False)
            self.assertEqual(skipped.skipped_mounts, 1)
            self.assertEqual(skipped.removed, 0)
            self.assertEqual(explicit.removed, 1)
            self.assertFalse(metadata.exists())

    def test_linux_unreadable_mountinfo_fails_before_any_deletions(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            protected = recycle / "important.txt"
            protected.write_text("keep", encoding="utf-8")
            metadata = root / ".DS_Store"
            metadata.write_text("metadata", encoding="utf-8")
            with mock.patch.object(rmdsstore.sys, "platform", "linux"), mock.patch.object(
                rmdsstore, "open", side_effect=PermissionError(errno.EACCES, "denied"), create=True
            ), mock.patch.object(rmdsstore, "sys", wraps=rmdsstore.sys):
                buf = io.StringIO()
                with mock.patch.object(rmdsstore.sys, "stdout", buf):
                    dry = rmdsstore.scan(str(root), dry_run=True, purge_recycle_bins=True)
                    actual = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)
            self.assertIn("Could not read Linux mount table", buf.getvalue())
            self.assertEqual(dry, actual)
            self.assertEqual(actual.failures, 1)
            self.assertEqual(actual.removed, 0)
            self.assertTrue(metadata.exists())
            self.assertEqual(protected.read_text(encoding="utf-8"), "keep")

    def test_cloud_storage_and_duck_directories_are_scanned(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            cloud = root / "Library" / "CloudStorage"
            duck = root / "remote.duck"
            cloud.mkdir(parents=True)
            duck.mkdir()
            (cloud / ".DS_Store").write_text("metadata", encoding="utf-8")
            (duck / ".DS_Store").write_text("metadata", encoding="utf-8")

            result = rmdsstore.scan(str(root), dry_run=False)

            self.assertEqual(result.removed, 2)
            self.assertFalse((cloud / ".DS_Store").exists())
            self.assertFalse((duck / ".DS_Store").exists())

    def test_nested_mount_is_pruned_but_explicit_mount_root_is_scanned(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            mounted = root / "mounted"
            mounted.mkdir()
            metadata = mounted / ".DS_Store"
            metadata.write_text("metadata", encoding="utf-8")

            mounted_ino = mounted.stat().st_ino
            metadata_ino = metadata.stat().st_ino
            foreign_dev = mounted.stat().st_dev + 1
            real_stat = rmdsstore.os.stat

            def foreign_stat(path, *, dir_fd=None, follow_symlinks: bool = True):
                st_res = real_stat(path, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
                if st_res.st_ino in (mounted_ino, metadata_ino):
                    vals = list(st_res)
                    vals[stat.ST_DEV] = foreign_dev
                    return os.stat_result(vals)
                return st_res

            with mock.patch.object(rmdsstore.sys, "platform", "darwin"), \
                    mock.patch.object(rmdsstore.os, "stat", side_effect=foreign_stat), \
                    mock.patch.object(rmdsstore.os.path, "ismount", side_effect=AssertionError("ismount called")), \
                    mock.patch.object(rmdsstore.os.path, "realpath", side_effect=AssertionError("realpath called")):
                parent_result = rmdsstore.scan(str(root), dry_run=False)
                mount_result = rmdsstore.scan(str(mounted), dry_run=False)

            self.assertEqual(parent_result.skipped_mounts, 1)
            self.assertEqual(mount_result.removed, 1)
            self.assertFalse(metadata.exists())

    def test_default_roots_include_data_and_each_mounted_volume(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory)
            data = base / "Data"
            volumes = base / "Volumes"
            external = volumes / "External"
            ordinary = volumes / "Ordinary"
            data.mkdir()
            external.mkdir(parents=True)
            ordinary.mkdir()
            (volumes / "Link").symlink_to(external, target_is_directory=True)

            with mock.patch.object(
                rmdsstore.os.path,
                "ismount",
                side_effect=lambda path: pathlib.Path(path) == external,
            ):
                roots = rmdsstore.discover_default_roots(str(data), str(volumes))

            self.assertEqual(roots, [str(data), str(external)])

    def test_multiple_roots_are_deduplicated_and_aggregated(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / ".DS_Store").write_text("metadata", encoding="utf-8")

            status = rmdsstore.main(["--dry-run", str(root), f"{root}/"])

            self.assertEqual(status, 0)
            self.assertTrue((root / ".DS_Store").exists())

    def test_default_discovery_errors_are_reported(self) -> None:
        with mock.patch.object(
            rmdsstore, "discover_default_roots", side_effect=PermissionError("denied")
        ):
            status = rmdsstore.main([])

        self.assertEqual(status, 2)

    def test_genuine_walk_errors_are_reported_as_failures(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            def failing_walk(*_args: object, **kwargs: object) -> list[object]:
                onerror = kwargs["onerror"]
                assert callable(onerror)
                onerror(OSError(errno.EIO, "I/O error", directory))
                return []

            with mock.patch.object(rmdsstore.os, "walk", side_effect=failing_walk):
                result = rmdsstore.scan(directory, dry_run=True)
            self.assertEqual(result.failures, 1)
            self.assertEqual(result.skipped_unreadable, 0)

    def test_permission_denied_walk_is_skipped_not_failed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            def denied_walk(*_args: object, **kwargs: object) -> list[object]:
                onerror = kwargs["onerror"]
                assert callable(onerror)
                onerror(PermissionError(errno.EACCES, "Permission denied", directory + "/Protected"))
                return []

            with mock.patch.object(rmdsstore.os, "walk", side_effect=denied_walk):
                result = rmdsstore.scan(directory, dry_run=True)
            self.assertEqual(result.failures, 0)
            self.assertEqual(result.skipped_unreadable, 1)

    def test_permission_denied_run_exits_zero(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            def denied_walk(*_args: object, **kwargs: object) -> list[object]:
                onerror = kwargs["onerror"]
                assert callable(onerror)
                onerror(PermissionError(errno.EPERM, "Operation not permitted", directory))
                return []

            with mock.patch.object(rmdsstore.os, "walk", side_effect=denied_walk):
                status = rmdsstore.main([directory])
            self.assertEqual(status, 0)

    def test_remove_permission_error_is_failure_and_brace_safe(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            braced = root / "{weird}"
            braced.mkdir()
            (braced / ".DS_Store").write_text("x", encoding="utf-8")

            def denied_remove(path: str, *a: object, **k: object) -> None:
                raise PermissionError(errno.EACCES, "denied {oops}", path)

            with mock.patch.object(rmdsstore.os, "remove", side_effect=denied_remove):
                result = rmdsstore.scan(str(root), dry_run=False)
            # A found-but-undeletable metadata file is a real failure, not a
            # skip, and braces in the path/error must not crash progress().
            self.assertEqual(result.failures, 1)
            self.assertEqual(result.skipped_unreadable, 0)

    def test_walk_errors_with_braces_do_not_crash(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            def brace_walk(*_args: object, **kwargs: object) -> list[object]:
                onerror = kwargs["onerror"]
                assert callable(onerror)
                onerror(PermissionError(errno.EACCES, "denied {oops}", directory + "/{weird}"))
                return []

            with mock.patch.object(rmdsstore.os, "walk", side_effect=brace_walk):
                result = rmdsstore.scan(directory, dry_run=True)
            # Permission-denied is skipped, not failed; braces in the error text
            # and path must not crash progress()'s str.format template.
            self.assertEqual(result.skipped_unreadable, 1)
            self.assertEqual(result.failures, 0)

    def test_nontty_skips_inline_progress_and_keeps_long_lines_untruncated(self) -> None:
        buf = io.StringIO()
        long_path = "/tmp/root/" + ("segment/" * 15) + ".DS_Store"
        with mock.patch.object(rmdsstore.sys, "stdout", buf):
            rmdsstore.progress("/tmp/root/dir", "/tmp/root")
            self.assertEqual(buf.getvalue(), "")
            rmdsstore.progress(long_path, "/tmp/root", prefix="Removing ", suffix="...", newline=True)
        out = buf.getvalue()
        self.assertTrue(out.startswith("Removing "))
        self.assertTrue(out.endswith(".DS_Store...\n"))
        self.assertGreater(len(out), 100)

    def test_tty_progress_throttles_sanitizes_bidi_and_fits_cjk_display_width(self) -> None:
        class FakeTty(io.StringIO):
            def isatty(self) -> bool:
                return True

        buf = FakeTty()
        rmdsstore._last_progress_at = 0.0
        timestamps = iter([1.00, 1.01, 1.10])
        with mock.patch.object(rmdsstore.sys, "stdout", buf), \
                mock.patch.object(rmdsstore.time, "monotonic", side_effect=lambda: next(timestamps)), \
                mock.patch.object(rmdsstore, "_term_width", return_value=24):
            rmdsstore.progress("/r/日本語テスト\u202e\x1b[31m", "/r")
            rmdsstore.progress("/r/throttled", "/r")
            rmdsstore.progress("/r/plain", "/r")
        ticks = buf.getvalue().split("\r")[:-1]
        self.assertEqual(len(ticks), 2)
        self.assertIn("日本語", ticks[0])
        self.assertNotIn("\u202e", ticks[0])
        self.assertNotIn("\x1b", ticks[0])
        self.assertLessEqual(rmdsstore._display_width(ticks[0]), 24)

    def test_discover_default_roots_skips_readonly_and_per_entry_oserror(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory)
            data = base / "Data"
            volumes = base / "Volumes"
            rw_vol = volumes / "Writable"
            ro_vol = volumes / "ReadOnly"
            bad_vol = volumes / "Offline"
            for d in (data, rw_vol, ro_vol, bad_vol):
                d.mkdir(parents=True)

            st_rdonly = getattr(rmdsstore.os, "ST_RDONLY", 1)

            def fake_statvfs(p: str):
                res = mock.MagicMock()
                res.f_flag = st_rdonly if pathlib.Path(p) == ro_vol else 0
                return res

            real_ismount = rmdsstore.os.path.ismount

            def fake_ismount(p: str) -> bool:
                if pathlib.Path(p) == bad_vol:
                    raise OSError(errno.ENXIO, "Device not configured", p)
                if pathlib.Path(p) in (rw_vol, ro_vol):
                    return True
                return real_ismount(p)

            with mock.patch.object(rmdsstore.os, "statvfs", side_effect=fake_statvfs, create=True), \
                    mock.patch.object(rmdsstore.os.path, "ismount", side_effect=fake_ismount):
                roots = rmdsstore.discover_default_roots(str(data), str(volumes))

            self.assertEqual(roots, [str(data), str(rw_vol)])

    def test_purge_entry_continues_past_child_oserror_and_handles_recursion_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            recycle = root / "$RECYCLE.BIN"
            recycle.mkdir()
            (recycle / "vanished").write_text("x", encoding="utf-8")
            survivor = recycle / "survivor"
            survivor.write_text("remove", encoding="utf-8")

            real_scandir = rmdsstore.os.scandir

            class ProxyEntry:
                def __init__(self, inner):
                    self._inner = inner
                    self.name = inner.name
                    self.path = inner.path

                def stat(self, *, follow_symlinks: bool = True):
                    if self.name == "vanished":
                        raise FileNotFoundError(errno.ENOENT, "No such file", self.name)
                    return self._inner.stat(follow_symlinks=follow_symlinks)

                def __getattr__(self, attr: str):
                    return getattr(self._inner, attr)

            class ProxyScandir:
                def __init__(self, arg):
                    self._cm = real_scandir(arg)
                    self._it = None

                def __iter__(self):
                    if self._it is None:
                        self._it = iter([ProxyEntry(e) for e in self._cm.__enter__()])
                    return self._it

                def __next__(self):
                    return next(self.__iter__())

                def __enter__(self):
                    self.__iter__()
                    return self

                def __exit__(self, *exc):
                    return self._cm.__exit__(*exc)

            with mock.patch.object(rmdsstore.os, "scandir", side_effect=ProxyScandir):
                res = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)

            self.assertEqual(res.failures, 1)
            self.assertFalse(survivor.exists())

            nested = recycle / "deep"
            nested.mkdir(exist_ok=True)
            (nested / "leaf").write_text("keep", encoding="utf-8")
            real_req = rmdsstore._require_same_entry

            def recurse_boom(observed, current, path):
                if path.endswith("/deep"):
                    raise RecursionError("maximum recursion depth exceeded")
                return real_req(observed, current, path)

            with mock.patch.object(rmdsstore, "_require_same_entry", side_effect=recurse_boom):
                rec_res = rmdsstore.scan(str(root), dry_run=False, purge_recycle_bins=True)
            self.assertGreaterEqual(rec_res.failures, 1)
            self.assertTrue((nested / "leaf").exists())


if __name__ == "__main__":
    unittest.main()
