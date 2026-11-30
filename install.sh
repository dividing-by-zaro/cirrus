#!/bin/zsh
# Sets up Cirrus on a Mac.
#
#   ./install.sh             give this Mac its own, independent backup: creates a new private S3
#                            bucket, an access key that only works on that bucket, and a new
#                            Kopia repository in it (needs an AWS sign-in with admin rights)
#   ./install.sh --b2        the same on Backblaze B2 instead of S3 (needs a B2 master
#                            application key: Backblaze > Application Keys)
#   ./install.sh --connect   connect to an existing repository instead (to restore, or to share);
#                            add --b2 for a B2 repository
#
# Then it schedules hourly backups, installs the engine and builds the menu bar app.
# Settings come from cirrus.env (see cirrus.env.example); anything left blank is asked for.
# Safe to run again: steps that are already done are skipped.
set -euo pipefail
cd "$(dirname "$0")"

KOPIA_VERSION=0.23.1
KOPIA_TEAM_ID=7299Z9ZVTK          # Kopia LLC's Developer ID; Full Disk Access is tied to it
KOPIA_CONFIG=${KOPIA_CONFIG:-"$HOME/Library/Application Support/kopia/repository.config"}
ENGINE="$HOME/Library/Application Support/Cirrus/engine/kopia"
MODE=new
STORAGE=${CIRRUS_STORAGE:-s3}
for arg in "$@"; do
  case "$arg" in
    --connect) MODE=connect ;;
    --b2) STORAGE=b2 ;;
    *) echo "usage: $0 [--b2] [--connect]"; exit 2 ;;
  esac
done

step() { print -P "\n%B==> $1%b"; }
die() { echo "$1" >&2; exit 1; }
TMP="" LEFT_BEHIND=""
on_exit() {
  [ -n "$TMP" ] && rm -rf "$TMP"
  [ -n "$LEFT_BEHIND" ] && echo "$LEFT_BEHIND" >&2
  return 0
}
trap on_exit EXIT
ask() {  # ask VAR "prompt" [secret]
  local var=$1 prompt=$2 secret=${3:-}
  [ -n "${(P)var:-}" ] && return
  if [ -n "$secret" ]; then read -rs "?$prompt: " "$var"; echo; else read -r "?$prompt: " "$var"; fi
  [ -n "${(P)var}" ] || die "$var is required"
}

[ -f cirrus.env ] && { set -a; source ./cirrus.env; set +a; }
(( ${@[(I)--b2]} )) || STORAGE=${CIRRUS_STORAGE:-s3}
[ "$STORAGE" = s3 ] || [ "$STORAGE" = b2 ] || die "CIRRUS_STORAGE must be s3 or b2"
# The region defaults to us-east-1 for new buckets; --connect asks for it (see below).

step "Checking tools"
xcode-select -p >/dev/null 2>&1 || die "Install the Xcode command line tools first: xcode-select --install"
command -v jq >/dev/null || die "jq is needed: brew install jq"

step "Getting Kopia $KOPIA_VERSION"
if [ -n "${KOPIA_BIN:-}" ]; then
  echo "using $KOPIA_BIN"
elif [ -x "$ENGINE" ] && "$ENGINE" --version 2>/dev/null | grep -q "^$KOPIA_VERSION "; then
  KOPIA_BIN=$ENGINE
  echo "already installed"
else
  TMP=$(mktemp -d)
  curl -fsSL -o "$TMP/kopia.tar.gz" \
    "https://github.com/kopia/kopia/releases/download/v$KOPIA_VERSION/kopia-$KOPIA_VERSION-macOS-universal.tar.gz"
  tar -xzf "$TMP/kopia.tar.gz" -C "$TMP"
  KOPIA_BIN=$(find "$TMP" -type f -name kopia -perm +111 | head -1)
  [ -n "$KOPIA_BIN" ] || die "kopia binary not found in the release archive"
fi
codesign --verify --strict "$KOPIA_BIN"
codesign -dv "$KOPIA_BIN" 2>&1 | grep -q "TeamIdentifier=$KOPIA_TEAM_ID" \
  || die "kopia is not signed by Kopia LLC ($KOPIA_TEAM_ID); stopping"
export KOPIA_BIN
kopia() { "$KOPIA_BIN" --config-file="$KOPIA_CONFIG" "$@"; }

# --- New, independent backup: bucket + bucket-only access key ---------------------------------

awsa() { if [ -n "${CIRRUS_AWS_PROFILE:-}" ]; then aws --profile "$CIRRUS_AWS_PROFILE" "$@"; else aws "$@"; fi; }

new_bucket_and_key() {
  command -v aws >/dev/null || die "The AWS CLI is needed to create the bucket: brew install awscli"
  awsa sts get-caller-identity >/dev/null 2>&1 || die "Not signed in to AWS${CIRRUS_AWS_PROFILE:+ (profile $CIRRUS_AWS_PROFILE)}. Sign in (for example: aws sso login${CIRRUS_AWS_PROFILE:+ --profile $CIRRUS_AWS_PROFILE}) and run this again."

  if [ -z "${CIRRUS_S3_BUCKET:-}" ]; then
    local slug=${${(L)$(scutil --get LocalHostName)}//[^a-z0-9-]/-}
    CIRRUS_S3_BUCKET="cirrus-${slug[1,40]}-$(openssl rand -hex 3)"
  fi
  local b=$CIRRUS_S3_BUCKET

  if awsa s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
    # Never reuse another backup's bucket: that would no longer be independent.
    local n; n=$(awsa s3api list-objects-v2 --bucket "$b" --max-keys 1 --query KeyCount --output text)
    [ "$n" = "0" ] || die "Bucket $b already has data in it. Pick a new bucket name, or use --connect to join that backup."
    echo "using the empty bucket $b"
  else
    echo "creating bucket $b in $CIRRUS_S3_REGION"
    if [ "$CIRRUS_S3_REGION" = us-east-1 ]; then
      awsa s3api create-bucket --bucket "$b" --region us-east-1 >/dev/null
    else
      awsa s3api create-bucket --bucket "$b" --region "$CIRRUS_S3_REGION" \
        --create-bucket-configuration LocationConstraint="$CIRRUS_S3_REGION" >/dev/null
    fi
  fi
  awsa s3api put-public-access-block --bucket "$b" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  # IAM user names max out at 64 characters, bucket names at 63: long names are shortened and
  # get a hash of the full name, so two buckets never share a user.
  local user="cirrus-$b"
  if (( ${#user} > 64 )); then
    user="cirrus-${b[1,48]}-$(print -rn -- "$b" | shasum -a 256 | cut -c1-8)"
  fi
  echo "creating access key for $user (works only on $b)"
  if awsa iam get-user --user-name "$user" >/dev/null 2>&1; then
    # Only reuse a user that is already tied to this exact bucket (an earlier, interrupted run);
    # anything else belongs to another backup and must not be changed.
    local owned
    owned=$(awsa iam get-user-policy --user-name "$user" --policy-name cirrus-bucket \
      --query 'PolicyDocument.Statement[0].Resource' --output text 2>/dev/null || true)
    [ "$owned" = "arn:aws:s3:::$b" ] || die "The AWS user $user already exists and isn't tied to bucket $b. Pick a different bucket name."
  else
    awsa iam create-user --user-name "$user" >/dev/null
  fi
  awsa iam put-user-policy --user-name "$user" --policy-name cirrus-bucket --policy-document "$(jq -n --arg b "$b" '{
    Version: "2012-10-17",
    Statement: [
      {Effect: "Allow", Action: ["s3:ListBucket", "s3:GetBucketLocation"], Resource: "arn:aws:s3:::\($b)"},
      {Effect: "Allow", Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource: "arn:aws:s3:::\($b)/*"}
    ]}')"
  # Keys this user already has were made by an earlier run that stopped before the repository was
  # created (the bucket is empty), so nothing uses them and their secrets were never shown.
  local old
  for old in $(awsa iam list-access-keys --user-name "$user" --query 'AccessKeyMetadata[].AccessKeyId' --output text); do
    awsa iam delete-access-key --user-name "$user" --access-key-id "$old"
  done
  local key; key=$(awsa iam create-access-key --user-name "$user" --output json)
  CIRRUS_S3_ACCESS_KEY_ID=$(jq -r .AccessKey.AccessKeyId <<<"$key")
  CIRRUS_S3_SECRET_ACCESS_KEY=$(jq -r .AccessKey.SecretAccessKey <<<"$key")
  unset key
}

# --- The same on Backblaze B2, through its web API (curl only) --------------------------------

B2_RULE='{"fileNamePrefix":"","daysFromHidingToDeleting":1}'

b2_login() {  # signs in with the account's master application key
  ask CIRRUS_B2_ACCOUNT_KEY_ID "Backblaze master application key ID"
  ask CIRRUS_B2_ACCOUNT_KEY "Backblaze master application key" secret
  local auth
  # Credentials go to curl on stdin, not the command line, so they don't show up in `ps`.
  auth=$(printf 'user = "%s:%s"\n' "$CIRRUS_B2_ACCOUNT_KEY_ID" "$CIRRUS_B2_ACCOUNT_KEY" \
    | curl -fsS -K - "${B2_AUTH_URL:-https://api.backblazeb2.com/b2api/v3/b2_authorize_account}") \
    || die "Backblaze did not accept that key. Use the master application key (Backblaze > Application Keys)."
  B2_ACCOUNT=$(jq -r .accountId <<<"$auth")
  B2_TOKEN=$(jq -r .authorizationToken <<<"$auth")
  B2_API=$(jq -r .apiInfo.storageApi.apiUrl <<<"$auth")
  unset auth CIRRUS_B2_ACCOUNT_KEY
}

b2api() {  # b2api <call> <json body>
  local out
  out=$(printf 'header = "Authorization: %s"\n' "$B2_TOKEN" \
    | curl -sS -K - -w '\n%{http_code}' -d "$2" "$B2_API/b2api/v3/$1")
  [ "${out##*$'\n'}" = 200 ] || die "Backblaze $1 failed: $(jq -r '.message // .' <<<"${out%$'\n'*}" 2>/dev/null)"
  print -r -- "${out%$'\n'*}"
}

new_b2_bucket_and_key() {
  b2_login
  if [ -z "${CIRRUS_S3_BUCKET:-}" ]; then
    local slug=${${(L)$(scutil --get LocalHostName)}//[^a-z0-9-]/-}
    CIRRUS_S3_BUCKET="cirrus-${slug[1,30]}-$(openssl rand -hex 4)"
  fi
  local b=$CIRRUS_S3_BUCKET id
  id=$(b2api b2_list_buckets "$(jq -nc --arg a "$B2_ACCOUNT" --arg b "$b" '{accountId: $a, bucketName: $b}')" \
    | jq -r '.buckets[0].bucketId // empty')
  if [ -n "$id" ]; then
    # Never reuse another backup's bucket: that would no longer be independent.
    b2api b2_list_file_versions "$(jq -nc --arg i "$id" '{bucketId: $i, maxFileCount: 1}')" \
      | jq -e '.files | length == 0' >/dev/null \
      || die "Bucket $b already has data in it. Pick a new bucket name, or use --connect to join that backup."
    echo "using the empty bucket $b"
    b2api b2_update_bucket "$(jq -nc --arg a "$B2_ACCOUNT" --arg i "$id" --argjson r "$B2_RULE" \
      '{accountId: $a, bucketId: $i, bucketType: "allPrivate", lifecycleRules: [$r]}')" >/dev/null
  else
    echo "creating private bucket $b"
    id=$(b2api b2_create_bucket "$(jq -nc --arg a "$B2_ACCOUNT" --arg b "$b" --argjson r "$B2_RULE" \
      '{accountId: $a, bucketName: $b, bucketType: "allPrivate", lifecycleRules: [$r]}')" | jq -r .bucketId)
  fi
  echo "creating an application key that works only on $b"
  local key
  key=$(b2api b2_create_key "$(jq -nc --arg a "$B2_ACCOUNT" --arg i "$id" --arg n "cirrus-${b[1,40]}" \
    '{accountId: $a, bucketId: $i, keyName: $n,
      capabilities: ["listBuckets", "listFiles", "readFiles", "writeFiles", "deleteFiles"]}')")
  CIRRUS_B2_KEY_ID=$(jq -r .applicationKeyId <<<"$key")
  CIRRUS_B2_KEY=$(jq -r .applicationKey <<<"$key")
  unset key B2_TOKEN
}

new_password() {
  [ -n "${CIRRUS_REPO_PASSWORD:-}" ] && return
  echo "Choose a password for this backup. It encrypts everything and cannot be recovered:"
  echo "save it in your password manager."
  local again
  read -rs "?New repository password: " CIRRUS_REPO_PASSWORD; echo
  read -rs "?Same password again: " again; echo
  [ -n "$CIRRUS_REPO_PASSWORD" ] && [ "$CIRRUS_REPO_PASSWORD" = "$again" ] || die "passwords were empty or did not match"
}

with_repo_secrets() {  # run kopia with the secrets in the environment, not on the command line
  AWS_ACCESS_KEY_ID=${CIRRUS_S3_ACCESS_KEY_ID:-} AWS_SECRET_ACCESS_KEY=${CIRRUS_S3_SECRET_ACCESS_KEY:-} \
    B2_KEY_ID=${CIRRUS_B2_KEY_ID:-} B2_KEY=${CIRRUS_B2_KEY:-} \
    KOPIA_PASSWORD=$CIRRUS_REPO_PASSWORD kopia "$@"
}

storage_args() {  # sets STORAGE_ARGS: kopia's storage arguments for this backup
  if [ "$STORAGE" = b2 ]; then
    STORAGE_ARGS=(b2 --bucket="$CIRRUS_S3_BUCKET")
  else
    STORAGE_ARGS=(s3 --bucket="$CIRRUS_S3_BUCKET" --region="$CIRRUS_S3_REGION")
  fi
  [ -n "${CIRRUS_S3_PREFIX:-}" ] && STORAGE_ARGS+=(--prefix="$CIRRUS_S3_PREFIX")
  STORAGE_ARGS+=(--description="$(scutil --get ComputerName) backup")
}

# --- Repository ---------------------------------------------------------------------------------

if [ -f "$KOPIA_CONFIG" ]; then
  # Never fall through to creating a new backup just because the existing one can't be reached
  # right now (offline, S3 down, keychain locked): that would quietly move this Mac to a new,
  # empty repository.
  step "Backup repository"
  status_out=$(kopia repository status 2>&1) || die "This Mac already has a backup set up ($KOPIA_CONFIG), but Kopia couldn't open it:
$status_out
Fix that (network, keychain, key) and run this again. To really start over, move that file away first."
  echo "this Mac is already connected to a repository; leaving it as is"
elif [ $MODE = new ]; then
  step "Creating this Mac's own backup ($STORAGE)"
  [ "$STORAGE" = s3 ] && CIRRUS_S3_REGION=${CIRRUS_S3_REGION:-us-east-1}
  new_password     # before anything is created, so a typo doesn't leave a bucket and key behind
  if [ "$STORAGE" = b2 ]; then new_b2_bucket_and_key; else new_bucket_and_key; fi
  LEFT_BEHIND="Setup stopped after creating the bucket $CIRRUS_S3_BUCKET and an access key for it. Run ./install.sh again with CIRRUS_S3_BUCKET=$CIRRUS_S3_BUCKET to reuse the bucket, or delete it in the console."
  mkdir -p "${KOPIA_CONFIG:h}"
  # A brand-new access key can take a few seconds to start working.
  storage_args
  for i in {1..12}; do
    with_repo_secrets repository create "${STORAGE_ARGS[@]}" && break
    [ $i = 12 ] && die "could not create the repository in $CIRRUS_S3_BUCKET"
    echo "waiting for the new access key to become active..."; sleep 5
  done
  LEFT_BEHIND=""
  echo "\nSave these with the password in your password manager (needed to restore on another Mac):"
  if [ "$STORAGE" = b2 ]; then
    echo "  Backblaze B2 bucket: $CIRRUS_S3_BUCKET   application key ID: $CIRRUS_B2_KEY_ID"
    echo "  application key: $CIRRUS_B2_KEY"
  else
    echo "  S3 bucket: $CIRRUS_S3_BUCKET   region: $CIRRUS_S3_REGION   access key ID: $CIRRUS_S3_ACCESS_KEY_ID"
    echo "  secret access key: $CIRRUS_S3_SECRET_ACCESS_KEY"
  fi
  echo "  (with your AWS or Backblaze account you can always make a new key instead)"
else
  step "Connecting to an existing repository ($STORAGE)"
  if [ "$STORAGE" = b2 ]; then
    ask CIRRUS_S3_BUCKET "B2 bucket"
    ask CIRRUS_B2_KEY_ID "B2 application key ID"
    ask CIRRUS_B2_KEY "B2 application key" secret
  else
    ask CIRRUS_S3_BUCKET "S3 bucket"
    if [ -z "${CIRRUS_S3_REGION:-}" ]; then
      read -r "?S3 region [us-east-1]: " CIRRUS_S3_REGION
      CIRRUS_S3_REGION=${CIRRUS_S3_REGION:-us-east-1}
    fi
    ask CIRRUS_S3_ACCESS_KEY_ID "S3 access key ID"
    ask CIRRUS_S3_SECRET_ACCESS_KEY "S3 secret access key" secret
  fi
  ask CIRRUS_REPO_PASSWORD "Repository password" secret
  mkdir -p "${KOPIA_CONFIG:h}"
  storage_args
  with_repo_secrets repository connect "${STORAGE_ARGS[@]}"
fi
unset CIRRUS_S3_SECRET_ACCESS_KEY CIRRUS_B2_KEY CIRRUS_REPO_PASSWORD

step "Cost settings"
# Lossless compression, plus S3 Intelligent-Tiering on S3 (see scripts/cost-settings.sh). The S3
# bucket half needs the AWS sign-in; with --connect and no sign-in it is skipped with a note, and
# `scripts/cost-settings.sh apply` can finish it later. B2 has one flat price, so only compression.
KOPIA_BIN=$KOPIA_BIN KOPIA_CONFIG=$KOPIA_CONFIG ./scripts/cost-settings.sh apply \
  || [ $MODE = connect ] || die "could not apply the cost settings"

step "Scheduling hourly backups"
BACKUP_PATH=${CIRRUS_BACKUP_PATH:-$HOME}
if kopia policy show "$BACKUP_PATH" 2>/dev/null | grep -q "(defined for this target)"; then
  echo "$BACKUP_PATH already has a policy; leaving it as is"
else
  kopia policy set "$BACKUP_PATH" --snapshot-interval=1h \
    --ignore-file-errors=true --ignore-dir-errors=true \
    --add-ignore=/.Trash --add-ignore=/.cache --add-ignore=/.npm --add-ignore=/.cargo/registry \
    --add-ignore=/.rustup --add-ignore=/Library/Caches --add-ignore=/Library/Logs \
    --add-ignore=/Library/CloudStorage --add-ignore="/Library/Mobile Documents" \
    --add-ignore=/Library/Developer --add-ignore=/Library/Containers/com.docker.docker \
    --add-ignore=node_modules --add-ignore=.venv --add-ignore=__pycache__
  echo "backing up $BACKUP_PATH every hour"
fi

[ -n "${CIRRUS_REPO_ONLY:-}" ] && exit 0   # for testing the steps above on their own

step "Installing the engine"
./scripts/install-engine.sh prepare
if ! launchctl print "gui/$(id -u)/app.cirrus.engine" >/dev/null 2>&1; then
  open -R "$ENGINE"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
  echo "Give the engine Full Disk Access: in the System Settings window that just opened, click +,"
  echo "then drag in the 'kopia' file from the Finder window (or press Cmd-Shift-G and paste:"
  echo "  $ENGINE )"
  read -r "?Press Return once it is switched on. "
fi
./scripts/install-engine.sh start

step "Building and installing Cirrus.app"
./scripts/build-app.sh --install
open /Applications/Cirrus.app

step "Done"
echo "Cirrus is in the menu bar. The first backup starts within the hour (or click Back up now)."
echo "If you use a cleaner such as Mole or CleanMyMac, exclude ~/Library/Caches/kopia (it only slows the next backup if deleted)."
