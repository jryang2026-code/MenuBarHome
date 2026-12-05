#!/usr/bin/env python3

from __future__ import annotations
import argparse
import hashlib
import json
import pathlib
import re
import sys
import tempfile

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
KEY_RE = re.compile(r'updateSigningPublicKeyBase64\s*=\s*"([^"]+)"')
ROOT = pathlib.Path(__file__).resolve().parents[1]
PUBLIC_KEY_SOURCE = ROOT / "Sources/MijiaCore/UpdateChecker.swift"
GOLDEN = ROOT / "scripts/testdata/MenuBarHome-1.1.7.update.json"


def public_key() -> str:
    match = KEY_RE.search(PUBLIC_KEY_SOURCE.read_text(encoding="utf-8"))
    if not match:
        raise SystemExit(f"无法从 {PUBLIC_KEY_SOURCE} 读取 updateSigningPublicKeyBase64")
    return match.group(1)


def version_key(text: str) -> tuple[int, int, int]:
    major, minor, patch = text.split(".")
    return int(major), int(minor), int(patch)


def canonical_bytes(version: str, min_from: str, key_id: str, digests: tuple[str, ...]) -> bytes:
    """Three digests (DMG, EXE, MSI) for a full release, one (DMG) for a macOS-only release."""
    if len(digests) not in (1, 3):
        raise SystemExit("清单只能是 3 个安装包（完整发布）或 1 个 DMG（仅 macOS）")
    if not VERSION_RE.fullmatch(version) or not VERSION_RE.fullmatch(min_from):
        raise SystemExit("版本必须是 x.y.z")
    if version_key(min_from) > version_key(version):
        raise SystemExit("min_from 不能高于 version")
    for digest in digests:
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise SystemExit("SHA-256 必须是 64 位小写十六进制")
    document = {
        "version": version,
        "min_from": min_from,
        "key_id": key_id,
        "files": [{"platform": "macos", "file": f"MenuBarHome-{version}.dmg", "sha256": digests[0]}],
    }
    if len(digests) == 3:
        document["files"] += [
            {
                "platform": "windows",
                "file": f"MenuBarHome-{version}-windows-x64-setup.exe",
                "sha256": digests[1],
            },
            {"platform": "windows", "file": f"MenuBarHome-{version}-windows-x64.msi", "sha256": digests[2]},
        ]
    return (json.dumps(document, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")


def canonical_macos_arch_bytes(
    version: str, min_from: str, key_id: str,
    universal_digest: str, arm64_digest: str, arm64_size: int, x86_64_digest: str, x86_64_size: int,
) -> bytes:
    """Companion signed manifest for >=1.6.0 macOS single-arch DMGs (keeps v1 .update.json unchanged)."""
    if not VERSION_RE.fullmatch(version) or not VERSION_RE.fullmatch(min_from):
        raise SystemExit("版本必须是 x.y.z")
    if version_key(min_from) > version_key(version):
        raise SystemExit("min_from 不能高于 version")
    for digest in (universal_digest, arm64_digest, x86_64_digest):
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise SystemExit("SHA-256 必须是 64 位小写十六进制")
    if arm64_size <= 0 or x86_64_size <= 0:
        raise SystemExit("单架构 DMG 字节大小必须大于 0")
    document = {
        "version": version,
        "min_from": min_from,
        "key_id": key_id,
        "files": [{"platform": "macos", "file": f"MenuBarHome-{version}.dmg", "sha256": universal_digest}],
        "arch_packages": {
            "macos_arm64": {"file": f"MenuBarHome-{version}-arm64.dmg", "sha256": arm64_digest, "size": arm64_size},
            "macos_x86_64": {"file": f"MenuBarHome-{version}-x86_64.dmg", "sha256": x86_64_digest, "size": x86_64_size},
        },
    }
    return (json.dumps(document, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")


def package_names(version: str) -> tuple[str, str, str]:
    return (
        f"MenuBarHome-{version}.dmg",
        f"MenuBarHome-{version}-windows-x64-setup.exe",
        f"MenuBarHome-{version}-windows-x64.msi",
    )


def macos_arch_package_names(version: str) -> tuple[str, str]:
    return (
        f"MenuBarHome-{version}-arm64.dmg",
        f"MenuBarHome-{version}-x86_64.dmg",
    )


def version_from_dmg(path: pathlib.Path) -> str:
    name = path.name
    prefix = "MenuBarHome-"
    suffix = ".dmg"
    if not (name.startswith(prefix) and name.endswith(suffix)):
        raise SystemExit("DMG 文件名必须是 MenuBarHome-<version>.dmg")
    version = name[len(prefix) : -len(suffix)]
    if not VERSION_RE.fullmatch(version):
        raise SystemExit(f"DMG 版本不是 x.y.z：{version}")
    return version


def file_sha256(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_sidecar(package: pathlib.Path) -> str:
    if not package.is_file() or package.stat().st_size == 0:
        raise SystemExit(f"安装包缺失或为空：{package.name}")
    sidecar = pathlib.Path(str(package) + ".sha256")
    if not sidecar.is_file() or sidecar.stat().st_size == 0:
        raise SystemExit(f"校验文件缺失或为空：{sidecar.name}")
    parts = sidecar.read_text(encoding="utf-8").split()
    if len(parts) < 2:
        raise SystemExit(f"无法解析校验文件：{sidecar.name}")
    digest = parts[0].lower()
    name = parts[1].lstrip("*")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise SystemExit(f"校验文件中的 SHA-256 格式错误：{sidecar.name}")
    if name != package.name:
        raise SystemExit(f"{sidecar.name} 指向 {name}，预期 {package.name}")
    actual = file_sha256(package)
    if digest != actual:
        raise SystemExit(f"SHA-256 不匹配：{package.name}（期望 {digest}，实际 {actual}）")
    return actual


def encode(
    min_from: str,
    dmg: pathlib.Path,
    exe: pathlib.Path | None,
    msi: pathlib.Path | None,
    *,
    dmg_arm64: pathlib.Path | None = None,
    dmg_x86_64: pathlib.Path | None = None,
) -> None:
    """Without EXE and MSI the manifest covers the DMG only (a macOS-only release)."""
    if not VERSION_RE.fullmatch(min_from):
        raise SystemExit("min-from 必须是 x.y.z")
    version = version_from_dmg(dmg)
    if (exe is None) != (msi is None):
        raise SystemExit("EXE 与 MSI 要么都给，要么都不给（仅 macOS 发布）")
    if (dmg_arm64 is None) != (dmg_x86_64 is None):
        raise SystemExit("--dmg-arm64 与 --dmg-x86-64 要么都给，要么都不给")
    packages = [dmg]
    if exe is not None and msi is not None:
        _, exe_name, msi_name = package_names(version)
        if exe.name != exe_name or msi.name != msi_name:
            raise SystemExit("EXE 与 MSI 必须带上与 DMG 相同的版本")
        packages += [exe, msi]
    key = public_key()
    digests = tuple(read_sidecar(path) for path in packages)
    body = canonical_bytes(version, min_from, key, digests)
    dmg.with_name(f"MenuBarHome-{version}.update.json").write_bytes(body)

    if dmg_arm64 is not None and dmg_x86_64 is not None:
        arm64_name, x86_64_name = macos_arch_package_names(version)
        if dmg_arm64.name != arm64_name or dmg_x86_64.name != x86_64_name:
            raise SystemExit(f"单架构 DMG 文件名必须是 {arm64_name} 与 {x86_64_name}")
        arm64_digest = read_sidecar(dmg_arm64)
        x86_64_digest = read_sidecar(dmg_x86_64)
        arch_body = canonical_macos_arch_bytes(
            version, min_from, key, digests[0],
            arm64_digest, dmg_arm64.stat().st_size, x86_64_digest, dmg_x86_64.stat().st_size,
        )
        dmg.with_name(f"MenuBarHome-{version}-macos.update.json").write_bytes(arch_body)


def check_fields(
    version: str,
    directory: pathlib.Path,
    *,
    require_all_platforms: bool = False,
    require_arch_packages: bool = False,
) -> None:
    if not VERSION_RE.fullmatch(version):
        raise SystemExit("版本必须是 x.y.z")
    manifest_path = directory / f"MenuBarHome-{version}.update.json"
    raw = manifest_path.read_bytes()
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise SystemExit(f"无法解析更新清单：{error}") from error
    min_from = parsed.get("min_from") if isinstance(parsed, dict) else None
    if not isinstance(min_from, str):
        raise SystemExit("清单缺少 min_from")
    files = parsed.get("files")
    count = len(files) if isinstance(files, list) else 0
    if require_all_platforms and count != 3:
        raise SystemExit(
            f"完整双端发布的更新清单必须包含全部 3 个安装包（DMG/EXE/MSI），当前 files 数量为 {count}"
        )
    key = public_key()
    packages = [directory / name for name in package_names(version)][: 1 if count == 1 else 3]
    digests = tuple(read_sidecar(path) for path in packages)
    expected = canonical_bytes(version, min_from, key, digests)
    if raw != expected:
        raise SystemExit("更新清单与安装包和校验文件不一致")

    arch_manifest_path = directory / f"MenuBarHome-{version}-macos.update.json"
    if require_arch_packages and not arch_manifest_path.is_file():
        raise SystemExit(f"缺少 macOS 单架构更新清单：{arch_manifest_path.name}")
    if arch_manifest_path.is_file():
        arch_raw = arch_manifest_path.read_bytes()
        try:
            arch_parsed = json.loads(arch_raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise SystemExit(f"无法解析 macOS 单架构更新清单：{error}") from error
        arch_min_from = arch_parsed.get("min_from") if isinstance(arch_parsed, dict) else None
        if arch_min_from != min_from:
            raise SystemExit("macOS 单架构更新清单的 min_from 与主清单不一致")
        arm64_name, x86_64_name = macos_arch_package_names(version)
        dmg_arm64 = directory / arm64_name
        dmg_x86_64 = directory / x86_64_name
        arm64_digest = read_sidecar(dmg_arm64)
        x86_64_digest = read_sidecar(dmg_x86_64)
        expected_arch = canonical_macos_arch_bytes(
            version, min_from, key, digests[0],
            arm64_digest, dmg_arm64.stat().st_size, x86_64_digest, dmg_x86_64.stat().st_size,
        )
        if arch_raw != expected_arch:
            raise SystemExit("macOS 单架构更新清单与单架构 DMG 或校验文件不一致")


def _write_pkg(directory: pathlib.Path, name: str, payload: bytes) -> pathlib.Path:
    path = directory / name
    path.write_bytes(payload)
    digest = hashlib.sha256(payload).hexdigest()
    pathlib.Path(str(path) + ".sha256").write_text(f"{digest}  {name}\n", encoding="utf-8")
    return path


def self_test() -> None:
    golden_body = canonical_bytes(
        "1.1.7",
        "1.0.0",
        public_key(),
        ("a" * 64, "b" * 64, "c" * 64),
    )
    # Git for Windows checks text out with CRLF; the canonical golden is LF.
    golden = GOLDEN.read_bytes().replace(b"\r\n", b"\n")
    if golden_body != golden or len(golden) != 523:
        raise SystemExit(
            f"canonical_bytes 与黄金清单不一致：生成 {len(golden_body)} 字节，文件 {len(golden)} 字节"
        )
    try:
        canonical_bytes("1.2.3", "9.9.9", public_key(), ("a" * 64, "b" * 64, "c" * 64))
    except SystemExit as error:
        if "min_from" not in str(error):
            raise
    else:
        raise SystemExit("min_from 高于 version 时 canonical_bytes 仍成功")
    with tempfile.TemporaryDirectory() as tmp:
        directory = pathlib.Path(tmp)
        version = "1.2.3"
        names = package_names(version)
        payloads = (b"dmg-bytes", b"exe-bytes", b"msi-bytes")
        for name, payload in zip(names, payloads, strict=True):
            _write_pkg(directory, name, payload)
        encode("1.0.0", directory / names[0], directory / names[1], directory / names[2])
        check_fields(version, directory)
        try:
            check_fields(version, directory, require_arch_packages=True)
        except SystemExit as error:
            if "缺少 macOS 单架构更新清单" not in str(error):
                raise
        else:
            raise SystemExit("require_arch_packages=True 不应接受缺少 -macos.update.json 的目录")

        arm64_name, x86_64_name = macos_arch_package_names(version)
        dmg_arm64 = _write_pkg(directory, arm64_name, b"arm64-dmg-bytes")
        dmg_x86_64 = _write_pkg(directory, x86_64_name, b"x86-64-dmg-payload")
        encode(
            "1.0.0", directory / names[0], directory / names[1], directory / names[2],
            dmg_arm64=dmg_arm64, dmg_x86_64=dmg_x86_64,
        )
        check_fields(version, directory, require_all_platforms=True, require_arch_packages=True)

        # v1 .update.json must keep exact 4 keys so <=v1.5.0 macOS and Windows clients never fail closed.
        v1_doc = json.loads((directory / f"MenuBarHome-{version}.update.json").read_text(encoding="utf-8"))
        if set(v1_doc.keys()) != {"version", "min_from", "key_id", "files"}:
            raise SystemExit(f"主清单键集合被改动：{set(v1_doc.keys())}")
        arch_doc = json.loads((directory / f"MenuBarHome-{version}-macos.update.json").read_text(encoding="utf-8"))
        if set(arch_doc["arch_packages"].keys()) != {"macos_arm64", "macos_x86_64"}:
            raise SystemExit(f"单架构清单 arch_packages 键集合异常：{arch_doc}")

        # Flipping a byte in the arm64 DMG must fail check-fields.
        flipped_arm = bytearray(dmg_arm64.read_bytes())
        flipped_arm[0] ^= 0xFF
        dmg_arm64.write_bytes(flipped_arm)
        try:
            check_fields(version, directory, require_arch_packages=True)
        except SystemExit:
            pass
        else:
            raise SystemExit("改动 arm64 DMG 字节后 check-fields 仍成功")
        _write_pkg(directory, arm64_name, b"arm64-dmg-bytes")
        check_fields(version, directory, require_arch_packages=True)

        dmg = directory / names[0]
        flipped = bytearray(dmg.read_bytes())
        flipped[0] ^= 0xFF
        dmg.write_bytes(flipped)
        try:
            check_fields(version, directory)
        except SystemExit:
            pass
        else:
            raise SystemExit("改动安装包字节后 check-fields 仍成功")
    # macOS-only release: the manifest lists the DMG alone, and check-fields ignores absent Windows files.
    with tempfile.TemporaryDirectory() as tmp:
        directory = pathlib.Path(tmp)
        dmg = _write_pkg(directory, "MenuBarHome-1.2.4.dmg", b"dmg-only")
        encode("1.0.0", dmg, None, None)
        manifest = json.loads((directory / "MenuBarHome-1.2.4.update.json").read_text(encoding="utf-8"))
        if [entry["platform"] for entry in manifest["files"]] != ["macos"]:
            raise SystemExit("仅 macOS 清单应只含 DMG 一项")
        check_fields("1.2.4", directory)
        try:
            check_fields("1.2.4", directory, require_all_platforms=True)
        except SystemExit as error:
            if "全部 3 个安装包" not in str(error):
                raise
        else:
            raise SystemExit("require_all_platforms=True 不应接受仅含 DMG 的单平台更新清单")


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    encode_parser = sub.add_parser("encode")
    encode_parser.add_argument("--min-from", required=True)
    encode_parser.add_argument("--dmg", required=True, type=pathlib.Path)
    encode_parser.add_argument("--dmg-arm64", type=pathlib.Path, help="macOS arm64 单架构 DMG（与 --dmg-x86-64 成对提供）")
    encode_parser.add_argument("--dmg-x86-64", type=pathlib.Path, help="macOS x86_64 单架构 DMG（与 --dmg-arm64 成对提供）")
    encode_parser.add_argument("--exe", type=pathlib.Path, help="省略 --exe 与 --msi 即仅 macOS 发布")
    encode_parser.add_argument("--msi", type=pathlib.Path)
    check_parser = sub.add_parser("check-fields")
    check_parser.add_argument("--require-all-platforms", action="store_true")
    check_parser.add_argument("--require-arch-packages", action="store_true")
    check_parser.add_argument("version")
    check_parser.add_argument("directory", type=pathlib.Path)
    sub.add_parser("self-test")
    args = parser.parse_args()
    if args.command == "encode":
        encode(args.min_from, args.dmg, args.exe, args.msi, dmg_arm64=args.dmg_arm64, dmg_x86_64=args.dmg_x86_64)
    elif args.command == "check-fields":
        check_fields(
            args.version, args.directory,
            require_all_platforms=args.require_all_platforms, require_arch_packages=args.require_arch_packages,
        )
    else:
        self_test()


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        sys.exit(0)
