#!/usr/bin/env bash
# Aurum Lounge server: self-hosted Supabase on a fresh Ubuntu 24.04 machine.
# Run with:  curl -fsSL https://raw.githubusercontent.com/Naxune002/aurum-lounge/main/server/setup.sh | sudo bash
# Safe to run again: it keeps the secrets it made the first time.
set -euo pipefail
DIR=/opt/aurum
SB="$DIR/supabase"
say() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
ask() { local v; read -r -p "$1" v < /dev/tty; echo "$v"; }
asks() { local v; read -r -s -p "$1" v < /dev/tty; echo >&2; echo "$v"; }
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
jwt() { # jwt <role> <secret>
  local h p s
  h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
  p=$(printf '{"role":"%s","iss":"supabase","iat":%s,"exp":%s}' "$1" "$(date +%s)" "$(( $(date +%s) + 10*365*24*3600 ))" | b64url)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -hmac "$2" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
rnd() { openssl rand -hex "${1:-24}"; }

[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
mkdir -p "$DIR"

say "1/7 Installing Docker and tools"
if ! command -v docker >/dev/null; then
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl git jq openssl cron >/dev/null
  curl -fsSL https://get.docker.com | sh >/dev/null
fi
apt-get install -y -qq git jq openssl cron >/dev/null
# a little swap so a busy moment can't run the machine out of memory
if ! swapon --show | grep -q swapfile; then fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab; fi

say "2/7 Getting Supabase"
if [ ! -d "$SB" ]; then
  rm -rf /tmp/sbsrc && git clone -q --depth 1 https://github.com/supabase/supabase /tmp/sbsrc
  mkdir -p "$SB" && cp -r /tmp/sbsrc/docker/. "$SB"/ && rm -rf /tmp/sbsrc
  cp "$SB/.env.example" "$SB/.env"
fi

IP=$(curl -fsS -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip 2>/dev/null || curl -fsS https://api.ipify.org)
# a real web address can be given once: AURUM_DOMAIN=api.example.com (remembered in /opt/aurum/domain)
mkdir -p /opt/aurum; [ -n "${AURUM_DOMAIN:-}" ] && echo "$AURUM_DOMAIN" > /opt/aurum/domain
DOMAIN="$(cat /opt/aurum/domain 2>/dev/null || true)"; DOMAIN="${DOMAIN:-${IP//./-}.sslip.io}"
URL="https://$DOMAIN"

say "3/7 Making passwords and keys"
S="$DIR/secrets.env"
if [ ! -f "$S" ]; then
  JWT_SECRET=$(rnd 32)
  cat > "$S" <<EOV
POSTGRES_PASSWORD=$(rnd 20)
JWT_SECRET=$JWT_SECRET
ANON_KEY=$(jwt anon "$JWT_SECRET")
SERVICE_ROLE_KEY=$(jwt service_role "$JWT_SECRET")
DASHBOARD_USERNAME=aurum
DASHBOARD_PASSWORD=$(rnd 12)
SECRET_KEY_BASE=$(rnd 32)
VAULT_ENC_KEY=$(rnd 16)
REALTIME_DB_ENC_KEY=$(rnd 8)
PG_META_CRYPTO_KEY=$(rnd 16)
LOGFLARE_PUBLIC_ACCESS_TOKEN=$(rnd 16)
LOGFLARE_PRIVATE_ACCESS_TOKEN=$(rnd 16)
POOLER_TENANT_ID=aurum
EOV
  chmod 600 "$S"
fi
set -a; . "$S"; set +a
setenv() { if grep -q "^$1=" "$SB/.env"; then sed -i "s|^$1=.*|$1=$2|" "$SB/.env"; else echo "$1=$2" >> "$SB/.env"; fi; }
for k in POSTGRES_PASSWORD JWT_SECRET ANON_KEY SERVICE_ROLE_KEY DASHBOARD_USERNAME DASHBOARD_PASSWORD SECRET_KEY_BASE REALTIME_DB_ENC_KEY VAULT_ENC_KEY PG_META_CRYPTO_KEY LOGFLARE_PUBLIC_ACCESS_TOKEN LOGFLARE_PRIVATE_ACCESS_TOKEN POOLER_TENANT_ID; do setenv "$k" "${!k}"; done
setenv SITE_URL "$URL"; setenv API_EXTERNAL_URL "$URL"; setenv SUPABASE_PUBLIC_URL "$URL"
setenv ENABLE_EMAIL_AUTOCONFIRM true
setenv COMPOSE_FILE docker-compose.yml:aurum.yml
chmod 600 "$SB/.env"

say "4/7 Teaching the API to accept Firebase logins"
# The site logs players in with Firebase. The API checks those tokens against Google's public keys
# (refreshed every 6 hours), and our own key for the site's public key.
cat > "$DIR/jwks-refresh.sh" <<'EOR'
#!/usr/bin/env bash
set -e
. /opt/aurum/secrets.env
OCT=$(printf '%s' "$JWT_SECRET" | openssl base64 -A | tr '+/' '-_' | tr -d '=')
FB=$(curl -fsS https://www.googleapis.com/service_accounts/v1/jwk/securetoken@system.gserviceaccount.com)
NEW=$(jq -c --arg k "$OCT" '{keys: ([{kty:"oct",k:$k,alg:"HS256"}] + .keys)}' <<<"$FB")
E=/opt/aurum/supabase/.env
OLD=$(grep '^JWT_JWKS=' "$E" | head -1 | cut -d= -f2- | tr -d "'")
if [ "$NEW" != "$OLD" ]; then
  grep -v '^JWT_JWKS=' "$E" > "$E.tmp"; printf "JWT_JWKS='%s'\n" "$NEW" >> "$E.tmp"; mv "$E.tmp" "$E"; chmod 600 "$E"
  if docker ps --format '{{.Names}}' | grep -q '^supabase-rest$'; then (cd /opt/aurum/supabase && docker compose up -d rest storage >/dev/null 2>&1) || true; fi
fi
EOR
chmod +x "$DIR/jwks-refresh.sh"
"$DIR/jwks-refresh.sh"
echo "17 */6 * * * root /opt/aurum/jwks-refresh.sh >/dev/null 2>&1" > /etc/cron.d/aurum-jwks
cat > "$SB/aurum.yml" <<EOO
services:
  # only Caddy (HTTPS) faces the internet; the gateway and database ports stay on this machine
  api-gw:
    ports: !override
      - "127.0.0.1:8000:8000/tcp"
  supavisor:
    ports: !override
      - "127.0.0.1:5432:5432"
      - "127.0.0.1:6543:6543"
  caddy:
    image: caddy:2
    container_name: aurum-caddy
    restart: unless-stopped
    network_mode: host
    volumes:
      - $DIR/Caddyfile:/etc/caddy/Caddyfile:ro
      - $DIR/caddy-data:/data
EOO
SSLIP="${IP//./-}.sslip.io"; HOSTS="$DOMAIN"; [ "$DOMAIN" = "$SSLIP" ] || HOSTS="$DOMAIN, $SSLIP"
cat > "$DIR/Caddyfile" <<EOC
$HOSTS {
  encode gzip
  reverse_proxy 127.0.0.1:8000
}
EOC

say "5/7 Starting the server (first time takes a few minutes)"
cd "$SB"
docker compose pull -q
docker compose up -d
docker restart aurum-caddy >/dev/null 2>&1 || true
for i in $(seq 1 60); do
  docker exec supabase-db pg_isready -U postgres >/dev/null 2>&1 && break; sleep 5
done
sleep 20

say "6/7 Copying Aurum's data from the old Supabase"
if [ -f "$DIR/.migrated" ]; then
  echo "Already copied once. To copy again (for the final switch), run: sudo /opt/aurum/migrate.sh"
else
  echo "Paste the Supabase 'Session pooler' connection string (with your password filled in)."
  echo "It won't show while you paste. Press Enter after."
fi
cat > "$DIR/migrate.sh" <<'EOM'
#!/usr/bin/env bash
# Copies the 'public' schema (all tables, data and game functions) from the old Supabase.
set -euo pipefail
SRC="${1:-}"
[ -n "$SRC" ] || { read -r -s -p "Old Supabase connection string: " SRC < /dev/tty; echo; }
mkdir -p /opt/aurum/dumps; F=/opt/aurum/dumps/aurum-$(date +%Y%m%d-%H%M%S).sql
echo "Downloading…"
docker run --rm --network host -v /opt/aurum/dumps:/d postgres:17 pg_dump "$SRC" --schema=public --no-owner --no-publications --no-subscriptions -f "/d/$(basename "$F")"
sed -i -e '/^SET transaction_timeout/d' "$F"
echo "Loading…"
docker exec -i supabase-db psql -q -U postgres -d postgres -c "drop schema if exists public cascade; create schema public; grant usage on schema public to anon, authenticated, service_role; grant all on schema public to postgres;" >/dev/null </dev/null
docker exec -i supabase-db psql -q -U postgres -d postgres -v ON_ERROR_STOP=0 < "$F" 2>&1 | grep -v -e 'already exists' -e 'default privileges' | tail -n 20 || true
docker exec -i supabase-db psql -q -U postgres -d postgres -c "notify pgrst, 'reload schema';" >/dev/null </dev/null
touch /opt/aurum/.migrated
echo "Copied. Rows in docs: $(docker exec supabase-db psql -tA -U postgres -d postgres -c 'select count(*) from public.docs')"
EOM
chmod +x "$DIR/migrate.sh"
[ -f "$DIR/.migrated" ] || "$DIR/migrate.sh" </dev/null

say "7/7 Checking it works"
sleep 5
CODE=$(curl -s -o /dev/null -w '%{http_code}' "$URL/rest/v1/docs?select=path&path=eq.crash%2Flive" -H "apikey: $ANON_KEY" || true)
cat > "$DIR/CREDENTIALS.txt" <<EOX
Server address (goes in the site): $URL
Public key (goes in the site):     $ANON_KEY
Dashboard: $URL   user: $DASHBOARD_USERNAME   password: $DASHBOARD_PASSWORD
Database password: $POSTGRES_PASSWORD
EOX
chmod 600 "$DIR/CREDENTIALS.txt"
echo
echo "=================================================================="
echo " API test: HTTP $CODE  (200 = working; if not, wait a minute and run: curl -s -o /dev/null -w '%{http_code}\n' $URL/rest/v1/)"
echo
echo " SEND THESE TWO LINES TO CLAUDE (both are safe to share):"
echo "   $URL"
echo "   $ANON_KEY"
echo
echo " Keep private (saved in /opt/aurum/CREDENTIALS.txt):"
echo "   Dashboard login: $DASHBOARD_USERNAME / $DASHBOARD_PASSWORD"
echo "=================================================================="
