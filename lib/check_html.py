#!/usr/bin/env python3
"""check_html.py: the HTML checks grace runs on a rendered page (docs/agents.md).

    check_html.py [--label NAME] FILE ...

Prints one line per problem, `NAME: html: message`, and exits 1 when there is any. A page must have balanced
tags (end tags HTML lets you leave out, such as </p> or </li>, may be left out) and no visible template artifacts:
`{{`, `}}`, a literal `\\n` or `\\t`, `$(`, `${` or `<no value>`. Text inside <script>, <style> and <template> is
not visible and is not checked for artifacts.
"""
from html.parser import HTMLParser
import pathlib
import sys

VOID_TAGS = {
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
}
# Elements whose end tag HTML allows to be implied by the parent's end tag.
OPTIONAL_END = {
    "p", "li", "dt", "dd", "option", "optgroup", "tr", "td", "th", "thead", "tbody", "tfoot",
    "colgroup", "caption", "rb", "rt", "rtc", "rp", "html", "head", "body",
}
HIDDEN_TEXT = {"script", "style", "template", "textarea", "noscript"}
ARTIFACTS = ("{{", "}}", r"\n", r"\t", "$(", "${", "<no value>")


class PageParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.problems = []
        self.text = []
        self.tags = []

    def handle_starttag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))
        if tag in VOID_TAGS:
            return
        if tag == "p" or tag in ("li", "dt", "dd", "option", "tr", "td", "th"):
            # A new paragraph or list item implicitly closes an open one of the same kind.
            if self.stack and self.stack[-1] == tag and tag in OPTIONAL_END:
                self.stack.pop()
        self.stack.append(tag)

    def handle_startendtag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))

    def handle_endtag(self, tag):
        if tag in VOID_TAGS:
            return
        if tag not in self.stack:
            if tag != "p":  # a stray </p> is an empty paragraph in HTML; anything else is a mistake
                self.problems.append(f"unbalanced closing tag </{tag}> (line {self.getpos()[0]})")
            return
        while self.stack:
            top = self.stack.pop()
            if top == tag:
                return
            if top not in OPTIONAL_END:
                self.problems.append(f"<{top}> is not closed before </{tag}> (line {self.getpos()[0]})")

    def handle_data(self, data):
        if not any(t in HIDDEN_TEXT for t in self.stack):
            self.text.append(data)


def check(html):
    """check(html) -> (parser, problems)."""
    page = PageParser()
    page.feed(html)
    page.close()
    problems = list(page.problems)
    left = [t for t in page.stack if t not in OPTIONAL_END]
    if left:
        problems.append("unclosed tags at the end: " + " ".join(f"<{t}>" for t in left))
    visible = " ".join(page.text)
    for artifact in ARTIFACTS:
        if artifact in visible:
            at = visible.index(artifact)
            near = " ".join(visible[max(0, at - 30):at + 30].split())
            problems.append(f"template artifact {artifact} in visible text: ...{near}...")
    return page, problems


def main(argv):
    label = None
    files = []
    it = iter(argv)
    for arg in it:
        if arg == "--label":
            label = next(it, None)
        else:
            files.append(arg)
    if not files:
        print("usage: check_html.py [--label NAME] FILE ...", file=sys.stderr)
        return 2
    bad = 0
    for name in files:
        _, problems = check(pathlib.Path(name).read_text(errors="replace"))
        for problem in problems:
            print(f"{label or name}: html: {problem}")
            bad = 1
    return bad


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
