class Import < ApplicationRecord
  validates :filename, presence: true, uniqueness: true
  
  scope :successful, -> { where(success: true) }
  scope :failed, -> { where(success: false) }
  scope :recent, -> { order(imported_at: :desc) }
  
  def self.filename_for(date, hour, source: :gharchive)
    suffix = source == :opendigger ? '.opendigger' : ''
    "#{date.strftime('%Y-%m-%d')}-#{hour}#{suffix}.json.gz"
  end
  
  def self.already_imported?(date, hour, source: :gharchive)
    exists?(filename: filename_for(date, hour, source: source), success: true)
  end
  
  def self.create_from_import(date, hour, stats = {}, source: :gharchive)
    record_result(date, hour, stats, source: source, success: true)
  end

  def self.record_failure(date, hour, error_message, source: :gharchive, stats: {})
    record_result(date, hour, stats, source: source, success: false, error_message: error_message)
  end

  def self.record_result(date, hour, stats, source:, success:, error_message: nil)
    filename = filename_for(date, hour, source: source)
    transaction do
      # Concurrent attempts can both commit batches before either records its result.
      insert({ filename: filename }, unique_by: :filename)
      import = lock.find_by!(filename: filename)
      %i[issues_count pull_requests_count created_count updated_count].each do |key|
        import[key] = import[key].to_i + stats[key].to_i
      end
      if success || !import.success?
        import.assign_attributes(imported_at: Time.current, success: success, error_message: error_message)
      end
      import.save!
      import
    end
  end

  def retry!
    # Re-run the import for this specific hour
    date_parts = archive_filename.match(/(\d{4}-\d{2}-\d{2})-(\d+)\.json\.gz/)
    return false unless date_parts
    
    date = Date.parse(date_parts[1])
    hour = date_parts[2].to_i
    
    host = Host.find_by(name: 'GitHub')
    importer = GharchiveImporter.new(host)
    importer.import_hour(date, hour, source: source)
  rescue => e
    update!(error_message: e.message)
    false
  end
  
  def source
    filename.end_with?('.opendigger.json.gz') ? :opendigger : :gharchive
  end

  def archive_filename
    filename.sub('.opendigger.json.gz', '.json.gz')
  end

  def url
    base = source == :opendigger ? 'https://gharchive.open-digger.net' : 'https://data.gharchive.org'
    "#{base}/#{archive_filename}"
  end
end
