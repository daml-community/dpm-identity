#!/usr/bin/env bash
# Checks the audit reports and audit revocations that a pull request adds or
# changes. Run it in a checkout of the pull request's head commit:
#
#   ci/check-audit-keys.sh <base-commit>
#
# <base-commit> is the commit of the branch the pull request merges into. The
# script checks every audits/dars/<dar-hash>/<stem>.json and
# <stem>.revoke.json that differs between the merge base of <base-commit> and
# HEAD, and HEAD, including when only its .sig changed.
#
# A report must be signed by the auditor's current active key:
#
# - identities/<auditor>/<auditor-fingerprint>/key.asc exists, without a
#   revoke.json next to it, both in <base-commit> and in HEAD. A pull request
#   can't add a key and use it, and can't use a key that it revokes.
# - gpgv reports GOODSIG for the signature, which it doesn't do when the key or
#   the subkey that made the signature has expired by the runner's clock. The
#   signer chooses the signature date, so a report signed with an expired key
#   and backdated to before the expiry is rejected.
#
# An audit revocation must name the audit-id of its report, and be signed by
# the key of its report. It is accepted also when that key has expired or is
# revoked: a revocation only takes trust away, and dpm-audit-tool accepts it in
# the same cases.
#
# Exits with 0 when every file passes, and with 1 otherwise.

set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <base-commit>" >&2
    exit 2
fi

base=$1
merge_base=$(git merge-base "$base" HEAD)

failures=0
fail() {
    echo "FAIL $1: $2"
    failures=$((failures + 1))
}

# Whether a key directory exists without a revoke.json in a tree. The tree is a
# commit, or the empty string for the working tree.
key_is_active() {
    local tree=$1 key_directory=$2
    if [ -z "$tree" ]; then
        [ -f "$key_directory/key.asc" ] && [ ! -e "$key_directory/revoke.json" ]
    else
        git cat-file -e "$tree:$key_directory/key.asc" 2>/dev/null &&
            ! git cat-file -e "$tree:$key_directory/revoke.json" 2>/dev/null
    fi
}

# Verifies a detached signature with gpgv, in an empty home directory so that
# no user configuration or key counts. Prints the status keyword: GOODSIG,
# EXPKEYSIG, ... Or OTHERKEY when the signature is good but not made by the
# primary key or a subkey of the expected fingerprint, NOSIG when there is no
# signature, and MANYSIGS when there is more than one.
verify_signature() {
    local key=$1 signature=$2 data=$3 expected_fingerprint=$4
    local home status signatures keyword primary
    home=$(mktemp -d)
    gpg --homedir "$home" --batch --quiet --dearmor --output "$home/key.gpg" "$key" 2>/dev/null || {
        rm -rf "$home"
        echo BADKEY
        return
    }
    # gpgv exits with 0 also for an expired key, so only the status lines
    # decide.
    status=$(gpgv --homedir "$home" --quiet --status-fd 1 --keyring "$home/key.gpg" "$signature" "$data" 2>/dev/null || true)
    rm -rf "$home"
    signatures=$(grep -c '^\[GNUPG:\] NEWSIG' <<<"$status" || true)
    if [ "$signatures" -eq 0 ]; then
        echo NOSIG
        return
    elif [ "$signatures" -gt 1 ]; then
        echo MANYSIGS
        return
    fi
    for keyword in GOODSIG EXPKEYSIG REVKEYSIG EXPSIG BADSIG ERRSIG; do
        if grep -q "^\[GNUPG:\] $keyword " <<<"$status"; then
            if [ "$keyword" = GOODSIG ] || [ "$keyword" = EXPKEYSIG ]; then
                # The 10th argument of VALIDSIG is the fingerprint of the
                # primary key.
                primary=$(awk '$2 == "VALIDSIG" { print $12 }' <<<"$status")
                if [ "$primary" != "$expected_fingerprint" ]; then
                    echo OTHERKEY
                    return
                fi
            fi
            echo "$keyword"
            return
        fi
    done
    echo UNKNOWN
}

# The auditor and the key directory of a report, as "<auditor> <fingerprint>",
# or nothing when the report doesn't name them in the expected form.
auditor_of() {
    jq -r '
        if (.auditor | type) == "string" and (.auditor | test("^[a-z0-9][a-z0-9-]*$"))
           and (."auditor-fingerprint" | type) == "string"
           and (."auditor-fingerprint" | test("^[0-9A-F]{40}$"))
        then "\(.auditor) \(."auditor-fingerprint")"
        else empty end' "$1" 2>/dev/null || true
}

check_report() {
    local report=$1 auditor fingerprint key_directory result
    read -r auditor fingerprint <<<"$(auditor_of "$report")" || true
    if [ -z "${fingerprint:-}" ]; then
        fail "$report" "it isn't JSON with an auditor and a 40-digit uppercase auditor-fingerprint"
        return
    fi
    key_directory="identities/$auditor/$fingerprint"
    if ! key_is_active "$base" "$key_directory"; then
        fail "$report" "$key_directory isn't an active key on the base branch (missing, or has a revoke.json)"
        return
    fi
    if ! key_is_active "" "$key_directory"; then
        fail "$report" "$key_directory isn't an active key in this pull request (missing, or has a revoke.json)"
        return
    fi
    if [ ! -f "$report.sig" ]; then
        fail "$report" "$report.sig is missing"
        return
    fi
    result=$(verify_signature "$key_directory/key.asc" "$report.sig" "$report" "$fingerprint")
    case $result in
        GOODSIG) echo "ok   $report: signed by the current key of $auditor ($fingerprint)" ;;
        EXPKEYSIG) fail "$report" "signed by $fingerprint, but that key or its signing subkey has expired" ;;
        *) fail "$report" "it isn't a good signature by $fingerprint ($result)" ;;
    esac
}

check_revocation() {
    local revocation=$1 report=${1%.revoke.json}.json auditor fingerprint key_directory result
    if [ ! -f "$report" ]; then
        fail "$revocation" "there is no report $report"
        return
    fi
    if ! jq -e --slurpfile report "$report" '."audit-id" == $report[0]."audit-id"' "$revocation" >/dev/null 2>&1; then
        fail "$revocation" "its audit-id isn't the audit-id of $report"
        return
    fi
    read -r auditor fingerprint <<<"$(auditor_of "$report")" || true
    if [ -z "${fingerprint:-}" ]; then
        fail "$revocation" "$report doesn't name its auditor and auditor-fingerprint"
        return
    fi
    key_directory="identities/$auditor/$fingerprint"
    if [ ! -f "$key_directory/key.asc" ]; then
        fail "$revocation" "$key_directory/key.asc is missing"
        return
    fi
    if [ ! -f "$revocation.sig" ]; then
        fail "$revocation" "$revocation.sig is missing"
        return
    fi
    result=$(verify_signature "$key_directory/key.asc" "$revocation.sig" "$revocation" "$fingerprint")
    case $result in
        GOODSIG | EXPKEYSIG) echo "ok   $revocation: signed by the key of $report ($fingerprint)" ;;
        *) fail "$revocation" "it isn't a good signature by $fingerprint ($result)" ;;
    esac
}

# The documents to check: every changed .json, and the .json of every changed
# .sig. --no-renames lists a moved file as added.
mapfile -d '' changed < <(git diff -z --name-only --no-renames --diff-filter=AM "$merge_base" HEAD -- audits/)
declare -A documents=()
for path in "${changed[@]}"; do
    case $path in
        audits/dars/*/*.json | audits/dars/*/*.json.sig) documents[${path%.sig}]=1 ;;
        *) fail "$path" "only audits/dars/<dar-hash>/<stem>.json, <stem>.revoke.json and their .sig files belong under audits/" ;;
    esac
done

if [ "${#documents[@]}" -eq 0 ] && [ "$failures" -eq 0 ]; then
    echo "No audit reports or audit revocations changed."
    exit 0
fi

for document in "${!documents[@]}"; do
    if [ ! -f "$document" ]; then
        fail "$document" "the pull request changes $document.sig but there is no $document"
    elif [[ $document == *.revoke.json ]]; then
        check_revocation "$document"
    else
        check_report "$document"
    fi
done

if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed."
    exit 1
fi
echo "Every changed audit report and audit revocation passes."
