#!/bin/sh
# Setzt den node.kubernetes.io/out-of-service Taint auf Nodes, die laenger als
# GRACE_SECONDS nicht mehr Ready sind. Der Taint ist der offizielle Weg
# ("Non-Graceful Node Shutdown", GA seit 1.28), damit der kube-controller-manager
#   - RWO-Volumes von der toten Node zwangsweise abloest (Force-Detach) und
#   - die dort haengenden Pods force-deleted,
# sodass Ersatz-Pods ihr Volume auf einer gesunden Node bekommen.
# Ohne das bleibt ein Ceph-RBD-Volume an der toten Node haengen, bis sie zurueckkommt.
#
# Der Taint wird automatisch wieder entfernt, sobald die Node Ready meldet.
set -eu

TAINT_KEY="node.kubernetes.io/out-of-service"
TAINT="${TAINT_KEY}=nodeshutdown:NoExecute"
GRACE_SECONDS="${GRACE_SECONDS:-120}"
INTERVAL_SECONDS="${INTERVAL_SECONDS:-15}"
MAX_UNREADY_NODES="${MAX_UNREADY_NODES:-1}"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

log "started: grace=${GRACE_SECONDS}s interval=${INTERVAL_SECONDS}s max_unready=${MAX_UNREADY_NODES}"

while :; do
  now="$(date -u +%s)"

  # Zeile je Node: name <TAB> ready <TAB> sekunden-seit-wechsel <TAB> bereits-getaintet
  if ! state="$(kubectl get nodes -o json | jq -r --argjson now "$now" --arg key "$TAINT_KEY" '
        .items[]
        | . as $n
        | ($n.status.conditions[]? | select(.type == "Ready")) as $ready
        | [ $n.metadata.name,
            $ready.status,
            (($now - ($ready.lastTransitionTime | fromdateiso8601)) | floor),
            ([($n.spec.taints // [])[] | select(.key == $key)] | length > 0)
          ]
        | @tsv' | tr -d '\r')"; then
    log "konnte Node-Status nicht lesen, neuer Versuch in ${INTERVAL_SECONDS}s"
    sleep "$INTERVAL_SECONDS"
    continue
  fi

  # Mehrere Nodes gleichzeitig weg heisst meist Netzwerk-/API-Problem, nicht ein
  # toter Host. Dann lieber nichts tun, als Volumes im Blindflug abzureissen.
  unready="$(printf '%s\n' "$state" | awk -F'\t' 'NF && $2 != "True"' | wc -l | tr -d ' ')"

  printf '%s\n' "$state" | while IFS="$(printf '\t')" read -r node ready age tainted; do
    [ -n "$node" ] || continue

    if [ "$ready" = "True" ]; then
      if [ "$tainted" = "true" ]; then
        log "node/${node} ist wieder Ready -> entferne ${TAINT_KEY}"
        kubectl taint node "$node" "${TAINT_KEY}-" || log "node/${node}: untaint fehlgeschlagen"
      fi
      continue
    fi

    [ "$tainted" = "false" ] || continue

    if [ "$age" -lt "$GRACE_SECONDS" ]; then
      log "node/${node} seit ${age}s nicht Ready (< ${GRACE_SECONDS}s) -> warte"
      continue
    fi

    if [ "$unready" -gt "$MAX_UNREADY_NODES" ]; then
      log "node/${node} nicht Ready, aber ${unready} Nodes sind weg (> ${MAX_UNREADY_NODES}) -> kein Taint"
      continue
    fi

    log "node/${node} seit ${age}s nicht Ready -> setze ${TAINT}"
    kubectl taint node "$node" "$TAINT" || log "node/${node}: taint fehlgeschlagen"
  done

  sleep "$INTERVAL_SECONDS"
done
