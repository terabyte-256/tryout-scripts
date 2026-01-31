#!/bin/bash
#===============================================================================
# NCAE Tryouts Toolkit - Safe Hardening Script
# 
# This is a TRYOUTS-SPECIFIC hardening script designed to:
#   - NOT break scoring services
#   - Be safe to run under time pressure
#   - Default to DRY_RUN=1 (preview mode)
#   - Skip aggressive SSH hardening that could lock you out
#
# Usage:
#   DRY_RUN=1 ./harden_tryouts.sh          # Preview changes (DEFAULT)
#   DRY_RUN=0 ./harden_tryouts.sh          # Actually make changes
#   TEAM_NUMBER=6 DRY_RUN=0 ./harden_tryouts.sh  # Set team and run
#
#===============================================================================

set -euo pipefail

SCRIPT_NAME="harden_tryouts.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#===============================================================================
# Configuration (Tryouts-safe defaults)
#===============================================================================

# IMPORTANT: DRY_RUN=1 by default for tryouts safety
: "${DRY_RUN:=1}"
: "${QUIET:=0}"
: "${BACKUP_DIR:=/root/ncae_backups}"
: "${LOG_FILE:=/var/log/ncae_tryouts.log}"
: "${TEAM_NUMBER:=}"

# Tryouts-specific: Skip dangerous operations by default
: "${SKIP_SSH_PASSWORD_DISABLE:=1}"    # Don't disable password auth
: "${SKIP_FIREWALL_CHANGES:=1}"        # Don't modify firewall (use router script)
: "${SKIP_SERVICE_RESTARTS:=1}"        # Avoid service restarts when possible
: "${SKIP_PAM_HARDENING:=0}"           # PAM hardening is safe for tryouts

# Competition infrastructure (DO NOT BLOCK THESE)
COMP_JUMPHOST="172.18.12.15"
COMP_DNS="172.18.0.12"

# Counters
CHANGES_MADE=0
WARNINGS=0
ERRORS=0

#===============================================================================
# Logging Functions
#===============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info() {
    local msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $msg" >> "$LOG_FILE" 2>/dev/null || true
    [[ "$QUIET" -ne 1 ]] && echo -e "${BLUE}[INFO]${NC} $msg"
}

log_success() {
    local msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SUCCESS] $msg" >> "$LOG_FILE" 2>/dev/null || true
    [[ "$QUIET" -ne 1 ]] && echo -e "${GREEN}[SUCCESS]${NC} $msg"
}

log_warn() {
    local msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN] $msg" >> "$LOG_FILE" 2>/dev/null || true
    [[ "$QUIET" -ne 1 ]] && echo -e "${YELLOW}[WARN]${NC} $msg"
    ((WARNINGS++)) || true
}

log_error() {
    local msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $msg" >> "$LOG_FILE" 2>/dev/null || true
    echo -e "${RED}[ERROR]${NC} $msg" >&2
    ((ERRORS++)) || true
}

log_dry_run() {
    local msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [DRY_RUN] $msg" >> "$LOG_FILE" 2>/dev/null || true
    [[ "$QUIET" -ne 1 ]] && echo -e "${CYAN}[DRY_RUN]${NC} Would: $msg"
}

#===============================================================================
# OS Detection
#===============================================================================

detect_os() {
    OS_ID="unknown"
    PKG_MANAGER=""
    
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        OS_ID="${ID:-unknown}"
    fi
    
    case "$OS_ID" in
        ubuntu|debian)
            PKG_MANAGER="apt"
            ;;
        rocky|almalinux|centos|rhel|fedora)
            PKG_MANAGER="dnf"
            command -v dnf &>/dev/null || PKG_MANAGER="yum"
            ;;
    esac
    
    log_info "Detected OS: $OS_ID, Package Manager: $PKG_MANAGER"
}

#===============================================================================
# Root Check
#===============================================================================

require_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root!"
        exit 1
    fi
}

#===============================================================================
# Backup Functions
#===============================================================================

init_backup() {
    local backup_subdir="${1:-tryouts_hardening}"
    local timestamp
    timestamp=$(date '+%Y%m%d_%H%M%S')
    CURRENT_BACKUP_DIR="${BACKUP_DIR}/${backup_subdir}_${timestamp}"
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "mkdir -p $CURRENT_BACKUP_DIR"
    else
        mkdir -p "$CURRENT_BACKUP_DIR"
        log_info "Backup directory: $CURRENT_BACKUP_DIR"
    fi
}

backup_file() {
    local src="$1"
    local backup_name="${2:-$(basename "$src")}"
    
    [[ ! -f "$src" ]] && return 0
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "cp -p '$src' '$CURRENT_BACKUP_DIR/$backup_name'"
    else
        cp -p "$src" "$CURRENT_BACKUP_DIR/$backup_name"
        log_info "Backed up: $src"
    fi
}

#===============================================================================
# Backup Critical Files
#===============================================================================

backup_critical_files() {
    log_info "Backing up critical system files..."
    
    [[ -f /etc/passwd ]] && backup_file "/etc/passwd"
    [[ -f /etc/shadow ]] && backup_file "/etc/shadow"
    [[ -f /etc/group ]] && backup_file "/etc/group"
    [[ -f /etc/gshadow ]] && backup_file "/etc/gshadow"
    [[ -f /etc/sudoers ]] && backup_file "/etc/sudoers"
    
    if [[ -d /etc/sudoers.d ]]; then
        for sudoer_file in /etc/sudoers.d/*; do
            [[ -f "$sudoer_file" ]] && backup_file "$sudoer_file" "sudoers.d_$(basename "$sudoer_file")"
        done
    fi
    
    log_success "Critical files backed up"
}

#===============================================================================
# PHASE 1: Quick Triage (What's running?)
#===============================================================================

quick_triage() {
    log_info "=== QUICK TRIAGE (What services are running?) ==="
    
    echo ""
    log_info "Listening ports:"
    ss -tulnp 2>/dev/null | grep -E "LISTEN" | head -20
    
    echo ""
    log_info "Key services status:"
    for svc in sshd ssh named bind9 httpd apache2 nginx postgresql postgres; do
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            echo -e "  ${GREEN}●${NC} $svc is running"
        fi
    done
    
    echo ""
    log_info "Current users logged in:"
    who -a 2>/dev/null | head -10
    
    echo ""
}

#===============================================================================
# PHASE 2: Password Audit (CRITICAL - Do First!)
#===============================================================================

audit_and_fix_passwords() {
    log_info "=== PASSWORD AUDIT ==="
    
    # Check for empty passwords (CRITICAL!)
    log_info "Checking for users with empty passwords..."
    local empty_found=0
    while IFS=: read -r user pass _; do
        if [[ -z "$pass" ]] || [[ "$pass" == "" ]]; then
            log_error "CRITICAL: User '$user' has NO PASSWORD!"
            empty_found=1
        fi
    done < /etc/shadow 2>/dev/null || true
    
    if [[ "$empty_found" -eq 0 ]]; then
        log_success "No users with empty passwords found"
    fi
    
    # List users with passwords (potential targets)
    log_info "Users with passwords set:"
    awk -F: '($2!="!" && $2!="*" && $2!="!!" && $2!="") {print "  - " $1}' /etc/shadow 2>/dev/null
    
    # List users with login shells
    log_info "Users with login shells:"
    awk -F: '$NF ~ /sh$/ {print "  - " $1 " (" $NF ")"}' /etc/passwd
    
    # Check for UID 0 users (other than root)
    log_info "Users with UID 0:"
    local uid0_users
    uid0_users=$(awk -F: '$3==0 {print $1}' /etc/passwd)
    for user in $uid0_users; do
        if [[ "$user" != "root" ]]; then
            log_error "CRITICAL: '$user' has UID 0!"
        else
            log_info "  - root (expected)"
        fi
    done
    
    echo ""
}

#===============================================================================
# PHASE 3: Check for Obvious Backdoors
#===============================================================================

check_backdoors() {
    log_info "=== BACKDOOR CHECK ==="
    
    # Check /etc/profile.d/ for suspicious scripts
    log_info "Checking /etc/profile.d/ for suspicious content..."
    if [[ -d /etc/profile.d ]]; then
        for script in /etc/profile.d/*.sh; do
            [[ -f "$script" ]] || continue
            if grep -qE "(curl|wget|nc |ncat|netcat|bash -i|/dev/tcp|mkfifo|base64.*-d)" "$script" 2>/dev/null; then
                log_error "SUSPICIOUS: $script contains potential backdoor!"
                grep -nE "(curl|wget|nc |ncat|netcat|bash -i|/dev/tcp|mkfifo|base64)" "$script" 2>/dev/null | head -5
            fi
        done
    fi
    
    # Check cron for suspicious entries
    log_info "Checking cron for suspicious entries..."
    for cronfile in /etc/crontab /etc/cron.d/*; do
        [[ -f "$cronfile" ]] || continue
        if grep -qE "(curl|wget|nc |bash -i|/dev/tcp)" "$cronfile" 2>/dev/null; then
            log_error "SUSPICIOUS cron entry in: $cronfile"
        fi
    done
    
    # Check for unauthorized SSH keys
    log_info "Checking SSH authorized_keys files..."
    local keyfiles
    keyfiles=$(find /home /root -name "authorized_keys" -type f 2>/dev/null || true)
    for keyfile in $keyfiles; do
        local count
        count=$(grep -c "^ssh-" "$keyfile" 2>/dev/null || echo "0")
        log_info "  $keyfile: $count key(s)"
    done
    
    # Check /usr/local/bin and /usr/local/sbin
    log_info "Checking /usr/local/bin and /usr/local/sbin..."
    local suspicious_bins
    suspicious_bins=$(ls -la /usr/local/bin /usr/local/sbin 2>/dev/null | grep -v "^total" | grep -v "^d" | head -10 || true)
    if [[ -n "$suspicious_bins" ]]; then
        log_warn "Files in /usr/local/bin or /sbin (review manually):"
        echo "$suspicious_bins"
    fi
    
    # Check for executables in /tmp
    log_info "Checking for executables in /tmp..."
    local tmp_execs
    tmp_execs=$(find /tmp /var/tmp /dev/shm -type f -executable 2>/dev/null | head -10 || true)
    if [[ -n "$tmp_execs" ]]; then
        log_error "Executable files in temp directories:"
        echo "$tmp_execs"
    fi
    
    echo ""
}

#===============================================================================
# User and Group Integrity Checks
#===============================================================================

check_user_group_integrity() {
    log_info "=== USER AND GROUP INTEGRITY CHECKS ==="
    
    # Run pwck -r (read-only check)
    log_info "Running pwck -r (password file integrity check)..."
    if pwck -r 2>&1 | tee /tmp/pwck_tryouts.txt | grep -q "."; then
        log_warn "pwck reported issues:"
        cat /tmp/pwck_tryouts.txt | while IFS= read -r line; do
            log_warn "  $line"
        done
        
        # In non-DRY_RUN mode, attempt to fix
        if [[ "$DRY_RUN" -ne 1 ]]; then
            log_info "Attempting to fix password file issues..."
            if echo "" | pwck 2>&1; then
                log_success "Password file issues fixed"
                ((CHANGES_MADE++)) || true
            else
                log_error "Could not automatically fix all password file issues"
            fi
        fi
    else
        log_success "pwck: No issues found"
    fi
    rm -f /tmp/pwck_tryouts.txt 2>/dev/null || true
    
    # Run grpck -r (read-only check)
    log_info "Running grpck -r (group file integrity check)..."
    if grpck -r 2>&1 | tee /tmp/grpck_tryouts.txt | grep -q "."; then
        log_warn "grpck reported issues:"
        cat /tmp/grpck_tryouts.txt | while IFS= read -r line; do
            log_warn "  $line"
        done
        
        # In non-DRY_RUN mode, attempt to fix
        if [[ "$DRY_RUN" -ne 1 ]]; then
            log_info "Attempting to fix group file issues..."
            if echo "" | grpck 2>&1; then
                log_success "Group file issues fixed"
                ((CHANGES_MADE++)) || true
            else
                log_error "Could not automatically fix all group file issues"
            fi
        fi
    else
        log_success "grpck: No issues found"
    fi
    rm -f /tmp/grpck_tryouts.txt 2>/dev/null || true
    
    # Check for duplicate UIDs
    log_info "Checking for duplicate UIDs..."
    local dup_uids
    dup_uids=$(awk -F: '{print $3}' /etc/passwd | sort | uniq -d)
    if [[ -n "$dup_uids" ]]; then
        log_error "Duplicate UIDs found:"
        for uid in $dup_uids; do
            log_error "  UID $uid used by: $(awk -F: -v uid="$uid" '$3==uid {print $1}' /etc/passwd | tr '\n' ' ')"
        done
    else
        log_success "No duplicate UIDs found"
    fi
    
    # Check for duplicate GIDs
    log_info "Checking for duplicate GIDs..."
    local dup_gids
    dup_gids=$(awk -F: '{print $3}' /etc/group | sort | uniq -d)
    if [[ -n "$dup_gids" ]]; then
        log_error "Duplicate GIDs found:"
        for gid in $dup_gids; do
            log_error "  GID $gid used by: $(awk -F: -v gid="$gid" '$3==gid {print $1}' /etc/group | tr '\n' ' ')"
        done
    else
        log_success "No duplicate GIDs found"
    fi
    
    # Check for system accounts with interactive shells
    log_info "Checking for system accounts with interactive shells..."
    local found_issues=0
    while IFS=: read -r user _ uid _ _ _ shell; do
        if [[ "$uid" -lt 1000 ]] && [[ "$uid" -ne 0 ]]; then
            if [[ "$shell" == "/bin/bash" ]] || \
               [[ "$shell" == "/bin/sh" ]] || \
               [[ "$shell" == "/bin/zsh" ]]; then
                log_warn "System account '$user' (UID: $uid) has interactive shell: $shell"
                found_issues=1
                
                # In non-DRY_RUN mode, set to nologin for non-critical accounts
                if [[ "$DRY_RUN" -ne 1 ]] && \
                   [[ "$user" != "root" ]] && \
                   [[ "$user" != "sync" ]] && \
                   [[ "$user" != "shutdown" ]] && \
                   [[ "$user" != "halt" ]]; then
                    log_info "Setting shell to /usr/sbin/nologin for: $user"
                    usermod -s /usr/sbin/nologin "$user" 2>/dev/null || usermod -s /sbin/nologin "$user" 2>/dev/null || true
                    log_success "Changed shell for $user"
                    ((CHANGES_MADE++)) || true
                fi
            fi
        fi
    done < /etc/passwd
    
    if [[ "$found_issues" -eq 0 ]]; then
        log_success "No system accounts with interactive shells found"
    fi
    
    echo ""
}

#===============================================================================
# Sudo Configuration Audit
#===============================================================================

audit_sudo_configuration() {
    log_info "=== SUDO CONFIGURATION AUDIT ==="
    
    # Validate sudoers syntax
    log_info "Validating sudoers configuration..."
    if visudo -c -f /etc/sudoers &>/dev/null; then
        log_success "Main sudoers file syntax is valid"
    else
        log_error "CRITICAL: /etc/sudoers has syntax errors!"
        visudo -c -f /etc/sudoers 2>&1 | while IFS= read -r line; do
            log_error "  $line"
        done
        return
    fi
    
    # Check sudoers.d files
    if [[ -d /etc/sudoers.d ]]; then
        for sudoer_file in /etc/sudoers.d/*; do
            [[ -f "$sudoer_file" ]] || continue
            [[ "$(basename "$sudoer_file")" == "README" ]] && continue
            
            if visudo -c -f "$sudoer_file" &>/dev/null; then
                log_info "sudoers.d file valid: $(basename "$sudoer_file")"
            else
                log_error "CRITICAL: $sudoer_file has syntax errors!"
                visudo -c -f "$sudoer_file" 2>&1 | while IFS= read -r line; do
                    log_error "  $line"
                done
            fi
        done
    fi
    
    # Audit for risky patterns
    log_info "Auditing for risky sudo patterns..."
    
    # Check main sudoers file
    if [[ -f /etc/sudoers ]]; then
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line// }" ]] && continue
            
            if [[ "$line" =~ "ALL=(ALL:ALL) NOPASSWD: ALL" ]] || \
               [[ "$line" =~ "ALL=(ALL) NOPASSWD: ALL" ]]; then
                log_warn "RISKY: Unrestricted NOPASSWD entry: $line"
            elif [[ "$line" =~ "NOPASSWD:.*\*" ]]; then
                log_warn "RISKY: NOPASSWD with wildcards: $line"
            elif [[ "$line" =~ "ALL=(ALL)" ]] && [[ ! "$line" =~ ^%wheel ]] && [[ ! "$line" =~ ^%sudo ]]; then
                log_warn "BROAD: ALL=(ALL) for non-standard group: $line"
            fi
        done < /etc/sudoers
    fi
    
    # Check sudoers.d for risky patterns
    if [[ -d /etc/sudoers.d ]]; then
        for sudoer_file in /etc/sudoers.d/*; do
            [[ -f "$sudoer_file" ]] || continue
            [[ "$(basename "$sudoer_file")" == "README" ]] && continue
            
            while IFS= read -r line; do
                [[ "$line" =~ ^[[:space:]]*# ]] && continue
                [[ -z "${line// }" ]] && continue
                
                if [[ "$line" =~ "ALL=(ALL:ALL) NOPASSWD: ALL" ]] || \
                   [[ "$line" =~ "ALL=(ALL) NOPASSWD: ALL" ]]; then
                    log_warn "RISKY in $(basename "$sudoer_file"): $line"
                elif [[ "$line" =~ "NOPASSWD:.*\*" ]]; then
                    log_warn "RISKY in $(basename "$sudoer_file"): $line"
                fi
            done < "$sudoer_file"
        done
    fi
    
    echo ""
}

#===============================================================================
# Validate System State
#===============================================================================

validate_system_state() {
    log_info "=== VALIDATING SYSTEM STATE ==="
    
    local validation_ok=1
    
    # Validate critical file permissions
    declare -A expected
    expected["/etc/passwd"]="644:root:root"
    expected["/etc/shadow"]="640:root:shadow"
    expected["/etc/group"]="644:root:root"
    expected["/etc/gshadow"]="640:root:shadow"
    expected["/etc/sudoers"]="440:root:root"
    
    for file in "${!expected[@]}"; do
        if [[ -f "$file" ]]; then
            IFS=: read -r exp_perm exp_owner <<< "${expected[$file]}"
            local perm
            local owner
            perm=$(stat -c "%a" "$file" 2>/dev/null)
            owner=$(stat -c "%U:%G" "$file" 2>/dev/null)
            
            if [[ "$perm" != "$exp_perm" ]] || [[ "$owner" != "$exp_owner" ]]; then
                log_error "Validation failed for $file: $perm $owner (expected $exp_perm $exp_owner)"
                validation_ok=0
            fi
        fi
    done
    
    # Validate with pwck and grpck (allow warnings about missing directories)
    if ! pwck -r 2>&1 | grep -v "directory.*does not exist" | grep -v "no changes" | grep -q "."; then
        : # No critical issues
    else
        log_error "Validation: pwck reports critical issues"
        validation_ok=0
    fi
    
    if ! grpck -r 2>&1 | grep -v "no changes" | grep -q "."; then
        : # No issues
    else
        log_error "Validation: grpck reports issues"
        validation_ok=0
    fi
    
    # Validate sudoers
    if ! visudo -c -f /etc/sudoers &>/dev/null; then
        log_error "Validation: sudoers syntax invalid"
        validation_ok=0
    fi
    
    if [[ "$validation_ok" -eq 1 ]]; then
        log_success "All validation checks passed"
        return 0
    else
        log_error "VALIDATION FAILED - Consider restoring from: $CURRENT_BACKUP_DIR"
        return 1
    fi
}

#===============================================================================
# PHASE 4: Safe SSH Hardening (Tryouts-safe)
#===============================================================================

harden_ssh_safe() {
    log_info "=== SSH HARDENING (Tryouts-Safe Mode) ==="
    
    local sshd_config="/etc/ssh/sshd_config"
    [[ ! -f "$sshd_config" ]] && { log_warn "SSH config not found"; return; }
    
    backup_file "$sshd_config"
    
    # Create minimal hardening config
    local harden_file="/etc/ssh/sshd_config.d/99-ncae-tryouts.conf"
    
    # Tryouts-safe config: Does NOT disable password auth
    local harden_content="# NCAE Tryouts SSH Hardening
# Safe defaults that won't lock you out

PermitRootLogin no
PermitEmptyPasswords no
X11Forwarding no
MaxAuthTries 5
"

    # If user wants to disable password auth (NOT RECOMMENDED in tryouts)
    if [[ "$SKIP_SSH_PASSWORD_DISABLE" -ne 1 ]]; then
        log_warn "Adding PasswordAuthentication no - VERIFY SSH KEYS WORK FIRST!"
        harden_content="${harden_content}PasswordAuthentication no
"
    else
        log_info "Keeping PasswordAuthentication enabled (tryouts safety)"
        harden_content="${harden_content}# PasswordAuthentication is NOT disabled for tryouts safety
"
    fi
    
    # Check if already applied
    if [[ -f "$harden_file" ]]; then
        log_info "SSH hardening config already exists, checking..."
        if grep -q "NCAE Tryouts" "$harden_file"; then
            log_info "SSH hardening already applied (skipping)"
            return
        fi
    fi
    
    # Create config directory if needed
    mkdir -p /etc/ssh/sshd_config.d 2>/dev/null || true
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Create $harden_file with tryouts-safe SSH settings"
    else
        echo "$harden_content" > "$harden_file"
        chmod 600 "$harden_file"
        log_success "Created SSH hardening config: $harden_file"
        ((CHANGES_MADE++)) || true
        
        # Validate config
        if sshd -t 2>/dev/null; then
            log_success "SSH configuration valid"
            # Reload only if not skipping restarts
            if [[ "$SKIP_SERVICE_RESTARTS" -ne 1 ]]; then
                systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
                log_info "SSH service reloaded"
            else
                log_warn "Skipping SSH reload (SKIP_SERVICE_RESTARTS=1)"
                log_warn "Run 'systemctl reload sshd' manually when ready"
            fi
        else
            log_error "SSH configuration test failed! Removing hardening file..."
            rm -f "$harden_file"
        fi
    fi
    
    echo ""
}

#===============================================================================
# PHASE 5: PAM Configuration Hardening
#===============================================================================

harden_pam_tryouts() {
    if [[ "$SKIP_PAM_HARDENING" -eq 1 ]]; then
        log_info "Skipping PAM hardening (SKIP_PAM_HARDENING=1)"
        return
    fi
    
    log_info "=== PAM CONFIGURATION HARDENING ==="
    
    # Install required PAM modules if not present
    if [[ "$PKG_MANAGER" == "apt" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "apt install -y libpam-pwquality"
        else
            apt install -y libpam-pwquality &>/dev/null || log_warn "Could not install libpam-pwquality"
        fi
    elif [[ "$PKG_MANAGER" == "dnf" ]] || [[ "$PKG_MANAGER" == "yum" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "$PKG_MANAGER install -y libpwquality"
        else
            $PKG_MANAGER install -y libpwquality &>/dev/null || log_warn "Could not install libpwquality"
        fi
    fi
    
    # Configure PAM components
    configure_pam_faillock_tryouts
    configure_pam_pwquality_tryouts
    configure_pam_password_history_tryouts
    
    echo ""
}

configure_pam_faillock_tryouts() {
    log_info "Configuring PAM faillock (account lockout policy)..."
    
    local faillock_conf="/etc/security/faillock.conf"
    
    # Check if faillock is available
    if [[ ! -f "$faillock_conf" ]]; then
        log_warn "faillock.conf not found, may need to install libpam-faillock"
        log_warn "Skipping faillock configuration for tryouts safety"
        return
    fi
    
    # Backup existing config
    backup_file "$faillock_conf"
    
    # Expected faillock configuration (tryouts-safe: 5 attempts, 15 min)
    local expected_config="# NCAE Tryouts Faillock Configuration
# Lock account after 5 failed login attempts for 15 minutes

deny = 5
unlock_time = 900
audit
silent
"
    
    # Check if already configured
    if grep -q "NCAE Tryouts Faillock" "$faillock_conf" 2>/dev/null; then
        log_info "Faillock already configured (no changes needed)"
        return
    fi
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Append faillock configuration to $faillock_conf"
    else
        echo "" >> "$faillock_conf"
        echo "$expected_config" >> "$faillock_conf"
        log_success "Configured faillock: 5 attempts, 15 min lockout"
        ((CHANGES_MADE++)) || true
    fi
}

configure_pam_pwquality_tryouts() {
    log_info "Configuring PAM password quality requirements..."
    
    local pwquality_conf="/etc/security/pwquality.conf"
    
    if [[ ! -f "$pwquality_conf" ]]; then
        log_warn "pwquality.conf not found, skipping password quality hardening"
        return
    fi
    
    # Backup existing config
    backup_file "$pwquality_conf"
    
    # Expected password quality settings (tryouts-safe requirements)
    local expected_config="# NCAE Tryouts Password Quality Requirements

# Minimum password length
minlen = 12

# Require at least one digit
dcredit = -1

# Require at least one uppercase character
ucredit = -1

# Require at least one lowercase character
lcredit = -1

# Require at least one special character
ocredit = -1

# Maximum number of times the same character can repeat
maxrepeat = 3

# Maximum number of consecutive characters from the same character class
maxclassrepeat = 3

# Reject passwords that contain words from the dictionary
dictcheck = 1
"
    
    # Check if already configured
    if grep -q "NCAE Tryouts Password Quality" "$pwquality_conf" 2>/dev/null; then
        log_info "Password quality already configured (no changes needed)"
        return
    fi
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Append password quality configuration to $pwquality_conf"
    else
        echo "" >> "$pwquality_conf"
        echo "$expected_config" >> "$pwquality_conf"
        log_success "Configured password quality: 12+ chars, mixed case, digits, special chars"
        ((CHANGES_MADE++)) || true
    fi
}

configure_pam_password_history_tryouts() {
    log_info "Configuring PAM password history..."
    
    local password_file="/etc/pam.d/common-password"
    
    # For RHEL-based systems
    if [[ "$PKG_MANAGER" == "dnf" ]] || [[ "$PKG_MANAGER" == "yum" ]]; then
        password_file="/etc/pam.d/system-auth"
    fi
    
    if [[ ! -f "$password_file" ]]; then
        log_warn "PAM password file not found at $password_file"
        return
    fi
    
    # Backup existing config
    backup_file "$password_file"
    
    # Check if password history is already configured on the password pam_unix line
    if grep -qE "^password[[:space:]]+.*pam_unix\.so.* remember=" "$password_file" 2>/dev/null; then
        log_info "Password history already configured"
        return
    fi
    
    # Add password history to pam_unix line (only for password management)
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Add 'remember=5' to pam_unix.so password line in $password_file"
    else
        # Look for the password pam_unix.so line and add remember=5
        if grep -qE "^password[[:space:]]+.*[[:space:]]pam_unix\.so([[:space:]]|$)" "$password_file"; then
            sed -i -E '/^password[[:space:]]+.*[[:space:]]pam_unix\.so([[:space:]]|$)/ s/$/ remember=5/' "$password_file"
            log_success "Configured password history: remember last 5 passwords"
            ((CHANGES_MADE++)) || true
        else
            log_warn "Could not find password pam_unix.so line in $password_file"
        fi
    fi
}

#===============================================================================
# PHASE 6: Sysctl Hardening
#===============================================================================

apply_sysctl_hardening() {
    log_info "=== SYSCTL HARDENING ==="
    
    local sysctl_file="/etc/sysctl.d/99-ncae-tryouts.conf"
    
    # Check if already applied
    if [[ -f "$sysctl_file" ]] && grep -q "NCAE Tryouts" "$sysctl_file" 2>/dev/null; then
        log_info "Sysctl hardening already applied (skipping)"
        return
    fi
    
    local sysctl_content="# NCAE Tryouts Sysctl Hardening

# Ignore ICMP redirects
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0

# Ignore source-routed packets
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0

# Enable TCP SYN cookies
net.ipv4.tcp_syncookies = 1

# Disable ICMP redirect sending
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

# Enable reverse path filtering
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Create $sysctl_file with security settings"
    else
        echo "$sysctl_content" > "$sysctl_file"
        sysctl --system &>/dev/null || true
        log_success "Applied sysctl hardening"
        ((CHANGES_MADE++)) || true
    fi
    
    echo ""
}

#===============================================================================
# PHASE 7: File Permission Check
#===============================================================================

check_file_permissions() {
    log_info "=== FILE PERMISSIONS CHECK ==="
    
    # Check critical files
    declare -A expected_perms
    expected_perms["/etc/passwd"]="644:root:root"
    expected_perms["/etc/shadow"]="640:root:shadow"
    expected_perms["/etc/group"]="644:root:root"
    expected_perms["/etc/gshadow"]="640:root:shadow"
    expected_perms["/etc/sudoers"]="440:root:root"
    
    for file in "${!expected_perms[@]}"; do
        if [[ -f "$file" ]]; then
            IFS=: read -r expected_perm expected_owner <<< "${expected_perms[$file]}"
            local current_perm
            local current_owner
            current_perm=$(stat -c "%a" "$file" 2>/dev/null || echo "???")
            current_owner=$(stat -c "%U:%G" "$file" 2>/dev/null || echo "???")
            
            # Check permissions
            if [[ "$current_perm" != "$expected_perm" ]]; then
                log_warn "$file has permissions $current_perm (expected $expected_perm)"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dry_run "chmod $expected_perm $file"
                else
                    chmod "$expected_perm" "$file"
                    log_success "Fixed permissions on $file"
                    ((CHANGES_MADE++)) || true
                fi
            else
                log_info "$file permissions OK ($current_perm)"
            fi
            
            # Check ownership
            if [[ "$current_owner" != "$expected_owner" ]]; then
                log_warn "$file has ownership $current_owner (expected $expected_owner)"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dry_run "chown $expected_owner $file"
                else
                    chown "$expected_owner" "$file"
                    log_success "Fixed ownership on $file"
                    ((CHANGES_MADE++)) || true
                fi
            else
                log_info "$file ownership OK ($current_owner)"
            fi
        fi
    done
    
    # Check /etc/sudoers.d directory
    if [[ -d /etc/sudoers.d ]]; then
        local dir_perm
        local dir_owner
        dir_perm=$(stat -c "%a" /etc/sudoers.d 2>/dev/null || echo "???")
        dir_owner=$(stat -c "%U:%G" /etc/sudoers.d 2>/dev/null || echo "???")
        
        if [[ "$dir_perm" != "750" ]]; then
            log_warn "/etc/sudoers.d has permissions $dir_perm (expected 750)"
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log_dry_run "chmod 750 /etc/sudoers.d"
            else
                chmod 750 /etc/sudoers.d
                log_success "Fixed permissions on /etc/sudoers.d"
                ((CHANGES_MADE++)) || true
            fi
        else
            log_info "/etc/sudoers.d permissions OK ($dir_perm)"
        fi
        
        if [[ "$dir_owner" != "root:root" ]]; then
            log_warn "/etc/sudoers.d has ownership $dir_owner (expected root:root)"
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log_dry_run "chown root:root /etc/sudoers.d"
            else
                chown root:root /etc/sudoers.d
                log_success "Fixed ownership on /etc/sudoers.d"
                ((CHANGES_MADE++)) || true
            fi
        else
            log_info "/etc/sudoers.d ownership OK ($dir_owner)"
        fi
        
        # Check individual files in sudoers.d
        for sudoer_file in /etc/sudoers.d/*; do
            [[ -f "$sudoer_file" ]] || continue
            [[ "$(basename "$sudoer_file")" == "README" ]] && continue
            
            local file_perm
            local file_owner
            file_perm=$(stat -c "%a" "$sudoer_file" 2>/dev/null || echo "???")
            file_owner=$(stat -c "%U:%G" "$sudoer_file" 2>/dev/null || echo "???")
            
            if [[ "$file_perm" != "440" ]]; then
                log_warn "$(basename "$sudoer_file") has permissions $file_perm (expected 440)"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dry_run "chmod 440 $sudoer_file"
                else
                    chmod 440 "$sudoer_file"
                    log_success "Fixed permissions on $sudoer_file"
                    ((CHANGES_MADE++)) || true
                fi
            fi
            
            if [[ "$file_owner" != "root:root" ]]; then
                log_warn "$(basename "$sudoer_file") has ownership $file_owner (expected root:root)"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dry_run "chown root:root $sudoer_file"
                else
                    chown root:root "$sudoer_file"
                    log_success "Fixed ownership on $sudoer_file"
                    ((CHANGES_MADE++)) || true
                fi
            fi
        done
    fi
    
    echo ""
}

#===============================================================================
# PHASE 8: Service Verification
#===============================================================================

verify_services() {
    log_info "=== SERVICE VERIFICATION ==="
    log_info "Verifying critical services are still running..."
    
    local all_ok=1
    
    # SSH
    if systemctl is-active --quiet sshd 2>/dev/null || systemctl is-active --quiet ssh 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} SSH is running"
    else
        echo -e "  ${RED}✗${NC} SSH is NOT running!"
        all_ok=0
    fi
    
    # Check other common services
    for svc in named bind9 httpd apache2 nginx postgresql; do
        if systemctl is-enabled --quiet "$svc" 2>/dev/null; then
            if systemctl is-active --quiet "$svc" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} $svc is running"
            else
                echo -e "  ${RED}✗${NC} $svc is enabled but NOT running!"
                all_ok=0
            fi
        fi
    done
    
    if [[ "$all_ok" -eq 1 ]]; then
        log_success "All detected services are running"
    else
        log_error "Some services are not running - CHECK SCOREBOARD!"
    fi
    
    echo ""
}

#===============================================================================
# PHASE 9: Firewall Hardening
#===============================================================================

# Detect active firewall
detect_firewall() {
    FIREWALL_TYPE=""
    
    if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld 2>/dev/null; then
        FIREWALL_TYPE="firewalld"
    elif command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        FIREWALL_TYPE="ufw"
    elif command -v iptables &>/dev/null; then
        FIREWALL_TYPE="iptables"
    fi
    
    log_info "Detected firewall: ${FIREWALL_TYPE:-none}"
    export FIREWALL_TYPE
}

# Install package helper
install_package() {
    local package="$1"
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Install package: $package"
        return
    fi
    
    if command -v apt-get &>/dev/null; then
        if ! dpkg -l | grep -q "^ii  $package "; then
            log_info "Installing $package..."
            apt-get install -y "$package" &>/dev/null || true
        fi
    elif command -v yum &>/dev/null; then
        if ! rpm -q "$package" &>/dev/null; then
            log_info "Installing $package..."
            yum install -y "$package" &>/dev/null || true
        fi
    elif command -v dnf &>/dev/null; then
        if ! rpm -q "$package" &>/dev/null; then
            log_info "Installing $package..."
            dnf install -y "$package" &>/dev/null || true
        fi
    fi
}

# Check if system is Debian-based
is_debian_based() {
    [[ -f /etc/debian_version ]]
}

setup_basic_firewall() {
    if [[ "$SKIP_FIREWALL_CHANGES" -eq 1 ]]; then
        log_info "=== FIREWALL STATUS (SKIP_FIREWALL_CHANGES=1) ==="
        log_info "Skipping firewall configuration (use router script if needed)"
        detect_firewall
        case "$FIREWALL_TYPE" in
            firewalld)
                log_info "firewalld is active"
                ;;
            ufw)
                log_info "UFW is active"
                ;;
            iptables)
                log_info "iptables is present"
                ;;
            *)
                log_warn "No active firewall detected"
                ;;
        esac
        return
    fi
    
    log_info "=== FIREWALL HARDENING ==="
    
    detect_firewall
    
    case "$FIREWALL_TYPE" in
        firewalld)
            log_info "firewalld is active - no changes made"
            # firewalld configuration is handled by router script
            ;;
        ufw)
            log_info "UFW is active"
            configure_ufw
            ;;
        iptables)
            log_info "iptables is present (no firewall daemon)"
            # Try to install and configure UFW on Debian-based systems
            if is_debian_based; then
                log_info "Installing UFW for better firewall management..."
                install_package "ufw"
                detect_firewall  # Re-detect after installation
                if [[ "$FIREWALL_TYPE" == "ufw" ]]; then
                    configure_ufw
                fi
            else
                log_warn "Consider configuring iptables rules manually"
            fi
            ;;
        *)
            log_warn "No active firewall detected!"
            # Try to install UFW on Debian-based systems
            if is_debian_based; then
                log_info "Installing UFW for firewall protection..."
                install_package "ufw"
                detect_firewall  # Re-detect after installation
                if [[ "$FIREWALL_TYPE" == "ufw" ]]; then
                    configure_ufw
                fi
            else
                log_warn "Please install and configure a firewall manually"
                ((WARNINGS++)) || true
            fi
            ;;
    esac
    
    echo ""
}

# Configure UFW Firewall
configure_ufw() {
    log_info "Configuring UFW firewall..."
    
    # Check if UFW is already enabled
    local ufw_status
    ufw_status=$(ufw status 2>/dev/null | head -1 || echo "Status: inactive")
    
    if echo "$ufw_status" | grep -q "Status: active"; then
        log_info "UFW is already active"
        # Still ensure SSH is allowed
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 22/tcp (ensure SSH access)"
        else
            ufw allow 22/tcp comment 'SSH access' 2>/dev/null || true
            log_info "Verified SSH (port 22) is allowed"
        fi
        return
    fi
    
    log_info "Setting up UFW with secure defaults..."
    
    # Step 1: Set default policies (deny incoming, allow outgoing)
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "ufw default deny incoming"
        log_dry_run "ufw default allow outgoing"
    else
        ufw --force default deny incoming 2>/dev/null || true
        log_success "Set default policy: deny incoming"
        ufw --force default allow outgoing 2>/dev/null || true
        log_success "Set default policy: allow outgoing"
        ((CHANGES_MADE++)) || true
    fi
    
    # Step 2: Allow SSH before enabling (prevent lockout)
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "ufw allow 22/tcp (SSH - prevent lockout)"
    else
        ufw allow 22/tcp comment 'SSH access' 2>/dev/null || true
        log_success "Allowed SSH (port 22/tcp) - prevents lockout"
        ((CHANGES_MADE++)) || true
    fi
    
    # Step 3: Check for other services that need firewall rules
    # Allow HTTP if web server is detected
    if systemctl is-active --quiet apache2 2>/dev/null || systemctl is-active --quiet httpd 2>/dev/null || systemctl is-active --quiet nginx 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 80/tcp (HTTP - web server detected)"
            log_dry_run "ufw allow 443/tcp (HTTPS - web server detected)"
        else
            ufw allow 80/tcp comment 'HTTP' 2>/dev/null || true
            ufw allow 443/tcp comment 'HTTPS' 2>/dev/null || true
            log_success "Allowed HTTP/HTTPS (ports 80,443) - web server detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Allow DNS if BIND is detected
    if systemctl is-active --quiet named 2>/dev/null || systemctl is-active --quiet bind9 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 53/tcp (DNS - BIND detected)"
            log_dry_run "ufw allow 53/udp (DNS - BIND detected)"
        else
            ufw allow 53/tcp comment 'DNS' 2>/dev/null || true
            ufw allow 53/udp comment 'DNS' 2>/dev/null || true
            log_success "Allowed DNS (port 53) - BIND server detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Allow PostgreSQL if detected
    if systemctl is-active --quiet postgresql 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 5432/tcp (PostgreSQL detected)"
        else
            ufw allow 5432/tcp comment 'PostgreSQL' 2>/dev/null || true
            log_success "Allowed PostgreSQL (port 5432) - database detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Allow MySQL/MariaDB if detected
    if systemctl is-active --quiet mysqld 2>/dev/null || systemctl is-active --quiet mariadb 2>/dev/null || systemctl is-active --quiet mysql 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 3306/tcp (MySQL/MariaDB detected)"
        else
            ufw allow 3306/tcp comment 'MySQL' 2>/dev/null || true
            log_success "Allowed MySQL/MariaDB (port 3306) - database detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Allow FTP if detected
    if systemctl is-active --quiet vsftpd 2>/dev/null || systemctl is-active --quiet proftpd 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 21/tcp (FTP detected)"
        else
            ufw allow 21/tcp comment 'FTP' 2>/dev/null || true
            log_success "Allowed FTP (port 21) - FTP server detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Allow Samba if detected
    if systemctl is-active --quiet smbd 2>/dev/null || systemctl is-active --quiet smb 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "ufw allow 445/tcp (Samba detected)"
            log_dry_run "ufw allow 139/tcp (Samba detected)"
        else
            ufw allow 445/tcp comment 'Samba' 2>/dev/null || true
            ufw allow 139/tcp comment 'Samba' 2>/dev/null || true
            log_success "Allowed Samba (ports 139,445) - Samba server detected"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Step 4: Enable UFW non-interactively
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "ufw --force enable (non-interactive)"
    else
        # Use --force to enable without prompting
        ufw --force enable 2>/dev/null || true
        log_success "Enabled UFW firewall (non-interactive)"
        ((CHANGES_MADE++)) || true
    fi
    
    # Step 5: Display final configuration
    if [[ "$DRY_RUN" -ne 1 ]]; then
        log_info "UFW configuration complete"
    fi
}

#===============================================================================
# Summary
#===============================================================================

print_summary() {
    echo ""
    echo "=========================================="
    echo "  NCAE Tryouts Hardening Summary"
    echo "=========================================="
    echo "  Changes Made:  $CHANGES_MADE"
    echo "  Warnings:      $WARNINGS"
    echo "  Errors:        $ERRORS"
    if [[ -n "${CURRENT_BACKUP_DIR:-}" ]] && [[ "$DRY_RUN" -ne 1 ]]; then
        echo "  Backup Dir:    $CURRENT_BACKUP_DIR"
    fi
    echo "=========================================="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo ""
        echo -e "${CYAN}  DRY RUN MODE - No changes were made${NC}"
        echo "  Run with DRY_RUN=0 to apply changes"
        echo "=========================================="
    fi
    
    echo ""
    echo "NEXT STEPS:"
    echo "  1. Check the scoreboard"
    echo "  2. Change passwords for all users"
    echo "  3. Review and remove any backdoors found"
    echo "  4. Run router_tryouts.sh if you have router access"
    echo ""
}

#===============================================================================
# Main
#===============================================================================

main() {
    require_root
    
    # Initialize log
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    
    echo "=========================================="
    echo "  NCAE Tryouts - Safe Hardening Script"
    echo "=========================================="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo -e "${CYAN}  Running in DRY RUN mode (preview only)${NC}"
        echo "  Use DRY_RUN=0 to apply changes"
    fi
    echo ""
    
    detect_os
    
    # Get team number if not set
    if [[ -z "$TEAM_NUMBER" ]]; then
        echo -n "Enter your team number: "
        read -r TEAM_NUMBER
    fi
    log_info "Team number: $TEAM_NUMBER"
    
    # Initialize backup
    init_backup "tryouts_hardening"
    
    # Backup critical files
    backup_critical_files
    
    # Run phases
    quick_triage
    audit_and_fix_passwords
    check_user_group_integrity
    check_backdoors
    audit_sudo_configuration
    harden_ssh_safe
    harden_pam_tryouts
    apply_sysctl_hardening
    check_file_permissions
    setup_basic_firewall
    verify_services
    
    # Validate if not in DRY_RUN mode
    if [[ "$DRY_RUN" -ne 1 ]]; then
        if ! validate_system_state; then
            log_error "System validation failed!"
            log_error "Backup available at: $CURRENT_BACKUP_DIR"
            print_summary
            exit 1
        fi
    fi
    
    # Summary
    print_summary
}

main "$@"
