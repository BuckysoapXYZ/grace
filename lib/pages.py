"""pages.py: the pages of a domain, read from the line comments of contract/workflow.go (docs/agents.md).

This reads comments, it does not parse Go: a page is declared as

    // TodayPage @ui: route="/grow/today", title="Today on the farm"
    // TodayPage @xyz: value="DueTasks = sort_by(...)"
    type TodayPage interface {
        Home() HomePage
        // OpenTask @ui: label="Complete task", icon="arrow-up-right", placement="row"
        OpenTask(TaskID TaskID) ChoreCreatePage
    }

A method returning a page is a move; its parameter types (`OpenTask(TaskID TaskID)`, `Tab(TabID)`) are the state of
the target page, named by type (`.TaskID`) and filled from the route placeholder `{task_id}`. Any other method is
data: `Farm() Farm` loads the record with the page's ID, `Chores() []Chore` lists a type; templates read it by the
method name. A page without a route gets `/<snake name without Page>/{param}...`. `// Workflow @xyz: value="..."`
lines are values every page can use. This is the page graph the build uses.
"""
import re

_UI = re.compile(r'^//\s*(\w+)\s+@ui:\s*(.*)$')
_XYZ = re.compile(r'^//\s*(\w+)\s+@xyz:\s*(\w+)="(.*?)"\s*(?:,\s*(\w+)="(.*)")?\s*$')
_ATTR = re.compile(r'(\w+)="((?:[^"\\]|\\.)*)"')
_TYPE = re.compile(r'^type\s+(\w+)\s+interface\s*\{')
_METHOD = re.compile(r'^\s+(\w+)\(([^)]*)\)\s*(\[\])?\s*([\w.]+)\s*$')
_VALUE_NAME = re.compile(r'^\s*([A-Za-z_]\w*)\s*(\(([^)]*)\))?\s*=(?!=)')
_PARAM = re.compile(r'\{(\w+)\}')
_SPEC_TYPE = re.compile(r'^type\s+(\w+)\s+interface\s*\{', re.MULTILINE)
# Names the layout puts into every page context (workflow_pages.go pageContextReserved).
LAYOUT_NAMES = ("Project", "BaseUrl", "baseUrl", "Entities", "Module", "Domain")


def camel(name):
    """camel("task_id") -> "TaskID"; the name a route parameter has on the page."""
    return "".join("ID" if part.lower() == "id" else part[:1].upper() + part[1:] for part in name.split("_") if part)


def snake(name):
    """snake("TodayPage") -> "today_page"; the name of a page template."""
    s = re.sub(r'([A-Z]+)([A-Z][a-z])', r'\1_\2', name)
    s = re.sub(r'([a-z0-9])([A-Z])', r'\1_\2', s)
    return s.lower()


class Page:
    def __init__(self, name, line):
        self.name = name
        self.line = line
        self.route = ""
        self.title = ""
        self.values = []      # [(name, args or None, expr, line)]
        self.guards = []      # [(expr, refuse)]
        self.moves = []       # [{name, params, target, label, icon, placement, action, line}]
        self.data = []        # [(method, type, is_list)]
        self.params = []      # parameter types, from the moves that reach the page
        self.declared = False
        self.default_route = False

    @property
    def path(self):
        return self.route.split("?", 1)[0]

    def names(self):
        """The names a template can read at the top of the page: values, state (parameters), data."""
        out = [v[0] for v in self.values if v[1] is None]
        out += [p for p in self.params if p not in out]
        out += [d[0] for d in self.data if d[0] not in out]
        return out


def parse(text):
    """parse(workflow.go text) -> (pages: {name: Page}, workflow_values: [(name, args, expr, line)])."""
    pages = {}
    workflow_values = []
    pending_move = {}
    current = None

    def page(name, line):
        if name not in pages:
            pages[name] = Page(name, line)
        return pages[name]

    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.rstrip()
        stripped = line.strip()
        if current is None:
            m = _TYPE.match(stripped)
            if m:
                current = m.group(1)
                if current.endswith("Page"):
                    p = page(current, n)
                    p.declared = True
                    p.line = n
                pending_move = {}
                continue
            m = _UI.match(stripped)
            if m and m.group(1).endswith("Page"):
                p = page(m.group(1), n)
                attrs = dict(_ATTR.findall(m.group(2)))
                p.route = attrs.get("route", p.route)
                p.title = attrs.get("title", p.title)
                continue
            m = _XYZ.match(stripped)
            if m:
                owner, key, val = m.group(1), m.group(2), m.group(3)
                if key == "value":
                    vm = _VALUE_NAME.match(val)
                    if vm:
                        entry = (vm.group(1), vm.group(3) if vm.group(2) else None, val[vm.end():].strip(), n)
                        if owner == "Workflow":
                            workflow_values.append(entry)
                        elif owner.endswith("Page"):
                            page(owner, n).values.append(entry)
                elif key == "guard" and owner.endswith("Page"):
                    page(owner, n).guards.append((val, m.group(5) if m.group(4) == "refuse" else ""))
            continue
        if stripped == "}":
            current = None
            continue
        if stripped.startswith("//"):
            m = _UI.match(stripped)
            if m:
                pending_move = dict(_ATTR.findall(m.group(2)))
            continue
        m = _METHOD.match(line)
        if m and current in pages:
            p = pages[current]
            method, args, is_list, target = m.group(1), m.group(2).strip(), m.group(3), m.group(4)
            if target.endswith("Page") and not is_list:
                params = [a.split()[-1] for a in args.split(",") if a.strip()]
                move = {"name": method, "params": params, "target": target, "line": n}
                for key in ("label", "icon", "placement", "action"):
                    if key in pending_move:
                        move[key] = pending_move[key]
                p.moves.append(move)
            else:
                p.data.append((method, target, bool(is_list)))
            pending_move = {}
    for p in pages.values():
        for move in p.moves:
            target = pages.get(move["target"])
            if target is not None and not target.params and move["params"]:
                target.params = list(move["params"])
    for p in pages.values():
        if not p.route and p.declared:
            p.route = "/" + snake(p.name[:-len("Page")]) + "".join("/{%s}" % snake(t) for t in p.params)
            p.default_route = True
    return pages, workflow_values


def spec_types(text):
    """The record types of contract/spec.go (every `type X interface`)."""
    return set(_SPEC_TYPE.findall(text))


def archetype_route(page, types):
    """The record type whose list/view/edit/create page the frame draws at page's route, or None. Those routes
    belong to the frame, so a page template bound to such a page is not used (workflow_graph.go isEntityRoute)."""
    path = page.path
    if path in ("", "/"):
        return "home"
    m = re.match(r'^/(\w+)(?:/create|/\{\w+\}|/edit/\{\w+\})?$', path)
    if not m:
        return None
    for t in types:
        if snake(t) == m.group(1):
            return t
    return None


def load(path):
    with open(path, encoding="utf-8") as f:
        return parse(f.read())
