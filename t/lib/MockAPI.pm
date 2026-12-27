package MockAPI;
# Starts t/mock_server.py (unless BTM_MOCK_URL is set) and drives it.
use strict;
use warnings;
use HTTP::Tiny;
use JSON::PP;
use File::Basename qw(dirname);

my $J = JSON::PP->new->utf8->canonical;
my $H = HTTP::Tiny->new;
my ($pid, $url, $fh);  # $fh must outlive url(): closing a pipe waits for the child to exit

my $NULL = $^O eq 'MSWin32' ? 'NUL' : '/dev/null';
my $py;

# The tests need a Python 3 to run the shared mock server. CPAN testers without
# one skip them rather than fail.
sub available {
    return 1 if $ENV{BTM_MOCK_URL};
    for my $cand (qw(python3 python)) {
        if (system("$cand -c \"import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)\" >$NULL 2>&1") == 0) { $py = $cand; return 1 }
    }
    return 0;
}

sub url {
    return $url if $url;
    if ($ENV{BTM_MOCK_URL}) { return $url = $ENV{BTM_MOCK_URL} }
    available() or die "python3 not found";
    my $script = dirname(__FILE__) . '/../mock_server.py';
    $pid = open($fh, '-|', $py, $script, '0') or die "cannot start mock: $!";
    my $line = <$fh>;
    die "mock did not start" unless $line && $line =~ /READY (\d+)/;
    $url = "http://127.0.0.1:$1";
    return $url;
}

END { kill 'TERM', $pid if $pid }

sub base { url() . '/v1' }

# routes: list of [method, suffix, @responses]
sub reset {
    my @routes = map {
        my ($m, $suffix, @resp) = @$_;
        { method => $m, path_suffix => $suffix, responses => \@resp }
    } @_;
    my $r = $H->post(url() . '/__mock/reset', { content => $J->encode({ routes => \@routes }) });
    die "reset failed" unless $r->{success};
}

sub requests { $J->decode($H->get(url() . '/__mock/requests')->{content}) }
sub waited   { scalar grep { $_->{path} =~ m{/wait\z} } @{ requests() } }

sub json { my ($status, $data, %h) = @_; { status => $status, json => $data, (%h ? (headers => \%h) : ()) } }
sub text { my ($status, $t, %h) = @_; { status => $status, text => $t, (%h ? (headers => \%h) : ()) } }

1;
