#!/bin/zsh
# The two settings that keep Cirrus's storage cheap:
#
#   1. Kopia compression: lossless zstd for new data, skipping files that are already compressed.
#      Stored in the repository's global policy, so it covers every Mac in that repository.
#   2. S3 Intelligent-Tiering: a lifecycle rule on the bucket that moves every object into
#      Intelligent-Tiering, plus one that cleans up abandoned uploads. S3 only: Backblaze B2 has one
#      flat price (install.sh gives B2 buckets a rule that deletes hidden files after a day).
#
#   cost-settings.sh check          report both, exit 1 if either is missing
#   cost-settings.sh apply          turn on whatever is missing (keeps other lifecycle rules)
#   cost-settings.sh apply --kopia  compression only; needs no AWS sign-in (run on every engine start)
#
# The bucket part needs an AWS sign-in that can read and change the bucket's lifecycle rules;
# set CIRRUS_AWS_PROFILE (or put it in cirrus.env) to pick the profile.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f cirrus.env ] && { set -a; source ./cirrus.env; set +a; }

KOPIA_CONFIG=${KOPIA_CONFIG:-"$HOME/Library/Application Support/kopia/repository.config"}
KOPIA_BIN=${KOPIA_BIN:-"$HOME/Library/Application Support/Cirrus/engine/kopia"}
NEVER_COMPRESS=(.jpg .jpeg .png .heic .webp .avif .gif .mp4 .mov .m4v .mkv .mp3 .m4a .aac
                .zip .gz .tgz .bz2 .xz .zst .7z .rar .dmg .pkg .ipa .jar .docx .xlsx .pptx)
TIERING_RULE='{"ID":"cirrus-intelligent-tiering","Status":"Enabled","Filter":{"Prefix":""},
  "Transitions":[{"Days":0,"StorageClass":"INTELLIGENT_TIERING"}]}'
ABORT_RULE='{"ID":"cirrus-abort-incomplete-uploads","Status":"Enabled","Filter":{"Prefix":""},
  "AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}'

kopia() { "$KOPIA_BIN" --config-file="$KOPIA_CONFIG" "$@"; }
awsa() { if [ -n "${CIRRUS_AWS_PROFILE:-}" ]; then aws --profile "$CIRRUS_AWS_PROFILE" "$@"; else aws "$@"; fi; }
bucket() { jq -r 'if .storage.type == "s3" then .storage.config.bucket else empty end' "$KOPIA_CONFIG"; }

compression_on() {
  [ "$(kopia policy show --global --json 2>/dev/null | jq -r '.compression.compressorName // ""')" = zstd-fastest ]
}

# Current lifecycle rules as a JSON array ([] when the bucket has none).
lifecycle_rules() {
  local out
  if out=$(awsa s3api get-bucket-lifecycle-configuration --bucket "$1" --output json 2>&1); then
    jq -c '.Rules' <<<"$out"
  elif grep -q NoSuchLifecycleConfiguration <<<"$out"; then
    echo '[]'
  else
    echo "$out" >&2; return 1
  fi
}
# A rule only counts if it covers the whole bucket: no prefix, no tags, no size limits.
WIDE='def wide: ((.Filter // {}) as $f | $f == {} or ($f | keys) == ["Prefix"] and $f.Prefix == "")
  and ((.Prefix // "") == "");'
has_tiering() { jq -e "$WIDE"' any(.[]; .Status == "Enabled" and wide
  and any(.Transitions[]?; .StorageClass == "INTELLIGENT_TIERING" and .Days == 0))' <<<"$1" >/dev/null; }
has_abort() { jq -e "$WIDE"' any(.[]; .Status == "Enabled" and wide and .AbortIncompleteMultipartUpload != null)' <<<"$1" >/dev/null; }
put_rule() {  # replace any rule with the same ID (say, a disabled one), then add this one
  jq -c --argjson r "$2" 'map(select(.ID != $r.ID)) + [$r]' <<<"$1"
}

aws_ready() { command -v aws >/dev/null && awsa sts get-caller-identity >/dev/null 2>&1; }

check() {
  local ok=0 b rules
  if compression_on; then echo "compression:         on (zstd-fastest)"; else echo "compression:         OFF"; ok=1; fi
  b=$(bucket)
  if [ -z "$b" ]; then echo "intelligent-tiering: not needed ($(jq -r .storage.type "$KOPIA_CONFIG") storage)"; return $ok; fi
  if ! aws_ready; then echo "intelligent-tiering: unknown (sign in to AWS to check $b)"; return 1; fi
  rules=$(lifecycle_rules "$b")
  if has_tiering "$rules"; then echo "intelligent-tiering: on ($b)"; else echo "intelligent-tiering: OFF ($b)"; ok=1; fi
  has_abort "$rules" || { echo "abandoned uploads:   not cleaned up ($b)"; ok=1; }
  return $ok
}

apply_kopia() {
  if compression_on; then echo "compression already on"; return; fi
  kopia policy set --global --compression=zstd-fastest --metadata-compression=zstd-fastest \
    "${NEVER_COMPRESS[@]/#/--add-never-compress=}" >/dev/null
  echo "turned on compression"
}

apply_bucket() {
  local b rules; b=$(bucket)
  [ -n "$b" ] || return 0
  aws_ready || { echo "not signed in to AWS: Intelligent-Tiering on $b was not checked"; return 1; }
  rules=$(lifecycle_rules "$b")
  if has_tiering "$rules" && has_abort "$rules"; then echo "intelligent-tiering already on ($b)"; return; fi
  has_tiering "$rules" || rules=$(put_rule "$rules" "$TIERING_RULE")
  has_abort "$rules" || rules=$(put_rule "$rules" "$ABORT_RULE")
  awsa s3api put-bucket-lifecycle-configuration --bucket "$b" \
    --lifecycle-configuration "$(jq -c '{Rules: .}' <<<"$rules")"
  echo "turned on intelligent-tiering ($b)"
}

case "${1:-}" in
  check) check ;;
  apply) apply_kopia; [ "${2:-}" = --kopia ] || apply_bucket ;;
  *) echo "usage: $0 check | apply [--kopia]"; exit 2 ;;
esac
