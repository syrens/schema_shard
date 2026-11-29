# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'

RSpec.describe 'SQLite3 live integration' do
  let(:tmpdir) { Dir.mktmpdir('schema_shard_sqlite_') }
  let(:primary_db) { File.join(tmpdir, 'primary.sqlite3') }
  let(:shard_db) { File.join(tmpdir, 'shard01.sqlite3') }
  let(:tenant_template) { File.join(tmpdir, 'tenant_%{tenant}.sqlite3') }

  let(:item_model) do
    Class.new(ActiveRecord::Base) do
      self.table_name = 'items'
    end
  end

  before do
    ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: primary_db)
    ActiveRecord::Base.connection.create_table(:items, force: true) { |t| t.string :name }
    item_model.create!(name: 'primary_item')

    # Seed shard01 DB and two per-tenant DBs
    [
      [shard_db, 'shard01_item'],
      [File.join(tmpdir, 'tenant_acme.sqlite3'), 'acme_item'],
      [File.join(tmpdir, 'tenant_globex.sqlite3'), 'globex_item']
    ].each do |db_path, seed_name|
      pool_cfg = ActiveRecord::ConnectionAdapters::PoolConfig.new(
        ActiveRecord::Base,
        ActiveRecord::DatabaseConfigurations::HashConfig.new('test', db_path, { adapter: 'sqlite3', database: db_path }),
        :writing,
        :seed
      )
      pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_cfg)
      pool.with_connection do |conn|
        conn.create_table(:items, force: true) { |t| t.string :name }
        conn.execute("INSERT INTO items (name) VALUES ('#{seed_name}')")
      end
      pool.disconnect!
    end

    SchemaShard.configure do |config|
      config.env            = 'test'
      config.tenant_adapter = :native
      config.tenant_mode    = :strict
      config.shards         = {
        'test' => {
          'shard01' => { 'adapter' => 'sqlite3', 'database' => shard_db },
          'tenants' => { 'adapter' => 'sqlite3', 'database' => tenant_template }
        }
      }
    end
  end

  after do
    SchemaShard.cleanup_connection_pools!
    ActiveRecord::Base.connection_handler.clear_all_connections!(:all)
    FileUtils.rm_rf(tmpdir)
  end

  it 'routes queries to a read-only shard via .on_shard and restores primary afterwards' do
    expect(item_model.pluck(:name)).to eq(['primary_item'])

    shard_names = SchemaShard.on_shard('shard01') do
      item_model.pluck(:name)
    end

    expect(shard_names).to eq(['shard01_item'])
    expect(item_model.pluck(:name)).to eq(['primary_item'])
  end

  it 'prevents writes on a read-only SQLite shard (Ruby + PRAGMA query_only = ON) and allows writes when read_only: false' do
    expect do
      SchemaShard.on_shard('shard01', read_only: true) do
        item_model.create!(name: 'blocked')
      end
    end.to raise_error(ActiveRecord::ReadOnlyError)

    expect do
      SchemaShard.on_shard('shard01', read_only: true) do
        ActiveRecord::Base.connection.raw_connection.execute("INSERT INTO items (name) VALUES ('bypass')")
      end
    end.to raise_error(SQLite3::ReadOnlyException)

    SchemaShard.on_shard('shard01', read_only: false) do
      item_model.create!(name: 'written_to_shard')
    end

    expect(SchemaShard.on_shard('shard01') { item_model.pluck(:name) })
      .to contain_exactly('shard01_item', 'written_to_shard')
    expect(item_model.pluck(:name)).to eq(['primary_item'])
  end

  it 'isolates per-tenant SQLite database files using LRU pooled connections' do
    acme_items   = SchemaShard.with('acme', shard_key: 'tenants') { item_model.pluck(:name) }
    globex_items = SchemaShard.with('globex', shard_key: 'tenants') { item_model.pluck(:name) }

    expect(acme_items).to eq(['acme_item'])
    expect(globex_items).to eq(['globex_item'])
    expect(SchemaShard.pool_count).to eq(2)
  end

  it 'fails closed when calling .with(tenant) on a non-template SQLite shard' do
    expect do
      SchemaShard.with('acme', shard_key: 'shard01') { item_model.pluck(:name) }
    end.to raise_error(SchemaShard::ConfigurationError)
  end

  it 'prevents sticky-lease leaks when Rails 8 lease_connection / retrieve_connection / with_connection are used inside a block' do
    SchemaShard.configuration.shards = {
      'test' => {
        'shard01' => { 'adapter' => 'sqlite3', 'database' => shard_db, 'pool' => 1 }
      }
    }
    SchemaShard.reload_config!

    SchemaShard.on_shard('shard01') do
      expect(item_model.lease_connection).to equal(SchemaShard.active_connection)
      expect(item_model.retrieve_connection).to equal(SchemaShard.active_connection)
      item_model.with_connection { |conn| expect(conn).to equal(SchemaShard.active_connection) }
      expect(item_model.pluck(:name)).to eq(['shard01_item'])
    end

    expect(SchemaShard.total_active_connections).to eq(0)
  end

  it 'supports url:-configured SQLite shards (including %{tenant} URL templates) end-to-end' do
    SchemaShard.configuration.shards = {
      'test' => {
        'url_shard' => { 'url' => "sqlite3://#{shard_db}" },
        'url_tenants' => { 'url' => "sqlite3://#{tmpdir}/tenant_%{tenant}.sqlite3" }
      }
    }
    SchemaShard.reload_config!

    expect(SchemaShard.on_shard('url_shard') { item_model.pluck(:name) }).to eq(['shard01_item'])
    expect(SchemaShard.with('acme', shard_key: 'url_tenants') { item_model.pluck(:name) }).to eq(['acme_item'])
    expect(SchemaShard.with('globex', shard_key: 'url_tenants') { item_model.pluck(:name) }).to eq(['globex_item'])
  end

  it 'does NOT hijack a real ActiveRecord connects_to abstract class and its concrete subclass' do
    queue_db = File.join(tmpdir, 'queue.sqlite3')
    queue_base = Class.new(ActiveRecord::Base) do
      self.abstract_class = true
    end
    stub_const('SpecQueueBase', queue_base)
    SpecQueueBase.establish_connection(adapter: 'sqlite3', database: queue_db)
    SpecQueueBase.connection.create_table(:jobs, force: true) { |t| t.string :title }

    queue_job = Class.new(SpecQueueBase) do
      self.table_name = 'jobs'
    end
    stub_const('SpecQueueJob', queue_job)
    SpecQueueJob.create!(title: 'dedicated_queue_job')

    SchemaShard.on_shard('shard01') do
      expect(SchemaShard.routable_model?(SpecQueueBase)).to be(false)
      expect(SchemaShard.routable_model?(SpecQueueJob)).to be(false)
      expect(SpecQueueJob.pluck(:title)).to eq(['dedicated_queue_job'])
      expect(item_model.pluck(:name)).to eq(['shard01_item'])
    end
  ensure
    queue_base&.connection_handler&.clear_all_connections!(:all)
  end

  it 'keeps parent shard pool healthy after a real Process.fork child discards inherited pools' do
    skip 'Process.fork not supported on this platform' unless Process.respond_to?(:fork)

    expect(SchemaShard.on_shard('shard01') { item_model.pluck(:name) }).to eq(['shard01_item'])
    expect(SchemaShard.pool_count).to eq(1)

    pid = Process.fork do
      SchemaShard.discard_pools_after_fork!
      exit!(SchemaShard.pool_count.zero? ? 0 : 1)
    end
    _, status = Process.wait2(pid)

    expect(status.exitstatus).to eq(0)
    expect(SchemaShard.on_shard('shard01') { item_model.pluck(:name) }).to eq(['shard01_item'])
  end

  it 'routes ApplicationRecord (primary_abstract_class) and STI subclasses while keeping excluded STI hierarchies on primary' do
    [ActiveRecord::Base.connection, nil].each_with_index do |existing_conn, idx|
      target_block = proc do |c|
        c.create_table(:spec_orders, force: true) do |t|
          t.string :type
          t.string :ref
        end
        c.create_table(:spec_accounts, force: true) do |t|
          t.string :type
          t.string :slug
        end
        label = idx.zero? ? 'primary' : 'shard'
        c.execute("INSERT INTO spec_orders (type, ref) VALUES ('SpecSpecialOrder', '#{label}_special')")
        c.execute("INSERT INTO spec_accounts (type, slug) VALUES ('SpecEnterpriseAccount', '#{label}_acct')")
      end

      if existing_conn
        target_block.call(existing_conn)
      else
        SchemaShard.on_shard('shard01', read_only: false) { target_block.call(ActiveRecord::Base.connection) }
      end
    end

    app_record = Class.new(ActiveRecord::Base)
    stub_const('ApplicationRecord', app_record)
    ApplicationRecord.primary_abstract_class

    order_klass = Class.new(ApplicationRecord) { self.table_name = 'spec_orders' }
    stub_const('SpecOrder', order_klass)
    stub_const('SpecSpecialOrder', Class.new(SpecOrder))

    account_klass = Class.new(ApplicationRecord) { self.table_name = 'spec_accounts' }
    stub_const('SpecAccount', account_klass)
    stub_const('SpecEnterpriseAccount', Class.new(SpecAccount))

    SchemaShard.configuration.excluded_models = ['SpecAccount']

    SchemaShard.on_shard('shard01') do
      expect(SchemaShard.routable_model?(ApplicationRecord)).to be(true)
      expect(SchemaShard.routable_model?(SpecOrder)).to be(true)
      expect(SchemaShard.routable_model?(SpecSpecialOrder)).to be(true)
      expect(SchemaShard.routable_model?(SpecAccount)).to be(false)
      expect(SchemaShard.routable_model?(SpecEnterpriseAccount)).to be(false)

      expect(SpecSpecialOrder.pluck(:ref)).to eq(['shard_special'])
      expect(SpecEnterpriseAccount.pluck(:slug)).to eq(['primary_acct'])
    end

    expect(SpecSpecialOrder.pluck(:ref)).to eq(['primary_special'])
  ensure
    ActiveRecord.application_record_class = nil
  end

  it 'handles live multi-thread PoolRegistry contention, LRU eviction, and PoolLimitExceededError across real ConnectionPools' do
    6.times do |i|
      db_path = File.join(tmpdir, "tenant_t#{i}.sqlite3")
      pool_cfg = ActiveRecord::ConnectionAdapters::PoolConfig.new(
        ActiveRecord::Base,
        ActiveRecord::DatabaseConfigurations::HashConfig.new('test', db_path, { adapter: 'sqlite3', database: db_path }),
        :writing,
        :"seed_t#{i}"
      )
      pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_cfg)
      pool.with_connection do |conn|
        conn.create_table(:items, force: true) { |t| t.string :name }
        conn.execute("INSERT INTO items (name) VALUES ('row_t#{i}')")
      end
      pool.disconnect!
    end

    SchemaShard.configuration.max_pools         = 3
    SchemaShard.configuration.cleanup_threshold = 2

    # 1. Deterministic saturation: 3 active threads hold all 3 pools; a 4th raises PoolLimitExceededError
    ready   = Queue.new
    release = Queue.new
    holders = Array.new(3) do |i|
      Thread.new do
        SchemaShard.with("t#{i}", shard_key: 'tenants') do
          expect(item_model.pluck(:name)).to eq(["row_t#{i}"])
          ready << i
          release.pop
        end
      end
    end
    3.times { ready.pop }

    expect do
      SchemaShard.with('t3', shard_key: 'tenants') { item_model.pluck(:name) }
    end.to raise_error(SchemaShard::PoolLimitExceededError)

    3.times { release << :done }
    holders.each(&:join)

    # Once released, LRU eviction reclaims idle pools cleanly
    expect(SchemaShard.with('t3', shard_key: 'tenants') { item_model.pluck(:name) }).to eq(['row_t3'])
    expect(SchemaShard.pool_count).to be <= 3

    # 2. High-contention concurrent churn across 6 tenants with max_pools = 3
    unexpected_errors = Queue.new
    mismatches        = Queue.new
    workers = Array.new(6) do |i|
      Thread.new do
        8.times do
          rows = SchemaShard.with("t#{i}", shard_key: 'tenants') { item_model.pluck(:name) }
          mismatches << [i, rows] unless rows == ["row_t#{i}"]
        rescue SchemaShard::PoolLimitExceededError
          # Expected transiently when >3 distinct tenants execute simultaneously
          Thread.pass
        rescue StandardError => e
          unexpected_errors << e
        end
      end
    end
    workers.each(&:join)

    expect(unexpected_errors).to be_empty
    expect(mismatches).to be_empty
    expect(SchemaShard.pool_count).to be <= 3
    expect(SchemaShard.total_active_connections).to eq(0)
  end

  it 'rotates live SQLite pools cleanly on reload_config! while in-flight threads finish without error' do
    shard_v2_db = File.join(tmpdir, 'shard02.sqlite3')
    v2_cfg = ActiveRecord::ConnectionAdapters::PoolConfig.new(
      ActiveRecord::Base,
      ActiveRecord::DatabaseConfigurations::HashConfig.new('test', shard_v2_db,
                                                           { adapter: 'sqlite3', database: shard_v2_db }),
      :writing,
      :seed_v2
    )
    v2_pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(v2_cfg)
    v2_pool.with_connection do |conn|
      conn.create_table(:items, force: true) { |t| t.string :name }
      conn.execute("INSERT INTO items (name) VALUES ('shard02_item')")
    end
    v2_pool.disconnect!

    entered = Queue.new
    proceed = Queue.new
    errors  = Queue.new
    inflight_results = Queue.new

    in_flight = Array.new(3) do
      Thread.new do
        SchemaShard.on_shard('shard01') do
          entered << true
          proceed.pop
          inflight_results << item_model.pluck(:name)
        end
      rescue StandardError => e
        errors << e
      end
    end

    3.times { entered.pop }

    # Rotate shard01 -> shard_v2_db while 3 threads are mid-block on the v1 pool
    SchemaShard.configuration.shards = {
      'test' => { 'shard01' => { 'adapter' => 'sqlite3', 'database' => shard_v2_db } }
    }
    SchemaShard.reload_config!

    # New callers immediately see shard_v2_db while v1 threads are still active
    expect(SchemaShard.on_shard('shard01') { item_model.pluck(:name) }).to eq(['shard02_item'])

    3.times { proceed << true }
    in_flight.each(&:join)

    expect(errors).to be_empty
    3.times { expect(inflight_results.pop).to eq(['shard01_item']) }

    SchemaShard.cleanup_unused_pools!
    expect(SchemaShard.on_shard('shard01') { item_model.pluck(:name) }).to eq(['shard02_item'])
    expect(SchemaShard.total_active_connections).to eq(0)
  end
end
