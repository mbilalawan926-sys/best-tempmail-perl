package WebService::BestTempmail;

use strict;
use warnings;
use Carp qw(croak);
use HTTP::Tiny;
use JSON::PP ();
use Time::HiRes ();
use POSIX ();
use Digest::SHA qw(hmac_sha256_base64);

our $VERSION = '1.0.0';

my $JSON = JSON::PP->new->utf8->canonical;

my @FILTERS = qw(from subject q to body exclude_from exclude_subject attachment_name
                 attachment_type has_attachments has_code has_link since until);
my @PAGING  = qw(limit offset order);
my %BOOL    = map { $_ => 1 } qw(has_attachments has_code has_link);

use constant MAX_SERVER_WAIT => 50;
use constant POLL_INTERVAL   => 2;
use constant DEFAULT_BACKOFF => 5;    # seconds, when a 429 gives no Retry-After
use constant MAX_BACKOFF     => 30;   # a longer Retry-After is a real limit: die

# --------------------------------------------------------------- errors

package WebService::BestTempmail::Error;
use overload '""' => sub { $_[0]{message} }, fallback => 1;
sub new { my ($c, %a) = @_; bless {%a}, $c }
sub message { $_[0]{message} }
sub throw { my $c = shift; die $c->new(@_) }

package WebService::BestTempmail::Error::API;
our @ISA = ('WebService::BestTempmail::Error');
sub status      { $_[0]{status} }
sub request_id  { $_[0]{request_id} }
sub upgrade     { $_[0]{upgrade} }
sub retry_after { $_[0]{retry_after} }
sub server_message { $_[0]{server_message} }
sub is_not_found        { ($_[0]{status} // 0) == 404 }
sub is_rate_limited     { ($_[0]{status} // 0) == 429 }
sub is_payment_required { ($_[0]{status} // 0) == 402 }
sub is_unauthorized     { ($_[0]{status} // 0) == 401 }

package WebService::BestTempmail::Error::NoMessage;
our @ISA = ('WebService::BestTempmail::Error');

package WebService::BestTempmail::Error::Extraction;
our @ISA = ('WebService::BestTempmail::Error');
sub message_id { $_[0]{message_id} }
sub confidence { $_[0]{confidence} }

package WebService::BestTempmail::Error::InvalidSignature;
our @ISA = ('WebService::BestTempmail::Error');

package WebService::BestTempmail;

# --------------------------------------------------------------- client

sub new {
    my ($class, %args) = @_;
    my $key = $args{api_key};
    $key = undef if defined $key && $key eq '';
    my $base = $args{base_url} // 'https://api.best-tempmail.com/v1';
    $base =~ s{/+\z}{};
    my $self = bless {
        _key  => $key,
        base  => $base,
        http  => HTTP::Tiny->new(
            agent   => "best-tempmail-perl/$VERSION",
            # Above 55s, the longest one long poll holds the connection.
            timeout => $args{timeout} // 90,
        ),
    }, $class;
    return $self;
}

# Test::More and Data::Dumper print objects when a test fails, and CI logs are
# not private, so the key is kept out of anything printable.
use overload '""' => sub {
    my $s = shift;
    "WebService::BestTempmail($s->{base}, key=" . (defined $s->{_key} ? 'set' : 'none') . ')';
}, fallback => 1;

sub _esc {
    my $v = shift;
    utf8::encode($v) if utf8::is_utf8($v);
    $v =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord $1)/ge;
    return $v;
}

sub _request {
    my ($self, $method, $path, $query, $body, $raw) = @_;
    my $url = $self->{base} . $path;
    if ($query && @$query) {
        $url .= '?' . join('&', map { _esc($_->[0]) . '=' . _esc($_->[1]) } @$query);
    }
    my %h = (Accept => 'application/json');
    $h{'x-api-key'} = $self->{_key} if defined $self->{_key};
    my %opt = (headers => \%h);
    if (defined $body) {
        $h{'Content-Type'} = 'application/json';
        $opt{content} = $JSON->encode($body);
    }
    my $res = $self->{http}->request($method, $url, \%opt);
    if ($res->{status} == 599) {
        WebService::BestTempmail::Error->throw(message => "best-tempmail: $method $path: $res->{content}");
    }
    $self->_api_error($res) unless $res->{success};
    return $res if $raw;
    my $text = $res->{content} // '';
    return {} if $text =~ /\A\s*\z/;
    my $data = eval { $JSON->decode($text) };
    WebService::BestTempmail::Error->throw(message => "best-tempmail: $method $path returned something that is not JSON")
        unless ref $data;
    return $data;
}

sub _api_error {
    my ($self, $res) = @_;
    my $raw = substr($res->{content} // '', 0, 65536);
    my $p = eval { $JSON->decode($raw) };
    $p = undef unless ref $p eq 'HASH';
    my $msg = $p ? ($p->{error} || $p->{message}) : undef;
    if (!defined $msg || $msg eq '') {
        ($msg = $raw) =~ s/\A\s+|\s+\z//g;
        $msg = substr($msg, 0, 200) . '...' if length $msg > 200;
    }
    my $rid = ($p && $p->{request_id}) || $res->{headers}{'x-request-id'};
    my $ra = $res->{headers}{'retry-after'};
    $ra = (defined $ra && $ra =~ /\A\d+\z/) ? $ra + 0 : undef;
    my $text = "best-tempmail: $res->{status}";
    $text .= ": $msg" if length $msg;
    $text .= " (retry after ${ra}s)" if defined $ra;
    $text .= " (see $p->{upgrade})" if $p && $p->{upgrade};
    $text .= " [request $rid]" if $rid;
    WebService::BestTempmail::Error::API->throw(
        message => $text, status => $res->{status}, server_message => $msg,
        request_id => $rid, upgrade => ($p ? $p->{upgrade} : undef), retry_after => $ra,
    );
}

# --------------------------------------------------------------- inboxes

sub create_inbox {
    my ($self, %o) = @_;
    my %body;
    for my $k (qw(username domain)) { $body{$k} = $o{$k} if defined $o{$k} && $o{$k} ne '' }
    $body{lifetime_minutes} = $o{lifetime_minutes} + 0 if defined $o{lifetime_minutes};
    my $inbox = $self->_request('POST', '/inboxes', undef, %body ? \%body : undef);
    WebService::BestTempmail::Error->throw(message => 'best-tempmail: inbox created but the response carried no address')
        unless $inbox->{address};
    return $inbox;
}

sub create_inboxes {
    my ($self, $count, %o) = @_;
    croak "count must be between 1 and 50" unless defined $count && $count =~ /\A\d+\z/ && $count >= 1 && $count <= 50;
    my %body = (count => $count + 0);
    $body{domain} = $o{domain} if $o{domain};
    $body{lifetime_minutes} = $o{lifetime_minutes} + 0 if defined $o{lifetime_minutes};
    return $self->_request('POST', '/inboxes/bulk', undef, \%body);
}

sub get_inbox { my ($s, $a) = @_; $s->_request('GET', '/inboxes/' . _esc($a)) }

# Deleting an inbox that already expired is not an error, so this is safe in
# cleanup code.
sub delete_inbox {
    my ($self, $address) = @_;
    eval { $self->_request('DELETE', '/inboxes/' . _esc($address)); 1 } and return 1;
    my $e = $@;
    return 1 if ref $e && $e->isa('WebService::BestTempmail::Error::API') && $e->is_not_found;
    die $e;
}

# Creates an inbox, calls $code with it, and always deletes it afterwards. A
# failure to tidy up never hides the result.
sub with_inbox {
    my ($self, $code, %o) = @_;
    my $inbox = $self->create_inbox(%o);
    my @r = eval { wantarray ? $code->($inbox) : scalar $code->($inbox) };
    my $err = $@;
    eval { $self->delete_inbox($inbox->{address}) };
    die $err if $err;
    return wantarray ? @r : $r[0];
}

sub get_domains { my $s = shift; $s->_request('GET', '/domains')->{domains} || [] }

# --------------------------------------------------------------- messages

sub _query {
    my ($opts, @allowed) = @_;
    my %ok = map { $_ => 1 } @allowed;
    my @bad = grep { !$ok{$_} } sort keys %$opts;
    croak "unknown option(s): @bad" if @bad;
    my @q;
    for my $k (@allowed) {
        next unless exists $opts->{$k};
        my $v = $opts->{$k};
        next if !defined $v || $v eq '';
        if ($k eq 'limit') { croak "limit must be 1..200" unless $v =~ /\A\d+\z/ && $v >= 1 && $v <= 200 }
        if ($k eq 'offset') { croak "offset must be 0..5000" unless $v =~ /\A\d+\z/ && $v <= 5000 }
        if ($k eq 'order') { croak "order must be newest or oldest" unless $v eq 'newest' || $v eq 'oldest' }
        if ($BOOL{$k}) { $v = (ref $v ? $$v : $v) ? 'true' : 'false' }
        croak "$k is longer than 200 characters" if length $v > 200;
        push @q, [$k, "$v"];
    }
    return \@q;
}

sub list_messages {
    my ($self, $address, %o) = @_;
    return $self->_request('GET', '/inboxes/' . _esc($address) . '/messages', _query(\%o, @PAGING, @FILTERS));
}

sub get_message {
    my ($s, $a, $id) = @_;
    $s->_request('GET', '/inboxes/' . _esc($a) . '/messages/' . _esc($id))->{message};
}
sub get_otp   { my ($s, $a, $id) = @_; $s->_request('GET', '/inboxes/' . _esc($a) . '/messages/' . _esc($id) . '/otp') }
sub get_links { my ($s, $a, $id) = @_; $s->_request('GET', '/inboxes/' . _esc($a) . '/messages/' . _esc($id) . '/links') }

sub download_attachment {
    my ($s, $a, $id, $index) = @_;
    croak "attachment index must not be negative" if $index < 0;
    my $res = $s->_request('GET', '/inboxes/' . _esc($a) . '/messages/' . _esc($id) . "/attachments/$index", undef, undef, 1);
    my ($name) = ($res->{headers}{'content-disposition'} // '') =~ /filename="?([^";]+)"?/i;
    return { filename => $name, content_type => $res->{headers}{'content-type'}, data => $res->{content} };
}

# --------------------------------------------------------------- waits

# Looks at what is ALREADY in the inbox before waiting: the long poll signals
# mail arriving and cannot see a message that landed before the call. With a
# filter it polls the listing, because the long poll cannot filter. The
# timeout (seconds) is the caller's, across as many requests as it takes.
sub wait_for_message {
    my ($self, $address, %o) = @_;
    my $timeout = delete $o{timeout} // 60;
    my $q = _query(\%o, @FILTERS);
    my $filtered = @$q > 0;
    push @$q, ['limit', '1'];
    my $path = '/inboxes/' . _esc($address);
    my $start = Time::HiRes::time();
    my $deadline = $start + $timeout;

    # A short 429 inside a wait (for example too many waits open on one key)
    # means "try again in a moment", not "give up". Longer limits still die.
    my $call = sub {
        my @args = @_;
        my $r = eval { $self->_request(@args) };
        return $r unless $@;
        my $e = $@;
        die $e unless ref $e && $e->isa('WebService::BestTempmail::Error::API') && $e->status == 429
            && ($e->retry_after // DEFAULT_BACKOFF) <= MAX_BACKOFF;
        my $pause = $e->retry_after // DEFAULT_BACKOFF;
        my $left = $deadline - Time::HiRes::time();
        Time::HiRes::sleep($left < $pause ? $left : $pause) if $left > 0;
        return undef;
    };

    my $first = $call->('GET', "$path/messages", $q);
    return $first->{messages}[0] if $first && @{ $first->{messages} || [] };

    while ((my $left = $deadline - Time::HiRes::time()) > 0) {
        if ($filtered) {
            Time::HiRes::sleep($left < POLL_INTERVAL ? $left : POLL_INTERVAL);
            my $m = $call->('GET', "$path/messages", $q) or next;
            return $m->{messages}[0] if @{ $m->{messages} || [] };
        } else {
            my $secs = POSIX::ceil($left);
            $secs = MAX_SERVER_WAIT if $secs > MAX_SERVER_WAIT;
            $secs = 1 if $secs < 1;
            my $w = $call->('GET', "$path/wait", [['timeout', $secs]]) or next;
            return $w->{message} if !$w->{timed_out} && $w->{message};
        }
    }
    WebService::BestTempmail::Error::NoMessage->throw(message => sprintf(
        'best-tempmail: no matching message arrived at %s within %.1fs', $address, Time::HiRes::time() - $start));
}

sub wait_for_otp {
    my ($self, $address, %o) = @_;
    my $m = $self->wait_for_message($address, %o);
    return $self->get_otp($address, $m->{id});
}

# Returns the code as a string, or dies with an Extraction error when the mail
# held none, rather than handing an empty string to the form under test.
sub wait_for_code {
    my ($self, $address, %o) = @_;
    my $r = $self->wait_for_otp($address, %o);
    return $r->{code} if defined $r->{code} && $r->{code} ne '';
    WebService::BestTempmail::Error::Extraction->throw(
        message => "best-tempmail: message $r->{message_id} arrived but no verification code could be extracted from it",
        message_id => $r->{message_id}, confidence => $r->{confidence});
}

sub wait_for_action_url {
    my ($self, $address, %o) = @_;
    my $m = $self->wait_for_message($address, %o);
    my $l = $self->get_links($address, $m->{id});
    return $l->{action_url} if defined $l->{action_url} && $l->{action_url} ne '';
    WebService::BestTempmail::Error::Extraction->throw(
        message => "best-tempmail: message $l->{message_id} arrived but no clear call-to-action link was found in it",
        message_id => $l->{message_id}, confidence => $l->{confidence});
}

# --------------------------------------------------------------- account

sub get_usage  { $_[0]->_request('GET', '/usage') }
sub get_health { $_[0]->_request('GET', '/health') }

sub register_webhook { my ($s, $url) = @_; $s->_request('POST', '/webhooks', undef, { url => $url }) }
sub delete_webhook {
    my $s = shift;
    eval { $s->_request('DELETE', '/webhooks'); 1 } and return 1;
    my $e = $@;
    return 1 if ref $e && $e->isa('WebService::BestTempmail::Error::API') && $e->is_not_found;
    die $e;
}

# Verifies a webhook delivery. $body MUST be the raw bytes as received.
# tolerance 0 skips the replay check (tests only).
sub verify_webhook {
    my ($class, %a) = @_;
    my ($secret, $ts, $sig, $body) = @a{qw(secret timestamp signature body)};
    my $tol = $a{tolerance} // 300;
    croak 'a signing secret is required' unless defined $secret && length $secret;
    WebService::BestTempmail::Error::InvalidSignature->throw(message => 'best-tempmail: missing timestamp or signature')
        unless defined $ts && length $ts && defined $sig && length $sig;
    # "v1,<base64>"; a bare value is accepted too.
    my $comma = index($sig, ',');
    my $provided = $comma >= 0 ? substr($sig, $comma + 1) : $sig;
    $provided =~ s/\A\s+|\s+\z//g;
    my $expected = hmac_sha256_base64("$ts.$body", $secret);
    $expected .= '=' while length($expected) % 4;
    # Constant time once the lengths match, so the time taken to reject cannot
    # reveal how much of a guessed signature was right.
    my $diff = length($expected) == length($provided) ? 0 : 1;
    unless ($diff) {
        $diff |= ord(substr($expected, $_, 1)) ^ ord(substr($provided, $_, 1)) for 0 .. length($expected) - 1;
    }
    WebService::BestTempmail::Error::InvalidSignature->throw(message => 'best-tempmail: webhook signature does not match')
        if $diff;
    if ($tol > 0) {
        WebService::BestTempmail::Error::InvalidSignature->throw(message => 'best-tempmail: timestamp is not a unix time')
            unless $ts =~ /\A\d+\z/;
        WebService::BestTempmail::Error::InvalidSignature->throw(message => 'best-tempmail: timestamp outside the tolerance')
            if abs(time - $ts) > $tol;
    }
    return $JSON->decode($body);
}

1;

__END__

=head1 NAME

WebService::BestTempmail - disposable email inboxes for automated tests

=head1 SYNOPSIS

  use WebService::BestTempmail;

  my $client = WebService::BestTempmail->new(api_key => $ENV{BTM_API_KEY});

  my $code = $client->with_inbox(sub {
      my $inbox = shift;
      sign_up($inbox->{address});
      return $client->wait_for_code($inbox->{address}, subject => 'verify');
  });

=head1 DESCRIPTION

Creates real throwaway inboxes on public domains, waits for the signup email
and extracts the verification code or the link to click. The wait helpers look
at mail that already arrived before waiting, poll the listing when a filter is
set, and honour the full timeout across as many requests as it takes.

Errors are objects: C<WebService::BestTempmail::Error::API> (status,
request_id, retry_after, is_not_found, is_rate_limited...),
C<::NoMessage>, C<::Extraction>, C<::InvalidSignature>.

=head1 LICENSE

MIT.

=cut
