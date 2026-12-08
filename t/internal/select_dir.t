#!/usr/bin/perl

# Copyright 2026, Paul Johnson (paul@pjcj.net)

# This software is free.  It is licensed under the same terms as Perl itself.

# The latest version of this software should be available from my homepage:
# https://pjcj.net

use 5.20.0;
use warnings;
use feature qw( postderef signatures );
no warnings qw( experimental::postderef experimental::signatures );

use Cwd     ();
use FindBin ();
use lib "$FindBin::Bin/../lib", $FindBin::Bin,
  qw( ./lib ./blib/lib ./blib/arch );

use Test::More import => [qw( done_testing is is_deeply like ok )];

eval "use Test::Differences";
my $Has_test_diff = $INC{"Test/Differences.pm"};

use File::Path qw( make_path );
use File::Spec ();

use Devel::Cover::DB             ();
use Devel::Cover::Test::Internal qw( warnings_from );
use Devel::Cover::Test::Showcase qw(
  create_cover_db
  run_cover
  setup_lib_dir
  slurp
);

sub have_ppi () { eval { require PPI; 1 } }

# Extract uncovered file summary lines from text report output, normalising
# away temp-dir prefixes so comparisons are stable.
sub _uncovered_summary ($out) { [
  sort map {
    my ($file, $rest) = /(Uncovered\/\w+\.pm)\s+(.*)/;
    my @vals = ($rest =~ /([\d.]+|n\/a|-)/g);
    join "  ", $file, @vals
  } grep /Uncovered\//,
  split /\n/,
  $out,
] }

# --select_dir scans .pm/.pl files and persists the list in the DB, excluding
# blib/ subdirectories and non-Perl files.
sub test_scan () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db = File::Spec->catdir($tmpdir, "cover_db_scan");
  make_path($cover_db);

  my ($out, $exit)
    = run_cover("--select_dir", $libdir, "--write", "--silent", $cover_db);
  is $exit, 0, "cover --select_dir exits 0";

  my $db    = Devel::Cover::DB->new(db => $cover_db);
  my @files = sort $db->files;

  is @files, 12, "exactly twelve files found";
  ok grep(/Covered\/Calc\.pm$/,      @files), "Covered/Calc.pm in files";
  ok grep(/Covered\/Full\.pm$/,      @files), "Covered/Full.pm in files";
  ok grep(/Covered\/Logic\.pm$/,     @files), "Covered/Logic.pm in files";
  ok grep(/Covered\/Markers\.pm$/,   @files), "Covered/Markers.pm in files";
  ok grep(/Covered\/Trivial\.pm$/,   @files), "Covered/Trivial.pm in files";
  ok grep(/Covered\/Utils\.pm$/,     @files), "Covered/Utils.pm in files";
  ok grep(/Uncovered\/Calc\.pm$/,    @files), "Uncovered/Calc.pm in files";
  ok grep(/Uncovered\/Full\.pm$/,    @files), "Uncovered/Full.pm in files";
  ok grep(/Uncovered\/Logic\.pm$/,   @files), "Uncovered/Logic.pm in files";
  ok grep(/Uncovered\/Markers\.pm$/, @files), "Uncovered/Markers.pm in files";
  ok grep(/Uncovered\/Trivial\.pm$/, @files), "Uncovered/Trivial.pm in files";
  ok grep(/Uncovered\/Utils\.pm$/,   @files), "Uncovered/Utils.pm in files";
  ok !grep(/blib/,                   @files), "blib files excluded";
  ok !grep(/\.txt$/,                 @files), "non-pm files excluded";

  if (have_ppi) {
    my %collected = map { $_ => 1 } $db->collected;
    ok $collected{$_}, "$_ collected via estimates on a runless db"
      for qw( statement branch condition mcdc subroutine pod );
  }
}

# A blib directory given as the scan root is scanned - the blib exclusion
# only applies below the requested directory.
sub test_blib_root () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $blibdir  = File::Spec->catdir($libdir, "blib");
  my $cover_db = File::Spec->catdir($tmpdir, "cover_db_blib");
  make_path($cover_db);

  my ($out, $exit)
    = run_cover("--select_dir", $blibdir, "--write", "--silent", $cover_db);
  is $exit, 0, "cover --select_dir blib exits 0";

  my $db    = Devel::Cover::DB->new(db => $cover_db);
  my @files = sort $db->files;

  is @files, 1, "exactly one file found";
  ok grep(/BlibMod\.pm$/, @files), "BlibMod.pm in files";
}

# When $db->{files} lists a file absent from all runs, $db->cover should include
# it as an uncompiled entry with the meta flag set.
sub test_uncompiled_in_cover () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $uncovered_pm = File::Spec->catfile($libdir, "Uncovered", "Calc.pm");

  my $cover_db = File::Spec->catdir($tmpdir, "cover_db_unit");
  make_path($cover_db);
  my $db = Devel::Cover::DB->new(db => $cover_db);
  $db->{files} = [$uncovered_pm];

  my $cover    = $db->cover;
  my $file_obj = $cover->file($uncovered_pm);

  ok defined $file_obj, "Uncovered/Calc.pm appears in cover()";
  ok $file_obj && $file_obj->{meta}{uncompiled},
    "Uncovered/Calc.pm has uncompiled meta flag";

  if (have_ppi) {
    ok $file_obj->{meta}{counts}, "counts present when PPI available";
    ok $file_obj->{meta}{counts}{subroutine}, "subroutine count is non-zero";
    ok $file_obj->{meta}{counts}{branch},     "branch count is non-zero";
    ok $file_obj->{meta}{counts}{condition},  "condition count is non-zero";

    my $subs = $file_obj->{meta}{subs};
    ok $subs,      "per-sub complexity present when PPI available";
    ok @$subs > 0, "at least one sub entry";
    for my $s (@$subs) {
      ok exists $s->{name}, "sub entry has name";
      ok exists $s->{line}, "sub entry has line";
      ok exists $s->{cc},   "sub entry has cc";
      ok $s->{cc} >= 1,     "CC >= 1 for $s->{name}";
    }
  } else {
    ok !$file_obj->{meta}{counts}, "no counts without PPI";
  }
}

# The text report should list uncovered files with all criteria columns
# populated when PPI is available.
sub test_text_report () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db = create_cover_db($tmpdir, $libdir);

  my ($out, $exit) = run_cover(
    "--select_dir", $libdir,
    map({ ("-coverage", $_) } qw( statement branch condition subroutine )),
    "--report", "text", "--silent", $cover_db,
  );

  is $exit, 0, "cover --report text exits 0";
  like $out, qr/Covered\/Calc\.pm/, "Covered/Calc.pm in report";

  my @anon
    = $out =~ m|^__ANON__\s+(\d+)\s+(\d+)\s+\S+\s+Covered/Calc\.pm:(\d+)|mg;
  is_deeply [@anon[0, 1, 3, 4]], [1, 2, 0, 1],
    "each anonymous sub on the dispatch line has its own count and CC";
  is $anon[2], $anon[5], "both anonymous subs are on the same line";

  my ($level_cc, $level_scar)
    = $out =~ m|^\{file-level code\}\s+(\d+)\s+([\d.]+)\s+Covered/Calc\.pm:|m;
  is $level_cc, 3, "file-level CC counts its own and BEGIN decisions";
  ok $level_scar > 0, "file-level code is partly covered";

  my $got      = _uncovered_summary($out);
  my $expected = have_ppi()
    ? [
      "Uncovered/Calc.pm  0.0  0.0  0.0  0.0  0.0  26.4",
      "Uncovered/Full.pm  0.0  0.0  0.0  0.0  0.0  19.8",
      "Uncovered/Logic.pm  0.0  0.0  0.0  0.0  0.0  50.8",
      "Uncovered/Markers.pm  0.0  0.0  0.0  0.0  0.0  17.8",
      "Uncovered/Trivial.pm  0.0  n/a  n/a  0.0  0.0  6.9",
      "Uncovered/Utils.pm  0.0  0.0  n/a  0.0  0.0  12.0",
    ]
    : [
      "Uncovered/Calc.pm  -  -  -  -  -  -",
      "Uncovered/Full.pm  -  -  -  -  -  -",
      "Uncovered/Logic.pm  -  -  -  -  -  -",
      "Uncovered/Markers.pm  -  -  -  -  -  -",
      "Uncovered/Trivial.pm  -  -  -  -  -  -",
      "Uncovered/Utils.pm  -  -  -  -  -  -",
    ];

  if ($Has_test_diff) {
    eq_or_diff($got, $expected, "uncovered file summary");
  } else {
    is_deeply($got, $expected, "uncovered file summary");
  }
}

sub write_file ($path, $content) {
  open my $fh, ">", $path or die "Can't open $path: $!";
  print $fh $content;
  close $fh or die "Can't close $path: $!";
}

# Run cover on a showcase db and check the two warnings that its fixture gives.
sub cover_capturing ($db) {
  local $Devel::Cover::Silent = 0;
  my $cover;
  my $warnings = warnings_from { $cover = $db->cover };
  is @$warnings, 2, "cover gives two warnings";
  like $warnings->[0], qr|MC/DC decision at .*/Covered/Logic\.pm:49 |,
    "cover warns about the MC/DC condition limit";
  like $warnings->[1],
    qr|condition left is deprecated .* at .*/Covered/Markers\.pm:28$|,
    "cover warns about the deprecated uncoverable marker";
  $cover
}

# Skip a blib copy of a covered file but keep a blib file with no lib twin.
sub test_blib_twin_skipped () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db = create_cover_db($tmpdir, $libdir);
  # name files as Devel::Cover records them, with forward slashes
  my $root    = $tmpdir =~ s|\\|/|gr;
  my $calc    = "$root/lib/Covered/Calc.pm";
  my $blibdir = "$root/blib/lib/Covered";
  my $copy    = "$blibdir/Calc.pm";
  my $blibmod = "$root/lib/blib/lib/BlibMod.pm";

  make_path($blibdir);
  write_file($copy, slurp($calc) . "# a blib copy\n");

  my $db = Devel::Cover::DB->new(db => $cover_db)->merge_runs;
  $db->{files} = [$copy, $blibmod];
  my $cover = cover_capturing($db);

  ok !defined $cover->file($copy), "blib copy of a covered file adds no row";
  my $lib = $cover->file($calc);
  ok defined $lib,                      "lib file is in cover()";
  ok $lib && !$lib->{meta}{uncompiled}, "lib file is not uncompiled";
  my $mod = $cover->file($blibmod);
  ok defined $mod, "blib file with no lib twin is in cover()";
  ok $mod && $mod->{meta}{uncompiled}, "blib file with no twin is uncompiled";
}

# Skip an unchanged copy of a covered file outside blib.
sub test_content_twin_skipped () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db  = create_cover_db($tmpdir, $libdir);
  my $calc      = File::Spec->catfile($libdir, "Covered",   "Calc.pm");
  my $uncovered = File::Spec->catfile($libdir, "Uncovered", "Calc.pm");
  my $otherdir  = File::Spec->catdir($tmpdir, "other");
  my $copy      = File::Spec->catfile($otherdir, "Calc.pm");

  make_path($otherdir);
  write_file($copy, slurp($calc));

  my $db = Devel::Cover::DB->new(db => $cover_db)->merge_runs;
  $db->{files} = [$copy, $uncovered];
  my $cover = cover_capturing($db);

  ok !defined $cover->file($copy), "copy of a covered file adds no row";
  my $file = $cover->file($uncovered);
  ok defined $file, "file with other content is in cover()";
  ok $file && $file->{meta}{uncompiled},
    "file with other content is uncompiled";
}

# Move the counts and digest of each run file ending in $suffix to $to.
sub _rename_run_file ($db, $suffix, $to) {
  for my $r (values $db->{runs}->%*) {
    for my $file (grep /\Q$suffix\E$/, keys $r->{count}->%*) {
      $r->{count}{$to}   = delete $r->{count}{$file};
      $r->{digests}{$to} = delete $r->{digests}{$file};
    }
  }
}

# Skip a relative blib copy of a covered file recorded under a relative name.
sub test_relative_blib_twin_skipped () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db = create_cover_db($tmpdir, $libdir);
  my $lib      = "lib/Covered/Calc.pm";
  my $copy     = "blib/lib/Covered/Calc.pm";

  my $db = Devel::Cover::DB->new(db => $cover_db)->merge_runs;

  _rename_run_file($db, "Covered/Calc.pm", $lib);

  my $cwd = Cwd::getcwd;
  chdir $tmpdir or die "Can't chdir $tmpdir: $!";
  make_path("blib/lib/Covered");
  write_file($copy, slurp($lib) . "# a blib copy\n");
  $db->{files} = [$copy];
  my $cover = cover_capturing($db);
  chdir $cwd or die "Can't chdir $cwd: $!";

  ok !defined $cover->file($copy), "relative blib copy adds no row";
  my $file = $cover->file($lib);
  ok defined $file,                       "relative lib file is in cover()";
  ok $file && !$file->{meta}{uncompiled}, "relative lib file is not uncompiled";
}

# Skip a blib copy of a covered file in a project below a blib directory.
sub test_blib_parent_twin_skipped () {
  my ($tmpdir, $libdir) = setup_lib_dir;
  my $cover_db = create_cover_db($tmpdir, $libdir);
  my $lib      = "$tmpdir/blib/proj/lib/Covered/Calc.pm";
  my $blibdir  = "$tmpdir/blib/proj/blib/lib/Covered";
  my $copy     = "$blibdir/Calc.pm";

  my $db = Devel::Cover::DB->new(db => $cover_db)->merge_runs;

  _rename_run_file($db, "Covered/Calc.pm", $lib);

  make_path($blibdir);
  write_file($copy, slurp("$libdir/Covered/Calc.pm") . "# a blib copy\n");
  $db->{files} = [$copy];
  my $cover = cover_capturing($db);

  ok !defined $cover->file($copy), "blib copy below a blib parent adds no row";
  my $file = $cover->file($lib);
  ok defined $file, "lib file below a blib parent is in cover()";
  ok $file && !$file->{meta}{uncompiled},
    "lib file below a blib parent is not uncompiled";
}

sub main () {
  test_scan;
  test_blib_root;
  test_uncompiled_in_cover;
  test_text_report;
  test_blib_twin_skipped;
  test_content_twin_skipped;
  test_relative_blib_twin_skipped;
  test_blib_parent_twin_skipped;
  done_testing;
}

main;
