#!/bin/bash
#===============================================================================
# NCAE Tryouts Toolkit - Router Configuration Script
# 
# This is a TRYOUTS-SPECIFIC router script designed to:
#   - Configure basic NAT and port forwarding safely
#   - NOT break scoring connectivity
#   - Default to DRY_RUN=1 (preview mode)
#   - Pre-allow competition infrastructure IPs
#
# Usage:
#   DRY_RUN=1 TEAM_NUMBER=6 ./router_tryouts.sh    # Preview changes
#   DRY_RUN=0 TEAM_NUMBER=6 ./router_tryouts.sh    # Actually make changes
#
#===============================================================================

set -euo pipefail

SCRIPT_NAME="router_tryouts.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#===============================================================================
# Configuration
#===============================================================================

: "${DRY_RUN:=1}"
: "${QUIET:=0}"
: "${BACKUP_DIR:=/root/ncae_backups}"
: "${LOG_FILE:=/var/log/ncae_tryouts.log}"
: "${TEAM_NUMBER:=}"
: "${EXTERNAL_INTERFACE:=}"
: "${INTERNAL_INTERFACE:=}"

# Network defaults (will be set based on team number)
: "${EXTERNAL_IP:=}"
: "${EXTERNAL_NETMASK:=255.255.248.0}"
: "${EXTERNAL_GATEWAY:=172.18.0.1}"
: "${EXTERNAL_DNS:=172.18.0.12}"
: "${INTERNAL_IP:=}"
: "${INTERNAL_NETMASK:=255.255.255.0}"
: "${INTERNAL_CIDR:=24}"

# Competition infrastructure (NEVER BLOCK THESE!)
COMP_JUMPHOST="172.18.12.15"
COMP_DNS="172.18.0.12"
COMP_CDN="172.18.13.25"
COMP_CA="172.18.0.38"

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

is_rhel_based() {
    [[ "$OS_ID" == "rocky" ]] || [[ "$OS_ID" == "almalinux" ]] || \
    [[ "$OS_ID" == "centos" ]] || [[ "$OS_ID" == "rhel" ]] || [[ "$OS_ID" == "fedora" ]]
}

#===============================================================================
# Detect Firewall Type
#===============================================================================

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
}

#===============================================================================
# Backup Functions
#===============================================================================

init_backup() {
    local backup_subdir="${1:-tryouts_router}"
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

backup_firewall_rules() {
    log_info "Backing up current firewall rules..."
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Backup firewall rules"
        return
    fi
    
    if command -v iptables &>/dev/null; then
        iptables-save > "$CURRENT_BACKUP_DIR/iptables.rules" 2>/dev/null || true
        log_info "Backed up iptables rules"
    fi
    
    if command -v firewall-cmd &>/dev/null; then
        firewall-cmd --list-all-zones > "$CURRENT_BACKUP_DIR/firewalld.txt" 2>/dev/null || true
        log_info "Backed up firewalld configuration"
    fi
}

#===============================================================================
# Get Configuration
#===============================================================================

get_config() {
    # Detect interfaces
    local interfaces
    interfaces=$(ip -o link show | awk -F': ' '{print $2}' | grep -v "lo" | head -5)
    
    if [[ -z "$TEAM_NUMBER" ]]; then
        echo -n "Enter your team number: "
        read -r TEAM_NUMBER
    fi
    
    # Set IPs based on team number
    [[ -z "$EXTERNAL_IP" ]] && EXTERNAL_IP="172.18.13.${TEAM_NUMBER}"
    [[ -z "$INTERNAL_IP" ]] && INTERNAL_IP="192.168.${TEAM_NUMBER}.1"
    
    if [[ -z "$EXTERNAL_INTERFACE" ]]; then
        echo ""
        echo "Available interfaces: $interfaces"
        echo -n "Enter EXTERNAL (WAN) interface: "
        read -r EXTERNAL_INTERFACE
    fi
    
    if [[ -z "$INTERNAL_INTERFACE" ]]; then
        echo -n "Enter INTERNAL (LAN) interface: "
        read -r INTERNAL_INTERFACE
    fi
    
    echo ""
    log_info "Configuration:"
    log_info "  Team Number: $TEAM_NUMBER"
    log_info "  External Interface: $EXTERNAL_INTERFACE ($EXTERNAL_IP)"
    log_info "  Internal Interface: $INTERNAL_INTERFACE ($INTERNAL_IP)"
}

#===============================================================================
# Check Current Status
#===============================================================================

check_router_status() {
    log_info "=== ROUTER STATUS ==="
    
    # Check IP forwarding
    local ip_forward
    ip_forward=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "0")
    if [[ "$ip_forward" -eq 1 ]]; then
        echo -e "  ${GREEN}●${NC} IP forwarding is enabled"
    else
        echo -e "  ${YELLOW}○${NC} IP forwarding is DISABLED"
    fi
    
    # Check interfaces
    log_info "Interface status:"
    for iface in $EXTERNAL_INTERFACE $INTERNAL_INTERFACE; do
        if ip link show "$iface" &>/dev/null; then
            local ip
            ip=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || echo "no IP")
            echo "  $iface: $ip"
        fi
    done
    
    # Check default route
    log_info "Default route:"
    ip route show default 2>/dev/null | head -1
    
    echo ""
}

#===============================================================================
# Enable IP Forwarding
#===============================================================================

enable_ip_forwarding() {
    log_info "=== ENABLING IP FORWARDING ==="
    
    local current
    current=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "0")
    
    if [[ "$current" -eq 1 ]]; then
        log_info "IP forwarding already enabled"
    else
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "echo 1 > /proc/sys/net/ipv4/ip_forward"
        else
            echo 1 > /proc/sys/net/ipv4/ip_forward
            log_success "Enabled IP forwarding (runtime)"
            ((CHANGES_MADE++)) || true
        fi
    fi
    
    # Make persistent
    local sysctl_file="/etc/sysctl.d/99-ncae-router.conf"
    if [[ ! -f "$sysctl_file" ]] || ! grep -q "ip_forward = 1" "$sysctl_file" 2>/dev/null; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "Create $sysctl_file for persistent IP forwarding"
        else
            echo "# NCAE Tryouts Router
net.ipv4.ip_forward = 1" > "$sysctl_file"
            sysctl --system &>/dev/null || true
            log_success "Created persistent IP forwarding config"
        fi
    fi
    
    echo ""
}

#===============================================================================
# Configure Firewalld (RHEL/CentOS)
#===============================================================================

configure_firewalld() {
    log_info "=== CONFIGURING FIREWALLD ==="
    
    local internal_network="192.168.${TEAM_NUMBER}.0/$INTERNAL_CIDR"
    local web_ip="192.168.${TEAM_NUMBER}.5"
    local dns_ip="192.168.${TEAM_NUMBER}.12"
    local db_ip="192.168.${TEAM_NUMBER}.7"
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Configure firewalld zones and port forwards"
        log_dry_run "  External interface: $EXTERNAL_INTERFACE -> external zone"
        log_dry_run "  Internal interface: $INTERNAL_INTERFACE -> internal zone"
        log_dry_run "  Enable masquerading on external zone"
        log_dry_run "  Port forwards: 80->$web_ip, 443->$web_ip, 53->$dns_ip, 5432->$db_ip"
        return
    fi
    
    # Ensure firewalld is running
    if ! systemctl is-active --quiet firewalld; then
        systemctl enable --now firewalld
        log_info "Started firewalld"
    fi
    
    # Assign interfaces to zones
    firewall-cmd --permanent --zone=external --change-interface="$EXTERNAL_INTERFACE" 2>/dev/null || true
    firewall-cmd --permanent --zone=internal --change-interface="$INTERNAL_INTERFACE" 2>/dev/null || true
    log_success "Assigned interfaces to zones"
    
    # Enable masquerading (NAT)
    if ! firewall-cmd --zone=external --query-masquerade &>/dev/null; then
        firewall-cmd --permanent --zone=external --add-masquerade
        log_success "Enabled masquerading (NAT)"
        ((CHANGES_MADE++)) || true
    fi
    
    # Allow ICMP (for scoring!)
    firewall-cmd --permanent --zone=external --add-protocol=icmp 2>/dev/null || true
    
    # Allow SSH from competition jumphost (CRITICAL!)
    firewall-cmd --permanent --zone=external --add-rich-rule="rule family=ipv4 source address=$COMP_JUMPHOST service name=ssh accept" 2>/dev/null || true
    log_success "Allowed SSH from jumphost ($COMP_JUMPHOST)"
    
    # Port forwards
    local forwards=(
        "80:tcp:$web_ip:80:HTTP"
        "443:tcp:$web_ip:443:HTTPS"
        "53:tcp:$dns_ip:53:DNS-TCP"
        "53:udp:$dns_ip:53:DNS-UDP"
        "5432:tcp:$db_ip:5432:PostgreSQL"
    )
    
    for forward in "${forwards[@]}"; do
        IFS=':' read -r src_port proto dst_ip dst_port desc <<< "$forward"
        local rule="port=$src_port:proto=$proto:toport=$dst_port:toaddr=$dst_ip"
        
        if ! firewall-cmd --zone=external --query-forward-port="$rule" &>/dev/null; then
            firewall-cmd --permanent --zone=external --add-forward-port="$rule" 2>/dev/null || true
            log_success "Added port forward: $desc ($src_port -> $dst_ip:$dst_port)"
            ((CHANGES_MADE++)) || true
        else
            log_info "Port forward exists: $desc"
        fi
    done
    
    # Reload
    firewall-cmd --reload
    log_success "Reloaded firewalld"
    
    echo ""
}

#===============================================================================
# Configure iptables
#===============================================================================

configure_iptables() {
    log_info "=== CONFIGURING IPTABLES ==="
    
    local internal_network="192.168.${TEAM_NUMBER}.0/$INTERNAL_CIDR"
    local web_ip="192.168.${TEAM_NUMBER}.5"
    local dns_ip="192.168.${TEAM_NUMBER}.12"
    local db_ip="192.168.${TEAM_NUMBER}.7"
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Configure iptables NAT and port forwards"
        log_dry_run "  Masquerade for $internal_network"
        log_dry_run "  Port forwards: 80->$web_ip, 443->$web_ip, 53->$dns_ip, 5432->$db_ip"
        return
    fi
    
    log_warn "Configuring iptables NAT rules..."
    log_warn "Existing NAT rules backed up to: $CURRENT_BACKUP_DIR/iptables.rules"
    
    # Flush NAT (careful!)
    iptables -t nat -F
    
    # Enable NAT
    iptables -t nat -A POSTROUTING -o "$EXTERNAL_INTERFACE" -s "$internal_network" -j MASQUERADE
    log_success "Enabled NAT/masquerading"
    ((CHANGES_MADE++)) || true
    
    # Port forwards
    iptables -t nat -A PREROUTING -i "$EXTERNAL_INTERFACE" -p tcp --dport 80 -j DNAT --to-destination "$web_ip:80"
    iptables -t nat -A PREROUTING -i "$EXTERNAL_INTERFACE" -p tcp --dport 443 -j DNAT --to-destination "$web_ip:443"
    iptables -t nat -A PREROUTING -i "$EXTERNAL_INTERFACE" -p tcp --dport 53 -j DNAT --to-destination "$dns_ip:53"
    iptables -t nat -A PREROUTING -i "$EXTERNAL_INTERFACE" -p udp --dport 53 -j DNAT --to-destination "$dns_ip:53"
    iptables -t nat -A PREROUTING -i "$EXTERNAL_INTERFACE" -p tcp --dport 5432 -j DNAT --to-destination "$db_ip:5432"
    log_success "Added port forwards"
    
    # Filter rules - PERMISSIVE for tryouts safety
    # Allow established
    iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    
    # Allow localhost
    iptables -A INPUT -i lo -j ACCEPT
    
    # Allow ICMP (scoring!)
    iptables -A INPUT -p icmp -j ACCEPT
    
    # Allow SSH from jumphost
    iptables -A INPUT -s "$COMP_JUMPHOST" -p tcp --dport 22 -j ACCEPT
    
    # Allow forwarding
    iptables -A FORWARD -i "$EXTERNAL_INTERFACE" -o "$INTERNAL_INTERFACE" -m conntrack --ctstate NEW -j ACCEPT
    iptables -A FORWARD -i "$INTERNAL_INTERFACE" -o "$EXTERNAL_INTERFACE" -j ACCEPT
    
    # IMPORTANT: Keep FORWARD policy ACCEPT for tryouts safety
    iptables -P FORWARD ACCEPT
    
    log_success "Configured iptables rules"
    
    # Save rules
    mkdir -p /etc/iptables
    iptables-save > /etc/iptables/rules.v4
    log_success "Saved iptables rules"
    
    echo ""
}

#===============================================================================
# Verify Configuration
#===============================================================================

verify_config() {
    log_info "=== VERIFYING CONFIGURATION ==="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "Verification tests"
        return
    fi
    
    # Check IP forwarding
    local ip_forward
    ip_forward=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "0")
    if [[ "$ip_forward" -eq 1 ]]; then
        log_success "IP forwarding is enabled"
    else
        log_error "IP forwarding is NOT enabled!"
    fi
    
    # Check NAT rules
    log_info "NAT rules:"
    iptables -t nat -L POSTROUTING -n --line-numbers 2>/dev/null | head -5
    
    # Check port forwards
    log_info "Port forwards:"
    iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | head -10
    
    # Test external connectivity
    log_info "Testing external connectivity..."
    if ping -c 1 -W 3 "$EXTERNAL_GATEWAY" &>/dev/null; then
        log_success "Can reach external gateway"
    else
        log_warn "Cannot reach external gateway"
    fi
    
    echo ""
}

#===============================================================================
# Summary
#===============================================================================

print_summary() {
    echo ""
    echo "=========================================="
    echo "  NCAE Tryouts Router Summary"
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
    echo "IMPORTANT:"
    echo "  - Competition Jumphost ($COMP_JUMPHOST) is allowed for SSH"
    echo "  - ICMP is allowed (for scoring)"
    echo "  - FORWARD policy is ACCEPT (safe for tryouts)"
    echo ""
}

#===============================================================================
# Main
#===============================================================================

main() {
    require_root
    
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    
    echo "=========================================="
    echo "  NCAE Tryouts - Router Configuration"
    echo "=========================================="
    
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo -e "${CYAN}  Running in DRY RUN mode (preview only)${NC}"
    fi
    echo ""
    
    detect_os
    detect_firewall
    
    # Get configuration
    get_config
    
    # Backup and setup
    init_backup "tryouts_router"
    backup_firewall_rules
    
    # Check current status
    check_router_status
    
    # Enable forwarding
    enable_ip_forwarding
    
    # Configure firewall
    if [[ "$FIREWALL_TYPE" == "firewalld" ]]; then
        configure_firewalld
    else
        configure_iptables
    fi
    
    # Verify
    verify_config
    
    # Summary
    print_summary
}

main "$@"
