"""Ключ синхронизации и клиринг по расписанию (docs/10_Автосинхронизация_и_клиринг.md, п. 6.1; шаг E1).

- participants.sync_public_key — открытый ключ синхронизации участника (65 байт,
  уникальный, NULL, пока ключ не привязан; не совпадает с ключом платежей);
- clearing_runs.trigger — источник сеанса (manual или scheduled), у сеансов MVP manual;
- clearing_runs.scheduled_for — слот расписания, уникальный; есть только у сеансов
  по расписанию.

Право приложения удалять строки в challenges выдается не здесь, а командой
`python -m app.cli grant-app-role`, которая выполняется после миграций.

Revision ID: 0002
Revises: 0001
Create Date: 2026-12-16 00:30:00
"""

from alembic import op
import sqlalchemy as sa

revision = '0002'
down_revision = '0001'
branch_labels = None
depends_on = None

clearing_trigger = sa.Enum('manual', 'scheduled', name='clearing_trigger')


def upgrade() -> None:
    op.add_column('participants', sa.Column('sync_public_key', sa.LargeBinary(), nullable=True))
    op.create_unique_constraint(op.f('uq_participants_sync_public_key'), 'participants', ['sync_public_key'])
    op.create_check_constraint(op.f('ck_participants_sync_public_key_size'), 'participants',
                               'octet_length(sync_public_key) = 65')
    op.create_check_constraint(op.f('ck_participants_sync_key_differs'), 'participants',
                               'sync_public_key <> public_key')

    clearing_trigger.create(op.get_bind())
    op.add_column('clearing_runs', sa.Column('trigger', clearing_trigger, server_default='manual', nullable=False))
    op.add_column('clearing_runs', sa.Column('scheduled_for', sa.DateTime(timezone=True), nullable=True))
    op.create_unique_constraint(op.f('uq_clearing_runs_scheduled_for'), 'clearing_runs', ['scheduled_for'])
    op.create_check_constraint(op.f('ck_clearing_runs_scheduled_has_slot'), 'clearing_runs',
                               "(trigger = 'scheduled') = (scheduled_for IS NOT NULL)")


def downgrade() -> None:
    op.drop_constraint(op.f('ck_clearing_runs_scheduled_has_slot'), 'clearing_runs', type_='check')
    op.drop_constraint(op.f('uq_clearing_runs_scheduled_for'), 'clearing_runs', type_='unique')
    op.drop_column('clearing_runs', 'scheduled_for')
    op.drop_column('clearing_runs', 'trigger')
    clearing_trigger.drop(op.get_bind())

    op.drop_constraint(op.f('ck_participants_sync_key_differs'), 'participants', type_='check')
    op.drop_constraint(op.f('ck_participants_sync_public_key_size'), 'participants', type_='check')
    op.drop_constraint(op.f('uq_participants_sync_public_key'), 'participants', type_='unique')
    op.drop_column('participants', 'sync_public_key')
