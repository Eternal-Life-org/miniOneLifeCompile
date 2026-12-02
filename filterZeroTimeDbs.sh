#!/usr/bin/env bash

set -eu

usage() {
    printf 'Usage: %s [SERVER_DB_DIR [--dry-run | --offline [--backup]]]\n' "$0"
    printf 'With no arguments, filters the current directory and keeps the original files.\n'
    printf 'Filters only all-zero time values in mapTime.db and floorTime.db.\n'
    printf 'Stop the server and keep it stopped throughout any run that modifies databases.\n'
}

db_dir=''
dry_run=0
keep_backup=0
offline_confirmed=0

for arg in "$@"; do
    case "$arg" in
        --dry-run) dry_run=1 ;;
        --backup) keep_backup=1 ;;
        --offline) offline_confirmed=1 ;;
        --help|-h) usage; exit 0 ;;
        -*|'') usage >&2; exit 2 ;;
        *)
            if [ -n "$db_dir" ]; then
                usage >&2
                exit 2
            fi
            db_dir=$arg
            ;;
    esac
done

if [ "$#" -eq 0 ]; then
    db_dir='.'
    keep_backup=1
elif [ -z "$db_dir" ]; then
    usage >&2
    exit 2
elif [ "$dry_run" -eq 0 ] && [ "$offline_confirmed" -eq 0 ]; then
    printf 'Refusing to modify databases without --offline after stopping the server.\n' >&2
    exit 2
fi

exec python3 - "$db_dir" "$dry_run" "$keep_backup" <<'PY'
import fcntl
import os
import stat
import struct
import sys
import tempfile
from dataclasses import dataclass
from typing import Optional


HEADER_SIZE = 11
VALUE_SIZE = 8
BLOCK_RECORDS = 65536
SPECS = (("mapTime.db", 16), ("floorTime.db", 8))
RECOVERY_SUFFIXES = (".before-filterzero", ".filterzero-rollback")


@dataclass
class Plan:
    source: str
    key_size: int
    metadata: os.stat_result
    total: int
    dropped: int
    temp: Optional[str] = None

    @property
    def output_size(self):
        return HEADER_SIZE + (self.total - self.dropped) * (self.key_size + VALUE_SIZE)


def metadata_key(metadata, include_ctime=True):
    fields = (metadata.st_dev, metadata.st_ino, metadata.st_size,
              metadata.st_mode, metadata.st_uid, metadata.st_gid, metadata.st_mtime_ns)
    return fields + (metadata.st_ctime_ns,) if include_ctime else fields


def check_unchanged(source, expected, current, include_ctime=True):
    if metadata_key(current, include_ctime) != metadata_key(expected, include_ctime):
        raise ValueError("source changed during filtering: " + source)


def scan(source, key_size, expected, output=None):
    record_size = key_size + VALUE_SIZE
    times = struct.Struct(f"={key_size}xQ")
    total = dropped = 0
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        before = os.fstat(handle.fileno())
        check_unchanged(source, expected, before)
        header = handle.read(HEADER_SIZE)
        if len(header) != HEADER_SIZE or header[:3] != b"Ld2":
            raise ValueError("invalid Ld2 header: " + source)
        sizes = (key_size, VALUE_SIZE)
        if sizes not in (struct.unpack("<II", header[3:]), struct.unpack(">II", header[3:])):
            raise ValueError("unexpected key/value sizes: " + source)
        if (before.st_size - HEADER_SIZE) % record_size:
            raise ValueError("partial trailing record: " + source)
        if output is not None:
            output.write(header)

        while True:
            block = handle.read(record_size * BLOCK_RECORDS)
            if not block:
                break
            if len(block) % record_size:
                raise ValueError("partial trailing record: " + source)
            total += len(block) // record_size
            if output is None:
                dropped += sum(eta == 0 for (eta,) in times.iter_unpack(block))
                continue

            raw = memoryview(block)
            retained = bytearray()
            first = 0
            for index, (eta,) in enumerate(times.iter_unpack(block)):
                if eta == 0:
                    offset = index * record_size
                    if offset > first:
                        retained.extend(raw[first:offset])
                    first = offset + record_size
                    dropped += 1
            retained.extend(raw[first:])
            output.write(retained)

        if HEADER_SIZE + total * record_size != before.st_size:
            raise ValueError("source size changed while scanning: " + source)
        check_unchanged(source, before, os.fstat(handle.fileno()))
        check_unchanged(source, before, os.lstat(source))
    return total, dropped


def preflight(directory, plans):
    for plan in plans:
        for suffix in RECOVERY_SUFFIXES:
            existing = plan.source + suffix
            if os.path.lexists(existing):
                raise ValueError("move or recover the previous original first: " + existing)
    fs = os.statvfs(directory)
    block_size = fs.f_frsize
    needed = sum((plan.output_size + block_size - 1) // block_size * block_size
                 for plan in plans) + 1024 * 1024
    available = fs.f_bavail * block_size
    if available < needed:
        raise ValueError(f"not enough free space to stage outputs: need {needed}, have {available} bytes")


def stage(plan, directory):
    fd, plan.temp = tempfile.mkstemp(prefix="." + os.path.basename(plan.source) + ".filterzero-",
                                    dir=directory)
    with os.fdopen(fd, "wb") as output:
        if scan(plan.source, plan.key_size, plan.metadata, output) != (plan.total, plan.dropped):
            raise ValueError("record counts changed while staging: " + plan.source)
        output.flush()
        temp_metadata = os.fstat(output.fileno())
        if temp_metadata.st_size != plan.output_size:
            raise ValueError("staged length does not match expected length: " + plan.source)
        owner = (plan.metadata.st_uid, plan.metadata.st_gid)
        if (temp_metadata.st_uid, temp_metadata.st_gid) != owner:
            os.fchown(output.fileno(), *owner)
        os.fchmod(output.fileno(), stat.S_IMODE(plan.metadata.st_mode))
        os.fsync(output.fileno())


def publish(plans, directory_fd, suffix, keep_backup):
    originals = []
    try:
        for plan in plans:
            check_unchanged(plan.source, plan.metadata, os.lstat(plan.source))
            original = plan.source + suffix
            os.link(plan.source, original, follow_symlinks=False)
            originals.append(original)
            after_link = os.lstat(plan.source)
            check_unchanged(plan.source, plan.metadata, after_link, include_ctime=False)
            check_unchanged(original, after_link, os.lstat(original))
            plan.metadata = after_link
        os.fsync(directory_fd)

        for plan in plans:
            check_unchanged(plan.source, plan.metadata, os.lstat(plan.source))
            os.replace(plan.temp, plan.source)
            plan.temp = None
            print("replaced: " + plan.source, flush=True)
        os.fsync(directory_fd)
    except (OSError, ValueError, KeyboardInterrupt):
        if originals:
            print("Replacement may be partial; kept original(s): " + ", ".join(originals),
                  file=sys.stderr)
        raise

    for original in originals:
        if keep_backup:
            print("kept original: " + original)
        else:
            try:
                os.unlink(original)
            except OSError as exc:
                print(f"warning: replacement complete; original retained at {original}: {exc}",
                      file=sys.stderr)
    os.fsync(directory_fd)


def run(directory, dry_run, keep_backup):
    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    plans = []
    try:
        fcntl.flock(directory_fd, (fcntl.LOCK_SH if dry_run else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        for name, key_size in SPECS:
            source = os.path.join(directory, name)
            try:
                metadata = os.lstat(source)
            except FileNotFoundError:
                continue
            if not stat.S_ISREG(metadata.st_mode):
                raise ValueError("expected a regular file, not a symlink or special file: " + source)
            total, dropped = scan(source, key_size, metadata)
            plan = Plan(source, key_size, metadata, total, dropped)
            plans.append(plan)
            print(f"{name}: records={total} keep={total - dropped} drop={dropped} "
                  f"bytes={metadata.st_size}->{plan.output_size}", flush=True)

        if not plans:
            raise ValueError("no mapTime.db or floorTime.db found in " + directory)
        if dry_run:
            print("dry-run: no databases rewritten")
            return

        changes = [plan for plan in plans if plan.dropped]
        if not changes:
            print("no explicit zeros found; nothing to replace")
            return
        preflight(directory, changes)
        for plan in changes:
            stage(plan, directory)
        suffix = RECOVERY_SUFFIXES[0 if keep_backup else 1]
        publish(changes, directory_fd, suffix, keep_backup)
        print("completed: " + directory)
    finally:
        for plan in plans:
            if plan.temp is not None:
                try:
                    os.unlink(plan.temp)
                except FileNotFoundError:
                    pass
                except OSError as exc:
                    print(f"warning: cannot remove temporary file {plan.temp}: {exc}", file=sys.stderr)
        os.close(directory_fd)


try:
    run(os.path.realpath(sys.argv[1]), sys.argv[2] == "1", sys.argv[3] == "1")
except (OSError, ValueError, KeyboardInterrupt) as exc:
    raise SystemExit("filter failed: " + (str(exc) or "interrupted"))
PY
