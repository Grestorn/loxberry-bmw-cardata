# Cron Directory

This directory contains cron job definitions and boot scripts for the BMW CarData plugin.
All scripts loop over every account in `data/accounts/*/`.

## Files

### crontab
Standard cron job definitions that run periodically.

**Status:** Currently not used - periodic tasks are handled by `cron.10min` instead.

**Execution context:**
- User: `loxberry`
- Installed to: `/etc/cron.d/`
- Format: Standard crontab format with username field
- Note: Kept for future custom cron entries if needed

### cron.10min
Script executed every 10 minutes for token refresh.

**What it does:**
1. Runs `token-manager.pl --account <id> check` for every account that has a `tokens.json`
2. Refreshes OAuth tokens if they expire within 15 minutes
3. Logs to `token-refresh.log`

**Execution context:**
- User: `loxberry`
- Frequency: Every 10 minutes
- Logs: `/opt/loxberry/log/plugins/bmw-cardata/token-refresh.log`

**Why every 10 minutes:**
- Access/ID tokens expire after 1 hour
- The refresh margin is 15 minutes, so at least one run falls into it
- The bridges pick up the new `id_token` within 2.5 minutes and reconnect

### cron.reboot
Script executed at system startup.

**What it does, for every account:**
1. Checks if OAuth tokens exist (`tokens.json`)
2. Checks if the account configuration exists (`config.json`)
3. If both exist: starts `bmw-cardata-bridge.pl --account <id> --daemon`
4. Verifies the daemon started (`bridge.pid` in the account directory)
5. Logs all actions to `reboot.log`

**Execution context:**
- User: `loxberry` (not root!)
- Timing: At system boot, after LoxBerry services are started
- Logs: `/opt/loxberry/log/plugins/bmw-cardata/reboot.log`

**Important:**
- Script must exit cleanly and quickly
- Should not block the boot process
- Gracefully handles missing prerequisites

## LoxBerry Cron Script Types

LoxBerry provides specialized cron scripts for different intervals:

- **cron.reboot** - Runs at system boot ✓ (starts the bridges)
- **cron.01min** - Runs every minute
- **cron.03min** - Runs every 3 minutes
- **cron.05min** - Runs every 5 minutes
- **cron.10min** - Runs every 10 minutes ✓ (used for token refresh)
- **cron.15min** - Runs every 15 minutes
- **cron.30min** - Runs every 30 minutes
- **cron.hourly** - Runs every hour
- **cron.daily** - Runs daily
- **cron.weekly** - Runs weekly
- **cron.monthly** - Runs monthly

**Benefits over traditional crontab:**
- Simpler - no cron syntax needed
- Automatic execution as `loxberry` user
- LoxBerry manages scheduling
- Easier to maintain

**Why cron.reboot instead of daemon/?**

LoxBerry supports two approaches for boot-time daemons:
1. **daemon/daemon** - Runs as `root`, requires `su`
2. **cron.reboot** - Runs as `loxberry` ✓ (preferred)

This plugin uses `cron.reboot` because:
- Simpler - no user switching needed
- Safer - correct permissions from start
- Recommended by LoxBerry documentation

## Variable Replacement

LoxBerry replaces `REPLACELBPPLUGINDIR` with the actual plugin directory name during installation.

**Before installation:**
```bash
PLUGINNAME=REPLACELBPPLUGINDIR
```

**After installation:**
```bash
PLUGINNAME=bmw-cardata
```

## Testing

### Test cron.reboot manually:
```bash
# Run as loxberry user
sudo -u loxberry /opt/loxberry/system/cron/cron.reboot/bmw-cardata

# Check log
tail -f /opt/loxberry/log/plugins/bmw-cardata/reboot.log

# Verify the daemons started (one per account)
ps -ef | grep [b]mw-cardata-bridge
cat /opt/loxberry/data/plugins/bmw-cardata/accounts/*/bridge.pid
```

### Test cron.10min:
```bash
# Run manually
sudo -u loxberry /opt/loxberry/system/cron/cron.10min/bmw-cardata

# Check log
tail -f /opt/loxberry/log/plugins/bmw-cardata/token-refresh.log

# Verify token refresh works
sudo -u loxberry /opt/loxberry/bin/plugins/bmw-cardata/token-manager.pl --account <account-id> status
```

## Logs

All in `/opt/loxberry/log/plugins/bmw-cardata/`:
- **Reboot log**: `reboot.log`
- **Token refresh log**: `token-refresh.log`
- **Bridge log**: `<timestamp>_bridge-<account-id>.log` (LoxBerry log session, one per bridge start)
- **Bridge stderr**: `bridge-<account-id>.log` (Perl warnings and crashes of the daemon)

## See Also

- `../bin/bmw-cardata-bridge.pl` - The daemon process started by cron.reboot
- `../bin/token-manager.pl` - Token refresh script called by cron.10min
- `../bin/bridge-control.sh` - Manual daemon control
- `../bin/README.md` - Script usage and troubleshooting
