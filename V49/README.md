# V49 – Slutuppgift: Nordvik Fastigheter AB

**Kurs:** Amazon Web Services · **Vecka:** 49 · **Uppgift:** 8 av 8 (examination) · **Företag:** Nordvik Fastigheter AB

Hyresgästportalen (WordPress) för Nordvik Fastigheter AB, provisionerad med CloudFormation
i eu-north-1 (Stockholm). Lösningen är skalbar (2–6 webbservrar, med schemalagd
uppskalning inför månadsskiftet), klarar att en server eller en hel tillgänglighetszon
faller bort, har defense in depth i nätverket, least privilege med sex IAM-roller och MFA,
backup i 30 dagar som servrarna inte kan radera, central övervakning med larm till
driftmejlet och en budget på 120 USD i månaden.

Hela miljön byggs med `./deploy.sh` och rivs med `./destroy.sh`. Den byggdes, testades,
revs och byggdes sedan upp igen från grunden med samma kod från repot.

## Innehåll

1. [Krav och lösning](#krav-och-lösning)
2. [Arkitektur](#arkitektur)
3. [Dimensionering](#dimensionering)
4. [Stackar, filer och körning](#stackar-filer-och-körning)
5. [Delmoment 1: Compute](#delmoment-1-compute)
6. [Delmoment 2: IAM](#delmoment-2-iam)
7. [Delmoment 3: Nätverk och säkerhet](#delmoment-3-nätverk-och-säkerhet)
8. [Delmoment 4: Storage, databas och backup](#delmoment-4-storage-databas-och-backup)
9. [Delmoment 5: IaC](#delmoment-5-iac)
10. [Delmoment 6: Skalbarhet och tillgänglighet](#delmoment-6-skalbarhet-och-tillgänglighet)
11. [Delmoment 7: Central monitorering](#delmoment-7-central-monitorering)
12. [Delmoment 8: Cloud native](#delmoment-8-cloud-native)
13. [Verifiering](#verifiering)
14. [Kostnad](#kostnad)
15. [Avgränsningar](#avgränsningar)
16. [Lärdomar och förbättringar](#lärdomar-och-förbättringar)
17. [Rivning](#rivning)
18. [Git-historik](#git-historik)

## Krav och lösning

| Krav från Nordvik | Lösning |
|---|---|
| Cirka 2 600 besök per dag, 10–20 samtidiga besökare, upp mot 120 vid månadsskiftet | Auto Scaling 2–6 servrar, target tracking på 50 % CPU, schemalagd uppskalning den 25:e |
| Svara även om en server eller en hel zon faller bort | ALB och servrar i två zoner, RDS Multi-AZ, EFS i två zoner. Testat med zonbortfall |
| Databas 2 GB (+100 MB/mån), filer 20 GB (+500 MB/mån) | RDS 20 GB gp3, EFS med Infrequent Access efter 30 dagar |
| Backup i 30 dagar utanför servrarna | Versionshanterad S3-bucket, livscykel 30 dagar, nattlig backup, kontroll med Lambda |
| IT-drift administrerar, konsult får bara läsa | Roller med MFA: `nordvik-drift-admin` och `nordvik-konsult-read` |
| Servrarna läser och skriver backup men raderar inte, utan nycklar | Instansroll med uttryckligt nekande, och bucketens policy nekar också |
| Databasen aldrig nåbar från internet | Privata subnät utan väg till internet, `PubliclyAccessible: false`, security group bara från webbservrarna |
| Administrativ åtkomst bara från kontorsnätet | Parametern `AdminCidr` på bastion. Min IP under arbetet, `198.51.100.0/24` i drift |
| Larm vid CPU > 70 % i 5 min, minne > 80 %, disk > 80 % | CloudWatch-agenten och larm till SNS `nordvik-larm` |
| Högst 120 USD/mån, budget med larm | `nordvik-budget` som kod, larm vid 80 % faktisk och 100 % prognos |
| All data i Sverige | Allt i eu-north-1. Drift-rollen nekas att skapa resurser i andra regioner |
| Mindre tid på serverunderhåll | Hanterade tjänster idag, strategi mot containers på Fargate |

## Arkitektur

```
                                   Internet
                                       │ HTTP 80
                        ┌──────────────▼──────────────┐
  Kontorsnätet ─SSH 22─►│ nordvik-vpc 10.20.0.0/16     │      eu-north-1 (Stockholm)
  198.51.100.0/24       │                              │
                        │  nordvik-mgmt   ┌─────────┐  │
                        │  10.20.0.0/24   │ bastion │──┼─SSH─┐
                        │                 └─────────┘  │     │
                        │  ┌── eu-north-1a ──┐ ┌── eu-north-1b ──┐
                        │  │ public-a        │ │ public-b        │   ALB nordvik-alb
                        │  │ 10.20.1.0/24    │ │ 10.20.2.0/24    │   i båda zonerna
                        │  │ webb (1–3)      │ │ webb (1–3)      │◄──┘ (HTTP bara från ALB)
                        │  ├─────────────────┤ ├─────────────────┤
                        │  │ private-a       │ │ private-b       │   ingen väg till internet
                        │  │ 10.20.11.0/24   │ │ 10.20.12.0/24   │
                        │  │ RDS primär/     │ │ RDS standby/    │   MySQL 3306, NFS 2049
                        │  │ EFS mount       │ │ EFS mount       │   bara från webbservrarna
                        │  └─────────────────┘ └─────────────────┘
                        └──────────────────────────────┘
   Utanför VPC:t:  S3 backup (versionshanterad)   Secrets Manager   CloudWatch (larm, loggar,
                   Lambda sajtkoll och backupkoll   SNS nordvik-larm    dashboard, Flow Logs)
```

VPC:ns resource map visar subnäten i de två zonerna, route tables och internet gateway.
De privata subnäten har en egen route table utan väg ut.

![VPC resource map](bilder/06-vpc-resouce-map.png)

## Dimensionering

Siffrorna i underlaget styr storleken:

- **Kapacitet per server:** en t3.micro klarar cirka 30 samtidiga besökare vid 70 % CPU,
  alltså cirka 2,3 % CPU per besökare. Skalningens mål måste ligga under larmgränsen
  70 %, annars larmar det innan gruppen hunnit skala. Med målet **50 %** klarar en server
  cirka 21 besökare.
- **Toppen vid månadsskiftet:** 120 / 21 ≈ **6 servrar** (max).
- **Normal last:** 10–20 besökare ryms på en server, men kravet på att klara ett
  zonbortfall kräver **minst 2 servrar, en per zon** (min).
- **Månadsskiftet är känt i förväg:** en ny server tar cirka 10 minuter att installera,
  så gruppen höjs till minst **4 servrar den 25:e kl. 06** och sänks igen **den 2:a kl. 22**.
- **Trafik:** 2 600 besök × 2 MB ≈ 5,2 GB per dag, cirka 156 GB per månad ut.
- **Databas:** 2 GB och +100 MB per månad ryms i 20 GB gp3 i många år.
- **Filer:** 20 GB och +500 MB per månad på EFS, där filer som inte lästs på 30 dagar
  flyttas till Infrequent Access.

## Stackar, filer och körning

| Stack | Template | Innehåll |
|-------|----------|----------|
| `nordvik-budget` | `templates/00-budget.yaml` | Budget 120 USD/mån med larm. Byggs i us-east-1. Rivs aldrig |
| `nordvik-backup` | `templates/01-backup.yaml` | Versionshanterad backup-bucket, 30 dagar. Rivs aldrig |
| `nordvik-iam` | `templates/02-iam.yaml` | Webbrollen, drift-rollen, konsult-rollen, grupper och användare |
| `nordvik-network` | `templates/03-network.yaml` | VPC, subnät, NACL:er, security groups, VPC Flow Logs |
| `nordvik-data` | `templates/04-data.yaml` | Lösenord i Secrets Manager, RDS MariaDB Multi-AZ, EFS |
| `nordvik-app` | `templates/05-app.yaml` | Bastion, ALB, launch template, Auto Scaling, agentens konfiguration, loggrupper |
| `nordvik-monitoring` | `templates/06-monitoring.yaml` | SNS, 9 larm, dashboard, sparade sökningar, Lambda för sajtkoll och backupkontroll |

| Skript | Vad det gör |
|---|---|
| `deploy.sh` | Validerar och bygger alla stackar i rätt ordning |
| `install-wordpress.sh` | Skapar databasanvändaren, installerar WordPress och tar första backupen |
| `restore-wordpress.sh` | Återställer databasen och filerna från backup-bucketen |
| `verify.sh` | 72 tester av kraven, bland annat med IAM:s policysimulator |
| `test-availability.sh` | Tar bort en server eller simulerar att en hel zon faller bort |
| `load-test.sh` | Belastar CPU på alla servrar och följer skalningen |
| `stress-test.sh` | Testar larmkedjan, minne, disk och sjuka servrar |
| `preview-change.sh` | Förhandsgranskar en ändring med ett change set |
| `destroy.sh` | Tar en sista backup och river allt utom backup och budget |

Parametrarna ligger i `parameters/prod.env`. E-postadressen för larm och budget ligger i
`parameters/prod.local.env`, som står i `.gitignore` och aldrig kommer till GitHub.

```bash
cd V49
cp parameters/prod.local.env.example parameters/prod.local.env   # driftmejlet
./deploy.sh                    # alla stackar, 30–40 minuter
./install-wordpress.sh         # eller ./restore-wordpress.sh efter en ombyggnad
./verify.sh                    # 72 tester
./destroy.sh                   # sista backup, river allt utom backup och budget
```

![deploy.sh klar](bilder/01-deploy.png)

![Stackarna i eu-north-1](bilder/02-stacks.png)

`novatrix-backup` i listan hör till kursens tidigare uppgifter och är inte en del av
Nordviks lösning.

## Delmoment 1: Compute

Webbservrarna startas från launch templaten `nordvik-web-lt` (Amazon Linux 2023, t3.micro)
och installeras helt av user data. Varje ny server blir därför identisk, oavsett om den
startas vid bygget, av skalningen eller som ersättning för en trasig server:

1. Apache, PHP och verktyg installeras, med säkerhetshuvuden och stängd `install.php`.
2. WordPress (svensk version) packas upp.
3. EFS monteras på `wp-content` med TLS.
4. `wp-config.php` skapas med lösenord och gemensamma nycklar från Secrets Manager.
5. Nattlig backup schemaläggs. Bara servern med lägst instans-ID kör den.
6. CloudWatch-agenten startas med konfigurationen från Parameter Store.
7. `health.html` skapas först när allt fungerar, och servern signalerar till CloudFormation.

Misslyckas installationen skapas ingen hälsokontrollsida. Lastbalanseraren markerar då
servern som sjuk, och Auto Scaling ersätter den automatiskt.

Ingen server har några nycklar. Rättigheterna kommer från instansrollen, och IMDSv2 krävs,
vilket skyddar metadatan mot SSRF-attacker:

```yaml
        IamInstanceProfile:
          Name: { "Fn::ImportValue": !Sub "${EnvName}-WebInstanceProfileName" }
        MetadataOptions:
          HttpTokens: required        # IMDSv2
          HttpEndpoint: enabled
```

![Launch template med instansroll och IMDSv2](bilder/15-launch-template.png)

![Hyresgästportalen via lastbalanseraren](bilder/05-portal.png)

## Delmoment 2: IAM

Ingen person har behörigheter direkt. Användarna ligger i grupper som bara får **byta till
en roll**, och bara med MFA. Tjänsterna har var sin roll med just det de behöver.

| Roll | Används av | Får |
|---|---|---|
| `nordvik-web-ec2-role` | Webbservrarna (instance profile) | Skriva och läsa backup, aldrig radera. Läsa sina två hemligheter. CloudWatch-agenten |
| `nordvik-drift-admin` | IT-drift (3 användare), med MFA | Administrera allt, men bara i eu-north-1 |
| `nordvik-konsult-read` | Extern konsult, med MFA | Se instanser, larm och loggar. Uttryckligt nekande för data, lösenord och ändringar |
| `nordvik-sajtkoll-role` | Lambda sajtkoll | Egen logg, mätvärden i `Nordvik/SiteCheck` |
| `nordvik-backupkoll-role` | Lambda backupkoll | Lista backuper (inte läsa innehåll), mätvärden i `Nordvik/Backup` |
| `nordvik-flowlogs-role` | VPC Flow Logs | Skriva till sin egen loggrupp |

![De sex rollerna](bilder/11-iam-roles.png)

Tre användare för IT-drift och en för konsulten skapas i koden. De ligger i grupper som
bara får byta lösenord, lägga till sin egen MFA och byta till sin roll:

```yaml
  DriftGroup:
    Type: AWS::IAM::Group
    Properties:
      GroupName: !Sub "${EnvName}-drift"
      ManagedPolicyArns:
        - !Ref SelfServiceMfaPolicy            # eget lösenord och egen MFA
      Policies:
        - PolicyName: byt-till-drift-admin
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: sts:AssumeRole
                Resource: !GetAtt DriftAdminRole.Arn

  DriftUser1:
    Type: AWS::IAM::User
    Properties:
      UserName: !Sub "${EnvName}-drift-1"     # likadant för drift-2 och drift-3
      Groups: [!Ref DriftGroup]

  KonsultUser:
    Type: AWS::IAM::User
    Properties:
      UserName: !Sub "${EnvName}-konsult-1"
      Groups: [!Ref KonsultGroup]           # får bara byta till nordvik-konsult-read
```

| Användare | Grupp | Roll (med MFA) |
|---|---|---|
| `nordvik-drift-1`, `-2`, `-3` | `nordvik-drift` | `nordvik-drift-admin` |
| `nordvik-konsult-1` | `nordvik-konsult` | `nordvik-konsult-read` |

Användarna är alltså inte administratörer i sig. Rättigheterna gäller bara under en
rollsession på högst en timme, kräver MFA och loggas. Användarna skapas utan lösenord:
i drift ger administratören varje person ett lösenord, och personen lägger själv till MFA.

Drift-rollen kräver MFA i sin trust policy och nekar allt utanför Sverige, utom globala
tjänster som IAM och Budgets:

```yaml
      AssumeRolePolicyDocument:
        Statement:
          - Effect: Allow
            Principal: { AWS: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:root" }
            Action: sts:AssumeRole
            Condition:
              Bool:
                aws:MultiFactorAuthPresent: "true"
      ...
              - Sid: NekaAndraRegioner
                Effect: Deny
                NotAction: [iam:*, sts:*, budgets:*, ce:*, ...]
                Resource: "*"
                Condition:
                  StringNotEquals:
                    aws:RequestedRegion: !Ref Region     # eu-north-1
```

![MFA-villkoret i drift-rollen](bilder/12-drift-admin-trust.png)

Konsultens roll bygger på de AWS-hanterade policyerna ViewOnlyAccess och
CloudWatchReadOnlyAccess, plus ett uttryckligt nekande. Ett uttryckligt nekande går före
alla tillåtelser. Även om AWS skulle utöka en hanterad policy kan konsulten aldrig läsa
backuper eller lösenord:

```yaml
              - Sid: NekaDataOchHemligheter
                Effect: Deny
                Action:
                  - s3:GetObject*
                  - secretsmanager:GetSecretValue
                  - ssm:GetParameter*
                  - ec2:GetPasswordData
                  - rds-db:connect
                Resource: "*"
```

Testat genom att byta till konsultrollen i konsolen. Konsulten ser larmen, men nekas att
öppna en backupfil och att stoppa en server, med "explicit deny in an identity-based
policy":

![Konsulten ser larmen](bilder/13-consultant-alarms.png)

![Konsulten nekas att läsa en backup](bilder/14-consultant-denied.png)

![Konsulten nekas att stoppa en server](bilder/14b-consultant-denied-ec2.png)

## Delmoment 3: Nätverk och säkerhet

Varje lager stoppar något, så att ett misstag i ett lager inte räcker för ett intrång:

| Lager | Skydd |
|---|---|
| **Subnät** | Databas och EFS i privata subnät utan väg till internet. Bastion i ett eget management-subnät |
| **NACL** (stateless, per subnät) | Privata subnät tar bara emot MySQL och NFS från webbsubnäten. Management-subnätet tar bara emot SSH från admin-nätet |
| **Security groups** (stateful, grupp mot grupp) | ALB ← internet:80. Webb ← bara ALB:80 och bastion:22. Databas ← bara webb:3306. EFS ← bara webb:2049. Ingen utgående trafik från databas och EFS |
| **Instans** | IMDSv2, ingen nyckel, säkerhetshuvuden i Apache, stängd `install.php` |
| **Data** | Kryptering i vila (RDS, EFS, S3) och under transport (TLS mot RDS och EFS, S3 kräver HTTPS) |
| **Hemligheter** | Slumpade lösenord i Secrets Manager. Webbservern når bara sina egna två |
| **Spårbarhet** | VPC Flow Logs loggar nekad trafik till CloudWatch |

![Security groups](bilder/07-security-groups.png)

Webbservrarna tar bara emot trafik från andra security groups, aldrig från en IP-adress:

```yaml
  WebFromAlb:
    Type: AWS::EC2::SecurityGroupIngress
    Properties:
      GroupId: !Ref WebSg
      IpProtocol: tcp
      FromPort: 80
      ToPort: 80
      SourceSecurityGroupId: !Ref AlbSg
```

![Webbservrarnas inkommande regler](bilder/08-web-sg-inbound.png)

![NACL för de privata subnäten](bilder/09-nacl-private.png)

Flow Logs visar nekad trafik per nätverkskort, till exempel försök från internet att nå
servrarna på portar som inte är öppna:

![VPC Flow Logs med nekad trafik](bilder/10-flow-logs.png)

### Administrativ åtkomst: från min IP till kontorsnätet

Administrativ åtkomst sker bara via bastion. Bastion är den enda vägen in med SSH, och
webbservrarna tar bara emot SSH från bastions security group. Vilket nät som får nå
bastion styrs av en parameter. Under arbetet sätter `deploy.sh` min egen IP. Vid
driftsättning tas `#` bort i `parameters/prod.env`:

```
# Vid driftsättning: ta bort # på raden nedan, så gäller bara Nordviks kontorsnät.
AdminCidr=198.51.100.0/24
```

Ändringen förhandsgranskas med `./preview-change.sh network`. Change setet visar att bara
bastions security group och NACL-reglerna för SSH ändras, och att inget byts ut. I drift
genomförs den med `./deploy.sh`. Under arbetet genomfördes den inte, eftersom jag inte
sitter på Nordviks kontorsnät och då skulle låsa ute mig själv.

![Change set för kontorsnätet](bilder/32-office-network-change-set.png)

## Delmoment 4: Storage, databas och backup

**Databasen:** RDS MariaDB `nordvik-db` (db.t4g.micro, 20 GB gp3, krypterad) med
**Multi-AZ**. En standby i den andra zonen hålls synkroniserad och tar över automatiskt.
Databasen har ingen publik adress och ligger i de privata subnäten.

![RDS med Multi-AZ](bilder/19-rds-multi-az.png)

**Filerna:** `wp-content` ligger på EFS `nordvik-efs`, monterad med TLS på alla servrar,
med mount targets i båda privata subnäten. Uppladdade filer finns därför kvar när en
server byts ut, och alla servrar ser samma filer.

![EFS i två zoner](bilder/20-efs.png)

**Backup:** varje natt kl. 03 dumpas databasen till `db/`, och uppladdade filer speglas
till `uploads/` med `aws s3 sync`, utan `--delete`. Bucketen är versionshanterad. En
ändrad eller överskriven fil sparas som tidigare version, och livscykelregler tar bort
dumpar och gamla versioner efter 30 dagar. Det kostar bara för det som ändras, i stället
för en ny kopia av 20 GB varje natt.

![Livscykelregler i backup-bucketen](bilder/21-s3-backup.png)

Servrarna får aldrig radera backuper. Det nekas i två lager: i instansrollen och i
bucketens egen policy, som gäller även om rollen av misstag skulle få fler rättigheter:

```yaml
          - Sid: WebbservrarnaFarAldrigRadera
            Effect: Deny
            Principal: "*"
            Action:
              - s3:DeleteObject
              - s3:DeleteObjectVersion
              - s3:PutLifecycleConfiguration
              - s3:PutBucketVersioning
            Resource:
              - !GetAtt BackupBucket.Arn
              - !Sub "${BackupBucket.Arn}/*"
            Condition:
              ArnLike:
                aws:PrincipalArn: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${EnvName}-web-ec2-role"
```

Lambda-funktionen `nordvik-backupkoll` kontrollerar varje timme att nattens backup finns,
är yngre än 26 timmar och inte är tom. Annars larmar `nordvik-backup`. En backup som tyst
slutar fungera upptäcks annars först när den behövs.

![Backupkontrollen](bilder/31-backup-check.png)

Bucketen och budgeten ligger i långlivade stackar med `DeletionPolicy: Retain` och rivs
aldrig. Backuperna finns alltså kvar när miljön rivs, och `./restore-wordpress.sh`
återställer databasen och filerna i en ny miljö.

## Delmoment 5: IaC

Hela lösningen är CloudFormation i sju stackar, versionshanterad i GitHub.

- **Lager som bygger på varandra:** stackarna kopplas ihop med exporter och `Fn::ImportValue`,
  och byggs i ordning: budget → backup → iam → network → data → app → monitoring.
  Övervakningen byggs sist och rivs först, eftersom larmen använder exporter från app-stacken.
- **Parametriserad:** allt som skiljer sig mellan miljöer ligger i `parameters/prod.env`
  (namn, nät, storlekar, trösklar, budget). `test.env` bygger en mindre testmiljö från
  samma templates.
- **Inga hemligheter i koden:** lösenord slumpas av Secrets Manager och läses med dynamiska
  referenser (`{{resolve:secretsmanager:...}}`). E-postadressen ligger i en lokal fil.
- **Kontrollerade ändringar:** `preview-change.sh` visar ett change set innan något ändras,
  och `verify.sh` kontrollerar att nätverket inte ändrats utanför koden (drift detection).
- **Återskapbar:** miljön revs och byggdes upp igen från grunden med samma kod från repot,
  bara med `./deploy.sh` och `./install-wordpress.sh`.

**Budgeten i us-east-1:** CloudFormation kan inte skapa `AWS::Budgets::Budget` från
eu-north-1. Budgets är en global tjänst för fakturering, så budgeten byggs i en egen liten
stack i us-east-1. Den innehåller ingen kunddata, bara en kostnadsgräns och en e-postadress,
så kravet att all data ska ligga i Sverige gäller fortfarande.

## Delmoment 6: Skalbarhet och tillgänglighet

Lastbalanseraren `nordvik-alb` finns i båda zonerna och skickar trafik till Auto
Scaling-gruppen `nordvik-web-asg`. Hälsokontrollen på `/health.html` görs var 15:e sekund.
En server som inte svarar tas ur trafiken och ersätts.

![Auto Scaling-gruppen, 2–6 servrar](bilder/16-asg.png)

![Friska servrar i två zoner](bilder/18-target-group.png)

Gruppen skalar med target tracking på 50 % CPU, och höjs i förväg inför månadsskiftet:

```yaml
  PeakStart:
    Type: AWS::AutoScaling::ScheduledAction
    Properties:
      AutoScalingGroupName: !Ref WebAsg
      Recurrence: "0 6 25 * *"       # den 25:e kl. 06.00
      TimeZone: Europe/Stockholm
      MinSize: !Ref PeakMinSize      # 4
      MaxSize: !Ref AsgMaxSize       # 6
```

![Target tracking på 50 % CPU](bilder/17-schedule-scaling.png)

![Schemalagd skalning den 25:e och 2:a](bilder/17b-schedule-scaling.png)

Under lasttestet skalade gruppen från 2 till 4 och sedan till 6 servrar:

![Skalning från 2 till 6 servrar](bilder/25-scaling.png)

### Test: en hel zon faller bort

`./test-availability.sh zon` simulerar att eu-north-1b faller bort. Apache stoppas på alla
servrar i zonen, och databasen tvingas byta till sin standby (failover).

| Tid | Vad som hände |
|---|---|
| 15:22:28 | Zonen "faller bort": servern i eu-north-1b stoppas, databasen byter zon |
| 15:22:39–15:23:03 | 7 fel på cirka 25 sekunder: 502 medan lastbalanseraren upptäcker den döda servern (2 × 15 s), 500 under databasbytet |
| 15:23:06 → | Allt svarar 200 från servern i eu-north-1a |
| 15:25:10 | Auto Scaling har markerat servern som sjuk och startat en ersättare |
| 15:26:08 | Den nya servern tar emot trafik. Två servrar i två zoner igen |

**Resultat: 222 av 229 förfrågningar fick svar 200 (96 %)**, med cirka 25 sekunders
avbrott, och gruppen var helt återställd efter knappt 4 minuter utan att någon gjorde något.

![Zontestet, början](bilder/23-zone-test.png)

![Zontestet, ersättningen och resultatet](bilder/23b-zone-test.png)

![Databasens failover-händelser](bilder/24-rds-failover.png)

Testet har en begränsning: zonen fungerar egentligen, så databasen kan hamna i den zon som
"föll bort". Vid ett riktigt zonbortfall är det standbyn i den fungerande zonen som tar över.

## Delmoment 7: Central monitorering

**Mätvärden:** EC2 mäter CPU utifrån. Minne och disk syns bara inifrån operativsystemet,
så varje server har CloudWatch-agenten. Konfigurationen ligger i Parameter Store
(`AmazonCloudWatch-nordvik`), och agenten räknar ihop värdena för hela gruppen. Larmen
tittar på gruppen och inte på enskilda servrar, eftersom servrarna byts ut hela tiden.

**Loggar:** Apaches access- och error-logg och backupens logg från alla servrar samlas i
loggrupper med 30 dagars lagring. De finns kvar när servrarna är borta och går att söka i
med Logs Insights. Fyra sökningar är sparade som kod.

![Statuskoder per server i Logs Insights](bilder/30-logs-insights.png)

**Larm** till SNS-ämnet `nordvik-larm`, som skickar e-post till driftmejlet:

| Larm | Villkor |
|---|---|
| `nordvik-cpu-hog` | CPU för gruppen > 70 % i 5 minuter (kravet) |
| `nordvik-minne` | Tillgängligt minne < 20 %, det vill säga minne > 80 % (kravet) |
| `nordvik-disk` | Disk > 80 % på någon server (kravet) |
| `nordvik-unhealthy` | Minst en sjuk server i 3 minuter |
| `nordvik-5xx` | Fler än 10 serverfel på 5 minuter |
| `nordvik-db-cpu` | Databasens CPU > 80 % i 10 minuter |
| `nordvik-db-lagring` | Mindre än 2 GB ledigt i databasen |
| `nordvik-sajtkoll` | Portalen svarar inte utifrån två gånger i rad |
| `nordvik-backup` | Nattens backup saknas, är för gammal eller är tom |

Minneslarmet bygger på `mem_available_percent`. Erfarenheten från v48 visade att
`mem_used_percent` räknar cache som ledigt minne, och på en t3.micro tar minnet slut innan
det värdet når 80 %. Tillgängligt minne under 20 % motsvarar kravet minne över 80 %.

![Prenumerationen bekräftad](bilder/04-sns-confimed.png)

![Alla larm](bilder/28-alarms-list.png)

Under lasttestet gick CPU-larmet redan när gruppen skalade från 4 servrar. Nya servrar
belastar CPU medan de installeras, innan de kan ta emot trafik. Det visar varför
schemalagd uppskalning före månadsskiftet behövs.

![CPU-larmet](bilder/26-cpu-alarm.png)

![Larmmejlet](bilder/27-alarm-mail.png)

Dashboarden `nordvik-drift` visar larmen överst och under dem CPU, minne och disk, antal
servrar, förfrågningar och fel, svarstider, databasen och statuskoder per server:

![Dashboarden nordvik-drift](bilder/29-dashboard.png)

**Budget:** `nordvik-budget` på 120 USD i månaden larmar vid 80 % av den faktiska kostnaden
och när prognosen för månaden överstiger 100 %. Min privata kursbudget på 10 USD finns
kvar bredvid, för att jag ska ha koll på vad labbarna kostar mig.

![Budgeten](bilder/03-budget.png)

## Delmoment 8: Cloud native

Nordvik vill minska tiden som IT-drift lägger på serverunderhåll. Det styr strategin.

**Redan gjort (steg 0 och 1):** databasen är RDS i stället för en egen databasserver,
filerna är EFS, lösenorden ligger i Secrets Manager, och lastbalanserare och Auto Scaling
ger skalning och självläkning. Två små jobb körs redan serverless: `nordvik-sajtkoll` och
`nordvik-backupkoll` (Lambda med EventBridge). De har inga servrar att sköta och kostar i
praktiken ingenting.

**Nästa steg (steg 2): webbservrarna till ECS på Fargate.** WordPress byggs en gång som en
avbild i ECR och körs som containrar bakom samma lastbalanserare, med samma RDS och EFS.
Lösenorden hämtas direkt från Secrets Manager och loggarna går till CloudWatch utan agent.

- **Skalbarhet:** en container startar på sekunder i stället för cirka 10 minuter. Det
  löser problemet från lasttestet, där nya servrar belastade gruppen under installationen.
- **Drift:** inga operativsystem att uppdatera, ingen bastion och ingen SSH. Samma testade
  avbild används varje gång, så ett byte av AMI, som PHP 8.5-felet under arbetet, kan inte
  ändra miljön utan att någon märker det.
- **Kostnad:** Fargate tar betalt per vCPU och GB minne per sekund. Med jämn last är det
  inte alltid billigare än EC2. Vinsten är främst mindre tid för underhåll.
- **Nackdelar:** nytt att lära sig (avbilder, register, task definitions), och felsökning
  sker i loggar i stället för på servern.

**Senare (steg 3):** Session Manager i stället för bastion (ingen öppen SSH-port alls),
AWS Backup för databas och EFS, och Aurora Serverless om databaslasten varierar mycket.

**Avgränsning:** CloudFront används inte, eftersom det cachar innehåll på platser utanför
Sverige, vilket krockar med kravet att all data ska ligga i Sverige.

## Verifiering

`./verify.sh` kör 72 tester mot den byggda miljön. Bland annat kontrolleras att alla
stackar är klara, att servrarna ligger i två zoner, att direkt åtkomst till webbservrarna
är stängd, att databasen är Multi-AZ och inte publik, att backupen är versionshanterad och
att servern kan skriva men inte radera.

IAM testas med **IAM:s policysimulator**. Den bevisar till exempel att konsulten kan se
instanser men inte läsa backuper, att drift-rollen kan starta servrar i Stockholm men inte
utanför Sverige, och att en driftanvändare inte kan göra något utan att byta roll.

![verify.sh, del 1](bilder/22-verify.png)

![verify.sh, del 2 och resultatet 72 av 72](bilder/22b-verify.png)

## Kostnad

Kostnaden är beräknad i AWS Pricing Calculator för eu-north-1:
**[Nordviks kalkyl] https://calculator.aws/#/estimate?id=9f59a9dd15be89cde653c2401a84d192deee5213**

| Del | Antaganden | USD/mån |
|---|---|---|
| EC2 webbservrar | 2 × t3.micro dygnet runt, detailed monitoring, 8 GB gp3, 156 GB trafik ut | 35,35 |
| EC2 vid månadsskiftet | 4 extra t3.micro i 192 timmar (8 dagar), alltså värsta fallet med 6 servrar | 7,86 |
| EC2 bastion | 1 × t3.micro dygnet runt | 8,55 |
| Elastic Load Balancing | 1 Application Load Balancer, 156 GB | 18,67 |
| RDS for MariaDB | db.t4g.micro **Multi-AZ**, 20 GB gp3 | 28,89 |
| EFS | 20 GB, Elastic throughput | 3,76 |
| S3 | 40 GB backup med versioner | 0,93 |
| VPC | 5 publika IPv4-adresser | 18,25 |
| CloudWatch | 12 mätvärden, 11 larm, 3 GB loggar, 1 dashboard | 6,34 |
| Secrets Manager | 4 hemligheter | 1,65 |
| **Summa enligt kalkylen** | | **130,25** |
| **12 månader** | | **1 563,00** |

![Pricing Calculator](bilder/35-pricing-calculator.png)

Kalkylatorn räknar inte med de gratisnivåer som alltid gäller, inte bara första året.
Med dem och de extra IP-adresserna vid månadsskiftet blir den verkliga kostnaden:

| | USD/mån |
|---|---|
| Enligt kalkylen | 130,25 |
| 100 GB trafik ut till internet är gratis varje månad (100 × 0,09) | −9 |
| CloudWatch: 10 mätvärden, 10 larm, 5 GB loggar och 3 dashboards gratis | −5,6 |
| Publika IPv4-adresser för server 3–6 vid månadsskiftet | +4 |
| **Verklig kostnad i värsta fall** | **ca 120** |

Lambda (cirka 9 000 körningar per månad), EventBridge och SNS ryms i gratisnivån.

**Slutsats:** i värsta fall, med alla 6 servrar dygnet runt under månadsskiftets 8 dagar,
ligger kostnaden på taket 120 USD. En vanlig månad blir den lägre, eftersom server 5 och 6
bara körs de timmar toppen varar. Marginalen är liten, och därför larmar budgeten redan vid
80 %. De största posterna är databasen med Multi-AZ, lastbalanseraren och de publika
IP-adresserna, som alla behövs för att klara kraven på tillgänglighet.

**Besparingar om det behövs:**
- Stoppa bastion när den inte används: cirka 12 USD (instansen och dess IP-adress).
- Savings Plans för servrarna och reserverad databas vid ett års åtagande.
- Basic monitoring i stället för detailed på servrarna (cirka 4 USD), men då reagerar
  skalningen långsammare.

## Avgränsningar

- **Webbservrar i publika subnät utan NAT gateway.** Best practice är privata subnät med
  NAT, men en NAT gateway kostar cirka 35 USD i månaden och skulle ta lösningen över 120 USD.
  Servrarna har därför publika adresser men inga öppna portar mot internet: security groups
  släpper bara in trafik från lastbalanseraren och bastion.
- **HTTP på port 80.** Uppdraget innehåller ingen domän, så ingen TLS-terminering i
  lastbalanseraren.
- **RDS egna backuper i 1 dag.** Kursens konto har Free plan, som inte tillåter mer.
  Kravet på 30 dagar uppfylls av databasdumparna i S3. I drift sätts RDS också till 30 dagar.
- **Bastion t3.micro i stället för t3.nano**, av samma skäl.
- **Databasen raderas med stacken i labbet.** I drift används `DeletionPolicy: Snapshot` och
  deletion protection.
- **IAM-användarna skapas utan lösenord.** Lösenord och MFA sätts av administratören när
  personen börjar. Rollbytena testades med mitt eget administratörskonto med MFA.

## Lärdomar och förbättringar

**Fel som upptäcktes och rättades under arbetet:**

- **Budgeten kunde inte skapas i Stockholm.** Den flyttades till en egen stack i us-east-1.
- **t3.nano var inte tillåten** på kontots Free plan. Bastion blev t3.micro.
- **Zontestet stoppade inga servrar första gången.** `aws.exe` i Git Bash avslutar rader med
  ett osynligt Windows-tecken, så zonnamnet matchade aldrig. Rättat i `lib.sh`. Första
  körningen visade ändå att databasens failover bara gav cirka 10 sekunders avbrott.
- **Servrarna installerades inte dagen efter.** Mallen hämtar alltid den senaste
  Amazon Linux-avbilden, som hade bytt till PHP 8.5 utan tillägget ZipArchive. WordPress
  hämtas nu som tar.gz. Lärdomen: "senaste AMI" ger säkerhetsuppdateringar men kan också
  ändra miljön utan att koden ändrats. I drift låser man avbilden till en testad version,
  eller använder containers.

**Förbättringar:**

- Webbservrarna i privata subnät med NAT, när budgeten tillåter.
- HTTPS med certifikat från ACM när Nordvik har en domän.
- Kortare hälsokontrollintervall (10 s) för kortare avbrott när en server dör.
- Containers på Fargate, enligt cloud native-strategin.
- **Två rutor på dashboarden visar inga värden.** "Förfrågningar senaste timmen" visar 0
  och "Backup: timmar sedan senaste lyckade" visar "No data available". Båda använder
  perioden 1 timme, medan alla rutor som fungerar använder 1 eller 5 minuter. En sifferruta
  visar bara den senaste datapunkten, och med perioden 1 timme blir det en nästan tom,
  påbörjad timme, därav 0. Backupkontrollen rapporterar bara en gång i timmen, och rutan
  räknar också per timme, så den hittar för få punkter att visa. Mätvärdena fanns: larmet
  `nordvik-backup` stod på OK och Lambda-testet gav `"ok": 1`. Felet ligger alltså i
  dashboardens inställning, inte i övervakningen. Rättelsen är att ge båda rutorna perioden
  5 minuter och låta sifferrutan räkna över hela det valda tidsintervallet
  (`"setPeriodToTimeRange": true`) med rubriken "Förfrågningar i valt intervall".

## Rivning

`./destroy.sh` tar en sista backup och river stackarna i omvänd ordning, med övervakningen
först. Lösenorden raderas direkt, så att namnen kan användas igen. Backup-bucketen och
budgeten finns kvar.

![destroy.sh](bilder/33-destroy.png)

![Kvar i eu-north-1](bilder/34-after-destroy.png)

![Budgetarna finns kvar](bilder/34b-after-destroy.png)

## Git-historik

```
d7c9888 WordPress som tar.gz: nya AMI:n med PHP 8.5 saknar ZipArchive
58d899d Ta bort Windows-radslut i serverlistan (zontestet)
5261f95 Bastion t3.micro: kontots Free plan tillåter inte t3.nano
e92d108 V49: budgeten i egen stack i us-east-1
c13a648 V49: Nordvik templates och skript
```