# Dependency Update Guidelines - Band Huddle

How to update dependencies without breaking production. Two separate classes of
dependency exist and they must never be updated in the same change:

| Class | Files | Failure mode |
|---|---|---|
| Container images | `docker-compose.yml`, `Dockerfile` | Service won't boot, data directory incompatible, 502 from nginx |
| Ruby gems | `Gemfile`, `Gemfile.lock` | App boots but middleware/session/auth break at runtime |

## Pinning Policy

All image references are pinned to an exact patch tag. Floating tags
(`postgres:17`, `nginx:alpine`, `ruby:4.0-slim`) were removed because they made
deployments non-reproducible and let a `pull` silently change runtime versions.

| Reference | Pinned form |
|---|---|
| `docker-compose.yml` postgres | `postgres:17.12-trixie` |
| `docker-compose.yml` valkey | `valkey/valkey:8.0.13-alpine` |
| `docker-compose.yml` nginx | `nginx:1.31.10-alpine` |
| `Dockerfile` base | `ruby:4.0.10-slim-trixie` |

When bumping, keep the distro suffix. Changing `trixie` → `bookworm` swaps the
underlying OS and `apt` package versions, which is a separate change.

## Pull Semantics (important)

Docker Compose does **not** refresh an image just because a tag points at a
newer digest. The default pull policy is `missing`: if the tag exists locally,
it is reused forever.

- `docker compose up -d` → never updates an existing image
- `docker compose pull <service>` → fetches the digest the tag currently points to
- `docker build --pull .` → reuses cached base layers unless `--pull` is passed

`scripts/update_band_huddle.sh` does the right sequence: `docker compose pull
postgres valkey nginx`, then `docker build --pull -t band-huddle .`.

## Verification Gates

Every dependency change must pass all of these before deploy:

1. `bundle exec rspec` — full suite
2. `bundle exec rake db:migrate` against a **restored production dump**, not a
   fresh schema (migrations must apply to real data)
3. Boot the stack and confirm `curl -fsS localhost/health`
4. Auth smoke test: log in, switch bands, confirm data stays band-scoped
   (`filter_by_current_band`) — this is the invariant most likely to break on a
   Rack / Sinatra / ActiveRecord bump
5. `docker compose exec nginx nginx -t` for any nginx change
6. Record the versions actually running: `docker compose images`

## Container Images

Update in increasing blast radius: **nginx → valkey → postgres**.

```bash
docker compose pull nginx && docker compose up -d nginx
docker compose exec nginx nginx -t
curl -fsS localhost/health
```

### PostgreSQL

Minor bumps (17.11 → 17.12) are safe and in-place.

**Major bumps (17 → 18) require dump/restore.** The data directory format
changes; the new binary will refuse to start, and rolling the image back after
pgdata has been touched by a newer major can leave the cluster unstartable.

```bash
pg_dump -Fc "$DATABASE_URL" > pre-upgrade.dump

# point the service at a NEW empty volume with the new major tag, then:
pg_restore -d <new-db> pre-upgrade.dump
bundle exec rake db:migrate
```

Never use `docker compose down -v` as an upgrade step against live data.

### Valkey

Safe within a major; AOF format is stable across 8.0.x. Verify after upgrade:

```bash
docker compose exec valkey valkey-cli info server | grep valkey_version
docker compose exec valkey valkey-cli dbsize
```

## Ruby Gems

`Gemfile` intentionally carries few version constraints, so an unqualified
`bundle update` is unbounded and can jump Sinatra 3→4 or Rack 2→3.

```bash
bundle outdated
bundle update --patch          # safest sweep, do this first
bundle exec rspec
```

Then conservative, per-gem updates:

```bash
bundle update --conservative pg puma redis jwt icalendar
bundle exec rspec
```

Treat `sinatra`, `rack`, `rackup`, and `omniauth*` as major-version work: they
change request/response and session-store semantics (see the `VALKEY_ENABLED`
selection in `app.rb` and `redis-rack`).

Commit `Gemfile.lock` with every change — it is the rollback artifact.

## Automation

`.github/dependabot.yml` proposes grouped patch/minor PRs weekly for both
`bundler` and `docker`. Major bumps for postgres, valkey, ruby, nginx, sinatra,
rack, rackup, and the omniauth gems are excluded and must be done by hand using
the runbook above.

There is no CI pipeline yet, so a green Dependabot PR is **not** verification —
run the gates in this document locally before merging.
