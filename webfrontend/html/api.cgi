#!/usr/bin/perl
# Instar2Lox - HTTP API for the Miniserver (virtual output), no LoxBerry login.
# Access is limited to the Miniserver(s) and LoxBerry itself (setting on the Cloud AI tab).
#
#   api.cgi?plate=<name>&value=<PLATE>      set / replace the watched plate of <name>
#   api.cgi?plate=<name>&action=remove      remove <name>
#   api.cgi?action=list                     list all watched plates
#
# After every call the current plate(s) are sent to the Miniserver by UDP
# (plate UDP port, default 55557) as  <prefix>.plate.<name>.number=<PLATE>.
# Answer: plain text "OK ..." (HTTP 200) or "ERROR ..." (HTTP 400 / 403).

use strict;
use warnings;
use CGI;
use LoxBerry::System;
use LoxBerry::Log;

require "$lbpbindir/Instar2Lox.pm";

my $log = LoxBerry::Log->new(
    name => 'api', filename => "$lbplogdir/api.log", append => 1, addtime => 1, stderr => 0,
    loglevel => 6,    # always log rejected and accepted calls, independent of the plugin log level
);

my $q    = CGI->new;
my $c    = Instar2Lox::load_cfg();
my $addr = $ENV{REMOTE_ADDR} // '';

sub answer {
    my ($status, $text) = @_;
    print $q->header(-type => 'text/plain', -charset => 'utf-8', -status => $status);
    print "$text\n";
    exit 0;
}

sub clean { my $v = $q->param($_[0]); $v = '' unless defined $v; $v =~ s/[\r\n]//g; return substr($v, 0, 64); }

my $action = lc clean('action');
my $name_in  = clean('plate');
my $value_in = clean('value');

unless (Instar2Lox::api_client_ok($c, $addr)) {
    LOGWARN("Rejected request from $addr (not allowed): " . ($ENV{QUERY_STRING} // ''));
    answer('403 Forbidden', "ERROR client $addr not allowed (see Cloud AI tab, HTTP API access)");
}

if ($action eq 'list') {
    my $by = Instar2Lox::plates_by_name($c);
    Instar2Lox::plate_numbers_udp($c);
    LOGINF("List requested by $addr");
    answer('200 OK', 'OK ' . (join(' ', map { "$_=$by->{$_}" } sort keys %$by) || 'no plates'));
}

my $name = Instar2Lox::plate_name_ok($name_in);
unless (defined $name) {
    LOGERR("Invalid name '$name_in' from $addr (allowed: a-z, 0-9, _; max 32)");
    answer('400 Bad Request', "ERROR invalid name '$name_in' (allowed: a-z 0-9 _, max 32 characters)");
}

if ($action eq 'remove' || $action eq 'delete') {
    my ($ok, $msg) = Instar2Lox::plate_remove($c, $name);
    unless ($ok) { LOGERR("Remove failed from $addr: $msg"); answer('400 Bad Request', "ERROR $msg"); }
    Instar2Lox::plate_numbers_udp($c, $name);
    LOGOK("Plate '$name' removed by $addr");
    answer('200 OK', "OK $msg");
}

if ($action ne '' && $action ne 'set') {
    LOGERR("Unknown action '$action' from $addr");
    answer('400 Bad Request', "ERROR unknown action '$action' (set, remove, list)");
}

my $plate = Instar2Lox::plate_value_ok($value_in);
unless (defined $plate) {
    LOGERR("Invalid plate '$value_in' for '$name' from $addr (2-10 characters A-Z / 0-9)");
    answer('400 Bad Request', "ERROR invalid plate '$value_in' (2-10 characters A-Z, 0-9; spaces and dashes are removed)");
}
my ($ok, $msg) = Instar2Lox::plate_set($c, $name, $plate);
unless ($ok) { LOGERR("Set failed from $addr: $msg"); answer('400 Bad Request', "ERROR $msg"); }
Instar2Lox::plate_numbers_udp($c, $name);
LOGOK("Plate set by $addr: $msg");
answer('200 OK', "OK $msg");
