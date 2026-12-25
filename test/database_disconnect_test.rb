require "test_helper"
require "railtree/database_cloner"

class DatabaseDisconnectTest < Minitest::Test
  class Adapter < Railtree::Adapters::PostgreSQL
    attr_reader :delays

    def initialize(*observations)
      super({})
      @observations = observations
      @delays = []
    end

    def database(_connection, _name)
      @observations.length > 1 ? @observations.shift : @observations.first
    end

    private
      def sleep(seconds)
        @delays << seconds
      end
  end

  class Cloner < Railtree::DatabaseCloner
    def refuse(clients)
      adapter = Railtree::Adapters::PostgreSQL.new({})
      connection = Struct.new(:clients) do
        def quote(value) = value.to_s
        def select_values(_sql) = clients
      end.new(clients)
      refuse_busy!(adapter, connection, "example_source", 42)
    end
  end

  BUSY = { "oid" => 42, "sessions" => 1 }.freeze
  READY = { "oid" => 42, "sessions" => 0 }.freeze

  def test_a_disconnecting_backend_can_finish
    adapter = Adapter.new(BUSY, BUSY, READY)
    adapter.verify_temporary!(nil, "example_copy", 42)
    assert_equal [ 0.025, 0.025 ], adapter.delays
  end

  def test_wait_until_idle_reports_idle_busy_and_changed
    idle = Adapter.new(READY)
    assert_equal :idle, idle.wait_until_idle(nil, "example_source", 42)
    assert_empty idle.delays

    clearing = Adapter.new(BUSY, READY)
    assert_equal :idle, clearing.wait_until_idle(nil, "example_source", 42)
    assert_equal [ 0.025 ], clearing.delays

    busy = Adapter.new(BUSY)
    assert_equal :busy, busy.wait_until_idle(nil, "example_source", 42)
    assert_equal 20, busy.delays.length

    [ nil, READY.merge("oid" => 43) ].each do |changed|
      adapter = Adapter.new(BUSY, changed, READY)
      assert_equal :changed, adapter.wait_until_idle(nil, "example_source", 42)
      assert_equal 1, adapter.delays.length
    end
  end

  def test_refuse_busy_handles_named_and_empty_client_lists
    error = assert_raises(Railtree::Error) { Cloner.new.refuse([ "main console", "puma" ]) }
    assert_equal "example_source is in use by main console, puma. Close those sessions and retry, or set database.clone.on_busy: dump in config/railtree.yml.", error.message

    error = assert_raises(Railtree::Error) { Cloner.new.refuse([]) }
    assert_equal "example_source is in use. Close those sessions and retry, or set database.clone.on_busy: dump in config/railtree.yml.", error.message
  end

  def test_a_persistent_session_blocks_publication
    adapter = Adapter.new(BUSY)
    assert_raises(Railtree::Error) { adapter.verify_temporary!(nil, "example_copy", 42) }
    assert_equal 20, adapter.delays.length
  end

  def test_a_missing_or_replaced_database_stops_the_wait
    [ nil, READY.merge("oid" => 43) ].each do |changed|
      adapter = Adapter.new(BUSY, changed, READY)
      assert_raises(Railtree::Error) { adapter.verify_temporary!(nil, "example_copy", 42) }
      assert_equal 1, adapter.delays.length
    end
  end
end
