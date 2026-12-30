# Contributing

Thanks for helping. grace is a small bash command line plus a few Python helpers; the domains (`dvdrental`,
`grow`, `dine`) live in their own repositories and only reference grace.

## Ground rules

- By contributing you agree that your contribution is licensed under the Apache License 2.0 (see `LICENSE`);
  there is no CLA. Please sign off your commits (`git commit -s`, the Developer Certificate of Origin).
- Be kind; disagreements are about code, not people.
- Security problems go to [SECURITY.md](SECURITY.md), not to issues.

## Working on grace

```sh
git clone https://github.com/BuckysoapXYZ/grace && cd grace
bash -n grace
for t in tests/prompt.sh tests/lint.sh tests/launch.sh tests/try.sh; do bash "$t"; done
shellcheck --severity=warning grace try.sh
mandoc -Tlint man/man1/grace.1
```

These tests need neither Docker nor a token: they use a stub build service on `127.0.0.1`, a stub `docker`, and a
throwaway signing key. CI (`.github/workflows/ci.yml`) runs the same commands plus actionlint and Trivy.

Style: follow the surrounding code. `set -euo pipefail`, two-space indent, `_private` helper names, one-line
comments that say why, messages that start with `grace:` and say what to do next. Every new command gets a line in
`usage()`, a section in `man/man1/grace.1`, a paragraph in `README.md`, and a test in `tests/`.

## Working on a domain

1. Fork the domain repository (for example `BuckysoapXYZ/dvdrental`).
2. Ask for a build token at https://buckysoap.xyz/feedback and store it in your fork as the Actions secret
   `BUCKYSOAP_TOKEN` (**Settings → Secrets and variables → Actions**).
3. Open a pull request *inside your fork* first: the build workflow builds it and comments
   `grace launch ghcr.io/<you>/<domain>:pr-<n>`; run that locally to try your change.
4. Then open the pull request against the upstream repository. Pull requests from forks run the offline check
   and an anonymous lint only; no secret is exposed to them. A maintainer's merge builds and publishes it.

Contracts, `ui/` templates and `data/` are the whole domain: a domain ships no Go of its own (`grace check`
refuses it).

## Releases

Maintainers tag `v1.x.y`; CI publishes the release and moves the `v1` tag that domains pin
(`build.yml@v1`). Breaking changes to the workflow inputs or the release layout mean `v2`.
