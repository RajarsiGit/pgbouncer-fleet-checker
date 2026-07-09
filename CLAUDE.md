# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A single bash script, `check-fleet.sh`, that loops over a fleet of PgBouncer
instances (defined in `inventory.csv`), connects to each one's admin console
via `psql`, runs `SHOW POOLS` / `SHOW DATABASES` / `SHOW STATS`, and flags
pools that are near connection saturation. There is no build step, package
manager, or test suite - it's a standalone ops script meant to be run
directly or wired into cron/CI.

## Running it

```bash
cp .env.example .env      # fill in real admin/stats credentials, then:
source .env
./check-fleet.sh
```

Useful flags for manual testing: `--no-color` (log-friendly output),
`-q`/`--quiet` (only print non-OK pools/instances), `-f FILE` (alternate
inventory), and the threshold overrides listed in `./check-fleet.sh --help`
(`--warn-pct`, `--crit-pct`, `--warn-wait`, `--crit-wait`, `--crit-maxwait`,
`--warn-avgwait-ms`, `--connect-timeout`).

Exit codes are meaningful and are how this script is meant to be consumed by
callers: `0` all OK, `1` WARN present, `2` CRIT present or an instance was
unreachable.

There are no automated tests. When changing the script, verify manually by
running it against real or stubbed PgBouncer instances and checking both the
printed output and `$?`.

## Architecture

- **`inventory.csv`** - one row per PgBouncer instance: `region,name,host,port,admin_db,user_env,pass_env,sslmode`.
  Comments (`#`) and blank lines are skipped. `user_env`/`pass_env` are the
  *names* of environment variables holding credentials, never the
  credentials themselves - the script resolves them via bash indirect
  expansion (`${!user_env}`) at runtime.
- **`.env.example`** - template for the actual credential values referenced
  by `inventory.csv`'s `user_env`/`pass_env` columns. Copy to `.env`
  (gitignored) and `source` it before running.
- **`check-fleet.sh`** - the entire implementation, structured as:
  1. Arg parsing / defaults for the WARN/CRIT thresholds.
  2. `header_index` / `field` helpers that look up psql `-F'|'` output
     columns *by name* rather than position - this is what makes the script
     tolerant of column-order differences across PgBouncer versions.
  3. Per-instance loop reading `inventory.csv`: resolves credentials,
     connects via `psql` with `PGPASSWORD` exported for that call only,
     builds lookup maps from `SHOW DATABASES` (db -> `pool_size`) and
     `SHOW STATS` (db -> `avg_wait_time`), then evaluates each row of
     `SHOW POOLS` against those maps plus the WARN/CRIT thresholds.
  4. A running fleet-wide summary (`overall_warn`/`overall_crit`/
     `overall_unreachable`) that determines the final exit code.

### Saturation model

Each pool row is judged on four independent signals, any of which can push
status to WARN or CRIT (CRIT checks run first and short-circuit further
downgrade):

- server-connection usage % = `(sv_active+sv_idle+sv_used+sv_tested+sv_login) / pool_size` (from `SHOW DATABASES`)
- `cl_waiting` - clients currently queued
- `maxwait` - seconds the longest-waiting client has been queued (CRIT-only signal)
- `avg_wait_time` from `SHOW STATS` - recent average wait, an early-warning signal even with nothing queued right now (WARN-only signal)

An instance (not just a pool) is `UNREACHABLE` if its credential env vars
aren't set, or if the `SHOW POOLS`/`SHOW DATABASES` query fails - this counts
toward the CRIT exit code (`2`).

## Conventions

- Bash 4+ only; relies on associative arrays (`declare -A`) and `mapfile`.
- No dependency beyond `psql` (libpq client) and `awk`/core bash builtins.
- Never read credentials from `inventory.csv` directly - only from env vars
  named in it. Keep this separation when modifying credential handling.
