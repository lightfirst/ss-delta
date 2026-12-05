#!/usr/bin/env python3
# Applies the fork patches (patches/vita3k/*.patch) to the vita3k submodule, in their name order.
#
# The submodule's commit carries the state the patches assume (ff4f455, its games branch); the
# patches add ss-delta's own work that lives outside the parent repo's tree: EasyTier's online
# play (0043) and the Android save import (0044). Idempotent: a patch already in the tree ("git apply --check --reverse" passes) is
# skipped, so a CI run that checks out a submodule that already carries them, or a rerun, goes on
# instead of failing. --check only says what would happen; --reverse takes them off again.

import argparse
import glob
import os
import re
import subprocess
import sys

FORK = os.environ.get("VITA3K_SUBMODULE", "third_party/vita3k")
# the fork patches only: 0001-0042 are the older era's patches, already in the fork's games branch
PATCH_RE = re.compile(r"004[3-4]-.*\.patch")
ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


def git(*args, cwd=FORK):
    return subprocess.run(["git", *args], cwd=os.path.join(ROOT, cwd), capture_output=True, text=True)


def applied(patch):
    """git apply --check --reverse passes: the tree already carries the patch."""
    run = git("apply", "--check", "--reverse", "--whitespace=nowarn", patch)
    return run.returncode == 0


def main():
    parser = argparse.ArgumentParser(description="Apply the fork patches to the vita3k submodule")
    parser.add_argument("--check", action="store_true", help="say what would happen, change nothing")
    parser.add_argument("--reverse", action="store_true", help="take the patches off instead")
    args = parser.parse_args()

    root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    if not os.path.isdir(os.path.join(root, FORK)):
        sys.exit(f"{root}: no {FORK} (init the submodules first)")
    global ROOT
    ROOT = root

    patches = sorted(p for p in glob.glob(os.path.join(root, "patches", "vita3k", "*.patch"))
                     if PATCH_RE.match(os.path.basename(p)))
    if not patches:
        sys.exit(f"{root}: patches/vita3k/ holds no patches")

    failed = False
    for patch in patches:
        patch = os.path.abspath(patch)
        name = os.path.basename(patch)
        if applied(patch):
            print(f"{name}: already applied")
            continue
        if args.check:
            run = git("apply", "--check", "--whitespace=nowarn", patch)
            ok = run.returncode == 0
            print(f"{name}: {'applies cleanly' if ok else 'does not apply'}")
            if not ok:
                print(run.stderr.strip(), file=sys.stderr)
                failed = True
            continue
        run = git("apply", "--whitespace=nowarn", *(["--reverse"] if args.reverse else []), patch)
        if run.returncode != 0:
            print(f"{name}: FAILED", file=sys.stderr)
            print(run.stderr.strip(), file=sys.stderr)
            failed = True
            continue
        print(f"{name}: {'reversed' if args.reverse else 'applied'}")

    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
