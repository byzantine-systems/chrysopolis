"""The fuzz's pytest plugin (`-p chryso_testbed.fuzzing`): Hypothesis
profiles (`explicit` replays the pinned examples, `nightly` keeps the
example database on CI) and the `testbed` fixture its modules share.
"""

from __future__ import annotations

import os
from pathlib import Path

import pytest
from hypothesis import Phase, settings
from hypothesis.database import DirectoryBasedExampleDatabase

from chryso_testbed import log
from chryso_testbed.__main__ import load
from chryso_testbed.scenario import Settings

settings.register_profile("explicit", phases=[Phase.explicit])
settings.register_profile(
    "nightly", database=DirectoryBasedExampleDatabase(".hypothesis/examples"), print_blob=True
)


def pytest_configure(config: pytest.Config) -> None:
    log.configure()


@pytest.fixture(scope="session")
def testbed(tmp_path_factory: pytest.TempPathFactory) -> Settings:
    """The manifest's images, disks and ABI, with a session directory for
    each example's consoles."""
    manifest = Path(os.environ["CHRYSO_TESTBED_MANIFEST"])
    return load(manifest, tmp_path_factory.mktemp("system"), 1)
