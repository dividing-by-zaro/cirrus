<p align="center">
  <img src="docs/icon.png" width="128" alt="Cirrus">
</p>

<h1 align="center">Cirrus</h1>

<p align="center">Hourly, encrypted backups of your Mac to your own Amazon S3 bucket, from the menu bar.</p>

<p align="center">
  <img src="docs/screenshot.png" width="371" alt="Cirrus in the menu bar: all backed up 30 minutes ago">
</p>

## What it does

- **Backs up every hour** in the background, uploading only what changed. Backups keep running
  even when the app is closed.
- **Shows where things stand** at a glance: when the last backup finished, what is uploading right
  now, the last 24 hours, and any files that couldn't be read.
- **Restores any past version** by opening it in Finder, so you can drag back a single file or a
  whole folder.
- **Keeps your data yours**: everything is encrypted on your Mac before it leaves, in a bucket only
  that Mac uses.
- **Costs little**: lossless compression and S3 Intelligent-Tiering are on by default, so data you
  don't touch settles at about $4–6 a month per terabyte.

Built on [Kopia](https://kopia.io).

## Estimated cost

**Amazon S3** (`./install.sh`)

| Backup size | First month | First year | Second year | Download everything |
|---|---|---|---|---|
| 1 TB | $22 | $98 | $67 | $84 |
| 5 TB | $111 | $491 | $337 | $419 |
| 10 TB | $222 | $983 | $674 | $838 |

**Backblaze B2** (`./install.sh --b2`)

| Backup size | First month | First year | Second year | Download everything |
|---|---|---|---|---|
| 1 TB | $7 | $83 | $83 | free |
| 5 TB | $35 | $417 | $417 | free |
| 10 TB | $70 | $834 | $834 | free |

## Install

You need macOS 14 or later and an Amazon Web Services or Backblaze account.

```bash
git clone https://github.com/dividing-by-zaro/cirrus.git && cd cirrus
./install.sh          # Amazon S3: brew install jq awscli, and sign in to AWS first
./install.sh --b2     # Backblaze B2: brew install jq, and have a B2 master application key ready
```

It creates a private bucket for this Mac, asks you to choose a password, and pauses once so you can
give the backup engine Full Disk Access. At the end it shows the bucket name and the bucket's own
key: save them and the password in your password manager. The password cannot be recovered.

To restore onto a different Mac, run `./install.sh --connect` there (add `--b2` for B2) with the
saved bucket, key and password.
