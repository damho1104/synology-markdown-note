"""Install the library action endpoint inside create_app, after its guards.

The host app supplies its existing Origin/JSON middleware and NasError handler.
No import of main or nas occurs during module initialization.

Payloads:
* note: id/version, favorite(bool), tags(list[str]), move(notebook id),
  trash/restore(no value).
* notebook: create(name, optional value=existing stack name), rename(id/name),
  move(id/value=existing stack name, or "" to ungroup).
* stack: create(name/value=nonempty notebook id list), rename(id=old name/name).
  Stack names are Unicode text, never NAS object identifiers.
"""
from __future__ import annotations

import uuid
from typing import Literal

from fastapi import HTTPException, Query, Request, Response
from pydantic import BaseModel, ConfigDict, Field, model_validator

from .library_nas import LibraryPreflightError, TrashDeleteTargetUnavailable


def _text(value, *, empty: bool = False) -> bool:
    return (isinstance(value, str) and (bool(value) or empty) and len(value) <= 256
            and value == value.strip() and not any(ord(c) < 32 or ord(c) == 127 for c in value))


class LibraryActionInput(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")

    kind: Literal["note", "notebook", "stack"]
    id: str | None = Field(default=None, max_length=256)
    action: Literal["favorite", "tags", "trash", "restore", "move", "create", "rename", "delete"]
    version: str | None = Field(default=None, max_length=128)
    value: str | bool | list[str] | None = None
    name: str | None = Field(default=None, max_length=256)

    @model_validator(mode="after")
    def valid_action(self):
        valid = False
        if self.kind == "note":
            if not _text(self.id) or not _text(self.version) or self.name is not None:
                raise ValueError("NOTE_ID_AND_VERSION_REQUIRED")
            if self.action == "favorite":
                valid = type(self.value) is bool
            elif self.action == "tags":
                valid = (isinstance(self.value, list) and len(self.value) <= 500
                         and all(_text(v) for v in self.value)
                         and len(self.value) == len(set(self.value)))
            elif self.action == "move":
                valid = _text(self.value)
            elif self.action in {"trash", "restore"}:
                valid = self.value is None
        elif self.version is None:
            if self.action == "create":
                valid = self.id is None and _text(self.name)
                if self.kind == "stack":
                    valid = (valid and isinstance(self.value, list) and 0 < len(self.value) <= 500
                             and all(_text(v) for v in self.value)
                             and len(self.value) == len(set(self.value)))
                else:
                    valid = valid and (self.value is None or _text(self.value, empty=True))
            elif self.action == "rename":
                valid = _text(self.id) and _text(self.name) and self.value is None
            elif self.action == "delete":
                valid = _text(self.id) and self.name is None and self.value is None
            elif self.kind == "notebook" and self.action == "move":
                valid = _text(self.id) and self.name is None and _text(self.value, empty=True)
        if not valid:
            raise ValueError("INVALID_LIBRARY_ACTION")
        return self


def install_library_routes(app, *, nas, read_nas, nas_access, csrf_guard, checked_id, store):
    """Register inside create_app BEFORE app.mount("/"), using its guards/Store.

    Notes use the editor's exact target key (the NAS note ID). Catalog writes
    share one owner-scoped key, so an uncertain rename/create/move also blocks
    overlapping grouping changes until explicitly reviewed via existing /writes.
    """
    def apply_action(request, response, *, base, owner, command, target, note_id, title):
        from .nas import NasError

        operation_id = str(uuid.uuid4())
        if not store.start_write(operation_id, owner, target, note_id, title, command):
            raise HTTPException(409, detail="WRITE_REVIEW_REQUIRED")

        def preflight(url, login):
            if url != base:
                raise HTTPException(409, detail="REMOTE_CHANGED")
            return nas.preflight_library_action(url, login, command)

        started = False
        try:
            plan = read_nas(request, response, preflight)
            # read_nas alone may reauthenticate: never replay the mutation through
            # it, and never retain the preflight's possibly expired SID.
            active_base, active, active_owner, active_csrf, _, _ = nas_access(request, response)
            csrf_guard(request, active_csrf)
            if active_base != base or active_owner != owner or (plan is not None and plan.base != base):
                raise HTTPException(409, detail="REMOTE_CHANGED")
            if plan is not None:
                started = True
                nas.apply_library_action(active_base, active, plan)
            store.finish_write(operation_id, uncertain=False)
            return started
        except Exception as exc:
            rejected = isinstance(exc, TrashDeleteTargetUnavailable)
            try:
                store.finish_write(operation_id, uncertain=started and not rejected)
            except Exception as store_exc:
                # A failed status update leaves the original durable pending
                # reservation in place. It must not mask post-send uncertainty.
                if started:
                    raise NasError("WRITE_UNCERTAIN") from store_exc
                raise
            if rejected:
                raise HTTPException(503, detail="TRASH_STATUS_UNAVAILABLE") from exc
            if started:
                raise NasError("WRITE_UNCERTAIN") from exc
            if isinstance(exc, LibraryPreflightError):
                raise HTTPException(exc.status_code, detail=exc.code) from exc
            raise

    @app.post("/api/library/action")
    def library_action(body: LibraryActionInput, request: Request, response: Response):
        base, _, owner, csrf, _, _ = nas_access(request, response)
        csrf_guard(request, csrf)
        if body.kind in {"note", "notebook"} and body.id is not None:
            checked_id(body.id)
        if body.kind == "note" and body.action == "move":
            checked_id(body.value)
        if body.kind == "stack" and body.action == "create":
            for notebook_id in body.value:
                checked_id(notebook_id)
        # Stack id is its original arbitrary Unicode name.
        target = body.id if body.kind == "note" else "library:catalog"
        if body.kind == "notebook" and body.action == "delete":
            target = store.NOTEBOOK_DELETE_TARGET
        apply_action(request, response, base=base, owner=owner, command=body.model_dump(),
                     target=target, note_id=body.id if body.kind == "note" else None,
                     title=body.name or body.id or body.action)
        return {"ok": True}

    @app.delete("/api/notes/{note_id}/trash")
    def delete_trashed_note(note_id: str, request: Request, response: Response,
                            version: str | None = Query(default=None, min_length=1, max_length=128)):
        base, _, owner, csrf, _, _ = nas_access(request, response)
        csrf_guard(request, csrf)
        checked_id(note_id)
        if version is not None and not _text(version):
            raise HTTPException(422, detail="INVALID_NOTE_VERSION")
        command = {"kind": "note", "action": "permanent_delete", "id": note_id, "version": version}
        deleted = apply_action(request, response, base=base, owner=owner, command=command,
                               target=note_id, note_id=note_id, title=note_id)
        return {"deleted": True} if deleted else {"deleted": False, "local_only": True}
