# grace

grace teaches you to describe an app as a **contract** and to show it with plain **HTML**. You write what the app
is about; you do not write its server code. A domain holds three things:

- **`contract/spec.go`** and the optional **`contract/workflow.go`**: the records, their fields and links, the pages
  people use, and every calculation as a checked expression
- **`ui/shared/*.xyz`**: HTML templates for the pages you want to look different
- **`data/*.tsv`**: seed data, one table per file

What grace guarantees is what a contract says and what a simple HTML template can show. How a contract becomes a
running app is not part of that promise and may change.

## Try it

You need Docker and a build token. This installs grace in `~/grace`, downloads the example's current source,
builds it on `buckysoap.xyz` (about four minutes), verifies the signed result and runs it:

```sh
curl -fsSL https://raw.githubusercontent.com/BuckysoapXYZ/grace/v1/try.sh | bash -s dvdrental
```

Request a token at https://buckysoap.xyz/feedback. Export it as `GRACE_TOKEN` or save it in
`~/.config/grace/token` with mode 600 before running the command. To skip the build and run the latest published
release instead, use `curl -fsSL https://raw.githubusercontent.com/BuckysoapXYZ/grace/v1/try.sh | TRY_PREBUILT=1 bash -s dvdrental`.

The examples are [dvdrental](https://github.com/BuckysoapXYZ/dvdrental) (port 8080, a DVD rental store with the
default pages), [grow](https://github.com/BuckysoapXYZ/grow) (8081, market garden records and planning),
[dine](https://github.com/BuckysoapXYZ/dine) (8082, a restaurant: menus, tabs, tickets, closeouts) and
[farm](https://github.com/BuckysoapXYZ/farm) (8083, a shared garden game and plant-growth simulation).
`~/grace/grace launch --down dvdrental` stops one; its data is kept.

## Guides

- [Your contract](docs/contract.md): records, pages, expressions and scopes.
- [Games on Grace](docs/games.md): deterministic simulation values, shared clocks and multi-viewer updates.
- [Writing templates](docs/templates.md): find and change the HTML of a page.
- [Using `grace prompt`](docs/prompt.md): let a local model or a provider propose a checked change.
- [Your own AI tool](docs/agents.md): restyle a domain with Junie, Claude Code, opencode and others.
- [Scopes](docs/mesh.md): who may see a record (`local`, `up`, `shared`).
- [Releases](docs/release.md): `grace build`, `grace launch`, `grace update`, verifying a release, domain CI.

## A contract

A contract is a list of named things. A **value** is a named type (`PlotArea`). A **record** is a type with fields
(`Plot` has a name and an area). A **page** is a place people go; a **move** goes from one page to another and may
write on the way; a **guard** says when a page or move is allowed, and what to answer when it is not. A **scope**
says who may see a record. Calculations are expressions over values, never code of your own.

Today a contract is written as Go type declarations with annotations in their comments:

```go
type PlotID int32
type PlotArea float64
type PlotYieldKg float64

type Spec interface {
    // Plot @ui: sidebar_icon="grid"
    Plot() Plot
}

type Plot interface {
    PlotID() PlotID
    Name() Name
    PlotArea() PlotArea
}

// PlotReport @xyz: storage="service"
type PlotReport interface {
    Plot
    // Yield @xyz: expr="PlotArea * 2.5"
    Yield() PlotYieldKg
}
```

`PlotReport` adds a computed field to `Plot` without changing it. The syntax may change; the ideas (values,
records, pages, moves, guards, scopes) stay. A domain ships no Go of its own beyond these two files: `grace check`
refuses any other Go file. [docs/contract.md](docs/contract.md) explains the parts; the template contract and the
expression grammar are in [contract/spec.go](contract/spec.go).

## HTML for it

Every record gets standard list, view, create and edit pages. To change how one looks, put an HTML template in
`ui/shared/`. A template sees the page's values and moves by name, so it never writes a URL: it links through a
move. The shared templates are:

| Template key | File |
|---|---|
| `list` | `ui/shared/list/gohtml.{{ snake .Name }}.xyz` |
| `view` | `ui/shared/view/gohtml.{{ snake .Name }}.xyz` |
| `create` | `ui/shared/create/gohtml.{{ snake .Name }}.xyz` |
| `edit` | `ui/shared/edit/gohtml.{{ snake .Name }}.xyz` |
| `sidebar` | `ui/shared/gohtml.sidebar.xyz` |
| `layout` | `ui/shared/gohtml.layout.xyz` |
| `home` | `ui/shared/gohtml.home.xyz` |
| `header` | `ui/shared/gohtml.header.xyz` |

Some files are stamped from grace's defaults and listed in the domain's `archetype.lock`; `grace reforge` updates
them, and `grace check` tells you when one differs. The rest of `ui/` is yours. `grace ui --check <domain>`
checks your templates and prints one line per problem. More in [docs/templates.md](docs/templates.md).

## Seed data

TSV files in `data/` hold the starting records, one file per record type, one row per record. A new app starts
with them.

## Commands

Put grace on your PATH (`export PATH="$PWD/grace:$PATH"`) with the domains next to it. grace needs bash, curl,
tar, python3 and `ssh-keygen`; Docker to run a domain.

```sh
grace projects                         list the domains (folders with a contract/spec.go)
grace files dine                       list the files grace sends for a build
grace check --offline dine             local checks only: no Go of your own, archetype.lock up to date
grace check dine                       the full check by the build service (needs a token)
grace check --accept-scope grow        accept the contract's up/shared scopes
grace lint dine                        a free check; works without a token
grace build --out release dine         build a signed release folder (docs/release.md)
grace launch <image|dir|url>           verify a release and run it with its own database (--port, --down)
grace update dine --from <url|dir>     verify and switch a host to a new release (--rollback)
grace prompt dine --ui list "..."      propose and check a change (docs/prompt.md)
grace ui --check grow                  check grow/ui (docs/agents.md)
grace reforge grow                     update the stamped templates and archetype.lock
grace agents grow                      write grow/AGENTS.md, the rules for any AI tool
grace graph dine                       print the record and page graph as Graphviz DOT
grace man                              the full manual
```

`grace help` prints the synopsis and the environment. The main settings:

| Variable | Meaning |
|---|---|
| `GRACE_BUILD_URL` | the build service (default `https://buckysoap.xyz/build`) |
| `GRACE_TOKEN`, `BUCKYSOAP_TOKEN` | the build token (`GRACE_TOKEN` wins) |
| `GRACE_TOKEN_FILE`, `GRACE_CONFIG_DIR` | where the token is read from (default `~/.config/grace/token`, mode 600) |
| `GRACE_ACCEPT_SCOPE=1` | the same as `--accept-scope` |
| `GRACE_ALLOWED_SIGNERS` | keys a release must be signed by (default `keys/release.allowed_signers`) |
| `GRACE_LAUNCH_HOME` | where `grace launch` keeps releases (default `~/.local/share/grace/launch`) |
| `GRACE_ORG` | GitHub owner of the domain repositories for `grace update` (default `BuckysoapXYZ`) |
| `GRACE_START_TIMEOUT` | seconds `launch`/`update` wait for a domain to serve (default 600) |
| `GRACE_BUSY_WAIT` | seconds `grace build` waits while the build service is busy (default 1800) |
| `GRACE_DOMAINS` | folders that hold the domains, colon-separated |
| `TARGET_ARCH` | `amd64` or `arm64` when `--arch` is not given |
| `GRACE_AI`, `GRACE_AI_*`, `OLLAMA_*`, provider keys | the model for `grace prompt` (docs/prompt.md) |

## The hosted build

grace never compiles anything. Send your contract to the build service at `buckysoap.xyz` and you get back a
signed app: `grace check` and `grace build` do that for you, and `grace launch` verifies the signature before it
starts anything. Tokens are given by request: ask at https://buckysoap.xyz/feedback. Store yours in
`~/.config/grace/token` with mode 600 (grace ignores a file with wider permissions) or in `GRACE_TOKEN`:

```sh
install -d -m 700 ~/.config/grace
( umask 077; printf '%s\n' 'hubc_...' > ~/.config/grace/token )
grace build --out release dvdrental
grace launch release
```

In GitHub, store the token as the Actions secret `BUCKYSOAP_TOKEN`. A domain's CI is
[templates/domain-ci.yml](templates/domain-ci.yml); it calls this repository's reusable `build.yml@v1`. Pull
requests get an image and a `grace launch` comment, `main` and `v*` tags publish signed releases, and pull requests
from forks run only the offline check and an anonymous lint. Details: [docs/release.md](docs/release.md).

## License

grace is Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE), [TRADEMARKS.md](TRADEMARKS.md)). Report security
issues as described in [SECURITY.md](SECURITY.md); see [CONTRIBUTING.md](CONTRIBUTING.md) to help.
