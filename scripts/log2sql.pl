#!/usr/bin/perl
#
# Converts nginx access logs into aggregated billing data.
#
# Perl aggregates only hours; everything above is computed in the database:
#   - hour rows (log_ip_aggr, log_aggr tokens + endpoints) are loaded by \copy
#   - day rows are INSERT ... SELECT from the hour rows of the day
#   - month rows are INSERT ... SELECT from the day rows of the month
# No UPDATE is generated. Memory of this script = hours that are still open (usually 1-2).
#
# Output (in --out-dir):
#   YYYY-MM-DD.sql       closed day: \copy hours, insert day, record finished log files
#   YYYY-MM.month.sql    closed month: delete + insert month rows (from day rows in the database)
# Every script is one transaction; `ls *.sql | sort` gives the correct import order.
#
# Only closed periods are exported:
#   - a period is closed when the input contains a line (any line with a valid time) at least
#     --grace seconds after the end of the period (nginx logs are not strictly ordered),
#     or when the period ends before --until (the caller states that the input is complete
#     up to that time; --until never closes anything after the last day present in the input)
#   - data of a day that is still open is not exported at all; a later run reads it again
#     from the logs (lines older than the last loaded day are skipped)
#   - a line that comes after its hour was closed is dropped (counted as "late")
#
# --reimport YYYY-MM-DD | YYYY-MM replaces an already loaded day / month instead:
#   reimport-<period>.sql deletes hour + day rows of the period, loads new hours, inserts days
#   and, when the month is closed, recomputes the month rows (other days are taken from the database)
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
my (@logfiles, $dbuser, $dbhost, $dbdatabase, $dbpassword, $until, $reimport);
my $dbport = 5432;
my $grace = 900;
my $work_mem = '512MB';   # for month aggregation (GROUP BY of all day rows of a month)
my $ignore = qr/\.(gif|jpg|jpeg|tiff|png|js|css|eot|ico|svg)$/;

my %MONTH_NUM = (Jan => 1, Feb => 2, Mar => 3, Apr => 4, May => 5, Jun => 6,
                 Jul => 7, Aug => 8, Sep => 9, Oct => 10, Nov => 11, Dec => 12);

my $IP_COLUMNS = 'period_start_date, period_end_date, period_level, ip, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent, token_used';
my $AGGR_COLUMNS = 'period_start_date, period_end_date, period_level, endpoint_id, token_id, service_id, cnt_requests, cnt_units, cnt_body_bytes_sent';

GetOptions (
            'in-files=s{1,}' => \@logfiles,
            'out-dir=s' => \$outdir,
            'db-user=s' => \$dbuser,
            'db-host=s' => \$dbhost,
            'db-database=s' => \$dbdatabase,
            'db-password=s' => \$dbpassword,
            'db-port=i' => \$dbport,
            'until=s' => \$until,       # input is complete before this time: YYYY-MM-DD[ HH:MM[:SS]]
            'grace=i' => \$grace,       # seconds after the end of a period needed to consider it closed
            'reimport=s' => \$reimport, # YYYY-MM-DD or YYYY-MM: replace this (already loaded) period
            'work-mem=s' => \$work_mem, # PostgreSQL work_mem for month aggregation
        ) or die "Invalid arguments\n";

die "No input files (--in-files)\n" unless @logfiles;

my $until_epoch;
if(defined $until){
  my ($y, $m, $d, $H, $M, $S) = $until =~ /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/
    or die "Invalid --until '$until', expected YYYY-MM-DD[ HH:MM[:SS]]\n";
  $until_epoch = timegm($S // 0, $M // 0, $H // 0, $d, $m - 1, $y);
}

# reimport mode: only lines inside [$re_start, $re_end) are read, the input is considered complete
my ($re_start, $re_end);
if(defined $reimport){
  my ($y, $m, $d) = $reimport =~ /^(\d{4})-(\d{2})(?:-(\d{2}))?$/
    or die "Invalid --reimport '$reimport', expected YYYY-MM-DD or YYYY-MM\n";
  $re_start = timegm(0, 0, 0, $d // 1, $m - 1, $y);
  $re_end = defined $d ? $re_start + 86400 : month_end($re_start);
  die "--until can not be combined with --reimport\n" if defined $until;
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

# ip => [[endpoint_id, start], ...]  (same condition as the day / month SQL, see sql_days)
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

my %hours;           # open hours: hour start => {ip => {}, aggr => {}}
my %day_out;         # days with exported hours: day start => {ip_fh, aggr_fh, ip_file, aggr_file}
my %months_pending;  # months that get month rows when closed
my $flushed_until = $loaded_until // 0;   # hours before this are exported (or in database)
my $max_seen = 0;
my %stats = (already_loaded => 0, late => 0, outside => 0);
my @files;           # per input file info, see process_file
my @reimport_days;   # reimport mode: [day start, ip file, aggr file]

if(defined $reimport){
  die "Period $reimport is not loaded in the database yet (loaded until ".($loaded_until ? fmt($loaded_until) : '-')."), use the normal import\n"
    unless $loaded_until && $re_end <= $loaded_until;
  $flushed_until = $re_start;
} else {
  find_pending_months();
}
$dbi->disconnect();

# ------------------------------------------------------------------ processing

# skip files that were last written before the data already in the database (or before the reimported period);
# one day margin: mtime is real time, period bounds are wall-clock time of the log
my $skip_before = defined $reimport ? $re_start : $loaded_until;
if($skip_before){
  my @old = grep { (stat $_)[9] < $skip_before - 86400 } @logfiles;
  if(@old){
    my %old = map { $_ => 1 } @old;
    @logfiles = grep { !$old{$_} } @logfiles;
    print STDERR "INFO: ", scalar(@old), " input files skipped - last modified before ", fmt($skip_before - 86400), "\n";
  }
}
my %first_time = map { $_ => first_timestamp($_) } @logfiles;
if(defined $reimport){
  my @later = grep { $first_time{$_} >= $re_end } @logfiles;
  @logfiles = grep { $first_time{$_} < $re_end } @logfiles;
  print STDERR "INFO: ", scalar(@later), " input files skipped - they start after the reimported period\n" if @later;
}
for my $log_file_path (sort { $first_time{$a} <=> $first_time{$b} } @logfiles) {
  process_file($log_file_path);
}

my $horizon = $max_seen - $grace;
if(defined $reimport){
  $horizon = $re_end;
} elsif(defined $until_epoch && $max_seen){
  # --until can close periods only up to the end of the last day present in the input
  # (no new data => nothing is closed, e.g. when all input files were skipped)
  my $last_day_end = $max_seen - $max_seen % 86400 + 86400;
  my $until_horizon = $until_epoch < $last_day_end ? $until_epoch : $last_day_end;
  $horizon = $until_horizon if $until_horizon > $horizon;
}
flush_closed($horizon);
write_reimport_sql() if defined $reimport;

my %open_days;
$open_days{$_ - $_ % 86400} += $hours{$_}->{ip}->{"\\N\t\\N\tt"}->[0] // 0 for keys %hours;
$open_days{$_} //= 0 for keys %day_out;
for my $d (sort { $a <=> $b } keys %open_days){
  print STDERR "INFO: day ", fmt_day($d), " is not closed - not exported ($open_days{$d} requests in open hours)\n";
  unlink map { File::Spec->catfile($outdir, $day_out{$d}->{$_}) } qw/ip_file aggr_file/ if $day_out{$d};
}
for my $m (sort { $a <=> $b } keys %months_pending){
  print STDERR "INFO: month ", fmt_month($m), " is not closed - month rows not exported\n";
}
print STDERR "INFO: $stats{already_loaded} lines skipped - already in database\n" if $stats{already_loaded};
print STDERR "INFO: $stats{outside} lines skipped - outside of the reimported period\n" if $stats{outside};
print STDERR "WARNING: $stats{late} lines dropped - their hour was already closed (increase --grace?)\n" if $stats{late};
print STDERR "INFO: horizon (closed before): ", ($horizon > 0 ? fmt($horizon) : '-'), "\n";


sub process_file {
  my $log_file_path = shift;
  my $log_file = basename($log_file_path);
  if($known_files{$log_file} && !defined $reimport){
    print STDERR "INFO: skipping $log_file - already recorded in log_files\n";
    return;
  }
  my $file = {name => $log_file, lines_read => 0, lines_valid => 0, done => 0, last_day => undef};
  push @files, $file;
  print STDERR "INFO: Start processing $log_file_path\n";
  my $log = open_log($log_file_path);
  my $checked = 0;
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
      # check closed periods every 5 minutes of log time
      if($max_seen - $checked >= 300){
        $checked = $max_seen;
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

    if(defined $reimport){
      if($time < $re_start || $time >= $re_end){
        $stats{outside}++;
        next;
      }
    } elsif($loaded_until && $time < $loaded_until){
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

    my $hour = $time - $time % 3600;
    my $h = $hours{$hour} //= {ip => {}, aggr => {}};

    for my $ip ($remote_addr, '\N') {
      for my $service ($service_id, '\N'){
        add($h->{ip}, "$ip\t$service\tt", $unit, $body_bytes_sent);
        add($h->{ip}, "$ip\t$service\tf", $unit, $body_bytes_sent) unless defined $token_id;
      }
    }
    if(defined $token_id){
      add($h->{aggr}, "\\N\t$token_id\t$_", $unit, $body_bytes_sent) for ($service_id, '\N');
    }

    my $day = $time - $time % 86400;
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


# export all hours, days and months that end before $horizon
sub flush_closed {
  my $horizon = shift;
  for my $hs (sort { $a <=> $b } keys %hours){
    last if $hs + 3600 > $horizon;
    flush_hour($hs);
  }
  for my $d (sort { $a <=> $b } keys %day_out){
    last if $d + 86400 > $horizon;
    finish_day($d);
  }
  return if defined $reimport;
  for my $m (sort { $a <=> $b } keys %months_pending){
    my $end = month_end($m);
    next if $end > $horizon;
    next if grep { $_ >= $m && $_ < $end } keys %day_out;
    finish_month($m);
  }
}


# closed hour: rows are appended to the dump files of its day
sub flush_hour {
  my $hs = shift;
  my $h = delete $hours{$hs};
  my $d = $hs - $hs % 86400;
  my $out = $day_out{$d} //= do {
    my $name = fmt_day($d);
    my %o = (ip_file => "$name.ip_aggr.tsv", aggr_file => "$name.aggr.tsv");
    open $o{ip_fh}, '>', File::Spec->catfile($outdir, $o{ip_file}) or die "Could not open $o{ip_file}: $!";
    open $o{aggr_fh}, '>', File::Spec->catfile($outdir, $o{aggr_file}) or die "Could not open $o{aggr_file}: $!";
    \%o;
  };
  print_ip_rows($out->{ip_fh}, $h->{ip}, $hs, $hs + 3600, 'hour');
  print_aggr_rows($out->{aggr_fh}, {%{$h->{aggr}}, %{endpoint_rows($h->{ip}, $hs)}}, $hs, $hs + 3600, 'hour');
  $flushed_until = $hs + 3600 if $hs + 3600 > $flushed_until;
}


sub finish_day {
  my $d = shift;
  my $out = delete $day_out{$d};
  close $out->{ip_fh};
  close $out->{aggr_fh};
  my $name = fmt_day($d);

  if(defined $reimport){
    push @reimport_days, [$d, $out->{ip_file}, $out->{aggr_file}];
    return;
  }
  $months_pending{month_start($d)} = 1;

  print STDERR "INFO: exporting closed day $name\n";
  my $start_sql = fmt($d);
  open my $sql, '>', File::Spec->catfile($outdir, "$name.sql") or die "Could not open $name.sql: $!";
  print $sql "-- $name: hour and day aggregations (generated by log2sql.pl)
\\set ON_ERROR_STOP on
\\cd :workingdir
BEGIN;
DO \$\$ BEGIN RAISE NOTICE 'IMPORTING DAY $name [%]', clock_timestamp(); END; \$\$;
DO \$\$ BEGIN
  IF EXISTS (SELECT 1 FROM log_ip_aggr WHERE period_level IN ('hour', 'day')
               AND period_start_date >= '$start_sql' AND period_start_date < '".fmt($d + 86400)."') THEN
    RAISE EXCEPTION 'day $name is already loaded';
  END IF;
END; \$\$;
\\copy log_ip_aggr($IP_COLUMNS) FROM '$out->{ip_file}'
\\copy log_aggr($AGGR_COLUMNS) FROM '$out->{aggr_file}'
", sql_days($d, $d + 86400);
  my $files_file = record_finished_files($d);
  print $sql "\\copy log_files(file_id, file_name, first_line_checksum, last_read_line_checksum, lines_read, lines_valid, tail, status) FROM '$files_file'
DO \$\$ BEGIN PERFORM setval(pg_get_serial_sequence('log_files', 'file_id'), (SELECT MAX(file_id) FROM log_files)); END; \$\$;
" if $files_file;
  print $sql "COMMIT;\n";
  close $sql;
}


sub finish_month {
  my $m = shift;
  delete $months_pending{$m};
  my $name = fmt_month($m);
  print STDERR "INFO: exporting closed month $name\n";
  open my $sql, '>', File::Spec->catfile($outdir, "$name.month.sql") or die "Could not open $name.month.sql: $!";
  print $sql "-- $name: month aggregations from day rows (generated by log2sql.pl)
\\set ON_ERROR_STOP on
BEGIN;
DO \$\$ BEGIN RAISE NOTICE 'IMPORTING MONTH $name [%]', clock_timestamp(); END; \$\$;
SET LOCAL work_mem = '$work_mem';
", sql_month($m), "COMMIT;\n";
  close $sql;
}


# day rows of all days in [$start, $end) from hour rows in the database
sub sql_days {
  my ($start, $end) = map { fmt($_) } @_;
  return "-- day rows from hour rows
INSERT INTO log_ip_aggr($IP_COLUMNS)
SELECT date_trunc('day', period_start_date), date_trunc('day', period_start_date) + interval '1 day', 'day'::period_levels,
       ip, service_id, SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent), token_used
FROM log_ip_aggr
WHERE period_level = 'hour' AND period_start_date >= '$start' AND period_start_date < '$end'
GROUP BY date_trunc('day', period_start_date), ip, service_id, token_used;
-- token day rows from token hour rows
INSERT INTO log_aggr($AGGR_COLUMNS)
SELECT date_trunc('day', period_start_date), date_trunc('day', period_start_date) + interval '1 day', 'day'::period_levels,
       NULL, token_id, service_id, SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent)
FROM log_aggr
WHERE period_level = 'hour' AND token_id IS NOT NULL AND period_start_date >= '$start' AND period_start_date < '$end'
GROUP BY date_trunc('day', period_start_date), token_id, service_id;
-- endpoint day rows: requests without token, endpoint active since the start of the day
INSERT INTO log_aggr($AGGR_COLUMNS)
SELECT li.period_start_date, li.period_end_date, 'day'::period_levels,
       ue.endpoint_id, NULL, li.service_id, li.cnt_requests, li.cnt_units, li.cnt_body_bytes_sent
FROM log_ip_aggr li
  JOIN user_endpoints ue ON li.ip = ue.ip
WHERE li.period_level = 'day' AND li.period_start_date >= '$start' AND li.period_start_date < '$end'
  AND li.token_used = FALSE
  AND ue.is_active = TRUE AND ue.start_date <= li.period_start_date;
";
}


# month rows from day rows in the database (existing month rows are replaced)
sub sql_month {
  my $m = shift;
  my ($start, $end) = (fmt($m), fmt(month_end($m)));
  return "DELETE FROM log_ip_aggr WHERE period_level = 'month' AND period_start_date = '$start';
DELETE FROM log_aggr WHERE period_level = 'month' AND period_start_date = '$start';
INSERT INTO log_ip_aggr($IP_COLUMNS)
SELECT '$start', '$end', 'month'::period_levels,
       ip, service_id, SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent), token_used
FROM log_ip_aggr
WHERE period_level = 'day' AND period_start_date >= '$start' AND period_start_date < '$end'
GROUP BY ip, service_id, token_used;
INSERT INTO log_aggr($AGGR_COLUMNS)
SELECT '$start', '$end', 'month'::period_levels,
       endpoint_id, token_id, service_id, SUM(cnt_requests), SUM(cnt_units), SUM(cnt_body_bytes_sent)
FROM log_aggr
WHERE period_level = 'day' AND period_start_date >= '$start' AND period_start_date < '$end'
GROUP BY endpoint_id, token_id, service_id;
";
}


# reimport mode: one transaction deletes hour + day rows of the period, loads new hours,
# inserts days and recomputes the month (when it is closed)
sub write_reimport_sql {
  die "ERROR: no data for $reimport in the input files - nothing generated (database is not changed)\n"
    unless @reimport_days;
  my %exported = map { $_->[0] => 1 } @reimport_days;
  for(my $d = $re_start; $d < $re_end; $d += 86400){
    print STDERR "WARNING: day ", fmt_day($d), " has no data in the input - its rows will be deleted\n" unless $exported{$d};
  }
  my ($s, $e) = (fmt($re_start), fmt($re_end));
  my $m = month_start($re_start);
  my $month_closed = month_end($m) <= $loaded_until;
  my $sql_file = "reimport-$reimport.sql";
  open my $sql, '>', File::Spec->catfile($outdir, $sql_file) or die "Could not open $sql_file: $!";
  print $sql "-- reimport of $reimport (generated by log2sql.pl)
\\set ON_ERROR_STOP on
\\cd :workingdir
BEGIN;
DO \$\$ BEGIN RAISE NOTICE 'REIMPORTING $reimport [%]', clock_timestamp(); END; \$\$;
DELETE FROM log_ip_aggr WHERE period_level IN ('hour', 'day') AND period_start_date >= '$s' AND period_start_date < '$e';
DELETE FROM log_aggr WHERE period_level IN ('hour', 'day') AND period_start_date >= '$s' AND period_start_date < '$e';
";
  for my $r (@reimport_days){
    print $sql "\\copy log_ip_aggr($IP_COLUMNS) FROM '$r->[1]'\n",
               "\\copy log_aggr($AGGR_COLUMNS) FROM '$r->[2]'\n";
  }
  print $sql sql_days($re_start, $re_end);
  print $sql "-- month rows\nSET LOCAL work_mem = '$work_mem';\n", sql_month($m) if $month_closed;
  print $sql "COMMIT;\n";
  close $sql;
  print STDERR "INFO: reimport of $reimport written to $sql_file",
               ($month_closed ? " (incl. month ".fmt_month($m).")" : " (month is open - month rows are left to the normal import)"), "\n";
}


# Input files whose data are all exported are recorded in log_files (so they are skipped next time).
# Files with data in an open period are not recorded - they are read again by the next run.
# Returns the name of the dump file or undef.
sub record_finished_files {
  my $d = shift;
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


# Months that need month rows: the month of the last loaded day (rows from the former incremental
# import are replaced) and closed months with day rows but without month rows (e.g. failed import).
sub find_pending_months {
  return unless $loaded_until;
  my $open_month = month_start($loaded_until);
  $months_pending{$open_month} = 1 if $open_month != $loaded_until;
  for my $r (@{$dbi->selectall_arrayref(q{
      SELECT DISTINCT to_char(date_trunc('month', d.period_start_date), 'YYYY-MM-DD HH24:MI:SS')
      FROM log_ip_aggr d
      WHERE d.period_level = 'day' AND d.ip IS NULL AND d.service_id IS NULL
        AND NOT EXISTS (SELECT 1 FROM log_ip_aggr m
                        WHERE m.period_level = 'month'
                          AND m.period_start_date = date_trunc('month', d.period_start_date))})}){
    my $m = parse_db_ts($r->[0]);
    next if $m == $open_month;
    print STDERR "WARNING: month ", fmt_month($m), " has day rows but no month rows - month rows will be created\n";
    finish_month($m);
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

# plain or compressed (.gz, .zst, .xz) log file
sub open_log {
  my $path = shift;
  my %unpack = (gz => ['gzip', '-dc'], zst => ['zstd', '-dcq'], xz => ['xz', '-dc']);
  my ($ext) = $path =~ /\.(gz|zst|xz)$/;
  my $fh;
  if($ext){
    open $fh, '-|', @{$unpack{$ext}}, $path or die "Could not run $unpack{$ext}->[0] for $path: $!";
  } else {
    open $fh, '<', $path or die "Could not open $path: $!";
  }
  return $fh;
}

sub first_timestamp {
  my $path = shift;
  my $fh = open_log($path);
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
