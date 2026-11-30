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
