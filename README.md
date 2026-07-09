# pgbouncer-fleet-checker

Loops over a fleet of PgBouncer instances, hits each admin console
(`SHOW POOLS`, `SHOW DATABASES`, `SHOW STATS`), and flags pools that are near
saturation. Prints a table and exits non-zero if anything needs attention -
wire it into cron/CI or your own 1:1:1 fleet monitoring.

## Quick start

```bash
cp .env.example .env
# edit .env with real admin/stats credentials
# edit inventory.csv with your instances

source .env
./check-fleet.sh
```

## Sample output

```
== [us-east-1] pgb-us-east-1a (pgbouncer-us-east-1a.internal:6432) ==
  OK   db=analytics             cl_active=12   cl_waiting=0    sv_conns=8   /20   (40%) maxwait=0s
  WARN db=billing               cl_active=40   cl_waiting=2    sv_conns=17  /20   (85%) maxwait=0s (cl_waiting=2 pool=85%)

== [eu-west-1] pgb-eu-west-1a (pgbouncer-eu-west-1a.internal:6432) ==
  CRIT db=billing               cl_active=61   cl_waiting=9    sv_conns=20  /20   (100%) maxwait=7s (cl_waiting=9 maxwait=7s pool=100%)

== Summary ==
  instances checked: 3  |  pools checked: 5
  OK / WARN: 1 / CRIT: 1 / UNREACHABLE: 0
```

## Requirements

- bash 4+
- `psql` (a PostgreSQL client) on `PATH`

## Setup

1. List your instances in `inventory.csv` (region, name, host, port, admin db,
   and the *names* of the env vars holding credentials - not the credentials
   themselves).
2. Copy `.env.example` to `.env`, fill in real admin/stats-user credentials,
   and `source .env`. The PgBouncer user needs to be listed in
   `admin_users` or `stats_users` in `pgbouncer.ini`.
3. Run it:

   ```bash
   source .env
   ./check-fleet.sh
   ```

## What "saturation" means here

For each pool (one row per database/user pair returned by `SHOW POOLS`):

- **server-connection usage** = `(sv_active + sv_idle + sv_used + sv_tested + sv_login) / pool_size`
  (`pool_size` comes from `SHOW DATABASES`)
- **cl_waiting** = clients currently queued waiting for a free server connection
- **maxwait** = how long (seconds) the longest-waiting client has been queued
- **avg_wait_time** (from `SHOW STATS`) = recent average client wait time, as
  an early-warning signal even when nothing is queued right now

Defaults:

| Signal                  | WARN  | CRIT |
|--------------------------|-------|------|
| server-conn usage %      | 80%   | 90%  |
| cl_waiting                | 1     | 5    |
| maxwait                    | -     | 5s   |
| avg_wait_time              | 200ms | -    |

All of these are flags on `check-fleet.sh` - run `./check-fleet.sh --help`
for the full list (`--warn-pct`, `--crit-pct`, `--warn-wait`, `--crit-wait`,
`--crit-maxwait`, `--warn-avgwait-ms`, `--connect-timeout`).

## Output & exit codes

Prints one block per instance with a colored status line per pool
(`OK`/`WARN`/`CRIT`), plus a fleet-wide summary. Use `-q`/`--quiet` to only
print instances/pools that aren't `OK`, and `--no-color` for log-friendly
output.

- `0` - every pool OK
- `1` - at least one pool WARN, nothing CRIT, everything reachable
- `2` - at least one pool CRIT and/or an instance was unreachable

An instance is marked `UNREACHABLE` (and counts toward exit code `2`) if its
credential env vars aren't set or the connection/query fails.

## Troubleshooting

An instance shows `UNREACHABLE` for one of these reasons:

- **Credential env var not set** - the `user_env`/`pass_env` names in
  `inventory.csv` don't match any exported variable (did you `source .env`
  in *this* shell?).
- **Auth rejected** - the user isn't in `admin_users` or `stats_users` in
  that instance's `pgbouncer.ini`.
- **Connection/query failed** - network/firewall/SSL issue, wrong
  `host`/`port`, or the instance timed out (`--connect-timeout`).

Run without `-q`/`--quiet` to see the raw `psql` error printed alongside the
instance.

## Notes

- `SHOW POOLS`/`SHOW DATABASES`/`SHOW STATS` column order varies slightly
  across PgBouncer versions - the script reads the header row each time and
  looks columns up by name, so it isn't tied to a specific version's column
  layout.
- Credentials are only ever pulled from environment variables named in
  `inventory.csv`; nothing sensitive is read from or written to that file.
