#!/usr/bin/env python3
"""Remove Finder/Windows metadata files from an explicitly chosen tree.

The script is intentionally usable without the zsh profile.  It never follows
symlinks, will not descend into mounted filesystems below the chosen root, and
returns a non-zero status when the requested root is invalid or a deletion
fails.  Directories that cannot be *entered* (e.g. macOS TCC/SIP-protected
paths, which stay unreadable even under sudo) are skipped rather than counted as
failures, so a clean sweep still exits 0; a metadata file that is found but
cannot be deleted still counts as a failure.  Use --dry-run to inspect scope
before deleting anything.
Linux mount boundaries include same-device bind mounts from /proc/self/mountinfo;
if that table cannot be read, scanning fails closed before deleting anything.
"""

from __future__ import annotations

import argparse
import errno
import os
import re
import shutil
import stat
import sys
import time
import unicodedata
from dataclasses import dataclass

METADATA_FILES = {".DS_Store", "Thumbs.db", "desktop.ini"}
RECYCLE_BIN = "$RECYCLE.BIN"
MACOS_DATA_ROOT = "/System/Volumes/Data"
MACOS_VOLUMES_ROOT = "/Volumes"
_PROGRESS_INTERVAL_SEC = 0.05
_last_progress_at = 0.0


@dataclass
class Result:
    removed: int = 0
    failures: int = 0
    skipped_mounts: int = 0
    skipped_unreadable: int = 0

    def add(self, other: Result) -> None:
        self.removed += other.removed
        self.failures += other.failures
        self.skipped_mounts += other.skipped_mounts
        self.skipped_unreadable += other.skipped_unreadable


def _term_width() -> int:
    return shutil.get_terminal_size((80, 24)).columns


def _sanitize_text(text: str) -> str:
    return "".join(
        "?" if unicodedata.category(ch) in ("Cc", "Cf", "Cs") else ch
        for ch in text
    )


def _char_display_width(ch: str) -> int:
    category = unicodedata.category(ch)
    if category in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def _display_width(text: str) -> int:
    return sum(_char_display_width(ch) for ch in text)


def _truncate_display_width(text: str, max_cols: int) -> tuple[str, int]:
    used = 0
    out: list[str] = []
    for ch in text:
        w = _char_display_width(ch)
        if used + w > max_cols:
            break
        out.append(ch)
        used += w
    return "".join(out), used


def _display_path(path: str, root: str) -> str:
    sanitized = _sanitize_text(path)
    sanitized_root = _sanitize_text(root)
    if sanitized.startswith(sanitized_root):
        return sanitized[len(sanitized_root) :].lstrip(os.sep) or "."
    return sanitized


def _emit_line(message: str) -> None:
    global _last_progress_at
    _last_progress_at = 0.0
    sys.stdout.write(message + "\n")
    sys.stdout.flush()


def progress(
    path: str,
    root: str,
    prompt: str = "Scanning: {}...",
    newline: bool = False,
    *,
    prefix: str | None = None,
    suffix: str = "...",
) -> None:
    global _last_progress_at
    rendered = _display_path(path, root)
    if prefix is None:
        if "{}" in prompt:
            head, tail = prompt.split("{}", 1)
        else:
            head, tail = prompt, ""
    else:
        head, tail = prefix, suffix

    if newline:
        _emit_line(f"{head}{rendered}{tail}")
        return

    isatty = getattr(sys.stdout, "isatty", None)
    if not (callable(isatty) and isatty()):
        return
    now = time.monotonic()
    if now - _last_progress_at < _PROGRESS_INTERVAL_SEC:
        return
    _last_progress_at = now

    width = max(1, _term_width())
    overhead = _display_width(head) + _display_width(tail)
    allowed = max(0, width - overhead)
    clipped, clipped_cols = _truncate_display_width(rendered, allowed)
    line = f"{head}{clipped}{tail}"
    line_cols = _display_width(line) if allowed == 0 else overhead + clipped_cols
    if line_cols > width:
        line, line_cols = _truncate_display_width(line, width)
    sys.stdout.write(line + (" " * max(0, width - line_cols)) + "\r")
    sys.stdout.flush()


def _linux_mount_points() -> set[str]:
    """Read this process's mount namespace, including same-device bind mounts."""
    if not sys.platform.startswith("linux"):
        return set()
    mount_points = set()
    with open("/proc/self/mountinfo", encoding="utf-8", errors="surrogateescape") as table:
        for line in table:
            fields = line.split()
            if len(fields) < 10 or "-" not in fields[6:]:
                raise OSError(errno.EINVAL, "Malformed Linux mount table", "/proc/self/mountinfo")
            # mountinfo escapes whitespace and backslashes as octal sequences.
            # Decode once: a literal '\\040' is encoded '\\134040', not a space.
            decoded = re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), fields[4])
            mount_points.add(os.path.normpath(decoded))
    if not mount_points:
        raise OSError(errno.EINVAL, "Empty Linux mount table", "/proc/self/mountinfo")
    return mount_points


def _is_mount_boundary(
    path: str,
    mount_points: set[str],
    root_dev: int | None = None,
    entry_stat: os.stat_result | None = None,
) -> bool:
    if entry_stat is None:
        try:
            entry_stat = os.stat(path, follow_symlinks=False)
        except OSError:
            return False
    # A link to a mount is still a link, not another filesystem to traverse.
    if stat.S_ISLNK(entry_stat.st_mode):
        return False
    if root_dev is not None:
        if entry_stat.st_dev != root_dev:
            return True
        return bool(mount_points) and os.path.realpath(path) in mount_points
    return os.path.ismount(path) or (
        bool(mount_points) and os.path.realpath(path) in mount_points
    )


def remove_path(
    path: str, root: str, dry_run: bool, result: Result, is_dir: bool,
    mount_points: set[str] | None = None,
) -> None:
    if is_dir:
        _, removed = _purge_tree(path, root, dry_run, result, mount_points)
        result.removed += removed
        return
    verb = "Would remove " if dry_run else "Removing "
    progress(path, root, prefix=verb, suffix="...", newline=True)
    if dry_run:
        result.removed += 1
        return
    try:
        os.remove(path)
        result.removed += 1
    except OSError as error:
        # A metadata file we found but cannot delete (permission, immutable flag,
        # I/O) is a genuine failure the caller should see — unlike a directory we
        # could not even enter (handled in walk_error).
        result.failures += 1
        detail = _sanitize_text(str(error))
        progress(path, root, prefix="Could not remove (", suffix=f"): {detail}", newline=True)


# Check capabilities once: unsupported platforms fail closed rather than falling
# back to path-based recursive deletion. Python 3.9+ on macOS/Linux provides
# these APIs. Keeping the check separate also lets tests simulate unavailable
# descriptor support without executing an unsafe fallback.
_FD_PURGE_SUPPORTED = (
    hasattr(os, "O_DIRECTORY")
    and hasattr(os, "O_NOFOLLOW")
    and all(fn in os.supports_dir_fd for fn in (os.open, os.stat, os.unlink, os.rmdir))
    and os.scandir in os.supports_fd
    and os.stat in os.supports_follow_symlinks
)


def _same_entry(left: os.stat_result, right: os.stat_result) -> bool:
    return (left.st_dev, left.st_ino, left.st_mode) == (right.st_dev, right.st_ino, right.st_mode)


def _require_same_entry(observed: os.stat_result, current: os.stat_result, path: str) -> None:
    if not _same_entry(observed, current):
        raise OSError(errno.ESTALE, "Entry changed during recycle-bin purge", path)


def _open_purge_directory(name: str, parent_fd: int | None, observed: os.stat_result, path: str) -> int:
    descriptor = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
    try:
        _require_same_entry(observed, os.fstat(descriptor), path)
    except BaseException:
        os.close(descriptor)
        raise
    return descriptor


def _purge_error(path: str, root: str, result: Result, error: BaseException) -> None:
    result.failures += 1
    detail = _sanitize_text(str(error))
    progress(path, root, prefix="Could not remove (", suffix=f"): {detail}", newline=True)


def _purge_mount(path: str, root: str, result: Result) -> None:
    result.skipped_mounts += 1
    progress(path, root, prefix="Skipping mounted filesystem ", suffix="...", newline=True)


def _purge_tree(
    path: str, root: str, dry_run: bool, result: Result, mount_points: set[str] | None = None,
) -> tuple[bool, int]:
    """Anchor the purge to the selected root, opening each parent without links."""
    parent_fd = None
    try:
        if not _FD_PURGE_SUPPORTED:
            raise OSError(errno.ENOTSUP, "Safe descriptor-relative recycle purge is unavailable", path)
        if mount_points is None:
            mount_points = _linux_mount_points()
        relative = os.path.relpath(path, root)
        parts = relative.split(os.sep)
        if relative == "." or ".." in parts:
            raise OSError(errno.EINVAL, "Recycle bin must be below the scan root", path)
        observed = os.stat(root, follow_symlinks=False)
        parent_fd = _open_purge_directory(root, None, observed, root)
        display = root
        for name in parts[:-1]:
            display = os.path.join(display, name)
            parent_dev = os.fstat(parent_fd).st_dev
            observed = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
            if _is_mount_boundary(display, mount_points, root_dev=parent_dev, entry_stat=observed):
                _purge_mount(display, root, result)
                return False, 0
            next_fd = _open_purge_directory(name, parent_fd, observed, display)
            os.close(parent_fd)
            parent_fd = next_fd
        observed = os.stat(parts[-1], dir_fd=parent_fd, follow_symlinks=False)
        return _purge_entry(parts[-1], parent_fd, observed, path, root, dry_run, result, mount_points)
    except OSError as error:
        _purge_error(path, root, result, error)
        return False, 0
    finally:
        if parent_fd is not None:
            os.close(parent_fd)


def _purge_entry(
    name: str, parent_fd: int, observed: os.stat_result, path: str,
    root: str, dry_run: bool, result: Result, mount_points: set[str],
) -> tuple[bool, int]:
    """Purge an anchored entry without following a raced directory replacement.

    A fully removed subtree counts once; a partial purge counts its fully
    removed child subtrees. Dry runs use the identical traversal and accounting.
    Full paths are for display/mount checks only, never traversal or deletion.
    """
    removed = 0
    directory_fd = None
    try:
        _require_same_entry(observed, os.stat(name, dir_fd=parent_fd, follow_symlinks=False), path)
        parent_dev = os.fstat(parent_fd).st_dev
        if _is_mount_boundary(path, mount_points, root_dev=parent_dev, entry_stat=observed):
            _purge_mount(path, root, result)
            return False, 0
        is_directory = stat.S_ISDIR(observed.st_mode)
        if is_directory:
            directory_fd = _open_purge_directory(name, parent_fd, observed, path)
            # The opened descriptor and the parent's entry must still identify
            # the same directory before enumerating it.
            _require_same_entry(observed, os.stat(name, dir_fd=parent_fd, follow_symlinks=False), path)
            children: list[tuple[str, os.stat_result]] = []
            complete = True
            with os.scandir(directory_fd) as entries:
                for entry in entries:
                    try:
                        children.append((entry.name, entry.stat(follow_symlinks=False)))
                    except OSError as child_error:
                        _purge_error(os.path.join(path, entry.name), root, result, child_error)
                        complete = False
            for child_name, child_stat in children:
                child_complete, child_removed = _purge_entry(
                    child_name, directory_fd, child_stat, os.path.join(path, child_name),
                    root, dry_run, result, mount_points,
                )
                complete = child_complete and complete
                removed += child_removed
            if not complete:
                return False, removed
        _require_same_entry(observed, os.stat(name, dir_fd=parent_fd, follow_symlinks=False), path)
        verb = "Would remove " if dry_run else "Removing "
        progress(path, root, prefix=verb, suffix="...", newline=True)
        if not dry_run:
            if is_directory:
                os.rmdir(name, dir_fd=parent_fd)
            else:
                os.unlink(name, dir_fd=parent_fd)
        return True, 1
    except (OSError, RecursionError) as error:
        _purge_error(path, root, result, error)
        return False, removed
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def _directory_key(path: str) -> tuple[int, int]:
    st = os.stat(path, follow_symlinks=False)
    return st.st_dev, st.st_ino


def unique_roots(roots: list[str]) -> list[str]:
    """Return existing directory roots once, preserving their requested order."""
    unique = []
    seen: set[tuple[int, int]] = set()
    for root in roots:
        normalized = os.path.abspath(os.path.normpath(root))
        if os.path.islink(normalized) or not os.path.isdir(normalized):
            # Keep invalid roots so scan() can report the existing precise error.
            unique.append(normalized)
            continue
        try:
            key = _directory_key(normalized)
        except OSError:
            # Preserve a raced or inaccessible root for scan() to diagnose.
            unique.append(normalized)
            continue
        if key not in seen:
            seen.add(key)
            unique.append(normalized)
    return unique


def _is_readonly_fs(path: str) -> bool:
    st_rdonly = getattr(os, "ST_RDONLY", 0)
    if not st_rdonly or not hasattr(os, "statvfs"):
        return False
    try:
        return bool(os.statvfs(path).f_flag & st_rdonly)
    except OSError:
        return False


def discover_default_roots(
    data_root: str = MACOS_DATA_ROOT, volumes_root: str = MACOS_VOLUMES_ROOT
) -> list[str]:
    """Find writable macOS data and separately mounted volumes."""
    roots = []
    if os.path.isdir(data_root) and not os.path.islink(data_root) and not _is_readonly_fs(data_root):
        roots.append(data_root)

    entries = []
    if os.path.isdir(volumes_root):
        with os.scandir(volumes_root) as volume_entries:
            entries = sorted(volume_entries, key=lambda entry: entry.name)
    for entry in entries:
        try:
            if (
                entry.is_dir(follow_symlinks=False)
                and not entry.is_symlink()
                and os.path.ismount(entry.path)
                and not _is_readonly_fs(entry.path)
            ):
                roots.append(entry.path)
        except OSError:
            continue
    return unique_roots(roots)


def scan(root: str, dry_run: bool, purge_recycle_bins: bool = False) -> Result:
    root = os.path.abspath(os.path.normpath(root))
    if os.path.islink(root):
        raise ValueError(f"Scan root must not be a symbolic link: {root}")
    if not os.path.isdir(root):
        raise ValueError(f"Not a readable directory: {root}")
    try:
        root_dev = os.stat(root, follow_symlinks=False).st_dev
    except OSError as error:
        raise ValueError(f"Not a readable directory: {root}") from error

    result = Result()

    try:
        all_mounts = _linux_mount_points()
    except OSError as error:
        result.failures += 1
        detail = _sanitize_text(str(error))
        mount_path = error.filename or "/proc/self/mountinfo"
        progress(mount_path, root, prefix="Could not read Linux mount table (", suffix=f"): {detail}", newline=True)
        return result

    if all_mounts:
        real_root = os.path.realpath(root)
        real_prefix = real_root if real_root == os.sep else real_root + os.sep
        mount_points = {mp for mp in all_mounts if mp.startswith(real_prefix)}
    else:
        mount_points = set()

    def walk_error(error: OSError) -> None:
        failed_path = error.filename or root
        detail = _sanitize_text(str(error))
        if getattr(error, "errno", None) in (errno.EACCES, errno.EPERM):
            # macOS TCC/SIP blocks traversal of protected trees (Mail, Photos,
            # ...) even under sudo. That is "nothing to clean here", not a
            # deletion failure, so a clean sweep still exits 0.
            result.skipped_unreadable += 1
            progress(failed_path, root, prefix="Skipping unreadable (", suffix=f"): {detail}", newline=True)
            return
        result.failures += 1
        progress(failed_path, root, prefix="Could not scan (", suffix=f"): {detail}", newline=True)

    for current_root, dirs, files in os.walk(
        root, topdown=True, onerror=walk_error, followlinks=False
    ):
        progress(current_root, root)
        retained_dirs = []
        for name in dirs:
            candidate = os.path.join(current_root, name)
            if _is_mount_boundary(candidate, mount_points, root_dev=root_dev):
                _purge_mount(candidate, root, result)
                continue
            if name == RECYCLE_BIN:
                if purge_recycle_bins:
                    remove_path(candidate, root, dry_run, result, is_dir=True, mount_points=mount_points)
                continue
            retained_dirs.append(name)
        dirs[:] = retained_dirs

        for name in files:
            if name in METADATA_FILES:
                candidate = os.path.join(current_root, name)
                if _is_mount_boundary(candidate, mount_points, root_dev=root_dev):
                    _purge_mount(candidate, root, result)
                    continue
                remove_path(candidate, root, dry_run, result, is_dir=False)
    return result


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="report files that would be removed")
    parser.add_argument(
        "--purge-recycle-bins",
        action="store_true",
        help="also remove directories named $RECYCLE.BIN and their contents",
    )
    parser.add_argument(
        "root",
        nargs="*",
        help="directory tree(s) to scan; defaults to macOS data and mounted volumes",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if callable(reconfigure):
            reconfigure(errors="replace")
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        roots = unique_roots(args.root) if args.root else discover_default_roots()
    except OSError as error:
        print(f"ERROR: Could not discover mounted volumes: {error}", file=sys.stderr)
        return 2
    if not roots:
        print("ERROR: No macOS data or mounted-volume roots found.", file=sys.stderr)
        return 2

    result = Result()
    valid_roots = 0
    for root in roots:
        print(
            f'Running rmdsstore on "{root}"{" (dry run)" if args.dry_run else ""}.',
            flush=True,
        )
        try:
            result.add(scan(root, args.dry_run, args.purge_recycle_bins))
            valid_roots += 1
        except ValueError as error:
            result.failures += 1
            print(f"ERROR: {error}", file=sys.stderr)

    print(
        f"\nFinished: {result.removed} item(s) {'would be ' if args.dry_run else ''}removed; "
        f"{result.skipped_mounts} nested mounted filesystem(s) skipped; "
        f"{result.skipped_unreadable} unreadable path(s) skipped; "
        f"{result.failures} failure(s)."
    )
    if not valid_roots:
        return 2
    return 1 if result.failures else 0


if __name__ == "__main__":
    sys.exit(main())
