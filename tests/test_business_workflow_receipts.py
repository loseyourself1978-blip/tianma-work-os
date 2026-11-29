"""The broad regression starts only after the installed user journeys have evidence."""
import hashlib
import json

from scripts.verify_business_workflows import LIVE_PROVIDER_SCENARIOS, REQUIRED, inspect


def test_business_receipts_belong_to_the_tested_installation(tmp_path):
    installer = tmp_path / "engineering.dmg"
    installer.write_bytes(b"installer fixture")
    digest = hashlib.sha256(installer.read_bytes()).hexdigest()
    checklist = tmp_path / "checklist.json"
    rows = [
        dict(id=name, goal=name, criterion="expected outcome", result="fixture",
             state="passed", candidate_sha256=digest, evidence=[f"{name}.json"],
             observed_with="installed-live-provider" if name in LIVE_PROVIDER_SCENARIOS else "installed")
        for name in sorted(REQUIRED)
    ]

    for row in rows:
        (tmp_path / row["evidence"][0]).write_text(json.dumps({
            "scenarios": [row["id"]], "installer_sha256": digest,
            "observed_with": row["observed_with"],
        }))

    def verify():
        checklist.write_text(json.dumps(rows))
        return inspect(checklist, installer)

    assert verify() == []
    delivery = next(row for row in rows if row["id"] == "deliver")
    delivery["evidence"] = ["install.json"]
    assert any("no matching installed observation" in error for error in verify())
    delivery["evidence"] = ["deliver.json"]
    receipt_file = tmp_path / "deliver.json"
    original = receipt_file.read_text()
    receipt_file.write_text(original.replace(digest, "0" * 64))
    assert any("no matching installed observation" in error for error in verify())
    receipt_file.write_text(original)
    delivery.update(observed_with="controlled")
    assert any(error.startswith("deliver:") for error in verify())
    delivery.update(observed_with="installed")
    assert any("live provider" in error for error in verify())
    delivery.update(observed_with="installed-live-provider")
    rows.remove(next(row for row in rows if row["id"] == "continue"))
    assert "continue: missing scenario" in verify()
    installer.write_bytes(b"replacement build")
    assert any("different installer" in error for error in verify())
