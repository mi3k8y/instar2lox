#!/usr/bin/perl
# Instar2Lox - INSTAR Cloud object detection poller.
# Polls the INSTAR Cloud alarm list. When the cloud has analysed an uploaded
# alarm video and found a wanted object (person / vehicle / animal), it sends
#   <prefix>.<camera>.person=1   (and .vehicle / .animal)
# to the Miniserver and resets it to 0 after alarm_pulse_sec.
# False alarms marked by the cloud are never forwarded.
#
# Started and watched by worker.pl; can also be run in the foreground for debugging.

use strict;
use warnings;
use JSON;
use LoxBerry::System;
use LoxBerry::Log;

require "$lbpbindir/Instar2Lox.pm";

my $log = LoxBerry::Log->new(
    name => 'cloudd', filename => "$lbplogdir/cloudd.log", append => 1, addtime => 1, stderr => 0,
);
truncate("$lbplogdir/cloudd.log", 0) if -s "$lbplogdir/cloudd.log" && -s _ > 1_000_000;

if (my $other = Instar2Lox::cloudd_pid()) {
    exit 0 if $other != $$;
}
open(my $pf, '>', $Instar2Lox::CLOUD_PID) or die "Cannot write pid file: $!";
print $pf $$; close $pf;

my $running = 1;
$SIG{TERM} = $SIG{INT} = sub { $running = 0; };
$SIG{__DIE__} = sub {
    return if $^S;
    LOGCRIT("Cloud poller crashed: $_[0]");
    unlink $Instar2Lox::CLOUD_PID;
};

my $WAIT_ANALYSIS = 180;    # seconds to wait for the cloud's object detection

my $c = Instar2Lox::load_cfg();
my $cfg_mtime = (stat($Instar2Lox::CFG_FILE))[9] // 0;
my %pending;                # udp key => epoch when value 0 is due
my $next_poll = 0;
my $last_err  = '';

sub save_cs {
    my ($cs) = @_;
    Instar2Lox::save_json_atomic($Instar2Lox::CLOUD_FILE, $cs);
    chmod 0600, $Instar2Lox::CLOUD_FILE;
}

sub poll {
    my $cs  = Instar2Lox::load_json($Instar2Lox::CLOUD_FILE, {});
    my $now = time();
    my ($ok, $list, $e, $total) = Instar2Lox::cloud_alarms($c, $cs, 50);
    $cs->{last_poll} = $now;
    unless ($ok) {
        LOGERR($e) if $e ne $last_err;
        $last_err = $e;
        $cs->{error} = $e;
        save_cs($cs);
        return 0;
    }
    LOGOK("INSTAR Cloud reachable again") if $last_err ne '';
    $last_err = '';
    $cs->{error} = '';

    my $done = $cs->{done} ||= {};
    my $seen = $cs->{seen} ||= {};
    my $ev   = $cs->{events} ||= [];
    # First poll, or the poller was stopped for a while: take the current list as
    # already handled, so no old alarms are sent to Loxone.
    my $baseline = !$cs->{last_ok} || $now - $cs->{last_ok} > 600;
    $cs->{last_ok} = $now;
    my @want = Instar2Lox::cloud_wanted($c);
    my @udp;

    for my $al (sort { ($a->{alarm_id} // 0) <=> ($b->{alarm_id} // 0) } @$list) {
        my $aid = $al->{alarm_id} or next;
        my $cid = $al->{cam_id} // 0;
        my $cc  = $cs->{cams}{$cid} ||= {};
        $cc->{name} = $al->{name} // '';
        $cc->{last} = $al->{start} // '';
        $cc->{od}   = $al->{object_detection} if defined $al->{object_detection};
        next if $done->{$aid};
        if ($baseline) { $done->{$aid} = $now; next; }
        $seen->{$aid} //= $now;
        my $obj   = $al->{object} // -2;
        my $false = $al->{is_falsealarm} ? 1 : 0;
        # Wait for the cloud analysis unless it already decided.
        # (no waiting when object detection is off for this camera in the cloud)
        next if !$false && $obj < 1 && ($al->{object_detection} // 1) && $now - $seen->{$aid} < $WAIT_ANALYSIS;
        $done->{$aid} = $now;
        delete $seen->{$aid};
        my $tgt = Instar2Lox::cloud_target($c, $cid, $cc->{name});
        my %has = map { ($_ => 1) } Instar2Lox::cloud_object_keys($obj);
        my @hit = $false ? () : grep { $has{$_} } @want;
        if (@hit && length $tgt) {
            for my $k (@hit) {
                push @udp, ["$tgt.$k", 1];
                $pending{"$tgt.$k"} = $now + ($c->{global}{alarm_pulse_sec} || 2);
                $cc->{"count_$k"}++;
            }
            $cc->{last_sent} = $now;
        }
        $cc->{count_false}++ if $false;
        my $pf = Instar2Lox::alarm_plate_fields($al);
        push @$ev, { t => $now, start => $al->{start} // '', cam_id => $cid, name => $cc->{name}, target => $tgt,
                     object => $obj, false => $false, sent => join(',', @hit),
                     (%$pf ? (plate => join(' ', map { $pf->{$_} } sort keys %$pf)) : ()) };
    }
    # Field names the cloud really returns (shown in the UI, plate fields are not documented).
    if (@$list) { my %k = map { ($_ => 1) } map { keys %$_ } @$list; $cs->{fields} = [ sort keys %k ]; }

    push @udp, poll_plates($cs, $now, $baseline, $total);

    splice(@$ev, 0, @$ev - 60) if @$ev > 60;
    for my $k (keys %$done) { delete $done->{$k} if $now - $done->{$k} > 3 * 86400; }
    for my $k (keys %$seen) { delete $seen->{$k} if $now - $seen->{$k} > 86400; }
    save_cs($cs);

    if (@udp) {
        LOGINF('Cloud detection: ' . join(', ', map { $_->[0] } @udp));
        Instar2Lox::udp_send($c, \@udp) or LOGERR('UDP send failed');
    }
    LOGINF('Baseline taken: ' . scalar(@$list) . ' existing cloud alarm(s) ignored') if $baseline;
    return 1;
}

# Watched licence plates: the alarm list is queried with license=<plate>.
# Safety: once per start a plate that cannot exist is queried. If the cloud
# returns alarms for it, the filter is ignored and nothing is sent (otherwise
# every alarm would count as the watched car).
my $filter_ok;
sub poll_plates {
    my ($cs, $now, $baseline, $total) = @_;
    my @udp;
    return () unless @{ $c->{global}{cloud_plates} || [] };
    unless (defined $filter_ok) {
        my ($ok, undef, $e, $cnt) = Instar2Lox::cloud_alarms($c, $cs, 1, { license => 'ZZ00ZZ00' });
        return () unless $ok;
        $filter_ok = ($cnt // 0) == 0 ? 1 : 0;
        LOGWARN('The INSTAR Cloud ignores the licence plate filter - plate inputs are disabled') unless $filter_ok;
    }
    $cs->{plate_filter} = $filter_ok;
    my $pd = $cs->{plates} ||= {};
    my %active = map { ($_->{plate} => 1) } @{ $c->{global}{cloud_plates} || [] };
    delete $pd->{$_} for grep { !$active{$_} } keys %$pd;
    for my $w (@{ $c->{global}{cloud_plates} || [] }) {
        my $p  = $w->{plate};
        my $ps = $pd->{$p} ||= {};
        unless ($filter_ok) { $ps->{error} = 'the cloud ignores the plate filter - nothing sent'; next; }
        my ($ok, $list, $e) = Instar2Lox::cloud_alarms($c, $cs, 10, { license => $p });
        unless ($ok) { $ps->{error} = $e; next; }
        $ps->{error} = '';
        my $first = !$ps->{init} || $baseline;
        $ps->{init} = 1;
        my $done = $ps->{done} ||= {};
        for my $al (sort { ($a->{alarm_id} // 0) <=> ($b->{alarm_id} // 0) } @$list) {
            my $aid = $al->{alarm_id} or next;
            next if $done->{$aid};
            $done->{$aid} = $now;
            $ps->{last_alarm} = $al->{start} // '';
            $ps->{last_cam}   = $al->{name} // '';
            next if $first;
            # If the answer carries the plate, it must be ours.
            my $pf = Instar2Lox::alarm_plate_fields($al);
            my @pv = grep { /[A-Za-z0-9]{4,}/ } values %$pf;
            next if @pv && !grep { Instar2Lox::plate_norm($_) eq $p } @pv;
            my $key = "plate.$w->{name}";
            push @udp, [$key, 1];
            $pending{$key} = $now + ($c->{global}{alarm_pulse_sec} || 2);
            $ps->{count}++;
            $ps->{last_sent} = $now;
            push @{ $cs->{events} }, { t => $now, start => $al->{start} // '', cam_id => $al->{cam_id} // 0, name => $al->{name} // '',
                                       target => 'plate', object => $al->{object} // -2, false => 0, sent => $w->{name}, plate => $p };
        }
        for my $k (keys %$done) { delete $done->{$k} if $now - $done->{$k} > 7 * 86400; }
    }
    return @udp;
}

LOGOK('Cloud poller starting, every ' . ($c->{global}{cloud_poll_sec} || 15) . ' s, forwarding: ' . join(', ', Instar2Lox::cloud_wanted($c)) . ', plates: ' . (join(', ', map { $_->{plate} } @{ $c->{global}{cloud_plates} || [] }) || 'none'));

while ($running) {
    my $t = time();
    for my $k (keys %pending) {
        next if $pending{$k} > $t;
        Instar2Lox::udp_send($c, [[$k, 0]]);
        delete $pending{$k};
    }
    my $m = (stat($Instar2Lox::CFG_FILE))[9] // 0;
    if ($m != $cfg_mtime) {
        $c = Instar2Lox::load_cfg();
        $cfg_mtime = $m;
        $next_poll = 0;
        last unless $c->{global}{cloud_enable};
    }
    if ($t >= $next_poll) {
        my $ok = eval { poll() };
        LOGERR("Poll error: $@") unless defined $ok;
        my $iv = $c->{global}{cloud_poll_sec} || 15;
        $next_poll = time() + ($ok ? $iv : ($iv < 60 ? 60 : $iv));
    }
    sleep 1;
}

Instar2Lox::udp_send($c, [[$_, 0]]) for keys %pending;
unlink $Instar2Lox::CLOUD_PID;
LOGINF('Cloud poller stopped');
exit 0;
