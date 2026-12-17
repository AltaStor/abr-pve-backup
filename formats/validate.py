#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

"""Checks run, result, collection and report files against the v1 schemas: validate.py FILE...

The schema is picked by the file's "format" field. Exits non-zero when any file fails.
"""

import json
import pathlib
import sys

from jsonschema import Draft202012Validator
from referencing import Registry, Resource

HERE = pathlib.Path(__file__).resolve().parent
SCHEMAS = {
    "abr-pve-run": json.loads((HERE / "run.schema.json").read_text()),
    "abr-pve-result": json.loads((HERE / "result.schema.json").read_text()),
    "abr-pve-collection": json.loads((HERE / "collection.schema.json").read_text()),
    "abr-pve-report": json.loads((HERE / "report.schema.json").read_text()),
}
REGISTRY = Registry().with_resources((schema["$id"], Resource.from_contents(schema)) for schema in SCHEMAS.values())

failed = 0
for name in sys.argv[1:]:
    document = json.loads(pathlib.Path(name).read_text())
    schema = SCHEMAS.get(document.get("format"))
    if schema is None:
        print(f"{name}: unknown format {document.get('format')!r}")
        failed += 1
        continue
    Draft202012Validator.check_schema(schema)
    errors = sorted(Draft202012Validator(schema, registry=REGISTRY).iter_errors(document), key=lambda e: list(e.path))
    for error in errors:
        print(f"{name}: {'/'.join(map(str, error.path)) or '(root)'}: {error.message}")
    print(f"{name}: {'ok' if not errors else f'{len(errors)} errors'}")
    failed += bool(errors)
sys.exit(1 if failed else 0)
