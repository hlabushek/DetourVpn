"""Settle unsettled beta window holds as "not_opened" through the API code path (ADR-179).

Run on the API host, from the API code directory, with the API environment loaded:
  dry run (default): lists the holds that would be settled, changes nothing
  --execute: settles them in one transaction via settle_window (rolls back on any error)

"not_opened" means the gate for the window was never opened: nothing is charged and the
pinned quota is released. Use it only when the owner confirms no connection ever succeeded.
"""

import argparse

from sqlalchemy import select
from sqlalchemy.orm import Session

from vpn_api.config import Settings
from vpn_api.db.connection import create_database_engine, transaction
from vpn_api.db.models import PeerWindowHold, PeerWindowReceipt
from vpn_api.tunnels.v3_contracts import ClosedWindow, WindowGrant
from vpn_api.tunnels.window_funding import settle_window


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--execute", action="store_true")
    parser.add_argument("--meter", default="kernel-outer-ip.v1")
    args = parser.parse_args()

    engine = create_database_engine(Settings())
    with Session(engine) as session:
        holds = list(
            session.scalars(
                select(PeerWindowHold)
                .outerjoin(PeerWindowReceipt, PeerWindowReceipt.window_id == PeerWindowHold.id)
                .where(PeerWindowReceipt.window_id.is_(None))
            )
        )
    print(f"unsettled holds: {len(holds)}")
    for hold in holds:
        print(f"  window {hold.id} node {hold.node_id} runtime {hold.runtime_id} not_after {hold.not_after}")

    if not args.execute:
        print("Dry run. Nothing changed. Add --execute to settle them as not_opened.")
        return

    with transaction(engine) as session:
        for hold in holds:
            grant = WindowGrant.model_validate(hold.grant)
            receipt = ClosedWindow(
                connection_id=grant.connection_id,
                window_id=grant.window_id,
                node_id=grant.node_id,
                runtime_id=grant.runtime_id,
                slot_id=grant.slot_id,
                generation=grant.generation,
                gate_closed=True,
                observation="not_opened",
                meter=args.meter,
                observed_bytes=None,
            )
            settle_window(session, hold.user_id, receipt)
            print(f"settled {hold.id} as not_opened")
    print("Committed. Check: unsettled holds should be 0.")


if __name__ == "__main__":
    main()
