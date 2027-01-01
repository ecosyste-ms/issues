class IssueSyncDeferralMiddleware
  include Sidekiq::ServerMiddleware

  def call(worker, message, queue)
    yield
  rescue Hosts::Gitlab::RateLimited, Job::SyncInProgress => error
    raise unless worker.is_a?(SyncIssuesWorker)

    # Keep the original JID for job status and the until_executed lock.
    at = Time.now.to_f + error.retry_after + rand(10)
    jid = Sidekiq::Client.push(message.merge('queue' => queue, 'at' => at))
    raise unless jid
  end
end

Sidekiq.configure_server do |config|
  config.server_middleware { |chain| chain.prepend IssueSyncDeferralMiddleware }
end
