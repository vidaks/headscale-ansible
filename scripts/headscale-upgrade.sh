#!/usr/bin/env bash
# headscale-upgrade.sh — check/apply Headscale (+headscale-ui) image upgrades
# Inputs:  args --apply (default report-only), --check VERSION, --json,
#          --skip-wait, --help
# Outputs: an upgrade report on stdout; on --apply, edits the role default pin,
#          deploys (site.yml) and gates on verify.yml, rolling back on failure.
# Exits:   0 success / nothing to do, 1 failed or held, 2 misuse
# Env:     RELEASE_GATE (default ../plexarr/scripts/release-gate.sh)
#
# Headscale is a container image pinned in roles/headscale/defaults/main.yml,
# not a DNF package — upgrading means bumping the pin and re-running Ansible.
# Headscale is pre-1.0: config schema and DB migrations break across MINOR
# versions and migrations run automatically on container start and are NOT
# reversible. So auto-apply is confined to PATCH releases within the current
# minor (image rollback is safe there); a new minor/major is only ever
# surfaced for manual review, never deployed unattended.
#
# plexarr holds the 7-day wait and the malware scan for every image on this host.
# Its daily check runs this script with --json, which also records which digest
# each tag points at. A digest that was not seen on enough days is not offered.
set -euo pipefail

# Run as the invoking user, not root: we use your gh auth for release lookups
# and your Ansible config; the playbook escalates via `become`/sudo itself,
# and the one local root op (DB backup) is wrapped in sudo.
if [[ $EUID -eq 0 ]]; then
    echo "ERROR: run as your regular user, not with sudo (uses your gh auth + Ansible)." >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULTS_FILE="$REPO_DIR/roles/headscale/defaults/main.yml"

RELEASE_GATE="${RELEASE_GATE:-$REPO_DIR/../plexarr/scripts/release-gate.sh}"

APPLY=false JSON=false SKIP_WAIT=false CHECK=""
while (( $# )); do
    case "$1" in
        --apply) APPLY=true ;;
        --json) JSON=true ;;
        --skip-wait) SKIP_WAIT=true ;;
        --check)
            CHECK="${2:-}"; shift
            [[ "$CHECK" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "ERROR: --check needs a version such as 0.30.1" >&2; exit 2; } ;;
        --help|-h)
            echo "Usage: $0 [--apply | --check VERSION | --json] [--skip-wait]"
            echo "  (no args)        report available upgrades, change nothing"
            echo "  --apply          deploy in-track (patch) upgrades, verify, roll back on failure"
            echo "  --check VERSION  check that a version has finished its wait and has no malware"
            echo "                   advisory, and print its pin. Use it before an upgrade by hand"
            echo "  --json           print one JSON object for the plexarr release check"
            echo "  --skip-wait      do not wait 7 days. Only for a fix that an independent advisory"
            echo "                   confirms. The malware scan still runs"
            exit 0 ;;
        *) echo "ERROR: unknown argument '$1' (see --help)" >&2; exit 2 ;;
    esac
    shift
done
if { $APPLY && $JSON; } || { [[ -n "$CHECK" ]] && { $APPLY || $JSON; }; }; then
    echo "ERROR: use only one of --apply, --check and --json" >&2
    exit 2
fi

# ── Component table ────────────────────────────────────────
# track_mode:
#   minor  — pre-1.0 semver; auto target = highest PATCH in current minor,
#            new minors/majors surfaced for manual review (migration risk).
#   latest — calver/static asset (no schema, no migration); auto = newest.
# version_var holds a BARE version string in defaults (image repo is separate).
# digest_var is the index digest of that version. The two always move together,
# because Podman pulls by the digest and ignores the tag.
#
# headscale-ui is intentionally absent: its headscale_ui_* defaults are unused
# scaffolding (no task/template consumes them, no quadlet installed). Add it
# back here with track_mode=latest only once the role actually deploys it.
declare -A GH_REPO=(     [headscale]="juanfont/headscale" )
declare -A VERSION_VAR=( [headscale]="headscale_version" )
declare -A DIGEST_VAR=(  [headscale]="headscale_digest" )
declare -A IMAGE_VAR=(   [headscale]="headscale_image" )
declare -A TRACK_MODE=(  [headscale]="minor" )
COMPONENTS=(headscale)

# ── Helpers ────────────────────────────────────────────────
# Prints only the answer that succeeded: gh writes the body of an error to stdout.
retry() {
    local n=0 out
    until out=$("$@"); do n=$((n+1)); ((n>=3)) && return 1; sleep 2; done
    printf '%s\n' "$out"
}

# Recent stable release tags (prereleases/drafts excluded), v-stripped, desc.
list_versions() {
    retry gh api "repos/$1/releases?per_page=100" \
        --jq '.[] | select(.prerelease==false and .draft==false) | .tag_name' 2>/dev/null \
        | sed 's/^v//' | grep -E '[0-9]' | sort -rV || true
}

# Read a bare quoted "var: \"value\"" pin from the defaults file.
get_pin() { grep -E "^$1:" "$DEFAULTS_FILE" | sed 's/[^"]*"\([^"]*\)".*/\1/'; }

# Replace a bare-string pin, then verify; revert and fail if it didn't take.
set_pin() {
    local var="$1" new="$2" before after esc
    before=$(get_pin "$var")
    esc=$(printf '%s\n' "$new" | sed 's/[&/\]/\\&/g')
    sed -i -E "s|^($var: \")[^\"]+(\".*)|\1$esc\2|" "$DEFAULTS_FILE"
    after=$(get_pin "$var")
    if [[ "$after" != "$new" ]]; then
        echo "ERROR: pin update failed for $var (got '$after')" >&2
        sed -i -E "s|^($var: \")[^\"]+(\".*)|\1$(printf '%s\n' "$before" | sed 's/[&/\]/\\&/g')\2|" "$DEFAULTS_FILE"
        return 1
    fi
}

# gate_choose COMPONENT TRACK_REGEX TAG... — which version and digest may run now.
# Prints {"status": current|waiting|ready, "tag", "digests", "first_seen", "ready_on"}.
gate_choose() {
    local c="$1" track="$2" repo pinned; shift 2
    repo=$(get_pin "${IMAGE_VAR[$c]}") || repo=""
    pinned=$(get_pin "${DIGEST_VAR[$c]}") || pinned=""
    [[ -n "$repo" && "$pinned" =~ ^sha256:[0-9a-f]{64}$ ]] || {
        echo "ERROR: ${IMAGE_VAR[$c]} or ${DIGEST_VAR[$c]} in $DEFAULTS_FILE is not valid" >&2; return 1; }
    jq -n --arg service "$c" --arg current "${CUR[$c]}" --arg track "$track" \
        --arg repo "$repo" --arg pinned "$pinned" \
        --argjson skip "$SKIP_WAIT" \
        '{service: $service, current_tag: $current, track: $track, tags: $ARGS.positional,
          images: [{var: "digest", repo: $repo, pinned: $pinned}], skip_wait: $skip}' \
        --args "$@" | "$RELEASE_GATE" choose
}

# A choice in words, for the report.
choice_text() {
    jq -r 'if .status == "waiting" then "first seen \(.first_seen), can be installed from \(.ready_on)"
           elif .status == "ready" then "finished"
           else "not on the registry yet" end' <<<"$1"
}

# "OLD → NEW", with a note when only the image behind the version changed.
step_text() {
    printf '%s → %s' "$1" "$2"
    if [[ "$1" == "$2" ]]; then printf ' (a new build of the same version)'; fi
}

# Anchored track regex for a minor line: "0.28.0" → ^0\.28\.
track_regex() { local mm; mm=$(echo "$1" | grep -oE '^[0-9]+\.[0-9]+'); printf '^%s\\.' "${mm//./\\.}"; }

# True if A sorts strictly above B.
ver_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$2" "$1" | sort -rV | head -1)" == "$1" ]]; }

# ── Preflight ──────────────────────────────────────────────
tools=(gh jq skopeo python3)
if $APPLY; then tools+=(ansible-playbook); fi
for t in "${tools[@]}"; do
    command -v "$t" >/dev/null || { echo "ERROR: missing required tool: $t" >&2; exit 2; }
done
[[ -f "$RELEASE_GATE" && -x "$RELEASE_GATE" ]] || {
    echo "ERROR: $RELEASE_GATE is not an executable file. It holds the 7-day wait and the malware scan." >&2
    echo "       Set RELEASE_GATE to scripts/release-gate.sh in the plexarr checkout." >&2
    exit 2
}
[[ -f "$DEFAULTS_FILE" ]] || { echo "ERROR: defaults not found: $DEFAULTS_FILE" >&2; exit 2; }
gh auth status >/dev/null 2>&1 || { echo "ERROR: 'gh' is not authenticated (gh auth login)." >&2; exit 2; }

# ── One version that the operator installs by hand ─────────
declare -A CUR AUTO REVIEW CHOICE REVIEW_CHOICE
if [[ -n "$CHECK" ]]; then
    c=headscale
    CUR[$c]=$(get_pin "${VERSION_VAR[$c]}")
    ver_gt "$CHECK" "${CUR[$c]}" || {
        echo "ERROR: $c $CHECK is not newer than the pinned ${CUR[$c]}" >&2; exit 2; }
    choice=$(gate_choose "$c" "^${CHECK//./\\.}\$" "${CUR[$c]}" "$CHECK") || {
        echo "ERROR: no answer about the wait of $c $CHECK" >&2; exit 1; }
    if [[ "$(jq -r .status <<<"$choice")" != ready ]]; then
        echo "HOLD: $c $CHECK: $(choice_text "$choice")" >&2
        exit 1
    fi
    digest=$(jq -r .digests.digest <<<"$choice")
    if ! reason=$("$RELEASE_GATE" scan "$(get_pin "${IMAGE_VAR[$c]}")@$digest"); then
        echo "HOLD: ${reason:-the image scan did not finish}" >&2
        exit 1
    fi
    echo "$c $CHECK may be installed. Set in roles/headscale/defaults/main.yml:"
    echo "  ${VERSION_VAR[$c]}: \"$CHECK\""
    echo "  ${DIGEST_VAR[$c]}: \"$digest\""
    exit 0
fi

# ── Resolve each component: current / auto-target / manual-review ──
for c in "${COMPONENTS[@]}"; do
    cur=$(get_pin "${VERSION_VAR[$c]}")
    CUR[$c]="$cur"
    mapfile -t cands < <(list_versions "${GH_REPO[$c]}")
    [[ ${#cands[@]} -eq 0 ]] && { echo "ERROR: release check failed for $c (${GH_REPO[$c]})" >&2; exit 1; }

    if [[ "${TRACK_MODE[$c]}" == "minor" ]]; then
        re=$(track_regex "$cur")
    else
        re='.*'
    fi
    # Every newer version, not only the newest: its days count from the first
    # check that saw it, also when a later version replaces it.
    in_track=() above=()
    for v in "${cands[@]}"; do
        ver_gt "$v" "$cur" || continue
        if [[ "$v" =~ $re ]]; then in_track+=("$v"); else above+=("$v"); fi
    done
    CHOICE[$c]=$(gate_choose "$c" "$re" "$cur" "${in_track[@]}") || {
        echo "ERROR: no answer about the wait of $c" >&2; exit 1; }
    [[ "$(jq -r .status <<<"${CHOICE[$c]}")" == ready ]] && AUTO[$c]=$(jq -r .tag <<<"${CHOICE[$c]}")
    if (( ${#above[@]} )); then
        REVIEW_CHOICE[$c]=$(gate_choose "$c" "^(?!${re#^})" "${above[@]}") || {
            echo "ERROR: no answer about the wait of $c ${above[*]}" >&2; exit 1; }
        REVIEW[$c]=$(jq -r --arg newest "${above[0]}" \
            'if .status == "current" then $newest else .tag end' <<<"${REVIEW_CHOICE[$c]}")
    fi
done

if $JSON; then
    c=headscale
    jq -n --arg current "${CUR[$c]}" --arg review "${REVIEW[$c]:-}" --arg pinned "$(get_pin "${DIGEST_VAR[$c]}")" \
        --arg notes "https://github.com/${GH_REPO[$c]}/releases/tag/v" \
        --argjson auto "${CHOICE[$c]}" --argjson manual "${REVIEW_CHOICE[$c]:-null}" '
        def short: ltrimstr("sha256:")[:7];
        def row($status; $tag; $summary):
            ($tag == $current and $status != "up_to_date") as $rebuild
            | {current: $current, latest: $tag, status: $status, url: ($notes + $tag), summary: $summary,
               rebuild: $rebuild}
            | if $rebuild then .current += "@\($pinned | short)" | .latest += "@\($auto.digests.digest | short)" else . end;
        def seen: "First seen \(.first_seen), can be installed from \(.ready_on).";
        if $auto.status == "ready" then
            row("manual_update"; $auto.tag; "Install it with scripts/headscale-upgrade.sh --apply in the headscale repo."
                + if $manual.status == "ready" then " Version \($review) is ready for review too." else "" end)
        elif $manual.status == "ready" then
            row("major_review"; $review; "New minor or major version. Its database migration cannot be undone. Start with scripts/headscale-upgrade.sh --check \($review) in the headscale repo.")
        elif $auto.status == "waiting" then row("waiting"; $auto.tag; $auto | seen)
        elif $manual.status == "waiting" then row("waiting"; $review; $manual | seen)
        else row("up_to_date"; $current; "") end'
    exit 0
fi

# ── Report ─────────────────────────────────────────────────
echo "Headscale upgrade check — $(date '+%Y-%m-%d %H:%M')"
echo "Repo: $REPO_DIR"
echo
printf '%-14s %-12s %-16s %s\n' "Component" "Current" "Auto (in-track)" "Manual review"
for c in "${COMPONENTS[@]}"; do
    review_cell="" auto_cell="${AUTO[$c]:-up-to-date}"
    [[ -n "${REVIEW[$c]:-}" ]] && review_cell="${REVIEW[$c]}  ← new minor/major"
    [[ "$(jq -r .status <<<"${CHOICE[$c]}")" == waiting ]] && auto_cell="waiting"
    printf '%-14s %-12s %-16s %s\n' "$c" "${CUR[$c]:-?}" "$auto_cell" "$review_cell"
done
for c in "${COMPONENTS[@]}"; do
    [[ "$(jq -r .status <<<"${CHOICE[$c]}")" == waiting ]] || continue
    echo
    echo "Waiting: $c $(jq -r .tag <<<"${CHOICE[$c]}"): $(choice_text "${CHOICE[$c]}")."
done

# Manual-review guidance (new minor/major — migration risk, not auto-applied).
review_any=false
for c in "${COMPONENTS[@]}"; do [[ -n "${REVIEW[$c]:-}" ]] && review_any=true; done
if $review_any; then
    echo
    echo "Manual review required (NOT auto-applied — schema/DB migrations, not reversible):"
    for c in "${COMPONENTS[@]}"; do
        [[ -z "${REVIEW[$c]:-}" ]] && continue
        echo "  $c ${CUR[$c]} → ${REVIEW[$c]}"
        echo "    Notes: https://github.com/${GH_REPO[$c]}/releases/tag/v${REVIEW[$c]}"
        echo "    Wait:  $(choice_text "${REVIEW_CHOICE[$c]}")"
        echo "    Apply: back up the DB, read the notes, set the two values that"
        echo "           $0 --check ${REVIEW[$c]} prints, and run"
        echo "           ansible-playbook site.yml && ansible-playbook verify.yml"
    done
fi

# ── Decide what --apply would touch (in-track only) ────────
declare -a TO_APPLY=()
for c in "${COMPONENTS[@]}"; do [[ -n "${AUTO[$c]:-}" ]] && TO_APPLY+=("$c"); done

if [[ ${#TO_APPLY[@]} -eq 0 ]]; then
    echo
    echo "No in-track upgrades to apply."
    exit 0
fi

if ! $APPLY; then
    echo
    echo "Report-only. Re-run with --apply to deploy the in-track upgrade(s):"
    for c in "${TO_APPLY[@]}"; do echo "  $c $(step_text "${CUR[$c]}" "${AUTO[$c]}")"; done
    exit 0
fi

# ── Apply ──────────────────────────────────────────────────
# site.yml deploys the whole role (no granular tags), so all eligible pins go
# in one deploy, gated by one verify, rolled back together on failure.
cd "$REPO_DIR"

declare -A NEW_DIGEST
for c in "${TO_APPLY[@]}"; do
    NEW_DIGEST[$c]=$(jq -r .digests.digest <<<"${CHOICE[$c]}")
    [[ "${NEW_DIGEST[$c]}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
        echo "ERROR: no digest for $c ${AUTO[$c]}. Nothing was changed." >&2; exit 1; }
    echo "Scanning $c ${AUTO[$c]} for malware advisories..."
    if ! reason=$("$RELEASE_GATE" scan "$(get_pin "${IMAGE_VAR[$c]}")@${NEW_DIGEST[$c]}"); then
        echo "HOLD: ${reason:-the image scan did not finish}. Nothing was changed." >&2
        exit 1
    fi
done

# Best-effort DB snapshot before touching headscale itself. Cheap insurance;
# even a patch deploy restarts the container and replays any pending migration.
if printf '%s\n' "${TO_APPLY[@]}" | grep -qx headscale; then
    data_dir=$(get_pin headscale_data_dir); data_dir="${data_dir:-/mnt/config/headscale/data}"
    db="$data_dir/db.sqlite"
    bak="$data_dir/db.sqlite.bak-$(date +%Y%m%d-%H%M%S)"
    echo
    if sudo test -f "$db" && sudo cp -a "$db" "$bak"; then
        echo "DB backup: $bak"
    else
        echo "WARNING: DB backup skipped (could not read $db)" >&2
    fi
fi

declare -A ORIG ORIG_DIGEST
for c in "${TO_APPLY[@]}"; do
    ORIG[$c]="${CUR[$c]}"
    ORIG_DIGEST[$c]=$(get_pin "${DIGEST_VAR[$c]}")
    echo "Bumping ${VERSION_VAR[$c]}: ${CUR[$c]} → ${AUTO[$c]} (${NEW_DIGEST[$c]})"
    set_pin "${VERSION_VAR[$c]}" "${AUTO[$c]}"
    set_pin "${DIGEST_VAR[$c]}" "${NEW_DIGEST[$c]}"
done

rollback() {
    echo "Rolling back pins and redeploying previous version(s)..." >&2
    for c in "${TO_APPLY[@]}"; do
        set_pin "${VERSION_VAR[$c]}" "${ORIG[$c]}" || true
        set_pin "${DIGEST_VAR[$c]}" "${ORIG_DIGEST[$c]}" || true
    done
    ansible-playbook site.yml >/dev/null 2>&1 || echo "WARNING: rollback redeploy reported errors — check the host." >&2
}

echo "Deploying (ansible-playbook site.yml)..."
if ! ansible-playbook site.yml; then
    echo "ERROR: deploy failed." >&2
    rollback
    exit 1
fi

echo "Verifying (ansible-playbook verify.yml)..."
if ! ansible-playbook verify.yml; then
    echo "ERROR: verification failed after upgrade." >&2
    rollback
    if ansible-playbook verify.yml >/dev/null 2>&1; then
        echo "Rolled back to previous version; service verified healthy." >&2
    else
        echo "CRITICAL: rollback did not restore health — headscale may be DOWN." >&2
    fi
    exit 1
fi

echo
echo "Upgrade complete and verified:"
for c in "${TO_APPLY[@]}"; do echo "  $c $(step_text "${ORIG[$c]}" "${AUTO[$c]}")"; done
echo "Review 'git diff' and commit when ready (nothing is pushed by this script)."
