#!/usr/bin/env bash
# Tests for rt-checks using a gh stub on PATH.
#   bash project/pr-review/tests/rt-checks.test.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../scripts/rt-checks"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export FIX="$work/fix"

# gh stub: pr checks --required -> $FIX/checks.json; pr checks without --required ->
# $FIX/all.json (falls back to checks.json); exit 1 like gh, or stderr from $FIX/checks.err
# with exit 1; run view -> $FIX/log, or hangs when $FIX/hang exists, or fails with $FIX/nolog.
# $FIX/required.err fails only the --required call (the all-checks call still answers).
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "pr checks")
    case " $* " in
      *" --required "*)
        if [ -e "$FIX/checks.err" ] || [ -e "$FIX/required.err" ]; then
          { cat "$FIX/checks.err" "$FIX/required.err" 2>/dev/null; } >&2; exit 1
        fi ;;
      *) [ -e "$FIX/checks.err" ] && { cat "$FIX/checks.err" >&2; exit 1; } ;;
    esac
    f=checks.json
    case " $* " in *" --required "*) ;; *) [ -e "$FIX/all.json" ] && f=all.json ;; esac
    cat "$FIX/$f"; exit 1 ;;
  "run view")
    echo "$*" > "$FIX/runargs"
    [ -e "$FIX/hang" ] && exec sleep 30
    [ -e "$FIX/nolog" ] && { echo "HTTP 500" >&2; exit 1; }
    cat "$FIX/log" ;;
esac
STUB
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"

fails=0; n=0
reset() { rm -rf "$FIX"; mkdir -p "$FIX"; }
check() { n=$((n+1)); if [ "$2" -eq 0 ]; then echo "ok $n - $1"; else echo "not ok $n - $1"; fails=$((fails+1)); fi; }
last() { tail -n 1 <<<"$out"; }
run() { out="$("$@" 2>&1)"; rc=$?; }
U=https://github.com/o/r/pull/7
L=https://github.com/o/r/actions/runs/99/job/5
tok="ghp_$(printf 'A%.0s' {1..30})"

reset; run "$script"; [ $rc -eq 2 ]; check "no args exits 2" $?
reset; run "$script" https://example.com/x; [ $rc -eq 2 ]; check "bad URL exits 2" $?

reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"},{\"name\":\"opt\",\"bucket\":\"skipping\",\"link\":\"\"}]" > "$FIX/checks.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: pass" ] && grep -q "^pass.build" <<<"$out" && grep -q "^skipping.opt" <<<"$out"; check "pass" $?

reset; echo "[{\"name\":\"test\",\"bucket\":\"fail\",\"link\":\"$L\"},{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"}]" > "$FIX/checks.json"
{ for i in $(seq 1 30); do printf 'test\tRun tests\tline %s\n' "$i"; done; printf 'test\tRun tests\ttoken %s\n' "$tok"; } > "$FIX/log"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: fail" ]; check "fail with log: last line, exit 0" $?
grep -q "failed step: Run tests" <<<"$out"; check "fail with log: step shown" $?
grep -q "\[redacted\]" <<<"$out" && ! grep -q "$tok" <<<"$out"; check "fail with log: token redacted" $?
! grep -q "line 5$" <<<"$out" && grep -q "line 30" <<<"$out"; check "fail with log: tail only" $?
grep -q -- "--job 5" "$FIX/runargs"; check "fail with log: scoped to failed job" $?

reset; echo "[{\"name\":\"test\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/checks.json"; touch "$FIX/nolog"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: fail" ] && grep -q "log unavailable" <<<"$out"; check "fail with unreadable log" $?

reset; echo "[{\"name\":\"test\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/checks.json"; touch "$FIX/hang"
start=$SECONDS; RT_CHECKS_LOG_TIMEOUT=1 run "$script" $U
[ $rc -eq 0 ] && grep -q "log unavailable" <<<"$out" && [ $((SECONDS-start)) -lt 10 ]; check "hanging log is cut at the timeout" $?

reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"},{\"name\":\"lint\",\"bucket\":\"pending\",\"link\":\"$L\"}]" > "$FIX/checks.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: pending" ]; check "pending" $?

reset; echo '[]' > "$FIX/checks.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: none" ]; check "none" $?

reset; echo "no required checks reported on the 'x' branch" > "$FIX/checks.err"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: none" ]; check "none (gh says no required checks)" $?

reset; echo '[]' > "$FIX/checks.json"
echo "[{\"name\":\"ui-layout\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/all.json"
echo "no required checks reported on the 'x' branch" > "$FIX/required.err"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: none" ]; check "no required checks, failing check not required: last line none, exit 0" $?
grep -qF "$(printf 'fail\tui-layout\t%s\t(not required)' "$L")" <<<"$out"; check "no required checks, failing check not required: listed with (not required)" $?
grep -qx "rt-checks: other checks: 1 failing, 0 pending" <<<"$out"; check "no required checks, failing check not required: count line says 1 failing, 0 pending" $?

reset; echo "dial tcp: lookup api.github.com: no such host" > "$FIX/checks.err"
run "$script" $U; [ $rc -eq 1 ] && grep -q "no such host" <<<"$out"; check "unreachable GitHub exits 1 with gh stderr" $?

# Non-required checks: listed with "(not required)", counted, never change the last line.
reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"}]" > "$FIX/checks.json"
echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"},{\"name\":\"ui-layout\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/all.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: pass" ]; check "not-required fail: last line still pass, exit 0" $?
grep -qF "$(printf 'fail\tui-layout\t%s\t(not required)' "$L")" <<<"$out"; check "not-required fail: named with (not required), tab-separated" $?
grep -qx "rt-checks: other checks: 1 failing, 0 pending" <<<"$out"; check "not-required fail: summary counts it" $?
[ "$(tail -n 2 <<<"$out" | head -n 1)" = "rt-checks: other checks: 1 failing, 0 pending" ]; check "not-required fail: summary is the line before the last" $?

reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"}]" > "$FIX/checks.json"
echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"},{\"name\":\"test (ubuntu, 20)\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/all.json"
run "$script" $U
grep -qF "$(printf 'fail\ttest (ubuntu, 20)\t%s\t(not required)' "$L")" <<<"$out"; check "not-required fail: name with spaces arrives whole in field 2" $?

reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"}]" > "$FIX/checks.json"
echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"},{\"name\":\"docs\",\"bucket\":\"pending\",\"link\":\"$L\"}]" > "$FIX/all.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: pass" ]; check "not-required pending: last line still pass" $?
grep -qF "$(printf 'pending\tdocs\t%s\t(not required)' "$L")" <<<"$out"; check "not-required pending: named with (not required), tab-separated" $?
grep -qx "rt-checks: other checks: 0 failing, 1 pending" <<<"$out"; check "not-required pending: summary counts it" $?

reset; echo "[{\"name\":\"test\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/checks.json"
{ echo "test	Run tests	boom"; } > "$FIX/log"
echo "[{\"name\":\"test\",\"bucket\":\"fail\",\"link\":\"$L\"},{\"name\":\"lint\",\"bucket\":\"fail\",\"link\":\"$L\"}]" > "$FIX/all.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: fail" ]; check "required fail plus other fail: last line fail" $?
! grep -qF "$(printf '\ttest\t%s\t(not required)' "$L")" <<<"$out" && grep -qF "$(printf 'fail\tlint\t%s\t(not required)' "$L")" <<<"$out"; check "required fail is not repeated as not required" $?

reset; echo "[{\"name\":\"build\",\"bucket\":\"pass\",\"link\":\"$L\"}]" > "$FIX/checks.json"
cp "$FIX/checks.json" "$FIX/all.json"
run "$script" $U; [ $rc -eq 0 ] && [ "$(last)" = "rt-checks: pass" ] && ! grep -qE "not required|other checks" <<<"$out"; check "no other failing or pending check: no extra lines" $?

echo "$((n-fails))/$n passed"; [ $fails -eq 0 ]
