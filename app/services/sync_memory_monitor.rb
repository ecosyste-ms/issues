class SyncMemoryMonitor
  class HighMemory < StandardError; end

  THRESHOLDS_MIB = [2048, 4096, 8192, 16384].freeze

  def self.track(job_id, full)
    Thread.current.thread_variable_set(:issue_sync, { job_id: job_id, full_sync: full, pages: 0, issues: 0 })
    yield
  ensure
    Thread.current.thread_variable_set(:issue_sync, nil)
  end

  def self.identify(host, repository)
    sync = Thread.current.thread_variable_get(:issue_sync)
    return unless sync

    tags = { host: host.name, repository: repository.full_name, full_sync: sync[:full_sync] }
    sync.merge!(tags)
    Appsignal.add_tags(tags)
  rescue StandardError => e
    Rails.logger.warn("Sidekiq sync tagging failed: #{e.class}")
  end

  def self.page(size)
    sync = Thread.current.thread_variable_get(:issue_sync)
    return unless sync

    sync[:pages] += 1
    sync[:issues] += size
  end

  def rss_mib
    File.read('/proc/self/status')[/^VmRSS:\s+(\d+)/, 1].to_i / 1024
  end

  def sample
    rss = rss_mib
    # Report each high-water mark once per worker process.
    threshold = THRESHOLDS_MIB.reverse_each.find { |limit| rss >= limit }
    return unless threshold && threshold > @reported.to_i

    syncs = Thread.list.filter_map do |thread|
      sync = thread.thread_variable_get(:issue_sync)
      sync.merge(backtrace: thread.backtrace(0, 20)) if sync
    end
    gc = GC.stat.slice(:heap_live_slots, :heap_free_slots, :malloc_increase_bytes,
                       :old_objects, :major_gc_count, :minor_gc_count)
    error = HighMemory.new("Sidekiq RSS crossed #{threshold} MiB")
    error.set_backtrace(caller)
    Appsignal.report_error(error) do |transaction|
      transaction.set_namespace('background')
      transaction.set_action('SyncMemoryMonitor#sample')
      transaction.add_custom_data(rss_mib: rss, gc: gc, syncs: syncs)
    end
    @reported = threshold
  rescue StandardError => e
    Rails.logger.warn("Sidekiq memory sampling failed: #{e.class}")
  end
end
