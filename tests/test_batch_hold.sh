#!/usr/bin/env bash
# The real batch worker, a disposable Git remote and fictional host observations.
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file GH_TOKEN="" GITHUB_TOKEN=""
source <(sed '/^due_now()/,$d' "$(dirname "$0")/test_batch_pr.sh")
setup
export FX="$fx" BATCH_RETRY_HOLD=1 GITHUB_RUN_ID=123
git -C "$fx/seed" checkout -q -b fixture main
advance() {
  mkdir -p "$fx/seed/proofs"
  echo "$1" > "$fx/seed/proofs/s2.lean"
  git -C "$fx/seed" add -A
  git -C "$fx/seed" commit -qm change
  git -C "$fx/seed" push -q -f "file://$fx/origin.git" HEAD:refs/pull/7/head
  jq --arg h "$(git -C "$fx/seed" rev-parse HEAD)" '.head.sha = $h' "$fx/pr.json" > "$fx/pr2"
  mv "$fx/pr2" "$fx/pr.json"
}
advance first
cp "$here"/tools/{batch_retry,batch_evidence,proof_checkout}.py "$fx/repo/tools/"
sed -i.bak '/^def monitor(check, work):/a\
    return "unknown" if os.getenv("AMBIG") else {"fixture":True}
' "$fx/repo/tools/batch_evidence.py"
cat > "$fx/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *search/issues*) printf '7 Alice\n8 Alice\n' ;;
  *PATCH*) touch "$FX/closed" ;;
  *"/pulls/8"*) cat "$FX/pr8.json" ;;
  *"/pulls/7"*) cat "$FX/pr.json" ;;
  *POST*)
    jq -c '. + {user:{login:"github-actions[bot]"},id:71}' >> "$FX/posts" < "$BC/comment.json"
    [[ -z ${LOST:-} ]] || exit 1
    echo '{"id":71}' ;;
  *comments*) jq -s '[[],.]' "$FX/posts" ;;
  *) exit 1 ;;
esac
STUB
cat > "$CHECK" <<'STUB'
if [[ $3 == 8 ]]; then echo '{"verdict":"accepted"}'; exit; fi
echo "$4" >> "$FX/attempts"
if [[ ${RECOVER:-} == yes || ( ${RECOVER:-} == solo && $(wc -l < "$FX/attempts") -eq 11 ) ]]; then
  echo '{"verdict":"accepted"}'
else
  mkdir -p "$2"; touch "$2/tail"
  echo '{"verdict":"fault","reason":"checker produced no verdict (exit 124)"}'
fi
STUB
check_batch() { rm -rf "$fx/bc"; run || { [[ $? == 11 ]] || { cat "$fx/err"; fail "run"; }; }
  if grep -qE 'Traceback|::error::' "$fx/err"; then cat "$fx/err"; fail "retry error"; fi
}
counts() {
  echo "checks=$(wc -l < "$fx/attempts") comments=$(wc -l < "$fx/posts")"
  [[ $(wc -l < "$fx/attempts") -eq $1 && $(wc -l < "$fx/posts") -eq $2 && ! -e $fx/closed ]] ||
    { cat "$fx/err" "$fx/posts"; fail "expected $1 attempts and $2 posts"; }
}
# A new fault consumed its author's turn. Only a cached hold exits 11.
LOST=1 run || { cat "$fx/err"; fail "new hold refunded its turn"; }
grep -q 'hold comment 71' "$fx/err" || { cat "$fx/err"; fail "lost POST"; }
check_batch
counts 2 1
grep -q 'Automatic checks paused' "$fx/posts"
# A held PR cannot consume the next open PR's author slot.
(
  git -C "$fx/seed" checkout -q -b eight main
  echo eight > "$fx/seed/statements/eight.lean"
  git -C "$fx/seed" add -A && git -C "$fx/seed" commit -qm eight
  git -C "$fx/seed" push -q "file://$fx/origin.git" HEAD:refs/pull/8/head
  git -C "$fx/seed" checkout -q fixture
  jq --arg h "$(git -C "$fx/seed" rev-parse eight)" '.number=8 | .head.sha=$h' "$fx/pr.json" > "$fx/pr8.json"
  export BATCH_BLOCKERS_FIRST=0 SITE_CLAIMS_PER_PASS=0 BATCH_LOOP_SECONDS=7 BATCH_IDLE_SLEEP=1 BATCH_PUSH_GAP=0
  WS="$fx/ws" BC="$fx/group" bash "$fx/repo/tools/batch_pr.sh" --loop > "$fx/loop" 2>&1
  git --git-dir="$fx/origin.git" cat-file -e main:statements/eight.lean || { cat "$fx/loop"; fail sibling; }
)
counts 2 2
check_batch  # unrelated main change
counts 2 2
advance second
AMBIG=1 check_batch
AMBIG=1 check_batch
counts 4 3
tail -1 "$fx/posts" | grep -q 'six hours' || fail "ambiguous exit not cooled down"
BATCH_FC=changed check_batch
counts 6 4
# A fresh head without time for a solo check carries that turn to the next pass.
advance third
BATCH_ALONE_SECONDS=0 check_batch
counts 7 4
check_batch
counts 8 5
BATCH_RECHECK=7 RECOVER=yes check_batch
counts 9 6
tail -1 "$fx/posts" | grep -q '1 merged' || fail "no recovery notice"
# A transient initial fault followed by a valid verdict in the same pass.
advance fourth
RECOVER=solo check_batch
counts 11 7
tail -1 "$fx/posts" | grep -q '1 merged' || fail "no solo recovery"
# A deferred verdict may become unlandable while its group waits. A subsequent
# push must not let the resumed worker close the new revision.
advance fifth
rc=0; BATCH_DEFER=1 RECOVER=yes run || rc=$?
[[ $rc == 10 ]] || fail "deferred acceptance"
echo 'NOTHING_LEFT=1; VERDICT=(rejected); REASON=("landed elsewhere")' > "$fx/bc/land.sh"
advance sixth
rc=0; BATCH_RESUME=1 run || rc=$?
[[ $rc == 1 && ! -e $fx/closed ]] || fail "group closed a newer head"
echo "batch retry hold passed"
