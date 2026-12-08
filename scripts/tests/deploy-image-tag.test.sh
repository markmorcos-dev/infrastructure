#!/usr/bin/env bash
# Tests for immutable image tags (scripts/deploy.sh + chart imageTag) and
# replicas: 0 support in charts/infrastructure (0.13.0).
#   unit:        image_tag_for rules; chart tag/pullPolicy precedence; replicas; schema
#   integration: deploy.sh main() end-to-end against fake kubectl/helm/curl, then
#                the recorded helm args rendered through the real chart
# Needs: bash, jq, yq, openssl, helm (all on GitHub's ubuntu-latest).
# Run: bash scripts/tests/deploy-image-tag.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHART="$ROOT/charts/infrastructure"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [ -n "${2:-}" ] && echo "       $2"; }
check() { # name expected actual
  if [ "$2" == "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- unit: deploy.sh
# shellcheck source=/dev/null
source "$ROOT/scripts/deploy.sh"   # defines functions only (main is guarded)
set +e                              # deploy.sh sets -e; tests handle failures

check "image_tag_for: sha version -> <ns>-<sha>" "web-abc123" "$(image_tag_for web abc123)"
check "image_tag_for: empty version -> no tag" "" "$(image_tag_for web "")"
check "image_tag_for: 'latest' -> no tag (chart default)" "" "$(image_tag_for web latest)"
image_tag_for web 'abc;rm -rf /' >/dev/null 2>&1
check "image_tag_for: rejects unsafe version" "1" "$?"

# ---------------------------------------------------------------- unit: chart
values() { # file, then yaml lines for the service, extra top-level yaml via $TOP
  cat > "$1" <<EOF
version: 0.13.0
namespace: shop
project: shop
${TOP:-}
services:
  - name: web
    image: ${IMAGE:-ghcr.io/acme/shop}
    port: 3000
$(printf '%s\n' "${@:2}" | sed 's/^/    /')
EOF
}
render() { helm template t "$CHART" -f "$1" "${@:2}" 2>&1; }
field() { # rendered yaml, jq path on the Deployment
  echo "$1" | yq -r "select(.kind == \"Deployment\") | $2" 2>/dev/null | head -1
}

values "$WORK/v1.yaml"
out=$(render "$WORK/v1.yaml")
check "chart: no imageTag -> <ns>-latest" "ghcr.io/acme/shop:shop-latest" "$(field "$out" '.spec.template.spec.containers[0].image')"
check "chart: <ns>-latest keeps pullPolicy Always" "Always" "$(field "$out" '.spec.template.spec.containers[0].imagePullPolicy')"
check "chart: replicas omitted -> 1" "1" "$(field "$out" '.spec.replicas')"

out=$(render "$WORK/v1.yaml" --set-string imageTag=shop-abc123)
check "chart: imageTag -> immutable tag" "ghcr.io/acme/shop:shop-abc123" "$(field "$out" '.spec.template.spec.containers[0].image')"
check "chart: pinned tag -> IfNotPresent" "IfNotPresent" "$(field "$out" '.spec.template.spec.containers[0].imagePullPolicy')"

values "$WORK/v2.yaml" "tag: v9"
out=$(render "$WORK/v2.yaml" --set-string imageTag=shop-abc123)
check "chart: services[].tag wins over imageTag" "ghcr.io/acme/shop:v9" "$(field "$out" '.spec.template.spec.containers[0].image')"

IMAGE=docker.io/library/redis values "$WORK/v3.yaml" "tag: \"7\""
out=$(render "$WORK/v3.yaml" --set-string imageTag=shop-abc123)
check "chart: third-party image ignores imageTag" "docker.io/library/redis:7" "$(field "$out" '.spec.template.spec.containers[0].image')"

values "$WORK/v4.yaml" "pullPolicy: Always"
out=$(render "$WORK/v4.yaml" --set-string imageTag=shop-abc123)
check "chart: explicit pullPolicy wins" "Always" "$(field "$out" '.spec.template.spec.containers[0].imagePullPolicy')"

values "$WORK/v5.yaml" "replicas: 0"
out=$(render "$WORK/v5.yaml")
check "chart: replicas 0 renders 0 (scale to zero)" "0" "$(field "$out" '.spec.replicas')"

values "$WORK/v6.yaml" "replicas: 3"
out=$(render "$WORK/v6.yaml")
check "chart: replicas 3 renders 3" "3" "$(field "$out" '.spec.replicas')"

values "$WORK/v7.yaml" "replicas: -1"
if render "$WORK/v7.yaml" >/dev/null; then bad "schema: rejects replicas -1"; else ok "schema: rejects replicas -1"; fi

# ---------------------------------------------------------------- integration: deploy.sh main
mkdir -p "$WORK/bin" "$WORK/state"
export FAKE_STATE="$WORK/state"
JWT_SECRET="test-secret"

cat > "$WORK/bin/kubectl" <<K
#!/usr/bin/env bash
echo "kubectl \$*" >> "\$FAKE_STATE/calls"
case "\$*" in
  *"get secret jwt-secret"*) printf '{"data":{"JWT_SECRET":"%s"}}' "$(printf %s "$JWT_SECRET" | base64 -w0)" ;;
  *"-o yaml"*) echo "kind: Namespace" ;;
  *) cat >/dev/null 2>&1 || true ;;
esac
K
cat > "$WORK/bin/helm" <<'H'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_STATE/helm-args"
echo "Release deployed"
H
cat > "$WORK/bin/curl" <<'C'
#!/usr/bin/env bash
echo '{"enabled":true,"project":"shop"}'
C
if ! command -v xxd >/dev/null; then  # verify_jwt uses `xxd -r -p`
  cat > "$WORK/bin/xxd" <<'X'
#!/usr/bin/env bash
python3 -c 'import sys,binascii; sys.stdout.buffer.write(binascii.unhexlify(sys.stdin.read().strip()))'
X
fi
chmod +x "$WORK/bin/"*

b64url() { base64 -w0 | tr -d '=' | tr '/+' '_-'; }
hdr=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
pl=$(printf '{"project":"shop"}' | b64url)
sig=$(printf '%s.%s' "$hdr" "$pl" | openssl dgst -sha256 -hmac "$JWT_SECRET" -binary | b64url)
TOKEN="$hdr.$pl.$sig"

values "$WORK/deploy.yaml"
run_deploy() {
  PATH="$WORK/bin:$PATH" DEPLOYMENT_TOKEN="$TOKEN" CONFIG_FILE="$WORK/deploy.yaml" \
    GHCR_PAT="" DEPLOYMENT_VERSION="$1" bash "$ROOT/scripts/deploy.sh" > "$WORK/deploy.log" 2>&1
}

run_deploy abc123
check "integration: deploy.sh succeeds" "0" "$?"
args=$(tr '\n' ' ' < "$FAKE_STATE/helm-args" 2>/dev/null)
case "$args" in *"--set-string imageTag=shop-abc123"*) ok "integration: helm gets imageTag=<ns>-<sha>" ;;
  *) bad "integration: helm gets imageTag=<ns>-<sha>" "$args" ;; esac
case "$args" in *"--version 0.13.0"*) ok "integration: chart version from config" ;;
  *) bad "integration: chart version from config" "$args" ;; esac

# Render the exact values + --set-string that deploy.sh handed to helm.
mapfile -t hargs < "$FAKE_STATE/helm-args"
set_args=()
for i in "${!hargs[@]}"; do
  [ "${hargs[$i]}" == "--set-string" ] && set_args+=(--set-string "${hargs[$((i + 1))]}")
done
out=$(render "$WORK/deploy.yaml" "${set_args[@]}")
check "integration: rendered image is the immutable tag" "ghcr.io/acme/shop:shop-abc123" "$(field "$out" '.spec.template.spec.containers[0].image')"

rm -f "$FAKE_STATE/helm-args"
run_deploy latest
args=$(tr '\n' ' ' < "$FAKE_STATE/helm-args" 2>/dev/null)
case "$args" in *imageTag*) bad "integration: version 'latest' passes no imageTag" "$args" ;;
  *) ok "integration: version 'latest' passes no imageTag" ;; esac

rm -f "$FAKE_STATE/helm-args"
run_deploy 'bad;version'
if [ $? -ne 0 ] && [ ! -f "$FAKE_STATE/helm-args" ]; then ok "integration: unsafe version aborts before helm"
else bad "integration: unsafe version aborts before helm" "$(cat "$WORK/deploy.log")"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
