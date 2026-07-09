#!/usr/bin/env bash
#
# PgBouncer Fleet Health Checker
#
# Loops over a fleet of PgBouncer instances (from an inventory file), connects
# to each admin console, runs SHOW POOLS / SHOW DATABASES / SHOW STATS, and
# flags pools that are near saturation (clients queued waiting for a server
# connection, server-connection usage close to configured pool_size, or high
# average client wait time).
#
# Requires: bash 4+, psql (libpq client), awk.

set -uo pipefail

# ---------------------------------------------------------------------------
# Defaults (override via flags, see usage())
# ---------------------------------------------------------------------------
INVENTORY_FILE="$(dirname "$0")/inventory.csv"
WARN_PCT=80          # server-conn usage %% of pool_size -> WARN
CRIT_PCT=90          # server-conn usage %% of pool_size -> CRIT
WARN_WAIT=1          # cl_waiting clients -> WARN
CRIT_WAIT=5          # cl_waiting clients -> CRIT
CRIT_MAXWAIT_S=5     # longest-waiting client, seconds -> CRIT
WARN_AVGWAIT_MS=200  # avg client wait time (SHOW STATS), ms -> WARN
CONNECT_TIMEOUT=5    # seconds
NO_COLOR=0
QUIET=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  -f, --inventory FILE     Inventory CSV to read (default: $INVENTORY_FILE)
      --warn-pct N         Server-conn usage %% of pool_size that triggers WARN (default: $WARN_PCT)
      --crit-pct N         Server-conn usage %% of pool_size that triggers CRIT (default: $CRIT_PCT)
      --warn-wait N        cl_waiting count that triggers WARN (default: $WARN_WAIT)
      --crit-wait N        cl_waiting count that triggers CRIT (default: $CRIT_WAIT)
      --crit-maxwait N     maxwait seconds that triggers CRIT (default: $CRIT_MAXWAIT_S)
      --warn-avgwait-ms N  avg client wait (ms, from SHOW STATS) that triggers WARN (default: $WARN_AVGWAIT_MS)
      --connect-timeout N  psql connect timeout in seconds (default: $CONNECT_TIMEOUT)
  -q, --quiet               Only print pools/instances that are WARN/CRIT/UNREACHABLE
      --no-color             Disable ANSI colors
  -h, --help                 Show this help

Exit codes:
  0  all pools OK
  1  at least one pool WARN (none CRIT, no unreachable instances)
  2  at least one pool CRIT and/or an instance was unreachable
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--inventory) INVENTORY_FILE="$2"; shift 2 ;;
    --warn-pct) WARN_PCT="$2"; shift 2 ;;
    --crit-pct) CRIT_PCT="$2"; shift 2 ;;
    --warn-wait) WARN_WAIT="$2"; shift 2 ;;
    --crit-wait) CRIT_WAIT="$2"; shift 2 ;;
    --crit-maxwait) CRIT_MAXWAIT_S="$2"; shift 2 ;;
    --warn-avgwait-ms) WARN_AVGWAIT_MS="$2"; shift 2 ;;
    --connect-timeout) CONNECT_TIMEOUT="$2"; shift 2 ;;
    -q|--quiet) QUIET=1; shift ;;
    --no-color) NO_COLOR=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
done

if ! command -v psql >/dev/null 2>&1; then
  echo "error: psql not found on PATH (install a PostgreSQL client)" >&2
  exit 69
fi

if [[ ! -f "$INVENTORY_FILE" ]]; then
  echo "error: inventory file not found: $INVENTORY_FILE" >&2
  exit 66
fi

if [[ -t 1 && $NO_COLOR -eq 0 ]]; then
  C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_GRN=$'\e[32m'; C_DIM=$'\e[2m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
  C_RED=""; C_YEL=""; C_GRN=""; C_DIM=""; C_BOLD=""; C_RESET=""
fi

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# header_index HEADER_LINE COLUMN_NAME -> prints column index, or -1 if absent
header_index() {
  local header="$1" name="$2" i=0
  local IFS='|'
  local -a cols=($header)
  for i in "${!cols[@]}"; do
    if [[ "${cols[$i]}" == "$name" ]]; then
      printf '%s' "$i"
      return 0
    fi
  done
  printf '%s' -1
}

# field ARRAY_NAME INDEX -> prints value, or 0 if index is -1 / out of range
field() {
  local -n arr="$1"
  local idx="$2"
  if [[ "$idx" -lt 0 || -z "${arr[$idx]:-}" ]]; then
    printf '%s' 0
  else
    printf '%s' "${arr[$idx]}"
  fi
}

# run_pgb_query CONNINFO SQL -> prints psql -A -F'|' output (header + rows), combined stderr
run_pgb_query() {
  local conninfo="$1" sql="$2"
  psql -X -q -A -F'|' -P footer=off "$conninfo" -c "$sql" 2>&1
}

overall_warn=0
overall_crit=0
overall_unreachable=0
instances_checked=0
pools_checked=0

while IFS=, read -r raw_region raw_name raw_host raw_port raw_admindb raw_userenv raw_passenv raw_sslmode; do
  # skip blank lines and comments
  [[ -z "${raw_region// }" ]] && continue
  [[ "${raw_region:0:1}" == "#" ]] && continue
  # skip header row
  [[ "$(trim "$raw_region")" == "region" ]] && continue

  region="$(trim "$raw_region")"
  name="$(trim "$raw_name")"
  host="$(trim "$raw_host")"
  port="$(trim "$raw_port")"
  admin_db="$(trim "${raw_admindb:-pgbouncer}")"
  user_env="$(trim "$raw_userenv")"
  pass_env="$(trim "$raw_passenv")"
  sslmode="$(trim "${raw_sslmode:-prefer}")"
  [[ -z "$sslmode" ]] && sslmode="prefer"
  [[ -z "$admin_db" ]] && admin_db="pgbouncer"

  pgb_user="${!user_env:-}"
  pgb_pass="${!pass_env:-}"

  instances_checked=$((instances_checked + 1))
  echo
  echo "${C_BOLD}== [$region] $name ($host:$port) ==${C_RESET}"

  if [[ -z "$user_env" || -z "$pgb_user" ]]; then
    echo "  ${C_RED}UNREACHABLE${C_RESET} - credential env var '$user_env' is not set"
    overall_unreachable=$((overall_unreachable + 1))
    continue
  fi

  conninfo="host=${host} port=${port} dbname=${admin_db} user=${pgb_user} sslmode=${sslmode} connect_timeout=${CONNECT_TIMEOUT} application_name=pgbouncer-fleet-checker"

  export PGPASSWORD="$pgb_pass"

  pools_out="$(run_pgb_query "$conninfo" "SHOW POOLS;")"
  pools_rc=$?
  dbs_out="$(run_pgb_query "$conninfo" "SHOW DATABASES;")"
  dbs_rc=$?
  stats_out="$(run_pgb_query "$conninfo" "SHOW STATS;")"
  stats_rc=$?

  unset PGPASSWORD

  if [[ $pools_rc -ne 0 || $dbs_rc -ne 0 ]]; then
    echo "  ${C_RED}UNREACHABLE${C_RESET} - $(echo "$pools_out" | head -n1)"
    overall_unreachable=$((overall_unreachable + 1))
    continue
  fi

  # --- SHOW DATABASES: build database -> pool_size map ---
  mapfile -t db_lines <<< "$dbs_out"
  db_header="${db_lines[0]:-}"
  idx_db_name=$(header_index "$db_header" "name")
  idx_db_poolsize=$(header_index "$db_header" "pool_size")

  declare -A poolsize_map=()
  for ((i = 1; i < ${#db_lines[@]}; i++)); do
    line="${db_lines[$i]}"
    [[ -z "$line" ]] && continue
    IFS='|' read -ra f <<< "$line"
    dbname="$(field f "$idx_db_name")"
    psize="$(field f "$idx_db_poolsize")"
    [[ "$dbname" != 0 ]] && poolsize_map["$dbname"]="$psize"
  done

  # --- SHOW STATS: build database -> avg_wait_time(us) map ---
  mapfile -t stat_lines <<< "$stats_out"
  stat_header="${stat_lines[0]:-}"
  idx_st_db=$(header_index "$stat_header" "database")
  idx_st_avgwait=$(header_index "$stat_header" "avg_wait_time")

  declare -A avgwait_map=()
  for ((i = 1; i < ${#stat_lines[@]}; i++)); do
    line="${stat_lines[$i]}"
    [[ -z "$line" ]] && continue
    IFS='|' read -ra f <<< "$line"
    dbname="$(field f "$idx_st_db")"
    avgwait="$(field f "$idx_st_avgwait")"
    [[ "$dbname" != 0 ]] && avgwait_map["$dbname"]="$avgwait"
  done

  # --- SHOW POOLS: evaluate each pool ---
  mapfile -t pool_lines <<< "$pools_out"
  pool_header="${pool_lines[0]:-}"
  idx_database=$(header_index "$pool_header" "database")
  idx_cl_active=$(header_index "$pool_header" "cl_active")
  idx_cl_waiting=$(header_index "$pool_header" "cl_waiting")
  idx_sv_active=$(header_index "$pool_header" "sv_active")
  idx_sv_idle=$(header_index "$pool_header" "sv_idle")
  idx_sv_used=$(header_index "$pool_header" "sv_used")
  idx_sv_tested=$(header_index "$pool_header" "sv_tested")
  idx_sv_login=$(header_index "$pool_header" "sv_login")
  idx_maxwait=$(header_index "$pool_header" "maxwait")

  any_row=0
  for ((i = 1; i < ${#pool_lines[@]}; i++)); do
    line="${pool_lines[$i]}"
    [[ -z "$line" ]] && continue
    any_row=1
    IFS='|' read -ra f <<< "$line"

    db="$(field f "$idx_database")"
    cl_active="$(field f "$idx_cl_active")"
    cl_waiting="$(field f "$idx_cl_waiting")"
    sv_active="$(field f "$idx_sv_active")"
    sv_idle="$(field f "$idx_sv_idle")"
    sv_used="$(field f "$idx_sv_used")"
    sv_tested="$(field f "$idx_sv_tested")"
    sv_login="$(field f "$idx_sv_login")"
    maxwait="$(field f "$idx_maxwait")"

    server_conns=$((sv_active + sv_idle + sv_used + sv_tested + sv_login))
    poolsize="${poolsize_map[$db]:-0}"
    avgwait_us="${avgwait_map[$db]:-0}"
    avgwait_ms=$((avgwait_us / 1000))

    pct=-1
    [[ "$poolsize" -gt 0 ]] && pct=$((server_conns * 100 / poolsize))

    pools_checked=$((pools_checked + 1))
    status="OK"
    reasons=()

    if [[ "$cl_waiting" -ge "$CRIT_WAIT" ]]; then status="CRIT"; reasons+=("cl_waiting=$cl_waiting"); fi
    if [[ "$maxwait" -ge "$CRIT_MAXWAIT_S" ]]; then status="CRIT"; reasons+=("maxwait=${maxwait}s"); fi
    if [[ "$pct" -ge "$CRIT_PCT" ]]; then status="CRIT"; reasons+=("pool=${pct}%"); fi

    if [[ "$status" != "CRIT" ]]; then
      if [[ "$cl_waiting" -ge "$WARN_WAIT" ]]; then status="WARN"; reasons+=("cl_waiting=$cl_waiting"); fi
      if [[ "$pct" -ge "$WARN_PCT" ]]; then status="WARN"; reasons+=("pool=${pct}%"); fi
      if [[ "$avgwait_ms" -ge "$WARN_AVGWAIT_MS" ]]; then status="WARN"; reasons+=("avg_wait=${avgwait_ms}ms"); fi
    fi

    case "$status" in
      CRIT) color="$C_RED"; overall_crit=$((overall_crit + 1)) ;;
      WARN) color="$C_YEL"; overall_warn=$((overall_warn + 1)) ;;
      *)    color="$C_GRN" ;;
    esac

    [[ "$QUIET" -eq 1 && "$status" == "OK" ]] && continue

    pct_display="n/a"
    [[ "$pct" -ge 0 ]] && pct_display="${pct}%"

    reason_str=""
    [[ ${#reasons[@]} -gt 0 ]] && reason_str=" ${C_DIM}(${reasons[*]})${C_RESET}"

    printf "  %s%-4s%s db=%-20s cl_active=%-4s cl_waiting=%-4s sv_conns=%-4s/%-4s (%s) maxwait=%ss%s\n" \
      "$color" "$status" "$C_RESET" "$db" "$cl_active" "$cl_waiting" "$server_conns" "$poolsize" "$pct_display" "$maxwait" "$reason_str"
  done

  if [[ "$any_row" -eq 0 && "$QUIET" -eq 0 ]]; then
    echo "  ${C_DIM}(no pools reported)${C_RESET}"
  fi

  unset poolsize_map avgwait_map
done < "$INVENTORY_FILE"

echo
echo "${C_BOLD}== Summary ==${C_RESET}"
echo "  instances checked: $instances_checked  |  pools checked: $pools_checked"
echo "  ${C_GRN}OK${C_RESET} / ${C_YEL}WARN: $overall_warn${C_RESET} / ${C_RED}CRIT: $overall_crit${C_RESET} / ${C_RED}UNREACHABLE: $overall_unreachable${C_RESET}"

if [[ $overall_crit -gt 0 || $overall_unreachable -gt 0 ]]; then
  exit 2
elif [[ $overall_warn -gt 0 ]]; then
  exit 1
else
  exit 0
fi
