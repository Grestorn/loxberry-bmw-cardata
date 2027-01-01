#!/usr/bin/perl

# Add local Perl module path
use lib "REPLACELBPBINDIR/perl5/lib/perl5";

use strict;
use warnings;
use AnyEvent;
use AnyEvent::MQTT;
use IO::Socket::SSL qw(SSL_VERIFY_PEER);
use LWP::UserAgent;
use JSON;
use Net::MQTT::Simple;
use Time::HiRes qw(sleep time);
use File::Basename;
use POSIX qw(strftime);
use Getopt::Long;
use IO::Handle;
use LoxBerry::System;
use LoxBerry::IO;
use LoxBerry::Log;

# Configuration
use constant {
    BMW_MQTT_PROTOCOL => 'mqtts',         # MQTT over SSL/TLS
    RECONNECT_DELAY_INITIAL => 10,        # Initial reconnect delay: 10 seconds
    RECONNECT_DELAY_MAX => 86400,         # Maximum reconnect delay: 24 hours
    TOKEN_CHECK_INTERVAL => 150,          # Check token expiry every 2,5 minutes
    TOKEN_REFRESH_MARGIN => 90,           # Refresh when < 90 s left
    TOKEN_WAIT_INTERVAL => 10,            # Look for new tokens every 10 seconds while the token is expired
    STABLE_CONNECTION_TIME => 60,         # Connection up this long resets the reconnect backoff
};

# Command line options
my $daemon = 0;
my $account_id;

GetOptions(
    'daemon|d' => \$daemon,
    'account|a=s' => \$account_id,
) or die "Usage: $0 --account <account_id> [--daemon]\n";
die "Missing --account parameter\n" unless $account_id;

# Plugin directories
my $bin_dir = "REPLACELBPBINDIR";
my $data_dir = "REPLACELBPDATADIR";
my $log_dir = "REPLACELBPLOGDIR";
my $account_dir = "$data_dir/accounts/$account_id";
my $tokens_file = "$account_dir/tokens.json";
my $config_file = "$account_dir/config.json";

# Note: CLIENT_ID is read from config file and not needed by bridge (only for OAuth operations)

# Global state
my $running = 1;
my $bmw_mqtt;
my $mqtt_cv;  # AnyEvent condvar for MQTT connection
my $loxberry_mqtt;  # Net::MQTT::Simple connection to LoxBerry
my $current_tokens;
my $current_config;
my $last_token_check = 0;
my $connection_active = 0;
my $reconnect_delay = RECONNECT_DELAY_INITIAL;  # Current reconnect delay (exponential backoff)
my $token_update_triggered = 0;  # Flag: reconnect triggered by token update

# Message counters
my $messages_total = 0;           # Total messages since bridge started
my $messages_since_last_report = 0;  # Messages since last report

# Per connection cycle diagnostics
my $cycle_started_at = 0;         # When the event loop of the current cycle started
my $cycle_messages_received = 0;  # Messages received from BMW in the current cycle

# Initialize logging
my $log = create_log();

# Signal handlers for graceful shutdown
$SIG{TERM} = sub {
    LOGINF("Received SIGTERM, shutting down...");
    $running = 0;
    $mqtt_cv->send if $mqtt_cv;  # Exit event loop
};
$SIG{INT} = sub {
    LOGINF("Received SIGINT, shutting down...");
    $running = 0;
    $mqtt_cv->send if $mqtt_cv;  # Exit event loop
};
$SIG{HUP} = sub {
    LOGINF("Received SIGHUP, reloading configuration...");
    reload_config();
};

# Main
LOGSTART("BMW CarData Bridge");
LOGINF("=== BMW CarData MQTT Bridge Starting ===");
enable_log_autoflush();
LOGDEB("Daemon mode: " . ($daemon ? "yes" : "no"));

# Daemonize if requested
if ($daemon) {
    daemonize();
}

# Load configuration and tokens
unless (load_configuration()) {
    LOGCRIT("Failed to load configuration. Please configure plugin first.");
    LOGEND;
    die "Failed to load configuration.\n";
}

# Connect to LoxBerry MQTT Gateway (one-time setup)
unless (setup_loxberry_connection()) {
    LOGCRIT("Failed to setup LoxBerry connection.");
    LOGEND;
    die "Failed to setup LoxBerry connection.\n";
}

# Main reconnection loop
while ($running) {
    reopen_log_if_deleted();
    LOGINF("=== Starting connection cycle ===");

    # Check if tokens need refresh
    my $tokens_mtime = tokens_mtime();
    check_and_refresh_tokens();

    # Check if tokens are still valid
    if (token_expired()) {
        LOGERR("Token expired and refresh failed. Waiting for new tokens...");
        wait_for_new_tokens($tokens_mtime);
        next;
    }

    # Connect to BMW CarData MQTT
    unless (connect_to_bmw_mqtt()) {
        LOGERR("Failed to connect to BMW MQTT.");
        wait_before_retry("Connection setup failed.");
        next;
    }

    # Connection set up. AnyEvent::MQTT connects and subscribes lazily once the
    # event loop runs, so the reconnect delay is only reset after the connection
    # has proven stable (see evaluate_connection_cycle).
    $token_update_triggered = 0;  # Clear flag after successful connection
    $connection_active = 1;
    LOGOK("Bridge is active and forwarding messages");

    # Set up periodic token check timer (every 5 minutes)
    my $token_check_timer = AnyEvent->timer(
        after => TOKEN_CHECK_INTERVAL,
        interval => TOKEN_CHECK_INTERVAL,
        cb => sub {
            LOGDEB("Periodic token check...");
            check_and_refresh_tokens();

            # Check if token was refreshed - if so, trigger reconnect
            if (token_expired()) {
                LOGWARN("Token expired despite refresh, triggering reconnect...");
                $token_update_triggered = 1;
                $connection_active = 0;
                $mqtt_cv->send if $mqtt_cv;
            }
        }
    );

    # Set up periodic message count reporting timer (every 1 minute)
    my $message_report_timer = AnyEvent->timer(
        after => 60,
        interval => 60,
        cb => sub {
            reopen_log_if_deleted();

            # Only report if at least one message was forwarded
            if ($messages_since_last_report > 0) {
                LOGINF("Forwarded $messages_since_last_report messages in last minute (total: $messages_total)");
                $messages_since_last_report = 0;
            }
        }
    );

    # Create AnyEvent condvar for event loop
    $mqtt_cv = AnyEvent->condvar;

    # Run the event loop (this blocks until $mqtt_cv->send is called or error occurs)
    LOGDEB("Starting AnyEvent event loop...");
    $cycle_started_at = time;
    $cycle_messages_received = 0;

    # Wrap event loop in eval to catch all errors
    my $loop_error;
    eval {
        $mqtt_cv->recv;
    };
    $loop_error = $@;

    # Cleanup current connection
    cleanup_connections();

    # Check for errors from event loop
    if ($loop_error) {
        LOGERR("Event loop error: $loop_error");
    }

    evaluate_connection_cycle();

    # Check if we should continue running
    unless ($running) {
        LOGINF("Shutdown requested, exiting...");
        last;
    }

    # Wait before reconnecting (with exponential backoff)
    # Skip delay if reconnect was triggered by token update
    if ($token_update_triggered) {
        LOGINF("Connection lost after token update. Retrying immediately...");
        $token_update_triggered = 0;  # Clear flag - next attempts will use normal delays
    } else {
        wait_before_retry("Connection lost.");
    }
}

# Final cleanup
cleanup_connections();

# Close LoxBerry MQTT connection on shutdown
if ($loxberry_mqtt) {
    eval {
        undef $loxberry_mqtt;
        LOGDEB("LoxBerry MQTT connection closed on shutdown");
    };
    if ($@) {
        LOGERR("Error closing LoxBerry MQTT on shutdown: $@");
    }
}

LOGINF("=== BMW CarData MQTT Bridge Stopped ===");
LOGEND;
exit 0;

#
# Reconnection Backoff
#

# Logs how long the connection cycle that just ended lasted and how many
# messages it delivered, and resets the backoff only for a stable connection.
# A connection that drops quickly is retried with a growing delay, and if it
# delivered nothing, a hint about the usual causes is logged.
sub evaluate_connection_cycle {
    return unless $cycle_started_at;

    my $duration = int(time - $cycle_started_at);
    my $readable = format_duration($duration);
    $cycle_started_at = 0;

    LOGINF("Connection was up for $readable, received $cycle_messages_received messages from BMW");

    if ($duration >= STABLE_CONNECTION_TIME) {
        $reconnect_delay = RECONNECT_DELAY_INITIAL;
        return;
    }

    if ($cycle_messages_received == 0 && $running && !$token_update_triggered) {
        LOGWARN("BMW closed the connection after $readable without delivering any message. "
              . "Possible causes: a subscribed VIN is not enabled for streaming for this client, "
              . "or another client is connected with the same credentials.");
    }
}

# Sleeps for the current reconnect delay, then doubles it. A TERM/INT signal
# interrupts the sleep, and the main loop then sees $running = 0.
sub wait_before_retry {
    my ($reason) = @_;

    return unless $running;

    LOGINF("$reason Waiting " . format_duration($reconnect_delay) . " before reconnecting...");
    sleep($reconnect_delay);
    increase_reconnect_delay();
}

sub increase_reconnect_delay {
    my $old_delay = $reconnect_delay;

    # Double the delay
    $reconnect_delay *= 2;

    # Cap at maximum (24 hours)
    if ($reconnect_delay > RECONNECT_DELAY_MAX) {
        $reconnect_delay = RECONNECT_DELAY_MAX;
    }

    # Log the change
    if ($old_delay != $reconnect_delay) {
        my $old_readable = format_duration($old_delay);
        my $new_readable = format_duration($reconnect_delay);
        LOGDEB("Increasing reconnect delay: $old_readable -> $new_readable");
    }
}

sub format_duration {
    my ($seconds) = @_;

    if ($seconds < 60) {
        return "${seconds}s";
    } elsif ($seconds < 3600) {
        my $minutes = int($seconds / 60);
        return "${minutes}m";
    } elsif ($seconds < 86400) {
        my $hours = int($seconds / 3600);
        return "${hours}h";
    } else {
        my $days = int($seconds / 86400);
        return "${days}d";
    }
}

#
# Configuration Management
#

sub load_configuration {
    LOGDEB("Loading configuration...");

    # Load tokens
    unless (-f $tokens_file) {
        LOGERR("Tokens file not found: $tokens_file");
        LOGERR("Please run oauth-init.pl and oauth-poll.pl first");
        return 0;
    }

    $current_tokens = eval { load_json($tokens_file) };
    if ($@) {
        LOGERR("Failed to parse tokens file: $@");
        return 0;
    }

    unless (exists $current_tokens->{id_token}) {
        LOGERR("Invalid tokens file: missing id_token");
        return 0;
    }

    # Load config
    unless (-f $config_file) {
        LOGWARN("Config file not found: $config_file");
        LOGWARN("Using default configuration");
        $current_config = get_default_config();
    } else {
        $current_config = eval { load_json($config_file) };
        if ($@) {
            LOGERR("Failed to parse config file: $@");
            return 0;
        }
    }

    # Validate required config
    unless (exists $current_config->{stream_host} && exists $current_config->{stream_port} && exists $current_config->{stream_username}) {
        LOGERR("Invalid config: missing stream_host, stream_port, or stream_username");
        LOGERR("Please configure the plugin via web interface");
        return 0;
    }

    LOGOK("Configuration loaded successfully");
    LOGDEB("Stream username: $current_config->{stream_username}");
    LOGDEB("Stream host: $current_config->{stream_host}:$current_config->{stream_port}");

    return 1;
}

sub reload_config {
    LOGINF("Reloading configuration...");
    $connection_active = 0;  # Trigger reconnect
}

sub get_default_config {
    return {
        stream_host => '',
        stream_port => 8883,
        stream_username => '',
        vins => [],
        mqtt_topic_prefix => 'bmw',
    };
}

#
# Token Management
#

sub check_and_refresh_tokens {
    $last_token_check = time();

    return unless -f $tokens_file;

    # Reload tokens from file (cron job updates this file)
    my $tokens;
    eval {
        $tokens = load_json($tokens_file);
    };
    if ($@) {
        LOGERR("Failed to load tokens file: $@");
        return;
    }
    return unless $tokens;

    # Check if tokens have been refreshed (by comparing id_token)
    my $old_id_token = $current_tokens->{id_token} || '';
    my $new_id_token = $tokens->{id_token} || '';

    if ($old_id_token ne $new_id_token && $new_id_token ne '') {
        LOGOK("New id_token detected - cron job has refreshed tokens");
        $current_tokens = $tokens;

        # Trigger reconnection to use new id_token
        LOGINF("Triggering reconnect to use new id_token...");
        $connection_active = 0;
        $token_update_triggered = 1;  # Mark as token-triggered reconnect
        # Exit event loop to trigger reconnection in main loop
        $mqtt_cv->send if $mqtt_cv;
        return;
    }

    # Log token status
    my $now = time();
    my $expires_at = $tokens->{expires_at} || 0;
    my $time_left = $expires_at - $now;

    if ($time_left < TOKEN_REFRESH_MARGIN) {
        LOGWARN("Token expires soon (${time_left}s left) - waiting for cron job to refresh");
    } elsif ($time_left < 0) {
        LOGERR("Token has expired (${time_left}s ago) - waiting for cron job to refresh");
    } else {
        LOGDEB("Token valid for " . int($time_left / 60) . " minutes");
    }
}

sub token_expired {
    return 0 unless $current_tokens;
    my $now = time();
    my $expires_at = $current_tokens->{expires_at} || 0;
    return $expires_at < $now;
}

sub tokens_mtime {
    return (stat($tokens_file))[9] || 0;
}

# Wait until the tokens file has changed (cron job or new login). Do not use the
# reconnect delay here: it grows up to 24 hours.
sub wait_for_new_tokens {
    my ($old_mtime) = @_;

    while ($running && token_expired() && tokens_mtime() == $old_mtime) {
        sleep(TOKEN_WAIT_INTERVAL);
    }
}

#
# LoxBerry MQTT Gateway Connection (Net::MQTT::Simple)
#

sub setup_loxberry_connection {
    LOGINF("Setting up LoxBerry MQTT Gateway connection...");

    # Get MQTT connection details from LoxBerry
    my $mqtt_creds;
    eval {
        $mqtt_creds = LoxBerry::IO::mqtt_connectiondetails();
    };

    if ($@ || !$mqtt_creds) {
        LOGERR("Failed to get MQTT connection details: $@");
        return 0;
    }

    my $broker_host = $mqtt_creds->{brokerhost} || 'localhost';
    my $broker_port = $mqtt_creds->{brokerport} || 1883;
    my $broker_user = $mqtt_creds->{brokeruser};
    my $broker_pass = $mqtt_creds->{brokerpass};

    LOGINF("Connecting to LoxBerry MQTT Gateway at $broker_host:$broker_port");

    # Allow insecure login if no TLS
    $ENV{MQTT_SIMPLE_ALLOW_INSECURE_LOGIN} = 1;

    # Connect to LoxBerry MQTT Gateway
    eval {
        $loxberry_mqtt = Net::MQTT::Simple->new("$broker_host:$broker_port");

        # Login if credentials provided
        if ($broker_user && $broker_pass) {
            LOGDEB("Authenticating with username: $broker_user");
            $loxberry_mqtt->login($broker_user, $broker_pass);
        }
    };

    if ($@) {
        LOGERR("Failed to connect to LoxBerry MQTT: $@");
        return 0;
    }

    LOGOK("LoxBerry MQTT Gateway connection established");
    return 1;
}

#
# BMW CarData MQTT Connection
#

sub connect_to_bmw_mqtt {
    my $host = $current_config->{stream_host};
    my $port = $current_config->{stream_port};
    my $stream_username = $current_config->{stream_username};
    my $id_token = $current_tokens->{id_token};

    unless ($host && $port && $stream_username) {
        LOGERR("Missing BMW MQTT host, port, or stream_username in configuration");
        return 0;
    }

    unless ($id_token) {
        LOGERR("Missing ID token - cannot authenticate to BMW MQTT");
        return 0;
    }

    LOGINF("Connecting to mqtts://$host:$port");
    LOGINF("MQTT Username: $stream_username");

    # Wrap all MQTT operations in eval to catch errors
    eval {
        # Create MQTT connection with all required BMW parameters
        LOGDEB("Creating MQTT connection with TLS, keepalive=30, clean_session=1...");

        $bmw_mqtt = AnyEvent::MQTT->new(
            host => $host,
            port => $port,
            user_name => $stream_username,
            password => $id_token,
            keep_alive_timer => 30,      # BMW expects 30 seconds keepalive
            clean_session => 1,           # Clean session flag
            timeout => 30,                # 30 second connection timeout
            # TLS/SSL - use 'tls' parameter (not 'ssl')
            tls => 1,
            on_error => sub {
                my ($fatal, $message) = @_;
                if ($fatal) {
                    LOGCRIT("FATAL MQTT error: $message");
                    $connection_active = 0;
                    # Exit event loop on fatal error
                    $mqtt_cv->send if $mqtt_cv;
                } else {
                    LOGWARN("MQTT warning: $message");
                }
            },
        );

        LOGINF("MQTT connection object created successfully");

        # Subscribe to topics for each VIN
        my @vins = @{$current_config->{vins} || []};

        if (@vins == 0) {
            LOGWARN("No VINs configured, subscribing to all user topics");
            my $topic = "$stream_username/#";
            LOGINF("Subscribing to topic: $topic");

            eval {
                $bmw_mqtt->subscribe(
                    topic => $topic,
                    qos => 0,
                    callback => sub {
                        my ($topic, $message) = @_;
                        eval {
                            handle_bmw_message($topic, $message);
                        };
                        if ($@) {
                            LOGERR("Error in message handler for $topic: $@");
                        }
                    }
                );
            };
            if ($@) {
                LOGERR("Failed to subscribe to topic $topic: $@");
                die "Subscription failed: $@";
            }
        } else {
            foreach my $vin (@vins) {
                my $topic = "$stream_username/$vin";
                LOGINF("Subscribing to topic: $topic");

                eval {
                    $bmw_mqtt->subscribe(
                        topic => $topic,
                        qos => 0,
                        callback => sub {
                            my ($topic, $message) = @_;
                            eval {
                                handle_bmw_message($topic, $message);
                            };
                            if ($@) {
                                LOGERR("Error in message handler for $topic: $@");
                            }
                        }
                    );
                };
                if ($@) {
                    LOGERR("Failed to subscribe to topic $topic: $@");
                    die "Subscription failed: $@";
                }
            }
        }

        LOGINF("Subscriptions registered");
    };

    if ($@) {
        LOGERR("Failed to setup BMW MQTT: $@");
        return 0;
    }

    return 1;
}

#
# Logging
#

sub create_log {
    return LoxBerry::Log->new(
        name => "bridge-$account_id",
        stderr => $daemon ? 0 : 1,  # Foreground: also print to terminal
        addtime => 1  # Add timestamps to log entries
    );
}

# LoxBerry::Log never flushes its file handle, so lines of a quiet daemon
# stay in Perl's buffer for a long time. There is no public accessor for the
# handle; it exists after the first write following LOGSTART (which closes it).
sub enable_log_autoflush {
    my $fh = $log->{'_FH'};
    $fh->autoflush(1) if $fh;
}

# LoxBerry's hourly log maintenance deletes log files over 1 MB, but the open
# handle keeps writing into the deleted file. Start a new log session then.
sub reopen_log_if_deleted {
    my $old_filename = $log->filename;
    return if !$old_filename || -e $old_filename;

    my $new_log = create_log();
    $new_log->default;  # Make it the target of LOGINF etc.
    $log = $new_log;    # Drops the old object (its DESTROY closes the handle)

    LOGSTART("BMW CarData Bridge");
    LOGINF("Previous log file was removed by LoxBerry log maintenance: $old_filename");
    enable_log_autoflush();
}

#
# Message Handling
#

sub handle_bmw_message {
    my ($topic, $message) = @_;

    LOGDEB("Received from BMW: $topic => $message");

    $cycle_messages_received++;
    if ($cycle_messages_received == 1) {
        my $elapsed = sprintf('%.1f', time - $cycle_started_at);
        LOGINF("First message from BMW in this connection received after ${elapsed}s");
    }

    # BMW may bundle several descriptors into one message. Split them into
    # single-descriptor messages so the MQTT Gateway creates the same
    # subtopics as for unbundled messages.
    my @parts = split_bmw_message($message);
    LOGDEB("Split message on $topic into " . scalar(@parts) . " descriptor messages") if @parts > 1;

    # Forward to LoxBerry MQTT Gateway
    forward_to_loxberry($topic, $_) for @parts;
}

# Returns the message unchanged if it carries at most one descriptor (or is
# not JSON). Otherwise returns one message per descriptor, each keeping the
# original envelope (vin, entityId, timestamp, ...). A top-level array of
# messages is flattened the same way. "children" payloads (DTCs) are left
# untouched, as their descriptors belong together.
sub split_bmw_message {
    my ($message) = @_;

    my $decoded = eval { decode_json($message) };
    return ($message) unless ref $decoded;

    if (ref $decoded eq 'ARRAY') {
        my @parts = map { ref $_ eq 'HASH' ? split_descriptors($_) : () } @$decoded;
        return @parts ? @parts : ($message);
    }

    my $data = ref $decoded eq 'HASH' ? $decoded->{data} : undef;
    return ($message) unless ref $data eq 'HASH' && keys %$data > 1;

    return split_descriptors($decoded);
}

sub split_descriptors {
    my ($envelope) = @_;

    my $data = $envelope->{data};
    return (encode_json($envelope)) unless ref $data eq 'HASH' && %$data;

    return map { encode_json({ %$envelope, data => { $_ => $data->{$_} } }) } sort keys %$data;
}

sub forward_to_loxberry {
    my ($topic, $message) = @_;

    return unless $loxberry_mqtt;

    # Remove username from topic (BMW format: <username>/<vin>)
    # We only want the VIN part for LoxBerry
    my $stream_username = $current_config->{stream_username} || '';
    my $topic_without_username = $topic;

    if ($stream_username && $topic =~ /^\Q$stream_username\E\/(.+)$/) {
        $topic_without_username = $1;  # Extract everything after username/
        LOGDEB("Stripped username from topic: $topic -> $topic_without_username");
    }

    # Transform topic with prefix
    my $prefix = $current_config->{mqtt_topic_prefix} || 'bmw';
    my $loxberry_topic = "$prefix/$topic_without_username";

    # Publish to LoxBerry MQTT Gateway with retain flag
    # Using retain() ensures the last value is stored permanently by the broker
    eval {
        $loxberry_mqtt->retain($loxberry_topic, $message);
        LOGDEB("Forwarded to LoxBerry (retained): $loxberry_topic => $message");

        # Increment message counters
        $messages_total++;
        $messages_since_last_report++;
    };

    if ($@) {
        LOGERR("Failed to forward message to LoxBerry: $@");
    }
}

#
# Cleanup
#

sub cleanup_connections {
    LOGINF("Cleaning up connections...");

    # Cleanup BMW MQTT connection
    # AnyEvent::MQTT has cleanup() method to destroy resources
    if ($bmw_mqtt) {
        eval {
            $bmw_mqtt->cleanup();
            undef $bmw_mqtt;
            LOGDEB("BMW MQTT connection cleaned up");
        };
        if ($@) {
            LOGERR("Error cleaning up BMW MQTT: $@");
        }
    }

    # DO NOT cleanup LoxBerry MQTT connection - it's persistent across reconnects
    # The LoxBerry MQTT connection is established once at startup and reused
    # Only cleanup when bridge is shutting down completely
    LOGDEB("LoxBerry MQTT connection kept alive for next reconnect");

    $connection_active = 0;
    LOGDEB("Cleanup complete");
}

#
# Daemonization
#

sub daemonize {
    use POSIX qw(setsid);

    chdir '/' or die "Can't chdir to /: $!";
    open STDIN, '<', '/dev/null' or die "Can't read /dev/null: $!";
    # Per-account file for Perl warnings and crashes (read by bridge-control.sh)
    open STDOUT, '>>', "$log_dir/bridge-$account_id.log" or die "Can't write to log: $!";
    open STDERR, '>>&STDOUT' or die "Can't dup stdout: $!";

    # Enable auto-flush for daemon log output
    STDOUT->autoflush(1);
    STDERR->autoflush(1);

    defined(my $pid = fork) or die "Can't fork: $!";
    # _exit skips destructors: a normal exit would run LoxBerry::Log's
    # DESTROY in the parent and close the log session the child continues
    POSIX::_exit(0) if $pid;

    setsid() or die "Can't start a new session: $!";

    # Write PID file
    my $pid_file = "$account_dir/bridge.pid";
    open(my $fh, '>', $pid_file) or die "Can't write PID file: $!";
    print $fh $$;
    close($fh);

    LOGINF("Daemonized with PID $$");
}

#
# Utility Functions
#

sub load_json {
    my ($filename) = @_;
    open(my $fh, '<', $filename) or die "Cannot read $filename: $!\n";
    my $content = do { local $/; <$fh> };
    close($fh);
    return decode_json($content);
}