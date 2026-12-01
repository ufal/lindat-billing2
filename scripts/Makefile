DATE := $(shell date +"%Y%m%dT%H%M%S")
IN := ./data/in/sample-tokens.log
OUT := ./data/out
DIR := $(OUT)/import-$(DATE)
UNTIL :=
UNTIL_ARG := $(if $(UNTIL),--until '$(UNTIL)')

include config.sh

get-new-logs: $(DATE)
	perl ./get-new-logs.pl --db-host $(DB_HOST) \
	                       --db-database $(DB_NAME) \
	                       --db-user $(USER_NAME) \
	                       --db-password='$(PASSWORD)' \
	                       --out-dir $(DIR) \
	                       --in-files $(IN)
	ls -l $(DIR)

remove-new-log-files:
	echo "INFO: removing " $(DIR)/*.log
	rm $(DIR)/*.log

# only closed days/months are converted; UNTIL=YYYY-MM-DD states that the input is complete
# before that date (otherwise a period is closed only by a later line in the input)
convert:
	perl ./log2sql.pl --db-host $(DB_HOST) \
	                       --db-database $(DB_NAME) \
	                       --db-user $(USER_NAME) \
	                       --db-password='$(PASSWORD)' \
	                       --out-dir $(DIR) $(UNTIL_ARG) \
	                       --in-files $(DIR)/*.log

convert-single-logfile: $(LOGFILE)
	perl ./log2sql.pl --db-host $(DB_HOST) \
	                       --db-database $(DB_NAME) \
	                       --db-user $(USER_NAME) \
	                       --db-password='$(PASSWORD)' \
	                       --out-dir $(DIR) $(UNTIL_ARG) \
	                       --in-files $(LOGFILE)

# regular import from daily log files written by rsyslog (no get-new-logs step):
# files last modified before the data in the database are skipped, only closed periods are loaded
#   make import-new
LOGS := /var/log/lindat_nginx/access-*.log*
import-new: $(DATE)
	perl ./log2sql.pl --db-host $(DB_HOST) \
	                       --db-database $(DB_NAME) \
	                       --db-user $(USER_NAME) \
	                       --db-password='$(PASSWORD)' \
	                       --out-dir $(DIR) $(UNTIL_ARG) \
	                       --in-files $(LOGS)
	$(MAKE) import DIR=$(DIR)

# replaces an already loaded day (PERIOD=YYYY-MM-DD) or month (PERIOD=YYYY-MM) with data
# recomputed from LOGFILES (lines outside of PERIOD are ignored, so whole monthly logs can be used)
#   make reimport PERIOD=2021-12-05 LOGFILES="/var/log/lindat_nginx_access-2021-12.log"
reimport: $(DATE)
	$(if $(PERIOD),,$(error PERIOD=YYYY-MM-DD or PERIOD=YYYY-MM is required))
	$(if $(LOGFILES),,$(error LOGFILES="log files containing PERIOD" is required))
	perl ./log2sql.pl --db-host $(DB_HOST) \
	                       --db-database $(DB_NAME) \
	                       --db-user $(USER_NAME) \
	                       --db-password='$(PASSWORD)' \
	                       --out-dir $(DIR) \
	                       --reimport $(PERIOD) \
	                       --in-files $(LOGFILES)
	$(MAKE) import DIR=$(DIR)

# sql files are imported in order (sort puts each month after its days), stops on the first error
import:
	export PGPASSWORD=$(PASSWORD); \
	for f in $$(ls $(DIR)/*.sql | sort); do \
	  echo "INFO: importing $$f"; \
	  psql -q -v ON_ERROR_STOP=1 \
	       -vworkingdir="$(DIR)" \
	       -d $(DB_NAME) \
	       -U $(USER_NAME) \
	       -h $(DB_HOST) \
	       -f $$f || exit 1; \
	done



$(DATE):
	mkdir -p $(DIR)
