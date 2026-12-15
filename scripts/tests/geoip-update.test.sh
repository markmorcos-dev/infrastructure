#!/usr/bin/env bash
# Tests for the weekly GeoLite2 refresh (k8s/08-geoip-update.yaml).
#   unit:        each rule on the CronJob/script in isolation
#   integration: the job's script (taken from the CronJob) runs end to end
#                against fake apk / curl / tar / rclone
# Run: bash scripts/tests/geoip-update.test.sh   (needs python3 + PyYAML, jq)
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MANIFEST="$ROOT/k8s/08-geoip-update.yaml"
PASS=0
FAIL=0

J=$(python3 -c 'import json, sys, yaml
print(json.dumps([d for d in yaml.safe_load_all(open(sys.argv[1])) if d]))' "$MANIFEST") \
  || { echo "cannot parse $MANIFEST"; exit 1; }
SCRIPT_TEXT=$(jq -r '.[] | select(.kind=="CronJob" and .metadata.name=="geoip-update")
  | .spec.jobTemplate.spec.template.spec.containers[0].args[0]' <<<"$J")

check() { # name, then a command that must succeed
  local name=$1; shift
  if "$@"; then PASS=$((PASS + 1)); echo "ok   $name"
  else FAIL=$((FAIL + 1)); echo "FAIL $name"; [ -n "${OUT:-}" ] && echo "$OUT" | sed 's/^/     | /'; fi
}

echo "# unit: script"
check "script found in the CronJob" test -n "$SCRIPT_TEXT" -a "$SCRIPT_TEXT" != null
check "never downloads tools from dl.min.io (it answers 410 Gone)" \
  bash -c '! grep -v "^[[:space:]]*#" <<<"$1" | grep -q "dl.min.io"' _ "$SCRIPT_TEXT"
check "rclone comes from the apk package" \
  bash -c 'grep -q "^[[:space:]]*apk add.* rclone" <<<"$1"' _ "$SCRIPT_TEXT"
check "no MinIO client left (mc/mcli are unmaintained)" \
  bash -c '! grep -Eq "^(mc|mcli) |minio-client" <<<"$1"' _ "$SCRIPT_TEXT"
check "fails on the first error (set -eu)" bash -c 'grep -q "^set -eu" <<<"$1"' _ "$SCRIPT_TEXT"

echo "# integration: script end to end"
setup() {
  WORK=$(mktemp -d); mkdir -p "$WORK/bin" "$WORK/state"
  printf '%s\n' "$SCRIPT_TEXT" > "$WORK/geoip.sh"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/apk"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/curl"
  # tar -xzf <file> -C <dir>: drop a MaxMind-shaped tree into <dir>
  cat > "$WORK/bin/tar" <<'T'
#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" = -C ] && d=$2; shift; done
mkdir -p "$d/GeoLite2-Country_20261215" && echo mmdb > "$d/GeoLite2-Country_20261215/GeoLite2-Country.mmdb"
T
  cat > "$WORK/bin/rclone" <<M
#!/bin/sh
echo "\$*" >> "$WORK/state/rclone"
env | grep '^RCLONE_CONFIG' | sort > "$WORK/state/env"
M
  chmod +x "$WORK"/bin/*
}
teardown() { rm -rf "$WORK" /tmp/x /tmp/db.tgz; }
run() {
  OUT=$(env PATH="$WORK/bin:$PATH" MAXMIND_LICENSE_KEY=k S3_ENDPOINT=minio:9000 \
        S3_ACCESS_KEY=a S3_SECRET_KEY=s sh "$WORK/geoip.sh" 2>&1); CODE=$?
}

setup; run
check "full run succeeds" test "$CODE" -eq 0
check "creates the geoip bucket if missing" grep -qx "mkdir m:geoip" "$WORK/state/rclone"
check "uploads the mmdb to the geoip bucket" \
  grep -q "^copyto /tmp/x/.*/GeoLite2-Country.mmdb m:geoip/GeoLite2-Country.mmdb$" "$WORK/state/rclone"
check "no rclone config-file notice (RCLONE_CONFIG=/dev/null)" grep -qx "RCLONE_CONFIG=/dev/null" "$WORK/state/env"
check "m: remote is in-cluster MinIO from cms-secrets" bash -c '
  for kv in TYPE=s3 PROVIDER=Minio ENDPOINT=http://minio:9000 ACCESS_KEY_ID=a SECRET_ACCESS_KEY=s; do
    grep -qx "RCLONE_CONFIG_M_$kv" "$1" || exit 1; done' _ "$WORK/state/env"
teardown

setup; printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/apk"; run
check "a failed tool install fails the job" test "$CODE" -ne 0
check "  before anything is uploaded" test ! -s "$WORK/state/rclone"
teardown

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
