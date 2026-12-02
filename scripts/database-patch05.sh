#!/bin/sh
#
# Partial indexes for the "overview" rows of aggregation tables.
#
# Overview charts (api/data/user/all/...) read rows with ip IS NULL (sum over all IPs).
# There are only a few such rows per period, but they are mixed with millions of per-IP rows,
# so the (period_level, period_start_date) index still has to visit all per-IP rows of the range.
# A partial index contains only the overview rows and is tiny. service_id and token_used are
# in the key, so the lookup goes directly to the rows of one service (or all services, NULL).
# Test (65 months of copied data): ~40-77 ms -> ~0.2 ms for api/data/user/all/all/<month>.
#
# log_aggr gets (endpoint_id, period_level, period_start_date) for user/endpoint charts.
#
# Indexes are built CONCURRENTLY - the application and import can keep running.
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

CREATE INDEX CONCURRENTLY IF NOT EXISTS log_ip_aggr_overview_idx
    ON log_ip_aggr(period_level, service_id, token_used, period_start_date) WHERE ip IS NULL;
CREATE INDEX CONCURRENTLY IF NOT EXISTS log_aggr_endpoint_period_idx
    ON log_aggr(endpoint_id, period_level, period_start_date);

ANALYZE log_ip_aggr;
ANALYZE log_aggr;

INSERT INTO db_schema_version(version, script_path)
     VALUES(5, 'scripts/database-patch05.sh') ON CONFLICT DO NOTHING;

\q
EOF



echo 'DATABASE SUCCESSFULLY PATCHED (05)';
