#!/bin/bash
# V49: Skapar WordPress egen databasanvändare och installerar WordPress.
# Körs EN gång efter första deploy: installationen sparas i databasen och på EFS, som
# alla webbservrar delar. Nya servrar som Auto Scaling startar behöver ingen installation.
# Körs från administratörens dator; kommandona körs på en webbserver via bastion.
# Användning: ./install-wordpress.sh [miljö]
set -euo pipefail
cd "$(dirname "$0")"
source ./lib.sh "${1:-prod}"

WEB_URL=$(stack_output app WebUrl)
[ -n "$WEB_URL" ] && [ "$WEB_URL" != "None" ] || { echo "Stacken $(stack_name app) saknas. Kör ./deploy.sh först."; exit 1; }
DB_HOST=$(stack_output data DbEndpoint)
DB_NAME=$(stack_output data DbName)

MASTER_USER=$(secret_field "$EnvName/db/master" username)
MASTER_PW=$(secret_field "$EnvName/db/master" password)
WP_DB_USER=$(secret_field "$EnvName/db/wordpress" username)
WP_DB_PW=$(secret_field "$EnvName/db/wordpress" password)
WP_ADMIN_USER=$(secret_field "$EnvName/wp/admin" username)
WP_ADMIN_PW=$(secret_field "$EnvName/wp/admin" password)

# WordPress-användaren får bara ansluta från de två webbsubnäten, t.ex. 10.0.1.% och 10.0.2.%
HOST_A="${PublicACidr%.*}.%"
HOST_B="${PublicBCidr%.*}.%"

on_web "sudo bash -s" <<EOF_REMOTE
set -euo pipefail
export HOME=/root
WP="/usr/local/bin/wp --allow-root --path=/var/www/html"

echo "== 1. Databasanvändare för WordPress =="
MYSQL_PWD='$MASTER_PW' mysql --ssl-ca=/etc/pki/tls/certs/rds-global-bundle.pem --ssl-verify-server-cert \\
  -h '$DB_HOST' -u '$MASTER_USER' <<SQL
CREATE USER IF NOT EXISTS '$WP_DB_USER'@'$HOST_A' IDENTIFIED BY '$WP_DB_PW';
CREATE USER IF NOT EXISTS '$WP_DB_USER'@'$HOST_B' IDENTIFIED BY '$WP_DB_PW';
ALTER USER '$WP_DB_USER'@'$HOST_A' IDENTIFIED BY '$WP_DB_PW';
ALTER USER '$WP_DB_USER'@'$HOST_B' IDENTIFIED BY '$WP_DB_PW';
GRANT ALL PRIVILEGES ON $DB_NAME.* TO '$WP_DB_USER'@'$HOST_A';
GRANT ALL PRIVILEGES ON $DB_NAME.* TO '$WP_DB_USER'@'$HOST_B';
FLUSH PRIVILEGES;
SQL
echo "Användaren $WP_DB_USER@$HOST_A och @$HOST_B har rättigheter endast till databasen $DB_NAME"

echo ""
echo "== 2. WordPress =="
if \$WP core is-installed 2> /dev/null; then
  echo "WordPress är redan installerat"
else
  \$WP core install --url='$WEB_URL' --title='Nordvik Fastigheter' \\
    --admin_user='$WP_ADMIN_USER' --admin_password='$WP_ADMIN_PW' \\
    --admin_email='drift@nordvik.example' --skip-email
  \$WP option update blogdescription 'Hyresgästportalen'
  \$WP post delete 1 2 --force > /dev/null 2>&1 || true
  PAGE=\$(\$WP post create --post_type=page --post_status=publish --post_name=hyresgastportalen \\
    --post_title='Välkommen till Nordviks hyresgästportal' --porcelain \\
    --post_content='Här hittar du som hyresgäst information om ditt boende, felanmälan och dokument. Portalen körs i AWS i Stockholm, på flera servrar i två tillgänglighetszoner.')
  \$WP option update show_on_front page
  \$WP option update page_on_front "\$PAGE"
  echo "WordPress installerat med startsidan Hyresgästportalen"
fi
# WP-CLI körs som root och kan skapa mappar i uploads; webbservern (apache) måste äga dem
chown -R apache:apache /var/www/html/wp-content
EOF_REMOTE

echo ""
echo "== 3. Första backupen =="
# Tas direkt, så att backupkontrollen (nordvik-backupkoll) har en backup att kontrollera
on_web "sudo /usr/local/bin/nordvik-backup.sh --force"

echo ""
echo "Klart!"
echo "Webbplats:  $WEB_URL"
echo "Admin:      $WEB_URL/wp-admin  (användare: $WP_ADMIN_USER)"
echo "Lösenord:   ./show-password.sh"
