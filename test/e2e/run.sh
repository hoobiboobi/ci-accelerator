#!/usr/bin/env bash
# End-to-end checks for charts/buildkit on a kind cluster.
#
#   make kind-up && make e2e
#   KEEP=1 make e2e                  # leave release, namespaces and node dirs
#   SCENARIOS="cache dedup" make e2e # run a subset (setup always runs)
#   make e2e-clean                   # remove what an interrupted run left
#
# For checking the checks: E2E_CHART=<chart dir> runs against another copy of
# the chart, E2E_EXTRA_VALUES="<file> ..." adds values files after the e2e
# ones, E2E_RUNNER_FRAGMENT=<file> replaces integrations/gitlab-runner/values.yaml,
# E2E_LOGS=<dir> writes the logs there (and keeps them) instead of a temporary directory,
# E2E_BOX_EXTRA_VALUES="<file> ..." adds values files to the umbrella install.
# Runs that share one Docker host at once (each against its own kind
# cluster) need their own E2E_IMAGE_TAG (default e2e) and ports
# (E2E_UI_PORT, E2E_SIGNIN_PORT); only one of them may run the component
# scenario, whose GitLab container has a fixed name.
# The box scenario also runs the browser checks of test/ui against its
# console when Node >= 22 (make ui-tools, or E2E_NODE) and Chrome are there;
# E2E_UI=1 makes their absence a failure instead of a skip. A deliberately broken chart or value must turn scenarios red.
#
# Installs its own release ("e2e") in its own namespace, so a development
# release in the same cluster is not touched, and runs CI-job-like clients
# from a second namespace with Pod Security "baseline", the way runner job
# pods will. The daemons run with hostPath state, small GC caps, a dead
# OpenTelemetry backend and mutual TLS from the chart's default source:
# cert-manager (installed into the cluster when missing, and left there as
# the prerequisite it is) issues a dedicated CA, the daemon certificate and a
# client certificate that the clients mount, as job pods will. The
# existingSecret source is exercised by switching to it and back. The
# daemons run behind their NetworkPolicy; a second, short-lived release
# pushes metrics and traces to a throwaway VictoriaMetrics/VictoriaTraces.
# A real gitlab-runner (official chart + integrations/gitlab-runner) takes
# jobs from a stand-in GitLab API (test/e2e/fake-gitlab) and runs buildctl
# in job pods it creates; so does the umbrella chart (charts/ci-accelerator),
# installed as a whole into its own namespaces. Never run two e2e runs against the
# same namespace at the same time.
#
# Compatible with bash 3.2 (macOS). Refuses to run against anything that is
# not a local kind cluster.

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CHART=${E2E_CHART:-$ROOT/charts/buildkit}
FIXTURES=$ROOT/test/e2e/fixtures
VALUES=$ROOT/test/e2e/values.yaml

CTX=${KUBE_CONTEXT:-kind-buildkit}
NS=${E2E_NAMESPACE:-ci-accelerator-e2e}
JOBS_NS=$NS-jobs
PSA_NS=$NS-psa
OTHER_NS=$NS-other
OBS_NS=$NS-obs
BOX_NS=$NS-box
BOX_JOBS_NS=$NS-box-jobs
UPG_NS=$NS-upgrade
UPG_JOBS_NS=$NS-upgrade-jobs
UPG_REL=e2e-upgrade
UPG_BK_REL=e2e-upgrade-bk
REL=e2e
OTEL_REL=$REL-otel
# Not "box": a manual install of that name may share the cluster, and
# cleanup deletes CA Secrets by release label.
BOX_REL=e2e-box
# The fleet scenario's hub: a release of the control-plane chart in its own
# namespace, next to the box. FLEET_TMP: the scenario's private directory
# for keys and tokens (kept out of $LOGS, which CI uploads).
HUB_NS=$NS-fleet
HUB_REL=e2e-hub
FLEET_TMP=""
# The component scenario: a real GitLab (a container on kind's Docker
# network, reached by name from the pods) and a box whose runner it feeds.
COMP_NS=$NS-component
COMP_JOBS_NS=$NS-component-jobs
COMP_REL=e2e-comp
COMP_GL=e2e-gitlab
COMP_GL_DIR=""
# The tree's image in kind, and the values that point the box at it.
IMG_TAG=${E2E_IMAGE_TAG:-e2e}
IMG_TAG_SET=(--set "control-plane.image.tag=$IMG_TAG" --set "buildkit.diskProbe.image.tag=$IMG_TAG")
SVC_HOST=$REL-buildkit.$NS.svc
ADDR=tcp://$SVC_HOST:1234
CLIENT_SECRET=$REL-buildkit-client
OWN_SECRET=$REL-own-tls
CM_NS=cert-manager
CA_NAME=$NS-$REL-buildkit-ca
# renovate: datasource=docker depName=quay.io/jetstack/charts/cert-manager
CERT_MANAGER_VERSION=v1.21.3
# sha256 of the chart archive pulled from oci://quay.io/jetstack/charts.
CERT_MANAGER_SHA256=9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
# OTLP backends for the otel scenario, from the VictoriaMetrics Helm repo.
VICTORIA_REPO=https://victoriametrics.github.io/helm-charts/
# renovate: datasource=helm depName=victoria-metrics-single registryUrl=https://victoriametrics.github.io/helm-charts/
VM_CHART_VERSION=0.48.0
VM_CHART_SHA256=51d26125182388a734f5d9dc65086811436a67d5aede08fde5f2a4247b532381
# renovate: datasource=helm depName=victoria-traces-single registryUrl=https://victoriametrics.github.io/helm-charts/
VT_CHART_VERSION=0.1.11
VT_CHART_SHA256=59471db9c6e053fc740b1ad0eb6365dc872bba3f0c9e06f5780ddde9655c9e88
# The official gitlab-runner chart the integration fragment is written for.
RUNNER_REPO=https://charts.gitlab.io
# renovate: datasource=helm depName=gitlab-runner registryUrl=https://charts.gitlab.io
RUNNER_CHART_VERSION=0.94.5
RUNNER_CHART_SHA256=c7394d329a2b5052e4d9ed09bdf431dc590fea12d9ff1255fae932d3c0eca718
# The last published release, which the upgrade scenario installs from the
# registry and upgrades to this tree. Bump both with every release.
# UPGRADE_FROM_DIR=<dir> takes ci-accelerator-<v>.tgz and buildkit-<v>.tgz
# from a directory instead (a packaged tree, to rehearse the next upgrade;
# no checksums), with UPGRADE_FROM_VALUES for what it needs on kind.
UPGRADE_FROM=${UPGRADE_FROM:-0.6.0}
UPGRADE_FROM_SHA256=15bf09b4e88947ac8652c187de6d5b29dc2993e160829e30abff3e642515fbc9
UPGRADE_FROM_BUILDKIT_SHA256=aca6cd5ffdb4a7caeddf46ae9884f1671302b7c073375eeef1edddcd6e729af9
UPGRADE_FROM_REPO=oci://ghcr.io/hoobiboobi/charts
UPGRADE_FROM_DIR=${UPGRADE_FROM_DIR:-}
UPGRADE_FROM_VALUES=${UPGRADE_FROM_VALUES:-$ROOT/test/e2e/box-values-old.yaml}
# 1 when this tree changes the daemons' pod template on purpose (an upgrade
# then restarts every daemon; say so in the upgrade notes). This tree: yes
# (BuildKit v0.35.1 and the disk probe at v0.6.1).
UPGRADE_ROLLOUT_EXPECTED=${UPGRADE_ROLLOUT_EXPECTED:-1}
# The stand-in GitLab API runs on this image (python stdlib only).
# renovate: datasource=docker depName=python
PYTHON_IMAGE=python:3.13-alpine3.22@sha256:e81548ac35b07a3bd4805f275107592ef458b1e893c0e04d45aedaa19416cca5
# An S3 store for the runner cache (MinIO publishes no images any more):
# SeaweedFS 4.48 (2026-09-28), keys and bucket from env, no setup.
# renovate: datasource=docker depName=docker.io/chrislusf/seaweedfs
S3_IMAGE=docker.io/chrislusf/seaweedfs:4.48@sha256:4e61d15fd35994cb1e43e1e553dff106794841fd9a99ade2fc8c8bfce4d7872d
# Every client call: the client certificate, and the Service name for the
# server certificate check also when a call goes to a pod IP.
TLS=(--tlsdir /certs --tlsservername "$SVC_HOST")
# Per namespace, so runs in different namespaces never share a state dir.
STATE_DIR=/var/lib/$NS
HOST_PATH=$STATE_DIR/buildkit
E2E_LABEL=ci-accelerator.io/e2e
KEEP=${KEEP:-0}
SCENARIOS=${SCENARIOS:-all}
MODE=${1:-run}
ALL_SCENARIOS="preflight tls certmanager existing netpol otel runner box component upgrade cache dedup routing local bump graceful persist sigkill badconfig gc debug probes"

refuse() { echo "refusing to run e2e: $*" >&2; exit 2; }

# A misspelt scenario would run nothing after the setup and end green.
if [ "$SCENARIOS" != all ]; then
  for s in $SCENARIOS; do
    case " $ALL_SCENARIOS " in
      *" $s "*) ;;
      *) refuse "unknown scenario '$s' in SCENARIOS (known: $ALL_SCENARIOS)" ;;
    esac
  done
fi

# --- safety: only ever act on a local kind cluster ---------------------------

case "$CTX" in
  kind-*) CLUSTER=${CTX#kind-} ;;
  *) refuse "context '$CTX' is not a kind context" ;;
esac
for tool in kind docker kubectl helm; do
  command -v "$tool" >/dev/null 2>&1 || refuse "$tool is not installed"
done
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || refuse "no local kind cluster named '$CLUSTER'"
provider_ids=$(kubectl --context "$CTX" get nodes -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}' 2>/dev/null) \
  || refuse "cannot list the nodes of '$CTX'"
if [ -z "$provider_ids" ] || printf '%s\n' "$provider_ids" | grep -qvE "^kind://[a-z]+/$CLUSTER/"; then
  refuse "'$CTX' does not point at kind cluster '$CLUSTER'"
fi

# A sleeping laptop pauses the Docker VM and everything in it, and the timing
# checks below use the wall clock: keep macOS awake for as long as this script
# runs, and say so if the host slept anyway (2026-10-18: two runs showed
# 16-minute "hangs" that were Maintenance Sleep).
if command -v caffeinate >/dev/null 2>&1; then caffeinate -i -s -w $$ & disown; fi
WAKE_AT_START=$(sysctl -n kern.waketime 2>/dev/null || true)

APP_VERSION=$(awk -F'"' '/^appVersion:/ {print $2}' "$CHART/Chart.yaml")
IMAGE=moby/buildkit:$APP_VERSION
# E2E_LOGS=<dir> keeps the logs in a known place (CI uploads it on failure).
# Only a directory the script made itself is removed after a green run.
if [ -n "${E2E_LOGS:-}" ]; then
  LOGS=$E2E_LOGS; mkdir -p "$LOGS"; OWN_LOGS=0
else
  LOGS=$(mktemp -d "${TMPDIR:-/tmp}/ci-accelerator-e2e.XXXXXX"); OWN_LOGS=1
fi

kc() { kubectl --context "$CTX" "$@"; }
# Port-forwards in the background call kubectl itself, not kc: $! must be
# kubectl's pid, or kill leaves it running (a function runs in a subshell).
hc() { helm --kube-context "$CTX" "$@"; }

# --- reporting ---------------------------------------------------------------

PASSED=0
FAILED=0
SETUP_FAILED=0
SUMMARY=""
pass() { PASSED=$((PASSED + 1)); SUMMARY="$SUMMARY\n  PASS  $*"; echo "  PASS  $*"; }
fail() { FAILED=$((FAILED + 1)); SUMMARY="$SUMMARY\n  FAIL  $*"; echo "  FAIL  $*"; }
check() { local desc=$1; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }
info() { echo "        $*"; }
quiet() { "$@" >/dev/null 2>&1; }
START=$(date +%s)
step() { echo; echo "== [$(elapsed)] $*"; }
elapsed() { local t=$(( $(date +%s) - START )); printf '%d:%02d' $((t / 60)) $((t % 60)); }
die()  { SETUP_FAILED=1; echo "e2e setup failed: $*" >&2; exit 1; }
want() { [ "$SCENARIOS" = all ] || case " $SCENARIOS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# Unique build-arg values. $RANDOM is not reseeded in subshells (zsh) and
# repeats across runs, so use time, PID and a counter kept in the main shell.
SEQ=0
next_id() { SEQ=$((SEQ + 1)); ID="$(date +%s)-$$-$SEQ"; }

# eventually <tries> <cmd...>: retry every 2 s.
eventually() {
  local tries=$1; shift
  local i=0
  while [ "$i" -lt "$tries" ]; do
    "$@" && return 0
    i=$((i + 1)); sleep 2
  done
  return 1
}

# --- cluster helpers ---------------------------------------------------------

BASE_ARGS=(-f "$VALUES")
for extra in ${E2E_EXTRA_VALUES:-}; do BASE_ARGS+=(-f "$extra"); done
BASE_ARGS+=(--set "storage.hostPath.path=$HOST_PATH" --set "networkPolicy.ingress.namespaces={$JOBS_NS}")
# Helm applies --set after --set-json whatever the order, so the client
# namespaces stay out of BASE_ARGS for installs that must clear them.
INSTALL_ARGS=("${BASE_ARGS[@]}" --set "tls.client.namespaces={$JOBS_NS}")

# Ready, non-terminating daemon pod on a node.
daemon_on() {
  kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" \
    --field-selector "spec.nodeName=$1" \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.deletionTimestamp} {.status.containerStatuses[0].ready}{"\n"}{end}' \
    | awk 'NF == 2 && $2 == "true" {print $1}'
}
pod_ip() { kc -n "$NS" get pod "$1" -o jsonpath='{.status.podIP}'; }
daemon_ips() {
  kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" \
    -o jsonpath='{range .items[*]}{.status.podIP} {.metadata.deletionTimestamp}{"\n"}{end}' | awk 'NF == 1 {print $1}'
}
pod_uids() {
  kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort | tr '\n' ' '
}

# Name of the daemon pod answering a client through the Service (or at an
# explicit address); empty if none answers.
who() { who_at "$1" "$ADDR"; }
who_at() {
  kc -n "$JOBS_NS" exec "$1" -- buildctl --addr "$2" "${TLS[@]}" --timeout 5 debug workers -v 2>/dev/null \
    | awk '/worker.hostname/ {print $2; exit}'
}
# The request fails the way an unreachable daemon fails, not for another reason.
no_answer() {
  local out
  out=$(kc -n "$JOBS_NS" exec "$1" -- buildctl --addr "$ADDR" "${TLS[@]}" --timeout 5 debug workers -v 2>&1)
  ! printf '%s' "$out" | grep -q 'worker.hostname' \
    && printf '%s' "$out" | grep -qiE 'deadline exceeded|i/o timeout|connection refused|Unavailable'
}
has_answer() { [ -n "$(who "$1")" ]; }
has_daemon() { [ -n "$(daemon_on "$1")" ]; }

# build_at <client> <addr> <fixture> [buildctl build args...]
build_at() {
  local client=$1 addr=$2 fixture=$3; shift 3
  kc -n "$JOBS_NS" exec "$client" -- buildctl --addr "$addr" "${TLS[@]}" build \
    --frontend dockerfile.v0 --local "context=/f/$fixture" --local "dockerfile=/f/$fixture" \
    --progress plain "$@"
}
build() { local client=$1; shift; build_at "$client" "$ADDR" "$@"; }

# What a RUN step printed, not the step header: buildkit echoes the whole
# command in the header, so a plain grep would match `echo WORD` there.
printed() { grep -qE "^#[0-9]+ [0-9.]+ $2\$" "$1"; }
count_printed() { grep -cE "^#[0-9]+ [0-9.]+ $2\$" "$1"; }
# The line after the "RUN sleep 3 ..." step header says CACHED or not.
deps_cached() { grep -A1 'RUN sleep 3' "$1" | grep -q '^#[0-9]* CACHED$'; }

# Unshared cache records of the daemon at an IP, in bytes (what GC caps see).
# Fails (prints nothing) when du fails, so a check on it cannot pass on an error.
cache_bytes() {
  local out
  out=$(kc -n "$JOBS_NS" exec client-build -- buildctl --addr "tcp://$1:1234" "${TLS[@]}" du \
    --format '{{range .}}{{if not .Shared}}{{.Size}} {{end}}{{end}}' 2>/dev/null) || return 1
  printf '%s' "$out" | tr ' ' '\n' | awk '{s += $1} END {printf "%d", s}'
}

# kube-proxy applies PreferSameNode hints ~1-2 s after endpoints change
# (measured on kind: the first request after `helm --wait` went to another
# node). Cache-dependent scenarios first wait for three local answers in a row.
routed_locally() {
  local d; d=$(daemon_on "$BUILD_NODE")
  [ -n "$d" ] && [ "$(who client-build)" = "$d" ] && [ "$(who client-build)" = "$d" ] \
    && [ "$(who client-build)" = "$d" ]
}
settle() { eventually 15 routed_locally || fail "routing did not settle on $BUILD_NODE"; }

# Create (or reuse) a namespace owned by this script, with a PSA level.
ensure_ns() {
  local ns=$1 level=$2
  if kc get namespace "$ns" >/dev/null 2>&1; then
    [ "$(kc get namespace "$ns" -o jsonpath="{.metadata.labels.ci-accelerator\.io/e2e}")" = true ] \
      || die "namespace $ns exists and was not created by this script; refusing to use it"
  else
    kc create namespace "$ns" >/dev/null || die "create namespace $ns"
  fi
  kc label namespace "$ns" "$E2E_LABEL=true" "pod-security.kubernetes.io/enforce=$level" --overwrite >/dev/null
}

# certs <dir>: a fresh CA with server and client certificates for the release.
certs() {
  "$ROOT/scripts/buildkit-certs.sh" --name "$REL-buildkit" --namespace "$NS" --out "$1" >"$1.log" 2>&1 \
    || { cat "$1.log"; die "create certificates in $1"; }
}
# put_secret <namespace> <name> <dir>: (re)create a Secret from a cert dir.
put_secret() {
  kc -n "$1" delete secret "$2" --ignore-not-found >/dev/null
  kc -n "$1" create secret generic "$2" \
    --from-file="$3/tls.crt" --from-file="$3/tls.key" --from-file="$3/ca.crt" >/dev/null || die "create Secret $1/$2"
}

node_names() { kind get nodes --name "$CLUSTER" 2>/dev/null; }
remove_state() {
  local node
  for node in $(node_names); do docker exec "$node" rm -rf "$STATE_DIR" >/dev/null 2>&1 || true; done
}
create_state() {
  local node
  for node in $BUILD_NODES; do docker exec "$node" mkdir -p "$HOST_PATH" || die "mkdir $HOST_PATH on $node"; done
}

# The fleet hub and its namespace: its store and Secrets go with it, so a
# run never starts on an earlier run's hub.
remove_hub() {
  if hc status "$HUB_REL" -n "$HUB_NS" >/dev/null 2>&1; then
    hc uninstall "$HUB_REL" -n "$HUB_NS" --wait --timeout 3m >/dev/null 2>&1 || true
  fi
  if [ "$(kc get namespace "$HUB_NS" -o jsonpath="{.metadata.labels.ci-accelerator\.io/e2e}" 2>/dev/null)" = true ]; then
    kc delete namespace "$HUB_NS" --wait=true --timeout=180s >/dev/null 2>&1 || true
  fi
}

# Uninstall a previous run and wait until its daemons are gone, so their
# state dir is not deleted under running processes.
remove_release() {
  local r
  remove_hub
  if hc status gitlab-runner -n "$NS" >/dev/null 2>&1; then
    hc uninstall gitlab-runner -n "$NS" --wait --timeout 3m >/dev/null 2>&1 || true
  fi
  if hc status "$BOX_REL" -n "$BOX_NS" >/dev/null 2>&1; then
    hc uninstall "$BOX_REL" -n "$BOX_NS" --wait --timeout 5m >/dev/null 2>&1 || true
  fi
  if hc status "$COMP_REL" -n "$COMP_NS" >/dev/null 2>&1; then
    hc uninstall "$COMP_REL" -n "$COMP_NS" --wait --timeout 5m >/dev/null 2>&1 || true
  fi
  for r in "$UPG_REL" "$UPG_BK_REL"; do
    if hc status "$r" -n "$UPG_NS" >/dev/null 2>&1; then
      hc uninstall "$r" -n "$UPG_NS" --wait --timeout 5m >/dev/null 2>&1 || true
    fi
  done
  # The box's jobs namespaces belong to their releases; remove leftovers.
  if [ "$(kc get namespace "$BOX_JOBS_NS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/instance}' 2>/dev/null)" = "$BOX_REL" ]; then
    kc delete namespace "$BOX_JOBS_NS" --wait=true --timeout=180s >/dev/null 2>&1 || true
  fi
  if [ "$(kc get namespace "$UPG_JOBS_NS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/instance}' 2>/dev/null)" = "$UPG_REL" ]; then
    kc delete namespace "$UPG_JOBS_NS" --wait=true --timeout=180s >/dev/null 2>&1 || true
  fi
  if [ "$(kc get namespace "$COMP_JOBS_NS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/instance}' 2>/dev/null)" = "$COMP_REL" ]; then
    kc delete namespace "$COMP_JOBS_NS" --wait=true --timeout=180s >/dev/null 2>&1 || true
  fi
  for r in "$UPG_REL" "$UPG_BK_REL"; do
    kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$r,ci-accelerator.io/component=buildkit" \
      --ignore-not-found >/dev/null 2>&1 || true
  done
  for r in "$BOX_REL" "$COMP_REL"; do
    kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$r,ci-accelerator.io/component=buildkit" \
      --ignore-not-found >/dev/null 2>&1 || true
  done
  for r in "$REL" "$OTEL_REL"; do
    if hc status "$r" -n "$NS" >/dev/null 2>&1; then
      hc uninstall "$r" -n "$NS" --wait --timeout 5m >/dev/null 2>&1 || true
    fi
    kc -n "$NS" wait --for=delete pod -l "app.kubernetes.io/instance=$r" --timeout=300s >/dev/null 2>&1 || true
    # The CA key Secret outlives its Certificate (cert-manager does not
    # delete Secrets), in cert-manager's namespace.
    kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$r,ci-accelerator.io/component=buildkit" \
      --ignore-not-found >/dev/null 2>&1 || true
  done
}

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# cert-manager is a prerequisite of the chart, never part of it. Install the
# pinned version when the cluster has none; an existing one is used as is.
ensure_cert_manager() {
  # A working cert-manager is used as it is, whoever installed it. Only a
  # missing one is installed, or a release left broken by an earlier run is
  # repaired.
  if kc -n "$CM_NS" rollout status deploy/cert-manager-webhook --timeout=5s >/dev/null 2>&1; then
    info "cert-manager present: $(kc -n "$CM_NS" get deploy cert-manager -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  else
    local tgz=$LOGS/cert-manager-$CERT_MANAGER_VERSION.tgz
    helm pull oci://quay.io/jetstack/charts/cert-manager --version "$CERT_MANAGER_VERSION" -d "$LOGS" >/dev/null 2>&1 \
      || die "pull the cert-manager chart"
    echo "$CERT_MANAGER_SHA256  $tgz" | sha256 -c - >/dev/null 2>&1 || die "cert-manager chart checksum mismatch"
    hc upgrade --install cert-manager "$tgz" -n "$CM_NS" --create-namespace \
      -f "$ROOT/test/e2e/cert-manager-values.yaml" --wait --timeout 5m >"$LOGS/cert-manager.log" 2>&1 \
      || { cat "$LOGS/cert-manager.log"; die "install cert-manager"; }
    info "installed cert-manager $CERT_MANAGER_VERSION into $CM_NS (left there: a cluster-wide prerequisite)"
  fi
  kc -n "$CM_NS" rollout status deploy/cert-manager-webhook --timeout=180s >/dev/null || die "cert-manager webhook not ready"
}

collect_diagnostics() {
  {
    echo "### daemons"; kc -n "$NS" get ds,pods -o wide
    echo "### daemonset"; kc -n "$NS" describe ds "$REL-buildkit" | tail -40
    echo "### events"; kc -n "$NS" get events --sort-by=.lastTimestamp | tail -60
    echo "### logs"; kc -n "$NS" logs -l "app.kubernetes.io/instance=$REL" --tail=80 --prefix --all-containers
    echo "### clients"; kc -n "$JOBS_NS" get pods -o wide
    echo "### certificates"; kc get certificates,certificaterequests -A -l "app.kubernetes.io/instance=$REL" -o wide
    kc describe certificates -A -l "app.kubernetes.io/instance=$REL" | grep -A8 '^Events' 
  } >"$LOGS/diagnostics.txt" 2>&1
}

BG_PIDS=""
cleanup() {
  local pid
  for pid in $BG_PIDS; do kill "$pid" 2>/dev/null; done
  for pid in $BG_PIDS; do wait "$pid" 2>/dev/null; done
  [ -z "$FLEET_TMP" ] || rm -rf "$FLEET_TMP"
  if [ "$FAILED" != 0 ] || [ "$SETUP_FAILED" != 0 ]; then
    collect_diagnostics
    echo "logs and diagnostics: $LOGS (rerun with KEEP=1 to keep the cluster state)"
  fi
  if [ "$KEEP" = "1" ]; then
    echo; echo "KEEP=1: leaving namespaces $NS, $JOBS_NS, $OTHER_NS, $OBS_NS, $PSA_NS, $BOX_NS, $BOX_JOBS_NS, $HUB_NS, $COMP_NS, $COMP_JOBS_NS, $UPG_NS, $UPG_JOBS_NS (those that exist), the container $COMP_GL and $STATE_DIR on the nodes (make e2e-clean removes them)"
    return
  fi
  # Only the run that started GitLab (or make e2e-clean) removes it: another
  # run on the same Docker host may be using it.
  if [ -n "$COMP_GL_DIR" ] || [ "$MODE" = clean ]; then docker rm -f "$COMP_GL" >/dev/null 2>&1 || true; fi
  [ -z "$COMP_GL_DIR" ] || rm -rf "$COMP_GL_DIR"
  echo; echo "== [$(elapsed)] cleanup"
  remove_release
  echo "   release removed at $(elapsed)"
  local ns
  for ns in "$NS" "$JOBS_NS" "$PSA_NS" "$OTHER_NS" "$OBS_NS" "$BOX_NS" "$COMP_NS" "$UPG_NS"; do
    if [ "$(kc get namespace "$ns" -o jsonpath="{.metadata.labels.ci-accelerator\.io/e2e}" 2>/dev/null)" = true ]; then
      kc delete namespace "$ns" --wait=true --timeout=180s >/dev/null 2>&1 || true
    fi
  done
  remove_state
  echo "   cleanup done at $(elapsed)"
  if [ "$FAILED" = 0 ] && [ "$SETUP_FAILED" = 0 ] && [ "$OWN_LOGS" = 1 ]; then rm -rf "$LOGS"; fi
}

# One run at a time per cluster, the clean-up included: two runs share the
# e2e releases' names and the nodes' directories, and each one's cleanup
# removes the other's state. A lock whose process is gone (an interrupted
# run) is taken over.
LOCK=${TMPDIR:-/tmp}/ci-accelerator-e2e-$CLUSTER.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  other=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
    refuse "another e2e run (pid $other) uses kind cluster '$CLUSTER'; wait for it to end"
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" || refuse "cannot take the lock $LOCK"
fi
echo $$ >"$LOCK/pid"
finish() { cleanup; rm -rf "$LOCK"; }

if [ "$MODE" = clean ]; then
  KEEP=0
  trap finish EXIT
  exit 0
fi
trap finish EXIT

# --- setup -------------------------------------------------------------------

step "setup (context $CTX, image $IMAGE, scenarios: $SCENARIOS)"

BUILD_NODES=$(kc get nodes -l ci-accelerator.io/node-role=build -o jsonpath='{.items[*].metadata.name}')
BUILD_NODE=$(echo "$BUILD_NODES" | awk '{print $1}')
CP_NODE=$(kc get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')
[ "$(echo "$BUILD_NODES" | wc -w)" -ge 2 ] || die "need at least 2 build nodes (run make kind-up)"
[ -n "$CP_NODE" ] || die "no control-plane node found"
info "build nodes: $BUILD_NODES; client node: $BUILD_NODE; node without a daemon: $CP_NODE"

remove_release
remove_state
ensure_ns "$NS" privileged
ensure_ns "$JOBS_NS" baseline
create_state
ensure_cert_manager
# A CA for the existingSecret source, and an unrelated one whose client
# certificate must be refused.
certs "$LOGS/tls"
certs "$LOGS/rogue"

hc upgrade --install "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" \
  --wait --timeout 5m >"$LOGS/install.log" 2>&1 || { cat "$LOGS/install.log"; die "helm install"; }
info "release $REL installed (state in $HOST_PATH)"
eventually 30 quiet kc -n "$JOBS_NS" get secret "$CLIENT_SECRET" || die "cert-manager issued no client certificate into $JOBS_NS"

for spec in "client-build:$BUILD_NODE" "client-cp:$CP_NODE"; do
  name=${spec%%:*}; node=${spec#*:}
  kc -n "$JOBS_NS" delete pod "$name" --ignore-not-found --wait=true >/dev/null
  # The client certificate is mounted from a Secret, as in a runner job pod.
  kc -n "$JOBS_NS" run "$name" --image="$IMAGE" --restart=Never \
    --overrides="{\"spec\":{\"nodeName\":\"$node\",\"terminationGracePeriodSeconds\":0,
      \"containers\":[{\"name\":\"$name\",\"image\":\"$IMAGE\",\"command\":[\"sleep\",\"86400\"],
        \"volumeMounts\":[{\"name\":\"certs\",\"mountPath\":\"/certs\",\"readOnly\":true}]}],
      \"volumes\":[{\"name\":\"certs\",\"secret\":{\"secretName\":\"$CLIENT_SECRET\"}}]}}" >/dev/null
done
kc -n "$JOBS_NS" wait --for=condition=Ready pod/client-build pod/client-cp --timeout=120s >/dev/null \
  || die "client pods not ready"
for name in client-build client-cp; do
  kc -n "$JOBS_NS" cp "$FIXTURES" "$name:/f" || die "copy fixtures to $name"
done
kc -n "$JOBS_NS" cp "$LOGS/rogue/client" client-build:/rogue || die "copy the rogue client certificate"
kc -n "$JOBS_NS" cp "$LOGS/tls/client" client-build:/own || die "copy the existingSecret client certificate"
info "clients ready in namespace $JOBS_NS (PSA baseline)"
# Fail fast when the cluster itself is broken (DNS, kube-proxy, CNI): every
# scenario would otherwise time out one request at a time.
if ! eventually 30 has_answer client-build; then
  if quiet kc -n "$JOBS_NS" exec client-build -- buildctl --addr "$ADDR" --timeout 5 debug workers; then
    die "the daemons answer a plaintext client: they are not serving mutual TLS"
  fi
  last=$(kc -n "$JOBS_NS" exec client-build -- buildctl --addr "$ADDR" "${TLS[@]}" --timeout 5 debug workers 2>&1 | grep -v "command terminated" | tail -1)
  die "a client cannot reach the daemons through the Service: $last (a TLS error or a reset connection points at the certificates; a timeout at DNS or kube-proxy: kubectl -n kube-system get pods)"
fi
settle

SIGKILLED_POD=""

# --- scenarios ---------------------------------------------------------------

# For installs that test something other than TLS: a provided Secret, so no
# cert-manager objects are created (a namespace admin may not create them in
# cert-manager's namespace).
# (--set x={} would set [""]; combine with BASE_ARGS, not INSTALL_ARGS.)
NO_CM=(--set tls.source=existingSecret --set "tls.existingSecret=$OWN_SECRET" --set-json 'tls.client.namespaces=[]')

s_preflight() {
  step "preflight: installs that would end with zero daemons are refused"
  ensure_ns "$PSA_NS" baseline
  if hc install "$REL-psa" "$CHART" -n "$PSA_NS" "${NO_CM[@]}" >"$LOGS/psa.log" 2>&1; then
    fail "install into a baseline namespace succeeded"
    hc uninstall "$REL-psa" -n "$PSA_NS" >/dev/null 2>&1
  elif grep -q 'enforces Pod Security level "baseline"' "$LOGS/psa.log"; then
    pass "install into a PSA-baseline namespace refused with the fix in the message"
  else
    fail "install failed for another reason (see $LOGS/psa.log)"
  fi
  check "no release left behind" test -z "$(hc list -n "$PSA_NS" -q)"

  # --dry-run=server runs the lookups but creates nothing.
  if hc install "$REL-nonodes" "$CHART" -n "$NS" --dry-run=server "${INSTALL_ARGS[@]}" \
      --set 'global.buildNodes.selector.ci-accelerator\.io/node-role=none' >"$LOGS/nonodes.log" 2>&1; then
    fail "install with a selector no node matches succeeded"
  elif grep -q 'no node matches the build-node selector' "$LOGS/nonodes.log"; then
    pass "install with a selector no node matches refused"
  else
    fail "selector check failed for another reason (see $LOGS/nonodes.log)"
  fi

  # An installer that is admin of its namespace only: it may read its own
  # Namespace object (so the PSA check works), but not list Nodes.
  kc -n "$PSA_NS" create serviceaccount e2e-installer >/dev/null 2>&1
  kc -n "$PSA_NS" create rolebinding e2e-installer --clusterrole=admin \
    --serviceaccount="$PSA_NS:e2e-installer" >/dev/null 2>&1
  local ns_admin=(--kube-as-user "system:serviceaccount:$PSA_NS:e2e-installer" "${NO_CM[@]}")
  if hc install "$REL-ns" "$CHART" -n "$PSA_NS" --dry-run=server "${ns_admin[@]}" \
      --set preflight.buildNodes=false >"$LOGS/ns-admin-psa.log" 2>&1; then
    fail "namespace admin: PSA check did not refuse the baseline namespace"
  elif grep -q 'enforces Pod Security level "baseline"' "$LOGS/ns-admin-psa.log"; then
    pass "namespace admin: the PSA check works (own Namespace is readable)"
  else
    fail "namespace admin: PSA check failed for another reason (see $LOGS/ns-admin-psa.log)"
  fi
  if hc install "$REL-ns" "$CHART" -n "$PSA_NS" --dry-run=server "${ns_admin[@]}" \
      --set preflight.podSecurity=false >"$LOGS/ns-admin-nodes.log" 2>&1; then
    fail "namespace admin: listing nodes did not fail"
  elif grep -qi 'nodes is forbidden' "$LOGS/ns-admin-nodes.log"; then
    pass "namespace admin: the build-node check fails with Forbidden (needs cluster-wide node list)"
  else
    fail "namespace admin: node check failed for another reason (see $LOGS/ns-admin-nodes.log)"
  fi
  # The daemons' PriorityClass is cluster-scoped: a namespace admin cannot
  # create it and switches it off (or names an existing class).
  if hc install "$REL-ns" "$CHART" -n "$PSA_NS" --dry-run=server "${ns_admin[@]}" \
      --set preflight.podSecurity=false --set preflight.buildNodes=false >"$LOGS/ns-admin-priority.log" 2>&1; then
    fail "namespace admin: creating the PriorityClass was not refused"
  elif grep -qi 'priorityclasses.* is forbidden\|cannot create resource "priorityclasses"' "$LOGS/ns-admin-priority.log"; then
    pass "namespace admin: creating the PriorityClass is refused (cluster-scoped)"
  else
    fail "namespace admin: the install failed for another reason (see $LOGS/ns-admin-priority.log)"
  fi
  check "namespace admin: renders with both checks and the PriorityClass switched off" \
    quiet hc install "$REL-ns" "$CHART" -n "$PSA_NS" --dry-run=server "${ns_admin[@]}" \
      --set preflight.podSecurity=false --set preflight.buildNodes=false --set priorityClass.create=false
  kc delete namespace "$PSA_NS" --wait=false >/dev/null
}

# refused <desc> <log> <buildctl args...>: a call from client-build that the
# TLS layer must turn away. A timeout or a refused connection would also
# "fail", so the error has to be about TLS. With TLS 1.3 the server rejects a
# missing client certificate after the client has finished its handshake, so
# the client only sees the connection die on its first write (broken pipe,
# reset); that case is paired with a control that differs only by the
# certificate.
refused() {
  local desc=$1 log=$2; shift 2
  kc -n "$JOBS_NS" exec client-build -- buildctl --addr "$ADDR" --timeout 5 "$@" debug workers -v >"$log" 2>&1
  if grep -q 'worker.hostname' "$log"; then
    fail "$desc: the daemon answered"
  elif grep -qiE 'tls|x509|certificate|handshake|server preface|broken pipe|connection reset' "$log"; then
    pass "$desc ($(grep -oiE 'tls: [a-z ]+|x509: [a-z ]+|server preface[a-z :]*|broken pipe|connection reset by peer' "$log" | head -1))"
  else
    fail "$desc: failed, but not in TLS (see $log)"
  fi
}

s_tls() {
  step "tls: only clients with a certificate from the daemons' CA get in"
  # Positive control: without it the refusals below prove nothing.
  check "a client with a certificate from the CA is served" has_answer client-build
  refused "plaintext client refused" "$LOGS/tls-plain.log"
  check "control: the same flags plus the client certificate are served" \
    quiet kc -n "$JOBS_NS" exec client-build -- buildctl --addr "$ADDR" --timeout 5 \
      --tlscacert /certs/ca.crt --tlscert /certs/tls.crt --tlskey /certs/tls.key --tlsservername "$SVC_HOST" debug workers
  refused "client without a certificate refused" "$LOGS/tls-nocert.log" \
    --tlscacert /certs/ca.crt --tlsservername "$SVC_HOST"
  refused "client certificate from another CA refused" "$LOGS/tls-rogue.log" \
    --tlscacert /certs/ca.crt --tlscert /rogue/tls.crt --tlskey /rogue/tls.key --tlsservername "$SVC_HOST"
  # The client side checks the daemon too.
  refused "a client trusting another CA rejects the daemon" "$LOGS/tls-distrust.log" \
    --tlsdir /rogue --tlsservername "$SVC_HOST"
  refused "a name the server certificate does not cover is rejected" "$LOGS/tls-name.log" \
    --tlsdir /certs --tlsservername wrong.example
  next_id
  build client-build tls --opt "build-arg:BUST=$ID" --opt "build-arg:BUILDKIT_IMAGE=$IMAGE" >"$LOGS/tls-run.log" 2>&1
  check "a RUN step on the daemon builds" test $? = 0
  check "the RUN step reaches the daemon's port 1234" printed "$LOGS/tls-run.log" PORT_OPEN
  check "the RUN step cannot drive its own daemon without a certificate" printed "$LOGS/tls-run.log" DAEMON_REFUSED
  # `kubectl create secret tls` writes no ca.crt; the chart must say so
  # instead of leaving pods in ContainerCreating.
  kc -n "$NS" delete secret "$REL-noca" --ignore-not-found >/dev/null
  kc -n "$NS" create secret tls "$REL-noca" --cert "$LOGS/tls/server/tls.crt" --key "$LOGS/tls/server/tls.key" >/dev/null
  if hc install "$REL-noca" "$CHART" -n "$NS" --dry-run=server "${BASE_ARGS[@]}" "${NO_CM[@]}" \
      --set "tls.existingSecret=$REL-noca" >"$LOGS/tls-noca.log" 2>&1; then
    fail "install with a Secret from \`kubectl create secret tls\` succeeded"
  elif grep -q "has no ca.crt" "$LOGS/tls-noca.log"; then
    pass "install with a Secret without ca.crt refused with the fix in the message"
  else
    fail "Secret check failed for another reason (see $LOGS/tls-noca.log)"
  fi
  kc -n "$NS" delete secret "$REL-noca" >/dev/null
}

# pem <namespace> <secret> <key>: one PEM value of a Secret.
pem() { kc -n "$1" get secret "$2" -o jsonpath="{.data.${3//./\\.}}" | base64 -d; }
# lifetime_days <pem file> <days>: valid for (days - 1) more days, not days + 1.
lifetime_days() {
  openssl x509 -in "$1" -noout -checkend $(( ($2 - 1) * 86400 )) >/dev/null \
    && ! openssl x509 -in "$1" -noout -checkend $(( ($2 + 1) * 86400 )) >/dev/null
}

s_certmanager() {
  step "cert-manager: a dedicated CA, daemon and client certificates as specified"
  local spec ready d=$LOGS/issued
  for spec in "$CM_NS/$CA_NAME" "$NS/$REL-buildkit-tls" "$JOBS_NS/$CLIENT_SECRET"; do
    ready=$(kc -n "${spec%%/*}" get certificate "${spec#*/}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
    check "Certificate $spec is Ready" test "$ready" = True
  done
  # The API server prunes fields a CRD does not know: check they arrived.
  check "the daemon certificate keeps renewBeforePercentage 33" \
    test "$(kc -n "$NS" get certificate "$REL-buildkit-tls" -o jsonpath='{.spec.renewBeforePercentage}')" = 33
  check "the CA keeps its key on renewal (rotationPolicy Never)" \
    test "$(kc -n "$CM_NS" get certificate "$CA_NAME" -o jsonpath='{.spec.privateKey.rotationPolicy}')" = Never
  # What was actually issued.
  mkdir -p "$d"
  pem "$CM_NS" "$CA_NAME" tls.crt >"$d/ca.crt"
  pem "$NS" "$REL-buildkit-tls" tls.crt >"$d/server.crt"
  pem "$NS" "$REL-buildkit-tls" ca.crt >"$d/server-ca.crt"
  pem "$JOBS_NS" "$CLIENT_SECRET" tls.crt >"$d/client.crt"
  pem "$JOBS_NS" "$CLIENT_SECRET" ca.crt >"$d/client-ca.crt"
  check "daemon and client Secrets carry the release's own CA" \
    eval 'cmp -s "$d/ca.crt" "$d/server-ca.crt" && cmp -s "$d/ca.crt" "$d/client-ca.crt"'
  check "the CA is a CA, valid ~10 years" \
    eval 'openssl x509 -in "$d/ca.crt" -noout -text | grep -q "CA:TRUE" && lifetime_days "$d/ca.crt" 3650'
  openssl x509 -in "$d/server.crt" -noout -text >"$d/server.txt"
  openssl x509 -in "$d/client.crt" -noout -text >"$d/client.txt"
  check "daemon certificate: server auth only, ECDSA, covers $SVC_HOST" \
    eval 'grep -q "TLS Web Server Authentication" "$d/server.txt" && ! grep -q "Client Authentication" "$d/server.txt" \
      && grep -q "id-ecPublicKey" "$d/server.txt" && grep -q "DNS:$SVC_HOST," "$d/server.txt"'
  check "client certificate: client auth only" \
    eval 'grep -q "TLS Web Client Authentication" "$d/client.txt" && ! grep -q "Server Authentication" "$d/client.txt"'
  check "both valid ~1 year" eval 'lifetime_days "$d/server.crt" 365 && lifetime_days "$d/client.crt" 365'
  check "both chain to the CA" quiet openssl verify -CAfile "$d/ca.crt" "$d/server.crt" "$d/client.crt"
  # cert-manager is a prerequisite: rendering without its API must say how
  # to get it, also offline.
  if helm template "$REL" "$CHART" -n "$NS" >"$LOGS/no-cm.log" 2>&1; then
    fail "rendered without the cert-manager API"
  elif grep -q 'helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version' "$LOGS/no-cm.log"; then
    pass "rendering without the cert-manager API is refused with the install command"
  else
    fail "rendering without the cert-manager API failed for another reason (see $LOGS/no-cm.log)"
  fi
  check "offline rendering works with --api-versions cert-manager.io/v1" \
    quiet helm template "$REL" "$CHART" -n "$NS" --api-versions cert-manager.io/v1
}

s_existing() {
  step "existingSecret: the daemons switch to a provided Secret and its CA, and back"
  put_secret "$NS" "$OWN_SECRET" "$LOGS/tls/server"
  hc upgrade "$REL" "$CHART" -n "$NS" "${BASE_ARGS[@]}" "${NO_CM[@]}" \
    --wait --timeout 5m >"$LOGS/existing-up.log" 2>&1 || fail "upgrade to tls.source=existingSecret"
  kc -n "$NS" rollout status "ds/$REL-buildkit" --timeout=300s >/dev/null || fail "rollout to the provided Secret"
  own_served() {
    kc -n "$JOBS_NS" exec client-build -- buildctl --addr "$ADDR" --tlsdir /own --tlsservername "$SVC_HOST" \
      --timeout 5 debug workers -v 2>/dev/null | grep -q worker.hostname
  }
  check "a client of the provided CA is served" eventually 15 own_served
  # The cert-manager client certificate, trusting the new server: the daemon
  # itself must turn it away.
  refused "the cert-manager client certificate is refused after the switch" "$LOGS/existing-cm-client.log" \
    --tlscacert /own/ca.crt --tlscert /certs/tls.crt --tlskey /certs/tls.key --tlsservername "$SVC_HOST"
  hc upgrade "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" \
    --wait --timeout 5m >"$LOGS/existing-back.log" 2>&1 || fail "upgrade back to cert-manager"
  kc -n "$NS" rollout status "ds/$REL-buildkit" --timeout=300s >/dev/null || fail "rollout back to cert-manager"
  check "back on cert-manager, its client is served again" eventually 15 has_answer client-build
  settle
}

# pull_chart <name> <version> <sha256> [repo]: a pinned chart archive into $LOGS.
pull_chart() {
  local tgz=$LOGS/$1-$2.tgz
  [ -f "$tgz" ] || helm pull "$1" --repo "${4:-$VICTORIA_REPO}" --version "$2" -d "$LOGS" >/dev/null 2>&1 || return 1
  echo "$3  $tgz" | sha256 -c - >/dev/null 2>&1 || { echo "checksum mismatch for $tgz" >&2; return 1; }
  echo "$tgz"
}

s_netpol() {
  step "netpol: builds reach DNS and the internet, not the cluster; clients only from the jobs namespace"
  local target out k
  kc -n "$JOBS_NS" delete pod np-target --ignore-not-found --wait=true >/dev/null
  kc -n "$JOBS_NS" run np-target --image="$IMAGE" --restart=Never \
    --overrides="{\"spec\":{\"nodeName\":\"$BUILD_NODE\",\"terminationGracePeriodSeconds\":0}}" \
    --command -- sh -c 'while true; do echo ok | nc -l -p 8080; done' >/dev/null
  kc -n "$JOBS_NS" wait --for=condition=Ready pod/np-target --timeout=60s >/dev/null || { fail "target pod not ready"; return; }
  target=$(kc -n "$JOBS_NS" get pod np-target -o jsonpath='{.status.podIP}')
  # Positive control: the target answers a pod without a policy.
  check "control: the in-cluster target answers an unrestricted pod" \
    eventually 10 quiet kc -n "$JOBS_NS" exec client-build -- nc -z -w 3 "$target" 8080
  next_id
  build client-build netpol --opt "build-arg:BUST=$ID" --opt "build-arg:TARGET=$target" >"$LOGS/netpol.log" 2>&1
  check "the RUN step builds" test $? = 0
  check "a RUN step resolves cluster DNS" printed "$LOGS/netpol.log" DNS_OK
  check "a RUN step reaches the internet (registry-1.docker.io:443)" printed "$LOGS/netpol.log" WORLD_OK
  check "a RUN step cannot reach a pod in the cluster CIDRs" printed "$LOGS/netpol.log" CLUSTER_BLOCKED
  # Ingress: a pod with a valid client certificate in another namespace.
  ensure_ns "$OTHER_NS" baseline
  mkdir -p "$LOGS/outsider"
  for k in tls.crt tls.key ca.crt; do pem "$JOBS_NS" "$CLIENT_SECRET" "$k" >"$LOGS/outsider/$k"; done
  kc -n "$OTHER_NS" delete pod outsider --ignore-not-found --wait=true >/dev/null
  kc -n "$OTHER_NS" run outsider --image="$IMAGE" --restart=Never \
    --overrides="{\"spec\":{\"nodeName\":\"$BUILD_NODE\",\"terminationGracePeriodSeconds\":0}}" \
    --command -- sleep 3600 >/dev/null
  kc -n "$OTHER_NS" wait --for=condition=Ready pod/outsider --timeout=60s >/dev/null || { fail "outsider pod not ready"; return; }
  kc -n "$OTHER_NS" cp "$LOGS/outsider" outsider:/c >/dev/null || { fail "copy certificates to the outsider"; return; }
  out=$(kc -n "$OTHER_NS" exec outsider -- buildctl --addr "$ADDR" --tlsdir /c --tlsservername "$SVC_HOST" \
    --timeout 5 debug workers -v 2>&1)
  if printf '%s' "$out" | grep -q worker.hostname; then
    fail "a client in $OTHER_NS reached the daemons"
  elif printf '%s' "$out" | grep -qiE 'deadline exceeded|i/o timeout'; then
    pass "a client with a valid certificate in another namespace gets no connection"
  else
    fail "the outsider failed for another reason: $(printf '%s' "$out" | tail -1)"
  fi
  check "the same certificate works from the jobs namespace" has_answer client-build
  kc -n "$JOBS_NS" delete pod np-target --wait=false >/dev/null
}

s_otel() {
  step "otel: metrics and traces reach VictoriaMetrics and VictoriaTraces over OTLP"
  local vm vt vm_svc vt_svc tid sid series trace
  ensure_ns "$OBS_NS" baseline
  vm=$(pull_chart victoria-metrics-single "$VM_CHART_VERSION" "$VM_CHART_SHA256") || { fail "pull VictoriaMetrics chart"; return; }
  vt=$(pull_chart victoria-traces-single "$VT_CHART_VERSION" "$VT_CHART_SHA256") || { fail "pull VictoriaTraces chart"; return; }
  hc upgrade --install vm "$vm" -n "$OBS_NS" -f "$ROOT/test/e2e/victoria-metrics-values.yaml" \
    --wait --timeout 5m >"$LOGS/vm.log" 2>&1 || { fail "install VictoriaMetrics"; return; }
  hc upgrade --install vt "$vt" -n "$OBS_NS" -f "$ROOT/test/e2e/victoria-traces-values.yaml" \
    --wait --timeout 5m >"$LOGS/vt.log" 2>&1 || { fail "install VictoriaTraces"; return; }
  vm_svc=http://vm-victoria-metrics-single-server.$OBS_NS.svc:8428
  vt_svc=http://vt-vt-single-server.$OBS_NS.svc:10428
  # A second release with its own (emptyDir) state and exporters, without a
  # NetworkPolicy: the main release keeps its dead trace backend.
  hc upgrade --install "$OTEL_REL" "$CHART" -n "$NS" \
    --set "tls.client.namespaces={$JOBS_NS}" \
    --set "otel.metricsEndpoint=$vm_svc/opentelemetry/v1/metrics" \
    --set "otel.tracesEndpoint=$vt_svc/insert/opentelemetry/v1/traces" \
    --set otel.metricsIntervalSeconds=5 \
    --wait --timeout 5m >"$LOGS/otel-install.log" 2>&1 || { fail "install $OTEL_REL"; return; }
  eventually 30 quiet kc -n "$JOBS_NS" get secret "$OTEL_REL-buildkit-client" || { fail "no client certificate for $OTEL_REL"; return; }
  mkdir -p "$LOGS/otel-client"
  for k in tls.crt tls.key ca.crt; do pem "$JOBS_NS" "$OTEL_REL-buildkit-client" "$k" >"$LOGS/otel-client/$k"; done
  kc -n "$JOBS_NS" cp "$LOGS/otel-client" client-build:/otel >/dev/null || { fail "copy the $OTEL_REL client certificate"; return; }
  # A CI job's trace context, as the CI component will set it.
  tid=$(openssl rand -hex 16); sid=$(openssl rand -hex 8)
  next_id
  kc -n "$JOBS_NS" exec client-build -- env "TRACEPARENT=00-$tid-$sid-01" \
    "OTEL_RESOURCE_ATTRIBUTES=ci.pipeline.id=e2e-pipeline,ci.job.id=e2e-job" \
    buildctl --addr "tcp://$OTEL_REL-buildkit.$NS.svc:1234" --tlsdir /otel --tlsservername "$OTEL_REL-buildkit.$NS.svc" \
    build --frontend dockerfile.v0 --local context=/f/cache --local dockerfile=/f/cache \
    --opt "build-arg:BUST=$ID" --progress plain >"$LOGS/otel-build.log" 2>&1
  check "a build on the exporting daemons succeeds" test $? = 0
  series_ok() {
    series=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- \
      "$vm_svc/api/v1/series?match%5B%5D=%7B__name__%3D%22buildkit.builds%22%7D" 2>/dev/null)
    printf '%s' "$series" | grep -q "\"k8s.pod.name\":\"$OTEL_REL-buildkit-"
  }
  check "buildkit.builds arrives, labelled with the daemon pod" eventually 30 series_ok
  check "the series carries the node and namespace" \
    eval 'printf "%s" "$series" | grep -q "\"k8s.node.name\":\"" && printf "%s" "$series" | grep -q "\"k8s.namespace.name\":\"$NS\""'
  trace_ok() {
    trace=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "$vt_svc/select/jaeger/api/traces/$tid" 2>/dev/null)
    printf '%s' "$trace" | grep -q '"serviceName":"buildkitd"'
  }
  check "the build's trace holds daemon spans" eventually 30 trace_ok
  printf '%s' "$trace" >"$LOGS/otel-trace.json"
  check "buildctl spans hang under the CI job's span, with its attributes" \
    python3 - "$LOGS/otel-trace.json" "$sid" "$OTEL_REL-buildkit-" <<'PY'
import json, sys
path, parent, pod_prefix = sys.argv[1:4]
t = json.load(open(path))["data"][0]
procs = t["processes"]
def tags(p): return {x["key"]: x["value"] for x in procs[p].get("tags", [])}
# Spans whose parent is the CI job's span: buildctl's, with the job's attributes.
roots = [s for s in t["spans"] if any(r["spanID"] == parent for r in s.get("references", []))]
ok = bool(roots) and all(procs[s["processID"]]["serviceName"] == "buildctl"
                         and tags(s["processID"]).get("ci.job.id") == "e2e-job" for s in roots)
# Daemon spans name their pod.
daemon = [p for p in procs if procs[p]["serviceName"] == "buildkitd"]
ok = ok and bool(daemon) and all(tags(p).get("k8s.pod.name", "").startswith(pod_prefix) for p in daemon)
sys.exit(0 if ok else 1)
PY
  hc uninstall "$OTEL_REL" -n "$NS" --wait --timeout 5m >/dev/null 2>&1 || true
  kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$OTEL_REL,ci-accelerator.io/component=buildkit" --ignore-not-found >/dev/null 2>&1
}

# fake_gitlab <method> <path> [json]: call the stand-in GitLab from a client.
fake_gitlab() {
  if [ "$1" = POST ]; then
    kc -n "$JOBS_NS" exec client-build -- wget -qO- --header 'Content-Type: application/json' \
      --post-data "$3" "http://fake-gitlab.$NS.svc$2"
  else
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://fake-gitlab.$NS.svc$2"
  fi
}

# run_job <name> [jobs namespace]: queue the e2e CI job, wait for it, keep its
# pod spec and trace in $LOGS/job-<name>.{pod.json,trace,state}.
run_job() {
  local name=$1 jobs_ns=${2:-$JOBS_NS} id state i pod_seen=0
  id=$(fake_gitlab POST /e2e/jobs "$JOB_SPEC" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])') \
    || { fail "queue job $name"; return 1; }
  for i in $(seq 1 120); do
    if [ "$pod_seen" = 0 ]; then
      kc -n "$jobs_ns" get pods -l ci-accelerator.io/component=ci-job -o json >"$LOGS/job-$name.pod.json" 2>/dev/null
      grep -q '"nodeName"' "$LOGS/job-$name.pod.json" && pod_seen=1
    fi
    fake_gitlab GET "/e2e/jobs/$id" >"$LOGS/job-$name.json" 2>/dev/null
    state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$LOGS/job-$name.json" 2>/dev/null)
    case "$state" in success|failed) break ;; esac
    sleep 2
  done
  # The trace as plain lines: without colour codes, carriage returns and
  # the runner's "<timestamp> <stream><O|E>[+] " prefix.
  python3 -c 'import json,re,sys
t = re.sub(r"\x1b\[[0-9;]*[A-Za-z]|\r", "", json.load(open(sys.argv[1]))["trace"])
print("\n".join(re.sub(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z [0-9]+[OE]\+? ?", "", l) for l in t.split("\n")))' \
    "$LOGS/job-$name.json" >"$LOGS/job-$name.trace" 2>/dev/null
  echo "${state:-unknown}" >"$LOGS/job-$name.state"
}

# expected_traceparent <gitlab url> <pipeline id> <job id>: what the runner's
# pre_build_script exports: one trace per job, trace-id = scheme 01, 3 bytes
# from the GitLab URL, the pipeline and job ids (6 bytes each); span-id =
# the job id.
expected_traceparent() {
  printf '00-01%s%012x%012x-%016x-01' "$(printf '%s' "$1" | sha256 | cut -c1-6)" "$2" "$3" "$3"
}

# trace_jobs <trace blob file>: "<trace ids> | <ci.job.id values>" of a
# BuildKit history trace (a stream of JSON span stubs).
trace_jobs() {
  python3 - "$1" <<'PY'
import json, sys
txt = open(sys.argv[1]).read(); dec = json.JSONDecoder(); i = 0; tids = set(); jobs = set()
while i < len(txt):
    while i < len(txt) and txt[i].isspace():
        i += 1
    if i >= len(txt):
        break
    s, i = dec.raw_decode(txt, i)
    tids.add(s["SpanContext"]["TraceID"])
    for a in s.get("Resource") or []:
        if a.get("Key") == "ci.job.id":
            jobs.add(str(a["Value"]["Value"]))
print(",".join(sorted(tids)), "|", ",".join(sorted(jobs)))
PY
}
# job_id <name>: the GitLab job id of a run_job result.
job_id() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$LOGS/job-$1.json" 2>/dev/null; }

# job_printed <name> <regex>: a whole output line of the job. The runner also
# echoes every script line, so a plain grep would match the command itself.
job_printed() { grep -qE "^$2\$" "$LOGS/job-$1.trace"; }

# ensure_fake_gitlab <runner namespace>: the stand-in GitLab API in $NS and a
# runner token Secret in the runner's namespace.
ensure_fake_gitlab() {
  kc -n "$NS" create configmap fake-gitlab --from-file="$ROOT/test/e2e/fake-gitlab/server.py" \
    --dry-run=client -o yaml | kc apply -f - >/dev/null
  kc -n "$NS" apply -f - >/dev/null <<EOF_FAKE
apiVersion: v1
kind: Pod
metadata: {name: fake-gitlab, labels: {app: fake-gitlab}}
spec:
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  containers:
    - name: api
      image: $PYTHON_IMAGE
      command: [python3, -u, /app/server.py]
      ports: [{containerPort: 8080}]
      volumeMounts: [{name: app, mountPath: /app}]
      readinessProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 2}
  volumes: [{name: app, configMap: {name: fake-gitlab}}]
---
apiVersion: v1
kind: Service
metadata: {name: fake-gitlab}
spec:
  selector: {app: fake-gitlab}
  ports: [{port: 80, targetPort: 8080}]
EOF_FAKE
  kc -n "$NS" wait --for=condition=Ready pod/fake-gitlab --timeout=120s >/dev/null || { fail "fake GitLab not ready"; return 1; }
  kc -n "$1" create secret generic gitlab-runner-token --from-literal=runner-token=glrt-e2e-not-a-real-token \
    --from-literal=runner-registration-token= --dry-run=client -o yaml | kc apply -f - >/dev/null
}

# The e2e CI job: what the CI component will do, plus evidence for the checks.
job_spec() {
  python3 - "$IMAGE" "${1:-1000}" <<'PY'
import json, sys
print(json.dumps({"image": sys.argv[1], "pipeline_id": int(sys.argv[2]), "script": [
    'env | grep "^BUILDKIT_" | sort',
    'echo "TRACEPARENT=${TRACEPARENT:-unset}"',
    'ls "$BUILDKIT_TLS_DIR"',
    'if [ -e /var/run/secrets/kubernetes.io/serviceaccount/token ]; then echo SA_TOKEN_PRESENT; else echo NO_SA_TOKEN; fi',
    'mkdir -p ctx && echo "FROM alpine:3.22" > ctx/Dockerfile && echo "RUN sleep 2 && echo deps > /deps" >> ctx/Dockerfile',
    'echo "ARG BUST" >> ctx/Dockerfile && echo "RUN echo bust=\\$BUST" >> ctx/Dockerfile',
    'buildctl --addr "$BUILDKIT_REMOTE_ADDR" --tlsdir "$BUILDKIT_TLS_DIR" debug workers -v | grep worker.hostname',
    'buildctl --addr "$BUILDKIT_REMOTE_ADDR" --tlsdir "$BUILDKIT_TLS_DIR" build --frontend dockerfile.v0 --local context=ctx --local dockerfile=ctx --opt build-arg:BUST=$CI_JOB_ID --progress plain',
]}))
PY
}

s_runner() {
  step "runner: a real gitlab-runner with integrations/gitlab-runner sends CI jobs to the daemons"
  local chart frag pod node daemon_node arch tp
  ensure_fake_gitlab "$NS" || return
  # The fragment as a user would adapt it: the names marked ADJUST.
  frag=$LOGS/runner-fragment.yaml
  # e2e only: every job on one build node, so the second job meets the
  # daemon whose cache the first one filled (the cache is per daemon).
  arch=$(kc get node "$BUILD_NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')
  sed -e "s|ci-accelerator-router.ci-accelerator.svc|$SVC_HOST|" \
      -e "s|\"kubernetes.io/arch\" = \"amd64\"|\"kubernetes.io/arch\" = \"$arch\"|" \
      -e "s|ci-accelerator-buildkit-client|$CLIENT_SECRET|" \
      -e "s|^\( *\)\"ci-accelerator.io/node-role\" = \"build\"|&\\
\1\"kubernetes.io/hostname\" = \"$BUILD_NODE\"|" \
      "${E2E_RUNNER_FRAGMENT:-$ROOT/integrations/gitlab-runner/values.yaml}" >"$frag"
  check "the fragment's ADJUST names were all replaced" \
    eval '! grep -Eq "ci-accelerator-(buildkit|router)" "$frag"'
  chart=$(pull_chart gitlab-runner "$RUNNER_CHART_VERSION" "$RUNNER_CHART_SHA256" "$RUNNER_REPO") \
    || { fail "pull the gitlab-runner chart"; return; }
  hc upgrade --install gitlab-runner "$chart" -n "$NS" -f "$frag" -f "$ROOT/test/e2e/runner-values.yaml" \
    --set "gitlabUrl=http://fake-gitlab.$NS.svc/" --set runners.secret=gitlab-runner-token \
    --set "runners.jobNamespace=$JOBS_NS" --wait --timeout 5m >"$LOGS/runner-install.log" 2>&1 \
    || { fail "install gitlab-runner (see $LOGS/runner-install.log)"; return; }
  pass "the official chart with the fragment registers and gets ready"
  check "gitlab-runner lint accepts the generated config.toml" \
    quiet kc -n "$NS" exec deploy/gitlab-runner -- gitlab-runner lint -c /home/gitlab-runner/.gitlab-runner/config.toml
  # Both jobs belong to pipeline 777; neither sets anything about tracing.
  JOB_SPEC=$(job_spec 777)
  run_job first
  check "the first job succeeds" test "$(cat "$LOGS/job-first.state")" = success
  pod=$LOGS/job-first.pod.json
  check "the job pod runs in $JOBS_NS (PSA baseline)" grep -q "\"namespace\": \"$JOBS_NS\"" "$pod"
  node=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["items"][0]["spec"]["nodeName"])' "$pod" 2>/dev/null)
  check "the job pod landed on a build node (${node:-none})" \
    eval 'case " $BUILD_NODES " in *" $node "*) true ;; *) false ;; esac'
  check "the job gets BUILDKIT_REMOTE_ADDR for the daemons" job_printed first "BUILDKIT_REMOTE_ADDR=tcp://$SVC_HOST:1234"
  check "the job gets BUILDKIT_TLS_DIR" job_printed first "BUILDKIT_TLS_DIR=/certs"
  check "the client certificate is mounted at BUILDKIT_TLS_DIR" \
    eval 'job_printed first ca.crt && job_printed first tls.crt && job_printed first tls.key'
  check "no Kubernetes API token in the job pod" job_printed first NO_SA_TOKEN
  # The runner's pre_build_script puts every job into its pipeline's trace.
  tp=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 777 "$(job_id first)")
  check "the runner sets TRACEPARENT from the pipeline and job ids ($tp)" job_printed first "TRACEPARENT=$tp"
  check "the job pod carries its pipeline id" grep -q '"ci-accelerator.io/pipeline-id": "777"' "$pod"
  check "the job pod has its job's URL, without the job token" python3 -c '
import json, sys
u = json.load(open(sys.argv[1]))["items"][0]["metadata"]["annotations"]["job.runner.gitlab.com/url"]
sys.exit(0 if u.startswith("http://fake-gitlab.") and u.endswith("/e2e/project/-/jobs/%s" % sys.argv[2]) and "token" not in u else "url %r" % u)' "$pod" "$(job_id first)"
  check "the job pod carries the job data from GitLab's variables" python3 -c '
import json, sys
a = json.load(open(sys.argv[1]))["items"][0]["metadata"]["annotations"]
want = {"pipeline-source": "push", "pipeline-created-at": "2026-10-20T10:00:00Z", "project-path": "e2e/project",
        "job-stage": "build", "job-started-at": "2026-10-20T10:00:05Z", "commit-author": "E2E Author <e2e@example.com>",
        "commit-title": "e2e: \"quoted\" $CI_JOB_ID ${CI_PIPELINE_ID}", "merge-request-iid": ""}
bad = {k: a.get("ci-accelerator.io/" + k) for k, v in want.items() if a.get("ci-accelerator.io/" + k) != v}
sys.exit("unexpected: %r" % bad if bad else 0)' "$pod"
  check "the build container asks for the small tier (50m CPU)" \
    eval 'python3 -c "import json,sys; c=[x for x in json.load(open(sys.argv[1]))[\"items\"][0][\"spec\"][\"containers\"] if x[\"name\"]==\"build\"][0]; sys.exit(0 if c[\"resources\"][\"requests\"][\"cpu\"]==\"50m\" else 1)" "$pod"'
  daemon_node=$(kc -n "$NS" get pod "$(grep -o 'worker.hostname: *[^ ]*' "$LOGS/job-first.trace" | head -1 | awk '{print $2}')" \
    -o jsonpath='{.spec.nodeName}' 2>/dev/null)
  check "the daemon that answered runs on the job's node (${daemon_node:-?})" test -n "$node" -a "$daemon_node" = "$node"
  check "the first job's dependency step ran (cold baseline)" \
    eval '! grep -A1 "^#[0-9]* \[.*RUN sleep 2" "$LOGS/job-first.trace" | grep -q "CACHED"'
  run_job second
  check "the second job succeeds" test "$(cat "$LOGS/job-second.state")" = success
  check "the second job's dependency step is CACHED" \
    eval 'grep -A1 "^#[0-9]* \[.*RUN sleep 2" "$LOGS/job-second.trace" | grep -q "^#[0-9]* CACHED$"'
  # The hook as the runner got it, run by two concurrent jobs of one
  # pipeline whose builds share steps on one daemon. BuildKit attaches to a
  # build record every span of the record's trace id, so with one trace per
  # pipeline each record carried both jobs; with one per job it must not.
  local hook d ip j rec jt
  hook=$LOGS/runner-hook.sh
  kc -n "$NS" exec deploy/gitlab-runner -- cat /configmaps/config.template.toml 2>/dev/null \
    | awk "/pre_build_script = '''/ {on = 1; next} on && /^ *'''/ {exit} on {sub(/^ +/, \"\"); print}" >"$hook"
  check "the runner's config has the pre_build_script" grep -q TRACEPARENT "$hook"
  d=$(daemon_on "$BUILD_NODE"); ip=$(pod_ip "$d")
  kc -n "$JOBS_NS" cp "$hook" client-build:/hook.sh || fail "copy the hook to the client"
  next_id
  for j in 4201 4202; do
    kc -n "$JOBS_NS" exec client-build -- sh -c "export CI_PIPELINE_ID=4200 CI_JOB_ID=$j CI_PROJECT_PATH=e2e/jobtrace
      . /hook.sh
      exec buildctl --addr tcp://$ip:1234 ${TLS[*]} build --frontend dockerfile.v0 --local context=/f/dedup \
        --local dockerfile=/f/dedup --opt target=main --opt build-arg:SEED=jt-$ID --opt build-arg:WHO=jt-$j-$ID --progress plain" \
      >"$LOGS/jobtrace-$j.log" 2>&1 &
  done
  wait
  # The trace is attached to a record a few seconds after it completes.
  rec_trace() {
    kc -n "$JOBS_NS" exec client-build -- buildctl --addr "tcp://$ip:1234" "${TLS[@]}" debug histories \
      --format '{{index .Record.FrontendAttrs "build-arg:WHO"}} {{if .Record.Trace}}{{.Record.Trace.Digest}}{{end}}' 2>/dev/null \
      | awk -v w="jt-$1-$ID" '$1 == w && NF == 2 {print $2}'
  }
  for j in 4201 4202; do
    if ! eventually 30 eval '[ -n "$(rec_trace $j)" ]'; then
      fail "job $j: its build record has no trace"; continue
    fi
    kc -n "$JOBS_NS" exec client-build -- buildctl --addr "tcp://$ip:1234" "${TLS[@]}" debug get "$(rec_trace $j)" \
      >"$LOGS/jobtrace-$j.trace.json" 2>/dev/null
    jt=$(trace_jobs "$LOGS/jobtrace-$j.trace.json")
    rec=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 4200 "$j" | cut -d- -f2)
    # The client's spans (with ci.job.id) are in the record only if buildctl
    # flushes them within 3 s of the build's end; the trace id always is.
    check "job $j of pipeline 4200: its build record has its own trace ($rec) and no other job's spans ($jt)" \
      eval 'case "$jt" in "$rec | $j" | "$rec | ") true ;; *) false ;; esac'
  done
  # The stand-in GitLab stays for the box scenario; cleanup removes it.
  hc uninstall gitlab-runner -n "$NS" --wait --timeout 3m >/dev/null 2>&1 || true
}

# box_disk: the daemons run with their own PriorityClass (evicted after
# CI jobs under node pressure) and a disk probe whose numbers reach the
# console's Nodes page.
# box_live: a CI job whose build runs for a minute, passing its TRACEPARENT
# as the CI component does: while the step runs, the job's page shows the
# build live (its running step and that step's last lines, asking for
# itself every 2 s); once the build is stored the page is the build's.
box_live() {
  local spec id inst page=$LOGS/box-live-page.html i seen=0 state
  spec=$(python3 - "$IMAGE" <<'PY'
import json, sys
print(json.dumps({"image": sys.argv[1], "pipeline_id": 779, "script": [
    'mkdir -p ctx && echo "FROM alpine:3.22" > ctx/Dockerfile && echo "ARG BUST" >> ctx/Dockerfile',
    'echo "RUN echo bust=\\$BUST && for i in \\$(seq 1 60); do echo live-line-\\$i; sleep 1; done" >> ctx/Dockerfile',
    'buildctl --addr "$BUILDKIT_REMOTE_ADDR" --tlsdir "$BUILDKIT_TLS_DIR" build --frontend dockerfile.v0 --local context=ctx --local dockerfile=ctx --opt "ci-accelerator.io/traceparent=$TRACEPARENT" --opt build-arg:BUST=$CI_JOB_ID --progress plain',
]}))
PY
)
  id=$(fake_gitlab POST /e2e/jobs "$spec" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])') \
    || { fail "queue the live job"; return; }
  inst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 779 "$id" | cut -c6-11)
  for i in $(seq 1 60); do
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/jobs/$inst/$id" 2>/dev/null >"$page"
    if grep -q 'class="verdict live"' "$page" && grep -q 'class="lstep st-running"' "$page" &&
      grep -Eq '</span>  live-line-[0-9]+$' "$page" && grep -q 'data-refresh-every="2"' "$page"; then
      seen=1; break
    fi
    sleep 2
  done
  if [ "$seen" = 1 ]; then pass "a running build shows live on its job's page: the running step and its last lines"
  else fail "the running build never showed live on its job's page (see $page)"; fi
  for i in $(seq 1 60); do
    state=$(fake_gitlab GET "/e2e/jobs/$id" | python3 -c 'import json,sys; print(json.load(sys.stdin)["state"])' 2>/dev/null)
    case "$state" in success|failed) break ;; esac
    sleep 2
  done
  check "the live job succeeds" test "$state" = success
  # The step's output is on the step's page (the build page links it).
  box_live_done() {
    local step
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/jobs/$inst/$id" 2>/dev/null >"$page"
    ! grep -q 'class="verdict live"' "$page" && grep -q 'class="dl step st-built' "$page" || return 1
    step=$(grep -o 'href="/builds/[0-9]*/steps/[0-9]*"' "$page" | head -1 | cut -d'"' -f2)
    [ -n "$step" ] && kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080$step" 2>/dev/null \
      | grep -q 'live-line-60'
  }
  check "once BuildKit completes it, the job's page is the build's, with the step's whole output" eventually 90 box_live_done
}

box_disk() {
  local pc="$BOX_NS-$BOX_REL-buildkit" sel="app.kubernetes.io/instance=$BOX_REL,ci-accelerator.io/component=buildkit" n
  check "the daemons' PriorityClass is above CI jobs and never preempts them" \
    [ "$(kc get priorityclass "$pc" -o jsonpath='{.value} {.preemptionPolicy}' 2>/dev/null)" = "1000000 Never" ]
  check "every daemon pod runs with that priority" \
    [ -z "$(kc -n "$BOX_NS" get pods -l "$sel" -o jsonpath='{range .items[*]}{.spec.priority}{"\n"}{end}' | grep -v '^1000000$')" ]
  n=$(kc -n "$BOX_NS" get pods -l "$sel" -o name | wc -l | tr -d ' ')
  check "every daemon pod's disk probe is ready" \
    [ "$(kc -n "$BOX_NS" get pods -l "$sel" -o jsonpath='{range .items[*].status.containerStatuses[?(@.name=="disk-probe")]}{.ready}{"\n"}{end}' | grep -c '^true$')" = "$n" ]
  # The table shows each daemon's disk; a daemon's own page its figures.
  box_nodes_disk() {
    local web="http://$BOX_REL-web.$BOX_NS.svc:8080" node
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$web/nodes" 2>/dev/null >"$LOGS/box-nodes.html"
    [ "$(grep -o 'aria-label="Disk: ' "$LOGS/box-nodes.html" | wc -l | tr -d ' ')" = "$n" ] || return 1
    node=$(grep -o 'href="/nodes/[^"?]*"' "$LOGS/box-nodes.html" | head -n 1 | cut -d'"' -f2)
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$web$node" 2>/dev/null >"$LOGS/box-node.html"
    grep -q 'Available to pods' "$LOGS/box-node.html" && grep -q 'class="pad ndisk"' "$LOGS/box-node.html"
  }
  # The console reads each daemon once a minute.
  check "the Nodes page shows every daemon's disk" eventually 150 box_nodes_disk
  # The same probe reports the node's and the pod's CPU and memory from
  # /proc and the pod's cgroup (found by the pod's UID under the host's
  # cgroup filesystem): the table draws each daemon's last hour, a
  # daemon's page splits the node into the daemon's pod and the rest.
  box_probe_load() {
    local pod
    pod=$(kc -n "$BOX_NS" get pods -l "$sel" -o jsonpath='{.items[0].metadata.name}')
    kc -n "$BOX_NS" exec "$pod" -c buildkitd -- wget -qO- "http://127.0.0.1:9180/load" >"$LOGS/box-load.json" 2>/dev/null || return 1
    python3 - "$LOGS/box-load.json" <<'PY'
import json, sys
l = json.load(open(sys.argv[1]))
ok = l["cores"] > 0 and l["memTotalBytes"] > 1 << 28 and 0 <= l["node"]["cpuCores"] <= l["cores"] and l["node"]["memBytes"] > 0
# The pod's cgroup was found: the daemon holds memory (its own process at least).
ok = ok and l["pod"]["memBytes"] > 1 << 20 and len(l["series"]) >= 2
# podMemLimitBytes is left out when the daemon has no memory limit.
print(json.dumps({k: l.get(k) for k in ("cores", "memTotalBytes", "node", "pod", "podMemLimitBytes")}, default=str), "samples", len(l["series"]))
sys.exit(0 if ok else 1)
PY
  }
  check "the disk probe reports the node's and the daemon pod's CPU and memory" eventually 60 box_probe_load
  box_nodes_load() {
    local web="http://$BOX_REL-web.$BOX_NS.svc:8080" node
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$web/nodes" 2>/dev/null >"$LOGS/box-nodes-load.html"
    [ "$(grep -o 'class="spark"' "$LOGS/box-nodes-load.html" | wc -l | tr -d ' ')" = "$n" ] || return 1
    node=$(grep -o 'href="/nodes/[^"?]*"' "$LOGS/box-nodes-load.html" | head -n 1 | cut -d'"' -f2)
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$web$node" 2>/dev/null >"$LOGS/box-node-load.html"
    grep -q 'id="ldT">Load</h2>' "$LOGS/box-node-load.html" && grep -q 'cores · daemon <b>' "$LOGS/box-node-load.html" &&
      grep -q 'class="ch load"' "$LOGS/box-node-load.html" && grep -q 'title="BuildKit daemon: ' "$LOGS/box-node-load.html"
  }
  check "the Nodes page draws every daemon's last hour; a daemon's page splits the node into its pod and the rest" eventually 150 box_nodes_load
}

# e2e_image <scenario>: builds the tree's ci-accelerator:$IMG_TAG image and
# loads it into kind, once per run (box and upgrade both use it).
E2E_IMAGE_BUILT=
e2e_image() {
  [ -n "$E2E_IMAGE_BUILT" ] && return 0
  make -C "$ROOT" image LOCAL_IMAGE="ci-accelerator:$IMG_TAG" >"$LOGS/$1-image.log" 2>&1 \
    || { fail "build the ci-accelerator image (see $LOGS/$1-image.log)"; return 1; }
  E2E_IMAGE_BUILT=1
}

# box_speedup: a job whose Dockerfile installs packages without a cache
# mount gets a speed-up (the build page's card, the Dockerfile tab, the
# step's panel and the API, with a fragment naming apk's cache); the same
# install with the right mount gets none.
box_speedup() {
  local id fixed inst page=$LOGS/box-speedup-page.html
  speedup_job() { # <pipeline> <RUN line>
    python3 - "$IMAGE" "$1" "$2" <<'PY'
import json, sys
print(json.dumps({"image": sys.argv[1], "pipeline_id": int(sys.argv[2]), "script": [
    'mkdir -p ctx && echo "FROM alpine:3.22" > ctx/Dockerfile && echo "ARG BUST" >> ctx/Dockerfile',
    "echo '%s' >> ctx/Dockerfile" % sys.argv[3],
    'buildctl --addr "$BUILDKIT_REMOTE_ADDR" --tlsdir "$BUILDKIT_TLS_DIR" build --frontend dockerfile.v0 --local context=ctx --local dockerfile=ctx --opt build-arg:BUST=$CI_JOB_ID --progress plain',
]}))
PY
  }
  JOB_SPEC=$(speedup_job 780 'RUN apk add --no-cache jq') run_job box-speedup "$BOX_JOBS_NS"
  JOB_SPEC=$(speedup_job 781 'RUN --mount=type=cache,target=/etc/apk/cache,sharing=locked apk add jq') run_job box-speedup-fixed "$BOX_JOBS_NS"
  check "the jobs that install with apk succeed" eval 'test "$(cat "$LOGS/job-box-speedup.state")" = success && test "$(cat "$LOGS/job-box-speedup-fixed.state")" = success'
  id=$(job_id box-speedup) fixed=$(job_id box-speedup-fixed)
  inst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 780 "$id" | cut -c6-11)
  box_speedup_api() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=50" \
      2>/dev/null >"$LOGS/box-speedup.json"
    python3 -c 'import json,sys
bs = json.load(open(sys.argv[1]))["builds"]
b = [x for x in bs if x.get("job") == int(sys.argv[2])]
f = [x for x in bs if x.get("job") == int(sys.argv[3])]
if not b or not f: sys.exit(1)
h = b[0].get("hints") or []
ok = len(h) == 1 and h[0]["managers"][0]["manager"] == "apk" and h[0]["managers"][0]["problems"][0]["kind"] == "missing" \
    and "target=/etc/apk/cache,sharing=locked" in h[0]["fragment"] and "--no-cache" not in h[0]["fragment"] and h[0]["runs"] >= 1
sys.exit(0 if ok and not f[0].get("hints") else 2)' "$LOGS/box-speedup.json" "$id" "$fixed"
  }
  check "the API lists the apk step's speed-up with its fragment, and none for the build with the right mount" eventually 60 box_speedup_api
  box_speedup_page() {
    local step
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/jobs/$inst/$id" 2>/dev/null >"$page"
    grep -q 'Speed-ups for this Dockerfile' "$page" && grep -q 'Add a cache mount for apk' "$page" &&
      grep -q 'class="spmk" href="#speedup-1"' "$page" && grep -q 'aside class="dfnotes"' "$page" || return 1
    step=$(grep -o 'href="/builds/[0-9]*/steps/[0-9]*#speed" data-step="[0-9]*" data-dtab-open="speed"' "$page" | head -1 | cut -d'"' -f2 | cut -d'#' -f1)
    [ -n "$step" ] || return 1
    # The panel is kept for the logs: in CI it once came back without the
    # speed-up while the page had it.
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080$step?part=panel" 2>/dev/null >"$LOGS/box-speedup-panel.html"
    grep -q 'data-dpane="speed"' "$LOGS/box-speedup-panel.html"
  }
  check "the build page shows the speed-up in its card, on the Dockerfile tab and in the step's panel" eventually 30 box_speedup_page
}

s_box() {
  step "box: charts/ci-accelerator installs daemons, runner, jobs namespace and control plane that work together"
  local node arch box_tid
  ensure_ns "$BOX_NS" privileged
  ensure_fake_gitlab "$BOX_NS" || return
  make -C "$ROOT" deps >"$LOGS/box-deps.log" 2>&1 || { fail "make deps (see $LOGS/box-deps.log)"; return; }
  e2e_image box || return
  arch=$(kc get node "$BUILD_NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')
  local extra=(-f "$ROOT/test/e2e/box-control-plane-values.yaml" -f "$ROOT/test/e2e/box-disk-probe-values.yaml" "${IMG_TAG_SET[@]}")
  for f in ${E2E_BOX_EXTRA_VALUES:-}; do extra+=(-f "$f"); done
  hc upgrade --install "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" -f "$ROOT/test/e2e/box-values.yaml" ${extra[@]+"${extra[@]}"} \
    --set "gitlab-runner.gitlabUrl=http://fake-gitlab.$NS.svc/" --set gitlab-runner.runners.secret=gitlab-runner-token \
    --set "global.jobs.namespace=$BOX_JOBS_NS" --set "gitlab-runner.runners.jobNamespace=$BOX_JOBS_NS" \
    --set "global.jobs.architecture=$arch" --wait --timeout 8m >"$LOGS/box-install.log" 2>&1 \
    || { fail "install the box (see $LOGS/box-install.log)"; return; }
  pass "the box installs with two required values and gets ready"
  # A token Secret without the empty registration key (seen on a first
  # install) is refused before anything is created.
  kc -n "$BOX_NS" delete secret bad-runner-token --ignore-not-found >/dev/null
  kc -n "$BOX_NS" create secret generic bad-runner-token --from-literal=runner-token=glrt-e2e-not-a-real-token >/dev/null
  if hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" -f "$ROOT/test/e2e/box-values.yaml" --dry-run=server \
      --set "gitlab-runner.gitlabUrl=http://fake-gitlab.$NS.svc/" --set gitlab-runner.runners.secret=bad-runner-token \
      --set "global.jobs.namespace=$BOX_JOBS_NS" --set "gitlab-runner.runners.jobNamespace=$BOX_JOBS_NS" \
      --set "global.jobs.architecture=$arch" >"$LOGS/box-bad-secret.log" 2>&1; then
    fail "a runner token Secret without runner-registration-token was accepted"
  elif grep -q "has no runner-registration-token key" "$LOGS/box-bad-secret.log"; then
    pass "a runner token Secret without runner-registration-token is refused with the fix"
  else
    fail "the bad runner Secret failed for another reason (see $LOGS/box-bad-secret.log)"
  fi
  check "the jobs namespace enforces Pod Security baseline" \
    test "$(kc get namespace "$BOX_JOBS_NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = baseline
  check "the client certificate is issued into the jobs namespace" \
    eventually 30 quiet kc -n "$BOX_JOBS_NS" get secret "$BOX_REL-buildkit-client"
  JOB_SPEC=$(job_spec 778)
  run_job box "$BOX_JOBS_NS"
  check "a CI job through the box's runner succeeds" test "$(cat "$LOGS/job-box.state")" = success
  check "the job talks to the box's daemons through its router" job_printed box "BUILDKIT_REMOTE_ADDR=tcp://$BOX_REL-router.$BOX_NS.svc:1234"
  check "no Kubernetes API token in the box's job pod" job_printed box NO_SA_TOKEN
  node=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["items"][0]["spec"]["nodeName"])' "$LOGS/job-box.pod.json" 2>/dev/null)
  check "the box's job pod landed on a build node (${node:-none})" \
    eval 'case " $BUILD_NODES " in *" $node "*) true ;; *) false ;; esac'
  # The job's trace id, from the pipeline and job ids alone: the runner
  # derives it, and the console ties the build record to the job with it.
  box_tid=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 778 "$(job_id box)" | cut -d- -f2)
  # The console reads the daemons' history and the job pod: the build is
  # attributed to the job, and compared (a first build), which needs the
  # project from the pod.
  box_console() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=50" \
      2>/dev/null >"$LOGS/box-console.json"
    python3 -c 'import json,sys
b = [x for x in json.load(open(sys.argv[1]))["builds"] if x.get("job") == int(sys.argv[2])]
sys.exit(0 if b and (b[0].get("reason") or {}).get("kind") == "first-build" and b[0]["steps"].get("built") else 1)' \
      "$LOGS/box-console.json" "$(job_id box)"
  }
  check "the console stores the job's build, attributed and compared (project from the job pod)" eventually 60 box_console
  # The job's address leads to its build's page, which says why it took
  # its time. The instance is the trace id's GitLab part.
  # Every line of the control plane's pods (and the disk probes) is one
  # JSON object naming its role; each role logged its start and readiness,
  # the controller the build it stored, and no line has a query string.
  box_logs() {
    local c
    for c in controller web router; do
      kc -n "$BOX_NS" logs -l "app.kubernetes.io/instance=$BOX_REL,app.kubernetes.io/component=$c" --tail=-1 \
        >"$LOGS/box-log-$c.txt" 2>&1
    done
    kc -n "$BOX_NS" logs -l "app.kubernetes.io/instance=$BOX_REL,app.kubernetes.io/name=buildkit" -c disk-probe --tail=-1 \
      >"$LOGS/box-log-disk-probe.txt" 2>&1
    check "every log line of the control plane and the disk probes is JSON with its role, and each role started and got ready" \
      python3 - "$LOGS" <<'PY'
import json, sys
ok = True
for role, need in [("controller", ["starting", "ready", "build stored"]), ("web", ["starting", "ready"]),
                   ("router", ["starting", "ready", "routed"]), ("disk-probe", ["starting", "ready"])]:
    msgs = set()
    for line in open(f"{sys.argv[1]}/box-log-{role}.txt"):
        try:
            m = json.loads(line)
        except ValueError:
            print(f"{role}: not JSON: {line.strip()[:200]}"); ok = False; continue
        if m.get("role") != role:
            print(f"{role}: a line of role {m.get('role')!r}"); ok = False
        if "?" in m.get("path", "") or "code=" in line:
            print(f"{role}: a query in the log: {line.strip()[:200]}"); ok = False
        msgs.add(m.get("msg"))
    for n in need:
        if n not in msgs:
            print(f"{role}: no {n!r} line"); ok = False
sys.exit(0 if ok else 1)
PY
  }
  box_console_page() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- \
      "http://$BOX_REL-web.$BOX_NS.svc:8080/jobs/${box_tid:2:6}/$(job_id box)" 2>/dev/null >"$LOGS/box-console-page.html"
    grep -q 'First build of <code>' "$LOGS/box-console-page.html" &&
      grep -q 'class="dl step st-built' "$LOGS/box-console-page.html"
  }
  check "the console's page for the job explains its build and shows its Dockerfile" quiet box_console_page
  # A link to the page shared in a chat shows a card: its title, its
  # sentence and the image, at the address the page was reached by (the
  # box has no global.console.url yet).
  box_preview() {
    grep -q '<meta property="og:title" content="[^"]' "$LOGS/box-console-page.html" &&
      grep -q '<meta property="og:description" content="[^"]' "$LOGS/box-console-page.html" &&
      grep -q "<meta property=\"og:image\" content=\"http://$BOX_REL-web.$BOX_NS.svc:8080/static/og.png" "$LOGS/box-console-page.html" &&
      [ "$(kc -n "$JOBS_NS" exec client-build -- wget -qO- -U "TelegramBot (like TwitterBot)" \
        "http://$BOX_REL-web.$BOX_NS.svc:8080/static/og.png" 2>/dev/null | wc -c)" -gt 10000 ]
  }
  check "a link to the console's page shows a preview card (title, sentence, image)" quiet box_preview
  # The build ran steps: its Resources tab lists them by CPU with the
  # node's cores from the probe, and the step's drawer names its memory.
  box_resources() {
    grep -q 'data-tab="resources"' "$LOGS/box-console-page.html" && grep -q 'Cores the running steps used together' "$LOGS/box-console-page.html" &&
      grep -q 'the dashed line is the node' "$LOGS/box-console-page.html" && grep -q ' cores busy on average' "$LOGS/box-console-page.html" &&
      grep -q 'CPU in all' "$LOGS/box-console-page.html" && ! grep -q 'recorded for builds since' "$LOGS/box-console-page.html"
  }
  check "the build's Resources tab lists its steps by CPU, with memory, against the node's cores" quiet box_resources
  box_live
  box_speedup
  box_logs
  box_disk
  box_console_policy
  box_split
  box_settle
  box_router
  box_ui
  box_cache
  box_signin
  box_fleet
  hc uninstall "$BOX_REL" -n "$BOX_NS" --wait --timeout 5m >/dev/null 2>&1 || fail "uninstall the box"
  kc -n "$BOX_NS" delete secret e2e-console-oauth e2e-console-session --ignore-not-found >/dev/null 2>&1
  check "uninstall removes the jobs namespace" \
    eventually 60 eval '! kc get namespace "$BOX_JOBS_NS" >/dev/null 2>&1'
  check "uninstall keeps the controller's store" quiet kc -n "$BOX_NS" get pvc "$BOX_REL-controller-data"
  kc -n "$BOX_NS" delete pvc "$BOX_REL-controller-data" --ignore-not-found >/dev/null 2>&1
  kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$BOX_REL,ci-accelerator.io/component=buildkit" --ignore-not-found >/dev/null 2>&1
}

# box_fleet: the box joins a fleet hub installed next to it (charts/
# control-plane with fleet.role hub, in its own namespace). The member's
# controller dials the hub; the hub serves the box's pages under /m/e2e/,
# finds the job by the address a job log prints, and refuses a key it does
# not know. A backup leaves the hub's pod and is restored as docs/fleet.md
# shows. Leaving the fleet brings the box's web back.
box_fleet() {
  local port=${E2E_FLEET_PORT:-18941} d=$LOGS/fleet s pf="" inst job hpod
  mkdir -p "$d"
  # Keys and tokens stay out of $LOGS (CI uploads it): a private directory,
  # removed at the end, and by cleanup after an interrupt.
  s=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ci-accelerator-fleet.XXXXXX") || { fail "a private directory for the fleet's keys"; return; }
  FLEET_TMP=$s
  # fleet_end: what every return of this scenario runs.
  fleet_end() {
    kill "$pf" 2>/dev/null
    rm -rf "$s"
    FLEET_TMP=""
    unset -f hub hub_forward member_up no_web hub_job hub_sign_in bob_api stranger_refused values_by_key delivered recorded audited \
      granted files_up voided gone
  }
  # A port-forward in the background calls kubectl itself, not kc (see kc).
  hub_forward() {
    kill "$pf" 2>/dev/null
    kubectl --context "$CTX" -n "$HUB_NS" port-forward "svc/$HUB_REL-web" "$port:8080" >>"$d/pf.log" 2>&1 &
    pf=$!
    BG_PIDS="$BG_PIDS $pf"
    eventually 30 quiet curl -fsS -m 5 "http://127.0.0.1:$port/healthz"
  }
  remove_hub
  ensure_ns "$HUB_NS" restricted
  openssl genpkey -algorithm ed25519 -out "$s/hub.key" 2>/dev/null && openssl pkey -in "$s/hub.key" -pubout -out "$s/hub.pub" 2>/dev/null
  openssl genpkey -algorithm ed25519 -out "$s/member.key" 2>/dev/null && openssl pkey -in "$s/member.key" -pubout -out "$s/member.pub" 2>/dev/null
  openssl genpkey -algorithm ed25519 -out "$s/stranger.key" 2>/dev/null && openssl pkey -in "$s/stranger.key" -pubout -out "$s/stranger.pub" 2>/dev/null
  openssl rand -hex 24 >"$s/token"
  openssl rand -base64 32 >"$s/secrets.key"
  kc -n "$HUB_NS" create secret generic hub-key --from-file=key="$s/hub.key" >/dev/null
  kc -n "$HUB_NS" create secret generic hub-token --from-file=token="$s/token" >/dev/null
  kc -n "$HUB_NS" create secret generic hub-secrets --from-file=key="$s/secrets.key" >/dev/null
  # Sign-in at the hub through the stand-in GitLab: alice (id 7) is an
  # owner, bob is not.
  kc -n "$HUB_NS" create secret generic hub-oauth --from-literal=client-id=e2e-console --from-literal=client-secret=e2e-console-secret >/dev/null
  kc -n "$HUB_NS" create secret generic hub-session --from-literal=key="$(head -c 32 /dev/urandom | base64)" >/dev/null
  # The member's Secrets of an interrupted run.
  kc -n "$BOX_NS" delete secret fleet-key fleet-join fleet-runner-token fleet-gitlab-token fleet-s3-cache "$BOX_REL-controller-fleet-key" \
    --ignore-not-found >/dev/null
  kc -n "$BOX_NS" create secret generic fleet-key --from-file=key="$s/member.key" >/dev/null
  local url="http://localhost:$port"
  hc upgrade --install "$HUB_REL" "$ROOT/charts/control-plane" -n "$HUB_NS" --set fleet.role=hub \
    --set fleet.key.existingSecret=hub-key --set fleet.apiToken.existingSecret=hub-token --set fleet.secretsKey.existingSecret=hub-secrets \
    --set "gitlab.urls[0]=http://fake-gitlab.$NS.svc/" --set signIn.enabled=true --set "signIn.url=$url" \
    --set signIn.sessionKey.existingSecret=hub-session \
    --set-json 'signIn.gitlab=[{"existingSecret":"hub-oauth","owners":["id:7"]}]' \
    --set image.repository=ci-accelerator --set "image.tag=$IMG_TAG" --set image.digest= --set image.pullPolicy=Never \
    --set controller.persistence.size=1Gi \
    --set 'controller.tolerations[0].key=node-role.kubernetes.io/control-plane' --set 'controller.tolerations[0].operator=Exists' \
    --set 'controller.tolerations[0].effect=NoSchedule' --wait --timeout 4m >"$d/hub-install.log" 2>&1 \
    || { fail "install a fleet hub (see $d/hub-install.log)"; fleet_end; return; }
  check "a fleet hub installs as one Deployment, without controller, web or router" \
    test "$(kc -n "$HUB_NS" get deploy -o name | tr '\n' ' ')" = "deployment.apps/$HUB_REL-web "
  hub() { curl -fsS -m 20 -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$s/token")") -H 'Content-Type: application/json' "$@"; }
  hub_forward || { fail "the hub answers through a port-forward"; fleet_end; return; }
  python3 -c 'import json,sys; print(json.dumps({"name": "e2e", "public_key": open(sys.argv[1]).read()}))' "$s/member.pub" >"$d/add.json"
  check "the hub's API registers a member by name and public key" \
    quiet hub -X POST --data @"$d/add.json" "http://127.0.0.1:$port/api/v1/fleet/members"
  check "the hub's API refuses a request without its token" \
    eval '[ "$(curl -s -o /dev/null -w %{http_code} -m 10 http://127.0.0.1:'"$port"'/api/v1/fleet/members)" = 401 ]'
  local arch
  arch=$(kc get node "$BUILD_NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')
  local base=(-f "$ROOT/test/e2e/box-values.yaml" -f "$ROOT/test/e2e/box-control-plane-values.yaml" -f "$ROOT/test/e2e/box-disk-probe-values.yaml" "${IMG_TAG_SET[@]}"
    --set "gitlab-runner.gitlabUrl=http://fake-gitlab.$NS.svc/" --set gitlab-runner.runners.secret=gitlab-runner-token
    --set "global.jobs.namespace=$BOX_JOBS_NS" --set "gitlab-runner.runners.jobNamespace=$BOX_JOBS_NS" --set "global.jobs.architecture=$arch")
  hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" "${base[@]}" \
    --set control-plane.fleet.role=member --set control-plane.fleet.name=e2e --set control-plane.fleet.key.existingSecret=fleet-key \
    --set "control-plane.fleet.hub.url=http://$HUB_REL-web.$HUB_NS.svc:8080" --set-file control-plane.fleet.hub.publicKeys="$s/hub.pub" \
    --wait --timeout 6m >"$d/member-upgrade.log" 2>&1 || { fail "the box joins the fleet (see $d/member-upgrade.log)"; fleet_end; return; }
  member_up() { hub "http://127.0.0.1:$port/api/v1/fleet/members/e2e" | jv 'v["status"]["connected"] and v["store"] != ""' | grep -qx True; }
  check "the member's controller dials the hub and proves its key" eventually 90 member_up
  # The listing must work: an error of kubectl is no proof.
  no_web() {
    local all
    all=$(kc -n "$BOX_NS" get deploy -o name) && printf '%s\n' "$all" | grep -qx "deployment.apps/$BOX_REL-controller" &&
      ! printf '%s\n' "$all" | grep -qx "deployment.apps/$BOX_REL-web"
  }
  check "a member has no web of its own" no_web
  inst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 778 "$(job_id box)" | cut -d- -f2 | cut -c3-8)
  job=$(job_id box)
  local sinst alice bob
  sinst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)
  hub_sign_in() {
    local h login state
    h=$(curl -s -m 20 -o /dev/null -D - "$url/auth/sign-in/$sinst?to=/" | tr -d '\r')
    login=$(printf '%s\n' "$h" | sed -n 's/^[Ss]et-[Cc]ookie: \(__Host-ci-login=[^;]*\).*/\1/p')
    state=$(printf '%s\n' "$h" | sed -n 's/^[Ll]ocation: .*[?&]state=\([^&]*\).*/\1/p')
    curl -s -m 20 -o /dev/null -D - -H "Cookie: $login" "$url/auth/callback/$sinst?code=$1&state=$state" | tr -d '\r' \
      | sed -n 's/^[Ss]et-[Cc]ookie: \(__Host-ci-session=[^;]*\).*/\1/p'
  }
  check "with sign-in, the hub sends a page to sign in" \
    test "$(curl -s -m 20 -o /dev/null -w '%{http_code} %{redirect_url}' "$url/m/e2e/")" = "302 $url/auth/sign-in?to=%2Fm%2Fe2e%2F"
  alice=$(hub_sign_in alice)
  bob=$(hub_sign_in bob)
  check "people sign in at the hub through GitLab" test -n "$alice" -a -n "$bob"
  hub_job() {
    curl -fsS -m 20 -L -H "Cookie: $alice" -w '%{url_effective}' -o "$d/job-page.html" "$url/jobs/$inst/$job" >"$d/job-page.url" &&
      grep -q 'First build of <code>' "$d/job-page.html" && grep -Eq 'data-base="/m/e2e(\.[0-9a-f]{4})?"' "$d/job-page.html"
  }
  check "the job address a job log prints opens the member's page for it at the hub" eventually 60 quiet hub_job
  check "an owner signed in may manage the fleet through the API" \
    test "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -H "Cookie: $alice" "$url/api/v1/fleet/members")" = 200
  # bob is signed in: the API's own role check answers him, in JSON.
  bob_api() {
    local out
    out=$(curl -s -m 20 -w '\n%{http_code}' -H "Cookie: $bob" "$url/api/v1/fleet/members") &&
      [ "${out##*$'\n'}" = 403 ] && printf '%s' "${out%$'\n'*}" | jv 'v["error"]["code"]' | grep -qx forbidden
  }
  check "someone signed in without a role may not manage the fleet: the hub's roles refuse him" bob_api
  check "nor open the hub's Access page" \
    test "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -H "Cookie: $bob" "$url/access")" = 403
  check "at the hub bob sees none of the member's projects, as on the box" \
    eval 'curl -s -m 20 -H "Cookie: $bob" "$url/m/e2e/" | grep -q "No project you can read builds here"'
  hub_lists_connected() { curl -fsS -m 20 -H "Cookie: $alice" "$url/" | grep -q ">connected<"; }
  check "the hub's Members page lists the member as connected" eventually 60 hub_lists_connected
  # A key the hub does not know is refused: a second controller of the
  # member with another key never gets a link.
  kc -n "$BOX_NS" delete secret fleet-key >/dev/null
  kc -n "$BOX_NS" create secret generic fleet-key --from-file=key="$s/stranger.key" >/dev/null
  kc -n "$BOX_NS" rollout restart "deploy/$BOX_REL-controller" >/dev/null
  kc -n "$BOX_NS" rollout status "deploy/$BOX_REL-controller" --timeout 3m >/dev/null 2>&1
  stranger_refused() {
    kc -n "$HUB_NS" logs "deploy/$HUB_REL-web" --tail=-1 2>/dev/null | grep -q 'fleet: a member was refused' &&
      hub "http://127.0.0.1:$port/api/v1/fleet/members/e2e" | jv 'v["status"]["connected"]' | grep -qx False
  }
  check "a member with a key the hub does not know is refused" eventually 60 stranger_refused
  hub_shows_kept() { curl -s -m 20 -H "Cookie: $alice" "$(cat "$d/job-page.url")" | grep -q "e2e is not connected now"; }
  check "while the member is away, the hub shows the page alice saw before, dated" eventually 30 hub_shows_kept
  kc -n "$BOX_NS" delete secret fleet-key >/dev/null
  kc -n "$BOX_NS" create secret generic fleet-key --from-file=key="$s/member.key" >/dev/null
  kc -n "$BOX_NS" rollout restart "deploy/$BOX_REL-controller" >/dev/null
  check "with its own key back the member reconnects" eventually 120 member_up
  # Settings with a secret: the hub keeps it sealed and delivers it over
  # the link; the member writes it into the Secret its values name.
  printf 'glrt-e2e-fleet-%s' "$(openssl rand -hex 12)" >"$s/runner-token"
  python3 -c 'import json,sys; print(json.dumps({"values": {"gitlab_url": "https://gitlab.example.com/", "storage": "emptyDir",
    "runner_token": open(sys.argv[1]).read()}}))' "$s/runner-token" >"$s/settings.json"
  check "the hub's API takes a cluster's settings with a secret" \
    quiet hub -X PUT --data @"$s/settings.json" "http://127.0.0.1:$port/api/v1/fleet/members/e2e/settings"
  values_by_key() {
    hub "http://127.0.0.1:$port/api/v1/fleet/members/e2e/values" >"$d/e2e.values.yaml" &&
      grep -q 'existingSecret: "fleet-key"' "$d/e2e.values.yaml" && ! grep -q fleet-join "$d/e2e.values.yaml"
  }
  check "the values the hub generates for a cluster registered by key name its key's Secret" values_by_key
  delivered() {
    [ "$(kc -n "$BOX_NS" get secret fleet-runner-token -o jsonpath='{.data.runner-token}' 2>/dev/null | base64 -d)" = "$(cat "$s/runner-token")" ]
  }
  check "the member writes the secret the hub delivered into fleet-runner-token" eventually 60 delivered
  # The hub records a delivery once the member answered it: not at once.
  recorded() {
    hub "http://127.0.0.1:$port/api/v1/fleet/members/e2e/settings" >"$d/settings-back.json" &&
      jv 'v["secrets"][0]["param"] == "runner_token" and "delivered_at" in v["secrets"][0]' <"$d/settings-back.json" | grep -qx True &&
      ! grep -qF "$(cat "$s/runner-token")" "$d/settings-back.json"
  }
  check "the hub records the delivery, and shows no secret back" eventually 30 recorded
  audited() {
    hub "http://127.0.0.1:$port/api/v1/fleet/audit?target=e2e" >"$d/audit.json" && grep -q secrets.deliver "$d/audit.json" &&
      ! grep -qF "$(cat "$s/runner-token")" "$d/audit.json"
  }
  check "the delivery is in the audit without the secret" audited
  # The hub's commands run in its pod by their path; a file leaves and
  # enters the pod through a debug container that mounts the hub's volume
  # as the hub's user (the image has no shell or tar), as docs/fleet.md
  # shows.
  hpod=$(kc -n "$HUB_NS" get pod -l "app.kubernetes.io/instance=$HUB_REL,app.kubernetes.io/component=hub" -o jsonpath='{.items[0].metadata.name}')
  granted() { hub "http://127.0.0.1:$port/api/v1/fleet/role-bindings/gitlab/fake-gitlab.$NS.svc/9" | jv 'v["role"]' | grep -qx operator; }
  kc -n "$HUB_NS" exec "$hpod" -c hub -- /ci-accelerator hub grant operator "gitlab:fake-gitlab.$NS.svc/9" >"$d/grant.log" 2>&1
  check "hub grant, run in the hub's pod by its path, gives a role the running hub sees" eventually 15 granted
  # A token issued before the backup: the restore voids it.
  hub -X POST --data '{"name":"e2e-restore","role":"viewer","expires_in_days":1}' "http://127.0.0.1:$port/api/v1/fleet/tokens" \
    | jv 'v["secret"]' >"$s/viewer-token" 2>/dev/null
  printf '%s\n' '{"securityContext": {"runAsNonRoot": true, "runAsUser": 65532, "runAsGroup": 65532, "allowPrivilegeEscalation": false,' \
    '"capabilities": {"drop": ["ALL"]}, "seccompProfile": {"type": "RuntimeDefault"}}, "volumeMounts": [{"name": "data", "mountPath": "/data"}]}' \
    >"$d/files.json"
  kc -n "$HUB_NS" exec "$hpod" -c hub -- /ci-accelerator hub backup /data/e2e-backup.db >"$d/backup.log" 2>&1
  kc -n "$HUB_NS" debug "$hpod" -c files --image="$PYTHON_IMAGE" --profile=restricted --custom="$d/files.json" -- sleep 900 >"$d/debug.log" 2>&1
  files_up() {
    kc -n "$HUB_NS" get pod "$hpod" -o jsonpath='{.status.ephemeralContainerStatuses[?(@.name=="files")].state.running.startedAt}' | grep -q .
  }
  eventually 60 files_up
  kc -n "$HUB_NS" cp -c files "$hpod:/data/e2e-backup.db" "$s/hub-backup.db" >"$d/cp.log" 2>&1
  check "a backup taken in the hub's pod leaves it through a debug container" \
    eval '[ "$(head -c 15 "$s/hub-backup.db" 2>/dev/null)" = "SQLite format 3" ]'
  kc -n "$HUB_NS" cp -c files "$s/hub-backup.db" "$hpod:/data/e2e-restore.db" >>"$d/cp.log" 2>&1
  check "hub restore stages the backup copied into the hub's pod" \
    quiet kc -n "$HUB_NS" exec "$hpod" -c hub -- /ci-accelerator hub restore /data/e2e-restore.db
  quiet kc -n "$HUB_NS" exec "$hpod" -c files -- rm -f /data/e2e-backup.db /data/e2e-restore.db
  kc -n "$HUB_NS" rollout restart "deploy/$HUB_REL-web" >/dev/null
  kc -n "$HUB_NS" rollout status "deploy/$HUB_REL-web" --timeout 3m >/dev/null 2>&1
  hub_forward || { fail "the hub answers after its restart"; fleet_end; return; }
  voided() { hub "http://127.0.0.1:$port/api/v1/fleet/audit?target=hub" | grep -q 'a backup was restored'; }
  check "the hub applies the restore at its start (the bootstrap token still works)" eventually 15 voided
  check "a token issued before the backup is void after the restore" \
    test "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(cat "$s/viewer-token")" "http://127.0.0.1:$port/api/v1/fleet/version")" = 401
  check "after the hub's restart the member connects again" eventually 120 member_up
  check "and its job's page opens at the hub again" eventually 60 quiet hub_job
  # Removed: its link is closed at once, its pages go, its settings too.
  hub -X DELETE "http://127.0.0.1:$port/api/v1/fleet/members/e2e" >/dev/null
  gone() { [ "$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H "Cookie: $alice" "$url/m/e2e/")" = 410 ]; }
  check "a removed member's link is closed and its pages answer 410 Gone" eventually 30 gone
  check "the page alice saw before is not kept for a removed member" \
    test "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Cookie: $alice" "$(cat "$d/job-page.url")")" = 410
  check "removing a cluster forgets its settings and kept secrets" \
    test "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$s/token")") \
      "http://127.0.0.1:$port/api/v1/fleet/members/e2e/settings")" = 404
  # Joining with a join token: no key handed over; the controller makes
  # its key, keeps it in its Secret, then trades the token.
  hub -X POST --data '{"expires_in_minutes":30}' "http://127.0.0.1:$port/api/v1/fleet/members/e2e/join-tokens" \
    | jv 'v["secret"]' >"$s/join-token" 2>/dev/null
  check "the hub's API issues a join token for the name" grep -q '^cia_join_' "$s/join-token"
  kc -n "$BOX_NS" delete secret fleet-key fleet-join "$BOX_REL-controller-fleet-key" --ignore-not-found >/dev/null
  kc -n "$BOX_NS" create secret generic fleet-join --from-file=token="$s/join-token" >/dev/null
  hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" "${base[@]}" \
    --set control-plane.fleet.role=member --set control-plane.fleet.name=e2e --set control-plane.fleet.join.existingSecret=fleet-join \
    --set "control-plane.fleet.hub.url=http://$HUB_REL-web.$HUB_NS.svc:8080" --set-file control-plane.fleet.hub.publicKeys="$s/hub.pub" \
    --wait --timeout 6m >"$d/join-upgrade.log" 2>&1 || { fail "the box joins with a join token (see $d/join-upgrade.log)"; fleet_end; return; }
  # The chart creates the key's Secret empty: only a key in it counts.
  check "a box with a join token joins: it made and kept its key" eventually 120 eval \
    'member_up && [ -n "$(kc -n "$BOX_NS" get secret "$BOX_REL-controller-fleet-key" -o jsonpath="{.data.key}")" ]'
  local fp
  fp=$(hub "http://127.0.0.1:$port/api/v1/fleet/members/e2e" | jv 'v["fingerprint"] + " " + v["origin"]')
  check "the hub registered it by the join" test "${fp#* }" = join
  kc -n "$BOX_NS" rollout restart "deploy/$BOX_REL-controller" >/dev/null
  kc -n "$BOX_NS" rollout status "deploy/$BOX_REL-controller" --timeout 3m >/dev/null 2>&1
  check "after a restart it comes back with the key it kept" eventually 120 eval \
    'member_up && [ "$(hub "http://127.0.0.1:'"$port"'/api/v1/fleet/members/e2e" | jv "v[\"fingerprint\"]")" = "${fp% *}" ]'
  check "the join token was traded once" eval '[ "$(hub "http://127.0.0.1:'"$port"'/api/v1/fleet/audit?target=e2e" | jv "sum(1 for e in v[\"events\"] if e[\"action\"] == \"member.join\")")" = 1 ]'
  python3 -c 'import json,sys; print(json.dumps({"name": "e2e", "token": open(sys.argv[1]).read().strip(), "public_key": open(sys.argv[2]).read()}))' \
    "$s/join-token" "$s/stranger.pub" >"$s/join-again.json"
  check "a used join token is refused to another key" \
    test "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data @"$s/join-again.json" "http://127.0.0.1:$port/fleet/v1/join")" = 403
  kill "$pf" 2>/dev/null
  # Leaving the fleet brings the box's web back.
  hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" "${base[@]}" --wait --timeout 6m >"$d/leave.log" 2>&1 \
    || fail "the box leaves the fleet (see $d/leave.log)"
  check "a box that leaves the fleet gets its web back" quiet kc -n "$BOX_NS" get deploy "$BOX_REL-web"
  remove_hub
  # The chart keeps the member's Secrets when the box leaves (they hold
  # its key and the delivered tokens).
  kc -n "$BOX_NS" delete secret fleet-key fleet-join fleet-runner-token fleet-gitlab-token fleet-s3-cache "$BOX_REL-controller-fleet-key" \
    --ignore-not-found >/dev/null
  fleet_end
}

# gl <method> <path> [json body]: the component scenario's GitLab API as its
# admin (the token stays in its file).
gl() {
  python3 -I - "$COMP_GL_DIR" "$@" <<'PY'
import sys, urllib.error, urllib.request
d, method, path = sys.argv[1:4]
body = sys.argv[4].encode() if len(sys.argv) > 4 else None
req = urllib.request.Request("http://127.0.0.1:%s/api/v4%s" % (open(d + "/port").read().strip(), path), data=body, method=method,
                             headers={"PRIVATE-TOKEN": open(d + "/token").read().strip(), "Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=120) as r:
        sys.stdout.write(r.read().decode())
except urllib.error.HTTPError as e:
    sys.stderr.write("%s %s: %s %s\n" % (method, path, e.code, e.read()[:300])); sys.exit(1)
PY
}
# jv <python expression on v>: a value of the JSON on stdin.
jv() { python3 -c "import json,sys; v = json.load(sys.stdin); print($1)"; }

# gl_commit <project id> <branch> <start branch> <dir>: every file under dir
# (paths relative to it) committed as it is.
gl_commit() {
  gl POST "/projects/$1/repository/commits" "$(python3 - "$2" "$3" "$4" <<'PY'
import base64, json, os, sys
branch, start, root = sys.argv[1:4]
actions = []
for d, _, files in os.walk(root):
    for f in files:
        p = os.path.join(d, f)
        actions.append({"action": "create", "file_path": os.path.relpath(p, root), "encoding": "base64",
                        "content": base64.b64encode(open(p, "rb").read()).decode()})
body = {"branch": branch, "commit_message": "e2e", "actions": actions}
if start != branch:
    body["start_branch"] = start
print(json.dumps(body))
PY
)"
}

# gl_pipeline <project id> <ref> <after id>: waits for the ref's first pipeline
# newer than <after id> to finish; prints "<id> <status>".
gl_pipeline() {
  local i out=""
  for i in $(seq 1 120); do
    out=$(gl GET "/projects/$1/pipelines?ref=$2&order_by=id&sort=desc" 2>/dev/null \
      | python3 -c 'import json,sys; p = [x for x in json.load(sys.stdin) if x["id"] > int(sys.argv[1])]
print("%s %s" % (p[0]["id"], p[0]["status"]) if p else "")' "$3")
    case "$out" in *" success" | *" failed" | *" canceled" | *" skipped") break ;; esac
    sleep 5
  done
  echo "$out"
}

# gl_trace <project id> <pipeline id> <job name> <file>: the job's id; its log
# as plain lines (no colours, runner prefixes or section markers) in <file>.
gl_trace() {
  local job
  job=$(gl GET "/projects/$1/pipelines/$2/jobs?include_retried=false" | jv "[j['id'] for j in v if j['name'] == '$3'][0]") || return 1
  gl GET "/projects/$1/jobs/$job/trace" | python3 -c 'import re,sys
t = re.sub(r"\x1b\[[0-9;]*[A-Za-z]|\r", "", sys.stdin.read())
t = re.sub(r"section_(start|end):[0-9]+:[A-Za-z0-9_.-]+(\[[^]]*\])?", "", t)
print("\n".join(re.sub(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z [0-9]+[OE]\+? ?", "", l) for l in t.split("\n")))' >"$4"
  echo "$job"
}

# The component as users include it, in a real GitLab (CE, the runner's
# minor): the box's runner takes the jobs GitLab gives it, checks the
# project out, the job builds through the router on the farm and pushes to
# GitLab's own registry with the job token, a later job gets the digest
# (dotenv), the second pipeline is served from the cache, a failing build
# fails its job, and the console ties the builds to GitLab's jobs.
s_component() {
  step "component: a real GitLab's pipelines include the CI component and build on the box"
  local arch comp_id app_id rid rtoken p1 p2 p3 s1 s2 s3 j1 j2 j3 sha digest uses comp_inst
  ensure_ns "$COMP_NS" privileged
  COMP_GL_DIR=$(mktemp -d)
  if ! "$ROOT/ci/gitlab/test/gitlab.sh" up "$COMP_GL" current "$COMP_GL_DIR" --network kind --registry >"$LOGS/component-gitlab.log" 2>&1; then
    fail "boot GitLab CE (see $LOGS/component-gitlab.log)"; return
  fi
  pass "GitLab CE $(gl GET /version | jv 'v["version"]') runs in kind's Docker network ($(grep -o 'ready after [0-9]*s' "$LOGS/component-gitlab.log"))"
  rtoken=$COMP_GL_DIR/runner-token
  # shellcheck disable=SC2034 # read by the eval'd check below
  rid=$(gl POST /user/runners '{"runner_type":"instance_type","tag_list":"e2e-component","run_untagged":false,"description":"e2e box"}' \
    | python3 -c 'import json,os,sys; r = json.load(sys.stdin); fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o600); os.write(fd, r["token"].encode()); print(r["id"])' "$rtoken") \
    || { fail "create a runner in GitLab"; return; }
  kc -n "$COMP_NS" delete secret gitlab-runner-token --ignore-not-found >/dev/null
  kc -n "$COMP_NS" create secret generic gitlab-runner-token --from-file=runner-token="$rtoken" \
    --from-literal=runner-registration-token= >/dev/null || { fail "the runner token Secret"; return; }
  # The console reads GitLab with a token (the admin's, from its file): it
  # compares commits to settle "files or node".
  kc -n "$COMP_NS" delete secret component-gitlab-token --ignore-not-found >/dev/null
  kc -n "$COMP_NS" create secret generic component-gitlab-token --from-file=token="$COMP_GL_DIR/token" >/dev/null \
    || { fail "the console's GitLab token Secret"; return; }
  make -C "$ROOT" deps >"$LOGS/component-deps.log" 2>&1 || { fail "make deps (see $LOGS/component-deps.log)"; return; }
  e2e_image component || return
  arch=$(kc get node "$BUILD_NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')
  # GitLab's registry speaks plain HTTP here: the daemons are told so.
  printf 'buildkit:\n  config:\n    extraConfig: |\n      [registry."%s:5050"]\n        http = true\n' "$COMP_GL" >"$LOGS/component-values.yaml"
  hc upgrade --install "$COMP_REL" "$ROOT/charts/ci-accelerator" -n "$COMP_NS" -f "$ROOT/test/e2e/box-values.yaml" \
    -f "$ROOT/test/e2e/box-control-plane-values.yaml" -f "$ROOT/test/e2e/box-disk-probe-values.yaml" -f "$LOGS/component-values.yaml" "${IMG_TAG_SET[@]}" \
    --set "gitlab-runner.gitlabUrl=http://$COMP_GL/" --set gitlab-runner.runners.secret=gitlab-runner-token \
    --set "global.jobs.namespace=$COMP_JOBS_NS" --set "gitlab-runner.runners.jobNamespace=$COMP_JOBS_NS" \
    --set "global.jobs.architecture=$arch" --set global.console.url=https://console.e2e.example \
    --set control-plane.gitlab.token.existingSecret=component-gitlab-token \
    --wait --timeout 8m >"$LOGS/component-install.log" 2>&1 || { fail "install the box (see $LOGS/component-install.log)"; return; }
  check "the box's runner registers with GitLab" \
    eventually 120 eval '[ "$(gl GET /runners/$rid | jv "v[\"status\"]")" = online ]'

  # The component served by GitLab itself, and a project that includes it as
  # the README shows, with a later job that uses the image by its digest.
  mkdir -p "$LOGS/component-files/component" "$LOGS/component-files/app/src"
  cp "$ROOT/ci/gitlab/build.yml" "$LOGS/component-files/component/"
  comp_id=$(gl POST /projects '{"name":"component","visibility":"public","initialize_with_readme":true}' | jv 'v["id"]') \
    && gl_commit "$comp_id" main main "$LOGS/component-files/component" >/dev/null || { fail "the component's project"; return; }
  # The first step sleeps, so the first pipeline runs long enough to be
  # looked at while it runs; the second one takes it from the cache.
  printf 'FROM alpine:3.22\nRUN --mount=type=cache,target=/var/cache/e2e sleep 25 && echo deps > /deps\nCOPY src/ /src/\nRUN cat /src/app.txt > /app\n' \
    >"$LOGS/component-files/app/Dockerfile"
  echo hello >"$LOGS/component-files/app/src/app.txt"
  printf '.git\n' >"$LOGS/component-files/app/.dockerignore"
  cat >"$LOGS/component-files/app/.gitlab-ci.yml" <<EOF_CI
include:
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: sha256-$(openssl dgst -sha256 -binary "$ROOT/ci/gitlab/build.yml" | base64 | tr -d '\n')
    inputs:
      runner-tags: [e2e-component]

use-image:
  stage: test
  tags: [e2e-component]
  image: alpine:3.22
  needs: [build-image]
  variables:
    GIT_STRATEGY: none
  script:
    - echo "USES \$IMAGE_REF"
EOF_CI
  app_id=$(gl POST /projects '{"name":"app","initialize_with_readme":true}' | jv 'v["id"]') || { fail "the app's project"; return; }
  gl_commit "$app_id" main main "$LOGS/component-files/app" >/dev/null || { fail "commit the app"; return; }

  # While the first pipeline runs, its page in the console shows the job on
  # the timeline as running (from its pod; no build has finished yet) and
  # asks for itself again; the job's page, which its log links to, is live.
  comp_inst=$(printf '%s' "http://$COMP_GL/" | sha256 | cut -c1-6)
  comp_running() {
    local pid job
    pid=$(gl GET "/projects/$app_id/pipelines?ref=main" | jv 'v[0]["id"] if v else ""') && [ -n "$pid" ] || return 1
    job=$(gl GET "/projects/$app_id/pipelines/$pid/jobs" | jv '[j["id"] for j in v if j["name"] == "build-image"][0]') || return 1
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/pipelines/$comp_inst/$pid" \
      2>/dev/null >"$LOGS/component-running.html" || return 1
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/jobs/$comp_inst/$job" \
      2>/dev/null >"$LOGS/component-running-job.html" || return 1
    grep -q 'c-job-running' "$LOGS/component-running.html" && grep -q 'data-refresh-every' "$LOGS/component-running.html" &&
      ! grep -q 'No job of this pipeline built an image' "$LOGS/component-running.html" &&
      grep -q 'data-live' "$LOGS/component-running-job.html"
  }
  check "while the pipeline runs, its console page shows the running job and refreshes itself; the job's page is live" \
    eventually 60 comp_running

  read -r p1 s1 <<<"$(gl_pipeline "$app_id" main 0)"
  check "the pipeline that includes the component succeeds (${s1:-none})" test "$s1" = success
  j1=$(gl_trace "$app_id" "$p1" build-image "$LOGS/component-build-1.trace")
  gl_trace "$app_id" "$p1" use-image "$LOGS/component-use-1.trace" >/dev/null
  sha=$(gl GET "/projects/$app_id/repository/commits/main" | jv 'v["short_id"]')
  check "the build job pushes the commit's image to GitLab's registry" \
    grep -qx "pushing $COMP_GL:5050/root/app:$sha" "$LOGS/component-build-1.trace"
  check "the first build runs the Dockerfile's steps" grep -qE '^Dockerfile steps: 0 from cache, [1-9][0-9]* run; context sent: [0-9.]+[kMG]?B$' "$LOGS/component-build-1.trace"
  check "the job links to its page in the console" grep -qE "^ci-accelerator: .*https://console\.e2e\.example/jobs/[0-9a-f]{6}/$j1\$" "$LOGS/component-build-1.trace"
  digest=$(sed -n 's/^digest \(sha256:[0-9a-f]\{64\}\)$/\1/p' "$LOGS/component-build-1.trace")
  uses=$(sed -n 's/^USES //p' "$LOGS/component-use-1.trace")
  check "a later job gets the pushed digest (${uses:-none})" test -n "$digest" -a "$uses" = "$COMP_GL:5050/root/app@$digest"
  check "GitLab's registry has the tag" eval '[ "$(gl GET "/projects/$app_id/registry/repositories?tags=true" | jv "\" \".join(t[\"name\"] for r in v for t in r[\"tags\"])")" = "$sha" ]'

  gl POST "/projects/$app_id/pipeline" '{"ref":"main"}' >/dev/null || fail "start a second pipeline"
  read -r p2 s2 <<<"$(gl_pipeline "$app_id" main "$p1")"
  check "the second pipeline succeeds (${s2:-none})" test "$s2" = success
  j2=$(gl_trace "$app_id" "$p2" build-image "$LOGS/component-build-2.trace")
  check "the second build comes from the cache" grep -qE '^Dockerfile steps: [1-9][0-9]* from cache, 0 run; ' "$LOGS/component-build-2.trace"

  # A build that fails fails its job, with the reason in the log.
  gl POST "/projects/$app_id/repository/commits" "{\"branch\":\"broken\",\"start_branch\":\"main\",\"commit_message\":\"e2e: a failing build\",\"actions\":[{\"action\":\"update\",\"file_path\":\"Dockerfile\",\"content\":\"FROM alpine:3.22\\nRUN exit 3\\n\"}]}" >/dev/null \
    || fail "commit the failing build"
  read -r p3 s3 <<<"$(gl_pipeline "$app_id" broken 0)"
  j3=$(gl_trace "$app_id" "$p3" build-image "$LOGS/component-build-broken.trace")
  check "a failing build fails the pipeline (${s3:-none}) and says why" \
    eval '[ "$s3" = failed ] && grep -qx "the build failed (buildctl exit status 1)" "$LOGS/component-build-broken.trace"'

  # The console ties both builds to GitLab's jobs: the first one built, the
  # second one cached.
  comp_console() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/api/v1/builds?limit=50" 2>/dev/null \
      | python3 -c 'import json,sys
b = {x.get("job"): x for x in json.load(sys.stdin)["builds"]}
one, two = b.get(int(sys.argv[1])), b.get(int(sys.argv[2]))
sys.exit(0 if one and two and one["steps"].get("built") and not two["steps"].get("built") and two["steps"].get("cached") else 1)' "$j1" "$j2"
  }
  check "the console stores both builds under GitLab's job ids (built, then cached)" eventually 90 comp_console
  # The page each job's log links to, through the web: the first build
  # explained as a first build with its steps, the second as from cache.
  comp_page() {
    local path
    path=$(sed -n "s|^ci-accelerator: .*https://console\.e2e\.example\(/jobs/[0-9a-f]*/$2\)\$|\1|p" "$1")
    [ -n "$path" ] && kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080$path" 2>/dev/null >"$1.html" &&
      grep -q "$3" "$1.html"
  }
  check "the console's page for the first job explains its build, named by the repository it pushed" \
    comp_page "$LOGS/component-build-1.trace" "$j1" "First build of <code>$COMP_GL:5050/root/app</code>"
  check "the console's page for the second job says it came from cache" \
    comp_page "$LOGS/component-build-2.trace" "$j2" 'Nothing was rebuilt'
  # A failed build has no provenance; its Dockerfile comes from BuildKit's
  # stored error, with the failed step's line marked.
  comp_failed_page() {
    local id
    id=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/api/v1/builds?limit=50" 2>/dev/null \
      | python3 -c 'import json,sys; print([b["id"] for b in json.load(sys.stdin)["builds"] if b.get("job") == int(sys.argv[1])][0])' "$j3") || return 1
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/builds/$id" 2>/dev/null >"$LOGS/component-failed.html" &&
      grep -q 'data-tab="dockerfile"' "$LOGS/component-failed.html" && grep -q 'st-failed' "$LOGS/component-failed.html" &&
      grep -q 'RUN exit 3' "$LOGS/component-failed.html"
  }
  check "the console's page for the failed build shows its Dockerfile with the failed line" eventually 60 comp_failed_page

  # A context with the job's .git in it (no .dockerignore, COPY . ...): the
  # same commit built again reruns the copy, since every checkout writes
  # its own .git, and the console says so instead of "unclear".
  local ck1 ck2 cs1 cs2 cj2
  gl POST "/projects/$app_id/repository/commits" '{"branch":"checkout","start_branch":"main","commit_message":"e2e: .git in the context","actions":[{"action":"delete","file_path":".dockerignore"},{"action":"update","file_path":"Dockerfile","content":"FROM alpine:3.22\nCOPY . /src/\nRUN ls -a /src > /list\n"}]}' >/dev/null \
    || fail "commit the checkout branch"
  read -r ck1 cs1 <<<"$(gl_pipeline "$app_id" checkout 0)"
  gl POST "/projects/$app_id/pipeline" '{"ref":"checkout"}' >/dev/null || fail "start a second checkout pipeline"
  read -r ck2 cs2 <<<"$(gl_pipeline "$app_id" checkout "${ck1:-0}")"
  check "two pipelines of one commit with .git in the context succeed (${cs1:-none}, ${cs2:-none})" test "$cs1 $cs2" = "success success"
  cj2=$(gl_trace "$app_id" "$ck2" build-image "$LOGS/component-checkout-2.trace")
  check "the second one reruns the copy of the context" grep -qE '^Dockerfile steps: [0-9]+ from cache, [1-9][0-9]* run; ' "$LOGS/component-checkout-2.trace"
  check "the job's log says .git is in the build context, and how to keep it out" grep -q '^  note: \.git is in the build context' "$LOGS/component-checkout-2.trace"
  check "a job whose .dockerignore keeps .git out has no such note" eval '! grep -q "note: \.git is in the build context" "$LOGS/component-build-1.trace"'
  comp_checkout() {
    local api=http://$COMP_REL-web.$COMP_NS.svc:8080 id
    id=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "$api/api/v1/builds?limit=50" 2>/dev/null \
      | python3 -c 'import json,sys; print([b["id"] for b in json.load(sys.stdin)["builds"] if b.get("job") == int(sys.argv[1])][0])' "$cj2") || return 1
    # The build's page has the console settle the reason with GitLab.
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$api/builds/$id" 2>/dev/null >"$LOGS/component-checkout.html" || return 1
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "$api/api/v1/builds?limit=50" 2>/dev/null \
      | python3 -c 'import json,sys; b = [b for b in json.load(sys.stdin)["builds"] if b["id"] == int(sys.argv[1])][0]["reason"]
sys.exit(0 if b["kind"] == "files-changed" and b.get("paths") == [".git"] else 1)' "$id" &&
      grep -q "the job&#39;s <code>.git</code> changed\|the job.s <code>.git</code> changed" "$LOGS/component-checkout.html"
  }
  check "the console names the job's .git as why the same commit rebuilt the copy" eventually 120 comp_checkout

  # context-source git in a private project: the build job checks nothing
  # out, the build node fetches the pipeline's commit itself with the job's
  # token (folder svc as the context), while a job without the component
  # in the same pipeline still gets its checkout. A new commit rebuilds
  # only what reads the context, and the console tells it from a changed
  # Dockerfile; the same commit again comes from the cache.
  local git_id g1 g2 g3 gs1 gs2 gs3 gj2
  mkdir -p "$LOGS/component-files/app-git/svc/src"
  cp "$LOGS/component-files/app/Dockerfile" "$LOGS/component-files/app-git/svc/Dockerfile"
  echo hello >"$LOGS/component-files/app-git/svc/src/app.txt"
  cat >"$LOGS/component-files/app-git/.gitlab-ci.yml" <<EOF_GIT
include:
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: sha256-$(openssl dgst -sha256 -binary "$ROOT/ci/gitlab/build.yml" | base64 | tr -d '\n')
    inputs:
      runner-tags: [e2e-component]
      context: svc
      context-source: git

checked-out:
  stage: build
  tags: [e2e-component]
  image: alpine:3.22
  script:
    - test -f svc/src/app.txt && echo "CHECKOUT PRESENT"
EOF_GIT
  git_id=$(gl POST /projects '{"name":"app-git","visibility":"private","initialize_with_readme":true}' | jv 'v["id"]') \
    && gl_commit "$git_id" main main "$LOGS/component-files/app-git" >/dev/null || { fail "the git-context project"; return; }
  read -r g1 gs1 <<<"$(gl_pipeline "$git_id" main 0)"
  check "context-source git: the private project's pipeline succeeds (${gs1:-none})" test "$gs1" = success
  gl_trace "$git_id" "$g1" build-image "$LOGS/component-git-1.trace" >/dev/null
  gl_trace "$git_id" "$g1" checked-out "$LOGS/component-git-checkout.trace" >/dev/null
  check "context-source git: the build job checks nothing out, the build node fetches the commit" \
    eval 'grep -q "Skipping Git repository setup" "$LOGS/component-git-1.trace" &&
      grep -qE "^Dockerfile steps: [0-9]+ from cache, [1-9][0-9]* run; context sent: none, fetched from git by the build node in [0-9.]+s$" "$LOGS/component-git-1.trace"'
  check "context-source git: a job without the component still gets the checkout" \
    eval '! grep -q "Skipping Git repository setup" "$LOGS/component-git-checkout.trace" && grep -qx "CHECKOUT PRESENT" "$LOGS/component-git-checkout.trace"'
  check "context-source git: the job token never reaches the job log" eval '! grep -q "gitlab-ci-token:" "$LOGS/component-git-1.trace"'

  gl POST "/projects/$git_id/repository/commits" '{"branch":"main","commit_message":"e2e: change the app","actions":[{"action":"update","file_path":"svc/src/app.txt","content":"changed\n"}]}' >/dev/null \
    || fail "commit a change to the git-context project"
  read -r g2 gs2 <<<"$(gl_pipeline "$git_id" main "$g1")"
  check "context-source git: the next commit's pipeline succeeds (${gs2:-none})" test "$gs2" = success
  gj2=$(gl_trace "$git_id" "$g2" build-image "$LOGS/component-git-2.trace")
  check "context-source git: the next commit rebuilds only what reads the context" \
    grep -qE '^Dockerfile steps: [1-9][0-9]* from cache, [1-9][0-9]* run; context sent: none, (fetched from git by the build node in [0-9.]+s|the build node had this commit already)$' "$LOGS/component-git-2.trace"
  # The commit is the build context, not a change of the Dockerfile: the
  # first rebuilt step is the COPY, and the console settles it by GitLab's
  # comparison of the two commits, naming the changed file inside the
  # context's folder.
  comp_git_reason() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/api/v1/builds?limit=50" 2>/dev/null \
      | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
r = (b[0].get("reason") or {}) if b else {}
print(r)
sys.exit(0 if r.get("kind") == "files-changed" and r.get("step", "").endswith(" 3/4]") and r.get("paths") == ["svc/src/app.txt"] else 1)' "$gj2" >"$LOGS/component-git-reason.txt"
  }
  check "context-source git: the console explains the rebuild by the changed file in the context (GitLab's comparison)" eventually 180 comp_git_reason

  gl POST "/projects/$git_id/pipeline" '{"ref":"main"}' >/dev/null || fail "run the git-context pipeline again"
  read -r g3 gs3 <<<"$(gl_pipeline "$git_id" main "$g2")"
  gl_trace "$git_id" "$g3" build-image "$LOGS/component-git-3.trace" >/dev/null
  check "context-source git: the same commit again comes from the cache (${gs3:-none})" \
    eval '[ "$gs3" = success ] && grep -qE "^Dockerfile steps: [1-9][0-9]* from cache, 0 run; " "$LOGS/component-git-3.trace"'

  # context-source git, the edges: four builds of one commit at once (one
  # fetch per repository on a daemon), the repository root as the context
  # with a Dockerfile elsewhere, a target and two platforms (one record per
  # platform, merged), a folder with a space in its name, .dockerignore not
  # applied (documented), a Dockerfile outside the context refused before
  # any build, a tag pipeline and a retried job.
  local edge_id e1 es1 e2 es2 ej
  mkdir -p "$LOGS/component-files/app-edge/build" "$LOGS/component-files/app-edge/web app"
  printf 'FROM --platform=$BUILDPLATFORM alpine:3.22 AS gen\nARG TARGETPLATFORM\nRUN mkdir /out && echo "$TARGETPLATFORM" > /out/platform\nFROM alpine:3.22 AS final\nCOPY --from=gen /out /out\nCOPY app.txt /app.txt\nFROM final AS unused\nRUN exit 7\n' \
    >"$LOGS/component-files/app-edge/build/Containerfile"
  echo edge >"$LOGS/component-files/app-edge/app.txt"
  echo ignored >"$LOGS/component-files/app-edge/ignored.txt"
  printf 'ignored.txt\n' >"$LOGS/component-files/app-edge/.dockerignore"
  printf 'FROM alpine:3.22\nCOPY . /ctx\nRUN if test -f /ctx/ignored.txt; then echo IGNORED-PRESENT; fi\n' >"$LOGS/component-files/app-edge/Dockerfile.ignore"
  printf 'FROM alpine:3.22\nCOPY index.txt /index.txt\nRUN cat /index.txt\n' >"$LOGS/component-files/app-edge/web app/Dockerfile"
  echo space >"$LOGS/component-files/app-edge/web app/index.txt"
  local integ
  integ="sha256-$(openssl dgst -sha256 -binary "$ROOT/ci/gitlab/build.yml" | base64 | tr -d '\n')"
  cat >"$LOGS/component-files/app-edge/.gitlab-ci.yml" <<EOF_EDGE
include:
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: $integ
    inputs: {job-name: build-root, runner-tags: [e2e-component], context-source: git, context: ".", dockerfile: build/Containerfile, target: final, platform: "linux/amd64,linux/arm64", push: false}
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: $integ
    inputs: {job-name: build-space, runner-tags: [e2e-component], context-source: git, context: "web app/", images: "\$CI_REGISTRY_IMAGE/space:\$CI_COMMIT_SHORT_SHA"}
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: $integ
    inputs: {job-name: build-ignore, runner-tags: [e2e-component], context-source: git, context: ./, dockerfile: Dockerfile.ignore, push: false}
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: $integ
    inputs: {job-name: build-outside, runner-tags: [e2e-component], context-source: git, context: "web app", dockerfile: build/Containerfile, push: false}
  - remote: http://$COMP_GL/root/component/-/raw/main/build.yml
    integrity: $integ
    inputs: {job-name: build-local, runner-tags: [e2e-component], context: "web app", push: false}

# With native clone the runner says "Cloning repository" for clone and
# "Fetching changes" for fetch (the project's default): the two tell apart.
variables:
  GIT_STRATEGY: clone
  FF_USE_GIT_NATIVE_CLONE: "true"

build-outside:
  allow_failure: true
EOF_EDGE
  edge_id=$(gl POST /projects '{"name":"app-edge","visibility":"private","initialize_with_readme":true}' | jv 'v["id"]') \
    && gl_commit "$edge_id" main main "$LOGS/component-files/app-edge" >/dev/null || { fail "the git edge project"; return; }
  read -r e1 es1 <<<"$(gl_pipeline "$edge_id" main 0)"
  check "context-source git edges: the pipeline of five parallel builds succeeds, the refused one allowed to fail (${es1:-none})" test "$es1" = success
  for ej in build-root build-space build-ignore build-outside build-local; do
    gl_trace "$edge_id" "$e1" "$ej" "$LOGS/component-edge-$ej.trace" >/dev/null
  done
  check "context-source git edges: the root as the context, another Dockerfile, a target and two platforms" \
    eval 'grep -qE "^Dockerfile steps: [0-9]+ from cache, [1-9][0-9]* run; context sent: none, (fetched from git by the build node in [0-9.]+s|the build node had this commit already)$" "$LOGS/component-edge-build-root.trace" &&
      grep -qE "^#[0-9]+ \[linux/amd64 " "$LOGS/component-edge-build-root.trace" && grep -qE "^#[0-9]+ \[linux/arm64 " "$LOGS/component-edge-build-root.trace" &&
      ! grep -qE "^#[0-9]+ \[.*RUN exit 7" "$LOGS/component-edge-build-root.trace" &&
      grep -qE "^#[0-9]+ \[internal\] load git source .*/root/app-edge\.git\?ref=ci-accelerator&checksum=[0-9a-f]{40}&fetch-by-commit=true$" "$LOGS/component-edge-build-root.trace"'
  check "context-source git edges: the pipeline's GIT_STRATEGY clone stays for a local job, git jobs still check nothing out" \
    eval 'grep -q "^Cloning repository" "$LOGS/component-edge-build-local.trace" && ! grep -q "^Fetching changes" "$LOGS/component-edge-build-local.trace" && ! grep -q "Skipping Git repository setup" "$LOGS/component-edge-build-local.trace" &&
      grep -q "Skipping Git repository setup" "$LOGS/component-edge-build-space.trace" && ! grep -q "Cloning repository" "$LOGS/component-edge-build-space.trace" &&
      grep -qE "^Dockerfile steps: .*context sent: [0-9.]+[kMG]?B$" "$LOGS/component-edge-build-local.trace"'
  check "context-source git edges: a context folder with a space in its name" \
    eval 'grep -qE "^#[0-9]+ [0-9.]+ space$" "$LOGS/component-edge-build-space.trace" && grep -qE "^Dockerfile steps: " "$LOGS/component-edge-build-space.trace"'
  check "context-source git edges: .dockerignore is not applied to a git context (as documented)" \
    grep -qE '^#[0-9]+ [0-9.]+ IGNORED-PRESENT$' "$LOGS/component-edge-build-ignore.trace"
  check "context-source git edges: a Dockerfile outside the context fails the job before any build" \
    eval 'grep -q "^context-source git: the Dockerfile .*must be inside the context" "$LOGS/component-edge-build-outside.trace" && ! grep -qE "^#[0-9]+ " "$LOGS/component-edge-build-outside.trace" &&
      [ "$(gl GET "/projects/$edge_id/pipelines/$e1/jobs" | jv "[j[\"status\"] for j in v if j[\"name\"] == \"build-outside\"][0]")" = failed ]'
  # Both platforms' records of the root build reach the console as one
  # build with steps of its own.
  comp_edge_console() {
    local job
    job=$(gl GET "/projects/$edge_id/pipelines/$e1/jobs" | jv '[j["id"] for j in v if j["name"] == "build-root"][0]') || return 1
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/api/v1/builds?limit=100" 2>/dev/null \
      | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
sys.exit(0 if len(b) == 1 and b[0]["steps"].get("built") else 1)' "$job"
  }
  check "context-source git edges: the console stores the two-platform build as one build" eventually 90 comp_edge_console

  # A tag pipeline builds the tag's commit; a retried job builds it again
  # from the cache.
  gl POST "/projects/$edge_id/repository/tags" '{"tag_name":"v1.0.0","ref":"main"}' >/dev/null || fail "tag the git edge project"
  read -r e2 es2 <<<"$(gl_pipeline "$edge_id" v1.0.0 0)"
  gl_trace "$edge_id" "$e2" build-space "$LOGS/component-edge-tag.trace" >/dev/null
  check "context-source git edges: a tag pipeline builds the tag's commit (${es2:-none})" \
    eval '[ "$es2" = success ] && grep -qE "^Dockerfile steps: [1-9][0-9]* from cache, 0 run; " "$LOGS/component-edge-tag.trace"'
  ej=$(gl GET "/projects/$edge_id/pipelines/$e2/jobs" | jv '[j["id"] for j in v if j["name"] == "build-space"][0]')
  gl POST "/projects/$edge_id/jobs/$ej/retry" >/dev/null || fail "retry a git-context job"
  comp_edge_retry() {
    local st
    st=$(gl GET "/projects/$edge_id/pipelines/$e2/jobs" | jv "[j['status'] for j in v if j['name'] == 'build-space' and j['id'] != $ej][0]") || return 1
    case "$st" in success | failed | canceled) [ "$st" = success ] ;; *) return 1 ;; esac
  }
  check "context-source git edges: a retried job succeeds" eventually 180 comp_edge_retry

  # A new commit that changes a file in the folder with a space: the
  # console finds the build context by its percent-encoded folder and names
  # the changed file (GitLab's comparison, inside the folder only).
  local e3 es3 sj
  gl POST "/projects/$edge_id/repository/commits" '{"branch":"main","commit_message":"e2e: change web app","actions":[{"action":"update","file_path":"web app/index.txt","content":"changed\n"}]}' >/dev/null \
    || fail "commit a change in the folder with a space"
  read -r e3 es3 <<<"$(gl_pipeline "$edge_id" main "$e1")"
  sj=$(gl GET "/projects/$edge_id/pipelines/$e3/jobs" | jv '[j["id"] for j in v if j["name"] == "build-space"][0]')
  comp_edge_space_reason() {
    kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$COMP_REL-web.$COMP_NS.svc:8080/api/v1/builds?limit=200" 2>/dev/null \
      | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
r = (b[0].get("reason") or {}) if b else {}
print(r)
sys.exit(0 if r.get("kind") == "files-changed" and r.get("paths") == ["web app/index.txt"] else 1)' "$sj" >"$LOGS/component-edge-space-reason.txt"
  }
  check "context-source git edges: a change in the folder with a space is named by the console (${es3:-none})" \
    eventually 180 comp_edge_space_reason

  hc uninstall "$COMP_REL" -n "$COMP_NS" --wait --timeout 5m >/dev/null 2>&1 || fail "uninstall the component box"
  kc -n "$COMP_NS" delete pvc "$COMP_REL-controller-data" --ignore-not-found >/dev/null 2>&1
  kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$COMP_REL,ci-accelerator.io/component=buildkit" --ignore-not-found >/dev/null 2>&1
  if [ "$KEEP" != 1 ]; then
    "$ROOT/ci/gitlab/test/gitlab.sh" down "$COMP_GL"
    rm -rf "$COMP_GL_DIR"; COMP_GL_DIR=""
  fi
}

# route_job <name> <node> <project> <pipeline> <job> [seconds] [daemon IP]:
# a CI job's pod on <node>, annotated as the runner annotates its pods,
# that asks which daemon it reaches through the router (ROUTED_TO <pod>)
# and builds a step of its project through it (the step sleeps <seconds>).
# With a daemon IP it goes to that daemon directly instead (needs the
# e2e-direct policy). Log in $LOGS/route-<name>.log; returns once the pod
# ended.
route_job() {
  local name=$1
  route_pod "$@" || return 1
  route_wait "$name"
}

route_pod() {
  local name=$1 node=$2 project=$3 pipeline=$4 job=$5 sleep=${6:-0} tp
  local addr="tcp://$BOX_REL-router.$BOX_NS.svc:1234 --tlsdir /certs"
  [ -z "${7:-}" ] || addr="tcp://$7:1234 --tlsdir /certs --tlsservername $BOX_REL-buildkit.$BOX_NS.svc"
  tp=$(expected_traceparent "http://fake-gitlab.$NS.svc/" "$pipeline" "$job")
  kc -n "$BOX_JOBS_NS" delete pod "route-$name" --ignore-not-found --wait=true >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: route-$name
  labels: {ci-accelerator.io/component: ci-job}
  annotations:
    job.runner.gitlab.com/id: "$job"
    job.runner.gitlab.com/url: "http://fake-gitlab.$NS.svc/e2e/route-$project/-/jobs/$job"
    job.runner.gitlab.com/name: "build-$name"
    job.runner.gitlab.com/sha: "$(printf '%040d' "$pipeline")"
    project.runner.gitlab.com/id: "$project"
    ci-accelerator.io/pipeline-id: "$pipeline"
    ci-accelerator.io/project-path: e2e/route-$project
spec:
  nodeName: $node
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
  containers:
    - name: job
      image: $IMAGE
      command: [sh, -c]
      args:
        - >-
          export TRACEPARENT=$tp &&
          echo "ROUTED_TO \$(buildctl --addr $addr debug workers -v | sed -n 's/.*worker.hostname:[[:space:]]*//p' | head -n 1)" &&
          mkdir -p /tmp/ctx &&
          printf 'FROM alpine:3.22\nRUN echo route-$project-$ROUTE_ID && sleep $sleep && echo ROUTE_STEP_BUILT \$(cat /proc/sys/kernel/random/uuid)\n' > /tmp/ctx/Dockerfile &&
          buildctl --addr $addr
          build --frontend dockerfile.v0 --local context=/tmp/ctx --local dockerfile=/tmp/ctx --progress plain
      volumeMounts:
        - {name: certs, mountPath: /certs, readOnly: true}
  volumes:
    - {name: certs, secret: {secretName: $BOX_REL-buildkit-client}}
YAML
}

route_wait() {
  local name=$1
  kc -n "$BOX_JOBS_NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/route-$name" --timeout=300s >/dev/null 2>&1
  local rc=$?
  kc -n "$BOX_JOBS_NS" logs "route-$name" >"$LOGS/route-$name.log" 2>&1
  return $rc
}

# routed_to <name>: the daemon pod the job reached; built <name>: whether
# it ran its step (else it came from the cache).
routed_to() { sed -n 's/^ROUTED_TO //p' "$LOGS/route-$1.log" | head -n 1; }
built() { grep -Eq '^#[0-9]+ [0-9.]+ ROUTE_STEP_BUILT [0-9a-f-]+$' "$LOGS/route-$1.log"; }
# run_id <name>: the id the job's step printed when it ran (BuildKit sends
# a shared step's output to every build that waits for it).
run_id() { sed -n 's/^#[0-9]* [0-9.]* ROUTE_STEP_BUILT \([0-9a-f-]*\)$/\1/p' "$LOGS/route-$1.log" | head -n 1; }

# box_daemon_on <node>: the box's daemon pod on <node>.
box_daemon_on() {
  kc -n "$BOX_NS" get pods -l "app.kubernetes.io/instance=$BOX_REL,ci-accelerator.io/component=buildkit" \
    -o jsonpath="{range .items[?(@.spec.nodeName=='$1')]}{.metadata.name}{end}"
}

# box_daemon_ip <node>: the pod IP of the box's daemon on <node>.
box_daemon_ip() {
  kc -n "$BOX_NS" get pods -l "app.kubernetes.io/instance=$BOX_REL,ci-accelerator.io/component=buildkit" \
    -o jsonpath="{range .items[?(@.spec.nodeName=='$1')]}{.status.podIP}{end}"
}

# hash_node <project>: the build node the router's rendezvous hash gives a
# project with no warm node (sha256 of "<instance>/<project>|<node>", the
# highest first 8 bytes wins).
hash_node() {
  python3 - "$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)/$1" $BUILD_NODES <<'PY'
import hashlib, sys
key, nodes = sys.argv[1], sys.argv[2:]
print(max(sorted(nodes), key=lambda n: hashlib.sha256((key + "|" + n).encode()).digest()[:8]))
PY
}

# route_page <job> <text>: the build page of the job's build says why the
# router chose its node (<text>, a pattern for grep).
route_page() {
  local id
  id=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=200" 2>/dev/null \
    | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
print(b[0]["id"] if b else "")' "$1")
  [ -n "$id" ] || return 1
  kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/builds/$id" 2>/dev/null \
    | grep -q "$2"
}

# route_warm <project> <node>: the controller's view for the routers, read
# as a router reads it, has the project warm on <node>.
route_warm() {
  local port=$((${E2E_UI_PORT:-18431} + 8)) pf token rc=1
  token=$(kc -n "$BOX_NS" create token "$BOX_REL-router" --audience ci-accelerator-controller --duration 10m 2>/dev/null)
  kubectl --context "$CTX" -n "$BOX_NS" port-forward "deploy/$BOX_REL-controller" "$port:8443" >"$LOGS/box-route-warm-port-forward.log" 2>&1 &
  pf=$!
  route_warm_has() {
    curl -ksS -H "Authorization: Bearer $token" "https://127.0.0.1:$port/internal/v1/route/warm" 2>/dev/null >"$LOGS/box-route-warm.json" &&
      python3 - "$LOGS/box-route-warm.json" "$1" "$2" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
key, node = sys.argv[2], sys.argv[3]
sys.exit(0 if any(p["project"]["instance"] + "/" + str(p["project"]["id"]) == key and any(a["node"] == node for a in p["activity"])
                  for p in w.get("projects") or []) else 1)
PY
  }
  eventually 15 quiet curl -ksS -o /dev/null "https://127.0.0.1:$port/healthz" && eventually 30 route_warm_has "$1" "$2" && rc=0
  kill "$pf" 2>/dev/null
  wait "$pf" 2>/dev/null
  return $rc
}

# e2e_direct apply|delete: a test-only policy that opens the box's daemons
# to its jobs namespace, which the box's own admits through the router only.
e2e_direct() {
  if [ "$1" = delete ]; then
    kc -n "$BOX_NS" delete networkpolicy e2e-direct --ignore-not-found >/dev/null
    return
  fi
  kc -n "$BOX_NS" apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: e2e-direct}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/instance: $BOX_REL, ci-accelerator.io/component: buildkit}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $BOX_JOBS_NS}}}]
      ports: [{port: 1234, protocol: TCP}]
YAML
}

# box_router: the box's CI jobs reach the daemons through the build router,
# which sends a project's builds to the node where its cache is.
box_router() {
  local a b c d1 want gen w i instance
  a=$(echo "$BUILD_NODES" | awk '{print $1}'); b=$(echo "$BUILD_NODES" | awk '{print $2}'); c=$(echo "$BUILD_NODES" | awk '{print $3}')
  [ -n "$c" ] || c=$a
  next_id; ROUTE_ID=$ID
  check "the router runs on every build node" \
    eventually 30 eval '[ "$(kc -n "$BOX_NS" get ds "$BOX_REL-router" -o jsonpath={.status.numberReady})" = "$(echo $BUILD_NODES | wc -w | tr -d " ")" ]'
  # A project whose cache is on node b while its hash picks another node:
  # only the routers' view of where projects built can send its later jobs
  # to b (the hash, which a router without that view falls back to, would
  # not). Its first build goes to b's daemon directly; the policy for that
  # goes again at once, so the checks below see the box's own.
  w=5003; i=0
  while [ "$(hash_node "$w")" = "$b" ] && [ "$i" -lt 50 ]; do w=$((w + 1)); i=$((i + 1)); done
  instance=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)
  e2e_direct apply
  route_job w0 "$b" "$w" 9570 9571 0 "$(box_daemon_ip "$b")" || fail "a job straight to a daemon (see $LOGS/route-w0.log)"
  e2e_direct delete
  check "project $w (hash: $(hash_node "$w")) built on node b's daemon ($(routed_to w0))" \
    test -n "$(routed_to w0)" -a "$(routed_to w0)" = "$(box_daemon_on "$b")" -a "$(hash_node "$w")" != "$b"
  # A new project's parallel jobs start on two nodes, through two routers:
  # they meet on the project's daemon by hash, and share its step.
  route_pod p1a "$a" 5001 9500 9501 6 || { fail "start a routed job"; return; }
  route_pod p1b "$b" 5001 9500 9502 6 || { fail "start a routed job"; return; }
  route_wait p1a; route_wait p1b
  want=$(box_daemon_on "$(hash_node 5001)")
  check "a new project's jobs on two nodes meet on its daemon by hash ($(routed_to p1a), $(routed_to p1b); hash: $want)" \
    test -n "$want" -a "$(routed_to p1a)" = "$want" -a "$(routed_to p1b)" = "$want"
  check "they share the step: it ran once ($(run_id p1a), $(run_id p1b))" \
    eval '[ -n "$(run_id p1a)" ] && [ "$(run_id p1a)" = "$(run_id p1b)" ]'
  d1=$want
  # Later jobs of a project go where it built, from any node, from cache.
  # The controller tells the routers (they read its view every 5 s and it
  # reuses an answer for 2 s), so a job before that would go by hash.
  check "the controller tells the routers that project $w is warm on node b" route_warm "$instance/$w" "$b"
  sleep 12
  route_job p1c "$c" "$w" 9510 9511 || { fail "a routed job (see $LOGS/route-p1c.log)"; return; }
  check "a later job of the project goes to the node it built on ($(routed_to p1c); node b's: $(box_daemon_on "$b"))" \
    test "$(routed_to p1c)" = "$(box_daemon_on "$b")"
  check "and finds its step in the cache" eval '! built p1c'
  check "the build page says the router chose the node that holds the project's cache" \
    eventually 30 route_page 9511 "whose cache holds layers of the project (the job ran on $c)"
  # A connection from a pod the router does not know (no job): its node's daemon.
  kc -n "$BOX_JOBS_NS" delete pod route-unknown --ignore-not-found --wait=true >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" run route-unknown --image="$IMAGE" --restart=Never \
    --overrides="{\"spec\":{\"nodeName\":\"$b\",\"terminationGracePeriodSeconds\":0,\"automountServiceAccountToken\":false,
      \"containers\":[{\"name\":\"c\",\"image\":\"$IMAGE\",\"command\":[\"sh\",\"-c\",
        \"buildctl --addr tcp://$BOX_REL-router.$BOX_NS.svc:1234 --tlsdir /certs debug workers -v | sed -n 's/.*worker.hostname:[[:space:]]*//p' | head -n 1; buildctl --addr tcp://\$(getent hosts $BOX_REL-buildkit-headless.$BOX_NS.svc | head -n 1 | cut -d' ' -f1):1234 --tlsdir /certs --tlsservername $BOX_REL-buildkit.$BOX_NS.svc --timeout 5 debug workers >/dev/null 2>&1 && echo DIRECT_OK || echo DIRECT_REFUSED\"],
        \"volumeMounts\":[{\"name\":\"certs\",\"mountPath\":\"/certs\",\"readOnly\":true}]}],
      \"volumes\":[{\"name\":\"certs\",\"secret\":{\"secretName\":\"$BOX_REL-buildkit-client\"}}]}}" >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/route-unknown --timeout=120s >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" logs route-unknown >"$LOGS/route-unknown.log" 2>&1
  check "a pod that is no CI job reaches its own node's daemon" test "$(head -n 1 "$LOGS/route-unknown.log")" = "$(box_daemon_on "$b")"
  # The jobs' certificate still opens the daemons, but only the routers
  # (and the controller) may connect to them.
  check "a CI job cannot reach a daemon around the router" grep -qx DIRECT_REFUSED "$LOGS/route-unknown.log"
  # The controller away: the routers keep their last view.
  kc -n "$BOX_NS" scale deploy "$BOX_REL-controller" --replicas 0 >/dev/null
  kc -n "$BOX_NS" wait --for=delete pod -l "app.kubernetes.io/instance=$BOX_REL,app.kubernetes.io/component=controller" --timeout=120s >/dev/null 2>&1
  # From node a: its router has not routed this project itself, so only
  # the controller's last view sends the job to b.
  route_job p1d "$a" "$w" 9520 9521 || fail "a routed job without the controller (see $LOGS/route-p1d.log)"
  check "without the controller a job still goes to its project's node ($(routed_to p1d))" test "$(routed_to p1d)" = "$(box_daemon_on "$b")"
  kc -n "$BOX_NS" scale deploy "$BOX_REL-controller" --replicas 1 >/dev/null
  kc -n "$BOX_NS" rollout status deploy "$BOX_REL-controller" --timeout=180s >/dev/null 2>&1 || fail "the controller did not come back"
  kc -n "$BOX_NS" logs -l "app.kubernetes.io/instance=$BOX_REL,app.kubernetes.io/component=router" --prefix --tail=-1 \
    >"$LOGS/box-router.log" 2>&1
  # A router rollout while a build runs through it: the build finishes.
  route_pod drain "$a" 5002 9530 9531 25 || { fail "start a long routed job"; return; }
  check "a long build starts through the router" eventually 60 eval 'kc -n "$BOX_JOBS_NS" logs route-drain 2>/dev/null | grep -q "^#[0-9]* [0-9.]* route-5002"'
  gen=$(kc -n "$BOX_NS" get ds "$BOX_REL-router" -o jsonpath='{.metadata.generation}')
  kc -n "$BOX_NS" rollout restart ds "$BOX_REL-router" >/dev/null
  check "a router rollout lets the running build finish" route_wait drain
  check "it builds its step" built drain
  check "the router rollout completes" quiet kc -n "$BOX_NS" rollout status ds "$BOX_REL-router" --timeout=600s
  # New routers know nothing of their own: the controller's view still
  # sends the project's job to b.
  check "jobs are routed again after the rollout" route_job p1e "$a" "$w" 9540 9541
  check "to their project's node ($(routed_to p1e))" test "$(routed_to p1e)" = "$(box_daemon_on "$b")"
  [ "$(kc -n "$BOX_NS" get ds "$BOX_REL-router" -o jsonpath='{.metadata.generation}')" -gt "$gen" ] || info "the router's generation did not change"
  # With zones (one per node on kind), a job's build stays in its zone even
  # where its project is warm elsewhere.
  if hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" --reuse-values --set control-plane.router.zones=true \
      --wait --timeout 6m >"$LOGS/box-router-zones.log" 2>&1 &&
    kc -n "$BOX_NS" rollout status ds "$BOX_REL-router" --timeout=300s >/dev/null 2>&1; then
    route_job p1z "$b" 5001 9560 9561 || fail "a routed job with zones (see $LOGS/route-p1z.log)"
    check "with zones a job stays in its zone ($(routed_to p1z), its node's: $(box_daemon_on "$b"))" \
      test "$(routed_to p1z)" = "$(box_daemon_on "$b")" -a "$(routed_to p1z)" != "$d1"
  else
    fail "turn the router's zones on (see $LOGS/box-router-zones.log)"
  fi
  kc -n "$BOX_JOBS_NS" delete pod -l ci-accelerator.io/component=ci-job --field-selector=status.phase!=Running --ignore-not-found >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" delete pod route-unknown --ignore-not-found >/dev/null 2>&1
}

# box_ui: the browser checks of test/ui against the box's console, which
# by now has real daemons, a job through the runner and the settle
# pipelines.
box_ui() {
  local node=${E2E_NODE:-} port=${E2E_UI_PORT:-18431} pf ok=0
  if [ -z "$node" ]; then
    # The trailing slash: under make e2e-copy .tools is a symlink, which
    # find would not enter.
    node=$(find "$ROOT/.tools/" -maxdepth 3 -path '*/node-v*/bin/node' 2>/dev/null | sort | tail -n 1)
    [ -n "$node" ] || node=$(command -v node || true)
  fi
  if [ -z "$node" ] || ! "$node" -e 'process.exit(typeof WebSocket === "undefined" ? 1 : 0)' 2>/dev/null; then
    if [ "${E2E_UI:-}" = 1 ]; then fail "browser checks: no Node >= 22 (make ui-tools)"; else info "browser checks skipped: no Node >= 22 (make ui-tools)"; fi
    return
  fi
  kubectl --context "$CTX" -n "$BOX_NS" port-forward "svc/$BOX_REL-web" "$port:8080" >"$LOGS/box-ui-port-forward.log" 2>&1 &
  pf=$!
  eventually 15 quiet curl -fsS "http://127.0.0.1:$port/healthz" || { fail "browser checks: no port-forward to the console"; kill "$pf" 2>/dev/null; return; }
  if "$node" "$ROOT/test/ui/ui.mjs" --base "http://127.0.0.1:$port" >"$LOGS/box-ui.log" 2>&1; then ok=1; fi
  kill "$pf" 2>/dev/null; wait "$pf" 2>/dev/null
  if [ "$ok" = 0 ] && grep -q 'no Chrome found' "$LOGS/box-ui.log" && [ "${E2E_UI:-}" != 1 ]; then
    info "browser checks skipped: no Chrome"
    return
  fi
  check "the console's pages pass the browser checks ($(tail -n 1 "$LOGS/box-ui.log" | sed 's/^# //'))" [ "$ok" = 1 ]
  [ "$ok" = 1 ] || grep '^FAIL' "$LOGS/box-ui.log" | head -n 10 | while read -r l; do info "$l"; done
}

# box_cache: GitLab's cache: in S3 (SeaweedFS in the e2e namespace) for the
# box's runner and a runner tier, turned on by an upgrade: a job misses and
# uploads, the next finds it, and a job on the tier finds it too (one
# folder per release and GitLab); the console is told the folder and lists
# it.
box_cache() {
  local s3="s3.$NS.svc:8333" inst id1 out
  inst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)
  kc -n "$NS" apply -f - >/dev/null <<EOF_S3
apiVersion: v1
kind: Pod
metadata: {name: s3, labels: {app: s3}}
spec:
  # No S3_PORT=tcp://... from the Service: SeaweedFS reads it as its flag.
  enableServiceLinks: false
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: seaweedfs
      image: $S3_IMAGE
      args: [mini, -dir=/data]
      env:
        - {name: AWS_ACCESS_KEY_ID, value: e2ecacheaccess}
        - {name: AWS_SECRET_ACCESS_KEY, value: e2ecachesecret123}
        - {name: S3_BUCKET, value: runner-cache}
      ports: [{containerPort: 8333}]
      # The bucket exists a moment after the health check says ready.
      readinessProbe:
        exec: {command: [sh, -c, 'curl -fsS -o /dev/null -I --aws-sigv4 aws:amz:us-east-1:s3 -u "\$AWS_ACCESS_KEY_ID:\$AWS_SECRET_ACCESS_KEY" http://127.0.0.1:8333/\$S3_BUCKET']}
        periodSeconds: 2
        timeoutSeconds: 5
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
  volumes: [{name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: s3}
spec:
  selector: {app: s3}
  ports: [{port: 8333, targetPort: 8333}]
EOF_S3
  kc -n "$NS" wait --for=condition=Ready pod/s3 --timeout=300s >/dev/null || { fail "the S3 store for the cache is not ready"; return; }
  kc -n "$BOX_NS" create secret generic e2e-runner-cache --from-literal=accesskey=e2ecacheaccess --from-literal=secretkey=e2ecachesecret123 \
    --dry-run=client -o yaml | kc apply -f - >/dev/null
  kc -n "$BOX_NS" create secret generic e2e-runner-tier --from-literal=runner-token=glrt-e2e-tier-deploy --dry-run=client -o yaml | kc apply -f - >/dev/null
  local cache='{"secretName":"e2e-runner-cache","s3":{"server":"'"$s3"'","bucket":"runner-cache","region":"us-east-1","insecure":true,"pathStyle":true}}'
  hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" --reuse-values \
    --set-json "gitlab-runner.runners.cache=$cache" \
    --set-json 'runnerTiers={"deploy":{"nodes":"build","concurrent":2,"token":{"existingSecret":"e2e-runner-tier"},"resources":{"requests":{"cpu":"50m","memory":"64Mi"},"limits":{"memory":"512Mi"}},"cache":'"$cache"',"manager":{"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"}]}}}' \
    --set control-plane.caches.every=15s --wait --timeout 6m >"$LOGS/box-cache-upgrade.log" 2>&1 \
    || { fail "turn on the runner cache and a tier (see $LOGS/box-cache-upgrade.log)"; return; }
  check "the tier's runner pod is ready" eventually 60 eval '[ "$(kc -n "$BOX_NS" get deploy "$BOX_REL-runner-deploy" -o jsonpath={.status.readyReplicas})" = 1 ]'
  # The main runner restarted with the cache settings; until its old pod
  # is gone it still asks the stand-in GitLab for jobs, without them.
  check "only the main runner's new pod asks for jobs" \
    eventually 180 eval '[ "$(kc -n "$BOX_NS" get pods -l "app=$BOX_REL-gitlab-runner" --no-headers 2>/dev/null | wc -l | tr -d " ")" = 1 ]'
  # A job with cache: keyword, as GitLab sends it.
  cache_spec() {
    python3 - "$IMAGE" "$1" <<'PY'
import json, sys
spec = {"image": sys.argv[1], "pipeline_id": 790, "cache": [{"key": "e2e-cache", "untracked": False, "policy": "pull-push", "paths": ["cached"], "when": "on_success"}],
        "script": ['if [ -f cached/stamp ]; then echo "CACHE_HIT $(cat cached/stamp)"; else echo CACHE_MISS; mkdir -p cached; echo "job $CI_JOB_ID" > cached/stamp; fi']}
if sys.argv[2]:
    spec["runner"] = sys.argv[2]
print(json.dumps(spec))
PY
  }
  JOB_SPEC=$(cache_spec "")
  run_job cache-1 "$BOX_JOBS_NS"
  # shellcheck disable=SC2034 # read by the eval'd checks below
  id1=$(job_id cache-1)
  check "a job with cache: misses and uploads to S3 (box/<GitLab>/project/<id>/<key>)" \
    eval 'job_printed cache-1 CACHE_MISS && grep -q "Uploading cache.zip to http://$s3/runner-cache/$BOX_REL/$inst/project/1/e2e-cache" "$LOGS/job-cache-1.trace" && grep -q "^Created cache" "$LOGS/job-cache-1.trace"'
  run_job cache-2 "$BOX_JOBS_NS"
  check "the next job finds the cache, with its size in the log" \
    eval 'job_printed cache-2 "CACHE_HIT job $id1" && grep -q "^Successfully extracted cache" "$LOGS/job-cache-2.trace" && grep -qE "Downloading cache [0-9.]+ ?[kKMG]?B/" "$LOGS/job-cache-2.trace"'
  JOB_SPEC=$(cache_spec glrt-e2e-tier-deploy)
  run_job cache-tier "$BOX_JOBS_NS"
  check "a job on the tier runs on the tier's runner and finds the same cache" \
    eval 'grep -q "on $BOX_REL-deploy" "$LOGS/job-cache-tier.trace" && job_printed cache-tier "CACHE_HIT job $id1"'
  out=$(kc -n "$NS" exec s3 -- sh -c 'curl -s --aws-sigv4 aws:amz:us-east-1:s3 -u "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" "http://127.0.0.1:8333/runner-cache?list-type=2"' 2>/dev/null)
  check "the bucket holds one archive for the project, shared by both runners" \
    test "$(printf '%s' "$out" | grep -o "<Key>$BOX_REL/$inst/project/1/e2e-cache</Key>" | wc -l | tr -d ' ')" = 1
  check "the controller is told the folder and lists it" \
    eventually 120 eval 'kc -n "$BOX_NS" logs deploy/"$BOX_REL-controller" 2>/dev/null | grep "\"cache listed\"" | grep -q "\"store\":\"$s3/runner-cache/$BOX_REL/$inst\",\"objects\":1"'
  JOB_SPEC=$(job_spec 778)
}

# box_signin: the console with sign-in through the stand-in GitLab, turned
# on by an upgrade. The test plays the browser: it brings GitLab's answer
# (a code naming a person) to the console's callback itself.
box_signin() {
  local port=${E2E_SIGNIN_PORT:-18432} pf inst url alice bob
  url="http://localhost:$port"
  inst=$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)
  kc -n "$BOX_NS" create secret generic e2e-console-oauth --from-literal=client-id=e2e-console \
    --from-literal=client-secret=e2e-console-secret --dry-run=client -o yaml | kc apply -f - >/dev/null
  kc -n "$BOX_NS" create secret generic e2e-console-session --from-literal=key="$(head -c 32 /dev/urandom | base64)" \
    --dry-run=client -o yaml | kc apply -f - >/dev/null
  hc upgrade "$BOX_REL" "$ROOT/charts/ci-accelerator" -n "$BOX_NS" --reuse-values --set "global.console.url=$url" \
    --set control-plane.signIn.enabled=true --set control-plane.signIn.sessionKey.existingSecret=e2e-console-session \
    --set-json 'control-plane.signIn.gitlab=[{"existingSecret":"e2e-console-oauth","admins":["id:1"]}]' \
    --wait --timeout 5m >"$LOGS/box-signin-upgrade.log" 2>&1 \
    || { kc -n "$BOX_NS" logs deploy/"$BOX_REL-controller" --all-containers >"$LOGS/box-signin-controller.log" 2>&1
         kc -n "$BOX_NS" describe pods -l "app.kubernetes.io/instance=$BOX_REL,app.kubernetes.io/name=control-plane" >"$LOGS/box-signin-control-plane-pods.txt" 2>&1
         fail "turn on the console's sign-in (see $LOGS/box-signin-upgrade.log, box-signin-controller.log)"; return; }
  check "the install notes give the OAuth application's redirect URI" \
    grep -q "fake-gitlab.$NS.svc/: $url/auth/callback/$inst" "$LOGS/box-signin-upgrade.log"
  kubectl --context "$CTX" -n "$BOX_NS" port-forward "svc/$BOX_REL-web" "$port:8080" >"$LOGS/box-signin-port-forward.log" 2>&1 &
  pf=$!
  eventually 30 quiet curl -fsS "$url/healthz" || { fail "sign-in: no port-forward to the console"; kill "$pf" 2>/dev/null; return; }
  check "with sign-in, a page sends to sign in" \
    test "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "$url/")" = "302 $url/auth/sign-in?to=%2F"
  check "with sign-in, data needs a session" test "$(curl -s -o /dev/null -w '%{http_code}' "$url/search-index")" = 401
  # A chat app's fetcher stays on the sign-in page: a card without a
  # project, its image where global.console.url says, whatever the Host.
  box_signin_preview() {
    curl -s -A "TelegramBot (like TwitterBot)" -H "Host: elsewhere.example" "$url/auth/sign-in?to=%2F" >"$LOGS/box-signin-preview.html" &&
      grep -q '<meta property="og:title" content="ci-accelerator console">' "$LOGS/box-signin-preview.html" &&
      grep -q "<meta property=\"og:image\" content=\"$url/static/og.png" "$LOGS/box-signin-preview.html"
  }
  check "with sign-in, a link preview is the sign-in page's card, addressed by global.console.url" box_signin_preview
  # sign_in <person>: the session cookie, after the console's round trip
  # through the stand-in GitLab (code exchange, the person's account).
  sign_in() {
    local h login state
    h=$(curl -s -o /dev/null -D - "$url/auth/sign-in/$inst?to=/" | tr -d '\r')
    login=$(printf '%s\n' "$h" | sed -n 's/^[Ss]et-[Cc]ookie: \(__Host-ci-login=[^;]*\).*/\1/p')
    state=$(printf '%s\n' "$h" | sed -n 's/^[Ll]ocation: .*[?&]state=\([^&]*\).*/\1/p')
    curl -s -o /dev/null -D - -H "Cookie: $login" "$url/auth/callback/$inst?code=$1&state=$state" | tr -d '\r' \
      | sed -n 's/^[Ss]et-[Cc]ookie: \(__Host-ci-session=[^;]*\).*/\1/p'
  }
  alice=$(sign_in alice)
  bob=$(sign_in bob)
  check "people sign in through GitLab (PKCE, state, code exchange)" test -n "$alice" -a -n "$bob"
  curl -s -H "Cookie: $alice" "$url/" >"$LOGS/box-signin-alice.html"
  check "the sidebar names who is signed in" grep -q '@alice' "$LOGS/box-signin-alice.html"
  check "alice, whose token reads the project's jobs, opens the job's pipeline" \
    test "$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $alice" "$url/pipelines/$inst/778")" = 200
  curl -s -H "Cookie: $bob" "$url/" >"$LOGS/box-signin-bob.html"
  check "bob, whose token does not, sees no project and is told why" \
    eval 'grep -q "No project you can read builds here" "$LOGS/box-signin-bob.html" && ! grep -q "/pipelines/$inst/" "$LOGS/box-signin-bob.html"'
  check "bob gets not found for that pipeline" \
    test "$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $bob" "$url/pipelines/$inst/778")" = 404
  check "the JSON API answers admins only" \
    test "$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $alice" "$url/api/v1/builds")" = 403
  check "a sign-out posted from another site is refused" \
    test "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Cookie: $alice" -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' "$url/auth/sign-out")" = 403
  check "signing out" \
    test "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -X POST -H "Cookie: $alice" -H "Origin: $url" -H 'Sec-Fetch-Site: same-origin' "$url/auth/sign-out")" = "303 $url/auth/sign-in?e=out"
  check "signing out revokes the token at GitLab" \
    eval 'kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://fake-gitlab.$NS.svc/e2e/revoked" 2>/dev/null | grep -q "at-alice-"'
  check "the session ends with it" test "$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $alice" "$url/")" = 302
  kill "$pf" 2>/dev/null
  wait "$pf" 2>/dev/null
}

# settle_job <pipeline> <job> <node> <files ConfigMap>: a CI job pod as the
# runner makes one (labels, annotations, trace context), pinned to <node>
# and building on that node's daemon, so jobs of one pipeline can be put on
# different nodes.
settle_job() {
  # ctx: the context folder the job names, as the CI component does (the
  # files are the same here; the console may compare only builds of one).
  local pipeline=$1 job=$2 node=$3 files=$4 ctx=${5:-.} ip tp
  ip=$(box_daemon_ip "$node")
  [ -n "$ip" ] || { fail "no daemon of the box on $node"; return 1; }
  tp=$(expected_traceparent "http://fake-gitlab.$NS.svc/" "$pipeline" "$job")
  kc -n "$BOX_JOBS_NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: settle-$job
  labels: {ci-accelerator.io/component: ci-job}
  annotations:
    job.runner.gitlab.com/id: "$job"
    job.runner.gitlab.com/url: "http://fake-gitlab.$NS.svc/e2e/settle/-/jobs/$job"
    job.runner.gitlab.com/name: "build-$job"
    job.runner.gitlab.com/sha: "$(printf '%040d' "$pipeline")"
    project.runner.gitlab.com/id: "4242"
    ci-accelerator.io/pipeline-id: "$pipeline"
    ci-accelerator.io/project-path: e2e/settle
spec:
  nodeName: $node
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  containers:
    - name: job
      image: $IMAGE
      command: [sh, -c]
      args:
        - >-
          export TRACEPARENT=$tp &&
          buildctl --addr tcp://$ip:1234 --tlsdir /certs --tlsservername $BOX_REL-buildkit.$BOX_NS.svc
          build --frontend dockerfile.v0 --local context=/src --local dockerfile=/src --progress plain
          --opt ci-accelerator.io/context=$ctx
      volumeMounts:
        - {name: certs, mountPath: /certs, readOnly: true}
        - {name: src, mountPath: /src, readOnly: true}
  volumes:
    - {name: certs, secret: {secretName: $BOX_REL-buildkit-client}}
    - name: src
      configMap:
        name: $files
        items: [{key: Dockerfile, path: Dockerfile}, {key: app, path: files/app.txt}]
YAML
  kc -n "$BOX_JOBS_NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/settle-$job" --timeout=180s >/dev/null \
    || { kc -n "$BOX_JOBS_NS" logs "settle-$job" >"$LOGS/settle-$job.log" 2>&1; fail "job $job did not build (see $LOGS/settle-$job.log)"; return 1; }
}

# settle_reason <job>: the console's reason kind for the job's build, and
# whether it names the job that settled it ("kind by").
settle_reason() {
  kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=200" 2>/dev/null \
    | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
r = (b[0].get("reason") or {}) if b else {}
print(r.get("kind", "none"), "by" if r.get("by") else "-")' "$1"
}

# settle_stored <job>: the console has a build of the job (one from the
# cache has no reason, so settle_reason cannot tell).
settle_stored() {
  kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=200" 2>/dev/null \
    | python3 -c 'import json,sys
sys.exit(0 if any(x.get("job") == int(sys.argv[1]) for x in json.load(sys.stdin)["builds"]) else 1)' "$1"
}

# box_settle: reasons that need two daemons. A rebuild on a node that never
# built the target is blamed on the node only when another job of the same
# pipeline found the step in the cache on its own node; when such a job had
# to rebuild the step on its own node too, the files changed.
# box_console_policy: the box's console admits other namespaces (the checks
# above read it from $JOBS_NS) but not its own CI jobs or its daemons (RUN
# steps share their network): without sign-in it shows every project.
box_console_policy() {
  local url="http://$BOX_REL-web.$BOX_NS.svc:8080/healthz"
  kc -n "$BOX_JOBS_NS" delete pod np-probe --ignore-not-found --wait=true >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" run np-probe --image="$IMAGE" --restart=Never \
    --overrides="{\"spec\":{\"nodeName\":\"$BUILD_NODE\",\"terminationGracePeriodSeconds\":0,
      \"containers\":[{\"name\":\"np-probe\",\"image\":\"$IMAGE\",\"command\":[\"sleep\",\"600\"],
        \"securityContext\":{\"allowPrivilegeEscalation\":false}}]}}" >/dev/null 2>&1
  kc -n "$BOX_JOBS_NS" wait --for=condition=Ready pod/np-probe --timeout=120s >/dev/null 2>&1 \
    || { fail "start a pod in the box's jobs namespace"; return; }
  # A positive control from the same pod: it resolves the console's name,
  # so a timeout below is the policy, not a broken pod network.
  check "a pod in the box's jobs namespace has a network (control)" \
    quiet kc -n "$BOX_JOBS_NS" exec np-probe -- nslookup "$BOX_REL-web.$BOX_NS.svc.cluster.local"
  check "a pod in the box's jobs namespace cannot reach the console" refused_console "$BOX_JOBS_NS" np-probe "" "$url"
  kc -n "$BOX_JOBS_NS" delete pod np-probe --wait=false >/dev/null 2>&1
  local daemon
  daemon=$(kc -n "$BOX_NS" get pods -l app.kubernetes.io/instance="$BOX_REL",ci-accelerator.io/component=buildkit \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  check "a daemon has a network (control)" \
    quiet kc -n "$BOX_NS" exec "$daemon" -c buildkitd -- nslookup "$BOX_REL-web.$BOX_NS.svc.cluster.local"
  check "a daemon (and so every RUN step) cannot reach the console" refused_console "$BOX_NS" "$daemon" buildkitd "$url"
  check "a pod in another namespace reaches the console" \
    quiet kc -n "$JOBS_NS" exec client-build -- wget -q -T 5 -O- "$url"
}

# box_split: the control plane runs as a controller (the store and the
# sessions, one pod) and a web (the pages, two pods) that reads its API
# over HTTPS and proves who it is with a ServiceAccount token the
# controller checks with Kubernetes.
box_split() {
  check "the web runs as two pods apart from the controller" \
    eval '[ "$(kc -n "$BOX_NS" get deploy "$BOX_REL-web" -o jsonpath="{.status.readyReplicas}" 2>/dev/null)" = 2 ]'
  # Who may call: through a port-forward, which a NetworkPolicy does not see.
  local port=$((${E2E_UI_PORT:-18431} + 7)) pf
  kubectl --context "$CTX" -n "$BOX_NS" port-forward "deploy/$BOX_REL-controller" "$port:8443" >"$LOGS/box-api-port-forward.log" 2>&1 &
  pf=$!
  eventually 15 quiet curl -ksS -o /dev/null "https://127.0.0.1:$port/healthz" \
    || { fail "no port-forward to the controller's API"; kill "$pf" 2>/dev/null; return; }
  api_status() {
    if [ -n "$1" ]; then
      curl -ks -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "https://127.0.0.1:$port/internal/v1/config"
    else
      curl -ks -o /dev/null -w '%{http_code}' "https://127.0.0.1:$port/internal/v1/config"
    fi
  }
  check "the controller's health check answers without a token (the kubelet's probe)" \
    test "$(curl -ks -o /dev/null -w '%{http_code}' "https://127.0.0.1:$port/healthz")" = 200
  check "the controller's API refuses a call without a token" test "$(api_status "")" = 401
  local web other wrong
  web=$(kc -n "$BOX_NS" create token "$BOX_REL-web" --audience ci-accelerator-controller --duration 10m 2>/dev/null)
  other=$(kc -n "$BOX_NS" create token default --audience ci-accelerator-controller --duration 10m 2>/dev/null)
  wrong=$(kc -n "$BOX_NS" create token "$BOX_REL-web" --duration 10m 2>/dev/null)
  check "the controller's API answers the web's ServiceAccount" test "$(api_status "$web")" = 200
  check "the controller's API refuses another ServiceAccount of its namespace" test "$(api_status "$other")" = 403
  check "the controller's API refuses the web's token made for another audience" test "$(api_status "$wrong")" = 401
  kill "$pf" 2>/dev/null
  # Its certificate can never act as a client of the daemons.
  kc -n "$BOX_NS" get secret "$BOX_REL-controller-tls" -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >"$LOGS/box-api.crt" 2>/dev/null
  check "the API's certificate is for server auth only" \
    eval 'openssl x509 -in "$LOGS/box-api.crt" -noout -text 2>/dev/null | grep -A1 "Extended Key Usage" | grep -q "Server Authentication" && ! openssl x509 -in "$LOGS/box-api.crt" -noout -text | grep -A1 "Extended Key Usage" | grep -q "Client Authentication"'
  # Who may connect (NetworkPolicy): the web's pods only. An HTTP request
  # to the HTTPS port gets Go's 400 when it arrives, nothing when refused.
  local api="http://$BOX_REL-controller.$BOX_NS.svc:8443/healthz" wpod
  wpod=$(kc -n "$BOX_NS" get pods -l "app.kubernetes.io/name=control-plane,app.kubernetes.io/component=web,app.kubernetes.io/instance=$BOX_REL" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  kc -n "$BOX_NS" debug "pod/$wpod" --image="$IMAGE" --container=e2e-api-probe --profile=general -- \
    sh -c "wget -q -T 5 -O- $api 2>&1; sleep 1" >/dev/null 2>&1
  web_reach() { case "$(kc -n "$BOX_NS" logs "$wpod" -c e2e-api-probe 2>/dev/null)" in *" 400 "*) return 0 ;; esac; return 1; }
  check "the web's pods reach the controller's API (control)" eventually 30 web_reach
  # api_probe <namespace> <pod> <container or "">: "reached" (Go's 400),
  # "refused" (wget got no connection) or "error" (the probe itself failed:
  # no such pod or container, a pod going away, no wget). wget exits 1 on
  # the 400, so its output is caught first: in a pipe with pipefail that
  # exit status would hide grep's match.
  api_probe() {
    local c=() out
    [ -n "$2" ] || { echo error; return; }
    [ -n "$3" ] && c=(-c "$3")
    out=$(kc -n "$1" exec "$2" ${c[@]+"${c[@]}"} -- wget -q -T 5 -O- "$api" 2>&1)
    case "$out" in *" 400 "*) echo reached; return ;; esac
    if wget_refused "$out"; then echo refused; else echo error; fi
  }
  check "a pod in another namespace cannot reach the controller's API" test "$(api_probe "$JOBS_NS" client-build "")" = refused
  local daemon
  daemon=$(kc -n "$BOX_NS" get pods -l app.kubernetes.io/instance="$BOX_REL",ci-accelerator.io/component=buildkit \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  check "a daemon has a network (control)" \
    quiet kc -n "$BOX_NS" exec "$daemon" -c buildkitd -- nslookup "$BOX_REL-controller.$BOX_NS.svc.cluster.local"
  check "a daemon (and so every RUN step) cannot reach the controller's API" test "$(api_probe "$BOX_NS" "$daemon" buildkitd)" = refused
  # The web keeps nothing: a rolling restart of it loses nothing; the
  # controller keeps its store across a restart, and the web follows it.
  local before after
  before=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=1000" 2>/dev/null \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["builds"]))' 2>/dev/null)
  kc -n "$BOX_NS" rollout restart deploy/"$BOX_REL-web" >/dev/null 2>&1
  check "a rolling restart of the web completes" quiet kc -n "$BOX_NS" rollout status deploy/"$BOX_REL-web" --timeout=120s
  kc -n "$BOX_NS" rollout restart deploy/"$BOX_REL-controller" >/dev/null 2>&1
  check "a restart of the controller completes" quiet kc -n "$BOX_NS" rollout status deploy/"$BOX_REL-controller" --timeout=180s
  box_builds_kept() {
    after=$(kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/api/v1/builds?limit=1000" 2>/dev/null \
      | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["builds"]))' 2>/dev/null)
    [ -n "$before" ] && [ -n "$after" ] && [ "$after" -ge "$before" ] && [ "$before" -gt 0 ]
  }
  check "the pages show every build again after both restarts (${before:-?} kept)" eventually 90 box_builds_kept
  check "the job's page is there again" eventually 30 quiet box_console_page
}

# refused_console <namespace> <pod> <container or ""> <url>: wget from that
# pod gets no connection within 5 s. Only wget's own words count: a failed
# exec (no such pod or container, a pod going away) or an HTTP error from
# the console is no refusal.
refused_console() {
  [ -n "$2" ] || return 1
  local c=() out
  [ -n "$3" ] && c=(-c "$3")
  out=$(kc -n "$1" exec "$2" ${c[@]+"${c[@]}"} -- wget -q -T 5 -O- "$4" 2>&1) && return 1
  wget_refused "$out"
}

# wget_refused <output>: busybox wget gave up connecting, by its timeout (a
# NetworkPolicy drops the packets) or a refused connection.
wget_refused() {
  case "$1" in *"wget: download timed out"* | *"wget: can't connect to remote host"*) return 0 ;; esac
  return 1
}

box_settle() {
  local a b
  a=$(echo "$BUILD_NODES" | awk '{print $1}'); b=$(echo "$BUILD_NODES" | awk '{print $2}')
  # These jobs pick their daemon themselves (the console's reasoning, not
  # the router's, is checked here).
  e2e_direct apply
  box_settle_jobs "$a" "$b"
  e2e_direct delete
}

box_settle_jobs() {
  local a=$1 b=$2
  local df
  df=$'FROM alpine:3.22\nCOPY files/ /files/\nRUN cat /files/app.txt && echo SETTLE_BUILT\n'
  next_id
  kc -n "$BOX_JOBS_NS" create configmap settle-v1 --from-literal=Dockerfile="$df" --from-literal=app="one $ID" >/dev/null
  kc -n "$BOX_JOBS_NS" create configmap settle-v2 --from-literal=Dockerfile="$df" --from-literal=app="two $ID" >/dev/null
  kc -n "$BOX_JOBS_NS" create configmap settle-v3 --from-literal=Dockerfile="$df" --from-literal=app="three $ID" >/dev/null
  # Pipeline 9100 builds on node a; in 9200 the same files go to node b
  # (cold: the cache is on a) and then to node a (from cache).
  settle_job 9100 9101 "$a" settle-v1 || return
  settle_job 9200 9201 "$b" settle-v1 || return
  settle_job 9200 9202 "$a" settle-v1 || return
  check "a rebuild on another node is blamed on the node when a job of the pipeline found the step in its node's cache" \
    eventually 60 eval '[ "$(settle_reason 9201)" = "other-node by" ]'
  # Pipeline 9300 changes the file: rebuilt on node a, where the target was
  # built last, so on node b the files changed too, not the node.
  settle_job 9300 9302 "$a" settle-v2 || return
  settle_job 9300 9301 "$b" settle-v2 || return
  check "a rebuild on another node is put down to the files when a job of the pipeline rebuilt the step on its own node" \
    eventually 60 eval '[ "$(settle_reason 9301)" = "files-changed by" ]'
  check "the job's page says it was not the job's change" \
    eventually 30 eval 'kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$BOX_REL-web.$BOX_NS.svc:8080/jobs/$(expected_traceparent "http://fake-gitlab.$NS.svc/" 1 1 | cut -c6-11)/9201" 2>/dev/null | grep -q "Not your change"'
  # A job that found the step in its node's cache but read another context
  # folder (one Dockerfile for several services) proves nothing.
  settle_job 9390 9391 "$a" settle-v3 services/a || return
  settle_job 9400 9401 "$b" settle-v3 services/b || return
  settle_job 9400 9402 "$a" settle-v3 services/a || return
  check "the witness is stored (control)" eventually 60 settle_stored 9402
  sleep 5
  check "a job of the pipeline that read another context folder settles nothing" \
    eval 'r=$(settle_reason 9401); [ "${r% *}" = cache-elsewhere ] && [ "$r" != "cache-elsewhere by" ]'
}

# The last release, as users have it, and this tree. The daemon has its
# cache on hostPath on one node, as in production, and CI jobs go through
# the runner before and after. From 0.2.x (the console before it became
# the control plane, with new names for every object and value) an upgrade
# is refused with the way forward, which the scenario then follows:
# uninstall, install, the cache is still there. From 0.3.0 on: upgraded in
# place with the values users keep (--reuse-values and
# --reset-then-reuse-values), then helm rollback.
s_upgrade() {
  local old_chart old_bk state=$STATE_DIR/upgrade c
  case "$UPGRADE_FROM" in
    0.2.*) step "upgrade: $UPGRADE_FROM from the registry is refused with the way forward, which works" ;;
    *) step "upgrade: $UPGRADE_FROM upgrades in place to this tree and rolls back" ;;
  esac
  ensure_ns "$UPG_NS" privileged
  ensure_fake_gitlab "$UPG_NS" || return
  make -C "$ROOT" deps >"$LOGS/upgrade-deps.log" 2>&1 || { fail "make deps (see $LOGS/upgrade-deps.log)"; return; }
  e2e_image upgrade || return
  if [ -n "$UPGRADE_FROM_DIR" ]; then
    old_chart=$UPGRADE_FROM_DIR/ci-accelerator-$UPGRADE_FROM.tgz
    old_bk=$UPGRADE_FROM_DIR/buildkit-$UPGRADE_FROM.tgz
    [ -f "$old_chart" ] && [ -f "$old_bk" ] || { fail "no $old_chart or $old_bk"; return; }
    info "the old release from $UPGRADE_FROM_DIR (not the registry, no checksums)"
  else
    # Anonymously, as a user pulls it, and checked against the release.
    rm -rf "$LOGS/upgrade-from"; mkdir -p "$LOGS/upgrade-from"
    for c in ci-accelerator buildkit; do
      if ! HELM_REGISTRY_CONFIG="$LOGS/upgrade-from/registry.json" hc pull "$UPGRADE_FROM_REPO/$c" \
          --version "$UPGRADE_FROM" -d "$LOGS/upgrade-from" >>"$LOGS/upgrade-pull.log" 2>&1; then
        fail "pull $c $UPGRADE_FROM from $UPGRADE_FROM_REPO (see $LOGS/upgrade-pull.log)"; return
      fi
    done
    old_chart=$LOGS/upgrade-from/ci-accelerator-$UPGRADE_FROM.tgz
    old_bk=$LOGS/upgrade-from/buildkit-$UPGRADE_FROM.tgz
    check "the $UPGRADE_FROM packages match their release checksums" \
      test "$(sha256 "$old_chart" | awk '{print $1}')" = "$UPGRADE_FROM_SHA256" \
        -a "$(sha256 "$old_bk" | awk '{print $1}')" = "$UPGRADE_FROM_BUILDKIT_SHA256"
  fi
  docker exec "$BUILD_NODE" mkdir -p "$state" || { fail "mkdir $state on $BUILD_NODE"; return; }
  # One daemon, on the node whose cache the jobs must find again.
  UPG_ARGS=(--set "gitlab-runner.gitlabUrl=http://fake-gitlab.$NS.svc/" --set gitlab-runner.runners.secret=gitlab-runner-token
    --set "global.jobs.namespace=$UPG_JOBS_NS" --set "gitlab-runner.runners.jobNamespace=$UPG_JOBS_NS"
    --set "global.jobs.architecture=$(kc get node "$BUILD_NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')"
    --set-json "global.buildNodes.selector={\"ci-accelerator.io/node-role\":\"build\",\"kubernetes.io/hostname\":\"$BUILD_NODE\"}"
    --set buildkit.storage.type=hostPath --set "buildkit.storage.hostPath.path=$state")
  local old_values=(-f "$ROOT/test/e2e/box-values.yaml")
  for c in $UPGRADE_FROM_VALUES; do old_values+=(-f "$c"); done
  # A published 0.3.x on is pinned by digest as the README tells production
  # installs to: the control plane's image of that release and the disk
  # probe's (the tag its chart runs), both from the released images the
  # charts list. A packaged tree (UPGRADE_FROM_DIR) has no published images.
  UPG_PINNED=0
  case "$UPGRADE_FROM" in
    0.2.*) ;;
    *)
      if [ -z "$UPGRADE_FROM_DIR" ]; then
        local probe_tag probe_digest cp_digest
        probe_tag=$(hc template pin "$old_chart" -n "$UPG_NS" "${old_values[@]}" "${UPG_ARGS[@]}" --api-versions cert-manager.io/v1 2>/dev/null \
          | sed -n 's|.*image: "ghcr.io/hoobiboobi/ci-accelerator:\(v[^"@]*\)"$|\1|p' | sort | uniq -c | sort -n | awk 'NR == 1 {print $2}')
        probe_digest=$(sed -n "s/^$probe_tag: //p" "$ROOT/charts/buildkit/templates/_helpers.tpl")
        cp_digest=$(sed -n "s/^v$UPGRADE_FROM: //p" "$ROOT/charts/buildkit/templates/_helpers.tpl")
        [ -n "$probe_digest" ] && [ -n "$cp_digest" ] \
          || { fail "no released digests for $UPGRADE_FROM (control plane v$UPGRADE_FROM, disk probe ${probe_tag:-not found})"; return; }
        old_values+=(--set "control-plane.image.digest=$cp_digest" --set "buildkit.diskProbe.image.digest=$probe_digest")
        UPG_PINNED=1
      fi
      ;;
  esac
  if ! hc install "$UPG_REL" "$old_chart" -n "$UPG_NS" "${old_values[@]}" "${UPG_ARGS[@]}" --wait --timeout 8m >"$LOGS/upgrade-install.log" 2>&1; then
    fail "install $UPGRADE_FROM (see $LOGS/upgrade-install.log)"; return
  fi
  pass "$UPGRADE_FROM installs${UPGRADE_FROM_DIR:+ from $UPGRADE_FROM_DIR}"
  JOB_SPEC=$(job_spec 901)
  run_job upgrade-before "$UPG_JOBS_NS"
  check "a CI job on $UPGRADE_FROM succeeds" test "$(cat "$LOGS/job-upgrade-before.state")" = success
  UPG_GEN0=$(kc -n "$UPG_NS" get ds "$UPG_REL-buildkit" -o jsonpath='{.metadata.generation}')
  UPG_UIDS0=$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=buildkit" -o jsonpath='{.items[*].metadata.uid}')
  # The pod that runs the job before the upgrade: its build stays stored
  # under it, also when the upgrade replaces the pod (a rollout on purpose).
  UPG_DAEMON0=$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=buildkit" -o jsonpath='{.items[0].metadata.name}')

  case "$UPGRADE_FROM" in
    0.2.*) upgrade_refused ;;
    *) upgrade_in_place ;;
  esac

  hc uninstall "$UPG_REL" -n "$UPG_NS" --wait --timeout 5m >/dev/null 2>&1 || fail "uninstall the upgraded release"
  kc -n "$UPG_NS" delete pvc "$UPG_REL-console-data" "$UPG_REL-controller-data" --ignore-not-found >/dev/null 2>&1

  # The daemons chart on its own: --reuse-values there keeps the old
  # chart's defaults too, so a key it lacks is missing outright.
  local gen0 gen1
  if ! hc install "$UPG_BK_REL" "$old_bk" -n "$UPG_NS" \
      --set "tls.client.namespaces={$UPG_NS}" --wait --timeout 5m >"$LOGS/upgrade-bk-install.log" 2>&1; then
    fail "install the buildkit chart $UPGRADE_FROM (see $LOGS/upgrade-bk-install.log)"
  else
    gen0=$(kc -n "$UPG_NS" get ds "$UPG_BK_REL-buildkit" -o jsonpath='{.metadata.generation}')
    if hc upgrade "$UPG_BK_REL" "$CHART" -n "$UPG_NS" --reuse-values --wait --timeout 5m >"$LOGS/upgrade-bk-reuse.log" 2>&1; then
      pass "the buildkit chart upgrades from $UPGRADE_FROM with --reuse-values"
    else
      fail "the buildkit chart upgrade from $UPGRADE_FROM with --reuse-values (see $LOGS/upgrade-bk-reuse.log)"
    fi
    gen1=$(kc -n "$UPG_NS" get ds "$UPG_BK_REL-buildkit" -o jsonpath='{.metadata.generation}')
    if [ "$UPGRADE_ROLLOUT_EXPECTED" != 1 ]; then
      check "the buildkit chart upgrade does not restart its daemons (generation $gen0 -> $gen1)" test "$gen0" = "$gen1"
    fi
    check "the buildkit chart rolls back to $UPGRADE_FROM" \
      quiet hc rollback "$UPG_BK_REL" 1 -n "$UPG_NS" --wait --timeout 5m
    hc uninstall "$UPG_BK_REL" -n "$UPG_NS" --wait --timeout 5m >/dev/null 2>&1 || true
    kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$UPG_BK_REL,ci-accelerator.io/component=buildkit" --ignore-not-found >/dev/null 2>&1
  fi
  eventually 60 eval '! kc get namespace "$UPG_JOBS_NS" >/dev/null 2>&1' || true
  kc -n "$CM_NS" delete secret -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=buildkit" --ignore-not-found >/dev/null 2>&1
  kc -n "$UPG_NS" wait --for=delete pod -l "app.kubernetes.io/instance=$UPG_REL" --timeout=300s >/dev/null 2>&1 || true
  docker exec "$BUILD_NODE" rm -rf "$state" >/dev/null 2>&1 || true
}

# upg_builds_has_job <service> <job id>: the console's API behind that
# Service lists the job's build.
upg_builds_has_job() {
  kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$1.$UPG_NS.svc:8080/api/v1/builds?limit=1000" 2>/dev/null \
    | python3 -c 'import json,sys; b=json.load(sys.stdin)["builds"]; sys.exit(0 if any(x.get("job") == int(sys.argv[1]) for x in b) else 1)' "$2"
}

# upg_one_build <service> <job id> <daemon>: the console lists exactly one
# build of the job, and under that daemon.
upg_one_build() {
  kc -n "$JOBS_NS" exec client-build -- wget -qO- "http://$1.$UPG_NS.svc:8080/api/v1/builds?limit=1000" 2>/dev/null \
    | python3 -c 'import json,sys
b = [x for x in json.load(sys.stdin)["builds"] if x.get("job") == int(sys.argv[1])]
print("        builds of job %s: %s" % (sys.argv[1], [x["daemon"] for x in b]))
sys.exit(0 if len(b) == 1 and b[0]["daemon"] == sys.argv[2] else 1)' "$2" "$3"
}

# upgrade_refused: a 0.2.x release with its console. Helm must refuse the
# upgrade with the values users keep and with this tree's defaults, change
# nothing, and the way the message gives must work.
upgrade_refused() {
  check "the $UPGRADE_FROM console stores the job's build" eventually 90 upg_builds_has_job "$UPG_REL-console" "$(job_id upgrade-before)"
  local uid0
  # shellcheck disable=SC2034 # read by the eval'd check below
  uid0=$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=console" -o jsonpath='{.items[*].metadata.uid}')
  # --reuse-values keeps the old values tree, console: and all.
  if hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" --reuse-values \
      --wait --timeout 5m >"$LOGS/upgrade-reuse.log" 2>&1; then
    fail "helm upgrade --reuse-values from $UPGRADE_FROM was accepted"
  else
    check "helm upgrade --reuse-values from $UPGRADE_FROM is refused with the way forward" \
      eval 'grep -q "cannot upgrade.* in place" "$LOGS/upgrade-reuse.log" && grep -qF "helm uninstall $UPG_REL -n $UPG_NS" "$LOGS/upgrade-reuse.log"'
  fi
  # This tree's defaults and the user's values in the new shape: the
  # release itself still runs the old console.
  if hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" -f "$ROOT/test/e2e/box-values.yaml" \
      -f "$ROOT/test/e2e/box-control-plane-values.yaml" "${UPG_ARGS[@]}" --wait --timeout 5m >"$LOGS/upgrade-reset.log" 2>&1; then
    fail "helm upgrade from $UPGRADE_FROM with new values was accepted"
  else
    check "helm upgrade from $UPGRADE_FROM with values in the new shape is refused too" \
      eval 'grep -q "has the console of ci-accelerator 0.2.x (Deployment $UPG_REL-console)" "$LOGS/upgrade-reset.log"'
  fi
  check "the refused upgrades change nothing (revision 1, same daemons and console)" \
    eval '[ "$(hc history "$UPG_REL" -n "$UPG_NS" -o json | python3 -c "import json,sys; h=json.load(sys.stdin); print(len(h), h[-1][\"status\"])")" = "1 deployed" ] &&
      [ "$(kc -n "$UPG_NS" get ds "$UPG_REL-buildkit" -o jsonpath="{.metadata.generation}")" = "$UPG_GEN0" ] &&
      [ "$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=console" -o jsonpath="{.items[*].metadata.uid}")" = "$uid0" ]'

  # The way forward, as the message says it.
  hc uninstall "$UPG_REL" -n "$UPG_NS" --wait --timeout 5m >/dev/null 2>&1 || { fail "uninstall $UPGRADE_FROM"; return; }
  kc -n "$UPG_NS" wait --for=delete pod -l "app.kubernetes.io/instance=$UPG_REL" --timeout=300s >/dev/null 2>&1 || true
  eventually 120 eval '! kc get namespace "$UPG_JOBS_NS" >/dev/null 2>&1' || true
  check "the message names the daemons' certificate Secret to delete" grep -qF "delete secret $UPG_REL-buildkit-tls" "$LOGS/upgrade-reuse.log"
  kc -n "$UPG_NS" delete secret "$UPG_REL-buildkit-tls" --ignore-not-found >/dev/null
  if hc install "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" -f "$ROOT/test/e2e/box-values.yaml" \
      -f "$ROOT/test/e2e/box-control-plane-values.yaml" -f "$ROOT/test/e2e/box-disk-probe-values.yaml" "${IMG_TAG_SET[@]}" "${UPG_ARGS[@]}" \
      --wait --timeout 8m >"$LOGS/upgrade-reinstall.log" 2>&1; then
    pass "after helm uninstall this tree installs in the same namespace"
  else
    fail "install this tree after uninstalling $UPGRADE_FROM (see $LOGS/upgrade-reinstall.log)"; return
  fi
  check "the controller and the web run" \
    eval 'kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-controller --timeout=60s >/dev/null && kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-web --timeout=60s >/dev/null'
  check "the old console's store is kept next to the new one until deleted" \
    quiet kc -n "$UPG_NS" get pvc "$UPG_REL-console-data" "$UPG_REL-controller-data"
  run_job upgrade-after "$UPG_JOBS_NS"
  check "a CI job after the reinstall succeeds" test "$(cat "$LOGS/job-upgrade-after.state")" = success
  check "the job after the reinstall finds the cache from before it (hostPath)" \
    eval 'grep -A1 "^#[0-9]* \[.*RUN sleep 2" "$LOGS/job-upgrade-after.trace" | grep -q "^#[0-9]* CACHED$"'
  check "the new console stores the job's build" eventually 90 upg_builds_has_job "$UPG_REL-web" "$(job_id upgrade-after)"
}

# upgrade_in_place: a release with the control plane (0.3.0 on), upgraded
# with the values users keep, then rolled back. The image of this tree is
# not published yet (its tag is the release under test): the one `make
# image` loads into kind stands in, for the control plane and, when this
# tree moved the probe's tag (the probe program changed), for the disk
# probe too; otherwise the probe keeps the old release's image, since
# changing it would itself roll the daemons.
upgrade_in_place() {
  local gen1 gen2 uids1 tree_app tree_probe old_probe daemon0 cp_img=(--set control-plane.image.repository=ci-accelerator --set "control-plane.image.tag=$IMG_TAG"
    --set control-plane.image.digest= --set control-plane.image.pullPolicy=Never)
  tree_probe=$(sed -n 's/.*default "\(v[0-9][^"]*\)" \$img\.tag.*/\1/p' "$ROOT/charts/buildkit/templates/_helpers.tpl")
  old_probe=$(hc get manifest "$UPG_REL" -n "$UPG_NS" 2>/dev/null | sed -n 's|.*image: "ghcr.io/hoobiboobi/ci-accelerator:\(v[^"@]*\).*|\1|p' | sort | uniq -c | sort -n | awk 'NR == 1 {print $2}')
  if [ -n "$tree_probe" ] && [ "$tree_probe" != "$old_probe" ]; then
    cp_img+=(--set buildkit.diskProbe.image.repository=ci-accelerator --set "buildkit.diskProbe.image.tag=$IMG_TAG"
      --set buildkit.diskProbe.image.digest= --set buildkit.diskProbe.image.pullPolicy=Never)
  fi
  check "the $UPGRADE_FROM console stores the job's build" eventually 90 upg_builds_has_job "$UPG_REL-web" "$(job_id upgrade-before)"
  if [ "$UPG_PINNED" = 1 ]; then
    check "$UPGRADE_FROM runs its control plane and disk probe pinned by digest" \
      eval '[ "$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL" -o jsonpath="{range .items[*]}{range .spec.containers[*]}{.image}{\"\n\"}{end}{end}" | grep -c "ci-accelerator:v[^@]*@sha256:")" -ge 4 ]'
    # The README's upgrade command keeps the pinned digest. Under a chart of
    # another version it would run the old release under the new tag: the
    # chart refuses it and names the version it runs.
    tree_app=$(awk '/^appVersion:/ {gsub(/"/, "", $2); print $2; exit}' "$ROOT/charts/control-plane/Chart.yaml")
    # One refusal at a time: the probe's digest is cleared here, the
    # control plane's below.
    hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" --reset-then-reuse-values --dry-run=server \
      --set buildkit.diskProbe.image.digest= >"$LOGS/upgrade-pinned.log" 2>&1
    if [ -n "$tree_probe" ] && [ "$tree_probe" != "$old_probe" ]; then
      hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" --reset-then-reuse-values --dry-run=server \
        --set control-plane.image.digest= >"$LOGS/upgrade-pinned-probe.log" 2>&1
      check "the README's upgrade with the old disk probe digest pinned is refused, naming $tree_probe" \
        grep -qF "is the digest of the $old_probe image, but the disk probe runs $tree_probe" "$LOGS/upgrade-pinned-probe.log"
    fi
    if [ "$tree_app" != "$UPGRADE_FROM" ]; then
      check "the README's upgrade with the old digest pinned is refused, naming v$tree_app" \
        grep -qF "is the digest of the v$UPGRADE_FROM image, but this chart runs v$tree_app: set the digest of v$tree_app" "$LOGS/upgrade-pinned.log"
    else
      check "the README's upgrade with the digest pinned renders (this tree is still v$tree_app)" \
        eval '! grep -q "^Error" "$LOGS/upgrade-pinned.log"'
    fi
  fi
  if hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" --reuse-values "${cp_img[@]}" \
      --wait --timeout 8m >"$LOGS/upgrade-reuse.log" 2>&1; then
    pass "helm upgrade --reuse-values from $UPGRADE_FROM"
  else
    fail "helm upgrade --reuse-values from $UPGRADE_FROM (see $LOGS/upgrade-reuse.log)"; return
  fi
  check "the web runs after the upgrade" \
    eval 'kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-web --timeout=120s >/dev/null'
  check "the controller took over its store without a restart" \
    eval 'kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-controller --timeout=120s >/dev/null && [ "$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/component=controller,app.kubernetes.io/instance=$UPG_REL" -o jsonpath="{.items[*].status.containerStatuses[0].restartCount}")" = 0 ] && ! kc -n "$UPG_NS" logs deploy/"$UPG_REL"-controller 2>/dev/null | grep -qi "database is locked"'
  check "the build stored before the upgrade is still shown" eventually 90 upg_builds_has_job "$UPG_REL-web" "$(job_id upgrade-before)"
  gen1=$(kc -n "$UPG_NS" get ds "$UPG_REL-buildkit" -o jsonpath='{.metadata.generation}')
  uids1=$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=buildkit" -o jsonpath='{.items[*].metadata.uid}')
  if [ "$UPGRADE_ROLLOUT_EXPECTED" = 1 ]; then
    info "daemon rollout expected (UPGRADE_ROLLOUT_EXPECTED=1): generation $UPG_GEN0 -> $gen1"
  else
    check "the upgrade does not restart the daemons (generation $UPG_GEN0 -> $gen1; a rollout on purpose needs UPGRADE_ROLLOUT_EXPECTED=1 and an upgrade note)" \
      test "$UPG_GEN0" = "$gen1" -a "$UPG_UIDS0" = "$uids1"
  fi
  hc get manifest "$UPG_REL" -n "$UPG_NS" --revision 1 >"$LOGS/upgrade-manifest-old.yaml" 2>/dev/null
  hc get manifest "$UPG_REL" -n "$UPG_NS" >"$LOGS/upgrade-manifest-new.yaml" 2>/dev/null
  info "manifest diff $UPGRADE_FROM -> this tree: $(diff "$LOGS/upgrade-manifest-old.yaml" "$LOGS/upgrade-manifest-new.yaml" | grep -c '^[<>]') lines ($LOGS/upgrade-manifest-*.yaml)"
  # The daemon pod is replaced, as a node drain or eviction does: the new
  # pod finds the old one's history on the hostPath and sends it again.
  # The console keeps each build once, under the pod that ran it (0.3.0 and
  # 0.3.1 stored every record a second time). The job after it builds on the
  # new pod, so its history has been read by then.
  daemon0=$(kc -n "$UPG_NS" get pods -l "app.kubernetes.io/instance=$UPG_REL,ci-accelerator.io/component=buildkit" -o jsonpath='{.items[0].metadata.name}')
  kc -n "$UPG_NS" delete pod "$daemon0" --wait --timeout 120s >/dev/null 2>&1 || fail "delete the daemon pod $daemon0"
  kc -n "$UPG_NS" rollout status ds/"$UPG_REL"-buildkit --timeout=180s >/dev/null 2>&1 || fail "the replaced daemon got ready"
  run_job upgrade-after "$UPG_JOBS_NS"
  check "a CI job after the upgrade succeeds" test "$(cat "$LOGS/job-upgrade-after.state")" = success
  check "the job after the upgrade finds the cache from before it" \
    eval 'grep -A1 "^#[0-9]* \[.*RUN sleep 2" "$LOGS/job-upgrade-after.trace" | grep -q "^#[0-9]* CACHED$"'
  check "the console stores the job's build from the replaced daemon" eventually 90 upg_builds_has_job "$UPG_REL-web" "$(job_id upgrade-after)"
  check "the replaced daemon's history is not stored twice: the job before has one build, under $UPG_DAEMON0" \
    upg_one_build "$UPG_REL-web" "$(job_id upgrade-before)" "$UPG_DAEMON0"

  # The recommended way: this tree's defaults plus the user's values.
  if hc upgrade "$UPG_REL" "$ROOT/charts/ci-accelerator" -n "$UPG_NS" --reset-then-reuse-values "${cp_img[@]}" \
      --wait --timeout 8m >"$LOGS/upgrade-reset.log" 2>&1; then
    pass "helm upgrade --reset-then-reuse-values"
  else
    fail "helm upgrade --reset-then-reuse-values (see $LOGS/upgrade-reset.log)"
  fi
  gen2=$(kc -n "$UPG_NS" get ds "$UPG_REL-buildkit" -o jsonpath='{.metadata.generation}')
  if [ "$UPGRADE_ROLLOUT_EXPECTED" = 1 ]; then
    info "--reset-then-reuse-values: generation $gen1 -> $gen2 (this tree's defaults differ on purpose)"
  else
    check "--reset-then-reuse-values after --reuse-values changes nothing (generation $gen1 -> $gen2)" test "$gen1" = "$gen2"
  fi
  check "with this tree's defaults the controller runs" \
    eval 'kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-controller --timeout=60s >/dev/null'

  if hc rollback "$UPG_REL" 1 -n "$UPG_NS" --wait --timeout 8m >"$LOGS/upgrade-rollback.log" 2>&1; then
    pass "helm rollback to $UPGRADE_FROM"
  else
    fail "helm rollback to $UPGRADE_FROM (see $LOGS/upgrade-rollback.log)"
  fi
  run_job upgrade-rolled-back "$UPG_JOBS_NS"
  check "a CI job after the rollback succeeds" test "$(cat "$LOGS/job-upgrade-rolled-back.state")" = success
  check "after the rollback the old controller runs again, on the same store, and shows the build from before" \
    eval 'kc -n "$UPG_NS" rollout status deploy/"$UPG_REL"-controller --timeout=120s >/dev/null && upg_builds_has_job "$UPG_REL-web" "$(job_id upgrade-before)"'
}

s_cache() {
  step "cache: the second build reuses layers and the cache mount"
  local e1 e2
  next_id; build client-build cache --opt "build-arg:BUST=$ID" >"$LOGS/cache-1.log" 2>&1; e1=$?
  next_id; build client-build cache --opt "build-arg:BUST=$ID" >"$LOGS/cache-2.log" 2>&1; e2=$?
  if [ "$e1" = 0 ] && [ "$e2" = 0 ]; then pass "both builds succeed"; else fail "build exit codes $e1/$e2"; fi
  # Without a cold baseline the warm checks would prove nothing.
  if ! deps_cached "$LOGS/cache-1.log" && printed "$LOGS/cache-1.log" CACHE_MOUNT_COLD; then
    pass "first build runs cold (no state from earlier runs)"
  else
    fail "first build was not cold: stale state"
  fi
  check "deps step CACHED on the second build" deps_cached "$LOGS/cache-2.log"
  check "cache mount WARM on the second build" printed "$LOGS/cache-2.log" CACHE_MOUNT_WARM
  # The node's limit is kind's containerd's (2^30 or more): RUN steps get
  # the chart's cap instead (old tools loop over every descriptor).
  next_id; build client-build ulimit --opt "build-arg:BUST=$ID" >"$LOGS/ulimit.log" 2>&1
  check "a RUN step gets the open-files limit the chart sets (1048576)" printed "$LOGS/ulimit.log" "NOFILE 1048576 1048576"
}

s_dedup() {
  step "dedup: two concurrent builds execute a shared step once"
  settle
  local seed pa pb ea eb took ip runs total
  next_id; seed=$ID
  SECONDS=0
  build client-build dedup --opt target=main --opt "build-arg:SEED=$seed" --opt build-arg:WHO=A >"$LOGS/dedup-a.log" 2>&1 & pa=$!
  build client-build dedup --opt target=main --opt "build-arg:SEED=$seed" --opt build-arg:WHO=B >"$LOGS/dedup-b.log" 2>&1 & pb=$!
  BG_PIDS="$BG_PIDS $pa $pb"
  ea=0; eb=0; wait "$pa" || ea=$?; wait "$pb" || eb=$?
  took=$SECONDS
  if [ "$ea" = 0 ] && [ "$eb" = 0 ]; then pass "both builds succeed"; else fail "build exit codes $ea/$eb"; fi
  check "the builds overlapped (${took}s for two 8 s steps)" test "$took" -lt 16
  if grep -A1 'target=/count' "$LOGS/dedup-a.log" "$LOGS/dedup-b.log" | grep -q 'CACHED$'; then
    fail "the shared step came from cache: the check proves nothing"
  else
    pass "neither build took the shared step from cache"
  fi
  # Count executions on every daemon: a fallback to another node would
  # otherwise hide a second execution.
  total=0
  for ip in $(daemon_ips); do
    next_id
    build_at client-build "tcp://$ip:1234" dedup --opt target=read --opt "build-arg:READ_BUST=$ID" >"$LOGS/dedup-read-$ip.log" 2>&1
    runs=$(count_printed "$LOGS/dedup-read-$ip.log" "exec seed=$seed")
    total=$((total + runs))
  done
  check "shared step executed once across all daemons ($total)" test "$total" = 1
}

s_routing() {
  step "routing (PreferSameNode): a client reaches its own node's daemon"
  settle
  local local_daemon ok answer
  local_daemon=$(daemon_on "$BUILD_NODE")
  ok=1
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(who client-build)" = "$local_daemon" ] || ok=0; done
  if [ "$ok" = 1 ] && [ -n "$local_daemon" ]; then
    pass "10/10 requests answered by $local_daemon on $BUILD_NODE"
  else
    fail "requests left the node"
  fi
  answer=$(who client-cp)
  check "client on a node without a daemon falls back (${answer:-nobody})" test -n "$answer"
}

s_local() {
  step "routing (Local): strict node-local, no fallback"
  local local_daemon
  local_daemon=$(daemon_on "$BUILD_NODE")
  hc upgrade "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" --set service.routing=Local \
    --wait --timeout 3m >"$LOGS/upgrade-local.log" 2>&1 || fail "upgrade to routing=Local"
  check "client on a node without a daemon gets no answer (timeout/refused)" eventually 15 no_answer client-cp
  check "client on a build node is still served locally" test "$(who client-build)" = "$local_daemon"
  hc upgrade "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" \
    --wait --timeout 3m >"$LOGS/upgrade-back.log" 2>&1 || fail "upgrade back to defaults"
  eventually 15 has_answer client-cp || true
  settle
}

s_bump() {
  step "upgrades: a chart-version-only bump does not restart the daemons"
  local before after gen_before gen_after bumped
  before=$(pod_uids)
  gen_before=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.metadata.generation}')
  bumped=$LOGS/chart-bump/buildkit
  mkdir -p "$LOGS/chart-bump" && cp -R "$CHART" "$LOGS/chart-bump/"
  sed -i.bak 's/^version: .*/version: 0.0.0-e2e.bump/' "$bumped/Chart.yaml"
  hc upgrade "$REL" "$bumped" -n "$NS" "${INSTALL_ARGS[@]}" --wait --timeout 3m >"$LOGS/bump.log" 2>&1 \
    || fail "upgrade to the bumped chart"
  sleep 5
  after=$(pod_uids)
  gen_after=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.metadata.generation}')
  check "same daemon pods after the bump" test "$before" = "$after"
  check "DaemonSet spec unchanged (generation $gen_before -> $gen_after)" test "$gen_before" = "$gen_after"
  hc upgrade "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" --wait --timeout 3m >"$LOGS/unbump.log" 2>&1 \
    || fail "upgrade back to the chart"
  check "same daemon pods after going back" test "$before" = "$(pod_uids)"
}

s_graceful() {
  step "graceful stop: a running build survives SIGTERM, new requests go elsewhere"
  settle
  local victim victim_ip plong elong t_del fails other out finished_after
  victim=$(daemon_on "$BUILD_NODE")
  victim_ip=$(pod_ip "$victim")
  next_id
  SECONDS=0
  # Straight to the victim: the established stream survives the listener close.
  build_at client-build "tcp://$victim_ip:1234" long --opt "build-arg:BUST=$ID" >"$LOGS/long.log" 2>&1 & plong=$!
  BG_PIDS="$BG_PIDS $plong"
  sleep 8
  t_del=$SECONDS
  kc -n "$NS" delete pod "$victim" --wait=false >/dev/null
  info "t+${t_del}s deleted $victim (preStop sleep, then SIGTERM)"
  # The drain window: new requests through the Service must not be refused.
  fails=0; other=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    out=$(who client-build)
    if [ -z "$out" ]; then fails=$((fails + 1)); elif [ "$out" != "$victim" ]; then other=$out; fi
    sleep 0.5
  done
  check "no request failed during the drain ($fails failures)" test "$fails" = 0
  check "new requests went to another daemon (${other:-none})" test -n "$other"
  elong=0; wait "$plong" || elong=$?
  finished_after=$((SECONDS - t_del))
  if [ "$elong" = 0 ] && printed "$LOGS/long.log" finished; then
    pass "the 45 s build finished ${finished_after}s after the deletion"
  else
    fail "running build aborted (exit $elong, see $LOGS/long.log)"
  fi
  # More than the 30 s default: the chart's terminationGracePeriodSeconds is applied.
  check "it outlived the Kubernetes default grace (30 s)" test "$finished_after" -gt 30
  kc -n "$NS" rollout status "ds/$REL-buildkit" --timeout=180s >/dev/null || fail "daemon not replaced"
  eventually 30 has_daemon "$BUILD_NODE" || true
  info "replacement daemon on $BUILD_NODE: $(daemon_on "$BUILD_NODE")"
  settle
}

s_persist() {
  step "hostPath: a replacement daemon starts with the old cache"
  settle
  next_id; build client-build cache --opt "build-arg:BUST=$ID" >"$LOGS/cache-3.log" 2>&1
  check "build on the current daemon succeeds" test $? = 0
  check "deps step still CACHED" deps_cached "$LOGS/cache-3.log"
  check "cache mount still WARM" printed "$LOGS/cache-3.log" CACHE_MOUNT_WARM
  check "traffic on the local daemon" test "$(who client-build)" = "$(daemon_on "$BUILD_NODE")"
}

s_sigkill() {
  step "crash: SIGKILL in the middle of a build (an OOM kill looks the same)"
  settle
  local d ip before cid pid p e
  d=$(daemon_on "$BUILD_NODE"); ip=$(pod_ip "$d")
  before=$(kc -n "$NS" get pod "$d" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  next_id
  build_at client-build "tcp://$ip:1234" long --opt "build-arg:BUST=$ID" >"$LOGS/sigkill-build.log" 2>&1 & p=$!
  BG_PIDS="$BG_PIDS $p"
  sleep 6
  # Kill exactly this container's buildkitd (other releases may run on the node).
  cid=$(kc -n "$NS" get pod "$d" -o jsonpath='{.status.containerStatuses[0].containerID}' | sed 's|.*://||')
  pid=$(docker exec "$BUILD_NODE" crictl inspect -o go-template --template '{{.info.pid}}' "$cid" 2>/dev/null)
  if [ -z "$pid" ] || ! docker exec "$BUILD_NODE" kill -9 "$pid"; then
    fail "could not SIGKILL $d"; return
  fi
  SIGKILLED_POD=$d
  e=0; wait "$p" || e=$?
  check "the running build fails (exit $e)" test "$e" != 0
  restarted() {
    [ "$(kc -n "$NS" get pod "$d" -o jsonpath='{.status.containerStatuses[0].restartCount}')" -gt "$before" ] \
      && [ "$(kc -n "$NS" get pod "$d" -o jsonpath='{.status.containerStatuses[0].ready}')" = true ]
  }
  check "$d restarted in place and is ready again" eventually 60 restarted
  kc -n "$NS" logs "$d" 2>/dev/null | grep -iE 'reset|corrupt|recover|bak' | head -3 | while read -r line; do info "log: $line"; done
  settle
  next_id; build client-build cache --opt "build-arg:BUST=$ID" >"$LOGS/cache-4.log" 2>&1
  check "build after the crash succeeds" test $? = 0
  check "layer cache survived the SIGKILL" deps_cached "$LOGS/cache-4.log"
  check "cache mount survived the SIGKILL" printed "$LOGS/cache-4.log" CACHE_MOUNT_WARM
}

s_badconfig() {
  step "bad upgrade: a config that crashes buildkitd takes down one node only"
  local rev bad desired available updated broken
  rev=$(hc history "$REL" -n "$NS" --max 1 -o yaml | awk '/^ *revision:/ {print $NF}')
  bad=$LOGS/badconfig.yaml
  # Valid TOML (the chart's render-time check passes), wrong type for buildkit.
  printf 'config:\n  extraConfig: |\n    [registry."e2e.invalid"]\n      mirrors = 5\n' >"$bad"
  hc upgrade "$REL" "$CHART" -n "$NS" "${INSTALL_ARGS[@]}" -f "$bad" >"$LOGS/badconfig-upgrade.log" 2>&1 \
    || fail "helm upgrade with the bad config"
  stalled() {
    desired=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.status.desiredNumberScheduled}')
    available=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.status.numberAvailable}')
    updated=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.status.updatedNumberScheduled}')
    [ "$updated" = 1 ] && [ "$available" = $((desired - 1)) ]
  }
  if eventually 30 stalled; then
    sleep 20
    if stalled; then
      pass "rollout stalled after one node ($available/$desired daemons available)"
    else
      fail "bad config spread: available=$available updated=$updated of $desired"
    fi
  else
    fail "rollout did not stall as expected: available=$available updated=$updated of $desired"
  fi
  broken=$(kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" \
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.containerStatuses[0].ready}{"\n"}{end}' | awk '$2 != "true" {print $1; exit}')
  # buildkitd usually reports the bad key; now and then it panics
  # in the config decoder instead (seen once in CI): both are the config.
  if kc -n "$NS" logs "$broken" 2>/dev/null | grep -qiE 'failed to (load|parse) config|cannot decode|mirrors'; then
    pass "the broken daemon logs the config error"
  elif kc -n "$NS" logs "$broken" 2>/dev/null | grep -q '^panic:'; then
    info "the broken daemon panicked instead of reporting the key: $(kc -n "$NS" logs "$broken" 2>/dev/null | grep -m1 '^panic:' | cut -c1-160)"
    pass "the broken daemon logs the config error (as a panic)"
  else
    info "logs of $broken: $(kc -n "$NS" logs "$broken" 2>&1 | tail -2 | tr '\n' ' ')"
    fail "no config error in the broken daemon's log"
  fi
  next_id; build client-build cache --opt "build-arg:BUST=$ID" >"$LOGS/cache-bad.log" 2>&1
  check "builds are still served meanwhile" test $? = 0
  hc rollback "$REL" "$rev" -n "$NS" --wait --timeout 5m >"$LOGS/rollback.log" 2>&1 || fail "helm rollback"
  kc -n "$NS" rollout status "ds/$REL-buildkit" --timeout=180s >/dev/null
  available=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.status.numberAvailable}')
  desired=$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.status.desiredNumberScheduled}')
  check "helm rollback restores every daemon ($available/$desired)" test "$available" = "$desired"
  settle
}

s_gc() {
  step "gc: buildkit enforces maxUsedSpace (1GB in the e2e values)"
  settle
  local d ip cap bytes
  d=$(daemon_on "$BUILD_NODE"); ip=$(pod_ip "$d")
  cap=1073741824
  next_id
  build_at client-build "tcp://$ip:1234" gc --opt "build-arg:BUST=$ID" >"$LOGS/gc.log" 2>&1
  check "a build writing 1.2 GB of layers succeeds" test $? = 0
  bytes=$(cache_bytes "$ip") || bytes=""
  info "cache right after the build: ${bytes:+$((bytes / 1048576)) MiB}${bytes:-unknown (du failed)}"
  under_cap() { bytes=$(cache_bytes "$ip"); [ -n "$bytes" ] && [ "$bytes" -le "$cap" ]; }
  # GC runs about a second after a build, at most once a minute.
  if eventually 45 under_cap; then
    pass "GC brought the cache under the cap ($((bytes / 1048576)) MiB <= 1024 MiB)"
  else
    fail "cache still above the cap after 90 s ($((bytes / 1048576)) MiB)"
  fi
}

s_debug() {
  step "debug server: not reachable, not even from a RUN step on the daemon"
  local ip
  ip=$(pod_ip "$(daemon_on "$BUILD_NODE")")
  next_id; build client-build debug --opt "build-arg:BUST=$ID" >"$LOGS/debug.log" 2>&1
  check "a RUN step finds :6060 closed" printed "$LOGS/debug.log" DEBUG_CLOSED
  # Positive control: the same exec reaches the daemon's TLS port, so a
  # refused :6060 below is the daemon's answer, not a failed exec or nc.
  if ! kc -n "$JOBS_NS" exec client-build -- nc -z -w 2 "$ip" 1234 >/dev/null 2>&1; then
    fail "control: the job pod does not reach the daemon pod on :1234 (exec or nc failed)"
    return
  fi
  pass "control: the job pod reaches the daemon pod on :1234"
  if kc -n "$JOBS_NS" exec client-build -- nc -z -w 2 "$ip" 6060 >/dev/null 2>&1; then
    fail "the daemon pod answers on :6060"
  else
    pass "the daemon pod does not answer on :6060"
  fi
}

s_probes() {
  step "probes: healthy for the whole run with a dead OTLP backend"
  local restarts unhealthy alive probe_pod out rc probe_s plain_s
  check "the hostile OTEL env is deployed" \
    test -n "$(kc -n "$NS" get ds "$REL-buildkit" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="OTEL_TRACES_EXPORTER")].value}')"
  restarts=$(kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" \
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.containerStatuses[0].restartCount}{"\n"}{end}' \
    | awk -v k="$SIGKILLED_POD" '$1 != k {s += $2} END {print s + 0}')
  check "0 unexpected daemon restarts" test "$restarts" = 0
  # Probe failures of the daemons running now. Pods replaced on purpose
  # (rollouts, deletions) legitimately fail readiness while they drain: the
  # socket is gone after SIGTERM. The SIGKILLed daemon fails it while it
  # restarts.
  alive=" $(kc -n "$NS" get pods -l "app.kubernetes.io/instance=$REL" -o jsonpath='{.items[*].metadata.name}') "
  unhealthy=$(kc -n "$NS" get events --field-selector reason=Unhealthy \
    -o jsonpath='{range .items[*]}{.involvedObject.name}{"\t"}{.message}{"\n"}{end}' \
    | awk -F'\t' -v alive="$alive" -v k="$SIGKILLED_POD" \
        'index(alive, " " $1 " ") && $1 != k && $2 ~ /^(Readiness|Liveness|Startup) probe/' | wc -l | tr -d ' ')
  check "no probe failures ($unhealthy)" test "$unhealthy" = 0
  probe_pod=$(daemon_on "$BUILD_NODE")
  # Run the liveness command exactly as deployed, not a copy of it.
  probe_cmd=()
  while IFS= read -r arg; do probe_cmd+=("$arg"); done < <(kc -n "$NS" get "ds/$REL-buildkit" \
    -o jsonpath='{range .spec.template.spec.containers[0].livenessProbe.exec.command[*]}{@}{"\n"}{end}')
  if [ "${#probe_cmd[@]}" -eq 0 ]; then
    fail "no liveness command found"; return
  fi
  SECONDS=0
  out=$(kc -n "$NS" exec "$probe_pod" -- "${probe_cmd[@]}" 2>&1); rc=$?
  probe_s=$SECONDS
  if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'linux/' && [ "$probe_s" -le 3 ]; then
    pass "deployed probe command answers in ${probe_s}s"
  else
    fail "deployed probe command: rc=$rc after ${probe_s}s"
  fi
  # Positive control: without the guard the same call waits for the trace
  # backend; otherwise this scenario proves nothing.
  SECONDS=0
  kc -n "$NS" exec "$probe_pod" -- buildctl debug workers >/dev/null 2>&1
  plain_s=$SECONDS
  check "control: plain buildctl with the deployed env takes ${plain_s}s (>= 5)" test "$plain_s" -ge 5
}

DURATIONS=""
for s in $ALL_SCENARIOS; do
  if want "$s"; then
    t0=$(date +%s); "s_$s"; DURATIONS="$DURATIONS $s=$(( $(date +%s) - t0 ))s"
  fi
done

# --- result ------------------------------------------------------------------

echo
echo "== result: $PASSED passed, $FAILED failed in $(elapsed) (scenarios:$DURATIONS)"
if [ "$(sysctl -n kern.waketime 2>/dev/null || true)" != "$WAKE_AT_START" ]; then
  echo "WARNING: the host slept during this run; durations include the sleep and timing checks are not meaningful"
fi
printf "%b\n" "$SUMMARY"
[ "$FAILED" = 0 ]
