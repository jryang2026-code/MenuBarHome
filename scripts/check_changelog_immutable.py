#!/usr/bin/env python3
"""Prevent modifications inside already-tagged version sections of CHANGELOG.md.

Compares each `## [X.Y.Z]` / `## X.Y.Z` section whose git tag `vX.Y.Z` was
already released by the comparison baseline (`--base`, `CHANGELOG_IMMUTABLE_BASE`,
`origin/main` merge-base when earlier than `HEAD`, or `HEAD^` when `HEAD` is at
`origin/main` / standalone), plus uncommitted changes against `HEAD`.
Gracefully skips (exit 0) when git metadata is unavailable (e.g. sandboxed worktree).
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8")

ROOT = Path(__file__).resolve().parent.parent
SECTION_RE = re.compile(r"^##\s+(?:\[v?(\d+\.\d+\.\d+)\]|v?(\d+\.\d+\.\d+))(?:\s|$)")
ANY_H2_RE = re.compile(r"^##\s+")
TAG_VERSION_RE = re.compile(r"^v(\d+\.\d+\.\d+)$")
NULL_SHA = "0" * 40
_GIT_OVERRIDE_VARS = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_PREFIX",
)


def _clean_git_env() -> dict[str, str]:
    env = dict(os.environ)
    for var in _GIT_OVERRIDE_VARS:
        env.pop(var, None)
    return env


def _git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=root,
        env=_clean_git_env(),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )


def _rev_parse_commit(root: Path, ref: str) -> str | None:
    res = _git(root, "rev-parse", "--verify", f"{ref}^{{commit}}")
    if res.returncode == 0 and res.stdout.strip():
        return res.stdout.strip()
    return None


def _normalize_base_ref(base_ref: str | None) -> str | None:
    if not base_ref:
        return None
    cleaned = base_ref.strip()
    if not cleaned or cleaned == NULL_SHA:
        return None
    return cleaned


def _tagged_versions_at(root: Path, ref: str) -> set[str]:
    """Return `X.Y.Z` versions whose `vX.Y.Z` tag is reachable from `ref`."""
    tags_res = _git(root, "tag", "--merged", ref, "-l", "v*")
    if tags_res.returncode != 0:
        return set()
    return {
        m.group(1)
        for line in tags_res.stdout.splitlines()
        if (m := TAG_VERSION_RE.match(line.strip()))
    }


def parse_version_sections(text: str) -> dict[str, str]:
    """Return `{version: normalized_section_body}` for each `## [X.Y.Z]` / `## X.Y.Z` block."""
    sections: dict[str, list[str]] = {}
    current_version: str | None = None
    for line in text.splitlines():
        if ANY_H2_RE.match(line):
            m = SECTION_RE.match(line)
            if m:
                ver = m.group(1) or m.group(2)
                current_version = ver
                sections.setdefault(ver, []).append(line)
            else:
                current_version = None
        elif current_version is not None:
            sections[current_version].append(line)
    return {ver: "\n".join(lines).rstrip() for ver, lines in sections.items()}


def diff_locked_sections(
    old_text: str,
    new_text: str,
    tagged_versions: set[str],
) -> list[str]:
    if old_text == new_text or not tagged_versions:
        return []
    old_sections = parse_version_sections(old_text)
    new_sections = parse_version_sections(new_text)
    errors: list[str] = []
    for ver in sorted(tagged_versions):
        in_old = ver in old_sections
        in_new = ver in new_sections
        if in_old and not in_new:
            errors.append(f"CHANGELOG.md: 已打标签的版本段 v{ver} 严禁删除")
        elif not in_old and in_new:
            errors.append(f"CHANGELOG.md: 版本 v{ver} 已有 git tag，严禁新增/补写该版本段")
        elif in_old and in_new and old_sections[ver] != new_sections[ver]:
            errors.append(f"CHANGELOG.md: 已打标签的版本段 v{ver} 严禁追加或改写")
    return errors


def _resolve_base_refs(root: Path, explicit_base: str | None) -> list[str]:
    head_sha = _rev_parse_commit(root, "HEAD")
    normalized = _normalize_base_ref(explicit_base)
    earlier_sha: str | None = None

    if normalized:
        earlier_sha = _rev_parse_commit(root, normalized)

    if not earlier_sha:
        if _rev_parse_commit(root, "origin/main") is not None and head_sha:
            mb = _git(root, "merge-base", head_sha, "origin/main")
            if mb.returncode == 0 and mb.stdout.strip():
                mb_sha = mb.stdout.strip()
                if mb_sha != head_sha:
                    earlier_sha = mb_sha
        if not earlier_sha and head_sha:
            # Direct push to main (HEAD == origin/main) or standalone repo without origin/main:
            # compare committed changes against HEAD^ as well as uncommitted edits against HEAD.
            earlier_sha = _rev_parse_commit(root, "HEAD^")

    refs: list[str] = []
    for sha in (earlier_sha, head_sha):
        if sha and sha not in refs:
            refs.append(sha)
    return refs


def check_repo(root: Path = ROOT, base_ref: str | None = None) -> tuple[bool, list[str], str]:
    """Return `(skipped, errors, info_message)`."""
    changelog_path = root / "CHANGELOG.md"
    if not changelog_path.is_file():
        return True, [], "未找到 CHANGELOG.md，已跳过"

    if _git(root, "rev-parse", "--git-dir").returncode != 0:
        return True, [], "git 元数据不可用（例如沙箱工作树），已跳过 CHANGELOG 不可变校验"

    tags_res = _git(root, "tag", "-l", "v*")
    if tags_res.returncode != 0:
        return True, [], "无法读取 git tag，已跳过 CHANGELOG 不可变校验"
    all_tagged_versions = {
        m.group(1)
        for line in tags_res.stdout.splitlines()
        if (m := TAG_VERSION_RE.match(line.strip()))
    }
    if not all_tagged_versions:
        return True, [], "当前仓库未检出 v* 标签，已跳过 CHANGELOG 不可变校验"

    refs_to_check = _resolve_base_refs(root, base_ref)
    if not refs_to_check:
        return True, [], "无法解析基线提交，已跳过 CHANGELOG 不可变校验"

    new_text = changelog_path.read_text(encoding="utf-8")
    errors: list[str] = []
    seen_errors: set[str] = set()
    checked_versions: set[str] = set()

    def _record_diffs(old_ref: str, locked: set[str]) -> None:
        if not locked:
            return
        checked_versions.update(locked)
        old_res = _git(root, "show", f"{old_ref}:CHANGELOG.md")
        if old_res.returncode != 0:
            return
        for err in diff_locked_sections(old_res.stdout, new_text, locked):
            if err not in seen_errors:
                seen_errors.add(err)
                errors.append(err)

    locked_by_earlier: set[str] = set()
    head_sha = _rev_parse_commit(root, "HEAD")
    for ref in refs_to_check:
        locked_versions = _tagged_versions_at(root, ref)
        if head_sha and ref != head_sha:
            locked_by_earlier.update(locked_versions)
        _record_diffs(ref, locked_versions)

    # Catch edits to a tag created mid-push/branch (strictly after earlier base and before HEAD).
    if head_sha and any(ref != head_sha for ref in refs_to_check):
        head_tags = _tagged_versions_at(root, head_sha)
        for ver in sorted(head_tags - locked_by_earlier):
            tag_name = f"v{ver}"
            tag_sha = _rev_parse_commit(root, tag_name)
            if tag_sha and tag_sha != head_sha:
                _record_diffs(tag_sha, {ver})

    return False, errors, f"已校验 {len(checked_versions)} 个已发布标签对应的 CHANGELOG 版本段"


def _run_self_test() -> int:
    # Pure parser & diff unit tests
    base_md = (
        "# 更新记录\n\n"
        "## 未发布\n\n"
        "## [1.5.1] - 2026-12-02\n\n"
        "- fix A\n\n"
        "## [1.5.0] - 2026-11-30\n\n"
        "- feat B\n\n"
        "## 1.4.0\n\n"
        "- feat C\n"
    )
    tags = {"1.5.0", "1.4.0"}

    # Editing Unreleased and untagged 1.5.1 is allowed
    ok_md = base_md.replace("## 未发布\n", "## 未发布\n\n- new item\n").replace("- fix A", "- fix A\n- fix A2")
    assert diff_locked_sections(base_md, ok_md, tags) == [], "unreleased/untagged edits should pass"

    # Inserting a new untagged section above tagged 1.5.0 is allowed
    ok_insert = base_md.replace("## [1.5.0]", "## [1.5.2] - 2026-12-10\n\n- prep\n\n## [1.5.0]")
    assert diff_locked_sections(base_md, ok_insert, tags) == [], "inserting untagged section should pass"

    # Appending to tagged 1.5.0 must fail
    bad_edit = base_md.replace("- feat B", "- feat B\n- sneaky edit")
    errs = diff_locked_sections(base_md, bad_edit, tags)
    assert any("v1.5.0" in e and "改写" in e for e in errs), f"expected v1.5.0 edit error, got {errs}"

    # Deleting tagged 1.4.0 must fail
    bad_del = base_md.split("## 1.4.0")[0]
    errs = diff_locked_sections(base_md, bad_del, tags)
    assert any("v1.4.0" in e and "删除" in e for e in errs), f"expected v1.4.0 delete error, got {errs}"

    assert _normalize_base_ref(NULL_SHA) is None, "all-zeros SHA must normalize to None"
    assert _normalize_base_ref("  ") is None, "blank base must normalize to None"

    # End-to-end git repo tests
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        assert _git(repo, "init", "-q").returncode == 0
        assert _git(repo, "config", "user.name", "test").returncode == 0
        assert _git(repo, "config", "user.email", "test@example.com").returncode == 0
        (repo / "CHANGELOG.md").write_text(base_md, encoding="utf-8")
        assert _git(repo, "add", "CHANGELOG.md").returncode == 0
        assert _git(repo, "commit", "-q", "-m", "init").returncode == 0
        assert _git(repo, "tag", "v1.5.0").returncode == 0
        assert _git(repo, "tag", "v1.4.0").returncode == 0
        init_sha = _rev_parse_commit(repo, "HEAD")
        assert init_sha is not None

        skipped, errs, _ = check_repo(repo)
        assert not skipped and not errs, f"clean repo should pass: skipped={skipped} errs={errs}"

        # Uncommitted edits: untagged passes, tagged fails
        (repo / "CHANGELOG.md").write_text(ok_md, encoding="utf-8")
        skipped, errs, _ = check_repo(repo)
        assert not skipped and not errs, f"untagged edit should pass: {errs}"

        (repo / "CHANGELOG.md").write_text(bad_edit, encoding="utf-8")
        skipped, errs, _ = check_repo(repo)
        assert not skipped and any("v1.5.0" in e for e in errs), f"uncommitted tagged edit must fail: {errs}"

        # Legitimate release commit finalizing 1.5.1 and tagged v1.5.1 on HEAD itself must pass
        (repo / "CHANGELOG.md").write_text(ok_md, encoding="utf-8")
        assert _git(repo, "commit", "-q", "-am", "release 1.5.1").returncode == 0
        assert _git(repo, "tag", "v1.5.1").returncode == 0
        release_sha = _rev_parse_commit(repo, "HEAD")
        assert release_sha is not None
        skipped, errs, _ = check_repo(repo)
        assert not skipped and not errs, f"release commit tagged on HEAD must pass: {errs}"

        # Committed edit to already-tagged v1.5.0 must fail even in standalone repo AND when HEAD == origin/main
        (repo / "CHANGELOG.md").write_text(bad_edit, encoding="utf-8")
        assert _git(repo, "commit", "-q", "-am", "sneaky tagged edit").returncode == 0
        bad_commit_sha = _rev_parse_commit(repo, "HEAD")
        assert bad_commit_sha is not None
        skipped, errs, _ = check_repo(repo)
        assert not skipped and any("v1.5.0" in e for e in errs), (
            f"committed tagged edit must fail against HEAD^: {errs}"
        )

        # Simulate direct push to main where HEAD == origin/main
        assert _git(repo, "update-ref", "refs/remotes/origin/main", bad_commit_sha).returncode == 0
        skipped, errs, _ = check_repo(repo)
        assert not skipped and any("v1.5.0" in e for e in errs), (
            f"direct push where HEAD == origin/main must still fail: {errs}"
        )

        # Multi-commit push where follow-up commit touches another file: explicit before SHA catches it
        (repo / "README.md").write_text("touch\n", encoding="utf-8")
        assert _git(repo, "add", "README.md").returncode == 0
        assert _git(repo, "commit", "-q", "-m", "follow-up").returncode == 0
        followup_sha = _rev_parse_commit(repo, "HEAD")
        assert followup_sha is not None
        assert _git(repo, "update-ref", "refs/remotes/origin/main", followup_sha).returncode == 0
        skipped, errs, _ = check_repo(repo, base_ref=release_sha)
        assert not skipped and any("v1.5.0" in e for e in errs), (
            f"multi-commit push with explicit before SHA must fail: {errs}"
        )

        # Mid-push tag: before=init_sha, release_sha tagged v1.5.1, later commit modifies v1.5.1
        bad_v151 = ok_md.replace("- fix A2", "- fix A2\n- sneaky v1.5.1 edit")
        (repo / "CHANGELOG.md").write_text(bad_v151, encoding="utf-8")
        assert _git(repo, "commit", "-q", "-am", "sneaky 1.5.1 edit").returncode == 0
        skipped, errs, _ = check_repo(repo, base_ref=init_sha)
        assert not skipped and any("v1.5.1" in e for e in errs), (
            f"mid-push edit to tag created after base must fail: {errs}"
        )

    print("✅ check_changelog_immutable.py --self-test 通过")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify tagged CHANGELOG.md sections are immutable.")
    parser.add_argument("--base", help="Base commit/ref to compare against.")
    parser.add_argument("--self-test", action="store_true", help="Run offline self-tests.")
    args = parser.parse_args(argv)

    if args.self_test:
        return _run_self_test()

    base_ref = _normalize_base_ref(args.base) or _normalize_base_ref(os.environ.get("CHANGELOG_IMMUTABLE_BASE"))
    skipped, errors, msg = check_repo(ROOT, base_ref=base_ref)
    if skipped:
        print(f"ℹ️  {msg}")
        return 0
    if errors:
        print("❌ 检测到已发布版本的 CHANGELOG.md 被修改：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print(f"✅ CHANGELOG.md 不可变校验通过（{msg}）。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
