# NCAE Cyber Games Tryouts - Debrief Document

## Original Debrief

> **NCAE Cyber Games Tryouts Debrief - Key Learnings**
>
> During tryouts, we encountered several challenges that required adjustments to our approach:
>
> 1. **Time Constraints**: Only 2-3 hours to demonstrate skills, much shorter than actual competition
> 2. **Scoring System Sensitivity**: ANY service disruption immediately drops your score
> 3. **Pre-compromised Systems**: Machines come with existing backdoors and persistence mechanisms
> 4. **Limited Recovery Time**: No time to recover from mistakes - must be careful
> 5. **Multiple Services**: Need to protect web, DNS, database, SSH/FTP simultaneously
> 6. **Active Red Team**: Attackers are present from minute one
>
> **What Worked:**
> - Quick password changes on all accounts
> - Rapid service check before making changes
> - Conservative firewall rules that don't break services
> - Checking for obvious backdoors in /etc/profile.d/ and cron
> - Using dry-run modes when available
>
> **What Didn't Work:**
> - Aggressive SSH hardening that broke jump host access
> - Disabling services "to be safe" without checking if they were scored
> - Running full hardening scripts without testing in tryouts environment
> - Rebooting machines to "start fresh"
>
> **Key Takeaways:**
> - Always verify service status BEFORE and AFTER any change
> - Keep firewall rules minimal - allow what's needed for scoring
> - Don't disable PasswordAuthentication until SSH keys are confirmed
> - Never reboot unless absolutely necessary
> - Check scoring dashboard frequently

---

## Key Takeaways

1. **Speed over perfection** - In tryouts, demonstrating quick, effective response matters more than complete hardening
2. **Don't break scoring** - The #1 rule: if a service is being scored, it MUST stay up
3. **Conservative changes only** - Only make changes you understand and can quickly reverse
4. **Verify before and after** - Always check service status before making changes
5. **Backup everything** - Before touching any config file, make a backup

## Constraints (CRITICAL)

### Must NOT Do:
- Disable password authentication without confirming SSH keys work
- Restart network services unnecessarily
- Reboot machines
- Change firewall to DROP policy without essential ACCEPT rules
- Disable any service that might be scored
- Lock out the jump host IP (172.18.12.15)

### Must DO:
- Change default/weak passwords immediately
- Check for obvious backdoors (profile.d, cron, authorized_keys)
- Verify services are running after any change
- Keep firewall rules permissive enough for scoring
- Create backups before any config change

## Changes Implemented in Tryouts Scripts

| Debrief Finding | Script/File | Change Made |
|-----------------|-------------|-------------|
| SSH lockout risk | harden_tryouts.sh | Skip PasswordAuthentication=no by default; add TRYOUTS_SAFE_MODE=1 |
| Service disruption | harden_tryouts.sh | Always check service status before/after changes |
| Firewall too aggressive | router_tryouts.sh | Pre-configured rules that allow all scoring traffic |
| Time constraints | All scripts | Streamlined for speed, removed unnecessary prompts |
| Recovery difficulty | All scripts | Enhanced backup to /root/ncae_backups/ with timestamps |
| Scoring sensitivity | All scripts | DRY_RUN=1 enabled by default for first run |

## File Mapping

- `tryouts/scripts/harden_tryouts.sh` → Safer hardening with scoring protection
- `tryouts/scripts/dns_tryouts.sh` → DNS config without aggressive restrictions
- `tryouts/scripts/router_tryouts.sh` → Router/firewall with safe defaults
- `tryouts/manuals/harden_tryouts_manual.txt` → Step-by-step safe hardening
- `tryouts/manuals/dns_tryouts_manual.txt` → Manual DNS commands for tryouts
- `tryouts/manuals/router_tryouts_manual.txt` → Manual router setup
- `tryouts/guides/ctf_tryouts_guide.txt` → Quick reference for tryouts day
- `tryouts/checklists/hardening_tryouts_checklist.txt` → Rapid assessment checklist
