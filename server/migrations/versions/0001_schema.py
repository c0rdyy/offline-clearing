"""Схема базы данных (docs/07_Архитектура.md, раздел 4).

Создает все таблицы узла, счет возмещения оператора и настройку срока сертификата.

Revision ID: 0001
Revises: 
Create Date: 2026-12-08 22:27:52.924763
"""

from alembic import op
import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

revision = '0001'
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table('admins',
    sa.Column('id', sa.UUID(), nullable=False),
    sa.Column('login', sa.Text(), nullable=False),
    sa.Column('password_hash', sa.Text(), nullable=False),
    sa.Column('failed_attempts', sa.Integer(), nullable=False),
    sa.Column('locked_until', sa.DateTime(timezone=True), nullable=True),
    sa.Column('created_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_admins')),
    sa.UniqueConstraint('login', name=op.f('uq_admins_login'))
    )
    op.create_table('challenges',
    sa.Column('id', sa.UUID(), nullable=False),
    sa.Column('nonce', sa.LargeBinary(), nullable=False),
    sa.Column('expires_at', sa.DateTime(timezone=True), nullable=False),
    sa.Column('used_at', sa.DateTime(timezone=True), nullable=True),
    sa.CheckConstraint('octet_length(nonce) = 32', name=op.f('ck_challenges_nonce_size')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_challenges'))
    )
    op.create_table('participants',
    sa.Column('id', sa.UUID(), nullable=False),
    sa.Column('name', sa.Text(), nullable=False),
    sa.Column('public_key', sa.LargeBinary(), nullable=True),
    sa.Column('status', sa.Enum('pending', 'active', 'suspended', name='participant_status'), nullable=False),
    sa.Column('status_reason', sa.Text(), nullable=True),
    sa.Column('registration_code_hash', sa.LargeBinary(), nullable=True),
    sa.Column('registration_code_expires', sa.DateTime(timezone=True), nullable=True),
    sa.Column('created_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.CheckConstraint("status = 'pending' OR public_key IS NOT NULL", name=op.f('ck_participants_registered_has_key')),
    sa.CheckConstraint('octet_length(public_key) = 65', name=op.f('ck_participants_public_key_size')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_participants')),
    sa.UniqueConstraint('public_key', name=op.f('uq_participants_public_key')),
    sa.UniqueConstraint('registration_code_hash', name=op.f('uq_participants_registration_code_hash'))
    )
    op.create_table('settings',
    sa.Column('key', sa.Text(), nullable=False),
    sa.Column('value', sa.Text(), nullable=False),
    sa.PrimaryKeyConstraint('key', name=op.f('pk_settings'))
    )
    op.create_table('accounts',
    sa.Column('id', sa.UUID(), nullable=False),
    sa.Column('participant_id', sa.UUID(), nullable=True),
    sa.Column('kind', sa.Enum('participant', 'operator_compensation', name='account_kind'), nullable=False),
    sa.Column('balance', sa.BigInteger(), nullable=False),
    sa.Column('reserved', sa.BigInteger(), nullable=False),
    sa.Column('cleared_paid', sa.BigInteger(), nullable=False),
    sa.Column('updated_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.CheckConstraint("(kind = 'participant') = (participant_id IS NOT NULL)", name=op.f('ck_accounts_owner_matches_kind')),
    sa.CheckConstraint("kind = 'operator_compensation' OR balance >= 0", name=op.f('ck_accounts_balance_nonnegative')),
    sa.CheckConstraint('cleared_paid >= 0', name=op.f('ck_accounts_cleared_paid_nonnegative')),
    sa.CheckConstraint('reserved >= 0', name=op.f('ck_accounts_reserved_nonnegative')),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_accounts_participant_id_participants')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_accounts')),
    sa.UniqueConstraint('participant_id', name=op.f('uq_accounts_participant_id'))
    )
    op.create_index('uq_accounts_single_operator', 'accounts', ['kind'], unique=True, postgresql_where=sa.text("kind = 'operator_compensation'"))
    op.create_table('admin_audit_log',
    sa.Column('id', sa.BigInteger(), nullable=False),
    sa.Column('admin_id', sa.UUID(), nullable=True),
    sa.Column('action', sa.Text(), nullable=False),
    sa.Column('details', postgresql.JSONB(astext_type=sa.Text()), nullable=False),
    sa.Column('created_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.ForeignKeyConstraint(['admin_id'], ['admins.id'], name=op.f('fk_admin_audit_log_admin_id_admins')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_admin_audit_log'))
    )
    op.create_table('certificates',
    # serial (тип SERIAL): номер выдается последовательностью certificates_serial_seq.
    sa.Column('serial', sa.Integer(), nullable=False),
    sa.Column('participant_id', sa.UUID(), nullable=False),
    sa.Column('spend_cap', sa.BigInteger(), nullable=False),
    sa.Column('valid_from', sa.DateTime(timezone=True), nullable=False),
    sa.Column('valid_until', sa.DateTime(timezone=True), nullable=False),
    sa.Column('raw', sa.LargeBinary(), nullable=False),
    sa.Column('issued_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.CheckConstraint('octet_length(raw) = 174', name=op.f('ck_certificates_raw_size')),
    sa.CheckConstraint('serial >= 1', name=op.f('ck_certificates_serial_positive')),
    sa.CheckConstraint('spend_cap >= 0', name=op.f('ck_certificates_spend_cap_nonnegative')),
    sa.CheckConstraint('valid_until > valid_from', name=op.f('ck_certificates_validity_order')),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_certificates_participant_id_participants')),
    sa.PrimaryKeyConstraint('serial', name=op.f('pk_certificates'))
    )
    op.create_index(op.f('ix_certificates_participant_id'), 'certificates', ['participant_id'], unique=False)
    op.create_table('clearing_runs',
    sa.Column('id', sa.Integer(), nullable=False),
    sa.Column('started_by', sa.UUID(), nullable=True),
    sa.Column('started_at', sa.DateTime(timezone=True), nullable=False),
    sa.Column('finished_at', sa.DateTime(timezone=True), nullable=True),
    sa.Column('tx_count', sa.Integer(), nullable=False),
    sa.Column('total_amount', sa.BigInteger(), nullable=False),
    sa.Column('status', sa.String(length=16), nullable=False),
    sa.ForeignKeyConstraint(['started_by'], ['admins.id'], name=op.f('fk_clearing_runs_started_by_admins')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_clearing_runs'))
    )
    op.create_table('sync_state',
    sa.Column('participant_id', sa.UUID(), nullable=False),
    sa.Column('last_entry_index', sa.BigInteger(), nullable=False),
    sa.Column('last_entry_hash', sa.LargeBinary(), nullable=False),
    sa.Column('last_synced_at', sa.DateTime(timezone=True), nullable=True),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_sync_state_participant_id_participants')),
    sa.PrimaryKeyConstraint('participant_id', name=op.f('pk_sync_state'))
    )
    op.create_table('violations',
    sa.Column('id', sa.Integer(), nullable=False),
    sa.Column('participant_id', sa.UUID(), nullable=False),
    sa.Column('kind', sa.Enum('double_spend', 'chain_break', 'cap_exceeded', 'tx_id_reuse', name='violation_kind'), nullable=False),
    sa.Column('seq', sa.BigInteger(), nullable=False),
    sa.Column('detected_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.Column('detected_by', sa.UUID(), nullable=True),
    sa.Column('covered_reserve', sa.BigInteger(), nullable=False),
    sa.Column('covered_balance', sa.BigInteger(), nullable=False),
    sa.Column('covered_operator', sa.BigInteger(), nullable=False),
    sa.ForeignKeyConstraint(['detected_by'], ['participants.id'], name=op.f('fk_violations_detected_by_participants')),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_violations_participant_id_participants')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_violations'))
    )
    op.create_index('uq_violations_kind_seq', 'violations', ['participant_id', 'kind', 'seq'], unique=True)
    op.create_table('clearing_positions',
    sa.Column('run_id', sa.Integer(), nullable=False),
    sa.Column('participant_id', sa.UUID(), nullable=False),
    sa.Column('paid', sa.BigInteger(), nullable=False),
    sa.Column('received', sa.BigInteger(), nullable=False),
    sa.Column('net', sa.BigInteger(), nullable=False),
    sa.CheckConstraint('net = received - paid', name=op.f('ck_clearing_positions_net_consistent')),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_clearing_positions_participant_id_participants')),
    sa.ForeignKeyConstraint(['run_id'], ['clearing_runs.id'], name=op.f('fk_clearing_positions_run_id_clearing_runs')),
    sa.PrimaryKeyConstraint('run_id', 'participant_id', name=op.f('pk_clearing_positions'))
    )
    op.create_table('clearing_transfers',
    sa.Column('id', sa.Integer(), nullable=False),
    sa.Column('run_id', sa.Integer(), nullable=False),
    sa.Column('debtor_id', sa.UUID(), nullable=False),
    sa.Column('creditor_id', sa.UUID(), nullable=False),
    sa.Column('amount', sa.BigInteger(), nullable=False),
    sa.CheckConstraint('amount > 0', name=op.f('ck_clearing_transfers_amount_positive')),
    sa.ForeignKeyConstraint(['creditor_id'], ['participants.id'], name=op.f('fk_clearing_transfers_creditor_id_participants')),
    sa.ForeignKeyConstraint(['debtor_id'], ['participants.id'], name=op.f('fk_clearing_transfers_debtor_id_participants')),
    sa.ForeignKeyConstraint(['run_id'], ['clearing_runs.id'], name=op.f('fk_clearing_transfers_run_id_clearing_runs')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_clearing_transfers'))
    )
    op.create_index(op.f('ix_clearing_transfers_run_id'), 'clearing_transfers', ['run_id'], unique=False)
    op.create_table('debts',
    sa.Column('id', sa.Integer(), nullable=False),
    sa.Column('participant_id', sa.UUID(), nullable=False),
    sa.Column('violation_id', sa.Integer(), nullable=True),
    sa.Column('run_id', sa.Integer(), nullable=False),
    sa.Column('amount', sa.BigInteger(), nullable=False),
    sa.Column('created_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.CheckConstraint('amount > 0', name=op.f('ck_debts_amount_positive')),
    sa.ForeignKeyConstraint(['participant_id'], ['participants.id'], name=op.f('fk_debts_participant_id_participants')),
    sa.ForeignKeyConstraint(['run_id'], ['clearing_runs.id'], name=op.f('fk_debts_run_id_clearing_runs')),
    sa.ForeignKeyConstraint(['violation_id'], ['violations.id'], name=op.f('fk_debts_violation_id_violations')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_debts'))
    )
    op.create_index(op.f('ix_debts_participant_id'), 'debts', ['participant_id'], unique=False)
    op.create_table('ledger_entries',
    sa.Column('id', sa.BigInteger(), nullable=False),
    sa.Column('account_id', sa.UUID(), nullable=False),
    sa.Column('kind', sa.Enum('deposit', 'reserve', 'clearing_debit', 'clearing_credit', 'violation_balance_debit', 'compensation', name='ledger_kind'), nullable=False),
    sa.Column('amount', sa.BigInteger(), nullable=False),
    sa.Column('balance_after', sa.BigInteger(), nullable=False),
    sa.Column('reserved_after', sa.BigInteger(), nullable=False),
    sa.Column('run_id', sa.Integer(), nullable=True),
    sa.Column('tx_hash', sa.LargeBinary(), nullable=True),
    sa.Column('admin_id', sa.UUID(), nullable=True),
    sa.Column('created_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.CheckConstraint('amount > 0', name=op.f('ck_ledger_entries_amount_positive')),
    sa.ForeignKeyConstraint(['account_id'], ['accounts.id'], name=op.f('fk_ledger_entries_account_id_accounts')),
    sa.ForeignKeyConstraint(['admin_id'], ['admins.id'], name=op.f('fk_ledger_entries_admin_id_admins')),
    sa.ForeignKeyConstraint(['run_id'], ['clearing_runs.id'], name=op.f('fk_ledger_entries_run_id_clearing_runs')),
    sa.PrimaryKeyConstraint('id', name=op.f('pk_ledger_entries'))
    )
    op.create_index(op.f('ix_ledger_entries_account_id'), 'ledger_entries', ['account_id'], unique=False)
    op.create_table('transactions',
    sa.Column('tx_hash', sa.LargeBinary(), nullable=False),
    sa.Column('body_hash', sa.LargeBinary(), nullable=False),
    sa.Column('tx_id', sa.UUID(), nullable=False),
    sa.Column('payer_id', sa.UUID(), nullable=False),
    sa.Column('payee_id', sa.UUID(), nullable=False),
    sa.Column('amount', sa.BigInteger(), nullable=False),
    sa.Column('cumulative', sa.BigInteger(), nullable=False),
    sa.Column('seq', sa.BigInteger(), nullable=False),
    sa.Column('prev_hash', sa.LargeBinary(), nullable=False),
    sa.Column('created_at', sa.DateTime(timezone=True), nullable=False),
    sa.Column('cert_serial', sa.Integer(), nullable=False),
    sa.Column('raw', sa.LargeBinary(), nullable=False),
    sa.Column('first_submitted_by', sa.UUID(), nullable=False),
    sa.Column('received_at', sa.DateTime(timezone=True), server_default=sa.text('now()'), nullable=False),
    sa.Column('cleared_run_id', sa.Integer(), nullable=True),
    sa.CheckConstraint('amount > 0 AND amount <= cumulative', name=op.f('ck_transactions_amount_valid')),
    sa.CheckConstraint('octet_length(body_hash) = 32', name=op.f('ck_transactions_body_hash_size')),
    sa.CheckConstraint('octet_length(raw) = 177', name=op.f('ck_transactions_raw_size')),
    sa.CheckConstraint('octet_length(tx_hash) = 32', name=op.f('ck_transactions_tx_hash_size')),
    sa.CheckConstraint('seq >= 1', name=op.f('ck_transactions_seq_positive')),
    sa.ForeignKeyConstraint(['cert_serial'], ['certificates.serial'], name=op.f('fk_transactions_cert_serial_certificates')),
    sa.ForeignKeyConstraint(['cleared_run_id'], ['clearing_runs.id'], name=op.f('fk_transactions_cleared_run_id_clearing_runs')),
    sa.ForeignKeyConstraint(['first_submitted_by'], ['participants.id'], name=op.f('fk_transactions_first_submitted_by_participants')),
    sa.ForeignKeyConstraint(['payee_id'], ['participants.id'], name=op.f('fk_transactions_payee_id_participants')),
    sa.ForeignKeyConstraint(['payer_id'], ['participants.id'], name=op.f('fk_transactions_payer_id_participants')),
    sa.PrimaryKeyConstraint('tx_hash', name=op.f('pk_transactions')),
    sa.UniqueConstraint('body_hash', name=op.f('uq_transactions_body_hash'))
    )
    op.create_index(op.f('ix_transactions_payee_id'), 'transactions', ['payee_id'], unique=False)
    op.create_index('ix_transactions_payer_seq', 'transactions', ['payer_id', 'seq'], unique=False)
    op.create_index(op.f('ix_transactions_tx_id'), 'transactions', ['tx_id'], unique=False)
    op.create_index('ix_transactions_uncleared', 'transactions', ['cleared_run_id'], unique=False, postgresql_where=sa.text('cleared_run_id IS NULL'))
    op.create_table('violation_transactions',
    sa.Column('violation_id', sa.Integer(), nullable=False),
    sa.Column('tx_hash', sa.LargeBinary(), nullable=False),
    sa.ForeignKeyConstraint(['tx_hash'], ['transactions.tx_hash'], name=op.f('fk_violation_transactions_tx_hash_transactions')),
    sa.ForeignKeyConstraint(['violation_id'], ['violations.id'], name=op.f('fk_violation_transactions_violation_id_violations')),
    sa.PrimaryKeyConstraint('violation_id', 'tx_hash', name=op.f('pk_violation_transactions'))
    )

    # Справочные данные: счет возмещения оператора и срок действия сертификата.
    op.execute(
        "INSERT INTO accounts (id, participant_id, kind, balance, reserved, cleared_paid) "
        "VALUES (gen_random_uuid(), NULL, 'operator_compensation', 0, 0, 0)"
    )
    op.execute("INSERT INTO settings (key, value) VALUES ('cert_validity_days', '7')")


def downgrade() -> None:
    op.drop_table('violation_transactions')
    op.drop_index('ix_transactions_uncleared', table_name='transactions', postgresql_where=sa.text('cleared_run_id IS NULL'))
    op.drop_index(op.f('ix_transactions_tx_id'), table_name='transactions')
    op.drop_index('ix_transactions_payer_seq', table_name='transactions')
    op.drop_index(op.f('ix_transactions_payee_id'), table_name='transactions')
    op.drop_table('transactions')
    op.drop_index(op.f('ix_ledger_entries_account_id'), table_name='ledger_entries')
    op.drop_table('ledger_entries')
    op.drop_index(op.f('ix_debts_participant_id'), table_name='debts')
    op.drop_table('debts')
    op.drop_index(op.f('ix_clearing_transfers_run_id'), table_name='clearing_transfers')
    op.drop_table('clearing_transfers')
    op.drop_table('clearing_positions')
    op.drop_index('uq_violations_kind_seq', table_name='violations')
    op.drop_table('violations')
    op.drop_table('sync_state')
    op.drop_table('clearing_runs')
    op.drop_index(op.f('ix_certificates_participant_id'), table_name='certificates')
    op.drop_table('certificates')
    op.drop_table('admin_audit_log')
    op.drop_index('uq_accounts_single_operator', table_name='accounts', postgresql_where=sa.text("kind = 'operator_compensation'"))
    op.drop_table('accounts')
    op.drop_table('settings')
    op.drop_table('participants')
    op.drop_table('challenges')
    op.drop_table('admins')
    for name in ('participant_status', 'account_kind', 'violation_kind', 'ledger_kind'):
        op.execute(f"DROP TYPE IF EXISTS {name}")
