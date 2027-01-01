Sidekiq.configure_server do |config|
  task = nil
  config.on(:startup) do
    next unless Appsignal.active? && File.readable?('/proc/self/status')

    monitor = SyncMemoryMonitor.new
    task = Concurrent::TimerTask.new(execution_interval: 5) { monitor.sample }
    task.execute
  end
  config.on(:shutdown) { task&.shutdown }
end
