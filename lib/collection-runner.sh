#!/usr/bin/env bash
# collection-runner.sh — per-collection execution helpers for Bruno.
#
# Exported functions (must be exported with `export -f` by the dispatcher
# before spawning subprocesses):
#   resolve_folders      — resolves folder names to relative paths inside a collection
#   list_bru_run_targets — request files in this collection, excluding nested collections
#   run_bru              — runs bru.js with timeout; appends optional folder args
#                          and --tags when BRUNO_TAGS_CLI is set
#   write_allure_placeholder — writes a synthetic skipped/broken Allure result JSON
#   wait_for_collection_slot — semaphore: blocks until one active PID slot is free
#   run_collection_body  — top-level per-collection entry point (called by dispatcher)

# ---------------------------------------------------------------------------
# resolve_folders ARRAY_NAME
#
# Populates the global RESOLVED_FOLDERS array by searching the current
# directory for each folder name in the named array argument.
#
# Args:
#   $1  Name of a bash array variable (passed by reference) holding folder names.
#
# Globals read:  (none beyond the named array)
# Globals set:   RESOLVED_FOLDERS
# ---------------------------------------------------------------------------
resolve_folders() {
  local -n _folders_ref="$1"
  RESOLVED_FOLDERS=()

  if [ "${#_folders_ref[@]}" -eq 0 ]; then
    return 0
  fi

  for folder in "${_folders_ref[@]}"; do
    local found_any=false

    while IFS= read -r found; do
      echo "Found folder: $found"
      RESOLVED_FOLDERS+=("$found")
      found_any=true
    done < <(find . -maxdepth 5 -type d -name "$folder" \
               -not -path "*/.git/*" -not -path "*/node_modules/*")

    if [ "$found_any" = false ]; then
      echo "Folder not found in collection: $folder"
    fi
  done
}

# ---------------------------------------------------------------------------
# list_bru_run_targets
#
# If this collection contains nested collections (subdirs with collection.bru),
# populate BRU_RUN_TARGETS with this collection's own request files so bru
# does not recurse into nested collections (and their environments/).
# If there are no nested collections, BRU_RUN_TARGETS is empty and the caller
# should run the full collection (no extra bru path args).
#
# Globals set:   BRU_RUN_TARGETS, NESTED_COLLECTION_DIRS
# ---------------------------------------------------------------------------
list_bru_run_targets() {
  BRU_RUN_TARGETS=()
  NESTED_COLLECTION_DIRS=()
  local dir f

  while IFS= read -r dir; do
    NESTED_COLLECTION_DIRS+=("$dir")
  done < <(find . -mindepth 2 -type f -name "collection.bru" \
             ! -path "*/.git/*" \
             ! -path "*/node_modules/*" \
             -exec dirname {} \; | sort -u)

  if [ "${#NESTED_COLLECTION_DIRS[@]}" -eq 0 ]; then
    return 0
  fi

  echo "ℹ️ Nested collections excluded from this run:"
  printf "  %s\n" "${NESTED_COLLECTION_DIRS[@]}"

  while IFS= read -r f; do
    local skip=false
    local nested
    for nested in "${NESTED_COLLECTION_DIRS[@]}"; do
      case "$f" in
        "$nested"|"$nested"/*) skip=true; break ;;
      esac
    done
    if [ "$skip" = true ]; then
      continue
    fi
    BRU_RUN_TARGETS+=("$f")
  done < <(find . -type f -name "*.bru" \
             ! -name "collection.bru" \
             ! -name "folder.bru" \
             ! -path "*/environments/*" \
             ! -path "*/.git/*" \
             ! -path "*/node_modules/*" \
             | sort)

  echo "ℹ️ Request files in this collection: ${#BRU_RUN_TARGETS[@]}"
}

# ---------------------------------------------------------------------------
# run_bru REPORT_PATH LOG_PATH TRACE_ID [FOLDER...]
#
# Runs bru.js with a timeout, streaming output to tee. Optional trailing
# arguments are passed directly to bru as folder targets.
#
# Args:
#   $1  Path for the --reporter-json output file
#   $2  Path for the raw tee log file
#   $3  X-B3-TraceId value for this test case, or "" to skip B3 propagation
#   $@ (remaining)  Optional folder paths to restrict the run
#
# Globals read:  BRU_BIN, COLLECTION_TIMEOUT, BRUNO_FLAGS_CLI,
#                BRUNO_ENV_STR, BRUNO_GLOBAL_ENV, BRUNO_WORKSPACE_PATH,
#                BRUNO_TAGS_CLI, TMP_DIR
# Returns:       exit code from bru.js (propagated through the pipe via PIPESTATUS)
# ---------------------------------------------------------------------------
run_bru() {
  local report_path="$1"
  local log_path="$2"
  local trace_id="$3"
  shift 3

  if [ -n "${BRUNO_ENV_STR}" ]; then
    local env_flag="--env ${BRUNO_ENV_STR}"
  else
    local env_flag=""
  fi

  if [ -n "${BRUNO_GLOBAL_ENV}" ]; then
    local ws_path=""
    if [ -n "${BRUNO_WORKSPACE_PATH}" ] && [ -f "${BRUNO_WORKSPACE_PATH}/workspace.yml" ]; then
      ws_path="--workspace-path ${BRUNO_WORKSPACE_PATH}"
    fi
    local global_env_flags="--global-env ${BRUNO_GLOBAL_ENV} ${ws_path}"
  else
    local global_env_flags=""
  fi

  if [ -n "${BRUNO_TAGS_CLI}" ]; then
    local tags_flag="--tags ${BRUNO_TAGS_CLI}"
  else
    local tags_flag=""
  fi

  if [ -n "$trace_id" ]; then
    local trace_flag="--env-var X_B3_TRACE_ID=${trace_id}"
  else
    local trace_flag=""
  fi

  # shellcheck disable=SC2086
  timeout -s TERM -k 30 \
    "${COLLECTION_TIMEOUT:-3600}s" \
    "${BRU_BIN}/bru.js" run \
    ${BRUNO_FLAGS_CLI:-"--insecure"} \
    ${env_flag} \
    ${global_env_flags} \
    ${tags_flag} \
    ${trace_flag} \
    --reporter-json "${report_path}" \
    "$@" \
    2>&1 | tee "${log_path}"

  return "${PIPESTATUS[0]}"
}

# ---------------------------------------------------------------------------
# write_allure_placeholder STATUS NAME MESSAGE TRACE
#
# Writes a minimal Allure result JSON for a collection that could not be run
# (skipped or broken).  The file is written to PATH_TO_ALLURE_RESULTS.
#
# Args:
#   $1  status  — "skipped" or "broken"
#   $2  name    — human-readable test/collection name
#   $3  message — statusDetails.message
#   $4  trace   — statusDetails.trace
#
# Globals read:  PATH_TO_ALLURE_RESULTS
# ---------------------------------------------------------------------------
write_allure_placeholder() {
  local status="$1"
  local name="$2"
  local message="$3"
  local trace="$4"

  local uuid
  uuid=$(cat /proc/sys/kernel/random/uuid)
  local ts
  ts=$(date +%s)

  cat > "${PATH_TO_ALLURE_RESULTS}/${uuid}-result.json" <<EOF
{
  "uuid": "${uuid}",
  "name": "${name}",
  "status": "${status}",
  "stage": "finished",
  "labels": [
    { "name": "parentSuite", "value": "Bruno" },
    { "name": "suite",       "value": "${name}" }
  ],
  "statusDetails": {
    "message": "${message}",
    "trace":   "${trace}"
  },
  "start": ${ts}000,
  "stop":  ${ts}000
}
EOF
}

# ---------------------------------------------------------------------------
# wait_for_collection_slot
#
# Blocks until one PID in the global active_collection_pids array has exited,
# then removes it from the array.
#
# Globals read/write:  active_collection_pids
# ---------------------------------------------------------------------------
wait_for_collection_slot() {
  while true; do
    for idx in "${!active_collection_pids[@]}"; do
      local pid="${active_collection_pids[$idx]}"

      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" || true
        unset 'active_collection_pids[idx]'
        active_collection_pids=("${active_collection_pids[@]}")
        return 0
      fi
    done

    sleep 1
  done
}

# ---------------------------------------------------------------------------
# run_collection_body COLLECTION_DIR
#
# Entry point for a single collection subprocess.  Resolves folders, runs
# bru.js, converts the JSON report to Allure, and writes a placeholder on
# failure.
#
# Args:
#   $1  collection_dir — path relative to PROJECT_DIR
#
# Globals read:  PROJECT_DIR, PATH_TO_ATTACHMENTS_DIR, PATH_TO_ALLURE_RESULTS,
#                BRUNO_FOLDERS_STR, BRU_BIN, BRUNO_ENV_STR, BRUNO_GLOBAL_ENV,
#                BRUNO_WORKSPACE_PATH, BRUNO_ENV_VARS_CLI, BRUNO_FLAGS_CLI,
#                BRUNO_TAGS_CLI, COLLECTION_TIMEOUT, PROJECT_ID,
#                RUN_ID (B3 trace propagation, see compose_b3_trace_id in tools/b3_trace.sh)
# ---------------------------------------------------------------------------
# One file per finished collection. The progress publisher counts these files.
# The dispatch index keeps two collections with the same slug from sharing a file.
_atp3_mark_collection_done() {
  local name="$1"
  local dir="${TMP_DIR:-}/atp3-collections-done"
  [ -n "${TMP_DIR:-}" ] && [ -n "$name" ] || return 0
  mkdir -p "$dir" 2>/dev/null || return 0
  : > "${dir}/${ATP3_COLLECTION_INDEX:+${ATP3_COLLECTION_INDEX}-}${name}"
}

run_collection_body() {
  local collection_dir="$1"
  local collection_file_slug
  collection_file_slug=$(bruno_collection_file_slug "$collection_dir")
  local collection_path="${PROJECT_DIR:-$TMP_DIR}/${collection_dir}"
  local collection_path_in_collections="${PROJECT_DIR:-$TMP_DIR}/collections/${collection_dir}"

  # Deserialise the folder list from the exported string (arrays cannot be
  # exported across process boundaries, so the dispatcher serialises them).
  local -a BRUNO_FOLDERS_ARRAY=()
  if [ -n "$BRUNO_FOLDERS_STR" ]; then
    mapfile -t BRUNO_FOLDERS_ARRAY <<< "$BRUNO_FOLDERS_STR"
  fi

  echo "➡️ Processing collection: $collection_path"

  if [ ! -d "$collection_path" ] && [ ! -d "$collection_path_in_collections" ]; then
    echo "❌ Collection not found: $collection_path or $collection_path_in_collections — skipping"
    _atp3_mark_collection_done "$collection_file_slug"
    write_allure_placeholder \
      "skipped" \
      "Collection: $(bruno_collection_display_name "$collection_dir")" \
      "Collection directory not found: $collection_path or $collection_path_in_collections" \
      ""
    return 0
  fi

  local collection_name
  collection_name=$(bruno_collection_display_name "$collection_dir")
  local bruno_report_path="${PATH_TO_ATTACHMENTS_DIR}/${collection_file_slug}-result.json"
  local raw_log_path="${PATH_TO_ATTACHMENTS_DIR}/${collection_file_slug}.raw.log"

  local collection_start_ts
  collection_start_ts=$(date +%s)
  echo "🚀 START collection=${collection_name} pid=$$ time=$(date '+%H:%M:%S')"

  pushd "$collection_path" > /dev/null || {
    _atp3_mark_collection_done "$collection_file_slug"
    return 1
  }
  # Remember the collection root: popd below changes $PWD before conversion.
  local collection_root="$PWD"

  # One test case = one collection run: a single X-B3-TraceId covers every
  # request in this collection; each request gets its own X-B3-SpanId (set by
  # the injected pre-request script, see bru-inject-b3-headers.js).
  node /scripts/tools/bru-inject-b3-headers.js "$collection_path" || true
  local b3_trace_id
  b3_trace_id="$(compose_b3_trace_id)"

  # Resolve requested folder names to real paths inside this collection.
  RESOLVED_FOLDERS=()
  resolve_folders BRUNO_FOLDERS_ARRAY

  local run_ok=true
  local skipped_empty=false

  if [ -n "${BRUNO_TAGS_CLI}" ]; then
    echo "🏷️ Tag filter: ${BRUNO_TAGS_CLI}"
  fi

  if [ "${#BRUNO_FOLDERS_ARRAY[@]}" -eq 0 ]; then
    # Full-collection mode. Nested collections are discovered separately, so
    # exclude their trees.
    list_bru_run_targets

    if [ "${#NESTED_COLLECTION_DIRS[@]}" -gt 0 ] && [ "${#BRU_RUN_TARGETS[@]}" -eq 0 ]; then
      echo "ℹ️ No request files in this collection (nested collections run separately) — skipping"
      skipped_empty=true
    else
      echo "🔍 Running full collection"
      echo "🚀 BRUNO RUN START collection=${collection_name} pid=$$ mode=full time=$(date '+%H:%M:%S')"

      local -a bru_args=()
      if [ "${#BRU_RUN_TARGETS[@]}" -gt 0 ]; then
        bru_args=("${BRU_RUN_TARGETS[@]}")
      fi

      if ! run_bru "$bruno_report_path" "$raw_log_path" "$b3_trace_id" "${bru_args[@]}"; then
        echo "❌ FAILED: ${collection_name} rc=$?"
        echo "----- LAST 200 LINES: ${collection_name} -----"
        tail -n 200 "${raw_log_path}" || true
        echo "--------------------------------------------"
        touch "${TMP_DIR}/.collection_failed"
        run_ok=false
      else
        echo "✅ SUCCESS: ${collection_name}"
      fi

      echo "🏁 BRUNO RUN END collection=${collection_name} pid=$$ time=$(date '+%H:%M:%S')"
    fi

  elif [ "${#RESOLVED_FOLDERS[@]}" -eq 0 ]; then
    # Folder-filter requested but nothing matched — skip with a placeholder
    echo "❌ No matching folders found — skipping collection"
    popd > /dev/null || {
      _atp3_mark_collection_done "$collection_file_slug"
      return 1
    }
    _atp3_mark_collection_done "$collection_file_slug"
    write_allure_placeholder \
      "skipped" \
      "Collection: ${collection_name}" \
      "No matching folders found" \
      "Folders: ${BRUNO_FOLDERS_ARRAY[*]}"
    local collection_end_ts
    collection_end_ts=$(date +%s)
    echo "🏁 FINISHED collection=${collection_name} pid=$$ duration=$((collection_end_ts-collection_start_ts))s"
    return 0

  else
    # Folder-filter mode
    echo "🔍 Running folders: ${RESOLVED_FOLDERS[*]}"
    echo "BRUNO RUN START collection=${collection_name} pid=$$ mode=folders time=$(date '+%H:%M:%S')"

    if ! run_bru "$bruno_report_path" "$raw_log_path" "$b3_trace_id" "${RESOLVED_FOLDERS[@]}"; then
      echo "❌ FAILED: ${collection_name} rc=$?"
      echo "----- LAST 200 LINES: ${collection_name} -----"
      tail -n 200 "${raw_log_path}" || true
      echo "--------------------------------------------"
      touch "${TMP_DIR}/.collection_failed"
      run_ok=false
    else
      echo "✅ SUCCESS: ${collection_name}"
    fi

    echo "🏁 BRUNO RUN END collection=${collection_name} pid=$$ time=$(date '+%H:%M:%S')"
  fi

  popd > /dev/null || {
    _atp3_mark_collection_done "$collection_file_slug"
    return 1
  }

  local collection_end_ts
  collection_end_ts=$(date +%s)
  echo "🏁 FINISHED collection=${collection_name} pid=$$ duration=$((collection_end_ts-collection_start_ts))s time=$(date '+%H:%M:%S')"

  # Count the collection before any Allure file, so the progress watch sees it.
  _atp3_mark_collection_done "$collection_file_slug"

  # Convert report or write a broken placeholder
  if [ "$skipped_empty" = true ]; then
    echo "ℹ️ ${collection_name} -> 0 tests (no own requests)"
    printf "%s,%s\n" "${collection_name}" "0" >> "${TMP_DIR}/tests_count.csv"
    echo "🏁 COLLECTION FULLY FINISHED collection=${collection_name} pid=$$ time=$(date '+%H:%M:%S')"
  elif [ -f "$bruno_report_path" ]; then
    echo "🔍 Parsing report: ${bruno_report_path}"
    local count
    count=$(jq '
      def is_reportable:
        ((.path // .filename // .file // .name // "") | gsub("\\\\"; "/") | ascii_downcase) as $p
        | ((.name // "") | ascii_downcase) as $n
        | ($p | split("/") | index("environments") | not)
          and ($p | test("(^|/)collection\\.bru$") | not)
          and ($n != "collection.bru")
          and ($n != "folder.bru")
          and ($n != "collection");
      def results:
        if type=="array" then
          if (.[0]?|type)=="object" and (.[0]?|has("results")) then [.[].results[]]
          else . end
        elif type=="object" and has("results") then .results
        else [] end;
      [results[] | select(is_reportable)] | length
    ' "$bruno_report_path")
    echo "✅ ${collection_name} -> ${count} tests"
    printf "%s,%s\n" "${collection_name}" "${count}" >> "${TMP_DIR}/tests_count.csv"
    if [ "$count" -eq 0 ]; then
      echo "ℹ️ No tests in Bruno report — skipping Allure conversion for ${collection_name}"
    else
      node /scripts/tools/bruno-to-allure.js \
        "$bruno_report_path" \
        "$PATH_TO_ALLURE_RESULTS" \
        "$collection_name" \
        "$collection_root" \
        "$raw_log_path"
    fi
    echo "🏁 COLLECTION FULLY FINISHED collection=${collection_name} pid=$$ time=$(date '+%H:%M:%S')"
  else
    echo "❌ Bruno report missing — writing broken result to Allure"
    write_allure_placeholder \
      "broken" \
      "Collection: ${collection_name}" \
      "Bruno report file not generated" \
      "See raw log: ${raw_log_path}"
  fi

  if [ "$run_ok" = false ]; then
    return 1
  fi
  return 0
}
