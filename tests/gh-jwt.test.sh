#!/usr/bin/env bash
# Tests for plugin/bin/gh-jwt's per-URL token cache (GH-130).
# curl is stubbed: it never reaches a network, it mints a fake token that names
# the URL it was minted for, and it logs every call. Nothing touches your real
# ~/.greenhouse.
#
#   bash plugin/tests/gh-jwt.test.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gh-jwt-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
unset GREENHOUSE_URL GREENHOUSE_PUBLIC_KEY GREENHOUSE_API_KEY GREENHOUSE_JWT GREENHOUSE_JWT_URL

n=0; failed=0
ok() { n=$((n + 1)); echo "ok $n - $1"; }
not_ok() { n=$((n + 1)); failed=$((failed + 1)); echo "not ok $n - $1"; [ -n "${2:-}" ] && echo "#   $2"; }
check() { if eval "$2"; then ok "$1"; else not_ok "$1" "${3:-}"; fi; }

PROD=https://prod-ref.supabase.co
STAGING=https://staging-ref.supabase.co
LOCAL=http://127.0.0.1:54321

# A plugin copy whose shipped default URL is $PROD.
mkdir -p "$ROOT/plugin/bin" "$ROOT/plugin/config" "$ROOT/stub"
cp "$HERE/../bin/gh-jwt" "$ROOT/plugin/bin/gh-jwt"
printf 'GREENHOUSE_URL=%s\nGREENHOUSE_PUBLIC_KEY=pk\n' "$PROD" > "$ROOT/plugin/config/defaults"

# Stub curl: answers authenticate_key with a token whose `url` claim is the base
# URL it was called with. A URL listed in $STUB_NOCLAIM gets a user-bound token
# without team_username.
cat > "$ROOT/stub/curl" <<'STUB'
#!/usr/bin/env bash
b64url() { printf '%s' "$1" | base64 | tr -d '\n=' | tr '+/' '-_'; }
url=""
for a in "$@"; do case "$a" in */rest/v1/rpc/authenticate_key) url="${a%/rest/v1/rpc/authenticate_key}" ;; esac; done
echo "$url" >> "$STUB_LOG"
exp=$(( $(date +%s) + 3600 ))
if [ "$url" = "${STUB_NOCLAIM:-}" ]; then
  payload="{\"exp\":$exp,\"org_id\":\"o1\",\"user_id\":\"u1\",\"url\":\"$url\"}"
else
  payload="{\"exp\":$exp,\"org_id\":\"o1\",\"user_id\":\"u1\",\"team_username\":\"dan\",\"url\":\"$url\"}"
fi
printf '{"token":"%s.%s.sig"}\n' "$(b64url '{"alg":"HS256"}')" "$(b64url "$payload")"
STUB
chmod +x "$ROOT/stub/curl"
export STUB_LOG="$ROOT/curl.log"

# fresh_home: an empty ~/.greenhouse and an empty curl log.
fresh_home() { export HOME="$ROOT/home$1"; mkdir -p "$HOME"; : > "$STUB_LOG"; }
# jwt_for <url> [extra env...]: run gh-jwt for that URL; prints its exports.
jwt_for() {
  local url="$1"; shift
  env PATH="$ROOT/stub:$PATH" GREENHOUSE_API_KEY=key GREENHOUSE_URL="$url" "$@" "$ROOT/plugin/bin/gh-jwt"
}
# url_claim <exports>: the `url` claim of the exported GREENHOUSE_JWT.
url_claim() {
  local tok payload pad
  tok=$(printf '%s\n' "$1" | sed -n "s/^export GREENHOUSE_JWT='\(.*\)'$/\1/p")
  payload="${tok#*.}"; payload="${payload%%.*}"
  pad=$(( (4 - ${#payload} % 4) % 4 ))
  [ "$pad" -gt 0 ] && payload="${payload}$(printf '=%.0s' $(seq 1 $pad))"
  printf '%s' "$payload" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -r '.url // empty'
}
calls() { wc -l < "$STUB_LOG" | tr -d ' '; }

# ── default URL keeps ~/.greenhouse/jwt ────────────────────────────────────
fresh_home 1
out=$(env PATH="$ROOT/stub:$PATH" GREENHOUSE_API_KEY=key "$ROOT/plugin/bin/gh-jwt")
check "uses ~/.greenhouse/jwt when GREENHOUSE_URL is the shipped default" \
  '[ -s "$HOME/.greenhouse/jwt" ] && [ -z "$(ls "$HOME/.greenhouse" | grep -v "^jwt$")" ] && [ "$(url_claim "$out")" = "$PROD" ]' \
  "files=$(ls -a "$HOME/.greenhouse" | tr '\n' ' ') claim=$(url_claim "$out")"
out=$(jwt_for "$PROD/")
check "a trailing slash on the default URL still uses ~/.greenhouse/jwt" \
  '[ "$(calls)" = 1 ] && [ -z "$(ls "$HOME/.greenhouse" | grep -v "^jwt$")" ]' "calls=$(calls) files=$(ls "$HOME/.greenhouse" | tr '\n' ' ')"

# ── a non-default URL gets its own file ────────────────────────────────────
before=$(cat "$HOME/.greenhouse/jwt")
out=$(jwt_for "$STAGING")
check "uses a separate cache file for a non-default URL and never reads the default cache" \
  '[ -s "$HOME/.greenhouse/jwt.staging-ref.supabase.co" ] && [ "$(calls)" = 2 ] && [ "$(url_claim "$out")" = "$STAGING" ] && [ "$(cat "$HOME/.greenhouse/jwt")" = "$before" ]' \
  "calls=$(calls) claim=$(url_claim "$out") files=$(ls "$HOME/.greenhouse" | tr '\n' ' ')"
check "exports GREENHOUSE_JWT_URL beside the token" \
  'printf "%s\n" "$out" | grep -qx "export GREENHOUSE_JWT_URL='"'"'$STAGING'"'"'"' "$out"

out=$(jwt_for "$LOCAL")
check "a host:port URL's cache file replaces characters outside [A-Za-z0-9.-]" \
  '[ -s "$HOME/.greenhouse/jwt.127.0.0.1_54321" ] && [ "$(url_claim "$out")" = "$LOCAL" ]' "files=$(ls "$HOME/.greenhouse" | tr '\n' ' ')"

# ── switching back and forth ───────────────────────────────────────────────
fresh_home 2
for url in "$PROD" "$STAGING" "$PROD" "$STAGING" "$PROD"; do
  out=$(jwt_for "$url")
  [ "$(url_claim "$out")" = "$url" ] || not_ok "the token exported for $url was minted for $url" "claim=$(url_claim "$out")"
done
check "switching URL back and forth re-authenticates once per URL, not on every call" \
  '[ "$(calls)" = 2 ] && [ "$(sort "$STUB_LOG" | tr "\n" " ")" = "$PROD $STAGING " ]' "log: $(tr '\n' ' ' < "$STUB_LOG")"

# ── a token inherited from the environment ─────────────────────────────────
prod_out=$(jwt_for "$PROD")
prod_tok=$(printf '%s\n' "$prod_out" | sed -n "s/^export GREENHOUSE_JWT='\(.*\)'$/\1/p")
out=$(jwt_for "$STAGING" GREENHOUSE_JWT="$prod_tok" GREENHOUSE_JWT_URL="$PROD")
check "a GREENHOUSE_JWT inherited for another URL is never sent to this one" \
  '[ "$(url_claim "$out")" = "$STAGING" ]' "claim=$(url_claim "$out")"
out=$(jwt_for "$STAGING" GREENHOUSE_JWT="$prod_tok")
check "a GREENHOUSE_JWT with no GREENHOUSE_JWT_URL is not trusted" \
  '[ "$(url_claim "$out")" = "$STAGING" ]' "claim=$(url_claim "$out")"
c=$(calls)
out=$(jwt_for "$PROD" GREENHOUSE_JWT="$prod_tok" GREENHOUSE_JWT_URL="$PROD")
check "a GREENHOUSE_JWT inherited for the same URL is reused without a call" \
  '[ "$(calls)" = "$c" ] && [ "$(url_claim "$out")" = "$PROD" ]' "calls=$(calls) was $c"

# ── the noclaim backoff marker ─────────────────────────────────────────────
fresh_home 3
jwt_for "$STAGING" STUB_NOCLAIM="$STAGING" >/dev/null
jwt_for "$PROD" STUB_NOCLAIM="$STAGING" >/dev/null
check "keeps the noclaim backoff marker per URL" \
  '[ -s "$HOME/.greenhouse/jwt.staging-ref.supabase.co.noclaim" ] && [ ! -e "$HOME/.greenhouse/jwt.noclaim" ]' \
  "files=$(ls "$HOME/.greenhouse" | tr '\n' ' ')"
jwt_for "$STAGING" STUB_NOCLAIM="$STAGING" >/dev/null
check "a URL inside its noclaim backoff does not re-authenticate" '[ "$(calls)" = 2 ]' "calls=$(calls)"

echo "1..$n"
[ "$failed" -eq 0 ] || { echo "# $failed failed"; exit 1; }
