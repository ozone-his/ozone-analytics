#!/bin/sh
#
# Removes Flink checkpoint folders that no job owns any more, then reclaims the space.
#
# Flink keeps only the newest few checkpoints of a running job and deletes a job's checkpoints when
# the job is cancelled. What it never cleans up is a job that did not end cleanly: a crashed or
# rebuilt cluster, or lost recovery metadata. Each such job leaves its folder
# (checkpoints/<job id>/) in the state store for good, and they pile up with every resubmission.
#
# A folder is deleted only when ALL of these hold, so that one wrong signal can never cost a live
# job its checkpoints:
#   1. the Flink cluster answers, has at least one RUNNING job, and gives the same job list twice
#      in a row (so it is not starting up, electing a leader or recovering jobs);
#   2. the folder's job id is not in that list at all, whatever the job's status;
#   3. nothing directly inside the folder is newer than CHECKPOINT_MIN_AGE. A live job writes a new
#      checkpoint folder every interval, so its folder is never this old.
# If the cluster cannot be reached, nothing is deleted.
#
# Runs in the SeaweedFS image, which has the weed shell and curl. Savepoints are never touched.
set -eu

FILER="${SEAWEEDFS_FILER:-seaweedfs:8888}"
MASTER="${SEAWEEDFS_MASTER:-seaweedfs:9333}"
JOBMANAGER="${FLINK_JOBMANAGER:-jobmanager:8081}"
ROOT="/buckets/${FLINK_STATE_BUCKET:-flink-state-bucket}/checkpoints"
MIN_AGE="${CHECKPOINT_MIN_AGE:-86400}"            # seconds a folder must have been untouched
INTERVAL="${CHECKPOINT_CLEAN_INTERVAL:-21600}"    # seconds between runs
DRY_RUN="${CHECKPOINT_CLEAN_DRY_RUN:-false}"      # true = report only, delete nothing
ONCE="${CHECKPOINT_CLEAN_ONCE:-false}"            # true = run once and exit
SETTLE="${CHECKPOINT_CLEAN_SETTLE:-30}"           # seconds between the two job-list reads
RECLAIM_WAIT="${CHECKPOINT_RECLAIM_WAIT:-60}"     # seconds between deleting and vacuuming

log() { echo "$(date -u +%FT%TZ) $*"; }

# Prints the id of every job the cluster knows about, one per line. Fails when the cluster cannot
# be reached or has no RUNNING job, which is what it looks like while it is still coming up.
known_jobs() {
    body=$(curl -sf --max-time 20 "http://${JOBMANAGER}/jobs") || return 1
    echo "$body" | grep -qE '"status" *: *"RUNNING"' || return 1
    echo "$body" | grep -oE '"id" *: *"[0-9a-f]{32}"' | grep -oE '[0-9a-f]{32}' | sort
}

# Prints the entries directly inside a filer folder as "<name> <mtime>", one per line.
list_folder() {
    curl -sf --max-time 60 -H 'Accept: application/json' "http://${FILER}$1/?limit=100000" \
        | grep -oE '"FullPath":"[^"]*","Mtime":"[^"]*"' \
        | sed -E 's#"FullPath":"(.*/)?([^"/]*)","Mtime":"([^"]*)"#\2 \3#'
}

# Seconds since the newest entry directly inside a job folder was written.
folder_age() {
    newest=$(list_folder "$1" | awk '{print $2}' | sort | tail -1)
    [ -n "$newest" ] || { echo 0; return; }      # unreadable or empty: treat as brand new, keep it
    stamp=$(echo "$newest" | cut -c1-19 | tr 'T' ' ')
    echo $(( $(date -u +%s) - $(date -u -d "$stamp" +%s) ))
}

run_once() {
    first=$(known_jobs) || { log "Flink at ${JOBMANAGER} is unreachable or has no running job; deleting nothing."; return 0; }
    sleep "$SETTLE"
    second=$(known_jobs) || { log "Flink at ${JOBMANAGER} stopped answering; deleting nothing."; return 0; }
    [ "$first" = "$second" ] || { log "The job list is still changing; deleting nothing this run."; return 0; }

    folders=$(list_folder "$ROOT" | awk '{print $1}' | grep -E '^[0-9a-f]{32}$' || true)
    kept=0; removed=0
    for id in $folders; do
        if echo "$second" | grep -qx "$id"; then kept=$((kept + 1)); continue; fi
        age=$(folder_age "$ROOT/$id")
        if [ "$age" -lt "$MIN_AGE" ]; then
            log "keeping $id: no job owns it, but it was written ${age}s ago (under ${MIN_AGE}s)"
            kept=$((kept + 1)); continue
        fi
        if [ "$DRY_RUN" = "true" ]; then
            log "would delete $id: no job owns it, untouched for ${age}s"
            removed=$((removed + 1)); continue
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 600 -X DELETE "http://${FILER}${ROOT}/${id}?recursive=true&ignoreRecursiveError=true")
        case "$code" in
            2*) log "deleted $id: no job owns it, untouched for ${age}s"; removed=$((removed + 1)) ;;
            *)  log "could not delete $id (HTTP $code)" ;;
        esac
    done
    log "checkpoint folders: $(echo "$second" | grep -c . || true) job(s) known to Flink, $kept kept, $removed $([ "$DRY_RUN" = "true" ] && echo "would be deleted (dry run)" || echo "deleted")"

    [ "$DRY_RUN" = "true" ] && return 0
    # Parts of uploads that failed midway are never visible as objects but still take space.
    # Deleting only marks space as free; the vacuum is what gives it back to the disk. The store
    # removes the data of a deleted folder in the background, so give it a moment first. Whatever
    # it has not got to yet is picked up by the next run.
    if [ "$removed" -gt 0 ]; then sleep "$RECLAIM_WAIT"; fi
    if printf 'lock\ns3.clean.uploads -timeAgo=24h\nvolume.vacuum -garbageThreshold=0.1\nunlock\n' \
        | timeout 1800 weed shell -master="$MASTER" >/dev/null 2>&1; then
        log "space reclaim done"
    else
        log "space reclaim (clean uploads, vacuum) did not complete"
    fi
}

while true; do
    run_once || log "run failed; will try again"
    [ "$ONCE" = "true" ] && exit 0
    sleep "$INTERVAL"
done
