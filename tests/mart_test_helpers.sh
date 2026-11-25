#!/usr/bin/env bash
# Shared assertions. Command failures must never turn into successful value comparisons.
check() {
  if [[ "$3" == "$4" ]]; then PASS=$((PASS+1)); local r=PASS; else FAIL=$((FAIL+1)); local r=FAIL; fi
  printf '%-5s %-9s %s\n      expected: %s\n      observed: %s\n' "$r" "$1" "$2" "$3" "$4"
}

must() {
  "$@" || { local status=$?; printf 'FATAL: %s failed (exit %s)\n' "$1" "$status" >&2; exit "$status"; }
}

check_exit() {
  local id=$1 description=$2 expected=$3 status=0; shift 3
  "$@" || status=$?
  check "$id" "$description" "$expected" "$status"
}

check_value() {
  local id=$1 description=$2 expected=$3 observed status; shift 3
  if observed=$("$@"); then
    check "$id" "$description" "$expected" "$observed"
  else
    status=$?
    check "$id" "$description" "successful command (value: $expected)" "command failed (exit $status): $observed"
  fi
}

check_queries() {
  local expected
  if expected=$(val "$3"); then check_value "$1" "$2" "$expected" val "$4"
  else check "$1" "$2" 'successful expected-value query' 'expected-value query failed'; fi
}

apply_sql() {
  local f output
  for f in sql/postgres-init/*.sql; do
    if output=$(psql_ -q -f "/docker-entrypoint-initdb.d/$(basename "$f")" 2>&1); then :
    else printf '%s\n' "$output" >&2; return 1; fi
  done
}

access_result() {
  local output
  if output=$(psql_ -Atq -c "SET ROLE $1; SELECT count(*) FROM $2" 2>&1); then
    printf 'allowed\n'
  else
    # Table/view denials are valid denials too. Other failures remain explicit errors.
    if [[ "$output" == *'permission denied for '* ]]; then
      printf '%s\n' "$output" | tr -d '\r' | sed -n 's/.*\(permission denied for .*\)/\1/p'
    else
      printf 'ERROR: %s\n' "$output"
      return 1
    fi
  fi
}
