#!/usr/bin/env bash
# Create .env from .env.example with freshly generated secrets.
#
#   scripts/gen-env.sh                create .env (refuses to overwrite)
#   scripts/gen-env.sh --add-missing  create .env, or add the generated secrets
#                                     an existing .env lacks, leaving the rest
#   scripts/gen-env.sh --force        overwrite an existing .env
#
# Overwriting rotates every secret: provider credentials already stored in
# PostgreSQL become unreadable and every issued token is invalidated.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
umask 077 # every file written here holds secrets

mode=${1:-}
case "$mode" in
  "" | --add-missing | --force) ;;
  *)
    echo "usage: scripts/gen-env.sh [--add-missing | --force]" >&2
    exit 2
    ;;
esac

random_hex() { # $1 = number of random bytes
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$1"
  else
    od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
  fi
}

# Secrets generated from .env.example as NAME=bytes.
secrets="KOSMOY_JWT_SECRET=32 KOSMOY_GATEWAY_KEY_SECRET=32 KOSMOY_ENCRYPTION_KEY=32 KOSMOY_RUNTIME_SYNC_TOKEN=32 KOSMOY_ADMIN_PASSWORD=12"

if [[ -e .env ]]; then
  chmod 600 .env
fi

if [[ -e .env && "$mode" == "--add-missing" ]]; then
  added=""
  for secret in $secrets; do
    name=${secret%%=*}
    grep -q "^${name}=." .env && continue
    value=$(random_hex "${secret#*=}")
    if grep -q "^${name}=" .env; then
      # Present but empty: fill that line in place (portable, no sed -i).
      sed "s|^${name}=.*|${name}=${value}|" .env > .env.tmp
      cat .env.tmp > .env
      rm -f .env.tmp
    else
      printf '%s=%s\n' "$name" "$value" >> .env
    fi
    added="$added $name"
  done
  if [[ -n "$added" ]]; then
    echo "Added to .env:$added"
  fi
  exit 0
fi

if [[ -e .env && "$mode" != "--force" ]]; then
  echo ".env already exists; leaving it untouched (use --force to regenerate)."
  exit 0
fi

expressions=()
admin_password=""
for secret in $secrets; do
  name=${secret%%=*}
  value=$(random_hex "${secret#*=}")
  [[ "$name" == KOSMOY_ADMIN_PASSWORD ]] && admin_password=$value
  expressions+=(-e "s|^${name}=.*|${name}=${value}|")
done

sed "${expressions[@]}" .env.example > .env
chmod 600 .env

echo "Wrote .env with generated secrets."
echo "Administrator login: administrator / ${admin_password}"
