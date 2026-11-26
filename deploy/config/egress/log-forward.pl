#!/usr/bin/perl
# Squid's log daemon (logfile_daemon): each access line goes, as one datagram, to the egress-log
# collector's socket named by access_log. A collector that is down loses those lines; Squid
# itself never waits on it.
use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_DGRAM);

my $path = shift @ARGV;
my $sock;

while (my $line = <STDIN>) {
  # Squid's protocol: "L<line>" is a record; rotate, flush and the rest have nothing to do here.
  next unless $line =~ s/^L//;
  $sock //= IO::Socket::UNIX->new(Type => SOCK_DGRAM, Peer => $path);
  next unless $sock;
  $sock->send($line) or undef $sock;
}
