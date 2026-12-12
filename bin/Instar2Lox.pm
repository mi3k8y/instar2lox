#!/usr/bin/perl
# Instar2Lox - shared library
# Used by index.cgi (web UI), worker.pl (cron) and alarmd.pl (MQTT listener).
# Supports INSTAR Full HD (1080p) cameras via their param.cgi HTTP API.

package Instar2Lox;

use strict;
use warnings;
use JSON;
use Fcntl qw(:flock);
use IO::Socket::INET;
use POSIX qw(strftime);
use Time::HiRes ();
use LoxBerry::System;

our $CFG_FILE   = "$lbpconfigdir/instar2lox.json";
our $STATE_FILE = "$lbpdatadir/state.json";
our $ALARM_FILE = "$lbpdatadir/alarm_state.json";
our $LOCK_FILE  = "$lbpdatadir/state.lock";
our $PID_FILE   = "$lbpdatadir/alarmd.pid";
our $CLOUD_PID  = "$lbpdatadir/cloudd.pid";
our $CLOUD_FILE = "$lbpdatadir/cloud_state.json";
our $CLOUD_API  = 'https://api.cloud.instar.de/api/v1';
our $LOCAL_FILE = "$lbpdatadir/local_state.json";

# Values sent to Loxone follow one rule: 0 = everything fine, so that the
# default value of a Virtual Input after a Miniserver restart is "no problem".

my %DEFAULT_GLOBAL = (
    user               => 'admin',
    pass               => '',
    ms_no              => 1,
    udp_port           => 7088,
    udp_prefix         => 'instar2lox',
    check_interval_min => 5,
    offline_threshold  => 2,
    reboot_grace_min   => 6,
    http_timeout       => 5,
    resend_hours       => 0,
    alarm_enable       => 1,
    alarm_topic        => 'instar/+/status/alarm/triggered',
    alarm_pulse_sec    => 2,
    alarm_cooldown_sec => 30,
    target_versions    => {},
    cloud_enable       => 0,
    cloud_user         => '',
    cloud_pass         => '',
    cloud_poll_sec     => 60,
    cloud_fast_sec     => 3,
    remote_routes      => '',
    plate_udp_port     => 55557,
    plate_api          => 'ms',
    stream_user        => '',
    stream_pass        => '',
    cloud_objects      => 'person',
    cloud_map          => {},
    cloud_plates       => [],
    local_enable       => 0,
    local_objects      => 'person',
    local_threshold    => 50,
    local_snapshots    => 3,
    local_tiles        => 1,
    local_cooldown_sec => 10,
    local_change       => 1,
    local_change_min   => 25,
    local_ref_min      => 5,
);

# --------------------------------------------------------------------------
# JSON / config / state
# --------------------------------------------------------------------------

sub load_json {
    my ($f, $default) = @_;
    return $default unless -f $f;
    open(my $fh, '<', $f) or return $default;
    local $/; my $raw = <$fh>; close $fh;
    my $d = eval { decode_json($raw) };
    return defined $d ? $d : $default;
}

sub save_json_atomic {
    my ($f, $d) = @_;
    my $tmp = "$f.tmp.$$";
    open(my $fh, '>', $tmp) or return 0;
    print $fh JSON->new->utf8->canonical(1)->pretty->encode($d);
    close $fh;
    return rename($tmp, $f) ? 1 : 0;
}

sub load_cfg {
    my $c = load_json($CFG_FILE, {});
    $c->{global}  ||= {};
    $c->{cameras} ||= [];
    for my $k (keys %DEFAULT_GLOBAL) {
        $c->{global}{$k} = $DEFAULT_GLOBAL{$k} unless defined $c->{global}{$k};
    }
    for my $cam (@{ $c->{cameras} }) {
        $cam->{port}    ||= 80;
        $cam->{monitor} = 1 unless defined $cam->{monitor};
        $cam->{user}    //= '';
        $cam->{pass}    //= '';
        $cam->{mqtt_id} //= '';
        $cam->{local_ai} //= 0;
        $cam->{reboot}  ||= { mode => 'off' };
        $cam->{reboot}{mode} ||= 'off';
        $cam->{reboot}{hour}   //= 3;
        $cam->{reboot}{minute} //= 30;
        $cam->{reboot}{dow}    //= 7;
        $cam->{reboot}{dom}    //= 1;
    }
    return $c;
}

sub save_cfg {
    my ($c) = @_;
    my $ok = save_json_atomic($CFG_FILE, $c);
    chmod 0600, $CFG_FILE;
    return $ok;
}

sub find_cam {
    my ($c, $id) = @_;
    for my $cam (@{ $c->{cameras} }) { return $cam if $cam->{id} eq $id; }
    return undef;
}

sub read_state { return load_json($STATE_FILE, {}); }

# Locked read-modify-write of state.json (worker and web UI both write it).
sub with_state {
    my ($code) = @_;
    open(my $lk, '>>', $LOCK_FILE) or return;
    flock($lk, LOCK_EX);
    my $st = load_json($STATE_FILE, {});
    $st->{cams} ||= {};
    $st->{meta} ||= {};
    my $ret = $code->($st);
    save_json_atomic($STATE_FILE, $st);
    flock($lk, LOCK_UN);
    close $lk;
    return $ret;
}

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------

sub slug {
    my ($s) = @_;
    $s = lc($s // '');
    $s =~ s/[^a-z0-9]+//g;
    return $s;
}

sub urlenc {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s =~ s/([^A-Za-z0-9\-_.~])/sprintf("%%%02X", ord($1))/ge;
    return $s;
}

sub html {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g;
    return $s;
}

sub fmt_time {
    my ($t) = @_;
    return '-' unless $t;
    return strftime('%Y-%m-%d %H:%M', localtime($t));
}

# Parse INSTAR CGI responses: lines like  var softVersion="4.1.2.48";
# (Full HD) or  softVersion="v0.0.1";  (2K+). Returns hashref.
sub parse_vars {
    my ($text) = @_;
    my %v;
    return \%v unless defined $text;
    while ($text =~ /([A-Za-z0-9_]+)\s*=\s*"([^"]*)"/g) { $v{$1} = $2; }
    return \%v;
}

# Compare dotted version strings numerically ("4.1.2.48" vs "4.1.10").
# Non-numeric prefixes such as "v" are ignored. Returns -1/0/1.
sub vcmp {
    my ($a, $b) = @_;
    my @a = ((defined $a ? $a : '') =~ /(\d+)/g);
    my @b = ((defined $b ? $b : '') =~ /(\d+)/g);
    my $n = @a > @b ? scalar @a : scalar @b;
    for my $i (0 .. $n - 1) {
        my $x = $a[$i] // 0; my $y = $b[$i] // 0;
        return -1 if $x < $y;
        return 1  if $x > $y;
    }
    return 0;
}

sub mac_id {
    my ($mac) = @_;
    $mac = uc($mac // '');
    $mac =~ s/[^0-9A-F]//g;
    return $mac;
}

# --------------------------------------------------------------------------
# Camera HTTP API
# --------------------------------------------------------------------------

sub cam_creds {
    my ($c, $cam) = @_;
    my $u = length($cam->{user}) ? $cam->{user} : $c->{global}{user};
    my $p = length($cam->{pass}) ? $cam->{pass} : $c->{global}{pass};
    return ($u, $p);
}

sub cam_base {
    my ($cam) = @_;
    my $port = $cam->{port} || 80;
    return "http://$cam->{ip}" . ($port == 80 ? '' : ":$port");
}

# Calls /param.cgi?<query> with -usr/-pwd. Returns (ok, vars, error, raw).
sub cgi_call {
    my ($c, $cam, $query, $timeout) = @_;
    require LWP::UserAgent;
    my ($u, $p) = cam_creds($c, $cam);
    my $url = cam_base($cam) . "/param.cgi?$query&-usr=" . urlenc($u) . "&-pwd=" . urlenc($p);
    my $ua = LWP::UserAgent->new(timeout => $timeout || $c->{global}{http_timeout} || 5);
    $ua->agent('instar2lox');
    my $res = $ua->get($url);
    return (0, {}, 'HTTP ' . $res->status_line, '') unless $res->is_success;
    my $raw  = $res->decoded_content // '';
    my $vars = parse_vars($raw);
    if ($raw =~ /unauthori[sz]ed|401 /i && !%$vars) {
        return (0, {}, 'Authentication failed', $raw);
    }
    return (1, $vars, '', $raw);
}

# Reads the camera's identity and versions. Fetches MAC only when missing.
sub fetch_info {
    my ($c, $cam, $have_mac) = @_;
    my ($ok, $v, $err) = cgi_call($c, $cam, 'cmd=getserverinfo');
    return (0, undef, $err) unless $ok;
    return (0, undef, 'Unexpected answer (no softVersion)') unless defined $v->{softVersion};
    my %info = map { $_ => $v->{$_} }
        grep { defined $v->{$_} }
        qw(model hardVersion softVersion webVersion name startdate sdstatus sdfreespace sdtotalspace upnpstatus facddnsstatus);
    unless ($have_mac) {
        my ($ok2, $n) = cgi_call($c, $cam, 'cmd=getnetattr');
        if ($ok2) {
            $info{mac}         = $n->{macaddress} if $n->{macaddress};
            $info{networktype} = $n->{networktype} if $n->{networktype};
        }
    }
    # Detection state, for the "active areas vs. forwarded areas" check.
    my ($ok3, $m) = cgi_call($c, $cam, 'cmd=getmdattr');
    if ($ok3 && defined $m->{m1_enable}) {
        $info{areas} = join(',', grep { ($m->{"m${_}_enable"} // '0') eq '1' } 1 .. 4);
    }
    my ($ok4, $pv) = cgi_call($c, $cam, 'cmd=getpirattr');
    $info{pir} = $pv->{pir_enable} if $ok4 && defined $pv->{pir_enable};
    my ($ok5, $lv) = cgi_call($c, $cam, 'cmd=getmdalarm&-aname=type');
    $info{pirlink} = $lv->{md_alarm_type} if $ok5 && defined $lv->{md_alarm_type};
    return (1, \%info, '');
}

sub reboot_cam {
    my ($c, $cam) = @_;
    my ($ok, $v, $err, $raw) = cgi_call($c, $cam, 'cmd=sysreboot');
    # Some firmwares close the connection immediately; treat an empty 200 as success.
    return ($ok, $err);
}

# MQTT settings live in get_instar_admin index 32:
# enable;external;address;port;sslport;auth;user;password[;more...]
sub get_mqtt_cfg {
    my ($c, $cam) = @_;
    my ($ok, $v, $err) = cgi_call($c, $cam, 'cmd=get_instar_admin&-index=32');
    return (0, undef, $err) unless $ok;
    my $raw = $v->{admin_value32};
    return (0, undef, 'Camera does not report MQTT settings (admin_value32)') unless defined $raw;
    my @f = split /;/, $raw, -1;
    my %m = (
        enable => $f[0] // '', external => $f[1] // '', address => $f[2] // '',
        port   => $f[3] // '', sslport  => $f[4] // '', auth    => $f[5] // '',
        user   => $f[6] // '', pass     => $f[7] // '', fields  => \@f,
    );
    return (1, \%m, '');
}

# Writes broker settings, keeping any trailing fields the firmware may add.
sub set_mqtt_cfg {
    my ($c, $cam, $addr, $port, $user, $pass) = @_;
    for my $x ($addr, $user, $pass) {
        return (0, 'Semicolon is not allowed in broker address, user or password') if $x =~ /;/;
    }
    my ($ok, $m, $err) = get_mqtt_cfg($c, $cam);
    return (0, "Cannot read current MQTT settings: $err") unless $ok;
    my @f = @{ $m->{fields} };
    $f[$_] //= '' for 0 .. 7;
    $f[0] = 1; $f[1] = 1; $f[2] = $addr; $f[3] = $port; $f[5] = 1; $f[6] = $user; $f[7] = $pass;
    $f[4] = 8883 unless length $f[4];
    my $value = join(';', @f);
    my ($ok2, $v, $err2) = cgi_call($c, $cam, 'cmd=set_instar_admin&-index=32&-value=' . urlenc($value));
    return (0, $err2) unless $ok2;
    # Verify by reading back.
    my ($ok3, $m3) = get_mqtt_cfg($c, $cam);
    return (0, 'Written, but read-back failed') unless $ok3;
    return (0, 'Written, but camera still reports different settings')
        unless $m3->{external} eq '1' && $m3->{address} eq $addr && $m3->{user} eq $user && $m3->{pass} eq $pass;
    return (1, '');
}

# --------------------------------------------------------------------------
# Firmware currency
# --------------------------------------------------------------------------

# Returns { cam_id => { outdated => 0/1, latest => 'x', source => 'target'|'fleet'|'' } }
# A configured target version per model wins; otherwise the highest version
# seen on cameras of the same model is the reference.
sub compute_outdated {
    my ($c, $st) = @_;
    my %best;
    for my $cam (@{ $c->{cameras} }) {
        my $i = $st->{cams}{ $cam->{id} }{info} or next;
        my $m = $i->{model} // ''; my $v = $i->{softVersion} // '';
        next unless length $m && length $v;
        $best{$m} = $v if !defined $best{$m} || vcmp($v, $best{$m}) > 0;
    }
    my %out;
    my $tv = $c->{global}{target_versions} || {};
    for my $cam (@{ $c->{cameras} }) {
        my $i = $st->{cams}{ $cam->{id} }{info};
        unless ($i && $i->{softVersion}) { $out{ $cam->{id} } = { outdated => 0, latest => '', source => '' }; next; }
        my $m = $i->{model} // '';
        my ($ref, $src) = defined $tv->{$m} && length $tv->{$m} ? ($tv->{$m}, 'target') : ($best{$m}, 'fleet');
        my $od = (defined $ref && vcmp($i->{softVersion}, $ref) < 0) ? 1 : 0;
        $out{ $cam->{id} } = { outdated => $od, latest => $ref // '', source => $src };
    }
    return \%out;
}

# --------------------------------------------------------------------------
# Reboot schedule
# --------------------------------------------------------------------------

# Returns a stamp identifying the due slot (e.g. "2026-11-12") when a reboot
# is due now, otherwise undef. A slot fires once within a 5-minute window.
sub reboot_due {
    my ($cam, $now) = @_;
    my $r = $cam->{reboot} || {};
    my $mode = $r->{mode} || 'off';
    return undef if $mode eq 'off';
    my @t = localtime($now);
    my ($min, $hour, $mday, $wday) = @t[1, 2, 3, 6];
    my $dow = $wday == 0 ? 7 : $wday;    # 1 = Monday .. 7 = Sunday
    return undef if $mode eq 'weekly'  && $dow  != ($r->{dow} || 7);
    return undef if $mode eq 'monthly' && $mday != ($r->{dom} || 1);
    my $sched = ($r->{hour} // 3) * 60 + ($r->{minute} // 0);
    my $cur   = $hour * 60 + $min;
    return undef unless $cur >= $sched && $cur < $sched + 5;
    return strftime('%Y-%m-%d', @t);
}

my @DOW = qw(- Mon Tue Wed Thu Fri Sat Sun);

sub schedule_text {
    my ($cam) = @_;
    my $r = $cam->{reboot} || {};
    my $m = $r->{mode} || 'off';
    return 'off' if $m eq 'off';
    my $hm = sprintf('%02d:%02d', $r->{hour} // 3, $r->{minute} // 0);
    return "daily $hm"                                  if $m eq 'daily';
    return "weekly $DOW[$r->{dow} || 7] $hm"            if $m eq 'weekly';
    return "monthly day " . ($r->{dom} || 1) . " $hm"   if $m eq 'monthly';
    return $m;
}

# --------------------------------------------------------------------------
# Loxone UDP
# --------------------------------------------------------------------------

sub ms_ip {
    my ($c) = @_;
    my %ms = LoxBerry::System::get_miniservers();
    my $no = $c->{global}{ms_no} || 1;
    return $ms{$no}{IPAddress} if $ms{$no} && $ms{$no}{IPAddress};
    for my $k (sort keys %ms) { return $ms{$k}{IPAddress} if $ms{$k}{IPAddress}; }
    return undef;
}

# Sends "prefix.key=value" datagrams. $pairs is an arrayref of [key, value].
# Optional $port overrides the configured UDP port (plate numbers use their own port).
sub udp_send {
    my ($c, $pairs, $port) = @_;
    return 0 unless @$pairs;
    my $ip = ms_ip($c) or return 0;
    my $sock = IO::Socket::INET->new(PeerAddr => $ip, PeerPort => $port || $c->{global}{udp_port}, Proto => 'udp')
        or return 0;
    my $pre = $c->{global}{udp_prefix};
    for my $p (@$pairs) { $sock->send("$pre.$p->[0]=$p->[1]"); }
    $sock->close;
    return scalar @$pairs;
}

# --------------------------------------------------------------------------
# Network discovery
# --------------------------------------------------------------------------

sub find_cam_ip {
    my ($c, $ip) = @_;
    for my $cam (@{ $c->{cameras} }) { return $cam if $cam->{ip} eq $ip; }
    return undef;
}

sub subnet_prefix {
    my $ip = LoxBerry::System::get_localip() // '';
    return $ip =~ /^(\d+\.\d+\.\d+)\.\d+$/ ? $1 : '';
}

# Scans <LoxBerry subnet>.1-254 for INSTAR cameras: TCP port 80 open, then
# param.cgi?cmd=getserverinfo with the common login. Runs 32 parallel workers
# (about 10 s for a /24). Returns arrayref of
#   { ip, name, info, auth_failed, known }
sub scan_subnet {
    my ($c) = @_;
    my $pre = subnet_prefix() or return [];
    my $self = LoxBerry::System::get_localip();
    my @ips = grep { $_ ne $self } map { "$pre.$_" } 1 .. 254;
    my $out = "$lbpdatadir/scan.tmp.$$";
    unlink $out;
    my $workers = 32;
    my @pids;
    for my $w (0 .. $workers - 1) {
        my $pid = fork();
        next unless defined $pid;
        if ($pid == 0) {
            for (my $i = $w; $i < @ips; $i += $workers) {
                my $ip = $ips[$i];
                my $s = IO::Socket::INET->new(PeerAddr => $ip, PeerPort => 80, Proto => 'tcp', Timeout => 0.6) or next;
                close $s;
                my $cam = { ip => $ip, port => 80, user => '', pass => '' };
                my ($ok, $info, $err) = fetch_info($c, $cam, 0);
                my $rec;
                if ($ok) { $rec = { ip => $ip, name => $info->{name} // '', info => $info }; }
                elsif ($err =~ /^HTTP 401/) {
                    # param.cgi exists but rejects the login: almost certainly an INSTAR
                    # camera with a different password. Report it so it can be added manually.
                    $rec = { ip => $ip, name => '', info => {}, auth_failed => 1 };
                }
                next unless $rec;
                if (open(my $fh, '>>', $out)) {
                    flock($fh, LOCK_EX);
                    print $fh JSON->new->utf8->encode($rec), "\n";
                    close $fh;
                }
            }
            POSIX::_exit(0);
        }
        push @pids, $pid;
    }
    waitpid($_, 0) for @pids;
    my @found;
    if (open(my $fh, '<', $out)) {
        while (my $l = <$fh>) { my $r = eval { JSON->new->utf8->decode($l) } or next; push @found, $r; }
        close $fh;
    }
    unlink $out;
    for my $f (@found) { $f->{known} = find_cam_ip($c, $f->{ip}) ? 1 : 0; }
    @found = sort { (split /\./, $a->{ip})[3] <=> (split /\./, $b->{ip})[3] } @found;
    return \@found;
}

# --------------------------------------------------------------------------
# Mosquitto log: MQTT client IDs and rejected logins per camera IP
# --------------------------------------------------------------------------

sub broker_log_file {
    my $h = $LoxBerry::System::lbhomedir // '/opt/loxberry';
    my @c = (glob("$h/log/system_tmpfs/mosquitto/*.log"), glob("$h/log/system/mosquitto/*.log"),
             glob("$h/log/plugins/mqttgateway/*mosquitto*"), glob("$h/log/*/*mosquitto*.log"),
             glob("$h/log/*/*/*mosquitto*.log"), '/var/log/mosquitto/mosquitto.log');
    my @ok = sort { (stat($b))[9] <=> (stat($a))[9] } grep { -f $_ && -r _ && -s _ } @c;
    return $ok[0];
}

# Returns { file, by_ip => { ip => { client_id, connected, rejected, rejected_count } },
#           kicks => { client_id => n } }  ("kicks" = same client ID connected twice)
sub broker_log_info {
    my $f = broker_log_file();
    my %r = (file => $f, by_ip => {}, kicks => {});
    return \%r unless $f;
    open(my $fh, '<', $f) or return \%r;
    my $size = -s $fh;
    if ($size > 3_000_000) { seek($fh, $size - 3_000_000, 0); <$fh>; }
    my $last_ip;
    while (my $l = <$fh>) {
        my ($ts) = $l =~ /^(\S+?):\s/;
        if ($l =~ /New connection from ([\d.]+):\d+/) { $last_ip = $1; next; }
        if ($l =~ /New client connected from ([\d.]+):\d+ as (\S+)/) {
            my $e = $r{by_ip}{$1} ||= {};
            $e->{client_id} = $2; $e->{connected} = $ts;
            next;
        }
        if ($l =~ /not authori[sz]ed/ && $last_ip) {
            my $e = $r{by_ip}{$last_ip} ||= {};
            $e->{rejected} = $ts; $e->{rejected_count} = ($e->{rejected_count} // 0) + 1;
            next;
        }
        if ($l =~ /Client (\S+) already connected, closing old connection/) { $r{kicks}{$1}++; next; }
        if ($l =~ /Client (\S+) (?:disconnected|has exceeded timeout)/) { $r{gone}{$1} = $ts; }
    }
    close $fh;
    return \%r;
}

# --------------------------------------------------------------------------
# Bulk settings (Full HD CGI, documented in the INSTAR 1080p CGI list)
# --------------------------------------------------------------------------

# Bulk settings shown to the user as plain options; the camera commands stay
# internal. All commands and variable names are taken from the public INSTAR
# 1080p CGI documentation (wiki.instar.com/en/1080p_Series_CGI_List).
#
# Each entry:
#   key, label, group, hint
#   get  => query whose answer holds the current value ('' = cannot be read)
#   var  => variable name in that answer, or code ref ($vars) -> value
#   set  => code ref ($value) -> list of queries
#   opts => [value => label, ...]   (value is what 'var' returns)
#   warn => text for an extra confirmation (destructive actions)

sub _u { return urlenc($_[0]); }

# Alarm schedule: 7 strings (Sun..Sat) of 48 half-hour slots, P = active.
sub sched_string {
    my ($v) = @_;
    return 'P' x 48 if $v eq 'always';
    return 'N' x 48 if $v eq 'never';
    my ($f, $t) = split /-/, $v;
    my $str = '';
    for my $slot (0 .. 47) {
        my $h = $slot / 2;
        my $on = $f > $t ? ($h >= $f || $h < $t) : ($h >= $f && $h < $t);
        $str .= $on ? 'P' : 'N';
    }
    return $str;
}

sub sched_value {
    my ($v) = @_;
    my @w = grep { defined } map { $v->{"week$_"} // $v->{"week${_}_md"} } 0 .. 6;
    return undef unless @w;
    my %u = map { $_ => 1 } @w;
    return 'per day' if keys %u > 1;
    my $s = $w[0];
    return 'always' if $s =~ /^P+$/;
    return 'never'  if $s =~ /^N+$/;
    for my $f (0 .. 23) {
        for my $t (0 .. 23) {
            next if $f == $t;
            return "$f-$t" if sched_string("$f-$t") eq $s;
        }
    }
    return 'custom';
}

my @ONOFF = (on => 'on', off => 'off');
# Camera range is 1-100 (0 is not accepted); "off" is the separate on/off setting.
my @SENS  = (map { ($_ => "$_ %") } 1, 5, map { $_ * 10 } 1 .. 10);
my @ONE0  = (1 => 'on', 0 => 'off');
my @SCHED = (always => 'always', (map { my ($f, $t) = @$_; ("$f-$t" => sprintf('%02d:00 - %02d:00', $f, $t)) }
             [18, 6], [19, 6], [20, 6], [21, 6], [22, 6], [18, 7], [20, 7], [22, 5], [8, 18]), never => 'never (alarm off)');

sub _mdalarm {
    my ($key, $label, $group, $aname, $hint) = @_;
    return { key => $key, label => $label, group => $group, hint => $hint,
             get => "cmd=getmdalarm&-aname=$aname", var => "md_${aname}_switch",
             set => sub { ("cmd=setmdalarm&-aname=$aname&-switch=" . _u($_[0])) }, opts => [@ONOFF] };
}

our @BULK = (
    # ---- Alarm
    { key => 'schedule', label => 'Alarm active', group => 'Alarm', hint => 'same time window every day',
      get => 'cmd=getscheduleex&-ename=md', var => \&sched_value, opts => [@SCHED],
      set => sub { my $w = sched_string($_[0]); my $d = join('', map { "&-week$_=$w" } 0 .. 6);
                   ("cmd=setscheduleex&-ename=md$d", "cmd=setbackupschedule&-ename=md$d") } },
    { key => 'pause', label => 'Alarm actions', group => 'Alarm', hint => 'pause all actions without changing anything else',
      get => '', opts => [70467841 => 'active', 70467840 => 'paused'], set => sub { ("cmd=insu&-arg=" . _u($_[0])) } },
    _mdalarm('server', 'HTTP alarm server', 'Alarm', 'server', 'calls the alarm server URL set in the camera (e.g. Loxone virtual input)'),
    { key => 'serverint', label => 'HTTP alarm server: min. pause', group => 'Alarm',
      get => 'cmd=getmdalarm&-aname=server', var => 'md_server_interval', opts => [map { ($_ => "$_ s") } 1, 5, 10, 15, 30, 45, 60],
      set => sub { ("cmd=setmdalarm&-aname=server&-switch=on&-interval=" . _u($_[0])) }, hint => 'also switches the alarm server on' },
    _mdalarm('sound', 'Siren / alarm sound', 'Alarm', 'sound'),
    _mdalarm('relay', 'Alarm output relay', 'Alarm', 'relay'),

    # ---- Detection
    (map { my $n = $_; { key => "md$n", label => "Motion zone $n", group => 'Detection',
        get => 'cmd=getmdattr', var => "m${n}_enable", opts => [@ONE0],
        set => sub { ("cmd=setmdattr&-name=$n&-enable=" . _u($_[0])) } } } 1 .. 4),
    { key => 'mdsens', label => 'Motion sensitivity', group => 'Detection', hint => 'all 4 zones',
      get => 'cmd=getmdattr', opts => [@SENS],
      var => sub { my $v = shift; my %u = map { $_ => 1 } grep { defined } map { $v->{"m${_}_sensitivity"} } 1 .. 4;
                   return keys %u == 1 ? (keys %u)[0] : (keys %u ? 'mixed' : undef) },
      set => sub { my $x = _u($_[0]); map { "cmd=setmdattr&-name=$_&-s=$x" } 1 .. 4 } },
    { key => 'pir', label => 'PIR sensor', group => 'Detection', get => 'cmd=getpirattr', var => 'pir_enable', opts => [@ONE0],
      set => sub { ("cmd=setpirattr&-pir_enable=" . _u($_[0])) } },
    { key => 'pirlink', label => 'Link PIR with areas', group => 'Detection',
      hint => 'alarm only when PIR and a motion area trigger together (fewer false alarms)',
      get => 'cmd=getmdalarm&-aname=type', var => 'md_alarm_type', opts => [@ONOFF],
      set => sub { ("cmd=setmdalarm&-aname=type&-switch=" . _u($_[0])) } },
    { key => 'io', label => 'Alarm input (terminal)', group => 'Detection', get => 'cmd=getioattr', var => 'io_enable', opts => [@ONE0],
      set => sub { ("cmd=setioattr&-io_enable=" . _u($_[0])) } },
    { key => 'audio', label => 'Sound detection', group => 'Detection', get => 'cmd=getaudioalarmattr', var => 'aa_enable', opts => [@ONE0],
      set => sub { ("cmd=setaudioalarmattr&-aa_enable=" . _u($_[0])) } },
    { key => 'audiosens', label => 'Sound sensitivity', group => 'Detection', get => 'cmd=getaudioalarmattr', var => 'aa_value',
      opts => [@SENS], set => sub { ("cmd=setaudioalarmattr&-aa_value=" . _u($_[0])) } },

    # ---- SD card
    _mdalarm('record', 'Alarm video to SD card', 'SD card', 'record'),
    _mdalarm('snap', 'Alarm snapshots to SD card', 'SD card', 'snap'),
    { key => 'snapcount', label => 'Snapshots per alarm', group => 'SD card', get => 'cmd=getalarmsnapattr', var => 'snap_count',
      opts => [map { ($_ => $_) } 1 .. 15], set => sub { ("cmd=setalarmsnapattr&-snap_count=" . _u($_[0])) } },
    { key => 'snapres', label => 'Snapshot resolution', group => 'SD card', get => 'cmd=getalarmsnapattr', var => 'snap_chn',
      opts => [11 => 'Full HD', 12 => 'medium', 13 => 'small'], set => sub { ("cmd=setalarmsnapattr&-snap_chn=" . _u($_[0])) } },
    { key => 'sddelete', label => 'Delete old recordings', group => 'SD card',
      get => 'cmd=get_instar_admin&-index=48', var => 'admin_value48',
      opts => [0 => 'when card is full', 2 => 'after 2 days', 7 => 'after 7 days', 14 => 'after 14 days', 28 => 'after 28 days'],
      set => sub { my $d = int($_[0]); ("cmd=set_instar_admin&-index=48&-value=$d", "cmd=setplancgi&-plancgi_enable_5=" . ($d ? 1 : 0)) } },
    { key => 'sdformat', label => 'Format SD card', group => 'SD card', get => '', opts => [format => 'FORMAT NOW'],
      warn => 'Formatting deletes ALL recordings on the SD card of every selected camera. Continue?',
      set => sub { ('cmd=sdfrmt') } },

    # ---- Notifications
    _mdalarm('emailsnap', 'E-mail with snapshot', 'Notifications', 'emailsnap'),
    { key => 'emailcount', label => 'Snapshots per e-mail', group => 'Notifications', get => 'cmd=getalarmsnapattr', var => 'email_snap_count',
      opts => [map { ($_ => $_) } 1 .. 15], set => sub { ("cmd=setalarmsnapattr&-email_snap_count=" . _u($_[0])) } },
    _mdalarm('ftpsnap', 'Snapshot to FTP', 'Notifications', 'ftpsnap'),
    { key => 'ftpcount', label => 'Snapshots per FTP upload', group => 'Notifications', get => 'cmd=getalarmsnapattr', var => 'ftp_snap_count',
      opts => [map { ($_ => $_) } 1 .. 15], set => sub { ("cmd=setalarmsnapattr&-ftp_snap_count=" . _u($_[0])) } },
    _mdalarm('ftprec', 'Video to FTP', 'Notifications', 'ftprec'),
    { key => 'cloud', label => 'Alarm video to INSTAR Cloud', group => 'Notifications',
      hint => 'needs an INSTAR Cloud account with this camera added', opts => [@ONOFF],
      read => sub { my ($c, $cam) = @_; my ($an, $v) = cloud_aname($c, $cam); return $an ? $v : 'n/a' },
      set  => sub { my ($val, $c, $cam) = @_; my ($an) = cloud_aname($c, $cam);
                    return $an ? ("cmd=setmdalarm&-aname=$an&-switch=" . _u($val)) : () },
      unsupported => 'this camera does not report a cloud alarm action' },

    # ---- Image & night vision
    { key => 'ir', label => 'IR LEDs', group => 'Image & night', get => 'cmd=getinfrared', var => 'infraredstat',
      opts => [auto => 'auto', close => 'off'], set => sub { ("cmd=setinfrared&-infraredstat=" . _u($_[0])) } },
    { key => 'daynight', label => 'Day / night mode', group => 'Image & night',
      get => 'cmd=get_instar_admin&-index=2', var => 'admin_value2', opts => [auto => 'auto', open => 'always colour', close => 'always black & white'],
      set => sub { my %t = (auto => [208, 190], open => [270, 270], close => [1, 1]); my $x = $t{ $_[0] } or return ();
                   ("cmd=set_instar_admin&-index=2&-value=" . _u($_[0]), "cmd=setircutattr&-saradc_switch_value=$x->[0]&-saradc_b2c_switch_value=$x->[1]") } },
    { key => 'wdr', label => 'WDR (backlight)', group => 'Image & night', get => 'cmd=getimageattr', var => 'wdr', opts => [@ONOFF],
      set => sub { ("cmd=setimageattr&-wdr=" . _u($_[0])) } },
    { key => 'brightness', label => 'Brightness', group => 'Image & night', get => 'cmd=getimageattr', var => 'brightness',
      opts => [map { ($_ * 10 => $_ * 10) } 0 .. 10], set => sub { ("cmd=setimageattr&-brightness=" . _u($_[0])) } },
    { key => 'contrast', label => 'Contrast', group => 'Image & night', get => 'cmd=getimageattr', var => 'contrast',
      opts => [map { ($_ * 10 => $_ * 10) } 0 .. 10], set => sub { ("cmd=setimageattr&-contrast=" . _u($_[0])) } },
    { key => 'flip', label => 'Flip image', group => 'Image & night', get => 'cmd=getimageattr', var => 'flip', opts => [@ONOFF],
      set => sub { ("cmd=setimageattr&-flip=" . _u($_[0])) } },
    { key => 'mirror', label => 'Mirror image', group => 'Image & night', get => 'cmd=getimageattr', var => 'mirror', opts => [@ONOFF],
      set => sub { ("cmd=setimageattr&-mirror=" . _u($_[0])) } },
    { key => 'osdtime', label => 'Show date / time', group => 'Image & night', get => 'cmd=getoverlayattr&-region=0', var => 'show_0', opts => [@ONE0],
      set => sub { ("cmd=setoverlayattr&-region=0&-show=" . _u($_[0])) } },
    { key => 'osdname', label => 'Show camera name', group => 'Image & night', get => 'cmd=getoverlayattr&-region=1', var => 'show_1', opts => [@ONE0],
      set => sub { ("cmd=setoverlayattr&-region=1&-show=" . _u($_[0])) } },

    # ---- System & network
    { key => 'leds', label => 'Status LEDs', group => 'System & network', get => 'cmd=getlightattr', opts => [@ONOFF],
      var => sub { my $v = shift; my %u = map { $_ => 1 } grep { defined } ($v->{light1_enable}, $v->{light2_enable}); keys %u == 1 ? (keys %u)[0] : (keys %u ? 'mixed' : undef) },
      set => sub { my $x = _u($_[0]); ("cmd=setlightattr&-light_index=1&-light_enable=$x", "cmd=setlightattr&-light_index=2&-light_enable=$x") } },
    { key => 'ntp', label => 'Time sync (NTP)', group => 'System & network', get => 'cmd=getntpattr',
      var => sub { my $v = shift; return undef unless defined $v->{ntpenable}; $v->{ntpenable} ? ($v->{ntpserver} // 'on') : 'off' },
      opts => ['tik.cesnet.cz' => 'tik.cesnet.cz', 'cz.pool.ntp.org' => 'cz.pool.ntp.org', 'pool.ntp.org' => 'pool.ntp.org', off => 'off'],
      set => sub { $_[0] eq 'off' ? ('cmd=setntpattr&-ntpenable=0') : ('cmd=setntpattr&-ntpenable=1&-ntpserver=' . _u($_[0]) . '&-ntpinterval=1') } },
    { key => 'tz', label => 'Time zone', group => 'System & network', get => 'cmd=getservertime',
      var => sub { my $v = shift; my $z = $v->{timeZone} // $v->{timezone}; return undef unless defined $z; $z =~ s/%2F/\//gi; $z . '|' . ($v->{dstmode} // '') },
      opts => ['Europe/Prague|on' => 'Prague, summer time on', 'Europe/Prague|off' => 'Prague, summer time off'],
      set => sub { my ($z, $d) = split /\|/, $_[0]; ("cmd=setservertime&-dstmode=" . _u($d) . "&-timezone=" . _u($z)) } },
    { key => 'upnp', label => 'UPnP port forwarding', group => 'System & network', get => '', opts => [@ONE0],
      hint => 'off is recommended inside a LAN', set => sub { ("cmd=setupnpattr&-upm_enable=" . _u($_[0])) } },
    { key => 'p2p', label => 'P2P cloud access', group => 'System & network', get => '', opts => [@ONE0],
      hint => 'needed for the INSTAR app outside your network and for INSTAR Cloud', set => sub { ("cmd=setsmartp2pattr&-smartp2p_enable=" . _u($_[0])) } },
);

# The Full HD cloud alarm action is in the WebUI but not in the public CGI list.
# Probe read-only for the action names the firmware may use and remember the
# one the camera answers with a switch value. Returns (aname, current value).
my %CLOUD_CACHE;
sub cloud_aname {
    my ($c, $cam) = @_;
    my $k = $cam->{ip};
    return @{ $CLOUD_CACHE{$k} } if $CLOUD_CACHE{$k};
    for my $an (qw(cloud cloudrec cloudsnap)) {
        my ($ok, $v) = cgi_call($c, $cam, "cmd=getmdalarm&-aname=$an");
        next unless $ok;
        my $val = $v->{"md_${an}_switch"};
        if (defined $val) { $CLOUD_CACHE{$k} = [$an, $val]; return ($an, $val); }
    }
    $CLOUD_CACHE{$k} = [];
    return ();
}

sub bulk_value {
    my ($b, $v) = @_;
    return ref $b->{var} ? $b->{var}->($v) : $v->{ $b->{var} };
}

sub bulk_read {
    my ($c, $cam) = @_;
    my (%out, %cache);
    for my $b (@BULK) {
        if ($b->{read}) { $out{ $b->{key} } = $b->{read}->($c, $cam) unless $out{_down}; next; }
        next unless $b->{get};
        $cache{ $b->{get} } ||= [ cgi_call($c, $cam, $b->{get}) ];
        my ($ok, $v, $err) = @{ $cache{ $b->{get} } };
        $out{ $b->{key} } = $ok ? bulk_value($b, $v) : undef;
        $out{_error} = $err if !$ok && !$out{_error};
        if (!$ok && $err =~ /^HTTP 5|timeout|connect/i) { $out{_down} = 1; last; }    # camera down - do not wait for every command
    }
    return \%out;
}

# Sends any param.cgi query; ok when HTTP 200 and no error text in the answer.
sub cgi_set {
    my ($c, $cam, $query) = @_;
    my ($ok, $v, $err, $raw) = cgi_call($c, $cam, $query);
    return (0, $err, $raw) unless $ok;
    return (0, 'Camera answered with an error', $raw) if $raw =~ /error|fail/i && $raw !~ /succeed/i;
    return (1, '', $raw);
}

# INSTAR Full HD alarm trigger codes (payload of status/alarm/triggered).
sub trigger_text {
    my ($v) = @_;
    my %t = (1 => 'zone 1', 2 => 'zone 2', 3 => 'zone 3', 4 => 'zone 4', 5 => 'PIR / alarm input', 6 => 'sound',
             7 => 'zone 1 + PIR', 8 => 'zone 2 + PIR', 9 => 'zone 3 + PIR', 10 => 'zone 4 + PIR', 99 => 'test alarm');
    return defined $v && $t{$v} ? $t{$v} : 'trigger ' . ($v // '?');
}

# Alarm sources a camera can report: trigger 1-4 = area, 7-10 = area 1-4 + PIR,
# 5 = PIR / alarm input, 6 = sound. Per camera, alarm_fwd lists the sources that
# are sent to Loxone (undefined = all). Example: an area only used for licence
# plate recordings in the cloud is not forwarded as an alarm.
our @ALARM_SOURCES = ([1, 'Area 1'], [2, 'Area 2'], [3, 'Area 3'], [4, 'Area 4'], [5, 'PIR / alarm input alone'], [6, 'Sound']);

sub alarm_source {
    my ($v) = @_;
    return 0 unless defined $v && $v =~ /^\d+$/;
    return $v - 6 if $v >= 7 && $v <= 10;
    return $v;
}

sub alarm_forwarded {
    my ($cam, $v) = @_;
    my $f = $cam->{alarm_fwd};
    return 1 unless ref $f eq 'ARRAY';
    my $src = alarm_source($v);
    return 1 if $src == 99 || $src == 0;    # test alarm / unknown code: always
    return scalar grep { $_ == $src } @$f;
}

sub alarm_fwd_text {
    my ($cam) = @_;
    my $f = $cam->{alarm_fwd};
    return 'all' unless ref $f eq 'ARRAY';
    my %on = map { ($_ => 1) } @$f;
    return 'none' unless %on;
    return join(', ', map { $_->[1] } grep { $on{ $_->[0] } } @ALARM_SOURCES);
}

# Compares the areas active in the camera with the areas forwarded to Loxone.
# Returns a list of warnings (empty = consistent or camera state unknown).
sub area_mismatch {
    my ($cam, $info) = @_;
    return () unless $info && defined $info->{areas};
    my %act = map { ($_ => 1) } grep { length } split /,/, $info->{areas};
    my $f = $cam->{alarm_fwd};
    my %fwd = ref $f eq 'ARRAY' ? map { ($_ => 1) } @$f : map { ($_ => 1) } 1 .. 6;
    my @w;
    my @dead = grep { $fwd{$_} && !$act{$_} } 1 .. 4;
    my @mute = grep { $act{$_} && !$fwd{$_} } 1 .. 4;
    push @w, 'area ' . join(', ', @dead) . ' set to Loxone but not active in the camera (never triggers)' if @dead && ref $f eq 'ARRAY';
    push @w, 'area ' . join(', ', @mute) . ' active in the camera but not sent to Loxone' if @mute;
    push @w, 'no area active in the camera' unless %act;
    return @w;
}

# All IDs under which a camera may appear as 2nd topic level, upper-case:
# manual MQTT ID, MQTT client ID (from the broker log), MAC without colons.
# Full HD firmwares differ in which one they use, so all are accepted.
sub topic_ids {
    my ($cam, $st, $bl) = @_;
    my @ids;
    push @ids, uc $cam->{mqtt_id} if length($cam->{mqtt_id} // '');
    my $cid = $bl && $bl->{by_ip}{ $cam->{ip} } ? $bl->{by_ip}{ $cam->{ip} }{client_id} : '';
    push @ids, uc $cid if length($cid // '');
    my $mac = mac_id($st->{cams}{ $cam->{id} }{info}{mac});
    push @ids, $mac if length $mac;
    my %seen;
    return grep { !$seen{$_}++ } @ids;
}

# Triggers an alarm on the camera (Full HD: cmd=pushhostalarm). The camera then
# runs its alarm actions - including the MQTT alarm topic - if they are active.
sub test_alarm {
    my ($c, $cam) = @_;
    my ($ok, $v, $err) = cgi_call($c, $cam, 'cmd=pushhostalarm');
    return ($ok, $err);
}

# --------------------------------------------------------------------------
# LoxBerry broker / alarm daemon
# --------------------------------------------------------------------------

sub broker_details {
    my $d = eval { require LoxBerry::IO; LoxBerry::IO::mqtt_connectiondetails() };
    return $d || {};
}

# --------------------------------------------------------------------------
# Background daemons (alarmd = MQTT listener, cloudd = INSTAR Cloud poller)
# --------------------------------------------------------------------------

sub _pid_of {
    my ($f) = @_;
    return 0 unless -f $f;
    open(my $fh, '<', $f) or return 0;
    my $pid = <$fh>; close $fh;
    $pid = int($pid // 0);
    return ($pid && kill(0, $pid)) ? $pid : 0;
}

sub _start_daemon {
    my ($name, $pidsub) = @_;
    return 1 if $pidsub->();
    my $pid = fork();
    return 0 unless defined $pid;
    if ($pid == 0) {
        POSIX::setsid();
        # Keep STDERR in the log, so a crash at start (missing module, broker
        # error) is visible in the web UI instead of disappearing.
        open(STDIN, '<', '/dev/null'); open(STDOUT, '>>', "$lbplogdir/$name.log"); open(STDERR, '>>', "$lbplogdir/$name.log");
        exec('/usr/bin/perl', "$lbpbindir/$name.pl") or POSIX::_exit(1);
    }
    for (1 .. 6) { select(undef, undef, undef, 0.5); return 1 if $pidsub->(); }
    return 0;
}

sub log_tail {
    my ($name, $n) = @_;
    open(my $fh, '<', "$lbplogdir/$name.log") or return '';
    my @l = <$fh>; close $fh;
    @l = @l[-$n .. -1] if @l > $n;
    return join('', @l);
}

sub alarmd_pid      { return _pid_of($PID_FILE); }
sub start_alarmd    { return _start_daemon('alarmd', \&alarmd_pid); }
sub stop_alarmd     { my $p = alarmd_pid() or return 1; kill('TERM', $p); return 1; }
sub alarmd_log_tail { return log_tail('alarmd', $_[0]); }

sub cloudd_pid      { return _pid_of($CLOUD_PID); }
sub start_cloudd    { return _start_daemon('cloudd', \&cloudd_pid); }
sub stop_cloudd     { my $p = cloudd_pid() or return 1; kill('TERM', $p); return 1; }

# --------------------------------------------------------------------------
# Remote access via Tailscale (LoxBerry as subnet router)
# The root helper /usr/local/sbin/instar2lox-tailscale is installed by postroot.sh
# and allowed for user loxberry in sudoers/sudoers.
# --------------------------------------------------------------------------

our $TS_HELPER = '/usr/local/sbin/instar2lox-tailscale';

sub ts_helper {
    my (@args) = @_;
    return (0, 'Tailscale helper not installed - reinstall the plugin') unless -x $TS_HELPER;
    my $pid = open(my $fh, '-|');
    return (0, "fork failed: $!") unless defined $pid;
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        exec('/usr/bin/sudo', '-n', $TS_HELPER, @args) or POSIX::_exit(127);
    }
    local $/;
    my $out = <$fh> // '';
    close $fh;
    my $rc = $? >> 8;
    return (0, $out =~ /password is required|not allowed/ ? 'sudo is not allowed for the helper - reinstall the plugin' : $out) if $rc;
    return (1, $out);
}

# { helper, installed, version, installing, forwarding, st => status json, err }
sub ts_info {
    my %i = (helper => (-x $TS_HELPER ? 1 : 0));
    my ($ok, $out) = ts_helper('info');
    unless ($ok) { $i{err} = $out; return \%i; }
    for (split /\n/, $out) { $i{$1} = $2 if /^(\w+)=(.*)$/; }
    if ($i{installed}) {
        my ($ok2, $js) = ts_helper('status');
        $i{st} = eval { decode_json($js) } || {} if $ok2;
    }
    return \%i;
}

sub default_routes {
    my $ip = LoxBerry::System::get_localip() // '';
    return $ip =~ /^(\d+\.\d+\.\d+)\.\d+$/ ? "$1.0/24" : '';
}

# Stream URLs for the Loxone (custom) Intercom. Uses the stream login if set.
sub cam_stream_urls {
    my ($c, $cam) = @_;
    my ($u, $p) = cam_creds($c, $cam);
    if (length($c->{global}{stream_user} // '')) { ($u, $p) = ($c->{global}{stream_user}, $c->{global}{stream_pass} // ''); }
    my $b = cam_base($cam);
    return {
        snap  => "$b/tmpfs/snap.jpg?usr=" . urlenc($u) . '&pwd=' . urlenc($p),
        mjpeg => "$b/mjpegstream.cgi?-chn=11&-usr=" . urlenc($u) . '&-pwd=' . urlenc($p),
        user  => $u,
        pass  => $p,
    };
}

# --------------------------------------------------------------------------
# INSTAR Cloud API (object detection of uploaded alarm videos)
# Token: GET /token?username&password (valid ~2 h)
# Alarms: GET /alarm/list?token&page_no&page_size -> data.alarmList[]
#   { alarm_id, start, cam_id, name, is_falsealarm, object, ... }
# object is a bit mask: 1 person, 2 vehicle, 4 animal; 0 unknown, -2 no detection.
# --------------------------------------------------------------------------

our @CLOUD_OBJECTS = (['person', 1, 'Person'], ['vehicle', 2, 'Vehicle'], ['animal', 4, 'Animal']);

our $CLOUD_CALLS = 0;

sub cloud_http {
    my ($path, $params) = @_;
    $CLOUD_CALLS++;
    require LWP::UserAgent;
    my $url = "$CLOUD_API/$path?" . join('&', map { "$_=" . urlenc($params->{$_}) } sort keys %$params);
    my $ua = LWP::UserAgent->new(timeout => 15);
    $ua->agent('instar2lox');
    my $res = $ua->get($url);
    my $d = eval { decode_json($res->decoded_content // '') };
    if (ref $d eq 'HASH' && defined $d->{status}) {
        return (1, $d->{data} || {}, '') if $d->{status} == 0;
        return (0, undef, ($d->{message} || 'error') . " (status $d->{status})");
    }
    return (0, undef, 'HTTP ' . $res->status_line) unless $res->is_success;
    return (0, undef, 'unexpected answer from INSTAR Cloud');
}

# $cs is the cloud state hash (token is cached there).
sub cloud_token {
    my ($c, $cs, $force) = @_;
    my $g = $c->{global};
    return (0, 'INSTAR Cloud login not set') unless length($g->{cloud_user}) && length($g->{cloud_pass});
    if (!$force && $cs->{token} && ($cs->{token_user} // '') eq $g->{cloud_user} && ($cs->{token_exp} // 0) - time() > 300) {
        return (1, $cs->{token});
    }
    my ($ok, $d, $e) = cloud_http('token', { username => $g->{cloud_user}, password => $g->{cloud_pass} });
    return (0, "Cloud login failed: $e") unless $ok && $d->{token};
    $cs->{token}      = $d->{token};
    $cs->{token_exp}  = $d->{token_expiration_time} || time() + 7200;
    $cs->{token_user} = $g->{cloud_user};
    return (1, $cs->{token});
}

# One page of the alarm list with an authenticated token (re-login once on error).
sub _cloud_list {
    my ($c, $cs, $params) = @_;
    my ($ok, $tok) = cloud_token($c, $cs);
    return (0, undef, $tok) unless $ok;
    my ($ok2, $d, $e) = cloud_http('alarm/list', { %$params, token => $tok });
    unless ($ok2) {    # token may have been revoked - log in again once
        ($ok, $tok) = cloud_token($c, $cs, 1);
        return (0, undef, $tok) unless $ok;
        ($ok2, $d, $e) = cloud_http('alarm/list', { %$params, token => $tok });
    }
    return (0, undef, $e) unless $ok2;
    return (1, $d, '');
}

# Newest alarms (any order handled). Returns (ok, [alarms], error, totalCount).
sub cloud_alarms {
    my ($c, $cs, $size, $extra) = @_;
    $size ||= 50;
    my %p = (page_no => 1, page_size => $size, %{ $extra || {} });
    my ($ok, $d, $e) = _cloud_list($c, $cs, \%p);
    return (0, undef, "Cloud alarm list: $e") unless $ok;
    my $list = $d->{alarmList} || [];
    # If the API returns the oldest alarms first, the newest are on the last page.
    my $pages = $d->{totalPages} || 1;
    if ($pages > 1 && @$list > 1 && ($list->[0]{alarm_id} // 0) < ($list->[-1]{alarm_id} // 0)) {
        my (undef, $d3) = _cloud_list($c, $cs, { %p, page_no => $pages });
        my (undef, $d4) = _cloud_list($c, $cs, { %p, page_no => $pages - 1 });
        $list = [ @{ ($d4 && $d4->{alarmList}) || [] }, @{ ($d3 && $d3->{alarmList}) || [] } ];
    }
    return (1, $list, '', $d->{totalCount} // scalar(@$list));
}

# Licence plates: normalised as the cloud prints them (upper case, no spaces / dashes).
sub plate_norm {
    my ($p) = @_;
    $p = uc($p // '');
    $p =~ s/[^A-Z0-9]//g;
    return $p;
}

# Text "1AB2345 = tesla" (one per line) <-> [{plate, name}]
sub plates_parse {
    my ($text) = @_;
    my (@out, %seen);
    for my $line (split /\r?\n/, $text // '') {
        next unless $line =~ /\S/;
        my ($p, $n) = split /=/, $line, 2;
        $p = plate_norm($p);
        next unless length $p && !$seen{$p}++;
        $n = lc($n // $p);
        $n =~ s/[^a-z0-9_]+/_/g; $n =~ s/^_+|_+$//g;
        $n = lc $p unless length $n;
        push @out, { plate => $p, name => $n };
    }
    return \@out;
}

sub plates_text {
    my ($c) = @_;
    return join("\n", map { "$_->{plate} = $_->{name}" } @{ $c->{global}{cloud_plates} || [] });
}

# --- Watched plates managed from Loxone (api.cgi) -------------------------

# Validates a plate name (Loxone input name part). Returns lower-case name or undef.
sub plate_name_ok {
    my ($n) = @_;
    $n = lc($n // '');
    $n =~ s/^\s+|\s+$//g;
    return $n =~ /^[a-z0-9_]{1,32}$/ ? $n : undef;
}

# Validates and normalises a licence plate: upper case, spaces and dashes removed,
# then only A-Z / 0-9, 2-10 characters. Returns the plate or undef.
sub plate_value_ok {
    my ($p) = @_;
    $p = uc($p // '');
    $p =~ s/[\s\-]+//g;
    return $p =~ /^[A-Z0-9]{2,10}$/ ? $p : undef;
}

# name => "PLATE1,PLATE2" (several spellings of one car share a name)
sub plates_by_name {
    my ($c) = @_;
    my %n;
    for my $w (@{ $c->{global}{cloud_plates} || [] }) { push @{ $n{ $w->{name} } }, $w->{plate}; }
    return { map { ($_ => join(',', @{ $n{$_} })) } keys %n };
}

# Sets the plate of a name (replaces all plates of that name). Returns (ok, message).
sub plate_set {
    my ($c, $name, $plate) = @_;
    my @l = @{ $c->{global}{cloud_plates} || [] };
    for my $w (@l) {
        return (0, "plate $plate is already used by '$w->{name}'") if $w->{plate} eq $plate && $w->{name} ne $name;
    }
    @l = grep { $_->{name} ne $name } @l;
    push @l, { plate => $plate, name => $name };
    $c->{global}{cloud_plates} = \@l;
    save_cfg($c);
    return (1, "$name=$plate");
}

sub plate_remove {
    my ($c, $name) = @_;
    my @l = @{ $c->{global}{cloud_plates} || [] };
    my @k = grep { $_->{name} ne $name } @l;
    return (0, "no plate named '$name'") if @k == @l;
    $c->{global}{cloud_plates} = \@k;
    save_cfg($c);
    return (1, "$name removed");
}

# Sends "prefix.plate.<name>.number=<PLATE>" for the given names (all if none given)
# to the plate UDP port. A removed name gets an empty value.
sub plate_numbers_udp {
    my ($c, @names) = @_;
    my $by = plates_by_name($c);
    @names = sort keys %$by unless @names;
    return 0 unless @names;
    return udp_send($c, [ map { ["plate.$_.number", $by->{$_} // ''] } @names ], $c->{global}{plate_udp_port} || 55557);
}

# Is this client allowed to use api.cgi? mode: ms = Miniservers (+ LoxBerry itself), lan = any private address, off.
sub api_client_ok {
    my ($c, $addr) = @_;
    my $mode = $c->{global}{plate_api} // 'ms';
    return 0 if $mode eq 'off' || !defined $addr;
    return 1 if $addr eq '127.0.0.1' || $addr eq '::1' || $addr eq (LoxBerry::System::get_localip() // '');
    if ($mode eq 'lan') {
        return 1 if $addr =~ /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/;
        return 0;
    }
    my %ms = LoxBerry::System::get_miniservers();
    for my $m (values %ms) {
        my $h = $m->{IPAddress} // next;
        $h =~ s/:\d+$//;
        return 1 if $h eq $addr;
        my $packed = gethostbyname($h);
        return 1 if $packed && join('.', unpack('C4', $packed)) eq $addr;
    }
    return 0;
}

# Fields of a cloud alarm that look like a recognised plate / owner.
sub alarm_plate_fields {
    my ($al) = @_;
    my %f;
    for my $k (keys %$al) {
        next unless $k =~ /licen[cs]e|plate|lpr|owner/i;
        next if ref $al->{$k} || !defined $al->{$k} || $al->{$k} eq '';
        $f{$k} = $al->{$k};
    }
    return \%f;
}

sub cloud_object_keys {
    my ($o) = @_;
    return () if !defined $o || $o !~ /^-?\d+$/ || $o < 1;
    return map { $_->[0] } grep { $o & $_->[1] } @CLOUD_OBJECTS;
}

sub cloud_object_text {
    my ($o) = @_;
    return 'not analysed' if !defined $o || $o eq '' || $o == -2;
    return 'unknown object' if $o == 0;
    my %lbl = map { ($_->[0] => $_->[2]) } @CLOUD_OBJECTS;
    return join(' + ', map { $lbl{$_} } cloud_object_keys($o)) || "object $o";
}

sub cloud_wanted {
    my ($c) = @_;
    my %w = map { ($_ => 1) } grep { length } split /[,\s]+/, ($c->{global}{cloud_objects} // '');
    return grep { $w{$_} } map { $_->[0] } @CLOUD_OBJECTS;
}

# Best guess of the local camera for a cloud camera name ("cam71913-Vchod").
sub cloud_guess {
    my ($c, $name) = @_;
    my $n = slug($name);
    return '' unless length $n;
    my @hit;
    for my $cam (@{ $c->{cameras} }) {
        my %k = map { (slug($_) => 1) } grep { defined && length } ($cam->{name}, $cam->{mqtt_id}, $cam->{id});
        for my $k (keys %k) {
            next if length($k) < 4;
            if (index($n, $k) >= 0 || index($k, $n) >= 0) { push @hit, $cam->{id}; last; }
        }
    }
    return @hit == 1 ? $hit[0] : '';
}

# UDP key of a cloud camera: mapped local camera id, '' = ignored.
sub cloud_target {
    my ($c, $cam_id, $name) = @_;
    my $m = $c->{global}{cloud_map}{$cam_id} // '';
    return '' if $m eq '-';
    return $m if length $m && find_cam($c, $m);
    my $g = cloud_guess($c, $name);
    return length $g ? $g : 'cloud' . int($cam_id // 0);
}

# --------------------------------------------------------------------------
# Local AI: object detection on LoxBerry itself.
# After an MQTT alarm the plugin fetches up to local_snapshots still images
# from the camera and runs the bundled static detector bin/detect/<arch>/i2l-detect
# (NanoDet-m on ncnn, COCO classes) on them. No cloud, no extra packages.
# Result to Loxone: <prefix>.<camera>.local_person=<confidence in %> (also
# local_vehicle / local_animal), reset to 0 after alarm_pulse_sec.
# --------------------------------------------------------------------------

our @LOCAL_OBJECTS = (['person', 'Person'], ['vehicle', 'Vehicle'], ['animal', 'Animal']);

sub local_wanted {
    my ($c) = @_;
    my %w = map { ($_ => 1) } grep { length } split /[,\s]+/, ($c->{global}{local_objects} // '');
    return grep { $w{$_} } map { $_->[0] } @LOCAL_OBJECTS;
}

# Folder name of the detector binary for this machine ('' = not supported).
sub local_arch {
    my $m = (POSIX::uname())[4] // '';
    return 'armv7'   if $m =~ /^armv[78]/;
    return 'aarch64' if $m =~ /^(aarch64|arm64)/;
    return 'x86_64'  if $m =~ /^(x86_64|amd64)/;
    return '';
}

sub local_bin {
    my $a = local_arch() or return '';
    my $b = "$lbpbindir/detect/$a/i2l-detect";
    return -f $b ? $b : '';
}

sub local_model_dir { return "$lbpbindir/detect/model"; }

# Private folder for the analysed snapshots (one file per camera).
sub local_dir {
    my $d = "$lbpdatadir/local";
    unless (-d $d) { mkdir $d; chmod 0700, $d; }
    return $d;
}

# Reference ("idle") images live in RAM: they are rewritten every few minutes
# and must not wear out the SD card.
sub local_ref_dir {
    my $d = -d '/dev/shm' && -w '/dev/shm' ? '/dev/shm/instar2lox' : local_dir();
    unless (-d $d) { mkdir $d; chmod 0700, $d; }
    return -d $d ? $d : local_dir();
}

# Takes a new reference image of the camera. The previous one is kept as
# <id>.ref.old.jpg, see local_ref_for(). Returns (ok, error).
sub local_ref_update {
    my ($c, $cam) = @_;
    my $d   = local_ref_dir();
    my $ref = "$d/$cam->{id}.ref.jpg";
    my $tmp = "$ref.$$";
    my ($ok, $e) = local_snapshot($c, $cam, $tmp);
    unless ($ok) { unlink $tmp; return (0, $e); }
    rename($ref, "$d/$cam->{id}.ref.old.jpg") if -f $ref;
    rename($tmp, $ref) or return (0, "Reference: $!");
    return (1, '');
}

# Reference image to compare an image taken at $t with. The newest one may have
# been taken while the person who caused the alarm was already in view, so it
# is used only if it is at least 20 s older than $t; otherwise the previous one.
# References older than 30 min are useless (light has changed). Returns
# (file, age in seconds) or an empty list.
sub local_ref_for {
    my ($cam, $t) = @_;
    my $d = local_ref_dir();
    for my $f ("$d/$cam->{id}.ref.jpg", "$d/$cam->{id}.ref.old.jpg") {
        my $m = (stat $f)[9] or next;
        my $age = $t - $m;
        return ($f, int($age)) if $age >= 20 && $age <= 1800;
    }
    return;
}

# Age in seconds of the newest reference image of the camera, undef if none.
sub local_ref_age {
    my ($cam) = @_;
    my $m = (stat(local_ref_dir() . "/$cam->{id}.ref.jpg"))[9] or return;
    return int(time() - $m);
}

# Runs the detector with the given arguments (no shell). Returns (result, error).
sub local_run {
    my ($timeout, @args) = @_;
    my $bin = local_bin() or return (undef, 'No detector binary for this CPU (' . ((POSIX::uname())[4] // '?') . ')');
    chmod 0755, $bin unless -x $bin;
    my ($out, $pid) = ('', 0);
    my $ok = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm($timeout || 60);
        $pid = open(my $ph, '-|', $bin, '--model', local_model_dir(), @args) or die "cannot start detector: $!\n";
        local $/; $out = <$ph> // '';
        close $ph;
        alarm(0);
        1;
    };
    alarm(0);
    unless ($ok) {
        my $e = $@ || 'failed'; chomp $e;
        kill('KILL', $pid) if $pid;
        return (undef, "Detector $e");
    }
    my $r = eval { decode_json($out) };
    return (undef, 'Detector gave no result (exit ' . ($? >> 8) . ', signal ' . ($? & 127) . ')') unless ref $r eq 'HASH';
    return (undef, $r->{error} // 'Detector failed') unless $r->{ok};
    return ($r, '');
}

sub local_selftest { return local_run(120, '--selftest'); }

# Saves the camera's current still image to $file. Returns (ok, error).
sub local_snapshot {
    my ($c, $cam, $file) = @_;
    require LWP::UserAgent;
    my ($u, $p) = cam_creds($c, $cam);
    my $url = cam_base($cam) . '/tmpfs/snap.jpg?usr=' . urlenc($u) . '&pwd=' . urlenc($p);
    my $ua = LWP::UserAgent->new(timeout => $c->{global}{http_timeout} || 5);
    $ua->agent('instar2lox');
    my $res = $ua->get($url, ':content_file' => $file);
    return (0, 'Snapshot: HTTP ' . $res->status_line) unless $res->is_success;
    return (0, 'Snapshot: empty image') unless -s $file && -s _ > 1000;
    return (1, '');
}

# Takes up to local_snapshots still images of one camera and analyses each;
# stops at the first image with a wanted object above the threshold. The image
# with the best score is kept as <local_dir>/<id>.jpg for the web UI.
# With the change check on, an object counts only if at least local_change_min
# percent of its box differs from the camera's reference image - this removes
# shrubs, stones and furniture that the network mistakes for a person again
# and again. Without a usable reference every object counts.
# Returns a hashref: ok, error, time, ms, snapshots, person/vehicle/animal
# (confidence 0-100), hit (arrayref of wanted groups found), objects, w, h,
# ref_age (seconds, -1 = no reference used), unchanged (objects ignored).
sub local_detect {
    my ($c, $cam) = @_;
    my $g    = $c->{global};
    my $n    = int($g->{local_snapshots} || 3); $n = 1 if $n < 1; $n = 5 if $n > 5;
    my $thr  = int($g->{local_threshold} || 50); $thr = 20 if $thr < 20; $thr = 95 if $thr > 95;
    my %want = map { ($_ => 1) } local_wanted($c);
    my $dir  = local_dir();
    my $keep = "$dir/$cam->{id}.jpg";
    my $tmp  = "$keep.$$";
    my $t0   = Time::HiRes::time();
    my %res  = (ok => 0, error => '', time => int($t0), snapshots => 0, det_ms => 0, threshold => $thr,
                person => 0, vehicle => 0, animal => 0, hit => [], objects => [], w => 0, h => 0,
                ref_age => -1, unchanged => 0);
    my $cmin = int($g->{local_change_min} || 25); $cmin = 5 if $cmin < 5; $cmin = 80 if $cmin > 80;
    my ($ref, $ref_age) = $g->{local_change} ? local_ref_for($cam, $t0) : ();
    my $best = -1;
    for my $i (1 .. $n) {
        my ($ok, $e) = local_snapshot($c, $cam, $tmp);
        unless ($ok) { $res{error} = $e; last; }
        # The detector reports from 30 % so that the web UI also shows near misses.
        my ($r, $de) = local_run(60, '--threshold', '0.30', '--tiles', ($g->{local_tiles} ? 'auto' : 'off'), ($ref ? ('--ref', $ref) : ()), $tmp);
        unless ($r) { $res{error} = $de; last; }
        my $img = $r->{images}[0] || {};
        unless ($img->{ok}) { $res{error} = 'Image: ' . ($img->{error} // 'unreadable'); last; }
        $res{ok} = 1; $res{error} = ''; $res{snapshots} = $i; $res{det_ms} += $img->{ms} // 0;
        my %s = (person => 0, vehicle => 0, animal => 0);
        my $unchanged = 0;
        for my $o (@{ $img->{objects} || [] }) {
            my $pc = int(($o->{score} // 0) * 100 + 0.5);
            if (defined $o->{change} && $o->{change} * 100 < $cmin) { $o->{static} = 1; $unchanged++; next; }
            $s{ $o->{group} } = $pc if defined $s{ $o->{group} } && $pc > $s{ $o->{group} };
        }
        my $score = 0;
        for my $k (keys %s) {
            $res{$k} = $s{$k} if $s{$k} > $res{$k};
            $score = $s{$k} if $want{$k} && $s{$k} > $score;
        }
        if ($score > $best) {
            $best = $score;
            rename($tmp, $keep);
            @res{qw(objects w h)} = ($img->{objects} || [], $img->{w} // 0, $img->{h} // 0);
            $res{unchanged} = $unchanged;
            $res{ref_age}   = $img->{compared} ? $ref_age : -1;
        }
        $res{hit} = [grep { $want{$_} && $res{$_} >= $thr } map { $_->[0] } @LOCAL_OBJECTS];
        last if @{ $res{hit} };
        select(undef, undef, undef, 0.7) if $i < $n;
    }
    unlink $tmp;
    $res{ms} = int((Time::HiRes::time() - $t0) * 1000);
    return \%res;
}

sub local_state { return load_json($LOCAL_FILE, {}); }

# Locked read-modify-write of local_state.json (alarm children and web UI).
sub local_state_update {
    my ($code) = @_;
    open(my $lk, '>>', "$LOCAL_FILE.lock") or return;
    flock($lk, LOCK_EX);
    my $ls = load_json($LOCAL_FILE, {});
    $ls->{cams} ||= {};
    $code->($ls);
    save_json_atomic($LOCAL_FILE, $ls);
    flock($lk, LOCK_UN);
    close $lk;
    return 1;
}

# Stores one detection result of a camera; $source is 'alarm' or 'test'.
sub local_store {
    my ($cam, $r, $source, $trigger) = @_;
    return local_state_update(sub {
        my $e = $_[0]{cams}{ $cam->{id} } ||= {};
        $e->{last}   = { %$r, source => $source, trigger => $trigger // 0 };
        $e->{runs}   = ($e->{runs} // 0) + 1 if $source eq 'alarm';
        $e->{hits}   = ($e->{hits} // 0) + 1 if $source eq 'alarm' && @{ $r->{hit} || [] };
        $e->{errors} = ($e->{errors} // 0) + 1 if $source eq 'alarm' && !$r->{ok};
    });
}

1;
