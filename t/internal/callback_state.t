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

sub main () {
  test_each(@$_) for @Modes;
  done_testing;
}

main;
