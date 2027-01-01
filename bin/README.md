# BMW CarData Scripts

All scripts work per account. Each BMW account has its own directory
`/opt/loxberry/data/plugins/bmw-cardata/accounts/<account-id>/`, and every
script needs `--account <account-id>`. The account id is the folder name
created by the web interface (a slug of the account name).

Normally the web interface runs these scripts for you. The commands below are
for testing and troubleshooting on the LoxBerry, run as the `loxberry` user.

## Prerequisites

1. Create a Client ID in the BMW CarData Customer Portal:
   - Visit https://bmw-cardata.bmwgroup.com/customer
   - Click "Create CarData Client"
   - Copy the generated Client ID

2. Subscribe to services in the portal:
   - Subscribe to "CarData API"
   - Subscribe to "CarData Streaming"

3. Create an account in the plugin's web interface and enter the Client ID,
   the stream settings (host, port, username) and your VINs. They are saved to
   `accounts/<account-id>/config.json`.

## OAuth Flow

### Step 1: Request a device code

```bash
./oauth-init.pl --account <account-id>
```

This will:
- Generate PKCE code_verifier and code_challenge (RFC 7636)
- Request a device code from the BMW CarData API
- Print the verification URL and user code (no browser is opened)
- Save temporary data to `accounts/<account-id>/pkce.json` and `device_code.json`

### Step 2: Authorize in the browser

1. Open the verification URL and log in with your BMW ID
2. Enter the user code if asked, and approve the request

### Step 3: Retrieve tokens

```bash
./oauth-poll.pl --account <account-id>
```

This will:
- Poll the BMW CarData API for tokens
- Save them to `accounts/<account-id>/tokens.json`
- Remove the temporary files

## Token Information

`tokens.json` contains:

- **access_token**: For REST API calls (valid 1 hour)
- **id_token**: MQTT password for streaming (valid 1 hour)
- **refresh_token**: For refreshing tokens (valid 2 weeks)
- **gcid**: Your unique user identifier
- **expires_at**: Unix timestamp when the tokens expire
- **refresh_expires_at**: Unix timestamp when the refresh token expires

## Token Management

### Automatic refresh

`cron/cron.10min` runs `token-manager.pl --account <id> check` for every
account every 10 minutes. Tokens are refreshed when they expire within
15 minutes. Output goes to
`/opt/loxberry/log/plugins/bmw-cardata/token-refresh.log`.

### Manual commands

```bash
./token-manager.pl --account <account-id> status           # Token validity, expiry, GCID, scopes
./token-manager.pl --account <account-id> check            # Refresh if expiring within 15 minutes
./token-manager.pl --account <account-id> refresh --force  # Refresh now, regardless of expiry
```

### Token lifecycle

1. **Initial tokens** (oauth-init.pl + oauth-poll.pl): valid 1 hour, refresh token 2 weeks
2. **Automatic refresh** (cron every 10 min): new access/id tokens and a new
   refresh token, which restarts the 2-week period
3. **Re-authentication required** when:
   - The refresh token expired (2 weeks without a successful refresh)
   - The Client ID was unsubscribed from the services
   - The tokens were revoked

## MQTT Bridge Daemon

The bridge connects to BMW CarData streaming (MQTTS) and forwards the
messages to the LoxBerry MQTT broker. One bridge process runs per account.

### Running the bridge

```bash
./bridge-control.sh --account <account-id> start
./bridge-control.sh --account <account-id> stop
./bridge-control.sh --account <account-id> restart
./bridge-control.sh --account <account-id> reload   # SIGHUP: reload config.json
./bridge-control.sh --account <account-id> status
./bridge-control.sh --account <account-id> logs     # Follow the newest bridge log + stderr file
./bridge-control.sh start-all                        # Start bridges of all accounts
./bridge-control.sh stop-all                         # Stop bridges of all accounts
```

Run in the foreground for debugging (also prints the log to the terminal):

```bash
./bmw-cardata-bridge.pl --account <account-id>
./bmw-cardata-bridge.pl --account <account-id> --daemon   # What bridge-control.sh does
```

For more detail, set the plugin log level to Debug in the LoxBerry plugin
settings.

### How it works

1. **Connects to BMW** with `stream_username` as username and the `id_token`
   as password (TLS, keepalive 30 s)
2. **Subscribes** to `<stream_username>/<vin>` for each configured VIN, or to
   `<stream_username>/#` if no VIN is configured
3. **Splits bundled messages** that carry several descriptors into one message
   per descriptor
4. **Publishes** to the LoxBerry MQTT broker with the retain flag, as
   `<prefix>/<vin>` (default prefix: `bmw-<account-id>`)
5. **Watches `tokens.json`** every 2.5 minutes and reconnects when the token
   manager wrote a new `id_token`. The bridge never refreshes tokens itself.
6. **Reconnects** after a connection loss with a delay of 10 s, doubling up to
   24 h. The delay is reset once a connection stayed up for 60 s.

BMW allows only **one** streaming connection per GCID. A second client with the
same credentials (another LoxBerry, Home Assistant, ...) makes BMW drop the
other connection.

### Message flow

```
BMW CarData MQTT -> Bridge -> LoxBerry MQTT broker -> MQTT Gateway -> Loxone Miniserver
```

Example:
- BMW topic: `<stream_username>/WBA12345`
- LoxBerry topic: `bmw-<account-id>/WBA12345`

### Logs

In `/opt/loxberry/log/plugins/bmw-cardata/`:
- `<timestamp>_bridge-<account-id>.log`: the bridge log (LoxBerry log
  session, also shown on the plugin's Logs page)
- `bridge-<account-id>.log`: Perl warnings and crashes of the daemon
  (`bridge-control.sh logs` follows both files)

Each connection cycle ends with a line like
`Connection was up for 10s, received 0 messages from BMW`. Short connections
without messages are logged as a warning with the likely causes.

### Troubleshooting

**Bridge won't start:**
- Check the tokens exist: `ls -la /opt/loxberry/data/plugins/bmw-cardata/accounts/<account-id>/tokens.json`
- Check the config exists: `ls -la /opt/loxberry/data/plugins/bmw-cardata/accounts/<account-id>/config.json`
- Check both log files above

**No messages received:**
- Verify the VINs in the config
- BMW portal: is the stream configuration active and does it include the VINs?
- Check the LoxBerry MQTT Gateway is running
- Run the bridge in the foreground with log level Debug

**Connection drops every few seconds ("Broken pipe"):**
- Another client is connected with the same credentials: stop it, then restart the bridge
- A subscribed VIN may not be enabled for streaming: test with one VIN at a time

**Connection drops about once an hour:**
- Normal: the bridge reconnects with the new `id_token`
- Check the token refresh log if it does not reconnect

## Security Notes

- Never commit `tokens.json` or `config.json` to version control
- The `data/` directory must be writable by the `loxberry` user only
- Tokens are sensitive; the Client ID should be treated as confidential
