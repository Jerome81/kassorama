namespace :bexio do
  desc "Export pending (unexported) entries to Bexio. Optionally pass a specific date: bin/rails \"bexio:export[2026-12-01]\""
  task :export, [:date] => :environment do |_task, args|
    date_arg = args[:date].presence || ENV["DATE"].presence
    target_date = date_arg ? Date.parse(date_arg) : nil

    service = BexioService.new
    unless service.configured?
      warn "Bexio export skipped: Bexio API client_id/client_secret are not configured."
      exit 1
    end

    result = service.export_pending_entries(date: target_date)

    if result.exported_days == 0 && result.errors.empty?
      puts "No pending entries to export."
    elsif result.success?
      puts "Exported #{result.exported_days} day(s) (#{result.exported_entries} entry/entries) to Bexio."
    else
      puts "Exported #{result.exported_days} day(s) (#{result.exported_entries} entry/entries) to Bexio." if result.exported_days > 0
      warn "Bexio export failed for #{result.errors.size} day(s):"
      result.errors.each { |err| warn "  - #{err}" }
      exit 1
    end
  end
end

