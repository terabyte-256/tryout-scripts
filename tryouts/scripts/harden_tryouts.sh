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
# PHASE 5: Sysctl Hardening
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
# PHASE 6: File Permission Check
#===============================================================================

check_file_permissions() {
    log_info "=== FILE PERMISSIONS CHECK ==="
    
    # Check critical files
    declare -A expected_perms
    expected_perms["/etc/passwd"]="644"
    expected_perms["/etc/shadow"]="640"
    expected_perms["/etc/group"]="644"
    expected_perms["/etc/sudoers"]="440"
    
    for file in "${!expected_perms[@]}"; do
        if [[ -f "$file" ]]; then
            local current
            current=$(stat -c "%a" "$file" 2>/dev/null || echo "???")
            local expected="${expected_perms[$file]}"
            
            if [[ "$current" != "$expected" ]]; then
                log_warn "$file has permissions $current (expected $expected)"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dry_run "chmod $expected $file"
                else
                    chmod "$expected" "$file"
                    log_success "Fixed permissions on $file"
                    ((CHANGES_MADE++)) || true
                fi
            else
                log_info "$file permissions OK ($current)"
            fi
        fi
    done
    
    echo ""
}

#===============================================================================
# PHASE 7: Service Verification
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
    
    # Run phases
    quick_triage
    audit_and_fix_passwords
    check_backdoors
    harden_ssh_safe
    apply_sysctl_hardening
    check_file_permissions
    verify_services
    
    # Summary
    print_summary
}

main "$@"
