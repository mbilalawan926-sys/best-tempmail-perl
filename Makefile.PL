use strict;
use warnings;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'WebService::BestTempmail',
    AUTHOR           => 'best-tempmail.com <support@best-tempmail.com>',
    VERSION_FROM     => 'lib/WebService/BestTempmail.pm',
    ABSTRACT         => 'Disposable email inboxes for automated tests: wait for the email, get the code or link',
    LICENSE          => 'mit',
    MIN_PERL_VERSION => '5.014',
    PREREQ_PM        => {
        'HTTP::Tiny'      => '0.070',
        'JSON::PP'        => '2.27',
        'Digest::SHA'     => '5.0',
        'Time::HiRes'     => '0',
        # HTTP::Tiny needs these for https, which the real API is.
        'IO::Socket::SSL' => '1.56',
        'Net::SSLeay'     => '1.49',
    },
    TEST_REQUIRES    => { 'Test::More' => '0.98' },
    META_MERGE       => {
        'meta-spec' => { version => 2 },
        resources   => {
            repository => { type => 'git', url => 'https://github.com/mbilalawan926-sys/best-tempmail-perl.git',
                            web => 'https://github.com/mbilalawan926-sys/best-tempmail-perl' },
            homepage   => 'https://best-tempmail.com/api',
        },
    },
);
