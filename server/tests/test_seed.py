"""B10: скрипт тестовых данных создает участников, платежи и пример нарушения."""

from sqlalchemy import func, select

from app.db import models as m


def test_seed(app, settings, monkeypatch, db, clock):
    from app import seed

    monkeypatch.setattr(seed, "load_settings", lambda: settings)
    assert seed.main(["--clearing"]) == 0
    db.expire_all()
    assert db.scalar(select(func.count()).select_from(m.Participant)) == 4
    assert db.scalar(select(func.count()).select_from(m.Transaction)) == 6
    [v] = db.scalars(select(m.Violation)).all()
    assert v.kind == m.ViolationKind.double_spend
    run = db.scalar(select(m.ClearingRun))
    assert run.tx_count == 6
    assert v.covered_operator == 250 * 100  # как в примере D из 04_Клиринг.md
    assert seed.main([]) == 1  # повторный запуск без --force отклоняется
