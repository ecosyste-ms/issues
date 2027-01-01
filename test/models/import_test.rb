require "test_helper"

class ImportTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "overlapping results retain each attempt's writes and a successful outcome" do
    date = Date.new(2038, 1, 1)
    filename = Import.filename_for(date, 7)
    ready = Queue.new
    start = Queue.new
    threads = 2.times.map do |i|
      Thread.new do
        ready << true
        start.pop
        Import.connection_pool.with_connection do
          if i.zero?
            Import.create_from_import(date, 7, { issues_count: 2, created_count: 2 })
          else
            Import.record_failure(date, 7, "truncated", stats: { issues_count: 1, updated_count: 1 })
          end
        end
      end
    end
    2.times { ready.pop }
    2.times { start << true }
    threads.each(&:join)
    threads.each(&:value)

    import = Import.find_by!(filename: filename)
    assert import.success?
    assert_nil import.error_message
    assert_equal 3, import.issues_count
    assert_equal 2, import.created_count
    assert_equal 1, import.updated_count
  ensure
    Import.where(filename: filename).delete_all
  end
end
