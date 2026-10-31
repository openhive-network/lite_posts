#!/usr/bin/env python3
"""Checks openapi/lite-api.json: a valid OpenAPI 3 document whose /lite/<method> paths are
exactly the lite.* methods served.

lite_posts' own methods are read from the source: the `WHEN 'lite'` branch of the
dispatcher rebuild_intercept generates (db/hivemind_wrapper.sql), and lite.get_info's
method list, which must agree with it (get_info does not list itself). lite_social's come
from openapi/lite_social_methods.txt (its README's method table: lite_social is not
installed here). Each method's tag names the app that owns it: lite_posts for its own, lite_social
for the rest.

    scripts/check_openapi.py        # exit 1 and one line per finding when the spec is wrong

Needs openapi-spec-validator.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

from openapi_spec_validator import validate
from openapi_spec_validator.validation.exceptions import OpenAPIValidationError, ValidatorDetectError

_ROOT = Path(__file__).resolve().parent.parent
_SPEC = _ROOT / "openapi" / "lite-api.json"
_SOCIAL = _ROOT / "openapi" / "lite_social_methods.txt"
_WRAPPER = _ROOT / "db" / "hivemind_wrapper.sql"
_PREFIX = "/lite/"


def _intercept_lite_methods(sql: str) -> set[str]:
    branch = re.search(r"WHEN 'lite' THEN\n(.*?)RAISE EXCEPTION", sql, re.S)
    if branch is None:
        raise SystemExit(f"no `WHEN 'lite' THEN ... RAISE EXCEPTION` branch in {_WRAPPER}")
    methods = set()
    for cond in re.findall(r"_method\s+(?:IN\s*\(([^)]*)\)|=\s*('[^']*'))", branch.group(1)):
        methods.update(re.findall(r"'([^']*)'", "".join(cond)))
    return methods


def _get_info_methods(sql: str) -> set[str]:
    listed = re.search(r"__methods\s+JSONB\s*:=\s*jsonb_build_array\(([^)]*)\)", sql)
    if listed is None:
        raise SystemExit(f"no lite.get_info method list (__methods) in {_WRAPPER}")
    return set(re.findall(r"'([^']*)'", listed.group(1)))


def _social_methods() -> set[str]:
    lines = (line.strip() for line in _SOCIAL.read_text().splitlines())
    return {line for line in lines if line and not line.startswith("#")}


def _findings(spec: dict[str, Any]) -> list[str]:
    found: list[str] = []
    if not str(spec.get("openapi", "")).startswith("3."):
        found.append(f"not an OpenAPI 3 document: openapi is {spec.get('openapi')!r}")
    try:
        validate(spec)
    except OpenAPIValidationError as e:
        found.append(f"not a valid OpenAPI document: {e.message}")
    except ValidatorDetectError:
        found.append("not a valid OpenAPI document: no OpenAPI version it can validate")

    sql = _WRAPPER.read_text()
    own = _intercept_lite_methods(sql)
    info = _get_info_methods(sql)
    if own - {"get_info"} != info:
        found.append(f"lite.get_info lists {sorted(info)} but the intercept serves {sorted(own - {'get_info'})} besides it")
    social = _social_methods()

    paths = spec.get("paths", {})
    for path in paths:
        if not path.startswith(_PREFIX):
            found.append(f"path {path} is not {_PREFIX}<method>")
    documented = {p[len(_PREFIX):] for p in paths if p.startswith(_PREFIX)}
    for method in sorted((own | social) - documented):
        found.append(f"lite.{method} is served but not in the spec")
    for method in sorted(documented - own - social):
        found.append(f"lite.{method} is in the spec but neither lite_posts nor lite_social serves it")

    for method in sorted(documented):
        operation = paths[_PREFIX + method]
        if set(operation) != {"post"}:
            found.append(f"{_PREFIX}{method} must have exactly one operation, post")
            continue
        owner = "lite_posts" if method in own else "lite_social"
        if operation["post"].get("tags") != [owner]:
            found.append(f"{_PREFIX}{method} must be tagged [{owner}]")
    return found


def main() -> int:
    try:
        spec = json.loads(_SPEC.read_text())
    except json.JSONDecodeError as e:
        print(f"{_SPEC}: not JSON: {e}")
        return 1
    found = _findings(spec)
    for line in found:
        print(f"{_SPEC.relative_to(_ROOT)}: {line}")
    if not found:
        print(f"{_SPEC.relative_to(_ROOT)}: valid, {len(spec['paths'])} lite.* methods")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
