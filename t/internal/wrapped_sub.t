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

use Cwd        qw( realpath );
use File::Spec ();
use File::Temp qw( tempdir );
use Test::More import => [qw( diag done_testing is ok )];

use Devel::Cover::DB ();

# A named sub replaced in the symbol table by a wrapper survives only as a
# reference held inside the wrapper's closure pad, no longer reachable from any
# stash glob.  Devel::Cover discovers subs from stash glob slots and from direct
# CV pad values, but not from a pad slot that is a reference to a CV, so the
# original sub is never found and its statements, though instrumented and
# executed, are dropped from the report.  The file then reports full coverage
# while the original body is invisible.  This is the pattern behind Moose
# "around" and every other method modifier.  See GH-308.

# Write a module and a program using it, run the program under coverage and
# return the cover object for the module's file.
sub covered_file ($name, $module, $program, $expect) {
  my $tmpdir = realpath(tempdir(CLEANUP => 1));

  my %write = (
    File::Spec->catfile($tmpdir, "$name.pm") => $module,
    File::Spec->catfile($tmpdir, "prog.pl")  => $program,
  );
  for my $path (sort keys %write) {
    open my $fh, ">", $path or die "Cannot write $path: $!";
    print $fh $write{$path};
    close $fh or die "Cannot close $path: $!";
  }

  my $cover_db = File::Spec->catdir($tmpdir, "cover_db");
  my $prog     = File::Spec->catfile($tmpdir, "prog.pl");
  local $ENV{DEVEL_COVER_SELF};
  delete $ENV{DEVEL_COVER_SELF};
  my $cmd
    = "$^X -Iblib/lib -Iblib/arch -I$tmpdir"
    . " -MDevel::Cover=-db,$cover_db,-silent,1,-merge,0"
    . ",-select,$name,-ignore,."
    . " $prog 2>&1";
  my $out = `$cmd`;
  is $?,   0,       "$name: covered run exits 0" or diag $out;
  is $out, $expect, "$name: module code ran";

  my $db     = Devel::Cover::DB->new(db => $cover_db)->merge_runs;
  my ($file) = grep m|\Q$name\E\.pm$|, $db->cover->items;
  ok $file, "$name.pm is in the coverage database" or return;
  $db->cover->file($file)
}

# A named sub kept in a lexical, then replaced in its glob by a wrapper closing
# over that lexical.  The original runs when the wrapper calls it, so its body
# statements and the subroutine itself must be covered rather than omitted.
# This is the reduced form of a method modifier.
sub test_glob_wrapped_sub () {
  my $f = covered_file("Wrapped", <<'PERL', <<'PROG', "21\n") or return;
package Wrapped;

sub original {
  my $n = shift;
  $n * 2;
}

my $orig = \&original;
*original = sub { $orig->(shift) + 1 };

1;
PERL
use Wrapped;
print Wrapped::original(10), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (4, 5) {
    my $l = $stmt->location($line);
    ok $l, "wrapped sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 1, "and has a count";
  }

  my $subs = $f->subroutine;
  my $sub  = $subs->location(3);
  ok $sub, "the wrapped original sub is collected";
  is $sub && $sub->[0]->name,    "original", "and keeps its name";
  is $sub && $sub->[0]->covered, 1,          "and is reported as covered";
}

# A wrapper that reaches the original through a plain hash it closes over,
# rather than a direct lexical.  This is how Class::MOP (and so Moose) holds
# the original method, so the pad walk must descend through the hash to find
# it.
sub test_hash_wrapped_sub () {
  my $f = covered_file("WrappedHash", <<'PERL', <<'PROG', "21\n") or return;
package WrappedHash;

sub original {
  my $n = shift;
  $n * 2;
}

my %tbl = (orig => \&original);
*original = sub { $tbl{orig}->(shift) + 1 };

1;
PERL
use WrappedHash;
print WrappedHash::original(10), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (4, 5) {
    my $l = $stmt->location($line);
    ok $l, "hash-held wrapped sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 1, "and has a count";
  }
  my $sub = $f->subroutine->location(3);
  ok $sub, "the hash-held wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

# A hash left part way through an each loop still gives its subs to the report.
sub test_each_in_progress () {
  my $f = covered_file("WrappedEach", <<'PERL', <<'PROG', "21\n") or return;
package WrappedEach;

sub original {
  my $n = shift;
  $n * 2;
}

sub never {
  my $n = shift;
  $n * 3;
}

my %tbl = (orig => \&original, never => \&never, pad => 1);
my ($k) = each %tbl;
*original = sub { $tbl{orig}->(shift) + 1 };
*never    = sub { $tbl{never}->(shift) + 1 };

1;
PERL
use WrappedEach;
print WrappedEach::original(10), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (4, 5) {
    my $l = $stmt->location($line);
    ok $l, "mid-each wrapped sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 1, "and has a count";
  }
  my $sub = $f->subroutine->location(3);
  ok $sub, "the mid-each wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";

  for my $line (9, 10) {
    my $l = $stmt->location($line);
    ok $l, "never-run sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 0, "and has no count";
  }
  my $never = $f->subroutine->location(8);
  ok $never, "the never-run mid-each wrapped sub is collected";
  is $never && $never->[0]->name,    "never", "and keeps its name";
  is $never && $never->[0]->covered, 0,       "and is reported as uncovered";
}

# A hash only file-scope code reaches, left in an each loop, still gives subs.
sub test_each_in_file_pad () {
  my $f = covered_file("WrappedUnused", <<'PERL', <<'PROG', "42\n") or return;
package WrappedUnused;
use feature "state";

sub original {
  my $n = shift;
  $n * 2;
}

state $tbl = { orig => \&original, pad => 1 };
my ($k) = each %$tbl;
*original = sub { 42 };

1;
PERL
use WrappedUnused;
print WrappedUnused::original(), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (5, 6) {
    my $l = $stmt->location($line);
    ok $l, "file-pad mid-each sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 0, "and has no count";
  }
  my $sub = $f->subroutine->location(4);
  ok $sub, "the file-pad mid-each sub is collected";
  is $sub && $sub->[0]->name,    "original", "and keeps its name";
  is $sub && $sub->[0]->covered, 0,          "and is reported as uncovered";
}

# A wrapper that reaches the original through a plain array it closes over,
# the list-of-modifiers form.  The pad walk must descend through the array.
sub test_array_wrapped_sub () {
  my $f = covered_file("WrappedArray", <<'PERL', <<'PROG', "21\n") or return;
package WrappedArray;

sub original {
  my $n = shift;
  $n * 2;
}

my @mods = (\&original);
*original = sub { $mods[0]->(shift) + 1 };

1;
PERL
use WrappedArray;
print WrappedArray::original(10), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (4, 5) {
    my $l = $stmt->location($line);
    ok $l, "array-held wrapped sub body statement on line $line is collected";
    is $l && $l->[0]->covered, 1, "and has a count";
  }
  my $sub = $f->subroutine->location(3);
  ok $sub, "the array-held wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

# A wrapper closing over a reference to a tied array.  Descending into a
# tied container would run FETCH at report time, and B::AV::ARRAY walks the
# empty real array with the magical size, crashing the process.  The walk
# must skip tied containers and survive to report the file.
sub test_tied_container () {
  my $f = covered_file("WrappedTied", <<'PERL', <<'PROG', "21\n") or return;
package WrappedTied;

sub original {
  my $n = shift;
  $n * 2;
}

package WrappedTied::Tie;
sub TIEARRAY  { bless {}, shift }
sub FETCHSIZE {2}
sub FETCH     {undef}

package WrappedTied;
my $orig = \&original;
tie my @tied, "WrappedTied::Tie";
my $ref = \@tied;
*original = sub { my $keep = $ref; $orig->(shift) + 1 };

1;
PERL
use WrappedTied;
print WrappedTied::original(10), "\n";
PROG

  my $stmt = $f->statement;
  for my $line (4, 5) {
    my $l = $stmt->location($line);
    ok $l, "statement beside a tied array on line $line is collected";
    is $l && $l->[0]->covered, 1, "and has a count";
  }
  my $sub = $f->subroutine->location(3);
  ok $sub, "the wrapped sub beside a tied array is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

# The motivating case: a Moose "around" modifier.  Moose installs a
# Class::MOP wrapper into the method glob and keeps the original method only
# inside the wrapper's closure hash, so the original body vanishes from
# coverage unless the pad walk descends into that hash.  Moose is loaded
# through a variable so a bareword require does not make perlcritic treat
# this test as a Moose class.
sub test_moose_around_original () {
  my $moose = "Moose.pm";
  return unless eval { require $moose; 1 };
  my $f = covered_file("MooseAnimal", <<'PERL', <<'PROG', "loud generic\n");
package MooseAnimal;
use Moose;

sub speak {
  my $self = shift;
  "generic";
}

around speak => sub {
  my ($orig, $self) = @_;
  "loud " . $self->$orig;
};

__PACKAGE__->meta->make_immutable;
1;
PERL
use MooseAnimal;
my $a = MooseAnimal->new;
print $a->speak, "\n";
PROG
  return unless $f;

  my $sub = $f->subroutine->location(4);
  ok $sub, "the original around-wrapped method is collected";
  is $sub && $sub->[0]->name,    "speak", "and keeps its name";
  is $sub && $sub->[0]->covered, 1,       "and is reported as covered";

  my $l = $f->statement->location(6);
  ok $l, "the original method body statement is collected";
  is $l && $l->[0]->covered, 1, "and has a count";
}

# The cases below are past the limits of the reference-following heuristic
# (docs/technical/wrapped-sub-coverage.md).  Each original is recovered by
# entry recording instead - every named sub is remembered as it is entered,
# so it is covered no matter where the wrapper keeps it.  See GH-606.

# The original sits two containers deep, past the single level the heuristic
# descends.
sub test_deep_container () {
  my $f = covered_file("WrappedDeep", <<'PERL', <<'PROG', "21\n") or return;
package WrappedDeep;

sub original {
  my $n = shift;
  $n * 2;
}

my $reg = { inner => { orig => \&original } };
*original = sub { $reg->{inner}{orig}->(shift) + 1 };

1;
PERL
use WrappedDeep;
print WrappedDeep::original(10), "\n";
PROG

  my $sub = $f->subroutine->location(3);
  ok $sub, "deeply-held wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

# The original is kept in a blessed object the wrapper closes over, which the
# heuristic does not descend.
sub test_blessed_holder () {
  my $f = covered_file("WrappedBlessed", <<'PERL', <<'PROG', "21\n") or return;
package WrappedBlessed;

sub original {
  my $n = shift;
  $n * 2;
}

my $holder = bless { orig => \&original }, "WrappedBlessed::Holder";
*original = sub { $holder->{orig}->(shift) + 1 };

1;
PERL
use WrappedBlessed;
print WrappedBlessed::original(10), "\n";
PROG

  my $sub = $f->subroutine->location(3);
  ok $sub, "blessed-held wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

# The original is kept in a package variable and looked up at call time, so it
# is in no pad the walk reaches.
sub test_global_registry () {
  my $f = covered_file("WrappedReg", <<'PERL', <<'PROG', "21\n") or return;
package WrappedReg;

sub original {
  my $n = shift;
  $n * 2;
}

our %REG = (orig => \&original);
*original = sub { $REG{orig}->(shift) + 1 };

1;
PERL
use WrappedReg;
print WrappedReg::original(10), "\n";
PROG

  my $sub = $f->subroutine->location(3);
  ok $sub, "registry-held wrapped sub is collected";
  is $sub && $sub->[0]->covered, 1, "and is reported as covered";
}

sub main () {
  test_glob_wrapped_sub;
  test_hash_wrapped_sub;
  test_each_in_progress;
  test_each_in_file_pad;
  test_array_wrapped_sub;
  test_tied_container;
  test_moose_around_original;
  test_deep_container;
  test_blessed_holder;
  test_global_registry;
  done_testing;
}

main;
