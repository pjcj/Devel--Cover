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

use Config     qw( %Config );
use Cwd        qw( getcwd );
use File::Spec ();
use File::Temp qw( tempdir );
use Test::More import => [qw( diag done_testing is )];

my $Root  = getcwd;
my $Lib   = File::Spec->rel2abs("blib/lib");
my $Arch  = File::Spec->rel2abs("blib/arch");
my @Modes = (["replaced ops", ""], ["replace_ops 0", ",-replace_ops,0"]);

sub write_file ($path, $content) {
  open my $fh, ">", $path or die "Cannot write $path: $!";
  print $fh $content;
  close $fh or die "Cannot close $path: $!";
}

sub new_dir () {
  my $dir = tempdir(CLEANUP => 1);
  my $lib = File::Spec->catdir($dir, "lib");
  mkdir $lib or die "Cannot mkdir $lib: $!";
  write_file(
    File::Spec->catfile($lib, "Lazy.pm"),
    "package Lazy; sub check { 1 } 1;\n",
  );
  $dir
}

sub run_perl ($dir, @words) {
  my $cmd = join " ", map(qq("$_"), $^X, @words), "<", File::Spec->devnull,
    "2>&1";
  local %ENV = %ENV;
  delete @ENV{qw( DEVEL_COVER_SELF DEVEL_COVER_OPTIONS )};
  chdir $dir or die "Cannot chdir $dir: $!";
  my $out    = `$cmd`;
  my $status = $?;
  chdir $Root or die "Cannot chdir $Root: $!";
  ($out, $status)
}

sub cover_switch ($options) {
  "-MDevel::Cover=-db,cover_db,-silent,1$options"
}

sub run_covered ($dir, $options, @args) {
  run_perl($dir, "-I$Lib", "-I$Arch", cover_switch($options), @args)
}

sub test_each ($label, $options) {
  my $progs = {
    hash => <<'PERL',
use lib "lib";
my %h = map { $_ => 1 } qw( a b c d e );
my $n = 0;
while (my ($k) = each %h) {
  last if ++$n > 20;
  require Lazy if $n == 3;
}
print "$n\n";
PERL
    hashref => <<'PERL',
use lib "lib";
my $h = { map { $_ => 1 } qw( a b c d e ) };
my $n = 0;
while (my ($k) = each %$h) {
  last if ++$n > 20;
  require Lazy if $n == 3;
}
print "$n\n";
PERL
  };
  for my $name (sort keys %$progs) {
    my $dir = new_dir;
    write_file(File::Spec->catfile($dir, "prog.pl"), $progs->{$name});
    my ($out, $status) = run_covered($dir, $options, "prog.pl");
    is $status, 0,     "$label: each over $name exits 0" or diag $out;
    is $out,    "5\n", "$label: each over $name visits every key once";
  }
}

sub test_read_loop ($label, $options) {
  my $dir = new_dir;
  write_file(File::Spec->catfile($dir, "a.txt"),   "one\ntwo\nthree\nfour\n");
  write_file(File::Spec->catfile($dir, "b.txt"),   "x\ny\n");
  write_file(File::Spec->catfile($dir, "prog.pl"), <<'PERL');
use lib "lib";
while (<>) {
  require Lazy if /two/;
  print "$ARGV:$.: $_";
} continue {
  close ARGV if eof;
}
PERL
  my ($out, $status) = run_covered($dir, $options, "prog.pl", "a.txt", "b.txt");
  is $status, 0,      "$label: read loop exits 0" or diag $out;
  is $out,    <<TEXT, "$label: read loop keeps every line and its number";
a.txt:1: one
a.txt:2: two
a.txt:3: three
a.txt:4: four
b.txt:1: x
b.txt:2: y
TEXT
}

sub test_line_number ($label, $options) {
  my $dir = new_dir;
  write_file(File::Spec->catfile($dir, "data.txt"), "one\ntwo\nthree\n");
  write_file(File::Spec->catfile($dir, "prog.pl"),  <<'PERL');
use lib "lib";
$SIG{__WARN__} = sub { print "warn: $_[0]" };
open my $in, "<", "data.txt" or die "Cannot read data.txt: $!";
my $line = <$in>;
$line = <$in>;
require Lazy;
my $at_end = eof;
print "line: $.\n";
print "eof: ", ($at_end ? 1 : 0), "\n";
warn "w";
PERL
  my ($out, $status) = run_covered($dir, $options, "prog.pl");
  is $status, 0,        "$label: line number program exits 0" or diag $out;
  is $out,    <<'TEXT', "$label: load keeps the last-read handle";
line: 2
eof: 0
warn: w at prog.pl line 10, <$in> line 2.
TEXT
}

sub test_errno ($label, $options) {
  my $dir = new_dir;
  my ($out, $status) = run_covered($dir, $options, "-e", 'die qq(boom\n)');
  is $status, 255 << 8, "$label: die in -e exits 255" or diag $out;
  is $out,    "boom\n", "$label: die in -e prints its message";

  write_file(File::Spec->catfile($dir, "prog.pl"), qq(die "boom\\n";\n));
  write_file(File::Spec->catfile($dir, "lib", "Hide.pm"), <<'PERL');
package Hide;
unshift @INC,
  sub { die "hidden\n" if $_[1] eq "CPAN/DistnameInfo.pm"; return };
1;
PERL
  ($out, $status) = run_perl(
    $dir, "-I$Lib", "-I$Arch", "-Ilib",
    "-MHide", cover_switch($options), "prog.pl",
  );
  is $status, 255 << 8, "$label: die in a file exits 255" or diag $out;
  is $out,    "boom\n", "$label: die in a file prints its message";

  write_file(File::Spec->catfile($dir, "lib", "HidePod.pm"), <<'PERL');
package HidePod;
unshift @INC, sub {
  return unless $_[1] =~ m{^Pod/Coverage};
  $! = 2;
  die "Can't locate $_[1] in \@INC (hidden)\n";
};
1;
PERL
  ($out, $status) = run_perl(
    $dir,        "-I$Lib",
    "-I$Arch",   "-Ilib",
    "-MHidePod", cover_switch($options),
    "-e",        'die qq(boom\n)',
  );
  is $status, 255 << 8, "$label: die with no Pod::Coverage exits 255"
    or diag $out;
  is $out, "boom\n", "$label: die with no Pod::Coverage prints its message";

  my $old = $ENV{PERL5LIB};
  local $ENV{PERL5LIB} = join $Config{path_sep}, "$dir/nosuch",
    defined $old && length $old ? $old : ();
  ($out, $status) = run_covered($dir, $options, "-e", 'die qq(boom\n)');
  is $status, 255 << 8, "$label: die with a missing lib exits 255" or diag $out;
  is $out,    "boom\n", "$label: die with a missing lib prints its message";
}

sub test_errno_autosplit ($label, $options) {
  my $dir = new_dir;
  write_file(File::Spec->catfile($dir, "prog.pl"), <<'PERL');
f();
$! = 0;
f();
print $! + 0, "\n";
#line 1 "blib/lib/Nosuch.pm (autosplit into blib/lib/auto/Nosuch/f.al)"
sub f { 1 }
PERL
  my ($out, $status) = run_covered($dir, $options, "prog.pl");
  is $status, 0,     "$label: autosplit sub program exits 0" or diag $out;
  is $out,    "0\n", "$label: autosplit sub keeps the error number";
}

sub test_stat ($label, $options) {
  my $progs = {
    dir => [<<'PERL', "dir\n"],
use lib "lib";
stat "adir";
require Lazy;
my $is_dir = -d _;
print $is_dir ? "dir\n" : "not dir\n";
PERL
    link => [<<'PERL', "not link\n"],
use lib "lib";
lstat "adir";
require Lazy;
my $is_link = -l _;
print $is_link ? "link\n" : "not link\n";
PERL
    missing => [<<'PERL', "missing\n"],
use lib "lib";
stat "nosuch";
require Lazy;
my $exists = -e _;
print $exists ? "exists\n" : "missing\n";
PERL
    handle => [<<'PERL', "binary\n"],
use lib "lib";
open my $fh, "<", "bin.dat" or die "Cannot read bin.dat: $!";
stat $fh;
require Lazy;
my $is_binary = -B _;
print $is_binary ? "binary\n" : "not binary\n";
PERL
    name => [<<'PERL', "binary\n"],
use lib "lib";
stat "bin.dat";
require Lazy;
my $is_binary = -B _;
print $is_binary ? "binary\n" : "not binary\n";
PERL
    eval => [<<'PERL', "missing\n"],
stat "nosuch";
eval qq{\n#line 1 "adir"\n1;\n};
my $exists = -e _;
print $exists ? "exists\n" : "missing\n";
PERL
  };
  for my $name (sort keys %$progs) {
    my ($prog, $want) = $progs->{$name}->@*;
    my $dir  = new_dir;
    my $adir = File::Spec->catdir($dir, "adir");
    mkdir $adir or die "Cannot mkdir $adir: $!";
    write_file(File::Spec->catfile($dir, "bin.dat"), "\0" x 512);
    write_file(File::Spec->catfile($dir, "prog.pl"), $prog);
    my ($out, $status) = run_covered($dir, $options, "prog.pl");
    is $status, 0,     "$label: stat $name program exits 0" or diag $out;
    is $out,    $want, "$label: stat $name program keeps the stat buffer";
  }
}

sub main () {
  for my $mode (@Modes) {
    test_each(@$mode);
    test_read_loop(@$mode);
    test_line_number(@$mode);
    test_errno(@$mode);
    test_errno_autosplit(@$mode);
    test_stat(@$mode);
  }
  done_testing;
}

main;
