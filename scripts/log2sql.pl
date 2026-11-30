#!/usr/bin/perl
#
# Converts nginx access logs into aggregated billing data.
#
# Output (in --out-dir) is a set of tab separated dumps and psql scripts that load
# them with \copy only - no UPDATE / INSERT is generated:
#   YYYY-MM-DD.sql       closed day: hour + day rows (log_ip_aggr, log_aggr), finished log files
#   YYYY-MM.month.sql    closed month: month rows (log_ip_aggr, log_aggr)
# Every script is one transaction; `ls *.sql | sort` gives the correct import order.
#
# Only closed periods are exported:
#   - a period is closed when the input contains a line at least --grace seconds after
#     the end of the period (nginx logs are not strictly ordered), or when the period
#     ends before --until (the caller states that the input is complete up to that time;
#     --until never closes anything after the last day present in the input)
#   - data of a period that is still open is not exported at all; a later run picks it
#     up again from the logs (lines older than the last loaded day are skipped)
#   - month summary is built in memory; if a part of the month is already in the database,
#     the month aggregation is seeded from its day rows, so the month can be loaded by COPY
#
# All input files are processed as one stream (sorted by their first timestamp),
# so input can be split by days, months or not at all.
#
# Periods are wall-clock time of the log (the timezone offset is ignored, as before).

use warnings;
use strict;
use open qw(:std :utf8);
use utf8;
use Getopt::Long;
use DBI;
use File::Path;
use File::Spec;
use File::Basename;
use Digest::MD5;
use Time::Local qw(timegm);
use POSIX qw(strftime);

my $outdir = '.';
my (@logfiles, $dbuser, $dbhost, $dbdatabase, $dbpassword, $until);
my $dbport = 5432;
my $grace = 900;
my $ignore = qr/\.(gif|jpg|jpeg|tiff|png|js|css|eot|ico|svg)$/;

my %MONTH_NUM = (Jan => 1, Feb => 2, Mar => 3, Apr => 4, May => 5, Jun => 6,
                 Jul => 7, Aug => 8, Sep => 9, Oct => 10, Nov => 11, Dec => 12);

GetOptions (
            'in-files=s{1,}' => \@logfiles,
            'out-dir=s' => \$outdir,
            'db-user=s' => \$dbuser,
            'db-host=s' => \$dbhost,
            'db-database=s' => \$dbdatabase,
            'db-password=s' => \$dbpassword,
            'db-port=i' => \$dbport,
            'until=s' => \$until,   # input is complete before this time: YYYY-MM-DD[ HH:MM[:SS]]
            'grace=i' => \$grace,   # seconds after the end of a period needed to consider it closed
        ) or die "Invalid arguments\n";

die "No input files (--in-files)\n" unless @logfiles;

my $until_epoch;
if(defined $until){
  my ($y, $m, $d, $H, $M, $S) = $until =~ /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/
    or die "Invalid --until '$until', expected YYYY-MM-DD[ HH:MM[:SS]]\n";
  $until_epoch = timegm($S // 0, $M // 0, $H // 0, $d, $m - 1, $y);
}

my $dbi = DBI->connect("dbi:Pg:host=$dbhost;database=$dbdatabase;port=$dbport", $dbuser, $dbpassword, { RaiseError => 1, AutoCommit => 0, ReadOnly => 1 });
die "Unable to connect to database\n" unless $dbi;

File::Path::mkpath($outdir) unless -d $outdir;

# ------------------------------------------------------------------ database state

my ($next_file_id) = $dbi->selectrow_array('SELECT COALESCE(MAX(file_id), 0) + 1 FROM log_files');
my %known_files = map { $_->[0] => 1 } @{$dbi->selectall_arrayref('SELECT file_name FROM log_files')};

my @services = map { +{id => $_->[0], reg => qr/$_->[1]/} }
               @{$dbi->selectall_arrayref('SELECT service_id, prefix FROM services ORDER BY service_id')};

my %tokens;
for my $r (@{$dbi->selectall_arrayref(q{
    SELECT token_id, token,
           to_char(start_date, 'YYYY-MM-DD HH24:MI:SS'),
           to_char(end_date, 'YYYY-MM-DD HH24:MI:SS')
    FROM user_tokens})}){
  $tokens{$r->[1]} = {id => $r->[0], start => parse_db_ts($r->[2]), end => parse_db_ts($r->[3])};
}

# ip => [[endpoint_id, start], ...]  (same condition as the former SQL join)
my %endpoints;
for my $r (@{$dbi->selectall_arrayref(q{
    SELECT endpoint_id, host(ip), to_char(start_date, 'YYYY-MM-DD HH24:MI:SS')
    FROM user_endpoints
    WHERE is_active = TRUE AND start_date IS NOT NULL
      AND masklen(ip) = CASE family(ip) WHEN 4 THEN 32 ELSE 128 END})}){
  push @{$endpoints{$r->[1]}}, [$r->[0], parse_db_ts($r->[2])];
}

# end of the last loaded day - everything before is already in the database
my ($loaded_until) = $dbi->selectrow_array(q{
    SELECT to_char(MAX(period_end_date), 'YYYY-MM-DD HH24:MI:SS')
    FROM log_ip_aggr
    WHERE period_level = 'day'});
$loaded_until = parse_db_ts($loaded_until);
print STDERR "INFO: data loaded until ", ($loaded_until ? fmt($loaded_until) : 'nothing (empty database)'), "\n";

# ------------------------------------------------------------------ aggregation state
#
# ip aggregation key:    "ip\tservice_id\ttoken_used"      (\N = all ips / all services)
#   token_used=t ... all requests, token_used=f ... requests without a valid token
# log_aggr key:          "endpoint_id\ttoken_id\tservice_id"
# value:                 [requests, units, body_bytes_sent]

my %days;      # day start => {hours => {hour start => {ip => {}, aggr => {}}}}
my %months;    # month start => {ip => {}, aggr => {}, legacy => 0|1}
my $flushed_until = $loaded_until // 0;   # days before this are exported (or in database)
my $max_seen = 0;
my %stats = (already_loaded => 0, late => 0, open => 0);
my @files;     # per input file info, see process_file

seed_months();
$dbi->disconnect();

# ------------------------------------------------------------------ processing

my %first_time = map { $_ => first_timestamp($_) } @logfiles;
for my $log_file_path (sort { $first_time{$a} <=> $first_time{$b} } @logfiles) {
  process_file($log_file_path);
}

my $horizon = $max_seen - $grace;
if(defined $until_epoch && $max_seen){
  # --until can close periods only up to the end of the last day present in the input
  # (no new data => nothing is closed, e.g. when all input files were skipped)
  my $last_day_end = $max_seen - $max_seen % 86400 + 86400;
  my $until_horizon = $until_epoch < $last_day_end ? $until_epoch : $last_day_end;
  $horizon = $until_horizon if $until_horizon > $horizon;
}
flush_closed($horizon);

for my $d (sort { $a <=> $b } keys %days){
  my $cnt = 0;
  $cnt += $_->{ip}->{"\\N\t\\N\tt"}->[0] // 0 for values %{$days{$d}->{hours}};
  print STDERR "INFO: day ", fmt_day($d), " is not closed - not exported ($cnt requests)\n";
}
for my $m (sort { $a <=> $b } keys %months){
  print STDERR "INFO: month ", fmt_month($m), " is not closed - not exported\n";
}
print STDERR "INFO: $stats{already_loaded} lines skipped - already in database\n" if $stats{already_loaded};
print STDERR "WARNING: $stats{late} lines dropped - their period was already closed (increase --grace?)\n" if $stats{late};
print STDERR "INFO: horizon (closed before): ", ($horizon > 0 ? fmt($horizon) : '-'), "\n";


sub process_file {
  my $log_file_path = shift;
  my $log_file = basename($log_file_path);
  if($known_files{$log_file}){
    print STDERR "ERROR: skipping $log_file - file exists in database\n";
    return;
  }
  my $file = {name => $log_file, lines_read => 0, lines_valid => 0, done => 0, last_day => undef};
  push @files, $file;
  print STDERR "INFO: Start processing $log_file_path\n";
  open my $log, '<', $log_file_path or die "Could not open $log_file_path: $!";
  my $checked_hour = 0;
  my %epoch_cache;
  while(my $line = <$log>){
    $file->{lines_read}++;
    $line =~ s/\n$//;
    my $escapedline = $line;
    $escapedline =~ s/\\/\\\\/g;
    $escapedline =~ s/^message repeated.*?\[ *(.*)\]$/$1/;

    # every line with a valid time moves the horizon (also lines that are not billed),
    # it is an evidence that earlier periods are closed
    my ($line_time_local) = $escapedline =~ /^[0-9.]+ - [^\s]+ \[(\d{2}\/\w{3}\/\d{4}:\d{2}:\d{2}:\d{2})/;
    next unless $line_time_local;
    my $time = parse_log_time($line_time_local, \%epoch_cache);
    next unless defined $time;
    if($time > $max_seen){
      $max_seen = $time;
      # check closed periods once per hour of log time
      my $max_hour = $max_seen - $max_seen % 3600;
      if($max_hour != $checked_hour){
        $checked_hour = $max_hour;
        flush_closed($max_seen - $grace);
      }
    }

    my ($remote_addr, $remote_user, $time_local, $method, $request, $protocol, $status, $body_bytes_sent, $http_referer, $http_user_agent, $billing) =
        $escapedline =~ /^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) - ([^\s]+) \[(\d{2}\/\w{3}\/\d{4}:\d{2}:\d{2}:\d{2} \+\d{4})\] +"([A-Z]+) ([^" ]*) ([^" ]*)" (2\d\d) ([-\d]*) "([^"]*)" "([^"]*)" [^\s]* [^\s]* [^\s].*?(billing.*)$/;
    next unless $status;
    next if $request =~ $ignore;

    my $service_id;
    for my $service (@services){
      if($request =~ $service->{reg}){
        $service_id = $service->{id};
        last if $service_id > 0;
      }
    }
    next unless defined $service_id;

    if($loaded_until && $time < $loaded_until){
      $stats{already_loaded}++;
      next;
    }
    if($time < $flushed_until){
      $stats{late}++;
      next;
    }

    $billing = " $billing ";
    my ($unit) = $billing =~ / billing:infclen=([^ ]*) /;
    my ($token) = $billing =~ / billing:token=([^ ]*) /;
    $unit = 0 unless $unit && $unit =~ /^\d+$/;
    $body_bytes_sent = 0 unless $body_bytes_sent =~ /^\d+$/;
    my $token_id = get_token_id($token, $time);

    my $day = $time - $time % 86400;
    my $hour = $time - $time % 3600;
    my $h = $days{$day}->{hours}->{$hour} //= {ip => {}, aggr => {}};

    for my $ip ($remote_addr, '\N') {
      for my $service ($service_id, '\N'){
        add($h->{ip}, "$ip\t$service\tt", $unit, $body_bytes_sent);
        add($h->{ip}, "$ip\t$service\tf", $unit, $body_bytes_sent) unless defined $token_id;
      }
    }
    if(defined $token_id){
      add($h->{aggr}, "\\N\t$token_id\t$_", $unit, $body_bytes_sent) for ($service_id, '\N');
    }

    $file->{lines_valid}++;
    $file->{first_line_checksum} //= Digest::MD5::md5_hex($line);
    $file->{last_line} = $line;
    $file->{last_day} = $day if !defined $file->{last_day} || $day > $file->{last_day};
  }
  close $log;
  $file->{last_read_line_checksum} = Digest::MD5::md5_hex($file->{last_line}) if defined $file->{last_line};
  delete $file->{last_line};
  $file->{done} = 1;
  print STDERR "INFO: Finished processing $log_file_path ($file->{lines_read} lines, $file->{lines_valid} new valid)\n";
}


# export all days and months that end before $horizon
sub flush_closed {
  my $horizon = shift;
  for my $d (sort { $a <=> $b } keys %days){
    last if $d + 86400 > $horizon;
    flush_day($d);
  }
  for my $m (sort { $a <=> $b } keys %months){
    my $end = month_end($m);
    next if $end > $horizon;
    next if grep { $_ >= $m && $_ < $end } keys %days;
    flush_month($m);
  }
}


sub flush_day {
  my $d = shift;
  my $day = delete $days{$d};
  my $end = $d + 86400;
  my $name = fmt_day($d);
  print STDERR "INFO: exporting closed day $name\n";
  my %day_ip;
  my %day_tokens;

  my $ip_file = "$name.ip_aggr.tsv";
  my $aggr_file = "$name.aggr.tsv";
  open my $ip_fh, '>', File::Spec->catfile($outdir, $ip_file) or die "Could not open $ip_file: $!";
  open my $aggr_fh, '>', File::Spec->catfile($outdir, $aggr_file) or die "Could not open $aggr_file: $!";

  for my $hs (sort { $a <=> $b } keys %{$day->{hours}}){
    my $h = $day->{hours}->{$hs};
    print_ip_rows($ip_fh, $h->{ip}, $hs, $hs + 3600, 'hour');
    print_aggr_rows($aggr_fh, {%{$h->{aggr}}, %{endpoint_rows($h->{ip}, $hs)}}, $hs, $hs + 3600, 'hour');
    merge(\%day_ip, $h->{ip});
    merge(\%day_tokens, $h->{aggr});
  }
  my $day_endpoints = endpoint_rows(\%day_ip, $d);
  print_ip_rows($ip_fh, \%day_ip, $d, $end, 'day');
  print_aggr_rows($aggr_fh, {%day_tokens, %$day_endpoints}, $d, $end, 'day');
  close $ip_fh;
  close $aggr_fh;

  # month aggregation
  my $ms = month_start($d);
  my $month = $months{$ms} //= {ip => {}, aggr => {}, legacy => 0};
  merge($month->{ip}, \%day_ip);
  merge($month->{aggr}, \%day_tokens);
  merge($month->{aggr}, $day_endpoints);

  $flushed_until = $end if $end > $flushed_until;

  my $start_sql = fmt($d);
  open my $sql, '>', File::Spec->catfile($outdir, "$name.sql") or die "Could not open $name.sql: $!";
  print $sql "-- $name: hour and day aggregations (generated by log2sql.pl)
\\set ON_ERROR_STOP on
\\cd :workingdir
BEGIN;
DO \$\$ BEGIN RAISE NOTICE 'IMPORTING DAY $name [%]', clock_timestamp(); END; \$\$;
DO \$\$ BEGIN
  IF EXISTS (SELECT 1 FROM log_ip_aggr WHERE period_level = 'day' AND period_start_date = '$start_sql') THEN
    RAISE EXCEPTION 'day $name is already loaded';
  END IF;
END; \$\$;
\\copy log_ip_aggr(period_start_date, period_end_date, period_level, ip, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent, token_used) FROM '$ip_file'
\\copy log_aggr(period_start_date, period_end_date, period_level, endpoint_id, token_id, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent) FROM '$aggr_file'
";
  my $files_file = record_finished_files($d);
  print $sql "\\copy log_files(file_id, file_name, first_line_checksum, last_read_line_checksum, lines_read, lines_valid, tail, status) FROM '$files_file'
DO \$\$ BEGIN PERFORM setval(pg_get_serial_sequence('log_files', 'file_id'), (SELECT MAX(file_id) FROM log_files)); END; \$\$;
" if $files_file;
  print $sql "COMMIT;\n";
  close $sql;
}


sub flush_month {
  my $m = shift;
  my $month = delete $months{$m};
  my $name = fmt_month($m);
  my $end = month_end($m);
  print STDERR "INFO: exporting closed month $name\n";
  my $ip_file = "$name.month.ip_aggr.tsv";
  my $aggr_file = "$name.month.aggr.tsv";
  open my $ip_fh, '>', File::Spec->catfile($outdir, $ip_file) or die "Could not open $ip_file: $!";
  open my $aggr_fh, '>', File::Spec->catfile($outdir, $aggr_file) or die "Could not open $aggr_file: $!";
  print_ip_rows($ip_fh, $month->{ip}, $m, $end, 'month');
  print_aggr_rows($aggr_fh, $month->{aggr}, $m, $end, 'month');
  close $ip_fh;
  close $aggr_fh;

  my $start_sql = fmt($m);
  my $existing = $month->{legacy}
    ? "-- partial month rows created by the former import (incremental UPDATEs) are replaced
DELETE FROM log_ip_aggr WHERE period_level = 'month' AND period_start_date = '$start_sql';
DELETE FROM log_aggr WHERE period_level = 'month' AND period_start_date = '$start_sql';"
    : "DO \$\$ BEGIN
  IF EXISTS (SELECT 1 FROM log_ip_aggr WHERE period_level = 'month' AND period_start_date = '$start_sql') THEN
    RAISE EXCEPTION 'month $name is already loaded';
  END IF;
END; \$\$;";
  open my $sql, '>', File::Spec->catfile($outdir, "$name.month.sql") or die "Could not open $name.month.sql: $!";
  print $sql "-- $name: month aggregations (generated by log2sql.pl)
\\set ON_ERROR_STOP on
\\cd :workingdir
BEGIN;
DO \$\$ BEGIN RAISE NOTICE 'IMPORTING MONTH $name [%]', clock_timestamp(); END; \$\$;
$existing
\\copy log_ip_aggr(period_start_date, period_end_date, period_level, ip, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent, token_used) FROM '$ip_file'
\\copy log_aggr(period_start_date, period_end_date, period_level, endpoint_id, token_id, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent) FROM '$aggr_file'
COMMIT;
";
  close $sql;
}


# Input files whose data are all exported are recorded in log_files (so they are skipped next time).
# Files with data in an open period are not recorded - they are read again by the next run.
# Returns the name of the dump file or undef.
sub record_finished_files {
  my $d = shift;
  return unless defined $d;
  my @finished = grep { $_->{done} && !$_->{recorded} && defined $_->{last_day} && $_->{last_day} <= $d } @files;
  return unless @finished;
  my $files_file = fmt_day($d).".log_files.tsv";
  open my $fh, '>', File::Spec->catfile($outdir, $files_file) or die "Could not open $files_file: $!";
  for my $f (@finished){
    print $fh join("\t", $next_file_id++, $f->{name}, $f->{first_line_checksum}, $f->{last_read_line_checksum},
                         $f->{lines_read}, $f->{lines_valid}, 'f', 'IMPORTED'), "\n";
    $f->{recorded} = 1;
  }
  close $fh;
  return $files_file;
}


# Months that are partially (or completely) loaded at day level, but have no valid month rows:
# month aggregation is initialized from day rows in the database.
sub seed_months {
  return unless $loaded_until;
  my %to_seed;  # month start => legacy flag
  # months with day rows and without month rows (e.g. failed month import)
  for my $r (@{$dbi->selectall_arrayref(q{
      SELECT DISTINCT to_char(date_trunc('month', d.period_start_date), 'YYYY-MM-DD HH24:MI:SS')
      FROM log_ip_aggr d
      WHERE d.period_level = 'day' AND d.ip IS NULL AND d.service_id IS NULL
        AND NOT EXISTS (SELECT 1 FROM log_ip_aggr m
                        WHERE m.period_level = 'month'
                          AND m.period_start_date = date_trunc('month', d.period_start_date))})}){
    $to_seed{parse_db_ts($r->[0])} = 0;
  }
  # month of the last loaded day - month rows can exist only from the former incremental import
  my $open_month = month_start($loaded_until);
  if($open_month != $loaded_until){
    my ($cnt) = $dbi->selectrow_array(q{
        SELECT COUNT(1) FROM log_ip_aggr WHERE period_level = 'month' AND period_start_date = ?}, undef, fmt($open_month));
    if($cnt){
      print STDERR "WARNING: month ", fmt_month($open_month), " has partial month rows from the former import - they will be replaced\n";
      $to_seed{$open_month} = 1;
    } else {
      $to_seed{$open_month} //= 0;
    }
  }
  for my $m (sort { $a <=> $b } keys %to_seed){
    my $end = month_end($m);
    print STDERR "INFO: seeding month ", fmt_month($m), " from day rows in database\n";
    my $month = $months{$m} = {ip => {}, aggr => {}, legacy => $to_seed{$m}};
    for my $r (@{$dbi->selectall_arrayref(q{
        SELECT COALESCE(host(ip), '\N'), COALESCE(service_id::text, '\N'), CASE WHEN token_used THEN 't' ELSE 'f' END,
               SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent)
        FROM log_ip_aggr
        WHERE period_level = 'day' AND period_start_date >= ? AND period_start_date < ?
        GROUP BY 1, 2, 3}, undef, fmt($m), fmt($end))}){
      $month->{ip}->{join("\t", @$r[0..2])} = [@$r[3..5]];
    }
    for my $r (@{$dbi->selectall_arrayref(q{
        SELECT COALESCE(endpoint_id::text, '\N'), COALESCE(token_id::text, '\N'), COALESCE(service_id::text, '\N'),
               SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent)
        FROM log_aggr
        WHERE period_level = 'day' AND period_start_date >= ? AND period_start_date < ?
        GROUP BY 1, 2, 3}, undef, fmt($m), fmt($end))}){
      $month->{aggr}->{join("\t", @$r[0..2])} = [@$r[3..5]];
    }
    flush_month($m) if $end <= $loaded_until;
  }
}


# endpoint rows (log_aggr) from ip rows without tokens, endpoint must be active at period start
sub endpoint_rows {
  my ($ip_data, $start) = @_;
  my %rows;
  for my $key (keys %$ip_data){
    my ($ip, $service, $token_used) = split /\t/, $key;
    next if $token_used eq 't' or $ip eq '\N' or !$endpoints{$ip};
    for my $ep (@{$endpoints{$ip}}){
      next if $ep->[1] > $start;
      my $r = $rows{"$ep->[0]\t\\N\t$service"} //= [0, 0, 0];
      $r->[$_] += $ip_data->{$key}->[$_] for 0..2;
    }
  }
  return \%rows;
}

sub print_ip_rows {
  my ($fh, $data, $start, $end, $level) = @_;
  my ($s, $e) = (fmt($start), fmt($end));
  for my $key (sort keys %$data){
    my ($ip, $service, $token_used) = split /\t/, $key;
    print $fh join("\t", $s, $e, $level, $ip, $service, @{$data->{$key}}, $token_used), "\n";
  }
}

sub print_aggr_rows {
  my ($fh, $data, $start, $end, $level) = @_;
  my ($s, $e) = (fmt($start), fmt($end));
  for my $key (sort keys %$data){
    print $fh join("\t", $s, $e, $level, $key, @{$data->{$key}}), "\n";
  }
}

sub add {
  my ($data, $key, $unit, $bytes) = @_;
  my $r = $data->{$key} //= [0, 0, 0];
  $r->[0] += 1;
  $r->[1] += $unit;
  $r->[2] += $bytes;
}

sub merge {
  my ($dst, $src) = @_;
  for my $key (keys %$src){
    my $r = $dst->{$key} //= [0, 0, 0];
    $r->[$_] += $src->{$key}->[$_] for 0..2;
  }
}

sub get_token_id {
  my ($token, $time) = @_;
  return unless $token;
  return if $token eq '-';
  my $t = $tokens{$token};
  return unless $t;
  return if defined $t->{start} && $t->{start} > $time;
  return if defined $t->{end} && $t->{end} < $time;
  return $t->{id};
}

# '01/Jul/2021:13:05:59 +0200' -> wall-clock time as epoch (offset ignored)
sub parse_log_time {
  my ($time_local, $cache) = @_;
  my ($d, $mon, $y, $H, $M, $S) = $time_local =~ m{^(\d{2})/(\w{3})/(\d{4}):(\d{2}):(\d{2}):(\d{2})} or return;
  my $hour_key = "$y$mon$d$H";
  my $hour = $cache->{$hour_key} //= do {
    return unless $MONTH_NUM{$mon};
    timegm(0, 0, $H, $d, $MONTH_NUM{$mon} - 1, $y);
  };
  return $hour + $M * 60 + $S;
}

sub first_timestamp {
  my $path = shift;
  open my $fh, '<', $path or die "Could not open $path: $!";
  while(my $line = <$fh>){
    if($line =~ /^[0-9.]+ - [^\s]+ \[(\d{2}\/\w{3}\/\d{4}:\d{2}:\d{2}:\d{2})/){
      my $t = parse_log_time($1, {});
      if(defined $t){ close $fh; return $t; }
    }
  }
  close $fh;
  return 0;
}

sub parse_db_ts {
  my $ts = shift;
  return undef unless defined $ts;  # explicit undef - used in hash constructors
  my ($y, $m, $d, $H, $M, $S) = $ts =~ /^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})/ or die "Unexpected timestamp '$ts'\n";
  return timegm($S, $M, $H, $d, $m - 1, $y);
}

sub month_start {
  my @t = gmtime(shift);
  return timegm(0, 0, 0, 1, $t[4], $t[5] + 1900);
}

sub month_end {
  my @t = gmtime(shift);
  my ($y, $m) = ($t[5] + 1900, $t[4] + 1);
  ($y, $m) = $m == 12 ? ($y + 1, 1) : ($y, $m + 1);
  return timegm(0, 0, 0, 1, $m - 1, $y);
}

sub fmt { strftime('%Y-%m-%d %H:%M:%S', gmtime(shift)) }
sub fmt_day { strftime('%Y-%m-%d', gmtime(shift)) }
sub fmt_month { strftime('%Y-%m', gmtime(shift)) }
