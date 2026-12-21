#!/usr/bin/env python3
"""Regenerate <app-dir>/SECURITY.md from <app-dir>/.grype.yaml.

Usage: python3 scripts/gen-security-md.py <app-dir> [--check]

The static narrative lives in <app-dir>/SECURITY.md.tmpl; the "Accepted
findings" table is generated from the `ignore:` entries in .grype.yaml (the
single source of truth for what is accepted). Idempotent: re-running produces
no change when in sync.

Only the small YAML subset used by .grype.yaml is supported: an `ignore:` list
of entries with a single-line `vulnerability` and optional single-line `reason`.
Unsupported shapes fail loudly instead of being silently skipped.

With --check, writes nothing and exits non-zero when SECURITY.md differs from
the generated output (or when inputs are missing).
"""
import argparse
import os
import re
import sys


class ParseError(Exception):
    pass


def _strip_comment(line):
    """Strip a YAML comment while leaving quoted text intact."""
    quote = None
    at_scalar_start = True
    i = 0
    while i < len(line):
        c = line[i]
        if quote is not None:
            if quote == '"':
                if c == "\\":
                    # Preserve escape sequences so scalar parsing can reject them.
                    i += 2
                    continue
                if c == '"':
                    quote = None
            else:
                if c == "'":
                    if i + 1 < len(line) and line[i + 1] == "'":
                        i += 2
                        continue
                    quote = None
            i += 1
            continue
        if c == "#" and (i == 0 or line[i - 1].isspace()):
            return line[:i]
        if c in ('"', "'") and at_scalar_start:
            quote = c
            at_scalar_start = False
            i += 1
            continue
        if c == ":" and (i + 1 == len(line) or line[i + 1].isspace()):
            at_scalar_start = True
            i += 1
            continue
        if c == "-" and at_scalar_start and (i + 1 == len(line) or line[i + 1].isspace()):
            i += 1
            continue
        if not c.isspace():
            at_scalar_start = False
        i += 1
    return line


def _parse_scalar(raw, lineno, key):
    value = raw.strip()
    if value == "":
        if key == "reason":
            return ""
        raise ParseError(f"line {lineno}: missing value for {key}")
    if value[0] in ("|", ">"):
        raise ParseError(
            f"line {lineno}: block scalar values are not supported for {key}; "
            "use a single-line value"
        )
    if value[0] == '"':
        chars = []
        i = 1
        while i < len(value):
            c = value[i]
            if c == "\\":
                raise ParseError(
                    f"line {lineno}: escape sequences (including escaped quotes) "
                    f"are not supported in {key}"
                )
            if c == '"':
                if value[i + 1 :].strip():
                    raise ParseError(f"line {lineno}: unexpected trailing text after {key}")
                return "".join(chars)
            chars.append(c)
            i += 1
        raise ParseError(f"line {lineno}: unterminated quoted value for {key}")
    if value[0] == "'":
        chars = []
        i = 1
        while i < len(value):
            c = value[i]
            if c == "'":
                if i + 1 < len(value) and value[i + 1] == "'":
                    raise ParseError(
                        f"line {lineno}: escaped single quotes are not supported in {key}"
                    )
                if value[i + 1 :].strip():
                    raise ParseError(f"line {lineno}: unexpected trailing text after {key}")
                return "".join(chars)
            chars.append(c)
            i += 1
        raise ParseError(f"line {lineno}: unterminated quoted value for {key}")
    if '"' in value or "\\" in value:
        raise ParseError(
            f"line {lineno}: unsupported quotes or escapes in unquoted {key}; "
            "quote the value"
        )
    return value


def _parse_key_value(text, cur, lineno):
    if ":" not in text:
        raise ParseError(f'line {lineno}: expected "key: value", got {text!r}')
    key, raw = text.split(":", 1)
    key = key.strip()
    if key not in ("vulnerability", "reason"):
        raise ParseError(
            f"line {lineno}: unsupported key {key!r} in ignore entry; "
            "only vulnerability and reason are supported"
        )
    if raw and not raw[0].isspace():
        raise ParseError(f"line {lineno}: expected a space after {key}:")
    if key == "vulnerability":
        if "vuln" in cur:
            raise ParseError(f"line {lineno}: duplicate vulnerability in ignore entry")
        value = _parse_scalar(raw, lineno, key)
        if not value:
            raise ParseError(f"line {lineno}: empty vulnerability in ignore entry")
        cur["vuln"] = value
    else:
        if "reason" in cur:
            raise ParseError(f"line {lineno}: duplicate reason in ignore entry")
        cur["reason"] = _parse_scalar(raw, lineno, key)


def _finish_item(cur):
    if cur is None:
        return
    if "vuln" not in cur:
        raise ParseError(f"line {cur['_line']}: ignore entry is missing vulnerability")
    cur.pop("_line", None)
    cur.setdefault("reason", "")


def parse_ignore(path):
    items = []
    cur = None
    in_ignore = False
    seen_ignore = False
    with open(path, encoding="utf-8") as f:
        for lineno, raw_line in enumerate(f, 1):
            line = _strip_comment(raw_line.rstrip("\r\n"))
            if not line.strip():
                continue
            leading = re.match(r"[ \t]*", line).group(0)
            if "\t" in leading:
                raise ParseError(f"line {lineno}: tabs are not supported in indentation")
            indent = len(leading)
            content = line[indent:].strip()
            if indent == 0:
                if content == "ignore:":
                    if seen_ignore:
                        raise ParseError(f"line {lineno}: duplicate ignore block")
                    seen_ignore = True
                    in_ignore = True
                    continue
                if content == "ignore: []":
                    if seen_ignore:
                        raise ParseError(f"line {lineno}: duplicate ignore block")
                    seen_ignore = True
                    in_ignore = False
                    continue
                if content.startswith("ignore:"):
                    raise ParseError(f"line {lineno}: unsupported shape for ignore block")
                raise ParseError(f"line {lineno}: unexpected top-level line {content!r}")
            if not in_ignore:
                raise ParseError(f"line {lineno}: unexpected indented content before ignore:")
            if content.startswith("-"):
                if len(content) > 1 and not content[1].isspace():
                    raise ParseError(
                        f'line {lineno}: expected list item form "- key: value"'
                    )
                _finish_item(cur)
                cur = {"_line": lineno}
                items.append(cur)
                rest = content[1:].strip()
                if rest:
                    _parse_key_value(rest, cur, lineno)
                continue
            if cur is None:
                raise ParseError(f"line {lineno}: expected ignore entry starting with '-'")
            _parse_key_value(content, cur, lineno)
    _finish_item(cur)
    if not seen_ignore:
        raise ParseError("missing ignore: block")
    return items


def render(items):
    items = sorted(items, key=lambda x: x["vuln"])
    lines = []
    lines.append(
        "_Generated from `.grype.yaml`: "
        f"{len(items)} accepted vulnerability ID(s). Edit `.grype.yaml`, not this file._"
    )
    lines.append("")
    lines.append("| Vulnerability ID | Reason |")
    lines.append("| --- | --- |")
    for it in items:
        vid = it["vuln"]
        reason = it["reason"].replace("|", "\\|")
        lines.append(f"| `{vid}` | {reason} |")
    lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(
        prog="gen-security-md.py",
        description="Regenerate SECURITY.md from .grype.yaml and SECURITY.md.tmpl.",
    )
    parser.add_argument("app_dir", help="directory containing .grype.yaml and SECURITY.md.tmpl")
    parser.add_argument(
        "--check",
        action="store_true",
        help="exit non-zero if SECURITY.md is not in sync instead of writing it",
    )
    args = parser.parse_args()

    app_dir = os.path.abspath(args.app_dir)
    grype_yaml = os.path.join(app_dir, ".grype.yaml")
    tmpl = os.path.join(app_dir, "SECURITY.md.tmpl")
    out = os.path.join(app_dir, "SECURITY.md")
    missing = [
        name
        for name, path in ((".grype.yaml", grype_yaml), ("SECURITY.md.tmpl", tmpl))
        if not os.path.exists(path)
    ]
    if missing:
        if args.check:
            print(
                f"error: {app_dir}: missing {', '.join(missing)}",
                file=sys.stderr,
            )
            sys.exit(1)
        print(f"Skipping {app_dir}: missing .grype.yaml or SECURITY.md.tmpl", file=sys.stderr)
        sys.exit(0)
    try:
        items = parse_ignore(grype_yaml)
    except ParseError as exc:
        print(f"error: {grype_yaml}: {exc}", file=sys.stderr)
        sys.exit(1)
    gen = render(items)
    with open(tmpl, encoding="utf-8") as f:
        content = f.read()
    new = content.replace("{{ACCEPTED}}", gen)
    old = open(out, encoding="utf-8").read() if os.path.exists(out) else None

    if args.check:
        if new != old:
            print(
                f"{out} is out of date with .grype.yaml/SECURITY.md.tmpl. "
                f"Run: python3 scripts/gen-security-md.py {args.app_dir}",
                file=sys.stderr,
            )
            sys.exit(1)
        print("SECURITY.md up to date.")
        return

    if new != old:
        with open(out, "w", encoding="utf-8") as f:
            f.write(new)
        print(f"Updated {out} ({len(items)} entries).")
    else:
        print("SECURITY.md up to date.")


if __name__ == "__main__":
    main()
