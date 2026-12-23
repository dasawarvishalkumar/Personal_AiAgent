"""Round-trip channel between the agent loop and the phone.

The agent proposes a device action over SSE, then *awaits* the result here.
The phone executes it (after user confirmation for tier>=2) and POSTs the
outcome to /api/v1/actions/{id}/result, which resolves the future.

A result can only be delivered by the device the action was sent to, and only
once. In-memory by design: single-process, single-owner backend.
"""

import asyncio
from dataclasses import dataclass


@dataclass
class ActionResult:
    ok: bool
    result: str


class ActionBus:
    def __init__(self) -> None:
        self._pending: dict[str, tuple[str | None, asyncio.Future[ActionResult]]] = {}

    def register(self, action_id: str, device_id: str | None) -> "asyncio.Future[ActionResult]":
        fut: asyncio.Future[ActionResult] = asyncio.get_running_loop().create_future()
        self._pending[action_id] = (device_id, fut)
        return fut

    def resolve(
        self, action_id: str, device_id: str | None, ok: bool, result: str
    ) -> bool:
        """Deliver a phone-reported result. False if unknown / wrong device / replay."""
        entry = self._pending.get(action_id)
        if entry is None:
            return False
        owner, fut = entry
        if owner is not None and owner != device_id:
            return False
        if fut.done():
            return False
        fut.set_result(ActionResult(ok, result))
        return True

    def discard(self, action_id: str) -> None:
        self._pending.pop(action_id, None)

    def pending_count(self) -> int:
        return len(self._pending)


bus = ActionBus()
