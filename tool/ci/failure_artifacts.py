# SPDX-License-Identifier: MIT
"""Private, run-unique failure evidence shared by stock and hosted proofs."""
import os
from pathlib import Path
import stat
import tempfile


def private_failure_directory(parent, source, prefix):
    destination = Path(parent)
    explicit = os.environ.get('HERMES_STOCK_FAILURE_ROOT')
    if explicit is not None:
        destination = Path(explicit)
        if (not destination.is_absolute()
                or destination.parent.resolve(strict=True) != destination.parent
                or destination == source or source in destination.parents):
            raise ValueError('failure_destination_refused')
        try:
            metadata = destination.lstat()
        except FileNotFoundError:
            destination.mkdir(mode=0o700)
            metadata = destination.lstat()
        if (destination.is_symlink() or destination.resolve(strict=True) != destination
                or not stat.S_ISDIR(metadata.st_mode)
                or metadata.st_uid != os.getuid()
                or stat.S_IMODE(metadata.st_mode) != 0o700):
            raise ValueError('failure_destination_refused')
    return Path(tempfile.mkdtemp(prefix=prefix, dir=destination))
