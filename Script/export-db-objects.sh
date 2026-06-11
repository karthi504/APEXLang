#!/usr/bin/env bash
# One-time export: dumps all schema objects from the DB into PROJECT_DIR/db/
# as plain SQL files you can edit in VS Code and compile back with compile.sh.
# Run this once to populate db/ — after that, db/ is the source of truth.
# Uses SQL + SPOOL (no JavaScript) to work with all SQLcl versions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"
source "$ENV_FILE"
DB_CONN="$DB_USER/${!DB_PASS_VAR}@$DB_HOST:$DB_PORT/$DB_SERVICE"
SCHEMA_UPPER="${DB_USER^^}"

DB_DIR="$PROJECT_DIR/db"
LOG="$PROJECT_DIR/scripts/logs/export-db-objects.log"

mkdir -p \
    "$DB_DIR/tables" \
    "$DB_DIR/views" \
    "$DB_DIR/packages/spec" \
    "$DB_DIR/packages/body" \
    "$DB_DIR/procedures" \
    "$DB_DIR/functions" \
    "$DB_DIR/triggers" \
    "$DB_DIR/sequences" \
    "$DB_DIR/types/spec" \
    "$DB_DIR/types/body"

echo "=== export-db-objects started: $(date '+%Y-%m-%d %H:%M:%S') ===" | tee -a "$LOG"

# Step 1: Get list of all schema objects
OBJECTS=$("$SQLCL" -silent "$DB_CONN" <<'EOF'
SET PAGESIZE 0 FEEDBACK OFF HEADING OFF TRIMOUT ON TRIMSPOOL ON
SELECT object_type || '|' || object_name
FROM user_objects
WHERE object_type IN ('TABLE','VIEW','PACKAGE','PACKAGE BODY','PROCEDURE','FUNCTION','TRIGGER','SEQUENCE','TYPE','TYPE BODY')
AND object_name NOT LIKE 'SYS_%'
AND object_name NOT LIKE '%$%'
ORDER BY object_type, object_name;
exit
EOF
)

if [[ -z "$(echo "$OBJECTS" | tr -d '[:space:]')" ]]; then
    echo "No objects found in schema." | tee -a "$LOG"
    exit 0
fi

# Helper functions
get_folder() {
    case "$1" in
        TABLE)          echo "tables" ;;
        VIEW)           echo "views" ;;
        PACKAGE)        echo "packages/spec" ;;
        "PACKAGE BODY") echo "packages/body" ;;
        PROCEDURE)      echo "procedures" ;;
        FUNCTION)       echo "functions" ;;
        TRIGGER)        echo "triggers" ;;
        SEQUENCE)       echo "sequences" ;;
        TYPE)           echo "types/spec" ;;
        "TYPE BODY")    echo "types/body" ;;
    esac
}

get_ext() {
    case "$1" in
        TABLE)          echo "sql" ;;
        VIEW)           echo "vw" ;;
        PACKAGE)        echo "pks" ;;
        "PACKAGE BODY") echo "pkb" ;;
        PROCEDURE)      echo "prc" ;;
        FUNCTION)       echo "fnc" ;;
        TRIGGER)        echo "trg" ;;
        SEQUENCE)       echo "seq" ;;
        TYPE)           echo "tps" ;;
        "TYPE BODY")    echo "tpb" ;;
    esac
}

get_meta() {
    case "$1" in
        TABLE)          echo "TABLE" ;;
        VIEW)           echo "VIEW" ;;
        PACKAGE)        echo "PACKAGE" ;;
        "PACKAGE BODY") echo "PACKAGE_BODY" ;;
        PROCEDURE)      echo "PROCEDURE" ;;
        FUNCTION)       echo "FUNCTION" ;;
        TRIGGER)        echo "TRIGGER" ;;
        SEQUENCE)       echo "SEQUENCE" ;;
        TYPE)           echo "TYPE" ;;
        "TYPE BODY")    echo "TYPE_BODY" ;;
    esac
}

# Step 2: Build a SQLcl script that SPOOLs each object's DDL to the right file
TMP_SQL=$(mktemp --suffix=.sql)

cat >> "$TMP_SQL" <<'SQLHEADER'
SET LONG 9999999
SET LONGCHUNKSIZE 9999999
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET TRIMOUT ON
SET TRIMSPOOL ON
SET LINESIZE 32767
WHENEVER SQLERROR CONTINUE
BEGIN
    DBMS_METADATA.SET_TRANSFORM_PARAM(DBMS_METADATA.SESSION_TRANSFORM,'SQLTERMINATOR',TRUE);
    DBMS_METADATA.SET_TRANSFORM_PARAM(DBMS_METADATA.SESSION_TRANSFORM,'PRETTY',TRUE);
    DBMS_METADATA.SET_TRANSFORM_PARAM(DBMS_METADATA.SESSION_TRANSFORM,'STORAGE',FALSE);
    DBMS_METADATA.SET_TRANSFORM_PARAM(DBMS_METADATA.SESSION_TRANSFORM,'TABLESPACE',FALSE);
END;
/
SQLHEADER

count=0
while IFS='|' read -r obj_type obj_name; do
    obj_type="${obj_type#"${obj_type%%[![:space:]]*}"}"
    obj_type="${obj_type%"${obj_type##*[![:space:]]}"}"
    obj_name="${obj_name#"${obj_name%%[![:space:]]*}"}"
    obj_name="${obj_name%"${obj_name##*[![:space:]]}"}"
    [[ -z "$obj_name" ]] && continue

    folder=$(get_folder "$obj_type")
    ext=$(get_ext "$obj_type")
    meta=$(get_meta "$obj_type")
    [[ -z "$folder" ]] && continue

    filepath="$DB_DIR/$folder/${obj_name,,}.$ext"

    cat >> "$TMP_SQL" <<SQLBLOCK
SPOOL $filepath
SELECT DBMS_METADATA.GET_DDL('$meta','$obj_name') FROM dual;
SPOOL OFF
SQLBLOCK

    echo "  $obj_type  $obj_name" | tee -a "$LOG"
    ((count++)) || true
done <<< "$OBJECTS"

echo "exit" >> "$TMP_SQL"

if [[ $count -eq 0 ]]; then
    echo "No objects to export." | tee -a "$LOG"
    rm -f "$TMP_SQL"
    exit 0
fi

echo "Found $count objects — exporting..." | tee -a "$LOG"

# Step 3: Run all SPOOLs in one SQLcl session
"$SQLCL" -silent "$DB_CONN" @"$TMP_SQL" >> "$LOG" 2>&1

rm -f "$TMP_SQL"

# Step 4: Clean DDL — strip EDITIONABLE keyword and schema prefix
find "$DB_DIR" -type f | while read -r f; do
    [[ -s "$f" ]] || continue
    sed -i 's/ EDITIONABLE / /g' "$f"
    sed -i "s/\"${SCHEMA_UPPER}\"\\.\\(\"*[A-Z0-9_\$#]*\"*\\)/\\1/g" "$f"
    # Strip leading blank lines
    sed -i '/[^[:space:]]/,$!d' "$f"
done

exported=$(find "$DB_DIR" -type f | wc -l)
echo "Exported $exported files to $DB_DIR" | tee -a "$LOG"
echo "Log: $LOG"
