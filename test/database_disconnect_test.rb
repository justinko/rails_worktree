require "test_helper"
require "railtree/database_cloner"

class DatabaseDisconnectTest < Minitest::Test
  class Cloner < Railtree::DatabaseCloner
    attr_reader :delays

    def initialize(*observations)
      @observations = observations
      @delays = []
    end

    def verify
      verify_temporary!(nil, "example_copy", 42)
    end

    def wait
      wait_until_idle(nil, "example_source", 42)
    end

    def refuse(clients)
      connection = Struct.new(:clients) do
        def quote(value) = value.to_s
        def select_values(_sql) = clients
      end.new(clients)
      refuse_busy!(connection, "example_source", 42)
    end

    private
      def sleep(seconds)
        @delays << seconds
      end

      def database(connection, name)
        @observations.length > 1 ? @observations.shift : @observations.first
      end
  end

  BUSY = { "oid" => 42, "sessions" => 1 }.freeze
  READY = { "oid" => 42, "sessions" => 0 }.freeze

  def test_a_disconnecting_backend_can_finish
    cloner = Cloner.new(BUSY, BUSY, READY)
    cloner.verify
    assert_equal [0.025, 0.025], cloner.delays
  end

  def test_wait_until_idle_reports_idle_busy_and_changed
    idle = Cloner.new(READY)
    assert_equal :idle, idle.wait
    assert_empty idle.delays

    clearing = Cloner.new(BUSY, READY)
    assert_equal :idle, clearing.wait
    assert_equal [0.025], clearing.delays

    busy = Cloner.new(BUSY)
    assert_equal :busy, busy.wait
    assert_equal 20, busy.delays.length

    [nil, READY.merge("oid" => 43)].each do |changed|
      cloner = Cloner.new(BUSY, changed, READY)
      assert_equal :changed, cloner.wait
      assert_equal 1, cloner.delays.length
    end
  end

  def test_refuse_busy_handles_named_and_empty_client_lists
    error = assert_raises(Railtree::Error) { Cloner.new.refuse(["main console", "puma"]) }
    assert_equal "example_source is in use by main console, puma. Close those sessions and retry, or set clone_on_busy: dump in config/worktree.yml.", error.message

    error = assert_raises(Railtree::Error) { Cloner.new.refuse([]) }
    assert_equal "example_source is in use. Close those sessions and retry, or set clone_on_busy: dump in config/worktree.yml.", error.message
  end

  def test_a_persistent_session_blocks_publication
    cloner = Cloner.new(BUSY)
    assert_raises(Railtree::Error) { cloner.verify }
    assert_equal 20, cloner.delays.length
  end

  def test_a_missing_or_replaced_database_stops_the_wait
    [nil, READY.merge("oid" => 43)].each do |changed|
      cloner = Cloner.new(BUSY, changed, READY)
      assert_raises(Railtree::Error) { cloner.verify }
      assert_equal 1, cloner.delays.length
    end
  end
end
