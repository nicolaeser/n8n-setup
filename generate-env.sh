#!/usr/bin/env bash
# Creates .env for this stack: asks for the settings, generates every secret.
# Values already in .env or in the environment are kept.
set -euo pipefail

cd "$(dirname "$0")"

OUTPUT=${ENV_OUTPUT:-.env}
FORCE=false
ASSUME_DEFAULTS=false

for arg in "$@"; do
  case "$arg" in
    -f | --force) FORCE=true ;;
    -y | --yes) ASSUME_DEFAULTS=true ;;
    -h | --help)
      printf 'Usage: %s [--force] [--yes]\n\n' "$0"
      printf '  --force  regenerate an existing %s and keep its values\n' "$OUTPUT"
      printf '  --yes    accept every default without asking\n\n'
      printf 'Variables already set in the environment are used as answers.\n'
      printf 'ENV_OUTPUT=path writes somewhere other than %s.\n' "$OUTPUT"
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n' "$arg" >&2
      exit 64
      ;;
  esac
done

if ((BASH_VERSINFO[0] < 5)); then
  printf 'bash 5 or newer is required (found %s).\n' "$BASH_VERSION" >&2
  exit 1
fi

if [[ -f $OUTPUT && $FORCE != true ]]; then
  printf '%s already exists. Run with --force to regenerate it and keep its values.\n' "$OUTPUT" >&2
  exit 1
fi

INTERACTIVE=false
[[ -t 0 && $ASSUME_DEFAULTS != true ]] && INTERACTIVE=true

if [[ -t 2 ]]; then
  BOLD=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' CYAN=$'\e[36m' RESET=$'\e[0m'
else
  BOLD='' DIM='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
fi
# Prompt colors, wrapped so readline knows they take no space.
P_BOLD=$'\001'$BOLD$'\002' P_DIM=$'\001'$DIM$'\002' P_CYAN=$'\001'$CYAN$'\002' P_RESET=$'\001'$RESET$'\002'

# .env.example ships this marker instead of real secrets.
PLACEHOLDER=generate-a-random-value
IDENTIFIER='regex:^[A-Za-z_][A-Za-z0-9_]*$'
TIMEZONE='regex:^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$'

declare -A VALUES=() HIDDEN=()
ORDER=()
REQUIRED_MISSING=()
NEW_SECRET=false

say() { printf '%s\n' "$*" >&2; }
fail() {
  say "${RED}✖${RESET} $*"
  exit 1
}

# Value of a key in the existing .env, without quotes.
existing() {
  [[ -f $OUTPUT ]] || return 0
  local line
  line=$(grep -E "^$1=" "$OUTPUT" | tail -n 1) || return 0
  line=${line#*=}
  if [[ $line == \"*\" && ${#line} -ge 2 ]]; then
    line=${line:1:${#line}-2}
    line=${line//\\\"/\"}
    line=${line//\\\\/\\}
  elif [[ $line == \'*\' && ${#line} -ge 2 ]]; then
    line=${line:1:${#line}-2}
  fi
  printf '%s' "$line"
}

# The environment wins over the existing .env.
current() {
  local key=$1
  if [[ -n ${!key-} ]]; then
    printf '%s' "${!key}"
  else
    existing "$key"
  fi
}

remember() {
  [[ -v VALUES[$1] ]] || ORDER+=("$1")
  VALUES[$1]=$2
}
value_of() { printf '%s' "${VALUES[$1]-}"; }

section() {
  ORDER+=("@$1")
  if $INTERACTIVE; then
    say ""
    say "${BOLD}$1${RESET}"
  fi
}

validate() {
  local rule=$1 value=$2
  case "$rule" in
    required) [[ -n $value ]] || { printf 'a value is required'; return 1; } ;;
    url) [[ $value =~ ^https?://[^[:space:]/]+(/[^[:space:]]*)?$ ]] || { printf 'enter a URL like https://example.com'; return 1; } ;;
    int) [[ $value =~ ^[0-9]+$ ]] || { printf 'enter a whole number'; return 1; } ;;
    regex:*) [[ $value =~ ${rule#regex:} ]] || { printf 'the value has the wrong format'; return 1; } ;;
    *) printf 'unknown rule %s' "$rule"; return 1 ;;
  esac
}

check_all() {
  local value=$1 rule
  shift
  for rule in "$@"; do
    validate "$rule" "$value" || return 1
  done
}

ask() {
  local key=$1 label=$2 fallback=$3 value input message
  shift 3
  value=$(current "$key")
  value=${value:-$fallback}
  if ! $INTERACTIVE; then
    if ! message=$(check_all "$value" "$@"); then
      [[ -n $value ]] && fail "$key: $message"
      REQUIRED_MISSING+=("$key")
    fi
    remember "$key" "$value"
    return
  fi
  while true; do
    read -r -e -i "$value" -p "${P_CYAN}?${P_RESET} ${P_BOLD}${label}${P_RESET} " input || exit 130
    if message=$(check_all "$input" "$@"); then
      remember "$key" "$input"
      return
    fi
    say "  ${RED}${message}${RESET}"
  done
}

confirm() {
  local label=$1 input
  $INTERACTIVE || return 0
  while true; do
    read -r -p "${P_CYAN}?${P_RESET} ${P_BOLD}${label}${P_RESET} ${P_DIM}(Y/n)${P_RESET} " input || exit 130
    case "${input,,}" in
      '' | y | yes | j | ja) return 0 ;;
      n | no | nein) return 1 ;;
    esac
  done
}

gen_hex32() { head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n'; }

# Keeps an existing secret of at least $2 characters, otherwise generates one.
# NEW_SECRET tells whether it had to.
secret() {
  local key=$1 minimum=$2 value
  value=$(current "$key")
  [[ $value == "$PLACEHOLDER" ]] && value=""
  HIDDEN[$key]=1
  NEW_SECRET=false
  if ((${#value} < minimum)); then
    value=$(gen_hex32)
    NEW_SECRET=true
  fi
  remember "$key" "$value"
}

# Postgres only applies its password when it creates an empty data folder.
warn_if_initialized() {
  local key=$1 dir=./data/$2
  if $NEW_SECRET && [[ -d $dir && -n $(ls -A "$dir" 2>/dev/null) ]]; then
    say "${YELLOW}!${RESET} $key was newly generated, but ${BOLD}$dir${RESET} already holds a database"
    say "  ${DIM}that still uses its old password. Restore the old value or reset the database.${RESET}"
  fi
}

quote() {
  local value=$1
  if [[ $value =~ ^[A-Za-z0-9_./:@?=\&%+,~-]*$ ]]; then
    printf '%s' "$value"
  elif [[ $value == *\'* || $value == *$'\n'* ]]; then
    fail "values must not contain single quotes or line breaks"
  else
    printf "'%s'" "$value"
  fi
}

mask() {
  local value=$1
  if [[ -z $value ]]; then
    printf '%s' "${DIM}(empty)${RESET}"
  elif ((${#value} < 12)); then
    printf '%s' "${DIM}••••••${RESET}"
  else
    printf '%s' "${DIM}••••••${value: -4}${RESET}"
  fi
}

summary() {
  local entry shown
  say ""
  say "${BOLD}Summary${RESET}"
  for entry in "${ORDER[@]}"; do
    [[ $entry == @* ]] && continue
    if [[ -v HIDDEN[$entry] ]]; then
      say "  ${entry} = $(mask "$(value_of "$entry")")"
    else
      shown=$(value_of "$entry")
      say "  ${entry} = ${shown:-${DIM}(empty)${RESET}}"
    fi
  done
}

# Lines of the existing .env this script does not manage. They are kept.
unmanaged_lines() {
  [[ -f $OUTPUT ]] || return 0
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
    [[ -v VALUES[${BASH_REMATCH[1]}] ]] && continue
    printf '%s\n' "$line"
  done <"$OUTPUT"
}

write_env() {
  local tmp entry separator="" backup="" unmanaged
  unmanaged=$(unmanaged_lines)
  tmp=$(mktemp "${OUTPUT}.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  {
    for entry in "${ORDER[@]}"; do
      if [[ $entry == @* ]]; then
        printf '%s' "$separator"
        separator=$'\n'
        continue
      fi
      printf '%s=%s\n' "$entry" "$(quote "$(value_of "$entry")")"
    done
    [[ -z $unmanaged ]] || printf '\n%s\n' "$unmanaged"
  } >"$tmp"
  [[ -z $unmanaged ]] || say "${DIM}Kept $(wc -l <<<"$unmanaged" | tr -d ' ') variable(s) this script does not manage.${RESET}"
  chmod 600 "$tmp"
  if [[ -f $OUTPUT ]]; then
    cp -p "$OUTPUT" "$OUTPUT.bak"
    backup=" (previous version in $OUTPUT.bak)"
  fi
  mv "$tmp" "$OUTPUT"
  trap - EXIT
  say "${GREEN}✔${RESET} Wrote ${BOLD}$OUTPUT${RESET}$backup"
}

# ------------------------------------------------------------------ settings

if $INTERACTIVE; then
  say "${BOLD}n8n${RESET} environment"
  say "${DIM}Enter accepts the value shown. Secrets are generated automatically.${RESET}"
fi

section "Stack"
ask N8N_VERSION "n8n and runner image tag" latest required "regex:^[A-Za-z0-9._-]+$"

section "n8n core"
ask N8N_WEBHOOK_URL "Public n8n URL" https://n8n.example.com required url
ask N8N_EDITOR_BASE_URL "Editor base URL" "$(value_of N8N_WEBHOOK_URL)" required url
ask N8N_PROXY_HOPS "Reverse proxies in front of n8n" 1 required int
ask N8N_TIMEZONE "Time zone" Europe/Berlin required "$TIMEZONE"

# n8n stores the key it first started with and refuses to start with another
# one, so an existing install decides it.
config_file=./data/n8n/home/config
if [[ -r $config_file ]]; then
  config_key=$(sed -n 's/.*"encryptionKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$config_file" | head -n 1)
  env_key=$(current N8N_ENCRYPTION_KEY)
  if [[ -n $config_key ]]; then
    if [[ -z $env_key || $env_key == "$PLACEHOLDER" ]]; then
      # shellcheck disable=SC2034 # read back by current() through ${!key}
      N8N_ENCRYPTION_KEY=$config_key
    elif [[ $env_key != "$config_key" ]]; then
      fail "N8N_ENCRYPTION_KEY differs from the key in $config_file; n8n would not start and saved credentials could not be decrypted."
    fi
  fi
fi
secret N8N_ENCRYPTION_KEY 1
secret N8N_RUNNERS_AUTH_TOKEN 32

section "n8n database (n8n-postgres)"
ask N8N_DB_USER "Database user" n8n required "$IDENTIFIER"
ask N8N_DB_NAME "Database name" n8n required "$IDENTIFIER"
secret N8N_DB_PASSWORD 1
warn_if_initialized N8N_DB_PASSWORD n8n/postgres
ask N8N_DB_POOL_SIZE "Connection pool size" 10 required int

section "Job queue (n8n-redis)"
secret N8N_REDIS_PASSWORD 32

section "Vector store for workflows (workflow-pgvector)"
ask WORKFLOW_PGVECTOR_USER "Database user" workflow required "$IDENTIFIER"
ask WORKFLOW_PGVECTOR_DB "Database name" vectors required "$IDENTIFIER"
secret WORKFLOW_PGVECTOR_PASSWORD 1
warn_if_initialized WORKFLOW_PGVECTOR_PASSWORD workflow/pgvector

section "Cache for workflows (workflow-redis)"
secret WORKFLOW_REDIS_PASSWORD 1

summary
if ((${#REQUIRED_MISSING[@]} > 0)); then
  say ""
  fail "Missing required values: ${REQUIRED_MISSING[*]}. Set them in the environment or run without --yes."
fi
if ! confirm "Write $OUTPUT?"; then
  say "Nothing written."
  exit 1
fi
write_env
