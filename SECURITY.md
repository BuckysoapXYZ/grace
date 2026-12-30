# Security

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's private vulnerability reporting on `BuckysoapXYZ/grace`
(**Security → Report a vulnerability**), or email `security@buckysoap.xyz`. We answer within 3 working days and
agree on a disclosure date with you; credit is given unless you prefer otherwise.

In scope: the `grace` command line, `try.sh`, the `setup-grace` action and the `build` workflow in this
repository, the signature and manifest checks that `grace launch` and `grace update` perform, and the hosted build
service at `buckysoap.xyz` (contract handling, tokens). Please do not test against other people's tokens or demo
data, and do not run load tests against the hosted build service.

## The release signing key

Releases are signed; grace verifies the signature offline, before it starts anything, against the public keys in
[`keys/release.allowed_signers`](keys/release.allowed_signers):

| | |
|---|---|
| Type | ED25519 |
| Fingerprint | `SHA256:2OlcY6IfPFYv3dRNywV/Qql7aY080zFna/VXOIliRH0` |

Check it yourself:

```sh
ssh-keygen -lf <(awk '!/^#/ {print $3, $4}' keys/release.allowed_signers)
```

The private key is not in GitHub, in any repository, or on the public site. A key rotation is announced in a
release of this repository: the new key is added to `keys/release.allowed_signers` first and the old one removed
once releases are signed with the new key.

## Two signatures, two questions

- The **release signature** (`<domain>.tar.gz.sig`) proves *what* was built. `grace launch` and `grace update`
  refuse a bundle whose signature, `BUNDLE.json` file hashes or contract hash do not verify.
- The **GitHub attestations** (build provenance and SBOM) prove *which workflow* published a release.
  `grace update` checks them with `gh attestation verify` when `gh` is installed (`--require-attestation` makes
  that mandatory). See [docs/release.md](docs/release.md).

## Tokens

Build tokens (`hubc_…`) are bearer secrets. Keep them in a GitHub Actions secret named `BUCKYSOAP_TOKEN` or in
`~/.config/grace/token` with mode 600; the service stores only their sha256. grace sends a token in a header read
from a pipe, never on a command line or in a URL. If a token leaks, tell us at https://buckysoap.xyz/feedback or
`security@buckysoap.xyz` and we replace it.
