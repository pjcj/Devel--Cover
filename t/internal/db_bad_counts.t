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
use File::Glob qw( bsd_glob );
use File::Path qw( make_path );
use File::Spec ();
use File::Temp qw( tempdir );
use Test::More import => [qw( diag done_testing is is_deeply isnt like ok )];

use Devel::Cover::DB             ();
use Devel::Cover::DB::IO         ();
use Devel::Cover::Test::Showcase qw( run_cover );

## no critic (Subroutines::ProtectPrivateSubs)

my $Module = <<'PERL';
package Foo;

sub pick {
  my ($x, $y) = @_;
  if ($x) { return 1 }
  my $r = $x || $y;
  return $r;
}

1;
PERL

my @Bad = (
  "<b>", "3<b>", "-1", "+1", "1.5", "Inf", "NaN", "1e3", " 3", "3 ", "3\n",
  "",    -2_147_483_648, [1], {},
);

sub build_db ($runs = 1) {
  my $tmpdir = realpath(tempdir(CLEANUP => 1));
  my $libdir = File::Spec->catdir($tmpdir, "lib");
  make_path($libdir);
  my $path = File::Spec->catfile($libdir, "Foo.pm");
  open my $fh, ">", $path or die "Cannot write $path: $!";
  print $fh $Module;
  close $fh or die "Cannot close $path: $!";

  my $db = File::Spec->catdir($tmpdir, "cover_db");
  local $ENV{DEVEL_COVER_SELF};
  delete $ENV{DEVEL_COVER_SELF};
  my $cmd
    = "$^X -Iblib/lib -Iblib/arch -I$libdir"
    . " -MDevel::Cover=-db,$db,-silent,1"
    . ' -e "use Foo; Foo::pick(1, 0); Foo::pick(0, 2)" 2>&1';
  for (1 .. $runs) {
    my $out = `$cmd`;
    die "Failed to create $db:\n$out\n" if $?;
  }
  ($tmpdir, $db)
}

sub db_files ($db, $pattern) {
  grep !/\.lock$/, sort(bsd_glob("$db/$pattern"))
}

sub edit_file ($file, $code) {
  my $io   = Devel::Cover::DB::IO->new;
  my $data = $io->read($file);
  $code->($data);
  $io->write($data, $file);
}

sub set_count ($db, $criterion, $value, $only = undef) {
  my @files = db_files($db, "runs/*/cover.*");
  my $set   = 0;
  for my $n (0 .. $#files) {
    next if defined $only && $n != $only;
    edit_file(
      $files[$n],
      sub ($data) {
        for my $run (values $data->{runs}->%*) {
          for my $name (grep /Foo\.pm$/, keys $run->{count}->%*) {
            my $counts = $run->{count}{$name}{$criterion} or next;
            if   (ref $counts->[0]) { $counts->[0][0] = $value }
            else                    { $counts->[0]    = $value }
            $set++;
          }
        }
      },
    );
  }
  $set or die "Cannot find a $criterion count to set in $db";
}

sub set_vector_count ($db, $value) {
  my $set = 0;
  for my $file (db_files($db, "runs/*/cover.*")) {
    edit_file(
      $file,
      sub ($data) {
        for my $run (values $data->{runs}->%*) {
          my $inputs = $run->{decision_inputs} or next;
          for my $name (grep /Foo\.pm$/, keys %$inputs) {
            for my $vectors (grep defined, $inputs->{$name}->@*) {
              $vectors->{$_} = $value for keys %$vectors;
              $set += keys %$vectors;
            }
          }
        }
      },
    );
  }
  $set or die "Cannot find a vector count to set in $db";
}

sub set_complexity ($db, $value) {
  my $set = 0;
  for my $file (db_files($db, "structure/*")) {
    edit_file(
      $file,
      sub ($data) {
        return unless ($data->{file} // "") =~ /Foo\.pm$/;
        for my $subs (values $data->{complexity}->%*) {
          for my $cc (values %$subs) {
            $cc->[0] = $value;
            $set++;
          }
        }
      },
    );
  }
  $set or die "Cannot find a complexity to set in $db";
}

sub cover_error ($db) {
  my $d = Devel::Cover::DB->new(db => $db);
  $d->merge_runs;
  eval { $d->cover; 1 } ? "" : $@
}

sub test_good_database () {
  my (undef, $db) = build_db;
  set_count($db, "statement",  "3");
  set_count($db, "subroutine", undef);
  set_count($db, "branch",     undef);
  set_count($db, "condition",  2_147_483_648);
  is cover_error($db), "", "digits, undef and a count of 2**31 are accepted";
}

sub test_cover_dies () {
  for my $criterion (qw( branch condition statement subroutine )) {
    my (undef, $db) = build_db;
    set_count($db, $criterion, "<b>");
    like cover_error($db),
      qr/\ADevel::Cover: bad $criterion count for .*Foo\.pm in the /,
      "a bad $criterion count stops cover";
  }
  my (undef, $db) = build_db;
  set_vector_count($db, "<b>");
  like cover_error($db),
    qr|\ADevel::Cover: bad MC/DC vector count for .*Foo\.pm in the |,
    "a bad MC/DC vector count stops cover";
}

sub test_second_run () {
  for my $n (0, 1) {
    my (undef, $db) = build_db(2);
    is scalar(db_files($db, "runs/*/cover.*")), 2, "the database has two runs";
    set_count($db, "subroutine", "<b>", $n);
    like cover_error($db), qr/bad subroutine count for .*Foo\.pm/,
      "a bad count in run $n of two stops cover";
  }
}

sub test_cover_command () {
  my $report = eval { require HTML::Entities; 1 } ? "html_crisp" : "text";

  my ($tmpdir, $db) = build_db;
  my $outdir = File::Spec->catdir($tmpdir, "good");
  my ($out, $exit)
    = run_cover("--report", $report, "--outputdir", $outdir, "--silent", $db);
  is $exit, 0, "cover reports a good database" or diag $out;

  ($tmpdir, $db) = build_db;
  set_count($db, "branch", "<b>");
  $outdir = File::Spec->catdir($tmpdir, "bad");
  for my $try (1, 2) {
    ($out, $exit)
      = run_cover("--report", $report, "--outputdir", $outdir, "--silent", $db);
    isnt $exit, 0, "cover run $try fails on a bad branch count";
    like $out, qr/bad branch count for .*Foo\.pm in the database/,
      "cover run $try names the criterion and the file";
    is scalar(() = bsd_glob("$outdir/*.html")), 0,
      "cover run $try doesn't write a page";
  }

  ($out, $exit) = run_cover("--delete", "--silent", $db);
  is $exit, 0, "cover -delete removes the database" or diag $out;
  ok !-d $db, "the database is gone";
}

sub test_check_counts () {
  my @good = (
    [statement  => []],
    [statement  => [0,      3, "12"]],
    [subroutine => [undef,  1]],
    [branch     => [[1, 0], [undef, "2"]]],
    [branch     => [undef,  [1,     0]]],
    [branch     => [[2_147_483_648, "9223372036854775807"]]],
    [pod        => [0]],
    [condition  => [[]]],
    [time       => ["<b>"]],
  );
  for my $case (@good) {
    my ($criterion, $counts) = @$case;
    my @args = ($counts, $criterion, "a.pl");
    ok eval { Devel::Cover::DB::_check_counts(@args); 1 },
      "good $criterion counts are accepted"
      or diag $@;
  }
  for my $value (@Bad) {
    my $name = ref $value || "'$value'" =~ s/\n/\\n/r;
    for my $case ([statement => [1, $value]], [branch => [[1, $value]]]) {
      my ($criterion, $counts) = @$case;
      my @args = ($counts, $criterion, "a.pl");
      ok !eval { Devel::Cover::DB::_check_counts(@args); 1 },
        "the $criterion count $name is refused";
      is $@, "Devel::Cover: bad $criterion count for a.pl in the database\n",
        "the error for $name names the criterion and the file";
    }
  }
  my @later = (
    ["count 1 of entry 2", branch    => [[1, 0], ["<b>", 0]]],
    ["count 2 of entry 2", branch    => [undef,  [1,     "<b>"]]],
    ["count 3 of entry 1", condition => [[1, 0, "<b>"]]],
    ["count 3 of entry 2", condition => [[1, 0, 2], [1, 0, "<b>"]]],
    ["count 4 of entry 1", condition => [[1, 0, 2, "<b>"]]],
    ["entry 2",            pod       => [1, "<b>"]],
    ["a non-ASCII digit",  statement => [1, "\x{663}"]],
  );
  for my $case (@later) {
    my ($where, $criterion, $counts) = @$case;
    my @args = ($counts, $criterion, "a.pl");
    ok !eval { Devel::Cover::DB::_check_counts(@args); 1 },
      "a bad $criterion count as $where is refused";
    is $@, "Devel::Cover: bad $criterion count for a.pl in the database\n",
      "the error for $where names the criterion and the file";
  }
  for my $case ([statement => {}], [statement => "3"], [branch => [1, 0]]) {
    my ($criterion, $counts) = @$case;
    my @args = ($counts, $criterion, "a.pl");
    ok !eval { Devel::Cover::DB::_check_counts(@args); 1 },
      "$criterion counts of the wrong form are refused";
    is $@, "Devel::Cover: bad $criterion count for a.pl in the database\n",
      "the error names the criterion and the file";
  }
}

sub test_check_vector_counts () {
  my @good = (
    ["an undefined value",    undef],
    ["an empty array",        []],
    ["an empty entry",        [{}]],
    ["an undefined entry",    [undef, { "0|1" => 1 }]],
    ["digits and undef",      [{ "0|0" => 0, "0|1" => "12", "1|X" => undef }]],
    ["a count of 2**31",      [{ "0|1" => 2_147_483_648 }]],
    ["the largest 64-bit IV", [{ "0|1" => "9223372036854775807" }]],
  );
  for my $case (@good) {
    my ($what, $vectors) = @$case;
    ok eval { Devel::Cover::DB::_check_vector_counts($vectors, "a.pl"); 1 },
      "$what is accepted"
      or diag $@;
  }
  my $error = "Devel::Cover: bad MC/DC vector count for a.pl in the database\n";
  for my $value (@Bad) {
    my $name    = ref $value || "'$value'" =~ s/\n/\\n/r;
    my $vectors = [{ "0|1" => $value }];
    ok !eval { Devel::Cover::DB::_check_vector_counts($vectors, "a.pl"); 1 },
      "the vector count $name is refused";
    is $@, $error, "the error for the vector count $name names the file";
  }
  my @refused = (
    ["a bad count in entry 2",        [{ "0|1" => 1 }, { "0|1" => "<b>" }]],
    ["a bad count after undef",       [undef,          { "0|1" => "<b>" }]],
    ["a bad count beside a good one", [{ "0|0" => 1, "0|1" => "<b>" }]],
    ["a hash of vectors",             {}],
    ["a string of vectors",           "3"],
    ["an entry that is an array",     [[1]]],
    ["an entry that is a string",     ["<b>"]],
    ["a non-ASCII digit",             [{ "0|1" => "\x{663}" }]],
  );
  for my $case (@refused) {
    my ($what, $vectors) = @$case;
    ok !eval { Devel::Cover::DB::_check_vector_counts($vectors, "a.pl"); 1 },
      "$what is refused";
    is $@, $error, "the error for $what names the file";
  }
}

sub test_bad_complexity () {
  my @good
    = Devel::Cover::DB::_cc_entries({ 3 => { pick => [2, undef, "4"] } }, {});
  is_deeply [map $_->{cc}, @good], [2, "4"],
    "an integer and a string of digits are accepted";
  for my $value ("<b>", "3<b>", "-1", "1.5", "3\n", "", [1], {}) {
    my $name = ref $value || "'$value'" =~ s/\n/\\n/r;
    my $cc   = { 3 => { pick => [$value] } };
    ok !eval { Devel::Cover::DB::_cc_entries($cc, {}); 1 },
      "the complexity $name is refused";
    is $@, "Devel::Cover: bad complexity for sub pick in the database\n",
      "the error for $name names the sub";
  }
  my $later = { 3 => { pick => [2, "<b>"] } };
  ok !eval { Devel::Cover::DB::_cc_entries($later, {}); 1 },
    "a bad complexity after a good one is refused";
  is $@, "Devel::Cover: bad complexity for sub pick in the database\n",
    "the error for the second complexity names the sub";
  my $digit = { 3 => { pick => ["\x{663}"] } };
  ok !eval { Devel::Cover::DB::_cc_entries($digit, {}); 1 },
    "a complexity that is a non-ASCII digit is refused";
  is $@, "Devel::Cover: bad complexity for sub pick in the database\n",
    "the error for a non-ASCII digit names the sub";

  my $report = eval { require HTML::Entities; 1 } ? "html_crisp" : "text";
  my ($tmpdir, $db) = build_db;
  set_complexity($db, "3<b>");
  my $outdir = File::Spec->catdir($tmpdir, "out");
  my ($out, $exit)
    = run_cover("--report", $report, "--outputdir", $outdir, "--silent", $db);
  isnt $exit, 0, "cover fails on a bad complexity";
  like $out, qr/bad complexity for sub \w+ in the database/,
    "cover names the sub";
  is scalar(() = bsd_glob("$outdir/*.html")), 0, "cover doesn't write a page";
}

sub main () {
  test_good_database;
  test_cover_dies;
  test_second_run;
  test_cover_command;
  test_check_counts;
  test_check_vector_counts;
  test_bad_complexity;
  done_testing;
}

main;
