#!/usr/bin/perl
# Instar2Lox - MQTT alarm listener.
# Subscribes to the INSTAR alarm topic on the LoxBerry broker and forwards
# every alarm as a UDP pulse "<prefix>.<camera>.alarm=<trigger>" followed by
# "<prefix>.<camera>.alarm=0" after alarm_pulse_sec.
#
# Topic layout of INSTAR Full HD: <prefix>/<MAC>/status/alarm/triggered
# with payload {"val":"<trigger>"}. The second topic level identifies the camera
# and is matched against the camera's MQTT ID (default: its MAC without colons).
#
# Started and watched by worker.pl; can also be run in the foreground for debugging.

use strict;
use warnings;
use JSON;
use Time::HiRes qw(time);
use POSIX qw(:sys_wait_h);
use LoxBerry::System;
use LoxBerry::Log;

require "$lbpbindir/Instar2Lox.pm";

my $log = LoxBerry::Log->new(
    name => 'alarmd', filename => "$lbplogdir/alarmd.log", append => 1, addtime => 1, stderr => 0,
);
truncate("$lbplogdir/alarmd.log", 0) if -s "$lbplogdir/alarmd.log" && -s _ > 1_000_000;

if (my $other = Instar2Lox::alarmd_pid()) {
    exit 0 if $other != $$;
}
open(my $pf, '>', $Instar2Lox::PID_FILE) or die "Cannot write pid file: $!";
print $pf $$; close $pf;

my $running = 1;
$SIG{TERM} = $SIG{INT} = sub { $running = 0; };
$SIG{__DIE__} = sub {
    return if $^S;    # inside eval
    LOGCRIT("Alarm listener crashed: $_[0]");
    unlink $Instar2Lox::PID_FILE;
};

eval { require Net::MQTT::Simple; 1 } or do {
    LOGCRIT("Perl module Net::MQTT::Simple not available - cannot listen for alarms");
    unlink $Instar2Lox::PID_FILE; exit 1;
};
$ENV{MQTT_SIMPLE_ALLOW_INSECURE_LOGIN} = 1;

my ($c, $cfg_mtime, %by_id, $map_time);
my %pending;     # cam_id => epoch when alarm=0 is due
my %last_sent;   # cam_id => epoch of the last alarm forwarded to Loxone
my %traffic;     # topic ID (2nd level) => { last, count, last_topic }
my ($traffic_dirty, $traffic_saved) = (0, 0);
my ($sub_topic, $alarm_re);
my %local_pid;   # child pid => cam_id of a running local object detection
my %local_run;   # cam_id => { pid, start }
my %local_last;  # cam_id => epoch of the last local detection started
my %seen_alarm;  # cam_id => epoch of the last alarm message of any kind
my %ref_next;    # cam_id => epoch when its next reference image is due
my $ref_check = 0;   # epoch of the next look at %ref_next

# Subscribe to the whole prefix (e.g. instar/#) so every camera that talks to the
# broker is visible in the UI; alarms are filtered with the configured pattern.
sub topics_from_cfg {
    my $at = $c->{global}{alarm_topic};
    my ($root) = split m{/}, $at;
    $sub_topic = "$root/#";
    my $re = join('/', map { $_ eq '+' ? '[^/]+' : $_ eq '#' ? '.*' : quotemeta($_) } split(m{/}, $at, -1));
    $alarm_re = qr{^$re$};
}

sub save_traffic {
    my $f = "$lbpdatadir/mqtt_traffic.json";
    my $old = Instar2Lox::load_json($f, {});
    $old->{ids}{$_} = $traffic{$_} for keys %traffic;
    Instar2Lox::save_json_atomic($f, $old);
    ($traffic_dirty, $traffic_saved) = (0, time());
}

sub on_any {
    my ($topic, $msg) = @_;
    my @parts = split m{/}, $topic;
    my $key = uc($parts[1] // '');
    if (length $key) {
        my $t = $traffic{$key} ||= { count => 0 };
        $t->{last} = int(time()); $t->{count}++; $t->{last_topic} = $topic;
        $traffic_dirty = 1;
    }
    on_message($topic, $msg) if $topic =~ $alarm_re;
}

sub load_map {
    $c = Instar2Lox::load_cfg();
    $cfg_mtime = (stat($Instar2Lox::CFG_FILE))[9] // 0;
    my $st = Instar2Lox::read_state();
    my $bl = Instar2Lox::broker_log_info();
    my %old = %by_id;
    %by_id = ();
    my %cfg = map { ($_->{id} => $_) } @{ $c->{cameras} };
    # IDs seen before stay valid while their camera is still configured.
    for my $k (keys %old) { my $id = $old{$k}{id}; $by_id{$k} = $cfg{$id} if $cfg{$id}; }
    for my $cam (@{ $c->{cameras} }) {
        $by_id{$_} = $cam for Instar2Lox::topic_ids($cam, $st, $bl);
    }
    $map_time = time();
}

sub save_alarm {
    my ($id, $val, $topic) = @_;
    my $as = Instar2Lox::load_json($Instar2Lox::ALARM_FILE, {});
    if (defined $id) {
        my $e = $as->{cams}{$id} ||= {};
        $e->{last} = int(time()); $e->{val} = $val; $e->{count} = ($e->{count} // 0) + 1;
    } else {
        my $u = $as->{unknown} ||= {};
        $u->{$topic} = int(time());
        my @k = sort { $u->{$b} <=> $u->{$a} } keys %$u;
        delete $u->{$_} for @k[20 .. $#k];
    }
    Instar2Lox::save_json_atomic($Instar2Lox::ALARM_FILE, $as);
}

# Local AI: analyse still images of the camera in a child process, so the MQTT
# loop keeps running. One detection per camera and two in total at a time -
# further alarms of that camera during the analysis are covered by its snapshots.
sub start_local {
    my ($cam, $val) = @_;
    my $id  = $cam->{id};
    my $now = time();
    return if $local_run{$id} || (grep { $_ ne '_ref' } keys %local_run) >= 2;
    return if $local_last{$id} && $now - $local_last{$id} < ($c->{global}{local_cooldown_sec} // 10);
    my $pid = fork();
    unless (defined $pid) { LOGERR("Local AI: fork failed: $!"); return; }
    if ($pid) {
        $local_pid{$pid} = $id; $local_run{$id} = { pid => $pid, start => $now }; $local_last{$id} = $now;
        return;
    }
    # Child. Must never touch the MQTT connection or the pid file of the parent
    # and always leaves with _exit (no END blocks, no destructors).
    $SIG{__DIE__} = 'DEFAULT'; $SIG{TERM} = $SIG{INT} = 'DEFAULT';
    eval {
        my $r = Instar2Lox::local_detect($c, $cam);
        Instar2Lox::local_store($cam, $r, 'alarm', $val);
        if (!$r->{ok}) {
            LOGWARN("Local AI '$cam->{name}': $r->{error}");
        } else {
            my @hit = @{ $r->{hit} };
            LOGINF("Local AI '$cam->{name}' trigger=$val: person $r->{person} %, vehicle $r->{vehicle} %, animal $r->{animal} % "
                . "($r->{snapshots} image(s), $r->{ms} ms"
                . ($r->{unchanged} ? ", $r->{unchanged} unchanged object(s) ignored" : '')
                . ($r->{ref_age} >= 0 ? ", reference $r->{ref_age} s old" : ', no reference') . ')'
                . (@hit ? ' -> ' . join(', ', @hit) : ''));
            if (@hit) {
                Instar2Lox::udp_send($c, [map { ["$id.local_$_", $r->{$_}] } @hit]) or LOGERR("UDP send failed");
                select(undef, undef, undef, $c->{global}{alarm_pulse_sec} || 2);
                Instar2Lox::udp_send($c, [map { ["$id.local_$_", 0] } @hit]);
            }
        }
        1;
    } or LOGERR("Local AI '$cam->{name}' failed: $@");
    POSIX::_exit(0);
}

# Local AI change check: every local_ref_min minutes take a fresh reference
# image of each Local AI camera that has been quiet for 45 seconds. Done in a
# child process, because an unreachable camera blocks for the HTTP timeout.
sub refresh_refs {
    my $g   = $c->{global};
    my $now = time();
    return if $now < $ref_check || $local_run{_ref};
    $ref_check = $now + 5;
    return unless $g->{local_change};
    # A camera that is due but not quiet stays due and is taken as soon as it is.
    my @cams = grep { $_->{local_ai} && $now >= ($ref_next{ $_->{id} } // 0)
                      && $now - ($seen_alarm{ $_->{id} } // 0) > 45 && !$local_run{ $_->{id} } } @{ $c->{cameras} };
    return unless @cams;
    $ref_next{ $_->{id} } = $now + 60 * ($g->{local_ref_min} || 5) for @cams;
    my $pid = fork();
    return unless defined $pid;
    if ($pid) { $local_pid{$pid} = '_ref'; $local_run{_ref} = { pid => $pid, start => $now }; return; }
    $SIG{__DIE__} = 'DEFAULT'; $SIG{TERM} = $SIG{INT} = 'DEFAULT';
    eval {
        for my $cam (@cams) {
            my ($ok, $e) = Instar2Lox::local_ref_update($c, $cam);
            LOGWARN("Local AI reference image '$cam->{name}': $e") unless $ok;
        }
        1;
    };
    POSIX::_exit(0);
}

sub reap_local {
    while ((my $k = waitpid(-1, WNOHANG)) > 0) {
        my $id = delete $local_pid{$k};
        delete $local_run{$id} if defined $id;
    }
    my $t = time();
    for my $id (keys %local_run) {
        next if $t - $local_run{$id}{start} < 90;
        LOGWARN("Local AI: analysis of '$id' did not finish in 90 s - stopped");
        kill('KILL', $local_run{$id}{pid});
        delete $local_pid{ $local_run{$id}{pid} }; delete $local_run{$id};
    }
}

sub on_message {
    my ($topic, $msg) = @_;
    my @parts = split m{/}, $topic;
    my $key = uc($parts[1] // '');
    my $val = 0;
    if (defined $msg && $msg =~ /^\s*\{/) {
        my $d = eval { decode_json($msg) } || {};
        $val = $d->{val} // 0;
    } elsif (defined $msg) {
        ($val) = $msg =~ /(\d+)/; $val //= 0;
    }
    $val = int($val);
    my $cam = $by_id{$key};
    # The camera may have (re)connected after the mapping was built - typical after
    # a LoxBerry or broker restart, when the broker log starts empty. Rebuild the
    # mapping (at most every 5 s) and try again before calling the ID unknown.
    if (!$cam && time() - $map_time > 5) {
        load_map();
        $cam = $by_id{$key};
    }
    unless ($cam) {
        LOGINF("Alarm from unknown camera ID '$key' (topic $topic, val=$val) - set its MQTT ID in the plugin");
        save_alarm(undef, $val, $topic);
        return;
    }
    return unless $val > 0;
    $seen_alarm{ $cam->{id} } = time();
    save_alarm($cam->{id}, $val, $topic);
    # Areas not forwarded for this camera (e.g. a road area used only for
    # licence plate recordings in the cloud) are counted but not sent.
    unless (Instar2Lox::alarm_forwarded($cam, $val)) {
        my $as = Instar2Lox::load_json($Instar2Lox::ALARM_FILE, {});
        $as->{cams}{ $cam->{id} }{filtered}++;
        Instar2Lox::save_json_atomic($Instar2Lox::ALARM_FILE, $as);
        return;
    }
    start_local($cam, $val) if $c->{global}{local_enable} && $cam->{local_ai};
    # Cooldown: a camera that triggers every few seconds (tree, insects, rain)
    # must not make the Intercom ring non-stop. Alarms are still counted.
    my $cd = $c->{global}{alarm_cooldown_sec} // 30;
    my $now = time();
    if ($cd && $last_sent{ $cam->{id} } && $now - $last_sent{ $cam->{id} } < $cd) {
        my $as = Instar2Lox::load_json($Instar2Lox::ALARM_FILE, {});
        $as->{cams}{ $cam->{id} }{suppressed}++;
        Instar2Lox::save_json_atomic($Instar2Lox::ALARM_FILE, $as);
        return;
    }
    $last_sent{ $cam->{id} } = $now;
    LOGINF("ALARM '$cam->{name}' trigger=$val");
    Instar2Lox::udp_send($c, [["$cam->{id}.alarm", $val]]) or LOGERR("UDP send failed");
    $pending{ $cam->{id} } = $now + ($c->{global}{alarm_pulse_sec} || 2);
    my $as = Instar2Lox::load_json($Instar2Lox::ALARM_FILE, {});
    $as->{cams}{ $cam->{id} }{sent}++;
    $as->{cams}{ $cam->{id} }{last_sent} = int($now);
    Instar2Lox::save_json_atomic($Instar2Lox::ALARM_FILE, $as);
}

load_map();
my $brk = Instar2Lox::broker_details();
my $host = $brk->{brokerhost} || 'localhost';
my $port = $brk->{brokerport} || 1883;
topics_from_cfg();
LOGOK("Alarm listener starting, broker $host:$port, listening on $sub_topic, alarms $c->{global}{alarm_topic}, " . scalar(keys %by_id) . " camera(s) mapped");

my $mqtt = Net::MQTT::Simple->new("$host:$port");
$mqtt->login($brk->{brokeruser}, $brk->{brokerpass}) if $brk->{brokeruser};
$mqtt->subscribe($sub_topic => \&on_any);

while ($running) {
    eval { $mqtt->tick(0.5); 1 } or do { LOGWARN("MQTT error: $@"); sleep 5; };
    my $t = time();
    reap_local() if %local_run;
    refresh_refs();
    for my $id (keys %pending) {
        next if $pending{$id} > $t;
        Instar2Lox::udp_send($c, [["$id.alarm", 0]]);
        delete $pending{$id};
    }
    # Reload mapping when config changed, otherwise once a minute (MACs may appear later).
    my $m = (stat($Instar2Lox::CFG_FILE))[9] // 0;
    if ($m != $cfg_mtime || $t - $map_time > 60) {
        my $old_topic = $c->{global}{alarm_topic};
        load_map();
        last unless $c->{global}{alarm_enable};
        if ($c->{global}{alarm_topic} ne $old_topic) {
            my $old_sub = $sub_topic;
            topics_from_cfg();
            if ($sub_topic ne $old_sub) {
                $mqtt->unsubscribe($old_sub);
                $mqtt->subscribe($sub_topic => \&on_any);
            }
            LOGINF("Alarm topic changed to $c->{global}{alarm_topic}");
        }
    }
    save_traffic() if $traffic_dirty && $t - $traffic_saved > 10;
}
save_traffic() if $traffic_dirty;

Instar2Lox::udp_send($c, [["$_.alarm", 0]]) for keys %pending;
eval { $mqtt->disconnect };
unlink $Instar2Lox::PID_FILE;
LOGINF("Alarm listener stopped");
exit 0;
