#!/bin/bash
#===============================================================================
# NCAE Tryouts Toolkit - DNS Configuration Script
# 
# This is a TRYOUTS-SPECIFIC DNS script designed to:
#   - Configure BIND DNS safely for tryouts
#   - Not break existing DNS functionality
#   - Default to DRY_RUN=1 (preview mode)
#
# Usage:
#   DRY_RUN=1 TEAM_NUMBER=6 ./dns_tryouts.sh    # Preview changes
#   DRY_RUN=0 TEAM_NUMBER=6 ./dns_tryouts.sh    # Actually make changes
#
#===============================================================================

set -euo pipefail

SCRIPT_NAME="dns_tryouts.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#===============================================================================
# Configuration
#===============================================================================

: "${DRY_RUN:=1}"
: "${QUIET:=0}"
: "${BACKUP_DIR:=/root/ncae_backups}"
: "${LOG_FILE:=/var/log/ncae_tryouts.log}"
: "${TEAM_NUMBER:=}"
: "${SKIP_SERVICE_RESTARTS:=0}"

# Counters
CHANGES_MADE=0
WARNINGS=0
ERRORS=0

# Paths (will be set by detect_bind_paths)
BIND_CONFIG_DIR=""
BIND_ZONES_DIR=""
BIND_USER=""
BIND_SERVICE=""
NAMED_CONF=""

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
    [[ "$QUIET" -ne 1 ]] && echo -e "${CYAN}[DRY_RUN]${NC} Would: $msg"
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
# OS Detection
#===============================================================================

detect_os() {
    OS_ID="unknown"
    
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        OS_ID="${ID:-unknown}"
    fi
    
    log_info "Detected OS: $OS_ID"
}

is_debian_based() {
    [[ "$OS_ID" == "ubuntu" ]] || [[ "$OS_ID" == "debian" ]]
}

is_rhel_based() {
    [[ "$OS_ID" == "rocky" ]] || [[ "$OS_ID" == "almalinux" ]] || \
    [[ "$OS_ID" == "centos" ]] || [[ "$OS_ID" == "rhel" ]] || [[ "$OS_ID" == "fedora" ]]
}

#===============================================================================
# Detect BIND Paths
#===============================================================================

detect_bind_paths() {
    log_info "Detecting BIND installation..."
    
    if is_debian_based; then
        BIND_CONFIG_DIR="/etc/bind"
        BIND_ZONES_DIR="/etc/bind/zones"
        BIND_USER="bind"
        BIND_SERVICE="named"
        NAMED_CONF="/etc/bind/named.conf"
        
        # Fallback for service name
        if ! systemctl list-unit-files | grep -q "^named.service"; then
            BIND_SERVICE="bind9"
        fi
    elif is_rhel_based; then
        BIND_CONFIG_DIR="/etc"
        BIND_ZONES_DIR="/var/named/zones"
        BIND_USER="named"
        BIND_SERVICE="named"
        NAMED_CONF="/etc/named.conf"
    else
        log_error "Unsupported OS: $OS_ID"
        exit 1
    fi
    
    log_info "BIND config: $NAMED_CONF"
    log_info "Zones directory: $BIND_ZONES_DIR"
    log_info "Service name: $BIND_SERVICE"
}

#===============================================================================
# Backup Functions
#===============================================================================

init_backup() {
    local backup_subdir="${1:-tryouts_dns}"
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
    [[ ! -f "$src" ]] && return 0
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Backup $src"
    else
        cp -p "$src" "$CURRENT_BACKUP_DIR/"
        log_info "Backed up: $src"
    fi
}

backup_directory() {
    local src="$1"
    [[ ! -d "$src" ]] && return 0
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Backup directory $src"
    else
        cp -rp "$src" "$CURRENT_BACKUP_DIR/"
        log_info "Backed up directory: $src"
    fi
}

#===============================================================================
# Check Current DNS Status
#===============================================================================

check_dns_status() {
    log_info "=== DNS SERVICE STATUS ==="
    
    # Check if service is running
    if systemctl is-active --quiet "$BIND_SERVICE" 2>/dev/null; then
        echo -e "  ${GREEN}●${NC} $BIND_SERVICE is running"
    else
        echo -e "  ${YELLOW}○${NC} $BIND_SERVICE is NOT running"
    fi
    
    # Check if listening on port 53
    if ss -tulnp 2>/dev/null | grep -q ":53 "; then
        log_info "DNS is listening on port 53"
    else
        log_warn "Nothing listening on port 53"
    fi
    
    # Quick DNS test
    if command -v nslookup &>/dev/null; then
        log_info "Testing local DNS resolution..."
        if nslookup localhost 127.0.0.1 &>/dev/null; then
            log_success "Local DNS responds"
        else
            log_warn "Local DNS not responding"
        fi
    fi
    
    echo ""
}

#===============================================================================
# Create Zones Directory
#===============================================================================

create_zones_directory() {
    log_info "Ensuring zones directory exists..."
    
    if [[ -d "$BIND_ZONES_DIR" ]]; then
        log_info "Zones directory exists: $BIND_ZONES_DIR"
        return
    fi
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "mkdir -p $BIND_ZONES_DIR"
        log_dry_run "chown $BIND_USER:$BIND_USER $BIND_ZONES_DIR"
    else
        mkdir -p "$BIND_ZONES_DIR"
        chown "$BIND_USER:$BIND_USER" "$BIND_ZONES_DIR"
        chmod 750 "$BIND_ZONES_DIR"
        log_success "Created zones directory"
        ((CHANGES_MADE++)) || true
    fi
}

#===============================================================================
# Generate Serial Number
#===============================================================================

get_serial() {
    date +%Y%m%d01
}

#===============================================================================
# Create Named.conf
#===============================================================================

create_named_conf() {
    log_info "=== CONFIGURING NAMED.CONF ==="
    
    backup_file "$NAMED_CONF"
    
    local internal_network="192.168.${TEAM_NUMBER}.0/24"
    local external_network="172.18.0.0/16"
    local serial
    serial=$(get_serial)
    
    local config_content
    
    if is_debian_based; then
        config_content="// NCAE Tryouts DNS Configuration - Team $TEAM_NUMBER
// Generated by dns_tryouts.sh

acl \"trusted\" {
    localhost;
    ${internal_network};
    ${external_network};
};

options {
    directory \"/var/cache/bind\";
    
    allow-update { none; };
    allow-query { any; };
    allow-recursion { trusted; };
    allow-transfer { none; };
    
    dnssec-validation auto;
    minimal-responses yes;
    
    listen-on { any; };
    listen-on-v6 { none; };
};

// External zone
zone \"team${TEAM_NUMBER}.ncaecybergames.org\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/forward.external\";
    allow-update { none; };
};

zone \"13.18.172.in-addr.arpa\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/reverse.external\";
    allow-update { none; };
};

// Internal zone
zone \"team${TEAM_NUMBER}.net\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/forward.internal\";
    allow-update { none; };
};

zone \"${TEAM_NUMBER}.168.192.in-addr.arpa\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/reverse.internal\";
    allow-update { none; };
};

include \"/etc/bind/named.conf.default-zones\";
"
    else
        # RHEL-based
        config_content="// NCAE Tryouts DNS Configuration - Team $TEAM_NUMBER
// Generated by dns_tryouts.sh

acl \"trusted\" {
    localhost;
    ${internal_network};
    ${external_network};
};

options {
    directory \"/var/named\";
    
    allow-update { none; };
    allow-query { any; };
    allow-recursion { trusted; };
    allow-transfer { none; };
    
    dnssec-validation auto;
    minimal-responses yes;
    
    listen-on { any; };
    listen-on-v6 { none; };
};

// External zone
zone \"team${TEAM_NUMBER}.ncaecybergames.org\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/forward.external\";
    allow-update { none; };
};

zone \"13.18.172.in-addr.arpa\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/reverse.external\";
    allow-update { none; };
};

// Internal zone
zone \"team${TEAM_NUMBER}.net\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/forward.internal\";
    allow-update { none; };
};

zone \"${TEAM_NUMBER}.168.192.in-addr.arpa\" IN {
    type master;
    file \"${BIND_ZONES_DIR}/reverse.internal\";
    allow-update { none; };
};
"
    fi
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Write named.conf configuration"
    else
        echo "$config_content" > "$NAMED_CONF"
        chmod 640 "$NAMED_CONF"
        chown root:"$BIND_USER" "$NAMED_CONF"
        log_success "Created named.conf"
        ((CHANGES_MADE++)) || true
    fi
}

#===============================================================================
# Create Zone Files
#===============================================================================

create_zone_files() {
    log_info "=== CREATING ZONE FILES ==="
    
    local serial
    serial=$(get_serial)
    
    # Forward external zone (teamX.ncaecybergames.org)
    local forward_external="\$TTL 86400
@   IN  SOA  ns1.team${TEAM_NUMBER}.ncaecybergames.org. root.team${TEAM_NUMBER}.ncaecybergames.org. (
        ${serial}       ; Serial
        604800          ; Refresh
        86400           ; Retry
        2419200         ; Expire
        86400 )         ; Negative Cache TTL
;
@       IN  NS  ns1.team${TEAM_NUMBER}.ncaecybergames.org.
ns1     IN  A   172.18.13.${TEAM_NUMBER}
www     IN  A   172.18.13.${TEAM_NUMBER}
shell   IN  A   172.18.14.${TEAM_NUMBER}
files   IN  A   172.18.14.${TEAM_NUMBER}
"

    # Reverse external zone
    local reverse_external="\$TTL 86400
@   IN  SOA  ns1.team${TEAM_NUMBER}.ncaecybergames.org. root.team${TEAM_NUMBER}.ncaecybergames.org. (
        ${serial}       ; Serial
        604800          ; Refresh
        86400           ; Retry
        2419200         ; Expire
        86400 )         ; Negative Cache TTL
;
@               IN  NS  ns1.team${TEAM_NUMBER}.ncaecybergames.org.
${TEAM_NUMBER}.13   IN  PTR ns1.team${TEAM_NUMBER}.ncaecybergames.org.
${TEAM_NUMBER}.13   IN  PTR www.team${TEAM_NUMBER}.ncaecybergames.org.
${TEAM_NUMBER}.14   IN  PTR shell.team${TEAM_NUMBER}.ncaecybergames.org.
${TEAM_NUMBER}.14   IN  PTR files.team${TEAM_NUMBER}.ncaecybergames.org.
"

    # Forward internal zone (teamX.net)
    local forward_internal="\$TTL 86400
@   IN  SOA  ns1.team${TEAM_NUMBER}.net. root.team${TEAM_NUMBER}.net. (
        ${serial}       ; Serial
        604800          ; Refresh
        86400           ; Retry
        2419200         ; Expire
        86400 )         ; Negative Cache TTL
;
@       IN  NS  ns1.team${TEAM_NUMBER}.net.
ns1     IN  A   192.168.${TEAM_NUMBER}.12
www     IN  A   192.168.${TEAM_NUMBER}.5
db      IN  A   192.168.${TEAM_NUMBER}.7
db1     IN  A   192.168.${TEAM_NUMBER}.7
"

    # Reverse internal zone
    local reverse_internal="\$TTL 86400
@   IN  SOA  ns1.team${TEAM_NUMBER}.net. root.team${TEAM_NUMBER}.net. (
        ${serial}       ; Serial
        604800          ; Refresh
        86400           ; Retry
        2419200         ; Expire
        86400 )         ; Negative Cache TTL
;
@       IN  NS  ns1.team${TEAM_NUMBER}.net.
12      IN  PTR ns1.team${TEAM_NUMBER}.net.
5       IN  PTR www.team${TEAM_NUMBER}.net.
7       IN  PTR db.team${TEAM_NUMBER}.net.
"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Create zone files in $BIND_ZONES_DIR"
    else
        echo "$forward_external" > "${BIND_ZONES_DIR}/forward.external"
        echo "$reverse_external" > "${BIND_ZONES_DIR}/reverse.external"
        echo "$forward_internal" > "${BIND_ZONES_DIR}/forward.internal"
        echo "$reverse_internal" > "${BIND_ZONES_DIR}/reverse.internal"
        
        chown -R "$BIND_USER:$BIND_USER" "$BIND_ZONES_DIR"
        chmod 750 "$BIND_ZONES_DIR"
        find "$BIND_ZONES_DIR" -type f -exec chmod 640 {} \;
        
        log_success "Created zone files"
        ((CHANGES_MADE++)) || true
    fi
}

#===============================================================================
# Validate Configuration
#===============================================================================

validate_config() {
    log_info "=== VALIDATING CONFIGURATION ==="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "named-checkconf and named-checkzone validation"
        return
    fi
    
    # Check named.conf
    if named-checkconf "$NAMED_CONF" 2>&1; then
        log_success "named.conf syntax is valid"
    else
        log_error "named.conf has syntax errors!"
        return 1
    fi
    
    # Check zone files
    if [[ -f "${BIND_ZONES_DIR}/forward.internal" ]]; then
        if named-checkzone "team${TEAM_NUMBER}.net" "${BIND_ZONES_DIR}/forward.internal" &>/dev/null; then
            log_success "Internal zone file is valid"
        else
            log_error "Internal zone file has errors!"
        fi
    fi
    
    if [[ -f "${BIND_ZONES_DIR}/forward.external" ]]; then
        if named-checkzone "team${TEAM_NUMBER}.ncaecybergames.org" "${BIND_ZONES_DIR}/forward.external" &>/dev/null; then
            log_success "External zone file is valid"
        else
            log_error "External zone file has errors!"
        fi
    fi
}

#===============================================================================
# Start/Restart Service
#===============================================================================

manage_service() {
    log_info "=== MANAGING DNS SERVICE ==="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "systemctl enable/restart $BIND_SERVICE"
        return
    fi
    
    if [[ "$SKIP_SERVICE_RESTARTS" -eq 1 ]]; then
        log_warn "Skipping service restart (SKIP_SERVICE_RESTARTS=1)"
        log_warn "Run 'systemctl restart $BIND_SERVICE' manually"
        return
    fi
    
    systemctl enable "$BIND_SERVICE" 2>/dev/null || true
    
    if systemctl restart "$BIND_SERVICE"; then
        log_success "DNS service restarted"
    else
        log_error "Failed to restart DNS service!"
        log_error "Check logs: journalctl -xe -u $BIND_SERVICE"
    fi
}

#===============================================================================
# Test DNS
#===============================================================================

test_dns() {
    log_info "=== TESTING DNS ==="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "DNS resolution tests"
        return
    fi
    
    # Give service time to start
    sleep 2
    
    if command -v nslookup &>/dev/null; then
        log_info "Testing internal zone:"
        if nslookup "www.team${TEAM_NUMBER}.net" 127.0.0.1 2>/dev/null | grep -q "192.168"; then
            log_success "Internal forward lookup works"
        else
            log_warn "Internal forward lookup failed"
        fi
        
        log_info "Testing external zone:"
        if nslookup "www.team${TEAM_NUMBER}.ncaecybergames.org" 127.0.0.1 2>/dev/null | grep -q "172.18"; then
            log_success "External forward lookup works"
        else
            log_warn "External forward lookup failed"
        fi
    else
        log_warn "nslookup not available, skipping DNS tests"
    fi
}

#===============================================================================
# Summary
#===============================================================================

print_summary() {
    echo ""
    echo "=========================================="
    echo "  NCAE Tryouts DNS Summary"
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
}

#===============================================================================
# Main
#===============================================================================

main() {
    require_root
    
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    
    echo "=========================================="
    echo "  NCAE Tryouts - DNS Configuration"
    echo "=========================================="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo -e "${CYAN}  Running in DRY RUN mode (preview only)${NC}"
    fi
    echo ""
    
    detect_os
    detect_bind_paths
    
    # Get team number
    if [[ -z "$TEAM_NUMBER" ]]; then
        echo -n "Enter your team number: "
        read -r TEAM_NUMBER
    fi
    log_info "Team number: $TEAM_NUMBER"
    
    # Run phases
    init_backup "tryouts_dns"
    
    # Backup existing config
    backup_file "$NAMED_CONF"
    if [[ -d "$BIND_ZONES_DIR" ]]; then
        backup_directory "$BIND_ZONES_DIR"
    fi
    
    check_dns_status
    create_zones_directory
    create_named_conf
    create_zone_files
    validate_config
    manage_service
    test_dns
    
    print_summary
}

main "$@"
