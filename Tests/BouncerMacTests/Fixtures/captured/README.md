# Captured server replies

Raw HTTP replies (status line, headers and body, exactly as received over the Unix socket) from a real
`bouncer serve`, used by the contract tests in `ServerContractTests.swift`. Do not edit them by hand:
re-capture them when the server's reply shapes change.

- `healthy_*.http`, `needsauth_*.http`: bouncer commit `a7b16f7` (v0.1.2), captured 2026-12-20 with
  a capture script kept with the review evidence (isolated server on a random port, socket in a scratch folder, `--no-config`, file token
  store). `healthy`: one OAuth provider `demo2` with a stored, refreshable credential. `needsauth`: the same
  plus provider `demo` with no credential. Grants: `ro-with-live-rule` (readonly + one live rule),
  `ro-catchall-live` (readonly + `*`=live), `plain-shadow`.
- `v011_health.http`: bouncer tag `v0.1.1`, `/health` in the old list shape, for the compatibility test.

The login code in `*_login_code.http` was replaced by an obviously fake value of the same length; tokens in
the grant URLs are masked by the server itself.
