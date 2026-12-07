"""Evidence for window receipts acknowledged without settlement (owner decision 2026-12-07).

Revision ID: 0030_unsettled_window_receipts
Revises: 0029_window_hot_path_indexes

A receipt for an unknown hold, a foreign node's hold, or a conflicting window is acknowledged so
the node queue keeps moving, but it is never charged. Before this table, the full receipt text
existed only on the node, which marks it acknowledged and never resends it. This table keeps the
exact receipt for manual reconciliation. No foreign keys, so it survives any hold or node change.

Rollback drops the table and its evidence; only do that after the rows are reconciled.
"""

import sqlalchemy as sa
from alembic import op

revision: str = "0030_unsettled_window_receipts"
down_revision: str | None = "0029_window_hot_path_indexes"
branch_labels: str | None = None
depends_on: str | None = None


def upgrade() -> None:
    op.execute("SET LOCAL lock_timeout = '5s'")
    op.create_table(
        "unsettled_window_receipts",
        sa.Column("id", sa.BigInteger(), sa.Identity(), primary_key=True),
        sa.Column("node_id", sa.Uuid(), nullable=False),
        sa.Column("window_id", sa.Uuid(), nullable=False),
        sa.Column("reason", sa.Text(), nullable=False),
        sa.Column("receipt", sa.Text(), nullable=False),
        sa.Column(
            "created_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint(
            "reason IN ('unknown_hold', 'foreign_node', 'conflict')",
            name="ck_unsettled_window_receipts_reason",
        ),
    )
    op.create_index(
        "ix_unsettled_window_receipts_window",
        "unsettled_window_receipts",
        ["window_id"],
    )


def downgrade() -> None:
    op.drop_index("ix_unsettled_window_receipts_window", table_name="unsettled_window_receipts")
    op.drop_table("unsettled_window_receipts")
