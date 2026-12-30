require 'test_helper'
require 'rake'

class GharchiveRakeTest < ActiveSupport::TestCase
  test 'the hourly task imports OpenDigger only when enabled' do
    original = ENV['OPENDIGGER_ENABLED']
    logger = Rails.logger
    create(:host, :github)
    Rails.application.load_tasks unless Rake::Task.task_defined?('gharchive:import_recent')
    task = Rake::Task['gharchive:import_recent']
    travel_to Time.utc(2026, 12, 30, 7) do
      archive = Zlib.gzip("{}\n")
      stub_request(:get, %r{https://data\.gharchive\.org/}).to_return(body: archive)
      url = 'https://gharchive.open-digger.net/2026-12-30-5.json.gz'
      stub_request(:get, url).to_return(body: archive)

      Import.create!(filename: '2026-12-30-4.opendigger.json.gz', success: false, imported_at: Time.current)
      retry_url = url.sub('-5.', '-4.')
      stub_request(:get, retry_url).to_return(body: archive)
      ENV.delete('OPENDIGGER_ENABLED')
      task.reenable
      capture_io { task.invoke }
      assert_equal 24, Import.successful.count
      assert_not_requested :get, url
      assert_not_requested :get, retry_url

      ENV['OPENDIGGER_ENABLED'] = 'true'
      task.reenable
      capture_io { task.invoke }
      assert_requested :get, url, times: 1
      assert_requested :get, retry_url, times: 1
      assert_equal 26, Import.successful.count
    end
  ensure
    ENV['OPENDIGGER_ENABLED'] = original
    Rails.logger = logger
  end
end
