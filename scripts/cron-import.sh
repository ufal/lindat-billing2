#!/bin/bash
# Daily import of new billing data from daily rsyslog files (run from cron).
#
#   crontab -e
#   0 4 * * * $HOME/REP/lindat-billing2/scripts/cron-import.sh
#
# - only one run at a time (a run still in progress makes the next one exit)
# - output of every run goes to $OUT/import-<time>.log
# - import directories and logs older than KEEP_DAYS are deleted
set -u

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HOME/IMPORTS}"
KEEP_DAYS="${KEEP_DAYS:-30}"
LOCK="$OUT/.cron-import.lock"

export LC_ALL=C.UTF-8
# perl with DBI/DBD::Pg is installed via perlbrew (cron starts with a minimal environment)
if [ -f "$HOME/perl5/perlbrew/etc/bashrc" ]; then
  set +u   # perlbrew's bashrc reads unset variables
  source "$HOME/perl5/perlbrew/etc/bashrc"
  set -u
fi

mkdir -p "$OUT"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "$(date '+%F %T') previous import is still running - skipped" >> "$OUT/cron-import.log"
  exit 0
fi

DATE="$(date +%Y%m%dT%H%M%S)"
LOG="$OUT/import-$DATE.log"
cd "$SCRIPTS" || exit 1
{
  echo "INFO: using $(command -v perl) ($(perl -e 'print $^V'))"
  make import-new DATE="$DATE" OUT="$OUT"
} > "$LOG" 2>&1
RC=$?
echo "$(date '+%F %T') import-$DATE finished with exit code $RC (log: $LOG)" >> "$OUT/cron-import.log"

# cleanup of old outputs (only directories and logs created by this script / make)
find "$OUT" -maxdepth 1 -type d -name 'import-*' -mtime +"$KEEP_DAYS" -exec rm -r -- {} +
find "$OUT" -maxdepth 1 -type f -name 'import-*.log' -mtime +"$KEEP_DAYS" -delete

# non-zero exit code -> cron sends the output by mail (if mail is configured on the server)
if [ $RC -ne 0 ]; then
  echo "Billing import failed (exit code $RC), see $LOG"
  tail -20 "$LOG"
fi
exit $RC
