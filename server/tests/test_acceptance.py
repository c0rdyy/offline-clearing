"""Ручной расчет и разбор страниц в скриптах этапа D (server/acceptance)."""

import uuid

from acceptance.node import AccountRow, parse_money
from acceptance.reconcile import compare, manual_calculation, parse_amount

RUB = 100


def row(pid, name, balance, reserved, cleared=0):
    return AccountRow(pid, name, "активен", balance * RUB, reserved * RUB, cleared * RUB, 0)


def test_manual_calculation_matches_example_from_04():
    """04_Клиринг.md, раздел 3: A → B 500, B → C 300, C → A 200, A → C 100."""
    a, b, c = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    before = {a: row(a, "A", 0, 1000), b: row(b, "B", 0, 500), c: row(c, "C", 0, 500)}
    pays = [(a, b, 500 * RUB), (b, c, 300 * RUB), (c, a, 200 * RUB), (a, c, 100 * RUB)]
    e = manual_calculation(before, pays)
    assert (e[a].net, e[a].reserved, e[a].balance, e[a].spend_cap) == (-400 * RUB, 600 * RUB, 0, 1200 * RUB)
    assert (e[b].net, e[b].reserved, e[b].balance, e[b].spend_cap) == (200 * RUB, 500 * RUB, 200 * RUB, 800 * RUB)
    assert (e[c].net, e[c].reserved, e[c].balance, e[c].spend_cap) == (200 * RUB, 500 * RUB, 200 * RUB, 700 * RUB)


def test_violator_covered_by_reserve_balance_operator():
    """04_Клиринг.md: резерв D 300, счет 50, два платежа по 300 → оператор 250."""
    d, e, f = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    before = {d: row(d, "D", 50, 300), e: row(e, "E", 0, 0), f: row(f, "F", 0, 0)}
    x = manual_calculation(before, [(d, e, 300 * RUB), (d, f, 300 * RUB)])[d]
    assert (x.reserved, x.balance, x.operator) == (0, 0, 250 * RUB)


def test_compare_flags_unexpected_changes():
    a, b, z = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    before = {a: row(a, "A", 0, 100), b: row(b, "B", 0, 100), z: row(z, "Z", 5, 5)}
    after = {a: row(a, "A", 0, 90, 10), b: row(b, "B", 10, 100), z: row(z, "Z", 5, 5)}
    ok, table = compare(before, after, manual_calculation(before, [(a, b, 10 * RUB)]))
    assert ok and table.count("| да |") == 2
    after[z] = row(z, "Z", 6, 5)
    ok, table = compare(before, after, manual_calculation(before, [(a, b, 10 * RUB)]))
    assert not ok and "счет изменился" in table


def test_parsing():
    assert parse_money("1 234,56 ₽") == 123456
    assert parse_money("−250,00 ₽") == -25000
    assert parse_money("—") == 0
    assert parse_amount("25,5") == 2550 and parse_amount("150") == 15000
