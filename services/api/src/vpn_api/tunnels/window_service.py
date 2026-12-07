"""V3 transactional intent/outbox. Trusted callers supply an operator WindowNode.

No native/network operations in this module. HTTP authentication and protected
node transport remain mandatory at the adapter boundary.
"""

import hmac
import logging
import re
from datetime import datetime, timedelta
from uuid import UUID, uuid4

from pydantic import Field, SecretStr, StrictBool
from sqlalchemy import or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from vpn_api.auth.security import AuthError, keyed_digest, token
from vpn_api.auth.service import AuthService, database_now
from vpn_api.db.models import (
    Device,
    PeerConnection,
    PeerRuntimeEpoch,
    PeerWindowAllocation,
    PeerWindowHold,
    PeerWindowReceipt,
    QuotaFundingLot,
    Tunnel,
    UnsettledWindowReceipt,
    User,
    VPNNode,
)
from vpn_api.devices_usage import cap_reached
from vpn_api.nodes.service import NodeError
from vpn_api.quota.contracts import QuotaError
from vpn_api.quota.service import LedgerService
from vpn_api.tunnels.admission import bound_device, consume_proof
from vpn_api.tunnels.v3_contracts import (
    DEFAULT_WINDOW_SECONDS,
    MAX_WINDOW_SECONDS,
    MIN_WINDOW_SECONDS,
    RENEWAL_MARGIN_SECONDS,
    ClosedWindow,
    ContractError,
    FrozenInput,
    WindowCommand,
    WindowGrant,
    validate_capabilities,
)
from vpn_api.tunnels.v3_contracts import WindowCommands as WindowCommands
from vpn_api.tunnels.v3_contracts import WindowPoll as WindowPoll
from vpn_api.tunnels.window_funding import reserve_window, settle_window
from vpn_api.tunnels.window_profiles import WindowNode


class EpochStart(FrozenInput):
    contract_version: int = Field(strict=True, ge=3, le=3)
    runtime_id: UUID
    previous_runtime_id: UUID | None
    capabilities: list[str] = Field(min_length=4, max_length=4)
    server_public_keys: list[str] = Field(min_length=1, max_length=16)
    gates_closed: StrictBool


class ConnectionInput(FrozenInput):
    device_id: UUID
    node_id: UUID
    idempotency_key: UUID
    budget_bytes: int = Field(strict=True, ge=65536, le=67108864)
    window_seconds: int = Field(
        default=DEFAULT_WINDOW_SECONDS,
        strict=True,
        ge=MIN_WINDOW_SECONDS,
        le=MAX_WINDOW_SECONDS,
    )
    proof_id: UUID
    proof_response: SecretStr


class RenewalInput(FrozenInput):
    previous_window_id: UUID
    idempotency_key: UUID
    budget_bytes: int = Field(strict=True, ge=65536, le=67108864)
    window_seconds: int = Field(
        default=DEFAULT_WINDOW_SECONDS,
        strict=True,
        ge=MIN_WINDOW_SECONDS,
        le=MAX_WINDOW_SECONDS,
    )


def start_epoch(
    session: Session,
    auth: AuthService,
    selected: WindowNode,
    body: EpochStart,
) -> UUID:
    """NodeRegistry must already have authenticated/locked the same selected node."""
    mode = validate_capabilities(body.contract_version, body.capabilities)
    if mode != ("pool" if selected.pool_peers is not None else "slots"):
        # A pool runtime must never be bound to a slot manifest (or vice versa).
        raise NodeError("window_operator_inventory_conflict")
    if not body.gates_closed or body.server_public_keys != [
        s.server_public_key for s in selected.slots
    ]:
        raise NodeError("window_operator_inventory_conflict")
    auth.lock(session, "tunnel-node-slot", int(selected.node_id.hex[:15], 16))
    node = session.get(VPNNode, selected.node_id, populate_existing=True)
    if node is None or node.status != "active":
        raise NodeError("agent_unavailable", 503)
    previous = (
        session.get(PeerRuntimeEpoch, (node.id, node.peer_runtime_id))
        if node.peer_runtime_id
        else None
    )
    prior = session.get(PeerRuntimeEpoch, (node.id, body.runtime_id))
    if prior is not None:
        if (
            node.peer_runtime_id != body.runtime_id
            or prior.previous_runtime_id != body.previous_runtime_id
            or prior.manifest_digest != selected.digest()
        ):
            raise NodeError("window_epoch_conflict")
        return body.runtime_id
    if (
        body.previous_runtime_id != node.peer_runtime_id
        or body.runtime_id == body.previous_runtime_id
    ):
        raise NodeError("window_epoch_compare_failed")
    if (
        previous is not None
        and previous.manifest_digest != selected.digest()
        # ADR-101: the operator may change a node's manifest (for example to convert it to a
        # pool) only once the node is fully drained: no live connection and no window without
        # a receipt from any earlier runtime. Otherwise the old fence stands.
        and not runtime_ready(session, node.id, body.runtime_id)
    ):
        raise NodeError("window_operator_manifest_changed")
    if session.scalar(
        select(Tunnel.id).where(Tunnel.node_id == node.id, Tunnel.state != "revoked")
    ):
        raise NodeError("window_legacy_tunnel_active")
    session.add(
        PeerRuntimeEpoch(
            node_id=node.id,
            runtime_id=body.runtime_id,
            previous_runtime_id=body.previous_runtime_id,
            manifest_digest=selected.digest(),
            created_at=database_now(session),
        )
    )
    node.peer_runtime_id, node.peer_protocol_version = body.runtime_id, 3
    session.flush()
    return body.runtime_id


def runtime_ready(session: Session, node_id: UUID, runtime_id: UUID) -> bool:
    missing = session.scalar(
        select(PeerWindowHold.id)
        .outerjoin(
            PeerWindowReceipt,
            PeerWindowReceipt.window_id == PeerWindowHold.id,
        )
        .where(
            PeerWindowHold.node_id == node_id,
            PeerWindowHold.runtime_id != runtime_id,
            PeerWindowReceipt.window_id.is_(None),
        )
        .limit(1)
    )
    old_connection = session.scalar(
        select(PeerConnection.id)
        .where(
            PeerConnection.node_id == node_id,
            PeerConnection.runtime_id != runtime_id,
            PeerConnection.state != "closed",
        )
        .limit(1)
    )
    return missing is None and old_connection is None


# ADR-100: a new admission needs a node heard from within 10 s. An existing connection keeps
# its config and may renew through a longer heartbeat gap (agent restart, network blip); the
# renewal simply stays pending until the node acknowledges it.
ADMISSION_HEARTBEAT_SECONDS = 10
EXISTING_HEARTBEAT_SECONDS = 120
# ADR-168: the WindowCommands contract limit; a poll answers at most this many commands.
MAX_POLL_COMMANDS = 32


def available_runtime(
    session: Session, selected: WindowNode, stale_after: int = ADMISSION_HEARTBEAT_SECONDS
) -> VPNNode:
    node = session.get(VPNNode, selected.node_id, populate_existing=True)
    now = database_now(session)
    epoch = (
        session.get(PeerRuntimeEpoch, (node.id, node.peer_runtime_id))
        if node and node.peer_runtime_id
        else None
    )
    if (
        node is None
        or node.status != "active"
        or node.peer_protocol_version != 3
        or node.peer_runtime_id is None
        or node.last_seen_at is None
        or node.last_seen_at < now - timedelta(seconds=stale_after)
        or epoch is None
        or epoch.manifest_digest != selected.digest()
        or not runtime_ready(session, node.id, node.peer_runtime_id)
    ):
        raise AuthError("window_node_unavailable", 503)
    return node


def funding_deadline(
    session: Session, user_id: UUID, budget: int, seconds: int = DEFAULT_WINDOW_SECONDS
) -> datetime:
    now = database_now(session)
    held = LedgerService.held_lots(session, user_id)
    deadline = now + timedelta(seconds=seconds)
    remaining = budget
    for lot in session.scalars(
        select(QuotaFundingLot)
        .where(
            QuotaFundingLot.user_id == user_id,
            QuotaFundingLot.starts_at <= now,
            QuotaFundingLot.revoked_at.is_(None),
            QuotaFundingLot.remaining_bytes > 0,
            or_(
                QuotaFundingLot.expires_at.is_(None),
                QuotaFundingLot.expires_at > now + timedelta(seconds=10),
            ),
        )
        .order_by(
            QuotaFundingLot.expires_at.asc().nulls_last(),
            QuotaFundingLot.starts_at,
            QuotaFundingLot.id,
        )
    ):
        amount = min(remaining, lot.remaining_bytes - held.get(lot.id, 0))
        if amount > 0:
            remaining -= amount
            if lot.expires_at is not None:
                deadline = min(deadline, lot.expires_at)
        if remaining == 0:
            return deadline
    raise QuotaError("insufficient_window_funding")


def create_connection(
    session: Session,
    auth: AuthService,
    access: str,
    selected: WindowNode,
    body: ConnectionInput,
) -> PeerConnection:
    principal = auth.authenticate(session, access, "tunnels:manage")
    device = bound_device(session, principal, body.device_id)
    if body.node_id != selected.node_id:
        raise AuthError("window_node_unavailable", 503)
    prior = session.scalar(
        select(PeerConnection).where(
            PeerConnection.user_id == principal.user_id,
            PeerConnection.idempotency_key == body.idempotency_key,
        )
    )
    if prior is not None:
        first = session.scalar(
            select(PeerWindowHold).where(
                PeerWindowHold.connection_id == prior.id,
                PeerWindowHold.generation == 1,
            )
        )
        if (
            prior.device_id != body.device_id
            or prior.node_id != body.node_id
            or first is None
            or first.amount_bytes != body.budget_bytes
        ):
            raise AuthError("window_idempotency_conflict", 409)
        return prior
    if cap_reached(session, device.id, device.traffic_cap_bytes):
        raise AuthError("device_traffic_cap_reached", 403)
    auth.lock(session, "tunnel-node-slot", int(selected.node_id.hex[:15], 16))
    node = available_runtime(session, selected)
    if (
        session.scalar(
            select(PeerConnection.id).where(
                PeerConnection.device_id == device.id,
                PeerConnection.state != "closed",
            )
        )
        is not None
        or session.scalar(
            select(Tunnel.id).where(
                Tunnel.user_id == principal.user_id,
                Tunnel.state != "revoked",
            )
        )
        is not None
    ):
        raise AuthError("window_connection_exists", 409)
    occupied = set(
        session.scalars(
            select(PeerConnection.slot_id).where(
                PeerConnection.node_id == node.id,
                PeerConnection.state != "closed",
            )
        )
    )
    slot = next((slot for slot in selected.peer_slots if slot.slot_id not in occupied), None)
    if slot is None:
        raise AuthError("window_node_capacity", 409)
    deadline = funding_deadline(session, principal.user_id, body.budget_bytes, body.window_seconds)
    consume_proof(session, principal, device.id, body.proof_id, body.proof_response)
    now = database_now(session)
    connection_id = uuid4()
    if node.peer_runtime_id is None:
        raise AuthError("window_node_unavailable", 503)
    grant = WindowGrant(
        connection_id=connection_id,
        window_id=uuid4(),
        node_id=node.id,
        runtime_id=node.peer_runtime_id,
        slot_id=slot.slot_id,
        generation=1,
        public_key=device.public_key,
        issued_at=now,
        not_after=min(now + timedelta(seconds=body.window_seconds), deadline),
        budget_bytes=body.budget_bytes,
    )
    reserve_window(session, principal.user_id, grant)
    connection = PeerConnection(
        id=connection_id,
        user_id=principal.user_id,
        device_id=device.id,
        node_id=node.id,
        runtime_id=node.peer_runtime_id,
        slot_id=slot.slot_id,
        window_id=grant.window_id,
        generation=1,
        state="pending",
        idempotency_key=body.idempotency_key,
        created_at=now,
    )
    session.add(connection)
    session.flush()
    return connection


def owned_connection(session: Session, user_id: UUID, connection_id: UUID) -> PeerConnection:
    # Lock order matches poll_windows: the user row first, then the connection row. Locking the
    # connection first deadlocked against the node poll (observed on the managed database).
    LedgerService._lock_owner(session, user_id, active=False)
    connection = session.scalar(
        select(PeerConnection)
        .where(
            PeerConnection.id == connection_id,
            PeerConnection.user_id == user_id,
        )
        .with_for_update()
    )
    if connection is None:
        raise AuthError("not_found", 404)
    return connection


def current_grant(session: Session, connection: PeerConnection) -> WindowGrant:
    hold = session.get(PeerWindowHold, connection.window_id)
    if hold is None or hold.user_id != connection.user_id or hold.connection_id != connection.id:
        raise QuotaError("window_inconsistent", 503)
    grant = WindowGrant.model_validate(hold.grant)
    binding = (connection.node_id, connection.runtime_id, connection.slot_id, connection.generation)
    if (
        (hold.node_id, hold.runtime_id, hold.slot_id, hold.generation) != binding
        or (grant.node_id, grant.runtime_id, grant.slot_id, grant.generation) != binding
        or grant.window_id != hold.id
        or grant.connection_id != connection.id
        or grant.budget_bytes != hold.amount_bytes
        or grant.not_after != hold.not_after
    ):
        raise QuotaError("window_inconsistent", 503)
    return grant


def grant_authorized(session: Session, connection: PeerConnection, grant: WindowGrant) -> bool:
    user, device = session.get(User, connection.user_id), session.get(Device, connection.device_id)
    if (
        user is None
        or user.status != "active"
        or device is None
        or device.revoked_at is not None
        # ADR-120: the same margin the node contract uses; no grace after the window ends.
        or grant.not_after <= database_now(session) + timedelta(seconds=RENEWAL_MARGIN_SECONDS)
    ):
        return False
    now = database_now(session)
    lots = list(
        session.scalars(
            select(QuotaFundingLot)
            .join(
                PeerWindowAllocation,
                PeerWindowAllocation.lot_id == QuotaFundingLot.id,
            )
            .where(PeerWindowAllocation.window_id == grant.window_id)
        )
    )
    return bool(lots) and all(
        lot.revoked_at is None
        and lot.starts_at <= now
        and (lot.expires_at is None or lot.expires_at > now)
        for lot in lots
    )


def renew_connection(
    session: Session,
    auth: AuthService,
    access: str,
    selected: WindowNode,
    connection_id: UUID,
    body: RenewalInput,
) -> PeerWindowHold:
    principal = auth.authenticate(session, access, "tunnels:manage")
    connection = owned_connection(session, principal.user_id, connection_id)
    bound_device(session, principal, connection.device_id)
    return renew_owned(session, auth, selected, connection, body)


def renew_token_digest(auth: AuthService, connection_id: UUID, value: str) -> str:
    return keyed_digest(auth.pepper, "window-renew", connection_id.hex, value)


def issue_renew_token(session: Session, auth: AuthService, access: str, connection_id: UUID) -> str:
    """Rotate the native renewal token; the previous one stops working immediately."""
    principal = auth.authenticate(session, access, "tunnels:manage")
    connection = owned_connection(session, principal.user_id, connection_id)
    bound_device(session, principal, connection.device_id)
    if connection.state in {"revoke_pending", "closed"}:
        raise AuthError("window_not_renewable", 409)
    value = token()
    connection.renew_token_digest = renew_token_digest(auth, connection.id, value)
    session.flush()
    return value


def token_connection(
    session: Session, auth: AuthService, connection_id: UUID, value: str | None
) -> PeerConnection:
    """Authenticate a native renewal token. Its only authority is this one connection."""
    presented = renew_token_digest(auth, connection_id, value or "")

    def valid(row: tuple[UUID, str | None, str] | None) -> bool:
        stored = row[1] if row is not None else None
        # Compare before branching on state so timing does not reveal which check failed.
        matches = hmac.compare_digest(presented, stored or "0" * 64)
        return not (
            row is None
            or stored is None
            or value is None
            or not matches
            or row[2] in {"revoke_pending", "closed"}
        )

    # ADR-183 (L4): check the token on an unlocked read first, so an invalid token never takes
    # the owner's row lock. Then the ADR-167 order (owner, then connection) and a re-check
    # under the locks, because the token may have been rotated or revoked meanwhile.
    unlocked = session.execute(
        select(
            PeerConnection.user_id, PeerConnection.renew_token_digest, PeerConnection.state
        ).where(PeerConnection.id == connection_id)
    ).one_or_none()
    seen = (
        (unlocked.user_id, unlocked.renew_token_digest, unlocked.state)
        if unlocked is not None
        else None
    )
    if not valid(seen) or unlocked is None:
        raise AuthError("renew_token_invalid", 401)
    LedgerService._lock_owner(session, unlocked.user_id, active=False)
    connection = session.scalar(
        select(PeerConnection)
        .where(PeerConnection.id == connection_id)
        .with_for_update()
        .execution_options(populate_existing=True)
    )
    if connection is None or not valid(
        (connection.user_id, connection.renew_token_digest, connection.state)
    ):
        raise AuthError("renew_token_invalid", 401)
    return connection


def renew_with_token(
    session: Session,
    auth: AuthService,
    selected: WindowNode,
    connection: PeerConnection,
    body: RenewalInput,
) -> PeerWindowHold:
    device = session.get(Device, connection.device_id)
    if device is None or device.revoked_at is not None:
        raise AuthError("renew_token_invalid", 401)
    return renew_owned(session, auth, selected, connection, body)


def renew_owned(
    session: Session,
    auth: AuthService,
    selected: WindowNode,
    connection: PeerConnection,
    body: RenewalInput,
) -> PeerWindowHold:
    """Caller authenticated the owner (access token) or the connection (renew token)."""
    previous = session.get(PeerWindowHold, body.previous_window_id)
    if previous is None or previous.connection_id != connection.id:
        raise AuthError("window_generation_conflict", 409)
    existing = session.get(PeerWindowHold, body.idempotency_key)
    if existing is not None:
        if (
            existing.connection_id != connection.id
            or existing.generation != previous.generation + 1
            or existing.amount_bytes != body.budget_bytes
        ):
            raise AuthError("window_idempotency_conflict", 409)
        return existing
    if (
        connection.state != "active"
        or connection.window_id != previous.id
        or connection.node_id != selected.node_id
    ):
        raise AuthError("window_not_renewable", 409)
    auth.lock(session, "tunnel-node-slot", int(selected.node_id.hex[:15], 16))
    node = available_runtime(session, selected, EXISTING_HEARTBEAT_SECONDS)
    old = current_grant(session, connection)
    if node.peer_runtime_id != connection.runtime_id or not grant_authorized(
        session, connection, old
    ):
        raise AuthError("window_not_renewable", 409)
    renewing = session.get(Device, connection.device_id)
    if renewing is not None and cap_reached(session, renewing.id, renewing.traffic_cap_bytes):
        raise AuthError("device_traffic_cap_reached", 403)
    deadline = funding_deadline(session, connection.user_id, body.budget_bytes, body.window_seconds)
    now = database_now(session)
    grant = WindowGrant.model_validate(
        {
            **old.model_dump(),
            "window_id": body.idempotency_key,
            "generation": old.generation + 1,
            "issued_at": now,
            "not_after": min(now + timedelta(seconds=body.window_seconds), deadline),
            "budget_bytes": body.budget_bytes,
        }
    )
    hold = reserve_window(session, connection.user_id, grant)
    connection.window_id, connection.generation, connection.state = (
        hold.id,
        hold.generation,
        "pending",
    )
    session.flush()
    return hold


def revoke_connections(session: Session, user_id: UUID, device_id: UUID | None = None) -> None:
    """Caller holds User lock. Shared by admin/device/subscription revoke paths."""
    for connection in session.scalars(
        select(PeerConnection)
        .where(
            PeerConnection.user_id == user_id,
            PeerConnection.state != "closed",
            *([PeerConnection.device_id == device_id] if device_id is not None else []),
        )
        .order_by(PeerConnection.id)
        .with_for_update()
    ):
        connection.state = "revoke_pending"
    session.flush()


# ADR-173: errors that concern one receipt or one connection, never the node or the database.
POLL_ITEM_ERRORS: tuple[type[Exception], ...] = (QuotaError, NodeError, ValueError, IntegrityError)
logger = logging.getLogger("vpn_api.windows")


def error_code(error: Exception) -> str:
    code = getattr(error, "code", None)
    if isinstance(code, str) and re.fullmatch(r"[a-z_]{1,64}", code):
        return code
    if isinstance(error, ContractError) and re.fullmatch(r"[a-z_]{1,64}", str(error)):
        return str(error)
    return "window_item_invalid"


def poll_item_failed(code: str) -> None:
    """Fixed code only: no user, connection or window identifiers in the log."""
    logger.warning("window_poll_item_failed code=%s", code)


def keep_unsettled(session: Session, node_id: UUID, receipt: ClosedWindow, reason: str) -> None:
    """Evidence for a receipt acknowledged without settlement; no ledger write, no charge."""
    session.add(
        UnsettledWindowReceipt(
            node_id=node_id,
            window_id=receipt.window_id,
            reason=reason,
            receipt=receipt.model_dump_json(),
        )
    )


def poll_windows(
    session: Session,
    selected: WindowNode,
    body: WindowPoll,
) -> WindowCommands:
    """NodeRegistry authenticated this node; scoped exact receipts are applied atomically."""
    node = session.get(VPNNode, selected.node_id, populate_existing=True)
    if (
        node is None
        or node.status != "active"
        or node.peer_runtime_id != body.runtime_id
        or node.peer_protocol_version != 3
    ):
        raise NodeError("window_runtime_mismatch")
    epoch = session.get(PeerRuntimeEpoch, (node.id, body.runtime_id))
    if epoch is None or epoch.manifest_digest != selected.digest():
        raise NodeError("window_operator_manifest_changed")
    # Every user lock in deterministic UUID order, before any connection/lot lock.
    holds: dict[UUID, PeerWindowHold] = {}
    acknowledged: list = []
    for receipt in body.receipts:
        hold = session.get(PeerWindowHold, receipt.window_id)
        if hold is None:
            # Owner decision 2026-12-07 (amends ADR-173): a receipt for a window that is not in
            # the database cannot settle. Acknowledge so the node queue moves, but keep the full
            # receipt as evidence for manual reconciliation (never charged here).
            logger.warning("window_receipt_unknown_acknowledged")
            keep_unsettled(session, node.id, receipt, "unknown_hold")
            acknowledged.append(receipt)
            continue
        if hold.node_id != node.id:
            # Owner decision 2026-12-07 (variant A): this node can never settle a window
            # held by another node; acknowledge without any ledger write, keeping the evidence.
            logger.warning("window_receipt_foreign_acknowledged")
            keep_unsettled(session, node.id, receipt, "foreign_node")
            acknowledged.append(receipt)
            continue
        holds[receipt.window_id] = hold
    candidates = list(
        session.scalars(
            select(PeerConnection)
            .where(
                PeerConnection.node_id == node.id,
                PeerConnection.state != "closed",
            )
            .order_by(PeerConnection.user_id, PeerConnection.id)
        )
    )
    owners = {hold.user_id for hold in holds.values()} | {c.user_id for c in candidates}
    for owner in sorted(owners):
        LedgerService._lock_owner(session, owner, active=False)
    for receipt in body.receipts:
        hold = holds.get(receipt.window_id)
        if hold is None:
            continue
        # ADR-173: a savepoint per receipt. Settlement writes the ledger; a failure part way
        # must leave nothing behind, and must not abort the node's other receipts.
        try:
            with session.begin_nested():
                settle_window(session, hold.user_id, receipt)
                connection = session.get(PeerConnection, hold.connection_id, populate_existing=True)
                if connection is not None and connection.window_id == hold.id:
                    connection.state = "closed"
        except POLL_ITEM_ERRORS as error:
            code = error_code(error)
            if code == "window_receipt_conflict":
                # Owner decision 2026-12-07 (variant A): the window is already settled from the
                # first receipt. The conflicting one is acknowledged WITHOUT a ledger write, so
                # it stops blocking the node's queue. The stored settlement stands.
                logger.warning("window_receipt_conflict_acknowledged")
                keep_unsettled(session, node.id, receipt, "conflict")
                acknowledged.append(receipt)
                continue
            poll_item_failed(code)
            continue
        acknowledged.append(receipt)
    session.flush()
    ready = runtime_ready(session, node.id, body.runtime_id)
    commands = []
    if not ready:
        for hold in session.scalars(
            select(PeerWindowHold)
            .outerjoin(
                PeerWindowReceipt,
                PeerWindowReceipt.window_id == PeerWindowHold.id,
            )
            .where(
                PeerWindowHold.node_id == node.id,
                PeerWindowHold.runtime_id != body.runtime_id,
                PeerWindowReceipt.window_id.is_(None),
            )
            .order_by(PeerWindowHold.created_at)
            .limit(16)
        ):
            try:
                grant = WindowGrant.model_validate(hold.grant)
            except ValueError:
                poll_item_failed("window_grant_invalid")
                continue
            commands.append(WindowCommand(operation="recover", grant=grant))
    else:
        reported = set(body.active_windows)
        for candidate in candidates:
            session.refresh(candidate, with_for_update=True)
            if candidate.state == "closed":
                continue
            # ADR-173: these checks only read. One connection's inconsistent data is skipped
            # (no command, state unchanged) instead of failing the whole node's poll.
            try:
                grant = current_grant(session, candidate)
                authorized = candidate.runtime_id == body.runtime_id and grant_authorized(
                    session, candidate, grant
                )
            except POLL_ITEM_ERRORS as error:
                poll_item_failed(error_code(error))
                continue
            if not authorized:
                candidate.state = "revoke_pending"
            if candidate.state == "revoke_pending":
                commands.append(WindowCommand(operation="revoke", grant=grant))
            elif candidate.window_id in reported:
                candidate.state = "active"
            elif candidate.state == "pending":
                commands.append(WindowCommand(operation="window", grant=grant))
            else:
                # An agent losing a supposedly active peer may not silently reopen it.
                candidate.state = "revoke_pending"
                commands.append(WindowCommand(operation="revoke", grant=grant))
        # ADR-168: the contract carries at most 32 commands. Revokes first (they free slots
        # and drain the backlog), then windows whose deadline is nearest; the rest stay due
        # and are sent by the next poll a second later.
        commands.sort(key=lambda item: (item.operation != "revoke", item.grant.not_after))
        commands = commands[:MAX_POLL_COMMANDS]
    session.flush()
    return WindowCommands(
        runtime_id=body.runtime_id,
        ready=ready,
        commands=commands,
        acknowledged_receipts=acknowledged,
    )
