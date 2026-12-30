#!/usr/bin/env python3
"""check_ui.py: the checks behind `grace ui --check` (docs/agents.md). The static pass needs no docker and no network;
the render pass fetches the pages of a throwaway stack that grace starts.

    check_ui.py static <domain-dir> [<ui-dir>] [--page XxxPage]
    check_ui.py mark <domain-dir> <ui-dir>      # add a page marker to every bound template of a staged copy
    check_ui.py render <domain-dir> <ui-dir> --base URL --log FILE --db CONTAINER [--db-name data] [--page XxxPage]
    check_ui.py render <domain-dir> <ui-dir> --log FILE --log-only   # only the template errors the core logged
    check_ui.py routes <domain-dir>             # Page<TAB>route<TAB>params, one line per page
    check_ui.py bindings <domain-dir> [<ui-dir>] # Page<TAB>template path, one line per bound template

`<ui-dir>` defaults to `<domain-dir>/ui`; give it to check a staged copy. Problems print one per line as
`path[:line]: kind: message`; the exit status is 1 when there is any.

A template is expanded twice. When the core starts it evaluates the file against the page (the page level:
`{{ range .Transitions }}`, `{{ .Navigate }}`); on each request it runs the result against the page's values (the
runtime level, written escaped: `{{ "{{" }} .DueTasks {{ "}}" }}`). Both levels are checked.
"""
import concurrent.futures
import difflib
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_html  # noqa: E402
import pages as pagelib  # noqa: E402

FRAME_NAMES = ("layout", "header", "sidebar", "breadcrumb", "home")
OPEN = ("if", "range", "with", "define", "block")
SCOPED = ("range", "with", "define", "block")
# Characters Go's template parser refuses outside strings in an action.
BAD_CHARS = set("{}<>;[]!&*?@#~^%")
LINK = re.compile(
    r'''<(?!link\b)\w[^>]*?\b(href|action|formaction|hx-get|hx-post|hx-put|hx-patch|hx-delete)\s*=\s*(["'])/(?![/])''',
    re.IGNORECASE)
JS_LINK = re.compile(r'''\b(?:window\.)?location(?:\.href)?\s*=\s*(["'`])/(?!/)''')
PAGE_LINE = re.compile(r'^\{\{-?\s*/\*\s*@page:\s*(\w+)\s*\*/\s*-?\}\}')


class Problems:
    """Problem lines fail the check; notes are printed but do not."""

    def __init__(self):
        self.lines = []
        self.notes = []

    def add(self, path, line, kind, message):
        where = f"{path}:{line}" if line else path
        self.lines.append(f"{where}: {kind}: {message}")

    def note(self, path, message):
        self.notes.append(f"{path}: note: {message}")


# --- templates ------------------------------------------------------------------------------------------------

def _scan_action(text, i):
    """Scan an action whose `{{` starts at i. Returns (end, inner, error, error_offset); end is past `}}`."""
    j = i + 2
    n = len(text)
    if text.startswith("/*", j) or text.startswith("- /*", j) or text.startswith("-/*", j):
        close = text.find("*/", j)
        if close < 0:
            return n, text[i + 2:], "unclosed comment", i
        end = text.find("}}", close)
        if end < 0:
            return n, text[i + 2:], "unclosed {{", i
        return end + 2, text[i + 2:end], None, None
    while j < n:
        c = text[j]
        if text.startswith("}}", j):
            return j + 2, text[i + 2:j], None, None
        if c == '"':
            k = j + 1
            while k < n and text[k] != '"':
                if text[k] == "\\":
                    k += 1
                elif text[k] == "\n":
                    return k, text[i + 2:k], "unterminated quoted string", j
                k += 1
            if k >= n:
                return n, text[i + 2:], "unterminated quoted string", j
            j = k + 1
            continue
        if c == "`":
            k = text.find("`", j + 1)
            if k < 0:
                return n, text[i + 2:], "unterminated raw string", j
            j = k + 1
            continue
        if c == "'":
            k = j + 1
            while k < n and text[k] != "'":
                if text[k] == "\\":
                    k += 1
                k += 1
            j = k + 1
            continue
        if c in BAD_CHARS:
            return j, text[i + 2:j], f"unexpected {c!r} in an action (is a }}}} missing?)", j
        j += 1
    return n, text[i + 2:], "unclosed {{", i


def actions(text):
    """Yield (start, end, inner, error, error_offset) for every action of one template level."""
    i = 0
    while True:
        i = text.find("{{", i)
        if i < 0:
            return
        end, inner, error, at = _scan_action(text, i)
        yield i, end, inner, error, at
        i = max(end, i + 2)


def _strip(inner):
    s = inner.strip()
    if s.startswith("-"):
        s = s[1:]
    if s.endswith("-"):
        s = s[:-1]
    return s.strip()


def _literal(inner):
    """The text a page-level action prints when it is a single string literal, else None."""
    s = _strip(inner)
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"`":
        body = s[1:-1]
        if s[0] == '"':
            try:
                return bytes(body, "utf-8").decode("unicode_escape")
            except UnicodeDecodeError:
                return body
        return body
    return None


def runtime_text(text):
    """The runtime template the page level produces, with the same line numbers: string literals are printed,
    every other page-level action becomes `X` (followed by the newlines it spanned)."""
    out = []
    last = 0
    for start, end, inner, error, _ in actions(text):
        out.append(text[last:start])
        if error:
            out.append("X" + "\n" * text.count("\n", start, end))
        else:
            lit = _literal(inner)
            if lit is not None and "\n" not in lit:
                out.append(lit + "\n" * text.count("\n", start, end))
            else:
                out.append("X" + "\n" * text.count("\n", start, end))
        last = end
    out.append(text[last:])
    return "".join(out)


def _line(text, offset):
    return text.count("\n", 0, offset) + 1


_FIELD = re.compile(r'(\$\w*)?((?:\.[A-Za-z_]\w*)+)')


def _root_names(inner, dot_is_root):
    """Names an action reads from the page: `$.X` anywhere, `.X` only where the dot is the page."""
    s = re.sub(r'"(?:[^"\\]|\\.)*"|`[^`]*`', '""', inner)
    for m in _FIELD.finditer(s):
        before = s[m.start() - 1] if m.start() > 0 else " "
        if before.isalnum() or before in "_)]":
            continue
        var = m.group(1)
        first = m.group(2).split(".")[1]
        if var == "$" or (var is None and dot_is_root):
            yield first


def check_level(path, text, level, problems, names=None, page=None):
    """Check one level: actions scan, blocks balance; with names, report root names the page doesn't have."""
    stack = []
    for start, end, inner, error, at in actions(text):
        if error:
            # Go stops at the first parse error; so do we, the rest would only be its echo.
            problems.add(path, _line(text, at), "template", f"{error} ({level})")
            return
        s = _strip(inner)
        if s.startswith("/*"):
            continue
        word = s.split(None, 1)[0] if s else ""
        word = word.split("(", 1)[0]
        if names is not None and word not in ("define", "block", "template", "end"):
            dot_is_root = not any(k in SCOPED for k, _ in stack)
            for name in _root_names(s, dot_is_root):
                if name not in names:
                    own = names.get("__own__", [])
                    hint = ", ".join(own[:12]) + (" ..." if len(own) > 12 else "")
                    problems.add(path, _line(text, start), "name",
                                 f"unknown value .{name}; {page} has: {hint or 'no values'}")
        if word in OPEN:
            stack.append((word, _line(text, start)))
        elif word == "else":
            if not stack:
                problems.add(path, _line(text, start), "template", f"{{{{ else }}}} outside a block ({level})")
        elif word == "end":
            if not stack:
                problems.add(path, _line(text, start), "template",
                             f"{{{{ end }}}} without an opening if/range/with ({level})")
            else:
                stack.pop()
    for word, line in stack:
        problems.add(path, line, "template", f"{{{{ {word} }}}} is never closed with {{{{ end }}}} ({level})")


def check_template(path, text, problems, names=None, page=None):
    before = len(problems.lines)
    check_level(path, text, "page level", problems)
    if len(problems.lines) == before:
        check_level(path, runtime_text(text), "runtime", problems, names, page)
    for n, line in enumerate(text.splitlines(), 1):
        if LINK.search(line) or JS_LINK.search(line):
            problems.add(path, n, "link", "literal link; links are moves: use the page's transition (.Navigate)")


# --- files ----------------------------------------------------------------------------------------------------

def _sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def frame_files(ui_dir):
    """The archetype-owned files of a ui/ tree (relative to the domain, `ui/...`), as grace's _frame_files."""
    out = []
    for name in FRAME_NAMES:
        p = os.path.join(ui_dir, "shared", f"gohtml.{name}.xyz")
        if os.path.lexists(p):
            out.append(f"ui/shared/gohtml.{name}.xyz")
    for kind in ("list", "view", "create", "edit"):
        d = os.path.join(ui_dir, "shared", kind)
        if os.path.isdir(d):
            for f in sorted(os.listdir(d)):
                if "{{" in f:
                    out.append(f"ui/shared/{kind}/{f}")
    return sorted(out)


def read_lock(domain_dir):
    stamped, pending = {}, set()
    try:
        with open(os.path.join(domain_dir, "archetype.lock"), encoding="utf-8") as f:
            for line in f:
                if line.startswith("#"):
                    continue
                parts = line.rstrip("\n").split("\t")
                if parts[0] == "stamped" and len(parts) == 3:
                    stamped[parts[2]] = parts[1]
                elif parts[0] == "pending" and len(parts) == 2:
                    pending.add(parts[1])
    except FileNotFoundError:
        pass
    return stamped, pending


def _git_head_blob(domain_dir, rel):
    try:
        top = subprocess.run(["git", "-C", domain_dir, "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, check=True).stdout.strip()
        path = os.path.relpath(os.path.join(os.path.realpath(domain_dir), rel), top)
        return subprocess.run(["git", "-C", top, "show", f"HEAD:{path}"], capture_output=True, check=True).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None


def check_files(domain_dir, ui_dir, problems):
    """Every file of ui/ is a regular file, no Go, and frame files are unchanged."""
    real_ui = os.path.realpath(os.path.join(domain_dir, "ui"))
    staged = os.path.realpath(ui_dir) != real_ui
    real_dir = os.path.realpath(ui_dir)
    for root, dirs, files in os.walk(ui_dir):
        for name in sorted(dirs + files):
            p = os.path.join(root, name)
            rel = "ui/" + os.path.relpath(p, ui_dir)
            if os.path.islink(p):
                target = os.path.realpath(p)
                if not target.startswith(real_dir + os.sep) or not os.path.isfile(target):
                    problems.add(rel, None, "file", "a symlink under ui/ must point at a file inside ui/")
            elif name in files and not os.path.isfile(p):
                problems.add(rel, None, "file", "not a regular file")
            elif name.endswith(".go"):
                problems.add(rel, None, "file", "no Go under ui/: values and moves are contract changes (grace check)")
    stamped, pending = read_lock(domain_dir)
    for rel in frame_files(ui_dir):
        p = os.path.join(ui_dir, rel[len("ui/"):])
        if not os.path.isfile(p) or os.path.islink(p):
            continue
        if rel in stamped:
            if _sha(p) != stamped[rel]:
                problems.add(rel, None, "frame", "frame file changed; this is the frame: reforge (grace reforge)")
            continue
        if staged:
            original = os.path.join(real_ui, rel[len("ui/"):])
            same = os.path.isfile(original) and _sha(original) == _sha(p)
        else:
            blob = _git_head_blob(domain_dir, rel)
            same = blob is None or hashlib.sha256(blob).hexdigest() == _sha(p)
        if not same:
            problems.add(rel, None, "frame", "frame file changed; this is the frame: reforge (grace reforge)")
    for rel in stamped:
        if not os.path.lexists(os.path.join(ui_dir, rel[len("ui/"):])):
            problems.add(rel, None, "frame", "frame file removed; this is the frame: reforge (grace reforge)")


def templates(ui_dir):
    for root, _, files in os.walk(ui_dir):
        for name in sorted(files):
            if name.endswith(".xyz") and not os.path.islink(os.path.join(root, name)):
                p = os.path.join(root, name)
                yield "ui/" + os.path.relpath(p, ui_dir), p


def bindings(ui_dir):
    """{template rel path: page name} for every template whose first line is `{{/* @page: XxxPage */}}`."""
    out = {}
    for rel, p in templates(ui_dir):
        with open(p, encoding="utf-8", errors="replace") as f:
            first = f.readline()
        m = PAGE_LINE.match(first.strip())
        if m:
            out[rel] = m.group(1)
    return out


def static(domain_dir, ui_dir, only_page=None):
    problems = Problems()
    workflow = os.path.join(domain_dir, "contract", "workflow.go")
    pages, workflow_values = pagelib.load(workflow) if os.path.isfile(workflow) else ({}, [])
    spec = os.path.join(domain_dir, "contract", "spec.go")
    types = pagelib.spec_types(open(spec, encoding="utf-8").read()) if os.path.isfile(spec) else set()
    common = {v[0] for v in workflow_values if v[1] is None} | set(pagelib.LAYOUT_NAMES)
    check_files(domain_dir, ui_dir, problems)
    frames = set(frame_files(ui_dir))
    bound = bindings(ui_dir)
    seen = {}
    for rel, p in templates(ui_dir):
        page_name = bound.get(rel)
        if only_page and page_name != only_page:
            continue
        with open(p, encoding="utf-8", errors="replace") as f:
            text = f.read()
        names = None
        if rel.startswith("ui/shared/page/"):
            if page_name is None:
                problems.add(rel, 1, "page", "a page template starts with {{/* @page: XxxPage */}}")
            elif page_name not in pages:
                close = difflib.get_close_matches(page_name, list(pages), n=3)
                problems.add(rel, 1, "page", f"unknown page {page_name}"
                             + (f"; did you mean {', '.join(close)}?" if close else "; pages are declared in contract/workflow.go"))
            else:
                if page_name in seen:
                    problems.add(rel, 1, "page", f"{page_name} is already bound by {seen[page_name]}")
                seen[page_name] = rel
                page = pages[page_name]
                names = dict.fromkeys(set(page.names()) | common, True)
                names["__own__"] = sorted(page.names())
                owner = pagelib.archetype_route(page, types)
                if owner:
                    problems.note(rel, f"{page_name} is at {page.path}, which the frame draws for {owner}; "
                                       "this template is not used")
                    names = None
        if rel in frames:
            continue  # frame files are the archetype's; only check that they are unchanged
        check_template(rel, text, problems, names, page_name)
    if only_page and only_page not in bound.values():
        if only_page not in pages:
            problems.add("contract/workflow.go", None, "page", f"unknown page {only_page}")
    return problems


# --- render pass ----------------------------------------------------------------------------------------------
# The render pass runs against a throwaway copy of the deployed stack that grace starts (docs/agents.md): the built
# image unchanged, its own database loaded from the domain's data/, the staged ui/ at /templates.

MARK = '<template data-grace-page="{}"></template>'
_TYPE_ROUTE = re.compile(r'Registering route: GET (/(\w+)(?:/create|/\{id:\[0-9\]\+\}|/edit/\{id:\[0-9\]\+\})?)\s*$')
_CORE_ERROR = re.compile(r'Error evaluating template .*?template: ([^:\s]+\.xyz):(\d+):\s*(.*)$', re.MULTILINE)
_ERROR_BODY = re.compile(r'template: (xyz\.page\.(\w+)\.gohtml):(\d+): (.*)')
_FRAME_ERROR = re.compile(r'template: (\w+)\.(view|list|create|edit):(\d+)(?::\d+)?: (.*)')
_CONTEXT_ERROR = re.compile(r'html/template:xyz\.page\.(\w+)\.gohtml:(?:(\d+):)? ?(.*)')
# html/template's escaper states, said plainly (go/src/html/template/context.go).
_STATES = {
    "stateJSSqStr": "a JavaScript string opened with ' is never closed",
    "stateJSDqStr": "a JavaScript string opened with \" is never closed",
    "stateJSTmplLit": "a JavaScript template literal opened with ` is never closed",
    "stateJSRegexp": "a JavaScript regular expression /.../ is never closed (or a quote, bracket or parenthesis "
                     "before it is unbalanced)",
    "stateJSBlockCmt": "a JavaScript /* comment is never closed",
    "stateCSSDqStr": "a CSS string opened with \" is never closed",
    "stateCSSSqStr": "a CSS string opened with ' is never closed",
    "stateCSSBlockCmt": "a CSS /* comment is never closed",
    "stateHTMLCmt": "an HTML <!-- comment is never closed",
    "stateTag": "a tag is never closed with >",
    "stateAttrName": "a tag is never closed with >",
    "stateAfterName": "a tag is never closed with >",
    "stateBeforeValue": "an attribute has = but no value",
    "stateAttr": "an attribute value's quote is never closed",
    "stateURL": "an attribute value's quote is never closed",
    "stateJS": "a <script> or an on...= attribute is never closed",
    "stateCSS": "a <style> or a style= attribute is never closed",
    "stateRCDATA": "a <textarea> or <title> is never closed",
}


def _explain(message):
    """A plain reading of an html/template escaping error, or the message itself."""
    m = re.search(r'ends in a non-text context: \{(\w+)[^}]*?\b(element\w+)?\s*<?\w*>?\}', message)
    if not m:
        return message.strip()
    plain = _STATES.get(m.group(1), f"the template ends inside {m.group(1)}")
    where = {"elementScript": " inside the <script>", "elementStyle": " inside the <style>"}.get(m.group(2) or "", "")
    return f"{plain}{where}; the page cannot render (Go: {message.strip()[:90]})"


def mark(domain_dir, ui_dir):
    """Append a marker to the @page line of every bound template (line numbers stay the same), so the render
    pass can tell whether a page's route serves its template. Only ever run on a staged copy."""
    for rel, page in bindings(ui_dir).items():
        p = os.path.join(ui_dir, rel[len("ui/"):])
        if os.path.islink(p):
            continue
        with open(p, encoding="utf-8") as f:
            first, rest = f.readline(), f.read()
        with open(p, "w", encoding="utf-8") as f:
            f.write(first.rstrip("\n") + MARK.format(page) + "\n" + rest)


def _psql(db, db_name, sql):
    try:
        out = subprocess.run(["docker", "exec", db, "psql", "-U", "postgres", "-d", db_name, "-tAc", sql],
                             capture_output=True, text=True, timeout=30)
    except (subprocess.TimeoutExpired, FileNotFoundError):
        return ""
    return out.stdout.strip().split("\n")[0].strip() if out.returncode == 0 else ""


def _first_id(db, db_name, table, column, pages_html):
    """An id to fill a route with: the first row of the table, else the first one a fetched page shows."""
    if re.fullmatch(r'\w+', table) and re.fullmatch(r'\w+', column):
        v = _psql(db, db_name, f'select "{column}" from "{table}" order by 1 limit 1')
        if v:
            return v
        v = _psql(db, db_name, "select table_name from information_schema.columns where table_schema = 'public' "
                               f"and column_name = '{column}' order by 1 limit 1")
        if v:
            w = _psql(db, db_name, f'select "{column}" from "{v}" order by 1 limit 1')
            if w:
                return w
    pats = [re.compile(r'data-field="%s"[^>]*value="(\d+)"' % re.escape(column)),
            re.compile(r'[?&]%s=(\d+)' % re.escape(column)),
            re.compile(r'/%s/(\d+)\b' % re.escape(table))]
    for html in pages_html:
        for pat in pats:
            m = pat.search(html)
            if m:
                return m.group(1)
    return ""


def _fill(route, values):
    """Fill a route's placeholders; a query parameter without a value is dropped, a path one makes it None."""
    path, _, query = route.partition("?")
    for name in re.findall(r'\{(\w+)(?::[^}]*)?\}', path):
        if not values.get(name):
            return None
    path = re.sub(r'\{(\w+)(?::[^}]*)?\}', lambda m: values[m.group(1)], path)
    parts = []
    for part in query.split("&") if query else []:
        key, _, val = part.partition("=")
        m = re.fullmatch(r'\{(\w+)\}', val)
        if m:
            if values.get(m.group(1)):
                parts.append(f"{key}={values[m.group(1)]}")
        else:
            parts.append(part)
    return path + ("?" + "&".join(parts) if parts else "")


def _fetch(base, path):
    req = urllib.request.Request(base + path, headers={"Accept": "text/html"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except (urllib.error.URLError, OSError) as e:
        return 0, str(e)


_SCRIPT = re.compile(r'<script\b([^>]*)>(.*?)</script\s*>', re.IGNORECASE | re.DOTALL)
_NODE = shutil.which("node")
_JS_SEEN = {}
_JS_LOCK = threading.Lock()


def _js_problems(html):
    """Syntax errors in a page's inline scripts, when node is installed (html/template only checks that strings
    and comments close; a missing } or ) passes it). Each distinct script is checked once."""
    if not _NODE:
        return []
    out = []
    for m in _SCRIPT.finditer(html):
        attrs, code = m.group(1), m.group(2)
        kind = re.search(r'\btype\s*=\s*["\']?([\w/+-]+)', attrs)
        kind = kind.group(1).lower() if kind else ""
        if re.search(r'\bsrc\s*=', attrs) or not code.strip() or kind not in ("", "text/javascript", "module"):
            continue
        key = hashlib.sha256((kind + "\0" + code).encode()).hexdigest()
        with _JS_LOCK:
            cached = _JS_SEEN.get(key)
        if cached is None:
            with tempfile.NamedTemporaryFile("w", suffix=".mjs" if kind == "module" else ".js", delete=False,
                                             encoding="utf-8") as f:
                f.write(code)
            try:
                r = subprocess.run([_NODE, "--check", f.name], capture_output=True, text=True, timeout=30)
                cached = "" if r.returncode == 0 else _node_error(r.stderr, code, f.name)
            except subprocess.TimeoutExpired:
                cached = ""
            finally:
                os.unlink(f.name)
            with _JS_LOCK:
                _JS_SEEN[key] = cached
        if cached:
            out.append(cached)
    return out


def _node_error(stderr, code, name):
    lines = stderr.splitlines()
    base = os.path.basename(name)
    at = next((m.group(1) for m in (re.search(re.escape(base) + r':(\d+)$', l) for l in lines) if m), None)
    line = at or "?"
    error = next((l for l in lines if re.match(r'^\w*Error:', l)), "syntax error")
    text = code.splitlines()[int(line) - 1].strip()[:80] if line.isdigit() and int(line) <= len(code.splitlines()) else ""
    return f"JavaScript {error} at line {line} of a <script>" + (f": {text}" if text else "")


def _template_of(expanded, ui_dir):
    rel = f"ui/shared/page/gohtml.{expanded}.xyz"
    return rel if os.path.exists(os.path.join(ui_dir, rel[len("ui/"):])) else f"ui (xyz.page.{expanded}.gohtml)"


def render(domain_dir, ui_dir, base, log, db, db_name="data", only_page=None, log_only=False):
    problems = Problems()
    pages, _ = pagelib.load(os.path.join(domain_dir, "contract", "workflow.go"))
    spec = os.path.join(domain_dir, "contract", "spec.go")
    types = pagelib.spec_types(open(spec, encoding="utf-8").read()) if os.path.isfile(spec) else set()
    bound = {page: rel for rel, page in bindings(ui_dir).items()}
    log_text = open(log, encoding="utf-8", errors="replace").read() if os.path.isfile(log) else ""

    # The core logs a page-level template error once per frame file it expands; report each source line once.
    # With one, the core has no layout and every page answers HTTP 500, so there is nothing more to fetch.
    for m in sorted(set(_CORE_ERROR.findall(log_text))):
        problems.add("ui/" + m[0], m[1], "template", f"{m[2].strip()} (the core, at start: every page fails)")
    if problems.lines or log_only:
        return problems, 0, []

    targets = []  # (label, path, page or None)
    for p in sorted(pages.values(), key=lambda p: p.line):
        if only_page and p.name != only_page:
            continue
        targets.append((p.name, p.route, p))
    if not only_page:
        for line in log_text.splitlines():
            m = _TYPE_ROUTE.search(line)
            if m and any(pagelib.snake(t) == m.group(2) for t in types):
                targets.append((m.group(1), m.group(1), None))
        seen_paths = set()
        targets = [t for t in targets if not (t[2] is None and t[1] in seen_paths) and not seen_paths.add(t[1])]

    fetched = []
    ids = {}

    def fill(label, route):
        values = {}
        for name in re.findall(r'\{(\w+)(?::[^}]*)?\}', route):
            if name not in ids:
                if name == "id":
                    table = route.strip("/").split("/")[0]
                    ids[("id", table)] = ids.get(("id", table)) or _first_id(db, db_name, table, f"{table}_id", fetched)
                else:
                    table = name[:-3] if name.endswith("_id") else name
                    ids[name] = _first_id(db, db_name, table, name, fetched)
            values[name] = ids[("id", route.strip("/").split("/")[0])] if name == "id" else ids[name]
        return _fill(route, values)

    # Pages without parameters first: their HTML is where ids are found for the others.
    targets.sort(key=lambda t: ("{" in t[1], t[1]))
    plain = [t for t in targets if "{" not in t[1].split("?")[0]]
    params = [t for t in targets if "{" in t[1].split("?")[0]]
    ok = 0

    def check(label, route, page, path):
        status, body = _fetch(base, path)
        out = []
        where = bound.get(page.name) if page is not None and page.name in bound else (page.name if page else route)
        if status == 0:
            out.append((where, None, "render", f"GET {path}: no answer: {body}"))
        elif status >= 500:
            m = _ERROR_BODY.search(body)
            f = _FRAME_ERROR.search(body)
            own = f and os.path.isfile(os.path.join(ui_dir, "shared", f.group(2), f"gohtml.{f.group(1)}.xyz"))
            if f and not own:
                # The frame's generic page for a type failed: archetype code, not this ui/. Reported, not failed.
                return body, [], (f"{where}: note: GET {path}: HTTP {status} in the frame's {f.group(1)} {f.group(2)} "
                                   f"page (line {f.group(3)}): {f.group(4).strip()[:120]}; not caused by ui/: report it "
                                   "with grace lint")
            c = _CONTEXT_ERROR.search(body)
            if c:
                line = f"line {c.group(2)} of the expanded template: " if c.group(2) else ""
                out.append((_template_of(c.group(1), ui_dir), None, "render",
                            f"GET {path}: HTTP {status}: {line}{_explain(c.group(3))}"))
            elif f and own:
                out.append((f"ui/shared/{f.group(2)}/gohtml.{f.group(1)}.xyz", None, "render",
                            f"GET {path}: HTTP {status}: line {f.group(3)} of the expanded template: {f.group(4).strip()}"))
            elif m:
                out.append((_template_of(m.group(2), ui_dir), None, "render",
                            f"GET {path}: HTTP {status}: line {m.group(3)} of the expanded template: {m.group(4).strip()}"))
            else:
                out.append((where, None, "render", f"GET {path}: HTTP {status}: {' '.join(body.split())[:160]}"))
        elif status >= 400:
            return body, [], (f"{where}: skip: GET {path}: HTTP {status}: {' '.join(body.split())[:120]}")
        else:
            _, html_problems = check_html.check(body)
            for problem in html_problems:
                out.append((where, None, "html", f"GET {path}: {problem}"))
            for problem in _js_problems(body):
                out.append((where, None, "script", f"GET {path}: {problem}"))
            if page is not None and page.name in bound and pagelib.archetype_route(page, types) is None:
                if MARK.format(page.name) not in body:
                    out.append((bound[page.name], None, "page",
                                f"GET {path} did not use this template; is {page.route} also another route?"))
        return body, out, None

    skips = []
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        for batch in (plain, params):
            jobs = []
            for label, route, page in batch:
                path = fill(label, route)
                if path is None:
                    where = bound.get(page.name, page.name) if page is not None else route
                    skips.append(f"{where}: skip: no id to fill {route}")
                    continue
                jobs.append(pool.submit(check, label, route, page, path))
            for job in jobs:
                body, out, skip = job.result()
                fetched.append(body)
                if skip:
                    skips.append(skip)
                elif not out:
                    ok += 1
                for where, line, kind, message in out:
                    problems.add(where, line, kind, message)
    return problems, ok, skips


def main(argv):
    if len(argv) < 2 or argv[0] not in ("static", "routes", "bindings", "mark", "render"):
        print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
        return 2
    cmd, domain_dir = argv[0], argv[1]
    rest = argv[2:]
    log_only = "--log-only" in rest
    rest = [a for a in rest if a != "--log-only"]
    opts = {}
    for key in ("--page", "--base", "--log", "--db", "--db-name"):
        if key in rest:
            i = rest.index(key)
            opts[key] = rest[i + 1] if i + 1 < len(rest) else None
            del rest[i:i + 2]
    only_page = opts.get("--page")
    ui_dir = rest[0] if rest else os.path.join(domain_dir, "ui")
    if cmd == "mark":
        mark(domain_dir, ui_dir)
        return 0
    if cmd == "render":
        problems, ok, skips = render(domain_dir, ui_dir, opts.get("--base") or "", opts.get("--log") or "",
                                     opts.get("--db") or "", opts.get("--db-name") or "data", only_page, log_only)
        for line in skips + problems.lines:
            print(line)
        if problems.lines:
            return 1
        skipped = sum(": skip: " in s for s in skips)
        notes = len(skips) - skipped
        print(f"ok: {ok} pages" + (f", {skipped} skipped" if skipped else "") + (f", {notes} notes" if notes else ""))
        return 0
    if cmd == "routes":
        pages, _ = pagelib.load(os.path.join(domain_dir, "contract", "workflow.go"))
        for p in sorted(pages.values(), key=lambda p: p.line):
            if p.route:
                print(f"{p.name}\t{p.route}\t{','.join(p.params)}")
        return 0
    if cmd == "bindings":
        for rel, page in sorted(bindings(ui_dir).items()):
            print(f"{page}\t{rel}")
        return 0
    problems = static(domain_dir, ui_dir, only_page)
    for line in problems.notes + problems.lines:
        print(line)
    return 1 if problems.lines else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
