# frozen_string_literal: true

require 'spec_helper'

if ENV['PG_INTEGRATION'] == '1'
  require 'pg'

  RSpec.describe 'PostgreSQL live integration' do
    let(:pg_host)     { ENV.fetch('PG_HOST', '127.0.0.1') }
    let(:pg_port)     { ENV.fetch('PG_PORT', '5432').to_i }
    let(:pg_user)     { ENV.fetch('PG_USER', 'postgres') }
    let(:pg_password) { ENV.fetch('PG_PASSWORD', 'postgres') }
    let(:pg_database) { ENV.fetch('PG_DATABASE', 'schema_shard_test') }

    let(:base_pg_config) do
      {
        'adapter' => 'postgresql',
        'host' => pg_host,
        'port' => pg_port,
        'username' => pg_user,
        'password' => pg_password,
        'database' => pg_database
      }
    end

    let(:item_model) do
      Class.new(ActiveRecord::Base) do
        self.table_name = 'items'
      end
    end

    before do
      ActiveRecord::Base.establish_connection(base_pg_config.transform_keys(&:to_sym))
      conn = ActiveRecord::Base.connection

      conn.execute('CREATE SCHEMA IF NOT EXISTS tenant_acme')
      conn.execute('CREATE SCHEMA IF NOT EXISTS tenant_globex')

      {
        'public' => 'public_row',
        'tenant_acme' => 'acme_row',
        'tenant_globex' => 'globex_row'
      }.each do |schema, seed_name|
        conn.execute(%(DROP TABLE IF EXISTS "#{schema}".items))
        conn.execute(%(CREATE TABLE "#{schema}".items (id serial PRIMARY KEY, name varchar NOT NULL)))
        conn.execute(%(INSERT INTO "#{schema}".items (name) VALUES ('#{seed_name}')))
      end

      SchemaShard.configure do |config|
        config.env            = 'test'
        config.default_shard  = 'pg_shard'
        config.tenant_adapter = :native
        config.tenant_mode    = :strict
        config.shards         = {
          'test' => {
            'pg_shard' => base_pg_config,
            'pg_shard_2' => base_pg_config.merge('checkout_timeout' => 6)
          }
        }
      end
    end

    after do
      SchemaShard.cleanup_connection_pools!
      ActiveRecord::Base.connection_handler.clear_all_connections!(:all)
    end

    it 'isolates tenant queries via native PostgreSQL search_path and resets on exit' do
      acme_rows   = SchemaShard.with('tenant_acme') { item_model.pluck(:name) }
      globex_rows = SchemaShard.with('tenant_globex') { item_model.pluck(:name) }

      expect(acme_rows).to eq(['acme_row'])
      expect(globex_rows).to eq(['globex_row'])
      expect(item_model.pluck(:name)).to eq(['public_row'])
    end

    it 'handles nested same-shard different-tenant switches cleanly' do
      observed = []

      SchemaShard.with('tenant_acme') do
        observed << item_model.pluck(:name)
        SchemaShard.with('tenant_globex') do
          observed << item_model.pluck(:name)
        end
        observed << item_model.pluck(:name)
      end

      expect(observed).to eq([['acme_row'], ['globex_row'], ['acme_row']])
    end

    it 'preserves outer shard schema across A -> B -> A cross-shard nesting' do
      observed = []

      SchemaShard.with('tenant_acme', shard_key: 'pg_shard') do
        observed << item_model.pluck(:name)
        SchemaShard.with('tenant_globex', shard_key: 'pg_shard_2') do
          observed << item_model.pluck(:name)
          SchemaShard.with('tenant_globex', shard_key: 'pg_shard') do
            observed << item_model.pluck(:name)
          end
        end
        observed << item_model.pluck(:name)
      end

      expect(observed).to eq([['acme_row'], ['globex_row'], ['globex_row'], ['acme_row']])
    end

    it 'restores public schema when nesting .with inside .on_shard' do
      observed = []

      SchemaShard.on_shard('pg_shard') do
        observed << item_model.pluck(:name)
        SchemaShard.with('tenant_acme', shard_key: 'pg_shard') do
          observed << item_model.pluck(:name)
        end
        observed << item_model.pluck(:name)
      end

      expect(observed).to eq([['public_row'], ['acme_row'], ['public_row']])
      expect(SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }).to eq(['public_row'])
    end

    it 'runs nested .on_shard / :optional .with(nil) on public, never the enclosing tenant schema' do
      observed = []

      SchemaShard.with('tenant_acme') do
        observed << item_model.pluck(:name)
        observed << SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }
        observed << item_model.pluck(:name)
      end

      SchemaShard.with('tenant_acme', shard_key: 'pg_shard') do
        SchemaShard.with('tenant_globex', shard_key: 'pg_shard_2') do
          observed << SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }
        end
        observed << item_model.pluck(:name)
      end

      SchemaShard.configuration.tenant_mode = :optional
      SchemaShard.with('tenant_acme', read_only: false) do
        SchemaShard.with(nil, read_only: false) { item_model.create!(name: 'public_write') }
        observed << item_model.pluck(:name)
      end

      expect(observed).to eq([['acme_row'], ['public_row'], ['acme_row'], ['public_row'], ['acme_row'], ['acme_row']])
      expect(SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }).to contain_exactly('public_row', 'public_write')
    end

    it 're-switches schema when search_path was changed out-of-band inside a block' do
      SchemaShard.with('tenant_acme') do
        ActiveRecord::Base.connection.schema_search_path = '"tenant_globex"'
        expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) }).to eq(['acme_row'])
      end
    end

    it 'detects raw SQL SET search_path mutation when live_verify_fast_path is enabled' do
      SchemaShard.configuration.live_verify_fast_path = true

      SchemaShard.with('tenant_acme') do
        ActiveRecord::Base.connection.execute('SET search_path TO "tenant_globex"')
        expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) }).to eq(['acme_row'])
      end
    end

    it 'restores public search_path on checkin after raw SQL SET search_path + exception' do
      expect do
        SchemaShard.with('tenant_acme') do
          ActiveRecord::Base.connection.execute('SET search_path TO "tenant_globex"')
          raise 'boom after raw SET'
        end
      end.to raise_error(RuntimeError, 'boom after raw SET')

      expect(SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }).to eq(['public_row'])
    end

    it 'supports shard-only routing (.on_shard), explicit .with_public, and nested Model.with_connection' do
      expect(SchemaShard.on_shard('pg_shard') { item_model.pluck(:name) }).to eq(['public_row'])
      expect(SchemaShard.with_public { item_model.pluck(:name) }).to eq(['public_row'])

      SchemaShard.with('tenant_acme') do
        yielded_rows = item_model.with_connection do |conn|
          expect(conn).to equal(SchemaShard.active_connection)
          conn.select_values('SELECT name FROM items')
        end
        expect(yielded_rows).to eq(['acme_row'])
        expect(item_model.pluck(:name)).to eq(['acme_row'])
      end

      expect(SchemaShard.total_active_connections).to eq(0)
    end

    it 'enforces dual-layer read-only protection (Ruby + PostgreSQL session variable) and allows read_only: false' do
      expect do
        SchemaShard.with('tenant_acme', read_only: true) do
          item_model.create!(name: 'blocked_by_ruby')
        end
      end.to raise_error(ActiveRecord::ReadOnlyError)

      expect do
        SchemaShard.with('tenant_acme', read_only: true) do
          ActiveRecord::Base.connection.raw_connection.exec("INSERT INTO items (name) VALUES ('blocked_by_pg')")
        end
      end.to raise_error(PG::ReadOnlySqlTransaction)

      SchemaShard.with('tenant_acme', read_only: false) do
        item_model.create!(name: 'written_to_acme')
      end

      expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) })
        .to contain_exactly('acme_row', 'written_to_acme')
      expect(SchemaShard.with('tenant_globex') { item_model.pluck(:name) })
        .to eq(['globex_row'])
    end

    it 'discards connections left in an open PostgreSQL transaction (fail-closed)' do
      before_discards = SchemaShard.metrics[:global][:connection_discards_total]

      SchemaShard.with('tenant_acme') do
        ActiveRecord::Base.connection.raw_connection.exec('BEGIN')
      end

      expect(SchemaShard.metrics[:global][:connection_discards_total]).to eq(before_discards + 1)
      expect(SchemaShard.with('tenant_globex') { item_model.pluck(:name) }).to eq(['globex_row'])
    end

    it 'propagates statement_timeout / PG::QueryCanceled and Timeout::Error unmasked while discarding tainted connections' do
      require 'timeout'
      before_discards = SchemaShard.metrics[:global][:connection_discards_total]

      expect do
        SchemaShard.with('tenant_acme', read_only: false) do
          conn = ActiveRecord::Base.connection
          conn.execute('BEGIN')
          conn.execute("SET LOCAL statement_timeout = '50ms'")
          conn.execute('SELECT pg_sleep(1)')
        end
      end.to raise_error(ActiveRecord::QueryCanceled)

      expect(SchemaShard.metrics[:global][:connection_discards_total]).to eq(before_discards + 1)
      expect(SchemaShard.with('tenant_globex') { item_model.pluck(:name) }).to eq(['globex_row'])

      expect do
        SchemaShard.with('tenant_acme') do
          conn = ActiveRecord::Base.connection
          conn.execute('BEGIN')
          Timeout.timeout(0.05) { conn.execute('SELECT pg_sleep(1)') }
        end
      end.to raise_error(Timeout::Error)

      expect(SchemaShard.metrics[:global][:connection_discards_total]).to eq(before_discards + 2)
      expect(SchemaShard.with('tenant_globex') { item_model.pluck(:name) }).to eq(['globex_row'])
    end

    it 'fails closed on subsequent queries if outer block rescues nested TaintedConnectionError' do
      SchemaShard.with('tenant_acme') do
        begin
          SchemaShard.with('tenant_globex') do
            ActiveRecord::Base.connection.raw_connection.exec('BEGIN')
          end
        rescue SchemaShard::TaintedConnectionError
          # outer block attempts to continue after catching taint
        end

        expect { item_model.pluck(:name) }.to raise_error(SchemaShard::TaintedConnectionError)
        expect do
          SchemaShard.with('tenant_globex') { item_model.pluck(:name) }
        end.to raise_error(SchemaShard::TaintedConnectionError)
      end

      expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) }).to eq(['acme_row'])
    end

    it 'maintains strict cross-tenant isolation under concurrent threads' do
      results = Queue.new

      threads = Array.new(6) do |i|
        tenant = i.even? ? 'tenant_acme' : 'tenant_globex'
        expected = i.even? ? ['acme_row'] : ['globex_row']

        Thread.new do
          5.times do
            actual = SchemaShard.with(tenant) { item_model.pluck(:name) }
            results << [tenant, expected, actual]
          end
        end
      end

      threads.each(&:join)

      until results.empty?
        _tenant, expected, actual = results.pop
        expect(actual).to eq(expected)
      end
    end

    it 'keeps parent PostgreSQL pool healthy after a real Process.fork child discards inherited TCP sockets' do
      skip 'Process.fork not supported on this platform' unless Process.respond_to?(:fork)

      expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) }).to eq(['acme_row'])
      expect(SchemaShard.pool_count).to eq(1)

      pid = Process.fork do
        SchemaShard.discard_pools_after_fork!
        exit!(SchemaShard.pool_count.zero? ? 0 : 1)
      end
      _, status = Process.wait2(pid)

      expect(status.exitstatus).to eq(0)
      expect(SchemaShard.with('tenant_acme') { item_model.pluck(:name) }).to eq(['acme_row'])
      expect(SchemaShard.with('tenant_globex') { item_model.pluck(:name) }).to eq(['globex_row'])
    end

    it 'prevents cross-tenant query cache leakage under concurrent Model.cache blocks' do
      results = Queue.new

      threads = Array.new(6) do
        Thread.new do
          item_model.cache do
            3.times do
              acme   = SchemaShard.with('tenant_acme') { item_model.pluck(:name) }
              globex = SchemaShard.with('tenant_globex') { item_model.pluck(:name) }
              results << [acme, globex]
            end
          end
        end
      end

      threads.each(&:join)

      until results.empty?
        acme, globex = results.pop
        expect(acme).to eq(['acme_row'])
        expect(globex).to eq(['globex_row'])
      end
    end

    it 'drives Apartment::Tenant.switch on shard connections while preserving persistent_schemas, excluded_models, and primary tenant' do
      conn = ActiveRecord::Base.connection
      conn.execute('CREATE SCHEMA IF NOT EXISTS shared_extensions')
      conn.execute('DROP TABLE IF EXISTS "shared_extensions".shared_lookups')
      conn.execute('CREATE TABLE "shared_extensions".shared_lookups (id serial PRIMARY KEY, code varchar NOT NULL)')
      conn.execute("INSERT INTO \"shared_extensions\".shared_lookups (code) VALUES ('ext_v1')")
      conn.execute('DROP TABLE IF EXISTS "public".spec_accounts')
      conn.execute('CREATE TABLE "public".spec_accounts (id serial PRIMARY KEY, slug varchar NOT NULL)')
      conn.execute("INSERT INTO \"public\".spec_accounts (slug) VALUES ('primary_account')")

      lookup_model = Class.new(ActiveRecord::Base) { self.table_name = 'shared_lookups' }
      account_model = Class.new(ActiveRecord::Base) { self.table_name = 'spec_accounts' }
      stub_const('SpecAccount', account_model)

      stub_const('::Apartment', Module.new do
        def self.default_schema     = 'public'
        def self.persistent_schemas = ['shared_extensions']
        def self.excluded_models    = ['SpecAccount']
      end)
      stub_const('::Apartment::Tenant', Module.new do
        define_singleton_method(:current) { @current || 'tenant_globex' }
        define_singleton_method(:switch) do |tenant, &blk|
          prev_tenant = @current
          ar_conn     = ActiveRecord::Base.connection
          prev_path   = ar_conn.schema_search_path
          @current    = tenant
          ar_conn.schema_search_path = %("#{tenant}", "shared_extensions")
          ar_conn.clear_cache!
          blk.call
        ensure
          @current = prev_tenant
          if ar_conn && prev_path
            ar_conn.schema_search_path = prev_path
            ar_conn.clear_cache!
          end
        end
      end)

      SchemaShard.configuration.tenant_adapter     = :auto
      SchemaShard.configuration.persistent_schemas = []

      # Simulate an active request already switched to tenant_globex on the primary connection
      conn.schema_search_path = '"tenant_globex", "shared_extensions"'

      observed = []
      SchemaShard.with('tenant_acme', shard_key: 'pg_shard') do
        observed << [item_model.pluck(:name), lookup_model.pluck(:code), SpecAccount.connection.equal?(conn)]
        SchemaShard.on_shard('pg_shard') do
          observed << [item_model.pluck(:name), lookup_model.pluck(:code)]
        end
        # Regression guard for M1: shared_extensions must remain on search_path after inner .on_shard exits
        observed << [item_model.pluck(:name), lookup_model.pluck(:code)]
      end

      expect(observed).to eq([
                               [['acme_row'], ['ext_v1'], true],
                               [['public_row'], ['ext_v1']],
                               [['acme_row'], ['ext_v1']]
                             ])
      expect(item_model.pluck(:name)).to eq(['globex_row'])
      expect(lookup_model.pluck(:code)).to eq(['ext_v1'])
    ensure
      ActiveRecord::Base.connection.schema_search_path = '"$user", public'
    end
  end
end
