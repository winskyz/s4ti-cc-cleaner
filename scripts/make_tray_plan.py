#!/usr/bin/env python3
"""Build a hash-bound Recycle Bin plan for an explicitly selected S4TI Tray file group.

Read-only with respect to Mods/Tray. Only the output files are written.
Windows 10/11, Python 3.10+ standard library.
"""
from __future__ import annotations
import argparse, datetime, hashlib, json, os, sys
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def plan_digest(manifest: dict) -> str:
    # The digest identifies the proposed actions and evidence, not when the report was printed.
    core = {k: v for k, v in manifest.items() if k not in ("created_at", "plan_sha256")}
    raw = json.dumps(core, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def inside_root(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
        return True
    except ValueError:
        return False


def file_action(path: Path, category: str, root: Path) -> dict:
    if not inside_root(path, root):
        raise ValueError(f"Path is outside its approved root: {path}")
    p = path.resolve()
    if not p.is_file():
        raise ValueError(f"Not an existing regular file: {p}")
    if p.is_symlink():
        raise ValueError(f"Reparse points/symlinks are not accepted: {p}")
    return {"name": p.name, "category": category, "path": str(p), "size": p.stat().st_size, "sha256": sha256_file(p)}


def build_plan(mods_root: Path, tray_root: Path, target: str, tray_files: list[str],
               usage_before: Path | None = None, evidence_dir: Path | None = None,
               extra_target: dict | None = None) -> dict:
    mods_root, tray_root = mods_root.resolve(), tray_root.resolve()
    if not mods_root.is_dir() or not tray_root.is_dir():
        raise ValueError("Both Mods and Tray roots must exist.")
    actions = []
    for name in tray_files:
        if Path(name).name != name:
            raise ValueError(f"--tray-file accepts a basename from S4TI's Files tab, not a path: {name}")
        actions.append(file_action(tray_root / name, "tray", tray_root))
    if len({a["path"].casefold() for a in actions}) != len(actions):
        raise ValueError("Duplicate Tray file in request.")
    if usage_before is not None and not usage_before.is_file():
        raise ValueError(f"Missing before-usage export: {usage_before}")
    target_obj = {"display_name": target}
    if extra_target:
        target_obj.update(extra_target)
    inputs = {}
    if usage_before is not None:
        inputs = {"usage_before_path": str(usage_before.resolve()), "usage_before_sha256": sha256_file(usage_before.resolve())}
    if evidence_dir is not None and evidence_dir.is_dir():
        inputs["evidence_sha256"] = {p.name: sha256_file(p) for p in sorted(evidence_dir.iterdir()) if p.is_file()}
    manifest = {
        "schema": "s4ti-character-cleanup-plan/1",
        "created_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "target": target_obj,
        "environment": {"mods_root": str(mods_root), "tray_root": str(tray_root)},
        "inputs": inputs,
        "actions": {"tray": actions, "mods": []},
        "totals": {"tray_files": len(actions), "tray_bytes": sum(a["size"] for a in actions), "mod_files": 0, "mod_bytes": 0},
        "note": "Tray plan only. Exclusive packages are determined by S4TI usage before/after removing this Tray group. All actions use the Windows Recycle Bin.",
    }
    manifest["plan_sha256"] = plan_digest(manifest)
    return manifest


def write_json(path: Path, obj: dict) -> None:
    path.resolve().parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mods-root", required=True, type=Path)
    ap.add_argument("--tray-root", required=True, type=Path)
    ap.add_argument("--name", required=True, help="Exact S4TI display name confirmed by the operator")
    ap.add_argument("--tray-file", action="append", required=True, help="One basename from S4TI Files tab; repeat for every listed file")
    ap.add_argument("--usage-before", type=Path)
    ap.add_argument("--evidence-dir", type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--creator", default="")
    ap.add_argument("--library-date", default="")
    ap.add_argument("--household-members", type=int)
    ap.add_argument("--tray-item-id", default="")
    ns = ap.parse_args()
    extra = {k: v for k, v in {"creator": ns.creator, "library_date_local": ns.library_date, "household_members": ns.household_members, "tray_item_id": ns.tray_item_id}.items() if v not in (None, "")}
    try:
        m = build_plan(ns.mods_root, ns.tray_root, ns.name, ns.tray_file, ns.usage_before, ns.evidence_dir, extra)
        write_json(ns.out, m)
    except Exception as e:
        print(f"PLAN REFUSED: {e}", file=sys.stderr)
        return 2
    print(f"PLAN {ns.out} sha256={m['plan_sha256']} tray_files={len(m['actions']['tray'])} bytes={m['totals']['tray_bytes']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
