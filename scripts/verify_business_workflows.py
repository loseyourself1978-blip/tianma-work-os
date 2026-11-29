"""Check the installed product's workflow receipts before the broad release regression."""
import argparse
import hashlib
import json
import sys
from pathlib import Path


REQUIRED = {
    "install", "upgrade-login", "new-and-login", "roster", "folder-draft",
    "language", "stop-reopen", "restore-output", "deliver", "continue",
    "paired", "web-codex", "recovery", "pet-visible", "pet-task",
    "switch-providers", "pet-wardrobe-stage", "workbench-options",
}
LIVE_PROVIDER_SCENARIOS = {
    "new-and-login", "deliver", "continue", "paired", "web-codex",
    "recovery", "pet-task", "workbench-options",
}


def inspect(checklist, installer):
    rows = json.loads(checklist.read_text(encoding="utf-8"))
    if not isinstance(rows, list):
        raise ValueError("The checklist must be a list of business scenarios.")
    with installer.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    root = checklist.parent.resolve()
    problems = []
    seen = set()
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not row["id"].strip():
            raise ValueError("A business scenario is missing its ID.")
        name = row["id"]
        if name in seen:
            problems.append(f"{name}: duplicate scenario")
        seen.add(name)
        if row.get("candidate_sha256") != digest:
            problems.append(f"{name}: evidence refers to a different installer")
        if row.get("state") != "passed":
            problems.append(f"{name}: {row.get('state', 'untested')}")
        elif row.get("observed_with") not in {"installed", "installed-live-provider"}:
            problems.append(f"{name}: a passing business result requires an installed-product observation")
        elif name in LIVE_PROVIDER_SCENARIOS and row["observed_with"] != "installed-live-provider":
            problems.append(f"{name}: the live provider outcome still needs verification")
        if not all(isinstance(row.get(k), str) and row[k].strip() for k in ("goal", "criterion", "result")):
            problems.append(f"{name}: specify the goal, expected outcome and observed result")
        references = row.get("evidence")
        if not isinstance(references, list) or not references:
            problems.append(f"{name}: no supporting receipts")
            continue
        observed = False
        for entry in references:
            if not isinstance(entry, str) or Path(entry).is_absolute():
                problems.append(f"{name}: expected a relative receipt path")
                continue
            path = (root / entry).resolve()
            if not path.is_relative_to(root) or not path.is_file() or not path.stat().st_size:
                problems.append(f"{name}: missing or invalid receipt {entry}")
                continue
            if row.get("state") != "passed" or path.suffix.lower() != ".json":
                continue
            try:
                receipt = json.loads(path.read_text(encoding="utf-8"))
            except (ValueError, UnicodeError):
                continue
            if (isinstance(receipt, dict)
                    and receipt.get("installer_sha256") == digest
                    and isinstance(receipt.get("scenarios"), list)
                    and name in receipt["scenarios"]
                    and receipt.get("observed_with") == row.get("observed_with")):
                observed = True
        if row.get("state") == "passed" and not observed:
            problems.append(f"{name}: no matching installed observation for this scenario and installer")
    problems.extend(f"{name}: missing scenario" for name in sorted(REQUIRED - seen))
    return problems


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checklist", required=True, type=Path)
    parser.add_argument("--installer", required=True, type=Path)
    args = parser.parse_args()
    try:
        errors = inspect(args.checklist, args.installer)
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
    if errors:
        sys.exit("\n".join(errors))
    print("All listed business workflows have passing receipts for this installer.")
