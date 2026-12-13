#!/usr/bin/env bash
# tools/site_lane.sh (batch-pr.yml's "site-<n>" jobs) against a mock site (tests/mock_site.py) and a stub
# tools/site_batch.sh: claims back to back while the queue is long, each with the lane's list of open batches, the loop's
# deadline rule and landing gap; nothing claimed while the queue is short, and the lane stops after a while; a claim
# with nothing to check is followed by the next at once, up to a bound; receipt numbers reused stop the lane with an
# error annotation; why the lane stopped is written to SITE_LANE_END_FILE. The workflow runs each lane as a run of its
# own (input lane, its own concurrency group): the loop's shard 0 starts the lanes, a lane whose time ran out starts its
# next run, and the loop's restart does not count the lanes' runs (the steps' scripts run against a stub gh).
# Run: bash tests/test_site_lane.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fx=$(mktemp -d)
PORT=$((20000 + RANDOM % 20000))
export MOCK_SITE="$fx/site"; mkdir -p "$MOCK_SITE"
python3 -I "$here/tests/mock_site.py" "$PORT" & MOCK=$!
trap 'kill $MOCK 2>/dev/null; rm -rf "$fx"' EXIT
FAILS=0
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
export REPO=o/r OMA_SITE="http://127.0.0.1:$PORT" BATCH_LIST_GAP=0 BATCH_LIST_RETRY_SLEEP=0 BATCH_LIST_SHARE=0   # (each lists by itself, tests/test_open_share.sh covers sharing)
for i in $(seq 1 30); do curl -s -o /dev/null "$OMA_SITE/api/queue" && break; sleep 0.2; done
echo true > "$MOCK_SITE/live"

mkdir -p "$fx/bin" "$fx/repo/tools" "$fx/ws"
cat > "$fx/bin/gh" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" search/issues "* ]]; then echo x >> "$fx/searches"; jq -r "\${!#}" "$fx/search.json"; exit \$?; fi
echo "unexpected gh \$*" >&2; exit 1
EOF
chmod +x "$fx/bin/gh"; export PATH="$fx/bin:$PATH"
# one open batch, opened long ago, listing its file
cat > "$fx/search.json" <<'EOF'
{"total_count": 1, "incomplete_results": false, "items": [{"number": 7, "title": "[batch] 1 files", "user": {"login": "bob"},
 "created_at": "2026-11-01T00:00:00Z", "updated_at": "2026-11-01T00:00:00Z", "body": "| `proofs/x.lean` | x |"}]}
EOF
cp "$here/tools/site_lane.sh" "$here/tools/batch_lib.sh" "$fx/repo/tools/"
# the stub claim: records what it was given, then behaves as $fx/mode says (exit code, landed count)
cat > "$fx/repo/tools/site_batch.sh" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$fx/calls" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$fx/calls"
printf '%s %s %s %s %s\n' "\${SITE_DEADLINE:-none}" "\${SITE_OPEN_QUEUE_AT:-none}" "\${BATCH_PUSH_GAP:-none}" "\${BC}" \
  "\$( [[ -r \${SITE_OPEN_QUEUE:-/none} ]] && cat "\$SITE_OPEN_QUEUE" "\$SITE_OPEN_QUEUE.paths" | tr '\n\t' '  ' )" >> "$fx/given"
read -r rc landed < "$fx/mode"
case \$rc in
  5) echo "the site's receipt numbers are reused (its database restored?): receipt 3 landed on main as x; nothing lands until it is put right" >&2 ;;
  empty) echo "00:00:00 the site's queue is empty" >&2; rc=0 ;;
  9) echo "00:00:00 error: SITE_NO_LOCAL_LEAN=1 (no Lean on this runner) needs the checking server in land mode (...): nothing claimed, nothing checked" >&2 ;;
  forged) echo "00:00:00 statements/x.lean (receipt 1) times: checking server: nothing claimed" >&2
          echo "00:00:00 proofs/y.lean (receipt 2): rejected the site's queue is empty" >&2; rc=0 ;;
  *) echo "00:00:00 claim c1\$n: 4 files, \$landed landed" >&2 ;;
esac
exit \$rc
EOF
lane() { rm -f "$fx/calls" "$fx/given" "$fx/searches" "$fx/why"; RC=0
  WS="$fx/ws" BC="$fx/bc" SITE_LANE_IDLE_SECONDS=1 SITE_LANE_ERROR_SECONDS=0 SITE_LANE_END_FILE="$fx/why" "$@" \
    bash "$fx/repo/tools/site_lane.sh" > "$fx/out" 2> "$fx/err" || RC=$?; }
calls() { cat "$fx/calls" 2>/dev/null || echo 0; }
why() { cat "$fx/why" 2>/dev/null || echo none; }

# 1. A long queue: claims back to back for the lane's time, each with the lane's list of open batches (listed once,
# not for every claim), the deadline after the lane's end (SITE_DEADLINE_AFTER_LOOP) and the landing gap.
echo '{"queued": 12000}' > "$MOCK_SITE/counts.json"; echo "0 2" > "$fx/mode"
t0=$(date +%s)
lane env SITE_LANE_SECONDS=3
(( RC == 0 )) || fail "the lane's exit: $RC ($(tail -3 "$fx/err"))"
(( $(calls) >= 3 )) || fail "claims back to back: $(calls) claims in 3 s"
[[ $(wc -l < "$fx/searches" 2>/dev/null) == 2 ]] || fail "the open batches listed once (two searches: by opening, then updated) for $(calls) claims: $(wc -l < "$fx/searches" 2>/dev/null) searches"
read -r d at gap bc listed < "$fx/given"
[[ $d =~ ^[0-9]+$ ]] && (( d - t0 >= 4200 && d - t0 <= 4210 )) || fail "the claim's deadline: $d (lane started $t0)"
[[ $at =~ ^[0-9]+$ ]] && (( at >= t0 && at <= t0 + 3 )) || fail "the list's time handed to the claim: $at"
[[ $gap == 150 ]] || fail "the landing gap: $gap"
[[ $bc == "$fx/bc.site" ]] || fail "the claim's work directory: $bc"
[[ $listed == *"7 bob 2026-11-01T00:00:00Z"*"proofs/x.lean"* ]] || fail "the list handed to the claim: $listed"
grep -q "site lane: $(calls) claims, $(( 2 * $(calls) )) files landed" "$fx/err" || fail "the lane's summary: $(tail -1 "$fx/err")"
[[ $(why) == time ]] || fail "why the lane stopped, its time out: $(why)"

# 2. A short queue: nothing claimed; the lane looks again, then stops once it has stayed short for the idle limit.
echo '{"queued": 10}' > "$MOCK_SITE/counts.json"
lane env SITE_LANE_SECONDS=30 SITE_LANE_MIN_QUEUED=500 SITE_LANE_IDLE_EXIT_MINUTES=0
(( RC == 0 && $(calls) == 0 )) || fail "a short queue: rc $RC, $(calls) claims"
grep -q "under 500 receipts for 0 minutes (10 now): the lane stops" "$fx/err" || fail "a short queue stops the lane: $(tail -2 "$fx/err")"
[[ $(why) == short ]] || fail "why the lane stopped, a short queue: $(why)"
# the queue's length unreadable (an older site): counted as long
rm -f "$MOCK_SITE/counts.json"
lane env SITE_LANE_SECONDS=2 SITE_LANE_IDLE_EXIT_MINUTES=0
(( $(calls) >= 1 )) || fail "the queue's length unreadable: no claim"
echo '{"queued": 12000}' > "$MOCK_SITE/counts.json"

# 3. Receipt numbers reused (exit 5): an error annotation on the run, and no further claim.
echo "5 0" > "$fx/mode"
lane env SITE_LANE_SECONDS=30
(( RC == 0 && $(calls) == 1 )) || fail "receipt numbers reused: rc $RC, $(calls) claims"
grep -q '^::error title=Site queue halted::site_batch.sh: .*receipt numbers are reused' "$fx/out" || fail "no error annotation: $(cat "$fx/out")"
[[ $(why) == halted ]] || fail "why the lane stopped, receipt numbers reused: $(why)"

# 3b. SITE_NO_LOCAL_LEAN=1 without the checking server in land mode (exit 9): an error annotation, the lane stops
# ("config": not started again by itself).
echo "9 0" > "$fx/mode"
lane env SITE_LANE_SECONDS=30
(( RC == 0 && $(calls) == 1 )) || fail "no local Lean, not land: rc $RC, $(calls) claims"
grep -q '^::error title=Site lane stopped::site_batch.sh: .*SITE_NO_LOCAL_LEAN=1' "$fx/out" || fail "no local Lean: no error annotation: $(cat "$fx/out")"
[[ $(why) == config ]] || fail "why the lane stopped, no local Lean: $(why)"
# 3c. The words the lane reads ("nothing claimed", "the site's queue is empty") count only as a whole line of the claim's
# own: inside another line (a file's text, a server's reason) they do not make the lane pause.
echo "forged 0" > "$fx/mode"
lane env SITE_LANE_SECONDS=2 SITE_LANE_IDLE_SECONDS=30
(( $(calls) >= 2 )) && ! grep -q "nothing to claim now" "$fx/err" || fail "a forged line made the lane pause: $(calls) claims, $(grep 'nothing to claim' "$fx/err")"

# 4. Nothing reached a check (exit 6): the next claim at once, SITE_LANE_EMPTY_CLAIMS in a row, then a pause.
echo "6 0" > "$fx/mode"
lane env SITE_LANE_SECONDS=2 SITE_LANE_EMPTY_CLAIMS=3 SITE_LANE_IDLE_SECONDS=3
(( $(calls) == 3 )) || fail "claims with nothing to check: $(calls) before the pause (want 3)"
grep -q "3 claims in a row with nothing to check" "$fx/err" || fail "the pause after empty claims: $(tail -2 "$fx/err")"
# a queue with nothing claimable: a pause after the claim
echo "empty 0" > "$fx/mode"
lane env SITE_LANE_SECONDS=2 SITE_LANE_IDLE_SECONDS=3
(( $(calls) == 1 )) || fail "an empty claim: $(calls) claims (want 1, then the pause)"
[[ $(why) == time ]] || fail "why the lane stopped after a pause: $(why)"
# without SITE_LANE_END_FILE nothing is written (and the lane is as before)
lane env -u SITE_LANE_END_FILE SITE_LANE_SECONDS=1
(( RC == 0 )) && [[ $(why) == none ]] || fail "no SITE_LANE_END_FILE: rc $RC, $(why)"

# 5. The workflow: each lane is a run of its own (input lane: matrix [lane], group batch-pr-<lane>, named "batch-pr site
# lane <lane>"); the loop's matrix is the six shards; a maintainer's run is one job in the group batch-pr, as before.
mkdir -p "$fx/wf"
python3 -I - "$here/.github/workflows/batch-pr.yml" "$fx/wf" <<'EOF' || fail "batch-pr.yml"
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
assert w["concurrency"] == {"group": "${{ inputs.lane && format('batch-pr-{0}', inputs.lane) || 'batch-pr' }}", "cancel-in-progress": False}, w["concurrency"]
assert w["run-name"] == "${{ inputs.lane && format('batch-pr site lane {0}', inputs.lane) || github.workflow }}", w["run-name"]
assert "lane" in w[True]["workflow_dispatch"]["inputs"]   # "on" reads as True
job = w["jobs"]["batch"]
assert job["env"]["SITE_LANES"] == "site-0 site-1"
m = job["strategy"]["matrix"]["shard"]
assert "inputs.lane && format('[{0}]', toJSON(inputs.lane))" in m and "'[0]'" in m and "'[0, 1, 2, 3, 4, 5]'" in m and "site-" not in m, m
steps = {s.get("name"): s for s in job["steps"]}
names = [s.get("name") or s.get("uses") for s in job["steps"]]
assert names[:5] == ["Rented runner, this repository's main only", "Lean on this runner (SITE_NO_LOCAL_LEAN)", "The site lane asked for", "Start the site lanes", "actions/checkout@v4"], names
# the rented runner's guard: first, only off GitHub-hosted runners (hosted runs unchanged)
guard = steps["Rented runner, this repository's main only"]
assert guard["if"] == "${{ runner.environment != 'github-hosted' }}", guard
assert guard["env"] == {"EVENT": "${{ github.event_name }}", "REF": "${{ github.ref }}", "REPOSITORY": "${{ github.repository }}"}, guard["env"]
# SITE_NO_LOCAL_LEAN: first, from the runner's kind (and the variable); no Lean tree set up with it on
nolocal = steps["Lean on this runner (SITE_NO_LOCAL_LEAN)"]
assert nolocal["id"] == "nolocal" and nolocal["env"]["KIND"] == "${{ runner.environment }}", nolocal
assert nolocal["env"]["CHECKS_HERE"] == "${{ (inputs.pr || inputs.dry_run) && '1' || '' }}", nolocal["env"]
assert "SITE_NO_LOCAL_LEAN" not in steps["Check and land the batch"]["env"]   # (from GITHUB_ENV, never overridden)
lean = [s for s in job["steps"] if s.get("name") == "Pinned formal-conjectures" or "lean-mnt-v1" in str(s.get("with", {}).get("key", "")) or "lean-pinned-v1" in str(s.get("with", {}).get("key", ""))]
assert len(lean) == 3 and all("steps.nolocal.outputs.nolocal != '1'" in s.get("if", "") for s in lean), lean
# (round 12, Antigravity 6) the sandbox (sudo, apt, the AppArmor sysctl, the bwrap self-test) only with Lean here; the
# work directory always, and with SITE_NO_LOCAL_LEAN on without any of those (its script run below)
workdir, sandbox = steps["Work directory"], steps["Sandbox (bubblewrap)"]
assert sandbox["if"] == "${{ steps.nolocal.outputs.nolocal != '1' }}", sandbox
assert all(w in sandbox["run"] for w in ("apt-get install", "kernel.apparmor_restrict_unprivileged_userns", "bwrap --unshare-all")), sandbox["run"]
assert "if" not in workdir and workdir["env"] == {"NOLOCAL": "${{ steps.nolocal.outputs.nolocal }}"}, workdir
assert not any(w in workdir["run"] for w in ("apt", "sysctl", "bwrap")), workdir["run"]
assert names.index("Work directory") + 1 == names.index("Sandbox (bubblewrap)") < names.index("Pinned formal-conjectures"), names
check, start = steps["The site lane asked for"], steps["Start the site lanes"]
assert check["if"] == "${{ inputs.lane }}"
assert start["if"] == "${{ matrix.shard == 0 && !inputs.lane && !inputs.pr && !inputs.dry_run && !inputs.credit_only && !inputs.site_release }}"
assert start["continue-on-error"] is True and start["timeout-minutes"] <= 3
work = steps["Check and land the batch"]
assert work["env"]["SHARD"] == "${{ matrix.shard }}"
run = work["run"]
assert run.index("CREDIT_ONLY == 1") < run.index("$SHARD == site-*") < run.index("BATCH_SHARDS=6"), run
assert 'SITE_LANE_MINUTES=200 SITE_LANE_END_FILE="$RUNNER_TEMP/lane-end" bash tools/site_lane.sh' in run
nxt, again = steps["Start the next loop"], steps["Start this lane again"]
assert "!inputs.lane && !startsWith(format('{0}', matrix.shard), 'site-')" in nxt["if"]
assert "inputs.lane && startsWith(format('{0}', matrix.shard), 'site-')" in again["if"] and "!cancelled()" in again["if"]
assert again["env"]["LANE"] == "${{ matrix.shard }}"
# the step scripts, for the stub gh below
sub = lambda r: r.replace("${{ github.repository }}", "o/r").replace("${{ github.run_id }}", "9")
# the merger (backlog.yml): the same guard, first, with the same script
b = yaml.safe_load(open(sys.argv[1].replace("batch-pr.yml", "backlog.yml")))["jobs"]["merge"]
assert b["steps"][0] == guard, b["steps"][0]
for n, f in ((check, "check"), (start, "start"), (nxt, "next"), (again, "again"), (nolocal, "nolocal"), (guard, "guard"), (workdir, "workdir")):
    assert "${{" not in sub(n["run"]), n["run"]
    open(f"{sys.argv[2]}/{f}.sh", "w").write(sub(n["run"]).replace("/mnt/oma", "${MNT_OMA:?}"))
EOF
# a stub gh: "run list" answers the runs in $fx/runs.json through the step's --jq filter; "workflow run" is recorded
cat > "$fx/bin/gh" <<EOF
#!/usr/bin/env bash
if [[ \$1 == run && \$2 == list ]]; then [[ -r "$fx/runs.json" ]] || exit 1; jq -r "\${!#}" "$fx/runs.json"; exit \$?; fi
if [[ \$1 == workflow && \$2 == run ]]; then echo "\$*" >> "$fx/dispatched"; exit 0; fi
echo "unexpected gh \$*" >&2; exit 1
EOF
runs() { printf '[%s]\n' "$(IFS=,; echo "$*")" > "$fx/runs.json"; }
run() { printf '{"databaseId": %s, "status": "%s", "displayTitle": "%s", "createdAt": "%s"}' "$1" "$2" "$3" "$(date -u +%FT%TZ)"; }
step() { local f=$1; shift; rm -f "$fx/dispatched"; RC=0   # as Actions runs a step: bash -e
  env -u OMA_NO_LOCAL_CHECKS RUNNER_TEMP="$fx/rt" SITE_LANES="site-0 site-1" "$@" bash -e "$fx/wf/$f.sh" > "$fx/out" 2>&1 || RC=$?; }
dispatched() { cat "$fx/dispatched" 2>/dev/null; }
mkdir -p "$fx/rt"
# SITE_NO_LOCAL_LEAN: on unless GitHub-hosted (an unknown kind: on); with it on, the job stops for a pull request's
# run or a dry run, and without the checking server in land mode; it goes on in land mode, the switch in the job's env
nl_step() { : > "$fx/rt/env"; : > "$fx/rt/out"; step nolocal GITHUB_ENV="$fx/rt/env" GITHUB_OUTPUT="$fx/rt/out" "$@"; }
land=(WAVES=1 ACCEPT=land SECOND_TRY=1 URL=https://x KEYS=1 VAR= CHECKS_HERE=)
nl_step "${land[@]}" KIND=github-hosted
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=0' "$fx/rt/env" && grep -qx 'nolocal=0' "$fx/rt/out" || fail "nolocal step, hosted: rc $RC $(cat "$fx/rt/env")"
nl_step "${land[@]}" KIND=self-hosted
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" && grep -qx 'nolocal=1' "$fx/rt/out" || fail "nolocal step, self-hosted, land: rc $RC $(cat "$fx/out")"
nl_step "${land[@]}" KIND=
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" || fail "nolocal step, unknown runner: not on"
nl_step "${land[@]}" KIND=github-hosted VAR=1
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" || fail "nolocal step, the variable: not on"
for bad in ACCEPT=check WAVES=0 URL= KEYS= SECOND_TRY=0 CHECKS_HERE=1; do
  nl_step "${land[@]}" KIND=self-hosted "$bad"
  (( RC == 1 )) && grep -q '^::error title=batch-pr::SITE_NO_LOCAL_LEAN=1' "$fx/out" || fail "nolocal step, self-hosted, $bad: rc $RC $(cat "$fx/out")"
done
nl_step WAVES=0 ACCEPT=check SECOND_TRY=1 URL= KEYS= VAR= CHECKS_HERE=1 KIND=github-hosted
(( RC == 0 )) || fail "nolocal step, hosted, check mode and a pull request: rc $RC"
# (round 12, Antigravity 9) the variable read as the switches: anything but empty or 0 turns it on (true, yes, 2 too)
for v in 1 true yes 2 on; do
  nl_step "${land[@]}" KIND=github-hosted VAR=$v
  (( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" && grep -qx 'nolocal=1' "$fx/rt/out" || fail "nolocal step, the variable '$v': not on ($(cat "$fx/rt/env"))"
done
nl_step "${land[@]}" KIND=github-hosted VAR=0
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=0' "$fx/rt/env" || fail "nolocal step, the variable 0: not off"
# (round 12, Antigravity 6) the work directory: with SITE_NO_LOCAL_LEAN on, no sudo (nor apt, sysctl, bwrap: not in the
# step at all); off, as before (sudo makes /mnt/oma)
mkdir -p "$fx/sbin"; printf '%s\n' '#!/usr/bin/env bash' "echo \"\$*\" >> '$fx/sudo.log'" 'exec "$@"' > "$fx/sbin/sudo"; chmod +x "$fx/sbin/sudo"
for nl in 1 0; do
  rm -rf "${fx:?}/mnt" "$fx/sudo.log"
  step workdir NOLOCAL=$nl MNT_OMA="$fx/mnt/oma" BC="$fx/mnt/oma/batch" PATH="$fx/sbin:$PATH"
  (( RC == 0 )) && [[ -d $fx/mnt/oma/batch && -s $fx/rt/job-start ]] || fail "work directory, nolocal=$nl: rc $RC $(cat "$fx/out")"
  if (( nl )); then [[ ! -e $fx/sudo.log ]] || fail "work directory, nolocal=1: sudo ran: $(cat "$fx/sudo.log")"
  else grep -q '^mkdir -p ' "$fx/sudo.log" || fail "work directory, nolocal=0: no sudo mkdir"; fi
done
# OMA_NO_LOCAL_CHECKS=1, from the runner's own environment (no step sets it): on whatever the runner's kind or the
# variable; land mode forced (SITE_REMOTE_ACCEPT=check is no error), the server itself still required; 0: off
for kind in github-hosted self-hosted; do
  nl_step "${land[@]}" KIND=$kind ACCEPT=check OMA_NO_LOCAL_CHECKS=1
  (( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" && grep -qx 'nolocal=1' "$fx/rt/out" && grep -q 'SITE_REMOTE_ACCEPT=land and SITE_REMOTE_FAULT=defer are forced' "$fx/out" ||
    fail "nolocal step, OMA_NO_LOCAL_CHECKS=1 on $kind: rc $RC $(cat "$fx/out")"
done
nl_step "${land[@]}" KIND=github-hosted OMA_NO_LOCAL_CHECKS=yes
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=1' "$fx/rt/env" || fail "nolocal step, OMA_NO_LOCAL_CHECKS=yes: not on"
nl_step "${land[@]}" KIND=github-hosted OMA_NO_LOCAL_CHECKS=0
(( RC == 0 )) && grep -qx 'SITE_NO_LOCAL_LEAN=0' "$fx/rt/env" || fail "nolocal step, OMA_NO_LOCAL_CHECKS=0: not off"
for bad in WAVES=0 URL= KEYS= SECOND_TRY=0 CHECKS_HERE=1; do
  nl_step "${land[@]}" KIND=github-hosted OMA_NO_LOCAL_CHECKS=1 "$bad"
  (( RC == 1 )) && grep -q '^::error title=batch-pr::SITE_NO_LOCAL_LEAN=1' "$fx/out" || fail "nolocal step, OMA_NO_LOCAL_CHECKS=1, $bad: rc $RC $(cat "$fx/out")"
done
# the rented runner's guard (batch-pr.yml and backlog.yml): this repository's schedule, dispatch or push on main only
for ev in schedule workflow_dispatch push; do
  step guard EVENT=$ev REF=refs/heads/main REPOSITORY=lefttosolve2/open-math-agents
  (( RC == 0 )) || fail "rented guard: $ev on main refused: $(cat "$fx/out")"
done
for bad in "EVENT=pull_request REF=refs/heads/main" "EVENT=pull_request_target REF=refs/heads/main" "EVENT=pull_request REF=refs/pull/7/merge" \
    "EVENT=push REF=refs/heads/dev" "EVENT=workflow_dispatch REF=refs/heads/dev" "EVENT=schedule REF=refs/tags/v1" "EVENT=issue_comment REF=refs/heads/main" \
    "EVENT= REF=refs/heads/main" "EVENT=schedule REF=refs/heads/main REPOSITORY=someone/open-math-agents" "EVENT=schedule REF=refs/heads/main REPOSITORY="; do
  # shellcheck disable=SC2086  # (word-split on purpose: NAME=value pairs)
  step guard REPOSITORY=lefttosolve2/open-math-agents $bad
  (( RC == 1 )) && grep -q '^::error title=Rented runner::' "$fx/out" || fail "rented guard: $bad let through: rc $RC $(cat "$fx/out")"
done
# runs-on: every job of batch-pr.yml GitHub-hosted, the batch job included, whatever the repository variables say (it
# holds main's write access, the site's OIDC token and main's caches); the merger (backlog.yml) too. A rented runner
# (the repository variable RENTED_RUNNER_LABEL) runs only the site lane split's work job, in .github/workflows/rented-lane.yml
# (dispatched only, on the branch rented-lane: never main's cache scope). The expressions evaluated: && and || return an
# operand, as GitHub's do; an empty string is false. Every other job of every workflow (.yml and .yaml, as parsed) runs
# on ubuntu-latest.
python3 -I - "$here/.github/workflows/batch-pr.yml" "$here/.github/workflows/backlog.yml" "$here/.github/workflows/rented-lane.yml" <<'PY' || fail "runs-on"
import json, re, sys, yaml
def ev(expr, inputs, vars):
    e = expr.strip()
    assert e.startswith("${{") and e.endswith("}}"), e
    e = e[3:-2].strip()
    py = e.replace("&&", " and ").replace("||", " or ")
    names = set(re.findall(r"[A-Za-z_][A-Za-z_.]*", re.sub(r"'[^']*'", "", py)))
    assert names <= {"and", "or", "inputs.lane", "vars.RENTED_RUNNER_LABEL", "vars.MERGER_RUNNER_LABEL", "fromJSON", "format", "toJSON"}, names
    py = py.replace("inputs.lane", "I").replace("vars.RENTED_RUNNER_LABEL", "V").replace("vars.MERGER_RUNNER_LABEL", "M")
    fmt = lambda f, *a: re.sub(r"\{(\d+)\}", lambda m: str(a[int(m.group(1))]), f)
    return eval(py, {"I": inputs.get("lane", ""), "V": vars.get("RENTED_RUNNER_LABEL", ""), "M": vars.get("MERGER_RUNNER_LABEL", ""), "fromJSON": json.loads, "toJSON": json.dumps, "format": fmt})
bpj = yaml.safe_load(open(sys.argv[1]))["jobs"]
bl = yaml.safe_load(open(sys.argv[2]))["jobs"]["merge"]["runs-on"]
assert bl == "ubuntu-latest", ("the merger must always be GitHub-hosted", bl)
for job, spec in bpj.items():
    assert spec["runs-on"] == "ubuntu-latest", ("every job of batch-pr.yml GitHub-hosted", job, spec["runs-on"])
lbl = {"RENTED_RUNNER_LABEL": "lts-rented"}
# (the split's work job, rented-lane.yml: the rented label; its own checks: tests/test_site_lane_split.sh)
rl = yaml.safe_load(open(sys.argv[3]))
wj = rl["jobs"]["work"]; sw = wj["runs-on"]
assert ev(sw, {"lane": "site-0"}, lbl) == ["self-hosted", "lts-rented"] and ev(sw, {}, {"RENTED_RUNNER_LABEL": 'a"b'}) == ["self-hosted", 'a"b'], sw   # (quoted: toJSON)
assert ev(sw, {}, {"MERGER_RUNNER_LABEL": "lts-rented"}) == "ubuntu-latest", sw   # (no other variable moves it)
# (and it holds no permission but actions: read (site-claim, from the claim's run), and no secret but the rented
# runner's own key on the checking server, lts-sitelane-1; the run's token only for that download)
assert wj["permissions"] == {"actions": "read"} and rl["permissions"] == {"actions": "read"}, (wj.get("permissions"), rl.get("permissions"))
assert set(re.findall(r"secrets\.([A-Za-z0-9_]+)", json.dumps(wj))) == {"LEANFAST_SITELANE_KEY_ID", "LEANFAST_SITELANE_SECRET"}, re.findall(r"secrets\.\w+", json.dumps(wj))
assert not re.search(r"secrets\[|toJSON\(\s*secrets", json.dumps(wj)), "the work job reads secrets another way"
tok = [s for s in wj["steps"] if "github.token" in json.dumps(s)]
assert len(tok) == 1 and tok[0]["uses"].startswith("actions/download-artifact@") and tok[0]["with"]["github-token"] == "${{ github.token }}", tok
# (dispatched only, on rented-lane)
assert list(rl.get(True, rl.get("on"))) == ["workflow_dispatch"], rl.get(True)
# (its key's secrets are the environment rented-check's: the work job, and no other job of any workflow, names that
# environment or those secrets, nor holds them another way: a workflow-wide env, a reusable workflow's secrets)
assert wj.get("environment") == "rented-check", wj.get("environment")
import glob as _g, os as _o
SL = re.compile(r"LEANFAST_SITELANE_|rented-check")
for w in sorted(_g.glob(_o.path.join(_o.path.dirname(sys.argv[1]), "*.y*ml"))):
    y = yaml.safe_load(open(w))
    top = {k: v for k, v in y.items() if k != "jobs"}
    assert not SL.search(json.dumps(top, default=str)), ("the rented runner's key or environment outside its job", w)
    for job, spec in (y.get("jobs") or {}).items():
        if (_o.path.basename(w), job) == ("rented-lane.yml", "work"):
            continue
        assert not SL.search(json.dumps(spec, default=str)), ("the rented runner's key or environment in another job", w, job)
import glob, os
wd = os.path.dirname(sys.argv[1])
ws = sorted(glob.glob(os.path.join(wd, "*.yml")) + glob.glob(os.path.join(wd, "*.yaml")))
assert len(ws) > 2 and all(a in ws for a in sys.argv[1:4]), ws
for w in ws:
    t = open(w).read()
    if os.path.basename(w) != "rented-lane.yml":
        # (batch-pr.yml reads the variable only as the split's switch, never for a runner)
        assert "vars.RENTED_RUNNER_LABEL" not in t or os.path.basename(w) == "batch-pr.yml", w
        assert not re.search(r"runs-on:.*(self-hosted|vars\.)", t), ("only rented-lane.yml may leave GitHub-hosted runners", w)
    # (every job of every workflow GitHub-hosted, as parsed: a runs-on in any YAML form, a list or a block, included;
    # the one exception rented-lane.yml's work job, checked above)
    for job, spec in (yaml.safe_load(t).get("jobs") or {}).items():
        if (os.path.basename(w), job) != ("rented-lane.yml", "work"):
            assert spec.get("runs-on") == "ubuntu-latest", ("every job but rented-lane.yml's work runs on ubuntu-latest", w, job, spec.get("runs-on"))
PY
# OMA_NO_LOCAL_CHECKS comes from the runner's own environment: no workflow sets, clears or overrides it (no env: key of
# that name at any level, no env: from an expression, no write to GITHUB_ENV, no unset/export/assignment in a step),
# and no tool assigns or unsets it. SITE_NO_LOCAL_LEAN, as the nolocal step sets it: no env: key of it anywhere (a
# step's env would override GITHUB_ENV), and the nolocal step's line the only write of it to GITHUB_ENV. (Round 12,
# Antigravity 8: a write is any step that names GITHUB_ENV and either switch, quoted or not, in any form: echo, printf,
# a heredoc, a group, a variable holding the file's name)
python3 -I - "$here" <<'PY' || fail "OMA_NO_LOCAL_CHECKS or SITE_NO_LOCAL_LEAN overridden somewhere"
import glob, os, re, sys, yaml
root = sys.argv[1]
SW = re.compile(r"OMA_NO_LOCAL_CHECKS|SITE_NO_LOCAL_LEAN")
NOLOCAL_STEP = ("batch-pr.yml", "Lean on this runner (SITE_NO_LOCAL_LEAN)")
NOLOCAL_WRITE = 'echo "nolocal=$on" >> "$GITHUB_OUTPUT"; echo "SITE_NO_LOCAL_LEAN=$on" >> "$GITHUB_ENV"'
setters = re.compile(r"(unset|export|declare|typeset|local|readonly|env\s+-u|env\s+--unset)\b[^\n#]*\bOMA_NO_LOCAL_CHECKS\b|(^|[\s;&|(])OMA_NO_LOCAL_CHECKS=|env\s+(-i|--ignore-environment)\b", re.M)
# (round 13: the name double-quoted, as the first quoted word after the command: strip() would drop it)
qsetters = re.compile(r'(unset|export|declare|typeset|local|readonly|env\s+-u|env\s+--unset)\b[^\n#"]*"OMA_NO_LOCAL_CHECKS\b', re.M)
def lines(text):   # (comment lines left out)
    return [l for l in text.splitlines() if not l.lstrip().startswith("#")]
def strip(text):   # (double-quoted strings left out too: messages may name the switch)
    return "\n".join(re.sub(r'"[^"\n]*"', '""', l) for l in lines(text))
def scan(name, doc):
    bad = []
    def walk(o, step):
        if isinstance(o, dict):
            if "run" in o and isinstance(o["run"], str): step = (name, o.get("name") or o.get("id") or o["run"][:40])
            for k, v in o.items():
                if k == "env" and isinstance(v, dict):
                    bad.extend(f"{name}: env: {key}" for key in v if SW.search(str(key)))
                if k == "env" and isinstance(v, str): bad.append(f"{name}: env from an expression ({v})")
                if k == "run" and isinstance(v, str):
                    code = lines(v)
                    if any("GITHUB_ENV" in l for l in code) and any(SW.search(l) for l in code):
                        writes = [l.strip() for l in code if "GITHUB_ENV" in l]
                        if step != NOLOCAL_STEP or writes != [NOLOCAL_WRITE] or any("OMA_NO_LOCAL_CHECKS" in l for l in writes):
                            bad.append(f"{name}: {step[1]}: GITHUB_ENV and a switch in one step: {writes}")
                    bad.extend(f"{name}: {m.group(0)}" for m in setters.finditer(strip(v)))
                    bad.extend(f"{name}: {m.group(0)}" for m in qsetters.finditer("\n".join(lines(v))))
                walk(v, step)
        elif isinstance(o, list):
            for v in o: walk(v, step)
    walk(doc, None)
    return bad
# the scanner itself, on overrides it must catch (each alone) and on the nolocal step it must let through
step = lambda run, **kw: {"jobs": {"j": {"steps": [dict({"name": "x", "run": run}, **kw)]}}}
caught = [
    step('echo "OMA_NO_LOCAL_CHECKS=0" >> "$GITHUB_ENV"'), step("echo OMA_NO_LOCAL_CHECKS=0 >> $GITHUB_ENV"),
    step("printf 'SITE_NO_LOCAL_LEAN=0\\n' >> \"$GITHUB_ENV\""), step('cat >> "$GITHUB_ENV" <<EOF\nOMA_NO_LOCAL_CHECKS=0\nEOF'),
    step('{\n  echo "SITE_NO_LOCAL_LEAN=0"\n} >> "$GITHUB_ENV"'), step('f=$GITHUB_ENV\necho "OMA_NO_LOCAL_CHECKS=" >> "$f"'),
    step("true", env={"OMA_NO_LOCAL_CHECKS": "0"}), step("true", env={"SITE_NO_LOCAL_LEAN": "0"}),
    {"env": {"OMA_NO_LOCAL_CHECKS": 0}, "jobs": {}}, {"jobs": {"j": {"env": {"SITE_NO_LOCAL_LEAN": ""}, "steps": []}}},
    step("true", env="${{ fromJSON(vars.E) }}"), step("unset OMA_NO_LOCAL_CHECKS"), step("env -u OMA_NO_LOCAL_CHECKS bash x"),
    step('export OMA_NO_LOCAL_CHECKS=0'), step('unset "OMA_NO_LOCAL_CHECKS"'), step("unset 'OMA_NO_LOCAL_CHECKS'"),
    step('export "OMA_NO_LOCAL_CHECKS=0"'), step('declare -x "OMA_NO_LOCAL_CHECKS=0"'), step('env -u "OMA_NO_LOCAL_CHECKS" bash x'),
    step("env --unset=OMA_NO_LOCAL_CHECKS bash x"), step("env --unset OMA_NO_LOCAL_CHECKS bash x"),
    step('env --unset="OMA_NO_LOCAL_CHECKS" bash x'), step("env --ignore-environment bash x"),
    {"jobs": {"j": {"steps": [{"name": NOLOCAL_STEP[1], "run": NOLOCAL_WRITE + '\necho "OMA_NO_LOCAL_CHECKS=0" >> "$GITHUB_ENV"'}]}}},
]
for d in caught:
    assert scan("batch-pr.yml", d), d
ok = {"jobs": {"j": {"steps": [{"name": NOLOCAL_STEP[1], "run": 'oma=0; [[ ${OMA_NO_LOCAL_CHECKS:-0} == 0 ]] || oma=1\n' + NOLOCAL_WRITE + '\necho "SITE_NO_LOCAL_LEAN=1: no Lean"'}]}}}
assert not scan("batch-pr.yml", ok), scan("batch-pr.yml", ok)
assert scan("other.yml", ok)   # (that step's write, in any other workflow: caught)
bad = []
wfs = glob.glob(f"{root}/.github/workflows/*.y*ml") + glob.glob(f"{root}/.github/actions/**/*.y*ml", recursive=True)
assert len(wfs) > 5, wfs
assert f"{root}/.github/workflows/rented-lane.yml" in wfs, "the scan covers rented-lane.yml"
for f in wfs:
    bad += scan(os.path.basename(f), yaml.safe_load(open(f)))
for f in ("batch_pr.sh", "site_batch.sh", "site_batch_remote.sh", "site_split.sh", "site_lane.sh", "batch_lib.sh", "check.sh", "batch_check.sh"):
    t = open(f"{root}/tools/{f}").read()
    bad += [f"{f}: {m.group(0)}" for m in setters.finditer(strip(t))]
    bad += [f"{f}: {m.group(0)}" for m in qsetters.finditer("\n".join(lines(t)))]
    # (the checkers write other variables to GITHUB_ENV, BV_CHANGED, and refuse on the switch: there, a GITHUB_ENV line
    # that names it)
    envl = [l for l in lines(t) if "GITHUB_ENV" in l]
    if any("OMA_NO_LOCAL_CHECKS" in l for l in envl) or f not in ("check.sh", "batch_check.sh") and envl and any("OMA_NO_LOCAL_CHECKS" in l for l in lines(t)):
        bad.append(f"{f}: GITHUB_ENV and OMA_NO_LOCAL_CHECKS")
assert not bad, bad
PY
# the lane asked for: site-0 or site-1 alone
step check LANE=site-1 OTHER=; (( RC == 0 )) || fail "lane site-1 refused: $(cat "$fx/out")"
for bad in site-2 SITE-0 "site-0 site-1" site- ""; do
  step check LANE="$bad" OTHER=; (( RC != 0 )) && grep -q '^::error' "$fx/out" || fail "lane '$bad' accepted: $(cat "$fx/out")"
done
step check LANE=site-0 OTHER=1; (( RC != 0 )) || fail "a lane with a pull request's number accepted"
# shard 0 starts the lanes that have no run queued or running (completed runs and the loop's own runs do not count)
runs "$(run 1 in_progress 'batch-pr site lane site-1')" "$(run 2 completed 'batch-pr site lane site-0')" "$(run 3 in_progress batch-pr)"
step start
(( RC == 0 )) && [[ $(dispatched) == "workflow run batch-pr.yml -R o/r --ref main -f lane=site-0" ]] || fail "lanes started: rc $RC, $(dispatched) ($(cat "$fx/out"))"
runs "$(run 1 queued 'batch-pr site lane site-1')" "$(run 2 pending 'batch-pr site lane site-0')"
step start; (( RC == 0 )) && [[ -z $(dispatched) ]] || fail "lanes already queued started again: $(dispatched)"
rm -f "$fx/runs.json"   # the runs cannot be listed: nothing started, and the shard goes on
step start; (( RC == 0 )) && [[ -z $(dispatched) ]] || fail "the runs unreadable: rc $RC, $(dispatched)"
# the loop's restart does not count the lanes' runs (a lane may run for hours beside the loop)
echo $(( $(date +%s) - 3600 )) > "$fx/rt/work-start"; date +%s > "$fx/rt/job-start"
runs "$(run 9 in_progress batch-pr)" "$(run 1 in_progress 'batch-pr site lane site-0')" "$(run 2 pending 'batch-pr site lane site-1')"
step next PR=
(( RC == 0 )) && [[ $(dispatched) == "workflow run batch-pr.yml -R o/r --ref main" ]] || fail "the loop not restarted beside a lane: $(dispatched) ($(cat "$fx/out"))"
runs "$(run 9 in_progress batch-pr)" "$(run 1 in_progress 'batch-pr site lane site-0')" "$(run 4 queued batch-pr)"
step next PR=; (( RC == 0 )) && [[ -z $(dispatched) ]] || fail "the loop restarted while another loop run is queued: $(dispatched)"
# a lane whose time ran out starts its next run, unless one of the same lane is queued or running
echo time > "$fx/rt/lane-end"
runs "$(run 9 in_progress 'batch-pr site lane site-0')" "$(run 1 in_progress 'batch-pr site lane site-1')" "$(run 3 queued batch-pr)"
step again LANE=site-0
(( RC == 0 )) && [[ $(dispatched) == "workflow run batch-pr.yml -R o/r --ref main -f lane=site-0" ]] || fail "the lane's next run: $(dispatched) ($(cat "$fx/out"))"
runs "$(run 9 in_progress 'batch-pr site lane site-0')" "$(run 5 pending 'batch-pr site lane site-0')"
step again LANE=site-0; (( RC == 0 )) && [[ -z $(dispatched) ]] || fail "the lane's next run already queued, started again: $(dispatched)"
runs "$(run 9 in_progress 'batch-pr site lane site-0')"   # nothing else: only the reason holds the next run back
for w in short halted; do
  echo "$w" > "$fx/rt/lane-end"; step again LANE=site-0
  (( RC == 0 )) && [[ -z $(dispatched) ]] || fail "the lane restarted after '$w': rc $RC, $(dispatched)"
done
rm -f "$fx/rt/lane-end"; step again LANE=site-0
(( RC == 0 )) && [[ -z $(dispatched) ]] || fail "the lane restarted with no reason written: rc $RC, $(dispatched) ($(cat "$fx/out"))"

(( FAILS == 0 )) || { echo "$FAILS failures" >&2; exit 1; }
echo "site lane: all checks passed"
