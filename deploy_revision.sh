#!/usr/bin/env bash
# =============================================================================
# One-off helper: switch the live PsyNamic webapp to the revision
#   - 19 retrained models (downloaded from Hugging Face, checked against pipeline/models.sha256)
#   - database rebuilt from the seed files in data/analysis/ (PubMed cutoff 31 Oct 2026)
#   - weekly PubMed updates continue from the cutoff with the new models
#
# Run on the server, from the repository root, AFTER pulling the latest code:
#
#     cd /home/sysadmin/PsyNamic-Webapp
#     git status                 # note any local changes (e.g. data/last_data_fetch.txt)
#     git pull --autostash       # keeps local changes; stop and ask if it reports a conflict
#
# The pull does not change the running website (it loads its code at startup). Then three parts,
# which can run at different times:
#
#     ./deploy_revision.sh download-models   # check, oldmodels, models          website keeps running
#     ./deploy_revision.sh rebuild-app       # check, build, backup, rebuild,    website offline ~5-15 min
#                                            #   verify, snapshot, start, olddata, fetchdate
#     ./deploy_revision.sh run-pipeline      # check, pipeline                   ~1 h+, runs in the background
#
# A single step can be (re-)run with:  ./deploy_revision.sh <step>
#
# Steps:
#   check     preflight checks, nothing is changed
#   oldmodels delete the old models in pipeline/models/ to make room (on Hugging Face, tag submission-v1)
#   models    download the new models into pipeline/models/, verify checksums, load-test them
#   build     rebuild the web image (new page code)
#   backup    dump the live database (before anything is deleted)
#   rebuild   DELETE the database and rebuild it from data/analysis/ (site is down until "start")
#   verify    compare row counts with the reference rebuild (6,773 papers)
#   snapshot  dump the rebuilt database = dataset at the 31 Oct 2026 cutoff
#   start     start the webapp again
#   olddata   delete all files from the automated weekly fetches so far (data/pubmed_fetch_results,
#             data/predictions, data/relevant_studies); synced to the Research Storage first
#   fetchdate replace data/last_data_fetch.txt with 2026/10/31 (weekly fetch continues from the cutoff;
#             the old file is copied to $BACKUP_DIR)
#   pipeline  run the weekly pipeline once now (fetches and predicts Nov 2026 with the new models)
#
# Backups, snapshot and a log of this run go to $BACKUP_DIR (default: ~/psynamic_backups),
# outside the repository so they never end up in git.
#
# Never use `make db-init` or `make db-reset` for this: their last step (`populate --all`) also
# loads every old weekly batch in data/relevant_studies/ and data/predictions/, which were
# predicted with the OLD models.
# =============================================================================
set -euo pipefail

CUTOFF="2026/10/31"
# Reference values from the rebuild of the same seed files on 18 Nov 2026 (psynamic_rev20261031)
EXPECTED_PAPERS=6773
EXPECTED_PREDICTIONS=143334
EXPECTED_PRED_MODELS=18          # 17 classification models + manual_annotation
EXPECTED_NER_TAGS=17795
EXPECTED_NER_PAPERS=3713
EXPECTED_DOSAGE_NORM=3841
MIN_FREE_GB=12                   # after deleting the old models: new models ~8.3 GB + dumps + image layers
RESEARCH_STORAGE_DIR="/mnt/research_storage/psynamic_data_backup"

BACKUP_DIR="${BACKUP_DIR:-$HOME/psynamic_backups}"
TS="$(date +%Y%m%d_%H%M%S)"
STEPS=(check oldmodels models build backup rebuild verify snapshot start olddata fetchdate pipeline)
PART_DOWNLOAD_MODELS=(check oldmodels models)
PART_REBUILD_APP=(check build backup rebuild verify snapshot start olddata fetchdate)
PART_RUN_PIPELINE=(check pipeline)
FETCH_DIRS=(data/pubmed_fetch_results data/predictions data/relevant_studies)
MODEL_FILES=(config.json model.safetensors special_tokens_map.json tokenizer_config.json tokenizer.json vocab.txt)

cd "$(dirname "$(readlink -f "$0")")"

# ----------------------------------------------------------------------------- helpers
say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m    OK: %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m    WARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m    ERROR: %s\033[0m\n' "$*"; rollback_hint; exit 1; }

confirm() {  # confirm "question" -> 0 if yes
    local reply
    read -r -p "    $1 [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]]
}

db_query() {  # db_query "SQL" -> single value; runs inside the db container with its credentials
    docker compose exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -c "$1"' sh "$1"
}

wait_for_db() {
    # Ask over TCP: during first initialisation Postgres runs a temporary socket-only server.
    for _ in $(seq 1 90); do
        if docker compose exec -T db sh -c 'pg_isready -q -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' 2>/dev/null; then
            sleep 2
            return 0
        fi
        sleep 1
    done
    die "Postgres did not become ready within 90 s (see: docker compose logs db)"
}

dump_db() {  # dump_db <file> : custom-format dump + sha256, checked with pg_restore -l
    local file="$1"
    docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > "$file"
    [[ -s "$file" ]] || die "dump $file is empty"
    docker compose exec -T db pg_restore -l < "$file" > /dev/null || die "dump $file is not readable by pg_restore"
    (cd "$(dirname "$file")" && sha256sum "$(basename "$file")" > "$(basename "$file").sha256")
    ok "$(du -h "$file" | cut -f1)  $file (+ .sha256)"
}

copy_to_research_storage() {  # the share is root-only (see README), hence sudo
    if sudo test -d "$RESEARCH_STORAGE_DIR"; then
        sudo cp "$1" "$1.sha256" "$RESEARCH_STORAGE_DIR/" && ok "copied to $RESEARCH_STORAGE_DIR/"
    else
        warn "$RESEARCH_STORAGE_DIR not available; copy $1 to the Research Storage by hand"
    fi
}

latest_backup() { ls -1t "$BACKUP_DIR"/psynamic_db_before_revision_*.dump 2>/dev/null | head -n 1; }

rollback_hint() {
    local b; b="$(latest_backup || true)"
    [[ -n "$b" ]] || return 0
    cat <<EOF

    To put the OLD database back (only if the site must be restored before Vera has looked at it):
        docker compose down -v
        docker compose up -d db          # then wait ~10 s
        docker compose exec -T db sh -c 'pg_restore -U "\$POSTGRES_USER" -d "\$POSTGRES_DB" --no-owner' < $b
        docker compose up -d db web
    The full log of this run is in $LOG
EOF
}

old_model_dirs() {  # folders in pipeline/models/ that model_paths.json does not reference
    [[ -d pipeline/models ]] || return 0
    local keep
    keep="$(grep -oE '"models/[^/"]+' pipeline/model_paths.json | sed 's#"models/##' | sort -u)"
    find pipeline/models -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | while read -r d; do
        grep -qxF "$d" <<<"$keep" || echo "$d"
    done
}

missing_models() {  # model_paths.json entries whose files are not (all) in pipeline/models/
    local p f
    for p in $(grep -oE '"models/[^"]+"' pipeline/model_paths.json | tr -d '"'); do
        for f in "${MODEL_FILES[@]}"; do
            [[ -f "pipeline/$p/$f" ]] || { echo "$p"; break; }
        done
    done
}

# ----------------------------------------------------------------------------- steps
step_check() {
    say "Preflight checks (nothing is changed)"
    [[ -f docker-compose.yml && -f .env ]] || die "run this from the PsyNamic-Webapp folder (docker-compose.yml and .env must exist)"
    docker compose version > /dev/null || die "docker compose is not available"
    ok "repository: $(pwd), commit $(git log -1 --format='%h %s')"
    if git rev-parse -q --verify ORIG_HEAD > /dev/null; then
        echo "    commit before the last pull (for the record): $(git rev-parse --short ORIG_HEAD)"
    fi
    git status --short | sed 's/^/    git status: /' || true

    for f in pipeline/model_paths.json pipeline/models.sha256 pipeline/download_models.py pipeline/init_db.sh; do
        [[ -f "$f" ]] || die "$f missing - is the latest code pulled?"
    done
    if grep -q 'data/manual/' pipeline/init_db.sh; then
        die "pipeline/init_db.sh still points to data/manual/ - the latest code is not pulled (ask Vera)"
    fi
    local missing=0 f seeds
    seeds="$(grep -oE -- '-[sp] +data/analysis/[^ ]+' pipeline/init_db.sh | awk '{print $2}')" \
        || die "no seed files found in pipeline/init_db.sh"
    for f in $seeds; do
        [[ -f "$f" ]] || { warn "seed file missing: $f"; missing=1; }
    done
    [[ $missing -eq 0 ]] || die "seed files missing (see above)"
    ok "init_db.sh and all $(wc -l <<<"$seeds") seed files in data/analysis/ present"

    local free_gb old old_gb=0
    free_gb="$(df -BG --output=avail . | tail -n 1 | tr -dc '0-9')"
    old="$(old_model_dirs)"
    if [[ -n "$old" ]]; then
        # shellcheck disable=SC2086  # folder names contain no spaces
        old_gb="$( (cd pipeline/models && du -scBG $old 2>/dev/null || true) | tail -n 1 | tr -dc '0-9')"
    fi
    ok "${free_gb} GB free; 'oldmodels' frees ~${old_gb:-0} GB more ($(wc -w <<<"$old") old model folders)"
    if (( free_gb + ${old_gb:-0} < MIN_FREE_GB )); then
        warn "even after deleting the old models only ~$((free_gb + ${old_gb:-0})) GB free, ${MIN_FREE_GB} GB needed (new models ~8.3 GB + image + dumps). Free space first ('docker system df' shows what Docker uses) or ask Vera."
    fi
    local missing n_models
    missing="$(missing_models)"
    n_models="$(grep -c '"model_path"' pipeline/model_paths.json)"
    if [[ -z "$missing" ]]; then
        ok "all ${n_models} new models are in pipeline/models/"
    else
        echo "    new models not downloaded yet: $(wc -l <<<"$missing") of ${n_models}"
    fi

    if docker compose ps --status running --services 2>/dev/null | grep -qx db; then
        ok "live database has $(db_query 'select count(*) from paper') papers"
    else
        warn "db container is not running"
    fi
    local d
    for d in "${FETCH_DIRS[@]}"; do
        [[ -d "$d" ]] && echo "    files in $d: $(find "$d" -mindepth 1 ! -name .gitkeep | wc -l)"
    done
    return 0
}

step_backup() {
    say "Backup of the LIVE database"
    docker compose up -d db > /dev/null
    wait_for_db
    echo "    papers in the live database: $(db_query 'select count(*) from paper')"
    local f="$BACKUP_DIR/psynamic_db_before_revision_${TS}.dump"
    dump_db "$f"
    copy_to_research_storage "$f"
}

step_build() {
    # Only the web image contains code (pages, callbacks, ...). The pipeline/db_init images only hold
    # the (unpinned) Python requirements and run_pipeline.sh, both unchanged, so they are not rebuilt.
    say "Rebuilding the web image"
    docker compose build web || die "building the web image failed (see above); the website still runs the old version"
    ok "web image built"
}

step_models() {
    say "Downloading the 19 new models from Hugging Face (STRIDE-lab, public) into pipeline/models/"
    mkdir -p pipeline/models
    if [[ ! -w pipeline/models ]]; then
        echo "    pipeline/models is not writable by $(whoami); fixing ownership of that folder (sudo)"
        sudo chown "$(id -u):$(id -g)" pipeline/models
    fi
    # Runs in the pipeline image (has huggingface_hub), as the current user so files are not root-owned.
    docker compose run --rm --no-deps -T --user "$(id -u):$(id -g)" -e HF_HOME=/tmp/hf_home \
        pipeline python -m pipeline.download_models
    say "Verifying checksums (114 files)"
    (cd pipeline && sha256sum -c --quiet models.sha256) || die "checksum mismatch - delete the listed model folders and run './deploy_revision.sh models' again"
    ok "all model files match pipeline/models.sha256"
    say "Load test: every model loaded and run once with the pipeline image's transformers (~2-5 min)"
    docker compose run --rm --no-deps -T --user "$(id -u):$(id -g)" -e HF_HOME=/tmp/hf_home \
        pipeline python -m pipeline.download_models --check-only \
        || die "a model does not load in the pipeline image - do NOT continue with 'rebuild'; send Vera the log ($LOG). The site keeps running; only the weekly pipeline (Wed) needs the models."
    ok "all 19 models load and predict"
}

step_rebuild() {
    say "Rebuild the database from data/analysis/"
    local b; b="$(latest_backup || true)"
    [[ -n "$b" ]] || die "no backup found in $BACKUP_DIR - run './deploy_revision.sh backup' first"
    echo "    Latest backup: $b"
    echo "    This DELETES the live database (Docker volume db_data) and rebuilds it."
    echo "    The website is offline from now until the 'start' step (~5-15 min)."
    local m; m="$(missing_models)"
    [[ -z "$m" ]] || warn "$(wc -l <<<"$m") new models are not downloaded yet. The website works without them, but the weekly pipeline needs them: run './deploy_revision.sh download-models' before Wednesday 18:00."
    local reply
    read -r -p "    Type 'yes' to continue: " reply
    [[ "$reply" == "yes" ]] || { echo "    Not confirmed; stopping. Nothing was deleted. Start again later with: ./deploy_revision.sh rebuild-app"; exit 1; }

    docker compose down -v --remove-orphans
    docker compose up -d db
    wait_for_db
    local initlog="$BACKUP_DIR/init_db_${TS}.log"
    echo "    Populating (log: $initlog) ..."
    if ! docker compose run --rm -T db_init > "$initlog" 2>&1; then
        tail -n 30 "$initlog"
        die "init_db.sh failed (full log: $initlog)"
    fi
    tail -n 3 "$initlog"
    echo "    warnings in the log: $(grep -c WARNING "$initlog" || true) (the reference rebuild also had some: failed dosage normalizations, title duplicates, date formats)"
    ok "database rebuilt"
}

step_verify() {
    say "Comparing row counts with the reference rebuild"
    docker compose up -d db > /dev/null
    wait_for_db
    local fail=0
    check_count() {  # label expected sql
        local got; got="$(db_query "$3")"
        if [[ "$got" == "$2" ]]; then
            printf '    %-40s %8s  OK\n' "$1" "$got"
        else
            printf '\033[1;31m    %-40s %8s  expected %s\033[0m\n' "$1" "$got" "$2"; fail=1
        fi
    }
    check_count "papers"                         "$EXPECTED_PAPERS"      "select count(*) from paper"
    check_count "predictions"                    "$EXPECTED_PREDICTIONS" "select count(*) from prediction"
    check_count "prediction models"              "$EXPECTED_PRED_MODELS" "select count(distinct model) from prediction"
    check_count "predictions from old models"    0 "select count(*) from prediction where model <> 'manual_annotation' and model !~ '_2026110[67]\$'"
    check_count "dosage tags"                    "$EXPECTED_NER_TAGS"    "select count(*) from ner_tag"
    check_count "papers with dosage tags"        "$EXPECTED_NER_PAPERS"  "select count(distinct paper_id) from ner_tag"
    check_count "dosage tags from old models"    0 "select count(*) from ner_tag where model <> 'manual_annotation' and model !~ '_2026110[67]\$'"
    check_count "dosage normalizations"          "$EXPECTED_DOSAGE_NORM" "select count(*) from dosage_normalization"
    [[ $fail -eq 0 ]] || die "counts differ from the reference - stop here and send Vera the log ($LOG)"
    ok "all counts match"
}

step_snapshot() {
    say "Snapshot of the rebuilt database (= dataset at the ${CUTOFF} cutoff, before any new weekly fetch)"
    docker compose up -d db > /dev/null
    wait_for_db
    local f="$BACKUP_DIR/psynamic_db_cutoff_20261031_${TS}.dump"
    dump_db "$f"
    copy_to_research_storage "$f"
}

step_start() {
    say "Starting the webapp"
    docker compose up -d db web
    for _ in $(seq 1 60); do
        if curl -fsS -o /dev/null http://127.0.0.1:8050/; then
            ok "webapp answers on port 8050 - now check https://psynamic.dcr.unibe.ch in a browser"
            return 0
        fi
        sleep 2
    done
    die "webapp does not answer on port 8050 after 2 min (see: docker compose logs web)"
}

step_olddata() {
    say "Old automated-fetch data (all weekly batches so far, predicted with the OLD models)"
    echo "    They are superseded by the rebuilt database (PubMed up to ${CUTOFF}); everything after the"
    echo "    cutoff is fetched again by the 'pipeline' step."
    local d total=0 n
    for d in "${FETCH_DIRS[@]}"; do
        mkdir -p "$d" 2>/dev/null || sudo mkdir -p "$d"
        n="$(find "$d" -mindepth 1 ! -name .gitkeep | wc -l)"
        total=$((total + n))
        printf '    %-28s %5s files  %s\n' "$d" "$n" "$(du -sh "$d" | cut -f1)"
    done
    if (( total == 0 )); then ok "nothing to delete"; return 0; fi

    echo "    Syncing them to the Research Storage first (backup.sh; rsync without --delete, so the copies stay there) ..."
    if sudo ./backup.sh > /dev/null; then
        ok "synced to $RESEARCH_STORAGE_DIR (log: log/backup.log)"
    else
        warn "backup.sh failed (see log/backup.log)"
        confirm "Delete anyway, WITHOUT an archived copy?" || { echo "    Kept."; return 0; }
    fi

    confirm "Delete these ${total} files now?" || { echo "    Kept."; return 0; }
    for d in "${FETCH_DIRS[@]}"; do
        find "$d" -mindepth 1 ! -name .gitkeep -delete 2>/dev/null \
            || sudo find "$d" -mindepth 1 ! -name .gitkeep -delete
    done
    ok "deleted (folders kept)"
}

step_fetchdate() {
    say "Weekly fetch continues from the cutoff"
    local f=data/last_data_fetch.txt last
    last="$(tail -n 1 "$f" | tr -d '[:space:]')"
    if [[ "$last" == "$CUTOFF" ]]; then
        ok "last line is already $CUTOFF"
        return 0
    fi
    # The pipeline only reads the last line, so the old history is not needed; keep a copy for rollback.
    cp "$f" "$BACKUP_DIR/last_data_fetch_before_revision_${TS}.txt"
    echo "    last line now: $last -> replacing the file with $CUTOFF (old file: $BACKUP_DIR/last_data_fetch_before_revision_${TS}.txt)"
    if [[ -w "$f" ]]; then echo "$CUTOFF" > "$f"; else echo "$CUTOFF" | sudo tee "$f" > /dev/null; fi
    sed 's/^/    /' "$f"
    ok "next pipeline run fetches PubMed from $CUTOFF onwards"
}

step_oldmodels() {
    say "Deleting the old models in pipeline/models/ (makes room for the new ones)"
    echo "    Safe before the download: the website does not load them (only the weekly pipeline does,"
    echo "    Wednesdays), and all of them are on Hugging Face (STRIDE-lab, tag submission-v1)."
    echo "    Folders listed in the new model_paths.json are kept."
    local old; old="$(old_model_dirs)"
    if [[ -z "$old" ]]; then ok "none"; return 0; fi
    while read -r d; do du -sh "pipeline/models/$d" 2>/dev/null | sed 's/^/    /' || echo "    $d"; done <<<"$old"
    confirm "Delete these folders?" || { echo "    Kept."; return 0; }
    while read -r d; do
        rm -rf "pipeline/models/$d" 2>/dev/null || sudo rm -rf "pipeline/models/$d"
    done <<<"$old"
    ok "deleted; $(df -h --output=avail . | tail -n 1 | tr -d ' ') free"
}

step_pipeline() {
    say "Running the weekly pipeline once (fetch since ${CUTOFF}, predict with the new models, populate)"
    [[ "$(tail -n 1 data/last_data_fetch.txt | tr -d '[:space:]')" == "$CUTOFF" ]] \
        || die "data/last_data_fetch.txt does not end with $CUTOFF - run './deploy_revision.sh rebuild-app' first"
    [[ -z "$(missing_models)" ]] \
        || die "new models missing in pipeline/models/ - run './deploy_revision.sh download-models' first"
    local d
    for d in "${FETCH_DIRS[@]}"; do mkdir -p "$d" 2>/dev/null || sudo mkdir -p "$d"; done
    docker compose up -d db > /dev/null
    wait_for_db
    local before; before="$(db_query 'select count(*) from paper')"
    docker compose up -d pipeline
    echo "    Started; it keeps running in the background, also if you log out."
    echo "    Follow it with:  docker compose logs -f pipeline   (log files: pipeline/log/)"
    if confirm "Wait here until it has finished (~1 h or more)?"; then
        local code; code="$(docker wait webapp_pipeline)"
        local after; after="$(db_query 'select count(*) from paper')"
        if [[ "$code" == "0" ]]; then
            ok "pipeline finished: papers $before -> $after"
        else
            die "pipeline exited with code $code (see: docker compose logs pipeline, pipeline/log/)"
        fi
    fi
}

# ----------------------------------------------------------------------------- main
usage() {
    cat <<EOF
Usage: ./deploy_revision.sh <part or step> ...

Parts, in this order (each can run at a different time):
  download-models   website keeps running
                    steps: ${PART_DOWNLOAD_MODELS[*]}
  rebuild-app       website offline ~5-15 min
                    steps: ${PART_REBUILD_APP[*]}
  run-pipeline      ~1 h or more, runs in the background
                    steps: ${PART_RUN_PIPELINE[*]}

Single steps (to re-run one): ${STEPS[*]}
EOF
}

# Expand parts into steps and validate everything before anything runs.
todo=()
for a in "$@"; do
    case "$a" in
        download-models) todo+=("${PART_DOWNLOAD_MODELS[@]}") ;;
        rebuild-app)     todo+=("${PART_REBUILD_APP[@]}") ;;
        run-pipeline)    todo+=("${PART_RUN_PIPELINE[@]}") ;;
        -h|--help)       usage; exit 0 ;;
        *) [[ " ${STEPS[*]} " == *" $a "* ]] || { echo "Unknown part or step '$a'."; echo; usage; exit 2; }
           todo+=("$a") ;;
    esac
done
[[ ${#todo[@]} -gt 0 ]] || { usage; exit 0; }

mkdir -p "$BACKUP_DIR"
LOG="$BACKUP_DIR/deploy_revision_${TS}.log"
exec > >(tee -a "$LOG") 2>&1
echo "PsyNamic revision deployment: $* - log: $LOG"

for s in "${todo[@]}"; do
    "step_$s"   # no `|| ...` here: that would switch off `set -e` inside the step
done
say "Done: $*. Log: $LOG"
