#!/usr/bin/perl
# Squid basic auth helper: a session proves its job with the user job<id> and the token the node's
# Prolog wrote for that job (images/slurm/session-prolog.sh), which its Epilog removes. The
# records then carry the job; the node's firewall already keeps other jobs from connecting.
use strict;
use warnings;

$| = 1;
my $dir = '/run/session-tokens';

sub unescape { my $s = shift; $s =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; return $s; }

sub same {
  my ($x, $y) = @_;
  return 0 unless length $x == length $y;
  my $diff = 0;
  $diff |= ord(substr $x, $_, 1) ^ ord(substr $y, $_, 1) for 0 .. length($x) - 1;
  return $diff == 0;
}

while (my $line = <STDIN>) {
  chomp $line;
  my ($user, $pass) = map { unescape($_) } split / /, $line, 2;
  my $ok = 0;
  if (defined $pass && $user =~ /^job(\d{1,12})$/ && open my $fh, '<', "$dir/$1") {
    my $token = <$fh> // '';
    close $fh;
    chomp $token;
    $ok = length $token >= 32 && same($token, $pass);
  }
  print $ok ? "OK\n" : "ERR\n";
}
