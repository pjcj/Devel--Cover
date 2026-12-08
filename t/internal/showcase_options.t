#!/usr/bin/perl

# Copyright 2026, Paul Johnson (paul@pjcj.net)

# This software is free.  It is licensed under the same terms as Perl itself.

# The latest version of this software should be available from my homepage:
# https://pjcj.net

use 5.20.0;
use warnings;
use feature qw( postderef signatures );
no warnings qw( experimental::postderef experimental::signatures );

use Config  qw( %Config );
use Cwd     ();
use FindBin ();
use lib "$FindBin::Bin/../lib", $FindBin::Bin,
  qw( ./lib ./blib/lib ./blib/arch );

use Test::More import => [qw( done_testing is ok )];

use File::Spec ();
use File::Temp qw( tempdir );

use Devel::Cover::Test::Showcase qw(
  create_cover_db
  fixture_options
  run_cover
  setup_lib_dir
  slurp
);

my $Spy = <<'PERL';
package Showcase_spy;

END {
  open my $fh, ">", $ENV{SHOWCASE_SPY_FILE} or die "Cannot write: $!";
  print $fh $Devel::Cover::Replace_ops // "none";
  close $fh or die "Cannot close: $!";
}

1
PERL

sub test_drops_other_options () {
  is fixture_options(undef), "", "an undefined value gives an empty string";
  is fixture_options(""),    "", "an empty string gives an empty string";
  is fixture_options("-db,x,-dir,y"), "",
    "fixture_options drops every option but -replace_ops";
}

sub test_keeps_replace_ops () {
  is fixture_options("-replace_ops,0"), "-replace_ops,0",
    "fixture_options keeps -replace_ops with its value";
  is fixture_options("-db,x,-dir,y,-replace_ops,0,-select,foo"),
    "-replace_ops,0",
    "fixture_options keeps -replace_ops from among other options";
  is fixture_options("-replace_ops,0,-db,x,-replace_ops,1"), "-replace_ops,1",
    "fixture_options keeps the last -replace_ops";
}

sub test_reads_options_as_devel_cover () {
  is fixture_options("-replace_ops"), "-replace_ops",
    "fixture_options keeps a -replace_ops which has no value";
  is fixture_options("-replace_ops,1,-replace_ops"), "-replace_ops",
    "fixture_options keeps a last -replace_ops which has no value";
  is fixture_options("-select,a\\,-replace_ops,0"), "",
    "fixture_options does not split at an escaped comma";
  is fixture_options("-silent,1\n,-replace_ops,0"), "",
    "fixture_options drops a -replace_ops after the first line";
  is fixture_options("-replace_ops,0\n,-replace_ops,1"), "-replace_ops,0",
    "fixture_options keeps the -replace_ops of the first line";
}

sub test_create_cover_db () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $other = File::Spec->catdir($tmpdir, "other");
  my $cwd   = Cwd::getcwd;
  local $ENV{DEVEL_COVER_OPTIONS} = "-db,$other,-dir,$cwd,-replace_ops,0";

  my $cover_db = create_cover_db($tmpdir, $libdir);

  ok -d File::Spec->catdir($cover_db, "runs"),
    "create_cover_db writes the runs to its own database";
  ok !-e $other, "create_cover_db does not use the -db of the environment";
}

sub spy_on ($code) {
  my $dir  = tempdir(CLEANUP => 1);
  my $seen = File::Spec->catfile($dir, "seen");
  my $spy  = File::Spec->catfile($dir, "Showcase_spy.pm");
  open my $fh, ">", $spy or die "Cannot write $spy: $!";
  print $fh $Spy;
  close $fh or die "Cannot close $spy: $!";

  local $ENV{PERL5LIB} = join $Config{path_sep}, $dir, $ENV{PERL5LIB} // ();
  local $ENV{PERL5OPT}          = "-MShowcase_spy";
  local $ENV{SHOWCASE_SPY_FILE} = $seen;
  $code->();

  -e $seen ? slurp($seen) : undef
}

sub test_create_cover_db_keeps_replace_ops () {
  local $ENV{DEVEL_COVER_OPTIONS} = "-replace_ops,0";
  is spy_on(sub { create_cover_db(setup_lib_dir) }), 0,
    "create_cover_db passes -replace_ops,0 to its child";
}

sub test_create_cover_db_default_replace_ops () {
  local $ENV{DEVEL_COVER_OPTIONS} = "";
  is spy_on(sub { create_cover_db(setup_lib_dir) }), 1,
    "the child of create_cover_db replaces ops by default";
}

sub test_run_cover_clears_perl5opt () {
  my $exit;
  my $seen = spy_on(sub { (undef, $exit) = run_cover("-version") });
  is $exit, 0,     "run_cover runs bin/cover";
  is $seen, undef, "run_cover does not pass PERL5OPT to bin/cover";
}

sub main () {
  test_drops_other_options;
  test_keeps_replace_ops;
  test_reads_options_as_devel_cover;
  test_create_cover_db;
  test_create_cover_db_keeps_replace_ops;
  test_create_cover_db_default_replace_ops;
  test_run_cover_clears_perl5opt;
}

main;
done_testing;
