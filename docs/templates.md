# Make the app's pages clear

Every record gets standard list, view, edit and create pages. To change how one page looks, add a template under
the domain's `ui/` folder. A template is a small HTML fragment saved as a `.xyz` file; it is combined with the
page's values and moves from the contract.

Use the table in [the README](../README.md#html-for-it) or the domain's `AGENTS.md` to find the template for a page.
For example, `ui/shared/list/gohtml.{{ snake .Name }}.xyz` changes the list shared by the domain's record types. A
page specific to one type belongs under its type's folder.

Rules that keep a template working when the app changes:

- Never write a URL. Link through a move: a page's moves, or a record's own pages (list, view, edit, create).
- Use only the values, moves and helpers the page offers. The template contract at
  [contract/spec.go](../contract/spec.go) lists them; the helpers are in [contract/prompt.md](../contract/prompt.md).
- Runtime values need the extra escaping shown in the existing templates, because some templates are expanded
  twice.
- Files listed in `archetype.lock` come from grace's defaults; change them with `grace reforge`, not by hand.

`grace ui --check <domain>` checks the templates and prints one line per problem. Use
`grace prompt <project> --ui <template> "<description>"` to propose a change to one template: grace checks the
proposal and prints a diff. It does not silently overwrite your template.
