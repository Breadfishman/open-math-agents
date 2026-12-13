#!/usr/bin/env bash
# Batch pull requests (#164313, CydeWeys's follow-up): anyone may send many files in ONE pull request titled
# "[batch] ...", instead of one pull request per file. The regular pipeline skips such pull requests (check-proof.yml,
# verdict_one.sh, backlog_pass.sh, sweep_dead.py); this job (.github/workflows/batch-pr.yml) takes them:
#   - each file is checked on its own with the batch checker's own check (tools/batch_check.sh commit: the one-file
#     rules, the shortest-proof rule, the trusted lint and the Lean check in the sandbox), as a commit of main plus that
#     one file;
#   - statements first, then reductions, then proofs, each phase on top of main plus the files of the batch already
#     accepted, so a proof may travel with its own statement or reduction;
#   - every accepted file lands in ONE commit on main, with the pull request's head as second parent (GitHub marks the
#     pull request merged); a file whose prerequisite changed on main meanwhile, or that someone else landed first, is
#     left out;
#   - each landed file is credited as if it had been filed alone (tools/credit.sh, one file at a time), under its own
#     link. A proof or reduction whose statement (or reduction) came in the same batch is HELD: credited only once the
#     batch is HOLD_HOURS old (48) and its statement is not flagged in content/open_review.json or
#     content/community_review.json on main, so an easy statement and its own proof earn nothing until the statement
#     has stood review (CydeWeys, part 2). The scheduled sweep sends held credit when it becomes due;
#   - one comment lists every file with its verdict. Rejected files are not merged; they may be sent again.
# Usage: batch_pr.sh <pull request number> | --queue (every open [batch] pull request, oldest first, at most
# BATCH_QUEUE_MAX = 3) | --sweep (held credit of recent batches that became due) | --loop (open batches as they come,
# the site's queue (tools/site_batch.sh, while the site is live) and the sweeps, for BATCH_LOOP_MINUTES).
# Needs: REPO GH_TOKEN, WS (a sparse checkout of main with tools data reductions statements and full history, which this
# job moves), BC (work dir), and for the Lean check OMA_FC ELAN_HOME (as the batch checker). Optional: LANES (checks run
# at once, 2), BATCH_MAX (files, 200), HOLD_HOURS (48), DRY_RUN=1 (check and report only), CREDIT_ONLY=1 (send the
# credit of a batch already on main again; the site records each file under its own link, so sending again is safe),
# CHECK (the checker, default this checkout's tools/batch_check.sh), BATCH_PR_DEADLINE and BATCH_ALONE_SECONDS (below).
# SITE_NO_LOCAL_LEAN=1 (a runner that must never run a submission's Lean: batch-pr.yml sets it on every runner that is
# not GitHub-hosted): a batch's files are checked here with Lean (CHECK), so no batch is checked: a pull request's run
# and --queue refuse (exit 9), the loop skips the batches (its site claims, tools/site_batch.sh, go to the checking
# server, and the sweeps run); credit (CREDIT_ONLY, --sweep) and a batch already checked (the loop's group) are not checks.
# OMA_NO_LOCAL_CHECKS=1 (the runner's own hard switch, from its .env or service environment: no workflow sets it) implies
# it, whatever SITE_NO_LOCAL_LEAN says.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/tools/batch_lib.sh" || { echo "cannot load tools/batch_lib.sh" >&2; exit 1; }
REPO="${REPO:?}"; WS="${WS:?}"; BC="${BC:?}"
LANES="${LANES:-2}"; BATCH_MAX="${BATCH_MAX:-200}"; DRY_RUN="${DRY_RUN:-0}"; CREDIT_ONLY="${CREDIT_ONLY:-0}"
HOLD_HOURS="${HOLD_HOURS:-48}"; SWEEP="${SWEEP:-0}"
NOLOCAL=0; [[ ${SITE_NO_LOCAL_LEAN:-0} == 0 ]] || NOLOCAL=1   # (anything but 0 or unset: on, fail closed)
nl_src=""; [[ ${OMA_NO_LOCAL_CHECKS:-0} == 0 ]] || { NOLOCAL=1; SITE_NO_LOCAL_LEAN=1; export SITE_NO_LOCAL_LEAN; nl_src=" (OMA_NO_LOCAL_CHECKS=1)"; }
nolocal_msg="SITE_NO_LOCAL_LEAN=1$nl_src: [batch] pull requests are checked with Lean on the runner (tools/batch_check.sh), which this runner must never do: they need a hosted runner"
case "${1:-}" in
  --queue)  # every open [batch] pull request, oldest first (one search call), each in its own run of this script
    (( ! NOLOCAL )) || { echo "$nolocal_msg: nothing checked" >&2; exit 9; }
    timeout 60 gh api -X GET search/issues -f q="repo:$REPO is:pr is:open base:main in:title \"[batch]\"" -f sort=created \
      -f order=asc -f per_page=30 --jq '.items[] | select(.title | test("^\\s*\\[batch\\]"; "i")) | .number' > "$BC.queue" 2>/dev/null ||
      { echo "cannot list open batches" >&2; exit 1; }
    head -n "${BATCH_QUEUE_MAX:-3}" "$BC.queue" | while read -r n; do BC="$BC.$n" bash "$0" "$n" || true; done
    exit 0 ;;
  --loop)  # batches as they come (tools/oma.sh sends them by itself): every open batch, oldest first, for
           # BATCH_LOOP_MINUTES, then the workflow starts itself again; the held credit that became due every
           # BATCH_SWEEP_MINUTES (that became due in the last day). A batch left open (a fault, a push GitHub refused, an updated head) is tried again after
           # BATCH_RETRY_MINUTES. Landings are at least BATCH_PUSH_GAP seconds apart, across jobs too (the last batch
           # commit on main): every push to main costs GitHub work on every open pull request. With BATCH_SHARDS jobs at
           # once, this one takes the batches whose number modulo BATCH_SHARDS is BATCH_SHARD; shard 0 also sweeps.
           # A pass (the queue and the map read once, one batch per author) ends after BATCH_PASS_MINUTES (45) once it
           # has taken a batch: the queue and the map are read again and every author gets another turn (a pass over
           # the whole queue takes longer than a run, so otherwise an author got one batch per run).
    end=$(( $(date +%s) + ${BATCH_LOOP_SECONDS:-$(( ${BATCH_LOOP_MINUTES:-200} * 60 ))} ))
    pass_len=${BATCH_PASS_SECONDS:-$(( ${BATCH_PASS_MINUTES:-45} * 60 ))}
    [[ $pass_len =~ ^[0-9]+$ ]] || pass_len=2700; pass_len=$(( 10#$pass_len ))   # (decimal: 0800 is no octal)
    export BATCH_PUSH_GAP="${BATCH_PUSH_GAP:-150}" BATCH_PUSH_STAMP="$BC.last-push" BATCH_MOVED_DIR="$BC.moved"
    # the sweep (credit still owed, see --sweep) at the start and then every BATCH_SWEEP_MINUTES, in shard 0
    last_sweep=0
    maybe_sweep() {
      (( shard == 0 && $(date +%s) < end && $(date +%s) - last_sweep >= ${BATCH_SWEEP_MINUTES:-120} * 60 )) || return 0
      last_sweep=$(date +%s)
      # the site's index of main, full loads included (tools/site_batch.sh --main-sync), in the BACKGROUND: never waited
      # for, so a full load (up to SITE_MAIN_SYNC_FULL_SECONDS) or a stalled fetch never holds a claim; its own lock (one
      # at a time: a run still going leaves the next to it), its own git dir ($WS/.git/oma-main-sync: no lock of the
      # checkout's taken or left), its own budget, within the loop. Started BEFORE the credit sweeps below, which can take
      # an hour: the first load of a job (and the queue's purge after it) never waits for them
      if [[ -f $ROOT/tools/site_batch.sh ]]; then
        BC="$BC.site-main" SITE_DEADLINE=$end bash "$ROOT/tools/site_batch.sh" --main-sync < /dev/null &
      fi
      SWEEP_DEADLINE=$end bash "$0" --sweep || true
      [[ ! -f $ROOT/tools/site_batch.sh ]] || BC="$BC.site-sweep" bash "$ROOT/tools/site_batch.sh" --sweep || true   # the site's receipts (nothing unless live)
    }
    declare -A tried=()
    # Checked batches land together: one push for up to BATCH_GROUP_MAX of them, at the latest BATCH_GROUP_WAIT seconds
    # after the first was checked, and at the end of every pass.
    group=(); group_since=0
    land_group() {
      (( ${#group[@]} )) || return 0
      bash "$0" --land-group "${group[@]}" || true
      group=(); group_since=0
    }
    # the site's queue (submissions received by the site, tools/site_batch.sh): one claim per pass in every shard
    # (claims never overlap); a quick no when the site is not live. The first pass of a run claims once more right after
    # its map is built, before its batches (a pass can take BATCH_PASS_MINUTES and more): the site's queue does not wait
    # the whole first pass of every run.
    site_pass() {
      # (a claim where no file reached a check, every one decided or deferred by filing order first, exits 6: claimed
      # again at once, up to SITE_CLAIMS_PER_PASS claims, so submissions deferred at the head do not take every claim)
      # (SITE_CLAIMS_PER_PASS=0: this run takes no site claim at all, the site paused; before, the first claim of a pass
      # was taken whatever the value, which only capped the claims taken again at once)
      (( ${SITE_CLAIMS_PER_PASS:-6} > 0 )) || return 0
      local k=0
      while (( $(date +%s) < end )) && [[ -f $ROOT/tools/site_batch.sh ]]; do
        k=$(( k + 1 ))
        # (its deadline: the loop's end plus SITE_DEADLINE_AFTER_LOOP, 70 minutes, which batch-pr.yml's 280-minute step
        # leaves after its 200-minute loop, less 10 to report: site_batch.sh starts no check it cannot finish by then)
        # (its map of the open batches: a short budget, SITE_PASS_MAP_SECONDS / SITE_PASS_MAP_DIFF_SECONDS (60 / 60): this
        # pass's own map has just read the heads it could, kept in $WS; the ~2,400-3,900 left unread would otherwise be
        # fetched and read again for up to 240 + 600 s in every claim, up to SITE_CLAIMS_PER_PASS claims, while no batch
        # lands. A batch still unread holds the receipts it may hold, as before (tools/site_batch.sh: .missing). The
        # site's lanes, tools/site_lane.sh, keep the full budget)
        rm -rf "$BC.site"; BC="$BC.site" SITE_DEADLINE=$(( end + ${SITE_DEADLINE_AFTER_LOOP:-4200} )) \
          BATCH_MAP_SECONDS=${SITE_PASS_MAP_SECONDS:-60} BATCH_MAP_DIFF_SECONDS=${SITE_PASS_MAP_DIFF_SECONDS:-60} \
          bash "$ROOT/tools/site_batch.sh" 2> "$BC.site.log"; src=$?
        grep -qxE '[0-9]{2}:[0-9]{2}:[0-9]{2} claim c[0-9]+: [0-9]+ files, [1-9][0-9]* landed' "$BC.site.log" 2>/dev/null && did=1   # (its own line)
        cat "$BC.site.log" >&2
        # receipt numbers reused (the site's database restored, docs/site-submissions.md): every claim stops there until
        # it is put right, so say it where the owner sees it (an annotation on the run), not only in the log
        (( src != 5 )) || echo "::error title=Site queue halted::site_batch.sh: $(grep -m1 'receipt numbers are reused' "$BC.site.log" | cut -c1-300)"
        (( src != 9 )) || echo "::error title=Site queue not taken::site_batch.sh: $(grep -m1 'SITE_NO_LOCAL_LEAN=1' "$BC.site.log" | cut -c1-300)"
        (( src == 6 && k < ${SITE_CLAIMS_PER_PASS:-6} )) || break
      done
    }
    # Blockers first: the open batches the site's queued receipts wait behind (their filing-order deferral; the site's
    # queue, POST /api/queue {action: "blockers"}, OIDC as the site's claims; ranked by how many authors and receipts wait
    # on each) go first in every pass, at most BATCH_BLOCKERS_PER_PASS (4) of them, each under the same one batch per
    # author per pass, and each first only once per run unless the site could not be read for it (exit 4); after that,
    # and past the cap, each keeps its place in the order as before. 9 Dec: 502 open batches held 1,345 site receipts,
    # the ones holding the most opened 2 Dec and never checked (~900 older batches ahead of them). Unreadable view, or
    # BATCH_BLOCKERS_FIRST=0: the order as before. $1 the open batches (unchanged: the site's lane and the map read it),
    # $2 the order to take them in (the blockers, then every open batch as before); BLOCKERS: how many lines of $2 are
    # blockers.
    declare -A blk_done=(); BLOCKERS=0
    blockers_view() {  # $1 out: the site's answer (the token reaches jq in its environment, never in an argument)
      local tok
      [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} && -n ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]] || return 1
      tok=$(curl -sS -m 20 -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=lefttosolve.com" | jq -er '.value') || return 1
      OIDC=$tok jq -nc '{oidc: env.OIDC, action: "blockers"}' |
        curl -sS -m 30 --fail -X POST -H 'Content-Type: application/json' --data-binary @- "${OMA_SITE:-https://lefttosolve.com}/api/queue" -o "$1" 2>/dev/null
    }
    blockers_order() {
      local b="$BC.blockers" n
      BLOCKERS=0; : > "$b"
      # (BATCH_BLOCKERS_FILE: the view from a file, for tests, as BATCH_ORDER_FILE)
      if [[ ${BATCH_BLOCKERS_FIRST:-1} == 1 ]] && { if [[ -n ${BATCH_BLOCKERS_FILE:-} ]]; then cp -f "$BATCH_BLOCKERS_FILE" "$b.json"
         else blockers_view "$b.json"; fi; }; then
        jq -r '.blockers[]? | select((.pr | type) == "number" and (.files | type) == "number") | "\(.pr)\t\(.files)"' "$b.json" \
          > "$b" 2>/dev/null || : > "$b"
      fi
      # first only once per run: a blocker already taken in this run (left open: a fault, a push refused) goes back to the
      # order as before, so one that fails every time does not take every pass's first turn
      while IFS=$'\t' read -r n _; do [[ $n =~ ^[1-9][0-9]*$ && -z ${blk_done[$n]:-} ]] && printf '%s\n' "$n"; done < "$b" > "$b.new"
      mv -f "$b.new" "$b"
      awk -F'\t' 'FILENAME == ARGV[1] { if ($1 ~ /^[1-9][0-9]*$/ && !($1 in r)) r[$1] = FNR; next }
        { split($0, f, /[ \t]+/); if (f[1] in r) print r[f[1]] "\t" $0 }' "$b" "$1" | sort -t$'\t' -k1,1n | cut -f2- > "$2"
      BLOCKERS=$(wc -l < "$2")
      cat "$1" >> "$2"   # (then every open batch, as before: a blocker taken above is skipped there, tried just now)
      (( BLOCKERS )) && echo "$(date -u +%H:%M:%S) blockers first: $BLOCKERS open batches hold site receipts ($(wc -l < "$b") listed by the site; at most ${BATCH_BLOCKERS_PER_PASS:-4} a pass)" >&2
      return 0
    }
    first_pass=1
    shards=${BATCH_SHARDS:-1} shard=${BATCH_SHARD:-0}
    [[ $shards =~ ^[1-9][0-9]*$ && $shard =~ ^[0-9]+$ ]] && (( shard < shards )) || { echo "bad BATCH_SHARD/BATCH_SHARDS" >&2; exit 2; }
    # BATCH_SWEEP_ALONE=1 (with 2 shards or more): shard 0 only sweeps (and keeps the map and the site lanes going), and
    # the batches are shared by the other shards, number modulo (BATCH_SHARDS - 1). 10 Dec: shard 0's credit sweeps ran
    # 2.5-3.3 hours of each 200-minute loop (133, 93 and 108 batches credited again, the site often answering 503), so it
    # checked no [batch] at all in any of 3 runs and its sixth of the open batches was never checked.
    takes() { (( $1 % shards == shard )); }
    sweep_only=0
    if [[ ${BATCH_SWEEP_ALONE:-0} == 1 ]] && (( shards > 1 )); then
      takes() { (( shard > 0 && $1 % (shards - 1) == shard - 1 )); }
      (( shard > 0 )) || sweep_only=1
      (( shard > 0 )) || echo "$(date -u +%H:%M:%S) shard 0: credit sweeps only (BATCH_SWEEP_ALONE=1); the batches go to shards 1-$(( shards - 1 ))" >&2
    fi
    # SITE_CLAIM_SHARDS (batch-pr.yml: the variable SHARD_SITE_SHARDS, default "0"): the shards that take site claims,
    # a comma list, or "all" (as before). 12 Dec: shards 1-5 spent 31.8% of their loop time in site claims for ~4.7
    # proofs per shard-hour, while the 4 site lanes took the site's queue; shard 0 (sweeping alone, no batch of its own)
    # still claims, so the files only a runner with Lean may check (needsLocal) keep draining.
    # (spaces or commas between the numbers; "all" or "none" in any case; any other value: a warning, and every shard
    # claims, as before, so a typo never stops the site's claims on every shard)
    site_shards=${SITE_CLAIM_SHARDS:-all}; site_shards=${site_shards,,}; site_shards=$(tr -s ' ,\t' ',,,' <<< "$site_shards")
    site_shards=${site_shards#,}; site_shards=${site_shards%,}
    if [[ ! $site_shards =~ ^(all|none|[0-9]+(,[0-9]+)*)$ ]]; then
      echo "$(date -u +%H:%M:%S) SITE_CLAIM_SHARDS='${SITE_CLAIM_SHARDS:-}' is not a list of shards: every shard claims" >&2
      site_shards=all
    fi
    if [[ $site_shards != all && ,$site_shards, != *",$shard,"* ]]; then
      SITE_CLAIMS_PER_PASS=0
      echo "$(date -u +%H:%M:%S) shard $shard: no site claims (SITE_CLAIM_SHARDS=$site_shards); its time goes to the batches" >&2
    fi
    while (( $(date +%s) < end )); do
      maybe_sweep
      pass_start=$(date +%s)
      # (the list is handed to the site's lane of this pass with its start time, tools/site_batch.sh: GitHub's search
      # limits refuse 6 shards listing twice at once; and the list is the one every job shares, tools/batch_lib.sh
      # shared_open_batches: 8 jobs each listing ~8,000 batches were refused from 7 Dec)
      unset SITE_OPEN_QUEUE SITE_OPEN_QUEUE_AT
      if shared_open_batches "$BC.queue"; then export SITE_OPEN_QUEUE="$BC.queue" SITE_OPEN_QUEUE_AT=$OPEN_LIST_AT
      else echo "the open batches could not all be listed: none this pass" >&2; fi
      # every open batch's files (one git fetch), for the filing order between batches: an earlier batch from someone
      # else with the same file goes first. Unreadable: the batches of this pass wait (BATCH_OPEN_PATHS=unavailable).
      export BATCH_OPEN_PATHS="$BC.open-paths" BATCH_OPEN_PATHS_AT=0
      build_open_paths "$BC.queue" "$BC.open-paths" || { BATCH_OPEN_PATHS=unavailable; echo "the open batches could not be read this pass: the filing order between batches is not checked" >&2; }
      # (when it was built, from this pass's list $SITE_OPEN_QUEUE: this pass's site claims use it as it is when it is
      # whole, tools/site_batch.sh, instead of building it again)
      [[ $BATCH_OPEN_PATHS == unavailable ]] || BATCH_OPEN_PATHS_AT=$(date +%s)
      if (( sweep_only )); then cp -f "$BC.queue" "$BC.order"; BLOCKERS=0   # (it takes no batch: no blockers asked for)
      else blockers_order "$BC.queue" "$BC.order"; fi
      did=0; declare -A this_pass=(); li=0; blk_taken=0; ord_taken=0
      blk_cap=${BATCH_BLOCKERS_PER_PASS:-4}; [[ $blk_cap =~ ^[0-9]{1,4}$ ]] || blk_cap=4; blk_cap=$(( 10#$blk_cap ))
      blk_share=${BATCH_BLOCKERS_SHARE:-50}; [[ $blk_share =~ ^[0-9]{1,2}$|^100$ ]] || blk_share=50; blk_share=$(( 10#$blk_share ))
      # (the first pass's extra claim, before its batches; shard 0 sweeping alone takes no batch, so its pass's own
      # claim below is enough)
      if (( first_pass )); then first_pass=0; (( sweep_only )) || site_pass; pass_start=$(date +%s); fi   # (the batches still get their pass)
      if (( NOLOCAL )); then echo "$(date -u +%H:%M:%S) $nolocal_msg: no batch checked in this pass" >&2; fi
      (( NOLOCAL )) || while read -r n author _opened; do
        li=$(( li + 1 )); isblk=$(( li <= BLOCKERS ))
        [[ $n =~ ^[1-9][0-9]*$ ]] && takes "$n" || continue
        (( ! isblk || blk_taken < blk_cap )) || continue   # (past the cap: in its place below, as before)
        # (time kept for the order as before: a blocker goes first only in the first BATCH_BLOCKERS_SHARE percent (50)
        # of the pass, so slow blockers never take a whole pass; after that each keeps its place below)
        (( ! isblk || ($(date +%s) - pass_start) * 100 < pass_len * blk_share )) || continue
        (( $(date +%s) - ${tried[$n]:-0} >= ${BATCH_RETRY_MINUTES:-20} * 60 )) || continue
        # one batch per author per pass: many batches from one author cannot hold up everyone else's (blockers too)
        [[ -z ${author:-} || -z ${this_pass[${author,,}]:-} ]] || continue
        [[ -z ${author:-} ]] || this_pass[${author,,}]=1
        (( $(date +%s) < end )) || break
        # the pass is over (BATCH_PASS_MINUTES, once a batch was taken): the group lands, the queue is read again
        # (and not before one batch in the order as before was taken: blockers that ran past the whole pass do not end it)
        if (( did && ord_taken && $(date +%s) - pass_start >= pass_len )); then
          echo "$(date -u +%H:%M:%S) pass ended after $(( $(date +%s) - pass_start ))s: the open batches are read again" >&2; break
        fi
        maybe_sweep   # between batches too: a busy shard 0 still sweeps
        tried[$n]=$(date +%s); did=1; if (( isblk )); then blk_taken=$(( blk_taken + 1 )); else ord_taken=$(( ord_taken + 1 )); fi
        # (its deadline: the loop's end plus BATCH_DEADLINE_AFTER_LOOP, 70 minutes, as the site's claims: batch-pr.yml's
        # 280-minute step leaves 80 after the 200-minute loop. Dec 6: one batch of 16 slow proofs, each checked again
        # alone, ran into the step's limit; the job was killed unreported and the next run waited for it)
        rm -rf "$BC.$n"; rc=0
        after=${BATCH_DEADLINE_AFTER_LOOP:-4200}; [[ $after =~ ^[0-9]{1,6}$ ]] || after=4200
        BC="$BC.$n" BATCH_DEFER=1 BATCH_PR_DEADLINE=$(( end + 10#$after )) bash "$0" "$n" || rc=$?
        if (( rc == 11 )); then  # already held: another batch by this author can still go
          [[ -z ${author:-} ]] || unset 'this_pass[${author,,}]'
          if (( isblk )); then blk_taken=$(( blk_taken - 1 )); else ord_taken=$(( ord_taken - 1 )); fi
          did=$(( blk_taken + ord_taken > 0 ))
          continue
        fi
        (( rc == 4 )) || blk_done[$n]=1   # (first once per run, unless the site could not be read: exit 4)
        if (( rc == 10 )); then group+=("$n"); (( group_since )) || group_since=$(date +%s); fi   # checked: lands with the group
        if (( ${#group[@]} >= ${BATCH_GROUP_MAX:-8} )) || { (( ${#group[@]} )) && (( $(date +%s) - group_since >= ${BATCH_GROUP_WAIT:-300} )); }; then
          land_group
        fi
      done < "$BC.order"
      land_group
      site_pass
      (( did )) || sleep "${BATCH_IDLE_SLEEP:-120}"
    done
    land_group
    exit 0 ;;
  --land-group)  # batches the loop checked (their saved state in $BC.<n>) land in ONE push: each one's commit (the head
                 # as second parent, as alone) on top of the one before; then each is credited and reported as alone
    shift; (( $# )) || exit 0
    members=(); merged=0; attempts=0; gap_waits=0; yield_waits=0; land_yield_t0=0; nothing=0; plan_base=""; tip=""; plans=0; lost=0
    tried=()   # (each push tried: its tip; its members and records kept in $BC.tried.<k>: a push whose answer was lost is
               # found on main later, and what it pushed is what is credited, whatever was planned since)
    chainf="$BC.group.paths"
    : > "$BC.group.log"; rm -rf -- "$BC".tried.[0-9]*
    # Planned first, then the merger's turn (9 Dec, #165: groups planned only once a turn came, one process per member,
    # outlasted the merger's opening (BATCH_MERGER_OPEN, 45 s) and were refused or waited for the next one, 7-60 min
    # from checked to landed). The plan is kept while the group waits: main moved meanwhile, its chain is made again on
    # the new main in seconds (group_rebase) when main's change since the plan touches none of what the plan read (the
    # landed files and their prerequisites, and the review files); else it is planned again.
    while (( attempts < 20 )); do
      attempts=$(( attempts + 1 ))
      merger_t0=$(date +%s); git -C "$WS" fetch -q --no-tags origin "+refs/heads/main:refs/batch/main" || { sleep 5; continue; }
      live=$(git -C "$WS" rev-parse refs/batch/main)
      # a push GitHub took without answering: that attempt's chain is on main already
      late=0; group_took_late "$live" || late=$?
      (( late == 0 )) && { merged=1; break; }
      (( late == 2 )) && { members=(); lost=1; break; }   # on main, its records lost: left for a later pass (files on main then)
      if [[ -n $plan_base && $plan_base != "$live" ]]; then
        if group_rebase "$plan_base" "$live"; then plan_base=$live
        else echo "$(date -u +%H:%M:%S) main moved since the plan, touching what it read: planned again" >&2; plan_base=""; members=(); fi
      fi
      if [[ -z $plan_base ]]; then
        # (planned at most BATCH_GROUP_PLANS (5) times: main touching what each plan read, or members changing, every
        # time: left for a later pass, as a refused push)
        plans=$(( plans + 1 ))
        maxp=${BATCH_GROUP_PLANS:-5}; [[ $maxp =~ ^[0-9]{1,2}$ ]] && (( 10#$maxp > 0 )) || maxp=5
        if (( plans > 10#$maxp )); then echo "$(date -u +%H:%M:%S) the group planned $(( plans - 1 )) times: left for a later pass" >&2; break; fi
        tip=$live; members=(); : > "$chainf"
        for n in "$@"; do
          out=$(BATCH_LAND_ONE="$live $tip $chainf" BC="$BC.$n" bash "$0" "$n" 2>> "$BC.group.log") || { echo "#$n: not planned" >&2; continue; }
          if [[ $out =~ ^[0-9a-f]{40}$ ]]; then tip=$out; members+=("$n:$out"); else echo "#$n: nothing lands (${out:0:80})" >&2; fi
        done
        (( ${#members[@]} )) || { nothing=1; break; }   # nothing of the group lands (no chain: every reason is the member's own)
        plan_base=$live; (( plans > 1 )) || attempts=$(( attempts - 1 )); continue   # (planned: main again, then the merger's turn)
      fi
      w=$(merger_yield_for "$live")   # (the merger's turn: tools/batch_lib.sh; waits of their own, not counted as attempts)
      if (( w > 0 && ${yield_waits:-0} < 90 )) && land_yield_capped; then   # (capped per landing: tools/batch_lib.sh)
        land_yield_stamp
        (( ${yield_waits:-0} % 6 )) || echo "$(date -u +%H:%M:%S) the merger's turn: the group (planned) waits for its next" >&2
        yield_waits=$(( ${yield_waits:-0} + 1 )); attempts=$(( attempts - 1 )); sleep "$w"; continue
      fi
      w=$(gap_wait_for "$live")
      if (( w > 0 && gap_waits < 40 )); then
        echo "$(date -u +%H:%M:%S) push gap: the group lands in ${w}s" >&2; gap_waits=$(( gap_waits + 1 )); attempts=$(( attempts - 1 )); sleep "$w"; continue
      fi
      # (every member still open, on main, at its checked head, read again right before the push: else planned again)
      os=0; group_open_same || os=$?
      if (( os == 1 )); then echo "$(date -u +%H:%M:%S) a member was closed, moved or retargeted since the plan: planned again" >&2; plan_base=""; members=(); continue; fi
      if (( os )); then echo "$(date -u +%H:%M:%S) a member could not be read: the plan kept, read again" >&2; sleep $(( 5 + 5 * (attempts % 4) )); continue; fi
      auth=()
      [[ -n ${GH_TOKEN:-} ]] && auth=(-c "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)")
      merger_push_s=150
      if (( ${yield_waits:-0} < 90 )) && land_yield_capped && ! merger_push_ok "$live"; then   # (the merger's turn, again right before the push)
        land_yield_stamp; yield_waits=$(( ${yield_waits:-0} + 1 ))
        echo "$(date -u +%H:%M:%S) the merger's turn: its opening passed: not pushed, the plan kept" >&2
        attempts=$(( attempts - 1 )); continue
      fi
      group_tried "$tip" || { echo "$(date -u +%H:%M:%S) the push could not be noted: not pushed" >&2; sleep 5; continue; }
      if out=$(timeout -k 5 "$merger_push_s" git -C "$WS" "${auth[@]}" push -q origin "$tip:refs/heads/main" 2>&1) ||
         [[ $(timeout 15 git -C "$WS" ls-remote --refs origin refs/heads/main 2>/dev/null | cut -f1) == "$tip" ]]; then
        merged=1; break
      fi
      echo "$(date -u +%H:%M:%S) group push $attempts refused: $(printf '%s' "$out" | grep -E 'rejected|error|remote:' | head -2 | tr '\n' ' ' | cut -c1-200)" >&2
      if printf '%s' "$out" | grep -qiE 'fetch first|non-fast-forward|cannot lock ref|incorrect old value|failed to update ref'; then
        sleep $(( 1 + RANDOM % 3 ))   # another push landed first: again at once on the new main
      else
        sleep $(( 5 + 5 * (attempts % 4) ))   # GitHub failing: a little longer
      fi
    done
    # (a last look for a push whose answer was lost, after the last attempt)
    if (( ! merged && ! lost && ${#tried[@]} )) && git -C "$WS" fetch -q --no-tags origin "+refs/heads/main:refs/batch/main"; then
      late=0; group_took_late "$(git -C "$WS" rev-parse refs/batch/main)" || late=$?
      if (( late == 0 )); then merged=1; nothing=0; elif (( late == 2 )); then members=(); nothing=0; fi
    fi
    (( merged )) && [[ -n ${BATCH_PUSH_STAMP:-} ]] && date +%s > "$BATCH_PUSH_STAMP"
    echo "$(date -u +%H:%M:%S) group of ${#@}: ${#members[@]} landed in one push (merged=$merged)" >&2
    for n in "$@"; do
      d="$BC.$n"; c=""
      for m in "${members[@]}"; do [[ ${m%%:*} == "$n" ]] && c=${m#*:}; done
      if [[ -s $d/land.try.sh ]]; then cp "$d/land.try.sh" "$d/land.sh"; else : > "$d/land.sh"; fi
      if (( merged )) && [[ -n $c ]]; then echo "MERGED=$c" >> "$d/land.sh"
      elif grep -qx 'HEAD_MOVED=1' "$d/land.sh"; then :   # left open: its head moved, or it was closed
      elif (( nothing )) && grep -qx 'NOTHING_LEFT=1' "$d/land.sh"; then :   # nothing of it can land: reported, closed
      else echo "PUSH_FAILED=1" >> "$d/land.sh"; fi   # not landed (the push failed): left open, tried again later
      BC="$d" BATCH_RESUME=1 bash "$0" "$n" || true
    done
    exit 0 ;;
  --sweep)  # credit still owed: every batch of the last week (HOLD_HOURS + 7 days) without its "paid" marker
            # (a tag, refs/tags/batch-credit/paid/<PR>: the workflow's token may push tags, not other refs; no
            # workflow runs on them) written once all its credit went through. A batch marked
            # refs/tags/batch-credit/ok/<PR>/<due> (credited at merge but for held files) is visited once that time has come,
            # for the held files only.
    git -C "$WS" fetch -q --no-tags origin "+refs/heads/main:refs/batch/main" || { echo "cannot fetch main" >&2; exit 1; }
    markers=$(timeout 60 git -C "$WS" ls-remote origin 'refs/tags/batch-credit/*') || { echo "cannot read the credit markers" >&2; exit 1; }
    now=$(date +%s)
    git -C "$WS" log --first-parent --since="$(( HOLD_HOURS + 168 )) hours ago" --format='%ct %s' refs/batch/main |
      while read -r ct subject; do
        n=$(sed -nE 's/^\[batch\] [0-9]+ files from @[^ ]+ \(#([0-9]+)\)$/\1/p' <<< "$subject")
        [[ $n =~ ^[1-9][0-9]*$ ]] || continue
        grep -qE "[[:space:]]refs/tags/batch-credit/paid/$n\$" <<< "$markers" && continue
        # ok/<PR>/<due>: credited at merge but for held files, the earliest due then (the latest marker counts)
        due=$(sed -nE "s#.*[[:space:]]refs/tags/batch-credit/ok/$n/([0-9]+)\$#\1#p" <<< "$markers" | sort -n | tail -1)
        ok=0; [[ -n $due ]] && ok=1
        (( ok && due > now )) && continue   # nothing of it is due yet
        printf '%s %s\n' "$n" "$ok"
      done | sort -un -k1,1 |
      while read -r n ok; do
        (( $(date +%s) < ${SWEEP_DEADLINE:-9999999999} )) || break   # the loop's end
        BC="$BC.$n" CREDIT_ONLY=1 SWEEP=1 SWEEP_SKIP_NONHELD=$ok bash "$0" "$n" || true
      done
    exit 0 ;;
esac
PR="${1:?pull request number, --queue or --sweep}"
[[ $PR =~ ^[1-9][0-9]*$ ]] || { echo "bad pull request number" >&2; exit 2; }
CHECK="${CHECK:-$ROOT/tools/batch_check.sh}"
G=(git -C "$WS")
mkdir -p "$BC" || exit 1
log() { echo "$(date -u +%H:%M:%S) $*" >&2; }
die() { log "$1"; exit "${2:-1}"; }
SUB_RE="^(proofs|reductions|statements)/[A-Za-z0-9_.'-]+\.lean$"
# In the loop a batch is checked and its state saved (BATCH_DEFER: exit 10), planned onto its group's chain
# (BATCH_LAND_ONE="<main> <parent> <paths file>": prints its commit), then credited and reported (BATCH_RESUME).
DEFER=${BATCH_DEFER:-0}; LAND_ONE=${BATCH_LAND_ONE:-}; RESUME=${BATCH_RESUME:-0}
SAVED=0; [[ -z $LAND_ONE && $RESUME == 0 ]] || SAVED=1
# (no batch is checked without Lean here: refused before anything is read, reported or commented)
(( ! NOLOCAL || SAVED || CREDIT_ONLY == 1 )) || die "#$PR: $nolocal_msg: nothing checked" 9

# --- who and what ----------------------------------------------------------------------------------------------------
source "$ROOT/tools/gh_get.sh" || die "cannot load gh_get.sh"
if (( SAVED )); then
  source "$BC/state.sh" || die "no saved checks for #$PR"
else
gh_get "repos/$REPO/pulls/$PR" "$BC/pr.json" '
  type == "object" and (.state | type == "string") and (.title | type == "string") and
  (.user.login | type == "string") and (.base.ref | type == "string") and
  (.head.sha | type == "string" and test("^[0-9a-f]{40}$"))' || die "cannot read pull request #$PR"
STATE=$(jq -r .state "$BC/pr.json"); BASE=$(jq -r .base.ref "$BC/pr.json"); HEAD_SHA=$(jq -r .head.sha "$BC/pr.json")
AUTHOR=$(jq -r .user.login "$BC/pr.json"); TITLE=$(jq -r .title "$BC/pr.json")
[[ $BASE == main && ( $STATE == open || $CREDIT_ONLY == 1 ) ]] || die "#$PR is not an open pull request into main" 3
[[ $TITLE =~ ^[[:space:]]*\[[Bb][Aa][Tt][Cc][Hh]\] ]] || die "#$PR is not titled [batch] ..." 3

# --- the files -------------------------------------------------------------------------------------------------------
# Include the optional state branch in the existing fetch. A wildcard permits
# first use (no branch yet). Never mistake a previous pass's ref for a fresh read.
retry_refs=()
if [[ ${BATCH_RETRY_HOLD:-0} == 1 ]] && (( ! DRY_RUN && ! CREDIT_ONLY )); then
  "${G[@]}" update-ref -d refs/batch/retry-state || die "cannot refresh retry state" 11
  retry_refs=("+refs/heads/batch-retry-state*:refs/batch/retry-state*")
fi
"${G[@]}" fetch -q --no-tags origin "+refs/heads/main:refs/batch/main" "+refs/pull/$PR/head:refs/batch/head" "${retry_refs[@]}" ||
  die "cannot fetch main and the pull request's head"
[[ $("${G[@]}" rev-parse refs/batch/head) == "$HEAD_SHA" ]] || die "the pull request's head moved while it was read" 3
START=$("${G[@]}" rev-parse refs/batch/main)
MB=$("${G[@]}" merge-base "$START" "$HEAD_SHA") || die "the pull request shares no history with main"
declare -a PATHS=() STATUS=() KIND=() VERDICT=() REASON=() BLOB=()
while IFS= read -r -d '' st && IFS= read -r -d '' path; do
  PATHS+=("$path"); STATUS+=("$st"); BLOB+=(""); KIND+=(""); VERDICT+=(""); REASON+=("")
done < <("${G[@]}" diff --name-status --no-renames -z "$MB" "$HEAD_SHA")
N=${#PATHS[@]}
(( N > 0 || CREDIT_ONLY )) || die "#$PR changes no file" 3   # a credit-only run reads the batch commit on main instead
if (( N > BATCH_MAX )); then
  TOO_MANY=1
else
  TOO_MANY=0
  for (( i = 0; i < N; i++ )); do
    p=${PATHS[$i]} s=${STATUS[$i]}
    if [[ $p =~ $SUB_RE ]] && { [[ $s == A ]] || [[ $s == M && $p == proofs/* ]]; }; then
      KIND[$i]=${p%%/*}
      BLOB[$i]=$("${G[@]}" rev-parse "$HEAD_SHA:$p") || { VERDICT[$i]=rejected; REASON[$i]="could not read the file"; }
    else
      VERDICT[$i]=rejected
      REASON[$i]="not a submission: only new files under proofs/, reductions/ or statements/ (letters, digits, _ . - only), or a shorter version of a proof on main"
    fi
  done
fi

# Single-file batches only: there is no sibling to land or credit independently.
guarded=0; retry_mode=initial
retry() {
  python3 -I "$ROOT/tools/batch_retry.py" "$BC" "$PR" "$HEAD_SHA" "${PATHS[0]}" "${BLOB[0]}" "$@"
  local rc=$?
  # Only an unstarted hold gives the turn back. A newly held result used it.
  if (( rc == 11 )) && [[ $1 != begin ]]; then exit 0; fi
  (( rc == 0 || rc == 11 )) || log "::error::#$PR: retry state unavailable or superseded"
  return "$rc"
}
if (( ${#retry_refs[@]} && N == 1 && ! TOO_MANY )) && [[ -z ${VERDICT[0]} ]]; then
  guarded=1
  retry_mode=$(retry begin "$CHECK" "$START" "${CHECK_MEM:-}:$(alone_mem):${BATCH_FC:-}") || {
    rc=$?
    [[ $rc == 11 && ${BATCH_RECHECK:-} == "$PR" ]] && exit 0
    exit 11
  }
fi

# --- filing order (as the merger: the oldest open pull request for a problem goes first) ------------------------------
# A file of this batch whose problem an EARLIER open pull request from another author is waiting with (not rejected)
# is not merged from this batch: single pull requests from the site's list of open pull requests (the merger publishes
# it every 15 minutes; /api/pending?view=earliest), other batches from the loop's map (BATCH_OPEN_PATHS). If either
# cannot be read, nothing is checked now: the batch is tried again later. (Otherwise a copy of someone's open pull
# request sent in a batch would land first and take its credit.)
if (( ! TOO_MANY && ! CREDIT_ONLY )); then
  # the open batches: the loop's map, or built here (a maintainer's run of one batch)
  if [[ -z ${BATCH_OPEN_PATHS:-} ]]; then
    if list_open_batches "$BC/open-queue" && build_open_paths "$BC/open-queue" "$BC/open-paths"; then BATCH_OPEN_PATHS="$BC/open-paths"
    else BATCH_OPEN_PATHS=unavailable; fi
  fi
  # the batches' map is time-boxed: without it (or for the batches it does not cover) the order between batches is not
  # checked this time (logged); the order with single pull requests below always is
  if [[ $BATCH_OPEN_PATHS == unavailable || ! -r $BATCH_OPEN_PATHS ]]; then
    log "#$PR: the open batches could not be read: filing order between batches not checked"; BATCH_OPEN_PATHS=""
  fi
  # the single pull requests: the site's list, taken after this batch was opened (a pull request opened before the batch
  # is then on it); older, and the batch waits for the next one (the merger publishes it every 15 minutes)
  : > "$BC/earliest.tsv"
  # The list is published when the merger's listing ends, which takes minutes: it must be ORDER_MARGIN (30 min) newer
  # than the batch, so that its listing began after the batch was opened.
  t=$(jq -r '.created_at // empty' "$BC/pr.json"); [[ -n $t ]] && opened=$(date -u -d "$t" +%s 2>/dev/null) || die "cannot read when #$PR was opened" 4
  by_q=$(jq -rn --arg a "$AUTHOR" '$a | @uri')
  ask_site() {  # $1: paths, comma-joined and encoded
    local json as_of t
    if [[ -n ${BATCH_ORDER_FILE:-} ]]; then json=$(cat "$BATCH_ORDER_FILE") || die "cannot read BATCH_ORDER_FILE" 4
    else
      json=$(curl -sS -m 30 --fail "${OMA_SITE:-https://lefttosolve.com}/api/pending?view=earliest&paths=$1&by=$by_q") ||
        die "cannot read the site's list of open pull requests (filing order): tried again later" 4
    fi
    t=$(jq -r '.asOf // empty' <<< "$json"); [[ -n $t ]] && as_of=$(date -u -d "$t" +%s 2>/dev/null) ||
      die "the site's list of open pull requests has no time (filing order): tried again later" 4
    # listedFrom (when the merger says when its listing began): every pull request opened before then is listed
    t=$(jq -r '.listedFrom // empty' <<< "$json")
    if [[ -n $t ]] && from=$(date -u -d "$t" +%s 2>/dev/null) && (( from <= as_of )); then   # (never later than the list)
      (( from > opened )) || die "the site's list of open pull requests began before #$PR was opened: tried again later" 4   # (seconds: strictly after)
    else
      (( as_of >= opened + ${ORDER_MARGIN:-1800} )) || die "the site's list of open pull requests is not yet newer than #$PR: tried again later" 4
    fi
    jq -r '.earliest | to_entries[] | [.key, (.value.pr | tostring), .value.by] | @tsv' <<< "$json" >> "$BC/earliest.tsv" ||
      die "the site's list of open pull requests is unreadable (filing order): tried again later" 4
    # submissions received by the site and still in its queue (phase 2): an earlier receipt from another author goes
    # first. A site without the queue (404) has none.
    if [[ -n ${BATCH_RECEIPTS_FILE:-} ]]; then cp "$BATCH_RECEIPTS_FILE" "$BC/receipts.json" || die "cannot read BATCH_RECEIPTS_FILE" 4
    else
      code=$(curl -sS -m 30 -o "$BC/receipts.json" -w '%{http_code}' "${OMA_SITE:-https://lefttosolve.com}/api/queue?view=earliest&paths=$1&by=$by_q" 2>/dev/null) || code=000
      [[ $code == 404 ]] && echo '{"earliest": {}}' > "$BC/receipts.json"
      [[ $code == 200 || $code == 404 ]] || die "cannot read the site's queue (filing order): tried again later" 4
    fi
    # (a site that is not live has no queue that lands anything: its receipts hold nothing back, whatever it lists)
    jq -r 'if .live == false then empty else ((.earliest // {}) | to_entries[] | [.key, (.value.seq | tostring), .value.handle, .value.receivedAt] | @tsv) end' "$BC/receipts.json" >> "$BC/receipts.tsv" ||
      die "the site's queue is unreadable (filing order): tried again later" 4
  }
  : > "$BC/receipts.tsv"
  q=""; nq=0
  for (( i = 0; i < N; i++ )); do   # queries of at most ~6,000 characters (Cloudflare refuses URLs over 16 KB)
    [[ -n ${KIND[$i]} && -z ${VERDICT[$i]} ]] || continue
    enc=$(jq -rn --arg p "${PATHS[$i]}" '$p | @uri')
    if (( nq > 0 && ( ${#q} + ${#enc} > 6000 || nq >= 200 ) )); then ask_site "$q"; q=""; nq=0; fi
    q="${q:+$q,}$enc"; nq=$(( nq + 1 ))
  done
  (( nq == 0 )) || ask_site "$q"
  me=${AUTHOR,,}
  for (( i = 0; i < N; i++ )); do
    [[ -n ${KIND[$i]} && -z ${VERDICT[$i]} ]] || continue
    p=${PATHS[$i]}; e_pr=""; b_pr=""
    read -r e_pr e_by < <(awk -F'\t' -v p="$p" '$1 == p { print $2, $3; exit }' "$BC/earliest.tsv") || true
    if [[ $e_pr =~ ^[0-9]+$ ]] && (( e_pr < PR )); then
      VERDICT[$i]=rejected; REASON[$i]="an earlier open pull request from another author (#$e_pr) is waiting with this problem: it goes first. Send this file again if that one is not merged"
      continue
    fi
    read -r r_seq r_at < <(awk -F'\t' -v p="$p" -v me="$me" '$1 == p && tolower($3) != me { print $2, $4; exit }' "$BC/receipts.tsv") || true
    if [[ ${r_seq:-} =~ ^[0-9]+$ ]] && r_t=$(date -u -d "$r_at" +%s 2>/dev/null) && (( r_t < opened )); then
      VERDICT[$i]=rejected; REASON[$i]="an earlier submission received by the site (receipt $r_seq) has this file: it goes first. Send this file again if that one is not merged"
      unset r_seq r_at; continue
    fi
    unset r_seq r_at
    b_pr=""
    [[ -z $BATCH_OPEN_PATHS ]] || b_pr=$(awk -F'\t' -v p="$p" -v pr="$PR" -v me="$me" '$1 == p && $2 + 0 < pr + 0 && tolower($3) != me { print $2; exit }' "$BATCH_OPEN_PATHS") ||
      die "cannot read the open batches (filing order): tried again later" 4
    if [[ $b_pr =~ ^[0-9]+$ ]]; then
      VERDICT[$i]=rejected; REASON[$i]="an earlier open batch from another author (#$b_pr) has this file: it goes first. Send this file again if that one does not merge it"
    fi
  done
fi
fi   # (not SAVED)

# --- checks, one phase per kind --------------------------------------------------------------------------------------
# A commit of $1 plus the files whose indexes follow (their blobs at the paths they have in the pull request).
with_files() {
  local base=$1; shift
  local idx tree
  idx=$(mktemp "$BC/index.XXXXXX") || return 1
  GIT_INDEX_FILE=$idx "${G[@]}" read-tree "$base" || { rm -f "$idx"; return 1; }
  for i in "$@"; do
    GIT_INDEX_FILE=$idx "${G[@]}" update-index --add --cacheinfo "100644,${BLOB[$i]},${PATHS[$i]}" || { rm -f "$idx"; return 1; }
  done
  tree=$(GIT_INDEX_FILE=$idx "${G[@]}" write-tree) || { rm -f "$idx"; return 1; }
  rm -f "$idx"
  printf '%s\n' "$tree"
}
check_one() {  # $1 index, $2 phase tip, $3 "alone" (the runner runs it alone: CHECK_MEM_ALONE); writes $BC/v.<index>.json
  local i=$1 tip=$2 tree commit out mem=${CHECK_MEM:-}
  (( ! NOLOCAL )) || die "#$PR: $nolocal_msg: stopped before a check" 9   # (never reached: refused above)
  [[ ${3:-} == alone ]] && mem=$(alone_mem)
  rm -f "$BC/check.$i.log"   # (log_times: this check's line or none)
  local -a observer=()
  if [[ ${guarded:-0} == 1 ]] && (( ! DRY_RUN && ! CREDIT_ONLY )); then
    rm -f "$BC/evidence.$i.json" "$BC/v.$i.json" || return 1
    observer=(python3 -I "$ROOT/tools/batch_evidence.py" "$BC/evidence.$i.json"
              "$HEAD_SHA" "${PATHS[$i]}" "${BLOB[$i]}" "$tip" "${3:-initial}")
  fi
  tree=$(with_files "$tip" "$i") &&
    commit=$("${G[@]}" -c user.name=batch -c user.email=batch@localhost commit-tree "$tree" -p "$tip" \
      -m "batch #$PR: ${PATHS[$i]}") || {
        if [[ ${guarded:-0} == 1 && ${3:-} == alone ]]; then echo '{"verdict":"defer","reason":"could not build the check commit"}'
        else echo '{"verdict":"fault","reason":"could not build the check commit"}'; fi > "$BC/v.$i.json"
        return
      }
  out=$(BC="$BC" WS="$WS" CHECK_MEM="$mem" "${observer[@]}" bash "$CHECK" commit "$BC/w.$i" "$PR" "$commit" 2> "$BC/check.$i.log" | tail -n 1)
  [[ -n $out ]] || out='{"verdict":"fault","reason":"the checker printed no verdict"}'
  printf '%s\n' "$out" > "$BC/v.$i.json"
  if (( ${#observer[@]} )); then
    if [[ -s $BC/evidence.$i.json ]]; then log "check evidence: $(<"$BC/evidence.$i.json")"
    else log "#$PR: missing attempt evidence for $commit; resource disposition unknown"; fi
  fi
  rm -rf "$BC/w.$i"
}
# What a file's check cost, next to its verdict (as tools/site_batch.sh): the checker's `check times:` line, when the
# file was compiled; a file checked again alone has two, the first check's and the second's.
log_times() {  # $1 index
  local t; t=$(grep -a '^check times: ' "$BC/check.$1.log" 2>/dev/null | tail -n 1)
  [[ -z $t ]] || log "${PATHS[$1]} times: ${t#check times: }"
  # (no verdict: the end of its sandbox's log, tools/batch_check.sh check_tail)
  t=$(grep -a '^check tail: ' "$BC/check.$1.log" 2>/dev/null | tail -n 1)
  [[ -z $t ]] || log "${PATHS[$1]} tail: ${t#check tail: }"
}
# BATCH_PR_DEADLINE (epoch seconds; the loop passes its end plus BATCH_DEADLINE_AFTER_LOOP): no check is started that
# could not end before it (BATCH_CHECK_MAX, 3600 s: tools/batch_check.sh's 3400 s limit and the rest), so the job
# reports before the step's limit and the next run does not wait for it. A file not checked for that reason is a fault
# ("not checked: ..."): the accepted files land as with any fault, and the others may be sent again. With nothing
# accepted: a batch whose checks began less than BATCH_FULL_WINDOW (7200 s) before the deadline is left open, with no
# comment, and checked again in a later run, which may give it more time; one that had that long, started checks and
# still has none accepted is reported and closed (its checks need more than a run allows: sent again in smaller
# batches, the slow files on their own), so it does not take a shard's run again and again; never when its head moved
# or could not be read, or a file was deferred. Unset or 0: no deadline (a batch started by hand).
deadline=${BATCH_PR_DEADLINE:-0}; [[ $deadline =~ ^[0-9]{1,12}$ ]] || deadline=0
check_max=${BATCH_CHECK_MAX:-3600}; [[ $check_max =~ ^[0-9]{1,6}$ ]] || check_max=3600
full_window=${BATCH_FULL_WINDOW:-7200}; [[ $full_window =~ ^[0-9]{1,6}$ ]] || full_window=7200
deadline=$(( 10#$deadline )); check_max=$(( 10#$check_max )); full_window=$(( 10#$full_window ))   # (08 is 8, not octal)
time_left() { (( deadline == 0 || $(date +%s) + $1 <= deadline )); }   # $1 seconds still to be had before it
# BATCH_ALONE_SECONDS (1800): what the checks again alone of one batch may take, all phases together. Each is one Lean
# check at a time on the runner (up to tools/batch_check.sh's limit), so a batch of many slow files held its job for
# hours (Dec 6: 16 proofs, 12-34 minutes each). Once used, a file that faulted or ran out of time keeps that first
# verdict (not merged: it may be sent again, alone or in a smaller batch).
alone_budget=${BATCH_ALONE_SECONDS:-1800}; [[ $alone_budget =~ ^[0-9]{1,6}$ ]] || alone_budget=1800
alone_budget=$(( 10#$alone_budget ))
alone_used=0; LATE=0; TOO_SLOW=0; started_any=0; declare -A NOT_STARTED=(); check_t0=$(date +%s)
TIP=$START
if (( ! TOO_MANY && ! CREDIT_ONLY && ! SAVED )); then
  for kind in statements reductions proofs; do
    todo=()
    for (( i = 0; i < N; i++ )); do [[ ${KIND[$i]} == "$kind" && -z ${VERDICT[$i]} ]] && todo+=("$i"); done
    (( ${#todo[@]} )) || continue
    # The checker reads main from $WS (its HEAD and its tools, data, reductions, statements): main plus this batch so far.
    "${G[@]}" checkout -q -f --detach "$TIP" || die "cannot check out $TIP in $WS"
    log "$kind: ${#todo[@]} files on $TIP"
    running=0
    for i in "${todo[@]}"; do
      if (( LATE )) || ! time_left "$check_max"; then   # it could not end before the deadline: not started
        LATE=1; NOT_STARTED[$i]=1
        echo '{"verdict":"fault","reason":"not checked: the run reached its time limit first; send it again"}' > "$BC/v.$i.json"
        continue
      fi
      [[ ${retry_mode:-} != due ]] || continue
      started_any=1; check_one "$i" "$TIP" &
      running=$(( running + 1 ))
      if (( running >= LANES )); then wait -n; running=$(( running - 1 )); fi
    done
    wait
    # A fault, a timeout or a memory failure may come from the checks sharing the runner: once more, alone, within the
    # batch's BATCH_ALONE_SECONDS.
    for i in "${todo[@]}"; do
      [[ -z ${NOT_STARTED[$i]:-} ]] || continue
      jq -e '.verdict == "fault" or ((.reason // "") | test("timed? ?out|time limit|memory|resources|killed"; "i"))' \
        "$BC/v.$i.json" >/dev/null 2>&1 || continue
      why=""
      if (( alone_used >= alone_budget )); then why="this batch used its ${alone_budget}s for checks alone"
      elif (( LATE )) || ! time_left "$check_max"; then why="the run reached its time limit first"; LATE=1; fi
      if [[ -n $why ]]; then   # its first verdict stands (not merged: it may be sent again)
        log "${PATHS[$i]}: not checked again alone ($why)"
        if (( guarded )); then retry defer || exit 1; fi
        # (the note first: the report keeps 300 characters of a reason)
        jq -c --arg w "$why" '.reason = ("not checked again alone (" + $w + "; send it again, on its own or in a smaller batch)"
            + (if (.reason // "") == "" then "" else ": " + (.reason | tostring) end))' \
          "$BC/v.$i.json" > "$BC/v.$i.json.n" 2>/dev/null && mv "$BC/v.$i.json.n" "$BC/v.$i.json" || rm -f "$BC/v.$i.json.n"
        continue
      fi
      if (( guarded )); then retry reserve || exit 1; fi
      log_times "$i"; log "${PATHS[$i]}: again, alone"; t0=$(date +%s); check_one "$i" "$TIP" alone
      dt=$(( $(date +%s) - t0 )); (( dt > 0 )) && alone_used=$(( alone_used + dt ))   # (a clock stepping back adds nothing)
    done
    if (( guarded )) && [[ -z ${NOT_STARTED[0]:-} ]]; then retry finish || exit 1; fi
    accepted=()
    for i in "${todo[@]}"; do
      VERDICT[$i]=$(jq -r '.verdict // "fault"' "$BC/v.$i.json" 2>/dev/null || echo fault)
      REASON[$i]=$(jq -r '.reason // ""' "$BC/v.$i.json" 2>/dev/null | tr '\n' ' ' | cut -c1-300)
      [[ ${VERDICT[$i]} == accepted ]] && accepted+=("$i")
      log "${PATHS[$i]}: ${VERDICT[$i]} ${REASON[$i]}"; log_times "$i"
    done
    if (( ${#accepted[@]} )); then
      tree=$(with_files "$TIP" "${accepted[@]}") &&
        TIP=$("${G[@]}" -c user.name=batch -c user.email=batch@localhost commit-tree "$tree" -p "$TIP" -m "batch #$PR: $kind") ||
        die "cannot build the $kind phase"
    fi
  done
fi



accepted_any=0; for (( i = 0; i < N; i++ )); do [[ ${VERDICT[$i]:-} == accepted ]] && accepted_any=1; done
if (( LATE && ! accepted_any )); then
  deferred=0; for (( i = 0; i < N; i++ )); do [[ ${VERDICT[$i]:-} == defer ]] && deferred=1; done
  if (( ! started_any || deferred || deadline - check_t0 < full_window )); then   # (all of it checked again then)
    log "#$PR: the run reached its time limit before any file was accepted: left open, checked again in a later run (no comment)"
    exit 1
  fi
  TOO_SLOW=1   # it had a run's time: reported and closed below, if its head is still the one checked
fi

# --- land the accepted files -----------------------------------------------------------------------------------------
index_of() { local q=$1 j; for (( j = 0; j < N; j++ )); do [[ ${PATHS[$j]} == "$q" ]] && { echo "$j"; return 0; }; done; return 1; }
MERGED=""; PUSH_FAILED=0; HEAD_MOVED=0; NOTHING_LEFT=0; declare -a LANDED=() NEWPRE=()
# The pull request must still be open at the head that was checked (a contributor may update it meanwhile): read once
# before landing (and again after ten attempts), not on every attempt; main moves every minute or two here, and each
# attempt is kept short so it lands between other pushes.
head_still_checked() {
  local t
  for t in 1 2 3; do
    if gh_get "repos/$REPO/pulls/$PR" "$BC/pr.now.json" 'type == "object" and (.head.sha | type == "string")'; then
      jq -e --arg h "$HEAD_SHA" '.state == "open" and .head.sha == $h and .base.ref == "main"' "$BC/pr.now.json" >/dev/null && return 0
      HEAD_MOVED=1; return 1
    fi
    sleep 10
  done
  return 2   # unreadable: not landed without seeing the head
}
if (( TOO_SLOW )); then   # closed below: only at the head that was checked
  head_still_checked; hs=$?
  if (( hs )); then
    log "#$PR: no file accepted before the run's limit, and $( (( hs == 1 )) && echo "it changed while it was checked" || echo "its head could not be read"): left open, checked again in a later run (no comment)"
    exit 1
  fi
  log "#$PR: no file accepted in $(( $(date +%s) - check_t0 ))s of checks before the run's limit: reported and closed"
fi
# Which accepted files land on main as fetched ($1), in phase order: a file lands only if its statement or reduction is
# on main unchanged since the checks, or lands with it in this batch (so leaving out a reduction leaves out the proofs
# of its steps too); with $2, a file listing what earlier batches of the same push land, those paths are left out.
declare -A LAND=(); FLAGS_UNKNOWN=0
plan_landing() {
  local live=$1 chain=${2:-/dev/null} changed kind i p pre j
  changed=$("${G[@]}" diff --name-only "$START" "$live")
  LANDED=(); NEWPRE=(); LAND=()
  for kind in statements reductions proofs; do
    for (( i = 0; i < N; i++ )); do
      [[ ${KIND[$i]} == "$kind" && ${VERDICT[$i]} == accepted ]] || continue
      p=${PATHS[$i]}
      if grep -qxF -- "$p" <<< "$changed"; then
        VERDICT[$i]=rejected; REASON[$i]="landed on main from another pull request while this batch was checked"; continue
      fi
      if grep -qxF -- "$p" "$chain" 2>/dev/null; then
        VERDICT[$i]=rejected; REASON[$i]="another batch landing in the same push has this file"; continue
      fi
      # As the merger: a new proof of a statement flagged in review is not merged while the flag stands. Flags that
      # cannot be read: nothing of this batch lands now (FLAGS_UNKNOWN), it is tried again.
      if [[ $p == proofs/* && ${STATUS[$i]} == A ]]; then
        flagged_on "$live" "$(basename "$p" .lean)"; fr=$?
        if (( fr == 2 )); then FLAGS_UNKNOWN=1; LANDED=(); return 0; fi
        if (( fr == 0 )); then
          VERDICT[$i]=rejected; REASON[$i]="its statement is flagged in review (content/open_review.json or community_review.json): send it again once the flag is resolved"; continue
        fi
      fi
      if pre=$(prerequisite_of "$p"); then
        if [[ -n ${LAND[$pre]:-} ]]; then NEWPRE[$i]=1
        elif j=$(index_of "$pre"); then
          VERDICT[$i]=rejected; REASON[$i]="its prerequisite $pre in this batch was not merged"; continue
        # (from the trees: in the blob-less clone `cat-file -e` fetches the blob, and a failed fetch is not "no such file")
        elif "${G[@]}" rev-parse -q --verify "$START:$pre" > /dev/null 2>&1; then
          if grep -qxF -- "$pre" <<< "$changed" || ! "${G[@]}" rev-parse -q --verify "$live:$pre" > /dev/null 2>&1; then
            VERDICT[$i]=rejected; REASON[$i]="$pre changed on main while this batch was checked: send this file again"; continue
          fi
        fi   # no such file: a statement of the imported catalogue (FormalConjectures), which the lint checked
      fi
      LANDED+=("$i"); LAND[$p]=1
    done
  done
}
batch_commit() {  # $1 parent: the commit of the landed files on it, the pull request's head as second parent
  local tree msg
  tree=$(with_files "$1" "${LANDED[@]}") || return 1
  msg=$(printf '[batch] %d files from @%s (#%s)\n\n' "${#LANDED[@]}" "$AUTHOR" "$PR"; for i in "${LANDED[@]}"; do printf '%s\n' "${PATHS[$i]}"; done)
  "${G[@]}" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit-tree "$tree" -p "$1" -p "$HEAD_SHA" -m "$msg"
}
if (( DEFER && accepted_any && ! DRY_RUN && ! CREDIT_ONLY && ! SAVED )); then
  declare -p PATHS STATUS KIND VERDICT REASON BLOB N TOO_MANY START HEAD_SHA AUTHOR TITLE MB guarded > "$BC/state.sh" || die "cannot save the checks"
  log "#$PR checked: it lands with the loop's next group"
  exit 10
fi
if [[ -n $LAND_ONE ]]; then   # one member of a group: its commit on the chain so far, for --land-group
  read -r L_LIVE L_PARENT L_CHAIN <<< "$LAND_ONE"
  rm -f "$BC/land.try.sh"
  C=""
  head_still_checked; hs=$?   # still open, at the head that was checked
  if (( hs == 2 )); then log "#$PR: could not be read"; echo none; exit 0; fi   # not landed this time: left open
  if (( hs == 1 )); then log "#$PR: closed, or its head moved since the checks"
  else
    plan_landing "$L_LIVE" "$L_CHAIN"
    if (( FLAGS_UNKNOWN )); then log "#$PR: the review flags could not be read: not landed this time"; echo none; exit 0; fi
    if (( ${#LANDED[@]} )); then
      C=$(batch_commit "$L_PARENT") || die "cannot commit the batch"
      for i in "${LANDED[@]}"; do printf '%s\n' "${PATHS[$i]}" >> "$L_CHAIN"; done
    else NOTHING_LEFT=1; fi
  fi
  { declare -p VERDICT REASON LANDED NEWPRE; printf 'NOTHING_LEFT=%s\nHEAD_MOVED=%s\n' "$NOTHING_LEFT" "$HEAD_MOVED"; } > "$BC/land.try.sh"
  echo "${C:-none}"
  exit 0
fi
if (( RESUME )); then source "$BC/land.sh" || die "no landing record for #$PR"; fi
if (( accepted_any && ! DRY_RUN && ! CREDIT_ONLY && ! SAVED )); then
  head_still_checked; hs=$?
  land_yield_t0=0   # (this landing's own cap on the merger's turn: tools/batch_lib.sh land_yield_capped)
  for (( try = 1; try <= 20 && hs == 0; try++ )); do
    if (( try == 11 )); then head_still_checked || break; fi
    # The head again before every attempt, through git (fast here, unlike the API): a pull request updated meanwhile
    # is neither landed nor closed on the old verdicts.
    cur=$(timeout 20 "${G[@]}" ls-remote origin "refs/pull/$PR/head" 2>/dev/null | cut -f1)
    if [[ -z $cur ]]; then sleep 5; continue; fi
    if [[ $cur != "$HEAD_SHA" ]]; then HEAD_MOVED=1; break; fi
    merger_t0=$(date +%s); "${G[@]}" fetch -q --no-tags origin "+refs/heads/main:refs/batch/main" || { sleep 5; continue; }
    LIVE=$("${G[@]}" rev-parse refs/batch/main)
    # --loop: landings at least BATCH_PUSH_GAP apart, across jobs too (main's last batch commit), checked again before
    # every attempt (a waiting attempt is not counted)
    # the merger's turn (tools/batch_lib.sh merger_yield_for): waits of their own, in slices, not counted as tries
    gap_wait=$(merger_yield_for "$LIVE")
    if (( gap_wait > 0 && ${yield_waits:-0} < 90 )) && land_yield_capped; then   # (capped per landing: tools/batch_lib.sh)
      land_yield_stamp
      (( ${yield_waits:-0} % 6 )) || log "the merger's turn: waiting for its next group"
      yield_waits=$(( ${yield_waits:-0} + 1 )); try=$(( try - 1 )); sleep "$gap_wait"; continue
    fi
    gap_wait=$(gap_wait_for "$LIVE")
    if (( gap_wait > 0 && ${gap_waits:-0} < 40 )); then
      log "push gap: landing in ${gap_wait}s"; gap_waits=$(( ${gap_waits:-0} + 1 )); try=$(( try - 1 ))
      sleep "$gap_wait"; continue
    fi
    plan_landing "$LIVE"
    if (( FLAGS_UNKNOWN )); then
      FLAGS_UNKNOWN=0; log "the review flags could not be read: again"; sleep $(( 5 + 5 * (try % 4) )); continue
    fi
    (( ${#LANDED[@]} )) || { NOTHING_LEFT=1; break; }
    C=$(batch_commit "$LIVE") || die "cannot commit the batch"
    auth=()
    [[ -n ${GH_TOKEN:-} ]] && auth=(-c "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)")
    merger_push_s=150
    if (( ${yield_waits:-0} < 90 )) && land_yield_capped && ! merger_push_ok "$LIVE"; then land_yield_stamp; yield_waits=$(( ${yield_waits:-0} + 1 )); log "the merger's turn: its opening passed while the landing was prepared: not pushed"; try=$(( try - 1 )); continue; fi
    if out=$(timeout -k 5 "$merger_push_s" "${G[@]}" "${auth[@]}" push -q origin "$C:refs/heads/main" 2>&1); then MERGED=$C; break; fi
    if [[ $(timeout 15 "${G[@]}" ls-remote --refs origin refs/heads/main 2>/dev/null | cut -f1) == "$C" ]]; then MERGED=$C; break; fi
    log "push $try refused: $(printf '%s' "$out" | grep -E 'rejected|error|remote:' | head -2 | tr '\n' ' ' | cut -c1-200)"
    if printf '%s' "$out" | grep -qiE 'fetch first|non-fast-forward|cannot lock ref|incorrect old value|failed to update ref'; then
      sleep $(( 1 + RANDOM % 3 ))   # another push landed first: again at once on the new main
    else
      sleep $(( 5 + 5 * (try % 4) ))   # GitHub failing: a little longer
    fi
  done
  # Not merged for a reason outside the files (GitHub unreadable, push refused): left open for a retry.
  [[ -n $MERGED || $HEAD_MOVED == 1 || $NOTHING_LEFT == 1 ]] || PUSH_FAILED=1
  [[ -z $MERGED || -z ${BATCH_PUSH_STAMP:-} ]] || date +%s > "$BATCH_PUSH_STAMP"
fi

# --- credit ----------------------------------------------------------------------------------------------------------
# Each landed file under its own link (the pull request's URL with "#<path>": the site keeps one solution or reduction
# per link, and batch-pr.yml may send such links, app/api/verdict). Recorded only when the site answers ok; a proof
# whose statement came in this batch is refused until the site's catalogue has the statement (CREDIT_ONLY run later).
declare -a CREDIT=()
credit_file() {  # $1 index, $2 merge commit; sets CREDIT[$1] to ok or the site's answer
  local i=$1 c=$2 d="$BC/credit.$1" st=added out=""
  mkdir -p "$d"; [[ ${STATUS[$i]} == M ]] && st=modified
  jq -n --arg f "${PATHS[$i]}" --arg s "$st" '[{filename: $f, status: $s}]' > "$d/files.json"
  jq --arg u "https://github.com/$REPO/pull/$PR#${PATHS[$i]}" '.html_url = $u' "$BC/pr.json" > "$d/pr.json"
  for t in 1 2 3; do
    (cd "$d" && CREDIT_FILES=files.json CREDIT_PR=pr.json MERGE_SHA="$c" bash "$WS/tools/credit.sh" "$PR" > out.txt 2>&1) || true
    out=$(tail -c 300 "$d/out.txt" | tr '\n' ' ')
    if grep -q '"ok":true' "$d/out.txt"; then CREDIT[$i]=ok; return; fi
    grep -qE '"error":"[a-z_]+"' "$d/out.txt" && break   # a refusal: retrying now changes nothing
    sleep $(( 5 * t ))
  done
  CREDIT[$i]=$(grep -oE '"error":"[a-z_]+"' "$d/out.txt" | head -1 | cut -d'"' -f4); CREDIT[$i]=${CREDIT[$i]:-no answer}
}
if (( CREDIT_ONLY )); then
  # The batch's own commit on main: its subject ends with (#PR), its second parent is the head.
  MERGED=$("${G[@]}" log --first-parent --format='%H %P %s' refs/batch/main |
           awk -v h="$HEAD_SHA" -v pr="(#$PR)" '$3 == h && $4 == "[batch]" && $NF == pr {print $1; exit}')
  [[ -n $MERGED ]] || die "no batch commit of #$PR on main" 3
  LANDED=()
  while IFS=$'\t' read -r st p; do
    i=$(index_of "$p") || { PATHS+=("$p"); STATUS+=("$st"); KIND+=("${p%%/*}"); VERDICT+=(accepted); REASON+=(""); i=$(( ${#PATHS[@]} - 1 )); N=${#PATHS[@]}; }
    VERDICT[$i]=accepted; LANDED+=("$i")
  done < <("${G[@]}" diff --name-status --no-renames "$MERGED^1" "$MERGED")
fi
flagged() { flagged_on refs/batch/main "$1"; }
if [[ -n $MERGED ]]; then
  # Held: a proof or reduction whose statement (or reduction) reached main less than HOLD_HOURS before it, in this same
  # batch or any other way (an earlier batch, a single pull request): credited once that statement is HOLD_HOURS old and
  # not flagged; the sweep (--sweep) sends it then. An easy statement and its own proof earn nothing until the statement
  # has stood review, however they were sent.
  merged_at=$("${G[@]}" log -1 --format=%ct "$MERGED"); now=$(date -u +%s)
  # statements and reductions added on main in the HOLD_HOURS before this batch (one pass over that history), and by it
  # (this batch's own first, then the history newest first: the first match is the latest addition; both reads checked,
  # a failure credits nothing and writes no marker, the sweep tries again)
  added_at="$BC/added-at.tsv"
  "${G[@]}" diff --no-renames --name-only --diff-filter=A "$MERGED^1" "$MERGED" | awk -v t="$merged_at" '{ print $0 "\t" t }' > "$added_at" ||
    die "cannot read this batch's own statements"
  "${G[@]}" log --no-renames --first-parent --diff-merges=first-parent --diff-filter=A --name-only --format='@%ct' \
      --since="$(date -u -d "@$(( merged_at - HOLD_HOURS * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)" "$MERGED^1" -- statements reductions |
      awk '/^@/ { t = substr($0, 2); next } NF { print $0 "\t" t }' >> "$added_at" || die "cannot read the recent statements on main"
  for i in "${LANDED[@]}"; do
    p=${PATHS[$i]}; held=0; root=""; due=0
    if [[ $p == proofs/* || $p == reductions/* ]]; then
      root=$(root_of "$(basename "$p" .lean)")
      pre=$(prerequisite_of "$p") || pre=""
      for cand in "$pre" "statements/$root.lean"; do
        [[ -n $cand ]] || continue
        t=$(awk -F'\t' -v p="$cand" '$1 == p { print $2; exit }' "$added_at")
        if [[ $t =~ ^[0-9]+$ ]] && (( t + HOLD_HOURS * 3600 >= merged_at )); then
          held=1; (( t + HOLD_HOURS * 3600 > due )) && due=$(( t + HOLD_HOURS * 3600 ))
        fi
      done
    fi
    if (( held )); then
      if (( now < due )); then CREDIT[$i]="held until $(date -u -d "@$due" +%Y-%m-%dT%H:%MZ)"; continue; fi
      flagged "$root"; fr=$?
      if (( fr == 0 )); then CREDIT[$i]="withheld: statements/$root.lean is flagged"; continue; fi
      if (( fr == 2 )); then CREDIT[$i]="held: the review flags could not be read, tried again later"; continue; fi
    elif (( SWEEP && ${SWEEP_SKIP_NONHELD:-0} )); then
      CREDIT[$i]="credited at merge"; continue
    fi
    if (( DRY_RUN )); then CREDIT[$i]="would be credited (dry run)"; continue; fi
    credit_file "$i" "$MERGED"
  done
  # Markers for the sweep (refs outside branches and tags: no workflow and no recomputation on GitHub): "paid" once every
  # file's credit went through, "ok" when only held credit is left. Without one the sweep sends the batch's credit again.
  if (( ! DRY_RUN )); then
    paid=1; ok=1; next_due=0
    for i in "${LANDED[@]}"; do
      case ${CREDIT[$i]:-} in
        ok|"credited at merge") ;;
        "held until "*)   # its due time, for the sweep
          paid=0; d=$(date -u -d "${CREDIT[$i]#held until }" +%s 2>/dev/null) || d=$(( now + 7200 ))
          (( next_due == 0 || d < next_due )) && next_due=$d ;;
        held*|withheld*)  # flagged or unreadable flags: looked at again at the next sweep
          paid=0; d=$(( now + 7200 )); (( next_due == 0 || d < next_due )) && next_due=$d ;;
        *) paid=0; ok=0 ;;
      esac
    done
    # "paid", or "ok/<earliest due>" when only held credit is left (the sweep comes back then; a sweep visit that
    # leaves some held writes the next one)
    mark=""; (( paid )) && mark=paid; (( ! paid && ok )) && mark="ok"
    if [[ -n $mark ]]; then
      auth=()
      [[ -n ${GH_TOKEN:-} ]] && auth=(-c "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)")
      ref="refs/tags/batch-credit/$mark/$PR"; [[ $mark == ok ]] && ref="$ref/$next_due"
      # the tag points at an empty commit of its own: GitHub refuses the workflow's token a new ref to any commit that
      # carries workflow files (every commit of main does); the sweep reads only the tags' names
      empty=$("${G[@]}" hash-object -t tree -w /dev/null) &&
        mk=$("${G[@]}" -c user.name=batch -c user.email=batch@localhost commit-tree "$empty" -m "credit marker: #$PR $mark ($MERGED)") ||
        mk=""
      if [[ -z $mk ]] || ! out=$(timeout 60 "${G[@]}" "${auth[@]}" push -q origin "$mk:$ref" 2>&1); then
        log "#$PR: could not write its credit marker ($mark): $(printf '%s' "$out" | tail -2 | tr '\n' ' ' | cut -c1-200); the sweep sends its credit again"
      fi
    fi
  fi
fi

# --- report ----------------------------------------------------------------------------------------------------------
pending=0; held_any=0
{
  if (( CREDIT_ONLY )); then
    printf '**Batch #%s, credit sent again** for the %d files merged in %s:\n\n| File | Credit |\n|---|---|\n' "$PR" "${#LANDED[@]}" "$MERGED"
    for i in "${LANDED[@]}"; do printf '| `%s` | %s |\n' "$(md_cell "${PATHS[$i]}")" "$(md_cell "${CREDIT[$i]}")"; done
  elif (( TOO_MANY )); then
    printf '**Batch #%s**: %d files, more than the %d a batch may hold. Nothing was checked; split it into smaller batches.\n' "$PR" "$N" "$BATCH_MAX"
  else
    n_ok=0; for (( i = 0; i < N; i++ )); do [[ ${VERDICT[$i]} == accepted ]] && n_ok=$((n_ok + 1)); done
    if [[ -n $MERGED ]]; then
      printf '**Batch #%s**: %d files, %d merged in %s, %d not merged.\n\n' "$PR" "$N" "${#LANDED[@]}" "$MERGED" $(( N - ${#LANDED[@]} ))
    elif (( DRY_RUN )); then
      printf '**Batch #%s (dry run)**: %d files, %d would be merged.\n\n' "$PR" "$N" "$n_ok"
    elif (( HEAD_MOVED )); then
      printf '**Batch #%s**: the pull request changed while it was checked; nothing was merged. A maintainer can run the batch again.\n\n' "$PR"
    elif (( PUSH_FAILED )); then
      printf '**Batch #%s**: %d files passed, but GitHub refused the push to main or could not be read; nothing was merged. A maintainer can run the batch again.\n\n' "$PR" "$n_ok"
    elif (( TOO_SLOW )); then
      printf '**Batch #%s**: %d files, none merged: its checks need more time than a run allows, so it is closed. Send the files again in smaller batches, and the slow ones on their own.\n\n' "$PR" "$N"
    else
      printf '**Batch #%s**: %d files, none merged.\n\n' "$PR" "$N"
    fi
    printf '| File | Verdict | Reason |\n|---|---|---|\n'
    for (( i = 0; i < N; i++ )); do
      v=${VERDICT[$i]:-not checked}
      if [[ -n $MERGED ]] && printf '%s\n' "${LANDED[@]}" | grep -qx "$i"; then
        if [[ ${CREDIT[$i]:-} == ok ]]; then v=merged
        elif [[ ${CREDIT[$i]:-} == held* || ${CREDIT[$i]:-} == withheld* ]]; then v="merged, credit ${CREDIT[$i]}"; held_any=1
        else v="merged, credit pending (${CREDIT[$i]:-not sent})"; pending=1; fi
      fi
      printf '| `%s` | %s | %s |\n' "$(md_cell "${PATHS[$i]}")" "$(md_cell "$v")" "$(md_cell "${REASON[$i]:0:300}")"
    done
    if [[ -n $MERGED ]] && (( ${#LANDED[@]} < N )); then
      printf '\nFiles not merged can be sent again, in a new batch or on their own.\n'
    fi
    if (( held_any )); then
      printf '\nA proof or reduction of a statement that reached main less than %s hours earlier (in this batch or otherwise) is credited once the statement is %s hours old, if it has not been flagged in review meanwhile (sent automatically).\n' "$HOLD_HOURS" "$HOLD_HOURS"
    fi
    if (( pending )); then
      printf '\nPending credit can be sent again by a maintainer: batch-pr with credit_only.\n'
    fi
  fi
} > "$BC/report.md"
cat "$BC/report.md"
(( DRY_RUN || SWEEP )) && exit 0   # the sweep only logs: it runs every few hours
# In the loop a batch whose head moved is tried again quietly; the third time it is closed (BATCH_MOVED_DIR counts).
CLOSE_MOVED=0
if (( HEAD_MOVED )) && [[ -n ${BATCH_MOVED_DIR:-} ]]; then
  mkdir -p "$BATCH_MOVED_DIR"
  moved=$(( $(cat "$BATCH_MOVED_DIR/$PR" 2>/dev/null || echo 0) + 1 )); echo "$moved" > "$BATCH_MOVED_DIR/$PR"
  if (( moved < 3 )); then log "#$PR changed while it was checked ($moved): tried again later, no comment"; exit 1; fi
  CLOSE_MOVED=1
  printf '\nThis batch changed three times while it waited, so it is closed: please send a new batch and do not push to it while it waits.\n' >> "$BC/report.md"
fi
# A timeout or a lost response may follow a successful POST. Give this publication a
# unique receipt so an older identical report cannot stand in for the missing reply.
receipt=$(python3 -I -c 'import uuid; print(uuid.uuid4().hex)') || die "cannot identify the report"
jq -n --rawfile b "$BC/report.md" --arg id "$receipt" '{body: ($b + "\n<!-- batch-report " + $id + " -->")}' \
  > "$BC/comment.json" || die "cannot prepare the report"
comments="repos/$REPO/issues/$PR/comments"
for t in 1 2 3 4; do
  timeout 60 gh api --include -X POST "$comments" --input "$BC/comment.json" > "$BC/response" 2>/dev/null && break
  # Only an explicit refusal is safe to retry. Match gh's status line, never text in the body.
  if [[ $(head -n 1 "$BC/response") =~ ^HTTP/[0-9.]+[[:space:]]+(400|401|403|404|413|422|429)([[:space:]]|$) ]]; then
    if (( t == 4 )); then echo "::warning::#$PR report refused after $t attempts" >&2; break; fi
    sleep $(( 10 * t )); continue
  fi
  if id=$(timeout 60 gh api --paginate "$comments?per_page=100" 2>/dev/null |
      jq -r --slurpfile sent "$BC/comment.json" '.[] | select(.user.login == "github-actions[bot]" and
        (.body | gsub("\r\n"; "\n")) == $sent[0].body) | .id') && [[ $id =~ ^[0-9]+$ ]]; then
    log "#$PR: found comment $id after a failed POST"
  else
    echo "::warning::#$PR report delivery uncertain ($receipt). Check comments before resending." >&2
  fi
  break
done
# Closed only when every file was turned away for a reason of its own: never after a refused push, a moved head, or a
# checker fault, which a maintainer can retry. TOO_SLOW (above) deliberately overrides the fault rule: its faults are
# files the run had no time for, and checking it again would take a shard's run again and again.
if (( CLOSE_MOVED )) || [[ -z $MERGED && $CREDIT_ONLY == 0 && $HEAD_MOVED == 0 && $PUSH_FAILED == 0 ]]; then
  # (defer: the checker could not read main, tools/batch_check.sh prepare: as a fault, tried again)
  faults=0; for (( i = 0; i < N; i++ )); do [[ ${VERDICT[$i]} == fault || ${VERDICT[$i]} == defer ]] && faults=1; done
  if (( ! faults || CLOSE_MOVED || TOO_SLOW )); then
    for t in 1 2 3; do
      if (( ${guarded:-0} )); then
        (( ! faults )) && head_still_checked || exit 1
      fi
      timeout 60 gh api -X PATCH "repos/$REPO/pulls/$PR" -f state=closed >/dev/null 2>&1 && break
      sleep $(( 10 * t ))
    done
  fi
fi
[[ $PUSH_FAILED == 0 && $HEAD_MOVED == 0 ]]
