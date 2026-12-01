# V49 – Slutuppgift: Nordvik Fastigheter AB

**Kurs:** Amazon Web Services · **Vecka:** 49 · **Uppgift:** 8 av 8 (examination) · **Företag:** Nordvik Fastigheter AB

> Arbetsversion. Den fullständiga dokumentationen med skisser och skärmdumpar läggs till när lösningen är testad.

Hyresgästportalen (WordPress) för Nordvik Fastigheter, provisionerad med CloudFormation i
eu-north-1 (Stockholm). Lösningen är skalbar (2–6 webbservrar, schemalagd uppskalning
inför månadsskiftet), klarar att en server eller en hel zon faller bort (ALB, Auto Scaling
och RDS Multi-AZ i två zoner), har defense in depth i nätverket, least privilege med flera
IAM-roller och MFA, backup i 30 dagar utan att servrarna kan radera, central övervakning
med larm till driftmejlet och en budget på 120 USD i månaden.

## Stackar

| Stack | Template | Innehåll |
|-------|----------|----------|
| `nordvik-budget` | `templates/00-budget.yaml` | Budget 120 USD/mån med larm. Byggs i us-east-1, eftersom CloudFormation inte kan skapa budgetar från eu-north-1. Rivs aldrig |
| `nordvik-backup` | `templates/01-backup.yaml` | Versionshanterad backup-bucket (30 dagar). Rivs aldrig |
| `nordvik-iam` | `templates/02-iam.yaml` | Webbrollen, drift-rollen (MFA, bara eu-north-1), konsult-rollen (bara läsa), grupper och användare |
| `nordvik-network` | `templates/03-network.yaml` | VPC, subnät i två zoner, NACL:er, security groups, VPC Flow Logs |
| `nordvik-data` | `templates/04-data.yaml` | Lösenord i Secrets Manager, RDS MariaDB Multi-AZ, EFS |
| `nordvik-app` | `templates/05-app.yaml` | Bastion, lastbalanserare, Auto Scaling-grupp med schemalagd skalning, agent och loggrupper |
| `nordvik-monitoring` | `templates/06-monitoring.yaml` | SNS, 9 larm, dashboard, sparade sökningar, Lambda för sajtkoll och backupkontroll |

## Förberedelse

```bash
cd V49
cp parameters/prod.local.env.example parameters/prod.local.env   # skriv din e-postadress
```

Nyckelparet `nordvik-key` ska finnas i eu-north-1 och den privata nyckeln i `~/.ssh/nordvik-key.pem`.

## Köra lösningen

```bash
./deploy.sh                       # bygger alla sex stackar, bekräfta sedan mailet från AWS
./install-wordpress.sh            # installerar WordPress och tar första backupen
./verify.sh                       # alla tester
./test-availability.sh zon        # en hel zon faller bort (servrar och databas)
./load-test.sh start              # CPU-last och skalning
./stress-test.sh larmtest         # larmkedjan larm -> SNS -> e-post
./destroy.sh                      # sista backup, river allt utom backup-stacken
```

## Administrativ åtkomst vid driftsättning

Under arbetet får min egen IP SSH till bastion (`deploy.sh` sätter den). Vid driftsättning
tas `#` bort framför `AdminCidr=198.51.100.0/24` i `parameters/prod.env`. Ändringen
förhandsgranskas med `./preview-change.sh network` och genomförs med `./deploy.sh`.
