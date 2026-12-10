require "test_helper"

class HeartbeatsTest < Minitest::Test
  Job = Struct.new(:arguments) do
    def self.name = "DigestJob"
  end

  def test_reads_recurring_yml_per_environment_and_matches_jobs_by_arguments
    Dir.mktmpdir do |dir|
      File.write("#{dir}/recurring.yml", <<~YML)
        production:
          daily_digest:
            class: DigestJob
            args: [ "daily" ]
            schedule: every day at 8:30am Europe/Madrid
          weekly_digest:
            class: DigestJob
            args: [ "weekly" ]
            schedule: every monday at 9am Europe/Madrid
          cleanup:
            command: "SolidQueue::Job.clear_finished_in_batches"
            schedule: every hour
      YML
      tasks = Lince::Heartbeats.recurring_tasks("#{dir}/recurring.yml", "production")
      assert_equal [ "DigestJob" ], tasks.keys, "los «command» no tienen clase: no se pueden seguir"
      assert_equal "weekly_digest", Lince::Heartbeats.task_for(tasks, Job.new([ "weekly" ]))[:key]
      assert_empty Lince::Heartbeats.recurring_tasks("#{dir}/recurring.yml", "staging")
    end
  end

  # Lince caído hasta `up = true`; guarda los latidos de cada intento.
  class FakeClient
    attr_accessor :up
    attr_reader :calls

    def initialize(up: true) = (@up, @calls = up, [])

    def post(path, payload)
      @calls << payload[:beats].dup
      @path = path
      @up
    end

    def names = @calls.map { |beats| beats.map { it[:name] } }
  end

  # Sin hilo: cada prueba decide cuándo se intenta.
  class ManualOutbox < Lince::Heartbeats::Outbox
    private def work = nil
  end

  def test_beat_carries_due_time_and_duration
    outbox = ManualOutbox.new(client: client = FakeClient.new)
    due = Time.utc(2026, 11, 2, 11, 0, 0)
    Lince::Heartbeats.beat("poll", schedule: "every 15 minutes", due_at: due, started_at: due + 2, duration_ms: 720_000.4, outbox: outbox)
    assert outbox.flush
    b = client.calls.first.first
    assert_equal [ "2026-11-02T11:00:00Z", 720_000 ], [ b[:due_at], b[:duration_ms] ]
  end

  def test_a_beat_lince_does_not_receive_is_retried_unchanged_and_in_order
    outbox = ManualOutbox.new(client: client = FakeClient.new(up: false))
    outbox.add({ name: "a", at: "2026-12-10T09:00:00Z" })
    refute outbox.flush
    outbox.add({ name: "b", at: "2026-12-10T09:05:00Z" })
    refute outbox.flush
    assert_equal 2, outbox.pending

    client.up = true
    assert outbox.flush
    assert_equal [ [ "a" ], %w[a b], %w[a b] ], client.names
    assert_equal "2026-12-10T09:00:00Z", client.calls.last.first[:at], "con la hora a la que corrió, no la del reintento"
    assert_equal 0, outbox.pending
    assert outbox.flush
    assert_equal 3, client.calls.size, "lo entregado no se repite"
  end

  def test_undelivered_beats_expire_after_an_hour_and_are_capped
    now = Time.utc(2026, 12, 10, 9)
    outbox = ManualOutbox.new(client: client = FakeClient.new(up: false), clock: -> { now })
    (Lince::Heartbeats::Outbox::MAX + 1).times { |i| outbox.add({ name: i.to_s }) }
    assert_equal Lince::Heartbeats::Outbox::MAX, outbox.pending
    outbox.flush
    assert_equal "1", client.names.last.first, "se descarta el más antiguo"

    now += Lince::Heartbeats::Outbox::KEEP + 1
    assert outbox.flush
    assert_equal 0, outbox.pending
    assert_equal 1, client.calls.size
  end

  def test_pending_beats_go_in_batches_lince_accepts
    outbox = ManualOutbox.new(client: client = FakeClient.new)
    120.times { |i| outbox.add({ name: i.to_s }) }
    assert outbox.flush
    assert_equal [ 50, 50, 20 ], client.calls.map(&:size)
    assert_equal (0..119).map(&:to_s), client.names.flatten
  end

  def test_the_thread_sends_at_once_and_keeps_retrying_without_blocking_the_job
    slow = Class.new(FakeClient) { def post(*) = (sleep 0.05; super) }.new(up: false)
    outbox = Lince::Heartbeats::Outbox.new(client: slow, waits: [ 0.01 ])
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Lince::Heartbeats.beat("poll", outbox: outbox)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.04
    wait_until { slow.calls.size >= 3 }
    slow.up = true
    wait_until { outbox.pending.zero? }

    sent = slow.calls.size
    sleep 0.1
    assert_equal sent, slow.calls.size, "sin nada pendiente, el hilo espera"
    Lince::Heartbeats.beat("other", outbox: outbox)
    wait_until { slow.names.last == [ "other" ] }
  end

  def test_a_new_beat_triggers_an_attempt_without_waiting_for_the_next_one
    outbox = Lince::Heartbeats::Outbox.new(client: client = FakeClient.new(up: false), waits: [ 60 ])
    outbox.add({ name: "a" })
    wait_until { client.calls.size == 1 }
    sleep 0.02 # ya espera los 60 s
    client.up = true
    outbox.add({ name: "b" })
    wait_until { outbox.pending.zero? }
    assert_equal %w[a b], client.names.last
  end

  def test_a_fork_does_not_resend_what_the_parent_has_pending
    skip "sin fork" unless Process.respond_to?(:fork)
    outbox = Lince::Heartbeats::Outbox.new(client: client = FakeClient.new(up: false), waits: [ 60 ])
    outbox.add({ name: "del padre" })
    wait_until { client.calls.size == 1 }
    reader, writer = IO.pipe
    pid = fork do
      client.up = true
      client.calls.clear
      outbox.add({ name: "del hijo" })
      wait_until { outbox.pending.zero? }
      writer.write(client.names.inspect)
      writer.close
      exit!(0)
    end
    writer.close
    Process.wait(pid)
    assert_equal [ [ "del hijo" ] ].inspect, reader.read
    assert_equal 1, outbox.pending
  end

  def wait_until(seconds = 2)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "no ha pasado en #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep 0.005
    end
  end

  def test_subscription_reports_job_duration_and_due_time
    require "active_support"
    require "active_support/notifications"
    sent = []
    Lince::Heartbeats.singleton_class.alias_method :orig_beat, :beat
    Lince::Heartbeats.define_singleton_method(:beat) { |name, **kw| sent << [ name, kw ] }
    job = Struct.new(:arguments, :scheduled_at, :enqueued_at) { def self.name = "DigestJob" }.new([ "daily" ], nil, Time.utc(2026, 11, 2, 8, 30))
    Lince::Heartbeats.subscribe({ "DigestJob" => [ { key: "daily_digest", schedule: "every day at 8:30am", args: [ "daily" ] } ] })
    ActiveSupport::Notifications.instrument("perform.active_job", job: job) { sleep 0.02 }
    name, kw = sent.first
    assert_equal "daily_digest", name
    assert_equal Time.utc(2026, 11, 2, 8, 30), kw[:due_at]
    assert kw[:duration_ms] >= 20
  ensure
    Lince::Heartbeats.singleton_class.alias_method :beat, :orig_beat
  end
end
