#!/usr/bin/env bash
# Tests for the Immich part of the nightly R2 backup (k8s/05-backups.yaml).
#   unit:        each rule on the CronJob/script in isolation
#   integration: backup.sh (taken from the ConfigMap) runs end to end against
#                fake rclone / psql / pg_dump / pg_dumpall / mongodump / redis-cli and a fake Immich
#                library, and reads the same dir Immich writes to
# Run: bash scripts/tests/backup-immich.test.sh   (needs python3 + PyYAML, jq)
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/k8s/05-backups.yaml"
IMMICH="$ROOT/k8s/09-immich.yaml"
PASS=0
FAIL=0

to_json() {
  python3 -c 'import json, sys, yaml
print(json.dumps([d for d in yaml.safe_load_all(open(sys.argv[1])) if d]))' "$1"
}
B=$(to_json "$BACKUP") || { echo "cannot parse $BACKUP"; exit 1; }
I=$(to_json "$IMMICH") || { echo "cannot parse $IMMICH"; exit 1; }
pod='.[] | select(.kind=="CronJob" and .metadata.name=="offsite-backup") | .spec.jobTemplate.spec.template.spec'
SCRIPT_TEXT=$(jq -r '.[] | select(.kind=="ConfigMap" and .metadata.name=="backup-script") | .data["backup.sh"]' <<<"$B")

check() { # name, then a command that must succeed
  local name=$1; shift
  if "$@"; then PASS=$((PASS + 1)); echo "ok   $name"
  else FAIL=$((FAIL + 1)); echo "FAIL $name"; [ -n "${OUT:-}" ] && echo "$OUT" | sed 's/^/     | /'; fi
}

echo "# unit: CronJob"
check "pinned to m720q (the Immich library is on its disk)" \
  test "$(jq -r "$pod | .nodeSelector[\"kubernetes.io/hostname\"]" <<<"$B")" = m720q
check "immich library mounted read-only at /immich" \
  test "$(jq -r "$pod | .containers[0].volumeMounts[] | select(.name==\"immich\") | \"\(.mountPath) \(.readOnly)\"" <<<"$B")" = "/immich true"
check "hostPath must already exist (type Directory, never created empty)" \
  test "$(jq -r "$pod | .volumes[] | select(.name==\"immich\") | .hostPath.type" <<<"$B")" = Directory

echo "# unit: backup.sh"
# rclone `sync`/`move`/--delete-* would drop from R2 what was deleted at the source.
never_deletes() { ! grep -v "^[[:space:]]*#" <<<"$1" | grep "rclone " | grep -Eq "rclone (sync|move|moveto|delete|purge)|--delete"; }
check "never deletes in R2 (rclone copy, never sync/move/--delete)" \
  bash -c "$(declare -f never_deletes); grep -q 'rclone copy ' <<<\"\$1\" && never_deletes \"\$1\"" _ "$SCRIPT_TEXT"
bad=$(sed 's/rclone copy "\$IMMICH_SRC/rclone sync "$IMMICH_SRC/' <<<"$SCRIPT_TEXT")
check "  (and a sync would be caught)" bash -c "$(declare -f never_deletes); ! never_deletes \"\$1\"" _ "$bad"
check "immich step runs after every database step" bash -c '
  s=$1; i=$(grep -n "immich mirror" <<<"$s" | head -1 | cut -d: -f1)
  for k in pg_dump "rclone copy \"src:\"" mongodump redis-cli; do
    n=$(grep -nF -- "$k" <<<"$s" | tail -1 | cut -d: -f1); [ "$n" -lt "$i" ] || exit 1
  done' _ "$SCRIPT_TEXT"
check "no MinIO client left (mc/mcli are unmaintained)" \
  bash -c '! grep -v "^[[:space:]]*#" <<<"$1" | grep -Eq "(^|[[:space:]\"])(mc|mcli|\\\$MC)[[:space:]\"]|minio-client"' _ "$SCRIPT_TEXT"
check "never downloads tools from dl.min.io (it answers 410 Gone)" \
  bash -c '! grep -v "^[[:space:]]*#" <<<"$1" | grep -q "dl.min.io"' _ "$SCRIPT_TEXT"
check "rclone comes from the apk package" \
  bash -c 'grep -q "^[[:space:]]*apk add.* rclone" <<<"$1"' _ "$SCRIPT_TEXT"
check "no rclone config file needed (remotes come from env)" \
  bash -c '! grep -v "^[[:space:]]*#" <<<"$1" | grep -Eq "rclone config|--config"' _ "$SCRIPT_TEXT"
check "a failed tool install is not swallowed (no || true on apk)" \
  bash -c '! grep "^[[:space:]]*apk add" <<<"$1" | grep -q "|| true"' _ "$SCRIPT_TEXT"
check "pg_dump is not piped (a pipe would hide a failed dump)" \
  bash -c '! grep -E "^[[:space:]]*(if )?pg_dump" <<<"$1" | grep -q "|"' _ "$SCRIPT_TEXT"
check "lists every database from pg_database (not just DATABASE_URL's)" \
  bash -c 'grep -q "FROM pg_database WHERE datallowconn AND NOT datistemplate" <<<"$1"' _ "$SCRIPT_TEXT"
check "dumps roles without their passwords" \
  bash -c 'grep -q "pg_dumpall --globals-only --no-role-passwords" <<<"$1"' _ "$SCRIPT_TEXT"

echo "# integration: same directory as Immich"
srv_lib=$(jq -r '.[] | select(.kind=="Deployment" and .metadata.name=="immich-server")
  | .spec.template.spec as $p | ($p.containers[0].volumeMounts[] | select(.mountPath=="/data") | .name) as $v
  | $p.volumes[] | select(.name==$v) | .hostPath.path' <<<"$I")
bk_lib=$(jq -r "$pod | .volumes[] | select(.name==\"immich\") | .hostPath.path" <<<"$B")
check "backup reads the dir immich-server writes (/data -> $srv_lib)" test -n "$srv_lib" -a "$srv_lib" = "$bk_lib"
check "both pinned to the same node" test "$(jq -r '.[] | select(.metadata.name=="immich-server" and .kind=="Deployment") | .spec.template.spec.nodeSelector["kubernetes.io/hostname"]' <<<"$I")" = m720q

echo "# integration: backup.sh end to end"
setup() {
  WORK=$(mktemp -d); mkdir -p "$WORK/bin" "$WORK/state"
  printf '%s\n' "$SCRIPT_TEXT" > "$WORK/backup.sh"
  for t in apk; do printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/$t"; done
  printf '#!/bin/sh\necho "$*" >> %s/state/pg_dump\necho "-- dump"\n' "$WORK" > "$WORK/bin/pg_dump"
  printf '#!/bin/sh\necho "-- roles"\n' > "$WORK/bin/pg_dumpall"
  printf '#!/bin/sh\nprintf "infrastructure\\nnaharda\\nzitadel\\n"\n' > "$WORK/bin/psql"
  printf '#!/bin/sh\necho mongo-archive\n' > "$WORK/bin/mongodump"
  printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/redis-cli"           # cache: skipped
  # fake rclone: log each call, and the env remotes it was given
  cat > "$WORK/bin/rclone" <<M
#!/bin/sh
echo "\$*" >> "$WORK/state/rclone"
env | grep '^RCLONE_CONFIG' | sort > "$WORK/state/env"
M
  chmod +x "$WORK"/bin/*
  # Immich's UPLOAD_LOCATION layout
  L="$WORK/library"; mkdir -p "$L/upload/u1/ab" "$L/backups" "$L/thumbs/u1" "$L/encoded-video/u1" "$L/profile/u1"
  echo jpg > "$L/upload/u1/ab/IMG_1.jpg"; echo sql > "$L/backups/immich-db-backup.sql.gz"
}
teardown() { rm -rf "$WORK" /tmp/globals.sql.gz /tmp/pg-*.sql /tmp/pg-*.sql.gz; }
run() { # extra env...
  OUT=$(env PATH="$WORK/bin:$PATH" IMMICH_SRC="$WORK/library" \
        DATABASE_URL='postgres://u:p@h:5432/infrastructure?sslmode=disable' MINIO_ENDPOINT=http://m MINIO_ACCESS_KEY=a MINIO_SECRET_KEY=s \
        R2_ENDPOINT=https://r2 R2_BUCKET=bk R2_ACCESS_KEY=a R2_SECRET_KEY=s MONGO_URI_GAMES=mongodb://g \
        "$@" sh "$WORK/backup.sh" 2>&1); CODE=$?
}
mirrored() { grep -qx "copy $WORK/library/$1 r2:bk/immich/$1" "$WORK/state/rclone"; }

setup; run
check "full run succeeds" test "$CODE" -eq 0
check "mirrors originals (upload/)" mirrored upload
check "mirrors Immich's DB dumps (backups/)" mirrored backups
check "mirrors profile pictures (profile/)" mirrored profile
check "skips missing library/ (storage template off)" bash -c '! grep -q "immich/library" "$1"' _ "$WORK/state/rclone"
check "skips thumbs/ and encoded-video/ (regenerable)" bash -c '! grep -Eq "thumbs|encoded-video" "$1"' _ "$WORK/state/rclone"
check "databases were still backed up" grep -q "postgres/infrastructure-" "$WORK/state/rclone"
check "copies every MinIO bucket" grep -qx "copy src: r2:bk/minio" "$WORK/state/rclone"
for db in infrastructure naharda zitadel; do
  check "uploads a dump of every database ($db)" grep -q "^copyto /tmp/pg-$db.sql.gz r2:bk/postgres/$db-.*\.sql\.gz$" "$WORK/state/rclone"
done
check "uploads the roles (_globals)" grep -q "^copyto /tmp/globals.sql.gz r2:bk/postgres/_globals-.*\.sql\.gz$" "$WORK/state/rclone"
check "dumps each database on DATABASE_URL's server (only the db swapped)" \
  grep -q "postgres://u:p@h:5432/naharda?sslmode=disable$" "$WORK/state/pg_dump"
check "no rclone config-file notice (RCLONE_CONFIG=/dev/null)" grep -qx "RCLONE_CONFIG=/dev/null" "$WORK/state/env"
check "uploads each mongo archive" grep -q "^copyto /tmp/mongo-games.gz r2:bk/mongo/games-.*\.archive\.gz$" "$WORK/state/rclone"
check "r2: remote is Cloudflare R2 from the backup-r2 secret" bash -c '
  for kv in TYPE=s3 PROVIDER=Cloudflare ENDPOINT=https://r2 REGION=auto ACCESS_KEY_ID=a SECRET_ACCESS_KEY=s; do
    grep -qx "RCLONE_CONFIG_R2_$kv" "$1" || exit 1; done' _ "$WORK/state/env"
check "src: remote is in-cluster MinIO from cms-secrets" bash -c '
  for kv in TYPE=s3 PROVIDER=Minio ENDPOINT=http://m ACCESS_KEY_ID=a SECRET_ACCESS_KEY=s; do
    grep -qx "RCLONE_CONFIG_SRC_$kv" "$1" || exit 1; done' _ "$WORK/state/env"
teardown

setup; mkdir -p "$WORK/library/library/2024"; run
check "mirrors library/ when the storage template is on" mirrored library
teardown

setup; rm -rf "$WORK/library"; run
check "fails loudly when the library isn't mounted" test "$CODE" -ne 0 -a -n "$(grep 'not mounted' <<<"$OUT")"
check "  but only after the database backups were uploaded" grep -q "postgres/infrastructure-" "$WORK/state/rclone"
teardown

setup; printf '#!/bin/sh\necho "$*" >> %s/state/rclone\ncase "$*" in *immich/upload*) exit 1;; esac\n' "$WORK" > "$WORK/bin/rclone"; run
check "a failed upload mirror fails the job (no silent gaps)" test "$CODE" -ne 0
teardown

setup; printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/apk"; run
check "a failed tool install fails the job" test "$CODE" -ne 0
check "  before anything is uploaded" test ! -s "$WORK/state/rclone"
teardown

setup; printf '#!/bin/sh\necho partial\nexit 1\n' > "$WORK/bin/pg_dump"; run
check "a failed pg_dump fails the job" test "$CODE" -ne 0
check "  and no partial dump is uploaded" bash -c '! grep -q "postgres/infrastructure-" "$1" 2>/dev/null' _ "$WORK/state/rclone"
teardown

echo "# unit: backup role"
check "header says to use a read-all role, not the admin app's secret" \
  bash -c 'grep -q "IN ROLE pg_read_all_data" "$1" && ! grep -q "copied from the admin namespace (pg source)" "$1"' _ "$BACKUP"
check "DATABASE_URL still comes from database-secrets" \
  test "$(jq -r "$pod | .containers[0].env[] | select(.name==\"DATABASE_URL\") | .valueFrom.secretKeyRef | \"\(.name)/\(.key)\"" <<<"$B")" = "database-secrets/DATABASE_URL"

# one database failing must not cost the others (or MinIO/Mongo/Immich) their backup
setup; printf '#!/bin/sh\ncase "$*" in */naharda*) echo partial; exit 1;; esac\necho "-- dump"\n' > "$WORK/bin/pg_dump"; run
check "a failed database fails the job" test "$CODE" -ne 0
check "  and names it" bash -c 'grep -q "FAILED: postgres:naharda" <<<"$1"' _ "$OUT"
check "  but the other databases are still uploaded" bash -c 'grep -q "postgres/infrastructure-" "$1" && grep -q "postgres/zitadel-" "$1"' _ "$WORK/state/rclone"
check "  and so are MinIO and Immich" bash -c 'grep -qx "copy src: r2:bk/minio" "$1" && grep -q "immich/upload" "$1"' _ "$WORK/state/rclone"
check "  and its partial dump is not uploaded" bash -c '! grep -q "postgres/naharda-" "$1"' _ "$WORK/state/rclone"
teardown

setup; printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/psql"; run
check "an empty database list fails the job" test "$CODE" -ne 0
teardown

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
