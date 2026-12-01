#!/bin/sh
#
# Composite indexes (period_level, period_start_date) on aggregation tables.
#
# Import (log2sql.pl) and the application select rows of one level in a time range.
# With separate indexes PostgreSQL scans all levels in the range (e.g. ~22M hour rows
# when it needs ~8M day rows of a month) and filters the level afterwards.
# The single-column period_level index is replaced (it is a prefix of the new index).
#
# Indexes are built CONCURRENTLY - the application and import can keep running,
# but building on a large table takes a while (minutes to tens of minutes).
# If a build fails, it leaves an INVALID index - drop it (DROP INDEX ...) before running again.

while getopts ":u:p:d:P" opt; do
  case $opt in
  u)
    USER_NAME=${OPTARG}
    ;;
  p)
    PASSWORD=${OPTARG}
    ;;
  P)
    PORT=${OPTARG}
    ;;
  d)
    DB_NAME=${OPTARG}
    ;;
    h | \?)
    echo "$0 -u {USER NAME} -p {PASSWORD} -d {DATABASE NAME} [-P {PORT}]"
    exit 0
        ;;
  esac
done

shift $((OPTIND-1))

if [ -z "$USER_NAME" ] || [ -z "$PASSWORD" ] || [ -z "$DB_NAME" ]; then
  echo $USER_NAME $PASSWORD $DB_NAME
    echo "$0 -u {USER NAME} -p PASSWORD} -d {DATABASE NAME} [-P {PORT}]"
  exit 1
fi

if [ -z $PORT ]; then
  PORT="5432"
fi


# CREATE/DROP INDEX CONCURRENTLY can not run in a transaction - every statement is committed on its own
psql -U $USER_NAME -p $PORT -q -v "ON_ERROR_STOP=1" $DB_NAME << EOF || exit 1

SET maintenance_work_mem = '1GB';

CREATE INDEX CONCURRENTLY IF NOT EXISTS log_ip_aggr_period_level_start_idx ON log_ip_aggr(period_level, period_start_date);
CREATE INDEX CONCURRENTLY IF NOT EXISTS log_aggr_period_level_start_idx ON log_aggr(period_level, period_start_date);

DROP INDEX CONCURRENTLY IF EXISTS log_ip_aggr_period_level_idx;
DROP INDEX CONCURRENTLY IF EXISTS log_aggr_period_level_idx;

ANALYZE log_ip_aggr;
ANALYZE log_aggr;

INSERT INTO db_schema_version(version, script_path)
     VALUES(4, 'scripts/database-patch04.sh') ON CONFLICT DO NOTHING;

\q
EOF



echo 'DATABASE SUCCESSFULLY PATCHED (04)';
