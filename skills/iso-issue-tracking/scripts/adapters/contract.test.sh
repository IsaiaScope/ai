#!/usr/bin/env bash
# The contract every adapter must satisfy. Run: bash contract.test.sh
# ponytail: shape and inertness only. Whether a vendor's API answers correctly is
# the vendor's problem; whether an adapter is complete and safe is ours.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       want=%q got=%q\n' "$3" "$2"; }; }

# Derived from the caller, never listed here. A written-out list is a second
# copy of the interface: `tk_issue_title` was added to one adapter and
# called twice from tracking.sh while the list, and none.sh, never heard of it -
# so `tracker: none` hit a command-not-found on two live paths and this test
# reported a full pass. The callers ARE the interface, so ask them.
VERBS=$(grep -oE '\btk_[a-z_]+' "$DIR/../tracking.sh" 2>/dev/null | sort -u)
[ -n "$VERBS" ] || { printf 'contract: found no tk_* calls in tracking.sh -- broken sweep, not a pass\n' >&2; exit 1; }

for a in "$DIR"/*.sh; do
  case "$a" in *contract.test.sh) continue;; esac
  name=$(basename "$a" .sh)
  echo "adapter: $name"
  for v in $VERBS; do
    if bash -c ". '$a' >/dev/null 2>&1; type $v" >/dev/null 2>&1; then
      ok "$name defines $v"
    else
      bad "$name defines $v"
    fi
  done
done

echo "none adapter is inert"
N="$DIR/none.sh"
check "issue_create succeeds" "$(bash -c ". $N; printf body | tk_issue_create p todo t none >/dev/null; echo \$?")" "0"
check "issue_create is silent" "$(bash -c ". $N; printf body | tk_issue_create p todo t none")" ""
check "status write succeeds" "$(bash -c ". $N; tk_issue_status K done; echo \$?")" "0"
check "project_list is empty" "$(bash -c ". $N; tk_project_list")"           ""

echo "vendor names are confined to adapters"
# tracking.sh may only call tk_* verbs. A vendor CLI invoked directly from it
# would bypass the adapter seam, so no known tracker binary may appear.
T="$DIR/../tracking.sh"
check "tracking.sh names no vendor" "$(grep -ciE '\b(linear|jira|asana|trello)\b' "$T")" "0"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
