#!/bin/sh
#
# Indexes for charts and tables that read rows of one IP (or all IPs) / one endpoint.
#
# log_ip_aggr(ip, period_level, token_used, period_start_date, service_id):
#   Charts read rows of one ip (ip-detail) or ip IS NULL (overview = sum over all IPs) for one
#   service (or all services, NULL), one level and a time range. Weekly dashboard tables read
#   rows of all services - service_id is the last column, so they use the date range too.
#   These rows are mixed with millions of per-IP rows, so the (period_level, period_start_date)
#   index has to visit all of them; the single-column ip index visits the whole history of the IP.
#   With all filtered columns in the key, the lookup goes directly to the needed rows.
#   Test (65 months of copied data, 10M rows):
#     api/data/user/all/all/<month>  ~40-77 ms -> ~1.5 ms
#     api/data/ip/<ip>/all/<month>   ~50-270 ms -> ~1.5 ms
#     api/ips (getTop, value join)   ~420 ms -> ~90 ms
#     weekly table (dashboard, ip)   ~12-17 ms -> ~0.7 ms
#   The index replaces the single-column ip index (its prefix) and indexes from former versions
#   of this patch: log_ip_aggr_overview_idx (ip IS NULL) and log_ip_aggr_ip_period_idx
#   (service_id before period_start_date).
#
# log_aggr gets (endpoint_id, period_level, period_start_date) for user/endpoint charts.
#   It replaces the single-column endpoint_id index (its prefix, also used by ON DELETE CASCADE).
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

CREATE INDEX CONCURRENTLY IF NOT EXISTS log_ip_aggr_ip_level_token_start_idx
    ON log_ip_aggr(ip, period_level, token_used, period_start_date, service_id);
CREATE INDEX CONCURRENTLY IF NOT EXISTS log_aggr_endpoint_period_idx
    ON log_aggr(endpoint_id, period_level, period_start_date);

DROP INDEX CONCURRENTLY IF EXISTS log_ip_aggr_ip_idx;
DROP INDEX CONCURRENTLY IF EXISTS log_ip_aggr_overview_idx;
DROP INDEX CONCURRENTLY IF EXISTS log_ip_aggr_ip_period_idx;
DROP INDEX CONCURRENTLY IF EXISTS log_aggr_endpoint_id_idx;

ANALYZE log_ip_aggr;
ANALYZE log_aggr;

INSERT INTO db_schema_version(version, script_path)
     VALUES(5, 'scripts/database-patch05.sh') ON CONFLICT DO NOTHING;

\q
EOF



echo 'DATABASE SUCCESSFULLY PATCHED (05)';
