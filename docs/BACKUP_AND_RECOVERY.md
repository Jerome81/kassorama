# Backup & Disaster Recovery Guide

Kassorama's backup system creates verified, live-safe snapshots of:
- The SQLite database (`storage/<env>.sqlite3`, safely snapshotted even in WAL mode while the POS is running)
- All Active Storage uploaded files (`storage/` article & variant images)
- Non-git config/secret files if present (`config/master.key`, `config/credentials/*.key`, `.env*`)
- A `manifest.json` with SHA-256 checksum, schema version, and git commit

Archives are saved locally as `kassorama-backup-<env>-YYYYMMDD-HHMMSS.tar.gz` and uploaded to **Google Drive** via `rclone`.

---

## 1. One-Time Setup on This Linux Machine

### Step 1: Install `rclone`
```bash
sudo apt update && sudo apt install -y rclone
```

### Step 2: Connect `rclone` to Google Drive
Run the interactive wizard:
```bash
rclone config
```
1. Choose **`n`** (New remote)
2. Name it: **`gdrive`**
3. Storage type: choose **`drive`** (Google Drive)
4. `client_id` / `client_secret`: press Enter to leave blank (or use your own Google Cloud OAuth app)
5. `scope`: choose **`1`** (Full access, or `3` for drive.file)
6. Auto config: choose **`y`** (opens browser to sign into Google; if headless/SSH, choose `n` and follow the `rclone authorize` prompt)
7. Confirm and quit (`q`).

Verify Google Drive access:
```bash
rclone mkdir gdrive:kassorama-backups
rclone lsd gdrive:
```

### Step 3: Create Backup Configuration
```bash
mkdir -p ~/.config/kassorama
cp config/backup.env.example ~/.config/kassorama/backup.env
```
Edit `~/.config/kassorama/backup.env` and check:
- `RAILS_ENV` (`production` or `development` — match whichever environment Kassorama runs in!)
- `BACKUP_REMOTE=gdrive:kassorama-backups`
- `BACKUP_DIR` (defaults to `~/kassorama-backups`)
- `BACKUP_KEEP_LOCAL=14`
- `BACKUP_REMOTE_KEEP_DAYS=90`

### Step 4: Test a Manual Backup
```bash
./bin/backup
```
Verify it appeared in Google Drive:
```bash
rclone ls gdrive:kassorama-backups
```

### Step 5: Schedule Automatic Backups with `cron`
Open your crontab:
```bash
crontab -e
```
Add a schedule (for example, every 2 hours during the day and nightly at 23:30):
```cron
30 23 * * * /home/outpost/code/kassorama/bin/backup >> /home/outpost/code/kassorama/log/backup.log 2>&1
0 10,12,14,16,18,20 * * * /home/outpost/code/kassorama/bin/backup >> /home/outpost/code/kassorama/log/backup.log 2>&1
```

---

## 2. Useful Commands

```bash
# Create a backup manually (uses BACKUP_REMOTE if set)
RAILS_ENV=production bin/rails backup:create

# Create a local-only backup
RAILS_ENV=production BACKUP_REMOTE= bin/rails backup:create

# List local (and remote, if BACKUP_REMOTE is set) backups
RAILS_ENV=production BACKUP_REMOTE=gdrive:kassorama-backups bin/rails backup:list

# Verify an archive's SHA-256 checksum and SQLite integrity
bin/rails "backup:verify[/path/to/kassorama-backup-production-YYYYMMDD-HHMMSS.tar.gz]"
```

---

## 3. Disaster Recovery (New Machine After Hardware Failure)

1. **Install prerequisites** on the replacement Linux machine:
   - Ruby (`3.2.2`), Bundler, Git, `libvips`, `libsqlite3-dev`, `rclone`.
2. **Clone and install Kassorama**:
   ```bash
   git clone <repository_url> kassorama
   cd kassorama
   bundle install
   RAILS_ENV=production bin/rails assets:precompile
   ```
3. **Configure `rclone`** (`rclone config` → `gdrive`) and download the latest backup:
   ```bash
   mkdir -p ~/kassorama-backups
   rclone ls gdrive:kassorama-backups
   rclone copy "gdrive:kassorama-backups/<latest-backup-filename>.tar.gz" ~/kassorama-backups/
   ```
4. **Stop Kassorama** (if running), then **restore**:
   ```bash
   sudo systemctl stop kassorama 2>/dev/null || true
   RAILS_ENV=production bin/rails "backup:restore[$HOME/kassorama-backups/<latest-backup-filename>.tar.gz]"
   ```
   *(If restoring a backup from a different `RAILS_ENV`, pass `FORCE=1`.)*
5. **Run any newer migrations** (in case the cloned code is newer than the backup):
   ```bash
   RAILS_ENV=production bin/rails db:migrate
   ```
6. **Install and start the `systemd` service** (note: `.env.production` is restored automatically if it was present when backed up):
   ```bash
   sudo cp config/systemd/kassorama.service /etc/systemd/system/kassorama.service
   sudo systemctl daemon-reload
   sudo systemctl enable --now kassorama
   ```
   Verify articles, cash registers, and recent orders are present.
7. **Re-enable the cron job** from Section 1 so backups continue on the new machine.

