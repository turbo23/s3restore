# restore-smartstore.sh

Räumt S3 Delete Markers im SmartStore Bucket auf und triggert optional den Splunk Cluster Rediscover. Für die Wiederherstellung von Daten nach Fehlkonfiguration (frozen durch zu kurze Retention).

Clearing eines Delete Markers ist nicht destruktiv. Nur die Markierung die das Object versteckt wird entfernt, die darunterliegenden Object Lock geschützten Datenversionen werden nicht angerührt (S3 würde das ohnehin ablehnen).

## Voraussetzungen

- Bash 4+, GNU date, AWS CLI
- IAM Rechte: `s3:ListBucketVersions`, `s3:DeleteObjectVersion`
- Für `--rediscover`: Zugriff auf Splunk CM REST API, admin User
- AWS Credentials aus Env, `~/.aws/credentials` oder EC2 Instance Role
- Vorab Retention zurücksetzen (`frozenTimePeriodInSecs` hoch, `maxGlobalDataSizeMB` hoch), sonst wird sofort wieder gefreezt

## Flags

| Flag | Zweck |
|------|-------|
| `--bucket NAME` | S3 Bucket Name (Pflicht) |
| `--index NAME` | Ein Index (mutex mit `--all-indexes`) |
| `--all-indexes` | Alle Indexe im Bucket |
| `--days N` | Letzte N Tage |
| `--all-time` | Kein Zeitfilter |
| `--from DATE [--to DATE]` | Explizites Fenster |
| `--region R` | AWS Region Override |
| `--profile P` | AWS Profile |
| `--yes` | Confirmation Prompt überspringen |
| `--dry-run` | Zeigt was passieren würde, ändert nichts |
| `--rediscover` | Triggert `init_recreate_index` am CM (nur Cluster) |
| `--splunk-url URL` | CM URL (Default: https://localhost:8089) |
| `--log FILE` | Strukturiertes Log File (key=value, Splunk-ingestable) |

## Beispiele

**Dry-Run, immer zuerst**

```bash
./restore-smartstore.sh \
    --bucket customercloud-prod-ch-splunk-test \
    --index firewall_aws_ch_test \
    --days 30 \
    --dry-run
```

**Standalone Indexer, letzte 30 Tage**

```bash
./restore-smartstore.sh \
    --bucket my-bucket \
    --index my_index \
    --days 30 \
    --yes
```

Danach manuell: `splunk restart` auf dem Indexer.

**Cluster, mit Rediscover (Script auf CM)**

```bash
./restore-smartstore.sh \
    --bucket customercloud-prod-ch-splunk-test \
    --all-indexes \
    --all-time \
    --rediscover \
    --log /var/log/lc/restore-smartstore.log \
    --yes
```

Fragt User und Password interaktiv ab.

**Cluster, Script läuft remote, CM anderswo**

```bash
./restore-smartstore.sh \
    --bucket my-bucket \
    --index my_index \
    --days 74 \
    --rediscover \
    --splunk-url https://cm.customer.local:8089 \
    --yes
```

**Explizites Zeitfenster**

```bash
./restore-smartstore.sh \
    --bucket my-bucket \
    --index my_index \
    --from 2026-09-16 --to 2026-10-07 \
    --rediscover \
    --yes
```

## Credentials

**AWS**: wird nicht abgefragt. Erwartet aus Env (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`), `~/.aws/credentials` oder EC2 Instance Role. Vor dem Lauf prüfen mit:

```bash
aws sts get-caller-identity
```

**Splunk** (nur bei `--rediscover`): wird interaktiv abgefragt analog `splunk login`. Nicht via CLI oder Env (bewusst, damit das Password nirgends landet).

## Ablauf

1. Markers listen und filtern
2. Zusammenfassung anzeigen
3. Confirmation Prompt (ausser `--yes`)
4. Credential Prompt (bei `--rediscover`)
5. Markers clearen (Progress alle 50)
6. `init_recreate_index` am CM (bei `--rediscover`)
7. Summary

## Logging

Stdout bleibt menschenlesbar fürs Terminal:

```
[2026-10-13 19:11:50] clearing markers...
[2026-10-13 19:11:55] progress: 50/1109 (ok=50 fail=0, 5s)
[2026-10-13 19:12:50] clear done: cleared=1109 failed=0 (65s)
```

Mit `--log FILE` wird parallel ein strukturiertes Log geschrieben, key=value Format, Splunk-ingestable ohne weitere Konfiguration. Beispielzeilen:

```
time=2026-10-13T19:11:50+02:00 run_id=a3f91b2c script=restore-smartstore version=1.5 event=clear_start markers_to_clear=1109
time=2026-10-13T19:11:55+02:00 run_id=a3f91b2c script=restore-smartstore version=1.5 event=progress processed=50 total=1109 ok=50 fail=0 elapsed_s=5
time=2026-10-13T19:12:50+02:00 run_id=a3f91b2c script=restore-smartstore version=1.5 event=clear_done cleared=1109 failed=0 elapsed_s=65
time=2026-10-13T19:12:52+02:00 run_id=a3f91b2c script=restore-smartstore version=1.5 event=summary markers_cleared=1109 markers_failed=0 rediscover=triggered
```

Jeder Script Lauf hat eine eindeutige `run_id` (4 Byte random hex). Damit lassen sich in Splunk alle Zeilen eines Laufs korrelieren:

```spl
index=ops source="/var/log/lc/restore-smartstore.log" run_id=a3f91b2c
```

### Splunk Ingest Setup

Auf dem Host wo das Script läuft, in `inputs.conf`:

```ini
[monitor:///var/log/lc/restore-smartstore.log]
sourcetype = lc:smartstore:restore
index = ops
```

Optional für sauberen Timestamp Parse in `props.conf`:

```ini
[lc:smartstore:restore]
TIME_PREFIX = time=
TIME_FORMAT = %Y-%m-%dT%H:%M:%S%:z
KV_MODE = auto
SHOULD_LINEMERGE = false
```

### Nützliche Searches

Alle Fails des letzten Monats:

```spl
index=ops sourcetype=lc:smartstore:restore event=clear_fail
```

Summary pro Lauf:

```spl
index=ops sourcetype=lc:smartstore:restore event=summary
| table _time run_id markers_cleared markers_failed rediscover
```

Durchsatz über Zeit:

```spl
index=ops sourcetype=lc:smartstore:restore event=progress
| timechart span=1m avg(ok) by run_id
```

## Nach dem Lauf

**Standalone**: Splunk auf dem Indexer manuell restarten. Dann:

```bash
splunk search '| dbinspect index=NAME | stats count by state' -auth admin
```

**Cluster mit `--rediscover`**: Rebuild läuft im Hintergrund. 5 bis 15 Minuten warten je nach Bucket Anzahl. Dann:

```bash
splunk show cluster-status
splunk search '| dbinspect index=NAME | stats count by state, splunk_server' -auth admin
```

**Cluster ohne `--rediscover`**: später manuell triggern:

```bash
sudo -u splunk /opt/splunk/bin/splunk _internal call \
    /services/cluster/master/control/control/init_recreate_index -method POST
```

## Exit Codes

- `0` erfolgreich
- `1` Usage oder Preflight Fehler
- `2` Marker Clear oder Rediscover teilweise fehlgeschlagen

## Was das Script NICHT macht

- Setzt keine Retention zurück (muss vorher manuell geschehen)
- Prüft nicht ob Object Lock aktiv ist (muss vorher verifiziert sein)
- Macht keinen Splunk Restart auf Standalone (manuell)
- Keine Rollback Möglichkeit (Delete Markers sind weg nach Lauf)

## Hinweise

- `--rediscover` erzeugt deutliche Last am Cluster. Rebuild und Replikation parallel über alle Peers. Erwartet werden kurze Instabilität und langsame Searches während der Rebuild läuft.
- Dry-Run macht keine S3 Calls die etwas ändern und keinen Splunk Call. Reine Preview.
- Progress wird alle 50 Clear Operationen ausgegeben. Mit `--log FILE` zusätzlich strukturiert in Datei plus Details zu Fehlschlägen pro Marker.
- Script ist topologie-agnostisch für den AWS Teil. Standalone, Single-Site Cluster und Multi-Site Cluster erzeugen dieselbe S3 Layout.
- Backend: aktuell nur AWS S3 getestet. NetApp StorageGRID theoretisch möglich falls Script um `--endpoint-url` erweitert wird. Azure Blob und GCS brauchen eigenes Script wegen anderer API.
