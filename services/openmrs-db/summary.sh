#!/bin/bash
# `pihx <instance> summary`: openmrs-db's database sections, from the MySQL toolkit's summary
# (utils/lib/mysql/summary.sh), running or stopped. Run through pihx, which sets the environment
# (pihx/script.py).
set -euo pipefail
MYSQL_ROOT_PASSWORD="$OPENMRS_DB_ROOT_PASSWORD" exec "$PIHX_TOOLS/utils/lib/mysql/summary.sh" \
    --container="$SERVICE_NAME-openmrs-db" --volume="${SERVICE_NAME}_db-data" \
    --image="$OPENMRS_DB_IMAGE_NAME:$OPENMRS_DB_IMAGE_TAG" --database=openmrs --opt-prefix=OPENMRS_DB_OPT_ \
    --service-options="$PIHX_TOOLS/services/openmrs-db/options"
