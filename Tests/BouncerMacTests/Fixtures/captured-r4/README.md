# Captured server replies — merged server

Raw HTTP replies (status line, headers and body) from a real `bouncer serve` at bouncer commit `8afac9c`
(branch `r5-int`: the round-5 fixes merged on top of `a7b16f7`), captured 2026-12-20 the same way as
`../captured/` (isolated server on a random port, socket in a scratch folder, `--no-config`, file token store).

Same scenarios and file names as `../captured/` (`healthy_*`, `needsauth_*`), plus replies the app can meet
that the first set lacks:

- `needsauth_patch_invisible_400.http`: PATCH refused because a policy rule contains U+200B.
- `needsauth_patch_bad_mode_400.http`: PATCH with an unknown mode.
- `needsauth_patch_missing_404.http`: PATCH of a grant that does not exist.
- `needsauth_patch_locked_500.http`: PATCH of a persistent grant while a second process held the grants
  file lock (`grants.json.lock`); the server gives up after 2 s and answers JSON 500.
- `summary_overview.http`, `summary_health.http`: overview after a flood of denied calls was rate-limited
  and written to the audit log as one `"decision":"summary"` entry (server restarted on the same audit
  folder, so the summary is in the overview's `audit` tail).

Differences from `a7b16f7`: every reply carries `X-Content-Type-Options: nosniff`; `audit_stats` gains
`healthy`, `max_day_bytes`, `summarized_entries`, `dropped_entries`; audit entries may be summaries. No
field the app reads changed.

The login code in `*_login_code.http` was replaced by an obviously fake value of the same length; the 500
reply names the scratch grants file path of the capture run.
