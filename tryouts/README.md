# NCAE Cyber Games Tryouts Toolkit

## Overview

This directory contains a **tryouts-specific** version of the NCAE competition toolkit. These scripts and guides are tailored for the unique constraints of tryouts:

- **Shorter time window** (2-3 hours vs full competition day)
- **Higher stakes per mistake** (any downtime hurts your score immediately)
- **Active red team from minute one**
- **Must demonstrate skills quickly and safely**

## Key Differences from Main Toolkit

| Aspect | Main Toolkit | Tryouts Toolkit |
|--------|--------------|-----------------|
| SSH Hardening | Disables password auth | Keeps password auth enabled for safety |
| Firewall Rules | Stricter defaults | Permissive defaults to protect scoring |
| DRY_RUN Default | Off | **On** (preview first, then run) |
| Service Restarts | May restart for changes | Avoids restarts when possible |
| Prompts | Interactive | Minimal prompts, uses environment vars |

## Quick Start

### 1. Set Your Team Number
```bash
export TEAM_NUMBER=6
```

### 2. Preview Changes First (ALWAYS)
```bash
cd /path/to/tryouts/scripts
DRY_RUN=1 ./harden_tryouts.sh
```

### 3. Run When Ready
```bash
DRY_RUN=0 ./harden_tryouts.sh
```

### 4. For Manual Commands
See the `manuals/` directory for command-by-command guides you can copy/paste.

## Directory Structure

```
tryouts/
├── README.md                          # This file
├── debrief.md                         # Tryouts lessons learned
├── scripts/
│   ├── harden_tryouts.sh              # Safe hardening script
│   ├── dns_tryouts.sh                 # DNS configuration
│   └── router_tryouts.sh              # Router/firewall setup
├── manuals/
│   ├── harden_tryouts_manual.txt      # Step-by-step hardening commands
│   ├── dns_tryouts_manual.txt         # Step-by-step DNS commands
│   └── router_tryouts_manual.txt      # Step-by-step router commands
├── guides/
│   └── ctf_tryouts_guide.txt          # Tryouts day quick reference
└── checklists/
    └── hardening_tryouts_checklist.txt # Rapid assessment checklist
```

## Expected Environment

These scripts are designed for NCAE Cyber Games tryouts environments:

### Operating Systems
- **Rocky Linux / AlmaLinux / CentOS** (RHEL-based)
- **Ubuntu / Debian** (Debian-based)

### Typical Services
- Web Server (Apache/Nginx on port 80/443)
- DNS Server (BIND on port 53)
- Database (PostgreSQL on port 5432)
- SSH (port 22)
- FTP (port 21) - sometimes

### Network Topology
- External (WAN): 172.18.0.0/16 network
- Internal (LAN): 192.168.TEAM.0/24 network
- Competition Jump Host: 172.18.12.15
- Competition DNS: 172.18.0.12

## Safety Notes

### ⚠️ CRITICAL - Read Before Running

1. **ALWAYS use DRY_RUN=1 first** to preview changes
2. **NEVER reboot** unless absolutely necessary
3. **NEVER disable password authentication** until SSH keys are confirmed working
4. **CHECK the scoreboard** before and after making changes
5. **KEEP the jump host IP allowed** (172.18.12.15) in all firewall rules

### Backup Location
All scripts create backups in:
```
/root/ncae_backups/<script>_<timestamp>/
```

### If Something Breaks
1. Check the backup directory
2. Restore the affected config file
3. Reload/restart the service
4. Check the scoreboard

Example restore:
```bash
# Find your backup
ls -lt /root/ncae_backups/

# Restore a file
cp /root/ncae_backups/hardening_20240115_142030/sshd_config /etc/ssh/sshd_config

# Reload the service
systemctl reload sshd
```

## Environment Variables

All scripts support these environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `TEAM_NUMBER` | (prompt) | Your team number (1-20) |
| `DRY_RUN` | 1 | Preview mode (1=preview, 0=execute) |
| `QUIET` | 0 | Suppress output (1=quiet) |
| `BACKUP_DIR` | /root/ncae_backups | Where backups are stored |

## Contributing

If you discover issues or have improvements during tryouts, document them in `debrief.md` for future reference.

---

**Remember: The goal is to demonstrate your skills without breaking anything. A running service with some vulnerabilities beats a "secure" service that's down!**
