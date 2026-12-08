#!/usr/bin/env bash
# Tests for the chart's secure defaults and named egress (charts/infrastructure 0.14.0).
#   unit:        each default and each override rule, rendered with `helm template`
#   integration: a full app written in the short form renders the same pod security,
#                writable paths, resources and egress as the same app written out
#                long-hand (the 0.12/0.13 style, hardened: false)
# Needs: bash, helm, python3 with PyYAML (all on GitHub's ubuntu-latest).
# Run: bash scripts/tests/chart-defaults.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHART="$ROOT/charts/infrastructure"
PASS=0
FAIL=0
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [ -n "${2:-}" ] && echo "       $2"; }
check() { if [ "$2" == "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }

# values FILE: header + one service whose body is stdin (indented 4); $TOP adds top-level yaml.
values() {
  { printf 'version: 0.14.0\nnamespace: shop\nproject: shop\n%s\nservices:\n  - name: web\n    image: ghcr.io/acme/shop\n    port: 3000\n' "${TOP:-}"
    sed 's/^/    /'; } > "$1"
}
render() { helm template t "$CHART" -f "$1" 2>&1; }
# q KIND EXPR: evaluate a Python expression on the first doc of KIND (d), print JSON ("null" if absent).
q() {
  python3 -c '
import sys, json, yaml
kind, expr = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
d = next((x for x in docs if x.get("kind") == kind), None)
try:
    v = eval(expr, {"d": d}) if d is not None else None
except Exception:
    v = None
print(json.dumps(v, sort_keys=True))' "$1" "$2"
}
POD='d["spec"]["template"]["spec"]'
CTR='d["spec"]["template"]["spec"]["containers"][0]'

# ---------------------------------------------------------------- unit: defaults
values "$WORK/plain.yaml" </dev/null
out=$(render "$WORK/plain.yaml")
check "default: pod runs as uid 1001, non-root" '[1001, 1001, 1001, true]' \
  "$(echo "$out" | q Deployment "[$POD['securityContext'][k] for k in ('runAsUser','runAsGroup','fsGroup','runAsNonRoot')]")"
check "default: seccomp RuntimeDefault" '"RuntimeDefault"' "$(echo "$out" | q Deployment "$POD['securityContext']['seccompProfile']['type']")"
check "default: read-only root, no escalation, drop ALL" '[true, false, false, ["ALL"]]' \
  "$(echo "$out" | q Deployment "[$CTR['securityContext'][k] for k in ('readOnlyRootFilesystem','allowPrivilegeEscalation','privileged')] + [$CTR['securityContext']['capabilities']['drop']]")"
check "default: no service-account token" 'false' "$(echo "$out" | q Deployment "$POD['automountServiceAccountToken']")"
check "default: /tmp emptyDir 64Mi, mounted" '[["/tmp", "64Mi"]]' \
  "$(echo "$out" | q Deployment "[[m['mountPath'], next(v['emptyDir']['sizeLimit'] for v in $POD['volumes'] if v['name']==m['name'])] for m in $CTR['volumeMounts']]")"
check "default: size small resources" '["25m", "128Mi", "500m", "384Mi"]' \
  "$(echo "$out" | q Deployment "[$CTR['resources']['requests']['cpu'], $CTR['resources']['requests']['memory'], $CTR['resources']['limits']['cpu'], $CTR['resources']['limits']['memory']]")"
check "default: egress is DNS only" '[[53, 53]]' \
  "$(echo "$out" | q NetworkPolicy "[[p['port'] for p in r['ports']] for r in d['spec']['egress']]")"
check "default: policy is egress-only" '["Egress"]' "$(echo "$out" | q NetworkPolicy "d['spec']['policyTypes']")"

# ---------------------------------------------------------------- unit: overrides
values "$WORK/uid.yaml" <<'EOF'
securityContext:
  runAsUser: 1000
podSecurityContext:
  fsGroup: 1000
EOF
out=$(render "$WORK/uid.yaml")
check "override: own uid drops the pod-level uid/gid defaults" '[null, null, 1000, true]' \
  "$(echo "$out" | q Deployment "[$POD['securityContext'].get(k) for k in ('runAsUser','runAsGroup','fsGroup','runAsNonRoot')]")"
check "override: container keeps other defaults next to its uid" '[1000, true]' \
  "$(echo "$out" | q Deployment "[$CTR['securityContext']['runAsUser'], $CTR['securityContext']['readOnlyRootFilesystem']]")"

values "$WORK/false.yaml" <<'EOF'
securityContext:
  readOnlyRootFilesystem: false
EOF
check "override: explicit false wins over a true default" 'false' \
  "$(render "$WORK/false.yaml" | q Deployment "$CTR['securityContext']['readOnlyRootFilesystem']")"

values "$WORK/off.yaml" <<'EOF'
hardened: false
EOF
out=$(render "$WORK/off.yaml")
check "hardened: false -> no securityContext, token, volumes, resources" '[null, null, null, null, null]' \
  "$(echo "$out" | q Deployment "[$POD.get('securityContext'), $POD.get('automountServiceAccountToken'), $POD.get('volumes'), $CTR.get('securityContext'), $CTR.get('resources')]")"
check "hardened: false -> no NetworkPolicy" 'null' "$(echo "$out" | q NetworkPolicy "d['kind']")"

values "$WORK/sa.yaml" <<'EOF'
serviceAccountName: shop
EOF
check "token: dedicated serviceAccountName keeps the token (default)" 'null' \
  "$(render "$WORK/sa.yaml" | q Deployment "$POD.get('automountServiceAccountToken')")"
values "$WORK/sa2.yaml" <<'EOF'
serviceAccountName: shop
serviceAccountToken: false
EOF
check "token: serviceAccountToken: false wins" 'false' "$(render "$WORK/sa2.yaml" | q Deployment "$POD['automountServiceAccountToken']")"
values "$WORK/sa3.yaml" <<'EOF'
serviceAccountToken: true
EOF
check "token: serviceAccountToken: true mounts it" 'true' "$(render "$WORK/sa3.yaml" | q Deployment "$POD['automountServiceAccountToken']")"

values "$WORK/med.yaml" <<'EOF'
size: medium
EOF
check "size: medium preset" '["50m", "768Mi"]' \
  "$(render "$WORK/med.yaml" | q Deployment "[$CTR['resources']['requests']['cpu'], $CTR['resources']['limits']['memory']]")"
values "$WORK/res.yaml" <<'EOF'
size: large
resources:
  limits: { memory: 99Mi }
EOF
check "size: explicit resources wins" '{"limits": {"memory": "99Mi"}}' "$(render "$WORK/res.yaml" | q Deployment "$CTR['resources']")"
values "$WORK/badsize.yaml" <<'EOF'
size: huge
EOF
case "$(render "$WORK/badsize.yaml")" in *'unknown size "huge"'*) ok "size: unknown preset fails the render" ;;
  *) bad "size: unknown preset fails the render" ;; esac

values "$WORK/wr.yaml" <<'EOF'
writable:
  /app/.next/cache: 256Mi
volumes:
  - name: scratch
    mountPath: /tmp
    emptyDir: { sizeLimit: 1Gi }
EOF
check "writable: adds emptyDirs; an existing /tmp volume is not duplicated" '[["/app/.next/cache", "256Mi"], ["/tmp", "1Gi"]]' \
  "$(render "$WORK/wr.yaml" | q Deployment "sorted([m['mountPath'], next(v['emptyDir']['sizeLimit'] for v in $POD['volumes'] if v['name']==m['name'])] for m in $CTR['volumeMounts'])")"

# ---------------------------------------------------------------- unit: named egress
values "$WORK/eg.yaml" <<'EOF'
egress:
  - postgres
  - internet
  - kubernetes-api
  - app: cms
  - app: auth
    port: 8080
EOF
out=$(render "$WORK/eg.yaml")
check "egress: postgres -> data host IPs :5432" '[["100.86.224.60/32", "192.168.188.102/32"], [5432]]' \
  "$(echo "$out" | q NetworkPolicy "[[t['ipBlock']['cidr'] for t in d['spec']['egress'][1]['to']], [p['port'] for p in d['spec']['egress'][1]['ports']]]")"
check "egress: internet -> public :443, private ranges excluded" '["0.0.0.0/0", 6, [443]]' \
  "$(echo "$out" | q NetworkPolicy "[d['spec']['egress'][2]['to'][0]['ipBlock']['cidr'], len(d['spec']['egress'][2]['to'][0]['ipBlock']['except']), [p['port'] for p in d['spec']['egress'][2]['ports']]]")"
check "egress: kubernetes-api -> node :6443" '[6443]' "$(echo "$out" | q NetworkPolicy "[p['port'] for p in d['spec']['egress'][3]['ports']]")"
check "egress: {app: cms} -> namespace cms :3000" '["cms", 3000]' \
  "$(echo "$out" | q NetworkPolicy "[d['spec']['egress'][4]['to'][0]['namespaceSelector']['matchLabels']['kubernetes.io/metadata.name'], d['spec']['egress'][4]['ports'][0]['port']]")"
check "egress: {app: auth, port: 8080}" '["auth", 8080]' \
  "$(echo "$out" | q NetworkPolicy "[d['spec']['egress'][5]['to'][0]['namespaceSelector']['matchLabels']['kubernetes.io/metadata.name'], d['spec']['egress'][5]['ports'][0]['port']]")"

TOP='egressTargets:
  smtp: { internet: true, ports: [587] }' values "$WORK/custom.yaml" <<'EOF'
egress: [smtp, redis]
EOF
check "egress: app-defined target next to built-ins" '[[53, 53], [587], [6379]]' \
  "$(render "$WORK/custom.yaml" | q NetworkPolicy "[[p['port'] for p in r['ports']] for r in d['spec']['egress']]")"

values "$WORK/typo.yaml" <<'EOF'
egress: [postgress]
EOF
case "$(render "$WORK/typo.yaml")" in *'unknown egress target "postgress"'*) ok "egress: unknown name fails the render" ;;
  *) bad "egress: unknown name fails the render" ;; esac

values "$WORK/raw.yaml" <<'EOF'
egress: [postgres]
networkPolicy:
  ingress:
    - from: [{ namespaceSelector: {} }]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
    - to: [{ ipBlock: { cidr: 203.0.113.7/32 } }]
      ports: [{ port: 22, protocol: TCP }]
EOF
out=$(render "$WORK/raw.yaml")
check "egress: raw rules appended, duplicate DNS dropped" '[[53, 53], [5432], [22]]' \
  "$(echo "$out" | q NetworkPolicy "[[p['port'] for p in r['ports']] for r in d['spec']['egress']]")"
check "egress: raw ingress passes through" '["Ingress", "Egress"]' "$(echo "$out" | q NetworkPolicy "d['spec']['policyTypes']")"

# ---------------------------------------------------------------- integration: short form == long form
values "$WORK/long.yaml" <<'EOF'
hardened: false
serviceAccountName: admin
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1001
  runAsGroup: 1001
  fsGroup: 1001
  seccompProfile: { type: RuntimeDefault }
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  privileged: false
  capabilities: { drop: [ALL] }
volumes:
  - name: tmp
    mountPath: /tmp
    emptyDir: { sizeLimit: 64Mi }
  - name: next-cache
    mountPath: /app/.next/cache
    emptyDir: { sizeLimit: 256Mi }
resources:
  requests: { cpu: 50m, memory: 192Mi }
  limits: { cpu: "1", memory: 768Mi }
networkPolicy:
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports: [{ port: 53, protocol: UDP }, { port: 53, protocol: TCP }]
    - to: [{ ipBlock: { cidr: 100.86.224.60/32 } }, { ipBlock: { cidr: 192.168.188.102/32 } }]
      ports: [{ port: 5432, protocol: TCP }]
    - to: [{ ipBlock: { cidr: 100.86.224.60/32 } }, { ipBlock: { cidr: 192.168.188.102/32 } }]
      ports: [{ port: 6379, protocol: TCP }]
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, 127.0.0.0/8]
      ports: [{ port: 443, protocol: TCP }]
    - to: [{ ipBlock: { cidr: 100.86.224.60/32 } }, { ipBlock: { cidr: 192.168.188.102/32 } }]
      ports: [{ port: 6443, protocol: TCP }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: cms } } }]
      ports: [{ port: 3000, protocol: TCP }]
EOF
values "$WORK/short.yaml" <<'EOF'
serviceAccountName: admin
size: medium
writable: { /app/.next/cache: 256Mi }
egress: [postgres, redis, internet, kubernetes-api, { app: cms }]
EOF
long=$(render "$WORK/long.yaml"); short=$(render "$WORK/short.yaml")
SPEC="[$POD.get('securityContext'), $POD.get('automountServiceAccountToken'), $CTR.get('securityContext'), $CTR.get('resources'), sorted([m['mountPath'], next(v['emptyDir']['sizeLimit'] for v in $POD['volumes'] if v['name']==m['name'])] for m in $CTR['volumeMounts'])]"
a=$(echo "$long" | q Deployment "$SPEC"); b=$(echo "$short" | q Deployment "$SPEC")
if [ "$a" == "$b" ] && [ "$a" != "null" ]; then ok "integration: short form = long form (pod, container, token, resources, writable)"
else bad "integration: short form = long form (pod, container, token, resources, writable)" "long=$a short=$b"; fi
a=$(echo "$long" | q NetworkPolicy "d['spec']"); b=$(echo "$short" | q NetworkPolicy "d['spec']")
if [ "$a" == "$b" ] && [ "$a" != "null" ]; then ok "integration: short form = long form (NetworkPolicy)"
else bad "integration: short form = long form (NetworkPolicy)" "long=$a short=$b"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
