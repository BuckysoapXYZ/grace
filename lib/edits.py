#!/usr/bin/env python3
"""edits.py: apply a model's answer to one template (docs/agents.md, grace prompt --ui for domain-owned templates).

    edits.py apply <answer.json> <file> <rel-path>

The answer is either search/replace edits

    {"edits": [{"search": "exact text from the current file", "replace": "new text"}, ...]}

(an edit may name "path"; it must be <rel-path>), or, for a file under WHOLE_LIMIT bytes or a new file, the complete
file {"<rel-path>": "..."}. Edits apply in order, each to the result of the one before, and all or nothing: an edit
whose search text does not occur exactly once rejects the answer. Rejections print one line each, written for the
model to correct its next answer; the exit status is 1.
"""
import json
import os
import sys

WHOLE_LIMIT = 4096


def apply(answer, text, rel, new_file=False):
    """apply(answer, text, rel) -> (new text, problems)."""
    if not isinstance(answer, dict):
        return text, ["the answer must be a JSON object"]
    if rel in answer and len(answer) == 1:
        whole = answer[rel]
        if not isinstance(whole, str):
            return text, [f"\"{rel}\" must be the complete file as a string"]
        if not new_file and len(text.encode()) >= WHOLE_LIMIT:
            return text, [f"{rel} is {len(text.encode())} bytes; return search/replace edits "
                          "({\"edits\": [{\"search\": ..., \"replace\": ...}]}), not the whole file"]
        return whole, []
    edits = answer.get("edits") if set(answer) == {"edits"} else None
    if not isinstance(edits, list) or not edits:
        return text, ['the answer must be {"edits": [{"search": "...", "replace": "..."}]}']
    problems = []
    for n, edit in enumerate(edits, 1):
        if not isinstance(edit, dict) or not isinstance(edit.get("search"), str) \
                or not isinstance(edit.get("replace"), str) or set(edit) - {"path", "search", "replace"}:
            problems.append(f"edit {n}: needs exactly \"search\" and \"replace\" strings")
            continue
        path = edit.get("path", rel)
        if path not in (rel, rel.removeprefix("ui/")):
            problems.append(f"edit {n}: only {rel} may be edited, not {path}")
            continue
        search = edit["search"]
        if not search:
            problems.append(f"edit {n}: \"search\" is empty; copy the exact text to replace from the current file")
            continue
        count = text.count(search)
        if count == 0:
            hint = ""
            first = search.strip().splitlines()[0].strip() if search.strip() else ""
            if first and first in text:
                hint = f"; its first line \"{first[:60]}\" is there, so a later line differs (spaces, quotes?)"
            problems.append(f"edit {n}: \"search\" does not occur in the current file{hint}; copy it exactly")
            continue
        if count > 1:
            problems.append(f"edit {n}: \"search\" occurs {count} times; include more surrounding lines so it occurs once")
            continue
        text = text.replace(search, edit["replace"], 1)
    return text, problems


def main(argv):
    if len(argv) != 4 or argv[0] != "apply":
        print("usage: edits.py apply <answer.json> <file> <rel-path>", file=sys.stderr)
        return 2
    _, answer_path, path, rel = argv
    try:
        with open(answer_path, encoding="utf-8") as f:
            answer = json.load(f)
    except (OSError, ValueError) as e:
        print(f"the answer is not valid JSON: {e}")
        return 1
    new_file = not os.path.exists(path)
    text = "" if new_file else open(path, encoding="utf-8").read()
    result, problems = apply(answer, text, rel, new_file)
    if problems:
        print("\n".join(problems))
        return 1
    if result == text:
        print("the edits change nothing")
        return 1
    with open(path, "w", encoding="utf-8") as f:
        f.write(result)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
