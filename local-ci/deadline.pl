#!/usr/bin/env perl
use strict;
use warnings;
use Errno qw(EINTR);
use POSIX qw(setpgid);

my $seconds = shift;
die "invalid local-ci deadline\n" unless defined $seconds && $seconds =~ /^[1-9][0-9]{0,5}$/;
my $pid = fork();
die "could not start local-ci: $!\n" unless defined $pid;
if ($pid == 0) {
    setpgid(0, 0) == 0 or die "could not isolate local-ci's process group: $!\n";
    exec @ARGV or die "could not run local-ci: $!\n";
}

my $stop;
my $terminate = sub {
    my ($signal, $status) = @_;
    return if defined $stop;
    $stop = $status;
    kill($signal, -$pid) || kill($signal, $pid);
    alarm 15;
};
$SIG{ALRM} = sub {
    if (defined $stop) {
        kill('KILL', -$pid) || kill('KILL', $pid);
    } else {
        warn "local-ci: run exceeded its $seconds-second deadline\n";
        $terminate->('TERM', 3);
    }
};
$SIG{TERM} = sub { $terminate->('TERM', 143); };
$SIG{INT} = sub { $terminate->('INT', 130); };
alarm $seconds;
while (waitpid($pid, 0) < 0) {
    next if $! == EINTR;
    die "could not wait for local-ci: $!\n";
}
alarm 0;
my $status = $?;
exit($stop // (($status & 127) ? (128 + ($status & 127)) : ($status >> 8)));
