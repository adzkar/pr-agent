# --- dispatch ---------------------------------------------------------------------------

# OMZ-style release check: refresh the record in the background; the notice lands on a
# later run. Internal/machine-readable commands skip it; the watcher logs it instead.
# State bootstrap and settings resolve here, after every module is parsed, so no
# module has a source-time side effect and tests can source them (tests/lib.sh src_load).
bootstrap
load_settings
maybe_update_check
case "${1:-}" in
  _loop)  if upd="$(pending_update_version)"; then
            log "pr-agent v$upd released upstream — 'pr-agent update' installs it"
          fi ;;
  _check|_tell|map|peek|config|status|st|version|update|help|-h|--help|--version|-v|_gather|_layout) ;;
  *)      if [ -t 1 ] && upd="$(pending_update_version)"; then
            printf '%s\n' "${C_DIM:-}→ pr-agent v$upd available — run 'pr-agent update'${C_RESET:-}"
          fi ;;
esac

case "${1:-}" in
  init)      shift; cmd_init "$@" ;;
  on)        shift; cmd_on "$@" ;;
  off)       shift; cmd_off "$@" ;;
  status|st) shift; cmd_status "$@" ;;
  logs)      shift; cmd_logs "$@" ;;
  add)
    shift; need_repo
    t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
    [ "$t" != "all" ] || die "watching $(scope_label) — nothing to add (use 'pr-agent on N...' for an explicit list)"
    for n in "$@"; do need_real_pr "$n"; done
    echo "$t $*" | tr ' ' '\n' | { grep -E '^[0-9]+$' || true; } | sort -un | tr '\n' ' ' | sed 's/ $//' >"$STATE_DIR/targets"
    echo "targets: $(cat "$STATE_DIR/targets")" ;;
  rm)
    shift; need_repo
    t="$(cat "$STATE_DIR/targets" 2>/dev/null || echo all)"
    [ "$t" != "all" ] || die "watching $(scope_label) — use 'pr-agent pause N' to skip one"
    echo "$t" | tr ' ' '\n' | awk -v drop=" $* " 'NF && index(drop, " " $1 " ") == 0' | tr '\n' ' ' | sed 's/ $//' >"$STATE_DIR/targets"
    echo "targets: $(cat "$STATE_DIR/targets")" ;;
  run)       shift; need_repo; map_init; cmd_run "$@" ;;
  tell)      shift; need_repo; map_init; cmd_tell "$@" ;;
  _tell)     shift; _tell "$@" ;;
  _check)    shift; need_repo; map_init; refresh_prs 0; check_pr "$1" "" "" "${2:-watch}" ;;
  _ensure)   shift; need_repo; map_init; ensure_worktree "$@" ;;   # internal — test/smoke.sh drives these
  _blocked)  shift; need_repo; still_blocked "$@" ;;               # internal — rc 0 blocked / 1 free / 2 indeterminate
  _gather)   shift; need_repo; status_gather "${1:-0}" ;;          # internal — prints the status snapshot (JSON)
  _layout)   shift; [ -f "${1:-}" ] || die "usage: pr-agent _layout SNAPSHOT [COLS [ROWS [EVERY [META_OUT [HOFF [VOFF [LIVE]]]]]]]"
             setup_colors; status_layout "$1" "${2:-$(term_cols)}" "${3:-}" "${4:-}" "${5:-}" "${6:-0}" "${7:-0}" "${8:-}" ;;
  attach)    shift; need_repo; cmd_attach "$@" ;;
  peek)      shift; cmd_peek "$@" ;;
  mark-seen) shift; cmd_mark_seen "$@" ;;
  pause)     shift; need_real_pr "${1:-}"; map_set "$1" paused 1; log "PR #$1: paused" >/dev/null; echo "PR #$1: paused — no automatic runs until 'pr-agent resume $1'" ;;
  resume)    shift; need_real_pr "${1:-}"; map_del "$1" paused; map_del "$1" skip_logged; log "PR #$1: resumed" >/dev/null; echo "PR #$1: resumed" ;;
  retry)     shift; cmd_retry "$@" ;;
  reset)     shift; need_real_pr "${1:-}"
             map_del "$1" session_id; map_set "$1" fail_count 0; map_del "$1" gave_up
             map_del "$1" retry_count; map_del "$1" retry_gave_up; map_del "$1" retry_skip_logged; map_del "$1" retry_last_ping_ts
             map_del "$1" sync_pending; map_del "$1" sync_blocked; map_del "$1" sync_blocked_key
             map_del "$1" sync_done_key; map_del "$1" sync_fail_key; map_set "$1" sync_fails 0; map_del "$1" sync_unblock
             map_del "$1" stack_key; map_del "$1" stack_restacked_key; map_del "$1" stack_fail_key; map_del "$1" stack_fails
             map_del "$1" stack_blocked_key; map_del "$1" stack_commented_key; map_del "$1" stack_rebase_failed_key
             map_del "$1" stack_merge_fail_key; map_del "$1" stack_merge_fails; map_del "$1" stack_merge_commented_key
             map_del "$1" stack_repair_blocked; map_del "$1" stack_phase
             map_del "$1" stack_members; map_del "$1" stack_tip_pr; map_del "$1" stack_tip_sha
             map_del "$1" stack_orig_tip_base; map_del "$1" stack_merge_style_used
             map_del "$1" stack_verify_started_at; map_del "$1" stack_merged_at; map_del "$1" stack_strays
             map_del "$1" worktree_blocked; map_del "$1" blocked_logged
             echo "PR #$1: session forgotten — the next round starts a fresh agent session" ;;
  reset-rounds) shift; need_real_pr "${1:-}"
             map_del "$1" rounds; map_del "$1" skip_logged
             echo "PR #$1: round counter reset — auto-runs resume at the next cycle" ;;
  gc)        shift; cmd_gc "$@" ;;
  sync)      shift; cmd_sync "$@" ;;
  stack)     shift; cmd_stack "$@" ;;
  config)    cmd_config ;;
  map)       map_init; jq . "$MAP_FILE" ;;
  version|--version|-v) echo "pr-agent $VERSION" ;;
  update)    shift; cmd_update "$@" ;;
  _loop)     need_repo; watch_loop ;;
  help|-h|--help) usage 0 ;;
  *)         usage ;;
esac
