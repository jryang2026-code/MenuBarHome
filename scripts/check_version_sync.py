#!/usr/bin/env python3
"""Verify VERSION matches the 5 Windows metadata files and download examples in user docs.

Checked manifests (6 total):
- VERSION
- windows/package.json
- windows/package-lock.json (top-level `version` and `packages[""].version`)
- windows/src-tauri/Cargo.toml (`[package]` `version`)
- windows/src-tauri/Cargo.lock (`menubarmijia-windows` `version`)
- windows/src-tauri/tauri.conf.json (`version`)

Checked user-doc download examples (4 files):
- README.md, README.zh-CN.md, docs/faq.md, docs/faq.zh-CN.md
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8")

ROOT = Path(__file__).resolve().parent.parent
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")
DOC_VERSION_FILES = (
    "README.md",
    "README.zh-CN.md",
    "docs/faq.md",
    "docs/faq.zh-CN.md",
)
DOC_DOWNLOAD_VER_RE = re.compile(
    r"MenuBarHome-(\d+\.\d+\.\d+)(?:\.dmg|-windows-x64-setup\.exe|-windows-x64\.msi)(?:\.sha256)?"
    r"|(?:such as|如)\s*`v(\d+\.\d+\.\d+)`"
)


def _read_json_version(path: Path) -> str | None:
    data = json.loads(path.read_text(encoding="utf-8"))
    val = data.get("version")
    return val.strip() if isinstance(val, str) and val.strip() else None


def _read_package_lock_versions(path: Path) -> tuple[str | None, str | None]:
    data = json.loads(path.read_text(encoding="utf-8"))
    top = data.get("version")
    root_pkg = ((data.get("packages") or {}).get("") or {}).get("version")
    return (
        top.strip() if isinstance(top, str) and top.strip() else None,
        root_pkg.strip() if isinstance(root_pkg, str) and root_pkg.strip() else None,
    )


def _read_cargo_toml_version(path: Path) -> str | None:
    in_package = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.startswith("["):
            in_package = line == "[package]"
            continue
        if in_package:
            m = re.match(r'^version\s*=\s*"([^"]+)"', line)
            if m:
                return m.group(1).strip()
    return None


def _read_cargo_lock_version(path: Path, package_name: str = "menubarmijia-windows") -> str | None:
    in_pkg = False
    is_self = False
    ver: str | None = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line == "[[package]]":
            if in_pkg and is_self and ver:
                return ver
            in_pkg = True
            is_self = False
            ver = None
            continue
        if line.startswith("["):
            if in_pkg and is_self and ver:
                return ver
            in_pkg = False
            is_self = False
            ver = None
            continue
        if in_pkg:
            m_name = re.match(r'^name\s*=\s*"([^"]+)"', line)
            if m_name:
                is_self = m_name.group(1) == package_name
                if is_self and ver:
                    return ver
                continue
            m_ver = re.match(r'^version\s*=\s*"([^"]+)"', line)
            if m_ver:
                ver = m_ver.group(1).strip()
                if is_self:
                    return ver
    if in_pkg and is_self and ver:
        return ver
    return None


def check_repo(root: Path = ROOT) -> tuple[str, int, list[str]]:
    errors: list[str] = []
    version_path = root / "VERSION"
    if not version_path.is_file():
        return "", 0, ["缺少根目录 VERSION 文件"]
    version = version_path.read_text(encoding="utf-8").strip()
    if not SEMVER_RE.match(version):
        return version, 0, [f"VERSION 必须是 x.y.z（当前：{version!r}）"]

    manifest_checks: list[tuple[str, str | None]] = []
    for rel in ("windows/package.json", "windows/src-tauri/tauri.conf.json"):
        p = root / rel
        if not p.is_file():
            errors.append(f"缺少版本元数据文件：{rel}")
        else:
            manifest_checks.append((rel, _read_json_version(p)))

    pkg_lock = root / "windows/package-lock.json"
    if not pkg_lock.is_file():
        errors.append("缺少版本元数据文件：windows/package-lock.json")
    else:
        top, root_pkg = _read_package_lock_versions(pkg_lock)
        manifest_checks.append(("windows/package-lock.json (version)", top))
        manifest_checks.append(('windows/package-lock.json (packages[""].version)', root_pkg))

    cargo_toml = root / "windows/src-tauri/Cargo.toml"
    if not cargo_toml.is_file():
        errors.append("缺少版本元数据文件：windows/src-tauri/Cargo.toml")
    else:
        manifest_checks.append(("windows/src-tauri/Cargo.toml", _read_cargo_toml_version(cargo_toml)))

    cargo_lock = root / "windows/src-tauri/Cargo.lock"
    if not cargo_lock.is_file():
        errors.append("缺少版本元数据文件：windows/src-tauri/Cargo.lock")
    else:
        manifest_checks.append(("windows/src-tauri/Cargo.lock", _read_cargo_lock_version(cargo_lock)))

    for label, found in manifest_checks:
        if found != version:
            errors.append(f"{label} 版本为 {found!r}，与 VERSION={version!r} 不一致")

    doc_hits = 0
    for rel in DOC_VERSION_FILES:
        doc_path = root / rel
        if not doc_path.is_file():
            errors.append(f"缺少文档文件：{rel}")
            continue
        file_hits = 0
        for lineno, line in enumerate(doc_path.read_text(encoding="utf-8").splitlines(), start=1):
            for m in DOC_DOWNLOAD_VER_RE.finditer(line):
                found = m.group(1) or m.group(2)
                file_hits += 1
                doc_hits += 1
                if found != version:
                    errors.append(
                        f"{rel}:{lineno}: 下载/校验示例版本 {found!r}（{m.group(0)}）与 VERSION={version!r} 不一致"
                    )
        if file_hits == 0:
            errors.append(f"{rel}: 未匹配到任何下载/校验版本示例（请核对版本示例格式）")

    return version, doc_hits, errors


def _write_fixture_repo(root: Path, ver: str = "1.5.1") -> None:
    (root / "VERSION").write_text(f"{ver}\n", encoding="utf-8")
    (root / "windows/src-tauri").mkdir(parents=True, exist_ok=True)
    (root / "docs").mkdir(parents=True, exist_ok=True)
    (root / "windows/package.json").write_text(json.dumps({"name": "menubarmijia-windows", "version": ver}), encoding="utf-8")
    (root / "windows/package-lock.json").write_text(
        json.dumps({"name": "menubarmijia-windows", "version": ver, "packages": {"": {"version": ver}}}),
        encoding="utf-8",
    )
    (root / "windows/src-tauri/tauri.conf.json").write_text(json.dumps({"version": ver}), encoding="utf-8")
    (root / "windows/src-tauri/Cargo.toml").write_text(f'[package]\nname = "menubarmijia-windows"\nversion = "{ver}"\n', encoding="utf-8")
    (root / "windows/src-tauri/Cargo.lock").write_text(
        f'[[package]]\nname = "other"\nversion = "0.1.0"\n\n[[package]]\nname = "menubarmijia-windows"\nversion = "{ver}"\n',
        encoding="utf-8",
    )
    (root / "README.md").write_text(f"Note: 1.1.7 -> 1.2.0.\nDownload MenuBarHome-{ver}.dmg\n", encoding="utf-8")
    (root / "README.zh-CN.md").write_text(f"历史 1.4.0。\n下载 MenuBarHome-{ver}-windows-x64.msi\n", encoding="utf-8")
    (root / "docs/faq.md").write_text(
        f"Every release (such as `v{ver}`) ships MenuBarHome-{ver}.dmg.sha256.\nMeasured on 1.4.0 (807).\n",
        encoding="utf-8",
    )
    (root / "docs/faq.zh-CN.md").write_text(
        f"每个 Release（如 `v{ver}`）附带 MenuBarHome-{ver}-windows-x64-setup.exe.sha256。\n",
        encoding="utf-8",
    )


def _run_self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        _write_fixture_repo(repo, "1.5.1")
        ver, hits, errs = check_repo(repo)
        assert ver == "1.5.1" and hits == 6 and not errs, f"baseline fixture should pass: {errs}"

        # Each Windows manifest mismatch must fail
        for rel, bad_content in (
            ("windows/package.json", json.dumps({"version": "1.5.0"})),
            ("windows/package-lock.json", json.dumps({"version": "1.5.1", "packages": {"": {"version": "1.5.0"}}})),
            ("windows/src-tauri/tauri.conf.json", json.dumps({"version": "1.5.0"})),
            ("windows/src-tauri/Cargo.toml", '[package]\nname = "menubarmijia-windows"\nversion = "1.5.0"\n'),
            ("windows/src-tauri/Cargo.lock", '[[package]]\nname = "menubarmijia-windows"\nversion = "1.5.0"\n'),
        ):
            _write_fixture_repo(repo, "1.5.1")
            (repo / rel).write_text(bad_content, encoding="utf-8")
            _, _, errs = check_repo(repo)
            assert any(rel in e for e in errs), f"expected {rel} mismatch error, got {errs}"

        # Doc download mismatch must fail
        _write_fixture_repo(repo, "1.5.1")
        (repo / "docs/faq.md").write_text("Every release (such as `v1.5.0`) ships MenuBarHome-1.5.0.dmg\n", encoding="utf-8")
        _, _, errs = check_repo(repo)
        assert len(errs) == 2 and all("docs/faq.md" in e for e in errs), f"expected 2 faq errors, got {errs}"

    print("✅ check_version_sync.py --self-test 通过")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify VERSION parity across manifests and user docs.")
    parser.add_argument("--self-test", action="store_true", help="Run offline self-tests.")
    args = parser.parse_args(argv)

    if args.self_test:
        return _run_self_test()

    version, doc_hits, errors = check_repo(ROOT)
    if errors:
        print("❌ 版本元数据或文档下载示例与 VERSION 不一致：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print(f"✅ 6 处版本元数据与 4 份文档的 {doc_hits} 处下载示例均与 VERSION={version} 一致。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
