# AGENTS.md

Notes for coding agents working in this repository. [README.md](README.md) covers what it
does and how to use it.

## Versioning

SemVer with BitlBee's version as build metadata: `vX.Y.Z+up<BITLBEE_VERSION>`, e.g.
`v5.2.0+up3.6`, published as image `X.Y.Z`, `X.Y` and `latest`, per the
[versioning standard](https://github.com/mbologna/.github/blob/main/VERSIONING.md).

- Never create, move or delete tags, and never edit a version to cut a release:
  auto-release tags from the commit types (`feat` minor; `fix`, `perf`, `revert` patch;
  `!` or a `BREAKING CHANGE:` footer major) and adds the metadata from
  `ARG BITLBEE_VERSION` in the `Dockerfile`.
- Component versions belong in the image labels, not in the tag.
- Renovate doesn't track BitlBee, so `ARG BITLBEE_VERSION` is bumped by hand. Commit an
  upstream patch as `chore(deps):`, a minor as `feat(deps):` and a major (or anything that
  breaks users) as `feat(deps)!:`, so the release bumps by the upstream's impact.

## Services and isolation

Each service runs as its own user and owns one 0700 directory in `/var/lib/bitlbee`;
s6-overlay is PID 1 as root with only `SETUID`, `SETGID`, `KILL`, `CHOWN` and
`DAC_READ_SEARCH`, and the root filesystem is read-only in compose, k8s and the
locked-down test run. Keep it that way when adding or changing a service:

- **User**: append it to the `for name in ...` list in the `Dockerfile` (appending keeps
  the other uids stable).
- **Directory**: `own USER DIR` in `entrypoint.sh`. Root has no `DAC_OVERRIDE`: write
  inside a service's directory as its user (`write_as`, `run-as`). Root writes only the
  volume root and `appservices/`.
- **Run script**: `exec run-as USER ...` in `s6-overlay/s6-rc.d/<service>/run`, plus
  `type`, `dependencies.d/` and an entry in `user/contents.d/`.
- **Writes**: only to its directory, `/run` and `/tmp`; anything else fails on the
  read-only root.
- **Tests**: add the process and its user to the user check in
  `scripts/integration-test.sh` (`ps` cuts names to 15 characters).

A mautrix bridge also needs a version `ARG` with its `# renovate:` comment, a
`fetch-mautrix` line in the `downloads` stage and a label in the `Dockerfile`; its user,
directory and binary share one name (`mautrix-<network>`), passed to
`setup_bridge NETWORK PORT BINARY` in `entrypoint.sh` and to `run-bridge` in its run
script; and its network goes in the integration test's `BRIDGES`.

## Compatibility

infra's oscar runs this image in production and upgrades unattended (Renovate, then
its nightly pull), so every release starts on the previous release's volume and keeps
its state. A change of layout, path, name or owner ships with its migration in
`entrypoint.sh`, as `migrate_5x` does for 5.x: run as root before the services, once
(idempotent), keeping accounts, databases and bridge logins, and printing a line that
starts with `[migrate] ` before it changes anything: infra's rollout guards revert a
failed upgrade only when that line is absent. The integration test's
upgrade section proves it: the previous release writes a volume, this image starts on
it. Only what a migration can't carry over (an action the user must take) goes in the
commit's `BREAKING CHANGE:` footer, which feeds the release notes; no upgrade notes in
the README.
