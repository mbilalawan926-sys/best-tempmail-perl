# best-tempmail for Perl

Disposable email inboxes for automated tests. Create a throwaway address, wait for the
email, and get the verification code or the link to click.

```bash
cpanm WebService::BestTempmail
```

```perl
use WebService::BestTempmail;

my $client = WebService::BestTempmail->new(api_key => $ENV{BTM_API_KEY});

my $code = $client->with_inbox(sub {          # the inbox is deleted afterwards, even if this dies
    my $inbox = shift;
    sign_up($inbox->{address});
    return $client->wait_for_code($inbox->{address}, subject => 'verify', timeout => 60);
});
```

Get a key at [best-tempmail.com/api](https://best-tempmail.com/api). Without one the free
tier applies.

## What the wait does right

- It looks at mail that **already arrived** before long-polling, so a fast email is never missed.
- With a filter it polls the listing instead, because the long poll cannot filter.
- The timeout is yours: it keeps waiting across as many 55-second polls as it takes.
- `wait_for_code` dies with an `Extraction` error if the mail held no code, rather than returning an empty string.

## Search

```perl
$client->list_messages($address,
    from => 'github', subject => 'verify', q => 'confirm', to => '+signup', body => 'click',
    exclude_from => 'newsletter', exclude_subject => 'welcome',
    attachment_name => 'invoice', attachment_type => 'pdf',
    has_attachments => 1, has_code => 1, has_link => 1,
    since => '2026-12-27T00:00:00Z', order => 'oldest', limit => 50);
```

An unknown option dies at once, so a typo cannot widen a search.

## Everything else

`create_inbox(username => ..., domain => ..., lifetime_minutes => ...)`, `create_inboxes($n)`,
`get_inbox`, `delete_inbox` (safe twice), `get_domains`, `get_message`, `get_otp`,
`get_links`, `download_attachment($address, $id, $index)`, `wait_for_otp`,
`wait_for_action_url`, `get_usage`, `register_webhook`, `delete_webhook`, and
`WebService::BestTempmail->verify_webhook(secret => ..., timestamp => ..., signature => ..., body => $raw)`.

Errors are objects: `WebService::BestTempmail::Error::API` (with `status`, `request_id`,
`retry_after`, `is_not_found`, `is_rate_limited`...), `::NoMessage`, `::Extraction`,
`::InvalidSignature`. The client never prints its key.

## Development

```bash
prove -l t/                                   # mocked tests (needs python3 for the mock server)
BTM_API_KEY=... perl examples/live_check.pl   # against the real API
```

MIT licensed.
