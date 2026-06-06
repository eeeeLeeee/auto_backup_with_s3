# S3 MySQL Backup

This project provides a Bash backup script that backs up selected files/directories and MySQL/MariaDB databases, creates an encrypted zip archive, and uploads it to S3 or an S3-compatible storage provider.

Generated archive name format:

```text
name-yyyy-mm-dd.zip
```

## Files

- `backup.sh`: backup script
- `backup.conf.example`: configuration template
- `README.md`: usage guide

## Features

- Back up one or more files/directories
- Back up one or more MySQL/MariaDB databases
- Create an AES-256 encrypted zip archive with `7z`
- Upload to AWS S3 or S3-compatible storage
- Support Gcore Object Storage
- Optionally delete remote backups older than N days

## Debian Dependencies

```bash
sudo apt update
sudo apt install -y awscli p7zip-full
```

Install one MySQL/MariaDB dump client:

```bash
sudo apt install -y default-mysql-client
```

Or:

```bash
sudo apt install -y mariadb-client
```

Verify the required commands:

```bash
aws --version
mysqldump --version || mariadb-dump --version
7z || 7zz
```

## Create Configuration

```bash
cp backup.conf.example backup.conf
chmod 600 backup.conf
```

Edit `backup.conf`.

Basic configuration example:

```bash
BACKUP_NAME="myapp"

SOURCE_DIRS=(
  "/var/www/myapp/uploads"
  "/etc/myapp"
)

MYSQL_HOST="127.0.0.1"
MYSQL_PORT="3306"
MYSQL_USER="backup_user"
MYSQL_PASSWORD="change-me"

MYSQL_DATABASES=(
  "myapp"
)

ZIP_PASSWORD="replace-with-a-long-random-secret"
RETENTION_DAYS=30
WORK_DIR="/tmp/backup-work"
```

## Gcore S3 Standard Chicago Configuration

Gcore Chicago:

```bash
S3_ENDPOINT_URL="https://chicago-1.storage.gcore.dev"
S3_URI="s3://app1/backups"
AWS_DEFAULT_REGION="s-drc2"

AWS_ACCESS_KEY_ID="your-gcore-access-key"
AWS_SECRET_ACCESS_KEY="your-gcore-secret-key"

AWS_REQUEST_CHECKSUM_CALCULATION="when_required"
AWS_RESPONSE_CHECKSUM_VALIDATION="when_required"
AWS_S3_CP_EXTRA_ARGS="--no-progress"
```

Notes:

- `app1` is the bucket name.
- `backups` is the path prefix inside the bucket.
- `67116-bkup` is the Object Storage resource name shown in the Gcore console. It should not be used in `S3_URI`.

## Test Gcore Upload

```bash
echo "gcore upload test $(date)" > /tmp/gcore-test.txt

AWS_ACCESS_KEY_ID="your-gcore-access-key" \
AWS_SECRET_ACCESS_KEY="your-gcore-secret-key" \
AWS_DEFAULT_REGION="s-drc2" \
AWS_REQUEST_CHECKSUM_CALCULATION="when_required" \
AWS_RESPONSE_CHECKSUM_VALIDATION="when_required" \
aws --endpoint-url "https://chicago-1.storage.gcore.dev" \
  s3 cp /tmp/gcore-test.txt s3://app1/backups/gcore-test.txt --no-progress
```

List uploaded files:

```bash
AWS_ACCESS_KEY_ID="your-gcore-access-key" \
AWS_SECRET_ACCESS_KEY="your-gcore-secret-key" \
AWS_DEFAULT_REGION="s-drc2" \
aws --endpoint-url "https://chicago-1.storage.gcore.dev" \
  s3 ls s3://app1/backups/
```

## Run Backup

```bash
./backup.sh backup.conf
```

Uploaded file example:

```text
s3://app1/backups/myapp-2026-06-05.zip
```

## Delete Old Backups

Configure:

```bash
RETENTION_DAYS=30
```

After a successful upload, the script deletes remote backups under the same `S3_URI` that match this format and are older than N days:

```text
BACKUP_NAME-yyyy-mm-dd.zip
```

To disable automatic cleanup:

```bash
# RETENTION_DAYS=30
```

The access key used by the script must have list and delete permissions for the bucket.

## Cron Schedule

Edit crontab:

```bash
crontab -e
```

Run every day at 02:00:

```cron
0 2 * * * /path/to/backup.sh /path/to/backup.conf >> /var/log/myapp-backup.log 2>&1
```

## Security Notes

The script uses `7z` to create an AES-256 encrypted zip archive. This is much stronger than traditional ZipCrypto encryption used by `zip -P`.

Important caveats:

- `7z -pPASSWORD` can briefly expose the zip password in process arguments.
- `MYSQL_PWD` is not the most secure way to pass the MySQL password.
- `backup.conf` must be protected with `chmod 600`.

For stronger production-grade backup encryption, consider switching to:

```text
tar/zstd + age
```

Or:

```text
tar/zstd + gpg
```
