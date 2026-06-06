#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

usage() {
  echo "Usage: $0 /path/to/backup.conf" >&2
  exit 2
}

[[ $# -eq 1 ]] || usage
CONFIG_FILE="$1"
[[ -f "$CONFIG_FILE" ]] || {
  echo "Config file not found: $CONFIG_FILE" >&2
  exit 2
}

# shellcheck source=/dev/null
source "$CONFIG_FILE"

: "${BACKUP_NAME:?BACKUP_NAME is required}"
: "${SOURCE_DIRS:?SOURCE_DIRS is required}"
: "${MYSQL_DATABASES:?MYSQL_DATABASES is required}"
: "${S3_URI:?S3_URI is required}"
: "${ZIP_PASSWORD:?ZIP_PASSWORD is required}"
if [[ "$S3_URI" != s3://* || "$S3_URI" == "s3://" ]]; then
  echo "S3_URI must use s3://bucket or s3://bucket/prefix format" >&2
  exit 1
fi

WORK_DIR="${WORK_DIR:-/tmp/backup-work}"
DATE="$(date +%F)"
ARCHIVE_NAME="${BACKUP_NAME}-${DATE}.zip"
mkdir -p "$WORK_DIR"
STAGING_DIR="$(mktemp -d "${WORK_DIR%/}/${BACKUP_NAME}.${DATE}.XXXXXX")"
ARCHIVE_PATH="${STAGING_DIR}/${ARCHIVE_NAME}"

cleanup() {
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Required command not found: $1" >&2
    exit 1
  }
}

require_cmd aws
if command -v mysqldump >/dev/null 2>&1; then
  MYSQLDUMP="mysqldump"
elif command -v mariadb-dump >/dev/null 2>&1; then
  MYSQLDUMP="mariadb-dump"
else
  echo "Required command not found: mysqldump or mariadb-dump" >&2
  exit 1
fi
if command -v 7z >/dev/null 2>&1; then
  SEVEN_ZIP="7z"
elif command -v 7zz >/dev/null 2>&1; then
  SEVEN_ZIP="7zz"
else
  echo "Required command not found: 7z or 7zz" >&2
  exit 1
fi

mkdir -p "$STAGING_DIR/files" "$STAGING_DIR/mysql"

echo "Staging file backups..."
for src in "${SOURCE_DIRS[@]}"; do
  [[ -e "$src" ]] || {
    echo "Source path not found: $src" >&2
    exit 1
  }
  cp -a "$src" "$STAGING_DIR/files/"
done

MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-3306}"
MYSQL_USER="${MYSQL_USER:-root}"
MYSQLDUMP_EXTRA_ARGS="${MYSQLDUMP_EXTRA_ARGS:---single-transaction --quick --hex-blob --routines --triggers --events}"

echo "Dumping MySQL databases..."
MYSQL_PWD="${MYSQL_PASSWORD:-}" \
"$MYSQLDUMP" \
  --host="$MYSQL_HOST" \
  --port="$MYSQL_PORT" \
  --user="$MYSQL_USER" \
  $MYSQLDUMP_EXTRA_ARGS \
  --databases "${MYSQL_DATABASES[@]}" \
  > "$STAGING_DIR/mysql/databases.sql"

echo "Creating AES-256 encrypted zip archive..."
(
  cd "$STAGING_DIR"
  "$SEVEN_ZIP" a -tzip -mem=AES256 -p"$ZIP_PASSWORD" "$ARCHIVE_PATH" files mysql >/dev/null
)

echo "Uploading to S3..."
AWS_CMD=(aws)
if [[ -n "${S3_ENDPOINT_URL:-}" ]]; then
  AWS_CMD+=(--endpoint-url "$S3_ENDPOINT_URL")
fi
if [[ -n "${AWS_PROFILE:-}" ]]; then
  AWS_CMD+=(--profile "$AWS_PROFILE")
fi
if [[ -n "${AWS_ACCESS_KEY_ID:-}" ]]; then
  export AWS_ACCESS_KEY_ID
fi
if [[ -n "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
  export AWS_SECRET_ACCESS_KEY
fi
if [[ -n "${AWS_SESSION_TOKEN:-}" ]]; then
  export AWS_SESSION_TOKEN
fi
if [[ -n "${AWS_DEFAULT_REGION:-}" ]]; then
  export AWS_DEFAULT_REGION
elif [[ -n "${S3_ENDPOINT_URL:-}" ]]; then
  export AWS_DEFAULT_REGION="us-east-1"
fi
if [[ -n "${AWS_REQUEST_CHECKSUM_CALCULATION:-}" ]]; then
  export AWS_REQUEST_CHECKSUM_CALCULATION
elif [[ -n "${S3_ENDPOINT_URL:-}" ]]; then
  export AWS_REQUEST_CHECKSUM_CALCULATION="when_required"
fi
if [[ -n "${AWS_RESPONSE_CHECKSUM_VALIDATION:-}" ]]; then
  export AWS_RESPONSE_CHECKSUM_VALIDATION
elif [[ -n "${S3_ENDPOINT_URL:-}" ]]; then
  export AWS_RESPONSE_CHECKSUM_VALIDATION="when_required"
fi

"${AWS_CMD[@]}" s3 cp "$ARCHIVE_PATH" "${S3_URI%/}/${ARCHIVE_NAME}" ${AWS_S3_CP_EXTRA_ARGS:-}

echo "Backup uploaded: ${S3_URI%/}/${ARCHIVE_NAME}"

if [[ -n "${RETENTION_DAYS:-}" ]]; then
  if ! [[ "$RETENTION_DAYS" =~ ^[0-9]+$ ]] || (( RETENTION_DAYS < 1 )); then
    echo "RETENTION_DAYS must be a positive integer" >&2
    exit 1
  fi

  if ! CUTOFF_DATE="$(date -d "${RETENTION_DAYS} days ago" +%F 2>/dev/null)"; then
    echo "RETENTION_DAYS cleanup requires GNU date. On Debian, install coreutils." >&2
    exit 1
  fi

  S3_PATH="${S3_URI#s3://}"
  S3_BUCKET="${S3_PATH%%/*}"
  S3_PREFIX=""
  if [[ "$S3_PATH" == */* ]]; then
    S3_PREFIX="${S3_PATH#*/}"
    S3_PREFIX="${S3_PREFIX%/}"
  fi
  LIST_PREFIX="$S3_PREFIX"
  if [[ -n "$LIST_PREFIX" ]]; then
    LIST_PREFIX="${LIST_PREFIX}/"
  fi

  echo "Deleting remote backups older than ${RETENTION_DAYS} days..."
  DELETED_COUNT=0
  OBJECT_KEYS="$("${AWS_CMD[@]}" s3api list-objects-v2 \
    --bucket "$S3_BUCKET" \
    --prefix "$LIST_PREFIX" \
    --query 'Contents[].Key' \
    --output text | tr '\t' '\n')"
  while IFS= read -r object_key; do
    [[ -n "$object_key" && "$object_key" != "None" ]] || continue

    object_dir=""
    if [[ "$object_key" == */* ]]; then
      object_dir="${object_key%/*}"
    fi
    [[ "$object_dir" == "$S3_PREFIX" ]] || continue

    file_name="${object_key##*/}"
    prefix="${BACKUP_NAME}-"
    suffix=".zip"
    [[ "$file_name" == "$prefix"????-??-??"$suffix" ]] || continue

    backup_date="${file_name#"$prefix"}"
    backup_date="${backup_date%"$suffix"}"
    [[ "$backup_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue

    if [[ "$backup_date" < "$CUTOFF_DATE" ]]; then
      "${AWS_CMD[@]}" s3 rm "s3://${S3_BUCKET}/${object_key}"
      DELETED_COUNT=$((DELETED_COUNT + 1))
    fi
  done <<< "$OBJECT_KEYS"

  echo "Deleted ${DELETED_COUNT} expired backup(s)."
fi
