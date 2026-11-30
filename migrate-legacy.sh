#!/usr/bin/env bash
# Migrates a single-host n8n install (SQLite, pgvector 16, KeyDB) onto this
# stack, in place. See MIGRATE.md.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/nicolaeser/n8n-setup/main/migrate-legacy.sh) /opt/n8n
#
# The braces make bash read the whole script before running it, so piping it
# into bash works too.
{
set -euo pipefail

SOURCE=${N8N_SETUP_SOURCE:-https://raw.githubusercontent.com/nicolaeser/n8n-setup/main}
STACK_FILES=(docker-compose.yml generate-env.sh .env.example)
OLD_N8N=${OLD_N8N_SERVICE:-n8n}
OLD_VECTOR=${OLD_VECTOR_SERVICE:-vectordb}
OLD_KEYDB=${OLD_KEYDB_SERVICE:-keydb}
WITH_EXECUTIONS=false
SKIP_VECTOR=false
SKIP_KEYDB=false
ASSUME_YES=false
OLD_PATH=""

usage() {
  printf 'Usage: migrate-legacy.sh [options] <folder of the old install>\n\n'
  printf '  --with-executions  also move the execution history (can be large)\n'
  printf '  --no-vectordb      do not migrate pgvector, even if the old stack has it\n'
  printf '  --no-keydb         do not migrate KeyDB, even if the old stack has it\n'
  printf '  --yes              do not ask for confirmation\n\n'
  printf 'The old services are expected to be called %s, %s and %s;\n' "$OLD_N8N" "$OLD_VECTOR" "$OLD_KEYDB"
  printf 'set OLD_N8N_SERVICE, OLD_VECTOR_SERVICE or OLD_KEYDB_SERVICE if they differ.\n'
  printf 'Only n8n is required; a missing pgvector or KeyDB service is skipped.\n'
  printf 'N8N_SETUP_SOURCE sets where the new stack comes from (URL or folder),\n'
  printf 'default %s.\n' "$SOURCE"
}

for arg in "$@"; do
  case "$arg" in
    --with-executions) WITH_EXECUTIONS=true ;;
    --no-vectordb) SKIP_VECTOR=true ;;
    --no-keydb) SKIP_KEYDB=true ;;
    -y | --yes) ASSUME_YES=true ;;
    -h | --help) usage; exit 0 ;;
    -*) printf 'Unknown option: %s\n' "$arg" >&2; exit 64 ;;
    *) OLD_PATH=$arg ;;
  esac
done

if ((BASH_VERSINFO[0] < 5)); then
  printf 'bash 5 or newer is required (found %s).\n' "$BASH_VERSION" >&2
  exit 1
fi

if [[ -t 2 ]]; then
  BOLD=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' CYAN=$'\e[36m' RESET=$'\e[0m'
else
  BOLD='' DIM='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
fi

say() { printf '%s\n' "$*" >&2; }
fail() {
  say "${RED}✖${RESET} $*"
  exit 1
}
warn() { say "${YELLOW}!${RESET} $*"; }
# Fails and shows the end of a log, without the noise of n8n's start-up.
fail_log() {
  say "${RED}✖${RESET} $1, last lines of $NEW_DIR/$2:"
  grep -vE '^\s*$|license SDK|Permissions .* are too wide|deprecat' "$2" | tail -n 25 | sed 's/^/    /' >&2
  exit 1
}
STEP=0
step() {
  STEP=$((STEP + 1))
  say ""
  say "${CYAN}[$STEP]${RESET} ${BOLD}$*${RESET}"
}

# Nothing below reads from stdin, which may be the pipe the script came from.
exec </dev/null

[[ -n $OLD_PATH ]] || { usage >&2; exit 64; }
if [[ -d $OLD_PATH ]]; then
  for name in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
    if [[ -f $OLD_PATH/$name ]]; then
      OLD_PATH=$OLD_PATH/$name
      break
    fi
  done
fi
[[ -f $OLD_PATH ]] || fail "No compose file found at $OLD_PATH"
OLD_DIR=$(cd "$(dirname "$OLD_PATH")" && pwd -P)
OLD_FILE=$OLD_DIR/$(basename "$OLD_PATH")
NEW_DIR=${OLD_DIR}-new
STAMP=$(date +%Y%m%d-%H%M%S)

old() { docker compose -f "$OLD_FILE" "$@"; }
new() { docker compose "$@"; }

running_container() { old ps -q --status running "$1" 2>/dev/null || true; }
env_of() { docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n "s/^$2=//p" | tail -n 1; }
mount_of() {
  docker inspect -f "{{range .Mounts}}{{if eq .Destination \"$2\"}}{{if eq .Type \"volume\"}}{{.Name}}{{else}}{{.Source}}{{end}}{{end}}{{end}}" "$1"
}
keyspace() { sed -n 's/^\(db[0-9]*:keys=[0-9]*\).*/\1/p' | tr -d '\r'; }

# Exact row count of every table in every database of a Postgres container.
COUNT_TABLES="select format('%s.%s=%s', table_schema, table_name,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1])
  from information_schema.tables
  where table_type = 'BASE TABLE' and table_schema not in ('pg_catalog', 'information_schema') order by 1"
table_counts() {
  local exec=("$@") db
  for db in $("${exec[@]}" psql -X -At -d postgres -c 'select datname from pg_database where not datistemplate order by 1'); do
    "${exec[@]}" psql -X -At -d "$db" -c "$COUNT_TABLES" | sed "s/^/$db:/"
  done
}
count_workflows() { grep -cE '^[^|[:space:]]+\|' || true; }

fetch() {
  if [[ -d $SOURCE ]]; then
    cp "$SOURCE/$1" "$2"
  elif command -v curl >/dev/null; then
    curl -fsSL "$SOURCE/$1" -o "$2"
  elif command -v wget >/dev/null; then
    wget -q -O "$2" "$SOURCE/$1"
  else
    fail "curl or wget is required to download the new stack."
  fi
}

# ------------------------------------------------------------------ checks

step "Downloading the new stack"
command -v docker >/dev/null || fail "docker is not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose v2 is required."
[[ -w $(dirname "$OLD_DIR") ]] || fail "$(dirname "$OLD_DIR") is not writable. Run this as root."
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
for file in "${STACK_FILES[@]}"; do
  fetch "$file" "$STAGE/$file" || fail "Could not download $file from $SOURCE"
done
chmod +x "$STAGE/generate-env.sh"
docker compose -f "$STAGE/docker-compose.yml" config --services 2>/dev/null | grep -qx workflow-pgvector \
  || fail "The docker-compose.yml from $SOURCE is not the new stack."
say "  from $SOURCE"

if [[ -d $NEW_DIR/data && -n $(ls -A "$NEW_DIR/data") ]]; then
  fail "$NEW_DIR/data is not empty, probably left from an interrupted run.
  If no new stack runs from there, remove it: docker run --rm -v $NEW_DIR:/w busybox rm -rf /w/data"
fi
for name in $(docker compose -f "$STAGE/docker-compose.yml" config 2>/dev/null | sed -n 's/^ *container_name: *//p') n8n-migrate-redis; do
  if docker container inspect "$name" >/dev/null 2>&1; then
    fail "A container called $name already exists, probably from an earlier attempt.
  Remove the containers of the new stack first: docker rm -f $name"
  fi
done

step "Reading the old stack ($OLD_FILE)"
# pgvector and KeyDB are optional: without them, workflow-pgvector and
# workflow-redis simply start empty.
old_services=$(old config --services 2>/dev/null) || fail "Could not read $OLD_FILE"
grep -qx "$OLD_N8N" <<<"$old_services" || fail "The old stack has no service '$OLD_N8N'. Set OLD_N8N_SERVICE."
HAS_VECTOR=false HAS_KEYDB=false
vector_note="none ($OLD_VECTOR)" keydb_note="none ($OLD_KEYDB)"
if grep -qx "$OLD_VECTOR" <<<"$old_services"; then
  if $SKIP_VECTOR; then vector_note="skipped (--no-vectordb), its data is left as it is"; else HAS_VECTOR=true; fi
fi
if grep -qx "$OLD_KEYDB" <<<"$old_services"; then
  if $SKIP_KEYDB; then keydb_note="skipped (--no-keydb), its data is left as it is"; else HAS_KEYDB=true; fi
fi
read_containers() {
  n8n_id=$(running_container "$OLD_N8N")
  vector_id="" keydb_id=""
  if $HAS_VECTOR; then vector_id=$(running_container "$OLD_VECTOR"); fi
  if $HAS_KEYDB; then keydb_id=$(running_container "$OLD_KEYDB"); fi
}
all_running() { [[ -n $n8n_id ]] && { ! $HAS_VECTOR || [[ -n $vector_id ]]; } && { ! $HAS_KEYDB || [[ -n $keydb_id ]]; }; }
read_containers
if ! all_running; then
  say "  not running, starting it"
  old up -d >/dev/null 2>&1 || fail "Could not start the old stack: docker compose -f $OLD_FILE up -d"
  read_containers
fi
[[ -n $n8n_id ]] || fail "The old service '$OLD_N8N' does not stay up. Check: docker compose -f $OLD_FILE logs $OLD_N8N"
if $HAS_VECTOR && [[ -z $vector_id ]]; then
  fail "The old service '$OLD_VECTOR' does not stay up. Check: docker compose -f $OLD_FILE logs $OLD_VECTOR"
fi
if $HAS_KEYDB && [[ -z $keydb_id ]]; then
  fail "The old service '$OLD_KEYDB' does not stay up. Check: docker compose -f $OLD_FILE logs $OLD_KEYDB"
fi

# A freshly started n8n may still be migrating its database; stopping it then
# would leave SQLite half migrated.
n8n_port=$(env_of "$n8n_id" N8N_PORT)
n8n_ready=false
for _ in $(seq 1 90); do
  if docker exec "$n8n_id" wget -q -O /dev/null "http://127.0.0.1:${n8n_port:-5678}/healthz" 2>/dev/null; then
    n8n_ready=true
    break
  fi
  sleep 2
done
$n8n_ready || fail "The old n8n does not get ready. Check: docker compose -f $OLD_FILE logs $OLD_N8N"

n8n_image=$(docker inspect -f '{{.Image}}' "$n8n_id")
n8n_version=$(docker exec "$n8n_id" n8n --version 2>/dev/null | tail -n 1 | tr -d '\r')
[[ $n8n_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Could not read the n8n version (got '$n8n_version')."
db_type=$(env_of "$n8n_id" DB_TYPE)
[[ -z $db_type || $db_type == sqlite ]] || fail "The old n8n uses DB_TYPE=$db_type. This script migrates from SQLite."
n8n_home=$(mount_of "$n8n_id" /home/node/.n8n)
[[ -n $n8n_home ]] || fail "The old n8n has no volume at /home/node/.n8n."
docker exec "$n8n_id" test -f /home/node/.n8n/database.sqlite || fail "The old n8n has no database.sqlite."
docker exec "$n8n_id" n8n export:entities --help >/dev/null 2>&1 \
  || fail "n8n $n8n_version cannot export:entities. Update the old n8n first, then run this again."

encryption_key=$(env_of "$n8n_id" N8N_ENCRYPTION_KEY)
if [[ -z $encryption_key ]]; then
  encryption_key=$(docker exec "$n8n_id" cat /home/node/.n8n/config \
    | sed -n 's/.*"encryptionKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
fi
[[ -n $encryption_key ]] || fail "Could not find the encryption key of the old n8n."

webhook_url=${N8N_WEBHOOK_URL:-$(env_of "$n8n_id" WEBHOOK_URL)}
editor_url=${N8N_EDITOR_BASE_URL:-$(env_of "$n8n_id" N8N_EDITOR_BASE_URL)}
old_host=$(env_of "$n8n_id" N8N_HOST)
if [[ -z $editor_url && -n $old_host && $old_host != localhost ]]; then
  old_protocol=$(env_of "$n8n_id" N8N_PROTOCOL)
  editor_url="${old_protocol:-http}://$old_host"
fi
webhook_url=${webhook_url:-$editor_url}
editor_url=${editor_url:-$webhook_url}
[[ -n $webhook_url ]] || fail "The old n8n has no public URL. Run again with N8N_WEBHOOK_URL=https://… set."
timezone=$(env_of "$n8n_id" GENERIC_TIMEZONE)
proxy_hops=$(env_of "$n8n_id" N8N_PROXY_HOPS)
allow_external=$(env_of "$n8n_id" NODE_FUNCTION_ALLOW_EXTERNAL)

vector_user="" vector_password="" vector_db="" vector_data=""
if $HAS_VECTOR; then
  vector_user=$(env_of "$vector_id" POSTGRES_USER)
  vector_user=${vector_user:-postgres}
  vector_password=$(env_of "$vector_id" POSTGRES_PASSWORD)
  vector_db=$(env_of "$vector_id" POSTGRES_DB)
  vector_db=${vector_db:-$vector_user}
  vector_exec=(docker exec -i -u postgres "$vector_id" env PGUSER="$vector_user")
  vector_data=$(mount_of "$vector_id" /var/lib/postgresql/data)
fi

keydb_password="" keydb_volume=""
if $HAS_KEYDB; then
  keydb_password=$(docker inspect -f '{{range .Config.Cmd}}{{println .}}{{end}}' "$keydb_id" | sed -n '/^--requirepass$/{n;p;}' | tail -n 1)
  keydb_cli_bin=$(docker exec "$keydb_id" sh -c 'command -v keydb-cli || command -v redis-cli') \
    || fail "Neither keydb-cli nor redis-cli exists in the old $OLD_KEYDB container."
  keydb_cli() {
    if [[ -n $keydb_password ]]; then
      docker exec -e REDISCLI_AUTH="$keydb_password" "$keydb_id" "$keydb_cli_bin" "$@"
    else
      docker exec "$keydb_id" "$keydb_cli_bin" "$@"
    fi
  }
  keydb_dir=$(keydb_cli config get dir | sed -n 2p | tr -d '\r')
  keydb_file=$(keydb_cli config get dbfilename | sed -n 2p | tr -d '\r')
  keydb_rdb=${keydb_dir:-/data}/${keydb_file:-dump.rdb}
  keydb_volume=$(mount_of "$keydb_id" "${keydb_dir:-/data}")
fi

say "  n8n:        $n8n_version on SQLite, data in ${BOLD}$n8n_home${RESET}"
say "  public URL: $webhook_url"
if $HAS_VECTOR; then
  say "  pgvector:   $(docker exec "$vector_id" postgres --version | tr -d '\r'), data in ${BOLD}${vector_data:-container}${RESET}"
else
  say "  pgvector:   ${DIM}$vector_note; workflow-pgvector starts empty${RESET}"
fi
if $HAS_KEYDB; then
  say "  KeyDB:      $keydb_rdb, data in ${BOLD}${keydb_volume:-container}${RESET}"
else
  say "  KeyDB:      ${DIM}$keydb_note; workflow-redis starts empty${RESET}"
fi

backups=() restores=() old_data=("$n8n_home")
if $HAS_VECTOR; then
  backups+=(pgvector) restores+=("pgvector into Postgres 18")
  [[ -n $vector_data ]] && old_data+=("$vector_data")
fi
if $HAS_KEYDB; then
  backups+=(KeyDB) restores+=("KeyDB into Redis 8")
  [[ -n $keydb_volume ]] && old_data+=("$keydb_volume")
fi
join() { local IFS=$1; shift; printf '%s' "$*"; }

say ""
say "${BOLD}Plan${RESET}"
if ((${#backups[@]} > 0)); then
  say "  1. Stop the old n8n, export its database and back up $(join / "${backups[@]}")"
else
  say "  1. Stop the old n8n and export its database"
fi
say "  2. Remove the old containers"
say "  3. Build the new stack in $NEW_DIR with n8n $n8n_version on Postgres 18 and the same encryption key"
if ((${#restores[@]} > 0)); then
  say "  4. Import n8n, restore $(join , "${restores[@]}" | sed 's/,/ and /g'), then compare the contents"
else
  say "  4. Import n8n into Postgres, then compare the contents"
fi
say "  5. ${RED}Destroy${RESET} the old data once everything matches:"
say "     $(join , "${old_data[@]}" | sed 's/,/, /g')"
say "  6. Move the new stack to $OLD_DIR and start it there"
say "${DIM}n8n is offline from step 1 until the end, usually a few minutes.${RESET}"
say "${DIM}If steps 1 to 4 fail, the new stack is removed and the old one started again.${RESET}"
say "${YELLOW}!${RESET} After step 5 the only way back is a backup of this machine."
if ! $ASSUME_YES; then
  (: </dev/tty) 2>/dev/null || fail "Run this in a terminal, or pass --yes."
  read -r -p "Start the migration? (y/N) " answer </dev/tty
  [[ ${answer,,} == y || ${answer,,} == yes || ${answer,,} == j || ${answer,,} == ja ]] || { say "Nothing changed."; exit 1; }
fi

# --------------------------------------------------------------- migration

mkdir -p "$NEW_DIR"
for file in "${STACK_FILES[@]}"; do
  cp "$STAGE/$file" "$NEW_DIR/$file"
done
rm -f "$NEW_DIR/.env" "$NEW_DIR/.env.bak"
cd "$NEW_DIR"

BACKUP=backup/legacy-$STAMP
OLD_STOPPED=false
NEW_CREATED=false

# Undoes everything up to the point where the old data is destroyed.
rollback() {
  local status=$?
  rm -rf "$STAGE"
  ((status == 0)) && return
  trap '' INT TERM
  say ""
  say "${RED}✖ Migration failed in step $STEP.${RESET} Rolling back…"
  docker rm -f n8n-migrate-redis >/dev/null 2>&1 || true
  if $NEW_CREATED; then
    new down >/dev/null 2>&1 || true
    docker run --rm -v "$NEW_DIR:/stack" busybox rm -rf /stack/data /stack/.env /stack/.env.bak >/dev/null 2>&1 \
      || warn "could not remove $NEW_DIR/data"
    say "  removed the new stack's containers and data"
  fi
  if $OLD_STOPPED; then
    if old up -d >/dev/null 2>&1; then
      say "  ${GREEN}✔${RESET} the old stack is running again, its data is untouched"
    else
      warn "could not start the old stack: docker compose -f $OLD_FILE up -d"
    fi
  else
    say "  the old stack was not touched"
  fi
  [[ -d $BACKUP ]] && say "  logs and dumps of this run: $NEW_DIR/$BACKUP"
}
trap rollback EXIT
trap 'exit 130' INT TERM

step "Pulling the new images"
for image in "docker.n8n.io/n8nio/n8n:$n8n_version" "n8nio/runners:$n8n_version" \
  postgres:18-alpine redis:8-alpine pgvector/pgvector:pg18 busybox; do
  docker pull -q "$image" >/dev/null || fail "Could not pull $image."
done
say "  done"

step "Stopping the old n8n"
OLD_STOPPED=true
old stop "$OLD_N8N"
mkdir -p "$BACKUP"
chmod 700 backup "$BACKUP"

step "Exporting n8n from SQLite"
mkdir -m 777 "$BACKUP/n8n-export"
export_flags=(--outputDir=/export)
$WITH_EXECUTIONS && export_flags+=(--includeExecutionHistoryDataTables=true)
old_workflows=$(docker run --rm -v "$n8n_home:/home/node/.n8n" "$n8n_image" list:workflow 2>/dev/null | count_workflows)
docker run --rm -v "$n8n_home:/home/node/.n8n" -v "$PWD/$BACKUP/n8n-export:/export" "$n8n_image" \
  export:entities "${export_flags[@]}" >"$BACKUP/n8n-export.log" 2>&1 \
  || fail_log "Export failed" "$BACKUP/n8n-export.log"
# n8n exports join tables such as workflows_tags twice, under the entity name
# and under the table name, and the import then fails on duplicate keys. Keep
# only the entity's copy, repacked with n8n's own zip code.
mapfile -t duplicates < <(sed -n 's/.*Processing table: \([^ ]*\) (\([^)]*\)).*/\1 \2/p' "$BACKUP/n8n-export.log" \
  | awk '{ n[$1]++; if ($1 == $2) junction[$1] = 1 } END { for (t in n) if (n[t] > 1 && junction[t]) print t }')
if ((${#duplicates[@]} > 0)); then
  repack=$(
    cat <<'EOF'
const { decompressFolder, compressFolder } = require('/usr/local/lib/node_modules/n8n/dist/utils/compression.util.js');
const fs = require('fs');
const dir = '/export/repack';
(async () => {
  await decompressFolder('/export/entities.zip', dir);
  for (const table of process.argv.slice(1)) {
    for (const file of fs.readdirSync(dir)) {
      if (file === `${table}.jsonl` || (file.startsWith(`${table}.`) && /^\d+\.jsonl$/.test(file.slice(table.length + 1)))) {
        fs.rmSync(`${dir}/${file}`);
        console.log(`dropped duplicate ${file}`);
      }
    }
  }
  await compressFolder(dir, '/export/entities.zip');
  fs.rmSync(dir, { recursive: true });
})().catch((error) => { console.error(error); process.exit(1); });
EOF
  )
  docker run --rm -v "$PWD/$BACKUP/n8n-export:/export" --entrypoint node "$n8n_image" -e "$repack" "${duplicates[@]}" \
    >>"$BACKUP/n8n-export.log" 2>&1 || fail_log "Could not clean up the export" "$BACKUP/n8n-export.log"
fi
say "  $old_workflows workflows exported"

if $HAS_VECTOR; then
  step "Backing up $OLD_VECTOR (pgvector)"
  "${vector_exec[@]}" pg_dumpall >"$BACKUP/pgvector.sql"
  table_counts "${vector_exec[@]}" >"$BACKUP/pgvector-counts-old.txt"
  say "  $(wc -l <"$BACKUP/pgvector-counts-old.txt" | tr -d ' ') tables dumped"
fi

if $HAS_KEYDB; then
  step "Backing up $OLD_KEYDB (KeyDB)"
  keydb_cli save >/dev/null
  keydb_cli info keyspace | keyspace >"$BACKUP/keydb-keyspace-old.txt"
  docker cp -q "$keydb_id:$keydb_rdb" "$BACKUP/keydb.rdb"
  say "  $(paste -sd ' ' "$BACKUP/keydb-keyspace-old.txt")"
fi

step "Removing the old containers"
old down

step "Creating $NEW_DIR/data"
NEW_CREATED=true
mkdir -p data/n8n/home
docker run --rm -v "$n8n_home:/from:ro" -v "$PWD/data/n8n/home:/to" busybox \
  sh -c 'cp -a /from/. /to/ && rm -f /to/database.sqlite /to/database.sqlite-*'
say "  n8n files copied, SQLite database left behind in the old volume"

step "Writing .env"
env_args=(
  N8N_VERSION="$n8n_version"
  N8N_WEBHOOK_URL="$webhook_url"
  N8N_EDITOR_BASE_URL="$editor_url"
  N8N_ENCRYPTION_KEY="$encryption_key"
)
if $HAS_VECTOR; then
  env_args+=(WORKFLOW_PGVECTOR_USER="$vector_user" WORKFLOW_PGVECTOR_PASSWORD="$vector_password" WORKFLOW_PGVECTOR_DB="$vector_db")
fi
[[ -n $timezone ]] && env_args+=(N8N_TIMEZONE="$timezone")
[[ -n $proxy_hops ]] && env_args+=(N8N_PROXY_HOPS="$proxy_hops")
[[ -n $keydb_password ]] && env_args+=(WORKFLOW_REDIS_PASSWORD="$keydb_password")
env "${env_args[@]}" ./generate-env.sh --yes

if $HAS_KEYDB; then
  # Redis ignores dump.rdb when it starts with AOF on and no AOF exists, and then
  # overwrites it. So load it with AOF off, switch AOF on and let it write the AOF.
  step "Loading KeyDB data into Redis 8"
  mkdir -p data/workflow/redis
  cp "$BACKUP/keydb.rdb" data/workflow/redis/dump.rdb
  docker run -d --name n8n-migrate-redis -v "$PWD/data/workflow/redis:/data" redis:8-alpine \
    redis-server --appendonly no >/dev/null
  for _ in $(seq 1 60); do
    docker exec n8n-migrate-redis redis-cli ping 2>/dev/null | grep -q PONG && break
    sleep 1
  done
  docker exec n8n-migrate-redis redis-cli info keyspace | keyspace >"$BACKUP/redis-keyspace-new.txt"
  docker exec n8n-migrate-redis redis-cli config set appendonly yes >/dev/null
  aof_ready=false
  for _ in $(seq 1 300); do
    persistence=$(docker exec n8n-migrate-redis redis-cli info persistence | tr -d '\r')
    if grep -q '^aof_enabled:1' <<<"$persistence" && grep -q '^aof_rewrite_in_progress:0' <<<"$persistence" \
      && grep -q '^aof_rewrite_scheduled:0' <<<"$persistence"; then
      aof_ready=true
      break
    fi
    sleep 1
  done
  $aof_ready || fail "Redis did not finish writing its AOF."
  docker exec n8n-migrate-redis redis-cli shutdown >/dev/null 2>&1 || true
  docker rm -f n8n-migrate-redis >/dev/null
  if diff -q "$BACKUP/keydb-keyspace-old.txt" "$BACKUP/redis-keyspace-new.txt" >/dev/null; then
    say "  ${GREEN}✔${RESET} $(paste -sd ' ' "$BACKUP/redis-keyspace-new.txt")"
  else
    warn "Key counts differ (keys with a TTL may have expired in between):"
    say "  KeyDB:   $(paste -sd ' ' "$BACKUP/keydb-keyspace-old.txt")"
    say "  Redis 8: $(paste -sd ' ' "$BACKUP/redis-keyspace-new.txt")"
  fi
fi

step "Starting the databases"
new up -d --wait --wait-timeout 180 n8n-postgres n8n-redis workflow-pgvector workflow-redis

if $HAS_VECTOR; then
  step "Restoring pgvector into Postgres 18"
  pgvector_exec=(docker exec -i -u postgres workflow-pgvector env PGUSER="$vector_user")
  "${pgvector_exec[@]}" psql -X -q -d postgres <"$BACKUP/pgvector.sql" >"$BACKUP/pgvector-restore.log" 2>&1 || true
  # The new container already created the superuser and the default database.
  if grep 'ERROR:' "$BACKUP/pgvector-restore.log" \
    | grep -vE "role \"$vector_user\" already exists|database \"$vector_db\" already exists" | grep -q .; then
    fail_log "Restore reported errors" "$BACKUP/pgvector-restore.log"
  fi
  table_counts "${pgvector_exec[@]}" >"$BACKUP/pgvector-counts-new.txt"
  diff "$BACKUP/pgvector-counts-old.txt" "$BACKUP/pgvector-counts-new.txt" >&2 \
    || fail "Row counts differ between PG 16 and PG 18 (diff above)."
  say "  ${GREEN}✔${RESET} all $(wc -l <"$BACKUP/pgvector-counts-new.txt" | tr -d ' ') tables match row for row"
fi

step "Importing n8n into Postgres"
new run --rm --no-deps n8n-init >/dev/null
# import:entities unpacks entities.zip into the input folder, so it must be
# writable. The schema migrations it runs first seed default rows (roles,
# settings, …); --truncateTables clears them in this fresh database, otherwise
# the import is skipped while still exiting with 0.
new run --rm --no-deps -v "$PWD/$BACKUP/n8n-export:/import" n8n-main \
  import:entities --inputDir=/import --truncateTables=true >"$BACKUP/n8n-import.log" 2>&1 \
  || fail_log "Import failed" "$BACKUP/n8n-import.log"
if grep -qiE 'skipping import|error importing' "$BACKUP/n8n-import.log"; then
  fail_log "Import did not run" "$BACKUP/n8n-import.log"
fi
say "  done"

step "Starting n8n"
new up -d --wait --wait-timeout 300
new_workflows=$(new exec -T n8n-main n8n list:workflow 2>/dev/null | count_workflows)
if [[ $new_workflows == "$old_workflows" ]]; then
  say "  ${GREEN}✔${RESET} $new_workflows of $old_workflows workflows present"
else
  fail "Only $new_workflows of $old_workflows workflows arrived. See $BACKUP/n8n-import.log"
fi
credentials=$(docker exec n8n-postgres sh -c 'psql -X -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select type || '"'"': '"'"' || name from credentials_entity where type in ('"'"'postgres'"'"', '"'"'redis'"'"') order by 1"')

# The new stack is verified. From here on there is no way back except the
# machine's own backup, so nothing below may stop the script half way.
trap - EXIT INT TERM
rm -rf "$STAGE"
set +e

step "Destroying the old data"
destroy() {
  local source=$1 parent
  [[ -n $source ]] || return 0
  if [[ $source != /* ]]; then
    docker volume rm "$source" >/dev/null && say "  removed volume $source" || warn "could not remove volume $source"
    return 0
  fi
  case "$source" in
    / | "$OLD_DIR" | "$NEW_DIR" | "$NEW_DIR"/*) warn "not removing $source"; return 0 ;;
  esac
  # Bind folders belong to the container's users (postgres, keydb), so remove
  # them from a container instead of asking for sudo.
  parent=$(dirname "$source")
  docker run --rm -v "$parent:/parent" busybox rm -rf "/parent/$(basename "$source")" \
    && say "  removed folder $source" || warn "could not remove $source"
}
destroy "$n8n_home"
destroy "$keydb_volume"
destroy "$vector_data"
# Also dumps of earlier failed runs: they hold the same old data.
rm -rf backup
say "  removed the migration dumps"

step "Moving the new stack to $OLD_DIR"
# Anything in the old folder besides its compose and env files is kept aside.
shopt -s nullglob dotglob
kept=()
for entry in "$OLD_DIR"/*; do
  case "${entry##*/}" in
    docker-compose*.yml | docker-compose*.yaml | compose*.yml | compose*.yaml | .env | .env.* | migrate*.sh | generate-env.sh)
      [[ -f $entry ]] || kept+=("${entry##*/}") ;;
    *) kept+=("${entry##*/}") ;;
  esac
done
shopt -u nullglob dotglob
case "$OLD_DIR" in
  / | /root | /home | /home/* | /opt | /srv | "$HOME") can_move=false ;;
  *) can_move=true ;;
esac
final_dir=$NEW_DIR
if $can_move; then
  new down >/dev/null 2>&1
  if ((${#kept[@]} == 0)); then
    rm -rf -- "$OLD_DIR" && say "  removed the old $OLD_DIR"
  else
    mv -- "$OLD_DIR" "${OLD_DIR}-legacy-$STAMP" && say "  kept the old folder as ${OLD_DIR}-legacy-$STAMP (${kept[*]})"
  fi
  if [[ ! -e $OLD_DIR ]] && mv -- "$NEW_DIR" "$OLD_DIR"; then
    final_dir=$OLD_DIR
  else
    warn "could not move $NEW_DIR to $OLD_DIR, the new stack stays in $NEW_DIR"
  fi
  cd "$final_dir" || exit 1
  if new up -d --wait --wait-timeout 300 >/dev/null 2>&1; then
    say "  ${GREEN}✔${RESET} running from $final_dir"
  else
    warn "the stack did not get healthy after the move. Check: cd $final_dir && docker compose ps"
  fi
else
  say "  $OLD_DIR is not a folder of its own, so the new stack stays in $NEW_DIR"
fi

# ----------------------------------------------------------------- summary

say ""
say "${GREEN}✔ Migration complete.${RESET} The stack lives in ${BOLD}$final_dir${RESET}."
say ""
say "${BOLD}Still to do${RESET}"
hosts=()
$HAS_VECTOR && hosts+=("$OLD_VECTOR → workflow-pgvector")
$HAS_KEYDB && hosts+=("$OLD_KEYDB → workflow-redis")
if [[ -n $credentials ]] && ((${#hosts[@]} > 0)); then
  say "  • In n8n, change the host of these credentials ($(join , "${hosts[@]}" | sed 's/,/, /g')):"
  while IFS= read -r line; do say "      - $line"; done <<<"$credentials"
fi
say "  • n8n now listens on 127.0.0.1:5678 only. Point the reverse proxy there;"
say "    a proxy on another machine can no longer reach it."
$HAS_KEYDB && say "  • KeyDB's port 6379 is no longer published on the host."
if [[ -n $allow_external ]]; then
  say "  • NODE_FUNCTION_ALLOW_EXTERNAL=$allow_external was not carried over. Code nodes now run"
  say "    in the n8nio/runners image; external modules must be installed there."
fi
say "  • If your shell was in $OLD_DIR, run: cd $final_dir"
exit 0
}
