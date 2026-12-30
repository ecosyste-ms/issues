class IssueSyncBacklog
  SAMPLE_SIZE = 1_000

  def self.report
    items = Sidekiq.redis { |redis| redis.lrange('queue:default', -SAMPLE_SIZE, -1) }
    ids = items.filter_map do |item|
      message = JSON.parse(item)
      next unless message.is_a?(Hash)

      args = message['args']
      next unless message['class'] == 'SyncIssuesWorker' && args.is_a?(Array) && args.size == 1
      args.first if args.first.is_a?(String)
    rescue JSON::ParserError
      nil
    end
    jobs = Job.where(id: ids).pluck(:id, :url, :created_at).index_by(&:first)
    targets = ids.filter_map do |id|
      next unless jobs.key?(id)

      _, url, created_at = jobs[id]
      uri = Addressable::URI.parse(url)
      host = Host.find_by_domain(uri.host)
      next unless host

      [host.id, uri.path.split('/').reject(&:empty?).join('/').downcase, created_at]
    rescue Addressable::URI::InvalidURIError
      nil
    end

    covered = targets.group_by(&:first).sum do |host_id, rows|
      names = rows.map(&:second).uniq
      cursors = Repository.active.where(host_id: host_id).where('lower(full_name) IN (?)', names)
                          .pluck(:full_name, :last_synced_at).to_h { |name, at| [name.downcase, at] }
      rows.count { |_, name, created_at| cursors[name]&.after?(created_at) }
    end

    {
      sampled: items.size, incremental: ids.size, resolved: targets.size,
      repeated: targets.size - targets.uniq { |host_id, name, _| [host_id, name] }.size,
      covered: covered
    }
  end
end
