#!/bin/bash
# V49: Verifierar Nordviks miljö mot kraven: CloudFormation, lastbalanserare, Auto Scaling,
# nätverk och defense in depth, databas och lagring, backup, IAM (least privilege, testat
# med IAM:s policysimulator), WordPress och central övervakning.
# Användning: ./verify.sh [miljö]
set -uo pipefail
cd "$(dirname "$0")"
source ./lib.sh "${1:-prod}"

PASS=0
FAIL=0
expect() {  # <beskrivning> <förväntat> <resultat>
  local status
  if [ "$2" = "$3" ]; then status="OK "; PASS=$((PASS + 1)); else status="FEL"; FAIL=$((FAIL + 1)); fi
  printf "[%s] %-58s förväntat: %-4s resultat: %s\n" "$status" "$1" "$2" "$3"
}
yes_if() { if "$@" > /dev/null 2>&1; then echo "ja"; else echo "nej"; fi; }
remote() {  # <on_web|on_bastion> <kommando>: ja om sista raden är "ok"
  local result
  result=$("$1" "$2" 2> /dev/null | tail -n 1)
  if [ "$result" = "ok" ]; then echo "ja"; else echo "nej"; fi
}
port_open() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2> /dev/null; }
equals() { [ "$1" = "$2" ]; }
at_least() { [ "$1" -ge "$2" ] 2> /dev/null; }

# Driftkontroll: har någon ändrat stacken utanför CloudFormation?
in_sync() {
  local id status
  id=$(aws cloudformation detect-stack-drift --region "$Region" --stack-name "$(stack_name "$1")" \
    --query StackDriftDetectionId --output text) || return 1
  while true; do
    status=$(aws cloudformation describe-stack-drift-detection-status --region "$Region" \
      --stack-drift-detection-id "$id" --query '[DetectionStatus,StackDriftStatus]' --output text)
    case "$status" in
      DETECTION_IN_PROGRESS*) sleep 3 ;;
      *) [ "$(echo "$status" | awk '{print $2}')" = "IN_SYNC" ]; return ;;
    esac
  done
}

WEB_URL=$(stack_output app WebUrl)
ALB_DNS=$(stack_output app AlbDnsName)
BASTION_IP=$(stack_output app BastionPublicIp)
TG_ARN=$(stack_output app TargetGroupArn)
ASG="$EnvName-web-asg"
DB_HOST=$(stack_output data DbEndpoint)
EFS_ID=$(stack_output data EfsId)
B="$BackupBucketName"
INSTANCES=$(web_instances)
FIRST_ID=$(echo "$INSTANCES" | head -n 1 | awk '{print $1}')
FIRST_PUBLIC=$(aws ec2 describe-instances --region "$Region" --instance-ids "$FIRST_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
asg() { aws autoscaling describe-auto-scaling-groups --region "$Region" --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
db() { aws rds describe-db-instances --region "$Region" --db-instance-identifier "$EnvName-db" \
  --query "DBInstances[0].$1" --output text; }
healthy_count() { aws elbv2 describe-target-health --region "$Region" --target-group-arn "$TG_ARN" \
  --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text; }
same_salts() {
  local ip sums=""
  for ip in $(echo "$INSTANCES" | awk '{print $2}'); do
    sums+="$(on_host "$ip" "sudo grep -E \"'(AUTH_KEY|NONCE_SALT)'\" /var/www/html/wp-config.php | md5sum" 2> /dev/null)"$'\n'
  done
  [ "$(echo "$sums" | grep -c .)" -ge 2 ] && [ "$(echo "$sums" | grep . | sort -u | wc -l)" -eq 1 ]
}
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
ADMIN_CIDR=$(stack_output network AdminCidr)
ROLE() { echo "arn:aws:iam::$ACCOUNT:role/$EnvName-$1"; }
# sim <principal-arn> <åtgärd> [resurs] [region]: IAM:s policysimulator, svarar
# allowed, explicitDeny eller implicitDeny
sim() {
  local args=(--policy-source-arn "$1" --action-names "$2")
  [ -n "${3:-}" ] && args+=(--resource-arns "$3")
  [ -n "${4:-}" ] && args+=(--context-entries "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$4,ContextKeyType=string")
  aws iam simulate-principal-policy "${args[@]}" --query 'EvaluationResults[0].EvalDecision' --output text
}
allowed() { [ "$(sim "$@")" = "allowed" ]; }
served_by_several() {
  local servers
  servers=$(for _ in $(seq 1 12); do
    curl -s -o /dev/null -D - -m 5 "$WEB_URL/health.html" | grep -i '^x-nordvik-instance' | tr -d '\r'
  done | sort -u | wc -l)
  [ "$servers" -ge 2 ]
}

echo "== CloudFormation =="
for s in "${STACKS[@]}"; do
  expect "Stacken $(stack_name "$s") är klar" ja \
    "$(yes_if bash -c "[[ '$(stack_status "$s")' =~ ^(CREATE|UPDATE)_COMPLETE$ ]]")"
done
expect "Stacken $(stack_name budget) är klar (i $BUDGET_REGION)"    ja \
  "$(yes_if bash -c "[[ '$(aws cloudformation describe-stacks --region "$BUDGET_REGION" --stack-name "$(stack_name budget)" --query 'Stacks[0].StackStatus' --output text 2> /dev/null)' =~ ^(CREATE|UPDATE)_COMPLETE$ ]]")"
expect "Nätverket är oförändrat sedan deploy (ingen drift)"   ja "$(yes_if in_sync network)"

echo ""
echo "== Lastbalanserare =="
expect "Webbplatsen svarar via lastbalanseraren"               ja  "$(yes_if bash -c "curl -s -m 10 $WEB_URL/ | grep Nordvik > /dev/null")"
expect "Lastbalanseraren ligger i två zoner"                   ja  "$(yes_if equals "$(aws elbv2 describe-load-balancers --region "$Region" --names "$EnvName-alb" --query 'length(LoadBalancers[0].AvailabilityZones)' --output text)" 2)"
expect "Hälsokontroll på /health.html"                         ja  "$(yes_if equals "$(aws elbv2 describe-target-groups --region "$Region" --target-group-arns "$TG_ARN" --query 'TargetGroups[0].HealthCheckPath' --output text)" /health.html)"
expect "Minst $AsgMinSize friska servrar bakom lastbalanseraren" ja  "$(yes_if at_least "$(healthy_count)" "$AsgMinSize")"
expect "Trafiken fördelas på flera servrar"                    ja  "$(yes_if served_by_several)"
expect "Installationssidan install.php är stängd"              ja  "$(yes_if equals "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$WEB_URL/wp-admin/install.php")" 403)"

echo ""
echo "== Auto Scaling =="
expect "Gruppen har min $AsgMinSize och max $AsgMaxSize servrar"  ja "$(yes_if equals "$(asg '[MinSize,MaxSize]' | tr '\t' ' ')" "$AsgMinSize $AsgMaxSize")"
expect "Schemalagd skalning till $PeakMinSize servrar den 25:e"   ja "$(yes_if equals "$(aws autoscaling describe-scheduled-actions --region "$Region" --auto-scaling-group-name "$ASG" --query "ScheduledUpdateGroupActions[?Recurrence=='0 6 25 * *'].MinSize" --output text)" "$PeakMinSize")"
expect "Servrarna ligger i två zoner"                          ja  "$(yes_if equals "$(echo "$INSTANCES" | awk '{print $3}' | sort -u | wc -l)" 2)"
expect "Hälsokontrollen kommer från lastbalanseraren (ELB)"    ja  "$(yes_if equals "$(asg HealthCheckType)" ELB)"
expect "Skalning efter CPU med target tracking ($CpuTargetPercent %)" ja "$(yes_if equals "$(aws autoscaling describe-policies --region "$Region" --auto-scaling-group-name "$ASG" --query 'ScalingPolicies[0].[PolicyType,TargetTrackingConfiguration.TargetValue]' --output text | tr '\t' ' ')" "TargetTrackingScaling $CpuTargetPercent.0")"
expect "Alla servrar har samma WordPress-nycklar"              ja  "$(yes_if same_salts)"

echo ""
echo "== Nätverk =="
expect "HTTP 80 direkt till en webbserver"                     nej "$(yes_if port_open "$FIRST_PUBLIC" 80)"
expect "SSH 22 direkt till en webbserver"                      nej "$(yes_if port_open "$FIRST_PUBLIC" 22)"
expect "SSH 22 till bastion härifrån (ja under arbetet, nej i drift)" "$([[ "$ADMIN_CIDR" == */32 ]] && echo ja || echo nej)" "$(yes_if port_open "$BASTION_IP" 22)"
expect "Bastion tar bara emot SSH från admin-nätet ($ADMIN_CIDR)" ja "$(yes_if equals "$(aws ec2 describe-security-groups --region "$Region" --filters "Name=group-name,Values=$EnvName-bastion-sg" --query 'SecurityGroups[0].IpPermissions[].IpRanges[].CidrIp' --output text | tr -d '\r')" "$ADMIN_CIDR")"
expect "VPC Flow Logs loggar nekad trafik"                     ja  "$(yes_if equals "$(aws ec2 describe-flow-logs --region "$Region" --filter "Name=resource-id,Values=$(stack_output network VpcId)" --query 'FlowLogs[0].[FlowLogStatus,TrafficType]' --output text | tr '\t' ' ')" "ACTIVE REJECT")"
expect "Väg från de privata subnäten till internet"            nej "$(yes_if bash -c "aws ec2 describe-route-tables --region $Region --route-table-ids $(stack_output network PrivateRouteTableId) --output text | grep -q 0.0.0.0/0")"

echo ""
echo "== Databas, lagring och backup =="
expect "Databasen är publikt åtkomlig"                         nej "$(yes_if equals "$(db PubliclyAccessible)" True)"
expect "Multi-AZ"                                              "$([ "$DbMultiAZ" = true ] && echo ja || echo nej)" "$(yes_if equals "$(db MultiAZ)" True)"
expect "Databasens lagring är krypterad"                       ja  "$(yes_if equals "$(db StorageEncrypted)" True)"
expect "EFS är krypterad"                                      ja  "$(yes_if equals "$(aws efs describe-file-systems --region "$Region" --file-system-id "$EFS_ID" --query 'FileSystems[0].Encrypted' --output text)" True)"
expect "EFS är monterad på wp-content med TLS"                 ja  "$(remote on_web "findmnt -n -o FSTYPE /var/www/html/wp-content | grep -q nfs4 && grep -q 'wp-content efs _netdev,tls' /etc/fstab && echo ok")"
expect "Backup-bucketen finns kvar om stacken tas bort"        ja  "$(yes_if bash -c "aws cloudformation get-template --region $Region --stack-name $(stack_name backup) --query TemplateBody --output text | grep -q 'DeletionPolicy: Retain'")"
expect "Det finns en databasbackup"                            ja  "$(yes_if bash -c "aws s3 ls s3://$B/db/ | grep -q '\.sql\.gz'")"
expect "Backup-bucketen är versionshanterad"                   ja  "$(yes_if equals "$(aws s3api get-bucket-versioning --bucket "$B" --query Status --output text)" Enabled)"
expect "Databasdumpar raderas efter $BackupRetentionDays dagar"  ja  "$(yes_if equals "$(aws s3api get-bucket-lifecycle-configuration --bucket "$B" --query "Rules[?ID=='databasdumpar-30-dagar'].Expiration.Days" --output text)" "$BackupRetentionDays")"
expect "Webbservern kan skriva backup"                         ja  "$(remote on_web "echo verify | aws s3 cp - s3://$B/status/verify-test.txt --region $Region && echo ok")"
expect "Webbservern kan läsa backuperna"                       ja  "$(remote on_web "aws s3 ls s3://$B/db/ --region $Region > /dev/null && echo ok")"
expect "Webbservern kan radera en backup"                      nej "$(remote on_web "aws s3api delete-object --bucket $B --key status/verify-test.txt --region $Region > /dev/null && echo ok")"
expect "Servern lagrar inga AWS-nycklar (~/.aws saknas)"       ja  "$(remote on_web "sudo test ! -e /root/.aws/credentials && test ! -e /home/ec2-user/.aws/credentials && echo ok")"

echo ""
echo "== WordPress och säkerhet =="
expect "WordPress är installerat och når databasen"            ja  "$(remote on_web "sudo /usr/local/bin/wp --allow-root --path=/var/www/html core is-installed && echo ok")"
expect "Alla webbservrar kräver IMDSv2"                        ja  "$(yes_if equals "$(aws ec2 describe-instances --region "$Region" --filters "Name=tag:Name,Values=$EnvName-web" Name=instance-state-name,Values=running --query "length(Reservations[].Instances[?MetadataOptions.HttpTokens!='required'][])" --output text | tr -d '\r')" 0)"
expect "Bastion når databasen (MySQL 3306)"                    nej "$(remote on_bastion "timeout 5 bash -c 'exec 3<>/dev/tcp/$DB_HOST/3306' && echo ok")"
expect "Webbservern kan läsa databasens huvudlösenord"         nej "$(remote on_web "aws secretsmanager get-secret-value --region $Region --secret-id $EnvName/db/master > /dev/null && echo ok")"

echo ""
echo "== IAM: least privilege (IAM:s policysimulator) =="
expect "Webbrollen får skriva backup"                          ja  "$(yes_if allowed "$(ROLE web-ec2-role)" s3:PutObject "arn:aws:s3:::$B/db/test.sql.gz")"
expect "Webbrollen får radera backup"                          nej "$(yes_if allowed "$(ROLE web-ec2-role)" s3:DeleteObject "arn:aws:s3:::$B/db/test.sql.gz")"
expect "Konsulten får se instanser"                            ja  "$(yes_if allowed "$(ROLE konsult-read)" ec2:DescribeInstances)"
expect "Konsulten får läsa larm"                               ja  "$(yes_if allowed "$(ROLE konsult-read)" cloudwatch:DescribeAlarms)"
expect "Konsulten får läsa loggar"                             ja  "$(yes_if allowed "$(ROLE konsult-read)" logs:GetLogEvents)"
expect "Konsulten får stoppa servrar"                          nej "$(yes_if allowed "$(ROLE konsult-read)" ec2:StopInstances)"
expect "Konsulten får läsa backupfiler"                        nej "$(yes_if allowed "$(ROLE konsult-read)" s3:GetObject "arn:aws:s3:::$B/db/test.sql.gz")"
expect "Konsulten får läsa databasens lösenord"                nej "$(yes_if allowed "$(ROLE konsult-read)" secretsmanager:GetSecretValue)"
expect "Drift-rollen får starta servrar i Stockholm"           ja  "$(yes_if allowed "$(ROLE drift-admin)" ec2:RunInstances "" eu-north-1)"
expect "Drift-rollen får starta servrar utanför Sverige"       nej "$(yes_if allowed "$(ROLE drift-admin)" ec2:RunInstances "" eu-west-1)"
expect "Driftanvändaren får göra något utan att byta roll"     nej "$(yes_if allowed "arn:aws:iam::$ACCOUNT:user/$EnvName-drift-1" ec2:RunInstances "" eu-north-1)"
expect "Driftanvändaren får byta till drift-rollen"            ja  "$(yes_if allowed "arn:aws:iam::$ACCOUNT:user/$EnvName-drift-1" sts:AssumeRole "$(ROLE drift-admin)")"
expect "Rollerna för drift och konsult kräver MFA"             ja  "$(yes_if bash -c "aws iam get-role --role-name $EnvName-drift-admin --output json | grep -q MultiFactorAuthPresent && aws iam get-role --role-name $EnvName-konsult-read --output json | grep -q MultiFactorAuthPresent")"

# ---------------- Övervakning ----------------
ALARMS=("$EnvName-cpu-hog" "$EnvName-minne" "$EnvName-disk" "$EnvName-unhealthy" "$EnvName-5xx" \
        "$EnvName-db-cpu" "$EnvName-db-lagring" "$EnvName-sajtkoll" "$EnvName-backup")
TOPIC_ARN=$(stack_output monitoring AlarmTopicArn)
# group_metric <namnrymd> <mätvärde>: antal datapunkter för gruppen de senaste 15 minuterna
group_metric() {
  aws cloudwatch get-metric-statistics --region "$Region" --namespace "$1" --metric-name "$2" \
    --dimensions "Name=AutoScalingGroupName,Value=$ASG" \
    --start-time "$(date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --period 60 --statistics Maximum --query 'length(Datapoints)' --output text
}
agent_on_all() {
  local ip
  for ip in $(echo "$INSTANCES" | awk '{print $2}'); do
    [ "$(on_host "$ip" "systemctl is-active amazon-cloudwatch-agent" 2> /dev/null | tail -n 1)" = "active" ] || return 1
  done
}
stream_per_server() {
  local id
  for id in $(echo "$INSTANCES" | awk '{print $1}'); do
    [ "$(aws logs describe-log-streams --region "$Region" --log-group-name "/$EnvName/httpd/access" \
      --log-stream-name-prefix "$id" --query 'length(logStreams)' --output text)" -ge 1 ] 2> /dev/null || return 1
  done
}
lambda_ok() {  # <funktion>: ja om svaret innehåller "ok": 1
  aws lambda invoke --region "$Region" --function-name "$1" lambda-svar.json > /dev/null || return 1
  grep -q '"ok": 1' lambda-svar.json
  local rc=$?
  rm -f lambda-svar.json
  return $rc
}
site_check_ok() {
  aws lambda invoke --region "$Region" --function-name "$EnvName-sajtkoll" sajtkoll-svar.json > /dev/null || return 1
  grep -q '"ok": 1' sajtkoll-svar.json
  local rc=$?
  rm -f sajtkoll-svar.json
  return $rc
}

echo ""
echo "== Övervakning =="
expect "Webbrollen har CloudWatchAgentServerPolicy"            ja  "$(yes_if bash -c "aws iam list-attached-role-policies --role-name $EnvName-web-ec2-role --query 'AttachedPolicies[].PolicyName' --output text | grep -q CloudWatchAgentServerPolicy")"
expect "Agentens konfiguration finns i Parameter Store"        ja  "$(yes_if aws ssm get-parameter --region "$Region" --name "AmazonCloudWatch-$EnvName")"
expect "CloudWatch-agenten körs på alla webbservrar"           ja  "$(yes_if agent_on_all)"
expect "Tillgängligt minne för gruppen kommer in (CWAgent)"    ja  "$(yes_if at_least "$(group_metric CWAgent mem_available_percent)" 1)"
expect "Disk för gruppen kommer in (CWAgent)"                  ja  "$(yes_if at_least "$(group_metric CWAgent disk_used_percent)" 1)"
expect "Varje server har en loggström i access-loggen"         ja  "$(yes_if stream_per_server)"
expect "Alla log groups har $LogGroupRetentionDays dagars lagringstid" ja "$(yes_if equals "$(aws logs describe-log-groups --region "$Region" --log-group-name-prefix "/$EnvName/" --query "length(logGroups[?retentionInDays!=\`$LogGroupRetentionDays\`])" --output text)" 0)"
expect "Alla ${#ALARMS[@]} larm finns och skickar till $EnvName-larm" ja "$(yes_if equals "$(aws cloudwatch describe-alarms --region "$Region" --alarm-names "${ALARMS[@]}" --query "length(MetricAlarms[?contains(AlarmActions, '$TOPIC_ARN')])" --output text)" "${#ALARMS[@]}")"
expect "Prenumerationen på larmen är bekräftad"                ja  "$(yes_if bash -c "aws sns list-subscriptions-by-topic --region $Region --topic-arn $TOPIC_ARN --query 'Subscriptions[0].SubscriptionArn' --output text | grep -q '^arn:'")"
expect "Dashboarden $EnvName-drift finns"                      ja  "$(yes_if aws cloudwatch get-dashboard --region "$Region" --dashboard-name "$EnvName-drift")"
expect "Schemat för sajtkollen är aktivt"                      ja  "$(yes_if equals "$(aws events describe-rule --region "$Region" --name "$EnvName-sajtkoll-schema" --query State --output text)" ENABLED)"
expect "Sajtkollen (Lambda) når sajten utifrån"                ja  "$(yes_if site_check_ok)"
expect "Backupkontrollen (Lambda) hittar nattens backup"       ja  "$(yes_if lambda_ok "$EnvName-backupkoll")"
expect "Larmgränser: CPU $CpuAlarmPercent %, minne 80 %, disk $DiskAlarmPercent %" ja "$(yes_if equals "$(aws cloudwatch describe-alarms --region "$Region" --alarm-names "$EnvName-cpu-hog" "$EnvName-disk" "$EnvName-minne" --query 'MetricAlarms[].Threshold' --output text | tr '\t' ' ')" "$CpuAlarmPercent.0 $DiskAlarmPercent.0 $MemoryAvailableAlarmPercent.0")"
expect "Budgeten $EnvName-budget finns ($BudgetLimitUsd USD/mån)"  ja  "$(yes_if equals "$(aws budgets describe-budget --region us-east-1 --account-id "$ACCOUNT" --budget-name "$EnvName-budget" --query 'Budget.BudgetLimit.Amount' --output text | tr -d '\r' | cut -d. -f1)" "$BudgetLimitUsd")"
expect "Något larm är i läget ALARM"                           nej "$(yes_if at_least "$(aws cloudwatch describe-alarms --region "$Region" --alarm-names "${ALARMS[@]}" --state-value ALARM --query 'length(MetricAlarms)' --output text)" 1)"

echo ""
echo "Lastbalanserare: $ALB_DNS"
echo "Webbservrar:"
echo "$INSTANCES" | awk '{printf "  %-21s %-14s %s\n", $1, $2, $3}'
echo ""
echo "Resultat: $PASS OK, $FAIL fel av $((PASS + FAIL)) tester"
[ "$FAIL" -eq 0 ]
