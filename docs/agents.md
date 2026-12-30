# Restyle a domain with your own AI tool

The look of a domain lives in `<domain>/ui/` and is yours to change. Any AI coding tool can do it: Junie,
Claude Code, opencode, Cursor, Codex, aider, with a hosted model or a local one on Ollama. grace gives every tool
the same two things:

- `<domain>/AGENTS.md`: what the folder holds, how to make and check a change, the contract vocabulary (with
  examples from the domain's own contract), which templates may be edited, the template rules and one row per page
  (route, template, values, data, moves). `grace agents <domain>` writes it; `grace reforge` keeps it current.
  `CLAUDE.md` beside it points Claude Code at it.
- `grace ui --check <domain>`: one line per problem, and an `ok` line when the templates pass.

**Open the domain folder (`grow/`, not the folder above it) as the project**, so the tool finds `AGENTS.md` at its
root. `grace` is `../grace/grace` from there when it is not on your PATH.

No AI coding tool, only Ollama? `grace prompt grow --ui TodayPage --offline "<request>"` does the same with the same
rules and checker, in one command ([prompt.md](prompt.md)).

The checker proves that templates are well formed; a person still judges the look. Ask the tool for small edits
and a check after every edit, and use `git diff` and `git checkout -- ui/...` to review or undo.

## Junie

Junie reads `AGENTS.md` from the project root (or `.junie/AGENTS.md`, which takes precedence). Open the domain
folder as the project in the IDE or run Junie CLI in it, and ask for the change ("make the today page cards bigger
and put overdue tasks first in red"). To use a local model, add it under `/account` → *Custom models and
endpoints* → Ollama, or as a profile in `.junie/models/<name>.json`:

```json
{ "baseUrl": "http://localhost:11434/v1/chat/completions", "id": "qwen3.6:35b-64k", "apiType": "OpenAICompletion" }
```

and run `junie --model custom:<name> "<request>"`.

## opencode

opencode reads `AGENTS.md` from the folder it runs in. A config that uses a local Ollama and lets the model run
only the checker and read-only commands (`OPENCODE_CONFIG=<file>`, or `opencode.json` in the folder):

```json
{
  "provider": {
    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "options": { "baseURL": "http://localhost:11434/v1" },
      "models": { "qwen3.6:35b-64k": { "tools": true } }
    }
  },
  "model": "ollama/qwen3.6:35b-64k",
  "share": "disabled",
  "permission": {
    "edit": "allow", "webfetch": "deny", "external_directory": "deny",
    "bash": { "*": "deny", "grace ui --check*": "allow", "../grace/grace ui --check*": "allow",
              "git diff*": "allow", "git checkout -- ui/*": "allow", "ls*": "allow", "cat *": "allow" }
  }
}
```

```sh
cd grow && opencode run "Make the today page cards bigger and put overdue tasks first in red. Check your work."
```

If a run stops before the request is met, continue it with one short follow-up (`opencode run --continue
"finish and run the check"`).
