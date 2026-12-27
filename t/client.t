use strict;
use warnings;
use Test::More;
use Time::HiRes qw(time);
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use MockAPI;
use WebService::BestTempmail;

plan skip_all => 'needs Python 3 for the mock API server' unless MockAPI::available();

my $ADDR = 'nepu+signup@linsal.site';
my $KEY  = 'test-key-0000';
my %SUMMARY = (id => 'm1', from => 'Shop <no@shop.com>', subject => 'Your code',
               date => '2026-12-27T10:00:00.000Z', has_attachments => JSON::PP::false, to => $ADDR);
sub listing { MockAPI::json(200, { messages => [@_], has_more => JSON::PP::false, scanned => scalar @_, scan_limit_reached => JSON::PP::false }) }
my $c = WebService::BestTempmail->new(api_key => $KEY, base_url => MockAPI::base());
sub err(&) { my $code = shift; eval { $code->(); 1 } ? undef : $@ }

subtest 'create_inbox sends no body when nothing is set, only set fields otherwise' => sub {
    MockAPI::reset(['POST', '/inboxes', MockAPI::json(201, { address => 'a@b.site' })]);
    is $c->create_inbox->{address}, 'a@b.site';
    $c->create_inbox(domain => 'linsal.site', lifetime_minutes => 60);
    my $r = MockAPI::requests();
    is $r->[0]{body}, '';
    is_deeply JSON::PP::decode_json($r->[1]{body}), { domain => 'linsal.site', lifetime_minutes => 60 };
};

subtest 'create_inbox dies when no address comes back' => sub {
    MockAPI::reset(['POST', '/inboxes', MockAPI::json(201, {})]);
    ok err { $c->create_inbox };
};

subtest 'plus-addressed address survives the path' => sub {
    MockAPI::reset(['GET', '', MockAPI::json(200, { address => $ADDR })]);
    $c->get_inbox($ADDR);
    is MockAPI::requests()->[0]{raw_path}, '/v1/inboxes/nepu%2Bsignup%40linsal.site';
};

subtest 'delete: 404 is success, 500 is not' => sub {
    MockAPI::reset(['DELETE', '', MockAPI::json(404, { error => 'gone' })]);
    ok $c->delete_inbox($ADDR);
    MockAPI::reset(['DELETE', '', MockAPI::json(500, { error => 'boom' })]);
    ok err { $c->delete_inbox($ADDR) };
};

subtest 'with_inbox deletes even when the block dies' => sub {
    MockAPI::reset(['POST', '/inboxes', MockAPI::json(201, { address => $ADDR })], ['DELETE', '', MockAPI::json(200, { success => JSON::PP::true })]);
    ok err { $c->with_inbox(sub { die "test failed\n" }) };
    is MockAPI::requests()->[-1]{method}, 'DELETE';
};

subtest 'list sends every filter and nothing else' => sub {
    MockAPI::reset(['GET', '/messages', listing()]);
    $c->list_messages($ADDR, limit => 20, offset => 40, order => 'oldest', from => 'github', subject => 'verify',
        q => 'confirm', to => '+signup', body => 'click', exclude_from => 'news', exclude_subject => 'welcome',
        attachment_name => 'invoice', attachment_type => 'pdf', has_attachments => 0, has_code => 1, has_link => 0,
        since => '2026-12-27T10:00:00Z', until => '2026-12-28T00:00:00Z');
    is_deeply MockAPI::requests()->[0]{query}, {
        limit => 20, offset => 40, order => 'oldest', from => 'github', subject => 'verify', q => 'confirm',
        to => '+signup', body => 'click', exclude_from => 'news', exclude_subject => 'welcome',
        attachment_name => 'invoice', attachment_type => 'pdf', has_attachments => 'false', has_code => 'true',
        has_link => 'false', since => '2026-12-27T10:00:00Z', until => '2026-12-28T00:00:00Z' };
    like err { $c->list_messages($ADDR, frmo => 'typo') }, qr/frmo/;
    like err { $c->list_messages($ADDR, limit => 0) }, qr/limit/;
};

subtest 'get_message reads the nested message and the live attachment shape' => sub {
    MockAPI::reset(['GET', '/m1', MockAPI::json(200, { success => JSON::PP::true, message => { %SUMMARY, text => 'hi',
        attachments => [{ index => 0, filename => 'a.pdf', mime => 'application/pdf', size => 1234, downloadable => JSON::PP::false, requires_plan => 'pro' }] } })]);
    my $m = $c->get_message($ADDR, 'm1');
    is $m->{text}, 'hi';
    is $m->{attachments}[0]{mime}, 'application/pdf';
    ok !$m->{attachments}[0]{downloadable};
};

my @refuse = (['GET', '/wait', MockAPI::text(500, 'this mock refuses the long poll')],
              ['GET', '/otp', MockAPI::json(200, { message_id => 'm1', code => '482913', confidence => 'high', candidates => [] })]);

subtest 'guard: the mock really refuses the long poll' => sub {
    MockAPI::reset(@refuse, ['GET', '/messages', listing()]);
    my $e = err { $c->wait_for_message($ADDR, timeout => 1) };
    isa_ok $e, 'WebService::BestTempmail::Error::API';
};

subtest 'wait_for_message finds mail that had already arrived' => sub {
    MockAPI::reset(@refuse, ['GET', '/messages', listing(\%SUMMARY)]);
    is $c->wait_for_message($ADDR, timeout => 5)->{id}, 'm1';
    is MockAPI::waited(), 0;
};

subtest 'wait_for_code finds mail that had already arrived' => sub {
    MockAPI::reset(@refuse, ['GET', '/messages', listing(\%SUMMARY)]);
    is $c->wait_for_code($ADDR, timeout => 5), '482913';
    is MockAPI::waited(), 0;
};

subtest 'unfiltered wait long-polls when the inbox is empty' => sub {
    MockAPI::reset(['GET', '/wait', MockAPI::json(200, { message => \%SUMMARY })], ['GET', '/messages', listing()]);
    is $c->wait_for_message($ADDR, timeout => 5)->{id}, 'm1';
    my ($w) = grep { $_->{path} =~ m{/wait\z} } @{ MockAPI::requests() };
    is $w->{query}{timeout}, '5';
};

subtest 'filtered wait never long-polls' => sub {
    MockAPI::reset(['GET', '/wait', MockAPI::text(500, 'no')], ['GET', '/messages', listing(), listing(\%SUMMARY)]);
    is $c->wait_for_message($ADDR, timeout => 10, subject => 'code', has_code => 1)->{id}, 'm1';
    my $last = MockAPI::requests()->[-1];
    is $last->{query}{subject}, 'code';
    is $last->{query}{has_code}, 'true';
    is $last->{query}{limit}, '1';
    is MockAPI::waited(), 0;
};

subtest 'timeout is honoured across several long polls' => sub {
    MockAPI::reset(['GET', '/wait', MockAPI::json(200, { message => undef, timed_out => JSON::PP::true })], ['GET', '/messages', listing()]);
    my $t = time;
    isa_ok err { $c->wait_for_message($ADDR, timeout => 2.5) }, 'WebService::BestTempmail::Error::NoMessage';
    cmp_ok time - $t, '>=', 2.4;
    cmp_ok MockAPI::waited(), '>', 1;
};

subtest 'a short 429 during a wait pauses and keeps waiting; a long one dies' => sub {
    MockAPI::reset(['GET', '/wait', MockAPI::json(429, { error => 'Too many concurrent wait requests.' }, 'Retry-After' => '1'),
                                    MockAPI::json(200, { message => \%SUMMARY })],
                   ['GET', '/messages', listing()]);
    my $t = time;
    is $c->wait_for_message($ADDR, timeout => 10)->{id}, 'm1';
    cmp_ok time - $t, '>=', 0.9;
    is MockAPI::waited(), 2;
    MockAPI::reset(['GET', '/wait', MockAPI::json(429, { error => 'Daily limit reached.' }, 'Retry-After' => '3600')],
                   ['GET', '/messages', listing()]);
    $t = time;
    my $e = err { $c->wait_for_message($ADDR, timeout => 10) };
    ok $e->is_rate_limited;
    cmp_ok time - $t, '<', 2;
};

subtest 'wait_for_code dies when no code could be extracted' => sub {
    MockAPI::reset(['GET', '/otp', MockAPI::json(200, { message_id => 'm1', code => undef, confidence => 'none' })], ['GET', '/messages', listing(\%SUMMARY)]);
    my $e = err { $c->wait_for_code($ADDR, timeout => 2) };
    isa_ok $e, 'WebService::BestTempmail::Error::Extraction';
    is $e->message_id, 'm1';
};

subtest 'API error carries status, message, request id and retry-after' => sub {
    MockAPI::reset(['GET', '/usage', MockAPI::json(429, { error => 'Slow down.', request_id => 'req_1' }, 'Retry-After' => '30')]);
    my $e = err { $c->get_usage };
    ok $e->is_rate_limited;
    is $e->retry_after, 30;
    is $e->request_id, 'req_1';
    like "$e", qr/429: Slow down\./;
    MockAPI::reset(['GET', '/health', MockAPI::text(502, '<html>Bad Gateway</html>', 'X-Request-ID' => 'edge-9')]);
    $e = err { $c->get_health };
    like "$e", qr/Bad Gateway/;
    is $e->request_id, 'edge-9';
};

subtest 'key header sent, keyless sends none, key never printable' => sub {
    MockAPI::reset(['GET', '/usage', MockAPI::json(200, { plan => 'free' })]);
    $c->get_usage;
    WebService::BestTempmail->new(base_url => MockAPI::base())->get_usage;
    my $r = MockAPI::requests();
    is $r->[0]{headers}{'x-api-key'}, $KEY;
    ok !exists $r->[1]{headers}{'x-api-key'};
    like $r->[0]{headers}{'user-agent'}, qr/^best-tempmail-perl\//;
    unlike "$c", qr/$KEY/;
};

subtest 'webhook signatures' => sub {
    my $body = '{"event":"message.received","timestamp":1766829600,"address":"a@b.site","message":{"id":"m1","subject":"Hi"}}';
    my $sig = 'v1,EQb7/NtzC0YwoxYyuSJqowVb4/YJYDvErWCVykNThJM=';
    my %ok = (secret => 'whsec_test', timestamp => '1766829600', signature => $sig, body => $body);
    is(WebService::BestTempmail->verify_webhook(%ok, tolerance => 0)->{message}{subject}, 'Hi');
    ok err { WebService::BestTempmail->verify_webhook(%ok, body => $body =~ s/Hi/Ho/r, tolerance => 0) };
    ok err { WebService::BestTempmail->verify_webhook(%ok) }, 'old timestamp is a replay';
    ok err { WebService::BestTempmail->verify_webhook(%ok, secret => 'other', tolerance => 0) };
};

done_testing;
