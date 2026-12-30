# Ask grace to make a checked change

`grace prompt` accepts a plain-language request, asks a model for complete files, and checks them in a temporary
copy. Checker failures are sent back for another attempt. The default is three rounds (`GRACE_AI_ROUNDS`,
maximum 10).

```sh
grace prompt grow "track eggs collected per hen house each day"
grace prompt grow --ui TodayPage "make the cards bigger and put overdue tasks first in red"
grace prompt grow --ui list "show a search box above the bed list"
grace prompt dine --ui view "show modifiers and availability on the menu item"
```

After a proposal passes the check, grace prints a unified diff. Approve with `--yes`, or answer `y` at the
terminal prompt. Without a terminal and without `--yes`, the diff is still printed but nothing changes. For a
request that adds or changes `up` or `shared` scopes, add `--accept-scope` only after deciding those records may
leave their tier ([mesh.md](mesh.md)).

Without `--ui`, describe a contract, workflow or seed-data change. With `--ui`, name one shared template (`list`,
`view`, `create`, `edit`, `sidebar`, `layout`, `home`, `header`) or one of the domain's own templates (below).
Contract, data and shared-template proposals are checked by the build service, so they need a token. The checker,
not the model, decides what is valid.

## Choose a model

The default provider is a local Ollama at `localhost:11434` (`OLLAMA_HOST`); choose a model with `OLLAMA_MODEL`
(default `lfm2:24b-a2b`). `GRACE_AI_NUM_CTX` sets Ollama's context size and `GRACE_AI_TIMEOUT` the seconds per
answer. Set `GRACE_AI` to `anthropic`, `gemini`, `xai` or `openai` to use an optional provider. Their keys
(`ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `XAI_API_KEY`, `OPENAI_API_KEY`) are read from the environment or from
`~/.grace-ai.env`; that file must be a regular, non-symlink file with mode `600`. `OPENAI_BASE_URL` points to an
OpenAI-compatible endpoint, and `GRACE_AI_MODEL` overrides a provider's model.

Provider keys are passed to `curl` through a pipe, never as command-line arguments or in logs. They and the
natural-language prompt are sent only to the selected model provider, never to the build service. The build
service receives only the domain files needed to check the proposal, and the model never receives your build
token. `--offline` or `GRACE_AI_OFFLINE=1` refuses public model endpoints; only loopback and private addresses are
allowed.

For a deterministic provider fixture, `GRACE_AI=file:<directory>` replays `round-1.json`, `round-2.json`, and so
on. The fixture uses the same JSON file map as a model response.

The model receives the shared [contract/prompt.md](../contract/prompt.md), an optional domain `prompt.md` or
`contract/prompt.md`, the contract, and (for `--ui`) only the selected template. Existing seed rows are not sent.
Edit the prompt files to tune its behaviour.

## A domain's own templates

`--ui` with a page (`TodayPage`), a template (`page/today_page`, `list/menu_item`) or a path under `ui/shared/`
edits one of the domain's own templates. The model gets the template rules and the page's row from `AGENTS.md`
and the current file (no contract), and answers with search/replace edits:

```json
{"edits": [{"search": "exact text copied from the current file", "replace": "the new text"}]}
```

An edit is refused unless its search text occurs exactly once; the refusal says how often it occurred or which line
differed. A whole file is accepted only under 4 KB or for a new page template. Each round is checked with
`grace ui --check --page <Page>` on the staged copy, so it needs no token and no network. Stamped files (listed in
`archetype.lock`) and symlinks are refused; change those with `grace reforge`. To use your own AI tool instead, see
[agents.md](agents.md).

```sh
OLLAMA_MODEL=qwen3.6:35b-64k GRACE_AI_NUM_CTX=16384 \
  grace prompt grow --ui TodayPage --offline "make the today page cards bigger and put overdue tasks first in red"
```

A model is worth recommending only after its proposals pass the check; try a few on your own requests.
