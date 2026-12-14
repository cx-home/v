#!/bin/bash
# poison_run.sh LOG CMD [ARG...] — the step that runs a suite (or any command)
# of a -d vgc_unaligned_audit build under the exact verdict (cx-home/v#129,
# RULING NO-ASKS-1 23:37 ET 12-13 condition 3; JUDGE-129 (3) "the hole").
# Every process the command starts writes its audit lines to LOG
# (VGC_UA_POISON=1, VGC_UA_LOG=LOG). A process with a use of a poisoned
# unaligned-only object exits 86, but a test that expects its child to fail
# takes 86 as the failure it wanted; so this step also fails on any
# 'verdict real', 'kind=wit_write' or 'kind=wit_free' line in LOG, whatever
# exit code the command gave. Exit: the command's code when it failed, else 86
# when LOG has a use, else 0. The last line names the four counts.
if [ $# -lt 2 ]; then echo "usage: poison_run.sh LOG CMD [ARG...]" >&2; exit 2; fi
log=$1; shift
: > "$log" || exit 2
VGC_UA_POISON=1 VGC_UA_LOG="$log" "$@"
rc=$?
real=$(grep -a -c ' verdict real: ' "$log")
ww=$(grep -a -c ' kind=wit_write ' "$log")
wf=$(grep -a -c ' kind=wit_free ' "$log")
pois=$(grep -a ' summary ' "$log" | sed -n 's/.* poison=\([0-9]*\).*/\1/p' | awk '{s+=$1} END{print s+0}')
echo "poison_run: rc=$rc verdict_real=$real wit_write=$ww wit_free=$wf poisoned=$pois log=$log"
if [ $rc -ne 0 ]; then exit $rc; fi
if [ $((real + ww + wf)) -ne 0 ]; then echo "poison_run: FAIL: a use of a poisoned unaligned-only object (see $log)" >&2; exit 86; fi
exit 0
