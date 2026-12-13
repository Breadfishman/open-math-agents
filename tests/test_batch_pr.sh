#!/usr/bin/env bash
# tools/batch_pr.sh against a local origin, a stub checker, a stub gh and a stub credit: who may send a batch, the
# order of the checks (a proof with its own statement), what lands (one commit, head as second parent, accepted files
# only), what is credited and reported, the dry run, and a prerequisite that changes on main while the batch is checked.
set -euo pipefail
# (each case changes the stubbed search: the list shared between jobs, tools/batch_lib.sh shared_open_batches, is
# tested in tests/test_open_share.sh)
export BATCH_LIST_SHARE=0
unset CHECK_MEM_ALONE CHECK_MEM
here=$(cd "$(dirname "$0")/.." && pwd)
fx=$(mktemp -d)
trap 'rm -rf "$fx"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export REPO=o/r OMA_SITE=http://127.0.0.1:9   # no site: tools/site_batch.sh (in the loop) finds it not live
export BATCH_LIST_GAP=0 BATCH_LIST_RETRY_SLEEP=0   # the open-batch listing's pauses (tools/batch_lib.sh list_open_batches)

# stub gh: the pull request, the comment and the close are recorded
mkdir -p "$fx/bin"
cat > "$fx/bin/gh" <<EOF
#!/usr/bin/env bash
args=" \$* "
if [[ \$args == *" -X POST "*"/comments "* ]]; then
  dest="$fx/comment.json"; [[ \$args == *"/issues/8/comments "* ]] && dest="$fx/comment.8.json"
  for (( i=1; i<=\$#; i++ )); do [[ \${!i} == --input ]] && { j=\$((i+1)); cp "\${!j}" "\$dest"; }; done; echo '{}'; exit 0
fi
if [[ \$args == *" -X PATCH "* ]]; then echo closed >> "$fx/closed"; echo '{}'; exit 0; fi
if [[ \$args == *"search/issues"* ]]; then cat "$fx/search.txt" 2>/dev/null || echo 7; exit 0; fi
if [[ \$args == *"repos/o/r/pulls/7 "* ]]; then cat "$fx/pr.json"; exit 0; fi
if [[ \$args == *"repos/o/r/pulls/8 "* ]]; then cat "$fx/pr8.json"; exit 0; fi
echo "unexpected gh \$*" >&2; exit 1
EOF
chmod +x "$fx/bin/gh"
export PATH="$fx/bin:$PATH"

# stub checker (tools/batch_check.sh commit <dir> <pr> <commit>): the file the commit adds is rejected if main ($WS's
# HEAD) has it, if it says sorry, or if it is a proof whose statement is not in the checked tree; else accepted. Its
# times line goes to standard error as tools/batch_check.sh's does; FAULT_ONCE: that file's first check is a fault.
cat > "$fx/check.sh" <<'EOF'
#!/usr/bin/env bash
c=$4; f=$(git -C "$WS" diff --name-only "$c^" "$c")
if [[ $f == "${FAULT_ONCE:-}" && ! -e $BC/fault-once ]]; then
  touch "$BC/fault-once"; echo 'check times: wall=9.00 total=8.90' >&2; echo '{"verdict":"fault","reason":"simulated"}'; exit 0
fi
echo 'check times: wall=0.50 cpu=0.40 maxrss_mb=12 lint=0.10 total=0.45' >&2
[[ -n ${DEFER_ON:-} && $f == "$DEFER_ON" ]] && { echo '{"verdict":"defer","reason":"could not read the proof on main"}'; exit 0; }
if [[ -n ${ACCEPT_ALL:-} ]]; then [[ -n ${MOVE_MAIN_ON:-} && $f == "$MOVE_MAIN_ON" ]] && bash "$MOVE_MAIN_SCRIPT"; echo '{"verdict":"accepted","reason":""}'; exit 0; fi
if git -C "$WS" cat-file -e "HEAD:$f" 2>/dev/null; then echo '{"verdict":"rejected","reason":"already on main"}'; exit 0; fi
if git -C "$WS" show "$c:$f" | grep -q sorry; then echo '{"verdict":"rejected","reason":"uses sorry"}'; exit 0; fi
id=$(basename "$f" .lean); pre=""
case "$f" in
  reductions/*) tgt=${id%.R*}; if [[ $tgt =~ ^(.+\.R[0-9]+)\.H[0-9]+$ ]]; then pre=reductions/${BASH_REMATCH[1]}.lean; else pre=statements/$tgt.lean; fi ;;
  proofs/*) if [[ $id =~ ^(.+\.R[0-9]+)\.H[0-9]+$ ]]; then pre=reductions/${BASH_REMATCH[1]}.lean; else pre=statements/$id.lean; fi ;;
esac
if [[ -n $pre && " ${FC_IDS:-} " != *" $id "* ]] && ! git -C "$WS" cat-file -e "$c:$pre" 2>/dev/null; then echo '{"verdict":"rejected","reason":"no statement"}'; exit 0; fi
[[ -n ${MOVE_MAIN_ON:-} && $f == "$MOVE_MAIN_ON" ]] && bash "$MOVE_MAIN_SCRIPT"
[[ -n ${MOVE_HEAD_ON:-} && $f == "$MOVE_HEAD_ON" ]] && jq '.head.sha = "0000000000000000000000000000000000000000"' "$PR_JSON" > "$PR_JSON.n" && mv "$PR_JSON.n" "$PR_JSON"
echo '{"verdict":"accepted","reason":""}'
EOF
export CHECK="$fx/check.sh" PR_JSON="$fx/pr.json"
# the site's list of open pull requests (filing order): none waiting, unless a test says otherwise
echo '{"asOf": "2099-01-01T00:00:00Z", "earliest": {}}' > "$fx/order.json"; export BATCH_ORDER_FILE="$fx/order.json"
echo '{"earliest": {}}' > "$fx/receipts.json"; export BATCH_RECEIPTS_FILE="$fx/receipts.json"   # the site's queue: no receipts

setup() {  # main: statements/old.lean, statements/s2.lean, a stub credit; PR 7 head: the batch
  rm -f "$fx/bc.last-push"   # new origin, independent push clock
  rm -rf "$fx/origin.git" "$fx/seed" "$fx/ws" "$fx/bc" "$fx/comment.json" "$fx/closed" "$fx/credits.log" "$fx/pending"
  git init -q --bare -b main "$fx/origin.git"
  git init -q -b main "$fx/seed"
  mkdir -p "$fx/seed/tools" "$fx/seed/data" "$fx/seed/statements" "$fx/seed/proofs" "$fx/seed/reductions"
  cat > "$fx/seed/tools/credit.sh" <<EOF
#!/usr/bin/env bash
f=\$(jq -r ".[0].filename" "\$CREDIT_FILES")
echo "\$1 \$f \$(jq -r .html_url "\$CREDIT_PR") \$MERGE_SHA" >> $fx/credits.log
if [[ -e $fx/pending && \$f == proofs/new.lean ]]; then echo '{"error":"not_formalized_yet"}'; else echo '{"ok":true}'; fi
EOF
  echo '{}' > "$fx/seed/data/catalog.json"
  echo "old" > "$fx/seed/statements/old.lean"; echo "s2" > "$fx/seed/statements/s2.lean"
  git -C "$fx/seed" add -A && GIT_COMMITTER_DATE="2026-11-01T00:00:00Z" git -C "$fx/seed" commit -qm main   # statements long on main
  if [[ -n ${FRESH:-} ]]; then echo "fresh" > "$fx/seed/statements/fresh.lean"; git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm "a statement lands now"; fi
  git -C "$fx/seed" push -q "file://$fx/origin.git" main
  git -C "$fx/seed" checkout -q -b batch
  echo "new statement" > "$fx/seed/statements/new.lean"     # accepted
  echo "proof of new" > "$fx/seed/proofs/new.lean"          # accepted: its statement travels with it
  echo "proof of s2" > "$fx/seed/proofs/s2.lean"            # accepted (statement on main)
  echo "orphan" > "$fx/seed/proofs/orphan.lean"             # rejected: no statement
  echo "again" > "$fx/seed/statements/old.lean"             # rejected: already on main (modified statement)
  echo "sorry" > "$fx/seed/statements/bad.lean"             # rejected: sorry
  echo "notes" > "$fx/seed/README.md"                       # rejected: not a submission
  if [[ -n ${WITH_FC:-} ]]; then echo "fc proof" > "$fx/seed/proofs/Erdos1.lean"; fi
  if [[ -n ${FRESH:-} ]]; then echo "proof of fresh" > "$fx/seed/proofs/fresh.lean"; fi
  if [[ -n ${WITH_ODD:-} ]]; then echo "odd" > "$fx/seed/notes@x|y.md"; fi
  if [[ -n ${WITH_REDUCTION:-} ]]; then echo "r" > "$fx/seed/reductions/s2.R1.lean"; echo "step" > "$fx/seed/proofs/s2.R1.H1.lean"; fi
  git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch
  git -C "$fx/seed" push -q "file://$fx/origin.git" "HEAD:refs/pull/7/head"
  head=$(git -C "$fx/seed" rev-parse HEAD)
  jq -n --arg h "$head" --arg t "${TITLE:-[batch] seven files}" --arg u "${AUTHOR:-Alice}" \
    '{number: 7, state: "open", title: $t, user: {login: $u}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/7", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr.json"
  git clone -q --filter=blob:none --no-checkout "file://$fx/origin.git" "$fx/ws"
  git -C "$fx/ws" sparse-checkout set tools data reductions statements
  git -C "$fx/ws" checkout -q main
  mkdir -p "$fx/repo/.github" "$fx/repo/tools"
  cp "$here/tools/batch_pr.sh" "$here/tools/batch_lib.sh" "$here/tools/gh_get.sh" "$fx/repo/tools/"
}
run() { WS="$fx/ws" BC="$fx/bc" LANES=2 bash "$fx/repo/tools/batch_pr.sh" 7 > "$fx/out" 2> "$fx/err"; }
due_now() {  # the held credit of batch 7 is due now: its ok marker says so (as 48 hours later)
  local r c
  for r in $(git --git-dir="$fx/origin.git" for-each-ref --format='%(refname)' refs/tags/batch-credit/ok/7/); do
    c=$(git --git-dir="$fx/origin.git" rev-parse "$r"); git --git-dir="$fx/origin.git" update-ref -d "$r"
    git --git-dir="$fx/origin.git" update-ref refs/tags/batch-credit/ok/7/1 "$c"
  done
}

# A failed POST may already have published the report. Only a clear refusal is safe to retry.
(
  mkdir "$fx/delivery"
  export PATH="$fx/delivery:$PATH" FX="$fx"
  printf '#!/bin/sh\nexit 0\n' > "$fx/delivery/sleep"
  cat > "$fx/delivery/gh" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" -X POST "*"/comments "*)
    echo post >> "$FX/posts"
    if [[ $MODE == refused && $(wc -l < "$FX/posts") -eq 1 ]]; then
      printf 'HTTP/2.0 429 Too Many Requests\r\n\r\n{}'; exit 1
    fi
    [[ $MODE != refused ]] || exit 0
    if [[ $MODE == missing ]]; then printf 'HTTP/2.0 502 Bad Gateway\r\n\r\n{}'; exit 1; fi
    jq -c '. + {user:{login:"github-actions[bot]"},id:71}' "$BC/comment.json" >> "$FX/sent"
    exit 1 ;;
  *"/comments?"*)
    if [[ $MODE == unreadable ]]; then exit 1; fi
    if [[ $MODE == spoof ]]; then jq -s 'map(.user.login="other")' "$FX/sent"; exit 0; fi
    if [[ $MODE == older ]]; then jq -s 'map(.body |= sub("batch-report [0-9a-f]+";"batch-report earlier"))' "$FX/sent"; exit 0; fi
    echo '[]'; jq -s . "$FX/sent" ;;
  *) exec "$FX/bin/gh" "$@" ;;
esac
STUB
  chmod +x "$fx/delivery/"*
  for MODE in lost unreadable spoof refused missing older; do
    export MODE
    setup
    : > "$fx/posts"; : > "$fx/sent"
    run || fail "report $MODE: $(tail -3 "$fx/err")"
    if [[ $MODE == refused ]]; then
      (( $(wc -l < "$fx/posts") == 2 )) || fail "refused report not retried"
    else
      (( $(wc -l < "$fx/posts") == 1 )) || fail "$MODE: repeated POST"
      if [[ $MODE == lost ]]; then grep -q 'found comment 71' "$fx/err" || fail "missing receipt"
      else grep -q 'delivery uncertain' "$fx/err" || fail "$MODE: unverified receipt"; fi
    fi
  done
)

# 1. Not titled [batch]: nothing happens (anyone may send a batch; the title is the opt-in).
TITLE="seven files" setup; rc=0; run || rc=$?
[[ $rc == 3 ]] || fail "untitled batch: rc $rc"

# 2. Dry run: the report, nothing pushed, nothing commented.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
DRY_RUN=1 run || fail "dry run failed: $(tail -3 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/comment.json ]] || fail "dry run changed something"
grep -q '3 would be merged' "$fx/out" || fail "dry run report: $(head -2 "$fx/out")"

# 3. The batch: one commit, head as second parent, accepted files only, each credited, one report. Each check's times
# are logged next to its verdict (a fault checked again alone: both checks').
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
FAULT_ONCE=proofs/s2.lean run || fail "batch failed: $(tail -5 "$fx/err")"
[[ $(grep -E '^[0-9:]+ proofs/s2.lean[ :]' "$fx/err" | cut -d' ' -f2- | sed 's/ *$//') == "proofs/s2.lean times: wall=9.00 total=8.90
proofs/s2.lean: again, alone
proofs/s2.lean: accepted
proofs/s2.lean times: wall=0.50 cpu=0.40 maxrss_mb=12 lint=0.10 total=0.45" ]] || fail "times: $(grep 'proofs/s2.lean' "$fx/err")"
grep -qE ' proofs/orphan.lean: rejected no statement *$' "$fx/err" && grep -q ' proofs/orphan.lean times: wall=0.50 ' "$fx/err" &&
  ! grep -q 'README.md times' "$fx/err" || fail "times of the other files: $(cat "$fx/err")"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
[[ $(git --git-dir="$fx/origin.git" rev-parse "$tip^1") == "$main0" ]] || fail "first parent is not main"
[[ $(git --git-dir="$fx/origin.git" rev-parse "$tip^2") == "$head" ]] || fail "second parent is not the head"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$tip" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean proofs/s2.lean statements/new.lean " ]] || fail "landed: $changes"
# proofs/new.lean came with its own statement: held; the statement and proofs/s2.lean are credited now
(( $(wc -l < "$fx/credits.log") == 2 )) && grep -qF "7 proofs/s2.lean https://github.com/o/r/pull/7#proofs/s2.lean $tip" "$fx/credits.log" &&
  ! grep -q "proofs/new.lean" "$fx/credits.log" || fail "credits: $(cat "$fx/credits.log")"
body=$(jq -r .body "$fx/comment.json")
for want in '3 merged in' '`proofs/orphan.lean` | rejected | no statement' '`statements/old.lean` | rejected' \
            '`statements/bad.lean` | rejected | uses sorry' '`README.md` | rejected | not a submission' \
            '`proofs/new.lean` | merged, credit held until' '`proofs/s2.lean` | merged |' 'once the statement is 48 hours old'; do
  grep -qF -- "$want" <<< "$body" || fail "report lacks: $want"
done
[[ ! -e $fx/closed ]] || fail "a batch with merges was closed"
git --git-dir="$fx/origin.git" log -1 --format=%s "$tip" | grep -qx '\[batch\] 3 files from @Alice (#7)' || fail "commit subject"
[[ -n $(git --git-dir="$fx/origin.git" for-each-ref "refs/tags/batch-credit/ok/7/") ]] || fail "no ok marker after a batch with held credit"
! git --git-dir="$fx/origin.git" show-ref -q --verify refs/tags/batch-credit/paid/7 || fail "paid marker with credit still held"

# 3a. Memory caps (CHECK_MEM_ALONE): the checks that share the runner get CHECK_MEM, a check again alone gets
# CHECK_MEM_ALONE (default 13G; a malformed value is 13G); with no CHECK_MEM (no cap), or a malformed one (the checker
# runs it uncapped), the check alone gets none either.
printf '#!/usr/bin/env bash\nf=$(git -C "$WS" diff --name-only "$4^" "$4")\necho "$f mem=${CHECK_MEM-unset}" >> "$BC/mem.log"\nexec bash %q "$@"\n' \
  "$fx/check.sh" > "$fx/mem-check.sh"
for case in "6G||13G" "6G|9G|9G" "6G|lots|13G" "||" "|9G|" "6GB|9G|" "6291456K|13.5G|13.5G" "unset"; do
  IFS='|' read -r cap alone want <<< "$case"
  if [[ $case == unset ]]; then cap="" want=""
    setup; ( unset CHECK_MEM CHECK_MEM_ALONE; CHECK="$fx/mem-check.sh" FAULT_ONCE=proofs/s2.lean run ) || fail "memory caps ($case): $(tail -5 "$fx/err")"
  else
    setup; CHECK="$fx/mem-check.sh" CHECK_MEM=$cap CHECK_MEM_ALONE=$alone FAULT_ONCE=proofs/s2.lean run || fail "memory caps ($case): $(tail -5 "$fx/err")"
  fi
  [[ $(grep '^proofs/s2.lean ' "$fx/bc/mem.log" | tr '\n' ' ') == "proofs/s2.lean mem=$cap proofs/s2.lean mem=$want " ]] &&
    ! grep -v '^proofs/s2.lean ' "$fx/bc/mem.log" | grep -qv " mem=$cap\$" || fail "memory caps ($case): $(cat "$fx/bc/mem.log")"
done

# 3b. The batch's time for checks again alone is used (BATCH_ALONE_SECONDS=0): the fault is not checked again; it keeps
# its first verdict, said so in the report (not merged: it may be sent again), and the rest lands as before.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
BATCH_ALONE_SECONDS=0 FAULT_ONCE=proofs/s2.lean run || fail "alone budget: $(tail -5 "$fx/err")"
! grep -q 'proofs/s2.lean: again, alone' "$fx/err" && grep -q 'proofs/s2.lean: not checked again alone (this batch used its 0s for checks alone)' "$fx/err" ||
  fail "alone budget not kept: $(grep 'proofs/s2.lean' "$fx/err")"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$(git --git-dir="$fx/origin.git" rev-parse main)" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean statements/new.lean " ]] || fail "alone budget landed: $changes"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | fault | not checked again alone (this batch used its 0s for checks alone; send it again, on its own or in a smaller batch): simulated' ||
  fail "alone budget report: $(jq -r .body "$fx/comment.json" | grep s2)"

# (the budget counts what the checks alone took: two proofs fault at first, each check alone takes 2 s; with 1 s, the
# first is checked again alone and the second is not)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '#!/usr/bin/env bash\nf=$(git -C "$WS" diff --name-only "$4^" "$4")\nif [[ $f == proofs/new.lean || $f == proofs/s2.lean ]]; then m="$BC/f.${f//\\//_}"\n  if [[ ! -e $m ]]; then touch "$m"; echo "{\\"verdict\\":\\"fault\\",\\"reason\\":\\"simulated\\"}"; exit 0; fi; sleep 2; fi\nexec bash %q "$@"\n' \
  "$fx/check.sh" > "$fx/fault2-check.sh"
CHECK="$fx/fault2-check.sh" BATCH_ALONE_SECONDS=1 run || fail "alone budget, two faults: $(tail -5 "$fx/err")"
[[ $(grep -c ': again, alone$' "$fx/err") == 1 && $(grep -c 'not checked again alone (this batch used its 1s for checks alone)' "$fx/err") == 1 ]] ||
  fail "alone budget not counted: $(grep -E 'alone' "$fx/err")"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$(git --git-dir="$fx/origin.git" rev-parse main)" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean statements/new.lean " || $changes == "proofs/s2.lean statements/new.lean " ]] || fail "alone budget, two faults landed: $changes"

# 3c. The run's deadline (BATCH_PR_DEADLINE, from the loop) leaves no time for a check: nothing is started, nothing is
# accepted, so nothing lands, no comment, not closed: the batch is left open for a later run (exit 1).
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
rc=0; BATCH_PR_DEADLINE=$(( $(date +%s) + 600 )) run || rc=$?
[[ $rc == 1 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/comment.json && ! -e $fx/closed ]] ||
  fail "deadline: rc $rc, main moved, commented or closed"
grep -q "#7: the run reached its time limit before any file was accepted: left open" "$fx/err" && ! grep -q ' times: ' "$fx/err" ||
  fail "deadline log: $(tail -3 "$fx/err")"
# (the statements fit, then the clock passes the deadline: the proofs are not started; the accepted statement lands and
# the proofs are reported as not checked, to be sent again)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
# (generous margins for a loaded runner: the statements start if setup took under 15 s; they end past deadline - 30)
dl=$(( $(date +%s) + 45 ))
printf '#!/usr/bin/env bash\nout=$(bash %q "$@")\n[[ $(git -C "$WS" diff --name-only "$4^" "$4") == statements/* ]] && while (( $(date +%%s) < %d )); do sleep 0.2; done\necho "$out"\n' \
  "$fx/check.sh" $(( dl - 29 )) > "$fx/late-check.sh"
CHECK="$fx/late-check.sh" BATCH_CHECK_MAX=30 BATCH_PR_DEADLINE=$dl run || fail "late proofs: $(tail -5 "$fx/err")"
grep -q ' statements/new.lean times: ' "$fx/err" && ! grep -q ' proofs/[^ ]* times: ' "$fx/err" || fail "late proofs were started: $(grep ' times: ' "$fx/err")"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$(git --git-dir="$fx/origin.git" rev-parse main)" | tr '\n' ' ')
[[ $changes == "statements/new.lean " ]] || fail "late proofs landed: $changes"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | fault | not checked: the run reached its time limit first; send it again' ||
  fail "late proofs report: $(jq -r .body "$fx/comment.json" | grep proofs/)"
# (the deadline comes during a faulted proof's first check: not checked again alone; the rest lands)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
dl=$(( $(date +%s) + 45 ))
printf '#!/usr/bin/env bash\nif [[ $(git -C "$WS" diff --name-only "$4^" "$4") == proofs/s2.lean ]]; then while (( $(date +%%s) < %d )); do sleep 0.2; done\n  echo "{\\"verdict\\":\\"fault\\",\\"reason\\":\\"simulated\\"}"; exit 0; fi\nexec bash %q "$@"\n' \
  $(( dl - 29 )) "$fx/check.sh" > "$fx/late-fault.sh"
CHECK="$fx/late-fault.sh" BATCH_CHECK_MAX=30 BATCH_PR_DEADLINE=$dl run || fail "late alone: $(tail -5 "$fx/err")"
grep -q 'proofs/s2.lean: not checked again alone (the run reached its time limit first)' "$fx/err" && ! grep -q 'proofs/s2.lean: again, alone' "$fx/err" ||
  fail "late alone: $(grep 'proofs/s2.lean' "$fx/err")"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$(git --git-dir="$fx/origin.git" rev-parse main)" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean statements/new.lean " ]] || fail "late alone landed: $changes"
# (a batch that had BATCH_FULL_WINDOW, started checks and still has nothing accepted: reported and closed, not taken
# again run after run. The statements are slow and rejected; the third statement and the proofs are not started.)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
dl=$(( $(date +%s) + 45 ))
printf '#!/usr/bin/env bash\nif [[ $(git -C "$WS" diff --name-only "$4^" "$4") == statements/* ]]; then if [[ -n ${SLOW_MOVE_HEAD:-} ]]; then jq %q "$PR_JSON" > "$PR_JSON.$$" && mv "$PR_JSON.$$" "$PR_JSON"; fi\n  while (( $(date +%%s) < %d )); do sleep 0.2; done; echo "{\\"verdict\\":\\"rejected\\",\\"reason\\":\\"simulated\\"}"; exit 0; fi\nexec bash %q "$@"\n' \
  '.head.sha = "0000000000000000000000000000000000000000"' $(( dl - 29 )) "$fx/check.sh" > "$fx/slow-reject.sh"
CHECK="$fx/slow-reject.sh" BATCH_CHECK_MAX=30 BATCH_FULL_WINDOW=40 BATCH_PR_DEADLINE=$dl run || fail "too slow: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && -e $fx/closed ]] || fail "too slow: main moved or not closed"
grep -q '#7: no file accepted in [0-9]*s of checks before the run.s limit: reported and closed' "$fx/err" || fail "too slow log: $(tail -3 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF 'none merged: its checks need more time than a run allows, so it is closed' &&
  jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | fault | not checked: the run reached its time limit first' ||
  fail "too slow report: $(jq -r .body "$fx/comment.json" | head -5)"
# (the same, the pull request's head changed meanwhile: not closed unseen; left open, no comment)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
dl=$(( $(date +%s) + 45 ))
sed -i.bak "s/ < [0-9]* ));/ < $(( dl - 29 )) ));/" "$fx/slow-reject.sh"
rc=0; SLOW_MOVE_HEAD=1 CHECK="$fx/slow-reject.sh" BATCH_CHECK_MAX=30 BATCH_FULL_WINDOW=40 BATCH_PR_DEADLINE=$dl run || rc=$?
[[ $rc == 1 && ! -e $fx/comment.json && ! -e $fx/closed ]] && grep -q '#7: no file accepted before the run.s limit, and it changed while it was checked: left open' "$fx/err" ||
  fail "too slow, head moved: rc $rc: $(tail -3 "$fx/err")"
# (a full window but no check started: nothing learned about the files, so left open quietly, not closed)
setup
rc=0; BATCH_FULL_WINDOW=500 BATCH_PR_DEADLINE=$(( $(date +%s) + 600 )) run || rc=$?
[[ $rc == 1 && ! -e $fx/comment.json && ! -e $fx/closed ]] || fail "too slow, nothing started: rc $rc"
# (padded with zeros, the settings are decimal: 0599 is 599 s, so nothing fits in 590 s and the batch is left open
# quietly; read as octal, 0599 and 08 are errors)
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
rc=0; BATCH_ALONE_SECONDS=08 BATCH_FULL_WINDOW=0700 BATCH_CHECK_MAX=0599 BATCH_PR_DEADLINE=0$(( $(date +%s) + 590 )) run || rc=$?
[[ $rc == 1 && ! -e $fx/comment.json && ! -e $fx/closed ]] && ! grep -q 'value too great' "$fx/err" ||
  fail "padded settings: rc $rc: $(tail -3 "$fx/err")"
# far off, it changes nothing
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
BATCH_PR_DEADLINE=$(( $(date +%s) + 86400 )) run || fail "far deadline: $(tail -5 "$fx/err")"
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$main0" "$(git --git-dir="$fx/origin.git" rev-parse main)" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean proofs/s2.lean statements/new.lean " ]] || fail "far deadline landed: $changes"

# 4. A prerequisite that changes on main while the batch is checked: that proof is left out, the rest lands.
setup
cat > "$fx/move.sh" <<EOF
#!/usr/bin/env bash
d=\$(mktemp -d); git clone -q "file://$fx/origin.git" "\$d/c"; echo "s2 corrected" > "\$d/c/statements/s2.lean"
git -C "\$d/c" commit -qam "fix s2"; git -C "\$d/c" push -q origin main; rm -rf "\$d"
EOF
MOVE_MAIN_ON=proofs/s2.lean MOVE_MAIN_SCRIPT="$fx/move.sh" run || fail "moved main: $(tail -5 "$fx/err")"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$tip^1" "$tip" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean statements/new.lean " ]] || fail "after a moved prerequisite landed: $changes"
jq -r .body "$fx/comment.json" | grep -qF 'statements/s2.lean changed on main' || fail "no reason for the left-out proof"

# 4b. The same, the prerequisite's blob not to be had (the job's blob-less clone, GitHub failing: a git that fails
# `cat-file -e` on it stands for that): whether it is on main is read from the trees, so the proof is still left out.
setup
realgit=$(command -v git); mkdir -p "$fx/gitwrap"
cat > "$fx/gitwrap/git" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" cat-file -e "* && " \$* " == *":statements/s2.lean "* ]]; then exit 128; fi
exec "$realgit" "\$@"
EOF
chmod +x "$fx/gitwrap/git"
PATH="$fx/gitwrap:$PATH" ACCEPT_ALL=1 MOVE_MAIN_ON=proofs/s2.lean MOVE_MAIN_SCRIPT="$fx/move.sh" run || fail "moved main, no blob: $(tail -5 "$fx/err")"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
! git --git-dir="$fx/origin.git" diff --name-only "$tip^1" "$tip" | grep -qx proofs/s2.lean || fail "a proof landed although its prerequisite changed on main (read from a missing blob)"

# 5. Nothing accepted: a report and the pull request is closed.
setup
git -C "$fx/seed" checkout -q main && git -C "$fx/seed" checkout -q -b bad
mkdir -p "$fx/seed/proofs"; echo "orphan" > "$fx/seed/proofs/orphan.lean"; git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm bad
git -C "$fx/seed" push -q -f "file://$fx/origin.git" "HEAD:refs/pull/7/head"
jq --arg h "$(git -C "$fx/seed" rev-parse HEAD)" '.head.sha = $h' "$fx/pr.json" > "$fx/pr2" && mv "$fx/pr2" "$fx/pr.json"
main0=$(git --git-dir="$fx/origin.git" rev-parse main)
run || fail "empty batch: $(tail -3 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && -e $fx/closed ]] || fail "empty batch not closed or main moved"
jq -r .body "$fx/comment.json" | grep -qF 'none merged' || fail "empty batch report"
# 5b. Nothing accepted, but a file the checker could not read main for (defer, tools/batch_check.sh prepare): not
# closed, as for a fault (tried again).
setup
git -C "$fx/seed" checkout -q main && git -C "$fx/seed" checkout -q -b bad2
mkdir -p "$fx/seed/proofs"; echo "orphan" > "$fx/seed/proofs/orphan.lean"; echo "proof of s2" > "$fx/seed/proofs/s2.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm bad2
git -C "$fx/seed" push -q -f "file://$fx/origin.git" "HEAD:refs/pull/7/head"
jq --arg h "$(git -C "$fx/seed" rev-parse HEAD)" '.head.sha = $h' "$fx/pr.json" > "$fx/pr2" && mv "$fx/pr2" "$fx/pr.json"
DEFER_ON=proofs/s2.lean run || true
[[ ! -e $fx/closed ]] || fail "a batch with a deferred file (the checker could not read main) was closed"

# 6. A reduction left out at landing takes the proofs of its steps with it.
WITH_REDUCTION=1 setup
MOVE_MAIN_ON=reductions/s2.R1.lean MOVE_MAIN_SCRIPT="$fx/move.sh" run || fail "reduction case: $(tail -5 "$fx/err")"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
changes=$(git --git-dir="$fx/origin.git" diff --name-only "$tip^1" "$tip" | sort | tr '\n' ' ')
[[ $changes == "proofs/new.lean statements/new.lean " ]] || fail "reduction case landed: $changes"
body=$(jq -r .body "$fx/comment.json")
grep -qF '`reductions/s2.R1.lean` | rejected | statements/s2.lean changed on main' <<< "$body" || fail "reduction reason"
grep -qF '`proofs/s2.R1.H1.lean` | rejected | its prerequisite reductions/s2.R1.lean in this batch was not merged' <<< "$body" || fail "step proof reason"

# 7. Held credit: the sweep sends it once due (and comments nothing), unless the statement is flagged by then.
setup; run || fail "held: $(tail -5 "$fx/err")"
rm -f "$fx/comment.json"
WS="$fx/ws" BC="$fx/bc" HOLD_HOURS=0 bash "$fx/repo/tools/batch_pr.sh" --sweep > "$fx/out" 2> "$fx/err" || fail "early sweep: $(tail -5 "$fx/err")"
(( $(wc -l < "$fx/credits.log") == 2 )) || fail "the sweep paid held credit before its marker's due time"
due_now
WS="$fx/ws" BC="$fx/bc" HOLD_HOURS=0 bash "$fx/repo/tools/batch_pr.sh" --sweep > "$fx/out" 2> "$fx/err" || fail "sweep: $(tail -5 "$fx/err")"
grep -qF "7 proofs/new.lean https://github.com/o/r/pull/7#proofs/new.lean" "$fx/credits.log" || fail "sweep did not credit the held proof: $(cat "$fx/credits.log")"
(( $(wc -l < "$fx/credits.log") == 3 )) && [[ ! -e $fx/comment.json ]] || fail "sweep resent or commented: $(cat "$fx/credits.log")"
git --git-dir="$fx/origin.git" show-ref -q --verify refs/tags/batch-credit/paid/7 || fail "no paid marker once all credit went out"
WS="$fx/ws" BC="$fx/bc" HOLD_HOURS=0 bash "$fx/repo/tools/batch_pr.sh" --sweep > "$fx/out" 2> "$fx/err" || fail "sweep again: $(tail -5 "$fx/err")"
(( $(wc -l < "$fx/credits.log") == 3 )) || fail "a paid batch was swept again: $(cat "$fx/credits.log")"
# 7b. A proof of a statement that reached main less than 48 h earlier by another path (not this batch) is held too.
FRESH=1 setup; run || fail "fresh statement: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/fresh.lean` | merged, credit held until' || fail "a proof of a fresh statement was not held: $(jq -r .body "$fx/comment.json" | head -12)"
! grep -q "proofs/fresh.lean" "$fx/credits.log" || fail "a proof of a fresh statement was credited at once"
grep -q "proofs/s2.lean" "$fx/credits.log" || fail "a proof of an old statement was held"
# 7c. Odd file names are escaped in the report table.
WITH_ODD=1 setup; run || fail "odd name: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '`notes&#64;x\|y.md` | rejected' || fail "odd name not escaped: $(jq -r .body "$fx/comment.json" | grep -i notes)"
setup; run || fail "flagged: $(tail -5 "$fx/err")"
d=$(mktemp -d); git clone -q "file://$fx/origin.git" "$d/c"; mkdir -p "$d/c/content"
echo '{"flagged": {"new": {"why": "trivial"}}}' > "$d/c/content/open_review.json"
git -C "$d/c" add -A && git -C "$d/c" commit -qm flag && git -C "$d/c" push -q origin main; rm -rf "$d"
due_now
WS="$fx/ws" BC="$fx/bc" HOLD_HOURS=0 bash "$fx/repo/tools/batch_pr.sh" --sweep > "$fx/out" 2> "$fx/err" || fail "sweep flagged: $(tail -5 "$fx/err")"
! grep -q "proofs/new.lean" "$fx/credits.log" || fail "a proof of a flagged statement was credited"
grep -qF 'withheld: statements/new.lean is flagged' "$fx/out" || fail "flagged not reported in the sweep log"
CREDIT_ONLY=1 run || fail "credit-only: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '| `proofs/new.lean` | held until' || fail "credit-only report"

# 8. The pull request changes while it is checked: nothing lands, it stays open for a retry.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rc=0
MOVE_HEAD_ON=proofs/s2.lean run || rc=$?
[[ $rc != 0 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/closed ]] || fail "moved head: rc $rc"
jq -r .body "$fx/comment.json" | grep -qF 'changed while it was checked' || fail "moved head report"
# 8b. In the loop a moved head is tried again without a comment; the third time the batch is closed.
for k in 1 2 3; do
  setup; rm -f "$fx/comment.json"; rc=0
  BATCH_MOVED_DIR="$fx/moved" MOVE_HEAD_ON=proofs/s2.lean run || rc=$?
  if (( k < 3 )); then [[ $rc != 0 && ! -e $fx/comment.json && ! -e $fx/closed ]] || fail "moved head $k: commented or closed (rc $rc)"; fi
done
jq -r .body "$fx/comment.json" | grep -qF 'changed three times' && [[ -e $fx/closed ]] || fail "moved head 3: not closed"
rm -rf "$fx/moved"

# 9. GitHub refuses the push: nothing lands, it stays open for a retry.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '#!/bin/sh\nexit 1\n' > "$fx/origin.git/hooks/pre-receive"; chmod +x "$fx/origin.git/hooks/pre-receive"
sleep() { :; }; export -f sleep; rc=0
run || rc=$?
unset -f sleep
[[ $rc != 0 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/closed ]] || fail "refused push: rc $rc"
jq -r .body "$fx/comment.json" | grep -qF 'refused the push' || fail "refused push report"
# 10. A proof of a catalogue problem (statement imported from FormalConjectures, no statements/ file) lands.
WITH_FC=1 setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
FC_IDS=Erdos1 run || fail "catalogue proof: $(tail -5 "$fx/err")"
git --git-dir="$fx/origin.git" diff --name-only "$main0" main | grep -qx proofs/Erdos1.lean || fail "catalogue proof not landed"

# 11. GitHub unreachable when landing: nothing lands, the pull request stays open.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '#!/usr/bin/env bash\nmv "%s/origin.git" "%s/origin.gone"\n' "$fx" "$fx" > "$fx/gone.sh"
sleep() { :; }; export -f sleep; rc=0
MOVE_MAIN_ON=proofs/s2.lean MOVE_MAIN_SCRIPT="$fx/gone.sh" run || rc=$?
unset -f sleep; mv "$fx/origin.gone" "$fx/origin.git"
[[ $rc != 0 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/closed ]] || fail "unreachable: rc $rc"
jq -r .body "$fx/comment.json" | grep -qF 'could not be read' || fail "unreachable report"
# 12. --queue: every open [batch] pull request, each in its own run.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
WS="$fx/ws" BC="$fx/bc" bash "$fx/repo/tools/batch_pr.sh" --queue > "$fx/out" 2> "$fx/err" || fail "queue: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "queue merged nothing"
# 12b. --loop: open batches as they come, each once (a batch left open waits BATCH_RETRY_MINUTES), the sweep first;
# it stops starting batches at its end; two landings are BATCH_PUSH_GAP apart.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/credits.log"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=4 BATCH_IDLE_SLEEP=1 HOLD_HOURS=0 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "loop: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "loop merged nothing"
[[ $(git --git-dir="$fx/origin.git" rev-list --first-parent --count "$main0..main") == 1 ]] || fail "loop landed the batch more than once"
[[ -s $fx/bc.last-push ]] || fail "loop did not record its landing"
# the loop gives each batch its deadline (its end plus BATCH_DEADLINE_AFTER_LOOP): with none after it, no check starts
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=8 BATCH_IDLE_SLEEP=1 BATCH_DEADLINE_AFTER_LOOP=00 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "loop deadline: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] && grep -q '#7: the run reached its time limit before any file was accepted' "$fx/err" ||
  fail "loop deadline not passed: $(tail -3 "$fx/err")"
# another shard's loop leaves batch 7 alone
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=2 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=2 BATCH_SHARD=0 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "loop shard: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "shard 0 of 2 took batch 7"
# BATCH_SWEEP_ALONE=1: shard 0 takes no batch (it sweeps); the others share them modulo BATCH_SHARDS - 1 (7 % 2 = 1:
# shard 2 of 3, never shard 1)
for sh in 0 1; do
  setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
  WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=2 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=3 BATCH_SHARD=$sh BATCH_SWEEP_ALONE=1 \
    bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "sweep-alone shard $sh: $(tail -5 "$fx/err")"
  [[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "sweep-alone: shard $sh of 3 took batch 7"
done
grep -q 'shard 0: credit sweeps only' "$fx/err" && fail "sweep-alone: shard 1 says it only sweeps"
# shard 0 of 7 owns batch 7 (7 % 7 = 0) without it, and takes nothing with it (nor asks for blockers); shard 2 of 7 then
# owns it (7 % 6 = 1: shard 2); one shard alone takes everything, sweep-alone or not
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
echo '{"blockers": [{"pr": 7, "files": 2, "authors": 1}]}' > "$fx/blockers.json"   # (batch 7 holds receipts: a blocker)
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=2 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=7 BATCH_SHARD=0 BATCH_SWEEP_ALONE=1 BATCH_BLOCKERS_FILE="$fx/blockers.json" \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "sweep-alone shard 0 of 7: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "sweep-alone: shard 0 of 7 took batch 7"
grep -q 'shard 0: credit sweeps only' "$fx/err" || fail "sweep-alone: shard 0 does not say it only sweeps"
! grep -q 'blockers first' "$fx/err" || fail "sweep-alone: shard 0 asked for blockers"
# (the same blockers view without sweep-alone: shard 0 of 7 reads it, so the check above is not empty)
setup
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=2 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=7 BATCH_SHARD=0 BATCH_BLOCKERS_FILE="$fx/blockers.json" BATCH_DEADLINE_AFTER_LOOP=00 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "blockers control: $(tail -5 "$fx/err")"
grep -q 'blockers first' "$fx/err" || fail "blockers control: shard 0 of 7 did not read the blockers view: $(tail -3 "$fx/err")"
for sh in "7 2" "1 0"; do
  set -- $sh; setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
  WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=4 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=$1 BATCH_SHARD=$2 BATCH_SWEEP_ALONE=1 HOLD_HOURS=0 \
    bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "sweep-alone shard $2 of $1: $(tail -5 "$fx/err")"
  [[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "sweep-alone: shard $2 of $1 left batch 7: $(tail -5 "$fx/err")"
done
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=4 BATCH_IDLE_SLEEP=1 BATCH_SHARDS=3 BATCH_SHARD=2 BATCH_SWEEP_ALONE=1 HOLD_HOURS=0 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "sweep-alone shard 2: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "sweep-alone: shard 2 of 3 left batch 7: $(tail -5 "$fx/err")"
# Hold the fixture clock until the actual gap sleep. Setup and pre-push work
# can otherwise consume the last two seconds and correctly skip the wait.
setup
(
  export GAP_CLOCK="$fx/gap-clock"
  t0=$(date +%s)
  echo "$t0" > "$GAP_CLOCK"
  echo $(( t0 - 10 )) > "$fx/bc.stamp"
  date() {
    if [[ $* == +%s ]]; then cat "$GAP_CLOCK"; else command date "$@"; fi
  }
  sleep() {
    command sleep "$@" || return 1
    if [[ $* == 2 ]]; then echo $(( $(cat "$GAP_CLOCK") + 2 )) > "$GAP_CLOCK"; fi
  }
  export -f date sleep
  WS="$fx/ws" BC="$fx/bc" BATCH_PUSH_GAP=12 BATCH_PUSH_STAMP="$fx/bc.stamp" bash "$fx/repo/tools/batch_pr.sh" 7 > "$fx/out" 2> "$fx/err" ||
    fail "push gap: $(tail -5 "$fx/err")"
  (( $(command date +%s) - t0 >= 2 && $(cat "$GAP_CLOCK") == t0 + 2 )) &&
    grep -q 'push gap: landing in 2s' "$fx/err" || fail "the push gap was not kept"
  git --git-dir="$fx/origin.git" log -1 --format=%s main | grep -q '^\[batch\]' || fail "batch did not land after the gap"
)
# 12c. The loop lands the batches it checked together: ONE push, each batch's commit on the one before (its head as
# second parent); a file both carry lands from the first only; each is credited and reported as alone.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/comment.8.json"
git -C "$fx/seed" checkout -q -b batch8 main
mkdir -p "$fx/seed/proofs"; echo "eight" > "$fx/seed/statements/eight.lean"; echo "another proof of s2" > "$fx/seed/proofs/s2.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8 && git -C "$fx/seed" push -q "file://$fx/origin.git" "HEAD:refs/pull/8/head"
head8=$(git -C "$fx/seed" rev-parse HEAD)
jq -n --arg h "$head8" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Bob"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Bob\n' > "$fx/search.txt"
# counts the pushes that update main (the credit markers are pushes to refs/tags/batch-credit/*, not to main)
printf '#!/bin/sh\nwhile read -r o n r; do [ "$r" = refs/heads/main ] || continue; c=$(cat "%s/pushes" 2>/dev/null || echo 0); echo $((c + 1)) > "%s/pushes"; done\n' "$fx" "$fx" > "$fx/origin.git/hooks/pre-receive"
chmod +x "$fx/origin.git/hooks/pre-receive"; rm -f "$fx/pushes"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=3 BATCH_IDLE_SLEEP=1 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "group loop: $(tail -5 "$fx/err")"
rm -f "$fx/origin.git/hooks/pre-receive" "$fx/search.txt"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
[[ $(cat "$fx/pushes" 2>/dev/null) == 1 ]] || fail "the group took $(cat "$fx/pushes" 2>/dev/null) pushes: $(tail -5 "$fx/err")"
[[ $(git --git-dir="$fx/origin.git" rev-parse "$tip^2") == "$head8" && $(git --git-dir="$fx/origin.git" rev-parse "$tip^1^2") == "$head" &&
   $(git --git-dir="$fx/origin.git" rev-parse "$tip^1^1") == "$main0" ]] || fail "group chain: $(git --git-dir="$fx/origin.git" log --format='%h %p %s' -3 main) // $(cat "$fx/bc.group.log" 2>/dev/null | tail -5)"
[[ $(git --git-dir="$fx/origin.git" show "$tip:proofs/s2.lean") == "proof of s2" ]] || fail "the second batch's copy of a file replaced the first's"
git --git-dir="$fx/origin.git" cat-file -e "$tip:statements/eight.lean" || fail "the second batch's own file did not land"
jq -r .body "$fx/comment.json" | grep -qF '3 merged in' || fail "group: report of #7"
jq -r .body "$fx/comment.8.json" | grep -qF '`proofs/s2.lean` | rejected | an earlier open batch from another author (#7) has this file' || fail "group: report of #8: $(jq -r .body "$fx/comment.8.json" 2>/dev/null | head -8)"
grep -qF "8 statements/eight.lean https://github.com/o/r/pull/8#statements/eight.lean $tip" "$fx/credits.log" || fail "group: credit of #8: $(cat "$fx/credits.log")"
git -C "$fx/seed" checkout -q batch
# 12d. The group's push fails every time: nothing lands, and neither pull request is closed (not even #8, whose shared
# file was left to #7's copy in the chain that never landed).
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/comment.8.json"
git -C "$fx/seed" checkout -q -b batch8b main
mkdir -p "$fx/seed/proofs"; echo "another proof of s2" > "$fx/seed/proofs/s2.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8b && git -C "$fx/seed" push -q "file://$fx/origin.git" "HEAD:refs/pull/8/head"
head8=$(git -C "$fx/seed" rev-parse HEAD)
jq -n --arg h "$head8" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Alice"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Alice\n' > "$fx/search.txt"
printf '#!/bin/sh\necho "remote: internal error" >&2; exit 1\n' > "$fx/origin.git/hooks/pre-receive"; chmod +x "$fx/origin.git/hooks/pre-receive"
sleep() { :; }; export -f sleep
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=2 BATCH_IDLE_SLEEP=1 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "failed group loop: $(tail -5 "$fx/err")"
unset -f sleep; rm -f "$fx/origin.git/hooks/pre-receive" "$fx/search.txt"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "a failed group changed main"
[[ ! -e $fx/closed ]] || fail "a failed group closed a pull request: $(cat "$fx/closed")"
git -C "$fx/seed" checkout -q batch
# 12d2. A pass ends after BATCH_PASS_MINUTES once it has taken a batch (here at once): its group lands, the queue is
# read again, and the author's second batch (#8, Alice) is taken in the next pass, before a later author's (#9, Bob)
# that the first pass would otherwise have reached first.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/comment.8.json"
git -C "$fx/seed" checkout -q -b batch8c main
echo "eight" > "$fx/seed/statements/eight.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8c && git -C "$fx/seed" push -q "file://$fx/origin.git" "HEAD:refs/pull/8/head"
head8=$(git -C "$fx/seed" rev-parse HEAD)
jq -n --arg h "$head8" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Alice"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Alice\n9 Bob\n' > "$fx/search.txt"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=12 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0 BATCH_PASS_SECONDS=0 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "pass loop: $(tail -5 "$fx/err")"
rm -f "$fx/search.txt"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
git --git-dir="$fx/origin.git" cat-file -e "$tip:statements/eight.lean" || fail "pass: the author's second batch did not land: $(tail -8 "$fx/err")"
git --git-dir="$fx/origin.git" cat-file -e "$tip:statements/new.lean" || fail "pass: the first batch did not land"
grep -q 'pass ended after' "$fx/err" || fail "pass: no pass ended"
l7=$(grep -n '#7 checked' "$fx/err" | head -1 | cut -d: -f1); l8=$(grep -n '#8 checked' "$fx/err" | head -1 | cut -d: -f1)
l9=$(grep -n 'cannot read pull request #9' "$fx/err" | head -1 | cut -d: -f1)
[[ -n $l7 && -n $l8 && -n $l9 ]] && (( l7 < l8 && l8 < l9 )) || fail "pass: order of the batches taken: #7 ${l7:-none}, #8 ${l8:-none}, #9 ${l9:-none}"
# the first pass landed #7 before #8 was taken: two landings, #8's on top of #7's
[[ $(git --git-dir="$fx/origin.git" rev-list --first-parent --count "$main0..main") == 2 &&
   $(git --git-dir="$fx/origin.git" rev-parse "$tip^2") == "$head8" ]] || fail "pass: landings: $(git --git-dir="$fx/origin.git" log --format='%h %s' -3 main)"
git -C "$fx/seed" checkout -q batch
# 12d3. Blockers first (the site's blockers view): #8, which site receipts wait behind, is taken first, still one batch
# per author per pass (Alice's #7 waits for the next pass, after Bob's #9); a number not open is ignored.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
git -C "$fx/seed" checkout -q -b batch8d main
echo "eight" > "$fx/seed/statements/eight.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8d && git -C "$fx/seed" push -q "file://$fx/origin.git" "HEAD:refs/pull/8/head"
head8=$(git -C "$fx/seed" rev-parse HEAD)
jq -n --arg h "$head8" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Alice"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Alice\n9 Bob\n' > "$fx/search.txt"
echo '{"blockers": [{"pr": 8, "files": 12, "authors": 3}, {"pr": 4242, "files": 3, "authors": 1}, {"pr": "x", "files": 1}]}' > "$fx/blockers.json"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=20 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0 BATCH_PASS_SECONDS=600 BATCH_BLOCKERS_FILE="$fx/blockers.json" \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "blockers loop: $(tail -5 "$fx/err")"
grep -q 'blockers first: 1 open batches hold site receipts (2 listed by the site; at most 4 a pass)' "$fx/err" || fail "blockers: $(grep -m2 blockers "$fx/err")"
l7=$(grep -n '#7 checked' "$fx/err" | head -1 | cut -d: -f1); l8=$(grep -n '#8 checked' "$fx/err" | head -1 | cut -d: -f1)
l9=$(grep -n 'cannot read pull request #9' "$fx/err" | head -1 | cut -d: -f1)
[[ -n $l7 && -n $l8 && -n $l9 ]] && (( l8 < l9 && l9 < l7 )) || fail "blockers: order of the batches taken: #8 ${l8:-none}, #9 ${l9:-none}, #7 ${l7:-none}"
(( $(grep -c '#8 checked' "$fx/err") == 1 )) || fail "blockers: #8 taken again"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
git --git-dir="$fx/origin.git" cat-file -e "$tip:statements/eight.lean" && git --git-dir="$fx/origin.git" cat-file -e "$tip:statements/new.lean" ||
  fail "blockers: not both landed: $(tail -6 "$fx/err")"
# a blocker that runs past the whole pass does not end it before one batch in the order as before is taken (#9, Bob)
setup; git -C "$fx/seed" checkout -q -B batch8d main
echo "eight" > "$fx/seed/statements/eight.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8d && git -C "$fx/seed" push -q -f "file://$fx/origin.git" "HEAD:refs/pull/8/head"
jq -n --arg h "$(git -C "$fx/seed" rev-parse HEAD)" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Alice"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Alice\n9 Bob\n' > "$fx/search.txt"
printf '#!/usr/bin/env bash\n[[ $(git -C "$WS" diff --name-only "$4^" "$4") == statements/eight.lean ]] && sleep 4\nexec bash %q "$@"\n' "$fx/check.sh" > "$fx/slow8.sh"
CHECK="$fx/slow8.sh" WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=8 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0 BATCH_PASS_SECONDS=2 BATCH_BLOCKERS_SHARE=100 \
  BATCH_BLOCKERS_FILE="$fx/blockers.json" bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "blockers overrun: $(tail -5 "$fx/err")"
l8=$(grep -n '#8 checked' "$fx/err" | head -1 | cut -d: -f1 || true); l9=$(grep -n 'cannot read pull request #9' "$fx/err" | head -1 | cut -d: -f1 || true)
le=$(grep -n 'pass ended after' "$fx/err" | head -1 | cut -d: -f1 || true)
[[ -n $l8 && -n $l9 ]] && (( l8 < l9 )) && { [[ -z $le ]] || (( l9 < le )); } ||
  fail "blockers overrun: #8 ${l8:-none}, #9 ${l9:-none}, pass end ${le:-none}"
# the cap (BATCH_BLOCKERS_PER_PASS=0), and no share of the pass (BATCH_BLOCKERS_SHARE=0): no blocker goes first, the
# order as before (#7 first)
for lim in BATCH_BLOCKERS_PER_PASS=0 BATCH_BLOCKERS_SHARE=0; do
setup; git -C "$fx/seed" checkout -q -B batch8d main
echo "eight" > "$fx/seed/statements/eight.lean"
git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm batch8d && git -C "$fx/seed" push -q -f "file://$fx/origin.git" "HEAD:refs/pull/8/head"
jq -n --arg h "$(git -C "$fx/seed" rev-parse HEAD)" '{number: 8, state: "open", title: "[batch] eight", user: {login: "Alice"}, base: {ref: "main"}, head: {sha: $h}, html_url: "https://github.com/o/r/pull/8", created_at: "2026-12-01T00:00:00Z", body: ""}' > "$fx/pr8.json"
printf '7 Alice\n8 Alice\n9 Bob\n' > "$fx/search.txt"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=4 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0 BATCH_BLOCKERS_FILE="$fx/blockers.json" \
  env "$lim" bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "blockers cap ($lim): $(tail -5 "$fx/err")"
l7=$(grep -n '#7 checked' "$fx/err" | head -1 | cut -d: -f1 || true); l8=$(grep -n '#8 checked' "$fx/err" | head -1 | cut -d: -f1 || true)
[[ -n $l7 ]] && { [[ -z $l8 ]] || (( l7 < l8 )); } || fail "blockers cap ($lim): #7 ${l7:-none}, #8 ${l8:-none}"
done
# unreadable view: the order as before
setup; printf '7 Alice\n' > "$fx/search.txt"; echo 'not json' > "$fx/blockers.json"
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=3 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0 BATCH_BLOCKERS_FILE="$fx/blockers.json" \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "blockers unreadable: $(tail -5 "$fx/err")"
grep -q '#7 checked' "$fx/err" && ! grep -q 'blockers first' "$fx/err" || fail "blockers unreadable: $(grep -E 'blockers|#7' "$fx/err" | head -3)"
rm -f "$fx/search.txt" "$fx/blockers.json"
git -C "$fx/seed" checkout -q batch
# 12e. Filing order with single pull requests: an earlier open one from another author keeps its problem's file out of
# the batch; the same author's, or a later one, does not; without the site's list nothing is checked (tried later).
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
echo '{"asOf": "2099-01-01T00:00:00Z", "earliest": {"proofs/s2.lean": {"pr": 5, "by": "Carol"}, "proofs/orphan.lean": {"pr": 9, "by": "Dan"}}}' > "$fx/order.json"
run || fail "filing order: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | rejected | an earlier open pull request from another author (#5)' || fail "filing order: s2 not held back: $(jq -r .body "$fx/comment.json" | head -12)"
jq -r .body "$fx/comment.json" | grep -qF '`statements/new.lean` | merged' || fail "filing order: a file nobody else has was held back"
! git --git-dir="$fx/origin.git" cat-file -e "$(git --git-dir="$fx/origin.git" rev-parse main):proofs/s2.lean" 2>/dev/null || fail "filing order: s2 landed"
echo '{"asOf": "2099-01-01T00:00:00Z", "earliest": {}}' > "$fx/order.json"
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rc=0
BATCH_ORDER_FILE="$fx/no-such-file" run || rc=$?
[[ $rc == 4 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/comment.json ]] || fail "filing order unreadable: rc $rc"
echo '{"asOf": "2026-11-30T00:00:00Z", "earliest": {}}' > "$fx/stale.json"; rc=0
BATCH_ORDER_FILE="$fx/stale.json" run || rc=$?
[[ $rc == 4 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "a list older than the batch was trusted: rc $rc"
# listedFrom: a list whose listing began after the batch was opened is enough (no 30-minute wait); one that began
# before it is not, however recent
echo '{"asOf": "2026-12-01T00:10:00Z", "listedFrom": "2026-12-01T00:05:00Z", "earliest": {}}' > "$fx/listed.json"; rc=0
BATCH_ORDER_FILE="$fx/listed.json" run || rc=$?
[[ $rc == 0 && $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "a list whose listing began after the batch was refused: rc $rc"
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
for began in 2026-11-30T23:00:00Z 2026-12-01T00:00:00Z; do   # before the batch was opened, and the same second
  echo "{\"asOf\": \"2099-01-01T00:00:00Z\", \"listedFrom\": \"$began\", \"earliest\": {}}" > "$fx/listed.json"; rc=0
  BATCH_ORDER_FILE="$fx/listed.json" run || rc=$?
  [[ $rc == 4 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "a list whose listing began at $began was trusted: rc $rc"
done
# 12e2. An open batch whose head GitHub does not have (#9 here) is left out of the map; the others land.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '7 Alice\n9 Bob\n' > "$fx/search.txt"
run || fail "a missing head blocked the map: $(tail -5 "$fx/err")"
rm -f "$fx/search.txt"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" ]] || fail "nothing landed with a missing open head"
grep -q 'open batches with no head on GitHub' "$fx/err" || fail "the missing head was not reported"
# 12e3. Filing order with the site's receipts: an earlier receipt from another author keeps its file out of the batch.
setup
echo '{"earliest": {"proofs/s2.lean": {"seq": 9, "handle": "zoe", "receivedAt": "2026-11-30T00:00:00.000Z"}, "statements/new.lean": {"seq": 10, "handle": "zoe", "receivedAt": "2026-12-02T00:00:00.000Z"}}}' > "$fx/receipts.json"
run || fail "receipt order: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | rejected | an earlier submission received by the site (receipt 9)' || fail "an earlier receipt did not go first"
jq -r .body "$fx/comment.json" | grep -qF '`statements/new.lean` | merged' || fail "a later receipt held a batch file back"
# 12e4. The site's live switch off (a rollback): its queued receipts hold nothing back.
setup
echo '{"enabled": true, "live": false, "earliest": {"proofs/s2.lean": {"seq": 9, "handle": "zoe", "receivedAt": "2026-11-30T00:00:00.000Z"}}}' > "$fx/receipts.json"
run || fail "receipts while not live: $(tail -5 "$fx/err")"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | merged' || fail "a receipt held a batch file back while the site is not live"
echo '{"earliest": {}}' > "$fx/receipts.json"
# 12f. Review flags that cannot be read: nothing lands, nothing is closed (never read as "nothing flagged").
setup
d=$(mktemp -d); git clone -q "file://$fx/origin.git" "$d/c"; mkdir -p "$d/c/content"
echo '{"flagged": ' > "$d/c/content/open_review.json"
git -C "$d/c" add -A && git -C "$d/c" commit -qm "broken flags" && git -C "$d/c" push -q origin main; rm -rf "$d"
main0=$(git --git-dir="$fx/origin.git" rev-parse main)
sleep() { :; }; export -f sleep; rc=0
run || rc=$?
unset -f sleep
[[ $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/closed ]] || fail "unreadable flags: something landed or was closed (rc $rc)"
# 13. A proof of a statement already flagged on main is not merged (as the merger holds it).
setup
d=$(mktemp -d); git clone -q "file://$fx/origin.git" "$d/c"; mkdir -p "$d/c/content"
echo '{"flagged": {"s2": {"why": "mis-stated"}}}' > "$d/c/content/open_review.json"
git -C "$d/c" add -A && git -C "$d/c" commit -qm flag && git -C "$d/c" push -q origin main; rm -rf "$d"
run || fail "flagged on main: $(tail -5 "$fx/err")"
tip=$(git --git-dir="$fx/origin.git" rev-parse main)
! git --git-dir="$fx/origin.git" diff --name-only "$tip^1" "$tip" | grep -qx proofs/s2.lean || fail "proof of a flagged statement merged"
jq -r .body "$fx/comment.json" | grep -qF '`proofs/s2.lean` | rejected | its statement is flagged' || fail "flagged reason"

# 14. A dry-run sweep sends no credit.
setup; run || fail "dry sweep setup: $(tail -5 "$fx/err")"
rm -f "$fx/credits.log"
WS="$fx/ws" BC="$fx/bc" HOLD_HOURS=0 DRY_RUN=1 bash "$fx/repo/tools/batch_pr.sh" --sweep > "$fx/out" 2> "$fx/err" || fail "dry sweep: $(tail -5 "$fx/err")"
[[ ! -e $fx/credits.log ]] || fail "a dry-run sweep sent credit: $(cat "$fx/credits.log")"
# 15. Another push lands first twice (main moves every minute or two in production): the batch lands on the third try.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '#!/bin/sh\ngrep -q " refs/heads/main$" || exit 0   # only pushes to main race (not the credit markers)\nn=$(cat "%s/races" 2>/dev/null || echo 0); echo $((n + 1)) > "%s/races"\n[ "$n" -ge 2 ] && exit 0\necho "cannot lock ref refs/heads/main: is at 1111 but expected 2222" >&2; exit 1\n' "$fx" "$fx" > "$fx/origin.git/hooks/pre-receive"
chmod +x "$fx/origin.git/hooks/pre-receive"; rm -f "$fx/races"
sleep() { :; }; export -f sleep
run || fail "race: $(tail -5 "$fx/err")"
unset -f sleep; rm -f "$fx/origin.git/hooks/pre-receive"
[[ $(git --git-dir="$fx/origin.git" rev-parse main) != "$main0" && $(cat "$fx/races") == 3 ]] || fail "race: races $(cat "$fx/races" 2>/dev/null)"
grep -q 'push 1 refused' "$fx/err" && grep -q 'push 2 refused' "$fx/err" || fail "race not logged"
# 16. The head moves between landing attempts: nothing lands and the pull request stays open.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '#!/bin/sh\necho "cannot lock ref refs/heads/main: is at 1111 but expected 2222" >&2; exit 1\n' > "$fx/origin.git/hooks/pre-receive"
chmod +x "$fx/origin.git/hooks/pre-receive"
# The contributor pushes while the batch job waits between attempts (a hook may not move refs during a push).
eval "sleep() { git --git-dir='$fx/origin.git' update-ref refs/pull/7/head \$(git --git-dir='$fx/origin.git' rev-parse main); }"
export -f sleep; rc=0
run || rc=$?
unset -f sleep; rm -f "$fx/origin.git/hooks/pre-receive"
[[ $rc != 0 && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" && ! -e $fx/closed ]] || fail "head moved between attempts: rc $rc"
jq -r .body "$fx/comment.json" | grep -qF 'changed while it was checked' || fail "moved-between-attempts report"
# 17. The loop and the site's queue: site_batch.sh gets a deadline after the loop's end (so it reports before the job is
# killed), and receipt numbers reused (its exit 5) are an error annotation on the run. The site's index of main
# (--main-sync, full loads) runs in the background: one that stalls never holds the claims (nor the loop's end).
setup
cat > "$fx/repo/tools/site_batch.sh" <<EOF
#!/usr/bin/env bash
[[ \${1:-} == --sweep ]] && exit 0
[[ \${1:-} == --main-sync ]] && { echo "\${SITE_DEADLINE:-none}" > "$fx/site-main-deadline"; echo \$\$ > "$fx/site-main-pid"; exec sleep 60; }
[[ -e $fx/site-claim-start ]] || date +%s > "$fx/site-claim-start"
echo "\${SITE_DEADLINE:-none}" > "$fx/site-deadline"
echo "\${BATCH_MAP_SECONDS:-none} \${BATCH_MAP_DIFF_SECONDS:-none}" > "$fx/site-map-budget"
echo "the site's receipt numbers are reused (its database restored?): receipt 3 landed on main as x; nothing lands until it is put right" >&2
exit 5
EOF
t0=$(date +%s); : > "$fx/search.txt"   # (no open batch: the loop goes straight to the site's queue)
WS="$fx/ws" BC="$fx/bc" BATCH_LOOP_SECONDS=3 BATCH_IDLE_SLEEP=1 bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || fail "loop with a halted site queue: $(tail -5 "$fx/err")"
t1=$(date +%s)
rm -f "$fx/search.txt"
# (a --main-sync that stalls, sleep 60: the claim came at once, the loop ended on time; the stalled one still runs alone)
c=$(cat "$fx/site-claim-start" 2>/dev/null)
[[ $c =~ ^[0-9]+$ ]] && (( c - t0 <= 3 && t1 - t0 <= 15 )) || fail "a stalled --main-sync held the loop: claim at +$(( ${c:-0} - t0 ))s, loop $(( t1 - t0 ))s"
p=$(cat "$fx/site-main-pid" 2>/dev/null); [[ $p =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null || fail "--main-sync was not run in the background"
[[ $p =~ ^[0-9]+$ ]] && kill "$p" 2>/dev/null
grep -q '^::error title=Site queue halted::site_batch.sh: .*receipt numbers are reused' "$fx/out" || fail "no error annotation for a halted site queue: $(cat "$fx/out")"
d=$(cat "$fx/site-deadline" 2>/dev/null)
[[ $d =~ ^[0-9]+$ ]] && (( d - t0 >= 4200 && d - t0 <= 4300 )) || fail "site_batch.sh's deadline: $d (loop started $t0)"
# (the site's index of main, full loads included, with the sweeps: within the loop, never past its end)
d=$(cat "$fx/site-main-deadline" 2>/dev/null)
[[ $d =~ ^[0-9]+$ ]] && (( d - t0 >= 0 && d - t0 <= 100 )) || fail "site_batch.sh --main-sync's deadline: $d (loop started $t0)"
# (the site claim's map of the open batches: a short budget, the pass's own map having just read what it could)
[[ $(cat "$fx/site-map-budget" 2>/dev/null) == "60 60" ]] || fail "site_batch.sh's map budget in the loop: $(cat "$fx/site-map-budget" 2>/dev/null)"
rm -f "$fx/repo/tools/site_batch.sh"

# 18. SITE_NO_LOCAL_LEAN=1 (a rented runner: no pull request's Lean, ever): a pull request's run and --queue refuse
# (exit 9) before anything is read, checked, commented or landed; the loop checks no batch (its passes and sweeps go on);
# credit (CREDIT_ONLY) is not a check and still runs. The checker is never called.
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main)
printf '%s\n' '#!/usr/bin/env bash' "echo called >> '$fx/nolocal-calls'" 'echo {\"verdict\":\"accepted\"}' > "$fx/check-nl.sh"
rc=0; CHECK="$fx/check-nl.sh" SITE_NO_LOCAL_LEAN=1 run || rc=$?
(( rc == 9 )) && grep -q "#7: SITE_NO_LOCAL_LEAN=1: \[batch\] pull requests are checked with Lean on the runner" "$fx/err" || fail "no local, a pull request: exit $rc: $(tail -2 "$fx/err")"
rc=0; WS="$fx/ws" BC="$fx/bc" CHECK="$fx/check-nl.sh" SITE_NO_LOCAL_LEAN=1 bash "$fx/repo/tools/batch_pr.sh" --queue > "$fx/out" 2> "$fx/err" || rc=$?
(( rc == 9 )) || fail "no local, --queue: exit $rc"
rc=0; WS="$fx/ws" BC="$fx/bc" CHECK="$fx/check-nl.sh" SITE_NO_LOCAL_LEAN=1 BATCH_LOOP_SECONDS=3 BATCH_IDLE_SLEEP=1 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || rc=$?
(( rc == 0 )) && grep -q "no batch checked in this pass" "$fx/err" || fail "no local, the loop: exit $rc: $(tail -3 "$fx/err")"
[[ ! -e $fx/nolocal-calls && ! -e $fx/comment.json && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "no local: a batch was checked, commented or landed"
rc=0; CHECK="$fx/check-nl.sh" SITE_NO_LOCAL_LEAN=0 run || rc=$?
[[ -s $fx/nolocal-calls ]] || fail "SITE_NO_LOCAL_LEAN=0: the batch not checked (exit $rc)"
# 18b. OMA_NO_LOCAL_CHECKS=1 (the runner's own switch, from its environment) implies it, even with SITE_NO_LOCAL_LEAN=0
# or unset: the same refusals, the checker never called; 0: as before
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/nolocal-calls"
for v in "SITE_NO_LOCAL_LEAN=0" "-u SITE_NO_LOCAL_LEAN"; do
  rc=0
  # shellcheck disable=SC2086  # (word-split on purpose)
  env $v OMA_NO_LOCAL_CHECKS=1 CHECK="$fx/check-nl.sh" WS="$fx/ws" BC="$fx/bc" LANES=2 bash "$fx/repo/tools/batch_pr.sh" 7 > "$fx/out" 2> "$fx/err" || rc=$?
  (( rc == 9 )) && grep -q "#7: SITE_NO_LOCAL_LEAN=1 (OMA_NO_LOCAL_CHECKS=1): \[batch\] pull requests are checked with Lean" "$fx/err" || fail "OMA_NO_LOCAL_CHECKS=1 ($v), a pull request: exit $rc: $(tail -2 "$fx/err")"
done
rc=0; WS="$fx/ws" BC="$fx/bc" CHECK="$fx/check-nl.sh" OMA_NO_LOCAL_CHECKS=1 bash "$fx/repo/tools/batch_pr.sh" --queue > "$fx/out" 2> "$fx/err" || rc=$?
(( rc == 9 )) || fail "OMA_NO_LOCAL_CHECKS=1, --queue: exit $rc"
rc=0; WS="$fx/ws" BC="$fx/bc" CHECK="$fx/check-nl.sh" OMA_NO_LOCAL_CHECKS=1 SITE_NO_LOCAL_LEAN=0 BATCH_LOOP_SECONDS=3 BATCH_IDLE_SLEEP=1 \
  bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/out" 2> "$fx/err" || rc=$?
(( rc == 0 )) && grep -q "no batch checked in this pass" "$fx/err" || fail "OMA_NO_LOCAL_CHECKS=1, the loop: exit $rc: $(tail -3 "$fx/err")"
[[ ! -e $fx/nolocal-calls && ! -e $fx/comment.json && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] || fail "OMA_NO_LOCAL_CHECKS=1: a batch was checked, commented or landed"
rc=0; CHECK="$fx/check-nl.sh" OMA_NO_LOCAL_CHECKS=0 run || rc=$?
[[ -s $fx/nolocal-calls ]] || fail "OMA_NO_LOCAL_CHECKS=0: the batch not checked (exit $rc)"
# 18c. Main's batch deadline (#217929: BATCH_PR_DEADLINE, as the loop passes it with BATCH_DEFER=1 to one batch, and the
# checks again alone in BATCH_ALONE_SECONDS) runs Lean only through check_one: under either switch that run refuses
# (exit 9) before any check, first or alone; the checker is never called, nothing commented or landed. The checker here
# faults on proofs/s2.lean's first check (FAULT_ONCE), so the run would reach the check again alone: the control, with
# both switches off, does (first check, then again alone), so the refusal is what stops it
printf '%s\n' '#!/usr/bin/env bash' "echo called >> '$fx/nolocal-calls'" 'f=$(git -C "$WS" diff --name-only "$4^" "$4")' \
  'if [[ $f == "${FAULT_ONCE:-}" && ! -e $BC/fault-once ]]; then touch "$BC/fault-once"; echo "{\"verdict\":\"fault\",\"reason\":\"simulated\"}"; exit 0; fi' \
  'echo {\"verdict\":\"accepted\"}' > "$fx/check-nl-fault.sh"
setup; main0=$(git --git-dir="$fx/origin.git" rev-parse main); rm -f "$fx/nolocal-calls"
for v in "SITE_NO_LOCAL_LEAN=1" "OMA_NO_LOCAL_CHECKS=1"; do
  rc=0
  # shellcheck disable=SC2086  # (word-split on purpose)
  env $v BATCH_DEFER=1 BATCH_PR_DEADLINE=$(( $(date +%s) + 86400 )) BATCH_ALONE_SECONDS=1800 FAULT_ONCE=proofs/s2.lean \
    CHECK="$fx/check-nl-fault.sh" WS="$fx/ws" BC="$fx/bc" LANES=2 bash "$fx/repo/tools/batch_pr.sh" 7 > "$fx/out" 2> "$fx/err" || rc=$?
  (( rc == 9 )) && grep -q "#7: SITE_NO_LOCAL_LEAN=1.*: \[batch\] pull requests are checked with Lean" "$fx/err" || fail "deadline run, $v: exit $rc: $(tail -2 "$fx/err")"
done
[[ ! -e $fx/nolocal-calls && ! -e $fx/comment.json && ! -e $fx/bc/fault-once && $(git --git-dir="$fx/origin.git" rev-parse main) == "$main0" ]] ||
  fail "deadline run under the switch: a batch was checked, commented or landed"
rc=0; SITE_NO_LOCAL_LEAN=0 OMA_NO_LOCAL_CHECKS=0 BATCH_DEFER=1 BATCH_PR_DEADLINE=$(( $(date +%s) + 86400 )) BATCH_ALONE_SECONDS=1800 FAULT_ONCE=proofs/s2.lean \
  CHECK="$fx/check-nl-fault.sh" WS="$fx/ws" BC="$fx/bc" LANES=2 bash "$fx/repo/tools/batch_pr.sh" 7 > "$fx/out" 2> "$fx/err" || rc=$?
[[ -e $fx/bc/fault-once ]] && grep -q 'proofs/s2.lean: again, alone' "$fx/err" && grep -qE ' proofs/s2.lean: accepted' "$fx/err" ||
  fail "deadline run, the control (switches off): the fault not checked again alone: exit $rc: $(grep 'proofs/s2.lean' "$fx/err" | tail -3)"

echo "batch pull requests: all checks passed"
