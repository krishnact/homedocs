#!/bin/sh
set -eu
cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: stack.sh <command>

Commands:
  start   Build and start the stack in the background
  stop    Stop the stack without removing containers
  help    Show this help

Run ./setup.sh once before start. start and stop load both env files:

  docker compose --env-file .env --env-file .env.production ...

start requires POSTGRES_PASSWORD and PAPERLESS_SECRET_KEY. A shell value
wins, then .env.production, then .env. Example placeholders are rejected.

start checks that BIND_ADDRESS:PAPERLESS_PORT is free. When the ai profile
is enabled, it also checks BIND_ADDRESS:AI_PORT. A port this stack already
publishes is accepted, so start can be run again.

start then runs ./init.sh, which waits for the services, creates the
Paperless admin account and API token, and connects Paperless-AI.
EOF
}

compose() {
  docker compose --env-file .env --env-file .env.production "$@"
}

require_env() {
  missing=0
  for file in .env .env.production; do
    if [ ! -f "$file" ]; then
      echo "stack.sh: missing $file. Run ./setup.sh first." >&2
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    exit 1
  fi
}

file_value() {
  key=$1
  awk -v key="$key" '
    BEGIN { value = "" }
    /^[[:space:]]*($|#)/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[[:space:]]*export[[:space:]]+/, "", line)
      eq = index(line, "=")
      if (eq == 0) next
      name = substr(line, 1, eq - 1)
      gsub(/[[:space:]]/, "", name)
      if (name != key) next
      value = substr(line, eq + 1)
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      if (value ~ /^".*"$/ || value ~ /^'\''.*'\''$/) {
        value = substr(value, 2, length(value) - 2)
      }
    }
    END { printf "%s", value }
  ' .env .env.production
}

effective_value() {
  key=$1
  case $key in
    *[!A-Z0-9_]*)
      echo "stack.sh: invalid variable name: $key" >&2
      exit 1
      ;;
  esac
  eval "present=\${$key+x}"
  if [ -n "$present" ]; then
    eval "value=\${$key}"
    printf '%s' "$value"
    return
  fi
  file_value "$key"
}

require_vars() {
  missing=0
  for key in POSTGRES_PASSWORD PAPERLESS_SECRET_KEY; do
    value=$(effective_value "$key")
    if [ -z "$value" ] || [ "$value" = CHANGE_ME ] || [ "$value" = REPLACE_WITH_RANDOM_PASSWORD ] || [ "$value" = REPLACE_WITH_RANDOM_SECRET ]; then
      echo "stack.sh: set $key to a generated secret in .env or .env.production" >&2
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    exit 1
  fi
}

profile_enabled() {
  want=$1
  list=$2
  oldifs=$IFS
  IFS=,
  set -f
  matched=0
  for item in $list; do
    item=$(printf '%s' "$item" | tr -d '[:space:]')
    if [ "$item" = "$want" ]; then
      matched=1
      break
    fi
  done
  IFS=$oldifs
  set +f
  [ "$matched" -eq 1 ]
}

require_port() {
  name=$1
  port=$2
  if ! awk -v port="$port" 'BEGIN { exit !(port ~ /^[0-9]+$/ && port+0 >= 1 && port+0 <= 65535) }'; then
    echo "stack.sh: $name must be a port from 1 to 65535" >&2
    exit 1
  fi
}

stack_publishes() {
  project=$1
  port=$2
  docker ps --filter "label=com.docker.compose.project=${project}" --format '{{.Ports}}' 2>/dev/null | grep ":${port}->" >/dev/null 2>&1
}

list_listeners() {
  port=$1
  if command -v ss >/dev/null 2>&1; then
    ss -H -ltn 2>/dev/null | awk -v port="$port" '
      {
        for (i = 1; i <= NF; i++) {
          if ($i ~ (":" port "$") || $i ~ ("\\]:" port "$")) {
            print $i
            next
          }
        }
      }
    '
    return 0
  fi
  if [ ! -r /proc/net/tcp ]; then
    return 1
  fi
  if [ -r /proc/net/tcp6 ]; then
    set -- /proc/net/tcp /proc/net/tcp6
  else
    set -- /proc/net/tcp
  fi
  awk -v port="$port" '
    function hex(s,    n, i, c) {
      n = 0
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c >= "0" && c <= "9") n = n * 16 + (c - 0)
        else if (c >= "a" && c <= "f") n = n * 16 + index("abcdef", c) + 9
        else if (c >= "A" && c <= "F") n = n * 16 + index("ABCDEF", c) + 9
      }
      return n
    }
    $2 ~ /^[0-9A-Fa-f]+:[0-9A-Fa-f]+$/ && ($4 == "0A" || $4 == "0a") {
      split($2, a, ":")
      if (hex(a[2]) != port + 0) next
      ip = a[1]
      if (ip == "00000000" || ip == "00000000000000000000000000000000") {
        print "0.0.0.0:" port
      } else if (length(ip) == 8) {
        print hex(substr(ip, 7, 2)) "." hex(substr(ip, 5, 2)) "." hex(substr(ip, 3, 2)) "." hex(substr(ip, 1, 2)) ":" port
      } else if (ip == "00000000000000000000000001000000") {
        print "[::1]:" port
      }
    }
  ' "$@"
}

endpoint_conflicts() {
  host=${1%:*}
  bind_addr=$2
  if [ "$bind_addr" = "0.0.0.0" ] || [ "$bind_addr" = "::" ] || [ "$bind_addr" = "[::]" ]; then
    return 0
  fi
  if [ "$host" = "*" ] || [ "$host" = "0.0.0.0" ] || [ "$host" = "[::]" ]; then
    return 0
  fi
  if [ "$host" = "$bind_addr" ] || [ "$host" = "[$bind_addr]" ]; then
    return 0
  fi
  return 1
}

ensure_port_free() {
  project=$1
  bind_addr=$2
  name=$3
  port=$4
  if stack_publishes "$project" "$port"; then
    return 0
  fi
  if ! endpoints=$(list_listeners "$port"); then
    echo "stack.sh: cannot check whether $name $bind_addr:$port is free (need ss or /proc/net/tcp)" >&2
    exit 1
  fi
  oldifs=$IFS
  IFS='
'
  set -f
  for endpoint in $endpoints; do
    [ -n "$endpoint" ] || continue
    if endpoint_conflicts "$endpoint" "$bind_addr"; then
      IFS=$oldifs
      set +f
      echo "stack.sh: $name $bind_addr:$port is already in use" >&2
      exit 1
    fi
  done
  IFS=$oldifs
  set +f
}

check_ports() {
  bind_addr=$(effective_value BIND_ADDRESS)
  [ -n "$bind_addr" ] || bind_addr=127.0.0.1
  if [ "$bind_addr" = "localhost" ]; then
    bind_addr=127.0.0.1
  fi
  paperless_port=$(effective_value PAPERLESS_PORT)
  [ -n "$paperless_port" ] || paperless_port=8000
  ai_port=$(effective_value AI_PORT)
  [ -n "$ai_port" ] || ai_port=3000
  project=$(effective_value STACK_NAME)
  [ -n "$project" ] || project=paperless
  project=$(printf '%s' "$project" | tr '[:upper:]' '[:lower:]')
  profiles=$(effective_value COMPOSE_PROFILES)

  require_port PAPERLESS_PORT "$paperless_port"
  ensure_port_free "$project" "$bind_addr" PAPERLESS_PORT "$paperless_port"
  if profile_enabled ai "$profiles"; then
    require_port AI_PORT "$ai_port"
    if [ "$paperless_port" = "$ai_port" ]; then
      echo "stack.sh: PAPERLESS_PORT and AI_PORT both use $paperless_port" >&2
      exit 1
    fi
    ensure_port_free "$project" "$bind_addr" AI_PORT "$ai_port"
  fi
}

if [ "$#" -gt 1 ]; then
  echo "stack.sh: too many arguments" >&2
  usage >&2
  exit 1
fi

case "${1:-help}" in
  start)
    require_env
    require_vars
    check_ports
    compose up -d --build
    ./init.sh
    ;;
  check-ports)
    require_env
    check_ports
    ;;
  stop)
    require_env
    compose stop
    ;;
  help|-h|--help)
    usage
    ;;
  *)
    echo "stack.sh: unknown command: $1" >&2
    usage >&2
    exit 1
    ;;
esac
