require "digest"
require "fileutils"
require "json"
require "open3"
require "sqlite3"
require "tmpdir"

class BackupManager
  BACKUP_PREFIX = "kassorama-backup"
  DEFAULT_KEEP_LOCAL = 14
  CONFIG_GLOBS = [
    "config/master.key",
    "config/credentials/*.key",
    ".env",
    ".env.local",
    ".env.production",
    ".env.development"
  ].freeze
  SQLITE_FILE_PATTERN = /\.sqlite3(?:-(?:wal|shm|journal)|\.pre-restore-[^\/]+\.bak|\.restoring)?\z/i

  BackupResult = Struct.new(
    :archive_path,
    :size_bytes,
    :storage_file_count,
    :config_files,
    :manifest,
    :uploaded_to,
    :pruned_local,
    :pruned_remote,
    keyword_init: true
  )

  RestoreResult = Struct.new(
    :manifest,
    :database_path,
    :pre_restore_backup_path,
    :storage_files_restored,
    :config_files_restored,
    keyword_init: true
  )

  def initialize(
    backup_dir: default_backup_dir,
    keep_local: ENV.fetch("BACKUP_KEEP_LOCAL", DEFAULT_KEEP_LOCAL).to_i,
    remote: ENV["BACKUP_REMOTE"].presence,
    remote_keep_days: ENV["BACKUP_REMOTE_KEEP_DAYS"].presence&.to_i,
    database_path: nil,
    storage_root: nil,
    rails_env: Rails.env
  )
    @backup_dir = File.expand_path(backup_dir.to_s)
    @keep_local = keep_local
    @remote = remote
    @remote_keep_days = remote_keep_days
    @database_path = database_path ? File.expand_path(database_path.to_s) : resolve_database_path
    @storage_root = storage_root ? File.expand_path(storage_root.to_s) : resolve_storage_root
    @rails_env = rails_env.to_s
  end

  def create
    raise "Database file not found: #{@database_path}" unless File.exist?(@database_path)

    FileUtils.mkdir_p(@backup_dir)
    timestamp = Time.now.strftime("%Y%m%d-%H%M%S")
    archive_name = "#{BACKUP_PREFIX}-#{@rails_env}-#{timestamp}.tar.gz"
    archive_path = File.join(@backup_dir, archive_name)
    tmp_archive_path = "#{archive_path}.tmp"

    manifest = nil
    storage_file_count = 0
    config_files = []

    Dir.mktmpdir("kassorama-backup-") do |staging_dir|
      db_snapshot_path = File.join(staging_dir, "database.sqlite3")
      snapshot_sqlite(@database_path, db_snapshot_path)
      verify_sqlite_integrity!(db_snapshot_path)

      storage_dest = File.join(staging_dir, "storage_files")
      storage_file_count = copy_storage_files(@storage_root, storage_dest)

      config_dest = File.join(staging_dir, "config_files")
      config_files = copy_config_files(config_dest)

      manifest = {
        "version" => 1,
        "created_at" => Time.now.utc.iso8601,
        "rails_env" => @rails_env,
        "git_commit" => current_git_commit,
        "schema_version" => current_schema_version(db_snapshot_path),
        "database_filename" => File.basename(@database_path),
        "database_sha256" => Digest::SHA256.file(db_snapshot_path).hexdigest,
        "storage_file_count" => storage_file_count,
        "config_files" => config_files
      }

      File.write(File.join(staging_dir, "manifest.json"), JSON.pretty_generate(manifest) + "\n")

      run_cmd!("tar", "-czf", tmp_archive_path, "-C", staging_dir, ".")
      File.rename(tmp_archive_path, archive_path)
    ensure
      FileUtils.rm_f(tmp_archive_path)
    end

    uploaded_to = nil
    pruned_remote = false
    if @remote.present?
      upload_to_remote(archive_path, @remote)
      uploaded_to = "#{@remote.chomp("/")}/#{archive_name}"
      if @remote_keep_days && @remote_keep_days > 0
        prune_remote_backups(@remote, @remote_keep_days)
        pruned_remote = true
      end
    end

    pruned_local = prune_local_backups

    BackupResult.new(
      archive_path: archive_path,
      size_bytes: File.size(archive_path),
      storage_file_count: storage_file_count,
      config_files: config_files,
      manifest: manifest,
      uploaded_to: uploaded_to,
      pruned_local: pruned_local,
      pruned_remote: pruned_remote
    )
  end

  def verify(archive_path)
    expanded = File.expand_path(archive_path.to_s)
    raise "Backup archive not found: #{expanded}" unless File.exist?(expanded)

    Dir.mktmpdir("kassorama-verify-") do |extract_dir|
      run_cmd!("tar", "-xzf", expanded, "-C", extract_dir)

      manifest_path = File.join(extract_dir, "manifest.json")
      raise "Invalid backup archive: missing manifest.json" unless File.exist?(manifest_path)

      manifest = JSON.parse(File.read(manifest_path))
      db_path = File.join(extract_dir, "database.sqlite3")
      raise "Invalid backup archive: missing database.sqlite3" unless File.exist?(db_path)

      actual_sha = Digest::SHA256.file(db_path).hexdigest
      expected_sha = manifest["database_sha256"]
      if expected_sha.present? && actual_sha != expected_sha
        raise "Database checksum mismatch! Expected #{expected_sha}, got #{actual_sha}"
      end

      verify_sqlite_integrity!(db_path)

      storage_dir = File.join(extract_dir, "storage_files")
      actual_storage_count = count_files(storage_dir)
      expected_storage_count = manifest["storage_file_count"].to_i
      if actual_storage_count != expected_storage_count
        raise "Storage file count mismatch! Expected #{expected_storage_count}, got #{actual_storage_count}"
      end

      manifest
    end
  end

  def restore(archive_path, force: false)
    expanded = File.expand_path(archive_path.to_s)
    manifest = verify(expanded)

    if !force && manifest["rails_env"].present? && manifest["rails_env"] != @rails_env
      raise "Backup environment '#{manifest["rails_env"]}' does not match current RAILS_ENV '#{@rails_env}'. Re-run with FORCE=1 to override."
    end

    pre_restore_path = nil
    storage_files_restored = 0
    config_files_restored = []

    Dir.mktmpdir("kassorama-restore-") do |extract_dir|
      run_cmd!("tar", "-xzf", expanded, "-C", extract_dir)

      # Close active connections before replacing SQLite files
      ActiveRecord::Base.connection_pool.disconnect!

      # Take a safety snapshot of the current DB if it already exists
      if File.exist?(@database_path)
        safety_timestamp = Time.now.strftime("%Y%m%d-%H%M%S")
        pre_restore_path = "#{@database_path}.pre-restore-#{safety_timestamp}.bak"
        snapshot_sqlite(@database_path, pre_restore_path)
      end

      FileUtils.mkdir_p(File.dirname(@database_path))

      # Remove stale WAL/SHM/journal files so old frames cannot corrupt the restored DB
      %w[-wal -shm -journal].each do |suffix|
        FileUtils.rm_f("#{@database_path}#{suffix}")
      end

      restored_tmp = "#{@database_path}.restoring"
      FileUtils.cp(File.join(extract_dir, "database.sqlite3"), restored_tmp)
      File.rename(restored_tmp, @database_path)
      verify_sqlite_integrity!(@database_path)

      # Restore Active Storage files
      extracted_storage = File.join(extract_dir, "storage_files")
      if Dir.exist?(extracted_storage)
        FileUtils.mkdir_p(@storage_root)
        storage_files_restored = restore_directory_contents(extracted_storage, @storage_root)
      end

      # Restore config files if present in archive
      extracted_config = File.join(extract_dir, "config_files")
      if Dir.exist?(extracted_config)
        config_files_restored = restore_config_files(extracted_config)
      end
    end

    RestoreResult.new(
      manifest: manifest,
      database_path: @database_path,
      pre_restore_backup_path: pre_restore_path,
      storage_files_restored: storage_files_restored,
      config_files_restored: config_files_restored
    )
  end

  def list_local
    return [] unless Dir.exist?(@backup_dir)

    pattern = File.join(@backup_dir, "#{BACKUP_PREFIX}-*.tar.gz")
    Dir.glob(pattern).sort.reverse.map do |path|
      { path: path, name: File.basename(path), size_bytes: File.size(path), mtime: File.mtime(path) }
    end
  end

  def list_remote
    return [] if @remote.blank?

    ensure_rclone_available!
    stdout = run_cmd!("rclone", "lsl", @remote)
    stdout.lines.map(&:strip).reject(&:empty?).sort.reverse
  end

  private

  def default_backup_dir
    ENV.fetch("BACKUP_DIR") do
      Rails.env.test? ? Rails.root.join("tmp/backups").to_s : File.expand_path("~/kassorama-backups")
    end
  end

  def resolve_database_path
    db_config = ActiveRecord::Base.connection_db_config
    path = db_config.database
    Pathname.new(path).absolute? ? path : Rails.root.join(path).to_s
  end

  def resolve_storage_root
    if defined?(ActiveStorage::Blob) && ActiveStorage::Blob.service.respond_to?(:root)
      ActiveStorage::Blob.service.root.to_s
    else
      Rails.root.join("storage").to_s
    end
  end

  def snapshot_sqlite(source_path, dest_path)
    FileUtils.rm_f(dest_path)
    src = SQLite3::Database.new(source_path)
    src.busy_timeout = 5000
    dst = SQLite3::Database.new(dest_path)

    backup = SQLite3::Backup.new(dst, "main", src, "main")
    begin
      backup.step(-1)
    ensure
      backup.finish
    end
  ensure
    dst&.close
    src&.close
  end

  def verify_sqlite_integrity!(db_path)
    db = SQLite3::Database.new(db_path, readonly: true)
    result = db.execute("PRAGMA integrity_check")
    unless result == [["ok"]]
      raise "SQLite integrity_check failed for #{db_path}: #{result.inspect}"
    end
  ensure
    db&.close
  end

  def copy_storage_files(source_root, dest_dir)
    FileUtils.mkdir_p(dest_dir)
    return 0 unless Dir.exist?(source_root)

    copied = 0
    Dir.glob(File.join(source_root, "**", "*"), File::FNM_DOTMATCH).each do |entry|
      base = File.basename(entry)
      next if base == "." || base == ".." || base == ".keep"
      next unless File.file?(entry)
      next if base.match?(SQLITE_FILE_PATTERN)

      rel_path = Pathname.new(entry).relative_path_from(Pathname.new(source_root)).to_s
      target = File.join(dest_dir, rel_path)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(entry, target, preserve: true)
      copied += 1
    end
    copied
  end

  def copy_config_files(dest_dir)
    copied = []
    CONFIG_GLOBS.each do |glob|
      Dir.glob(Rails.root.join(glob).to_s).each do |entry|
        next unless File.file?(entry)

        rel_path = Pathname.new(entry).relative_path_from(Rails.root).to_s
        target = File.join(dest_dir, rel_path)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(entry, target, preserve: true)
        copied << rel_path
      end
    end
    copied.sort.uniq
  end

  def restore_directory_contents(source_dir, target_root)
    restored = 0
    Dir.glob(File.join(source_dir, "**", "*"), File::FNM_DOTMATCH).each do |entry|
      base = File.basename(entry)
      next if base == "." || base == ".."
      next unless File.file?(entry)

      rel_path = Pathname.new(entry).relative_path_from(Pathname.new(source_dir)).to_s
      target = File.join(target_root, rel_path)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(entry, target, preserve: true)
      restored += 1
    end
    restored
  end

  def restore_config_files(source_dir)
    restored = []
    Dir.glob(File.join(source_dir, "**", "*"), File::FNM_DOTMATCH).each do |entry|
      base = File.basename(entry)
      next if base == "." || base == ".."
      next unless File.file?(entry)

      rel_path = Pathname.new(entry).relative_path_from(Pathname.new(source_dir)).to_s
      target = Rails.root.join(rel_path).to_s
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(entry, target, preserve: true)
      restored << rel_path
    end
    restored.sort
  end

  def prune_local_backups
    return [] if @keep_local <= 0 || !Dir.exist?(@backup_dir)

    pattern = File.join(@backup_dir, "#{BACKUP_PREFIX}-#{@rails_env}-*.tar.gz")
    archives = Dir.glob(pattern).sort.reverse
    to_delete = archives.drop(@keep_local)
    to_delete.each { |path| FileUtils.rm_f(path) }
    to_delete
  end

  def upload_to_remote(archive_path, remote)
    ensure_rclone_available!
    run_cmd!("rclone", "copy", archive_path, remote)
  end

  def prune_remote_backups(remote, keep_days)
    ensure_rclone_available!
    run_cmd!(
      "rclone", "delete", remote,
      "--min-age", "#{keep_days}d",
      "--include", "#{BACKUP_PREFIX}-#{@rails_env}-*.tar.gz"
    )
  end

  def ensure_rclone_available!
    _, _, status = Open3.capture3("which", "rclone")
    return if status.success?

    raise "rclone is not installed or not in PATH. Install it with: sudo apt update && sudo apt install -y rclone"
  end

  def current_git_commit
    stdout, _, status = Open3.capture3("git", "-C", Rails.root.to_s, "rev-parse", "--short", "HEAD")
    status.success? ? stdout.strip : nil
  rescue StandardError
    nil
  end

  def current_schema_version(db_path)
    db = SQLite3::Database.new(db_path, readonly: true)
    row = db.get_first_row("SELECT MAX(version) FROM schema_migrations")
    row&.first&.to_s
  rescue StandardError
    ActiveRecord::Base.connection.migration_context.current_version.to_s
  ensure
    db&.close
  end

  def count_files(dir)
    return 0 unless Dir.exist?(dir)

    Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH).count do |entry|
      base = File.basename(entry)
      base != "." && base != ".." && File.file?(entry)
    end
  end

  def run_cmd!(*cmd)
    stdout, stderr, status = Open3.capture3(*cmd)
    unless status.success?
      details = [stderr.strip, stdout.strip].reject(&:empty?).join(" | ")
      raise "Command failed (#{cmd.join(" ")}): #{details}"
    end
    stdout
  end
end
