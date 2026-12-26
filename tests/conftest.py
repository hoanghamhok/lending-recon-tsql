import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import db  # noqa: E402
import run  # noqa: E402
from generator.generate import generate  # noqa: E402

DATABASE = "lending_test"
DATA = db.ROOT / "data" / "test"


@pytest.fixture(scope="session")
def company():
    """Công ty thu nhỏ, tỷ lệ lỗi gấp 10 lần để loại lỗi nào cũng xuất hiện."""
    c = generate(DATA, loans=1500, seed=15, error_scale=10)
    db.deploy(DATABASE)
    run.load(DATABASE, "test", quiet=True)
    return c


@pytest.fixture
def conn(company):
    with db.connect(DATABASE) as c:
        yield c
