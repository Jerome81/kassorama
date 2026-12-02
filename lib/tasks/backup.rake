namespace :backup do
  desc "Create a consistent SQLite + Active Storage backup (and upload to Google Drive if BACKUP_REMOTE is set)"
  task :create, [:remote] => :environment do |_task, args|
    remote = args[:remote].presence || ENV["BACKUP_REMOTE"].presence
    manager = BackupManager.new(remote: remote)
    result = manager.create

    size_kb = (result.size_bytes / 1024.0).round(1)
    puts "Backup created successfully:"
    puts "  Archive:        #{result.archive_path} (#{size_kb} KB)"
    puts "  Environment:    #{result.manifest["rails_env"]}"
    puts "  Schema version: #{result.manifest["schema_version"]}"
    puts "  Storage files:  #{result.storage_file_count}"
    puts "  Config files:   #{result.config_files.any? ? result.config_files.join(", ") : "none"}"
    puts "  Database SHA:   #{result.manifest["database_sha256"]}"

    if result.uploaded_to
      puts "  Uploaded to:    #{result.uploaded_to}"
      puts "  Remote pruned:  yes (older than #{ENV["BACKUP_REMOTE_KEEP_DAYS"]} days)" if result.pruned_remote
    else
      puts "  Uploaded to:    skipped (set BACKUP_REMOTE, e.g. gdrive:kassorama-backups)"
    end

    if result.pruned_local.any?
      puts "  Pruned local:   #{result.pruned_local.size} old archive(s)"
    end
  end

  desc "Verify a backup archive's checksum and SQLite integrity without modifying anything"
  task :verify, [:archive_path] => :environment do |_task, args|
    archive_path = args[:archive_path].presence || ENV["BACKUP_ARCHIVE"].presence
    if archive_path.blank?
      warn "Usage: bin/rails \"backup:verify[/path/to/kassorama-backup.tar.gz]\""
      exit 1
    end

    manifest = BackupManager.new.verify(archive_path)
    puts "Backup archive verified OK:"
    puts "  Created at:     #{manifest["created_at"]}"
    puts "  Environment:    #{manifest["rails_env"]}"
    puts "  Git commit:     #{manifest["git_commit"]}"
    puts "  Schema version: #{manifest["schema_version"]}"
    puts "  Storage files:  #{manifest["storage_file_count"]}"
    puts "  Config files:   #{Array(manifest["config_files"]).any? ? manifest["config_files"].join(", ") : "none"}"
  end

  desc "Restore Kassorama database, Active Storage files, and config from a backup archive"
  task :restore, [:archive_path] => :environment do |_task, args|
    archive_path = args[:archive_path].presence || ENV["BACKUP_ARCHIVE"].presence
    if archive_path.blank?
      warn "Usage: bin/rails \"backup:restore[/path/to/kassorama-backup.tar.gz]\""
      exit 1
    end

    force = %w[1 true yes].include?(ENV["FORCE"].to_s.downcase)
    result = BackupManager.new.restore(archive_path, force: force)

    puts "Restore completed successfully:"
    puts "  Database:        #{result.database_path}"
    puts "  Pre-restore bak: #{result.pre_restore_backup_path || "none (fresh install)"}"
    puts "  Storage files:   #{result.storage_files_restored} restored"
    puts "  Config files:    #{result.config_files_restored.any? ? result.config_files_restored.join(", ") : "none"}"
    puts ""
    puts "Next steps:"
    puts "  1. Run: RAILS_ENV=#{Rails.env} bin/rails db:migrate"
    puts "  2. Start or restart Kassorama."
  end

  desc "List available local backups (and Google Drive backups if BACKUP_REMOTE is set)"
  task list: :environment do
    manager = BackupManager.new
    local_backups = manager.list_local

    puts "Local backups:"
    if local_backups.empty?
      puts "  (none)"
    else
      local_backups.each do |b|
        size_kb = (b[:size_bytes] / 1024.0).round(1)
        puts "  #{b[:mtime].strftime("%Y-%m-%d %H:%M:%S")}  #{size_kb.to_s.rjust(8)} KB  #{b[:path]}"
      end
    end

    if ENV["BACKUP_REMOTE"].present?
      puts "\nRemote backups (#{ENV["BACKUP_REMOTE"]}):"
      remote_backups = manager.list_remote
      if remote_backups.empty?
        puts "  (none)"
      else
        remote_backups.each { |line| puts "  #{line}" }
      end
    end
  end
end

