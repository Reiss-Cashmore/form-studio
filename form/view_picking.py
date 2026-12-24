"""Face/edge picking metadata helpers for GET /api/projects/<id>/view?pick=1 (Phase 8).

Pure standard library: this module is imported by the HTTP server and must stay importable without OCCT or
build123d. The OCCT extraction itself lives in the kernel worker (form/kernel.py `_picking`).
"""
from __future__ import annotations

import base64
import binascii
import math
import struct
import sys
from array import array

PICK_TRUE = ("1", "true")
PICK_FALSE = ("", "0", "false")


def parse_pick(value) -> bool:
    """Parse the strict `pick` query parameter.

    "1" / "true" (case-insensitive) -> True. Omitted (None), "" / "0" / "false" -> False.
    Any other value is invalid and raises ValueError.
    """
    if value is None:
        return False
    if isinstance(value, bool):
        return value
    if not isinstance(value, str):
        raise ValueError(f"Invalid pick value {value!r}: use 1 or true.")
    v = value.lower()
    if v in PICK_TRUE:
        return True
    if v in PICK_FALSE:
        return False
    raise ValueError(f"Invalid pick value {value!r}: use 1 or true (case-insensitive), or 0, false or omit it.")


def encode_face_ids(face_ids) -> str:
    """Encode face indices as base64 of a little-endian uint32 array."""
    vals = []
    for v in face_ids:
        if isinstance(v, bool) or not isinstance(v, int):
            raise ValueError(f"face id must be an integer, got {v!r}")
        if not 0 <= v <= 0xFFFFFFFF:
            raise ValueError(f"face id out of uint32 range: {v}")
        vals.append(v)
    if array("I").itemsize == 4:
        a = array("I", vals)
        if sys.byteorder != "little":
            a.byteswap()
        raw = a.tobytes()
    else:
        raw = struct.pack(f"<{len(vals)}I", *vals)
    return base64.b64encode(raw).decode("ascii")


def decode_face_ids(encoded: str) -> list[int]:
    """Decode a base64 little-endian uint32 array to a list of integer face indices."""
    if not isinstance(encoded, str):
        raise ValueError("face_ids must be a base64 string")
    try:
        raw = base64.b64decode(encoded.encode("ascii"), validate=True)
    except (ValueError, binascii.Error, UnicodeEncodeError) as e:
        raise ValueError("face_ids is not valid base64") from e
    if len(raw) % 4:
        raise ValueError("face_ids byte length is not a multiple of 4")
    if not raw:
        return []
    if array("I").itemsize == 4:
        a = array("I")
        a.frombytes(raw)
        if sys.byteorder != "little":
            a.byteswap()
        return list(a)
    return list(struct.unpack(f"<{len(raw) // 4}I", raw))


def validate_face_ids(encoded: str, triangle_count: int | None = None) -> list[int]:
    """Decode face_ids and, when given, check its length equals the mesh triangle count."""
    ids = decode_face_ids(encoded)
    if triangle_count is not None and len(ids) != int(triangle_count):
        raise ValueError(f"face_ids has {len(ids)} entries, expected {int(triangle_count)} triangles")
    return ids


def _vec3(value, name: str) -> list[float]:
    if not isinstance(value, (list, tuple)) or len(value) != 3:
        raise ValueError(f"{name} must be a list of 3 numbers")
    out = []
    for n in value:
        if isinstance(n, bool) or not isinstance(n, (int, float)) or not math.isfinite(float(n)):
            raise ValueError(f"{name} must contain finite numbers")
        out.append(float(n))
    return out


def validate_picking(payload) -> dict:
    """Validate the `picking` metadata shape returned by /view?pick=1 and return it.

    Faces are a JSON object keyed by string OCCT face id (sparse ids are legal); edges are a list. Raises
    ValueError naming the bad field when the shape is wrong.
    """
    if not isinstance(payload, dict):
        raise ValueError("picking must be an object")
    faces = payload.get("faces")
    edges = payload.get("edges")
    if not isinstance(faces, dict):
        raise ValueError("picking.faces must be an object keyed by string face id")
    if not isinstance(edges, list):
        raise ValueError("picking.edges must be a list")
    for key, rec in faces.items():
        if not isinstance(key, str) or not key.isdigit():
            raise ValueError(f"picking.faces key must be a string integer id, got {key!r}")
        if not isinstance(rec, dict):
            raise ValueError(f"picking.faces[{key!r}] must be an object")
        fid = rec.get("id")
        if isinstance(fid, bool) or not isinstance(fid, int) or str(fid) != key:
            raise ValueError(f"picking.faces[{key!r}].id must equal the key")
        if not isinstance(rec.get("feature"), str):
            raise ValueError(f"picking.faces[{key!r}].feature must be a string")
        part = rec.get("part")
        if part is not None and not isinstance(part, str):
            raise ValueError(f"picking.faces[{key!r}].part must be a string or null")
        if not isinstance(rec.get("kind"), str):
            raise ValueError(f"picking.faces[{key!r}].kind must be a string")
        _vec3(rec.get("center"), f"picking.faces[{key!r}].center")
        _vec3(rec.get("normal"), f"picking.faces[{key!r}].normal")
        area = rec.get("area")
        if isinstance(area, bool) or not isinstance(area, (int, float)) or not math.isfinite(float(area)) or area < 0:
            raise ValueError(f"picking.faces[{key!r}].area must be a non-negative finite number")
    for i, rec in enumerate(edges):
        if not isinstance(rec, dict):
            raise ValueError(f"picking.edges[{i}] must be an object")
        eid = rec.get("id")
        if isinstance(eid, bool) or not isinstance(eid, int) or eid < 0:
            raise ValueError(f"picking.edges[{i}].id must be a non-negative integer")
        if not isinstance(rec.get("feature"), str):
            raise ValueError(f"picking.edges[{i}].feature must be a string")
        part = rec.get("part")
        if part is not None and not isinstance(part, str):
            raise ValueError(f"picking.edges[{i}].part must be a string or null")
        if not isinstance(rec.get("kind"), str):
            raise ValueError(f"picking.edges[{i}].kind must be a string")
        for field in ("p0", "p1", "mid"):
            _vec3(rec.get(field), f"picking.edges[{i}].{field}")
    return payload
