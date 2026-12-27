#!/usr/bin/env perl
# Checks this SDK against the real API. Needs BTM_API_KEY. Exits 1 on any failure.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use WebService::BestTempmail;

my $key = $ENV{BTM_API_KEY} or die "BTM_API_KEY is not set; refusing to run a live check that would test nothing.\n";
my $c = WebService::BestTempmail->new(api_key => $key);
my $fail = 0;
sub check { my ($name, $code) = @_; my $d = eval { $code->() }; if ($@) { $fail++; print "FAIL  $name: $@\n" } else { print "PASS  $name", ($d ? "  ($d)" : ''), "\n" } }

check 'usage', sub { 'plan ' . $c->get_usage->{plan} };
check 'key not printable', sub { die "leaked\n" if "$c" =~ /\Q$key\E/; '' };
my $inbox = $c->create_inbox;
my $a = $inbox->{address};
check 'create inbox', sub { $a };
check 'domains', sub { die "empty\n" unless @{ $c->get_domains }; '' };
check 'every filter accepted', sub { $c->list_messages($a, from => 'a', to => '+x', has_code => 1, order => 'oldest', attachment_type => 'pdf', limit => 5); '' };
check 'filtered wait times out', sub {
    eval { $c->wait_for_message($a, timeout => 3, subject => 'never') };
    die "no timeout\n" unless ref $@ && $@->isa('WebService::BestTempmail::Error::NoMessage'); '' };
check 'unfiltered wait honours 60s', sub {
    my $t = time; eval { $c->wait_for_message($a, timeout => 60) };
    die "gave up early\n" if time - $t < 59; 'waited ' . (time - $t) . 's' };
check 'delete', sub { $c->delete_inbox($a); '' };
check 'delete again', sub { $c->delete_inbox($a); '' };
print $fail ? "\n$fail FAILED\n" : "\nALL PASSED\n";
exit($fail ? 1 : 0);
