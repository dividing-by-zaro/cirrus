#!/bin/zsh
# Estimates what the backup bucket costs per month.
#   S3: from S3's own daily size metrics, by tier; needs an AWS sign-in that can read CloudWatch
#       (CIRRUS_AWS_PROFILE).
#   B2: from the repository's size as Kopia lists it, at B2's flat price; needs no sign-in.
#
#   cost.sh
#
# Prices: S3 us-east-1 list prices (checked 2026-11-30 with the AWS Pricing API); B2 $6.95 per TB
# a month (backblaze.com/cloud-storage/pricing, 2026-11-30). Update PRICES / B2_PER_TB if they change.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f cirrus.env ] && { set -a; source ./cirrus.env; set +a; }
KOPIA_CONFIG=${KOPIA_CONFIG:-"$HOME/Library/Application Support/kopia/repository.config"}
awsa() { if [ -n "${CIRRUS_AWS_PROFILE:-}" ]; then aws --profile "$CIRRUS_AWS_PROFILE" "$@"; else aws "$@"; fi; }

if [ "$(jq -r .storage.type "$KOPIA_CONFIG")" = b2 ]; then
  B2_PER_TB=6.95
  KOPIA_BIN=${KOPIA_BIN:-"$HOME/Library/Application Support/Cirrus/engine/kopia"}
  bytes=$("$KOPIA_BIN" --config-file="$KOPIA_CONFIG" blob list --json | jq '[.[].length] | add // 0')
  python3 -c "
import sys; b, price = float(sys.argv[1]), float(sys.argv[2])
print(f'B2 bucket $(jq -r .storage.config.bucket "$KOPIA_CONFIG"): {b / 1e9:,.1f} GB')
print(f'Storage: about \${max(b - 10e9, 0) / 1e12 * price:.2f}/month (flat; downloads up to 3x that size each month are free)')
" "$bytes" "$B2_PER_TB"
  exit 0
fi

awsa sts get-caller-identity >/dev/null 2>&1 || { echo "Sign in to AWS first${CIRRUS_AWS_PROFILE:+ (aws sso login --profile $CIRRUS_AWS_PROFILE)}."; exit 1; }
B=$(jq -r '.storage.config.bucket' "$KOPIA_CONFIG")
REGION=$(jq -r '.storage.config.region // "us-east-1"' "$KOPIA_CONFIG")
metric() {  # latest daily value of an S3 storage metric, 0 if none
  awsa cloudwatch get-metric-statistics --region "$REGION" --namespace AWS/S3 --metric-name "$1" \
    --dimensions Name=BucketName,Value="$B" Name=StorageType,Value="$2" \
    --start-time "$(date -u -v-3d +%Y-%m-%dT00:00:00Z)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --period 86400 --statistics Average --query 'sort_by(Datapoints,&Timestamp)[-1].Average' --output text \
    | sed 's/None/0/'
}

# Fetched one at a time so an AWS error (permissions, region) stops the script with its message.
std=$(metric BucketSizeBytes StandardStorage)
fa=$(metric BucketSizeBytes IntelligentTieringFAStorage)
ia=$(metric BucketSizeBytes IntelligentTieringIAStorage)
aia=$(metric BucketSizeBytes IntelligentTieringAIAStorage)
objs=$(metric NumberOfObjects AllStorageTypes)
python3 - "$B" "$std" "$fa" "$ia" "$aia" "$objs" <<'EOF'
import sys
# $ per GB-month (AWS bills binary GB) and per object-month; us-east-1, first 50 TB.
PRICES = {"standard": 0.023, "frequent": 0.023, "infrequent": 0.0125, "archive_instant": 0.004,
          "monitoring_per_object": 0.0000025}
GiB = 2**30
b, std, fa, ia, aia, objs = sys.argv[1], *map(float, sys.argv[2:])
rows = [("Standard (small files)", std, PRICES["standard"]),
        ("Frequent tier (read in the last 30 days)", fa, PRICES["frequent"]),
        ("Infrequent tier (30+ days untouched)", ia, PRICES["infrequent"]),
        ("Archive Instant tier (90+ days untouched)", aia, PRICES["archive_instant"])]
total = sum(size / GiB * price for _, size, price in rows) + objs * PRICES["monitoring_per_object"]
print(f"Bucket {b}: {sum(r[1] for r in rows) / 1e9:,.1f} GB in {objs:,.0f} objects")
for name, size, price in rows:
    if size:
        print(f"  {name:44} {size / 1e9:9,.1f} GB  ${size / GiB * price:7.2f}/month")
print(f"  {'Intelligent-Tiering monitoring':44} {'':12} ${objs * PRICES['monitoring_per_object']:7.2f}/month")
print(f"Storage now: about ${total:.2f}/month (plus requests, usually under $1)")
# Where it settles once everything but ~10% has gone 90 days without being read.
size = sum(r[1] for r in rows) / GiB
steady = size * (0.1 * PRICES["frequent"] + 0.9 * PRICES["archive_instant"]) + objs * PRICES["monitoring_per_object"]
print(f"Once settled (after 90 days): about ${steady:.2f}/month")
EOF
