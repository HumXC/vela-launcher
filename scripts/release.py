#!/usr/bin/env python3
"""Staged multi-language release manager for Vela Launcher.

Workflow:
  1. python3 scripts/release.py new <dev|stable> [...]
  2. python3 scripts/release.py notes --lang <lang> [...]
  3. python3 scripts/release.py preview [--lang <lang> | --all | --ci]
  4. python3 scripts/release.py finalize [--commit]   (or `abort` to discard)

A release entry at the top of `releases/index.json` whose `version` differs from
`build.zig.zon` is treated as an active draft (ignored by CI until finalized).
"""
import argparse
from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
INDEX_PATH = ROOT / "releases" / "index.json"
NOTES_DIR = ROOT / "releases" / "notes"
ZON_PATH = ROOT / "build.zig.zon"
I18N_DIR = ROOT / "src" / "ui" / "i18n"

LANG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")


def load_package_release():
    spec = importlib.util.spec_from_file_location("package_release", Path(__file__).with_name("package-release.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def discover_languages(i18n_dir=I18N_DIR):
    if not i18n_dir.exists():
        return ["zh_cn", "en_us"]
    langs = sorted(p.stem for p in i18n_dir.glob("*.zig") if LANG_RE.fullmatch(p.stem))
    return langs or ["zh_cn", "en_us"]


def read_zon_version(zon_path=ZON_PATH):
    text = zon_path.read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    if not match:
        raise ValueError(f"Could not find .version in {zon_path}")
    return match.group(1)


def write_zon_version(new_version, zon_path=ZON_PATH):
    text = zon_path.read_text(encoding="utf-8")
    updated, count = re.subn(r'(\.version\s*=\s*")([^"]+)(")', rf'\g<1>{new_version}\g<3>', text, count=1)
    if count != 1:
        raise ValueError(f"Could not update .version in {zon_path}")
    zon_path.write_text(updated, encoding="utf-8")


def base_semver(version):
    clean = version.removeprefix("v").split("-", 1)[0]
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", clean):
        raise ValueError(f"Invalid base version: {version}")
    return clean


def load_index(index_path=INDEX_PATH):
    if not index_path.exists():
        return {"schema_version": 1, "latest": {"stable": None, "dev": None}, "releases": []}
    data = json.loads(index_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("releases"), list):
        raise ValueError(f"Invalid release index format: {index_path}")
    data.setdefault("schema_version", 1)
    data.setdefault("latest", {"stable": None, "dev": None})
    return data


def save_index(index, index_path=INDEX_PATH):
    index_path.parent.mkdir(parents=True, exist_ok=True)
    index_path.write_text(json.dumps(index, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def find_draft(index, zon_path=ZON_PATH):
    releases = index.get("releases") or []
    if not releases:
        return None
    top = releases[0]
    if str(top.get("version", "")) != read_zon_version(zon_path):
        return top
    return None


def missing_languages(entry, supported_langs):
    done = set(entry.get("notes_langs") or [])
    return [lang for lang in supported_langs if lang not in done]


def recompute_latest(index):
    releases = index.get("releases") or []
    latest_dev = releases[0]["tag"] if releases else None
    latest_stable = next((r["tag"] for r in releases if r.get("channel") == "stable"), None)
    index["latest"] = {"stable": latest_stable, "dev": latest_dev}


def next_dev_version(base, date_str, index):
    if not re.fullmatch(r"[0-9]{8}", date_str):
        raise ValueError("Date must be YYYYMMDD")
    prefix = f"{base}-dev.{date_str}."
    max_seq = 0
    for entry in index.get("releases", []):
        ver = str(entry.get("version", "")).removeprefix("v")
        if ver.startswith(prefix):
            tail = ver[len(prefix):]
            if tail.isdigit():
                max_seq = max(max_seq, int(tail))
    return f"{prefix}{max_seq + 1}"


def current_git_sha(root=ROOT):
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()


def is_git_dirty(root=ROOT, allowed_paths=()):
    out = subprocess.check_output(
        ["git", "status", "--porcelain", "--untracked-files=all"],
        cwd=root,
        text=True,
    )
    allowed = {str(p).replace("\\", "/") for p in allowed_paths}
    for line in out.splitlines():
        if not line.strip():
            continue
        path = line[3:].strip().strip('"').replace("\\", "/")
        if path not in allowed:
            return True
    return False


def create_draft(
    channel,
    version=None,
    base_version=None,
    date_str=None,
    published_at=None,
    index_path=INDEX_PATH,
    zon_path=ZON_PATH,
):
    if channel not in ("stable", "dev"):
        raise ValueError("channel must be 'stable' or 'dev'")
    pkg = load_package_release()
    index = load_index(index_path)

    existing_draft = find_draft(index, zon_path)
    if existing_draft is not None:
        raise ValueError(
            f"An active draft ({existing_draft['tag']}) already exists. "
            "Run `finalize` or `abort` before creating a new release."
        )

    if channel == "stable":
        if not version:
            raise ValueError("Stable release requires --version (e.g. 0.2.0)")
        clean_ver = version.removeprefix("v")
        if "-" in clean_ver:
            raise ValueError("Stable release version must not contain a prerelease suffix")
        tag = pkg.version_tag(clean_ver)
    else:
        if version:
            clean_ver = version.removeprefix("v")
            if "-" not in clean_ver:
                raise ValueError("Dev release version must include a prerelease suffix (e.g. 0.2.0-dev.20261213.1)")
            tag = pkg.version_tag(clean_ver)
        else:
            base = base_semver(base_version or read_zon_version(zon_path))
            day = date_str or datetime.now(timezone.utc).strftime("%Y%m%d")
            clean_ver = next_dev_version(base, day, index)
            tag = pkg.version_tag(clean_ver)

    if clean_ver == read_zon_version(zon_path):
        raise ValueError(f"Version {clean_ver} is already the current version in {zon_path.name}")

    for existing in index["releases"]:
        if existing.get("tag") == tag or existing.get("version") == clean_ver:
            raise ValueError(f"Release {tag} already exists in {index_path}")

    now_iso = published_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    entry = {
        "tag": tag,
        "version": clean_ver,
        "channel": channel,
        "commit": "",
        "published_at": now_iso,
        "summaries": {},
        "notes_langs": [],
    }
    index["releases"].insert(0, entry)
    save_index(index, index_path)
    return entry


def write_notes(
    lang,
    summary="",
    body="",
    tag=None,
    allow_unknown_lang=False,
    published_at=None,
    index_path=INDEX_PATH,
    notes_dir=NOTES_DIR,
    zon_path=ZON_PATH,
    i18n_dir=I18N_DIR,
):
    lang = lang.strip().lower()
    if not LANG_RE.fullmatch(lang):
        raise ValueError(f"Invalid language code: {lang!r}")
    supported = discover_languages(i18n_dir)
    if not allow_unknown_lang and lang not in supported:
        raise ValueError(f"Unsupported language {lang!r}. Supported: {', '.join(supported)} (or pass --allow-unknown-lang)")

    summary_clean = summary.strip()
    body_clean = body.strip()
    if not summary_clean and not body_clean:
        raise ValueError("Provide --summary and/or --body (or --file)")

    index = load_index(index_path)
    target = None
    if tag:
        for r in index["releases"]:
            if r.get("tag") == tag:
                target = r
                break
        if target is None:
            raise ValueError(f"Release {tag} not found in {index_path}")
    else:
        target = find_draft(index, zon_path)
        if target is None:
            raise ValueError("No active release draft found. Run `release.py new <dev|stable>` first (or pass --tag).")

    now_iso = published_at or target.get("published_at") or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    final_summary = summary_clean or (body_clean.splitlines()[0].lstrip("#- ").strip() if body_clean else "")
    final_body = body_clean or summary_clean

    notes_dir.mkdir(parents=True, exist_ok=True)
    note_payload = {
        "schema_version": 1,
        "tag": target["tag"],
        "version": target["version"],
        "channel": target["channel"],
        "lang": lang,
        "published_at": now_iso,
        "summary": final_summary,
        "body": final_body,
    }
    note_file = notes_dir / f"{target['tag']}_{lang}.json"
    note_file.write_text(json.dumps(note_payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    summaries = target.setdefault("summaries", {})
    summaries[lang] = final_summary
    langs = list(target.get("notes_langs") or [])
    if lang not in langs:
        langs.append(lang)
    target["notes_langs"] = langs

    save_index(index, index_path)
    return target, note_file, missing_languages(target, supported)


def abort_draft(index_path=INDEX_PATH, notes_dir=NOTES_DIR, zon_path=ZON_PATH):
    index = load_index(index_path)
    draft = find_draft(index, zon_path)
    if draft is None:
        raise ValueError("No active release draft to abort.")

    tag = draft["tag"]
    index["releases"].pop(0)
    recompute_latest(index)
    save_index(index, index_path)

    removed = []
    if notes_dir.exists():
        for note_file in sorted(notes_dir.glob(f"{tag}_*.json")):
            note_file.unlink()
            removed.append(note_file)
    return tag, removed


def finalize_draft(
    allow_partial=False,
    commit_sha=None,
    published_at=None,
    index_path=INDEX_PATH,
    zon_path=ZON_PATH,
    i18n_dir=I18N_DIR,
):
    index = load_index(index_path)
    draft = find_draft(index, zon_path)
    if draft is None:
        raise ValueError("No active release draft to finalize.")

    supported = discover_languages(i18n_dir)
    done = list(draft.get("notes_langs") or [])
    missing = missing_languages(draft, supported)
    if not done:
        raise ValueError("Cannot finalize a draft with no changelogs. Add at least one language with `notes --lang ...`.")
    if missing and not allow_partial:
        raise ValueError(
            f"Missing changelogs for: {', '.join(missing)}. "
            "Add them with `notes --lang <lang>` or pass --allow-partial."
        )

    draft["commit"] = commit_sha if commit_sha is not None else current_git_sha(zon_path.parent)
    draft["published_at"] = published_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    recompute_latest(index)
    save_index(index, index_path)
    write_zon_version(draft["version"], zon_path)
    return draft


def list_note_files_for_tag(tag, notes_dir=NOTES_DIR):
    if not notes_dir.exists():
        return []
    prefix = f"{tag}_"
    files = {}
    for path in notes_dir.glob(f"{tag}_*.json"):
        stem = path.stem
        if stem.startswith(prefix):
            lang = stem[len(prefix):]
            files[lang] = path
    preferred = ["en_us", "zh_cn"]
    ordered_langs = [l for l in preferred if l in files] + sorted(l for l in files if l not in preferred)
    return [(lang, files[lang]) for lang in ordered_langs]


CI_NOTES_LANGS = ("en_us", "zh_cn")


def format_ci_notes(tag, notes_dir=NOTES_DIR):
    all_pairs = dict(list_note_files_for_tag(tag, notes_dir))
    selected = [(lang, all_pairs[lang]) for lang in CI_NOTES_LANGS if lang in all_pairs]
    if not selected and all_pairs:
        first_lang = next(iter(all_pairs))
        selected = [(first_lang, all_pairs[first_lang])]
    sections = []
    for _lang, path in selected:
        data = json.loads(path.read_text(encoding="utf-8"))
        body = (data.get("body") or data.get("summary") or "").strip()
        if body:
            sections.append(body)
    return "\n\n---\n\n".join(sections).strip()


def format_preview(
    lang=None,
    ci=False,
    tag=None,
    index_path=INDEX_PATH,
    notes_dir=NOTES_DIR,
    zon_path=ZON_PATH,
    i18n_dir=I18N_DIR,
):
    index = load_index(index_path)
    target = None
    is_draft = False
    if tag:
        for r in index["releases"]:
            if r.get("tag") == tag:
                target = r
                break
        if target is None:
            raise ValueError(f"Release {tag} not found in {index_path}")
        is_draft = (find_draft(index, zon_path) is target)
    else:
        target = find_draft(index, zon_path)
        if target is not None:
            is_draft = True
        elif index["releases"]:
            target = index["releases"][0]
        else:
            raise ValueError("No releases or active draft to preview.")

    if ci:
        return format_ci_notes(target["tag"], notes_dir) or "(empty)"

    supported = discover_languages(i18n_dir)
    missing = missing_languages(target, supported)
    state_label = "DRAFT (build.zig.zon not updated yet)" if is_draft else "FINALIZED"
    lines = [
        f"Release: {target['tag']} ({target['channel']}) [{state_label}]",
        f"Version: {target['version']}  (build.zig.zon: {read_zon_version(zon_path)})",
        f"Languages written: {', '.join(target.get('notes_langs') or []) or '(none)'}",
    ]
    if missing:
        lines.append(f"Languages missing: {', '.join(missing)}")

    pairs = list_note_files_for_tag(target["tag"], notes_dir)
    if lang:
        lang = lang.strip().lower()
        pairs = [(l, p) for l, p in pairs if l == lang]
        if not pairs:
            raise ValueError(f"No changelog written for language {lang!r} on {target['tag']}")

    for l, path in pairs:
        data = json.loads(path.read_text(encoding="utf-8"))
        lines.append("")
        lines.append(f"=== [{l}] {path.name} ===")
        lines.append(f"Summary: {data.get('summary', '')}")
        lines.append(data.get("body", ""))
    return "\n".join(lines)


def open_editor_for_notes(tag, lang):
    editor = os.environ.get("VISUAL") or os.environ.get("EDITOR")
    if not editor:
        print(f"Enter summary for {tag} ({lang}): ", end="", flush=True)
        summary = sys.stdin.readline().strip()
        print(f"Enter changelog body for {tag} ({lang}) (Ctrl-D to finish):")
        body = sys.stdin.read().strip()
        return summary, body

    template = (
        f"# Release {tag} ({lang})\n"
        "# Line 1: one-line summary\n"
        "# Blank line, then Markdown changelog body. Lines starting with '#' are ignored.\n\n"
    )
    with tempfile.NamedTemporaryFile("w+", suffix=f"_{lang}.md", encoding="utf-8", delete=False) as tf:
        tf.write(template)
        tmp_path = Path(tf.name)
    try:
        subprocess.run([*shlex.split(editor), str(tmp_path)], check=True)
        raw_lines = [l for l in tmp_path.read_text(encoding="utf-8").splitlines() if not l.lstrip().startswith("#")]
        content = "\n".join(raw_lines).strip()
        if not content:
            return "", ""
        parts = content.split("\n\n", 1)
        if len(parts) == 2:
            return parts[0].strip(), parts[1].strip()
        return parts[0].splitlines()[0].strip(), content
    finally:
        tmp_path.unlink(missing_ok=True)


def print_next_steps(entry, supported_langs):
    done = entry.get("notes_langs") or []
    missing = missing_languages(entry, supported_langs)
    print(f"Draft: {entry['tag']} ({entry['channel']}) | written: {', '.join(done) or '(none)'}")
    if missing:
        print(f"Missing languages: {', '.join(missing)}")
        print("Next step:")
        print(f"  python3 scripts/release.py notes --lang {missing[0]} --summary \"...\" --body \"...\"")
    else:
        print("All supported language changelogs are complete!")
        print("Next steps:")
        print("  python3 scripts/release.py preview --all")
        print("  python3 scripts/release.py finalize --commit")


def main():
    parser = argparse.ArgumentParser(description="Staged multi-language release tool for Vela Launcher")
    sub = parser.add_subparsers(dest="command")

    p_new = sub.add_parser("new", help="Create a new release draft in releases/index.json (does not touch build.zig.zon)")
    p_new.add_argument("channel", choices=["stable", "dev"])
    p_new.add_argument("--version", help="Explicit version (required for stable, optional for dev)")
    p_new.add_argument("--base-version", help="Base MAJOR.MINOR.PATCH for dev version generation")
    p_new.add_argument("--date", help="UTC date YYYYMMDD for dev version generation")

    p_notes = sub.add_parser("notes", help="Add or update a localized changelog for the active draft")
    p_notes.add_argument("--lang", required=True, help="Language code matching src/ui/i18n/<lang>.zig (e.g. zh_cn, en_us)")
    p_notes.add_argument("--summary", default="", help="One-line summary")
    p_notes.add_argument("--body", default="", help="Changelog markdown body")
    p_notes.add_argument("--file", type=Path, help="Read changelog markdown body from file")
    p_notes.add_argument("--tag", help="Target a specific release tag instead of the active draft")
    p_notes.add_argument("--allow-unknown-lang", action="store_true", help="Allow a language code not yet in src/ui/i18n/")

    sub.add_parser("status", help="Show active draft status and next steps")

    p_prev = sub.add_parser("preview", help="Preview changelogs for one language, all languages, or CI output")
    p_prev.add_argument("--lang", help="Preview a single language")
    p_prev.add_argument("--all", action="store_true", help="Preview all written languages (default)")
    p_prev.add_argument("--ci", action="store_true", help="Preview merged GitHub Release notes")
    p_prev.add_argument("--tag", help="Preview a specific release tag")

    sub.add_parser("abort", help="Discard the active draft and delete its changelog files")

    p_fin = sub.add_parser("finalize", help="Update build.zig.zon to match the draft and optionally commit")
    p_fin.add_argument("--allow-partial", action="store_true", help="Allow finalizing even if some languages are missing")
    p_fin.add_argument("--commit", action="store_true", help="Stage release files and create `release: <tag>` commit")
    p_fin.add_argument("--allow-dirty", action="store_true", help="Allow committing when worktree has other changes")

    p_ci = sub.add_parser("ci-notes", help="Print formatted release notes for GitHub Release")
    p_ci.add_argument("tag")

    args = parser.parse_args()
    supported = discover_languages()

    try:
        if args.command == "new":
            entry = create_draft(
                channel=args.channel,
                version=args.version,
                base_version=args.base_version,
                date_str=args.date,
            )
            print(f"Created release draft {entry['tag']} ({entry['channel']}); build.zig.zon unchanged.")
            print_next_steps(entry, supported)

        elif args.command == "notes":
            body = args.file.read_text(encoding="utf-8") if args.file else args.body
            summary = args.summary
            if not summary.strip() and not body.strip():
                idx = load_index()
                draft = find_draft(idx)
                tag_hint = args.tag or (draft["tag"] if draft else "draft")
                summary, body = open_editor_for_notes(tag_hint, args.lang)
            entry, note_file, _ = write_notes(
                lang=args.lang,
                summary=summary,
                body=body,
                tag=args.tag,
                allow_unknown_lang=args.allow_unknown_lang,
            )
            print(f"Wrote {note_file.relative_to(ROOT)}")
            print_next_steps(entry, supported)

        elif args.command == "status":
            idx = load_index()
            zon_ver = read_zon_version()
            print(f"build.zig.zon version: {zon_ver}")
            print(f"Supported languages (src/ui/i18n): {', '.join(supported)}")
            draft = find_draft(idx)
            if draft is None:
                print("No active release draft.")
                print("Start one with: python3 scripts/release.py new <dev|stable>")
            else:
                print_next_steps(draft, supported)

        elif args.command == "preview":
            print(format_preview(lang=args.lang, ci=args.ci, tag=args.tag))

        elif args.command == "abort":
            tag, removed = abort_draft()
            print(f"Aborted release draft {tag} (removed {len(removed)} changelog file(s)).")

        elif args.command == "finalize":
            if args.commit and not args.allow_dirty:
                idx = load_index()
                draft = find_draft(idx)
                allowed = [str(INDEX_PATH.relative_to(ROOT))]
                if draft is not None:
                    allowed.extend(str(p.relative_to(ROOT)) for _, p in list_note_files_for_tag(draft["tag"]))
                if is_git_dirty(ROOT, allowed_paths=allowed):
                    raise ValueError("Working tree has unrelated uncommitted changes. Commit or stash them first (or pass --allow-dirty).")
            entry = finalize_draft(allow_partial=args.allow_partial)
            print(f"Finalized {entry['tag']} -> build.zig.zon={entry['version']}")
            if args.commit:
                note_files = [str(p.relative_to(ROOT)) for _, p in list_note_files_for_tag(entry["tag"])]
                paths = [str(ZON_PATH.relative_to(ROOT)), str(INDEX_PATH.relative_to(ROOT)), *note_files]
                subprocess.run(["git", "add", *paths], cwd=ROOT, check=True)
                subprocess.run(["git", "commit", "-m", f"release: {entry['tag']}"], cwd=ROOT, check=True)
                print(f"Committed release: {entry['tag']} (push to main to trigger CI build & GitHub Release)")

        elif args.command == "ci-notes":
            text = format_ci_notes(args.tag)
            if text:
                print(text)

        else:
            parser.print_help()
            sys.exit(2)
    except (ValueError, OSError, subprocess.CalledProcessError) as err:
        print(f"Error: {err}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
