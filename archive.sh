#!/bin/bash
#SBATCH --job-name=archive
#SBATCH --partition=shared
#SBATCH --account=bb1469
#SBATCH --time=2-00:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=16G
#SBATCH --output=archive_%j.log

# =============================================================================
# Archive a directory to the DKRZ Versity tape archive (ATLAS)
#
# Packs SOURCE into tar balls and uploads each tar ball with
# 'atlas cp --checksum md5' while the next one is being packed. The source is
# never modified. When every tar ball has passed all checks, a delete_source.sh
# is written to the state directory so the source can be removed by hand.
#
# Modes:
#   generic  (default) ~190 GB tar balls in directory order, planned by packems
#   awiesm3  AWI-ESM3 experiment folder: one output variable per tar ball (in
#            chunks of whole years), one tar ball per restart date, logs and
#            config together; see plan_awiesm3.py
#
# Usage:
#   1. Log in to the archive once (valid for 30 days):
#        module load tape && atlas login
#   2. Preview the plan:
#        ./archive.sh --dry-run SOURCE DEST
#   3. Submit:
#        sbatch archive.sh --md5 --compare --delete-scratch SOURCE DEST
#
# Example:
#   sbatch archive.sh --md5 --compare --delete-scratch --zstd \
#       /work/ab1234/$USER/runtime/my_experiment \
#       /hsm/arch/ab1234/$USER/my_experiment
#
# A job stops starting new tar balls when its time limit comes close, waits for
# the running uploads and submits itself again. Resubmitting the same command
# by hand also resumes: finished tar balls are skipped.
# =============================================================================

set -u
set -o pipefail

usage() {
    echo "Usage: sbatch archive.sh [OPTIONS] SOURCE DEST"
    echo ""
    echo "Pack SOURCE into tar balls and upload them to DEST (/hsm/...) with atlas."
    echo ""
    echo "Options:"
    echo "  --mode MODE       generic (default) or awiesm3 (per-variable tar balls of an AWI-ESM3 experiment)"
    echo "  --md5             Compare md5sum of each local tar ball with the md5 stored in the archive"
    echo "  --compare         Compare each tar ball against the source files (tar --compare)"
    echo "  --delete-scratch  Remove each staged tar ball once all enabled checks passed (needs --md5)"
    echo "  --window N        Max tar balls on scratch, being packed or waiting for upload"
    echo "                    (default 3 with one packer, 2*packers+1 with more; with --delete-scratch)"
    echo "  --packers N       Pack N tar balls at the same time (default 2 in awiesm3, 1 in generic); helps when reading"
    echo "                    the source, not the upload, limits the speed"
    echo "  --target-gb N     generic: target tar ball size in GB before compression (default 190)"
    echo "  --max-gb N        Maximum tar ball size in GB (generic: before compression, default 200;"
    echo "                    awiesm3: on tape, default 300)"
    echo "  --min-gb N        awiesm3: smaller variables are bundled (default 10)"
    echo "  --years Y0-Y1     awiesm3: only these model years, for a run that is still going on."
    echo "                    Files without a year are packed as a snapshot and never deleted"
    echo "  --exclude GLOB    awiesm3: leave out files and folders whose path below SOURCE matches"
    echo "                    (repeatable, e.g. 'outdata_*_crash*'); they stay in the source"
    echo "  --zstd            generic: compress tar balls with zstd (.tar.zst), using all CPUs of the job."
    echo "                    awiesm3 decides per tar ball and always compresses where it pays off"
    echo "  --zstd-level N    zstd compression level (default 3, implies --zstd)"
    echo "  --group NAME      Group of archived files and created folders (default: project in DEST, e.g. ab1234)"
    echo "  --staging DIR     Where tar balls are written (default /scratch/<u>/<user>/archive_staging/<name>)"
    echo "  --state DIR       Plan, logs and checksums (default /work/<project>/<user>/archive_state/<name>)"
    echo "  --margin-hours N  Start no new tar ball when less than N hours of the job are left (default 4)"
    echo "  --no-resubmit     Do not submit a follow-up job when the time limit stops this one"
    echo "  --update-tool     Replace the copy of the scripts in <state>/tool with this version"
    echo "  -n, --dry-run     Only create and show the packing plan"
    echo "  -h, --help        Show this help message and exit"
    echo ""
    echo "delete_source.sh is only written when --md5 and --compare were used and every check passed."
    exit "${1:-0}"
}

log() {
    echo "[$(date '+%F %T')] $*"
}

die() {
    log "ERROR: $*"
    exit 1
}

# Parse command line arguments
ORIG_ARGS=("$@")
MODE=generic
MD5=false
COMPARE=false
DELETE_SCRATCH=false
DRY_RUN=false
WINDOW=""
PACKERS=""
TARGET_GB=190
MAX_GB=""
MIN_GB=10
YEARS=""
EXCLUDES=()
STAGING=""
STATE=""
GROUP=""
ZSTD_LEVEL=""
MARGIN_HOURS=4
RESUBMIT=true
UPDATE_TOOL=false
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --mode) MODE=$2; shift ;;
        --md5) MD5=true ;;
        --compare) COMPARE=true ;;
        --delete-scratch) DELETE_SCRATCH=true ;;
        --window) WINDOW=$2; shift ;;
        --packers) PACKERS=$2; shift ;;
        --target-gb) TARGET_GB=$2; shift ;;
        --max-gb) MAX_GB=$2; shift ;;
        --min-gb) MIN_GB=$2; shift ;;
        --years) YEARS=$2; shift ;;
        --exclude) EXCLUDES+=("$2"); shift ;;
        --group) GROUP=$2; shift ;;
        --zstd) ZSTD_LEVEL=${ZSTD_LEVEL:-3} ;;
        --zstd-level) ZSTD_LEVEL=$2; shift ;;
        --staging) STAGING=$2; shift ;;
        --state) STATE=$2; shift ;;
        --margin-hours) MARGIN_HOURS=$2; shift ;;
        --no-resubmit) RESUBMIT=false ;;
        --update-tool) UPDATE_TOOL=true ;;
        -n|--dry-run) DRY_RUN=true ;;
        -h|--help) usage 0 ;;
        -*) echo "Unknown option: $1"; usage 1 ;;
        *) POSITIONAL+=("$1") ;;
    esac
    shift
done
[ ${#POSITIONAL[@]} -eq 2 ] || usage 1

case $MODE in
    generic) MAX_GB=${MAX_GB:-200}; PACKERS=${PACKERS:-1} ;;
    # Two packers more than doubled the speed on /work (piControl, Dec 2026)
    awiesm3) MAX_GB=${MAX_GB:-300}; ZSTD_LEVEL=${ZSTD_LEVEL:-3}; PACKERS=${PACKERS:-2} ;;
    *) die "Unknown mode: $MODE (generic or awiesm3)" ;;
esac
[[ $MARGIN_HOURS =~ ^[0-9]+$ ]] || die "--margin-hours needs a whole number: $MARGIN_HOURS"
[[ $PACKERS =~ ^[1-9][0-9]*$ ]] || die "--packers needs a number of 1 or more: $PACKERS"
WINDOW=${WINDOW:-$((PACKERS == 1 ? 3 : 2 * PACKERS + 1))}
[[ $WINDOW =~ ^[0-9]+$ ]] && [ "$WINDOW" -gt "$PACKERS" ] \
    || die "--window needs a number larger than --packers ($PACKERS): $WINDOW"

SOURCE=$(realpath -e "${POSITIONAL[0]}") || die "Source does not exist: ${POSITIONAL[0]}"
[ -d "$SOURCE" ] || die "Source is not a directory: $SOURCE"
DEST=${POSITIONAL[1]%/}
[[ $DEST == /hsm/* ]] || die "Destination must be in the archive (/hsm/...): $DEST"
NAME=$(basename "$SOURCE")
# A part of a run gets its own name, and with it its own state and staging folders
[ ${#EXCLUDES[@]} -eq 0 ] || [ "$MODE" = awiesm3 ] || die "--exclude needs --mode awiesm3"
EXCLUDE_LIST=$(IFS='|'; echo "${EXCLUDES[*]}")
if [ -n "$YEARS" ]; then
    [ "$MODE" = awiesm3 ] || die "--years needs --mode awiesm3"
    [[ $YEARS =~ ^([0-9]{4,})-([0-9]{4,})$ ]] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] \
        || die "--years needs FIRST-LAST, e.g. 1850-2049: $YEARS"
    NAME="${NAME}_${YEARS}"
fi

if [ -z "$STAGING" ]; then
    STAGING="/scratch/${USER:0:1}/${USER}/archive_staging/${NAME}"
fi
if [ -z "$STATE" ]; then
    [[ $SOURCE =~ ^/work/([^/]+)/ ]] || die "Cannot derive a project from $SOURCE, pass --state"
    STATE="/work/${BASH_REMATCH[1]}/${USER}/archive_state/${NAME}"
fi
# The archive server copies from these folders and only sees /work and /scratch
[[ $STATE == /work/* || $STATE == /scratch/* ]] || die "State directory must be on /work or /scratch: $STATE"
[[ $STAGING == /work/* || $STAGING == /scratch/* ]] || die "Staging directory must be on /work or /scratch: $STAGING"
case "$STATE/" in "$SOURCE"/*) die "State directory must not be inside the source: $STATE" ;; esac
case "$STAGING/" in "$SOURCE"/*) die "Staging directory must not be inside the source: $STAGING" ;; esac
if $DELETE_SCRATCH && ! $MD5; then
    die "--delete-scratch needs --md5"
fi

# atlas gives new files the user's primary group, so set the group afterwards
if [ -z "$GROUP" ]; then
    [[ $DEST =~ ^/hsm/[^/]+/([^/]+)/ ]] || die "Cannot derive a group from $DEST, pass --group"
    GROUP=${BASH_REMATCH[1]}
fi
id -Gn | tr ' ' '\n' | grep -qxF "$GROUP" || die "You are not a member of group $GROUP"
OWNER="$(id -u):$(getent group "$GROUP" | cut -d: -f3)"

# zstd is not a module; look it up before 'module purge' changes PATH.
# generic compresses all tar balls or none; awiesm3 decides per tar ball.
ZSTD=""
COMPRESS=none
if [ -n "$ZSTD_LEVEL" ]; then
    [[ $ZSTD_LEVEL =~ ^[0-9]+$ ]] || die "--zstd-level needs a number: $ZSTD_LEVEL"
    ZSTD=$(command -v zstd) || die "zstd not found in PATH"
    THREADS=${SLURM_CPUS_PER_TASK:-4}
    # The packers share the CPUs
    THREADS=$(( THREADS / PACKERS > 0 ? THREADS / PACKERS : 1 ))
    COMPRESS=zstd
fi
[ "$MODE" = awiesm3 ] && COMPRESS=per-tar

# The batch script runs from a spool copy, so locate the repository through Slurm
if [ -n "${SLURM_JOB_ID:-}" ]; then
    JOB_INFO=$(scontrol show job "$SLURM_JOB_ID")
    SCRIPT_PATH=$(sed -n 's/^ *Command=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
else
    SCRIPT_PATH=$(realpath "${BASH_SOURCE[0]}")
fi
[ -n "${ARCHIVE_TOOL:-}" ] && SCRIPT_PATH="$ARCHIVE_TOOL/archive.sh"
SCRIPT_DIR=$(dirname "$SCRIPT_PATH")

# Each archive runs from its own copy of the scripts in <state>/tool, so later
# changes to the repository do not reach it or its follow-up jobs. Started from
# the repository again, it hands over to that copy (--update-tool replaces it).
TOOL="$STATE/tool"
if [ "$SCRIPT_DIR" != "$TOOL" ] && [ -f "$TOOL/archive.sh" ] && ! $UPDATE_TOOL; then
    log "Running the scripts copied to $TOOL ($(cut -c1-12 "$TOOL/VERSION" 2>/dev/null | head -1))"
    ARCHIVE_TOOL=$TOOL exec /bin/bash "$TOOL/archive.sh" "${ORIG_ARGS[@]}"
fi
[ -f "$SCRIPT_DIR/delete_source.py" ] || die "delete_source.py not found next to $SCRIPT_PATH"
if [ "$MODE" = awiesm3 ]; then
    [ -f "$SCRIPT_DIR/plan_awiesm3.py" ] || die "plan_awiesm3.py not found next to $SCRIPT_PATH"
fi

# Stop starting new tar balls this long before the job's time limit
DEADLINE=""
if [ -n "${SLURM_JOB_ID:-}" ] && ! $DRY_RUN; then
    left=$(squeue -h -j "$SLURM_JOB_ID" -o %L 2>/dev/null)
    if [[ $left =~ ^(([0-9]+)-)?(([0-9]+):)?([0-9]+):([0-9]+)$ ]]; then
        secs=$(( ${BASH_REMATCH[2]:-0} * 86400 + 10#${BASH_REMATCH[4]:-0} * 3600 \
                 + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]} ))
        DEADLINE=$(( $(date +%s) + secs - MARGIN_HOURS * 3600 ))
    fi
fi

# Read the version before module purge, which takes git away
VERSION_INFO=$({ git -C "$SCRIPT_DIR" log -1 --format='%H %cd %s'; git -C "$SCRIPT_DIR" status --short; } 2>&1)

module purge
module load packems tape 2>/dev/null

echo "========================================"
echo "Versity Archive Script"
echo "Date: $(date)"
echo "User: $USER"
if $DRY_RUN; then
    echo "MODE: DRY RUN (only the packing plan is created)"
fi
echo "========================================"
echo ""
echo "Configuration:"
echo "  Mode:           $MODE"
echo "  Source:         $SOURCE"
echo "  Archive:        $DEST"
echo "  Staging:        $STAGING"
echo "  State:          $STATE"
echo "  Group:          $GROUP"
if [ "$MODE" = awiesm3 ]; then
    echo "  Years:          ${YEARS:-all}"
    [ ${#EXCLUDES[@]} -eq 0 ] || echo "  Left out:       ${EXCLUDES[*]}"
    echo "  Tar size:       ${MIN_GB}-${MAX_GB}GB on tape"
    echo "  Compression:    zstd level $ZSTD_LEVEL where it pays off, $THREADS threads per packer"
else
    echo "  Tar size:       ${TARGET_GB}GB (max ${MAX_GB}GB) before compression"
    if [ -n "$ZSTD" ]; then
        echo "  Compression:    zstd level $ZSTD_LEVEL, $THREADS threads"
    else
        echo "  Compression:    none"
    fi
fi
echo "  md5 check:      $MD5"
echo "  tar compare:    $COMPARE"
echo "  Packers:        $PACKERS"
echo "  Delete scratch: $DELETE_SCRATCH (window $WINDOW)"
if [ -n "$DEADLINE" ]; then
    echo "  New tar balls:  until $(date -d "@$DEADLINE" '+%F %T') (${MARGIN_HOURS}h before the time limit)"
fi
echo ""

if ! $DRY_RUN; then
    STATUS=$(atlas status 2>&1)
    grep -q '^User:' <<<"$STATUS" || die "Not logged in to the archive. Run: module load tape && atlas login"
    grep -q '^Session:.*expired' <<<"$STATUS" && die "The archive session has expired. Run: module load tape && atlas login"
    log "atlas $(grep '^Session:' <<<"$STATUS")"
fi

mkdir -p "$STATE"/{plan,idx,manifest,md5,compare,packed,done,logs} || die "Cannot create $STATE"
mkdir -p "$STAGING" || die "Cannot create $STAGING"

# One job per state directory: a second one would pack and upload the same tar
# balls. The background uploads inherit the lock, so it is held until they end.
exec 9> "$STATE/lock"
flock -n 9 || die "Another archive.sh is already working on $STATE"

if ! $DRY_RUN && [ "$SCRIPT_DIR" != "$TOOL" ] && { $UPDATE_TOOL || [ ! -f "$TOOL/archive.sh" ]; }; then
    mkdir -p "$TOOL" && cp "$SCRIPT_DIR"/{archive.sh,plan_awiesm3.py,delete_source.py} "$TOOL/" \
        || die "Cannot copy the scripts to $TOOL"
    echo "$VERSION_INFO" > "$TOOL/VERSION"
    log "Copied the scripts to $TOOL, follow-up jobs run that copy"
fi

# A state directory belongs to one source, destination and mode
CONFIG="$STATE/config"
if [ -f "$CONFIG" ]; then
    grep -qxF "SOURCE	$SOURCE" "$CONFIG" && grep -qxF "DEST	$DEST" "$CONFIG" \
        || die "$STATE was used for a different source or destination, see $CONFIG"
    old=$(awk -F '\t' '$1 == "MODE" {print $2}' "$CONFIG")
    [ "${old:-generic}" = "$MODE" ] || die "$STATE was used in mode '${old:-generic}', this run uses '$MODE'"
    old=$(awk -F '\t' '$1 == "COMPRESS" {print $2}' "$CONFIG")
    [ "${old:-none}" = "$COMPRESS" ] \
        || die "$STATE was used with compression '${old:-none}', this run uses '$COMPRESS'"
    old=$(awk -F '\t' '$1 == "YEARS" {print $2}' "$CONFIG")
    [ "${old:-all}" = "${YEARS:-all}" ] || die "$STATE was used for years '${old:-all}', this run uses '${YEARS:-all}'"
    old=$(awk -F '\t' '$1 == "EXCLUDE" {print $2}' "$CONFIG")
    [ "$old" = "$EXCLUDE_LIST" ] || die "$STATE was used with --exclude '$old', this run uses '$EXCLUDE_LIST'"
else
    printf 'SOURCE\t%s\nDEST\t%s\nNAME\t%s\nCOMPRESS\t%s\nMODE\t%s\nYEARS\t%s\n' \
        "$SOURCE" "$DEST" "$NAME" "$COMPRESS" "$MODE" "${YEARS:-all}" > "$CONFIG"
    [ -z "$EXCLUDE_LIST" ] || printf 'EXCLUDE\t%s\n' "$EXCLUDE_LIST" >> "$CONFIG"
fi

# Archive folders this run creates get $GROUP at the end; existing ones are left alone
if ! $DRY_RUN && [ ! -f "$STATE/new_dirs" ]; then
    # A finished archive there would be overwritten (atlas cp --force)
    ! atlas ls "$DEST/INDEX.txt" > /dev/null 2>&1 \
        || die "$DEST already holds an archive (INDEX.txt); give each archive, and each --years part, its own folder"
    p=$DEST
    while [[ $p == /hsm/*/* ]] && ! atlas ls "$p/" > /dev/null 2>&1; do
        echo "$p"
        p=$(dirname "$p")
    done > "$STATE/new_dirs"
fi
cp "$SCRIPT_DIR/delete_source.py" "$STATE/delete_source.py"

# A previous failure is kept for reference; this run starts clean
if [ -f "$STATE/FAILED" ]; then
    mv "$STATE/FAILED" "$STATE/FAILED.$(date +%Y%m%d_%H%M%S)"
fi
rm -f "$STATE/ALL_OK" "$STATE/delete_source.sh"

# =============================================================================
# Plan: one file list (.lst) per tar ball, and plan/tars.tsv with the tar ball
# names (which may include a folder, e.g. oifs/tas_1850-1859.tar) and their
# compression
# =============================================================================

PLAN="$STATE/plan"
EXCLUDE_ARGS=()
for g in "${EXCLUDES[@]}"; do EXCLUDE_ARGS+=(--exclude "$g"); done
if [ ! -f "$STATE/plan.ok" ]; then
    rm -rf "${PLAN:?}"/*
    if [ "$MODE" = awiesm3 ]; then
        log "Planning tar balls with plan_awiesm3.py (scans the source and samples compression) ..."
        /usr/bin/python3 -I "$SCRIPT_DIR/plan_awiesm3.py" --min-gb "$MIN_GB" --max-gb "$MAX_GB" \
            ${YEARS:+--years "$YEARS"} "${EXCLUDE_ARGS[@]}" --zstd "$ZSTD" "$SOURCE" "$PLAN" > "$STATE/plan.log" 2>&1
        rc=$?
        [ $rc -eq 0 ] || die "plan_awiesm3.py failed (exit $rc), see $STATE/plan.log"
    else
        log "Planning tar balls with packems (scans the whole source) ..."
        (cd "$PLAN" && packems -N -t "$TARGET_GB" -m "$MAX_GB" -o "$NAME" -d "$PLAN" -S "$DEST" "$SOURCE") \
            > "$STATE/plan.log" 2>&1
        rc=$?
        [ $rc -eq 0 ] || die "packems planning failed (exit $rc), see $STATE/plan.log"
    fi
    touch "$STATE/plan.ok"
fi
if [ "$MODE" = generic ] && [ ! -f "$PLAN/tars.tsv" ]; then
    for lst in "$PLAN"/"${NAME}"_*.tar.lst; do
        [ -f "$lst" ] && printf '%s\t%s\n' "$(basename "$lst" .lst)" "$COMPRESS"
    done > "$PLAN/tars.tsv"
fi

# Column 7 'keep': files without a year in a --years part. The running
# experiment may change them while they are packed, and they are never deleted.
TARS=()
declare -A EXT_OF=() KEEP_OF=()
while IFS='|' read -r n c k; do
    TARS+=("$n")
    if [ "$c" = zstd ]; then EXT_OF[$n]=.zst; else EXT_OF[$n]=""; fi
    if [ "$k" = keep ]; then KEEP_OF[$n]=true; else KEEP_OF[$n]=false; fi
done < <(awk -F '\t' '{print $1 "|" $2 "|" $7}' "$PLAN/tars.tsv")
TOTAL=${#TARS[@]}
[ "$TOTAL" -gt 0 ] || die "No tar balls planned, see $STATE/plan.log"
NFILES=$(for n in "${TARS[@]}"; do cat "$PLAN/$n.lst"; done | wc -l)
if [ "$MODE" = awiesm3 ]; then
    log "Plan: $TOTAL tar balls, $NFILES files, $(awk -F '\t' '{r += $4; t += $5} END {printf "%.0f GB, about %.0f GB on tape", r / 1e9, t / 1e9}' "$PLAN/tars.tsv")"
else
    log "Plan: $TOTAL tar balls, $NFILES files, $(tail -1 "$STATE/plan.log") GB"
fi

if $DRY_RUN; then
    echo ""
    if [ "$MODE" = awiesm3 ]; then
        cat "$STATE/plan.log"
    else
        echo "Planned tar ball sizes (GB):"
        grep -E "${NAME}_[0-9]+\.tar$" "$STATE/plan.log"
    fi
    echo ""
    echo "Dry run complete - nothing was packed or uploaded"
    exit 0
fi

# Tar balls in subfolders need the same subfolders in the state and staging directories
for sub in $(printf '%s\n' "${TARS[@]}" | grep / | xargs -r -n1 dirname | sort -u); do
    for d in idx manifest md5 compare packed done logs; do
        mkdir -p "$STATE/$d/$sub"
    done
    mkdir -p "$STAGING/$sub"
done

# =============================================================================
# Per tar ball: upload, md5 and compare run in a background worker
# =============================================================================

fail() {
    echo "$*" >> "$STATE/FAILED"
    log "FAILED: $*"
}

# Create an archive folder for tar balls in a subfolder, recording it for the final chown
remote_dir() {
    local d=$1
    atlas ls "$d/" > /dev/null 2>&1 && return 0
    atlas mkdir -p "$d" > /dev/null || return 1
    echo "$d" >> "$STATE/new_dirs"
}

# Copy one file into an archive folder with atlas and wait for the copy job to end
upload_file() {
    local src=$1 dir=$2 out id state items errors=0 waited=0 try
    # Connection errors when starting the copy are often brief (one stopped
    # piControl for 4 days), so try a few times; --force makes a retry safe
    for try in 1 2 3 4 5; do
        out=$(atlas cp --force --checksum md5 "$src" "$dir/" 2>&1)
        id=$(sed -n 's/.*copy job submitted: *\([0-9][0-9]*\).*/\1/p' <<<"$out")
        [ -n "$id" ] && break
        echo "atlas cp did not start (try $try of 5): $out"
        [ $try -lt 5 ] && sleep 120
    done
    [ -n "$id" ] || return 1
    echo "atlas copy job $id started for $(basename "$src")"
    while true; do
        sleep 30
        waited=$((waited + 30))
        if [ $waited -gt 86400 ]; then
            echo "atlas copy job $id did not finish within 24 h"
            return 1
        fi
        if ! out=$(atlas jobs get "$id" 2>&1); then
            errors=$((errors + 1))
            [ $errors -le 20 ] && continue
            echo "atlas jobs get $id keeps failing: $out"
            return 1
        fi
        state=$(awk '/^State:/ {print $2}' <<<"$out")
        case $state in
            completed)
                items=$(awk '/^Items:/ {print $2, $4}' <<<"$out")
                if [ "${items% *}" = "${items#* }" ]; then
                    echo "atlas copy job $id completed ($items items)"
                    return 0
                fi
                echo "atlas copy job $id completed with missing items: $out"
                return 1
                ;;
            failed|cancelled|canceled|error)
                echo "atlas copy job $id ended as $state: $out"
                return 1
                ;;
        esac
    done
}

# atlas chown, retried like the upload: one brief connection error stopped
# historical for good otherwise
atlas_chown() {
    local try
    for try in 1 2 3; do
        atlas chown "$@" && return 0
        [ $try -lt 3 ] && sleep 60
    done
    return 1
}

# Wait for a background check and return the exit code it wrote to RCFILE.
# With several packers, bash at times no longer knows a finished background
# job when it is waited for ("pid ... is not a child of this shell", exit 127;
# this stopped piControl), so the exit code comes from the file.
wait_rc() {
    local pid=$1 rcfile=$2
    wait "$pid" 2>/dev/null
    while [ ! -s "$rcfile" ] && kill -0 "$pid" 2>/dev/null; do sleep 10; done
    [ -s "$rcfile" ] || { echo "no exit code in $rcfile"; return 255; }
    return "$(cat "$rcfile")"
}

# Compare a tar ball (TARFILE EXT) against the source files
compare_tar() {
    if [ -n "$2" ]; then
        "$ZSTD" -dcq "$1" | tar -b 2048 -C / -df -
    else
        tar -b 2048 -C / -df "$1"
    fi
}

remote_md5() {
    local sum try
    for try in 1 2 3; do
        sum=$(atlas checksum "$1" 2>/dev/null | sed -n 's/.*: md5:\([0-9a-f]\{32\}\).*/\1/p' | head -1)
        [ -n "$sum" ] && break
        [ $try -lt 3 ] && sleep 60
    done
    echo "$sum"
}

process_tar() {
    local n=$1 ext=$2 keep=$3
    local f="$n$ext"
    local tarfile="$STAGING/$f" pid_md5="" pid_cmp="" ok=true rc l r
    local t0=$SECONDS

    rm -f "$STATE/logs/$n.md5.rc" "$STATE/logs/$n.compare.rc"
    if $MD5; then
        { md5sum "$tarfile" > "$STATE/md5/$n.local"; echo $? > "$STATE/logs/$n.md5.rc"; } &
        pid_md5=$!
    fi
    if $COMPARE; then
        { compare_tar "$tarfile" "$ext" > "$STATE/logs/$n.compare" 2>&1
          echo $? > "$STATE/logs/$n.compare.rc"; } &
        pid_cmp=$!
    fi

    if upload_file "$tarfile" "$(dirname "$DEST/$f")"; then
        if ! atlas_chown "$OWNER" "$DEST/$f"; then
            echo "atlas chown $OWNER $DEST/$f failed"
            ok=false
        fi
    else
        ok=false
    fi

    if [ -n "$pid_md5" ] && ! wait_rc "$pid_md5" "$STATE/logs/$n.md5.rc"; then
        echo "md5sum of $tarfile failed"
        ok=false
    fi
    if [ -n "$pid_cmp" ]; then
        wait_rc "$pid_cmp" "$STATE/logs/$n.compare.rc"
        rc=$?
        if [ $rc -ne 0 ] && ! { [ $rc -eq 1 ] && $keep; }; then
            # A brief read error on /work looks like a difference ("Could only
            # read 445440 of 1048576 bytes"; stopped historical), so compare once
            # more. A file that really changed differs the second time as well.
            echo "tar --compare found differences (exit $rc), comparing once more:"
            head -5 "$STATE/logs/$n.compare"
            mv "$STATE/logs/$n.compare" "$STATE/logs/$n.compare.1"
            compare_tar "$tarfile" "$ext" > "$STATE/logs/$n.compare" 2>&1
            rc=$?
            [ $rc -eq 0 ] && echo "second tar --compare found no differences"
        fi
        if [ $rc -eq 0 ]; then
            touch "$STATE/compare/$n.ok"
        elif [ $rc -eq 1 ] && $keep; then
            # These files stay in the source, so a change since packing does not matter
            echo "differences to the source tolerated, its files are not deleted" > "$STATE/compare/$n.ok"
            echo "tar --compare: files changed since packing (tolerated), see $STATE/logs/$n.compare"
        else
            echo "tar --compare found differences (exit $rc), see $STATE/logs/$n.compare"
            ok=false
        fi
    fi
    if $MD5 && $ok; then
        l=$(cut -d' ' -f1 "$STATE/md5/$n.local")
        r=$(remote_md5 "$DEST/$f")
        if [ -n "$l" ] && [ "$l" = "$r" ]; then
            echo "$l" > "$STATE/md5/$n.ok"
            echo "md5 matches archive: $l"
        else
            echo "md5 mismatch: local '$l', archive '$r'"
            ok=false
        fi
    fi

    if ! $ok; then
        fail "$n: checks failed, tar ball kept in $STAGING, see $STATE/logs/$n.log"
        return 1
    fi
    if $DELETE_SCRATCH; then
        rm -f "$tarfile" && echo "removed $tarfile"
    fi
    date '+%F %T' > "$STATE/done/$n"
    log "$n: uploaded and verified in $((SECONDS - t0)) s"
}

# Record type, size and mtime of each packed file for delete_source.py
write_manifest() {
    /usr/bin/python3 -I - "$1" "$2" <<'EOF'
import os, stat, sys
with open(sys.argv[1], encoding='utf-8', errors='surrogateescape') as lst, \
     open(sys.argv[2] + '~', 'w', encoding='utf-8', errors='surrogateescape') as out:
    for line in lst:
        path = line.rstrip('\n')
        if not path:
            continue
        try:
            st = os.lstat(path)
        except FileNotFoundError:
            continue   # went away while packing, only tolerated for 'keep' tar balls
        kind = 'l' if stat.S_ISLNK(st.st_mode) else 'f' if stat.S_ISREG(st.st_mode) else 'o'
        out.write('%s\t%d\t%d\t%s\n' % (kind, st.st_size, st.st_mtime_ns, path))
os.rename(sys.argv[2] + '~', sys.argv[2])
EOF
}

# True if tar only complained about files that changed or went away while it ran
only_changed() {
    ! grep '^tar: ' "$1" | grep -qv -e 'file changed as we read it' -e 'File removed before we read it' \
        -e 'Cannot stat: No such file or directory' -e 'Exiting with failure status due to previous errors'
}

# Finished tar balls waiting for upload; one being written is still called .tar~
staged_count() {
    find "$STAGING" -type f \( -name '*.tar' -o -name '*.tar.zst' \) | wc -l
}

# Tar balls being packed: the main loop creates <staging>/<n>.packing, the packer removes it
packing_count() {
    find "$STAGING" -type f -name '*.packing' | wc -l
}

count_done() {
    local n c=0
    for n in "${TARS[@]}"; do
        [ -f "$STATE/done/$n" ] && c=$((c + 1))
    done
    echo $c
}

# Pack one tar ball into the staging folder and record its files
pack_tar() {
    local n=$1 ext=$2
    local f="$n$ext" lst="$PLAN/$1.lst" t0=$SECONDS rcs raw size dt
    log "$f: packing $(wc -l < "$lst") files ..."
    rm -f "$STAGING/$f" "$STAGING/$f~" "$STATE/packed/$n"
    if [ -n "$ext" ]; then
        tar -b 2048 --index-file="$STATE/idx/$n.idx" -cvvf - -T "$lst" 2> "$STATE/logs/$n.tar.err" \
            | "$ZSTD" "-$ZSTD_LEVEL" -T"$THREADS" -q -o "$STAGING/$f~" 2> "$STATE/logs/$n.zstd.err"
        rcs=("${PIPESTATUS[@]}")
    else
        tar -b 2048 --index-file="$STATE/idx/$n.idx" -cvvf "$STAGING/$f~" -T "$lst" \
            > /dev/null 2> "$STATE/logs/$n.tar.err"
        rcs=($? 0)
    fi
    # tar exit 1 means a file changed while it was read, 2 a file could not be read
    if [ "${rcs[0]}" -ne 0 ] && ${KEEP_OF[$n]} && only_changed "$STATE/logs/$n.tar.err"; then
        log "$f: files changed while packing (tolerated, they stay in the source), see $STATE/logs/$n.tar.err"
    elif [ "${rcs[0]}" -ne 0 ]; then
        fail "$f: tar exited with ${rcs[0]}, see $STATE/logs/$n.tar.err"
        return 1
    fi
    if [ "${rcs[1]}" -ne 0 ]; then
        fail "$f: zstd exited with ${rcs[1]}, see $STATE/logs/$n.zstd.err"
        return 1
    fi
    mv "$STAGING/$f~" "$STAGING/$f"
    if ! write_manifest "$lst" "$STATE/manifest/$n.tsv" 2> "$STATE/logs/$n.manifest.err"; then
        fail "$f: could not record file sizes, see $STATE/logs/$n.manifest.err"
        return 1
    fi
    touch "$STATE/packed/$n"
    raw=$(awk -F '\t' '{s += $2} END {printf "%d", s}' "$STATE/manifest/$n.tsv")
    size=$(stat -c %s "$STAGING/$f")
    echo "$raw $size" > "$STATE/logs/$n.bytes"
    dt=$((SECONDS - t0))
    log "$f: packed $(awk -v r="$raw" -v s="$size" 'BEGIN {printf "%.1f GB into %.1f GB (%.1fx)", r / 1e9, s / 1e9, r / (s > 0 ? s : 1)}') in ${dt} s ($((raw / (dt > 0 ? dt : 1) / 1000000)) MB/s read)"
}

# A background packer: pack, free the packer slot, then upload and check
pack_and_upload() {
    local n=$1 ext=$2 rc
    pack_tar "$n" "$ext"
    rc=$?
    rm -f "$STAGING/$n.packing"
    [ $rc -eq 0 ] || return $rc
    process_tar "$n" "$ext" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1
}

if ! $DELETE_SCRATCH; then
    log "WARNING: without --delete-scratch all tar balls stay on scratch (needs space for the whole source)"
fi

# Markers left by a job that was killed while packing
find "$STAGING" -type f -name '*.packing' -delete

DONE_AT_START=$(count_done)
STOPPED_FOR_TIME=false
START=$SECONDS
PACKED_NOW=()

# Tar balls a previous job packed but did not finish uploading. Start them all
# now: they already sit on scratch, so waiting for room there before them would
# wait forever when they fill the whole window.
declare -A RESUMED=()
for n in "${TARS[@]}"; do
    ext=${EXT_OF[$n]}
    f="$n$ext"
    [ -f "$STATE/done/$n" ] && continue
    [ -f "$STATE/packed/$n" ] && [ -f "$STAGING/$f" ] || continue
    if [[ $n == */* ]] && ! remote_dir "$(dirname "$DEST/$n")"; then
        fail "$f: could not create $(dirname "$DEST/$n") in the archive"
        break
    fi
    log "$f: already packed, resuming upload"
    process_tar "$n" "$ext" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1 &
    RESUMED[$n]=1
done

for n in "${TARS[@]}"; do
    ext=${EXT_OF[$n]}
    f="$n$ext"
    [ -f "$STATE/done/$n" ] && continue
    [ -n "${RESUMED[$n]:-}" ] && continue
    [ -f "$STATE/FAILED" ] && break

    # Wait for a free packer and for room on scratch
    while [ ! -f "$STATE/FAILED" ]; do
        busy=$(packing_count)
        if [ "$busy" -lt "$PACKERS" ] && { ! $DELETE_SCRATCH || [ $(( $(staged_count) + busy )) -lt "$WINDOW" ]; }; then
            break
        fi
        sleep 10
    done
    [ -f "$STATE/FAILED" ] && break

    if [ -n "$DEADLINE" ] && [ "$(date +%s)" -ge "$DEADLINE" ]; then
        log "Less than ${MARGIN_HOURS}h left in this job, no new tar balls"
        STOPPED_FOR_TIME=true
        break
    fi

    if [[ $n == */* ]] && ! remote_dir "$(dirname "$DEST/$n")"; then
        fail "$f: could not create $(dirname "$DEST/$n") in the archive"
        break
    fi

    PACKED_NOW+=("$n")
    if [ "$PACKERS" -eq 1 ]; then
        pack_tar "$n" "$ext" || break
        process_tar "$n" "$ext" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1 &
    else
        touch "$STAGING/$n.packing"
        pack_and_upload "$n" "$ext" &
    fi
done

log "Waiting for running packers and uploads to finish ..."
wait

NDONE=$(count_done)
ELAPSED=$((SECONDS - START))
RAW_BYTES=0
PACKED_BYTES=0
for n in "${PACKED_NOW[@]}"; do
    [ -f "$STATE/logs/$n.bytes" ] && read -r raw size < "$STATE/logs/$n.bytes" || continue
    RAW_BYTES=$((RAW_BYTES + raw))
    PACKED_BYTES=$((PACKED_BYTES + size))
done
echo ""
echo "========================================"
log "$NDONE of $TOTAL tar balls uploaded and verified, run time $((ELAPSED / 3600))h $((ELAPSED % 3600 / 60))m"
if [ $RAW_BYTES -gt 0 ] && [ $ELAPSED -gt 0 ]; then
    log "Packed $(awk -v r="$RAW_BYTES" -v s="$PACKED_BYTES" 'BEGIN {printf "%.1f GB into %.1f GB (%.1fx)", r / 1e9, s / 1e9, r / s}') in this run, $((RAW_BYTES / ELAPSED / 1000000)) MB/s end to end"
fi
if [ -f "$STATE/FAILED" ]; then
    cat "$STATE/FAILED"
    log "Archive INCOMPLETE. Fix the problem and resubmit the same command to resume."
    exit 1
fi
if [ "$NDONE" -ne "$TOTAL" ]; then
    if $STOPPED_FOR_TIME && $RESUBMIT && [ "$NDONE" -gt "$DONE_AT_START" ]; then
        account=$(sed -n 's/.* Account=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
        partition=$(sed -n 's/.* Partition=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
        timelimit=$(sed -n 's/.* TimeLimit=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
        stdout=$(sed -n 's/^ *StdOut=\(.*\)$/\1/p' <<<"$JOB_INFO")
        # Keep the job name, so lanes queued with --dependency=singleton stay one job at a time
        jobname=$(sed -n 's/.* JobName=\([^ ]*\).*/\1/p' <<<"$JOB_INFO" | head -1)
        out=$(sbatch --parsable --dependency=afterany:"$SLURM_JOB_ID" --job-name="${jobname:-archive}" \
                --account="$account" --partition="$partition" --time="$timelimit" \
                --output="$(dirname "$stdout")/archive_%j.log" \
                "$TOOL/archive.sh" "${ORIG_ARGS[@]}" 2>&1) \
            || die "Could not resubmit: $out. Resubmit the same command to resume."
        log "$((TOTAL - NDONE)) tar balls left, continuing in job $out"
        exit 0
    fi
    log "Archive INCOMPLETE. Resubmit the same command to resume."
    exit 1
fi

# =============================================================================
# Index and metadata: INDEX.txt maps every file to its tar ball
# =============================================================================

log "Writing INDEX.txt and ${NAME}_meta.tar ..."
{
    echo "$SOURCE"
    echo "archived to: $DEST"
    echo "date: $(date)"
    echo "---"
    for n in "${TARS[@]}"; do
        awk -v t="$n${EXT_OF[$n]}" '{print $0 " -> " t}' "$STATE/idx/$n.idx"
    done
} > "$STATE/INDEX.txt"
tar -C "$STATE" -cf "$STAGING/${NAME}_meta.tar" config plan.log plan idx manifest md5 compare logs INDEX.txt \
    || die "Could not create ${NAME}_meta.tar"

for f in "$STATE/INDEX.txt" "$STAGING/${NAME}_meta.tar"; do
    upload_file "$f" "$DEST" > "$STATE/logs/$(basename "$f").log" 2>&1 \
        || die "Upload of $f failed, see $STATE/logs/$(basename "$f").log"
    l=$(md5sum "$f" | cut -d' ' -f1)
    r=$(remote_md5 "$DEST/$(basename "$f")")
    [ "$l" = "$r" ] || die "md5 mismatch for $(basename "$f"): local $l, archive $r"
    atlas_chown "$OWNER" "$DEST/$(basename "$f")" > /dev/null || die "atlas chown of $(basename "$f") failed"
done
rm -f "$STAGING/${NAME}_meta.tar"
while read -r d; do
    atlas_chown "$OWNER" "$d" > /dev/null || die "atlas chown of $d failed"
done < "$STATE/new_dirs"

echo ""
echo "========================================"
log "Archive complete: $DEST"
echo "  INDEX.txt (which file is in which tar ball): $DEST/INDEX.txt"
echo "  Local copy of plan, logs and checksums:      $STATE"

if $MD5 && $COMPARE; then
    touch "$STATE/ALL_OK"
    cat > "$STATE/delete_source.sh" <<EOF
#!/bin/bash
# Delete the archived source files of $NAME.
# Dry run by default; add --yes to delete. Refuses until every tar ball is on tape.
module load tape 2>/dev/null
exec /usr/bin/python3 -I "$STATE/delete_source.py" "$STATE" "\$@"
EOF
    chmod +x "$STATE/delete_source.sh"
    echo ""
    echo "All tar balls passed packing, md5 and compare checks."
    echo "To remove the source once the archive reports the tar balls on tape:"
    echo "  $STATE/delete_source.sh          # dry run"
    echo "  $STATE/delete_source.sh --yes    # delete"
else
    echo ""
    echo "delete_source.sh was not written: it needs a run with --md5 and --compare."
fi
echo "========================================"
