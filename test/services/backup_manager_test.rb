require "test_helper"
require "tmpdir"

class BackupManagerTest < ActiveSupport::TestCase
  fixtures []

  test "creates, verifies, and restores a WAL-mode SQLite database and Active Storage files" do
    Dir.mktmpdir("kassorama-backup-test-") do |dir|
      db_path = File.join(dir, "storage", "production.sqlite3")
      storage_root = File.join(dir, "storage")
      backup_dir = File.join(dir, "backups")
      FileUtils.mkdir_p(File.join(storage_root, "ab", "cd"))

      # Create a WAL-mode SQLite DB with data
      db = SQLite3::Database.new(db_path)
      db.execute("PRAGMA journal_mode=WAL;")
      db.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);")
      db.execute("INSERT INTO items (name) VALUES ('Original Article');")
      # Keep an active WAL file without checkpointing to test live WAL backup
      db.execute("INSERT INTO items (name) VALUES ('Uncheckpointed WAL Article');")

      # Add a fake Active Storage blob file
      blob_path = File.join(storage_root, "ab", "cd", "abcdef123456")
      File.write(blob_path, "fake-image-binary-data")

      manager = BackupManager.new(
        backup_dir: backup_dir,
        keep_local: 2,
        remote: nil,
        database_path: db_path,
        storage_root: storage_root,
        rails_env: "production"
      )

      result = manager.create
      db.close

      assert File.exist?(result.archive_path)
      assert_equal 1, result.storage_file_count
      assert_equal "production", result.manifest["rails_env"]

      # Verify archive passes integrity & checksum checks
      verified = manager.verify(result.archive_path)
      assert_equal result.manifest["database_sha256"], verified["database_sha256"]

      # Simulate hardware failure / fresh empty machine
      restore_storage = File.join(dir, "restored_storage")
      restore_db = File.join(restore_storage, "production.sqlite3")
      restore_manager = BackupManager.new(
        backup_dir: backup_dir,
        database_path: restore_db,
        storage_root: restore_storage,
        rails_env: "production"
      )

      restore_result = restore_manager.restore(result.archive_path)
      assert_equal 1, restore_result.storage_files_restored
      assert_equal "fake-image-binary-data", File.read(File.join(restore_storage, "ab", "cd", "abcdef123456"))

      restored_db = SQLite3::Database.new(restore_db, readonly: true)
      rows = restored_db.execute("SELECT name FROM items ORDER BY id;")
      restored_db.close
      assert_equal [["Original Article"], ["Uncheckpointed WAL Article"]], rows
    end
  end
end

