#!/usr/bin/perl

# Copyright 2026, Paul Johnson (paul@pjcj.net)

# This software is free.  It is licensed under the same terms as Perl itself.

# The latest version of this software should be available from my homepage:
# https://pjcj.net

use 5.20.0;
use warnings;
use feature qw( postderef signatures );
no warnings qw( experimental::postderef experimental::signatures );

use FindBin ();
use lib "$FindBin::Bin/../lib", $FindBin::Bin,
  qw( ./lib ./blib/lib ./blib/arch );

use Test::More import => [qw( done_testing is is_deeply )];

use Devel::Cover::Test::Internal qw( warnings_from );

sub test_returns_lines () {
  my $warnings = warnings_from {
    print STDERR "one\n";
    print STDERR "two\n";
  };
  is_deeply $warnings, ["one\n", "two\n"],
    "warnings_from returns the lines that the block prints";
}

sub test_die_restores_stderr () {
  eval {
    warnings_from {
      print STDERR "captured\n";
      die "boom\n";
    };
  };
  is $@,            "boom\n", "warnings_from dies with the same error";
  is fileno STDERR, 2,        "warnings_from restores STDERR";
}

sub main () {
  test_returns_lines;
  test_die_restores_stderr;
}

main;
done_testing;
