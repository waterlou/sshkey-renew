#!/usr/bin/env bash
#
# sshkey-renew.sh — Renew SSH keys on one or more servers
#
# Usage:
#   ./sshkey-renew.sh [options]
#
# Options:
#   -k, --key <key>       SSH key to renew (filename in ~/.ssh or absolute path)
#   -s, --server <host>   Target server(s) (can be specified multiple times)
#   -h, --help            Show this help message
#
set -uo pipefail

# --- Colors ---
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; NC='\033[0m'

# --- Config ---
SSH_DIR="${HOME}/.ssh"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOGFILE="${SSH_DIR}/renew-$(date +%Y%m%d_%H%M%S).log"
KEY_TYPE="ed25519"

# --- Globals ---
SELECTED_KEY=""
SELECTED_KEY_PUB=""
NEW_KEY=""
NEW_KEY_PUB=""
SERVERS=()
REPORT_LINES=()
CLI_KEY=""
PASSPHRASE=""
OLD_PASSPHRASE=""
AGENT_LOADED=false
OLD_STRIPPED=false
YES_MODE=false
LOCAL_ONLY=false

# --- Cleanup trap ---
_cleanup() {
    if [[ "$OLD_STRIPPED" == true ]] && [[ -n "${OLD_PASSPHRASE-}" ]]; then
        local bak="${SELECTED_KEY}.${TIMESTAMP}.bak"
        [[ -f "$bak" ]] && _key_restore_passphrase "$bak" "$OLD_PASSPHRASE" 2>/dev/null
    fi
}
trap _cleanup EXIT


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { echo -e "${GREEN}[✓]${NC} $*"; echo "[$(date +%H:%M:%S)] $*" >> "$LOGFILE"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; echo "[WARN]  $*" >> "$LOGFILE"; }
fail() { echo -e "${RED}[✗]${NC} $*"; echo "[FAIL]  $*" >> "$LOGFILE"; }
info() { echo -e "${BLUE}[i]${NC} $*"; echo "[INFO]  $*" >> "$LOGFILE"; }

die() {
    fail "$1"
    exit 1
}

run_ssh() {
    local server=$1; shift
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        -o IdentitiesOnly=yes -i "$SELECTED_KEY" "$server" "$@"
}

run_ssh_new() {
    local server=$1; shift
    ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        -o IdentitiesOnly=yes -i "$NEW_KEY" "$server" "$@"
}

run_ssh_old_backup() {
    local server=$1; shift
    local old_bak="${SELECTED_KEY}.${TIMESTAMP}.bak"
    ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        -o IdentitiesOnly=yes -i "$old_bak" "$server" "$@"
}

run_scp_old_backup() {
    local old_bak="${SELECTED_KEY}.${TIMESTAMP}.bak"
    scp -q -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        -i "$old_bak" "$@"
}

confirm() {
    local prompt="$1"
    local default="${2:-N}"
    local answer
    if [[ "$YES_MODE" == true ]]; then
        return 0
    fi
    if [[ "$default" == "Y" ]]; then
        read -r -p "$prompt [Y/n] " answer
        [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]
    else
        read -r -p "$prompt [y/N] " answer
        [[ "$answer" =~ ^[Yy]$ ]]
    fi
}

# ---------------------------------------------------------------------------
# CLI argument parsing
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Renew an SSH key and deploy it to one or more servers.

Options:
  -k, --key <key>       SSH key to renew (filename in ~/.ssh or absolute path)
  -s, --server <host>   Target server(s): user@host or user@host:port
                          Can be specified multiple times for multiple servers.
  -p, --passphrase <pw> Passphrase for the new key (INSECURE: visible in ps)
                          When set, key is auto-loaded into ssh-agent silently.
  -o, --old-passphrase <pw>
                          Passphrase for the OLD key. Required for fully hands-off
                          renewal. Key is temporarily decrypted for step 6, then
                          re-encrypted after.
  -y, --yes              Auto-confirm all prompts (non-interactive mode).
                          Requires -k/--key. If -s/--server is also set, proceeds
                          with remote deployment; otherwise local-only mode.
  -h, --help            Show this help message

If -k/--key is omitted, you will be prompted to select a key.
If -s/--server is omitted, you will be prompted to enter server(s).
-y/--yes implies all required arguments are provided via CLI.

Examples:
  $(basename "$0") -k id_ed25519 -s user@mx1.example.com -s user@web2.example.com
  $(basename "$0") -k ~/.ssh/my_key -s "user@host1 user@host2"
  $(basename "$0") -k id_ed25519 -s www1 mx3 -p "new-pass" -o "old-pass"
EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -k|--key)
                [[ -n "${2-}" ]] || die "Option $1 requires an argument."
                CLI_KEY="$2"; shift 2 ;;
            --key=*)
                CLI_KEY="${1#*=}"; shift ;;
            -s|--server)
                [[ -n "${2-}" ]] || die "Option $1 requires an argument."
                # Accept both multiple -s flags and space-separated lists
                # shellcheck disable=SC2206
                SERVERS+=($2); shift 2 ;;
            --server=*)
                # shellcheck disable=SC2206
                SERVERS+=(${1#*=}); shift ;;
            -p|--passphrase)
                [[ -n "${2-}" ]] || die "Option $1 requires an argument."
                PASSPHRASE="$2"; shift 2 ;;
            --passphrase=*)
                PASSPHRASE="${1#*=}"; shift ;;
            -o|--old-passphrase)
                [[ -n "${2-}" ]] || die "Option $1 requires an argument."
                OLD_PASSPHRASE="$2"; shift 2 ;;
            --old-passphrase=*)
                OLD_PASSPHRASE="${1#*=}"; shift ;;
            -y|--yes)
                YES_MODE=true; shift ;;
            -h|--help)
                usage ;;
            --)
                shift; break ;;
            -*)
                die "Unknown option: $1. Use -h for help." ;;
            *)
                break ;;
        esac
    done
}

resolve_key() {
    local key_path="$1"
    if [[ "$key_path" != /* ]]; then
        key_path="${SSH_DIR}/${key_path}"
    fi
    [[ -f "$key_path" ]] || die "Key not found: ${key_path}"
    SELECTED_KEY="$key_path"
    SELECTED_KEY_PUB="${SELECTED_KEY}.pub"
    [[ -f "$SELECTED_KEY_PUB" ]] || die "Public key not found: ${SELECTED_KEY_PUB}"
    log "Selected key (from CLI): ${SELECTED_KEY}"
    REPORT_LINES+=("Selected key: ${SELECTED_KEY}")
}

# ---------------------------------------------------------------------------
# Passphrase helpers — strip/restore via ssh-keygen -p (avoid SSH_ASKPASS)
# ---------------------------------------------------------------------------
_key_strip_passphrase() {
    local key_path="$1" passphrase="$2"
    ssh-keygen -p -f "$key_path" -P "$passphrase" -N "" < /dev/null 2>/dev/null
}

_key_restore_passphrase() {
    local key_path="$1" passphrase="$2"
    ssh-keygen -p -f "$key_path" -P "" -N "$passphrase" < /dev/null 2>/dev/null
}

# ---------------------------------------------------------------------------
# STEP 1 — Key selection
# ---------------------------------------------------------------------------
step1_select_key() {
    echo ""
    info "Step 1/11: Scanning SSH keys in ${SSH_DIR}..."

    local keys=()
    while IFS= read -r -d '' f; do
        local bname="${f##*/}"
        [[ "$bname" == *.pub  ]] && continue
        [[ "$bname" == *.bak  ]] && continue
        [[ "$bname" == "authorized_keys" ]] && continue
        [[ "$bname" == "config"          ]] && continue
        [[ "$bname" == "known_hosts"     ]] && continue
        keys+=("$f")
    done < <(find "$SSH_DIR" -maxdepth 1 -type f -name 'id_*' -print0 2>/dev/null | sort -z)

    if [[ ${#keys[@]} -eq 0 ]]; then
        die "No SSH keys found in ${SSH_DIR}. Create one first with: ssh-keygen -t ed25519"
    fi

    echo ""
    echo "Available SSH keys:"
    for i in "${!keys[@]}"; do
        local pub="${keys[$i]}.pub"
        local fingerprint="(no pub key)"
        [[ -f "$pub" ]] && fingerprint=$(ssh-keygen -lf "$pub" 2>/dev/null | awk '{print $2}')
        printf "  %d. %s\n" $((i+1)) "${keys[$i]}"
        printf "     Fingerprint: %s\n" "${fingerprint:-unknown}"
    done

    local choice
    read -r -p $'\nSelect key by number (1-'"${#keys[@]}"$'): ' choice
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#keys[@]} )); then
        die "Invalid selection."
    fi

    SELECTED_KEY="${keys[$((choice-1))]}"
    SELECTED_KEY_PUB="${SELECTED_KEY}.pub"

    [[ -f "$SELECTED_KEY_PUB" ]] || die "Public key ${SELECTED_KEY_PUB} not found."

    log "Selected key: ${SELECTED_KEY}"
    REPORT_LINES+=("Selected key: ${SELECTED_KEY}")
}

# ---------------------------------------------------------------------------
# STEP 2 — Server input
# ---------------------------------------------------------------------------
step2_get_servers() {
    echo ""
    info "Step 2/11: Enter target server(s)"
    echo "Format: user@host (or user@host:port)"
    echo "Separate multiple servers with spaces."
    echo "Leave empty for local-only mode (just rotate the key locally)."
    read -r -p $'Servers: ' -a SERVERS

    if [[ ${#SERVERS[@]} -eq 0 ]]; then
        if [[ "$YES_MODE" != true ]] && ! confirm "No servers entered. Run in local-only mode?"; then
            die "Aborted."
        fi
        info "Local-only mode — rotating key locally, no remote deployment."
        REPORT_LINES+=("Local-only mode — no remote deployment")
        return
    fi

    log "Target servers: ${SERVERS[*]}"
    REPORT_LINES+=("Target servers: ${SERVERS[*]}")
}

# ---------------------------------------------------------------------------
# STEP 3 — Connectivity test
# ---------------------------------------------------------------------------
step3_test_connectivity() {
    echo ""
    info "Step 3/11: Testing connectivity to servers..."

    local good=()
    for server in "${SERVERS[@]}"; do
        echo -n "  Testing ${server} ... "
        if run_ssh "$server" exit 2>/dev/null; then
            echo -e "${GREEN}OK${NC}"
            good+=("$server")
        else
            echo -e "${RED}FAILED${NC}"
            fail "Cannot connect to ${server}. Skipping."
            REPORT_LINES+=("SKIPPED (unreachable): ${server}")
        fi
    done

    SERVERS=("${good[@]}")
    [[ ${#SERVERS[@]} -gt 0 ]] || die "No reachable servers. Aborting."

    log "Connectivity OK for: ${SERVERS[*]}"
}

# ---------------------------------------------------------------------------
# STEP 4 — Contingency session check
# ---------------------------------------------------------------------------
step4_contingency_check() {
    echo ""
    info "Step 4/11: Contingency preparation"
    echo "If the key update fails, you will need a working SSH session to recover."
    echo "Servers to update:"
    for s in "${SERVERS[@]}"; do echo "  - ${s}"; done
    echo ""

    if [[ "$YES_MODE" == true ]]; then
        log "Contingency check skipped (non-interactive mode)."
        return
    fi

    if ! confirm "Do you have an open SSH session to each of these servers?"; then
        echo "Please open SSH sessions now in another terminal, then press Enter."
        read -r
    fi

    log "Contingency session confirmed."
}

# ---------------------------------------------------------------------------
# STEP 5 — Rotate key
# ---------------------------------------------------------------------------
step5_rotate_key() {
    echo ""
    info "Step 5/11: Rotating SSH key..."

    local bak_key="${SELECTED_KEY}.${TIMESTAMP}.bak"
    local bak_pub="${SELECTED_KEY_PUB}.${TIMESTAMP}.bak"

    mv "$SELECTED_KEY" "$bak_key" || die "Failed to rename old private key."
    if [[ -f "$SELECTED_KEY_PUB" ]]; then
        cp "$SELECTED_KEY_PUB" "$bak_pub" || warn "Failed to backup public key."
    fi

    log "Old key backed up: ${bak_key}"
    REPORT_LINES+=("Old key backed up: ${bak_key}")

    echo ""
    info "Creating new ${KEY_TYPE} key..."
    if [[ -n "$PASSPHRASE" ]]; then
        if ! ssh-keygen -t "$KEY_TYPE" -f "$SELECTED_KEY" -N "$PASSPHRASE" < /dev/null; then
            mv "$bak_key" "$SELECTED_KEY"
            [[ -f "$bak_pub" ]] && mv "$bak_pub" "$SELECTED_KEY_PUB"
            die "Key generation failed; old key restored."
        fi
        # Temporarily strip passphrase to load into agent without SSH_ASKPASS
        if _key_strip_passphrase "$SELECTED_KEY" "$PASSPHRASE"; then
            if ssh-add "$SELECTED_KEY" < /dev/null 2>/dev/null; then
                AGENT_LOADED=true
                log "New key loaded into ssh-agent."
            fi
            _key_restore_passphrase "$SELECTED_KEY" "$PASSPHRASE" || \
                warn "Failed to restore new key passphrase; ${SELECTED_KEY} may be unencrypted."
        fi
    else
        echo "You will be prompted for a passphrase for the new key."
        if ! ssh-keygen -t "$KEY_TYPE" -f "$SELECTED_KEY"; then
            mv "$bak_key" "$SELECTED_KEY"
            [[ -f "$bak_pub" ]] && mv "$bak_pub" "$SELECTED_KEY_PUB"
            die "Key generation failed; old key restored."
        fi
    fi

    NEW_KEY="$SELECTED_KEY"
    NEW_KEY_PUB="$SELECTED_KEY_PUB"

    log "New key created: ${NEW_KEY}"
    REPORT_LINES+=("New key created: ${NEW_KEY}")

    local old_fp new_fp
    old_fp=$(ssh-keygen -lf "$bak_key" 2>/dev/null | awk '{print $1, $2}')
    new_fp=$(ssh-keygen -lf "$NEW_KEY_PUB" 2>/dev/null | awk '{print $1, $2}')
    REPORT_LINES+=("Old fingerprint: ${old_fp}")
    REPORT_LINES+=("New fingerprint: ${new_fp}")
}

# ---------------------------------------------------------------------------
# STEP 6 (local-only) — Print new key and manual instructions
# ---------------------------------------------------------------------------
step6_local_only() {
    local pub_content
    pub_content=$(cat "$NEW_KEY_PUB")
    echo ""
    info "--- Local Rotation Complete ---"
    echo ""
    echo "============================================"
    echo "  NEW PUBLIC KEY"
    echo "============================================"
    echo ""
    echo "$pub_content"
    echo ""
    echo "============================================"
    echo "  MANUAL DEPLOYMENT"
    echo "============================================"
    echo ""
    echo "Add the public key above to:"
    echo ""
    echo "  GitHub:    https://github.com/settings/keys"
    echo "  GitLab:    https://gitlab.com/-/profile/keys"
    echo "  Server:    append to ~/.ssh/authorized_keys"
    echo ""
    echo "Command for servers:"
    echo "  ssh USER@HOST \"mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '${pub_content}' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys\""
    echo ""
    REPORT_LINES+=("Local-only mode — new key printed above")
}

# ---------------------------------------------------------------------------
# STEP 6 (remote) — Update remote authorized_keys
# ---------------------------------------------------------------------------
step6_update_remote() {
    echo ""
    info "Step 6/11: Updating remote authorized_keys on ${#SERVERS[@]} server(s)..."

    local new_pub_content
    new_pub_content=$(cat "$NEW_KEY_PUB") || die "Cannot read new public key."

    local old_bak="${SELECTED_KEY}.${TIMESTAMP}.bak"
    local old_pub_content
    old_pub_content=$(ssh-keygen -y -f "$old_bak" 2>/dev/null) || die "Cannot extract old public key."
    local old_key_part
    old_key_part=$(echo "$old_pub_content" | awk '{print $1, $2}')

    local failed=()
    for server in "${SERVERS[@]}"; do
        echo ""
        info "Processing ${server} ..."

        local remote_bak=".ssh/authorized_keys.${TIMESTAMP}.bak"

        # -- ensure remote .ssh dir exists
        run_ssh_old_backup "$server" "mkdir -p .ssh && chmod 700 .ssh" 2>/dev/null || true

        # -- backup remote authorized_keys
        echo -n "  Backup remote authorized_keys ... "
        if run_ssh_old_backup "$server" "test -f .ssh/authorized_keys && cp -p .ssh/authorized_keys ${remote_bak} || true" 2>/dev/null; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}FAILED${NC}"
            fail "Cannot backup authorized_keys on ${server}. Skipping."
            REPORT_LINES+=("FAILED (backup): ${server}")
            failed+=("$server"); continue
        fi

        # -- download, modify, upload
        echo -n "  Update authorized_keys ... "
        local tmpfile
        tmpfile=$(mktemp) || { echo -e "${RED}FAILED${NC}"; fail "Cannot create temp file."; failed+=("$server"); continue; }

        if ! run_scp_old_backup "$server:.ssh/authorized_keys" "$tmpfile" 2>/dev/null; then
            echo -e "${YELLOW}empty/absent${NC} — creating new file"
            : > "$tmpfile"
        fi

        # Remove lines containing the old key data (key type + base64 payload)
        # This handles options prefix (command="...", etc.)
        local lines_before lines_after
        lines_before=$(wc -l < "$tmpfile")
        awk -v kp="$old_key_part" 'index($0, kp) == 0' "$tmpfile" > "${tmpfile}.new"
        lines_after=$(wc -l < "${tmpfile}.new")
        mv "${tmpfile}.new" "$tmpfile"

        if (( lines_before == lines_after )); then
            warn "Old key not found in authorized_keys on ${server} (may already be removed)."
        fi

        # Append new public key
        echo "$new_pub_content" >> "$tmpfile"

        if run_scp_old_backup "$tmpfile" "$server:.ssh/authorized_keys"; then
            run_ssh_old_backup "$server" "chmod 600 .ssh/authorized_keys" 2>/dev/null || true
            rm -f "$tmpfile"
            echo -e "${GREEN}OK${NC}"
            REPORT_LINES+=("UPDATED: ${server}")
        else
            rm -f "$tmpfile"
            echo -e "${RED}FAILED${NC}"
            fail "Cannot upload new authorized_keys to ${server}."
            REPORT_LINES+=("FAILED (upload): ${server}")
            failed+=("$server")
        fi
    done

    # Keep only successfully-updated servers
    local remaining=()
    for s in "${SERVERS[@]}"; do
        local skip=false
        for f in "${failed[@]}"; do [[ "$s" == "$f" ]] && { skip=true; break; } done
        $skip || remaining+=("$s")
    done
    SERVERS=("${remaining[@]}")

    [[ ${#SERVERS[@]} -gt 0 ]] || warn "No servers were successfully updated."
}

# ---------------------------------------------------------------------------
# STEP 7 — Test access with new key
# ---------------------------------------------------------------------------
step7_test_access() {
    echo ""
    info "Step 7/11: Testing access with new key..."

    local failed_servers=()
    for server in "${SERVERS[@]}"; do
        echo -n "  Testing ${server} ... "
        if run_ssh_new "$server" exit; then
            echo -e "${GREEN}OK${NC}"
            REPORT_LINES+=("ACCESS OK: ${server}")
        else
            echo -e "${RED}FAILED${NC}"
            fail "Access test failed for ${server}."
            REPORT_LINES+=("ACCESS FAILED: ${server}")
            failed_servers+=("$server")
        fi
    done

    if [[ ${#failed_servers[@]} -gt 0 ]]; then
        step8_recover "${failed_servers[@]}"
    fi
}

# ---------------------------------------------------------------------------
# STEP 8 — Recovery
# ---------------------------------------------------------------------------
step8_recover() {
    local failed_servers=("$@")
    echo ""
    info "Step 8/11: Attempting recovery for ${#failed_servers[@]} server(s)..."

    local still_failed=()
    for server in "${failed_servers[@]}"; do
        echo ""
        info "Trying recovery for ${server} ..."
        local remote_bak=".ssh/authorized_keys.${TIMESTAMP}.bak"

        # Try to restore backup
        echo -n "  Restore backup authorized_keys ... "
        if ssh "$server" "cp -p ${remote_bak} .ssh/authorized_keys && chmod 600 .ssh/authorized_keys" 2>/dev/null; then
            echo -e "${GREEN}OK${NC}"
            if run_ssh_old_backup "$server" exit; then
                log "Recovery OK for ${server} (old key restored)."
                REPORT_LINES+=("RECOVERED (old key restored): ${server}")
            else
                warn "Backup restored but old key test also failed on ${server}."
                REPORT_LINES+=("RECOVERED PARTIAL (backup restored but test failed): ${server}")
                still_failed+=("$server")
            fi
        else
            echo -e "${RED}FAILED${NC}"
            fail "Automatic recovery failed for ${server}."
            still_failed+=("$server")
        fi
    done

    if [[ ${#still_failed[@]} -gt 0 ]]; then
        echo ""
        warn "========== MANUAL RECOVERY REQUIRED =========="
        echo "Automatic recovery failed for:"
        for s in "${still_failed[@]}"; do echo "  - ${s}"; done
        echo ""
        echo "Using your open SSH session, run on each server:"
        for s in "${still_failed[@]}"; do
            echo ""
            echo "  ssh ${s}"
            echo "  cp ~/.ssh/authorized_keys.${TIMESTAMP}.bak ~/.ssh/authorized_keys"
            echo "  chmod 600 ~/.ssh/authorized_keys"
        done
        echo ""
        echo "Then verify:"
        for s in "${still_failed[@]}"; do
            echo "  ssh -i ${SELECTED_KEY}.${TIMESTAMP}.bak ${s}"
        done
        REPORT_LINES+=("MANUAL RECOVERY NEEDED: ${still_failed[*]}")
    fi

    # Remove still-failed from success list
    local remaining=()
    for s in "${SERVERS[@]}"; do
        local skip=false
        for f in "${still_failed[@]}"; do [[ "$s" == "$f" ]] && { skip=true; break; } done
        $skip || remaining+=("$s")
    done
    SERVERS=("${remaining[@]}")
}

# ---------------------------------------------------------------------------
# STEP 9 — Update ssh-agent
# ---------------------------------------------------------------------------
step9_update_agent() {
    echo ""
    info "Step 9/11: Updating ssh-agent..."

    local old_bak="${SELECTED_KEY}.${TIMESTAMP}.bak"

    if ! ssh-add -l >/dev/null 2>&1; then
        warn "ssh-agent not reachable. Skipping agent update."
        REPORT_LINES+=("ssh-agent: not reachable, skipped")
        return
    fi

    echo -n "  Remove old key from agent ... "
    if ssh-add -d "$old_bak" 2>/dev/null; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${YELLOW}not in agent${NC}"
    fi

    if [[ "$AGENT_LOADED" == true ]]; then
        echo -e "  ${GREEN}New key already loaded (from -p flag).${NC}"
        REPORT_LINES+=("ssh-agent: key loaded via -p")
    elif confirm "Add new key '${NEW_KEY}' to ssh-agent?"; then
        echo -n "  Add new key (you may be prompted for passphrase) ... "
        if ssh-add "$NEW_KEY" 2>/dev/null; then
            echo -e "${GREEN}OK${NC}"
            REPORT_LINES+=("ssh-agent: key added")
        else
            echo -e "${RED}FAILED${NC}"
            warn "Failed to add key to agent. Run manually: ssh-add ${NEW_KEY}"
            REPORT_LINES+=("ssh-agent: manual add required")
        fi
    else
        echo "  Skipped."
        REPORT_LINES+=("ssh-agent: skipped by user")
    fi
}

# ---------------------------------------------------------------------------
# STEP 10 — Cleanup remote backups
# ---------------------------------------------------------------------------
step10_cleanup() {
    echo ""
    info "Step 10/11: Cleaning up remote backups..."

    [[ ${#SERVERS[@]} -gt 0 ]] || { warn "No successfully updated servers. Keeping backups."; return; }

    confirm "Remove remote backup authorized_keys files?" Y || {
        info "Remote backups kept."
        REPORT_LINES+=("Cleanup: remote backups kept")
        return
    }

    local all_ok=true
    for server in "${SERVERS[@]}"; do
        local remote_bak=".ssh/authorized_keys.${TIMESTAMP}.bak"
        echo -n "  Removing backup from ${server} ... "
        if run_ssh_new "$server" "rm -f ${remote_bak}" 2>/dev/null; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}FAILED${NC}"
            fail "Failed to remove backup from ${server}"
            all_ok=false
        fi
    done

    if $all_ok; then
        log "Remote backups cleaned up."
        REPORT_LINES+=("Cleanup: remote backups removed")
    else
        REPORT_LINES+=("Cleanup: some servers failed, backups may remain")
    fi
}

# ---------------------------------------------------------------------------
# STEP 11 — Report
# ---------------------------------------------------------------------------
step11_report() {
    echo ""
    info "Step 11/11: Writing report..."

    {
        echo "============================================"
        echo " SSH Key Renew Report"
        echo " Generated: $(date)"
        echo "============================================"
        echo ""
        for line in "${REPORT_LINES[@]}"; do
            echo "  ${line}"
        done
        echo ""
        echo "============================================"
        echo " Local backups:"
        echo "  ${SELECTED_KEY}.${TIMESTAMP}.bak"
        if [[ -f "${SELECTED_KEY_PUB}.${TIMESTAMP}.bak" ]]; then
            echo "  ${SELECTED_KEY_PUB}.${TIMESTAMP}.bak"
        fi
        echo "  Log: ${LOGFILE}"
        echo "============================================"
    } > "$LOGFILE"

    cat "$LOGFILE"
    log "Report saved to ${LOGFILE}"
}

# ---------------------------------------------------------------------------
# MAIN
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    echo ""
    echo "============================================"
    echo "  SSH Key Renewal Tool"
    echo "============================================"
    echo ""

    mkdir -p "$SSH_DIR"

    if [[ "$YES_MODE" == true ]]; then
        [[ -n "$CLI_KEY" ]] || die "-y requires -k/--key to be set."
    fi

    if [[ -n "$CLI_KEY" ]]; then
        resolve_key "$CLI_KEY"
    else
        step1_select_key
    fi

    if [[ ${#SERVERS[@]} -eq 0 ]]; then
        step2_get_servers
    else
        log "Target servers: ${SERVERS[*]}"
        REPORT_LINES+=("Target servers: ${SERVERS[*]}")
    fi

    if [[ ${#SERVERS[@]} -eq 0 ]]; then
        LOCAL_ONLY=true
    fi

    if [[ "$LOCAL_ONLY" == true ]]; then
        step5_rotate_key
        step6_local_only
        step9_update_agent
        step11_report
    else
        step3_test_connectivity
        step4_contingency_check
        step5_rotate_key

        local old_bak="${SELECTED_KEY}.${TIMESTAMP}.bak"
        if [[ -n "$OLD_PASSPHRASE" ]]; then
            if _key_strip_passphrase "$old_bak" "$OLD_PASSPHRASE"; then
                OLD_STRIPPED=true
                log "Old key passphrase stripped for step 6."
            else
                warn "Failed to decrypt old key with provided -o passphrase."
            fi
        fi

        step6_update_remote
        step7_test_access

        if [[ "$OLD_STRIPPED" == true ]] && [[ -n "$OLD_PASSPHRASE" ]]; then
            _key_restore_passphrase "$old_bak" "$OLD_PASSPHRASE" || \
                warn "Failed to restore old key passphrase on ${old_bak}"
            unset OLD_PASSPHRASE
        fi

        step9_update_agent
        step10_cleanup
        step11_report
    fi

    echo ""
    echo -e "${GREEN}============================================${NC}"
    echo -e "${GREEN}  SSH key renewal complete!${NC}"
    echo -e "${GREEN}============================================${NC}"
    echo ""
    echo " Old key:  ${SELECTED_KEY}.${TIMESTAMP}.bak"
    echo " New key:  ${NEW_KEY}"
    echo " Report:   ${LOGFILE}"
}

main "$@"
