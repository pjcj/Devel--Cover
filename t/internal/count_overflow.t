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

use Test::More import => [qw( done_testing is_deeply )];

use Devel::Cover::DB             ();
use Devel::Cover::Test::Internal qw( run_under_cover write_script );

my $Max = ~0 >> 1;

my $Program = <<'PERL';
my ($x, $n) = (1, 1);

sub once {
  my $t = $x ? 1 : 0;
  my $r = $x && $n;
  $r
}

once();
my $big   = BIG;
my $cover = Devel::Cover::coverage(0);
for my $counts (values %{ $cover->{branch} }) {
  $_ = $big for grep $_, @$counts;
}
for my $counts (values %{ $cover->{condition} }) {
  $counts->[$_] = $big for grep $counts->[$_], 1 .. 4;
}
for my $vectors (values %{ $cover->{decision_inputs} }) {
  $_ = $big for values %$vectors;
}
once();
PERL

sub counts_after ($label, $big) {
  my $script = write_script("$label.pl", $Program =~ s/BIG/$big/r);
  my ($db, $path) = run_under_cover($script, $label);
  my $f         = $db->cover->file($path);
  my $condition = $f->condition->location(5)->[0];
  (
    $f->branch->location(4)->[0]->values, $condition->values,
    Devel::Cover::DB::observed_vectors($condition),
  )
}

sub test_past_int () {
  my $want = $Max < 2**31 ? $Max : 2**31;
  my ($branch, $condition, $vectors) = counts_after("past_int", 2**31 - 1);
  is_deeply $branch,    [$want, 0], "a branch count passes 2**31";
  is_deeply $condition, [0, 0, $want], "a condition count passes 2**31";
  is_deeply $vectors, { "1|1" => $want }, "a vector count passes 2**31";
}

sub test_largest () {
  my ($branch, $condition, $vectors) = counts_after("largest", "(~0 >> 1)");
  is_deeply $branch,    [$Max, 0], "a branch count stops at the largest";
  is_deeply $condition, [0, 0, $Max], "a condition count stops at the largest";
  is_deeply $vectors, { "1|1" => $Max }, "a vector count stops at the largest";
}

sub main () {
  test_past_int;
  test_largest;
  done_testing;
}

main;
