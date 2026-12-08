# Copyright 2001-2026, Paul Johnson (paul@pjcj.net)

# This software is free.  It is licensed under the same terms as Perl itself.

# The latest version of this software should be available from my homepage:
# https://pjcj.net

package Devel::Cover::DB;

use 5.20.0;
use warnings;
use feature qw( postderef signatures );
no warnings qw( experimental::postderef experimental::signatures );

# VERSION

use Devel::Cover::Criterion ();
use Devel::Cover::DB::File  ();
use Devel::Cover::DB::IO    ();
use Devel::Cover::Log       qw( dcinfo dcwarn );

use Carp         qw( carp croak );
use Cwd          ();
use Fcntl        qw( LOCK_EX LOCK_NB LOCK_UN );
use File::Find   qw( find );
use File::Path   qw( rmtree );
use File::Spec   ();
use List::Util   qw( any );
use Scalar::Util qw( blessed reftype );

my $Has_term_size = eval { require Term::Size };

my $DB = "cover.15";  # Version of the database

our $File_level_name = "{file-level code}";

@Devel::Cover::DB::Criteria = Devel::Cover::Criterion->criterion_names;
@Devel::Cover::DB::Criteria_short
  = map Devel::Cover::Criterion->criterion_class($_)->shortname,
  @Devel::Cover::DB::Criteria;
$Devel::Cover::DB::Ignore_filenames = qr/   # Used by Devel::Cover
  # Moose
  (?:
    (?:
      reader | writer | constructor | destructor | accessor |
      predicate | clearer | native \s delegation \s method |
      # Template Toolkit
      Parser\.yp
    )
    \s .* \s
    (?: \( defined \s at \s .* \s line \s \d+ \) | defined \s at )
  )
  | # Moose
  (?: generated \s method \s \( unknown \s origin \) )
  | # Mouse
  (?: (?: rw-accessor | ro-accessor ) \s for )
  | # Template Toolkit
  (?: Parser\.yp )
  | # perl generated
  (?: \/loader\/0x )
/x;

sub new ($class, %o) {
  my $self = {
    criteria       => \@Devel::Cover::DB::Criteria,
    criteria_short => \@Devel::Cover::DB::Criteria_short,
    runs           => {},
    files          => [],
    collected      => {},
    %o,
  };

  $self->{all_criteria}         = [$self->{criteria}->@*,       "total"];
  $self->{all_criteria_short}   = [$self->{criteria_short}->@*, "total"];
  $self->{base}               ||= $self->{db};
  bless $self, $class;

  if (defined $self->{db}) {
    $self->validate_db;
    my $file = "$self->{db}/$DB";
    $self->read($file) if -e $file;
  }

  $self
}

sub criteria           ($self) { $self->{criteria}->@* }
sub criteria_short     ($self) { $self->{criteria_short}->@* }
sub all_criteria       ($self) { $self->{all_criteria}->@* }
sub all_criteria_short ($self) { $self->{all_criteria_short}->@* }
sub files              ($self) { $self->{files}->@* }

sub read ($self, $file) {
  my $io      = Devel::Cover::DB::IO->new(loose_perms => $self->{loose_perms});
  my $refusal = $io->refusal($file);
  # a refused file is valid, so writing over it would lose data
  die $refusal if defined $refusal;
  my $db = eval { $io->read($file) };
  if ($@ || !$db) {
    chomp(my $err = $@);
    # an unreadable file may hold data, so writing over it would lose it
    die "Devel::Cover: cannot read database file $file: "
      . ($err || "no data") . "\n";
  }
  delete $self->{_digest_index};
  $self->{runs}  = $db->{runs}  // {};
  $self->{files} = $db->{files} // [];
  $self
}

sub write ($self, $db = undef) {
  $self->{db} = $db if defined $db;

  croak "No db specified" unless length $self->{db};
  unless (mkdir $self->{db}) {
    croak "Can't mkdir $self->{db}: $!\n" unless -d $self->{db};
  }
  chmod 0777, $self->{db} if $self->{loose_perms};
  $self->validate_db;

  my $data = { runs => $self->{runs}, files => $self->{files} };
  my $io   = Devel::Cover::DB::IO->new(loose_perms => $self->{loose_perms});
  $io->write($data, "$self->{db}/$DB");
  $self->{structure}->write($self->{base}) if $self->{structure};
  $self
}

sub delete ($self, $db = undef) {
  $db         //= $self->{db} if ref $self;
  $db         //= "";
  $self->{db}   = $db if ref $self;
  croak "No db specified" unless length $db;

  return $self unless -d $db;

  my $dbo = ref $self ? $self : bless { db => $db }, $self;
  croak "Devel::Cover: $db is not a coverage database - not deleting"
    unless $dbo->is_valid;

  # TODO - just delete the directory?
  opendir my $dir, $db or die "Can't opendir $db: $!";
  my @files = map "$db/$_", map /(.*)/ && $1, grep !/^\.\.?/, readdir $dir;
  closedir $dir or die "Can't closedir $db: $!";
  rmtree(\@files) if @files;

  $self
}

sub clean ($self) {
  # remove lock files nobody currently holds
  my $rm_lock = sub {
    return unless /\.lock$/;
    open my $fh, "+<", $_ or return;
    # Windows can't unlink an open file, so end the probe before unlinking
    my $free = flock $fh, LOCK_EX | LOCK_NB;
    close $fh or dcinfo "Can't close lock file $_: $!";
    return unless $free;
    unlink or dcinfo "Can't unlink lock file $_: $!";
  };
  find($rm_lock, $self->{db});
}

sub _lock_db ($self) {
  my $lock = "$self->{db}/merge.lock";
  open my $fh, "+>>", $lock or die "Can't open $lock: $!\n";
  # another user may own the lock and have set the mode already
  chmod 0666, $lock if $self->{loose_perms};
  flock $fh, LOCK_EX or die "Can't lock $lock: $!\n";
  $fh
}

# remove runs the db already holds and merge the rest from where they are
sub _runs_to_merge ($self, $db, $entries) {
  my (@stale, %runs);
  for my $entry (grep { !/^\./ || /^\.merged\./ } @$entries) {
    (my $name = $entry) =~ s|^\.merged\.\d+\.||;
    if (exists $self->{runs}{$name}) {
      push @stale, "$db/runs/$entry";
    } else {
      $runs{$name} = "$db/runs/$entry";
    }
  }
  rmtree(\@stale) if @stale;
  %runs
}

sub _source_has_digest ($file, $digest) {
  return 0 unless -f $file;
  # loaded late so that a covered process does not load it at startup
  require Digest::MD5;
  open my $fh, "<", $file or return 0;
  binmode $fh;
  my $md5 = Digest::MD5->new->addfile($fh)->hexdigest;
  close $fh or dcinfo "Can't close $file after MD5 digest: $!";
  $md5 eq $digest
}

sub _delete_stale_structure ($self) {
  my $stale = delete $self->{stale_digests} or return;
  my %held  = map { $_ => 1 } map keys %$_, values $self->_digest_index->%*;
  for my $digest (sort keys %$stale) {
    next if $held{$digest};
    next if any { _source_has_digest($_, $digest) } keys $stale->{$digest}->%*;
    my $file = "$self->{base}/structure/$digest";
    next unless -e $file;
    unlink $file or dcinfo "can't delete $file: $!";
  }
}

sub merge_runs ($self) {
  my $db = $self->{db};
  return $self unless length $db;
  return $self unless -d "$db/runs";

  # the lock file itself is swept later by clean
  my $lock_fh = $self->_lock_db;

  # another process may have merged and written since we were constructed
  my $file = "$db/$DB";
  $self->read($file) if -e $file;

  opendir my $dir, "$db/runs" or return $self;
  my @entries = grep { $_ ne "." && $_ ne ".." } readdir $dir;
  closedir $dir or die "Can't closedir $db/runs: $!";

  my %runs = $self->_runs_to_merge($db, \@entries);

  # a run still being written has its directory but no $DB yet
  my @runs = grep -e "$runs{$_}/$DB", sort keys %runs;

  $self->{changed_files} = {};

  # The ordering is important here.  The runs need to be merged in the order
  # they were created.  Run names use microsecond timestamps so lexicographic
  # sorting matches chronological order.

  # read every run first, so a failed read leaves this object unchanged
  my @from = map Devel::Cover::DB->new(base => $self->{base}, db => $runs{$_}),
    @runs;
  $self->merge($_) for @from;

  if (@runs) {
    my @aside;
    for my $name (@runs) {
      my $run = $runs{$name};
      # a run set aside by an earlier merge keeps its name
      my $to = $run eq "$db/runs/$name" ? "$db/runs/.merged.$$.$name" : $run;
      if ($run eq $to || rename $run, $to) {
        push @aside, $to;
      } else {
        dcwarn "Can't rename $run to $to: $!";
        push @aside, $run;
      }
    }
    $self->write($db);
    my $err;
    rmtree(@aside, { error => \$err });
    dcwarn "Can't remove merged runs: " . join ", ",
      map { join ": ", %$_ } @$err
      if $err && @$err;
  }

  $self->_delete_stale_structure;

  $self->clean;

  flock $lock_fh, LOCK_UN or dcinfo "Can't unlock $db/merge.lock: $!";
  close $lock_fh or dcinfo "Can't close $db/merge.lock: $!";

  $self
}

sub validate_db ($self) {
  # Check validity of the db.  It is valid if the $DB file is there, or if it
  # is not there but the db directory is empty, or if there is no db directory.
  # die if the db is invalid.

  # just warn for now
  dcinfo "$self->{db} is an invalid database" unless $self->is_valid;

  $self
}

sub exists ($self) { -d $self->{db} }

sub is_valid ($self) {
  return 1 if !-e $self->{db};
  return 1 if -e "$self->{db}/$DB";
  opendir my $dir, $self->{db} or return 0;
  my $ignore = join "|", map quotemeta,
    qw( runs structure digests .AppleDouble );
  for my $file (readdir $dir) {
    next if $file eq "." || $file eq "..";
    next
      if $file =~ /^(?:$ignore)$|\.lock$|^(?:$ignore|cover\.\d+)\.tmp\.\d+$/
      && -e "$self->{db}/$file";
    dcwarn "found $file in $self->{db}";
    return 0;
  }
  closedir $dir
}

sub collected ($self) {
  $self->cover;
  sort keys $self->{collected}->%*
}

sub _index_digests ($index, $runs) {
  for my $name (keys %$runs) {
    my $run     = $runs->{$name}  or next;
    my $digests = $run->{digests} or next;
    for my $file (keys %$digests) {
      my $digest = $digests->{$file} or next;
      $index->{$file}{$digest}{$name} = 1;
    }
  }
  $index
}

sub _digest_index ($self) {
  $self->{_digest_index} //= _index_digests({}, $self->{runs})
}

sub _delete_changed_file ($self, $file, $digest) {
  my $stored = $self->_digest_index->{$file} or return;
  for my $old (grep $_ ne $digest, keys %$stored) {
    for my $name (keys $stored->{$old}->%*) {
      my $run = $self->{runs}{$name} or next;
      dcinfo "Deleting old coverage for changed file $file";
      $self->{stale_digests}{$old}{$file} = 1;
      delete $run->{$_}{$file} for qw( digests count vec );
      $self->{changed_files}{$file}++;
    }
    delete $stored->{$old};
  }
}

sub merge ($self, $from) {
  for my $fname (sort keys $from->{runs}->%*) {
    my $digests = $from->{runs}{$fname}{digests} or next;
    for my $file (sort keys %$digests) {
      my $digest = $digests->{$file} or next;
      $self->_delete_changed_file($file, $digest);
    }
  }

  _index_digests($self->_digest_index, $from->{runs});
  _merge_hash($self->{runs},      $from->{runs});
  _merge_hash($self->{collected}, $from->{collected});

  # TODO - determine whether, when the database gets big, it's quicker to
  # merge into what's already there.  Instead of the previous two lines we
  # would have these:

  # _merge_hash($from->{runs},      $self->{runs});
  # _merge_hash($from->{collected}, $self->{collected});
  # for (keys %$self) {
  # $from->{$_} = $self->{$_} unless $_ eq "runs" || $_ eq "collected";
  # }
  # $_[0] = $from;
}

sub _merge_hash ($into, $from, $noadd = 0) {
  return unless $from;
  for my $fkey (keys %$from) {
    my $fval = $from->{$fkey};

    if (defined $into->{$fkey} && (reftype($into->{$fkey}) // "") eq "ARRAY") {
      _merge_array($into->{$fkey}, $fval, $noadd);
    } elsif (defined $fval && (reftype($fval) // "") eq "HASH") {
      if (defined $into->{$fkey} && (reftype($into->{$fkey}) // "") eq "HASH") {
        _merge_hash($into->{$fkey}, $fval, $noadd);
      } else {
        $into->{$fkey} = $fval;
      }
    } else {
      # A scalar (or a blessed scalar).  We know there is no into array, or we
      # would have just merged with it.
      $into->{$fkey} = $fval;
    }
  }
}

sub _merge_array ($into, $from, $noadd = 0) {
  for my $i (@$into) {
    my $f  = shift @$from;
    my $it = reftype($i) // "";
    my $ft = reftype($f) // "";
    if ($it eq "ARRAY" || !defined $i && $ft eq "ARRAY") {
      _merge_array($i, $f || [], $noadd);
    } elsif ($it eq "HASH" || !defined $i && $ft eq "HASH") {
      _merge_hash($i, $f || {}, $noadd);
    } elsif ($it eq "SCALAR" || !defined $i && $ft eq "SCALAR") {
      $$i += $$f;
    } else {
      if (defined $f) {
        $i ||= 0;
        if (!$noadd && $f =~ /^\d+$/ && $i =~ /^\d+$/) {
          $i += $f;
        } elsif ($i ne $f) {
          dcwarn "<$i> does not match <$f> - using latter value";
          $i = $f;
        }
      }
    }
  }
  push @$into, @$from;
}

sub summary ($self, $file, $criterion = undef, $part = undef) {
  my $f = $self->{summary}{$file};
  return $f unless $f && defined $criterion;
  my $c = $f->{$criterion};
  $c && defined $part ? $c->{$part} : $c
}

sub dir_summary ($self, $dir, $criterion = undef) {
  my $d = $self->{dir_summary}{$dir};
  return $d unless $d && defined $criterion;
  $d->{$criterion}
}

sub scar_sub_lookup ($self, $file) {
  my $scar = $self->summary($file, "scar") or return {};
  my $subs = $scar->{subs}                 or return {};
  my %lookup;
  push $lookup{"$_->{line}\0$_->{name}"}->@*, $_ for @$subs;
  \%lookup
}

sub _sub_coverage ($file_obj, $start, $end, $skip = []) {
  my %skip  = map { $_ => 1 } map $_->[0] .. $_->[1], @$skip;
  my @lines = grep !$skip{$_}, $start .. $end;
  my ($covered, $total) = (0, 0);
  for my $name (qw( statement branch condition )) {
    my $crit = $file_obj->{$name} or next;
    for my $line (@lines) {
      my $loc = $crit->{$line} or next;
      for my $obj (@$loc) {
        my $t = $obj->total;
        $total   += $t;
        $covered += $t - $obj->error;
      }
    }
  }
  $total ? 100 * $covered / $total : 100
}

sub _crap ($cc, $cov_pct) {
  $cc**2 * (1 - $cov_pct / 100)**3 + $cc
}

sub _scar ($crap) {
  $crap > 1 ? log($crap) * 10 : 0
}

sub _file_coverage ($s_file) {
  my ($covered, $total) = (0, 0);
  for my $name (qw( statement branch condition )) {
    my $c = $s_file->{$name} or next;
    $total   += $c->{total} || 0;
    $covered += ($c->{total} || 0) - ($c->{error} || 0);
  }
  $total ? 100 * $covered / $total : 100
}

sub _file_dir ($file) {
  my $dir = $file =~ s|/[^/]+$||r;
  $dir eq $file ? "" : $dir
}

sub _cc_entries ($cc_hash, $end_hash) {
  my @entries;
  for my $line (sort { $a <=> $b } keys %$cc_hash) {
    for my $sub_name (sort keys $cc_hash->{$line}->%*) {
      my $cc_arr  = $cc_hash->{$line}{$sub_name};
      my $end_arr = $end_hash->{$line}{$sub_name} // [];
      for my $scount (0 .. $#$cc_arr) {
        my $cc = $cc_arr->[$scount];
        next unless defined $cc;
        die "Devel::Cover: bad complexity for sub $sub_name in the database\n"
          if ref $cc || $cc !~ /\A[0-9]+\z/;
        push @entries, {
            name => $sub_name,
            line => $line,
            end  => $end_arr->[$scount] // $line,
            cc   => $cc,
          };
      }
    }
  }
  @entries
}

sub _file_cc_data ($file_obj, $cc_hash, $end_hash) {
  my ($max, $sum, $count) = (0, 0, 0);
  my @subs;

  my @entries = _cc_entries($cc_hash, $end_hash);
  my @ranges  = map [$_->{line}, $_->{end}],
    grep $_->{name} ne $File_level_name, @entries;
  for my $e (@entries) {
    my $cc         = $e->{cc};
    my $file_level = $e->{name} eq $File_level_name;
    $max  = $cc if $cc > $max;
    $sum += $cc;
    $count++;
    my $cov = _sub_coverage(
      $file_obj, $e->{line}, $e->{end}, $file_level ? \@ranges : []
    );
    my $crap = _crap($cc, $cov);
    push @subs, {
        name => $e->{name},
        line => $e->{line} + 0,
        cc   => $cc,
        cov  => $cov,
        crap => $crap,
        scar => _scar($crap),
        ($file_level ? (file_level => 1) : ()),
      };
  }

  return unless $count;
  { max => $max, sum => $sum, count => $count, subs => \@subs }
}

sub _summarise_dir_complexity ($self, $s, $dir_files, $dir_stats) {
  my $ds_hash = $self->{dir_summary} = {};
  for my $dir (keys %$dir_files) {
    my $d = $ds_hash->{$dir} = {};
    my %criteria;
    for my $f ($dir_files->{$dir}->@*) {
      my $fs = $s->{$f} or next;
      $criteria{$_}++ for keys %$fs;
    }
    delete @criteria{qw( complexity scar time )};
    for my $criterion (sort keys %criteria) {
      my ($covered, $total, $error) = (0, 0, 0);
      for my $f ($dir_files->{$dir}->@*) {
        my $c = $s->{$f}{$criterion} or next;
        $covered += $c->{covered} || 0;
        $total   += $c->{total}   || 0;
        $error   += $c->{error}   || 0;
      }
      $d->{$criterion} = {
        covered    => $covered,
        total      => $total,
        error      => $error,
        percentage => $total ? 100 - $error * 100 / $total : 100,
      };
    }

    my $ds = $dir_stats->{$dir};
    if ($ds && $ds->{cc_count}) {
      my $dir_crap = $ds->{wcrap_sum} / $ds->{cc_sum};
      $d->{scar} = {
        file_cc   => $ds->{cc_sum} - $ds->{cc_count} + 1,
        file_cov  => _file_coverage($d),
        file_crap => $dir_crap,
        file_scar => _scar($dir_crap),
      };
    }
  }
}

sub _uncompiled_cc_data ($sub_data) {
  my ($max, $sum, $count) = (0, 0, 0);
  my @subs;
  for my $sd (@$sub_data) {
    my $cc   = $sd->{cc};
    my $cov  = 0;
    my $crap = _crap($cc, $cov);
    $max  = $cc if $cc > $max;
    $sum += $cc;
    $count++;
    push @subs, {
        name => $sd->{name},
        line => $sd->{line} + 0,
        cc   => $cc,
        cov  => $cov,
        crap => $crap,
        scar => _scar($crap),
      };
  }

  return unless $count;
  { max => $max, sum => $sum, count => $count, subs => \@subs }
}

sub _compiled_cc_data ($self, $st, $file_obj) {
  my $digest   = $file_obj->{meta}{digest}    or return;
  my $cc_hash  = $st->get_complexity($digest) or return;
  my $end_hash = $st->get_end_lines($digest) || {};
  _file_cc_data($file_obj, $cc_hash, $end_hash)
}

sub _record_file_complexity ($s, $file, $d, $dir_stats, $totals) {
  my $count = $d->{count};
  $s->{$file}{complexity}
    = { max => $d->{max}, mean => $d->{sum} / $count, count => $count };
  my $wcrap_sum = 0;
  $wcrap_sum += $_->{cc} * $_->{crap} for $d->{subs}->@*;
  my $file_crap = $wcrap_sum / $d->{sum};
  $s->{$file}{scar} = {
    count     => $count,
    subs      => $d->{subs},
    file_cc   => $d->{sum} - $count + 1,
    file_cov  => _file_coverage($s->{$file}),
    file_crap => $file_crap,
    file_scar => _scar($file_crap),
  };

  my $ds = $dir_stats->{ _file_dir($file) }
    ||= { cc_sum => 0, cc_count => 0, wcrap_sum => 0 };
  $ds->{cc_sum}    += $d->{sum};
  $ds->{cc_count}  += $count;
  $ds->{wcrap_sum} += $wcrap_sum;

  $totals->{max}        = $d->{max} if $d->{max} > $totals->{max};
  $totals->{sum}       += $d->{sum};
  $totals->{count}     += $count;
  $totals->{wcrap_sum} += $wcrap_sum;
}

sub _record_total_complexity ($s, $totals) {
  return unless $totals->{count};
  $s->{Total}{complexity} = {
    max   => $totals->{max},
    mean  => $totals->{sum} / $totals->{count},
    count => $totals->{count},
  };
  my $crap = $totals->{wcrap_sum} / $totals->{sum};
  $s->{Total}{scar} = {
    file_cc   => $totals->{sum} - $totals->{count} + 1,
    file_cov  => _file_coverage($s->{Total}),
    file_crap => $crap,
    file_scar => _scar($crap),
  };
}

sub summarise_complexity ($self, $s, $files) {
  my $st     = $self->{_structure};
  my %totals = (max => 0, sum => 0, count => 0, wcrap_sum => 0);
  my %dir_stats;
  my %dir_files;

  for my $file (@$files) {
    push $dir_files{ _file_dir($file) }->@*, $file;
  }

  for my $file (@$files) {
    my $file_obj = $self->cover->get($file);
    my $d
      = $file_obj->{meta}{uncompiled}
      ? _uncompiled_cc_data($file_obj->{meta}{subs} || [])
      : $st ? _compiled_cc_data($self, $st, $file_obj)
      :       undef;
    _record_file_complexity($s, $file, $d, \%dir_stats, \%totals) if $d;
  }

  _record_total_complexity($s, \%totals);
  $self->_summarise_dir_complexity($s, \%dir_files, \%dir_stats);
}

sub calculate_summary ($self, %options) {
  return if exists $self->{summary} && !$options{force};
  my $s = $self->{summary} = {};

  my @files = $self->cover->items;
  if (my $files = delete $options{files}) {
    my %required_files = map { $_ => 1 } @$files;
    @files = grep $required_files{$_}, @files;
  }

  for my $file (@files) {
    $self->cover->get($file)->calculate_summary($self, $file, \%options);
  }

  for my $file (@files) {
    $self->cover->get($file)->calculate_percentage($self, $s->{$file});
  }

  my $t = $self->{summary}{Total};
  for my $criterion ($self->criteria) {
    next unless exists $t->{$criterion};
    my $c = "Devel::Cover::\u$criterion";
    $c->calculate_percentage($self, $t->{$criterion});
  }
  Devel::Cover::Criterion->calculate_percentage($self, $t->{total});

  $self->summarise_complexity($s, \@files);
}

sub file_summary ($self, $files, %options) {
  my $existed = exists $self->{summary};
  my $saved   = $self->{summary};
  $self->calculate_summary(%options, files => $files, force => 1);
  my $summary = $self->{summary};
  if ($existed) { $self->{summary} = $saved }
  else          { delete $self->{summary} }
  $summary
}

sub trimmed_file ($f, $len) {
  substr $f, 0, 3 - $len, "..." if $len > 3 && length $f > $len;
  $f
}

sub _format_summary_pct ($options, $part, $criterion) {
  return "n/a" unless $options->{$criterion} && exists $part->{$criterion};
  my $x = sprintf "%5.2f", $part->{$criterion}{percentage};
  chop $x;
  $x
}

sub _format_summary_scar ($self, $file, $part, $have_ppi) {
  my $scar = $part->{scar};
  if ($scar) {
    my $v = $scar->{file_scar};
    return sprintf "%5.1f", $v if defined $v;
  }
  return "n/a" if $file eq "Total";
  my $uncompiled = $self->cover->file($file)->{meta}{uncompiled};
  $uncompiled && !$have_ppi ? "-" : "n/a"
}

my $Min_file_width = 12;

sub _term_width () {
  !$ENV{DEVEL_COVER_TEST_SUITE} && $Has_term_size && -t STDOUT
    ? (Term::Size::chars(\*STDOUT))[0]
    : 80
}

sub _file_width ($width, $nc, $max) {
  my $fw = $width - $nc * 7 - 3;
  $fw = $Min_file_width if $fw < $Min_file_width;
  $fw = $max            if $max < $fw;
  $fw
}

sub print_summary ($self, $files = undef, $criteria = undef, $opts = {}) {
  my %crit    = map { $_ => 1 } $self->collected;
  my %options = $criteria ? map { $_ => 1 } grep $crit{$_}, @$criteria : %crit;
  $options{total} = 1 if keys %options;

  my $n = keys %options;

  $options{files} = $files if $files && @$files;
  $self->calculate_summary(%options, %$opts);

  my $have_ppi = eval { require PPI; 1 };

  my $s     = $self->{summary};
  my @files = (grep($_ ne "Total", sort keys %$s), "Total");
  my $max   = 5;
  require Devel::Cover::Path;
  my ($prefix, $short) = Devel::Cover::Path::common_prefix(@files);

  for (@files) { $max = length $short->{$_} if length $short->{$_} > $max }

  my $nc = $n + 1;                              # criterion columns plus scar
  my $fw = _file_width(_term_width, $nc, $max);

  no warnings "uninitialized";
  my $fmt = "%-${fw}s" . " %6s" x $nc . "\n";

  printf STDOUT "\nCommon prefix: %s\n\n", $prefix if $prefix;
  printf STDOUT $fmt,                      "-" x $fw, ("------") x $nc;
  printf STDOUT $fmt, "File", (
      map $self->{all_criteria_short}[$_],
      grep $options{ $self->{all_criteria}[$_] },
      0 .. $self->{all_criteria}->$#*,
    ),
    "scar";
  printf STDOUT $fmt, "-" x $fw, ("------") x $nc;

  my $has_uncompiled;
  for my $file (@files) {
    my $uncompiled
      = $file ne "Total" && $self->cover->file($file)->{meta}{uncompiled};
    $has_uncompiled ||= $uncompiled;
    my $no_data = $uncompiled && !$have_ppi;
    printf STDOUT $fmt, trimmed_file($short->{$file}, $fw),
      $no_data
      ? ("-") x $nc
      : (
        (
          map _format_summary_pct(\%options, $s->{$file}, $_),
          grep $options{$_},
          $self->{all_criteria}->@*,
        ),
        $self->_format_summary_scar($file, $s->{$file}, $have_ppi),
      );
  }

  printf STDOUT $fmt, "-" x $fw, ("------") x $nc;
  if ($has_uncompiled && !$have_ppi) {
    printf STDOUT "\n%s\n",
      "-: install PPI for estimated coverage of untested files";
  }
  print STDOUT "\n\n";
}

sub add_statement ($self, $cc, $sc, $fc, $uc) {
  my %line;
  for my $i (0 .. $#$fc) {
    my $l = $sc->[$i] // do {
      dcwarn "ignoring extra statement";
      return;
    };
    my $n = $line{$l}++;
    no warnings "uninitialized";
    $cc->{$l}[$n][0]  += $fc->[$i];
    $cc->{$l}[$n][1] ||= $uc->{$l}[$n][0][1];
  }
}

sub add_time ($self, $cc, $sc, $fc, $) {
  my %line;
  for my $i (0 .. $#$fc) {
    my $l = $sc->[$i] // do {
      dcwarn "ignoring extra time";
      return;
    };
    my $n = $line{$l}++;
    $cc->{$l}[$n] ||= do { my $c; \$c };
    no warnings "uninitialized";
    $cc->{$l}[$n]->$* += $fc->[$i];
  }
}

# Condition words are deprecated and stay verbatim until the op is known;
# branch words become element indexes at parse time
my %Uncoverable_types = (
  statement  => undef,
  subroutine => undef,
  pod        => undef,
  branch     => { true => 0, false => 1, all => undef },
  condition  =>
    { left => "left", right => "right", false => "false", all => undef },
  mcdc => { all => undef },
);

my %Condition_word_row = (left => 0, right => 1, false => 2);

# An "all" comment parses to an undefined element index
sub _flag_uncoverable ($entry, $uncoverable, $counts) {
  for my $u (($uncoverable // [])->@*) {
    my @indexes = defined $u->[0] ? $u->[0] : (0 .. $counts->$#*);
    $entry->[2][$_] ||= $u->[1] for @indexes;
  }
}

sub add_branch ($self, $cc, $sc, $fc, $uc) {
  my %line;
  for my $i (0 .. $#$fc) {
    my $l = $sc->[$i][0] // do {
      dcwarn "ignoring extra branch";
      return;
    };
    my $n = $line{$l}++;
    no warnings "uninitialized";
    if (my $a = $cc->{$l}[$n]) {
      $a->[0][0] += $fc->[$i][0];
      $a->[0][1] += $fc->[$i][1];
      $a->[0][2] += $fc->[$i][2] if exists $fc->[$i][2];
      $a->[0][3] += $fc->[$i][3] if exists $fc->[$i][3];
    } else {
      $cc->{$l}[$n] = [$fc->[$i], $sc->[$i][1]];
    }
    _flag_uncoverable($cc->{$l}[$n], $uc->{$l}[$n], $fc->[$i]);
  }
}

sub add_subroutine ($self, $cc, $sc, $fc, $uc) {
  # $cc = { line_number => [ [ count, sub_name, uncoverable ], [ ... ] ], .. }
  # $sc = [ [ line_number, sub_name ], [ ... ] ]
  # $fc = [ count, ... ]
  # $uc = { line_number => [ [ ??? ], [ ... ] ], ... }
  # length @$sc == length @$fc

  my %line;
  for my $i (0 .. $#$fc) {
    my $l = $sc->[$i][0] // do {
      dcwarn "ignoring extra subroutine";
      return;
    };

    my $n = $line{$l}++;
    if (my $a = $cc->{$l}[$n]) {
      no warnings "uninitialized";
      $a->[0] += $fc->[$i];
    } else {
      $cc->{$l}[$n] = [$fc->[$i], $sc->[$i][1]];
    }
    $cc->{$l}[$n][2] ||= $uc->{$l}[$n][0][1];
  }
}

{
  no warnings "once";
  *add_pod = \&add_subroutine;
}

# Slot layout for a condition entry $cc->{$line}[$n]:
#   [0] [false_count, true_count, ...]  hit counts (from add_branch)
#   [1] structure ref (op, type, addr, etc.)
#   [2] uncoverable flags arrayref
#   [3] observed-vector hash { "v0|v1|...|vN" => count, ... } - access via
#       observed_vectors() below.
sub observed_vectors ($entry) { $entry->[3] }

sub _resolve_condition_uncoverable ($marks, $type) {
  return $marks unless $marks && any { defined $_->[0] } @$marks;
  require Devel::Cover::Condition_table;
  my $patterns = Devel::Cover::Condition_table->input_patterns($type) // [];
  my %row;
  @row{@$patterns} = 0 .. $#$patterns;
  [
    map {
      my ($t, @rest) = @$_;
      if    (!defined $t) { $_ }
      elsif ($t =~ /^when:(.+)$/s) {
        defined $row{$1} ? [$row{$1}, @rest] : ()
      } else {
        my $i = $Condition_word_row{$t};
        defined $i && $i < @$patterns ? [$i, @rest] : ()
      }
    } @$marks
  ]
}

# Same merge as add_branch, plus an optional per-file decision-inputs arrayref
# (parallel to $fc, indexed by flat per-file ordinal).  When a condition's flat
# ordinal carries observed-vector data, it is merged into the condition entry's
# observed-vector slot for later use by _derive_mcdc.
sub add_condition ($self, $cc, $sc, $fc, $uc, $di = undef) {
  my %line;
  for my $i (0 .. $#$fc) {
    my $l = $sc->[$i][0] // do {
      dcwarn "ignoring extra condition";
      return;
    };
    my $n = $line{$l}++;
    no warnings "uninitialized";
    if (my $a = $cc->{$l}[$n]) {
      $a->[0][0] += $fc->[$i][0];
      $a->[0][1] += $fc->[$i][1];
      $a->[0][2] += $fc->[$i][2] if exists $fc->[$i][2];
      $a->[0][3] += $fc->[$i][3] if exists $fc->[$i][3];
    } else {
      $cc->{$l}[$n] = [$fc->[$i], $sc->[$i][1]];
    }
    _flag_uncoverable(
      $cc->{$l}[$n],
      _resolve_condition_uncoverable($uc->{$l}[$n], $cc->{$l}[$n][1]{type}),
      $fc->[$i],
    );

    if (my $obs = $di && $di->[$i]) {
      my $merged = $cc->{$l}[$n][3] //= {};
      $merged->{$_} += $obs->{$_} for keys %$obs;
    }
  }
}

# mcdc atomic condition N (1-based)
sub _uncoverable_pair ($criterion, $pair, $has_type, $context) {
  if ($criterion ne "mcdc") {
    dcwarn "Attribute pair applies only to mcdc $context";
    return;
  }
  if ($has_type) {
    dcwarn "Attribute pair conflicts with all $context";
    return;
  }
  unless ($pair) {
    dcwarn "Invalid pair:$pair (pairs are numbered from 1) $context";
    return;
  }
  [$pair - 1]
}

# truth-table rows by operand values, as shown in the report
sub _uncoverable_when ($criterion, $patterns, $has_type, $context) {
  if ($criterion ne "condition") {
    dcwarn "Attribute when applies only to condition $context";
    return;
  }
  if ($has_type) {
    dcwarn "Attribute when conflicts with a type word $context";
    return;
  }
  [map "when:" . uc, split /,/, $patterns]
}

sub _uncoverable_class ($class, $context) {
  return $class
    if any { $class eq $_ } Devel::Cover::Criterion->uncoverable_classes;
  dcwarn "Unknown class $class $context";
  return;
}

sub _uncoverable_counts ($count, $context) {
  my @counts = map { m/^(\d+)\.\.(\d+)$/ ? ($1 .. $2) : $_ } split m/,/, $count;
  if (any { $_ < 1 } @counts) {
    dcwarn "Invalid count:$count (counts are numbered from 1) $context";
    return;
  }
  \@counts
}

sub _uncoverable_details ($criterion, $info, $file, $line) {
  my $context = "parsing uncoverable $criterion at $file:$line";

  unless (exists $Uncoverable_types{$criterion}) {
    dcwarn "Unsupported criterion $context";
    return;
  }
  my $types = $Uncoverable_types{$criterion};

  my ($count, $class, $note) = (1, "default", "");
  my (@types, $has_type);

  if ($info =~ s/(?:^|\s)note:(.+)$//s) { $note = $1 }
  my @words = split " ", $info;

  if ($types && @words && $words[0] =~ /^\w+$/) {
    my $word = shift @words;
    if (exists $types->{$word}) {
      $has_type = 1;
      @types    = $types->{$word};
    } else {
      dcwarn "Unknown type $word $context";
      return;
    }
  }

  # e.g.: count:1 | count:2,5 | count:1,4..7
  my $c = qr/\d+(?:\.\.\d+)?/;
  for my $word (@words) {
    if ($word =~ /^count:($c(?:,$c)*)$/) { $count = $1; next }
    if ($word =~ /^class:(\w+)$/) {
      $class = _uncoverable_class($1, $context) or return;
      next;
    }
    if ($word =~ /^pair:(\d+)$/) {
      my $pair = _uncoverable_pair($criterion, $1, $has_type, $context)
        or return;
      $has_type = 1;
      @types    = @$pair;
      next;
    }
    if ($word =~ /^when:([01xX]+(?:,[01xX]+)*)$/) {
      my $when = _uncoverable_when($criterion, $1, $has_type, $context)
        or return;
      $has_type = 1;
      @types    = @$when;
      next;
    }
    dcwarn "Invalid attribute $word $context";
    return;
  }

  if ($types && !$has_type) {
    dcwarn "Missing type $context";
    return;
  }
  @types = undef unless @types;

  my $counts = _uncoverable_counts($count, $context) or return;
  ($counts, \@types, $class, $note)
}

my %Annotation = map { $_ => 1 } qw( uncoverable noreturn );

sub uncoverable_comments ($self, $uncoverable, $file, $digest) {
  my $cr = join "|", $self->{all_criteria}->@*;
  # A "#" after a non-space, as in $#a, is code. Annotations open another "#"
  my $code_re = qr/(?:[^#]|(?<=\S)#)*?/;

  my $uc = qr/^($code_re)# (?:dc uncoverable (\w+)|uncoverable ($cr))(.*)/;
  my $dc = qr/^$code_re# dc (\w+)/;

  # Look for uncoverable comments
  open my $fh, "<", $file or do {
    # The warning should have already been given ...
    # warn "Devel::Cover: Warning: can't open $file: $!\n";
    return;
  };
  my @waiting;
  while (my $l = <$fh>) {
    chomp $l;
    dcwarn "Unknown annotation $1 at $file:$." if $l =~ $dc && !$Annotation{$1};
    next unless $l =~ /$uc/ || @waiting;
    if ($2 // $3) {
      my ($code, $criterion, $info) = ($1, $2 // $3, $4);
      my ($counts, $types, $class, $note)
        = _uncoverable_details($criterion, $info, $file, $.);

      for my $c (($counts // [])->@*) {
        push @waiting, [$criterion, $c - 1, $_, $class, $note] for @$types;
      }

      next unless $code =~ /\S/;
    }

    # dc uncoverable comments wait for the next line of code
    next if $l =~ /^\s*(?:#|$)/;

    while (my $w = shift @waiting) {
      my ($criterion, $count, $type, $class, $note) = @$w;
      push $uncoverable->{$digest}{$criterion}{$.}[$count]->@*,
        [$type, $class, $note];
    }
  }
  close $fh or dcwarn "Can't close $file: $!";

  dcwarn scalar @waiting
    . " unmatched uncoverable comments not found at end of $file"
    if @waiting;
}

sub objectify_cover ($self) {
  unless (
    blessed($self->{cover})
    && $self->{cover}->isa("Devel::Cover::DB::Cover")
  ) {
    bless $self->{cover}, "Devel::Cover::DB::Cover";
    for my $file (values $self->{cover}->%*) {
      bless $file, "Devel::Cover::DB::File";
      for my $crit (keys %$file) {
        next if $crit eq "meta";  # ignore meta data
        my $criterion = $file->{$crit};
        my $class     = "Devel::Cover::" . ucfirst lc $crit;
        bless $criterion, "Devel::Cover::DB::Criterion";
        for my $line (values %$criterion) {
          for my $o (@$line) {
            die "<$crit:$o>" unless ref $o;
            bless $o, $class;
            bless $o, $class . "_" . $o->type if $o->can("type");
          }
        }
      }
    }
    for my $r (keys $self->{runs}->%*) {
      if (defined $self->{runs}{$r}) {
        bless $self->{runs}{$r}, "Devel::Cover::DB::Run";
      } else {
        delete $self->{runs}{$r};  # DEVEL_COVER_SELF
        delete $self->{_digest_index};
      }
    }
  }

  unless (exists &Devel::Cover::DB::Base::items) {
    *Devel::Cover::DB::Base::items = sub ($self) { keys %$self };

    {
      no warnings "once";
      *Devel::Cover::DB::Base::values = sub ($self) { values %$self };
      *Devel::Cover::DB::Base::get    = sub ($self, $get) { $self->{$get} };
    }

    my $classes = {
      Cover     => [qw( files     file )],
      File      => [qw( criteria  criterion )],
      Criterion => [qw( locations location )],
      Location  => [qw( data      datum )],
    };
    my $base = "Devel::Cover::DB::Base";
    for my $class (keys %$classes) {
      my $functions = $classes->{$class};
      my $c         = "Devel::Cover::DB::$class";
      no strict "refs";
      @{"${c}::ISA"}             = $base;
      *{"${c}::$functions->[0]"} = \&{"${base}::values"};
      *{"${c}::$functions->[1]"} = \&{"${base}::get"};
    }

    {
      no warnings "once";
      *Devel::Cover::DB::File::DESTROY = sub { };
      unless (exists &Devel::Cover::DB::File::AUTOLOAD) {
        *Devel::Cover::DB::File::AUTOLOAD = sub {
          # Work around a change in bleadperl from 12251 to 14899
          my $func = $Devel::Cover::DB::AUTOLOAD || $::AUTOLOAD;

          (my $f = $func) =~ s/.*:://;
          carp "Undefined subroutine $f called"
            unless any { $_ eq $f } $self->{all_criteria}->@*,
            $self->{all_criteria_short}->@*;
          no strict "refs";
          *$func = sub ($self) { $self->{$f} };
          goto &$func
        };
      }
    }
  }
}

sub _derive_mcdc ($self, $cover, $uncoverable = {}) {
  require Devel::Cover::Condition_table;  ## no perlimports
  require Devel::Cover::Mcdc::Analyser;

  # Sorted iteration keeps the too-wide warnings deterministic
  for my $file (sort keys %$cover) {
    my $cf = $cover->{$file};
    my $cc = $cf->{condition} or next;
    next if exists $cf->{mcdc};

    my $digest = $cf->{meta}{digest};
    my $unc    = $digest && $uncoverable->{$digest}{mcdc};

    my %mcdc;
    for my $line (sort { $a <=> $b } keys %$cc) {
      my @loc      = $cc->{$line}->@* or next;
      my @observed = map observed_vectors($_), @loc;
      my @tables   = Devel::Cover::Condition_table->for_line(\@loc, \@observed);
      for my $n (0 .. $#tables) {
        my $table = $tables[$n];

        # Too wide to analyse: 0 of its width, flagged, warned about here
        if ($table->too_wide) {
          my @labels = $table->labels;
          my $limit  = Devel::Cover::Condition_table->max_width;
          dcwarn "MC/DC decision at $file:$line has " . @labels
            . " conditions, exceeding the analysis limit of $limit";
          dcwarn "Ignoring uncoverable mcdc at $file:$line: "
            . "the decision exceeds the analysis limit"
            if $unc && $unc->{$line}[$n];
          push $mcdc{$line}->@*, [
              [(0) x @labels],
              { text => $table->expr, labels => \@labels, unanalysed => 1 },
            ];
          next;
        }

        my $r     = Devel::Cover::Mcdc::Analyser->analyse($table);
        my $total = $r->{total};
        my $pairs = $r->{pairs};
        # An unproven table's rows are an unverified synthesis, so claim no
        # MC/DC for it.
        my @coverage
          = $table->proven
          ? map { exists $pairs->{$_} ? 1 : 0 } 0 .. $total - 1
          : (0) x $total;
        my $decision
          = [\@coverage, { text => $table->expr, labels => [$table->labels] }];

        # Merge explicit "# dc uncoverable mcdc" markers with conditions the
        # analyser excused because their only pair needs an uncoverable row.
        # The analyser's set is derived from the table's rows, so trust it only
        # for a proven table; for an unproven one the rows are the evidence we
        # distrust, leaving the explicit markers as the only excuse.
        my @uncov
          = (_mcdc_uncoverable($unc, $file, $line, $n, $total) // [])->@*;
        $uncov[$_] ||= 1 for $table->proven ? keys $r->{uncoverable}->%* : ();
        $decision->[2] = \@uncov if @uncov;

        push $mcdc{$line}->@*, $decision;
      }
    }
    $cf->{mcdc} = \%mcdc if %mcdc;
  }
}

sub _mcdc_uncoverable ($unc, $file, $line, $n, $total) {
  my $marks = $unc && $unc->{$line}[$n] or return undef;
  my @uncov;
  for my $mark (@$marks) {
    my ($col, $class) = @$mark;
    my $flag = $class || 1;
    if (!defined $col) {
      $uncov[$_] = $flag for 0 .. $total - 1;
    } elsif ($col >= 0 && $col < $total) {
      $uncov[$col] = $flag;
    } else {
      dcwarn "Ignoring uncoverable mcdc pair:"
        . ($col + 1)
        . " out of range (1..$total) at $file:$line";
    }
  }
  \@uncov
}

sub _file_digest ($r, $file) {
  no warnings "once";
  my $digest = $r->{digests}{$file};
  return $digest if $digest;
  dcinfo "Can't find digest for $file"
    unless $file =~ $Devel::Cover::DB::Ignore_filenames
    || ($Devel::Cover::Self_cover && $file =~ "/Devel/Cover[./]");
  undef
}

sub _lib_preferred ($self, $file) {
  return $file unless $self->{prefer_lib};
  my $ff = $file;
  $ff =~ s|^blib/||;
  -e $ff ? $ff : $file
}

sub _choose_canonical_files ($self, $runs, $digests, $uncoverable) {
  my %candidates;
  for my $run (@$runs) {
    my $r = $self->{runs}{$run};
    next unless $r->{collected};
    for my $file (sort keys $r->{digests}->%*) {
      my $digest = $r->{digests}{$file} or next;
      $candidates{$digest}{ $self->_lib_preferred($file) }++;
    }
  }

  my $tmpdir = File::Spec->tmpdir;
  my %tmp    = map { $_ => 1 } grep defined, $tmpdir,
    eval { Cwd::realpath($tmpdir) };
  my $score = sub ($file) {
    (-e $file ? 4 : 0) + (grep(index($file, "$_/") == 0, keys %tmp) ? 0 : 2)
      + (File::Spec->file_name_is_absolute($file) ? 0 : 1)
  };
  for my $digest (sort keys %candidates) {
    my @names = sort keys $candidates{$digest}->%*;
    next if @names < 2;
    my ($best) = sort {
      $score->($b) <=> $score->($a) || length $a <=> length $b || $a cmp $b
    } @names;
    $digests->{$digest} = $best;
    $self->uncoverable_comments($uncoverable, $best, $digest);
  }
}

sub _check_counts ($counts, $criterion, $file) {
  return if $criterion eq "time";
  my $nested = $criterion eq "branch" || $criterion eq "condition";
  my $bad    = "Devel::Cover: bad $criterion count for $file in the database\n";
  die $bad unless ref $counts eq "ARRAY";
  for my $entry (@$counts) {
    next unless defined $entry;
    die $bad if $nested && ref $entry ne "ARRAY";
    for my $count ($nested ? @$entry : $entry) {
      next unless defined $count;
      die $bad if ref $count || $count !~ /\A[0-9]+\z/;
    }
  }
}

sub _check_vector_counts ($vectors, $file) {
  return unless defined $vectors;
  my $bad = "Devel::Cover: bad MC/DC vector count for $file in the database\n";
  die $bad unless ref $vectors eq "ARRAY";
  for my $entry (@$vectors) {
    next     unless defined $entry;
    die $bad unless ref $entry eq "HASH";
    for my $count (values %$entry) {
      next unless defined $count;
      die $bad if ref $count || $count !~ /\A[0-9]+\z/;
    }
  }
}

sub _cover_file (
  $self,  $file,        $f,       $r,     $st,
  $cover, $uncoverable, $digests, $files, $warned,
) {
  my $digest = _file_digest($r, $file) or return;
  my $ff     = $self->_lib_preferred($file);

  dcinfo "merging data for $file into $digests->{$digest}"
    if !$files->{$file}++ && $digests->{$digest} && $digests->{$digest} ne $ff;

  $self->uncoverable_comments($uncoverable, $file, $digest)
    unless $digests->{$digest};

  my $cf = $cover->{ $digests->{$digest} ||= $ff } ||= {};
  $cf->{meta}{digest} = $digest;

  for my $criterion (sort keys %$f) {
    my $fc  = $f->{$criterion};
    my $get = "get_$criterion";
    my $sc  = $st->$get($digest) or do {
      dcwarn "Can't locate structure for $criterion in $file"
        unless $warned->{$file}{$criterion}++;
      next;
    };
    my $cc  = $cf->{$criterion} ||= {};
    my $add = "add_$criterion";

    _check_counts($fc, $criterion, $file);

    if ($criterion eq "condition") {
      _check_vector_counts($r->{decision_inputs}{$file}, $file);
      $self->$add(
        $cc, $sc, $fc,
        $uncoverable->{$digest}{$criterion},
        $r->{decision_inputs}{$file},
      );
    } else {
      $self->$add($cc, $sc, $fc, $uncoverable->{$digest}{$criterion});
    }
  }
}

# A mark that names no row, e.g. "condition false" on // or an unmatched when:
sub _uncoverable_mark_warnings ($criterion, $slot, $entry, $file, $line, $n) {
  return unless $criterion eq "branch" || $criterion eq "condition";
  my $types = $Uncoverable_types{$criterion};
  my %words
    = map { defined $types->{$_} ? ($types->{$_} => $_) : () } keys %$types;
  my $columns = $entry->[0]->@*;
  my $at      = "at $file:$line" . ($n ? " count:" . ($n + 1) : "");
  my $patterns;
  my $rows = sub {
    $patterns //= do {
      require Devel::Cover::Condition_table;  ## no perlimports
      Devel::Cover::Condition_table->input_patterns($entry->[1]{type}) // []
    }
  };
  my @warnings;

  for my $mark (@$slot) {
    my $type = $mark->[0];
    next unless defined $type;
    my $text;
    if ($type =~ /^when:(.+)$/s) {
      my $pattern = $1;
      next if any { $_ eq $pattern } $rows->()->@*;
      $text = "Uncoverable $criterion $type does not apply $at";
    } elsif (defined(my $row = $Condition_word_row{$type})) {
      my $replacement = $rows->()->[$row];
      $text
        = defined $replacement
        ? "Uncoverable condition $type is deprecated"
        . " - use when:$replacement $at"
        : "Uncoverable condition $type does not apply $at";
    } else {
      next if $type < $columns;
      $text = "Uncoverable $criterion $words{$type} does not apply $at";
    }
    push @warnings, [$line, $criterion, $text];
  }
  @warnings
}

sub _warn_unmatched_uncoverable ($self, $cover, $uncoverable, $digests) {
  for my $digest (
    sort { $digests->{$a} cmp $digests->{$b} } keys %$uncoverable
  ) {
    my $file = $digests->{$digest} or next;
    my $cf   = $cover->{$file}     or next;
    my $u    = $uncoverable->{$digest};
    my @warnings;
    for my $criterion (sort keys %$u) {
      next unless exists $self->{collected}{$criterion};
      my $cc = $cf->{$criterion} // {};
      my $cl = $u->{$criterion};
      for my $line (keys %$cl) {
        my $slots = $cl->{$line};
        my $got   = $cc->{$line};
        for my $n (0 .. $#$slots) {
          my $slot = $slots->[$n];
          next unless $slot && @$slot;
          if ($got && defined $got->[$n]) {
            push @warnings,
              _uncoverable_mark_warnings(
                $criterion, $slot, $got->[$n], $file, $line, $n,
              );
            next;
          }
          push @warnings, [
              $line,
              $criterion,
              "Unmatched uncoverable $criterion comment at $file:$line"
              . ($n ? " count:" . ($n + 1) : ""),
            ];
        }
      }
    }
    for my $w (
      sort {
        $a->[0] <=> $b->[0] || $a->[1] cmp $b->[1] || $a->[2] cmp $b->[2]
      } @warnings
    ) {
      dcwarn $w->[2];
    }
  }
}

sub _sorted_run_keys ($self) {
  my $runs = $self->{runs};
  my %start
    = map { $_ => ref $runs->{$_} ? $runs->{$_}{start} : undef } keys %$runs;
  sort { ($start{$b} || 0) <=> ($start{$a} || 0) || $b cmp $a } keys %start
}

sub cover ($self) {
  return $self->{cover} if $self->{cover_valid};

  my %digests;  # mapping of digests to canonical filenames
  my %files;    # processed files
  my $cover       = $self->{cover} = {};
  my $uncoverable = {};
  my $st          = $self->{_structure} // do {
    require Devel::Cover::DB::Structure;  ## no perlimports
    Devel::Cover::DB::Structure->new(base => $self->{base})->read_all;
  };

  my @runs = $self->_sorted_run_keys;

  $self->_choose_canonical_files(\@runs, \%digests, $uncoverable);

  my %warned;
  for my $run (@runs) {
    last unless $st;

    my $r = $self->{runs}{$run};
    next unless $r->{collected};  # DEVEL_COVER_SELF
    $self->{collected}->@{ $r->{collected}->@* } = ();
    $st->add_criteria($r->{collected}->@*);
    my $count = $r->{count};
    for my $file (sort keys %$count) {
      $self->_cover_file(
        $file,     $count->{$file}, $r,
        $st,       $cover,          $uncoverable,
        \%digests, \%files,         \%warned,
      );
    }
  }

  $self->_derive_mcdc($cover, $uncoverable) if exists $self->{collected}{mcdc};
  $self->_warn_unmatched_uncoverable($cover, $uncoverable, \%digests);

  $self->objectify_cover;
  if ($self->{files}->@*) {
    require Devel::Cover::Static;
    my %covered = map { $_->{meta}{digest} => 1 } grep $_->{meta}{digest},
      values $self->{cover}->%*;
    for my $file ($self->{files}->@*) {
      next if exists $self->{cover}{$file};
      next if exists $self->{cover}{ $file =~ s|^((?:.*/)?)blib/|$1|r };
      next if %covered && $covered{ $st->digest($file) // "" };
      my $counts = Devel::Cover::Static::count_criteria($file);
      my $subs   = Devel::Cover::Static::per_sub_complexity($file);
      if ($counts) {
        $self->{collected}{$_} = undef for grep $counts->{$_}, keys %$counts;
      }
      $self->{cover}{$file} = bless {
        meta => {
          uncompiled => 1,
          ($counts ? (counts => $counts) : ()),
          ($subs   ? (subs   => $subs)   : ()),
        },
        },
        "Devel::Cover::DB::File";
    }
  }
  $self->{cover_valid} = 1;
  $self->{cover}
}

sub run_keys ($self) {
  $self->cover unless $self->{cover_valid};
  $self->_sorted_run_keys
}

sub runs ($self) {
  $self->cover unless $self->{cover_valid};
  $self->{runs}->@{ $self->run_keys }
}

sub set_structure ($self, $structure) {
  $self->{_structure} = $structure;
}

package Devel::Cover::DB::Run;

our $AUTOLOAD;

sub DESTROY { }

sub AUTOLOAD {
  my $func = $AUTOLOAD;
  (my $f = $func) =~ s/.*:://;
  no strict "refs";
  *$func = sub { shift->{$f} };
  goto &$func
}

"
You seen the glory and the shame
Beauty and the pain
Weakness and the strength
Waiting for the fame
Don't you think you ought to give it all you got?
"

__END__

=encoding utf8

=head1 NAME

Devel::Cover::DB - Code coverage database

=head1 SYNOPSIS

  use Devel::Cover::DB;

  my $db = Devel::Cover::DB->new(db => "my_coverage_db");
  $db->print_summary([$file1, $file2], ["statement", "pod"]);

=head1 DESCRIPTION

This module provides access to a database of code coverage information.

=head1 METHODS

=head2 new

  my $db = Devel::Cover::DB->new(db => "my_coverage_db");

Construct a DB from the specified database directory. If the directory contains
a valid database file it is read automatically. Dies when that read does.

=head2 criteria

  my @c = $db->criteria;

Return the list of coverage criteria names (e.g. C<statement>, C<branch>,
C<condition>, ...). The list derives from
L<Devel::Cover::Criterion>'s metadata.

=head2 criteria_short

  my @c = $db->criteria_short;

Return the abbreviated criteria names (e.g. C<stmt>, C<bran>, C<cond>, ...).

=head2 all_criteria

  my @c = $db->all_criteria;

Like L</criteria> but includes C<total>.

=head2 all_criteria_short

  my @c = $db->all_criteria_short;

Like L</criteria_short> but includes C<total>.

=head2 files

  my @f = $db->files;

Return the list of extra files registered with the database (e.g. uncompiled
files added via the C<files> option).

=head2 read

  $db->read($file);

Read a serialised database from C<$file>. Populates C<runs> and
C<files>. Returns C<$self>. Dies when it cannot read C<$file>, whether the IO
layer refuses to read it or the read fails, so that no caller writes an empty
database over a file that may hold data.

=head2 write

  $db->write; $db->write($db_path);

Write the database to disk. If C<$db_path> is given it overrides the current
C<db> attribute. Also writes the structure if one is attached. Returns C<$self>.

=head2 delete

  $db->delete; $db->delete($db_path);

Remove all contents of the database directory. Croaks if the directory does
not look like a coverage database. Returns C<$self>.

=head2 clean

  $db->clean;

Remove stale C<.lock> files from the database directory. Lock files
currently held by live processes are left in place.

=head2 merge_runs

  $db->merge_runs;

Merge individual run files from C<< $db/runs/ >> into the main database, write
the merged result, and delete the run files. Detects changed files: if a file's
digest differs between runs the old coverage is discarded, and so is the
structure file of the old version unless a run or the source on disk still has
that digest. Returns C<$self>.

The whole sequence is serialised via an exclusive flock on F<merge.lock> in
the database directory, so concurrent merges cannot double-count runs. The
lock file persists after release and C<clean> removes it once free. The merge
releases the lock before it closes the handle, so a close that the PerlIO
descriptor count skips cannot keep it. Before being written, merged runs are
renamed to hidden C<.merged.*> siblings, so a merge interrupted between the
write and the removal of its runs cannot merge them again. The next call
removes such leftovers if the database already holds them and otherwise merges
them in place, sorted with the plain runs by run name, so a merge interrupted
before its write loses nothing and keeps the run order. When a rename aside and
the removal both fail, the plain run stays behind, and the next call removes it
rather than merging it again, since the database already holds it. A run
directory without a database file belongs to a process that has not finished
writing it, so it is left for a later merge.

Dies when it cannot read the database file or a run, before it writes the
database or renames any run, so the database file and every unmerged run stay
as they were.

=head2 validate_db

  $db->validate_db;

Warn to STDERR if the database directory looks invalid. Returns C<$self>.

=head2 exists

  my $bool = $db->exists;

Return true if the database directory exists on disk.

=head2 is_valid

  my $valid = $db->is_valid;

Return true if the database is valid (or looks valid - the check is
intentionally lax).

=head2 collected

  my @criteria = $db->collected;

Return the sorted list of criteria that were actually collected during coverage
runs.

=head2 merge

  $db->merge($other_db);

Merge run and collection data from C<$other_db> into C<$self>. Detects changed
files by comparing digests across runs, and records the old digest of each so
that L</merge_runs> can delete its structure file.

=head2 summary

  my $all  = $db->summary($file);
  my $crit = $db->summary($file, "statement");
  my $val  = $db->summary($file, "statement", "percentage");

Access the summary hash for C<$file>. With one argument returns the entire file
summary. With two, the summary for a single criterion. With three, a specific
part of that criterion's summary.

=head2 dir_summary

  my $all  = $db->dir_summary($dir);
  my $crit = $db->dir_summary($dir, "statement");

Access the directory-level summary hash for C<$dir>. Populated by
L</summarise_complexity> during L</calculate_summary>.

=head2 scar_sub_lookup

  my $lookup = $db->scar_sub_lookup($file);

Return a hashref mapping C<"$line\0$name"> to an arrayref of per-subroutine
SCAR detail from the summary data for C<$file>. Subs sharing a line and a name,
such as two anonymous subs, are listed in the order of their subroutine
entries. Returns an empty hashref when no SCAR data exists.

=head2 summarise_complexity

  $db->summarise_complexity($summary, \@files);

Compute per-file, per-directory, and total complexity and SCAR scores, storing
results into the C<$summary> hash. Called automatically by
L</calculate_summary>.

CRAP is computed per subroutine. Aggregate CRAP at file, directory and Total
level is the complexity-weighted mean of the subroutines' CRAP scores,
C<sum(cc * crap) / sum(cc)>, so every level lies on the per-sub scale and
never scores worse than its worst child. The stored C<file_cc> is the summed
complexity (a size measure, not part of the risk score) and C<file_cov> the
combined coverage.

=head2 calculate_summary

  $db->calculate_summary(statement => 1, branch => 1);

Calculate coverage summaries for all files, filtered by the criteria given as
true-valued keys. Populates C<< $db->{summary} >> and triggers
L</summarise_complexity>.

=head2 file_summary

  my $summary = $db->file_summary(\@files, statement => 1, branch => 1);

Calculate and return a coverage summary restricted to C<@files>, leaving any
cached C<< $db->{summary} >> as it was found. The file list is required.
C<< $db->{dir_summary} >> is still recalculated over the restricted files.

=head2 trimmed_file

  my $short = Devel::Cover::DB::trimmed_file($filename, $max_len);

Truncate C<$filename> to C<$max_len> characters, replacing the leading portion
with C<...> if necessary. A length below 4 leaves the filename unchanged, since
the C<...> marker alone would fill it. This is a plain function, not a method.

=head2 print_summary

  $db->print_summary; $db->print_summary(\@files, \@criteria, \%opts);

Print a tabular coverage summary to STDOUT. If C<@files> or C<@criteria> are
given they restrict the output.

=head2 add_statement

  $db->add_statement($cc, $sc, $fc, $uc);

Merge statement coverage counts from a single run into the accumulated cover
hash. C<$cc> is the accumulated hash, C<$sc> the structure, C<$fc> the run
counts, and C<$uc> uncoverable data.

=head2 add_time

  $db->add_time($cc, $sc, $fc, $uc);

Merge time coverage data. Same interface as L</add_statement>, but accumulates
into scalar references and ignores C<$uc>.

=head2 add_branch

  $db->add_branch($cc, $sc, $fc, $uc);

Merge branch coverage counts, including multi-valued branch data (true, false
and else counts).

=head2 add_subroutine

  $db->add_subroutine($cc, $sc, $fc, $uc);

Merge subroutine coverage counts.

=head2 add_condition

  $db->add_condition($cc, $sc, $fc, $uc);
  $db->add_condition($cc, $sc, $fc, $uc, $di);

Merge condition coverage counts. The four-argument form behaves as
L</add_branch>. The optional fifth argument C<$di> is an arrayref of
per-condition observed input-vector hashes (parallel to C<$fc>) and is merged
into each condition entry's observed-vector slot for later use by the MC/DC
analyser; see L</observed_vectors>.

=head2 observed_vectors

  my $obs = Devel::Cover::DB::observed_vectors($entry);

Return the observed-vector hash recorded on a condition entry (or undef).

=head2 Compound decision roots

A statement-level logop whose value is discarded - the last statement of a sub,
an implicit return - is recorded as a branch. The MC/DC derivation builds its
truth tables from the condition structure, so without a condition entry it would
measure each operand as a separate table instead of unifying the logop's
operands under one.

When such a logop joins two decisions (its right operand is itself a logop) it
is also recorded as a condition, exactly as in value context, so the joining
operator is observed by condition and MC/DC coverage and a C<||> versus C<&&>
fault is visible. Without this only the inner logops get tables and the outer
operator has no representation. The trigger tests the right operand alone. A
statement modifier C<< ACTION if COND >> compiles to the same op as a genuine
C<< COND && ACTION >> join, so a left-only-compound join cannot be told apart
from control flow. It is left as a branch, where its operator is still visible
in the C<if>/C<unless> text. Void context is honoured through the runtime
collapse flag, so a logop evaluated only in void context never observes its
right operand and remains unproven.

Control-flow logops - C<if>/C<while> bodies, C<or die>, C<and $x++> - have a
block, statement, or side-effect right operand rather than a nested decision, so
they are excluded and only genuine boolean decisions are recorded.

Which arm performs the recording depends on the Perl version, though the
recorded result is the same. A statement-level expression-form join such as
C<< COND && ACTION >> is indistinguishable from a statement modifier to the
pre-5.43.8 B::Deparse heuristic, so it is classified as a statement and recorded
in that arm. From 5.43.8 C<OPpSTATEMENT> reports it as expression-form, so it is
classified as a branch and the same recording is applied in the branch arm.

=head2 add_pod

Alias for L</add_subroutine>.

=head2 uncoverable_comments

  $db->uncoverable_comments($uncoverable, $file, $digest);

Scan C<$file> for C<# dc uncoverable> comments and merge them into the
C<$uncoverable> hash under C<$digest>.

=head2 objectify_cover

  $db->objectify_cover;

Bless the raw cover hash into the appropriate C<Devel::Cover::DB::*> classes so
that the OO accessors work.

=head2 cover

  my $cover = $db->cover;

Return a L<Devel::Cover::DB::Cover> object. From here all the coverage data may
be accessed.

Die when a run holds a count that is negative or not an integer, whether it is
the count of a criterion or of an observed MC/DC vector. By then L</merge_runs>
has already merged the runs into the database, so the database stays unusable
until you delete it. C<cover> does not check the counts of C<time>.

  my $cover = $db->cover;
  for my $file ($cover->items) {
    print "$file\n";
    my $f = $cover->file($file);
    for my $criterion ($f->items) {
      print "  $criterion\n";
      my $c = $f->criterion($criterion);
      for my $location ($c->items) {
        my $l = $c->location($location);
        print "    $location @$l\n";
      }
    }
  }

Data for different criteria are in different formats, so each needs its own
handling. This is not yet documented, so for now look at some of the simpler
reports or the source.

The methods in the above example are actually aliases for methods in
C<Devel::Cover::DB::Base> (the base class for all C<Devel::Cover::DB::*>
classes):

=over

=item * Devel::Cover::DB::Base->values

Aliased to Devel::Cover::DB::Cover->files, Devel::Cover::DB::File->criteria,
Devel::Cover::DB::Criterion->locations, and Devel::Cover::DB::Location->data

=item * Devel::Cover::DB::Base->get

Aliased to Devel::Cover::DB::Cover->file, Devel::Cover::DB::File->criterion,
Devel::Cover::DB::Criterion->location, and Devel::Cover::DB::Location->datum

=back

Instead of calling C<< $file->criterion("x") >> you can also call
C<< $file->x >>.

A file from a C<-select_dir> scan that no run covered appears as an uncompiled
entry. A scanned file adds no entry when its name without the last C<blib/>
segment, or its content, matches a file the runs covered.

=head2 run_keys

  my @keys = $db->run_keys;

Return run identifiers sorted by start time (most recent first).  A run can
lack its start time, probably when the code under test forks.  Such runs sort
last, and runs sharing a start time are ordered by their identifiers, so the
order is stable across invocations.

=head2 runs

  my @runs = $db->runs;

Return L<Devel::Cover::DB::Run> objects in L</run_keys> order (most recent
first).

=head2 set_structure

  $db->set_structure($struct);

Attach a L<Devel::Cover::DB::Structure> object for use by
L</summarise_complexity>.

=head1 PRIVATE SUBROUTINES

=head2 _lock_db ($self)

Take an exclusive lock on the database's F<merge.lock> file, creating it if
necessary, and return the open handle, which C<merge_runs> closes.

=head2 _runs_to_merge ($self, $db, $entries)

Sort the plain and C<.merged.*> entries of F<runs/> by whether the database
already holds the run. Remove those it holds and return the rest as a hash of
run name to path, so that C<merge_runs> merges each from where it is.

=head2 _source_has_digest ($file, $digest)

Return true if C<$file> is a plain file that can be read and its MD5 digest is
C<$digest>. Print nothing when the file cannot be opened.

=head2 _delete_stale_structure ($self)

Delete the structure file of each old digest that L</merge> recorded for a
changed file, and clear the record. Keep the structure file of a digest that
any run still holds for any file, since that run needs it, and of a digest
that matches the current source of a file recorded with it, since a covered
process still running may have loaded that structure and will not write it
again. A relative file name is read from the current directory.

=head2 _delete_changed_file ($self, $file, $digest)

Delete the coverage of C<$file> from every run that holds it under a digest
other than C<$digest>. Record each such old digest with C<$file> in
C<< $self->{stale_digests} >> so that C<_delete_stale_structure> can consider
its structure file.

=head2 _merge_hash ($into, $from, $noadd = 0)

Recursively merge the hash C<$from> into C<$into>. Arrays already present in
C<$into> merge through C<_merge_array>, nested hashes recurse, and anything
else is copied across.

=head2 _merge_array ($into, $from, $noadd = 0)

Merge the array C<$from> into C<$into> element by element, recursing into
nested structures and summing numeric counts. With C<$noadd> set, or for
values that are not plain numbers, differing values warn and the value from
C<$from> wins. Extra elements in C<$from> are appended.

=head2 _sub_coverage ($file_obj, $start, $end, $skip = [])

Return the percentage of statement, branch and condition points covered
between lines C<$start> and C<$end> of C<$file_obj>, or 100 if there are
none. C<$skip> is a list of C<[$first, $last]> line ranges to leave out.

=head2 _crap ($cc, $cov_pct)

Return the CRAP score for a subroutine with cyclomatic complexity C<$cc> and
coverage percentage C<$cov_pct>.

=head2 _scar ($crap)

Return the SCAR value for a CRAP score - ten times its natural logarithm, or
zero for scores of one or less.

=head2 _file_coverage ($s_file)

Return the combined statement, branch and condition coverage percentage from
the summary entry C<$s_file>, or 100 if nothing was counted.

=head2 _file_dir ($file)

Return the directory part of C<$file>, or the empty string for a file at the
top level.

=head2 _cc_entries ($cc_hash, $end_hash)

Return one entry per subroutine in the complexity hash C<$cc_hash>, sorted by
line and name, each holding its name, first line, end line and cyclomatic
complexity. Die when a complexity is defined and is negative or not an integer.

=head2 _file_cc_data ($file_obj, $cc_hash, $end_hash)

Build per-subroutine complexity data for a compiled file from the structure's
complexity and end-line hashes. Return the maximum, sum and count of the
cyclomatic complexities along with a CRAP and SCAR entry for each subroutine,
or nothing when the file has no subroutines.

The coverage of the C<$File_level_name> entry leaves out the lines of every
other subroutine, so that it measures only the code outside them. Its entry
holds C<< file_level => 1 >>.

=head2 _summarise_dir_complexity ($self, $s, $dir_files, $dir_stats)

Build the per-directory summary. Each directory aggregates the criterion
totals of its files, and for directories with complexity data it also
records a SCAR entry computed from the complexity-weighted mean of their
subroutines' CRAP scores.

=head2 _uncompiled_cc_data ($sub_data)

Build the same per-subroutine complexity data as C<_file_cc_data> for an
uncompiled file, using the statically estimated subroutine data and treating
every subroutine as uncovered.

=head2 _compiled_cc_data ($self, $st, $file_obj)

Fetch the complexity and end-line hashes for C<$file_obj> from the structure
C<$st> and pass them to C<_file_cc_data>. Return nothing when the file has no
digest or no complexity data.

=head2 _record_file_complexity ($s, $file, $d, $dir_stats, $totals)

Store the complexity and SCAR summary entries for C<$file> from the data in
C<$d>, and accumulate the figures into the per-directory statistics and the
running totals.

=head2 _record_total_complexity ($s, $totals)

Store the Total complexity and SCAR summary entries from the accumulated
totals.

=head2 _format_summary_pct ($options, $part, $criterion)

Format one percentage cell for the summary table, or C<n/a> when the
criterion was not collected for that row.

=head2 _format_summary_scar ($self, $file, $part, $have_ppi)

Format the scar cell for a summary row. Files with no SCAR data show C<n/a>,
except uncompiled files without PPI, which show C<->.

=head2 _term_width ()

Return the terminal width for the summary table. Uses L<Term::Size> when it is
available and STDOUT is a terminal. Otherwise, and under
C<DEVEL_COVER_TEST_SUITE>, the width is 80.

=head2 _file_width ($width, $nc, $max)

Return the width of the filename column - the terminal width left over after
C<$nc> data columns, raised to a minimum which keeps a basename readable. The
column is never wider than C<$max>, the longest short filename. In a terminal
too narrow for the table the rows overflow and wrap rather than losing their
filenames.

=head2 _flag_uncoverable ($entry, $uncoverable, $counts)

Apply parsed uncoverable marks to a coverage entry. A mark with an element
index flags that element and a mark without one, from an C<all> comment,
flags them all.

=head2 _resolve_condition_uncoverable ($marks, $type)

Resolve condition uncoverable marks to truth-table row indexes for the
condition type C<$type>. A C<< when:<inputs> >> mark resolves to the row
whose operand values match and a deprecated type word to its fixed row.
Marks naming no row are dropped here and warned about at report time.

=head2 _uncoverable_pair ($criterion, $pair, $has_type, $context)

Validate a C<pair:> attribute, which applies only to mcdc, and return an
arrayref holding the zero-based index of the condition it names.

=head2 _uncoverable_when ($criterion, $patterns, $has_type, $context)

Validate a C<when:> attribute, which applies only to conditions, and return
its comma-separated patterns as C<when:> marks for later resolution.

=head2 _uncoverable_class ($class, $context)

Return C<$class> if it is a known uncoverable class, otherwise warn and
return nothing.

=head2 _uncoverable_counts ($count, $context)

Parse a C<count:> attribute, expanding ranges, and return the counts as an
arrayref. Counts below one warn and invalidate the comment.

=head2 _uncoverable_details ($criterion, $info, $file, $line)

Parse the attributes of one uncoverable comment and return its counts,
types, class and note. Invalid attributes warn, giving the file and line,
and invalidate the comment.

=head2 _derive_mcdc ($self, $cover, $uncoverable = {})

Derive mcdc coverage for every file from its condition truth tables. The
condition pairs for each decision come from the analyser, decisions too wide
to analyse are flagged and warned about, and explicit uncoverable mcdc
markers are merged with conditions the analyser excused.

=head2 _mcdc_uncoverable ($unc, $file, $line, $n, $total)

Return the per-column uncoverable vector for one mcdc decision, or undef
when it has no markers. A marker with a column marks that condition and
one without marks every column.

=head2 _file_digest ($r, $file)

Return the digest recorded for C<$file> in run C<$r>, or undef, logging the
miss unless the file is one expected to have no digest.

=head2 _lib_preferred ($self, $file)

Under C<prefer_lib>, return the F<lib> path for a F<blib> file when it
exists, otherwise return C<$file> unchanged.

=head2 _choose_canonical_files ($self, $runs, $digests, $uncoverable)

Pick a canonical name for content recorded under more than one name - a copy
or a symlink run from a directory deleted before the report is built. When
names compete for a digest, prefer a path that still exists, outside the
temp directory and relative to the project tree, so a vanished alias cannot
become the reported name and hide the real file.

=head2 _cover_file

Merge one file's coverage data from one run into the cover structure, keyed
by the canonical name for the file's digest. Parse the file's uncoverable
comments the first time its digest is seen and dispatch each criterion to
its C<add_*> method. Die when L</_check_counts> finds a bad count for a
criterion, or L</_check_vector_counts> finds a bad count of an observed MC/DC
vector.

=head2 _check_counts ($counts, $criterion, $file)

Die unless the counts of C<$criterion> for C<$file> in a run are an array of
non-negative integers, or for branch and condition an array of arrays of
non-negative integers. A count may be undefined, as may a branch or condition
entry, and an integer may be a string of digits. Ignore the counts of C<time>.

=head2 _check_vector_counts ($vectors, $file)

Die unless the observed MC/DC vectors of C<$file> in a run are an array of
hashes whose values are non-negative integers. The array may be undefined, as
may an entry or a count, and an integer may be a string of digits. Ignore the
keys of a hash.

=head2 _uncoverable_mark_warnings ($criterion, $slot, $entry, $file, $line, $n)

Return warnings for uncoverable marks that name no row of their entry, such
as C<condition false> on C<//> or an unmatched C<when:>, including
deprecation warnings for condition type words.

=head2 _warn_unmatched_uncoverable ($self, $cover, $uncoverable, $digests)

Warn, in a stable order, about uncoverable comments that matched no coverage
and about marks that do not apply to the construct they annotate.

=head2 _sorted_run_keys ($self)

Return the run keys sorted as L</run_keys> describes. The start times are
read without dereferencing the runs, since a run can be undef (as
self-coverage runs produce) and autovivifying it would stop
L</objectify_cover> deleting it.

=head1 SEE ALSO

L<Devel::Cover>, L<Devel::Cover::DB::File>

=head1 LICENCE

Copyright 2001-2026, Paul Johnson (paul@pjcj.net)

This software is free.  It is licensed under the same terms as Perl itself.

The latest version of this software should be available from my homepage:
L<https://pjcj.net>

=cut
