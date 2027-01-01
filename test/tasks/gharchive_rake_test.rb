require 'test_helper'
require 'rake'

class GharchiveRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('gharchive:import_recent')
    @task = Rake::Task['gharchive:import_recent']
    @logger = Rails.logger
  end

  teardown do
    Rails.logger = @logger
  end

  test 'a second hourly import skips both feeds while the first is running' do
    original = ENV['OPENDIGGER_ENABLED']
    ENV['OPENDIGGER_ENABLED'] = 'true'
    GharchiveImportLock.new.synchronize do |owner|
      output, = capture_io { @task.execute }
      assert_match /Skipping/, output
      assert_not_requested :get, /.*/
      assert owner.renew
    end
  ensure
    ENV['OPENDIGGER_ENABLED'] = original
  end

  test 'an expired owner stops before the next hour and leaves the new lock intact' do
    create(:host, :github)
    key = GharchiveImportLock::KEY
    request = stub_request(:get, %r{https://data\.gharchive\.org/}).to_return do
      REDIS.set(key, 'new-owner', ex: 60)
      { body: Zlib.gzip("{}\n") }
    end

    error = assert_raises(RuntimeError) { capture_io { @task.execute } }
    assert_match /Lost gharchive/, error.message
    assert_requested request, times: 1
    assert_equal 'new-owner', REDIS.get(key)
  ensure
    REDIS.del(key) if key
  end

  test 'a failed task releases its lock immediately' do
    GharchiveImporter.any_instance.expects(:import_hour).raises('interrupted')
    assert_raises(RuntimeError) { capture_io { @task.execute } }
    assert_not REDIS.exists?(GharchiveImportLock::KEY)
  end

  test 'the hourly task imports OpenDigger only when enabled' do
    original = ENV['OPENDIGGER_ENABLED']
    create(:host, :github)
    travel_to Time.utc(2026, 12, 30, 7) do
      archive = Zlib.gzip("{}\n")
      stub_request(:get, %r{https://data\.gharchive\.org/}).to_return(body: archive)
      url = 'https://gharchive.open-digger.net/2026-12-30-5.json.gz'
      stub_request(:get, url).to_return(body: archive)

      Import.create!(filename: '2026-12-30-4.opendigger.json.gz', success: false, imported_at: Time.current)
      retry_url = url.sub('-5.', '-4.')
      stub_request(:get, retry_url).to_return(body: archive)
      ENV.delete('OPENDIGGER_ENABLED')
      capture_io { @task.execute }
      assert_equal 24, Import.successful.count
      assert_not_requested :get, url
      assert_not_requested :get, retry_url

      ENV['OPENDIGGER_ENABLED'] = 'true'
      capture_io { @task.execute }
      assert_requested :get, url, times: 1
      assert_requested :get, retry_url, times: 1
      assert_equal 26, Import.successful.count
    end
  ensure
    ENV['OPENDIGGER_ENABLED'] = original
  end
end
