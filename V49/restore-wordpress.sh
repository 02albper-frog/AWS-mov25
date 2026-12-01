#!/bin/bash
# V49: Återställer portalen från backup-bucketen: databasen från den senaste (eller en
# vald) dumpen i db/ och de uppladdade filerna från spegeln i uploads/.
# Databasen och EFS delas av alla webbservrar, så återställningen görs en gång och
# gäller hela gruppen. Kör efter ./deploy.sh och ./install-wordpress.sh.
#
# Webbservern läser själv från bucketen med sin roll (läsa och skriva, aldrig radera),
# så inga nycklar eller nedladdningslänkar behövs.
#
# Användning: ./restore-wordpress.sh [miljö] [tidsstämpel]
#   tidsstämpel, t.ex. 2026-12-03T030000Z, väljer en viss databasdump. Standard: den senaste.
set -euo pipefail
cd "$(dirname "$0")"
source ./lib.sh "${1:-prod}"
STAMP="${2:-}"

WEB_URL=$(stack_output app WebUrl)
[ -n "$WEB_URL" ] && [ "$WEB_URL" != "None" ] || { echo "Stacken $(stack_name app) saknas. Kör ./deploy.sh först."; exit 1; }

DB_FILE=$(aws s3 ls "s3://$BackupBucketName/db/" --region "$Region" | awk '{print $4}' \
  | grep -F "${STAMP}" | sort | tail -n 1)
[ -n "$DB_FILE" ] || { echo "Hittar ingen databasdump i s3://$BackupBucketName/db/"; exit 1; }

echo "== Återställer från backup =="
echo "Databas: db/$DB_FILE"
echo "Filer:   uploads/ (spegel av portalens filer)"

# Den återställda databasen har kvar administratörens lösenord från den gamla miljön.
# Det sätts om till lösenordet i den nya miljöns hemlighet.
WP_ADMIN_USER=$(secret_field "$EnvName/wp/admin" username)
WP_ADMIN_PW=$(secret_field "$EnvName/wp/admin" password)

on_web "sudo bash -s" <<EOF_REMOTE
set -euo pipefail
export HOME=/root
source /etc/nordvik-backup.conf
WP="/usr/local/bin/wp --allow-root --path=/var/www/html"
SECRET=\$(aws secretsmanager get-secret-value --secret-id "\$WP_SECRET" --query SecretString --output text)
DB_USER=\$(echo "\$SECRET" | jq -r .username)
export MYSQL_PWD=\$(echo "\$SECRET" | jq -r .password)

echo ""
echo "== 1. Databasen =="
aws s3 cp "s3://\$BACKUP_BUCKET/db/$DB_FILE" - | gunzip \
  | mysql --ssl-ca="\$RDS_CA" --ssl-verify-server-cert -h "\$DB_HOST" -u "\$DB_USER" "\$DB_NAME"
echo "Databasen är återställd"

echo ""
echo "== 2. Uppladdade filer =="
mkdir -p /var/www/html/wp-content/uploads
aws s3 sync "s3://\$BACKUP_BUCKET/uploads/" /var/www/html/wp-content/uploads --only-show-errors
chown -R apache:apache /var/www/html/wp-content
echo "\$(find /var/www/html/wp-content/uploads -type f | wc -l) filer finns i uploads"

echo ""
echo "== 3. Ny adress =="
OLD_URL=\$(\$WP option get siteurl)
if [ "\$OLD_URL" != '$WEB_URL' ]; then
  \$WP search-replace "\$OLD_URL" '$WEB_URL' --all-tables --skip-columns=guid --report-changed-only
  echo "Bytte adress från \$OLD_URL till $WEB_URL"
else
  echo "Adressen är oförändrad"
fi

echo ""
echo "== 4. Administratörens lösenord =="
if \$WP user get '$WP_ADMIN_USER' > /dev/null 2>&1; then
  \$WP user update '$WP_ADMIN_USER' --user_pass='$WP_ADMIN_PW' --skip-email > /dev/null
  echo "Lösenordet för $WP_ADMIN_USER är satt till den nya miljöns hemlighet"
fi
\$WP cache flush > /dev/null 2>&1 || true
EOF_REMOTE

echo ""
echo "Klart! Öppna $WEB_URL"
